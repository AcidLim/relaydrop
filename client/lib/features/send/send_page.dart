/// 发送页：选设备、选文件（通用路径选择）、附言、进度/取消/重试。
///
/// 发送执行在传输 isolate，状态在 app 级 [sendProvider]，
/// 切换页面不中断；失败后点「重试」凭 transferId 只补缺失块。
library;

import 'dart:async';

import 'package:core_domain/core_domain.dart' as domain;
import 'package:design_system/design_system.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/providers.dart';
import '../../shared/format.dart';
import '../../shared/platform_icon.dart';
import '../sent/sent_page.dart';

class SendPage extends ConsumerStatefulWidget {
  const SendPage({super.key});

  @override
  ConsumerState<SendPage> createState() => _SendPageState();
}

class _SendPageState extends ConsumerState<SendPage> {
  final _messageController = TextEditingController();

  @override
  void dispose() {
    _messageController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final devicesState = ref.watch(devicesProvider);
    final devices = devicesState.items.where((d) => !d.isSelf).toList();
    final send = ref.watch(sendProvider);
    final notifier = ref.read(sendProvider.notifier);
    final matching =
        devices.where((d) => d.id == send.recipientDeviceId).toList();
    final recipient = matching.isEmpty ? null : matching.first;
    final isResume = send.resumeTransferId != null && !send.done;
    // 发送成功后附言一并清空，下一次发送不带旧附言。
    ref.listen(sendProvider.select((s) => s.done), (previous, next) {
      if (next && _messageController.text.isNotEmpty) {
        _messageController.clear();
      }
    });

    return ListView(
      padding: const EdgeInsets.all(RdSpacing.md),
      children: [
        if (send.pendingNotice != null) ...[
          WarningBanner(message: send.pendingNotice!, icon: Icons.history),
          const SizedBox(height: RdSpacing.md),
        ],
        Row(
          children: [
            Expanded(
              child: Text('发送到', style: theme.textTheme.titleMedium),
            ),
            TextButton.icon(
              onPressed: () {
                unawaited(ref.read(sentProvider.notifier).refresh());
                unawaited(
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => Scaffold(
                        appBar: AppBar(title: const Text('发件箱')),
                        body: const SentPage(),
                      ),
                    ),
                  ),
                );
              },
              icon: const Icon(Icons.outbox_outlined),
              label: const Text('发件箱'),
            ),
          ],
        ),
        const SizedBox(height: RdSpacing.sm),
        if (devicesState.loading && !devicesState.hasLoaded)
          const Padding(
            padding: EdgeInsets.all(RdSpacing.md),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (devices.isEmpty)
          EmptyState(
            icon: Icons.devices_outlined,
            title: '没有可发送的设备',
            message: devicesState.errorMessage ?? '先在另一台设备上绑定同一账号',
            actionLabel: '刷新设备',
            onAction: () =>
                unawaited(ref.read(devicesProvider.notifier).refresh()),
          )
        else
          for (final device in devices) ...[
            DeviceCard(
              name: device.name,
              platformIcon: platformIcon(device.platform),
              platformLabel: platformLabel(device.platform),
              online: device.online,
              lastSeenLabel: device.lastSeenAt == null
                  ? '从未在线'
                  : formatLastSeen(device.lastSeenAt!),
              selected: device.id == send.recipientDeviceId,
              onTap: send.sending
                  ? null
                  : () => notifier.selectRecipient(device.id),
              trailing: device.id == send.recipientDeviceId
                  ? Icon(
                      Icons.check_circle,
                      color: theme.colorScheme.primary,
                    )
                  : null,
            ),
            const SizedBox(height: RdSpacing.sm),
          ],
        const SizedBox(height: RdSpacing.md),
        Text('文件', style: theme.textTheme.titleMedium),
        const SizedBox(height: RdSpacing.sm),
        if (send.files.isEmpty)
          Text(
            '还没有选择文件',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          )
        else
          for (final file in send.files)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.insert_drive_file_outlined),
              title: Text(file.name, overflow: TextOverflow.ellipsis),
              subtitle: Text(formatBytes(file.size)),
              trailing: IconButton(
                tooltip: '移除 ${file.name}',
                icon: const Icon(Icons.close),
                onPressed:
                    send.sending ? null : () => notifier.removeFile(file),
              ),
            ),
        const SizedBox(height: RdSpacing.sm),
        OutlinedButton.icon(
          onPressed: send.sending
              ? null
              : () async {
                  final picked = await ref.read(filePickerProvider).pickFiles();
                  // 通用选择器返回本地文件来源，同时满足两种 FileSource 接口。
                  notifier.addFiles(picked.cast<domain.FileSource>());
                },
          icon: const Icon(Icons.attach_file),
          label: const Text('选择文件'),
        ),
        const SizedBox(height: RdSpacing.md),
        TextField(
          controller: _messageController,
          enabled: !send.sending,
          maxLength: 2000,
          decoration: const InputDecoration(
            labelText: '附言（可选）',
            hintText: '比如「照片在里面」',
            prefixIcon: Icon(Icons.chat_bubble_outline),
          ),
        ),
        const SizedBox(height: RdSpacing.lg),
        if (send.errorMessage != null) ...[
          WarningBanner(message: send.errorMessage!, icon: Icons.error_outline),
          const SizedBox(height: RdSpacing.md),
        ],
        if (send.successMessage != null) ...[
          WarningBanner(
            message: send.successMessage!,
            icon: Icons.check_circle_outline,
          ),
          const SizedBox(height: RdSpacing.md),
        ],
        if (send.progress != null && !send.done) ...[
          TransferProgressBar(
            progress: send.progress,
            label:
                '${send.phase == null ? '正在发送' : transferPhaseLabel(send.phase!)}'
                '${recipient == null ? '' : '到 ${recipient.name}'}',
            detailLabel:
                '${formatBytes((send.totalSize * (send.progress ?? 0)).round())} / ${formatBytes(send.totalSize)}',
          ),
          const SizedBox(height: RdSpacing.lg),
        ],
        if (send.sending)
          OutlinedButton.icon(
            onPressed: send.cancelling ? null : notifier.cancel,
            icon: const Icon(Icons.cancel_outlined),
            label: Text(send.cancelling ? '正在取消…' : '取消发送'),
          )
        else ...[
          RdPrimaryButton(
            label: send.canRetry ? '重试发送' : (isResume ? '继续发送' : '发送'),
            icon: Icons.send_outlined,
            expanded: true,
            onPressed: send.canSend || send.canRetry
                ? () => unawaited(
                      notifier.start(message: _messageController.text),
                    )
                : null,
          ),
          if (isResume) ...[
            const SizedBox(height: RdSpacing.sm),
            TextButton(
              onPressed: () => unawaited(notifier.discardPending()),
              child: const Text('放弃这次未完成的发送'),
            ),
          ],
        ],
      ],
    );
  }
}
