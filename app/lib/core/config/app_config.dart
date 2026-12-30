import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../models/models.dart';

class ProtocolConstants {
  static const int protocolVersion = 2;
  static const String appVersionLabel = 'v0.4.13 (17)';
  static const String _envOfficialRelayUrl = String.fromEnvironment(
    'FOTA_OFFICIAL_RELAY_URL',
    defaultValue: '',
  );
  static const String defaultOfficialRelayUrl =
      'wss://fota-relay-zlc.fly.dev/ws';
  static String get officialRelayUrl => _envOfficialRelayUrl.trim().isNotEmpty
      ? _envOfficialRelayUrl.trim()
      : defaultOfficialRelayUrl;
  static const int defaultDiscoveryPort = 53317;
  static const int defaultHttpPort = 53318;
  static const int maxLanBodyBytes = 1 * 1024 * 1024; // 1 MiB
  static const int maxLanAckBytes = 4096;
  static const int maxLanConcurrentRequests = 8;
  static const int maxWsPayloadBytes = 1 * 1024 * 1024; // 1 MiB
  static const int maxHistoryItems = 100;
  static const int maxReplayEntries = 4096;
  static const int maxDisplayNameRunes = 64;
  static const int maxDisplayNameUtf8Bytes = 256;
  static const int maxSharedTextChars = 65536;
  /// LAN direct transfers stream in 256 KiB chunks with no 20 MiB cap (64 GiB
  /// engineering ceiling). Cloud relay enforces a separate 200 MiB cap.
  static const int maxFileBytes = 64 * 1024 * 1024 * 1024; // 64 GiB (LAN)
  static const int maxCloudFileBytes = 200 * 1024 * 1024; // 200 MiB (Cloud)
  static const int fileChunkSizeBytes = 256 * 1024; // 256 KiB per raw chunk
  static const int maxFileChunks = 262144; // ceil(64 GiB / 256 KiB)
  static const int maxFileNameRunes = 120;
  static const int maxFileNameUtf8Bytes = 255;
  static const int maxMimeTypeLength = 128;
  static const int maxConcurrentInboundFiles = 4;
  static const int cloudMaxSendAttempts = 2;
  static const Duration lanRequestTimeout = Duration(seconds: 5);
  static const Duration lanFileChunkTimeout = Duration(seconds: 8);
  static const int lanFileChunkMaxAttempts = 3;
  static const Duration cloudAckTimeout = Duration(seconds: 3);
  static const Duration cloudFileChunkAckTimeout = Duration(seconds: 6);
  static const Duration inboundFileSessionTtl = Duration(minutes: 3);
  static const Duration reconnectMinDelay = Duration(seconds: 1);
  static const Duration reconnectMaxDelay = Duration(seconds: 60);
  static const Duration announceInterval = Duration(seconds: 5);
  static const Duration backgroundAnnounceInterval = Duration(seconds: 60);
  // Phones in Wi-Fi power-save mode routinely drop broadcast frames, so a
  // peer is only treated as gone after ~6 missed announcements.
  static const Duration peerExpiry = Duration(seconds: 30);
  static const Duration messageFreshnessWindow = Duration(minutes: 5);
  static const Duration dedupRetentionWindow = Duration(minutes: 10);
  static const Duration pairingCodeTtl = Duration(minutes: 5);
  static const int maxPairingCodeFailures = 3;
  static const Duration transferBannerDuration = Duration(seconds: 10);
  static const Duration userIdleThreshold = Duration(seconds: 15);
  static const Duration presencePollInterval = Duration(seconds: 1);
  static const Duration inboxFreshnessWindow = Duration(hours: 72, minutes: 5);
  static const Duration inboxDedupRetentionWindow =
      Duration(hours: 72, minutes: 10);
}

enum TransferRoutePreference {
  auto,
  lanOnly,
  cloudOnly,
}

class TrustedPeer {
  const TrustedPeer({
    required this.deviceId,
    required this.publicKey,
    required this.displayName,
    this.platform = DevicePlatform.other,
  });

  final String deviceId;
  final String publicKey; // base64url (unpadded) 32-byte Ed25519 public key
  final String displayName;
  final DevicePlatform platform;

  TrustedPeer copyWith({
    String? publicKey,
    String? displayName,
    DevicePlatform? platform,
  }) {
    return TrustedPeer(
      deviceId: deviceId,
      publicKey: publicKey ?? this.publicKey,
      displayName: displayName ?? this.displayName,
      platform: platform ?? this.platform,
    );
  }

  Map<String, dynamic> toJson() => {
        'deviceId': deviceId,
        'publicKey': publicKey,
        'displayName': displayName,
        'platform': platform.wireName,
      };

  static TrustedPeer fromJson(Map<String, dynamic> json) {
    final id = json['deviceId'];
    final pub = json['publicKey'];
    final name = json['displayName'];
    if (id is! String ||
        pub is! String ||
        name is! String ||
        !AppSettings.isValidIdentifier(id) ||
        !AppSettings.isValidSecret256(pub) ||
        !AppSettings.isValidDisplayName(name)) {
      throw const FormatException('Invalid TrustedPeer record');
    }
    return TrustedPeer(
      deviceId: id,
      publicKey: pub,
      displayName: name.trim(),
      platform: DevicePlatform.fromWire(json['platform'] as String?),
    );
  }
}

/// Structured pairing invite carrying a 256-bit random group key and the
/// exporting device's Ed25519 identity for mutual enrollment.
class PairingInvite {
  const PairingInvite({
    required this.roomId,
    required this.pairKey,
    required this.deviceId,
    required this.publicKey,
    required this.displayName,
    this.relayUrl = '',
  });

  final String roomId;
  final String pairKey;
  final String deviceId;
  final String publicKey;
  final String displayName;
  final String relayUrl;

  static const String prefix = 'fota2:';

  String encode() {
    final map = <String, dynamic>{
      'v': ProtocolConstants.protocolVersion,
      'roomId': roomId,
      'pairKey': pairKey,
      'relayUrl': relayUrl,
      'device': {
        'id': deviceId,
        'pub': publicKey,
        'name': displayName,
      },
    };
    final raw = utf8.encode(jsonEncode(map));
    return '$prefix${base64UrlEncode(raw).replaceAll('=', '')}';
  }

  static PairingInvite decode(String token) {
    final trimmed = token.trim();
    if (!trimmed.startsWith(prefix)) {
      throw const FormatException('配对邀请码格式错误（需以 fota2: 开头）');
    }
    final body = trimmed.substring(prefix.length);
    final bytes = AppSettings.decodeBase64UrlUnpadded(body);
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('配对邀请码内容无效');
    }
    if (decoded['v'] != ProtocolConstants.protocolVersion) {
      throw const FormatException('配对邀请码协议版本不兼容');
    }
    final roomId = decoded['roomId'];
    final pairKey = decoded['pairKey'];
    final relayUrl = (decoded['relayUrl'] as String?) ?? '';
    final dev = decoded['device'];
    if (roomId is! String ||
        !AppSettings.isValidIdentifier(roomId) ||
        pairKey is! String ||
        !AppSettings.isValidSecret256(pairKey) ||
        dev is! Map<String, dynamic>) {
      throw const FormatException('配对邀请码缺少有效的高熵密钥或配对组 ID');
    }
    final peerId = dev['id'];
    final peerPub = dev['pub'];
    final peerName = dev['name'];
    if (peerId is! String ||
        !AppSettings.isValidIdentifier(peerId) ||
        peerPub is! String ||
        !AppSettings.isValidSecret256(peerPub) ||
        peerName is! String ||
        !AppSettings.isValidDisplayName(peerName)) {
      throw const FormatException('配对邀请码中的设备身份信息无效');
    }
    if (relayUrl.trim().isNotEmpty) {
      final check = AppSettings.validateRelayUrl(relayUrl);
      if (!check.isValid) {
        throw FormatException('邀请码中的中转地址不安全：${check.error}');
      }
    }
    return PairingInvite(
      roomId: roomId,
      pairKey: pairKey,
      deviceId: peerId,
      publicKey: peerPub,
      displayName: peerName.trim(),
      relayUrl: relayUrl.trim(),
    );
  }
}

class RelayUrlValidationResult {
  const RelayUrlValidationResult._({this.uri, this.error});

  const RelayUrlValidationResult.ok(Uri uri) : this._(uri: uri);
  const RelayUrlValidationResult.error(String error) : this._(error: error);

  final Uri? uri;
  final String? error;

  bool get isValid => uri != null && error == null;
}

class AppSettings {
  const AppSettings({
    required this.deviceId,
    required this.deviceSecret,
    required this.deviceSigningSeed,
    required this.deviceName,
    required this.roomId,
    required this.pairKey,
    required this.relayUrl,
    this.trustedPeers = const <String, TrustedPeer>{},
    this.routePreference = TransferRoutePreference.auto,
    this.autoCopyIncomingText = false,
    this.clipboardSync = true,
    this.minimizeToTray = true,
    this.enableGlobalHotkey = true,
    this.autoStartOnBoot = false,
    this.backgroundKeepAlive = true,
    this.customReceiveDirectory = '',
    this.autoCopyFileToClipboard = false,
    this.accountEmail = '',
    this.accountToken = '',
    this.accountAgreementSeed = '',
    this.discoveryPort = ProtocolConstants.defaultDiscoveryPort,
    this.httpPort = ProtocolConstants.defaultHttpPort,
  });

  final String deviceId;
  final String deviceSecret;
  final String deviceSigningSeed;
  final String deviceName;
  final String roomId;
  final String pairKey;
  final String relayUrl;
  final Map<String, TrustedPeer> trustedPeers;
  final TransferRoutePreference routePreference;
  final bool autoCopyIncomingText;

  /// Automatically sends newly copied local text to paired devices and writes
  /// received text into the local clipboard (enabled by default).
  final bool clipboardSync;
  final bool minimizeToTray;
  final bool enableGlobalHotkey;
  final bool autoStartOnBoot;
  final bool backgroundKeepAlive;
  final String customReceiveDirectory;
  final bool autoCopyFileToClipboard;
  final String accountEmail;
  final String accountToken;
  final String accountAgreementSeed;
  final int discoveryPort;
  final int httpPort;

  static final Random _secureRng = Random.secure();
  static final RegExp _idPattern = RegExp(r'^[a-zA-Z0-9_-]{4,64}$');

  static bool isValidIdentifier(String value) => _idPattern.hasMatch(value);

  static bool isValidDisplayName(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return false;
    if (trimmed.runes.length > ProtocolConstants.maxDisplayNameRunes) {
      return false;
    }
    if (utf8.encode(trimmed).length >
        ProtocolConstants.maxDisplayNameUtf8Bytes) {
      return false;
    }
    return true;
  }

  static bool isPlaceholderDeviceName(String? value) {
    if (value == null) return true;
    final lower = value.trim().toLowerCase();
    return lower.isEmpty ||
        lower == 'localhost' ||
        lower == '127.0.0.1' ||
        lower == '::1' ||
        lower == 'unknown' ||
        lower == 'android 手机' ||
        lower == 'windows 电脑' ||
        lower == 'fota-android' ||
        lower == 'fota-windows' ||
        lower == 'fota-device' ||
        lower == 'fota 设备';
  }

  static String? sanitizeDeviceName(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final lower = trimmed.toLowerCase();
    if (lower == 'localhost' ||
        lower == '127.0.0.1' ||
        lower == '::1' ||
        lower == 'unknown') {
      return null;
    }
    final runes = trimmed.runes.toList(growable: false);
    final builder = StringBuffer();
    var byteLen = 0;
    var runeCount = 0;
    for (final r in runes) {
      if (runeCount >= ProtocolConstants.maxDisplayNameRunes) break;
      final ch = String.fromCharCode(r);
      final chBytes = utf8.encode(ch).length;
      if (byteLen + chBytes > ProtocolConstants.maxDisplayNameUtf8Bytes) break;
      builder.write(ch);
      byteLen += chBytes;
      runeCount++;
    }
    final out = builder.toString().trim();
    return out.isEmpty ? null : out;
  }

  static Uint8List decodeBase64UrlUnpadded(String value) {
    final rem = value.length % 4;
    if (rem == 1) {
      throw const FormatException('Invalid base64url length');
    }
    final padded = rem == 0 ? value : value + ('=' * (4 - rem));
    return base64Url.decode(padded);
  }

  /// Enforces a full 256-bit (32-byte) base64url-encoded cryptographic key/seed.
  static bool isValidSecret256(String value) {
    if (value.length != 43) return false;
    try {
      final bytes = decodeBase64UrlUnpadded(value);
      return bytes.length == 32;
    } catch (_) {
      return false;
    }
  }

  static List<int> _randomBytes(int count) =>
      List<int>.generate(count, (_) => _secureRng.nextInt(256));

  static String generateUuidV4() {
    final bytes = _randomBytes(16);
    bytes[6] = (bytes[6] & 0x0F) | 0x40;
    bytes[8] = (bytes[8] & 0x3F) | 0x80;
    String hex(int start, int end) => bytes
        .sublist(start, end)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
  }

  static String generateDeviceId() => generateUuidV4();

  static String generateTransferId() => generateUuidV4();

  static String generateRoomId() {
    final bytes = _randomBytes(8);
    final suffix = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return 'fota-$suffix';
  }

  static String generatePairKey() =>
      base64UrlEncode(_randomBytes(32)).replaceAll('=', '');

  static String generateDeviceSecret() =>
      base64UrlEncode(_randomBytes(32)).replaceAll('=', '');

  static String generateSigningSeed() =>
      base64UrlEncode(_randomBytes(32)).replaceAll('=', '');

  static String generateAgreementSeed() =>
      base64UrlEncode(_randomBytes(32)).replaceAll('=', '');

  static bool isLoopbackHost(String host) {
    final lower = host.toLowerCase();
    return lower == 'localhost' || lower == '127.0.0.1' || lower == '::1';
  }

  static RelayUrlValidationResult validateRelayUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      return const RelayUrlValidationResult.error('未配置云端中转地址');
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return const RelayUrlValidationResult.error('云端中转地址格式无效');
    }
    if (uri.scheme != 'wss' && uri.scheme != 'ws') {
      return const RelayUrlValidationResult.error('云端中转仅支持 wss:// 或本地 ws://');
    }
    if (uri.scheme == 'ws' && !isLoopbackHost(uri.host)) {
      return const RelayUrlValidationResult.error('公网云端中转必须使用加密协议 wss://');
    }
    if (uri.userInfo.isNotEmpty) {
      return const RelayUrlValidationResult.error('中转地址禁止包含 userinfo 认证信息');
    }
    if (uri.hasQuery || uri.hasFragment) {
      return const RelayUrlValidationResult.error('中转地址禁止在 URL 中携带 Query 或 Fragment');
    }
    return RelayUrlValidationResult.ok(uri);
  }

  /// Derives the HTTP(S) API base URI from a validated WebSocket [rawRelayUrl]
  /// (`wss://` -> `https://`, loopback `ws://` -> `http://`), clearing any path.
  static Uri? deriveHttpApiBaseUri(String rawRelayUrl) {
    final validation = validateRelayUrl(rawRelayUrl);
    if (!validation.isValid) return null;
    final wsUri = validation.uri!;
    final scheme = wsUri.scheme == 'wss' ? 'https' : 'http';
    return Uri(
      scheme: scheme,
      host: wsUri.host,
      port: wsUri.hasPort ? wsUri.port : null,
    );
  }

  AppSettings copyWith({
    String? deviceId,
    String? deviceSecret,
    String? deviceSigningSeed,
    String? deviceName,
    String? roomId,
    String? pairKey,
    String? relayUrl,
    Map<String, TrustedPeer>? trustedPeers,
    TransferRoutePreference? routePreference,
    bool? autoCopyIncomingText,
    bool? clipboardSync,
    bool? minimizeToTray,
    bool? enableGlobalHotkey,
    bool? autoStartOnBoot,
    bool? backgroundKeepAlive,
    String? customReceiveDirectory,
    bool? autoCopyFileToClipboard,
    String? accountEmail,
    String? accountToken,
    String? accountAgreementSeed,
    int? discoveryPort,
    int? httpPort,
  }) {
    return AppSettings(
      deviceId: deviceId ?? this.deviceId,
      deviceSecret: deviceSecret ?? this.deviceSecret,
      deviceSigningSeed: deviceSigningSeed ?? this.deviceSigningSeed,
      deviceName: deviceName ?? this.deviceName,
      roomId: roomId ?? this.roomId,
      pairKey: pairKey ?? this.pairKey,
      relayUrl: relayUrl ?? this.relayUrl,
      trustedPeers: trustedPeers ?? this.trustedPeers,
      routePreference: routePreference ?? this.routePreference,
      autoCopyIncomingText: autoCopyIncomingText ?? this.autoCopyIncomingText,
      clipboardSync: clipboardSync ?? this.clipboardSync,
      minimizeToTray: minimizeToTray ?? this.minimizeToTray,
      enableGlobalHotkey: enableGlobalHotkey ?? this.enableGlobalHotkey,
      autoStartOnBoot: autoStartOnBoot ?? this.autoStartOnBoot,
      backgroundKeepAlive: backgroundKeepAlive ?? this.backgroundKeepAlive,
      customReceiveDirectory:
          customReceiveDirectory ?? this.customReceiveDirectory,
      autoCopyFileToClipboard:
          autoCopyFileToClipboard ?? this.autoCopyFileToClipboard,
      accountEmail: accountEmail ?? this.accountEmail,
      accountToken: accountToken ?? this.accountToken,
      accountAgreementSeed: accountAgreementSeed ?? this.accountAgreementSeed,
      discoveryPort: discoveryPort ?? this.discoveryPort,
      httpPort: httpPort ?? this.httpPort,
    );
  }

  @override
  String toString() =>
      'AppSettings(deviceId: $deviceId, deviceName: $deviceName, roomId: $roomId, '
      'relayUrl: $relayUrl, peers: ${trustedPeers.length}, '
      'accountLoggedIn: ${accountToken.isNotEmpty})';
}
