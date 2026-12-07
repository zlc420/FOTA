import 'package:material_ui/material_ui.dart';

import '../../core/config/app_config.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../../core/storage/settings_store.dart';
import '../../services/router/transfer_router.dart';
import '../theme/fota_theme.dart';

/// Minimal inline preferences card merged directly into the main transfer page.
///
/// Channel routing (LAN-first, automatic Cloud fallback) and official Cloud
/// service endpoints are managed automatically without user configuration.
class PreferencesSection extends StatelessWidget {
  const PreferencesSection({
    super.key,
    required this.router,
    this.showDesktopOptionsOverride,
  });

  final TransferRouter router;
  final bool? showDesktopOptionsOverride;

  Future<void> _applyPatch(
    BuildContext context,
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

  Future<void> _showRenameDialog(BuildContext context) async {
    final controller = TextEditingController(text: router.settings.deviceName);
    final newName = await showDialog<String>(
      context: context,
      builder: (dialogCtx) {
        return AlertDialog(
          title: const Text(
            '修改本机名称',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
          ),
          content: TextField(
            controller: controller,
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
            onSubmitted: (v) => Navigator.of(dialogCtx).pop(v.trim()),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.of(dialogCtx).pop(controller.text.trim()),
              child: const Text('确定'),
            ),
          ],
        );
      },
    );
    controller.dispose();

    if (newName == null || !context.mounted) return;
    if (!AppSettings.isValidDisplayName(newName)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('设备名称不能为空且不超过 64 个字符')),
      );
      return;
    }
    if (newName == router.settings.deviceName) return;
    await _applyPatch(
      context,
      (current) => current.copyWith(deviceName: newName),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: router,
      builder: (context, _) {
        final s = router.settings;
        final storageErr = router.storageError;
        final hasStorageErr = storageErr != null;
        final showDesktop = showDesktopOptionsOverride ??
            (PlatformAdapter.currentPlatform == DevicePlatform.windows);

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
                      onPressed:
                          hasStorageErr ? null : () => _showRenameDialog(context),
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
                        : (v) => _applyPatch(
                              context,
                              (current) => current.copyWith(clipboardSync: v),
                            ),
                  ),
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
                          : (v) => _applyPatch(
                                context,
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
                          : (v) => _applyPatch(
                                context,
                                (current) =>
                                    current.copyWith(enableGlobalHotkey: v),
                              ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Standalone wrapper kept for widget test convenience; in the main app,
/// [PreferencesSection] is integrated directly into [HomePage].
class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.router,
    this.showDesktopOptionsOverride,
  });

  final TransferRouter router;
  final bool? showDesktopOptionsOverride;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        PreferencesSection(
          router: router,
          showDesktopOptionsOverride: showDesktopOptionsOverride,
        ),
      ],
    );
  }
}
