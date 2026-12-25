/// 用例：UI 触发的业务动作。每个用例做参数预检后委托仓储；
/// 预检失败抛 [DomainValidationException]（不发请求），
/// 服务端校验仍是权威（配额、状态机、账号归属都在服务端）。
///
/// 发送文件的完整流程（哈希→创建→分块→complete）与下载流程
/// （Range 续传→校验→ack）由 core_transfer 引擎承担，
/// 不在这里重复建模：UI 把 UploadJob/DownloadJob 交给传输队列即可。
library;

import 'entities.dart';
import 'repositories.dart';
import 'validation.dart';

/// 客户端预检失败（如设备名为空、附言超长）。
class DomainValidationException implements Exception {
  const DomainValidationException(this.message);

  final String message;

  @override
  String toString() => 'DomainValidationException: $message';
}

/// 绑定本机设备。
class BindDevice {
  const BindDevice(this._devices);

  final DeviceRepository _devices;

  Future<BoundDevice> call({
    required String username,
    required String password,
    required String deviceName,
    required DevicePlatform platform,
    String? appVersion,
  }) {
    if (username.trim().isEmpty) {
      throw const DomainValidationException('username must not be empty');
    }
    if (password.isEmpty) {
      throw const DomainValidationException('password must not be empty');
    }
    if (!isValidDeviceName(deviceName)) {
      throw const DomainValidationException(
        'device name must be 1-64 characters',
      );
    }
    return _devices.bind(
      username: username.trim(),
      password: password,
      deviceName: deviceName.trim(),
      platform: platform,
      appVersion: appVersion,
    );
  }
}

/// 拉取可发送目标（同账号设备，排除本机）。
class ListSendTargets {
  const ListSendTargets(this._devices);

  final DeviceRepository _devices;

  Future<List<Device>> call() async {
    final devices = await _devices.listDevices();
    return [
      for (final device in devices)
        if (!device.isSelf) device,
    ];
  }
}

/// 心跳保活 + 收件箱角标。
class SendHeartbeat {
  const SendHeartbeat(this._devices);

  final DeviceRepository _devices;

  Future<Heartbeat> call() => _devices.heartbeat();
}

/// 解绑本机。
class UnbindSelf {
  const UnbindSelf(this._devices);

  final DeviceRepository _devices;

  Future<void> call() => _devices.unbindSelf();
}

/// 远程解绑其他设备。
class UnbindDevice {
  const UnbindDevice(this._devices);

  final DeviceRepository _devices;

  Future<void> call(String deviceId) {
    if (deviceId.isEmpty) {
      throw const DomainValidationException('deviceId must not be empty');
    }
    return _devices.unbindDevice(deviceId);
  }
}

/// 查看收件箱。
class GetInbox {
  const GetInbox(this._transfers);

  final TransferRepository _transfers;

  Future<TransferPage> call({int? limit, String? cursor}) =>
      _transfers.inbox(limit: limit, cursor: cursor);
}

/// 查看发件记录。
class GetSentTransfers {
  const GetSentTransfers(this._transfers);

  final TransferRepository _transfers;

  Future<TransferPage> call({
    TransferStatus? status,
    int? limit,
    String? cursor,
  }) => _transfers.sentTransfers(status: status, limit: limit, cursor: cursor);
}

/// 接受一笔传输（之后由下载引擎拉文件）。
class AcceptTransfer {
  const AcceptTransfer(this._transfers);

  final TransferRepository _transfers;

  Future<Transfer> call(String transferId) =>
      _transfers.accept(_requireId(transferId));
}

/// 拒收一笔传输。
class RejectTransfer {
  const RejectTransfer(this._transfers);

  final TransferRepository _transfers;

  Future<Transfer> call(String transferId) =>
      _transfers.reject(_requireId(transferId));
}

/// 取消自己发出的传输。
class CancelTransfer {
  const CancelTransfer(this._transfers);

  final TransferRepository _transfers;

  Future<Transfer> call(String transferId) =>
      _transfers.cancel(_requireId(transferId));
}

/// 确认收妥（下载引擎校验通过后调用；也可由引擎自动 ack）。
class AcknowledgeTransfer {
  const AcknowledgeTransfer(this._transfers);

  final TransferRepository _transfers;

  Future<Transfer> call(String transferId) =>
      _transfers.acknowledge(_requireId(transferId));
}

String _requireId(String transferId) {
  if (transferId.isEmpty) {
    throw const DomainValidationException('transferId must not be empty');
  }
  return transferId;
}
