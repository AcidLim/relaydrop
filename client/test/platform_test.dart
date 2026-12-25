/// 平台默认实现测试：文件版安全存储、下载落盘 sink、本地文件源、
/// 会话存储往返。
library;

import 'dart:io';

import 'package:core_transfer/core_transfer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:relaydrop_client/app/fake_platform.dart';
import 'package:relaydrop_client/data/session_store.dart';
import 'package:relaydrop_client/platform/local_files.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('relaydrop-platform-');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  group('FileSecureStorage', () {
    test('读写删往返，新实例能读回，文件权限 0600', () async {
      final dir = Directory('${tempDir.path}/secure');
      final storage = FileSecureStorage(directoryResolver: () async => dir);
      await storage.write('device_token', 'secret-token-value');
      await storage.write('server_url', 'http://localhost:8080');
      expect(await storage.read('device_token'), 'secret-token-value');

      final reopened = FileSecureStorage(directoryResolver: () async => dir);
      expect(await reopened.read('server_url'), 'http://localhost:8080');
      await reopened.delete('device_token');
      expect(await reopened.read('device_token'), isNull);

      if (!Platform.isWindows) {
        final stat = await File('${dir.path}/secure_storage.json').stat();
        expect(stat.mode & 0x1FF, 0x180, reason: '0600 = 0x180');
      }
    });
  });

  group('DirectoryDownloadSink', () {
    DownloadFileSpec spec(String name, int size) => DownloadFileSpec(
          id: 'file-1',
          name: name,
          size: size,
          sha256: '0' * 64,
        );

    test('append/length/openRead/truncate 与 finalize 改名去重', () async {
      final sink = DirectoryDownloadSink(
        directory: tempDir,
        transferId: 't1',
        spec: spec('报告.pdf', 5),
      );
      expect(await sink.length(), 0);
      await sink.append([1, 2, 3]);
      await sink.flush();
      await sink.close();
      // 新 sink 指向同一残片（续传依据）。
      final resumed = DirectoryDownloadSink(
        directory: tempDir,
        transferId: 't1',
        spec: spec('报告.pdf', 5),
      );
      expect(await resumed.length(), 3);
      await resumed.append([4, 5]);
      await resumed.close();
      final bytes = await resumed.openRead().expand((c) => c).toList();
      expect(bytes, [1, 2, 3, 4, 5]);

      expect(await resumed.finalize(), '报告.pdf');
      expect(
          await File('${tempDir.path}/报告.pdf').readAsBytes(), [1, 2, 3, 4, 5]);

      // 同名再下载：自动去重改名，不覆盖已有文件。
      final again = DirectoryDownloadSink(
        directory: tempDir,
        transferId: 't2',
        spec: spec('报告.pdf', 1),
      );
      await again.append([9]);
      await again.close();
      expect(await again.finalize(), '报告 (1).pdf');
    });

    test('空文件 finalize 补空文件；truncate 清空残片', () async {
      final sink = DirectoryDownloadSink(
        directory: tempDir,
        transferId: 't1',
        spec: spec('empty.txt', 0),
      );
      expect(await sink.finalize(), 'empty.txt');
      expect(await File('${tempDir.path}/empty.txt').length(), 0);

      final sink2 = DirectoryDownloadSink(
        directory: tempDir,
        transferId: 't1',
        spec: spec('bad.bin', 3),
      );
      await sink2.append([1, 2, 3]);
      await sink2.close();
      await sink2.truncate(0);
      expect(await sink2.length(), 0);
    });

    test('展示名清洗防路径穿越', () async {
      final sink = DirectoryDownloadSink(
        directory: tempDir,
        transferId: 't1',
        spec: spec('../../etc/passwd', 1),
      );
      await sink.append([65]);
      await sink.close();
      final saved = await sink.finalize();
      expect(saved, 'passwd');
      expect(await File('${tempDir.path}/passwd').exists(), isTrue);
    });
  });

  group('LocalFileSource / mime', () {
    test('fromPath 取大小与展示名，流式可重复读', () async {
      final file = File('${tempDir.path}/IMG_0001.jpg');
      await file.writeAsBytes([1, 2, 3, 4]);
      final source = await LocalFileSource.fromPath(file.path);
      expect(source.name, 'IMG_0001.jpg');
      expect(source.size, 4);
      expect(source.mime, 'image/jpeg');
      expect(await source.openRead().expand((c) => c).toList(), [1, 2, 3, 4]);
      expect(await source.openRead().expand((c) => c).toList(), [1, 2, 3, 4]);
    });

    test('不存在的路径抛 ArgumentError', () async {
      await expectLater(
        LocalFileSource.fromPath('${tempDir.path}/nope.bin'),
        throwsArgumentError,
      );
    });
  });

  group('SessionStore', () {
    test('绑定信息与续传凭据往返，clear 全清', () async {
      final storage = InMemorySecureStorage();
      final store = SessionStore(storage);
      const binding = BindingInfo(
        serverUrl: 'http://localhost:8080',
        username: 'lin',
        deviceId: 'device-1',
        deviceName: '天选6 Pro',
        serverVersion: '0.1.0',
        protocolVersion: '1.0',
        retentionDays: 7,
      );
      await store.saveBinding(binding: binding, deviceToken: 'tok');
      final read = await store.readBinding();
      expect(read?.binding.deviceName, '天选6 Pro');
      expect(read?.deviceToken, 'tok');

      await store.savePendingUpload(
        const PendingUpload(
          transferId: 't1',
          recipientDeviceId: 'device-2',
          filePaths: ['/tmp/a.bin'],
          message: 'hi',
        ),
      );
      final pending = await store.readPendingUpload();
      expect(pending?.transferId, 't1');
      expect(pending?.filePaths, ['/tmp/a.bin']);

      await store.clear();
      expect(await store.readBinding(), isNull);
      expect(await store.readPendingUpload(), isNull);
      expect(storage.values, isEmpty);
    });
  });
}
