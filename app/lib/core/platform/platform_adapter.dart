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

  static String get defaultDeviceName {
    try {
      final host = Platform.localHostname.trim();
      if (host.isNotEmpty) return host;
    } catch (_) {}
    return 'FOTA-${currentPlatform.label}';
  }

  /// Desktop platforms (Windows / macOS) will support system tray & hotkeys.
  static bool get supportsDesktopTray =>
      Platform.isWindows || Platform.isMacOS;

  /// Mobile platforms (Android / iOS) require background radio/battery conservation
  /// and OS share sheet integration.
  static bool get isMobile => Platform.isAndroid || Platform.isIOS;

  /// Mobile platforms (Android / iOS) will support OS share sheet integration.
  static bool get supportsMobileShareSheet => isMobile;
}
