import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../core/config/app_config.dart';
import '../../core/crypto/payload_cipher.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../../core/storage/settings_store.dart';
import '../cloud_relay/cloud_relay_service.dart';
import '../discovery/lan_discovery_service.dart';
import '../lan_transfer/lan_transfer_service.dart';
import 'inbound_guard.dart';

/// Unified controller orchestrating LAN direct transfer + Cloud encrypted relay.
class TransferRouter extends ChangeNotifier {
  TransferRouter({
    AppSettings? initialSettings,
    SettingsStore? settingsStore,
    PayloadCipher? cipher,
    bool autoStart = true,
  })  : _settingsStore = settingsStore ?? SecureSettingsStore(),
        _hasExplicitSettings = initialSettings != null,
        _settings = initialSettings ??
            AppSettings(
              deviceId: AppSettings.generateDeviceId(),
              deviceSecret: AppSettings.generateDeviceSecret(),
              deviceName: PlatformAdapter.defaultDeviceName,
              roomId: AppSettings.generateRoomId(),
              pairKey: AppSettings.generatePairKey(),
              relayUrl: '',
            ),
        _cipher = cipher ?? AesGcmPayloadCipher() {
    _inboundGuard = InboundTransferGuard(cipher: _cipher);
    _lanDiscovery = LanDiscoveryService(
      onPeerDiscovered: _handleLanPeerDiscovered,
      onPeerExpired: _handleLanPeerExpired,
    );
    _lanTransfer = LanTransferService(
      cipher: _cipher,
      inboundGuard: _inboundGuard,
      onIncomingTransfer: _handleIncomingTransfer,
    );
    _cloudRelay = CloudRelayService(
      cipher: _cipher,
      inboundGuard: _inboundGuard,
      onPeersUpdated: _handleCloudPeersUpdated,
      onIncomingTransfer: _handleIncomingTransfer,
      onStatusChanged: _handleCloudStatusChanged,
    );

    if (autoStart) {
      unawaited(initialize());
    }
  }

  final SettingsStore _settingsStore;
  final bool _hasExplicitSettings;
  final PayloadCipher _cipher;
  late final InboundTransferGuard _inboundGuard;
  late final LanDiscoveryService _lanDiscovery;
  late final LanTransferService _lanTransfer;
  late final CloudRelayService _cloudRelay;

  AppSettings _settings;
  final Map<String, PeerDevice> _peers = {};
  final List<TransferRecord> _history = [];

  bool _cloudConnected = false;
  String? _statusMessage;
  Future<void> _serviceOp = Future<void>.value();

  AppSettings get settings => _settings;
  List<PeerDevice> get peers => _peers.values.toList(growable: false);
  List<TransferRecord> get history => List.unmodifiable(_history);
  bool get lanReady => _lanTransfer.isRunning;
  bool get cloudConnected => _cloudConnected;
  String? get statusMessage => _statusMessage;

  Future<void> initialize({bool startNetwork = true}) async {
    if (!_hasExplicitSettings) {
      _settings = await _settingsStore.loadOrCreate();
      notifyListeners();
    }
    if (startNetwork) {
      await startServices();
    }
  }

  Future<void> startServices() {
    _serviceOp = _serviceOp.then((_) => _startServicesLocked());
    return _serviceOp;
  }

  Future<void> _startServicesLocked() async {
    final snapshot = _settings;

    if (snapshot.routePreference == TransferRoutePreference.cloudOnly) {
      await _lanDiscovery.stop();
      await _lanTransfer.stop();
      _clearLanPeerStates();
    } else {
      await _lanTransfer.start(snapshot);
      await _lanDiscovery.start(snapshot);
    }

    if (snapshot.routePreference == TransferRoutePreference.lanOnly) {
      await _cloudRelay.stop();
      _cloudConnected = false;
      _statusMessage = null;
      _clearCloudPeerStates();
    } else {
      await _cloudRelay.start(snapshot);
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

  Future<void> updateSettings(AppSettings updated) async {
    _settings = updated;
    _peers.clear();
    _inboundGuard.clear();
    await _settingsStore.save(updated);
    notifyListeners();
    await startServices();
  }

  void clearHistory() {
    _history.clear();
    notifyListeners();
  }

  void _handleLanPeerDiscovered(PeerDevice lanPeer) {
    final existing = _peers[lanPeer.deviceId];
    if (existing == null) {
      _peers[lanPeer.deviceId] = lanPeer;
    } else {
      _peers[lanPeer.deviceId] = existing.copyWith(
        deviceName: lanPeer.deviceName,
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
      final existing = _peers[peer.deviceId];
      if (existing == null) {
        _peers[peer.deviceId] = peer;
      } else {
        _peers[peer.deviceId] = existing.copyWith(
          deviceName: peer.deviceName,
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

  Future<void> _handleIncomingTransfer(TransferRecord record) async {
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

  /// Send text to a specific peer or broadcast to all available peers.
  ///
  /// Snapshots settings and peers before async I/O, preserves original
  /// whitespace, and falls back to cloud per undelivered peer.
  Future<String> sendText(String text, {PeerDevice? target}) async {
    if (text.trim().isEmpty) {
      return '发送内容不能为空';
    }

    final snapshotSettings = _settings;
    final transferId = AppSettings.generateTransferId();
    final pref = snapshotSettings.routePreference;

    if (target != null) {
      return _sendToSinglePeer(
        snapshotSettings,
        text,
        transferId,
        target,
        pref,
      );
    }

    final peerSnapshot = _peers.values.toList(growable: false);
    final deliveredIds = <String>{};
    var lanSentCount = 0;
    var cloudSubmittedCount = 0;

    if (pref != TransferRoutePreference.cloudOnly) {
      for (final peer in peerSnapshot.where((p) => p.isLanReachable)) {
        final ok = await _lanTransfer.sendTextDirect(
          settings: snapshotSettings,
          peer: peer,
          transferId: transferId,
          text: text,
        );
        if (ok) {
          lanSentCount++;
          deliveredIds.add(peer.deviceId);
          _recordSent(
            id: '$transferId-${peer.deviceId}',
            channel: TransportChannel.lan,
            peerName: peer.deviceName,
            content: text,
          );
        }
      }
    }

    if (pref != TransferRoutePreference.lanOnly && _cloudConnected) {
      final remainingCloudPeers = peerSnapshot
          .where((p) => p.cloudOnline && !deliveredIds.contains(p.deviceId))
          .toList(growable: false);

      for (final peer in remainingCloudPeers) {
        final ok = await _cloudRelay.sendTextRelay(
          settings: snapshotSettings,
          transferId: transferId,
          text: text,
          targetDeviceId: peer.deviceId,
        );
        if (ok) {
          cloudSubmittedCount++;
          _recordSent(
            id: '$transferId-${peer.deviceId}-cloud',
            channel: TransportChannel.cloud,
            peerName: peer.deviceName,
            content: text,
          );
        }
      }
    }

    if (lanSentCount > 0 && cloudSubmittedCount > 0) {
      return '已通过局域网直连送达 $lanSentCount 台 + 云端提交 $cloudSubmittedCount 台';
    }
    if (lanSentCount > 0) {
      return '已通过局域网直连送达 $lanSentCount 台设备';
    }
    if (cloudSubmittedCount > 0) {
      return '已通过云端加密中转提交给 $cloudSubmittedCount 台设备';
    }
    return '未找到可用设备（请确认局域网同配对组或已连接云端中转）';
  }

  Future<String> _sendToSinglePeer(
    AppSettings snapshotSettings,
    String text,
    String transferId,
    PeerDevice target,
    TransferRoutePreference pref,
  ) async {
    if (pref != TransferRoutePreference.cloudOnly && target.isLanReachable) {
      final ok = await _lanTransfer.sendTextDirect(
        settings: snapshotSettings,
        peer: target,
        transferId: transferId,
        text: text,
      );
      if (ok) {
        _recordSent(
          id: transferId,
          channel: TransportChannel.lan,
          peerName: target.deviceName,
          content: text,
        );
        return '已通过局域网直连送达 ${target.deviceName}';
      }
    }

    if (pref != TransferRoutePreference.lanOnly && _cloudConnected) {
      final ok = await _cloudRelay.sendTextRelay(
        settings: snapshotSettings,
        transferId: transferId,
        text: text,
        targetDeviceId: target.deviceId,
      );
      if (ok) {
        _recordSent(
          id: transferId,
          channel: TransportChannel.cloud,
          peerName: target.deviceName,
          content: text,
        );
        return '已通过云端加密中转提交给 ${target.deviceName}';
      }
    }

    return '发送给 ${target.deviceName} 失败，请检查网络连接';
  }

  Future<String> sendClipboard({PeerDevice? target}) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    if (text.trim().isEmpty) {
      return '当前剪贴板为空';
    }
    return sendText(text, target: target);
  }

  void _recordSent({
    required String id,
    required TransportChannel channel,
    required String peerName,
    required String content,
  }) {
    _appendHistory(
      TransferRecord(
        id: id,
        direction: TransferDirection.sent,
        kind: TransferKind.text,
        channel: channel,
        peerName: peerName,
        content: content,
        createdAt: DateTime.now(),
      ),
    );
    notifyListeners();
  }

  @override
  void dispose() {
    unawaited(_lanDiscovery.stop());
    unawaited(_lanTransfer.stop());
    unawaited(_cloudRelay.stop());
    super.dispose();
  }
}
