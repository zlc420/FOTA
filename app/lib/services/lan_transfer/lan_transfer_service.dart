import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../core/config/app_config.dart';
import '../../core/crypto/payload_cipher.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';

typedef IncomingTransferCallback = void Function(TransferRecord record);

/// Local HTTP server and client for high-speed LAN direct transfers.
class LanTransferService {
  LanTransferService({
    required this.cipher,
    required this.onIncomingTransfer,
  });

  final PayloadCipher cipher;
  final IncomingTransferCallback onIncomingTransfer;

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
      // Port may already be occupied; cloud relay remains active.
    }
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
            'deviceId': settings.deviceId,
            'deviceName': settings.deviceName,
            'platform': PlatformAdapter.currentPlatform.wireName,
          }));
        await request.response.close();
        return;
      }

      if (request.method == 'POST' && request.uri.path == '/api/v1/transfer') {
        final rawBody = await utf8.decoder.bind(request).join();
        final data = jsonDecode(rawBody) as Map<String, dynamic>;

        if (data['roomId'] != settings.roomId) {
          request.response.statusCode = HttpStatus.forbidden;
          await request.response.close();
          return;
        }

        final encrypted = (data['encrypted'] as bool?) ?? true;
        final rawPayload = (data['payload'] as String?) ?? '';
        final text = encrypted
            ? cipher.decryptText(rawPayload, settings.pairKey)
            : rawPayload;

        final record = TransferRecord(
          id: (data['id'] as String?) ??
              'lan-${DateTime.now().millisecondsSinceEpoch}',
          direction: TransferDirection.received,
          kind: TransferKind.text,
          channel: TransportChannel.lan,
          peerName: (data['senderName'] as String?) ?? '局域网设备',
          content: text,
          createdAt: DateTime.now(),
        );

        onIncomingTransfer(record);

        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'status': 'received', 'id': record.id}));
        await request.response.close();
        return;
      }

      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
    } catch (e) {
      request.response
        ..statusCode = HttpStatus.badRequest
        ..write('invalid transfer request: $e');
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
      final uri = Uri(
        scheme: 'http',
        host: peer.lanAddress,
        port: peer.lanPort,
        path: '/api/v1/transfer',
      );
      final req = await client.postUrl(uri);
      req.headers.contentType = ContentType.json;

      final body = jsonEncode({
        'id': transferId,
        'senderId': settings.deviceId,
        'senderName': settings.deviceName,
        'senderPlatform': PlatformAdapter.currentPlatform.wireName,
        'kind': 'text',
        'roomId': settings.roomId,
        'encrypted': true,
        'payload': cipher.encryptText(text, settings.pairKey),
        'createdAt': DateTime.now().toUtc().toIso8601String(),
      });
      req.write(body);

      final resp = await req.close().timeout(const Duration(seconds: 4));
      await resp.drain<void>();
      return resp.statusCode == HttpStatus.ok;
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
