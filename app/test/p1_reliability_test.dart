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
import 'package:fota_app/services/discovery/lan_discovery_service.dart';
import 'package:fota_app/services/lan_transfer/lan_transfer_service.dart';
import 'package:fota_app/services/router/inbound_guard.dart';
import 'package:fota_app/services/router/transfer_router.dart';
import 'package:material_ui/material_ui.dart';

Future<(AppSettings, AppSettings)> _makePairedPair({
  required PayloadCipher cipher,
  String relayUrl = '',
}) async {
  final roomId = AppSettings.generateRoomId();
  final pairKey = AppSettings.generatePairKey();

  final seedA = AppSettings.generateSigningSeed();
  final seedB = AppSettings.generateSigningSeed();
  final pubA = await cipher.derivePublicKey(seedA);
  final pubB = await cipher.derivePublicKey(seedB);

  final devA = AppSettings(
    deviceId: 'win-p1-device-01',
    deviceSecret: AppSettings.generateDeviceSecret(),
    deviceSigningSeed: seedA,
    deviceName: 'Windows P1',
    roomId: roomId,
    pairKey: pairKey,
    relayUrl: relayUrl,
    httpPort: 0,
    discoveryPort: 0,
    trustedPeers: {
      'and-p1-device-02': TrustedPeer(
        deviceId: 'and-p1-device-02',
        publicKey: pubB,
        displayName: 'Android P1',
      ),
    },
  );

  final devB = AppSettings(
    deviceId: 'and-p1-device-02',
    deviceSecret: AppSettings.generateDeviceSecret(),
    deviceSigningSeed: seedB,
    deviceName: 'Android P1',
    roomId: roomId,
    pairKey: pairKey,
    relayUrl: relayUrl,
    httpPort: 0,
    discoveryPort: 0,
    trustedPeers: {
      'win-p1-device-01': TrustedPeer(
        deviceId: 'win-p1-device-01',
        publicKey: pubA,
        displayName: 'Windows P1',
      ),
    },
  );

  return (devA, devB);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('P1-1: Cloud E2EE Signed ACK, Retries & Per-Device DeliveryStatus', () {
    test('transitions pending -> submitted -> delivered, retries dropped ACK idempotently, and rejects forged/cross-domain ACKs', () async {
      final cipher = AesGcmPayloadCipher();
      var dropFirstAck = false;
      var injectLanDomainAckInstead = false;

      final relaySrv = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => relaySrv.close(force: true));

      final clients = <String, WebSocket>{};
      final profiles = <String, Map<String, dynamic>>{};

      void broadcastPeers() {
        final peerList = profiles.values.toList(growable: false);
        for (final ws in clients.values) {
          ws.add(jsonEncode({
            'type': 'peers',
            'protocolVersion': 2,
            'peers': peerList,
          }));
        }
      }

      final (winSettings, andSettings) = await _makePairedPair(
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
              broadcastPeers();
            } else if (map['type'] == 'relay' && authedId != null) {
              final targetId = map['targetDeviceId'] as String;
              final payload = map['payload'] as Map<String, dynamic>;
              if (payload['frameKind'] == 'ack') {
                if (dropFirstAck) {
                  dropFirstAck = false;
                  return; // Simulate transient ACK drop on 1st attempt!
                }
                if (injectLanDomainAckInstead) {
                  // Sign valid LAN ACK transcript ('FOTA-LAN-ACK-v2') with real receiver seed
                  // and try to pass it off as a Cloud ACK ('FOTA-CLOUD-ACK-v2')!
                  final lanSig = await cipher.signLanAck(
                    signingSeed: winSettings.deviceSigningSeed,
                    ack: LanAckMetadata(
                      protocolVersion: 2,
                      roomId: winSettings.roomId,
                      senderId: andSettings.deviceId,
                      receiverId: winSettings.deviceId,
                      transferId: payload['id'] as String,
                      status: 'received',
                      ackAtMs: payload['ackAtMs'] as int,
                    ),
                  );
                  clients[targetId]?.add(jsonEncode({
                    'type': 'relay',
                    'protocolVersion': 2,
                    'roomId': map['roomId'],
                    'fromDeviceId': authedId,
                    'targetDeviceId': targetId,
                    'payload': {
                      ...payload,
                      'signature': lanSig,
                    },
                  }));
                  return;
                }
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
              broadcastPeers();
            }
          },
        );
      });

      final winRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(
          winSettings.copyWith(routePreference: TransferRoutePreference.cloudOnly),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(),
        cloudAckTimeout: const Duration(milliseconds: 180),
        cloudMaxSendAttempts: 2,
        autoStart: false,
      );
      final andRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(
          andSettings.copyWith(routePreference: TransferRoutePreference.cloudOnly),
        ),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(),
        cloudAckTimeout: const Duration(milliseconds: 180),
        cloudMaxSendAttempts: 2,
        autoStart: false,
      );
      addTearDown(winRouter.dispose);
      addTearDown(andRouter.dispose);

      final observedStatuses = <DeliveryStatus>[];
      andRouter.addListener(() {
        if (andRouter.history.isNotEmpty) {
          final st = andRouter.history.first.deliveryStatus;
          if (observedStatuses.isEmpty || observedStatuses.last != st) {
            observedStatuses.add(st);
          }
        }
      });

      await winRouter.initialize(startNetwork: true);
      await andRouter.initialize(startNetwork: true);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(andRouter.peers.length, equals(1));

      // 1. Normal Cloud send observes pending -> submitted -> delivered
      final res1 = await andRouter.sendText('Hello Cloud ACK #1');
      expect(res1.deliveredCount, equals(1));
      expect(res1.failedCount, equals(0));
      expect(res1.shouldClearComposer, isTrue);
      expect(
        observedStatuses,
        equals([
          DeliveryStatus.pending,
          DeliveryStatus.submitted,
          DeliveryStatus.delivered,
        ]),
      );
      expect(winRouter.history.length, equals(1));
      expect(winRouter.history.first.content, equals('Hello Cloud ACK #1'));

      // 2. Drop 1st ACK -> Sender retries with identical transferId -> Receiver replies
      //    with signed 'duplicate' ACK -> exact-once history on receiver, delivered on sender!
      dropFirstAck = true;
      final res2 = await andRouter.sendText('Retry Cloud ACK #2');
      expect(res2.deliveredCount, equals(1));
      expect(andRouter.history.first.deliveryStatus, equals(DeliveryStatus.delivered));
      expect(winRouter.history.length, equals(2)); // Still exact-once!
      expect(winRouter.history.first.content, equals('Retry Cloud ACK #2'));

      // 3. Cross-domain LAN signature replayed on Cloud ACK -> rejected & marked failed!
      injectLanDomainAckInstead = true;
      final res3 = await andRouter.sendText('Cross-domain ACK attack');
      expect(res3.deliveredCount, equals(0));
      expect(res3.failedCount, equals(1));
      expect(res3.shouldClearComposer, isFalse);
      expect(andRouter.history.first.deliveryStatus, equals(DeliveryStatus.failed));
    });

    test('partial multi-peer delivery preserves composer text (shouldClearComposer == false) while tracking per-device status', () async {
      final cipher = AesGcmPayloadCipher();
      final roomId = AppSettings.generateRoomId();
      final pairKey = AppSettings.generatePairKey();

      final seedSender = AppSettings.generateSigningSeed();
      final seedGood = AppSettings.generateSigningSeed();
      final seedSilent = AppSettings.generateSigningSeed();
      final pubSender = await cipher.derivePublicKey(seedSender);
      final pubGood = await cipher.derivePublicKey(seedGood);
      final pubSilent = await cipher.derivePublicKey(seedSilent);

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
            if (targetId == 'peer-silent-03') {
              return; // Blackhole traffic to peer-silent-03
            }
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

      final relayUrl = 'ws://127.0.0.1:${relaySrv.port}/ws';
      final senderSettings = AppSettings(
        deviceId: 'sender-01',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: seedSender,
        deviceName: 'Sender',
        roomId: roomId,
        pairKey: pairKey,
        relayUrl: relayUrl,
        routePreference: TransferRoutePreference.cloudOnly,
        trustedPeers: {
          'peer-good-02': TrustedPeer(
            deviceId: 'peer-good-02',
            publicKey: pubGood,
            displayName: 'GoodPeer',
          ),
          'peer-silent-03': TrustedPeer(
            deviceId: 'peer-silent-03',
            publicKey: pubSilent,
            displayName: 'SilentPeer',
          ),
        },
      );

      final goodSettings = AppSettings(
        deviceId: 'peer-good-02',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: seedGood,
        deviceName: 'GoodPeer',
        roomId: roomId,
        pairKey: pairKey,
        relayUrl: relayUrl,
        routePreference: TransferRoutePreference.cloudOnly,
        trustedPeers: {
          'sender-01': TrustedPeer(
            deviceId: 'sender-01',
            publicKey: pubSender,
            displayName: 'Sender',
          ),
        },
      );

      // Connect a raw WebSocket representing peer-silent-03 so it appears online in room
      final silentWs = await WebSocket.connect(relayUrl);
      addTearDown(silentWs.close);
      silentWs.add(jsonEncode({
        'type': 'auth',
        'protocolVersion': 2,
        'roomId': roomId,
        'deviceId': 'peer-silent-03',
        'deviceName': 'SilentPeer',
        'platform': 'windows',
      }));

      final goodRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(goodSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(),
        autoStart: false,
      );
      final senderRouter = TransferRouter(
        settingsStore: InMemorySettingsStore(senderSettings),
        replayStore: InMemoryReplayStore(),
        platformBridge: NoopPlatformBridge(),
        cloudAckTimeout: const Duration(milliseconds: 120),
        cloudMaxSendAttempts: 1,
        autoStart: false,
      );
      addTearDown(goodRouter.dispose);
      addTearDown(senderRouter.dispose);

      await goodRouter.initialize(startNetwork: true);
      await senderRouter.initialize(startNetwork: true);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(senderRouter.peers.length, equals(2));

      final res = await senderRouter.sendText('Important broadcast');
      expect(res.deliveredCount, equals(1));
      expect(res.failedCount, equals(1));
      expect(res.shouldClearComposer, isFalse);

      final goodRec =
          senderRouter.history.singleWhere((r) => r.peerName == 'GoodPeer');
      final silentRec =
          senderRouter.history.singleWhere((r) => r.peerName == 'SilentPeer');
      expect(goodRec.deliveryStatus, equals(DeliveryStatus.delivered));
      expect(silentRec.deliveryStatus, equals(DeliveryStatus.failed));
    });
  });

  group('P1-2: Idempotent LAN -> Cloud Fallback with Shared transferId', () {
    test('when LAN receiver accepts payload then drops TCP before LAN ACK, Cloud fallback delivers duplicate ACK without double history', () async {
      final cipher = AesGcmPayloadCipher();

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

      final (winSettings, andSettings) = await _makePairedPair(
        cipher: cipher,
        relayUrl: 'ws://127.0.0.1:${relaySrv.port}/ws',
      );

      // Shared ReplayStore + InboundTransferGuard on Windows receiver across simulated
      // half-open LAN server + CloudRelayService:
      final sharedReplay = InMemoryReplayStore();
      final winGuard = InboundTransferGuard(
        cipher: cipher,
        replayStore: sharedReplay,
      );
      final winReceived = <TransferRecord>[];

      // Simulated LAN endpoint that verifies & accepts into sharedReplay/winReceived,
      // then abruptly destroys the socket BEFORE writing the HTTP response ACK!
      final flakyLanServer = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => flakyLanServer.close(force: true));
      flakyLanServer.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        final decision = await winGuard.verifyAndAccept(
          message: decoded,
          settings: winSettings,
          channel: TransportChannel.lan,
        );
        if (decision.status == InboundStatus.accepted &&
            decision.record != null) {
          winReceived.add(decision.record!);
        }
        // Drop TCP connection before sending HTTP 200 ACK!
        final socket = await req.response.detachSocket(writeHeaders: false);
        socket.destroy();
      });

      final winCloud = CloudRelayService(
        cipher: cipher,
        inboundGuard: winGuard,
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
        platformBridge: NoopPlatformBridge(),
        lanRequestTimeout: const Duration(milliseconds: 500),
        cloudAckTimeout: const Duration(seconds: 2),
        autoStart: false,
      );
      addTearDown(andRouter.dispose);
      await andRouter.initialize(startNetwork: true);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final hybridPeer = PeerDevice(
        deviceId: winSettings.deviceId,
        deviceName: winSettings.deviceName,
        platform: DevicePlatform.windows,
        lanAddress: '127.0.0.1',
        lanPort: flakyLanServer.port,
        cloudOnline: true,
      );

      final result = await andRouter.sendText(
        'Exact-once across LAN drop -> Cloud fallback!',
        target: hybridPeer,
      );

      expect(result.deliveredCount, equals(1));
      expect(result.failedCount, equals(0));
      // Receiver recorded the message ONCE (on LAN), and Cloud returned signed 'duplicate' ACK!
      expect(winReceived.length, equals(1));
      expect(
        winReceived.single.content,
        equals('Exact-once across LAN drop -> Cloud fallback!'),
      );
      // Sender has ONE history record transitioned to delivered via Cloud fallback!
      expect(andRouter.history.length, equals(1));
      expect(andRouter.history.single.deliveryStatus, equals(DeliveryStatus.delivered));
      expect(andRouter.history.single.channel, equals(TransportChannel.cloud));
    });
  });

  group('P1-3: Exponential Backoff & App Lifecycle Resume', () {
    test('computeReconnectDelay enforces [1s, 60s] bounds with exponential growth, and resume triggers immediate reconnect', () async {
      final deterministicRng = Random(42);
      for (var attempt = 0; attempt <= 12; attempt++) {
        final d = CloudRelayService.computeReconnectDelay(
          attempt,
          random: deterministicRng,
        );
        expect(d.inMilliseconds, greaterThanOrEqualTo(1000));
        expect(d.inMilliseconds, lessThanOrEqualTo(60000));
      }

      // Midpoint (jitter = 0.5 -> factor = 1.0) checks exact exponential progression:
      final zeroJitterRng = _FixedDoubleRandom(0.5);
      expect(
        CloudRelayService.computeReconnectDelay(0, random: zeroJitterRng),
        equals(const Duration(seconds: 1)),
      );
      expect(
        CloudRelayService.computeReconnectDelay(3, random: zeroJitterRng),
        equals(const Duration(seconds: 8)),
      );
      expect(
        CloudRelayService.computeReconnectDelay(10, random: zeroJitterRng),
        equals(const Duration(seconds: 60)),
      );

      // Verify auth-rejected WebSocket close does NOT reset reconnectAttempts prematurely,
      // and handleAppResumed() bypasses long backoff once server accepts connections!
      final cipher = AesGcmPayloadCipher();
      var rejectImmediately = true;
      final connectedAfterResume = Completer<void>();

      final srv = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => srv.close(force: true));
      srv.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        if (rejectImmediately) {
          await ws.close(WebSocketStatus.policyViolation, 'auth rejected');
          return;
        }
        ws.listen((raw) {
          final map = jsonDecode(raw as String) as Map<String, dynamic>;
          if (map['type'] == 'auth') {
            ws.add(jsonEncode({
              'type': 'peers',
              'protocolVersion': 2,
              'peers': const <Map<String, dynamic>>[],
            }));
            if (!connectedAfterResume.isCompleted) {
              connectedAfterResume.complete();
            }
          }
        });
      });

      final (winSettings, _) = await _makePairedPair(
        cipher: cipher,
        relayUrl: 'ws://127.0.0.1:${srv.port}/ws',
      );

      final cloud = CloudRelayService(
        cipher: cipher,
        inboundGuard: InboundTransferGuard(
          cipher: cipher,
          replayStore: InMemoryReplayStore(),
        ),
        onPeersUpdated: (_) {},
        onIncomingTransfer: (_, _) {},
        onStatusChanged: (_, _) {},
      );
      addTearDown(cloud.stop);

      await cloud.start(winSettings);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(cloud.isConnected, isFalse);
      expect(cloud.reconnectAttempts, greaterThanOrEqualTo(1));

      // Now allow server auth and trigger foreground resume -> immediate reconnect & reset!
      rejectImmediately = false;
      await cloud.reconnectIfNeeded();
      await connectedAfterResume.future.timeout(const Duration(seconds: 2));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(cloud.isConnected, isTrue);
      expect(cloud.reconnectAttempts, equals(0));
    });
  });

  group('P1-4: Multi-NIC Discovery, MulticastLock & Android Share Sheet Bridge', () {
    test('computeDirectedBroadcastTargets covers multi-NIC subnets while filtering loopback/APIPA, and MulticastLock stays balanced', () async {
      final targets = LanDiscoveryService.computeDirectedBroadcastTargets([
        '192.168.31.42',
        '10.0.8.15',
        '172.24.16.1', // WSL2 / Hyper-V virtual switch
        '127.0.0.1', // loopback -> ignored
        '169.254.12.34', // APIPA link-local -> ignored
        '224.0.0.251', // multicast -> ignored
        'invalid-ip',
      ]);
      expect(
        targets,
        equals({'192.168.31.255', '10.0.8.255', '172.24.16.255'}),
      );

      final bridge = NoopPlatformBridge();
      final router = TransferRouter(
        settingsStore: InMemorySettingsStore(),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
        autoStart: false,
      );
      addTearDown(router.dispose);

      await router.initialize(startNetwork: true);
      expect(bridge.multicastAcquireCount, equals(1));
      expect(bridge.multicastReleaseCount, equals(0));

      // Switching to cloudOnly stops LAN discovery and releases MulticastLock:
      await router.updateSettings(
        router.settings.copyWith(routePreference: TransferRoutePreference.cloudOnly),
        restartNetwork: true,
      );
      expect(bridge.multicastAcquireCount, equals(1));
      expect(bridge.multicastReleaseCount, equals(1));

      // Switching back to hybrid re-acquires MulticastLock cleanly:
      await router.updateSettings(
        router.settings.copyWith(routePreference: TransferRoutePreference.auto),
        restartNetwork: true,
      );
      expect(bridge.multicastAcquireCount, equals(2));
      expect(bridge.multicastReleaseCount, equals(1));

      await router.lanCleanupForDisposeCheck();
    });

    test('MethodChannelPlatformBridge consumes shared text atomically and truncates surrogate pairs safely', () async {
      final methodLog = <String>[];
      // Construct a string with an emoji '😀' (\uD83D\uDE00) straddling index 65535..65536!
      final prefix = 'A' * (ProtocolConstants.maxSharedTextChars - 1);
      String? nativePending = '$prefix😀tail';

      const channel = MethodChannel(MethodChannelPlatformBridge.channelName);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        methodLog.add(call.method);
        if (call.method == 'consumeSharedText') {
          final out = nativePending;
          nativePending = null;
          return out;
        }
        return true;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final bridge = MethodChannelPlatformBridge(
        channel: channel,
        isAndroidOverride: true,
      );
      addTearDown(bridge.dispose);

      final streamed = <String>[];
      final sub = bridge.sharedTextStream.listen(streamed.add);
      addTearDown(sub.cancel);

      await bridge.acquireMulticastLock();
      final polled1 = await bridge.pollSharedText();
      final polled2 = await bridge.pollSharedText();
      await bridge.releaseMulticastLock();

      expect(methodLog, containsAll(['acquireMulticastLock', 'consumeSharedText', 'releaseMulticastLock']));
      expect(polled1, isNotNull);
      // Must stop at 65535 rather than splitting '\uD83D\uDE00' at 65536!
      expect(polled1!.length, equals(ProtocolConstants.maxSharedTextChars - 1));
      expect(() => utf8.encode(polled1), returnsNormally);
      expect(polled2, isNull); // Consumed atomically once!
      expect(streamed.length, equals(1));
    });

    testWidgets('FotaApp switches from Settings tab to Home tab and pre-fills shared text without auto-sending', (tester) async {
      final bridge = NoopPlatformBridge();
      final router = TransferRouter(
        settingsStore: InMemorySettingsStore(),
        replayStore: InMemoryReplayStore(),
        platformBridge: bridge,
        autoStart: false,
      );
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      await tester.pumpWidget(FotaApp(router: router));

      // Navigate away to Settings tab first:
      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();
      expect(find.text('复制配对邀请码'), findsOneWidget);

      // Push incoming Android Share Sheet text:
      bridge.pushSharedTextForTest('https://example.com/shared-from-android');
      await tester.pumpAndSettle();

      // FotaApp automatically switches back to Home tab, populates TextField, and does NOT auto-send!
      expect(find.text('隔空快传'), findsOneWidget);
      final textField = tester.widget<TextField>(find.byType(TextField).first);
      expect(
        textField.controller?.text,
        equals('https://example.com/shared-from-android'),
      );
      expect(router.history, isEmpty);
      expect(router.pendingSharedDraft, isNull);
    });
  });

  group('PR #2 Codex Review Regressions', () {
    test('LanDiscoveryService.stop() during initial _broadcastAnnounce await does not install orphaned periodic timers', () async {
      final enteredInterfaceLister = Completer<void>();
      final releaseInterfaceLister = Completer<List<NetworkInterface>>();
      final bridge = NoopPlatformBridge();

      final discovery = LanDiscoveryService(
        onPeerDiscovered: (_) {},
        onPeerExpired: (_) {},
        platformBridge: bridge,
        interfaceLister: () {
          if (!enteredInterfaceLister.isCompleted) {
            enteredInterfaceLister.complete();
          }
          return releaseInterfaceLister.future;
        },
      );

      final settings = AppSettings(
        deviceId: 'disc-race-dev-01',
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: 'DiscoveryRace',
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: '',
        discoveryPort: 0,
        httpPort: 53318,
      );

      final startFuture = discovery.start(settings, boundHttpPort: 53318);
      await enteredInterfaceLister.future.timeout(const Duration(seconds: 2));

      // Stop service while start() is suspended inside await _broadcastAnnounce(gen)!
      await discovery.stop();
      releaseInterfaceLister.complete(const <NetworkInterface>[]);
      await startFuture;

      expect(discovery.isRunning, isFalse);
      expect(discovery.hasActiveTimers, isFalse);
      expect(bridge.multicastAcquireCount, equals(1));
      expect(bridge.multicastReleaseCount, equals(1));
    });

    testWidgets('HomePage preserves newly shared draft when an earlier in-flight send completes', (tester) async {
      final bridge = NoopPlatformBridge();
      final router = _ControllableSendRouter(platformBridge: bridge);
      addTearDown(router.dispose);
      await router.initialize(startNetwork: false);

      await tester.pumpWidget(FotaApp(router: router));
      await tester.pumpAndSettle();

      // Enter initial text and tap '发送文字':
      await tester.enterText(find.byType(TextField).first, 'First outbound message');
      await tester.tap(find.text('发送文字'));
      await tester.pump();
      expect(router.pendingSendCompleter, isNotNull);

      // While earlier send is awaiting ACK, Android delivers a new Share Sheet intent
      // (even if the user shares a brand-new URL):
      bridge.pushSharedTextForTest('https://example.com/new-intent-during-send');
      await tester.pumpAndSettle();

      final tfDuring = tester.widget<TextField>(find.byType(TextField).first);
      expect(
        tfDuring.controller?.text,
        equals('https://example.com/new-intent-during-send'),
      );

      // Now the earlier send completes with deliveredCount: 1 (shouldClearComposer == true):
      router.pendingSendCompleter!.complete(
        const SendResult(message: '已送达', deliveredCount: 1),
      );
      await tester.pumpAndSettle();

      // Newly shared draft MUST be preserved rather than cleared!
      final tfAfter = tester.widget<TextField>(find.byType(TextField).first);
      expect(
        tfAfter.controller?.text,
        equals('https://example.com/new-intent-during-send'),
      );
    });
  });

  group('Background Power Saving & LAN Proxy Bypass', () {
    test('Mobile handleAppPaused suspends LAN discovery & releases MulticastLock after idle grace, and handleAppResumed restores them', () async {
      final cipher = AesGcmPayloadCipher();
      final (devA, _) = await _makePairedPair(cipher: cipher);
      final bridge = NoopPlatformBridge();

      final router = TransferRouter(
        initialSettings: devA,
        settingsStore: InMemorySettingsStore(),
        replayStore: InMemoryReplayStore(),
        cipher: cipher,
        platformBridge: bridge,
        interfaceLister: () async => const <NetworkInterface>[],
        suspendLanDiscoveryInBackground: true,
        backgroundIdleGrace: const Duration(milliseconds: 60),
        autoStart: false,
      );
      addTearDown(router.dispose);

      await router.startServices();
      expect(router.lanDiscoveryRunning, isTrue);
      expect(bridge.multicastAcquireCount, equals(1));
      expect(bridge.multicastReleaseCount, equals(0));

      // Background the app: after idle grace, discovery stops & MulticastLock releases
      router.handleAppPaused();
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(router.lanDiscoveryRunning, isFalse);
      expect(bridge.multicastReleaseCount, equals(1));

      // Return to foreground: discovery restarts & MulticastLock is re-acquired
      await router.handleAppResumed();
      expect(router.lanDiscoveryRunning, isTrue);
      expect(bridge.multicastAcquireCount, equals(2));
    });

    test('Mobile handleAppPaused defers LAN discovery suspension while outbound send is in flight, and desktop mode stays active', () async {
      final cipher = AesGcmPayloadCipher();
      final (devA, devB) = await _makePairedPair(cipher: cipher);
      final bridge = NoopPlatformBridge();

      // Spin up a slow LAN HTTP endpoint that holds the request open for 150ms
      final slowServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => slowServer.close(force: true));
      slowServer.listen((req) async {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        req.response.statusCode = HttpStatus.internalServerError;
        await req.response.close();
      });

      final mobileRouter = TransferRouter(
        initialSettings: devA.copyWith(
          routePreference: TransferRoutePreference.lanOnly,
        ),
        settingsStore: InMemorySettingsStore(),
        replayStore: InMemoryReplayStore(),
        cipher: cipher,
        platformBridge: bridge,
        interfaceLister: () async => const <NetworkInterface>[],
        suspendLanDiscoveryInBackground: true,
        backgroundIdleGrace: const Duration(milliseconds: 50),
        autoStart: false,
      );
      addTearDown(mobileRouter.dispose);
      await mobileRouter.startServices();

      final targetPeer = PeerDevice(
        deviceId: devB.deviceId,
        deviceName: devB.deviceName,
        platform: DevicePlatform.android,
        lanAddress: InternetAddress.loopbackIPv4.address,
        lanPort: slowServer.port,
        lanLastSeen: DateTime.now(),
      );

      final sendFuture = mobileRouter.sendText('in-flight-msg', target: targetPeer);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // Pause while outbound transfer is in flight:
      mobileRouter.handleAppPaused();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      // Still active because outbound send hasn't completed yet!
      expect(mobileRouter.lanDiscoveryRunning, isTrue);
      expect(bridge.multicastReleaseCount, equals(0));

      await sendFuture;
      // Once send completes, background idle timer suspends discovery cleanly:
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(mobileRouter.lanDiscoveryRunning, isFalse);
      expect(bridge.multicastReleaseCount, equals(1));

      // Verify desktop mode (suspendLanDiscoveryInBackground: false) never suspends on pause:
      final desktopBridge = NoopPlatformBridge();
      final desktopRouter = TransferRouter(
        initialSettings: devA,
        settingsStore: InMemorySettingsStore(),
        replayStore: InMemoryReplayStore(),
        cipher: cipher,
        platformBridge: desktopBridge,
        interfaceLister: () async => const <NetworkInterface>[],
        suspendLanDiscoveryInBackground: false,
        backgroundIdleGrace: const Duration(milliseconds: 40),
        autoStart: false,
      );
      addTearDown(desktopRouter.dispose);
      await desktopRouter.startServices();
      desktopRouter.handleAppPaused();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(desktopRouter.lanDiscoveryRunning, isTrue);
      expect(desktopBridge.multicastReleaseCount, equals(0));
    });

    test('LanTransferService.sendTextDirect enforces DIRECT proxy bypass even when environment HTTP proxy is set', () async {
      final cipher = AesGcmPayloadCipher();
      final (senderSettings, receiverSettings) =
          await _makePairedPair(cipher: cipher);

      TransferRecord? received;
      final receiverLan = LanTransferService(
        cipher: cipher,
        inboundGuard: InboundTransferGuard(
          cipher: cipher,
          replayStore: InMemoryReplayStore(),
        ),
        onIncomingTransfer: (record, _) {
          received = record;
        },
      );
      await receiverLan.start(receiverSettings);
      addTearDown(receiverLan.stop);

      final senderLan = LanTransferService(
        cipher: cipher,
        inboundGuard: InboundTransferGuard(
          cipher: cipher,
          replayStore: InMemoryReplayStore(),
        ),
        onIncomingTransfer: (_, _) {},
      );

      final peer = PeerDevice(
        deviceId: receiverSettings.deviceId,
        deviceName: receiverSettings.deviceName,
        platform: DevicePlatform.android,
        lanAddress: InternetAddress.loopbackIPv4.address,
        lanPort: receiverLan.boundPort,
        lanLastSeen: DateTime.now(),
      );

      // Poison global HTTP proxy resolution with an unreachable proxy port (127.0.0.1:1):
      final ok = await HttpOverrides.runZoned(
        () => senderLan.sendTextDirect(
          settings: senderSettings,
          peer: peer,
          transferId: AppSettings.generateTransferId(),
          text: 'direct-lan-bypass-proxy-ok',
        ),
        findProxyFromEnvironment: (_, _) => 'PROXY 127.0.0.1:1',
      );

      expect(ok, isTrue);
      expect(received?.content, equals('direct-lan-bypass-proxy-ok'));
    });
  });
}

class _ControllableSendRouter extends TransferRouter {
  _ControllableSendRouter({required PlatformBridge platformBridge})
      : super(
          settingsStore: InMemorySettingsStore(),
          replayStore: InMemoryReplayStore(),
          platformBridge: platformBridge,
          autoStart: false,
        );

  Completer<SendResult>? pendingSendCompleter;

  @override
  Future<SendResult> sendText(String text, {PeerDevice? target}) {
    final c = Completer<SendResult>();
    pendingSendCompleter = c;
    return c.future;
  }
}

extension on TransferRouter {
  Future<void> lanCleanupForDisposeCheck() async {
    await updateSettings(
      settings.copyWith(routePreference: TransferRoutePreference.cloudOnly),
      restartNetwork: true,
    );
  }
}

class _FixedDoubleRandom implements Random {
  _FixedDoubleRandom(this._value);
  final double _value;

  @override
  bool nextBool() => false;

  @override
  double nextDouble() => _value;

  @override
  int nextInt(int max) => 0;
}
