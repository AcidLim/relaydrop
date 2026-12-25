/// 真机问题修复测试（2026-12-25）：
/// - 私网/Tailscale 地址直连不走环境代理；
/// - 任意请求成功/传输失败都通知连接状态（离线横幅清除）；
/// - 取消发送立即打断在途请求。
library;

import 'dart:async';
import 'dart:io';

import 'package:core_domain/core_domain.dart';
import 'package:core_transfer/core_transfer.dart'
    show TransferCancelledException;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:relaydrop_client/app/fake_platform.dart';
import 'package:relaydrop_client/data/http_client_factory.dart';
import 'package:relaydrop_client/data/relaydrop_service.dart';
import 'package:relaydrop_client/platform/local_files.dart';
import 'package:relaydrop_client/platform/transfer_runner.dart';

import 'fake_backend.dart';

void main() {
  group('isDirectHost', () {
    test('Tailscale/私网/本机直连，公网域名走环境代理', () {
      for (final host in [
        '100.86.235.72', // Tailscale CGNAT
        '100.64.0.1',
        '192.168.1.10',
        '10.0.0.5',
        '172.16.3.4',
        '127.0.0.1',
        'localhost',
        'nas.local',
        'server.tail1234.ts.net',
        '::1',
        'fd00::1',
      ]) {
        expect(isDirectHost(host), isTrue, reason: host);
        final uriHost = host.contains(':') ? '[$host]' : host;
        expect(
          relayDropFindProxy(Uri.parse('http://$uriHost:8080')),
          'DIRECT',
          reason: host,
        );
      }
      for (final host in [
        'example.com',
        '8.8.8.8',
        '172.32.0.1',
        '100.128.0.1'
      ]) {
        expect(isDirectHost(host), isFalse, reason: host);
      }
    });
  });

  group('连接状态回调', () {
    test('刷新成功通知 online，传输失败通知 offline，恢复后再 online', () async {
      final backend = FakeRelayDropBackend();
      final tempDir = await Directory.systemTemp.createTemp('rd-conn-');
      addTearDown(() => tempDir.delete(recursive: true));
      final events = <bool>[];
      final service = RelayDropService(
        storage: InMemorySecureStorage(),
        runner: InProcessTransferRunner(httpClientFactory: () => backend),
        downloadDirectory: () async => tempDir,
        httpClientFactory: () => backend,
        platform: DevicePlatform.linux,
        onConnectivityChanged: events.add,
      );
      await service.bind(
        serverUrl: 'http://100.86.235.72:8080',
        username: 'lin',
        password: 'correct-password',
        deviceName: 'pc',
      );
      await service.devices();
      expect(events.last, isTrue);

      backend.offline = true;
      await expectLater(service.devices(), throwsA(anything));
      expect(events.last, isFalse);

      backend.offline = false;
      await service.devices();
      expect(events.last, isTrue);
    });
  });

  group('取消打断在途请求', () {
    test('请求挂住时 cancel 立即以取消异常结束，不等超时', () async {
      final hanging = _HangingClient();
      var factoryCalls = 0;
      final runner = InProcessTransferRunner(
        // 第一次是任务连接（挂住）；取消后的服务端清理用新连接，
        // 这里让它立刻失败，验证清理失败不掩盖取消。
        httpClientFactory: () =>
            ++factoryCalls == 1 ? hanging : _FailingClient(),
      );
      final tempDir = await Directory.systemTemp.createTemp('rd-cancel-');
      addTearDown(() => tempDir.delete(recursive: true));
      final file = File('${tempDir.path}/a.txt');
      await file.writeAsString('hello');
      final source = await LocalFileSource.fromPath(file.path);

      final future = runner.upload(
        taskId: 't1',
        baseUri: Uri.parse('http://100.86.235.72:8080'),
        deviceToken: 'token',
        recipientDeviceId: 'other',
        files: [source],
      );
      // 等请求真正发出并挂住。
      await hanging.started.future.timeout(const Duration(seconds: 5));
      final watch = Stopwatch()..start();
      runner.cancel('t1');
      await expectLater(
        future.timeout(const Duration(seconds: 5)),
        throwsA(isA<TransferCancelledException>()),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(hanging.closed, isTrue);
    });
  });
}

final class _FailingClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    throw http.ClientException('connection refused', request.url);
  }
}

/// send 永不返回、close 时让在途请求失败的假客户端，
/// 模拟 IOClient.close 打断在途请求的行为。
final class _HangingClient extends http.BaseClient {
  final Completer<void> started = Completer<void>();
  final Completer<http.StreamedResponse> _pending =
      Completer<http.StreamedResponse>();
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (!started.isCompleted) started.complete();
    return _pending.future;
  }

  @override
  void close() {
    closed = true;
    if (!_pending.isCompleted) {
      _pending.completeError(http.ClientException('connection closed'));
    }
  }
}
