package store_test

import (
	"context"
	"database/sql"
	"path/filepath"
	"testing"
	"time"

	_ "modernc.org/sqlite"

	"github.com/AcidLim/relaydrop/server/internal/store"
)

// 协议 1.1 迁移兼容：1.0 旧库的 transfers 表没有 idempotency_key 列，
// MigrateTransfers 应补列 + 建唯一索引，且旧数据可读、新传输可带 key 落库。
func TestMigrateTransfersOldDatabase(t *testing.T) {
	ctx := context.Background()
	db, err := sql.Open("sqlite", filepath.Join(t.TempDir(), "old.db"))
	if err != nil {
		t.Fatal(err)
	}
	db.SetMaxOpenConns(1)
	defer db.Close()

	// 1.0 时代的建表语句（无 idempotency_key）。
	if _, err := db.Exec(`
CREATE TABLE transfers (
	id TEXT PRIMARY KEY, user_id TEXT NOT NULL,
	sender_device_id TEXT NOT NULL, recipient_device_id TEXT NOT NULL,
	sender_name_snapshot TEXT NOT NULL, type TEXT NOT NULL DEFAULT 'files',
	message TEXT, status TEXT NOT NULL, total_size INTEGER NOT NULL,
	chunk_size INTEGER NOT NULL, created_at TEXT NOT NULL, ready_at TEXT,
	expires_at TEXT NOT NULL, finished_at TEXT
);
INSERT INTO transfers (id, user_id, sender_device_id, recipient_device_id,
	sender_name_snapshot, type, status, total_size, chunk_size,
	created_at, expires_at)
VALUES ('old-1', 'user-1', 'dev-a', 'dev-b', 'Phone', 'files',
	'completed', 0, 4194304, '2026-12-25T04:00:00Z', '2027-01-01T04:00:00Z');`); err != nil {
		t.Fatal(err)
	}

	st := store.NewTransferStore(db)
	if err := st.MigrateTransfers(ctx); err != nil {
		t.Fatalf("migrate old db: %v", err)
	}
	// 重复迁移幂等。
	if err := st.MigrateTransfers(ctx); err != nil {
		t.Fatalf("migrate again: %v", err)
	}
	old, err := st.GetTransfer(ctx, "old-1")
	if err != nil || old.Status != "completed" {
		t.Fatalf("old transfer = %+v, err = %v", old, err)
	}

	key := "key-1"
	now := time.Date(2026, 12, 25, 4, 0, 0, 0, time.UTC)
	mk := func(id string) *store.TransferRecord {
		return &store.TransferRecord{
			ID: id, UserID: "user-1", SenderDeviceID: "dev-a",
			RecipientDeviceID: "dev-b", SenderNameSnapshot: "Phone",
			Type: "files", Status: "uploading", TotalSize: 0,
			ChunkSize: 4194304, CreatedAt: now,
			ExpiresAt: now.Add(24 * time.Hour), IdempotencyKey: &key,
		}
	}
	if err := st.CreateTransfer(ctx, mk("new-1"), 1<<30); err != nil {
		t.Fatalf("create with key on migrated db: %v", err)
	}
	got, err := st.GetTransferByIdempotencyKey(ctx, "dev-a", key)
	if err != nil || got.ID != "new-1" {
		t.Fatalf("lookup by key = %+v, err = %v", got, err)
	}
	// 同发送设备同 key 再插一笔 → 唯一索引冲突哨兵错误。
	if err := st.CreateTransfer(ctx, mk("new-2"), 1<<30); err != store.ErrIdempotencyConflict {
		t.Fatalf("duplicate key err = %v, want ErrIdempotencyConflict", err)
	}
}
