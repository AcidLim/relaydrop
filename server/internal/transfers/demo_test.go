package transfers_test

// 验收演示（T03 提示词）：创建 → 分块上传（重复一块、跳过再补）→
// complete → 收件箱 → accept → Range 下载 → ack → 暂存删除。
// 运行：RELAYDROP_DEMO=1 go test ./internal/transfers/ -run TestDemoFlow -v
// 未设环境变量时跳过，不影响常规测试套件。

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/AcidLim/relaydrop/server/internal/httpapi"
	"github.com/AcidLim/relaydrop/server/internal/storage"
	"github.com/AcidLim/relaydrop/server/internal/store"
	"github.com/AcidLim/relaydrop/server/internal/transfers"
)

func TestDemoFlow(t *testing.T) {
	if os.Getenv("RELAYDROP_DEMO") == "" {
		t.Skip("set RELAYDROP_DEMO=1 to run the acceptance demo")
	}
	dir := t.TempDir()
	staging := filepath.Join(dir, "staging")
	db, err := sql.Open("sqlite", filepath.Join(dir, "relaydrop.db"))
	if err != nil {
		t.Fatal(err)
	}
	db.SetMaxOpenConns(1)
	defer db.Close()
	// T02 的 devices 表替身（真实装配由 T02 建表并做认证）。
	if _, err := db.Exec(`CREATE TABLE devices (
		id TEXT PRIMARY KEY, user_id TEXT NOT NULL, name TEXT NOT NULL,
		platform TEXT, app_version TEXT, token_hash TEXT,
		last_seen_at TEXT, created_at TEXT, revoked_at TEXT)`); err != nil {
		t.Fatal(err)
	}
	for _, d := range [][3]string{{"dev-phone", "user-lin", "REDMI K80 Ultra"}, {"dev-pc", "user-lin", "天选6 Pro"}} {
		if _, err := db.Exec(`INSERT INTO devices (id, user_id, name) VALUES (?, ?, ?)`,
			d[0], d[1], d[2]); err != nil {
			t.Fatal(err)
		}
	}
	st := store.NewTransferStore(db)
	if err := st.MigrateTransfers(context.Background()); err != nil {
		t.Fatal(err)
	}
	local, err := storage.NewLocal(staging)
	if err != nil {
		t.Fatal(err)
	}
	svc := transfers.NewService(st, local, nil, transfers.DefaultConfig())
	mux := http.NewServeMux()
	httpapi.RegisterTransferRoutes(mux, httpapi.TransferDeps{Service: svc})
	// 模拟 T02 认证中间件：X-Device 头 → Principal 注入 context。
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.Header.Get("X-Device") {
		case "dev-phone":
			r = r.WithContext(httpapi.WithPrincipal(r.Context(),
				transfers.Principal{UserID: "user-lin", DeviceID: "dev-phone", DeviceName: "REDMI K80 Ultra"}))
		case "dev-pc":
			r = r.WithContext(httpapi.WithPrincipal(r.Context(),
				transfers.Principal{UserID: "user-lin", DeviceID: "dev-pc", DeviceName: "天选6 Pro"}))
		}
		mux.ServeHTTP(w, r)
	})
	server := httptest.NewServer(handler)
	defer server.Close()

	call := func(method, path, device string, body io.Reader, headers map[string]string) (int, []byte, http.Header) {
		t.Helper()
		req, err := http.NewRequest(method, server.URL+path, body)
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("X-Device", device)
		for k, v := range headers {
			req.Header.Set(k, v)
		}
		resp, err := server.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		data, _ := io.ReadAll(resp.Body)
		return resp.StatusCode, data, resp.Header
	}

	// 2.5 MiB 确定性内容，chunk 协商为 1 MiB → 3 块。
	content := make([]byte, 2<<20+512<<10)
	for i := range content {
		content[i] = byte(i*31 + 7)
	}
	fmt.Printf("文件 %d 字节 sha256=%s\n", len(content), shaHex(content))

	createBody, _ := json.Marshal(map[string]any{
		"recipient_device_id":  "dev-pc",
		"message":              "照片在里面",
		"preferred_chunk_size": 1 << 20,
		"files": []map[string]any{
			{"name": "IMG_0001.jpg", "size": len(content), "sha256": shaHex(content), "mime": "image/jpeg"},
		},
	})
	status, data, _ := call("POST", "/api/v1/transfers", "dev-phone", bytes.NewReader(createBody), nil)
	fmt.Printf("1. 创建传输 → %d\n", status)
	var tr transfers.Transfer
	if err := json.Unmarshal(data, &tr); err != nil {
		t.Fatal(err)
	}
	file := tr.Files[0]
	fmt.Printf("   transfer=%s file=%s chunk_size=%d chunk_count=%d status=%s expires_at=%s\n",
		tr.ID, file.ID, tr.ChunkSize, file.ChunkCount, tr.Status, tr.ExpiresAt)

	upload := func(index int64) {
		start := index * tr.ChunkSize
		end := start + tr.ChunkSize
		if end > int64(len(content)) {
			end = int64(len(content))
		}
		chunk := content[start:end]
		status, data, _ := call("PUT",
			fmt.Sprintf("/api/v1/transfers/%s/files/%s/chunks/%d", tr.ID, file.ID, index),
			"dev-phone", bytes.NewReader(chunk),
			map[string]string{"X-Chunk-Sha256": shaHex(chunk)})
		fmt.Printf("   PUT chunk %d (%d 字节) → %d %s", index, len(chunk), status, data)
		if status != 200 {
			t.Fatalf("chunk %d status %d", index, status)
		}
	}
	fmt.Println("2. 分块上传：先传 0、2（跳过 1），再重复传 2")
	upload(0)
	upload(2)
	upload(2) // 幂等重复

	status, data, _ = call("GET",
		fmt.Sprintf("/api/v1/transfers/%s/files/%s", tr.ID, file.ID), "dev-phone", nil, nil)
	fmt.Printf("3. 查位图（续传）→ %d %s", status, data)

	status, data, _ = call("POST", "/api/v1/transfers/"+tr.ID+"/complete", "dev-phone", nil, nil)
	fmt.Printf("4. 块未齐就 complete → %d %s", status, data)
	if status != 409 {
		t.Fatalf("incomplete complete status %d", status)
	}

	fmt.Println("5. 补传跳过的 chunk 1")
	upload(1)
	status, data, _ = call("POST", "/api/v1/transfers/"+tr.ID+"/complete", "dev-phone", nil, nil)
	if err := json.Unmarshal(data, &tr); err != nil {
		t.Fatal(err)
	}
	fmt.Printf("6. complete → %d status=%s ready_at=%s expires_at=%s\n",
		status, tr.Status, *tr.ReadyAt, tr.ExpiresAt)

	status, data, _ = call("GET", "/api/v1/inbox", "dev-pc", nil, nil)
	var inbox transfers.ListResult
	if err := json.Unmarshal(data, &inbox); err != nil {
		t.Fatal(err)
	}
	fmt.Printf("7. PC 收件箱 → %d，共 %d 项，首项来自 %s，附言 %q\n",
		status, len(inbox.Items), inbox.Items[0].SenderNameSnapshot, *inbox.Items[0].Message)

	status, data, _ = call("POST", "/api/v1/transfers/"+tr.ID+"/accept", "dev-pc", nil, nil)
	if err := json.Unmarshal(data, &tr); err != nil {
		t.Fatal(err)
	}
	fmt.Printf("8. accept → %d status=%s\n", status, tr.Status)

	contentURL := fmt.Sprintf("/api/v1/transfers/%s/files/%s/content", tr.ID, file.ID)
	status, data, header := call("GET", contentURL, "dev-pc", nil,
		map[string]string{"Range": "bytes=1048576-1049599"})
	fmt.Printf("9. Range 下载 bytes=1048576-1049599 → %d Content-Range=%s 段长=%d 与原文一致=%v\n",
		status, header.Get("Content-Range"), len(data),
		bytes.Equal(data, content[1048576:1049600]))
	if status != 206 || !bytes.Equal(data, content[1048576:1049600]) {
		t.Fatal("range download mismatch")
	}

	status, data, header = call("GET", contentURL, "dev-pc", nil, nil)
	fmt.Printf("10. 全文下载 → %d %d 字节 ETag=%s 哈希一致=%v\n",
		status, len(data), header.Get("ETag"), shaHex(data) == shaHex(content))

	entries, _ := os.ReadDir(staging)
	fmt.Printf("11. ack 前暂存目录文件数=%d\n", len(entries))
	status, data, _ = call("POST", "/api/v1/transfers/"+tr.ID+"/ack", "dev-pc", nil, nil)
	if err := json.Unmarshal(data, &tr); err != nil {
		t.Fatal(err)
	}
	fmt.Printf("12. ack → %d status=%s finished_at=%s\n", status, tr.Status, *tr.FinishedAt)
	entries, _ = os.ReadDir(staging)
	fmt.Printf("13. ack 后暂存目录文件数=%d（应为 0）\n", len(entries))
	if len(entries) != 0 {
		t.Fatal("暂存未清理")
	}
	fmt.Println("演示全部通过 ✔")
}
