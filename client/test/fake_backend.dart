/// 内存版假服务端：按 docs/protocol.md 实现客户端用到的接口，
/// 供 service/widget 测试注入（http.Client 层），不走真网络。
/// 真服务端闭环另见 real_server_test.dart（需本地 Go 服务端）。
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

final class _Device {
  _Device({
    required this.id,
    required this.username,
    required this.name,
    required this.platform,
    required this.token,
    this.online = true,
  });

  final String id;
  final String username;
  final String name;
  final String platform;
  final String token;
  bool online;
  bool revoked = false;
  final DateTime createdAt = DateTime.now().toUtc();
  DateTime lastSeenAt = DateTime.now().toUtc();
}

final class _File {
  _File({
    required this.id,
    required this.name,
    required this.size,
    required this.sha256,
    this.mime,
  });

  final String id;
  final String name;
  final int size;
  final String sha256;
  final String? mime;
  final Map<int, List<int>> chunks = {};
  List<int>? content; // 种子传输直接给内容
}

final class _Transfer {
  _Transfer({
    required this.id,
    required this.senderId,
    required this.senderName,
    required this.recipientId,
    required this.files,
    this.message,
    this.status = 'uploading',
  });

  final String id;
  final String senderId;
  final String senderName;
  final String recipientId;
  final List<_File> files;
  final String? message;
  String status;
  final DateTime createdAt = DateTime.now().toUtc();
  DateTime? readyAt;
  DateTime get expiresAt => createdAt.add(const Duration(days: 7));
  int get totalSize => files.fold(0, (sum, f) => sum + f.size);
}

final class FakeRelayDropBackend extends http.BaseClient {
  FakeRelayDropBackend({
    this.chunkSize = 1024,
    this.storageQuota = 10 * 1024 * 1024,
  });

  final int chunkSize;
  final int storageQuota;

  final Map<String, String> users = {'lin': 'correct-password'};
  final Map<String, _Device> _devices = {};
  final Map<String, _Transfer> _transfers = {};
  int _counter = 0;

  /// true 时所有请求抛 ClientException（模拟连不上服务器）。
  bool offline = false;

  /// true 时分块 PUT 抛 ClientException（模拟上传中途断网）。
  bool failChunkPuts = false;

  int chunkPutCount = 0;

  String _nextId() =>
      '00000000-0000-4000-8000-${(++_counter).toString().padLeft(12, '0')}';

  /// 预置一台同账号设备（返回 deviceId），token 为 `token-<id>`。
  String seedDevice({
    String name = '天选6 Pro',
    String platform = 'linux',
    bool online = true,
    String username = 'lin',
  }) {
    final id = _nextId();
    _devices[id] = _Device(
      id: id,
      username: username,
      name: name,
      platform: platform,
      token: 'token-$id',
      online: online,
    );
    return id;
  }

  String tokenOf(String deviceId) => _devices[deviceId]!.token;

  void revokeDevice(String deviceId) => _devices[deviceId]?.revoked = true;

  String? transferStatus(String transferId) => _transfers[transferId]?.status;

  List<String> get transferIds => _transfers.keys.toList();

  /// 预置一笔 ready 传输（收件箱种子）。
  String seedReadyTransfer({
    required String senderId,
    required String recipientId,
    required String fileName,
    required List<int> bytes,
    required String sha256,
    String? message,
  }) {
    final file = _File(
      id: _nextId(),
      name: fileName,
      size: bytes.length,
      sha256: sha256,
    )..content = bytes;
    final transfer = _Transfer(
      id: _nextId(),
      senderId: senderId,
      senderName: _devices[senderId]?.name ?? '发送方',
      recipientId: recipientId,
      files: [file],
      message: message,
      status: 'ready',
    )..readyAt = DateTime.now().toUtc();
    _transfers[transfer.id] = transfer;
    return transfer.id;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (offline) {
      throw http.ClientException('connection refused', request.url);
    }
    final bodyBytes = await request.finalize().toBytes();
    final path = request.url.path;
    final segments = path.split('/').where((s) => s.isNotEmpty).toList();
    // segments: [api, v1, ...]
    final rest = segments.length >= 2 ? segments.sublist(2) : <String>[];
    final method = request.method;

    http.StreamedResponse json(int status, Object? body) {
      final bytes = body == null ? <int>[] : utf8.encode(jsonEncode(body));
      return http.StreamedResponse(
        Stream.value(bytes),
        status,
        headers: {'content-type': 'application/json; charset=utf-8'},
        contentLength: bytes.length,
        request: request,
      );
    }

    http.StreamedResponse error(int status, String code, String message) =>
        json(status, {
          'error': {'code': code, 'message': message},
        });

    Map<String, Object?> decodeBody() {
      if (bodyBytes.isEmpty) return {};
      return (jsonDecode(utf8.decode(bodyBytes)) as Map)
          .cast<String, Object?>();
    }

    // 无需认证：server-info / bind
    if (method == 'GET' && rest.join('/') == 'server-info') {
      return json(200, {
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
          'storage_quota': storageQuota,
          'default_chunk_size': chunkSize,
          'min_chunk_size': 262144,
          'max_chunk_size': 16777216,
          'retention_days': 7,
          'upload_timeout_hours': 24,
          'heartbeat_online_seconds': 90,
        },
      });
    }
    if (method == 'POST' && rest.join('/') == 'auth/bind') {
      final body = decodeBody();
      final username = body['username'] as String? ?? '';
      final password = body['password'] as String? ?? '';
      if (users[username] != password) {
        return error(401, 'invalid_credentials', 'invalid credentials');
      }
      final deviceInfo = (body['device'] as Map).cast<String, Object?>();
      final id = _nextId();
      final device = _Device(
        id: id,
        username: username,
        name: deviceInfo['name'] as String? ?? '设备',
        platform: deviceInfo['platform'] as String? ?? 'unknown',
        token: 'token-$id',
      );
      _devices[id] = device;
      return json(201, {
        'device_id': id,
        'device_token': device.token,
        'device': _deviceJson(device, selfId: id),
      });
    }

    // 认证
    final auth = request.headers['authorization'] ?? '';
    final token = auth.startsWith('Bearer ') ? auth.substring(7) : '';
    _Device? me;
    for (final device in _devices.values) {
      if (device.token == token && !device.revoked) me = device;
    }
    if (me == null) return error(401, 'unauthorized', 'unauthorized');
    me.lastSeenAt = DateTime.now().toUtc();
    me.online = true;

    // 设备
    if (method == 'GET' && rest.join('/') == 'devices') {
      final items = _devices.values
          .where((d) => d.username == me!.username && !d.revoked)
          .map((d) => _deviceJson(d, selfId: me!.id))
          .toList();
      return json(200, {'items': items});
    }
    if (method == 'POST' && rest.join('/') == 'devices/me/heartbeat') {
      final pending = _transfers.values
          .where((t) => t.recipientId == me!.id && t.status == 'ready')
          .length;
      return json(200, {
        'server_time': DateTime.now().toUtc().toIso8601String(),
        'inbox_pending_count': pending,
      });
    }
    if (method == 'DELETE' && rest.length == 2 && rest[0] == 'devices') {
      final targetId = rest[1] == 'me' ? me.id : rest[1];
      final target = _devices[targetId];
      if (target == null || target.username != me.username) {
        return error(404, 'device_not_found', 'device not found');
      }
      target.revoked = true;
      for (final t in _transfers.values) {
        if ((t.senderId == targetId || t.recipientId == targetId) &&
            !['completed', 'rejected', 'expired', 'cancelled'].contains(
              t.status,
            )) {
          t.status = 'cancelled';
        }
      }
      return json(204, null);
    }

    // 传输创建
    if (method == 'POST' && rest.join('/') == 'transfers') {
      final body = decodeBody();
      final recipientId = body['recipient_device_id'] as String? ?? '';
      final recipient = _devices[recipientId];
      if (recipient == null || recipient.username != me.username) {
        return error(404, 'device_not_found', 'device not found');
      }
      if (recipientId == me.id) {
        return error(422, 'cannot_send_to_self', 'cannot send to self');
      }
      if (recipient.revoked) {
        return error(409, 'recipient_unavailable', 'recipient unavailable');
      }
      final files = <_File>[
        for (final raw in (body['files'] as List? ?? []))
          () {
            final f = (raw as Map).cast<String, Object?>();
            return _File(
              id: _nextId(),
              name: f['name'] as String,
              size: (f['size'] as num).toInt(),
              sha256: f['sha256'] as String,
              mime: f['mime'] as String?,
            );
          }(),
      ];
      final total = files.fold(0, (sum, f) => sum + f.size);
      final used = _transfers.values
          .where(
            (t) => ['uploading', 'ready', 'accepted'].contains(t.status),
          )
          .fold(0, (sum, t) => sum + t.totalSize);
      if (used + total > storageQuota) {
        return error(507, 'quota_exceeded', 'storage quota exceeded');
      }
      final transfer = _Transfer(
        id: _nextId(),
        senderId: me.id,
        senderName: me.name,
        recipientId: recipientId,
        files: files,
        message: body['message'] as String?,
      );
      _transfers[transfer.id] = transfer;
      return json(201, _transferJson(transfer));
    }

    // 收件箱 / 发件记录
    if (method == 'GET' && rest.join('/') == 'inbox') {
      final items = _transfers.values
          .where(
            (t) =>
                t.recipientId == me!.id &&
                (t.status == 'ready' || t.status == 'accepted'),
          )
          .map(_transferJson)
          .toList();
      return json(200, {'items': items, 'next_cursor': null});
    }
    if (method == 'GET' && rest.join('/') == 'transfers') {
      final role = request.url.queryParameters['role'];
      final items = _transfers.values
          .where(
            (t) => role == 'sender'
                ? t.senderId == me!.id
                : t.recipientId == me!.id,
          )
          .map(_transferJson)
          .toList()
          .reversed
          .toList();
      return json(200, {'items': items, 'next_cursor': null});
    }

    // 单笔传输及子资源
    if (rest.length >= 2 && rest[0] == 'transfers') {
      final transfer = _transfers[rest[1]];
      if (transfer == null ||
          (transfer.senderId != me.id && transfer.recipientId != me.id)) {
        return error(404, 'transfer_not_found', 'transfer not found');
      }
      if (method == 'GET' && rest.length == 2) {
        return json(200, _transferJson(transfer));
      }
      if (method == 'POST' && rest.length == 3) {
        final action = rest[2];
        switch (action) {
          case 'complete':
            if (transfer.status == 'ready' || transfer.status == 'accepted') {
              return json(200, _transferJson(transfer));
            }
            if (transfer.status != 'uploading') {
              return error(
                409,
                'invalid_state_transition',
                'invalid state',
              );
            }
            for (final file in transfer.files) {
              final expected = _chunkCount(file.size);
              if (file.chunks.length < expected) {
                return json(409, {
                  'error': {
                    'code': 'incomplete_upload',
                    'message': 'some chunks are missing',
                    'details': {
                      'missing': [
                        {
                          'file_id': file.id,
                          'missing_chunks': expected - file.chunks.length,
                        },
                      ],
                    },
                  },
                });
              }
            }
            transfer.status = 'ready';
            transfer.readyAt = DateTime.now().toUtc();
            return json(200, _transferJson(transfer));
          case 'accept':
            if (transfer.recipientId != me.id) {
              return error(404, 'transfer_not_found', 'transfer not found');
            }
            if (transfer.status == 'ready') transfer.status = 'accepted';
            if (transfer.status != 'accepted') {
              return error(409, 'invalid_state_transition', 'invalid state');
            }
            return json(200, _transferJson(transfer));
          case 'reject':
            if (transfer.recipientId != me.id) {
              return error(404, 'transfer_not_found', 'transfer not found');
            }
            if (transfer.status == 'ready') transfer.status = 'rejected';
            if (transfer.status != 'rejected') {
              return error(409, 'invalid_state_transition', 'invalid state');
            }
            return json(200, _transferJson(transfer));
          case 'cancel':
            if (transfer.senderId != me.id) {
              return error(404, 'transfer_not_found', 'transfer not found');
            }
            if (transfer.status == 'uploading' || transfer.status == 'ready') {
              transfer.status = 'cancelled';
            }
            if (transfer.status != 'cancelled') {
              return error(409, 'invalid_state_transition', 'invalid state');
            }
            return json(200, _transferJson(transfer));
          case 'ack':
            if (transfer.recipientId != me.id) {
              return error(404, 'transfer_not_found', 'transfer not found');
            }
            if (transfer.status == 'accepted') transfer.status = 'completed';
            if (transfer.status != 'completed') {
              return error(409, 'invalid_state_transition', 'invalid state');
            }
            return json(200, _transferJson(transfer));
        }
      }
      if (rest.length >= 4 && rest[2] == 'files') {
        final file = transfer.files.where((f) => f.id == rest[3]).firstOrNull;
        if (file == null) {
          return error(404, 'file_not_found', 'file not found');
        }
        if (method == 'GET' && rest.length == 4) {
          final count = _chunkCount(file.size);
          final bitmap = List<int>.filled((count + 7) ~/ 8, 0);
          for (final index in file.chunks.keys) {
            bitmap[index ~/ 8] |= 1 << (index % 8);
          }
          return json(200, {
            'file_id': file.id,
            'size': file.size,
            'chunk_size': chunkSize,
            'chunk_count': count,
            'received_chunks': file.chunks.length,
            'bitmap': count == 0 ? '' : base64.encode(bitmap),
          });
        }
        if (method == 'PUT' && rest.length == 6 && rest[4] == 'chunks') {
          if (failChunkPuts) {
            throw http.ClientException('connection reset', request.url);
          }
          if (transfer.status != 'uploading') {
            return error(409, 'invalid_state_transition', 'invalid state');
          }
          final index = int.parse(rest[5]);
          file.chunks[index] = bodyBytes;
          chunkPutCount++;
          return json(200, {
            'file_id': file.id,
            'index': index,
            'received_chunks': file.chunks.length,
            'chunk_count': _chunkCount(file.size),
          });
        }
        if (method == 'GET' && rest.length == 5 && rest[4] == 'content') {
          if (transfer.status != 'accepted') {
            return error(409, 'invalid_state_transition', 'not accepted');
          }
          final content = file.content ?? _assemble(file);
          final range = request.headers['range'];
          var start = 0;
          var status = 200;
          if (range != null && range.startsWith('bytes=')) {
            start = int.tryParse(range.substring(6).split('-').first) ?? 0;
            if (start > 0) status = 206;
            if (start >= content.length && content.isNotEmpty) {
              return error(416, 'range_not_satisfiable', 'range invalid');
            }
          }
          final slice = content.sublist(start);
          return http.StreamedResponse(
            Stream.value(slice),
            status,
            headers: {
              'content-type': file.mime ?? 'application/octet-stream',
              'accept-ranges': 'bytes',
              'etag': '"${file.sha256}"',
              if (status == 206)
                'content-range':
                    'bytes $start-${content.length - 1}/${content.length}',
            },
            contentLength: slice.length,
            request: request,
          );
        }
      }
    }

    return error(404, 'not_found', 'not found');
  }

  int _chunkCount(int size) =>
      size == 0 ? 0 : (size + chunkSize - 1) ~/ chunkSize;

  List<int> _assemble(_File file) {
    final bytes = <int>[];
    for (var i = 0; i < _chunkCount(file.size); i++) {
      bytes.addAll(file.chunks[i] ?? const []);
    }
    return bytes;
  }

  Map<String, Object?> _deviceJson(_Device device, {required String selfId}) {
    return {
      'id': device.id,
      'name': device.name,
      'platform': device.platform,
      'app_version': '0.1.0',
      'online': device.online,
      'last_seen_at': device.lastSeenAt.toUtc().toIso8601String(),
      'created_at': device.createdAt.toUtc().toIso8601String(),
      'is_self': device.id == selfId,
    };
  }

  Map<String, Object?> _transferJson(_Transfer transfer) {
    return {
      'id': transfer.id,
      'type': 'files',
      'status': transfer.status,
      'sender_device_id': transfer.senderId,
      'sender_name_snapshot': transfer.senderName,
      'recipient_device_id': transfer.recipientId,
      'message': transfer.message,
      'total_size': transfer.totalSize,
      'chunk_size': chunkSize,
      'created_at': transfer.createdAt.toUtc().toIso8601String(),
      'ready_at': transfer.readyAt?.toUtc().toIso8601String(),
      'expires_at': transfer.expiresAt.toUtc().toIso8601String(),
      'finished_at': null,
      'files': [
        for (final file in transfer.files)
          {
            'id': file.id,
            'name': file.name,
            'size': file.size,
            'sha256': file.sha256,
            'mime': file.mime,
            'chunk_count': _chunkCount(file.size),
          },
      ],
    };
  }
}
