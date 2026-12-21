import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/config/app_config.dart';
import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../../core/storage/settings_store.dart';
import '../../services/router/transfer_router.dart';
import '../theme/fota_theme.dart';
import '../widgets/pairing_sheet.dart';
import 'peer_transfer_page.dart';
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
  late final FocusNode _textFocusNode;
  late final FocusNode _pageFocusNode;
  bool _sending = false;
  bool _pastingClipboard = false;
  int _draftRevision = 0;
  String? _inFlightText;
  List<SharedFileAttachment> _attachedFiles = const <SharedFileAttachment>[];
  List<SharedFileAttachment> _inFlightFiles = const <SharedFileAttachment>[];
  int _fileDraftRevision = 0;

  bool get _isDesktop =>
      widget.showDesktopOptionsOverride ??
      (PlatformAdapter.currentPlatform == DevicePlatform.windows ||
          PlatformAdapter.currentPlatform == DevicePlatform.macos);

  @override
  void initState() {
    super.initState();
    _textFocusNode = FocusNode(onKeyEvent: _handleTextKeyEvent);
    _pageFocusNode = FocusNode(onKeyEvent: _handlePageKeyEvent);
    widget.router.addListener(_onRouterChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _consumeSharedDraftsIfPresent();
    });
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
      unawaited(_pasteFilesFromClipboard());
      // Return ignored so standard plain-text paste continues uninterrupted
      // when the clipboard contains text instead of files/screenshots.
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
        if (!_sending &&
            (_textController.text.trim().isNotEmpty ||
                _attachedFiles.isNotEmpty)) {
          unawaited(_sendPrimaryAction());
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
      unawaited(_pasteFilesFromClipboard());
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _pasteFilesFromClipboard() async {
    if (_pastingClipboard || _sending) return;
    _pastingClipboard = true;
    try {
      final payload = await widget.router.readClipboardPayload(
        materializeFile: true,
      );
      if (!mounted || payload == null || payload.allFiles.isEmpty) return;
      final pastedFiles = payload.allFiles;
      setState(() {
        _fileDraftRevision++;
        final unsentExisting = _inFlightFiles.isEmpty
            ? _attachedFiles
            : _attachedFiles
                .where((f) => !_inFlightFiles.contains(f))
                .toList(growable: false);
        _attachedFiles = List<SharedFileAttachment>.unmodifiable([
          ...unsentExisting,
          ...pastedFiles,
        ]);
      });
      _syncDraftProtectedPaths();
      final label = pastedFiles.length == 1
          ? '已粘贴文件「${pastedFiles.first.fileName}」，按 Enter 或点击发送即可传送'
          : '已粘贴 ${pastedFiles.length} 个文件，按 Enter 或点击发送即可传送';
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(label)));
    } finally {
      _pastingClipboard = false;
    }
  }

  void _syncDraftProtectedPaths() {
    widget.router.setDraftProtectedFilePaths(
      _attachedFiles.map((f) => f.path),
    );
  }

  @override
  void didUpdateWidget(covariant HomePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.router != widget.router) {
      oldWidget.router.removeListener(_onRouterChanged);
      oldWidget.router.setDraftProtectedFilePaths(const <String>[]);
      widget.router.addListener(_onRouterChanged);
      _syncDraftProtectedPaths();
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
      setState(() {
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
      });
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
      _syncDraftProtectedPaths();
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
    widget.router.setDraftProtectedFilePaths(const <String>[]);
    _textFocusNode.dispose();
    _pageFocusNode.dispose();
    _textController.dispose();
    super.dispose();
  }

  Future<void> _sendClipboard({PeerDevice? target}) async {
    if (target == null) {
      await widget.router.quickDispatchClipboard();
      return;
    }
    setState(() => _sending = true);
    final result = await widget.router.sendClipboard(target: target);
    if (!mounted) return;
    setState(() => _sending = false);
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(result.message)));
  }

  Future<void> _sendText({PeerDevice? target}) async {
    final text = _textController.text;
    if (target == null) {
      if (text.trim().isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('发送内容不能为空')),
        );
        return;
      }
      setState(() {
        _draftRevision++;
        _textController.clear();
      });
      await widget.router.quickDispatchText(text, waitForPeer: false);
      return;
    }
    final sentRevision = _draftRevision;
    setState(() {
      _sending = true;
      _inFlightText = text;
    });
    final result = await widget.router.sendText(text, target: target);
    if (!mounted) return;
    setState(() {
      _sending = false;
      _inFlightText = null;
    });
    if (result.shouldClearComposer &&
        _draftRevision == sentRevision &&
        _textController.text == text) {
      setState(() {
        _draftRevision++;
        _textController.clear();
      });
    } else if (!result.shouldClearComposer &&
        _draftRevision != sentRevision &&
        text.trim().isNotEmpty &&
        !_textController.text.contains(text)) {
      setState(() {
        _draftRevision++;
        final current = _textController.text;
        final restored = current.isEmpty ? text : '$text\n$current';
        _textController.text = restored;
        _textController.selection =
            TextSelection.collapsed(offset: restored.length);
      });
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(result.message)));
  }

  Future<void> _pickFile({PickFileKind kind = PickFileKind.any}) async {
    final picked = await widget.router.pickFile(kind: kind);
    if (!mounted || picked == null) return;
    if (_attachedFiles.isEmpty && _textController.text.trim().isEmpty) {
      await widget.router.quickDispatchFiles(
        <SharedFileAttachment>[picked],
        waitForPeer: false,
      );
      return;
    }
    setState(() {
      _fileDraftRevision++;
      _attachedFiles = List<SharedFileAttachment>.unmodifiable([
        ..._attachedFiles,
        picked,
      ]);
    });
    _syncDraftProtectedPaths();
  }

  Future<void> _sendAttachedFiles({PeerDevice? target}) async {
    final attachments = _attachedFiles;
    if (attachments.isEmpty) return;
    if (target == null) {
      setState(() {
        _fileDraftRevision++;
        _attachedFiles = const <SharedFileAttachment>[];
      });
      _syncDraftProtectedPaths();
      await widget.router.quickDispatchFiles(attachments, waitForPeer: false);
      return;
    }

    final sentFileRevision = _fileDraftRevision;
    final effectiveTarget = target;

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
    _syncDraftProtectedPaths();
    final msg = attachments.length == 1
        ? lastResult.message
        : (remainingFailed.isEmpty
            ? '全部 ${attachments.length} 个文件已发送（${lastResult.message}）'
            : '已发送 ${attachments.length - remainingFailed.length}/${attachments.length} 个文件，失败项已保留');
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _sendPrimaryAction() async {
    final hasText = _textController.text.trim().isNotEmpty;
    final hasFiles = _attachedFiles.isNotEmpty;
    if (!hasText && !hasFiles) {
      await _sendClipboard();
      return;
    }
    if (hasText && !hasFiles) {
      await _sendText();
      return;
    }
    if (!hasText && hasFiles) {
      await _sendAttachedFiles();
      return;
    }
    // Both text and files present: hand off both to the unified target picker.
    final text = _textController.text;
    final files = _attachedFiles;
    setState(() {
      _draftRevision++;
      _textController.clear();
      _fileDraftRevision++;
      _attachedFiles = const <SharedFileAttachment>[];
    });
    _syncDraftProtectedPaths();
    await widget.router.quickDispatchText(text, waitForPeer: false);
    await widget.router.quickDispatchFiles(files, waitForPeer: false);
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

  @override
  Widget build(BuildContext context) {
    final router = widget.router;
    final storageErr = router.storageError;
    final livePeerMap = <String, PeerDevice>{
      for (final p in router.peers) p.deviceId: p,
    };
    final trustedList =
        router.settings.trustedPeers.values.toList(growable: false);
    final isPaired = trustedList.isNotEmpty;
    final attachments = _attachedFiles;
    final hasText = _textController.text.trim().isNotEmpty;
    final hasFiles = attachments.isNotEmpty;
    final showDesktop = _isDesktop;

    final String primaryLabel;
    final IconData primaryIcon;
    if (hasText && hasFiles) {
      primaryLabel = '发送内容';
      primaryIcon = Icons.send_rounded;
    } else if (hasFiles) {
      primaryLabel = '发送文件 (${attachments.length})';
      primaryIcon = Icons.upload_file_rounded;
    } else if (hasText) {
      primaryLabel = '发送文字';
      primaryIcon = Icons.send_rounded;
    } else {
      primaryLabel = '发送剪贴板';
      primaryIcon = Icons.bolt_rounded;
    }

    final selfSubtitle = router.lanReady ? '本机 · 局域网就绪' : '本机 · 局域网待命';
    final selfDotColor =
        router.lanReady ? FotaPalette.primary : FotaPalette.textMuted;

    return Focus(
      focusNode: _pageFocusNode,
      autofocus: showDesktop,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
        if (storageErr != null) ...[
          FotaSurfaceCard(
            key: const ValueKey('home_storage_error_banner'),
            backgroundColor: const Color(0xFFFEF2F2),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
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
                const SizedBox(height: 8),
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

        // 1. Hero Focal Card: 隔空快传
        FotaSurfaceCard(
          key: const ValueKey('home_transfer_card'),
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
                focusNode: _textFocusNode,
                onChanged: (_) => setState(() => _draftRevision++),
                minLines: 3,
                maxLines: 5,
                style: const TextStyle(
                  fontSize: 14,
                  color: FotaPalette.textPrimary,
                ),
                decoration: InputDecoration(
                  hintText: showDesktop
                      ? '输入文字或链接（Enter 发送，Shift+Enter 换行），或拖入 / Ctrl+V 粘贴文件…'
                      : '输入文字或链接…',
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
                      IconButton(
                        tooltip: '移除待发文件',
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.close_rounded, size: 18),
                        onPressed: _sending
                            ? null
                            : () {
                                setState(() {
                                  _fileDraftRevision++;
                                  _attachedFiles =
                                      const <SharedFileAttachment>[];
                                });
                                _syncDraftProtectedPaths();
                              },
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    flex: 9,
                    child: SizedBox(
                      height: 44,
                      child: FilledButton.tonal(
                        key: const ValueKey('home_pick_photo_btn'),
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                        ),
                        onPressed: _sending
                            ? null
                            : () => _pickFile(kind: PickFileKind.image),
                        child: const FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.photo_library_outlined, size: 15),
                              SizedBox(width: 4),
                              Text(
                                '传照片',
                                maxLines: 1,
                                softWrap: false,
                                style: TextStyle(fontSize: 12.5),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    flex: 10,
                    child: SizedBox(
                      height: 44,
                      child: OutlinedButton(
                        key: const ValueKey('home_pick_file_btn'),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                        ),
                        onPressed: _sending
                            ? null
                            : () => _pickFile(kind: PickFileKind.any),
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.attach_file_rounded, size: 15),
                              const SizedBox(width: 4),
                              Text(
                                hasFiles ? '添加文件' : '选择文件',
                                maxLines: 1,
                                softWrap: false,
                                style: const TextStyle(fontSize: 12.5),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    flex: 12,
                    child: SizedBox(
                      height: 44,
                      child: FilledButton(
                        key: const ValueKey('home_primary_send_btn'),
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                        ),
                        onPressed: _sending ? null : _sendPrimaryAction,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(primaryIcon, size: 15),
                              const SizedBox(width: 4),
                              Text(
                                primaryLabel,
                                maxLines: 1,
                                softWrap: false,
                                style: const TextStyle(fontSize: 12.5),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),

        const SizedBox(height: 12),

        // 2. My Devices Card (Scheme A: self row + divider + paired devices / QuickPairingBox)
        FotaSurfaceCard(
          key: const ValueKey('home_devices_card'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      isPaired ? '我的设备 (${trustedList.length})' : '我的设备',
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
                      icon: const Icon(Icons.add_link_rounded, size: 17),
                      label: const Text('添加设备'),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              // Fixed first row: this device
              Row(
                key: const ValueKey('home_self_device_row'),
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: FotaPalette.primarySoft,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      _platformIcon(PlatformAdapter.currentPlatform),
                      size: 20,
                      color: FotaPalette.primary,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          router.settings.deviceName,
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
                                color: selfDotColor,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Flexible(
                              child: Text(
                                selfSubtitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: FotaPalette.textSecondary,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  TextButton(
                    key: const ValueKey('home_rename_device_btn'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: storageErr != null
                        ? null
                        : () => showRenameDeviceDialog(context, router),
                    child: const Text('改名'),
                  ),
                ],
              ),
              const Divider(height: 20, color: FotaPalette.borderSubtle),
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
                    onOpenPeer: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => PeerTransferPage(
                            router: router,
                            peerDeviceId: trustedList[i].deviceId,
                            showDesktopOptionsOverride:
                                widget.showDesktopOptionsOverride,
                          ),
                        ),
                      );
                    },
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
                      final peer = trustedList[i];
                      final confirmed = await showDialog<bool>(
                        context: context,
                        builder: (dialogCtx) => AlertDialog(
                          title: const Text('解除配对'),
                          content: Text(
                            trustedList.length > 1
                                ? '确定解除与「${peer.displayName}」的配对吗？其他已配对设备不受影响。'
                                : '确定解除与「${peer.displayName}」的配对吗？',
                          ),
                          actions: [
                            TextButton(
                              onPressed: () =>
                                  Navigator.of(dialogCtx).pop(false),
                              child: const Text('取消'),
                            ),
                            FilledButton(
                              onPressed: () =>
                                  Navigator.of(dialogCtx).pop(true),
                              child: const Text('解除配对'),
                            ),
                          ],
                        ),
                      );
                      if (confirmed != true || !context.mounted) return;
                      await router.unpairPeer(peer.deviceId);
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text('已解除与「${peer.displayName}」的配对'),
                        ),
                      );
                    },
                  ),
                ],
            ],
          ),
        ),
        ],
      ),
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
    required this.onOpenPeer,
    required this.onQuickSend,
    required this.onUnpair,
  });

  final TrustedPeer trusted;
  final PeerDevice? livePeer;
  final IconData platformIcon;
  final bool sending;
  final bool hasAttachment;
  final VoidCallback onOpenPeer;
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
        Expanded(
          child: InkWell(
            key: ValueKey('paired_device_row_${trusted.deviceId}'),
            borderRadius: BorderRadius.circular(12),
            onTap: onOpenPeer,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: online
                          ? FotaPalette.successSoft
                          : FotaPalette.surfaceMuted,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      platformIcon,
                      size: 20,
                      color: online
                          ? FotaPalette.success
                          : FotaPalette.textSecondary,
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
                ],
              ),
            ),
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
