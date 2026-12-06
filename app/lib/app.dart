import 'package:material_ui/material_ui.dart';

import 'services/router/transfer_router.dart';
import 'ui/pages/history_page.dart';
import 'ui/pages/home_page.dart';
import 'ui/pages/settings_page.dart';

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

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ownsRouter = widget.router == null;
    _router = widget.router ?? TransferRouter();
    _router.addListener(_onRouterChanged);
  }

  void _onRouterChanged() {
    final hasSharedDraft = _router.pendingSharedDraft != null ||
        _router.pendingSharedFileDraft != null;
    if (hasSharedDraft && _selectedIndex != 0 && mounted) {
      setState(() {
        _selectedIndex = 0;
      });
    }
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
      theme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: const Color(0xFF1A73E8),
      ),
      home: AnimatedBuilder(
        animation: _router,
        builder: (context, _) {
          final pages = [
            HomePage(router: _router),
            HistoryPage(router: _router),
            SettingsPage(router: _router),
          ];

          return Scaffold(
            appBar: AppBar(
              title: const Text('FOTA 隔空传送'),
              actions: [
                IconButton(
                  tooltip: '重新连接通道',
                  icon: const Icon(Icons.refresh),
                  onPressed: () => _router.startServices(),
                ),
              ],
            ),
            body: pages[_selectedIndex],
            bottomNavigationBar: NavigationBar(
              selectedIndex: _selectedIndex,
              onDestinationSelected: (index) {
                setState(() => _selectedIndex = index);
              },
              destinations: const [
                NavigationDestination(
                  icon: Icon(Icons.bolt_outlined),
                  selectedIcon: Icon(Icons.bolt),
                  label: '隔空传',
                ),
                NavigationDestination(
                  icon: Icon(Icons.history_outlined),
                  selectedIcon: Icon(Icons.history),
                  label: '记录',
                ),
                NavigationDestination(
                  icon: Icon(Icons.settings_outlined),
                  selectedIcon: Icon(Icons.settings),
                  label: '设置',
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
