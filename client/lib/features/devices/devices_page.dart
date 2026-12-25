/// 设备列表页：真数据 + 在线状态 + 下拉刷新。
///
/// 点设备跳发送页并预选目标；菜单可远程解绑其他设备
/// （清理重装后留下的离线旧记录）。
library;

import 'package:core_domain/core_domain.dart';
import 'package:design_system/design_system.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/providers.dart';
import '../../data/error_messages.dart';
import '../../shared/format.dart';
import '../../shared/platform_icon.dart';

class DevicesPage extends ConsumerWidget {
  const DevicesPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(devicesProvider);
    final notifier = ref.read(devicesProvider.notifier);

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
              icon: Icons.devices_outlined,
              title: state.errorMessage == null ? '还没有其他设备' : '加载失败',
              message: state.errorMessage ?? '在其他设备上绑定同一账号后，会显示在这里。下拉可刷新。',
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
          final device =
              state.items[index - (state.errorMessage == null ? 0 : 1)];
          return DeviceCard(
            name: device.name,
            platformIcon: platformIcon(device.platform),
            platformLabel: platformLabel(device.platform),
            online: device.online,
            isSelf: device.isSelf,
            lastSeenLabel: device.lastSeenAt == null
                ? '从未在线'
                : formatLastSeen(device.lastSeenAt!),
            onTap: device.isSelf ? null : () => _goSend(ref, device),
            trailing: device.isSelf
                ? null
                : PopupMenuButton<String>(
                    tooltip: '设备操作',
                    onSelected: (value) {
                      if (value == 'send') _goSend(ref, device);
                      if (value == 'unbind') {
                        _confirmUnbind(context, ref, device);
                      }
                    },
                    itemBuilder: (context) => const [
                      PopupMenuItem(value: 'send', child: Text('发送文件')),
                      PopupMenuItem(value: 'unbind', child: Text('解绑该设备')),
                    ],
                  ),
          );
        },
      ),
    );
  }

  void _goSend(WidgetRef ref, Device device) {
    ref.read(sendProvider.notifier).selectRecipient(device.id);
    ref.read(navIndexProvider.notifier).select(1);
  }

  Future<void> _confirmUnbind(
    BuildContext context,
    WidgetRef ref,
    Device device,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('解绑「${device.name}」？'),
        content: const Text(
          '该设备的凭证会立即失效，涉及它的未完成传输会被取消，'
          '服务器上的暂存文件将被删除。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('解绑'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    try {
      await ref.read(devicesProvider.notifier).unbindDevice(device.id);
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('已解绑「${device.name}」')));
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
