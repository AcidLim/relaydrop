/// T10 事件模型与订阅客户端测试：解析、退避重连、对账、轮询兜底。
library;

import 'dart:async';
import 'dart:convert';

import 'package:core_protocol/core_protocol.dart';
import 'package:test/test.dart';

String frame(Map<String, Object?> json) => jsonEncode(json);

final class FakeConnection implements EventConnection {
  final controller = StreamController<String>();
  final sent = <String>[];
  bool closed = false;

  @override
  Stream<String> get messages => controller.stream;

  @override
  void send(String frame) => sent.add(frame);

  @override
  Future<void> close() async {
    closed = true;
    if (!controller.isClosed) await controller.close();
  }

  void push(Map<String, Object?> json) => controller.add(frame(json));
  Future<void> drop() => controller.close();
}

void main() {
  group('RelayDropEvent 解析', () {
    test('transfer.ready 完整字段', () {
      final event = RelayDropEvent.tryParse(
        frame({
          'event': 'transfer.ready',
          'seq': 42,
          'ts': '2026-12-25T04:00:00Z',
          'transfer_id': 't1',
          'status': 'ready',
          'sender_device_id': 'phone',
          'recipient_device_id': 'pc',
        }),
      )!;
      expect(event.type, RelayDropEventType.transferReady);
      expect(event.seq, 42);
      expect(event.transferId, 't1');
      expect(event.status, TransferStatus.ready);
      expect(event.senderDeviceId, 'phone');
      expect(event.recipientDeviceId, 'pc');
      expect(event.timestamp, DateTime.utc(2026, 12, 25, 4));
    });

    test('未知事件类型保留 rawType 不报错', () {
      final event = RelayDropEvent.tryParse(
        frame({'event': 'future.thing', 'seq': 1}),
      )!;
      expect(event.type, RelayDropEventType.unknown);
      expect(event.rawType, 'future.thing');
    });

    test('坏帧返回 null', () {
      expect(RelayDropEvent.tryParse('not json'), isNull);
      expect(RelayDropEvent.tryParse('[1,2]'), isNull);
    });

    test('webSocketUri 由 baseUri 推导', () {
      final client = RelayDropClient(
        baseUri: Uri.parse('https://example.com/relaydrop/'),
        deviceToken: 'tok',
      );
      expect(
        client.webSocketUri.toString(),
        'wss://example.com/relaydrop/api/v1/ws',
      );
      expect(client.webSocketHeaders['Authorization'], 'Bearer tok');
      client.close();
    });
  });

  group('RelayDropEventClient', () {
    test('hello 触发首次对账，事件回调，序号跳跃触发对账', () async {
      final connection = FakeConnection();
      final events = <RelayDropEvent>[];
      final reconciles = <ReconcileReason>[];
      final client = RelayDropEventClient(
        connect: () async => connection,
        onEvent: events.add,
        onReconcile: reconciles.add,
      );
      client.start();
      await pumpEventQueue();
      expect(client.state, EventConnectionState.connected);

      connection.push({'event': 'hello', 'seq': 10, 'device_id': 'pc'});
      connection.push({
        'event': 'transfer.ready',
        'seq': 11,
        'transfer_id': 't1',
        'status': 'ready',
      });
      connection.push({'event': 'pong', 'seq': 11});
      await pumpEventQueue();
      expect(reconciles, [ReconcileReason.connected]);
      expect(events.map((e) => e.type), [RelayDropEventType.transferReady]);

      // seq 12 丢失，直接来 13 → 对账。
      connection.push({
        'event': 'device.online',
        'seq': 13,
        'device_id': 'phone',
      });
      await pumpEventQueue();
      expect(reconciles, [
        ReconcileReason.connected,
        ReconcileReason.sequenceGap,
      ]);
      expect(events.length, 2);
      await client.stop();
      expect(client.state, EventConnectionState.closed);
    });

    test('断线后退避重连，重连 hello 触发对账', () async {
      final connections = <FakeConnection>[];
      final sleeps = <Duration>[];
      final reconciles = <ReconcileReason>[];
      final client = RelayDropEventClient(
        connect: () async {
          final c = FakeConnection();
          connections.add(c);
          return c;
        },
        onEvent: (_) {},
        onReconcile: reconciles.add,
        jitterFactor: 0,
        sleeper: (d) async => sleeps.add(d),
      );
      client.start();
      await pumpEventQueue();
      connections[0].push({'event': 'hello', 'seq': 1});
      await pumpEventQueue();
      expect(reconciles, [ReconcileReason.connected]);

      await connections[0].drop();
      await pumpEventQueue();
      expect(connections.length, 2, reason: '应自动重连');
      expect(sleeps, [const Duration(seconds: 1)]);
      connections[1].push({'event': 'hello', 'seq': 5});
      await pumpEventQueue();
      expect(reconciles, [
        ReconcileReason.connected,
        ReconcileReason.reconnected,
      ]);
      await client.stop();
    });

    test('连接持续失败时指数退避并封顶，stop 后不再重试', () async {
      final sleeps = <Duration>[];
      var attempts = 0;
      late RelayDropEventClient client;
      client = RelayDropEventClient(
        connect: () async {
          attempts++;
          if (attempts >= 5) unawaited(client.stop());
          throw StateError('unreachable');
        },
        onEvent: (_) {},
        onReconcile: (_) {},
        initialBackoff: const Duration(seconds: 1),
        maxBackoff: const Duration(seconds: 4),
        jitterFactor: 0,
        sleeper: (d) async => sleeps.add(d),
      );
      client.start();
      await pumpEventQueue();
      expect(attempts, 5);
      expect(sleeps, [
        const Duration(seconds: 1),
        const Duration(seconds: 2),
        const Duration(seconds: 4),
        const Duration(seconds: 4),
      ]);
      expect(client.state, EventConnectionState.closed);
    });

    test('断线期间轮询兜底，连上后停止轮询', () async {
      var polls = 0;
      var failConnect = true;
      final connection = FakeConnection();
      final client = RelayDropEventClient(
        connect: () async {
          if (failConnect) throw StateError('down');
          return connection;
        },
        onEvent: (_) {},
        onReconcile: (_) {},
        onPoll: () => polls++,
        pollInterval: const Duration(milliseconds: 20),
        jitterFactor: 0,
        // 退避睡眠挂住，靠 reconnectNow 打断。
        sleeper: (_) => Completer<void>().future,
      );
      client.start();
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(polls, greaterThanOrEqualTo(2));
      expect(client.isConnected, isFalse);

      failConnect = false;
      client.reconnectNow();
      await pumpEventQueue();
      expect(client.isConnected, isTrue);
      final pollsAtConnect = polls;
      await Future<void>.delayed(const Duration(milliseconds: 70));
      expect(polls, pollsAtConnect, reason: '连上后不应再轮询');
      await client.stop();
    });

    test('应用层 ping 按间隔发送', () async {
      final connection = FakeConnection();
      final client = RelayDropEventClient(
        connect: () async => connection,
        onEvent: (_) {},
        onReconcile: (_) {},
        appPingInterval: const Duration(milliseconds: 20),
      );
      client.start();
      await Future<void>.delayed(const Duration(milliseconds: 75));
      expect(connection.sent, isNotEmpty);
      expect(jsonDecode(connection.sent.first), {'event': 'ping'});
      await client.stop();
    });
  });
}
