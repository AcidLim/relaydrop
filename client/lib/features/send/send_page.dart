/// 发送页：选设备、选文件（假选择器占位）、进度演示。
library;

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../shared/format.dart';
import '../../shared/platform_icon.dart';

class SendPage extends ConsumerWidget {
  const SendPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final devices = ref.watch(devicesProvider).where((d) => !d.isSelf).toList();
    final send = ref.watch(sendProvider);
    final notifier = ref.read(sendProvider.notifier);
    final matching =
        devices.where((d) => d.id == send.recipientDeviceId).toList();
    final recipient = matching.isEmpty ? null : matching.first;

    return ListView(
      padding: const EdgeInsets.all(RdSpacing.md),
      children: [
        Text('发送到', style: theme.textTheme.titleMedium),
        const SizedBox(height: RdSpacing.sm),
        if (devices.isEmpty)
          const EmptyState(
            icon: Icons.devices_outlined,
            title: '没有可发送的设备',
            message: '先在另一台设备上绑定同一账号',
          )
        else
          for (final device in devices) ...[
            DeviceCard(
              name: device.name,
              platformIcon: platformIcon(device.platform),
              platformLabel: device.platform.label,
              online: device.online,
              lastSeenLabel: formatLastSeen(device.lastSeenAt),
              selected: device.id == send.recipientDeviceId,
              onTap: () => notifier.selectRecipient(device.id),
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
                  notifier.addFiles(picked);
                },
          icon: const Icon(Icons.attach_file),
          label: const Text('选择文件（占位）'),
        ),
        const SizedBox(height: RdSpacing.lg),
        if (send.progress != null) ...[
          TransferProgressBar(
            progress: send.progress,
            label: send.done
                ? '已发送到 ${recipient?.name ?? ''}，等待对方接收'
                : '正在发送到 ${recipient?.name ?? ''}',
            detailLabel:
                '${formatBytes((send.totalSize * (send.progress ?? 0)).round())} / ${formatBytes(send.totalSize)}',
          ),
          const SizedBox(height: RdSpacing.lg),
        ],
        if (send.sending)
          OutlinedButton(
            onPressed: notifier.cancelDemoSend,
            child: const Text('取消发送'),
          )
        else
          RdPrimaryButton(
            label: '发送',
            icon: Icons.send_outlined,
            expanded: true,
            onPressed: send.canSend ? notifier.startDemoSend : null,
          ),
      ],
    );
  }
}
