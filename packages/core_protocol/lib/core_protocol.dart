/// core_protocol：与 docs/protocol.md 一一对应的 API 模型、HTTP 客户端
/// 与错误码。纯 Dart，禁止 import Flutter（AGENT.md 客户端分层硬性规则）。
library;

export 'src/client.dart';
export 'src/event_client.dart';
export 'src/events.dart';
export 'src/errors.dart';
export 'src/models.dart';
