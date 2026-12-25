// Package transfers 传输状态机、收件箱、过期与取消。由 T03 实现。
//
// 接口契约见 docs/protocol.md §4–§7。认证由 T02 的中间件完成，本包只
// 依赖 Principal 值对象，不 import auth 包；装配层负责把
// auth.DeviceFromContext 的结果转成 Principal 注入 httpapi。
package transfers

import (
	"context"
	"fmt"
	"time"

	"github.com/AcidLim/relaydrop/server/internal/store"
)

// Principal 是已认证设备身份（T02 auth.Principal 的子集）。
type Principal struct {
	UserID     string
	DeviceID   string
	DeviceName string
}

// 状态机状态（protocol §6.1）。
const (
	StatusUploading = "uploading"
	StatusReady     = "ready"
	StatusAccepted  = "accepted"
	StatusCompleted = "completed"
	StatusRejected  = "rejected"
	StatusExpired   = "expired"
	StatusCancelled = "cancelled"
)

// IsTerminal 判断状态是否为终态（进入终态即删暂存、释放配额）。
func IsTerminal(status string) bool {
	switch status {
	case StatusCompleted, StatusRejected, StatusExpired, StatusCancelled:
		return true
	}
	return false
}

// ValidStatus 判断字符串是否为合法状态值（列表过滤参数校验）。
func ValidStatus(status string) bool {
	switch status {
	case StatusUploading, StatusReady, StatusAccepted,
		StatusCompleted, StatusRejected, StatusExpired, StatusCancelled:
		return true
	}
	return false
}

// Config 是传输相关限制与保留策略，默认值与 protocol §2 一致。
type Config struct {
	MaxFileSize         int64
	MaxFilesPerTransfer int
	MaxTransferSize     int64
	StorageQuota        int64
	DefaultChunkSize    int64
	MinChunkSize        int64
	MaxChunkSize        int64
	Retention           time.Duration // ready/accepted 保留期
	UploadTimeout       time.Duration // uploading 超时
	CleanupInterval     time.Duration
}

// DefaultConfig 返回 protocol §2 的默认限制。
func DefaultConfig() Config {
	return Config{
		MaxFileSize:         2 << 30, // 2 GiB
		MaxFilesPerTransfer: 100,
		MaxTransferSize:     4 << 30,  // 4 GiB
		StorageQuota:        10 << 30, // 10 GiB
		DefaultChunkSize:    4 << 20,  // 4 MiB
		MinChunkSize:        256 << 10,
		MaxChunkSize:        16 << 20,
		Retention:           7 * 24 * time.Hour,
		UploadTimeout:       24 * time.Hour,
		CleanupInterval:     time.Hour,
	}
}

// Error 是带 HTTP 状态码与稳定 code 的业务错误（protocol §1.3/§8）。
type Error struct {
	Status  int
	Code    string
	Message string
	Details any // 可选，如 incomplete_upload 的 missing 明细
}

func (e *Error) Error() string {
	return fmt.Sprintf("%s (%d): %s", e.Code, e.Status, e.Message)
}

func errInvalidRequest(msg string) *Error {
	return &Error{Status: 400, Code: "invalid_request", Message: msg}
}

func errTransferNotFound() *Error {
	return &Error{Status: 404, Code: "transfer_not_found", Message: "transfer not found"}
}

func errFileNotFound() *Error {
	return &Error{Status: 404, Code: "file_not_found", Message: "file not found"}
}

func errInvalidState() *Error {
	return &Error{Status: 409, Code: "invalid_state_transition", Message: "invalid state transition"}
}

func errStorageUnavailable() *Error {
	return &Error{Status: 503, Code: "storage_unavailable", Message: "storage unavailable"}
}

// DeviceDirectory 查询账号内设备（接收方校验）。默认实现见
// store.TransferStore.LookupDeviceInAccount（直查 T02 的 devices 表）。
type DeviceDirectory interface {
	LookupDeviceInAccount(ctx context.Context, userID, deviceID string) (store.DeviceInfo, bool, error)
}

// File 是传输对象中的文件条目（protocol §4）。
type File struct {
	ID         string  `json:"id"`
	Name       string  `json:"name"`
	Size       int64   `json:"size"`
	SHA256     string  `json:"sha256"`
	Mime       *string `json:"mime"`
	ChunkCount int64   `json:"chunk_count"`
}

// Transfer 是协议传输对象（protocol §4）。
type Transfer struct {
	ID                 string  `json:"id"`
	Type               string  `json:"type"`
	Status             string  `json:"status"`
	SenderDeviceID     string  `json:"sender_device_id"`
	SenderNameSnapshot string  `json:"sender_name_snapshot"`
	RecipientDeviceID  string  `json:"recipient_device_id"`
	Message            *string `json:"message"`
	TotalSize          int64   `json:"total_size"`
	ChunkSize          int64   `json:"chunk_size"`
	CreatedAt          string  `json:"created_at"`
	ReadyAt            *string `json:"ready_at"`
	ExpiresAt          string  `json:"expires_at"`
	FinishedAt         *string `json:"finished_at"`
	Files              []File  `json:"files"`
}

// CreateFileInput 是创建传输时单个文件的声明。
type CreateFileInput struct {
	Name   string  `json:"name"`
	Size   int64   `json:"size"`
	SHA256 string  `json:"sha256"`
	Mime   *string `json:"mime"`
}

// CreateInput 是 POST /transfers 请求体（protocol §5.1）。
type CreateInput struct {
	RecipientDeviceID  string            `json:"recipient_device_id"`
	Type               string            `json:"type"`
	Message            *string           `json:"message"`
	PreferredChunkSize *int64            `json:"preferred_chunk_size"`
	Files              []CreateFileInput `json:"files"`
	// IdempotencyKey 来自 Idempotency-Key 请求头（protocol §5.1），
	// 不在 JSON 体里；空字符串表示未提供。
	IdempotencyKey string `json:"-"`
}

// ChunkResult 是 PUT chunk 响应（protocol §5.3）。
type ChunkResult struct {
	FileID         string `json:"file_id"`
	Index          int64  `json:"index"`
	ReceivedChunks int64  `json:"received_chunks"`
	ChunkCount     int64  `json:"chunk_count"`
}

// FileProgress 是 GET file 响应（protocol §5.4）。
type FileProgress struct {
	FileID         string `json:"file_id"`
	Size           int64  `json:"size"`
	ChunkSize      int64  `json:"chunk_size"`
	ChunkCount     int64  `json:"chunk_count"`
	ReceivedChunks int64  `json:"received_chunks"`
	Bitmap         string `json:"bitmap"`
}

// ListResult 是列表响应（protocol §1.1/§6.2）。
type ListResult struct {
	Items      []*Transfer `json:"items"`
	NextCursor *string     `json:"next_cursor"`
}

func formatTime(t time.Time) string {
	return t.UTC().Format("2006-01-02T15:04:05Z")
}

func formatTimePtr(t *time.Time) *string {
	if t == nil {
		return nil
	}
	s := formatTime(*t)
	return &s
}

func chunkCount(size, chunkSize int64) int64 {
	if size <= 0 {
		return 0
	}
	return (size + chunkSize - 1) / chunkSize
}

func toTransfer(tr *store.TransferRecord) *Transfer {
	out := &Transfer{
		ID:                 tr.ID,
		Type:               tr.Type,
		Status:             tr.Status,
		SenderDeviceID:     tr.SenderDeviceID,
		SenderNameSnapshot: tr.SenderNameSnapshot,
		RecipientDeviceID:  tr.RecipientDeviceID,
		Message:            tr.Message,
		TotalSize:          tr.TotalSize,
		ChunkSize:          tr.ChunkSize,
		CreatedAt:          formatTime(tr.CreatedAt),
		ReadyAt:            formatTimePtr(tr.ReadyAt),
		ExpiresAt:          formatTime(tr.ExpiresAt),
		FinishedAt:         formatTimePtr(tr.FinishedAt),
		Files:              []File{},
	}
	for _, f := range tr.Files {
		out.Files = append(out.Files, File{
			ID:         f.ID,
			Name:       f.Name,
			Size:       f.Size,
			SHA256:     f.SHA256,
			Mime:       f.Mime,
			ChunkCount: chunkCount(f.Size, tr.ChunkSize),
		})
	}
	return out
}
