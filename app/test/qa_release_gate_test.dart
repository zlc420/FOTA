import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fota_app/core/config/app_config.dart';
import 'package:fota_app/core/crypto/payload_cipher.dart';
import 'package:fota_app/core/models/models.dart';
import 'package:fota_app/core/platform/platform_bridge.dart';
import 'package:fota_app/core/storage/replay_store.dart';
import 'package:fota_app/core/storage/settings_store.dart';
import 'package:fota_app/services/cloud_relay/cloud_relay_service.dart';
import 'package:fota_app/services/file_transfer/file_transfer_manager.dart';
import 'package:fota_app/services/router/inbound_guard.dart';
import 'package:fota_app/services/router/transfer_router.dart';
import 'package:fota_app/ui/pages/history_page.dart';
import 'package:fota_app/ui/pages/home_page.dart';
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

        // Step 4: Unpair C on A -> A rotates (roomId, pairKey), clears active pairing code,
        // and C can NO LONGER send to A!
        final oldPairingCode = a.activePairingCode?.code;
        await a.unpairPeer(cSettings.deviceId);
        await Future<void>.delayed(const Duration(milliseconds: 150));

        expect(a.settings.roomId, isNot(equals(origRoomId)));
        expect(a.settings.pairKey, isNot(equals(origPairKey)));
        expect(a.settings.trustedPeers, isEmpty);
        if (oldPairingCode != null) {
          expect(a.activePairingCode?.code, isNot(equals(oldPairingCode)));
        }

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
}
