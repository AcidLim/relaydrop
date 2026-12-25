package client

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func bindClient(t *testing.T, url, name string) *Client {
	t.Helper()
	c, err := New(url, "")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.Bind(context.Background(), "lin", "secret", name, "cli", "0.1.0"); err != nil {
		t.Fatalf("bind %s: %v", name, err)
	}
	return c
}

func TestNormalizeServerURL(t *testing.T) {
	cases := map[string]string{
		"example.com:8080":             "http://example.com:8080",
		"https://nas.example.com/":     "https://nas.example.com",
		"http://127.0.0.1:8080/api/v1": "http://127.0.0.1:8080",
		"https://example.com/relay/":   "https://example.com/relay",
	}
	for in, want := range cases {
		got, err := NormalizeServerURL(in)
		if err != nil || got != want {
			t.Errorf("NormalizeServerURL(%q) = %q, %v; want %q", in, got, err, want)
		}
	}
	for _, bad := range []string{"", "ftp://example.com", "http://"} {
		if _, err := NormalizeServerURL(bad); err == nil {
			t.Errorf("NormalizeServerURL(%q) 应报错", bad)
		}
	}
	if !IsPlainHTTPRemote("http://192.168.1.10:8080") {
		t.Error("局域网明文 HTTP 应警告")
	}
	if IsPlainHTTPRemote("http://127.0.0.1:8080") || IsPlainHTTPRemote("https://example.com") {
		t.Error("本机/HTTPS 不应警告")
	}
}

// 全流程：两台设备绑定 -> 分块发送（含空文件与多块文件）-> 收件箱 ->
// accept -> 下载校验哈希 -> ack -> completed。
func TestSendAcceptAckFlow(t *testing.T) {
	fake, srv := newFakeServer(t)
	fake.failChunkOnce = true // 首次分块故意失败，验证自动重试
	ctx := context.Background()
	sender := bindClient(t, srv.URL, "天选6 Pro")
	recipient := bindClient(t, srv.URL, "REDMI K80 Ultra")

	devices, err := sender.Devices(ctx)
	if err != nil || len(devices) != 2 {
		t.Fatalf("devices = %v, %v", devices, err)
	}
	var recipientID string
	for _, d := range devices {
		if !d.IsSelf {
			recipientID = d.ID
		}
	}

	dir := t.TempDir()
	bigContent := bytes.Repeat([]byte("relaydrop!"), 100) // 1000 字节
	bigPath := filepath.Join(dir, "big.bin")
	os.WriteFile(bigPath, bigContent, 0o644)
	emptyPath := filepath.Join(dir, "empty.txt")
	os.WriteFile(emptyPath, nil, 0o644)

	var files []*LocalFile
	for _, p := range []string{bigPath, emptyPath} {
		f, err := PrepareLocalFile(p)
		if err != nil {
			t.Fatal(err)
		}
		files = append(files, f)
	}

	var lastProgress Progress
	// 故意用小分块（假服务端不做 clamp）验证多块路径：1000/256 = 4 块。
	transfer, err := sender.Send(ctx, recipientID, "照片在里面", 256, files, func(p Progress) {
		lastProgress = p
	})
	if err != nil {
		t.Fatalf("send: %v", err)
	}
	if transfer.Status != "ready" {
		t.Fatalf("status = %s, want ready", transfer.Status)
	}
	if lastProgress.BytesDone != 1000 || lastProgress.BytesTotal != 1000 {
		t.Fatalf("progress = %+v", lastProgress)
	}
	if transfer.Files[0].ChunkCount != 4 || transfer.Files[1].ChunkCount != 0 {
		t.Fatalf("chunk counts = %d, %d", transfer.Files[0].ChunkCount, transfer.Files[1].ChunkCount)
	}

	hb, err := recipient.Heartbeat(ctx)
	if err != nil || hb.InboxPendingCount != 1 {
		t.Fatalf("heartbeat = %+v, %v", hb, err)
	}
	inbox, err := recipient.Inbox(ctx, 50, "")
	if err != nil || len(inbox.Items) != 1 || inbox.Items[0].ID != transfer.ID {
		t.Fatalf("inbox = %+v, %v", inbox, err)
	}

	accepted, err := recipient.Accept(ctx, transfer.ID)
	if err != nil || accepted.Status != "accepted" {
		t.Fatalf("accept = %+v, %v", accepted, err)
	}
	// accept 幂等
	if _, err := recipient.Accept(ctx, transfer.ID); err != nil {
		t.Fatalf("accept again: %v", err)
	}

	for _, file := range accepted.Files {
		var buf bytes.Buffer
		written, err := recipient.Download(ctx, transfer.ID, file.ID, &buf, nil)
		if err != nil {
			t.Fatalf("download %s: %v", file.Name, err)
		}
		if written != file.Size {
			t.Fatalf("%s written = %d, want %d", file.Name, written, file.Size)
		}
		hash, _, err := HashReader(bytes.NewReader(buf.Bytes()))
		if err != nil || hash != file.SHA256 {
			t.Fatalf("%s hash = %s, want %s", file.Name, hash, file.SHA256)
		}
		if file.Name == "big.bin" && !bytes.Equal(buf.Bytes(), bigContent) {
			t.Fatal("big.bin 内容不一致")
		}
	}

	acked, err := recipient.Ack(ctx, transfer.ID)
	if err != nil || acked.Status != "completed" {
		t.Fatalf("ack = %+v, %v", acked, err)
	}
	// ack 后收件箱清空
	inbox, err = recipient.Inbox(ctx, 50, "")
	if err != nil || len(inbox.Items) != 0 {
		t.Fatalf("inbox after ack = %+v, %v", inbox, err)
	}
}

func TestErrorClassification(t *testing.T) {
	fake, srv := newFakeServer(t)
	ctx := context.Background()
	sender := bindClient(t, srv.URL, "sender")
	recipient := bindClient(t, srv.URL, "recipient")
	devices, _ := sender.Devices(ctx)
	var selfID, otherID string
	for _, d := range devices {
		if d.IsSelf {
			selfID = d.ID
		} else {
			otherID = d.ID
		}
	}
	_ = recipient

	dir := t.TempDir()
	path := filepath.Join(dir, "a.txt")
	os.WriteFile(path, []byte("hello"), 0o644)
	file, _ := PrepareLocalFile(path)

	// cannot_send_to_self -> 422
	_, err := sender.Send(ctx, selfID, "", 0, []*LocalFile{file}, nil)
	if !IsCode(err, "cannot_send_to_self") {
		t.Fatalf("send to self err = %v", err)
	}

	// device_not_found -> 404（跨账号同理）
	_, err = sender.Send(ctx, "no-such-device", "", 0, []*LocalFile{file}, nil)
	if !IsCode(err, "device_not_found") {
		t.Fatalf("send to ghost err = %v", err)
	}

	// quota_exceeded -> 507
	fake.quota = 1
	_, err = sender.Send(ctx, otherID, "", 0, []*LocalFile{file}, nil)
	if !IsCode(err, "quota_exceeded") {
		t.Fatalf("quota err = %v", err)
	}
	fake.quota = 0

	// invalid_credentials
	c, _ := New(srv.URL, "")
	_, err = c.Bind(ctx, "lin", "wrong", "x", "cli", "")
	if !IsCode(err, "invalid_credentials") {
		t.Fatalf("bind err = %v", err)
	}

	// unauthorized：解绑后 token 失效
	if err := recipient.UnbindSelf(ctx); err != nil {
		t.Fatal(err)
	}
	_, err = recipient.Devices(ctx)
	if !IsCode(err, "unauthorized") {
		t.Fatalf("after unbind err = %v", err)
	}

	// 网络错误与 API 错误区分
	dead, _ := New("http://127.0.0.1:1", "")
	_, err = dead.ServerInfo(ctx)
	if !IsTransport(err) {
		t.Fatalf("network err = %v (%T)", err, err)
	}
}

func TestRejectFlow(t *testing.T) {
	_, srv := newFakeServer(t)
	ctx := context.Background()
	sender := bindClient(t, srv.URL, "sender")
	recipient := bindClient(t, srv.URL, "recipient")
	devices, _ := sender.Devices(ctx)
	var otherID string
	for _, d := range devices {
		if !d.IsSelf {
			otherID = d.ID
		}
	}
	path := filepath.Join(t.TempDir(), "a.txt")
	os.WriteFile(path, []byte("x"), 0o644)
	file, _ := PrepareLocalFile(path)
	transfer, err := sender.Send(ctx, otherID, "", 0, []*LocalFile{file}, nil)
	if err != nil {
		t.Fatal(err)
	}
	rejected, err := recipient.Reject(ctx, transfer.ID)
	if err != nil || rejected.Status != "rejected" {
		t.Fatalf("reject = %+v, %v", rejected, err)
	}
	// reject 后不能 accept
	if _, err := recipient.Accept(ctx, transfer.ID); !IsCode(err, "invalid_state_transition") {
		t.Fatalf("accept after reject err = %v", err)
	}
}

func TestBitmapAndFilenames(t *testing.T) {
	fc := &FileChunks{ChunkCount: 3, ReceivedChunks: 2, Bitmap: "Aw=="} // 0x03
	if !fc.HasChunk(0) || !fc.HasChunk(1) || fc.HasChunk(2) {
		t.Fatalf("bitmap 解析错误: %+v", fc)
	}
	if missing := fc.MissingChunks(); len(missing) != 1 || missing[0] != 2 {
		t.Fatalf("missing = %v", missing)
	}
	empty := &FileChunks{ChunkCount: 0, Bitmap: ""}
	if len(empty.MissingChunks()) != 0 {
		t.Fatal("空文件不应有缺失块")
	}

	cases := map[string]string{
		"../../etc/passwd":    "passwd",
		`C:\Users\a\b.txt`:    "b.txt",
		"  .hidden.  ":        "hidden",
		"normal file.jpg":     "normal file.jpg",
		"bad\x00name\x1f.txt": "badname.txt",
		"...":                 "fallback",
		"":                    "fallback",
	}
	for in, want := range cases {
		if got := SanitizeFilename(in, "fallback"); got != want {
			t.Errorf("SanitizeFilename(%q) = %q, want %q", in, got, want)
		}
	}

	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "a.txt"), []byte("x"), 0o644)
	os.WriteFile(filepath.Join(dir, "a (1).txt"), []byte("x"), 0o644)
	if got := UniquePath(dir, "a.txt"); got != filepath.Join(dir, "a (2).txt") {
		t.Errorf("UniquePath = %q", got)
	}
	if got := UniquePath(dir, "b.txt"); got != filepath.Join(dir, "b.txt") {
		t.Errorf("UniquePath = %q", got)
	}
	if strings.Contains(SanitizeFilename(strings.Repeat("长", 200), "fb"), "\ufffd") {
		t.Error("截断不应切碎 UTF-8")
	}
}
