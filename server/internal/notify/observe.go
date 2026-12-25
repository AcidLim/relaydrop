package notify

import (
	"bytes"
	"encoding/json"
	"net/http"
	"strings"
)

// Observe 是事件发射中间件：观察传输状态变更接口的成功响应，
// 据此向收发双方设备推送事件。
//
// 为什么用观察中间件而不是在 transfers.Service 里埋钩子：
// T10 的文件所有权不含 transfers 业务逻辑，且中间件方案零侵入、
// 与状态机实现解耦——响应里已含权威的 status 与收发设备 ID，
// 足够生成"提示级"事件（详情仍以 REST 为准）。
// 代价：后台清理任务触发的过期/取消（无 HTTP 请求）不会推送，
// 客户端靠重连对账与轮询兜底发现；后续若给 transfers.Service
// 加 Notifier 钩子，可平滑替换本中间件（事件协议不变）。
// 该遗留已写入 T10 交付报告。
//
// 只拦截五个状态动作的 POST（complete/accept/reject/cancel/ack），
// 响应体是小 JSON；其余请求（含分块上传、文件下载、WS 本身）
// 原样透传，不包装 ResponseWriter，不影响流式与劫持。
func (h *Hub) Observe(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || !isTransferActionPath(r.URL.Path) {
			next.ServeHTTP(w, r)
			return
		}
		capture := &captureWriter{ResponseWriter: w, status: http.StatusOK}
		next.ServeHTTP(capture, r)
		if capture.status < 200 || capture.status >= 300 || capture.overflow {
			return
		}
		var tr struct {
			ID                string `json:"id"`
			Status            string `json:"status"`
			SenderDeviceID    string `json:"sender_device_id"`
			RecipientDeviceID string `json:"recipient_device_id"`
		}
		if json.Unmarshal(capture.body.Bytes(), &tr) != nil ||
			tr.ID == "" || tr.SenderDeviceID == "" || tr.RecipientDeviceID == "" {
			return
		}
		// 事件类型由响应中的权威状态决定，不由动作名决定：
		// 幂等重复调用（如已 ready 时再 complete）发出的事件
		// 仍与当前状态一致，客户端刷新后自然对齐。
		var eventType string
		switch tr.Status {
		case "ready":
			eventType = EventTransferReady
		case "accepted":
			eventType = EventTransferUpdated
		case "completed", "rejected", "cancelled", "expired":
			eventType = EventTransferFinished
		default:
			return // uploading 等中间状态不推送
		}
		h.PublishToDevices(
			[]string{tr.SenderDeviceID, tr.RecipientDeviceID},
			Event{
				Type:              eventType,
				TransferID:        tr.ID,
				Status:            tr.Status,
				SenderDeviceID:    tr.SenderDeviceID,
				RecipientDeviceID: tr.RecipientDeviceID,
			},
		)
	})
}

// isTransferActionPath 匹配 /api/v1/transfers/{id}/<action>。
func isTransferActionPath(path string) bool {
	rest, ok := strings.CutPrefix(path, "/api/v1/transfers/")
	if !ok {
		return false
	}
	id, action, ok := strings.Cut(rest, "/")
	if !ok || id == "" || strings.Contains(action, "/") {
		return false
	}
	switch action {
	case "complete", "accept", "reject", "cancel", "ack":
		return true
	}
	return false
}

// captureWriter 透传响应并留一份副本供事件生成。
// 副本上限 512KiB（传输对象含 100 个文件也远小于此）；
// 超限只放弃发事件，响应本身不受影响。
type captureWriter struct {
	http.ResponseWriter
	status   int
	body     bytes.Buffer
	overflow bool
	wrote    bool
}

const captureLimit = 512 << 10

func (c *captureWriter) WriteHeader(status int) {
	if !c.wrote {
		c.status = status
		c.wrote = true
	}
	c.ResponseWriter.WriteHeader(status)
}

func (c *captureWriter) Write(p []byte) (int, error) {
	if !c.wrote {
		c.WriteHeader(http.StatusOK)
	}
	if !c.overflow {
		if c.body.Len()+len(p) > captureLimit {
			c.overflow = true
			c.body.Reset()
		} else {
			c.body.Write(p)
		}
	}
	return c.ResponseWriter.Write(p)
}
