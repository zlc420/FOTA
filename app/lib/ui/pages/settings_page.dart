import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/config/app_config.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../../core/storage/settings_store.dart';
import '../../services/router/transfer_router.dart';
import '../theme/fota_theme.dart';

Future<void> _applySettingsPatch(
  BuildContext context,
  TransferRouter router,
  AppSettings Function(AppSettings current) updater,
) async {
  try {
    await router.patchSettings(updater);
  } on SettingsStorageException catch (e) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('保存失败：${e.message}')));
  } catch (e) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('保存失败：$e')));
  }
}

/// Shows the modal dialog to rename this device. Shared between HomePage and
/// the settings bottom sheet.
Future<void> showRenameDeviceDialog(
  BuildContext context,
  TransferRouter router,
) async {
  final newName = await showDialog<String>(
    context: context,
    builder: (dialogCtx) => _RenameDeviceDialog(
      initialName: router.settings.deviceName,
    ),
  );

  if (newName == null || !context.mounted) return;
  if (!AppSettings.isValidDisplayName(newName)) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('设备名称不能为空且不超过 64 个字符')),
    );
    return;
  }
  if (newName == router.settings.deviceName) return;
  await _applySettingsPatch(
    context,
    router,
    (current) => current.copyWith(deviceName: newName),
  );
}

class _RenameDeviceDialog extends StatefulWidget {
  const _RenameDeviceDialog({required this.initialName});

  final String initialName;

  @override
  State<_RenameDeviceDialog> createState() => _RenameDeviceDialogState();
}

class _RenameDeviceDialogState extends State<_RenameDeviceDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialName);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text(
        '修改本机名称',
        style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
      ),
      content: TextField(
        key: const ValueKey('rename_device_text_field'),
        controller: _controller,
        autofocus: true,
        maxLength: ProtocolConstants.maxDisplayNameRunes,
        decoration: InputDecoration(
          hintText: '输入本机显示名称',
          counterText: '',
          filled: true,
          fillColor: FotaPalette.surfaceMuted,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        onSubmitted: (v) => Navigator.of(context).pop(v.trim()),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('rename_device_confirm_btn'),
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
          child: const Text('确定'),
        ),
      ],
    );
  }
}

/// Presents the unified preferences bottom sheet triggered from the AppBar
/// settings icon button.
Future<void> showSettingsBottomSheet(
  BuildContext context,
  TransferRouter router, {
  bool? showDesktopOptionsOverride,
  bool? showAndroidOptionsOverride,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (sheetCtx) {
      return Padding(
        padding: EdgeInsets.only(
          left: 20,
          right: 20,
          top: 12,
          bottom: MediaQuery.of(sheetCtx).viewInsets.bottom + 24,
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
                      '设置',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: FotaPalette.textPrimary,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => Navigator.of(sheetCtx).pop(),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              PreferencesSection(
                router: router,
                showDesktopOptionsOverride: showDesktopOptionsOverride,
                showAndroidOptionsOverride: showAndroidOptionsOverride,
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// Preferences panel rendered inside [showSettingsBottomSheet] and
/// [SettingsPage].
///
/// Channel routing (LAN-first, automatic Cloud fallback) and official Cloud
/// service endpoints are managed automatically without user configuration.
class PreferencesSection extends StatefulWidget {
  const PreferencesSection({
    super.key,
    required this.router,
    this.showDesktopOptionsOverride,
    this.showAndroidOptionsOverride,
  });

  final TransferRouter router;
  final bool? showDesktopOptionsOverride;
  final bool? showAndroidOptionsOverride;

  @override
  State<PreferencesSection> createState() => _PreferencesSectionState();
}

class _PreferencesSectionState extends State<PreferencesSection>
    with WidgetsBindingObserver {
  bool _showManualTileSteps = false;
  bool _requestingTile = false;
  bool _autoStartDenied = false;
  bool _notificationGranted = true;
  bool _notificationDenied = false;
  bool _requestingNotification = false;
  bool _batteryOptimizationIgnored = true;
  bool _requestingBatteryOpt = false;
  String _receiveDirLabel = '默认接收目录';
  int _tempCacheBytes = 0;
  bool _clearingCache = false;
  bool _changingDir = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refreshStorageInfo());
    unawaited(_refreshNotificationPermission());
    unawaited(_refreshBatteryOptimizationStatus());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refreshBatteryOptimizationStatus());
      unawaited(_refreshNotificationPermission());
    }
  }

  Future<void> _refreshBatteryOptimizationStatus() async {
    try {
      final ignored = await widget.router.isBatteryOptimizationIgnored();
      if (!mounted) return;
      setState(() {
        _batteryOptimizationIgnored = ignored;
      });
    } catch (_) {}
  }

  Future<void> _handleRequestIgnoreBatteryOptimization() async {
    if (_requestingBatteryOpt) return;
    setState(() => _requestingBatteryOpt = true);
    try {
      await widget.router.requestIgnoreBatteryOptimization();
      await _refreshBatteryOptimizationStatus();
    } finally {
      if (mounted) {
        setState(() => _requestingBatteryOpt = false);
      }
    }
  }

  Future<void> _handleCopyAppVersion() async {
    const versionText = 'FOTA ${ProtocolConstants.appVersionLabel}';
    await Clipboard.setData(const ClipboardData(text: versionText));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(content: Text('已复制版本号：$versionText')),
      );
  }

  Future<void> _refreshNotificationPermission() async {
    try {
      final granted = await widget.router.hasNotificationPermission();
      if (!mounted) return;
      setState(() {
        _notificationGranted = granted;
        if (granted) {
          _notificationDenied = false;
        }
      });
    } catch (_) {}
  }

  Future<void> _handleRequestNotificationPermission() async {
    if (_requestingNotification) return;
    setState(() => _requestingNotification = true);
    try {
      final granted = await widget.router.requestNotificationPermission();
      if (!mounted) return;
      setState(() {
        _notificationGranted = granted;
        _notificationDenied = !granted;
      });
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              granted
                  ? '已开启接收文件通知权限'
                  : '通知权限未授予，请前往系统应用设置中允许 FOTA 发送通知',
            ),
          ),
        );
    } finally {
      if (mounted) {
        setState(() => _requestingNotification = false);
      }
    }
  }

  Future<void> _refreshStorageInfo() async {
    try {
      final results = await Future.wait<Object>([
        widget.router.describeReceiveDirectory(),
        widget.router.getTempCacheBytes(),
      ]);
      if (!mounted) return;
      setState(() {
        _receiveDirLabel = results[0] as String;
        _tempCacheBytes = results[1] as int;
      });
    } catch (_) {}
  }

  Future<void> _handleChangeReceiveDirectory() async {
    if (_changingDir) return;
    setState(() => _changingDir = true);
    try {
      final picked = await widget.router.pickReceiveDirectory();
      if (!mounted || picked == null || picked.trim().isEmpty) return;
      await widget.router.setCustomReceiveDirectory(picked);
      await _refreshStorageInfo();
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('已更新文件存储位置')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('更新存储位置失败：$e')));
    } finally {
      if (mounted) {
        setState(() => _changingDir = false);
      }
    }
  }

  Future<void> _handleResetReceiveDirectory() async {
    if (_changingDir) return;
    setState(() => _changingDir = true);
    try {
      await widget.router.setCustomReceiveDirectory('');
      await _refreshStorageInfo();
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('已恢复默认文件存储位置')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('恢复默认失败：$e')));
    } finally {
      if (mounted) {
        setState(() => _changingDir = false);
      }
    }
  }

  Future<void> _handleClearTempCache() async {
    if (_clearingCache) return;
    setState(() => _clearingCache = true);
    try {
      final freed = await widget.router.clearTempCache();
      await _refreshStorageInfo();
      if (!mounted) return;
      final label = SharedFileAttachment.formatBytes(freed);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('已清理临时缓存 $label（不影响配对设备与已收文件）')),
        );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('清理缓存失败：$e')));
    } finally {
      if (mounted) {
        setState(() => _clearingCache = false);
      }
    }
  }

  Future<void> _handleEditRelayUrl(BuildContext context) async {
    final nextUrl = await showDialog<String>(
      context: context,
      builder: (dialogCtx) => _EditRelayUrlDialog(
        initialUrl: widget.router.settings.relayUrl,
      ),
    );
    if (nextUrl == null || !context.mounted) return;
    final trimmed = nextUrl.trim();
    if (trimmed.isNotEmpty) {
      final check = AppSettings.validateRelayUrl(trimmed);
      if (!check.isValid) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(content: Text(check.error ?? '中转地址格式无效')),
          );
        return;
      }
    }
    if (trimmed == widget.router.settings.relayUrl) return;
    await _applySettingsPatch(
      context,
      widget.router,
      (current) => current.copyWith(relayUrl: trimmed),
    );
  }

  Future<void> _handleAddQuickTile() async {
    if (_requestingTile) return;
    setState(() => _requestingTile = true);
    try {
      final ok = await widget.router.requestAddQuickSettingsTile();
      if (!mounted) return;
      if (ok) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(content: Text('已发起添加到控制中心请求，请在系统弹窗中确认')),
          );
      } else {
        setState(() => _showManualTileSteps = true);
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(content: Text('当前系统暂不支持一键添加，请按下方步骤手动添加')),
          );
      }
    } finally {
      if (mounted) {
        setState(() => _requestingTile = false);
      }
    }
  }

  Future<void> _handleOpenAutoStartSettings() async {
    final ok = await widget.router.openAppAutoStartSettings();
    if (!mounted || ok) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(content: Text('未能打开系统设置，请在系统设置中手动开启自启动')),
      );
  }

  Future<void> _handleToggleAutoStart(
    BuildContext context,
    bool enabled, {
    required bool showAndroid,
  }) async {
    try {
      final ok = await widget.router.setAutoStartOnBoot(enabled);
      if (!mounted) return;
      setState(() {
        _autoStartDenied = enabled && !ok;
      });
      if (enabled && !ok && context.mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(
                showAndroid
                    ? '需要授予通知权限才能开启开机自启动，请在系统弹窗或应用设置中允许通知'
                    : '开启开机自启动失败，请检查系统权限',
              ),
            ),
          );
      }
    } on SettingsStorageException catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('保存失败：${e.message}')));
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('保存失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final router = widget.router;
    return ListenableBuilder(
      listenable: router,
      builder: (context, _) {
        final s = router.settings;
        final storageErr = router.storageError;
        final hasStorageErr = storageErr != null;
        final showDesktop = widget.showDesktopOptionsOverride ??
            (PlatformAdapter.currentPlatform == DevicePlatform.windows);
        final showAndroid = widget.showAndroidOptionsOverride ??
            (!showDesktop &&
                PlatformAdapter.currentPlatform == DevicePlatform.android);
        final cacheMb = (_tempCacheBytes / (1024 * 1024)).toStringAsFixed(2);

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (hasStorageErr) ...[
              FotaSurfaceCard(
                backgroundColor: const Color(0xFFFEF2F2),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      storageErr.message,
                      style: const TextStyle(
                        fontSize: 13,
                        color: Color(0xFFB91C1C),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.tonal(
                          onPressed: () => router.initialize(),
                          child: const Text('重试读取'),
                        ),
                        if (storageErr.kind ==
                            StorageFailureKind.credentialsMissing)
                          OutlinedButton(
                            onPressed: () => router.resetCredentialsAndStart(),
                            child: const Text('重置本机凭据'),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
            ],
            FotaSurfaceCard(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: const Text(
                      '本机名称',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: FotaPalette.textPrimary,
                      ),
                    ),
                    subtitle: Text(
                      s.deviceName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        color: FotaPalette.textSecondary,
                      ),
                    ),
                    trailing: TextButton(
                      onPressed: hasStorageErr
                          ? null
                          : () => showRenameDeviceDialog(context, router),
                      child: const Text('修改'),
                    ),
                  ),
                  const Divider(height: 1, color: FotaPalette.borderSubtle),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: const Text(
                      '剪贴板自动同步',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: FotaPalette.textPrimary,
                      ),
                    ),
                    subtitle: Text(
                      showDesktop
                          ? '复制文字后自动发送到已配对设备'
                          : '复制后切回 FOTA 即自动发送（系统限制）',
                      style: const TextStyle(
                        fontSize: 12,
                        color: FotaPalette.textSecondary,
                      ),
                    ),
                    value: s.clipboardSync,
                    onChanged: hasStorageErr
                        ? null
                        : (v) => _applySettingsPatch(
                              context,
                              router,
                              (current) => current.copyWith(clipboardSync: v),
                            ),
                  ),
                  const Divider(height: 1, color: FotaPalette.borderSubtle),
                  if (showAndroid) ...[
                    Container(
                      key: const ValueKey('settings_notification_perm_card'),
                      margin: const EdgeInsets.only(top: 10, bottom: 4),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: FotaPalette.surfaceMuted,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: FotaPalette.borderSubtle),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const Expanded(
                                child: Text(
                                  '接收文件通知提醒',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                    color: FotaPalette.textPrimary,
                                  ),
                                ),
                              ),
                              if (_notificationGranted)
                                const FotaBadge(
                                  label: '已开启',
                                  foreground: FotaPalette.success,
                                  background: FotaPalette.successSoft,
                                )
                              else
                                FilledButton.tonal(
                                  key: const ValueKey(
                                    'settings_request_notification_btn',
                                  ),
                                  style: FilledButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                    ),
                                  ),
                                  onPressed: _requestingNotification
                                      ? null
                                      : _handleRequestNotificationPermission,
                                  child: _requestingNotification
                                      ? const SizedBox(
                                          width: 14,
                                          height: 14,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                          ),
                                        )
                                      : const Text('开启通知权限'),
                                ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            _notificationGranted
                                ? '已授予通知权限，后台收到文字或文件时会在状态栏提醒（无需开启开机自启动）。'
                                : '未授予通知权限，后台收到文件时无法在状态栏提醒。',
                            style: const TextStyle(
                              fontSize: 12,
                              color: FotaPalette.textSecondary,
                            ),
                          ),
                          if (_notificationDenied && !_notificationGranted) ...[
                            const SizedBox(height: 6),
                            const Text(
                              '通知权限未授予，请前往系统应用设置中允许 FOTA 发送通知',
                              key: ValueKey('settings_notification_denied_hint'),
                              style: TextStyle(
                                fontSize: 12,
                                color: Color(0xFFB91C1C),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const Divider(height: 1, color: FotaPalette.borderSubtle),
                    SwitchListTile(
                      key: const ValueKey('settings_background_keepalive_switch'),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: const Text(
                        '后台保活防离线',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                          color: FotaPalette.textPrimary,
                        ),
                      ),
                      subtitle: const Text(
                        '在通知栏常驻极低耗电待命，防止息屏或切后台后电脑找不到手机',
                        style: TextStyle(
                          fontSize: 12,
                          color: FotaPalette.textSecondary,
                        ),
                      ),
                      value: s.backgroundKeepAlive,
                      onChanged: hasStorageErr
                          ? null
                          : (v) => _applySettingsPatch(
                                context,
                                router,
                                (current) =>
                                    current.copyWith(backgroundKeepAlive: v),
                              ),
                    ),
                    const Divider(height: 1, color: FotaPalette.borderSubtle),
                    ListTile(
                      key: const ValueKey('settings_battery_opt_tile'),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: Row(
                        children: [
                          const Flexible(
                            child: Text(
                              '忽略电池优化',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w500,
                                color: FotaPalette.textPrimary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          FotaBadge(
                            label: _batteryOptimizationIgnored ? '已放行' : '建议开启',
                            foreground: _batteryOptimizationIgnored
                                ? FotaPalette.success
                                : FotaPalette.warning,
                            background: _batteryOptimizationIgnored
                                ? FotaPalette.successSoft
                                : FotaPalette.warningSoft,
                          ),
                        ],
                      ),
                      subtitle: Text(
                        _batteryOptimizationIgnored
                            ? '系统已允许 FOTA 后台低耗电保活运行'
                            : '避免息屏后系统休眠网络导致电脑无法发现手机',
                        style: const TextStyle(
                          fontSize: 12,
                          color: FotaPalette.textSecondary,
                        ),
                      ),
                      trailing: _batteryOptimizationIgnored
                          ? null
                          : FilledButton.tonal(
                              key: const ValueKey(
                                'settings_ignore_battery_opt_btn',
                              ),
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                              ),
                              onPressed: _requestingBatteryOpt
                                  ? null
                                  : _handleRequestIgnoreBatteryOptimization,
                              child: _requestingBatteryOpt
                                  ? const SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Text('去开启'),
                            ),
                    ),
                    const Divider(height: 1, color: FotaPalette.borderSubtle),
                  ],
                  SwitchListTile(
                    key: const ValueKey('settings_auto_start_switch'),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: const Text(
                      '开机自启动',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: FotaPalette.textPrimary,
                      ),
                    ),
                    subtitle: Text(
                      showDesktop
                          ? '开机后静默最小化到系统托盘启动'
                          : (showAndroid
                              ? '手机重启后自动在后台待命接收'
                              : '系统启动时自动运行 FOTA'),
                      style: const TextStyle(
                        fontSize: 12,
                        color: FotaPalette.textSecondary,
                      ),
                    ),
                    value: s.autoStartOnBoot,
                    onChanged: hasStorageErr
                        ? null
                        : (v) => _handleToggleAutoStart(
                              context,
                              v,
                              showAndroid: showAndroid,
                            ),
                  ),
                  if (_autoStartDenied && !s.autoStartOnBoot) ...[
                    Container(
                      key: const ValueKey('settings_autostart_denied_hint'),
                      margin: const EdgeInsets.only(bottom: 10),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: FotaPalette.warningSoft,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        showAndroid
                            ? '需要授予通知权限才能开启开机自启动，请在系统弹窗或应用设置中允许通知'
                            : '开启开机自启动失败，请检查系统权限',
                        style: const TextStyle(
                          fontSize: 12,
                          color: FotaPalette.textPrimary,
                        ),
                      ),
                    ),
                  ],
                  if (showAndroid && s.autoStartOnBoot) ...[
                    Container(
                      margin: const EdgeInsets.only(bottom: 10),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: FotaPalette.surfaceMuted,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: FotaPalette.borderSubtle),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '部分国产机型（小米、华为、OPPO、vivo 等）需在系统「应用启动管理」中允许 FOTA 自启动。',
                            style: TextStyle(
                              fontSize: 12,
                              color: FotaPalette.textSecondary,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: OutlinedButton.icon(
                              key: const ValueKey(
                                'settings_open_autostart_btn',
                              ),
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 6,
                                ),
                              ),
                              onPressed: _handleOpenAutoStartSettings,
                              icon: const Icon(
                                Icons.open_in_new_rounded,
                                size: 15,
                              ),
                              label: const Text('前往应用启动管理'),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (showDesktop) ...[
                    const Divider(height: 1, color: FotaPalette.borderSubtle),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: const Text(
                        '关闭窗口时最小化到系统托盘',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                          color: FotaPalette.textPrimary,
                        ),
                      ),
                      value: s.minimizeToTray,
                      onChanged: hasStorageErr
                          ? null
                          : (v) => _applySettingsPatch(
                                context,
                                router,
                                (current) => current.copyWith(minimizeToTray: v),
                              ),
                    ),
                    const Divider(height: 1, color: FotaPalette.borderSubtle),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: const Text(
                        '启用全局剪贴板快传快捷键 (Ctrl+Alt+S)',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                          color: FotaPalette.textPrimary,
                        ),
                      ),
                      value: s.enableGlobalHotkey,
                      onChanged: hasStorageErr
                          ? null
                          : (v) => _applySettingsPatch(
                                context,
                                router,
                                (current) =>
                                    current.copyWith(enableGlobalHotkey: v),
                              ),
                    ),
                  ],
                ],
              ),
            ),
            if (showAndroid) ...[
              const SizedBox(height: 12),
              FotaSurfaceCard(
                key: const ValueKey('settings_android_qs_tile_card'),
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Row(
                      children: [
                        Icon(
                          Icons.bolt_rounded,
                          size: 18,
                          color: FotaPalette.primary,
                        ),
                        SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '下拉快捷发送开关',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                              color: FotaPalette.textPrimary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      '在任意位置复制文字或文件后，下拉控制中心点一下「FOTA 发剪贴板」即可一键同步。',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: FotaPalette.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 10),
                    FilledButton.tonalIcon(
                      key: const ValueKey('settings_add_qs_tile_btn'),
                      onPressed: _requestingTile ? null : _handleAddQuickTile,
                      icon: const Icon(Icons.add_box_outlined, size: 17),
                      label: const Text('一键添加到控制中心'),
                    ),
                    if (_showManualTileSteps) ...[
                      const SizedBox(height: 10),
                      Container(
                        key: const ValueKey('settings_qs_manual_steps'),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: FotaPalette.surfaceMuted,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: FotaPalette.borderSubtle),
                        ),
                        child: const Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '手动添加步骤',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: FotaPalette.textPrimary,
                              ),
                            ),
                            SizedBox(height: 4),
                            Text(
                              '1. 顶部下滑拉出控制中心 → 点右上角编辑',
                              style: TextStyle(
                                fontSize: 12,
                                color: FotaPalette.textSecondary,
                              ),
                            ),
                            SizedBox(height: 2),
                            Text(
                              '2. 找到并拖入「FOTA 发剪贴板」开关即可',
                              style: TextStyle(
                                fontSize: 12,
                                color: FotaPalette.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
            const SizedBox(height: 12),
            FotaSurfaceCard(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SwitchListTile(
                    key: const ValueKey('settings_auto_copy_file_switch'),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: const Text(
                      '收到图片/文件自动写入剪贴板',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: FotaPalette.textPrimary,
                      ),
                    ),
                    subtitle: const Text(
                      '接收完成后可直接粘贴到其他应用',
                      style: TextStyle(
                        fontSize: 12,
                        color: FotaPalette.textSecondary,
                      ),
                    ),
                    value: s.autoCopyFileToClipboard,
                    onChanged: hasStorageErr
                        ? null
                        : (v) => _applySettingsPatch(
                              context,
                              router,
                              (current) =>
                                  current.copyWith(autoCopyFileToClipboard: v),
                            ),
                  ),
                  const Divider(height: 1, color: FotaPalette.borderSubtle),
                  ListTile(
                    key: const ValueKey('settings_relay_url_tile'),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: Row(
                      children: [
                        const Flexible(
                          child: Text(
                            'NAS / 云端中转地址',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w500,
                              color: FotaPalette.textPrimary,
                            ),
                          ),
                        ),
                        if (s.relayUrl.trim() ==
                            ProtocolConstants.officialRelayUrl) ...[
                          const SizedBox(width: 6),
                          const FotaBadge(
                            label: '官方默认',
                            foreground: FotaPalette.primary,
                            background: FotaPalette.primarySoft,
                          ),
                        ],
                      ],
                    ),
                    subtitle: Text(
                      s.relayUrl.trim().isEmpty
                          ? '未配置（仅局域网直连）'
                          : s.relayUrl.trim() ==
                                  ProtocolConstants.officialRelayUrl
                              ? '${s.relayUrl.trim()} (官方默认)'
                              : s.relayUrl.trim(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        color: FotaPalette.textSecondary,
                      ),
                    ),
                    trailing: TextButton(
                      key: const ValueKey('settings_edit_relay_btn'),
                      onPressed: hasStorageErr
                          ? null
                          : () => _handleEditRelayUrl(context),
                      child: const Text('设置'),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            FotaSurfaceCard(
              key: const ValueKey('settings_receive_dir_card'),
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Row(
                    children: [
                      Icon(
                        Icons.folder_outlined,
                        size: 18,
                        color: FotaPalette.primary,
                      ),
                      SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '文件存储位置',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: FotaPalette.textPrimary,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '当前：$_receiveDirLabel',
                    key: const ValueKey('settings_receive_dir_text'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: FotaPalette.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.tonal(
                        key: const ValueKey('settings_change_dir_btn'),
                        onPressed: (hasStorageErr || _changingDir)
                            ? null
                            : _handleChangeReceiveDirectory,
                        child: const Text('更改'),
                      ),
                      if (s.customReceiveDirectory.trim().isNotEmpty)
                        OutlinedButton(
                          key: const ValueKey('settings_reset_dir_btn'),
                          onPressed: (hasStorageErr || _changingDir)
                              ? null
                              : _handleResetReceiveDirectory,
                          child: const Text('恢复默认'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            FotaSurfaceCard(
              key: const ValueKey('settings_temp_cache_card'),
              padding: const EdgeInsets.all(14),
              child: Row(
                children: [
                  const Icon(
                    Icons.cleaning_services_outlined,
                    size: 18,
                    color: FotaPalette.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '临时缓存管理',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: FotaPalette.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '当前占用：$cacheMb MB（清理不影响配对与已收文件）',
                          key: const ValueKey('settings_temp_cache_text'),
                          style: const TextStyle(
                            fontSize: 12,
                            color: FotaPalette.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    key: const ValueKey('settings_clear_cache_btn'),
                    onPressed: _clearingCache ? null : _handleClearTempCache,
                    child: const Text('一键清理'),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            Center(
              child: InkWell(
                key: const ValueKey('settings_app_version'),
                borderRadius: BorderRadius.circular(8),
                onTap: _handleCopyAppVersion,
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  child: Text(
                    'FOTA ${ProtocolConstants.appVersionLabel}',
                    style: TextStyle(
                      fontSize: 12,
                      color: FotaPalette.textMuted,
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _EditRelayUrlDialog extends StatefulWidget {
  const _EditRelayUrlDialog({required this.initialUrl});

  final String initialUrl;

  @override
  State<_EditRelayUrlDialog> createState() => _EditRelayUrlDialogState();
}

class _EditRelayUrlDialogState extends State<_EditRelayUrlDialog> {
  late final TextEditingController _controller;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialUrl);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final trimmed = _controller.text.trim();
    if (trimmed.isNotEmpty) {
      final check = AppSettings.validateRelayUrl(trimmed);
      if (!check.isValid) {
        setState(() => _errorText = check.error ?? '地址无效，请使用 wss://');
        return;
      }
    }
    Navigator.of(context).pop(trimmed);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text(
        'NAS / 云端中转地址',
        style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            '用于跨网传输、邮箱账号配对与离线消息暂存。请填写 wss:// 地址（留空则仅使用局域网）。',
            style: TextStyle(fontSize: 12.5, color: FotaPalette.textSecondary),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey('relay_url_text_field'),
            controller: _controller,
            autofocus: true,
            keyboardType: TextInputType.url,
            decoration: InputDecoration(
              hintText: 'wss://relay.example.com/ws',
              errorText: _errorText,
              filled: true,
              fillColor: FotaPalette.surfaceMuted,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      actions: [
        TextButton(
          key: const ValueKey('relay_url_restore_official_btn'),
          onPressed: () {
            setState(() {
              _controller.text = ProtocolConstants.officialRelayUrl;
              _errorText = null;
            });
          },
          child: const Text('恢复官方默认'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('relay_url_confirm_btn'),
          onPressed: _submit,
          child: const Text('保存'),
        ),
      ],
    );
  }
}

/// Standalone wrapper kept for widget test convenience; in the main app,
/// preferences are opened via [showSettingsBottomSheet].
class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.router,
    this.showDesktopOptionsOverride,
    this.showAndroidOptionsOverride,
  });

  final TransferRouter router;
  final bool? showDesktopOptionsOverride;
  final bool? showAndroidOptionsOverride;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        PreferencesSection(
          router: router,
          showDesktopOptionsOverride: showDesktopOptionsOverride,
          showAndroidOptionsOverride: showAndroidOptionsOverride,
        ),
      ],
    );
  }
}
