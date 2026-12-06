import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/models.dart';
import '../../services/router/transfer_router.dart';

class HistoryPage extends StatelessWidget {
  const HistoryPage({super.key, required this.router});

  final TransferRouter router;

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
              final statusSuffix =
                  isSent ? ' · ${item.deliveryStatus.label}' : '';
              return Card(
                child: ListTile(
                  leading: CircleAvatar(
                    child: Icon(isSent ? Icons.north_east : Icons.south_west),
                  ),
                  title: Text(
                    item.content,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    '${isSent ? '发给' : '来自'} ${item.peerName} · ${item.channel.label}$statusSuffix',
                  ),
                  trailing: IconButton(
                    tooltip: '复制到剪贴板',
                    icon: const Icon(Icons.copy),
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: item.content));
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('已复制到剪贴板')),
                      );
                    },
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
