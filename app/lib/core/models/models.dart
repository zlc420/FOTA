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

/// Per-device outbound delivery lifecycle status.
enum DeliveryStatus {
  pending,
  submitted,
  delivered,
  failed;

  String get label {
    switch (this) {
      case DeliveryStatus.pending:
        return '待发送';
      case DeliveryStatus.submitted:
        return '云端已提交';
      case DeliveryStatus.delivered:
        return '对端已接收';
      case DeliveryStatus.failed:
        return '发送失败';
    }
  }
}

/// Structured result of an outbound transfer operation, decoupling UI behavior
/// from localized status messages.
class SendResult {
  const SendResult({
    required this.message,
    this.deliveredCount = 0,
    this.submittedCount = 0,
    this.failedCount = 0,
    this.deliveredPeerIds = const <String>[],
  });

  final String message;
  final int deliveredCount;
  final int submittedCount;
  final int failedCount;
  final List<String> deliveredPeerIds;

  /// True only when at least one peer has cryptographically acknowledged receipt
  /// and no targeted peer failed (preventing text loss on partial delivery).
  bool get shouldClearComposer => deliveredCount > 0 && failedCount == 0;
}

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

/// Represents a local file selected via picker or received from Android Share Sheet.
class SharedFileAttachment {
  const SharedFileAttachment({
    required this.path,
    required this.fileName,
    required this.sizeBytes,
    this.mimeType = 'application/octet-stream',
  });

  final String path;
  final String fileName;
  final int sizeBytes;
  final String mimeType;

  bool get isImage => mimeType.toLowerCase().startsWith('image/');

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
}

class ReceivedDiskFile {
  const ReceivedDiskFile({
    required this.fileName,
    required this.filePath,
    required this.sizeBytes,
    required this.modifiedAt,
    this.mimeType = 'application/octet-stream',
  });

  final String fileName;
  final String filePath;
  final int sizeBytes;
  final DateTime modifiedAt;
  final String mimeType;

  bool get isImage => mimeType.toLowerCase().startsWith('image/');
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
    this.deliveryStatus = DeliveryStatus.delivered,
    this.fileName,
    this.fileSize,
    this.mimeType,
    this.savedPath,
    this.completedChunks,
    this.totalChunks,
  });

  final String id;
  final TransferDirection direction;
  final TransferKind kind;
  final TransportChannel channel;
  final String peerName;
  final String content;
  final DateTime createdAt;
  final DeliveryStatus deliveryStatus;
  final String? fileName;
  final int? fileSize;
  final String? mimeType;
  final String? savedPath;
  final int? completedChunks;
  final int? totalChunks;

  TransferRecord copyWith({
    TransportChannel? channel,
    String? peerName,
    DeliveryStatus? deliveryStatus,
    String? savedPath,
    bool clearSavedPath = false,
    int? completedChunks,
    int? totalChunks,
  }) {
    return TransferRecord(
      id: id,
      direction: direction,
      kind: kind,
      channel: channel ?? this.channel,
      peerName: peerName ?? this.peerName,
      content: content,
      createdAt: createdAt,
      deliveryStatus: deliveryStatus ?? this.deliveryStatus,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      savedPath: clearSavedPath ? null : (savedPath ?? this.savedPath),
      completedChunks: completedChunks ?? this.completedChunks,
      totalChunks: totalChunks ?? this.totalChunks,
    );
  }
}
