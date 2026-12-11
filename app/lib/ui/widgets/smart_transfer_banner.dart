import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/config/app_config.dart';
import '../../core/models/models.dart';
import '../../services/router/transfer_router.dart';
import '../theme/fota_theme.dart';

/// Top-level smart notification banner that stays visible for
/// [bannerDuration] (default 10s) of active, non-idle foreground time.
///
/// If the app is backgrounded or the user is idle, the countdown pauses and
/// resets back to [bannerDuration] so the user sees the notification for the
/// full 10s upon returning. When no notification is displayed, zero periodic
/// timers remain active.
class SmartTransferBanner extends StatefulWidget {
  const SmartTransferBanner({
    super.key,
    required this.router,
    required this.onTapEvent,
    this.isIdle,
    this.isAppResumed,
    this.bannerDuration = ProtocolConstants.transferBannerDuration,
    this.tickInterval = ProtocolConstants.presencePollInterval,
  });

  final TransferRouter router;
  final void Function(TransferNotificationEvent event) onTapEvent;
  final Future<bool> Function()? isIdle;
  final bool Function()? isAppResumed;
  final Duration bannerDuration;
  final Duration tickInterval;

  @override
  State<SmartTransferBanner> createState() => _SmartTransferBannerState();
}

class _SmartTransferBannerState extends State<SmartTransferBanner>
    with WidgetsBindingObserver {
  StreamSubscription<TransferNotificationEvent>? _sub;
  Timer? _timer;
  TransferNotificationEvent? _currentEvent;
  int _pendingCount = 0;
  int _remainingSeconds = 0;
  bool _checkingTick = false;
  bool _lifecycleResumed = true;

  int get _initialSeconds =>
      widget.bannerDuration.inSeconds > 0 ? widget.bannerDuration.inSeconds : 1;

  bool get _isResumed =>
      (widget.isAppResumed?.call() ?? true) && _lifecycleResumed;

  @override
  void initState() {
    super.initState();
    final initialState = WidgetsBinding.instance.lifecycleState;
    if (initialState == AppLifecycleState.paused ||
        initialState == AppLifecycleState.hidden ||
        initialState == AppLifecycleState.detached) {
      _lifecycleResumed = false;
    }
    WidgetsBinding.instance.addObserver(this);
    _subscribe(widget.router);
  }

  @override
  void didUpdateWidget(covariant SmartTransferBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.router != widget.router) {
      _sub?.cancel();
      _subscribe(widget.router);
    }
    _syncTimerWithResumedState();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _lifecycleResumed = false;
      _pauseTimerAndReset();
    } else if (state == AppLifecycleState.resumed) {
      _lifecycleResumed = true;
      _syncTimerWithResumedState();
    }
  }

  void _pauseTimerAndReset() {
    _timer?.cancel();
    _timer = null;
    if (mounted &&
        _currentEvent != null &&
        _remainingSeconds != _initialSeconds) {
      setState(() => _remainingSeconds = _initialSeconds);
    }
  }

  void _syncTimerWithResumedState() {
    if (_currentEvent == null) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    if (_isResumed) {
      _ensureTimerRunning();
    } else {
      _pauseTimerAndReset();
    }
  }

  void _subscribe(TransferRouter router) {
    _sub = router.transferNotifications.listen(_onEvent);
  }

  void _onEvent(TransferNotificationEvent event) {
    if (!mounted) return;
    setState(() {
      if (_currentEvent == null) {
        _pendingCount = 1;
      } else {
        _pendingCount += 1;
      }
      _currentEvent = event;
      _remainingSeconds = _initialSeconds;
    });
    if (_isResumed) {
      _ensureTimerRunning();
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  void _ensureTimerRunning() {
    if (_timer != null || !_isResumed || _currentEvent == null) return;
    _timer = Timer.periodic(widget.tickInterval, (_) {
      unawaited(_handleTick());
    });
  }

  Future<void> _handleTick() async {
    if (_checkingTick || !mounted || _currentEvent == null) return;
    if (!_isResumed) {
      _pauseTimerAndReset();
      return;
    }
    _checkingTick = true;
    try {
      bool idle = false;
      try {
        idle = await (widget.isIdle?.call() ?? widget.router.isUserScreenIdle());
      } catch (_) {
        idle = false;
      }
      if (!mounted || _currentEvent == null) return;
      if (!_isResumed) {
        _pauseTimerAndReset();
        return;
      }
      if (idle) {
        if (_remainingSeconds != _initialSeconds) {
          setState(() => _remainingSeconds = _initialSeconds);
        }
        return;
      }
      final next = _remainingSeconds - 1;
      if (next <= 0) {
        _dismiss();
      } else {
        setState(() => _remainingSeconds = next);
      }
    } finally {
      _checkingTick = false;
    }
  }

  void _dismiss() {
    _timer?.cancel();
    _timer = null;
    if (!mounted) return;
    setState(() {
      _currentEvent = null;
      _pendingCount = 0;
      _remainingSeconds = 0;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sub?.cancel();
    _timer?.cancel();
    _timer = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final event = _currentEvent;
    if (event == null) {
      return const SizedBox.shrink();
    }

    final IconData icon;
    final Color accent;
    final Color softBg;
    final String title;
    switch (event.kind) {
      case TransferNotificationKind.received:
        icon = event.transferKind == TransferKind.file
            ? (event.isImage
                ? Icons.image_outlined
                : Icons.insert_drive_file_outlined)
            : Icons.south_west_rounded;
        accent = FotaPalette.success;
        softBg = FotaPalette.successSoft;
        title = '收到来自 ${event.peerName}';
      case TransferNotificationKind.sendCompleted:
        icon = Icons.check_circle_outline_rounded;
        accent = FotaPalette.primary;
        softBg = FotaPalette.primarySoft;
        title = '已发送给 ${event.peerName}';
      case TransferNotificationKind.sendFailed:
        icon = Icons.error_outline_rounded;
        accent = FotaPalette.warning;
        softBg = FotaPalette.warningSoft;
        title = '发送失败 · ${event.peerName}';
    }

    final extraCount = _pendingCount > 1 ? _pendingCount - 1 : 0;

    return SafeArea(
      bottom: false,
      child: Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Material(
              key: const ValueKey('smart_transfer_banner'),
              color: Colors.transparent,
              child: InkWell(
                key: const ValueKey('smart_transfer_banner_tap'),
                borderRadius: BorderRadius.circular(18),
                onTap: () {
                  final tapped = event;
                  _dismiss();
                  widget.onTapEvent(tapped);
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 13,
                    vertical: 11,
                  ),
                  decoration: BoxDecoration(
                    color: FotaPalette.surfaceCard.withValues(alpha: 0.96),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: accent.withValues(alpha: 0.32),
                      width: 1.2,
                    ),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x1F0F172A),
                        blurRadius: 18,
                        offset: Offset(0, 6),
                      ),
                    ],
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: softBg,
                          borderRadius: BorderRadius.circular(11),
                        ),
                        child: Icon(icon, size: 19, color: accent),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w700,
                                      color: FotaPalette.textPrimary,
                                    ),
                                  ),
                                ),
                                if (extraCount > 0) ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    key: const ValueKey(
                                      'smart_transfer_banner_extra',
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: FotaPalette.primarySoft,
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                    child: Text(
                                      '+$extraCount',
                                      style: const TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        color: FotaPalette.primary,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 2),
                            Text(
                              event.preview,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12.5,
                                color: FotaPalette.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: FotaPalette.surfaceMuted,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '${_remainingSeconds}s',
                          key: const ValueKey('smart_transfer_banner_timer'),
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: FotaPalette.textSecondary,
                          ),
                        ),
                      ),
                      IconButton(
                        key: const ValueKey('smart_transfer_banner_close'),
                        tooltip: '关闭提示',
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 28,
                          minHeight: 28,
                        ),
                        onPressed: _dismiss,
                        icon: const Icon(
                          Icons.close_rounded,
                          size: 17,
                          color: FotaPalette.textMuted,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
