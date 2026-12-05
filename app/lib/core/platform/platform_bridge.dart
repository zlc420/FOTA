import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import '../config/app_config.dart';

/// Injectable platform bridge for OS-native capabilities:
/// - Android `WifiManager.MulticastLock` acquisition/release for reliable LAN UDP discovery
/// - Android `Intent.ACTION_SEND` (`text/plain`) system share sheet intake
abstract class PlatformBridge {
  Future<void> acquireMulticastLock();
  Future<void> releaseMulticastLock();
  Future<String?> pollSharedText();
  Stream<String> get sharedTextStream;
  void dispose();
}

class MethodChannelPlatformBridge implements PlatformBridge {
  MethodChannelPlatformBridge({
    MethodChannel? channel,
    bool? isAndroidOverride,
  })  : _channel = channel ?? const MethodChannel(channelName),
        _isAndroid = isAndroidOverride ?? Platform.isAndroid {
    if (_isAndroid) {
      _channel.setMethodCallHandler(_handleNativeCall);
    }
  }

  static const String channelName = 'com.fota.fota_app/platform';

  final MethodChannel _channel;
  final bool _isAndroid;
  final StreamController<String> _sharedTextController =
      StreamController<String>.broadcast();
  bool _disposed = false;
  Future<String?>? _inFlightPoll;

  @override
  Stream<String> get sharedTextStream => _sharedTextController.stream;

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (_disposed) return null;
    if (call.method == 'onSharedTextAvailable') {
      await pollSharedText();
    } else if (call.method == 'onSharedText' && call.arguments is String) {
      _emitSanitized(call.arguments as String);
    }
    return null;
  }

  void _emitSanitized(String? raw) {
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

  @override
  Future<void> acquireMulticastLock() async {
    if (!_isAndroid || _disposed) return;
    try {
      await _channel.invokeMethod<bool>('acquireMulticastLock');
    } catch (_) {
      // Best-effort on emulators or non-Wi-Fi environments.
    }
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
    _inFlightPoll ??= _doPollSharedText().whenComplete(() {
      _inFlightPoll = null;
    });
    return _inFlightPoll!;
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
  void dispose() {
    _disposed = true;
    if (_isAndroid) {
      _channel.setMethodCallHandler(null);
    }
    unawaited(_sharedTextController.close());
  }
}

class NoopPlatformBridge implements PlatformBridge {
  NoopPlatformBridge();

  final StreamController<String> _controller =
      StreamController<String>.broadcast();
  int multicastAcquireCount = 0;
  int multicastReleaseCount = 0;
  String? pendingSharedText;

  void pushSharedTextForTest(String text) {
    pendingSharedText = text;
    if (!_controller.isClosed) {
      _controller.add(text);
      pendingSharedText = null;
    }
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
    if (text != null && !_controller.isClosed) {
      _controller.add(text);
    }
    return text;
  }

  @override
  Stream<String> get sharedTextStream => _controller.stream;

  @override
  void dispose() {
    unawaited(_controller.close());
  }
}
