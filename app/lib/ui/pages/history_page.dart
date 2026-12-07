import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/models.dart';
import '../../services/router/transfer_router.dart';
import '../theme/fota_theme.dart';

class HistoryPage extends StatelessWidget {
  const HistoryPage({super.key, required this.router});

  final TransferRouter router;

  IconData _leadingIcon(TransferRecord item) {
    if (item.kind == TransferKind.file) {
      final isImg = item.mimeType?.toLowerCase().startsWith('image/') ?? false;
      return isImg ? Icons.image_outlined : Icons.insert_drive_file_outlined;
    }
    return item.direction == TransferDirection.sent
        ? Icons.north_east_rounded
        : Icons.south_west_rounded;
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

    if (items.isEmpty && diskFiles.isEmpty) {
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
        if (diskFiles.isNotEmpty) ...[
          Row(
            children: [
              Expanded(
                child: Text(
                  '已保存的接收文件 (${diskFiles.length}) · 重启保留',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: FotaPalette.textSecondary,
                  ),
                ),
              ),
              TextButton.icon(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: router.refreshReceivedFiles,
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: const Text('刷新'),
              ),
            ],
          ),
          const SizedBox(height: 6),
          for (final file in diskFiles) ...[
            FotaSurfaceCard(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: FotaPalette.primarySoft,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      file.isImage
                          ? Icons.image_outlined
                          : Icons.folder_zip_outlined,
                      size: 20,
                      color: FotaPalette.primary,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          file.fileName,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: FotaPalette.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          SharedFileAttachment.formatBytes(file.sizeBytes),
                          style: const TextStyle(
                            fontSize: 12,
                            color: FotaPalette.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '导出另存或打开所在文件夹',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(
                      Icons.save_alt,
                      size: 20,
                      color: FotaPalette.primary,
                    ),
                    onPressed: () async {
                      final ok = await router.exportOrRevealDiskFile(file);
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
                    tooltip: '从接收目录删除此文件',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(
                      Icons.delete_forever_outlined,
                      size: 20,
                      color: FotaPalette.textMuted,
                    ),
                    onPressed: () async {
                      final ok = await router.deleteReceivedDiskFile(file);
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
            ),
            const SizedBox(height: 8),
          ],
          if (items.isNotEmpty) const SizedBox(height: 8),
        ],
        if (items.isNotEmpty) ...[
          Row(
            children: [
              Expanded(
                child: Text(
                  '最近 ${items.length} 条记录',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: FotaPalette.textSecondary,
                  ),
                ),
              ),
              TextButton.icon(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: router.clearHistory,
                icon: const Icon(Icons.delete_outline_rounded, size: 16),
                label: const Text('清空'),
              ),
            ],
          ),
          const SizedBox(height: 6),
          for (var index = 0; index < items.length; index++) ...[
            if (index > 0) const SizedBox(height: 8),
            _buildHistoryCard(
              context,
              items[index],
              alreadyListedInDiskSection: diskFiles.any(
                (f) => f.filePath == items[index].savedPath,
              ),
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildHistoryCard(
    BuildContext context,
    TransferRecord item, {
    required bool alreadyListedInDiskSection,
  }) {
    final isSent = item.direction == TransferDirection.sent;
    final isFile = item.kind == TransferKind.file;
    final hasSavedFile = !isSent &&
        isFile &&
        item.savedPath != null &&
        item.savedPath!.isNotEmpty;
    final statusSuffix = isSent ? ' · ${item.deliveryStatus.label}' : '';
    final chunkProgress = (isSent &&
            isFile &&
            item.totalChunks != null &&
            item.completedChunks != null &&
            item.deliveryStatus != DeliveryStatus.delivered)
        ? ' (${item.completedChunks}/${item.totalChunks})'
        : '';
    final copyValue =
        (isFile && item.savedPath != null) ? item.savedPath! : item.content;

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
          if (hasSavedFile && !alreadyListedInDiskSection)
            IconButton(
              tooltip: '导出另存或打开所在文件夹',
              visualDensity: VisualDensity.compact,
              icon: const Icon(
                Icons.save_alt,
                size: 20,
                color: FotaPalette.primary,
              ),
              onPressed: () async {
                final ok = await router.exportOrRevealReceivedFile(item);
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
            tooltip:
                (isFile && item.savedPath != null) ? '复制文件保存路径' : '复制到剪贴板',
            visualDensity: VisualDensity.compact,
            icon: const Icon(
              Icons.copy_rounded,
              size: 18,
              color: FotaPalette.textSecondary,
            ),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: copyValue));
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    (isFile && item.savedPath != null)
                        ? '已复制文件保存路径'
                        : '已复制到剪贴板',
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}
