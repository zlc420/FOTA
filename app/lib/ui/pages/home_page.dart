import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../core/models/models.dart';
import '../../services/router/transfer_router.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.router});

  final TransferRouter router;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final TextEditingController _textController = TextEditingController();
  bool _sending = false;
  int _draftRevision = 0;
  SharedFileAttachment? _attachedFile;
  int _fileDraftRevision = 0;

  @override
  void initState() {
    super.initState();
    widget.router.addListener(_onRouterChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _consumeSharedDraftsIfPresent();
    });
  }

  @override
  void didUpdateWidget(covariant HomePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.router != widget.router) {
      oldWidget.router.removeListener(_onRouterChanged);
      widget.router.addListener(_onRouterChanged);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _consumeSharedDraftsIfPresent();
      });
    }
  }

  void _onRouterChanged() {
    if (widget.router.pendingSharedDraft != null ||
        widget.router.pendingSharedFileDraft != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _consumeSharedDraftsIfPresent();
      });
    }
  }

  void _consumeSharedDraftsIfPresent() {
    if (!mounted) return;
    final textDraft = widget.router.consumeSharedDraft();
    if (textDraft != null) {
      _draftRevision++;
      _textController.text = textDraft;
      _textController.selection =
          TextSelection.collapsed(offset: textDraft.length);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已填入系统分享文本，点击发送即可隔空传送')),
      );
    }

    final fileDraft = widget.router.consumeSharedFileDraft();
    if (fileDraft != null) {
      setState(() {
        _fileDraftRevision++;
        _attachedFile = fileDraft;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已载入分享文件「${fileDraft.fileName}」，点击发送文件即可隔空传送'),
        ),
      );
    }
  }

  @override
  void dispose() {
    widget.router.removeListener(_onRouterChanged);
    _textController.dispose();
    super.dispose();
  }

  Future<void> _sendClipboard({PeerDevice? target}) async {
    setState(() => _sending = true);
    final result = await widget.router.sendClipboard(target: target);
    if (!mounted) return;
    setState(() => _sending = false);
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(result.message)));
  }

  Future<void> _sendText({PeerDevice? target}) async {
    final text = _textController.text;
    final sentRevision = _draftRevision;
    setState(() => _sending = true);
    final result = await widget.router.sendText(text, target: target);
    if (!mounted) return;
    setState(() => _sending = false);
    if (result.shouldClearComposer &&
        _draftRevision == sentRevision &&
        _textController.text == text) {
      _draftRevision++;
      _textController.clear();
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(result.message)));
  }

  Future<void> _pickFile() async {
    final picked = await widget.router.pickFile();
    if (!mounted || picked == null) return;
    setState(() {
      _fileDraftRevision++;
      _attachedFile = picked;
    });
  }

  Future<void> _sendAttachedFile({PeerDevice? target}) async {
    final attachment = _attachedFile;
    if (attachment == null) return;
    final sentFileRevision = _fileDraftRevision;

    setState(() => _sending = true);
    final result = await widget.router.sendFile(
      File(attachment.path),
      preferredFileName: attachment.fileName,
      mimeHint: attachment.mimeType,
      target: target,
    );
    if (!mounted) return;
    setState(() {
      _sending = false;
      if (result.shouldClearComposer &&
          _fileDraftRevision == sentFileRevision &&
          _attachedFile?.path == attachment.path) {
        _fileDraftRevision++;
        _attachedFile = null;
      }
    });
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(result.message)));
  }

  IconData _platformIcon(DevicePlatform platform) {
    switch (platform) {
      case DevicePlatform.android:
        return Icons.android;
      case DevicePlatform.windows:
        return Icons.desktop_windows;
      case DevicePlatform.ios:
        return Icons.phone_iphone;
      case DevicePlatform.macos:
        return Icons.laptop_mac;
      case DevicePlatform.other:
        return Icons.devices;
    }
  }

  @override
  Widget build(BuildContext context) {
    final router = widget.router;
    final peers = router.peers;
    final colorScheme = Theme.of(context).colorScheme;
    final attachment = _attachedFile;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          elevation: 0,
          color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.55),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.bolt, color: colorScheme.primary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${router.settings.deviceName} · 配对组 ${router.settings.roomId}',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    _StatusChip(
                      label: router.lanReady
                          ? (peers.any((p) => p.isLanReachable)
                              ? '局域网已发现对端'
                              : '局域网已监听（等待对端）')
                          : '局域网未启动',
                      active: router.lanReady,
                    ),
                    _StatusChip(
                      label: router.cloudConnected ? '云端中转已连接' : '云端中转未连接',
                      active: router.cloudConnected,
                    ),
                  ],
                ),
                if (router.statusMessage != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    router.statusMessage!,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '隔空快传',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _textController,
                  onChanged: (_) => _draftRevision++,
                  minLines: 2,
                  maxLines: 4,
                  decoration: const InputDecoration(
                    hintText: '输入要发送到其他设备的文字或链接...',
                    border: OutlineInputBorder(),
                  ),
                ),
                if (attachment != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: colorScheme.secondaryContainer.withValues(alpha: 0.5),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          attachment.isImage
                              ? Icons.image_outlined
                              : Icons.insert_drive_file_outlined,
                          color: colorScheme.primary,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                attachment.fileName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodyMedium,
                              ),
                              Text(
                                '${SharedFileAttachment.formatBytes(attachment.sizeBytes)} · ${attachment.mimeType}',
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                            ],
                          ),
                        ),
                        FilledButton.tonalIcon(
                          onPressed:
                              _sending ? null : () => _sendAttachedFile(),
                          icon: const Icon(Icons.upload_file, size: 18),
                          label: const Text('发送文件'),
                        ),
                        IconButton(
                          tooltip: '移除待发文件',
                          icon: const Icon(Icons.close, size: 18),
                          onPressed: _sending
                              ? null
                              : () => setState(() {
                                    _fileDraftRevision++;
                                    _attachedFile = null;
                                  }),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      onPressed: _sending ? null : () => _sendClipboard(),
                      icon: const Icon(Icons.content_paste_go),
                      label: const Text('一键发送剪贴板'),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: _sending ? null : () => _sendText(),
                      icon: const Icon(Icons.send),
                      label: const Text('发送文字'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _sending ? null : _pickFile,
                      icon: const Icon(Icons.attach_file),
                      label: const Text('选择文件/图片'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 20),
        Text(
          '在线设备 (${peers.length})',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 8),
        if (peers.isEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                children: [
                  Icon(
                    Icons.radar,
                    size: 40,
                    color: colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(height: 8),
                  const Text('正在搜索同一局域网或云端配对组中的设备...'),
                  const SizedBox(height: 4),
                  Text(
                    '请在另一台 Android 或 Windows 设备上打开 FOTA 并导入配对邀请码（Windows 公用网络请允许防火墙局域网通信）',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                  ),
                ],
              ),
            ),
          )
        else
          ...peers.map(
            (peer) => Card(
              child: ListTile(
                leading: CircleAvatar(
                  child: Icon(_platformIcon(peer.platform)),
                ),
                title: Text(peer.deviceName),
                subtitle: Wrap(
                  spacing: 6,
                  children: [
                    Text(peer.platform.label),
                    if (peer.isLanReachable)
                      const Text('· 局域网可达',
                          style: TextStyle(color: Colors.green)),
                    if (peer.cloudOnline)
                      const Text('· 云端在线',
                          style: TextStyle(color: Colors.blue)),
                  ],
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (attachment != null)
                      IconButton(
                        tooltip: '发送已选文件到此设备',
                        icon: const Icon(Icons.upload_file),
                        onPressed: _sending
                            ? null
                            : () => _sendAttachedFile(target: peer),
                      ),
                    IconButton(
                      tooltip: '发送输入框文字到此设备',
                      icon: const Icon(Icons.send),
                      onPressed:
                          _sending ? null : () => _sendText(target: peer),
                    ),
                    IconButton(
                      tooltip: '发送剪贴板到此设备',
                      icon: const Icon(Icons.content_paste_go),
                      onPressed:
                          _sending ? null : () => _sendClipboard(target: peer),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.label, required this.active});

  final String label;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final color = active ? Colors.green : Colors.grey;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.circle, size: 8, color: color),
          const SizedBox(width: 6),
          Text(label, style: TextStyle(fontSize: 12, color: color.shade800)),
        ],
      ),
    );
  }
}
