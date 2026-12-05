import 'dart:math';

class ProtocolConstants {
  static const int protocolVersion = 1;
  static const int defaultDiscoveryPort = 53317;
  static const int defaultHttpPort = 53318;
  static const Duration announceInterval = Duration(seconds: 5);
  static const Duration peerExpiry = Duration(seconds: 18);
}

enum TransferRoutePreference {
  auto,
  lanOnly,
  cloudOnly,
}

class AppSettings {
  const AppSettings({
    required this.deviceId,
    required this.deviceName,
    required this.roomId,
    required this.pairKey,
    required this.relayUrl,
    this.routePreference = TransferRoutePreference.auto,
    this.autoCopyIncomingText = true,
    this.discoveryPort = ProtocolConstants.defaultDiscoveryPort,
    this.httpPort = ProtocolConstants.defaultHttpPort,
  });

  final String deviceId;
  final String deviceName;
  final String roomId;
  final String pairKey;
  final String relayUrl;
  final TransferRoutePreference routePreference;
  final bool autoCopyIncomingText;
  final int discoveryPort;
  final int httpPort;

  static String generateDeviceId() {
    final rng = Random();
    final suffix = List.generate(
      8,
      (_) => rng.nextInt(16).toRadixString(16),
    ).join();
    return 'fota-$suffix';
  }

  AppSettings copyWith({
    String? deviceId,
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
