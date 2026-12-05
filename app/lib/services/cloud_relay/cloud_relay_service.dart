import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../core/config/app_config.dart';
import '../../core/crypto/payload_cipher.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../router/inbound_guard.dart';

typedef CloudPeersCallback = void Function(List<PeerDevice> peers);
typedef CloudIncomingCallback = FutureOr<void> Function(
  TransferRecord record,
  int capturedGeneration,
);
typedef CloudStatusCallback = void Function(bool connected, String? error);

/// Wraps [HttpClient] so WebSocket upgrade requests NEVER follow HTTP redirects.
class _NoRedirectHttpClient implements HttpClient {
  _NoRedirectHttpClient(this._inner);

  final HttpClient _inner;

  Future<HttpClientRequest> _disableRedirects(
    Future<HttpClientRequest> futureReq,
  ) async {
    final req = await futureReq;
    req.followRedirects = false;
    req.maxRedirects = 0;
    return req;
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _disableRedirects(_inner.openUrl(method, url));

  @override
  Future<HttpClientRequest> open(
    String method,
    String host,
    int port,
    String path,
  ) =>
      _disableRedirects(_inner.open(method, host, port, path));

  @override
  Future<HttpClientRequest> getUrl(Uri url) =>
      _disableRedirects(_inner.getUrl(url));

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// WebSocket cloud relay client with WSS enforcement, redirect prohibition,
/// post-upgrade auth, outer-to-inner sender binding, and bounded payload size.
class CloudRelayService {
  CloudRelayService({
    required this.cipher,
    required this.inboundGuard,
    required this.onPeersUpdated,
    required this.onIncomingTransfer,
    required this.onStatusChanged,
    this.isGenerationValid,
    this.httpClientFactory,
  });

  final PayloadCipher cipher;
  final InboundTransferGuard inboundGuard;
  final CloudPeersCallback onPeersUpdated;
  final CloudIncomingCallback onIncomingTransfer;
  final CloudStatusCallback onStatusChanged;
  final bool Function(int capturedGen)? isGenerationValid;
  final HttpClient Function()? httpClientFactory;

  WebSocket? _socket;
  HttpClient? _activeHttpClient;
  StreamSubscription<dynamic>? _sub;
  Timer? _reconnectTimer;
  AppSettings? _settings;
  int _settingsGeneration = 0;
  bool _disposed = false;
  bool _connected = false;
  int _connectGen = 0;

  bool get isConnected => _connected;

  Future<void> start(
    AppSettings settings, {
    int settingsGeneration = 0,
  }) async {
    _disposed = false;
    _settings = settings;
    _settingsGeneration = settingsGeneration;
    final gen = ++_connectGen;
    await _disconnectOnly();
    await _connect(gen, settings, settingsGeneration);
  }

  Future<void> _connect(
    int gen,
    AppSettings connSettings,
    int connGeneration,
  ) async {
    if (_disposed ||
        gen != _connectGen ||
        _settings != connSettings ||
        _settingsGeneration != connGeneration) {
      return;
    }

    if (connSettings.relayUrl.trim().isEmpty) {
      onStatusChanged(false, null);
      return;
    }

    final validation = AppSettings.validateRelayUrl(connSettings.relayUrl);
    if (!validation.isValid) {
      onStatusChanged(false, validation.error);
      return;
    }

    WebSocket? ws;
    final rawHttpClient =
        (httpClientFactory != null ? httpClientFactory!() : HttpClient())
          ..connectionTimeout = const Duration(seconds: 5);
    final noRedirectClient = _NoRedirectHttpClient(rawHttpClient);

    try {
      final roomToken = await cipher.deriveRelayRoomToken(
        pairKey: connSettings.pairKey,
        roomId: connSettings.roomId,
      );
      final deviceAuth = await cipher.deriveDeviceAuthToken(
        deviceSecret: connSettings.deviceSecret,
        roomId: connSettings.roomId,
        deviceId: connSettings.deviceId,
      );
      final publicKey = await cipher.derivePublicKey(
        connSettings.deviceSigningSeed,
      );

      ws = await WebSocket.connect(
        validation.uri!.toString(),
        customClient: noRedirectClient,
        maxPayloadLength: ProtocolConstants.maxWsPayloadBytes,
      ).timeout(const Duration(seconds: 5));

      if (_disposed ||
          gen != _connectGen ||
          _settings != connSettings ||
          _settingsGeneration != connGeneration) {
        await ws.close();
        rawHttpClient.close(force: true);
        return;
      }

      ws.pingInterval = const Duration(seconds: 20);
      ws.add(jsonEncode({
        'type': 'auth',
        'protocolVersion': ProtocolConstants.protocolVersion,
        'roomId': connSettings.roomId,
        'roomToken': roomToken,
        'deviceId': connSettings.deviceId,
        'deviceAuth': deviceAuth,
        'publicKey': publicKey,
        'deviceName': connSettings.deviceName,
        'platform': PlatformAdapter.currentPlatform.wireName,
      }));

      _socket = ws;
      _activeHttpClient = rawHttpClient;
      _connected = true;
      onStatusChanged(true, null);

      _sub = ws.listen(
        (raw) => _handleMessage(raw, gen, connSettings, connGeneration),
        onError: (Object _) => _handleDisconnect(
          gen,
          connSettings,
          connGeneration,
          '云端中转连接异常',
        ),
        onDone: () => _handleDisconnect(gen, connSettings, connGeneration, null),
      );
    } catch (_) {
      await ws?.close();
      rawHttpClient.close(force: true);
      if (gen == _connectGen) {
        _handleDisconnect(
          gen,
          connSettings,
          connGeneration,
          '未连接到云端中转服务（局域网直连仍可用）',
        );
      }
    }
  }

  Future<void> _handleMessage(
    dynamic raw,
    int gen,
    AppSettings connSettings,
    int connGeneration,
  ) async {
    if (gen != _connectGen ||
        _settings != connSettings ||
        _settingsGeneration != connGeneration ||
        raw is! String) {
      return;
    }
    if (raw.length > ProtocolConstants.maxWsPayloadBytes) {
      return;
    }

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
          if (id == null || id.isEmpty || id == connSettings.deviceId) continue;
          final trusted = connSettings.trustedPeers[id];
          peers.add(
            PeerDevice(
              deviceId: id,
              deviceName: trusted?.displayName ??
                  (item['deviceName'] as String?) ??
                  id,
              platform: DevicePlatform.fromWire(item['platform'] as String?),
              cloudOnline: true,
            ),
          );
        }
        onPeersUpdated(peers);
        return;
      }

      if (type == 'relay') {
        final genValid = isGenerationValid;
        final outerFromDeviceId = map['fromDeviceId'] as String?;
        final payload = map['payload'];
        if (payload is! Map<String, dynamic>) return;

        final decision = await inboundGuard.verifyAndAccept(
          message: payload,
          settings: connSettings,
          channel: TransportChannel.cloud,
          authenticatedOuterSenderId: outerFromDeviceId,
          isGenerationCurrent: () =>
              gen == _connectGen &&
              _settings == connSettings &&
              _settingsGeneration == connGeneration &&
              (genValid == null || genValid(connGeneration)),
        );
        if (decision.status == InboundStatus.accepted &&
            decision.record != null) {
          await onIncomingTransfer(decision.record!, connGeneration);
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
    required String targetDeviceId,
  }) async {
    final ws = _socket;
    if (!_connected || ws == null) return false;
    if (!settings.trustedPeers.containsKey(targetDeviceId)) return false;

    try {
      final sentAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      final metadata = TransferAuthMetadata(
        protocolVersion: ProtocolConstants.protocolVersion,
        roomId: settings.roomId,
        senderId: settings.deviceId,
        recipientId: targetDeviceId,
        transferId: transferId,
        kind: 'text',
        sentAtMs: sentAtMs,
      );
      final envelope = await cipher.encryptText(
        plaintext: text,
        pairKey: settings.pairKey,
        metadata: metadata,
      );
      final senderSignature = await cipher.signTransfer(
        signingSeed: settings.deviceSigningSeed,
        metadata: metadata,
        envelope: envelope,
      );

      final frame = jsonEncode({
        'type': 'relay',
        'protocolVersion': ProtocolConstants.protocolVersion,
        'roomId': settings.roomId,
        'targetDeviceId': targetDeviceId,
        'payload': {
          'protocolVersion': ProtocolConstants.protocolVersion,
          'id': transferId,
          'roomId': settings.roomId,
          'senderId': settings.deviceId,
          'senderPlatform': PlatformAdapter.currentPlatform.wireName,
          'recipientId': targetDeviceId,
          'kind': 'text',
          'sentAtMs': sentAtMs,
          'senderSignature': senderSignature,
          'envelope': envelope.toJson(),
        },
      });

      ws.add(frame);
      return true;
    } catch (_) {
      return false;
    }
  }

  void _handleDisconnect(
    int gen,
    AppSettings connSettings,
    int connGeneration,
    String? error,
  ) {
    if (gen != _connectGen) return;
    _connected = false;
    final sub = _sub;
    final sock = _socket;
    final hc = _activeHttpClient;
    _sub = null;
    _socket = null;
    _activeHttpClient = null;
    unawaited(sub?.cancel());
    unawaited(sock?.close());
    hc?.close(force: true);

    onPeersUpdated(const []);
    onStatusChanged(false, error);

    if (!_disposed) {
      _reconnectTimer?.cancel();
      _reconnectTimer = Timer(const Duration(seconds: 6), () {
        if (!_disposed &&
            gen == _connectGen &&
            _settings == connSettings &&
            _settingsGeneration == connGeneration) {
          unawaited(_connect(gen, connSettings, connGeneration));
        }
      });
    }
  }

  Future<void> _disconnectOnly() async {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    final sub = _sub;
    final sock = _socket;
    final hc = _activeHttpClient;
    _sub = null;
    _socket = null;
    _activeHttpClient = null;
    _connected = false;
    await sub?.cancel();
    await sock?.close();
    hc?.close(force: true);
  }

  Future<void> stop() async {
    _disposed = true;
    _connectGen++;
    await _disconnectOnly();
  }
}
