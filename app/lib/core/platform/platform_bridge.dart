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

  Future<SharedFileAttachment?> pickFile();
  Future<String> getDefaultReceiveDirectory();
  Future<List<ReceivedDiskFile>> listReceivedFiles();
  Future<bool> deleteReceivedFile(String sourcePath);
  Future<bool> exportOrRevealReceivedFile({
    required String sourcePath,
    required String suggestedName,
    required String mimeType,
  });

  Future<void> configureDesktopIntegration({
    required bool minimizeToTray,
    required bool enableGlobalHotkey,
  });
  Stream<void> get quickSendHotkeyStream;
  Stream<void> get trayQuickSendStream;

  /// Fires when the local clipboard may contain newly copied text: on Windows
  /// for every `WM_CLIPBOARDUPDATE`, on Android whenever FOTA's window gains
  /// focus (Android 10+ forbids background clipboard reads).
  Stream<void> get clipboardCheckStream;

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
  final StreamController<void> _quickSendHotkeyController =
      StreamController<void>.broadcast();
  final StreamController<void> _trayQuickSendController =
      StreamController<void>.broadcast();
  final StreamController<void> _clipboardCheckController =
      StreamController<void>.broadcast();

  bool _disposed = false;
  Future<String?>? _inFlightTextPoll;
  Future<SharedFileAttachment?>? _inFlightFilePoll;

  @override
  Stream<String> get sharedTextStream => _sharedTextController.stream;

  @override
  Stream<SharedFileAttachment> get sharedFileStream =>
      _sharedFileController.stream;

  @override
  Stream<void> get quickSendHotkeyStream => _quickSendHotkeyController.stream;

  @override
  Stream<void> get trayQuickSendStream => _trayQuickSendController.stream;

  @override
  Stream<void> get clipboardCheckStream => _clipboardCheckController.stream;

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
      case 'onClipboardChanged':
      case 'onWindowFocused':
        if (!_clipboardCheckController.isClosed) {
          _clipboardCheckController.add(null);
        }
        break;
    }
    return null;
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
    final name = raw['name'];
    final size = raw['size'];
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
    if (!_isAndroid || _disposed) {
      return Future<SharedFileAttachment?>.value(null);
    }
    _inFlightFilePoll ??= _doPollSharedFile().whenComplete(() {
      _inFlightFilePoll = null;
    });
    return _inFlightFilePoll!;
  }

  Future<SharedFileAttachment?> _doPollSharedFile() async {
    try {
      final raw =
          await _channel.invokeMethod<Map<Object?, Object?>>('consumeSharedFile');
      final attachment = _parseFileAttachment(raw);
      if (attachment != null && !_sharedFileController.isClosed) {
        _sharedFileController.add(attachment);
      }
      return attachment;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<SharedFileAttachment?> pickFile() async {
    if ((!_isAndroid && !_isWindows) || _disposed) return null;
    try {
      final raw =
          await _channel.invokeMethod<Map<Object?, Object?>>('pickFile');
      return _parseFileAttachment(raw);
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
  Future<List<ReceivedDiskFile>> listReceivedFiles() async {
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
    final dirPath = await getDefaultReceiveDirectory();
    return scanReceivedDirectory(dirPath);
  }

  @override
  Future<bool> deleteReceivedFile(String sourcePath) async {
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
    final dirPath = await getDefaultReceiveDirectory();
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
  void dispose() {
    _disposed = true;
    if (_isAndroid || _isWindows) {
      _channel.setMethodCallHandler(null);
    }
    unawaited(_sharedTextController.close());
    unawaited(_sharedFileController.close());
    unawaited(_quickSendHotkeyController.close());
    unawaited(_trayQuickSendController.close());
    unawaited(_clipboardCheckController.close());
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
  final StreamController<void> _hotkeyController =
      StreamController<void>.broadcast();
  final StreamController<void> _trayQuickSendController =
      StreamController<void>.broadcast();
  final StreamController<void> _clipboardCheckController =
      StreamController<void>.broadcast();

  int multicastAcquireCount = 0;
  int multicastReleaseCount = 0;
  bool? lastMinimizeToTray;
  bool? lastEnableGlobalHotkey;
  int desktopConfigCallCount = 0;
  String? lastExportedSourcePath;
  String? lastDeletedSourcePath;
  String? pendingSharedText;
  SharedFileAttachment? pendingSharedFile;
  SharedFileAttachment? nextPickedFile;

  void pushSharedTextForTest(String text) {
    pendingSharedText = null;
    if (!_textController.isClosed) {
      _textController.add(text);
    }
  }

  void pushSharedFileForTest(SharedFileAttachment attachment) {
    pendingSharedFile = null;
    if (!_fileController.isClosed) {
      _fileController.add(attachment);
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

  void triggerClipboardCheckForTest() {
    if (!_clipboardCheckController.isClosed) {
      _clipboardCheckController.add(null);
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
    final file = pendingSharedFile;
    pendingSharedFile = null;
    if (file != null && !_fileController.isClosed) {
      _fileController.add(file);
    }
    return file;
  }

  @override
  Stream<SharedFileAttachment> get sharedFileStream => _fileController.stream;

  @override
  Future<SharedFileAttachment?> pickFile() async {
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
  Future<List<ReceivedDiskFile>> listReceivedFiles() async {
    if (_defaultReceiveDir != null) {
      return scanReceivedDirectory(_defaultReceiveDir);
    }
    return List<ReceivedDiskFile>.unmodifiable(seededReceivedFiles);
  }

  @override
  Future<bool> deleteReceivedFile(String sourcePath) async {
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
  Stream<void> get quickSendHotkeyStream => _hotkeyController.stream;

  @override
  Stream<void> get trayQuickSendStream => _trayQuickSendController.stream;

  @override
  Stream<void> get clipboardCheckStream => _clipboardCheckController.stream;

  @override
  void dispose() {
    unawaited(_textController.close());
    unawaited(_fileController.close());
    unawaited(_hotkeyController.close());
    unawaited(_trayQuickSendController.close());
    unawaited(_clipboardCheckController.close());
  }
}
