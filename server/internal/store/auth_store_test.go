package store

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"
)

// TestPersistenceAcrossReopen 验证 SQLite 真持久化：关库重开后
// 用户与设备（含 token 哈希）还在——不是内存冒充。
func TestPersistenceAcrossReopen(t *testing.T) {
	path := filepath.Join(t.TempDir(), "relaydrop.db")
	ctx := context.Background()

	st, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	user, err := st.CreateUser(ctx, User{Username: "lin", PasswordHash: "$argon2id$fake"})
	if err != nil {
		t.Fatal(err)
	}
	dev, err := st.CreateDevice(ctx, Device{
		UserID: user.ID, Name: "phone", Platform: "android", TokenHash: "abc123",
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}

	st2, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer st2.Close()
	gotUser, err := st2.UserByUsername(ctx, "lin")
	if err != nil || gotUser.ID != user.ID {
		t.Fatalf("user after reopen: %+v err=%v", gotUser, err)
	}
	gotDev, err := st2.DeviceByTokenHash(ctx, "abc123")
	if err != nil || gotDev.ID != dev.ID {
		t.Fatalf("device after reopen: %+v err=%v", gotDev, err)
	}
	// 重复建表迁移幂等（Open 已跑第二次），重复用户名被拒。
	if _, err := st2.CreateUser(ctx, User{Username: "lin", PasswordHash: "x"}); !errors.Is(err, ErrUsernameTaken) {
		t.Fatalf("duplicate username err = %v", err)
	}
}

// TestRevokeCancelsTransfersWhenTableExists 模拟 T03 落地后：
// transfers 表存在时，解绑在同一事务内取消未完成传输。
func TestRevokeCancelsTransfersWhenTableExists(t *testing.T) {
	st, err := Open(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	user, _ := st.CreateUser(ctx, User{Username: "lin", PasswordHash: "x"})
	a, _ := st.CreateDevice(ctx, Device{UserID: user.ID, Name: "a", Platform: "cli", TokenHash: "ha"})
	b, _ := st.CreateDevice(ctx, Device{UserID: user.ID, Name: "b", Platform: "cli", TokenHash: "hb"})

	// 按 AGENT.md 数据模型建最小 transfers 表（T03 的地盘，这里只模拟）。
	if _, err := st.DB().ExecContext(ctx, `CREATE TABLE transfers (
		id TEXT PRIMARY KEY, sender_device_id TEXT, recipient_device_id TEXT,
		status TEXT, finished_at TEXT)`); err != nil {
		t.Fatal(err)
	}
	insert := `INSERT INTO transfers(id, sender_device_id, recipient_device_id, status) VALUES(?, ?, ?, ?)`
	for _, row := range [][4]string{
		{"t1", a.ID, b.ID, "ready"},     // 涉及 b，未完成 -> cancelled
		{"t2", b.ID, a.ID, "uploading"}, // 涉及 b，未完成 -> cancelled
		{"t3", a.ID, b.ID, "completed"}, // 已完成 -> 不动
	} {
		if _, err := st.DB().ExecContext(ctx, insert, row[0], row[1], row[2], row[3]); err != nil {
			t.Fatal(err)
		}
	}
	if n, err := st.CountInboxPending(ctx, b.ID); err != nil || n != 1 {
		t.Fatalf("inbox pending for b = %d err=%v, want 1", n, err)
	}

	if err := st.RevokeDevice(ctx, user.ID, b.ID, time.Now().UTC()); err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"t1": "cancelled", "t2": "cancelled", "t3": "completed"}
	for id, status := range want {
		var got string
		if err := st.DB().QueryRowContext(ctx,
			`SELECT status FROM transfers WHERE id = ?`, id).Scan(&got); err != nil {
			t.Fatal(err)
		}
		if got != status {
			t.Fatalf("transfer %s status = %s, want %s", id, got, status)
		}
	}
	if n, _ := st.CountInboxPending(ctx, b.ID); n != 0 {
		t.Fatalf("inbox pending after revoke = %d, want 0", n)
	}
	// 解绑后 token 查不到、列表里消失、行还在（审计）。
	if _, err := st.DeviceByTokenHash(ctx, "hb"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("revoked token lookup err = %v", err)
	}
	devs, _ := st.ListDevicesByUser(ctx, user.ID)
	if len(devs) != 1 || devs[0].ID != a.ID {
		t.Fatalf("list after revoke: %+v", devs)
	}
	row, err := st.DeviceByID(ctx, b.ID)
	if err != nil || row.RevokedAt == nil || row.TokenHash != "" {
		t.Fatalf("revoked row retained: %+v err=%v", row, err)
	}
}
