import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../core/config/app_config.dart';
import '../../core/crypto/payload_cipher.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../router/inbound_guard.dart';

typedef CloudPeersCallback = void Function(List<PeerDevice> peers);
typedef CloudIncomingCallback = FutureOr<void> Function(TransferRecord record);
typedef CloudStatusCallback = void Function(bool connected, String? error);

/// WebSocket cloud relay client with WSS enforcement, post-upgrade auth, and AEAD.
class CloudRelayService {
  CloudRelayService({
    required this.cipher,
    required this.inboundGuard,
    required this.onPeersUpdated,
    required this.onIncomingTransfer,
    required this.onStatusChanged,
  });

  final PayloadCipher cipher;
  final InboundTransferGuard inboundGuard;
  final CloudPeersCallback onPeersUpdated;
  final CloudIncomingCallback onIncomingTransfer;
  final CloudStatusCallback onStatusChanged;

  WebSocket? _socket;
  StreamSubscription<dynamic>? _sub;
  Timer? _reconnectTimer;
  AppSettings? _settings;
  bool _disposed = false;
  bool _connected = false;
  int _connectGen = 0;

  bool get isConnected => _connected;

  Future<void> start(AppSettings settings) async {
    _disposed = false;
    _settings = settings;
    final gen = ++_connectGen;
    await _disconnectOnly();
    await _connect(gen);
  }

  Future<void> _connect(int gen) async {
    final settings = _settings;
    if (_disposed || gen != _connectGen || settings == null) return;

    if (settings.relayUrl.trim().isEmpty) {
      onStatusChanged(false, null);
      return;
    }

    final validation = AppSettings.validateRelayUrl(settings.relayUrl);
    if (!validation.isValid) {
      onStatusChanged(false, validation.error);
      return;
    }

    WebSocket? ws;
    try {
      final roomToken = await cipher.deriveRelayRoomToken(
        pairKey: settings.pairKey,
        roomId: settings.roomId,
      );
      final deviceAuth = await cipher.deriveDeviceAuthToken(
        deviceSecret: settings.deviceSecret,
        roomId: settings.roomId,
        deviceId: settings.deviceId,
      );

      ws = await WebSocket.connect(validation.uri!.toString())
          .timeout(const Duration(seconds: 5));

      if (_disposed || gen != _connectGen) {
        await ws.close();
        return;
      }

      ws.pingInterval = const Duration(seconds: 20);
      ws.add(jsonEncode({
        'type': 'auth',
        'protocolVersion': ProtocolConstants.protocolVersion,
        'roomId': settings.roomId,
        'roomToken': roomToken,
        'deviceId': settings.deviceId,
        'deviceAuth': deviceAuth,
        'deviceName': settings.deviceName,
        'platform': PlatformAdapter.currentPlatform.wireName,
      }));

      _socket = ws;
      _connected = true;
      onStatusChanged(true, null);

      _sub = ws.listen(
        (raw) => _handleMessage(raw, gen),
        onError: (Object _) => _handleDisconnect(gen, '云端中转连接异常'),
        onDone: () => _handleDisconnect(gen, null),
      );
    } catch (_) {
      await ws?.close();
      if (gen == _connectGen) {
        _handleDisconnect(gen, '未连接到云端中转服务（局域网直连仍可用）');
      }
    }
  }

  Future<void> _handleMessage(dynamic raw, int gen) async {
    final settings = _settings;
    if (gen != _connectGen || settings == null || raw is! String) return;

    try {
      final map = jsonDecode(raw);
      if (map is! Map<String, dynamic>) return;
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
        final payload = map['payload'];
        if (payload is! Map<String, dynamic>) return;

        final decision = await inboundGuard.verifyAndAccept(
          message: payload,
          settings: settings,
          channel: TransportChannel.cloud,
        );
        if (decision.status == InboundStatus.accepted &&
            decision.record != null) {
          await onIncomingTransfer(decision.record!);
        }
      }
    } catch (_) {
      // Drop malformed frames.
    }
  }

  Future<bool> sendTextRelay({
    required AppSettings settings,
    required String transferId,
    required String text,
    String? targetDeviceId,
  }) async {
    final ws = _socket;
    if (!_connected || ws == null) return false;

    try {
      final recipientId = targetDeviceId ?? '';
      final sentAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      final metadata = TransferAuthMetadata(
        protocolVersion: ProtocolConstants.protocolVersion,
        roomId: settings.roomId,
        senderId: settings.deviceId,
        recipientId: recipientId,
        transferId: transferId,
        kind: 'text',
        sentAtMs: sentAtMs,
      );
      final envelope = await cipher.encryptText(
        plaintext: text,
        pairKey: settings.pairKey,
        metadata: metadata,
      );

      final frame = jsonEncode({
        'type': 'relay',
        'protocolVersion': ProtocolConstants.protocolVersion,
        'roomId': settings.roomId,
        'targetDeviceId': recipientId,
        'payload': {
          'protocolVersion': ProtocolConstants.protocolVersion,
          'id': transferId,
          'roomId': settings.roomId,
          'senderId': settings.deviceId,
          'senderName': settings.deviceName,
          'senderPlatform': PlatformAdapter.currentPlatform.wireName,
          'recipientId': recipientId,
          'kind': 'text',
          'sentAtMs': sentAtMs,
          'envelope': envelope.toJson(),
        },
      });

      ws.add(frame);
      return true;
    } catch (_) {
      return false;
    }
  }

  void _handleDisconnect(int gen, String? error) {
    if (gen != _connectGen) return;
    _connected = false;
    final sub = _sub;
    final sock = _socket;
    _sub = null;
    _socket = null;
    unawaited(sub?.cancel());
    unawaited(sock?.close());

    onPeersUpdated(const []);
    onStatusChanged(false, error);

    if (!_disposed) {
      _reconnectTimer?.cancel();
      _reconnectTimer = Timer(const Duration(seconds: 6), () {
        if (!_disposed && gen == _connectGen) {
          unawaited(_connect(gen));
        }
      });
    }
  }

  Future<void> _disconnectOnly() async {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    final sub = _sub;
    final sock = _socket;
    _sub = null;
    _socket = null;
    _connected = false;
    await sub?.cancel();
    await sock?.close();
  }

  Future<void> stop() async {
    _disposed = true;
    _connectGen++;
    await _disconnectOnly();
  }
}
