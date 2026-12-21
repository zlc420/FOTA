import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../config/app_config.dart';

class CipherAuthenticationException implements Exception {
  const CipherAuthenticationException(this.message);
  final String message;

  @override
  String toString() => 'CipherAuthenticationException: $message';
}

/// Canonical unambiguous length-prefixed binary encoder.
///
/// Prevents field boundary ambiguity / delimiter injection across all AAD and
/// Ed25519 signature transcripts.
Uint8List encodeLengthPrefixed(List<Object> fields) {
  final builder = BytesBuilder(copy: false);
  for (final field in fields) {
    if (field is int) {
      final b = ByteData(9)..setUint8(0, 0x01)..setInt64(1, field);
      builder.add(b.buffer.asUint8List());
    } else if (field is String) {
      final utf8Bytes = utf8.encode(field);
      final hdr = ByteData(5)
        ..setUint8(0, 0x02)
        ..setUint32(1, utf8Bytes.length);
      builder.add(hdr.buffer.asUint8List());
      builder.add(utf8Bytes);
    } else if (field is List<int>) {
      final hdr = ByteData(5)
        ..setUint8(0, 0x03)
        ..setUint32(1, field.length);
      builder.add(hdr.buffer.asUint8List());
      builder.add(field);
    } else {
      throw ArgumentError('Unsupported transcript field type: ${field.runtimeType}');
    }
  }
  return builder.toBytes();
}

/// Metadata authenticated as AEAD Associated Data (AAD) and Ed25519 transcript.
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

  void validateStrict() {
    if (protocolVersion != ProtocolConstants.protocolVersion) {
      throw const CipherAuthenticationException('Unsupported protocolVersion');
    }
    if (!AppSettings.isValidIdentifier(roomId) ||
        !AppSettings.isValidIdentifier(senderId) ||
        !AppSettings.isValidIdentifier(transferId) ||
        (recipientId.isNotEmpty && !AppSettings.isValidIdentifier(recipientId))) {
      throw const CipherAuthenticationException('Invalid identifier bounds or charset');
    }
    if (kind != 'text' && kind != 'inbox_text') {
      throw const CipherAuthenticationException('Unsupported kind');
    }
    if (sentAtMs <= 0) {
      throw const CipherAuthenticationException('Invalid sentAtMs');
    }
  }

  Uint8List toAadBytes() {
    validateStrict();
    return encodeLengthPrefixed([
      'FOTA-AAD-v2',
      protocolVersion,
      roomId,
      senderId,
      recipientId,
      transferId,
      kind,
      sentAtMs,
    ]);
  }
}

class LanAckMetadata {
  const LanAckMetadata({
    required this.protocolVersion,
    required this.roomId,
    required this.senderId,
    required this.receiverId,
    required this.transferId,
    required this.status,
    required this.ackAtMs,
  });

  final int protocolVersion;
  final String roomId;
  final String senderId;
  final String receiverId;
  final String transferId;
  final String status;
  final int ackAtMs;

  void validateStrict() {
    if (protocolVersion != ProtocolConstants.protocolVersion) {
      throw const CipherAuthenticationException('Unsupported ACK protocolVersion');
    }
    if (!AppSettings.isValidIdentifier(roomId) ||
        !AppSettings.isValidIdentifier(senderId) ||
        !AppSettings.isValidIdentifier(receiverId) ||
        !AppSettings.isValidIdentifier(transferId)) {
      throw const CipherAuthenticationException('Invalid ACK identifier');
    }
    if (status != 'received' && status != 'duplicate') {
      throw const CipherAuthenticationException('Invalid ACK status');
    }
    if (ackAtMs <= 0) {
      throw const CipherAuthenticationException('Invalid ackAtMs');
    }
  }

  Uint8List toTranscriptBytes() {
    validateStrict();
    return encodeLengthPrefixed([
      'FOTA-LAN-ACK-v2',
      protocolVersion,
      roomId,
      senderId,
      receiverId,
      transferId,
      status,
      ackAtMs,
    ]);
  }
}

class CloudAckMetadata {
  const CloudAckMetadata({
    required this.protocolVersion,
    required this.roomId,
    required this.senderId,
    required this.receiverId,
    required this.transferId,
    required this.status,
    required this.ackAtMs,
  });

  final int protocolVersion;
  final String roomId;
  final String senderId;
  final String receiverId;
  final String transferId;
  final String status;
  final int ackAtMs;

  void validateStrict() {
    if (protocolVersion != ProtocolConstants.protocolVersion) {
      throw const CipherAuthenticationException(
        'Unsupported Cloud ACK protocolVersion',
      );
    }
    if (!AppSettings.isValidIdentifier(roomId) ||
        !AppSettings.isValidIdentifier(senderId) ||
        !AppSettings.isValidIdentifier(receiverId) ||
        !AppSettings.isValidIdentifier(transferId)) {
      throw const CipherAuthenticationException('Invalid Cloud ACK identifier');
    }
    if (status != 'received' && status != 'duplicate') {
      throw const CipherAuthenticationException('Invalid Cloud ACK status');
    }
    if (ackAtMs <= 0) {
      throw const CipherAuthenticationException('Invalid Cloud ackAtMs');
    }
  }

  Uint8List toTranscriptBytes() {
    validateStrict();
    return encodeLengthPrefixed([
      'FOTA-CLOUD-ACK-v2',
      protocolVersion,
      roomId,
      senderId,
      receiverId,
      transferId,
      status,
      ackAtMs,
    ]);
  }
}

/// Canonical AAD & signature metadata binding every encrypted file chunk to its
/// exact `(transferId, fileName, mimeType, totalBytes, totalChunks, fileSha256, chunkIndex, chunkPlainBytes)`.
class FileChunkAuthMetadata {
  const FileChunkAuthMetadata({
    required this.protocolVersion,
    required this.roomId,
    required this.senderId,
    required this.recipientId,
    required this.transferId,
    required this.fileName,
    required this.mimeType,
    required this.totalBytes,
    required this.totalChunks,
    required this.fileSha256,
    required this.chunkIndex,
    required this.chunkPlainBytes,
    required this.sentAtMs,
  });

  final int protocolVersion;
  final String roomId;
  final String senderId;
  final String recipientId;
  final String transferId;
  final String fileName;
  final String mimeType;
  final int totalBytes;
  final int totalChunks;
  final String fileSha256;
  final int chunkIndex;
  final int chunkPlainBytes;
  final int sentAtMs;

  static int expectedTotalChunksForSize(int totalBytes) {
    if (totalBytes <= 0) return 1;
    const cs = ProtocolConstants.fileChunkSizeBytes;
    return (totalBytes + cs - 1) ~/ cs;
  }

  static int expectedChunkSize({
    required int totalBytes,
    required int totalChunks,
    required int chunkIndex,
  }) {
    if (totalBytes == 0) return 0;
    const cs = ProtocolConstants.fileChunkSizeBytes;
    if (chunkIndex < totalChunks - 1) return cs;
    return totalBytes - (totalChunks - 1) * cs;
  }

  void validateStrict() {
    if (protocolVersion != ProtocolConstants.protocolVersion) {
      throw const CipherAuthenticationException('Unsupported file protocolVersion');
    }
    if (!AppSettings.isValidIdentifier(roomId) ||
        !AppSettings.isValidIdentifier(senderId) ||
        !AppSettings.isValidIdentifier(recipientId) ||
        !AppSettings.isValidIdentifier(transferId)) {
      throw const CipherAuthenticationException('Invalid file chunk identifier');
    }
    if (fileName.trim().isEmpty ||
        fileName.runes.length > ProtocolConstants.maxFileNameRunes ||
        utf8.encode(fileName).length > ProtocolConstants.maxFileNameUtf8Bytes) {
      throw const CipherAuthenticationException('Invalid fileName bounds');
    }
    if (mimeType.trim().isEmpty ||
        mimeType.length > ProtocolConstants.maxMimeTypeLength) {
      throw const CipherAuthenticationException('Invalid mimeType bounds');
    }
    if (totalBytes < 0 || totalBytes > ProtocolConstants.maxFileBytes) {
      throw const CipherAuthenticationException('File size exceeds protocol limit');
    }
    final expectedChunks = expectedTotalChunksForSize(totalBytes);
    if (totalChunks < 1 ||
        totalChunks > ProtocolConstants.maxFileChunks ||
        totalChunks != expectedChunks) {
      throw const CipherAuthenticationException('Invalid totalChunks for totalBytes');
    }
    if (chunkIndex < 0 || chunkIndex >= totalChunks) {
      throw const CipherAuthenticationException('chunkIndex out of bounds');
    }
    final expectedPlain = expectedChunkSize(
      totalBytes: totalBytes,
      totalChunks: totalChunks,
      chunkIndex: chunkIndex,
    );
    if (chunkPlainBytes != expectedPlain) {
      throw const CipherAuthenticationException('chunkPlainBytes mismatch');
    }
    if (!AppSettings.isValidSecret256(fileSha256)) {
      throw const CipherAuthenticationException('Invalid 256-bit fileSha256');
    }
    if (sentAtMs <= 0) {
      throw const CipherAuthenticationException('Invalid sentAtMs');
    }
  }

  Uint8List toAadBytes() {
    validateStrict();
    return encodeLengthPrefixed([
      'FOTA-FILE-CHUNK-AAD-v2',
      protocolVersion,
      roomId,
      senderId,
      recipientId,
      transferId,
      fileName,
      mimeType,
      totalBytes,
      totalChunks,
      fileSha256,
      chunkIndex,
      chunkPlainBytes,
      sentAtMs,
    ]);
  }
}

class LanFileChunkAckMetadata {
  const LanFileChunkAckMetadata({
    required this.protocolVersion,
    required this.roomId,
    required this.senderId,
    required this.receiverId,
    required this.transferId,
    required this.chunkIndex,
    required this.totalChunks,
    required this.fileSha256,
    required this.status,
    required this.ackAtMs,
  });

  final int protocolVersion;
  final String roomId;
  final String senderId;
  final String receiverId;
  final String transferId;
  final int chunkIndex;
  final int totalChunks;
  final String fileSha256;
  final String status;
  final int ackAtMs;

  void validateStrict() {
    if (protocolVersion != ProtocolConstants.protocolVersion) {
      throw const CipherAuthenticationException('Unsupported LAN file ACK version');
    }
    if (!AppSettings.isValidIdentifier(roomId) ||
        !AppSettings.isValidIdentifier(senderId) ||
        !AppSettings.isValidIdentifier(receiverId) ||
        !AppSettings.isValidIdentifier(transferId)) {
      throw const CipherAuthenticationException('Invalid LAN file ACK identifier');
    }
    if (totalChunks < 1 ||
        totalChunks > ProtocolConstants.maxFileChunks ||
        chunkIndex < 0 ||
        chunkIndex >= totalChunks) {
      throw const CipherAuthenticationException('Invalid LAN file ACK chunk bounds');
    }
    if (!AppSettings.isValidSecret256(fileSha256)) {
      throw const CipherAuthenticationException('Invalid LAN file ACK fileSha256');
    }
    if (status != 'chunk_received' &&
        status != 'received' &&
        status != 'duplicate') {
      throw const CipherAuthenticationException('Invalid LAN file ACK status');
    }
    if (ackAtMs <= 0) {
      throw const CipherAuthenticationException('Invalid LAN file ACK timestamp');
    }
  }

  Uint8List toTranscriptBytes() {
    validateStrict();
    return encodeLengthPrefixed([
      'FOTA-LAN-FILE-ACK-v2',
      protocolVersion,
      roomId,
      senderId,
      receiverId,
      transferId,
      chunkIndex,
      totalChunks,
      fileSha256,
      status,
      ackAtMs,
    ]);
  }
}

class CloudFileChunkAckMetadata {
  const CloudFileChunkAckMetadata({
    required this.protocolVersion,
    required this.roomId,
    required this.senderId,
    required this.receiverId,
    required this.transferId,
    required this.chunkIndex,
    required this.totalChunks,
    required this.fileSha256,
    required this.status,
    required this.ackAtMs,
  });

  final int protocolVersion;
  final String roomId;
  final String senderId;
  final String receiverId;
  final String transferId;
  final int chunkIndex;
  final int totalChunks;
  final String fileSha256;
  final String status;
  final int ackAtMs;

  void validateStrict() {
    if (protocolVersion != ProtocolConstants.protocolVersion) {
      throw const CipherAuthenticationException('Unsupported Cloud file ACK version');
    }
    if (!AppSettings.isValidIdentifier(roomId) ||
        !AppSettings.isValidIdentifier(senderId) ||
        !AppSettings.isValidIdentifier(receiverId) ||
        !AppSettings.isValidIdentifier(transferId)) {
      throw const CipherAuthenticationException('Invalid Cloud file ACK identifier');
    }
    if (totalChunks < 1 ||
        totalChunks > ProtocolConstants.maxFileChunks ||
        chunkIndex < 0 ||
        chunkIndex >= totalChunks) {
      throw const CipherAuthenticationException('Invalid Cloud file ACK chunk bounds');
    }
    if (!AppSettings.isValidSecret256(fileSha256)) {
      throw const CipherAuthenticationException('Invalid Cloud file ACK fileSha256');
    }
    if (status != 'chunk_received' &&
        status != 'received' &&
        status != 'duplicate') {
      throw const CipherAuthenticationException('Invalid Cloud file ACK status');
    }
    if (ackAtMs <= 0) {
      throw const CipherAuthenticationException('Invalid Cloud file ACK timestamp');
    }
  }

  Uint8List toTranscriptBytes() {
    validateStrict();
    return encodeLengthPrefixed([
      'FOTA-CLOUD-FILE-ACK-v2',
      protocolVersion,
      roomId,
      senderId,
      receiverId,
      transferId,
      chunkIndex,
      totalChunks,
      fileSha256,
      status,
      ackAtMs,
    ]);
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

/// Authenticated E2EE cipher, HKDF key separation, and Ed25519 device identity.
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

  Future<EncryptedEnvelope> encryptFileChunk({
    required Uint8List clearBytes,
    required String pairKey,
    required FileChunkAuthMetadata metadata,
  });

  Future<Uint8List> decryptFileChunk({
    required EncryptedEnvelope envelope,
    required String pairKey,
    required FileChunkAuthMetadata metadata,
  });

  Future<String> derivePublicKey(String signingSeed);

  Future<String> signTransfer({
    required String signingSeed,
    required TransferAuthMetadata metadata,
    required EncryptedEnvelope envelope,
  });

  Future<void> verifyTransferSignature({
    required String publicKey,
    required String signature,
    required TransferAuthMetadata metadata,
    required EncryptedEnvelope envelope,
  });

  Future<String> signFileChunk({
    required String signingSeed,
    required FileChunkAuthMetadata metadata,
    required EncryptedEnvelope envelope,
  });

  Future<void> verifyFileChunkSignature({
    required String publicKey,
    required String signature,
    required FileChunkAuthMetadata metadata,
    required EncryptedEnvelope envelope,
  });

  Future<String> signLanAck({
    required String signingSeed,
    required LanAckMetadata ack,
  });

  Future<void> verifyLanAckSignature({
    required String publicKey,
    required String signature,
    required LanAckMetadata ack,
  });

  Future<String> signCloudAck({
    required String signingSeed,
    required CloudAckMetadata ack,
  });

  Future<void> verifyCloudAckSignature({
    required String publicKey,
    required String signature,
    required CloudAckMetadata ack,
  });

  Future<String> signLanFileChunkAck({
    required String signingSeed,
    required LanFileChunkAckMetadata ack,
  });

  Future<void> verifyLanFileChunkAckSignature({
    required String publicKey,
    required String signature,
    required LanFileChunkAckMetadata ack,
  });

  Future<String> signCloudFileChunkAck({
    required String signingSeed,
    required CloudFileChunkAckMetadata ack,
  });

  Future<void> verifyCloudFileChunkAckSignature({
    required String publicKey,
    required String signature,
    required CloudFileChunkAckMetadata ack,
  });

  Future<String> computeStreamSha256(Stream<List<int>> byteStream);

  Future<String> computeKeyEpoch(String pairKey);

  Future<String> deriveRelayRoomToken({
    required String pairKey,
    required String roomId,
  });

  Future<String> deriveDeviceAuthToken({
    required String deviceSecret,
    required String roomId,
    required String deviceId,
  });

  Future<EncryptedEnvelope> sealCloudPayload({
    required Map<String, dynamic> payload,
    required String pairKey,
    required String roomId,
    required String senderId,
    required String recipientId,
  });

  Future<Map<String, dynamic>> unsealCloudPayload({
    required EncryptedEnvelope envelope,
    required String pairKey,
    required String roomId,
    required String senderId,
    required String recipientId,
  });
}

class AesGcmPayloadCipher implements PayloadCipher {
  AesGcmPayloadCipher({Random? secureRandom})
      : _rng = secureRandom ?? Random.secure();

  final Random _rng;
  final AesGcm _aesGcm = AesGcm.with256bits();
  final Hkdf _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final Ed25519 _ed25519 = Ed25519();
  final Sha256 _sha256 = Sha256();

  Uint8List _decodeKey256(String encoded, String label) {
    if (!AppSettings.isValidSecret256(encoded)) {
      throw CipherAuthenticationException(
        '$label must be a 256-bit base64url random key (human passphrases are not allowed)',
      );
    }
    return AppSettings.decodeBase64UrlUnpadded(encoded);
  }

  Future<SecretKey> _deriveSubkey({
    required Uint8List ikmBytes,
    required String salt,
    required String info,
  }) async {
    return _hkdf.deriveKey(
      secretKey: SecretKey(ikmBytes),
      nonce: utf8.encode(salt),
      info: utf8.encode(info),
    );
  }

  List<int> _freshNonce() => List<int>.generate(12, (_) => _rng.nextInt(256));

  Uint8List _buildTransferSigTranscript(
    TransferAuthMetadata metadata,
    EncryptedEnvelope envelope,
  ) {
    metadata.validateStrict();
    return encodeLengthPrefixed([
      'FOTA-MSG-SIG-v2',
      metadata.protocolVersion,
      metadata.roomId,
      metadata.senderId,
      metadata.recipientId,
      metadata.transferId,
      metadata.kind,
      metadata.sentAtMs,
      envelope.nonce,
      envelope.ciphertext,
      envelope.mac,
    ]);
  }

  @override
  Future<EncryptedEnvelope> encryptText({
    required String plaintext,
    required String pairKey,
    required TransferAuthMetadata metadata,
  }) async {
    final keyBytes = _decodeKey256(pairKey, 'pairKey');
    final aad = metadata.toAadBytes();
    final contentKey = await _deriveSubkey(
      ikmBytes: keyBytes,
      salt: 'fota-v2-salt:${metadata.roomId}',
      info: 'fota-v2-content-key',
    );
    final nonce = _freshNonce();
    final secretBox = await _aesGcm.encrypt(
      utf8.encode(plaintext),
      secretKey: contentKey,
      nonce: nonce,
      aad: aad,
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
    final keyBytes = _decodeKey256(pairKey, 'pairKey');
    final aad = metadata.toAadBytes();
    final contentKey = await _deriveSubkey(
      ikmBytes: keyBytes,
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
        aad: aad,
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
  Future<String> derivePublicKey(String signingSeed) async {
    final seedBytes = _decodeKey256(signingSeed, 'signingSeed');
    final kp = await _ed25519.newKeyPairFromSeed(seedBytes);
    final pub = await kp.extractPublicKey();
    return base64UrlEncode(pub.bytes).replaceAll('=', '');
  }

  @override
  Future<String> signTransfer({
    required String signingSeed,
    required TransferAuthMetadata metadata,
    required EncryptedEnvelope envelope,
  }) async {
    final seedBytes = _decodeKey256(signingSeed, 'signingSeed');
    final kp = await _ed25519.newKeyPairFromSeed(seedBytes);
    final sig = await _ed25519.sign(
      _buildTransferSigTranscript(metadata, envelope),
      keyPair: kp,
    );
    return base64UrlEncode(sig.bytes).replaceAll('=', '');
  }

  @override
  Future<void> verifyTransferSignature({
    required String publicKey,
    required String signature,
    required TransferAuthMetadata metadata,
    required EncryptedEnvelope envelope,
  }) async {
    final pubBytes = _decodeKey256(publicKey, 'publicKey');
    final Uint8List sigBytes;
    try {
      sigBytes = AppSettings.decodeBase64UrlUnpadded(signature);
    } catch (_) {
      throw const CipherAuthenticationException('Malformed Ed25519 signature');
    }
    if (sigBytes.length != 64) {
      throw const CipherAuthenticationException('Invalid Ed25519 signature length');
    }
    final ok = await _ed25519.verify(
      _buildTransferSigTranscript(metadata, envelope),
      signature: Signature(
        sigBytes,
        publicKey: SimplePublicKey(pubBytes, type: KeyPairType.ed25519),
      ),
    );
    if (!ok) {
      throw const CipherAuthenticationException('Sender Ed25519 signature verification failed');
    }
  }

  @override
  Future<String> signLanAck({
    required String signingSeed,
    required LanAckMetadata ack,
  }) async {
    final seedBytes = _decodeKey256(signingSeed, 'signingSeed');
    final kp = await _ed25519.newKeyPairFromSeed(seedBytes);
    final sig = await _ed25519.sign(ack.toTranscriptBytes(), keyPair: kp);
    return base64UrlEncode(sig.bytes).replaceAll('=', '');
  }

  @override
  Future<void> verifyLanAckSignature({
    required String publicKey,
    required String signature,
    required LanAckMetadata ack,
  }) async {
    final pubBytes = _decodeKey256(publicKey, 'publicKey');
    final Uint8List sigBytes;
    try {
      sigBytes = AppSettings.decodeBase64UrlUnpadded(signature);
    } catch (_) {
      throw const CipherAuthenticationException('Malformed ACK signature');
    }
    if (sigBytes.length != 64) {
      throw const CipherAuthenticationException('Invalid ACK signature length');
    }
    final ok = await _ed25519.verify(
      ack.toTranscriptBytes(),
      signature: Signature(
        sigBytes,
        publicKey: SimplePublicKey(pubBytes, type: KeyPairType.ed25519),
      ),
    );
    if (!ok) {
      throw const CipherAuthenticationException('LAN ACK Ed25519 verification failed');
    }
  }

  @override
  Future<String> signCloudAck({
    required String signingSeed,
    required CloudAckMetadata ack,
  }) async {
    final seedBytes = _decodeKey256(signingSeed, 'signingSeed');
    final kp = await _ed25519.newKeyPairFromSeed(seedBytes);
    final sig = await _ed25519.sign(ack.toTranscriptBytes(), keyPair: kp);
    return base64UrlEncode(sig.bytes).replaceAll('=', '');
  }

  @override
  Future<void> verifyCloudAckSignature({
    required String publicKey,
    required String signature,
    required CloudAckMetadata ack,
  }) async {
    final pubBytes = _decodeKey256(publicKey, 'publicKey');
    final Uint8List sigBytes;
    try {
      sigBytes = AppSettings.decodeBase64UrlUnpadded(signature);
    } catch (_) {
      throw const CipherAuthenticationException('Malformed Cloud ACK signature');
    }
    if (sigBytes.length != 64) {
      throw const CipherAuthenticationException(
        'Invalid Cloud ACK signature length',
      );
    }
    final ok = await _ed25519.verify(
      ack.toTranscriptBytes(),
      signature: Signature(
        sigBytes,
        publicKey: SimplePublicKey(pubBytes, type: KeyPairType.ed25519),
      ),
    );
    if (!ok) {
      throw const CipherAuthenticationException(
        'Cloud ACK Ed25519 verification failed',
      );
    }
  }

  Uint8List _buildFileChunkSigTranscript(
    FileChunkAuthMetadata metadata,
    EncryptedEnvelope envelope,
  ) {
    metadata.validateStrict();
    return encodeLengthPrefixed([
      'FOTA-FILE-CHUNK-SIG-v2',
      metadata.protocolVersion,
      metadata.roomId,
      metadata.senderId,
      metadata.recipientId,
      metadata.transferId,
      metadata.fileName,
      metadata.mimeType,
      metadata.totalBytes,
      metadata.totalChunks,
      metadata.fileSha256,
      metadata.chunkIndex,
      metadata.chunkPlainBytes,
      metadata.sentAtMs,
      envelope.nonce,
      envelope.ciphertext,
      envelope.mac,
    ]);
  }

  @override
  Future<EncryptedEnvelope> encryptFileChunk({
    required Uint8List clearBytes,
    required String pairKey,
    required FileChunkAuthMetadata metadata,
  }) async {
    final keyBytes = _decodeKey256(pairKey, 'pairKey');
    final aad = metadata.toAadBytes();
    if (clearBytes.length != metadata.chunkPlainBytes) {
      throw const CipherAuthenticationException(
        'clearBytes length does not match metadata.chunkPlainBytes',
      );
    }
    final chunkKey = await _deriveSubkey(
      ikmBytes: keyBytes,
      salt: 'fota-v2-salt:${metadata.roomId}',
      info: 'fota-v2-file-chunk-key',
    );
    final nonce = _freshNonce();
    final secretBox = await _aesGcm.encrypt(
      clearBytes,
      secretKey: chunkKey,
      nonce: nonce,
      aad: aad,
    );
    return EncryptedEnvelope(
      nonce: base64Encode(secretBox.nonce),
      ciphertext: base64Encode(secretBox.cipherText),
      mac: base64Encode(secretBox.mac.bytes),
    );
  }

  @override
  Future<Uint8List> decryptFileChunk({
    required EncryptedEnvelope envelope,
    required String pairKey,
    required FileChunkAuthMetadata metadata,
  }) async {
    final keyBytes = _decodeKey256(pairKey, 'pairKey');
    final aad = metadata.toAadBytes();
    final chunkKey = await _deriveSubkey(
      ikmBytes: keyBytes,
      salt: 'fota-v2-salt:${metadata.roomId}',
      info: 'fota-v2-file-chunk-key',
    );
    try {
      final nonce = base64Decode(envelope.nonce);
      final cipherText = base64Decode(envelope.ciphertext);
      final macBytes = base64Decode(envelope.mac);
      if (nonce.length != 12 || macBytes.length != 16) {
        throw const CipherAuthenticationException('Invalid AEAD nonce or MAC length');
      }
      final box = SecretBox(cipherText, nonce: nonce, mac: Mac(macBytes));
      final clearList = await _aesGcm.decrypt(
        box,
        secretKey: chunkKey,
        aad: aad,
      );
      if (clearList.length != metadata.chunkPlainBytes) {
        throw const CipherAuthenticationException('Decrypted chunk length mismatch');
      }
      return Uint8List.fromList(clearList);
    } on CipherAuthenticationException {
      rethrow;
    } on SecretBoxAuthenticationError {
      throw const CipherAuthenticationException('File chunk AEAD authentication failed');
    } catch (_) {
      throw const CipherAuthenticationException('Malformed encrypted file chunk');
    }
  }

  @override
  Future<String> signFileChunk({
    required String signingSeed,
    required FileChunkAuthMetadata metadata,
    required EncryptedEnvelope envelope,
  }) async {
    final seedBytes = _decodeKey256(signingSeed, 'signingSeed');
    final kp = await _ed25519.newKeyPairFromSeed(seedBytes);
    final sig = await _ed25519.sign(
      _buildFileChunkSigTranscript(metadata, envelope),
      keyPair: kp,
    );
    return base64UrlEncode(sig.bytes).replaceAll('=', '');
  }

  @override
  Future<void> verifyFileChunkSignature({
    required String publicKey,
    required String signature,
    required FileChunkAuthMetadata metadata,
    required EncryptedEnvelope envelope,
  }) async {
    final pubBytes = _decodeKey256(publicKey, 'publicKey');
    final Uint8List sigBytes;
    try {
      sigBytes = AppSettings.decodeBase64UrlUnpadded(signature);
    } catch (_) {
      throw const CipherAuthenticationException('Malformed file chunk signature');
    }
    if (sigBytes.length != 64) {
      throw const CipherAuthenticationException('Invalid file chunk signature length');
    }
    final ok = await _ed25519.verify(
      _buildFileChunkSigTranscript(metadata, envelope),
      signature: Signature(
        sigBytes,
        publicKey: SimplePublicKey(pubBytes, type: KeyPairType.ed25519),
      ),
    );
    if (!ok) {
      throw const CipherAuthenticationException('File chunk Ed25519 verification failed');
    }
  }

  @override
  Future<String> signLanFileChunkAck({
    required String signingSeed,
    required LanFileChunkAckMetadata ack,
  }) async {
    final seedBytes = _decodeKey256(signingSeed, 'signingSeed');
    final kp = await _ed25519.newKeyPairFromSeed(seedBytes);
    final sig = await _ed25519.sign(ack.toTranscriptBytes(), keyPair: kp);
    return base64UrlEncode(sig.bytes).replaceAll('=', '');
  }

  @override
  Future<void> verifyLanFileChunkAckSignature({
    required String publicKey,
    required String signature,
    required LanFileChunkAckMetadata ack,
  }) async {
    final pubBytes = _decodeKey256(publicKey, 'publicKey');
    final Uint8List sigBytes;
    try {
      sigBytes = AppSettings.decodeBase64UrlUnpadded(signature);
    } catch (_) {
      throw const CipherAuthenticationException('Malformed LAN file ACK signature');
    }
    if (sigBytes.length != 64) {
      throw const CipherAuthenticationException('Invalid LAN file ACK signature length');
    }
    final ok = await _ed25519.verify(
      ack.toTranscriptBytes(),
      signature: Signature(
        sigBytes,
        publicKey: SimplePublicKey(pubBytes, type: KeyPairType.ed25519),
      ),
    );
    if (!ok) {
      throw const CipherAuthenticationException('LAN file ACK Ed25519 verification failed');
    }
  }

  @override
  Future<String> signCloudFileChunkAck({
    required String signingSeed,
    required CloudFileChunkAckMetadata ack,
  }) async {
    final seedBytes = _decodeKey256(signingSeed, 'signingSeed');
    final kp = await _ed25519.newKeyPairFromSeed(seedBytes);
    final sig = await _ed25519.sign(ack.toTranscriptBytes(), keyPair: kp);
    return base64UrlEncode(sig.bytes).replaceAll('=', '');
  }

  @override
  Future<void> verifyCloudFileChunkAckSignature({
    required String publicKey,
    required String signature,
    required CloudFileChunkAckMetadata ack,
  }) async {
    final pubBytes = _decodeKey256(publicKey, 'publicKey');
    final Uint8List sigBytes;
    try {
      sigBytes = AppSettings.decodeBase64UrlUnpadded(signature);
    } catch (_) {
      throw const CipherAuthenticationException('Malformed Cloud file ACK signature');
    }
    if (sigBytes.length != 64) {
      throw const CipherAuthenticationException('Invalid Cloud file ACK signature length');
    }
    final ok = await _ed25519.verify(
      ack.toTranscriptBytes(),
      signature: Signature(
        sigBytes,
        publicKey: SimplePublicKey(pubBytes, type: KeyPairType.ed25519),
      ),
    );
    if (!ok) {
      throw const CipherAuthenticationException(
        'Cloud file ACK Ed25519 verification failed',
      );
    }
  }

  @override
  Future<String> computeStreamSha256(Stream<List<int>> byteStream) async {
    final sink = _sha256.newHashSink();
    await for (final chunk in byteStream) {
      sink.add(chunk);
    }
    sink.close();
    final hash = await sink.hash();
    return base64UrlEncode(hash.bytes).replaceAll('=', '');
  }

  @override
  Future<String> computeKeyEpoch(String pairKey) async {
    final keyBytes = _decodeKey256(pairKey, 'pairKey');
    final hash = await _sha256.hash([
      ...utf8.encode('fota-v2-key-epoch:'),
      ...keyBytes,
    ]);
    return base64UrlEncode(hash.bytes.sublist(0, 12)).replaceAll('=', '');
  }

  @override
  Future<String> deriveRelayRoomToken({
    required String pairKey,
    required String roomId,
  }) async {
    if (!AppSettings.isValidIdentifier(roomId)) {
      throw const CipherAuthenticationException('Invalid roomId');
    }
    final keyBytes = _decodeKey256(pairKey, 'pairKey');
    final key = await _deriveSubkey(
      ikmBytes: keyBytes,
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
    if (!AppSettings.isValidIdentifier(roomId) ||
        !AppSettings.isValidIdentifier(deviceId)) {
      throw const CipherAuthenticationException('Invalid roomId or deviceId');
    }
    final secretBytes = _decodeKey256(deviceSecret, 'deviceSecret');
    final key = await _deriveSubkey(
      ikmBytes: secretBytes,
      salt: 'fota-v2-salt:$roomId',
      info: 'fota-v2-device-auth:$deviceId',
    );
    final bytes = await key.extractBytes();
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  @override
  Future<EncryptedEnvelope> sealCloudPayload({
    required Map<String, dynamic> payload,
    required String pairKey,
    required String roomId,
    required String senderId,
    required String recipientId,
  }) async {
    if (!AppSettings.isValidIdentifier(roomId) ||
        !AppSettings.isValidIdentifier(senderId) ||
        !AppSettings.isValidIdentifier(recipientId)) {
      throw const CipherAuthenticationException(
        'Invalid roomId, senderId, or recipientId for sealed cloud payload',
      );
    }
    final keyBytes = _decodeKey256(pairKey, 'pairKey');
    final sealedKey = await _deriveSubkey(
      ikmBytes: keyBytes,
      salt: 'fota-v2-salt:$roomId',
      info: 'fota-v2-cloud-sealed-frame',
    );
    final aad = utf8.encode('fota-sealed-v1|$roomId|$senderId|$recipientId');
    final nonce = _freshNonce();
    final secretBox = await _aesGcm.encrypt(
      utf8.encode(jsonEncode(payload)),
      secretKey: sealedKey,
      nonce: nonce,
      aad: aad,
    );
    return EncryptedEnvelope(
      nonce: base64Encode(secretBox.nonce),
      ciphertext: base64Encode(secretBox.cipherText),
      mac: base64Encode(secretBox.mac.bytes),
    );
  }

  @override
  Future<Map<String, dynamic>> unsealCloudPayload({
    required EncryptedEnvelope envelope,
    required String pairKey,
    required String roomId,
    required String senderId,
    required String recipientId,
  }) async {
    if (!AppSettings.isValidIdentifier(roomId) ||
        !AppSettings.isValidIdentifier(senderId) ||
        !AppSettings.isValidIdentifier(recipientId)) {
      throw const CipherAuthenticationException(
        'Invalid roomId, senderId, or recipientId for sealed cloud payload',
      );
    }
    final keyBytes = _decodeKey256(pairKey, 'pairKey');
    final sealedKey = await _deriveSubkey(
      ikmBytes: keyBytes,
      salt: 'fota-v2-salt:$roomId',
      info: 'fota-v2-cloud-sealed-frame',
    );
    final aad = utf8.encode('fota-sealed-v1|$roomId|$senderId|$recipientId');

    try {
      final nonce = base64Decode(envelope.nonce);
      final cipherText = base64Decode(envelope.ciphertext);
      final macBytes = base64Decode(envelope.mac);
      if (nonce.length != 12 || macBytes.length != 16) {
        throw const CipherAuthenticationException(
          'Invalid sealed AEAD nonce or MAC length',
        );
      }
      final box = SecretBox(cipherText, nonce: nonce, mac: Mac(macBytes));
      final clearBytes = await _aesGcm.decrypt(
        box,
        secretKey: sealedKey,
        aad: aad,
      );
      final decoded = jsonDecode(utf8.decode(clearBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const CipherAuthenticationException(
          'Sealed cloud payload must decode to a JSON object',
        );
      }
      return decoded;
    } on CipherAuthenticationException {
      rethrow;
    } on SecretBoxAuthenticationError {
      throw const CipherAuthenticationException(
        'Sealed cloud payload AEAD authentication failed',
      );
    } catch (_) {
      throw const CipherAuthenticationException(
        'Malformed sealed cloud payload',
      );
    }
  }
}
