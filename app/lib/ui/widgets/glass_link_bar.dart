import 'dart:ui';

import 'package:material_ui/material_ui.dart';

import '../../core/models/models.dart';
import '../theme/fota_theme.dart';

/// Light frosted-glass connection & live transfer progress bar displayed at the
/// top of [PeerTransferPage].
///
/// Animations strictly follow FakeAsync / power-saving rules:
/// - Repeating shimmer runs ONLY while [linkState.phase] is
///   [PeerLinkPhase.transferring].
/// - Single-shot spring check runs once on transition to
///   [PeerLinkPhase.completed].
/// - Idle, offline, and failed states render static frosted glass with zero
///   active tickers.
class GlassLinkBar extends StatefulWidget {
  const GlassLinkBar({
    super.key,
    required this.selfName,
    required this.peerName,
    required this.selfPlatform,
    required this.peerPlatform,
    required this.linkState,
  });

  final String selfName;
  final String peerName;
  final DevicePlatform selfPlatform;
  final DevicePlatform peerPlatform;
  final PeerLinkState linkState;

  @override
  State<GlassLinkBar> createState() => _GlassLinkBarState();
}

class _GlassLinkBarState extends State<GlassLinkBar>
    with TickerProviderStateMixin {
  late final AnimationController _shimmerController;
  late final AnimationController _completeController;

  @override
  void initState() {
    super.initState();
    _shimmerController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    );
    _completeController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 420),
    );
    _syncAnimations(previousPhase: null);
  }

  @override
  void didUpdateWidget(covariant GlassLinkBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.linkState.phase != widget.linkState.phase) {
      _syncAnimations(previousPhase: oldWidget.linkState.phase);
    }
  }

  void _syncAnimations({required PeerLinkPhase? previousPhase}) {
    final phase = widget.linkState.phase;
    if (phase == PeerLinkPhase.transferring) {
      if (!_shimmerController.isAnimating) {
        _shimmerController.repeat();
      }
      _completeController.stop();
      _completeController.value = 0.0;
    } else {
      if (_shimmerController.isAnimating) {
        _shimmerController.stop();
      }
      _shimmerController.value = 0.0;

      if (phase == PeerLinkPhase.completed &&
          previousPhase != PeerLinkPhase.completed) {
        _completeController.forward(from: 0.0);
      } else if (phase == PeerLinkPhase.completed) {
        _completeController.value = 1.0;
      } else {
        _completeController.stop();
        _completeController.value = 0.0;
      }
    }
  }

  @override
  void dispose() {
    _shimmerController.dispose();
    _completeController.dispose();
    super.dispose();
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

  static String _formatSpeed(int bytesPerSecond) {
    if (bytesPerSecond <= 0) return '';
    if (bytesPerSecond < 1024) return '$bytesPerSecond B/s';
    if (bytesPerSecond < 1024 * 1024) {
      return '${(bytesPerSecond / 1024).toStringAsFixed(1)} KB/s';
    }
    return '${(bytesPerSecond / (1024 * 1024)).toStringAsFixed(1)} MB/s';
  }

  String _channelLabel(TransportChannel? channel) {
    switch (channel) {
      case TransportChannel.lan:
        return '局域网直连';
      case TransportChannel.cloud:
        return '云端加密通道';
      case null:
        return '';
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.linkState;
    final phase = state.phase;
    final clampedProgress = state.progress.clamp(0.0, 1.0);
    final percent = (clampedProgress * 100).round();
    final speedText = _formatSpeed(state.bytesPerSecond);
    final channelText = _channelLabel(state.channel);

    final Color accentColor;
    final Color softGlowColor;
    final String statusText;
    switch (phase) {
      case PeerLinkPhase.idle:
        accentColor = FotaPalette.primary;
        softGlowColor = const Color(0x221677FF);
        statusText = channelText.isNotEmpty
            ? '已连接 · $channelText'
            : '已连接 · 随时可传';
      case PeerLinkPhase.transferring:
        accentColor = FotaPalette.primary;
        softGlowColor = const Color(0x331677FF);
        final filePart = (state.activeFileName?.isNotEmpty ?? false)
            ? '${state.activeFileName} · '
            : '';
        final speedPart = speedText.isNotEmpty ? ' · $speedText' : '';
        statusText = '$filePart$percent%$speedPart';
      case PeerLinkPhase.completed:
        accentColor = FotaPalette.success;
        softGlowColor = const Color(0x2807C160);
        statusText = '传输完成';
      case PeerLinkPhase.failed:
        accentColor = FotaPalette.warning;
        softGlowColor = const Color(0x22F59E0B);
        statusText = '本次传输未完成，可重试';
      case PeerLinkPhase.offline:
        accentColor = FotaPalette.textMuted;
        softGlowColor = const Color(0x1494A3B8);
        statusText = '对方离线 · 发送文字将自动离线暂存';
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 6),
      child: ClipRRect(
        key: const ValueKey('glass_link_bar'),
        borderRadius: BorderRadius.circular(20),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Colors.white.withValues(alpha: 0.78),
                  const Color(0xFFEFF6FF).withValues(alpha: 0.66),
                ],
              ),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: accentColor.withValues(alpha: 0.24),
                width: 1.1,
              ),
              boxShadow: [
                BoxShadow(
                  color: softGlowColor,
                  blurRadius: 16,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    _DevicePill(
                      icon: _platformIcon(widget.selfPlatform),
                      label: '本机',
                      accentColor: FotaPalette.primary,
                      softBg: FotaPalette.primarySoft,
                    ),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        child: _LinkBridge(
                          phase: phase,
                          accentColor: accentColor,
                          shimmerController: _shimmerController,
                          completeController: _completeController,
                        ),
                      ),
                    ),
                    _DevicePill(
                      icon: _platformIcon(widget.peerPlatform),
                      label: widget.peerName,
                      accentColor: phase == PeerLinkPhase.offline
                          ? FotaPalette.textSecondary
                          : accentColor,
                      softBg: phase == PeerLinkPhase.offline
                          ? FotaPalette.surfaceMuted
                          : (phase == PeerLinkPhase.completed
                              ? FotaPalette.successSoft
                              : FotaPalette.primarySoft),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (phase == PeerLinkPhase.transferring) ...[
                  ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: SizedBox(
                      height: 5,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Container(
                            color: FotaPalette.primary.withValues(alpha: 0.14),
                          ),
                          FractionallySizedBox(
                            alignment: Alignment.centerLeft,
                            widthFactor: clampedProgress > 0
                                ? clampedProgress
                                : 0.08,
                            child: AnimatedBuilder(
                              animation: _shimmerController,
                              builder: (context, _) {
                                final shift = _shimmerController.value * 2 - 1;
                                return DecoratedBox(
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: Alignment(shift - 0.8, 0),
                                      end: Alignment(shift + 0.8, 0),
                                      colors: const [
                                        Color(0xFF1677FF),
                                        Color(0xFF60C5FF),
                                        Color(0xFF1677FF),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                ],
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (phase == PeerLinkPhase.completed)
                      ScaleTransition(
                        scale: CurvedAnimation(
                          parent: _completeController,
                          curve: Curves.elasticOut,
                        ),
                        child: const Padding(
                          padding: EdgeInsets.only(right: 5),
                          child: Icon(
                            Icons.check_circle_rounded,
                            size: 15,
                            color: FotaPalette.success,
                          ),
                        ),
                      )
                    else
                      Container(
                        width: 6,
                        height: 6,
                        margin: const EdgeInsets.only(right: 6),
                        decoration: BoxDecoration(
                          color: accentColor,
                          shape: BoxShape.circle,
                        ),
                      ),
                    Flexible(
                      child: Text(
                        statusText,
                        key: const ValueKey('glass_link_status_text'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: phase == PeerLinkPhase.offline
                              ? FotaPalette.textSecondary
                              : accentColor,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DevicePill extends StatelessWidget {
  const _DevicePill({
    required this.icon,
    required this.label,
    required this.accentColor,
    required this.softBg,
  });

  final IconData icon;
  final String label;
  final Color accentColor;
  final Color softBg;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 126),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: softBg.withValues(alpha: 0.85),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: Colors.white.withValues(alpha: 0.9)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: accentColor),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: FotaPalette.textPrimary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _LinkBridge extends StatelessWidget {
  const _LinkBridge({
    required this.phase,
    required this.accentColor,
    required this.shimmerController,
    required this.completeController,
  });

  final PeerLinkPhase phase;
  final Color accentColor;
  final AnimationController shimmerController;
  final AnimationController completeController;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 22,
      child: Stack(
        alignment: Alignment.center,
        children: [
          if (phase == PeerLinkPhase.transferring)
            AnimatedBuilder(
              animation: shimmerController,
              builder: (context, _) {
                final pos = shimmerController.value * 2.4 - 1.2;
                return Container(
                  height: 3,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(999),
                    gradient: LinearGradient(
                      begin: Alignment(pos - 0.6, 0),
                      end: Alignment(pos + 0.6, 0),
                      colors: [
                        FotaPalette.primary.withValues(alpha: 0.16),
                        const Color(0xFF38BDF8),
                        FotaPalette.primary,
                        FotaPalette.primary.withValues(alpha: 0.16),
                      ],
                    ),
                  ),
                );
              },
            )
          else
            Container(
              height: 2,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(999),
                color: accentColor.withValues(
                  alpha: phase == PeerLinkPhase.offline ? 0.25 : 0.35,
                ),
              ),
            ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.92),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: accentColor.withValues(alpha: 0.28),
              ),
            ),
            child: phase == PeerLinkPhase.completed
                ? ScaleTransition(
                    scale: CurvedAnimation(
                      parent: completeController,
                      curve: Curves.elasticOut,
                    ),
                    child: const Icon(
                      Icons.check_rounded,
                      size: 13,
                      color: FotaPalette.success,
                    ),
                  )
                : Text(
                    '⇄',
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.1,
                      fontWeight: FontWeight.w700,
                      color: accentColor,
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}
