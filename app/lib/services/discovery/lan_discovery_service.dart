import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../core/config/app_config.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';

typedef LanPeerDiscoveredCallback = void Function(PeerDevice peer);
typedef LanPeerExpiredCallback = void Function(String deviceId);

/// UDP broadcast-based LAN peer discovery service.
class LanDiscoveryService {
  LanDiscoveryService({
    required this.onPeerDiscovered,
    required this.onPeerExpired,
  });

  final LanPeerDiscoveredCallback onPeerDiscovered;
  final LanPeerExpiredCallback onPeerExpired;

  RawDatagramSocket? _socket;
  Timer? _announceTimer;
  Timer? _cleanupTimer;
  AppSettings? _settings;
  final Map<String, DateTime> _lastSeen = {};

  bool get isRunning => _socket != null;

  Future<void> start(AppSettings settings) async {
    await stop();
    _settings = settings;

    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        settings.discoveryPort,
        reuseAddress: true,
        reusePort: false,
      );
      socket.broadcastEnabled = true;
      _socket = socket;

      socket.listen(_handleSocketEvent);
      _broadcastAnnounce();

      _announceTimer = Timer.periodic(
        ProtocolConstants.announceInterval,
        (_) => _broadcastAnnounce(),
      );
      _cleanupTimer = Timer.periodic(
        const Duration(seconds: 5),
        (_) => _evictExpiredPeers(),
      );
    } catch (_) {
      // LAN discovery is best-effort; cloud relay remains available if UDP bind fails.
    }
  }

  void _handleSocketEvent(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final datagram = _socket?.receive();
    final settings = _settings;
    if (datagram == null || settings == null) return;

    try {
      final decoded = jsonDecode(utf8.decode(datagram.data));
      if (decoded is! Map<String, dynamic>) return;
      if (decoded['type'] != 'announce') return;

      final deviceId = decoded['deviceId'] as String?;
      final roomId = decoded['roomId'] as String?;
      if (deviceId == null || deviceId.isEmpty || deviceId == settings.deviceId) {
        return;
      }
      if (roomId != settings.roomId) return;

      final httpPort = (decoded['httpPort'] as num?)?.toInt() ??
          ProtocolConstants.defaultHttpPort;
      final now = DateTime.now();
      _lastSeen[deviceId] = now;

      onPeerDiscovered(
        PeerDevice(
          deviceId: deviceId,
          deviceName: (decoded['deviceName'] as String?) ?? deviceId,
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

  void _broadcastAnnounce() {
    final socket = _socket;
    final settings = _settings;
    if (socket == null || settings == null) return;

    final packet = jsonEncode({
      'type': 'announce',
      'protocolVersion': ProtocolConstants.protocolVersion,
      'deviceId': settings.deviceId,
      'deviceName': settings.deviceName,
      'platform': PlatformAdapter.currentPlatform.wireName,
      'roomId': settings.roomId,
      'httpPort': settings.httpPort,
      'timestamp': DateTime.now().millisecondsSinceEpoch,
    });

    try {
      socket.send(
        utf8.encode(packet),
        InternetAddress('255.255.255.255'),
        settings.discoveryPort,
      );
    } catch (_) {
      // Ignore transient broadcast failures when network interface changes.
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
    _announceTimer?.cancel();
    _announceTimer = null;
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
    _socket?.close();
    _socket = null;
    _lastSeen.clear();
  }
}
