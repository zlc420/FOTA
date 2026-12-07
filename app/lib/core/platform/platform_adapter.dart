import 'dart:io';

import '../models/models.dart';

/// Platform abstraction designed for Android, Windows, iOS, and macOS.
///
/// Phase 1 actively targets Android and Windows while keeping iOS and macOS
/// hooks ready for Phase 3.
class PlatformAdapter {
  const PlatformAdapter._();

  static DevicePlatform get currentPlatform {
    if (Platform.isAndroid) return DevicePlatform.android;
    if (Platform.isWindows) return DevicePlatform.windows;
    if (Platform.isIOS) return DevicePlatform.ios;
    if (Platform.isMacOS) return DevicePlatform.macos;
    return DevicePlatform.other;
  }

  static bool _isUnhelpfulHostname(String value) {
    final lower = value.trim().toLowerCase();
    return lower.isEmpty ||
        lower == 'localhost' ||
        lower == '127.0.0.1' ||
        lower == '::1' ||
        lower == 'unknown';
  }

  static String get defaultDeviceName {
    try {
      final envComputer = Platform.environment['COMPUTERNAME']?.trim();
      if (envComputer != null && !_isUnhelpfulHostname(envComputer)) {
        return envComputer;
      }
      final envHost = Platform.environment['HOSTNAME']?.trim();
      if (envHost != null && !_isUnhelpfulHostname(envHost)) {
        return envHost;
      }
      final host = Platform.localHostname.trim();
      if (!_isUnhelpfulHostname(host)) {
        return host;
      }
    } catch (_) {}
    switch (currentPlatform) {
      case DevicePlatform.android:
        return 'Android 手机';
      case DevicePlatform.windows:
        return 'Windows 电脑';
      case DevicePlatform.ios:
        return 'iPhone';
      case DevicePlatform.macos:
        return 'Mac';
      case DevicePlatform.other:
        return 'FOTA 设备';
    }
  }

  /// Desktop platforms (Windows / macOS) will support system tray & hotkeys.
  static bool get supportsDesktopTray =>
      Platform.isWindows || Platform.isMacOS;

  /// Mobile platforms (Android / iOS) will support OS share sheet integration.
  static bool get supportsMobileShareSheet =>
      Platform.isAndroid || Platform.isIOS;
}
