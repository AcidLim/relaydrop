package transfers

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/AcidLim/relaydrop/server/internal/storage"
	"github.com/AcidLim/relaydrop/server/internal/store"
)

// Service 实现传输状态机（protocol §5/§6）。
type Service struct {
	store   *store.TransferStore
	storage storage.Storage
	devices DeviceDirectory
	cfg     Config
	now     func() time.Time
	logger  *slog.Logger

	// locks 按 transfer ID 串行化同一传输的写操作（块上传/状态转换），
	// 避免位图与状态竞态。条目不回收：每传输一个小对象，可接受。
	locks sync.Map // string -> *sync.Mutex

	// onExpired 在惰性过期/清理真正完成状态转换后回调（装配层
	// 接 WebSocket 推送）；只有条件更新赢家会触发，见 F-02。
	onExpired func(tr *store.TransferRecord)
}

// ExpiryEvent 是过期转换完成后的通知载荷。
type ExpiryEvent struct {
	TransferID        string
	Status            string
	SenderDeviceID    string
	RecipientDeviceID string
}

// NewService 创建传输服务。devices 为 nil 时用 store 的默认实现
// （直查 T02 的 devices 表）。
func NewService(st *store.TransferStore, stg storage.Storage, devices DeviceDirectory, cfg Config) *Service {
	if devices == nil {
		devices = st
	}
	return &Service{
		store:   st,
		storage: stg,
		devices: devices,
		cfg:     cfg,
		now:     time.Now,
		logger:  slog.Default(),
	}
}

// SetClock 注入时钟（测试用假时钟）。
func (s *Service) SetClock(now func() time.Time) { s.now = now }

// SetExpiryNotifier 注入过期事件回调（装配层接推送；可为 nil）。
// 回调在事务提交、暂存删除之后调用，参数为已转终态的记录。
func (s *Service) SetExpiryNotifier(fn func(ExpiryEvent)) {
	if fn == nil {
		s.onExpired = nil
		return
	}
	s.onExpired = func(tr *store.TransferRecord) {
		fn(ExpiryEvent{
			TransferID:        tr.ID,
			Status:            tr.Status,
			SenderDeviceID:    tr.SenderDeviceID,
			RecipientDeviceID: tr.RecipientDeviceID,
		})
	}
}

// expireIfDueLocked 做惰性过期检查（F-02），调用方须已持有该
// 传输的锁。已终态或未到期直接返回 false。到期时走事务内
// 条件更新：只有受影响行数=1 的赢家删除暂存、释放配额（转
// 终态即自动释放）并推送事件；输家不重复处理，tr 状态保持
// 原样由调用方按当前状态返回协议错误。删文件失败只记结构化
// 日志，不阻塞返回，后台孤儿回收兜底。过期判定以服务端
// 系统时钟为准（s.now）。
func (s *Service) expireIfDueLocked(ctx context.Context, tr *store.TransferRecord) (bool, error) {
	if IsTerminal(tr.Status) {
		return false, nil
	}
	now := s.now().UTC()
	if tr.ExpiresAt.After(now) {
		return false, nil
	}
	to := StatusExpired
	from := []string{StatusReady, StatusAccepted}
	if tr.Status == StatusUploading {
		to = StatusCancelled
		from = []string{StatusUploading}
	}
	ok, err := s.store.ExpireTransfer(ctx, tr.ID, from, to, now)
	if err != nil {
		return false, err
	}
	if !ok {
		return false, nil
	}
	tr.Status = to
	tr.FinishedAt = &now
	s.deleteStaging(ctx, tr)
	if s.onExpired != nil {
		s.onExpired(tr)
	}
	return true, nil
}

// expireIfDue 是 expireIfDueLocked 的带锁版本（读路径用）。
func (s *Service) expireIfDue(ctx context.Context, tr *store.TransferRecord) (bool, error) {
	unlock := s.lockTransfer(tr.ID)
	defer unlock()
	// 锁内重读，避免用过期快照判定。
	fresh, err := s.store.GetTransfer(ctx, tr.ID)
	if err != nil {
		return false, err
	}
	expired, err := s.expireIfDueLocked(ctx, fresh)
	if err != nil {
		return false, err
	}
	*tr = *fresh
	return expired, nil
}

// Config 返回当前限制配置（供 server-info 装配层读取）。
func (s *Service) Config() Config { return s.cfg }

func (s *Service) lockTransfer(id string) func() {
	m, _ := s.locks.LoadOrStore(id, &sync.Mutex{})
	mu := m.(*sync.Mutex)
	mu.Lock()
	return mu.Unlock
}

func newUUID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic(fmt.Sprintf("transfers: crypto/rand: %v", err))
	}
	b[6] = (b[6] & 0x0f) | 0x40 // version 4
	b[8] = (b[8] & 0x3f) | 0x80 // variant 10
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

// CleanFileName 按 protocol §1.4 清洗展示名。
func CleanFileName(name string) (string, error) {
	// 取 basename：去掉一切 / 与 \ 前缀部分。
	if i := strings.LastIndexAny(name, `/\`); i >= 0 {
		name = name[i+1:]
	}
	var b strings.Builder
	for _, r := range name {
		if r <= 0x1f || r == 0x7f {
			continue
		}
		b.WriteRune(r)
	}
	cleaned := strings.Trim(b.String(), " .")
	if cleaned == "" || len(cleaned) > 255 {
		return "", errInvalidRequest("invalid file name")
	}
	return cleaned, nil
}

func validSHA256Hex(s string) bool {
	if len(s) != 64 {
		return false
	}
	for _, c := range s {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

// negotiateChunkSize 按 protocol §5.2 夹取并向下取整到 256 KiB 整数倍。
func (s *Service) negotiateChunkSize(preferred *int64) int64 {
	if preferred == nil {
		return s.cfg.DefaultChunkSize
	}
	v := *preferred
	if v < s.cfg.MinChunkSize {
		v = s.cfg.MinChunkSize
	}
	if v > s.cfg.MaxChunkSize {
		v = s.cfg.MaxChunkSize
	}
	step := int64(256 << 10)
	if s.cfg.MinChunkSize < step {
		step = s.cfg.MinChunkSize // 测试用小分块配置
	}
	v = v / step * step
	if v < s.cfg.MinChunkSize {
		v = s.cfg.MinChunkSize
	}
	return v
}

// validIdempotencyKey 校验 Idempotency-Key 格式（protocol §5.1）：
// 1–128 字符，只含可见 ASCII（0x21–0x7E，无空白与控制字符）。
func validIdempotencyKey(key string) bool {
	if len(key) == 0 || len(key) > 128 {
		return false
	}
	for i := 0; i < len(key); i++ {
		if key[i] < 0x21 || key[i] > 0x7e {
			return false
		}
	}
	return true
}

// Create 创建传输（protocol §5.1）。校验顺序：接收设备 → 文件清单
// 合法性 → 大小与配额。配额在 store 事务内全额预留。
// 带 Idempotency-Key 时，同发送设备+同 key 已有传输则直接返回已有
// 传输（当前状态），不重复校验请求体、不重复预留配额。
func (s *Service) Create(ctx context.Context, p Principal, in CreateInput) (*Transfer, error) {
	if in.IdempotencyKey != "" {
		if !validIdempotencyKey(in.IdempotencyKey) {
			return nil, errInvalidRequest("invalid Idempotency-Key header")
		}
		existing, err := s.store.GetTransferByIdempotencyKey(ctx, p.DeviceID, in.IdempotencyKey)
		if err == nil {
			return toTransfer(existing), nil
		}
		if !errors.Is(err, store.ErrTransferNotFound) {
			return nil, err
		}
	}
	if in.RecipientDeviceID == "" {
		return nil, errInvalidRequest("recipient_device_id is required")
	}
	recipient, found, err := s.devices.LookupDeviceInAccount(ctx, p.UserID, in.RecipientDeviceID)
	if err != nil {
		return nil, err
	}
	if !found {
		return nil, &Error{Status: 404, Code: "device_not_found", Message: "device not found"}
	}
	if recipient.Revoked {
		return nil, &Error{Status: 409, Code: "recipient_unavailable", Message: "recipient device is unavailable"}
	}
	if in.RecipientDeviceID == p.DeviceID {
		return nil, &Error{Status: 422, Code: "cannot_send_to_self", Message: "cannot send to self"}
	}

	typ := in.Type
	if typ == "" {
		typ = "files"
	}
	if typ != "files" {
		// text 传输第一版未启用（features.text_transfer=false）。
		return nil, errInvalidRequest("unsupported transfer type")
	}
	if in.Message != nil && utf8.RuneCountInString(*in.Message) > 2000 {
		return nil, errInvalidRequest("message too long")
	}
	if len(in.Files) == 0 {
		return nil, errInvalidRequest("files must not be empty")
	}
	if len(in.Files) > s.cfg.MaxFilesPerTransfer {
		return nil, &Error{Status: 422, Code: "too_many_files", Message: "too many files"}
	}

	now := s.now().UTC()
	chunkSize := s.negotiateChunkSize(in.PreferredChunkSize)
	tr := &store.TransferRecord{
		ID:                 newUUID(),
		UserID:             p.UserID,
		SenderDeviceID:     p.DeviceID,
		RecipientDeviceID:  in.RecipientDeviceID,
		SenderNameSnapshot: p.DeviceName,
		Type:               typ,
		Message:            in.Message,
		Status:             StatusUploading,
		ChunkSize:          chunkSize,
		CreatedAt:          now,
		ExpiresAt:          now.Add(s.cfg.UploadTimeout),
	}
	var total int64
	for _, f := range in.Files {
		name, err := CleanFileName(f.Name)
		if err != nil {
			return nil, err
		}
		if f.Size < 0 {
			return nil, errInvalidRequest("file size must not be negative")
		}
		if !validSHA256Hex(f.SHA256) {
			return nil, errInvalidRequest("invalid sha256")
		}
		if f.Mime != nil && len(*f.Mime) > 255 {
			return nil, errInvalidRequest("invalid mime")
		}
		total += f.Size
		cc := chunkCount(f.Size, chunkSize)
		tr.Files = append(tr.Files, store.TransferFileRecord{
			ID:             newUUID(),
			TransferID:     tr.ID,
			Name:           name,
			Size:           f.Size,
			SHA256:         f.SHA256,
			Mime:           f.Mime,
			StorageKey:     newUUID(),
			ReceivedChunks: make([]byte, (cc+7)/8),
			CreatedAt:      now,
		})
	}
	for _, f := range in.Files {
		if f.Size > s.cfg.MaxFileSize {
			return nil, &Error{Status: 413, Code: "file_too_large", Message: "file too large"}
		}
	}
	if total > s.cfg.MaxTransferSize {
		return nil, &Error{Status: 413, Code: "transfer_too_large", Message: "transfer too large"}
	}
	tr.TotalSize = total
	if in.IdempotencyKey != "" {
		key := in.IdempotencyKey
		tr.IdempotencyKey = &key
	}

	if err := s.store.CreateTransfer(ctx, tr, s.cfg.StorageQuota); err != nil {
		if errors.Is(err, store.ErrQuotaExceeded) {
			return nil, &Error{Status: 507, Code: "quota_exceeded", Message: "storage quota exceeded"}
		}
		if errors.Is(err, store.ErrIdempotencyConflict) {
			// 并发重复创建：另一请求已抢先落库，返回那一笔。
			existing, gerr := s.store.GetTransferByIdempotencyKey(ctx, p.DeviceID, in.IdempotencyKey)
			if gerr == nil {
				return toTransfer(existing), nil
			}
			return nil, gerr
		}
		return nil, err
	}
	// DB 行先落（状态 uploading），再建暂存文件：孤儿回收以未完成传输的
	// key 集合为基准，不会误删刚创建的文件。
	for _, f := range tr.Files {
		if err := s.storage.Create(ctx, f.StorageKey, f.Size); err != nil {
			s.logger.Error("create staging file failed", "transfer_id", tr.ID, "err", err)
			// 回滚：取消传输释放配额，删已建暂存。
			now2 := s.now().UTC()
			_, _ = s.store.Transition(ctx, tr.ID, []string{StatusUploading}, StatusCancelled, nil, nil, &now2)
			s.deleteStaging(ctx, tr)
			return nil, errStorageUnavailable()
		}
	}
	return toTransfer(tr), nil
}

// getForParty 取传输并校验调用方是发送方或接收方；否则 404
// （protocol §6.2：同账号第三方也返回 404）。
func (s *Service) getForParty(ctx context.Context, p Principal, id string) (*store.TransferRecord, error) {
	tr, err := s.store.GetTransfer(ctx, id)
	if errors.Is(err, store.ErrTransferNotFound) {
		return nil, errTransferNotFound()
	}
	if err != nil {
		return nil, err
	}
	if tr.SenderDeviceID != p.DeviceID && tr.RecipientDeviceID != p.DeviceID {
		return nil, errTransferNotFound()
	}
	return tr, nil
}

func findFile(tr *store.TransferRecord, fileID string) *store.TransferFileRecord {
	for i := range tr.Files {
		if tr.Files[i].ID == fileID {
			return &tr.Files[i]
		}
	}
	return nil
}

// Get 取单个传输详情（protocol §6.2）。
func (s *Service) Get(ctx context.Context, p Principal, id string) (*Transfer, error) {
	tr, err := s.getForParty(ctx, p, id)
	if err != nil {
		return nil, err
	}
	if _, err := s.expireIfDue(ctx, tr); err != nil {
		return nil, err
	}
	return toTransfer(tr), nil
}

// Inbox 收件箱：本机为接收方且 ready/accepted（protocol §6.2）。
func (s *Service) Inbox(ctx context.Context, p Principal, limit int, cursor string) (*ListResult, error) {
	cur, err := decodeCursor(cursor)
	if err != nil {
		return nil, err
	}
	items, next, err := s.store.ListInbox(ctx, p.DeviceID, limit, cur)
	if err != nil {
		return nil, err
	}
	// 惰性过期（F-02）：到期项转 expired 并从收件箱剔除。
	kept := items[:0]
	for _, tr := range items {
		if _, err := s.expireIfDue(ctx, tr); err != nil {
			return nil, err
		}
		if tr.Status == StatusReady || tr.Status == StatusAccepted {
			kept = append(kept, tr)
		}
	}
	return toListResult(kept, next), nil
}

// List 发件/收件记录（protocol §6.2）。
func (s *Service) List(ctx context.Context, p Principal, role, status string, limit int, cursor string) (*ListResult, error) {
	if role != "sender" && role != "recipient" {
		return nil, errInvalidRequest("role must be sender or recipient")
	}
	if status != "" && !ValidStatus(status) {
		return nil, errInvalidRequest("invalid status")
	}
	cur, err := decodeCursor(cursor)
	if err != nil {
		return nil, err
	}
	items, next, err := s.store.ListByDevice(ctx, p.DeviceID, role, status, limit, cur)
	if err != nil {
		return nil, err
	}
	for _, tr := range items {
		if _, err := s.expireIfDue(ctx, tr); err != nil {
			return nil, err
		}
	}
	return toListResult(items, next), nil
}

func decodeCursor(cursor string) (*store.Cursor, error) {
	if cursor == "" {
		return nil, nil
	}
	c, err := store.DecodeCursor(cursor)
	if err != nil {
		return nil, errInvalidRequest("invalid cursor")
	}
	return &c, nil
}

func toListResult(items []*store.TransferRecord, next *store.Cursor) *ListResult {
	out := &ListResult{Items: []*Transfer{}}
	for _, tr := range items {
		out.Items = append(out.Items, toTransfer(tr))
	}
	if next != nil {
		enc := store.EncodeCursor(*next)
		out.NextCursor = &enc
	}
	return out
}

// UploadChunk 上传一块（protocol §5.3）。仅发送设备、仅 uploading 状态。
// 重复 PUT 同一块幂等；内容不同但哈希自洽时以最后一次为准覆盖。
func (s *Service) UploadChunk(ctx context.Context, p Principal, transferID, fileID string,
	index int64, chunkSHA256 string, body io.Reader) (*ChunkResult, error) {
	if !validSHA256Hex(chunkSHA256) {
		return nil, errInvalidRequest("missing or invalid X-Chunk-Sha256")
	}
	unlock := s.lockTransfer(transferID)
	defer unlock()

	tr, err := s.getForParty(ctx, p, transferID)
	if err != nil {
		return nil, err
	}
	if tr.SenderDeviceID != p.DeviceID {
		return nil, errTransferNotFound()
	}
	f := findFile(tr, fileID)
	if f == nil {
		return nil, errFileNotFound()
	}
	if _, err := s.expireIfDueLocked(ctx, tr); err != nil {
		return nil, err
	}
	if tr.Status != StatusUploading {
		return nil, errInvalidState()
	}
	cc := chunkCount(f.Size, tr.ChunkSize)
	if index < 0 || index >= cc {
		return nil, errInvalidRequest("chunk index out of range")
	}
	offset := index * tr.ChunkSize
	length := tr.ChunkSize
	if rem := f.Size - offset; rem < length {
		length = rem
	}
	err = s.storage.WriteChunk(ctx, f.StorageKey, offset, length, chunkSHA256, body)
	if errors.Is(err, storage.ErrSizeMismatch) {
		return nil, errInvalidRequest("chunk length mismatch")
	}
	if errors.Is(err, storage.ErrHashMismatch) {
		return nil, &Error{Status: 422, Code: "chunk_hash_mismatch", Message: "chunk hash mismatch"}
	}
	if err != nil {
		s.logger.Error("write chunk failed", "transfer_id", tr.ID, "err", err)
		return nil, errStorageUnavailable()
	}
	bitmap := f.ReceivedChunks
	if int64(len(bitmap)) < (cc+7)/8 {
		bitmap = append(bitmap, make([]byte, (cc+7)/8-int64(len(bitmap)))...)
	}
	bitmap[index/8] |= 1 << (index % 8)
	if err := s.store.UpdateReceivedChunks(ctx, f.ID, bitmap); err != nil {
		return nil, err
	}
	return &ChunkResult{
		FileID:         f.ID,
		Index:          index,
		ReceivedChunks: countBits(bitmap, cc),
		ChunkCount:     cc,
	}, nil
}

func countBits(bitmap []byte, cc int64) int64 {
	var n int64
	for i := int64(0); i < cc; i++ {
		if int(i/8) < len(bitmap) && bitmap[i/8]&(1<<(i%8)) != 0 {
			n++
		}
	}
	return n
}

// FileProgress 查询已收到的块位图（protocol §5.4）。收发双方均可。
func (s *Service) FileProgress(ctx context.Context, p Principal, transferID, fileID string) (*FileProgress, error) {
	tr, err := s.getForParty(ctx, p, transferID)
	if err != nil {
		return nil, err
	}
	f := findFile(tr, fileID)
	if f == nil {
		return nil, errFileNotFound()
	}
	cc := chunkCount(f.Size, tr.ChunkSize)
	bitmap := make([]byte, (cc+7)/8)
	copy(bitmap, f.ReceivedChunks)
	// 超出 chunk_count 的高位恒为 0。
	if cc%8 != 0 && len(bitmap) > 0 {
		bitmap[len(bitmap)-1] &= byte((1 << (cc % 8)) - 1)
	}
	return &FileProgress{
		FileID:         f.ID,
		Size:           f.Size,
		ChunkSize:      tr.ChunkSize,
		ChunkCount:     cc,
		ReceivedChunks: countBits(bitmap, cc),
		Bitmap:         base64.StdEncoding.EncodeToString(bitmap),
	}, nil
}

// Complete 完成上传（protocol §5.5）。块未齐 409 incomplete_upload；
// 整文件哈希不符 422 file_hash_mismatch 且状态保持 uploading（客户端
// 查位图重传可疑块后重试）；ready/accepted 时重复调用幂等返回 200。
func (s *Service) Complete(ctx context.Context, p Principal, transferID string) (*Transfer, error) {
	unlock := s.lockTransfer(transferID)
	defer unlock()
	return s.completeLocked(ctx, p, transferID)
}

func (s *Service) completeLocked(ctx context.Context, p Principal, transferID string) (*Transfer, error) {

	tr, err := s.getForParty(ctx, p, transferID)
	if err != nil {
		return nil, err
	}
	if tr.SenderDeviceID != p.DeviceID {
		return nil, errTransferNotFound()
	}
	if _, err := s.expireIfDueLocked(ctx, tr); err != nil {
		return nil, err
	}
	switch tr.Status {
	case StatusReady, StatusAccepted:
		return toTransfer(tr), nil
	case StatusUploading:
	default:
		return nil, errInvalidState()
	}

	type missingEntry struct {
		FileID        string `json:"file_id"`
		MissingChunks int64  `json:"missing_chunks"`
	}
	var missing []missingEntry
	for _, f := range tr.Files {
		cc := chunkCount(f.Size, tr.ChunkSize)
		if got := countBits(f.ReceivedChunks, cc); got < cc {
			missing = append(missing, missingEntry{FileID: f.ID, MissingChunks: cc - got})
		}
	}
	if len(missing) > 0 {
		return nil, &Error{
			Status:  409,
			Code:    "incomplete_upload",
			Message: "some chunks are missing",
			Details: map[string]any{"missing": missing},
		}
	}
	for _, f := range tr.Files {
		size, sum, err := s.storage.Hash(ctx, f.StorageKey)
		if err != nil {
			s.logger.Error("hash staging file failed", "transfer_id", tr.ID, "err", err)
			return nil, errStorageUnavailable()
		}
		if size != f.Size || sum != f.SHA256 {
			return nil, &Error{
				Status:  422,
				Code:    "file_hash_mismatch",
				Message: "file hash mismatch",
				Details: map[string]any{
					"file_id":         f.ID,
					"expected_sha256": f.SHA256,
					"actual_sha256":   sum,
					"expected_size":   f.Size,
					"actual_size":     size,
				},
			}
		}
	}
	now := s.now().UTC()
	expires := now.Add(s.cfg.Retention)
	ok, err := s.store.Transition(ctx, tr.ID, []string{StatusUploading}, StatusReady, &now, &expires, nil)
	if err != nil {
		return nil, err
	}
	if !ok {
		// 并发下状态已变：按当前状态重新判定幂等/冲突。
		return s.completeLocked(ctx, p, transferID)
	}
	tr.Status = StatusReady
	tr.ReadyAt = &now
	tr.ExpiresAt = expires
	return toTransfer(tr), nil
}

// transition 是 accept/reject/cancel/ack 的共同实现（protocol §6.1 幂等表）。
// role 为 "sender" 或 "recipient"：角色不符返回 404（不泄露）。
func (s *Service) transition(ctx context.Context, p Principal, transferID, role string,
	from []string, to string) (*Transfer, error) {
	unlock := s.lockTransfer(transferID)
	defer unlock()
	return s.transitionLocked(ctx, p, transferID, role, from, to)
}

func (s *Service) transitionLocked(ctx context.Context, p Principal, transferID, role string,
	from []string, to string) (*Transfer, error) {

	tr, err := s.getForParty(ctx, p, transferID)
	if err != nil {
		return nil, err
	}
	if role == "sender" && tr.SenderDeviceID != p.DeviceID {
		return nil, errTransferNotFound()
	}
	if role == "recipient" && tr.RecipientDeviceID != p.DeviceID {
		return nil, errTransferNotFound()
	}
	if _, err := s.expireIfDueLocked(ctx, tr); err != nil {
		return nil, err
	}
	if tr.Status == to {
		return toTransfer(tr), nil // 幂等：已在目标状态
	}
	allowed := false
	for _, st := range from {
		if tr.Status == st {
			allowed = true
		}
	}
	if !allowed {
		return nil, errInvalidState()
	}
	now := s.now().UTC()
	var finishedAt *time.Time
	if IsTerminal(to) {
		finishedAt = &now
	}
	ok, err := s.store.Transition(ctx, tr.ID, from, to, nil, nil, finishedAt)
	if err != nil {
		return nil, err
	}
	if !ok {
		return s.transitionLocked(ctx, p, transferID, role, from, to)
	}
	tr.Status = to
	tr.FinishedAt = finishedAt
	if IsTerminal(to) {
		s.deleteStaging(ctx, tr)
	}
	return toTransfer(tr), nil
}

// Accept 接收方接受（ready → accepted，重复调用幂等）。
func (s *Service) Accept(ctx context.Context, p Principal, transferID string) (*Transfer, error) {
	return s.transition(ctx, p, transferID, "recipient", []string{StatusReady}, StatusAccepted)
}

// Reject 接收方拒收（仅 ready，重复调用幂等）。
func (s *Service) Reject(ctx context.Context, p Principal, transferID string) (*Transfer, error) {
	return s.transition(ctx, p, transferID, "recipient", []string{StatusReady}, StatusRejected)
}

// Cancel 发送方取消（uploading/ready，重复调用幂等）。
func (s *Service) Cancel(ctx context.Context, p Principal, transferID string) (*Transfer, error) {
	return s.transition(ctx, p, transferID, "sender", []string{StatusUploading, StatusReady}, StatusCancelled)
}

// Ack 接收方确认收妥（accepted → completed，重复调用幂等）。
func (s *Service) Ack(ctx context.Context, p Principal, transferID string) (*Transfer, error) {
	return s.transition(ctx, p, transferID, "recipient", []string{StatusAccepted}, StatusCompleted)
}

// Download 打开暂存文件供下载（protocol §6.4）。仅接收设备、仅 accepted。
// 调用方负责关闭返回的 reader。Range 处理在 httpapi 层。
func (s *Service) Download(ctx context.Context, p Principal, transferID, fileID string) (
	file File, content io.ReadSeekCloser, err error) {
	unlock := s.lockTransfer(transferID)
	defer unlock()
	tr, err := s.getForParty(ctx, p, transferID)
	if err != nil {
		return File{}, nil, err
	}
	if tr.RecipientDeviceID != p.DeviceID {
		return File{}, nil, errTransferNotFound()
	}
	f := findFile(tr, fileID)
	if f == nil {
		return File{}, nil, errFileNotFound()
	}
	if _, err := s.expireIfDueLocked(ctx, tr); err != nil {
		return File{}, nil, err
	}
	if tr.Status != StatusAccepted {
		return File{}, nil, errInvalidState()
	}
	rc, err := s.storage.Open(ctx, f.StorageKey)
	if err != nil {
		s.logger.Error("open staging file failed", "transfer_id", tr.ID, "err", err)
		return File{}, nil, errStorageUnavailable()
	}
	return File{
		ID:         f.ID,
		Name:       f.Name,
		Size:       f.Size,
		SHA256:     f.SHA256,
		Mime:       f.Mime,
		ChunkCount: chunkCount(f.Size, tr.ChunkSize),
	}, rc, nil
}

// deleteStaging 删除传输的全部暂存文件（幂等，失败仅记日志，
// 孤儿回收会兜底）。
func (s *Service) deleteStaging(ctx context.Context, tr *store.TransferRecord) {
	for _, f := range tr.Files {
		if err := s.storage.Delete(ctx, f.StorageKey); err != nil {
			s.logger.Error("delete staging file failed",
				"transfer_id", tr.ID, "err", err)
		}
	}
}
