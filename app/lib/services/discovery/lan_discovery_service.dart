import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import '../../core/config/app_config.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../../core/platform/platform_bridge.dart';
import '../pairing/quick_pairing_service.dart';

typedef LanPeerDiscoveredCallback = void Function(PeerDevice peer);
typedef LanPeerExpiredCallback = void Function(String deviceId);
typedef NetworkInterfaceLister = Future<List<NetworkInterface>> Function();

/// Multi-NIC UDP broadcast + unicast echo LAN peer discovery & pairing rendezvous service.
///
/// Binds a listener on `0.0.0.0:<discoveryPort>` and transmits announcements
/// out every active non-loopback IPv4 interface (both directed `/24` subnet
/// broadcast, interface-bound `255.255.255.255`, and direct unicast to known
/// peer IPs so Wi-Fi AP broadcast filters never cause one-sided discovery).
/// On Android, acquires `WifiManager.MulticastLock` while running.
class LanDiscoveryService {
  LanDiscoveryService({
    required this.onPeerDiscovered,
    required this.onPeerExpired,
    this.isPairingOfferEnabled,
    this.platformBridge,
    NetworkInterfaceLister? interfaceLister,
  }) : _interfaceLister = interfaceLister ?? _defaultInterfaceLister;

  final LanPeerDiscoveredCallback onPeerDiscovered;
  final LanPeerExpiredCallback onPeerExpired;
  final bool Function()? isPairingOfferEnabled;
  final PlatformBridge? platformBridge;
  final NetworkInterfaceLister _interfaceLister;

  static const int _maxKnownPeerAddresses = 16;
  static const Duration _unicastEchoCooldown = Duration(milliseconds: 2000);

  RawDatagramSocket? _listenerSocket;
  RawDatagramSocket? _unicastSender;
  Future<RawDatagramSocket?>? _unicastSenderOpening;
  final Map<String, RawDatagramSocket> _interfaceSenders = {};
  Timer? _announceTimer;
  Timer? _cleanupTimer;
  Timer? _rebindTimer;
  AppSettings? _settings;
  bool _inboundHttpAvailable = true;
  int? _boundHttpPort;
  bool _multicastLockHeld = false;
  bool _backgroundMode = false;
  int _runGen = 0;
  final Map<String, DateTime> _lastSeen = {};
  final LinkedHashSet<String> _knownPeerAddresses = LinkedHashSet<String>();
  final Map<String, DateTime> _lastUnicastEchoAt = {};

  bool get isRunning => _listenerSocket != null;
  bool get isBackgroundMode => _backgroundMode;
  int? get boundDiscoveryPort => _listenerSocket?.port;
  bool get hasActiveTimers =>
      _announceTimer != null || _cleanupTimer != null || _rebindTimer != null;

  static Future<List<NetworkInterface>> _defaultInterfaceLister() {
    return NetworkInterface.list(
      includeLoopback: false,
      type: InternetAddressType.IPv4,
    );
  }

  /// Registers a peer IPv4 address so subsequent announcements and immediate
  /// unicast heartbeats reach the peer even when the Wi-Fi router filters
  /// UDP broadcast frames.
  void registerPeerAddressHint(String? rawAddress) {
    if (rawAddress == null) return;
    final trimmed = rawAddress.trim();
    if (trimmed.isEmpty) return;
    final parsed = InternetAddress.tryParse(trimmed);
    if (parsed == null || parsed.type != InternetAddressType.IPv4) return;
    if (!_isUsableLanIpv4(parsed) && !parsed.isLoopback) return;

    _knownPeerAddresses.remove(parsed.address);
    _knownPeerAddresses.add(parsed.address);
    while (_knownPeerAddresses.length > _maxKnownPeerAddresses) {
      _knownPeerAddresses.remove(_knownPeerAddresses.first);
    }
  }

  void clearAddressHints() {
    _knownPeerAddresses.clear();
    _lastUnicastEchoAt.clear();
  }

  /// Refreshes the expiry clock of [deviceId] after its presence was confirmed
  /// out-of-band (e.g. an HTTP reachability probe), so expiry fires again
  /// later if the peer really disappears.
  void markPeerSeen(String deviceId) {
    if (_listenerSocket == null) return;
    _lastSeen[deviceId] = DateTime.now();
  }

  Future<void> triggerImmediateAnnounce() async {
    await _broadcastAnnounce(_runGen);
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

  Future<RawDatagramSocket?> _bindListenerSocket(int gen, int port) async {
    final socket = await RawDatagramSocket.bind(
      InternetAddress.anyIPv4,
      port,
      reuseAddress: true,
      reusePort: false,
    );
    if (gen != _runGen) {
      socket.close();
      return null;
    }
    socket.broadcastEnabled = true;
    _listenerSocket = socket;
    socket.listen(
      _handleSocketEvent,
      onError: (_) => _healListenerSocket(gen, socket),
      onDone: () => _healListenerSocket(gen, socket),
      cancelOnError: false,
    );
    return socket;
  }

  /// Windows Winsock delivers ICMP `ERROR_PORT_UNREACHABLE` (`WSAECONNRESET`)
  /// on UDP `WSARecvFrom`, which halts Dart's IOCP read loop on that socket.
  /// Rebinding transparently keeps LAN discovery and pairing offers alive.
  void _healListenerSocket(int gen, RawDatagramSocket failed) {
    if (gen != _runGen || !identical(_listenerSocket, failed)) return;
    var previousPort = _settings?.discoveryPort ?? 0;
    try {
      previousPort = failed.port;
    } catch (_) {}
    try {
      failed.close();
    } catch (_) {}
    _listenerSocket = null;
    if (_backgroundMode) return;
    _rebindTimer?.cancel();
    _rebindTimer = Timer(const Duration(milliseconds: 30), () async {
      _rebindTimer = null;
      if (gen != _runGen || _listenerSocket != null || _backgroundMode) return;
      final s = _settings;
      if (s == null) return;
      try {
        await _bindListenerSocket(gen, previousPort);
        return;
      } catch (_) {}
      if (gen != _runGen || _listenerSocket != null) return;
      if (previousPort != s.discoveryPort) {
        try {
          await _bindListenerSocket(gen, s.discoveryPort);
        } catch (_) {}
      }
    });
  }

  Future<RawDatagramSocket?> _ensureUnicastSender(int gen) async {
    final existing = _unicastSender;
    if (existing != null) return existing;
    final inflight = _unicastSenderOpening;
    if (inflight != null) return inflight;

    final future = () async {
      try {
        final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
        if (gen != _runGen) {
          sock.close();
          return null;
        }
        sock.listen(
          (_) {},
          onError: (_) {
            if (identical(_unicastSender, sock)) {
              try {
                sock.close();
              } catch (_) {}
              _unicastSender = null;
            }
          },
          onDone: () {
            if (identical(_unicastSender, sock)) {
              _unicastSender = null;
            }
          },
          cancelOnError: false,
        );
        _unicastSender = sock;
        return sock;
      } catch (_) {
        return null;
      } finally {
        _unicastSenderOpening = null;
      }
    }();
    _unicastSenderOpening = future;
    return future;
  }

  Future<void> _sendUnicastPacket(
    int gen,
    List<int> bytes,
    InternetAddress address,
    int port,
  ) async {
    final sender = await _ensureUnicastSender(gen);
    if (sender == null || gen != _runGen) return;
    try {
      sender.send(bytes, address, port);
    } catch (_) {}
  }

  /// Switches LAN discovery between foreground (5s multi-NIC broadcast with
  /// MulticastLock held) and background (zero periodic timers, passive socket
  /// listen only, MulticastLock released for zero background wakeups).
  Future<void> setBackgroundMode(bool background) async {
    if (_backgroundMode == background) return;
    _backgroundMode = background;
    if (background) {
      _announceTimer?.cancel();
      _announceTimer = null;
      _cleanupTimer?.cancel();
      _cleanupTimer = null;
      _rebindTimer?.cancel();
      _rebindTimer = null;
      await _releaseLockIfHeld();
      return;
    }

    if (_listenerSocket != null) {
      final gen = _runGen;
      await _acquireLockIfNeeded();
      if (_backgroundMode || gen != _runGen || _listenerSocket == null) {
        if (_backgroundMode) {
          await _releaseLockIfHeld();
        }
        return;
      }
      final now = DateTime.now();
      for (final id in _lastSeen.keys.toList(growable: false)) {
        _lastSeen[id] = now;
      }
      _announceTimer?.cancel();
      _announceTimer = Timer.periodic(
        ProtocolConstants.announceInterval,
        (_) => unawaited(_broadcastAnnounce(gen)),
      );
      _cleanupTimer?.cancel();
      _cleanupTimer = Timer.periodic(
        const Duration(seconds: 5),
        (_) => _evictExpiredPeers(),
      );
      await triggerImmediateAnnounce();
      if (_backgroundMode || gen != _runGen) {
        if (_backgroundMode) {
          _announceTimer?.cancel();
          _announceTimer = null;
          _cleanupTimer?.cancel();
          _cleanupTimer = null;
          await _releaseLockIfHeld();
        }
      }
    }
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

    if (!_backgroundMode) {
      await _acquireLockIfNeeded();
      if (gen != _runGen) {
        await _releaseLockIfHeld();
        return;
      }
      if (_backgroundMode) {
        await _releaseLockIfHeld();
      }
    }

    try {
      final socket = await _bindListenerSocket(gen, settings.discoveryPort);
      if (socket == null || gen != _runGen) {
        await _releaseLockIfHeld();
        return;
      }

      if (_backgroundMode) {
        await _releaseLockIfHeld();
        return;
      }

      await _broadcastAnnounce(gen);
      if (gen != _runGen || _listenerSocket == null || _backgroundMode) {
        if (_backgroundMode) {
          await _releaseLockIfHeld();
        }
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

  List<int>? _buildAnnounceBytes(AppSettings settings) {
    if (!_inboundHttpAvailable) return null;
    final announcedPort = _boundHttpPort ?? settings.httpPort;
    if (announcedPort <= 0 || announcedPort > 65535) return null;
    final listenDiscPort = _listenerSocket?.port ?? settings.discoveryPort;
    return utf8.encode(jsonEncode({
      'type': 'announce',
      'protocolVersion': ProtocolConstants.protocolVersion,
      'deviceId': settings.deviceId,
      'deviceName': settings.deviceName,
      'platform': PlatformAdapter.currentPlatform.wireName,
      'roomId': settings.roomId,
      'httpPort': announcedPort,
      'discoveryPort': listenDiscPort,
      'timestamp': DateTime.now().toUtc().millisecondsSinceEpoch,
    }));
  }

  void _handleSocketEvent(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final mainSocket = _listenerSocket;
    if (mainSocket == null) return;
    // Drain every queued datagram: a single read event can cover several
    // packets (multi-NIC broadcasts, unicast echoes, pair_seek probes), and
    // leaving them unread lets peer announcements go stale so paired devices
    // flap between online and offline.
    for (var drained = 0; drained < 256; drained++) {
      final datagram = mainSocket.receive();
      if (datagram == null) break;
      final settings = _settings;
      if (settings == null || !identical(_listenerSocket, mainSocket)) break;
      _processDatagram(mainSocket, datagram, settings);
    }
  }

  void _processDatagram(
    RawDatagramSocket mainSocket,
    Datagram datagram,
    AppSettings settings,
  ) {
    if (datagram.data.length > 4096) return;

    try {
      final decoded = jsonDecode(utf8.decode(datagram.data));
      if (decoded is! Map<String, dynamic>) return;
      final version = decoded['protocolVersion'];
      if (version != ProtocolConstants.protocolVersion) return;

      final type = decoded['type'];
      if (type == 'pair_seek') {
        _handlePairSeek(mainSocket, datagram, settings, decoded);
        return;
      }
      if (type != 'announce') return;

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

      final rawPeerDiscPort = decoded['discoveryPort'];
      final peerDiscoveryPort = (rawPeerDiscPort is num &&
              rawPeerDiscPort.toInt() > 0 &&
              rawPeerDiscPort.toInt() <= 65535)
          ? rawPeerDiscPort.toInt()
          : (settings.discoveryPort > 0
              ? settings.discoveryPort
              : ProtocolConstants.defaultDiscoveryPort);

      final rawName = decoded['deviceName'];
      final sanitizedName =
          (rawName is String && AppSettings.isValidDisplayName(rawName))
              ? rawName.trim()
              : deviceId;

      final senderIp = datagram.address.address;
      final now = DateTime.now();
      _lastSeen[deviceId] = now;
      registerPeerAddressHint(senderIp);

      // Direct unicast echo so peers behind broadcast-filtering Wi-Fi APs
      // immediately discover us in the reverse direction as well. Sent via
      // _unicastSender so an ICMP port-unreachable on Windows never disrupts
      // _listenerSocket's WSARecvFrom loop.
      final lastEcho = _lastUnicastEchoAt[senderIp];
      if (lastEcho == null || now.difference(lastEcho) >= _unicastEchoCooldown) {
        _lastUnicastEchoAt[senderIp] = now;
        final replyBytes = _buildAnnounceBytes(settings);
        if (replyBytes != null) {
          unawaited(
            _sendUnicastPacket(
              _runGen,
              replyBytes,
              datagram.address,
              peerDiscoveryPort,
            ),
          );
        }
      }

      onPeerDiscovered(
        PeerDevice(
          deviceId: deviceId,
          deviceName: sanitizedName,
          platform: DevicePlatform.fromWire(decoded['platform'] as String?),
          lanAddress: senderIp,
          lanPort: httpPort,
          lanLastSeen: now,
        ),
      );
    } catch (_) {
      // Ignore malformed datagrams from unrelated LAN traffic.
    }
  }

  void _handlePairSeek(
    RawDatagramSocket mainSocket,
    Datagram datagram,
    AppSettings settings,
    Map<String, dynamic> decoded,
  ) {
    if (!_inboundHttpAvailable) return;
    if (isPairingOfferEnabled == null || !isPairingOfferEnabled!()) return;
    final seekNonce = decoded['nonce'];
    if (seekNonce is! String || seekNonce.length < 8 || seekNonce.length > 64) {
      return;
    }
    final announcedPort = _boundHttpPort ?? settings.httpPort;
    if (announcedPort <= 0 || announcedPort > 65535) return;

    final offerBytes = utf8.encode(jsonEncode({
      'type': 'pair_offer',
      'protocolVersion': ProtocolConstants.protocolVersion,
      'nonce': seekNonce,
      'deviceId': settings.deviceId,
      'httpPort': announcedPort,
    }));

    try {
      mainSocket.send(offerBytes, datagram.address, datagram.port);
    } catch (_) {}
  }

  /// Sends ephemeral UDP `pair_seek` probes across all active LAN interfaces
  /// (plus loopback and known peer IPs) and collects solicited unicast
  /// `pair_offer` responses from devices with an active 8-digit pairing code.
  Future<List<PairingRendezvousTarget>> seekPairingHosts({
    Iterable<int>? extraPorts,
    Duration timeout = const Duration(milliseconds: 700),
  }) async {
    final seekNonce = AppSettings.generateUuidV4();
    final packetBytes = utf8.encode(jsonEncode({
      'type': 'pair_seek',
      'protocolVersion': ProtocolConstants.protocolVersion,
      'nonce': seekNonce,
    }));

    final ports = <int>{
      ProtocolConstants.defaultDiscoveryPort,
      if ((_settings?.discoveryPort ?? 0) > 0) _settings!.discoveryPort,
      if (extraPorts != null) ...extraPorts.where((p) => p > 0 && p <= 65535),
    };

    final sockets = <RawDatagramSocket>[];
    final nicSockets = <String, RawDatagramSocket>{};
    final found = <String, PairingRendezvousTarget>{};

    void attachListener(RawDatagramSocket sock) {
      sock.listen(
        (event) {
          if (event != RawSocketEvent.read) return;
          while (true) {
            final dg = sock.receive();
            if (dg == null) break;
            if (dg.data.length > 4096) continue;
            try {
              final map = jsonDecode(utf8.decode(dg.data));
              if (map is! Map<String, dynamic>) continue;
              if (map['type'] != 'pair_offer' ||
                  map['protocolVersion'] != ProtocolConstants.protocolVersion ||
                  map['nonce'] != seekNonce) {
                continue;
              }
              final devId = map['deviceId'];
              final rawPort = map['httpPort'];
              final httpPort = (rawPort is num) ? rawPort.toInt() : 0;
              if (devId is! String ||
                  !AppSettings.isValidIdentifier(devId) ||
                  devId == _settings?.deviceId ||
                  httpPort <= 0 ||
                  httpPort > 65535) {
                continue;
              }
              final host = dg.address.address;
              found['$devId@$host:$httpPort'] = PairingRendezvousTarget(
                host: host,
                httpPort: httpPort,
                deviceId: devId,
              );
            } catch (_) {}
          }
        },
        onError: (_) {},
        cancelOnError: false,
      );
    }

    Future<void> sendIsolatedUnicast(InternetAddress target, int port) async {
      try {
        final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
        sockets.add(sock);
        attachListener(sock);
        sock.send(packetBytes, target, port);
      } catch (_) {}
    }

    try {
      final fallbackBroadcastSock =
          await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      fallbackBroadcastSock.broadcastEnabled = true;
      sockets.add(fallbackBroadcastSock);
      attachListener(fallbackBroadcastSock);

      try {
        final interfaces = await _interfaceLister();
        for (final iface in interfaces) {
          for (final addr in iface.addresses) {
            if (!_isUsableLanIpv4(addr)) continue;
            try {
              final nicSock = await RawDatagramSocket.bind(addr, 0);
              nicSock.broadcastEnabled = true;
              sockets.add(nicSock);
              nicSockets[addr.address] = nicSock;
              attachListener(nicSock);
            } catch (_) {}
          }
        }
      } catch (_) {}

      Future<void> sendBurst() async {
        final knownIps = _knownPeerAddresses.toList(growable: false);
        for (final port in ports) {
          // 1. Loopback for local dual-instance / desktop testing. Each
          //    target:port uses its own ephemeral socket so a Windows Winsock
          //    ICMP ERROR_PORT_UNREACHABLE from an unoccupied port never
          //    halts WSARecvFrom for another port or broadcast socket.
          await sendIsolatedUnicast(InternetAddress.loopbackIPv4, port);

          // 2. Known peer unicast addresses (isolated per target:port).
          for (final ip in knownIps) {
            final parsed = InternetAddress.tryParse(ip);
            if (parsed != null) {
              await sendIsolatedUnicast(parsed, port);
            }
          }

          // 3. Per-interface limited & directed /24 broadcasts.
          if (nicSockets.isEmpty) {
            try {
              fallbackBroadcastSock.send(
                packetBytes,
                InternetAddress('255.255.255.255'),
                port,
              );
            } catch (_) {}
          } else {
            nicSockets.forEach((ip, sock) {
              try {
                sock.send(packetBytes, InternetAddress('255.255.255.255'), port);
              } catch (_) {}
              for (final bcast in computeDirectedBroadcastTargets([ip])) {
                try {
                  sock.send(packetBytes, InternetAddress(bcast), port);
                } catch (_) {}
              }
            });
          }
        }
      }

      // Collect offers across the full discovery window (two bursts at t=0 and
      // t=timeout/2) so a fast unrelated host never truncates discovery before
      // the intended host responds.
      final totalMs = timeout.inMilliseconds <= 0 ? 1 : timeout.inMilliseconds;
      final firstHalf = Duration(milliseconds: (totalMs + 1) ~/ 2);
      final secondHalf = Duration(milliseconds: totalMs - firstHalf.inMilliseconds);

      final firstWatch = Stopwatch()..start();
      await sendBurst();
      final waitFirst = firstHalf - firstWatch.elapsed;
      if (waitFirst > Duration.zero) {
        await Future<void>.delayed(waitFirst);
      }
      if (secondHalf > Duration.zero) {
        final secondWatch = Stopwatch()..start();
        await sendBurst();
        final waitSecond = secondHalf - secondWatch.elapsed;
        if (waitSecond > Duration.zero) {
          await Future<void>.delayed(waitSecond);
        }
      }
      return found.values.toList(growable: false);
    } catch (_) {
      return found.values.toList(growable: false);
    } finally {
      for (final s in sockets) {
        try {
          s.close();
        } catch (_) {}
      }
    }
  }

  Future<void> _broadcastAnnounce(int gen) async {
    final mainSocket = _listenerSocket;
    final settings = _settings;
    if (gen != _runGen || mainSocket == null || settings == null) return;
    final packetBytes = _buildAnnounceBytes(settings);
    if (packetBytes == null) return;

    final targetPort = settings.discoveryPort > 0
        ? settings.discoveryPort
        : ProtocolConstants.defaultDiscoveryPort;

    final pairingActive =
        isPairingOfferEnabled != null && isPairingOfferEnabled!();
    if (_backgroundMode && !pairingActive) {
      if (settings.trustedPeers.isEmpty || _knownPeerAddresses.isEmpty) {
        return;
      }
      for (final peerIp in _knownPeerAddresses.toList(growable: false)) {
        if (gen != _runGen) return;
        final parsed = InternetAddress.tryParse(peerIp);
        if (parsed != null) {
          await _sendUnicastPacket(gen, packetBytes, parsed, targetPort);
        }
      }
      return;
    }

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

      try {
        sender.send(
          packetBytes,
          InternetAddress('255.255.255.255'),
          targetPort,
        );
        sentViaInterface = true;
      } catch (_) {}

      for (final target in computeDirectedBroadcastTargets([ip])) {
        try {
          sender.send(
            packetBytes,
            InternetAddress(target),
            targetPort,
          );
          sentViaInterface = true;
        } catch (_) {}
      }
    }

    if (!sentViaInterface) {
      try {
        mainSocket.send(
          packetBytes,
          InternetAddress('255.255.255.255'),
          targetPort,
        );
      } catch (_) {}
    }

    // Also send direct unicast announcements to recently seen / paired peer IPs
    // via _unicastSender so Wi-Fi AP broadcast suppression never breaks
    // bidirectional discovery and Windows ICMP port-unreachable never disrupts
    // _listenerSocket.
    for (final peerIp in _knownPeerAddresses.toList(growable: false)) {
      if (activeAddresses.containsKey(peerIp)) continue;
      final parsed = InternetAddress.tryParse(peerIp);
      if (parsed != null) {
        await _sendUnicastPacket(gen, packetBytes, parsed, targetPort);
      }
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
    _rebindTimer?.cancel();
    _rebindTimer = null;

    _listenerSocket?.close();
    _listenerSocket = null;
    _unicastSender?.close();
    _unicastSender = null;
    _unicastSenderOpening = null;
    for (final s in _interfaceSenders.values) {
      s.close();
    }
    _interfaceSenders.clear();
    _lastSeen.clear();
    _lastUnicastEchoAt.clear();

    await _releaseLockIfHeld();
  }
}
