import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/config/app_config.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../../core/storage/settings_store.dart';
import '../../services/router/transfer_router.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.router,
    this.showDesktopOptionsOverride,
  });

  final TransferRouter router;
  final bool? showDesktopOptionsOverride;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final TextEditingController _deviceNameController;
  late final TextEditingController _relayUrlController;
  final TextEditingController _inviteInputController = TextEditingController();
  late TransferRoutePreference _routePreference;
  late bool _autoCopy;
  late bool _minimizeToTray;
  late bool _enableGlobalHotkey;

  @override
  void initState() {
    super.initState();
    final s = widget.router.settings;
    _deviceNameController = TextEditingController(text: s.deviceName);
    _relayUrlController = TextEditingController(text: s.relayUrl);
    _routePreference = s.routePreference;
    _autoCopy = s.autoCopyIncomingText;
    _minimizeToTray = s.minimizeToTray;
    _enableGlobalHotkey = s.enableGlobalHotkey;
  }

  @override
  void dispose() {
    _deviceNameController.dispose();
    _relayUrlController.dispose();
    _inviteInputController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final deviceName = _deviceNameController.text.trim();
    final relayUrl = _relayUrlController.text.trim();

    if (!AppSettings.isValidDisplayName(deviceName)) {
      _showSnack('设备名称长度需在 1~64 字符（且不超过 256 UTF-8 字节）之间');
      return;
    }
    if (relayUrl.isNotEmpty) {
      final check = AppSettings.validateRelayUrl(relayUrl);
      if (!check.isValid) {
        _showSnack(check.error!);
        return;
      }
    }

    final updated = widget.router.settings.copyWith(
      deviceName: deviceName,
      relayUrl: relayUrl,
      routePreference: _routePreference,
      autoCopyIncomingText: _autoCopy,
      minimizeToTray: _minimizeToTray,
      enableGlobalHotkey: _enableGlobalHotkey,
    );

    try {
      await widget.router.updateSettings(updated);
      if (!mounted) return;
      _showSnack('配置已加密保存并应用');
    } on SettingsStorageException catch (e) {
      if (!mounted) return;
      _showSnack('保存失败：${e.message}');
    } catch (e) {
      if (!mounted) return;
      _showSnack('保存失败：$e');
    }
  }

  Future<void> _copyInvite() async {
    try {
      final invite = await widget.router.exportPairingInvite();
      await Clipboard.setData(ClipboardData(text: invite));
      if (!mounted) return;
      _showSnack('已复制配对邀请码（含 256 位随机密钥与本机公钥），请发送给对端设备导入');
    } catch (e) {
      if (!mounted) return;
      _showSnack('导出配对邀请码失败：$e');
    }
  }

  Future<void> _importInvite() async {
    final raw = _inviteInputController.text.trim();
    if (raw.isEmpty) {
      _showSnack('请先粘贴对端导出的 fota2: 配对邀请码');
      return;
    }
    try {
      final peer = await widget.router.importPairingInvite(raw);
      if (!mounted) return;
      _inviteInputController.clear();
      _relayUrlController.text = widget.router.settings.relayUrl;
      setState(() {});
      _showSnack('配对成功：已信任设备「${peer.displayName}」');
    } on FormatException catch (e) {
      if (!mounted) return;
      _showSnack(e.message);
    } on SettingsStorageException catch (e) {
      if (!mounted) return;
      _showSnack('配对保存失败：${e.message}');
    } catch (e) {
      if (!mounted) return;
      _showSnack('配对失败：$e');
    }
  }

  Future<void> _rotateNewGroup() async {
    final updated = widget.router.settings.copyWith(
      roomId: AppSettings.generateRoomId(),
      pairKey: AppSettings.generatePairKey(),
      trustedPeers: const <String, TrustedPeer>{},
    );
    try {
      await widget.router.updateSettings(updated);
      if (!mounted) return;
      setState(() {});
      _showSnack('已生成全新配对组与 256 位随机密钥，请重新导出邀请码配对');
    } on SettingsStorageException catch (e) {
      if (!mounted) return;
      _showSnack('轮换密钥失败：${e.message}');
    }
  }

  Future<void> _retryInitialize() async {
    await widget.router.initialize();
    if (!mounted) return;
    if (widget.router.storageError == null) {
      final s = widget.router.settings;
      _deviceNameController.text = s.deviceName;
      _relayUrlController.text = s.relayUrl;
      setState(() {
        _routePreference = s.routePreference;
        _autoCopy = s.autoCopyIncomingText;
        _minimizeToTray = s.minimizeToTray;
        _enableGlobalHotkey = s.enableGlobalHotkey;
      });
    }
  }

  Future<void> _resetCredentials() async {
    await widget.router.resetCredentialsAndStart();
    if (!mounted) return;
    final s = widget.router.settings;
    _deviceNameController.text = s.deviceName;
    _relayUrlController.text = s.relayUrl;
    setState(() {
      _routePreference = s.routePreference;
      _autoCopy = s.autoCopyIncomingText;
      _minimizeToTray = s.minimizeToTray;
      _enableGlobalHotkey = s.enableGlobalHotkey;
    });
  }

  void _showSnack(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.router.settings;
    final storageErr = widget.router.storageError;
    final hasStorageErr = storageErr != null;
    final trustedPeers = s.trustedPeers.values.toList(growable: false);

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (hasStorageErr) ...[
          Card(
            color: Theme.of(context).colorScheme.errorContainer,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    storageErr.message,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onErrorContainer,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [
                      FilledButton.tonal(
                        onPressed: _retryInitialize,
                        child: const Text('重试读取'),
                      ),
                      if (storageErr.kind ==
                          StorageFailureKind.credentialsMissing)
                        OutlinedButton(
                          onPressed: _resetCredentials,
                          child: const Text('显式重置本机凭据'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
        ],
        TextField(
          controller: _deviceNameController,
          enabled: !hasStorageErr,
          decoration: const InputDecoration(
            labelText: '本机设备名称',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '安全设备配对（256 位高熵密钥 + Ed25519 设备签名）',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 6),
                Text(
                  '当前配对组：${s.roomId} · 已信任对端：${trustedPeers.length} 台',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: hasStorageErr ? null : _copyInvite,
                      icon: const Icon(Icons.qr_code_2),
                      label: const Text('复制配对邀请码'),
                    ),
                    OutlinedButton.icon(
                      onPressed: hasStorageErr ? null : _rotateNewGroup,
                      icon: const Icon(Icons.autorenew),
                      label: const Text('新建随机配对组'),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _inviteInputController,
                  enabled: !hasStorageErr,
                  decoration: InputDecoration(
                    labelText: '粘贴对端设备的 fota2: 配对邀请码',
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      tooltip: '导入配对邀请码',
                      icon: const Icon(Icons.check_circle_outline),
                      onPressed: hasStorageErr ? null : _importInvite,
                    ),
                  ),
                ),
                if (trustedPeers.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  ...trustedPeers.map(
                    (p) => ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.verified_user_outlined),
                      title: Text(p.displayName),
                      subtitle: Text(
                        p.deviceId,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _relayUrlController,
          enabled: !hasStorageErr,
          decoration: const InputDecoration(
            labelText: '云端中转 WebSocket 地址（公网必须 wss://）',
            hintText: 'wss://relay.example.com/ws',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 16),
        DropdownButtonFormField<TransferRoutePreference>(
          initialValue: _routePreference,
          decoration: const InputDecoration(
            labelText: '传输通道策略',
            border: OutlineInputBorder(),
          ),
          items: const [
            DropdownMenuItem(
              value: TransferRoutePreference.auto,
              child: Text('智能双通道（局域网优先，跨网自动云端中转）'),
            ),
            DropdownMenuItem(
              value: TransferRoutePreference.lanOnly,
              child: Text('仅局域网直连'),
            ),
            DropdownMenuItem(
              value: TransferRoutePreference.cloudOnly,
              child: Text('仅云端加密中转'),
            ),
          ],
          onChanged: hasStorageErr
              ? null
              : (value) {
                  if (value != null) {
                    setState(() => _routePreference = value);
                  }
                },
        ),
        const SizedBox(height: 8),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('收到文字后自动写入剪贴板'),
          subtitle: const Text('默认关闭；开启后仅将已配对且验签通过的文字自动写入剪贴板'),
          value: _autoCopy,
          onChanged: hasStorageErr ? null : (v) => setState(() => _autoCopy = v),
        ),
        if (widget.showDesktopOptionsOverride ??
            (PlatformAdapter.currentPlatform == DevicePlatform.windows)) ...[
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('关闭窗口时最小化到系统托盘'),
            subtitle: const Text('保持局域网与云端后台待命，可右键托盘图标打开或退出'),
            value: _minimizeToTray,
            onChanged: hasStorageErr
                ? null
                : (v) => setState(() => _minimizeToTray = v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('启用全局剪贴板快传快捷键 (Ctrl+Alt+S)'),
            subtitle: const Text('在任意窗口按下 Ctrl+Alt+S 即可一键加密发送当前剪贴板文本'),
            value: _enableGlobalHotkey,
            onChanged: hasStorageErr
                ? null
                : (v) => setState(() => _enableGlobalHotkey = v),
          ),
        ],
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: hasStorageErr ? null : _save,
          icon: const Icon(Icons.save),
          label: const Text('保存并应用'),
        ),
      ],
    );
  }
}
