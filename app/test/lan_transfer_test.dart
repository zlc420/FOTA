import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fota_app/core/config/app_config.dart';
import 'package:fota_app/core/crypto/payload_cipher.dart';
import 'package:fota_app/core/models/models.dart';
import 'package:fota_app/core/storage/settings_store.dart';
import 'package:fota_app/services/lan_transfer/lan_transfer_service.dart';
import 'package:fota_app/services/router/inbound_guard.dart';
import 'package:fota_app/services/router/transfer_router.dart';

void main() {
  group('AesGcmPayloadCipher (HKDF + AES-256-GCM)', () {
    final cipher = AesGcmPayloadCipher();
    const pairKey = 'super-high-entropy-pair-key-2026';

    const meta = TransferAuthMetadata(
      protocolVersion: 2,
      roomId: 'fota-room-01',
      senderId: 'sender-uuid-1',
      recipientId: 'receiver-uuid-1',
      transferId: 'tx-uuid-1',
      kind: 'text',
      sentAtMs: 1733356800000,
    );

    test('encrypts and decrypts UTF-8 text with unique nonces', () async {
      const original = '  FOTA 隔空传送 🚀 https://example.com  ';

      final e1 = await cipher.encryptText(
        plaintext: original,
        pairKey: pairKey,
        metadata: meta,
      );
      final e2 = await cipher.encryptText(
        plaintext: original,
        pairKey: pairKey,
        metadata: meta,
      );

      expect(e1.nonce, isNot(equals(e2.nonce)));
      expect(e1.ciphertext, isNot(equals(e2.ciphertext)));

      final decrypted = await cipher.decryptText(
        envelope: e1,
        pairKey: pairKey,
        metadata: meta,
      );
      expect(decrypted, equals(original));
    });

    test('rejects wrong key, tampered MAC, and tampered AAD', () async {
      final env = await cipher.encryptText(
        plaintext: 'secret clipboard',
        pairKey: pairKey,
        metadata: meta,
      );

      // Wrong key
      await expectLater(
        cipher.decryptText(
          envelope: env,
          pairKey: 'wrong-high-entropy-pair-key-9999',
          metadata: meta,
        ),
        throwsA(isA<CipherAuthenticationException>()),
      );

      // Tampered MAC
      final macBytes = base64Decode(env.mac);
      macBytes[0] ^= 0xFF;
      final tamperedEnv = EncryptedEnvelope(
        nonce: env.nonce,
        ciphertext: env.ciphertext,
        mac: base64Encode(macBytes),
      );
      await expectLater(
        cipher.decryptText(
          envelope: tamperedEnv,
          pairKey: pairKey,
          metadata: meta,
        ),
        throwsA(isA<CipherAuthenticationException>()),
      );

      // Tampered AAD (senderId swapped)
      const swappedMeta = TransferAuthMetadata(
        protocolVersion: 2,
        roomId: 'fota-room-01',
        senderId: 'evil-sender-uuid',
        recipientId: 'receiver-uuid-1',
        transferId: 'tx-uuid-1',
        kind: 'text',
        sentAtMs: 1733356800000,
      );
      await expectLater(
        cipher.decryptText(
          envelope: env,
          pairKey: pairKey,
          metadata: swappedMeta,
        ),
        throwsA(isA<CipherAuthenticationException>()),
      );
    });

    test('derives independent relay room token and device auth token', () async {
      final roomToken = await cipher.deriveRelayRoomToken(
        pairKey: pairKey,
        roomId: 'fota-room-01',
      );
      final devToken = await cipher.deriveDeviceAuthToken(
        deviceSecret: 'device-secret-high-entropy-1234',
        roomId: 'fota-room-01',
        deviceId: 'dev-1',
      );
      expect(roomToken.length, greaterThanOrEqualTo(32));
      expect(devToken.length, greaterThanOrEqualTo(32));
      expect(roomToken, isNot(equals(pairKey)));
      expect(roomToken, isNot(equals(devToken)));
    });
  });

  group('InboundTransferGuard (anti-replay & atomic dedup)', () {
    final cipher = AesGcmPayloadCipher();
    final baseTime = DateTime.utc(2026, 12, 5, 10, 0, 0);

    const receiverSettings = AppSettings(
      deviceId: 'win-receiver',
      deviceSecret: 'win-device-secret-1234567890',
      deviceName: 'Windows PC',
      roomId: 'fota-room-guard',
      pairKey: 'pair-key-high-entropy-12345678',
      relayUrl: '',
    );

    Future<Map<String, dynamic>> buildSignedMsg({
      required String transferId,
      required int sentAtMs,
      String text = 'hello guard',
      String key = 'pair-key-high-entropy-12345678',
    }) async {
      final meta = TransferAuthMetadata(
        protocolVersion: 2,
        roomId: receiverSettings.roomId,
        senderId: 'android-sender',
        recipientId: receiverSettings.deviceId,
        transferId: transferId,
        kind: 'text',
        sentAtMs: sentAtMs,
      );
      final env = await cipher.encryptText(
        plaintext: text,
        pairKey: key,
        metadata: meta,
      );
      return {
        'protocolVersion': 2,
        'id': transferId,
        'roomId': receiverSettings.roomId,
        'senderId': 'android-sender',
        'senderName': 'Android Phone',
        'recipientId': receiverSettings.deviceId,
        'kind': 'text',
        'sentAtMs': sentAtMs,
        'envelope': env.toJson(),
      };
    }

    test('accepts fresh message once and marks replay as duplicate', () async {
      final guard = InboundTransferGuard(
        cipher: cipher,
        clock: () => baseTime,
      );
      final msg = await buildSignedMsg(
        transferId: 'tx-dedup-1',
        sentAtMs: baseTime.millisecondsSinceEpoch,
      );

      final first = await guard.verifyAndAccept(
        message: msg,
        settings: receiverSettings,
        channel: TransportChannel.lan,
      );
      expect(first.status, equals(InboundStatus.accepted));
      expect(first.record!.content, equals('hello guard'));

      final second = await guard.verifyAndAccept(
        message: msg,
        settings: receiverSettings,
        channel: TransportChannel.cloud,
      );
      expect(second.status, equals(InboundStatus.duplicate));
      expect(second.record!.id, equals('tx-dedup-1'));
    });

    test('rejects expired messages and plaintext downgrade', () async {
      final guard = InboundTransferGuard(
        cipher: cipher,
        clock: () => baseTime,
      );

      final expired = await buildSignedMsg(
        transferId: 'tx-old',
        sentAtMs: baseTime
            .subtract(const Duration(minutes: 6))
            .millisecondsSinceEpoch,
      );
      final resExpired = await guard.verifyAndAccept(
        message: expired,
        settings: receiverSettings,
        channel: TransportChannel.lan,
      );
      expect(resExpired.status, equals(InboundStatus.rejected));

      final plaintextAttempt = {
        'protocolVersion': 2,
        'id': 'tx-plain',
        'roomId': receiverSettings.roomId,
        'senderId': 'android-sender',
        'kind': 'text',
        'encrypted': false,
        'payload': 'hijack clipboard',
        'sentAtMs': baseTime.millisecondsSinceEpoch,
      };
      final resPlain = await guard.verifyAndAccept(
        message: plaintextAttempt,
        settings: receiverSettings,
        channel: TransportChannel.lan,
      );
      expect(resPlain.status, equals(InboundStatus.rejected));
    });
  });

  group('LanTransferService HTTP security & loopback', () {
    test('delivers AEAD transfer, deduplicates retry, rejects plaintext & oversize', () async {
      final cipher = AesGcmPayloadCipher();
      final guard = InboundTransferGuard(cipher: cipher);
      final received = <TransferRecord>[];

      final receiver = LanTransferService(
        cipher: cipher,
        inboundGuard: guard,
        onIncomingTransfer: received.add,
        maxBodyBytes: 4096,
      );

      const receiverSettings = AppSettings(
        deviceId: 'win-receiver',
        deviceSecret: 'win-secret-123456789012',
        deviceName: 'Windows PC',
        roomId: 'fota-room-lan',
        pairKey: 'lan-pair-key-high-entropy-1234',
        relayUrl: '',
        httpPort: 0,
      );
      await receiver.start(receiverSettings);
      addTearDown(receiver.stop);

      final port = receiver.boundPort!;
      final sender = LanTransferService(
        cipher: cipher,
        inboundGuard: InboundTransferGuard(cipher: cipher),
        onIncomingTransfer: (_) {},
      );
      const senderSettings = AppSettings(
        deviceId: 'android-sender',
        deviceSecret: 'and-secret-123456789012',
        deviceName: 'Android Phone',
        roomId: 'fota-room-lan',
        pairKey: 'lan-pair-key-high-entropy-1234',
        relayUrl: '',
      );
      final peer = PeerDevice(
        deviceId: 'win-receiver',
        deviceName: 'Windows PC',
        platform: DevicePlatform.windows,
        lanAddress: '127.0.0.1',
        lanPort: port,
      );

      // 1. Valid encrypted send succeeds
      final ok = await sender.sendTextDirect(
        settings: senderSettings,
        peer: peer,
        transferId: 'tx-lan-1',
        text: '  Hello from Android!  ',
      );
      expect(ok, isTrue);
      expect(received.length, equals(1));
      expect(received.first.content, equals('  Hello from Android!  '));

      // 2. Retry with same transferId returns idempotent ACK without duplicating
      final retryOk = await sender.sendTextDirect(
        settings: senderSettings,
        peer: peer,
        transferId: 'tx-lan-1',
        text: '  Hello from Android!  ',
      );
      expect(retryOk, isTrue);
      expect(received.length, equals(1));

      // 3. Raw HTTP plaintext downgrade rejected with 403
      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final plainReq = await client.post('127.0.0.1', port, '/api/v1/transfer');
      plainReq.write(jsonEncode({
        'protocolVersion': 2,
        'id': 'tx-evil',
        'roomId': 'fota-room-lan',
        'senderId': 'evil',
        'encrypted': false,
        'payload': 'evil',
      }));
      final plainResp = await plainReq.close();
      expect(plainResp.statusCode, equals(HttpStatus.forbidden));
      await plainResp.drain<void>();

      // 4. Oversized body rejected with 413
      final bigReq = await client.post('127.0.0.1', port, '/api/v1/transfer');
      bigReq.write('A' * 8192);
      final bigResp = await bigReq.close();
      expect(bigResp.statusCode, equals(HttpStatus.requestEntityTooLarge));
      await bigResp.drain<void>();
    });
  });

  group('WSS enforcement & Router persistence/policy', () {
    test('enforces wss:// for non-loopback relay hosts and blocks query strings', () {
      expect(
        AppSettings.validateRelayUrl('ws://relay.example.com/ws').isValid,
        isFalse,
      );
      expect(
        AppSettings.validateRelayUrl('wss://relay.example.com/ws?room=a').isValid,
        isFalse,
      );
      expect(
        AppSettings.validateRelayUrl('wss://relay.example.com/ws').isValid,
        isTrue,
      );
      expect(
        AppSettings.validateRelayUrl('ws://127.0.0.1:8080/ws').isValid,
        isTrue,
      );
    });

    test('persists settings across restarts, defaults autoCopy=false, and disables LAN in cloudOnly', () async {
      final store = InMemorySettingsStore();
      final router1 = TransferRouter(settingsStore: store, autoStart: false);
      addTearDown(router1.dispose);

      await router1.initialize(startNetwork: false);
      expect(router1.settings.autoCopyIncomingText, isFalse);

      final savedSettings = router1.settings.copyWith(
        deviceName: 'MyWinPC',
        routePreference: TransferRoutePreference.cloudOnly,
        relayUrl: '',
      );
      await router1.updateSettings(savedSettings);
      expect(router1.lanReady, isFalse);

      final router2 = TransferRouter(settingsStore: store, autoStart: false);
      addTearDown(router2.dispose);
      await router2.initialize(startNetwork: false);
      expect(router2.settings.deviceId, equals(router1.settings.deviceId));
      expect(router2.settings.pairKey, equals(router1.settings.pairKey));
      expect(router2.settings.deviceName, equals('MyWinPC'));
    });
  });
}
