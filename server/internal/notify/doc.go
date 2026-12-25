// Package notify 是推送抽象与 WebSocket 实现（T10）。
//
// Hub 管理连接并按账号/设备定向推送事件（见 event.go 的事件协议）；
// websocket.go 是标准库实现的 RFC 6455 服务端子集；
// observe.go 从传输状态变更的 HTTP 成功响应生成事件，
// 不侵入 transfers 业务逻辑。推送只作提示，权威状态以 REST 为准；
// 后续可在此接口后接 UnifiedPush/FCM（AGENT.md 预留）。
package notify
