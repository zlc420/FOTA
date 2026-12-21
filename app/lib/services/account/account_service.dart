import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../../core/config/app_config.dart';
import '../../core/models/models.dart';

class AccountServiceException implements Exception {
  const AccountServiceException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => 'AccountServiceException($statusCode): $message';
}

class AccountVerifyResult {
  const AccountVerifyResult({
    required this.accountId,
    required this.token,
    required this.expiresAt,
  });

  final String accountId;
  final String token;
  final DateTime? expiresAt;
}

class EncryptedAccountInvite {
  const EncryptedAccountInvite({
    required this.fromDeviceId,
    required this.ciphertext,
    required this.nonce,
    required this.createdAtMs,
  });

  final String fromDeviceId;
  final String ciphertext;
  final String nonce;
  final int createdAtMs;
}

/// Email-account authentication, device directory, and X25519-encrypted
/// cross-device pairing invite client backed by the FOTA relay HTTP API.
class AccountService {
  AccountService({
    HttpClient Function()? httpClientFactory,
    Random? secureRandom,
    this.requestTimeout = const Duration(seconds: 8),
  })  : _httpClientFactory = httpClientFactory ?? HttpClient.new,
        _rng = secureRandom ?? Random.secure();

  static const int maxResponseBytes = 64 * 1024; // 64 KiB

  final HttpClient Function() _httpClientFactory;
  final Random _rng;
  final Duration requestTimeout;

  final X25519 _x25519 = X25519();
  final Hkdf _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final AesGcm _aesGcm = AesGcm.with256bits();

  Uri _buildEndpoint(String relayUrl, String path, [Map<String, String>? query]) {
    final base = AppSettings.deriveHttpApiBaseUri(relayUrl);
    if (base == null) {
      throw const AccountServiceException('请先配置有效的云端 / NAS 中转地址（wss://）');
    }
    return base.replace(path: path, queryParameters: query);
  }

  Future<(int, Map<String, dynamic>)> _sendJsonRequest({
    required String method,
    required Uri uri,
    String? bearerToken,
    Map<String, dynamic>? body,
  }) async {
    final client = _httpClientFactory()..connectionTimeout = requestTimeout;
    try {
      final req = await client.openUrl(method, uri).timeout(requestTimeout);
      req.followRedirects = false;
      req.maxRedirects = 0;
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (bearerToken != null && bearerToken.isNotEmpty) {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearerToken');
      }
      if (body != null) {
        final encoded = utf8.encode(jsonEncode(body));
        req.headers.contentType = ContentType.json;
        req.headers.contentLength = encoded.length;
        req.add(encoded);
      }

      final resp = await req.close().timeout(requestTimeout);
      if (resp.statusCode >= 300 && resp.statusCode < 400) {
        throw const AccountServiceException('中转服务器返回了重定向，已拒绝连接');
      }

      final builder = BytesBuilder(copy: false);
      var received = 0;
      await for (final chunk in resp.timeout(requestTimeout)) {
        received += chunk.length;
        if (received > maxResponseBytes) {
          throw const AccountServiceException('服务器响应超出大小上限');
        }
        builder.add(chunk);
      }

      final rawBytes = builder.toBytes();
      if (rawBytes.isEmpty) {
        return (resp.statusCode, const <String, dynamic>{});
      }
      try {
        final decoded = jsonDecode(utf8.decode(rawBytes));
        if (decoded is Map<String, dynamic>) {
          return (resp.statusCode, decoded);
        }
      } catch (_) {}
      return (resp.statusCode, const <String, dynamic>{});
    } on AccountServiceException {
      rethrow;
    } on TimeoutException {
      throw const AccountServiceException('连接中转服务器超时，请稍后重试');
    } on SocketException {
      throw const AccountServiceException('无法连接到中转服务器，请检查网络或地址');
    } on HandshakeException {
      throw const AccountServiceException('TLS 安全连接失败，请检查服务器证书');
    } catch (_) {
      throw const AccountServiceException('请求中转服务器失败');
    } finally {
      client.close(force: true);
    }
  }

  Future<void> requestCode({
    required String relayUrl,
    required String email,
  }) async {
    final trimmed = email.trim().toLowerCase();
    if (trimmed.isEmpty || trimmed.length > 254 || '@'.allMatches(trimmed).length != 1) {
      throw const AccountServiceException('请输入有效的邮箱地址');
    }
    final uri = _buildEndpoint(relayUrl, '/api/v1/auth/request-code');
    final (status, data) = await _sendJsonRequest(
      method: 'POST',
      uri: uri,
      body: {'email': trimmed},
    );
    if (status == HttpStatus.accepted || status == HttpStatus.ok) {
      if (data['ok'] == true) {
        return;
      }
      throw const AccountServiceException('中转服务器未正确响应验证码请求，请检查中转地址或代理配置');
    }
    if (status == HttpStatus.serviceUnavailable ||
        data['error'] == 'email_disabled') {
      throw const AccountServiceException(
        '当前中转服务器未开启邮箱验证服务',
        statusCode: HttpStatus.serviceUnavailable,
      );
    }
    if (status == HttpStatus.tooManyRequests) {
      throw const AccountServiceException(
        '请求过于频繁，请稍后再试',
        statusCode: HttpStatus.tooManyRequests,
      );
    }
    throw AccountServiceException('发送验证码失败（HTTP $status）', statusCode: status);
  }

  Future<AccountVerifyResult> verify({
    required String relayUrl,
    required String email,
    required String code,
    required String deviceId,
    required String deviceName,
    required DevicePlatform platform,
    required String publicKey,
    required String agreementKey,
  }) async {
    final trimmedEmail = email.trim().toLowerCase();
    final trimmedCode = code.trim();
    if (trimmedEmail.isEmpty || trimmedCode.isEmpty) {
      throw const AccountServiceException('请输入邮箱和 6 位验证码');
    }
    final uri = _buildEndpoint(relayUrl, '/api/v1/auth/verify');
    final (status, data) = await _sendJsonRequest(
      method: 'POST',
      uri: uri,
      body: {
        'email': trimmedEmail,
        'code': trimmedCode,
        'deviceId': deviceId,
        'deviceName': deviceName,
        'platform': platform.wireName,
        'publicKey': publicKey,
        'agreementKey': agreementKey,
      },
    );
    if (status == HttpStatus.unauthorized) {
      throw const AccountServiceException(
        '验证码无效或已过期',
        statusCode: HttpStatus.unauthorized,
      );
    }
    if (status != HttpStatus.ok) {
      throw AccountServiceException('登录验证失败（HTTP $status）', statusCode: status);
    }
    final accountId = data['accountId'];
    final token = data['token'];
    final expiresRaw = data['expiresAt'];
    if (accountId is! String ||
        accountId.isEmpty ||
        token is! String ||
        token.isEmpty) {
      throw const AccountServiceException('服务器返回的登录凭据格式无效');
    }
    return AccountVerifyResult(
      accountId: accountId,
      token: token,
      expiresAt: expiresRaw is String ? DateTime.tryParse(expiresRaw) : null,
    );
  }

  Future<List<AccountDevice>> listDevices({
    required String relayUrl,
    required String token,
  }) async {
    if (token.trim().isEmpty) {
      throw const AccountServiceException('尚未登录邮箱账号');
    }
    final uri = _buildEndpoint(relayUrl, '/api/v1/account/devices');
    final (status, data) = await _sendJsonRequest(
      method: 'GET',
      uri: uri,
      bearerToken: token,
    );
    if (status == HttpStatus.unauthorized) {
      throw const AccountServiceException(
        '账号登录已失效，请重新登录',
        statusCode: HttpStatus.unauthorized,
      );
    }
    if (status != HttpStatus.ok) {
      throw AccountServiceException('获取设备列表失败（HTTP $status）', statusCode: status);
    }
    final rawList = data['devices'];
    if (rawList is! List) return const <AccountDevice>[];
    final devices = <AccountDevice>[];
    for (final item in rawList) {
      if (item is! Map<String, dynamic>) continue;
      final id = item['deviceId'];
      final name = item['deviceName'];
      final pub = item['publicKey'];
      final agree = item['agreementKey'];
      if (id is! String ||
          !AppSettings.isValidIdentifier(id) ||
          pub is! String ||
          !AppSettings.isValidSecret256(pub) ||
          agree is! String ||
          !AppSettings.isValidSecret256(agree)) {
        continue;
      }
      final displayName =
          (name is String && AppSettings.isValidDisplayName(name))
              ? name.trim()
              : id;
      final lastSeenRaw = item['lastSeen'];
      devices.add(
        AccountDevice(
          deviceId: id,
          deviceName: displayName,
          platform: DevicePlatform.fromWire(item['platform'] as String?),
          publicKey: pub,
          agreementKey: agree,
          lastSeen:
              lastSeenRaw is String ? DateTime.tryParse(lastSeenRaw) : null,
        ),
      );
    }
    return List<AccountDevice>.unmodifiable(devices);
  }

  Future<void> removeDevice({
    required String relayUrl,
    required String token,
    required String deviceId,
  }) async {
    if (token.trim().isEmpty) return;
    final uri = _buildEndpoint(
      relayUrl,
      '/api/v1/account/devices',
      {'deviceId': deviceId},
    );
    final (status, _) = await _sendJsonRequest(
      method: 'DELETE',
      uri: uri,
      bearerToken: token,
    );
    if (status != HttpStatus.noContent &&
        status != HttpStatus.ok &&
        status != HttpStatus.notFound &&
        status != HttpStatus.unauthorized) {
      throw AccountServiceException('移除设备失败（HTTP $status）', statusCode: status);
    }
  }

  Future<void> sendInvite({
    required String relayUrl,
    required String token,
    required String toDeviceId,
    required String ciphertext,
    required String nonce,
    required int createdAtMs,
  }) async {
    if (token.trim().isEmpty) {
      throw const AccountServiceException('尚未登录邮箱账号');
    }
    final uri = _buildEndpoint(relayUrl, '/api/v1/account/invites');
    final (status, _) = await _sendJsonRequest(
      method: 'POST',
      uri: uri,
      bearerToken: token,
      body: {
        'toDeviceId': toDeviceId,
        'ciphertext': ciphertext,
        'nonce': nonce,
        'createdAtMs': createdAtMs,
      },
    );
    if (status == HttpStatus.unauthorized) {
      throw const AccountServiceException(
        '账号登录已失效，请重新登录',
        statusCode: HttpStatus.unauthorized,
      );
    }
    if (status != HttpStatus.accepted && status != HttpStatus.ok) {
      throw AccountServiceException('发送配对邀请失败（HTTP $status）', statusCode: status);
    }
  }

  Future<List<EncryptedAccountInvite>> pullInvites({
    required String relayUrl,
    required String token,
  }) async {
    if (token.trim().isEmpty) return const <EncryptedAccountInvite>[];
    final uri = _buildEndpoint(relayUrl, '/api/v1/account/invites');
    final (status, data) = await _sendJsonRequest(
      method: 'GET',
      uri: uri,
      bearerToken: token,
    );
    if (status != HttpStatus.ok) {
      return const <EncryptedAccountInvite>[];
    }
    final rawList = data['invites'];
    if (rawList is! List) return const <EncryptedAccountInvite>[];
    final out = <EncryptedAccountInvite>[];
    for (final item in rawList) {
      if (item is! Map<String, dynamic>) continue;
      final fromId = item['fromDeviceId'];
      final ct = item['ciphertext'];
      final nonce = item['nonce'];
      final createdAtMs = item['createdAtMs'];
      if (fromId is! String ||
          !AppSettings.isValidIdentifier(fromId) ||
          ct is! String ||
          ct.isEmpty ||
          nonce is! String ||
          nonce.isEmpty ||
          createdAtMs is! int) {
        continue;
      }
      out.add(
        EncryptedAccountInvite(
          fromDeviceId: fromId,
          ciphertext: ct,
          nonce: nonce,
          createdAtMs: createdAtMs,
        ),
      );
    }
    return List<EncryptedAccountInvite>.unmodifiable(out);
  }

  /// Explicitly removes pending pairing invites sent by [fromDeviceId] to the
  /// authenticated device after the user accepts or rejects them.
  Future<void> acknowledgeInvite({
    required String relayUrl,
    required String token,
    required String fromDeviceId,
  }) async {
    if (token.trim().isEmpty ||
        relayUrl.trim().isEmpty ||
        fromDeviceId.trim().isEmpty) {
      return;
    }
    final uri = _buildEndpoint(
      relayUrl,
      '/api/v1/account/invites',
      {'fromDeviceId': fromDeviceId.trim()},
    );
    await _sendJsonRequest(
      method: 'DELETE',
      uri: uri,
      bearerToken: token,
    );
  }

  Future<void> logout({
    required String relayUrl,
    required String token,
    required String deviceId,
  }) async {
    if (token.trim().isEmpty || relayUrl.trim().isEmpty) return;
    try {
      await removeDevice(
        relayUrl: relayUrl,
        token: token,
        deviceId: deviceId,
      );
    } catch (_) {
      // Best-effort remote token revocation; local state is always cleared.
    }
  }

  /// Derives the 32-byte base64url (unpadded) X25519 public agreement key.
  Future<String> deriveAgreementPublicKey(String agreementSeed) async {
    final seedBytes = AppSettings.decodeBase64UrlUnpadded(agreementSeed);
    final kp = await _x25519.newKeyPairFromSeed(seedBytes);
    final pub = await kp.extractPublicKey();
    return base64UrlEncode(pub.bytes).replaceAll('=', '');
  }

  /// Encrypts a [PairingInvite.encode] token for [toDeviceId] using
  /// X25519 + HKDF-SHA256 (`info="fota-account-invite-v1"`, `salt="$fromId|$toId"`)
  /// + AES-256-GCM (`AAD="$fromId|$toId|$fromAgreementKey|$toAgreementKey|$createdAtMs"`).
  Future<(String ciphertext, String nonce)> encryptInvite({
    required String agreementSeed,
    required String recipientAgreementKey,
    required String fromDeviceId,
    required String toDeviceId,
    required String inviteToken,
    required int createdAtMs,
  }) async {
    final mySeed = AppSettings.decodeBase64UrlUnpadded(agreementSeed);
    final remotePubBytes =
        AppSettings.decodeBase64UrlUnpadded(recipientAgreementKey);
    final myKp = await _x25519.newKeyPairFromSeed(mySeed);
    final myPub = await myKp.extractPublicKey();
    final fromAgreementKey = base64UrlEncode(myPub.bytes).replaceAll('=', '');
    final shared = await _x25519.sharedSecretKey(
      keyPair: myKp,
      remotePublicKey: SimplePublicKey(remotePubBytes, type: KeyPairType.x25519),
    );
    final key = await _hkdf.deriveKey(
      secretKey: shared,
      nonce: utf8.encode('$fromDeviceId|$toDeviceId'),
      info: utf8.encode('fota-account-invite-v1'),
    );
    final nonceBytes = List<int>.generate(12, (_) => _rng.nextInt(256));
    final aad = utf8.encode(
      '$fromDeviceId|$toDeviceId|$fromAgreementKey|$recipientAgreementKey|$createdAtMs',
    );
    final box = await _aesGcm.encrypt(
      utf8.encode(inviteToken),
      secretKey: key,
      nonce: nonceBytes,
      aad: aad,
    );
    final combined = Uint8List(box.cipherText.length + box.mac.bytes.length)
      ..setRange(0, box.cipherText.length, box.cipherText)
      ..setRange(box.cipherText.length,
          box.cipherText.length + box.mac.bytes.length, box.mac.bytes);
    return (base64Encode(combined), base64Encode(box.nonce));
  }

  /// Decrypts an incoming account pairing invite encrypted by [fromDeviceId].
  Future<String> decryptInvite({
    required String agreementSeed,
    required String senderAgreementKey,
    required String fromDeviceId,
    required String toDeviceId,
    required String ciphertext,
    required String nonce,
    required int createdAtMs,
  }) async {
    final mySeed = AppSettings.decodeBase64UrlUnpadded(agreementSeed);
    final remotePubBytes =
        AppSettings.decodeBase64UrlUnpadded(senderAgreementKey);
    final myKp = await _x25519.newKeyPairFromSeed(mySeed);
    final myPub = await myKp.extractPublicKey();
    final toAgreementKey = base64UrlEncode(myPub.bytes).replaceAll('=', '');
    final shared = await _x25519.sharedSecretKey(
      keyPair: myKp,
      remotePublicKey: SimplePublicKey(remotePubBytes, type: KeyPairType.x25519),
    );
    final key = await _hkdf.deriveKey(
      secretKey: shared,
      nonce: utf8.encode('$fromDeviceId|$toDeviceId'),
      info: utf8.encode('fota-account-invite-v1'),
    );
    final nonceBytes = base64Decode(nonce);
    final combined = base64Decode(ciphertext);
    if (nonceBytes.length != 12 || combined.length < 16) {
      throw const FormatException('Invalid encrypted invite payload');
    }
    final ctBytes = combined.sublist(0, combined.length - 16);
    final macBytes = combined.sublist(combined.length - 16);
    final aad = utf8.encode(
      '$fromDeviceId|$toDeviceId|$senderAgreementKey|$toAgreementKey|$createdAtMs',
    );
    final clear = await _aesGcm.decrypt(
      SecretBox(ctBytes, nonce: nonceBytes, mac: Mac(macBytes)),
      secretKey: key,
      aad: aad,
    );
    return utf8.decode(clear);
  }

  static const String safetyCodePlaceholder = '----- ----- ----- -----';

  /// Synchronous 20-digit visual safety code (4 groups of 5 digits, ~66.4 bits
  /// of entropy) derived from
  /// `SHA-256(lexicographically sorted "$deviceId|$pub|$agree")` so both
  /// devices display the identical code and authenticate deviceId, Ed25519
  /// signing key, and X25519 agreement key against relay MITM key grinding.
  static String computeSafetyCode({
    required String deviceIdA,
    required String pubKeyA,
    required String agreementKeyA,
    required String deviceIdB,
    required String pubKeyB,
    required String agreementKeyB,
  }) {
    final idA = '$deviceIdA|$pubKeyA|$agreementKeyA';
    final idB = '$deviceIdB|$pubKeyB|$agreementKeyB';
    final first = idA.compareTo(idB) <= 0 ? idA : idB;
    final second = idA.compareTo(idB) <= 0 ? idB : idA;
    final digest = _sha256Sync(utf8.encode('$first\n$second'));
    var value = BigInt.zero;
    for (final b in digest) {
      value = (value << 8) | BigInt.from(b);
    }
    final digits = (value % BigInt.parse('100000000000000000000'))
        .toString()
        .padLeft(20, '0');
    return '${digits.substring(0, 5)} '
        '${digits.substring(5, 10)} '
        '${digits.substring(10, 15)} '
        '${digits.substring(15, 20)}';
  }

  static Uint8List _sha256Sync(List<int> input) {
    const k = <int>[
      0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
      0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
      0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
      0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
      0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
      0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
      0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
      0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
      0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
      0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
      0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];
    var h0 = 0x6a09e667;
    var h1 = 0xbb67ae85;
    var h2 = 0x3c6ef372;
    var h3 = 0xa54ff53a;
    var h4 = 0x510e527f;
    var h5 = 0x9b05688c;
    var h6 = 0x1f83d9ab;
    var h7 = 0x5be0cd19;

    final bitLen = input.length * 8;
    final padLen = ((56 - (input.length + 1) % 64) + 64) % 64;
    final msg = Uint8List(input.length + 1 + padLen + 8);
    msg.setRange(0, input.length, input);
    msg[input.length] = 0x80;
    final bd = ByteData.sublistView(msg);
    bd.setUint32(msg.length - 8, (bitLen ~/ 0x100000000) & 0xffffffff);
    bd.setUint32(msg.length - 4, bitLen & 0xffffffff);

    int rotr(int x, int n) => ((x >>> n) | (x << (32 - n))) & 0xffffffff;

    final w = Uint32List(64);
    for (var offset = 0; offset < msg.length; offset += 64) {
      for (var i = 0; i < 16; i++) {
        w[i] = bd.getUint32(offset + i * 4);
      }
      for (var i = 16; i < 64; i++) {
        final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
        final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
      }
      var a = h0;
      var b = h1;
      var c = h2;
      var d = h3;
      var e = h4;
      var f = h5;
      var g = h6;
      var h = h7;
      for (var i = 0; i < 64; i++) {
        final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
        final ch = (e & f) ^ ((~e & 0xffffffff) & g);
        final temp1 = (h + s1 + ch + k[i] + w[i]) & 0xffffffff;
        final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
        final maj = (a & b) ^ (a & c) ^ (b & c);
        final temp2 = (s0 + maj) & 0xffffffff;
        h = g;
        g = f;
        f = e;
        e = (d + temp1) & 0xffffffff;
        d = c;
        c = b;
        b = a;
        a = (temp1 + temp2) & 0xffffffff;
      }
      h0 = (h0 + a) & 0xffffffff;
      h1 = (h1 + b) & 0xffffffff;
      h2 = (h2 + c) & 0xffffffff;
      h3 = (h3 + d) & 0xffffffff;
      h4 = (h4 + e) & 0xffffffff;
      h5 = (h5 + f) & 0xffffffff;
      h6 = (h6 + g) & 0xffffffff;
      h7 = (h7 + h) & 0xffffffff;
    }

    final out = Uint8List(32);
    final outBd = ByteData.sublistView(out);
    outBd.setUint32(0, h0);
    outBd.setUint32(4, h1);
    outBd.setUint32(8, h2);
    outBd.setUint32(12, h3);
    outBd.setUint32(16, h4);
    outBd.setUint32(20, h5);
    outBd.setUint32(24, h6);
    outBd.setUint32(28, h7);
    return out;
  }
}
