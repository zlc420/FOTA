import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';
import '../platform/platform_adapter.dart';

enum StorageFailureKind {
  readError,
  writeError,
  credentialsMissing,
}

class SettingsStorageException implements Exception {
  const SettingsStorageException({
    required this.kind,
    required this.message,
    this.cause,
  });

  final StorageFailureKind kind;
  final String message;
  final Object? cause;

  @override
  String toString() => 'SettingsStorageException($kind): $message';
}

abstract class SecureKvBackend {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class FlutterSecureKvBackend implements SecureKvBackend {
  const FlutterSecureKvBackend([
    this._storage = const FlutterSecureStorage(),
  ]);

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// Persistence contract for stable device identity, trusted peers, and secret keys.
abstract class SettingsStore {
  Future<AppSettings> loadOrCreate();
  Future<void> save(AppSettings settings);
  Future<AppSettings> resetCredentials();
}

class SecureSettingsStore implements SettingsStore {
  SecureSettingsStore({
    SecureKvBackend? secureBackend,
    Future<SharedPreferences> Function()? prefsProvider,
  })  : _secure = secureBackend ?? const FlutterSecureKvBackend(),
        _prefsProvider = prefsProvider ?? SharedPreferences.getInstance;

  final SecureKvBackend _secure;
  final Future<SharedPreferences> Function() _prefsProvider;

  static const _kInitialized = 'fota.v2.initialized';
  static const _kDeviceId = 'fota.v2.deviceId';
  static const _kDeviceName = 'fota.v2.deviceName';
  static const _kRoomId = 'fota.v2.roomId';
  static const _kRelayUrl = 'fota.v2.relayUrl';
  static const _kRoutePreference = 'fota.v2.routePreference';
  static const _kAutoCopy = 'fota.v2.autoCopyIncomingText';
  static const _kTrustedPeers = 'fota.v2.trustedPeers';

  static const _kPairKey = 'fota.v2.secret.pairKey';
  static const _kDeviceSecret = 'fota.v2.secret.deviceSecret';
  static const _kSigningSeed = 'fota.v2.secret.signingSeed';

  @override
  Future<AppSettings> loadOrCreate() async {
    final SharedPreferences prefs;
    try {
      prefs = await _prefsProvider();
    } catch (e) {
      throw SettingsStorageException(
        kind: StorageFailureKind.readError,
        message: '本地配置存储读取失败',
        cause: e,
      );
    }

    final initialized = prefs.getBool(_kInitialized) ?? false;

    String? pairKey;
    String? deviceSecret;
    String? signingSeed;
    try {
      pairKey = await _secure.read(_kPairKey);
      deviceSecret = await _secure.read(_kDeviceSecret);
      signingSeed = await _secure.read(_kSigningSeed);
    } catch (e) {
      throw SettingsStorageException(
        kind: StorageFailureKind.readError,
        message: '系统安全存储读取失败（未覆盖现有配对密钥，请解锁设备后重试）',
        cause: e,
      );
    }

    if (!initialized &&
        pairKey == null &&
        deviceSecret == null &&
        signingSeed == null) {
      // Fresh installation: generate cryptographic identity & group key and commit atomically.
      final fresh = AppSettings(
        deviceId: AppSettings.generateDeviceId(),
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: PlatformAdapter.defaultDeviceName,
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: '',
      );
      await save(fresh);
      return fresh;
    }

    // Already initialized (or partial restore): verify credentials exist and are valid.
    final deviceId = prefs.getString(_kDeviceId);
    final roomId = prefs.getString(_kRoomId);
    if (deviceId == null ||
        !AppSettings.isValidIdentifier(deviceId) ||
        roomId == null ||
        !AppSettings.isValidIdentifier(roomId) ||
        pairKey == null ||
        !AppSettings.isValidSecret256(pairKey) ||
        deviceSecret == null ||
        !AppSettings.isValidSecret256(deviceSecret) ||
        signingSeed == null ||
        !AppSettings.isValidSecret256(signingSeed)) {
      throw const SettingsStorageException(
        kind: StorageFailureKind.credentialsMissing,
        message: '检测到系统安全凭据缺失或备份恢复不完整，未自动更换密钥；请显式重置凭据或重新导入配对邀请',
      );
    }

    final deviceName = prefs.getString(_kDeviceName);
    final relayUrl = prefs.getString(_kRelayUrl) ?? '';
    final routeIndex = prefs.getInt(_kRoutePreference) ?? 0;
    final routePreference =
        (routeIndex >= 0 && routeIndex < TransferRoutePreference.values.length)
            ? TransferRoutePreference.values[routeIndex]
            : TransferRoutePreference.auto;
    final autoCopy = prefs.getBool(_kAutoCopy) ?? false;
    final trustedPeers = _decodeTrustedPeers(prefs.getString(_kTrustedPeers));

    return AppSettings(
      deviceId: deviceId,
      deviceSecret: deviceSecret,
      deviceSigningSeed: signingSeed,
      deviceName: (deviceName != null && deviceName.trim().isNotEmpty)
          ? deviceName
          : PlatformAdapter.defaultDeviceName,
      roomId: roomId,
      pairKey: pairKey,
      relayUrl: relayUrl,
      trustedPeers: trustedPeers,
      routePreference: routePreference,
      autoCopyIncomingText: autoCopy,
    );
  }

  Map<String, TrustedPeer> _decodeTrustedPeers(String? raw) {
    if (raw == null || raw.isEmpty) return const <String, TrustedPeer>{};
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const SettingsStorageException(
        kind: StorageFailureKind.readError,
        message: '已信任设备列表损坏',
      );
    }
    final out = <String, TrustedPeer>{};
    for (final entry in decoded.entries) {
      if (entry.value is! Map<String, dynamic>) continue;
      final peer = TrustedPeer.fromJson(entry.value as Map<String, dynamic>);
      out[peer.deviceId] = peer;
    }
    return Map.unmodifiable(out);
  }

  @override
  Future<void> save(AppSettings settings) async {
    if (!AppSettings.isValidIdentifier(settings.deviceId) ||
        !AppSettings.isValidIdentifier(settings.roomId) ||
        !AppSettings.isValidSecret256(settings.pairKey) ||
        !AppSettings.isValidSecret256(settings.deviceSecret) ||
        !AppSettings.isValidSecret256(settings.deviceSigningSeed)) {
      throw const SettingsStorageException(
        kind: StorageFailureKind.writeError,
        message: '配置或高熵密钥格式不合法，拒绝写入',
      );
    }

    final SharedPreferences prefs;
    String? prevPairKey;
    String? prevDeviceSecret;
    String? prevSigningSeed;
    try {
      prefs = await _prefsProvider();
      prevPairKey = await _secure.read(_kPairKey);
      prevDeviceSecret = await _secure.read(_kDeviceSecret);
      prevSigningSeed = await _secure.read(_kSigningSeed);
    } catch (e) {
      throw SettingsStorageException(
        kind: StorageFailureKind.writeError,
        message: '无法访问系统安全存储，已保留原配置',
        cause: e,
      );
    }

    // Step 1: Write secrets to OS secure storage first and verify read-back.
    try {
      await _secure.write(_kPairKey, settings.pairKey);
      await _secure.write(_kDeviceSecret, settings.deviceSecret);
      await _secure.write(_kSigningSeed, settings.deviceSigningSeed);

      final checkPair = await _secure.read(_kPairKey);
      final checkDev = await _secure.read(_kDeviceSecret);
      final checkSig = await _secure.read(_kSigningSeed);
      if (checkPair != settings.pairKey ||
          checkDev != settings.deviceSecret ||
          checkSig != settings.deviceSigningSeed) {
        throw StateError('Secure storage read-back verification mismatch');
      }
    } catch (e) {
      await _rollbackSecrets(prevPairKey, prevDeviceSecret, prevSigningSeed);
      throw SettingsStorageException(
        kind: StorageFailureKind.writeError,
        message: '安全存储写入失败，已回滚并保留原配置',
        cause: e,
      );
    }

    // Step 2: Commit non-secret preferences snapshot. Roll back secrets on failure.
    try {
      final peersJson = jsonEncode(
        settings.trustedPeers.map((k, v) => MapEntry(k, v.toJson())),
      );
      final ok = await prefs.setString(_kDeviceId, settings.deviceId) &&
          await prefs.setString(_kDeviceName, settings.deviceName) &&
          await prefs.setString(_kRoomId, settings.roomId) &&
          await prefs.setString(_kRelayUrl, settings.relayUrl) &&
          await prefs.setInt(
            _kRoutePreference,
            settings.routePreference.index,
          ) &&
          await prefs.setBool(_kAutoCopy, settings.autoCopyIncomingText) &&
          await prefs.setString(_kTrustedPeers, peersJson) &&
          await prefs.setBool(_kInitialized, true);
      if (!ok) {
        throw StateError('SharedPreferences returned false');
      }
    } catch (e) {
      await _rollbackSecrets(prevPairKey, prevDeviceSecret, prevSigningSeed);
      throw SettingsStorageException(
        kind: StorageFailureKind.writeError,
        message: '本地配置快照提交失败，已回滚并保留原配置',
        cause: e,
      );
    }
  }

  Future<void> _rollbackSecrets(
    String? prevPairKey,
    String? prevDeviceSecret,
    String? prevSigningSeed,
  ) async {
    try {
      if (prevPairKey != null) {
        await _secure.write(_kPairKey, prevPairKey);
      } else {
        await _secure.delete(_kPairKey);
      }
      if (prevDeviceSecret != null) {
        await _secure.write(_kDeviceSecret, prevDeviceSecret);
      } else {
        await _secure.delete(_kDeviceSecret);
      }
      if (prevSigningSeed != null) {
        await _secure.write(_kSigningSeed, prevSigningSeed);
      } else {
        await _secure.delete(_kSigningSeed);
      }
    } catch (_) {
      // Best-effort rollback.
    }
  }

  @override
  Future<AppSettings> resetCredentials() async {
    final fresh = AppSettings(
      deviceId: AppSettings.generateDeviceId(),
      deviceSecret: AppSettings.generateDeviceSecret(),
      deviceSigningSeed: AppSettings.generateSigningSeed(),
      deviceName: PlatformAdapter.defaultDeviceName,
      roomId: AppSettings.generateRoomId(),
      pairKey: AppSettings.generatePairKey(),
      relayUrl: '',
    );
    await save(fresh);
    return fresh;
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
      deviceSigningSeed: AppSettings.generateSigningSeed(),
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

  @override
  Future<AppSettings> resetCredentials() async {
    _stored = null;
    return loadOrCreate();
  }
}
