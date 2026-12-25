package transfers_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
	"testing"
	"time"

	_ "modernc.org/sqlite"

	"github.com/AcidLim/relaydrop/server/internal/storage"
	"github.com/AcidLim/relaydrop/server/internal/store"
	"github.com/AcidLim/relaydrop/server/internal/transfers"
)

var (
	sender    = transfers.Principal{UserID: "user-1", DeviceID: "dev-a", DeviceName: "Phone"}
	recipient = transfers.Principal{UserID: "user-1", DeviceID: "dev-b", DeviceName: "PC"}
	third     = transfers.Principal{UserID: "user-1", DeviceID: "dev-c", DeviceName: "Tablet"}
	outsider  = transfers.Principal{UserID: "user-2", DeviceID: "dev-x", DeviceName: "Other"}
)

type fixture struct {
	svc     *transfers.Service
	storage *storage.Local
	root    string
	now     time.Time
}

func newFixture(t *testing.T, mutate func(*transfers.Config)) *fixture {
	t.Helper()
	dir := t.TempDir()
	db, err := sql.Open("sqlite", filepath.Join(dir, "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	db.SetMaxOpenConns(1)
	t.Cleanup(func() { db.Close() })

	// T02 的 devices 表最小替身（列名按 AGENT.md §3）。
	if _, err := db.Exec(`CREATE TABLE devices (
		id TEXT PRIMARY KEY, user_id TEXT NOT NULL, name TEXT NOT NULL,
		platform TEXT, app_version TEXT, token_hash TEXT,
		last_seen_at TEXT, created_at TEXT, revoked_at TEXT)`); err != nil {
		t.Fatal(err)
	}
	for _, d := range []struct{ id, user, name, revoked string }{
		{"dev-a", "user-1", "Phone", ""},
		{"dev-b", "user-1", "PC", ""},
		{"dev-c", "user-1", "Tablet", ""},
		{"dev-r", "user-1", "OldPhone", "2026-12-01T00:00:00Z"},
		{"dev-x", "user-2", "Other", ""},
	} {
		var revoked any
		if d.revoked != "" {
			revoked = d.revoked
		}
		if _, err := db.Exec(`INSERT INTO devices (id, user_id, name, revoked_at)
			VALUES (?, ?, ?, ?)`, d.id, d.user, d.name, revoked); err != nil {
			t.Fatal(err)
		}
	}

	st := store.NewTransferStore(db)
	if err := st.MigrateTransfers(context.Background()); err != nil {
		t.Fatal(err)
	}
	root := filepath.Join(dir, "staging")
	local, err := storage.NewLocal(root)
	if err != nil {
		t.Fatal(err)
	}
	cfg := transfers.DefaultConfig()
	cfg.MinChunkSize = 4
	cfg.DefaultChunkSize = 4
	cfg.MaxChunkSize = 16
	if mutate != nil {
		mutate(&cfg)
	}
	f := &fixture{storage: local, root: root, now: time.Date(2026, 12, 25, 4, 0, 0, 0, time.UTC)}
	f.svc = transfers.NewService(st, local, nil, cfg)
	f.svc.SetClock(func() time.Time { return f.now })
	return f
}

func shaHex(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// createAndUpload 建一个单文件传输并传完全部块，返回传输对象。
func (f *fixture) createAndUpload(t *testing.T, content []byte) *transfers.Transfer {
	t.Helper()
	ctx := context.Background()
	tr, err := f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID,
		Files: []transfers.CreateFileInput{
			{Name: "data.bin", Size: int64(len(content)), SHA256: shaHex(content)},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	uploadAll(t, f, tr, content)
	return tr
}

func uploadAll(t *testing.T, f *fixture, tr *transfers.Transfer, content []byte) {
	t.Helper()
	ctx := context.Background()
	file := tr.Files[0]
	for i := int64(0); i < file.ChunkCount; i++ {
		start := i * tr.ChunkSize
		end := start + tr.ChunkSize
		if end > int64(len(content)) {
			end = int64(len(content))
		}
		chunk := content[start:end]
		if _, err := f.svc.UploadChunk(ctx, sender, tr.ID, file.ID, i,
			shaHex(chunk), bytes.NewReader(chunk)); err != nil {
			t.Fatalf("upload chunk %d: %v", i, err)
		}
	}
}

func (f *fixture) readyTransfer(t *testing.T, content []byte) *transfers.Transfer {
	t.Helper()
	tr := f.createAndUpload(t, content)
	done, err := f.svc.Complete(context.Background(), sender, tr.ID)
	if err != nil {
		t.Fatal(err)
	}
	if done.Status != transfers.StatusReady {
		t.Fatalf("status = %s, want ready", done.Status)
	}
	return done
}

func expectCode(t *testing.T, err error, status int, code string) {
	t.Helper()
	var apiErr *transfers.Error
	if !errors.As(err, &apiErr) {
		t.Fatalf("err = %v, want %s", err, code)
	}
	if apiErr.Status != status || apiErr.Code != code {
		t.Fatalf("err = %d/%s, want %d/%s", apiErr.Status, apiErr.Code, status, code)
	}
}

func TestHappyPathAndStagingCleanup(t *testing.T) {
	f := newFixture(t, nil)
	ctx := context.Background()
	content := []byte("hello relaydrop world!") // 22 字节，chunk=4 → 6 块
	tr := f.readyTransfer(t, content)

	// 收件箱可见，发送方收件箱不可见。
	inbox, err := f.svc.Inbox(ctx, recipient, 50, "")
	if err != nil || len(inbox.Items) != 1 || inbox.Items[0].ID != tr.ID {
		t.Fatalf("inbox = %+v, err = %v", inbox, err)
	}
	// ready 状态不能下载。
	_, _, err = f.svc.Download(ctx, recipient, tr.ID, tr.Files[0].ID)
	expectCode(t, err, 409, "invalid_state_transition")

	accepted, err := f.svc.Accept(ctx, recipient, tr.ID)
	if err != nil || accepted.Status != transfers.StatusAccepted {
		t.Fatalf("accept = %+v, err = %v", accepted, err)
	}
	// accept 幂等。
	if _, err := f.svc.Accept(ctx, recipient, tr.ID); err != nil {
		t.Fatalf("accept again: %v", err)
	}
	// accepted 后不能 reject/cancel。
	_, err = f.svc.Reject(ctx, recipient, tr.ID)
	expectCode(t, err, 409, "invalid_state_transition")
	_, err = f.svc.Cancel(ctx, sender, tr.ID)
	expectCode(t, err, 409, "invalid_state_transition")

	_, rc, err := f.svc.Download(ctx, recipient, tr.ID, tr.Files[0].ID)
	if err != nil {
		t.Fatal(err)
	}
	got, _ := io.ReadAll(rc)
	rc.Close()
	if !bytes.Equal(got, content) {
		t.Fatalf("downloaded %q, want %q", got, content)
	}

	done, err := f.svc.Ack(ctx, recipient, tr.ID)
	if err != nil || done.Status != transfers.StatusCompleted || done.FinishedAt == nil {
		t.Fatalf("ack = %+v, err = %v", done, err)
	}
	// ack 幂等；暂存已删除。
	if _, err := f.svc.Ack(ctx, recipient, tr.ID); err != nil {
		t.Fatalf("ack again: %v", err)
	}
	keys, err := f.storage.List(ctx)
	if err != nil || len(keys) != 0 {
		t.Fatalf("staging keys = %v, err = %v, want empty", keys, err)
	}
	// ack 后不能再下载。
	_, _, err = f.svc.Download(ctx, recipient, tr.ID, tr.Files[0].ID)
	expectCode(t, err, 409, "invalid_state_transition")
}

func TestChunkResumeBitmapAndIdempotency(t *testing.T) {
	f := newFixture(t, nil)
	ctx := context.Background()
	content := []byte("0123456789AB") // 12 字节，3 块
	tr, err := f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID,
		Files: []transfers.CreateFileInput{
			{Name: "a.bin", Size: 12, SHA256: shaHex(content)},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	file := tr.Files[0]
	// 跳过第 1 块，先传 0、2，再重复传 0。
	for _, i := range []int64{0, 2, 0} {
		chunk := content[i*4 : (i+1)*4]
		res, err := f.svc.UploadChunk(ctx, sender, tr.ID, file.ID, i,
			shaHex(chunk), bytes.NewReader(chunk))
		if err != nil {
			t.Fatalf("chunk %d: %v", i, err)
		}
		if i == 0 && res.ReceivedChunks > 2 {
			t.Fatalf("received = %d after duplicate", res.ReceivedChunks)
		}
	}
	progress, err := f.svc.FileProgress(ctx, sender, tr.ID, file.ID)
	if err != nil {
		t.Fatal(err)
	}
	// 位图 bit0+bit2 = 0x05 → base64 "BQ=="
	if progress.Bitmap != "BQ==" || progress.ReceivedChunks != 2 || progress.ChunkCount != 3 {
		t.Fatalf("progress = %+v", progress)
	}
	// 块未齐 complete → 409 incomplete_upload 带明细。
	_, err = f.svc.Complete(ctx, sender, tr.ID)
	expectCode(t, err, 409, "incomplete_upload")
	var apiErr *transfers.Error
	errors.As(err, &apiErr)
	if apiErr.Details == nil {
		t.Fatal("incomplete_upload missing details")
	}
	// 补传第 1 块后 complete 成功，且重复 complete 幂等。
	chunk := content[4:8]
	if _, err := f.svc.UploadChunk(ctx, sender, tr.ID, file.ID, 1,
		shaHex(chunk), bytes.NewReader(chunk)); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.Complete(ctx, sender, tr.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.Complete(ctx, sender, tr.ID); err != nil {
		t.Fatalf("complete again: %v", err)
	}
	// ready 后再传块 → 409。
	_, err = f.svc.UploadChunk(ctx, sender, tr.ID, file.ID, 0,
		shaHex(content[:4]), bytes.NewReader(content[:4]))
	expectCode(t, err, 409, "invalid_state_transition")
}

func TestChunkHashMismatchAndBadLength(t *testing.T) {
	f := newFixture(t, nil)
	ctx := context.Background()
	content := []byte("01234567")
	tr, err := f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID,
		Files:             []transfers.CreateFileInput{{Name: "a", Size: 8, SHA256: shaHex(content)}},
	})
	if err != nil {
		t.Fatal(err)
	}
	file := tr.Files[0]
	// 哈希不符 → 422，且不记为已收到。
	_, err = f.svc.UploadChunk(ctx, sender, tr.ID, file.ID, 0,
		shaHex([]byte("xxxx")), bytes.NewReader(content[:4]))
	expectCode(t, err, 422, "chunk_hash_mismatch")
	progress, _ := f.svc.FileProgress(ctx, sender, tr.ID, file.ID)
	if progress.ReceivedChunks != 0 {
		t.Fatalf("received = %d, want 0", progress.ReceivedChunks)
	}
	// 长度不对 → 400。
	_, err = f.svc.UploadChunk(ctx, sender, tr.ID, file.ID, 0,
		shaHex(content[:3]), bytes.NewReader(content[:3]))
	expectCode(t, err, 400, "invalid_request")
	// index 越界 → 400。
	_, err = f.svc.UploadChunk(ctx, sender, tr.ID, file.ID, 2,
		shaHex(content[:4]), bytes.NewReader(content[:4]))
	expectCode(t, err, 400, "invalid_request")
	// 缺哈希头（空串）→ 400。
	_, err = f.svc.UploadChunk(ctx, sender, tr.ID, file.ID, 0,
		"", bytes.NewReader(content[:4]))
	expectCode(t, err, 400, "invalid_request")
	// 接收方不能上传 → 404。
	_, err = f.svc.UploadChunk(ctx, recipient, tr.ID, file.ID, 0,
		shaHex(content[:4]), bytes.NewReader(content[:4]))
	expectCode(t, err, 404, "transfer_not_found")
}

func TestFileHashMismatchStaysUploading(t *testing.T) {
	f := newFixture(t, nil)
	ctx := context.Background()
	content := []byte("01234567")
	// 声明的整文件哈希与实际内容不符。
	tr, err := f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID,
		Files:             []transfers.CreateFileInput{{Name: "a", Size: 8, SHA256: shaHex([]byte("87654321"))}},
	})
	if err != nil {
		t.Fatal(err)
	}
	uploadAll(t, f, tr, content)
	_, err = f.svc.Complete(ctx, sender, tr.ID)
	expectCode(t, err, 422, "file_hash_mismatch")
	// 协议 1.1 §5.5：details 带 file_id 与期望/实际哈希、大小。
	var apiErr *transfers.Error
	if !errors.As(err, &apiErr) {
		t.Fatalf("err = %v", err)
	}
	details, _ := apiErr.Details.(map[string]any)
	if details["file_id"] != tr.Files[0].ID ||
		details["expected_sha256"] != shaHex([]byte("87654321")) ||
		details["actual_sha256"] != shaHex(content) ||
		details["expected_size"] != int64(8) ||
		details["actual_size"] != int64(8) {
		t.Fatalf("file_hash_mismatch details = %v", details)
	}
	got, err := f.svc.Get(ctx, sender, tr.ID)
	if err != nil || got.Status != transfers.StatusUploading {
		t.Fatalf("status = %+v, err = %v, want uploading", got, err)
	}
}

func TestCreateValidation(t *testing.T) {
	f := newFixture(t, func(cfg *transfers.Config) {
		cfg.MaxFileSize = 10
		cfg.MaxTransferSize = 15
		cfg.MaxFilesPerTransfer = 2
		cfg.StorageQuota = 12
	})
	ctx := context.Background()
	one := func(name string, size int64) []transfers.CreateFileInput {
		return []transfers.CreateFileInput{{Name: name, Size: size, SHA256: shaHex([]byte("x"))}}
	}
	// 发给自己 → 422 cannot_send_to_self
	_, err := f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: sender.DeviceID, Files: one("a", 1)})
	expectCode(t, err, 422, "cannot_send_to_self")
	// 跨账号设备 → 404 device_not_found（不泄露）
	_, err = f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: outsider.DeviceID, Files: one("a", 1)})
	expectCode(t, err, 404, "device_not_found")
	// 不存在 → 404
	_, err = f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: "dev-nope", Files: one("a", 1)})
	expectCode(t, err, 404, "device_not_found")
	// 已解绑 → 409 recipient_unavailable
	_, err = f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: "dev-r", Files: one("a", 1)})
	expectCode(t, err, 409, "recipient_unavailable")
	// 文件数超限 → 422 too_many_files
	_, err = f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID,
		Files:             append(append(one("a", 1), one("b", 1)...), one("c", 1)...)})
	expectCode(t, err, 422, "too_many_files")
	// 单文件超限 → 413 file_too_large
	_, err = f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID, Files: one("a", 11)})
	expectCode(t, err, 413, "file_too_large")
	// 总大小超限 → 413 transfer_too_large
	_, err = f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID,
		Files:             append(one("a", 8), one("b", 8)...)})
	expectCode(t, err, 413, "transfer_too_large")
	// 文件名清洗后为空 → 400；路径穿越名被清洗为 basename
	_, err = f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID, Files: one("../..", 1)})
	expectCode(t, err, 400, "invalid_request")
	tr, err := f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID, Files: one("../../etc/passwd", 1)})
	if err != nil || tr.Files[0].Name != "passwd" {
		t.Fatalf("cleaned name = %+v, err = %v", tr, err)
	}
	// sha256 格式错误 → 400
	_, err = f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID,
		Files:             []transfers.CreateFileInput{{Name: "a", Size: 1, SHA256: "XYZ"}}})
	expectCode(t, err, 400, "invalid_request")
	// 空 files → 400；text 类型 → 400
	_, err = f.svc.Create(ctx, sender, transfers.CreateInput{RecipientDeviceID: recipient.DeviceID})
	expectCode(t, err, 400, "invalid_request")
	_, err = f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID, Type: "text", Files: one("a", 1)})
	expectCode(t, err, 400, "invalid_request")
}

func TestQuotaReserveAndRelease(t *testing.T) {
	f := newFixture(t, func(cfg *transfers.Config) { cfg.StorageQuota = 12 })
	ctx := context.Background()
	content := []byte("0123456789") // 10 字节
	tr := f.readyTransfer(t, content)
	// 已预留 10，再建 10 → 超配额 507。
	_, err := f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID,
		Files:             []transfers.CreateFileInput{{Name: "b", Size: 10, SHA256: shaHex(content)}},
	})
	expectCode(t, err, 507, "quota_exceeded")
	// 拒收释放配额后可再建；reject 幂等。
	if _, err := f.svc.Reject(ctx, recipient, tr.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.Reject(ctx, recipient, tr.ID); err != nil {
		t.Fatalf("reject again: %v", err)
	}
	// 已拒收不能 accept。
	_, err = f.svc.Accept(ctx, recipient, tr.ID)
	expectCode(t, err, 409, "invalid_state_transition")
	if _, err := f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID,
		Files:             []transfers.CreateFileInput{{Name: "b", Size: 10, SHA256: shaHex(content)}},
	}); err != nil {
		t.Fatalf("create after release: %v", err)
	}
	keys, _ := f.storage.List(ctx)
	if len(keys) != 1 { // 只剩新传输的暂存
		t.Fatalf("staging keys = %v, want 1", keys)
	}
}

func TestAccessControl(t *testing.T) {
	f := newFixture(t, nil)
	ctx := context.Background()
	tr := f.readyTransfer(t, []byte("secret-data"))
	// 同账号第三方与跨账号都 404。
	_, err := f.svc.Get(ctx, third, tr.ID)
	expectCode(t, err, 404, "transfer_not_found")
	_, err = f.svc.Get(ctx, outsider, tr.ID)
	expectCode(t, err, 404, "transfer_not_found")
	// 发送方不能 accept，接收方不能 cancel。
	_, err = f.svc.Accept(ctx, sender, tr.ID)
	expectCode(t, err, 404, "transfer_not_found")
	_, err = f.svc.Cancel(ctx, recipient, tr.ID)
	expectCode(t, err, 404, "transfer_not_found")
	// 不存在的文件 → 404 file_not_found。
	_, err = f.svc.FileProgress(ctx, sender, tr.ID, "no-such-file")
	expectCode(t, err, 404, "file_not_found")
}

func TestCancelAndEmptyFile(t *testing.T) {
	f := newFixture(t, nil)
	ctx := context.Background()
	// 空文件：chunk_count=0，complete 直接校验空哈希。
	empty := []byte{}
	tr, err := f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID,
		Files:             []transfers.CreateFileInput{{Name: "empty", Size: 0, SHA256: shaHex(empty)}},
	})
	if err != nil {
		t.Fatal(err)
	}
	if tr.Files[0].ChunkCount != 0 {
		t.Fatalf("chunk_count = %d", tr.Files[0].ChunkCount)
	}
	progress, _ := f.svc.FileProgress(ctx, sender, tr.ID, tr.Files[0].ID)
	if progress.Bitmap != "" {
		t.Fatalf("bitmap = %q, want empty", progress.Bitmap)
	}
	// 发送方取消 uploading；cancel 幂等；取消后 complete → 409。
	done, err := f.svc.Cancel(ctx, sender, tr.ID)
	if err != nil || done.Status != transfers.StatusCancelled {
		t.Fatalf("cancel = %+v, err = %v", done, err)
	}
	if _, err := f.svc.Cancel(ctx, sender, tr.ID); err != nil {
		t.Fatalf("cancel again: %v", err)
	}
	_, err = f.svc.Complete(ctx, sender, tr.ID)
	expectCode(t, err, 409, "invalid_state_transition")
	keys, _ := f.storage.List(ctx)
	if len(keys) != 0 {
		t.Fatalf("staging keys = %v, want empty", keys)
	}
}

func TestCleanupExpiryAndOrphans(t *testing.T) {
	f := newFixture(t, func(cfg *transfers.Config) {
		cfg.UploadTimeout = time.Hour
		cfg.Retention = 24 * time.Hour
	})
	ctx := context.Background()
	// 一个停在 uploading，一个 ready。
	uploading := f.createAndUpload(t, []byte("partial-data"))
	ready := f.readyTransfer(t, []byte("ready-data!!"))
	// 孤儿文件：磁盘有、DB 无。
	orphanKey := "123e4567-e89b-42d3-a456-426614174000"
	orphanPath := filepath.Join(f.root, orphanKey)
	if err := os.WriteFile(orphanPath, []byte("orphan"), 0o640); err != nil {
		t.Fatal(err)
	}
	// F-02 孤儿回收有年龄门槛（超出上传超时才删）：把 mtime 回拨到
	// 假时钟的当前时刻，2 小时后即超过 1 小时上传超时。
	if err := os.Chtimes(orphanPath, f.now, f.now); err != nil {
		t.Fatal(err)
	}

	// 2 小时后：uploading 超时取消，ready 未过期，孤儿被回收。
	f.now = f.now.Add(2 * time.Hour)
	result, err := f.svc.Cleanup(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if result.UploadsCancelled != 1 || result.TransfersExpired != 0 || result.OrphansRemoved != 1 {
		t.Fatalf("cleanup = %+v", result)
	}
	got, _ := f.svc.Get(ctx, sender, uploading.ID)
	if got.Status != transfers.StatusCancelled {
		t.Fatalf("uploading status = %s", got.Status)
	}
	got, _ = f.svc.Get(ctx, recipient, ready.ID)
	if got.Status != transfers.StatusReady {
		t.Fatalf("ready status = %s", got.Status)
	}

	// 再过 24 小时：ready 过期，暂存全清。
	f.now = f.now.Add(24 * time.Hour)
	result, err = f.svc.Cleanup(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if result.TransfersExpired != 1 {
		t.Fatalf("cleanup = %+v", result)
	}
	got, _ = f.svc.Get(ctx, recipient, ready.ID)
	if got.Status != transfers.StatusExpired || got.FinishedAt == nil {
		t.Fatalf("expired = %+v", got)
	}
	keys, _ := f.storage.List(ctx)
	if len(keys) != 0 {
		t.Fatalf("staging keys = %v, want empty", keys)
	}
}

func TestOnDeviceRevoked(t *testing.T) {
	f := newFixture(t, nil)
	ctx := context.Background()
	// dev-b 作为接收方的 ready 传输 + dev-a 发送中的 uploading 传输。
	ready := f.readyTransfer(t, []byte("to-pc-data"))
	uploading := f.createAndUpload(t, []byte("more-data!"))
	if err := f.svc.OnDeviceRevoked(ctx, recipient.DeviceID); err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{ready.ID, uploading.ID} {
		got, err := f.svc.Get(ctx, sender, id)
		if err != nil || got.Status != transfers.StatusCancelled {
			t.Fatalf("transfer %s = %+v, err = %v", id, got, err)
		}
	}
	keys, _ := f.storage.List(ctx)
	if len(keys) != 0 {
		t.Fatalf("staging keys = %v, want empty", keys)
	}
	// 钩子重复调用无副作用（T02 先改状态时也能收尾）。
	if err := f.svc.OnDeviceRevoked(ctx, recipient.DeviceID); err != nil {
		t.Fatal(err)
	}
}

func TestListAndPagination(t *testing.T) {
	f := newFixture(t, nil)
	ctx := context.Background()
	for i := 0; i < 3; i++ {
		f.readyTransfer(t, []byte("data-data"))
		f.now = f.now.Add(time.Second)
	}
	page1, err := f.svc.List(ctx, sender, "sender", "", 2, "")
	if err != nil || len(page1.Items) != 2 || page1.NextCursor == nil {
		t.Fatalf("page1 = %+v, err = %v", page1, err)
	}
	page2, err := f.svc.List(ctx, sender, "sender", "", 2, *page1.NextCursor)
	if err != nil || len(page2.Items) != 1 || page2.NextCursor != nil {
		t.Fatalf("page2 = %+v, err = %v", page2, err)
	}
	if page1.Items[0].ID == page2.Items[0].ID {
		t.Fatal("pagination overlap")
	}
	// status 过滤与非法参数。
	filtered, err := f.svc.List(ctx, recipient, "recipient", "ready", 50, "")
	if err != nil || len(filtered.Items) != 3 {
		t.Fatalf("filtered = %+v, err = %v", filtered, err)
	}
	_, err = f.svc.List(ctx, sender, "", "", 50, "")
	expectCode(t, err, 400, "invalid_request")
	_, err = f.svc.List(ctx, sender, "sender", "bogus", 50, "")
	expectCode(t, err, 400, "invalid_request")
	_, err = f.svc.List(ctx, sender, "sender", "", 50, "!!!not-base64!!!")
	expectCode(t, err, 400, "invalid_request")
}

func TestChunkSizeNegotiation(t *testing.T) {
	f := newFixture(t, func(cfg *transfers.Config) {
		cfg.MinChunkSize = 256 << 10
		cfg.DefaultChunkSize = 4 << 20
		cfg.MaxChunkSize = 16 << 20
	})
	ctx := context.Background()
	mk := func(preferred *int64) int64 {
		tr, err := f.svc.Create(ctx, sender, transfers.CreateInput{
			RecipientDeviceID:  recipient.DeviceID,
			PreferredChunkSize: preferred,
			Files: []transfers.CreateFileInput{
				{Name: "a", Size: 1, SHA256: shaHex([]byte("x"))}},
		})
		if err != nil {
			t.Fatal(err)
		}
		return tr.ChunkSize
	}
	if got := mk(nil); got != 4<<20 {
		t.Fatalf("default chunk = %d", got)
	}
	small := int64(1000)
	if got := mk(&small); got != 256<<10 {
		t.Fatalf("clamped low = %d", got)
	}
	big := int64(64 << 20)
	if got := mk(&big); got != 16<<20 {
		t.Fatalf("clamped high = %d", got)
	}
	odd := int64(1<<20 + 12345)
	if got := mk(&odd); got != 1<<20 {
		t.Fatalf("floored = %d", got)
	}
}

// 协议 1.1 §5.1：Idempotency-Key 同发送设备+同 key 返回已有传输，
// 不重复预留配额；不同发送设备同 key 互不影响；格式非法 400。
func TestCreateIdempotencyKey(t *testing.T) {
	// 配额只够一笔 10 字节传输：重复创建若重复预留必然 507。
	f := newFixture(t, func(cfg *transfers.Config) { cfg.StorageQuota = 12 })
	ctx := context.Background()
	content := []byte("0123456789")
	in := transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID,
		Files:             []transfers.CreateFileInput{{Name: "a", Size: 10, SHA256: shaHex(content)}},
		IdempotencyKey:    "create-0001",
	}
	first, err := f.svc.Create(ctx, sender, in)
	if err != nil {
		t.Fatal(err)
	}
	again, err := f.svc.Create(ctx, sender, in)
	if err != nil {
		t.Fatalf("replay create: %v", err)
	}
	if again.ID != first.ID {
		t.Fatalf("replay id = %s, want %s", again.ID, first.ID)
	}
	// 无 key 再建一笔同大小 → 配额只预留了一次但已占满，应 507。
	noKey := in
	noKey.IdempotencyKey = ""
	_, err = f.svc.Create(ctx, sender, noKey)
	expectCode(t, err, 507, "quota_exceeded")
	// 推进到 ready 后重放，返回当前状态而非新建 uploading。
	uploadAll(t, f, first, content)
	if _, err := f.svc.Complete(ctx, sender, first.ID); err != nil {
		t.Fatal(err)
	}
	again, err = f.svc.Create(ctx, sender, in)
	if err != nil || again.ID != first.ID || again.Status != transfers.StatusReady {
		t.Fatalf("replay after ready = %+v, err = %v", again, err)
	}
	// 不同发送设备用同一 key 是另一笔（配额已满会 507，
	// 先拒收释放配额再验证能建且 ID 不同）。
	if _, err := f.svc.Reject(ctx, recipient, first.ID); err != nil {
		t.Fatal(err)
	}
	other := in
	other.RecipientDeviceID = sender.DeviceID
	second, err := f.svc.Create(ctx, recipient, other)
	if err != nil {
		t.Fatalf("same key other sender: %v", err)
	}
	if second.ID == first.ID {
		t.Fatal("same key other sender returned same transfer")
	}
	// 格式非法：含空格、超长、非 ASCII。
	for _, bad := range []string{"has space", string(make([]byte, 129)), "键"} {
		badIn := in
		badIn.IdempotencyKey = bad
		_, err := f.svc.Create(ctx, sender, badIn)
		expectCode(t, err, 400, "invalid_request")
	}
}

// 协议 1.1 §5.1：创建响应 files[] 与请求 files[] 同序，
// 后续查询（DB 读回）也保持同序。
func TestCreateFilesOrderPreserved(t *testing.T) {
	f := newFixture(t, nil)
	ctx := context.Background()
	names := []string{"c.txt", "a.txt", "b.txt"}
	var files []transfers.CreateFileInput
	for _, n := range names {
		files = append(files, transfers.CreateFileInput{
			Name: n, Size: 1, SHA256: shaHex([]byte(n))})
	}
	tr, err := f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID, Files: files})
	if err != nil {
		t.Fatal(err)
	}
	for i, n := range names {
		if tr.Files[i].Name != n {
			t.Fatalf("create files[%d] = %s, want %s", i, tr.Files[i].Name, n)
		}
	}
	got, err := f.svc.Get(ctx, recipient, tr.ID)
	if err != nil {
		t.Fatal(err)
	}
	for i, n := range names {
		if got.Files[i].Name != n || got.Files[i].ID != tr.Files[i].ID {
			t.Fatalf("get files[%d] = %s/%s, want %s/%s",
				i, got.Files[i].Name, got.Files[i].ID, n, tr.Files[i].ID)
		}
	}
}

// TestLazyExpiryOnAcceptDownload 是 F-02 验收：过期后 accept /
// download 立即被拒、暂存删除、配额释放、事件只推一次。
func TestLazyExpiryOnAcceptDownload(t *testing.T) {
	f := newFixture(t, func(cfg *transfers.Config) {
		cfg.Retention = time.Hour
		cfg.StorageQuota = 100
	})
	ctx := context.Background()
	var events []transfers.ExpiryEvent
	f.svc.SetExpiryNotifier(func(ev transfers.ExpiryEvent) { events = append(events, ev) })
	ready := f.readyTransfer(t, []byte("ready-data!!")) // 12 字节占配额
	f.now = f.now.Add(2 * time.Hour)                    // 已过期

	_, err := f.svc.Accept(ctx, recipient, ready.ID)
	expectCode(t, err, 409, "invalid_state_transition")
	got, err := f.svc.Get(ctx, recipient, ready.ID)
	if err != nil || got.Status != transfers.StatusExpired {
		t.Fatalf("after lazy expiry: %+v err=%v", got, err)
	}
	if keys, _ := f.storage.List(ctx); len(keys) != 0 {
		t.Fatalf("staging not cleaned: %v", keys)
	}
	if len(events) != 1 || events[0].Status != transfers.StatusExpired {
		t.Fatalf("expiry events = %+v, want exactly one expired", events)
	}
	// 重复 accept/download 不重复推事件、不重复处理。
	_, err = f.svc.Accept(ctx, recipient, ready.ID)
	expectCode(t, err, 409, "invalid_state_transition")
	_, _, err = f.svc.Download(ctx, recipient, ready.ID, ready.Files[0].ID)
	expectCode(t, err, 409, "invalid_state_transition")
	if len(events) != 1 {
		t.Fatalf("expiry events after repeats = %+v", events)
	}
	// 配额已释放：再建一笔接近配额上限的传输应成功。
	big := make([]byte, 90)
	if _, err := f.svc.Create(ctx, sender, transfers.CreateInput{
		RecipientDeviceID: recipient.DeviceID,
		Files:             []transfers.CreateFileInput{{Name: "big.bin", Size: 90, SHA256: shaHex(big)}},
	}); err != nil {
		t.Fatalf("quota not released after expiry: %v", err)
	}
	// 收件箱不再含过期传输。
	inbox, err := f.svc.Inbox(ctx, recipient, 50, "")
	if err != nil {
		t.Fatal(err)
	}
	for _, item := range inbox.Items {
		if item.ID == ready.ID {
			t.Fatal("expired transfer still in inbox")
		}
	}
}

// TestLazyExpiryUploadingTimeout：uploading 超时后 chunk/complete
// 被拒并转 cancelled。
func TestLazyExpiryUploadingTimeout(t *testing.T) {
	f := newFixture(t, func(cfg *transfers.Config) { cfg.UploadTimeout = time.Hour })
	ctx := context.Background()
	tr := f.createAndUpload(t, []byte("partial-data"))
	f.now = f.now.Add(2 * time.Hour)
	_, err := f.svc.Complete(ctx, sender, tr.ID)
	expectCode(t, err, 409, "invalid_state_transition")
	got, _ := f.svc.Get(ctx, sender, tr.ID)
	if got.Status != transfers.StatusCancelled {
		t.Fatalf("status = %s, want cancelled", got.Status)
	}
	if keys, _ := f.storage.List(ctx); len(keys) != 0 {
		t.Fatalf("staging not cleaned: %v", keys)
	}
}

// TestCleanupLoopRunsAtStartup 是 F-02 启动首轮清理验收：
// 模拟停机期间到期，RunCleanupLoop 启动即处理，不等间隔。
func TestCleanupLoopRunsAtStartup(t *testing.T) {
	f := newFixture(t, func(cfg *transfers.Config) { cfg.Retention = time.Hour })
	ctx := context.Background()
	ready := f.readyTransfer(t, []byte("ready-data!!"))
	f.now = f.now.Add(2 * time.Hour) // 停机期间到期
	loopCtx, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	go func() {
		f.svc.RunCleanupLoop(loopCtx, time.Hour) // 间隔 1 小时
		close(done)
	}()
	deadline := time.Now().Add(5 * time.Second)
	for {
		got, err := f.svc.Get(ctx, recipient, ready.ID)
		if err == nil && got.Status == transfers.StatusExpired {
			break
		}
		if time.Now().After(deadline) {
			cancel()
			t.Fatalf("startup cleanup did not expire transfer, status=%v err=%v", got, err)
		}
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	<-done
}
