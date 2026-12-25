package httpapi

import (
	"errors"
	"net/http"

	"github.com/AcidLim/relaydrop/server/internal/auth"
	"github.com/AcidLim/relaydrop/server/internal/devices"
)

// principalOf 取中间件注入的身份。路由都套了 RequireAuth，
// 取不到说明装配错误，按 401 处理而不是 panic。
func principalOf(w http.ResponseWriter, r *http.Request) (auth.Principal, bool) {
	p, ok := auth.DeviceFromContext(r.Context())
	if !ok {
		WriteError(w, http.StatusUnauthorized, "unauthorized", "invalid or revoked device token")
		return auth.Principal{}, false
	}
	return p, true
}

// handleListDevices: GET /api/v1/devices（protocol.md §3.2）。
// 只返回本账号未解绑设备，不分页。
func handleListDevices(deps Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		p, ok := principalOf(w, r)
		if !ok {
			return
		}
		views, err := deps.Devices.ListDevices(r.Context(), p)
		if err != nil {
			deps.writeInternalError(w, r, err)
			return
		}
		items := make([]deviceJSON, 0, len(views))
		for _, v := range views {
			items = append(items, toDeviceJSON(v))
		}
		writeJSON(w, http.StatusOK, map[string]any{"items": items})
	}
}

// handleHeartbeat: POST /api/v1/devices/me/heartbeat（protocol.md §3.3）。
func handleHeartbeat(deps Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		p, ok := principalOf(w, r)
		if !ok {
			return
		}
		serverTime, pending, err := deps.Devices.Heartbeat(r.Context(), p)
		if err != nil {
			deps.writeInternalError(w, r, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"server_time":         formatAPITime(serverTime),
			"inbox_pending_count": pending,
		})
	}
}

// handleDeleteMe: DELETE /api/v1/devices/me（protocol.md §3.4）。
func handleDeleteMe(deps Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		p, ok := principalOf(w, r)
		if !ok {
			return
		}
		revoke(w, r, deps, p, p.DeviceID)
	}
}

// handleDeleteDevice: DELETE /api/v1/devices/{id}（protocol.md §3.4）。
// 目标不存在或不属于本账号一律 404 device_not_found；
// 目标是本机时等同 DELETE /devices/me。
func handleDeleteDevice(deps Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		p, ok := principalOf(w, r)
		if !ok {
			return
		}
		revoke(w, r, deps, p, r.PathValue("id"))
	}
}

func revoke(w http.ResponseWriter, r *http.Request, deps Deps, p auth.Principal, targetID string) {
	err := deps.Devices.Revoke(r.Context(), p, targetID)
	if errors.Is(err, devices.ErrDeviceNotFound) {
		WriteError(w, http.StatusNotFound, "device_not_found", "device not found")
		return
	}
	if err != nil {
		deps.writeInternalError(w, r, err)
		return
	}
	// 凭证已吊销、未完成传输已在 DB 取消；文件清理钩子失败
	// 只记日志（孤儿文件回收兜底），不把已成功的解绑报成失败。
	if deps.OnDeviceRevoked != nil {
		if herr := deps.OnDeviceRevoked(r.Context(), targetID); herr != nil {
			deps.logger().Error("OnDeviceRevoked hook failed",
				"device_id", targetID, "err", herr)
		}
	}
	w.WriteHeader(http.StatusNoContent)
}
