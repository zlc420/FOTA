import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fota_app/app.dart';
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
import 'package:fota_app/ui/pages/settings_page.dart';
import 'package:material_ui/material_ui.dart';

Future<(AppSettings, AppSettings)> _createPairedDevices({
  required PayloadCipher cipher,
  String relayUrl = '',
}) async {
  final roomId = AppSettings.generateRoomId();
  final pairKey = AppSettings.generatePairKey();
  final seedA = AppSettings.generateSigningSeed();
  final seedB = AppSettings.generateSigningSeed();
  final pubA = await cipher.derivePublicKey(seedA);
  final pubB = await cipher.derivePublicKey(seedB);

  final win = AppSettings(
    deviceId: 'win-p2-dev-0001',
    deviceSecret: AppSettings.generateDeviceSecret(),
    deviceSigningSeed: seedA,
    deviceName: 'Windows P2',
    roomId: roomId,
    pairKey: pairKey,
    relayUrl: relayUrl,
    httpPort: 0,
    discoveryPort: 0,
    trustedPeers: {
      'and-p2-dev-0002': TrustedPeer(
        deviceId: 'and-p2-dev-0002',
        publicKey: pubB,
        displayName: 'Android P2',
      ),
    },
  );

  final android = AppSettings(
    deviceId: 'and-p2-dev-0002',
    deviceSecret: AppSettings.generateDeviceSecret(),
    deviceSigningSeed: seedB,
    deviceName: 'Android P2',
    roomId: roomId,
    pairKey: pairKey,
    relayUrl: relayUrl,
    httpPort: 0,
    discoveryPort: 0,
    trustedPeers: {
      'win-p2-dev-0001': TrustedPeer(
        deviceId: 'win-p2-dev-0001',
        publicKey: pubA,
        displayName: 'Windows P2',
      ),
    },
  );

  return (win, android);
}

Uint8List _deterministicBytes(int length, {int seed = 7}) {
  final rng = Random(seed);
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = rng.nextInt(256);
  }
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('P2-1: FilePathSafety & Cryptographic Chunk Metadata Bounds', () {
    test('sanitizes path traversal, dotfiles, trailing dots, Windows reserved names, and UTF-8 bounds', () {
      expect(
        FilePathSafety.sanitizeFileName('../../etc/passwd'),
        equals('passwd'),
      );
      expect(
        FilePathSafety.sanitizeFileName(r'C:\Windows\System32\cmd.exe'),
        equals('cmd.exe'),
      );
      expect(
        FilePathSafety.sanitizeFileName('.env'),
        equals('file_env'),
      );
      expect(
        FilePathSafety.sanitizeFileName('CON.txt'),
        equals('_CON.txt'),
      );
      expect(
        FilePathSafety.sanitizeFileName('nul.tar.gz'),
        equals('_nul.tar.gz'),
      );
      expect(
        FilePathSafety.sanitizeFileName('invoice.pdf. . '),
        equals('invoice.pdf'),
      );
      expect(FilePathSafety.sanitizeFileName('...'), isNotEmpty);

      final longChinese = '${'季度财务汇总报告测试文件名' * 15}.pdf';
      final sanitized = FilePathSafety.sanitizeFileName(longChinese);
      expect(sanitized.endsWith('.pdf'), isTrue);
      expect(sanitized.runes.length, lessThanOrEqualTo(ProtocolConstants.maxFileNameRunes));
      expect(
        utf8.encode(sanitized).length,
        lessThanOrEqualTo(ProtocolConstants.maxFileNameUtf8Bytes),
      );
    });
  });

  group('P2-2: Multi-Chunk LAN Direct E2EE File Transfer & Non-Overwriting Exclusive Save', () {
    test('transfers 600 KiB multi-chunk file over LAN byte-for-byte and avoids overwriting existing files', () async {
      final cipher = AesGcmPayloadCipher();
      final tempRoot = await Directory.systemTemp.createTemp('fota_p2_lan_');
      addTearDown(() => tempRoot.delete(recursive: true));

      final senderDir = Directory('${tempRoot.path}/sender')..createSync();
      final receiverDir = Directory('${tempRoot.path}/receiver')..createSync();

      // 600 KiB = 3 chunks (256 KiB + 256 KiB + 88 KiB)
      final payloadBytes = _deterministicBytes(600 * 1024, seed: 101);
      final sourceFile = File('${senderDir.path}/architecture_diagram.png');
      await sourceFile.writeAsBytes(payloadBytes, flush: true);

      final (winSettings, andSettings) = await _createPairedDevices(cipher: cipher);

      final winRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(
          winSettings.copyWith(routePreference: TransferRoutePreference.lanOnly),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: receiverDir.path,
        ),
        autoStart: false,
      );
      final andRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(
          andSettings.copyWith(routePreference: TransferRoutePreference.lanOnly),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: senderDir.path,
        ),
        autoStart: false,
      );
      addTearDown(winRouter.dispose);
      addTearDown(andRouter.dispose);

      await winRouter.initialize(startNetwork: true);
      await andRouter.initialize(startNetwork: true);

      final winPeer = PeerDevice(
        deviceId: winSettings.deviceId,
        deviceName: winSettings.deviceName,
        platform: DevicePlatform.windows,
        lanAddress: '127.0.0.1',
        lanPort: winRouter.lanBoundPort!,
      );

      // 1st file transfer: saves as `architecture_diagram.png`
      final res1 = await andRouter.sendFile(sourceFile, target: winPeer);
      expect(res1.deliveredCount, equals(1));
      expect(res1.shouldClearComposer, isTrue);
      expect(andRouter.history.first.deliveryStatus, equals(DeliveryStatus.delivered));
      expect(andRouter.history.first.completedChunks, equals(3));
      expect(andRouter.history.first.totalChunks, equals(3));

      expect(winRouter.history.length, equals(1));
      final rec1 = winRouter.history.first;
      expect(rec1.kind, equals(TransferKind.file));
      expect(rec1.savedPath, isNotNull);
      expect(await File(rec1.savedPath!).readAsBytes(), equals(payloadBytes));

      // 2nd distinct transfer with same filename: must NOT overwrite 1st file!
      final payloadBytes2 = _deterministicBytes(12 * 1024, seed: 202);
      final sourceFile2 = File('${senderDir.path}/other_dir_same_name.png');
      await sourceFile2.writeAsBytes(payloadBytes2, flush: true);

      final res2 = await andRouter.sendFile(
        sourceFile2,
        preferredFileName: 'architecture_diagram.png',
        target: winPeer,
      );
      expect(res2.deliveredCount, equals(1));
      expect(winRouter.history.length, equals(2));

      final rec2 = winRouter.history.first;
      expect(rec2.savedPath, isNot(equals(rec1.savedPath)));
      expect(rec2.savedPath!.endsWith('architecture_diagram (1).png'), isTrue);
      // Verify 1st file is completely untouched and 2nd file has its exact bytes:
      expect(await File(rec1.savedPath!).readAsBytes(), equals(payloadBytes));
      expect(await File(rec2.savedPath!).readAsBytes(), equals(payloadBytes2));

      // Verify `.staging` holds zero leftover `.part` files:
      final stagingDir = Directory('${receiverDir.path}/.staging');
      if (await stagingDir.exists()) {
        final leftovers = await stagingDir.list().toList();
        expect(leftovers, isEmpty);
      }
    });
  });

  group('P2-3: Cloud Chunked E2EE File Transfer, ACK Retries, Tamper Rejection & LAN->Cloud Resume', () {
    test('retries dropped Cloud file_ack idempotently, resumes mid-file LAN drop over Cloud, and rejects tampered SHA-256', () async {
      final cipher = AesGcmPayloadCipher();
      final tempRoot = await Directory.systemTemp.createTemp('fota_p2_cloud_');
      addTearDown(() => tempRoot.delete(recursive: true));

      final senderDir = Directory('${tempRoot.path}/sender')..createSync();
      final receiverDir = Directory('${tempRoot.path}/receiver')..createSync();

      var dropFirstChunk1Ack = false;

      final relaySrv = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => relaySrv.close(force: true));
      final clients = <String, WebSocket>{};
      final profiles = <String, Map<String, dynamic>>{};

      relaySrv.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        String? authedId;
        ws.listen(
          (raw) {
            final map = jsonDecode(raw as String) as Map<String, dynamic>;
            if (map['type'] == 'auth') {
              authedId = map['deviceId'] as String;
              clients[authedId!] = ws;
              profiles[authedId!] = {
                'deviceId': authedId,
                'deviceName': map['deviceName'],
                'platform': map['platform'],
              };
              for (final c in clients.values) {
                c.add(jsonEncode({
                  'type': 'peers',
                  'protocolVersion': 2,
                  'peers': profiles.values.toList(),
                }));
              }
            } else if (map['type'] == 'relay' && authedId != null) {
              final targetId = map['targetDeviceId'] as String;
              final payload = map['payload'] as Map<String, dynamic>;
              if (payload['frameKind'] == 'file_ack' &&
                  payload['chunkIndex'] == 1 &&
                  dropFirstChunk1Ack) {
                dropFirstChunk1Ack = false;
                return; // Drop 1st ACK for chunk #1 to test chunk retry!
              }
              clients[targetId]?.add(jsonEncode({
                'type': 'relay',
                'protocolVersion': 2,
                'roomId': map['roomId'],
                'fromDeviceId': authedId,
                'targetDeviceId': targetId,
                'payload': payload,
              }));
            }
          },
          onDone: () {
            if (authedId != null) {
              clients.remove(authedId);
              profiles.remove(authedId);
            }
          },
        );
      });

      final (winSettings, andSettings) = await _createPairedDevices(
        cipher: cipher,
        relayUrl: 'ws://127.0.0.1:${relaySrv.port}/ws',
      );

      // Shared ReplayStore & InboundFileCoordinator on Windows receiver so we can test
      // mid-file LAN failure seamlessly resuming over Cloud Relay!
      final winReplay = InMemoryReplayStore();
      final winCoordinator = InboundFileCoordinator(
        cipher: cipher,
        replayStore: winReplay,
        receiveDirectoryProvider: () async => receiverDir.path,
      );
      final winReceived = <TransferRecord>[];

      // Flaky LAN HTTP server that accepts & ACKs chunk 0, then drops TCP on chunk 1!
      final flakyLanFileServer = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => flakyLanFileServer.close(force: true));
      flakyLanFileServer.listen((req) async {
        final rawBody = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(rawBody) as Map<String, dynamic>;
        final idx = decoded['chunkIndex'] as int;
        if (idx >= 1) {
          final sock = await req.response.detachSocket(writeHeaders: false);
          sock.destroy();
          return;
        }
        final decision = await winCoordinator.verifyAndAcceptChunk(
          message: decoded,
          settings: winSettings,
          channel: TransportChannel.lan,
        );
        final ackAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
        final ackMeta = LanFileChunkAckMetadata(
          protocolVersion: 2,
          roomId: winSettings.roomId,
          senderId: decision.senderId!,
          receiverId: winSettings.deviceId,
          transferId: decision.transferId!,
          chunkIndex: decision.chunkIndex!,
          totalChunks: decision.totalChunks!,
          fileSha256: decision.fileSha256!,
          status: 'chunk_received',
          ackAtMs: ackAtMs,
        );
        final sig = await cipher.signLanFileChunkAck(
          signingSeed: winSettings.deviceSigningSeed,
          ack: ackMeta,
        );
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'protocolVersion': 2,
            'status': 'chunk_received',
            'id': decision.transferId,
            'chunkIndex': decision.chunkIndex,
            'totalChunks': decision.totalChunks,
            'fileSha256': decision.fileSha256,
            'receiverId': winSettings.deviceId,
            'ackAtMs': ackAtMs,
            'signature': sig,
          }));
        await req.response.close();
      });

      final winCloud = CloudRelayService(
        cipher: cipher,
        inboundGuard: InboundTransferGuard(
          cipher: cipher,
          replayStore: winReplay,
        ),
        inboundFileCoordinator: winCoordinator,
        onPeersUpdated: (_) {},
        onIncomingTransfer: (r, _) => winReceived.add(r),
        onStatusChanged: (_, _) {},
      );
      addTearDown(winCloud.stop);
      await winCloud.start(winSettings);

      final andRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(
          andSettings.copyWith(routePreference: TransferRoutePreference.auto),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: senderDir.path,
        ),
        lanFileChunkTimeout: const Duration(milliseconds: 500),
        cloudFileChunkAckTimeout: const Duration(milliseconds: 250),
        cloudMaxSendAttempts: 2,
        autoStart: false,
      );
      addTearDown(andRouter.dispose);
      await andRouter.initialize(startNetwork: true);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      // 560 KiB = 3 chunks; LAN accepts chunk 0 then drops on chunk 1, AND Cloud drops
      // 1st ACK on chunk 1 -> must still complete exact-once with identical bytes!
      dropFirstChunk1Ack = true;
      final fileBytes = _deterministicBytes(560 * 1024, seed: 303);
      final srcFile = File('${senderDir.path}/hybrid_resume.pdf');
      await srcFile.writeAsBytes(fileBytes, flush: true);

      final hybridPeer = PeerDevice(
        deviceId: winSettings.deviceId,
        deviceName: winSettings.deviceName,
        platform: DevicePlatform.windows,
        lanAddress: '127.0.0.1',
        lanPort: flakyLanFileServer.port,
        cloudOnline: true,
      );

      final result = await andRouter.sendFile(srcFile, target: hybridPeer);
      expect(result.deliveredCount, equals(1));
      expect(winReceived.length, equals(1));
      expect(
        await File(winReceived.single.savedPath!).readAsBytes(),
        equals(fileBytes),
      );
      expect(andRouter.history.single.channel, equals(TransportChannel.cloud));
      expect(
        andRouter.history.single.deliveryStatus,
        equals(DeliveryStatus.delivered),
      );

      // Tamper test: valid chunk AEAD & signature, but forged whole-file `fileSha256` ->
      // InboundFileCoordinator MUST reject on final chunk and delete `.part`!
      final wrongSha = AppSettings.generatePairKey(); // random 32B != real SHA-256
      final smallClear = Uint8List.fromList([1, 2, 3, 4, 5]);
      final sentAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      final badMeta = FileChunkAuthMetadata(
        protocolVersion: 2,
        roomId: winSettings.roomId,
        senderId: andSettings.deviceId,
        recipientId: winSettings.deviceId,
        transferId: 'tx-bad-sha-0001',
        fileName: 'corrupt.bin',
        mimeType: 'application/octet-stream',
        totalBytes: smallClear.length,
        totalChunks: 1,
        fileSha256: wrongSha,
        chunkIndex: 0,
        chunkPlainBytes: smallClear.length,
        sentAtMs: sentAtMs,
      );
      final env = await cipher.encryptFileChunk(
        clearBytes: smallClear,
        pairKey: andSettings.pairKey,
        metadata: badMeta,
      );
      final sig = await cipher.signFileChunk(
        signingSeed: andSettings.deviceSigningSeed,
        metadata: badMeta,
        envelope: env,
      );
      final badDecision = await winCoordinator.verifyAndAcceptChunk(
        message: {
          'protocolVersion': 2,
          'id': 'tx-bad-sha-0001',
          'roomId': winSettings.roomId,
          'senderId': andSettings.deviceId,
          'recipientId': winSettings.deviceId,
          'kind': 'file',
          'fileName': 'corrupt.bin',
          'mimeType': 'application/octet-stream',
          'totalBytes': smallClear.length,
          'totalChunks': 1,
          'fileSha256': wrongSha,
          'chunkIndex': 0,
          'chunkPlainBytes': smallClear.length,
          'sentAtMs': sentAtMs,
          'senderSignature': sig,
          'envelope': env.toJson(),
        },
        settings: winSettings,
        channel: TransportChannel.lan,
      );
      expect(badDecision.status, equals(InboundFileChunkStatus.rejected));
      expect(File('${receiverDir.path}/corrupt.bin').existsSync(), isFalse);
      expect(winCoordinator.activeSessionCount, equals(0));
    });
  });

  group('P2-4: Windows Tray / Global Hotkey & Android Shared File UI Integration', () {
    test('MethodChannelPlatformBridge handles Windows desktop config, hotkey events, and file intake', () async {
      final calls = <MethodCall>[];
      const channel = MethodChannel(MethodChannelPlatformBridge.channelName);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'pickFile') {
          return {
            'path': '/tmp/demo_photo.jpg',
            'name': '../demo_photo.jpg',
            'size': 4096,
            'mimeType': 'image/jpeg',
          };
        }
        if (call.method == 'getDefaultReceiveDirectory') {
          return r'C:\Users\Demo\Downloads\FOTA';
        }
        return true;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final bridge = MethodChannelPlatformBridge(
        channel: channel,
        isAndroidOverride: false,
        isWindowsOverride: true,
      );
      addTearDown(bridge.dispose);

      await bridge.configureDesktopIntegration(
        minimizeToTray: true,
        enableGlobalHotkey: false,
      );
      expect(
        calls.any((c) =>
            c.method == 'configureDesktopIntegration' &&
            (c.arguments as Map)['minimizeToTray'] == true &&
            (c.arguments as Map)['enableGlobalHotkey'] == false),
        isTrue,
      );

      final picked = await bridge.pickFile();
      expect(picked, isNotNull);
      expect(picked!.fileName, equals('demo_photo.jpg')); // Traversal stripped!
      expect(picked.isImage, isTrue);

      final dir = await bridge.getDefaultReceiveDirectory();
      expect(dir, equals(r'C:\Users\Demo\Downloads\FOTA'));

      // Simulate native Win32 WM_HOTKEY callback (`onQuickSendHotkey`):
      var hotkeyCount = 0;
      final sub = bridge.quickSendHotkeyStream.listen((_) => hotkeyCount++);
      addTearDown(sub.cancel);

      final codec = const StandardMethodCodec();
      final encoded = codec.encodeMethodCall(
        const MethodCall('onQuickSendHotkey'),
      );
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
        MethodChannelPlatformBridge.channelName,
        encoded,
        (_) {},
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(hotkeyCount, equals(1));
    });

    test('Windows global hotkey triggers clipboard quick-send when enabled and ignores when disabled', () async {
      // Mock Flutter system Clipboard:
      String clipboardText = 'Hotkey quick-send payload!';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') {
          return {'text': clipboardText};
        }
        if (call.method == 'Clipboard.setData') {
          clipboardText = (call.arguments as Map)['text'] as String;
          return null;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final cipher = AesGcmPayloadCipher();
      final (winSettings, andSettings) = await _createPairedDevices(cipher: cipher);
      final winBridge = NoopPlatformBridge();
      final andBridge = NoopPlatformBridge();

      final andRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(
          andSettings.copyWith(routePreference: TransferRoutePreference.lanOnly),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: andBridge,
        autoStart: false,
      );
      final winRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(
          winSettings.copyWith(routePreference: TransferRoutePreference.lanOnly),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: winBridge,
        autoStart: false,
      );
      addTearDown(andRouter.dispose);
      addTearDown(winRouter.dispose);

      await andRouter.initialize(startNetwork: true);
      await winRouter.initialize(startNetwork: true);
      expect(winBridge.desktopConfigCallCount, equals(1));
      expect(winBridge.lastMinimizeToTray, isTrue);
      expect(winBridge.lastEnableGlobalHotkey, isTrue);

      // Inject LAN peer discovery into winRouter via settings/loopback:
      // Send a real UDP announce or test via Cloud — let's connect via UDP loopback discovery!
      final rawUdp = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(rawUdp.close);
      // Simpler: verify hotkey suppression when disabled vs enabled via _HotkeySpyRouter:
      await winRouter.updateSettings(
        winRouter.settings.copyWith(
          minimizeToTray: false,
          enableGlobalHotkey: false,
        ),
      );
      expect(winBridge.lastMinimizeToTray, isFalse);
      expect(winBridge.lastEnableGlobalHotkey, isFalse);

      // Firing hotkey while disabled does NOT change statusMessage:
      winBridge.triggerQuickSendHotkeyForTest();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(winRouter.statusMessage, isNull);

      // Re-enabling hotkey and firing triggers sendClipboard():
      await winRouter.updateSettings(
        winRouter.settings.copyWith(enableGlobalHotkey: true),
      );
      expect(winBridge.lastEnableGlobalHotkey, isTrue);
      winBridge.triggerQuickSendHotkeyForTest();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(winRouter.statusMessage, startsWith('快捷键快传：'));
    });

    testWidgets('FotaApp switches to Home on shared file, renders desktop toggles in SettingsPage, and preserves new shared file during in-flight send', (tester) async {
      final bridge = NoopPlatformBridge();
      final router = _ControllableFileSendRouter(platformBridge: bridge);
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      await tester.pumpWidget(FotaApp(router: router));

      // Navigate to Settings tab first:
      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();

      // Push Android shared image draft -> switches to Home tab & previews attachment without auto-sending!
      bridge.pushSharedFileForTest(
        const SharedFileAttachment(
          path: '/tmp/shared_1.png',
          fileName: 'shared_1.png',
          sizeBytes: 12345,
          mimeType: 'image/png',
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('shared_1.png'), findsOneWidget);
      expect(find.text('发送文件'), findsOneWidget);
      expect(router.history, isEmpty);

      // Start sending `shared_1.png`, then push `shared_2.pdf` while `sendFile` is awaiting ACK:
      await tester.tap(find.text('发送文件'));
      await tester.pump();
      expect(router.pendingFileSend, isNotNull);

      bridge.pushSharedFileForTest(
        const SharedFileAttachment(
          path: '/tmp/shared_2.pdf',
          fileName: 'shared_2.pdf',
          sizeBytes: 54321,
          mimeType: 'application/pdf',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('shared_2.pdf'), findsOneWidget);

      // Complete earlier send -> `shared_2.pdf` MUST remain attached!
      router.pendingFileSend!.complete(
        const SendResult(message: '文件已送达', deliveredCount: 1),
      );
      await tester.pumpAndSettle();
      expect(find.text('shared_2.pdf'), findsOneWidget);

      // Also verify SettingsPage desktop integration switches save cleanly:
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsPage(
              router: router,
              showDesktopOptionsOverride: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('关闭窗口时最小化到系统托盘'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('关闭窗口时最小化到系统托盘'), findsOneWidget);
      expect(find.text('启用全局剪贴板快传快捷键 (Ctrl+Alt+S)'), findsOneWidget);
    });
  });
}

class _ControllableFileSendRouter extends TransferRouter {
  _ControllableFileSendRouter({required PlatformBridge platformBridge})
      : super(
          settingsStore: InMemorySettingsStore(),
          replayStore: InMemoryReplayStore(),
          platformBridge: platformBridge,
          autoStart: false,
        );

  Completer<SendResult>? pendingFileSend;

  @override
  Future<SendResult> sendFile(
    File file, {
    String? preferredFileName,
    String? mimeHint,
    PeerDevice? target,
  }) {
    final c = Completer<SendResult>();
    pendingFileSend = c;
    return c.future;
  }
}
