/// 收件箱页：真列表、接受后下载到默认目录并校验、ack、拒收、
/// 过期倒计时。下载执行在传输 isolate，切换页面不中断；
/// 校验失败不 ack，可重新下载。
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

class InboxPage extends ConsumerWidget {
  const InboxPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(inboxProvider);
    final notifier = ref.read(inboxProvider.notifier);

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
              icon: Icons.inbox_outlined,
              title: state.errorMessage == null ? '收件箱是空的' : '加载失败',
              message: state.errorMessage ??
                  '其他设备发来的文件会暂存在服务器上，\n上线后在这里手动接收或拒收。下拉可刷新。',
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
          return _TransferCard(transfer: transfer);
        },
      ),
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
    final download = ref.watch(downloadProgressProvider)[transfer.id];
    final expired = transfer.isExpiredAt(DateTime.now().toUtc());
    final isReady = transfer.status == TransferStatus.ready && !expired;
    final isAccepted = transfer.status == TransferStatus.accepted && !expired;
    final downloading = download?.isActive ?? false;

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
              '${transfer.expiresAt == null ? '' : ' · ${formatExpiry(transfer.expiresAt!)}'}',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: RdSpacing.md),
            if (expired)
              Text(
                '已超过服务器保留期，暂存文件会被清理。下拉刷新列表。',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              )
            else if (downloading) ...[
              TransferProgressBar(
                progress: download?.fraction,
                label:
                    '${download == null ? '正在接收' : transferPhaseLabel(download.phase)}'
                    '${download?.currentFileName == null ? '' : ' ${download!.currentFileName}'}',
                detailLabel: download == null || download.totalBytes == 0
                    ? null
                    : '${formatBytes(download.transferredBytes)} / ${formatBytes(download.totalBytes)}',
              ),
              const SizedBox(height: RdSpacing.md),
              OutlinedButton.icon(
                onPressed: () => notifier.cancelDownload(transfer.id),
                icon: const Icon(Icons.cancel_outlined),
                label: const Text('取消接收'),
              ),
            ] else ...[
              if (download?.errorMessage != null) ...[
                WarningBanner(
                  message: download!.cancelled
                      ? '已取消接收，服务器文件还在，可继续接收。'
                      : download.errorMessage!,
                  icon: Icons.error_outline,
                ),
                const SizedBox(height: RdSpacing.md),
              ],
              Row(
                children: [
                  if (isReady) ...[
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => unawaited(
                          _reject(context, ref),
                        ),
                        child: const Text('拒收'),
                      ),
                    ),
                    const SizedBox(width: RdSpacing.sm),
                  ],
                  Expanded(
                    child: RdPrimaryButton(
                      label: isAccepted
                          ? (download?.errorMessage == null ? '继续接收' : '重新接收')
                          : '接收',
                      icon: Icons.download_outlined,
                      expanded: true,
                      onPressed: isReady || isAccepted
                          ? () => unawaited(_accept(context, ref))
                          : null,
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _reject(BuildContext context, WidgetRef ref) async {
    try {
      await ref.read(inboxProvider.notifier).reject(transfer.id);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已拒收，服务器暂存文件将被删除')),
        );
      }
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(userMessageForError(error))));
      }
    }
  }

  Future<void> _accept(BuildContext context, WidgetRef ref) async {
    try {
      final outcome =
          await ref.read(inboxProvider.notifier).acceptAndDownload(transfer);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '已保存 ${outcome.savedFileNames.join('、')} 到 ${outcome.directoryPath}',
            ),
          ),
        );
      }
    } catch (error) {
      // 失败文案已写入卡片内横幅（含重试入口），这里只补一条提示。
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(userMessageForError(error))));
      }
    }
  }
}
