package client

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"time"
)

// ProtocolVersion 是本客户端实现的协议版本（docs/protocol.md §9）。
const ProtocolVersion = "1.0"

// ServerInfo 对应 GET /api/v1/server-info（protocol.md §2）。
type ServerInfo struct {
	Name               string `json:"name"`
	ServerVersion      string `json:"server_version"`
	ProtocolVersion    string `json:"protocol_version"`
	MinProtocolVersion string `json:"min_protocol_version"`
	Features           struct {
		Websocket           bool `json:"websocket"`
		TextTransfer        bool `json:"text_transfer"`
		RegistrationEnabled bool `json:"registration_enabled"`
	} `json:"features"`
	Limits struct {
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
	} `json:"limits"`
}

// Device 对应 protocol.md §3.2 的设备对象。
type Device struct {
	ID         string     `json:"id"`
	Name       string     `json:"name"`
	Platform   string     `json:"platform"`
	AppVersion string     `json:"app_version,omitempty"`
	Online     bool       `json:"online"`
	LastSeenAt *time.Time `json:"last_seen_at"`
	CreatedAt  time.Time  `json:"created_at"`
	IsSelf     bool       `json:"is_self"`
}

// BindRequest 对应 POST /api/v1/auth/bind（protocol.md §3.1）。
// 密码只在绑定时用一次，客户端不得保存。
type BindRequest struct {
	Username string `json:"username"`
	Password string `json:"password"`
	Device   struct {
		Name       string `json:"name"`
		Platform   string `json:"platform"`
		AppVersion string `json:"app_version,omitempty"`
	} `json:"device"`
}

// BindResponse 是绑定成功响应，DeviceToken 明文只出现这一次。
type BindResponse struct {
	DeviceID    string `json:"device_id"`
	DeviceToken string `json:"device_token"`
	Device      Device `json:"device"`
}

// HeartbeatResponse 对应 POST /api/v1/devices/me/heartbeat（protocol.md §3.3）。
type HeartbeatResponse struct {
	ServerTime        time.Time `json:"server_time"`
	InboxPendingCount int       `json:"inbox_pending_count"`
}

// TransferFile 对应 protocol.md §4 的 files[] 元素。
type TransferFile struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	Size       int64  `json:"size"`
	SHA256     string `json:"sha256"`
	Mime       string `json:"mime,omitempty"`
	ChunkCount int    `json:"chunk_count"`
}

// Transfer 对应 protocol.md §4 的传输对象。
type Transfer struct {
	ID                 string         `json:"id"`
	Type               string         `json:"type"`
	Status             string         `json:"status"`
	SenderDeviceID     string         `json:"sender_device_id"`
	SenderNameSnapshot string         `json:"sender_name_snapshot"`
	RecipientDeviceID  string         `json:"recipient_device_id"`
	Message            *string        `json:"message"`
	TotalSize          int64          `json:"total_size"`
	ChunkSize          int64          `json:"chunk_size"`
	CreatedAt          time.Time      `json:"created_at"`
	ReadyAt            *time.Time     `json:"ready_at"`
	ExpiresAt          *time.Time     `json:"expires_at"`
	FinishedAt         *time.Time     `json:"finished_at"`
	Files              []TransferFile `json:"files"`
}

// FileSpec 是创建传输时声明的单个文件（protocol.md §5.1）。
type FileSpec struct {
	Name   string `json:"name"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
	Mime   string `json:"mime,omitempty"`
}

// CreateTransferRequest 对应 POST /api/v1/transfers。
type CreateTransferRequest struct {
	RecipientDeviceID  string     `json:"recipient_device_id"`
	Type               string     `json:"type,omitempty"`
	Message            string     `json:"message,omitempty"`
	PreferredChunkSize int64      `json:"preferred_chunk_size,omitempty"`
	Files              []FileSpec `json:"files"`
}

// ChunkAck 是分块上传成功响应（protocol.md §5.3）。
type ChunkAck struct {
	FileID         string `json:"file_id"`
	Index          int    `json:"index"`
	ReceivedChunks int    `json:"received_chunks"`
	ChunkCount     int    `json:"chunk_count"`
}

// FileChunks 是 GET .../files/{file_id} 响应（protocol.md §5.4）。
type FileChunks struct {
	FileID         string `json:"file_id"`
	Size           int64  `json:"size"`
	ChunkSize      int64  `json:"chunk_size"`
	ChunkCount     int    `json:"chunk_count"`
	ReceivedChunks int    `json:"received_chunks"`
	Bitmap         string `json:"bitmap"` // base64，LSB 优先
}

// HasChunk 报告第 i 块是否已被服务端收到。bitmap 解码失败时返回 false。
func (f *FileChunks) HasChunk(i int) bool {
	if i < 0 || i >= f.ChunkCount || f.Bitmap == "" {
		return false
	}
	raw, err := base64.StdEncoding.DecodeString(f.Bitmap)
	if err != nil || i/8 >= len(raw) {
		return false
	}
	return raw[i/8]&(1<<uint(i%8)) != 0
}

// MissingChunks 返回尚未收到的块下标列表（断点续传用）。
func (f *FileChunks) MissingChunks() []int {
	var missing []int
	for i := 0; i < f.ChunkCount; i++ {
		if !f.HasChunk(i) {
			missing = append(missing, i)
		}
	}
	return missing
}

// TransferPage 是收件箱/发件记录的游标分页响应（protocol.md §1.1、§6.2）。
type TransferPage struct {
	Items      []Transfer `json:"items"`
	NextCursor *string    `json:"next_cursor"`
}

// APIError 是服务端统一错误格式（protocol.md §1.3、§8）。
// 客户端按 Code 分支，不解析 Message。
type APIError struct {
	Status     int             // HTTP 状态码
	Code       string          // 稳定的机器可读错误码
	Message    string          // 服务端给的人读短句（英文）
	Details    json.RawMessage // 可选，如 incomplete_upload 的 missing
	RetryAfter string          // 429 时的 Retry-After 头（秒）
}

func (e *APIError) Error() string {
	if e.Message != "" {
		return fmt.Sprintf("%s (%s, HTTP %d)", e.Message, e.Code, e.Status)
	}
	return fmt.Sprintf("%s (HTTP %d)", e.Code, e.Status)
}

// Hint 返回面向用户的下一步建议（中文），按 protocol.md §8 的建议动作。
func (e *APIError) Hint() string {
	switch e.Code {
	case "unauthorized":
		return "设备凭证已失效（可能已被解绑），请重新运行 bind 绑定"
	case "invalid_credentials":
		return "请检查用户名与密码后重试"
	case "device_not_found":
		return "设备不存在或不属于本账号，请运行 devices 刷新设备列表"
	case "transfer_not_found":
		return "传输不存在或无权访问，请运行 inbox 刷新列表后确认 ID"
	case "file_not_found":
		return "文件不存在，请刷新传输详情后重试"
	case "not_found":
		return "服务端没有这个接口，可能是客户端与服务端版本不匹配，请升级"
	case "recipient_unavailable":
		return "接收设备已被解绑，请运行 devices 刷新列表后换一个目标"
	case "invalid_state_transition":
		return "传输当前状态不允许这个操作，请刷新状态（inbox）后再试"
	case "incomplete_upload":
		return "还有分块没传完，重新运行 send 或稍后重试 complete"
	case "file_too_large":
		return "单个文件超过服务端上限，无法发送（可用 status 查看上限）"
	case "transfer_too_large":
		return "本次传输总大小超过上限，请拆成多次发送"
	case "range_not_satisfiable":
		return "下载位置越界，请重新运行 accept 从头下载"
	case "cannot_send_to_self":
		return "不能发给本机，请换一个目标设备（devices 查看列表）"
	case "too_many_files":
		return "文件数量超过单次上限，请拆成多次发送"
	case "chunk_hash_mismatch":
		return "分块校验失败，通常重传即可；反复出现请检查网络与磁盘"
	case "file_hash_mismatch":
		return "整文件校验失败，请重新发送"
	case "protocol_version_unsupported":
		return "协议版本不兼容，请升级客户端或服务端"
	case "rate_limited":
		if e.RetryAfter != "" {
			return fmt.Sprintf("请求过于频繁，请等待 %s 秒后重试", e.RetryAfter)
		}
		return "请求过于频繁，请稍后重试"
	case "quota_exceeded":
		return "账号暂存配额不足：等旧传输被接收/过期，或联系管理员扩容"
	case "storage_unavailable":
		return "服务端暂存存储不可用，请稍后重试"
	case "internal_error":
		return "服务端内部错误，请稍后重试；反复出现请查看服务端日志"
	case "invalid_request":
		return "请求不合法，请检查参数（文件名、大小等）后重试"
	default:
		return "请稍后重试；反复出现请查看服务端日志"
	}
}

// TransportError 是网络层错误（连不上、超时、DNS 等），与 APIError 区分，
// 方便 CLI 给出“检查服务器地址/网络”的建议。
type TransportError struct {
	Op  string
	Err error
}

func (e *TransportError) Error() string { return fmt.Sprintf("%s: %v", e.Op, e.Err) }
func (e *TransportError) Unwrap() error { return e.Err }
