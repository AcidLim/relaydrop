/// WebSocket 事件连接的 dart:io 传输适配（T10）。
///
/// core_protocol 的订阅客户端是平台无关的，连接由组装层注入：
/// 这里用 dart:io 的 WebSocket.connect 带 Authorization 头连接
/// （通用 web_socket_channel 无法设请求头，本协议又不走 query
/// 传 token，故不引入新依赖）。Android/Linux 均可用；
/// 将来做 Web 端需另写适配（浏览器无法设 WS 请求头，
/// 届时协议需补充子协议或票据鉴权，见 T10 报告）。
library;

import 'dart:async';
import 'dart:io';

import 'package:core_protocol/core_protocol.dart' as protocol;

final class _IoEventConnection implements protocol.EventConnection {
  _IoEventConnection(this._socket);

  final WebSocket _socket;

  @override
  Stream<String> get messages =>
      _socket.where((data) => data is String).cast<String>();

  @override
  void send(String frame) => _socket.add(frame);

  @override
  Future<void> close() => _socket.close();
}

/// 连接事件通道。原生 ping 每 30 秒一次（服务端 75 秒无帧断开，
/// 且服务端也会主动 ping，dart:io 自动回 pong）。
/// 连接失败（不可达/401/429）抛错，订阅客户端退避重试。
Future<protocol.EventConnection> connectIoEvents(
  Uri uri,
  Map<String, String> headers,
) async {
  final socket = await WebSocket.connect(uri.toString(), headers: headers)
      .timeout(const Duration(seconds: 15));
  socket.pingInterval = const Duration(seconds: 30);
  return _IoEventConnection(socket);
}
