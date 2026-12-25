package httpapi

// 本文件由 T10 维护：WebSocket 事件推送路由（protocol.md §11 预留，
// 事件协议细则见 T10 交付报告，待协调者合并进契约）。
//
// 装配方式（main 最小改动）：
//
//	hub := notify.NewHub(notify.Config{}, logger)
//	httpapi.RegisterWebSocketRoutes(mux, httpapi.WebSocketDeps{
//	    Hub: hub, Auth: deviceService,
//	})
//	handler := hub.Observe(mux) // 状态变更响应 → 事件推送
//
// 鉴权与 REST 完全一致：Authorization: Bearer <device_token>，
// 复用 RequireAuth 中间件（同时刷新 last_seen_at）。
// 不支持 query 传 token（会进访问日志/浏览器历史）。

import (
	"errors"
	"net/http"

	"github.com/AcidLim/relaydrop/server/internal/notify"
)

// WebSocketDeps 是 RegisterWebSocketRoutes 的依赖。
type WebSocketDeps struct {
	Hub  *notify.Hub
	Auth Authenticator // devices.Service 实现
}

// RegisterWebSocketRoutes 注册 GET /api/v1/ws。
func RegisterWebSocketRoutes(mux *http.ServeMux, deps WebSocketDeps) {
	auth := RequireAuth(deps.Auth)
	handle(mux, http.MethodGet, "/api/v1/ws", auth(handleWebSocket(deps)))
}

func handleWebSocket(deps WebSocketDeps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		p, ok := principalOf(w, r)
		if !ok {
			return
		}
		// 先预留名额再升级：超限时还能回普通 JSON 错误（429），
		// 客户端据此退避并走轮询兜底，而不是升级后被 close 帧踢掉。
		conn, err := deps.Hub.Reserve(p.UserID, p.DeviceID)
		if errors.Is(err, notify.ErrTooManyConnections) {
			w.Header().Set("Retry-After", "5")
			WriteError(w, http.StatusTooManyRequests, "rate_limited",
				"too many websocket connections, retry later")
			return
		}
		if err != nil {
			WriteError(w, http.StatusInternalServerError, "internal_error", "internal error")
			return
		}
		cfg := deps.Hub.Config()
		ws, err := notify.Accept(w, r, cfg.MaxMessageBytes, cfg.WriteTimeout)
		if err != nil {
			conn.Close(notify.CloseNormal, "handshake failed")
			if errors.Is(err, notify.ErrNotWebSocket) {
				WriteError(w, http.StatusBadRequest, "invalid_request",
					"expected a websocket upgrade request")
				return
			}
			// 劫持失败等内部错误：响应可能已不可写，尽力回 500。
			WriteError(w, http.StatusInternalServerError, "internal_error", "internal error")
			return
		}
		conn.Attach(ws)
		// 连接生命周期由 notify 的读写泵管理；handler 阻塞到断开，
		// 使 http.Server 的连接计数与日志语义保持直观。
		conn.Wait()
	}
}
