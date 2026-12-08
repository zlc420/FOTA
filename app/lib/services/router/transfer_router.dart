import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../core/config/app_config.dart';
import '../../core/crypto/payload_cipher.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../../core/platform/platform_bridge.dart';
import '../../core/storage/replay_store.dart';
import '../../core/storage/settings_store.dart';
import '../cloud_relay/cloud_relay_service.dart';
import '../discovery/lan_discovery_service.dart';
import '../lan_transfer/lan_transfer_service.dart';
import 'inbound_guard.dart';

/// Unified controller orchestrating LAN direct transfer + Cloud encrypted relay,
/// per-device delivery state machine, and platform lifecycle hooks.
class TransferRouter extends ChangeNotifier {
  TransferRouter({
    AppSettings? initialSettings,
    SettingsStore? settingsStore,
    ReplayStore? replayStore,
    PayloadCipher? cipher,
    PlatformBridge? platformBridge,
    NetworkInterfaceLister? interfaceLister,
    Duration cloudAckTimeout = ProtocolConstants.cloudAckTimeout,
    int cloudMaxSendAttempts = ProtocolConstants.cloudMaxSendAttempts,
    Duration lanRequestTimeout = ProtocolConstants.lanRequestTimeout,
    bool? suspendLanDiscoveryInBackground,
    this.backgroundIdleGrace = ProtocolConstants.mobileBackgroundIdleGrace,
    bool autoStart = true,
  })  : _settingsStore = settingsStore ?? SecureSettingsStore(),
        _replayStore = replayStore ?? PrefsReplayStore(),
        _ownsPlatformBridge = platformBridge == null,
        _platformBridge = platformBridge ?? MethodChannelPlatformBridge(),
        _suspendLanDiscoveryInBackground =
            suspendLanDiscoveryInBackground ?? PlatformAdapter.isMobile,
        _hasExplicitSettings = initialSettings != null,
        _settings = initialSettings ??
            AppSettings(
              deviceId: AppSettings.generateDeviceId(),
              deviceSecret: AppSettings.generateDeviceSecret(),
              deviceSigningSeed: AppSettings.generateSigningSeed(),
              deviceName: PlatformAdapter.defaultDeviceName,
              roomId: AppSettings.generateRoomId(),
              pairKey: AppSettings.generatePairKey(),
              relayUrl: '',
            ),
        _cipher = cipher ?? AesGcmPayloadCipher() {
    _sharedTextSub = _platformBridge.sharedTextStream.listen((sharedText) {
      if (_disposed) return;
      _pendingSharedDraft = sharedText;
      notifyListeners();
    });

    _inboundGuard = InboundTransferGuard(
      cipher: _cipher,
      replayStore: _replayStore,
    );
    _lanDiscovery = LanDiscoveryService(
      onPeerDiscovered: _handleLanPeerDiscovered,
      onPeerExpired: _handleLanPeerExpired,
      platformBridge: _platformBridge,
      interfaceLister: interfaceLister,
    );
    _lanTransfer = LanTransferService(
      cipher: _cipher,
      inboundGuard: _inboundGuard,
      onIncomingTransfer: _handleIncomingTransfer,
      requestTimeout: lanRequestTimeout,
      isGenerationValid: (capturedGen) =>
          !_disposed &&
          _storageError == null &&
          capturedGen == _pairingGeneration &&
          _settings.routePreference != TransferRoutePreference.cloudOnly,
    );
    _cloudRelay = CloudRelayService(
      cipher: _cipher,
      inboundGuard: _inboundGuard,
      onPeersUpdated: _handleCloudPeersUpdated,
      onIncomingTransfer: _handleIncomingTransfer,
      onStatusChanged: _handleCloudStatusChanged,
      ackTimeout: cloudAckTimeout,
      maxSendAttempts: cloudMaxSendAttempts,
      isGenerationValid: (capturedGen) =>
          !_disposed &&
          _storageError == null &&
          capturedGen == _pairingGeneration &&
          _settings.routePreference != TransferRoutePreference.lanOnly,
    );

    if (autoStart) {
      unawaited(initialize());
    }
  }

  final SettingsStore _settingsStore;
  final ReplayStore _replayStore;
  final PlatformBridge _platformBridge;
  final bool _ownsPlatformBridge;
  final bool _suspendLanDiscoveryInBackground;
  final Duration backgroundIdleGrace;
  final bool _hasExplicitSettings;
  final PayloadCipher _cipher;
  late final InboundTransferGuard _inboundGuard;
  late final LanDiscoveryService _lanDiscovery;
  late final LanTransferService _lanTransfer;
  late final CloudRelayService _cloudRelay;
  StreamSubscription<String>? _sharedTextSub;

  AppSettings _settings;
  SettingsStorageException? _storageError;
  final Map<String, PeerDevice> _peers = {};
  final List<TransferRecord> _history = [];
  String? _pendingSharedDraft;

  bool _cloudConnected = false;
  String? _statusMessage;
  int _pairingGeneration = 0;
  int _pauseGeneration = 0;
  bool _disposed = false;
  bool _isAppPaused = false;
  int _activeOutboundSends = 0;
  Timer? _backgroundIdleTimer;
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
  List<TransferRecord> get history => List.unmodifiable(_history);
  bool get lanReady => _lanTransfer.isRunning;
  bool get lanDiscoveryRunning => _lanDiscovery.isRunning;
  int? get lanBoundPort => _lanTransfer.boundPort;
  bool get cloudConnected => _cloudConnected;
  String? get statusMessage => _storageError?.message ?? _statusMessage;
  String? get pendingSharedDraft => _pendingSharedDraft;

  /// Atomically consumes any text shared into FOTA via Android's system Share Sheet.
  String? consumeSharedDraft() {
    final draft = _pendingSharedDraft;
    _pendingSharedDraft = null;
    return draft;
  }

  Future<void> initialize({bool startNetwork = true}) =>
      _runSettingsOp(() async {
        if (!_hasExplicitSettings) {
          try {
            _settings = await _settingsStore.loadOrCreate();
            _storageError = null;
          } on SettingsStorageException catch (e) {
            _storageError = e;
            notifyListeners();
            return;
          }
          notifyListeners();
        }
        await _platformBridge.pollSharedText();
        if (startNetwork) {
          await startServices();
        }
      });

  void _cancelBackgroundIdleTimer() {
    _backgroundIdleTimer?.cancel();
    _backgroundIdleTimer = null;
  }

  void _scheduleBackgroundIdleSuspend() {
    _cancelBackgroundIdleTimer();
    if (_disposed || !_isAppPaused || !_suspendLanDiscoveryInBackground) {
      return;
    }
    final expectedPauseGen = _pauseGeneration;
    _backgroundIdleTimer = Timer(backgroundIdleGrace, () {
      _backgroundIdleTimer = null;
      if (_disposed ||
          !_isAppPaused ||
          !_suspendLanDiscoveryInBackground ||
          _pauseGeneration != expectedPauseGen) {
        return;
      }
      if (_activeOutboundSends > 0 || _lanTransfer.hasInFlightRequests) {
        _scheduleBackgroundIdleSuspend();
        return;
      }
      _serviceOp = _serviceOp.then((_) async {
        if (_disposed ||
            !_isAppPaused ||
            !_suspendLanDiscoveryInBackground ||
            _pauseGeneration != expectedPauseGen) {
          return;
        }
        if (_activeOutboundSends > 0 || _lanTransfer.hasInFlightRequests) {
          _scheduleBackgroundIdleSuspend();
          return;
        }
        if (_lanDiscovery.isRunning || _lanDiscovery.hasActiveTimers) {
          await _lanDiscovery.stop();
          _clearLanPeerStates();
          notifyListeners();
        }
      });
    });
  }

  /// Marks the application as backgrounded (`AppLifecycleState.paused`).
  ///
  /// On mobile platforms, schedules suspension of periodic `5s` UDP broadcasts
  /// and releases Android's `WifiManager.MulticastLock` once no in-flight
  /// transfers remain, preventing idle standby battery drain.
  void handleAppPaused() {
    if (_disposed || !_suspendLanDiscoveryInBackground) return;
    _isAppPaused = true;
    _pauseGeneration++;
    _scheduleBackgroundIdleSuspend();
  }

  /// Re-evaluates LAN & Cloud channels and checks pending share intents when
  /// the application returns to the foreground.
  Future<void> handleAppResumed() async {
    if (_disposed) return;
    _isAppPaused = false;
    _pauseGeneration++;
    _cancelBackgroundIdleTimer();
    await _platformBridge.pollSharedText();
    if (_disposed || _storageError != null) return;

    _serviceOp = _serviceOp.then((_) async {
      if (_disposed || _storageError != null) return;
      if (_isAppPaused && _suspendLanDiscoveryInBackground) {
        _scheduleBackgroundIdleSuspend();
        return;
      }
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

      if (snapshot.routePreference != TransferRoutePreference.lanOnly) {
        await _cloudRelay.reconnectIfNeeded();
      }
      if (_isAppPaused && _suspendLanDiscoveryInBackground) {
        _scheduleBackgroundIdleSuspend();
      }
      notifyListeners();
    });
    return _serviceOp;
  }

  Future<void> resetCredentialsAndStart({bool startNetwork = true}) =>
      _runSettingsOp(() async {
        _settings = await _settingsStore.resetCredentials();
        _storageError = null;
        _pairingGeneration++;
        _peers.clear();
        notifyListeners();
        if (startNetwork) {
          await startServices();
        }
      });

  Future<void> startServices() {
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
      await _lanTransfer.start(snapshot, settingsGeneration: snapshotGen);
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

    if (_isAppPaused && _suspendLanDiscoveryInBackground) {
      _scheduleBackgroundIdleSuspend();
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

    _settings = updated;
    if (pairingChanged) {
      _pairingGeneration++;
      _peers.clear();
    }
    notifyListeners();
    if (restartNetwork) {
      await startServices();
    }
  }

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
  }

  void _handleLanPeerExpired(String deviceId) {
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
    if (_settings.autoCopyIncomingText && record.kind == TransferKind.text) {
      try {
        await Clipboard.setData(ClipboardData(text: record.content));
      } catch (_) {
        // Ignore clipboard errors in headless/test environments.
      }
    }
    notifyListeners();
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
  }) {
    final idx = _history.indexWhere((r) => r.id == recordId);
    if (idx < 0) return;
    _history[idx] = _history[idx].copyWith(
      channel: channel,
      deliveryStatus: status,
    );
    notifyListeners();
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

    _activeOutboundSends++;
    try {
      return await _executeSendText(text, target: target);
    } finally {
      _activeOutboundSends--;
      if (_isAppPaused &&
          _suspendLanDiscoveryInBackground &&
          _activeOutboundSends == 0 &&
          _backgroundIdleTimer == null) {
        _scheduleBackgroundIdleSuspend();
      }
    }
  }

  Future<SendResult> _executeSendText(String text, {PeerDevice? target}) async {
    final snapshotSettings = _settings;
    final sendGen = _pairingGeneration;
    final pref = snapshotSettings.routePreference;

    if (target != null) {
      final trusted = snapshotSettings.trustedPeers[target.deviceId];
      if (trusted == null) {
        return SendResult(
          message: '设备 ${target.deviceName} 尚未完成双向配对认证，请在设置页导入其配对邀请码',
        );
      }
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
      return SendResult(
        message: '发送给 ${trusted.displayName} 失败（未收到对端确认），请检查网络连接',
        failedCount: 1,
      );
    }

    final peerSnapshot = _peers.values
        .where((p) => snapshotSettings.trustedPeers.containsKey(p.deviceId))
        .toList(growable: false);
    if (peerSnapshot.isEmpty) {
      return const SendResult(
        message: '未找到已配对的在线设备（请先在设置页双向导入配对邀请码）',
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

    return SendResult(
      message: '发送失败（$failed 台设备均未确认接收），请检查网络状态',
      failedCount: failed,
    );
  }

  Future<(DeliveryStatus, TransportChannel)> _deliverToSinglePeer({
    required AppSettings snapshotSettings,
    required int sendGen,
    required String text,
    required PeerDevice peer,
    required String peerDisplayName,
    required TransferRoutePreference pref,
  }) async {
    // One unified transferId shared across LAN attempt + Cloud fallback + Cloud retries
    // so the peer's InboundTransferGuard guarantees exact-once acceptance & idempotent ACK.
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
      );
      if (lanOk) {
        _updateRecordStatus(
          transferId,
          channel: TransportChannel.lan,
          status: DeliveryStatus.delivered,
        );
        return (DeliveryStatus.delivered, TransportChannel.lan);
      }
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

  Future<SendResult> sendClipboard({PeerDevice? target}) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    if (text.trim().isEmpty) {
      return const SendResult(message: '当前剪贴板为空');
    }
    return sendText(text, target: target);
  }

  @override
  void dispose() {
    _disposed = true;
    _pairingGeneration++;
    _cancelBackgroundIdleTimer();
    unawaited(_sharedTextSub?.cancel());
    if (_ownsPlatformBridge) {
      _platformBridge.dispose();
    }
    unawaited(_lanDiscovery.stop());
    unawaited(_lanTransfer.stop());
    unawaited(_cloudRelay.stop());
    super.dispose();
  }
}
