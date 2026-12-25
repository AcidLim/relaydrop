# core_protocol

与 `docs/protocol.md` 一一对应的 API 模型、HTTP 客户端与错误码。
纯 Dart，不依赖 Flutter。

## 内容

- 模型：`Device`、`Transfer`、`TransferFile`、`ServerInfo`（含
  `isCompatibleWith` 版本协商）、`BindResult`、`HeartbeatResult`、
  `FileChunkState`（块位图，LSB 优先）、`Page<T>` 游标分页。
  解析忽略未知字段（协议 §1.1 向前兼容）。
- 客户端：`RelayDropClient` 覆盖协议全部接口（server-info、bind、
  devices、heartbeat、unbind、transfers CRUD 与状态动作、分块 PUT、
  位图查询、Range 下载）。可注入 `http.Client` 做测试；
  `baseUri` 传服务器根地址即可，自动补 `/api/v1`。
- 错误：业务错误统一抛 `RelayDropApiException`（`code` 枚举 +
  `rawCode` + `details` + `retryAfter`），按 code 分支、勿解析 message；
  连不上/超时/响应不合协议抛 `RelayDropTransportException`。
  本包不做重试（重试策略在 core_transfer）。

## 依赖

`http`（官方包）：需可注入的客户端与流式请求/响应体；
标准库 `dart:io` HttpClient 不满足这两点。
