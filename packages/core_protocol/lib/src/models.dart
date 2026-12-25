/// 与 protocol.md 一一对应的模型。解析时忽略未知字段（§1.1 向前兼容），
/// 可选字段缺失给默认值；必填字段缺失/类型错误抛 [FormatException]，
/// 由客户端层包装为传输层错误。
library;

import 'dart:convert';

/// 设备平台（protocol.md §3.1）。未知值映射为 [unknown]，不报错。
enum DevicePlatform {
  android,
  linux,
  windows,
  macos,
  ios,
  cli,
  unknown;

  String get wireName => name;

  static DevicePlatform fromWire(Object? value) {
    for (final platform in values) {
      if (platform.name == value) return platform;
    }
    return unknown;
  }
}

/// 传输类型（protocol.md §4）。第一版只实现 [files]。
enum TransferType {
  files,
  text;

  String get wireName => name;

  static TransferType fromWire(Object? value) => value == 'text' ? text : files;
}

/// 传输状态（protocol.md §6.1）。
enum TransferStatus {
  uploading,
  ready,
  accepted,
  completed,
  rejected,
  expired,
  cancelled,
  unknown;

  String get wireName => name;

  bool get isTerminal => switch (this) {
    TransferStatus.completed ||
    TransferStatus.rejected ||
    TransferStatus.expired ||
    TransferStatus.cancelled => true,
    _ => false,
  };

  static TransferStatus fromWire(Object? value) {
    for (final status in values) {
      if (status != unknown && status.name == value) return status;
    }
    return unknown;
  }
}

/// `GET /transfers?role=` 的取值（protocol.md §6.2）。
enum TransferRole {
  sender,
  recipient;

  String get wireName => name;
}

/// 设备对象（protocol.md §3.1/§3.2）。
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
  final bool isSelf;

  factory Device.fromJson(Map<String, Object?> json) => Device(
    id: _requireString(json, 'id'),
    name: _requireString(json, 'name'),
    platform: DevicePlatform.fromWire(json['platform']),
    appVersion: json['app_version'] as String?,
    online: json['online'] as bool? ?? false,
    lastSeenAt: _parseDate(json['last_seen_at']),
    createdAt: _parseDate(json['created_at']),
    isSelf: json['is_self'] as bool? ?? false,
  );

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
  String toString() =>
      'Device($id, $name, ${platform.wireName}, '
      'online=$online, isSelf=$isSelf)';
}

/// 绑定成功响应（protocol.md §3.1）。
///
/// [deviceToken] 明文只出现这一次，调用方必须立即存入平台安全存储，
/// 不得写日志、不得落普通文件。
class BindResult {
  const BindResult({
    required this.deviceId,
    required this.deviceToken,
    required this.device,
  });

  final String deviceId;
  final String deviceToken;
  final Device device;

  factory BindResult.fromJson(Map<String, Object?> json) => BindResult(
    deviceId: _requireString(json, 'device_id'),
    deviceToken: _requireString(json, 'device_token'),
    device: Device.fromJson(_requireMap(json, 'device')),
  );
}

/// 心跳响应（protocol.md §3.3）。
class HeartbeatResult {
  const HeartbeatResult({
    required this.serverTime,
    required this.inboxPendingCount,
  });

  final DateTime serverTime;

  /// 收件箱中 ready 状态的传输数（无推送时轮询角标用）。
  final int inboxPendingCount;

  factory HeartbeatResult.fromJson(Map<String, Object?> json) =>
      HeartbeatResult(
        serverTime:
            _parseDate(json['server_time']) ??
            (throw const FormatException('missing server_time')),
        inboxPendingCount: _requireInt(json, 'inbox_pending_count'),
      );
}

/// 服务端功能开关（protocol.md §2）。
class ServerFeatures {
  const ServerFeatures({
    required this.websocket,
    required this.textTransfer,
    required this.registrationEnabled,
  });

  final bool websocket;
  final bool textTransfer;
  final bool registrationEnabled;

  factory ServerFeatures.fromJson(Map<String, Object?> json) => ServerFeatures(
    websocket: json['websocket'] as bool? ?? false,
    textTransfer: json['text_transfer'] as bool? ?? false,
    registrationEnabled: json['registration_enabled'] as bool? ?? false,
  );
}

/// 服务端限制参数（protocol.md §2）。客户端必须以响应值为准，不得硬编码。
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

  factory ServerLimits.fromJson(Map<String, Object?> json) => ServerLimits(
    maxFileSize: _requireInt(json, 'max_file_size'),
    maxFilesPerTransfer: _requireInt(json, 'max_files_per_transfer'),
    maxTransferSize: _requireInt(json, 'max_transfer_size'),
    storageQuota: _requireInt(json, 'storage_quota'),
    defaultChunkSize: _requireInt(json, 'default_chunk_size'),
    minChunkSize: _requireInt(json, 'min_chunk_size'),
    maxChunkSize: _requireInt(json, 'max_chunk_size'),
    retentionDays: _requireInt(json, 'retention_days'),
    uploadTimeoutHours: _requireInt(json, 'upload_timeout_hours'),
    heartbeatOnlineSeconds: _requireInt(json, 'heartbeat_online_seconds'),
  );
}

/// `GET /server-info` 响应（protocol.md §2）。
class ServerInfo {
  const ServerInfo({
    required this.name,
    required this.serverVersion,
    required this.protocolVersion,
    required this.minProtocolVersion,
    required this.features,
    required this.limits,
  });

  final String name;
  final String serverVersion;
  final String protocolVersion;
  final String minProtocolVersion;
  final ServerFeatures features;
  final ServerLimits limits;

  /// 协议主版本号（如 "1.0" → 1），解析失败为 null。
  int? get protocolMajorVersion => _majorVersion(protocolVersion);

  int? get minProtocolMajorVersion => _majorVersion(minProtocolVersion);

  /// 客户端协议版本 [clientProtocolVersion]（如 "1.0"）与本服务端是否兼容
  /// （protocol.md §9：主版本相同才兼容，且不低于 min_protocol_version）。
  bool isCompatibleWith(String clientProtocolVersion) {
    final serverMajor = protocolMajorVersion;
    final clientMajor = _majorVersion(clientProtocolVersion);
    if (serverMajor == null || clientMajor == null) return false;
    if (serverMajor != clientMajor) return false;
    return _compareVersions(clientProtocolVersion, minProtocolVersion) >= 0;
  }

  factory ServerInfo.fromJson(Map<String, Object?> json) => ServerInfo(
    name: json['name'] as String? ?? 'RelayDrop',
    serverVersion: _requireString(json, 'server_version'),
    protocolVersion: _requireString(json, 'protocol_version'),
    minProtocolVersion: _requireString(json, 'min_protocol_version'),
    features: ServerFeatures.fromJson(_requireMap(json, 'features')),
    limits: ServerLimits.fromJson(_requireMap(json, 'limits')),
  );
}

int? _majorVersion(String version) => int.tryParse(version.split('.').first);

int _compareVersions(String a, String b) {
  final pa = a.split('.').map((s) => int.tryParse(s) ?? 0).toList();
  final pb = b.split('.').map((s) => int.tryParse(s) ?? 0).toList();
  for (var i = 0; i < pa.length || i < pb.length; i++) {
    final va = i < pa.length ? pa[i] : 0;
    final vb = i < pb.length ? pb[i] : 0;
    if (va != vb) return va.compareTo(vb);
  }
  return 0;
}

/// 传输中的单个文件（protocol.md §4）。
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

  /// 展示名（服务端已清洗，见 protocol.md §1.4）。
  final String name;
  final int size;

  /// 整文件 SHA-256，小写十六进制。
  final String sha256;
  final String? mime;

  /// `ceil(size / chunk_size)`，空文件为 0。
  final int chunkCount;

  factory TransferFile.fromJson(Map<String, Object?> json) => TransferFile(
    id: _requireString(json, 'id'),
    name: _requireString(json, 'name'),
    size: _requireInt(json, 'size'),
    sha256: _requireString(json, 'sha256'),
    mime: json['mime'] as String?,
    chunkCount: _requireInt(json, 'chunk_count'),
  );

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

/// 传输对象（protocol.md §4），所有接口同构。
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
  final String senderNameSnapshot;
  final String recipientDeviceId;
  final String? message;
  final int totalSize;

  /// 本次传输协商确定的分块大小，续传也用它（protocol.md §5.2）。
  final int chunkSize;
  final DateTime? createdAt;
  final DateTime? readyAt;
  final DateTime? expiresAt;
  final DateTime? finishedAt;
  final List<TransferFile> files;

  factory Transfer.fromJson(Map<String, Object?> json) => Transfer(
    id: _requireString(json, 'id'),
    type: TransferType.fromWire(json['type']),
    status: TransferStatus.fromWire(json['status']),
    senderDeviceId: _requireString(json, 'sender_device_id'),
    senderNameSnapshot: json['sender_name_snapshot'] as String? ?? '',
    recipientDeviceId: _requireString(json, 'recipient_device_id'),
    message: json['message'] as String?,
    totalSize: _requireInt(json, 'total_size'),
    chunkSize: _requireInt(json, 'chunk_size'),
    createdAt: _parseDate(json['created_at']),
    readyAt: _parseDate(json['ready_at']),
    expiresAt: _parseDate(json['expires_at']),
    finishedAt: _parseDate(json['finished_at']),
    files: [
      for (final item in (json['files'] as List<Object?>? ?? const []))
        TransferFile.fromJson((item as Map).cast<String, Object?>()),
    ],
  );

  @override
  String toString() =>
      'Transfer($id, ${status.wireName}, ${files.length} files, '
      '$totalSize bytes)';
}

/// 创建传输时单个文件的声明（protocol.md §5.1）。
class CreateTransferFile {
  const CreateTransferFile({
    required this.name,
    required this.size,
    required this.sha256,
    this.mime,
  });

  final String name;
  final int size;

  /// 整文件 SHA-256（小写十六进制），创建前流式算好。
  final String sha256;
  final String? mime;

  Map<String, Object?> toJson() => {
    'name': name,
    'size': size,
    'sha256': sha256,
    if (mime != null) 'mime': mime,
  };
}

/// 分块上传响应（protocol.md §5.3）。
class ChunkUploadResult {
  const ChunkUploadResult({
    required this.fileId,
    required this.index,
    required this.receivedChunks,
    required this.chunkCount,
  });

  final String fileId;
  final int index;
  final int receivedChunks;
  final int chunkCount;

  factory ChunkUploadResult.fromJson(Map<String, Object?> json) =>
      ChunkUploadResult(
        fileId: _requireString(json, 'file_id'),
        index: _requireInt(json, 'index'),
        receivedChunks: _requireInt(json, 'received_chunks'),
        chunkCount: _requireInt(json, 'chunk_count'),
      );
}

/// 文件已收块位图（protocol.md §5.4），断点续传的依据。
class FileChunkState {
  const FileChunkState({
    required this.fileId,
    required this.size,
    required this.chunkSize,
    required this.chunkCount,
    required this.receivedChunks,
    required this.bitmap,
  });

  final String fileId;
  final int size;
  final int chunkSize;
  final int chunkCount;
  final int receivedChunks;

  /// 解码后的位图字节：第 i 块 = 第 i/8 字节的第 i%8 位（LSB 优先）。
  final List<int> bitmap;

  bool hasChunk(int index) {
    if (index < 0 || index >= chunkCount) return false;
    final byteIndex = index ~/ 8;
    if (byteIndex >= bitmap.length) return false;
    return (bitmap[byteIndex] >> (index % 8)) & 1 == 1;
  }

  /// 尚未收到的块下标（升序）。
  List<int> get missingChunks => [
    for (var i = 0; i < chunkCount; i++)
      if (!hasChunk(i)) i,
  ];

  /// 已收到的块下标（升序）。
  List<int> get receivedChunkIndices => [
    for (var i = 0; i < chunkCount; i++)
      if (hasChunk(i)) i,
  ];

  bool get isComplete => missingChunks.isEmpty;

  factory FileChunkState.fromJson(Map<String, Object?> json) {
    final encoded = json['bitmap'] as String? ?? '';
    return FileChunkState(
      fileId: _requireString(json, 'file_id'),
      size: _requireInt(json, 'size'),
      chunkSize: _requireInt(json, 'chunk_size'),
      chunkCount: _requireInt(json, 'chunk_count'),
      receivedChunks: _requireInt(json, 'received_chunks'),
      bitmap: encoded.isEmpty ? const [] : base64.decode(encoded),
    );
  }
}

/// incomplete_upload 错误 details 中的单文件缺失数（protocol.md §5.5）。
class MissingChunks {
  const MissingChunks({required this.fileId, required this.missingChunks});

  final String fileId;
  final int missingChunks;

  /// 从 [RelayDropApiException.details] 解析；形状不对时返回空列表
  /// （引擎不依赖它做正确性判断，只作参考，权威依据是位图查询）。
  static List<MissingChunks> fromDetails(Map<String, Object?>? details) {
    final missing = details?['missing'];
    if (missing is! List) return const [];
    return [
      for (final item in missing)
        if (item is Map)
          MissingChunks(
            fileId: item['file_id'] as String? ?? '',
            missingChunks: (item['missing_chunks'] as num?)?.toInt() ?? 0,
          ),
    ];
  }
}

/// 游标分页结果（protocol.md §1.1）。
class Page<T> {
  const Page({required this.items, this.nextCursor});

  final List<T> items;

  /// 无下一页时为 null。
  final String? nextCursor;

  bool get hasMore => nextCursor != null;
}

String _requireString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is String) return value;
  throw FormatException('expected string field "$key", got: $value');
}

int _requireInt(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is int) return value;
  if (value is num) return value.toInt();
  throw FormatException('expected int field "$key", got: $value');
}

Map<String, Object?> _requireMap(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is Map) return value.cast<String, Object?>();
  throw FormatException('expected object field "$key", got: $value');
}

DateTime? _parseDate(Object? value) {
  if (value is! String || value.isEmpty) return null;
  return DateTime.parse(value).toUtc();
}
