import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../core/config/app_config.dart';
import '../../core/crypto/payload_cipher.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';

typedef CloudPeersCallback = void Function(List<PeerDevice> peers);
typedef CloudIncomingCallback = void Function(TransferRecord record);
typedef CloudStatusCallback = void Function(bool connected, String? error);

/// WebSocket cloud relay client for cross-network encrypted transfers.
class CloudRelayService {
  CloudRelayService({
    required this.cipher,
    required this.onPeersUpdated,
    required this.onIncomingTransfer,
    required this.onStatusChanged,
  });

  final PayloadCipher cipher;
  final CloudPeersCallback onPeersUpdated;
  final CloudIncomingCallback onIncomingTransfer;
  final CloudStatusCallback onStatusChanged;

  WebSocket? _socket;
  StreamSubscription<dynamic>? _sub;
  Timer? _reconnectTimer;
  AppSettings? _settings;
  bool _disposed = false;
  bool _connected = false;

  bool get isConnected => _connected;

  Future<void> start(AppSettings settings) async {
    _disposed = false;
    _settings = settings;
    await _disconnectOnly();
    await _connect();
  }

  Future<void> _connect() async {
    final settings = _settings;
    if (_disposed || settings == null || settings.relayUrl.trim().isEmpty) {
      onStatusChanged(false, null);
      return;
    }

    try {
      final base = Uri.parse(settings.relayUrl.trim());
      final uri = base.replace(
        queryParameters: {
          ...base.queryParameters,
          'room': settings.roomId,
          'deviceId': settings.deviceId,
          'deviceName': settings.deviceName,
          'platform': PlatformAdapter.currentPlatform.wireName,
        },
      );

      final ws = await WebSocket.connect(uri.toString())
          .timeout(const Duration(seconds: 5));
      ws.pingInterval = const Duration(seconds: 20);
      _socket = ws;
      _connected = true;
      onStatusChanged(true, null);

      _sub = ws.listen(
        _handleMessage,
        onError: (Object err) {
          _handleDisconnect('云端中转连接异常');
        },
        onDone: () {
          _handleDisconnect(null);
        },
      );
    } catch (_) {
      _handleDisconnect('未连接到云端中转服务（局域网直连仍可用）');
    }
  }

  void _handleMessage(dynamic raw) {
    final settings = _settings;
    if (settings == null || raw is! String) return;

    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final type = map['type'] as String?;

      if (type == 'peers') {
        final rawPeers = (map['peers'] as List<dynamic>?) ?? const [];
        final peers = <PeerDevice>[];
        for (final item in rawPeers) {
          if (item is! Map<String, dynamic>) continue;
          final id = item['deviceId'] as String?;
          if (id == null || id.isEmpty || id == settings.deviceId) continue;
          peers.add(
            PeerDevice(
              deviceId: id,
              deviceName: (item['deviceName'] as String?) ?? id,
              platform: DevicePlatform.fromWire(item['platform'] as String?),
              cloudOnline: true,
            ),
          );
        }
        onPeersUpdated(peers);
        return;
      }

      if (type == 'relay') {
        final payload = map['payload'] as Map<String, dynamic>?;
        if (payload == null) return;

        final encrypted = (payload['encrypted'] as bool?) ?? true;
        final encoded = (payload['data'] as String?) ?? '';
        final text = encrypted
            ? cipher.decryptText(encoded, settings.pairKey)
            : encoded;

        final record = TransferRecord(
          id: (payload['id'] as String?) ??
              'cloud-${DateTime.now().millisecondsSinceEpoch}',
          direction: TransferDirection.received,
          kind: TransferKind.text,
          channel: TransportChannel.cloud,
          peerName: (payload['senderName'] as String?) ?? '云端设备',
          content: text,
          createdAt: DateTime.now(),
        );
        onIncomingTransfer(record);
      }
    } catch (_) {
      // Ignore invalid frames.
    }
  }

  bool sendTextRelay({
    required AppSettings settings,
    required String transferId,
    required String text,
    String? targetDeviceId,
  }) {
    final ws = _socket;
    if (!_connected || ws == null) return false;

    final envelope = jsonEncode({
      'type': 'relay',
      'roomId': settings.roomId,
      'targetDeviceId': targetDeviceId ?? '',
      'payload': {
        'id': transferId,
        'senderName': settings.deviceName,
        'kind': 'text',
        'encrypted': true,
        'data': cipher.encryptText(text, settings.pairKey),
        'createdAt': DateTime.now().toUtc().toIso8601String(),
      },
    });

    try {
      ws.add(envelope);
      return true;
    } catch (_) {
      return false;
    }
  }

  void _handleDisconnect(String? error) {
    _connected = false;
    onPeersUpdated(const []);
    onStatusChanged(false, error);

    if (!_disposed) {
      _reconnectTimer?.cancel();
      _reconnectTimer = Timer(const Duration(seconds: 6), _connect);
    }
  }

  Future<void> _disconnectOnly() async {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _sub?.cancel();
    _sub = null;
    await _socket?.close();
    _socket = null;
    _connected = false;
  }

  Future<void> stop() async {
    _disposed = true;
    await _disconnectOnly();
  }
}
