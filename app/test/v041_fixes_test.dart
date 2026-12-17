import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fota_app/core/config/app_config.dart';
import 'package:fota_app/core/models/models.dart';
import 'package:fota_app/core/platform/platform_bridge.dart';
import 'package:fota_app/core/storage/replay_store.dart';
import 'package:fota_app/core/storage/settings_store.dart';
import 'package:fota_app/services/router/transfer_router.dart';
import 'package:fota_app/ui/pages/history_page.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  final savedOverrides = HttpOverrides.current;

  setUp(() {
    HttpOverrides.global = null;
  });

  tearDown(() {
    HttpOverrides.global = savedOverrides;
  });

  group('v0.4.1 real-device fixes', () {
    test('Fix 2: PC clipboard auto-sync retries transient lock contention and delivers to paired peer', () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_v041_clip_');
      addTearDown(() => tempDir.delete(recursive: true));

      final pc1Settings = AppSettings(
        deviceId: AppSettings.generateDeviceId(),
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'PC-One',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: '',
        discoveryPort: 0,
        httpPort: 0,
      );
      final pc2Settings = AppSettings(
        deviceId: AppSettings.generateDeviceId(),
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'PC-Two',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: '',
        discoveryPort: 0,
        httpPort: 0,
      );

      var readAttempts = 0;
      String? currentClip;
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
        clipboardReader: () async {
          readAttempts++;
          // Simulate Windows OpenClipboard lock contention on first attempt:
          if (readAttempts == 1) return null;
          return currentClip;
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
        clipboardWriter: (_) async {},
        autoStart: false,
      );
      addTearDown(pc1.dispose);
      addTearDown(pc2.dispose);

      await pc1.initialize();
      await pc2.initialize();

      final code = pc2.activePairingCode!.code;
      await pc1.pairWithCode(
        code,
        extraDiscoveryPorts: [pc2.lanDiscoveryBoundPort!],
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));

      readAttempts = 0;
      currentClip = 'PC1 自动同步到 PC2 的剪贴板内容';
      pc1Bridge.triggerClipboardCheckForTest();
      await Future<void>.delayed(const Duration(milliseconds: 350));

      expect(readAttempts, greaterThanOrEqualTo(2));
      expect(
        pc2.history.any((r) => r.content == 'PC1 自动同步到 PC2 的剪贴板内容'),
        isTrue,
      );
    });

    testWidgets('Fix 4: HistoryPage merges received file record and disk file into 1 row without duplicates', (tester) async {
      late Directory tempDir;
      late TransferRouter sender;
      late TransferRouter phone;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('fota_v041_hist_');
        final senderSettings = AppSettings(
          deviceId: AppSettings.generateDeviceId(),
          deviceSecret: AppSettings.generateDeviceSecret(),
          deviceSigningSeed: AppSettings.generateSigningSeed(),
          deviceName: 'Office-PC',
          roomId: AppSettings.generateRoomId(),
          pairKey: AppSettings.generatePairKey(),
          relayUrl: '',
          discoveryPort: 0,
          httpPort: 0,
        );
        final phoneSettings = AppSettings(
          deviceId: AppSettings.generateDeviceId(),
          deviceSecret: AppSettings.generateDeviceSecret(),
          deviceSigningSeed: AppSettings.generateSigningSeed(),
          deviceName: 'Honor-7',
          roomId: AppSettings.generateRoomId(),
          pairKey: AppSettings.generatePairKey(),
          relayUrl: '',
          discoveryPort: 0,
          httpPort: 0,
        );

        final srcFile = File('${tempDir.path}/IMG_001.jpg');
        await srcFile.writeAsBytes(List<int>.filled(2048, 0x42));

        final senderBridge = NoopPlatformBridge(
          defaultReceiveDirectory: '${tempDir.path}/sender_rx',
        );
        final phoneBridge = NoopPlatformBridge(
          defaultReceiveDirectory: '${tempDir.path}/phone_rx',
          initialReceivedFiles: [
            ReceivedDiskFile(
              fileName: 'IMG_001.jpg',
              filePath:
                  '/data/data/com.fota.fota_app/no_backup/received_files/IMG_001.jpg',
              sizeBytes: 2048,
              modifiedAt: DateTime(2026, 12, 15, 10, 0),
              mimeType: 'image/jpeg',
            ),
          ],
        );

        sender = TransferRouter(
          initialSettings: senderSettings,
          settingsStore: InMemorySettingsStore(senderSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: senderBridge,
          autoStart: false,
        );
        phone = TransferRouter(
          initialSettings: phoneSettings,
          settingsStore: InMemorySettingsStore(phoneSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: phoneBridge,
          autoStart: false,
        );

        await sender.initialize();
        await phone.initialize();

        final code = phone.activePairingCode!.code;
        await sender.pairWithCode(
          code,
          extraDiscoveryPorts: [phone.lanDiscoveryBoundPort!],
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));

        final res = await sender.sendFile(srcFile);
        expect(res.deliveredCount, equals(1));
        await phone.refreshReceivedFiles();
      });

      addTearDown(() async {
        await tester.runAsync(() async {
          sender.dispose();
          phone.dispose();
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HistoryPage(router: phone, isAndroidOverride: true),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // MUST merge into exactly 1 row, not 2 duplicate entries!
      expect(find.text('传送记录 (1)'), findsOneWidget);
      expect(find.textContaining('IMG_001.jpg'), findsOneWidget);
    });

    test('Fix 1b (v0.4.3): Already-paired joiner (Phone) pairing a fresh 3rd host (PC2) keeps PC1 connected and allows full 3-way mesh', () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_v043_mesh_');
      addTearDown(() => tempDir.delete(recursive: true));

      AppSettings makeSettings(String name) => AppSettings(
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

      final phoneSettings = makeSettings('Honor-Phone');
      final pc1Settings = makeSettings('Office-PC1');
      final pc2Settings = makeSettings('Home-PC2');

      final phone = TransferRouter(
        initialSettings: phoneSettings,
        settingsStore: InMemorySettingsStore(phoneSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: '${tempDir.path}/phone_rx',
        ),
        autoStart: false,
      );
      final pc1 = TransferRouter(
        initialSettings: pc1Settings,
        settingsStore: InMemorySettingsStore(pc1Settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: '${tempDir.path}/pc1_rx',
        ),
        autoStart: false,
      );
      final pc2 = TransferRouter(
        initialSettings: pc2Settings,
        settingsStore: InMemorySettingsStore(pc2Settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: '${tempDir.path}/pc2_rx',
        ),
        autoStart: false,
      );
      addTearDown(phone.dispose);
      addTearDown(pc1.dispose);
      addTearDown(pc2.dispose);

      await phone.initialize();
      await pc1.initialize();
      await pc2.initialize();

      // Step 1: Phone (joiner) types PC1 (host)'s 8-digit code:
      await phone.pairWithCode(
        pc1.activePairingCode!.code,
        extraDiscoveryPorts: [pc1.lanDiscoveryBoundPort!],
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));
      final originalRoomId = phone.settings.roomId;
      final originalPairKey = phone.settings.pairKey;

      // Step 2: Phone (joiner, already paired with PC1!) types fresh PC2 (host)'s code:
      await phone.pairWithCode(
        pc2.activePairingCode!.code,
        extraDiscoveryPorts: [pc2.lanDiscoveryBoundPort!],
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));

      // All 3 devices MUST share the original roomId/pairKey, and Phone MUST keep both PC1 and PC2:
      expect(phone.settings.roomId, equals(originalRoomId));
      expect(phone.settings.pairKey, equals(originalPairKey));
      expect(pc2.settings.roomId, equals(originalRoomId));
      expect(pc2.settings.pairKey, equals(originalPairKey));
      expect(
        phone.settings.trustedPeers.keys,
        containsAll([pc1Settings.deviceId, pc2Settings.deviceId]),
      );

      // PC1 <-> Phone MUST STILL WORK (PC1 was NOT kicked off!):
      final pc1ToPhone = await pc1.sendText('PC1 依然在线发给手机');
      expect(pc1ToPhone.deliveredCount, equals(1));
      expect(phone.history.first.content, equals('PC1 依然在线发给手机'));

      // PC2 <-> Phone MUST ALSO WORK:
      final pc2ToPhone = await pc2.sendText('PC2 新加入发给手机');
      expect(pc2ToPhone.deliveredCount, equals(1));
      expect(phone.history.first.content, equals('PC2 新加入发给手机'));

      // Step 3: PC1 pairs directly with PC2 -> full 3-way mesh without dropping Phone!
      final pc2NewCode = (await pc2.refreshPairingCode()).code;
      await pc1.pairWithCode(
        pc2NewCode,
        extraDiscoveryPorts: [pc2.lanDiscoveryBoundPort!],
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));

      expect(
        pc1.settings.trustedPeers.keys,
        containsAll([phoneSettings.deviceId, pc2Settings.deviceId]),
      );
      expect(
        pc2.settings.trustedPeers.keys,
        containsAll([phoneSettings.deviceId, pc1Settings.deviceId]),
      );
      final pc1ToPc2 = await pc1.sendText('PC1 直传 PC2');
      expect(pc1ToPc2.deliveredCount, greaterThanOrEqualTo(1));
      expect(pc2.history.any((r) => r.content == 'PC1 直传 PC2'), isTrue);
    });

    test('v0.4.4: Windows screenshot clipboard (hasImageProbe) auto-syncs PNG to paired PC and deduplicates identical screenshots', () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_v044_shot_');
      addTearDown(() => tempDir.delete(recursive: true));

      final shotFile = File('${tempDir.path}/screenshot_1001.png');
      await shotFile.writeAsBytes(List<int>.filled(1024, 0x89));

      AppSettings makeSettings(String name) => AppSettings(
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

      final pc1Settings = makeSettings('Win-PC1');
      final pc2Settings = makeSettings('Win-PC2');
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

      await pc1.initialize();
      await pc2.initialize();

      await pc1.pairWithCode(
        pc2.activePairingCode!.code,
        extraDiscoveryPorts: [pc2.lanDiscoveryBoundPort!],
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));

      // Simulate WeChat/Snipaste screenshot placed in Windows clipboard:
      pc1Bridge.nextClipboardPayload = const ClipboardPayload(hasImageProbe: true);
      pc1Bridge.nextMaterializedClipboardPayload = ClipboardPayload(
        file: SharedFileAttachment(
          path: shotFile.path,
          fileName: 'screenshot_1001.png',
          sizeBytes: 1024,
          mimeType: 'image/png',
        ),
      );
      pc1Bridge.triggerClipboardCheckForTest();
      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(
        pc2.history.where((r) => r.kind == TransferKind.file).length,
        equals(1),
      );

      // Re-triggering with identical screenshot MUST be deduplicated:
      pc1Bridge.nextClipboardPayload = const ClipboardPayload(hasImageProbe: true);
      pc1Bridge.nextMaterializedClipboardPayload = ClipboardPayload(
        file: SharedFileAttachment(
          path: shotFile.path,
          fileName: 'screenshot_1001.png',
          sizeBytes: 1024,
          mimeType: 'image/png',
        ),
      );
      pc1Bridge.triggerClipboardCheckForTest();
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(
        pc2.history.where((r) => r.kind == TransferKind.file).length,
        equals(1),
      );
    });
  });
}
