import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fota_app/core/config/app_config.dart';
import 'package:fota_app/core/crypto/payload_cipher.dart';
import 'package:fota_app/core/models/models.dart';
import 'package:fota_app/core/platform/platform_bridge.dart';
import 'package:fota_app/services/account/account_service.dart';
import 'package:fota_app/services/cloud_relay/cloud_relay_service.dart';
import 'package:fota_app/services/file_transfer/file_transfer_manager.dart';
import 'package:fota_app/services/router/inbound_guard.dart';
import 'package:fota_app/core/storage/replay_store.dart';
import 'package:fota_app/core/storage/settings_store.dart';
import 'package:fota_app/services/router/transfer_router.dart';

class _InMemorySettingsStore implements SettingsStore {
  _InMemorySettingsStore(this._value);
  AppSettings _value;

  @override
  Future<AppSettings> loadOrCreate() async => _value;

  @override
  Future<void> save(AppSettings settings) async {
    _value = settings;
  }

  @override
  Future<AppSettings> resetCredentials() async => _value;
}

class _FakeAccountService extends AccountService {
  _FakeAccountService();

  List<AccountDevice> devices = const <AccountDevice>[];
  List<EncryptedAccountInvite> invites = const <EncryptedAccountInvite>[];
  bool failSendInvite = false;
  int sendInviteCalls = 0;

  @override
  Future<List<AccountDevice>> listDevices({
    required String relayUrl,
    required String token,
  }) async =>
      devices;

  @override
  Future<List<EncryptedAccountInvite>> pullInvites({
    required String relayUrl,
    required String token,
  }) async =>
      invites;

  @override
  Future<void> sendInvite({
    required String relayUrl,
    required String token,
    required String toDeviceId,
    required String ciphertext,
    required String nonce,
    required int createdAtMs,
  }) async {
    sendInviteCalls++;
    if (failSendInvite) {
      throw const AccountServiceException('simulated network failure');
    }
  }

  final List<String> acknowledgedFromDeviceIds = <String>[];

  @override
  Future<void> acknowledgeInvite({
    required String relayUrl,
    required String token,
    required String fromDeviceId,
  }) async {
    acknowledgedFromDeviceIds.add(fromDeviceId);
  }

  @override
  Future<void> logout({
    required String relayUrl,
    required String token,
    required String deviceId,
  }) async {}
}

void main() {
  group('v0.4 backend review fixes', () {
    test('D1: syncAccountInvites queues pending invites, rejects >35min replay, supports accept/reject', () async {
      final cipher = AesGcmPayloadCipher();
      final accountService = _FakeAccountService();
      var now = DateTime.utc(2026, 12, 10, 12, 0, 0);

      final seedA = AppSettings.generateSigningSeed();
      final pubA = await cipher.derivePublicKey(seedA);
      final agreeSeedA = AppSettings.generateDeviceSecret();
      final agreePubA = await accountService.deriveAgreementPublicKey(agreeSeedA);

      final seedB = AppSettings.generateSigningSeed();
      final agreeSeedB = AppSettings.generateDeviceSecret();
      final agreePubB = await accountService.deriveAgreementPublicKey(agreeSeedB);

      final existingPeer = TrustedPeer(
        deviceId: 'existing-peer-001',
        publicKey: pubA,
        displayName: 'Existing Peer',
      );
      final settingsB = AppSettings(
        deviceId: 'device-b-0001',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: seedB,
        deviceName: 'Phone B',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: 'wss://relay.example.com/ws',
        accountEmail: 'user@example.com',
        accountToken: 'token-b',
        accountAgreementSeed: agreeSeedB,
        trustedPeers: {existingPeer.deviceId: existingPeer},
      );

      final routerB = TransferRouter(
        initialSettings: settingsB,
        settingsStore: _InMemorySettingsStore(settingsB),
        replayStore: InMemoryReplayStore(),
        cipher: cipher,
        platformBridge: NoopPlatformBridge(),
        accountService: accountService,
        clock: () => now,
        autoStart: false,
      );
      addTearDown(routerB.dispose);

      final roomA = AppSettings.generateRoomId();
      final pairKeyA = AppSettings.generatePairKey();
      final inviteToken = PairingInvite(
        roomId: roomA,
        pairKey: pairKeyA,
        relayUrl: 'wss://relay.example.com/ws',
        deviceId: 'device-a-0001',
        publicKey: pubA,
        displayName: 'Laptop A',
      ).encode();

      accountService.devices = <AccountDevice>[
        AccountDevice(
          deviceId: 'device-a-0001',
          deviceName: 'Laptop A',
          platform: DevicePlatform.windows,
          publicKey: pubA,
          agreementKey: agreePubA,
        ),
      ];

      // 1) Stale invite (36 minutes old) must be rejected.
      final staleTs = now.subtract(const Duration(minutes: 36)).millisecondsSinceEpoch;
      final (staleCt, staleNonce) = await accountService.encryptInvite(
        agreementSeed: agreeSeedA,
        recipientAgreementKey: agreePubB,
        fromDeviceId: 'device-a-0001',
        toDeviceId: 'device-b-0001',
        inviteToken: inviteToken,
        createdAtMs: staleTs,
      );
      // Future invite (+36 minutes) must also be rejected.
      final futureTs = now.add(const Duration(minutes: 36)).millisecondsSinceEpoch;
      final (futureCt, futureNonce) = await accountService.encryptInvite(
        agreementSeed: agreeSeedA,
        recipientAgreementKey: agreePubB,
        fromDeviceId: 'device-a-0001',
        toDeviceId: 'device-b-0001',
        inviteToken: inviteToken,
        createdAtMs: futureTs,
      );

      accountService.invites = <EncryptedAccountInvite>[
        EncryptedAccountInvite(
          fromDeviceId: 'device-a-0001',
          ciphertext: staleCt,
          nonce: staleNonce,
          createdAtMs: staleTs,
        ),
        EncryptedAccountInvite(
          fromDeviceId: 'device-a-0001',
          ciphertext: futureCt,
          nonce: futureNonce,
          createdAtMs: futureTs,
        ),
      ];

      expect(await routerB.syncAccountInvites(), 0);
      expect(routerB.pendingAccountInvites, isEmpty);

      // 2) Fresh invite is queued (NOT silently imported).
      final freshTs = now.millisecondsSinceEpoch;
      final (freshCt, freshNonce) = await accountService.encryptInvite(
        agreementSeed: agreeSeedA,
        recipientAgreementKey: agreePubB,
        fromDeviceId: 'device-a-0001',
        toDeviceId: 'device-b-0001',
        inviteToken: inviteToken,
        createdAtMs: freshTs,
      );
      accountService.invites = <EncryptedAccountInvite>[
        EncryptedAccountInvite(
          fromDeviceId: 'device-a-0001',
          ciphertext: freshCt,
          nonce: freshNonce,
          createdAtMs: freshTs,
        ),
      ];

      expect(await routerB.syncAccountInvites(), 1);
      // Existing group & peers remain untouched until user explicitly accepts.
      expect(routerB.settings.roomId, settingsB.roomId);
      expect(routerB.settings.trustedPeers.containsKey('existing-peer-001'), isTrue);
      expect(routerB.settings.trustedPeers.containsKey('device-a-0001'), isFalse);

      expect(routerB.pendingAccountInvites.length, 1);
      final pending = routerB.pendingAccountInvites.first;
      expect(pending.fromDeviceId, 'device-a-0001');
      expect(pending.fromDeviceName, 'Laptop A');
      expect(
        RegExp(r'^\d{5} \d{5} \d{5} \d{5}$').hasMatch(pending.safetyCode),
        isTrue,
      );
      expect(pending.safetyCode, isNot(AccountService.safetyCodePlaceholder));
      expect(pending.willReplaceCurrentGroup, isTrue);

      // 3) Reject clears queue without modifying settings.
      routerB.rejectAccountInvite('device-a-0001');
      expect(routerB.pendingAccountInvites, isEmpty);
      expect(routerB.settings.roomId, settingsB.roomId);

      // 4) Re-sync and accept imports group & clears queue.
      expect(await routerB.syncAccountInvites(), 1);
      final accepted = await routerB.acceptAccountInvite('device-a-0001');
      expect(accepted.deviceId, 'device-a-0001');
      expect(routerB.pendingAccountInvites, isEmpty);
      expect(routerB.settings.roomId, roomA);
      expect(routerB.settings.pairKey, pairKeyA);
      expect(routerB.settings.trustedPeers.containsKey('device-a-0001'), isTrue);
      expect(routerB.settings.trustedPeers.containsKey('existing-peer-001'), isFalse);
    });

    test('D5: pairWithAccountDevice rolls back trustedPeers when sendInvite fails', () async {
      final cipher = AesGcmPayloadCipher();
      final accountService = _FakeAccountService()..failSendInvite = true;

      final seedA = AppSettings.generateSigningSeed();
      final agreeSeedA = AppSettings.generateDeviceSecret();
      final seedB = AppSettings.generateSigningSeed();
      final pubB = await cipher.derivePublicKey(seedB);
      final agreePubB = await accountService.deriveAgreementPublicKey(
        AppSettings.generateDeviceSecret(),
      );

      final settingsA = AppSettings(
        deviceId: 'device-a-0002',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: seedA,
        deviceName: 'Laptop A',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: 'wss://relay.example.com/ws',
        accountEmail: 'user@example.com',
        accountToken: 'token-a',
        accountAgreementSeed: agreeSeedA,
      );

      accountService.devices = <AccountDevice>[
        AccountDevice(
          deviceId: 'device-b-0002',
          deviceName: 'Phone B',
          platform: DevicePlatform.android,
          publicKey: pubB,
          agreementKey: agreePubB,
        ),
      ];

      final routerA = TransferRouter(
        initialSettings: settingsA,
        settingsStore: _InMemorySettingsStore(settingsA),
        replayStore: InMemoryReplayStore(),
        cipher: cipher,
        platformBridge: NoopPlatformBridge(),
        accountService: accountService,
        autoStart: false,
      );
      addTearDown(routerA.dispose);

      await expectLater(
        routerA.pairWithAccountDevice('device-b-0002'),
        throwsA(isA<AccountServiceException>()),
      );
      expect(routerA.settings.trustedPeers.containsKey('device-b-0002'), isFalse);
    });

    test('D2: CloudRelayService accepts kind=inbox_text over realtime relay frame and sends signed ACK', () async {
      final cipher = AesGcmPayloadCipher();
      final roomId = AppSettings.generateRoomId();
      final pairKey = AppSettings.generatePairKey();
      final seedA = AppSettings.generateSigningSeed();
      final pubA = await cipher.derivePublicKey(seedA);
      final seedB = AppSettings.generateSigningSeed();

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async => server.close(force: true));

      final ackReceived = Completer<Map<String, dynamic>>();
      final dupAckReceived = Completer<Map<String, dynamic>>();
      WebSocket? serverWs;
      final registered = Completer<void>();

      server.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        serverWs = ws;
        ws.listen((raw) async {
          final frame = jsonDecode(raw as String) as Map<String, dynamic>;
          final type = frame['type'] as String?;
          if (type == 'auth') {
            ws.add(jsonEncode({'type': 'peers', 'peers': <dynamic>[]}));
            if (!registered.isCompleted) registered.complete();
          } else if (type == 'relay') {
            final rawPayload = frame['payload'] as Map<String, dynamic>;
            final payload = rawPayload['frameKind'] == 'sealed_v1'
                ? await cipher.unsealCloudPayload(
                    envelope: EncryptedEnvelope.fromJson(
                      rawPayload['envelope'] as Map<String, dynamic>,
                    ),
                    pairKey: pairKey,
                    roomId: roomId,
                    senderId: 'device-b-relay',
                    recipientId: frame['targetDeviceId'] as String,
                  )
                : rawPayload;
            if (payload['frameKind'] == 'ack') {
              if (!ackReceived.isCompleted) {
                ackReceived.complete(payload);
              } else if (!dupAckReceived.isCompleted) {
                dupAckReceived.complete(payload);
              }
            }
          }
        });
      });

      final settingsB = AppSettings(
        deviceId: 'device-b-relay',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: seedB,
        deviceName: 'Phone B',
        roomId: roomId,
        pairKey: pairKey,
        relayUrl: 'ws://127.0.0.1:${server.port}/ws',
        trustedPeers: {
          'device-a-relay': TrustedPeer(
            deviceId: 'device-a-relay',
            publicKey: pubA,
            displayName: 'Laptop A',
          ),
        },
      );

      final received = <TransferRecord>[];
      final relayB = CloudRelayService(
        cipher: cipher,
        inboundGuard: InboundTransferGuard(
          cipher: cipher,
          replayStore: InMemoryReplayStore(),
        ),
        onPeersUpdated: (_) {},
        onIncomingTransfer: (record, _) async {
          received.add(record);
        },
        onStatusChanged: (_, _) {},
        isGenerationValid: (_) => true,
      );
      addTearDown(relayB.stop);

      await relayB.start(settingsB, settingsGeneration: 1);
      await registered.future.timeout(const Duration(seconds: 5));

      final sentAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      final metadata = TransferAuthMetadata(
        protocolVersion: ProtocolConstants.protocolVersion,
        roomId: roomId,
        senderId: 'device-a-relay',
        recipientId: 'device-b-relay',
        transferId: 'inbox-realtime-001',
        kind: 'inbox_text',
        sentAtMs: sentAtMs,
      );
      final envelope = await cipher.encryptText(
        plaintext: 'hello via realtime inbox_text',
        pairKey: pairKey,
        metadata: metadata,
      );
      final sig = await cipher.signTransfer(
        signingSeed: seedA,
        metadata: metadata,
        envelope: envelope,
      );

      final relayFrame = jsonEncode({
        'type': 'relay',
        'fromDeviceId': 'device-a-relay',
        'payload': {
          'frameKind': 'transfer',
          'protocolVersion': ProtocolConstants.protocolVersion,
          'roomId': roomId,
          'id': 'inbox-realtime-001',
          'senderId': 'device-a-relay',
          'recipientId': 'device-b-relay',
          'kind': 'inbox_text',
          'sentAtMs': sentAtMs,
          'encrypted': true,
          'envelope': envelope.toJson(),
          'senderSignature': sig,
        },
      });

      serverWs!.add(relayFrame);
      final ack1 = await ackReceived.future.timeout(const Duration(seconds: 5));
      expect(ack1['status'], 'received');
      expect(ack1['id'], 'inbox-realtime-001');
      expect(received.length, 1);
      expect(received.first.content, 'hello via realtime inbox_text');

      // Re-sending same inbox_text over relay must be deduped and return duplicate ACK.
      serverWs!.add(relayFrame);
      final ack2 = await dupAckReceived.future.timeout(const Duration(seconds: 5));
      expect(ack2['status'], 'duplicate');
      expect(received.length, 1);
    });

    test('D3: ghost inbound file session is evicted after TTL on pause and enters low-power idle', () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_d3_test_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final cipher = AesGcmPayloadCipher();
      final roomId = AppSettings.generateRoomId();
      final pairKey = AppSettings.generatePairKey();
      final seedA = AppSettings.generateSigningSeed();
      final pubA = await cipher.derivePublicKey(seedA);

      final settingsB = AppSettings(
        deviceId: 'device-b-d3',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'Phone B',
        roomId: roomId,
        pairKey: pairKey,
        relayUrl: '',
        routePreference: TransferRoutePreference.lanOnly,
        trustedPeers: {
          'device-a-d3': TrustedPeer(
            deviceId: 'device-a-d3',
            publicKey: pubA,
            displayName: 'Laptop A',
          ),
        },
      );

      final router = TransferRouter(
        initialSettings: settingsB,
        settingsStore: _InMemorySettingsStore(settingsB),
        replayStore: InMemoryReplayStore(),
        cipher: cipher,
        platformBridge: NoopPlatformBridge(defaultReceiveDirectory: tempDir.path),
        suspendCloudInBackground: true,
        inboundFileSessionTtl: const Duration(milliseconds: 400),
        autoStart: false,
      );
      addTearDown(router.dispose);

      final chunk0Bytes = Uint8List(ProtocolConstants.fileChunkSizeBytes);
      final chunk1Bytes = Uint8List.fromList(utf8.encode('chunk-1-data'));
      final fullBytes = Uint8List(chunk0Bytes.length + chunk1Bytes.length)
        ..setRange(0, chunk0Bytes.length, chunk0Bytes)
        ..setRange(chunk0Bytes.length, chunk0Bytes.length + chunk1Bytes.length, chunk1Bytes);
      final fullSha = await cipher.computeStreamSha256(
        Stream<List<int>>.value(fullBytes),
      );
      final sentAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      final meta = FileChunkAuthMetadata(
        protocolVersion: ProtocolConstants.protocolVersion,
        roomId: roomId,
        senderId: 'device-a-d3',
        recipientId: 'device-b-d3',
        transferId: 'ghost-file-001',
        fileName: 'ghost.bin',
        mimeType: 'application/octet-stream',
        totalBytes: fullBytes.length,
        totalChunks: 2,
        fileSha256: fullSha,
        chunkIndex: 0,
        chunkPlainBytes: chunk0Bytes.length,
        sentAtMs: sentAtMs,
      );
      final env = await cipher.encryptFileChunk(
        clearBytes: chunk0Bytes,
        pairKey: pairKey,
        metadata: meta,
      );
      final sig = await cipher.signFileChunk(
        signingSeed: seedA,
        metadata: meta,
        envelope: env,
      );

      final decision = await router.debugInboundFileCoordinator.verifyAndAcceptChunk(
        message: {
          'frameKind': 'file_chunk',
          'protocolVersion': ProtocolConstants.protocolVersion,
          'roomId': roomId,
          'id': 'ghost-file-001',
          'senderId': 'device-a-d3',
          'recipientId': 'device-b-d3',
          'kind': 'file',
          'fileName': 'ghost.bin',
          'mimeType': 'application/octet-stream',
          'totalBytes': fullBytes.length,
          'totalChunks': 2,
          'fileSha256': fullSha,
          'chunkIndex': 0,
          'chunkPlainBytes': chunk0Bytes.length,
          'sentAtMs': sentAtMs,
          'encrypted': true,
          'envelope': env.toJson(),
          'senderSignature': sig,
        },
        settings: settingsB,
        channel: TransportChannel.lan,
        authenticatedOuterSenderId: 'device-a-d3',
      );
      expect(decision.status, InboundFileChunkStatus.chunkAccepted);
      expect(router.debugInboundFileCoordinator.activeSessionCount, 1);

      await router.handleAppPaused();
      // One-shot timer is pending while session is still within TTL.
      expect(router.isLowPowerIdle, isFalse);

      // After TTL elapses, one-shot timer evicts ghost session and enters low power.
      await Future<void>.delayed(const Duration(milliseconds: 550));
      expect(router.debugInboundFileCoordinator.activeSessionCount, 0);
      expect(router.isLowPowerIdle, isTrue);
    });

    test('D4: purgeIdleStaging reconciles crash .commit.json before deleting', () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_d4_test_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final cipher = AesGcmPayloadCipher();
      final replayStore = InMemoryReplayStore();
      final now = DateTime.utc(2026, 12, 10, 12, 0, 0);
      final coordinator = InboundFileCoordinator(
        cipher: cipher,
        replayStore: replayStore,
        receiveDirectoryProvider: () async => tempDir.path,
        clock: () => now,
      );

      final published = File('${tempDir.path}${Platform.pathSeparator}recovered.txt');
      final content = utf8.encode('published before crash');
      await published.writeAsBytes(content, flush: true);
      final sha = await cipher.computeStreamSha256(
        Stream<List<int>>.value(content),
      );

      final stagingDir = Directory('${tempDir.path}${Platform.pathSeparator}.staging');
      await stagingDir.create(recursive: true);
      final partitionKey = 'room1|epoch1|sender1|tx-crash-001';
      final journal = File('${stagingDir.path}${Platform.pathSeparator}abc.commit.json');
      await journal.writeAsString(
        jsonEncode({
          'partitionKey': partitionKey,
          'targetPath': published.path,
          'totalBytes': content.length,
          'fileSha256': sha,
          'expiresAtMs': now.add(const Duration(hours: 1)).millisecondsSinceEpoch,
        }),
        flush: true,
      );

      final freed = await coordinator.purgeIdleStaging();
      expect(freed, greaterThan(0));
      expect(await journal.exists(), isFalse);
      expect(
        await replayStore.contains(partitionKey: partitionKey, now: now),
        isTrue,
      );
    });

    test('N1 & N8 (Dart): deduplicates notification taps within 2s and skips self clipboard echo', () async {
      var now = DateTime.utc(2026, 12, 10, 12, 0, 0);
      var clipboardReadCalls = 0;
      final bridge = NoopPlatformBridge();
      final settings = AppSettings(
        deviceId: 'device-n1-n8',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'Phone',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: '',
        clipboardSync: true,
        trustedPeers: {
          'peer-1': const TrustedPeer(
            deviceId: 'peer-1',
            publicKey: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
            displayName: 'Peer',
          ),
        },
      );

      final router = TransferRouter(
        initialSettings: settings,
        settingsStore: _InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
        clock: () => now,
        clipboardReader: () async {
          clipboardReadCalls++;
          return 'should not be read on self';
        },
        autoStart: false,
      );
      addTearDown(router.dispose);

      // N1: 2s notification tap deduplication.
      final taps = <String>[];
      final sub = router.notificationTaps.listen(taps.add);
      addTearDown(sub.cancel);

      bridge.pendingNotificationTap = 'rec-100';
      await bridge.pollNotificationTap();
      bridge.pendingNotificationTap = 'rec-100';
      await bridge.pollNotificationTap();
      await Future<void>.delayed(Duration.zero);
      expect(taps, ['rec-100']);

      now = now.add(const Duration(seconds: 3));
      bridge.pendingNotificationTap = 'rec-100';
      await bridge.pollNotificationTap();
      await Future<void>.delayed(Duration.zero);
      expect(taps, ['rec-100', 'rec-100']);

      // N8: self clipboard payload skips clipboardReader.
      bridge.nextClipboardPayload = const ClipboardPayload(isSelf: true);
      router.requestClipboardSync();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(clipboardReadCalls, 0);
    });

    test('C1: safety code (>=64-bit 4x5 digits) and invite AAD authenticate deviceId, Ed25519 pubKey, and X25519 agreementKey against relay MITM', () async {
      final cipher = AesGcmPayloadCipher();
      final accountService = _FakeAccountService();

      final pubA = await cipher.derivePublicKey(AppSettings.generateSigningSeed());
      final pubB = await cipher.derivePublicKey(AppSettings.generateSigningSeed());
      final pubMitm = await cipher.derivePublicKey(AppSettings.generateSigningSeed());
      final agreeSeedA = AppSettings.generateAgreementSeed();
      final agreePubA = await accountService.deriveAgreementPublicKey(agreeSeedA);
      final agreeSeedB = AppSettings.generateAgreementSeed();
      final agreePubB = await accountService.deriveAgreementPublicKey(agreeSeedB);
      final mitmSeed = AppSettings.generateAgreementSeed();
      final mitmAgreePub = await accountService.deriveAgreementPublicKey(mitmSeed);

      final codeAB = AccountService.computeSafetyCode(
        deviceIdA: 'dev-a',
        pubKeyA: pubA,
        agreementKeyA: agreePubA,
        deviceIdB: 'dev-b',
        pubKeyB: pubB,
        agreementKeyB: agreePubB,
      );
      final codeBA = AccountService.computeSafetyCode(
        deviceIdA: 'dev-b',
        pubKeyA: pubB,
        agreementKeyA: agreePubB,
        deviceIdB: 'dev-a',
        pubKeyB: pubA,
        agreementKeyB: agreePubA,
      );
      expect(codeAB, equals(codeBA));
      expect(RegExp(r'^\d{5} \d{5} \d{5} \d{5}$').hasMatch(codeAB), isTrue);

      // Substituting X25519 agreementKey while keeping Ed25519 publicKey identical must change safety code.
      final codeWithMitmAgree = AccountService.computeSafetyCode(
        deviceIdA: 'dev-a',
        pubKeyA: pubA,
        agreementKeyA: agreePubA,
        deviceIdB: 'dev-b',
        pubKeyB: pubB,
        agreementKeyB: mitmAgreePub,
      );
      expect(codeWithMitmAgree, isNot(equals(codeAB)));

      // Substituting Ed25519 publicKey must also change safety code.
      final codeWithMitmPub = AccountService.computeSafetyCode(
        deviceIdA: 'dev-a',
        pubKeyA: pubA,
        agreementKeyA: agreePubA,
        deviceIdB: 'dev-b',
        pubKeyB: pubMitm,
        agreementKeyB: agreePubB,
      );
      expect(codeWithMitmPub, isNot(equals(codeAB)));

      // Substituting deviceId must also change safety code.
      final codeWithDiffId = AccountService.computeSafetyCode(
        deviceIdA: 'dev-a',
        pubKeyA: pubA,
        agreementKeyA: agreePubA,
        deviceIdB: 'dev-b-evil',
        pubKeyB: pubB,
        agreementKeyB: agreePubB,
      );
      expect(codeWithDiffId, isNot(equals(codeAB)));

      // Invite encrypted to agreePubB must fail decryption if senderAgreementKey is substituted.
      final nowMs = DateTime.utc(2026, 12, 10, 12, 0, 0).millisecondsSinceEpoch;
      final (ct, nonce) = await accountService.encryptInvite(
        agreementSeed: agreeSeedA,
        recipientAgreementKey: agreePubB,
        fromDeviceId: 'dev-a',
        toDeviceId: 'dev-b',
        inviteToken: 'fota2:test-token',
        createdAtMs: nowMs,
      );
      final ok = await accountService.decryptInvite(
        agreementSeed: agreeSeedB,
        senderAgreementKey: agreePubA,
        fromDeviceId: 'dev-a',
        toDeviceId: 'dev-b',
        ciphertext: ct,
        nonce: nonce,
        createdAtMs: nowMs,
      );
      expect(ok, 'fota2:test-token');

      await expectLater(
        accountService.decryptInvite(
          agreementSeed: agreeSeedB,
          senderAgreementKey: mitmAgreePub,
          fromDeviceId: 'dev-a',
          toDeviceId: 'dev-b',
          ciphertext: ct,
          nonce: nonce,
          createdAtMs: nowMs,
        ),
        throwsA(anything),
      );
    });

    test('C2: Android background Cloud inbound file transfer stays active through publication and final ACK before low-power idle', () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_c2_test_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final cipher = AesGcmPayloadCipher();
      final roomId = AppSettings.generateRoomId();
      final pairKey = AppSettings.generatePairKey();
      final seedA = AppSettings.generateSigningSeed();
      final pubA = await cipher.derivePublicKey(seedA);
      final seedB = AppSettings.generateSigningSeed();

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async => server.close(force: true));

      WebSocket? serverWs;
      final authed = Completer<void>();
      final chunk0Acked = Completer<Map<String, dynamic>>();
      final finalAcked = Completer<Map<String, dynamic>>();

      server.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        serverWs = ws;
        ws.listen((raw) async {
          final frame = jsonDecode(raw as String) as Map<String, dynamic>;
          final type = frame['type'] as String?;
          if (type == 'auth') {
            ws.add(jsonEncode({'type': 'peers', 'peers': <dynamic>[]}));
            if (!authed.isCompleted) authed.complete();
          } else if (type == 'relay') {
            final rawPayload = frame['payload'] as Map<String, dynamic>;
            final payload = rawPayload['frameKind'] == 'sealed_v1'
                ? await cipher.unsealCloudPayload(
                    envelope: EncryptedEnvelope.fromJson(
                      rawPayload['envelope'] as Map<String, dynamic>,
                    ),
                    pairKey: pairKey,
                    roomId: roomId,
                    senderId: 'device-b-c2',
                    recipientId: frame['targetDeviceId'] as String,
                  )
                : rawPayload;
            if (payload['frameKind'] == 'file_ack') {
              if (payload['status'] == 'chunk_received' && !chunk0Acked.isCompleted) {
                chunk0Acked.complete(payload);
              } else if (payload['status'] == 'received' && !finalAcked.isCompleted) {
                finalAcked.complete(payload);
              }
            }
          }
        });
      });

      final settingsB = AppSettings(
        deviceId: 'device-b-c2',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: seedB,
        deviceName: 'Phone B',
        roomId: roomId,
        pairKey: pairKey,
        relayUrl: 'ws://127.0.0.1:${server.port}/ws',
        routePreference: TransferRoutePreference.cloudOnly,
        trustedPeers: {
          'device-a-c2': TrustedPeer(
            deviceId: 'device-a-c2',
            publicKey: pubA,
            displayName: 'Laptop A',
          ),
        },
      );

      final routerB = TransferRouter(
        initialSettings: settingsB,
        settingsStore: _InMemorySettingsStore(settingsB),
        replayStore: InMemoryReplayStore(),
        cipher: cipher,
        platformBridge: NoopPlatformBridge(defaultReceiveDirectory: tempDir.path),
        suspendCloudInBackground: true,
        autoStart: false,
      );
      addTearDown(routerB.dispose);

      await routerB.initialize(startNetwork: true);
      await authed.future.timeout(const Duration(seconds: 5));

      final chunk0Bytes = Uint8List(ProtocolConstants.fileChunkSizeBytes);
      final chunk1Bytes = Uint8List.fromList(utf8.encode('final-chunk-payload'));
      final fullBytes = Uint8List(chunk0Bytes.length + chunk1Bytes.length)
        ..setRange(0, chunk0Bytes.length, chunk0Bytes)
        ..setRange(chunk0Bytes.length, chunk0Bytes.length + chunk1Bytes.length, chunk1Bytes);
      final fullSha = await cipher.computeStreamSha256(
        Stream<List<int>>.value(fullBytes),
      );
      final sentAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;

      Future<String> buildChunkFrame(int index, Uint8List bytes) async {
        final meta = FileChunkAuthMetadata(
          protocolVersion: ProtocolConstants.protocolVersion,
          roomId: roomId,
          senderId: 'device-a-c2',
          recipientId: 'device-b-c2',
          transferId: 'cloud-bg-file-001',
          fileName: 'bg_report.bin',
          mimeType: 'application/octet-stream',
          totalBytes: fullBytes.length,
          totalChunks: 2,
          fileSha256: fullSha,
          chunkIndex: index,
          chunkPlainBytes: bytes.length,
          sentAtMs: sentAtMs,
        );
        final env = await cipher.encryptFileChunk(
          clearBytes: bytes,
          pairKey: pairKey,
          metadata: meta,
        );
        final sig = await cipher.signFileChunk(
          signingSeed: seedA,
          metadata: meta,
          envelope: env,
        );
        return jsonEncode({
          'type': 'relay',
          'fromDeviceId': 'device-a-c2',
          'payload': {
            'frameKind': 'file_chunk',
            'protocolVersion': ProtocolConstants.protocolVersion,
            'roomId': roomId,
            'id': 'cloud-bg-file-001',
            'senderId': 'device-a-c2',
            'recipientId': 'device-b-c2',
            'kind': 'file',
            'fileName': 'bg_report.bin',
            'mimeType': 'application/octet-stream',
            'totalBytes': fullBytes.length,
            'totalChunks': 2,
            'fileSha256': fullSha,
            'chunkIndex': index,
            'chunkPlainBytes': bytes.length,
            'sentAtMs': sentAtMs,
            'encrypted': true,
            'envelope': env.toJson(),
            'senderSignature': sig,
          },
        });
      }

      // Send chunk 0 and wait for chunk_received ACK.
      serverWs!.add(await buildChunkFrame(0, chunk0Bytes));
      await chunk0Acked.future.timeout(const Duration(seconds: 5));
      expect(routerB.debugInboundFileCoordinator.activeSessionCount, 1);

      // Pause Android app mid-transfer: must NOT enter low-power idle while transfer is active.
      await routerB.handleAppPaused();
      expect(routerB.isLowPowerIdle, isFalse);

      // Send final chunk 1: Cloud must remain connected until publish AND final ACK complete!
      serverWs!.add(await buildChunkFrame(1, chunk1Bytes));
      final ack = await finalAcked.future.timeout(const Duration(seconds: 5));
      expect(ack['status'], 'received');
      expect(ack['id'], 'cloud-bg-file-001');

      // Published file exists on disk.
      final published = File('${tempDir.path}${Platform.pathSeparator}bg_report.bin');
      expect(await published.exists(), isTrue);
      expect(await published.length(), fullBytes.length);

      // Allow post-ACK _enterLowPower microtasks to settle, then verify low-power idle.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(routerB.debugInboundFileCoordinator.activeSessionCount, 0);
      expect(routerB.isLowPowerIdle, isTrue);
    });

    test('C4 & C5: independent notification permission API and protectedPaths propagation in clearTempCache', () async {
      final bridge = NoopPlatformBridge()
        ..notificationPermissionGranted = false
        ..nextNotificationPermissionRequestResult = true
        ..nativeTempCacheBytes = 8192;

      final settings = AppSettings(
        deviceId: 'device-c4-c5',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'Phone',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: '',
        autoStartOnBoot: false,
      );

      final router = TransferRouter(
        initialSettings: settings,
        settingsStore: _InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
        autoStart: false,
      );
      addTearDown(router.dispose);

      // C4: independent notification permission does not modify autoStartOnBoot.
      expect(await router.hasNotificationPermission(), isFalse);
      expect(await router.requestNotificationPermission(), isTrue);
      expect(bridge.requestNotificationPermissionCallCount, 1);
      expect(await router.hasNotificationPermission(), isTrue);
      expect(router.settings.autoStartOnBoot, isFalse);

      // C5: clearTempCache merges UI draft paths + explicit protectedPaths + pending shared drafts.
      router.setDraftProtectedFilePaths([
        '/data/cache/picked_intake/old_draft.pdf',
      ]);
      await router.clearTempCache(
        protectedPaths: ['/data/cache/shared_intake/extra_draft.jpg'],
      );
      expect(
        bridge.lastClearedProtectedPaths,
        containsAll([
          '/data/cache/picked_intake/old_draft.pdf',
          '/data/cache/shared_intake/extra_draft.jpg',
        ]),
      );
    });

    test('R1: acceptAccountInvite and rejectAccountInvite acknowledge invites on server', () async {
      final cipher = AesGcmPayloadCipher();
      final accountService = _FakeAccountService();
      final now = DateTime.utc(2026, 12, 10, 12, 0, 0);

      final seedA = AppSettings.generateSigningSeed();
      final pubA = await cipher.derivePublicKey(seedA);
      final agreeSeedA = AppSettings.generateAgreementSeed();
      final agreePubA = await accountService.deriveAgreementPublicKey(agreeSeedA);

      final seedB = AppSettings.generateSigningSeed();
      final agreeSeedB = AppSettings.generateAgreementSeed();
      final agreePubB = await accountService.deriveAgreementPublicKey(agreeSeedB);

      final settingsB = AppSettings(
        deviceId: 'device-b-r1',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: seedB,
        deviceName: 'Phone B',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: 'wss://relay.example.com/ws',
        accountEmail: 'user@example.com',
        accountToken: 'token-b-r1',
        accountAgreementSeed: agreeSeedB,
      );

      final routerB = TransferRouter(
        initialSettings: settingsB,
        settingsStore: _InMemorySettingsStore(settingsB),
        replayStore: InMemoryReplayStore(),
        cipher: cipher,
        platformBridge: NoopPlatformBridge(),
        accountService: accountService,
        clock: () => now,
        autoStart: false,
      );
      addTearDown(routerB.dispose);

      final inviteToken = PairingInvite(
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: 'wss://relay.example.com/ws',
        deviceId: 'device-a-r1',
        publicKey: pubA,
        displayName: 'Laptop A',
      ).encode();

      final ts = now.millisecondsSinceEpoch;
      final (ct, nonce) = await accountService.encryptInvite(
        agreementSeed: agreeSeedA,
        recipientAgreementKey: agreePubB,
        fromDeviceId: 'device-a-r1',
        toDeviceId: 'device-b-r1',
        inviteToken: inviteToken,
        createdAtMs: ts,
      );

      accountService.devices = [
        AccountDevice(
          deviceId: 'device-a-r1',
          deviceName: 'Laptop A',
          platform: DevicePlatform.windows,
          publicKey: pubA,
          agreementKey: agreePubA,
        ),
      ];
      accountService.invites = [
        EncryptedAccountInvite(
          fromDeviceId: 'device-a-r1',
          ciphertext: ct,
          nonce: nonce,
          createdAtMs: ts,
        ),
      ];

      expect(await routerB.syncAccountInvites(), 1);
      expect(accountService.acknowledgedFromDeviceIds, isEmpty);

      // Reject triggers acknowledgeInvite.
      routerB.rejectAccountInvite('device-a-r1');
      await Future<void>.delayed(Duration.zero);
      expect(accountService.acknowledgedFromDeviceIds, ['device-a-r1']);

      // Re-sync and accept triggers acknowledgeInvite.
      expect(await routerB.syncAccountInvites(), 1);
      await routerB.acceptAccountInvite('device-a-r1');
      await Future<void>.delayed(Duration.zero);
      expect(accountService.acknowledgedFromDeviceIds, ['device-a-r1', 'device-a-r1']);
    });

    test('R2: _syncClipboardIfChanged reads clipboard with materializeFile=false while quickDispatchClipboard uses materializeFile=true', () async {
      final bridge = NoopPlatformBridge();
      final settings = AppSettings(
        deviceId: 'device-r2',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'Phone',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: '',
        clipboardSync: true,
        trustedPeers: {
          'peer-1': const TrustedPeer(
            deviceId: 'peer-1',
            publicKey: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
            displayName: 'Peer',
          ),
        },
      );
      final router = TransferRouter(
        initialSettings: settings,
        settingsStore: _InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
        clipboardReader: () async => null,
        autoStart: false,
      );
      addTearDown(router.dispose);

      // Automatic clipboard sync must NOT materialize external files to disk.
      bridge.nextClipboardPayload = const ClipboardPayload(isSelf: true);
      router.requestClipboardSync();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(bridge.lastReadClipboardMaterializeFile, isFalse);

      // Explicit quick-tile / hotkey clipboard dispatch materializes files.
      bridge.nextClipboardPayload = const ClipboardPayload(isSelf: true);
      await router.quickDispatchClipboard();
      expect(bridge.lastReadClipboardMaterializeFile, isTrue);
    });

    test('R3: resolveTargetSelection to offline peer via inbox_stored (submittedCount=1) does not retain pendingSharedDraft', () async {
      final cipher = AesGcmPayloadCipher();
      final roomId = AppSettings.generateRoomId();
      final pairKey = AppSettings.generatePairKey();
      final seedA = AppSettings.generateSigningSeed();
      final seedB = AppSettings.generateSigningSeed();
      final pubB = await cipher.derivePublicKey(seedB);

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async => server.close(force: true));

      final authed = Completer<void>();
      server.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((raw) {
          final frame = jsonDecode(raw as String) as Map<String, dynamic>;
          final type = frame['type'] as String?;
          if (type == 'auth') {
            ws.add(jsonEncode({'type': 'peers', 'peers': <dynamic>[]}));
            if (!authed.isCompleted) authed.complete();
          } else if (type == 'relay' && frame['storeIfOffline'] == true) {
            ws.add(jsonEncode({
              'type': 'inbox_stored',
              'inboxId': frame['inboxId'],
              'storedAt': DateTime.now().toUtc().toIso8601String(),
            }));
          }
        });
      });

      final settingsA = AppSettings(
        deviceId: 'device-a-r3',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: seedA,
        deviceName: 'Laptop A',
        roomId: roomId,
        pairKey: pairKey,
        relayUrl: 'ws://127.0.0.1:${server.port}/ws',
        routePreference: TransferRoutePreference.cloudOnly,
        trustedPeers: {
          'device-b-r3': TrustedPeer(
            deviceId: 'device-b-r3',
            publicKey: pubB,
            displayName: 'Offline Phone B',
          ),
        },
      );

      final routerA = TransferRouter(
        initialSettings: settingsA,
        settingsStore: _InMemorySettingsStore(settingsA),
        replayStore: InMemoryReplayStore(),
        cipher: cipher,
        platformBridge: NoopPlatformBridge(),
        autoStart: false,
      );
      addTearDown(routerA.dispose);

      await routerA.initialize(startNetwork: true);
      await authed.future.timeout(const Duration(seconds: 5));

      // Queue quick text selection and resolve it to the offline peer.
      final dispatchFuture = routerA.quickDispatchText(
        'Offline queued message',
        waitForPeer: false,
      );
      await Future<void>.delayed(Duration.zero);
      final selection = routerA.activeTargetSelection;
      expect(selection, isNotNull);

      final res = await routerA.resolveTargetSelection(
        selection!.id,
        target: routerA.peerById('device-b-r3'),
      );
      await dispatchFuture;

      expect(res, isNotNull);
      expect(res!.submittedCount, 1);
      expect(res.deliveredCount, 0);
      expect(res.failedCount, 0);
      expect(routerA.pendingSharedDraft, isNull);
    });

    test('R4: crash .commit.json is reconciled before replayStore and chunk0 checks when final chunk (chunkIndex > 0) is retried after restart', () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_r4_test_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final cipher = AesGcmPayloadCipher();
      final replayStore = InMemoryReplayStore();
      final now = DateTime.utc(2026, 12, 10, 12, 0, 0);
      final roomId = AppSettings.generateRoomId();
      final pairKey = AppSettings.generatePairKey();
      final keyEpoch = await cipher.computeKeyEpoch(pairKey);
      final seedA = AppSettings.generateSigningSeed();
      final pubA = await cipher.derivePublicKey(seedA);

      final settingsB = AppSettings(
        deviceId: 'device-b-r4',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'Phone B',
        roomId: roomId,
        pairKey: pairKey,
        relayUrl: '',
        trustedPeers: {
          'device-a-r4': TrustedPeer(
            deviceId: 'device-a-r4',
            publicKey: pubA,
            displayName: 'Laptop A',
          ),
        },
      );

      final chunk0Bytes = Uint8List(ProtocolConstants.fileChunkSizeBytes);
      final chunk1Bytes = Uint8List.fromList(utf8.encode('chunk-1-recovered'));
      final fullBytes = Uint8List(chunk0Bytes.length + chunk1Bytes.length)
        ..setRange(0, chunk0Bytes.length, chunk0Bytes)
        ..setRange(chunk0Bytes.length, chunk0Bytes.length + chunk1Bytes.length, chunk1Bytes);
      final fullSha = await cipher.computeStreamSha256(
        Stream<List<int>>.value(fullBytes),
      );

      // Simulate a crash right after publishing the file and writing .commit.json,
      // BEFORE replayStore persisted the partitionKey.
      final published = File('${tempDir.path}${Platform.pathSeparator}recovered_multi.bin');
      await published.writeAsBytes(fullBytes, flush: true);
      final stagingDir = Directory('${tempDir.path}${Platform.pathSeparator}.staging');
      await stagingDir.create(recursive: true);
      const transferId = 'tx-crash-multi-001';
      final partitionKey = '$roomId|$keyEpoch|device-a-r4|$transferId';
      final journal = File('${stagingDir.path}${Platform.pathSeparator}multi.commit.json');
      await journal.writeAsString(
        jsonEncode({
          'partitionKey': partitionKey,
          'targetPath': published.path,
          'totalBytes': fullBytes.length,
          'fileSha256': fullSha,
          'expiresAtMs': now.add(const Duration(hours: 1)).millisecondsSinceEpoch,
        }),
        flush: true,
      );

      // Fresh coordinator after restart receives retried final chunk (chunkIndex == 1).
      final coordinator = InboundFileCoordinator(
        cipher: cipher,
        replayStore: replayStore,
        receiveDirectoryProvider: () async => tempDir.path,
        clock: () => now,
      );

      final sentAtMs = now.millisecondsSinceEpoch;
      final meta = FileChunkAuthMetadata(
        protocolVersion: ProtocolConstants.protocolVersion,
        roomId: roomId,
        senderId: 'device-a-r4',
        recipientId: 'device-b-r4',
        transferId: transferId,
        fileName: 'recovered_multi.bin',
        mimeType: 'application/octet-stream',
        totalBytes: fullBytes.length,
        totalChunks: 2,
        fileSha256: fullSha,
        chunkIndex: 1,
        chunkPlainBytes: chunk1Bytes.length,
        sentAtMs: sentAtMs,
      );
      final env = await cipher.encryptFileChunk(
        clearBytes: chunk1Bytes,
        pairKey: pairKey,
        metadata: meta,
      );
      final sig = await cipher.signFileChunk(
        signingSeed: seedA,
        metadata: meta,
        envelope: env,
      );

      final decision = await coordinator.verifyAndAcceptChunk(
        message: {
          'frameKind': 'file_chunk',
          'protocolVersion': ProtocolConstants.protocolVersion,
          'roomId': roomId,
          'id': transferId,
          'senderId': 'device-a-r4',
          'recipientId': 'device-b-r4',
          'kind': 'file',
          'fileName': 'recovered_multi.bin',
          'mimeType': 'application/octet-stream',
          'totalBytes': fullBytes.length,
          'totalChunks': 2,
          'fileSha256': fullSha,
          'chunkIndex': 1,
          'chunkPlainBytes': chunk1Bytes.length,
          'sentAtMs': sentAtMs,
          'encrypted': true,
          'envelope': env.toJson(),
          'senderSignature': sig,
        },
        settings: settingsB,
        channel: TransportChannel.lan,
        authenticatedOuterSenderId: 'device-a-r4',
      );

      expect(decision.status, InboundFileChunkStatus.duplicate);
      expect(await journal.exists(), isFalse);
      expect(
        await replayStore.contains(partitionKey: partitionKey, now: now),
        isTrue,
      );
    });

    test('R4-a: multi-chunk inbound transfer invokes receiveDirectoryProvider only once on chunk 0', () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_r4a_test_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final cipher = AesGcmPayloadCipher();
      final replayStore = InMemoryReplayStore();
      final now = DateTime.utc(2026, 12, 10, 12, 0, 0);
      final roomId = AppSettings.generateRoomId();
      final pairKey = AppSettings.generatePairKey();
      final seedA = AppSettings.generateSigningSeed();
      final pubA = await cipher.derivePublicKey(seedA);

      final settingsB = AppSettings(
        deviceId: 'device-b-r4a',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'Phone B',
        roomId: roomId,
        pairKey: pairKey,
        relayUrl: '',
        trustedPeers: {
          'device-a-r4a': TrustedPeer(
            deviceId: 'device-a-r4a',
            publicKey: pubA,
            displayName: 'Laptop A',
          ),
        },
      );

      var providerCalls = 0;
      final coordinator = InboundFileCoordinator(
        cipher: cipher,
        replayStore: replayStore,
        receiveDirectoryProvider: () async {
          providerCalls++;
          return tempDir.path;
        },
        clock: () => now,
      );

      final c0 = Uint8List(ProtocolConstants.fileChunkSizeBytes);
      final c1 = Uint8List(ProtocolConstants.fileChunkSizeBytes);
      final c2 = Uint8List.fromList(utf8.encode('final-third-chunk'));
      final full = Uint8List(c0.length + c1.length + c2.length)
        ..setRange(0, c0.length, c0)
        ..setRange(c0.length, c0.length + c1.length, c1)
        ..setRange(c0.length + c1.length, c0.length + c1.length + c2.length, c2);
      final fullSha = await cipher.computeStreamSha256(
        Stream<List<int>>.value(full),
      );
      final chunks = [c0, c1, c2];
      final sentAtMs = now.millisecondsSinceEpoch;

      for (var i = 0; i < chunks.length; i++) {
        final meta = FileChunkAuthMetadata(
          protocolVersion: ProtocolConstants.protocolVersion,
          roomId: roomId,
          senderId: 'device-a-r4a',
          recipientId: 'device-b-r4a',
          transferId: 'tx-multi-hotpath-001',
          fileName: 'hotpath.bin',
          mimeType: 'application/octet-stream',
          totalBytes: full.length,
          totalChunks: chunks.length,
          fileSha256: fullSha,
          chunkIndex: i,
          chunkPlainBytes: chunks[i].length,
          sentAtMs: sentAtMs,
        );
        final env = await cipher.encryptFileChunk(
          clearBytes: chunks[i],
          pairKey: pairKey,
          metadata: meta,
        );
        final sig = await cipher.signFileChunk(
          signingSeed: seedA,
          metadata: meta,
          envelope: env,
        );
        final d = await coordinator.verifyAndAcceptChunk(
          message: {
            'frameKind': 'file_chunk',
            'protocolVersion': ProtocolConstants.protocolVersion,
            'roomId': roomId,
            'id': 'tx-multi-hotpath-001',
            'senderId': 'device-a-r4a',
            'recipientId': 'device-b-r4a',
            'kind': 'file',
            'fileName': 'hotpath.bin',
            'mimeType': 'application/octet-stream',
            'totalBytes': full.length,
            'totalChunks': chunks.length,
            'fileSha256': fullSha,
            'chunkIndex': i,
            'chunkPlainBytes': chunks[i].length,
            'sentAtMs': sentAtMs,
            'encrypted': true,
            'envelope': env.toJson(),
            'senderSignature': sig,
          },
          settings: settingsB,
          channel: TransportChannel.lan,
          authenticatedOuterSenderId: 'device-a-r4a',
        );
        expect(
          d.status,
          i == chunks.length - 1
              ? InboundFileChunkStatus.completed
              : InboundFileChunkStatus.chunkAccepted,
        );
      }

      expect(providerCalls, 1);
    });

    test('F2: clearTempCache protects all paths in an in-flight multi-file outbound batch including unopened subsequent files', () async {
      final bridge = NoopPlatformBridge()..nativeTempCacheBytes = 4096;
      final settings = AppSettings(
        deviceId: 'device-a-f2',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'Phone A',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: '',
        trustedPeers: {
          'peer-f2': const TrustedPeer(
            deviceId: 'peer-f2',
            publicKey: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
            displayName: 'PC',
          ),
        },
      );

      final firstFileStarted = Completer<void>();
      final releaseFirstFile = Completer<void>();
      final router = _PausingSendFileRouter(
        initialSettings: settings,
        settingsStore: _InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
        onSendFile: (file) async {
          if (file.path.endsWith('file1.bin') && !firstFileStarted.isCompleted) {
            firstFileStarted.complete();
            await releaseFirstFile.future;
          }
          return const SendResult(message: 'ok', deliveredCount: 1);
        },
      );
      addTearDown(router.dispose);

      final batchFuture = router.sendFilesToPeer('peer-f2', const [
        SharedFileAttachment(
          path: '/cache/shared_intake/file1.bin',
          fileName: 'file1.bin',
          sizeBytes: 100,
          mimeType: 'application/octet-stream',
        ),
        SharedFileAttachment(
          path: '/cache/shared_intake/file2.bin',
          fileName: 'file2.bin',
          sizeBytes: 200,
          mimeType: 'application/octet-stream',
        ),
      ]);

      await firstFileStarted.future.timeout(const Duration(seconds: 5));
      await router.clearTempCache();
      expect(
        bridge.lastClearedProtectedPaths,
        containsAll([
          '/cache/shared_intake/file1.bin',
          '/cache/shared_intake/file2.bin',
        ]),
      );

      releaseFirstFile.complete();
      await batchFuture;

      // Once batch finishes, paths are unregistered.
      await router.clearTempCache();
      expect(bridge.lastClearedProtectedPaths, isEmpty);
    });

    test('F4: parseNotificationTap resolves peerDeviceId and savedPath from JSON payload even when history is empty', () {
      final settings = AppSettings(
        deviceId: 'device-f4',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'Phone',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: '',
      );
      final router = TransferRouter(
        initialSettings: settings,
        settingsStore: _InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(),
        autoStart: false,
      );
      addTearDown(router.dispose);

      expect(router.history, isEmpty);
      final encoded = jsonEncode({
        'id': 'rec-cold-1',
        'peerId': 'peer-pc-01',
        'path': '/received/report.pdf',
      });
      final parsed = router.parseNotificationTap(encoded);
      expect(parsed.id, 'rec-cold-1');
      expect(parsed.peerDeviceId, 'peer-pc-01');
      expect(parsed.savedPath, '/received/report.pdf');

      // Legacy plain recordId still parses safely without throwing.
      final legacy = router.parseNotificationTap('legacy-rec-id');
      expect(legacy.id, 'legacy-rec-id');
      expect(legacy.peerDeviceId, isNull);
      expect(legacy.savedPath, isNull);
    });
  });
}

class _PausingSendFileRouter extends TransferRouter {
  _PausingSendFileRouter({
    required super.initialSettings,
    required super.settingsStore,
    required super.replayStore,
    required super.platformBridge,
    required this.onSendFile,
  }) : super(autoStart: false);

  final Future<SendResult> Function(File file) onSendFile;

  @override
  Future<SendResult> sendFile(
    File file, {
    String? preferredFileName,
    String? mimeHint,
    PeerDevice? target,
  }) =>
      onSendFile(file);
}
