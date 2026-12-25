/// 真服务端闭环测试：本地 Go 服务端 + 客户端服务层 + 传输 isolate。
///
/// 默认跳过（无服务端时 flutter test 仍全绿）。手动验证时先起服务端：
///   RELAYDROP_PASSWORD=... relaydrop-server user add lin
///   RELAYDROP_ADDR=127.0.0.1:18080 RELAYDROP_DATA_DIR=/tmp/rd-data \
///     RELAYDROP_DEFAULT_CHUNK_SIZE=262144 RELAYDROP_MIN_CHUNK_SIZE=262144 \
///     relaydrop-server serve
/// 再跑：
///   RELAYDROP_TEST_SERVER_URL=http://127.0.0.1:18080 \
///   RELAYDROP_TEST_USERNAME=lin RELAYDROP_TEST_PASSWORD=... \
///     flutter test test/real_server_test.dart
library;

import 'dart:io';

import 'package:core_domain/core_domain.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:relaydrop_client/app/fake_platform.dart';
import 'package:relaydrop_client/data/relaydrop_service.dart';
import 'package:relaydrop_client/platform/local_files.dart';
import 'package:relaydrop_client/platform/transfer_runner.dart';

void main() {
  final serverUrl = Platform.environment['RELAYDROP_TEST_SERVER_URL'];
  final username = Platform.environment['RELAYDROP_TEST_USERNAME'] ?? 'lin';
  final password = Platform.environment['RELAYDROP_TEST_PASSWORD'] ?? '';

  test(
    '真服务端：绑定→发送→收件箱→接受下载→ack + 拒收 + 取消',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('relaydrop-e2e-');
      addTearDown(() => tempDir.delete(recursive: true));
      final runner = IsolateTransferRunner();
      addTearDown(runner.dispose);

      RelayDropService makeService(String name) {
        return RelayDropService(
          storage: InMemorySecureStorage(),
          runner: runner,
          downloadDirectory: () async =>
              Directory('${tempDir.path}/$name-downloads'),
          platform: DevicePlatform.linux,
        );
      }

      final laptop = makeService('laptop');
      final phone = makeService('phone');
      await laptop.bind(
        serverUrl: serverUrl!,
        username: username,
        password: password,
        deviceName: 'T07笔记本',
      );
      await phone.bind(
        serverUrl: serverUrl,
        username: username,
        password: password,
        deviceName: 'T07手机',
      );

      final devices = await laptop.devices();
      final phoneDevice = devices.firstWhere((d) => d.name == 'T07手机');
      expect(phoneDevice.online, isTrue);

      // 600KB 跨多块（服务端 chunk 256KB 时 3 块）+ 空文件。
      final bytes = List<int>.generate(600 * 1024, (i) => (i * 31) % 251);
      final sourceFile = File('${tempDir.path}/e2e-data.bin');
      await sourceFile.writeAsBytes(bytes);
      final emptyFile = File('${tempDir.path}/e2e-empty.txt');
      await emptyFile.writeAsBytes(const []);

      final outcome = await laptop.send(
        taskId: laptop.newSendTaskId(),
        recipientDeviceId: phoneDevice.id,
        files: [
          await LocalFileSource.fromPath(sourceFile.path),
          await LocalFileSource.fromPath(emptyFile.path),
        ],
        message: 'T07 真服务端验证',
      );

      final heartbeat = await phone.heartbeat();
      expect(heartbeat.inboxPendingCount, greaterThanOrEqualTo(1));
      final inbox = await phone.inbox();
      final transfer = inbox.firstWhere((t) => t.id == outcome.transferId);
      expect(transfer.status, TransferStatus.ready);

      final download = await phone.acceptAndDownload(transfer: transfer);
      expect(
        await File('${download.directoryPath}/e2e-data.bin').readAsBytes(),
        bytes,
      );
      expect(
        await File('${download.directoryPath}/e2e-empty.txt').length(),
        0,
      );
      final sent = await laptop.sentTransfers();
      expect(
        sent.firstWhere((t) => t.id == outcome.transferId).status,
        TransferStatus.completed,
      );

      // 拒收一笔。
      final rejectOutcome = await laptop.send(
        taskId: laptop.newSendTaskId(),
        recipientDeviceId: phoneDevice.id,
        files: [await LocalFileSource.fromPath(emptyFile.path)],
      );
      final rejectInbox = await phone.inbox();
      await phone.reject(
        rejectInbox.firstWhere((t) => t.id == rejectOutcome.transferId).id,
      );
      expect(
        (await laptop.sentTransfers())
            .firstWhere((t) => t.id == rejectOutcome.transferId)
            .status,
        TransferStatus.rejected,
      );

      // 取消一笔。
      final cancelOutcome = await laptop.send(
        taskId: laptop.newSendTaskId(),
        recipientDeviceId: phoneDevice.id,
        files: [await LocalFileSource.fromPath(emptyFile.path)],
      );
      await laptop.cancelSent(cancelOutcome.transferId);
      expect(
        (await laptop.sentTransfers())
            .firstWhere((t) => t.id == cancelOutcome.transferId)
            .status,
        TransferStatus.cancelled,
      );
    },
    skip: serverUrl == null ? '未设置 RELAYDROP_TEST_SERVER_URL，跳过真服务端测试' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
