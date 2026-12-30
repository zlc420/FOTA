import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import '../../services/file_transfer/file_transfer_manager.dart';
import '../config/app_config.dart';
import '../models/models.dart';

/// Injectable platform bridge for OS-native capabilities:
/// - Android `WifiManager.MulticastLock` acquisition/release for reliable LAN UDP discovery
/// - Android `Intent.ACTION_SEND` (`text/*` & `content://` image/file streams) intake
/// - Native file picker (`ACTION_OPEN_DOCUMENT` on Android, `GetOpenFileNameW` on Windows)
/// - Windows desktop system tray (`Shell_NotifyIconW`), close-to-tray, and global hotkey (`Ctrl+Alt+S`)
/// - Clipboard sync triggers (`WM_CLIPBOARDUPDATE` on Windows, window focus on Android)
abstract class PlatformBridge {
  Future<String?> getNativeDeviceName();
  Future<void> acquireMulticastLock();
  Future<void> releaseMulticastLock();
  Future<String?> pollSharedText();
  Stream<String> get sharedTextStream;

  Future<SharedFileAttachment?> pollSharedFile();
  Stream<SharedFileAttachment> get sharedFileStream;
  Stream<List<SharedFileAttachment>> get sharedFilesBatchStream;
  Stream<String> get shareIntakeRejectionStream;

  Future<SharedFileAttachment?> pickFile({
    PickFileKind kind = PickFileKind.any,
  });
  Future<String> getDefaultReceiveDirectory();
  Future<List<ReceivedDiskFile>> listReceivedFiles({String custom = ''});
  Future<bool> deleteReceivedFile(String sourcePath, {String custom = ''});
  Future<bool> exportOrRevealReceivedFile({
    required String sourcePath,
    required String suggestedName,
    required String mimeType,
  });

  Future<void> configureDesktopIntegration({
    required bool minimizeToTray,
    required bool enableGlobalHotkey,
  });
  Future<void> showMainWindow();
  Stream<void> get quickSendHotkeyStream;
  Stream<void> get trayQuickSendStream;
  Stream<void> get quickTileClipboardStream;
  Future<bool> pollQuickTileClipboard();
  Future<bool> requestAddQuickSettingsTile();
  Future<bool> openAppAutoStartSettings();
  Future<bool> configureAutoStart({
    required bool enabled,
    bool requestPermission = false,
  });
  Future<bool> configureBackgroundKeepAlive({required bool enabled});
  Future<bool> isBatteryOptimizationIgnored();
  Future<bool> requestIgnoreBatteryOptimization();

  /// Fires when the local clipboard may contain newly copied text: on Windows
  /// for every `WM_CLIPBOARDUPDATE`, on Android whenever FOTA's window gains
  /// focus (Android 10+ forbids background clipboard reads).
  Stream<void> get clipboardCheckStream;

  // v0.4 presence & smart transfer notifications
  Future<bool> hasNotificationPermission();
  Future<bool> requestNotificationPermission();
  Future<bool> isUserScreenIdle();
  Future<bool> isMainWindowVisible();
  Future<bool> showTransferNotification({
    required String id,
    required String title,
    required String body,
  });
  Stream<String> get notificationTapStream;
  Future<String?> pollNotificationTap();

  // v0.4 custom receive directory & temp cache
  Future<String?> pickReceiveDirectory();
  Future<String> getEffectiveReceiveDirectory({String custom = ''});
  Future<String> describeReceiveDirectory({String custom = ''});
  Future<String?> mirrorToCustomDirectory({
    required String sourcePath,
    required String fileName,
    required String mimeType,
    required String treeUri,
  });
  Future<String?> publishToPublicDirectory({
    required String sourcePath,
    required String fileName,
    required String mimeType,
  });
  Future<int> getNativeTempCacheBytes();
  Future<int> clearNativeTempCache({
    List<String> protectedPaths = const <String>[],
  });

  // v0.4 file clipboard read/write
  Future<bool> writeFileToClipboard({
    required String path,
    required String mimeType,
  });
  Future<ClipboardPayload?> readClipboardPayload({
    bool materializeFile = true,
  });

  void dispose();
}

String _extractBaseName(String path) {
  final normalized = path.replaceAll('\\', '/');
  final idx = normalized.lastIndexOf('/');
  return idx < 0 ? normalized : normalized.substring(idx + 1);
}

Future<List<ReceivedDiskFile>> scanReceivedDirectory(String dirPath) async {
  try {
    final dir = Directory(dirPath);
    if (!await dir.exists()) {
      return const <ReceivedDiskFile>[];
    }
    final canonicalDir = await dir.resolveSymbolicLinks();
    final items = <ReceivedDiskFile>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = _extractBaseName(entity.path);
      if (name.isEmpty || name.startsWith('.')) {
        continue;
      }
      final entityType =
          await FileSystemEntity.type(entity.path, followLinks: false);
      if (entityType != FileSystemEntityType.file) {
        continue;
      }
      final canonicalFile = await entity.resolveSymbolicLinks();
      if (File(canonicalFile).parent.path != canonicalDir) {
        continue;
      }
      final stat = await entity.stat();
      items.add(
        ReceivedDiskFile(
          fileName: name,
          filePath: entity.path,
          sizeBytes: stat.size,
          modifiedAt: stat.modified,
          mimeType: FilePathSafety.normalizeMimeType(name),
        ),
      );
    }
    items.sort((a, b) {
      final cmp = b.modifiedAt.compareTo(a.modifiedAt);
      return cmp != 0 ? cmp : a.fileName.compareTo(b.fileName);
    });
    return List<ReceivedDiskFile>.unmodifiable(items);
  } catch (_) {
    return const <ReceivedDiskFile>[];
  }
}

Future<bool> deleteFileInReceivedDirectory({
  required String dirPath,
  required String targetFilePath,
}) async {
  try {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return false;
    final canonicalDir = await dir.resolveSymbolicLinks();
    final name = _extractBaseName(targetFilePath);
    if (name.isEmpty || name.startsWith('.')) {
      return false;
    }
    final entityType =
        await FileSystemEntity.type(targetFilePath, followLinks: false);
    if (entityType != FileSystemEntityType.file) {
      return false;
    }
    final file = File(targetFilePath);
    final canonicalFile = await file.resolveSymbolicLinks();
    if (File(canonicalFile).parent.path != canonicalDir) {
      return false;
    }
    await file.delete();
    return true;
  } catch (_) {
    return false;
  }
}

class MethodChannelPlatformBridge implements PlatformBridge {
  MethodChannelPlatformBridge({
    MethodChannel? channel,
    bool? isAndroidOverride,
    bool? isWindowsOverride,
  })  : _channel = channel ?? const MethodChannel(channelName),
        _isAndroid = isAndroidOverride ?? Platform.isAndroid,
        _isWindows = isWindowsOverride ?? Platform.isWindows {
    if (_isAndroid || _isWindows) {
      _channel.setMethodCallHandler(_handleNativeCall);
    }
  }

  static const String channelName = 'com.fota.fota_app/platform';

  final MethodChannel _channel;
  final bool _isAndroid;
  final bool _isWindows;

  final StreamController<String> _sharedTextController =
      StreamController<String>.broadcast();
  final StreamController<SharedFileAttachment> _sharedFileController =
      StreamController<SharedFileAttachment>.broadcast();
  final StreamController<List<SharedFileAttachment>>
      _sharedFilesBatchController =
      StreamController<List<SharedFileAttachment>>.broadcast();
  final StreamController<String> _shareRejectionController =
      StreamController<String>.broadcast();
  final StreamController<void> _quickSendHotkeyController =
      StreamController<void>.broadcast();
  final StreamController<void> _trayQuickSendController =
      StreamController<void>.broadcast();
  final StreamController<void> _quickTileClipboardController =
      StreamController<void>.broadcast();
  final StreamController<void> _clipboardCheckController =
      StreamController<void>.broadcast();
  final StreamController<String> _notificationTapController =
      StreamController<String>.broadcast();

  bool _disposed = false;
  Future<String?>? _inFlightTextPoll;
  Future<SharedFileAttachment?>? _inFlightFilePoll;
  bool _filePollDirty = false;

  @override
  Stream<String> get sharedTextStream => _sharedTextController.stream;

  @override
  Stream<SharedFileAttachment> get sharedFileStream =>
      _sharedFileController.stream;

  @override
  Stream<List<SharedFileAttachment>> get sharedFilesBatchStream =>
      _sharedFilesBatchController.stream;

  @override
  Stream<String> get shareIntakeRejectionStream =>
      _shareRejectionController.stream;

  @override
  Stream<void> get quickSendHotkeyStream => _quickSendHotkeyController.stream;

  @override
  Stream<void> get trayQuickSendStream => _trayQuickSendController.stream;

  @override
  Stream<void> get quickTileClipboardStream =>
      _quickTileClipboardController.stream;

  @override
  Stream<void> get clipboardCheckStream => _clipboardCheckController.stream;

  @override
  Stream<String> get notificationTapStream => _notificationTapController.stream;

  void _emitShareRejection(String rawReason) {
    final trimmed = rawReason.trim();
    if (trimmed.isEmpty || _shareRejectionController.isClosed) return;
    if (trimmed.startsWith('FILE_TOO_LARGE:')) {
      final count = int.tryParse(trimmed.substring('FILE_TOO_LARGE:'.length));
      _shareRejectionController.add(
        count != null && count > 1
            ? '$count 个文件超过单文件上限，无法发送'
            : '文件超过单文件上限，无法发送',
      );
      return;
    }
    _shareRejectionController.add(trimmed);
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (_disposed) return null;
    switch (call.method) {
      case 'onSharedTextAvailable':
        await pollSharedText();
        break;
      case 'onSharedText':
        if (call.arguments is String) {
          _emitSanitizedText(call.arguments as String);
        }
        break;
      case 'onSharedFileAvailable':
        await pollSharedFile();
        break;
      case 'onShareIntakeRejected':
        if (call.arguments is String) {
          _emitShareRejection(call.arguments as String);
        }
        break;
      case 'onQuickSendHotkey':
        if (!_quickSendHotkeyController.isClosed) {
          _quickSendHotkeyController.add(null);
        }
        break;
      case 'onTrayQuickSend':
        if (!_trayQuickSendController.isClosed) {
          _trayQuickSendController.add(null);
        }
        break;
      case 'onQuickTileClipboardSend':
        if (!_quickTileClipboardController.isClosed) {
          _quickTileClipboardController.add(null);
        }
        break;
      case 'onClipboardChanged':
      case 'onWindowFocused':
        if (!_clipboardCheckController.isClosed) {
          _clipboardCheckController.add(null);
        }
        break;
      case 'onNotificationTapped':
        String? tappedId;
        if (call.arguments is Map) {
          final raw = (call.arguments as Map)['id'];
          if (raw is String && raw.trim().isNotEmpty) {
            tappedId = raw.trim();
          }
        } else if (call.arguments is String &&
            (call.arguments as String).trim().isNotEmpty) {
          tappedId = (call.arguments as String).trim();
        }
        if (tappedId != null) {
          _emitNotificationTap(tappedId);
        }
        break;
    }
    return null;
  }

  String? _lastNotificationTapId;
  DateTime? _lastNotificationTapAt;

  void _emitNotificationTap(String rawId) {
    final trimmed = rawId.trim();
    if (trimmed.isEmpty || _notificationTapController.isClosed) return;
    final now = DateTime.now();
    if (_lastNotificationTapId == trimmed &&
        _lastNotificationTapAt != null &&
        now.difference(_lastNotificationTapAt!) < const Duration(seconds: 2)) {
      return;
    }
    _lastNotificationTapId = trimmed;
    _lastNotificationTapAt = now;
    _notificationTapController.add(trimmed);
  }

  void _emitSanitizedText(String? raw) {
    final sanitized = _sanitizeSharedText(raw);
    if (sanitized != null && !_sharedTextController.isClosed) {
      _sharedTextController.add(sanitized);
    }
  }

  String? _sanitizeSharedText(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final maxChars = ProtocolConstants.maxSharedTextChars;
    if (raw.length <= maxChars) return raw;
    var end = maxChars;
    final lastUnit = raw.codeUnitAt(end - 1);
    if (lastUnit >= 0xD800 && lastUnit <= 0xDBFF) {
      end -= 1;
    }
    return raw.substring(0, end);
  }

  SharedFileAttachment? _parseFileAttachment(dynamic raw) {
    if (raw is! Map) return null;
    final path = raw['path'];
    final name = raw['name'] ?? raw['fileName'];
    final size = raw['size'] ?? raw['sizeBytes'];
    final mime = raw['mimeType'];

    if (path is! String || path.trim().isEmpty) return null;
    final int sizeBytes;
    if (size is int) {
      sizeBytes = size;
    } else if (size is num) {
      sizeBytes = size.toInt();
    } else {
      return null;
    }
    if (sizeBytes < 0 || sizeBytes > ProtocolConstants.maxFileBytes) {
      return null;
    }

    final rawName = (name is String && name.trim().isNotEmpty)
        ? name
        : path.replaceAll('\\', '/').split('/').last;
    final safeName = FilePathSafety.sanitizeFileName(rawName);
    final safeMime = FilePathSafety.normalizeMimeType(
      safeName,
      hint: mime is String ? mime : null,
    );
    return SharedFileAttachment(
      path: path,
      fileName: safeName,
      sizeBytes: sizeBytes,
      mimeType: safeMime,
    );
  }

  List<ReceivedDiskFile> _parseNativeDiskFileList(List<Object?>? rawList) {
    if (rawList == null || rawList.isEmpty) {
      return const <ReceivedDiskFile>[];
    }
    final items = <ReceivedDiskFile>[];
    for (final raw in rawList) {
      if (raw is! Map) continue;
      final path = raw['path'];
      final name = raw['name'];
      final size = raw['size'];
      final modifiedMs = raw['modifiedMs'];
      if (path is! String || path.trim().isEmpty) continue;
      final fileName =
          (name is String && name.trim().isNotEmpty) ? name : _extractBaseName(path);
      if (fileName.isEmpty || fileName.startsWith('.')) {
        continue;
      }
      final sizeBytes = size is int ? size : (size is num ? size.toInt() : 0);
      final modMs = modifiedMs is int
          ? modifiedMs
          : (modifiedMs is num ? modifiedMs.toInt() : 0);
      items.add(
        ReceivedDiskFile(
          fileName: fileName,
          filePath: path,
          sizeBytes: sizeBytes < 0 ? 0 : sizeBytes,
          modifiedAt: DateTime.fromMillisecondsSinceEpoch(modMs),
          mimeType: FilePathSafety.normalizeMimeType(fileName),
        ),
      );
    }
    items.sort((a, b) {
      final cmp = b.modifiedAt.compareTo(a.modifiedAt);
      return cmp != 0 ? cmp : a.fileName.compareTo(b.fileName);
    });
    return List<ReceivedDiskFile>.unmodifiable(items);
  }

  @override
  Future<String?> getNativeDeviceName() async {
    if ((!_isAndroid && !_isWindows) || _disposed) return null;
    try {
      final raw = await _channel.invokeMethod<String>('getNativeDeviceName');
      return AppSettings.sanitizeDeviceName(raw);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> acquireMulticastLock() async {
    if (!_isAndroid || _disposed) return;
    try {
      await _channel.invokeMethod<bool>('acquireMulticastLock');
    } catch (_) {}
  }

  @override
  Future<void> releaseMulticastLock() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('releaseMulticastLock');
    } catch (_) {}
  }

  @override
  Future<String?> pollSharedText() {
    if (!_isAndroid || _disposed) return Future<String?>.value(null);
    _inFlightTextPoll ??= _doPollSharedText().whenComplete(() {
      _inFlightTextPoll = null;
    });
    return _inFlightTextPoll!;
  }

  Future<String?> _doPollSharedText() async {
    try {
      final raw = await _channel.invokeMethod<String>('consumeSharedText');
      final sanitized = _sanitizeSharedText(raw);
      if (sanitized != null && !_sharedTextController.isClosed) {
        _sharedTextController.add(sanitized);
      }
      return sanitized;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<SharedFileAttachment?> pollSharedFile() {
    if ((!_isAndroid && !_isWindows) || _disposed) {
      return Future<SharedFileAttachment?>.value(null);
    }
    if (_inFlightFilePoll != null) {
      _filePollDirty = true;
      return _inFlightFilePoll!;
    }
    _inFlightFilePoll = _drainSharedFilesLoop().whenComplete(() {
      _inFlightFilePoll = null;
    });
    return _inFlightFilePoll!;
  }

  Future<SharedFileAttachment?> _drainSharedFilesLoop() async {
    SharedFileAttachment? firstAttachment;
    do {
      _filePollDirty = false;
      final batch = await _pollSharedFileBatchOnce();
      if (batch.isNotEmpty) {
        firstAttachment ??= batch.first;
        for (final item in batch) {
          if (!_sharedFileController.isClosed) {
            _sharedFileController.add(item);
          }
        }
        if (!_sharedFilesBatchController.isClosed) {
          _sharedFilesBatchController.add(
            List<SharedFileAttachment>.unmodifiable(batch),
          );
        }
      }
    } while (_filePollDirty && !_disposed);
    return firstAttachment;
  }

  Future<List<SharedFileAttachment>> _pollSharedFileBatchOnce() async {
    try {
      final rawList =
          await _channel.invokeMethod<List<Object?>>('consumeSharedFiles');
      if (rawList != null) {
        final parsed = <SharedFileAttachment>[];
        for (final entry in rawList) {
          if (entry is Map) {
            final att = _parseFileAttachment(entry);
            if (att != null) parsed.add(att);
          }
        }
        return parsed;
      }
    } catch (_) {
      // Fall back to single-file `consumeSharedFile` for older mocks.
    }
    try {
      final raw =
          await _channel.invokeMethod<Map<Object?, Object?>>('consumeSharedFile');
      final attachment = _parseFileAttachment(raw);
      return attachment != null
          ? <SharedFileAttachment>[attachment]
          : const <SharedFileAttachment>[];
    } catch (_) {
      return const <SharedFileAttachment>[];
    }
  }

  @override
  Future<SharedFileAttachment?> pickFile({
    PickFileKind kind = PickFileKind.any,
  }) async {
    if ((!_isAndroid && !_isWindows) || _disposed) return null;
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'pickFile',
        {'kind': kind == PickFileKind.image ? 'image' : 'any'},
      );
      return _parseFileAttachment(raw);
    } on PlatformException catch (e) {
      if (e.code == 'FILE_TOO_LARGE') {
        _emitShareRejection('所选文件超过单文件上限，无法发送');
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String> getDefaultReceiveDirectory() async {
    if ((_isAndroid || _isWindows) && !_disposed) {
      try {
        final nativeDir =
            await _channel.invokeMethod<String>('getDefaultReceiveDirectory');
        if (nativeDir != null && nativeDir.trim().isNotEmpty) {
          return nativeDir;
        }
      } catch (_) {}
    }

    final env = Platform.environment;
    if (_isWindows) {
      final userProfile = env['USERPROFILE'];
      if (userProfile != null && userProfile.isNotEmpty) {
        return '$userProfile\\Downloads\\FOTA';
      }
      final localAppData = env['LOCALAPPDATA'];
      if (localAppData != null && localAppData.isNotEmpty) {
        return '$localAppData\\FOTA\\Received';
      }
    }
    final home = env['HOME'];
    if (home != null && home.isNotEmpty) {
      return '$home${Platform.pathSeparator}Downloads${Platform.pathSeparator}FOTA';
    }
    return '${Directory.systemTemp.path}${Platform.pathSeparator}fota_received';
  }

  @override
  Future<List<ReceivedDiskFile>> listReceivedFiles({String custom = ''}) async {
    if (_disposed) return const <ReceivedDiskFile>[];
    if (_isAndroid || (_isWindows && !Platform.isWindows)) {
      try {
        final rawList =
            await _channel.invokeMethod<List<Object?>>('listReceivedFiles');
        return _parseNativeDiskFileList(rawList);
      } catch (_) {
        return const <ReceivedDiskFile>[];
      }
    }
    final dirPath = await getEffectiveReceiveDirectory(custom: custom);
    return scanReceivedDirectory(dirPath);
  }

  @override
  Future<bool> deleteReceivedFile(
    String sourcePath, {
    String custom = '',
  }) async {
    if (_disposed || sourcePath.trim().isEmpty) return false;
    if (_isAndroid || (_isWindows && !Platform.isWindows)) {
      try {
        final ok = await _channel.invokeMethod<bool>('deleteReceivedFile', {
          'sourcePath': sourcePath,
        });
        return ok ?? false;
      } catch (_) {
        return false;
      }
    }
    final dirPath = await getEffectiveReceiveDirectory(custom: custom);
    return deleteFileInReceivedDirectory(
      dirPath: dirPath,
      targetFilePath: sourcePath,
    );
  }

  @override
  Future<bool> exportOrRevealReceivedFile({
    required String sourcePath,
    required String suggestedName,
    required String mimeType,
  }) async {
    if ((!_isAndroid && !_isWindows) || _disposed) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('exportReceivedFile', {
        'sourcePath': sourcePath,
        'suggestedName': FilePathSafety.sanitizeFileName(suggestedName),
        'mimeType': FilePathSafety.normalizeMimeType(
          suggestedName,
          hint: mimeType,
        ),
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> configureDesktopIntegration({
    required bool minimizeToTray,
    required bool enableGlobalHotkey,
  }) async {
    if (!_isWindows || _disposed) return;
    try {
      await _channel.invokeMethod<bool>('configureDesktopIntegration', {
        'minimizeToTray': minimizeToTray,
        'enableGlobalHotkey': enableGlobalHotkey,
      });
    } catch (_) {}
  }

  @override
  Future<void> showMainWindow() async {
    if (!_isWindows || _disposed) return;
    try {
      await _channel.invokeMethod<bool>('showMainWindow');
    } catch (_) {}
  }

  @override
  Future<bool> pollQuickTileClipboard() async {
    if (!_isAndroid || _disposed) return false;
    try {
      final triggered = await _channel.invokeMethod<bool>(
        'consumePendingQuickTileClipboard',
      );
      if (triggered == true && !_quickTileClipboardController.isClosed) {
        _quickTileClipboardController.add(null);
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> requestAddQuickSettingsTile() async {
    if (!_isAndroid || _disposed) return false;
    try {
      final ok = await _channel.invokeMethod<bool>(
        'requestAddQuickSettingsTile',
      );
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> openAppAutoStartSettings() async {
    if (!_isAndroid || _disposed) return false;
    try {
      final ok = await _channel.invokeMethod<bool>(
        'openAppAutoStartSettings',
      );
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> configureAutoStart({
    required bool enabled,
    bool requestPermission = false,
  }) async {
    if ((!_isAndroid && !_isWindows) || _disposed) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('configureAutoStart', {
        'enabled': enabled,
        'requestPermission': requestPermission,
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> configureBackgroundKeepAlive({required bool enabled}) async {
    if (_disposed) return false;
    if (!_isAndroid) return true;
    try {
      final ok = await _channel.invokeMethod<bool>(
        'configureBackgroundKeepAlive',
        {'enabled': enabled},
      );
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> isBatteryOptimizationIgnored() async {
    if (_disposed) return false;
    if (!_isAndroid) return true;
    try {
      final ignored =
          await _channel.invokeMethod<bool>('isBatteryOptimizationIgnored');
      return ignored ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> requestIgnoreBatteryOptimization() async {
    if (!_isAndroid || _disposed) return false;
    try {
      final ok =
          await _channel.invokeMethod<bool>('requestIgnoreBatteryOptimization');
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> hasNotificationPermission() async {
    if (_disposed) return false;
    if (!_isAndroid) return true;
    try {
      final granted =
          await _channel.invokeMethod<bool>('hasNotificationPermission');
      return granted ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> requestNotificationPermission() async {
    if (_disposed) return false;
    if (!_isAndroid) return true;
    try {
      final granted =
          await _channel.invokeMethod<bool>('requestNotificationPermission');
      return granted ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> isUserScreenIdle() async {
    if ((!_isAndroid && !_isWindows) || _disposed) return false;
    try {
      final idle = await _channel.invokeMethod<bool>('isUserScreenIdle');
      return idle ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> isMainWindowVisible() async {
    if (!_isWindows || _disposed) return true;
    try {
      final visible = await _channel.invokeMethod<bool>('isMainWindowVisible');
      return visible ?? true;
    } catch (_) {
      return true;
    }
  }

  @override
  Future<bool> showTransferNotification({
    required String id,
    required String title,
    required String body,
  }) async {
    if ((!_isAndroid && !_isWindows) || _disposed) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('showTransferNotification', {
        'id': id,
        'title': title,
        'body': body,
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<String?> pollNotificationTap() async {
    if ((!_isAndroid && !_isWindows) || _disposed) return null;
    try {
      final id = await _channel.invokeMethod<String>('consumeNotificationTap');
      if (id != null && id.trim().isNotEmpty) {
        final trimmed = id.trim();
        _emitNotificationTap(trimmed);
        return trimmed;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String?> pickReceiveDirectory() async {
    if ((!_isAndroid && !_isWindows) || _disposed) return null;
    try {
      final picked = await _channel.invokeMethod<String>('pickReceiveDirectory');
      if (picked == null || picked.trim().isEmpty) return null;
      return picked.trim();
    } catch (_) {
      return null;
    }
  }

  static Future<bool> _isDirectoryWritable(String dirPath) async {
    try {
      final dir = Directory(dirPath);
      if (!await dir.exists()) return false;
      final probe = File(
        '${dir.path}${Platform.pathSeparator}.fota_probe_${DateTime.now().microsecondsSinceEpoch}',
      );
      await probe.writeAsBytes(const <int>[0], flush: true);
      await probe.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<String> getEffectiveReceiveDirectory({String custom = ''}) async {
    final trimmed = custom.trim();
    if (_isAndroid || trimmed.isEmpty) {
      return getDefaultReceiveDirectory();
    }
    if (await _isDirectoryWritable(trimmed)) {
      return trimmed;
    }
    return getDefaultReceiveDirectory();
  }

  @override
  Future<String> describeReceiveDirectory({String custom = ''}) async {
    final trimmed = custom.trim();
    if ((_isAndroid || _isWindows) && !_disposed) {
      try {
        final desc = await _channel.invokeMethod<String>(
          'describeReceiveDirectory',
          {'custom': trimmed},
        );
        if (desc != null && desc.trim().isNotEmpty) {
          return desc.trim();
        }
      } catch (_) {}
    }
    if (trimmed.isNotEmpty && !_isAndroid) {
      return trimmed;
    }
    return getDefaultReceiveDirectory();
  }

  @override
  Future<String?> mirrorToCustomDirectory({
    required String sourcePath,
    required String fileName,
    required String mimeType,
    required String treeUri,
  }) async {
    if (!_isAndroid || _disposed) return null;
    if (sourcePath.trim().isEmpty || treeUri.trim().isEmpty) return null;
    try {
      final mirrored = await _channel.invokeMethod<String>(
        'mirrorToCustomDirectory',
        {
          'sourcePath': sourcePath,
          'fileName': FilePathSafety.sanitizeFileName(fileName),
          'mimeType': FilePathSafety.normalizeMimeType(fileName, hint: mimeType),
          'treeUri': treeUri.trim(),
        },
      );
      if (mirrored == null || mirrored.trim().isEmpty) return null;
      return mirrored.trim();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String?> publishToPublicDirectory({
    required String sourcePath,
    required String fileName,
    required String mimeType,
  }) async {
    if (!_isAndroid || _disposed) return null;
    if (sourcePath.trim().isEmpty) return null;
    try {
      final published = await _channel.invokeMethod<String>(
        'publishToPublicDirectory',
        {
          'sourcePath': sourcePath,
          'fileName': FilePathSafety.sanitizeFileName(fileName),
          'mimeType': FilePathSafety.normalizeMimeType(fileName, hint: mimeType),
        },
      );
      if (published == null || published.trim().isEmpty) return null;
      return published.trim();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<int> getNativeTempCacheBytes() async {
    if ((!_isAndroid && !_isWindows) || _disposed) return 0;
    try {
      final bytes = await _channel.invokeMethod<num>('getNativeTempCacheBytes');
      if (bytes == null || bytes < 0) return 0;
      return bytes.toInt();
    } catch (_) {
      return 0;
    }
  }

  @override
  Future<int> clearNativeTempCache({
    List<String> protectedPaths = const <String>[],
  }) async {
    if ((!_isAndroid && !_isWindows) || _disposed) return 0;
    try {
      final freed = await _channel.invokeMethod<num>(
        'clearNativeTempCache',
        <String, dynamic>{'protectedPaths': protectedPaths},
      );
      if (freed == null || freed < 0) return 0;
      return freed.toInt();
    } catch (_) {
      return 0;
    }
  }

  @override
  Future<bool> writeFileToClipboard({
    required String path,
    required String mimeType,
  }) async {
    if ((!_isAndroid && !_isWindows) || _disposed) return false;
    if (path.trim().isEmpty) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('writeFileToClipboard', {
        'path': path,
        'mimeType': mimeType,
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<ClipboardPayload?> readClipboardPayload({
    bool materializeFile = true,
  }) async {
    if ((!_isAndroid && !_isWindows) || _disposed) return null;
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'readClipboardPayload',
        <String, dynamic>{'materializeFile': materializeFile},
      );
      if (raw == null) return null;
      final type = raw['type'];
      if (type == 'self') {
        return const ClipboardPayload(isSelf: true);
      }
      if (type == 'image_available') {
        return const ClipboardPayload(hasImageProbe: true);
      }
      if (type == 'files') {
        final rawList = raw['files'];
        if (rawList is List) {
          final parsed = <SharedFileAttachment>[];
          for (final item in rawList) {
            if (item is Map<Object?, Object?>) {
              final att = _parseFileAttachment(item);
              if (att != null) parsed.add(att);
            }
          }
          if (parsed.isNotEmpty) {
            return ClipboardPayload(
              file: parsed.first,
              files: List<SharedFileAttachment>.unmodifiable(parsed),
            );
          }
        }
        return null;
      }
      if (type == 'file') {
        final att = _parseFileAttachment(raw);
        if (att == null) return null;
        return ClipboardPayload(file: att);
      }
      if (type == 'text') {
        final text = raw['text'];
        if (text is String && text.trim().isNotEmpty) {
          return ClipboardPayload(text: _sanitizeSharedText(text));
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    if (_isAndroid || _isWindows) {
      _channel.setMethodCallHandler(null);
    }
    unawaited(_sharedTextController.close());
    unawaited(_sharedFileController.close());
    unawaited(_sharedFilesBatchController.close());
    unawaited(_shareRejectionController.close());
    unawaited(_quickSendHotkeyController.close());
    unawaited(_trayQuickSendController.close());
    unawaited(_quickTileClipboardController.close());
    unawaited(_clipboardCheckController.close());
    unawaited(_notificationTapController.close());
  }
}

class NoopPlatformBridge implements PlatformBridge {
  NoopPlatformBridge({
    String? defaultReceiveDirectory,
    List<ReceivedDiskFile>? initialReceivedFiles,
    this.nativeDeviceName,
  })  : _defaultReceiveDir = defaultReceiveDirectory,
        seededReceivedFiles = List<ReceivedDiskFile>.of(
          initialReceivedFiles ?? const <ReceivedDiskFile>[],
        );

  final String? _defaultReceiveDir;
  final List<ReceivedDiskFile> seededReceivedFiles;
  String? nativeDeviceName;
  final StreamController<String> _textController =
      StreamController<String>.broadcast();
  final StreamController<SharedFileAttachment> _fileController =
      StreamController<SharedFileAttachment>.broadcast();
  final StreamController<List<SharedFileAttachment>> _filesBatchController =
      StreamController<List<SharedFileAttachment>>.broadcast();
  final StreamController<String> _shareRejectionController =
      StreamController<String>.broadcast();
  final StreamController<void> _hotkeyController =
      StreamController<void>.broadcast();
  final StreamController<void> _trayQuickSendController =
      StreamController<void>.broadcast();
  final StreamController<void> _quickTileClipboardController =
      StreamController<void>.broadcast();
  final StreamController<void> _clipboardCheckController =
      StreamController<void>.broadcast();
  final StreamController<String> _notificationTapController =
      StreamController<String>.broadcast();

  int multicastAcquireCount = 0;
  int multicastReleaseCount = 0;
  bool? lastMinimizeToTray;
  bool? lastEnableGlobalHotkey;
  int desktopConfigCallCount = 0;
  int showMainWindowCallCount = 0;
  bool nextRequestAddQuickSettingsTileResult = true;
  int requestAddQuickSettingsTileCallCount = 0;
  bool nextOpenAppAutoStartSettingsResult = true;
  int openAppAutoStartSettingsCallCount = 0;
  bool? lastAutoStartEnabled;
  bool? lastAutoStartRequestPermission;
  bool nextConfigureAutoStartResult = true;
  int configureAutoStartCallCount = 0;
  bool pendingQuickTileClipboard = false;
  String? lastExportedSourcePath;
  String? lastDeletedSourcePath;
  String? pendingSharedText;
  SharedFileAttachment? pendingSharedFile;
  List<SharedFileAttachment>? pendingSharedFiles;
  SharedFileAttachment? nextPickedFile;
  PickFileKind? lastPickFileKind;

  // v0.4 test hooks
  bool notificationPermissionGranted = true;
  bool nextNotificationPermissionRequestResult = true;
  int requestNotificationPermissionCallCount = 0;
  bool nextUserScreenIdle = false;
  bool nextMainWindowVisible = true;
  bool nextShowTransferNotificationResult = true;
  int showTransferNotificationCallCount = 0;
  String? lastNotificationId;
  String? lastNotificationTitle;
  String? lastNotificationBody;
  String? pendingNotificationTap;
  String? nextPickedReceiveDirectory;
  String? nextMirrorResult;
  int mirrorCallCount = 0;
  String? lastMirroredSourcePath;
  String? lastMirroredTreeUri;
  int nativeTempCacheBytes = 0;
  int clearNativeTempCacheCallCount = 0;
  List<String> lastClearedProtectedPaths = const <String>[];
  bool nextWriteFileToClipboardResult = true;
  int writeFileToClipboardCallCount = 0;
  String? lastWrittenClipboardFilePath;
  String? lastWrittenClipboardMimeType;
  ClipboardPayload? nextClipboardPayload;

  void pushSharedTextForTest(String text) {
    pendingSharedText = null;
    if (!_textController.isClosed) {
      _textController.add(text);
    }
  }

  void pushSharedFileForTest(SharedFileAttachment attachment) {
    pushSharedFilesForTest(<SharedFileAttachment>[attachment]);
  }

  void pushSharedFilesForTest(List<SharedFileAttachment> attachments) {
    pendingSharedFile = null;
    pendingSharedFiles = null;
    if (attachments.isEmpty) return;
    if (!_fileController.isClosed) {
      for (final item in attachments) {
        _fileController.add(item);
      }
    }
    if (!_filesBatchController.isClosed) {
      _filesBatchController.add(
        List<SharedFileAttachment>.unmodifiable(attachments),
      );
    }
  }

  void pushShareRejectionForTest(String reason) {
    if (!_shareRejectionController.isClosed) {
      _shareRejectionController.add(reason);
    }
  }

  void triggerQuickSendHotkeyForTest() {
    if (!_hotkeyController.isClosed) {
      _hotkeyController.add(null);
    }
  }

  void triggerTrayQuickSendForTest() {
    if (!_trayQuickSendController.isClosed) {
      _trayQuickSendController.add(null);
    }
  }

  void triggerQuickTileClipboardForTest() {
    pendingQuickTileClipboard = false;
    if (!_quickTileClipboardController.isClosed) {
      _quickTileClipboardController.add(null);
    }
  }

  void triggerClipboardCheckForTest() {
    if (!_clipboardCheckController.isClosed) {
      _clipboardCheckController.add(null);
    }
  }

  void pushNotificationTapForTest(String id) {
    pendingNotificationTap = null;
    if (!_notificationTapController.isClosed) {
      _notificationTapController.add(id);
    }
  }

  @override
  Future<String?> getNativeDeviceName() async {
    return AppSettings.sanitizeDeviceName(nativeDeviceName);
  }

  @override
  Future<void> acquireMulticastLock() async {
    multicastAcquireCount++;
  }

  @override
  Future<void> releaseMulticastLock() async {
    multicastReleaseCount++;
  }

  @override
  Future<String?> pollSharedText() async {
    final text = pendingSharedText;
    pendingSharedText = null;
    if (text != null && !_textController.isClosed) {
      _textController.add(text);
    }
    return text;
  }

  @override
  Stream<String> get sharedTextStream => _textController.stream;

  @override
  Future<SharedFileAttachment?> pollSharedFile() async {
    final batch = pendingSharedFiles ??
        (pendingSharedFile != null
            ? <SharedFileAttachment>[pendingSharedFile!]
            : null);
    pendingSharedFile = null;
    pendingSharedFiles = null;
    if (batch != null && batch.isNotEmpty) {
      if (!_fileController.isClosed) {
        for (final f in batch) {
          _fileController.add(f);
        }
      }
      if (!_filesBatchController.isClosed) {
        _filesBatchController.add(List<SharedFileAttachment>.unmodifiable(batch));
      }
      return batch.first;
    }
    return null;
  }

  @override
  Stream<SharedFileAttachment> get sharedFileStream => _fileController.stream;

  @override
  Stream<List<SharedFileAttachment>> get sharedFilesBatchStream =>
      _filesBatchController.stream;

  @override
  Stream<String> get shareIntakeRejectionStream =>
      _shareRejectionController.stream;

  @override
  Future<SharedFileAttachment?> pickFile({
    PickFileKind kind = PickFileKind.any,
  }) async {
    lastPickFileKind = kind;
    final picked = nextPickedFile;
    nextPickedFile = null;
    return picked;
  }

  @override
  Future<String> getDefaultReceiveDirectory() async {
    return _defaultReceiveDir ??
        '${Directory.systemTemp.path}${Platform.pathSeparator}fota_test_received';
  }

  @override
  Future<List<ReceivedDiskFile>> listReceivedFiles({String custom = ''}) async {
    final trimmed = custom.trim();
    if (trimmed.isNotEmpty) {
      final eff = await getEffectiveReceiveDirectory(custom: trimmed);
      return scanReceivedDirectory(eff);
    }
    if (_defaultReceiveDir != null) {
      return scanReceivedDirectory(_defaultReceiveDir);
    }
    return List<ReceivedDiskFile>.unmodifiable(seededReceivedFiles);
  }

  @override
  Future<bool> deleteReceivedFile(
    String sourcePath, {
    String custom = '',
  }) async {
    final trimmed = custom.trim();
    if (trimmed.isNotEmpty) {
      final eff = await getEffectiveReceiveDirectory(custom: trimmed);
      final ok = await deleteFileInReceivedDirectory(
        dirPath: eff,
        targetFilePath: sourcePath,
      );
      if (ok) {
        lastDeletedSourcePath = sourcePath;
      }
      return ok;
    }
    if (_defaultReceiveDir != null) {
      final ok = await deleteFileInReceivedDirectory(
        dirPath: _defaultReceiveDir,
        targetFilePath: sourcePath,
      );
      if (ok) {
        lastDeletedSourcePath = sourcePath;
      }
      return ok;
    }
    final before = seededReceivedFiles.length;
    seededReceivedFiles.removeWhere((f) => f.filePath == sourcePath);
    final removed = seededReceivedFiles.length < before;
    if (removed) {
      lastDeletedSourcePath = sourcePath;
    }
    return removed;
  }

  @override
  Future<bool> exportOrRevealReceivedFile({
    required String sourcePath,
    required String suggestedName,
    required String mimeType,
  }) async {
    if (_defaultReceiveDir == null) {
      final inMemory = seededReceivedFiles.any((f) => f.filePath == sourcePath);
      if (!inMemory) return false;
      lastExportedSourcePath = sourcePath;
      return true;
    }
    if (!await File(sourcePath).exists()) return false;
    lastExportedSourcePath = sourcePath;
    return true;
  }

  @override
  Future<void> configureDesktopIntegration({
    required bool minimizeToTray,
    required bool enableGlobalHotkey,
  }) async {
    desktopConfigCallCount++;
    lastMinimizeToTray = minimizeToTray;
    lastEnableGlobalHotkey = enableGlobalHotkey;
  }

  @override
  Future<void> showMainWindow() async {
    showMainWindowCallCount++;
  }

  @override
  Stream<void> get quickSendHotkeyStream => _hotkeyController.stream;

  @override
  Stream<void> get trayQuickSendStream => _trayQuickSendController.stream;

  @override
  Stream<void> get quickTileClipboardStream =>
      _quickTileClipboardController.stream;

  @override
  Future<bool> pollQuickTileClipboard() async {
    if (!pendingQuickTileClipboard) return false;
    pendingQuickTileClipboard = false;
    if (!_quickTileClipboardController.isClosed) {
      _quickTileClipboardController.add(null);
    }
    return true;
  }

  @override
  Future<bool> requestAddQuickSettingsTile() async {
    requestAddQuickSettingsTileCallCount++;
    return nextRequestAddQuickSettingsTileResult;
  }

  @override
  Future<bool> openAppAutoStartSettings() async {
    openAppAutoStartSettingsCallCount++;
    return nextOpenAppAutoStartSettingsResult;
  }

  @override
  Future<bool> configureAutoStart({
    required bool enabled,
    bool requestPermission = false,
  }) async {
    configureAutoStartCallCount++;
    lastAutoStartEnabled = enabled;
    lastAutoStartRequestPermission = requestPermission;
    return nextConfigureAutoStartResult;
  }

  bool? lastBackgroundKeepAliveEnabled;
  int configureBackgroundKeepAliveCallCount = 0;
  bool nextConfigureBackgroundKeepAliveResult = true;
  bool batteryOptimizationIgnored = true;
  bool nextRequestIgnoreBatteryOptimizationResult = true;
  int requestIgnoreBatteryOptimizationCallCount = 0;

  @override
  Future<bool> configureBackgroundKeepAlive({required bool enabled}) async {
    configureBackgroundKeepAliveCallCount++;
    lastBackgroundKeepAliveEnabled = enabled;
    return nextConfigureBackgroundKeepAliveResult;
  }

  @override
  Future<bool> isBatteryOptimizationIgnored() async =>
      batteryOptimizationIgnored;

  @override
  Future<bool> requestIgnoreBatteryOptimization() async {
    requestIgnoreBatteryOptimizationCallCount++;
    if (nextRequestIgnoreBatteryOptimizationResult) {
      batteryOptimizationIgnored = true;
    }
    return nextRequestIgnoreBatteryOptimizationResult;
  }

  @override
  Stream<void> get clipboardCheckStream => _clipboardCheckController.stream;

  @override
  Future<bool> hasNotificationPermission() async =>
      notificationPermissionGranted;

  @override
  Future<bool> requestNotificationPermission() async {
    requestNotificationPermissionCallCount++;
    notificationPermissionGranted = nextNotificationPermissionRequestResult;
    return notificationPermissionGranted;
  }

  @override
  Future<bool> isUserScreenIdle() async => nextUserScreenIdle;

  @override
  Future<bool> isMainWindowVisible() async => nextMainWindowVisible;

  @override
  Future<bool> showTransferNotification({
    required String id,
    required String title,
    required String body,
  }) async {
    showTransferNotificationCallCount++;
    lastNotificationId = id;
    lastNotificationTitle = title;
    lastNotificationBody = body;
    return nextShowTransferNotificationResult;
  }

  @override
  Stream<String> get notificationTapStream => _notificationTapController.stream;

  @override
  Future<String?> pollNotificationTap() async {
    final id = pendingNotificationTap;
    pendingNotificationTap = null;
    if (id != null && id.isNotEmpty && !_notificationTapController.isClosed) {
      _notificationTapController.add(id);
    }
    return id;
  }

  @override
  Future<String?> pickReceiveDirectory() async {
    final dir = nextPickedReceiveDirectory;
    nextPickedReceiveDirectory = null;
    return dir;
  }

  @override
  Future<String> getEffectiveReceiveDirectory({String custom = ''}) async {
    final trimmed = custom.trim();
    if (trimmed.isNotEmpty &&
        !trimmed.startsWith('content://') &&
        await MethodChannelPlatformBridge._isDirectoryWritable(trimmed)) {
      return trimmed;
    }
    return getDefaultReceiveDirectory();
  }

  @override
  Future<String> describeReceiveDirectory({String custom = ''}) async {
    final trimmed = custom.trim();
    if (trimmed.isNotEmpty) return trimmed;
    return getDefaultReceiveDirectory();
  }

  @override
  Future<String?> mirrorToCustomDirectory({
    required String sourcePath,
    required String fileName,
    required String mimeType,
    required String treeUri,
  }) async {
    mirrorCallCount++;
    lastMirroredSourcePath = sourcePath;
    lastMirroredTreeUri = treeUri;
    return nextMirrorResult;
  }

  int publicPublishCallCount = 0;
  String? lastPublishedSourcePath;
  String? lastPublishedFileName;
  String? nextPublicPublishResult = 'Download/FOTA/test.bin';

  @override
  Future<String?> publishToPublicDirectory({
    required String sourcePath,
    required String fileName,
    required String mimeType,
  }) async {
    publicPublishCallCount++;
    lastPublishedSourcePath = sourcePath;
    lastPublishedFileName = fileName;
    return nextPublicPublishResult;
  }

  @override
  Future<int> getNativeTempCacheBytes() async => nativeTempCacheBytes;

  @override
  Future<int> clearNativeTempCache({
    List<String> protectedPaths = const <String>[],
  }) async {
    clearNativeTempCacheCallCount++;
    lastClearedProtectedPaths = List<String>.unmodifiable(protectedPaths);
    final freed = nativeTempCacheBytes;
    nativeTempCacheBytes = 0;
    return freed;
  }

  @override
  Future<bool> writeFileToClipboard({
    required String path,
    required String mimeType,
  }) async {
    writeFileToClipboardCallCount++;
    lastWrittenClipboardFilePath = path;
    lastWrittenClipboardMimeType = mimeType;
    return nextWriteFileToClipboardResult;
  }

  bool? lastReadClipboardMaterializeFile;

  ClipboardPayload? nextMaterializedClipboardPayload;

  @override
  Future<ClipboardPayload?> readClipboardPayload({
    bool materializeFile = true,
  }) async {
    lastReadClipboardMaterializeFile = materializeFile;
    if (materializeFile && nextMaterializedClipboardPayload != null) {
      final mat = nextMaterializedClipboardPayload;
      nextMaterializedClipboardPayload = null;
      return mat;
    }
    final payload = nextClipboardPayload;
    nextClipboardPayload = null;
    return payload;
  }

  @override
  void dispose() {
    unawaited(_textController.close());
    unawaited(_fileController.close());
    unawaited(_filesBatchController.close());
    unawaited(_shareRejectionController.close());
    unawaited(_hotkeyController.close());
    unawaited(_trayQuickSendController.close());
    unawaited(_quickTileClipboardController.close());
    unawaited(_clipboardCheckController.close());
    unawaited(_notificationTapController.close());
  }
}
