import 'dart:async';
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

  /// Serializes all read / write / verify / rollback transactions so overlapping
  /// callers can never interleave or roll back over a newer committed state.
  Future<void> _txLock = Future<void>.value();

  Future<T> _runExclusive<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _txLock = _txLock.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  /// Non-secret configuration is stored as ONE atomic JSON snapshot key so
  /// partial multi-key preference writes can never leave inconsistent state.
  static const _kSnapshot = 'fota.v2.settingsSnapshot';

  static const _kPairKey = 'fota.v2.secret.pairKey';
  static const _kDeviceSecret = 'fota.v2.secret.deviceSecret';
  static const _kSigningSeed = 'fota.v2.secret.signingSeed';
  static const _kAccountToken = 'fota.v2.secret.accountToken';
  static const _kAccountAgreementSeed = 'fota.v2.secret.accountAgreementSeed';

  // Legacy (pre-v2 snapshot) keys from earlier Phase 1 builds:
  static const _kLegacyDeviceId = 'fota.deviceId';
  static const _kLegacyDeviceName = 'fota.deviceName';
  static const _kLegacyRoomId = 'fota.roomId';
  static const _kLegacyRelayUrl = 'fota.relayUrl';
  static const _kLegacyRoutePreference = 'fota.routePreference';
  static const _kLegacyAutoCopy = 'fota.autoCopyIncomingText';
  static const _kLegacyPairKey = 'fota.secret.pairKey';
  static const _kLegacyDeviceSecret = 'fota.secret.deviceSecret';

  @override
  Future<AppSettings> loadOrCreate() => _runExclusive(_loadOrCreateUnlocked);

  @override
  Future<void> save(AppSettings settings) =>
      _runExclusive(() => _saveUnlocked(settings));

  @override
  Future<AppSettings> resetCredentials() =>
      _runExclusive(_resetCredentialsUnlocked);

  Future<AppSettings> _loadOrCreateUnlocked() async {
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

    final rawSnapshot = prefs.getString(_kSnapshot);

    String? pairKey;
    String? deviceSecret;
    String? signingSeed;
    String? accountToken;
    String? accountAgreementSeed;
    String? legacyPairKey;
    String? legacyDeviceSecret;
    try {
      pairKey = await _secure.read(_kPairKey);
      deviceSecret = await _secure.read(_kDeviceSecret);
      signingSeed = await _secure.read(_kSigningSeed);
      accountToken = await _secure.read(_kAccountToken);
      accountAgreementSeed = await _secure.read(_kAccountAgreementSeed);
      if (rawSnapshot == null &&
          pairKey == null &&
          deviceSecret == null &&
          signingSeed == null) {
        legacyPairKey = await _secure.read(_kLegacyPairKey);
        legacyDeviceSecret = await _secure.read(_kLegacyDeviceSecret);
      }
    } catch (e) {
      throw SettingsStorageException(
        kind: StorageFailureKind.readError,
        message: '系统安全存储读取失败（未覆盖现有配对密钥，请解锁设备后重试）',
        cause: e,
      );
    }

    if (rawSnapshot == null &&
        pairKey == null &&
        deviceSecret == null &&
        signingSeed == null) {
      final legacyDeviceId = prefs.getString(_kLegacyDeviceId);
      final legacyDeviceName = prefs.getString(_kLegacyDeviceName);
      final legacyRoomId = prefs.getString(_kLegacyRoomId);
      final legacyRelayUrl = prefs.getString(_kLegacyRelayUrl);
      final hasAnyLegacyState = legacyDeviceId != null ||
          legacyDeviceName != null ||
          legacyRoomId != null ||
          legacyRelayUrl != null ||
          prefs.containsKey(_kLegacyRoutePreference) ||
          prefs.containsKey(_kLegacyAutoCopy) ||
          legacyPairKey != null ||
          legacyDeviceSecret != null;

      if (hasAnyLegacyState) {
        final relayCandidate = (legacyRelayUrl ?? '').trim();
        final relayOk = relayCandidate.isEmpty ||
            AppSettings.validateRelayUrl(relayCandidate).isValid;
        final canMigrate = legacyDeviceId != null &&
            AppSettings.isValidIdentifier(legacyDeviceId) &&
            legacyRoomId != null &&
            AppSettings.isValidIdentifier(legacyRoomId) &&
            legacyPairKey != null &&
            AppSettings.isValidSecret256(legacyPairKey) &&
            legacyDeviceSecret != null &&
            AppSettings.isValidSecret256(legacyDeviceSecret) &&
            relayOk;

        if (!canMigrate) {
          throw const SettingsStorageException(
            kind: StorageFailureKind.credentialsMissing,
            message: '检测到旧版配对凭据不满足 v2 安全要求或已缺失，未自动覆盖原有配置；请显式重置本机凭据后重新配对',
          );
        }

        final routeIndex = prefs.getInt(_kLegacyRoutePreference) ?? 0;
        final routePref = (routeIndex >= 0 &&
                routeIndex < TransferRoutePreference.values.length)
            ? TransferRoutePreference.values[routeIndex]
            : TransferRoutePreference.auto;
        final migrated = AppSettings(
          deviceId: legacyDeviceId,
          deviceSecret: legacyDeviceSecret,
          deviceSigningSeed: AppSettings.generateSigningSeed(),
          deviceName: (legacyDeviceName != null &&
                  AppSettings.isValidDisplayName(legacyDeviceName))
              ? legacyDeviceName.trim()
              : PlatformAdapter.defaultDeviceName,
          roomId: legacyRoomId,
          pairKey: legacyPairKey,
          relayUrl: relayCandidate,
          routePreference: routePref,
          autoCopyIncomingText: prefs.getBool(_kLegacyAutoCopy) ?? false,
        );
        await _saveUnlocked(migrated);
        await _purgeLegacyKeys(prefs);
        return migrated;
      }

      final officialRelay = ProtocolConstants.officialRelayUrl.trim();
      final fresh = AppSettings(
        deviceId: AppSettings.generateDeviceId(),
        deviceSecret: AppSettings.generateDeviceSecret(),
        deviceSigningSeed: AppSettings.generateSigningSeed(),
        deviceName: PlatformAdapter.defaultDeviceName,
        roomId: AppSettings.generateRoomId(),
        pairKey: AppSettings.generatePairKey(),
        relayUrl: AppSettings.validateRelayUrl(officialRelay).isValid
            ? officialRelay
            : '',
      );
      await _saveUnlocked(fresh);
      return fresh;
    }

    if (rawSnapshot == null ||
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

    final Map<String, dynamic> snap;
    try {
      final decoded = jsonDecode(rawSnapshot);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Snapshot is not a JSON object');
      }
      snap = decoded;
    } catch (e) {
      throw SettingsStorageException(
        kind: StorageFailureKind.readError,
        message: '本地配置快照损坏',
        cause: e,
      );
    }

    final deviceId = snap['deviceId'];
    final roomId = snap['roomId'];
    if (deviceId is! String ||
        !AppSettings.isValidIdentifier(deviceId) ||
        roomId is! String ||
        !AppSettings.isValidIdentifier(roomId)) {
      throw const SettingsStorageException(
        kind: StorageFailureKind.credentialsMissing,
        message: '本地设备身份或配对组信息不完整',
      );
    }

    final deviceName = snap['deviceName'] as String?;
    final relayUrl = (snap['relayUrl'] as String?) ?? '';
    final routeIndex = (snap['routePreference'] as num?)?.toInt() ?? 0;
    final routePreference =
        (routeIndex >= 0 && routeIndex < TransferRoutePreference.values.length)
            ? TransferRoutePreference.values[routeIndex]
            : TransferRoutePreference.auto;
    final autoCopy = (snap['autoCopyIncomingText'] as bool?) ?? false;
    final clipboardSync = (snap['clipboardSync'] as bool?) ?? true;
    final minimizeToTray = (snap['minimizeToTray'] as bool?) ?? true;
    final enableGlobalHotkey = (snap['enableGlobalHotkey'] as bool?) ?? true;
    final autoStartOnBoot = (snap['autoStartOnBoot'] as bool?) ?? false;
    final backgroundKeepAlive = (snap['backgroundKeepAlive'] as bool?) ?? true;
    final customReceiveDirectory =
        (snap['customReceiveDirectory'] as String?) ?? '';
    final autoCopyFileToClipboard =
        (snap['autoCopyFileToClipboard'] as bool?) ?? false;
    final accountEmail = (snap['accountEmail'] as String?) ?? '';
    final resolvedToken = (accountToken ?? '').trim();
    final resolvedAgreementSeed = (accountAgreementSeed != null &&
            AppSettings.isValidSecret256(accountAgreementSeed))
        ? accountAgreementSeed
        : '';
    final trustedPeers = _decodeTrustedPeers(snap['trustedPeers']);

    return AppSettings(
      deviceId: deviceId,
      deviceSecret: deviceSecret,
      deviceSigningSeed: signingSeed,
      deviceName:
          (deviceName != null && AppSettings.isValidDisplayName(deviceName))
              ? deviceName.trim()
              : PlatformAdapter.defaultDeviceName,
      roomId: roomId,
      pairKey: pairKey,
      relayUrl: relayUrl,
      trustedPeers: trustedPeers,
      routePreference: routePreference,
      autoCopyIncomingText: autoCopy,
      clipboardSync: clipboardSync,
      minimizeToTray: minimizeToTray,
      enableGlobalHotkey: enableGlobalHotkey,
      autoStartOnBoot: autoStartOnBoot,
      backgroundKeepAlive: backgroundKeepAlive,
      customReceiveDirectory: customReceiveDirectory,
      autoCopyFileToClipboard: autoCopyFileToClipboard,
      accountEmail: accountEmail,
      accountToken: resolvedToken,
      accountAgreementSeed: resolvedAgreementSeed,
    );
  }

  Map<String, TrustedPeer> _decodeTrustedPeers(Object? raw) {
    if (raw == null) return const <String, TrustedPeer>{};
    if (raw is! Map<String, dynamic>) {
      throw const SettingsStorageException(
        kind: StorageFailureKind.readError,
        message: '已信任设备列表损坏',
      );
    }
    final out = <String, TrustedPeer>{};
    for (final entry in raw.entries) {
      if (entry.value is! Map<String, dynamic>) continue;
      final peer = TrustedPeer.fromJson(entry.value as Map<String, dynamic>);
      out[peer.deviceId] = peer;
    }
    return Map.unmodifiable(out);
  }

  Future<void> _saveUnlocked(AppSettings settings) async {
    if (!AppSettings.isValidIdentifier(settings.deviceId) ||
        !AppSettings.isValidIdentifier(settings.roomId) ||
        !AppSettings.isValidDisplayName(settings.deviceName) ||
        !AppSettings.isValidSecret256(settings.pairKey) ||
        !AppSettings.isValidSecret256(settings.deviceSecret) ||
        !AppSettings.isValidSecret256(settings.deviceSigningSeed) ||
        (settings.accountAgreementSeed.isNotEmpty &&
            !AppSettings.isValidSecret256(settings.accountAgreementSeed))) {
      throw const SettingsStorageException(
        kind: StorageFailureKind.writeError,
        message: '配置或高熵密钥格式不合法，拒绝写入',
      );
    }

    final SharedPreferences prefs;
    String? prevSnapshot;
    String? prevPairKey;
    String? prevDeviceSecret;
    String? prevSigningSeed;
    String? prevAccountToken;
    String? prevAccountAgreementSeed;
    try {
      prefs = await _prefsProvider();
      prevSnapshot = prefs.getString(_kSnapshot);
      prevPairKey = await _secure.read(_kPairKey);
      prevDeviceSecret = await _secure.read(_kDeviceSecret);
      prevSigningSeed = await _secure.read(_kSigningSeed);
      prevAccountToken = await _secure.read(_kAccountToken);
      prevAccountAgreementSeed = await _secure.read(_kAccountAgreementSeed);
    } catch (e) {
      throw SettingsStorageException(
        kind: StorageFailureKind.writeError,
        message: '无法访问系统安全存储，已保留原配置',
        cause: e,
      );
    }

    final snapshotJson = jsonEncode({
      'v': ProtocolConstants.protocolVersion,
      'deviceId': settings.deviceId,
      'deviceName': settings.deviceName.trim(),
      'roomId': settings.roomId,
      'relayUrl': settings.relayUrl,
      'routePreference': settings.routePreference.index,
      'autoCopyIncomingText': settings.autoCopyIncomingText,
      'clipboardSync': settings.clipboardSync,
      'minimizeToTray': settings.minimizeToTray,
      'enableGlobalHotkey': settings.enableGlobalHotkey,
      'autoStartOnBoot': settings.autoStartOnBoot,
      'backgroundKeepAlive': settings.backgroundKeepAlive,
      'customReceiveDirectory': settings.customReceiveDirectory,
      'autoCopyFileToClipboard': settings.autoCopyFileToClipboard,
      'accountEmail': settings.accountEmail,
      'trustedPeers': settings.trustedPeers.map(
        (k, v) => MapEntry(k, v.toJson()),
      ),
    });

    try {
      await _secure.write(_kPairKey, settings.pairKey);
      await _secure.write(_kDeviceSecret, settings.deviceSecret);
      await _secure.write(_kSigningSeed, settings.deviceSigningSeed);
      if (settings.accountToken.isNotEmpty) {
        await _secure.write(_kAccountToken, settings.accountToken);
      } else {
        await _secure.delete(_kAccountToken);
      }
      if (settings.accountAgreementSeed.isNotEmpty) {
        await _secure.write(
          _kAccountAgreementSeed,
          settings.accountAgreementSeed,
        );
      } else {
        await _secure.delete(_kAccountAgreementSeed);
      }

      final checkPair = await _secure.read(_kPairKey);
      final checkDev = await _secure.read(_kDeviceSecret);
      final checkSig = await _secure.read(_kSigningSeed);
      final checkToken = await _secure.read(_kAccountToken);
      final checkAgree = await _secure.read(_kAccountAgreementSeed);
      final tokenMatch = settings.accountToken.isEmpty
          ? (checkToken == null || checkToken.isEmpty)
          : checkToken == settings.accountToken;
      final agreeMatch = settings.accountAgreementSeed.isEmpty
          ? (checkAgree == null || checkAgree.isEmpty)
          : checkAgree == settings.accountAgreementSeed;
      if (checkPair != settings.pairKey ||
          checkDev != settings.deviceSecret ||
          checkSig != settings.deviceSigningSeed ||
          !tokenMatch ||
          !agreeMatch) {
        throw StateError('Secure storage read-back verification mismatch');
      }

      final ok = await prefs.setString(_kSnapshot, snapshotJson);
      if (!ok) {
        throw StateError('SharedPreferences snapshot write returned false');
      }
    } catch (e) {
      await _rollbackAll(
        prefs: prefs,
        prevSnapshot: prevSnapshot,
        prevPairKey: prevPairKey,
        prevDeviceSecret: prevDeviceSecret,
        prevSigningSeed: prevSigningSeed,
        prevAccountToken: prevAccountToken,
        prevAccountAgreementSeed: prevAccountAgreementSeed,
      );
      throw SettingsStorageException(
        kind: StorageFailureKind.writeError,
        message: '配置与密钥快照保存失败，已完整回滚并保留原配置',
        cause: e,
      );
    }
  }

  Future<void> _rollbackAll({
    required SharedPreferences prefs,
    required String? prevSnapshot,
    required String? prevPairKey,
    required String? prevDeviceSecret,
    required String? prevSigningSeed,
    required String? prevAccountToken,
    required String? prevAccountAgreementSeed,
  }) async {
    try {
      if (prevSnapshot != null) {
        await prefs.setString(_kSnapshot, prevSnapshot);
      } else {
        await prefs.remove(_kSnapshot);
      }
    } catch (_) {}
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
      if (prevAccountToken != null) {
        await _secure.write(_kAccountToken, prevAccountToken);
      } else {
        await _secure.delete(_kAccountToken);
      }
      if (prevAccountAgreementSeed != null) {
        await _secure.write(_kAccountAgreementSeed, prevAccountAgreementSeed);
      } else {
        await _secure.delete(_kAccountAgreementSeed);
      }
    } catch (_) {}
  }

  Future<void> _purgeLegacyKeys(SharedPreferences prefs) async {
    try {
      await prefs.remove(_kLegacyDeviceId);
      await prefs.remove(_kLegacyDeviceName);
      await prefs.remove(_kLegacyRoomId);
      await prefs.remove(_kLegacyRelayUrl);
      await prefs.remove(_kLegacyRoutePreference);
      await prefs.remove(_kLegacyAutoCopy);
      await _secure.delete(_kLegacyPairKey);
      await _secure.delete(_kLegacyDeviceSecret);
    } catch (_) {
      // Best-effort cleanup after v2 snapshot is safely committed.
    }
  }

  Future<AppSettings> _resetCredentialsUnlocked() async {
    final prefs = await _prefsProvider();
    final legacyName = prefs.getString(_kLegacyDeviceName);
    final legacyRelay = (prefs.getString(_kLegacyRelayUrl) ?? '').trim();
    final officialRelay = ProtocolConstants.officialRelayUrl.trim();
    final resolvedRelay = AppSettings.validateRelayUrl(legacyRelay).isValid
        ? legacyRelay
        : (AppSettings.validateRelayUrl(officialRelay).isValid
            ? officialRelay
            : '');
    final fresh = AppSettings(
      deviceId: AppSettings.generateDeviceId(),
      deviceSecret: AppSettings.generateDeviceSecret(),
      deviceSigningSeed: AppSettings.generateSigningSeed(),
      deviceName:
          (legacyName != null && AppSettings.isValidDisplayName(legacyName))
              ? legacyName.trim()
              : PlatformAdapter.defaultDeviceName,
      roomId: AppSettings.generateRoomId(),
      pairKey: AppSettings.generatePairKey(),
      relayUrl: resolvedRelay,
    );
    await _saveUnlocked(fresh);
    await _purgeLegacyKeys(prefs);
    return fresh;
  }
}

class InMemorySettingsStore implements SettingsStore {
  InMemorySettingsStore([this._stored]);

  AppSettings? _stored;

  @override
  Future<AppSettings> loadOrCreate() async {
    final officialRelay = ProtocolConstants.officialRelayUrl.trim();
    _stored ??= AppSettings(
      deviceId: AppSettings.generateDeviceId(),
      deviceSecret: AppSettings.generateDeviceSecret(),
      deviceSigningSeed: AppSettings.generateSigningSeed(),
      deviceName: PlatformAdapter.defaultDeviceName,
      roomId: AppSettings.generateRoomId(),
      pairKey: AppSettings.generatePairKey(),
      relayUrl: AppSettings.validateRelayUrl(officialRelay).isValid
          ? officialRelay
          : '',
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
