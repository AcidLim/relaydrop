package httpapi

import (
	"context"
	"errors"
	"net/http"
	"strconv"
	"strings"

	"github.com/AcidLim/relaydrop/server/internal/auth"
	"github.com/AcidLim/relaydrop/server/internal/devices"
)

// Authenticator 是认证中间件依赖的最小接口，devices.Service 实现它。
// T03 的 transfer 路由直接用 RequireAuth(deps.Devices) 套上即可。
type Authenticator interface {
	Authenticate(ctx context.Context, token string) (auth.Principal, error)
	RefreshLastSeen(ctx context.Context, p auth.Principal) error
}

// RequireAuth 返回认证中间件：校验 Authorization: Bearer <device_token>，
// 成功后把设备身份注入 context，下游用 auth.DeviceFromContext 取：
//
//	p, ok := auth.DeviceFromContext(r.Context())
//
// token 缺失/无效/设备已解绑返回 401 unauthorized（protocol.md §1.2）。
// 同时节流刷新 last_seen_at（任意带有效 token 的请求都算在线，§3.2）。
func RequireAuth(a Authenticator) func(http.HandlerFunc) http.HandlerFunc {
	return func(next http.HandlerFunc) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			token, ok := bearerToken(r)
			if !ok {
				WriteError(w, http.StatusUnauthorized, "unauthorized", "missing or invalid authorization header")
				return
			}
			p, err := a.Authenticate(r.Context(), token)
			if errors.Is(err, devices.ErrUnauthorized) {
				WriteError(w, http.StatusUnauthorized, "unauthorized", "invalid or revoked device token")
				return
			}
			if err != nil {
				WriteError(w, http.StatusInternalServerError, "internal_error", "internal error")
				return
			}
			// 刷新失败不阻断请求：在线状态是展示信息，不是权限依据。
			_ = a.RefreshLastSeen(r.Context(), p)
			next(w, r.WithContext(auth.WithPrincipal(r.Context(), p)))
		}
	}
}

func bearerToken(r *http.Request) (string, bool) {
	h := r.Header.Get("Authorization")
	scheme, token, ok := strings.Cut(h, " ")
	if !ok || !strings.EqualFold(scheme, "Bearer") {
		return "", false
	}
	token = strings.TrimSpace(token)
	if token == "" || strings.ContainsAny(token, " \t") {
		return "", false
	}
	return token, true
}

// ProtocolVersionMiddleware 实现 protocol.md §9：客户端带
// X-RelayDrop-Protocol 头声明版本，主版本不是 1（或低于
// min_protocol_version 1.0）返回 426；不带头按路径主版本处理。
// 头格式损坏返回 400 invalid_request（协议未规定，见交付报告）。
func ProtocolVersionMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		v := strings.TrimSpace(r.Header.Get("X-RelayDrop-Protocol"))
		if v != "" {
			majorStr, minorStr, hasMinor := strings.Cut(v, ".")
			major, err1 := strconv.Atoi(majorStr)
			minor := 0
			var err2 error
			if hasMinor {
				minor, err2 = strconv.Atoi(minorStr)
			}
			if err1 != nil || err2 != nil || major < 0 || minor < 0 {
				WriteError(w, http.StatusBadRequest, "invalid_request", "malformed X-RelayDrop-Protocol header")
				return
			}
			if major != 1 {
				WriteErrorDetails(w, http.StatusUpgradeRequired, "protocol_version_unsupported",
					"protocol version not supported", map[string]any{
						"server_protocol_version": "1.0",
						"min_protocol_version":    "1.0",
					})
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}
