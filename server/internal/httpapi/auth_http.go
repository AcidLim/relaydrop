package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"strings"
	"time"

	"github.com/AcidLim/relaydrop/server/internal/devices"
)

// Limits 是 server-info 里的限制字段（protocol.md §2），
// 数值与协议默认值一致，可由环境变量覆盖（见 cmd/relaydrop-server）。
type Limits struct {
	MaxFileSize            int64 `json:"max_file_size"`
	MaxFilesPerTransfer    int   `json:"max_files_per_transfer"`
	MaxTransferSize        int64 `json:"max_transfer_size"`
	StorageQuota           int64 `json:"storage_quota"`
	DefaultChunkSize       int64 `json:"default_chunk_size"`
	MinChunkSize           int64 `json:"min_chunk_size"`
	MaxChunkSize           int64 `json:"max_chunk_size"`
	RetentionDays          int   `json:"retention_days"`
	UploadTimeoutHours     int   `json:"upload_timeout_hours"`
	HeartbeatOnlineSeconds int   `json:"heartbeat_online_seconds"`
}

// DefaultLimits 返回 protocol.md §2 的默认限制。
func DefaultLimits() Limits {
	return Limits{
		MaxFileSize:            2147483648, // 2 GiB
		MaxFilesPerTransfer:    100,
		MaxTransferSize:        4294967296,  // 4 GiB
		StorageQuota:           10737418240, // 10 GiB
		DefaultChunkSize:       4194304,     // 4 MiB
		MinChunkSize:           262144,      // 256 KiB
		MaxChunkSize:           16777216,    // 16 MiB
		RetentionDays:          7,
		UploadTimeoutHours:     24,
		HeartbeatOnlineSeconds: 90,
	}
}

// Config 是 HTTP 层的配置。
type Config struct {
	ServerName    string // 默认 "RelayDrop"
	ServerVersion string // 默认 "1.0.0"
	Limits        Limits // 零值取 DefaultLimits
	// TrustProxy 为 true 时从 X-Forwarded-For 取客户端 IP（限流用）。
	// 只在确实位于可信反代（Caddy 等）之后时开启：反代必须覆盖或
	// 追加该头，且直连端口必须不可达，否则可被伪造绕过单 IP
	// 限流（全局上限与并发信号量仍兜底，见 F-01）。
	TrustProxy bool
}

// Deps 是路由注册的依赖。T03 追加 transfer 路由时自建
// RegisterTransferRoutes(mux, ...) 即可，不需要改本文件。
type Deps struct {
	Devices *devices.Service
	Config  Config
	Logger  *slog.Logger // 可空，空时用 slog.Default()
	// OnDeviceRevoked 在设备解绑成功后调用，供 T03 删除该设备
	// 未完成传输的暂存文件（DB 侧取消已由 store 完成）。
	// 钩子报错只记日志、不影响 204 响应：凭证已吊销，
	// 残留文件由 T03 的孤儿文件回收兜底。
	OnDeviceRevoked func(ctx context.Context, deviceID string) error
}

func (d Deps) logger() *slog.Logger {
	if d.Logger != nil {
		return d.Logger
	}
	return slog.Default()
}

func (d Deps) config() Config {
	cfg := d.Config
	if cfg.ServerName == "" {
		cfg.ServerName = "RelayDrop"
	}
	if cfg.ServerVersion == "" {
		cfg.ServerVersion = "1.0.0"
	}
	if cfg.Limits == (Limits{}) {
		cfg.Limits = DefaultLimits()
	}
	return cfg
}

// NewMux 组装 T02 的全部路由（server-info / auth / devices）
// 并返回 mux。T03 可以继续在返回的 mux 上注册 transfer 路由：
// 具体路径模式优先于这里的 "/" 兜底 404，不会冲突。
func NewMux(deps Deps) *http.ServeMux {
	mux := http.NewServeMux()
	RegisterAuthRoutes(mux, deps)
	RegisterDeviceRoutes(mux, deps)
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		WriteError(w, http.StatusNotFound, "not_found", "path not found")
	})
	return mux
}

// RegisterAuthRoutes 注册无需认证的路由：server-info 与 bind。
// 与 RegisterDeviceRoutes 分开导出，方便后续任务按需组装。
func RegisterAuthRoutes(mux *http.ServeMux, deps Deps) {
	handle(mux, http.MethodGet, "/api/v1/server-info", handleServerInfo(deps))
	handle(mux, http.MethodPost, "/api/v1/auth/bind", handleBind(deps))
}

// RegisterDeviceRoutes 注册需认证的设备路由：列表、心跳、解绑。
func RegisterDeviceRoutes(mux *http.ServeMux, deps Deps) {
	auth := RequireAuth(deps.Devices)
	handle(mux, http.MethodGet, "/api/v1/devices", auth(handleListDevices(deps)))
	handle(mux, http.MethodPost, "/api/v1/devices/me/heartbeat", auth(handleHeartbeat(deps)))
	handle(mux, http.MethodDelete, "/api/v1/devices/me", auth(handleDeleteMe(deps)))
	handle(mux, http.MethodDelete, "/api/v1/devices/{id}", auth(handleDeleteDevice(deps)))
}

// handle 注册一个路由：统一套协议版本检查；同路径其他方法返回
// JSON 405（而不是 ServeMux 默认的纯文本），未知路径由 "/" 兜底 404。
// T03 的 transfer 路由可复用同样的写法（本函数未导出，需要时协调者放行）。
func handle(mux *http.ServeMux, method, pattern string, h http.HandlerFunc) {
	mux.Handle(method+" "+pattern, ProtocolVersionMiddleware(h))
	// 不能用无方法的 pattern 做 405 兜底：它会与同级通配路由冲突
	// （如 /devices/me vs DELETE /devices/{id}，ServeMux 注册时 panic）。
	// 改为逐个注册其他标准方法（protocol §1.3：JSON 405 + Allow）。
	allow := method
	if method == http.MethodGet {
		allow = "GET, HEAD" // ServeMux 对 GET 路由自动应答 HEAD
	}
	for _, m := range allMethods {
		if m == method {
			continue
		}
		mux.HandleFunc(m+" "+pattern, func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Allow", allow)
			WriteError(w, http.StatusMethodNotAllowed, "invalid_request", "method not allowed")
		})
	}
}

// --- 统一响应 ---

// WriteError 写协议统一错误体（protocol.md §1.3）。导出供 T03 复用。
func WriteError(w http.ResponseWriter, status int, code, message string) {
	writeJSON(w, status, map[string]any{
		"error": map[string]any{"code": code, "message": message},
	})
}

// WriteErrorDetails 同 WriteError，额外带 error.details
// （如 incomplete_upload 的 missing、426 的版本信息）。
func WriteErrorDetails(w http.ResponseWriter, status int, code, message string, details any) {
	writeJSON(w, status, map[string]any{
		"error": map[string]any{"code": code, "message": message, "details": details},
	})
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

// writeInternalError 记录真实错误到日志，对外只给 internal_error，
// 不泄露内部细节（AGENT.md 安全底线）。
func (d Deps) writeInternalError(w http.ResponseWriter, r *http.Request, err error) {
	d.logger().Error("internal error", "method", r.Method, "path", r.URL.Path, "err", err)
	WriteError(w, http.StatusInternalServerError, "internal_error", "internal error")
}

// decodeJSON 解码请求体（上限 64 KiB，auth/devices 接口足够）。
// 未知字段忽略（protocol.md §1.1）；类型错误/超限返回 error。
func decodeJSON(r *http.Request, v any) error {
	body := http.MaxBytesReader(nil, r.Body, 64<<10)
	dec := json.NewDecoder(body)
	if err := dec.Decode(v); err != nil {
		return err
	}
	// 不允许尾随第二个 JSON 值。
	if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		return errors.New("trailing data after JSON body")
	}
	return nil
}

// clientIP 取客户端 IP（限流 key 用）。默认只信 RemoteAddr。
// TrustProxy 时取 X-Forwarded-For 中最右侧的合法 IP：约定可信
// 反代覆盖或追加该头，最右侧是反代实际看到的来源，客户端自带
// 的伪造值在左侧不会被采用（F-01）。开启 TrustProxy 时直连
// 端口必须不可达，否则伪造头仍可绕过单 IP 限流。
func clientIP(r *http.Request, trustProxy bool) string {
	if trustProxy {
		parts := strings.Split(r.Header.Get("X-Forwarded-For"), ",")
		for i := len(parts) - 1; i >= 0; i-- {
			if ip := net.ParseIP(strings.TrimSpace(parts[i])); ip != nil {
				return ip.String()
			}
		}
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

// formatAPITime 把时间格式化为协议要求的 UTC RFC3339（秒精度）。
func formatAPITime(t time.Time) string {
	return t.UTC().Truncate(time.Second).Format(time.RFC3339)
}

// deviceJSON 是设备对象的协议形态（protocol.md §3.1/§3.2）。
type deviceJSON struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	Platform   string `json:"platform"`
	AppVersion string `json:"app_version"`
	Online     bool   `json:"online"`
	LastSeenAt string `json:"last_seen_at"`
	CreatedAt  string `json:"created_at"`
	IsSelf     bool   `json:"is_self"`
}

func toDeviceJSON(v devices.View) deviceJSON {
	d := v.Device
	return deviceJSON{
		ID:         d.ID,
		Name:       d.Name,
		Platform:   d.Platform,
		AppVersion: d.AppVersion,
		Online:     v.Online,
		LastSeenAt: formatAPITime(d.LastSeenAt),
		CreatedAt:  formatAPITime(d.CreatedAt),
		IsSelf:     v.IsSelf,
	}
}
