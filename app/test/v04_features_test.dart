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
import 'package:fota_app/services/router/inbound_guard.dart';
import 'package:fota_app/services/router/transfer_router.dart';
import 'package:fota_app/ui/pages/home_page.dart';
import 'package:fota_app/ui/pages/peer_transfer_page.dart';
import 'package:fota_app/ui/pages/settings_page.dart';
import 'package:fota_app/ui/widgets/glass_link_bar.dart';
import 'package:fota_app/ui/widgets/smart_transfer_banner.dart';
import 'package:material_ui/material_ui.dart';

class _TestTransferRouter extends TransferRouter {
  _TestTransferRouter({
    super.settingsStore,
    super.replayStore,
    super.platformBridge,
  }) : super(autoStart: false);

  final StreamController<TransferNotificationEvent> fakeNotifications =
      StreamController<TransferNotificationEvent>.broadcast();
  final List<({String peerId, List<SharedFileAttachment> files})>
      sentFilesToPeerCalls = [];
  final List<({String peerId, String text})> sentTextToPeerCalls = [];
  final List<String> requestedAccountEmails = [];
  final List<({String email, String code})> verifiedAccountCalls = [];
  final List<String> pairedAccountDeviceIds = [];
  bool logoutCalled = false;
  List<AccountDevice> seededAccountDevices = const <AccountDevice>[];
  List<PendingAccountInvite> seededPendingInvites = <PendingAccountInvite>[];
  final List<String> acceptedInviteIds = [];
  final List<String> rejectedInviteIds = [];
  PeerLinkState? overrideLinkState;
  int fakeCacheBytes = 2 * 1024 * 1024;
  int clearTempCacheCalls = 0;

  @override
  List<PendingAccountInvite> get pendingAccountInvites =>
      List<PendingAccountInvite>.unmodifiable(seededPendingInvites);

  @override
  Future<TrustedPeer> acceptAccountInvite(String fromDeviceId) async {
    acceptedInviteIds.add(fromDeviceId);
    final inv =
        seededPendingInvites.firstWhere((e) => e.fromDeviceId == fromDeviceId);
    seededPendingInvites.removeWhere((e) => e.fromDeviceId == fromDeviceId);
    notifyListeners();
    return TrustedPeer(
      deviceId: inv.fromDeviceId,
      publicKey: inv.publicKey,
      displayName: inv.fromDeviceName,
      platform: inv.platform,
    );
  }

  @override
  void rejectAccountInvite(String fromDeviceId) {
    rejectedInviteIds.add(fromDeviceId);
    seededPendingInvites.removeWhere((e) => e.fromDeviceId == fromDeviceId);
    notifyListeners();
  }

  @override
  Future<String> describeReceiveDirectory() async =>
      customReceiveDirectory.isEmpty ? '/default/FOTA' : customReceiveDirectory;

  @override
  Future<void> setCustomReceiveDirectory(String pathOrUri) async {
    await patchSettings(
      (s) => s.copyWith(customReceiveDirectory: pathOrUri.trim()),
    );
  }

  @override
  Future<int> getTempCacheBytes() async => fakeCacheBytes;

  Future<int> Function()? onSyncAccountInvites;
  int syncAccountInvitesCalls = 0;

  @override
  Future<int> syncAccountInvites() async {
    syncAccountInvitesCalls++;
    if (onSyncAccountInvites != null) {
      final count = await onSyncAccountInvites!();
      if (count > 0) {
        notifyListeners();
      }
      return count;
    }
    return 0;
  }

  @override
  Future<int> clearTempCache({
    Iterable<String> protectedPaths = const <String>[],
  }) async {
    clearTempCacheCalls++;
    final freed = fakeCacheBytes;
    fakeCacheBytes = 0;
    return freed;
  }

  @override
  Stream<TransferNotificationEvent> get transferNotifications =>
      fakeNotifications.stream;

  @override
  PeerLinkState linkStateFor(String deviceId) =>
      overrideLinkState ?? super.linkStateFor(deviceId);

  @override
  Future<SendResult> sendFilesToPeer(
    String deviceId,
    List<SharedFileAttachment> files,
  ) async {
    sentFilesToPeerCalls.add((peerId: deviceId, files: files));
    return const SendResult(message: '文件已发送', deliveredCount: 1);
  }

  Completer<SendResult>? nextSendTextCompleter;

  @override
  Future<SendResult> sendTextToPeer(String deviceId, String text) async {
    sentTextToPeerCalls.add((peerId: deviceId, text: text));
    final gate = nextSendTextCompleter;
    if (gate != null) {
      nextSendTextCompleter = null;
      return gate.future;
    }
    return const SendResult(message: '文字已发送', deliveredCount: 1);
  }

  @override
  Future<void> requestAccountCode(String email) async {
    requestedAccountEmails.add(email);
  }

  @override
  Future<void> verifyAccountCode(String email, String code) async {
    verifiedAccountCalls.add((email: email, code: code));
    await patchSettings(
      (s) => s.copyWith(
        accountEmail: email.trim().toLowerCase(),
        accountToken: 'test-token-123456',
      ),
    );
  }

  @override
  Future<List<AccountDevice>> listAccountDevices() async =>
      seededAccountDevices;

  @override
  Future<TrustedPeer> pairWithAccountDevice(String deviceId) async {
    pairedAccountDeviceIds.add(deviceId);
    final dev = seededAccountDevices.firstWhere((d) => d.deviceId == deviceId);
    final trusted = TrustedPeer(
      deviceId: dev.deviceId,
      publicKey: dev.publicKey,
      displayName: dev.deviceName,
      platform: dev.platform,
    );
    await patchSettings(
      (s) => s.copyWith(
        trustedPeers: <String, TrustedPeer>{
          ...s.trustedPeers,
          trusted.deviceId: trusted,
        },
      ),
    );
    return trusted;
  }

  @override
  Future<void> logoutAccount() async {
    logoutCalled = true;
    await patchSettings(
      (s) => s.copyWith(accountEmail: '', accountToken: ''),
    );
  }

  @override
  void dispose() {
    unawaited(fakeNotifications.close());
    super.dispose();
  }
}

Future<AppSettings> _makePairedSettings({
  String deviceName = 'Test-Phone',
  String peerId = 'peer-pc-01',
  String peerName = 'Office-PC',
  String relayUrl = '',
}) async {
  final cipher = AesGcmPayloadCipher();
  final peerSeed = AppSettings.generateSigningSeed();
  final peerPub = await cipher.derivePublicKey(peerSeed);
  return AppSettings(
    deviceId: AppSettings.generateDeviceId(),
    deviceSecret: AppSettings.generateDeviceSecret(),
    deviceSigningSeed: AppSettings.generateSigningSeed(),
    deviceName: deviceName,
    roomId: AppSettings.generateRoomId(),
    pairKey: AppSettings.generatePairKey(),
    relayUrl: relayUrl,
    trustedPeers: <String, TrustedPeer>{
      peerId: TrustedPeer(
        deviceId: peerId,
        publicKey: peerPub,
        displayName: peerName,
        platform: DevicePlatform.windows,
      ),
    },
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('FOTA v0.4 Regression Suite', () {
    test('Android background low-power mode suspends all periodic timers and resumes cleanly', () async {
      final settings = await _makePairedSettings();
      final router = TransferRouter(
        settingsStore: InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(nativeDeviceName: 'Test-Phone'),
        autoStart: false,
        suspendCloudInBackground: true,
      );
      addTearDown(router.dispose);

      await router.initialize(startNetwork: true);
      expect(router.isLowPowerIdle, isFalse);

      await router.handleAppPaused();
      expect(router.isLowPowerIdle, isTrue);

      await router.handleAppResumed();
      expect(router.isLowPowerIdle, isFalse);
    });

    testWidgets('SmartTransferBanner auto-dismisses after 10s when active, pauses/resets while idle, and handles tap', (tester) async {
      final settings = await _makePairedSettings();
      final router = _TestTransferRouter(
        settingsStore: InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(nativeDeviceName: 'Test-Phone'),
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      var idle = false;
      var resumed = true;
      TransferNotificationEvent? tappedEvent;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: [
                const Center(child: Text('Body')),
                SmartTransferBanner(
                  router: router,
                  isIdle: () async => idle,
                  isAppResumed: () => resumed,
                  onTapEvent: (e) => tappedEvent = e,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Active user: 10s countdown auto-dismisses and leaves zero active timers.
      router.fakeNotifications.add(
        TransferNotificationEvent(
          id: 'notif-1',
          kind: TransferNotificationKind.received,
          transferKind: TransferKind.text,
          peerDeviceId: 'peer-pc-01',
          peerName: 'Office-PC',
          preview: 'Hello v0.4',
          createdAt: DateTime.now(),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const ValueKey('smart_transfer_banner')), findsOneWidget);
      expect(find.text('10s'), findsOneWidget);

      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(find.text('5s'), findsOneWidget);

      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(find.byKey(const ValueKey('smart_transfer_banner')), findsNothing);
      await tester.pumpAndSettle(); // verifies zero leftover timers

      // 2. Idle user: stays visible & resets back to 10s until user returns.
      idle = true;
      router.fakeNotifications.add(
        TransferNotificationEvent(
          id: 'notif-2',
          kind: TransferNotificationKind.received,
          transferKind: TransferKind.text,
          peerDeviceId: 'peer-pc-01',
          peerName: 'Office-PC',
          preview: 'Waiting for user',
          createdAt: DateTime.now(),
        ),
      );
      await tester.pump();
      await tester.pump();
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(find.byKey(const ValueKey('smart_transfer_banner')), findsOneWidget);
      expect(find.text('10s'), findsOneWidget);

      // User returns: counts down full 10s, tap navigates and dismisses.
      idle = false;
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(find.text('7s'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('smart_transfer_banner_tap')));
      await tester.pumpAndSettle();
      expect(tappedEvent?.id, equals('notif-2'));
      expect(tappedEvent?.peerDeviceId, equals('peer-pc-01'));
      expect(find.byKey(const ValueKey('smart_transfer_banner')), findsNothing);
    });

    testWidgets('SmartTransferBanner leaves zero pending timers when backgrounded/not resumed and resumes countdown on foreground', (tester) async {
      final settings = await _makePairedSettings();
      final router = _TestTransferRouter(
        settingsStore: InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(nativeDeviceName: 'Test-Phone'),
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      var resumed = false;
      late StateSetter rebuildHost;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                rebuildHost = setState;
                return Stack(
                  children: [
                    const Center(child: Text('Body')),
                    SmartTransferBanner(
                      router: router,
                      isIdle: () async => false,
                      isAppResumed: () => resumed,
                      onTapEvent: (_) {},
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Event arrives while not resumed -> banner queued, zero pending timers.
      router.fakeNotifications.add(
        TransferNotificationEvent(
          id: 'bg-notif-1',
          kind: TransferNotificationKind.received,
          transferKind: TransferKind.text,
          peerDeviceId: 'peer-pc-01',
          peerName: 'Office-PC',
          preview: 'Arrived in background',
          createdAt: DateTime.now(),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const ValueKey('smart_transfer_banner')), findsOneWidget);
      expect(find.text('10s'), findsOneWidget);
      expect(tester.binding.hasScheduledFrame, isFalse);
      // Confirm no periodic timer wakes up while in background.
      await tester.pump(const Duration(seconds: 5));
      expect(find.text('10s'), findsOneWidget);

      // Return to foreground -> countdown starts from 10s.
      rebuildHost(() => resumed = true);
      await tester.pump();
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(find.text('6s'), findsOneWidget);

      // Lifecycle pause cancels timer and resets back to 10s.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 5));

      // Lifecycle resume restores frames showing reset 10s, then auto-dismisses after 10s.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(find.text('10s'), findsOneWidget);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(find.byKey(const ValueKey('smart_transfer_banner')), findsNothing);
      await tester.pumpAndSettle();
    });

    testWidgets('HomePage paired row opens PeerTransferPage with direct 传照片 / 传文件 (no parenthetical notes) and GlassLinkBar without animation leaks', (tester) async {
      final settings = await _makePairedSettings(
        peerId: 'peer-pc-01',
        peerName: 'Office-PC',
      );
      final bridge = NoopPlatformBridge(nativeDeviceName: 'Test-Phone');
      final router = _TestTransferRouter(
        settingsStore: InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HomePage(router: router),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Tap paired device row -> opens PeerTransferPage
      await tester.tap(find.byKey(const ValueKey('paired_device_row_peer-pc-01')));
      await tester.pumpAndSettle();

      expect(find.byType(PeerTransferPage), findsOneWidget);
      expect(find.byKey(const ValueKey('glass_link_bar')), findsOneWidget);

      // Exact labels with zero parenthetical notes
      expect(find.text('传照片'), findsOneWidget);
      expect(find.text('传文件'), findsOneWidget);

      // Tap 传照片 -> picks image and sends directly without TargetDevicePickerSheet
      bridge.nextPickedFile = const SharedFileAttachment(
        path: '/tmp/photo.jpg',
        fileName: 'photo.jpg',
        sizeBytes: 2048,
        mimeType: 'image/jpeg',
      );
      await tester.tap(find.byKey(const ValueKey('peer_send_photo_btn')));
      await tester.pumpAndSettle();
      expect(bridge.lastPickFileKind, equals(PickFileKind.image));
      expect(router.sentFilesToPeerCalls.length, equals(1));
      expect(router.sentFilesToPeerCalls.first.peerId, equals('peer-pc-01'));
      expect(router.activeTargetSelection, isNull);

      // Tap 传文件 -> picks any file and sends directly without TargetDevicePickerSheet
      bridge.nextPickedFile = const SharedFileAttachment(
        path: '/tmp/doc.pdf',
        fileName: 'doc.pdf',
        sizeBytes: 4096,
        mimeType: 'application/pdf',
      );
      await tester.tap(find.byKey(const ValueKey('peer_send_file_btn')));
      await tester.pumpAndSettle();
      expect(bridge.lastPickFileKind, equals(PickFileKind.any));
      expect(router.sentFilesToPeerCalls.length, equals(2));
      expect(router.activeTargetSelection, isNull);

      // GlassLinkBar transferring shows progress & speed
      router.overrideLinkState = const PeerLinkState(
        phase: PeerLinkPhase.transferring,
        progress: 0.6,
        bytesPerSecond: 1572864, // 1.5 MB/s
        activeFileName: 'video.mp4',
        channel: TransportChannel.lan,
      );
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      router.notifyListeners();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.textContaining('60%'), findsOneWidget);
      expect(find.textContaining('1.5 MB/s'), findsOneWidget);

      // Transition to completed -> elastic check runs once and pumpAndSettle completes
      router.overrideLinkState =
          const PeerLinkState(phase: PeerLinkPhase.completed);
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      router.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text('传输完成'), findsOneWidget);

      // Direct GlassLinkBar idle state also settles with zero active tickers
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: GlassLinkBar(
              selfName: 'Test-Phone',
              peerName: 'Office-PC',
              selfPlatform: DevicePlatform.android,
              peerPlatform: DevicePlatform.windows,
              linkState: PeerLinkState.idle,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    });

    testWidgets('SettingsPage UI: custom receive directory, temp cache cleanup (preserving trustedPeers), autoCopyFileToClipboard, and generic Android quick tile copy', (tester) async {
      final settings = await _makePairedSettings();
      final bridge = NoopPlatformBridge(nativeDeviceName: 'Test-Phone');
      bridge.nextPickedReceiveDirectory = '/custom/FOTA/Downloads';

      final router = _TestTransferRouter(
        settingsStore: InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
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

      // Android quick tile copy must be generic
      expect(
        find.text('在任意位置复制文字或文件后，下拉控制中心点一下「FOTA 发剪贴板」即可一键同步。'),
        findsOneWidget,
      );

      // Toggle autoCopyFileToClipboard
      await tester.ensureVisible(
        find.byKey(const ValueKey('settings_auto_copy_file_switch')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('settings_auto_copy_file_switch')));
      await tester.pumpAndSettle();
      expect(router.settings.autoCopyFileToClipboard, isTrue);

      // Change receive directory
      await tester.ensureVisible(
        find.byKey(const ValueKey('settings_change_dir_btn')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('settings_change_dir_btn')));
      await tester.pumpAndSettle();
      expect(router.customReceiveDirectory, equals('/custom/FOTA/Downloads'));
      expect(find.byKey(const ValueKey('settings_reset_dir_btn')), findsOneWidget);

      // Reset receive directory to default
      await tester.tap(find.byKey(const ValueKey('settings_reset_dir_btn')));
      await tester.pumpAndSettle();
      expect(router.customReceiveDirectory, isEmpty);

      // Clear temp cache -> frees bytes, preserves paired devices & keys
      await tester.ensureVisible(
        find.byKey(const ValueKey('settings_clear_cache_btn')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('settings_clear_cache_btn')));
      await tester.pumpAndSettle();
      expect(router.clearTempCacheCalls, equals(1));
      expect(router.settings.trustedPeers.containsKey('peer-pc-01'), isTrue);
      expect(router.settings.pairKey, equals(settings.pairKey));
    });

    test('TransferRouter custom receive directory & real staging/native temp cache cleanup preserve trustedPeers', () async {
      final tmpDir = await Directory.systemTemp.createTemp('fota_v04_cache_');
      final customDir = '${tmpDir.path}/custom_dir';
      await Directory(customDir).create(recursive: true);
      final stagingDir = Directory('${tmpDir.path}/.staging');
      await stagingDir.create(recursive: true);
      final stalePart = File('${stagingDir.path}/orphan.part');
      await stalePart.writeAsBytes(List<int>.filled(1024, 7));
      addTearDown(() async {
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final settings = await _makePairedSettings();
      final bridge = NoopPlatformBridge(
        nativeDeviceName: 'Test-Phone',
        defaultReceiveDirectory: tmpDir.path,
      );
      bridge.nativeTempCacheBytes = 4096;

      final router = TransferRouter(
        settingsStore: InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
        autoStart: false,
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      expect(await router.getTempCacheBytes(), equals(4096 + 1024));
      final freed = await router.clearTempCache();
      expect(freed, equals(4096 + 1024));
      expect(await stalePart.exists(), isFalse);
      expect(await router.getTempCacheBytes(), equals(0));

      await router.setCustomReceiveDirectory(customDir);
      expect(router.customReceiveDirectory, equals(customDir));
      expect(await router.describeReceiveDirectory(), equals(customDir));
      expect(router.settings.trustedPeers.containsKey('peer-pc-01'), isTrue);
      expect(router.settings.pairKey, equals(settings.pairKey));
    });

    test('app/lib/ contains zero occurrences of restricted app names (微信 / 浏览器)', () async {
      final libDir = Directory('lib');
      expect(await libDir.exists(), isTrue);
      await for (final entity in libDir.list(recursive: true)) {
        if (entity is File && entity.path.endsWith('.dart')) {
          final content = await entity.readAsString();
          expect(content.contains('微信'), isFalse, reason: 'Found 微信 in ${entity.path}');
          expect(content.contains('浏览器'), isFalse, reason: 'Found 浏览器 in ${entity.path}');
        }
      }
    });

    testWidgets('Dual-mode PairingSheet (8-digit code tab + Email account tab with device list, 6-digit safety code, one-tap pair & logout)', (tester) async {
      final settings = await _makePairedSettings(
        relayUrl: 'wss://relay.example.com/ws',
      );
      final cipher = AesGcmPayloadCipher();
      final otherSeed = AppSettings.generateSigningSeed();
      final otherPub = await cipher.derivePublicKey(otherSeed);
      final otherAgree = AppSettings.generateAgreementSeed();

      final router = _TestTransferRouter(
        settingsStore: InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(nativeDeviceName: 'Test-Phone'),
      );
      router.seededAccountDevices = [
        AccountDevice(
          deviceId: 'acct-laptop-01',
          deviceName: 'Home-Laptop',
          platform: DevicePlatform.windows,
          publicKey: otherPub,
          agreementKey: otherAgree,
        ),
      ];
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      await tester.pumpWidget(
        FotaApp(
          router: router,
          showDesktopOptionsOverride: false,
          showAndroidOptionsOverride: true,
        ),
      );
      await tester.pumpAndSettle();

      // Open pairing sheet from AppBar
      await tester.tap(find.text('配对码'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('pairing_tab_code')), findsOneWidget);
      expect(find.byKey(const ValueKey('pairing_tab_account')), findsOneWidget);
      expect(find.byKey(const ValueKey('pair_code_input')), findsOneWidget);

      // Switch to Email Account tab
      await tester.tap(find.byKey(const ValueKey('pairing_tab_account')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('account_email_input')), findsOneWidget);

      // Request OTP + verify login
      await tester.enterText(
        find.byKey(const ValueKey('account_email_input')),
        'user@example.com',
      );
      await tester.tap(find.byKey(const ValueKey('account_request_code_btn')));
      await tester.pumpAndSettle();
      expect(router.requestedAccountEmails, equals(['user@example.com']));

      await tester.enterText(
        find.byKey(const ValueKey('account_code_input')),
        '123456',
      );
      await tester.tap(find.byKey(const ValueKey('account_verify_btn')));
      await tester.pumpAndSettle();

      expect(router.isAccountLoggedIn, isTrue);
      expect(find.text('Home-Laptop'), findsOneWidget);
      expect(find.textContaining('安全码 '), findsOneWidget);

      // One-tap pair
      await tester.tap(find.byKey(const ValueKey('account_pair_acct-laptop-01')));
      await tester.pumpAndSettle();
      expect(router.pairedAccountDeviceIds, equals(['acct-laptop-01']));
      expect(router.settings.trustedPeers.containsKey('acct-laptop-01'), isTrue);
    });

    testWidgets('AccountLoginTab displays pending invites with safety code, supports reject, and prompts before replacing current pairing group', (tester) async {
      final base = await _makePairedSettings(
        relayUrl: 'wss://relay.example.com/ws',
      );
      final settings = base.copyWith(
        accountEmail: 'user@example.com',
        accountToken: 'tok-abc',
      );
      final cipher = AesGcmPayloadCipher();
      final invPub1 = await cipher.derivePublicKey(AppSettings.generateSigningSeed());
      final invPub2 = await cipher.derivePublicKey(AppSettings.generateSigningSeed());

      final router = _TestTransferRouter(
        settingsStore: InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(nativeDeviceName: 'Test-Phone'),
      );
      router.seededPendingInvites = [
        PendingAccountInvite(
          fromDeviceId: 'inv-reject-01',
          fromDeviceName: 'Unknown-Tablet',
          platform: DevicePlatform.android,
          publicKey: invPub1,
          safetyCode: '11223 34455 66778 89900',
          inviteToken: 'fota2:dummy1',
          createdAtMs: DateTime.now().millisecondsSinceEpoch,
          willReplaceCurrentGroup: true,
        ),
        PendingAccountInvite(
          fromDeviceId: 'inv-accept-02',
          fromDeviceName: 'Work-Desktop',
          platform: DevicePlatform.windows,
          publicKey: invPub2,
          safetyCode: '65432 10987 65432 10987',
          inviteToken: 'fota2:dummy2',
          createdAtMs: DateTime.now().millisecondsSinceEpoch,
          willReplaceCurrentGroup: true,
        ),
      ];
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      await tester.pumpWidget(
        FotaApp(
          router: router,
          showDesktopOptionsOverride: false,
          showAndroidOptionsOverride: true,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('配对码'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('pairing_tab_account')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('account_pending_invites_section')), findsOneWidget);
      expect(find.text('待确认的配对邀请'), findsOneWidget);
      expect(find.text('Unknown-Tablet'), findsOneWidget);
      expect(find.text('安全码 11223 34455 66778 89900'), findsOneWidget);
      expect(find.text('Work-Desktop'), findsOneWidget);
      expect(find.text('安全码 65432 10987 65432 10987'), findsOneWidget);

      // Reject first invite
      await tester.tap(find.byKey(const ValueKey('account_reject_invite_inv-reject-01')));
      await tester.pumpAndSettle();
      expect(router.rejectedInviteIds, equals(['inv-reject-01']));
      expect(find.text('Unknown-Tablet'), findsNothing);

      // Accept second invite -> must prompt replace-group dialog first
      await tester.tap(find.byKey(const ValueKey('account_accept_invite_inv-accept-02')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('account_replace_group_dialog')), findsOneWidget);
      expect(find.textContaining('将替换当前配对组'), findsOneWidget);
      expect(router.acceptedInviteIds, isEmpty);

      // Confirm replace -> accepts invite
      await tester.tap(find.byKey(const ValueKey('account_confirm_replace_btn')));
      await tester.pumpAndSettle();
      expect(router.acceptedInviteIds, equals(['inv-accept-02']));
    });

    test('InboundTransferGuard verifies signed inbox_text within 72h and deduplicates repeated deliveries', () async {
      final cipher = AesGcmPayloadCipher();
      final roomId = AppSettings.generateRoomId();
      final pairKey = AppSettings.generatePairKey();
      final senderSeed = AppSettings.generateSigningSeed();
      final senderPub = await cipher.derivePublicKey(senderSeed);
      final receiverSeed = AppSettings.generateSigningSeed();
      const senderId = 'sender-device-01';
      const receiverId = 'receiver-device-01';

      final receiverSettings = AppSettings(
        deviceId: receiverId,
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: receiverSeed,
        deviceName: 'Receiver',
        roomId: roomId,
        pairKey: pairKey,
        relayUrl: 'wss://relay.example.com/ws',
        trustedPeers: <String, TrustedPeer>{
          senderId: TrustedPeer(
            deviceId: senderId,
            publicKey: senderPub,
            displayName: 'Sender-PC',
            platform: DevicePlatform.windows,
          ),
        },
      );

      final now = DateTime.utc(2026, 12, 10, 12, 0, 0);
      final sentAtMs =
          now.subtract(const Duration(hours: 24)).millisecondsSinceEpoch;
      const transferId = 'inbox-msg-001';
      final metadata = TransferAuthMetadata(
        protocolVersion: ProtocolConstants.protocolVersion,
        roomId: roomId,
        senderId: senderId,
        recipientId: receiverId,
        transferId: transferId,
        kind: 'inbox_text',
        sentAtMs: sentAtMs,
      );
      final envelope = await cipher.encryptText(
        plaintext: 'Offline hello from 24h ago',
        pairKey: pairKey,
        metadata: metadata,
      );
      final signature = await cipher.signTransfer(
        signingSeed: senderSeed,
        metadata: metadata,
        envelope: envelope,
      );

      final message = <String, dynamic>{
        'protocolVersion': ProtocolConstants.protocolVersion,
        'encrypted': true,
        'roomId': roomId,
        'id': transferId,
        'senderId': senderId,
        'recipientId': receiverId,
        'kind': 'inbox_text',
        'sentAtMs': sentAtMs,
        'senderSignature': signature,
        'envelope': envelope.toJson(),
      };

      final guard = InboundTransferGuard(
        cipher: cipher,
        replayStore: InMemoryReplayStore(),
        clock: () => now,
      );

      final first = await guard.verifyAndAcceptInbox(
        message: message,
        settings: receiverSettings,
        authenticatedOuterSenderId: senderId,
      );
      expect(first.status, equals(InboundStatus.accepted));
      expect(first.record?.content, equals('Offline hello from 24h ago'));
      expect(first.record?.peerDeviceId, equals(senderId));

      // Duplicate delivery must be deduplicated
      final second = await guard.verifyAndAcceptInbox(
        message: message,
        settings: receiverSettings,
        authenticatedOuterSenderId: senderId,
      );
      expect(second.status, equals(InboundStatus.duplicate));
    });

    testWidgets('C3: AccountLoginTab refresh pulls new pending account invites while foregrounded', (tester) async {
      final base = await _makePairedSettings(
        relayUrl: 'wss://relay.example.com/ws',
      );
      final settings = base.copyWith(
        accountEmail: 'user@example.com',
        accountToken: 'tok-c3',
      );
      final cipher = AesGcmPayloadCipher();
      final invPub = await cipher.derivePublicKey(AppSettings.generateSigningSeed());

      final router = _TestTransferRouter(
        settingsStore: InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(nativeDeviceName: 'Test-Phone'),
      );
      var allowNewInvite = false;
      router.onSyncAccountInvites = () async {
        if (allowNewInvite && router.seededPendingInvites.isEmpty) {
          router.seededPendingInvites = [
            PendingAccountInvite(
              fromDeviceId: 'inv-live-01',
              fromDeviceName: 'Studio-Mac',
              platform: DevicePlatform.macos,
              publicKey: invPub,
              safetyCode: '98765 43210 98765 43210',
              inviteToken: 'fota2:live',
              createdAtMs: DateTime.now().millisecondsSinceEpoch,
              willReplaceCurrentGroup: true,
            ),
          ];
          return 1;
        }
        return 0;
      };
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      await tester.pumpWidget(
        FotaApp(
          router: router,
          showDesktopOptionsOverride: false,
          showAndroidOptionsOverride: true,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('配对码'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('pairing_tab_account')));
      await tester.pumpAndSettle();

      // Initial load synced with 0 invites.
      expect(find.byKey(const ValueKey('account_pending_invites_section')), findsNothing);

      // New invite arrives while both devices stay foregrounded; tapping refresh pulls and displays it.
      final callsBeforeRefresh = router.syncAccountInvitesCalls;
      allowNewInvite = true;
      await tester.tap(find.byKey(const ValueKey('account_refresh_devices_btn')));
      await tester.pumpAndSettle();
      expect(router.syncAccountInvitesCalls, greaterThan(callsBeforeRefresh));
      expect(find.byKey(const ValueKey('account_pending_invites_section')), findsOneWidget);
      expect(find.text('Studio-Mac'), findsOneWidget);
      expect(find.text('安全码 98765 43210 98765 43210'), findsOneWidget);
    });

    testWidgets('C4: SettingsPage exposes independent Android notification permission button without autoStartOnBoot and handles denial/grant', (tester) async {
      final settings = await _makePairedSettings();
      final bridge = NoopPlatformBridge(nativeDeviceName: 'Test-Phone')
        ..notificationPermissionGranted = false
        ..nextNotificationPermissionRequestResult = false;

      final router = _TestTransferRouter(
        settingsStore: InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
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

      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('settings_request_notification_btn')),
        200,
      );
      expect(router.settings.autoStartOnBoot, isFalse);
      expect(find.byKey(const ValueKey('settings_request_notification_btn')), findsOneWidget);

      // First tap: denied -> shows hint and does not touch autoStartOnBoot.
      await tester.tap(find.byKey(const ValueKey('settings_request_notification_btn')));
      await tester.pumpAndSettle();
      expect(bridge.requestNotificationPermissionCallCount, 1);
      expect(find.byKey(const ValueKey('settings_notification_denied_hint')), findsOneWidget);
      expect(router.settings.autoStartOnBoot, isFalse);

      // Second tap: granted -> button replaced with 已开启 badge.
      bridge.nextNotificationPermissionRequestResult = true;
      await tester.tap(find.byKey(const ValueKey('settings_request_notification_btn')));
      await tester.pumpAndSettle();
      expect(bridge.requestNotificationPermissionCallCount, 2);
      expect(find.byKey(const ValueKey('settings_request_notification_btn')), findsNothing);
      expect(find.text('已开启'), findsOneWidget);
      expect(router.settings.autoStartOnBoot, isFalse);
    });

    testWidgets('F1 & F3: PeerTransferPage clipboard button sends file payload to locked peer and text send preserves new edits typed in flight', (tester) async {
      final settings = await _makePairedSettings(
        peerId: 'peer-pc-01',
        peerName: 'Office-PC',
      );
      final bridge = NoopPlatformBridge(nativeDeviceName: 'Test-Phone');
      final router = _TestTransferRouter(
        settingsStore: InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      await tester.pumpWidget(
        MaterialApp(
          home: PeerTransferPage(router: router, peerDeviceId: 'peer-pc-01'),
        ),
      );
      await tester.pumpAndSettle();

      // F1: Clipboard holds a file attachment -> tapping 剪贴板 sends file to peer-pc-01.
      bridge.nextClipboardPayload = const ClipboardPayload(
        file: SharedFileAttachment(
          path: '/cache/clip_intake/clip.png',
          fileName: 'clip.png',
          sizeBytes: 2048,
          mimeType: 'image/png',
        ),
      );
      await tester.tap(find.byKey(const ValueKey('peer_send_clipboard_btn')));
      await tester.pumpAndSettle();
      expect(bridge.lastReadClipboardMaterializeFile, isTrue);
      expect(router.sentFilesToPeerCalls.length, 1);
      expect(router.sentFilesToPeerCalls.first.peerId, 'peer-pc-01');
      expect(router.sentFilesToPeerCalls.first.files.first.fileName, 'clip.png');

      // F3: Typing new content while sendTextToPeer is in flight must not be cleared on completion.
      final gate = Completer<SendResult>();
      router.nextSendTextCompleter = gate;
      await tester.enterText(
        find.byKey(const ValueKey('peer_text_input')),
        'first message',
      );
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pump();

      // User types a new draft while first send is still in flight.
      await tester.enterText(
        find.byKey(const ValueKey('peer_text_input')),
        'second draft in progress',
      );
      await tester.pump();

      gate.complete(const SendResult(message: '文字已发送', deliveredCount: 1));
      await tester.pumpAndSettle();

      final field = tester.widget<TextField>(
        find.byKey(const ValueKey('peer_text_input')),
      );
      expect(field.controller?.text, 'second draft in progress');
    });

    testWidgets('F4: FotaApp cold-start notification tap with empty history navigates directly to PeerTransferPage via encoded JSON payload', (tester) async {
      final settings = await _makePairedSettings(
        peerId: 'peer-pc-01',
        peerName: 'Office-PC',
      );
      final bridge = NoopPlatformBridge(nativeDeviceName: 'Test-Phone');
      final router = _TestTransferRouter(
        settingsStore: InMemorySettingsStore(settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);
      expect(router.history, isEmpty);

      await tester.pumpWidget(
        FotaApp(
          router: router,
          showDesktopOptionsOverride: false,
          showAndroidOptionsOverride: true,
        ),
      );
      await tester.pumpAndSettle();

      bridge.pendingNotificationTap = jsonEncode({
        'id': 'cold-notif-1',
        'peerId': 'peer-pc-01',
        'path': '/received/doc.pdf',
      });
      await bridge.pollNotificationTap();
      await tester.pumpAndSettle();

      expect(find.byType(PeerTransferPage), findsOneWidget);
      expect(find.byKey(const ValueKey('peer_page_title')), findsOneWidget);
      expect(find.text('Office-PC'), findsWidgets);
    });
  });
}
