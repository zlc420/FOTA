import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../core/config/app_config.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../../services/router/transfer_router.dart';
import '../theme/fota_theme.dart';
import '../widgets/pairing_sheet.dart';
import 'settings_page.dart';

class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.router,
    this.showDesktopOptionsOverride,
  });

  final TransferRouter router;
  final bool? showDesktopOptionsOverride;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final TextEditingController _textController = TextEditingController();
  bool _sending = false;
  int _draftRevision = 0;
  String? _inFlightText;
  List<SharedFileAttachment> _attachedFiles = const <SharedFileAttachment>[];
  List<SharedFileAttachment> _inFlightFiles = const <SharedFileAttachment>[];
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
      final existing = _textController.text;
      final existingIsInFlight =
          _inFlightText != null && existing == _inFlightText;
      final merged = (existing.isEmpty ||
              existingIsInFlight ||
              existing == textDraft)
          ? textDraft
          : '$existing\n$textDraft';
      _textController.text = merged;
      _textController.selection =
          TextSelection.collapsed(offset: merged.length);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已填入分享文本，点击发送即可传送')),
      );
    }

    final fileDrafts = widget.router.consumeSharedFileDrafts();
    if (fileDrafts.isNotEmpty) {
      setState(() {
        _fileDraftRevision++;
        final unsentExisting = _inFlightFiles.isEmpty
            ? _attachedFiles
            : _attachedFiles
                .where((f) => !_inFlightFiles.contains(f))
                .toList(growable: false);
        _attachedFiles = List<SharedFileAttachment>.unmodifiable([
          ...unsentExisting,
          ...fileDrafts,
        ]);
      });
      final label = fileDrafts.length == 1
          ? '已载入文件「${fileDrafts.first.fileName}」，点击发送文件即可传送'
          : '已载入 ${fileDrafts.length} 个文件，点击发送文件即可传送';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(label)),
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
    final online = widget.router.onlineTrustedPeers;
    if (target == null && online.length >= 2) {
      await widget.router.quickDispatchClipboard();
      return;
    }
    setState(() => _sending = true);
    final result = await widget.router.sendClipboard(
      target: target ?? (online.length == 1 ? online.single : null),
    );
    if (!mounted) return;
    setState(() => _sending = false);
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(result.message)));
  }

  Future<void> _sendText({PeerDevice? target}) async {
    final text = _textController.text;
    final online = widget.router.onlineTrustedPeers;
    if (target == null && text.trim().isNotEmpty && online.length >= 2) {
      _draftRevision++;
      _textController.clear();
      await widget.router.quickDispatchText(text, waitForPeer: false);
      return;
    }
    final sentRevision = _draftRevision;
    setState(() {
      _sending = true;
      _inFlightText = text;
    });
    final result = await widget.router.sendText(
      text,
      target: target ?? (online.length == 1 ? online.single : null),
    );
    if (!mounted) return;
    setState(() {
      _sending = false;
      _inFlightText = null;
    });
    if (result.shouldClearComposer &&
        _draftRevision == sentRevision &&
        _textController.text == text) {
      _draftRevision++;
      _textController.clear();
    } else if (!result.shouldClearComposer &&
        _draftRevision != sentRevision &&
        text.trim().isNotEmpty &&
        !_textController.text.contains(text)) {
      _draftRevision++;
      final current = _textController.text;
      final restored = current.isEmpty ? text : '$text\n$current';
      _textController.text = restored;
      _textController.selection =
          TextSelection.collapsed(offset: restored.length);
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(result.message)));
  }

  Future<void> _pickFile() async {
    final picked = await widget.router.pickFile();
    if (!mounted || picked == null) return;
    await widget.router.quickDispatchFiles(
      <SharedFileAttachment>[picked],
      waitForPeer: false,
    );
  }

  Future<void> _sendAttachedFiles({PeerDevice? target}) async {
    final attachments = _attachedFiles;
    if (attachments.isEmpty) return;
    final online = widget.router.onlineTrustedPeers;
    if (target == null && online.length >= 2) {
      setState(() {
        _fileDraftRevision++;
        _attachedFiles = const <SharedFileAttachment>[];
      });
      await widget.router.quickDispatchFiles(attachments, waitForPeer: false);
      return;
    }

    final sentFileRevision = _fileDraftRevision;
    final effectiveTarget =
        target ?? (online.length == 1 ? online.single : null);

    setState(() {
      _sending = true;
      _inFlightFiles = attachments;
    });
    final remainingFailed = <SharedFileAttachment>[];
    SendResult lastResult = const SendResult(message: '');
    for (final attachment in attachments) {
      lastResult = await widget.router.sendFile(
        File(attachment.path),
        preferredFileName: attachment.fileName,
        mimeHint: attachment.mimeType,
        target: effectiveTarget,
      );
      if (!lastResult.shouldClearComposer) {
        remainingFailed.add(attachment);
      }
    }
    if (!mounted) return;
    setState(() {
      _sending = false;
      _inFlightFiles = const <SharedFileAttachment>[];
      if (_fileDraftRevision == sentFileRevision) {
        _fileDraftRevision++;
        _attachedFiles = List<SharedFileAttachment>.unmodifiable(
          remainingFailed,
        );
      } else if (remainingFailed.isNotEmpty) {
        _fileDraftRevision++;
        _attachedFiles = List<SharedFileAttachment>.unmodifiable([
          ...remainingFailed,
          ..._attachedFiles,
        ]);
      }
    });
    final msg = attachments.length == 1
        ? lastResult.message
        : (remainingFailed.isEmpty
            ? '全部 ${attachments.length} 个文件已发送（${lastResult.message}）'
            : '已发送 ${attachments.length - remainingFailed.length}/${attachments.length} 个文件，失败项已保留');
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  IconData _platformIcon(DevicePlatform platform) {
    switch (platform) {
      case DevicePlatform.android:
        return Icons.phone_android_rounded;
      case DevicePlatform.windows:
        return Icons.desktop_windows_rounded;
      case DevicePlatform.ios:
        return Icons.phone_iphone_rounded;
      case DevicePlatform.macos:
        return Icons.laptop_mac_rounded;
      case DevicePlatform.other:
        return Icons.devices_rounded;
    }
  }

  Widget _buildCloudAvailabilityBadge(TransferRouter router) {
    if (router.cloudConnected) {
      return const FotaBadge(
        label: '云端可用',
        foreground: FotaPalette.success,
        background: FotaPalette.successSoft,
        dotColor: FotaPalette.success,
      );
    }
    if (router.hasCloudServiceConfigured) {
      return const FotaBadge(
        label: '云端连接中',
        foreground: FotaPalette.warning,
        background: FotaPalette.warningSoft,
        dotColor: FotaPalette.warning,
      );
    }
    return const FotaBadge(
      label: '云端不可用',
      foreground: FotaPalette.textSecondary,
      background: FotaPalette.surfaceMuted,
      dotColor: FotaPalette.textMuted,
    );
  }

  @override
  Widget build(BuildContext context) {
    final router = widget.router;
    final livePeerMap = <String, PeerDevice>{
      for (final p in router.peers) p.deviceId: p,
    };
    final trustedList =
        router.settings.trustedPeers.values.toList(growable: false);
    final isPaired = trustedList.isNotEmpty;
    final attachments = _attachedFiles;
    final showDesktop = widget.showDesktopOptionsOverride ??
        (PlatformAdapter.currentPlatform == DevicePlatform.windows);

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        // 1. Compact Status Header Card
        FotaSurfaceCard(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: FotaPalette.primarySoft,
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Icon(
                      _platformIcon(PlatformAdapter.currentPlatform),
                      size: 20,
                      color: FotaPalette.primary,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      router.settings.deviceName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: FotaPalette.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FotaBadge(
                    label: isPaired ? '已配对' : '未配对',
                    foreground: isPaired
                        ? FotaPalette.success
                        : FotaPalette.textSecondary,
                    background: isPaired
                        ? FotaPalette.successSoft
                        : FotaPalette.surfaceMuted,
                    dotColor:
                        isPaired ? FotaPalette.success : FotaPalette.textMuted,
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  FotaBadge(
                    label: router.lanReady ? '局域网可用' : '局域网待命',
                    foreground: router.lanReady
                        ? FotaPalette.primary
                        : FotaPalette.textSecondary,
                    background: router.lanReady
                        ? FotaPalette.primarySoft
                        : FotaPalette.surfaceMuted,
                    dotColor: router.lanReady
                        ? FotaPalette.primary
                        : FotaPalette.textMuted,
                  ),
                  _buildCloudAvailabilityBadge(router),
                ],
              ),
            ],
          ),
        ),

        const SizedBox(height: 12),

        // 2. Hero Focal Card: 隔空快传
        FotaSurfaceCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '隔空快传',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: FotaPalette.textPrimary,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('composer_text_field'),
                controller: _textController,
                onChanged: (_) => _draftRevision++,
                minLines: 3,
                maxLines: 5,
                style: const TextStyle(
                  fontSize: 14,
                  color: FotaPalette.textPrimary,
                ),
                decoration: InputDecoration(
                  hintText: '输入文字或链接，一键发送到对端设备...',
                  hintStyle: const TextStyle(
                    fontSize: 13,
                    color: FotaPalette.textMuted,
                  ),
                  filled: true,
                  fillColor: FotaPalette.surfaceMuted,
                  contentPadding: const EdgeInsets.all(14),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: const BorderSide(
                      color: FotaPalette.borderSubtle,
                    ),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: const BorderSide(
                      color: FotaPalette.primary,
                      width: 1.5,
                    ),
                  ),
                ),
              ),
              if (attachments.isNotEmpty) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: FotaPalette.primarySoft,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        attachments.length == 1 && attachments.first.isImage
                            ? Icons.image_outlined
                            : Icons.insert_drive_file_outlined,
                        size: 20,
                        color: FotaPalette.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              attachments.length == 1
                                  ? attachments.first.fileName
                                  : '${attachments.first.fileName} 等 ${attachments.length} 个文件',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: FotaPalette.textPrimary,
                              ),
                            ),
                            Text(
                              SharedFileAttachment.formatBytes(
                                attachments.fold<int>(
                                  0,
                                  (sum, f) => sum + f.sizeBytes,
                                ),
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 11,
                                color: FotaPalette.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 6),
                      FilledButton.tonal(
                        onPressed: _sending ? null : () => _sendAttachedFiles(),
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                        ),
                        child: const Text('发送文件'),
                      ),
                      IconButton(
                        tooltip: '移除待发文件',
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.close_rounded, size: 18),
                        onPressed: _sending
                            ? null
                            : () => setState(() {
                                  _fileDraftRevision++;
                                  _attachedFiles =
                                      const <SharedFileAttachment>[];
                                }),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              SizedBox(
                height: 48,
                child: FilledButton.icon(
                  onPressed: _sending ? null : () => _sendClipboard(),
                  icon: const Icon(Icons.bolt_rounded, size: 20),
                  label: const Text('一键发送剪贴板'),
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 42,
                      child: FilledButton.tonalIcon(
                        onPressed: _sending ? null : () => _sendText(),
                        icon: const Icon(Icons.send_rounded, size: 17),
                        label: const Text(
                          '发送文字',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: SizedBox(
                      height: 42,
                      child: OutlinedButton.icon(
                        onPressed: _sending ? null : _pickFile,
                        icon: const Icon(Icons.attach_file_rounded, size: 17),
                        label: const Text(
                          '选择文件',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              if (showDesktop) ...[
                const SizedBox(height: 8),
                const Text(
                  '支持把任意文件/照片直接拖入窗口，或右键文件「发送到 → FOTA 隔空传送」即刻发送',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: FotaPalette.textSecondary,
                  ),
                ),
              ],
            ],
          ),
        ),

        const SizedBox(height: 12),

        // 3. Device Pairing & Connected Devices Card
        FotaSurfaceCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      isPaired ? '我的设备 (${trustedList.length})' : '设备配对',
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: FotaPalette.textPrimary,
                      ),
                    ),
                  ),
                  if (isPaired)
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: () => showPairingBottomSheet(context, router),
                      icon: const Icon(Icons.sync_rounded, size: 17),
                      label: const Text('重新配对'),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              if (!isPaired)
                QuickPairingBox(router: router)
              else
                for (var i = 0; i < trustedList.length; i++) ...[
                  if (i > 0)
                    const Divider(height: 16, color: FotaPalette.borderSubtle),
                  _PairedDeviceRow(
                    trusted: trustedList[i],
                    livePeer: livePeerMap[trustedList[i].deviceId],
                    platformIcon: _platformIcon(
                      livePeerMap[trustedList[i].deviceId]?.platform ??
                          trustedList[i].platform,
                    ),
                    sending: _sending,
                    hasAttachment: attachments.isNotEmpty,
                    onQuickSend: (peer) {
                      if (attachments.isNotEmpty) {
                        _sendAttachedFiles(target: peer);
                      } else if (_textController.text.trim().isNotEmpty) {
                        _sendText(target: peer);
                      } else {
                        _sendClipboard(target: peer);
                      }
                    },
                    onUnpair: () async {
                      await router.unpairPeer(trustedList[i].deviceId);
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text('已解除与「${trustedList[i].displayName}」的配对'),
                        ),
                      );
                    },
                  ),
                ],
            ],
          ),
        ),

        const SizedBox(height: 12),

        // 4. Minimal Preferences Section (merged onto the same page)
        PreferencesSection(
          router: router,
          showDesktopOptionsOverride: widget.showDesktopOptionsOverride,
        ),
      ],
    );
  }
}

class _PairedDeviceRow extends StatelessWidget {
  const _PairedDeviceRow({
    required this.trusted,
    required this.livePeer,
    required this.platformIcon,
    required this.sending,
    required this.hasAttachment,
    required this.onQuickSend,
    required this.onUnpair,
  });

  final TrustedPeer trusted;
  final PeerDevice? livePeer;
  final IconData platformIcon;
  final bool sending;
  final bool hasAttachment;
  final void Function(PeerDevice peer) onQuickSend;
  final VoidCallback onUnpair;

  @override
  Widget build(BuildContext context) {
    final lanOnline = livePeer?.isLanReachable ?? false;
    final cloudOnline = livePeer?.cloudOnline ?? false;
    final online = lanOnline || cloudOnline;

    final String statusLabel;
    final Color statusColor;
    if (lanOnline) {
      statusLabel = '局域网在线';
      statusColor = FotaPalette.success;
    } else if (cloudOnline) {
      statusLabel = '云端在线';
      statusColor = FotaPalette.primary;
    } else {
      statusLabel = '离线';
      statusColor = FotaPalette.textMuted;
    }

    return Row(
      children: [
        Container(
          width: 38,
          height: 38,
          decoration: BoxDecoration(
            color: online ? FotaPalette.successSoft : FotaPalette.surfaceMuted,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(
            platformIcon,
            size: 20,
            color: online ? FotaPalette.success : FotaPalette.textSecondary,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                trusted.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: FotaPalette.textPrimary,
                ),
              ),
              const SizedBox(height: 2),
              Row(
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: statusColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      statusLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: statusColor,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (online && livePeer != null)
          IconButton(
            tooltip: hasAttachment ? '发送文件到此设备' : '快传到此设备',
            visualDensity: VisualDensity.compact,
            icon: Icon(
              hasAttachment ? Icons.upload_file_rounded : Icons.send_rounded,
              size: 19,
              color: FotaPalette.primary,
            ),
            onPressed: sending ? null : () => onQuickSend(livePeer!),
          ),
        IconButton(
          tooltip: '解除配对',
          visualDensity: VisualDensity.compact,
          icon: const Icon(
            Icons.link_off_rounded,
            size: 18,
            color: FotaPalette.textMuted,
          ),
          onPressed: sending ? null : onUnpair,
        ),
      ],
    );
  }
}
