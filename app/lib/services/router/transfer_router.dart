import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../core/config/app_config.dart';
import '../../core/crypto/payload_cipher.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../../core/platform/platform_bridge.dart';
import '../../core/storage/clipboard_sync_store.dart';
import '../../core/storage/replay_store.dart';
import '../../core/storage/settings_store.dart';
import '../cloud_relay/cloud_relay_service.dart';
import '../discovery/lan_discovery_service.dart';
import '../file_transfer/file_transfer_manager.dart';
import '../lan_transfer/lan_transfer_service.dart';
import '../pairing/quick_pairing_service.dart';
import 'inbound_guard.dart';

/// Represents a quick-send item (1+ files or text) waiting for the user to
/// choose a target device when multiple paired clients are online at once.
class PendingTargetSelection {
  const PendingTargetSelection.files({
    required this.id,
    required this.files,
    required this.generation,
  })  : text = null,
        fromClipboard = false;

  const PendingTargetSelection.text({
    required this.id,
    required String this.text,
    required this.generation,
    this.fromClipboard = false,
  }) : files = const <SharedFileAttachment>[];

  final int id;
  final List<SharedFileAttachment> files;
  final String? text;
  final int generation;
  final bool fromClipboard;

  bool get isFiles => files.isNotEmpty;

  String get summaryLabel {
    if (isFiles) {
      if (files.length == 1) {
        return '文件：${files.first.fileName} '
            '(${SharedFileAttachment.formatBytes(files.first.sizeBytes)})';
      }
      final totalBytes = files.fold<int>(0, (sum, f) => sum + f.sizeBytes);
      return '共 ${files.length} 个文件：${files.first.fileName} 等 '
          '(${SharedFileAttachment.formatBytes(totalBytes)})';
    }
    final trimmed = (text ?? '').trim().replaceAll(RegExp(r'\s+'), ' ');
    final preview =
        trimmed.length > 36 ? '${trimmed.substring(0, 36)}…' : trimmed;
    return fromClipboard ? '剪贴板：$preview' : '文字：$preview';
  }
}

/// Unified controller orchestrating LAN direct transfer + Cloud encrypted relay,
/// 8-digit PAKE-grade mutual pairing, chunked E2EE file transfer, per-device
/// delivery state machine, and platform lifecycle / desktop tray & hotkey hooks.
class TransferRouter extends ChangeNotifier {
  TransferRouter({
    AppSettings? initialSettings,
    SettingsStore? settingsStore,
    ReplayStore? replayStore,
    PayloadCipher? cipher,
    PlatformBridge? platformBridge,
    NetworkInterfaceLister? interfaceLister,
    Duration cloudAckTimeout = ProtocolConstants.cloudAckTimeout,
    Duration cloudFileChunkAckTimeout =
        ProtocolConstants.cloudFileChunkAckTimeout,
    int cloudMaxSendAttempts = ProtocolConstants.cloudMaxSendAttempts,
    Duration lanRequestTimeout = ProtocolConstants.lanRequestTimeout,
    Duration lanFileChunkTimeout = ProtocolConstants.lanFileChunkTimeout,
    Duration pairingCodeTtl = ProtocolConstants.pairingCodeTtl,
    this.pairingSeekTimeout = const Duration(milliseconds: 650),
    String? officialRelayUrl,
    ClipboardSyncStore? clipboardSyncStore,
    Future<String?> Function()? clipboardReader,
    Future<void> Function(String text)? clipboardWriter,
    bool? primeClipboardOnStart,
    this.sharedAutoSendPeerWait = const Duration(seconds: 8),
    bool autoStart = true,
  })  : _settingsStore = settingsStore ?? SecureSettingsStore(),
        _clipboardSyncStore = clipboardSyncStore ??
            (settingsStore == null
                ? PrefsClipboardSyncStore()
                : InMemoryClipboardSyncStore()),
        _clipboardReader = clipboardReader ?? _readSystemClipboardText,
        _clipboardWriter = clipboardWriter ?? _writeSystemClipboardText,
        _primeClipboardOnStart = primeClipboardOnStart ??
            (PlatformAdapter.currentPlatform == DevicePlatform.windows &&
                (clipboardReader != null ||
                    (!Platform.environment.containsKey('FLUTTER_TEST') &&
                        platformBridge == null &&
                        settingsStore == null))),
        _replayStore = replayStore ?? PrefsReplayStore(),
        _ownsPlatformBridge = platformBridge == null,
        _platformBridge = platformBridge ?? MethodChannelPlatformBridge(),
        _hasExplicitSettings = initialSettings != null,
        _officialRelayUrl =
            (officialRelayUrl ?? ProtocolConstants.officialRelayUrl).trim(),
        _settings = initialSettings ??
            AppSettings(
              deviceId: AppSettings.generateDeviceId(),
              deviceSecret: AppSettings.generateDeviceSecret(),
              deviceSigningSeed: AppSettings.generateSigningSeed(),
              deviceName: PlatformAdapter.defaultDeviceName,
              roomId: AppSettings.generateRoomId(),
              pairKey: AppSettings.generatePairKey(),
              relayUrl:
                  (officialRelayUrl ?? ProtocolConstants.officialRelayUrl)
                      .trim(),
            ),
        _cipher = cipher ?? AesGcmPayloadCipher() {
    _sharedTextSub = _platformBridge.sharedTextStream.listen((sharedText) {
      if (_disposed) return;
      unawaited(quickDispatchText(sharedText, waitForPeer: true));
    });
    _sharedFileBatchSub =
        _platformBridge.sharedFilesBatchStream.listen((sharedFiles) {
      if (_disposed || sharedFiles.isEmpty) return;
      unawaited(quickDispatchFiles(sharedFiles, waitForPeer: true));
    });
    _shareRejectionSub =
        _platformBridge.shareIntakeRejectionStream.listen((reason) {
      if (_disposed) return;
      _emitNotice(reason);
    });
    _clipboardCheckSub = _platformBridge.clipboardCheckStream.listen((_) {
      requestClipboardSync();
    });
    _quickSendHotkeySub = _platformBridge.quickSendHotkeyStream.listen((_) {
      unawaited(_handleQuickSendHotkey());
    });
    _trayQuickSendSub = _platformBridge.trayQuickSendStream.listen((_) {
      unawaited(_handleTrayQuickSend());
    });

    _inboundGuard = InboundTransferGuard(
      cipher: _cipher,
      replayStore: _replayStore,
    );
    _inboundFileCoordinator = InboundFileCoordinator(
      cipher: _cipher,
      replayStore: _replayStore,
      receiveDirectoryProvider: _platformBridge.getDefaultReceiveDirectory,
    );
    _quickPairing = QuickPairingService(
      cipher: _cipher,
      codeTtl: pairingCodeTtl,
      shouldAutoRefreshOnExpiry: () =>
          !_disposed && _storageError == null && _settings.trustedPeers.isEmpty,
      onSessionChanged: () {
        if (!_disposed) {
          notifyListeners();
        }
      },
    );
    _lanDiscovery = LanDiscoveryService(
      onPeerDiscovered: _handleLanPeerDiscovered,
      onPeerExpired: _handleLanPeerExpired,
      isPairingOfferEnabled: () =>
          !_disposed && _storageError == null && _quickPairing.hasActiveSession,
      platformBridge: _platformBridge,
      interfaceLister: interfaceLister,
    );
    _lanTransfer = LanTransferService(
      cipher: _cipher,
      inboundGuard: _inboundGuard,
      inboundFileCoordinator: _inboundFileCoordinator,
      quickPairingService: _quickPairing,
      onCommitHostPairing: _handleHostPairingCommit,
      onIncomingTransfer: _handleIncomingTransfer,
      onInboundFileRejected: _handleInboundFileRejected,
      requestTimeout: lanRequestTimeout,
      fileChunkTimeout: lanFileChunkTimeout,
      isGenerationValid: (capturedGen) =>
          !_disposed &&
          _storageError == null &&
          capturedGen == _pairingGeneration &&
          _settings.routePreference != TransferRoutePreference.cloudOnly,
    );
    _cloudRelay = CloudRelayService(
      cipher: _cipher,
      inboundGuard: _inboundGuard,
      inboundFileCoordinator: _inboundFileCoordinator,
      onPeersUpdated: _handleCloudPeersUpdated,
      onIncomingTransfer: _handleIncomingTransfer,
      onStatusChanged: _handleCloudStatusChanged,
      ackTimeout: cloudAckTimeout,
      fileChunkAckTimeout: cloudFileChunkAckTimeout,
      maxSendAttempts: cloudMaxSendAttempts,
      isGenerationValid: (capturedGen) =>
          !_disposed &&
          _storageError == null &&
          capturedGen == _pairingGeneration &&
          _settings.routePreference != TransferRoutePreference.lanOnly,
    );

    if (_hasExplicitSettings &&
        !_primeClipboardOnStart &&
        !_settingsReady.isCompleted) {
      _settingsReady.complete();
    }
    if (autoStart) {
      unawaited(initialize());
    }
  }

  static Future<String?> _readSystemClipboardText() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    return data?.text;
  }

  static Future<void> _writeSystemClipboardText(String text) =>
      Clipboard.setData(ClipboardData(text: text));

  final SettingsStore _settingsStore;
  final ReplayStore _replayStore;
  final PlatformBridge _platformBridge;
  final bool _ownsPlatformBridge;
  final bool _hasExplicitSettings;
  final Duration pairingSeekTimeout;
  final String _officialRelayUrl;
  final PayloadCipher _cipher;
  final ClipboardSyncStore _clipboardSyncStore;
  final Future<String?> Function() _clipboardReader;
  final Future<void> Function(String text) _clipboardWriter;
  final bool _primeClipboardOnStart;

  /// How long a share-sheet intake waits for a paired device to come online
  /// (e.g. right after a cold start while LAN discovery runs) before giving up
  /// and leaving the item as a draft for manual sending.
  final Duration sharedAutoSendPeerWait;
  late final InboundTransferGuard _inboundGuard;
  late final InboundFileCoordinator _inboundFileCoordinator;
  late final QuickPairingService _quickPairing;
  late final LanDiscoveryService _lanDiscovery;
  late final LanTransferService _lanTransfer;
  late final CloudRelayService _cloudRelay;
  StreamSubscription<String>? _sharedTextSub;
  StreamSubscription<List<SharedFileAttachment>>? _sharedFileBatchSub;
  StreamSubscription<String>? _shareRejectionSub;
  StreamSubscription<void>? _quickSendHotkeySub;
  StreamSubscription<void>? _trayQuickSendSub;
  StreamSubscription<void>? _clipboardCheckSub;
  final Completer<void> _settingsReady = Completer<void>();
  final StreamController<String> _noticeController =
      StreamController<String>.broadcast();
  final Map<String, (String, int)> _lastKnownLan = {};
  final Set<String> _probingPeers = <String>{};
  String? _lastClipboardDigest;
  int _clipboardDigestEpoch = 0;
  int? _clipboardRetryGen;
  DateTime? _clipboardRetryNotBefore;
  bool _clipboardDigestLoaded = false;
  Future<void> _clipboardOp = Future<void>.value();
  Future<void> _clipboardDigestWriteOp = Future<void>.value();
  int _autoSendInFlight = 0;
  String? _lastSendFailureReason;

  AppSettings _settings;
  SettingsStorageException? _storageError;
  final Map<String, PeerDevice> _peers = {};
  final List<TransferRecord> _history = [];
  List<ReceivedDiskFile> _receivedFiles = const <ReceivedDiskFile>[];
  String? _pendingSharedDraft;
  final List<SharedFileAttachment> _pendingSharedFileDrafts = [];
  final List<PendingTargetSelection> _pendingTargetSelections = [];
  int _nextTargetSelectionId = 0;
  bool _quickSendInFlight = false;

  bool _cloudConnected = false;
  String? _statusMessage;
  int _pairingGeneration = 0;
  bool _networkEnabled = false;
  bool _disposed = false;
  Future<void> _serviceOp = Future<void>.value();
  Future<void> _settingsOp = Future<void>.value();

  Future<T> _runSettingsOp<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _settingsOp = _settingsOp.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  AppSettings get settings => _settings;
  PayloadCipher get cipher => _cipher;
  SettingsStorageException? get storageError => _storageError;
  List<PeerDevice> get peers => _peers.values.toList(growable: false);
  List<PeerDevice> get onlineTrustedPeers => _peers.values
      .where(
        (p) =>
            _settings.trustedPeers.containsKey(p.deviceId) &&
            (p.isLanReachable || p.cloudOnline),
      )
      .toList(growable: false);
  List<TransferRecord> get history => List.unmodifiable(_history);
  List<ReceivedDiskFile> get receivedFiles => List.unmodifiable(_receivedFiles);
  bool get lanReady => _lanTransfer.isRunning;
  int? get lanBoundPort => _lanTransfer.boundPort;
  int? get lanDiscoveryBoundPort => _lanDiscovery.boundDiscoveryPort;
  bool get cloudConnected => _cloudConnected;
  bool get hasCloudServiceConfigured => _settings.relayUrl.trim().isNotEmpty;
  bool get isPaired => _settings.trustedPeers.isNotEmpty;
  ActivePairingCode? get activePairingCode => _quickPairing.activeSession;
  String? get statusMessage => _storageError?.message ?? _statusMessage;
  String? get pendingSharedDraft => _pendingSharedDraft;
  SharedFileAttachment? get pendingSharedFileDraft =>
      _pendingSharedFileDrafts.isEmpty ? null : _pendingSharedFileDrafts.first;
  List<SharedFileAttachment> get pendingSharedFileDrafts =>
      List<SharedFileAttachment>.unmodifiable(_pendingSharedFileDrafts);
  PendingTargetSelection? get activeTargetSelection =>
      _pendingTargetSelections.isEmpty ? null : _pendingTargetSelections.first;
  List<PendingTargetSelection> get pendingTargetSelections =>
      List<PendingTargetSelection>.unmodifiable(_pendingTargetSelections);

  /// Short user-facing notices (auto-send results, clipboard sync, receive
  /// errors) that the UI surfaces as snackbars.
  Stream<String> get notices => _noticeController.stream;

  /// True while a quick-send / share-sheet item is being sent automatically.
  bool get isAutoSending => _autoSendInFlight > 0;

  void _emitNotice(String message) {
    if (_disposed || _noticeController.isClosed) return;
    _noticeController.add(message);
  }

  bool get _hasReachableTrustedPeer => onlineTrustedPeers.isNotEmpty;

  void _storeFileDrafts(List<SharedFileAttachment> files) {
    if (files.isEmpty) return;
    _pendingSharedFileDrafts.addAll(files);
  }

  void _retainTextDraft(String text) {
    final existing = _pendingSharedDraft;
    if (existing == null || existing.isEmpty || existing == text) {
      _pendingSharedDraft = text;
    } else {
      _pendingSharedDraft = '$existing\n$text';
    }
  }

  void _cancelPendingTargetSelectionsOnPairingChange() {
    if (_pendingTargetSelections.isEmpty) return;
    final cancelled = List<PendingTargetSelection>.of(_pendingTargetSelections);
    _pendingTargetSelections.clear();
    final aggregatedFiles = <SharedFileAttachment>[];
    var retainedAnyNonClipboard = false;
    for (final item in cancelled) {
      if (item.isFiles) {
        aggregatedFiles.addAll(item.files);
        retainedAnyNonClipboard = true;
      } else if (!item.fromClipboard && item.text != null) {
        _retainTextDraft(item.text!);
        retainedAnyNonClipboard = true;
      }
    }
    if (aggregatedFiles.isNotEmpty) {
      _storeFileDrafts(aggregatedFiles);
    }
    if (retainedAnyNonClipboard) {
      _emitNotice('配对已变更，待发内容已保留在待发区');
    } else {
      _emitNotice('配对已变更，剪贴板发送已取消');
    }
  }

  /// Unified quick-send entry point for any text (OS Share Sheet, composer when
  /// 2+ clients are online, or hotkey/tray clipboard quick-send):
  /// - 1 online paired client -> sends immediately without confirmation
  /// - >= 2 online paired clients -> prompts user to pick target client
  /// - unpaired / 0 online -> retains in draft composer
  Future<void> quickDispatchText(
    String sharedText, {
    bool waitForPeer = false,
    bool fromClipboard = false,
    int? expectedGeneration,
    int? initialDigestEpoch,
  }) async {
    await _settingsReady.future;
    if (_disposed) return;
    if (expectedGeneration != null &&
        expectedGeneration != _pairingGeneration) {
      if (!fromClipboard && sharedText.trim().isNotEmpty) {
        _retainTextDraft(sharedText);
        _emitNotice('配对已变更，分享的文字已保留，请确认后再发送');
        notifyListeners();
      } else if (fromClipboard) {
        _emitNotice('发送已取消（配对组已变更）');
      }
      return;
    }
    if (sharedText.trim().isEmpty) {
      if (fromClipboard) _emitNotice('当前剪贴板为空');
      return;
    }
    if (_storageError != null || _settings.trustedPeers.isEmpty) {
      if (!fromClipboard) {
        _retainTextDraft(sharedText);
      } else {
        _emitNotice(
          _storageError != null
              ? '存储异常：${_storageError!.message}'
              : '尚未配对设备，请先输入 8 位数字配对码连接',
        );
      }
      notifyListeners();
      return;
    }
    final intakeGen = expectedGeneration ?? _pairingGeneration;
    _autoSendInFlight++;
    notifyListeners();
    try {
      await _prepareQuickSendTargets(
        waitForPeer: waitForPeer,
        expectedGen: intakeGen,
      );
      if (_disposed) return;
      if (intakeGen != _pairingGeneration) {
        if (!fromClipboard) {
          _retainTextDraft(sharedText);
          _emitNotice('配对已变更，分享的文字已保留，请确认后再发送');
        } else {
          _emitNotice('发送已取消（配对组已变更）');
        }
        return;
      }
      final targets = onlineTrustedPeers;
      if (targets.isEmpty) {
        if (!fromClipboard) {
          _retainTextDraft(sharedText);
          _emitNotice('已配对设备暂不在线（文字已保留，可稍后点击发送）');
        } else {
          _emitNotice('已配对设备暂不在线，请确认两台设备已打开 FOTA');
        }
        return;
      }
      if (targets.length >= 2) {
        unawaited(_platformBridge.showMainWindow());
        _pendingTargetSelections.add(
          PendingTargetSelection.text(
            id: ++_nextTargetSelectionId,
            text: sharedText,
            generation: intakeGen,
            fromClipboard: fromClipboard,
          ),
        );
        return;
      }
      await _sendQuickTextToTarget(
        sharedText,
        target: targets.single,
        fromClipboard: fromClipboard,
        expectedGen: intakeGen,
        initialDigestEpoch: initialDigestEpoch,
      );
    } finally {
      _autoSendInFlight--;
      if (!_disposed) notifyListeners();
    }
  }

  /// Unified quick-send entry point for any 1+ files/photos/documents from
  /// Android Share Sheet (`ACTION_SEND` / `ACTION_SEND_MULTIPLE`), Windows
  /// Explorer `Send to -> FOTA`, Windows drag-and-drop (`WM_DROPFILES`), CLI
  /// arguments, or the in-app `选择文件` picker:
  /// - 1 online paired client -> sends immediately without confirmation
  /// - >= 2 online paired clients -> prompts user to pick target client
  /// - unpaired / 0 online -> retains in draft composer
  Future<void> quickDispatchFiles(
    List<SharedFileAttachment> sharedFiles, {
    bool waitForPeer = false,
  }) async {
    if (sharedFiles.isEmpty) return;
    await _settingsReady.future;
    if (_disposed) return;
    if (_storageError != null || _settings.trustedPeers.isEmpty) {
      _storeFileDrafts(sharedFiles);
      notifyListeners();
      return;
    }
    final intakeGen = _pairingGeneration;
    _autoSendInFlight++;
    notifyListeners();
    try {
      await _prepareQuickSendTargets(
        waitForPeer: waitForPeer,
        expectedGen: intakeGen,
      );
      if (_disposed) return;
      if (intakeGen != _pairingGeneration) {
        _storeFileDrafts(sharedFiles);
        _emitNotice('配对已变更，分享的文件已保留，请确认后再发送');
        return;
      }
      final targets = onlineTrustedPeers;
      if (targets.isEmpty) {
        _storeFileDrafts(sharedFiles);
        _emitNotice('已配对设备暂不在线（文件已保留，可稍后点击发送）');
        return;
      }
      if (targets.length >= 2) {
        unawaited(_platformBridge.showMainWindow());
        _pendingTargetSelections.add(
          PendingTargetSelection.files(
            id: ++_nextTargetSelectionId,
            files: List<SharedFileAttachment>.unmodifiable(sharedFiles),
            generation: intakeGen,
          ),
        );
        return;
      }
      await _sendFilesBatchToTarget(
        sharedFiles,
        target: targets.single,
        expectedGen: intakeGen,
      );
    } finally {
      _autoSendInFlight--;
      if (!_disposed) notifyListeners();
    }
  }

  /// Resolves the active multi-peer target-device picker prompt.
  Future<SendResult?> resolveTargetSelection(
    int selectionId, {
    PeerDevice? target,
    bool broadcastAll = false,
    bool cancelToDraft = false,
  }) async {
    final idx =
        _pendingTargetSelections.indexWhere((s) => s.id == selectionId);
    if (idx < 0) return null;
    final selection = _pendingTargetSelections.removeAt(idx);
    notifyListeners();

    if (cancelToDraft ||
        selection.generation != _pairingGeneration ||
        (!broadcastAll && target == null)) {
      if (selection.isFiles) {
        _storeFileDrafts(selection.files);
      } else if (!selection.fromClipboard && selection.text != null) {
        _retainTextDraft(selection.text!);
      }
      if (selection.generation != _pairingGeneration) {
        _emitNotice('配对已变更，待发内容已保留在待发区');
      } else if (!selection.fromClipboard) {
        _emitNotice('已取消发送，内容已保留在待发区');
      }
      if (!_disposed) notifyListeners();
      return null;
    }

    _autoSendInFlight++;
    notifyListeners();
    try {
      if (selection.isFiles) {
        return await _sendFilesBatchToTarget(
          selection.files,
          target: broadcastAll ? null : target,
          expectedGen: selection.generation,
        );
      }
      return await _sendQuickTextToTarget(
        selection.text ?? '',
        target: broadcastAll ? null : target,
        fromClipboard: selection.fromClipboard,
        expectedGen: selection.generation,
      );
    } finally {
      _autoSendInFlight--;
      if (!_disposed) notifyListeners();
    }
  }

  Future<SendResult> _sendQuickTextToTarget(
    String text, {
    required PeerDevice? target,
    required bool fromClipboard,
    required int expectedGen,
    int? initialDigestEpoch,
  }) async {
    if (_disposed) {
      return const SendResult(message: '服务已停止');
    }
    if (expectedGen != _pairingGeneration) {
      if (!fromClipboard) {
        _retainTextDraft(text);
        _emitNotice('配对已变更，待发内容已保留在待发区');
      } else {
        _emitNotice('发送已取消（配对组已变更）');
      }
      return const SendResult(message: '发送已取消（配对组已变更）');
    }
    final digestEpoch = initialDigestEpoch ?? _clipboardDigestEpoch;
    final result = await sendText(text, target: target);
    if (_disposed) return result;
    if (result.deliveredCount > 0) {
      final hasFailedRecipients = result.failedCount > 0;
      if (!fromClipboard && hasFailedRecipients) {
        _retainTextDraft(text);
      }
      if (_clipboardDigestEpoch == digestEpoch &&
          (fromClipboard || await _readClipboardSafely() == text) &&
          _clipboardDigestEpoch == digestEpoch) {
        await _rememberClipboardDigest(text);
      }
      if (_disposed) return result;
      if (!fromClipboard && hasFailedRecipients) {
        _emitNotice('${result.message}（文字已保留，可稍后对未送达设备重试）');
      } else {
        _emitNotice('已自动发送：${result.message}');
      }
    } else {
      if (!fromClipboard) {
        _retainTextDraft(text);
        _emitNotice('${result.message}（文字已保留，可稍后点击发送）');
      } else {
        _emitNotice(result.message);
      }
    }
    return result;
  }

  Future<SendResult> _sendFilesBatchToTarget(
    List<SharedFileAttachment> files, {
    required PeerDevice? target,
    required int expectedGen,
  }) async {
    if (files.length == 1) {
      _emitNotice('正在发送「${files.first.fileName}」…');
    } else {
      _emitNotice('正在发送 ${files.length} 个文件…');
    }
    final failedFiles = <SharedFileAttachment>[];
    SendResult lastResult = const SendResult(message: '');
    for (var i = 0; i < files.length; i++) {
      if (_disposed) return lastResult;
      if (expectedGen != _pairingGeneration) {
        failedFiles.addAll(files.sublist(i));
        _storeFileDrafts(failedFiles);
        _emitNotice('配对已变更，未发送的文件已保留在待发区');
        return lastResult;
      }
      final current = files[i];
      lastResult = await sendFile(
        File(current.path),
        preferredFileName: current.fileName,
        mimeHint: current.mimeType,
        target: target,
      );
      if (_disposed) return lastResult;
      if (lastResult.deliveredCount == 0 || lastResult.failedCount > 0) {
        failedFiles.add(current);
      }
    }
    if (failedFiles.isEmpty) {
      if (files.length == 1) {
        _emitNotice('已自动发送：${lastResult.message}');
      } else {
        _emitNotice('已自动发送全部 ${files.length} 个文件（${lastResult.message}）');
      }
    } else {
      _storeFileDrafts(failedFiles);
      if (files.length == 1) {
        _emitNotice('${lastResult.message}（文件已保留，可稍后点击发送）');
      } else {
        final okCount = files.length - failedFiles.length;
        _emitNotice(
          '已发送 $okCount/${files.length} 个文件，失败的 ${failedFiles.length} 个已保留在待发区',
        );
      }
    }
    return lastResult;
  }

  Future<void> _prepareQuickSendTargets({
    required bool waitForPeer,
    required int expectedGen,
  }) async {
    if (waitForPeer) {
      await _waitForReachableTrustedPeer();
      if (_disposed || expectedGen != _pairingGeneration) return;
      if (_settings.trustedPeers.length >= 2 &&
          onlineTrustedPeers.length < _settings.trustedPeers.length &&
          sharedAutoSendPeerWait > Duration.zero) {
        await _reviveTrustedPeersViaProbe();
        if (onlineTrustedPeers.length < _settings.trustedPeers.length) {
          final settle = sharedAutoSendPeerWait < const Duration(milliseconds: 220)
              ? sharedAutoSendPeerWait
              : const Duration(milliseconds: 220);
          await Future<void>.delayed(settle);
        }
      }
    } else if (onlineTrustedPeers.length < _settings.trustedPeers.length) {
      await _reviveTrustedPeersViaProbe();
    }
  }

  /// Waits (bounded) until at least one paired device is reachable, probing
  /// last-known LAN addresses so a just-launched app can send immediately.
  Future<void> _waitForReachableTrustedPeer() async {
    if (_hasReachableTrustedPeer) return;
    await _reviveTrustedPeersViaProbe();
    final deadline = DateTime.now().add(sharedAutoSendPeerWait);
    while (!_disposed &&
        !_hasReachableTrustedPeer &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  /// Probes the last-known LAN address of every paired device that is not
  /// currently marked reachable and restores it when it answers.
  Future<void> _reviveTrustedPeersViaProbe() async {
    final gen = _pairingGeneration;
    final candidates = <String, (String, int)>{};
    for (final id in _settings.trustedPeers.keys) {
      final live = _peers[id];
      if (live != null && (live.isLanReachable || live.cloudOnline)) continue;
      final known = _lastKnownLan[id];
      if (known != null) candidates[id] = known;
    }
    if (candidates.isEmpty || !_lanTransfer.isRunning) return;
    await Future.wait(candidates.entries.map((entry) async {
      final ok = await _lanTransfer.probePeer(
        address: entry.value.$1,
        port: entry.value.$2,
        expectedDeviceId: entry.key,
      );
      if (!ok || _disposed || gen != _pairingGeneration) return;
      final trusted = _settings.trustedPeers[entry.key];
      if (trusted == null) return;
      final existing = _peers[entry.key];
      final now = DateTime.now();
      _peers[entry.key] = existing != null
          ? existing.copyWith(
              lanAddress: entry.value.$1,
              lanPort: entry.value.$2,
              lanLastSeen: now,
            )
          : PeerDevice(
              deviceId: entry.key,
              deviceName: trusted.displayName,
              platform: trusted.platform,
              lanAddress: entry.value.$1,
              lanPort: entry.value.$2,
              lanLastSeen: now,
            );
      _lanDiscovery.registerPeerAddressHint(entry.value.$1);
      _lanDiscovery.markPeerSeen(entry.key);
    }));
    if (!_disposed) {
      notifyListeners();
      _maybeRetryPendingClipboardSync();
    }
  }

  void _handleInboundFileRejected(String reason) {
    if (_disposed) return;
    final friendly = _friendlyFailureReason(reason);
    _statusMessage = '接收文件失败：$friendly';
    _emitNotice('接收文件失败：$friendly（$reason）');
    notifyListeners();
  }

  /// Maps low-level transfer diagnostics to an actionable Chinese hint.
  static String _friendlyFailureReason(String raw) {
    final lower = raw.toLowerCase();
    if (lower.contains('publish') ||
        lower.contains('storage error') ||
        lower.contains('finalization')) {
      return '接收端无法保存文件（可能被杀毒软件或同步盘占用）';
    }
    if (lower.contains('not paired') ||
        lower.contains('authentication') ||
        lower.contains('room mismatch') ||
        lower.contains('recipient mismatch') ||
        lower.contains('stale')) {
      return '配对信息不一致，请重新配对';
    }
    if (lower.contains('clock')) {
      return '两台设备系统时间相差过大，请校准时间';
    }
    if (lower.contains('timeout') || lower.contains('network')) {
      return '网络连接中断或超时';
    }
    if (lower.contains('too many')) {
      return '接收端正忙，请稍后重试';
    }
    return '对方未确认接收';
  }

  /// Requests a (serialized) check of the local clipboard: newly copied text is
  /// sent to paired devices automatically when clipboard sync is enabled.
  void requestClipboardSync() {
    if (_disposed) return;
    _clipboardOp = _clipboardOp.then((_) async {
      try {
        await _syncClipboardIfChanged();
      } catch (e) {
        // Never break the serialized chain: later copies must still sync.
        debugPrint('FOTA clipboard sync failed: $e');
      }
    });
  }

  Future<String> _clipboardDigestOf(String text) =>
      _cipher.computeStreamSha256(
        Stream<List<int>>.value(utf8.encode('fota-clipboard:$text')),
      );

  Future<void> _ensureClipboardDigestLoaded() async {
    if (_clipboardDigestLoaded) return;
    final epochBeforeLoad = _clipboardDigestEpoch;
    final stored = await _clipboardSyncStore.readDigest();
    _clipboardDigestLoaded = true;
    if (_clipboardDigestEpoch == epochBeforeLoad) {
      _lastClipboardDigest ??= stored;
    }
  }

  Future<void> _rememberClipboardDigest(String text) async {
    final epoch = ++_clipboardDigestEpoch;
    final digest = await _clipboardDigestOf(text);
    if (epoch != _clipboardDigestEpoch) return;
    _lastClipboardDigest = digest;
    _clipboardDigestLoaded = true;
    _clipboardDigestWriteOp = _clipboardDigestWriteOp.then((_) async {
      if (epoch == _clipboardDigestEpoch) {
        await _clipboardSyncStore.writeDigest(digest);
      }
    });
    await _clipboardDigestWriteOp;
  }

  Future<String?> _readClipboardSafely() async {
    try {
      return await _clipboardReader();
    } catch (_) {
      return null;
    }
  }

  /// Records the current clipboard as already synced without sending it, so
  /// text copied before the desktop app started is not pushed unexpectedly.
  Future<void> _primeClipboardBaseline() async {
    final text = await _readClipboardSafely();
    if (text == null || text.trim().isEmpty) return;
    await _rememberClipboardDigest(text);
  }

  Future<void> _syncClipboardIfChanged() async {
    if (_disposed) return;
    await _settingsReady.future;
    bool isEligible() =>
        !_disposed &&
        _storageError == null &&
        _settings.clipboardSync &&
        _settings.trustedPeers.isNotEmpty;
    if (!isEligible()) {
      return;
    }
    final gen = _pairingGeneration;
    final digestEpoch = _clipboardDigestEpoch;
    final text = await _readClipboardSafely();
    if (!isEligible() ||
        gen != _pairingGeneration ||
        text == null ||
        text.trim().isEmpty) {
      return;
    }
    if (text.length > ProtocolConstants.maxSharedTextChars) return;
    await _ensureClipboardDigestLoaded();
    final digest = await _clipboardDigestOf(text);
    if (!isEligible() || gen != _pairingGeneration) return;
    if (digest == _lastClipboardDigest) {
      _clipboardRetryGen = null;
      return;
    }
    if (!_hasReachableTrustedPeer) {
      await _reviveTrustedPeersViaProbe();
      if (!isEligible() || gen != _pairingGeneration) return;
      // Leave the digest untouched and retry once a paired device appears.
      if (!_hasReachableTrustedPeer) {
        _markClipboardRetryPending(gen, backoff: Duration.zero);
        return;
      }
    }
    if (!isEligible() || gen != _pairingGeneration) return;
    final result = await sendText(text);
    if (_disposed) return;
    if (result.deliveredCount > 0) {
      _clipboardRetryGen = null;
      // Commit the synced digest only after a confirmed delivery, and only if
      // no newer clipboard update (e.g. an incoming transfer written to the
      // local clipboard while sendText was in flight) has superseded it.
      if (_clipboardDigestEpoch == digestEpoch) {
        await _rememberClipboardDigest(text);
      }
      _emitNotice('剪贴板已同步：${result.message}');
    } else if (isEligible() && gen == _pairingGeneration) {
      _markClipboardRetryPending(gen, backoff: const Duration(seconds: 5));
      _emitNotice('剪贴板同步失败：${result.message}');
    }
  }

  void _markClipboardRetryPending(int gen, {required Duration backoff}) {
    _clipboardRetryGen = gen;
    _clipboardRetryNotBefore = DateTime.now().add(backoff);
  }

  /// Re-runs a clipboard check that was deferred because no paired device was
  /// reachable (or delivery failed), once presence information improves.
  void _maybeRetryPendingClipboardSync() {
    final pendingGen = _clipboardRetryGen;
    if (pendingGen == null || _disposed) return;
    if (pendingGen != _pairingGeneration || !_settings.clipboardSync) {
      _clipboardRetryGen = null;
      return;
    }
    if (!_hasReachableTrustedPeer) return;
    final notBefore = _clipboardRetryNotBefore;
    if (notBefore != null && DateTime.now().isBefore(notBefore)) return;
    _clipboardRetryGen = null;
    requestClipboardSync();
  }

  /// Atomically consumes any text shared into FOTA via Android's system Share Sheet.
  String? consumeSharedDraft() {
    final draft = _pendingSharedDraft;
    _pendingSharedDraft = null;
    return draft;
  }

  /// Atomically consumes one pending file draft shared into FOTA.
  SharedFileAttachment? consumeSharedFileDraft() {
    if (_pendingSharedFileDrafts.isEmpty) return null;
    return _pendingSharedFileDrafts.removeAt(0);
  }

  /// Atomically consumes all pending file drafts shared into FOTA as a batch.
  List<SharedFileAttachment> consumeSharedFileDrafts() {
    if (_pendingSharedFileDrafts.isEmpty) {
      return const <SharedFileAttachment>[];
    }
    final batch = List<SharedFileAttachment>.unmodifiable(
      List<SharedFileAttachment>.of(_pendingSharedFileDrafts),
    );
    _pendingSharedFileDrafts.clear();
    return batch;
  }

  /// Reads the current clipboard and dispatches it via [quickDispatchText]
  /// (direct send when 1 client is online, target picker when >= 2 are online).
  /// Captures `_pairingGeneration` BEFORE reading the clipboard so a pairing
  /// rotation during `_readClipboardSafely()` never transmits clipboard contents
  /// to a replacement pairing.
  Future<void> quickDispatchClipboard() async {
    await _settingsReady.future;
    if (_disposed) return;
    final gen = _pairingGeneration;
    final digestEpoch = _clipboardDigestEpoch;
    final text = await _readClipboardSafely() ?? '';
    if (_disposed) return;
    if (gen != _pairingGeneration) {
      _emitNotice('发送已取消（配对组已变更）');
      return;
    }
    await quickDispatchText(
      text,
      waitForPeer: false,
      fromClipboard: true,
      expectedGeneration: gen,
      initialDigestEpoch: digestEpoch,
    );
  }

  /// Opens the native OS file picker (Android `ACTION_OPEN_DOCUMENT` / Windows `GetOpenFileNameW`).
  Future<SharedFileAttachment?> pickFile() => _platformBridge.pickFile();

  /// Refreshes the directory-backed list of received files on disk so files in
  /// Android `noBackupFilesDir/received_files` or Windows `Downloads\FOTA`
  /// remain accessible across restarts, history clears, or capacity eviction.
  Future<void> refreshReceivedFiles() async {
    if (_disposed) return;
    final files = await _platformBridge.listReceivedFiles();
    if (_disposed) return;
    _receivedFiles = files;
    notifyListeners();
  }

  /// Exports an app-private received file via Android SAF (`ACTION_CREATE_DOCUMENT`)
  /// or reveals it in Windows Explorer so users can directly open/save received files.
  Future<bool> exportOrRevealReceivedFile(TransferRecord record) async {
    final savedPath = record.savedPath;
    if (savedPath == null || savedPath.trim().isEmpty) return false;
    return _platformBridge.exportOrRevealReceivedFile(
      sourcePath: savedPath,
      suggestedName: record.fileName ?? 'received_file',
      mimeType: record.mimeType ?? 'application/octet-stream',
    );
  }

  /// Exports or reveals a received file directly from the directory-backed index.
  Future<bool> exportOrRevealDiskFile(ReceivedDiskFile file) {
    return _platformBridge.exportOrRevealReceivedFile(
      sourcePath: file.filePath,
      suggestedName: file.fileName,
      mimeType: file.mimeType,
    );
  }

  /// Deletes a received file from the receive directory and synchronizes state.
  Future<bool> deleteReceivedDiskFile(ReceivedDiskFile file) async {
    final deleted = await _platformBridge.deleteReceivedFile(file.filePath);
    if (!deleted || _disposed) return deleted;
    for (var i = 0; i < _history.length; i++) {
      if (_history[i].savedPath == file.filePath) {
        _history[i] = _history[i].copyWith(clearSavedPath: true);
      }
    }
    await refreshReceivedFiles();
    return true;
  }

  Future<void> _handleQuickSendHotkey() async {
    if (_disposed || !_settings.enableGlobalHotkey) {
      return;
    }
    await _executeQuickSend(sourceLabel: '快捷键快传');
  }

  Future<void> _handleTrayQuickSend() async {
    if (_disposed) {
      return;
    }
    await _executeQuickSend(sourceLabel: '托盘快传');
  }

  Future<void> _executeQuickSend({required String sourceLabel}) async {
    if (_disposed || _quickSendInFlight) {
      return;
    }
    _quickSendInFlight = true;
    try {
      if (onlineTrustedPeers.length >= 2) {
        await quickDispatchClipboard();
        return;
      }
      final targets = onlineTrustedPeers;
      final result = await sendClipboard(
        target: targets.length == 1 ? targets.single : null,
      );
      if (!_disposed) {
        _statusMessage = '$sourceLabel：${result.message}';
        notifyListeners();
      }
    } finally {
      _quickSendInFlight = false;
    }
  }

  Future<void> initialize({bool startNetwork = true}) =>
      _runSettingsOp(() async {
        if (!_hasExplicitSettings) {
          try {
            _settings = await _settingsStore.loadOrCreate();
            _storageError = null;
          } on SettingsStorageException catch (e) {
            _storageError = e;
            if (!_settingsReady.isCompleted) _settingsReady.complete();
            notifyListeners();
            return;
          }
        }

        // Auto-heal placeholder device names (e.g. Android 'localhost') using
        // the native OS device/model name, and synchronize official cloud config.
        final nativeName = await _platformBridge.getNativeDeviceName();
        var patched = _settings;
        var needsSave = false;
        if (nativeName != null &&
            AppSettings.isPlaceholderDeviceName(patched.deviceName)) {
          patched = patched.copyWith(deviceName: nativeName);
          needsSave = true;
        }
        if (!_hasExplicitSettings) {
          if (_officialRelayUrl.isNotEmpty &&
              AppSettings.validateRelayUrl(_officialRelayUrl).isValid &&
              patched.relayUrl != _officialRelayUrl) {
            patched = patched.copyWith(relayUrl: _officialRelayUrl);
            needsSave = true;
          }
          if (patched.routePreference != TransferRoutePreference.auto) {
            patched = patched.copyWith(
              routePreference: TransferRoutePreference.auto,
            );
            needsSave = true;
          }
        }
        if (needsSave) {
          _settings = patched;
          try {
            await _settingsStore.save(patched);
          } catch (_) {
            // Keep healed in-memory settings even if preference write is transient.
          }
        }
        if (_primeClipboardOnStart) {
          await _primeClipboardBaseline();
        }
        if (!_settingsReady.isCompleted) _settingsReady.complete();
        notifyListeners();

        await _platformBridge.configureDesktopIntegration(
          minimizeToTray: _settings.minimizeToTray,
          enableGlobalHotkey: _settings.enableGlobalHotkey,
        );
        await _platformBridge.pollSharedText();
        await _platformBridge.pollSharedFile();
        await refreshReceivedFiles();
        if (startNetwork) {
          await startServices();
        }
      });

  /// Re-evaluates LAN & Cloud channels and checks pending share intents when
  /// the application returns to the foreground.
  Future<void> handleAppResumed() async {
    if (_disposed) return;
    await _platformBridge.pollSharedText();
    await _platformBridge.pollSharedFile();
    await refreshReceivedFiles();
    if (_storageError != null) return;

    _serviceOp = _serviceOp.then((_) async {
      if (_disposed || _storageError != null) return;
      final snapshot = _settings;
      final snapshotGen = _pairingGeneration;

      if (snapshot.routePreference != TransferRoutePreference.cloudOnly) {
        var restartedHttp = false;
        if (!_lanTransfer.isRunning) {
          await _lanTransfer.start(snapshot, settingsGeneration: snapshotGen);
          restartedHttp = _lanTransfer.isRunning;
        }
        if (!_lanDiscovery.isRunning || restartedHttp) {
          await _lanDiscovery.start(
            snapshot,
            inboundHttpAvailable: _lanTransfer.isRunning,
            boundHttpPort: _lanTransfer.boundPort,
          );
        }
      }

      if (_disposed || _pairingGeneration != snapshotGen) return;
      if (snapshot.routePreference != TransferRoutePreference.cloudOnly) {
        // Re-announce right away so peers see this device again immediately
        // after it returns from background instead of after the next tick.
        unawaited(_lanDiscovery.triggerImmediateAnnounce());
        unawaited(_reviveTrustedPeersViaProbe());
      }

      if (snapshot.routePreference != TransferRoutePreference.lanOnly) {
        await _cloudRelay.reconnectIfNeeded();
      }
      notifyListeners();
    });
    return _serviceOp;
  }

  Future<void> resetCredentialsAndStart({bool startNetwork = true}) =>
      _runSettingsOp(() async {
        var fresh = await _settingsStore.resetCredentials();
        var needsSave = false;
        final nativeName = await _platformBridge.getNativeDeviceName();
        if (nativeName != null &&
            fresh.deviceName != nativeName &&
            (AppSettings.isPlaceholderDeviceName(fresh.deviceName) ||
                fresh.deviceName == PlatformAdapter.defaultDeviceName)) {
          fresh = fresh.copyWith(deviceName: nativeName);
          needsSave = true;
        }
        if (_officialRelayUrl.isNotEmpty &&
            AppSettings.validateRelayUrl(_officialRelayUrl).isValid &&
            fresh.relayUrl != _officialRelayUrl) {
          fresh = fresh.copyWith(relayUrl: _officialRelayUrl);
          needsSave = true;
        }
        if (fresh.routePreference != TransferRoutePreference.auto) {
          fresh = fresh.copyWith(
            routePreference: TransferRoutePreference.auto,
          );
          needsSave = true;
        }
        if (needsSave) {
          await _settingsStore.save(fresh);
        }
        _settings = fresh;
        _storageError = null;
        _pairingGeneration++;
        _cancelPendingTargetSelectionsOnPairingChange();
        _peers.clear();
        _lastKnownLan.clear();
        _lanDiscovery.clearAddressHints();
        _quickPairing.clearSession();
        _lanTransfer.abortActiveOutboundTransfers();
        _cloudRelay.abortActiveOutboundTransfers();
        await _inboundFileCoordinator.abortAllSessions();
        await _platformBridge.configureDesktopIntegration(
          minimizeToTray: _settings.minimizeToTray,
          enableGlobalHotkey: _settings.enableGlobalHotkey,
        );
        notifyListeners();
        if (startNetwork) {
          await startServices();
        }
      });

  Future<void> startServices() {
    _networkEnabled = true;
    _serviceOp = _serviceOp.then((_) => _startServicesLocked());
    return _serviceOp;
  }

  Future<void> _startServicesLocked() async {
    if (_disposed || _storageError != null) return;
    final snapshot = _settings;
    final snapshotGen = _pairingGeneration;

    if (snapshot.routePreference == TransferRoutePreference.cloudOnly) {
      await _lanDiscovery.stop();
      await _lanTransfer.stop();
      _clearLanPeerStates();
    } else {
      if (snapshot.trustedPeers.isEmpty) {
        await _quickPairing.ensureActiveCode();
      }
      if (_lanTransfer.isRunning &&
          _lanTransfer.configuredPort == snapshot.httpPort) {
        _lanTransfer.updateActiveGenerationAndSettings(
          snapshot,
          settingsGeneration: snapshotGen,
        );
      } else {
        await _lanTransfer.start(snapshot, settingsGeneration: snapshotGen);
      }
      await _lanDiscovery.start(
        snapshot,
        inboundHttpAvailable: _lanTransfer.isRunning,
        boundHttpPort: _lanTransfer.boundPort,
      );
    }

    if (_disposed || _pairingGeneration != snapshotGen) {
      return;
    }

    if (snapshot.routePreference == TransferRoutePreference.lanOnly) {
      await _cloudRelay.stop();
      _cloudConnected = false;
      _statusMessage = null;
      _clearCloudPeerStates();
    } else {
      await _cloudRelay.start(snapshot, settingsGeneration: snapshotGen);
    }

    notifyListeners();
  }

  void _clearLanPeerStates() {
    final toRemove = <String>[];
    _peers.forEach((id, peer) {
      if (peer.cloudOnline) {
        _peers[id] = peer.copyWith(clearLan: true);
      } else {
        toRemove.add(id);
      }
    });
    for (final id in toRemove) {
      _peers.remove(id);
    }
  }

  void _clearCloudPeerStates() {
    final toRemove = <String>[];
    _peers.forEach((id, peer) {
      if (peer.isLanReachable) {
        _peers[id] = peer.copyWith(cloudOnline: false);
      } else {
        toRemove.add(id);
      }
    });
    for (final id in toRemove) {
      _peers.remove(id);
    }
  }

  Future<void> updateSettings(
    AppSettings updated, {
    bool restartNetwork = true,
  }) =>
      _runSettingsOp(() => _updateSettingsUnlocked(updated, restartNetwork));

  /// Atomically computes and saves a delta against the latest committed
  /// [settings] inside the serialized settings queue, preventing lost updates
  /// when multiple UI preference toggles are flipped in rapid succession.
  Future<void> patchSettings(
    AppSettings Function(AppSettings current) updater, {
    bool restartNetwork = true,
  }) =>
      _runSettingsOp(() async {
        final updated = updater(_settings);
        await _updateSettingsUnlocked(updated, restartNetwork);
      });

  Future<void> _updateSettingsUnlocked(
    AppSettings updated,
    bool restartNetwork,
  ) async {
    if (_storageError != null) {
      throw _storageError!;
    }
    await _settingsStore.save(updated);

    final prev = _settings;
    final pairingChanged = prev.roomId != updated.roomId ||
        prev.pairKey != updated.pairKey ||
        prev.routePreference != updated.routePreference;
    final peersChanged = !_sameTrustedPeers(prev.trustedPeers, updated.trustedPeers);
    final networkConfigChanged = pairingChanged ||
        prev.deviceName != updated.deviceName ||
        prev.relayUrl != updated.relayUrl ||
        prev.discoveryPort != updated.discoveryPort ||
        prev.httpPort != updated.httpPort ||
        peersChanged;
    final desktopConfigChanged = prev.minimizeToTray != updated.minimizeToTray ||
        prev.enableGlobalHotkey != updated.enableGlobalHotkey;

    _settings = updated;
    if (pairingChanged) {
      _pairingGeneration++;
      _cancelPendingTargetSelectionsOnPairingChange();
      _peers.clear();
      _lanTransfer.abortActiveOutboundTransfers();
      _cloudRelay.abortActiveOutboundTransfers();
      await _inboundFileCoordinator.abortAllSessions();
    } else if (peersChanged) {
      if (updated.trustedPeers.isEmpty) {
        _cancelPendingTargetSelectionsOnPairingChange();
      }
      _lanTransfer.abortActiveOutboundTransfers();
      _cloudRelay.abortActiveOutboundTransfers();
    }
    if (desktopConfigChanged) {
      await _platformBridge.configureDesktopIntegration(
        minimizeToTray: updated.minimizeToTray,
        enableGlobalHotkey: updated.enableGlobalHotkey,
      );
    }
    if (restartNetwork && networkConfigChanged) {
      notifyListeners();
      await startServices();
    } else {
      _lanTransfer.syncSettingsSnapshot(
        updated,
        expectedGeneration: _pairingGeneration,
      );
      _cloudRelay.syncSettingsSnapshot(
        updated,
        expectedGeneration: _pairingGeneration,
      );
      notifyListeners();
    }
  }

  bool _sameTrustedPeers(
    Map<String, TrustedPeer> a,
    Map<String, TrustedPeer> b,
  ) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      final other = b[entry.key];
      if (other == null ||
          other.publicKey != entry.value.publicKey ||
          other.displayName != entry.value.displayName ||
          other.platform != entry.value.platform) {
        return false;
      }
    }
    return true;
  }

  /// Ensures this device has a valid 8-digit pairing code ready for incoming connections.
  Future<ActivePairingCode> ensurePairingCode() async {
    if (_storageError != null) {
      throw _storageError!;
    }
    final code = await _quickPairing.ensureActiveCode();
    if (_networkEnabled &&
        (!_lanTransfer.isRunning || !_lanDiscovery.isRunning)) {
      await startServices();
    }
    return code;
  }

  /// Generates a brand-new 8-digit pairing code and invalidates any previous code.
  Future<ActivePairingCode> refreshPairingCode() async {
    if (_storageError != null) {
      throw _storageError!;
    }
    final code = await _quickPairing.refreshCode();
    if (_networkEnabled &&
        (!_lanTransfer.isRunning || !_lanDiscovery.isRunning)) {
      await startServices();
    }
    return code;
  }

  /// Connects to a peer displaying [rawCode] (8 digits) and completes mutual
  /// bidirectional SPAKE2 + Ed25519 pairing in a single step.
  Future<TrustedPeer> pairWithCode(
    String rawCode, {
    Iterable<int>? extraDiscoveryPorts,
  }) async {
    if (_storageError != null) {
      throw _storageError!;
    }
    final normalized = QuickPairingService.normalizeCode(rawCode);
    if (normalized == null) {
      throw const FormatException('请输入完整的 8 位数字配对码');
    }

    final candidates = await _lanDiscovery.seekPairingHosts(
      extraPorts: extraDiscoveryPorts,
      timeout: pairingSeekTimeout,
    );
    if (candidates.isEmpty && normalized == _quickPairing.activeSession?.code) {
      throw const FormatException('这是本机的配对码，请输入另一台设备上的 8 位数字');
    }

    final outcome = await _quickPairing.executeJoinerHandshake(
      normalizedCode: normalized,
      candidates: candidates,
      joinerSettings: _settings,
      joinerBoundHttpPort: _lanTransfer.boundPort,
    );

    return _runSettingsOp(() async {
      if (_storageError != null) {
        throw _storageError!;
      }
      // Enroll ONLY the mutually authenticated host peer on the fresh 256-bit pairKey:
      final updatedPeers = <String, TrustedPeer>{
        outcome.hostPeer.deviceId: outcome.hostPeer,
      };
      final updated = _settings.copyWith(
        roomId: outcome.roomId,
        pairKey: outcome.pairKey,
        relayUrl: outcome.relayUrl.isNotEmpty
            ? outcome.relayUrl
            : _settings.relayUrl,
        routePreference: TransferRoutePreference.auto,
        trustedPeers: Map.unmodifiable(updatedPeers),
      );

      _lanDiscovery.clearAddressHints();
      _lanDiscovery.registerPeerAddressHint(outcome.hostAddress);
      _quickPairing.clearSession();
      await _updateSettingsUnlocked(updated, true);

      final now = DateTime.now();
      _lastKnownLan
        ..clear()
        ..[outcome.hostPeer.deviceId] =
            (outcome.hostAddress, outcome.hostHttpPort);
      _peers[outcome.hostPeer.deviceId] = PeerDevice(
        deviceId: outcome.hostPeer.deviceId,
        deviceName: outcome.hostPeer.displayName,
        platform: outcome.hostPeer.platform,
        lanAddress: outcome.hostAddress,
        lanPort: outcome.hostHttpPort,
        lanLastSeen: now,
      );
      notifyListeners();
      unawaited(_lanDiscovery.triggerImmediateAnnounce());
      return outcome.hostPeer;
    });
  }

  Future<void> _handleHostPairingCommit(HostPairingCommit commit) {
    return _runSettingsOp(() async {
      if (_disposed) {
        throw StateError('Router disposed');
      }
      if (_storageError != null) {
        throw _storageError!;
      }
      final currentSession = _quickPairing.activeSession;
      if (currentSession == null ||
          currentSession.sessionId != commit.sessionId ||
          !currentSession.isValidAt(DateTime.now())) {
        throw StateError('Active pairing session was refreshed or expired');
      }

      final prev = _settings;
      final updatedPeers = <String, TrustedPeer>{
        commit.joinerPeer.deviceId: commit.joinerPeer,
      };
      final updated = prev.copyWith(
        roomId: commit.roomId,
        pairKey: commit.pairKey,
        routePreference: TransferRoutePreference.auto,
        trustedPeers: Map.unmodifiable(updatedPeers),
      );

      await _settingsStore.save(updated);

      _settings = updated;
      _pairingGeneration++;
      _cancelPendingTargetSelectionsOnPairingChange();
      _peers.clear();
      _lastKnownLan.clear();
      _lanDiscovery.clearAddressHints();
      _lanTransfer.abortActiveOutboundTransfers();
      _cloudRelay.abortActiveOutboundTransfers();
      await _inboundFileCoordinator.abortAllSessions();

      // Update HTTP server settings in place so the open `/api/v1/pair/finish`
      // response flushes cleanly without closing the listening socket.
      _lanTransfer.updateActiveGenerationAndSettings(
        updated,
        settingsGeneration: _pairingGeneration,
      );

      if (commit.remoteAddress != null) {
        _lanDiscovery.registerPeerAddressHint(commit.remoteAddress);
        if (commit.remoteHttpPort != null && commit.remoteHttpPort! > 0) {
          _lastKnownLan[commit.joinerPeer.deviceId] =
              (commit.remoteAddress!, commit.remoteHttpPort!);
          _peers[commit.joinerPeer.deviceId] = PeerDevice(
            deviceId: commit.joinerPeer.deviceId,
            deviceName: commit.joinerPeer.displayName,
            platform: commit.joinerPeer.platform,
            lanAddress: commit.remoteAddress,
            lanPort: commit.remoteHttpPort,
            lanLastSeen: DateTime.now(),
          );
        }
      }

      notifyListeners();
      unawaited(startServices());
    });
  }

  /// Revokes pairing and unconditionally rotates the shared `(roomId, pairKey)`
  /// encryption credentials so any removed peer cannot decrypt future transfers.
  Future<void> unpairPeer(String deviceId) => _runSettingsOp(() async {
        if (_storageError != null) {
          throw _storageError!;
        }
        if (!_settings.trustedPeers.containsKey(deviceId) &&
            _settings.trustedPeers.isEmpty) {
          return;
        }
        _peers.clear();
        _lastKnownLan.clear();
        _lanDiscovery.clearAddressHints();
        final updated = _settings.copyWith(
          roomId: AppSettings.generateRoomId(),
          pairKey: AppSettings.generatePairKey(),
          trustedPeers: const <String, TrustedPeer>{},
        );
        await _updateSettingsUnlocked(updated, true);
      });

  Future<String> exportPairingInvite() async {
    if (_storageError != null) {
      throw _storageError!;
    }
    final s = _settings;
    final pubKey = await _cipher.derivePublicKey(s.deviceSigningSeed);
    return PairingInvite(
      roomId: s.roomId,
      pairKey: s.pairKey,
      deviceId: s.deviceId,
      publicKey: pubKey,
      displayName: s.deviceName,
      relayUrl: s.relayUrl,
    ).encode();
  }

  Future<TrustedPeer> importPairingInvite(
    String rawInvite, {
    bool restartNetwork = true,
  }) =>
      _runSettingsOp(() async {
        if (_storageError != null) {
          throw _storageError!;
        }
        final invite = PairingInvite.decode(rawInvite);
        if (invite.deviceId == _settings.deviceId) {
          throw const FormatException('不能导入本机自己的配对邀请码');
        }

        final peer = TrustedPeer(
          deviceId: invite.deviceId,
          publicKey: invite.publicKey,
          displayName: invite.displayName,
        );

        final sameGroup = invite.roomId == _settings.roomId &&
            invite.pairKey == _settings.pairKey;
        final updatedPeers = <String, TrustedPeer>{
          if (sameGroup) ..._settings.trustedPeers,
          peer.deviceId: peer,
        };

        final updated = _settings.copyWith(
          roomId: invite.roomId,
          pairKey: invite.pairKey,
          relayUrl:
              invite.relayUrl.isNotEmpty ? invite.relayUrl : _settings.relayUrl,
          trustedPeers: Map.unmodifiable(updatedPeers),
        );

        await _updateSettingsUnlocked(updated, restartNetwork);
        return peer;
      });

  void clearHistory() {
    _history.clear();
    notifyListeners();
  }

  void _handleLanPeerDiscovered(PeerDevice lanPeer) {
    final trusted = _settings.trustedPeers[lanPeer.deviceId];
    final resolvedName = trusted?.displayName ?? lanPeer.deviceName;
    if (trusted != null &&
        lanPeer.lanAddress != null &&
        lanPeer.lanPort != null) {
      _lastKnownLan[lanPeer.deviceId] = (lanPeer.lanAddress!, lanPeer.lanPort!);
    }
    final existing = _peers[lanPeer.deviceId];
    if (existing == null) {
      _peers[lanPeer.deviceId] = lanPeer.copyWith(deviceName: resolvedName);
    } else {
      _peers[lanPeer.deviceId] = existing.copyWith(
        deviceName: resolvedName,
        platform: lanPeer.platform,
        lanAddress: lanPeer.lanAddress,
        lanPort: lanPeer.lanPort,
        lanLastSeen: lanPeer.lanLastSeen,
      );
    }
    notifyListeners();
    _maybeRetryPendingClipboardSync();
  }

  void _handleLanPeerExpired(String deviceId) {
    final existing = _peers[deviceId];
    if (existing == null) return;
    final known = _lastKnownLan[deviceId];
    if (known != null &&
        _settings.trustedPeers.containsKey(deviceId) &&
        _lanTransfer.isRunning &&
        _probingPeers.add(deviceId)) {
      // UDP announcements are often dropped by phone Wi-Fi power saving;
      // confirm with a direct HTTP probe before declaring a paired device gone.
      unawaited(_confirmExpiryViaProbe(deviceId, known, _pairingGeneration));
      return;
    }
    _dropLanPresence(deviceId);
  }

  Future<void> _confirmExpiryViaProbe(
    String deviceId,
    (String, int) known,
    int gen,
  ) async {
    try {
      final ok = await _lanTransfer.probePeer(
        address: known.$1,
        port: known.$2,
        expectedDeviceId: deviceId,
      );
      if (_disposed || gen != _pairingGeneration) return;
      final existing = _peers[deviceId];
      if (existing == null) return;
      if (ok) {
        _peers[deviceId] = existing.copyWith(
          lanAddress: known.$1,
          lanPort: known.$2,
          lanLastSeen: DateTime.now(),
        );
        _lanDiscovery.registerPeerAddressHint(known.$1);
        _lanDiscovery.markPeerSeen(deviceId);
        notifyListeners();
      } else {
        _dropLanPresence(deviceId);
      }
    } finally {
      _probingPeers.remove(deviceId);
    }
  }

  /// Test hook: forgets a peer's LAN presence and last-known address, as if
  /// its announcements had been lost and it had expired.
  @visibleForTesting
  void debugForgetLanPeer(String deviceId, {bool keepLastKnown = false}) {
    if (!keepLastKnown) {
      _lastKnownLan.remove(deviceId);
    }
    _dropLanPresence(deviceId);
  }

  /// Test hook: feeds a LAN discovery result as if an announcement arrived.
  @visibleForTesting
  void debugInjectLanPeer(PeerDevice peer) => _handleLanPeerDiscovered(peer);

  void _dropLanPresence(String deviceId) {
    final existing = _peers[deviceId];
    if (existing == null) return;
    if (existing.cloudOnline) {
      _peers[deviceId] = existing.copyWith(clearLan: true);
    } else {
      _peers.remove(deviceId);
    }
    notifyListeners();
  }

  void _handleCloudPeersUpdated(List<PeerDevice> cloudPeers) {
    final onlineIds = <String>{};
    for (final peer in cloudPeers) {
      onlineIds.add(peer.deviceId);
      final trusted = _settings.trustedPeers[peer.deviceId];
      final resolvedName = trusted?.displayName ?? peer.deviceName;
      final existing = _peers[peer.deviceId];
      if (existing == null) {
        _peers[peer.deviceId] = peer.copyWith(deviceName: resolvedName);
      } else {
        _peers[peer.deviceId] = existing.copyWith(
          deviceName: resolvedName,
          platform: peer.platform,
          cloudOnline: true,
        );
      }
    }

    final toRemove = <String>[];
    _peers.forEach((id, peer) {
      if (!onlineIds.contains(id)) {
        if (peer.isLanReachable) {
          _peers[id] = peer.copyWith(cloudOnline: false);
        } else {
          toRemove.add(id);
        }
      }
    });
    for (final id in toRemove) {
      _peers.remove(id);
    }
    notifyListeners();
    _maybeRetryPendingClipboardSync();
  }

  void _handleCloudStatusChanged(bool connected, String? error) {
    _cloudConnected = connected;
    _statusMessage = error;
    notifyListeners();
  }

  Future<void> _handleIncomingTransfer(
    TransferRecord record,
    int expectedGen,
  ) async {
    if (_disposed || expectedGen != _pairingGeneration) return;
    _appendHistory(record);
    if (record.direction == TransferDirection.received &&
        record.kind == TransferKind.file) {
      final files = await _platformBridge.listReceivedFiles();
      if (!_disposed) {
        _receivedFiles = files;
      }
    }
    // `clipboardSync` replaces the legacy autoCopyIncomingText switch and is
    // authoritative, so turning it off always stops clipboard overwrites.
    if (_settings.clipboardSync &&
        record.kind == TransferKind.text &&
        record.direction == TransferDirection.received) {
      try {
        // Remember the digest first so the resulting local clipboard change is
        // never echoed back to the sender.
        await _rememberClipboardDigest(record.content);
        await _clipboardWriter(record.content);
      } catch (_) {
        // Ignore clipboard errors in headless/test environments.
      }
    }
    if (!_disposed) {
      notifyListeners();
    }
  }

  void _appendHistory(TransferRecord record) {
    _history.insert(0, record);
    if (_history.length > ProtocolConstants.maxHistoryItems) {
      _history.removeRange(
        ProtocolConstants.maxHistoryItems,
        _history.length,
      );
    }
  }

  void _updateRecordStatus(
    String recordId, {
    TransportChannel? channel,
    DeliveryStatus? status,
    int? completedChunks,
    int? totalChunks,
  }) {
    if (_disposed) return;
    final idx = _history.indexWhere((r) => r.id == recordId);
    if (idx < 0) return;
    _history[idx] = _history[idx].copyWith(
      channel: channel,
      deliveryStatus: status,
      completedChunks: completedChunks,
      totalChunks: totalChunks,
    );
    notifyListeners();
  }

  SendResult _summarizeOutcomes(
    List<(DeliveryStatus, TransportChannel)> outcomes,
  ) {
    var lanDelivered = 0;
    var cloudDelivered = 0;
    var failed = 0;
    for (final (status, ch) in outcomes) {
      if (status == DeliveryStatus.delivered) {
        if (ch == TransportChannel.lan) {
          lanDelivered++;
        } else {
          cloudDelivered++;
        }
      } else {
        failed++;
      }
    }

    final totalDelivered = lanDelivered + cloudDelivered;
    if (totalDelivered > 0 && failed == 0) {
      if (lanDelivered > 0 && cloudDelivered > 0) {
        return SendResult(
          message: '对端已接收：局域网直连 $lanDelivered 台 + 云端中转 $cloudDelivered 台',
          deliveredCount: totalDelivered,
        );
      }
      if (lanDelivered > 0) {
        return SendResult(
          message: '已通过局域网直连送达 $lanDelivered 台设备',
          deliveredCount: lanDelivered,
        );
      }
      return SendResult(
        message: '已通过云端加密中转送达 $cloudDelivered 台设备',
        deliveredCount: cloudDelivered,
      );
    }

    if (totalDelivered > 0 && failed > 0) {
      return SendResult(
        message: '部分送达：成功 $totalDelivered 台，失败 $failed 台',
        deliveredCount: totalDelivered,
        failedCount: failed,
      );
    }

    final reason = _lastSendFailureReason;
    if (reason != null) {
      return SendResult(
        message: '发送失败：${_friendlyFailureReason(reason)}（$reason）',
        failedCount: failed,
      );
    }
    return SendResult(
      message: '发送失败（$failed 台设备均未确认接收），请检查网络状态',
      failedCount: failed,
    );
  }

  /// Sends [text] to a specific [target] or all online trusted peers, tracking
  /// per-device state (`pending -> submitted -> delivered / failed`) with
  /// idempotent LAN-to-Cloud fallback using a shared per-peer `transferId`.
  Future<SendResult> sendText(String text, {PeerDevice? target}) async {
    if (_storageError != null) {
      return SendResult(message: '存储异常：${_storageError!.message}');
    }
    if (text.trim().isEmpty) {
      return const SendResult(message: '发送内容不能为空');
    }

    final snapshotSettings = _settings;
    final sendGen = _pairingGeneration;
    final pref = snapshotSettings.routePreference;

    if (target != null) {
      final trusted = snapshotSettings.trustedPeers[target.deviceId];
      if (trusted == null) {
        return SendResult(
          message: '设备「${target.deviceName}」尚未配对，请先输入 8 位配对码连接',
        );
      }
      _lastSendFailureReason = null;
      final outcome = await _deliverToSinglePeer(
        snapshotSettings: snapshotSettings,
        sendGen: sendGen,
        text: text,
        peer: target,
        peerDisplayName: trusted.displayName,
        pref: pref,
      );
      if (outcome.$1 == DeliveryStatus.delivered) {
        return SendResult(
          message: '已通过${outcome.$2.label}送达 ${trusted.displayName}',
          deliveredCount: 1,
        );
      }
      final reason = _lastSendFailureReason;
      return SendResult(
        message: reason != null
            ? '发送给 ${trusted.displayName} 失败：${_friendlyFailureReason(reason)}（$reason）'
            : '发送给 ${trusted.displayName} 失败（未收到对端确认），请检查网络连接',
        failedCount: 1,
      );
    }

    _lastSendFailureReason = null;
    if (!_hasReachableTrustedPeer && snapshotSettings.trustedPeers.isNotEmpty) {
      await _reviveTrustedPeersViaProbe();
      if (_pairingGeneration != sendGen) {
        return const SendResult(message: '发送已取消（配对组已变更）');
      }
    }
    final peerSnapshot = _peers.values
        .where((p) => snapshotSettings.trustedPeers.containsKey(p.deviceId))
        .toList(growable: false);
    if (peerSnapshot.isEmpty) {
      return SendResult(
        message: snapshotSettings.trustedPeers.isEmpty
            ? '尚未配对设备，请先输入 8 位数字配对码连接'
            : '已配对设备暂不在线，请确认两台设备已打开 FOTA',
      );
    }

    final outcomes = await Future.wait(
      peerSnapshot.map((peer) {
        final trusted = snapshotSettings.trustedPeers[peer.deviceId]!;
        return _deliverToSinglePeer(
          snapshotSettings: snapshotSettings,
          sendGen: sendGen,
          text: text,
          peer: peer,
          peerDisplayName: trusted.displayName,
          pref: pref,
        );
      }),
    );

    return _summarizeOutcomes(outcomes);
  }

  /// Streams [file] in 256 KiB E2EE chunks to [target] or all online trusted peers,
  /// verifying per-chunk Ed25519 ACKs and whole-file SHA-256 integrity, with
  /// idempotent LAN-to-Cloud fallback resuming from already-received chunks.
  Future<SendResult> sendFile(
    File file, {
    String? preferredFileName,
    String? mimeHint,
    PeerDevice? target,
  }) async {
    if (_storageError != null) {
      return SendResult(message: '存储异常：${_storageError!.message}');
    }

    // Capture pairing generation, settings, and target peers BEFORE reading/hashing
    // the file so changing groups during preparation never redirects the file to a new group!
    final snapshotSettings = _settings;
    final sendGen = _pairingGeneration;
    final pref = snapshotSettings.routePreference;

    TrustedPeer? singleTrustedTarget;
    List<PeerDevice> broadcastPeerSnapshot = const <PeerDevice>[];
    if (target != null) {
      singleTrustedTarget = snapshotSettings.trustedPeers[target.deviceId];
      if (singleTrustedTarget == null) {
        return SendResult(
          message: '设备「${target.deviceName}」尚未配对，请先输入 8 位配对码连接',
        );
      }
    } else {
      _lastSendFailureReason = null;
      if (!_hasReachableTrustedPeer &&
          snapshotSettings.trustedPeers.isNotEmpty) {
        await _reviveTrustedPeersViaProbe();
        if (_pairingGeneration != sendGen) {
          return const SendResult(message: '发送已取消（配对组已变更）');
        }
      }
      broadcastPeerSnapshot = _peers.values
          .where((p) => snapshotSettings.trustedPeers.containsKey(p.deviceId))
          .toList(growable: false);
      if (broadcastPeerSnapshot.isEmpty) {
        return SendResult(
          message: snapshotSettings.trustedPeers.isEmpty
              ? '尚未配对设备，请先输入 8 位数字配对码连接'
              : '已配对设备暂不在线，请确认两台设备已打开 FOTA',
        );
      }
    }

    final PreparedOutboundFile prepared;
    try {
      prepared = await PreparedOutboundFile.prepare(
        file: file,
        cipher: _cipher,
        preferredFileName: preferredFileName,
        mimeHint: mimeHint,
      );
    } on FileSystemException catch (e) {
      return SendResult(message: e.message);
    } catch (e) {
      return SendResult(message: '准备文件失败：$e');
    }

    if (_disposed || _storageError != null || _pairingGeneration != sendGen) {
      return SendResult(
        message: '发送已取消（配对组或通道配置已变更）',
        failedCount: target != null ? 1 : broadcastPeerSnapshot.length,
      );
    }

    if (target != null) {
      final trusted = singleTrustedTarget!;
      _lastSendFailureReason = null;
      if (!_settings.trustedPeers.containsKey(target.deviceId)) {
        return const SendResult(
          message: '发送已取消（目标设备信任状态已变更）',
          failedCount: 1,
        );
      }
      final outcome = await _deliverFileToSinglePeer(
        snapshotSettings: snapshotSettings,
        sendGen: sendGen,
        preparedFile: prepared,
        peer: target,
        peerDisplayName: trusted.displayName,
        pref: pref,
      );
      if (outcome.$1 == DeliveryStatus.delivered) {
        return SendResult(
          message:
              '文件「${prepared.sanitizedFileName}」已通过${outcome.$2.label}送达 ${trusted.displayName}',
          deliveredCount: 1,
        );
      }
      final reason = _lastSendFailureReason;
      return SendResult(
        message: reason != null
            ? '发送文件给 ${trusted.displayName} 失败：${_friendlyFailureReason(reason)}（$reason）'
            : '发送文件给 ${trusted.displayName} 失败，请检查网络连接',
        failedCount: 1,
      );
    }

    final outcomes = await Future.wait(
      broadcastPeerSnapshot.map((peer) {
        final trusted = snapshotSettings.trustedPeers[peer.deviceId]!;
        return _deliverFileToSinglePeer(
          snapshotSettings: snapshotSettings,
          sendGen: sendGen,
          preparedFile: prepared,
          peer: peer,
          peerDisplayName: trusted.displayName,
          pref: pref,
        );
      }),
    );

    return _summarizeOutcomes(outcomes);
  }

  bool _canContinueLanSend(int sendGen, String peerDeviceId) {
    return !_disposed &&
        _storageError == null &&
        _pairingGeneration == sendGen &&
        _settings.routePreference != TransferRoutePreference.cloudOnly &&
        _settings.trustedPeers.containsKey(peerDeviceId);
  }

  Future<(DeliveryStatus, TransportChannel)> _deliverToSinglePeer({
    required AppSettings snapshotSettings,
    required int sendGen,
    required String text,
    required PeerDevice peer,
    required String peerDisplayName,
    required TransferRoutePreference pref,
  }) async {
    final transferId = AppSettings.generateTransferId();
    final initialChannel =
        (pref != TransferRoutePreference.cloudOnly && peer.isLanReachable)
            ? TransportChannel.lan
            : TransportChannel.cloud;

    _appendHistory(
      TransferRecord(
        id: transferId,
        direction: TransferDirection.sent,
        kind: TransferKind.text,
        channel: initialChannel,
        peerName: peerDisplayName,
        content: text,
        createdAt: DateTime.now(),
        deliveryStatus: DeliveryStatus.pending,
      ),
    );
    notifyListeners();

    if (pref != TransferRoutePreference.cloudOnly && peer.isLanReachable) {
      final lanOk = await _lanTransfer.sendTextDirect(
        settings: snapshotSettings,
        peer: peer,
        transferId: transferId,
        text: text,
        expectedGeneration: sendGen,
        shouldContinue: () => _canContinueLanSend(sendGen, peer.deviceId),
      );
      if (lanOk) {
        _lanTransfer.takeFailureReason(transferId);
        _updateRecordStatus(
          transferId,
          channel: TransportChannel.lan,
          status: DeliveryStatus.delivered,
        );
        return (DeliveryStatus.delivered, TransportChannel.lan);
      }
      _lastSendFailureReason =
          _lanTransfer.takeFailureReason(transferId) ?? _lastSendFailureReason;
    }

    if (!_disposed &&
        _pairingGeneration == sendGen &&
        pref != TransferRoutePreference.lanOnly &&
        _cloudConnected) {
      final cloudOutcome = await _cloudRelay.sendTextRelayWithAck(
        settings: snapshotSettings,
        expectedGeneration: sendGen,
        transferId: transferId,
        text: text,
        targetDeviceId: peer.deviceId,
        onSubmitted: () {
          _updateRecordStatus(
            transferId,
            channel: TransportChannel.cloud,
            status: DeliveryStatus.submitted,
          );
        },
      );

      if (cloudOutcome == CloudSendOutcome.delivered) {
        _updateRecordStatus(
          transferId,
          channel: TransportChannel.cloud,
          status: DeliveryStatus.delivered,
        );
        return (DeliveryStatus.delivered, TransportChannel.cloud);
      }

      _updateRecordStatus(
        transferId,
        channel: TransportChannel.cloud,
        status: DeliveryStatus.failed,
      );
      return (DeliveryStatus.failed, TransportChannel.cloud);
    }

    _updateRecordStatus(transferId, status: DeliveryStatus.failed);
    return (DeliveryStatus.failed, initialChannel);
  }

  Future<(DeliveryStatus, TransportChannel)> _deliverFileToSinglePeer({
    required AppSettings snapshotSettings,
    required int sendGen,
    required PreparedOutboundFile preparedFile,
    required PeerDevice peer,
    required String peerDisplayName,
    required TransferRoutePreference pref,
  }) async {
    final transferId = AppSettings.generateTransferId();
    final initialChannel =
        (pref != TransferRoutePreference.cloudOnly && peer.isLanReachable)
            ? TransportChannel.lan
            : TransportChannel.cloud;

    _appendHistory(
      TransferRecord(
        id: transferId,
        direction: TransferDirection.sent,
        kind: TransferKind.file,
        channel: initialChannel,
        peerName: peerDisplayName,
        content:
            '${preparedFile.sanitizedFileName} (${SharedFileAttachment.formatBytes(preparedFile.totalBytes)})',
        createdAt: DateTime.now(),
        deliveryStatus: DeliveryStatus.pending,
        fileName: preparedFile.sanitizedFileName,
        fileSize: preparedFile.totalBytes,
        mimeType: preparedFile.mimeType,
        completedChunks: 0,
        totalChunks: preparedFile.totalChunks,
      ),
    );
    notifyListeners();

    if (pref != TransferRoutePreference.cloudOnly && peer.isLanReachable) {
      final lanOk = await _lanTransfer.sendFileDirect(
        settings: snapshotSettings,
        peer: peer,
        transferId: transferId,
        preparedFile: preparedFile,
        expectedGeneration: sendGen,
        shouldContinue: () => _canContinueLanSend(sendGen, peer.deviceId),
        onProgress: (done, total) {
          _updateRecordStatus(
            transferId,
            channel: TransportChannel.lan,
            completedChunks: done,
            totalChunks: total,
          );
        },
      );
      if (lanOk) {
        _lanTransfer.takeFailureReason(transferId);
        _updateRecordStatus(
          transferId,
          channel: TransportChannel.lan,
          status: DeliveryStatus.delivered,
          completedChunks: preparedFile.totalChunks,
          totalChunks: preparedFile.totalChunks,
        );
        return (DeliveryStatus.delivered, TransportChannel.lan);
      }
      _lastSendFailureReason =
          _lanTransfer.takeFailureReason(transferId) ?? _lastSendFailureReason;
    }

    if (!_disposed &&
        _pairingGeneration == sendGen &&
        pref != TransferRoutePreference.lanOnly &&
        _cloudConnected) {
      final cloudOutcome = await _cloudRelay.sendFileRelayWithAck(
        settings: snapshotSettings,
        expectedGeneration: sendGen,
        transferId: transferId,
        preparedFile: preparedFile,
        targetDeviceId: peer.deviceId,
        onSubmitted: () {
          _updateRecordStatus(
            transferId,
            channel: TransportChannel.cloud,
            status: DeliveryStatus.submitted,
          );
        },
        onProgress: (done, total) {
          _updateRecordStatus(
            transferId,
            channel: TransportChannel.cloud,
            status: DeliveryStatus.submitted,
            completedChunks: done,
            totalChunks: total,
          );
        },
      );

      if (cloudOutcome == CloudSendOutcome.delivered) {
        _updateRecordStatus(
          transferId,
          channel: TransportChannel.cloud,
          status: DeliveryStatus.delivered,
          completedChunks: preparedFile.totalChunks,
          totalChunks: preparedFile.totalChunks,
        );
        return (DeliveryStatus.delivered, TransportChannel.cloud);
      }

      _updateRecordStatus(
        transferId,
        channel: TransportChannel.cloud,
        status: DeliveryStatus.failed,
      );
      return (DeliveryStatus.failed, TransportChannel.cloud);
    }

    _updateRecordStatus(transferId, status: DeliveryStatus.failed);
    return (DeliveryStatus.failed, initialChannel);
  }

  Future<SendResult> sendClipboard({PeerDevice? target}) async {
    final gen = _pairingGeneration;
    final digestEpoch = _clipboardDigestEpoch;
    final text = await _readClipboardSafely() ?? '';
    if (text.trim().isEmpty) {
      return const SendResult(message: '当前剪贴板为空');
    }
    if (_disposed || gen != _pairingGeneration) {
      return const SendResult(message: '发送已取消（配对组已变更）');
    }
    final result = await sendText(text, target: target);
    if (result.deliveredCount > 0 && _clipboardDigestEpoch == digestEpoch) {
      await _rememberClipboardDigest(text);
    }
    return result;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _pairingGeneration++;
    _quickPairing.dispose();
    _pendingTargetSelections.clear();
    unawaited(_sharedTextSub?.cancel());
    unawaited(_sharedFileBatchSub?.cancel());
    unawaited(_shareRejectionSub?.cancel());
    unawaited(_quickSendHotkeySub?.cancel());
    unawaited(_trayQuickSendSub?.cancel());
    unawaited(_clipboardCheckSub?.cancel());
    unawaited(_noticeController.close());
    if (!_settingsReady.isCompleted) _settingsReady.complete();
    if (_ownsPlatformBridge) {
      _platformBridge.dispose();
    }
    _lanTransfer.abortActiveOutboundTransfers();
    unawaited(_inboundFileCoordinator.abortAllSessions());
    unawaited(_lanDiscovery.stop());
    unawaited(_lanTransfer.stop());
    unawaited(_cloudRelay.stop());
    super.dispose();
  }
}
