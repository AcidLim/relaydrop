package notify

import "time"

// 事件类型（T10 事件协议，待协调者合并进 docs/protocol.md §11）。
//
// 推送只作提示：载荷只带 ID 与状态，不带文件清单等详情，
// 权威状态永远以 REST 查询为准。客户端收到事件后刷新对应列表，
// 断线重连后全量对账（见 core_protocol 的 RelayDropEventClient）。
const (
	// EventHello 是连接建立后服务端发的第一帧：确认身份、
	// 给出当前序号基线与服务端 ping 间隔。客户端据此触发对账。
	EventHello = "hello"
	// EventPong 是对客户端应用层 {"event":"ping"} 文本帧的回复。
	// 原生 WebSocket ping/pong 控制帧同样支持（服务端周期 ping）。
	EventPong = "pong"
	// EventTransferReady：传输转入 ready，定向推送给收发双方设备。
	EventTransferReady = "transfer.ready"
	// EventTransferUpdated：传输非终态变更（目前为 accepted）。
	EventTransferUpdated = "transfer.updated"
	// EventTransferFinished：传输进入终态
	// （completed/rejected/cancelled/expired，见 Status 字段）。
	EventTransferFinished = "transfer.finished"
	// EventDeviceOnline：同账号某设备的第一条 WS 连接建立。
	// 注意这是 WS 在线，与 REST 的心跳 online 是两个信号；
	// 客户端收到后刷新设备列表，以 REST 的 online 为准展示。
	EventDeviceOnline = "device.online"
	// EventDeviceOffline：同账号某设备的最后一条 WS 连接断开。
	EventDeviceOffline = "device.offline"
	// EventDeviceRevoked：同账号某设备被解绑，其 WS 连接随即被服务端关闭。
	EventDeviceRevoked = "device.revoked"
)

// Event 是一帧推送事件的 JSON 形态。
//
// Seq 是每条连接独立的投递序号：hello 为 0，其后每投递一个
// 事件 +1（pong 携带当前序号、不自增）。不用全局序号的原因是
// 定向推送下发给其他设备的事件会让本连接序号看似跳跃、误报丢帧。
// 客户端发现序号跳跃说明本连接确有帧丢失，应触发 REST 对账；
// 重连后序号从 0 重新计，客户端本就全量对账，不受影响。
type Event struct {
	Type string    `json:"event"`
	Seq  uint64    `json:"seq"`
	TS   time.Time `json:"ts"`
	// 传输事件字段。
	TransferID        string `json:"transfer_id,omitempty"`
	Status            string `json:"status,omitempty"`
	SenderDeviceID    string `json:"sender_device_id,omitempty"`
	RecipientDeviceID string `json:"recipient_device_id,omitempty"`
	// 设备事件与 hello 字段。
	DeviceID string `json:"device_id,omitempty"`
	// hello 字段：服务端原生 ping 间隔（秒），客户端据此判断连接活性。
	PingIntervalSeconds int `json:"ping_interval_seconds,omitempty"`
}
