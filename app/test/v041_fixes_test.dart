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
  });
}
