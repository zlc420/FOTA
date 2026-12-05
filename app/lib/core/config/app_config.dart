import 'dart:convert';
import 'dart:math';

class ProtocolConstants {
  static const int protocolVersion = 2;
  static const int defaultDiscoveryPort = 53317;
  static const int defaultHttpPort = 53318;
  static const int maxLanBodyBytes = 1 * 1024 * 1024; // 1 MiB
  static const int maxHistoryItems = 100;
  static const Duration announceInterval = Duration(seconds: 5);
  static const Duration peerExpiry = Duration(seconds: 15);
  static const Duration messageFreshnessWindow = Duration(minutes: 5);
  static const Duration dedupRetentionWindow = Duration(minutes: 10);
}

enum TransferRoutePreference {
  auto,
  lanOnly,
  cloudOnly,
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
    required this.deviceName,
    required this.roomId,
    required this.pairKey,
    required this.relayUrl,
    this.routePreference = TransferRoutePreference.auto,
    this.autoCopyIncomingText = false,
    this.discoveryPort = ProtocolConstants.defaultDiscoveryPort,
    this.httpPort = ProtocolConstants.defaultHttpPort,
  });

  final String deviceId;
  final String deviceSecret;
  final String deviceName;
  final String roomId;
  final String pairKey;
  final String relayUrl;
  final TransferRoutePreference routePreference;
  final bool autoCopyIncomingText;
  final int discoveryPort;
  final int httpPort;

  static final Random _secureRng = Random.secure();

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
    final bytes = _randomBytes(6);
    final suffix = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return 'fota-$suffix';
  }

  static String generatePairKey() =>
      base64UrlEncode(_randomBytes(32)).replaceAll('=', '');

  static String generateDeviceSecret() =>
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
    if (uri.hasQuery) {
      return const RelayUrlValidationResult.error('中转地址不能在 URL Query 中携带参数');
    }
    return RelayUrlValidationResult.ok(uri);
  }

  AppSettings copyWith({
    String? deviceId,
    String? deviceSecret,
    String? deviceName,
    String? roomId,
    String? pairKey,
    String? relayUrl,
    TransferRoutePreference? routePreference,
    bool? autoCopyIncomingText,
    int? discoveryPort,
    int? httpPort,
  }) {
    return AppSettings(
      deviceId: deviceId ?? this.deviceId,
      deviceSecret: deviceSecret ?? this.deviceSecret,
      deviceName: deviceName ?? this.deviceName,
      roomId: roomId ?? this.roomId,
      pairKey: pairKey ?? this.pairKey,
      relayUrl: relayUrl ?? this.relayUrl,
      routePreference: routePreference ?? this.routePreference,
      autoCopyIncomingText: autoCopyIncomingText ?? this.autoCopyIncomingText,
      discoveryPort: discoveryPort ?? this.discoveryPort,
      httpPort: httpPort ?? this.httpPort,
    );
  }
}
