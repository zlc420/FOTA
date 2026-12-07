import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fota_app/core/config/app_config.dart';
import 'package:fota_app/core/crypto/payload_cipher.dart';
import 'package:fota_app/core/models/models.dart';
import 'package:fota_app/core/platform/platform_bridge.dart';
import 'package:fota_app/core/storage/clipboard_sync_store.dart';
import 'package:fota_app/core/storage/replay_store.dart';
import 'package:fota_app/core/storage/settings_store.dart';
import 'package:fota_app/services/file_transfer/file_transfer_manager.dart';
import 'package:fota_app/services/lan_transfer/lan_transfer_service.dart';
import 'package:fota_app/services/router/inbound_guard.dart';
import 'package:fota_app/services/router/transfer_router.dart';

class _DelayedLoadSettingsStore implements SettingsStore {
  _DelayedLoadSettingsStore(this._stored, this.loadGate);

  AppSettings _stored;
  final Completer<void> loadGate;

  @override
  Future<AppSettings> loadOrCreate() async {
    await loadGate.future;
    return _stored;
  }

  @override
  Future<void> save(AppSettings settings) async {
    _stored = settings;
  }

  @override
  Future<AppSettings> resetCredentials() async => _stored;
}

AppSettings _settings(String name) => AppSettings(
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

class _Pair {
  _Pair({
    required this.phone,
    required this.pc,
    required this.phoneBridge,
    required this.pcBridge,
    required this.phoneClipboardWrites,
    required this.pcClipboardWrites,
  });

  final TransferRouter phone;
  final TransferRouter pc;
  final NoopPlatformBridge phoneBridge;
  final NoopPlatformBridge pcBridge;
  final List<String> phoneClipboardWrites;
  final List<String> pcClipboardWrites;
  String? phoneClipboard;
  String? pcClipboard;
}

Future<_Pair> _createPairedRouters(Directory tempDir) async {
  final phoneSettings = _settings('Honor 7');
  final pcSettings = _settings('DESKTOP-FH0ELJI');
  final phoneBridge = NoopPlatformBridge(
    defaultReceiveDirectory: '${tempDir.path}/phone_rx',
  );
  final pcBridge = NoopPlatformBridge(
    defaultReceiveDirectory: '${tempDir.path}/pc_rx',
  );
  final phoneWrites = <String>[];
  final pcWrites = <String>[];
  late final _Pair pair;
  final phone = TransferRouter(
    initialSettings: phoneSettings,
    settingsStore: InMemorySettingsStore(phoneSettings),
    replayStore: InMemoryReplayStore(),
    platformBridge: phoneBridge,
    clipboardSyncStore: InMemoryClipboardSyncStore(),
    clipboardReader: () async => pair.phoneClipboard,
    clipboardWriter: (text) async {
      phoneWrites.add(text);
      pair.phoneClipboard = text;
    },
    primeClipboardOnStart: false,
    sharedAutoSendPeerWait: const Duration(seconds: 3),
    autoStart: false,
  );
  final pc = TransferRouter(
    initialSettings: pcSettings,
    settingsStore: InMemorySettingsStore(pcSettings),
    replayStore: InMemoryReplayStore(),
    platformBridge: pcBridge,
    clipboardSyncStore: InMemoryClipboardSyncStore(),
    clipboardReader: () async => pair.pcClipboard,
    clipboardWriter: (text) async {
      pcWrites.add(text);
      pair.pcClipboard = text;
    },
    primeClipboardOnStart: false,
    sharedAutoSendPeerWait: const Duration(seconds: 3),
    autoStart: false,
  );
  pair = _Pair(
    phone: phone,
    pc: pc,
    phoneBridge: phoneBridge,
    pcBridge: pcBridge,
    phoneClipboardWrites: phoneWrites,
    pcClipboardWrites: pcWrites,
  );
  await phone.initialize();
  await pc.initialize();
  final code = pc.activePairingCode!.code;
  await phone.pairWithCode(
    code,
    extraDiscoveryPorts: [pc.lanDiscoveryBoundPort!],
  );
  await Future<void>.delayed(const Duration(milliseconds: 150));
  expect(phone.isPaired, isTrue);
  expect(pc.isPaired, isTrue);
  return pair;
}

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 8),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 40));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('P4 real-device fixes', () {
    test('paired share intake auto-sends files and text without a tap; '
        'unpaired intake keeps the draft', () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_p4_share_');
      addTearDown(() => tempDir.delete(recursive: true));
      final pair = await _createPairedRouters(tempDir);
      addTearDown(pair.phone.dispose);
      addTearDown(pair.pc.dispose);

      final notices = <String>[];
      final sub = pair.phone.notices.listen(notices.add);
      addTearDown(sub.cancel);

      // Shared photo (multi-chunk) from the gallery:
      final photo = File('${tempDir.path}/IMG_2024.jpg');
      final bytes = List<int>.generate(700 * 1024, (i) => (i * 31) & 0xff);
      await photo.writeAsBytes(bytes);
      pair.phoneBridge.pushSharedFileForTest(
        SharedFileAttachment(
          path: photo.path,
          fileName: 'IMG_2024.jpg',
          mimeType: 'image/jpeg',
          sizeBytes: bytes.length,
        ),
      );

      await _waitUntil(
        () => pair.pc.history.any(
          (r) => r.kind == TransferKind.file && r.fileName == 'IMG_2024.jpg',
        ),
        timeout: const Duration(seconds: 20),
      );
      await _waitUntil(() => !pair.phone.isAutoSending);
      expect(pair.phone.pendingSharedFileDraft, isNull);
      expect(notices.any((n) => n.startsWith('已自动发送')), isTrue);
      final received = pair.pc.history.firstWhere(
        (r) => r.fileName == 'IMG_2024.jpg',
      );
      expect(await File(received.savedPath!).readAsBytes(), equals(bytes));

      // Shared text:
      pair.phoneBridge.pushSharedTextForTest('分享过来的文字');
      await _waitUntil(
        () => pair.pc.history.any((r) => r.content == '分享过来的文字'),
      );
      await _waitUntil(() => !pair.phone.isAutoSending);
      expect(pair.phone.pendingSharedDraft, isNull);

      // An unpaired router keeps the draft for manual handling:
      final loneBridge = NoopPlatformBridge(
        defaultReceiveDirectory: '${tempDir.path}/lone_rx',
      );
      final loneSettings = _settings('Lonely');
      final lone = TransferRouter(
        initialSettings: loneSettings,
        settingsStore: InMemorySettingsStore(loneSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: loneBridge,
        clipboardSyncStore: InMemoryClipboardSyncStore(),
        clipboardReader: () async => null,
        clipboardWriter: (_) async {},
        primeClipboardOnStart: false,
        autoStart: false,
      );
      addTearDown(lone.dispose);
      await lone.initialize(startNetwork: false);
      loneBridge.pushSharedTextForTest('未配对时保留');
      await _waitUntil(() => lone.pendingSharedDraft != null);
      expect(lone.consumeSharedDraft(), equals('未配对时保留'));
    });

    test('clipboard auto-sync sends newly copied text once, never echoes '
        'received text back, and primes a startup baseline', () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_p4_clip_');
      addTearDown(() => tempDir.delete(recursive: true));
      final pair = await _createPairedRouters(tempDir);
      addTearDown(pair.phone.dispose);
      addTearDown(pair.pc.dispose);

      // Copy on PC -> event-driven check sends it to the phone.
      pair.pcClipboard = '电脑上复制的文字';
      pair.pcBridge.triggerClipboardCheckForTest();
      await _waitUntil(
        () => pair.phone.history.any((r) => r.content == '电脑上复制的文字'),
      );
      // Phone writes the received text into its clipboard automatically.
      await _waitUntil(
        () => pair.phoneClipboardWrites.contains('电脑上复制的文字'),
      );

      // Same clipboard content again -> no duplicate send.
      pair.pcBridge.triggerClipboardCheckForTest();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(
        pair.phone.history.where((r) => r.content == '电脑上复制的文字').length,
        equals(1),
      );

      // Phone regains focus with the received text on its clipboard -> it must
      // NOT bounce the text back to the PC.
      final pcHistoryBefore = pair.pc.history.length;
      pair.phoneBridge.triggerClipboardCheckForTest();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(pair.pc.history.length, equals(pcHistoryBefore));

      // A new copy on the phone is sent on the next focus check.
      pair.phoneClipboard = '手机上复制的新文字';
      pair.phoneBridge.triggerClipboardCheckForTest();
      await _waitUntil(
        () => pair.pc.history.any((r) => r.content == '手机上复制的新文字'),
      );

      // Disabled sync -> nothing is sent.
      await pair.pc.updateSettings(
        pair.pc.settings.copyWith(clipboardSync: false),
        restartNetwork: false,
      );
      pair.pcClipboard = '关闭同步后复制';
      pair.pcBridge.triggerClipboardCheckForTest();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(
        pair.phone.history.any((r) => r.content == '关闭同步后复制'),
        isFalse,
      );

      // Desktop startup baseline: text already on the clipboard before launch
      // is recorded as synced (never pushed), and a new copy made while no
      // paired device is reachable is kept pending (digest untouched).
      final baseSettings = pair.pc.settings.copyWith(clipboardSync: true);
      String? clip = '启动前就在剪贴板里的文字';
      final primedStore = InMemoryClipboardSyncStore();
      final primed = TransferRouter(
        initialSettings: baseSettings.copyWith(
          deviceId: AppSettings.generateDeviceId(),
        ),
        settingsStore: InMemorySettingsStore(baseSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: '${tempDir.path}/primed_rx',
        ),
        clipboardSyncStore: primedStore,
        clipboardReader: () async => clip,
        clipboardWriter: (_) async {},
        primeClipboardOnStart: true,
        autoStart: false,
      );
      addTearDown(primed.dispose);
      await primed.initialize(startNetwork: false);
      final baseline = await primedStore.readDigest();
      expect(baseline, isNotNull);
      clip = '启动后新复制';
      primed.requestClipboardSync();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(await primedStore.readDigest(), equals(baseline));
    });

    test('Codex PR#7: failed clipboard delivery keeps the text eligible, '
        'deferred sync retries when the peer reappears, the switch is '
        'authoritative and pairing changes cancel pending auto-sends',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_p4_codex_');
      addTearDown(() => tempDir.delete(recursive: true));
      final pair = await _createPairedRouters(tempDir);
      addTearDown(pair.phone.dispose);
      addTearDown(pair.pc.dispose);
      final pcId = pair.pc.settings.deviceId;

      // 1. Peer vanished (no reachable device, no last-known address): the
      //    copy is deferred and sent automatically once the PC announces again.
      pair.phone.debugForgetLanPeer(pcId);
      expect(
        pair.phone.peers.any((p) => p.deviceId == pcId && p.isLanReachable),
        isFalse,
      );
      pair.phoneClipboard = '离线时复制的文字';
      pair.phoneBridge.triggerClipboardCheckForTest();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        pair.pc.history.any((r) => r.content == '离线时复制的文字'),
        isFalse,
      );
      // The PC's next discovery announcement arrives:
      pair.phone.debugInjectLanPeer(
        PeerDevice(
          deviceId: pcId,
          deviceName: pair.pc.settings.deviceName,
          platform: DevicePlatform.windows,
          lanAddress: '127.0.0.1',
          lanPort: pair.pc.lanBoundPort,
          lanLastSeen: DateTime.now(),
        ),
      );
      await _waitUntil(
        () => pair.pc.history.any((r) => r.content == '离线时复制的文字'),
        timeout: const Duration(seconds: 20),
      );

      // 2. The new switch is authoritative even if the legacy flag is set.
      await pair.phone.updateSettings(
        pair.phone.settings.copyWith(
          clipboardSync: false,
          autoCopyIncomingText: true,
        ),
        restartNetwork: false,
      );
      final writesBefore = pair.phoneClipboardWrites.length;
      final r = await pair.pc.sendText('不应写入手机剪贴板');
      expect(r.deliveredCount, equals(1));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(pair.phoneClipboardWrites.length, equals(writesBefore));
      await pair.phone.updateSettings(
        pair.phone.settings.copyWith(clipboardSync: true),
        restartNetwork: false,
      );

      // 3. Delivery failure must not mark the text as synced: every later
      //    check retries it.
      final phoneNotices = <String>[];
      final sub = pair.phone.notices.listen(phoneNotices.add);
      addTearDown(sub.cancel);
      pair.pc.dispose();
      pair.phoneClipboard = '发送失败的文字';
      pair.phoneBridge.triggerClipboardCheckForTest();
      await _waitUntil(
        () => phoneNotices.where((n) => n.startsWith('剪贴板同步失败')).length == 1,
        timeout: const Duration(seconds: 20),
      );
      pair.phoneBridge.triggerClipboardCheckForTest();
      await _waitUntil(
        () => phoneNotices.where((n) => n.startsWith('剪贴板同步失败')).length == 2,
        timeout: const Duration(seconds: 20),
      );

      // 4. A pairing change during the reachability wait keeps the share as a
      //    draft instead of sending it to the newly paired device.
      final waitSettings = _settings('Waiting-Phone');
      final peerPub = await AesGcmPayloadCipher().derivePublicKey(
        AppSettings.generateSigningSeed(),
      );
      final offlineId = AppSettings.generateDeviceId();
      final withOfflinePeer = waitSettings.copyWith(
        trustedPeers: {
          offlineId: TrustedPeer(
            deviceId: offlineId,
            publicKey: peerPub,
            displayName: 'Offline-PC',
          ),
        },
      );
      final waitBridge = NoopPlatformBridge(
        defaultReceiveDirectory: '${tempDir.path}/wait_rx',
      );
      final waiting = TransferRouter(
        initialSettings: withOfflinePeer,
        settingsStore: InMemorySettingsStore(withOfflinePeer),
        replayStore: InMemoryReplayStore(),
        platformBridge: waitBridge,
        clipboardSyncStore: InMemoryClipboardSyncStore(),
        clipboardReader: () async => null,
        clipboardWriter: (_) async {},
        primeClipboardOnStart: false,
        sharedAutoSendPeerWait: const Duration(seconds: 2),
        autoStart: false,
      );
      addTearDown(waiting.dispose);
      await waiting.initialize(startNetwork: false);
      waitBridge.pushSharedTextForTest('只发给原设备');
      await _waitUntil(() => waiting.isAutoSending);
      await waiting.unpairPeer(offlineId);
      await _waitUntil(() => !waiting.isAutoSending);
      expect(waiting.consumeSharedDraft(), equals('只发给原设备'));
    });

    test('LAN file send retries a dropped chunk and surfaces the receiver '
        'rejection reason', () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_p4_retry_');
      addTearDown(() => tempDir.delete(recursive: true));
      final pair = await _createPairedRouters(tempDir);
      final phoneSettings = pair.phone.settings;
      final pcSettings = pair.pc.settings;
      pair.phone.dispose();
      pair.pc.dispose();

      final cipher = AesGcmPayloadCipher();
      final received = <TransferRecord>[];
      final rejections = <String>[];
      final receiver = LanTransferService(
        cipher: cipher,
        inboundGuard: InboundTransferGuard(
          cipher: cipher,
          replayStore: InMemoryReplayStore(),
        ),
        inboundFileCoordinator: InboundFileCoordinator(
          cipher: cipher,
          replayStore: InMemoryReplayStore(),
          receiveDirectoryProvider: () async => '${tempDir.path}/rx',
        ),
        onIncomingTransfer: (r, _) => received.add(r),
        onInboundFileRejected: rejections.add,
      );
      await receiver.start(pcSettings.copyWith(httpPort: 0));
      addTearDown(receiver.stop);

      // Flaky proxy: drops the 2nd file chunk once (simulating a lost Wi-Fi
      // frame), forwards everything else to the real receiver.
      var fileChunkRequests = 0;
      var alwaysReject = false;
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => proxy.close(force: true));
      final forwardClient = HttpClient();
      addTearDown(() => forwardClient.close(force: true));
      proxy.listen((req) async {
        final body = await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
        if (req.uri.path == '/api/v1/file-chunk') {
          fileChunkRequests++;
          if (alwaysReject) {
            req.response
              ..statusCode = HttpStatus.forbidden
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({
                'status': 'rejected',
                'reason': 'receiver storage error (os error 32)',
              }));
            await req.response.close();
            return;
          }
          if (fileChunkRequests == 2) {
            req.response.statusCode = HttpStatus.serviceUnavailable;
            await req.response.close();
            return;
          }
        }
        final out = await forwardClient.openUrl(
          req.method,
          Uri.parse('http://127.0.0.1:${receiver.boundPort}${req.uri}'),
        );
        out.headers.contentType = req.headers.contentType;
        out.add(body);
        final resp = await out.close();
        req.response.statusCode = resp.statusCode;
        req.response.headers.contentType = resp.headers.contentType;
        await req.response.addStream(resp);
        await req.response.close();
      });

      final sender = LanTransferService(
        cipher: cipher,
        inboundGuard: InboundTransferGuard(
          cipher: cipher,
          replayStore: InMemoryReplayStore(),
        ),
        onIncomingTransfer: (_, _) {},
        fileChunkRetryDelay: const Duration(milliseconds: 20),
      );
      final peer = PeerDevice(
        deviceId: pcSettings.deviceId,
        deviceName: pcSettings.deviceName,
        platform: DevicePlatform.windows,
        lanAddress: '127.0.0.1',
        lanPort: proxy.port,
        lanLastSeen: DateTime.now(),
      );

      final file = File('${tempDir.path}/big.bin');
      final bytes = List<int>.generate(600 * 1024, (i) => (i * 7) & 0xff);
      await file.writeAsBytes(bytes);
      final prepared = await PreparedOutboundFile.prepare(
        file: file,
        cipher: cipher,
      );
      expect(prepared.totalChunks, greaterThan(2));

      final ok = await sender.sendFileDirect(
        settings: phoneSettings,
        peer: peer,
        transferId: 'tx-p4-retry-1',
        preparedFile: prepared,
      );
      expect(ok, isTrue);
      expect(fileChunkRequests, equals(prepared.totalChunks + 1));
      expect(received.single.fileName, equals('big.bin'));
      expect(
        await File(received.single.savedPath!).readAsBytes(),
        equals(bytes),
      );

      // Persistent receiver-side failure: the reason reaches the sender.
      alwaysReject = true;
      final failed = await sender.sendFileDirect(
        settings: phoneSettings,
        peer: peer,
        transferId: 'tx-p4-reject-2',
        preparedFile: prepared,
      );
      expect(failed, isFalse);
      final reason = sender.takeFailureReason('tx-p4-reject-2');
      expect(reason, contains('receiver storage error'));
    });

    test('early cold-start focus event before settings finish loading is '
        'deferred (not dropped) on Android and still respects primed baseline '
        'on desktop', () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_p4_cold_');
      addTearDown(() => tempDir.delete(recursive: true));
      final pair = await _createPairedRouters(tempDir);
      final phoneSaved = pair.phone.settings;
      pair.phone.dispose();
      addTearDown(pair.pc.dispose);

      // 1. Android cold start: onWindowFocused fires BEFORE loadOrCreate() finishes.
      final loadGate = Completer<void>();
      final coldBridge = NoopPlatformBridge(
        defaultReceiveDirectory: '${tempDir.path}/cold_phone_rx',
      );
      String? coldClip = '冷启动前刚复制的文字';
      final coldPhone = TransferRouter(
        settingsStore: _DelayedLoadSettingsStore(phoneSaved, loadGate),
        replayStore: InMemoryReplayStore(),
        platformBridge: coldBridge,
        clipboardSyncStore: InMemoryClipboardSyncStore(),
        clipboardReader: () async => coldClip,
        clipboardWriter: (_) async {},
        primeClipboardOnStart: false,
        autoStart: false,
      );
      addTearDown(coldPhone.dispose);

      final initFuture = coldPhone.initialize();
      // Window focus arrives while loadOrCreate() is still pending:
      coldBridge.triggerClipboardCheckForTest();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(
        pair.pc.history.any((r) => r.content == '冷启动前刚复制的文字'),
        isFalse,
      );

      // Unblock settings load; peer discovery then triggers delivery without
      // needing a second window-focus event:
      loadGate.complete();
      await initFuture;
      coldPhone.debugInjectLanPeer(
        PeerDevice(
          deviceId: pair.pc.settings.deviceId,
          deviceName: pair.pc.settings.deviceName,
          platform: DevicePlatform.windows,
          lanAddress: '127.0.0.1',
          lanPort: pair.pc.lanBoundPort,
          lanLastSeen: DateTime.now(),
        ),
      );
      await _waitUntil(
        () => pair.pc.history.any((r) => r.content == '冷启动前刚复制的文字'),
      );

      // 2. Desktop cold start with primeClipboardOnStart: true: an early
      //    clipboard event queued before initialize() primes the baseline must
      //    NOT send pre-existing clipboard text.
      final desktopGate = Completer<void>();
      final desktopBridge = NoopPlatformBridge(
        defaultReceiveDirectory: '${tempDir.path}/cold_desk_rx',
      );
      const preExisting = '桌面启动前已有的剪贴板内容';
      final coldDesktop = TransferRouter(
        settingsStore: _DelayedLoadSettingsStore(phoneSaved, desktopGate),
        replayStore: InMemoryReplayStore(),
        platformBridge: desktopBridge,
        clipboardSyncStore: InMemoryClipboardSyncStore(),
        clipboardReader: () async => preExisting,
        clipboardWriter: (_) async {},
        primeClipboardOnStart: true,
        autoStart: false,
      );
      addTearDown(coldDesktop.dispose);
      final deskInit = coldDesktop.initialize(startNetwork: false);
      desktopBridge.triggerClipboardCheckForTest();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      desktopGate.complete();
      await deskInit;
      coldDesktop.debugInjectLanPeer(
        PeerDevice(
          deviceId: pair.pc.settings.deviceId,
          deviceName: pair.pc.settings.deviceName,
          platform: DevicePlatform.windows,
          lanAddress: '127.0.0.1',
          lanPort: pair.pc.lanBoundPort,
          lanLastSeen: DateTime.now(),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        pair.pc.history.any((r) => r.content == preExisting),
        isFalse,
      );
    });

    test('rechecks pairing generation after probe before sending clipboard, '
        'preserves newer incoming digest during concurrent outbound send, and '
        'enforces UTF-8/UTF-16 escaping on Windows C++ title & tray strings',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_p4_r2_');
      addTearDown(() => tempDir.delete(recursive: true));
      final pair = await _createPairedRouters(tempDir);
      addTearDown(pair.phone.dispose);
      addTearDown(pair.pc.dispose);

      // 1. Concurrent bidirectional sync (Codex P2): incoming text updates the
      //    phone clipboard while the phone's outbound sendText is in flight;
      //    finishing the outbound send must NOT clobber the newer digest or
      //    echo the received text back.
      final outboundEnteredProxy = Completer<void>();
      final releaseOutbound = Completer<void>();
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => proxy.close(force: true));
      final forwardClient = HttpClient();
      addTearDown(() => forwardClient.close(force: true));
      final realPcPort = pair.pc.lanBoundPort!;

      proxy.listen((req) async {
        final body = await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
        if (req.uri.path == '/api/v1/transfer' &&
            !outboundEnteredProxy.isCompleted) {
          outboundEnteredProxy.complete();
          await releaseOutbound.future;
        }
        final out = await forwardClient.openUrl(
          req.method,
          Uri.parse('http://127.0.0.1:$realPcPort${req.uri}'),
        );
        out.headers.contentType = req.headers.contentType;
        out.add(body);
        final resp = await out.close();
        req.response.statusCode = resp.statusCode;
        req.response.headers.contentType = resp.headers.contentType;
        await req.response.addStream(resp);
        await req.response.close();
      });

      pair.phone.debugInjectLanPeer(
        PeerDevice(
          deviceId: pair.pc.settings.deviceId,
          deviceName: pair.pc.settings.deviceName,
          platform: DevicePlatform.windows,
          lanAddress: '127.0.0.1',
          lanPort: proxy.port,
          lanLastSeen: DateTime.now(),
        ),
      );

      pair.phoneClipboard = '手机先复制的旧文字';
      pair.phoneBridge.triggerClipboardCheckForTest();
      await outboundEnteredProxy.future;

      // While outbound sendText is paused in flight, PC delivers newer text:
      final inboundRes = await pair.pc.sendText('电脑并发发来的新文字');
      expect(inboundRes.deliveredCount, equals(1));
      await _waitUntil(
        () => pair.phoneClipboard == '电脑并发发来的新文字',
      );

      // Queue a follow-up clipboard check (as Windows WM_CLIPBOARDUPDATE does)
      // and release the older outbound send:
      pair.phoneBridge.triggerClipboardCheckForTest();
      releaseOutbound.complete();
      await _waitUntil(
        () => pair.pc.history.any((r) => r.content == '手机先复制的旧文字'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(
        pair.pc.history.where(
          (r) =>
              r.direction == TransferDirection.received &&
              r.content == '电脑并发发来的新文字',
        ),
        isEmpty,
      );

      // 2. Pairing rotation mid-probe (Codex P1): clipboard text read under the
      //    old pairing must NEVER be transmitted to a replacement device paired
      //    while _reviveTrustedPeersViaProbe() is awaiting its HTTP ping.
      final probeHit = Completer<void>();
      final releaseProbe = Completer<void>();
      final slowProbe = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => slowProbe.close(force: true));
      slowProbe.listen((req) async {
        await req.drain<void>();
        if (!probeHit.isCompleted) probeHit.complete();
        await releaseProbe.future;
        req.response.statusCode = HttpStatus.serviceUnavailable;
        await req.response.close();
      });

      // Record slowProbe as PC1's last-known LAN address, then drop active LAN
      // presence so _peers is empty while _lastKnownLan[pc1] points at slowProbe:
      pair.phone.debugInjectLanPeer(
        PeerDevice(
          deviceId: pair.pc.settings.deviceId,
          deviceName: pair.pc.settings.deviceName,
          platform: DevicePlatform.windows,
          lanAddress: '127.0.0.1',
          lanPort: slowProbe.port,
          lanLastSeen: DateTime.now(),
        ),
      );
      pair.phone.debugForgetLanPeer(
        pair.pc.settings.deviceId,
        keepLastKnown: true,
      );

      final pc2Settings = _settings('NEW-LAPTOP');
      final pc2 = TransferRouter(
        initialSettings: pc2Settings,
        settingsStore: InMemorySettingsStore(pc2Settings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: '${tempDir.path}/pc2_rx',
        ),
        clipboardSyncStore: InMemoryClipboardSyncStore(),
        clipboardReader: () async => null,
        clipboardWriter: (_) async {},
        primeClipboardOnStart: false,
        autoStart: false,
      );
      addTearDown(pc2.dispose);
      await pc2.initialize();

      pair.phoneClipboard = '仅属于旧配对设备的机密剪贴板';
      pair.phoneBridge.triggerClipboardCheckForTest();
      await probeHit.future;

      // User pairs with PC2 while the probe for PC1 is still in flight:
      await pair.phone.pairWithCode(
        pc2.activePairingCode!.code,
        extraDiscoveryPorts: [pc2.lanDiscoveryBoundPort!],
      );
      releaseProbe.complete();
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(
        pc2.history.any((r) => r.content == '仅属于旧配对设备的机密剪贴板'),
        isFalse,
      );

      // 3. Windows C++ UTF-8 / UTF-16 encoding gate (prevents title/tray mojibake):
      final cmake = await File('windows/CMakeLists.txt').readAsString();
      expect(cmake, contains('/utf-8'));
      for (final rel in [
        'windows/runner/main.cpp',
        'windows/runner/flutter_window.cpp',
      ]) {
        final lines = await File(rel).readAsLines();
        for (var i = 0; i < lines.length; i++) {
          final trimmed = lines[i].trimLeft();
          if (trimmed.startsWith('//')) continue;
          final codeOnly = lines[i].split('//').first;
          expect(
            codeOnly.codeUnits.every((c) => c <= 0x7f),
            isTrue,
            reason: '$rel:${i + 1} contains raw non-ASCII code literal',
          );
        }
      }
      final mainCpp = await File('windows/runner/main.cpp').readAsString();
      final winCpp =
          await File('windows/runner/flutter_window.cpp').readAsString();
      expect(mainCpp, contains(r'\u9694\u7A7A\u4F20\u9001'));
      expect(winCpp, contains(r'\u6253\u5F00 FOTA \u4E3B\u754C\u9762'));
      expect(winCpp, contains(r'\u4E00\u952E\u53D1\u9001\u526A\u8D34\u677F'));
      expect(winCpp, contains(r'\u9000\u51FA FOTA'));
    });
  });
}
