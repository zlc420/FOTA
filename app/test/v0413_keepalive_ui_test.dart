import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fota_app/app.dart';
import 'package:fota_app/core/config/app_config.dart';
import 'package:fota_app/core/crypto/payload_cipher.dart';
import 'package:fota_app/core/models/models.dart';
import 'package:fota_app/core/platform/platform_bridge.dart';
import 'package:fota_app/core/storage/replay_store.dart';
import 'package:fota_app/core/storage/settings_store.dart';
import 'package:fota_app/services/router/transfer_router.dart';
import 'package:fota_app/ui/pages/settings_page.dart';

class _InMemorySecureStorage implements SecureKvBackend {
  final Map<String, String> _data = <String, String>{};

  @override
  Future<String?> read(String key) async => _data[key];

  @override
  Future<void> write(String key, String value) async {
    _data[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    _data.remove(key);
  }
}

class _InMemorySettingsStore implements SettingsStore {
  _InMemorySettingsStore(this._settings);

  AppSettings _settings;

  @override
  Future<AppSettings> loadOrCreate() async => _settings;

  @override
  Future<void> save(AppSettings settings) async {
    _settings = settings;
  }

  @override
  Future<AppSettings> resetCredentials() async => _settings;
}

class _BannerTestRouter extends TransferRouter {
  _BannerTestRouter({
    required super.initialSettings,
    required super.settingsStore,
    required super.replayStore,
    required super.platformBridge,
  }) : super(autoStart: false);

  final StreamController<TransferNotificationEvent> fakeNotifications =
      StreamController<TransferNotificationEvent>.broadcast();

  @override
  Stream<TransferNotificationEvent> get transferNotifications =>
      fakeNotifications.stream;

  @override
  void dispose() {
    unawaited(fakeNotifications.close());
    super.dispose();
  }
}

Future<AppSettings> _makeSettings({
  bool paired = true,
  bool backgroundKeepAlive = true,
  String relayUrl = '',
}) async {
  final cipher = AesGcmPayloadCipher();
  final peerPub = await cipher.derivePublicKey(AppSettings.generateSigningSeed());
  return AppSettings(
    deviceId: AppSettings.generateDeviceId(),
    deviceSecret: AppSettings.generateDeviceSecret(),
    deviceSigningSeed: AppSettings.generateSigningSeed(),
    deviceName: 'Test-Phone',
    roomId: AppSettings.generateRoomId(),
    pairKey: AppSettings.generatePairKey(),
    relayUrl: relayUrl,
    backgroundKeepAlive: backgroundKeepAlive,
    trustedPeers: paired
        ? <String, TrustedPeer>{
            'peer-pc-01': TrustedPeer(
              deviceId: 'peer-pc-01',
              publicKey: peerPub,
              displayName: 'Office-PC',
              platform: DevicePlatform.windows,
            ),
          }
        : const <String, TrustedPeer>{},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('v0.4.13 Android Keep-Alive, Banner Overlay Fix & Settings UI', () {
    test('AppSettings.backgroundKeepAlive defaults true and persists via SecureSettingsStore', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final secure = _InMemorySecureStorage();
      final store = SecureSettingsStore(
        secureBackend: secure,
        prefsProvider: SharedPreferences.getInstance,
      );

      final created = await store.loadOrCreate();
      expect(created.backgroundKeepAlive, isTrue);

      final disabled = created.copyWith(backgroundKeepAlive: false);
      await store.save(disabled);

      final reloaded = await store.loadOrCreate();
      expect(reloaded.backgroundKeepAlive, isFalse);
    });

    test('MethodChannelPlatformBridge invokes Android keep-alive and battery optimization channels', () async {
      const channel = MethodChannel('com.fota.fota_app/platform_keepalive_test');
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'configureBackgroundKeepAlive':
            return true;
          case 'isBatteryOptimizationIgnored':
            return false;
          case 'requestIgnoreBatteryOptimization':
            return true;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final androidBridge = MethodChannelPlatformBridge(
        channel: channel,
        isAndroidOverride: true,
        isWindowsOverride: false,
      );
      addTearDown(androidBridge.dispose);

      expect(await androidBridge.configureBackgroundKeepAlive(enabled: true), isTrue);
      expect(await androidBridge.isBatteryOptimizationIgnored(), isFalse);
      expect(await androidBridge.requestIgnoreBatteryOptimization(), isTrue);
      expect(
        calls.map((c) => c.method).toList(),
        <String>[
          'configureBackgroundKeepAlive',
          'isBatteryOptimizationIgnored',
          'requestIgnoreBatteryOptimization',
        ],
      );
      expect(calls.first.arguments, <String, dynamic>{'enabled': true});

      final desktopBridge = MethodChannelPlatformBridge(
        channel: channel,
        isAndroidOverride: false,
        isWindowsOverride: true,
      );
      addTearDown(desktopBridge.dispose);

      expect(await desktopBridge.configureBackgroundKeepAlive(enabled: true), isTrue);
      expect(await desktopBridge.isBatteryOptimizationIgnored(), isTrue);
      expect(await desktopBridge.requestIgnoreBatteryOptimization(), isFalse);
    });

    test('TransferRouter configures keep-alive when paired/unpaired/toggled/disposed and keeps cloud alive when enabled', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      var connectedCount = 0;
      var closedCount = 0;
      final authed = Completer<void>();
      final closed = Completer<void>();

      server.listen((req) async {
        if (!WebSocketTransformer.isUpgradeRequest(req)) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final ws = await WebSocketTransformer.upgrade(req);
        connectedCount++;
        ws.listen(
          (raw) {
            final msg = jsonDecode(raw as String) as Map<String, dynamic>;
            if (msg['type'] == 'auth') {
              ws.add(jsonEncode({
                'type': 'auth_ok',
                'roomId': msg['roomId'],
                'deviceId': msg['deviceId'],
                'peers': const <Map<String, dynamic>>[],
              }));
              if (!authed.isCompleted) authed.complete();
            }
          },
          onDone: () {
            closedCount++;
            if (!closed.isCompleted) closed.complete();
          },
        );
      });

      final settings = await _makeSettings(
        paired: true,
        backgroundKeepAlive: true,
        relayUrl: 'ws://127.0.0.1:${server.port}/ws',
      );
      final bridge = NoopPlatformBridge();
      final router = TransferRouter(
        initialSettings: settings,
        settingsStore: _InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
        suspendCloudInBackground: true,
        autoStart: false,
      );

      await router.initialize(startNetwork: true);
      await authed.future.timeout(const Duration(seconds: 5));
      expect(bridge.lastBackgroundKeepAliveEnabled, isTrue);

      // Pause with backgroundKeepAlive == true: cloud relay stays connected.
      await router.handleAppPaused();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(connectedCount, 1);
      expect(closedCount, 0);

      // Disable backgroundKeepAlive while in background: stops keep-alive and suspends cloud relay.
      await router.patchSettings(
        (s) => s.copyWith(backgroundKeepAlive: false),
        restartNetwork: false,
      );
      expect(bridge.lastBackgroundKeepAliveEnabled, isFalse);
      await closed.future.timeout(const Duration(seconds: 5));
      expect(closedCount, 1);

      // Re-enable then dispose -> dispose must disable keep-alive.
      await router.patchSettings(
        (s) => s.copyWith(backgroundKeepAlive: true),
        restartNetwork: false,
      );
      expect(bridge.lastBackgroundKeepAliveEnabled, isTrue);

      router.dispose();
      expect(bridge.lastBackgroundKeepAliveEnabled, isFalse);
    });

    testWidgets('SmartTransferBanner inside FotaApp MaterialApp.builder renders without Overlay/Tooltip errors and anchors at top', (tester) async {
      final settings = await _makeSettings(paired: true);
      final router = _BannerTestRouter(
        initialSettings: settings,
        settingsStore: _InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(),
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      await tester.pumpWidget(
        FotaApp(
          router: router,
          showAndroidOptionsOverride: true,
        ),
      );
      await tester.pumpAndSettle();

      router.fakeNotifications.add(
        TransferNotificationEvent(
          id: 'notif-1',
          kind: TransferNotificationKind.received,
          transferKind: TransferKind.text,
          peerDeviceId: 'peer-pc-01',
          peerName: 'Office-PC',
          preview: 'Hello from PC',
          createdAt: DateTime.now(),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('smart_transfer_banner')), findsOneWidget);

      // Verify Positioned wraps SmartTransferBanner at top: 0, left: 0, right: 0
      final positionedFinder = find.ancestor(
        of: find.byKey(const ValueKey('smart_transfer_banner')),
        matching: find.byType(Positioned),
      );
      expect(positionedFinder, findsOneWidget);
      final positioned = tester.widget<Positioned>(positionedFinder);
      expect(positioned.top, 0);
      expect(positioned.left, 0);
      expect(positioned.right, 0);

      // Dismiss via close InkWell
      await tester.tap(find.byKey(const ValueKey('smart_transfer_banner_close')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('smart_transfer_banner')), findsNothing);
    });

    testWidgets('SettingsPage shows Android keep-alive switch, battery optimization status/button, and tappable version footer', (tester) async {
      String? copiedClipboard;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copiedClipboard = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final settings = await _makeSettings(paired: true, backgroundKeepAlive: true);
      final bridge = NoopPlatformBridge()
        ..batteryOptimizationIgnored = false
        ..nextRequestIgnoreBatteryOptimizationResult = true;
      final router = TransferRouter(
        initialSettings: settings,
        settingsStore: _InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
        autoStart: false,
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsPage(
              router: router,
              showDesktopOptionsOverride: false,
              showAndroidOptionsOverride: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('后台保活防离线'), findsOneWidget);
      expect(find.text('忽略电池优化'), findsOneWidget);
      expect(find.text('建议开启'), findsOneWidget);

      // Tap ignore battery optimization button -> updates to 已放行
      await tester.tap(find.byKey(const ValueKey('settings_ignore_battery_opt_btn')));
      await tester.pumpAndSettle();
      expect(bridge.requestIgnoreBatteryOptimizationCallCount, 1);
      expect(find.text('已放行'), findsOneWidget);

      // Toggle backgroundKeepAlive switch off
      await tester.tap(find.byKey(const ValueKey('settings_background_keepalive_switch')));
      await tester.pumpAndSettle();
      expect(router.settings.backgroundKeepAlive, isFalse);

      // Scroll to bottom version footer and tap to copy
      final versionFinder = find.byKey(const ValueKey('settings_app_version'));
      await tester.scrollUntilVisible(versionFinder, 200);
      await tester.pumpAndSettle();
      expect(find.text('FOTA ${ProtocolConstants.appVersionLabel}'), findsOneWidget);

      await tester.tap(versionFinder);
      await tester.pumpAndSettle();
      expect(copiedClipboard, 'FOTA ${ProtocolConstants.appVersionLabel}');
    });

    testWidgets('SettingsPage refreshes battery optimization status when returning to app (AppLifecycleState.resumed)', (tester) async {
      final settings = await _makeSettings(paired: true, backgroundKeepAlive: true);
      final bridge = NoopPlatformBridge()
        ..batteryOptimizationIgnored = false
        ..nextRequestIgnoreBatteryOptimizationResult = false;
      final router = TransferRouter(
        initialSettings: settings,
        settingsStore: _InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
        autoStart: false,
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsPage(
              router: router,
              showDesktopOptionsOverride: false,
              showAndroidOptionsOverride: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('建议开启'), findsOneWidget);
      expect(find.byKey(const ValueKey('settings_ignore_battery_opt_btn')), findsOneWidget);

      // Simulate user granting battery optimization exemption in Android system dialog, then returning to FOTA.
      bridge.batteryOptimizationIgnored = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(find.text('已放行'), findsOneWidget);
      expect(find.byKey(const ValueKey('settings_ignore_battery_opt_btn')), findsNothing);
    });
  });
}
