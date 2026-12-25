/// 已废弃（T07 接真 API 后生产代码不再引用）：保留文件仅作
/// T04 假数据形状参考，后续清理任务可整体删除 demo/ 目录。
/// 假数据集中处：四个主页面与绑定页的全部演示数据都在这里。
///
/// T07 接真 API 时只需替换 providers 的数据来源（见 lib/app/providers.dart），
/// 页面代码不动。时间以「现在」为基准生成，保证在线状态与过期倒计时
/// 在任何时候打开都合理。
library;

import 'models.dart';

abstract final class FakeData {
  static const String selfDeviceId = '3f6b0f62-1c2a-4b7e-9d01-2a3b4c5d6e7f';
  static const String laptopDeviceId = '7a1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d';
  static const String serverDeviceId = '9c8b7a65-4321-4fed-ba98-76543210fedc';

  static List<Device> devices() {
    final now = DateTime.now().toUtc();
    return [
      Device(
        id: selfDeviceId,
        name: 'REDMI K80 Ultra',
        platform: DevicePlatform.android,
        appVersion: '0.1.0',
        online: true,
        lastSeenAt: now,
        createdAt: now.subtract(const Duration(days: 2)),
        isSelf: true,
      ),
      Device(
        id: laptopDeviceId,
        name: '天选6 Pro',
        platform: DevicePlatform.linux,
        appVersion: '0.1.0',
        online: true,
        lastSeenAt: now.subtract(const Duration(seconds: 20)),
        createdAt: now.subtract(const Duration(days: 2)),
      ),
      Device(
        id: serverDeviceId,
        name: 'Ubuntu 服务器',
        platform: DevicePlatform.cli,
        appVersion: '0.1.0',
        online: false,
        lastSeenAt: now.subtract(const Duration(hours: 5, minutes: 12)),
        createdAt: now.subtract(const Duration(days: 1)),
      ),
    ];
  }

  static BindingInfo binding() {
    return const BindingInfo(
      serverUrl: 'https://relay.example.com',
      username: 'lin',
      deviceName: 'REDMI K80 Ultra',
      serverVersion: '0.1.0',
      protocolVersion: '1.0',
      retentionDays: 7,
    );
  }

  static List<Transfer> inbox() {
    final now = DateTime.now().toUtc();
    const chunkSize = 4194304;
    return [
      Transfer(
        id: 'b2c3d4e5-f607-4819-a2b3-c4d5e6f70819',
        type: 'files',
        status: TransferStatus.ready,
        senderDeviceId: laptopDeviceId,
        senderNameSnapshot: '天选6 Pro',
        recipientDeviceId: selfDeviceId,
        message: '照片在里面',
        totalSize: 10485760 + 5242880,
        chunkSize: chunkSize,
        createdAt: now.subtract(const Duration(hours: 2)),
        readyAt: now.subtract(const Duration(hours: 2)),
        expiresAt: now.add(const Duration(days: 5, hours: 22)),
        files: const [
          TransferFile(
            id: 'c3d4e5f6-0718-492a-b3c4-d5e6f708192a',
            name: 'IMG_0001.jpg',
            size: 10485760,
            sha256:
                'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
            mime: 'image/jpeg',
            chunkCount: 3,
          ),
          TransferFile(
            id: 'd4e5f6a7-1829-4a3b-c4d5-e6f708192a3b',
            name: 'IMG_0002.jpg',
            size: 5242880,
            sha256:
                '9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08',
            mime: 'image/jpeg',
            chunkCount: 2,
          ),
        ],
      ),
      Transfer(
        id: 'e5f6a7b8-293a-4b4c-d5e6-f708192a3b4c',
        type: 'files',
        status: TransferStatus.ready,
        senderDeviceId: serverDeviceId,
        senderNameSnapshot: 'Ubuntu 服务器',
        recipientDeviceId: selfDeviceId,
        message: '昨晚的备份日志',
        totalSize: 262144,
        chunkSize: chunkSize,
        createdAt: now.subtract(const Duration(days: 6, hours: 3)),
        readyAt: now.subtract(const Duration(days: 6, hours: 3)),
        expiresAt: now.add(const Duration(hours: 21)),
        files: const [
          TransferFile(
            id: 'f6a7b8c9-3a4b-4c5d-e6f7-08192a3b4c5d',
            name: 'backup-2026-12-24.log',
            size: 262144,
            sha256:
                '2c26b46b68ffc68ff99b453c1d30413413422d706483bfa0f98a5e1fca7e58',
            mime: 'text/plain',
            chunkCount: 1,
          ),
        ],
      ),
      Transfer(
        id: 'a7b8c9d0-4b5c-4d6e-f708-192a3b4c5d6e',
        type: 'files',
        status: TransferStatus.accepted,
        senderDeviceId: laptopDeviceId,
        senderNameSnapshot: '天选6 Pro',
        recipientDeviceId: selfDeviceId,
        totalSize: 73400320,
        chunkSize: chunkSize,
        createdAt: now.subtract(const Duration(minutes: 10)),
        readyAt: now.subtract(const Duration(minutes: 9)),
        expiresAt: now.add(const Duration(days: 6, hours: 23)),
        files: const [
          TransferFile(
            id: 'b8c9d0e1-5c6d-4e7f-0819-2a3b4c5d6e7f',
            name: 'relaydrop-notes.pdf',
            size: 73400320,
            sha256:
                'fcde2b2edba56bf408601fb721fe9b5c338d10ee429ea04fae5511b68fbf8fb9',
            mime: 'application/pdf',
            chunkCount: 18,
          ),
        ],
      ),
    ];
  }
}
