package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/AcidLim/relaydrop/server/internal/client"
)

// cliFake 是给 CLI 测试用的最小假服务端（协议细节已由 internal/client 测试覆盖，
// 这里验证命令层：参数解析、配置落盘、输出与退出码）。
type cliFake struct {
	mu        sync.Mutex
	devices   map[string]*client.Device
	tokens    map[string]string
	transfers map[string]*cliTransfer
	seq       int
}

type cliTransfer struct {
	client.Transfer
	chunks map[string]map[int][]byte
}

func (f *cliFake) id(prefix string) string { f.seq++; return fmt.Sprintf("%s-%d", prefix, f.seq) }

func cliWriteErr(w http.ResponseWriter, status int, code string) {
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(map[string]any{"error": map[string]any{"code": code, "message": code}})
}

func (f *cliFake) handle(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	path := strings.TrimPrefix(r.URL.Path, "/api/v1")
	now := time.Now().UTC().Truncate(time.Second)
	auth := func() *client.Device {
		id, ok := f.tokens[strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")]
		if !ok {
			cliWriteErr(w, 401, "unauthorized")
			return nil
		}
		return f.devices[id]
	}
	switch {
	case path == "/server-info":
		json.NewEncoder(w).Encode(map[string]any{
			"name": "RelayDrop", "server_version": "0.1.0", "protocol_version": "1.0",
			"min_protocol_version": "1.0",
			"features":             map[string]any{},
			"limits":               map[string]any{"max_file_size": 1 << 30, "max_files_per_transfer": 100, "max_transfer_size": 1 << 31, "storage_quota": 1 << 32, "retention_days": 7},
		})
	case path == "/auth/bind":
		var req client.BindRequest
		json.NewDecoder(r.Body).Decode(&req)
		if req.Password != "secret" {
			cliWriteErr(w, 401, "invalid_credentials")
			return
		}
		id, token := f.id("device"), f.id("token")
		dev := &client.Device{ID: id, Name: req.Device.Name, Platform: "cli", Online: true, LastSeenAt: &now, CreatedAt: now, IsSelf: true}
		f.devices[id] = dev
		f.tokens[token] = id
		w.WriteHeader(201)
		json.NewEncoder(w).Encode(client.BindResponse{DeviceID: id, DeviceToken: token, Device: *dev})
	case path == "/devices" && r.Method == "GET":
		me := auth()
		if me == nil {
			return
		}
		items := []client.Device{}
		for _, d := range f.devices {
			c := *d
			c.IsSelf = d.ID == me.ID
			items = append(items, c)
		}
		json.NewEncoder(w).Encode(map[string]any{"items": items})
	case path == "/devices/me/heartbeat":
		me := auth()
		if me == nil {
			return
		}
		pending := 0
		for _, t := range f.transfers {
			if t.RecipientDeviceID == me.ID && t.Status == "ready" {
				pending++
			}
		}
		json.NewEncoder(w).Encode(client.HeartbeatResponse{ServerTime: now, InboxPendingCount: pending})
	case path == "/devices/me" && r.Method == "DELETE":
		me := auth()
		if me == nil {
			return
		}
		delete(f.devices, me.ID)
		for token, id := range f.tokens {
			if id == me.ID {
				delete(f.tokens, token)
			}
		}
		w.WriteHeader(204)
	case path == "/transfers" && r.Method == "POST":
		me := auth()
		if me == nil {
			return
		}
		var req client.CreateTransferRequest
		json.NewDecoder(r.Body).Decode(&req)
		if _, ok := f.devices[req.RecipientDeviceID]; !ok {
			cliWriteErr(w, 404, "device_not_found")
			return
		}
		if req.RecipientDeviceID == me.ID {
			cliWriteErr(w, 422, "cannot_send_to_self")
			return
		}
		chunkSize := req.PreferredChunkSize
		if chunkSize <= 0 {
			chunkSize = 4 << 20
		}
		expires := now.Add(7 * 24 * time.Hour)
		ct := &cliTransfer{chunks: map[string]map[int][]byte{}}
		ct.ID, ct.Type, ct.Status = f.id("transfer"), "files", "uploading"
		ct.SenderDeviceID, ct.SenderNameSnapshot = me.ID, me.Name
		ct.RecipientDeviceID, ct.ChunkSize, ct.CreatedAt, ct.ExpiresAt = req.RecipientDeviceID, chunkSize, now, &expires
		for _, spec := range req.Files {
			cc := 0
			if spec.Size > 0 {
				cc = int((spec.Size + chunkSize - 1) / chunkSize)
			}
			file := client.TransferFile{ID: f.id("file"), Name: spec.Name, Size: spec.Size, SHA256: spec.SHA256, ChunkCount: cc}
			ct.Files = append(ct.Files, file)
			ct.TotalSize += spec.Size
			ct.chunks[file.ID] = map[int][]byte{}
		}
		f.transfers[ct.ID] = ct
		w.WriteHeader(201)
		json.NewEncoder(w).Encode(ct.Transfer)
	case path == "/inbox":
		me := auth()
		if me == nil {
			return
		}
		items := []client.Transfer{}
		for _, t := range f.transfers {
			if t.RecipientDeviceID == me.ID && (t.Status == "ready" || t.Status == "accepted") {
				items = append(items, t.Transfer)
			}
		}
		json.NewEncoder(w).Encode(client.TransferPage{Items: items})
	case strings.HasPrefix(path, "/transfers/"):
		me := auth()
		if me == nil {
			return
		}
		parts := strings.Split(strings.TrimPrefix(path, "/transfers/"), "/")
		ct, ok := f.transfers[parts[0]]
		if !ok {
			cliWriteErr(w, 404, "transfer_not_found")
			return
		}
		if len(parts) == 2 { // action
			switch parts[1] {
			case "complete":
				for _, file := range ct.Files {
					var data []byte
					for i := 0; i < file.ChunkCount; i++ {
						data = append(data, ct.chunks[file.ID][i]...)
					}
					sum := sha256.Sum256(data)
					if hex.EncodeToString(sum[:]) != file.SHA256 {
						cliWriteErr(w, 422, "file_hash_mismatch")
						return
					}
				}
				ct.Status = "ready"
				ct.ReadyAt = &now
			case "accept":
				if ct.Status == "ready" {
					ct.Status = "accepted"
				}
			case "reject":
				ct.Status = "rejected"
			case "ack":
				ct.Status = "completed"
			}
			json.NewEncoder(w).Encode(ct.Transfer)
			return
		}
		// files/{fid}/chunks/{i} 或 files/{fid}/content
		var file *client.TransferFile
		for i := range ct.Files {
			if ct.Files[i].ID == parts[2] {
				file = &ct.Files[i]
			}
		}
		if file == nil {
			cliWriteErr(w, 404, "file_not_found")
			return
		}
		if parts[3] == "chunks" {
			index, _ := strconv.Atoi(parts[4])
			data, _ := io.ReadAll(r.Body)
			sum := sha256.Sum256(data)
			if hex.EncodeToString(sum[:]) != r.Header.Get("X-Chunk-Sha256") {
				cliWriteErr(w, 422, "chunk_hash_mismatch")
				return
			}
			ct.chunks[file.ID][index] = data
			json.NewEncoder(w).Encode(client.ChunkAck{FileID: file.ID, Index: index, ReceivedChunks: len(ct.chunks[file.ID]), ChunkCount: file.ChunkCount})
			return
		}
		if ct.Status != "accepted" {
			cliWriteErr(w, 409, "invalid_state_transition")
			return
		}
		for i := 0; i < file.ChunkCount; i++ {
			w.Write(ct.chunks[file.ID][i])
		}
	default:
		cliWriteErr(w, 404, "not_found")
	}
}

func newCLIFake(t *testing.T) string {
	t.Helper()
	f := &cliFake{devices: map[string]*client.Device{}, tokens: map[string]string{}, transfers: map[string]*cliTransfer{}}
	srv := httptest.NewServer(http.HandlerFunc(f.handle))
	t.Cleanup(srv.Close)
	return srv.URL
}

type cliResult struct {
	code   int
	stdout string
	stderr string
}

func runCLI(env map[string]string, args ...string) cliResult {
	var out, errBuf bytes.Buffer
	getenv := func(key string) string { return env[key] }
	code := run(args, &out, &errBuf, strings.NewReader(""), getenv)
	return cliResult{code, out.String(), errBuf.String()}
}

func TestCLIHelpAndUsage(t *testing.T) {
	res := runCLI(nil, "--help")
	if res.code != 0 {
		t.Fatalf("--help exit = %d", res.code)
	}
	for _, cmd := range []string{"bind", "devices", "send", "inbox", "accept", "reject", "unbind", "status", "--json"} {
		if !strings.Contains(res.stdout, cmd) {
			t.Errorf("help 缺少 %q", cmd)
		}
	}
	if res := runCLI(nil, "help", "send"); res.code != 0 || !strings.Contains(res.stdout, "send") {
		t.Errorf("help send = %+v", res)
	}
	if res := runCLI(nil, "bogus"); res.code != 2 {
		t.Errorf("未知命令 exit = %d, want 2", res.code)
	}
	if res := runCLI(nil); res.code != 2 {
		t.Errorf("无参数 exit = %d, want 2", res.code)
	}
	if res := runCLI(nil, "--version"); res.code != 0 || !strings.Contains(res.stdout, "relaydrop-cli") {
		t.Errorf("version = %+v", res)
	}
}

func TestCLIUnbound(t *testing.T) {
	env := map[string]string{"RELAYDROP_CONFIG_DIR": t.TempDir()}
	res := runCLI(env, "devices")
	if res.code != 3 || !strings.Contains(res.stderr, "bind") {
		t.Fatalf("未绑定 devices = %+v", res)
	}
	res = runCLI(env, "--json", "status")
	if res.code != 0 || !strings.Contains(res.stdout, `"bound": false`) {
		t.Fatalf("未绑定 status --json = %+v", res)
	}
	res = runCLI(env, "--json", "inbox")
	if res.code != 3 || !strings.Contains(res.stderr, "not_bound") {
		t.Fatalf("未绑定 inbox --json = %+v", res)
	}
}

// 两 profile 模拟两台设备，走完整 CLI 流程。
func TestCLIFullFlow(t *testing.T) {
	server := newCLIFake(t)
	configDir := t.TempDir()
	baseEnv := map[string]string{
		"RELAYDROP_CONFIG_DIR": configDir,
		"RELAYDROP_PASSWORD":   "secret",
	}
	bind := func(profile, name string) {
		res := runCLI(baseEnv, "--profile", profile, "bind",
			"--server", server, "--username", "lin", "--device-name", name)
		if res.code != 0 {
			t.Fatalf("bind %s: %+v", profile, res)
		}
	}
	bind("pc", "天选6 Pro")
	bind("phone", "REDMI K80 Ultra")

	// 重复 bind 无 --force 应拒绝
	res := runCLI(baseEnv, "--profile", "pc", "bind", "--server", server, "--username", "lin")
	if res.code == 0 || !strings.Contains(res.stderr, "--force") {
		t.Fatalf("重复 bind = %+v", res)
	}

	// token 文件权限 0600
	tokenPath := filepath.Join(configDir, "profiles", "pc", "token")
	if info, err := os.Stat(tokenPath); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("token 权限: %v %v", info, err)
	}

	res = runCLI(baseEnv, "--profile", "pc", "devices")
	if res.code != 0 || !strings.Contains(res.stdout, "REDMI K80 Ultra") || !strings.Contains(res.stdout, "本机") {
		t.Fatalf("devices = %+v", res)
	}

	// 发送到本机应被拦（cannot_send_to_self）
	workDir := t.TempDir()
	filePath := filepath.Join(workDir, "hello.txt")
	content := []byte(strings.Repeat("hello relaydrop\n", 50))
	os.WriteFile(filePath, content, 0o644)
	res = runCLI(baseEnv, "--profile", "pc", "send", "天选6 Pro", filePath)
	if res.code == 0 || !strings.Contains(res.stderr, "cannot_send_to_self") {
		t.Fatalf("send to self = %+v", res)
	}
	// 不存在的设备 -> 退出码 4
	res = runCLI(baseEnv, "--profile", "pc", "send", "不存在的设备", filePath)
	if res.code != 4 {
		t.Fatalf("send to ghost = %+v", res)
	}

	res = runCLI(baseEnv, "--profile", "pc", "--json", "send", "--chunk-size", "128", "REDMI K80 Ultra", filePath)
	if res.code != 0 {
		t.Fatalf("send = %+v", res)
	}
	var transfer client.Transfer
	if err := json.Unmarshal([]byte(res.stdout), &transfer); err != nil || transfer.Status != "ready" {
		t.Fatalf("send json = %s, %v", res.stdout, err)
	}

	// status 显示待处理数
	res = runCLI(baseEnv, "--profile", "phone", "--json", "status")
	if res.code != 0 || !strings.Contains(res.stdout, `"inbox_pending_count": 1`) {
		t.Fatalf("status = %+v", res)
	}

	res = runCLI(baseEnv, "--profile", "phone", "inbox")
	if res.code != 0 || !strings.Contains(res.stdout, transfer.ID) || !strings.Contains(res.stdout, "hello.txt") {
		t.Fatalf("inbox = %+v", res)
	}

	// accept 下载并校验（标志写在位置参数后也要能解析）
	outDir := filepath.Join(workDir, "downloads")
	res = runCLI(baseEnv, "--profile", "phone", "accept", transfer.ID, "--out", outDir)
	if res.code != 0 {
		t.Fatalf("accept = %+v", res)
	}
	downloaded, err := os.ReadFile(filepath.Join(outDir, "hello.txt"))
	if err != nil || !bytes.Equal(downloaded, content) {
		t.Fatalf("downloaded mismatch: %v", err)
	}
	// ack 后收件箱空
	res = runCLI(baseEnv, "--profile", "phone", "inbox")
	if !strings.Contains(res.stdout, "空") {
		t.Fatalf("inbox after ack = %+v", res)
	}

	// reject 流程
	res = runCLI(baseEnv, "--profile", "pc", "--json", "send", "REDMI K80 Ultra", filePath)
	json.Unmarshal([]byte(res.stdout), &transfer)
	res = runCLI(baseEnv, "--profile", "phone", "reject", transfer.ID) // 无 --yes 且非交互
	if res.code == 0 {
		t.Fatalf("reject 无 --yes 应拒绝: %+v", res)
	}
	res = runCLI(baseEnv, "--profile", "phone", "reject", transfer.ID, "--yes")
	if res.code != 0 || !strings.Contains(res.stdout, "已拒收") {
		t.Fatalf("reject = %+v", res)
	}

	// unbind 本机并清本地凭证
	res = runCLI(baseEnv, "--profile", "phone", "unbind", "--yes")
	if res.code != 0 {
		t.Fatalf("unbind = %+v", res)
	}
	if _, err := os.Stat(filepath.Join(configDir, "profiles", "phone", "token")); !os.IsNotExist(err) {
		t.Fatal("unbind 后 token 应被删除")
	}
	res = runCLI(baseEnv, "--profile", "phone", "devices")
	if res.code != 3 {
		t.Fatalf("unbind 后 devices = %+v", res)
	}
}

func TestResolveDeviceAmbiguous(t *testing.T) {
	devices := []client.Device{
		{ID: "id-1", Name: "phone"},
		{ID: "id-2", Name: "phone"},
		{ID: "id-3", Name: "pc"},
	}
	if _, err := resolveDevice(devices, "phone"); err == nil || !strings.Contains(err.Error(), "id-1") {
		t.Fatalf("重名应报错并列 ID: %v", err)
	}
	if d, err := resolveDevice(devices, "id-2"); err != nil || d.Name != "phone" {
		t.Fatalf("按 ID 解析: %v %v", d, err)
	}
	if _, err := resolveDevice(devices, "ghost"); !client.IsCode(err, "device_not_found") {
		t.Fatalf("不存在: %v", err)
	}
}

func TestHumanSize(t *testing.T) {
	cases := map[int64]string{0: "0 B", 512: "512 B", 1024: "1.0 KiB", 1536: "1.5 KiB", 4 << 20: "4.0 MiB"}
	for in, want := range cases {
		if got := humanSize(in); got != want {
			t.Errorf("humanSize(%d) = %q, want %q", in, got, want)
		}
	}
}
