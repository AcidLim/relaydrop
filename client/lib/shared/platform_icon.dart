/// 设备平台（协议枚举值）→ 图标映射。
///
/// 这是按数据字段选图标，不是按运行平台写分支：
/// 同一套代码在 Android/Linux 上渲染一致（AGENT.md 禁止业务代码平台判断）。
library;

import 'package:material_ui/material_ui.dart';

import '../demo/models.dart';

IconData platformIcon(DevicePlatform platform) {
  return switch (platform) {
    DevicePlatform.android => Icons.smartphone_outlined,
    DevicePlatform.linux => Icons.laptop_outlined,
    DevicePlatform.windows => Icons.desktop_windows_outlined,
    DevicePlatform.macos => Icons.laptop_mac_outlined,
    DevicePlatform.ios => Icons.phone_iphone_outlined,
    DevicePlatform.cli => Icons.terminal_outlined,
    DevicePlatform.unknown => Icons.devices_other_outlined,
  };
}
