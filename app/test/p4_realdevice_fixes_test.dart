import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fota_app/app.dart';
import 'package:fota_app/core/config/app_config.dart';
import 'package:fota_app/core/crypto/payload_cipher.dart';
import 'package:fota_app/core/models/models.dart';
import 'package:fota_app/core/platform/platform_bridge.dart';
import 'package:fota_app/core/storage/clipboard_sync_store.dart';
import 'package:fota_app/core/storage/replay_store.dart';
import 'package:fota_app/core/storage/settings_store.dart';
import 'package:fota_app/services/discovery/lan_discovery_service.dart';
import 'package:fota_app/services/file_transfer/file_transfer_manager.dart';
import 'package:fota_app/services/lan_transfer/lan_transfer_service.dart';
import 'package:fota_app/services/router/inbound_guard.dart';
import 'package:fota_app/services/router/transfer_router.dart';
import 'package:fota_app/ui/pages/history_page.dart';
import 'package:material_ui/material_ui.dart';

class _ClipboardHook {
  Future<String?> Function() read = () async => '剪贴板快传文字';
}

class _SeededTimelineRouter extends TransferRouter {
  _SeededTimelineRouter({
    required super.platformBridge,
    required List<TransferRecord> seededHistory,
  })  : _seeded = List<TransferRecord>.of(seededHistory),
        super(
          settingsStore: InMemorySettingsStore(),
          replayStore: InMemoryReplayStore(),
          autoStart: false,
        );

  final List<TransferRecord> _seeded;

  @override
  List<TransferRecord> get history => List<TransferRecord>.unmodifiable(_seeded);

  @override
  void clearHistory() {
    _seeded.clear();
    notifyListeners();
  }
}

class _LanReadyTestRouter extends TransferRouter {
  _LanReadyTestRouter({
    required super.initialSettings,
    required super.settingsStore,
    required super.replayStore,
    required super.platformBridge,
  }) : super(autoStart: false);

  @override
  bool get lanReady => true;

  @override
  Future<void> startServices() async {}
}

class _RecordingQuickRouter extends TransferRouter {
  _RecordingQuickRouter({
    required AppSettings initialSettings,
    required NoopPlatformBridge bridge,
    _ClipboardHook? clipboardHook,
    ClipboardSyncStore? clipboardSyncStore,
  }) : this._internal(
          initialSettings: initialSettings,
          bridge: bridge,
          clipboardHook: clipboardHook ?? _ClipboardHook(),
          clipboardSyncStore: clipboardSyncStore,
        );

  _RecordingQuickRouter._internal({
    required AppSettings initialSettings,
    required NoopPlatformBridge bridge,
    required this.clipboardHook,
    ClipboardSyncStore? clipboardSyncStore,
  }) : super(
          initialSettings: initialSettings,
          settingsStore: InMemorySettingsStore(initialSettings),
          replayStore: InMemoryReplayStore(),
          platformBridge: bridge,
          clipboardSyncStore:
              clipboardSyncStore ?? InMemoryClipboardSyncStore(),
          clipboardReader: () => clipboardHook.read(),
          clipboardWriter: (_) async {},
          primeClipboardOnStart: false,
          sharedAutoSendPeerWait: Duration.zero,
          autoStart: false,
        );

  final _ClipboardHook clipboardHook;
  final List<(String fileName, String? targetId)> sentFiles = [];
  final List<(String text, String? targetId)> sentTexts = [];
  SendResult? nextTextResult;
  SendResult Function(String text, PeerDevice? target)? onSendText;
  Future<TrustedPeer> Function(String rawCode)? onPairWithCode;

  @override
  Future<TrustedPeer> pairWithCode(
    String rawCode, {
    Iterable<int>? extraDiscoveryPorts,
  }) {
    final handler = onPairWithCode;
    if (handler != null) {
      return handler(rawCode);
    }
    return super.pairWithCode(rawCode, extraDiscoveryPorts: extraDiscoveryPorts);
  }

  @override
  Future<SendResult> sendFile(
    File file, {
    String? preferredFileName,
    String? mimeHint,
    PeerDevice? target,
  }) async {
    final name = preferredFileName ?? file.uri.pathSegments.last;
    sentFiles.add((name, target?.deviceId));
    return SendResult(
      message: '已送达 ${target?.deviceName ?? "全部在线设备"}',
      deliveredCount: target != null ? 1 : onlineTrustedPeers.length,
    );
  }

  @override
  Future<SendResult> sendText(String text, {PeerDevice? target}) async {
    sentTexts.add((text, target?.deviceId));
    final handler = onSendText;
    if (handler != null) {
      return handler(text, target);
    }
    final override = nextTextResult;
    if (override != null) {
      nextTextResult = null;
      return override;
    }
    return SendResult(
      message: '已送达 ${target?.deviceName ?? "全部在线设备"}',
      deliveredCount: target != null ? 1 : onlineTrustedPeers.length,
      deliveredPeerIds: target != null
          ? <String>[target.deviceId]
          : onlineTrustedPeers.map((p) => p.deviceId).toList(growable: false),
    );
  }
}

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

class _GatedClipboardSyncStore implements ClipboardSyncStore {
  String? digest;
  Future<void> Function(String value)? onBeforeWrite;

  @override
  Future<String?> readDigest() async => digest;

  @override
  Future<void> writeDigest(String value) async {
    final hook = onBeforeWrite;
    if (hook != null) {
      await hook(value);
    }
    digest = value;
  }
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
    pairingSeekTimeout: const Duration(milliseconds: 1200),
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
    pairingSeekTimeout: const Duration(milliseconds: 1200),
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
  try {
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
  } catch (_) {
    phone.dispose();
    pc.dispose();
    rethrow;
  }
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
    test('share intake queues unified target selection (never sends blindly); '
        'unpaired share allows inline SPAKE2 pairing while keeping the '
        'selection open and then delivers to the chosen peer', () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_p4_share_');
      addTearDown(() => tempDir.delete(recursive: true));
      final pair = await _createPairedRouters(tempDir);
      addTearDown(pair.phone.dispose);
      addTearDown(pair.pc.dispose);

      final notices = <String>[];
      final sub = pair.phone.notices.listen(notices.add);
      addTearDown(sub.cancel);

      // Shared photo (multi-chunk) from the gallery opens target selection:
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

      await _waitUntil(() => pair.phone.activeTargetSelection != null);
      expect(pair.pc.history, isEmpty); // Never auto-sends before user selects!
      await pair.phone.resolveTargetSelection(
        pair.phone.activeTargetSelection!.id,
        target: pair.phone.onlineTrustedPeers.single,
        confirmedGeneration: pair.phone.pairingGeneration,
      );

      await _waitUntil(
        () => pair.pc.history.any(
          (r) => r.kind == TransferKind.file && r.fileName == 'IMG_2024.jpg',
        ),
        timeout: const Duration(seconds: 20),
      );
      await _waitUntil(() => !pair.phone.isAutoSending);
      expect(pair.phone.pendingSharedFileDraft, isNull);
      expect(notices.any((n) => n.startsWith('已发送')), isTrue);
      final received = pair.pc.history.firstWhere(
        (r) => r.fileName == 'IMG_2024.jpg',
      );
      expect(await File(received.savedPath!).readAsBytes(), equals(bytes));

      // Shared text also awaits explicit target selection:
      pair.phoneBridge.pushSharedTextForTest('分享过来的文字');
      await _waitUntil(() => pair.phone.activeTargetSelection != null);
      await pair.phone.resolveTargetSelection(
        pair.phone.activeTargetSelection!.id,
        target: pair.phone.onlineTrustedPeers.single,
        confirmedGeneration: pair.phone.pairingGeneration,
      );
      await _waitUntil(
        () => pair.pc.history.any((r) => r.content == '分享过来的文字'),
      );
      await _waitUntil(() => !pair.phone.isAutoSending);
      expect(pair.phone.pendingSharedDraft, isNull);

      // Unpaired router: sharing opens target selection, allows live SPAKE2
      // pairing right inside the open selection without cancelling it, and
      // then sends directly to the newly paired host (or retains draft on cancel):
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
        pairingSeekTimeout: const Duration(milliseconds: 1200),
        autoStart: false,
      );
      addTearDown(lone.dispose);
      await lone.initialize();

      loneBridge.pushSharedTextForTest('未配对时取消保留');
      await _waitUntil(() => lone.activeTargetSelection != null);
      await lone.resolveTargetSelection(
        lone.activeTargetSelection!.id,
        cancelToDraft: true,
      );
      expect(lone.consumeSharedDraft(), equals('未配对时取消保留'));

      // Now share again while unpaired and pair inline via 8-digit code:
      loneBridge.pushSharedTextForTest('配对弹窗内直接配对后发送');
      await _waitUntil(() => lone.activeTargetSelection != null);
      final selectionBeforePair = lone.activeTargetSelection!.id;
      final freshPcCode = await pair.pc.refreshPairingCode();
      await lone.pairWithCode(
        freshPcCode.code,
        extraDiscoveryPorts: [pair.pc.lanDiscoveryBoundPort!],
      );
      // Pending selection stays alive across inline pairing!
      expect(lone.activeTargetSelection?.id, equals(selectionBeforePair));
      expect(lone.onlineTrustedPeers, hasLength(1));

      await lone.resolveTargetSelection(
        lone.activeTargetSelection!.id,
        target: lone.onlineTrustedPeers.single,
        confirmedGeneration: lone.pairingGeneration,
      );
      await _waitUntil(
        () => pair.pc.history.any((r) => r.content == '配对弹窗内直接配对后发送'),
      );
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

      // 4. Concurrent pairing rotation between rendering a target and
      //    confirming it refuses to send under a stale confirmedGeneration,
      //    keeping the selection open until re-confirmed or cancelled to draft:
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
        autoStart: false,
      );
      addTearDown(waiting.dispose);
      await waiting.initialize(startNetwork: false);
      waitBridge.pushSharedTextForTest('只发给原设备');
      await _waitUntil(() => waiting.activeTargetSelection != null);
      final staleGen = waiting.pairingGeneration;
      await waiting.unpairPeer(offlineId);

      // Attempting to resolve with the stale pre-rotation generation is rejected
      // and keeps the selection safely queued:
      final rejected = await waiting.resolveTargetSelection(
        waiting.activeTargetSelection!.id,
        broadcastAll: true,
        confirmedGeneration: staleGen,
      );
      expect(rejected, isNull);
      expect(waiting.activeTargetSelection, isNotNull);

      await waiting.resolveTargetSelection(
        waiting.activeTargetSelection!.id,
        cancelToDraft: true,
      );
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
      expect(mainCpp, contains('GetFullPathNameW'));
      expect(winCpp, contains(r'\u6253\u5F00 FOTA \u4E3B\u754C\u9762'));
      expect(winCpp, contains(r'\u4E00\u952E\u53D1\u9001\u526A\u8D34\u677F'));
      expect(winCpp, contains(r'\u9000\u51FA FOTA'));
      expect(winCpp, contains(r'FOTA \u9694\u7A7A\u4F20\u9001.lnk'));
    });

    test('universal multi-file batch share (Android ACTION_SEND_MULTIPLE & '
        'Windows SendTo / WM_DROPFILES) auto-sends all file types directly '
        'when 1 client is online and pauses for selection when >= 2 clients '
        'are online', () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_p4_batch_');
      addTearDown(() => tempDir.delete(recursive: true));

      // 1. Verify Windows MethodChannelPlatformBridge drains `consumeSharedFiles`
      //    batches and formats oversized file rejections:
      const winCh = MethodChannel('com.fota.test/win_batch_intake');
      var pendingWinBatch = <Map<String, Object>>[
        <String, Object>{
          'path': '${tempDir.path}/contract.pdf',
          'name': 'contract.pdf',
          'size': 4096,
        },
        <String, Object>{
          'path': '${tempDir.path}/release.zip',
          'name': 'release.zip',
          'size': 8192,
        },
      ];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winCh, (call) async {
        if (call.method == 'consumeSharedFiles') {
          final out = pendingWinBatch;
          pendingWinBatch = <Map<String, Object>>[];
          return out;
        }
        return true;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winCh, null);
      });

      final winBridge = MethodChannelPlatformBridge(
        channel: winCh,
        isAndroidOverride: false,
        isWindowsOverride: true,
      );
      addTearDown(winBridge.dispose);
      final receivedBatches = <List<SharedFileAttachment>>[];
      final rejections = <String>[];
      final bSub = winBridge.sharedFilesBatchStream.listen(receivedBatches.add);
      final rSub = winBridge.shareIntakeRejectionStream.listen(rejections.add);
      addTearDown(bSub.cancel);
      addTearDown(rSub.cancel);

      await winBridge.pollSharedFile();
      await Future<void>.delayed(Duration.zero);
      expect(receivedBatches, hasLength(1));
      expect(
        receivedBatches.single.map((f) => f.fileName).toList(),
        equals(['contract.pdf', 'release.zip']),
      );

      const codec = StandardMethodCodec();
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
        winCh.name,
        codec.encodeMethodCall(
          const MethodCall('onShareIntakeRejected', 'FILE_TOO_LARGE:2'),
        ),
        (_) {},
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(rejections, contains('2 个文件超过 20 MB 上限，无法发送'));

      // 2. End-to-end LAN multi-file mixed-type batch auto-send with 1 online peer:
      final pair = await _createPairedRouters(tempDir);
      addTearDown(pair.phone.dispose);
      addTearDown(pair.pc.dispose);

      final f1 = File('${tempDir.path}/photo.jpg')
        ..writeAsBytesSync(List<int>.generate(12000, (i) => (i * 3) & 0xff));
      final f2 = File('${tempDir.path}/spec.pdf')
        ..writeAsBytesSync(List<int>.generate(25000, (i) => (i * 11) & 0xff));
      final f3 = File('${tempDir.path}/bundle.zip')
        ..writeAsBytesSync(List<int>.generate(18000, (i) => (i * 17) & 0xff));

      pair.pcBridge.pushSharedFilesForTest([
        SharedFileAttachment(
          path: f1.path,
          fileName: 'photo.jpg',
          sizeBytes: f1.lengthSync(),
          mimeType: 'image/jpeg',
        ),
        SharedFileAttachment(
          path: f2.path,
          fileName: 'spec.pdf',
          sizeBytes: f2.lengthSync(),
          mimeType: 'application/pdf',
        ),
        SharedFileAttachment(
          path: f3.path,
          fileName: 'bundle.zip',
          sizeBytes: f3.lengthSync(),
          mimeType: 'application/zip',
        ),
      ]);

      await _waitUntil(() => pair.pc.activeTargetSelection != null);
      expect(pair.phone.history, isEmpty);
      await pair.pc.resolveTargetSelection(
        pair.pc.activeTargetSelection!.id,
        target: pair.pc.onlineTrustedPeers.single,
        confirmedGeneration: pair.pc.pairingGeneration,
      );

      await _waitUntil(
        () =>
            pair.phone.history.any((r) => r.fileName == 'photo.jpg') &&
            pair.phone.history.any((r) => r.fileName == 'spec.pdf') &&
            pair.phone.history.any((r) => r.fileName == 'bundle.zip'),
        timeout: const Duration(seconds: 20),
      );
      await _waitUntil(() => !pair.pc.isAutoSending);
      expect(pair.pc.activeTargetSelection, isNull);
      expect(pair.pc.pendingSharedFileDraft, isNull);
    });

    testWidgets('unified TargetDevicePickerSheet always opens on send/share, '
        'lists both online and offline paired devices, and provides inline '
        '8-digit pairing directly inside the modal when none are online',
        (tester) async {
      final cipher = AesGcmPayloadCipher();
      final pub1 =
          await cipher.derivePublicKey(AppSettings.generateSigningSeed());
      final pub2 =
          await cipher.derivePublicKey(AppSettings.generateSigningSeed());
      const peer1Id = 'peer-office-pc';
      const peer2Id = 'peer-living-tablet';

      final baseSettings = _settings('My-Phone').copyWith(
        trustedPeers: {
          peer1Id: TrustedPeer(
            deviceId: peer1Id,
            publicKey: pub1,
            displayName: '办公室电脑',
            platform: DevicePlatform.windows,
          ),
          peer2Id: TrustedPeer(
            deviceId: peer2Id,
            publicKey: pub2,
            displayName: '客厅平板',
            platform: DevicePlatform.android,
          ),
        },
      );
      final bridge = NoopPlatformBridge();
      final router = _RecordingQuickRouter(
        initialSettings: baseSettings,
        bridge: bridge,
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      // Start with 1 client online (`办公室电脑`) and 1 client offline (`客厅平板`):
      router.debugInjectLanPeer(
        PeerDevice(
          deviceId: peer1Id,
          deviceName: '办公室电脑',
          platform: DevicePlatform.windows,
          lanAddress: '192.168.1.10',
          lanPort: 45820,
          lanLastSeen: DateTime.now(),
        ),
      );
      expect(router.onlineTrustedPeers.length, equals(1));

      await tester.pumpWidget(FotaApp(router: router));
      await tester.pumpAndSettle();

      // 1. Tapping `选择文件` with 1 online + 1 offline client ALWAYS opens
      //    `选择接收设备`, displaying BOTH the online device AND the offline
      //    device so the user clearly sees and selects who receives it:
      bridge.nextPickedFile = const SharedFileAttachment(
        path: '/tmp/slides.pptx',
        fileName: 'slides.pptx',
        sizeBytes: 65536,
        mimeType:
            'application/vnd.openxmlformats-officedocument.presentationml.presentation',
      );
      await tester.tap(find.text('选择文件'));
      await tester.pumpAndSettle();
      expect(find.text('选择接收设备'), findsOneWidget);
      expect(find.byKey(const ValueKey('target_peer_$peer1Id')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('target_peer_offline_$peer2Id')),
        findsOneWidget,
      );
      expect(router.sentFiles, isEmpty);

      // User taps `办公室电脑` -> sends immediately to `办公室电脑`:
      await tester.tap(find.byKey(const ValueKey('target_peer_$peer1Id')));
      await tester.pumpAndSettle();
      expect(router.sentFiles, equals([('slides.pptx', peer1Id)]));
      expect(find.text('选择接收设备'), findsNothing);

      // 1b. When ALL paired devices are offline (`0` online), opening the
      //     picker lists every offline paired device AND automatically opens
      //     the inline 8-digit pairing panel right inside the modal:
      router.debugForgetLanPeer(peer1Id);
      expect(router.onlineTrustedPeers, isEmpty);
      bridge.pushSharedFilesForTest(const [
        SharedFileAttachment(
          path: '/tmp/offline_share.jpg',
          fileName: 'offline_share.jpg',
          sizeBytes: 15000,
          mimeType: 'image/jpeg',
        ),
      ]);
      await tester.pumpAndSettle();
      expect(find.text('选择接收设备'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('target_peer_offline_$peer1Id')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('target_peer_offline_$peer2Id')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('target_picker_inline_pairing')),
        findsOneWidget,
      );
      expect(find.text('已配对设备暂不在线 · 可直接在此配对'), findsOneWidget);

      // Pair a brand-new laptop directly inside this open modal via 8-digit code:
      const newPairedId = 'peer-newly-paired';
      final newPairedPub =
          await cipher.derivePublicKey(AppSettings.generateSigningSeed());
      String? submittedCode;
      router.onPairWithCode = (rawCode) async {
        submittedCode = rawCode;
        final newPeer = TrustedPeer(
          deviceId: newPairedId,
          publicKey: newPairedPub,
          displayName: '新配对笔记本',
          platform: DevicePlatform.windows,
        );
        await router.updateSettings(
          router.settings.copyWith(
            roomId: AppSettings.generateRoomId(),
            pairKey: AppSettings.generatePairKey(),
            trustedPeers: {newPairedId: newPeer},
          ),
          restartNetwork: false,
        );
        router.debugInjectLanPeer(
          PeerDevice(
            deviceId: newPairedId,
            deviceName: '新配对笔记本',
            platform: DevicePlatform.windows,
            lanAddress: '192.168.1.88',
            lanPort: 45820,
            lanLastSeen: DateTime.now(),
          ),
        );
        return newPeer;
      };
      await tester.enterText(
        find.byKey(const ValueKey('picker_pair_code_input')),
        '87654321',
      );
      await tester.tap(find.byKey(const ValueKey('picker_pair_connect_btn')));
      await tester.pumpAndSettle();
      expect(submittedCode, equals('87654321'));

      // Modal stayed open and now displays `新配对笔记本` online ready to send!
      expect(find.text('选择接收设备'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('target_peer_$newPairedId')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('target_peer_$newPairedId')));
      await tester.pumpAndSettle();
      expect(find.text('选择接收设备'), findsNothing);
      expect(
        router.sentFiles,
        equals([
          ('slides.pptx', peer1Id),
          ('offline_share.jpg', newPairedId),
        ]),
      );

      // Restore baseSettings with BOTH `办公室电脑` and `客厅平板` online:
      router.onPairWithCode = null;
      await router.updateSettings(baseSettings, restartNetwork: false);
      router.debugInjectLanPeer(
        PeerDevice(
          deviceId: peer1Id,
          deviceName: '办公室电脑',
          platform: DevicePlatform.windows,
          lanAddress: '192.168.1.10',
          lanPort: 45820,
          lanLastSeen: DateTime.now(),
        ),
      );
      router.debugInjectLanPeer(
        PeerDevice(
          deviceId: peer2Id,
          deviceName: '客厅平板',
          platform: DevicePlatform.android,
          lanAddress: '192.168.1.11',
          lanPort: 45820,
          lanLastSeen: DateTime.now(),
        ),
      );
      expect(router.onlineTrustedPeers.length, equals(2));
      await tester.pumpAndSettle();

      // 2. Sharing a batch of 2 files pops up `选择接收设备`:
      bridge.pushSharedFilesForTest(const [
        SharedFileAttachment(
          path: '/tmp/invoice.pdf',
          fileName: 'invoice.pdf',
          sizeBytes: 12000,
          mimeType: 'application/pdf',
        ),
        SharedFileAttachment(
          path: '/tmp/scan.png',
          fileName: 'scan.png',
          sizeBytes: 18000,
          mimeType: 'image/png',
        ),
      ]);
      await tester.pumpAndSettle();

      expect(find.text('选择接收设备'), findsOneWidget);
      expect(router.sentFiles.length, equals(2)); // Nothing new sent yet!

      // User picks `客厅平板` -> both files are sent ONLY to `客厅平板`:
      await tester.tap(find.byKey(const ValueKey('target_peer_$peer2Id')));
      await tester.pumpAndSettle();
      expect(find.text('选择接收设备'), findsNothing);
      expect(
        router.sentFiles,
        equals([
          ('slides.pptx', peer1Id),
          ('offline_share.jpg', newPairedId),
          ('invoice.pdf', peer2Id),
          ('scan.png', peer2Id),
        ]),
      );

      // 3. Sharing text with 2 clients online -> tap `全部发送 (2 台设备)`:
      bridge.pushSharedTextForTest('发给所有在线设备的通知');
      await tester.pumpAndSettle();
      expect(find.text('选择接收设备'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('target_peer_send_all')));
      await tester.pumpAndSettle();
      expect(
        router.sentTexts,
        equals([('发给所有在线设备的通知', null)]),
      );

      // 4. Picking a file with 2 clients online -> tap `暂不发送（保留在待发区）`:
      bridge.nextPickedFile = const SharedFileAttachment(
        path: '/tmp/draft_archive.7z',
        fileName: 'draft_archive.7z',
        sizeBytes: 99999,
        mimeType: 'application/x-7z-compressed',
      );
      await tester.tap(find.text('选择文件'));
      await tester.pumpAndSettle();
      expect(find.text('选择接收设备'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('target_peer_cancel')));
      await tester.pumpAndSettle();
      expect(find.text('draft_archive.7z'), findsOneWidget);
      expect(find.text('发送文件 (1)'), findsOneWidget);

      // 5. Two queued shares arriving back-to-back present strictly one sheet
      //    at a time (never duplicate stacked sheets for the 2nd share):
      bridge.pushSharedTextForTest('第一条排队分享');
      bridge.pushSharedTextForTest('第二条排队分享');
      await tester.pumpAndSettle();
      expect(find.text('选择接收设备'), findsOneWidget);
      expect(find.textContaining('第一条排队分享'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('target_peer_$peer1Id')));
      await tester.pumpAndSettle();
      expect(find.text('选择接收设备'), findsOneWidget);
      expect(find.textContaining('第二条排队分享'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('target_peer_$peer2Id')));
      await tester.pumpAndSettle();
      expect(find.text('选择接收设备'), findsNothing);
      expect(
        router.sentTexts,
        equals([
          ('发给所有在线设备的通知', null),
          ('第一条排队分享', peer1Id),
          ('第二条排队分享', peer2Id),
        ]),
      );

      // 6. Partial broadcast text delivery (`全部发送` where 1 peer succeeds
      //    and 1 peer fails) restores the composed text back into HomePage's
      //    composer so the user can retry for the failed recipient:
      await tester.tap(find.byTooltip('移除待发文件'));
      await tester.pumpAndSettle();
      expect(find.text('draft_archive.7z'), findsNothing);

      const composerKey = ValueKey('composer_text_field');
      await tester.enterText(find.byKey(composerKey), '需要全部设备收到的通知');
      await tester.pump();
      await tester.tap(find.text('发送文字'));
      await tester.pumpAndSettle();
      expect(find.text('选择接收设备'), findsOneWidget);
      // Composer was cleared when handing off to the picker:
      expect(
        tester.widget<TextField>(find.byKey(composerKey)).controller!.text,
        isEmpty,
      );

      router.nextTextResult = const SendResult(
        message: '部分送达 (1/2)',
        deliveredCount: 1,
        failedCount: 1,
      );
      await tester.tap(find.byKey(const ValueKey('target_peer_send_all')));
      await tester.pumpAndSettle();
      expect(find.text('选择接收设备'), findsNothing);
      expect(
        tester.widget<TextField>(find.byKey(composerKey)).controller!.text,
        equals('需要全部设备收到的通知'),
      );

      // 7. Sequential picker cancellations across frames preserve existing
      //    idle attachments instead of replacing earlier cancelled batches:
      await tester.enterText(find.byKey(composerKey), '');
      await tester.pump();

      bridge.pushSharedFilesForTest(const [
        SharedFileAttachment(
          path: '/tmp/seq_1.pdf',
          fileName: 'seq_1.pdf',
          sizeBytes: 1200,
          mimeType: 'application/pdf',
        ),
      ]);
      bridge.pushSharedFilesForTest(const [
        SharedFileAttachment(
          path: '/tmp/seq_2.png',
          fileName: 'seq_2.png',
          sizeBytes: 2400,
          mimeType: 'image/png',
        ),
      ]);
      await tester.pumpAndSettle();
      expect(find.text('选择接收设备'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('target_peer_cancel')));
      await tester.pumpAndSettle();
      expect(find.text('seq_1.pdf'), findsOneWidget);
      expect(find.text('选择接收设备'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('target_peer_cancel')));
      await tester.pumpAndSettle();
      expect(find.text('选择接收设备'), findsNothing);
      expect(find.text('seq_1.pdf 等 2 个文件'), findsOneWidget);

      await tester.tap(find.byTooltip('移除待发文件'));
      await tester.pumpAndSettle();

      // 8. Pairing change while `quickDispatchClipboard()` is awaiting
      //    `_readClipboardSafely()` cancels the send instead of dispatching to
      //    a single reachable device under the replacement pairing (Codex P1):
      final clipReadStarted = Completer<void>();
      final clipReadGate = Completer<String?>();
      router.clipboardHook.read = () {
        if (!clipReadStarted.isCompleted) clipReadStarted.complete();
        return clipReadGate.future;
      };
      await tester.tap(find.text('发送剪贴板'));
      await tester.pump();
      expect(clipReadStarted.isCompleted, isTrue);

      final replacementId = 'peer-replacement-pc';
      final replacementPub =
          await cipher.derivePublicKey(AppSettings.generateSigningSeed());
      await router.updateSettings(
        router.settings.copyWith(
          roomId: AppSettings.generateRoomId(),
          pairKey: AppSettings.generatePairKey(),
          trustedPeers: {
            replacementId: TrustedPeer(
              deviceId: replacementId,
              publicKey: replacementPub,
              displayName: '新配对电脑',
              platform: DevicePlatform.windows,
            ),
          },
        ),
        restartNetwork: false,
      );
      router.debugInjectLanPeer(
        PeerDevice(
          deviceId: replacementId,
          deviceName: '新配对电脑',
          platform: DevicePlatform.windows,
          lanAddress: '192.168.1.99',
          lanPort: 45820,
          lanLastSeen: DateTime.now(),
        ),
      );
      clipReadGate.complete('旧配对下读取的剪贴板机密');
      await tester.pumpAndSettle();
      expect(
        router.sentTexts.any((e) => e.$1 == '旧配对下读取的剪贴板机密'),
        isFalse,
      );

      // Restore 2 online peers for step 9:
      router.clipboardHook.read = () async => '剪贴板快传文字';
      await router.updateSettings(baseSettings, restartNetwork: false);
      router.debugInjectLanPeer(
        PeerDevice(
          deviceId: peer1Id,
          deviceName: '办公室电脑',
          platform: DevicePlatform.windows,
          lanAddress: '192.168.1.10',
          lanPort: 45820,
          lanLastSeen: DateTime.now(),
        ),
      );
      router.debugInjectLanPeer(
        PeerDevice(
          deviceId: peer2Id,
          deviceName: '客厅平板',
          platform: DevicePlatform.android,
          lanAddress: '192.168.1.11',
          lanPort: 45820,
          lanLastSeen: DateTime.now(),
        ),
      );
      await tester.pumpAndSettle();

      // 9. Two file-batch shares queued for target selection when pairing
      //    changes preserve ALL files from EVERY batch (never overwriting the
      //    first batch with the second):
      bridge.pushSharedFilesForTest(const [
        SharedFileAttachment(
          path: '/tmp/batch1_a.pdf',
          fileName: 'batch1_a.pdf',
          sizeBytes: 1000,
          mimeType: 'application/pdf',
        ),
        SharedFileAttachment(
          path: '/tmp/batch1_b.png',
          fileName: 'batch1_b.png',
          sizeBytes: 2000,
          mimeType: 'image/png',
        ),
      ]);
      bridge.pushSharedFilesForTest(const [
        SharedFileAttachment(
          path: '/tmp/batch2_c.zip',
          fileName: 'batch2_c.zip',
          sizeBytes: 3000,
          mimeType: 'application/zip',
        ),
      ]);
      await tester.pumpAndSettle();
      expect(find.text('选择接收设备'), findsOneWidget);
      expect(router.pendingTargetSelections.length, equals(2));

      await router.resetCredentialsAndStart(startNetwork: false);
      await tester.pumpAndSettle();
      // Sheet auto-dismisses when pairing resets, and all 3 files from both
      // queued batches are preserved together in HomePage's draft area:
      expect(find.text('选择接收设备'), findsNothing);
      expect(find.text('batch1_a.pdf 等 3 个文件'), findsOneWidget);
    });

    test('disabling clipboardSync while peer reachability probe is in flight '
        'cancels automatic clipboard delivery', () async {
      final cipher = AesGcmPayloadCipher();
      final pub1 =
          await cipher.derivePublicKey(AppSettings.generateSigningSeed());
      const peer1Id = 'peer-probe-pc';

      final probeHit = Completer<void>();
      final releaseProbe = Completer<void>();
      final probeServer =
          await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => probeServer.close(force: true));
      probeServer.listen((req) async {
        await req.drain<void>();
        if (!probeHit.isCompleted) probeHit.complete();
        await releaseProbe.future;
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'protocolVersion': ProtocolConstants.protocolVersion,
            'status': 'ok',
            'deviceId': peer1Id,
          }));
        await req.response.close();
      });

      final settings = _settings('Probe-Phone').copyWith(
        clipboardSync: true,
        trustedPeers: {
          peer1Id: TrustedPeer(
            deviceId: peer1Id,
            publicKey: pub1,
            displayName: '书房电脑',
            platform: DevicePlatform.windows,
          ),
        },
      );
      final bridge = NoopPlatformBridge();
      final hook = _ClipboardHook()
        ..read = () async => '关闭开关前刚读取的剪贴板';
      final router = _RecordingQuickRouter(
        initialSettings: settings,
        bridge: bridge,
        clipboardHook: hook,
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: true);

      router.debugInjectLanPeer(
        PeerDevice(
          deviceId: peer1Id,
          deviceName: '书房电脑',
          platform: DevicePlatform.windows,
          lanAddress: '127.0.0.1',
          lanPort: probeServer.port,
          lanLastSeen: DateTime.now(),
        ),
      );
      router.debugForgetLanPeer(peer1Id, keepLastKnown: true);

      bridge.triggerClipboardCheckForTest();
      await probeHit.future;

      // User turns off `剪贴板自动同步` while the HTTP probe is still pending:
      await router.updateSettings(
        router.settings.copyWith(clipboardSync: false),
        restartNetwork: false,
      );
      releaseProbe.complete();
      await Future<void>.delayed(const Duration(milliseconds: 180));

      expect(router.sentTexts, isEmpty);
    });

    test('multi-peer automatic clipboard sync tracks per-recipient delivery '
        'and retries failed or offline peers without sending duplicates',
        () async {
      final cipher = AesGcmPayloadCipher();
      final pub1 =
          await cipher.derivePublicKey(AppSettings.generateSigningSeed());
      final pub2 =
          await cipher.derivePublicKey(AppSettings.generateSigningSeed());
      const peer1Id = 'peer-multi-pc-1';
      const peer2Id = 'peer-multi-pc-2';

      final settings = _settings('MultiPeer-Phone').copyWith(
        clipboardSync: true,
        trustedPeers: {
          peer1Id: TrustedPeer(
            deviceId: peer1Id,
            publicKey: pub1,
            displayName: '办公台式机',
            platform: DevicePlatform.windows,
          ),
          peer2Id: TrustedPeer(
            deviceId: peer2Id,
            publicKey: pub2,
            displayName: '随身笔记本',
            platform: DevicePlatform.windows,
          ),
        },
      );
      final bridge = NoopPlatformBridge();
      final syncStore = InMemoryClipboardSyncStore();
      var currentClip = '第一次多端剪贴板内容';
      var readCount = 0;
      final hook = _ClipboardHook()
        ..read = () async {
          readCount++;
          return currentClip;
        };
      final router = _RecordingQuickRouter(
        initialSettings: settings,
        bridge: bridge,
        clipboardHook: hook,
        clipboardSyncStore: syncStore,
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      final peer1Online = PeerDevice(
        deviceId: peer1Id,
        deviceName: '办公台式机',
        platform: DevicePlatform.windows,
        lanAddress: '127.0.0.1',
        lanPort: 45881,
        lanLastSeen: DateTime.now(),
      );
      final peer2Online = PeerDevice(
        deviceId: peer2Id,
        deviceName: '随身笔记本',
        platform: DevicePlatform.windows,
        lanAddress: '127.0.0.1',
        lanPort: 45882,
        lanLastSeen: DateTime.now(),
      );
      router.debugInjectLanPeer(peer1Online);
      router.debugInjectLanPeer(peer2Online);

      // 1. Both peers online, but peer2 fails on the first check:
      var failPeer2 = true;
      router.onSendText = (text, target) {
        if (target?.deviceId == peer2Id && failPeer2) {
          return const SendResult(
            message: '发送给 随身笔记本 失败',
            failedCount: 1,
          );
        }
        return SendResult(
          message: '已送达 ${target?.deviceName}',
          deliveredCount: 1,
          deliveredPeerIds:
              target != null ? <String>[target.deviceId] : const <String>[],
        );
      };

      bridge.triggerClipboardCheckForTest();
      await _waitUntil(() => router.sentTexts.length == 2);
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(
        router.sentTexts,
        equals([
          ('第一次多端剪贴板内容', peer1Id),
          ('第一次多端剪贴板内容', peer2Id),
        ]),
      );
      // Global digest MUST NOT be committed while peer2 is still unsynced:
      expect(await syncStore.readDigest(), isNull);

      // Next explicit clipboard check retries ONLY peer2 (no duplicate to peer1)
      // and commits the global digest once all trusted peers are covered:
      failPeer2 = false;
      bridge.triggerClipboardCheckForTest();
      await _waitUntil(() => router.sentTexts.length == 3);
      await _waitUntil(() => syncStore.digest != null);

      expect(router.sentTexts.last, equals(('第一次多端剪贴板内容', peer2Id)));
      final firstCommittedDigest = await syncStore.readDigest();
      expect(firstCommittedDigest, isNotNull);

      // Further checks with unchanged clipboard send nothing:
      bridge.triggerClipboardCheckForTest();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(router.sentTexts.length, equals(3));

      // 2. Peer 2 goes offline; new clipboard text delivers immediately to
      //    online Peer 1 and automatically delivers ONLY to Peer 2 when Peer 2
      //    reconnects later:
      router.debugForgetLanPeer(peer2Id, keepLastKnown: false);
      currentClip = '第二次多端剪贴板（笔记本离线后复制）';
      bridge.triggerClipboardCheckForTest();
      await _waitUntil(() => router.sentTexts.length == 4);
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(
        router.sentTexts.last,
        equals(('第二次多端剪贴板（笔记本离线后复制）', peer1Id)),
      );
      // Global digest stays at firstCommittedDigest until offline peer2 gets it:
      expect(await syncStore.readDigest(), equals(firstCommittedDigest));

      // Routine LAN heartbeats from already-synced peer1 do not trigger
      // redundant clipboard reads or duplicate sends:
      final readsBeforePeer1Heartbeat = readCount;
      router.debugInjectLanPeer(peer1Online);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(readCount, equals(readsBeforePeer1Heartbeat));
      expect(router.sentTexts.length, equals(4));

      // As soon as peer2 comes online, automatic retry delivers ONLY to peer2:
      router.debugInjectLanPeer(peer2Online);
      await _waitUntil(() => router.sentTexts.length == 5);
      await _waitUntil(() => syncStore.digest != firstCommittedDigest);

      expect(
        router.sentTexts.last,
        equals(('第二次多端剪贴板（笔记本离线后复制）', peer2Id)),
      );
    });

    test('concurrent incoming text transfers serialize digest updates with '
        'clipboard writes, skip superseded epochs, and never echo back',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('fota_p4_in_ser_');
      addTearDown(() => tempDir.delete(recursive: true));

      final phoneSettings = _settings('Phone-Concurrent-Rx');
      final pcSettings = _settings('PC-Concurrent-Tx');
      final phoneBridge = NoopPlatformBridge(
        defaultReceiveDirectory: '${tempDir.path}/phone_rx',
      );
      final pcBridge = NoopPlatformBridge(
        defaultReceiveDirectory: '${tempDir.path}/pc_rx',
      );
      final phoneSyncStore = _GatedClipboardSyncStore();

      String? phoneClip;
      final writtenClips = <String>[];
      Future<void> Function(String text)? writerGate;

      final phone = TransferRouter(
        initialSettings: phoneSettings,
        settingsStore: InMemorySettingsStore(phoneSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: phoneBridge,
        clipboardSyncStore: phoneSyncStore,
        clipboardReader: () async => phoneClip,
        clipboardWriter: (text) async {
          final gate = writerGate;
          if (gate != null) {
            await gate(text);
          }
          phoneClip = text;
          writtenClips.add(text);
          // Simulate Windows WM_CLIPBOARDUPDATE firing on every clipboard write:
          phoneBridge.triggerClipboardCheckForTest();
        },
        primeClipboardOnStart: false,
        autoStart: false,
      );
      final pc = TransferRouter(
        initialSettings: pcSettings,
        settingsStore: InMemorySettingsStore(pcSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: pcBridge,
        clipboardSyncStore: InMemoryClipboardSyncStore(),
        clipboardReader: () async => null,
        clipboardWriter: (_) async {},
        primeClipboardOnStart: false,
        autoStart: false,
      );
      addTearDown(phone.dispose);
      addTearDown(pc.dispose);

      await phone.initialize();
      await pc.initialize();
      await phone.pairWithCode(
        pc.activePairingCode!.code,
        extraDiscoveryPorts: [pc.lanDiscoveryBoundPort!],
      );
      await _waitUntil(
        () =>
            phone.onlineTrustedPeers.isNotEmpty &&
            pc.onlineTrustedPeers.isNotEmpty,
      );

      // 1. Transfer 1 pauses during digest persistence while Transfer 2 arrives:
      final firstWriteEntered = Completer<void>();
      final releaseFirstWrite = Completer<void>();
      phoneSyncStore.onBeforeWrite = (_) async {
        if (!firstWriteEntered.isCompleted) {
          phoneSyncStore.onBeforeWrite = null;
          firstWriteEntered.complete();
          await releaseFirstWrite.future;
        }
      };

      final f1 = pc.sendText('第一条旧入站文字');
      await firstWriteEntered.future;
      final f2 = pc.sendText('第二条新入站文字');
      await _waitUntil(() => phone.history.length >= 2);
      releaseFirstWrite.complete();

      final r12 = await Future.wait([f1, f2]);
      expect(r12[0].deliveredCount, equals(1));
      expect(r12[1].deliveredCount, equals(1));
      await Future<void>.delayed(const Duration(milliseconds: 200));

      // Superseded Transfer 1 must NEVER overwrite Transfer 2 on the clipboard:
      expect(writtenClips, equals(['第二条新入站文字']));
      expect(phoneClip, equals('第二条新入站文字'));
      expect(
        pc.history.where((r) => r.direction == TransferDirection.received),
        isEmpty,
      );

      // 2. Transfer 3 pauses mid-clipboardWriter while Transfer 4 arrives behind
      //    it, firing WM_CLIPBOARDUPDATE right between the two serialized writes:
      final writerEntered = Completer<void>();
      final releaseWriter = Completer<void>();
      writerGate = (text) async {
        if (text == '第三条入站文字' && !writerEntered.isCompleted) {
          writerGate = null;
          writerEntered.complete();
          await releaseWriter.future;
        }
      };

      final f3 = pc.sendText('第三条入站文字');
      await writerEntered.future;
      final f4 = pc.sendText('第四条最新入站文字');
      await _waitUntil(() => phone.history.length >= 4);
      releaseWriter.complete();

      final r34 = await Future.wait([f3, f4]);
      expect(r34[0].deliveredCount, equals(1));
      expect(r34[1].deliveredCount, equals(1));
      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(phoneClip, equals('第四条最新入站文字'));
      expect(
        writtenClips.sublist(1),
        equals(['第三条入站文字', '第四条最新入站文字']),
      );
      // Neither transient '第三条入站文字' nor '第四条最新入站文字' is echoed back:
      expect(
        pc.history.where((r) => r.direction == TransferDirection.received),
        isEmpty,
      );
    });

    testWidgets(
      'Scheme A dual-card HomePage: self row + rename, smart single-row dual buttons, and settings bottom sheet with autoStart & Android Quick Tile guide',
      (tester) async {
        tester.view.physicalSize = const Size(360, 780);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final bridge = NoopPlatformBridge(nativeDeviceName: 'Pixel-Test')
          ..nextRequestAddQuickSettingsTileResult = false
          ..nextOpenAppAutoStartSettingsResult = true;
        final initial = _settings('Pixel-Test');
        final store = InMemorySettingsStore(initial);
        final router = _LanReadyTestRouter(
          initialSettings: initial,
          settingsStore: store,
          replayStore: InMemoryReplayStore(),
          platformBridge: bridge,
        );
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
        expect(tester.takeException(), isNull);

        // 1. Only 2 cards on HomePage (no old status card, no bottom preferences card):
        expect(find.byKey(const ValueKey('home_transfer_card')), findsOneWidget);
        expect(find.byKey(const ValueKey('home_devices_card')), findsOneWidget);
        expect(find.text('未配对'), findsNothing);
        expect(find.text('局域网可用'), findsNothing);
        expect(find.text('云端不可用'), findsNothing);
        expect(find.text('剪贴板自动同步'), findsNothing);

        // 2. Self device row at top of 「我的设备」 shows `本机 · 局域网就绪` + rename works:
        expect(find.byKey(const ValueKey('home_self_device_row')), findsOneWidget);
        expect(find.text('Pixel-Test'), findsOneWidget);
        expect(find.text('本机 · 局域网就绪'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('home_rename_device_btn')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('rename_device_text_field')),
          '我的主力机',
        );
        await tester.tap(find.byKey(const ValueKey('rename_device_confirm_btn')));
        await tester.pumpAndSettle();
        expect(router.settings.deviceName, equals('我的主力机'));
        expect((await store.loadOrCreate()).deviceName, equals('我的主力机'));
        expect(find.text('我的主力机'), findsOneWidget);

        // 3. Single-row dual buttons smart label switching:
        expect(find.text('选择文件'), findsOneWidget);
        expect(find.text('发送剪贴板'), findsOneWidget);

        const composerKey = ValueKey('composer_text_field');
        await tester.enterText(find.byKey(composerKey), '测试智能按钮文字');
        await tester.pump();
        expect(find.text('选择文件'), findsOneWidget);
        expect(find.text('发送文字'), findsOneWidget);

        // Add a shared file while text is present -> `添加文件` + `发送内容`:
        bridge.pushSharedFileForTest(
          const SharedFileAttachment(
            path: '/tmp/smart_btn.png',
            fileName: 'smart_btn.png',
            sizeBytes: 4096,
            mimeType: 'image/png',
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('target_peer_cancel')));
        await tester.pumpAndSettle();
        expect(find.text('添加文件'), findsOneWidget);
        expect(find.text('发送内容'), findsOneWidget);

        // Clear text while file remains -> `添加文件` + `发送文件 (1)`:
        await tester.enterText(find.byKey(composerKey), '');
        await tester.pump();
        expect(find.text('添加文件'), findsOneWidget);
        expect(find.text('发送文件 (1)'), findsOneWidget);

        // Remove file -> back to `选择文件` + `发送剪贴板`:
        await tester.tap(find.byTooltip('移除待发文件'));
        await tester.pumpAndSettle();
        expect(find.text('选择文件'), findsOneWidget);
        expect(find.text('发送剪贴板'), findsOneWidget);

        // 4. AppBar settings button opens bottom sheet with autoStart & Android Quick Tile guide:
        await tester.tap(find.byKey(const ValueKey('appbar_settings_btn')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('剪贴板自动同步'), findsOneWidget);
        expect(find.text('开机自启动'), findsOneWidget);
        expect(find.text('下拉快捷发送开关'), findsOneWidget);
        expect(find.text('一键添加到控制中心'), findsOneWidget);

        // Request Quick Settings tile when OS returns false -> reveals 2-step manual guide:
        await tester.tap(find.byKey(const ValueKey('settings_add_qs_tile_btn')));
        await tester.pumpAndSettle();
        expect(bridge.requestAddQuickSettingsTileCallCount, equals(1));
        expect(find.byKey(const ValueKey('settings_qs_manual_steps')), findsOneWidget);
        expect(find.textContaining('顶部下滑拉出控制中心'), findsOneWidget);

        // Toggle `开机自启动` ON when notification permission is denied -> stays false + shows prompt:
        bridge.nextConfigureAutoStartResult = false;
        await tester.tap(find.byKey(const ValueKey('settings_auto_start_switch')));
        await tester.pumpAndSettle();
        expect(router.settings.autoStartOnBoot, isFalse);
        expect(bridge.lastAutoStartRequestPermission, isTrue);
        expect(
          find.byKey(const ValueKey('settings_autostart_denied_hint')),
          findsOneWidget,
        );

        // Toggle `开机自启动` ON when granted -> calls configureAutoStart(true) & reveals OEM hint + button:
        bridge.nextConfigureAutoStartResult = true;
        await tester.tap(find.byKey(const ValueKey('settings_auto_start_switch')));
        await tester.pumpAndSettle();
        expect(router.settings.autoStartOnBoot, isTrue);
        expect(bridge.lastAutoStartEnabled, isTrue);
        expect(bridge.lastAutoStartRequestPermission, isTrue);
        expect(
          find.byKey(const ValueKey('settings_open_autostart_btn')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const ValueKey('settings_open_autostart_btn')));
        await tester.pumpAndSettle();
        expect(bridge.openAppAutoStartSettingsCallCount, equals(1));
      },
    );

    testWidgets(
      'HistoryPage merges saved disk files and history into a single deduplicated timeline, supports export/delete, and keeps disk files visible after clearHistory',
      (tester) async {
        const filePath = '/tmp/fota_merged/report_2026.pdf';
        String? exportedPath;
        String? deletedPath;
        final mockDiskFiles = <Map<String, Object>>[
          <String, Object>{
            'name': 'report_2026.pdf',
            'path': filePath,
            'size': 16384,
            'modifiedMs': DateTime.utc(2026, 12, 8, 10, 0).millisecondsSinceEpoch,
          },
        ];

        const testChannel = MethodChannel('com.fota.test/p4_merged_history');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(testChannel, (call) async {
          if (call.method == 'listReceivedFiles') {
            return List<Map<String, Object>>.of(mockDiskFiles);
          }
          if (call.method == 'exportReceivedFile') {
            final args = call.arguments as Map;
            exportedPath = args['sourcePath'] as String?;
            return true;
          }
          if (call.method == 'deleteReceivedFile') {
            final args = call.arguments as Map;
            deletedPath = args['sourcePath'] as String?;
            mockDiskFiles.removeWhere((m) => m['path'] == deletedPath);
            return true;
          }
          return null;
        });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(testChannel, null);
        });

        final bridge = MethodChannelPlatformBridge(
          channel: testChannel,
          isAndroidOverride: true,
          isWindowsOverride: false,
        );
        addTearDown(bridge.dispose);

        final router = _SeededTimelineRouter(
          platformBridge: bridge,
          seededHistory: [
            TransferRecord(
              id: 'tx-file-dup-01',
              direction: TransferDirection.received,
              kind: TransferKind.file,
              channel: TransportChannel.lan,
              peerName: 'Windows-PC',
              content: 'report_2026.pdf (16.0 KB)',
              createdAt: DateTime.utc(2026, 12, 8, 10, 0),
              fileName: 'report_2026.pdf',
              fileSize: 16384,
              mimeType: 'application/pdf',
              savedPath: filePath,
            ),
            TransferRecord(
              id: 'tx-text-01',
              direction: TransferDirection.sent,
              kind: TransferKind.text,
              channel: TransportChannel.lan,
              peerName: 'Windows-PC',
              content: '你好世界',
              createdAt: DateTime.utc(2026, 12, 8, 10, 5),
            ),
          ],
        );
        addTearDown(router.dispose);
        await router.initialize(startNetwork: false);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: HistoryPage(router: router, isAndroidOverride: true),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Single timeline has 2 items total (NOT 3 — same file is NOT listed twice!):
        expect(find.text('传送记录 (2)'), findsOneWidget);
        expect(find.text('已保存的接收文件'), findsNothing);
        expect(find.textContaining('report_2026.pdf'), findsOneWidget);
        expect(find.text('你好世界'), findsOneWidget);
        expect(find.byTooltip('复制'), findsOneWidget);
        expect(find.byTooltip('导出 / 分享'), findsOneWidget);
        expect(find.byTooltip('删除'), findsOneWidget);

        // Export works directly from the merged row:
        await tester.tap(find.byTooltip('导出 / 分享'));
        await tester.pumpAndSettle();
        expect(exportedPath, equals(filePath));

        // Clear history -> text record clears, but persisted disk file remains visible!
        await tester.tap(find.byKey(const ValueKey('history_clear_btn')));
        await tester.pumpAndSettle();
        expect(find.text('你好世界'), findsNothing);
        expect(find.text('传送记录 (1)'), findsOneWidget);
        expect(find.text('report_2026.pdf'), findsOneWidget);

        // Delete disk file -> timeline becomes empty:
        await tester.tap(find.byTooltip('删除'));
        await tester.pumpAndSettle();
        expect(deletedPath, equals(filePath));
        expect(find.text('暂无隔空传送记录'), findsOneWidget);
      },
    );

    test(
      'LanDiscoveryService.setBackgroundMode(true/false) releases and re-acquires MulticastLock cleanly',
      () async {
        final bridge = NoopPlatformBridge();
        final discovery = LanDiscoveryService(
          onPeerDiscovered: (_) {},
          onPeerExpired: (_) {},
          platformBridge: bridge,
          interfaceLister: () async => const <NetworkInterface>[],
        );
        addTearDown(discovery.stop);

        await discovery.start(_settings('Bg-Phone'), boundHttpPort: 53318);
        expect(discovery.isBackgroundMode, isFalse);
        expect(bridge.multicastAcquireCount, equals(1));
        expect(bridge.multicastReleaseCount, equals(0));

        // Entering background releases MulticastLock:
        await discovery.setBackgroundMode(true);
        expect(discovery.isBackgroundMode, isTrue);
        expect(bridge.multicastReleaseCount, equals(1));

        // Idempotent second call does not double-release:
        await discovery.setBackgroundMode(true);
        expect(bridge.multicastReleaseCount, equals(1));

        // Returning to foreground re-acquires MulticastLock:
        await discovery.setBackgroundMode(false);
        expect(discovery.isBackgroundMode, isFalse);
        expect(bridge.multicastAcquireCount, equals(2));

        await discovery.stop();
        expect(bridge.multicastReleaseCount, equals(2));
      },
    );

    testWidgets(
      'quickTileClipboardStream triggers quickDispatchClipboard and opens TargetDevicePickerSheet',
      (tester) async {
        final cipher = AesGcmPayloadCipher();
        final peerPub =
            await cipher.derivePublicKey(AppSettings.generateSigningSeed());
        const peerId = 'tile-target-pc';
        final settings = _settings('Tile-Phone').copyWith(
          trustedPeers: {
            peerId: TrustedPeer(
              deviceId: peerId,
              publicKey: peerPub,
              displayName: '书房工作站',
              platform: DevicePlatform.windows,
            ),
          },
        );
        final bridge = NoopPlatformBridge();
        final hook = _ClipboardHook()..read = () async => '来自下拉快捷磁贴的剪贴板内容';
        final router = _RecordingQuickRouter(
          initialSettings: settings,
          bridge: bridge,
          clipboardHook: hook,
        );
        addTearDown(router.dispose);
        await router.initialize(startNetwork: false);
        router.debugInjectLanPeer(
          PeerDevice(
            deviceId: peerId,
            deviceName: '书房工作站',
            platform: DevicePlatform.windows,
            lanAddress: '192.168.1.66',
            lanPort: 45820,
            lanLastSeen: DateTime.now(),
          ),
        );

        await tester.pumpWidget(FotaApp(router: router));
        await tester.pumpAndSettle();

        bridge.triggerQuickTileClipboardForTest();
        await tester.pumpAndSettle();

        expect(find.text('选择接收设备'), findsOneWidget);
        expect(find.text('书房工作站'), findsWidgets);

        await tester.tap(find.byKey(const ValueKey('target_peer_$peerId')));
        await tester.pumpAndSettle();
        expect(
          router.sentTexts,
          equals([('来自下拉快捷磁贴的剪贴板内容', peerId)]),
        );
      },
    );

    test(
      'autoStartOnBoot persists across settings store reloads, handles POST_NOTIFICATIONS denial cleanly, and syncs configureAutoStart on init and toggle',
      () async {
        final initial = _settings('AutoStart-PC');
        expect(initial.autoStartOnBoot, isFalse);

        final store = InMemorySettingsStore(initial);
        final bridge = NoopPlatformBridge();
        final router1 = TransferRouter(
          settingsStore: store,
          replayStore: InMemoryReplayStore(),
          platformBridge: bridge,
          autoStart: false,
        );
        addTearDown(router1.dispose);

        await router1.initialize(startNetwork: false);
        expect(bridge.configureAutoStartCallCount, equals(1));
        expect(bridge.lastAutoStartEnabled, isFalse);
        expect(bridge.lastAutoStartRequestPermission, isFalse);

        // Permission denied when user toggles ON -> must stay false and not persist true:
        bridge.nextConfigureAutoStartResult = false;
        final deniedOk = await router1.setAutoStartOnBoot(true);
        expect(deniedOk, isFalse);
        expect(bridge.lastAutoStartEnabled, isTrue);
        expect(bridge.lastAutoStartRequestPermission, isTrue);
        expect(router1.settings.autoStartOnBoot, isFalse);
        expect((await store.loadOrCreate()).autoStartOnBoot, isFalse);

        // Permission granted -> saves true:
        bridge.nextConfigureAutoStartResult = true;
        final grantedOk = await router1.setAutoStartOnBoot(true);
        expect(grantedOk, isTrue);
        expect(router1.settings.autoStartOnBoot, isTrue);
        expect(bridge.lastAutoStartEnabled, isTrue);
        expect(bridge.lastAutoStartRequestPermission, isTrue);

        // Reload in a fresh router instance backed by the same store (no permission prompt on startup):
        final bridge2 = NoopPlatformBridge();
        final router2 = TransferRouter(
          settingsStore: store,
          replayStore: InMemoryReplayStore(),
          platformBridge: bridge2,
          autoStart: false,
        );
        addTearDown(router2.dispose);
        await router2.initialize(startNetwork: false);
        expect(router2.settings.autoStartOnBoot, isTrue);
        expect(bridge2.configureAutoStartCallCount, equals(1));
        expect(bridge2.lastAutoStartEnabled, isTrue);
        expect(bridge2.lastAutoStartRequestPermission, isFalse);

        // If user later revokes notification permission in OS settings, next startup falls back to false silently:
        final bridge3 = NoopPlatformBridge()
          ..nextConfigureAutoStartResult = false;
        final router3 = TransferRouter(
          settingsStore: store,
          replayStore: InMemoryReplayStore(),
          platformBridge: bridge3,
          autoStart: false,
        );
        addTearDown(router3.dispose);
        await router3.initialize(startNetwork: false);
        expect(bridge3.lastAutoStartRequestPermission, isFalse);
        expect(router3.settings.autoStartOnBoot, isFalse);
        expect((await store.loadOrCreate()).autoStartOnBoot, isFalse);
      },
    );
  });
}
