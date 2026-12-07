import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/config/app_config.dart';
import '../../core/models/models.dart';
import '../../services/router/transfer_router.dart';
import '../theme/fota_theme.dart';
import 'pairing_sheet.dart';

Future<void> showTargetDevicePickerSheet(
  BuildContext context,
  TransferRouter router,
  PendingTargetSelection selection,
) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (sheetCtx) => _TargetDevicePickerSheetBody(
      router: router,
      selection: selection,
    ),
  );
  // If dismissed via scrim tap or system back without choosing an option,
  // retain the payload safely in the draft composer.
  if (router.activeTargetSelection?.id == selection.id) {
    unawaited(
      router.resolveTargetSelection(selection.id, cancelToDraft: true),
    );
  }
}

class _TargetDevicePickerSheetBody extends StatefulWidget {
  const _TargetDevicePickerSheetBody({
    required this.router,
    required this.selection,
  });

  final TransferRouter router;
  final PendingTargetSelection selection;

  @override
  State<_TargetDevicePickerSheetBody> createState() =>
      _TargetDevicePickerSheetBodyState();
}

class _TargetDevicePickerSheetBodyState
    extends State<_TargetDevicePickerSheetBody> {
  bool _closing = false;
  bool _probing = false;
  bool _showInlinePairing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          widget.router.settings.trustedPeers.isNotEmpty &&
          widget.router.onlineTrustedPeers.length <
              widget.router.settings.trustedPeers.length) {
        unawaited(_probePeers(silent: true));
      }
    });
  }

  IconData _platformIcon(DevicePlatform platform) {
    switch (platform) {
      case DevicePlatform.android:
        return Icons.phone_android_rounded;
      case DevicePlatform.windows:
        return Icons.desktop_windows_rounded;
      case DevicePlatform.ios:
        return Icons.phone_iphone_rounded;
      case DevicePlatform.macos:
        return Icons.laptop_mac_rounded;
      case DevicePlatform.other:
        return Icons.devices_rounded;
    }
  }

  Future<void> _probePeers({
    bool silent = false,
    TrustedPeer? tappedOfflinePeer,
  }) async {
    if (_probing || _closing) return;
    setState(() => _probing = true);
    try {
      await widget.router.probeTrustedPeers();
      if (!mounted || silent) return;
      if (tappedOfflinePeer != null) {
        final nowOnline = widget.router.onlineTrustedPeers
            .any((p) => p.deviceId == tappedOfflinePeer.deviceId);
        if (!nowOnline) {
          setState(() => _showInlinePairing = true);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                '「${tappedOfflinePeer.displayName}」暂未在线，请确认对方已打开 FOTA 或直接在下方配对',
              ),
            ),
          );
        }
      }
    } finally {
      if (mounted) {
        setState(() => _probing = false);
      }
    }
  }

  void _closeAndResolve({
    PeerDevice? target,
    bool broadcastAll = false,
    bool cancelToDraft = false,
    int? confirmedGeneration,
  }) {
    if (_closing) return;
    if (!cancelToDraft &&
        (broadcastAll || target != null) &&
        confirmedGeneration != null &&
        confirmedGeneration != widget.router.pairingGeneration) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('设备配对状态已更新，请重新点选接收设备')),
      );
      return;
    }
    _closing = true;
    unawaited(
      widget.router.resolveTargetSelection(
        widget.selection.id,
        target: target,
        broadcastAll: broadcastAll,
        cancelToDraft: cancelToDraft,
        confirmedGeneration: confirmedGeneration,
      ),
    );
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.router,
      builder: (ctx, _) {
        if (!_closing &&
            widget.router.activeTargetSelection?.id != widget.selection.id) {
          _closing = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && Navigator.of(context).canPop()) {
              Navigator.of(context).pop();
            }
          });
        }

        final renderedGen = widget.router.pairingGeneration;
        final trustedMap = widget.router.settings.trustedPeers;
        final trustedList = trustedMap.values.toList(growable: false);
        final livePeerMap = <String, PeerDevice>{
          for (final p in widget.router.peers) p.deviceId: p,
        };

        final onlineEntries = <(TrustedPeer, PeerDevice)>[];
        final offlineList = <TrustedPeer>[];
        for (final trusted in trustedList) {
          final live = livePeerMap[trusted.deviceId];
          if (live != null && (live.isLanReachable || live.cloudOnline)) {
            onlineEntries.add((trusted, live));
          } else {
            offlineList.add(trusted);
          }
        }

        final shouldShowPairing = onlineEntries.isEmpty || _showInlinePairing;
        final String pairingTitle;
        if (trustedList.isEmpty) {
          pairingTitle = '尚未配对接收设备 · 直接在此配对';
        } else if (onlineEntries.isEmpty) {
          pairingTitle = '已配对设备暂不在线 · 可直接在此配对';
        } else {
          pairingTitle = '连接其他设备';
        }

        return Padding(
          padding: EdgeInsets.only(
            left: 20,
            right: 20,
            top: 12,
            bottom: MediaQuery.of(ctx).viewInsets.bottom + 24,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: FotaPalette.borderSubtle,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        '选择接收设备',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          color: FotaPalette.textPrimary,
                        ),
                      ),
                    ),
                    if (trustedList.isNotEmpty)
                      IconButton(
                        key: const ValueKey('target_picker_refresh_btn'),
                        tooltip: '刷新设备在线状态',
                        visualDensity: VisualDensity.compact,
                        onPressed: _probing ? null : () => _probePeers(),
                        icon: const Icon(Icons.refresh_rounded, size: 19),
                      ),
                    IconButton(
                      tooltip: '取消',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _closeAndResolve(cancelToDraft: true),
                      icon: const Icon(Icons.close_rounded, size: 20),
                    ),
                  ],
                ),
                Text(
                  widget.selection.summaryLabel,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    color: FotaPalette.textSecondary,
                  ),
                ),
                const SizedBox(height: 14),

                // 1. All Paired Devices (Online first, Offline second):
                for (var i = 0; i < onlineEntries.length; i++) ...[
                  if (i > 0) const SizedBox(height: 8),
                  Builder(
                    builder: (_) {
                      final (trusted, peer) = onlineEntries[i];
                      final channelLabel = peer.isLanReachable
                          ? '局域网直连在线 · 点击发送'
                          : '云端在线 · 点击发送';
                      return InkWell(
                        key: ValueKey('target_peer_${trusted.deviceId}'),
                        borderRadius: BorderRadius.circular(14),
                        onTap: () => _closeAndResolve(
                          target: peer,
                          confirmedGeneration: renderedGen,
                        ),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          decoration: BoxDecoration(
                            color: FotaPalette.surfaceMuted,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                              color: FotaPalette.borderSubtle,
                            ),
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 36,
                                height: 36,
                                decoration: BoxDecoration(
                                  color: FotaPalette.successSoft,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Icon(
                                  _platformIcon(peer.platform),
                                  size: 19,
                                  color: FotaPalette.success,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      trusted.displayName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w600,
                                        color: FotaPalette.textPrimary,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      channelLabel,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        color: FotaPalette.success,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const Icon(
                                Icons.send_rounded,
                                size: 18,
                                color: FotaPalette.primary,
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ],

                if (onlineEntries.length >= 2) ...[
                  const SizedBox(height: 10),
                  FilledButton.tonalIcon(
                    key: const ValueKey('target_peer_send_all'),
                    onPressed: () => _closeAndResolve(
                      broadcastAll: true,
                      confirmedGeneration: renderedGen,
                    ),
                    icon: const Icon(Icons.done_all_rounded, size: 18),
                    label: Text(
                      '全部发送 (${onlineEntries.length} 台在线设备)',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],

                for (var i = 0; i < offlineList.length; i++) ...[
                  if (i > 0 || onlineEntries.isNotEmpty)
                    const SizedBox(height: 8),
                  Builder(
                    builder: (_) {
                      final offlinePeer = offlineList[i];
                      return InkWell(
                        key: ValueKey(
                          'target_peer_offline_${offlinePeer.deviceId}',
                        ),
                        borderRadius: BorderRadius.circular(14),
                        onTap: _probing
                            ? null
                            : () => _probePeers(tappedOfflinePeer: offlinePeer),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          decoration: BoxDecoration(
                            color: FotaPalette.surfaceMuted,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                              color: FotaPalette.borderSubtle,
                            ),
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 36,
                                height: 36,
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Icon(
                                  _platformIcon(offlinePeer.platform),
                                  size: 19,
                                  color: FotaPalette.textMuted,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      offlinePeer.displayName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w600,
                                        color: FotaPalette.textSecondary,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    const Text(
                                      '离线 · 点击重新检测在线状态',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: FotaPalette.textMuted,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const Icon(
                                Icons.sync_rounded,
                                size: 18,
                                color: FotaPalette.textMuted,
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ],

                // 2. Inline Pairing Window (auto-open when 0 online, or manually toggled):
                if (shouldShowPairing) ...[
                  if (trustedList.isNotEmpty) const SizedBox(height: 14),
                  Container(
                    key: const ValueKey('target_picker_inline_pairing'),
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: FotaPalette.borderSubtle),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                pairingTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w700,
                                  color: FotaPalette.textPrimary,
                                ),
                              ),
                            ),
                            if (onlineEntries.isNotEmpty)
                              TextButton(
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                ),
                                onPressed: () =>
                                    setState(() => _showInlinePairing = false),
                                child: const Text('收起'),
                              ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        QuickPairingBox(
                          router: widget.router,
                          keyPrefix: 'picker_pair',
                          onPairedSuccess: () {
                            if (mounted) {
                              setState(() => _showInlinePairing = false);
                            }
                          },
                        ),
                      ],
                    ),
                  ),
                ] else ...[
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.center,
                    child: TextButton.icon(
                      key: const ValueKey('target_picker_toggle_pair'),
                      onPressed: () =>
                          setState(() => _showInlinePairing = true),
                      icon: const Icon(Icons.add_link_rounded, size: 17),
                      label: const Text('连接新设备 / 重新配对'),
                    ),
                  ),
                ],

                const SizedBox(height: 6),
                TextButton(
                  key: const ValueKey('target_peer_cancel'),
                  onPressed: () => _closeAndResolve(cancelToDraft: true),
                  child: const Text('暂不发送（保留在待发区）'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
