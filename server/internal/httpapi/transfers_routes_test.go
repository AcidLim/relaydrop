package httpapi_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"

	_ "modernc.org/sqlite"

	"github.com/AcidLim/relaydrop/server/internal/httpapi"
	"github.com/AcidLim/relaydrop/server/internal/storage"
	"github.com/AcidLim/relaydrop/server/internal/store"
	"github.com/AcidLim/relaydrop/server/internal/transfers"
)

var (
	sender    = transfers.Principal{UserID: "user-1", DeviceID: "dev-a", DeviceName: "Phone"}
	recipient = transfers.Principal{UserID: "user-1", DeviceID: "dev-b", DeviceName: "PC"}
)

func shaHex(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func newMux(t *testing.T) http.Handler {
	t.Helper()
	dir := t.TempDir()
	db, err := sql.Open("sqlite", filepath.Join(dir, "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	db.SetMaxOpenConns(1)
	t.Cleanup(func() { db.Close() })
	if _, err := db.Exec(`CREATE TABLE devices (
		id TEXT PRIMARY KEY, user_id TEXT NOT NULL, name TEXT NOT NULL,
		platform TEXT, app_version TEXT, token_hash TEXT,
		last_seen_at TEXT, created_at TEXT, revoked_at TEXT)`); err != nil {
		t.Fatal(err)
	}
	for _, d := range [][3]string{{"dev-a", "user-1", "Phone"}, {"dev-b", "user-1", "PC"}} {
		if _, err := db.Exec(`INSERT INTO devices (id, user_id, name) VALUES (?, ?, ?)`,
			d[0], d[1], d[2]); err != nil {
			t.Fatal(err)
		}
	}
	st := store.NewTransferStore(db)
	if err := st.MigrateTransfers(context.Background()); err != nil {
		t.Fatal(err)
	}
	local, err := storage.NewLocal(filepath.Join(dir, "staging"))
	if err != nil {
		t.Fatal(err)
	}
	cfg := transfers.DefaultConfig()
	cfg.MinChunkSize = 4
	cfg.DefaultChunkSize = 4
	cfg.MaxChunkSize = 16
	svc := transfers.NewService(st, local, nil, cfg)
	mux := http.NewServeMux()
	httpapi.RegisterTransferRoutes(mux, httpapi.TransferDeps{Service: svc})
	// 测试中间件：用 X-Test-Device 头模拟 T02 认证注入。
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.Header.Get("X-Test-Device") {
		case "dev-a":
			r = r.WithContext(httpapi.WithPrincipal(r.Context(), sender))
		case "dev-b":
			r = r.WithContext(httpapi.WithPrincipal(r.Context(), recipient))
		}
		mux.ServeHTTP(w, r)
	})
}

func do(t *testing.T, h http.Handler, method, path, device string,
	body io.Reader, headers map[string]string) (*http.Response, []byte) {
	t.Helper()
	req := httptest.NewRequest(method, path, body)
	if device != "" {
		req.Header.Set("X-Test-Device", device)
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	resp := rec.Result()
	data, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	return resp, data
}

func errorCode(t *testing.T, data []byte) string {
	t.Helper()
	var body struct {
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal(data, &body); err != nil {
		t.Fatalf("bad error body %s: %v", data, err)
	}
	return body.Error.Code
}

// setupAccepted 走完创建→上传→complete→accept，返回 transfer/file ID。
func setupAccepted(t *testing.T, h http.Handler, content []byte) (string, string) {
	t.Helper()
	createBody, _ := json.Marshal(map[string]any{
		"recipient_device_id": "dev-b",
		"files": []map[string]any{
			{"name": "照片.bin", "size": len(content), "sha256": shaHex(content), "mime": "application/octet-stream"},
		},
	})
	resp, data := do(t, h, "POST", "/api/v1/transfers", "dev-a", bytes.NewReader(createBody), nil)
	if resp.StatusCode != 201 {
		t.Fatalf("create = %d %s", resp.StatusCode, data)
	}
	var tr transfers.Transfer
	if err := json.Unmarshal(data, &tr); err != nil {
		t.Fatal(err)
	}
	file := tr.Files[0]
	for i := int64(0); i < file.ChunkCount; i++ {
		start := i * tr.ChunkSize
		end := start + tr.ChunkSize
		if end > int64(len(content)) {
			end = int64(len(content))
		}
		chunk := content[start:end]
		resp, data = do(t, h, "PUT",
			fmt.Sprintf("/api/v1/transfers/%s/files/%s/chunks/%d", tr.ID, file.ID, i),
			"dev-a", bytes.NewReader(chunk),
			map[string]string{"X-Chunk-Sha256": shaHex(chunk)})
		if resp.StatusCode != 200 {
			t.Fatalf("chunk %d = %d %s", i, resp.StatusCode, data)
		}
	}
	resp, data = do(t, h, "POST", "/api/v1/transfers/"+tr.ID+"/complete", "dev-a", nil, nil)
	if resp.StatusCode != 200 {
		t.Fatalf("complete = %d %s", resp.StatusCode, data)
	}
	resp, data = do(t, h, "POST", "/api/v1/transfers/"+tr.ID+"/accept", "dev-b", nil, nil)
	if resp.StatusCode != 200 {
		t.Fatalf("accept = %d %s", resp.StatusCode, data)
	}
	return tr.ID, file.ID
}

func TestHTTPFlowAndRange(t *testing.T) {
	h := newMux(t)
	content := []byte("0123456789ABCDEF") // 16 字节
	tid, fid := setupAccepted(t, h, content)
	url := fmt.Sprintf("/api/v1/transfers/%s/files/%s/content", tid, fid)

	// 全文下载 + 响应头。
	resp, data := do(t, h, "GET", url, "dev-b", nil, nil)
	if resp.StatusCode != 200 || !bytes.Equal(data, content) {
		t.Fatalf("full = %d %q", resp.StatusCode, data)
	}
	if resp.Header.Get("ETag") != `"`+shaHex(content)+`"` ||
		resp.Header.Get("Accept-Ranges") != "bytes" {
		t.Fatalf("headers = %v", resp.Header)
	}
	// 单段 Range。
	resp, data = do(t, h, "GET", url, "dev-b", nil, map[string]string{"Range": "bytes=4-7"})
	if resp.StatusCode != 206 || string(data) != "4567" ||
		resp.Header.Get("Content-Range") != "bytes 4-7/16" {
		t.Fatalf("range = %d %q %v", resp.StatusCode, data, resp.Header)
	}
	// 开放段与后缀段。
	resp, data = do(t, h, "GET", url, "dev-b", nil, map[string]string{"Range": "bytes=14-"})
	if resp.StatusCode != 206 || string(data) != "EF" {
		t.Fatalf("open range = %d %q", resp.StatusCode, data)
	}
	resp, data = do(t, h, "GET", url, "dev-b", nil, map[string]string{"Range": "bytes=-3"})
	if resp.StatusCode != 206 || string(data) != "DEF" {
		t.Fatalf("suffix range = %d %q", resp.StatusCode, data)
	}
	// 起点越界 → 416 + Content-Range bytes */16。
	resp, data = do(t, h, "GET", url, "dev-b", nil, map[string]string{"Range": "bytes=16-"})
	if resp.StatusCode != 416 || resp.Header.Get("Content-Range") != "bytes */16" ||
		errorCode(t, data) != "range_not_satisfiable" {
		t.Fatalf("416 = %d %v %s", resp.StatusCode, resp.Header, data)
	}
	// 多段 Range 忽略 → 200 全文。
	resp, data = do(t, h, "GET", url, "dev-b", nil, map[string]string{"Range": "bytes=0-1,4-5"})
	if resp.StatusCode != 200 || !bytes.Equal(data, content) {
		t.Fatalf("multi range = %d %q", resp.StatusCode, data)
	}
	// If-Range 不一致 → 200 全文；一致 → 206。
	resp, _ = do(t, h, "GET", url, "dev-b", nil, map[string]string{
		"Range": "bytes=0-3", "If-Range": `"deadbeef"`})
	if resp.StatusCode != 200 {
		t.Fatalf("if-range mismatch = %d", resp.StatusCode)
	}
	resp, data = do(t, h, "GET", url, "dev-b", nil, map[string]string{
		"Range": "bytes=0-3", "If-Range": `"` + shaHex(content) + `"`})
	if resp.StatusCode != 206 || string(data) != "0123" {
		t.Fatalf("if-range match = %d %q", resp.StatusCode, data)
	}
	// 发送方不能下载 → 404。
	resp, data = do(t, h, "GET", url, "dev-a", nil, nil)
	if resp.StatusCode != 404 || errorCode(t, data) != "transfer_not_found" {
		t.Fatalf("sender download = %d %s", resp.StatusCode, data)
	}
}

func TestHTTPAuthAndErrors(t *testing.T) {
	h := newMux(t)
	// 无认证 → 401 unauthorized。
	resp, data := do(t, h, "GET", "/api/v1/inbox", "", nil, nil)
	if resp.StatusCode != 401 || errorCode(t, data) != "unauthorized" {
		t.Fatalf("unauth = %d %s", resp.StatusCode, data)
	}
	// 发给自己 → 422 cannot_send_to_self。
	body, _ := json.Marshal(map[string]any{
		"recipient_device_id": "dev-a",
		"files":               []map[string]any{{"name": "a", "size": 1, "sha256": shaHex([]byte("x"))}},
	})
	resp, data = do(t, h, "POST", "/api/v1/transfers", "dev-a", bytes.NewReader(body), nil)
	if resp.StatusCode != 422 || errorCode(t, data) != "cannot_send_to_self" {
		t.Fatalf("self = %d %s", resp.StatusCode, data)
	}
	// 坏 JSON → 400。
	resp, data = do(t, h, "POST", "/api/v1/transfers", "dev-a",
		bytes.NewReader([]byte("{oops")), nil)
	if resp.StatusCode != 400 || errorCode(t, data) != "invalid_request" {
		t.Fatalf("bad json = %d %s", resp.StatusCode, data)
	}
	// role 缺失 → 400。
	resp, data = do(t, h, "GET", "/api/v1/transfers", "dev-a", nil, nil)
	if resp.StatusCode != 400 || errorCode(t, data) != "invalid_request" {
		t.Fatalf("no role = %d %s", resp.StatusCode, data)
	}
	// 未知传输 → 404 transfer_not_found。
	resp, data = do(t, h, "GET", "/api/v1/transfers/nope", "dev-a", nil, nil)
	if resp.StatusCode != 404 || errorCode(t, data) != "transfer_not_found" {
		t.Fatalf("unknown = %d %s", resp.StatusCode, data)
	}
	// 收件箱空列表结构。
	resp, data = do(t, h, "GET", "/api/v1/inbox", "dev-b", nil, nil)
	if resp.StatusCode != 200 || string(data) != "{\"items\":[],\"next_cursor\":null}\n" {
		t.Fatalf("inbox = %d %s", resp.StatusCode, data)
	}
}

// 协议 1.1：传输路由与 auth/devices 路由一致——方法不对返回
// JSON 405 + Allow，未知子路径 JSON 404，协议头损坏 400、
// 主版本不兼容 426；Idempotency-Key 重复创建返回同一传输。
func TestHTTPProtocol11Alignment(t *testing.T) {
	h := newMux(t)

	// DELETE /transfers/{id} 不存在该方法 → 405 JSON + Allow: GET, HEAD。
	resp, data := do(t, h, "DELETE", "/api/v1/transfers/some-id", "dev-a", nil, nil)
	if resp.StatusCode != 405 || errorCode(t, data) != "invalid_request" ||
		resp.Header.Get("Allow") != "GET, HEAD" {
		t.Fatalf("405 = %d allow=%q body=%s", resp.StatusCode, resp.Header.Get("Allow"), data)
	}
	// PUT /transfers → Allow 列出 POST 与 GET, HEAD。
	resp, _ = do(t, h, "PUT", "/api/v1/transfers", "dev-a", nil, nil)
	if resp.StatusCode != 405 || resp.Header.Get("Allow") != "GET, HEAD, POST" {
		t.Fatalf("405 transfers = %d allow=%q", resp.StatusCode, resp.Header.Get("Allow"))
	}
	// 未知子路径 → JSON 404 not_found。
	resp, data = do(t, h, "GET", "/api/v1/transfers/some-id/bogus", "dev-a", nil, nil)
	if resp.StatusCode != 404 || errorCode(t, data) != "not_found" {
		t.Fatalf("unknown subpath = %d %s", resp.StatusCode, data)
	}
	// 协议头损坏 → 400；主版本 2 → 426（传输路由同样生效）。
	resp, data = do(t, h, "GET", "/api/v1/inbox", "dev-a", nil,
		map[string]string{"X-RelayDrop-Protocol": "abc"})
	if resp.StatusCode != 400 || errorCode(t, data) != "invalid_request" {
		t.Fatalf("malformed protocol header = %d %s", resp.StatusCode, data)
	}
	resp, data = do(t, h, "GET", "/api/v1/inbox", "dev-a", nil,
		map[string]string{"X-RelayDrop-Protocol": "2.0"})
	if resp.StatusCode != 426 || errorCode(t, data) != "protocol_version_unsupported" {
		t.Fatalf("protocol 2.0 = %d %s", resp.StatusCode, data)
	}

	// Idempotency-Key：同 key 两次 POST 返回同一传输 ID，均 201。
	content := []byte("0123456789")
	createBody, _ := json.Marshal(map[string]any{
		"recipient_device_id": "dev-b",
		"files": []map[string]any{
			{"name": "a.bin", "size": len(content), "sha256": shaHex(content)},
		},
	})
	var ids []string
	for i := 0; i < 2; i++ {
		resp, data = do(t, h, "POST", "/api/v1/transfers", "dev-a",
			bytes.NewReader(createBody),
			map[string]string{"Idempotency-Key": "http-key-1"})
		if resp.StatusCode != 201 {
			t.Fatalf("create %d = %d %s", i, resp.StatusCode, data)
		}
		var tr transfers.Transfer
		if err := json.Unmarshal(data, &tr); err != nil {
			t.Fatal(err)
		}
		ids = append(ids, tr.ID)
	}
	if ids[0] != ids[1] {
		t.Fatalf("idempotent create ids = %v", ids)
	}
	// key 格式非法（含空格）→ 400 invalid_request。
	resp, data = do(t, h, "POST", "/api/v1/transfers", "dev-a",
		bytes.NewReader(createBody),
		map[string]string{"Idempotency-Key": "bad key"})
	if resp.StatusCode != 400 || errorCode(t, data) != "invalid_request" {
		t.Fatalf("bad idempotency key = %d %s", resp.StatusCode, data)
	}
}
