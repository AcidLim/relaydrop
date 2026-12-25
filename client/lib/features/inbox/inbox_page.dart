/// 收件箱页：待接收列表、接受/拒收、过期倒计时。
library;

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../demo/models.dart';
import '../../shared/format.dart';

class InboxPage extends ConsumerWidget {
  const InboxPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final transfers = ref.watch(inboxProvider);
    if (transfers.isEmpty) {
      return const EmptyState(
        icon: Icons.inbox_outlined,
        title: '收件箱是空的',
        message: '其他设备发来的文件会暂存在服务器上，\n上线后在这里手动接收或拒收',
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.all(RdSpacing.md),
      itemCount: transfers.length,
      separatorBuilder: (context, index) =>
          const SizedBox(height: RdSpacing.sm),
      itemBuilder: (context, index) =>
          _TransferCard(transfer: transfers[index]),
    );
  }
}

class _TransferCard extends ConsumerWidget {
  const _TransferCard({required this.transfer});

  final Transfer transfer;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final notifier = ref.read(inboxProvider.notifier);
    final isReady = transfer.status == TransferStatus.ready;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(RdSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '来自 ${transfer.senderNameSnapshot}',
                    style: theme.textTheme.titleMedium,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Chip(
                  label: Text(transfer.status.label),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  labelStyle: theme.textTheme.labelSmall,
                ),
              ],
            ),
            if (transfer.message != null) ...[
              const SizedBox(height: RdSpacing.xs),
              Text(
                '“${transfer.message}”',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(height: RdSpacing.sm),
            for (final file in transfer.files)
              Row(
                children: [
                  const Icon(Icons.insert_drive_file_outlined, size: 18),
                  const SizedBox(width: RdSpacing.sm),
                  Expanded(
                    child: Text(
                      file.name,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Text(
                    formatBytes(file.size),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            const SizedBox(height: RdSpacing.sm),
            Text(
              '共 ${transfer.files.length} 个文件 · '
              '${formatBytes(transfer.totalSize)} · '
              '${formatExpiry(transfer.expiresAt)}',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: RdSpacing.md),
            if (isReady)
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () {
                        notifier.reject(transfer.id);
                        _snack(context, '已拒收，服务器暂存文件将被删除');
                      },
                      child: const Text('拒收'),
                    ),
                  ),
                  const SizedBox(width: RdSpacing.sm),
                  Expanded(
                    child: RdPrimaryButton(
                      label: '接收',
                      icon: Icons.download_outlined,
                      expanded: true,
                      onPressed: () => notifier.accept(transfer.id),
                    ),
                  ),
                ],
              )
            else ...[
              const TransferProgressBar(
                progress: 0.35,
                label: '正在接收（演示）',
              ),
              const SizedBox(height: RdSpacing.md),
              RdPrimaryButton(
                label: '完成接收（演示）',
                icon: Icons.check_outlined,
                expanded: true,
                onPressed: () {
                  notifier.acknowledge(transfer.id);
                  _snack(context, '已确认收妥，服务器暂存文件将被删除');
                },
              ),
            ],
          ],
        ),
      ),
    );
  }

  void _snack(BuildContext context, String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }
}
