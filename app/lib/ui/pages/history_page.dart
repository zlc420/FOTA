import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/models.dart';
import '../../services/router/transfer_router.dart';

class HistoryPage extends StatelessWidget {
  const HistoryPage({super.key, required this.router});

  final TransferRouter router;

  IconData _leadingIcon(TransferRecord item) {
    if (item.kind == TransferKind.file) {
      final isImg = item.mimeType?.toLowerCase().startsWith('image/') ?? false;
      return isImg ? Icons.image_outlined : Icons.insert_drive_file_outlined;
    }
    return item.direction == TransferDirection.sent
        ? Icons.north_east
        : Icons.south_west;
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
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('暂无隔空传送记录'),
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: router.refreshReceivedFiles,
              icon: const Icon(Icons.refresh, size: 18),
              label: const Text('刷新已收文件目录'),
            ),
          ],
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (diskFiles.isNotEmpty) ...[
          Row(
            children: [
              Text(
                '已保存的接收文件 (${diskFiles.length}) · 重启保留',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const Spacer(),
              TextButton.icon(
                onPressed: router.refreshReceivedFiles,
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('刷新'),
              ),
            ],
          ),
          const SizedBox(height: 4),
          for (final file in diskFiles) ...[
            Card(
              child: ListTile(
                leading: CircleAvatar(
                  child: Icon(
                    file.isImage
                        ? Icons.image_outlined
                        : Icons.folder_zip_outlined,
                  ),
                ),
                title: Text(
                  file.fileName,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  '${SharedFileAttachment.formatBytes(file.sizeBytes)} · 点击右侧按钮可导出另存或定位查看',
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: '导出另存或打开所在文件夹',
                      icon: const Icon(Icons.save_alt),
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
                      icon: const Icon(Icons.delete_forever_outlined),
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
            ),
            const SizedBox(height: 8),
          ],
          if (items.isNotEmpty) const Divider(height: 24),
        ],
        if (items.isNotEmpty) ...[
          Row(
            children: [
              Text(
                '最近 ${items.length} 条记录（仅内存保留）',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const Spacer(),
              TextButton.icon(
                onPressed: router.clearHistory,
                icon: const Icon(Icons.delete_outline, size: 18),
                label: const Text('清空'),
              ),
            ],
          ),
          const SizedBox(height: 8),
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
    final pathNote = hasSavedFile
        ? (alreadyListedInDiskSection
            ? '\n已存入上方接收文件目录（清空记录或重启后仍可导出）'
            : '\n已接收文件，点击右侧按钮可导出另存或定位查看')
        : '';
    final copyValue =
        (isFile && item.savedPath != null) ? item.savedPath! : item.content;

    return Card(
      child: ListTile(
        leading: CircleAvatar(
          child: Icon(_leadingIcon(item)),
        ),
        title: Text(
          item.content,
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(
          '${isSent ? '发给' : '来自'} ${item.peerName} · ${item.channel.label}$statusSuffix$chunkProgress$pathNote',
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hasSavedFile && !alreadyListedInDiskSection)
              IconButton(
                tooltip: '导出另存或打开所在文件夹',
                icon: const Icon(Icons.save_alt),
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
              tooltip: (isFile && item.savedPath != null)
                  ? '复制文件保存路径'
                  : '复制到剪贴板',
              icon: const Icon(Icons.copy),
              onPressed: () async {
                await Clipboard.setData(
                  ClipboardData(text: copyValue),
                );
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
      ),
    );
  }
}
