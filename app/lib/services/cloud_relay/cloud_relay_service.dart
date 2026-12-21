import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../core/config/app_config.dart';
import '../../core/crypto/payload_cipher.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../file_transfer/file_transfer_manager.dart';
import '../router/inbound_guard.dart';

typedef CloudPeersCallback = void Function(List<PeerDevice> peers);
typedef CloudIncomingCallback = FutureOr<void> Function(
  TransferRecord record,
  int capturedGeneration,
);
typedef CloudStatusCallback = void Function(bool connected, String? error);

enum CloudSendOutcome {
  delivered,
  storedOffline,
  failed,
}

class _PendingCloudAck {
  _PendingCloudAck({
    this.expectedTotalChunks,
    this.expectedFileSha256,
  }) : completer = Completer<bool>();

  final Completer<bool> completer;
  final int? expectedTotalChunks;
  final String? expectedFileSha256;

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
    this.inboundFileCoordinator,
    this.isGenerationValid,
    this.httpClientFactory,
    this.onInboundActivityStart,
    this.onInboundActivityEnd,
    this.ackTimeout = ProtocolConstants.cloudAckTimeout,
    this.fileChunkAckTimeout = ProtocolConstants.cloudFileChunkAckTimeout,
    this.maxSendAttempts = ProtocolConstants.cloudMaxSendAttempts,
    Random? random,
  }) : _rng = random ?? Random.secure();

  final PayloadCipher cipher;
  final InboundTransferGuard inboundGuard;
  final CloudPeersCallback onPeersUpdated;
  final CloudIncomingCallback onIncomingTransfer;
  final CloudStatusCallback onStatusChanged;
  final InboundFileCoordinator? inboundFileCoordinator;
  final void Function()? onInboundActivityStart;
  final void Function()? onInboundActivityEnd;
  final bool Function(int capturedGen)? isGenerationValid;
  final HttpClient Function()? httpClientFactory;
  final Duration ackTimeout;
  final Duration fileChunkAckTimeout;
  final int maxSendAttempts;
  final Random _rng;

  WebSocket? _socket;
  HttpClient? _activeHttpClient;
  StreamSubscription<dynamic>? _sub;
  Timer? _reconnectTimer;
  AppSettings? _settings;
  int _settingsGeneration = 0;
  bool _disposed = false;
  bool _suspended = false;
  bool _connected = false;
  bool _connecting = false;
  int _connectGen = 0;
  int _reconnectAttempts = 0;
  final Map<String, _PendingCloudAck> _pendingAcks = {};
  final Map<String, Completer<bool>> _pendingInboxStores = {};

  bool get isConnected => _connected;
  bool get isSuspended => _suspended;
  bool get hasReconnectTimer => _reconnectTimer != null;
  int get reconnectAttempts => _reconnectAttempts;

  /// Updates the live settings snapshot in-place when non-network preferences
  /// (e.g. `autoCopyIncomingText`, `minimizeToTray`, `enableGlobalHotkey`) change
  /// without tearing down the active WebSocket session.
  void syncSettingsSnapshot(
    AppSettings updated, {
    required int expectedGeneration,
  }) {
    if (!_disposed &&
        _settings != null &&
        _settingsGeneration == expectedGeneration) {
      _settings = updated;
    }
  }

  bool _isCompatibleActiveSession(
    AppSettings callerSettings,
    int expectedGeneration, {
    String? targetDeviceId,
  }) {
    final active = _settings;
    final genValid = isGenerationValid;
    return !_disposed &&
        _connected &&
        _socket != null &&
        active != null &&
        _settingsGeneration == expectedGeneration &&
        (genValid == null || genValid(expectedGeneration)) &&
        active.routePreference != TransferRoutePreference.lanOnly &&
        active.roomId == callerSettings.roomId &&
        active.pairKey == callerSettings.pairKey &&
        active.deviceId == callerSettings.deviceId &&
        (targetDeviceId == null ||
            active.trustedPeers.containsKey(targetDeviceId));
  }

  /// Immediately aborts any in-flight outbound Cloud ACK waiters when pairing
  /// credentials, route preferences, or trusted peers change.
  void abortActiveOutboundTransfers() {
    _failAllPendingAcks();
  }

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
    _suspended = false;
    _settings = settings;
    _settingsGeneration = settingsGeneration;
    _reconnectAttempts = 0;
    final gen = ++_connectGen;
    await _disconnectOnly();
    await _connect(gen, settingsGeneration);
  }

  /// Suspends the WebSocket connection and disables automatic reconnect timers
  /// for low-power background mode (messages are held by server Offline Inbox).
  Future<void> suspend() async {
    if (_suspended) return;
    _suspended = true;
    _connectGen++;
    await _disconnectOnly();
    onPeersUpdated(const []);
    onStatusChanged(false, null);
  }

  /// Resumes from low-power suspend mode and immediately reconnects so the
  /// server drains any queued Offline Inbox frames.
  Future<void> resume() async {
    if (!_suspended) return;
    _suspended = false;
    await reconnectIfNeeded();
  }

  /// Triggered on app foreground resume to bypass long backoff timers when disconnected,
  /// without aborting an already in-flight connection attempt.
  Future<void> reconnectIfNeeded() async {
    final settings = _settings;
    if (_disposed || _suspended || _connected || _connecting || settings == null) {
      return;
    }
    if (settings.relayUrl.trim().isEmpty) return;

    _reconnectAttempts = 0;
    final connGen = _settingsGeneration;
    final gen = ++_connectGen;
    await _disconnectOnly();
    await _connect(gen, connGen);
  }

  Future<void> _connect(
    int gen,
    int connGeneration,
  ) async {
    final connSettings = _settings;
    if (_disposed ||
        _suspended ||
        gen != _connectGen ||
        connSettings == null ||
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

      final currentSettings = _settings;
      if (_disposed ||
          gen != _connectGen ||
          currentSettings == null ||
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
        'roomId': currentSettings.roomId,
        'roomToken': roomToken,
        'deviceId': currentSettings.deviceId,
        'deviceAuth': deviceAuth,
        'publicKey': publicKey,
        'deviceName': currentSettings.deviceName,
        'platform': PlatformAdapter.currentPlatform.wireName,
      }));

      _socket = ws;
      _activeHttpClient = rawHttpClient;
      _connecting = false;
      _connected = true;
      onStatusChanged(true, null);

      _sub = ws.listen(
        (raw) => _handleMessage(raw, gen, connGeneration, ws!),
        onError: (Object _) => _handleDisconnect(
          gen,
          connGeneration,
          '云端中转连接异常',
        ),
        onDone: () => _handleDisconnect(gen, connGeneration, null),
      );
    } catch (_) {
      await ws?.close();
      rawHttpClient.close(force: true);
      if (gen == _connectGen) {
        _connecting = false;
        _handleDisconnect(
          gen,
          connGeneration,
          '未连接到云端中转服务（局域网直连仍可用）',
        );
      }
    }
  }

  Future<Map<String, dynamic>> _sealPayload({
    required AppSettings settings,
    required String targetDeviceId,
    required Map<String, dynamic> innerPayload,
  }) async {
    final envelope = await cipher.sealCloudPayload(
      payload: innerPayload,
      pairKey: settings.pairKey,
      roomId: settings.roomId,
      senderId: settings.deviceId,
      recipientId: targetDeviceId,
    );
    return {
      'frameKind': 'sealed_v1',
      'envelope': envelope.toJson(),
    };
  }

  Future<Map<String, dynamic>?> _unsealPayloadIfNeeded({
    required Map<String, dynamic> payload,
    required AppSettings settings,
    required String? outerFromDeviceId,
  }) async {
    if (payload['frameKind'] != 'sealed_v1') {
      return payload;
    }
    if (outerFromDeviceId == null || outerFromDeviceId.isEmpty) {
      return null;
    }
    final rawEnvelope = payload['envelope'];
    if (rawEnvelope is! Map<String, dynamic>) {
      return null;
    }
    try {
      final envelope = EncryptedEnvelope.fromJson(rawEnvelope);
      return await cipher.unsealCloudPayload(
        envelope: envelope,
        pairKey: settings.pairKey,
        roomId: settings.roomId,
        senderId: outerFromDeviceId,
        recipientId: settings.deviceId,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _handleMessage(
    dynamic raw,
    int gen,
    int connGeneration,
    WebSocket activeWs,
  ) async {
    final activeSettings = _settings;
    if (gen != _connectGen ||
        activeSettings == null ||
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
        _reconnectAttempts = 0;
        final rawPeers = (map['peers'] as List<dynamic>?) ?? const [];
        final peers = <PeerDevice>[];
        for (final item in rawPeers) {
          if (item is! Map<String, dynamic>) continue;
          final id = item['deviceId'] as String?;
          if (id == null || id.isEmpty || id == activeSettings.deviceId) {
            continue;
          }
          final trusted = activeSettings.trustedPeers[id];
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

      if (type == 'inbox_stored' || type == 'inbox_rejected') {
        final inboxId = map['inboxId'];
        if (inboxId is String && inboxId.isNotEmpty) {
          final key = '$connGeneration|$inboxId';
          final waiter = _pendingInboxStores.remove(key);
          if (waiter != null && !waiter.isCompleted) {
            waiter.complete(type == 'inbox_stored');
          }
        }
        return;
      }

      if (type == 'inbox') {
        _reconnectAttempts = 0;
        final genValid = isGenerationValid;
        final outerFromDeviceId = map['fromDeviceId'] as String?;
        final inboxId = map['inboxId'] as String?;
        final rawPayload = map['payload'];
        if (inboxId == null ||
            inboxId.isEmpty ||
            rawPayload is! Map<String, dynamic>) {
          return;
        }
        final payload = await _unsealPayloadIfNeeded(
          payload: rawPayload,
          settings: activeSettings,
          outerFromDeviceId: outerFromDeviceId,
        );
        if (payload == null) return;

        final decision = await inboundGuard.verifyAndAcceptInbox(
          message: payload,
          settings: activeSettings,
          authenticatedOuterSenderId: outerFromDeviceId,
          isGenerationCurrent: () =>
              gen == _connectGen &&
              _settings != null &&
              _settingsGeneration == connGeneration &&
              (genValid == null || genValid(connGeneration)),
        );
        if (decision.status == InboundStatus.accepted &&
            decision.record != null) {
          await onIncomingTransfer(decision.record!, connGeneration);
          _sendInboxAck(
            ws: activeWs,
            gen: gen,
            connGeneration: connGeneration,
            inboxId: inboxId,
          );
        } else if (decision.status == InboundStatus.duplicate) {
          _sendInboxAck(
            ws: activeWs,
            gen: gen,
            connGeneration: connGeneration,
            inboxId: inboxId,
          );
        }
        return;
      }

      if (type == 'relay') {
        _reconnectAttempts = 0;
        final genValid = isGenerationValid;
        final outerFromDeviceId = map['fromDeviceId'] as String?;
        final rawPayload = map['payload'];
        if (rawPayload is! Map<String, dynamic>) return;

        final payload = await _unsealPayloadIfNeeded(
          payload: rawPayload,
          settings: activeSettings,
          outerFromDeviceId: outerFromDeviceId,
        );
        if (payload == null) return;

        final frameKind = (payload['frameKind'] as String?) ?? 'transfer';
        if (frameKind == 'ack') {
          await _handleAckPayload(
            payload: payload,
            outerFromDeviceId: outerFromDeviceId,
            connGeneration: connGeneration,
            gen: gen,
          );
          return;
        }

        if (frameKind == 'file_ack') {
          await _handleFileAckPayload(
            payload: payload,
            outerFromDeviceId: outerFromDeviceId,
            connGeneration: connGeneration,
            gen: gen,
          );
          return;
        }

        if (frameKind == 'file_chunk') {
          final coordinator = inboundFileCoordinator;
          if (coordinator == null) return;
          onInboundActivityStart?.call();
          try {
            final fileDecision = await coordinator.verifyAndAcceptChunk(
              message: payload,
              settings: activeSettings,
              channel: TransportChannel.cloud,
              authenticatedOuterSenderId: outerFromDeviceId,
              isGenerationCurrent: () =>
                  gen == _connectGen &&
                  _settings != null &&
                  _settingsGeneration == connGeneration &&
                  (genValid == null || genValid(connGeneration)),
            );
            switch (fileDecision.status) {
              case InboundFileChunkStatus.chunkAccepted:
                await _sendSignedCloudFileChunkAck(
                  ws: activeWs,
                  gen: gen,
                  connGeneration: connGeneration,
                  originalSenderId: fileDecision.senderId!,
                  transferId: fileDecision.transferId!,
                  chunkIndex: fileDecision.chunkIndex!,
                  totalChunks: fileDecision.totalChunks!,
                  fileSha256: fileDecision.fileSha256!,
                  status: 'chunk_received',
                );
                return;
              case InboundFileChunkStatus.completed:
                await _sendSignedCloudFileChunkAck(
                  ws: activeWs,
                  gen: gen,
                  connGeneration: connGeneration,
                  originalSenderId: fileDecision.senderId!,
                  transferId: fileDecision.transferId!,
                  chunkIndex: fileDecision.chunkIndex!,
                  totalChunks: fileDecision.totalChunks!,
                  fileSha256: fileDecision.fileSha256!,
                  status: 'received',
                );
                await onIncomingTransfer(fileDecision.record!, connGeneration);
                return;
              case InboundFileChunkStatus.duplicate:
                await _sendSignedCloudFileChunkAck(
                  ws: activeWs,
                  gen: gen,
                  connGeneration: connGeneration,
                  originalSenderId: fileDecision.senderId!,
                  transferId: fileDecision.transferId!,
                  chunkIndex: fileDecision.chunkIndex!,
                  totalChunks: fileDecision.totalChunks!,
                  fileSha256: fileDecision.fileSha256!,
                  status: 'duplicate',
                );
                return;
              case InboundFileChunkStatus.rejected:
                return;
            }
          } finally {
            onInboundActivityEnd?.call();
          }
        }

        if (frameKind != 'transfer') return;

        final payloadKind = payload['kind'];
        final InboundDecision decision;
        if (payloadKind == 'inbox_text') {
          decision = await inboundGuard.verifyAndAcceptInbox(
            message: payload,
            settings: activeSettings,
            authenticatedOuterSenderId: outerFromDeviceId,
            isGenerationCurrent: () =>
                gen == _connectGen &&
                _settings != null &&
                _settingsGeneration == connGeneration &&
                (genValid == null || genValid(connGeneration)),
          );
        } else {
          decision = await inboundGuard.verifyAndAccept(
            message: payload,
            settings: activeSettings,
            channel: TransportChannel.cloud,
            authenticatedOuterSenderId: outerFromDeviceId,
            isGenerationCurrent: () =>
                gen == _connectGen &&
                _settings != null &&
                _settingsGeneration == connGeneration &&
                (genValid == null || genValid(connGeneration)),
          );
        }

        if (decision.status == InboundStatus.accepted &&
            decision.record != null) {
          await onIncomingTransfer(decision.record!, connGeneration);
          await _sendSignedCloudAck(
            ws: activeWs,
            gen: gen,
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

  /// Requests the cloud relay server to revoke [deviceId] from the current
  /// room when unpairing a single peer while keeping other paired peers online.
  void sendRevokePeer(String deviceId) {
    final ws = _socket;
    if (ws == null || ws.readyState != WebSocket.open) return;
    if (!AppSettings.isValidIdentifier(deviceId)) return;
    try {
      ws.add(jsonEncode({
        'type': 'revoke',
        'protocolVersion': ProtocolConstants.protocolVersion,
        'revokeDeviceId': deviceId,
      }));
    } catch (_) {
      // Best-effort server-side revocation; local trustedPeers removal still
      // blocks all inbound/outbound traffic from deviceId immediately.
    }
  }

  Future<void> _sendSignedCloudAck({
    required WebSocket ws,
    required int gen,
    required int connGeneration,
    required String originalSenderId,
    required String transferId,
    required String status,
  }) async {
    final activeSettings = _settings;
    if (gen != _connectGen ||
        !_connected ||
        _socket != ws ||
        activeSettings == null ||
        _settingsGeneration != connGeneration) {
      return;
    }

    try {
      final ackAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      final ackMeta = CloudAckMetadata(
        protocolVersion: ProtocolConstants.protocolVersion,
        roomId: activeSettings.roomId,
        senderId: originalSenderId,
        receiverId: activeSettings.deviceId,
        transferId: transferId,
        status: status,
        ackAtMs: ackAtMs,
      );
      final signature = await cipher.signCloudAck(
        signingSeed: activeSettings.deviceSigningSeed,
        ack: ackMeta,
      );
      final sealedPayload = await _sealPayload(
        settings: activeSettings,
        targetDeviceId: originalSenderId,
        innerPayload: {
          'frameKind': 'ack',
          'protocolVersion': ProtocolConstants.protocolVersion,
          'roomId': activeSettings.roomId,
          'id': transferId,
          'senderId': originalSenderId,
          'receiverId': activeSettings.deviceId,
          'status': status,
          'ackAtMs': ackAtMs,
          'signature': signature,
        },
      );
      if (gen != _connectGen || !_connected || _socket != ws) return;

      ws.add(jsonEncode({
        'type': 'relay',
        'protocolVersion': ProtocolConstants.protocolVersion,
        'roomId': activeSettings.roomId,
        'targetDeviceId': originalSenderId,
        'payload': sealedPayload,
      }));
    } catch (_) {
      // Ignore transient ACK write errors; sender retry will re-request ACK.
    }
  }

  Future<void> _handleAckPayload({
    required Map<String, dynamic> payload,
    required String? outerFromDeviceId,
    required int connGeneration,
    required int gen,
  }) async {
    final genValid = isGenerationValid;
    final activeSettings = _settings;
    if (gen != _connectGen ||
        activeSettings == null ||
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
        roomId != activeSettings.roomId ||
        senderId != activeSettings.deviceId ||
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
      return;
    }

    final trustedPeer = activeSettings.trustedPeers[receiverId];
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
          roomId: activeSettings.roomId,
          senderId: activeSettings.deviceId,
          receiverId: receiverId,
          transferId: ackId,
          status: status as String,
          ackAtMs: ackAtMs,
        ),
      );
      if (gen == _connectGen &&
          _settings != null &&
          _settingsGeneration == connGeneration) {
        pending.completeIfPending(true);
      }
    } catch (_) {
      // Ignore forged/invalid ACK and keep waiting for legitimate peer ACK.
    }
  }

  void _sendInboxAck({
    required WebSocket ws,
    required int gen,
    required int connGeneration,
    required String inboxId,
  }) {
    final activeSettings = _settings;
    if (gen != _connectGen ||
        !_connected ||
        _socket != ws ||
        activeSettings == null ||
        _settingsGeneration != connGeneration) {
      return;
    }
    try {
      ws.add(jsonEncode({
        'type': 'inbox_ack',
        'protocolVersion': ProtocolConstants.protocolVersion,
        'roomId': activeSettings.roomId,
        'inboxId': inboxId,
      }));
    } catch (_) {}
  }

  /// Sends an E2EE transfer over Cloud Relay and awaits an Ed25519-signed peer
  /// ACK (`received` or `duplicate`), retrying with the identical [transferId]
  /// and ciphertext on timeout. When [storeIfOffline] is true, binds inner
  /// `kind: "inbox_text"` and accepts server `inbox_stored` as
  /// [CloudSendOutcome.storedOffline].
  Future<CloudSendOutcome> sendTextRelayWithAck({
    required AppSettings settings,
    required String transferId,
    required String text,
    required String targetDeviceId,
    int expectedGeneration = 0,
    bool storeIfOffline = false,
    void Function()? onSubmitted,
  }) async {
    if (!_isCompatibleActiveSession(
      settings,
      expectedGeneration,
      targetDeviceId: targetDeviceId,
    )) {
      return CloudSendOutcome.failed;
    }
    if (!settings.trustedPeers.containsKey(targetDeviceId)) {
      return CloudSendOutcome.failed;
    }

    final wireKind = storeIfOffline ? 'inbox_text' : 'text';
    final String frame;
    try {
      final sentAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      final metadata = TransferAuthMetadata(
        protocolVersion: ProtocolConstants.protocolVersion,
        roomId: settings.roomId,
        senderId: settings.deviceId,
        recipientId: targetDeviceId,
        transferId: transferId,
        kind: wireKind,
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

      final sealedPayload = await _sealPayload(
        settings: settings,
        targetDeviceId: targetDeviceId,
        innerPayload: {
          'frameKind': 'transfer',
          'protocolVersion': ProtocolConstants.protocolVersion,
          'id': transferId,
          'roomId': settings.roomId,
          'senderId': settings.deviceId,
          'senderPlatform': PlatformAdapter.currentPlatform.wireName,
          'recipientId': targetDeviceId,
          'kind': wireKind,
          'sentAtMs': sentAtMs,
          'senderSignature': senderSignature,
          'envelope': envelope.toJson(),
        },
      );

      final outer = <String, dynamic>{
        'type': 'relay',
        'protocolVersion': ProtocolConstants.protocolVersion,
        'roomId': settings.roomId,
        'targetDeviceId': targetDeviceId,
        if (storeIfOffline) 'storeIfOffline': true,
        if (storeIfOffline) 'inboxId': transferId,
        'payload': sealedPayload,
      };
      frame = jsonEncode(outer);
    } catch (_) {
      return CloudSendOutcome.failed;
    }

    final pendingKey = '$expectedGeneration|$targetDeviceId|$transferId';
    final pending = _PendingCloudAck();
    _pendingAcks[pendingKey] = pending;
    final inboxKey = '$expectedGeneration|$transferId';
    final Completer<bool>? pendingInbox =
        storeIfOffline ? Completer<bool>() : null;
    if (pendingInbox != null) {
      _pendingInboxStores[inboxKey] = pendingInbox;
    }
    var reportedSubmitted = false;

    try {
      for (var attempt = 0; attempt < maxSendAttempts; attempt++) {
        final ws = _socket;
        if (ws == null ||
            !_isCompatibleActiveSession(
              settings,
              expectedGeneration,
              targetDeviceId: targetDeviceId,
            )) {
          return CloudSendOutcome.failed;
        }

        try {
          ws.add(frame);
          if (!reportedSubmitted) {
            reportedSubmitted = true;
            onSubmitted?.call();
          }

          if (pendingInbox != null) {
            final outcome = await Future.any<CloudSendOutcome>([
              pending.completer.future.then(
                (ok) => ok ? CloudSendOutcome.delivered : CloudSendOutcome.failed,
              ),
              pendingInbox.future.then(
                (stored) => stored
                    ? CloudSendOutcome.storedOffline
                    : CloudSendOutcome.failed,
              ),
            ]).timeout(ackTimeout);
            if (!_isCompatibleActiveSession(
              settings,
              expectedGeneration,
              targetDeviceId: targetDeviceId,
            )) {
              return CloudSendOutcome.failed;
            }
            return outcome;
          }

          final acked = await pending.completer.future.timeout(ackTimeout);
          if (!acked ||
              !_isCompatibleActiveSession(
                settings,
                expectedGeneration,
                targetDeviceId: targetDeviceId,
              )) {
            return CloudSendOutcome.failed;
          }
          return CloudSendOutcome.delivered;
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
      if (pendingInbox != null &&
          identical(_pendingInboxStores[inboxKey], pendingInbox)) {
        _pendingInboxStores.remove(inboxKey);
      }
    }
  }

  Future<void> _sendSignedCloudFileChunkAck({
    required WebSocket ws,
    required int gen,
    required int connGeneration,
    required String originalSenderId,
    required String transferId,
    required int chunkIndex,
    required int totalChunks,
    required String fileSha256,
    required String status,
  }) async {
    final activeSettings = _settings;
    if (gen != _connectGen ||
        !_connected ||
        _socket != ws ||
        activeSettings == null ||
        _settingsGeneration != connGeneration) {
      return;
    }

    try {
      final ackAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      final ackMeta = CloudFileChunkAckMetadata(
        protocolVersion: ProtocolConstants.protocolVersion,
        roomId: activeSettings.roomId,
        senderId: originalSenderId,
        receiverId: activeSettings.deviceId,
        transferId: transferId,
        chunkIndex: chunkIndex,
        totalChunks: totalChunks,
        fileSha256: fileSha256,
        status: status,
        ackAtMs: ackAtMs,
      );
      final signature = await cipher.signCloudFileChunkAck(
        signingSeed: activeSettings.deviceSigningSeed,
        ack: ackMeta,
      );
      final sealedPayload = await _sealPayload(
        settings: activeSettings,
        targetDeviceId: originalSenderId,
        innerPayload: {
          'frameKind': 'file_ack',
          'protocolVersion': ProtocolConstants.protocolVersion,
          'roomId': activeSettings.roomId,
          'id': transferId,
          'senderId': originalSenderId,
          'receiverId': activeSettings.deviceId,
          'chunkIndex': chunkIndex,
          'totalChunks': totalChunks,
          'fileSha256': fileSha256,
          'status': status,
          'ackAtMs': ackAtMs,
          'signature': signature,
        },
      );
      if (gen != _connectGen || !_connected || _socket != ws) return;

      ws.add(jsonEncode({
        'type': 'relay',
        'protocolVersion': ProtocolConstants.protocolVersion,
        'roomId': activeSettings.roomId,
        'targetDeviceId': originalSenderId,
        'payload': sealedPayload,
      }));
    } catch (_) {}
  }

  Future<void> _handleFileAckPayload({
    required Map<String, dynamic> payload,
    required String? outerFromDeviceId,
    required int connGeneration,
    required int gen,
  }) async {
    final genValid = isGenerationValid;
    final activeSettings = _settings;
    if (gen != _connectGen ||
        activeSettings == null ||
        _settingsGeneration != connGeneration ||
        (genValid != null && !genValid(connGeneration))) {
      return;
    }

    final version = payload['protocolVersion'];
    final roomId = payload['roomId'];
    final ackId = payload['id'];
    final senderId = payload['senderId'];
    final receiverId = payload['receiverId'];
    final chunkIndex = payload['chunkIndex'];
    final totalChunks = payload['totalChunks'];
    final fileSha256 = payload['fileSha256'];
    final status = payload['status'];
    final ackAtMs = payload['ackAtMs'];
    final signature = payload['signature'];

    if (version != ProtocolConstants.protocolVersion ||
        roomId != activeSettings.roomId ||
        senderId != activeSettings.deviceId ||
        ackId is! String ||
        !AppSettings.isValidIdentifier(ackId) ||
        receiverId is! String ||
        !AppSettings.isValidIdentifier(receiverId) ||
        outerFromDeviceId == null ||
        outerFromDeviceId != receiverId ||
        chunkIndex is! int ||
        totalChunks is! int ||
        fileSha256 is! String ||
        status is! String ||
        ackAtMs is! int ||
        signature is! String ||
        signature.isEmpty) {
      return;
    }

    final pendingKey = '$connGeneration|$receiverId|$ackId|$chunkIndex';
    final pending = _pendingAcks[pendingKey];
    if (pending == null) return;

    if (pending.expectedTotalChunks != totalChunks ||
        pending.expectedFileSha256 != fileSha256) {
      return;
    }

    final isFinalChunk = chunkIndex == totalChunks - 1;
    final statusOk = isFinalChunk
        ? (status == 'received' || status == 'duplicate')
        : (status == 'chunk_received' || status == 'duplicate');
    if (!statusOk) return;

    final trustedPeer = activeSettings.trustedPeers[receiverId];
    if (trustedPeer == null) return;

    final nowUtc = DateTime.now().toUtc();
    final ackTime = DateTime.fromMillisecondsSinceEpoch(ackAtMs, isUtc: true);
    if (nowUtc.difference(ackTime).abs() >
        ProtocolConstants.messageFreshnessWindow) {
      return;
    }

    try {
      await cipher.verifyCloudFileChunkAckSignature(
        publicKey: trustedPeer.publicKey,
        signature: signature,
        ack: CloudFileChunkAckMetadata(
          protocolVersion: ProtocolConstants.protocolVersion,
          roomId: activeSettings.roomId,
          senderId: activeSettings.deviceId,
          receiverId: receiverId,
          transferId: ackId,
          chunkIndex: chunkIndex,
          totalChunks: totalChunks,
          fileSha256: fileSha256,
          status: status,
          ackAtMs: ackAtMs,
        ),
      );
      if (gen == _connectGen &&
          _settings != null &&
          _settingsGeneration == connGeneration) {
        pending.completeIfPending(true);
      }
    } catch (_) {
      // Ignore forged/invalid file ACK and keep awaiting legitimate peer ACK.
    }
  }

  /// Streams an encrypted file chunk-by-chunk over Cloud Relay with stop-and-wait
  /// flow control: each chunk awaits a domain-separated Ed25519 `file_ack`
  /// (`FOTA-CLOUD-FILE-ACK-v2`) before the next chunk is transmitted.
  Future<CloudSendOutcome> sendFileRelayWithAck({
    required AppSettings settings,
    required String transferId,
    required PreparedOutboundFile preparedFile,
    required String targetDeviceId,
    int expectedGeneration = 0,
    void Function()? onSubmitted,
    void Function(int completedChunks, int totalChunks)? onProgress,
  }) async {
    if (!_isCompatibleActiveSession(
      settings,
      expectedGeneration,
      targetDeviceId: targetDeviceId,
    )) {
      return CloudSendOutcome.failed;
    }
    if (!settings.trustedPeers.containsKey(targetDeviceId)) {
      return CloudSendOutcome.failed;
    }
    if (preparedFile.totalBytes > ProtocolConstants.maxCloudFileBytes) {
      return CloudSendOutcome.failed;
    }

    var reportedSubmitted = false;
    try {
      await for (final (chunkIndex, clearBytes)
          in preparedFile.openVerifiedChunks()) {
        if (!_isCompatibleActiveSession(
          settings,
          expectedGeneration,
          targetDeviceId: targetDeviceId,
        )) {
          return CloudSendOutcome.failed;
        }

        final sentAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
        final metadata = FileChunkAuthMetadata(
          protocolVersion: ProtocolConstants.protocolVersion,
          roomId: settings.roomId,
          senderId: settings.deviceId,
          recipientId: targetDeviceId,
          transferId: transferId,
          fileName: preparedFile.sanitizedFileName,
          mimeType: preparedFile.mimeType,
          totalBytes: preparedFile.totalBytes,
          totalChunks: preparedFile.totalChunks,
          fileSha256: preparedFile.fileSha256,
          chunkIndex: chunkIndex,
          chunkPlainBytes: clearBytes.length,
          sentAtMs: sentAtMs,
        );
        final envelope = await cipher.encryptFileChunk(
          clearBytes: clearBytes,
          pairKey: settings.pairKey,
          metadata: metadata,
        );
        final senderSignature = await cipher.signFileChunk(
          signingSeed: settings.deviceSigningSeed,
          metadata: metadata,
          envelope: envelope,
        );

        final sealedPayload = await _sealPayload(
          settings: settings,
          targetDeviceId: targetDeviceId,
          innerPayload: {
            'frameKind': 'file_chunk',
            'protocolVersion': ProtocolConstants.protocolVersion,
            'id': transferId,
            'roomId': settings.roomId,
            'senderId': settings.deviceId,
            'senderPlatform': PlatformAdapter.currentPlatform.wireName,
            'recipientId': targetDeviceId,
            'kind': 'file',
            'fileName': preparedFile.sanitizedFileName,
            'mimeType': preparedFile.mimeType,
            'totalBytes': preparedFile.totalBytes,
            'totalChunks': preparedFile.totalChunks,
            'fileSha256': preparedFile.fileSha256,
            'chunkIndex': chunkIndex,
            'chunkPlainBytes': clearBytes.length,
            'sentAtMs': sentAtMs,
            'senderSignature': senderSignature,
            'envelope': envelope.toJson(),
          },
        );

        final chunkFrame = jsonEncode({
          'type': 'relay',
          'protocolVersion': ProtocolConstants.protocolVersion,
          'roomId': settings.roomId,
          'targetDeviceId': targetDeviceId,
          'payload': sealedPayload,
        });

        final pendingKey =
            '$expectedGeneration|$targetDeviceId|$transferId|$chunkIndex';
        final pending = _PendingCloudAck(
          expectedTotalChunks: preparedFile.totalChunks,
          expectedFileSha256: preparedFile.fileSha256,
        );
        _pendingAcks[pendingKey] = pending;

        var chunkDelivered = false;
        try {
          for (var attempt = 0; attempt < maxSendAttempts; attempt++) {
            final ws = _socket;
            if (ws == null ||
                !_isCompatibleActiveSession(
                  settings,
                  expectedGeneration,
                  targetDeviceId: targetDeviceId,
                )) {
              return CloudSendOutcome.failed;
            }
            try {
              ws.add(chunkFrame);
              if (!reportedSubmitted) {
                reportedSubmitted = true;
                onSubmitted?.call();
              }
              final isFinalChunk = chunkIndex == preparedFile.totalChunks - 1;
              final chunkTimeout = isFinalChunk
                  ? fileChunkAckTimeout * 4
                  : fileChunkAckTimeout;
              final acked =
                  await pending.completer.future.timeout(chunkTimeout);
              if (!acked ||
                  !_isCompatibleActiveSession(
                    settings,
                    expectedGeneration,
                    targetDeviceId: targetDeviceId,
                  )) {
                return CloudSendOutcome.failed;
              }
              chunkDelivered = true;
              break;
            } on TimeoutException {
              // Retry identical chunk frame up to maxSendAttempts.
            } catch (_) {
              return CloudSendOutcome.failed;
            }
          }
        } finally {
          if (identical(_pendingAcks[pendingKey], pending)) {
            _pendingAcks.remove(pendingKey);
          }
        }

        if (!chunkDelivered) {
          return CloudSendOutcome.failed;
        }
        onProgress?.call(chunkIndex + 1, preparedFile.totalChunks);
      }
      return CloudSendOutcome.delivered;
    } catch (_) {
      return CloudSendOutcome.failed;
    }
  }

  void _failAllPendingAcks() {
    final entries = _pendingAcks.values.toList(growable: false);
    _pendingAcks.clear();
    for (final p in entries) {
      p.completeIfPending(false);
    }
    final inboxEntries = _pendingInboxStores.values.toList(growable: false);
    _pendingInboxStores.clear();
    for (final c in inboxEntries) {
      if (!c.isCompleted) {
        c.complete(false);
      }
    }
  }

  void _handleDisconnect(
    int gen,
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

    if (!_disposed && !_suspended) {
      _reconnectTimer?.cancel();
      final delay = computeReconnectDelay(_reconnectAttempts, random: _rng);
      _reconnectAttempts++;
      _reconnectTimer = Timer(delay, () {
        _reconnectTimer = null;
        if (!_disposed &&
            !_suspended &&
            gen == _connectGen &&
            _settings != null &&
            _settingsGeneration == connGeneration) {
          unawaited(_connect(gen, connGeneration));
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
