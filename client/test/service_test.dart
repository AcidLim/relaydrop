/// 服务层逻辑测试：假服务端（fake_backend.dart）打通
/// 绑定 → 设备 → 发送 → 收件箱 → 接受下载 → ack 闭环，
/// 以及拒收/取消/配额/发给自己/token 失效/断点续传。
library;

import 'dart:io';

import 'package:core_domain/core_domain.dart';
import 'package:core_protocol/core_protocol.dart'
    hide DevicePlatform, TransferStatus, TransferType;
import 'package:flutter_test/flutter_test.dart';
import 'package:relaydrop_client/app/fake_platform.dart';
import 'package:relaydrop_client/data/error_messages.dart';
import 'package:relaydrop_client/data/relaydrop_service.dart';
import 'package:relaydrop_client/platform/local_files.dart';
import 'package:relaydrop_client/platform/transfer_runner.dart';

import 'fake_backend.dart';

void main() {
  late FakeRelayDropBackend backend;
  late Directory tempDir;

  setUp(() async {
    backend = FakeRelayDropBackend(chunkSize: 1024);
    tempDir = await Directory.systemTemp.createTemp('relaydrop-service-');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  RelayDropService makeService(
    InMemorySecureStorage storage,
    String downloadSubdir, {
    void Function()? onUnauthorized,
  }) {
    return RelayDropService(
      storage: storage,
      runner: InProcessTransferRunner(httpClientFactory: () => backend),
      downloadDirectory: () async =>
          Directory('${tempDir.path}/$downloadSubdir'),
      httpClientFactory: () => backend,
      platform: DevicePlatform.linux,
      onUnauthorized: onUnauthorized,
    );
  }

  Future<RelayDropService> boundService(
    InMemorySecureStorage storage,
    String downloadSubdir,
    String deviceName, {
    void Function()? onUnauthorized,
  }) async {
    final service = makeService(
      storage,
      downloadSubdir,
      onUnauthorized: onUnauthorized,
    );
    await service.bind(
      serverUrl: 'http://localhost:8080',
      username: 'lin',
      password: 'correct-password',
      deviceName: deviceName,
    );
    return service;
  }

  Future<LocalFileSource> writeFile(String name, List<int> bytes) async {
    final file = File('${tempDir.path}/$name');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
    return LocalFileSource.fromPath(file.path);
  }

  group('地址与错误文案', () {
    test('normalizeServerUrl：补 scheme、去尾斜杠、保留路径前缀', () {
      expect(
        normalizeServerUrl('relay.example.com').toString(),
        'https://relay.example.com',
      );
      expect(
        normalizeServerUrl('http://192.168.1.10:8080/').toString(),
        'http://192.168.1.10:8080',
      );
      expect(
        normalizeServerUrl('https://example.com/relaydrop/').toString(),
        'https://example.com/relaydrop',
      );
      expect(() => normalizeServerUrl('ftp://x'), throwsFormatException);
      expect(() => normalizeServerUrl(''), throwsFormatException);
      expect(
        () => normalizeServerUrl('https://user:pw@example.com'),
        throwsFormatException,
      );
    });

    test('isInsecureRemoteUrl：明文非本机才警告', () {
      expect(isInsecureRemoteUrl(Uri.parse('http://192.168.1.10')), isTrue);
      expect(isInsecureRemoteUrl(Uri.parse('http://localhost:8080')), isFalse);
      expect(isInsecureRemoteUrl(Uri.parse('http://127.0.0.1:8080')), isFalse);
      expect(isInsecureRemoteUrl(Uri.parse('https://example.com')), isFalse);
    });

    test('错误文案按 code 分支：配额/发给自己/离线', () {
      const quota = RelayDropApiException(
        statusCode: 507,
        code: RelayDropErrorCode.quotaExceeded,
        rawCode: 'quota_exceeded',
        message: 'storage quota exceeded',
      );
      expect(userMessageForError(quota), contains('配额'));
      const self = RelayDropApiException(
        statusCode: 422,
        code: RelayDropErrorCode.cannotSendToSelf,
        rawCode: 'cannot_send_to_self',
        message: 'cannot send to self',
      );
      expect(userMessageForError(self), contains('本机'));
      expect(
        userMessageForError(const RelayDropTransportException('x')),
        contains('连不上服务器'),
      );
      // 真实原因透传到文案，方便真机排查。
      expect(
        userMessageForError(
          const RelayDropTransportException(
            'network error',
            cause: 'Connection reset by peer',
          ),
        ),
        contains('Connection reset by peer'),
      );
      expect(
        userMessageForError(
          const LocalTransferException('FileSystemException: not found'),
        ),
        contains('本地处理失败'),
      );
    });
  });

  group('绑定与恢复', () {
    test('密码错误给 invalid_credentials 文案且不落盘', () async {
      final storage = InMemorySecureStorage();
      final service = makeService(storage, 'a');
      await expectLater(
        service.bind(
          serverUrl: 'http://localhost:8080',
          username: 'lin',
          password: 'wrong',
          deviceName: '测试机',
        ),
        throwsA(
          isA<RelayDropApiException>().having(
            (e) => e.code,
            'code',
            RelayDropErrorCode.invalidCredentials,
          ),
        ),
      );
      expect(storage.values, isEmpty);
      expect(service.isBound, isFalse);
    });

    test('绑定成功保存 token 不保存密码；新实例可恢复', () async {
      final storage = InMemorySecureStorage();
      final service = await boundService(storage, 'a', '天选6 Pro');
      expect(service.isBound, isTrue);
      expect(storage.values.values, isNot(contains('correct-password')));
      expect(storage.values['device_token'], isNotEmpty);

      final restored = makeService(storage, 'a');
      final binding = await restored.restore();
      expect(binding?.deviceName, '天选6 Pro');
      expect(restored.restoreOffline, isFalse);
      final devices = await restored.devices();
      expect(devices.single.isSelf, isTrue);
    });

    test('服务器连不上时恢复为离线绑定，凭证保留', () async {
      final storage = InMemorySecureStorage();
      await boundService(storage, 'a', '天选6 Pro');
      backend.offline = true;
      final restored = makeService(storage, 'a');
      final binding = await restored.restore();
      expect(binding, isNotNull);
      expect(restored.restoreOffline, isTrue);
      expect(storage.values['device_token'], isNotEmpty);
    });

    test('token 被解绑后恢复清本地并给提示；调用触发 unauthorized 回调', () async {
      final storage = InMemorySecureStorage();
      final service = await boundService(storage, 'a', '天选6 Pro');
      backend.revokeDevice(service.binding!.deviceId);

      var callbackFired = false;
      final restored = makeService(
        storage,
        'a',
        onUnauthorized: () => callbackFired = true,
      );
      expect(await restored.restore(), isNull);
      expect(restored.restoreNotice, contains('重新绑定'));
      expect(storage.values, isEmpty);
      expect(callbackFired, isFalse); // restore 自己处理，不走回调

      // 已绑定状态下被踢：下一次调用触发回调（UI 跳绑定页）。
      final storage2 = InMemorySecureStorage();
      final service2 = await boundService(
        storage2,
        'a',
        '手机',
        onUnauthorized: () => callbackFired = true,
      );
      backend.revokeDevice(service2.binding!.deviceId);
      await expectLater(
          service2.devices(), throwsA(isA<RelayDropApiException>()));
      expect(callbackFired, isTrue);
    });
  });

  group('发送/接收闭环', () {
    test('绑定→设备→发送→收件箱→接受下载→ack，哈希一致', () async {
      final laptop =
          await boundService(InMemorySecureStorage(), 'laptop', '天选6 Pro');
      final phone = await boundService(
          InMemorySecureStorage(), 'phone', 'REDMI K80 Ultra');

      final devices = await laptop.devices();
      expect(devices, hasLength(2));
      final phoneDevice = devices.firstWhere((d) => !d.isSelf);
      expect(phoneDevice.name, 'REDMI K80 Ultra');

      // 2500 字节跨 3 块（chunkSize=1024）+ 一个空文件。
      final bytes = List<int>.generate(2500, (i) => i % 251);
      final source = await writeFile('照片数据.bin', bytes);
      final empty = await writeFile('空文件.txt', const []);
      var lastFraction = 0.0;
      final outcome = await laptop.send(
        taskId: laptop.newSendTaskId(),
        recipientDeviceId: phoneDevice.id,
        files: [source, empty],
        message: '照片在里面',
        onProgress: (p) => lastFraction = p.fraction,
      );
      expect(lastFraction, 1);
      expect(backend.transferStatus(outcome.transferId), 'ready');

      // 心跳角标：手机收件箱有 1 笔待接收。
      final heartbeat = await phone.heartbeat();
      expect(heartbeat.inboxPendingCount, 1);

      final inbox = await phone.inbox();
      expect(inbox, hasLength(1));
      expect(inbox.single.message, '照片在里面');
      expect(inbox.single.senderNameSnapshot, '天选6 Pro');

      final download = await phone.acceptAndDownload(transfer: inbox.single);
      expect(download.savedFileNames, containsAll(['照片数据.bin', '空文件.txt']));
      final saved = File('${download.directoryPath}/照片数据.bin');
      expect(await saved.readAsBytes(), bytes);
      expect(
        await File('${download.directoryPath}/空文件.txt').length(),
        0,
      );
      // ack 后服务端 completed，收件箱清空，发件记录显示已完成。
      expect(backend.transferStatus(outcome.transferId), 'completed');
      expect(await phone.inbox(), isEmpty);
      final sent = await laptop.sentTransfers();
      expect(sent.single.status, TransferStatus.completed);
    });

    test('拒收后收件箱清空、发件记录显示已拒收', () async {
      final laptop =
          await boundService(InMemorySecureStorage(), 'laptop', '天选6 Pro');
      final phone = await boundService(InMemorySecureStorage(), 'phone', '手机');
      final phoneId = (await laptop.devices()).firstWhere((d) => !d.isSelf).id;
      final source = await writeFile('a.txt', 'hello'.codeUnits);
      final outcome = await laptop.send(
        taskId: laptop.newSendTaskId(),
        recipientDeviceId: phoneId,
        files: [source],
      );
      final inbox = await phone.inbox();
      await phone.reject(inbox.single.id);
      expect(await phone.inbox(), isEmpty);
      expect(backend.transferStatus(outcome.transferId), 'rejected');
      expect(
        (await laptop.sentTransfers()).single.status,
        TransferStatus.rejected,
      );
    });

    test('上一笔被拒收后带旧续传凭据重发：自动按新发送成功', () async {
      // 真机死循环（2026-12-25）：第一次发送成功、对方拒收，
      // 点重试仍带旧 resumeTransferId，旧代码误报「连不上」
      // 且永远发不出去。现在应清凭据自动新建一笔。
      final laptop =
          await boundService(InMemorySecureStorage(), 'laptop', '天选6 Pro');
      final phone = await boundService(InMemorySecureStorage(), 'phone', '手机');
      final phoneId = (await laptop.devices()).firstWhere((d) => !d.isSelf).id;
      final source = await writeFile('a.txt', 'hello'.codeUnits);
      final first = await laptop.send(
        taskId: laptop.newSendTaskId(),
        recipientDeviceId: phoneId,
        files: [source],
      );
      await phone.reject((await phone.inbox()).single.id);
      final second = await laptop.send(
        taskId: laptop.newSendTaskId(),
        recipientDeviceId: phoneId,
        files: [source],
        resumeTransferId: first.transferId,
      );
      expect(second.transferId, isNot(first.transferId));
      expect(backend.transferStatus(second.transferId), 'ready');
      expect(await phone.inbox(), hasLength(1));
    });

    test('发送方取消 ready 传输', () async {
      final laptop =
          await boundService(InMemorySecureStorage(), 'laptop', '天选6 Pro');
      final phone = await boundService(InMemorySecureStorage(), 'phone', '手机');
      final phoneId = (await laptop.devices()).firstWhere((d) => !d.isSelf).id;
      final source = await writeFile('a.txt', 'hello'.codeUnits);
      final outcome = await laptop.send(
        taskId: laptop.newSendTaskId(),
        recipientDeviceId: phoneId,
        files: [source],
      );
      await laptop.cancelSent(outcome.transferId);
      expect(backend.transferStatus(outcome.transferId), 'cancelled');
      expect(await phone.inbox(), isEmpty);
    });

    test('发给自己被挡（cannot_send_to_self 422）', () async {
      final laptop =
          await boundService(InMemorySecureStorage(), 'laptop', '天选6 Pro');
      final source = await writeFile('a.txt', 'hello'.codeUnits);
      await expectLater(
        laptop.send(
          taskId: laptop.newSendTaskId(),
          recipientDeviceId: laptop.binding!.deviceId,
          files: [source],
        ),
        throwsA(
          isA<RelayDropApiException>()
              .having((e) => e.statusCode, 'status', 422)
              .having(
                (e) => e.code,
                'code',
                RelayDropErrorCode.cannotSendToSelf,
              ),
        ),
      );
    });

    test('配额不足给 quota_exceeded 507', () async {
      backend = FakeRelayDropBackend(chunkSize: 1024, storageQuota: 100);
      final laptop =
          await boundService(InMemorySecureStorage(), 'laptop', '天选6 Pro');
      await boundService(InMemorySecureStorage(), 'phone', '手机');
      final phoneId = (await laptop.devices()).firstWhere((d) => !d.isSelf).id;
      final source = await writeFile('big.bin', List<int>.filled(500, 1));
      await expectLater(
        laptop.send(
          taskId: laptop.newSendTaskId(),
          recipientDeviceId: phoneId,
          files: [source],
        ),
        throwsA(
          isA<RelayDropApiException>()
              .having((e) => e.statusCode, 'status', 507)
              .having(
                (e) => e.code,
                'code',
                RelayDropErrorCode.quotaExceeded,
              ),
        ),
      );
      expect(userMessageForError, isNotNull);
    });

    test('上传中途断网后凭续传凭据重试，只补缺失块', () async {
      final storage = InMemorySecureStorage();
      final laptop = await boundService(storage, 'laptop', '天选6 Pro');
      final phone = await boundService(InMemorySecureStorage(), 'phone', '手机');
      final phoneId = (await laptop.devices()).firstWhere((d) => !d.isSelf).id;
      final bytes = List<int>.generate(2500, (i) => i % 251);
      final source = await writeFile('data.bin', bytes);

      backend.failChunkPuts = true;
      await expectLater(
        laptop.send(
          taskId: laptop.newSendTaskId(),
          recipientDeviceId: phoneId,
          files: [source],
        ),
        throwsA(isA<RelayDropTransportException>()),
      );
      final pending = await laptop.pendingUpload();
      expect(pending, isNotNull);
      expect(backend.transferStatus(pending!.transferId), 'uploading');

      backend.failChunkPuts = false;
      final putsBefore = backend.chunkPutCount;
      final outcome = await laptop.send(
        taskId: laptop.newSendTaskId(),
        recipientDeviceId: phoneId,
        files: [source],
        resumeTransferId: pending.transferId,
      );
      expect(outcome.transferId, pending.transferId);
      expect(backend.chunkPutCount - putsBefore, 3); // 3 块全补
      expect(await laptop.pendingUpload(), isNull);
      expect(await phone.inbox(), hasLength(1));
    }, timeout: const Timeout(Duration(seconds: 60)));
  });
}
