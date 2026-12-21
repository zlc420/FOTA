import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../../services/router/transfer_router.dart';
import '../theme/fota_theme.dart';
import '../widgets/glass_link_bar.dart';

/// Dedicated per-device transfer page with frosted-glass link progress bar,
/// bidirectional bubble stream, and persistent bottom composer locked to
/// [peerDeviceId].
class PeerTransferPage extends StatefulWidget {
  const PeerTransferPage({
    super.key,
    required this.router,
    required this.peerDeviceId,
    this.showDesktopOptionsOverride,
  });

  final TransferRouter router;
  final String peerDeviceId;
  final bool? showDesktopOptionsOverride;

  @override
  State<PeerTransferPage> createState() => _PeerTransferPageState();
}

class _PeerTransferPageState extends State<PeerTransferPage> {
  final TextEditingController _textController = TextEditingController();
  late final FocusNode _textFocusNode;
  late final FocusNode _pageFocusNode;
  bool _sending = false;
  bool _pastingClipboard = false;
  int _draftRevision = 0;

  bool get _isDesktop =>
      widget.showDesktopOptionsOverride ??
      (PlatformAdapter.currentPlatform == DevicePlatform.windows ||
          PlatformAdapter.currentPlatform == DevicePlatform.macos);

  @override
  void initState() {
    super.initState();
    _textFocusNode = FocusNode(onKeyEvent: _handleTextKeyEvent);
    _pageFocusNode = FocusNode(onKeyEvent: _handlePageKeyEvent);
    widget.router.setActivePeerTransferPage(widget.peerDeviceId);
  }

  @override
  void didUpdateWidget(covariant PeerTransferPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.router != widget.router) {
      oldWidget.router.clearActivePeerTransferPage(oldWidget.peerDeviceId);
      widget.router.setActivePeerTransferPage(widget.peerDeviceId);
    } else if (oldWidget.peerDeviceId != widget.peerDeviceId) {
      widget.router.setActivePeerTransferPage(widget.peerDeviceId);
    }
  }

  @override
  void dispose() {
    widget.router.clearActivePeerTransferPage(widget.peerDeviceId);
    _textFocusNode.dispose();
    _pageFocusNode.dispose();
    _textController.dispose();
    super.dispose();
  }

  bool _isPasteShortcut(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    if (event.logicalKey != LogicalKeyboardKey.keyV) return false;
    final kb = HardwareKeyboard.instance;
    return (kb.isControlPressed || kb.isMetaPressed) && !kb.isAltPressed;
  }

  KeyEventResult _handleTextKeyEvent(FocusNode node, KeyEvent event) {
    if (!_isDesktop || event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    if (_isPasteShortcut(event)) {
      unawaited(_pasteAndSendFilesFromClipboard());
      return KeyEventResult.ignored;
    }
    final isEnter = event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (isEnter) {
      if (_textController.value.isComposingRangeValid) {
        return KeyEventResult.ignored;
      }
      final kb = HardwareKeyboard.instance;
      if (!kb.isShiftPressed &&
          !kb.isControlPressed &&
          !kb.isAltPressed &&
          !kb.isMetaPressed) {
        if (!_sending && _textController.text.trim().isNotEmpty) {
          unawaited(_sendText());
        }
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _handlePageKeyEvent(FocusNode node, KeyEvent event) {
    if (!_isDesktop || _textFocusNode.hasFocus) {
      return KeyEventResult.ignored;
    }
    if (_isPasteShortcut(event)) {
      unawaited(_pasteAndSendFilesFromClipboard());
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _pasteAndSendFilesFromClipboard() async {
    if (_pastingClipboard || _sending) return;
    _pastingClipboard = true;
    try {
      final payload = await widget.router.readClipboardPayload(
        materializeFile: true,
      );
      if (!mounted || payload == null || payload.allFiles.isEmpty) return;
      setState(() => _sending = true);
      try {
        final result = await widget.router.sendFilesToPeer(
          widget.peerDeviceId,
          payload.allFiles,
        );
        if (!mounted) return;
        _showSnack(result.message);
      } finally {
        if (mounted) {
          setState(() => _sending = false);
        }
      }
    } finally {
      _pastingClipboard = false;
    }
  }

  Future<void> _pickAndSend(PickFileKind kind) async {
    if (_sending) return;
    final picked = await widget.router.pickFile(kind: kind);
    if (!mounted || picked == null) return;
    setState(() => _sending = true);
    try {
      final result = await widget.router.sendFilesToPeer(
        widget.peerDeviceId,
        <SharedFileAttachment>[picked],
      );
      if (!mounted) return;
      _showSnack(result.message);
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
  }

  Future<void> _sendText() async {
    if (_sending) return;
    final text = _textController.text;
    if (text.trim().isEmpty) {
      await _sendClipboard();
      return;
    }
    final capturedRev = _draftRevision;
    setState(() => _sending = true);
    try {
      final result =
          await widget.router.sendTextToPeer(widget.peerDeviceId, text);
      if (!mounted) return;
      if ((result.shouldClearComposer ||
              (result.submittedCount > 0 && result.failedCount == 0)) &&
          _draftRevision == capturedRev &&
          _textController.text == text) {
        _textController.clear();
      }
      _showSnack(result.message);
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
  }

  Future<void> _sendClipboard() async {
    if (_sending) return;
    final peer = widget.router.peerById(widget.peerDeviceId);
    if (peer == null) {
      _showSnack('目标设备尚未配对');
      return;
    }
    setState(() => _sending = true);
    try {
      final result = await widget.router.sendClipboard(target: peer);
      if (!mounted) return;
      _showSnack(result.message);
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
  }

  void _showSnack(String message) {
    if (message.trim().isEmpty) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final router = widget.router;
    final showDesktop = _isDesktop;
    return ListenableBuilder(
      listenable: router,
      builder: (context, _) {
        final peer = router.peerById(widget.peerDeviceId);
        final peerName = peer?.deviceName ?? '已配对设备';
        final peerPlatform = peer?.platform ?? DevicePlatform.other;
        final lanOnline = peer?.isLanReachable ?? false;
        final cloudOnline = peer?.cloudOnline ?? false;
        final linkState = router.linkStateFor(widget.peerDeviceId);
        final records = router.historyForPeer(widget.peerDeviceId);

        final String statusText;
        final Color statusColor;
        if (lanOnline) {
          statusText = '局域网在线';
          statusColor = FotaPalette.success;
        } else if (cloudOnline) {
          statusText = '云端在线';
          statusColor = FotaPalette.primary;
        } else {
          statusText = '离线';
          statusColor = FotaPalette.textMuted;
        }

        final hasText = _textController.text.trim().isNotEmpty;

        return Scaffold(
          appBar: AppBar(
            titleSpacing: 0,
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  peerName,
                  key: const ValueKey('peer_page_title'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: FotaPalette.textPrimary,
                  ),
                ),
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
                    Text(
                      statusText,
                      key: const ValueKey('peer_page_status'),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: statusColor,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          body: Focus(
            focusNode: _pageFocusNode,
            autofocus: showDesktop,
            child: Column(
              children: [
                GlassLinkBar(
                  selfName: router.settings.deviceName,
                  peerName: peerName,
                  selfPlatform: PlatformAdapter.currentPlatform,
                  peerPlatform: peerPlatform,
                  linkState: linkState,
                ),
                Expanded(
                  child: records.isEmpty
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 52,
                                  height: 52,
                                  decoration: BoxDecoration(
                                    color: FotaPalette.surfaceCard,
                                    borderRadius: BorderRadius.circular(16),
                                    border: Border.all(
                                      color: FotaPalette.borderSubtle,
                                    ),
                                  ),
                                  child: const Icon(
                                    Icons.swap_horiz_rounded,
                                    size: 26,
                                    color: FotaPalette.primary,
                                  ),
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  '与「$peerName」暂无传送记录',
                                  style: const TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: FotaPalette.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  showDesktop
                                      ? '可直接拖入或 Ctrl+V 粘贴文件发送，也可在下方传照片或发文字'
                                      : '可在下方直接传照片、传文件或发送文字',
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                    fontSize: 12.5,
                                    color: FotaPalette.textSecondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      : ListView.builder(
                          reverse: true,
                          padding: const EdgeInsets.fromLTRB(14, 8, 14, 12),
                          itemCount: records.length,
                          itemBuilder: (context, index) {
                            final item = records[index];
                            return Padding(
                              padding: const EdgeInsets.symmetric(vertical: 4),
                              child: _PeerMessageBubble(
                                record: item,
                                onCopyText: () async {
                                  await Clipboard.setData(
                                    ClipboardData(text: item.content),
                                  );
                                  if (!mounted) return;
                                  _showSnack('已复制到剪贴板');
                                },
                                onOpenFile: () async {
                                  final ok = await router
                                      .exportOrRevealReceivedFile(item);
                                  if (!mounted) return;
                                  _showSnack(
                                    ok ? '已导出或打开已接收文件' : '未完成导出（已取消或文件不存在）',
                                  );
                                },
                              ),
                            );
                          },
                        ),
                ),
                _buildComposer(hasText: hasText, showDesktop: showDesktop),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildComposer({required bool hasText, required bool showDesktop}) {
    return Container(
      decoration: const BoxDecoration(
        color: FotaPalette.surfaceCard,
        border: Border(top: BorderSide(color: FotaPalette.borderSubtle)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 36,
                      child: OutlinedButton.icon(
                        key: const ValueKey('peer_send_photo_btn'),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: _sending
                            ? null
                            : () => _pickAndSend(PickFileKind.image),
                        icon: const Icon(
                          Icons.photo_outlined,
                          size: 17,
                          color: FotaPalette.primary,
                        ),
                        label: const Text('传照片'),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: SizedBox(
                      height: 36,
                      child: OutlinedButton.icon(
                        key: const ValueKey('peer_send_file_btn'),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: _sending
                            ? null
                            : () => _pickAndSend(PickFileKind.any),
                        icon: const Icon(
                          Icons.insert_drive_file_outlined,
                          size: 17,
                          color: FotaPalette.primary,
                        ),
                        label: const Text('传文件'),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    height: 36,
                    child: OutlinedButton.icon(
                      key: const ValueKey('peer_send_clipboard_btn'),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: _sending ? null : _sendClipboard,
                      icon: const Icon(
                        Icons.bolt_rounded,
                        size: 17,
                        color: FotaPalette.primary,
                      ),
                      label: const Text('剪贴板'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('peer_text_input'),
                      controller: _textController,
                      focusNode: _textFocusNode,
                      onChanged: (_) => setState(() {
                        _draftRevision++;
                      }),
                      minLines: 1,
                      maxLines: 4,
                      textInputAction: showDesktop
                          ? TextInputAction.newline
                          : TextInputAction.send,
                      onSubmitted: showDesktop ? null : (_) => _sendText(),
                      style: const TextStyle(
                        fontSize: 14,
                        color: FotaPalette.textPrimary,
                      ),
                      decoration: InputDecoration(
                        hintText: showDesktop
                            ? 'Enter 发送、Shift+Enter 换行，或拖入 / Ctrl+V 粘贴文件…'
                            : '输入文字或链接，直接发给此设备…',
                        hintStyle: const TextStyle(
                          fontSize: 13,
                          color: FotaPalette.textMuted,
                        ),
                        filled: true,
                        fillColor: FotaPalette.surfaceMuted,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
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
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    height: 44,
                    child: FilledButton(
                      key: const ValueKey('peer_send_text_btn'),
                      onPressed: _sending ? null : _sendText,
                      child: _sending
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : Text(hasText ? '发送' : '发剪贴板'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PeerMessageBubble extends StatelessWidget {
  const _PeerMessageBubble({
    required this.record,
    required this.onCopyText,
    required this.onOpenFile,
  });

  final TransferRecord record;
  final VoidCallback onCopyText;
  final VoidCallback onOpenFile;

  @override
  Widget build(BuildContext context) {
    final isSent = record.direction == TransferDirection.sent;
    final isFile = record.kind == TransferKind.file;
    final isImage = record.mimeType?.toLowerCase().startsWith('image/') ?? false;
    final hasSavedFile =
        !isSent && isFile && (record.savedPath?.isNotEmpty ?? false);

    final bgColor = isSent ? FotaPalette.primary : FotaPalette.surfaceCard;
    final fgColor = isSent ? Colors.white : FotaPalette.textPrimary;
    final subColor = isSent
        ? Colors.white.withValues(alpha: 0.78)
        : FotaPalette.textSecondary;

    final statusParts = <String>[record.channel.label];
    if (isSent) {
      statusParts.add(record.deliveryStatus.label);
    }
    if (isFile && record.fileSize != null && record.fileSize! > 0) {
      statusParts.add(SharedFileAttachment.formatBytes(record.fileSize!));
    }
    if (isSent &&
        isFile &&
        record.totalChunks != null &&
        record.completedChunks != null &&
        record.deliveryStatus != DeliveryStatus.delivered) {
      statusParts.add('${record.completedChunks}/${record.totalChunks}');
    }

    final bubbleRadius = BorderRadius.only(
      topLeft: const Radius.circular(16),
      topRight: const Radius.circular(16),
      bottomLeft: Radius.circular(isSent ? 16 : 4),
      bottomRight: Radius.circular(isSent ? 4 : 16),
    );

    return Align(
      alignment: isSent ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.78,
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: bubbleRadius,
            border: isSent
                ? null
                : Border.all(color: FotaPalette.borderSubtle),
            boxShadow: const [
              BoxShadow(
                color: Color(0x0A0F172A),
                blurRadius: 8,
                offset: Offset(0, 2),
              ),
            ],
          ),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              key: ValueKey('peer_bubble_${record.id}'),
              borderRadius: bubbleRadius,
              onTap: hasSavedFile ? onOpenFile : null,
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (isFile)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            isImage
                                ? Icons.image_outlined
                                : Icons.insert_drive_file_outlined,
                            size: 19,
                            color: fgColor,
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              record.fileName ?? record.content,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: fgColor,
                              ),
                            ),
                          ),
                        ],
                      )
                    else
                      SelectableText(
                        record.content,
                        style: TextStyle(
                          fontSize: 14,
                          color: fgColor,
                          height: 1.35,
                        ),
                      ),
                    const SizedBox(height: 6),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            statusParts.join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11, color: subColor),
                          ),
                        ),
                        if (hasSavedFile) ...[
                          const SizedBox(width: 8),
                          InkWell(
                            onTap: onOpenFile,
                            borderRadius: BorderRadius.circular(6),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 2,
                              ),
                              child: Text(
                                '打开',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: isSent
                                      ? Colors.white
                                      : FotaPalette.primary,
                                ),
                              ),
                            ),
                          ),
                        ] else if (!isFile) ...[
                          const SizedBox(width: 8),
                          InkWell(
                            onTap: onCopyText,
                            borderRadius: BorderRadius.circular(6),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 2,
                              ),
                              child: Text(
                                '复制',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: isSent
                                      ? Colors.white
                                      : FotaPalette.primary,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
