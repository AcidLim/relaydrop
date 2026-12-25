/// 仓储接口：领域层对外部世界的全部诉求。实现由组装层（T07）提供，
/// 典型实现是 core_protocol 的 RelayDropClient + DTO→实体映射。
///
/// 错误语义：实现应把协议错误原样向上抛（core_protocol 的
/// RelayDropApiException 带稳定 code），领域层不另造一套错误码；
/// UI 按 code 分支展示。跨账号/无权访问的资源服务端一律 404，
/// 仓储不做额外区分（不泄露资源是否存在）。
library;

import 'entities.dart';

/// 设备与绑定相关仓储。
abstract interface class DeviceRepository {
  /// 拉取服务器信息（绑定前确认可达/兼容/限制）。
  Future<ServerInfo> serverInfo();

  /// 用账号密码绑定本机。密码只用这一次，实现不得保存密码；
  /// 返回的 token 由调用方存入平台安全存储。
  Future<BoundDevice> bind({
    required String username,
    required String password,
    required String deviceName,
    required DevicePlatform platform,
    String? appVersion,
  });

  /// 同账号全部未解绑设备（含本机）。
  Future<List<Device>> listDevices();

  /// 心跳保活，同时拿到收件箱待收数。
  Future<Heartbeat> heartbeat();

  /// 解绑本机（吊销凭证 + 取消涉及本机的未完成传输）。
  Future<void> unbindSelf();

  /// 远程解绑同账号其他设备。
  Future<void> unbindDevice(String deviceId);
}

/// 传输的查询与状态动作仓储。
///
/// 分块上传/下载的数据面不在这里：那是 core_transfer 引擎的职责
/// （引擎直接用 core_protocol 客户端）。本仓储只管控制面，
/// 供收件箱/发件记录/接受/拒收等 UI 流程使用。
abstract interface class TransferRepository {
  /// 收件箱：本机为接收方且 ready/accepted，按 ready_at 倒序。
  Future<TransferPage> inbox({int? limit, String? cursor});

  /// 本机发送的传输（含全部状态），按 created_at 倒序。
  Future<TransferPage> sentTransfers({
    TransferStatus? status,
    int? limit,
    String? cursor,
  });

  /// 本机接收的传输历史全集（含全部状态），按 created_at 倒序。
  Future<TransferPage> receivedTransfers({
    TransferStatus? status,
    int? limit,
    String? cursor,
  });

  /// 单个传输详情。非收发双方返回 404 transfer_not_found。
  Future<Transfer> getTransfer(String transferId);

  /// 接受（ready → accepted），之后才能下载。幂等。
  Future<Transfer> accept(String transferId);

  /// 拒收（仅 ready）。幂等。
  Future<Transfer> reject(String transferId);

  /// 发送方取消（uploading/ready）。幂等。
  Future<Transfer> cancel(String transferId);

  /// 下载并校验全部文件后确认收妥（accepted → completed）。幂等。
  /// 校验失败时不要调用：删坏文件后在 accepted 状态重下。
  Future<Transfer> acknowledge(String transferId);
}
