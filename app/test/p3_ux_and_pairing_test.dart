import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fota_app/app.dart';
import 'package:fota_app/core/config/app_config.dart';
import 'package:fota_app/core/models/models.dart';
import 'package:fota_app/core/platform/platform_bridge.dart';
import 'package:fota_app/core/storage/replay_store.dart';
import 'package:fota_app/core/storage/settings_store.dart';
import 'package:fota_app/services/discovery/lan_discovery_service.dart';
import 'package:fota_app/services/router/transfer_router.dart';
import 'package:fota_app/ui/pages/home_page.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('P3 Real-Device UX, Native Device Name & 8-Digit Mutual Pairing', () {
    test('auto-heals Android/OS placeholder deviceName (localhost) to native device name while preserving custom user names', () async {
      final placeholderSettings = AppSettings(
        deviceId: AppSettings.generateDeviceId(),
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'localhost',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: '',
        routePreference: TransferRoutePreference.lanOnly,
      );
      final store1 = InMemorySettingsStore(placeholderSettings);
      final bridge1 = NoopPlatformBridge(nativeDeviceName: 'Xiaomi 14 Pro');
      final router1 = TransferRouter(
        settingsStore: store1,
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge1,
        autoStart: false,
      );
      addTearDown(router1.dispose);

      await router1.initialize(startNetwork: false);
      expect(router1.settings.deviceName, equals('Xiaomi 14 Pro'));
      expect(
        router1.settings.routePreference,
        equals(TransferRoutePreference.auto),
      );
      final saved1 = await store1.loadOrCreate();
      expect(saved1.deviceName, equals('Xiaomi 14 Pro'));

      // Custom non-placeholder name must NOT be overwritten:
      final customSettings = placeholderSettings.copyWith(
        deviceName: '阿哲的主力手机',
      );
      final store2 = InMemorySettingsStore(customSettings);
      final bridge2 = NoopPlatformBridge(nativeDeviceName: 'Xiaomi 14 Pro');
      final router2 = TransferRouter(
        settingsStore: store2,
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge2,
        autoStart: false,
      );
      addTearDown(router2.dispose);

      await router2.initialize(startNetwork: false);
      expect(router2.settings.deviceName, equals('阿哲的主力手机'));
    });

    test('WeChat-style 8-digit pairing completes mutual enrollment, immediate bidirectional discovery, and E2EE transfers in both directions', () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_p3_pair_');
      addTearDown(() => tempDir.delete(recursive: true));

      final phoneSettings = AppSettings(
        deviceId: AppSettings.generateDeviceId(),
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'Xiaomi 14',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: '',
        discoveryPort: 0,
        httpPort: 0,
      );
      final pcSettings = AppSettings(
        deviceId: AppSettings.generateDeviceId(),
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'DESKTOP-STUDIO',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: '',
        discoveryPort: 0,
        httpPort: 0,
      );

      final phoneRouter = TransferRouter(
        initialSettings: phoneSettings,
        settingsStore: InMemorySettingsStore(phoneSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: '${tempDir.path}/phone_rx',
        ),
        pairingPbkdf2Iterations: 2000,
        autoStart: false,
      );
      final pcRouter = TransferRouter(
        initialSettings: pcSettings,
        settingsStore: InMemorySettingsStore(pcSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: '${tempDir.path}/pc_rx',
        ),
        pairingPbkdf2Iterations: 2000,
        autoStart: false,
      );
      addTearDown(phoneRouter.dispose);
      addTearDown(pcRouter.dispose);

      await phoneRouter.initialize();
      await pcRouter.initialize();

      expect(phoneRouter.isPaired, isFalse);
      expect(pcRouter.isPaired, isFalse);
      expect(pcRouter.activePairingCode, isNotNull);
      final pcCode = pcRouter.activePairingCode!.code;
      expect(RegExp(r'^\d{8}$').hasMatch(pcCode), isTrue);

      // Single-step pairing: Phone enters PC's 8-digit code!
      final enrolledHost = await phoneRouter.pairWithCode(
        pcCode,
        extraDiscoveryPorts: [pcRouter.lanDiscoveryBoundPort!],
      );
      expect(enrolledHost.displayName, equals('DESKTOP-STUDIO'));

      // Allow async host unicast announce to settle:
      await Future<void>.delayed(const Duration(milliseconds: 120));

      // BOTH devices are now mutually paired on a fresh 256-bit random group key!
      expect(phoneRouter.isPaired, isTrue);
      expect(pcRouter.isPaired, isTrue);
      expect(phoneRouter.settings.roomId, equals(pcRouter.settings.roomId));
      expect(phoneRouter.settings.pairKey, equals(pcRouter.settings.pairKey));
      expect(
        AppSettings.isValidSecret256(phoneRouter.settings.pairKey),
        isTrue,
      );
      expect(phoneRouter.settings.pairKey, isNot(equals(pcSettings.pairKey)));

      expect(
        phoneRouter.settings.trustedPeers.containsKey(pcSettings.deviceId),
        isTrue,
      );
      expect(
        pcRouter.settings.trustedPeers.containsKey(phoneSettings.deviceId),
        isTrue,
      );

      // BOTH devices immediately see each other online on LAN (fixes Issue #2!):
      expect(
        phoneRouter.peers.any(
          (p) => p.deviceId == pcSettings.deviceId && p.isLanReachable,
        ),
        isTrue,
      );
      expect(
        pcRouter.peers.any(
          (p) => p.deviceId == phoneSettings.deviceId && p.isLanReachable,
        ),
        isTrue,
      );

      // Bidirectional E2EE transfers work immediately without restarting:
      final phoneToPc = await phoneRouter.sendText('你好，这是手机发往电脑的文字');
      expect(phoneToPc.deliveredCount, equals(1));
      expect(pcRouter.history.first.content, equals('你好，这是手机发往电脑的文字'));

      final pcToPhone = await pcRouter.sendText('收到！这是电脑回传给手机的文字');
      expect(pcToPhone.deliveredCount, equals(1));
      expect(phoneRouter.history.first.content, equals('收到！这是电脑回传给手机的文字'));

      // Single-use code is burned after successful pairing:
      expect(pcRouter.activePairingCode, isNull);

      // Unpairing rotates group credentials and re-arms a fresh 8-digit code:
      final pairedKeyBeforeUnpair = phoneRouter.settings.pairKey;
      await phoneRouter.unpairPeer(pcSettings.deviceId);
      expect(phoneRouter.isPaired, isFalse);
      expect(
        phoneRouter.settings.pairKey,
        isNot(equals(pairedKeyBeforeUnpair)),
      );
      expect(phoneRouter.activePairingCode, isNotNull);
    });

    test('rejects wrong 8-digit code and burns host code after 3 failed attempts', () async {
      final hostSettings = AppSettings(
        deviceId: AppSettings.generateDeviceId(),
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'HostPC',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: '',
        discoveryPort: 0,
        httpPort: 0,
      );
      final joinerSettings = AppSettings(
        deviceId: AppSettings.generateDeviceId(),
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'JoinerPhone',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: '',
        discoveryPort: 0,
        httpPort: 0,
      );

      final hostRouter = TransferRouter(
        initialSettings: hostSettings,
        settingsStore: InMemorySettingsStore(hostSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(),
        pairingPbkdf2Iterations: 1500,
        autoStart: false,
      );
      final joinerRouter = TransferRouter(
        initialSettings: joinerSettings,
        settingsStore: InMemorySettingsStore(joinerSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(),
        pairingPbkdf2Iterations: 1500,
        autoStart: false,
      );
      addTearDown(hostRouter.dispose);
      addTearDown(joinerRouter.dispose);

      await hostRouter.initialize();
      await joinerRouter.initialize();

      final realCode = hostRouter.activePairingCode!.code;
      final wrongCode = realCode == '12345678' ? '87654321' : '12345678';
      final ports = [hostRouter.lanDiscoveryBoundPort!];

      for (var i = 0; i < 3; i++) {
        await expectLater(
          joinerRouter.pairWithCode(wrongCode, extraDiscoveryPorts: ports),
          throwsA(isA<FormatException>()),
        );
      }

      // After 3 failed guesses, the host code MUST be burned!
      expect(hostRouter.activePairingCode, isNull);
      await expectLater(
        joinerRouter.pairWithCode(realCode, extraDiscoveryPorts: ports),
        throwsA(isA<FormatException>()),
      );
      expect(hostRouter.isPaired, isFalse);
      expect(joinerRouter.isPaired, isFalse);
    });

    test('LanDiscoveryService unicast echo resolves one-way Wi-Fi AP broadcast filtering', () async {
      final sharedRoom = AppSettings.generateRoomId();
      final key = AppSettings.generatePairKey();
      final settingsA = AppSettings(
        deviceId: AppSettings.generateDeviceId(),
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'Windows-PC',
        roomId: sharedRoom,
        pairKey: key,
        relayUrl: '',
        discoveryPort: 0,
        httpPort: 53318,
      );
      final settingsB = AppSettings(
        deviceId: AppSettings.generateDeviceId(),
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'Android-Phone',
        roomId: sharedRoom,
        pairKey: key,
        relayUrl: '',
        discoveryPort: 0,
        httpPort: 53319,
      );

      final discoveredOnA = <PeerDevice>[];
      final discoveredOnB = <PeerDevice>[];

      final discA = LanDiscoveryService(
        onPeerDiscovered: discoveredOnA.add,
        onPeerExpired: (_) {},
        interfaceLister: () async => const <NetworkInterface>[],
      );
      final discB = LanDiscoveryService(
        onPeerDiscovered: discoveredOnB.add,
        onPeerExpired: (_) {},
        interfaceLister: () async => const <NetworkInterface>[],
      );
      addTearDown(discA.stop);
      addTearDown(discB.stop);

      await discA.start(settingsA, boundHttpPort: 53318);
      await discB.start(settingsB, boundHttpPort: 53319);

      // Simulate Phone (B) sending a single unicast announce to PC (A) where
      // PC's earlier broadcast was dropped by the router:
      final sock = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(sock.close);
      final pktFromB = utf8.encode(jsonEncode({
        'type': 'announce',
        'protocolVersion': ProtocolConstants.protocolVersion,
        'deviceId': settingsB.deviceId,
        'deviceName': settingsB.deviceName,
        'platform': 'android',
        'roomId': sharedRoom,
        'httpPort': 53319,
        'discoveryPort': discB.boundDiscoveryPort,
        'timestamp': DateTime.now().toUtc().millisecondsSinceEpoch,
      }));
      sock.send(
        pktFromB,
        InternetAddress.loopbackIPv4,
        discA.boundDiscoveryPort!,
      );

      await Future<void>.delayed(const Duration(milliseconds: 100));

      // PC (A) discovered Phone (B), AND Phone (B) discovered PC (A) via A's immediate unicast echo!
      expect(
        discoveredOnA.any((p) => p.deviceId == settingsB.deviceId),
        isTrue,
      );
      expect(
        discoveredOnB.any((p) => p.deviceId == settingsA.deviceId),
        isTrue,
      );
    });

    testWidgets('renders cleanly with zero RenderFlex overflow on narrow 320px/360px mobile screens across unpaired, paired, and pairing sheet states', (tester) async {
      tester.view.physicalSize = const Size(340, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final bridge = NoopPlatformBridge(nativeDeviceName: 'Xiaomi 14 Ultra');
      final initialAndroidSettings = AppSettings(
        deviceId: AppSettings.generateDeviceId(),
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'localhost',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: '',
      );
      final router = TransferRouter(
        settingsStore: InMemorySettingsStore(initialAndroidSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
        autoStart: false,
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);
      await router.refreshPairingCode();

      await tester.pumpWidget(FotaApp(router: router));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // Verify simplified 2-tab navigation & removal of manual channel/relay inputs:
      expect(find.byType(NavigationDestination), findsNWidgets(2));
      expect(find.text('隔空传'), findsOneWidget);
      expect(find.text('记录'), findsOneWidget);
      expect(find.text('设置'), findsNothing);
      expect(find.text('传输通道策略'), findsNothing);
      expect(find.textContaining('WebSocket'), findsNothing);

      // Real device name & clear pairing/cloud badges shown:
      expect(find.text('Xiaomi 14 Ultra'), findsWidgets);
      expect(find.text('未配对'), findsOneWidget);
      expect(find.text('云端不可用'), findsOneWidget);
      expect(find.text('本机配对码'), findsOneWidget);

      // Open the bottom pairing sheet on narrow 340px screen -> zero overflow:
      await tester.tap(find.text('配对码'));
      await tester.pumpAndSettle();
      expect(find.text('连接新设备'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pumpAndSettle();

      // Simulate paired state with a very long device name + attached long filename + desktop switches:
      final peerPub = await router.cipher.derivePublicKey(
        AppSettings.generateSigningSeed(),
      );
      final peerId = AppSettings.generateDeviceId();
      await router.updateSettings(
        router.settings.copyWith(
          trustedPeers: {
            peerId: TrustedPeer(
              deviceId: peerId,
              publicKey: peerPub,
              displayName: '张先生办公室超长名称台式工作站 DESKTOP-WORKSTATION-2026',
              platform: DevicePlatform.windows,
            ),
          },
        ),
        restartNetwork: false,
      );
      bridge.pushSharedFileForTest(
        const SharedFileAttachment(
          path: '/tmp/very_long_quarterly_financial_presentation_2026_final_v3.pdf',
          fileName: 'very_long_quarterly_financial_presentation_2026_final_v3.pdf',
          sizeBytes: 8 * 1024 * 1024,
          mimeType: 'application/pdf',
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true),
          home: Scaffold(
            body: HomePage(
              router: router,
              showDesktopOptionsOverride: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('已配对'), findsOneWidget);
      expect(find.text('发送文件'), findsOneWidget);

      // Scroll all the way to bottom desktop switches -> zero overflow:
      await tester.scrollUntilVisible(
        find.text('启用全局剪贴板快传快捷键 (Ctrl+Alt+S)'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
