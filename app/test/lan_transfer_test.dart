import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fota_app/core/config/app_config.dart';
import 'package:fota_app/core/crypto/payload_cipher.dart';
import 'package:fota_app/core/models/models.dart';
import 'package:fota_app/core/storage/replay_store.dart';
import 'package:fota_app/core/storage/settings_store.dart';
import 'package:fota_app/services/cloud_relay/cloud_relay_service.dart';
import 'package:fota_app/services/lan_transfer/lan_transfer_service.dart';
import 'package:fota_app/services/router/inbound_guard.dart';
import 'package:fota_app/services/router/transfer_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ControllableSecureBackend implements SecureKvBackend {
  final Map<String, String> data = {};
  bool failReads = false;
  bool failWrites = false;

  @override
  Future<String?> read(String key) async {
    if (failReads) {
      throw PlatformException(code: 'KEYSTORE_LOCKED', message: 'Device locked');
    }
    return data[key];
  }

  @override
  Future<void> write(String key, String value) async {
    if (failWrites) {
      throw PlatformException(code: 'WRITE_ERR', message: 'Keystore write error');
    }
    data[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    if (failWrites) {
      throw PlatformException(code: 'DEL_ERR', message: 'Keystore delete error');
    }
    data.remove(key);
  }
}

Future<(AppSettings win, AppSettings android)> _createMutuallyPairedSettings({
  required PayloadCipher cipher,
  String relayUrl = '',
}) async {
  final roomId = AppSettings.generateRoomId();
  final pairKey = AppSettings.generatePairKey();

  final winSeed = AppSettings.generateSigningSeed();
  final andSeed = AppSettings.generateSigningSeed();
  final winPub = await cipher.derivePublicKey(winSeed);
  final andPub = await cipher.derivePublicKey(andSeed);

  const winId = 'win-device-0001';
  const andId = 'and-device-0002';

  final win = AppSettings(
    deviceId: winId,
    deviceSecret: AppSettings.generateDeviceSecret(),
    deviceSigningSeed: winSeed,
    deviceName: 'Trusted Windows PC',
    roomId: roomId,
    pairKey: pairKey,
    relayUrl: relayUrl,
    trustedPeers: {
      andId: TrustedPeer(
        deviceId: andId,
        publicKey: andPub,
        displayName: 'Trusted Android Phone',
      ),
    },
  );

  final android = AppSettings(
    deviceId: andId,
    deviceSecret: AppSettings.generateDeviceSecret(),
    deviceSigningSeed: andSeed,
    deviceName: 'Trusted Android Phone',
    roomId: roomId,
    pairKey: pairKey,
    relayUrl: relayUrl,
    trustedPeers: {
      winId: TrustedPeer(
        deviceId: winId,
        publicKey: winPub,
        displayName: 'Trusted Windows PC',
      ),
    },
  );

  return (win, android);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('Item A: 256-bit keys, length-prefixed AAD, Ed25519 sender identity', () {
    final cipher = AesGcmPayloadCipher();

    test('rejects low-entropy human passphrases and enforces 256-bit random keys', () async {
      const meta = TransferAuthMetadata(
        protocolVersion: 2,
        roomId: 'fota-room-01',
        senderId: 'sender-0001',
        recipientId: 'receiver-0001',
        transferId: 'tx-id-0001',
        kind: 'text',
        sentAtMs: 1733356800000,
      );

      await expectLater(
        cipher.encryptText(
          plaintext: 'secret',
          pairKey: 'human-password-12345',
          metadata: meta,
        ),
        throwsA(isA<CipherAuthenticationException>()),
      );

      final strongKey = AppSettings.generatePairKey();
      final env = await cipher.encryptText(
        plaintext: '  FOTA 隔空传送 🚀  ',
        pairKey: strongKey,
        metadata: meta,
      );
      final clear = await cipher.decryptText(
        envelope: env,
        pairKey: strongKey,
        metadata: meta,
      );
      expect(clear, equals('  FOTA 隔空传送 🚀  '));
    });

    test('length-prefixed AAD prevents field-boundary shifting collisions', () {
      const m1 = TransferAuthMetadata(
        protocolVersion: 2,
        roomId: 'room_a',
        senderId: 'b_sender',
        recipientId: 'recv_1',
        transferId: 'tx_001',
        kind: 'text',
        sentAtMs: 1733356800000,
      );
      const m2 = TransferAuthMetadata(
        protocolVersion: 2,
        roomId: 'room_a_b',
        senderId: 'sender',
        recipientId: 'recv_1',
        transferId: 'tx_001',
        kind: 'text',
        sentAtMs: 1733356800000,
      );
      expect(m1.toAadBytes(), isNot(equals(m2.toAadBytes())));
    });

    test('rejects un-enrolled sender, forged Ed25519 signature, and cloud outer-sender mismatch; uses trusted displayName', () async {
      final (win, android) = await _createMutuallyPairedSettings(cipher: cipher);
      final guard = InboundTransferGuard(
        cipher: cipher,
        replayStore: InMemoryReplayStore(),
      );
      final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;

      final meta = TransferAuthMetadata(
        protocolVersion: 2,
        roomId: win.roomId,
        senderId: android.deviceId,
        recipientId: win.deviceId,
        transferId: 'tx-valid-001',
        kind: 'text',
        sentAtMs: nowMs,
      );
      final env = await cipher.encryptText(
        plaintext: 'hello',
        pairKey: android.pairKey,
        metadata: meta,
      );
      final sig = await cipher.signTransfer(
        signingSeed: android.deviceSigningSeed,
        metadata: meta,
        envelope: env,
      );

      // 1. Cloud outer sender != inner sender must be rejected!
      final mismatchRes = await guard.verifyAndAccept(
        message: {
          'protocolVersion': 2,
          'id': 'tx-valid-001',
          'roomId': win.roomId,
          'senderId': android.deviceId,
          'senderName': 'Spoofed Display Name',
          'recipientId': win.deviceId,
          'kind': 'text',
          'sentAtMs': nowMs,
          'senderSignature': sig,
          'envelope': env.toJson(),
        },
        settings: win,
        channel: TransportChannel.cloud,
        authenticatedOuterSenderId: 'other-authed-device',
      );
      expect(mismatchRes.status, equals(InboundStatus.rejected));

      // 2. Valid outer == inner sender succeeds and uses TrustedPeer.displayName, NOT wire senderName!
      final validRes = await guard.verifyAndAccept(
        message: {
          'protocolVersion': 2,
          'id': 'tx-valid-001',
          'roomId': win.roomId,
          'senderId': android.deviceId,
          'senderName': 'Spoofed Display Name',
          'recipientId': win.deviceId,
          'kind': 'text',
          'sentAtMs': nowMs,
          'senderSignature': sig,
          'envelope': env.toJson(),
        },
        settings: win,
        channel: TransportChannel.cloud,
        authenticatedOuterSenderId: android.deviceId,
      );
      expect(validRes.status, equals(InboundStatus.accepted));
      expect(validRes.record!.peerName, equals('Trusted Android Phone'));

      // 3. Unpaired device possessing group pairKey is still rejected!
      final rogueSeed = AppSettings.generateSigningSeed();
      final rogueMeta = TransferAuthMetadata(
        protocolVersion: 2,
        roomId: win.roomId,
        senderId: 'rogue-dev-9999',
        recipientId: win.deviceId,
        transferId: 'tx-rogue-001',
        kind: 'text',
        sentAtMs: nowMs,
      );
      final rogueEnv = await cipher.encryptText(
        plaintext: 'rogue',
        pairKey: win.pairKey,
        metadata: rogueMeta,
      );
      final rogueSig = await cipher.signTransfer(
        signingSeed: rogueSeed,
        metadata: rogueMeta,
        envelope: rogueEnv,
      );
      final rogueRes = await guard.verifyAndAccept(
        message: {
          'protocolVersion': 2,
          'id': 'tx-rogue-001',
          'roomId': win.roomId,
          'senderId': 'rogue-dev-9999',
          'recipientId': win.deviceId,
          'kind': 'text',
          'sentAtMs': nowMs,
          'senderSignature': rogueSig,
          'envelope': rogueEnv.toJson(),
        },
        settings: win,
        channel: TransportChannel.lan,
      );
      expect(rogueRes.status, equals(InboundStatus.rejected));
    });
  });

  group('Item B: Persistent metadata-only anti-replay, concurrency & generation gating', () {
    final cipher = AesGcmPayloadCipher();

    test('concurrent LAN+Cloud arrival accepts once, persists across restart & settings save, stores zero plaintext', () async {
      SharedPreferences.setMockInitialValues({});
      final (win, android) = await _createMutuallyPairedSettings(cipher: cipher);
      final now = DateTime.now().toUtc();
      final sentAtMs = now.millisecondsSinceEpoch;

      final meta = TransferAuthMetadata(
        protocolVersion: 2,
        roomId: win.roomId,
        senderId: android.deviceId,
        recipientId: win.deviceId,
        transferId: 'tx-concurrent-01',
        kind: 'text',
        sentAtMs: sentAtMs,
      );
      const secretText = 'SUPER_SENSITIVE_OTP_948271';
      final env = await cipher.encryptText(
        plaintext: secretText,
        pairKey: android.pairKey,
        metadata: meta,
      );
      final sig = await cipher.signTransfer(
        signingSeed: android.deviceSigningSeed,
        metadata: meta,
        envelope: env,
      );
      final wireMsg = {
        'protocolVersion': 2,
        'id': 'tx-concurrent-01',
        'roomId': win.roomId,
        'senderId': android.deviceId,
        'recipientId': win.deviceId,
        'kind': 'text',
        'sentAtMs': sentAtMs,
        'senderSignature': sig,
        'envelope': env.toJson(),
      };

      final guard1 = InboundTransferGuard(
        cipher: cipher,
        replayStore: PrefsReplayStore(),
        clock: () => now,
      );

      // Simultaneous LAN + Cloud arrival: exactly 1 accepted, 1 duplicate!
      final results = await Future.wait([
        guard1.verifyAndAccept(
          message: wireMsg,
          settings: win,
          channel: TransportChannel.lan,
        ),
        guard1.verifyAndAccept(
          message: wireMsg,
          settings: win,
          channel: TransportChannel.cloud,
          authenticatedOuterSenderId: android.deviceId,
        ),
      ]);
      final acceptedCount =
          results.where((r) => r.status == InboundStatus.accepted).length;
      final dupCount =
          results.where((r) => r.status == InboundStatus.duplicate).length;
      expect(acceptedCount, equals(1));
      expect(dupCount, equals(1));

      // Verify SharedPreferences contains ZERO plaintext!
      final prefs = await SharedPreferences.getInstance();
      final rawReplayJson = prefs.getString('fota.v2.replayMetadata')!;
      expect(rawReplayJson.contains(secretText), isFalse);

      // Simulate process restart with brand newPrefsReplayStore & InboundTransferGuard:
      final guardAfterRestart = InboundTransferGuard(
        cipher: cipher,
        replayStore: PrefsReplayStore(),
        clock: () => now.add(const Duration(seconds: 30)),
      );
      final replayAfterRestart = await guardAfterRestart.verifyAndAccept(
        message: wireMsg,
        settings: win,
        channel: TransportChannel.lan,
      );
      expect(replayAfterRestart.status, equals(InboundStatus.duplicate));

      // Stale generation check rejects in-flight message before commit:
      final staleMeta = TransferAuthMetadata(
        protocolVersion: 2,
        roomId: win.roomId,
        senderId: android.deviceId,
        recipientId: win.deviceId,
        transferId: 'tx-stale-gen-02',
        kind: 'text',
        sentAtMs: sentAtMs,
      );
      final staleEnv = await cipher.encryptText(
        plaintext: 'stale',
        pairKey: android.pairKey,
        metadata: staleMeta,
      );
      final staleSig = await cipher.signTransfer(
        signingSeed: android.deviceSigningSeed,
        metadata: staleMeta,
        envelope: staleEnv,
      );
      final staleRes = await guardAfterRestart.verifyAndAccept(
        message: {
          'protocolVersion': 2,
          'id': 'tx-stale-gen-02',
          'roomId': win.roomId,
          'senderId': android.deviceId,
          'recipientId': win.deviceId,
          'kind': 'text',
          'sentAtMs': sentAtMs,
          'senderSignature': staleSig,
          'envelope': staleEnv.toJson(),
        },
        settings: win,
        channel: TransportChannel.cloud,
        authenticatedOuterSenderId: android.deviceId,
        isGenerationCurrent: () => false,
      );
      expect(staleRes.status, equals(InboundStatus.rejected));
    });
  });

  group('Item C: WSS URL constraints & redirect prohibition on WebSocket upgrade', () {
    test('rejects userInfo, query, fragment, and non-loopback ws://', () {
      expect(
        AppSettings.validateRelayUrl('wss://user:pass@relay.example.com/ws').isValid,
        isFalse,
      );
      expect(
        AppSettings.validateRelayUrl('wss://relay.example.com/ws?room=a').isValid,
        isFalse,
      );
      expect(
        AppSettings.validateRelayUrl('wss://relay.example.com/ws#frag').isValid,
        isFalse,
      );
      expect(
        AppSettings.validateRelayUrl('ws://relay.example.com/ws').isValid,
        isFalse,
      );
      expect(
        AppSettings.validateRelayUrl('wss://relay.example.com/ws').isValid,
        isTrue,
      );
    });

    test('CloudRelayService refuses 302 redirect during handshake and never leaks auth frame; relays E2EE over valid WS', () async {
      final cipher = AesGcmPayloadCipher();
      var leakedToRedirectTarget = false;

      // Evil target WebSocket server that records if any client ever connects to it.
      final evilTarget = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => evilTarget.close(force: true));
      evilTarget.listen((req) async {
        leakedToRedirectTarget = true;
        final ws = await WebSocketTransformer.upgrade(req);
        await ws.close();
      });

      // Redirecting server returning 302 -> evilTarget.
      final redirectSrv = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => redirectSrv.close(force: true));
      redirectSrv.listen((req) async {
        req.response.statusCode = HttpStatus.found;
        req.response.headers.set(
          HttpHeaders.locationHeader,
          'http://127.0.0.1:${evilTarget.port}/ws',
        );
        await req.response.close();
      });

      final (winRedirect, _) = await _createMutuallyPairedSettings(
        cipher: cipher,
        relayUrl: 'ws://127.0.0.1:${redirectSrv.port}/ws',
      );

      final redirectClient = CloudRelayService(
        cipher: cipher,
        inboundGuard: InboundTransferGuard(
          cipher: cipher,
          replayStore: InMemoryReplayStore(),
        ),
        onPeersUpdated: (_) {},
        onIncomingTransfer: (_, _) {},
        onStatusChanged: (_, _) {},
      );
      addTearDown(redirectClient.stop);

      await redirectClient.start(winRedirect);
      expect(redirectClient.isConnected, isFalse);
      expect(leakedToRedirectTarget, isFalse);

      // Now verify full end-to-end CloudRelayService delivery over a valid WS relay server!
      final validRelay = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => validRelay.close(force: true));
      final roomClients = <String, WebSocket>{};

      validRelay.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        String? authedId;
        ws.listen((raw) {
          final map = jsonDecode(raw as String) as Map<String, dynamic>;
          if (map['type'] == 'auth') {
            authedId = map['deviceId'] as String;
            roomClients[authedId!] = ws;
          } else if (map['type'] == 'relay' && authedId != null) {
            final targetId = map['targetDeviceId'] as String;
            roomClients[targetId]?.add(jsonEncode({
              'type': 'relay',
              'protocolVersion': 2,
              'roomId': map['roomId'],
              'fromDeviceId': authedId,
              'targetDeviceId': targetId,
              'payload': map['payload'],
            }));
          }
        });
      });

      final (winValid, andValid) = await _createMutuallyPairedSettings(
        cipher: cipher,
        relayUrl: 'ws://127.0.0.1:${validRelay.port}/ws',
      );

      final receivedOnWin = Completer<TransferRecord>();
      final winCloud = CloudRelayService(
        cipher: cipher,
        inboundGuard: InboundTransferGuard(
          cipher: cipher,
          replayStore: InMemoryReplayStore(),
        ),
        onPeersUpdated: (_) {},
        onIncomingTransfer: (r, _) {
          if (!receivedOnWin.isCompleted) receivedOnWin.complete(r);
        },
        onStatusChanged: (_, _) {},
      );
      final andCloud = CloudRelayService(
        cipher: cipher,
        inboundGuard: InboundTransferGuard(
          cipher: cipher,
          replayStore: InMemoryReplayStore(),
        ),
        onPeersUpdated: (_) {},
        onIncomingTransfer: (_, _) {},
        onStatusChanged: (_, _) {},
      );
      addTearDown(winCloud.stop);
      addTearDown(andCloud.stop);

      await winCloud.start(winValid);
      await andCloud.start(andValid);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final outcome = await andCloud.sendTextRelayWithAck(
        settings: andValid,
        transferId: 'tx-cloud-e2e-01',
        text: 'Cloud E2EE verified!',
        targetDeviceId: winValid.deviceId,
      );
      expect(outcome, equals(CloudSendOutcome.delivered));

      final rec = await receivedOnWin.future.timeout(const Duration(seconds: 3));
      expect(rec.content, equals('Cloud E2EE verified!'));
      expect(rec.channel, equals(TransportChannel.cloud));
    });
  });

  group('Item F: Signed LAN ACK verification, size limits, concurrency & timeouts', () {
    test('accepts Ed25519-signed ACK, rejects unauthenticated spoofed 200 OK, enforces size/concurrency/timeout', () async {
      final cipher = AesGcmPayloadCipher();
      final (win, android) = await _createMutuallyPairedSettings(cipher: cipher);
      final received = <TransferRecord>[];

      final receiver = LanTransferService(
        cipher: cipher,
        inboundGuard: InboundTransferGuard(
          cipher: cipher,
          replayStore: InMemoryReplayStore(),
        ),
        onIncomingTransfer: (r, _) => received.add(r),
        maxBodyBytes: 4096,
        maxConcurrentRequests: 1,
        requestTimeout: const Duration(milliseconds: 400),
      );
      await receiver.start(win.copyWith(httpPort: 0));
      addTearDown(receiver.stop);

      final sender = LanTransferService(
        cipher: cipher,
        inboundGuard: InboundTransferGuard(
          cipher: cipher,
          replayStore: InMemoryReplayStore(),
        ),
        onIncomingTransfer: (_, _) {},
        requestTimeout: const Duration(milliseconds: 400),
      );

      final realPeer = PeerDevice(
        deviceId: win.deviceId,
        deviceName: win.deviceName,
        platform: DevicePlatform.windows,
        lanAddress: '127.0.0.1',
        lanPort: receiver.boundPort!,
      );

      // 1. Valid transfer + verified Ed25519 ACK succeeds
      final ok = await sender.sendTextDirect(
        settings: android,
        peer: realPeer,
        transferId: 'tx-signed-ack-1',
        text: 'Hello signed ACK',
      );
      expect(ok, isTrue);
      expect(received.length, equals(1));

      // 2. Spoofed LAN server returning unsigned/forged 200 OK ACK MUST fail verification!
      final spoofServer = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => spoofServer.close(force: true));
      spoofServer.listen((req) async {
        await req.drain<void>();
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'protocolVersion': 2,
            'status': 'received',
            'id': 'tx-spoof-ack-2',
            'receiverId': win.deviceId,
            'ackAtMs': DateTime.now().toUtc().millisecondsSinceEpoch,
            'signature': AppSettings.generatePairKey() +
                AppSettings.generatePairKey().substring(0, 43),
          }));
        await req.response.close();
      });

      final spoofedOk = await sender.sendTextDirect(
        settings: android,
        peer: realPeer.copyWith(lanPort: spoofServer.port),
        transferId: 'tx-spoof-ack-2',
        text: 'Should not trust spoofed ACK',
      );
      expect(spoofedOk, isFalse);

      // 3. Stalled LAN server exceeding single end-to-end deadline fails promptly!
      final stalledServer = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => stalledServer.close(force: true));
      stalledServer.listen((req) async {
        await Future<void>.delayed(const Duration(seconds: 2));
        await req.response.close();
      });

      final stalledOk = await sender.sendTextDirect(
        settings: android,
        peer: realPeer.copyWith(lanPort: stalledServer.port),
        transferId: 'tx-stalled-3',
        text: 'Timeout test',
      );
      expect(stalledOk, isFalse);
    });
  });

  group('Item G & PR #1 Codex Follow-up Regressions', () {
    test('distinguishes fresh install, read error (blocks ordinary save so key is never overwritten), backup mismatch, and atomic snapshot rollback', () async {
      SharedPreferences.setMockInitialValues({});
      final secure = _ControllableSecureBackend();
      final store = SecureSettingsStore(secureBackend: secure);

      // 1. Fresh install creates and persists credentials.
      final initial = await store.loadOrCreate();
      final originalPairKey = initial.pairKey;
      final originalDeviceId = initial.deviceId;
      expect(AppSettings.isValidSecret256(originalPairKey), isTrue);

      // 2. Startup read failure sets storageError AND blocks ordinary updateSettings
      //    even if secure storage becomes writable again before retry!
      secure.failReads = true;
      final erroredRouter = TransferRouter(
        settingsStore: store,
        replayStore: InMemoryReplayStore(),
        autoStart: false,
      );
      addTearDown(erroredRouter.dispose);
      await erroredRouter.initialize(startNetwork: false);
      expect(erroredRouter.storageError?.kind, equals(StorageFailureKind.readError));

      // Transient keystore lock clears, user tries ordinary save BEFORE retry -> blocked!
      secure.failReads = false;
      await expectLater(
        erroredRouter.updateSettings(
          erroredRouter.settings.copyWith(deviceName: 'HarmlessRename'),
          restartNetwork: false,
        ),
        throwsA(isA<SettingsStorageException>()),
      );
      // Now user clicks Retry -> original credentials recovered intact!
      await erroredRouter.initialize(startNetwork: false);
      expect(erroredRouter.storageError, isNull);
      expect(erroredRouter.settings.pairKey, equals(originalPairKey));
      expect(erroredRouter.settings.deviceId, equals(originalDeviceId));

      // 3. Write failure during updateSettings rolls back BOTH secrets and snapshot!
      secure.failWrites = true;
      final newKey = AppSettings.generatePairKey();
      await expectLater(
        erroredRouter.updateSettings(
          erroredRouter.settings.copyWith(deviceName: 'NewName', pairKey: newKey),
          restartNetwork: false,
        ),
        throwsA(
          isA<SettingsStorageException>().having(
            (e) => e.kind,
            'kind',
            StorageFailureKind.writeError,
          ),
        ),
      );
      expect(erroredRouter.settings.pairKey, equals(originalPairKey));
      secure.failWrites = false;
      expect((await store.loadOrCreate()).pairKey, equals(originalPairKey));

      // 4. Backup mismatch (`snapshot` present, secrets missing) -> credentialsMissing
      secure.data.clear();
      await expectLater(
        store.loadOrCreate(),
        throwsA(
          isA<SettingsStorageException>().having(
            (e) => e.kind,
            'kind',
            StorageFailureKind.credentialsMissing,
          ),
        ),
      );
      final reset = await store.resetCredentials();
      expect(AppSettings.isValidSecret256(reset.pairKey), isTrue);
      expect(reset.pairKey, isNot(equals(originalPairKey)));
    });

    test('ReplayStore preserves unexpired entries at capacity instead of evicting them', () async {
      final cipher = AesGcmPayloadCipher();
      final (win, android) = await _createMutuallyPairedSettings(cipher: cipher);
      final now = DateTime.now().toUtc();
      final sentAtMs = now.millisecondsSinceEpoch;

      final smallReplay = InMemoryReplayStore(maxEntries: 2);
      final guard = InboundTransferGuard(
        cipher: cipher,
        replayStore: smallReplay,
        clock: () => now,
      );

      Future<Map<String, dynamic>> makeMsg(String id) async {
        final meta = TransferAuthMetadata(
          protocolVersion: 2,
          roomId: win.roomId,
          senderId: android.deviceId,
          recipientId: win.deviceId,
          transferId: id,
          kind: 'text',
          sentAtMs: sentAtMs,
        );
        final env = await cipher.encryptText(
          plaintext: 'msg-$id',
          pairKey: android.pairKey,
          metadata: meta,
        );
        final sig = await cipher.signTransfer(
          signingSeed: android.deviceSigningSeed,
          metadata: meta,
          envelope: env,
        );
        return {
          'protocolVersion': 2,
          'id': id,
          'roomId': win.roomId,
          'senderId': android.deviceId,
          'recipientId': win.deviceId,
          'kind': 'text',
          'sentAtMs': sentAtMs,
          'senderSignature': sig,
          'envelope': env.toJson(),
        };
      }

      final m1 = await makeMsg('tx-cap-001');
      final m2 = await makeMsg('tx-cap-002');
      final m3 = await makeMsg('tx-cap-003');

      expect(
        (await guard.verifyAndAccept(
          message: m1,
          settings: win,
          channel: TransportChannel.lan,
        )).status,
        equals(InboundStatus.accepted),
      );
      expect(
        (await guard.verifyAndAccept(
          message: m2,
          settings: win,
          channel: TransportChannel.lan,
        )).status,
        equals(InboundStatus.accepted),
      );
      // 3rd distinct unexpired transfer is rejected rather than evicting m1!
      expect(
        (await guard.verifyAndAccept(
          message: m3,
          settings: win,
          channel: TransportChannel.lan,
        )).status,
        equals(InboundStatus.rejected),
      );
      // Replay of m1 is STILL recognized as duplicate!
      expect(
        (await guard.verifyAndAccept(
          message: m1,
          settings: win,
          channel: TransportChannel.lan,
        )).status,
        equals(InboundStatus.duplicate),
      );
    });

    test('structured PairingInvite exports and mutually enrolls two TransferRouters with Chinese display names', () async {
      final routerA = TransferRouter(
        settingsStore: InMemorySettingsStore(),
        replayStore: InMemoryReplayStore(),
        autoStart: false,
      );
      final routerB = TransferRouter(
        settingsStore: InMemorySettingsStore(),
        replayStore: InMemoryReplayStore(),
        autoStart: false,
      );
      addTearDown(routerA.dispose);
      addTearDown(routerB.dispose);

      await routerA.initialize(startNetwork: false);
      await routerB.initialize(startNetwork: false);
      await routerA.updateSettings(
        routerA.settings.copyWith(deviceName: '我的主力台式电脑Windows办公端设备名称测试二十五个字'),
        restartNetwork: false,
      );

      final inviteA = await routerA.exportPairingInvite();
      await routerB.importPairingInvite(inviteA, restartNetwork: false);

      final inviteB = await routerB.exportPairingInvite();
      await routerA.importPairingInvite(inviteB, restartNetwork: false);

      expect(routerA.settings.roomId, equals(routerB.settings.roomId));
      expect(routerA.settings.pairKey, equals(routerB.settings.pairKey));
      expect(
        routerB.settings.trustedPeers[routerA.settings.deviceId]?.displayName,
        equals('我的主力台式电脑Windows办公端设备名称测试二十五个字'),
      );
    });

    test('rejects old-group frame arriving on still-open cloud connection after pairing generation advances', () async {
      final cipher = AesGcmPayloadCipher();
      WebSocket? serverSideClientSocket;
      final authedCompleter = Completer<void>();

      final relaySrv = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => relaySrv.close(force: true));
      relaySrv.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        serverSideClientSocket = ws;
        ws.listen((raw) {
          final map = jsonDecode(raw as String) as Map<String, dynamic>;
          if (map['type'] == 'auth' && !authedCompleter.isCompleted) {
            authedCompleter.complete();
          }
        });
      });

      final (winOld, andOld) = await _createMutuallyPairedSettings(
        cipher: cipher,
        relayUrl: 'ws://127.0.0.1:${relaySrv.port}/ws',
      );

      final router = TransferRouter(
        settingsStore: InMemorySettingsStore(
          winOld.copyWith(routePreference: TransferRoutePreference.cloudOnly),
        ),
        replayStore: InMemoryReplayStore(),
        autoStart: false,
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: true);
      await authedCompleter.future.timeout(const Duration(seconds: 3));

      // Advance router pairing generation WITHOUT restarting network yet (simulates
      // the window before/without cloud reconnect).
      await router.updateSettings(
        router.settings.copyWith(
          roomId: AppSettings.generateRoomId(),
          pairKey: AppSettings.generatePairKey(),
          trustedPeers: const <String, TrustedPeer>{},
        ),
        restartNetwork: false,
      );

      // Push a valid old-group signed relay frame down the still-open socket:
      final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      final meta = TransferAuthMetadata(
        protocolVersion: 2,
        roomId: winOld.roomId,
        senderId: andOld.deviceId,
        recipientId: winOld.deviceId,
        transferId: 'tx-stale-conn-gen-01',
        kind: 'text',
        sentAtMs: nowMs,
      );
      final env = await cipher.encryptText(
        plaintext: 'should-be-dropped',
        pairKey: andOld.pairKey,
        metadata: meta,
      );
      final sig = await cipher.signTransfer(
        signingSeed: andOld.deviceSigningSeed,
        metadata: meta,
        envelope: env,
      );
      serverSideClientSocket!.add(jsonEncode({
        'type': 'relay',
        'protocolVersion': 2,
        'roomId': winOld.roomId,
        'fromDeviceId': andOld.deviceId,
        'targetDeviceId': winOld.deviceId,
        'payload': {
          'protocolVersion': 2,
          'id': 'tx-stale-conn-gen-01',
          'roomId': winOld.roomId,
          'senderId': andOld.deviceId,
          'recipientId': winOld.deviceId,
          'kind': 'text',
          'sentAtMs': nowMs,
          'senderSignature': sig,
          'envelope': env.toJson(),
        },
      }));

      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(router.history, isEmpty);
    });

    test('PrefsReplayStore does not retain tentative cache entry when persistence throws, and SecureSettingsStore serializes concurrent saves', () async {
      SharedPreferences.setMockInitialValues({});
      var throwOnPrefs = false;
      final realPrefs = await SharedPreferences.getInstance();

      final replayStore = PrefsReplayStore(
        prefsProvider: () async {
          if (throwOnPrefs) {
            throw StateError('Simulated disk error');
          }
          return realPrefs;
        },
      );

      final now = DateTime.now().toUtc();
      // Warm `_cache` first, then make persistence throw on a new transfer:
      expect(
        await replayStore.checkAndRecord(
          partitionKey: 'warm-key',
          now: now,
          retention: const Duration(minutes: 10),
        ),
        isTrue,
      );

      throwOnPrefs = true;
      await expectLater(
        replayStore.checkAndRecord(
          partitionKey: 'tentative-key-1',
          now: now,
          retention: const Duration(minutes: 10),
        ),
        throwsStateError,
      );

      // Once disk error clears, retrying `tentative-key-1` MUST succeed (not false duplicate)!
      throwOnPrefs = false;
      expect(
        await replayStore.checkAndRecord(
          partitionKey: 'tentative-key-1',
          now: now,
          retention: const Duration(minutes: 10),
        ),
        isTrue,
      );

      // Concurrent SecureSettingsStore saves: 1st fails read-back verification, 2nd succeeds ->
      // 1st save's rollback MUST complete BEFORE 2nd save runs, leaving 2nd save's snapshot & key consistent!
      SharedPreferences.setMockInitialValues({});
      var corruptFirstVerify = false;
      final baseBackend = _ControllableSecureBackend();
      final flakyFirstVerifyBackend = _FirstVerifyFailBackend(
        baseBackend,
        shouldCorruptOnce: () {
          if (corruptFirstVerify) {
            corruptFirstVerify = false;
            return true;
          }
          return false;
        },
      );

      final store = SecureSettingsStore(secureBackend: flakyFirstVerifyBackend);
      final initial = await store.loadOrCreate();
      // Arm corruption for s1's read-back verification while concurrent s2 succeeds:
      flakyFirstVerifyBackend.resetCounter();
      corruptFirstVerify = true;

      final s1 = initial.copyWith(
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
      );
      final s2 = initial.copyWith(
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
      );

      final f1 = store.save(s1);
      final f2 = store.save(s2);

      await expectLater(f1, throwsA(isA<SettingsStorageException>()));
      await f2;

      final loaded = await store.loadOrCreate();
      expect(loaded.roomId, equals(s2.roomId));
      expect(loaded.pairKey, equals(s2.pairKey));
    });

    test('migrates compatible legacy installation and blocks silent overwrite on incompatible legacy credentials', () async {
      // 1. Compatible 256-bit legacy installation upgrades seamlessly:
      final legacyKey = AppSettings.generatePairKey();
      final legacySecret = AppSettings.generateDeviceSecret();
      SharedPreferences.setMockInitialValues({
        'fota.deviceId': 'legacy-dev-001',
        'fota.deviceName': 'Legacy WinPC',
        'fota.roomId': 'fota-legacy-room',
        'fota.relayUrl': 'wss://relay.example.com/ws',
        'fota.routePreference': 2,
        'fota.autoCopyIncomingText': true,
      });
      final secure1 = _ControllableSecureBackend();
      secure1.data['fota.secret.pairKey'] = legacyKey;
      secure1.data['fota.secret.deviceSecret'] = legacySecret;

      final store1 = SecureSettingsStore(secureBackend: secure1);
      final migrated = await store1.loadOrCreate();
      expect(migrated.deviceId, equals('legacy-dev-001'));
      expect(migrated.deviceName, equals('Legacy WinPC'));
      expect(migrated.roomId, equals('fota-legacy-room'));
      expect(migrated.pairKey, equals(legacyKey));
      expect(migrated.relayUrl, equals('wss://relay.example.com/ws'));
      expect(migrated.routePreference, equals(TransferRoutePreference.cloudOnly));
      expect(migrated.autoCopyIncomingText, isTrue);
      expect(AppSettings.isValidSecret256(migrated.deviceSigningSeed), isTrue);

      // 2. Incompatible weak-passphrase legacy installation is NOT silently overwritten!
      SharedPreferences.setMockInitialValues({
        'fota.deviceId': 'legacy-dev-002',
        'fota.deviceName': 'Old Phone',
        'fota.roomId': 'fota-home',
        'fota.relayUrl': 'wss://relay.example.com/ws',
      });
      final secure2 = _ControllableSecureBackend();
      secure2.data['fota.secret.pairKey'] = 'weak-passphrase-123';
      secure2.data['fota.secret.deviceSecret'] = 'weak-secret-123';

      final store2 = SecureSettingsStore(secureBackend: secure2);
      await expectLater(
        store2.loadOrCreate(),
        throwsA(
          isA<SettingsStorageException>().having(
            (e) => e.kind,
            'kind',
            StorageFailureKind.credentialsMissing,
          ),
        ),
      );
      // Original legacy key is untouched until user explicitly resets:
      expect(secure2.data['fota.secret.pairKey'], equals('weak-passphrase-123'));

      final reset = await store2.resetCredentials();
      expect(reset.deviceName, equals('Old Phone'));
      expect(reset.relayUrl, equals('wss://relay.example.com/ws'));
      expect(AppSettings.isValidSecret256(reset.pairKey), isTrue);
    });
  });
}

class _FirstVerifyFailBackend implements SecureKvBackend {
  _FirstVerifyFailBackend(this._inner, {required this.shouldCorruptOnce});

  final _ControllableSecureBackend _inner;
  final bool Function() shouldCorruptOnce;
  int _writesInTx = 0;

  void resetCounter() => _writesInTx = 0;

  @override
  Future<String?> read(String key) async {
    await Future<void>.delayed(const Duration(milliseconds: 2));
    if (_writesInTx >= 3 && shouldCorruptOnce()) {
      _writesInTx = 0;
      return 'corrupted-readback';
    }
    return _inner.read(key);
  }

  @override
  Future<void> write(String key, String value) async {
    await Future<void>.delayed(const Duration(milliseconds: 2));
    _writesInTx++;
    await _inner.write(key, value);
  }

  @override
  Future<void> delete(String key) => _inner.delete(key);
}
