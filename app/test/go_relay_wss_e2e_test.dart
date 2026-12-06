import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fota_app/core/config/app_config.dart';
import 'package:fota_app/core/crypto/payload_cipher.dart';
import 'package:fota_app/core/models/models.dart';
import 'package:fota_app/core/storage/replay_store.dart';
import 'package:fota_app/services/cloud_relay/cloud_relay_service.dart';
import 'package:fota_app/services/file_transfer/file_transfer_manager.dart';
import 'package:fota_app/services/router/inbound_guard.dart';

Future<bool> _hasBinary(String bin) async {
  try {
    final res = await Process.run(bin, ['version']);
    return res.exitCode == 0;
  } catch (_) {
    return false;
  }
}

void main() {
  test('Live WSS TLS E2E between Flutter CloudRelayService and Go relay-server', () async {
    final hasGo = await _hasBinary('go');
    final hasOpenSsl = await _hasBinary('openssl');
    if (!hasGo || !hasOpenSsl) {
      return; // Gracefully skip on machines without Go/OpenSSL installed
    }

    final tmpDir = await Directory.systemTemp.createTemp('fota_wss_e2e_');
    addTearDown(() => tmpDir.delete(recursive: true));

    final certPath = '${tmpDir.path}/cert.pem';
    final keyPath = '${tmpDir.path}/key.pem';
    final statePath = '${tmpDir.path}/relay-state.json';
    final binPath =
        '${tmpDir.path}/fota-relay${Platform.isWindows ? ".exe" : ""}';

    // 1. Generate ephemeral self-signed X.509 certificate with SAN IP:127.0.0.1
    final sslRes = await Process.run('openssl', [
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-keyout',
      keyPath,
      '-out',
      certPath,
      '-days',
      '1',
      '-subj',
      '/CN=127.0.0.1',
      '-addext',
      'subjectAltName=IP:127.0.0.1,DNS:localhost',
    ]);
    expect(sslRes.exitCode, equals(0), reason: '${sslRes.stderr}');

    // 2. Build the real Go relay-server binary
    final relayDir = Directory('../relay-server').absolute.path;
    final buildRes = await Process.run(
      'go',
      ['build', '-o', binPath, '.'],
      workingDirectory: relayDir,
    );
    expect(buildRes.exitCode, equals(0), reason: '${buildRes.stderr}');

    // Allocate an unused loopback port
    final probe = await ServerSocket.bind('127.0.0.1', 0);
    final port = probe.port;
    await probe.close();

    // 3. Start Go relay-server over real TLS (wss://)
    final proc = await Process.start(
      binPath,
      const [],
      environment: {
        'LISTEN_ADDR': '127.0.0.1:$port',
        'TLS_CERT_FILE': certPath,
        'TLS_KEY_FILE': keyPath,
        'STATE_FILE': statePath,
      },
    );
    addTearDown(() => proc.kill());

    final securityContext = SecurityContext(withTrustedRoots: false)
      ..setTrustedCertificates(certPath);

    // Wait until /healthz over HTTPS responds 200 OK
    var ready = false;
    for (var i = 0; i < 30; i++) {
      final hc = HttpClient(context: securityContext);
      try {
        final req = await hc.getUrl(Uri.parse('https://127.0.0.1:$port/healthz'));
        final resp = await req.close();
        await resp.drain<void>();
        if (resp.statusCode == 200) {
          ready = true;
          break;
        }
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      } finally {
        hc.close(force: true);
      }
    }
    expect(ready, isTrue, reason: 'Go TLS relay-server did not start in time');

    // 4. Pair two Flutter CloudRelayService instances over wss://127.0.0.1:<port>/ws
    final cipher = AesGcmPayloadCipher();
    final roomId = AppSettings.generateRoomId();
    final pairKey = AppSettings.generatePairKey();
    final winSeed = AppSettings.generateSigningSeed();
    final andSeed = AppSettings.generateSigningSeed();
    final winPub = await cipher.derivePublicKey(winSeed);
    final andPub = await cipher.derivePublicKey(andSeed);
    final wssUrl = 'wss://127.0.0.1:$port/ws';

    final winSettings = AppSettings(
      deviceId: 'win-wss-0001',
      deviceSecret: AppSettings.generateDeviceSecret(),
      deviceSigningSeed: winSeed,
      deviceName: 'WinWSS',
      roomId: roomId,
      pairKey: pairKey,
      relayUrl: wssUrl,
      trustedPeers: {
        'and-wss-0002': TrustedPeer(
          deviceId: 'and-wss-0002',
          publicKey: andPub,
          displayName: 'AndroidWSS',
        ),
      },
    );

    final andSettings = AppSettings(
      deviceId: 'and-wss-0002',
      deviceSecret: AppSettings.generateDeviceSecret(),
      deviceSigningSeed: andSeed,
      deviceName: 'AndroidWSS',
      roomId: roomId,
      pairKey: pairKey,
      relayUrl: wssUrl,
      trustedPeers: {
        'win-wss-0001': TrustedPeer(
          deviceId: 'win-wss-0001',
          publicKey: winPub,
          displayName: 'WinWSS',
        ),
      },
    );

    final receivedRecords = <TransferRecord>[];
    final firstReceived = Completer<TransferRecord>();
    final fileReceived = Completer<TransferRecord>();
    final bothOnline = Completer<void>();
    final winReplay = InMemoryReplayStore();
    final winRecvDir = Directory('${tmpDir.path}/win_received')..createSync();

    final winRelay = CloudRelayService(
      cipher: cipher,
      inboundGuard: InboundTransferGuard(
        cipher: cipher,
        replayStore: winReplay,
      ),
      inboundFileCoordinator: InboundFileCoordinator(
        cipher: cipher,
        replayStore: winReplay,
        receiveDirectoryProvider: () async => winRecvDir.path,
      ),
      httpClientFactory: () => HttpClient(context: securityContext),
      onPeersUpdated: (peers) {
        if (peers.any((p) => p.deviceId == 'and-wss-0002') &&
            !bothOnline.isCompleted) {
          bothOnline.complete();
        }
      },
      onIncomingTransfer: (r, _) {
        receivedRecords.add(r);
        if (r.kind == TransferKind.text && !firstReceived.isCompleted) {
          firstReceived.complete(r);
        } else if (r.kind == TransferKind.file && !fileReceived.isCompleted) {
          fileReceived.complete(r);
        }
      },
      onStatusChanged: (_, _) {},
    );

    final andRelay = CloudRelayService(
      cipher: cipher,
      inboundGuard: InboundTransferGuard(
        cipher: cipher,
        replayStore: InMemoryReplayStore(),
      ),
      httpClientFactory: () => HttpClient(context: securityContext),
      onPeersUpdated: (_) {},
      onIncomingTransfer: (_, _) {},
      onStatusChanged: (_, _) {},
    );

    addTearDown(winRelay.stop);
    addTearDown(andRelay.stop);

    await winRelay.start(winSettings);
    await andRelay.start(andSettings);
    await bothOnline.future.timeout(const Duration(seconds: 4));

    // 5. Send authenticated E2EE text + verify Ed25519 Cloud ACK over live WSS Go relay
    final outcome = await andRelay.sendTextRelayWithAck(
      settings: andSettings,
      transferId: 'tx-live-wss-001',
      text: 'Live WSS Go Relay E2EE!',
      targetDeviceId: 'win-wss-0001',
    );
    expect(outcome, equals(CloudSendOutcome.delivered));

    final record = await firstReceived.future.timeout(const Duration(seconds: 4));
    expect(record.content, equals('Live WSS Go Relay E2EE!'));
    expect(record.peerName, equals('AndroidWSS'));

    // 6. Send multi-chunk (540 KiB = 3 chunks) E2EE binary file over live WSS Go relay
    final rng = Random(99);
    final rawFileBytes =
        Uint8List.fromList(List<int>.generate(540 * 1024, (_) => rng.nextInt(256)));
    final srcFile = File('${tmpDir.path}/live_wss_sample.png');
    await srcFile.writeAsBytes(rawFileBytes, flush: true);

    final prepared = await PreparedOutboundFile.prepare(
      file: srcFile,
      cipher: cipher,
    );
    final fileOutcome = await andRelay.sendFileRelayWithAck(
      settings: andSettings,
      transferId: 'tx-live-wss-file-002',
      preparedFile: prepared,
      targetDeviceId: 'win-wss-0001',
    );
    expect(fileOutcome, equals(CloudSendOutcome.delivered));

    final fileRec = await fileReceived.future.timeout(const Duration(seconds: 6));
    expect(fileRec.fileName, equals('live_wss_sample.png'));
    expect(await File(fileRec.savedPath!).readAsBytes(), equals(rawFileBytes));

    // 7. Verify persistent state file was written by Go relay-server
    final stateJson = await File(statePath).readAsString();
    final stateMap = jsonDecode(stateJson) as Map<String, dynamic>;
    expect((stateMap['rooms'] as Map).containsKey(roomId), isTrue);
  });
}
