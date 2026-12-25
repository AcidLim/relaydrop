package httpapi

import (
	"errors"
	"math"
	"net/http"
	"strconv"

	"github.com/AcidLim/relaydrop/server/internal/devices"
)

// handleServerInfo: GET /api/v1/server-info（无需认证，protocol.md §2）。
func handleServerInfo(deps Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		cfg := deps.config()
		// 心跳在线窗口以 devices.Service 的实际判定为准，避免两处配置漂移。
		if deps.Devices != nil {
			cfg.Limits.HeartbeatOnlineSeconds = int(deps.Devices.OnlineWindow().Seconds())
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"name":                 cfg.ServerName,
			"server_version":       cfg.ServerVersion,
			"protocol_version":     "1.0",
			"min_protocol_version": "1.0",
			"features": map[string]any{
				"websocket":            true, // T10 起支持（GET /api/v1/ws）
				"text_transfer":        false,
				"registration_enabled": false,
			},
			"limits": cfg.Limits,
		})
	}
}

type bindRequest struct {
	Username string `json:"username"`
	Password string `json:"password"`
	Device   struct {
		Name       string `json:"name"`
		Platform   string `json:"platform"`
		AppVersion string `json:"app_version"`
	} `json:"device"`
}

// handleBind: POST /api/v1/auth/bind（无需认证，protocol.md §3.1）。
// 密码只在绑定时用一次；响应里的 device_token 明文只出现这一次。
func handleBind(deps Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		var req bindRequest
		if err := decodeJSON(r, &req); err != nil {
			WriteError(w, http.StatusBadRequest, "invalid_request", "invalid JSON body")
			return
		}
		res, err := deps.Devices.Bind(r.Context(),
			clientIP(r, deps.config().TrustProxy),
			req.Username, req.Password,
			devices.BindInput{
				Name:       req.Device.Name,
				Platform:   req.Device.Platform,
				AppVersion: req.Device.AppVersion,
			})
		if err != nil {
			var rl *devices.RateLimitedError
			switch {
			case errors.As(err, &rl):
				secs := int(math.Ceil(rl.RetryAfter.Seconds()))
				if secs < 1 {
					secs = 1
				}
				w.Header().Set("Retry-After", strconv.Itoa(secs))
				WriteError(w, http.StatusTooManyRequests, "rate_limited", "too many bind attempts, try again later")
			case errors.Is(err, devices.ErrInvalidCredentials):
				// 不区分用户不存在/密码错误（protocol.md §3.1）。
				WriteError(w, http.StatusUnauthorized, "invalid_credentials", "invalid username or password")
			case errors.Is(err, devices.ErrInvalidInput):
				WriteError(w, http.StatusBadRequest, "invalid_request", "invalid bind request")
			default:
				deps.writeInternalError(w, r, err)
			}
			return
		}
		writeJSON(w, http.StatusCreated, map[string]any{
			"device_id":    res.Device.ID,
			"device_token": res.Token,
			"device":       toDeviceJSON(deps.Devices.ViewOf(res.Device, res.Device.ID)),
		})
	}
}
