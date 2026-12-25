/// isolate 入口的端到端冒烟：真起一个内存 HTTP 服务端（最小协议子集），
/// 在独立 isolate 里跑上传引擎，UI 侧只发命令、收状态事件。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:core_transfer/core_transfer.dart';
import 'package:test/test.dart';

/// 平台侧顶层入口（真实项目里由 T07/T08/T09 提供 resolver）。
void _transferIsolateMain(SendPort replyPort) {
  runTransferIsolate(
    replyPort,
    resolveSource: (fileRef) {
      // 测试用不透明句柄：sourceRef 即内存内容键。
      final bytes = _memoryFiles[fileRef['sourceRef']]!;
      return MemoryFileSource(
        name: fileRef['name'] as String,
        bytes: bytes,
        mime: fileRef['mime'] as String?,
      );
    },
    resolveSink: (spec, sinkRef) => MemoryDownloadSink(),
  );
}

final _memoryFiles = <String, List<int>>{'mem-1': List.generate(10, (i) => i)};

void main() {
  test('isolate 内完成分块上传，事件流回到 UI 侧', () async {
    // 最小假服务端：create / bitmap / put chunk / complete。
    final chunks = <int, List<int>>{};
    late Map<String, Object?> declaredFile;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverSub = server.listen((request) async {
      final path = request.uri.path;
      Future<void> sendJson(Object body, int status) async {
        request.response
          ..statusCode = status
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(body));
        await request.response.close();
      }

      Map<String, Object?> transferJson(String status) => {
            'id': 'transfer-1',
            'type': 'files',
            'status': status,
            'sender_device_id': 'self',
            'sender_name_snapshot': 'self',
            'recipient_device_id': 'phone',
            'message': null,
            'total_size': declaredFile['size'],
            'chunk_size': 4,
            'created_at': '2026-12-25T04:01:00Z',
            'ready_at': null,
            'expires_at': null,
            'finished_at': null,
            'files': [
              {
                'id': 'file-1',
                'name': declaredFile['name'],
                'size': declaredFile['size'],
                'sha256': declaredFile['sha256'],
                'mime': declaredFile['mime'],
                'chunk_count': 3,
              },
            ],
          };

      if (request.method == 'POST' && path == '/api/v1/transfers') {
        final body = jsonDecode(await utf8.decodeStream(request)) as Map;
        declaredFile =
            ((body['files'] as List).single as Map).cast<String, Object?>();
        await sendJson(transferJson('uploading'), 201);
      } else if (request.method == 'GET' &&
          path == '/api/v1/transfers/transfer-1/files/file-1') {
        var bitmapByte = 0;
        for (final index in chunks.keys) {
          bitmapByte |= 1 << index;
        }
        await sendJson({
          'file_id': 'file-1',
          'size': declaredFile['size'],
          'chunk_size': 4,
          'chunk_count': 3,
          'received_chunks': chunks.length,
          'bitmap': base64.encode([bitmapByte]),
        }, 200);
      } else if (request.method == 'PUT' &&
          path.startsWith(
            '/api/v1/transfers/transfer-1/files/file-1/chunks/',
          )) {
        final index = int.parse(path.split('/').last);
        final bytes = await request.fold<List<int>>(
          [],
          (acc, piece) => acc..addAll(piece),
        );
        expect(request.headers.value('x-chunk-sha256'), sha256OfBytes(bytes));
        chunks[index] = bytes;
        await sendJson({
          'file_id': 'file-1',
          'index': index,
          'received_chunks': chunks.length,
          'chunk_count': 3,
        }, 200);
      } else if (request.method == 'POST' &&
          path == '/api/v1/transfers/transfer-1/complete') {
        await request.drain<void>();
        final assembled = [for (var i = 0; i < 3; i++) ...chunks[i]!];
        expect(sha256OfBytes(assembled), declaredFile['sha256']);
        await sendJson(transferJson('ready'), 200);
      } else {
        await sendJson({
          'error': {'code': 'not_found', 'message': 'nope'},
        }, 404);
      }
    });

    final receivePort = ReceivePort();
    final isolate = await Isolate.spawn(
      _transferIsolateMain,
      receivePort.sendPort,
    );
    try {
      final events = <TransferIsolateEvent>[];
      final done = Completer<void>();
      late SendPort commandPort;
      final sub = receivePort.listen((raw) {
        final map = (raw as Map).cast<String, Object?>();
        if (map['type'] == 'ready') {
          commandPort = map['commandPort'] as SendPort;
          commandPort.send(
            TransferIsolateCommand.startUpload(
              taskId: 'task-1',
              baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
              deviceToken: 'test-token',
              recipientDeviceId: 'phone',
              files: [
                {
                  'name': 'a.bin',
                  'size': 10,
                  'mime': null,
                  'sourceRef': 'mem-1',
                },
              ],
            ),
          );
        } else if (map['type'] == 'state') {
          final event = TransferIsolateEvent.fromMap(map);
          events.add(event);
          if (event.isFinished && !done.isCompleted) done.complete();
        }
      });

      await done.future.timeout(const Duration(seconds: 30));
      expect(events.last.status, 'completed');
      expect(events.last.transferId, 'transfer-1');
      expect(events.last.fraction, 1);
      expect(chunks.keys.toSet(), {0, 1, 2});

      commandPort.send(TransferIsolateCommand.shutdown());
      await sub.cancel();
    } finally {
      isolate.kill(priority: Isolate.immediate);
      receivePort.close();
      await serverSub.cancel();
      await server.close(force: true);
    }
  });
}
