import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/models.dart';
import '../../core/platform/platform_adapter.dart';
import '../../services/router/transfer_router.dart';
import '../theme/fota_theme.dart';

class _TimelineEntry {
  const _TimelineEntry({
    required this.timestamp,
    this.record,
    this.diskFile,
  });

  final DateTime timestamp;
  final TransferRecord? record;
  final ReceivedDiskFile? diskFile;
}

class HistoryPage extends StatelessWidget {
  const HistoryPage({
    super.key,
    required this.router,
    this.isAndroidOverride,
  });

  final TransferRouter router;
  final bool? isAndroidOverride;

  IconData _leadingIcon(TransferRecord item) {
    if (item.kind == TransferKind.file) {
      final isImg = item.mimeType?.toLowerCase().startsWith('image/') ?? false;
      return isImg ? Icons.image_outlined : Icons.insert_drive_file_outlined;
    }
    return item.direction == TransferDirection.sent
        ? Icons.north_east_rounded
        : Icons.south_west_rounded;
  }

  String _normalizePath(String path) {
    var normalized = path.trim().replaceAll('\\', '/');
    if (normalized.startsWith('/data/user/0/')) {
      normalized = '/data/data/${normalized.substring('/data/user/0/'.length)}';
    }
    return normalized.toLowerCase();
  }

  List<_TimelineEntry> _buildMergedTimeline(
    List<TransferRecord> items,
    List<ReceivedDiskFile> diskFiles,
  ) {
    final diskByNormalizedPath = <String, ReceivedDiskFile>{
      for (final f in diskFiles) _normalizePath(f.filePath): f,
    };
    final matchedDiskPaths = <String>{};
    final matchedByIndex = List<ReceivedDiskFile?>.filled(items.length, null);

    // Pass 1: reserve all exact normalized-path matches first so a newer
    // record whose file was renamed/deleted cannot steal an older record's file.
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final savedPath = item.savedPath;
      if (item.direction == TransferDirection.received &&
          item.kind == TransferKind.file &&
          savedPath != null &&
          savedPath.isNotEmpty) {
        final candidate = diskByNormalizedPath[_normalizePath(savedPath)];
        if (candidate != null && !matchedDiskPaths.contains(candidate.filePath)) {
          matchedByIndex[i] = candidate;
          matchedDiskPaths.add(candidate.filePath);
        }
      }
    }

    // Pass 2: fallback to basename + size matching only for still-unmatched records.
    for (var i = 0; i < items.length; i++) {
      if (matchedByIndex[i] != null) continue;
      final item = items[i];
      if (item.direction == TransferDirection.received &&
          item.kind == TransferKind.file &&
          item.fileName != null &&
          item.fileName!.isNotEmpty) {
        final targetName = item.fileName!.toLowerCase();
        for (final file in diskFiles) {
          if (matchedDiskPaths.contains(file.filePath)) continue;
          if (file.fileName.toLowerCase() == targetName &&
              (item.fileSize == null || file.sizeBytes == item.fileSize)) {
            matchedByIndex[i] = file;
            matchedDiskPaths.add(file.filePath);
            break;
          }
        }
      }
    }

    final entries = <_TimelineEntry>[
      for (var i = 0; i < items.length; i++)
        _TimelineEntry(
          timestamp: items[i].createdAt,
          record: items[i],
          diskFile: matchedByIndex[i],
        ),
    ];

    for (final file in diskFiles) {
      if (matchedDiskPaths.contains(file.filePath)) continue;
      entries.add(
        _TimelineEntry(
          timestamp: file.modifiedAt,
          diskFile: file,
        ),
      );
    }

    entries.sort((a, b) => b.timestamp.compareTo(a.timestamp));
    return entries;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: router,
      builder: (context, _) => _buildContent(context),
    );
  }

  Widget _buildContent(BuildContext context) {
    final diskFiles = router.receivedFiles;
    final items = router.history;
    final entries = _buildMergedTimeline(items, diskFiles);
    final isAndroid = isAndroidOverride ??
        (PlatformAdapter.currentPlatform == DevicePlatform.android);

    if (entries.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  color: FotaPalette.surfaceCard,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: FotaPalette.borderSubtle),
                ),
                child: const Icon(
                  Icons.history_rounded,
                  size: 28,
                  color: FotaPalette.textMuted,
                ),
              ),
              const SizedBox(height: 14),
              const Text(
                '暂无隔空传送记录',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: FotaPalette.textPrimary,
                ),
              ),
              const SizedBox(height: 6),
              TextButton.icon(
                onPressed: router.refreshReceivedFiles,
                icon: const Icon(Icons.refresh_rounded, size: 17),
                label: const Text('刷新已收文件'),
              ),
            ],
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '传送记录 (${entries.length})',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: FotaPalette.textSecondary,
                ),
              ),
            ),
            IconButton(
              tooltip: '刷新已收文件',
              visualDensity: VisualDensity.compact,
              onPressed: router.refreshReceivedFiles,
              icon: const Icon(
                Icons.refresh_rounded,
                size: 18,
                color: FotaPalette.textSecondary,
              ),
            ),
            if (items.isNotEmpty)
              TextButton.icon(
                key: const ValueKey('history_clear_btn'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: router.clearHistory,
                icon: const Icon(Icons.delete_outline_rounded, size: 16),
                label: const Text('清空记录'),
              ),
          ],
        ),
        const SizedBox(height: 6),
        for (var index = 0; index < entries.length; index++) ...[
          if (index > 0) const SizedBox(height: 8),
          _buildTimelineCard(
            context,
            entries[index],
            isAndroid: isAndroid,
          ),
        ],
      ],
    );
  }

  Widget _buildTimelineCard(
    BuildContext context,
    _TimelineEntry entry, {
    required bool isAndroid,
  }) {
    final record = entry.record;
    final diskFile = entry.diskFile;
    final revealTooltip = isAndroid ? '导出 / 分享' : '打开目录';

    // Disk-only received file (persisted across restart or history clear).
    if (record == null && diskFile != null) {
      return FotaSurfaceCard(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: FotaPalette.successSoft,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(
                diskFile.isImage
                    ? Icons.image_outlined
                    : Icons.insert_drive_file_outlined,
                size: 19,
                color: FotaPalette.success,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    diskFile.fileName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                      color: FotaPalette.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '已接收文件 · ${SharedFileAttachment.formatBytes(diskFile.sizeBytes)}',
                    style: const TextStyle(
                      fontSize: 12,
                      color: FotaPalette.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: revealTooltip,
              visualDensity: VisualDensity.compact,
              icon: const Icon(
                Icons.save_alt,
                size: 20,
                color: FotaPalette.primary,
              ),
              onPressed: () async {
                final ok = await router.exportOrRevealDiskFile(diskFile);
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      ok ? '已导出或打开已接收文件' : '未完成导出（已取消或文件不存在）',
                    ),
                  ),
                );
              },
            ),
            IconButton(
              tooltip: '删除',
              visualDensity: VisualDensity.compact,
              icon: const Icon(
                Icons.delete_forever_outlined,
                size: 20,
                color: FotaPalette.textMuted,
              ),
              onPressed: () async {
                final ok = await router.deleteReceivedDiskFile(diskFile);
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      ok ? '已从接收目录移除文件' : '删除文件失败',
                    ),
                  ),
                );
              },
            ),
          ],
        ),
      );
    }

    final item = record!;
    final isSent = item.direction == TransferDirection.sent;
    final isFile = item.kind == TransferKind.file;
    final hasSavedFile = !isSent &&
        isFile &&
        ((item.savedPath != null && item.savedPath!.isNotEmpty) ||
            diskFile != null);
    final statusSuffix = isSent ? ' · ${item.deliveryStatus.label}' : '';
    final chunkProgress = (isSent &&
            isFile &&
            item.totalChunks != null &&
            item.completedChunks != null &&
            item.deliveryStatus != DeliveryStatus.delivered)
        ? ' (${item.completedChunks}/${item.totalChunks})'
        : '';

    return FotaSurfaceCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: isSent ? FotaPalette.primarySoft : FotaPalette.successSoft,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              _leadingIcon(item),
              size: 19,
              color: isSent ? FotaPalette.primary : FotaPalette.success,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.content,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    color: FotaPalette.textPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '${isSent ? '发给' : '来自'} ${item.peerName} · ${item.channel.label}$statusSuffix$chunkProgress',
                  style: const TextStyle(
                    fontSize: 12,
                    color: FotaPalette.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          if (hasSavedFile) ...[
            IconButton(
              tooltip: revealTooltip,
              visualDensity: VisualDensity.compact,
              icon: const Icon(
                Icons.save_alt,
                size: 20,
                color: FotaPalette.primary,
              ),
              onPressed: () async {
                final ok = diskFile != null
                    ? await router.exportOrRevealDiskFile(diskFile)
                    : await router.exportOrRevealReceivedFile(item);
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      ok ? '已导出或打开已接收文件' : '未完成导出（已取消或文件不存在）',
                    ),
                  ),
                );
              },
            ),
            if (diskFile != null)
              IconButton(
                tooltip: '删除',
                visualDensity: VisualDensity.compact,
                icon: const Icon(
                  Icons.delete_forever_outlined,
                  size: 20,
                  color: FotaPalette.textMuted,
                ),
                onPressed: () async {
                  final ok = await router.deleteReceivedDiskFile(diskFile);
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        ok ? '已从接收目录移除文件' : '删除文件失败',
                      ),
                    ),
                  );
                },
              ),
          ] else
            IconButton(
              tooltip: '复制',
              visualDensity: VisualDensity.compact,
              icon: const Icon(
                Icons.copy_rounded,
                size: 18,
                color: FotaPalette.textSecondary,
              ),
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: item.content));
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('已复制到剪贴板')),
                );
              },
            ),
        ],
      ),
    );
  }
}
