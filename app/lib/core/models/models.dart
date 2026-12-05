enum DevicePlatform {
  android,
  windows,
  ios,
  macos,
  other;

  static DevicePlatform fromWire(String? value) {
    switch (value?.toLowerCase()) {
      case 'android':
        return DevicePlatform.android;
      case 'windows':
        return DevicePlatform.windows;
      case 'ios':
        return DevicePlatform.ios;
      case 'macos':
        return DevicePlatform.macos;
      default:
        return DevicePlatform.other;
    }
  }

  String get wireName => name;

  String get label {
    switch (this) {
      case DevicePlatform.android:
        return 'Android';
      case DevicePlatform.windows:
        return 'Windows';
      case DevicePlatform.ios:
        return 'iOS';
      case DevicePlatform.macos:
        return 'macOS';
      case DevicePlatform.other:
        return 'Device';
    }
  }
}

enum TransportChannel {
  lan,
  cloud;

  String get label => this == TransportChannel.lan ? '局域网直连' : '云端中转';
}

enum TransferDirection { sent, received }

enum TransferKind { text, file }

class PeerDevice {
  const PeerDevice({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    this.lanAddress,
    this.lanPort,
    this.lanLastSeen,
    this.cloudOnline = false,
  });

  final String deviceId;
  final String deviceName;
  final DevicePlatform platform;
  final String? lanAddress;
  final int? lanPort;
  final DateTime? lanLastSeen;
  final bool cloudOnline;

  bool get isLanReachable => lanAddress != null && lanPort != null;

  PeerDevice copyWith({
    String? deviceName,
    DevicePlatform? platform,
    String? lanAddress,
    int? lanPort,
    DateTime? lanLastSeen,
    bool? cloudOnline,
    bool clearLan = false,
  }) {
    return PeerDevice(
      deviceId: deviceId,
      deviceName: deviceName ?? this.deviceName,
      platform: platform ?? this.platform,
      lanAddress: clearLan ? null : (lanAddress ?? this.lanAddress),
      lanPort: clearLan ? null : (lanPort ?? this.lanPort),
      lanLastSeen: clearLan ? null : (lanLastSeen ?? this.lanLastSeen),
      cloudOnline: cloudOnline ?? this.cloudOnline,
    );
  }
}

class TransferRecord {
  const TransferRecord({
    required this.id,
    required this.direction,
    required this.kind,
    required this.channel,
    required this.peerName,
    required this.content,
    required this.createdAt,
    this.fileName,
    this.fileSize,
  });

  final String id;
  final TransferDirection direction;
  final TransferKind kind;
  final TransportChannel channel;
  final String peerName;
  final String content;
  final DateTime createdAt;
  final String? fileName;
  final int? fileSize;
}
