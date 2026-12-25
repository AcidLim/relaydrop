package store

import (
	"context"
	"crypto/rand"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	_ "modernc.org/sqlite" // 纯 Go SQLite 驱动，免 CGO（AGENT.md 技术选型）
)

// ErrNotFound 表示目标行不存在。调用方据此映射为协议的 404 类错误码，
// 不区分「不存在」与「不属于本账号」（protocol.md §1.2）。
var ErrNotFound = errors.New("store: not found")

// ErrUsernameTaken 表示建号时用户名已存在。
var ErrUsernameTaken = errors.New("store: username taken")

// User 是 users 表的一行。PasswordHash 是 Argon2id 的 PHC 编码字符串，
// 明文密码永不落库。
type User struct {
	ID           string
	Username     string
	PasswordHash string
	CreatedAt    time.Time
}

// Store 是 SQLite 访问层。T02 只建 users/devices 两张表；
// T03 在自己的文件里追加 transfers/transfer_files 的建表与访问，
// 通过 DB() 拿到同一个连接池，不要另开数据库文件。
type Store struct {
	db *sql.DB
}

// Open 打开（不存在则创建）SQLite 数据库文件并执行 T02 的建表迁移。
// path 为 ":memory:" 时使用内存库（仅测试用）。
func Open(path string) (*Store, error) {
	dsn := path
	if path != ":memory:" {
		if dir := filepath.Dir(path); dir != "." && dir != "" {
			if err := os.MkdirAll(dir, 0o700); err != nil {
				return nil, fmt.Errorf("store: create data dir: %w", err)
			}
		}
		// WAL 提升并发读；busy_timeout 避免偶发写冲突直接报错；
		// foreign_keys 必须显式打开，SQLite 默认关闭。
		dsn = "file:" + path + "?_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)&_pragma=foreign_keys(1)"
	}
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("store: open: %w", err)
	}
	// 单连接串行化所有访问：目标部署是 2 核 2G 小服务器，
	// 写并发极低，串行化换来零 "database is locked" 与简单的心智模型。
	db.SetMaxOpenConns(1)
	s := &Store{db: db}
	if err := s.migrateAuth(context.Background()); err != nil {
		_ = db.Close()
		return nil, err
	}
	return s, nil
}

// DB 返回底层连接池，供 T03 等后续模块在同一数据库上追加自己的表。
func (s *Store) DB() *sql.DB { return s.db }

// Close 关闭数据库。
func (s *Store) Close() error { return s.db.Close() }

// migrateAuth 建 users/devices 表。全部 IF NOT EXISTS，重复启动幂等；
// 没有引入迁移框架，后续表结构变更由对应任务以同样方式追加。
func (s *Store) migrateAuth(ctx context.Context) error {
	const schema = `
CREATE TABLE IF NOT EXISTS users (
	id            TEXT PRIMARY KEY,
	username      TEXT NOT NULL UNIQUE,
	password_hash TEXT NOT NULL,
	created_at    TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS devices (
	id           TEXT PRIMARY KEY,
	user_id      TEXT NOT NULL REFERENCES users(id),
	name         TEXT NOT NULL,
	platform     TEXT NOT NULL,
	app_version  TEXT NOT NULL DEFAULT '',
	token_hash   TEXT,
	last_seen_at TEXT NOT NULL,
	created_at   TEXT NOT NULL,
	revoked_at   TEXT
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_devices_token_hash
	ON devices(token_hash) WHERE token_hash IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_devices_user
	ON devices(user_id, revoked_at, created_at);
`
	if _, err := s.db.ExecContext(ctx, schema); err != nil {
		return fmt.Errorf("store: migrate users/devices: %w", err)
	}
	return nil
}

// CreateUser 插入新用户。u.ID 为空时自动生成 UUIDv4。
func (s *Store) CreateUser(ctx context.Context, u User) (User, error) {
	if u.ID == "" {
		id, err := newUUID()
		if err != nil {
			return User{}, err
		}
		u.ID = id
	}
	if u.CreatedAt.IsZero() {
		u.CreatedAt = time.Now().UTC()
	}
	_, err := s.db.ExecContext(ctx,
		`INSERT INTO users(id, username, password_hash, created_at) VALUES(?, ?, ?, ?)`,
		u.ID, u.Username, u.PasswordHash, formatTime(u.CreatedAt))
	if err != nil {
		if isUniqueViolation(err) {
			return User{}, ErrUsernameTaken
		}
		return User{}, fmt.Errorf("store: create user: %w", err)
	}
	return u, nil
}

// UserByUsername 按用户名查用户，不存在返回 ErrNotFound。
func (s *Store) UserByUsername(ctx context.Context, username string) (User, error) {
	row := s.db.QueryRowContext(ctx,
		`SELECT id, username, password_hash, created_at FROM users WHERE username = ?`, username)
	var u User
	var created string
	if err := row.Scan(&u.ID, &u.Username, &u.PasswordHash, &created); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return User{}, ErrNotFound
		}
		return User{}, fmt.Errorf("store: user by username: %w", err)
	}
	u.CreatedAt = parseTime(created)
	return u, nil
}

// newUUID 生成 UUIDv4 字符串（protocol.md §1.1），只用标准库。
func newUUID() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", fmt.Errorf("store: generate uuid: %w", err)
	}
	b[6] = (b[6] & 0x0f) | 0x40 // version 4
	b[8] = (b[8] & 0x3f) | 0x80 // variant 10xx
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16]), nil
}

// formatTime/parseTime：库内时间统一存 UTC RFC3339Nano 文本。
// 同为 UTC 时字典序与时间序一致，可直接 ORDER BY。
func formatTime(t time.Time) string {
	return t.UTC().Format(time.RFC3339Nano)
}

func parseTime(s string) time.Time {
	t, err := time.Parse(time.RFC3339Nano, s)
	if err != nil {
		// 库内时间只由 formatTime 写入；解析失败说明数据损坏，
		// 返回零值让上层表现为「离线/很旧」，而不是崩溃。
		return time.Time{}
	}
	return t.UTC()
}

func isUniqueViolation(err error) bool {
	// modernc.org/sqlite 的错误文本包含 "UNIQUE constraint failed"。
	// 不引驱动的错误类型做类型断言，避免 store 之外感知驱动细节。
	return err != nil && strings.Contains(err.Error(), "UNIQUE constraint failed")
}
