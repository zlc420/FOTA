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
import 'package:fota_app/ui/pages/history_page.dart';
import 'package:fota_app/ui/pages/settings_page.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

      final (winSettings, andSettings) = await _createPairedDevices(
        cipher: cipher,
        relayUrl: 'ws://127.0.0.1:${relaySrv.port}/ws',
      );

      relaySrv.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        String? authedId;
        ws.listen(
          (raw) async {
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
              final rawPayload = map['payload'] as Map<String, dynamic>;
              if (dropFirstChunk1Ack && authedId == winSettings.deviceId) {
                final payload = rawPayload['frameKind'] == 'sealed_v1'
                    ? await cipher.unsealCloudPayload(
                        envelope: EncryptedEnvelope.fromJson(
                          rawPayload['envelope'] as Map<String, dynamic>,
                        ),
                        pairKey: winSettings.pairKey,
                        roomId: winSettings.roomId,
                        senderId: authedId!,
                        recipientId: targetId,
                      )
                    : rawPayload;
                if (payload['frameKind'] == 'file_ack' &&
                    payload['chunkIndex'] == 1) {
                  dropFirstChunk1Ack = false;
                  return; // Drop 1st ACK for chunk #1 to test chunk retry!
                }
              }
              clients[targetId]?.add(jsonEncode({
                'type': 'relay',
                'protocolVersion': 2,
                'roomId': map['roomId'],
                'fromDeviceId': authedId,
                'targetDeviceId': targetId,
                'payload': rawPayload,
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
      final peerPub = await AesGcmPayloadCipher().derivePublicKey(
        AppSettings.generateSigningSeed(),
      );
      const peerId = 'win-p2-inline-target';
      await router.updateSettings(
        router.settings.copyWith(
          trustedPeers: {
            peerId: TrustedPeer(
              deviceId: peerId,
              publicKey: peerPub,
              displayName: '办公室台式机',
              platform: DevicePlatform.windows,
            ),
          },
        ),
        restartNetwork: false,
      );
      router.debugInjectLanPeer(
        PeerDevice(
          deviceId: peerId,
          deviceName: '办公室台式机',
          platform: DevicePlatform.windows,
          lanAddress: '192.168.1.30',
          lanPort: 45820,
          lanLastSeen: DateTime.now(),
        ),
      );

      await tester.pumpWidget(FotaApp(router: router));

      // Navigate to History tab first:
      await tester.tap(find.text('记录'));
      await tester.pumpAndSettle();

      // Push Android shared image -> switches to Home tab & opens TargetDevicePickerSheet without auto-sending!
      bridge.pushSharedFileForTest(
        const SharedFileAttachment(
          path: '/tmp/shared_1.png',
          fileName: 'shared_1.png',
          sizeBytes: 12345,
          mimeType: 'image/png',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('选择接收设备'), findsOneWidget);
      expect(router.history, isEmpty);

      // Cancel to draft -> attachment card appears on HomePage:
      await tester.tap(find.byKey(const ValueKey('target_peer_cancel')));
      await tester.pumpAndSettle();
      expect(find.text('shared_1.png'), findsOneWidget);
      expect(find.text('发送文件 (1)'), findsOneWidget);

      // Start sending `shared_1.png` directly to the paired device, then push `shared_2.pdf` while `sendFile` is awaiting ACK:
      ScaffoldMessenger.of(tester.element(find.byType(Scaffold)))
          .clearSnackBars();
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byTooltip('发送文件到此设备'),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('发送文件到此设备'));
      await tester.pump();
      expect(router.pendingFileSend, isNotNull);
      await tester.scrollUntilVisible(
        find.text('隔空快传'),
        -120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();

      bridge.pushSharedFileForTest(
        const SharedFileAttachment(
          path: '/tmp/shared_2.pdf',
          fileName: 'shared_2.pdf',
          sizeBytes: 54321,
          mimeType: 'application/pdf',
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('target_peer_cancel')));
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

  group('PR #3 Codex Review Regressions', () {
    test('saving non-network settings keeps CloudRelayService & LanTransferService synchronized for subsequent text and file transfers', () async {
      final cipher = AesGcmPayloadCipher();
      final tempRoot = await Directory.systemTemp.createTemp('fota_pr3_sync_');
      addTearDown(() => tempRoot.delete(recursive: true));

      final relaySrv = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => relaySrv.close(force: true));
      final clients = <String, WebSocket>{};
      final profiles = <String, Map<String, dynamic>>{};

      relaySrv.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        String? authedId;
        ws.listen((raw) {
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
            clients[targetId]?.add(jsonEncode({
              'type': 'relay',
              'protocolVersion': 2,
              'roomId': map['roomId'],
              'fromDeviceId': authedId,
              'targetDeviceId': targetId,
              'payload': map['payload'],
            }));
          }
        });
      });

      final (winSettings, andSettings) = await _createPairedDevices(
        cipher: cipher,
        relayUrl: 'ws://127.0.0.1:${relaySrv.port}/ws',
      );

      final winRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(
          winSettings.copyWith(routePreference: TransferRoutePreference.cloudOnly),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: '${tempRoot.path}/win_recv',
        ),
        autoStart: false,
      );
      final andRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(
          andSettings.copyWith(routePreference: TransferRoutePreference.cloudOnly),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: '${tempRoot.path}/and_recv',
        ),
        autoStart: false,
      );
      addTearDown(winRouter.dispose);
      addTearDown(andRouter.dispose);

      await winRouter.initialize(startNetwork: true);
      await andRouter.initialize(startNetwork: true);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(andRouter.peers.length, equals(1));

      // Save non-network settings (skips network restart!) on BOTH routers:
      await winRouter.updateSettings(
        winRouter.settings.copyWith(
          autoCopyIncomingText: false,
          minimizeToTray: false,
        ),
      );
      await andRouter.updateSettings(
        andRouter.settings.copyWith(
          autoCopyIncomingText: false,
          enableGlobalHotkey: false,
        ),
      );

      // Cloud text + file sends MUST still succeed without dropping ACKs or frames!
      final textRes = await andRouter.sendText('Post-save cloud text');
      expect(textRes.deliveredCount, equals(1));
      expect(winRouter.history.first.content, equals('Post-save cloud text'));

      final sampleFile = File('${tempRoot.path}/post_save.bin')
        ..writeAsBytesSync(_deterministicBytes(48 * 1024, seed: 55), flush: true);
      final fileRes = await andRouter.sendFile(sampleFile);
      expect(fileRes.deliveredCount, equals(1));
      expect(winRouter.history.first.kind, equals(TransferKind.file));
    });

    test('PrefsReplayStore serializes concurrent text and file replay commits without losing either entry', () async {
      SharedPreferences.setMockInitialValues({});
      final realPrefs = await SharedPreferences.getInstance();
      final sharedReplay = PrefsReplayStore(
        prefsProvider: () async {
          await Future<void>.delayed(const Duration(milliseconds: 5));
          return realPrefs;
        },
      );

      final cipher = AesGcmPayloadCipher();
      final tempRoot = await Directory.systemTemp.createTemp('fota_pr3_race_');
      addTearDown(() => tempRoot.delete(recursive: true));
      final (winSettings, andSettings) = await _createPairedDevices(cipher: cipher);

      final textGuard = InboundTransferGuard(
        cipher: cipher,
        replayStore: sharedReplay,
      );
      final fileCoord = InboundFileCoordinator(
        cipher: cipher,
        replayStore: sharedReplay,
        receiveDirectoryProvider: () async => '${tempRoot.path}/recv',
      );

      final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      final textMeta = TransferAuthMetadata(
        protocolVersion: 2,
        roomId: winSettings.roomId,
        senderId: andSettings.deviceId,
        recipientId: winSettings.deviceId,
        transferId: 'tx-concurrent-text-01',
        kind: 'text',
        sentAtMs: nowMs,
      );
      final textEnv = await cipher.encryptText(
        plaintext: 'concurrent text',
        pairKey: andSettings.pairKey,
        metadata: textMeta,
      );
      final textSig = await cipher.signTransfer(
        signingSeed: andSettings.deviceSigningSeed,
        metadata: textMeta,
        envelope: textEnv,
      );
      final textMsg = {
        'protocolVersion': 2,
        'id': 'tx-concurrent-text-01',
        'roomId': winSettings.roomId,
        'senderId': andSettings.deviceId,
        'recipientId': winSettings.deviceId,
        'kind': 'text',
        'sentAtMs': nowMs,
        'senderSignature': textSig,
        'envelope': textEnv.toJson(),
      };

      final fileClear = Uint8List.fromList([9, 8, 7, 6]);
      final fileSha =
          await cipher.computeStreamSha256(Stream.value(fileClear));
      final fileMeta = FileChunkAuthMetadata(
        protocolVersion: 2,
        roomId: winSettings.roomId,
        senderId: andSettings.deviceId,
        recipientId: winSettings.deviceId,
        transferId: 'tx-concurrent-file-02',
        fileName: 'tiny.bin',
        mimeType: 'application/octet-stream',
        totalBytes: fileClear.length,
        totalChunks: 1,
        fileSha256: fileSha,
        chunkIndex: 0,
        chunkPlainBytes: fileClear.length,
        sentAtMs: nowMs,
      );
      final fileEnv = await cipher.encryptFileChunk(
        clearBytes: fileClear,
        pairKey: andSettings.pairKey,
        metadata: fileMeta,
      );
      final fileSig = await cipher.signFileChunk(
        signingSeed: andSettings.deviceSigningSeed,
        metadata: fileMeta,
        envelope: fileEnv,
      );
      final fileMsg = {
        'protocolVersion': 2,
        'id': 'tx-concurrent-file-02',
        'roomId': winSettings.roomId,
        'senderId': andSettings.deviceId,
        'recipientId': winSettings.deviceId,
        'kind': 'file',
        'fileName': 'tiny.bin',
        'mimeType': 'application/octet-stream',
        'totalBytes': fileClear.length,
        'totalChunks': 1,
        'fileSha256': fileSha,
        'chunkIndex': 0,
        'chunkPlainBytes': fileClear.length,
        'sentAtMs': nowMs,
        'senderSignature': fileSig,
        'envelope': fileEnv.toJson(),
      };

      final results = await Future.wait([
        textGuard.verifyAndAccept(
          message: textMsg,
          settings: winSettings,
          channel: TransportChannel.lan,
        ),
        fileCoord.verifyAndAcceptChunk(
          message: fileMsg,
          settings: winSettings,
          channel: TransportChannel.lan,
        ),
      ]);
      expect((results[0] as InboundDecision).status, equals(InboundStatus.accepted));
      expect(
        (results[1] as InboundFileChunkDecision).status,
        equals(InboundFileChunkStatus.completed),
      );

      // Replaying BOTH on a brand-new PrefsReplayStore reading from disk MUST return duplicate!
      final reloadedReplay = PrefsReplayStore(prefsProvider: () async => realPrefs);
      final textGuard2 = InboundTransferGuard(
        cipher: cipher,
        replayStore: reloadedReplay,
      );
      final fileCoord2 = InboundFileCoordinator(
        cipher: cipher,
        replayStore: reloadedReplay,
        receiveDirectoryProvider: () async => '${tempRoot.path}/recv',
      );
      expect(
        (await textGuard2.verifyAndAccept(
          message: textMsg,
          settings: winSettings,
          channel: TransportChannel.lan,
        ))
            .status,
        equals(InboundStatus.duplicate),
      );
      expect(
        (await fileCoord2.verifyAndAcceptChunk(
          message: fileMsg,
          settings: winSettings,
          channel: TransportChannel.lan,
        ))
            .status,
        equals(InboundFileChunkStatus.duplicate),
      );
    });

    test('max-length 255-byte UTF-8 filename collision suffix stays within filesystem bounds, and post-commit generation flip rolls back file & replay', () async {
      final cipher = AesGcmPayloadCipher();
      final tempRoot = await Directory.systemTemp.createTemp('fota_pr3_bounds_');
      addTearDown(() => tempRoot.delete(recursive: true));
      final recvDir = Directory('${tempRoot.path}/recv')..createSync();

      final (winSettings, andSettings) = await _createPairedDevices(cipher: cipher);

      // 1. 85 Chinese chars + '.pdf' -> sanitized to 253 UTF-8 bytes; receiving a 2nd file
      //    with the exact same name MUST truncate stem so ' (1).pdf' stays <= 255 UTF-8 bytes!
      final longRawName = '${'中' * 90}.pdf';
      final sanitized = FilePathSafety.sanitizeFileName(longRawName);
      expect(utf8.encode(sanitized).length, lessThanOrEqualTo(255));
      expect(utf8.encode(sanitized).length, greaterThan(251));

      final coord = InboundFileCoordinator(
        cipher: cipher,
        replayStore: InMemoryReplayStore(),
        receiveDirectoryProvider: () async => recvDir.path,
      );

      Future<InboundFileChunkDecision> sendOneChunkFile(String txId) async {
        final bytes = Uint8List.fromList(utf8.encode('payload-$txId'));
        final sha = await cipher.computeStreamSha256(Stream.value(bytes));
        final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
        final meta = FileChunkAuthMetadata(
          protocolVersion: 2,
          roomId: winSettings.roomId,
          senderId: andSettings.deviceId,
          recipientId: winSettings.deviceId,
          transferId: txId,
          fileName: sanitized,
          mimeType: 'application/pdf',
          totalBytes: bytes.length,
          totalChunks: 1,
          fileSha256: sha,
          chunkIndex: 0,
          chunkPlainBytes: bytes.length,
          sentAtMs: nowMs,
        );
        final env = await cipher.encryptFileChunk(
          clearBytes: bytes,
          pairKey: andSettings.pairKey,
          metadata: meta,
        );
        final sig = await cipher.signFileChunk(
          signingSeed: andSettings.deviceSigningSeed,
          metadata: meta,
          envelope: env,
        );
        return coord.verifyAndAcceptChunk(
          message: {
            'protocolVersion': 2,
            'id': txId,
            'roomId': winSettings.roomId,
            'senderId': andSettings.deviceId,
            'recipientId': winSettings.deviceId,
            'kind': 'file',
            'fileName': sanitized,
            'mimeType': 'application/pdf',
            'totalBytes': bytes.length,
            'totalChunks': 1,
            'fileSha256': sha,
            'chunkIndex': 0,
            'chunkPlainBytes': bytes.length,
            'sentAtMs': nowMs,
            'senderSignature': sig,
            'envelope': env.toJson(),
          },
          settings: winSettings,
          channel: TransportChannel.lan,
        );
      }

      final d1 = await sendOneChunkFile('tx-utf8-max-001');
      final d2 = await sendOneChunkFile('tx-utf8-max-002');
      expect(d1.status, equals(InboundFileChunkStatus.completed));
      expect(d2.status, equals(InboundFileChunkStatus.completed));
      expect(d2.record!.fileName!.endsWith(' (1).pdf'), isTrue);
      expect(utf8.encode(d2.record!.fileName!).length, lessThanOrEqualTo(255));

      // 2. Post-commit generation flip rolls back BOTH destFile AND replayStore entry!
      var genCurrent = true;
      final innerReplay = InMemoryReplayStore();
      final flippingReplay = _GenerationFlippingReplayStore(
        innerReplay,
        onCommitted: () => genCurrent = false,
      );
      final rollbackDir = Directory('${tempRoot.path}/rollback_recv')..createSync();
      final rollbackCoord = InboundFileCoordinator(
        cipher: cipher,
        replayStore: flippingReplay,
        receiveDirectoryProvider: () async => rollbackDir.path,
      );

      final rbBytes = Uint8List.fromList([1, 2, 3, 4]);
      final rbSha = await cipher.computeStreamSha256(Stream.value(rbBytes));
      final rbNow = DateTime.now().toUtc().millisecondsSinceEpoch;
      final rbMeta = FileChunkAuthMetadata(
        protocolVersion: 2,
        roomId: winSettings.roomId,
        senderId: andSettings.deviceId,
        recipientId: winSettings.deviceId,
        transferId: 'tx-gen-flip-003',
        fileName: 'stale.txt',
        mimeType: 'text/plain',
        totalBytes: rbBytes.length,
        totalChunks: 1,
        fileSha256: rbSha,
        chunkIndex: 0,
        chunkPlainBytes: rbBytes.length,
        sentAtMs: rbNow,
      );
      final rbEnv = await cipher.encryptFileChunk(
        clearBytes: rbBytes,
        pairKey: andSettings.pairKey,
        metadata: rbMeta,
      );
      final rbSig = await cipher.signFileChunk(
        signingSeed: andSettings.deviceSigningSeed,
        metadata: rbMeta,
        envelope: rbEnv,
      );
      final rbDecision = await rollbackCoord.verifyAndAcceptChunk(
        message: {
          'protocolVersion': 2,
          'id': 'tx-gen-flip-003',
          'roomId': winSettings.roomId,
          'senderId': andSettings.deviceId,
          'recipientId': winSettings.deviceId,
          'kind': 'file',
          'fileName': 'stale.txt',
          'mimeType': 'text/plain',
          'totalBytes': rbBytes.length,
          'totalChunks': 1,
          'fileSha256': rbSha,
          'chunkIndex': 0,
          'chunkPlainBytes': rbBytes.length,
          'sentAtMs': rbNow,
          'senderSignature': rbSig,
          'envelope': rbEnv.toJson(),
        },
        settings: winSettings,
        channel: TransportChannel.lan,
        isGenerationCurrent: () => genCurrent,
      );

      expect(rbDecision.status, equals(InboundFileChunkStatus.rejected));
      expect(File('${rollbackDir.path}/stale.txt').existsSync(), isFalse);
      expect(innerReplay.debugEntries, isEmpty);
    });

    testWidgets('HistoryPage exposes export/reveal button for received files and invokes PlatformBridge', (tester) async {
      String? exportedPath;
      String? exportedName;
      const channel = MethodChannel(MethodChannelPlatformBridge.channelName);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'exportReceivedFile') {
          final args = call.arguments as Map;
          exportedPath = args['sourcePath'] as String?;
          exportedName = args['suggestedName'] as String?;
          return true;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final bridge = MethodChannelPlatformBridge(
        channel: channel,
        isAndroidOverride: true,
        isWindowsOverride: false,
      );
      addTearDown(bridge.dispose);

      final router = _SeededHistoryRouter(
        platformBridge: bridge,
        seededHistory: [
          TransferRecord(
            id: 'tx-recv-file-ui-01',
            direction: TransferDirection.received,
            kind: TransferKind.file,
            channel: TransportChannel.lan,
            peerName: 'Windows P2',
            content: 'scan_doc.pdf (12.0 KB)',
            createdAt: DateTime.utc(2026, 12, 5),
            fileName: 'scan_doc.pdf',
            fileSize: 12288,
            mimeType: 'application/pdf',
            savedPath: '/data/user/0/com.fota.fota_app/no_backup/received_files/scan_doc.pdf',
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: HistoryPage(router: router)),
        ),
      );
      await tester.pumpAndSettle();

      final exportBtn = find.byIcon(Icons.save_alt);
      expect(exportBtn, findsOneWidget);
      await tester.tap(exportBtn);
      await tester.pumpAndSettle();

      expect(
        exportedPath,
        equals('/data/user/0/com.fota.fota_app/no_backup/received_files/scan_doc.pdf'),
      );
      expect(exportedName, equals('scan_doc.pdf'));
      expect(find.text('已导出或打开已接收文件'), findsOneWidget);
    });

    test('tray menu quick-send remains functional when global hotkey is disabled', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') {
          return <String, dynamic>{'text': 'tray-quick-send-payload'};
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      const testChannel = MethodChannel('com.fota.test/pr3_tray_quick_send');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(testChannel, (call) async {
        if (call.method == 'configureDesktopIntegration') return true;
        if (call.method == 'listReceivedFiles') return <Map<String, Object>>[];
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(testChannel, null);
      });

      final bridge = MethodChannelPlatformBridge(
        channel: testChannel,
        isAndroidOverride: false,
        isWindowsOverride: true,
      );
      final cipher = AesGcmPayloadCipher();
      final (winSettings, _) = await _createPairedDevices(cipher: cipher);
      final router = TransferRouter(
        settingsStore: InMemorySettingsStore(
          winSettings.copyWith(
            routePreference: TransferRoutePreference.lanOnly,
            enableGlobalHotkey: false,
          ),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
        autoStart: false,
      );
      addTearDown(router.dispose);

      await router.initialize(startNetwork: false);
      expect(router.settings.enableGlobalHotkey, isFalse);

      // Simulate stray keyboard hotkey event -> must be ignored when disabled:
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
        testChannel.name,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('onQuickSendHotkey'),
        ),
        (_) {},
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(router.statusMessage, isNull);

      // Simulate tray context menu selection -> must still execute quick-send:
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
        testChannel.name,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('onTrayQuickSend'),
        ),
        (_) {},
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(router.statusMessage, startsWith('托盘快传：'));
    });

    test('multi-chunk outbound LAN file send cancels immediately on pairing rotation or switch to cloud-only', () async {
      final cipher = AesGcmPayloadCipher();
      final tempRoot = await Directory.systemTemp.createTemp('fota_pr3_lancancel_');
      addTearDown(() => tempRoot.delete(recursive: true));

      final (senderSettings, receiverSettings) =
          await _createPairedDevices(cipher: cipher);

      final receivedChunkIndices = <int>[];
      final chunk0AckGate = Completer<void>();
      final chunk0Arrived = Completer<void>();

      final lanServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => lanServer.close(force: true));

      lanServer.listen((req) async {
        final rawBody = await utf8.decoder.bind(req).join();
        final body = jsonDecode(rawBody) as Map<String, dynamic>;
        final idx = body['chunkIndex'] as int;
        final totalChunks = body['totalChunks'] as int;
        final sha = body['fileSha256'] as String;
        final txId = body['id'] as String;
        receivedChunkIndices.add(idx);

        if (idx == 0 && !chunk0Arrived.isCompleted) {
          chunk0Arrived.complete();
          await chunk0AckGate.future;
        }

        final ackAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
        final status =
            idx == totalChunks - 1 ? 'received' : 'chunk_received';
        final sig = await cipher.signLanFileChunkAck(
          signingSeed: receiverSettings.deviceSigningSeed,
          ack: LanFileChunkAckMetadata(
            protocolVersion: ProtocolConstants.protocolVersion,
            roomId: senderSettings.roomId,
            senderId: senderSettings.deviceId,
            receiverId: receiverSettings.deviceId,
            transferId: txId,
            chunkIndex: idx,
            totalChunks: totalChunks,
            fileSha256: sha,
            status: status,
            ackAtMs: ackAtMs,
          ),
        );
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'protocolVersion': ProtocolConstants.protocolVersion,
            'status': status,
            'id': txId,
            'chunkIndex': idx,
            'totalChunks': totalChunks,
            'fileSha256': sha,
            'receiverId': receiverSettings.deviceId,
            'ackAtMs': ackAtMs,
            'signature': sig,
          }));
        await req.response.close();
      });

      final senderRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(
          senderSettings.copyWith(
            httpPort: 0,
            discoveryPort: 0,
            routePreference: TransferRoutePreference.lanOnly,
          ),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: '${tempRoot.path}/sender_recv',
        ),
        autoStart: false,
      );
      addTearDown(senderRouter.dispose);
      await senderRouter.initialize(startNetwork: true);

      // Create a 3-chunk (600 KiB) file:
      final srcFile = File('${tempRoot.path}/cancel_mid_lan.bin');
      await srcFile.writeAsBytes(Uint8List(600 * 1024));

      final targetPeer = PeerDevice(
        deviceId: receiverSettings.deviceId,
        deviceName: receiverSettings.deviceName,
        platform: DevicePlatform.android,
        lanAddress: '127.0.0.1',
        lanPort: lanServer.port,
        lanLastSeen: DateTime.now(),
      );

      final sendFuture = senderRouter.sendFile(srcFile, target: targetPeer);
      await chunk0Arrived.future;

      // Rotate pairing credentials while chunk 0 is in flight:
      await senderRouter.resetCredentialsAndStart(startNetwork: false);
      chunk0AckGate.complete();

      final result = await sendFuture;
      expect(result.deliveredCount, equals(0));
      expect(result.failedCount, equals(1));
      // Subsequent chunks (1 and 2) MUST NOT be sent to the old-group peer:
      expect(receivedChunkIndices, equals([0]));
    });

    test('received files remain discoverable, exportable, and deletable after clearHistory() and across app restarts', () async {
      final cipher = AesGcmPayloadCipher();
      final tempRoot = await Directory.systemTemp.createTemp('fota_pr3_persist_recv_');
      addTearDown(() => tempRoot.delete(recursive: true));
      final andRecvDir = '${tempRoot.path}/android_no_backup_received';

      final (winSettings, andSettings) = await _createPairedDevices(cipher: cipher);
      final andBridge1 = NoopPlatformBridge(defaultReceiveDirectory: andRecvDir);
      final andRouter1 = TransferRouter(
        settingsStore: InMemorySettingsStore(
          andSettings.copyWith(
            httpPort: 0,
            discoveryPort: 0,
            routePreference: TransferRoutePreference.lanOnly,
          ),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: andBridge1,
        autoStart: false,
      );
      final winRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(
          winSettings.copyWith(
            httpPort: 0,
            discoveryPort: 0,
            routePreference: TransferRoutePreference.lanOnly,
          ),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: '${tempRoot.path}/win_recv',
        ),
        autoStart: false,
      );
      addTearDown(winRouter.dispose);

      await andRouter1.initialize(startNetwork: true);
      await winRouter.initialize(startNetwork: true);

      final srcFile = File('${tempRoot.path}/important_contract.pdf');
      await srcFile.writeAsBytes(Uint8List.fromList(List<int>.generate(4096, (i) => i % 251)));

      final sendRes = await winRouter.sendFile(
        srcFile,
        target: PeerDevice(
          deviceId: andSettings.deviceId,
          deviceName: andSettings.deviceName,
          platform: DevicePlatform.android,
          lanAddress: '127.0.0.1',
          lanPort: andRouter1.lanBoundPort,
          lanLastSeen: DateTime.now(),
        ),
      );
      expect(sendRes.deliveredCount, equals(1));
      expect(andRouter1.history.length, equals(1));
      expect(andRouter1.receivedFiles.length, equals(1));
      expect(andRouter1.receivedFiles.single.fileName, equals('important_contract.pdf'));

      // 1. Clear transient memory history -> receivedFiles MUST remain accessible:
      andRouter1.clearHistory();
      expect(andRouter1.history, isEmpty);
      expect(andRouter1.receivedFiles.length, equals(1));
      andRouter1.dispose();

      // 2. Simulate full Android app restart (fresh router with empty _history):
      final andBridge2 = NoopPlatformBridge(defaultReceiveDirectory: andRecvDir);
      final restartedRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(andSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: andBridge2,
        autoStart: false,
      );
      addTearDown(restartedRouter.dispose);

      await restartedRouter.initialize(startNetwork: false);
      expect(restartedRouter.history, isEmpty);
      expect(restartedRouter.receivedFiles.length, equals(1));
      final persistedFile = restartedRouter.receivedFiles.single;
      expect(persistedFile.fileName, equals('important_contract.pdf'));

      // 3. Export via directory-backed entry without needing _history:
      final exported = await restartedRouter.exportOrRevealDiskFile(persistedFile);
      expect(exported, isTrue);
      expect(andBridge2.lastExportedSourcePath, equals(persistedFile.filePath));

      // 4. Delete from receive directory when user cleans up storage:
      final deleted = await restartedRouter.deleteReceivedDiskFile(persistedFile);
      expect(deleted, isTrue);
      expect(restartedRouter.receivedFiles, isEmpty);
      expect(await File(persistedFile.filePath).exists(), isFalse);
    });

    testWidgets('HistoryPage renders directory-backed received files when history is empty and supports export & delete', (tester) async {
      String? exportedPath;
      String? deletedPath;
      final mockDiskFiles = <Map<String, Object>>[
        <String, Object>{
          'name': 'offline_invoice.pdf',
          'path': '/data/user/0/com.fota.fota_app/no_backup/received_files/offline_invoice.pdf',
          'size': 8192,
          'modifiedMs': 1765000000000,
        },
      ];

      const testChannel = MethodChannel('com.fota.test/pr3_disk_files_ui');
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
      final router = TransferRouter(
        settingsStore: InMemorySettingsStore(),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
        autoStart: false,
      );
      addTearDown(router.dispose);

      await router.initialize(startNetwork: false);
      expect(router.history, isEmpty);
      expect(router.receivedFiles.length, equals(1));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: HistoryPage(router: router)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('传送记录 (1)'), findsOneWidget);
      expect(find.text('offline_invoice.pdf'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.save_alt));
      await tester.pumpAndSettle();
      expect(
        exportedPath,
        equals('/data/user/0/com.fota.fota_app/no_backup/received_files/offline_invoice.pdf'),
      );

      await tester.tap(find.byIcon(Icons.delete_forever_outlined));
      await tester.pumpAndSettle();
      expect(
        deletedPath,
        equals('/data/user/0/com.fota.fota_app/no_backup/received_files/offline_invoice.pdf'),
      );
      expect(find.text('暂无隔空传送记录'), findsOneWidget);
    });

    test('atomic file publication rolls back on replay error and reconciles crash-interrupted .commit.json journals cleanly', () async {
      final cipher = AesGcmPayloadCipher();
      final tempRoot = await Directory.systemTemp.createTemp('fota_pr3_atomic_pub_');
      addTearDown(() => tempRoot.delete(recursive: true));
      final recvDirPath = '${tempRoot.path}/recv';
      await Directory(recvDirPath).create(recursive: true);

      final (senderSettings, receiverSettings) =
          await _createPairedDevices(cipher: cipher);

      var failReplayCommit = true;
      final backingReplay = InMemoryReplayStore();
      final inspectingReplayStore = _InspectingReplayStore(
        backingReplay,
        onBeforeCommit: () async {
          if (failReplayCommit) {
            throw const FileSystemException('simulated IO error during replay save');
          }
        },
      );

      final coordinator = InboundFileCoordinator(
        cipher: cipher,
        replayStore: inspectingReplayStore,
        receiveDirectoryProvider: () async => recvDirPath,
      );

      final payloadBytes = Uint8List.fromList(List<int>.generate(1024, (i) => (i * 7) & 0xff));
      final sha = await cipher.computeStreamSha256(Stream.value(payloadBytes));
      final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;

      Future<InboundFileChunkDecision> sendTo(
        InboundFileCoordinator targetCoord,
        String txId,
      ) async {
        final meta = FileChunkAuthMetadata(
          protocolVersion: ProtocolConstants.protocolVersion,
          roomId: senderSettings.roomId,
          senderId: senderSettings.deviceId,
          recipientId: receiverSettings.deviceId,
          transferId: txId,
          fileName: 'atomic_doc.pdf',
          mimeType: 'application/pdf',
          totalBytes: payloadBytes.length,
          totalChunks: 1,
          fileSha256: sha,
          chunkIndex: 0,
          chunkPlainBytes: payloadBytes.length,
          sentAtMs: nowMs,
        );
        final env = await cipher.encryptFileChunk(
          clearBytes: payloadBytes,
          pairKey: senderSettings.pairKey,
          metadata: meta,
        );
        final sig = await cipher.signFileChunk(
          signingSeed: senderSettings.deviceSigningSeed,
          metadata: meta,
          envelope: env,
        );
        return targetCoord.verifyAndAcceptChunk(
          settings: receiverSettings,
          channel: TransportChannel.lan,
          message: <String, dynamic>{
            'protocolVersion': ProtocolConstants.protocolVersion,
            'id': txId,
            'roomId': senderSettings.roomId,
            'senderId': senderSettings.deviceId,
            'recipientId': receiverSettings.deviceId,
            'kind': 'file',
            'fileName': 'atomic_doc.pdf',
            'mimeType': 'application/pdf',
            'totalBytes': payloadBytes.length,
            'totalChunks': 1,
            'fileSha256': sha,
            'chunkIndex': 0,
            'chunkPlainBytes': payloadBytes.length,
            'sentAtMs': nowMs,
            'senderSignature': sig,
            'envelope': env.toJson(),
          },
        );
      }

      // 1. Runtime replay save failure rolls back published file, part file, and journal:
      final failedDecision = await sendTo(coordinator, 'tx-atomic-fail-01');
      expect(failedDecision.status, equals(InboundFileChunkStatus.rejected));
      expect(await scanReceivedDirectory(recvDirPath), isEmpty);

      // 2. Pre-create existing `atomic_doc.pdf` and verify atomic non-overwriting publish to `atomic_doc (1).pdf`:
      final preExisting = File('$recvDirPath${Platform.pathSeparator}atomic_doc.pdf');
      await preExisting.writeAsBytes(const <int>[1, 2, 3, 4]);

      failReplayCommit = false;
      final okDecision = await sendTo(coordinator, 'tx-atomic-ok-02');
      expect(okDecision.status, equals(InboundFileChunkStatus.completed));
      expect(await preExisting.readAsBytes(), equals(const <int>[1, 2, 3, 4]));
      expect(okDecision.record!.fileName, equals('atomic_doc (1).pdf'));
      expect(await File(okDecision.record!.savedPath!).readAsBytes(), equals(payloadBytes));

      // 3. Simulate SIGKILL AFTER atomic publication and BEFORE replayStore persisted:
      final keyEpoch = await cipher.computeKeyEpoch(receiverSettings.pairKey);
      const crashedPublishedTxId = 'tx-crash-after-publish-03';
      final crashedPublishedKey =
          '${senderSettings.roomId}|$keyEpoch|${senderSettings.deviceId}|$crashedPublishedTxId';
      final crashedPublishedPath =
          '$recvDirPath${Platform.pathSeparator}atomic_doc (2).pdf';
      await File(crashedPublishedPath).writeAsBytes(payloadBytes, flush: true);
      final stagingDir = Directory('$recvDirPath${Platform.pathSeparator}.staging');
      await stagingDir.create(recursive: true);
      final safeNameA =
          base64UrlEncode(utf8.encode(crashedPublishedKey)).replaceAll('=', '');
      await File('${stagingDir.path}${Platform.pathSeparator}$safeNameA.commit.json')
          .writeAsString(
        jsonEncode(<String, Object>{
          'partitionKey': crashedPublishedKey,
          'targetPath': crashedPublishedPath,
          'totalBytes': payloadBytes.length,
          'fileSha256': sha,
          'expiresAtMs':
              DateTime.now().toUtc().add(const Duration(hours: 1)).millisecondsSinceEpoch,
        }),
        flush: true,
      );

      final freshReplayAfterPublishCrash = InMemoryReplayStore();
      final recoveredCoordinatorA = InboundFileCoordinator(
        cipher: cipher,
        replayStore: freshReplayAfterPublishCrash,
        receiveDirectoryProvider: () async => recvDirPath,
      );
      final retryAfterPublishCrash =
          await sendTo(recoveredCoordinatorA, crashedPublishedTxId);
      // Must recognize the already-published file via journal and return duplicate without creating (3):
      expect(retryAfterPublishCrash.status, equals(InboundFileChunkStatus.duplicate));
      expect(
        await File('$recvDirPath${Platform.pathSeparator}atomic_doc (3).pdf').exists(),
        isFalse,
      );

      // 4. Simulate SIGKILL BEFORE atomic publication completed (journal + .part exist, targetPath absent):
      const crashedUnpublishedTxId = 'tx-crash-before-publish-04';
      final crashedUnpublishedKey =
          '${senderSettings.roomId}|$keyEpoch|${senderSettings.deviceId}|$crashedUnpublishedTxId';
      final safeNameB =
          base64UrlEncode(utf8.encode(crashedUnpublishedKey)).replaceAll('=', '');
      await File('${stagingDir.path}${Platform.pathSeparator}$safeNameB.part')
          .writeAsBytes(payloadBytes, flush: true);
      await File('${stagingDir.path}${Platform.pathSeparator}$safeNameB.commit.json')
          .writeAsString(
        jsonEncode(<String, Object>{
          'partitionKey': crashedUnpublishedKey,
          'targetPath': '$recvDirPath${Platform.pathSeparator}atomic_doc (3).pdf',
          'totalBytes': payloadBytes.length,
          'fileSha256': sha,
          'expiresAtMs':
              DateTime.now().toUtc().add(const Duration(hours: 1)).millisecondsSinceEpoch,
        }),
        flush: true,
      );

      final freshReplayBeforePublishCrash = InMemoryReplayStore();
      final recoveredCoordinatorB = InboundFileCoordinator(
        cipher: cipher,
        replayStore: freshReplayBeforePublishCrash,
        receiveDirectoryProvider: () async => recvDirPath,
      );
      final retryBeforePublishCrash =
          await sendTo(recoveredCoordinatorB, crashedUnpublishedTxId);
      // Must NOT falsely return duplicate; retry completes and publishes `atomic_doc (3).pdf`!
      expect(retryBeforePublishCrash.status, equals(InboundFileChunkStatus.completed));
      expect(retryBeforePublishCrash.record!.fileName, equals('atomic_doc (3).pdf'));
      expect(await stagingDir.list().toList(), isEmpty);
    });

    test('completed files whose names end in .part remain visible, exportable, and deletable across restarts', () async {
      final cipher = AesGcmPayloadCipher();
      final tempRoot = await Directory.systemTemp.createTemp('fota_pr3_dotpart_');
      addTearDown(() => tempRoot.delete(recursive: true));
      final recvDir = '${tempRoot.path}/and_recv';

      final (winSettings, andSettings) = await _createPairedDevices(cipher: cipher);
      final receiverRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(
          andSettings.copyWith(
            httpPort: 0,
            discoveryPort: 0,
            routePreference: TransferRoutePreference.lanOnly,
          ),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(defaultReceiveDirectory: recvDir),
        autoStart: false,
      );
      final senderRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(
          winSettings.copyWith(
            httpPort: 0,
            discoveryPort: 0,
            routePreference: TransferRoutePreference.lanOnly,
          ),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: '${tempRoot.path}/win_recv',
        ),
        autoStart: false,
      );
      addTearDown(senderRouter.dispose);

      await receiverRouter.initialize(startNetwork: true);
      await senderRouter.initialize(startNetwork: true);

      final srcPartFile = File('${tempRoot.path}/archive_segment.part');
      await srcPartFile.writeAsBytes(Uint8List.fromList(List<int>.generate(2048, (i) => i & 0xff)));

      final sendRes = await senderRouter.sendFile(
        srcPartFile,
        target: PeerDevice(
          deviceId: andSettings.deviceId,
          deviceName: andSettings.deviceName,
          platform: DevicePlatform.android,
          lanAddress: '127.0.0.1',
          lanPort: receiverRouter.lanBoundPort,
          lanLastSeen: DateTime.now(),
        ),
      );
      expect(sendRes.deliveredCount, equals(1));
      expect(receiverRouter.receivedFiles.map((f) => f.fileName), contains('archive_segment.part'));
      receiverRouter.dispose();

      // Restart router with empty history -> `archive_segment.part` MUST still appear:
      final restartedBridge = NoopPlatformBridge(defaultReceiveDirectory: recvDir);
      final restartedRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(andSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: restartedBridge,
        autoStart: false,
      );
      addTearDown(restartedRouter.dispose);

      await restartedRouter.initialize(startNetwork: false);
      expect(restartedRouter.history, isEmpty);
      expect(restartedRouter.receivedFiles.length, equals(1));
      final diskEntry = restartedRouter.receivedFiles.single;
      expect(diskEntry.fileName, equals('archive_segment.part'));

      expect(await restartedRouter.exportOrRevealDiskFile(diskEntry), isTrue);
      expect(await restartedRouter.deleteReceivedDiskFile(diskEntry), isTrue);
      expect(restartedRouter.receivedFiles, isEmpty);
    });

    test('CloudRelayService checks isGenerationValid before transmitting subsequent file chunks and TransferRouter.sendFile captures generation before preparation', () async {
      final cipher = AesGcmPayloadCipher();
      final tempRoot = await Directory.systemTemp.createTemp('fota_pr3_cloudgen_');
      addTearDown(() => tempRoot.delete(recursive: true));

      final sentChunkIndices = <int>[];
      var routerGenerationValid = true;
      final relayServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => relayServer.close(force: true));

      final (senderSettings, receiverSettings) = await _createPairedDevices(
        cipher: cipher,
        relayUrl: 'ws://127.0.0.1:${relayServer.port}/ws',
      );

      relayServer.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((raw) async {
          final map = jsonDecode(raw as String) as Map<String, dynamic>;
          if (map['type'] == 'auth') {
            ws.add(jsonEncode({
              'type': 'peers',
              'protocolVersion': 2,
              'peers': [
                {
                  'deviceId': receiverSettings.deviceId,
                  'deviceName': receiverSettings.deviceName,
                  'platform': 'android',
                }
              ],
            }));
          } else if (map['type'] == 'relay') {
            final rawPayload = map['payload'] as Map<String, dynamic>;
            final payload = rawPayload['frameKind'] == 'sealed_v1'
                ? await cipher.unsealCloudPayload(
                    envelope: EncryptedEnvelope.fromJson(
                      rawPayload['envelope'] as Map<String, dynamic>,
                    ),
                    pairKey: senderSettings.pairKey,
                    roomId: senderSettings.roomId,
                    senderId: senderSettings.deviceId,
                    recipientId: receiverSettings.deviceId,
                  )
                : rawPayload;
            if (payload['frameKind'] == 'file_chunk') {
              final idx = payload['chunkIndex'] as int;
              final total = payload['totalChunks'] as int;
              final sha = payload['fileSha256'] as String;
              final txId = payload['id'] as String;
              sentChunkIndices.add(idx);

              // Flip router generation invalid BEFORE CloudRelayService itself is restarted!
              if (idx == 0) {
                routerGenerationValid = false;
              }

              final ackAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
              final sig = await cipher.signCloudFileChunkAck(
                signingSeed: receiverSettings.deviceSigningSeed,
                ack: CloudFileChunkAckMetadata(
                  protocolVersion: 2,
                  roomId: senderSettings.roomId,
                  senderId: senderSettings.deviceId,
                  receiverId: receiverSettings.deviceId,
                  transferId: txId,
                  chunkIndex: idx,
                  totalChunks: total,
                  fileSha256: sha,
                  status: idx == total - 1 ? 'received' : 'chunk_received',
                  ackAtMs: ackAtMs,
                ),
              );
              ws.add(jsonEncode({
                'type': 'relay',
                'protocolVersion': 2,
                'roomId': senderSettings.roomId,
                'fromDeviceId': receiverSettings.deviceId,
                'targetDeviceId': senderSettings.deviceId,
                'payload': {
                  'frameKind': 'file_ack',
                  'protocolVersion': 2,
                  'roomId': senderSettings.roomId,
                  'id': txId,
                  'senderId': senderSettings.deviceId,
                  'receiverId': receiverSettings.deviceId,
                  'chunkIndex': idx,
                  'totalChunks': total,
                  'fileSha256': sha,
                  'status': idx == total - 1 ? 'received' : 'chunk_received',
                  'ackAtMs': ackAtMs,
                  'signature': sig,
                },
              }));
            }
          }
        });
      });

      final cloudRelay = CloudRelayService(
        cipher: cipher,
        inboundGuard: InboundTransferGuard(
          cipher: cipher,
          replayStore: InMemoryReplayStore(),
        ),
        onPeersUpdated: (_) {},
        onIncomingTransfer: (_, _) {},
        onStatusChanged: (_, _) {},
        isGenerationValid: (_) => routerGenerationValid,
      );
      addTearDown(cloudRelay.stop);

      await cloudRelay.start(senderSettings, settingsGeneration: 7);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final multiChunkFile = File('${tempRoot.path}/cloud_cancel.bin');
      await multiChunkFile.writeAsBytes(Uint8List(600 * 1024));
      final prepared = await PreparedOutboundFile.prepare(
        file: multiChunkFile,
        cipher: cipher,
      );

      final outcome = await cloudRelay.sendFileRelayWithAck(
        settings: senderSettings,
        expectedGeneration: 7,
        transferId: AppSettings.generateTransferId(),
        preparedFile: prepared,
        targetDeviceId: receiverSettings.deviceId,
      );
      expect(outcome, equals(CloudSendOutcome.failed));
      // Chunk 1 and 2 must NEVER be sent once `isGenerationValid` flipped false!
      expect(sentChunkIndices, equals([0]));

      // Part B: Verify `TransferRouter.sendFile` captures generation BEFORE `PreparedOutboundFile.prepare`:
      final (group2Sender, group2Receiver) = await _createPairedDevices(cipher: cipher);
      var group2ReceivedAny = false;
      final group2Server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => group2Server.close(force: true));
      group2Server.listen((req) async {
        group2ReceivedAny = true;
        req.response.statusCode = HttpStatus.serviceUnavailable;
        await req.response.close();
      });

      final router = TransferRouter(
        settingsStore: InMemorySettingsStore(
          senderSettings.copyWith(
            httpPort: 0,
            discoveryPort: 0,
            routePreference: TransferRoutePreference.lanOnly,
          ),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(
          defaultReceiveDirectory: '${tempRoot.path}/r_recv',
        ),
        autoStart: false,
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      // Start `sendFile` with a target from Group 1, and concurrently switch router to Group 2
      // BEFORE `PreparedOutboundFile.prepare` finishes!
      final group1Target = PeerDevice(
        deviceId: receiverSettings.deviceId,
        deviceName: receiverSettings.deviceName,
        platform: DevicePlatform.android,
        lanAddress: '127.0.0.1',
        lanPort: group2Server.port,
        lanLastSeen: DateTime.now(),
      );
      final sendFuture = router.sendFile(multiChunkFile, target: group1Target);
      await router.updateSettings(
        group2Sender.copyWith(
          routePreference: TransferRoutePreference.lanOnly,
          trustedPeers: group2Sender.trustedPeers,
        ),
        restartNetwork: false,
      );
      final sendRes = await sendFuture;
      expect(sendRes.deliveredCount, equals(0));
      expect(sendRes.failedCount, equals(1));
      expect(group2ReceivedAny, isFalse);
      expect(group2Receiver.deviceId, isNotEmpty);
    });
  });
}

class _InspectingReplayStore implements ReplayStore {
  _InspectingReplayStore(this._inner, {required this.onBeforeCommit});

  final InMemoryReplayStore _inner;
  final Future<void> Function() onBeforeCommit;

  @override
  Future<bool> contains({
    required String partitionKey,
    required DateTime now,
  }) =>
      _inner.contains(partitionKey: partitionKey, now: now);

  @override
  Future<bool> checkAndRecord({
    required String partitionKey,
    required DateTime now,
    required Duration retention,
  }) async {
    await onBeforeCommit();
    return _inner.checkAndRecord(
      partitionKey: partitionKey,
      now: now,
      retention: retention,
    );
  }

  @override
  Future<void> remove({required String partitionKey}) =>
      _inner.remove(partitionKey: partitionKey);
}

class _SeededHistoryRouter extends TransferRouter {
  _SeededHistoryRouter({
    required PlatformBridge platformBridge,
    required this.seededHistory,
  }) : super(
          settingsStore: InMemorySettingsStore(),
          replayStore: InMemoryReplayStore(),
          platformBridge: platformBridge,
          autoStart: false,
        );

  final List<TransferRecord> seededHistory;

  @override
  List<TransferRecord> get history => List.unmodifiable(seededHistory);
}

class _GenerationFlippingReplayStore implements ReplayStore {
  _GenerationFlippingReplayStore(this._inner, {required this.onCommitted});

  final InMemoryReplayStore _inner;
  final void Function() onCommitted;

  @override
  Future<bool> contains({
    required String partitionKey,
    required DateTime now,
  }) =>
      _inner.contains(partitionKey: partitionKey, now: now);

  @override
  Future<bool> checkAndRecord({
    required String partitionKey,
    required DateTime now,
    required Duration retention,
  }) async {
    final ok = await _inner.checkAndRecord(
      partitionKey: partitionKey,
      now: now,
      retention: retention,
    );
    onCommitted();
    return ok;
  }

  @override
  Future<void> remove({required String partitionKey}) =>
      _inner.remove(partitionKey: partitionKey);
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
