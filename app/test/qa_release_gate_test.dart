import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fota_app/core/config/app_config.dart';
import 'package:fota_app/core/crypto/payload_cipher.dart';
import 'package:fota_app/core/models/models.dart';
import 'package:fota_app/core/platform/platform_bridge.dart';
import 'package:fota_app/core/storage/replay_store.dart';
import 'package:fota_app/core/storage/settings_store.dart';
import 'package:fota_app/services/account/account_service.dart';
import 'package:fota_app/services/cloud_relay/cloud_relay_service.dart';
import 'package:fota_app/services/file_transfer/file_transfer_manager.dart';
import 'package:fota_app/services/router/inbound_guard.dart';
import 'package:fota_app/services/router/transfer_router.dart';
import 'package:fota_app/ui/pages/history_page.dart';
import 'package:fota_app/ui/pages/home_page.dart';
import 'package:fota_app/ui/pages/peer_transfer_page.dart';
import 'package:material_ui/material_ui.dart';

AppSettings _makeSettings(String name) => AppSettings(
      deviceId: AppSettings.generateDeviceId(),
      deviceSecret: AppSettings.generateDeviceSecret(),
      deviceSigningSeed: AppSettings.generateSigningSeed(),
      deviceName: name,
      roomId: AppSettings.generateRoomId(),
      pairKey: AppSettings.generatePairKey(),
      relayUrl: '',
      discoveryPort: 0,
      httpPort: 0,
    );

void main() {
  final savedOverrides = HttpOverrides.current;

  setUp(() {
    HttpOverrides.global = null;
  });

  tearDown(() {
    HttpOverrides.global = savedOverrides;
  });

  group('QA Release Gate — 1. Silent Clipboard Sync vs Real File Notifications (v0.4.5)', () {
    test(
      '1a. PC1 auto-syncs clipboard text (with transient lock retry) to PC2 silently: '
      'PC2 receives in history & writes clipboard, ZERO TransferNotificationEvents on both ends',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('fota_qa_clip_txt_');
        addTearDown(() => tempDir.delete(recursive: true));

        final pc1Settings = _makeSettings('QA-PC1');
        final pc2Settings = _makeSettings('QA-PC2');
        final pc1Bridge = NoopPlatformBridge(
          defaultReceiveDirectory: '${tempDir.path}/pc1_rx',
        );
        final pc2Bridge = NoopPlatformBridge(
          defaultReceiveDirectory: '${tempDir.path}/pc2_rx',
        );

        var readAttempts = 0;
        String? pc1Clip;
        final pc2WrittenClips = <String>[];

        final pc1 = TransferRouter(
          initialSettings: pc1Settings,
          settingsStore: InMemorySettingsStore(pc1Settings),
          replayStore: InMemoryReplayStore(),
          platformBridge: pc1Bridge,
          clipboardReader: () async {
            readAttempts++;
            // Simulate transient OpenClipboard contention on first read.
            if (readAttempts == 1) return null;
            return pc1Clip;
          },
          clipboardWriter: (_) async {},
          autoStart: false,
        );
        final pc2 = TransferRouter(
          initialSettings: pc2Settings,
          settingsStore: InMemorySettingsStore(pc2Settings),
          replayStore: InMemoryReplayStore(),
          platformBridge: pc2Bridge,
          clipboardReader: () async => null,
          clipboardWriter: (text) async => pc2WrittenClips.add(text),
          autoStart: false,
        );
        addTearDown(pc1.dispose);
        addTearDown(pc2.dispose);

        final pc1Notifications = <TransferNotificationEvent>[];
        final pc2Notifications = <TransferNotificationEvent>[];
        final pc1Notices = <String>[];
        final pc2Notices = <String>[];

        final subs = <StreamSubscription<dynamic>>[
          pc1.transferNotifications.listen(pc1Notifications.add),
          pc2.transferNotifications.listen(pc2Notifications.add),
          pc1.notices.listen(pc1Notices.add),
          pc2.notices.listen(pc2Notices.add),
        ];
        addTearDown(() async {
          for (final s in subs) {
            await s.cancel();
          }
        });

        await pc1.initialize();
        await pc2.initialize();

        await pc1.pairWithCode(
          pc2.activePairingCode!.code,
          extraDiscoveryPorts: [pc2.lanDiscoveryBoundPort!],
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));

        // Reset counters/buffers after pairing.
        pc1Notifications.clear();
        pc2Notifications.clear();
        pc1Notices.clear();
        pc2Notices.clear();
        readAttempts = 0;

        const syncedText = 'QA 静默剪贴板自动同步内容 2026-12-17';
        pc1Clip = syncedText;
        pc1Bridge.triggerClipboardCheckForTest();
        await Future<void>.delayed(const Duration(milliseconds: 400));

        // Lock retry worked & PC2 received text in history + clipboard.
        expect(readAttempts, greaterThanOrEqualTo(2));
        expect(
          pc2.history.any(
            (r) =>
                r.kind == TransferKind.text &&
                r.direction == TransferDirection.received &&
                r.content == syncedText,
          ),
          isTrue,
        );
        expect(pc2WrittenClips, equals([syncedText]));

        // Strictly silent: NEITHER sender NOR receiver emits TransferNotificationEvent.
        expect(pc1Notifications, isEmpty);
        expect(pc2Notifications, isEmpty);
        expect(pc2Bridge.showTransferNotificationCallCount, equals(0));
        expect(
          pc1Notices.where((n) => n.contains('剪贴板已同步')),
          isEmpty,
        );
      },
    );

    test(
      '1b. PC1 auto-syncs clipboard screenshot (screenshot_20261217.png) silently '
      'with SHA-256 dedup: PC2 receives file & writes clipboard, ZERO notifications on both ends',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('fota_qa_clip_img_');
        addTearDown(() => tempDir.delete(recursive: true));

        final shotFile = File('${tempDir.path}/screenshot_20261217.png');
        final shotBytes = List<int>.generate(2048, (i) => (i * 31 + 7) & 0xff);
        await shotFile.writeAsBytes(shotBytes);

        final pc1Settings = _makeSettings('QA-Win1');
        final pc2Settings = _makeSettings('QA-Win2');
        final pc1Bridge = NoopPlatformBridge(
          defaultReceiveDirectory: '${tempDir.path}/pc1_rx',
        );
        final pc2Bridge = NoopPlatformBridge(
          defaultReceiveDirectory: '${tempDir.path}/pc2_rx',
        );

        final pc1 = TransferRouter(
          initialSettings: pc1Settings,
          settingsStore: InMemorySettingsStore(pc1Settings),
          replayStore: InMemoryReplayStore(),
          platformBridge: pc1Bridge,
          clipboardReader: () async => null,
          clipboardWriter: (_) async {},
          autoStart: false,
        );
        final pc2 = TransferRouter(
          initialSettings: pc2Settings,
          settingsStore: InMemorySettingsStore(pc2Settings),
          replayStore: InMemoryReplayStore(),
          platformBridge: pc2Bridge,
          clipboardReader: () async => null,
          clipboardWriter: (_) async {},
          autoStart: false,
        );
        addTearDown(pc1.dispose);
        addTearDown(pc2.dispose);

        final pc1Notifications = <TransferNotificationEvent>[];
        final pc2Notifications = <TransferNotificationEvent>[];
        final pc1Notices = <String>[];

        final subs = <StreamSubscription<dynamic>>[
          pc1.transferNotifications.listen(pc1Notifications.add),
          pc2.transferNotifications.listen(pc2Notifications.add),
          pc1.notices.listen(pc1Notices.add),
        ];
        addTearDown(() async {
          for (final s in subs) {
            await s.cancel();
          }
        });

        await pc1.initialize();
        await pc2.initialize();

        await pc1.pairWithCode(
          pc2.activePairingCode!.code,
          extraDiscoveryPorts: [pc2.lanDiscoveryBoundPort!],
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));

        pc1Notifications.clear();
        pc2Notifications.clear();
        pc1Notices.clear();

        // Trigger clipboard screenshot auto-sync.
        pc1Bridge.nextClipboardPayload = const ClipboardPayload(hasImageProbe: true);
        pc1Bridge.nextMaterializedClipboardPayload = ClipboardPayload(
          file: SharedFileAttachment(
            path: shotFile.path,
            fileName: 'screenshot_20261217.png',
            sizeBytes: shotBytes.length,
            mimeType: 'image/png',
          ),
        );
        pc1Bridge.triggerClipboardCheckForTest();
        await Future<void>.delayed(const Duration(milliseconds: 450));

        final receivedFiles = pc2.history
            .where((r) => r.kind == TransferKind.file && r.direction == TransferDirection.received)
            .toList();
        expect(receivedFiles.length, equals(1));
        expect(receivedFiles.first.fileName, equals('screenshot_20261217.png'));
        expect(pc2Bridge.writeFileToClipboardCallCount, greaterThanOrEqualTo(1));

        // Strictly silent on BOTH PC1 and PC2.
        expect(pc1Notifications, isEmpty);
        expect(pc2Notifications, isEmpty);
        expect(pc2Bridge.showTransferNotificationCallCount, equals(0));
        expect(
          pc1Notices.where((n) => n.contains('截图已自动同步')),
          isEmpty,
        );

        // SHA-256 dedup: identical screenshot bytes re-triggered (even with new filename)
        // must NOT be re-sent.
        final dupShotFile = File('${tempDir.path}/screenshot_20261218.png');
        await dupShotFile.writeAsBytes(shotBytes);
        pc1Bridge.nextClipboardPayload = const ClipboardPayload(hasImageProbe: true);
        pc1Bridge.nextMaterializedClipboardPayload = ClipboardPayload(
          file: SharedFileAttachment(
            path: dupShotFile.path,
            fileName: 'screenshot_20261218.png',
            sizeBytes: shotBytes.length,
            mimeType: 'image/png',
          ),
        );
        pc1Bridge.triggerClipboardCheckForTest();
        await Future<void>.delayed(const Duration(milliseconds: 350));

        expect(
          pc2.history.where((r) => r.kind == TransferKind.file).length,
          equals(1),
        );
        expect(pc1Notifications, isEmpty);
        expect(pc2Notifications, isEmpty);
      },
    );

    test(
      '1c. Actively sending real files/photos (IMG_2026_real.jpg & report.pdf) '
      'STILL emits TransferNotificationEvent on BOTH sender (sendCompleted) and receiver (received)',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('fota_qa_real_file_');
        addTearDown(() => tempDir.delete(recursive: true));

        final photoFile = File('${tempDir.path}/IMG_2026_real.jpg');
        await photoFile.writeAsBytes(List<int>.filled(4096, 0xaa));
        final pdfFile = File('${tempDir.path}/report.pdf');
        await pdfFile.writeAsBytes(List<int>.filled(3072, 0xbb));

        final senderSettings = _makeSettings('QA-Phone');
        final receiverSettings = _makeSettings('QA-OfficePC');

        final sender = TransferRouter(
          initialSettings: senderSettings,
          settingsStore: InMemorySettingsStore(senderSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: NoopPlatformBridge(
            defaultReceiveDirectory: '${tempDir.path}/sender_rx',
          ),
          autoStart: false,
        );
        final receiver = TransferRouter(
          initialSettings: receiverSettings,
          settingsStore: InMemorySettingsStore(receiverSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: NoopPlatformBridge(
            defaultReceiveDirectory: '${tempDir.path}/receiver_rx',
          ),
          autoStart: false,
        );
        addTearDown(sender.dispose);
        addTearDown(receiver.dispose);

        final senderNotifs = <TransferNotificationEvent>[];
        final receiverNotifs = <TransferNotificationEvent>[];
        final subs = <StreamSubscription<dynamic>>[
          sender.transferNotifications.listen(senderNotifs.add),
          receiver.transferNotifications.listen(receiverNotifs.add),
        ];
        addTearDown(() async {
          for (final s in subs) {
            await s.cancel();
          }
        });

        await sender.initialize();
        await receiver.initialize();

        await sender.pairWithCode(
          receiver.activePairingCode!.code,
          extraDiscoveryPorts: [receiver.lanDiscoveryBoundPort!],
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));

        final photoRes = await sender.sendFile(photoFile);
        expect(photoRes.deliveredCount, equals(1));
        final pdfRes = await sender.sendFile(pdfFile);
        expect(pdfRes.deliveredCount, equals(1));

        await Future<void>.delayed(const Duration(milliseconds: 150));

        // Sender emitted sendCompleted for BOTH real files.
        expect(
          senderNotifs
              .where((e) => e.kind == TransferNotificationKind.sendCompleted)
              .map((e) => e.fileName)
              .toList(),
          equals(['IMG_2026_real.jpg', 'report.pdf']),
        );

        // Receiver emitted received for BOTH real files.
        expect(
          receiverNotifs
              .where((e) => e.kind == TransferNotificationKind.received)
              .map((e) => e.fileName)
              .toList(),
          equals(['IMG_2026_real.jpg', 'report.pdf']),
        );
      },
    );
  });

  group('QA Release Gate — 2. Batch 5-File Receive + HistoryPage Dedup', () {
    testWidgets(
      'Sending 5 distinct files from PC to Phone with Android /data/data/ & /data/user/0/ path aliases '
      'renders strictly 5 rows ("传送记录 (5)") with zero duplicates',
      (tester) async {
        late Directory tempDir;
        late TransferRouter pc;
        late TransferRouter phone;

        const fileSpecs = <({String name, int size, String mime, String aliasPrefix})>[
          (
            name: 'IMG_2026_001.jpg',
            size: 2048,
            mime: 'image/jpeg',
            aliasPrefix: '/data/data/com.fota.fota_app/no_backup/received_files',
          ),
          (
            name: 'IMG_2026_002.jpg',
            size: 3072,
            mime: 'image/jpeg',
            aliasPrefix: '/data/user/0/com.fota.fota_app/no_backup/received_files',
          ),
          (
            name: 'IMG_2026_003.png',
            size: 4096,
            mime: 'image/png',
            aliasPrefix: '/data/data/com.fota.fota_app/no_backup/received_files',
          ),
          (
            name: 'Q4_report.pdf',
            size: 5120,
            mime: 'application/pdf',
            aliasPrefix: '/data/user/0/com.fota.fota_app/no_backup/received_files',
          ),
          (
            name: 'meeting_notes.txt',
            size: 1024,
            mime: 'text/plain',
            aliasPrefix: '/data/data/com.fota.fota_app/no_backup/received_files',
          ),
        ];

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('fota_qa_batch5_');
          final pcSettings = _makeSettings('QA-BatchPC');
          final phoneSettings = _makeSettings('QA-BatchPhone');

          final phoneBridge = NoopPlatformBridge(
            defaultReceiveDirectory: '${tempDir.path}/phone_rx',
            initialReceivedFiles: [
              for (var i = 0; i < fileSpecs.length; i++)
                ReceivedDiskFile(
                  fileName: fileSpecs[i].name,
                  filePath: '${fileSpecs[i].aliasPrefix}/${fileSpecs[i].name}',
                  sizeBytes: fileSpecs[i].size,
                  modifiedAt: DateTime(2026, 12, 17, 12, i),
                  mimeType: fileSpecs[i].mime,
                ),
            ],
          );

          pc = TransferRouter(
            initialSettings: pcSettings,
            settingsStore: InMemorySettingsStore(pcSettings),
            replayStore: InMemoryReplayStore(),
            platformBridge: NoopPlatformBridge(
              defaultReceiveDirectory: '${tempDir.path}/pc_rx',
            ),
            autoStart: false,
          );
          phone = TransferRouter(
            initialSettings: phoneSettings,
            settingsStore: InMemorySettingsStore(phoneSettings),
            replayStore: InMemoryReplayStore(),
            platformBridge: phoneBridge,
            autoStart: false,
          );

          await pc.initialize();
          await phone.initialize();

          await pc.pairWithCode(
            phone.activePairingCode!.code,
            extraDiscoveryPorts: [phone.lanDiscoveryBoundPort!],
          );
          await Future<void>.delayed(const Duration(milliseconds: 120));

          for (var i = 0; i < fileSpecs.length; i++) {
            final spec = fileSpecs[i];
            final f = File('${tempDir.path}/${spec.name}');
            await f.writeAsBytes(List<int>.filled(spec.size, 0x30 + i));
            final res = await pc.sendFile(f);
            expect(res.deliveredCount, equals(1), reason: 'Failed sending ${spec.name}');
          }

          await phone.refreshReceivedFiles();
          expect(phone.history.length, equals(5));
          expect(phone.receivedFiles.length, equals(5));
        });

        addTearDown(() async {
          await tester.runAsync(() async {
            pc.dispose();
            phone.dispose();
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 480,
                height: 1200,
                child: HistoryPage(router: phone, isAndroidOverride: true),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Strictly 5 merged rows — zero duplicates!
        expect(find.text('传送记录 (5)'), findsOneWidget);
        for (final spec in fileSpecs) {
          expect(
            find.textContaining(spec.name),
            findsOneWidget,
            reason: 'Expected exactly 1 row for ${spec.name}',
          );
        }
      },
    );
  });

  group('QA Release Gate — 3. Multi-Device 3-Terminal Pairing Matrix & Unpair Isolation', () {
    test(
      '3a. Forward 3rd-device pairing (Host reuse: A<->B, then C joins A): '
      'A retains B & C, B stays connected, B is NOT leaked to C',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('fota_qa_fwd3_');
        addTearDown(() => tempDir.delete(recursive: true));

        final aSettings = _makeSettings('Device-A');
        final bSettings = _makeSettings('Device-B');
        final cSettings = _makeSettings('Device-C');

        final a = TransferRouter(
          initialSettings: aSettings,
          settingsStore: InMemorySettingsStore(aSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: NoopPlatformBridge(defaultReceiveDirectory: '${tempDir.path}/a_rx'),
          autoStart: false,
        );
        final b = TransferRouter(
          initialSettings: bSettings,
          settingsStore: InMemorySettingsStore(bSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: NoopPlatformBridge(defaultReceiveDirectory: '${tempDir.path}/b_rx'),
          autoStart: false,
        );
        final c = TransferRouter(
          initialSettings: cSettings,
          settingsStore: InMemorySettingsStore(cSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: NoopPlatformBridge(defaultReceiveDirectory: '${tempDir.path}/c_rx'),
          autoStart: false,
        );
        addTearDown(a.dispose);
        addTearDown(b.dispose);
        addTearDown(c.dispose);

        await a.initialize();
        await b.initialize();
        await c.initialize();

        // Step 1: B joins A (host).
        await b.pairWithCode(
          a.activePairingCode!.code,
          extraDiscoveryPorts: [a.lanDiscoveryBoundPort!],
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));
        final sharedRoomId = a.settings.roomId;
        final sharedPairKey = a.settings.pairKey;

        // Step 2: C joins A (host reuses its existing roomId/pairKey).
        final aCodeForC = (await a.refreshPairingCode()).code;
        await c.pairWithCode(
          aCodeForC,
          extraDiscoveryPorts: [a.lanDiscoveryBoundPort!],
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));

        // A retains BOTH B and C; roomId/pairKey unchanged.
        expect(a.settings.roomId, equals(sharedRoomId));
        expect(a.settings.pairKey, equals(sharedPairKey));
        expect(
          a.settings.trustedPeers.keys,
          containsAll([bSettings.deviceId, cSettings.deviceId]),
        );

        // Security isolation: B must NOT be leaked into C's trustedPeers!
        expect(c.settings.trustedPeers.keys, equals([aSettings.deviceId]));
        expect(c.settings.trustedPeers.containsKey(bSettings.deviceId), isFalse);

        // Both A<->B and A<->C communicate normally.
        final bToA = await b.sendText('Forward: B to A');
        expect(bToA.deliveredCount, equals(1));
        expect(a.history.any((r) => r.content == 'Forward: B to A'), isTrue);

        final cToA = await c.sendText('Forward: C to A');
        expect(cToA.deliveredCount, equals(1));
        expect(a.history.any((r) => r.content == 'Forward: C to A'), isTrue);
      },
    );

    test(
      '3b. Reverse 3rd-device pairing (Joiner reuse: A<->B, then A joins C) + '
      'Full 3-way Mesh + Unpair C on A rotates (roomId, pairKey) & blocks C',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('fota_qa_rev3_unpair_');
        addTearDown(() => tempDir.delete(recursive: true));

        final aSettings = _makeSettings('Phone-A');
        final bSettings = _makeSettings('PC-B');
        final cSettings = _makeSettings('PC-C');

        final a = TransferRouter(
          initialSettings: aSettings,
          settingsStore: InMemorySettingsStore(aSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: NoopPlatformBridge(defaultReceiveDirectory: '${tempDir.path}/a_rx'),
          autoStart: false,
        );
        final b = TransferRouter(
          initialSettings: bSettings,
          settingsStore: InMemorySettingsStore(bSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: NoopPlatformBridge(defaultReceiveDirectory: '${tempDir.path}/b_rx'),
          autoStart: false,
        );
        final c = TransferRouter(
          initialSettings: cSettings,
          settingsStore: InMemorySettingsStore(cSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: NoopPlatformBridge(defaultReceiveDirectory: '${tempDir.path}/c_rx'),
          autoStart: false,
        );
        addTearDown(a.dispose);
        addTearDown(b.dispose);
        addTearDown(c.dispose);

        await a.initialize();
        await b.initialize();
        await c.initialize();

        // Step 1: A (joiner) pairs with B (host).
        await a.pairWithCode(
          b.activePairingCode!.code,
          extraDiscoveryPorts: [b.lanDiscoveryBoundPort!],
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));
        final origRoomId = a.settings.roomId;
        final origPairKey = a.settings.pairKey;
        expect(b.settings.roomId, equals(origRoomId));

        // Step 2: Already-paired A (joiner) pairs with fresh empty C (host).
        await a.pairWithCode(
          c.activePairingCode!.code,
          extraDiscoveryPorts: [c.lanDiscoveryBoundPort!],
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));

        // C adopts A's roomId/pairKey; B stays connected; B is NOT leaked to C.
        expect(a.settings.roomId, equals(origRoomId));
        expect(a.settings.pairKey, equals(origPairKey));
        expect(c.settings.roomId, equals(origRoomId));
        expect(c.settings.pairKey, equals(origPairKey));
        expect(
          a.settings.trustedPeers.keys,
          containsAll([bSettings.deviceId, cSettings.deviceId]),
        );
        expect(c.settings.trustedPeers.keys, equals([aSettings.deviceId]));

        // Step 3: Full 3-way mesh — B pairs directly with C.
        final cCodeForB = (await c.refreshPairingCode()).code;
        await b.pairWithCode(
          cCodeForB,
          extraDiscoveryPorts: [c.lanDiscoveryBoundPort!],
        );
        await Future<void>.delayed(const Duration(milliseconds: 150));

        expect(
          b.settings.trustedPeers.keys,
          containsAll([aSettings.deviceId, cSettings.deviceId]),
        );
        expect(
          c.settings.trustedPeers.keys,
          containsAll([aSettings.deviceId, bSettings.deviceId]),
        );

        // Verify all 3 devices exchange messages cleanly.
        expect((await a.sendText('Mesh: A->all')).deliveredCount, equals(2));
        expect(b.history.any((r) => r.content == 'Mesh: A->all'), isTrue);
        expect(c.history.any((r) => r.content == 'Mesh: A->all'), isTrue);

        expect((await b.sendText('Mesh: B->all')).deliveredCount, equals(2));
        expect(a.history.any((r) => r.content == 'Mesh: B->all'), isTrue);
        expect(c.history.any((r) => r.content == 'Mesh: B->all'), isTrue);

        expect((await c.sendText('Mesh: C->all')).deliveredCount, equals(2));
        expect(a.history.any((r) => r.content == 'Mesh: C->all'), isTrue);
        expect(b.history.any((r) => r.content == 'Mesh: C->all'), isTrue);

        // Step 4: Unpair ONLY C on A (v0.4.10) -> A removes ONLY C while keeping B
        // paired and online! C can NO LONGER send to A, while A <-> B keep working.
        final oldPairingCode = a.activePairingCode?.code;
        await a.unpairPeer(cSettings.deviceId);
        await Future<void>.delayed(const Duration(milliseconds: 150));

        expect(a.settings.trustedPeers.containsKey(cSettings.deviceId), isFalse);
        expect(a.settings.trustedPeers.containsKey(bSettings.deviceId), isTrue,
            reason: 'Unpairing C must NOT remove other paired peer B!');
        expect(a.settings.roomId, equals(origRoomId));
        expect(a.settings.pairKey, equals(origPairKey));
        if (oldPairingCode != null) {
          expect(a.activePairingCode?.code, isNot(equals(oldPairingCode)));
        }

        // B stays online and A <-> B continue exchanging messages seamlessly!
        expect((await a.sendText('After unpair C: A->B')).deliveredCount, equals(1));
        expect(b.history.any((r) => r.content == 'After unpair C: A->B'), isTrue);
        expect((await b.sendText('After unpair C: B->A', target: b.peers.firstWhere((p) => p.deviceId == aSettings.deviceId))).deliveredCount, equals(1));
        expect(a.history.any((r) => r.content == 'After unpair C: B->A'), isTrue);

        // C attempts to send directly to A (still holding stale peer entry / old roomKey).
        final staleTargetA = c.peers.where((p) => p.deviceId == aSettings.deviceId).firstOrNull;
        if (staleTargetA != null) {
          final blocked = await c.sendText('Post-unpair spoof from C', target: staleTargetA);
          expect(blocked.deliveredCount, equals(0));
        } else {
          await c.sendText('Post-unpair spoof from C');
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));

        expect(
          a.history.any((r) => r.content == 'Post-unpair spoof from C'),
          isFalse,
          reason: 'Unpaired peer C must NOT be able to deliver messages to A!',
        );

        // Step 5: Unpair the LAST remaining peer B on A -> rotates (roomId, pairKey) & empties trustedPeers.
        await a.unpairPeer(bSettings.deviceId);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(a.settings.trustedPeers, isEmpty);
        expect(a.settings.roomId, isNot(equals(origRoomId)));
        expect(a.settings.pairKey, isNot(equals(origPairKey)));
      },
    );
  });

  group('QA Release Gate — 4. HomePage Quick-Send Photo Button (v0.4.6)', () {
    testWidgets(
      '4a. HomePage renders 传照片, 选择文件, 发送剪贴板 with zero overflow on 340px screen '
      'and invokes PickFileKind.image vs PickFileKind.any on tap',
      (tester) async {
        tester.view.physicalSize = const Size(340, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final settings = _makeSettings('QA-HomePhone');
        final bridge = NoopPlatformBridge();
        final router = TransferRouter(
          initialSettings: settings,
          settingsStore: InMemorySettingsStore(settings),
          replayStore: InMemoryReplayStore(),
          platformBridge: bridge,
          autoStart: false,
        );
        addTearDown(router.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: HomePage(
                router: router,
                showDesktopOptionsOverride: false,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // All 3 quick-send buttons render cleanly with zero RenderFlex overflow.
        final photoBtn = find.byKey(const ValueKey('home_pick_photo_btn'));
        final fileBtn = find.byKey(const ValueKey('home_pick_file_btn'));
        final primaryBtn = find.byKey(const ValueKey('home_primary_send_btn'));

        expect(photoBtn, findsOneWidget);
        expect(fileBtn, findsOneWidget);
        expect(primaryBtn, findsOneWidget);
        expect(find.text('传照片'), findsOneWidget);
        expect(find.text('选择文件'), findsOneWidget);
        expect(find.text('发送剪贴板'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Ensure buttons are scrolled into view on the 340x800 narrow screen.
        await tester.ensureVisible(photoBtn);
        await tester.pumpAndSettle();

        // Tapping 传照片 must invoke pickFile(kind: PickFileKind.image).
        await tester.tap(photoBtn);
        await tester.pumpAndSettle();
        expect(bridge.lastPickFileKind, equals(PickFileKind.image));

        // Tapping 选择文件 must invoke pickFile(kind: PickFileKind.any).
        await tester.tap(fileBtn);
        await tester.pumpAndSettle();
        expect(bridge.lastPickFileKind, equals(PickFileKind.any));
      },
    );
  });

  group('QA Release Gate — 5. Unlimited LAN (>20 MiB) & 200 MiB Cloud Cap (v0.4.7)', () {
    test(
      '5a. A 22 MiB file (> legacy 20 MiB cap) transfers end-to-end over LAN Direct without rejection',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('fota_qa_lan22m_');
        addTearDown(() => tempDir.delete(recursive: true));

        const sizeBytes = 22 * 1024 * 1024; // 22 MiB (88 chunks of 256 KiB)
        final bigFile = File('${tempDir.path}/video_clip_22mb.bin');
        final raf = await bigFile.open(mode: FileMode.write);
        try {
          final block = Uint8List(1024 * 1024);
          for (var i = 0; i < block.length; i++) {
            block[i] = (i * 13 + 5) & 0xff;
          }
          for (var m = 0; m < 22; m++) {
            block[0] = m; // distinct marker byte per MiB
            await raf.writeFrom(block);
          }
        } finally {
          await raf.close();
        }
        expect(await bigFile.length(), equals(sizeBytes));

        final senderSettings = _makeSettings('QA-LanSender');
        final receiverSettings = _makeSettings('QA-LanReceiver');

        final sender = TransferRouter(
          initialSettings: senderSettings,
          settingsStore: InMemorySettingsStore(senderSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: NoopPlatformBridge(
            defaultReceiveDirectory: '${tempDir.path}/sender_rx',
          ),
          autoStart: false,
        );
        final receiver = TransferRouter(
          initialSettings: receiverSettings,
          settingsStore: InMemorySettingsStore(receiverSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: NoopPlatformBridge(
            defaultReceiveDirectory: '${tempDir.path}/receiver_rx',
          ),
          autoStart: false,
        );
        addTearDown(sender.dispose);
        addTearDown(receiver.dispose);

        await sender.initialize();
        await receiver.initialize();

        await sender.pairWithCode(
          receiver.activePairingCode!.code,
          extraDiscoveryPorts: [receiver.lanDiscoveryBoundPort!],
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));

        final res = await sender.sendFile(bigFile);
        expect(res.deliveredCount, equals(1), reason: '22 MiB LAN transfer failed: ${res.message}');
        expect(res.failedCount, equals(0));

        final rxRecord = receiver.history.firstWhere(
          (r) => r.kind == TransferKind.file && r.fileName == 'video_clip_22mb.bin',
        );
        expect(rxRecord.fileSize, equals(sizeBytes));
        expect(rxRecord.savedPath, isNotNull);

        final savedFile = File(rxRecord.savedPath!);
        expect(await savedFile.exists(), isTrue);
        expect(await savedFile.length(), equals(sizeBytes));
      },
      timeout: const Timeout(Duration(seconds: 45)),
    );

    test(
      '5b. ProtocolConstants enforces 64 GiB LAN / 200 MiB Cloud caps, and both '
      'TransferRouter and CloudRelayService reject a >200 MiB file over Cloud Relay',
      () async {
        expect(ProtocolConstants.maxCloudFileBytes, equals(200 * 1024 * 1024));
        expect(
          ProtocolConstants.maxFileBytes,
          greaterThanOrEqualTo(64 * 1024 * 1024 * 1024),
        );
        expect(ProtocolConstants.maxFileChunks, equals(262144));

        final tempDir = await Directory.systemTemp.createTemp('fota_qa_cloud200m_');
        addTearDown(() => tempDir.delete(recursive: true));

        // Create a sparse 200 MiB + 1 byte file (instantaneous on Linux/tmpfs/NTFS).
        const overCloudBytes = ProtocolConstants.maxCloudFileBytes + 1;
        final overCloudFile = File('${tempDir.path}/over_200mb_archive.bin');
        final raf = await overCloudFile.open(mode: FileMode.write);
        try {
          await raf.setPosition(overCloudBytes - 1);
          await raf.writeByte(0x7f);
        } finally {
          await raf.close();
        }
        expect(await overCloudFile.length(), equals(overCloudBytes));

        // Spin up a minimal loopback WebSocket relay that completes auth handshake.
        final relayServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => relayServer.close(force: true));
        final relaySockets = <WebSocket>[];
        addTearDown(() async {
          for (final ws in relaySockets) {
            await ws.close();
          }
        });
        relayServer.listen((req) async {
          if (!WebSocketTransformer.isUpgradeRequest(req)) {
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
            return;
          }
          final ws = await WebSocketTransformer.upgrade(req);
          relaySockets.add(ws);
          ws.listen((raw) {
            final msg = jsonDecode(raw as String) as Map<String, dynamic>;
            if (msg['type'] == 'auth' && ws.readyState == WebSocket.open) {
              try {
                ws.add(jsonEncode({
                  'type': 'peers',
                  'peers': [
                    {
                      'deviceId': 'peer_cloud_target',
                      'deviceName': 'Remote-PC',
                      'platform': 'windows',
                    },
                  ],
                }));
              } catch (_) {
                // Socket closed during test teardown.
              }
            }
          });
        });

        final cipher = AesGcmPayloadCipher();
        final peerPubKey = await cipher.derivePublicKey(AppSettings.generateSigningSeed());
        final trustedPeer = TrustedPeer(
          deviceId: 'peer_cloud_target',
          publicKey: peerPubKey,
          displayName: 'Remote-PC',
        );
        final senderSettings = _makeSettings('QA-CloudSender').copyWith(
          relayUrl: 'ws://127.0.0.1:${relayServer.port}/ws',
          routePreference: TransferRoutePreference.cloudOnly,
          trustedPeers: {trustedPeer.deviceId: trustedPeer},
        );

        // 1) Verify TransferRouter rejects >200 MiB over Cloud Relay with clear Chinese hint.
        final router = TransferRouter(
          initialSettings: senderSettings,
          settingsStore: InMemorySettingsStore(senderSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: NoopPlatformBridge(
            defaultReceiveDirectory: '${tempDir.path}/rx',
          ),
          autoStart: false,
        );
        addTearDown(router.dispose);
        await router.initialize();

        // Wait for cloud WebSocket registration and peer presence to arrive.
        for (var i = 0; i < 40 && router.onlineTrustedPeers.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(router.cloudConnected, isTrue);
        expect(router.onlineTrustedPeers, isNotEmpty);

        final routerRes = await router.sendFile(overCloudFile);
        expect(routerRes.deliveredCount, equals(0));
        expect(routerRes.failedCount, equals(1));
        expect(routerRes.message, contains('云端中转单文件上限 200 MB'));

        // 2) Verify CloudRelayService.sendFileRelayWithAck directly rejects >200 MiB too.
        final prepared = await PreparedOutboundFile.prepare(
          file: overCloudFile,
          cipher: cipher,
        );
        expect(prepared.totalBytes, equals(overCloudBytes));

        final directCloud = CloudRelayService(
          cipher: cipher,
          inboundGuard: InboundTransferGuard(
            cipher: cipher,
            replayStore: InMemoryReplayStore(),
          ),
          onPeersUpdated: (_) {},
          onIncomingTransfer: (_, _) async {},
          onStatusChanged: (_, _) {},
        );
        addTearDown(directCloud.stop);
        await directCloud.start(senderSettings, settingsGeneration: 1);
        for (var i = 0; i < 40 && !directCloud.isConnected; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(directCloud.isConnected, isTrue);

        final directOutcome = await directCloud.sendFileRelayWithAck(
          settings: senderSettings,
          transferId: 'qa_over_200mb_001',
          preparedFile: prepared,
          targetDeviceId: trustedPeer.deviceId,
          expectedGeneration: 1,
        );
        expect(directOutcome, equals(CloudSendOutcome.failed));
      },
      timeout: const Timeout(Duration(seconds: 45)),
    );
  });

  group('QA Release Gate — 6. UX Power Pack & Desktop Keepalive (v0.4.8)', () {
    test(
      '6a. Desktop keepalive probe (probeIdleKnownLanPeersForTest) revives a real-LAN paired peer whose lanLastSeen became stale (>12s)',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('fota_qa_keepalive_');
        addTearDown(() => tempDir.delete(recursive: true));

        final pcSettings = _makeSettings('QA-DesktopPC');
        final phoneSettings = _makeSettings('QA-IdlePhone');

        final pc = TransferRouter(
          initialSettings: pcSettings,
          settingsStore: InMemorySettingsStore(pcSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: NoopPlatformBridge(
            defaultReceiveDirectory: '${tempDir.path}/pc_rx',
          ),
          autoStart: false,
        );
        final phone = TransferRouter(
          initialSettings: phoneSettings,
          settingsStore: InMemorySettingsStore(phoneSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: NoopPlatformBridge(
            defaultReceiveDirectory: '${tempDir.path}/phone_rx',
          ),
          autoStart: false,
        );
        addTearDown(pc.dispose);
        addTearDown(phone.dispose);

        await pc.initialize();
        await phone.initialize();

        await pc.pairWithCode(
          phone.activePairingCode!.code,
          extraDiscoveryPorts: [phone.lanDiscoveryBoundPort!],
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));

        final initialPeer = pc.peerById(phoneSettings.deviceId);
        expect(initialPeer, isNotNull);
        expect(initialPeer!.lanLastSeen, isNotNull);
        final initialSeen = initialPeer.lanLastSeen!;

        // Simulate Android zero-timer background silence > 12s stale threshold.
        await Future<void>.delayed(const Duration(seconds: 13));

        await pc.probeIdleKnownLanPeersForTest();

        final refreshedPeer = pc.peerById(phoneSettings.deviceId);
        expect(refreshedPeer, isNotNull);
        expect(refreshedPeer!.isLanReachable, isTrue);
        expect(refreshedPeer.lanLastSeen, isNotNull);
        expect(
          refreshedPeer.lanLastSeen!.difference(initialSeen).inSeconds,
          greaterThanOrEqualTo(12),
        );

        // Verify LAN transfer works seamlessly after keepalive revival.
        final res = await pc.sendText('Keepalive revived message');
        expect(res.deliveredCount, equals(1));
        expect(
          phone.history.any((r) => r.content == 'Keepalive revived message'),
          isTrue,
        );
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    testWidgets(
      '6b. Desktop Ctrl+V on HomePage stages multi-file ClipboardPayload into attachments; '
      'Shift+Enter does not send while Enter sends',
      (tester) async {
        late Directory tempDir;
        late TransferRouter pc;
        late TransferRouter phone;
        late NoopPlatformBridge pcBridge;
        late SharedFileAttachment att1;
        late SharedFileAttachment att2;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('fota_qa_home_keys_');
          final f1 = File('${tempDir.path}/paste_a.txt');
          final f2 = File('${tempDir.path}/paste_b.png');
          await f1.writeAsString('file A content');
          await f2.writeAsBytes(List<int>.filled(512, 0x89));
          att1 = SharedFileAttachment(
            path: f1.path,
            fileName: 'paste_a.txt',
            sizeBytes: await f1.length(),
            mimeType: 'text/plain',
          );
          att2 = SharedFileAttachment(
            path: f2.path,
            fileName: 'paste_b.png',
            sizeBytes: await f2.length(),
            mimeType: 'image/png',
          );

          final pcSettings = _makeSettings('QA-KeyPC');
          final phoneSettings = _makeSettings('QA-KeyPhone');
          pcBridge = NoopPlatformBridge(
            defaultReceiveDirectory: '${tempDir.path}/pc_rx',
          );

          pc = TransferRouter(
            initialSettings: pcSettings,
            settingsStore: InMemorySettingsStore(pcSettings),
            replayStore: InMemoryReplayStore(),
            platformBridge: pcBridge,
            autoStart: false,
          );
          phone = TransferRouter(
            initialSettings: phoneSettings,
            settingsStore: InMemorySettingsStore(phoneSettings),
            replayStore: InMemoryReplayStore(),
            platformBridge: NoopPlatformBridge(
              defaultReceiveDirectory: '${tempDir.path}/phone_rx',
            ),
            autoStart: false,
          );

          await pc.initialize();
          await phone.initialize();
          await pc.pairWithCode(
            phone.activePairingCode!.code,
            extraDiscoveryPorts: [phone.lanDiscoveryBoundPort!],
          );
          await Future<void>.delayed(const Duration(milliseconds: 120));
        });

        addTearDown(() async {
          await tester.runAsync(() async {
            pc.dispose();
            phone.dispose();
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: HomePage(
                router: pc,
                showDesktopOptionsOverride: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1) Ctrl+V stages multi-file ClipboardPayload into HomePage attachments.
        pcBridge.nextMaterializedClipboardPayload = ClipboardPayload(
          file: att1,
          files: [att1, att2],
        );
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();

        expect(find.text('paste_a.txt 等 2 个文件'), findsOneWidget);
        expect(find.text('发送文件 (2)'), findsOneWidget);

        // 2) Focus text composer, type text, press Shift+Enter -> must NOT send!
        final composer = find.byKey(const ValueKey('composer_text_field'));
        await tester.tap(composer);
        await tester.pumpAndSettle();
        await tester.enterText(composer, 'Hello via Enter');
        await tester.pumpAndSettle();

        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 150)),
        );
        await tester.pumpAndSettle();

        expect(
          phone.history.any((r) => r.content == 'Hello via Enter'),
          isFalse,
          reason: 'Shift+Enter must NOT trigger send',
        );

        // 3) Press plain Enter with text + staged pasted files -> hands off both
        // to pendingTargetSelections (unified target picker) and clears composer!
        final tf = tester.widget<TextField>(composer);
        expect(tf.focusNode?.hasFocus, isTrue, reason: 'composer must have focus');
        expect(tf.controller?.text, equals('Hello via Enter'));
        expect(
          tf.controller?.value.isComposingRangeValid,
          isFalse,
          reason: 'composing range should be invalid after enterText',
        );
        expect(HardwareKeyboard.instance.isShiftPressed, isFalse);
        expect(HardwareKeyboard.instance.isControlPressed, isFalse);

        await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pumpAndSettle();

        expect(
          tf.controller?.text,
          isEmpty,
          reason: 'Enter should have triggered _sendPrimaryAction() and cleared composer',
        );
        expect(pc.pendingTargetSelections.length, equals(2));
        expect(
          pc.pendingTargetSelections.any((s) => s.text == 'Hello via Enter'),
          isTrue,
        );
        expect(
          pc.pendingTargetSelections.any(
            (s) =>
                s.files.map((f) => f.fileName).toList().join(',') ==
                'paste_a.txt,paste_b.png',
          ),
          isTrue,
        );

        // 4) Text-only Shift+Enter does NOT send, while plain Enter dispatches!
        await tester.enterText(composer, 'Direct Enter Send');
        await tester.pumpAndSettle();

        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 80)),
        );
        await tester.pumpAndSettle();
        expect(
          pc.pendingTargetSelections.any((s) => s.text == 'Direct Enter Send'),
          isFalse,
        );
        expect(
          phone.history.any((r) => r.content == 'Direct Enter Send'),
          isFalse,
        );

        await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 80)),
        );
        await tester.pumpAndSettle();
        expect(
          pc.pendingTargetSelections.any((s) => s.text == 'Direct Enter Send') ||
              phone.history.any((r) => r.content == 'Direct Enter Send'),
          isTrue,
        );
      },
    );

    testWidgets(
      '6c. Desktop Ctrl+V and drag-and-drop (sharedFilesBatchStream) on PeerTransferPage '
      'deliver directly to the locked peer without opening the target picker',
      (tester) async {
        late Directory tempDir;
        late TransferRouter pc;
        late TransferRouter phone1;
        late TransferRouter phone2;
        late NoopPlatformBridge pcBridge;
        late AppSettings phone1Settings;
        late SharedFileAttachment pastedAtt;
        late SharedFileAttachment droppedAtt;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('fota_qa_peer_drop_');
          final pastedFile = File('${tempDir.path}/pasted_locked.txt');
          final droppedFile = File('${tempDir.path}/dropped_locked.pdf');
          await pastedFile.writeAsString('pasted to phone1 only');
          await droppedFile.writeAsBytes(List<int>.filled(1024, 0x55));

          pastedAtt = SharedFileAttachment(
            path: pastedFile.path,
            fileName: 'pasted_locked.txt',
            sizeBytes: await pastedFile.length(),
            mimeType: 'text/plain',
          );
          droppedAtt = SharedFileAttachment(
            path: droppedFile.path,
            fileName: 'dropped_locked.pdf',
            sizeBytes: await droppedFile.length(),
            mimeType: 'application/pdf',
          );

          final pcSettings = _makeSettings('QA-PeerDropPC');
          phone1Settings = _makeSettings('QA-LockedPhone1');
          final phone2Settings = _makeSettings('QA-OtherPhone2');

          pcBridge = NoopPlatformBridge(
            defaultReceiveDirectory: '${tempDir.path}/pc_rx',
          );

          pc = TransferRouter(
            initialSettings: pcSettings,
            settingsStore: InMemorySettingsStore(pcSettings),
            replayStore: InMemoryReplayStore(),
            platformBridge: pcBridge,
            autoStart: false,
          );
          phone1 = TransferRouter(
            initialSettings: phone1Settings,
            settingsStore: InMemorySettingsStore(phone1Settings),
            replayStore: InMemoryReplayStore(),
            platformBridge: NoopPlatformBridge(
              defaultReceiveDirectory: '${tempDir.path}/p1_rx',
            ),
            autoStart: false,
          );
          phone2 = TransferRouter(
            initialSettings: phone2Settings,
            settingsStore: InMemorySettingsStore(phone2Settings),
            replayStore: InMemoryReplayStore(),
            platformBridge: NoopPlatformBridge(
              defaultReceiveDirectory: '${tempDir.path}/p2_rx',
            ),
            autoStart: false,
          );

          await pc.initialize();
          await phone1.initialize();
          await phone2.initialize();

          // Pair PC with TWO peers so target ambiguity would normally trigger picker!
          await pc.pairWithCode(
            phone1.activePairingCode!.code,
            extraDiscoveryPorts: [phone1.lanDiscoveryBoundPort!],
          );
          await Future<void>.delayed(const Duration(milliseconds: 120));
          await pc.pairWithCode(
            phone2.activePairingCode!.code,
            extraDiscoveryPorts: [phone2.lanDiscoveryBoundPort!],
          );
          await Future<void>.delayed(const Duration(milliseconds: 120));
        });

        var routersDisposed = false;
        void disposeRouters() {
          if (routersDisposed) return;
          routersDisposed = true;
          pc.dispose();
          phone1.dispose();
          phone2.dispose();
        }

        addTearDown(() async {
          await tester.runAsync(() async {
            disposeRouters();
            await Future<void>.delayed(const Duration(milliseconds: 80));
            if (await tempDir.exists()) {
              try {
                await tempDir.delete(recursive: true);
              } on FileSystemException {
                // Windows may briefly retain a file handle during teardown.
              }
            }
          });
        });

        await tester.pumpWidget(
          MaterialApp(
            home: PeerTransferPage(
              router: pc,
              peerDeviceId: phone1Settings.deviceId,
              showDesktopOptionsOverride: true,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1) Ctrl+V on PeerTransferPage sends directly to locked phone1 only.
        pcBridge.nextMaterializedClipboardPayload = ClipboardPayload(
          file: pastedAtt,
          files: [pastedAtt],
        );
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 100)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (phone1.history.any((r) => r.fileName == 'pasted_locked.txt')) {
            break;
          }
        }

        expect(
          phone1.history.any((r) => r.fileName == 'pasted_locked.txt'),
          isTrue,
        );
        expect(
          phone2.history.any((r) => r.fileName == 'pasted_locked.txt'),
          isFalse,
        );

        // 2) Drag-and-drop (sharedFilesBatchStream) sends directly to locked phone1
        // without opening the target picker!
        pcBridge.pushSharedFilesForTest([droppedAtt]);
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 100)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (phone1.history.any((r) => r.fileName == 'dropped_locked.pdf')) {
            break;
          }
        }

        expect(pc.activeTargetSelection, isNull);
        expect(
          phone1.history.any((r) => r.fileName == 'dropped_locked.pdf'),
          isTrue,
        );
        expect(
          phone2.history.any((r) => r.fileName == 'dropped_locked.pdf'),
          isFalse,
        );

        // Unmount widget and dispose routers before postTest checks !timersPending
        // (Windows desktop keepalive timer & 6s peer link reset timers).
        await tester.pumpWidget(const SizedBox.shrink());
        disposeRouters();
        await tester.pump(const Duration(seconds: 7));
      },
    );

    testWidgets(
      '6d. Tapping a received file bubble (peer_bubble_<id>) on PeerTransferPage triggers exportOrRevealReceivedFile',
      (tester) async {
        late Directory tempDir;
        late TransferRouter phone;
        late TransferRouter pc;
        late NoopPlatformBridge pcBridge;
        late AppSettings phoneSettings;
        late TransferRecord receivedRecord;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('fota_qa_bubble_tap_');
          final srcFile = File('${tempDir.path}/bubble_doc.pdf');
          await srcFile.writeAsBytes(List<int>.filled(1024, 0x33));

          phoneSettings = _makeSettings('QA-BubblePhone');
          final pcSettings = _makeSettings('QA-BubblePC');
          pcBridge = NoopPlatformBridge(
            defaultReceiveDirectory: '${tempDir.path}/pc_rx',
          );

          phone = TransferRouter(
            initialSettings: phoneSettings,
            settingsStore: InMemorySettingsStore(phoneSettings),
            replayStore: InMemoryReplayStore(),
            platformBridge: NoopPlatformBridge(
              defaultReceiveDirectory: '${tempDir.path}/phone_rx',
            ),
            autoStart: false,
          );
          pc = TransferRouter(
            initialSettings: pcSettings,
            settingsStore: InMemorySettingsStore(pcSettings),
            replayStore: InMemoryReplayStore(),
            platformBridge: pcBridge,
            autoStart: false,
          );

          await phone.initialize();
          await pc.initialize();

          await phone.pairWithCode(
            pc.activePairingCode!.code,
            extraDiscoveryPorts: [pc.lanDiscoveryBoundPort!],
          );
          await Future<void>.delayed(const Duration(milliseconds: 120));

          final res = await phone.sendFile(srcFile);
          expect(res.deliveredCount, equals(1));
          receivedRecord = pc.history.firstWhere(
            (r) =>
                r.direction == TransferDirection.received &&
                r.fileName == 'bubble_doc.pdf',
          );
          expect(receivedRecord.savedPath, isNotNull);
        });

        addTearDown(() async {
          await tester.runAsync(() async {
            phone.dispose();
            pc.dispose();
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        await tester.pumpWidget(
          MaterialApp(
            home: PeerTransferPage(
              router: pc,
              peerDeviceId: phoneSettings.deviceId,
              showDesktopOptionsOverride: true,
            ),
          ),
        );
        await tester.pumpAndSettle();

        final bubbleFinder =
            find.byKey(ValueKey('peer_bubble_${receivedRecord.id}'));
        expect(bubbleFinder, findsOneWidget);

        await tester.tap(bubbleFinder);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pumpAndSettle();

        expect(pcBridge.lastExportedSourcePath, equals(receivedRecord.savedPath));
      },
    );
  });

  group('QA Release Gate — 7. Zero-Knowledge Cloud Relay Metadata Encryption (v0.4.9)', () {
    test(
      '7a. Zero-Knowledge Wire Inspection: multi-chunk file (300 KiB secret_contract_2026.pdf) '
      'and secret text over Cloud Relay emit ONLY sealed_v1 frames with ZERO plaintext leaks, '
      '< 1 MiB frame size, and byte-exact delivery',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('fota_qa_zk_wire_');
        addTearDown(() => tempDir.delete(recursive: true));

        // 300 KiB multi-chunk PDF (2 chunks of 256 KiB + 44 KiB).
        final secretFileBytes = List<int>.generate(300 * 1024, (i) => (i * 29 + 11) & 0xff);
        final secretFile = File('${tempDir.path}/secret_contract_2026.pdf');
        await secretFile.writeAsBytes(secretFileBytes);
        const secretText = 'TOP_SECRET_MERGER_CODE_998877';

        final cipher = AesGcmPayloadCipher();
        final fileSha256 = await cipher.computeStreamSha256(secretFile.openRead());

        // Loopback WebSocket relay that records EVERY raw wire string without knowing pairKey.
        final recordedRelayFrames = <String>[];
        final socketsByDevice = <String, WebSocket>{};
        final relayServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => relayServer.close(force: true));
        addTearDown(() async {
          for (final ws in socketsByDevice.values.toList()) {
            await ws.close();
          }
        });

        void broadcastPeers() {
          final peerList = socketsByDevice.keys
              .map((id) => {
                    'deviceId': id,
                    'deviceName': id,
                    'platform': 'windows',
                  })
              .toList();
          final frame = jsonEncode({'type': 'peers', 'peers': peerList});
          for (final ws in socketsByDevice.values) {
            if (ws.readyState == WebSocket.open) {
              try {
                ws.add(frame);
              } catch (_) {}
            }
          }
        }

        relayServer.listen((req) async {
          if (!WebSocketTransformer.isUpgradeRequest(req)) {
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
            return;
          }
          final ws = await WebSocketTransformer.upgrade(req);
          String? boundDeviceId;
          ws.listen(
            (raw) {
              final rawStr = raw as String;
              final msg = jsonDecode(rawStr) as Map<String, dynamic>;
              if (msg['type'] == 'auth') {
                boundDeviceId = msg['deviceId'] as String?;
                if (boundDeviceId != null) {
                  socketsByDevice[boundDeviceId!] = ws;
                  broadcastPeers();
                }
              } else if (msg['type'] == 'relay') {
                recordedRelayFrames.add(rawStr);
                final targetId = msg['targetDeviceId'] as String?;
                final targetWs = targetId != null ? socketsByDevice[targetId] : null;
                if (targetWs != null && targetWs.readyState == WebSocket.open) {
                  try {
                    targetWs.add(jsonEncode({
                      'type': 'relay',
                      'protocolVersion': msg['protocolVersion'],
                      'roomId': msg['roomId'],
                      'fromDeviceId': boundDeviceId,
                      'payload': msg['payload'],
                    }));
                  } catch (_) {}
                }
              }
            },
            onDone: () {
              if (boundDeviceId != null) {
                socketsByDevice.remove(boundDeviceId);
              }
            },
          );
        });

        final sharedRoomId = AppSettings.generateRoomId();
        final sharedPairKey = AppSettings.generatePairKey();
        final relayUrl = 'ws://127.0.0.1:${relayServer.port}/ws';

        final senderBase = _makeSettings('QA-ZKSender');
        final receiverBase = _makeSettings('QA-ZKReceiver');
        final senderPub = await cipher.derivePublicKey(senderBase.deviceSigningSeed);
        final receiverPub = await cipher.derivePublicKey(receiverBase.deviceSigningSeed);

        final senderSettings = senderBase.copyWith(
          roomId: sharedRoomId,
          pairKey: sharedPairKey,
          relayUrl: relayUrl,
          routePreference: TransferRoutePreference.cloudOnly,
          trustedPeers: {
            receiverBase.deviceId: TrustedPeer(
              deviceId: receiverBase.deviceId,
              publicKey: receiverPub,
              displayName: receiverBase.deviceName,
            ),
          },
        );
        final receiverSettings = receiverBase.copyWith(
          roomId: sharedRoomId,
          pairKey: sharedPairKey,
          relayUrl: relayUrl,
          routePreference: TransferRoutePreference.cloudOnly,
          trustedPeers: {
            senderBase.deviceId: TrustedPeer(
              deviceId: senderBase.deviceId,
              publicKey: senderPub,
              displayName: senderBase.deviceName,
            ),
          },
        );

        final sender = TransferRouter(
          initialSettings: senderSettings,
          settingsStore: InMemorySettingsStore(senderSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: NoopPlatformBridge(
            defaultReceiveDirectory: '${tempDir.path}/sender_rx',
          ),
          autoStart: false,
        );
        final receiver = TransferRouter(
          initialSettings: receiverSettings,
          settingsStore: InMemorySettingsStore(receiverSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: NoopPlatformBridge(
            defaultReceiveDirectory: '${tempDir.path}/receiver_rx',
          ),
          autoStart: false,
        );
        addTearDown(sender.dispose);
        addTearDown(receiver.dispose);

        await sender.initialize();
        await receiver.initialize();

        for (var i = 0; i < 60 && (sender.onlineTrustedPeers.isEmpty || receiver.onlineTrustedPeers.isEmpty); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(sender.cloudConnected, isTrue);
        expect(receiver.cloudConnected, isTrue);

        // Send secret text + 300 KiB multi-chunk PDF over Cloud Relay.
        final textRes = await sender.sendText(secretText);
        expect(textRes.deliveredCount, equals(1));
        final fileRes = await sender.sendFile(secretFile);
        expect(fileRes.deliveredCount, equals(1));

        // Verify byte-exact delivery on receiver.
        expect(
          receiver.history.any(
            (r) => r.kind == TransferKind.text && r.content == secretText,
          ),
          isTrue,
        );
        final rxFileRecord = receiver.history.firstWhere(
          (r) => r.kind == TransferKind.file && r.fileName == 'secret_contract_2026.pdf',
        );
        expect(rxFileRecord.savedPath, isNotNull);
        final savedBytes = await File(rxFileRecord.savedPath!).readAsBytes();
        expect(savedBytes, equals(secretFileBytes));

        // Zero-Knowledge Wire Inspection: EVERY relay frame (text, ack, 2 file chunks, 2 file_acks)
        // must be sealed_v1, contain ONLY {frameKind, envelope}, leak ZERO plaintext metadata,
        // and fit well under Go relay-server's 1 MiB MaxMessageBytes!
        expect(recordedRelayFrames.length, greaterThanOrEqualTo(6));
        for (final rawWire in recordedRelayFrames) {
          expect(
            utf8.encode(rawWire).length,
            lessThan(ProtocolConstants.maxWsPayloadBytes),
            reason: 'Sealed frame must stay below 1 MiB MaxMessageBytes',
          );
          final parsed = jsonDecode(rawWire) as Map<String, dynamic>;
          final payload = parsed['payload'] as Map<String, dynamic>;
          expect(payload['frameKind'], equals('sealed_v1'));
          expect(payload.keys.toSet(), equals({'frameKind', 'envelope'}));

          for (final forbidden in const [
            'secret_contract_2026.pdf',
            'application/pdf',
            'fileSha256',
            'file_chunk',
            'file_ack',
            secretText,
          ]) {
            expect(
              rawWire.contains(forbidden),
              isFalse,
              reason: 'Wire frame leaked forbidden plaintext "$forbidden"',
            );
          }
          expect(
            rawWire.contains(fileSha256),
            isFalse,
            reason: 'Wire frame leaked file SHA-256 digest',
          );
        }
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    test(
      '7b. AAD Binding & Malicious Relay Tamper Rejection: unsealCloudPayload rejects tampered '
      'ciphertext/mac and mismatched roomId/senderId/recipientId, and CloudRelayService drops '
      'relay-tampered sealed_v1 frames',
      () async {
        final cipher = AesGcmPayloadCipher();
        final pairKey = AppSettings.generatePairKey();
        final roomId = AppSettings.generateRoomId();
        const senderId = 'dev_sender_001';
        const recipientId = 'dev_recipient_002';

        final envelope = await cipher.sealCloudPayload(
          payload: const {
            'frameKind': 'transfer',
            'fileName': 'confidential.docx',
          },
          pairKey: pairKey,
          roomId: roomId,
          senderId: senderId,
          recipientId: recipientId,
        );

        // Sanity: valid parameters unseal cleanly.
        final ok = await cipher.unsealCloudPayload(
          envelope: envelope,
          pairKey: pairKey,
          roomId: roomId,
          senderId: senderId,
          recipientId: recipientId,
        );
        expect(ok['fileName'], equals('confidential.docx'));

        // 1) Tampered ciphertext must throw CipherAuthenticationException.
        final ctBytes = base64Decode(envelope.ciphertext);
        ctBytes[0] ^= 0xff;
        await expectLater(
          cipher.unsealCloudPayload(
            envelope: EncryptedEnvelope(
              nonce: envelope.nonce,
              ciphertext: base64Encode(ctBytes),
              mac: envelope.mac,
            ),
            pairKey: pairKey,
            roomId: roomId,
            senderId: senderId,
            recipientId: recipientId,
          ),
          throwsA(isA<CipherAuthenticationException>()),
        );

        // 2) Tampered MAC must throw CipherAuthenticationException.
        final macBytes = base64Decode(envelope.mac);
        macBytes[0] ^= 0x01;
        await expectLater(
          cipher.unsealCloudPayload(
            envelope: EncryptedEnvelope(
              nonce: envelope.nonce,
              ciphertext: envelope.ciphertext,
              mac: base64Encode(macBytes),
            ),
            pairKey: pairKey,
            roomId: roomId,
            senderId: senderId,
            recipientId: recipientId,
          ),
          throwsA(isA<CipherAuthenticationException>()),
        );

        // 3) Mismatched roomId, senderId, or recipientId (AAD binding) must throw!
        await expectLater(
          cipher.unsealCloudPayload(
            envelope: envelope,
            pairKey: pairKey,
            roomId: AppSettings.generateRoomId(),
            senderId: senderId,
            recipientId: recipientId,
          ),
          throwsA(isA<CipherAuthenticationException>()),
        );
        await expectLater(
          cipher.unsealCloudPayload(
            envelope: envelope,
            pairKey: pairKey,
            roomId: roomId,
            senderId: 'dev_spoofed_999',
            recipientId: recipientId,
          ),
          throwsA(isA<CipherAuthenticationException>()),
        );
        await expectLater(
          cipher.unsealCloudPayload(
            envelope: envelope,
            pairKey: pairKey,
            roomId: roomId,
            senderId: senderId,
            recipientId: 'dev_wrong_target_888',
          ),
          throwsA(isA<CipherAuthenticationException>()),
        );

        // 4) End-to-end malicious relay tamper test: relay flips a bit in sealed_v1
        // ciphertext before forwarding -> CloudRelayService MUST silently drop it!
        final receivedTransfers = <TransferRecord>[];
        final relayServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => relayServer.close(force: true));
        final sockets = <WebSocket>[];
        addTearDown(() async {
          for (final ws in sockets) {
            await ws.close();
          }
        });

        final senderSeed = AppSettings.generateSigningSeed();
        final senderPub = await cipher.derivePublicKey(senderSeed);
        final receiverSettings = _makeSettings('QA-TamperRx').copyWith(
          roomId: roomId,
          pairKey: pairKey,
          relayUrl: 'ws://127.0.0.1:${relayServer.port}/ws',
          trustedPeers: {
            senderId: TrustedPeer(
              deviceId: senderId,
              publicKey: senderPub,
              displayName: 'Trusted-Sender',
            ),
          },
        );

        final tamperedEnvelope = EncryptedEnvelope(
          nonce: envelope.nonce,
          ciphertext: base64Encode(ctBytes), // bit-flipped
          mac: envelope.mac,
        );

        final tamperedDelivered = Completer<void>();
        relayServer.listen((req) async {
          if (!WebSocketTransformer.isUpgradeRequest(req)) {
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
            return;
          }
          final ws = await WebSocketTransformer.upgrade(req);
          sockets.add(ws);
          ws.listen((raw) {
            final msg = jsonDecode(raw as String) as Map<String, dynamic>;
            if (msg['type'] == 'auth' && ws.readyState == WebSocket.open) {
              try {
                ws.add(jsonEncode({
                  'type': 'peers',
                  'peers': [
                    {
                      'deviceId': senderId,
                      'deviceName': 'Trusted-Sender',
                      'platform': 'windows',
                    },
                  ],
                }));
                ws.add(jsonEncode({
                  'type': 'relay',
                  'protocolVersion': ProtocolConstants.protocolVersion,
                  'roomId': roomId,
                  'fromDeviceId': senderId,
                  'payload': {
                    'frameKind': 'sealed_v1',
                    'envelope': tamperedEnvelope.toJson(),
                  },
                }));
                if (!tamperedDelivered.isCompleted) {
                  tamperedDelivered.complete();
                }
              } catch (_) {}
            }
          });
        });

        final cloud = CloudRelayService(
          cipher: cipher,
          inboundGuard: InboundTransferGuard(
            cipher: cipher,
            replayStore: InMemoryReplayStore(),
          ),
          onPeersUpdated: (_) {},
          onIncomingTransfer: (record, _) async => receivedTransfers.add(record),
          onStatusChanged: (_, _) {},
        );
        addTearDown(cloud.stop);
        await cloud.start(receiverSettings, settingsGeneration: 1);
        await tamperedDelivered.future.timeout(const Duration(seconds: 5));
        await Future<void>.delayed(const Duration(milliseconds: 200));

        expect(receivedTransfers, isEmpty);
      },
    );
  });

  group('QA Release Gate — 12. v0.4.12 P0 Audit Fix Pack Regressions', () {
    test(
      '12a. MethodChannelPlatformBridge.readClipboardPayload parses both '
      'legacy (fileName/sizeBytes) files list and current (name/size) file map',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        const channel = MethodChannel('com.fota.fota_app/test_v0412_clip');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

        Map<String, Object?>? nextNativeResponse;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'readClipboardPayload') {
            return nextNativeResponse;
          }
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        final bridge = MethodChannelPlatformBridge(
          channel: channel,
          isWindowsOverride: true,
          isAndroidOverride: false,
        );
        addTearDown(bridge.dispose);

        // Legacy Windows CF_HDROP payload using fileName/sizeBytes keys
        nextNativeResponse = <String, Object?>{
          'type': 'files',
          'files': <Map<String, Object?>>[
            <String, Object?>{
              'path': r'C:\Users\demo\Desktop\clip1.mp4',
              'fileName': 'clip1.mp4',
              'sizeBytes': 4096,
            },
            <String, Object?>{
              'path': r'C:\Users\demo\Desktop\photo2.heic',
              'fileName': 'photo2.heic',
              'sizeBytes': 8192,
            },
          ],
        };
        final multiPayload = await bridge.readClipboardPayload();
        expect(multiPayload, isNotNull);
        expect(multiPayload!.hasFile, isTrue);
        expect(multiPayload.allFiles.length, equals(2));
        expect(multiPayload.allFiles[0].fileName, equals('clip1.mp4'));
        expect(multiPayload.allFiles[0].sizeBytes, equals(4096));
        expect(multiPayload.allFiles[0].mimeType, equals('video/mp4'));
        expect(multiPayload.allFiles[1].fileName, equals('photo2.heic'));
        expect(multiPayload.allFiles[1].sizeBytes, equals(8192));
        expect(multiPayload.allFiles[1].mimeType, equals('image/heic'));

        // Current single-file screenshot payload using name/size keys
        nextNativeResponse = <String, Object?>{
          'type': 'file',
          'path': r'C:\Temp\fota_clip_read\screenshot_123.png',
          'name': 'screenshot_123.png',
          'size': 2048,
          'mimeType': 'image/png',
        };
        final singlePayload = await bridge.readClipboardPayload();
        expect(singlePayload, isNotNull);
        expect(singlePayload!.hasFile, isTrue);
        expect(singlePayload.allFiles.length, equals(1));
        expect(singlePayload.file!.fileName, equals('screenshot_123.png'));
        expect(singlePayload.file!.sizeBytes, equals(2048));
        expect(singlePayload.file!.mimeType, equals('image/png'));
      },
    );

    test(
      '12b. AccountService.requestCode rejects non-JSON HTTP 200 body from misconfigured proxy',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        server.listen((req) async {
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.text
            ..write('FOTA Encrypted Relay Active');
          await req.response.close();
        });

        final service = AccountService();
        await expectLater(
          () => service.requestCode(
            relayUrl: 'ws://127.0.0.1:${server.port}/ws',
            email: 'tester@example.com',
          ),
          throwsA(isA<AccountServiceException>()),
        );
      },
    );
  });
}
