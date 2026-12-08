import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'services/router/transfer_router.dart';
import 'ui/pages/history_page.dart';
import 'ui/pages/home_page.dart';
import 'ui/pages/settings_page.dart';
import 'ui/theme/fota_theme.dart';
import 'ui/widgets/pairing_sheet.dart';
import 'ui/widgets/target_device_picker_sheet.dart';

class FotaApp extends StatefulWidget {
  const FotaApp({
    super.key,
    this.router,
    this.showDesktopOptionsOverride,
    this.showAndroidOptionsOverride,
  });

  final TransferRouter? router;
  final bool? showDesktopOptionsOverride;
  final bool? showAndroidOptionsOverride;

  @override
  State<FotaApp> createState() => _FotaAppState();
}

class _FotaAppState extends State<FotaApp> with WidgetsBindingObserver {
  late final TransferRouter _router;
  late final bool _ownsRouter;
  int _selectedIndex = 0;
  bool _targetPickerActive = false;
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  final GlobalKey<ScaffoldMessengerState> _messengerKey =
      GlobalKey<ScaffoldMessengerState>();
  StreamSubscription<String>? _noticeSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ownsRouter = widget.router == null;
    _router = widget.router ?? TransferRouter();
    _router.addListener(_onRouterChanged);
    _noticeSub = _router.notices.listen(_showNotice);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _presentTargetPickerIfNeeded();
    });
  }

  void _showNotice(String message) {
    final messenger = _messengerKey.currentState;
    if (messenger == null || !mounted) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 3),
        ),
      );
  }

  void _onRouterChanged() {
    final hasSharedDraft = _router.pendingSharedDraft != null ||
        _router.pendingSharedFileDraft != null ||
        _router.activeTargetSelection != null;
    if (hasSharedDraft && _selectedIndex != 0 && mounted) {
      setState(() {
        _selectedIndex = 0;
      });
    }
    _presentTargetPickerIfNeeded();
  }

  void _presentTargetPickerIfNeeded() {
    if (!mounted || _targetPickerActive) return;
    if (_router.activeTargetSelection == null) return;
    _targetPickerActive = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        if (!mounted) return;
        final navCtx = _navigatorKey.currentContext;
        final current = _router.activeTargetSelection;
        if (navCtx == null || current == null) {
          return;
        }
        await showTargetDevicePickerSheet(navCtx, _router, current);
      } finally {
        _targetPickerActive = false;
        if (mounted && _router.activeTargetSelection != null) {
          _presentTargetPickerIfNeeded();
        }
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      unawaited(_router.handleAppPaused());
    } else if (state == AppLifecycleState.resumed) {
      unawaited(_router.handleAppResumed());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _router.removeListener(_onRouterChanged);
    _noticeSub?.cancel();
    if (_ownsRouter) {
      _router.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'FOTA 隔空传送',
      debugShowCheckedModeBanner: false,
      navigatorKey: _navigatorKey,
      scaffoldMessengerKey: _messengerKey,
      theme: FotaTheme.light(),
      home: AnimatedBuilder(
        animation: _router,
        builder: (context, _) {
          final pages = [
            HomePage(
              router: _router,
              showDesktopOptionsOverride: widget.showDesktopOptionsOverride,
            ),
            HistoryPage(
              router: _router,
              isAndroidOverride: widget.showAndroidOptionsOverride,
            ),
          ];

          return Scaffold(
            appBar: AppBar(
              title: const Text('FOTA 隔空传送'),
              actions: [
                Builder(
                  builder: (barCtx) => TextButton.icon(
                    style: TextButton.styleFrom(
                      foregroundColor: FotaPalette.primary,
                      backgroundColor: FotaPalette.primarySoft,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      visualDensity: VisualDensity.compact,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                    onPressed: () => showPairingBottomSheet(barCtx, _router),
                    icon: const Icon(Icons.pin_outlined, size: 17),
                    label: const Text(
                      '配对码',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                Builder(
                  builder: (barCtx) => IconButton(
                    key: const ValueKey('appbar_settings_btn'),
                    tooltip: '设置',
                    icon: const Icon(Icons.settings_outlined, size: 21),
                    onPressed: () => showSettingsBottomSheet(
                      barCtx,
                      _router,
                      showDesktopOptionsOverride:
                          widget.showDesktopOptionsOverride,
                      showAndroidOptionsOverride:
                          widget.showAndroidOptionsOverride,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
              ],
            ),
            body: pages[_selectedIndex],
            bottomNavigationBar: Container(
              decoration: const BoxDecoration(
                border: Border(
                  top: BorderSide(color: FotaPalette.borderSubtle),
                ),
              ),
              child: NavigationBar(
                selectedIndex: _selectedIndex,
                onDestinationSelected: (index) {
                  setState(() => _selectedIndex = index);
                },
                destinations: const [
                  NavigationDestination(
                    icon: Icon(Icons.bolt_outlined),
                    selectedIcon: Icon(
                      Icons.bolt_rounded,
                      color: FotaPalette.primary,
                    ),
                    label: '隔空传',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.history_outlined),
                    selectedIcon: Icon(
                      Icons.history_rounded,
                      color: FotaPalette.primary,
                    ),
                    label: '记录',
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
