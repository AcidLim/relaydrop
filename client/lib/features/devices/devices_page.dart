/// 设备列表页：在线状态、平台图标；点设备跳发送页并预选目标。
library;

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../shared/format.dart';
import '../../shared/platform_icon.dart';

class DevicesPage extends ConsumerWidget {
  const DevicesPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final devices = ref.watch(devicesProvider);
    if (devices.isEmpty) {
      return const EmptyState(
        icon: Icons.devices_outlined,
        title: '还没有设备',
        message: '在其他设备上绑定同一账号后，会显示在这里',
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.all(RdSpacing.md),
      itemCount: devices.length,
      separatorBuilder: (context, index) =>
          const SizedBox(height: RdSpacing.sm),
      itemBuilder: (context, index) {
        final device = devices[index];
        return DeviceCard(
          name: device.name,
          platformIcon: platformIcon(device.platform),
          platformLabel: device.platform.label,
          online: device.online,
          isSelf: device.isSelf,
          lastSeenLabel: formatLastSeen(device.lastSeenAt),
          onTap: device.isSelf
              ? null
              : () {
                  ref.read(sendProvider.notifier).selectRecipient(device.id);
                  ref.read(navIndexProvider.notifier).select(1);
                },
          trailing: device.isSelf
              ? null
              : IconButton(
                  tooltip: '发送文件到 ${device.name}',
                  icon: const Icon(Icons.send_outlined),
                  onPressed: () {
                    ref.read(sendProvider.notifier).selectRecipient(device.id);
                    ref.read(navIndexProvider.notifier).select(1);
                  },
                ),
        );
      },
    );
  }
}
