package client

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeServer 是按 docs/protocol.md 实现的内存假服务端，仅供 T06 测试联调。
// 它刻意校验关键契约：Bearer 认证、块哈希、整文件哈希、状态机、错误格式。
type fakeServer struct {
	mu            sync.Mutex
	quota         int64 // 0 表示不限
	failChunkOnce bool  // 首次分块上传故意回 chunk_hash_mismatch，测重试

	devices   map[string]*Device // device_id -> device
	tokens    map[string]string  // token -> device_id
	transfers map[string]*fakeTransfer
	seq       int
}

type fakeTransfer struct {
	Transfer
	chunks map[string]map[int][]byte // file_id -> index -> bytes
}

func newFakeServer(t *testing.T) (*fakeServer, *httptest.Server) {
	t.Helper()
	f := &fakeServer{
		devices:   map[string]*Device{},
		tokens:    map[string]string{},
		transfers: map[string]*fakeTransfer{},
	}
	srv := httptest.NewServer(http.HandlerFunc(f.handle))
	t.Cleanup(srv.Close)
	return f, srv
}

func (f *fakeServer) nextID(prefix string) string {
	f.seq++
	return fmt.Sprintf("%s-%d", prefix, f.seq)
}

func writeErr(w http.ResponseWriter, status int, code, message string) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(map[string]any{
		"error": map[string]any{"code": code, "message": message},
	})
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}

func (f *fakeServer) auth(w http.ResponseWriter, r *http.Request) *Device {
	token := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	id, ok := f.tokens[token]
	if !ok {
		writeErr(w, 401, "unauthorized", "invalid token")
		return nil
	}
	return f.devices[id]
}

func (f *fakeServer) handle(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	path := strings.TrimPrefix(r.URL.Path, "/api/v1")
	now := time.Now().UTC().Truncate(time.Second)

	switch {
	case r.Method == "GET" && path == "/server-info":
		writeJSON(w, 200, map[string]any{
			"name": "RelayDrop", "server_version": "0.1.0",
			"protocol_version": "1.0", "min_protocol_version": "1.0",
			"features": map[string]any{"websocket": false, "text_transfer": false, "registration_enabled": false},
			"limits": map[string]any{
				"max_file_size": 1 << 31, "max_files_per_transfer": 100,
				"max_transfer_size": 1 << 32, "storage_quota": 1 << 33,
				"default_chunk_size": 4 << 20, "min_chunk_size": 256 << 10, "max_chunk_size": 16 << 20,
				"retention_days": 7, "upload_timeout_hours": 24, "heartbeat_online_seconds": 90,
			},
		})
	case r.Method == "POST" && path == "/auth/bind":
		var req BindRequest
		json.NewDecoder(r.Body).Decode(&req)
		if req.Username != "lin" || req.Password != "secret" {
			writeErr(w, 401, "invalid_credentials", "invalid username or password")
			return
		}
		id := f.nextID("device")
		token := f.nextID("token")
		dev := &Device{ID: id, Name: req.Device.Name, Platform: req.Device.Platform,
			AppVersion: req.Device.AppVersion, Online: true, LastSeenAt: &now, CreatedAt: now, IsSelf: true}
		f.devices[id] = dev
		f.tokens[token] = id
		writeJSON(w, 201, BindResponse{DeviceID: id, DeviceToken: token, Device: *dev})
	case r.Method == "GET" && path == "/devices":
		me := f.auth(w, r)
		if me == nil {
			return
		}
		items := []Device{}
		for _, d := range f.devices {
			copy := *d
			copy.IsSelf = d.ID == me.ID
			items = append(items, copy)
		}
		writeJSON(w, 200, map[string]any{"items": items})
	case r.Method == "POST" && path == "/devices/me/heartbeat":
		me := f.auth(w, r)
		if me == nil {
			return
		}
		pending := 0
		for _, t := range f.transfers {
			if t.RecipientDeviceID == me.ID && t.Status == "ready" {
				pending++
			}
		}
		writeJSON(w, 200, HeartbeatResponse{ServerTime: now, InboxPendingCount: pending})
	case r.Method == "DELETE" && (path == "/devices/me" || strings.HasPrefix(path, "/devices/")):
		me := f.auth(w, r)
		if me == nil {
			return
		}
		target := me.ID
		if path != "/devices/me" {
			target = strings.TrimPrefix(path, "/devices/")
		}
		if _, ok := f.devices[target]; !ok {
			writeErr(w, 404, "device_not_found", "device not found")
			return
		}
		delete(f.devices, target)
		for token, id := range f.tokens {
			if id == target {
				delete(f.tokens, token)
			}
		}
		w.WriteHeader(204)
	case r.Method == "POST" && path == "/transfers":
		me := f.auth(w, r)
		if me == nil {
			return
		}
		var req CreateTransferRequest
		json.NewDecoder(r.Body).Decode(&req)
		recipient, ok := f.devices[req.RecipientDeviceID]
		if !ok {
			writeErr(w, 404, "device_not_found", "device not found")
			return
		}
		_ = recipient
		if req.RecipientDeviceID == me.ID {
			writeErr(w, 422, "cannot_send_to_self", "cannot send to self")
			return
		}
		var total int64
		for _, file := range req.Files {
			total += file.Size
		}
		if f.quota > 0 && total > f.quota {
			writeErr(w, 507, "quota_exceeded", "storage quota exceeded")
			return
		}
		chunkSize := req.PreferredChunkSize
		if chunkSize <= 0 {
			chunkSize = 4 << 20
		}
		expires := now.Add(24 * time.Hour)
		ft := &fakeTransfer{chunks: map[string]map[int][]byte{}}
		ft.ID = f.nextID("transfer")
		ft.Type = "files"
		ft.Status = "uploading"
		ft.SenderDeviceID = me.ID
		ft.SenderNameSnapshot = me.Name
		ft.RecipientDeviceID = req.RecipientDeviceID
		if req.Message != "" {
			msg := req.Message
			ft.Message = &msg
		}
		ft.TotalSize = total
		ft.ChunkSize = chunkSize
		ft.CreatedAt = now
		ft.ExpiresAt = &expires
		for _, spec := range req.Files {
			chunkCount := 0
			if spec.Size > 0 {
				chunkCount = int((spec.Size + chunkSize - 1) / chunkSize)
			}
			file := TransferFile{ID: f.nextID("file"), Name: spec.Name, Size: spec.Size,
				SHA256: spec.SHA256, Mime: spec.Mime, ChunkCount: chunkCount}
			ft.Files = append(ft.Files, file)
			ft.chunks[file.ID] = map[int][]byte{}
		}
		f.transfers[ft.ID] = ft
		writeJSON(w, 201, ft.Transfer)
	case r.Method == "GET" && path == "/inbox":
		me := f.auth(w, r)
		if me == nil {
			return
		}
		items := []Transfer{}
		for _, t := range f.transfers {
			if t.RecipientDeviceID == me.ID && (t.Status == "ready" || t.Status == "accepted") {
				items = append(items, t.Transfer)
			}
		}
		writeJSON(w, 200, TransferPage{Items: items})
	case strings.HasPrefix(path, "/transfers/"):
		f.handleTransfer(w, r, strings.TrimPrefix(path, "/transfers/"), now)
	default:
		writeErr(w, 404, "not_found", "unknown path")
	}
}

func (f *fakeServer) handleTransfer(w http.ResponseWriter, r *http.Request, rest string, now time.Time) {
	me := f.auth(w, r)
	if me == nil {
		return
	}
	parts := strings.Split(rest, "/")
	ft, ok := f.transfers[parts[0]]
	if !ok || (ft.SenderDeviceID != me.ID && ft.RecipientDeviceID != me.ID) {
		writeErr(w, 404, "transfer_not_found", "transfer not found")
		return
	}

	// /transfers/{id}
	if len(parts) == 1 && r.Method == "GET" {
		writeJSON(w, 200, ft.Transfer)
		return
	}
	// /transfers/{id}/{action}
	if len(parts) == 2 && r.Method == "POST" {
		switch parts[1] {
		case "complete":
			if ft.Status == "ready" || ft.Status == "accepted" {
				writeJSON(w, 200, ft.Transfer)
				return
			}
			if ft.Status != "uploading" {
				writeErr(w, 409, "invalid_state_transition", "not uploading")
				return
			}
			for _, file := range ft.Files {
				if len(ft.chunks[file.ID]) != file.ChunkCount {
					w.Header().Set("Content-Type", "application/json")
					w.WriteHeader(409)
					json.NewEncoder(w).Encode(map[string]any{"error": map[string]any{
						"code": "incomplete_upload", "message": "some chunks are missing",
						"details": map[string]any{"missing": []map[string]any{
							{"file_id": file.ID, "missing_chunks": file.ChunkCount - len(ft.chunks[file.ID])},
						}},
					}})
					return
				}
				data := f.assemble(ft, file)
				sum := sha256.Sum256(data)
				if hex.EncodeToString(sum[:]) != file.SHA256 {
					writeErr(w, 422, "file_hash_mismatch", "file hash mismatch")
					return
				}
			}
			ft.Status = "ready"
			ft.ReadyAt = &now
			expires := now.Add(7 * 24 * time.Hour)
			ft.ExpiresAt = &expires
			writeJSON(w, 200, ft.Transfer)
		case "accept":
			if ft.RecipientDeviceID != me.ID {
				writeErr(w, 404, "transfer_not_found", "transfer not found")
				return
			}
			if ft.Status == "ready" {
				ft.Status = "accepted"
			} else if ft.Status != "accepted" {
				writeErr(w, 409, "invalid_state_transition", "not ready")
				return
			}
			writeJSON(w, 200, ft.Transfer)
		case "reject":
			if ft.Status == "ready" {
				ft.Status = "rejected"
				ft.FinishedAt = &now
			} else if ft.Status != "rejected" {
				writeErr(w, 409, "invalid_state_transition", "not ready")
				return
			}
			writeJSON(w, 200, ft.Transfer)
		case "cancel":
			if ft.Status == "uploading" || ft.Status == "ready" {
				ft.Status = "cancelled"
				ft.FinishedAt = &now
			} else if ft.Status != "cancelled" {
				writeErr(w, 409, "invalid_state_transition", "cannot cancel")
				return
			}
			writeJSON(w, 200, ft.Transfer)
		case "ack":
			if ft.Status == "accepted" {
				ft.Status = "completed"
				ft.FinishedAt = &now
				ft.chunks = map[string]map[int][]byte{} // 删暂存
			} else if ft.Status != "completed" {
				writeErr(w, 409, "invalid_state_transition", "not accepted")
				return
			}
			writeJSON(w, 200, ft.Transfer)
		default:
			writeErr(w, 404, "not_found", "unknown action")
		}
		return
	}
	// /transfers/{id}/files/{fid}[/chunks/{i}|/content]
	if len(parts) >= 3 && parts[1] == "files" {
		var file *TransferFile
		for i := range ft.Files {
			if ft.Files[i].ID == parts[2] {
				file = &ft.Files[i]
			}
		}
		if file == nil {
			writeErr(w, 404, "file_not_found", "file not found")
			return
		}
		switch {
		case len(parts) == 3 && r.Method == "GET":
			bitmap := make([]byte, (file.ChunkCount+7)/8)
			for idx := range ft.chunks[file.ID] {
				bitmap[idx/8] |= 1 << uint(idx%8)
			}
			encoded := ""
			if file.ChunkCount > 0 {
				encoded = base64.StdEncoding.EncodeToString(bitmap)
			}
			writeJSON(w, 200, FileChunks{FileID: file.ID, Size: file.Size, ChunkSize: ft.ChunkSize,
				ChunkCount: file.ChunkCount, ReceivedChunks: len(ft.chunks[file.ID]), Bitmap: encoded})
		case len(parts) == 5 && parts[3] == "chunks" && r.Method == "PUT":
			index, err := strconv.Atoi(parts[4])
			if err != nil || index < 0 || index >= file.ChunkCount {
				writeErr(w, 400, "invalid_request", "chunk index out of range")
				return
			}
			if ft.Status != "uploading" {
				writeErr(w, 409, "invalid_state_transition", "not uploading")
				return
			}
			data, _ := io.ReadAll(r.Body)
			sum := sha256.Sum256(data)
			if f.failChunkOnce {
				f.failChunkOnce = false
				writeErr(w, 422, "chunk_hash_mismatch", "chunk hash mismatch")
				return
			}
			if hex.EncodeToString(sum[:]) != r.Header.Get("X-Chunk-Sha256") {
				writeErr(w, 422, "chunk_hash_mismatch", "chunk hash mismatch")
				return
			}
			ft.chunks[file.ID][index] = data
			writeJSON(w, 200, ChunkAck{FileID: file.ID, Index: index,
				ReceivedChunks: len(ft.chunks[file.ID]), ChunkCount: file.ChunkCount})
		case len(parts) == 4 && parts[3] == "content" && r.Method == "GET":
			if ft.Status != "accepted" {
				writeErr(w, 409, "invalid_state_transition", "not accepted")
				return
			}
			data := f.assemble(ft, *file)
			w.Header().Set("Content-Type", "application/octet-stream")
			w.Header().Set("ETag", `"`+file.SHA256+`"`)
			w.Write(data)
		default:
			writeErr(w, 404, "not_found", "unknown path")
		}
		return
	}
	writeErr(w, 404, "not_found", "unknown path")
}

func (f *fakeServer) assemble(ft *fakeTransfer, file TransferFile) []byte {
	var data []byte
	for i := 0; i < file.ChunkCount; i++ {
		data = append(data, ft.chunks[file.ID][i]...)
	}
	return data
}
