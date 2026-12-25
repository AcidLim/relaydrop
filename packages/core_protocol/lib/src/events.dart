/// WebSocket 事件模型（T10 事件协议，待协调者合并进 protocol.md §11）。
///
/// 推送只作提示：事件只带 ID 与状态，权威状态以 REST 查询为准。
/// 客户端收到事件后刷新对应列表；断线重连后全量对账。
library;

import 'dart:convert';

import 'models.dart';

/// 事件类型。未知类型映射为 [unknown] 并保留 [RelayDropEvent.rawType]，
/// 客户端忽略即可（向前兼容，protocol.md §1.1 同理）。
enum RelayDropEventType {
  /// 连接建立后服务端发的第一帧：确认身份、序号基线、ping 间隔。
  hello('hello'),

  /// 对客户端应用层 `{"event":"ping"}` 的回复。
  pong('pong'),

  /// 传输转入 ready（新文件到达收件箱）。
  transferReady('transfer.ready'),

  /// 传输非终态变更（目前为 accepted）。
  transferUpdated('transfer.updated'),

  /// 传输进入终态（completed/rejected/cancelled/expired）。
  transferFinished('transfer.finished'),

  /// 同账号某设备的第一条 WS 连接建立（WS 在线信号，
  /// 与 REST 心跳 online 是两个信号，展示以 REST 为准）。
  deviceOnline('device.online'),

  /// 同账号某设备的最后一条 WS 连接断开。
  deviceOffline('device.offline'),

  /// 同账号某设备被解绑。
  deviceRevoked('device.revoked'),

  unknown('');

  const RelayDropEventType(this.wireName);

  final String wireName;

  static RelayDropEventType fromWire(Object? value) {
    for (final type in values) {
      if (type != unknown && type.wireName == value) return type;
    }
    return unknown;
  }

  bool get isTransferEvent =>
      this == transferReady ||
      this == transferUpdated ||
      this == transferFinished;

  bool get isDeviceEvent =>
      this == deviceOnline || this == deviceOffline || this == deviceRevoked;
}

/// 一帧推送事件。
class RelayDropEvent {
  const RelayDropEvent({
    required this.type,
    required this.rawType,
    required this.seq,
    this.timestamp,
    this.transferId,
    this.status,
    this.senderDeviceId,
    this.recipientDeviceId,
    this.deviceId,
    this.pingIntervalSeconds,
  });

  final RelayDropEventType type;

  /// 服务端原始事件名字符串（未知类型时靠它识别）。
  final String rawType;

  /// 每条连接独立的投递序号：hello 为 0，其后逐帧 +1
  /// （pong 携带当前序号）。序号跳跃 = 本连接丢帧，
  /// 订阅客户端据此触发对账；重连后从 0 重新计。
  final int seq;

  /// 服务端事件时间（UTC）。
  final DateTime? timestamp;

  // 传输事件字段。
  final String? transferId;
  final TransferStatus? status;
  final String? senderDeviceId;
  final String? recipientDeviceId;

  // 设备事件与 hello 字段。
  final String? deviceId;

  /// hello 字段：服务端原生 ping 间隔（秒）。
  final int? pingIntervalSeconds;

  factory RelayDropEvent.fromJson(Map<String, Object?> json) {
    final rawType = json['event'] as String? ?? '';
    final rawStatus = json['status'];
    return RelayDropEvent(
      type: RelayDropEventType.fromWire(rawType),
      rawType: rawType,
      seq: (json['seq'] as num?)?.toInt() ?? 0,
      timestamp: _parseDate(json['ts']),
      transferId: json['transfer_id'] as String?,
      status: rawStatus == null ? null : TransferStatus.fromWire(rawStatus),
      senderDeviceId: json['sender_device_id'] as String?,
      recipientDeviceId: json['recipient_device_id'] as String?,
      deviceId: json['device_id'] as String?,
      pingIntervalSeconds: (json['ping_interval_seconds'] as num?)?.toInt(),
    );
  }

  /// 解析一帧文本；不是合法 JSON 对象时返回 null（忽略坏帧，不断开）。
  static RelayDropEvent? tryParse(String frame) {
    try {
      final decoded = jsonDecode(frame);
      if (decoded is Map) {
        return RelayDropEvent.fromJson(decoded.cast<String, Object?>());
      }
    } on FormatException {
      // 坏帧忽略：推送是提示通道，不因一帧损坏断开重连。
    }
    return null;
  }

  @override
  String toString() =>
      'RelayDropEvent($rawType, seq=$seq'
      '${transferId != null ? ', transfer=$transferId' : ''}'
      '${deviceId != null ? ', device=$deviceId' : ''})';
}

DateTime? _parseDate(Object? value) {
  if (value is! String || value.isEmpty) return null;
  return DateTime.tryParse(value)?.toUtc();
}
