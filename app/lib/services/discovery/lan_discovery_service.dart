import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../core/config/app_config.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../../core/platform/platform_bridge.dart';

typedef LanPeerDiscoveredCallback = void Function(PeerDevice peer);
typedef LanPeerExpiredCallback = void Function(String deviceId);
typedef NetworkInterfaceLister = Future<List<NetworkInterface>> Function();

/// Multi-NIC UDP broadcast-based LAN peer discovery service.
///
/// Binds a listener on `0.0.0.0:<discoveryPort>` and transmits announcements
/// out every active non-loopback IPv4 interface (both directed `/24` subnet
/// broadcast and interface-bound `255.255.255.255`) so virtual adapters on
/// Windows (WSL2 / Hyper-V / Docker / VPN) cannot hijack LAN discovery.
/// On Android, acquires `WifiManager.MulticastLock` while running.
class LanDiscoveryService {
  LanDiscoveryService({
    required this.onPeerDiscovered,
    required this.onPeerExpired,
    this.platformBridge,
    NetworkInterfaceLister? interfaceLister,
  }) : _interfaceLister = interfaceLister ?? _defaultInterfaceLister;

  final LanPeerDiscoveredCallback onPeerDiscovered;
  final LanPeerExpiredCallback onPeerExpired;
  final PlatformBridge? platformBridge;
  final NetworkInterfaceLister _interfaceLister;

  RawDatagramSocket? _listenerSocket;
  final Map<String, RawDatagramSocket> _interfaceSenders = {};
  Timer? _announceTimer;
  Timer? _cleanupTimer;
  AppSettings? _settings;
  bool _inboundHttpAvailable = true;
  int? _boundHttpPort;
  bool _multicastLockHeld = false;
  int _runGen = 0;
  final Map<String, DateTime> _lastSeen = {};

  bool get isRunning => _listenerSocket != null;
  bool get hasActiveTimers => _announceTimer != null || _cleanupTimer != null;

  static Future<List<NetworkInterface>> _defaultInterfaceLister() {
    return NetworkInterface.list(
      includeLoopback: false,
      type: InternetAddressType.IPv4,
    );
  }

  /// Computes `/24` directed broadcast addresses (e.g. `192.168.1.255`) for
  /// eligible RFC1918 / LAN IPv4 addresses, skipping loopback and APIPA (`169.254.*`).
  static Set<String> computeDirectedBroadcastTargets(
    Iterable<String> ipv4Addresses,
  ) {
    final targets = <String>{};
    for (final raw in ipv4Addresses) {
      final parts = raw.split('.');
      if (parts.length != 4) continue;
      final octets = parts.map(int.tryParse).toList(growable: false);
      if (octets.any((o) => o == null || o < 0 || o > 255)) continue;
      final a = octets[0]!;
      final b = octets[1]!;
      final c = octets[2]!;
      // Skip loopback (127.0.0.0/8), link-local APIPA (169.254.0.0/16), and multicast/broadcast.
      if (a == 0 || a == 127 || a >= 224) continue;
      if (a == 169 && b == 254) continue;
      targets.add('$a.$b.$c.255');
    }
    return targets;
  }

  static bool _isUsableLanIpv4(InternetAddress addr) {
    if (addr.type != InternetAddressType.IPv4 || addr.isLoopback) return false;
    final raw = addr.rawAddress;
    if (raw.length != 4) return false;
    if (raw[0] == 0 || raw[0] == 127 || raw[0] >= 224) return false;
    if (raw[0] == 169 && raw[1] == 254) return false;
    return true;
  }

  Future<void> _acquireLockIfNeeded() async {
    if (_multicastLockHeld) return;
    _multicastLockHeld = true;
    await platformBridge?.acquireMulticastLock();
  }

  Future<void> _releaseLockIfHeld() async {
    if (!_multicastLockHeld) return;
    _multicastLockHeld = false;
    await platformBridge?.releaseMulticastLock();
  }

  Future<void> start(
    AppSettings settings, {
    bool inboundHttpAvailable = true,
    int? boundHttpPort,
  }) async {
    await stop();
    final gen = ++_runGen;
    _settings = settings;
    _inboundHttpAvailable = inboundHttpAvailable;
    _boundHttpPort = boundHttpPort;

    await _acquireLockIfNeeded();
    if (gen != _runGen) {
      await _releaseLockIfHeld();
      return;
    }

    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        settings.discoveryPort,
        reuseAddress: true,
        reusePort: false,
      );
      if (gen != _runGen) {
        socket.close();
        await _releaseLockIfHeld();
        return;
      }

      socket.broadcastEnabled = true;
      _listenerSocket = socket;

      socket.listen(
        _handleSocketEvent,
        onError: (_) {},
        cancelOnError: false,
      );

      await _broadcastAnnounce(gen);
      if (gen != _runGen || _listenerSocket != socket) {
        return;
      }

      _announceTimer = Timer.periodic(
        ProtocolConstants.announceInterval,
        (_) => unawaited(_broadcastAnnounce(gen)),
      );
      _cleanupTimer = Timer.periodic(
        const Duration(seconds: 5),
        (_) => _evictExpiredPeers(),
      );
    } catch (_) {
      if (gen == _runGen) {
        _listenerSocket?.close();
        _listenerSocket = null;
        await _releaseLockIfHeld();
      }
      // LAN discovery is best-effort; cloud relay remains available if UDP bind fails.
    }
  }

  void _handleSocketEvent(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final datagram = _listenerSocket?.receive();
    final settings = _settings;
    if (datagram == null || settings == null) return;
    if (datagram.data.length > 4096) return;

    try {
      final decoded = jsonDecode(utf8.decode(datagram.data));
      if (decoded is! Map<String, dynamic>) return;
      if (decoded['type'] != 'announce') return;

      final version = decoded['protocolVersion'];
      if (version != ProtocolConstants.protocolVersion) return;

      final deviceId = decoded['deviceId'];
      final roomId = decoded['roomId'];
      if (deviceId is! String ||
          !AppSettings.isValidIdentifier(deviceId) ||
          deviceId == settings.deviceId) {
        return;
      }
      if (roomId != settings.roomId) return;

      final rawPort = decoded['httpPort'];
      final httpPort =
          (rawPort is num) ? rawPort.toInt() : ProtocolConstants.defaultHttpPort;
      if (httpPort <= 0 || httpPort > 65535) return;

      final rawName = decoded['deviceName'];
      final sanitizedName =
          (rawName is String && AppSettings.isValidDisplayName(rawName))
              ? rawName.trim()
              : deviceId;

      final now = DateTime.now();
      _lastSeen[deviceId] = now;

      onPeerDiscovered(
        PeerDevice(
          deviceId: deviceId,
          deviceName: sanitizedName,
          platform: DevicePlatform.fromWire(decoded['platform'] as String?),
          lanAddress: datagram.address.address,
          lanPort: httpPort,
          lanLastSeen: now,
        ),
      );
    } catch (_) {
      // Ignore malformed datagrams from unrelated LAN traffic.
    }
  }

  Future<void> _broadcastAnnounce(int gen) async {
    final mainSocket = _listenerSocket;
    final settings = _settings;
    if (gen != _runGen || mainSocket == null || settings == null) return;
    if (!_inboundHttpAvailable) return;

    final announcedPort = _boundHttpPort ?? settings.httpPort;
    if (announcedPort <= 0 || announcedPort > 65535) return;

    final packetBytes = utf8.encode(jsonEncode({
      'type': 'announce',
      'protocolVersion': ProtocolConstants.protocolVersion,
      'deviceId': settings.deviceId,
      'deviceName': settings.deviceName,
      'platform': PlatformAdapter.currentPlatform.wireName,
      'roomId': settings.roomId,
      'httpPort': announcedPort,
      'timestamp': DateTime.now().toUtc().millisecondsSinceEpoch,
    }));

    final activeAddresses = <String, InternetAddress>{};
    try {
      final interfaces = await _interfaceLister();
      if (gen != _runGen || _listenerSocket == null) return;
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (_isUsableLanIpv4(addr)) {
            activeAddresses[addr.address] = addr;
          }
        }
      }
    } catch (_) {
      // Fall back to global broadcast on the main socket below.
    }

    // Close sender sockets for interfaces that disappeared.
    final staleIps = _interfaceSenders.keys
        .where((ip) => !activeAddresses.containsKey(ip))
        .toList(growable: false);
    for (final ip in staleIps) {
      _interfaceSenders.remove(ip)?.close();
    }

    var sentViaInterface = false;
    for (final entry in activeAddresses.entries) {
      if (gen != _runGen) return;
      final ip = entry.key;
      final addr = entry.value;
      var sender = _interfaceSenders[ip];
      if (sender == null) {
        try {
          sender = await RawDatagramSocket.bind(addr, 0);
          if (gen != _runGen) {
            sender.close();
            return;
          }
          sender.broadcastEnabled = true;
          _interfaceSenders[ip] = sender;
        } catch (_) {
          continue;
        }
      }

      // 1. Interface-bound limited broadcast (reaches non-/24 subnets on this exact NIC).
      try {
        sender.send(
          packetBytes,
          InternetAddress('255.255.255.255'),
          settings.discoveryPort,
        );
        sentViaInterface = true;
      } catch (_) {}

      // 2. Directed /24 broadcast on this NIC.
      for (final target in computeDirectedBroadcastTargets([ip])) {
        try {
          sender.send(
            packetBytes,
            InternetAddress(target),
            settings.discoveryPort,
          );
          sentViaInterface = true;
        } catch (_) {}
      }
    }

    // Also send fallback broadcast on the primary socket so single-NIC / restricted
    // environments still announce even if per-interface bind is unavailable.
    if (!sentViaInterface) {
      try {
        mainSocket.send(
          packetBytes,
          InternetAddress('255.255.255.255'),
          settings.discoveryPort,
        );
      } catch (_) {}
    }
  }

  void _evictExpiredPeers() {
    final now = DateTime.now();
    final expired = <String>[];
    _lastSeen.forEach((id, seenAt) {
      if (now.difference(seenAt) > ProtocolConstants.peerExpiry) {
        expired.add(id);
      }
    });
    for (final id in expired) {
      _lastSeen.remove(id);
      onPeerExpired(id);
    }
  }

  Future<void> stop() async {
    _runGen++;
    _announceTimer?.cancel();
    _announceTimer = null;
    _cleanupTimer?.cancel();
    _cleanupTimer = null;

    _listenerSocket?.close();
    _listenerSocket = null;
    for (final s in _interfaceSenders.values) {
      s.close();
    }
    _interfaceSenders.clear();
    _lastSeen.clear();

    await _releaseLockIfHeld();
  }
}
