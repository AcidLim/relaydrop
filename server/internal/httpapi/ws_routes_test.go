package httpapi

// T10 WebSocket 路由测试：鉴权、升级校验、连接上限、事件到达。
// 原始帧客户端与 notify 包测试同理（标准库实现，无第三方 WS 库）。

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/AcidLim/relaydrop/server/internal/devices"
	"github.com/AcidLim/relaydrop/server/internal/notify"
	"github.com/AcidLim/relaydrop/server/internal/store"
)

func newWSTestServer(t *testing.T, hub *notify.Hub) *httptest.Server {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	svc, err := devices.NewService(st, devices.Config{PasswordParams: fastParams})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := svc.CreateUser(context.Background(), "lin", "password-123"); err != nil {
		t.Fatal(err)
	}
	mux := NewMux(Deps{Devices: svc})
	RegisterWebSocketRoutes(mux, WebSocketDeps{Hub: hub, Auth: svc})
	srv := httptest.NewServer(hub.Observe(mux))
	t.Cleanup(srv.Close)
	t.Cleanup(hub.Close)
	return srv
}

// dialWSRaw 发起 WS 握手，返回连接与 HTTP 状态行。
func dialWSRaw(t *testing.T, srv *httptest.Server, token string) (net.Conn, *bufio.Reader, string) {
	t.Helper()
	addr := strings.TrimPrefix(srv.URL, "http://")
	conn, err := net.DialTimeout("tcp", addr, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	keyBytes := make([]byte, 16)
	_, _ = rand.Read(keyBytes)
	auth := ""
	if token != "" {
		auth = "Authorization: Bearer " + token + "\r\n"
	}
	fmt.Fprintf(conn,
		"GET /api/v1/ws HTTP/1.1\r\nHost: %s\r\n%s"+
			"Upgrade: websocket\r\nConnection: Upgrade\r\n"+
			"Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n",
		addr, auth, base64.StdEncoding.EncodeToString(keyBytes))
	reader := bufio.NewReader(conn)
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	status, err := reader.ReadString('\n')
	if err != nil {
		t.Fatalf("read status: %v", err)
	}
	return conn, reader, strings.TrimSpace(status)
}

func readWSEvent(t *testing.T, conn net.Conn, reader *bufio.Reader) notify.Event {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	// 跳过握手响应头（首帧前可能还有头行未读完时由调用方处理；
	// 本辅助只在头已读完后调用）。
	var header [2]byte
	if _, err := io.ReadFull(reader, header[:]); err != nil {
		t.Fatalf("read frame: %v", err)
	}
	length := int64(header[1] & 0x7F)
	if length == 126 {
		var ext [2]byte
		_, _ = io.ReadFull(reader, ext[:])
		length = int64(binary.BigEndian.Uint16(ext[:]))
	}
	payload := make([]byte, length)
	if _, err := io.ReadFull(reader, payload); err != nil {
		t.Fatalf("read payload: %v", err)
	}
	var ev notify.Event
	if err := json.Unmarshal(payload, &ev); err != nil {
		t.Fatalf("event json %q: %v", payload, err)
	}
	return ev
}

func drainHeaders(t *testing.T, reader *bufio.Reader) {
	t.Helper()
	for {
		line, err := reader.ReadString('\n')
		if err != nil {
			t.Fatal(err)
		}
		if line == "\r\n" {
			return
		}
	}
}

func TestWebSocketAuthAndPush(t *testing.T) {
	hub := notify.NewHub(notify.Config{PingInterval: time.Hour}, nil)
	srv := newWSTestServer(t, hub)

	// server-info 应报告 websocket: true。
	status, info, _ := doJSON(t, http.MethodGet, srv.URL+"/api/v1/server-info", "", "")
	features, _ := info["features"].(map[string]any)
	if status != 200 || features["websocket"] != true {
		t.Fatalf("server-info features = %v", features)
	}

	// 无 token / 坏 token → 401，不升级。
	if _, _, line := dialWSRaw(t, srv, ""); !strings.Contains(line, "401") {
		t.Fatalf("no token status = %q, want 401", line)
	}
	if _, _, line := dialWSRaw(t, srv, "invalid-token"); !strings.Contains(line, "401") {
		t.Fatalf("bad token status = %q, want 401", line)
	}

	_, phone := bind(t, srv, "lin", "password-123", "phone", "android")
	phoneToken, _ := phone["device_token"].(string)
	_, pc := bind(t, srv, "lin", "password-123", "pc", "linux")
	pcToken, _ := pc["device_token"].(string)
	pcID, _ := pc["device_id"].(string)

	// 带 token 但非升级请求 → 400 invalid_request。
	status, out, _ := doJSON(t, http.MethodGet, srv.URL+"/api/v1/ws", pcToken, "")
	if status != 400 || errCode(out) != "invalid_request" {
		t.Fatalf("non-upgrade status %d out %v", status, out)
	}

	// 正常连接：hello 首帧，随后收到定向事件。
	conn, reader, line := dialWSRaw(t, srv, pcToken)
	if !strings.Contains(line, "101") {
		t.Fatalf("upgrade status = %q, want 101", line)
	}
	drainHeaders(t, reader)
	if ev := readWSEvent(t, conn, reader); ev.Type != notify.EventHello || ev.DeviceID != pcID {
		t.Fatalf("first event = %+v, want hello for pc", ev)
	}
	hub.PublishToDevices([]string{pcID}, notify.Event{
		Type: notify.EventTransferReady, TransferID: "t1", Status: "ready",
	})
	if ev := readWSEvent(t, conn, reader); ev.Type != notify.EventTransferReady || ev.TransferID != "t1" {
		t.Fatalf("pushed event = %+v", ev)
	}
	_ = phoneToken
}

func TestWebSocketConnectionLimit(t *testing.T) {
	hub := notify.NewHub(notify.Config{PingInterval: time.Hour, MaxPerDevice: 1}, nil)
	srv := newWSTestServer(t, hub)
	_, pc := bind(t, srv, "lin", "password-123", "pc", "linux")
	pcToken, _ := pc["device_token"].(string)

	conn, reader, line := dialWSRaw(t, srv, pcToken)
	if !strings.Contains(line, "101") {
		t.Fatalf("first upgrade = %q", line)
	}
	drainHeaders(t, reader)
	_ = readWSEvent(t, conn, reader) // hello

	// 同设备第二条连接超上限 → 429 + Retry-After。
	req, _ := http.NewRequest(http.MethodGet, srv.URL+"/api/v1/ws", nil)
	req.Header.Set("Authorization", "Bearer "+pcToken)
	req.Header.Set("Upgrade", "websocket")
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Sec-WebSocket-Key", base64.StdEncoding.EncodeToString(make([]byte, 16)))
	req.Header.Set("Sec-WebSocket-Version", "13")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var body map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&body)
	if resp.StatusCode != 429 || errCode(body) != "rate_limited" ||
		resp.Header.Get("Retry-After") == "" {
		t.Fatalf("limit resp %d %v retry-after %q",
			resp.StatusCode, body, resp.Header.Get("Retry-After"))
	}
}
