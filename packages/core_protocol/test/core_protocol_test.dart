import 'dart:convert';

import 'package:core_protocol/core_protocol.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

http.Response jsonResponse(
  Object? body,
  int status, {
  Map<String, String>? headers,
}) =>
    http.Response(
      jsonEncode(body),
      status,
      headers: {'content-type': 'application/json; charset=utf-8', ...?headers},
    );

Map<String, Object?> transferJson({
  String status = 'ready',
  int chunkSize = 4194304,
}) =>
    {
      'id': 'b2c3d4e5-f607-4819-a2b3-c4d5e6f70819',
      'type': 'files',
      'status': status,
      'sender_device_id': '3f6b0f62-1c2a-4b7e-9d01-2a3b4c5d6e7f',
      'sender_name_snapshot': 'REDMI K80 Ultra',
      'recipient_device_id': '7a1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d',
      'message': '照片在里面',
      'total_size': 10485760,
      'chunk_size': chunkSize,
      'created_at': '2026-12-25T04:01:00Z',
      'ready_at': '2026-12-25T04:02:00Z',
      'expires_at': '2027-01-01T04:02:00Z',
      'finished_at': null,
      'future_field': {'ignored': true},
      'files': [
        {
          'id': 'c3d4e5f6-0718-492a-b3c4-d5e6f708192a',
          'name': 'IMG_0001.jpg',
          'size': 10485760,
          'sha256':
              'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
          'mime': 'image/jpeg',
          'chunk_count': 3,
        },
      ],
    };

void main() {
  group('baseUri 归一化', () {
    test('根地址自动补 /api/v1', () {
      final client = RelayDropClient(baseUri: Uri.parse('https://nas:8080'));
      expect(client.apiBase.toString(), 'https://nas:8080/api/v1');
    });

    test('带路径前缀的反代地址', () {
      final client = RelayDropClient(
        baseUri: Uri.parse('https://example.com/relaydrop/'),
      );
      expect(client.apiBase.toString(), 'https://example.com/relaydrop/api/v1');
    });

    test('已含 /api/v1 不重复补', () {
      final client = RelayDropClient(
        baseUri: Uri.parse('http://127.0.0.1:8080/api/v1'),
      );
      expect(client.apiBase.toString(), 'http://127.0.0.1:8080/api/v1');
    });
  });

  group('server-info 与版本协商', () {
    test('解析限制与功能开关，未知字段忽略', () async {
      final client = RelayDropClient(
        baseUri: Uri.parse('https://nas'),
        httpClient: MockClient((request) async {
          expect(request.url.path, '/api/v1/server-info');
          expect(request.headers.containsKey('authorization'), isFalse);
          expect(request.headers['x-relaydrop-protocol'], '1.1');
          return jsonResponse({
            'name': 'RelayDrop',
            'server_version': '0.1.0',
            'protocol_version': '1.0',
            'min_protocol_version': '1.0',
            'features': {
              'websocket': false,
              'text_transfer': false,
              'registration_enabled': false,
            },
            'limits': {
              'max_file_size': 2147483648,
              'max_files_per_transfer': 100,
              'max_transfer_size': 4294967296,
              'storage_quota': 10737418240,
              'default_chunk_size': 4194304,
              'min_chunk_size': 262144,
              'max_chunk_size': 16777216,
              'retention_days': 7,
              'upload_timeout_hours': 24,
              'heartbeat_online_seconds': 90,
            },
          }, 200);
        }),
      );
      final info = await client.serverInfo();
      expect(info.limits.defaultChunkSize, 4194304);
      expect(info.features.websocket, isFalse);
      expect(info.isCompatibleWith('1.0'), isTrue);
      expect(info.isCompatibleWith('1.3'), isTrue);
      expect(info.isCompatibleWith('2.0'), isFalse);
      expect(info.isCompatibleWith('0.9'), isFalse);
    });
  });

  group('绑定与设备', () {
    test('bind 成功后自动注入 token，后续请求带 Authorization', () async {
      final seenAuth = <String?>[];
      final client = RelayDropClient(
        baseUri: Uri.parse('https://nas'),
        httpClient: MockClient((request) async {
          seenAuth.add(request.headers['authorization']);
          if (request.url.path.endsWith('/auth/bind')) {
            final body = jsonDecode(request.body) as Map;
            expect(body['username'], 'lin');
            expect((body['device'] as Map)['platform'], 'android');
            return jsonResponse({
              'device_id': 'dev-1',
              'device_token': 'token-abc',
              'device': {
                'id': 'dev-1',
                'name': 'REDMI K80 Ultra',
                'platform': 'android',
                'app_version': '0.1.0',
                'online': true,
                'last_seen_at': '2026-12-25T04:00:00Z',
                'created_at': '2026-12-25T04:00:00Z',
                'is_self': true,
              },
            }, 201);
          }
          return jsonResponse({
            'items': [
              {
                'id': 'dev-1',
                'name': 'REDMI K80 Ultra',
                'platform': 'android',
                'online': true,
                'is_self': true,
              },
              {
                'id': 'dev-2',
                'name': '天选6 Pro',
                'platform': 'linux',
                'online': false,
                'is_self': false,
              },
              {
                'id': 'dev-3',
                'name': '未知设备',
                'platform': 'plan9',
                'online': false,
                'is_self': false,
              },
            ],
          }, 200);
        }),
      );
      final bound = await client.bind(
        username: 'lin',
        password: 'secret',
        deviceName: 'REDMI K80 Ultra',
        platform: DevicePlatform.android,
        appVersion: '0.1.0',
      );
      expect(bound.deviceToken, 'token-abc');
      expect(client.hasDeviceToken, isTrue);

      final devices = await client.listDevices();
      expect(devices, hasLength(3));
      expect(devices[1].name, '天选6 Pro');
      expect(devices[2].platform, DevicePlatform.unknown);
      expect(seenAuth, [null, 'Bearer token-abc']);
    });

    test('心跳返回 inbox_pending_count', () async {
      final client = RelayDropClient(
        baseUri: Uri.parse('https://nas'),
        deviceToken: 't',
        httpClient: MockClient((request) async {
          expect(request.url.path, '/api/v1/devices/me/heartbeat');
          return jsonResponse({
            'server_time': '2026-12-25T04:00:30Z',
            'inbox_pending_count': 2,
          }, 200);
        }),
      );
      final heartbeat = await client.heartbeat();
      expect(heartbeat.inboxPendingCount, 2);
      expect(heartbeat.serverTime, DateTime.utc(2026, 12, 25, 4, 0, 30));
    });

    test('解绑本机 204 后清除 token', () async {
      final client = RelayDropClient(
        baseUri: Uri.parse('https://nas'),
        deviceToken: 't',
        httpClient: MockClient((request) async => http.Response('', 204)),
      );
      await client.unbindSelf();
      expect(client.hasDeviceToken, isFalse);
    });
  });

  group('错误映射', () {
    RelayDropClient failingClient(
      int status,
      Object body, {
      Map<String, String>? headers,
    }) =>
        RelayDropClient(
          baseUri: Uri.parse('https://nas'),
          deviceToken: 't',
          httpClient: MockClient(
            (request) async => jsonResponse(body, status, headers: headers),
          ),
        );

    test('quota_exceeded 507', () async {
      final client = failingClient(507, {
        'error': {
          'code': 'quota_exceeded',
          'message': 'storage quota exceeded',
        },
      });
      await expectLater(
        client.createTransfer(recipientDeviceId: 'dev-2', files: const []),
        throwsA(
          isA<RelayDropApiException>()
              .having((e) => e.code, 'code', RelayDropErrorCode.quotaExceeded)
              .having((e) => e.statusCode, 'statusCode', 507),
        ),
      );
    });

    test('cannot_send_to_self 422', () async {
      final client = failingClient(422, {
        'error': {'code': 'cannot_send_to_self', 'message': 'same device'},
      });
      await expectLater(
        client.createTransfer(recipientDeviceId: 'dev-1', files: const []),
        throwsA(
          isA<RelayDropApiException>().having(
            (e) => e.code,
            'code',
            RelayDropErrorCode.cannotSendToSelf,
          ),
        ),
      );
    });

    test('跨账号访问 404 transfer_not_found', () async {
      final client = failingClient(404, {
        'error': {'code': 'transfer_not_found', 'message': 'not found'},
      });
      await expectLater(
        client.getTransfer('whatever'),
        throwsA(
          isA<RelayDropApiException>().having(
            (e) => e.code,
            'code',
            RelayDropErrorCode.transferNotFound,
          ),
        ),
      );
    });

    test('incomplete_upload 带 details.missing', () async {
      final client = failingClient(409, {
        'error': {
          'code': 'incomplete_upload',
          'message': 'some chunks are missing',
          'details': {
            'missing': [
              {'file_id': 'file-1', 'missing_chunks': 1},
            ],
          },
        },
      });
      try {
        await client.completeTransfer('tid');
        fail('should throw');
      } on RelayDropApiException catch (e) {
        expect(e.code, RelayDropErrorCode.incompleteUpload);
        final missing = MissingChunks.fromDetails(e.details);
        expect(missing.single.fileId, 'file-1');
        expect(missing.single.missingChunks, 1);
      }
    });

    test('429 解析 Retry-After 且可重试', () async {
      final client = failingClient(
        429,
        {
          'error': {'code': 'rate_limited', 'message': 'slow down'},
        },
        headers: {'retry-after': '17'},
      );
      try {
        await client.bind(
          username: 'lin',
          password: 'x',
          deviceName: 'd',
          platform: DevicePlatform.linux,
        );
        fail('should throw');
      } on RelayDropApiException catch (e) {
        expect(e.retryAfter, const Duration(seconds: 17));
        expect(e.isRetryable, isTrue);
      }
    });

    test('未知 code 降级 unknown 并保留 rawCode', () async {
      final client = failingClient(400, {
        'error': {'code': 'some_future_error', 'message': '???'},
      });
      try {
        await client.listDevices();
        fail('should throw');
      } on RelayDropApiException catch (e) {
        expect(e.code, RelayDropErrorCode.unknown);
        expect(e.rawCode, 'some_future_error');
      }
    });

    test('网络错误映射为传输层异常', () async {
      final client = RelayDropClient(
        baseUri: Uri.parse('https://nas'),
        httpClient: MockClient(
          (request) async => throw http.ClientException('conn refused'),
        ),
      );
      await expectLater(
        client.serverInfo(),
        throwsA(isA<RelayDropTransportException>()),
      );
    });

    test('成功响应不是 JSON 对象映射为传输层异常', () async {
      final client = RelayDropClient(
        baseUri: Uri.parse('https://nas'),
        httpClient: MockClient((request) async => http.Response('<html>', 200)),
      );
      await expectLater(
        client.serverInfo(),
        throwsA(isA<RelayDropTransportException>()),
      );
    });
  });

  group('传输查询与分页', () {
    test('getTransfer 解析完整对象', () async {
      final client = RelayDropClient(
        baseUri: Uri.parse('https://nas'),
        deviceToken: 't',
        httpClient: MockClient(
          (request) async => jsonResponse(transferJson(), 200),
        ),
      );
      final transfer = await client.getTransfer('b2c3d4e5');
      expect(transfer.status, TransferStatus.ready);
      expect(transfer.files.single.chunkCount, 3);
      expect(transfer.expiresAt, DateTime.utc(2027, 1, 1, 4, 2));
    });

    test('inbox 分页参数与 next_cursor', () async {
      late Uri seenUrl;
      final client = RelayDropClient(
        baseUri: Uri.parse('https://nas'),
        deviceToken: 't',
        httpClient: MockClient((request) async {
          seenUrl = request.url;
          return jsonResponse({
            'items': [transferJson()],
            'next_cursor': 'cursor-2',
          }, 200);
        }),
      );
      final page = await client.inbox(limit: 10, cursor: 'cursor-1');
      expect(seenUrl.queryParameters['limit'], '10');
      expect(seenUrl.queryParameters['cursor'], 'cursor-1');
      expect(page.hasMore, isTrue);
      expect(page.nextCursor, 'cursor-2');
    });

    test('listTransfers 带 role 与 status 过滤', () async {
      late Uri seenUrl;
      final client = RelayDropClient(
        baseUri: Uri.parse('https://nas'),
        deviceToken: 't',
        httpClient: MockClient((request) async {
          seenUrl = request.url;
          return jsonResponse({'items': [], 'next_cursor': null}, 200);
        }),
      );
      await client.listTransfers(
        role: TransferRole.sender,
        status: TransferStatus.uploading,
      );
      expect(seenUrl.queryParameters['role'], 'sender');
      expect(seenUrl.queryParameters['status'], 'uploading');
    });
  });

  group('分块与位图', () {
    test('putChunk 带 X-Chunk-Sha256 头与原始字节', () async {
      late http.BaseRequest seen;
      late List<int> seenBody;
      final client = RelayDropClient(
        baseUri: Uri.parse('https://nas'),
        deviceToken: 't',
        httpClient: MockClient((request) async {
          seen = request;
          seenBody = request.bodyBytes;
          return jsonResponse({
            'file_id': 'file-1',
            'index': 2,
            'received_chunks': 3,
            'chunk_count': 3,
          }, 200);
        }),
      );
      final result = await client.putChunk(
        transferId: 'tid',
        fileId: 'file-1',
        index: 2,
        bytes: [1, 2, 3],
        chunkSha256: 'abc',
      );
      expect(seen.method, 'PUT');
      expect(seen.url.path, '/api/v1/transfers/tid/files/file-1/chunks/2');
      expect(seen.headers['x-chunk-sha256'], 'abc');
      expect(seenBody, [1, 2, 3]);
      expect(result.receivedChunks, 3);
    });

    test('位图 LSB 优先解码（protocol.md §5.4 示例）', () {
      final state = FileChunkState.fromJson({
        'file_id': 'file-1',
        'size': 10485760,
        'chunk_size': 4194304,
        'chunk_count': 3,
        'received_chunks': 2,
        'bitmap': 'Aw==', // 0x03：第 0、1 块已收
      });
      expect(state.hasChunk(0), isTrue);
      expect(state.hasChunk(1), isTrue);
      expect(state.hasChunk(2), isFalse);
      expect(state.missingChunks, [2]);
      expect(state.isComplete, isFalse);
    });

    test('空文件位图为空串', () {
      final state = FileChunkState.fromJson({
        'file_id': 'file-1',
        'size': 0,
        'chunk_size': 4194304,
        'chunk_count': 0,
        'received_chunks': 0,
        'bitmap': '',
      });
      expect(state.isComplete, isTrue);
      expect(state.missingChunks, isEmpty);
    });
  });

  group('下载', () {
    test('Range 请求头与 206 Content-Range 解析', () async {
      late http.BaseRequest seen;
      final client = RelayDropClient(
        baseUri: Uri.parse('https://nas'),
        deviceToken: 't',
        httpClient: MockClient((request) async {
          seen = request;
          return http.Response.bytes(
            [9, 8, 7],
            206,
            headers: {
              'content-range': 'bytes 5-7/8',
              'etag': '"deadbeef"',
              'accept-ranges': 'bytes',
            },
          );
        }),
      );
      final response = await client.downloadFile(
        transferId: 'tid',
        fileId: 'file-1',
        rangeStart: 5,
        ifRangeEtag: '"deadbeef"',
      );
      expect(seen.headers['range'], 'bytes=5-');
      expect(seen.headers['if-range'], '"deadbeef"');
      expect(response.isPartial, isTrue);
      expect(response.contentRange?.start, 5);
      expect(response.contentRange?.end, 7);
      expect(response.contentRange?.totalSize, 8);
      expect(await response.body.expand((e) => e).toList(), [9, 8, 7]);
    });

    test('416 映射为 range_not_satisfiable 异常', () async {
      final client = RelayDropClient(
        baseUri: Uri.parse('https://nas'),
        deviceToken: 't',
        httpClient: MockClient(
          (request) async => jsonResponse(
            {
              'error': {
                'code': 'range_not_satisfiable',
                'message': 'out of range',
              },
            },
            416,
            headers: {'content-range': 'bytes */8'},
          ),
        ),
      );
      await expectLater(
        client.downloadFile(transferId: 'tid', fileId: 'f', rangeStart: 99),
        throwsA(
          isA<RelayDropApiException>().having(
            (e) => e.code,
            'code',
            RelayDropErrorCode.rangeNotSatisfiable,
          ),
        ),
      );
    });
  });

  group('传输错误自动重试（真机间歇性连不上修复）', () {
    test('GET 第一次连接失败自动重试一次成功', () async {
      var calls = 0;
      final client = RelayDropClient(
        baseUri: Uri.parse('http://100.86.235.72:8080'),
        deviceToken: 't',
        httpClient: MockClient((request) async {
          calls++;
          if (calls == 1) {
            throw http.ClientException('connection reset', request.url);
          }
          return jsonResponse({'items': []}, 200);
        }),
      );
      expect(await client.listDevices(), isEmpty);
      expect(calls, 2);
    });

    test('GET 三次都失败才抛传输异常（拨号窗口持续数秒）', () async {
      var calls = 0;
      final client = RelayDropClient(
        baseUri: Uri.parse('http://100.86.235.72:8080'),
        deviceToken: 't',
        httpClient: MockClient((request) async {
          calls++;
          throw http.ClientException('connection reset', request.url);
        }),
      );
      await expectLater(
        client.listDevices(),
        throwsA(isA<RelayDropTransportException>()),
      );
      expect(calls, 3);
    });

    test('GET 前两次拨号失败、第三次成功', () async {
      var calls = 0;
      final client = RelayDropClient(
        baseUri: Uri.parse('http://100.86.235.72:8080'),
        deviceToken: 't',
        httpClient: MockClient((request) async {
          calls++;
          if (calls < 3) {
            throw http.ClientException('connection reset', request.url);
          }
          return jsonResponse({'items': []}, 200);
        }),
      );
      expect(await client.listDevices(), isEmpty);
      expect(calls, 3);
    });

    test('putChunk 幂等：连接被重置后自动重试成功', () async {
      var calls = 0;
      final client = RelayDropClient(
        baseUri: Uri.parse('http://100.86.235.72:8080'),
        deviceToken: 't',
        httpClient: MockClient((request) async {
          calls++;
          expect(request.method, 'PUT');
          if (calls < 3) {
            throw http.ClientException('connection reset', request.url);
          }
          return jsonResponse({
            'file_id': 'f1',
            'index': 0,
            'received_chunks': 1,
            'chunk_count': 1,
          }, 200);
        }),
      );
      final result = await client.putChunk(
        transferId: 't1',
        fileId: 'f1',
        index: 0,
        bytes: [1, 2, 3],
        chunkSha256: 'abc',
      );
      expect(result.receivedChunks, 1);
      expect(calls, 3);
    });

    test('第一次成功、第二次复用死连接被重置：自动换新连接成功', () async {
      // 真机场景：刚打开 App 第一次发送成功，第二次复用已被
      // FlClash/tsnet 关闭的 keep-alive 连接被重置。
      var calls = 0;
      final client = RelayDropClient(
        baseUri: Uri.parse('http://100.86.235.72:8080'),
        deviceToken: 't',
        httpClient: MockClient((request) async {
          calls++;
          if (calls == 2) {
            throw http.ClientException('connection reset by peer', request.url);
          }
          return jsonResponse({'items': []}, 200);
        }),
      );
      expect(await client.listDevices(), isEmpty); // 第一次成功
      expect(await client.listDevices(), isEmpty); // 第二次重置后重试成功
      expect(calls, 3);
    });

    test('createTransfer 带幂等键时重试且键不变', () async {
      var calls = 0;
      final keys = <String?>[];
      final client = RelayDropClient(
        baseUri: Uri.parse('http://100.86.235.72:8080'),
        deviceToken: 't',
        httpClient: MockClient((request) async {
          calls++;
          keys.add(request.headers['idempotency-key']);
          if (calls == 1) {
            throw http.ClientException('connection reset', request.url);
          }
          return jsonResponse(transferJson(status: 'uploading'), 201);
        }),
      );
      final transfer = await client.createTransfer(
        recipientDeviceId: 'dev-2',
        files: const [
          CreateTransferFile(
            name: 'a.txt',
            size: 3,
            sha256:
                'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
          ),
        ],
        idempotencyKey: 'test-key-1',
      );
      expect(transfer.status, TransferStatus.uploading);
      expect(keys, ['test-key-1', 'test-key-1']);
    });

    test('createTransfer 无幂等键不重试，bind 不重试', () async {
      var createCalls = 0;
      final client = RelayDropClient(
        baseUri: Uri.parse('http://100.86.235.72:8080'),
        deviceToken: 't',
        httpClient: MockClient((request) async {
          createCalls++;
          throw http.ClientException('connection reset', request.url);
        }),
      );
      await expectLater(
        client.createTransfer(recipientDeviceId: 'dev-2', files: const []),
        throwsA(isA<RelayDropTransportException>()),
      );
      expect(createCalls, 1);

      var bindCalls = 0;
      final bindClient = RelayDropClient(
        baseUri: Uri.parse('http://100.86.235.72:8080'),
        httpClient: MockClient((request) async {
          bindCalls++;
          throw http.ClientException('connection reset', request.url);
        }),
      );
      await expectLater(
        bindClient.bind(
          username: 'lin',
          password: 'password123',
          deviceName: 'pc',
          platform: DevicePlatform.linux,
        ),
        throwsA(isA<RelayDropTransportException>()),
      );
      expect(bindCalls, 1);
    });
  });
}
