import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../../core/config/app_config.dart';
import '../../core/crypto/payload_cipher.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';

class PairingRendezvousTarget {
  const PairingRendezvousTarget({
    required this.host,
    required this.httpPort,
    required this.deviceId,
  });

  final String host;
  final int httpPort;
  final String deviceId;
}

class ActivePairingCode {
  ActivePairingCode({
    required this.sessionId,
    required this.code,
    required this.createdAt,
    required this.expiresAt,
  });

  final int sessionId;
  final String code;
  final DateTime createdAt;
  final DateTime expiresAt;
  int failedAttempts = 0;
  bool burned = false;

  String get formattedCode => QuickPairingService.formatCodeForDisplay(code);

  bool isValidAt(
    DateTime now, {
    int maxFailures = ProtocolConstants.maxPairingCodeFailures,
  }) {
    return !burned && failedAttempts < maxFailures && now.isBefore(expiresAt);
  }

  Duration remainingAt(DateTime now) {
    final diff = expiresAt.difference(now);
    return diff.isNegative ? Duration.zero : diff;
  }
}

class HostPairingCommit {
  const HostPairingCommit({
    required this.sessionId,
    required this.roomId,
    required this.pairKey,
    required this.joinerPeer,
    required this.remoteAddress,
    required this.remoteHttpPort,
    this.reusedExistingRoom = false,
  });

  final int sessionId;
  final String roomId;
  final String pairKey;
  final TrustedPeer joinerPeer;
  final String? remoteAddress;
  final int? remoteHttpPort;
  final bool reusedExistingRoom;
}

class QuickPairingOutcome {
  const QuickPairingOutcome({
    required this.roomId,
    required this.pairKey,
    required this.hostPeer,
    required this.hostAddress,
    required this.hostHttpPort,
    required this.relayUrl,
  });

  final String roomId;
  final String pairKey;
  final TrustedPeer hostPeer;
  final String hostAddress;
  final int hostHttpPort;
  final String relayUrl;
}

class _PendingSpake2Handshake {
  const _PendingSpake2Handshake({
    required this.handshakeId,
    required this.sessionRef,
    required this.xScalar,
    required this.wScalar,
    required this.pABytes,
    required this.pBElement,
    required this.pBBytes,
    required this.createdAt,
  });

  final String handshakeId;
  final ActivePairingCode sessionRef;
  final BigInt xScalar;
  final BigInt wScalar;
  final Uint8List pABytes;
  final BigInt pBElement;
  final Uint8List pBBytes;
  final DateTime createdAt;
}

class _Spake2DerivedKeys {
  const _Spake2DerivedKeys({
    required this.transcriptHash,
    required this.joinerConfirmKey,
    required this.hostConfirmKey,
    required this.joinerBoxKey,
    required this.hostBoxKey,
  });

  final Uint8List transcriptHash;
  final SecretKey joinerConfirmKey;
  final SecretKey hostConfirmKey;
  final SecretKey joinerBoxKey;
  final SecretKey hostBoxKey;
}

class QuickPairingHttpResponse {
  const QuickPairingHttpResponse({
    required this.statusCode,
    required this.body,
  });

  final int statusCode;
  final Map<String, dynamic> body;
}

/// RFC 3526 Section 4 (3072-bit safe prime MODP Group 15, `p = 2q + 1`)
/// prime-order-`q` quadratic-residue subgroup parameters for **RFC 9382 SPAKE2**.
///
/// Using the quadratic residue subgroup `QR_p` of a safe prime `p = 2q + 1`:
/// - `g = 4 = 2^2 mod p` generates the cyclic group `G` of exact prime order `q`.
/// - Subgroup membership of any untrusted element `Y` is verified strictly via
///   `1 < Y < p - 1 && Y^q mod p == 1`, eliminating small-subgroup attacks.
/// - `M` and `N` are generated deterministically via Hash-and-Square into `QR_p`
///   (`u = (H(label) mod (p - 3)) + 2`, `elem = u^2 mod p`), guaranteeing
///   provably unknown discrete logarithms `log_g(M)` and `log_g(N)`.
class Spake2Modp3072Group {
  const Spake2Modp3072Group._();

  static const int elementByteLength = 384; // 3072 bits
  static const int scalarByteLength = 384;

  static const String _pHex =
      'FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1'
      '29024E088A67CC74020BBEA63B139B22514A08798E3404DD'
      'EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245'
      'E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED'
      'EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3D'
      'C2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F'
      '83655D23DCA3AD961C62F356208552BB9ED529077096966D'
      '670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B'
      'E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9'
      'DE2BCBF6955817183995497CEA956AE515D2261898FA0510'
      '15728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64'
      'ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7'
      'ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6B'
      'F12FFA06D98A0864D87602733EC86A64521F2B18177B200C'
      'BBE117577A615D6C770988C0BAD946E208E24FA074E5AB31'
      '43DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF';

  static final BigInt p = BigInt.parse(_pHex, radix: 16);
  static final BigInt q = (p - BigInt.one) >> 1;
  static final BigInt g = BigInt.from(4);

  static BigInt? _cachedM;
  static BigInt? _cachedN;

  static Future<(BigInt, BigInt)> loadGenerators(Sha256 sha256) async {
    if (_cachedM != null && _cachedN != null) {
      return (_cachedM!, _cachedN!);
    }
    _cachedM = await _hashAndSquareToSubgroup(
      sha256,
      'FOTA-SPAKE2-M-RFC3526-3072-v1',
    );
    _cachedN = await _hashAndSquareToSubgroup(
      sha256,
      'FOTA-SPAKE2-N-RFC3526-3072-v1',
    );
    return (_cachedM!, _cachedN!);
  }

  static Future<BigInt> _hashAndSquareToSubgroup(
    Sha256 sha256,
    String domainLabel,
  ) async {
    final builder = BytesBuilder(copy: false);
    for (var counter = 0; counter < 16; counter++) {
      final digest = await sha256.hash(utf8.encode('$domainLabel:$counter'));
      builder.add(digest.bytes);
    }
    final raw = bytesToBigInt(builder.toBytes());
    final u = (raw % (p - BigInt.from(3))) + BigInt.two;
    final elem = (u * u) % p;
    if (!isValidNonIdentitySubgroupElement(elem)) {
      throw StateError('Invalid SPAKE2 generator derivation');
    }
    return elem;
  }

  static bool isValidNonIdentitySubgroupElement(BigInt candidate) {
    if (candidate <= BigInt.one || candidate >= p - BigInt.one) {
      return false;
    }
    return candidate.modPow(q, p) == BigInt.one;
  }

  static BigInt bytesToBigInt(List<int> bytes) {
    var result = BigInt.zero;
    for (final b in bytes) {
      result = (result << 8) | BigInt.from(b & 0xff);
    }
    return result;
  }

  static Uint8List bigIntToFixedBytes(BigInt value, int byteLength) {
    if (value.isNegative) {
      throw ArgumentError('Cannot encode negative BigInt');
    }
    final out = Uint8List(byteLength);
    var temp = value;
    final mask = BigInt.from(0xff);
    for (var i = byteLength - 1; i >= 0; i--) {
      out[i] = (temp & mask).toInt();
      temp = temp >> 8;
    }
    if (temp != BigInt.zero) {
      throw ArgumentError('BigInt overflows $byteLength bytes');
    }
    return out;
  }
}

/// WeChat / Doubao-style 8-digit numeric one-step mutual pairing engine
/// powered by **RFC 9382 SPAKE2** over the prime-order subgroup of RFC 3526
/// Group 15 (3072-bit safe prime MODP).
///
/// Security properties:
/// - **True PAKE (RFC 9382 SPAKE2)**: Blinded ephemeral group elements
///   `pA = g^x * M^w` and `pB = g^y * N^w` are uniformly distributed in `G`
///   and prevent offline dictionary verification by passive eavesdroppers,
///   rogue pairing initiators, and rogue LAN responders alike.
/// - **Online rate limiting & session invalidation**: Enforces a 3-strike burn
///   limit, 5-minute TTL with automatic UI expiry notification/rotation, and
///   atomic session identity revalidation at the serialized trust-commit boundary.
/// - **256-bit post-pairing secret**: Mutual `Ed25519` identity signatures bind
///   each peer's public key to the SPAKE2 transcript before enrolling a fresh
///   256-bit `Random.secure()` `pairKey` exclusively between the two peers.
class QuickPairingService {
  QuickPairingService({
    required this.cipher,
    this.codeTtl = ProtocolConstants.pairingCodeTtl,
    this.maxFailures = ProtocolConstants.maxPairingCodeFailures,
    this.maxPendingHandshakes = 8,
    this.handshakeTtl = const Duration(seconds: 12),
    this.httpTimeout = const Duration(seconds: 6),
    this.shouldAutoRefreshOnExpiry,
    this.onSessionChanged,
    Random? secureRandom,
  }) : _rng = secureRandom ?? Random.secure();

  final PayloadCipher cipher;
  final Duration codeTtl;
  final int maxFailures;
  final int maxPendingHandshakes;
  final Duration handshakeTtl;
  final Duration httpTimeout;
  final bool Function()? shouldAutoRefreshOnExpiry;
  final void Function()? onSessionChanged;

  final Random _rng;
  final Ed25519 _ed25519 = Ed25519();
  final AesGcm _aesGcm = AesGcm.with256bits();
  final Hmac _hmacSha256 = Hmac.sha256();
  final Hkdf _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final Sha256 _sha256 = Sha256();

  ActivePairingCode? _activeSession;
  Timer? _expiryTimer;
  bool _autoRefreshSuspended = false;
  int _nextSessionId = 0;
  bool _disposed = false;
  final Map<String, _PendingSpake2Handshake> _pendingHandshakes = {};
  Future<void> _commitQueue = Future<void>.value();

  static final RegExp _eightDigits = RegExp(r'^\d{8}$');

  static String? normalizeCode(String raw) {
    final compact = raw.replaceAll(RegExp(r'[\s\-]'), '');
    if (!_eightDigits.hasMatch(compact)) return null;
    return compact;
  }

  static String formatCodeForDisplay(String code) {
    final norm = normalizeCode(code) ?? code;
    if (norm.length != 8) return norm;
    return '${norm.substring(0, 4)} ${norm.substring(4)}';
  }

  ActivePairingCode? get activeSession {
    final session = _activeSession;
    if (session == null) return null;
    if (!session.isValidAt(DateTime.now(), maxFailures: maxFailures)) {
      return null;
    }
    return session;
  }

  bool get hasActiveSession => activeSession != null;
  bool get hasExpiryTimer => _expiryTimer != null;

  void suspendAutoRefresh() {
    _autoRefreshSuspended = true;
    _expiryTimer?.cancel();
    _expiryTimer = null;
  }

  void resumeAutoRefresh() {
    if (!_autoRefreshSuspended) return;
    _autoRefreshSuspended = false;
    if (_disposed) return;
    final session = _activeSession;
    if (session != null) {
      final now = DateTime.now();
      if (session.isValidAt(now, maxFailures: maxFailures)) {
        _expiryTimer?.cancel();
        _expiryTimer = Timer(
          session.remainingAt(now),
          () => _handleSessionExpired(session),
        );
      } else {
        _handleSessionExpired(session);
      }
    } else if (shouldAutoRefreshOnExpiry?.call() ?? false) {
      unawaited(refreshCode());
    }
  }

  Future<ActivePairingCode> ensureActiveCode() async {
    final current = activeSession;
    if (current != null) return current;
    return refreshCode();
  }

  Future<ActivePairingCode> refreshCode() async {
    _invalidateCurrentSession(notify: false);
    final value = _rng.nextInt(100000000);
    final code = value.toString().padLeft(8, '0');
    final now = DateTime.now();
    final session = ActivePairingCode(
      sessionId: ++_nextSessionId,
      code: code,
      createdAt: now,
      expiresAt: now.add(codeTtl),
    );
    _activeSession = session;
    if (!_disposed && !_autoRefreshSuspended) {
      _expiryTimer = Timer(codeTtl, () => _handleSessionExpired(session));
    }
    onSessionChanged?.call();
    return session;
  }

  void _handleSessionExpired(ActivePairingCode expiredSession) {
    if (_disposed || !identical(_activeSession, expiredSession)) {
      return;
    }
    expiredSession.burned = true;
    _activeSession = null;
    _expiryTimer = null;
    _pendingHandshakes.clear();
    if (!_autoRefreshSuspended && (shouldAutoRefreshOnExpiry?.call() ?? false)) {
      unawaited(refreshCode());
    } else {
      onSessionChanged?.call();
    }
  }

  void _invalidateCurrentSession({required bool notify}) {
    _expiryTimer?.cancel();
    _expiryTimer = null;
    final prev = _activeSession;
    if (prev != null) {
      prev.burned = true;
      _activeSession = null;
    }
    _pendingHandshakes.clear();
    if (notify && prev != null && !_disposed) {
      onSessionChanged?.call();
    }
  }

  void clearSession() {
    _invalidateCurrentSession(notify: true);
  }

  void dispose() {
    _disposed = true;
    _invalidateCurrentSession(notify: false);
  }

  Uint8List _randomBytes(int length) =>
      Uint8List.fromList(List<int>.generate(length, (_) => _rng.nextInt(256)));

  BigInt _sampleUniformScalar() {
    // 400 random bytes (3200 bits) reduced mod (q - 1) gives < 2^-129 bias.
    final raw = Spake2Modp3072Group.bytesToBigInt(_randomBytes(400));
    return (raw % (Spake2Modp3072Group.q - BigInt.one)) + BigInt.one;
  }

  Future<BigInt> _derivePasswordScalar(String normalizedCode) async {
    final pbkdf2 = Pbkdf2(
      macAlgorithm: _hmacSha256,
      iterations: 10000,
      bits: 512,
    );
    final key = await pbkdf2.deriveKeyFromPassword(
      password: normalizedCode,
      nonce: utf8.encode('FOTA-SPAKE2-MODP3072-PW-v2'),
    );
    final raw = Spake2Modp3072Group.bytesToBigInt(await key.extractBytes());
    return (raw % (Spake2Modp3072Group.q - BigInt.one)) + BigInt.one;
  }

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  void _sweepExpiredHandshakes(DateTime now) {
    final expiredIds = <String>[];
    _pendingHandshakes.forEach((id, hs) {
      if (now.difference(hs.createdAt) > handshakeTtl ||
          !hs.sessionRef.isValidAt(now, maxFailures: maxFailures)) {
        expiredIds.add(id);
      }
    });
    for (final id in expiredIds) {
      _pendingHandshakes.remove(id);
    }
  }

  Future<_Spake2DerivedKeys> _deriveSpake2Keys({
    required String handshakeId,
    required Uint8List pABytes,
    required Uint8List pBBytes,
    required BigInt sharedElementZ,
    required BigInt wScalar,
  }) async {
    if (sharedElementZ <= BigInt.one ||
        sharedElementZ >= Spake2Modp3072Group.p - BigInt.one) {
      throw const CipherAuthenticationException(
        'Invalid SPAKE2 shared group element',
      );
    }
    final zBytes = Spake2Modp3072Group.bigIntToFixedBytes(
      sharedElementZ,
      Spake2Modp3072Group.elementByteLength,
    );
    final wBytes = Spake2Modp3072Group.bigIntToFixedBytes(
      wScalar,
      Spake2Modp3072Group.scalarByteLength,
    );

    // Canonical RFC 9382 SPAKE2 transcript binding roles, handshakeId, pA, pB, Z, and w:
    final tt = encodeLengthPrefixed([
      'FOTA-SPAKE2-RFC9382-MODP3072-v1',
      ProtocolConstants.protocolVersion,
      handshakeId,
      'host',
      'joiner',
      pABytes,
      pBBytes,
      zBytes,
      wBytes,
    ]);
    final transcriptHash = Uint8List.fromList((await _sha256.hash(tt)).bytes);

    final joinerConfirmKey = await _hkdf.deriveKey(
      secretKey: SecretKey(transcriptHash),
      nonce: utf8.encode('FOTA-SPAKE2-SALT-v1'),
      info: utf8.encode('fota-spake2-confirm-joiner'),
    );
    final hostConfirmKey = await _hkdf.deriveKey(
      secretKey: SecretKey(transcriptHash),
      nonce: utf8.encode('FOTA-SPAKE2-SALT-v1'),
      info: utf8.encode('fota-spake2-confirm-host'),
    );
    final joinerBoxKey = await _hkdf.deriveKey(
      secretKey: SecretKey(transcriptHash),
      nonce: utf8.encode('FOTA-SPAKE2-SALT-v1'),
      info: utf8.encode('fota-spake2-box-joiner'),
    );
    final hostBoxKey = await _hkdf.deriveKey(
      secretKey: SecretKey(transcriptHash),
      nonce: utf8.encode('FOTA-SPAKE2-SALT-v1'),
      info: utf8.encode('fota-spake2-box-host'),
    );

    return _Spake2DerivedKeys(
      transcriptHash: transcriptHash,
      joinerConfirmKey: joinerConfirmKey,
      hostConfirmKey: hostConfirmKey,
      joinerBoxKey: joinerBoxKey,
      hostBoxKey: hostBoxKey,
    );
  }

  Future<EncryptedEnvelope> _sealJson({
    required Map<String, dynamic> payload,
    required SecretKey key,
    required Uint8List aad,
  }) async {
    final nonce = _randomBytes(12);
    final box = await _aesGcm.encrypt(
      utf8.encode(jsonEncode(payload)),
      secretKey: key,
      nonce: nonce,
      aad: aad,
    );
    return EncryptedEnvelope(
      nonce: base64Encode(box.nonce),
      ciphertext: base64Encode(box.cipherText),
      mac: base64Encode(box.mac.bytes),
    );
  }

  Future<Map<String, dynamic>> _openJson({
    required EncryptedEnvelope envelope,
    required SecretKey key,
    required Uint8List aad,
  }) async {
    final nonce = base64Decode(envelope.nonce);
    final cipherText = base64Decode(envelope.ciphertext);
    final macBytes = base64Decode(envelope.mac);
    if (nonce.length != 12 || macBytes.length != 16) {
      throw const CipherAuthenticationException('Invalid pairing AEAD parameters');
    }
    final clear = await _aesGcm.decrypt(
      SecretBox(cipherText, nonce: nonce, mac: Mac(macBytes)),
      secretKey: key,
      aad: aad,
    );
    final decoded = jsonDecode(utf8.decode(clear));
    if (decoded is! Map<String, dynamic>) {
      throw const CipherAuthenticationException('Malformed pairing box JSON');
    }
    return decoded;
  }

  Future<String> _signEd25519(String signingSeed, Uint8List message) async {
    final seedBytes = AppSettings.decodeBase64UrlUnpadded(signingSeed);
    final kp = await _ed25519.newKeyPairFromSeed(seedBytes);
    final sig = await _ed25519.sign(message, keyPair: kp);
    return base64UrlEncode(sig.bytes).replaceAll('=', '');
  }

  Future<void> _verifyEd25519({
    required String publicKey,
    required String signature,
    required Uint8List message,
  }) async {
    if (!AppSettings.isValidSecret256(publicKey)) {
      throw const CipherAuthenticationException('Invalid Ed25519 public key');
    }
    final pubBytes = AppSettings.decodeBase64UrlUnpadded(publicKey);
    final sigBytes = AppSettings.decodeBase64UrlUnpadded(signature);
    if (sigBytes.length != 64) {
      throw const CipherAuthenticationException('Invalid Ed25519 signature length');
    }
    final ok = await _ed25519.verify(
      message,
      signature: Signature(
        sigBytes,
        publicKey: SimplePublicKey(pubBytes, type: KeyPairType.ed25519),
      ),
    );
    if (!ok) {
      throw const CipherAuthenticationException('Ed25519 identity signature invalid');
    }
  }

  /// Host handler for `POST /api/v1/pair/init` (SPAKE2 Round 1: `pB -> pA`).
  Future<QuickPairingHttpResponse> handlePairInit(
    Map<String, dynamic> requestJson,
  ) async {
    final now = DateTime.now();
    final session = _activeSession;
    if (_disposed ||
        session == null ||
        !session.isValidAt(now, maxFailures: maxFailures)) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.forbidden,
        body: {'status': 'no_active_code'},
      );
    }

    if (requestJson['protocolVersion'] != ProtocolConstants.protocolVersion) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.badRequest,
        body: {'status': 'unsupported_version'},
      );
    }

    final pBRaw = requestJson['pB'];
    if (pBRaw is! String) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.badRequest,
        body: {'status': 'invalid_request'},
      );
    }

    final Uint8List pBBytes;
    try {
      pBBytes = AppSettings.decodeBase64UrlUnpadded(pBRaw);
    } catch (_) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.badRequest,
        body: {'status': 'invalid_encoding'},
      );
    }
    if (pBBytes.length != Spake2Modp3072Group.elementByteLength) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.badRequest,
        body: {'status': 'invalid_element_length'},
      );
    }

    final pBElement = Spake2Modp3072Group.bytesToBigInt(pBBytes);
    if (!Spake2Modp3072Group.isValidNonIdentitySubgroupElement(pBElement)) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.badRequest,
        body: {'status': 'invalid_group_element'},
      );
    }

    _sweepExpiredHandshakes(now);
    if (_pendingHandshakes.length >= maxPendingHandshakes) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.serviceUnavailable,
        body: {'status': 'busy'},
      );
    }

    final (mGen, _) = await Spake2Modp3072Group.loadGenerators(_sha256);
    final wScalar = await _derivePasswordScalar(session.code);

    // Re-check session validity after async generator/scalar derivation:
    final afterDeriveNow = DateTime.now();
    if (_disposed ||
        !identical(_activeSession, session) ||
        !session.isValidAt(afterDeriveNow, maxFailures: maxFailures)) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.forbidden,
        body: {'status': 'no_active_code'},
      );
    }

    final xScalar = _sampleUniformScalar();
    final pVal = Spake2Modp3072Group.p;
    final gx = Spake2Modp3072Group.g.modPow(xScalar, pVal);
    final mw = mGen.modPow(wScalar, pVal);
    final pAElement = (gx * mw) % pVal;
    final pABytes = Spake2Modp3072Group.bigIntToFixedBytes(
      pAElement,
      Spake2Modp3072Group.elementByteLength,
    );
    final handshakeId = AppSettings.generateUuidV4();

    _pendingHandshakes[handshakeId] = _PendingSpake2Handshake(
      handshakeId: handshakeId,
      sessionRef: session,
      xScalar: xScalar,
      wScalar: wScalar,
      pABytes: pABytes,
      pBElement: pBElement,
      pBBytes: pBBytes,
      createdAt: afterDeriveNow,
    );

    return QuickPairingHttpResponse(
      statusCode: HttpStatus.ok,
      body: {
        'protocolVersion': ProtocolConstants.protocolVersion,
        'status': 'ok',
        'handshakeId': handshakeId,
        'pA': base64UrlEncode(pABytes).replaceAll('=', ''),
      },
    );
  }

  /// Host handler for `POST /api/v1/pair/finish` (SPAKE2 Round 2 confirmation & mutual Ed25519).
  Future<QuickPairingHttpResponse> handlePairFinish({
    required Map<String, dynamic> requestJson,
    required AppSettings Function() readHostSettings,
    required int? Function() readHostHttpPort,
    required Future<void> Function(HostPairingCommit commit) onCommitHostPairing,
    String? remoteAddress,
  }) {
    final completer = Completer<QuickPairingHttpResponse>();
    _commitQueue = _commitQueue.then((_) async {
      try {
        final res = await _handlePairFinishLocked(
          requestJson: requestJson,
          readHostSettings: readHostSettings,
          readHostHttpPort: readHostHttpPort,
          onCommitHostPairing: onCommitHostPairing,
          remoteAddress: remoteAddress,
        );
        completer.complete(res);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<QuickPairingHttpResponse> _handlePairFinishLocked({
    required Map<String, dynamic> requestJson,
    required AppSettings Function() readHostSettings,
    required int? Function() readHostHttpPort,
    required Future<void> Function(HostPairingCommit commit) onCommitHostPairing,
    String? remoteAddress,
  }) async {
    final now = DateTime.now();
    _sweepExpiredHandshakes(now);

    if (requestJson['protocolVersion'] != ProtocolConstants.protocolVersion) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.badRequest,
        body: {'status': 'unsupported_version'},
      );
    }

    final handshakeId = requestJson['handshakeId'];
    final confirmRaw = requestJson['confirmB'];
    final envRaw = requestJson['envelope'];
    if (handshakeId is! String ||
        confirmRaw is! String ||
        envRaw is! Map<String, dynamic>) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.badRequest,
        body: {'status': 'invalid_request'},
      );
    }

    final pending = _pendingHandshakes.remove(handshakeId);
    final session = _activeSession;
    if (_disposed ||
        pending == null ||
        session == null ||
        !identical(pending.sessionRef, session) ||
        !session.isValidAt(now, maxFailures: maxFailures)) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.forbidden,
        body: {'status': 'handshake_expired'},
      );
    }

    final EncryptedEnvelope joinerEnv;
    final Uint8List receivedConfirmBytes;
    try {
      joinerEnv = EncryptedEnvelope.fromJson(envRaw);
      receivedConfirmBytes = AppSettings.decodeBase64UrlUnpadded(confirmRaw);
    } catch (_) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.badRequest,
        body: {'status': 'malformed_envelope'},
      );
    }

    final _Spake2DerivedKeys keys;
    try {
      final (_, nGen) = await Spake2Modp3072Group.loadGenerators(_sha256);
      final pVal = Spake2Modp3072Group.p;
      final nwInv = nGen.modPow(pending.wScalar, pVal).modInverse(pVal);
      final unblindedB = (pending.pBElement * nwInv) % pVal;
      final zElem = unblindedB.modPow(pending.xScalar, pVal);
      keys = await _deriveSpake2Keys(
        handshakeId: handshakeId,
        pABytes: pending.pABytes,
        pBBytes: pending.pBBytes,
        sharedElementZ: zElem,
        wScalar: pending.wScalar,
      );
    } catch (_) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.forbidden,
        body: {'status': 'key_exchange_failed'},
      );
    }

    // Re-check session before evaluating strike counter in case it was refreshed/expired:
    if (_disposed ||
        !identical(_activeSession, session) ||
        !session.isValidAt(DateTime.now(), maxFailures: maxFailures)) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.forbidden,
        body: {'status': 'session_invalidated'},
      );
    }

    final expectedConfirmB = await _hmacSha256.calculateMac(
      encodeLengthPrefixed([
        'FOTA-SPAKE2-CONFIRM-B-v2',
        keys.transcriptHash,
        joinerEnv.nonce,
        joinerEnv.ciphertext,
        joinerEnv.mac,
      ]),
      secretKey: keys.joinerConfirmKey,
    );

    if (!_constantTimeEquals(expectedConfirmB.bytes, receivedConfirmBytes)) {
      session.failedAttempts++;
      if (session.failedAttempts >= maxFailures) {
        _invalidateCurrentSession(notify: true);
      } else {
        onSessionChanged?.call();
      }
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.forbidden,
        body: {'status': 'invalid_code'},
      );
    }

    final Map<String, dynamic> joinerData;
    try {
      joinerData = await _openJson(
        envelope: joinerEnv,
        key: keys.joinerBoxKey,
        aad: keys.transcriptHash,
      );
    } catch (_) {
      session.failedAttempts++;
      if (session.failedAttempts >= maxFailures) {
        _invalidateCurrentSession(notify: true);
      } else {
        onSessionChanged?.call();
      }
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.forbidden,
        body: {'status': 'decrypt_failed'},
      );
    }

    final hostSettings = readHostSettings();
    final joinerId = joinerData['deviceId'];
    final joinerPub = joinerData['publicKey'];
    final joinerName = joinerData['displayName'];
    final joinerPlatformWire = joinerData['platform'] as String?;
    final joinerIdSig = joinerData['idSig'];
    final rawHttpPort = joinerData['httpPort'];
    final joinerHttpPort =
        (rawHttpPort is int && rawHttpPort > 0 && rawHttpPort <= 65535)
            ? rawHttpPort
            : null;

    if (joinerId is! String ||
        !AppSettings.isValidIdentifier(joinerId) ||
        joinerId == hostSettings.deviceId ||
        joinerPub is! String ||
        !AppSettings.isValidSecret256(joinerPub) ||
        joinerName is! String ||
        !AppSettings.isValidDisplayName(joinerName) ||
        joinerIdSig is! String) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.badRequest,
        body: {'status': 'invalid_peer_identity'},
      );
    }

    final joinerPlatform = DevicePlatform.fromWire(joinerPlatformWire);
    try {
      await _verifyEd25519(
        publicKey: joinerPub,
        signature: joinerIdSig,
        message: encodeLengthPrefixed([
          'FOTA-SPAKE2-JOINER-ID-v2',
          keys.transcriptHash,
          joinerId,
          joinerPub,
          joinerName.trim(),
          joinerPlatform.wireName,
        ]),
      );
    } catch (_) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.forbidden,
        body: {'status': 'invalid_identity_signature'},
      );
    }

    // Multi-device room preservation:
    // 1. If host already has paired devices, reuse host's (roomId, pairKey).
    // 2. Else if joiner already has paired devices and proposed its valid
    //    (existingRoomId, existingPairKey) inside the SPAKE2-authenticated
    //    envelope, adopt joiner's room so joiner's earlier peers stay connected!
    // 3. Otherwise (both devices fresh), generate fresh 256-bit credentials.
    final hostCanReuseRoom = hostSettings.trustedPeers.isNotEmpty &&
        AppSettings.isValidIdentifier(hostSettings.roomId) &&
        AppSettings.isValidSecret256(hostSettings.pairKey);
    final rawJoinerRoomId = joinerData['existingRoomId'];
    final rawJoinerPairKey = joinerData['existingPairKey'];
    final joinerCanReuseRoom = rawJoinerRoomId is String &&
        AppSettings.isValidIdentifier(rawJoinerRoomId) &&
        rawJoinerPairKey is String &&
        AppSettings.isValidSecret256(rawJoinerPairKey);

    final String targetRoomId;
    final String targetPairKey;
    final bool canReuseRoom = hostCanReuseRoom;
    if (hostCanReuseRoom) {
      targetRoomId = hostSettings.roomId;
      targetPairKey = hostSettings.pairKey;
    } else if (joinerCanReuseRoom) {
      targetRoomId = rawJoinerRoomId;
      targetPairKey = rawJoinerPairKey;
    } else {
      targetRoomId = AppSettings.generateRoomId();
      targetPairKey = AppSettings.generatePairKey();
    }

    final joinerPeer = TrustedPeer(
      deviceId: joinerId,
      publicKey: joinerPub,
      displayName: joinerName.trim(),
      platform: joinerPlatform,
    );

    final hostPub =
        await cipher.derivePublicKey(hostSettings.deviceSigningSeed);
    final hostPlatform = PlatformAdapter.currentPlatform;
    final hostIdSig = await _signEd25519(
      hostSettings.deviceSigningSeed,
      encodeLengthPrefixed([
        'FOTA-SPAKE2-HOST-ID-v2',
        keys.transcriptHash,
        targetRoomId,
        targetPairKey,
        hostSettings.deviceId,
        hostPub,
        hostSettings.deviceName.trim(),
        hostPlatform.wireName,
      ]),
    );

    // Revalidate active session identity & freshness right at the trust-commit
    // boundary so refreshing/clearing/expiring the code mid-flight cancels commit!
    final commitNow = DateTime.now();
    if (_disposed ||
        !identical(_activeSession, session) ||
        !session.isValidAt(commitNow, maxFailures: maxFailures)) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.forbidden,
        body: {'status': 'session_invalidated'},
      );
    }

    try {
      await onCommitHostPairing(
        HostPairingCommit(
          sessionId: session.sessionId,
          roomId: targetRoomId,
          pairKey: targetPairKey,
          joinerPeer: joinerPeer,
          reusedExistingRoom: canReuseRoom,
          remoteAddress: remoteAddress,
          remoteHttpPort: joinerHttpPort,
        ),
      );
    } catch (_) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.forbidden,
        body: {'status': 'commit_rejected'},
      );
    }

    // Consume single-use code after commit succeeds:
    if (identical(_activeSession, session)) {
      _invalidateCurrentSession(notify: true);
    } else {
      session.burned = true;
    }

    final hostEnv = await _sealJson(
      payload: {
        'roomId': targetRoomId,
        'pairKey': targetPairKey,
        'deviceId': hostSettings.deviceId,
        'publicKey': hostPub,
        'displayName': hostSettings.deviceName.trim(),
        'platform': hostPlatform.wireName,
        'httpPort': readHostHttpPort() ?? hostSettings.httpPort,
        'relayUrl': hostSettings.relayUrl,
        'idSig': hostIdSig,
      },
      key: keys.hostBoxKey,
      aad: keys.transcriptHash,
    );
    final confirmA = await _hmacSha256.calculateMac(
      encodeLengthPrefixed([
        'FOTA-SPAKE2-CONFIRM-A-v2',
        keys.transcriptHash,
        hostEnv.nonce,
        hostEnv.ciphertext,
        hostEnv.mac,
      ]),
      secretKey: keys.hostConfirmKey,
    );

    return QuickPairingHttpResponse(
      statusCode: HttpStatus.ok,
      body: {
        'protocolVersion': ProtocolConstants.protocolVersion,
        'status': 'paired',
        'confirmA': base64UrlEncode(confirmA.bytes).replaceAll('=', ''),
        'envelope': hostEnv.toJson(),
      },
    );
  }

  /// Joiner entry point: executes the 2-round SPAKE2 handshake against candidate LAN hosts.
  Future<QuickPairingOutcome> executeJoinerHandshake({
    required String normalizedCode,
    required List<PairingRendezvousTarget> candidates,
    required AppSettings joinerSettings,
    required int? joinerBoundHttpPort,
  }) async {
    final filtered = candidates
        .where((c) => c.deviceId != joinerSettings.deviceId)
        .toList(growable: false);
    if (filtered.isEmpty) {
      throw const FormatException(
        '未在同一网络找到待配对设备，请确认两台设备均已打开配对码并连接同一 Wi‑Fi / 热点',
      );
    }

    final wScalar = await _derivePasswordScalar(normalizedCode);
    final (mGen, nGen) = await Spake2Modp3072Group.loadGenerators(_sha256);

    FormatException? lastError;
    for (final candidate in filtered) {
      try {
        return await _executeAgainstSingleCandidate(
          wScalar: wScalar,
          mGen: mGen,
          nGen: nGen,
          candidate: candidate,
          joinerSettings: joinerSettings,
          joinerBoundHttpPort: joinerBoundHttpPort,
        );
      } on FormatException catch (e) {
        lastError = e;
      } catch (_) {
        lastError ??= const FormatException('连接对端设备配对服务失败，请检查防火墙或网络连接');
      }
    }

    throw lastError ??
        const FormatException('配对失败，请确认配对码输入正确且未过期');
  }

  Future<QuickPairingOutcome> _executeAgainstSingleCandidate({
    required BigInt wScalar,
    required BigInt mGen,
    required BigInt nGen,
    required PairingRendezvousTarget candidate,
    required AppSettings joinerSettings,
    required int? joinerBoundHttpPort,
  }) async {
    final client = HttpClient()
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = httpTimeout;
    try {
      final pVal = Spake2Modp3072Group.p;
      final yScalar = _sampleUniformScalar();
      final gy = Spake2Modp3072Group.g.modPow(yScalar, pVal);
      final nw = nGen.modPow(wScalar, pVal);
      final pBElement = (gy * nw) % pVal;
      final pBBytes = Spake2Modp3072Group.bigIntToFixedBytes(
        pBElement,
        Spake2Modp3072Group.elementByteLength,
      );

      final initResp = await _postJson(
        client: client,
        host: candidate.host,
        port: candidate.httpPort,
        path: '/api/v1/pair/init',
        payload: {
          'protocolVersion': ProtocolConstants.protocolVersion,
          'pB': base64UrlEncode(pBBytes).replaceAll('=', ''),
        },
      );

      if (initResp.statusCode != HttpStatus.ok ||
          initResp.body['status'] != 'ok') {
        throw const FormatException('配对码无效或已过期，请核对对方屏幕上的 8 位数字');
      }

      final handshakeId = initResp.body['handshakeId'];
      final pARaw = initResp.body['pA'];
      if (handshakeId is! String || pARaw is! String) {
        throw const FormatException('对端配对握手响应格式异常');
      }

      final pABytes = AppSettings.decodeBase64UrlUnpadded(pARaw);
      if (pABytes.length != Spake2Modp3072Group.elementByteLength) {
        throw const FormatException('对端密钥交换参数长度无效');
      }
      final pAElement = Spake2Modp3072Group.bytesToBigInt(pABytes);
      if (!Spake2Modp3072Group.isValidNonIdentitySubgroupElement(pAElement)) {
        throw const FormatException('对端密钥交换群元素不合法');
      }

      final mwInv = mGen.modPow(wScalar, pVal).modInverse(pVal);
      final unblindedA = (pAElement * mwInv) % pVal;
      final zElem = unblindedA.modPow(yScalar, pVal);

      final keys = await _deriveSpake2Keys(
        handshakeId: handshakeId,
        pABytes: pABytes,
        pBBytes: pBBytes,
        sharedElementZ: zElem,
        wScalar: wScalar,
      );

      final joinerPub =
          await cipher.derivePublicKey(joinerSettings.deviceSigningSeed);
      final joinerPlatform = PlatformAdapter.currentPlatform;
      final joinerName = joinerSettings.deviceName.trim();
      final joinerIdSig = await _signEd25519(
        joinerSettings.deviceSigningSeed,
        encodeLengthPrefixed([
          'FOTA-SPAKE2-JOINER-ID-v2',
          keys.transcriptHash,
          joinerSettings.deviceId,
          joinerPub,
          joinerName,
          joinerPlatform.wireName,
        ]),
      );

      final joinerHasExistingRoom = joinerSettings.trustedPeers.isNotEmpty &&
          AppSettings.isValidIdentifier(joinerSettings.roomId) &&
          AppSettings.isValidSecret256(joinerSettings.pairKey);
      final joinerEnv = await _sealJson(
        payload: {
          'deviceId': joinerSettings.deviceId,
          'publicKey': joinerPub,
          'displayName': joinerName,
          'platform': joinerPlatform.wireName,
          'httpPort': joinerBoundHttpPort ?? joinerSettings.httpPort,
          'idSig': joinerIdSig,
          if (joinerHasExistingRoom) 'existingRoomId': joinerSettings.roomId,
          if (joinerHasExistingRoom) 'existingPairKey': joinerSettings.pairKey,
        },
        key: keys.joinerBoxKey,
        aad: keys.transcriptHash,
      );

      final confirmB = await _hmacSha256.calculateMac(
        encodeLengthPrefixed([
          'FOTA-SPAKE2-CONFIRM-B-v2',
          keys.transcriptHash,
          joinerEnv.nonce,
          joinerEnv.ciphertext,
          joinerEnv.mac,
        ]),
        secretKey: keys.joinerConfirmKey,
      );

      final finishResp = await _postJson(
        client: client,
        host: candidate.host,
        port: candidate.httpPort,
        path: '/api/v1/pair/finish',
        payload: {
          'protocolVersion': ProtocolConstants.protocolVersion,
          'handshakeId': handshakeId,
          'confirmB': base64UrlEncode(confirmB.bytes).replaceAll('=', ''),
          'envelope': joinerEnv.toJson(),
        },
      );

      if (finishResp.statusCode != HttpStatus.ok ||
          finishResp.body['status'] != 'paired') {
        throw const FormatException('配对验证未通过，请确认 8 位配对码输入无误');
      }

      final confirmARaw = finishResp.body['confirmA'];
      final hostEnvRaw = finishResp.body['envelope'];
      if (confirmARaw is! String || hostEnvRaw is! Map<String, dynamic>) {
        throw const FormatException('对端配对确认数据缺失');
      }

      final hostEnv = EncryptedEnvelope.fromJson(hostEnvRaw);
      final receivedConfirmA = AppSettings.decodeBase64UrlUnpadded(confirmARaw);
      final expectedConfirmA = await _hmacSha256.calculateMac(
        encodeLengthPrefixed([
          'FOTA-SPAKE2-CONFIRM-A-v2',
          keys.transcriptHash,
          hostEnv.nonce,
          hostEnv.ciphertext,
          hostEnv.mac,
        ]),
        secretKey: keys.hostConfirmKey,
      );
      if (!_constantTimeEquals(expectedConfirmA.bytes, receivedConfirmA)) {
        throw const CipherAuthenticationException('Host SPAKE2 confirmA mismatch');
      }

      final hostData = await _openJson(
        envelope: hostEnv,
        key: keys.hostBoxKey,
        aad: keys.transcriptHash,
      );

      final roomId = hostData['roomId'];
      final pairKey = hostData['pairKey'];
      final hostId = hostData['deviceId'];
      final hostPub = hostData['publicKey'];
      final hostName = hostData['displayName'];
      final hostPlatformWire = hostData['platform'] as String?;
      final hostIdSig = hostData['idSig'];
      final rawHostPort = hostData['httpPort'];
      final rawRelayUrl = (hostData['relayUrl'] as String?)?.trim() ?? '';

      if (roomId is! String ||
          !AppSettings.isValidIdentifier(roomId) ||
          pairKey is! String ||
          !AppSettings.isValidSecret256(pairKey) ||
          hostId is! String ||
          !AppSettings.isValidIdentifier(hostId) ||
          hostId == joinerSettings.deviceId ||
          hostPub is! String ||
          !AppSettings.isValidSecret256(hostPub) ||
          hostName is! String ||
          !AppSettings.isValidDisplayName(hostName) ||
          hostIdSig is! String) {
        throw const FormatException('对端返回的配对凭据不合法');
      }

      final hostPlatform = DevicePlatform.fromWire(hostPlatformWire);
      await _verifyEd25519(
        publicKey: hostPub,
        signature: hostIdSig,
        message: encodeLengthPrefixed([
          'FOTA-SPAKE2-HOST-ID-v2',
          keys.transcriptHash,
          roomId,
          pairKey,
          hostId,
          hostPub,
          hostName.trim(),
          hostPlatform.wireName,
        ]),
      );

      final safeRelay = (rawRelayUrl.isNotEmpty &&
              AppSettings.validateRelayUrl(rawRelayUrl).isValid)
          ? rawRelayUrl
          : '';
      final resolvedHostPort =
          (rawHostPort is int && rawHostPort > 0 && rawHostPort <= 65535)
              ? rawHostPort
              : candidate.httpPort;

      return QuickPairingOutcome(
        roomId: roomId,
        pairKey: pairKey,
        hostPeer: TrustedPeer(
          deviceId: hostId,
          publicKey: hostPub,
          displayName: hostName.trim(),
          platform: hostPlatform,
        ),
        hostAddress: candidate.host,
        hostHttpPort: resolvedHostPort,
        relayUrl: safeRelay,
      );
    } on CipherAuthenticationException {
      throw const FormatException('配对加密验证失败，请刷新配对码后重试');
    } finally {
      client.close(force: true);
    }
  }

  Future<QuickPairingHttpResponse> _postJson({
    required HttpClient client,
    required String host,
    required int port,
    required String path,
    required Map<String, dynamic> payload,
  }) async {
    final uri = Uri(scheme: 'http', host: host, port: port, path: path);
    final req = await client.postUrl(uri).timeout(httpTimeout);
    req.followRedirects = false;
    req.maxRedirects = 0;
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode(payload));
    final resp = await req.close().timeout(httpTimeout);

    final chunks = <int>[];
    await for (final chunk in resp.timeout(httpTimeout)) {
      if (chunks.length + chunk.length > 65536) {
        throw const FormatException('Pairing HTTP response exceeded 64 KiB');
      }
      chunks.addAll(chunk);
    }
    if (chunks.isEmpty) {
      return QuickPairingHttpResponse(
        statusCode: resp.statusCode,
        body: const {'status': 'empty_response'},
      );
    }
    try {
      final decoded = jsonDecode(utf8.decode(chunks));
      if (decoded is Map<String, dynamic>) {
        return QuickPairingHttpResponse(
          statusCode: resp.statusCode,
          body: decoded,
        );
      }
    } catch (_) {}
    return QuickPairingHttpResponse(
      statusCode: resp.statusCode,
      body: const {'status': 'invalid_response'},
    );
  }
}
