import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../core/config/app_config.dart';
import '../../core/crypto/payload_cipher.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../file_transfer/file_transfer_manager.dart';
import '../pairing/quick_pairing_service.dart';
import '../router/inbound_guard.dart';

typedef IncomingTransferCallback = FutureOr<void> Function(
  TransferRecord record,
  int capturedGeneration,
);

class _PayloadTooLargeException implements Exception {
  const _PayloadTooLargeException();
}

/// Outcome of a single LAN file-chunk attempt.
class _ChunkAttemptResult {
  const _ChunkAttemptResult.ok()
      : ok = true,
        retryable = false,
        reason = null;
  const _ChunkAttemptResult.failed(this.reason, {required this.retryable})
      : ok = false;

  final bool ok;
  final bool retryable;
  final String? reason;
}

/// Local HTTP server and client for authenticated, size- and deadline-bounded LAN transfers.
class LanTransferService {
  LanTransferService({
    required this.cipher,
    required this.inboundGuard,
    required this.onIncomingTransfer,
    this.inboundFileCoordinator,
    this.quickPairingService,
    this.onCommitHostPairing,
    this.isGenerationValid,
    this.maxBodyBytes = ProtocolConstants.maxLanBodyBytes,
    this.maxAckBytes = ProtocolConstants.maxLanAckBytes,
    this.maxConcurrentRequests = ProtocolConstants.maxLanConcurrentRequests,
    this.requestTimeout = ProtocolConstants.lanRequestTimeout,
    this.fileChunkTimeout = ProtocolConstants.lanFileChunkTimeout,
    this.maxFileChunkAttempts = ProtocolConstants.lanFileChunkMaxAttempts,
    this.fileChunkRetryDelay = const Duration(milliseconds: 400),
    this.onInboundFileRejected,
    this.onInboundActivityStart,
    this.onInboundActivityEnd,
  });

  final PayloadCipher cipher;
  final InboundTransferGuard inboundGuard;
  final IncomingTransferCallback onIncomingTransfer;
  final InboundFileCoordinator? inboundFileCoordinator;
  final QuickPairingService? quickPairingService;
  final Future<void> Function(HostPairingCommit commit)? onCommitHostPairing;
  final bool Function(int capturedGen)? isGenerationValid;
  final int maxBodyBytes;
  final int maxAckBytes;
  final int maxConcurrentRequests;
  final Duration requestTimeout;
  final Duration fileChunkTimeout;

  /// Attempts per file chunk (the receiver handles retried chunks
  /// idempotently), so one dropped Wi-Fi frame no longer fails a whole file.
  final int maxFileChunkAttempts;
  final Duration fileChunkRetryDelay;

  /// Notified with the receiver-side rejection reason of an inbound file chunk
  /// so the receiving UI can show why a transfer failed.
  final void Function(String reason)? onInboundFileRejected;
  final void Function()? onInboundActivityStart;
  final void Function()? onInboundActivityEnd;

  HttpServer? _server;
  AppSettings? _settings;
  int? _configuredPort;
  int _settingsGeneration = 0;
  int _inFlightRequests = 0;
  bool _stopped = false;
  final Set<HttpClient> _activeOutboundClients = <HttpClient>{};
  final Map<String, String> _lastFailureReasons = <String, String>{};

  /// Returns (and forgets) the most recent diagnostic failure reason recorded
  /// for an outbound [transferId], e.g. the receiver's rejection reason.
  String? takeFailureReason(String transferId) =>
      _lastFailureReasons.remove(transferId);

  void _recordFailureReason(String transferId, String reason) {
    _lastFailureReasons[transferId] = reason;
    while (_lastFailureReasons.length > 64) {
      _lastFailureReasons.remove(_lastFailureReasons.keys.first);
    }
  }

  bool get isRunning => _server != null;
  int? get boundPort => _server?.port;
  int? get configuredPort => _configuredPort;

  void syncSettingsSnapshot(
    AppSettings updated, {
    required int expectedGeneration,
  }) {
    if (_settings != null && _settingsGeneration == expectedGeneration) {
      _settings = updated;
    }
  }

  /// Updates the active settings & pairing generation in place when the
  /// listening `HttpServer` is already bound on the same `httpPort`, avoiding
  /// unnecessary socket teardown or dropping an active pairing response.
  void updateActiveGenerationAndSettings(
    AppSettings updated, {
    required int settingsGeneration,
  }) {
    _stopped = false;
    _settings = updated;
    _settingsGeneration = settingsGeneration;
  }

  /// Force-closes all active outbound LAN HTTP sockets (e.g. when rotating pairing
  /// credentials or switching to cloud-only mid-transfer).
  void abortActiveOutboundTransfers() {
    final active = _activeOutboundClients.toList(growable: false);
    _activeOutboundClients.clear();
    for (final client in active) {
      client.close(force: true);
    }
  }

  bool _isOutboundAllowed(
    AppSettings snapshot, {
    int? expectedGeneration,
    bool Function()? shouldContinue,
  }) {
    if (_stopped) {
      return false;
    }
    if (shouldContinue != null && !shouldContinue()) {
      return false;
    }
    if (expectedGeneration != null) {
      if (isGenerationValid != null && !isGenerationValid!(expectedGeneration)) {
        return false;
      }
      if (_settings != null && _settingsGeneration != expectedGeneration) {
        return false;
      }
    }
    final active = _settings;
    if (active != null) {
      if (active.roomId != snapshot.roomId ||
          active.pairKey != snapshot.pairKey ||
          active.routePreference == TransferRoutePreference.cloudOnly) {
        return false;
      }
    }
    return true;
  }

  Future<void> start(
    AppSettings settings, {
    int settingsGeneration = 0,
  }) async {
    await stop();
    _stopped = false;
    _settings = settings;
    _configuredPort = settings.httpPort;
    _settingsGeneration = settingsGeneration;

    try {
      final server = await HttpServer.bind(
        InternetAddress.anyIPv4,
        settings.httpPort,
        shared: true,
      );
      server.idleTimeout = const Duration(seconds: 5);
      _server = server;
      server.listen(_handleRequest);
    } catch (_) {
      // Port may already be occupied; cloud relay remains available.
    }
  }

  Future<String> _readBoundedBody(
    Stream<List<int>> stream, {
    required int contentLength,
    required int maxBytes,
    required Duration timeout,
  }) async {
    if (contentLength > maxBytes) {
      throw const _PayloadTooLargeException();
    }

    final chunks = <int>[];
    await for (final chunk in stream.timeout(timeout)) {
      if (chunks.length + chunk.length > maxBytes) {
        throw const _PayloadTooLargeException();
      }
      chunks.addAll(chunk);
    }
    return utf8.decode(chunks);
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final settings = _settings;
    final connGen = _settingsGeneration;
    if (settings == null) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      await request.response.close();
      return;
    }

    if (_inFlightRequests >= maxConcurrentRequests) {
      request.response
        ..statusCode = HttpStatus.serviceUnavailable
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'status': 'busy'}));
      await request.response.close();
      return;
    }

    _inFlightRequests++;
    try {
      if (request.method == 'GET' && request.uri.path == '/api/v1/ping') {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'status': 'ok',
            'protocolVersion': ProtocolConstants.protocolVersion,
            'deviceId': settings.deviceId,
            'deviceName': settings.deviceName,
            'platform': PlatformAdapter.currentPlatform.wireName,
          }));
        await request.response.close();
        return;
      }

      if (request.method == 'POST' && request.uri.path == '/api/v1/transfer') {
        final genValid = isGenerationValid;
        final rawBody = await _readBoundedBody(
          request,
          contentLength: request.contentLength,
          maxBytes: maxBodyBytes,
          timeout: requestTimeout,
        ).timeout(requestTimeout);

        final decoded = jsonDecode(rawBody);
        if (decoded is! Map<String, dynamic>) {
          request.response
            ..statusCode = HttpStatus.badRequest
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'status': 'invalid_request'}));
          await request.response.close();
          return;
        }

        final decision = await inboundGuard.verifyAndAccept(
          message: decoded,
          settings: settings,
          channel: TransportChannel.lan,
          isGenerationCurrent: () =>
              _settings != null &&
              _settingsGeneration == connGen &&
              (genValid == null || genValid(connGen)),
        );

        switch (decision.status) {
          case InboundStatus.accepted:
            final record = decision.record!;
            await onIncomingTransfer(record, connGen);
            final ackBody = await _buildSignedAck(
              settings: settings,
              senderId: decision.senderId!,
              transferId: record.id,
              status: 'received',
            );
            request.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(ackBody));
            await request.response.close();
            return;

          case InboundStatus.duplicate:
            final ackBody = await _buildSignedAck(
              settings: settings,
              senderId: decision.senderId!,
              transferId: decision.transferId!,
              status: 'duplicate',
            );
            request.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(ackBody));
            await request.response.close();
            return;

          case InboundStatus.rejected:
            request.response
              ..statusCode = HttpStatus.forbidden
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({
                'status': 'rejected',
                if (decision.reason != null) 'reason': decision.reason,
              }));
            await request.response.close();
            return;
        }
      }

      if (request.method == 'POST' && request.uri.path == '/api/v1/file-chunk') {
        final coordinator = inboundFileCoordinator;
        if (coordinator == null) {
          request.response.statusCode = HttpStatus.notImplemented;
          await request.response.close();
          return;
        }
        onInboundActivityStart?.call();
        try {
          final genValid = isGenerationValid;
          final rawBody = await _readBoundedBody(
            request,
            contentLength: request.contentLength,
            maxBytes: maxBodyBytes,
            timeout: fileChunkTimeout,
          ).timeout(fileChunkTimeout);

          final decoded = jsonDecode(rawBody);
          if (decoded is! Map<String, dynamic>) {
            request.response
              ..statusCode = HttpStatus.badRequest
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({'status': 'invalid_request'}));
            await request.response.close();
            return;
          }

          final decision = await coordinator.verifyAndAcceptChunk(
            message: decoded,
            settings: settings,
            channel: TransportChannel.lan,
            isGenerationCurrent: () =>
                _settings != null &&
                _settingsGeneration == connGen &&
                (genValid == null || genValid(connGen)),
          );

          switch (decision.status) {
            case InboundFileChunkStatus.chunkAccepted:
              final ackBody = await _buildSignedFileChunkAck(
                settings: settings,
                senderId: decision.senderId!,
                transferId: decision.transferId!,
                chunkIndex: decision.chunkIndex!,
                totalChunks: decision.totalChunks!,
                fileSha256: decision.fileSha256!,
                status: 'chunk_received',
              );
              request.response
                ..statusCode = HttpStatus.ok
                ..headers.contentType = ContentType.json
                ..write(jsonEncode(ackBody));
              await request.response.close();
              return;

            case InboundFileChunkStatus.completed:
              await onIncomingTransfer(decision.record!, connGen);
              final ackBody = await _buildSignedFileChunkAck(
                settings: settings,
                senderId: decision.senderId!,
                transferId: decision.transferId!,
                chunkIndex: decision.chunkIndex!,
                totalChunks: decision.totalChunks!,
                fileSha256: decision.fileSha256!,
                status: 'received',
              );
              request.response
                ..statusCode = HttpStatus.ok
                ..headers.contentType = ContentType.json
                ..write(jsonEncode(ackBody));
              await request.response.close();
              return;

            case InboundFileChunkStatus.duplicate:
              final ackBody = await _buildSignedFileChunkAck(
                settings: settings,
                senderId: decision.senderId!,
                transferId: decision.transferId!,
                chunkIndex: decision.chunkIndex!,
                totalChunks: decision.totalChunks!,
                fileSha256: decision.fileSha256!,
                status: 'duplicate',
              );
              request.response
                ..statusCode = HttpStatus.ok
                ..headers.contentType = ContentType.json
                ..write(jsonEncode(ackBody));
              await request.response.close();
              return;

            case InboundFileChunkStatus.rejected:
              final reason = decision.reason ?? 'rejected';
              onInboundFileRejected?.call(reason);
              request.response
                ..statusCode = HttpStatus.forbidden
                ..headers.contentType = ContentType.json
                ..write(jsonEncode({'status': 'rejected', 'reason': reason}));
              await request.response.close();
              return;
          }
        } finally {
          onInboundActivityEnd?.call();
        }
      }

      if (request.method == 'POST' && request.uri.path == '/api/v1/pair/init') {
        final pairSvc = quickPairingService;
        if (pairSvc == null || onCommitHostPairing == null) {
          request.response.statusCode = HttpStatus.notImplemented;
          await request.response.close();
          return;
        }
        final rawBody = await _readBoundedBody(
          request,
          contentLength: request.contentLength,
          maxBytes: 16384,
          timeout: requestTimeout,
        ).timeout(requestTimeout);
        final decoded = jsonDecode(rawBody);
        if (decoded is! Map<String, dynamic>) {
          request.response
            ..statusCode = HttpStatus.badRequest
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'status': 'invalid_request'}));
          await request.response.close();
          return;
        }
        final resp = await pairSvc.handlePairInit(decoded);
        request.response
          ..statusCode = resp.statusCode
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(resp.body));
        await request.response.close();
        return;
      }

      if (request.method == 'POST' &&
          request.uri.path == '/api/v1/pair/finish') {
        final pairSvc = quickPairingService;
        final commitCb = onCommitHostPairing;
        if (pairSvc == null || commitCb == null) {
          request.response.statusCode = HttpStatus.notImplemented;
          await request.response.close();
          return;
        }
        final rawBody = await _readBoundedBody(
          request,
          contentLength: request.contentLength,
          maxBytes: 32768,
          timeout: requestTimeout,
        ).timeout(requestTimeout);
        final decoded = jsonDecode(rawBody);
        if (decoded is! Map<String, dynamic>) {
          request.response
            ..statusCode = HttpStatus.badRequest
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'status': 'invalid_request'}));
          await request.response.close();
          return;
        }
        final resp = await pairSvc.handlePairFinish(
          requestJson: decoded,
          readHostSettings: () => _settings ?? settings,
          readHostHttpPort: () => _server?.port ?? settings.httpPort,
          onCommitHostPairing: commitCb,
          remoteAddress: request.connectionInfo?.remoteAddress.address,
        );
        request.response
          ..statusCode = resp.statusCode
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(resp.body));
        await request.response.close();
        return;
      }

      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
    } on _PayloadTooLargeException {
      request.response
        ..statusCode = HttpStatus.requestEntityTooLarge
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'status': 'payload_too_large'}));
      await request.response.close();
    } on TimeoutException {
      request.response
        ..statusCode = HttpStatus.requestTimeout
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'status': 'request_timeout'}));
      await request.response.close();
    } catch (e) {
      request.response
        ..statusCode = HttpStatus.badRequest
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({
          'status': 'invalid_request',
          'reason': e.runtimeType.toString(),
        }));
      await request.response.close();
    } finally {
      _inFlightRequests--;
    }
  }

  Future<Map<String, dynamic>> _buildSignedAck({
    required AppSettings settings,
    required String senderId,
    required String transferId,
    required String status,
  }) async {
    final ackAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
    final ackMeta = LanAckMetadata(
      protocolVersion: ProtocolConstants.protocolVersion,
      roomId: settings.roomId,
      senderId: senderId,
      receiverId: settings.deviceId,
      transferId: transferId,
      status: status,
      ackAtMs: ackAtMs,
    );
    final signature = await cipher.signLanAck(
      signingSeed: settings.deviceSigningSeed,
      ack: ackMeta,
    );
    return {
      'protocolVersion': ProtocolConstants.protocolVersion,
      'status': status,
      'id': transferId,
      'receiverId': settings.deviceId,
      'ackAtMs': ackAtMs,
      'signature': signature,
    };
  }

  Future<Map<String, dynamic>> _buildSignedFileChunkAck({
    required AppSettings settings,
    required String senderId,
    required String transferId,
    required int chunkIndex,
    required int totalChunks,
    required String fileSha256,
    required String status,
  }) async {
    final ackAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
    final ackMeta = LanFileChunkAckMetadata(
      protocolVersion: ProtocolConstants.protocolVersion,
      roomId: settings.roomId,
      senderId: senderId,
      receiverId: settings.deviceId,
      transferId: transferId,
      chunkIndex: chunkIndex,
      totalChunks: totalChunks,
      fileSha256: fileSha256,
      status: status,
      ackAtMs: ackAtMs,
    );
    final signature = await cipher.signLanFileChunkAck(
      signingSeed: settings.deviceSigningSeed,
      ack: ackMeta,
    );
    return {
      'protocolVersion': ProtocolConstants.protocolVersion,
      'status': status,
      'id': transferId,
      'chunkIndex': chunkIndex,
      'totalChunks': totalChunks,
      'fileSha256': fileSha256,
      'receiverId': settings.deviceId,
      'ackAtMs': ackAtMs,
      'signature': signature,
    };
  }

  /// Lightweight reachability probe of a previously seen peer address via the
  /// unauthenticated `/api/v1/ping` endpoint. Only used to keep presence
  /// accurate when UDP announcements are dropped; every actual transfer is
  /// still end-to-end authenticated.
  Future<bool> probePeer({
    required String address,
    required int port,
    required String expectedDeviceId,
    Duration timeout = const Duration(seconds: 2),
  }) async {
    if (_stopped || port <= 0 || port > 65535) return false;
    final client = HttpClient()
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = timeout;
    _activeOutboundClients.add(client);
    try {
      return await () async {
        final req = await client.getUrl(
          Uri(scheme: 'http', host: address, port: port, path: '/api/v1/ping'),
        );
        req.followRedirects = false;
        final resp = await req.close();
        if (resp.statusCode != HttpStatus.ok) {
          await resp.drain<void>();
          return false;
        }
        final text = await _readBoundedBody(
          resp,
          contentLength: resp.contentLength,
          maxBytes: maxAckBytes,
          timeout: timeout,
        );
        final decoded = jsonDecode(text);
        return decoded is Map<String, dynamic> &&
            decoded['status'] == 'ok' &&
            decoded['deviceId'] == expectedDeviceId &&
            decoded['protocolVersion'] == ProtocolConstants.protocolVersion;
      }()
          .timeout(timeout);
    } catch (_) {
      return false;
    } finally {
      _activeOutboundClients.remove(client);
      client.close(force: true);
    }
  }

  Future<bool> sendTextDirect({
    required AppSettings settings,
    required PeerDevice peer,
    required String transferId,
    required String text,
    int? expectedGeneration,
    bool Function()? shouldContinue,
  }) async {
    if (!peer.isLanReachable) return false;
    if (!_isOutboundAllowed(
      settings,
      expectedGeneration: expectedGeneration,
      shouldContinue: shouldContinue,
    )) {
      return false;
    }
    final trustedPeer = settings.trustedPeers[peer.deviceId];
    if (trustedPeer == null) return false;

    final client = HttpClient()
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = requestTimeout;
    _activeOutboundClients.add(client);
    try {
      return await _executeBoundedSend(
        client: client,
        settings: settings,
        peer: peer,
        trustedPeer: trustedPeer,
        transferId: transferId,
        text: text,
        expectedGeneration: expectedGeneration,
        shouldContinue: shouldContinue,
      ).timeout(requestTimeout);
    } catch (_) {
      return false;
    } finally {
      _activeOutboundClients.remove(client);
      client.close(force: true);
    }
  }

  Future<bool> sendFileDirect({
    required AppSettings settings,
    required PeerDevice peer,
    required String transferId,
    required PreparedOutboundFile preparedFile,
    int? expectedGeneration,
    bool Function()? shouldContinue,
    void Function(int completedChunks, int totalChunks)? onProgress,
  }) async {
    if (!peer.isLanReachable) return false;
    if (!_isOutboundAllowed(
      settings,
      expectedGeneration: expectedGeneration,
      shouldContinue: shouldContinue,
    )) {
      return false;
    }
    final trustedPeer = settings.trustedPeers[peer.deviceId];
    if (trustedPeer == null) return false;

    final client = HttpClient()
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = fileChunkTimeout;
    _activeOutboundClients.add(client);
    try {
      await for (final (chunkIndex, clearBytes)
          in preparedFile.openVerifiedChunks()) {
        if (!_isOutboundAllowed(
          settings,
          expectedGeneration: expectedGeneration,
          shouldContinue: shouldContinue,
        )) {
          return false;
        }
        // The final chunk also covers whole-file SHA-256 verification and the
        // atomic publish on the receiver, so it gets a longer deadline.
        final isFinalChunk = chunkIndex == preparedFile.totalChunks - 1;
        final deadline = isFinalChunk ? fileChunkTimeout * 3 : fileChunkTimeout;
        var chunkOk = false;
        for (var attempt = 1; attempt <= maxFileChunkAttempts; attempt++) {
          if (attempt > 1) {
            await Future<void>.delayed(fileChunkRetryDelay * (attempt - 1));
            if (!_isOutboundAllowed(
              settings,
              expectedGeneration: expectedGeneration,
              shouldContinue: shouldContinue,
            )) {
              return false;
            }
          }
          _ChunkAttemptResult result;
          try {
            result = await _executeBoundedFileChunkSend(
              client: client,
              settings: settings,
              peer: peer,
              trustedPeer: trustedPeer,
              transferId: transferId,
              preparedFile: preparedFile,
              chunkIndex: chunkIndex,
              clearBytes: clearBytes,
              deadline: deadline,
              expectedGeneration: expectedGeneration,
              shouldContinue: shouldContinue,
            ).timeout(deadline);
          } on TimeoutException {
            result = const _ChunkAttemptResult.failed(
              'network timeout',
              retryable: true,
            );
          } on CipherAuthenticationException {
            result = const _ChunkAttemptResult.failed(
              'invalid receiver acknowledgement',
              retryable: false,
            );
          } catch (e) {
            result = _ChunkAttemptResult.failed(
              'network error (${e.runtimeType})',
              retryable: true,
            );
          }
          if (result.ok) {
            chunkOk = true;
            break;
          }
          _recordFailureReason(
            transferId,
            'chunk ${chunkIndex + 1}/${preparedFile.totalChunks}: '
            '${result.reason ?? 'failed'}',
          );
          if (!result.retryable) break;
        }
        if (!chunkOk ||
            !_isOutboundAllowed(
              settings,
              expectedGeneration: expectedGeneration,
              shouldContinue: shouldContinue,
            )) {
          return false;
        }
        onProgress?.call(chunkIndex + 1, preparedFile.totalChunks);
      }
      _lastFailureReasons.remove(transferId);
      return true;
    } catch (_) {
      return false;
    } finally {
      _activeOutboundClients.remove(client);
      client.close(force: true);
    }
  }

  /// Receiver rejection reasons that indicate a transient condition worth
  /// retrying (the receiver keeps chunk state idempotent across retries).
  static bool _isRetryableRejection(String? reason) {
    if (reason == null) return false;
    return reason.startsWith('failed to publish') ||
        reason.startsWith('receiver storage error') ||
        reason.startsWith('too many concurrent') ||
        reason.startsWith('file finalization error');
  }

  Future<_ChunkAttemptResult> _executeBoundedFileChunkSend({
    required HttpClient client,
    required AppSettings settings,
    required PeerDevice peer,
    required TrustedPeer trustedPeer,
    required String transferId,
    required PreparedOutboundFile preparedFile,
    required int chunkIndex,
    required List<int> clearBytes,
    required Duration deadline,
    int? expectedGeneration,
    bool Function()? shouldContinue,
  }) async {
    final watch = Stopwatch()..start();
    Duration remaining() {
      final left = deadline - watch.elapsed;
      if (left <= Duration.zero) {
        throw TimeoutException('LAN file chunk deadline exceeded');
      }
      return left;
    }

    final sentAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
    final metadata = FileChunkAuthMetadata(
      protocolVersion: ProtocolConstants.protocolVersion,
      roomId: settings.roomId,
      senderId: settings.deviceId,
      recipientId: peer.deviceId,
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
      clearBytes:
          clearBytes is Uint8List ? clearBytes : Uint8List.fromList(clearBytes),
      pairKey: settings.pairKey,
      metadata: metadata,
    );
    final senderSignature = await cipher.signFileChunk(
      signingSeed: settings.deviceSigningSeed,
      metadata: metadata,
      envelope: envelope,
    );

    if (!_isOutboundAllowed(
      settings,
      expectedGeneration: expectedGeneration,
      shouldContinue: shouldContinue,
    )) {
      return const _ChunkAttemptResult.failed('cancelled', retryable: false);
    }

    final uri = Uri(
      scheme: 'http',
      host: peer.lanAddress,
      port: peer.lanPort,
      path: '/api/v1/file-chunk',
    );
    final req = await client.postUrl(uri).timeout(remaining());
    req.followRedirects = false;
    req.maxRedirects = 0;
    req.headers.contentType = ContentType.json;

    req.write(jsonEncode({
      'protocolVersion': ProtocolConstants.protocolVersion,
      'id': transferId,
      'roomId': settings.roomId,
      'senderId': settings.deviceId,
      'senderPlatform': PlatformAdapter.currentPlatform.wireName,
      'recipientId': peer.deviceId,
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
    }));

    final resp = await req.close().timeout(remaining());
    if (resp.statusCode != HttpStatus.ok) {
      final reason = await _readErrorReason(resp, remaining());
      final statusCode = resp.statusCode;
      final retryable = statusCode != HttpStatus.forbidden ||
          _isRetryableRejection(reason);
      return _ChunkAttemptResult.failed(
        'receiver HTTP $statusCode${reason != null ? ' $reason' : ''}',
        retryable: retryable,
      );
    }

    final respText = await _readBoundedBody(
      resp,
      contentLength: resp.contentLength,
      maxBytes: maxAckBytes,
      timeout: remaining(),
    ).timeout(remaining());

    final ack = jsonDecode(respText);
    if (ack is! Map<String, dynamic>) {
      return const _ChunkAttemptResult.failed(
        'malformed receiver acknowledgement',
        retryable: true,
      );
    }

    final version = ack['protocolVersion'];
    final status = ack['status'];
    final ackId = ack['id'];
    final ackChunkIndex = ack['chunkIndex'];
    final ackTotalChunks = ack['totalChunks'];
    final ackSha = ack['fileSha256'];
    final receiverId = ack['receiverId'];
    final ackAtMs = ack['ackAtMs'];
    final signature = ack['signature'];

    final isFinalChunk = chunkIndex == preparedFile.totalChunks - 1;
    final statusOk = isFinalChunk
        ? (status == 'received' || status == 'duplicate')
        : (status == 'chunk_received' || status == 'duplicate');

    if (version != ProtocolConstants.protocolVersion ||
        !statusOk ||
        ackId != transferId ||
        ackChunkIndex != chunkIndex ||
        ackTotalChunks != preparedFile.totalChunks ||
        ackSha != preparedFile.fileSha256 ||
        receiverId != peer.deviceId ||
        ackAtMs is! int ||
        signature is! String ||
        signature.isEmpty) {
      return const _ChunkAttemptResult.failed(
        'unexpected receiver acknowledgement',
        retryable: false,
      );
    }

    final nowUtc = DateTime.now().toUtc();
    final ackTime = DateTime.fromMillisecondsSinceEpoch(ackAtMs, isUtc: true);
    if (nowUtc.difference(ackTime).abs() >
        ProtocolConstants.messageFreshnessWindow) {
      return const _ChunkAttemptResult.failed(
        'device clocks differ by more than 5 minutes',
        retryable: false,
      );
    }

    await cipher.verifyLanFileChunkAckSignature(
      publicKey: trustedPeer.publicKey,
      signature: signature,
      ack: LanFileChunkAckMetadata(
        protocolVersion: ProtocolConstants.protocolVersion,
        roomId: settings.roomId,
        senderId: settings.deviceId,
        receiverId: peer.deviceId,
        transferId: transferId,
        chunkIndex: chunkIndex,
        totalChunks: preparedFile.totalChunks,
        fileSha256: preparedFile.fileSha256,
        status: status as String,
        ackAtMs: ackAtMs,
      ),
    );
    return const _ChunkAttemptResult.ok();
  }

  /// Best-effort read of the receiver's JSON `reason` from an error response.
  Future<String?> _readErrorReason(
    HttpClientResponse resp,
    Duration timeout,
  ) async {
    try {
      final text = await _readBoundedBody(
        resp,
        contentLength: resp.contentLength,
        maxBytes: maxAckBytes,
        timeout: timeout,
      ).timeout(timeout);
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) {
        final reason = decoded['reason'];
        final status = decoded['status'];
        final raw = reason is String
            ? reason
            : (status is String ? status : null);
        if (raw == null) return null;
        return raw.length > 160 ? raw.substring(0, 160) : raw;
      }
    } catch (_) {
      try {
        await resp.drain<void>().timeout(timeout);
      } catch (_) {}
    }
    return null;
  }

  Future<bool> _executeBoundedSend({
    required HttpClient client,
    required AppSettings settings,
    required PeerDevice peer,
    required TrustedPeer trustedPeer,
    required String transferId,
    required String text,
    int? expectedGeneration,
    bool Function()? shouldContinue,
  }) async {
    final watch = Stopwatch()..start();
    Duration remaining() {
      final left = requestTimeout - watch.elapsed;
      if (left <= Duration.zero) {
        throw TimeoutException('LAN transfer deadline exceeded');
      }
      return left;
    }

    final sentAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
    final metadata = TransferAuthMetadata(
      protocolVersion: ProtocolConstants.protocolVersion,
      roomId: settings.roomId,
      senderId: settings.deviceId,
      recipientId: peer.deviceId,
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

    if (!_isOutboundAllowed(
      settings,
      expectedGeneration: expectedGeneration,
      shouldContinue: shouldContinue,
    )) {
      return false;
    }

    final uri = Uri(
      scheme: 'http',
      host: peer.lanAddress,
      port: peer.lanPort,
      path: '/api/v1/transfer',
    );
    final req = await client.postUrl(uri).timeout(remaining());
    req.followRedirects = false;
    req.maxRedirects = 0;
    req.headers.contentType = ContentType.json;

    req.write(jsonEncode({
      'protocolVersion': ProtocolConstants.protocolVersion,
      'id': transferId,
      'roomId': settings.roomId,
      'senderId': settings.deviceId,
      'senderPlatform': PlatformAdapter.currentPlatform.wireName,
      'recipientId': peer.deviceId,
      'kind': 'text',
      'sentAtMs': sentAtMs,
      'senderSignature': senderSignature,
      'envelope': envelope.toJson(),
    }));

    final resp = await req.close().timeout(remaining());
    if (resp.statusCode != HttpStatus.ok) {
      final reason = await _readErrorReason(resp, remaining());
      _recordFailureReason(
        transferId,
        'receiver HTTP ${resp.statusCode}${reason != null ? ' $reason' : ''}',
      );
      return false;
    }

    final respText = await _readBoundedBody(
      resp,
      contentLength: resp.contentLength,
      maxBytes: maxAckBytes,
      timeout: remaining(),
    ).timeout(remaining());

    final ack = jsonDecode(respText);
    if (ack is! Map<String, dynamic>) return false;

    final version = ack['protocolVersion'];
    final status = ack['status'];
    final ackId = ack['id'];
    final receiverId = ack['receiverId'];
    final ackAtMs = ack['ackAtMs'];
    final signature = ack['signature'];

    if (version != ProtocolConstants.protocolVersion ||
        (status != 'received' && status != 'duplicate') ||
        ackId != transferId ||
        receiverId != peer.deviceId ||
        ackAtMs is! int ||
        signature is! String ||
        signature.isEmpty) {
      return false;
    }

    final nowUtc = DateTime.now().toUtc();
    final ackTime = DateTime.fromMillisecondsSinceEpoch(ackAtMs, isUtc: true);
    if (nowUtc.difference(ackTime).abs() >
        ProtocolConstants.messageFreshnessWindow) {
      return false;
    }

    await cipher.verifyLanAckSignature(
      publicKey: trustedPeer.publicKey,
      signature: signature,
      ack: LanAckMetadata(
        protocolVersion: ProtocolConstants.protocolVersion,
        roomId: settings.roomId,
        senderId: settings.deviceId,
        receiverId: peer.deviceId,
        transferId: transferId,
        status: status as String,
        ackAtMs: ackAtMs,
      ),
    );
    return true;
  }

  Future<void> stop() async {
    _stopped = true;
    _settings = null;
    _configuredPort = null;
    abortActiveOutboundTransfers();
    await _server?.close(force: true);
    _server = null;
  }
}
