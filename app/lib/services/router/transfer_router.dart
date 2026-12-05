import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../core/config/app_config.dart';
import '../../core/crypto/payload_cipher.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../cloud_relay/cloud_relay_service.dart';
import '../discovery/lan_discovery_service.dart';
import '../lan_transfer/lan_transfer_service.dart';

/// Unified controller orchestrating LAN direct transfer + Cloud encrypted relay.
class TransferRouter extends ChangeNotifier {
  TransferRouter({
    AppSettings? initialSettings,
    PayloadCipher? cipher,
    bool autoStart = true,
  })  : _settings = initialSettings ??
            AppSettings(
              deviceId: AppSettings.generateDeviceId(),
              deviceName: PlatformAdapter.defaultDeviceName,
              roomId: 'fota-home',
              pairKey: 'fota-2026',
              relayUrl: 'ws://127.0.0.1:8080/ws',
            ),
        _cipher = cipher ?? const PairKeyCipher() {
    _lanDiscovery = LanDiscoveryService(
      onPeerDiscovered: _handleLanPeerDiscovered,
      onPeerExpired: _handleLanPeerExpired,
    );
    _lanTransfer = LanTransferService(
      cipher: _cipher,
      onIncomingTransfer: _handleIncomingTransfer,
    );
    _cloudRelay = CloudRelayService(
      cipher: _cipher,
      onPeersUpdated: _handleCloudPeersUpdated,
      onIncomingTransfer: _handleIncomingTransfer,
      onStatusChanged: _handleCloudStatusChanged,
    );

    if (autoStart) {
      startServices();
    }
  }

  AppSettings _settings;
  final PayloadCipher _cipher;

  late final LanDiscoveryService _lanDiscovery;
  late final LanTransferService _lanTransfer;
  late final CloudRelayService _cloudRelay;

  final Map<String, PeerDevice> _peers = {};
  final List<TransferRecord> _history = [];

  bool _cloudConnected = false;
  String? _statusMessage;

  AppSettings get settings => _settings;
  List<PeerDevice> get peers => _peers.values.toList(growable: false);
  List<TransferRecord> get history => List.unmodifiable(_history);
  bool get lanReady => _lanTransfer.isRunning;
  bool get cloudConnected => _cloudConnected;
  String? get statusMessage => _statusMessage;

  Future<void> startServices() async {
    await _lanTransfer.start(_settings);
    await _lanDiscovery.start(_settings);
    if (_settings.routePreference != TransferRoutePreference.lanOnly) {
      await _cloudRelay.start(_settings);
    } else {
      await _cloudRelay.stop();
      _cloudConnected = false;
    }
    notifyListeners();
  }

  Future<void> updateSettings(AppSettings updated) async {
    _settings = updated;
    _peers.clear();
    notifyListeners();
    await startServices();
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
    _history.insert(0, record);
    if (_settings.autoCopyIncomingText && record.kind == TransferKind.text) {
      try {
        await Clipboard.setData(ClipboardData(text: record.content));
      } catch (_) {
        // Ignore clipboard errors in headless/test environments.
      }
    }
    notifyListeners();
  }

  /// Send text to a specific peer or broadcast to all available peers.
  ///
  /// Under [TransferRoutePreference.auto], prefers direct LAN transfer and
  /// automatically falls back to encrypted cloud relay when LAN is unreachable.
  Future<String> sendText(String text, {PeerDevice? target}) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      return '发送内容不能为空';
    }

    final transferId = 'tx-${DateTime.now().millisecondsSinceEpoch}';
    final pref = _settings.routePreference;

    if (target != null) {
      return _sendToSinglePeer(trimmed, transferId, target, pref);
    }

    // Broadcast mode: try LAN direct to LAN-reachable peers, and cloud relay for others.
    var lanSentCount = 0;
    if (pref != TransferRoutePreference.cloudOnly) {
      for (final peer in _peers.values.where((p) => p.isLanReachable)) {
        final ok = await _lanTransfer.sendTextDirect(
          settings: _settings,
          peer: peer,
          transferId: transferId,
          text: trimmed,
        );
        if (ok) {
          lanSentCount++;
          _recordSent(
            id: '$transferId-${peer.deviceId}',
            channel: TransportChannel.lan,
            peerName: peer.deviceName,
            content: trimmed,
          );
        }
      }
    }

    var cloudSent = false;
    final needCloud = pref == TransferRoutePreference.cloudOnly ||
        (pref == TransferRoutePreference.auto &&
            (lanSentCount == 0 ||
                _peers.values.any((p) => !p.isLanReachable && p.cloudOnline)));

    if (needCloud && _cloudConnected) {
      cloudSent = _cloudRelay.sendTextRelay(
        settings: _settings,
        transferId: transferId,
        text: trimmed,
      );
      if (cloudSent) {
        _recordSent(
          id: '$transferId-cloud',
          channel: TransportChannel.cloud,
          peerName: '配对组 (${_settings.roomId})',
          content: trimmed,
        );
      }
    }

    if (lanSentCount > 0 && cloudSent) {
      return '已通过局域网直连（$lanSentCount 台）+ 云端中转发送';
    }
    if (lanSentCount > 0) {
      return '已通过局域网直连发送给 $lanSentCount 台设备';
    }
    if (cloudSent) {
      return '已通过云端加密中转发送';
    }
    return '未找到可用设备（请确认局域网同配对组或已连接云端中转）';
  }

  Future<String> _sendToSinglePeer(
    String text,
    String transferId,
    PeerDevice target,
    TransferRoutePreference pref,
  ) async {
    if (pref != TransferRoutePreference.cloudOnly && target.isLanReachable) {
      final ok = await _lanTransfer.sendTextDirect(
        settings: _settings,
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
        return '已通过局域网直连发送给 ${target.deviceName}';
      }
    }

    if (pref != TransferRoutePreference.lanOnly && _cloudConnected) {
      final ok = _cloudRelay.sendTextRelay(
        settings: _settings,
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
        return '已通过云端加密中转发送给 ${target.deviceName}';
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
    _history.insert(
      0,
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
    _lanDiscovery.stop();
    _lanTransfer.stop();
    _cloudRelay.stop();
    super.dispose();
  }
}
