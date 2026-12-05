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
);

class _PayloadTooLargeException implements Exception {
  const _PayloadTooLargeException();
}

/// Local HTTP server and client for authenticated, size-bounded LAN direct transfers.
class LanTransferService {
  LanTransferService({
    required this.cipher,
    required this.inboundGuard,
    required this.onIncomingTransfer,
    this.maxBodyBytes = ProtocolConstants.maxLanBodyBytes,
  });

  final PayloadCipher cipher;
  final InboundTransferGuard inboundGuard;
  final IncomingTransferCallback onIncomingTransfer;
  final int maxBodyBytes;

  HttpServer? _server;
  AppSettings? _settings;

  bool get isRunning => _server != null;
  int? get boundPort => _server?.port;

  Future<void> start(AppSettings settings) async {
    await stop();
    _settings = settings;

    try {
      final server = await HttpServer.bind(
        InternetAddress.anyIPv4,
        settings.httpPort,
        shared: true,
      );
      _server = server;
      server.listen(_handleRequest);
    } catch (_) {
      // Port may already be occupied; cloud relay remains available.
    }
  }

  Future<String> _readBoundedBody(HttpRequest request) async {
    final contentLength = request.contentLength;
    if (contentLength > maxBodyBytes) {
      throw const _PayloadTooLargeException();
    }

    final chunks = <int>[];
    await for (final chunk in request) {
      if (chunks.length + chunk.length > maxBodyBytes) {
        throw const _PayloadTooLargeException();
      }
      chunks.addAll(chunk);
    }
    return utf8.decode(chunks);
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final settings = _settings;
    if (settings == null) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      await request.response.close();
      return;
    }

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
        final rawBody = await _readBoundedBody(request);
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
        );

        switch (decision.status) {
          case InboundStatus.accepted:
            final record = decision.record!;
            await onIncomingTransfer(record);
            request.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({
                'status': 'received',
                'id': record.id,
                'receiverId': settings.deviceId,
              }));
            await request.response.close();
            return;

          case InboundStatus.duplicate:
            final record = decision.record!;
            request.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({
                'status': 'duplicate',
                'id': record.id,
                'receiverId': settings.deviceId,
              }));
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
    } catch (_) {
      request.response
        ..statusCode = HttpStatus.badRequest
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'status': 'invalid_request'}));
      await request.response.close();
    }
  }

  Future<bool> sendTextDirect({
    required AppSettings settings,
    required PeerDevice peer,
    required String transferId,
    required String text,
  }) async {
    if (!peer.isLanReachable) return false;

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 3);
    try {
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

      final uri = Uri(
        scheme: 'http',
        host: peer.lanAddress,
        port: peer.lanPort,
        path: '/api/v1/transfer',
      );
      final req = await client.postUrl(uri).timeout(const Duration(seconds: 4));
      req.headers.contentType = ContentType.json;

      final body = jsonEncode({
        'protocolVersion': ProtocolConstants.protocolVersion,
        'id': transferId,
        'roomId': settings.roomId,
        'senderId': settings.deviceId,
        'senderName': settings.deviceName,
        'senderPlatform': PlatformAdapter.currentPlatform.wireName,
        'recipientId': peer.deviceId,
        'kind': 'text',
        'sentAtMs': sentAtMs,
        'envelope': envelope.toJson(),
      });
      req.write(body);

      final resp = await req.close().timeout(const Duration(seconds: 4));
      if (resp.statusCode != HttpStatus.ok) {
        await resp.drain<void>().timeout(const Duration(seconds: 2));
        return false;
      }

      final respText = await utf8.decoder
          .bind(resp)
          .join()
          .timeout(const Duration(seconds: 3));
      final ack = jsonDecode(respText);
      if (ack is! Map<String, dynamic>) return false;

      final status = ack['status'];
      final ackId = ack['id'];
      final receiverId = ack['receiverId'];
      return (status == 'received' || status == 'duplicate') &&
          ackId == transferId &&
          receiverId == peer.deviceId;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }
}
