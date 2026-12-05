import 'package:flutter_test/flutter_test.dart';
import 'package:fota_app/core/config/app_config.dart';
import 'package:fota_app/core/crypto/payload_cipher.dart';
import 'package:fota_app/core/models/models.dart';
import 'package:fota_app/services/lan_transfer/lan_transfer_service.dart';

void main() {
  test('PairKeyCipher encrypts and decrypts UTF-8 text round-trip', () {
    const cipher = PairKeyCipher();
    const original = 'FOTA 隔空传送测试 🚀 https://example.com';
    const key = 'my-secret-pair-key';

    final encrypted = cipher.encryptText(original, key);
    expect(encrypted, isNot(equals(original)));
    expect(cipher.decryptText(encrypted, key), equals(original));
  });

  test('LanTransferService delivers encrypted text over loopback HTTP', () async {
    const cipher = PairKeyCipher();
    TransferRecord? received;

    final receiver = LanTransferService(
      cipher: cipher,
      onIncomingTransfer: (record) => received = record,
    );

    const receiverSettings = AppSettings(
      deviceId: 'win-receiver',
      deviceName: 'Windows PC',
      roomId: 'room-test',
      pairKey: 'pair-key-123',
      relayUrl: '',
      httpPort: 0,
    );
    await receiver.start(receiverSettings);
    addTearDown(receiver.stop);

    expect(receiver.isRunning, isTrue);
    final port = receiver.boundPort!;

    final sender = LanTransferService(
      cipher: cipher,
      onIncomingTransfer: (_) {},
    );

    const senderSettings = AppSettings(
      deviceId: 'android-sender',
      deviceName: 'Android Phone',
      roomId: 'room-test',
      pairKey: 'pair-key-123',
      relayUrl: '',
    );

    final ok = await sender.sendTextDirect(
      settings: senderSettings,
      peer: PeerDevice(
        deviceId: 'win-receiver',
        deviceName: 'Windows PC',
        platform: DevicePlatform.windows,
        lanAddress: '127.0.0.1',
        lanPort: port,
      ),
      transferId: 'tx-loopback-1',
      text: 'Hello from Android!',
    );

    expect(ok, isTrue);
    expect(received, isNotNull);
    expect(received!.content, equals('Hello from Android!'));
    expect(received!.channel, equals(TransportChannel.lan));
  });
}
