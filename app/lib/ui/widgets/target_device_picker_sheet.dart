import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/models/models.dart';
import '../../services/router/transfer_router.dart';
import '../theme/fota_theme.dart';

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

  void _closeAndResolve({
    PeerDevice? target,
    bool broadcastAll = false,
    bool cancelToDraft = false,
  }) {
    if (_closing) return;
    _closing = true;
    unawaited(
      widget.router.resolveTargetSelection(
        widget.selection.id,
        target: target,
        broadcastAll: broadcastAll,
        cancelToDraft: cancelToDraft,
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

        final onlinePeers = widget.router.onlineTrustedPeers;
        final trustedMap = widget.router.settings.trustedPeers;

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
                const SizedBox(height: 16),
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        '选择接收设备',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          color: FotaPalette.textPrimary,
                        ),
                      ),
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
                if (onlinePeers.isEmpty)
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: FotaPalette.surfaceMuted,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: const Text(
                      '当前没有在线的已配对设备，可点击下方按钮保留到待发区。',
                      style: TextStyle(
                        fontSize: 13,
                        color: FotaPalette.textSecondary,
                      ),
                    ),
                  )
                else
                  for (var i = 0; i < onlinePeers.length; i++) ...[
                    if (i > 0) const SizedBox(height: 8),
                    Builder(
                      builder: (_) {
                        final peer = onlinePeers[i];
                        final displayName =
                            trustedMap[peer.deviceId]?.displayName ??
                                peer.deviceName;
                        final channelLabel = peer.isLanReachable
                            ? '局域网直连在线'
                            : '云端在线';
                        return InkWell(
                          key: ValueKey('target_peer_${peer.deviceId}'),
                          borderRadius: BorderRadius.circular(14),
                          onTap: () => _closeAndResolve(target: peer),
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
                                    color: FotaPalette.primarySoft,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Icon(
                                    _platformIcon(peer.platform),
                                    size: 19,
                                    color: FotaPalette.primary,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        displayName,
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
                if (onlinePeers.length >= 2) ...[
                  const SizedBox(height: 12),
                  FilledButton.tonalIcon(
                    key: const ValueKey('target_peer_send_all'),
                    onPressed: () => _closeAndResolve(broadcastAll: true),
                    icon: const Icon(Icons.done_all_rounded, size: 18),
                    label: Text('全部发送 (${onlinePeers.length} 台设备)'),
                  ),
                ],
                const SizedBox(height: 8),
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
