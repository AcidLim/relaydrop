/// 发件记录页：本机发出的传输及状态流转
/// （上传中 → 待接收 → 接收中 → 已完成/拒收/过期/取消），
/// uploading/ready 可取消并释放服务器配额。
library;

import 'dart:async';

import 'package:core_domain/core_domain.dart';
import 'package:design_system/design_system.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/providers.dart';
import '../../data/error_messages.dart';
import '../../shared/format.dart';
import '../../shared/platform_icon.dart';

class SentPage extends ConsumerWidget {
  const SentPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(sentProvider);
    final notifier = ref.read(sentProvider.notifier);
    final devices = ref.watch(devicesProvider).items;
    final deviceNames = {for (final d in devices) d.id: d.name};

    if (state.loading && !state.hasLoaded) {
      return const Center(child: CircularProgressIndicator());
    }
    if (state.items.isEmpty) {
      return RefreshIndicator(
        onRefresh: notifier.refresh,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: [
            SizedBox(height: MediaQuery.sizeOf(context).height * 0.2),
            EmptyState(
              icon: Icons.history_outlined,
              title: state.errorMessage == null ? '还没有发件记录' : '加载失败',
              message: state.errorMessage ?? '发送过的文件和状态会显示在这里。下拉可刷新。',
              actionLabel: '刷新',
              onAction: notifier.refresh,
            ),
          ],
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: notifier.refresh,
      child: ListView.separated(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(RdSpacing.md),
        itemCount: state.items.length + (state.errorMessage == null ? 0 : 1),
        separatorBuilder: (context, index) =>
            const SizedBox(height: RdSpacing.sm),
        itemBuilder: (context, index) {
          if (state.errorMessage != null && index == 0) {
            return WarningBanner(message: state.errorMessage!);
          }
          final transfer =
              state.items[index - (state.errorMessage == null ? 0 : 1)];
          return _SentCard(
            transfer: transfer,
            recipientName: deviceNames[transfer.recipientDeviceId] ?? '已解绑的设备',
          );
        },
      ),
    );
  }
}

class _SentCard extends ConsumerWidget {
  const _SentCard({required this.transfer, required this.recipientName});

  final Transfer transfer;
  final String recipientName;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final expired = transfer.isExpiredAt(DateTime.now().toUtc());
    final canCancel = transfer.status.canCancel && !expired;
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
                    '发给 $recipientName',
                    style: theme.textTheme.titleMedium,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Chip(
                  label: Text(
                    expired ? '已过期' : transferStatusLabel(transfer.status),
                  ),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  labelStyle: theme.textTheme.labelSmall,
                ),
              ],
            ),
            if (transfer.message != null && transfer.message!.isNotEmpty) ...[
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
                    child: Text(file.name, overflow: TextOverflow.ellipsis),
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
              '${formatBytes(transfer.totalSize)}'
              '${transfer.createdAt == null ? '' : ' · ${formatDateTime(transfer.createdAt!)} 发送'}'
              '${transfer.expiresAt == null || transfer.status.isTerminal ? '' : ' · ${formatExpiry(transfer.expiresAt!)}'}',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (canCancel) ...[
              const SizedBox(height: RdSpacing.md),
              OutlinedButton.icon(
                onPressed: () => unawaited(_cancel(context, ref)),
                icon: const Icon(Icons.cancel_outlined),
                label: const Text('取消这笔发送'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _cancel(BuildContext context, WidgetRef ref) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('取消这笔发送？'),
        content: const Text('服务器上的暂存文件会被删除，对方将无法再接收。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('不取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('取消发送'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    try {
      await ref.read(sentProvider.notifier).cancel(transfer.id);
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('已取消，暂存文件将被删除')));
      }
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(userMessageForError(error))));
      }
    }
  }
}
