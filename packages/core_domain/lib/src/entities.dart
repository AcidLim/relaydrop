/// 领域实体：与协议 DTO 形状相近但独立演进——UI 与用例只认这里的类型，
/// core_protocol 的模型由仓储实现（T07 在 client 组装层）映射过来。
/// 这样协议次版本加字段不会波及 UI，领域规则也不被线格式绑架。
library;

/// 设备平台。未知平台归 [unknown]。
enum DevicePlatform { android, linux, windows, macos, ios, cli, unknown }

/// 传输类型。第一版只实现 [files]，[text] 为预留（剪贴板同步方向）。
enum TransferType { files, text }

/// 传输状态机（protocol.md §6.1 的领域镜像）。
enum TransferStatus {
  uploading,
  ready,
  accepted,
  completed,
  rejected,
  expired,
  cancelled,
  unknown;

  bool get isTerminal => switch (this) {
    TransferStatus.completed ||
    TransferStatus.rejected ||
    TransferStatus.expired ||
    TransferStatus.cancelled => true,
    _ => false,
  };

  /// 接收方当前可否 accept（仅 ready）。
  bool get canAccept => this == ready;

  /// 接收方当前可否 reject（仅 ready）。
  bool get canReject => this == ready;

  /// 发送方当前可否 cancel（uploading / ready）。
  bool get canCancel => this == uploading || this == ready;

  /// 接收方当前可否下载（仅 accepted，protocol.md §6.4）。
  bool get canDownload => this == accepted;
}

/// 一台已绑定设备。
class Device {
  const Device({
    required this.id,
    required this.name,
    required this.platform,
    this.appVersion,
    required this.online,
    this.lastSeenAt,
    this.createdAt,
    required this.isSelf,
  });

  final String id;
  final String name;
  final DevicePlatform platform;
  final String? appVersion;
  final bool online;
  final DateTime? lastSeenAt;
  final DateTime? createdAt;

  /// 是否本机。发送目标列表应排除本机（服务端也会以
  /// cannot_send_to_self 拒绝，UI 提前排除只是体验优化）。
  final bool isSelf;

  @override
  bool operator ==(Object other) =>
      other is Device &&
      other.id == id &&
      other.name == name &&
      other.platform == platform &&
      other.appVersion == appVersion &&
      other.online == online &&
      other.lastSeenAt == lastSeenAt &&
      other.createdAt == createdAt &&
      other.isSelf == isSelf;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    platform,
    appVersion,
    online,
    lastSeenAt,
    createdAt,
    isSelf,
  );

  @override
  String toString() => 'Device($id, $name, online=$online, isSelf=$isSelf)';
}

/// 传输中的单个文件。
class TransferFile {
  const TransferFile({
    required this.id,
    required this.name,
    required this.size,
    required this.sha256,
    this.mime,
    required this.chunkCount,
  });

  final String id;

  /// 展示名（已清洗）。落盘时平台层负责同名去重，核心层不拼路径。
  final String name;
  final int size;
  final String sha256;
  final String? mime;
  final int chunkCount;

  @override
  bool operator ==(Object other) =>
      other is TransferFile &&
      other.id == id &&
      other.name == name &&
      other.size == size &&
      other.sha256 == sha256 &&
      other.mime == mime &&
      other.chunkCount == chunkCount;

  @override
  int get hashCode => Object.hash(id, name, size, sha256, mime, chunkCount);

  @override
  String toString() => 'TransferFile($id, $name, $size bytes)';
}

/// 一次传输（给某台设备的一批文件）。
class Transfer {
  const Transfer({
    required this.id,
    required this.type,
    required this.status,
    required this.senderDeviceId,
    required this.senderNameSnapshot,
    required this.recipientDeviceId,
    this.message,
    required this.totalSize,
    required this.chunkSize,
    this.createdAt,
    this.readyAt,
    this.expiresAt,
    this.finishedAt,
    required this.files,
  });

  final String id;
  final TransferType type;
  final TransferStatus status;
  final String senderDeviceId;

  /// 创建时的发送设备名快照，设备改名/解绑后仍可展示。
  final String senderNameSnapshot;
  final String recipientDeviceId;
  final String? message;
  final int totalSize;
  final int chunkSize;
  final DateTime? createdAt;
  final DateTime? readyAt;

  /// 过期时刻（服务端权威）。已过此时刻但状态未变时按已过期展示。
  final DateTime? expiresAt;
  final DateTime? finishedAt;
  final List<TransferFile> files;

  /// 以 [now]（建议用心跳校准后的服务端时间）判断是否已过期展示。
  bool isExpiredAt(DateTime now) =>
      !status.isTerminal && expiresAt != null && !now.isBefore(expiresAt!);

  @override
  String toString() =>
      'Transfer($id, ${status.name}, ${files.length} files, $totalSize bytes)';
}

/// 绑定结果。[deviceToken] 必须立即存入平台安全存储，不得写日志。
class BoundDevice {
  const BoundDevice({required this.device, required this.deviceToken});

  final Device device;
  final String deviceToken;
}

/// 心跳结果：服务端时间（校准展示用）与收件箱待收数（角标轮询用）。
class Heartbeat {
  const Heartbeat({required this.serverTime, required this.inboxPendingCount});

  final DateTime serverTime;
  final int inboxPendingCount;
}

/// 服务器信息与限制（绑定前确认可达与兼容，绑定后刷新限制）。
class ServerInfo {
  const ServerInfo({
    required this.name,
    required this.serverVersion,
    required this.protocolVersion,
    required this.minProtocolVersion,
    required this.websocketEnabled,
    required this.textTransferEnabled,
    required this.registrationEnabled,
    required this.limits,
  });

  final String name;
  final String serverVersion;
  final String protocolVersion;
  final String minProtocolVersion;
  final bool websocketEnabled;
  final bool textTransferEnabled;
  final bool registrationEnabled;
  final ServerLimits limits;
}

/// 服务端限制参数，以服务端响应为准，不得硬编码。
class ServerLimits {
  const ServerLimits({
    required this.maxFileSize,
    required this.maxFilesPerTransfer,
    required this.maxTransferSize,
    required this.storageQuota,
    required this.defaultChunkSize,
    required this.minChunkSize,
    required this.maxChunkSize,
    required this.retentionDays,
    required this.uploadTimeoutHours,
    required this.heartbeatOnlineSeconds,
  });

  final int maxFileSize;
  final int maxFilesPerTransfer;
  final int maxTransferSize;
  final int storageQuota;
  final int defaultChunkSize;
  final int minChunkSize;
  final int maxChunkSize;
  final int retentionDays;
  final int uploadTimeoutHours;
  final int heartbeatOnlineSeconds;
}

/// 一页传输列表（游标分页）。
class TransferPage {
  const TransferPage({required this.items, this.nextCursor});

  final List<Transfer> items;
  final String? nextCursor;

  bool get hasMore => nextCursor != null;
}
