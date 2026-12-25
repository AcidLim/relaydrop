/// 已废弃（T07 接真 API 后生产代码不再引用）：保留文件仅作
/// T04 假数据形状参考，后续清理任务可整体删除 demo/ 目录。
/// 假数据模型：字段形状与 docs/protocol.md 一一对齐（§3.2 设备、§4 传输）。
///
/// T07 接真 API 时由 core_protocol 的模型替换本文件，
/// 页面只依赖这些形状，不依赖数据来源。
library;

/// 设备平台，枚举值与协议 `device.platform` 一致。
enum DevicePlatform {
  android('android', 'Android'),
  linux('linux', 'Linux'),
  windows('windows', 'Windows'),
  macos('macos', 'macOS'),
  ios('ios', 'iOS'),
  cli('cli', 'CLI'),
  unknown('unknown', '未知平台');

  const DevicePlatform(this.wireName, this.label);

  final String wireName;
  final String label;
}

/// 协议 §3.2 设备对象。
final class Device {
  const Device({
    required this.id,
    required this.name,
    required this.platform,
    required this.online,
    required this.lastSeenAt,
    required this.createdAt,
    this.appVersion,
    this.isSelf = false,
  });

  final String id;
  final String name;
  final DevicePlatform platform;
  final String? appVersion;
  final bool online;
  final DateTime lastSeenAt;
  final DateTime createdAt;
  final bool isSelf;
}

/// 传输状态，枚举值与协议 §6.1 状态机一致。
enum TransferStatus {
  uploading('uploading', '上传中'),
  ready('ready', '待接收'),
  accepted('accepted', '接收中'),
  completed('completed', '已完成'),
  rejected('rejected', '已拒收'),
  expired('expired', '已过期'),
  cancelled('cancelled', '已取消');

  const TransferStatus(this.wireName, this.label);

  final String wireName;
  final String label;
}

/// 协议 §4 `files[]` 对象。
final class TransferFile {
  const TransferFile({
    required this.id,
    required this.name,
    required this.size,
    required this.sha256,
    required this.chunkCount,
    this.mime,
  });

  final String id;
  final String name;
  final int size;
  final String sha256;
  final String? mime;
  final int chunkCount;
}

/// 协议 §4 传输对象。
final class Transfer {
  const Transfer({
    required this.id,
    required this.type,
    required this.status,
    required this.senderDeviceId,
    required this.senderNameSnapshot,
    required this.recipientDeviceId,
    required this.totalSize,
    required this.chunkSize,
    required this.createdAt,
    required this.expiresAt,
    required this.files,
    this.message,
    this.readyAt,
    this.finishedAt,
  });

  final String id;

  /// `files` 或 `text`（预留）。
  final String type;

  final TransferStatus status;
  final String senderDeviceId;
  final String senderNameSnapshot;
  final String recipientDeviceId;
  final String? message;
  final int totalSize;
  final int chunkSize;
  final DateTime createdAt;
  final DateTime? readyAt;
  final DateTime expiresAt;
  final DateTime? finishedAt;
  final List<TransferFile> files;

  Transfer copyWith({TransferStatus? status}) {
    return Transfer(
      id: id,
      type: type,
      status: status ?? this.status,
      senderDeviceId: senderDeviceId,
      senderNameSnapshot: senderNameSnapshot,
      recipientDeviceId: recipientDeviceId,
      message: message,
      totalSize: totalSize,
      chunkSize: chunkSize,
      createdAt: createdAt,
      readyAt: readyAt,
      expiresAt: expiresAt,
      finishedAt: finishedAt,
      files: files,
    );
  }
}

/// 本机绑定信息（设置页展示；真 API 下来自 server-info + 本地安全存储）。
final class BindingInfo {
  const BindingInfo({
    required this.serverUrl,
    required this.username,
    required this.deviceName,
    required this.serverVersion,
    required this.protocolVersion,
    required this.retentionDays,
  });

  final String serverUrl;
  final String username;
  final String deviceName;
  final String serverVersion;
  final String protocolVersion;
  final int retentionDays;
}
