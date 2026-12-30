import 'dart:async';
import 'dart:collection';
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
import '../account/account_service.dart';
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
        fromClipboard = false,
        digestEpoch = null;

  const PendingTargetSelection.text({
    required this.id,
    required String this.text,
    required this.generation,
    this.fromClipboard = false,
    this.digestEpoch,
  }) : files = const <SharedFileAttachment>[];

  final int id;
  final List<SharedFileAttachment> files;
  final String? text;
  final int generation;
  final bool fromClipboard;
  final int? digestEpoch;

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

class _PeerSpeedTracker {
  _PeerSpeedTracker(this.lastAt, this.lastBytes);

  DateTime lastAt;
  int lastBytes;
}

class _PendingAccountInviteEntry {
  const _PendingAccountInviteEntry({
    required this.fromDeviceId,
    required this.fromDeviceName,
    required this.platform,
    required this.publicKey,
    required this.safetyCode,
    required this.inviteToken,
    required this.roomId,
    required this.pairKey,
    required this.createdAtMs,
  });

  final String fromDeviceId;
  final String fromDeviceName;
  final DevicePlatform platform;
  final String publicKey;
  final String safetyCode;
  final String inviteToken;
  final String roomId;
  final String pairKey;
  final int createdAtMs;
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
    AccountService? accountService,
    DateTime Function()? clock,
    bool? suspendCloudInBackground,
    Duration cloudAckTimeout = ProtocolConstants.cloudAckTimeout,
    Duration cloudFileChunkAckTimeout =
        ProtocolConstants.cloudFileChunkAckTimeout,
    int cloudMaxSendAttempts = ProtocolConstants.cloudMaxSendAttempts,
    Duration lanRequestTimeout = ProtocolConstants.lanRequestTimeout,
    Duration lanFileChunkTimeout = ProtocolConstants.lanFileChunkTimeout,
    Duration inboundFileSessionTtl = ProtocolConstants.inboundFileSessionTtl,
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
        _accountService = accountService ?? AccountService(),
        _clock = clock ?? DateTime.now,
        _suspendCloudInBackground = suspendCloudInBackground ??
            (PlatformAdapter.currentPlatform == DevicePlatform.android),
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
      final lockedId = _activeLockedPeerId;
      if (lockedId != null && _settings.trustedPeers.containsKey(lockedId)) {
        unawaited(sendFilesToPeer(lockedId, sharedFiles));
        return;
      }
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
    _quickTileClipboardSub =
        _platformBridge.quickTileClipboardStream.listen((_) {
      unawaited(_handleQuickTileClipboard());
    });
    _notificationTapSub = _platformBridge.notificationTapStream.listen((id) {
      if (_disposed || _notificationTapController.isClosed) return;
      final trimmed = id.trim();
      if (trimmed.isEmpty) return;
      final now = _clock();
      if (_lastNotificationTapId == trimmed &&
          _lastNotificationTapAt != null &&
          now.difference(_lastNotificationTapAt!) < const Duration(seconds: 2)) {
        return;
      }
      _lastNotificationTapId = trimmed;
      _lastNotificationTapAt = now;
      _notificationTapController.add(trimmed);
    });

    _inboundGuard = InboundTransferGuard(
      cipher: _cipher,
      replayStore: _replayStore,
      clock: _clock,
    );
    _inboundFileCoordinator = InboundFileCoordinator(
      cipher: _cipher,
      replayStore: _replayStore,
      clock: _clock,
      sessionTtl: inboundFileSessionTtl,
      receiveDirectoryProvider: () => _platformBridge.getEffectiveReceiveDirectory(
        custom: _settings.customReceiveDirectory,
      ),
      onActiveSessionsChanged: _handleInboundSessionCountChanged,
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
      onInboundActivityStart: beginInboundActivity,
      onInboundActivityEnd: endInboundActivity,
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
      onInboundActivityStart: beginInboundActivity,
      onInboundActivityEnd: endInboundActivity,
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
  final AccountService _accountService;
  final bool _suspendCloudInBackground;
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
  StreamSubscription<void>? _quickTileClipboardSub;
  StreamSubscription<void>? _clipboardCheckSub;
  final Completer<void> _settingsReady = Completer<void>();
  final StreamController<String> _noticeController =
      StreamController<String>.broadcast();
  final StreamController<TransferNotificationEvent>
      _transferNotificationController =
      StreamController<TransferNotificationEvent>.broadcast();
  final LinkedHashSet<String> _emittedNotificationKeys =
      LinkedHashSet<String>();
  final Map<String, PeerLinkState> _peerLinkStates = {};
  final Map<String, Timer> _peerLinkResetTimers = {};
  final Map<String, _PeerSpeedTracker> _peerSpeedTrackers = {};
  final Map<String, (String, int)> _lastKnownLan = {};
  final Set<String> _probingPeers = <String>{};
  String? _lastClipboardDigest;
  String? _partialClipboardDigest;
  int? _partialClipboardGen;
  final Set<String> _partialClipboardDeliveredPeers = <String>{};
  int _clipboardDigestEpoch = 0;
  int? _clipboardRetryGen;
  DateTime? _clipboardRetryNotBefore;
  bool _clipboardDigestLoaded = false;
  Future<void> _clipboardOp = Future<void>.value();
  Future<void> _incomingClipboardOp = Future<void>.value();
  Future<void> _clipboardDigestWriteOp = Future<void>.value();
  int _autoSendInFlight = 0;
  String? _lastSendFailureReason;

  // v0.4 power management & account state
  final DateTime Function() _clock;
  bool _appInBackground = false;
  bool _inLowPower = false;
  int _inFlightTransfers = 0;
  int _powerTransitionGen = 0;
  Timer? _pausedSessionEvictTimer;
  String _cachedLocalPublicKey = '';
  String _cachedLocalAgreementKey = '';
  Set<String> _draftProtectedFilePaths = const <String>{};
  final Map<int, List<String>> _activeOutboundBatchPaths = <int, List<String>>{};
  int _nextOutboundBatchId = 0;
  final Map<String, _PendingAccountInviteEntry> _pendingAccountInvites =
      <String, _PendingAccountInviteEntry>{};
  StreamSubscription<String>? _notificationTapSub;
  final StreamController<String> _notificationTapController =
      StreamController<String>.broadcast();
  String? _lastNotificationTapId;
  DateTime? _lastNotificationTapAt;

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
  int get pairingGeneration => _pairingGeneration;
  String get customReceiveDirectory => _settings.customReceiveDirectory;
  bool get isAccountLoggedIn =>
      _settings.accountToken.isNotEmpty && _settings.accountEmail.isNotEmpty;
  String get accountEmail => _settings.accountEmail;

  List<PendingAccountInvite> get pendingAccountInvites =>
      List<PendingAccountInvite>.unmodifiable(
        _pendingAccountInvites.values.map((entry) {
          final sameGroup = entry.roomId == _settings.roomId &&
              entry.pairKey == _settings.pairKey;
          return PendingAccountInvite(
            fromDeviceId: entry.fromDeviceId,
            fromDeviceName: entry.fromDeviceName,
            platform: entry.platform,
            publicKey: entry.publicKey,
            safetyCode: entry.safetyCode,
            inviteToken: entry.inviteToken,
            createdAtMs: entry.createdAtMs,
            willReplaceCurrentGroup: !sameGroup && _settings.trustedPeers.isNotEmpty,
          );
        }),
      );

  @visibleForTesting
  InboundFileCoordinator get debugInboundFileCoordinator =>
      _inboundFileCoordinator;

  @visibleForTesting
  bool get isLowPowerIdle =>
      !_lanDiscovery.hasActiveTimers &&
      !_quickPairing.hasExpiryTimer &&
      !_cloudRelay.hasReconnectTimer &&
      _pausedSessionEvictTimer == null;

  /// Short user-facing notices (send results, clipboard sync, receive
  /// errors) that the UI surfaces as snackbars.
  Stream<String> get notices => _noticeController.stream;

  /// Broadcast stream of smart transfer banner / OS notification events.
  Stream<TransferNotificationEvent> get transferNotifications =>
      _transferNotificationController.stream;

  /// Stream of notification IDs tapped by the user from OS notifications.
  Stream<String> get notificationTaps => _notificationTapController.stream;

  /// Queries the platform bridge whether the user's screen is currently idle.
  Future<bool> isUserScreenIdle() => _platformBridge.isUserScreenIdle();

  /// True while a picker-confirmed transfer batch is being transmitted.
  bool get isAutoSending => _autoSendInFlight > 0;

  void _emitNotice(String message) {
    if (_disposed || _noticeController.isClosed) return;
    _noticeController.add(message);
  }

  bool get _hasReachableTrustedPeer => onlineTrustedPeers.isNotEmpty;

  bool get _hasReachableUnsyncedClipboardPeer {
    if (_partialClipboardDigest == null ||
        _partialClipboardGen != _pairingGeneration ||
        _partialClipboardDeliveredPeers.isEmpty) {
      return _hasReachableTrustedPeer;
    }
    return onlineTrustedPeers.any(
      (p) => !_partialClipboardDeliveredPeers.contains(p.deviceId),
    );
  }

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

  void _cancelPendingTargetSelectionsToDraft() {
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
      _emitNotice('本机凭据已重置，待发内容已保留在待发区');
    } else {
      _emitNotice('本机凭据已重置，剪贴板发送已取消');
    }
  }

  /// Unified target-picker dispatch for any text (OS Share Sheet, composer
  /// `发送文字`, `一键发送剪贴板`, or Windows hotkey/tray quick-send).
  ///
  /// Always opens `TargetDevicePickerSheet` showing all paired devices
  /// (online + offline) and an inline 8-digit pairing box when none are online
  /// so the user explicitly sees and chooses which receiver gets the payload.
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
    if (_storageError != null) {
      if (!fromClipboard) {
        _retainTextDraft(sharedText);
      }
      _emitNotice('存储异常：${_storageError!.message}');
      notifyListeners();
      return;
    }

    unawaited(_platformBridge.showMainWindow());
    _pendingTargetSelections.add(
      PendingTargetSelection.text(
        id: ++_nextTargetSelectionId,
        text: sharedText,
        generation: _pairingGeneration,
        fromClipboard: fromClipboard,
        digestEpoch: initialDigestEpoch ?? _clipboardDigestEpoch,
      ),
    );
    notifyListeners();

    if (_settings.trustedPeers.isNotEmpty &&
        onlineTrustedPeers.length < _settings.trustedPeers.length) {
      unawaited(probeTrustedPeers());
    }
  }

  /// Unified target-picker dispatch for 1+ files/photos/documents from
  /// Android Share Sheet (`ACTION_SEND` / `ACTION_SEND_MULTIPLE`), Windows
  /// Explorer `Send to -> FOTA`, Windows drag-and-drop (`WM_DROPFILES`), CLI
  /// arguments, or the in-app `选择文件` / `发送文件` buttons.
  ///
  /// Always opens `TargetDevicePickerSheet` showing all paired devices
  /// (online + offline) and an inline 8-digit pairing box when none are online.
  Future<void> quickDispatchFiles(
    List<SharedFileAttachment> sharedFiles, {
    bool waitForPeer = false,
  }) async {
    if (sharedFiles.isEmpty) return;
    await _settingsReady.future;
    if (_disposed) return;
    if (_storageError != null) {
      _storeFileDrafts(sharedFiles);
      _emitNotice('存储异常：${_storageError!.message}');
      notifyListeners();
      return;
    }

    unawaited(_platformBridge.showMainWindow());
    _pendingTargetSelections.add(
      PendingTargetSelection.files(
        id: ++_nextTargetSelectionId,
        files: List<SharedFileAttachment>.unmodifiable(sharedFiles),
        generation: _pairingGeneration,
      ),
    );
    notifyListeners();

    if (_settings.trustedPeers.isNotEmpty &&
        onlineTrustedPeers.length < _settings.trustedPeers.length) {
      unawaited(probeTrustedPeers());
    }
  }

  /// Resolves the active target-device picker prompt.
  ///
  /// When [confirmedGeneration] is supplied by the UI, verifies that no
  /// concurrent pairing change occurred between rendering the tapped target row
  /// and executing the send; if pairing changed in that race window, keeps the
  /// selection queued so the user can confirm against the updated device list.
  Future<SendResult?> resolveTargetSelection(
    int selectionId, {
    PeerDevice? target,
    bool broadcastAll = false,
    bool cancelToDraft = false,
    int? confirmedGeneration,
  }) async {
    final idx =
        _pendingTargetSelections.indexWhere((s) => s.id == selectionId);
    if (idx < 0) return null;

    if (!cancelToDraft &&
        (broadcastAll || target != null) &&
        confirmedGeneration != null &&
        confirmedGeneration != _pairingGeneration) {
      _emitNotice('设备配对状态已更新，请重新选择接收设备');
      if (!_disposed) notifyListeners();
      return null;
    }

    final selection = _pendingTargetSelections.removeAt(idx);
    notifyListeners();

    if (cancelToDraft || (!broadcastAll && target == null)) {
      if (selection.isFiles) {
        _storeFileDrafts(selection.files);
      } else if (!selection.fromClipboard && selection.text != null) {
        _retainTextDraft(selection.text!);
      }
      if (!selection.fromClipboard) {
        _emitNotice('已取消发送，内容已保留在待发区');
      }
      if (!_disposed) notifyListeners();
      return null;
    }

    final sendGen = confirmedGeneration ?? _pairingGeneration;
    _autoSendInFlight++;
    notifyListeners();
    try {
      if (selection.isFiles) {
        return await _sendFilesBatchToTarget(
          selection.files,
          target: broadcastAll ? null : target,
          expectedGen: sendGen,
        );
      }
      return await _sendQuickTextToTarget(
        selection.text ?? '',
        target: broadcastAll ? null : target,
        fromClipboard: selection.fromClipboard,
        expectedGen: sendGen,
        initialDigestEpoch: selection.digestEpoch,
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
          await _readClipboardSafely() == text &&
          _clipboardDigestEpoch == digestEpoch) {
        final coveredIds = <String>{
          ...result.deliveredPeerIds,
          if (!hasFailedRecipients && target != null) target.deviceId,
        };
        if (!hasFailedRecipients &&
            target == null &&
            result.deliveredCount >= _settings.trustedPeers.length) {
          await _rememberClipboardDigest(text);
        } else if (coveredIds.isNotEmpty) {
          await _recordClipboardDelivered(
            text,
            digestEpoch: digestEpoch,
            expectedGen: expectedGen,
            deliveredPeerIds: coveredIds,
          );
        }
      }
      if (_disposed) return result;
      if (!fromClipboard && hasFailedRecipients) {
        _emitNotice('${result.message}（文字已保留，可稍后对未送达设备重试）');
      } else {
        _emitNotice('已发送：${result.message}');
      }
    } else if (result.submittedCount > 0 && result.failedCount == 0) {
      _emitNotice(result.message);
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
    final batchId = _registerOutboundProtectedPaths(files.map((f) => f.path));
    try {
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
          _emitNotice('已发送：${lastResult.message}');
        } else {
          _emitNotice('已发送全部 ${files.length} 个文件（${lastResult.message}）');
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
    } finally {
      _unregisterOutboundProtectedPaths(batchId);
    }
  }

  /// Triggers an immediate LAN announcement and probes last-known LAN endpoints
  /// for any paired devices not currently marked reachable.
  Future<void> probeTrustedPeers() async {
    if (_disposed) return;
    unawaited(_lanDiscovery.triggerImmediateAnnounce());
    await _reviveTrustedPeersViaProbe();
  }

  String? _activeLockedPeerId;
  Timer? _desktopPeerProbeTimer;
  bool _desktopProbeInFlight = false;

  /// Tracks the currently open [PeerTransferPage] target so desktop drag-and-drop
  /// dispatches files straight to that peer without popping the target picker.
  void setActivePeerTransferPage(String? peerDeviceId) {
    _activeLockedPeerId = peerDeviceId;
  }

  /// Clears [_activeLockedPeerId] only if it still matches [peerDeviceId],
  /// preventing a disposing route from clobbering a newly opened peer page.
  void clearActivePeerTransferPage(String peerDeviceId) {
    if (_activeLockedPeerId == peerDeviceId) {
      _activeLockedPeerId = null;
    }
  }

  /// Reads the native clipboard payload (files / screenshot / text) for desktop
  /// Ctrl+V paste-to-send shortcuts.
  Future<ClipboardPayload?> readClipboardPayload({
    bool materializeFile = true,
  }) =>
      _platformBridge.readClipboardPayload(materializeFile: materializeFile);

  void _ensureDesktopKeepaliveProbeTimer() {
    final isDesktop =
        PlatformAdapter.currentPlatform == DevicePlatform.windows ||
            PlatformAdapter.currentPlatform == DevicePlatform.macos;
    if (!isDesktop || _disposed || _settings.trustedPeers.isEmpty) {
      _desktopPeerProbeTimer?.cancel();
      _desktopPeerProbeTimer = null;
      return;
    }
    _desktopPeerProbeTimer ??= Timer.periodic(
      const Duration(seconds: 15),
      (_) => unawaited(_probeIdleKnownLanPeers()),
    );
  }

  /// Test hook for deterministically running a desktop LAN keepalive probe.
  Future<void> probeIdleKnownLanPeersForTest() => _probeIdleKnownLanPeers();

  /// Lightweight desktop-side unicast HTTP `/ping` probe against cached LAN
  /// addresses so Android phones in zero-timer background mode stay online on
  /// PC without draining phone battery.
  Future<void> _probeIdleKnownLanPeers() async {
    if (_disposed || _desktopProbeInFlight || !_lanTransfer.isRunning) return;
    _desktopProbeInFlight = true;
    try {
      final gen = _pairingGeneration;
      final now = DateTime.now();
      final candidates = <String, (String, int)>{};
      for (final id in _settings.trustedPeers.keys) {
        final known = _lastKnownLan[id];
        if (known == null) continue;
        final live = _peers[id];
        final stale = live == null ||
            !live.isLanReachable ||
            live.lanLastSeen == null ||
            now.difference(live.lanLastSeen!) > const Duration(seconds: 12);
        if (stale) {
          candidates[id] = known;
        }
      }
      if (candidates.isEmpty) return;
      var updatedAny = false;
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
        final seenNow = DateTime.now();
        _peers[entry.key] = existing != null
            ? existing.copyWith(
                lanAddress: entry.value.$1,
                lanPort: entry.value.$2,
                lanLastSeen: seenNow,
              )
            : PeerDevice(
                deviceId: entry.key,
                deviceName: trusted.displayName,
                platform: trusted.platform,
                lanAddress: entry.value.$1,
                lanPort: entry.value.$2,
                lanLastSeen: seenNow,
              );
        updatedAny = true;
      }));
      if (updatedAny && !_disposed) {
        notifyListeners();
      }
    } finally {
      _desktopProbeInFlight = false;
    }
  }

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

  Future<bool> _rememberClipboardDigest(
    String text, {
    int? assignedEpoch,
  }) async {
    final epoch = assignedEpoch ?? ++_clipboardDigestEpoch;
    if (epoch != _clipboardDigestEpoch) return false;
    final digest = await _clipboardDigestOf(text);
    if (epoch != _clipboardDigestEpoch) return false;
    _lastClipboardDigest = digest;
    _partialClipboardDigest = null;
    _partialClipboardGen = null;
    _partialClipboardDeliveredPeers.clear();
    _clipboardDigestLoaded = true;
    _clipboardDigestWriteOp = _clipboardDigestWriteOp.then((_) async {
      if (epoch == _clipboardDigestEpoch) {
        await _clipboardSyncStore.writeDigest(digest);
      }
    });
    await _clipboardDigestWriteOp;
    return epoch == _clipboardDigestEpoch;
  }

  Future<void> _recordClipboardDelivered(
    String text, {
    required int digestEpoch,
    required int expectedGen,
    required Iterable<String> deliveredPeerIds,
  }) async {
    if (_disposed ||
        expectedGen != _pairingGeneration ||
        _clipboardDigestEpoch != digestEpoch) {
      return;
    }
    final digest = await _clipboardDigestOf(text);
    if (_disposed ||
        expectedGen != _pairingGeneration ||
        _clipboardDigestEpoch != digestEpoch) {
      return;
    }
    if (_partialClipboardGen != expectedGen ||
        _partialClipboardDigest != digest) {
      _partialClipboardGen = expectedGen;
      _partialClipboardDigest = digest;
      _partialClipboardDeliveredPeers.clear();
    }
    _partialClipboardDeliveredPeers.addAll(deliveredPeerIds);
    final allTrustedCovered = _settings.trustedPeers.isNotEmpty &&
        _settings.trustedPeers.keys
            .every(_partialClipboardDeliveredPeers.contains);
    if (allTrustedCovered && _clipboardDigestEpoch == digestEpoch) {
      await _rememberClipboardDigest(text);
    }
  }

  Future<String?> _readClipboardSafely() async {
    try {
      return await _clipboardReader();
    } catch (_) {
      return null;
    }
  }

  /// Retries briefly if another desktop application (browser/WeChat/Office)
  /// still holds the OS clipboard lock right as WM_CLIPBOARDUPDATE fires.
  Future<String?> _readClipboardWithRetry(
    bool Function() canContinue,
  ) async {
    const retryDelays = [
      Duration(milliseconds: 80),
      Duration(milliseconds: 200),
    ];
    var text = await _readClipboardSafely();
    if (text != null && text.trim().isNotEmpty) {
      return text;
    }
    for (final delay in retryDelays) {
      if (!canContinue()) return null;
      await Future<void>.delayed(delay);
      if (!canContinue()) return null;
      text = await _readClipboardSafely();
      if (text != null && text.trim().isNotEmpty) {
        return text;
      }
    }
    return text;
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
    // Drain any in-flight incoming clipboard digest + OS clipboard write first
    // so a transient WM_CLIPBOARDUPDATE never observes stale clipboard text
    // against a newer remembered digest.
    Future<void> pendingIncoming;
    do {
      pendingIncoming = _incomingClipboardOp;
      await pendingIncoming;
    } while (!identical(pendingIncoming, _incomingClipboardOp) && !_disposed);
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
    final nativePayload = await _platformBridge.readClipboardPayload(
      materializeFile: false,
    );
    if (nativePayload != null && nativePayload.isSelf) {
      return;
    }
    if (nativePayload != null && nativePayload.hasImageProbe) {
      final materialized = await _platformBridge.readClipboardPayload(
        materializeFile: true,
      );
      final imgAtt = materialized?.file;
      if (materialized != null &&
          !materialized.isSelf &&
          imgAtt != null &&
          isEligible() &&
          gen == _pairingGeneration &&
          _clipboardDigestEpoch == digestEpoch) {
        final imgFile = File(imgAtt.path);
        if (await imgFile.exists()) {
          await _ensureClipboardDigestLoaded();
          final fileHash = await _cipher.computeStreamSha256(imgFile.openRead());
          final imgDigest = 'img:$fileHash';
          if (imgDigest == _lastClipboardDigest) {
            return;
          }
          if (!isEligible() ||
              gen != _pairingGeneration ||
              _clipboardDigestEpoch != digestEpoch) {
            return;
          }
          if (onlineTrustedPeers.isEmpty) {
            await _reviveTrustedPeersViaProbe();
          }
          if (!isEligible() ||
              gen != _pairingGeneration ||
              _clipboardDigestEpoch != digestEpoch ||
              onlineTrustedPeers.isEmpty) {
            return;
          }
          final result = await sendFile(imgFile);
          if (!_disposed &&
              result.deliveredCount > 0 &&
              result.failedCount == 0 &&
              _clipboardDigestEpoch == digestEpoch) {
            _lastClipboardDigest = imgDigest;
            await _clipboardSyncStore.writeDigest(imgDigest);
          }
        }
      }
      return;
    }
    final text = await _readClipboardWithRetry(
      () =>
          isEligible() &&
          gen == _pairingGeneration &&
          _clipboardDigestEpoch == digestEpoch,
    );
    if (!isEligible() ||
        gen != _pairingGeneration ||
        text == null ||
        text.trim().isEmpty) {
      return;
    }
    if (text.length > ProtocolConstants.maxSharedTextChars) return;
    await _ensureClipboardDigestLoaded();
    final digest = await _clipboardDigestOf(text);
    if (!isEligible() ||
        gen != _pairingGeneration ||
        _clipboardDigestEpoch != digestEpoch) {
      return;
    }
    if (digest == _lastClipboardDigest) {
      _clipboardRetryGen = null;
      return;
    }
    if (_partialClipboardGen != gen || _partialClipboardDigest != digest) {
      _partialClipboardGen = gen;
      _partialClipboardDigest = digest;
      _partialClipboardDeliveredPeers.clear();
    }

    Set<String> unsyncedTrustedIds() => _settings.trustedPeers.keys
        .where((id) => !_partialClipboardDeliveredPeers.contains(id))
        .toSet();

    List<PeerDevice> unsyncedOnlinePeers() {
      final need = unsyncedTrustedIds();
      return onlineTrustedPeers
          .where((p) => need.contains(p.deviceId))
          .toList(growable: false);
    }

    if (unsyncedTrustedIds().isEmpty) {
      _clipboardRetryGen = null;
      if (_clipboardDigestEpoch == digestEpoch) {
        await _rememberClipboardDigest(text);
      }
      return;
    }

    if (unsyncedOnlinePeers().isEmpty) {
      _clipboardRetryGen = null;
      await _reviveTrustedPeersViaProbe();
      if (!isEligible() ||
          gen != _pairingGeneration ||
          _clipboardDigestEpoch != digestEpoch) {
        return;
      }
      // Leave the global digest untouched and retry once an unsynced peer appears.
      if (unsyncedOnlinePeers().isEmpty) {
        _markClipboardRetryPending(gen, backoff: Duration.zero);
        return;
      }
    }
    if (!isEligible() ||
        gen != _pairingGeneration ||
        _clipboardDigestEpoch != digestEpoch) {
      return;
    }

    if (_settings.trustedPeers.length <= 1) {
      final result = await sendText(text);
      if (_disposed) return;
      if (result.deliveredCount > 0 && result.failedCount == 0) {
        _clipboardRetryGen = null;
        if (_clipboardDigestEpoch == digestEpoch) {
          await _rememberClipboardDigest(text);
        }
      } else if (isEligible() &&
          gen == _pairingGeneration &&
          _clipboardDigestEpoch == digestEpoch) {
        _markClipboardRetryPending(gen, backoff: const Duration(seconds: 5));
        _emitNotice('剪贴板同步失败：${result.message}');
      }
      return;
    }

    // Multi-peer per-recipient synchronization: deliver only to trusted peers
    // that have not yet received this clipboard digest, and keep retry
    // eligibility open until every trusted peer has acknowledged it.
    final newlyDelivered = <String>[];
    var failedNow = 0;
    SendResult lastResult = const SendResult(message: '');

    Future<void> deliverToTargets(List<PeerDevice> targets) async {
      for (final peer in targets) {
        if (!isEligible() ||
            gen != _pairingGeneration ||
            _clipboardDigestEpoch != digestEpoch) {
          return;
        }
        final r = await sendText(text, target: peer);
        if (_disposed) return;
        lastResult = r;
        if (r.deliveredCount > 0 && r.failedCount == 0) {
          newlyDelivered.add(peer.deviceId);
          _partialClipboardDeliveredPeers.add(peer.deviceId);
        } else {
          failedNow++;
        }
      }
    }

    final attemptedIds = <String>{};
    final initialTargets = unsyncedOnlinePeers();
    attemptedIds.addAll(initialTargets.map((p) => p.deviceId));
    await deliverToTargets(initialTargets);
    if (_disposed) return;

    // If any trusted peer was not online initially (e.g. Wi-Fi power saving
    // dropped its UDP heartbeats), probe offline trusted peers now and deliver
    // to any newly revived unsynced peers in the same pass.
    if (isEligible() &&
        gen == _pairingGeneration &&
        _clipboardDigestEpoch == digestEpoch &&
        unsyncedTrustedIds().any((id) => !attemptedIds.contains(id))) {
      _clipboardRetryGen = null;
      await _reviveTrustedPeersViaProbe();
      if (isEligible() &&
          gen == _pairingGeneration &&
          _clipboardDigestEpoch == digestEpoch) {
        final revivedTargets = unsyncedOnlinePeers()
            .where((p) => !attemptedIds.contains(p.deviceId))
            .toList(growable: false);
        if (revivedTargets.isNotEmpty) {
          await deliverToTargets(revivedTargets);
        }
      }
    }
    if (_disposed) return;

    if (newlyDelivered.isNotEmpty) {
      await _recordClipboardDelivered(
        text,
        digestEpoch: digestEpoch,
        expectedGen: gen,
        deliveredPeerIds: newlyDelivered,
      );
    }
    if (_disposed || _clipboardDigestEpoch != digestEpoch && _lastClipboardDigest != digest) {
      return;
    }

    final hasRemainingUnsynced = isEligible() &&
        gen == _pairingGeneration &&
        _lastClipboardDigest != digest &&
        unsyncedTrustedIds().isNotEmpty;
    if (!hasRemainingUnsynced) {
      _clipboardRetryGen = null;
    } else if (isEligible() && gen == _pairingGeneration) {
      _markClipboardRetryPending(
        gen,
        backoff: failedNow > 0 ? const Duration(seconds: 5) : Duration.zero,
      );
      if (newlyDelivered.isNotEmpty && failedNow > 0) {
        _emitNotice(
          '剪贴板部分同步：已送达 ${newlyDelivered.length} 台，失败 $failedNow 台稍后自动重试',
        );
      } else if (newlyDelivered.isEmpty) {
        _emitNotice('剪贴板同步失败：${lastResult.message}');
      }
    }
  }

  void _markClipboardRetryPending(int gen, {required Duration backoff}) {
    _clipboardRetryGen = gen;
    _clipboardRetryNotBefore = DateTime.now().add(backoff);
  }

  /// Re-runs a clipboard check that was deferred because an unsynced paired
  /// device was not reachable (or delivery failed), once presence improves.
  void _maybeRetryPendingClipboardSync() {
    final pendingGen = _clipboardRetryGen;
    if (pendingGen == null || _disposed) return;
    if (pendingGen != _pairingGeneration || !_settings.clipboardSync) {
      _clipboardRetryGen = null;
      return;
    }
    if (!_hasReachableUnsyncedClipboardPeer) return;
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

  /// Reads the current clipboard (file URI on Android or text on all platforms)
  /// and dispatches it via [quickDispatchFiles] or [quickDispatchText].
  /// Captures `_pairingGeneration` BEFORE reading the clipboard so a pairing
  /// rotation during clipboard reads never transmits to a replacement pairing.
  Future<void> quickDispatchClipboard() async {
    await _settingsReady.future;
    if (_disposed) return;
    final gen = _pairingGeneration;
    final digestEpoch = _clipboardDigestEpoch;
    final payload = await _platformBridge.readClipboardPayload();
    if (_disposed) return;
    if (gen != _pairingGeneration) {
      _emitNotice('发送已取消（配对组已变更）');
      return;
    }
    if (payload != null && payload.isSelf) {
      return;
    }
    if (payload != null && payload.hasFile) {
      await quickDispatchFiles(
        payload.allFiles,
        waitForPeer: false,
      );
      return;
    }
    final text = (payload != null && payload.hasText)
        ? payload.text!
        : (await _readClipboardSafely() ?? '');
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

  /// Opens the native OS file picker (Android `ACTION_OPEN_DOCUMENT` /
  /// `ACTION_PICK_IMAGES`, Windows `GetOpenFileNameW`).
  Future<SharedFileAttachment?> pickFile({
    PickFileKind kind = PickFileKind.any,
  }) =>
      _platformBridge.pickFile(kind: kind);

  /// Prompts the user to pick a custom receive directory (Windows folder dialog
  /// or Android SAF `ACTION_OPEN_DOCUMENT_TREE`).
  Future<String?> pickReceiveDirectory() =>
      _platformBridge.pickReceiveDirectory();

  /// Returns a human-readable description of the active receive directory.
  Future<String> describeReceiveDirectory() =>
      _platformBridge.describeReceiveDirectory(
        custom: _settings.customReceiveDirectory,
      );

  /// Persists a custom receive directory path or Android SAF tree URI (pass
  /// `''` to restore the default receive directory).
  Future<void> setCustomReceiveDirectory(String pathOrUri) =>
      _runSettingsOp(() async {
        if (_disposed || _storageError != null) return;
        final trimmed = pathOrUri.trim();
        await _updateSettingsUnlocked(
          _settings.copyWith(customReceiveDirectory: trimmed),
          false,
        );
        await refreshReceivedFiles();
      });

  /// Returns total temporary cache bytes across native intake/share caches and
  /// idle `.staging/` artifacts (never includes formal received files).
  Future<int> getTempCacheBytes() async {
    final nativeBytes = await _platformBridge.getNativeTempCacheBytes();
    final stagingBytes = await _inboundFileCoordinator.stagingBytes();
    return nativeBytes + stagingBytes;
  }

  /// Tracks UI-held draft attachment file paths (e.g. HomePage `_attachedFiles`)
  /// so [clearTempCache] never deletes files currently attached by the user.
  void setDraftProtectedFilePaths(Iterable<String> paths) {
    _draftProtectedFilePaths = paths
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toSet();
  }

  int _registerOutboundProtectedPaths(Iterable<String> paths) {
    final cleaned = paths
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList(growable: false);
    final id = ++_nextOutboundBatchId;
    if (cleaned.isNotEmpty) {
      _activeOutboundBatchPaths[id] = cleaned;
    }
    return id;
  }

  void _unregisterOutboundProtectedPaths(int batchId) {
    _activeOutboundBatchPaths.remove(batchId);
  }

  /// Clears FOTA-owned temporary caches and idle `.staging/` artifacts,
  /// returning total bytes freed while protecting any referenced draft,
  /// pending-selection, or in-flight outbound batch source files.
  Future<int> clearTempCache({
    Iterable<String> protectedPaths = const <String>[],
  }) async {
    final merged = <String>{
      for (final p in protectedPaths)
        if (p.trim().isNotEmpty) p.trim(),
      ..._draftProtectedFilePaths,
      for (final batch in _activeOutboundBatchPaths.values)
        for (final p in batch)
          if (p.trim().isNotEmpty) p.trim(),
      for (final f in _pendingSharedFileDrafts)
        if (f.path.trim().isNotEmpty) f.path.trim(),
      for (final sel in _pendingTargetSelections)
        for (final f in sel.files)
          if (f.path.trim().isNotEmpty) f.path.trim(),
    };
    final nativeFreed = await _platformBridge.clearNativeTempCache(
      protectedPaths: merged.toList(growable: false),
    );
    final stagingFreed = await _inboundFileCoordinator.purgeIdleStaging();
    return nativeFreed + stagingFreed;
  }

  /// Returns transfer history records belonging to [deviceId], newest first.
  List<TransferRecord> historyForPeer(String deviceId) {
    return List<TransferRecord>.unmodifiable(
      _history.where((r) => r.peerDeviceId == deviceId),
    );
  }

  /// Returns the live [PeerDevice] for [deviceId], or an offline placeholder
  /// when [deviceId] is an enrolled trusted peer that is currently unreachable.
  PeerDevice? peerById(String deviceId) {
    final live = _peers[deviceId];
    if (live != null) return live;
    final trusted = _settings.trustedPeers[deviceId];
    if (trusted != null) {
      return PeerDevice(
        deviceId: trusted.deviceId,
        deviceName: trusted.displayName,
        platform: trusted.platform,
        cloudOnline: false,
      );
    }
    return null;
  }

  /// Returns the current transfer link state for [deviceId] (idle, transferring,
  /// completed, failed, or offline) for `PeerTransferPage` & `GlassLinkBar`.
  PeerLinkState linkStateFor(String deviceId) {
    final active = _peerLinkStates[deviceId];
    if (active != null) return active;
    final peer = peerById(deviceId);
    if (peer != null && (peer.isLanReachable || peer.cloudOnline)) {
      return PeerLinkState.idle;
    }
    return PeerLinkState.offline;
  }

  void _setPeerLinkState(String deviceId, PeerLinkState state) {
    if (_disposed) return;
    _peerLinkResetTimers.remove(deviceId)?.cancel();
    _peerLinkStates[deviceId] = state;
    if (state.phase == PeerLinkPhase.completed ||
        state.phase == PeerLinkPhase.failed) {
      _peerSpeedTrackers.remove(deviceId);
      _peerLinkResetTimers[deviceId] = Timer(
        const Duration(milliseconds: 1500),
        () {
          _peerLinkResetTimers.remove(deviceId);
          if (_disposed) return;
          if (_peerLinkStates[deviceId] == state) {
            _peerLinkStates.remove(deviceId);
            notifyListeners();
          }
        },
      );
    }
    notifyListeners();
  }

  void _updatePeerTransferProgress({
    required String deviceId,
    required int completedChunks,
    required int totalChunks,
    required int totalBytes,
    required String? fileName,
    required TransportChannel channel,
  }) {
    if (_disposed) return;
    final now = DateTime.now();
    final transferredBytes = totalChunks <= 0
        ? totalBytes
        : (completedChunks >= totalChunks
            ? totalBytes
            : completedChunks * ProtocolConstants.fileChunkSizeBytes);
    var bps = 0;
    final tracker = _peerSpeedTrackers[deviceId];
    if (tracker == null) {
      _peerSpeedTrackers[deviceId] = _PeerSpeedTracker(now, transferredBytes);
    } else {
      final elapsedMs = now.difference(tracker.lastAt).inMilliseconds;
      final deltaBytes = transferredBytes - tracker.lastBytes;
      if (elapsedMs > 0 && deltaBytes > 0) {
        bps = ((deltaBytes * 1000) / elapsedMs).round();
        tracker.lastAt = now;
        tracker.lastBytes = transferredBytes;
      } else {
        bps = _peerLinkStates[deviceId]?.bytesPerSecond ?? 0;
      }
    }
    final progress =
        totalChunks > 0 ? (completedChunks / totalChunks).clamp(0.0, 1.0) : 0.0;
    _setPeerLinkState(
      deviceId,
      PeerLinkState(
        phase: PeerLinkPhase.transferring,
        progress: progress,
        bytesPerSecond: bps,
        activeFileName: fileName,
        channel: channel,
      ),
    );
  }

  /// Sends [text] directly to [deviceId] without opening `TargetDevicePickerSheet`
  /// or mutating [activeTargetSelection].
  Future<SendResult> sendTextToPeer(String deviceId, String text) async {
    final peer = peerById(deviceId);
    if (peer == null) {
      return const SendResult(message: '目标设备尚未配对', failedCount: 1);
    }
    return sendText(text, target: peer);
  }

  /// Sends [files] directly to [deviceId] without opening `TargetDevicePickerSheet`
  /// or mutating [activeTargetSelection].
  Future<SendResult> sendFilesToPeer(
    String deviceId,
    List<SharedFileAttachment> files,
  ) async {
    if (files.isEmpty) {
      return const SendResult(message: '未选择文件');
    }
    final peer = peerById(deviceId);
    if (peer == null) {
      return const SendResult(message: '目标设备尚未配对', failedCount: 1);
    }
    final batchId = _registerOutboundProtectedPaths(files.map((f) => f.path));
    try {
      var delivered = 0;
      var failed = 0;
      SendResult lastResult = const SendResult(message: '');
      for (final file in files) {
        if (_disposed) break;
        lastResult = await sendFile(
          File(file.path),
          preferredFileName: file.fileName,
          mimeHint: file.mimeType,
          target: peer,
        );
        if (lastResult.deliveredCount > 0 && lastResult.failedCount == 0) {
          delivered++;
        } else {
          failed++;
        }
      }
      if (files.length == 1) return lastResult;
      if (failed == 0) {
        return SendResult(
          message: '已发送全部 $delivered 个文件给 ${peer.deviceName}',
          deliveredCount: delivered,
          deliveredPeerIds: <String>[deviceId],
        );
      }
      return SendResult(
        message: '已发送 $delivered/${files.length} 个文件，失败 $failed 个',
        deliveredCount: delivered,
        failedCount: failed,
        deliveredPeerIds: delivered > 0 ? <String>[deviceId] : const <String>[],
      );
    } finally {
      _unregisterOutboundProtectedPaths(batchId);
    }
  }

  // --- v0.4 Email Account & Cross-Device Pairing ---

  Future<void> _refreshCachedLocalPublicKey() async {
    try {
      _cachedLocalPublicKey =
          await _cipher.derivePublicKey(_settings.deviceSigningSeed);
    } catch (_) {}
    try {
      if (AppSettings.isValidSecret256(_settings.accountAgreementSeed)) {
        _cachedLocalAgreementKey = await _accountService
            .deriveAgreementPublicKey(_settings.accountAgreementSeed);
      } else {
        _cachedLocalAgreementKey = '';
      }
    } catch (_) {}
  }

  Future<void> requestAccountCode(String email) {
    return _accountService.requestCode(
      relayUrl: _settings.relayUrl,
      email: email,
    );
  }

  Future<void> verifyAccountCode(String email, String code) async {
    await _settingsReady.future;
    if (_disposed || _storageError != null) {
      throw StateError('Router unavailable');
    }
    var agreementSeed = _settings.accountAgreementSeed;
    if (!AppSettings.isValidSecret256(agreementSeed)) {
      agreementSeed = AppSettings.generateAgreementSeed();
    }
    final pubKey = await _cipher.derivePublicKey(_settings.deviceSigningSeed);
    _cachedLocalPublicKey = pubKey;
    final agreementKey =
        await _accountService.deriveAgreementPublicKey(agreementSeed);
    _cachedLocalAgreementKey = agreementKey;

    final result = await _accountService.verify(
      relayUrl: _settings.relayUrl,
      email: email,
      code: code,
      deviceId: _settings.deviceId,
      deviceName: _settings.deviceName,
      platform: PlatformAdapter.currentPlatform,
      publicKey: pubKey,
      agreementKey: agreementKey,
    );

    await _runSettingsOp(() async {
      if (_disposed || _storageError != null) return;
      await _updateSettingsUnlocked(
        _settings.copyWith(
          accountEmail: email.trim().toLowerCase(),
          accountToken: result.token,
          accountAgreementSeed: agreementSeed,
        ),
        false,
      );
    });
    unawaited(syncAccountInvites());
  }

  Future<List<AccountDevice>> listAccountDevices() async {
    if (!isAccountLoggedIn) {
      return const <AccountDevice>[];
    }
    if (_cachedLocalPublicKey.isEmpty || _cachedLocalAgreementKey.isEmpty) {
      await _refreshCachedLocalPublicKey();
    }
    return _accountService.listDevices(
      relayUrl: _settings.relayUrl,
      token: _settings.accountToken,
    );
  }

  static const int _accountInviteFreshnessWindowMs = 35 * 60 * 1000;

  Future<TrustedPeer> pairWithAccountDevice(String deviceId) async {
    if (!isAccountLoggedIn) {
      throw const AccountServiceException('请先登录邮箱账号');
    }
    if (deviceId == _settings.deviceId) {
      throw const FormatException('不能与本机配对');
    }
    final devices = await listAccountDevices();
    AccountDevice? target;
    for (final d in devices) {
      if (d.deviceId == deviceId) {
        target = d;
        break;
      }
    }
    if (target == null) {
      throw const AccountServiceException('未在当前账号下找到目标设备');
    }

    final peer = TrustedPeer(
      deviceId: target.deviceId,
      publicKey: target.publicKey,
      displayName: target.deviceName,
      platform: target.platform,
    );

    var wasAlreadyTrusted = false;
    await _runSettingsOp(() async {
      if (_disposed || _storageError != null) return;
      wasAlreadyTrusted = _settings.trustedPeers.containsKey(peer.deviceId);
      final updatedPeers = <String, TrustedPeer>{
        ..._settings.trustedPeers,
        peer.deviceId: peer,
      };
      await _updateSettingsUnlocked(
        _settings.copyWith(trustedPeers: Map.unmodifiable(updatedPeers)),
        true,
      );
    });

    try {
      final inviteToken = await exportPairingInvite();
      final createdAtMs = _clock().toUtc().millisecondsSinceEpoch;
      final (ciphertext, nonce) = await _accountService.encryptInvite(
        agreementSeed: _settings.accountAgreementSeed,
        recipientAgreementKey: target.agreementKey,
        fromDeviceId: _settings.deviceId,
        toDeviceId: target.deviceId,
        inviteToken: inviteToken,
        createdAtMs: createdAtMs,
      );
      await _accountService.sendInvite(
        relayUrl: _settings.relayUrl,
        token: _settings.accountToken,
        toDeviceId: target.deviceId,
        ciphertext: ciphertext,
        nonce: nonce,
        createdAtMs: createdAtMs,
      );
      return peer;
    } catch (_) {
      if (!wasAlreadyTrusted) {
        await _runSettingsOp(() async {
          if (_disposed || _storageError != null) return;
          if (!_settings.trustedPeers.containsKey(peer.deviceId)) return;
          final revertedPeers = <String, TrustedPeer>{
            ..._settings.trustedPeers,
          }..remove(peer.deviceId);
          await _updateSettingsUnlocked(
            _settings.copyWith(trustedPeers: Map.unmodifiable(revertedPeers)),
            true,
          );
        });
      }
      rethrow;
    }
  }

  Future<int> syncAccountInvites() async {
    if (_disposed ||
        !isAccountLoggedIn ||
        !AppSettings.isValidSecret256(_settings.accountAgreementSeed) ||
        _settings.relayUrl.trim().isEmpty) {
      return 0;
    }
    try {
      final invites = await _accountService.pullInvites(
        relayUrl: _settings.relayUrl,
        token: _settings.accountToken,
      );
      if (invites.isEmpty || _disposed) return 0;

      if (_cachedLocalPublicKey.isEmpty || _cachedLocalAgreementKey.isEmpty) {
        await _refreshCachedLocalPublicKey();
      }
      final devices = await _accountService.listDevices(
        relayUrl: _settings.relayUrl,
        token: _settings.accountToken,
      );
      if (_disposed) return 0;
      final directory = <String, AccountDevice>{
        for (final d in devices) d.deviceId: d,
      };

      final nowMs = _clock().toUtc().millisecondsSinceEpoch;
      var queued = 0;
      for (final invite in invites) {
        if ((nowMs - invite.createdAtMs).abs() > _accountInviteFreshnessWindowMs) {
          continue;
        }
        final sender = directory[invite.fromDeviceId];
        if (sender == null || sender.deviceId == _settings.deviceId) {
          continue;
        }
        try {
          final decrypted = await _accountService.decryptInvite(
            agreementSeed: _settings.accountAgreementSeed,
            senderAgreementKey: sender.agreementKey,
            fromDeviceId: invite.fromDeviceId,
            toDeviceId: _settings.deviceId,
            ciphertext: invite.ciphertext,
            nonce: invite.nonce,
            createdAtMs: invite.createdAtMs,
          );
          final parsed = PairingInvite.decode(decrypted);
          if (parsed.deviceId != sender.deviceId ||
              parsed.publicKey != sender.publicKey) {
            continue;
          }
          _pendingAccountInvites[sender.deviceId] = _PendingAccountInviteEntry(
            fromDeviceId: sender.deviceId,
            fromDeviceName: sender.deviceName,
            platform: sender.platform,
            publicKey: sender.publicKey,
            safetyCode: accountSafetyCode(sender),
            inviteToken: decrypted,
            roomId: parsed.roomId,
            pairKey: parsed.pairKey,
            createdAtMs: invite.createdAtMs,
          );
          queued++;
        } catch (_) {
          // Ignore tampered or expired invite entries.
        }
      }
      if (queued > 0 && !_disposed) {
        notifyListeners();
      }
      return queued;
    } catch (_) {
      return 0;
    }
  }

  Future<void> _acknowledgeAccountInviteBestEffort(
    String fromDeviceId, {
    required String relayUrl,
    required String token,
  }) async {
    if (relayUrl.trim().isEmpty || token.trim().isEmpty) return;
    try {
      await _accountService.acknowledgeInvite(
        relayUrl: relayUrl,
        token: token,
        fromDeviceId: fromDeviceId,
      );
    } catch (_) {
      // Best-effort server-side cleanup; local state is authoritative.
    }
  }

  Future<TrustedPeer> acceptAccountInvite(String fromDeviceId) async {
    final entry = _pendingAccountInvites[fromDeviceId];
    if (entry == null) {
      throw const AccountServiceException('未找到待确认的配对邀请');
    }
    final relayUrl = _settings.relayUrl;
    final token = _settings.accountToken;
    final peer = await importPairingInvite(entry.inviteToken);
    _pendingAccountInvites.remove(fromDeviceId);
    unawaited(
      _acknowledgeAccountInviteBestEffort(
        fromDeviceId,
        relayUrl: relayUrl,
        token: token,
      ),
    );
    if (!_disposed) {
      notifyListeners();
    }
    return peer;
  }

  void rejectAccountInvite(String fromDeviceId) {
    final removed = _pendingAccountInvites.remove(fromDeviceId);
    if (removed != null) {
      unawaited(
        _acknowledgeAccountInviteBestEffort(
          fromDeviceId,
          relayUrl: _settings.relayUrl,
          token: _settings.accountToken,
        ),
      );
      if (!_disposed) {
        notifyListeners();
      }
    }
  }

  Future<void> logoutAccount() async {
    final relayUrl = _settings.relayUrl;
    final token = _settings.accountToken;
    final deviceId = _settings.deviceId;
    _pendingAccountInvites.clear();
    if (token.isNotEmpty && relayUrl.trim().isNotEmpty) {
      await _accountService.logout(
        relayUrl: relayUrl,
        token: token,
        deviceId: deviceId,
      );
    }
    await _runSettingsOp(() async {
      if (_disposed || _storageError != null) return;
      await _updateSettingsUnlocked(
        _settings.copyWith(accountEmail: '', accountToken: ''),
        false,
      );
    });
  }

  String accountSafetyCode(AccountDevice d) {
    if (_cachedLocalPublicKey.isEmpty ||
        _cachedLocalAgreementKey.isEmpty ||
        d.agreementKey.isEmpty) {
      return AccountService.safetyCodePlaceholder;
    }
    return AccountService.computeSafetyCode(
      deviceIdA: _settings.deviceId,
      pubKeyA: _cachedLocalPublicKey,
      agreementKeyA: _cachedLocalAgreementKey,
      deviceIdB: d.deviceId,
      pubKeyB: d.publicKey,
      agreementKeyB: d.agreementKey,
    );
  }

  /// Refreshes the directory-backed list of received files on disk so files in
  /// Android `noBackupFilesDir/received_files` or Windows receive directory
  /// remain accessible across restarts, history clears, or capacity eviction.
  Future<void> refreshReceivedFiles() async {
    if (_disposed) return;
    final files = await _platformBridge.listReceivedFiles(
      custom: _settings.customReceiveDirectory,
    );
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
    final deleted = await _platformBridge.deleteReceivedFile(
      file.filePath,
      custom: _settings.customReceiveDirectory,
    );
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

  Future<void> _handleQuickTileClipboard() async {
    if (_disposed) {
      return;
    }
    await _executeQuickSend(sourceLabel: '快捷开关发剪贴板');
  }

  /// Prompts the OS (Android 13+) to pin FOTA's Quick Settings clipboard tile.
  Future<bool> requestAddQuickSettingsTile() {
    if (_disposed) return Future<bool>.value(false);
    return _platformBridge.requestAddQuickSettingsTile();
  }

  /// Opens Android's app details screen so users can grant auto-start /
  /// background permission on OEM ROMs.
  Future<bool> openAppAutoStartSettings() {
    if (_disposed) return Future<bool>.value(false);
    return _platformBridge.openAppAutoStartSettings();
  }

  Future<void> _executeQuickSend({required String sourceLabel}) async {
    if (_disposed || _quickSendInFlight) {
      return;
    }
    _quickSendInFlight = true;
    try {
      final beforeCount = _pendingTargetSelections.length;
      await quickDispatchClipboard();
      if (!_disposed) {
        final queued = _pendingTargetSelections.length > beforeCount;
        _statusMessage =
            '$sourceLabel：${queued ? "请选择接收设备" : "当前剪贴板为空或已取消"}';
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
              patched.relayUrl.trim().isEmpty) {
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
        final autoStartOk = await _platformBridge.configureAutoStart(
          enabled: _settings.autoStartOnBoot,
          requestPermission: false,
        );
        if (_settings.autoStartOnBoot && !autoStartOk && !_disposed) {
          final synced = _settings.copyWith(autoStartOnBoot: false);
          _settings = synced;
          try {
            await _settingsStore.save(synced);
          } catch (_) {}
          notifyListeners();
        }
        await _refreshCachedLocalPublicKey();
        await _platformBridge.pollSharedText();
        await _platformBridge.pollSharedFile();
        await _platformBridge.pollQuickTileClipboard();
        await _platformBridge.pollNotificationTap();
        await refreshReceivedFiles();
        if (startNetwork) {
          await startServices();
        }
        if (isAccountLoggedIn) {
          unawaited(syncAccountInvites());
        }
      });

  /// Enables or disables boot auto-start. On Android 13+, prompts for
  /// `POST_NOTIFICATIONS` when enabling; if denied, keeps `autoStartOnBoot`
  /// disabled so app settings match the actual OS state.
  Future<bool> setAutoStartOnBoot(bool enabled) => _runSettingsOp(() async {
        if (_disposed || _storageError != null) return false;
        final ok = await _platformBridge.configureAutoStart(
          enabled: enabled,
          requestPermission: enabled,
        );
        if (_disposed) return false;
        if (enabled && !ok) {
          if (_settings.autoStartOnBoot) {
            await _updateSettingsUnlocked(
              _settings.copyWith(autoStartOnBoot: false),
              false,
              skipAutoStartPlatformSync: true,
            );
          }
          return false;
        }
        await _updateSettingsUnlocked(
          _settings.copyWith(autoStartOnBoot: enabled),
          false,
          skipAutoStartPlatformSync: true,
        );
        return ok || !enabled;
      });

  void _cancelPausedSessionEvictTimer() {
    _pausedSessionEvictTimer?.cancel();
    _pausedSessionEvictTimer = null;
  }

  void _schedulePausedSessionEvictIfNeeded() {
    _cancelPausedSessionEvictTimer();
    if (_disposed || !_appInBackground || _inLowPower) return;
    final earliest = _inboundFileCoordinator.earliestSessionExpiry;
    if (earliest == null) return;
    final remaining = earliest.difference(_clock());
    final delay = remaining.isNegative ? Duration.zero : remaining;
    _pausedSessionEvictTimer = Timer(delay, () {
      _pausedSessionEvictTimer = null;
      if (_disposed || !_appInBackground || _inLowPower) return;
      unawaited(_checkPausedInboundSessions());
    });
  }

  Future<void> _checkPausedInboundSessions() async {
    if (_disposed || !_appInBackground || _inLowPower) return;
    final remaining =
        await _inboundFileCoordinator.evictExpiredSessionsAndCount();
    if (_disposed || !_appInBackground || _inLowPower) return;
    if (remaining == 0 && _inFlightTransfers == 0) {
      await _enterLowPower();
    } else if (remaining > 0) {
      _schedulePausedSessionEvictIfNeeded();
    }
  }

  Future<bool> hasNotificationPermission() =>
      _platformBridge.hasNotificationPermission();

  Future<bool> requestNotificationPermission() =>
      _platformBridge.requestNotificationPermission();

  Future<bool> isBatteryOptimizationIgnored() =>
      _platformBridge.isBatteryOptimizationIgnored();

  Future<bool> requestIgnoreBatteryOptimization() =>
      _platformBridge.requestIgnoreBatteryOptimization();

  void beginInboundActivity() {
    _beginInFlightTransfer();
  }

  void endInboundActivity() {
    _endInFlightTransfer();
  }

  void _beginInFlightTransfer() {
    _inFlightTransfers++;
  }

  void _endInFlightTransfer() {
    if (_inFlightTransfers > 0) {
      _inFlightTransfers--;
    }
    if (_disposed || !_appInBackground || _inFlightTransfers != 0) return;
    if (_inboundFileCoordinator.activeSessionCount == 0) {
      unawaited(_enterLowPower());
    } else {
      _schedulePausedSessionEvictIfNeeded();
    }
  }

  void _handleInboundSessionCountChanged(int activeCount) {
    if (_disposed || !_appInBackground) return;
    if (activeCount == 0 && _inFlightTransfers == 0) {
      _cancelPausedSessionEvictTimer();
      unawaited(_enterLowPower());
    } else if (activeCount > 0 && !_inLowPower && _pausedSessionEvictTimer == null) {
      _schedulePausedSessionEvictIfNeeded();
    }
  }

  Future<void> _enterLowPower() async {
    if (_disposed || !_appInBackground || _inLowPower) return;
    _cancelPausedSessionEvictTimer();
    _inLowPower = true;
    final gen = ++_powerTransitionGen;
    await _lanDiscovery.setBackgroundMode(true);
    if (_disposed || !_appInBackground || gen != _powerTransitionGen) {
      return;
    }
    _quickPairing.suspendAutoRefresh();
    if (_suspendCloudInBackground && !_settings.backgroundKeepAlive) {
      await _cloudRelay.suspend();
    }
  }

  Future<void> _exitLowPower() async {
    _cancelPausedSessionEvictTimer();
    _inLowPower = false;
    _powerTransitionGen++;
    unawaited(_lanDiscovery.setBackgroundMode(false));
    _quickPairing.resumeAutoRefresh();
    if (_cloudRelay.isSuspended &&
        _settings.routePreference != TransferRoutePreference.lanOnly) {
      unawaited(_cloudRelay.resume());
    }
  }

  /// Marks the app as backgrounded and enters zero-timer low-power mode once
  /// all in-flight transfers complete.
  Future<void> handleAppPaused() async {
    if (_disposed) return;
    _appInBackground = true;
    final activeInbound =
        await _inboundFileCoordinator.evictExpiredSessionsAndCount();
    if (_disposed || !_appInBackground) return;
    if (_inFlightTransfers == 0 && activeInbound == 0) {
      await _enterLowPower();
    } else if (activeInbound > 0) {
      _schedulePausedSessionEvictIfNeeded();
    }
  }

  /// Exits low-power mode, re-evaluates LAN & Cloud channels, syncs account
  /// invites, and checks pending share/notification intents on foreground resume.
  Future<void> handleAppResumed() async {
    if (_disposed) return;
    _appInBackground = false;
    _cancelPausedSessionEvictTimer();
    await _exitLowPower();
    await _platformBridge.pollSharedText();
    await _platformBridge.pollSharedFile();
    await _platformBridge.pollQuickTileClipboard();
    await _platformBridge.pollNotificationTap();
    await refreshReceivedFiles();
    if (isAccountLoggedIn) {
      unawaited(syncAccountInvites());
    }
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
        await _refreshCachedLocalPublicKey();
        _storageError = null;
        _pairingGeneration++;
        _cancelPendingTargetSelectionsToDraft();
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
        await _platformBridge.configureAutoStart(
          enabled: _settings.autoStartOnBoot,
          requestPermission: false,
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

    if (snapshot.routePreference == TransferRoutePreference.lanOnly ||
        snapshot.trustedPeers.isEmpty) {
      await _cloudRelay.stop();
      _cloudConnected = false;
      _statusMessage = null;
      _clearCloudPeerStates();
    } else {
      await _cloudRelay.start(snapshot, settingsGeneration: snapshotGen);
    }

    await _platformBridge.configureBackgroundKeepAlive(
      enabled: snapshot.backgroundKeepAlive && snapshot.trustedPeers.isNotEmpty,
    );

    _ensureDesktopKeepaliveProbeTimer();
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
    bool restartNetwork, {
    bool skipAutoStartPlatformSync = false,
  }) async {
    if (_storageError != null) {
      throw _storageError!;
    }
    final prev = _settings;
    final relayUrlChanged = prev.relayUrl != updated.relayUrl;
    final effectiveUpdated = relayUrlChanged
        ? updated.copyWith(accountEmail: '', accountToken: '')
        : updated;
    await _settingsStore.save(effectiveUpdated);

    final pairingChanged = prev.roomId != effectiveUpdated.roomId ||
        prev.pairKey != effectiveUpdated.pairKey ||
        prev.routePreference != effectiveUpdated.routePreference;
    final peersChanged =
        !_sameTrustedPeers(prev.trustedPeers, effectiveUpdated.trustedPeers);
    final networkConfigChanged = pairingChanged ||
        prev.deviceName != effectiveUpdated.deviceName ||
        relayUrlChanged ||
        prev.discoveryPort != effectiveUpdated.discoveryPort ||
        prev.httpPort != effectiveUpdated.httpPort ||
        peersChanged;
    final desktopConfigChanged =
        prev.minimizeToTray != effectiveUpdated.minimizeToTray ||
        prev.enableGlobalHotkey != effectiveUpdated.enableGlobalHotkey;
    final autoStartChanged =
        prev.autoStartOnBoot != effectiveUpdated.autoStartOnBoot;
    final backgroundKeepAliveChanged =
        prev.backgroundKeepAlive != effectiveUpdated.backgroundKeepAlive;

    _settings = effectiveUpdated;
    if (pairingChanged) {
      _pairingGeneration++;
      _peers.clear();
      _partialClipboardDigest = null;
      _partialClipboardGen = null;
      _partialClipboardDeliveredPeers.clear();
      _lanTransfer.abortActiveOutboundTransfers();
      _cloudRelay.abortActiveOutboundTransfers();
      await _inboundFileCoordinator.abortAllSessions();
    } else if (peersChanged) {
      _partialClipboardDeliveredPeers.removeWhere(
        (id) => !effectiveUpdated.trustedPeers.containsKey(id),
      );
      _lanTransfer.abortActiveOutboundTransfers();
      _cloudRelay.abortActiveOutboundTransfers();
    }
    if (desktopConfigChanged) {
      await _platformBridge.configureDesktopIntegration(
        minimizeToTray: effectiveUpdated.minimizeToTray,
        enableGlobalHotkey: effectiveUpdated.enableGlobalHotkey,
      );
    }
    if (!skipAutoStartPlatformSync && autoStartChanged) {
      await _platformBridge.configureAutoStart(
        enabled: effectiveUpdated.autoStartOnBoot,
        requestPermission: false,
      );
    }
    if (restartNetwork && networkConfigChanged) {
      notifyListeners();
      await startServices();
    } else {
      if (backgroundKeepAliveChanged || peersChanged) {
        await _platformBridge.configureBackgroundKeepAlive(
          enabled: effectiveUpdated.backgroundKeepAlive &&
              effectiveUpdated.trustedPeers.isNotEmpty,
        );
      }
      if (backgroundKeepAliveChanged &&
          effectiveUpdated.backgroundKeepAlive &&
          _cloudRelay.isSuspended &&
          effectiveUpdated.routePreference != TransferRoutePreference.lanOnly) {
        unawaited(_cloudRelay.resume());
      } else if (backgroundKeepAliveChanged &&
          !effectiveUpdated.backgroundKeepAlive &&
          _appInBackground &&
          _inLowPower &&
          _suspendCloudInBackground) {
        await _cloudRelay.suspend();
      }
      _lanTransfer.syncSettingsSnapshot(
        effectiveUpdated,
        expectedGeneration: _pairingGeneration,
      );
      _cloudRelay.syncSettingsSnapshot(
        effectiveUpdated,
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
      final sameRoom = _settings.roomId == outcome.roomId &&
          _settings.pairKey == outcome.pairKey;
      final updatedPeers = <String, TrustedPeer>{
        if (sameRoom) ..._settings.trustedPeers,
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

      if (!sameRoom) {
        _lanDiscovery.clearAddressHints();
      }
      _lanDiscovery.registerPeerAddressHint(outcome.hostAddress);
      _quickPairing.clearSession();
      await _updateSettingsUnlocked(updated, true);

      final now = DateTime.now();
      if (!sameRoom) {
        _lastKnownLan.clear();
      }
      _lastKnownLan[outcome.hostPeer.deviceId] =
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
      final sameRoom = prev.roomId == commit.roomId &&
          prev.pairKey == commit.pairKey;
      if (commit.reusedExistingRoom && !sameRoom) {
        throw StateError('Host room credentials rotated during pairing commit');
      }
      final updatedPeers = <String, TrustedPeer>{
        if (sameRoom) ...prev.trustedPeers,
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
      if (!sameRoom) {
        _pairingGeneration++;
        _peers.clear();
        _lastKnownLan.clear();
        _lanDiscovery.clearAddressHints();
        _lanTransfer.abortActiveOutboundTransfers();
        _cloudRelay.abortActiveOutboundTransfers();
        await _inboundFileCoordinator.abortAllSessions();
      }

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

  /// Unpairs only [deviceId] without disrupting other paired devices.
  ///
  /// - Sends a best-effort cloud relay `revoke` for [deviceId] and removes it
  ///   from `trustedPeers`, immediately blocking any future inbound/outbound
  ///   traffic with [deviceId] (both LAN and Cloud).
  /// - When other paired devices still remain, preserves `(roomId, pairKey)`
  ///   and live connections so remaining peers stay online uninterrupted.
  /// - When the last paired device is removed, unconditionally rotates
  ///   `(roomId, pairKey)` and clears discovery hints.
  Future<void> unpairPeer(String deviceId) => _runSettingsOp(() async {
        if (_storageError != null) {
          throw _storageError!;
        }
        if (!_settings.trustedPeers.containsKey(deviceId)) {
          return;
        }
        _quickPairing.clearSession();
        clearActivePeerTransferPage(deviceId);

        final remainingPeers = Map<String, TrustedPeer>.from(
          _settings.trustedPeers,
        )..remove(deviceId);

        if (remainingPeers.isEmpty) {
          _peers.clear();
          _lastKnownLan.clear();
          _lanDiscovery.clearAddressHints();
          final updated = _settings.copyWith(
            roomId: AppSettings.generateRoomId(),
            pairKey: AppSettings.generatePairKey(),
            trustedPeers: const <String, TrustedPeer>{},
          );
          await _updateSettingsUnlocked(updated, true);
          return;
        }

        _peers.remove(deviceId);
        _lastKnownLan.remove(deviceId);
        final updated = _settings.copyWith(
          trustedPeers: Map<String, TrustedPeer>.unmodifiable(remainingPeers),
        );
        await _updateSettingsUnlocked(updated, false);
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

  void _emitTransferNotification(
    TransferRecord record,
    TransferNotificationKind kind,
  ) {
    if (_disposed || _transferNotificationController.isClosed) return;
    final dedupKey = '${record.id}|${kind.name}';
    if (!_emittedNotificationKeys.add(dedupKey)) return;
    while (_emittedNotificationKeys.length > 256) {
      _emittedNotificationKeys.remove(_emittedNotificationKeys.first);
    }

    final String preview;
    if (record.kind == TransferKind.file) {
      preview = record.fileName ?? record.content;
    } else {
      final compact = record.content.trim().replaceAll(RegExp(r'\s+'), ' ');
      final runes = compact.runes;
      preview = runes.length > 60
          ? '${String.fromCharCodes(runes.take(60))}…'
          : compact;
    }

    final event = TransferNotificationEvent(
      id: record.id,
      kind: kind,
      transferKind: record.kind,
      peerDeviceId: record.peerDeviceId ?? '',
      peerName: record.peerName,
      fileName: record.fileName,
      savedPath: record.savedPath,
      mimeType: record.mimeType,
      preview: preview,
      createdAt: record.createdAt,
    );
    _transferNotificationController.add(event);

    if (kind == TransferNotificationKind.received) {
      unawaited(_maybeShowSystemNotification(event));
    }
  }

  /// Parses a notification tap payload emitted by native Android/Windows
  /// layers. Supports both the v0.4 compact JSON payload (`{id, peerId, path}`)
  /// and legacy plain `recordId` strings, falling back to in-memory [_history]
  /// if metadata is missing.
  ({String id, String? peerDeviceId, String? savedPath}) parseNotificationTap(
    String raw,
  ) {
    final trimmed = raw.trim();
    var id = trimmed;
    String? peerId;
    String? savedPath;
    if (trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map<String, dynamic>) {
          final parsedId = decoded['id'];
          final parsedPeer = decoded['peerId'];
          final parsedPath = decoded['path'];
          if (parsedId is String && parsedId.trim().isNotEmpty) {
            id = parsedId.trim();
          }
          if (parsedPeer is String && parsedPeer.trim().isNotEmpty) {
            peerId = parsedPeer.trim();
          }
          if (parsedPath is String && parsedPath.trim().isNotEmpty) {
            savedPath = parsedPath.trim();
          }
        }
      } catch (_) {
        // Treat malformed JSON as a plain legacy recordId.
      }
    }
    if ((peerId == null || peerId.isEmpty) ||
        (savedPath == null || savedPath.isEmpty)) {
      for (final r in _history) {
        if (r.id == id) {
          peerId ??= (r.peerDeviceId != null && r.peerDeviceId!.isNotEmpty)
              ? r.peerDeviceId
              : null;
          savedPath ??= (r.savedPath != null && r.savedPath!.isNotEmpty)
              ? r.savedPath
              : null;
          break;
        }
      }
    }
    return (id: id, peerDeviceId: peerId, savedPath: savedPath);
  }

  Future<void> _maybeShowSystemNotification(
    TransferNotificationEvent event,
  ) async {
    if (_disposed) return;
    final platform = PlatformAdapter.currentPlatform;
    var shouldShow = false;
    if (platform == DevicePlatform.android) {
      shouldShow = _appInBackground;
    } else if (platform == DevicePlatform.windows) {
      shouldShow = !await _platformBridge.isMainWindowVisible();
    }
    if (!shouldShow || _disposed) return;
    final title = event.transferKind == TransferKind.file
        ? '收到来自 ${event.peerName} 的文件'
        : '收到来自 ${event.peerName} 的消息';
    final encodedId = jsonEncode(<String, dynamic>{
      'id': event.id,
      if (event.peerDeviceId.isNotEmpty) 'peerId': event.peerDeviceId,
      if (event.savedPath != null && event.savedPath!.isNotEmpty)
        'path': event.savedPath,
    });
    await _platformBridge.showTransferNotification(
      id: encodedId,
      title: title,
      body: event.preview,
    );
  }

  static final RegExp _clipboardScreenshotNameRe =
      RegExp(r'^screenshot_\d+\.(png|bmp)$', caseSensitive: false);

  /// Clipboard text and auto-captured clipboard screenshots (`screenshot_*.png`)
  /// sync silently without popping intrusive OS/in-app notifications; real
  /// files and gallery photos still trigger the 10-second smart banner.
  bool _isSilentClipboardRecord(TransferRecord record) {
    if (record.kind == TransferKind.text) return true;
    final name = (record.fileName ?? '').trim();
    if (record.kind == TransferKind.file &&
        _clipboardScreenshotNameRe.hasMatch(name)) {
      return true;
    }
    return false;
  }

  Future<void> _handleIncomingTransfer(
    TransferRecord record,
    int expectedGen,
  ) async {
    if (_disposed || expectedGen != _pairingGeneration) return;
    _appendHistory(record);
    if (record.direction == TransferDirection.received &&
        !_isSilentClipboardRecord(record)) {
      _emitTransferNotification(record, TransferNotificationKind.received);
    }
    if (record.direction == TransferDirection.received &&
        record.kind == TransferKind.file) {
      final files = await _platformBridge.listReceivedFiles(
        custom: _settings.customReceiveDirectory,
      );
      if (!_disposed) {
        _receivedFiles = files;
      }

      final customDir = _settings.customReceiveDirectory.trim();
      final savedPath = record.savedPath;
      if (!_disposed &&
          savedPath != null &&
          savedPath.isNotEmpty) {
        if (customDir.isNotEmpty &&
            (PlatformAdapter.currentPlatform == DevicePlatform.android ||
                customDir.startsWith('content://'))) {
          final mirrored = await _platformBridge.mirrorToCustomDirectory(
            sourcePath: savedPath,
            fileName: record.fileName ?? 'received_file',
            mimeType: record.mimeType ?? 'application/octet-stream',
            treeUri: customDir,
          );
          if (mirrored == null && !_disposed) {
            _emitNotice('自定义存储位置不可用，已保存到默认目录');
          }
        } else if (customDir.isEmpty &&
            PlatformAdapter.currentPlatform == DevicePlatform.android) {
          // Automatically save to public Pictures/FOTA, Movies/FOTA, or
          // Download/FOTA via MediaStore in the background without blocking UI
          // updates (zero permission dialogs, zero per-file Save clicks).
          unawaited(
            _platformBridge.publishToPublicDirectory(
              sourcePath: savedPath,
              fileName: record.fileName ?? 'received_file',
              mimeType: record.mimeType ?? 'application/octet-stream',
            ),
          );
        }
      }

      final isClipboardScreenshot = _isSilentClipboardRecord(record);
      final shouldAutoCopyFile = _settings.autoCopyFileToClipboard ||
          (_settings.clipboardSync && isClipboardScreenshot);
      if (!_disposed &&
          shouldAutoCopyFile &&
          savedPath != null &&
          savedPath.isNotEmpty) {
        final copyDone = Completer<void>();
        _incomingClipboardOp = _incomingClipboardOp.then((_) async {
          try {
            final stillAllowed = _settings.autoCopyFileToClipboard ||
                (_settings.clipboardSync && isClipboardScreenshot);
            if (_disposed ||
                !stillAllowed ||
                expectedGen != _pairingGeneration) {
              return;
            }
            if (isClipboardScreenshot) {
              final imgFile = File(savedPath);
              if (await imgFile.exists()) {
                final fileHash =
                    await _cipher.computeStreamSha256(imgFile.openRead());
                final imgDigest = 'img:$fileHash';
                _lastClipboardDigest = imgDigest;
                await _clipboardSyncStore.writeDigest(imgDigest);
              }
            }
            await _platformBridge.writeFileToClipboard(
              path: savedPath,
              mimeType: record.mimeType ?? 'application/octet-stream',
            );
          } catch (_) {
            // Ignore clipboard errors in headless/test environments.
          } finally {
            copyDone.complete();
          }
        });
        await copyDone.future;
      }
    }
    // `clipboardSync` replaces the legacy autoCopyIncomingText switch and is
    // authoritative, so turning it off always stops clipboard overwrites.
    if (_settings.clipboardSync &&
        record.kind == TransferKind.text &&
        record.direction == TransferDirection.received) {
      final incomingEpoch = ++_clipboardDigestEpoch;
      final writeDone = Completer<void>();
      _incomingClipboardOp = _incomingClipboardOp.then((_) async {
        try {
          if (_disposed ||
              !_settings.clipboardSync ||
              expectedGen != _pairingGeneration ||
              incomingEpoch != _clipboardDigestEpoch) {
            return;
          }
          // Remember the digest first so the resulting local clipboard change
          // is never echoed back, and skip writing if a newer transfer
          // superseded this epoch while digest hashing or persistence ran.
          final stillCurrent = await _rememberClipboardDigest(
            record.content,
            assignedEpoch: incomingEpoch,
          );
          if (!stillCurrent ||
              _disposed ||
              !_settings.clipboardSync ||
              expectedGen != _pairingGeneration ||
              incomingEpoch != _clipboardDigestEpoch) {
            return;
          }
          await _clipboardWriter(record.content);
        } catch (_) {
          // Ignore clipboard errors in headless/test environments.
        } finally {
          writeDone.complete();
        }
      });
      await writeDone.future;
    }
    if (!_disposed) {
      notifyListeners();
    }
  }

  void _appendHistory(TransferRecord record) {
    final existingIdx = _history.indexWhere((r) => r.id == record.id);
    if (existingIdx >= 0) {
      _history[existingIdx] = record;
      return;
    }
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
    final prev = _history[idx];
    final updated = prev.copyWith(
      channel: channel,
      deliveryStatus: status,
      completedChunks: completedChunks,
      totalChunks: totalChunks,
    );
    _history[idx] = updated;
    if (updated.direction == TransferDirection.sent && status != null) {
      if (status == DeliveryStatus.delivered &&
          prev.deliveryStatus != DeliveryStatus.delivered &&
          !_isSilentClipboardRecord(updated)) {
        _emitTransferNotification(
          updated,
          TransferNotificationKind.sendCompleted,
        );
      } else if (status == DeliveryStatus.failed &&
          prev.deliveryStatus != DeliveryStatus.failed) {
        _emitTransferNotification(
          updated,
          TransferNotificationKind.sendFailed,
        );
      }
    }
    notifyListeners();
  }

  SendResult _summarizeOutcomes(
    List<(DeliveryStatus, TransportChannel)> outcomes, {
    List<String> peerIds = const <String>[],
  }) {
    var lanDelivered = 0;
    var cloudDelivered = 0;
    var submitted = 0;
    var failed = 0;
    final deliveredIds = <String>[];
    for (var i = 0; i < outcomes.length; i++) {
      final (status, ch) = outcomes[i];
      if (status == DeliveryStatus.delivered) {
        if (i < peerIds.length) {
          deliveredIds.add(peerIds[i]);
        }
        if (ch == TransportChannel.lan) {
          lanDelivered++;
        } else {
          cloudDelivered++;
        }
      } else if (status == DeliveryStatus.submitted) {
        submitted++;
      } else {
        failed++;
      }
    }

    final totalDelivered = lanDelivered + cloudDelivered;
    if (totalDelivered > 0 && failed == 0 && submitted == 0) {
      if (lanDelivered > 0 && cloudDelivered > 0) {
        return SendResult(
          message: '对端已接收：局域网直连 $lanDelivered 台 + 云端中转 $cloudDelivered 台',
          deliveredCount: totalDelivered,
          deliveredPeerIds: List<String>.unmodifiable(deliveredIds),
        );
      }
      if (lanDelivered > 0) {
        return SendResult(
          message: '已通过局域网直连送达 $lanDelivered 台设备',
          deliveredCount: lanDelivered,
          deliveredPeerIds: List<String>.unmodifiable(deliveredIds),
        );
      }
      return SendResult(
        message: '已通过云端加密中转送达 $cloudDelivered 台设备',
        deliveredCount: cloudDelivered,
        deliveredPeerIds: List<String>.unmodifiable(deliveredIds),
      );
    }

    if (submitted > 0 && failed == 0) {
      if (totalDelivered > 0) {
        return SendResult(
          message: '已送达 $totalDelivered 台，另 $submitted 台已存入离线收件箱',
          deliveredCount: totalDelivered,
          submittedCount: submitted,
          deliveredPeerIds: List<String>.unmodifiable(deliveredIds),
        );
      }
      return SendResult(
        message: '已存入离线收件箱（$submitted 台设备上线后自动送达）',
        submittedCount: submitted,
      );
    }

    if (totalDelivered > 0 && failed > 0) {
      return SendResult(
        message: '部分送达：成功 $totalDelivered 台，失败 $failed 台',
        deliveredCount: totalDelivered,
        submittedCount: submitted,
        failedCount: failed,
        deliveredPeerIds: List<String>.unmodifiable(deliveredIds),
      );
    }

    final reason = _lastSendFailureReason;
    if (reason != null) {
      return SendResult(
        message: '发送失败：${_friendlyFailureReason(reason)}（$reason）',
        submittedCount: submitted,
        failedCount: failed,
      );
    }
    return SendResult(
      message: '发送失败（$failed 台设备均未确认接收），请检查网络状态',
      submittedCount: submitted,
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

    _beginInFlightTransfer();
    try {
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
            deliveredPeerIds: <String>[target.deviceId],
          );
        }
        if (outcome.$1 == DeliveryStatus.submitted) {
          return SendResult(
            message: '已存入离线收件箱，${trusted.displayName} 上线后将自动接收',
            submittedCount: 1,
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
      if (!_hasReachableTrustedPeer &&
          snapshotSettings.trustedPeers.isNotEmpty) {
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

      return _summarizeOutcomes(
        outcomes,
        peerIds: peerSnapshot.map((p) => p.deviceId).toList(growable: false),
      );
    } finally {
      _endInFlightTransfer();
    }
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

    _beginInFlightTransfer();
    final batchId = _registerOutboundProtectedPaths(<String>[file.path]);
    try {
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
    } finally {
      _unregisterOutboundProtectedPaths(batchId);
      _endInFlightTransfer();
    }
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
        peerDeviceId: peer.deviceId,
        content: text,
        createdAt: DateTime.now(),
        deliveryStatus: DeliveryStatus.pending,
      ),
    );
    _setPeerLinkState(
      peer.deviceId,
      PeerLinkState(
        phase: PeerLinkPhase.transferring,
        progress: 0.0,
        channel: initialChannel,
      ),
    );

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
        _setPeerLinkState(
          peer.deviceId,
          const PeerLinkState(
            phase: PeerLinkPhase.completed,
            progress: 1.0,
            channel: TransportChannel.lan,
          ),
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
      final livePeer = _peers[peer.deviceId];
      final peerCloudOnline = peer.cloudOnline || (livePeer?.cloudOnline ?? false);
      final useOfflineInbox = !peerCloudOnline;
      final cloudOutcome = await _cloudRelay.sendTextRelayWithAck(
        settings: snapshotSettings,
        expectedGeneration: sendGen,
        transferId: transferId,
        text: text,
        targetDeviceId: peer.deviceId,
        storeIfOffline: useOfflineInbox,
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
        _setPeerLinkState(
          peer.deviceId,
          const PeerLinkState(
            phase: PeerLinkPhase.completed,
            progress: 1.0,
            channel: TransportChannel.cloud,
          ),
        );
        return (DeliveryStatus.delivered, TransportChannel.cloud);
      }

      if (cloudOutcome == CloudSendOutcome.storedOffline) {
        _updateRecordStatus(
          transferId,
          channel: TransportChannel.cloud,
          status: DeliveryStatus.submitted,
        );
        _setPeerLinkState(
          peer.deviceId,
          const PeerLinkState(
            phase: PeerLinkPhase.completed,
            progress: 1.0,
            channel: TransportChannel.cloud,
          ),
        );
        return (DeliveryStatus.submitted, TransportChannel.cloud);
      }

      _updateRecordStatus(
        transferId,
        channel: TransportChannel.cloud,
        status: DeliveryStatus.failed,
      );
      _setPeerLinkState(
        peer.deviceId,
        const PeerLinkState(
          phase: PeerLinkPhase.failed,
          channel: TransportChannel.cloud,
        ),
      );
      return (DeliveryStatus.failed, TransportChannel.cloud);
    }

    _updateRecordStatus(transferId, status: DeliveryStatus.failed);
    _setPeerLinkState(
      peer.deviceId,
      PeerLinkState(
        phase: PeerLinkPhase.failed,
        channel: initialChannel,
      ),
    );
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
        peerDeviceId: peer.deviceId,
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
    _peerSpeedTrackers[peer.deviceId] = _PeerSpeedTracker(DateTime.now(), 0);
    _setPeerLinkState(
      peer.deviceId,
      PeerLinkState(
        phase: PeerLinkPhase.transferring,
        progress: 0.0,
        bytesPerSecond: 0,
        activeFileName: preparedFile.sanitizedFileName,
        channel: initialChannel,
      ),
    );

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
          _updatePeerTransferProgress(
            deviceId: peer.deviceId,
            completedChunks: done,
            totalChunks: total,
            totalBytes: preparedFile.totalBytes,
            fileName: preparedFile.sanitizedFileName,
            channel: TransportChannel.lan,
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
        _setPeerLinkState(
          peer.deviceId,
          PeerLinkState(
            phase: PeerLinkPhase.completed,
            progress: 1.0,
            activeFileName: preparedFile.sanitizedFileName,
            channel: TransportChannel.lan,
          ),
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
      if (preparedFile.totalBytes > ProtocolConstants.maxCloudFileBytes) {
        _lastSendFailureReason =
            '云端中转单文件上限 200 MB，大文件请在同一 Wi-Fi 下通过局域网直连发送';
        _updateRecordStatus(
          transferId,
          channel: TransportChannel.cloud,
          status: DeliveryStatus.failed,
        );
        _setPeerLinkState(
          peer.deviceId,
          PeerLinkState(
            phase: PeerLinkPhase.failed,
            activeFileName: preparedFile.sanitizedFileName,
            channel: TransportChannel.cloud,
          ),
        );
        return (DeliveryStatus.failed, TransportChannel.cloud);
      }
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
          _updatePeerTransferProgress(
            deviceId: peer.deviceId,
            completedChunks: done,
            totalChunks: total,
            totalBytes: preparedFile.totalBytes,
            fileName: preparedFile.sanitizedFileName,
            channel: TransportChannel.cloud,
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
        _setPeerLinkState(
          peer.deviceId,
          PeerLinkState(
            phase: PeerLinkPhase.completed,
            progress: 1.0,
            activeFileName: preparedFile.sanitizedFileName,
            channel: TransportChannel.cloud,
          ),
        );
        return (DeliveryStatus.delivered, TransportChannel.cloud);
      }

      _updateRecordStatus(
        transferId,
        channel: TransportChannel.cloud,
        status: DeliveryStatus.failed,
      );
      _setPeerLinkState(
        peer.deviceId,
        PeerLinkState(
          phase: PeerLinkPhase.failed,
          activeFileName: preparedFile.sanitizedFileName,
          channel: TransportChannel.cloud,
        ),
      );
      return (DeliveryStatus.failed, TransportChannel.cloud);
    }

    _updateRecordStatus(transferId, status: DeliveryStatus.failed);
    _setPeerLinkState(
      peer.deviceId,
      PeerLinkState(
        phase: PeerLinkPhase.failed,
        activeFileName: preparedFile.sanitizedFileName,
        channel: initialChannel,
      ),
    );
    return (DeliveryStatus.failed, initialChannel);
  }

  Future<SendResult> sendClipboard({PeerDevice? target}) async {
    final gen = _pairingGeneration;
    final digestEpoch = _clipboardDigestEpoch;
    final payload = await _platformBridge.readClipboardPayload(
      materializeFile: true,
    );
    if (_disposed || gen != _pairingGeneration) {
      return const SendResult(message: '发送已取消（配对组已变更）');
    }
    if (payload != null && payload.isSelf) {
      return const SendResult(message: '剪贴板内容来自 FOTA 刚接收的文件，已跳过回发');
    }
    if (payload != null && payload.hasFile) {
      final allFiles = payload.allFiles;
      if (target != null) {
        return sendFilesToPeer(
          target.deviceId,
          allFiles,
        );
      }
      if (allFiles.length == 1) {
        final file = allFiles.first;
        return sendFile(
          File(file.path),
          preferredFileName: file.fileName,
          mimeHint: file.mimeType,
        );
      }
      final batchId =
          _registerOutboundProtectedPaths(allFiles.map((f) => f.path));
      try {
        var delivered = 0;
        var failed = 0;
        final deliveredPeerIds = <String>{};
        for (final file in allFiles) {
          if (_disposed) break;
          final res = await sendFile(
            File(file.path),
            preferredFileName: file.fileName,
            mimeHint: file.mimeType,
          );
          deliveredPeerIds.addAll(res.deliveredPeerIds);
          if (res.deliveredCount > 0 && res.failedCount == 0) {
            delivered++;
          } else {
            failed++;
          }
        }
        if (failed == 0) {
          return SendResult(
            message: '已发送全部 $delivered 个剪贴板文件',
            deliveredCount: delivered,
            deliveredPeerIds: deliveredPeerIds.toList(growable: false),
          );
        }
        return SendResult(
          message: '已发送 $delivered/${allFiles.length} 个剪贴板文件，失败 $failed 个',
          deliveredCount: delivered,
          failedCount: failed,
          deliveredPeerIds: deliveredPeerIds.toList(growable: false),
        );
      } finally {
        _unregisterOutboundProtectedPaths(batchId);
      }
    }
    final text = (payload != null && payload.hasText)
        ? payload.text!
        : (await _readClipboardSafely() ?? '');
    if (text.trim().isEmpty) {
      return const SendResult(message: '当前剪贴板为空');
    }
    if (_disposed || gen != _pairingGeneration) {
      return const SendResult(message: '发送已取消（配对组已变更）');
    }
    final result = await sendText(text, target: target);
    if (!_disposed &&
        result.deliveredCount > 0 &&
        gen == _pairingGeneration &&
        _clipboardDigestEpoch == digestEpoch) {
      final coveredIds = <String>{
        ...result.deliveredPeerIds,
        if (result.failedCount == 0 && target != null) target.deviceId,
      };
      if (result.failedCount == 0 &&
          target == null &&
          result.deliveredCount >= _settings.trustedPeers.length) {
        await _rememberClipboardDigest(text);
      } else if (coveredIds.isNotEmpty) {
        await _recordClipboardDelivered(
          text,
          digestEpoch: digestEpoch,
          expectedGen: gen,
          deliveredPeerIds: coveredIds,
        );
      }
    }
    return result;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _pairingGeneration++;
    _powerTransitionGen++;
    _desktopPeerProbeTimer?.cancel();
    _desktopPeerProbeTimer = null;
    _activeLockedPeerId = null;
    _cancelPausedSessionEvictTimer();
    _pendingAccountInvites.clear();
    for (final timer in _peerLinkResetTimers.values) {
      timer.cancel();
    }
    _peerLinkResetTimers.clear();
    _peerLinkStates.clear();
    _peerSpeedTrackers.clear();
    _quickPairing.dispose();
    _pendingTargetSelections.clear();
    unawaited(_sharedTextSub?.cancel());
    unawaited(_sharedFileBatchSub?.cancel());
    unawaited(_shareRejectionSub?.cancel());
    unawaited(_quickSendHotkeySub?.cancel());
    unawaited(_trayQuickSendSub?.cancel());
    unawaited(_quickTileClipboardSub?.cancel());
    unawaited(_clipboardCheckSub?.cancel());
    unawaited(_notificationTapSub?.cancel());
    unawaited(_noticeController.close());
    unawaited(_transferNotificationController.close());
    unawaited(_notificationTapController.close());
    if (!_settingsReady.isCompleted) _settingsReady.complete();
    unawaited(_platformBridge.configureBackgroundKeepAlive(enabled: false));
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
