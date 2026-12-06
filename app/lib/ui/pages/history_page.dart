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
    final items = router.history;
    if (items.isEmpty) {
      return const Center(
        child: Text('暂无隔空传送记录'),
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Row(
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
        ),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.all(16),
            itemCount: items.length,
            separatorBuilder: (_, _) => const SizedBox(height: 8),
            itemBuilder: (context, index) {
              final item = items[index];
              final isSent = item.direction == TransferDirection.sent;
              final isFile = item.kind == TransferKind.file;
              final hasSavedFile =
                  !isSent && isFile && item.savedPath != null && item.savedPath!.isNotEmpty;
              final statusSuffix =
                  isSent ? ' · ${item.deliveryStatus.label}' : '';
              final chunkProgress = (isSent &&
                      isFile &&
                      item.totalChunks != null &&
                      item.completedChunks != null &&
                      item.deliveryStatus != DeliveryStatus.delivered)
                  ? ' (${item.completedChunks}/${item.totalChunks})'
                  : '';
              final pathNote = hasSavedFile ? '\n已接收文件，点击右侧按钮可导出另存或定位查看' : '';
              final copyValue = (isFile && item.savedPath != null)
                  ? item.savedPath!
                  : item.content;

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
                      if (hasSavedFile)
                        IconButton(
                          tooltip: '导出另存或打开所在文件夹',
                          icon: const Icon(Icons.save_alt),
                          onPressed: () async {
                            final ok =
                                await router.exportOrRevealReceivedFile(item);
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
            },
          ),
        ),
      ],
    );
  }
}
