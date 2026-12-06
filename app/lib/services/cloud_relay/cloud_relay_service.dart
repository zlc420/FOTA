import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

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

enum CloudSendOutcome {
  delivered,
  failed,
}

class _PendingCloudAck {
  _PendingCloudAck() : completer = Completer<bool>();
  final Completer<bool> completer;

  void completeIfPending(bool value) {
    if (!completer.isCompleted) {
      completer.complete(value);
    }
  }
}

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
/// post-upgrade auth, end-to-end Ed25519 delivery ACKs, and jittered exponential backoff.
class CloudRelayService {
  CloudRelayService({
    required this.cipher,
    required this.inboundGuard,
    required this.onPeersUpdated,
    required this.onIncomingTransfer,
    required this.onStatusChanged,
    this.isGenerationValid,
    this.httpClientFactory,
    this.ackTimeout = ProtocolConstants.cloudAckTimeout,
    this.maxSendAttempts = ProtocolConstants.cloudMaxSendAttempts,
    Random? random,
  }) : _rng = random ?? Random.secure();

  final PayloadCipher cipher;
  final InboundTransferGuard inboundGuard;
  final CloudPeersCallback onPeersUpdated;
  final CloudIncomingCallback onIncomingTransfer;
  final CloudStatusCallback onStatusChanged;
  final bool Function(int capturedGen)? isGenerationValid;
  final HttpClient Function()? httpClientFactory;
  final Duration ackTimeout;
  final int maxSendAttempts;
  final Random _rng;

  WebSocket? _socket;
  HttpClient? _activeHttpClient;
  StreamSubscription<dynamic>? _sub;
  Timer? _reconnectTimer;
  AppSettings? _settings;
  int _settingsGeneration = 0;
  bool _disposed = false;
  bool _connected = false;
  bool _connecting = false;
  int _connectGen = 0;
  int _reconnectAttempts = 0;
  final Map<String, _PendingCloudAck> _pendingAcks = {};

  bool get isConnected => _connected;
  int get reconnectAttempts => _reconnectAttempts;

  /// Computes exponential backoff (`1s * 2^attempt`, capped at `60s`) with `±20%` jitter.
  static Duration computeReconnectDelay(int attempt, {Random? random}) {
    final rng = random ?? Random.secure();
    final minMs = ProtocolConstants.reconnectMinDelay.inMilliseconds;
    final maxMs = ProtocolConstants.reconnectMaxDelay.inMilliseconds;
    final shift = attempt < 0 ? 0 : (attempt > 6 ? 6 : attempt);
    final baseMs = min(maxMs, minMs * (1 << shift));
    final jitterFactor = 0.8 + (rng.nextDouble() * 0.4); // [0.8, 1.2)
    final jitteredMs = (baseMs * jitterFactor).round().clamp(minMs, maxMs);
    return Duration(milliseconds: jitteredMs);
  }

  Future<void> start(
    AppSettings settings, {
    int settingsGeneration = 0,
  }) async {
    _disposed = false;
    _settings = settings;
    _settingsGeneration = settingsGeneration;
    _reconnectAttempts = 0;
    final gen = ++_connectGen;
    await _disconnectOnly();
    await _connect(gen, settings, settingsGeneration);
  }

  /// Triggered on app foreground resume to bypass long backoff timers when disconnected,
  /// without aborting an already in-flight connection attempt.
  Future<void> reconnectIfNeeded() async {
    final settings = _settings;
    if (_disposed || _connected || _connecting || settings == null) return;
    if (settings.relayUrl.trim().isEmpty) return;

    _reconnectAttempts = 0;
    final connGen = _settingsGeneration;
    final gen = ++_connectGen;
    await _disconnectOnly();
    await _connect(gen, settings, connGen);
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

    _connecting = true;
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
        if (gen == _connectGen) {
          _connecting = false;
        }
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
      _connecting = false;
      _connected = true;
      onStatusChanged(true, null);

      _sub = ws.listen(
        (raw) => _handleMessage(raw, gen, connSettings, connGeneration, ws!),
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
        _connecting = false;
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
    WebSocket activeWs,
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
        // Server accepted our auth frame and delivered room roster: reset backoff.
        _reconnectAttempts = 0;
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
        _reconnectAttempts = 0;
        final genValid = isGenerationValid;
        final outerFromDeviceId = map['fromDeviceId'] as String?;
        final payload = map['payload'];
        if (payload is! Map<String, dynamic>) return;

        final frameKind = (payload['frameKind'] as String?) ?? 'transfer';
        if (frameKind == 'ack') {
          await _handleAckPayload(
            payload: payload,
            outerFromDeviceId: outerFromDeviceId,
            connSettings: connSettings,
            connGeneration: connGeneration,
            gen: gen,
          );
          return;
        }

        if (frameKind != 'transfer') return;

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
          await _sendSignedCloudAck(
            ws: activeWs,
            gen: gen,
            connSettings: connSettings,
            connGeneration: connGeneration,
            originalSenderId: decision.senderId!,
            transferId: decision.transferId!,
            status: 'received',
          );
        } else if (decision.status == InboundStatus.duplicate &&
            decision.senderId != null &&
            decision.transferId != null) {
          await _sendSignedCloudAck(
            ws: activeWs,
            gen: gen,
            connSettings: connSettings,
            connGeneration: connGeneration,
            originalSenderId: decision.senderId!,
            transferId: decision.transferId!,
            status: 'duplicate',
          );
        }
      }
    } catch (_) {
      // Drop malformed frames.
    }
  }

  Future<void> _sendSignedCloudAck({
    required WebSocket ws,
    required int gen,
    required AppSettings connSettings,
    required int connGeneration,
    required String originalSenderId,
    required String transferId,
    required String status,
  }) async {
    if (gen != _connectGen ||
        !_connected ||
        _socket != ws ||
        _settings != connSettings ||
        _settingsGeneration != connGeneration) {
      return;
    }

    try {
      final ackAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      final ackMeta = CloudAckMetadata(
        protocolVersion: ProtocolConstants.protocolVersion,
        roomId: connSettings.roomId,
        senderId: originalSenderId,
        receiverId: connSettings.deviceId,
        transferId: transferId,
        status: status,
        ackAtMs: ackAtMs,
      );
      final signature = await cipher.signCloudAck(
        signingSeed: connSettings.deviceSigningSeed,
        ack: ackMeta,
      );
      if (gen != _connectGen || !_connected || _socket != ws) return;

      ws.add(jsonEncode({
        'type': 'relay',
        'protocolVersion': ProtocolConstants.protocolVersion,
        'roomId': connSettings.roomId,
        'targetDeviceId': originalSenderId,
        'payload': {
          'frameKind': 'ack',
          'protocolVersion': ProtocolConstants.protocolVersion,
          'roomId': connSettings.roomId,
          'id': transferId,
          'senderId': originalSenderId,
          'receiverId': connSettings.deviceId,
          'status': status,
          'ackAtMs': ackAtMs,
          'signature': signature,
        },
      }));
    } catch (_) {
      // Ignore transient ACK write errors; sender retry will re-request ACK.
    }
  }

  Future<void> _handleAckPayload({
    required Map<String, dynamic> payload,
    required String? outerFromDeviceId,
    required AppSettings connSettings,
    required int connGeneration,
    required int gen,
  }) async {
    final genValid = isGenerationValid;
    if (gen != _connectGen ||
        _settings != connSettings ||
        _settingsGeneration != connGeneration ||
        (genValid != null && !genValid(connGeneration))) {
      return;
    }

    final version = payload['protocolVersion'];
    final roomId = payload['roomId'];
    final ackId = payload['id'];
    final senderId = payload['senderId'];
    final receiverId = payload['receiverId'];
    final status = payload['status'];
    final ackAtMs = payload['ackAtMs'];
    final signature = payload['signature'];

    if (version != ProtocolConstants.protocolVersion ||
        roomId != connSettings.roomId ||
        senderId != connSettings.deviceId ||
        ackId is! String ||
        !AppSettings.isValidIdentifier(ackId) ||
        receiverId is! String ||
        !AppSettings.isValidIdentifier(receiverId) ||
        outerFromDeviceId == null ||
        outerFromDeviceId != receiverId ||
        (status != 'received' && status != 'duplicate') ||
        ackAtMs is! int ||
        signature is! String ||
        signature.isEmpty) {
      return;
    }

    final pendingKey = '$connGeneration|$receiverId|$ackId';
    final pending = _pendingAcks[pendingKey];
    if (pending == null) {
      return; // Ignore unsolicited ACKs
    }

    final trustedPeer = connSettings.trustedPeers[receiverId];
    if (trustedPeer == null) return;

    final nowUtc = DateTime.now().toUtc();
    final ackTime = DateTime.fromMillisecondsSinceEpoch(ackAtMs, isUtc: true);
    if (nowUtc.difference(ackTime).abs() >
        ProtocolConstants.messageFreshnessWindow) {
      return;
    }

    try {
      await cipher.verifyCloudAckSignature(
        publicKey: trustedPeer.publicKey,
        signature: signature,
        ack: CloudAckMetadata(
          protocolVersion: ProtocolConstants.protocolVersion,
          roomId: connSettings.roomId,
          senderId: connSettings.deviceId,
          receiverId: receiverId,
          transferId: ackId,
          status: status as String,
          ackAtMs: ackAtMs,
        ),
      );
      if (gen == _connectGen &&
          _settings == connSettings &&
          _settingsGeneration == connGeneration) {
        pending.completeIfPending(true);
      }
    } catch (_) {
      // Ignore forged/invalid ACK and keep waiting for legitimate peer ACK.
    }
  }

  /// Sends an E2EE transfer over Cloud Relay and awaits an Ed25519-signed peer
  /// ACK (`received` or `duplicate`), retrying with the identical [transferId]
  /// and ciphertext on timeout.
  Future<CloudSendOutcome> sendTextRelayWithAck({
    required AppSettings settings,
    required String transferId,
    required String text,
    required String targetDeviceId,
    int expectedGeneration = 0,
    void Function()? onSubmitted,
  }) async {
    if (!_connected ||
        _socket == null ||
        _settings != settings ||
        _settingsGeneration != expectedGeneration) {
      return CloudSendOutcome.failed;
    }
    if (!settings.trustedPeers.containsKey(targetDeviceId)) {
      return CloudSendOutcome.failed;
    }

    final String frame;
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

      frame = jsonEncode({
        'type': 'relay',
        'protocolVersion': ProtocolConstants.protocolVersion,
        'roomId': settings.roomId,
        'targetDeviceId': targetDeviceId,
        'payload': {
          'frameKind': 'transfer',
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
    } catch (_) {
      return CloudSendOutcome.failed;
    }

    final pendingKey = '$expectedGeneration|$targetDeviceId|$transferId';
    final pending = _PendingCloudAck();
    _pendingAcks[pendingKey] = pending;
    var reportedSubmitted = false;

    try {
      for (var attempt = 0; attempt < maxSendAttempts; attempt++) {
        final ws = _socket;
        if (!_connected ||
            ws == null ||
            _settings != settings ||
            _settingsGeneration != expectedGeneration) {
          return CloudSendOutcome.failed;
        }

        try {
          ws.add(frame);
          if (!reportedSubmitted) {
            reportedSubmitted = true;
            onSubmitted?.call();
          }

          final acked = await pending.completer.future.timeout(ackTimeout);
          return acked ? CloudSendOutcome.delivered : CloudSendOutcome.failed;
        } on TimeoutException {
          // Proceed to next retry attempt using the identical transferId & frame.
        } catch (_) {
          return CloudSendOutcome.failed;
        }
      }
      return CloudSendOutcome.failed;
    } finally {
      if (identical(_pendingAcks[pendingKey], pending)) {
        _pendingAcks.remove(pendingKey);
      }
    }
  }

  void _failAllPendingAcks() {
    final entries = _pendingAcks.values.toList(growable: false);
    _pendingAcks.clear();
    for (final p in entries) {
      p.completeIfPending(false);
    }
  }

  void _handleDisconnect(
    int gen,
    AppSettings connSettings,
    int connGeneration,
    String? error,
  ) {
    if (gen != _connectGen) return;
    _connecting = false;
    _connected = false;
    _failAllPendingAcks();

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
      final delay = computeReconnectDelay(_reconnectAttempts, random: _rng);
      _reconnectAttempts++;
      _reconnectTimer = Timer(delay, () {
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
    _failAllPendingAcks();
    final sub = _sub;
    final sock = _socket;
    final hc = _activeHttpClient;
    _sub = null;
    _socket = null;
    _activeHttpClient = null;
    _connecting = false;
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
