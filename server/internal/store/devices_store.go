package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"time"
)

// Device 是 devices 表的一行。TokenHash 是 device_token 的 SHA-256
// 十六进制哈希，明文 token 只在绑定响应中出现一次（protocol.md §1.2）；
// 解绑后 TokenHash 置空、RevokedAt 置位，行保留作审计，不物理删除。
type Device struct {
	ID         string
	UserID     string
	Name       string
	Platform   string
	AppVersion string
	TokenHash  string
	LastSeenAt time.Time
	CreatedAt  time.Time
	RevokedAt  *time.Time
}

const deviceColumns = `id, user_id, name, platform, app_version,
	COALESCE(token_hash, ''), last_seen_at, created_at, revoked_at`

func scanDevice(row interface{ Scan(...any) error }) (Device, error) {
	var d Device
	var lastSeen, created string
	var revoked sql.NullString
	if err := row.Scan(&d.ID, &d.UserID, &d.Name, &d.Platform, &d.AppVersion,
		&d.TokenHash, &lastSeen, &created, &revoked); err != nil {
		return Device{}, err
	}
	d.LastSeenAt = parseTime(lastSeen)
	d.CreatedAt = parseTime(created)
	if revoked.Valid {
		t := parseTime(revoked.String)
		d.RevokedAt = &t
	}
	return d, nil
}

// CreateDevice 插入新设备。d.ID 为空时自动生成 UUIDv4。
func (s *Store) CreateDevice(ctx context.Context, d Device) (Device, error) {
	if d.ID == "" {
		id, err := newUUID()
		if err != nil {
			return Device{}, err
		}
		d.ID = id
	}
	now := time.Now().UTC()
	if d.CreatedAt.IsZero() {
		d.CreatedAt = now
	}
	if d.LastSeenAt.IsZero() {
		d.LastSeenAt = d.CreatedAt
	}
	_, err := s.db.ExecContext(ctx,
		`INSERT INTO devices(id, user_id, name, platform, app_version, token_hash,
			last_seen_at, created_at, revoked_at)
		 VALUES(?, ?, ?, ?, ?, ?, ?, ?, NULL)`,
		d.ID, d.UserID, d.Name, d.Platform, d.AppVersion, d.TokenHash,
		formatTime(d.LastSeenAt), formatTime(d.CreatedAt))
	if err != nil {
		return Device{}, fmt.Errorf("store: create device: %w", err)
	}
	return d, nil
}

// DeviceByTokenHash 按 token 哈希查未解绑设备（认证中间件用）。
// 已解绑设备的 token_hash 已置空，因此天然查不到、立即失效。
func (s *Store) DeviceByTokenHash(ctx context.Context, tokenHash string) (Device, error) {
	row := s.db.QueryRowContext(ctx,
		`SELECT `+deviceColumns+` FROM devices
		 WHERE token_hash = ? AND revoked_at IS NULL`, tokenHash)
	d, err := scanDevice(row)
	if errors.Is(err, sql.ErrNoRows) {
		return Device{}, ErrNotFound
	}
	if err != nil {
		return Device{}, fmt.Errorf("store: device by token hash: %w", err)
	}
	return d, nil
}

// DeviceByID 按 ID 查设备（含已解绑），不存在返回 ErrNotFound。
// 供 T03 校验接收设备状态（区分 device_not_found 与
// recipient_unavailable）使用；调用方必须自行校验 UserID 归属。
func (s *Store) DeviceByID(ctx context.Context, id string) (Device, error) {
	row := s.db.QueryRowContext(ctx,
		`SELECT `+deviceColumns+` FROM devices WHERE id = ?`, id)
	d, err := scanDevice(row)
	if errors.Is(err, sql.ErrNoRows) {
		return Device{}, ErrNotFound
	}
	if err != nil {
		return Device{}, fmt.Errorf("store: device by id: %w", err)
	}
	return d, nil
}

// ListDevicesByUser 返回账号下未解绑的全部设备，按 created_at 升序
// （protocol.md §3.2）。
func (s *Store) ListDevicesByUser(ctx context.Context, userID string) ([]Device, error) {
	rows, err := s.db.QueryContext(ctx,
		`SELECT `+deviceColumns+` FROM devices
		 WHERE user_id = ? AND revoked_at IS NULL
		 ORDER BY created_at ASC, id ASC`, userID)
	if err != nil {
		return nil, fmt.Errorf("store: list devices: %w", err)
	}
	defer rows.Close()
	var out []Device
	for rows.Next() {
		d, err := scanDevice(rows)
		if err != nil {
			return nil, fmt.Errorf("store: scan device: %w", err)
		}
		out = append(out, d)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("store: list devices: %w", err)
	}
	return out, nil
}

// TouchDevice 刷新 last_seen_at（心跳与任意带有效 token 的请求）。
func (s *Store) TouchDevice(ctx context.Context, deviceID string, at time.Time) error {
	_, err := s.db.ExecContext(ctx,
		`UPDATE devices SET last_seen_at = ? WHERE id = ? AND revoked_at IS NULL`,
		formatTime(at), deviceID)
	if err != nil {
		return fmt.Errorf("store: touch device: %w", err)
	}
	return nil
}

// RevokeDevice 解绑设备：标记 revoked_at 并作废 token 哈希。
// 只允许解绑本账号设备；目标不存在、不属于本账号或已解绑都返回
// ErrNotFound（上层映射 404 device_not_found，不泄露存在性）。
//
// 若 transfers 表已存在（T03 落地后），同一事务内把涉及该设备的
// 未完成传输（uploading/ready/accepted）转 cancelled
// （protocol.md §3.4 语义 2）；暂存文件清理由 httpapi 的
// OnDeviceRevoked 钩子 / T03 的孤儿文件回收负责。
func (s *Store) RevokeDevice(ctx context.Context, userID, deviceID string, at time.Time) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("store: revoke begin: %w", err)
	}
	defer tx.Rollback() //nolint:errcheck // 提交后 Rollback 返回 ErrTxDone，忽略

	res, err := tx.ExecContext(ctx,
		`UPDATE devices SET revoked_at = ?, token_hash = NULL
		 WHERE id = ? AND user_id = ? AND revoked_at IS NULL`,
		formatTime(at), deviceID, userID)
	if err != nil {
		return fmt.Errorf("store: revoke device: %w", err)
	}
	n, err := res.RowsAffected()
	if err != nil {
		return fmt.Errorf("store: revoke rows affected: %w", err)
	}
	if n == 0 {
		return ErrNotFound
	}

	if exists, err := tableExists(ctx, tx, "transfers"); err != nil {
		return err
	} else if exists {
		if _, err := tx.ExecContext(ctx,
			`UPDATE transfers SET status = 'cancelled', finished_at = ?
			 WHERE (sender_device_id = ? OR recipient_device_id = ?)
			   AND status IN ('uploading', 'ready', 'accepted')`,
			formatTime(at), deviceID, deviceID); err != nil {
			return fmt.Errorf("store: cancel transfers of revoked device: %w", err)
		}
	}
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("store: revoke commit: %w", err)
	}
	return nil
}

// CountInboxPending 统计本机收件箱 ready 状态传输数
// （protocol.md §3.3 心跳的 inbox_pending_count）。
// transfers 表尚不存在（T03 未落地）时返回 0。
func (s *Store) CountInboxPending(ctx context.Context, deviceID string) (int, error) {
	exists, err := tableExists(ctx, s.db, "transfers")
	if err != nil {
		return 0, err
	}
	if !exists {
		return 0, nil
	}
	var n int
	err = s.db.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM transfers
		 WHERE recipient_device_id = ? AND status = 'ready'`, deviceID).Scan(&n)
	if err != nil {
		return 0, fmt.Errorf("store: count inbox pending: %w", err)
	}
	return n, nil
}

type querier interface {
	QueryRowContext(ctx context.Context, query string, args ...any) *sql.Row
}

func tableExists(ctx context.Context, q querier, name string) (bool, error) {
	var n int
	err := q.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?`,
		name).Scan(&n)
	if err != nil {
		return false, fmt.Errorf("store: check table %s: %w", name, err)
	}
	return n > 0, nil
}
