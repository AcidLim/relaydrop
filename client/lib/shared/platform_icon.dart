/// 设备平台（协议枚举值）→ 图标与文案映射。
///
/// 这是按数据字段选图标，不是按运行平台写分支：
/// 同一套代码在 Android/Linux 上渲染一致（AGENT.md 禁止业务代码平台判断）。
library;

import 'package:core_domain/core_domain.dart';
import 'package:core_transfer/core_transfer.dart';
import 'package:material_ui/material_ui.dart';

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

String platformLabel(DevicePlatform platform) {
  return switch (platform) {
    DevicePlatform.android => 'Android',
    DevicePlatform.linux => 'Linux',
    DevicePlatform.windows => 'Windows',
    DevicePlatform.macos => 'macOS',
    DevicePlatform.ios => 'iOS',
    DevicePlatform.cli => 'CLI',
    DevicePlatform.unknown => '未知平台',
  };
}

/// 传输状态文案（protocol.md §6.1 状态机）。
String transferStatusLabel(TransferStatus status) {
  return switch (status) {
    TransferStatus.uploading => '上传中',
    TransferStatus.ready => '待接收',
    TransferStatus.accepted => '接收中',
    TransferStatus.completed => '已完成',
    TransferStatus.rejected => '已拒收',
    TransferStatus.expired => '已过期',
    TransferStatus.cancelled => '已取消',
    TransferStatus.unknown => '未知状态',
  };
}

/// 传输引擎阶段文案（进度条主文案用）。
String transferPhaseLabel(TransferPhase phase) {
  return switch (phase) {
    TransferPhase.queued => '排队中',
    TransferPhase.hashing => '正在计算文件校验值',
    TransferPhase.creating => '正在创建传输',
    TransferPhase.uploading => '正在发送',
    TransferPhase.completing => '正在确认上传完成',
    TransferPhase.downloading => '正在接收',
    TransferPhase.verifying => '正在校验文件',
    TransferPhase.acknowledging => '正在确认收妥',
    TransferPhase.completed => '已完成',
    TransferPhase.failed => '失败',
    TransferPhase.cancelled => '已取消',
  };
}
