import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'services/router/transfer_router.dart';
import 'ui/pages/history_page.dart';
import 'ui/pages/home_page.dart';
import 'ui/theme/fota_theme.dart';
import 'ui/widgets/pairing_sheet.dart';
import 'ui/widgets/target_device_picker_sheet.dart';

class FotaApp extends StatefulWidget {
  const FotaApp({super.key, this.router});

  final TransferRouter? router;

  @override
  State<FotaApp> createState() => _FotaAppState();
}

class _FotaAppState extends State<FotaApp> with WidgetsBindingObserver {
  late final TransferRouter _router;
  late final bool _ownsRouter;
  int _selectedIndex = 0;
  int? _showingTargetSelectionId;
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
    if (!mounted) return;
    final pending = _router.activeTargetSelection;
    if (pending == null || _showingTargetSelectionId == pending.id) {
      return;
    }
    _showingTargetSelectionId = pending.id;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final navCtx = _navigatorKey.currentContext;
      final current = _router.activeTargetSelection;
      if (navCtx == null || current == null || current.id != pending.id) {
        _showingTargetSelectionId = null;
        return;
      }
      try {
        await showTargetDevicePickerSheet(navCtx, _router, current);
      } finally {
        _showingTargetSelectionId = null;
        if (mounted && _router.activeTargetSelection != null) {
          _presentTargetPickerIfNeeded();
        }
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _router.handleAppResumed();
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
            HomePage(router: _router),
            HistoryPage(router: _router),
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
                IconButton(
                  tooltip: '刷新连接',
                  icon: const Icon(Icons.refresh_rounded, size: 20),
                  onPressed: () => _router.startServices(),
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
