/// core_domain 仓储接口的实现：core_protocol 客户端 + DTO→实体映射。
///
/// 这是组装层（client）唯一同时认识协议模型与领域实体的地方；
/// UI 与用例只认 core_domain 的实体，协议次版本加字段不会波及 UI。
/// 错误原样上抛（RelayDropApiException 带稳定 code），UI 按 code 分支；
/// 跨账号资源服务端一律 404，这里不做额外区分。
library;

import 'package:core_domain/core_domain.dart' as domain;
import 'package:core_protocol/core_protocol.dart' as protocol;

final class RelayDropRepository
    implements domain.DeviceRepository, domain.TransferRepository {
  RelayDropRepository(this._client);

  final protocol.RelayDropClient _client;

  /// 底层协议客户端。传输引擎（core_transfer）直接用它做数据面；
  /// 控制面（列表/接受/拒收等）走本仓储接口。
  protocol.RelayDropClient get client => _client;

  // ---- DeviceRepository ----

  @override
  Future<domain.ServerInfo> serverInfo() async =>
      mapServerInfo(await _client.serverInfo());

  @override
  Future<domain.BoundDevice> bind({
    required String username,
    required String password,
    required String deviceName,
    required domain.DevicePlatform platform,
    String? appVersion,
  }) async {
    final result = await _client.bind(
      username: username,
      password: password,
      deviceName: deviceName,
      platform: protocol.DevicePlatform.values.byName(platform.name),
      appVersion: appVersion,
    );
    return domain.BoundDevice(
      device: mapDevice(result.device),
      deviceToken: result.deviceToken,
    );
  }

  @override
  Future<List<domain.Device>> listDevices() async => [
        for (final device in await _client.listDevices()) mapDevice(device),
      ];

  @override
  Future<domain.Heartbeat> heartbeat() async {
    final result = await _client.heartbeat();
    return domain.Heartbeat(
      serverTime: result.serverTime,
      inboxPendingCount: result.inboxPendingCount,
    );
  }

  @override
  Future<void> unbindSelf() => _client.unbindSelf();

  @override
  Future<void> unbindDevice(String deviceId) => _client.unbindDevice(deviceId);

  // ---- TransferRepository ----

  @override
  Future<domain.TransferPage> inbox({int? limit, String? cursor}) async =>
      _mapPage(await _client.inbox(limit: limit, cursor: cursor));

  @override
  Future<domain.TransferPage> sentTransfers({
    domain.TransferStatus? status,
    int? limit,
    String? cursor,
  }) async =>
      _mapPage(
        await _client.listTransfers(
          role: protocol.TransferRole.sender,
          status: status == null ? null : _protocolStatus(status),
          limit: limit,
          cursor: cursor,
        ),
      );

  @override
  Future<domain.TransferPage> receivedTransfers({
    domain.TransferStatus? status,
    int? limit,
    String? cursor,
  }) async =>
      _mapPage(
        await _client.listTransfers(
          role: protocol.TransferRole.recipient,
          status: status == null ? null : _protocolStatus(status),
          limit: limit,
          cursor: cursor,
        ),
      );

  @override
  Future<domain.Transfer> getTransfer(String transferId) async =>
      mapTransfer(await _client.getTransfer(transferId));

  @override
  Future<domain.Transfer> accept(String transferId) async =>
      mapTransfer(await _client.acceptTransfer(transferId));

  @override
  Future<domain.Transfer> reject(String transferId) async =>
      mapTransfer(await _client.rejectTransfer(transferId));

  @override
  Future<domain.Transfer> cancel(String transferId) async =>
      mapTransfer(await _client.cancelTransfer(transferId));

  @override
  Future<domain.Transfer> acknowledge(String transferId) async =>
      mapTransfer(await _client.ackTransfer(transferId));

  domain.TransferPage _mapPage(protocol.Page<protocol.Transfer> page) =>
      domain.TransferPage(
        items: [for (final item in page.items) mapTransfer(item)],
        nextCursor: page.nextCursor,
      );
}

// ---- DTO → 实体映射（纯函数，可单测） ----

domain.Device mapDevice(protocol.Device device) => domain.Device(
      id: device.id,
      name: device.name,
      platform: domain.DevicePlatform.values.byName(device.platform.name),
      appVersion: device.appVersion,
      online: device.online,
      lastSeenAt: device.lastSeenAt,
      createdAt: device.createdAt,
      isSelf: device.isSelf,
    );

domain.Transfer mapTransfer(protocol.Transfer transfer) => domain.Transfer(
      id: transfer.id,
      type: domain.TransferType.values.byName(transfer.type.name),
      status: domain.TransferStatus.values.byName(transfer.status.name),
      senderDeviceId: transfer.senderDeviceId,
      senderNameSnapshot: transfer.senderNameSnapshot,
      recipientDeviceId: transfer.recipientDeviceId,
      message: transfer.message,
      totalSize: transfer.totalSize,
      chunkSize: transfer.chunkSize,
      createdAt: transfer.createdAt,
      readyAt: transfer.readyAt,
      expiresAt: transfer.expiresAt,
      finishedAt: transfer.finishedAt,
      files: [
        for (final file in transfer.files)
          domain.TransferFile(
            id: file.id,
            name: file.name,
            size: file.size,
            sha256: file.sha256,
            mime: file.mime,
            chunkCount: file.chunkCount,
          ),
      ],
    );

domain.ServerInfo mapServerInfo(protocol.ServerInfo info) => domain.ServerInfo(
      name: info.name,
      serverVersion: info.serverVersion,
      protocolVersion: info.protocolVersion,
      minProtocolVersion: info.minProtocolVersion,
      websocketEnabled: info.features.websocket,
      textTransferEnabled: info.features.textTransfer,
      registrationEnabled: info.features.registrationEnabled,
      limits: domain.ServerLimits(
        maxFileSize: info.limits.maxFileSize,
        maxFilesPerTransfer: info.limits.maxFilesPerTransfer,
        maxTransferSize: info.limits.maxTransferSize,
        storageQuota: info.limits.storageQuota,
        defaultChunkSize: info.limits.defaultChunkSize,
        minChunkSize: info.limits.minChunkSize,
        maxChunkSize: info.limits.maxChunkSize,
        retentionDays: info.limits.retentionDays,
        uploadTimeoutHours: info.limits.uploadTimeoutHours,
        heartbeatOnlineSeconds: info.limits.heartbeatOnlineSeconds,
      ),
    );

protocol.TransferStatus _protocolStatus(domain.TransferStatus status) =>
    protocol.TransferStatus.values.byName(status.name);
