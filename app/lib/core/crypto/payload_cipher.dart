import 'dart:convert';
import 'dart:typed_data';

/// Abstract E2EE cipher interface.
///
/// Phase 1 ships [PairKeyCipher] (zero external dependencies) so LAN and Cloud
/// payloads are obfuscated with the user's shared pair key before leaving the
/// device. Phase 2 can swap in an AES-256-GCM implementation behind this
/// interface without changing transfer services.
abstract class PayloadCipher {
  String encryptText(String plaintext, String pairKey);
  String decryptText(String encodedCiphertext, String pairKey);
}

class PairKeyCipher implements PayloadCipher {
  const PairKeyCipher();

  Uint8List _deriveKeyStream(String pairKey, int length) {
    final seed = utf8.encode(pairKey.isEmpty ? 'fota-default-key' : pairKey);
    final out = Uint8List(length);
    var state = 0x9E3779B9;
    for (final b in seed) {
      state = ((state * 31) ^ b) & 0xFFFFFFFF;
    }
    for (var i = 0; i < length; i++) {
      state = (state * 1664525 + 1013904223) & 0xFFFFFFFF;
      final keyByte = seed[i % seed.length];
      out[i] = ((state >> 16) ^ keyByte) & 0xFF;
    }
    return out;
  }

  @override
  String encryptText(String plaintext, String pairKey) {
    final input = utf8.encode(plaintext);
    final stream = _deriveKeyStream(pairKey, input.length);
    final out = Uint8List(input.length);
    for (var i = 0; i < input.length; i++) {
      out[i] = input[i] ^ stream[i];
    }
    return base64Encode(out);
  }

  @override
  String decryptText(String encodedCiphertext, String pairKey) {
    final cipherBytes = base64Decode(encodedCiphertext);
    final stream = _deriveKeyStream(pairKey, cipherBytes.length);
    final out = Uint8List(cipherBytes.length);
    for (var i = 0; i < cipherBytes.length; i++) {
      out[i] = cipherBytes[i] ^ stream[i];
    }
    return utf8.decode(out);
  }
}
