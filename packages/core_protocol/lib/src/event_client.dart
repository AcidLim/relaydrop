/// WebSocket 事件订阅客户端：自动重连（指数退避+抖动）、
/// 重连/丢帧后触发 REST 对账、断线期间轮询兜底。
///
/// 传输层注入（[EventConnectionFactory]）：core_protocol 是纯 Dart
/// 平台无关包，不 import dart:io。组装层（client）用 dart:io 的
/// WebSocket.connect 提供带 Authorization 头的连接——通用
/// web_socket_channel 的 connect 无法设置请求头，而本协议鉴权
/// 走 Authorization 头（不走 query，避免 token 进日志），
/// 故不引入该依赖，传输适配只有几十行，放在 client/lib。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'events.dart';

/// 一条已建立的事件连接（传输层适配接口）。
abstract interface class EventConnection {
  /// 服务端文本帧流；连接断开时流结束或抛错。
  Stream<String> get messages;

  /// 发送一帧文本（应用层 ping 用）。
  void send(String frame);

  /// 关闭连接。
  Future<void> close();
}

/// 建立一条事件连接。抛错表示连接失败（网络/鉴权/超限等），
/// 订阅客户端据此退避重试；鉴权失效的识别由组装层通过
/// REST 心跳完成（401 跳绑定页），此处不区分错误类型。
typedef EventConnectionFactory = Future<EventConnection> Function();

/// 对账触发原因。组装层收到后用 REST 全量刷新
/// 收件箱与设备列表（事件只做提示，不做唯一数据源）。
enum ReconcileReason {
  /// 首次连接成功（hello 到达）。
  connected,

  /// 断线后重连成功（hello 到达）：断线期间的事件已错过。
  reconnected,

  /// 事件序号跳跃：中间有事件丢失。
  sequenceGap,
}

/// 订阅连接状态。
enum EventConnectionState {
  disconnected,
  connecting,
  connected,

  /// 已主动停止，不再重连。
  closed,
}

/// 事件订阅客户端。
///
/// 生命周期：[start] 后自动连接与重连，直到 [stop]。
/// 回调约定：
/// - [onEvent]：每帧业务事件（hello/pong 不回调，hello 转对账）；
/// - [onReconcile]：连接建立/重连/丢帧时回调，组装层做 REST 对账；
/// - [onPoll]：断线期间每 [pollInterval] 回调一次做轮询兜底
///   （组装层已有心跳轮询时可不传，避免双重轮询）。
class RelayDropEventClient {
  RelayDropEventClient({
    required EventConnectionFactory connect,
    required void Function(RelayDropEvent event) onEvent,
    required FutureOr<void> Function(ReconcileReason reason) onReconcile,
    FutureOr<void> Function()? onPoll,
    this.pollInterval = const Duration(seconds: 30),
    this.initialBackoff = const Duration(seconds: 1),
    this.maxBackoff = const Duration(seconds: 30),
    this.backoffMultiplier = 2.0,
    this.jitterFactor = 0.2,
    this.appPingInterval,
    Random? random,
    Future<void> Function(Duration duration)? sleeper,
  }) : _connect = connect,
       _onEvent = onEvent,
       _onReconcile = onReconcile,
       _onPoll = onPoll,
       _random = random ?? Random(),
       _sleeper = sleeper ?? Future.delayed;

  /// 断线轮询间隔（[onPoll] 非 null 时生效）。
  final Duration pollInterval;

  /// 重连退避：initial → ×multiplier → … → max，另加 ±jitterFactor 抖动。
  final Duration initialBackoff;
  final Duration maxBackoff;
  final double backoffMultiplier;
  final double jitterFactor;

  /// 应用层 ping 间隔；null 表示不发（传输层原生 ping/pong 已保活，
  /// 如 dart:io WebSocket.pingInterval）。服务端两种都支持。
  final Duration? appPingInterval;

  final EventConnectionFactory _connect;
  final void Function(RelayDropEvent event) _onEvent;
  final FutureOr<void> Function(ReconcileReason reason) _onReconcile;
  final FutureOr<void> Function()? _onPoll;
  final Random _random;
  final Future<void> Function(Duration duration) _sleeper;

  final _states = StreamController<EventConnectionState>.broadcast();
  EventConnectionState _state = EventConnectionState.disconnected;
  bool _started = false;
  bool _everConnected = false;
  int? _lastSeq;
  EventConnection? _connection;
  StreamSubscription<String>? _subscription;
  Timer? _pollTimer;
  Timer? _pingTimer;
  Completer<void>? _wake;
  Future<void>? _loopFuture;

  EventConnectionState get state => _state;
  Stream<EventConnectionState> get states => _states.stream;
  bool get isConnected => _state == EventConnectionState.connected;

  /// 开始订阅（幂等）。连接在后台进行，状态变化见 [states]。
  void start() {
    if (_started) return;
    _started = true;
    _loopFuture = _run();
  }

  /// 停止订阅并关闭连接（幂等）。停止后不再重连、不再轮询。
  Future<void> stop() async {
    if (!_started && _state == EventConnectionState.closed) return;
    _started = false;
    _setState(EventConnectionState.closed);
    _pollTimer?.cancel();
    _pollTimer = null;
    _pingTimer?.cancel();
    _pingTimer = null;
    _wake?.complete();
    await _subscription?.cancel();
    _subscription = null;
    final connection = _connection;
    _connection = null;
    await connection?.close();
    // 不等 _loopFuture：退避睡眠可能被注入的 sleeper 挂住，
    // 循环醒来后见 _started=false 自行退出。
    unawaited(_loopFuture?.catchError((_) {}));
    _loopFuture = null;
  }

  /// 立即重试连接（打断退避等待），如网络恢复/应用回前台时调用。
  void reconnectNow() {
    if (!_started || isConnected) return;
    _wake?.complete();
  }

  void _setState(EventConnectionState next) {
    if (_state == next) return;
    _state = next;
    if (!_states.isClosed) _states.add(next);
  }

  Future<void> _run() async {
    var backoff = initialBackoff;
    while (_started) {
      _setState(EventConnectionState.connecting);
      EventConnection connection;
      try {
        connection = await _connect();
      } catch (_) {
        // 连接失败（服务器不可达/超限/鉴权）：退避后重试，
        // 期间轮询兜底保证功能不缺失。
        if (!_started) break;
        _setState(EventConnectionState.disconnected);
        _startPolling();
        await _sleep(backoff);
        backoff = _nextBackoff(backoff);
        continue;
      }
      if (!_started) {
        await connection.close();
        break;
      }
      _connection = connection;
      _stopPolling();
      backoff = initialBackoff;
      _setState(EventConnectionState.connected);
      final disconnected = Completer<void>();
      _subscription = connection.messages.listen(
        _handleFrame,
        onError: (_) {
          if (!disconnected.isCompleted) disconnected.complete();
        },
        onDone: () {
          if (!disconnected.isCompleted) disconnected.complete();
        },
      );
      _startAppPing(connection);
      await disconnected.future;
      _pingTimer?.cancel();
      _pingTimer = null;
      await _subscription?.cancel();
      _subscription = null;
      if (identical(_connection, connection)) _connection = null;
      await connection.close().catchError((_) {});
      if (!_started) break;
      _setState(EventConnectionState.disconnected);
      _startPolling();
      await _sleep(backoff);
      backoff = _nextBackoff(backoff);
    }
    _stopPolling();
    if (_state != EventConnectionState.closed) {
      _setState(EventConnectionState.disconnected);
    }
  }

  void _handleFrame(String frame) {
    final event = RelayDropEvent.tryParse(frame);
    if (event == null) return;
    switch (event.type) {
      case RelayDropEventType.hello:
        _lastSeq = event.seq;
        final reason = _everConnected
            ? ReconcileReason.reconnected
            : ReconcileReason.connected;
        _everConnected = true;
        unawaited(Future.sync(() => _onReconcile(reason)));
      case RelayDropEventType.pong:
        break; // 保活回复，无业务含义
      default:
        final last = _lastSeq;
        if (last != null && event.seq > last + 1) {
          unawaited(
            Future.sync(() => _onReconcile(ReconcileReason.sequenceGap)),
          );
        }
        if (last == null || event.seq > last) _lastSeq = event.seq;
        _onEvent(event);
    }
  }

  Duration _nextBackoff(Duration current) {
    final next = current * backoffMultiplier;
    return next > maxBackoff ? maxBackoff : next;
  }

  Future<void> _sleep(Duration base) async {
    if (!_started) return;
    final jitter = 1 + (_random.nextDouble() * 2 - 1) * jitterFactor;
    final duration = base * jitter;
    final wake = Completer<void>();
    _wake = wake;
    await Future.any([_sleeper(duration), wake.future]);
    if (identical(_wake, wake)) _wake = null;
  }

  void _startPolling() {
    if (_onPoll == null || _pollTimer != null) return;
    _pollTimer = Timer.periodic(pollInterval, (_) {
      if (_started && !isConnected) {
        unawaited(Future.sync(_onPoll));
      }
    });
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  void _startAppPing(EventConnection connection) {
    final interval = appPingInterval;
    if (interval == null) return;
    _pingTimer = Timer.periodic(interval, (_) {
      try {
        connection.send(jsonEncode({'event': 'ping'}));
      } catch (_) {
        // 发送失败说明连接已坏，消息流结束会触发重连。
      }
    });
  }
}
