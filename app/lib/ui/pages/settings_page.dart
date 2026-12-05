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
    final updated = widget.router.settings.copyWith(
      deviceName: _deviceNameController.text.trim(),
      roomId: _roomIdController.text.trim(),
      pairKey: _pairKeyController.text.trim(),
      relayUrl: _relayUrlController.text.trim(),
      routePreference: _routePreference,
      autoCopyIncomingText: _autoCopy,
    );
    await widget.router.updateSettings(updated);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('配置已保存并重新连接通道')),
    );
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
            labelText: '配对组名称（同一配对组设备可互传）',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _pairKeyController,
          obscureText: true,
          decoration: const InputDecoration(
            labelText: '端到端配对密钥',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _relayUrlController,
          decoration: const InputDecoration(
            labelText: '云端中转 WebSocket 地址',
            hintText: 'ws://your-server:8080/ws',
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
          subtitle: const Text('实现类似微信输入法的跨设备复制即粘贴体验'),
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
