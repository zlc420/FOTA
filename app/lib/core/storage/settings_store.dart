import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';
import '../platform/platform_adapter.dart';

/// Persistence contract for stable device identity, settings, and secret pairing keys.
abstract class SettingsStore {
  Future<AppSettings> loadOrCreate();
  Future<void> save(AppSettings settings);
}

class SecureSettingsStore implements SettingsStore {
  SecureSettingsStore({
    FlutterSecureStorage? secureStorage,
  }) : _secureStorage = secureStorage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _secureStorage;

  static const _kDeviceId = 'fota.deviceId';
  static const _kDeviceName = 'fota.deviceName';
  static const _kRoomId = 'fota.roomId';
  static const _kRelayUrl = 'fota.relayUrl';
  static const _kRoutePreference = 'fota.routePreference';
  static const _kAutoCopy = 'fota.autoCopyIncomingText';
  static const _kPairKey = 'fota.secret.pairKey';
  static const _kDeviceSecret = 'fota.secret.deviceSecret';

  @override
  Future<AppSettings> loadOrCreate() async {
    final prefs = await SharedPreferences.getInstance();
    var needsSave = false;

    var deviceId = prefs.getString(_kDeviceId);
    if (deviceId == null || deviceId.isEmpty) {
      deviceId = AppSettings.generateDeviceId();
      needsSave = true;
    }

    var deviceName = prefs.getString(_kDeviceName);
    if (deviceName == null || deviceName.isEmpty) {
      deviceName = PlatformAdapter.defaultDeviceName;
      needsSave = true;
    }

    var roomId = prefs.getString(_kRoomId);
    if (roomId == null || roomId.isEmpty) {
      roomId = AppSettings.generateRoomId();
      needsSave = true;
    }

    final relayUrl = prefs.getString(_kRelayUrl) ?? '';
    final routeIndex = prefs.getInt(_kRoutePreference) ?? 0;
    final routePreference =
        (routeIndex >= 0 && routeIndex < TransferRoutePreference.values.length)
            ? TransferRoutePreference.values[routeIndex]
            : TransferRoutePreference.auto;
    final autoCopy = prefs.getBool(_kAutoCopy) ?? false;

    String? pairKey;
    String? deviceSecret;
    try {
      pairKey = await _secureStorage.read(key: _kPairKey);
      deviceSecret = await _secureStorage.read(key: _kDeviceSecret);
    } catch (_) {
      // Fallback handled below if secure storage is unavailable in headless Linux CI.
    }

    if (pairKey == null || pairKey.length < 12) {
      pairKey = AppSettings.generatePairKey();
      needsSave = true;
    }
    if (deviceSecret == null || deviceSecret.length < 12) {
      deviceSecret = AppSettings.generateDeviceSecret();
      needsSave = true;
    }

    final settings = AppSettings(
      deviceId: deviceId,
      deviceSecret: deviceSecret,
      deviceName: deviceName,
      roomId: roomId,
      pairKey: pairKey,
      relayUrl: relayUrl,
      routePreference: routePreference,
      autoCopyIncomingText: autoCopy,
    );

    if (needsSave) {
      await save(settings);
    }
    return settings;
  }

  @override
  Future<void> save(AppSettings settings) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kDeviceId, settings.deviceId);
    await prefs.setString(_kDeviceName, settings.deviceName);
    await prefs.setString(_kRoomId, settings.roomId);
    await prefs.setString(_kRelayUrl, settings.relayUrl);
    await prefs.setInt(_kRoutePreference, settings.routePreference.index);
    await prefs.setBool(_kAutoCopy, settings.autoCopyIncomingText);

    try {
      await _secureStorage.write(key: _kPairKey, value: settings.pairKey);
      await _secureStorage.write(
        key: _kDeviceSecret,
        value: settings.deviceSecret,
      );
    } catch (_) {
      // Ignore secure storage write errors on unsupported platforms.
    }
  }
}

class InMemorySettingsStore implements SettingsStore {
  InMemorySettingsStore([this._stored]);

  AppSettings? _stored;

  @override
  Future<AppSettings> loadOrCreate() async {
    _stored ??= AppSettings(
      deviceId: AppSettings.generateDeviceId(),
      deviceSecret: AppSettings.generateDeviceSecret(),
      deviceName: PlatformAdapter.defaultDeviceName,
      roomId: AppSettings.generateRoomId(),
      pairKey: AppSettings.generatePairKey(),
      relayUrl: '',
    );
    return _stored!;
  }

  @override
  Future<void> save(AppSettings settings) async {
    _stored = settings;
  }
}
