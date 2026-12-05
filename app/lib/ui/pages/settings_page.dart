import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/config/app_config.dart';
import '../../services/router/transfer_router.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.router});

  final TransferRouter router;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final TextEditingController _deviceNameController;
  late final TextEditingController _roomIdController;
  late final TextEditingController _pairKeyController;
  late final TextEditingController _relayUrlController;
  late TransferRoutePreference _routePreference;
  late bool _autoCopy;

  @override
  void initState() {
    super.initState();
    final s = widget.router.settings;
    _deviceNameController = TextEditingController(text: s.deviceName);
    _roomIdController = TextEditingController(text: s.roomId);
    _pairKeyController = TextEditingController(text: s.pairKey);
    _relayUrlController = TextEditingController(text: s.relayUrl);
    _routePreference = s.routePreference;
    _autoCopy = s.autoCopyIncomingText;
  }

  @override
  void dispose() {
    _deviceNameController.dispose();
    _roomIdController.dispose();
    _pairKeyController.dispose();
    _relayUrlController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final deviceName = _deviceNameController.text.trim();
    final roomId = _roomIdController.text.trim();
    final pairKey = _pairKeyController.text.trim();
    final relayUrl = _relayUrlController.text.trim();

    if (deviceName.isEmpty) {
      _showSnack('设备名称不能为空');
      return;
    }
    if (roomId.length < 4) {
      _showSnack('配对组名称至少需要 4 个字符');
      return;
    }
    if (pairKey.length < 12) {
      _showSnack('端到端配对密钥至少需要 12 个字符（建议使用随机高熵密钥）');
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
      roomId: roomId,
      pairKey: pairKey,
      relayUrl: relayUrl,
      routePreference: _routePreference,
      autoCopyIncomingText: _autoCopy,
    );
    await widget.router.updateSettings(updated);
    if (!mounted) return;
    _showSnack('配置已加密保存并重新连接通道');
  }

  void _showSnack(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _copyPairingInfo() async {
    final text =
        'roomId=${_roomIdController.text.trim()}\npairKey=${_pairKeyController.text.trim()}';
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    _showSnack('已复制配对组与密钥，请通过可信渠道粘贴到另一台设备');
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          controller: _deviceNameController,
          decoration: const InputDecoration(
            labelText: '本机设备名称',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _roomIdController,
          decoration: const InputDecoration(
            labelText: '配对组名称（至少 4 字符）',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _pairKeyController,
          obscureText: true,
          decoration: InputDecoration(
            labelText: '端到端配对密钥（AES-256-GCM，至少 12 字符）',
            border: const OutlineInputBorder(),
            suffixIcon: IconButton(
              tooltip: '生成高熵随机密钥',
              icon: const Icon(Icons.vpn_key),
              onPressed: () {
                setState(() {
                  _pairKeyController.text = AppSettings.generatePairKey();
                });
              },
            ),
          ),
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: _copyPairingInfo,
            icon: const Icon(Icons.copy, size: 18),
            label: const Text('复制配对组与密钥'),
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _relayUrlController,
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
          onChanged: (value) {
            if (value != null) {
              setState(() => _routePreference = value);
            }
          },
        ),
        const SizedBox(height: 8),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('收到文字后自动写入剪贴板'),
          subtitle: const Text('默认关闭；开启后将把已认证的入站文字自动写入剪贴板'),
          value: _autoCopy,
          onChanged: (v) => setState(() => _autoCopy = v),
        ),
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: _save,
          icon: const Icon(Icons.save),
          label: const Text('保存并应用'),
        ),
      ],
    );
  }
}
