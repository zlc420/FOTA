import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fota_app/app.dart';
import 'package:fota_app/core/config/app_config.dart';
import 'package:fota_app/core/crypto/payload_cipher.dart';
import 'package:fota_app/core/models/models.dart';
import 'package:fota_app/core/platform/platform_bridge.dart';
import 'package:fota_app/core/storage/replay_store.dart';
import 'package:fota_app/core/storage/settings_store.dart';
import 'package:fota_app/services/discovery/lan_discovery_service.dart';
import 'package:fota_app/services/pairing/quick_pairing_service.dart';
import 'package:fota_app/services/router/transfer_router.dart';
import 'package:fota_app/ui/pages/home_page.dart';
import 'package:fota_app/ui/pages/settings_page.dart';
import 'package:material_ui/material_ui.dart';

class _DelayedSaveSettingsStore implements SettingsStore {
  _DelayedSaveSettingsStore(this._stored);

  AppSettings _stored;
  Completer<void>? saveGate;
  int saveCount = 0;

  @override
  Future<AppSettings> loadOrCreate() async => _stored;

  @override
  Future<void> save(AppSettings settings) async {
    saveCount++;
    final gate = saveGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    _stored = settings;
  }

  @override
  Future<AppSettings> resetCredentials() async => _stored;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('P3 Real-Device UX, Native Device Name & SPAKE2 8-Digit Mutual Pairing', () {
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

    test('restores and persists officialRelayUrl after resetCredentialsAndStart, and collects pairing offers across full discovery window when an unrelated host responds faster', () async {
      // 1. Official relay URL restored & persisted after credential reset:
      const officialWss = 'wss://relay.fota.official/ws';
      final store = InMemorySettingsStore(
        AppSettings(
          deviceId: AppSettings.generateDeviceId(),
          deviceSecret: AppSettings.generateDeviceSecret(),
          deviceSigningSeed: AppSettings.generateSigningSeed(),
          deviceName: 'localhost',
          roomId: AppSettings.generateRoomId(),
          pairKey: AppSettings.generatePairKey(),
          relayUrl: '',
        ),
      );
      final routerWithOfficial = TransferRouter(
        settingsStore: store,
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(nativeDeviceName: 'Office-PC'),
        officialRelayUrl: officialWss,
        autoStart: false,
      );
      addTearDown(routerWithOfficial.dispose);

      await routerWithOfficial.initialize(startNetwork: false);
      expect(routerWithOfficial.settings.relayUrl, equals(officialWss));
      expect(routerWithOfficial.hasCloudServiceConfigured, isTrue);

      await routerWithOfficial.resetCredentialsAndStart(startNetwork: false);
      expect(routerWithOfficial.settings.relayUrl, equals(officialWss));
      expect(routerWithOfficial.settings.deviceName, equals('Office-PC'));
      final persistedAfterReset = await store.loadOrCreate();
      expect(persistedAfterReset.relayUrl, equals(officialWss));

      // 2. Full discovery window collects delayed target host even after a fast unrelated responder replies in 5ms:
      final fastUnrelated = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final slowTarget = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      try {
        fastUnrelated.listen((event) {
          if (event != RawSocketEvent.read) return;
          while (true) {
            final dg = fastUnrelated.receive();
            if (dg == null) break;
            final map = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
            if (map['type'] == 'pair_seek') {
              fastUnrelated.send(
                utf8.encode(jsonEncode({
                  'type': 'pair_offer',
                  'protocolVersion': ProtocolConstants.protocolVersion,
                  'nonce': map['nonce'],
                  'deviceId': 'fast-unrelated-host',
                  'httpPort': 59001,
                })),
                dg.address,
                dg.port,
              );
            }
          }
        });

        var respondedSlow = false;
        slowTarget.listen((event) {
          if (event != RawSocketEvent.read) return;
          while (true) {
            final dg = slowTarget.receive();
            if (dg == null) break;
            if (respondedSlow) continue;
            final map = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
            if (map['type'] == 'pair_seek') {
              respondedSlow = true;
              final replyAddr = dg.address;
              final replyPort = dg.port;
              final nonce = map['nonce'];
              // Delay 120ms (well beyond the old 50ms early-exit cutoff, with
              // >1s headroom inside the 1200ms window on loaded CI VMs):
              Future<void>.delayed(const Duration(milliseconds: 120), () {
                try {
                  slowTarget.send(
                    utf8.encode(jsonEncode({
                      'type': 'pair_offer',
                      'protocolVersion': ProtocolConstants.protocolVersion,
                      'nonce': nonce,
                      'deviceId': 'slow-target-host',
                      'httpPort': 59002,
                    })),
                    replyAddr,
                    replyPort,
                  );
                } catch (_) {}
              });
            }
          }
        });

        final seeker = LanDiscoveryService(
          onPeerDiscovered: (_) {},
          onPeerExpired: (_) {},
          interfaceLister: () async => const <NetworkInterface>[],
        );
        try {
          final candidates = await seeker.seekPairingHosts(
            extraPorts: [fastUnrelated.port, slowTarget.port],
            timeout: const Duration(milliseconds: 1200),
          );
          final ids = candidates.map((c) => c.deviceId).toSet();
          expect(ids, containsAll(['fast-unrelated-host', 'slow-target-host']));
        } finally {
          await seeker.stop();
        }
      } finally {
        fastUnrelated.close();
        slowTarget.close();
      }
    });

    test('RFC 9382 SPAKE2 3072-bit subgroup parameters validate strictly and reject invalid/small-subgroup elements', () async {
      final p = Spake2Modp3072Group.p;
      final q = Spake2Modp3072Group.q;
      final g = Spake2Modp3072Group.g;
      expect(p.bitLength, equals(3072));
      expect((q << 1) + BigInt.one, equals(p));
      expect(Spake2Modp3072Group.isValidNonIdentitySubgroupElement(g), isTrue);

      // Identity (1), 0, order-2 element (p - 1), and non-residue (p - 4) MUST be rejected:
      expect(
        Spake2Modp3072Group.isValidNonIdentitySubgroupElement(BigInt.zero),
        isFalse,
      );
      expect(
        Spake2Modp3072Group.isValidNonIdentitySubgroupElement(BigInt.one),
        isFalse,
      );
      expect(
        Spake2Modp3072Group.isValidNonIdentitySubgroupElement(p - BigInt.one),
        isFalse,
      );
      expect(
        Spake2Modp3072Group.isValidNonIdentitySubgroupElement(
          p - BigInt.from(4),
        ),
        isFalse,
      );

      final svc = QuickPairingService(cipher: AesGcmPayloadCipher());
      addTearDown(svc.dispose);
      await svc.refreshCode();

      final orderTwoBytes = Spake2Modp3072Group.bigIntToFixedBytes(
        p - BigInt.one,
        Spake2Modp3072Group.elementByteLength,
      );
      final badResp = await svc.handlePairInit({
        'protocolVersion': ProtocolConstants.protocolVersion,
        'pB': base64UrlEncode(orderTwoBytes).replaceAll('=', ''),
      });
      expect(badResp.statusCode, equals(HttpStatus.badRequest));
      expect(badResp.body['status'], equals('invalid_group_element'));
    });

    test('WeChat-style 8-digit SPAKE2 pairing completes mutual enrollment, never leaks un-enrolled 3rd peers, and rotates keys on unpair even with multiple trusted peers', () async {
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
      final thirdSettings = AppSettings(
        deviceId: AppSettings.generateDeviceId(),
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'New-Laptop',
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
        autoStart: false,
      );
      final pcRouter = TransferRouter(
        initialSettings: pcSettings,
        settingsStore: InMemorySettingsStore(pcSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: '${tempDir.path}/pc_rx',
        ),
        autoStart: false,
      );
      final thirdRouter = TransferRouter(
        initialSettings: thirdSettings,
        settingsStore: InMemorySettingsStore(thirdSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: '${tempDir.path}/third_rx',
        ),
        autoStart: false,
      );
      addTearDown(phoneRouter.dispose);
      addTearDown(pcRouter.dispose);
      addTearDown(thirdRouter.dispose);

      await phoneRouter.initialize();
      await pcRouter.initialize();
      await thirdRouter.initialize();

      final pcCode = pcRouter.activePairingCode!.code;
      final enrolledHost = await phoneRouter.pairWithCode(
        pcCode,
        extraDiscoveryPorts: [pcRouter.lanDiscoveryBoundPort!],
      );
      expect(enrolledHost.displayName, equals('DESKTOP-STUDIO'));

      await Future<void>.delayed(const Duration(milliseconds: 120));

      expect(phoneRouter.isPaired, isTrue);
      expect(pcRouter.isPaired, isTrue);
      expect(phoneRouter.settings.roomId, equals(pcRouter.settings.roomId));
      expect(phoneRouter.settings.pairKey, equals(pcRouter.settings.pairKey));
      expect(
        AppSettings.isValidSecret256(phoneRouter.settings.pairKey),
        isTrue,
      );

      // Both devices immediately discover each other on LAN:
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

      // Bidirectional E2EE transfers succeed:
      final phoneToPc = await phoneRouter.sendText('你好，这是手机发往电脑的文字');
      expect(phoneToPc.deliveredCount, equals(1));
      expect(pcRouter.history.first.content, equals('你好，这是手机发往电脑的文字'));

      final pcToPhone = await pcRouter.sendText('收到！这是电脑回传给手机的文字');
      expect(pcToPhone.deliveredCount, equals(1));
      expect(phoneRouter.history.first.content, equals('收到！这是电脑回传给手机的文字'));

      // Multi-device 8-digit pairing: Pairing PC with `thirdRouter` MUST keep
      // `Xiaomi 14` paired on PC (never disconnecting the earlier pair), while
      // still never leaking un-enrolled `Xiaomi 14` into `thirdRouter.trustedPeers`!
      final newPcCode = (await pcRouter.refreshPairingCode()).code;
      await thirdRouter.pairWithCode(
        newPcCode,
        extraDiscoveryPorts: [pcRouter.lanDiscoveryBoundPort!],
      );
      expect(
        thirdRouter.settings.trustedPeers.keys.toList(),
        equals([pcSettings.deviceId]),
      );
      expect(
        pcRouter.settings.trustedPeers.keys,
        containsAll([phoneSettings.deviceId, thirdSettings.deviceId]),
      );
      // Earlier phone <-> PC pair MUST remain connected after 3rd device joins:
      final phoneStillWorks = await phoneRouter.sendText('第三台加入后手机依然连通');
      expect(phoneStillWorks.deliveredCount, equals(1));
      expect(pcRouter.history.first.content, equals('第三台加入后手机依然连通'));
      final thirdWorks = await thirdRouter.sendText('第三台新设备发给电脑');
      expect(thirdWorks.deliveredCount, equals(1));
      expect(pcRouter.history.first.content, equals('第三台新设备发给电脑'));

      // v0.4.10 Regression: Unpairing one peer while other peers remain MUST
      // remove ONLY the selected peer without dropping remaining paired peers;
      // unpairing the last remaining peer rotates `(roomId, pairKey)`.
      final dummyPub = await thirdRouter.cipher.derivePublicKey(
        AppSettings.generateSigningSeed(),
      );
      await thirdRouter.updateSettings(
        thirdRouter.settings.copyWith(
          trustedPeers: {
            ...thirdRouter.settings.trustedPeers,
            'extra-peer': TrustedPeer(
              deviceId: 'extra-peer',
              publicKey: dummyPub,
              displayName: 'ExtraPeer',
            ),
          },
        ),
        restartNetwork: false,
      );
      final roomBeforeUnpair = thirdRouter.settings.roomId;
      final keyBeforeUnpair = thirdRouter.settings.pairKey;
      await thirdRouter.unpairPeer('extra-peer');
      expect(thirdRouter.settings.trustedPeers.containsKey('extra-peer'), isFalse);
      expect(thirdRouter.settings.trustedPeers.containsKey(pcRouter.settings.deviceId), isTrue);
      expect(thirdRouter.settings.roomId, equals(roomBeforeUnpair));
      expect(thirdRouter.settings.pairKey, equals(keyBeforeUnpair));

      // Removing the last remaining peer rotates `(roomId, pairKey)`.
      await thirdRouter.unpairPeer(pcRouter.settings.deviceId);
      expect(thirdRouter.settings.roomId, isNot(equals(roomBeforeUnpair)));
      expect(thirdRouter.settings.pairKey, isNot(equals(keyBeforeUnpair)));
      expect(thirdRouter.settings.trustedPeers, isEmpty);
    });

    test('rejects wrong 8-digit code, burns after 3 strikes, and cancels in-flight finish if code is refreshed before commit', () async {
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

      final delayedHostStore = _DelayedSaveSettingsStore(hostSettings);
      final hostRouter = TransferRouter(
        initialSettings: hostSettings,
        settingsStore: delayedHostStore,
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(),
        autoStart: false,
      );
      final joinerRouter = TransferRouter(
        initialSettings: joinerSettings,
        settingsStore: InMemorySettingsStore(joinerSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(),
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

      // Burned after 3 failed attempts:
      expect(hostRouter.activePairingCode, isNull);
      await expectLater(
        joinerRouter.pairWithCode(realCode, extraDiscoveryPorts: ports),
        throwsA(isA<FormatException>()),
      );

      // Codex P2 Regression: If host refreshes its code while an earlier
      // settings operation delays `_handleHostPairingCommit`, the old code's
      // in-flight handshake MUST fail at the trust-commit boundary!
      final codeV1 = (await hostRouter.refreshPairingCode()).code;
      final blockQueue = Completer<void>();
      delayedHostStore.saveGate = blockQueue;
      // Hold `_settingsOp` queue busy while joiner starts pairing with `codeV1`:
      final pendingPrefOp = hostRouter.patchSettings(
        (cur) => cur.copyWith(autoCopyIncomingText: true),
        restartNetwork: false,
      );

      final inFlightJoin = joinerRouter.pairWithCode(
        codeV1,
        extraDiscoveryPorts: ports,
      );
      // Allow Round 1 + Round 2 SPAKE2 crypto to reach `_handleHostPairingCommit`:
      await Future<void>.delayed(const Duration(milliseconds: 220));
      // Refresh host pairing code BEFORE `_settingsOp` unblocks `onCommitHostPairing`!
      await hostRouter.refreshPairingCode();
      blockQueue.complete();
      await pendingPrefOp;

      await expectLater(inFlightJoin, throwsA(isA<FormatException>()));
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

      expect(
        discoveredOnA.any((p) => p.deviceId == settingsB.deviceId),
        isTrue,
      );
      expect(
        discoveredOnB.any((p) => p.deviceId == settingsA.deviceId),
        isTrue,
      );
    });

    testWidgets('merges concurrent preference switch toggles without losing earlier edits, auto-rotates expired pairing code in UI, and has zero overflow on 340px screen', (tester) async {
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
      final delayedStore = _DelayedSaveSettingsStore(initialAndroidSettings);
      final router = TransferRouter(
        settingsStore: delayedStore,
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
        pairingCodeTtl: const Duration(seconds: 3),
        // Paired-but-offline share intake falls back to a draft immediately.
        sharedAutoSendPeerWait: Duration.zero,
        autoStart: false,
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);
      final code1 = (await router.refreshPairingCode()).formattedCode;

      await tester.pumpWidget(FotaApp(router: router));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(find.byType(NavigationDestination), findsNWidgets(2));
      expect(find.text('隔空传'), findsOneWidget);
      expect(find.text('记录'), findsOneWidget);
      expect(find.text('设置'), findsNothing);
      expect(find.text('传输通道策略'), findsNothing);
      expect(find.textContaining('WebSocket'), findsNothing);
      expect(find.text('Xiaomi 14 Ultra'), findsWidgets);
      expect(find.text(code1), findsOneWidget);

      // Codex P2 Regression: Advance past 3s TTL -> unpaired UI automatically
      // notifies & rotates to a fresh valid code (never leaving a dead code on screen):
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 500));
      }
      expect(router.activePairingCode, isNotNull);
      // Note: 1-in-10^8 chance of identical random 8-digit draw; verify active & displayed:
      expect(find.text(router.activePairingCode!.formattedCode), findsOneWidget);

      // Open pairing bottom sheet on narrow 340px screen -> zero overflow:
      await tester.tap(find.text('配对码'));
      await tester.pumpAndSettle();
      expect(find.text('连接新设备'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pumpAndSettle();

      // Codex P2 Regression: Flipping two different switches in SettingsPage
      // before the first async save completes MUST preserve BOTH switch changes!
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true),
          home: Scaffold(
            body: SettingsPage(
              router: router,
              showDesktopOptionsOverride: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final gate = Completer<void>();
      delayedStore.saveGate = gate;

      expect(router.settings.clipboardSync, isTrue);
      expect(router.settings.minimizeToTray, isTrue);

      await tester.tap(find.text('剪贴板自动同步'));
      await tester.pump();
      await tester.tap(find.text('关闭窗口时最小化到系统托盘'));
      await tester.pump();

      gate.complete();
      await tester.pumpAndSettle();

      expect(router.settings.clipboardSync, isFalse);
      expect(router.settings.minimizeToTray, isFalse);

      // Also verify paired HomePage + long file attachment + expired modal prompt:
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
      await tester.pump();
      if (router.activeTargetSelection != null) {
        await router.resolveTargetSelection(
          router.activeTargetSelection!.id,
          cancelToDraft: true,
        );
      }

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
      expect(find.text('我的设备 (1)'), findsOneWidget);
      expect(find.text('添加设备'), findsOneWidget);
      expect(find.text('发送文件 (1)'), findsOneWidget);

      // Open `添加设备` sheet while paired and let TTL expire -> shows `已过期 · 点刷新`!
      await tester.tap(find.text('添加设备'));
      await tester.pumpAndSettle();
      expect(router.activePairingCode, isNotNull);
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      expect(find.text('已过期 · 点刷新'), findsOneWidget);
      expect(tester.takeException(), isNull);

      router.dispose();
    });
  });
}
