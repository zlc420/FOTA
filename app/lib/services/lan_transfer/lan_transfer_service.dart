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

  HttpServer? _server;
  AppSettings? _settings;
  int? _configuredPort;
  int _settingsGeneration = 0;
  int _inFlightRequests = 0;
  bool _stopped = false;
  final Set<HttpClient> _activeOutboundClients = <HttpClient>{};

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
              ..write(jsonEncode({'status': 'rejected'}));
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
            request.response
              ..statusCode = HttpStatus.forbidden
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({'status': 'rejected'}));
            await request.response.close();
            return;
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
    } catch (_) {
      request.response
        ..statusCode = HttpStatus.badRequest
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'status': 'invalid_request'}));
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

    final client = HttpClient()..connectionTimeout = requestTimeout;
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

    final client = HttpClient()..connectionTimeout = fileChunkTimeout;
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
        final chunkOk = await _executeBoundedFileChunkSend(
          client: client,
          settings: settings,
          peer: peer,
          trustedPeer: trustedPeer,
          transferId: transferId,
          preparedFile: preparedFile,
          chunkIndex: chunkIndex,
          clearBytes: clearBytes,
          expectedGeneration: expectedGeneration,
          shouldContinue: shouldContinue,
        ).timeout(fileChunkTimeout);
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
      return true;
    } catch (_) {
      return false;
    } finally {
      _activeOutboundClients.remove(client);
      client.close(force: true);
    }
  }

  Future<bool> _executeBoundedFileChunkSend({
    required HttpClient client,
    required AppSettings settings,
    required PeerDevice peer,
    required TrustedPeer trustedPeer,
    required String transferId,
    required PreparedOutboundFile preparedFile,
    required int chunkIndex,
    required List<int> clearBytes,
    int? expectedGeneration,
    bool Function()? shouldContinue,
  }) async {
    final watch = Stopwatch()..start();
    Duration remaining() {
      final left = fileChunkTimeout - watch.elapsed;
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
      return false;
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
      await resp.drain<void>().timeout(remaining());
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
      return false;
    }

    final nowUtc = DateTime.now().toUtc();
    final ackTime = DateTime.fromMillisecondsSinceEpoch(ackAtMs, isUtc: true);
    if (nowUtc.difference(ackTime).abs() >
        ProtocolConstants.messageFreshnessWindow) {
      return false;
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
    return true;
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
      await resp.drain<void>().timeout(remaining());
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
