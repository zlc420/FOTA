import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

class CipherAuthenticationException implements Exception {
  const CipherAuthenticationException(this.message);
  final String message;

  @override
  String toString() => 'CipherAuthenticationException: $message';
}

/// Metadata authenticated as AEAD Associated Data (AAD).
class TransferAuthMetadata {
  const TransferAuthMetadata({
    required this.protocolVersion,
    required this.roomId,
    required this.senderId,
    required this.recipientId,
    required this.transferId,
    required this.kind,
    required this.sentAtMs,
  });

  final int protocolVersion;
  final String roomId;
  final String senderId;
  final String recipientId;
  final String transferId;
  final String kind;
  final int sentAtMs;

  List<int> toAadBytes() {
    return utf8.encode(
      'fota-v$protocolVersion|$roomId|$senderId|$recipientId|$transferId|$kind|$sentAtMs',
    );
  }
}

class EncryptedEnvelope {
  const EncryptedEnvelope({
    required this.nonce,
    required this.ciphertext,
    required this.mac,
  });

  final String nonce;
  final String ciphertext;
  final String mac;

  Map<String, dynamic> toJson() => {
        'nonce': nonce,
        'ciphertext': ciphertext,
        'mac': mac,
      };

  static EncryptedEnvelope fromJson(Map<String, dynamic> json) {
    final nonce = json['nonce'];
    final ciphertext = json['ciphertext'];
    final mac = json['mac'];
    if (nonce is! String ||
        ciphertext is! String ||
        mac is! String ||
        nonce.isEmpty ||
        mac.isEmpty) {
      throw const CipherAuthenticationException('Missing AEAD envelope fields');
    }
    return EncryptedEnvelope(
      nonce: nonce,
      ciphertext: ciphertext,
      mac: mac,
    );
  }
}

/// Authenticated E2EE cipher and HKDF key separation interface.
abstract class PayloadCipher {
  Future<EncryptedEnvelope> encryptText({
    required String plaintext,
    required String pairKey,
    required TransferAuthMetadata metadata,
  });

  Future<String> decryptText({
    required EncryptedEnvelope envelope,
    required String pairKey,
    required TransferAuthMetadata metadata,
  });

  /// Derives a relay room access token independent from the content encryption key.
  Future<String> deriveRelayRoomToken({
    required String pairKey,
    required String roomId,
  });

  /// Derives a per-device relay identity token bound to [deviceSecret] and [deviceId].
  Future<String> deriveDeviceAuthToken({
    required String deviceSecret,
    required String roomId,
    required String deviceId,
  });
}

class AesGcmPayloadCipher implements PayloadCipher {
  AesGcmPayloadCipher({Random? secureRandom})
      : _rng = secureRandom ?? Random.secure();

  final Random _rng;
  final AesGcm _aesGcm = AesGcm.with256bits();
  final Hkdf _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);

  static const int _minKeyLength = 12;

  void _requireValidKey(String key, String label) {
    if (key.trim().length < _minKeyLength) {
      throw CipherAuthenticationException('$label must be at least $_minKeyLength chars');
    }
  }

  Future<SecretKey> _deriveSubkey({
    required String secret,
    required String salt,
    required String info,
  }) async {
    final ikm = SecretKey(utf8.encode(secret));
    return _hkdf.deriveKey(
      secretKey: ikm,
      nonce: utf8.encode(salt),
      info: utf8.encode(info),
    );
  }

  List<int> _freshNonce() => List<int>.generate(12, (_) => _rng.nextInt(256));

  @override
  Future<EncryptedEnvelope> encryptText({
    required String plaintext,
    required String pairKey,
    required TransferAuthMetadata metadata,
  }) async {
    _requireValidKey(pairKey, 'pairKey');
    final contentKey = await _deriveSubkey(
      secret: pairKey,
      salt: 'fota-v2-salt:${metadata.roomId}',
      info: 'fota-v2-content-key',
    );
    final nonce = _freshNonce();
    final secretBox = await _aesGcm.encrypt(
      utf8.encode(plaintext),
      secretKey: contentKey,
      nonce: nonce,
      aad: metadata.toAadBytes(),
    );
    return EncryptedEnvelope(
      nonce: base64Encode(secretBox.nonce),
      ciphertext: base64Encode(secretBox.cipherText),
      mac: base64Encode(secretBox.mac.bytes),
    );
  }

  @override
  Future<String> decryptText({
    required EncryptedEnvelope envelope,
    required String pairKey,
    required TransferAuthMetadata metadata,
  }) async {
    _requireValidKey(pairKey, 'pairKey');
    final contentKey = await _deriveSubkey(
      secret: pairKey,
      salt: 'fota-v2-salt:${metadata.roomId}',
      info: 'fota-v2-content-key',
    );

    try {
      final nonce = base64Decode(envelope.nonce);
      final cipherText = base64Decode(envelope.ciphertext);
      final macBytes = base64Decode(envelope.mac);
      if (nonce.length != 12 || macBytes.length != 16) {
        throw const CipherAuthenticationException('Invalid AEAD nonce or MAC length');
      }
      final box = SecretBox(cipherText, nonce: nonce, mac: Mac(macBytes));
      final clearBytes = await _aesGcm.decrypt(
        box,
        secretKey: contentKey,
        aad: metadata.toAadBytes(),
      );
      return utf8.decode(clearBytes);
    } on CipherAuthenticationException {
      rethrow;
    } on SecretBoxAuthenticationError {
      throw const CipherAuthenticationException('AEAD authentication failed');
    } catch (_) {
      throw const CipherAuthenticationException('Malformed encrypted payload');
    }
  }

  @override
  Future<String> deriveRelayRoomToken({
    required String pairKey,
    required String roomId,
  }) async {
    _requireValidKey(pairKey, 'pairKey');
    final key = await _deriveSubkey(
      secret: pairKey,
      salt: 'fota-v2-salt:$roomId',
      info: 'fota-v2-relay-room-auth',
    );
    final bytes = await key.extractBytes();
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  @override
  Future<String> deriveDeviceAuthToken({
    required String deviceSecret,
    required String roomId,
    required String deviceId,
  }) async {
    _requireValidKey(deviceSecret, 'deviceSecret');
    final key = await _deriveSubkey(
      secret: deviceSecret,
      salt: 'fota-v2-salt:$roomId',
      info: 'fota-v2-device-auth:$deviceId',
    );
    final bytes = await key.extractBytes();
    return base64UrlEncode(bytes).replaceAll('=', '');
  }
}
