package store

import (
	"context"
	"database/sql"
	"encoding/base64"
	"errors"
	"fmt"
	"strings"
	"time"
)

// 本文件由 T03 维护：transfers / transfer_files 两张表的迁移与访问。
// 列名与 AGENT.md §3 数据模型一致（sender_device_id / recipient_device_id /
// status / finished_at 等），T02 的心跳计数与解绑取消 SQL 依赖这些列名。
// 时间列为 UTC RFC3339 秒级文本（与协议一致，字典序即时间序）。

// ErrQuotaExceeded 表示创建传输时预留后将超过账号配额。
var ErrQuotaExceeded = errors.New("store: quota exceeded")

// ErrTransferNotFound 表示记录不存在。
var ErrTransferNotFound = errors.New("store: not found")

// ErrIdempotencyConflict 表示 (sender_device_id, idempotency_key)
// 已被另一笔传输占用（并发重复创建时后到者命中唯一索引，protocol §5.1）。
var ErrIdempotencyConflict = errors.New("store: idempotency key conflict")

// TransferRecord 是 transfers 表一行。
type TransferRecord struct {
	ID                 string
	UserID             string
	SenderDeviceID     string
	RecipientDeviceID  string
	SenderNameSnapshot string
	Type               string
	Message            *string
	Status             string
	TotalSize          int64
	ChunkSize          int64
	CreatedAt          time.Time
	ReadyAt            *time.Time
	ExpiresAt          time.Time
	FinishedAt         *time.Time
	// IdempotencyKey 是创建时的 Idempotency-Key（protocol §5.1），
	// 未提供时为 nil；与 SenderDeviceID 组成唯一约束。
	IdempotencyKey *string
	Files          []TransferFileRecord
}

// TransferFileRecord 是 transfer_files 表一行。
type TransferFileRecord struct {
	ID             string
	TransferID     string
	Name           string
	Size           int64
	SHA256         string
	Mime           *string
	StorageKey     string
	ReceivedChunks []byte // 块位图，格式见 protocol §5.4
	CreatedAt      time.Time
}

// TransferStore 访问 transfers 相关表。db 与 T02 共用同一 SQLite 文件，
// 由装配层传入（store.DB() 取得的 *sql.DB）。
type TransferStore struct {
	db *sql.DB
}

// NewTransferStore 用已有连接创建访问层。
func NewTransferStore(db *sql.DB) *TransferStore {
	return &TransferStore{db: db}
}

// DB 返回底层连接，供装配层与 T02 共用。
func (s *TransferStore) DB() *sql.DB { return s.db }

const transfersSchema = `
CREATE TABLE IF NOT EXISTS transfers (
	id TEXT PRIMARY KEY,
	user_id TEXT NOT NULL,
	sender_device_id TEXT NOT NULL,
	recipient_device_id TEXT NOT NULL,
	sender_name_snapshot TEXT NOT NULL,
	type TEXT NOT NULL DEFAULT 'files',
	message TEXT,
	status TEXT NOT NULL,
	total_size INTEGER NOT NULL,
	chunk_size INTEGER NOT NULL,
	created_at TEXT NOT NULL,
	ready_at TEXT,
	expires_at TEXT NOT NULL,
	finished_at TEXT,
	idempotency_key TEXT
);
CREATE INDEX IF NOT EXISTS idx_transfers_recipient_status
	ON transfers(recipient_device_id, status, ready_at);
CREATE INDEX IF NOT EXISTS idx_transfers_sender_created
	ON transfers(sender_device_id, created_at);
CREATE INDEX IF NOT EXISTS idx_transfers_recipient_created
	ON transfers(recipient_device_id, created_at);
CREATE INDEX IF NOT EXISTS idx_transfers_user_status
	ON transfers(user_id, status);
CREATE INDEX IF NOT EXISTS idx_transfers_status_expires
	ON transfers(status, expires_at);
CREATE TABLE IF NOT EXISTS transfer_files (
	id TEXT PRIMARY KEY,
	transfer_id TEXT NOT NULL REFERENCES transfers(id),
	name TEXT NOT NULL,
	size INTEGER NOT NULL,
	sha256 TEXT NOT NULL,
	mime TEXT,
	storage_key TEXT NOT NULL,
	received_chunks BLOB NOT NULL DEFAULT X'',
	created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_transfer_files_transfer
	ON transfer_files(transfer_id);
`

// MigrateTransfers 建表（幂等）。装配时在 T02 的迁移之后或之前调用均可。
// 协议 1.1 起 transfers 多一列 idempotency_key：旧库（1.0 建的表）
// 在此补列，再建唯一索引；新库建表语句已含该列，补列步骤自动跳过。
func (s *TransferStore) MigrateTransfers(ctx context.Context) error {
	if _, err := s.db.ExecContext(ctx, transfersSchema); err != nil {
		return fmt.Errorf("store: migrate transfers: %w", err)
	}
	has, err := s.hasColumn(ctx, "transfers", "idempotency_key")
	if err != nil {
		return err
	}
	if !has {
		if _, err := s.db.ExecContext(ctx,
			`ALTER TABLE transfers ADD COLUMN idempotency_key TEXT`); err != nil {
			return fmt.Errorf("store: migrate transfers add idempotency_key: %w", err)
		}
	}
	// 同一发送设备 + 同一 key 只允许一笔传输（protocol §5.1）；
	// 部分索引使未带 key 的传输（NULL）互不影响。
	if _, err := s.db.ExecContext(ctx, `
		CREATE UNIQUE INDEX IF NOT EXISTS idx_transfers_sender_idempotency
		ON transfers(sender_device_id, idempotency_key)
		WHERE idempotency_key IS NOT NULL`); err != nil {
		return fmt.Errorf("store: migrate transfers idempotency index: %w", err)
	}
	return nil
}

func (s *TransferStore) hasColumn(ctx context.Context, table, column string) (bool, error) {
	rows, err := s.db.QueryContext(ctx, `PRAGMA table_info(`+table+`)`)
	if err != nil {
		return false, fmt.Errorf("store: table_info %s: %w", table, err)
	}
	defer rows.Close()
	for rows.Next() {
		var cid int
		var name, typ string
		var notNull, pk int
		var dflt sql.NullString
		if err := rows.Scan(&cid, &name, &typ, &notNull, &dflt, &pk); err != nil {
			return false, fmt.Errorf("store: scan table_info: %w", err)
		}
		if name == column {
			return true, nil
		}
	}
	return false, rows.Err()
}

func fmtTime(t time.Time) string {
	return t.UTC().Format("2006-01-02T15:04:05Z")
}

func parseTransferTime(s string) time.Time {
	t, _ := time.Parse("2006-01-02T15:04:05Z", s)
	return t
}

func parseTransferTimePtr(ns sql.NullString) *time.Time {
	if !ns.Valid {
		return nil
	}
	t := parseTransferTime(ns.String)
	return &t
}

// CreateTransfer 在一个事务内校验配额并插入传输与文件行。
// 配额按账号计：未完成传输（uploading/ready/accepted）的 total_size 之和
// 加本次不得超过 quota（protocol §7.1，创建时全额预留防超卖）。
func (s *TransferStore) CreateTransfer(ctx context.Context, tr *TransferRecord, quota int64) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("store: begin: %w", err)
	}
	defer tx.Rollback()

	var used sql.NullInt64
	err = tx.QueryRowContext(ctx, `
		SELECT SUM(total_size) FROM transfers
		WHERE user_id = ? AND status IN ('uploading','ready','accepted')`,
		tr.UserID).Scan(&used)
	if err != nil {
		return fmt.Errorf("store: quota sum: %w", err)
	}
	if used.Int64+tr.TotalSize > quota {
		return ErrQuotaExceeded
	}

	_, err = tx.ExecContext(ctx, `
		INSERT INTO transfers (id, user_id, sender_device_id, recipient_device_id,
			sender_name_snapshot, type, message, status, total_size, chunk_size,
			created_at, ready_at, expires_at, finished_at, idempotency_key)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, NULL, ?)`,
		tr.ID, tr.UserID, tr.SenderDeviceID, tr.RecipientDeviceID,
		tr.SenderNameSnapshot, tr.Type, tr.Message, tr.Status, tr.TotalSize,
		tr.ChunkSize, fmtTime(tr.CreatedAt), fmtTime(tr.ExpiresAt),
		tr.IdempotencyKey)
	if err != nil {
		if tr.IdempotencyKey != nil &&
			strings.Contains(err.Error(), "UNIQUE constraint failed") {
			return ErrIdempotencyConflict
		}
		return fmt.Errorf("store: insert transfer: %w", err)
	}
	for _, f := range tr.Files {
		_, err = tx.ExecContext(ctx, `
			INSERT INTO transfer_files (id, transfer_id, name, size, sha256, mime,
				storage_key, received_chunks, created_at)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
			f.ID, tr.ID, f.Name, f.Size, f.SHA256, f.Mime, f.StorageKey,
			f.ReceivedChunks, fmtTime(f.CreatedAt))
		if err != nil {
			return fmt.Errorf("store: insert file: %w", err)
		}
	}
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("store: commit: %w", err)
	}
	return nil
}

const transferCols = `id, user_id, sender_device_id, recipient_device_id,
	sender_name_snapshot, type, message, status, total_size, chunk_size,
	created_at, ready_at, expires_at, finished_at`

func scanTransfer(row interface{ Scan(...any) error }) (*TransferRecord, error) {
	var tr TransferRecord
	var message sql.NullString
	var createdAt, expiresAt string
	var readyAt, finishedAt sql.NullString
	err := row.Scan(&tr.ID, &tr.UserID, &tr.SenderDeviceID, &tr.RecipientDeviceID,
		&tr.SenderNameSnapshot, &tr.Type, &message, &tr.Status, &tr.TotalSize,
		&tr.ChunkSize, &createdAt, &readyAt, &expiresAt, &finishedAt)
	if err != nil {
		return nil, err
	}
	if message.Valid {
		tr.Message = &message.String
	}
	tr.CreatedAt = parseTransferTime(createdAt)
	tr.ExpiresAt = parseTransferTime(expiresAt)
	tr.ReadyAt = parseTransferTimePtr(readyAt)
	tr.FinishedAt = parseTransferTimePtr(finishedAt)
	return &tr, nil
}

func (s *TransferStore) loadFiles(ctx context.Context, tr *TransferRecord) error {
	rows, err := s.db.QueryContext(ctx, `
		SELECT id, transfer_id, name, size, sha256, mime, storage_key,
			received_chunks, created_at
		FROM transfer_files WHERE transfer_id = ? ORDER BY rowid`, tr.ID)
	if err != nil {
		return fmt.Errorf("store: list files: %w", err)
	}
	defer rows.Close()
	tr.Files = []TransferFileRecord{}
	for rows.Next() {
		var f TransferFileRecord
		var mime sql.NullString
		var createdAt string
		if err := rows.Scan(&f.ID, &f.TransferID, &f.Name, &f.Size, &f.SHA256,
			&mime, &f.StorageKey, &f.ReceivedChunks, &createdAt); err != nil {
			return fmt.Errorf("store: scan file: %w", err)
		}
		if mime.Valid {
			f.Mime = &mime.String
		}
		f.CreatedAt = parseTransferTime(createdAt)
		if f.ReceivedChunks == nil {
			f.ReceivedChunks = []byte{}
		}
		tr.Files = append(tr.Files, f)
	}
	return rows.Err()
}

// GetTransfer 按 ID 取传输（含文件行）；不存在返回 ErrTransferNotFound。
func (s *TransferStore) GetTransfer(ctx context.Context, id string) (*TransferRecord, error) {
	tr, err := scanTransfer(s.db.QueryRowContext(ctx,
		`SELECT `+transferCols+` FROM transfers WHERE id = ?`, id))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrTransferNotFound
	}
	if err != nil {
		return nil, fmt.Errorf("store: get transfer: %w", err)
	}
	if err := s.loadFiles(ctx, tr); err != nil {
		return nil, err
	}
	return tr, nil
}

// GetTransferByIdempotencyKey 按（发送设备, Idempotency-Key）取已有传输
// （含文件行）；不存在返回 ErrTransferNotFound（protocol §5.1）。
func (s *TransferStore) GetTransferByIdempotencyKey(ctx context.Context,
	senderDeviceID, key string) (*TransferRecord, error) {
	tr, err := scanTransfer(s.db.QueryRowContext(ctx,
		`SELECT `+transferCols+` FROM transfers
		 WHERE sender_device_id = ? AND idempotency_key = ?`,
		senderDeviceID, key))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrTransferNotFound
	}
	if err != nil {
		return nil, fmt.Errorf("store: get transfer by idempotency key: %w", err)
	}
	if err := s.loadFiles(ctx, tr); err != nil {
		return nil, err
	}
	return tr, nil
}

// Transition 原子地把传输从 from 中任一状态转到 to（乐观并发控制，
// protocol §10.9）。readyAt/expiresAt/finishedAt 非 nil 时一并更新。
// 返回是否实际发生了转换。
func (s *TransferStore) Transition(ctx context.Context, id string, from []string, to string,
	readyAt, expiresAt, finishedAt *time.Time) (bool, error) {
	placeholders := strings.TrimSuffix(strings.Repeat("?,", len(from)), ",")
	query := `UPDATE transfers SET status = ?`
	args := []any{to}
	if readyAt != nil {
		query += `, ready_at = ?`
		args = append(args, fmtTime(*readyAt))
	}
	if expiresAt != nil {
		query += `, expires_at = ?`
		args = append(args, fmtTime(*expiresAt))
	}
	if finishedAt != nil {
		query += `, finished_at = ?`
		args = append(args, fmtTime(*finishedAt))
	}
	query += ` WHERE id = ? AND status IN (` + placeholders + `)`
	args = append(args, id)
	for _, st := range from {
		args = append(args, st)
	}
	res, err := s.db.ExecContext(ctx, query, args...)
	if err != nil {
		return false, fmt.Errorf("store: transition: %w", err)
	}
	n, err := res.RowsAffected()
	if err != nil {
		return false, fmt.Errorf("store: transition rows: %w", err)
	}
	return n > 0, nil
}

// UpdateReceivedChunks 保存文件块位图。
func (s *TransferStore) UpdateReceivedChunks(ctx context.Context, fileID string, bitmap []byte) error {
	_, err := s.db.ExecContext(ctx,
		`UPDATE transfer_files SET received_chunks = ? WHERE id = ?`, bitmap, fileID)
	if err != nil {
		return fmt.Errorf("store: update bitmap: %w", err)
	}
	return nil
}

// Cursor 是列表分页游标（不透明，对外 base64 编码）。
type Cursor struct {
	SortKey string // created_at 或 ready_at 的 RFC3339 文本
	ID      string
}

// EncodeCursor 编码游标。
func EncodeCursor(c Cursor) string {
	return base64.RawURLEncoding.EncodeToString([]byte(c.SortKey + "\n" + c.ID))
}

// DecodeCursor 解码游标；格式错误返回 error。
func DecodeCursor(s string) (Cursor, error) {
	raw, err := base64.RawURLEncoding.DecodeString(s)
	if err != nil {
		return Cursor{}, fmt.Errorf("store: bad cursor: %w", err)
	}
	parts := strings.SplitN(string(raw), "\n", 2)
	if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
		return Cursor{}, errors.New("store: bad cursor")
	}
	return Cursor{SortKey: parts[0], ID: parts[1]}, nil
}

// ListInbox 返回本机为接收方、ready/accepted 的传输，按 ready_at 倒序。
// 多取一行判断是否有下一页；next 为 nil 表示没有下一页。
func (s *TransferStore) ListInbox(ctx context.Context, recipientDeviceID string,
	limit int, cursor *Cursor) (items []*TransferRecord, next *Cursor, err error) {
	query := `SELECT ` + transferCols + ` FROM transfers
		WHERE recipient_device_id = ? AND status IN ('ready','accepted')`
	args := []any{recipientDeviceID}
	if cursor != nil {
		query += ` AND (ready_at < ? OR (ready_at = ? AND id < ?))`
		args = append(args, cursor.SortKey, cursor.SortKey, cursor.ID)
	}
	query += ` ORDER BY ready_at DESC, id DESC LIMIT ?`
	args = append(args, limit+1)
	return s.queryTransfers(ctx, query, args, limit, func(tr *TransferRecord) string {
		if tr.ReadyAt != nil {
			return fmtTime(*tr.ReadyAt)
		}
		return fmtTime(tr.CreatedAt)
	})
}

// ListByDevice 返回本机发送（role=sender）或接收（role=recipient）的传输，
// 可选按 status 过滤，按 created_at 倒序。
func (s *TransferStore) ListByDevice(ctx context.Context, deviceID, role, status string,
	limit int, cursor *Cursor) (items []*TransferRecord, next *Cursor, err error) {
	col := "sender_device_id"
	if role == "recipient" {
		col = "recipient_device_id"
	}
	query := `SELECT ` + transferCols + ` FROM transfers WHERE ` + col + ` = ?`
	args := []any{deviceID}
	if status != "" {
		query += ` AND status = ?`
		args = append(args, status)
	}
	if cursor != nil {
		query += ` AND (created_at < ? OR (created_at = ? AND id < ?))`
		args = append(args, cursor.SortKey, cursor.SortKey, cursor.ID)
	}
	query += ` ORDER BY created_at DESC, id DESC LIMIT ?`
	args = append(args, limit+1)
	return s.queryTransfers(ctx, query, args, limit, func(tr *TransferRecord) string {
		return fmtTime(tr.CreatedAt)
	})
}

func (s *TransferStore) queryTransfers(ctx context.Context, query string, args []any,
	limit int, sortKey func(*TransferRecord) string) ([]*TransferRecord, *Cursor, error) {
	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, nil, fmt.Errorf("store: list transfers: %w", err)
	}
	defer rows.Close()
	var items []*TransferRecord
	for rows.Next() {
		tr, err := scanTransfer(rows)
		if err != nil {
			return nil, nil, fmt.Errorf("store: scan transfer: %w", err)
		}
		items = append(items, tr)
	}
	if err := rows.Err(); err != nil {
		return nil, nil, err
	}
	var next *Cursor
	if len(items) > limit {
		items = items[:limit]
		last := items[len(items)-1]
		next = &Cursor{SortKey: sortKey(last), ID: last.ID}
	}
	for _, tr := range items {
		if err := s.loadFiles(ctx, tr); err != nil {
			return nil, nil, err
		}
	}
	if items == nil {
		items = []*TransferRecord{}
	}
	return items, next, nil
}

// ListExpired 返回 expires_at 已到期的未完成传输（供清理任务）。
func (s *TransferStore) ListExpired(ctx context.Context, now time.Time, limit int) ([]*TransferRecord, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT `+transferCols+` FROM transfers
		WHERE status IN ('uploading','ready','accepted') AND expires_at <= ?
		ORDER BY expires_at ASC LIMIT ?`, fmtTime(now), limit)
	if err != nil {
		return nil, fmt.Errorf("store: list expired: %w", err)
	}
	defer rows.Close()
	var items []*TransferRecord
	for rows.Next() {
		tr, err := scanTransfer(rows)
		if err != nil {
			return nil, fmt.Errorf("store: scan expired: %w", err)
		}
		items = append(items, tr)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	for _, tr := range items {
		if err := s.loadFiles(ctx, tr); err != nil {
			return nil, err
		}
	}
	return items, nil
}

// ActiveStorageKeys 返回全部未完成传输的 storage_key 集合（孤儿回收基准）。
func (s *TransferStore) ActiveStorageKeys(ctx context.Context) (map[string]bool, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT f.storage_key FROM transfer_files f
		JOIN transfers t ON t.id = f.transfer_id
		WHERE t.status IN ('uploading','ready','accepted')`)
	if err != nil {
		return nil, fmt.Errorf("store: active keys: %w", err)
	}
	defer rows.Close()
	keys := map[string]bool{}
	for rows.Next() {
		var k string
		if err := rows.Scan(&k); err != nil {
			return nil, fmt.Errorf("store: scan key: %w", err)
		}
		keys[k] = true
	}
	return keys, rows.Err()
}

// TransfersInvolvingDevice 返回涉及某设备的传输（activeOnly 时只含未完成）。
func (s *TransferStore) TransfersInvolvingDevice(ctx context.Context, deviceID string,
	activeOnly bool) ([]*TransferRecord, error) {
	query := `SELECT ` + transferCols + ` FROM transfers
		WHERE (sender_device_id = ? OR recipient_device_id = ?)`
	if activeOnly {
		query += ` AND status IN ('uploading','ready','accepted')`
	}
	rows, err := s.db.QueryContext(ctx, query, deviceID, deviceID)
	if err != nil {
		return nil, fmt.Errorf("store: transfers by device: %w", err)
	}
	defer rows.Close()
	var items []*TransferRecord
	for rows.Next() {
		tr, err := scanTransfer(rows)
		if err != nil {
			return nil, fmt.Errorf("store: scan transfer: %w", err)
		}
		items = append(items, tr)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	for _, tr := range items {
		if err := s.loadFiles(ctx, tr); err != nil {
			return nil, err
		}
	}
	return items, nil
}

// ExpireTransfer 在事务内条件更新到期传输（F-02 惰性过期）：
// 仅当状态仍在 from 中且 expires_at <= now 时转到 to 并写
// finished_at。返回受影响行数是否为 1——只有赢家负责后续的
// 事件推送、暂存删除与配额释放（配额按未完成状态求和，转
// 终态即自动释放）；并发输家读到终态后直接返回协议错误，
// 不重复处理。
func (s *TransferStore) ExpireTransfer(ctx context.Context, id string, from []string, to string, now time.Time) (bool, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return false, fmt.Errorf("store: begin expire: %w", err)
	}
	defer tx.Rollback()
	placeholders := strings.TrimSuffix(strings.Repeat("?,", len(from)), ",")
	args := []any{to, fmtTime(now), id}
	for _, st := range from {
		args = append(args, st)
	}
	args = append(args, fmtTime(now))
	res, err := tx.ExecContext(ctx,
		`UPDATE transfers SET status = ?, finished_at = ?
		 WHERE id = ? AND status IN (`+placeholders+`) AND expires_at <= ?`,
		args...)
	if err != nil {
		return false, fmt.Errorf("store: expire transfer: %w", err)
	}
	n, err := res.RowsAffected()
	if err != nil {
		return false, fmt.Errorf("store: expire rows: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return false, fmt.Errorf("store: commit expire: %w", err)
	}
	return n == 1, nil
}
