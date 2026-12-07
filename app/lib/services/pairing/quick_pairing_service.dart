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
    required this.code,
    required this.createdAt,
    required this.expiresAt,
  });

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
    required this.roomId,
    required this.pairKey,
    required this.joinerPeer,
    required this.remoteAddress,
    required this.remoteHttpPort,
  });

  final String roomId;
  final String pairKey;
  final TrustedPeer joinerPeer;
  final String? remoteAddress;
  final int? remoteHttpPort;
}

class QuickPairingOutcome {
  const QuickPairingOutcome({
    required this.roomId,
    required this.pairKey,
    required this.hostPeer,
    required this.groupPeers,
    required this.hostAddress,
    required this.hostHttpPort,
    required this.relayUrl,
  });

  final String roomId;
  final String pairKey;
  final TrustedPeer hostPeer;
  final List<TrustedPeer> groupPeers;
  final String hostAddress;
  final int hostHttpPort;
  final String relayUrl;
}

class _PendingPairHandshake {
  const _PendingPairHandshake({
    required this.handshakeId,
    required this.codeSnapshot,
    required this.hostKeyPair,
    required this.pkABytes,
    required this.pkBBytes,
    required this.nonceABytes,
    required this.nonceBBytes,
    required this.createdAt,
  });

  final String handshakeId;
  final String codeSnapshot;
  final SimpleKeyPair hostKeyPair;
  final Uint8List pkABytes;
  final Uint8List pkBBytes;
  final Uint8List nonceABytes;
  final Uint8List nonceBBytes;
  final DateTime createdAt;
}

class _DerivedHandshakeKeys {
  const _DerivedHandshakeKeys({
    required this.ctxBytes,
    required this.joinerConfirmKey,
    required this.joinerBoxKey,
    required this.hostBoxKey,
  });

  final Uint8List ctxBytes;
  final SecretKey joinerConfirmKey;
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

/// WeChat / Doubao-style 8-digit numeric one-step mutual pairing engine.
///
/// Security properties:
/// - **Never** derives the long-term `pairKey` from the 8-digit code.
/// - Zero bits of the 8-digit code are sent or hashed during UDP discovery or
///   Round-1 `pair/init`; both peers commit to ephemeral `X25519` public keys
///   and random `128-bit` nonces before any code-derived key is evaluated.
/// - Combines `X25519` ECDH with `PBKDF2-HMAC-SHA256` (`60,000` iterations,
///   salted with `nonceA || nonceB`) and enforces a 3-strike burn limit so
///   neither passive observers nor active MITMs can recover or brute-force `code`.
/// - Both peers prove possession of their `Ed25519` identity keys before
///   mutually enrolling into a full 256-bit `Random.secure()` `pairKey` group.
class QuickPairingService {
  QuickPairingService({
    required this.cipher,
    this.codeTtl = ProtocolConstants.pairingCodeTtl,
    this.maxFailures = ProtocolConstants.maxPairingCodeFailures,
    this.pbkdf2Iterations = 60000,
    this.maxPendingHandshakes = 8,
    this.handshakeTtl = const Duration(seconds: 12),
    this.httpTimeout = const Duration(seconds: 6),
    this.onSessionChanged,
    Random? secureRandom,
  }) : _rng = secureRandom ?? Random.secure();

  final PayloadCipher cipher;
  final Duration codeTtl;
  final int maxFailures;
  final int pbkdf2Iterations;
  final int maxPendingHandshakes;
  final Duration handshakeTtl;
  final Duration httpTimeout;
  final void Function()? onSessionChanged;

  final Random _rng;
  final X25519 _x25519 = X25519();
  final Ed25519 _ed25519 = Ed25519();
  final AesGcm _aesGcm = AesGcm.with256bits();
  final Hmac _hmacSha256 = Hmac.sha256();
  final Hkdf _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final Sha256 _sha256 = Sha256();

  ActivePairingCode? _activeSession;
  final Map<String, _PendingPairHandshake> _pendingHandshakes = {};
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

  Future<ActivePairingCode> ensureActiveCode() async {
    final current = activeSession;
    if (current != null) return current;
    return refreshCode();
  }

  Future<ActivePairingCode> refreshCode() async {
    final value = _rng.nextInt(100000000);
    final code = value.toString().padLeft(8, '0');
    final now = DateTime.now();
    final session = ActivePairingCode(
      code: code,
      createdAt: now,
      expiresAt: now.add(codeTtl),
    );
    _activeSession = session;
    _pendingHandshakes.clear();
    onSessionChanged?.call();
    return session;
  }

  void clearSession() {
    _activeSession = null;
    _pendingHandshakes.clear();
  }

  Uint8List _randomBytes(int length) =>
      Uint8List.fromList(List<int>.generate(length, (_) => _rng.nextInt(256)));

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
      if (now.difference(hs.createdAt) > handshakeTtl) {
        expiredIds.add(id);
      }
    });
    for (final id in expiredIds) {
      _pendingHandshakes.remove(id);
    }
  }

  Future<_DerivedHandshakeKeys> _deriveKeys({
    required String code,
    required String handshakeId,
    required KeyPair localKeyPair,
    required Uint8List remotePublicKeyBytes,
    required Uint8List pkABytes,
    required Uint8List pkBBytes,
    required Uint8List nonceABytes,
    required Uint8List nonceBBytes,
  }) async {
    final sharedSecret = await _x25519.sharedSecretKey(
      keyPair: localKeyPair,
      remotePublicKey: SimplePublicKey(
        remotePublicKeyBytes,
        type: KeyPairType.x25519,
      ),
    );
    final ecdhBytes = await sharedSecret.extractBytes();
    if (ecdhBytes.length != 32 || ecdhBytes.every((b) => b == 0)) {
      throw const CipherAuthenticationException(
        'Rejected invalid X25519 shared secret',
      );
    }

    final pbkdf2Salt = encodeLengthPrefixed([
      'FOTA-PAIR-PBKDF2-v2',
      ProtocolConstants.protocolVersion,
      nonceABytes,
      nonceBBytes,
    ]);
    final pbkdf2 = Pbkdf2(
      macAlgorithm: _hmacSha256,
      iterations: pbkdf2Iterations,
      bits: 256,
    );
    final codeKey = await pbkdf2.deriveKeyFromPassword(
      password: code,
      nonce: pbkdf2Salt,
    );
    final codeKeyBytes = await codeKey.extractBytes();

    final ikm = Uint8List.fromList([...ecdhBytes, ...codeKeyBytes]);
    final ctxBytes = encodeLengthPrefixed([
      'FOTA-PAIR-CTX-v2',
      ProtocolConstants.protocolVersion,
      handshakeId,
      pkABytes,
      pkBBytes,
      nonceABytes,
      nonceBBytes,
    ]);
    final ctxHash = (await _sha256.hash(ctxBytes)).bytes;

    final joinerConfirmKey = await _hkdf.deriveKey(
      secretKey: SecretKey(ikm),
      nonce: ctxHash,
      info: utf8.encode('fota-pair-v2-joiner-confirm'),
    );
    final joinerBoxKey = await _hkdf.deriveKey(
      secretKey: SecretKey(ikm),
      nonce: ctxHash,
      info: utf8.encode('fota-pair-v2-joiner-box'),
    );
    final hostBoxKey = await _hkdf.deriveKey(
      secretKey: SecretKey(ikm),
      nonce: ctxHash,
      info: utf8.encode('fota-pair-v2-host-box'),
    );

    return _DerivedHandshakeKeys(
      ctxBytes: ctxBytes,
      joinerConfirmKey: joinerConfirmKey,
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

  /// Host handler for `POST /api/v1/pair/init`.
  Future<QuickPairingHttpResponse> handlePairInit(
    Map<String, dynamic> requestJson,
  ) async {
    final now = DateTime.now();
    final session = _activeSession;
    if (session == null || !session.isValidAt(now, maxFailures: maxFailures)) {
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

    final pkBRaw = requestJson['pkB'];
    final nonceBRaw = requestJson['nonceB'];
    if (pkBRaw is! String || nonceBRaw is! String) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.badRequest,
        body: {'status': 'invalid_request'},
      );
    }

    final Uint8List pkBBytes;
    final Uint8List nonceBBytes;
    try {
      pkBBytes = AppSettings.decodeBase64UrlUnpadded(pkBRaw);
      nonceBBytes = AppSettings.decodeBase64UrlUnpadded(nonceBRaw);
    } catch (_) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.badRequest,
        body: {'status': 'invalid_encoding'},
      );
    }
    if (pkBBytes.length != 32 || nonceBBytes.length != 16) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.badRequest,
        body: {'status': 'invalid_key_or_nonce'},
      );
    }

    _sweepExpiredHandshakes(now);
    if (_pendingHandshakes.length >= maxPendingHandshakes) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.serviceUnavailable,
        body: {'status': 'busy'},
      );
    }

    final hostKp = await _x25519.newKeyPair();
    final hostPub = await hostKp.extractPublicKey();
    final pkABytes = Uint8List.fromList(hostPub.bytes);
    final nonceABytes = _randomBytes(16);
    final handshakeId = AppSettings.generateUuidV4();

    _pendingHandshakes[handshakeId] = _PendingPairHandshake(
      handshakeId: handshakeId,
      codeSnapshot: session.code,
      hostKeyPair: hostKp,
      pkABytes: pkABytes,
      pkBBytes: pkBBytes,
      nonceABytes: nonceABytes,
      nonceBBytes: nonceBBytes,
      createdAt: now,
    );

    return QuickPairingHttpResponse(
      statusCode: HttpStatus.ok,
      body: {
        'protocolVersion': ProtocolConstants.protocolVersion,
        'status': 'ok',
        'handshakeId': handshakeId,
        'pkA': base64UrlEncode(pkABytes).replaceAll('=', ''),
        'nonceA': base64UrlEncode(nonceABytes).replaceAll('=', ''),
      },
    );
  }

  /// Host handler for `POST /api/v1/pair/finish`.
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
    if (pending == null ||
        session == null ||
        session.code != pending.codeSnapshot ||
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

    final _DerivedHandshakeKeys keys;
    try {
      keys = await _deriveKeys(
        code: session.code,
        handshakeId: handshakeId,
        localKeyPair: pending.hostKeyPair,
        remotePublicKeyBytes: pending.pkBBytes,
        pkABytes: pending.pkABytes,
        pkBBytes: pending.pkBBytes,
        nonceABytes: pending.nonceABytes,
        nonceBBytes: pending.nonceBBytes,
      );
    } catch (_) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.forbidden,
        body: {'status': 'key_exchange_failed'},
      );
    }

    final expectedMac = await _hmacSha256.calculateMac(
      encodeLengthPrefixed([
        'FOTA-PAIR-CONFIRM-v2',
        keys.ctxBytes,
        joinerEnv.nonce,
        joinerEnv.ciphertext,
        joinerEnv.mac,
      ]),
      secretKey: keys.joinerConfirmKey,
    );

    if (!_constantTimeEquals(expectedMac.bytes, receivedConfirmBytes)) {
      session.failedAttempts++;
      if (session.failedAttempts >= maxFailures) {
        session.burned = true;
        _pendingHandshakes.clear();
      }
      onSessionChanged?.call();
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
        aad: keys.ctxBytes,
      );
    } catch (_) {
      session.failedAttempts++;
      if (session.failedAttempts >= maxFailures) {
        session.burned = true;
        _pendingHandshakes.clear();
      }
      onSessionChanged?.call();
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
          'FOTA-PAIR-JOINER-ID-v2',
          keys.ctxBytes,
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

    final keepExistingGroup = hostSettings.trustedPeers.isNotEmpty;
    final targetRoomId =
        keepExistingGroup ? hostSettings.roomId : AppSettings.generateRoomId();
    final targetPairKey = keepExistingGroup
        ? hostSettings.pairKey
        : AppSettings.generatePairKey();

    final joinerPeer = TrustedPeer(
      deviceId: joinerId,
      publicKey: joinerPub,
      displayName: joinerName.trim(),
      platform: joinerPlatform,
    );

    final existingGroupPeers = keepExistingGroup
        ? hostSettings.trustedPeers.values
            .where((p) => p.deviceId != joinerId)
            .map((p) => p.toJson())
            .toList(growable: false)
        : const <Map<String, dynamic>>[];

    final hostPub =
        await cipher.derivePublicKey(hostSettings.deviceSigningSeed);
    final hostPlatform = PlatformAdapter.currentPlatform;
    final hostIdSig = await _signEd25519(
      hostSettings.deviceSigningSeed,
      encodeLengthPrefixed([
        'FOTA-PAIR-HOST-ID-v2',
        keys.ctxBytes,
        targetRoomId,
        targetPairKey,
        hostSettings.deviceId,
        hostPub,
        hostSettings.deviceName.trim(),
        hostPlatform.wireName,
      ]),
    );

    try {
      await onCommitHostPairing(
        HostPairingCommit(
          roomId: targetRoomId,
          pairKey: targetPairKey,
          joinerPeer: joinerPeer,
          remoteAddress: remoteAddress,
          remoteHttpPort: joinerHttpPort,
        ),
      );
    } catch (_) {
      return const QuickPairingHttpResponse(
        statusCode: HttpStatus.internalServerError,
        body: {'status': 'storage_commit_failed'},
      );
    }

    session.burned = true;
    _pendingHandshakes.clear();
    onSessionChanged?.call();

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
        'groupPeers': existingGroupPeers,
        'idSig': hostIdSig,
      },
      key: keys.hostBoxKey,
      aad: keys.ctxBytes,
    );

    return QuickPairingHttpResponse(
      statusCode: HttpStatus.ok,
      body: {
        'protocolVersion': ProtocolConstants.protocolVersion,
        'status': 'paired',
        'envelope': hostEnv.toJson(),
      },
    );
  }

  /// Joiner entry point: executes the 2-round handshake against candidate LAN hosts.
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

    FormatException? lastError;
    for (final candidate in filtered) {
      try {
        return await _executeAgainstSingleCandidate(
          normalizedCode: normalizedCode,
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
    required String normalizedCode,
    required PairingRendezvousTarget candidate,
    required AppSettings joinerSettings,
    required int? joinerBoundHttpPort,
  }) async {
    final client = HttpClient()..connectionTimeout = httpTimeout;
    try {
      final joinerKp = await _x25519.newKeyPair();
      final joinerXPub = await joinerKp.extractPublicKey();
      final pkBBytes = Uint8List.fromList(joinerXPub.bytes);
      final nonceBBytes = _randomBytes(16);

      final initResp = await _postJson(
        client: client,
        host: candidate.host,
        port: candidate.httpPort,
        path: '/api/v1/pair/init',
        payload: {
          'protocolVersion': ProtocolConstants.protocolVersion,
          'pkB': base64UrlEncode(pkBBytes).replaceAll('=', ''),
          'nonceB': base64UrlEncode(nonceBBytes).replaceAll('=', ''),
        },
      );

      if (initResp.statusCode != HttpStatus.ok ||
          initResp.body['status'] != 'ok') {
        throw const FormatException('配对码无效或已过期，请核对对方屏幕上的 8 位数字');
      }

      final handshakeId = initResp.body['handshakeId'];
      final pkARaw = initResp.body['pkA'];
      final nonceARaw = initResp.body['nonceA'];
      if (handshakeId is! String || pkARaw is! String || nonceARaw is! String) {
        throw const FormatException('对端配对握手响应格式异常');
      }

      final pkABytes = AppSettings.decodeBase64UrlUnpadded(pkARaw);
      final nonceABytes = AppSettings.decodeBase64UrlUnpadded(nonceARaw);
      if (pkABytes.length != 32 || nonceABytes.length != 16) {
        throw const FormatException('对端密钥交换参数无效');
      }

      final keys = await _deriveKeys(
        code: normalizedCode,
        handshakeId: handshakeId,
        localKeyPair: joinerKp,
        remotePublicKeyBytes: pkABytes,
        pkABytes: pkABytes,
        pkBBytes: pkBBytes,
        nonceABytes: nonceABytes,
        nonceBBytes: nonceBBytes,
      );

      final joinerPub =
          await cipher.derivePublicKey(joinerSettings.deviceSigningSeed);
      final joinerPlatform = PlatformAdapter.currentPlatform;
      final joinerName = joinerSettings.deviceName.trim();
      final joinerIdSig = await _signEd25519(
        joinerSettings.deviceSigningSeed,
        encodeLengthPrefixed([
          'FOTA-PAIR-JOINER-ID-v2',
          keys.ctxBytes,
          joinerSettings.deviceId,
          joinerPub,
          joinerName,
          joinerPlatform.wireName,
        ]),
      );

      final joinerEnv = await _sealJson(
        payload: {
          'deviceId': joinerSettings.deviceId,
          'publicKey': joinerPub,
          'displayName': joinerName,
          'platform': joinerPlatform.wireName,
          'httpPort': joinerBoundHttpPort ?? joinerSettings.httpPort,
          'idSig': joinerIdSig,
        },
        key: keys.joinerBoxKey,
        aad: keys.ctxBytes,
      );

      final confirmMac = await _hmacSha256.calculateMac(
        encodeLengthPrefixed([
          'FOTA-PAIR-CONFIRM-v2',
          keys.ctxBytes,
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
          'confirmB': base64UrlEncode(confirmMac.bytes).replaceAll('=', ''),
          'envelope': joinerEnv.toJson(),
        },
      );

      if (finishResp.statusCode != HttpStatus.ok ||
          finishResp.body['status'] != 'paired') {
        throw const FormatException('配对验证未通过，请确认 8 位配对码输入无误');
      }

      final hostEnvRaw = finishResp.body['envelope'];
      if (hostEnvRaw is! Map<String, dynamic>) {
        throw const FormatException('对端配对确认数据缺失');
      }

      final hostData = await _openJson(
        envelope: EncryptedEnvelope.fromJson(hostEnvRaw),
        key: keys.hostBoxKey,
        aad: keys.ctxBytes,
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
          'FOTA-PAIR-HOST-ID-v2',
          keys.ctxBytes,
          roomId,
          pairKey,
          hostId,
          hostPub,
          hostName.trim(),
          hostPlatform.wireName,
        ]),
      );

      final groupPeers = <TrustedPeer>[];
      final rawGroup = hostData['groupPeers'];
      if (rawGroup is List) {
        for (final item in rawGroup) {
          if (item is Map<String, dynamic>) {
            try {
              final parsed = TrustedPeer.fromJson(item);
              if (parsed.deviceId != joinerSettings.deviceId &&
                  parsed.deviceId != hostId) {
                groupPeers.add(parsed);
              }
            } catch (_) {}
          }
        }
      }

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
        groupPeers: groupPeers,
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
