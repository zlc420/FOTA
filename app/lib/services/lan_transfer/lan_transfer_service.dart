import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../core/config/app_config.dart';
import '../../core/crypto/payload_cipher.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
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
    this.isGenerationValid,
    this.httpClientFactory,
    this.maxBodyBytes = ProtocolConstants.maxLanBodyBytes,
    this.maxAckBytes = ProtocolConstants.maxLanAckBytes,
    this.maxConcurrentRequests = ProtocolConstants.maxLanConcurrentRequests,
    this.requestTimeout = ProtocolConstants.lanRequestTimeout,
  });

  final PayloadCipher cipher;
  final InboundTransferGuard inboundGuard;
  final IncomingTransferCallback onIncomingTransfer;
  final bool Function(int capturedGen)? isGenerationValid;
  final HttpClient Function()? httpClientFactory;
  final int maxBodyBytes;
  final int maxAckBytes;
  final int maxConcurrentRequests;
  final Duration requestTimeout;

  HttpServer? _server;
  AppSettings? _settings;
  int _settingsGeneration = 0;
  int _inFlightRequests = 0;

  bool get isRunning => _server != null;
  int? get boundPort => _server?.port;
  bool get hasInFlightRequests => _inFlightRequests > 0;

  Future<void> start(
    AppSettings settings, {
    int settingsGeneration = 0,
  }) async {
    await stop();
    _settings = settings;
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
              _settings == settings &&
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

  Future<bool> sendTextDirect({
    required AppSettings settings,
    required PeerDevice peer,
    required String transferId,
    required String text,
  }) async {
    if (!peer.isLanReachable) return false;
    final trustedPeer = settings.trustedPeers[peer.deviceId];
    if (trustedPeer == null) return false;

    final client =
        (httpClientFactory != null ? httpClientFactory!() : HttpClient())
          ..connectionTimeout = requestTimeout
          ..findProxy = ((_) => 'DIRECT');
    try {
      return await _executeBoundedSend(
        client: client,
        settings: settings,
        peer: peer,
        trustedPeer: trustedPeer,
        transferId: transferId,
        text: text,
      ).timeout(requestTimeout);
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> _executeBoundedSend({
    required HttpClient client,
    required AppSettings settings,
    required PeerDevice peer,
    required TrustedPeer trustedPeer,
    required String transferId,
    required String text,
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
    await _server?.close(force: true);
    _server = null;
  }
}
