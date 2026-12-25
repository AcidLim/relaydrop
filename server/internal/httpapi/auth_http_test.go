package httpapi

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"

	"github.com/AcidLim/relaydrop/server/internal/auth"
	"github.com/AcidLim/relaydrop/server/internal/devices"
	"github.com/AcidLim/relaydrop/server/internal/store"
)

var fastParams = auth.Params{MemoryKiB: 1024, Time: 1, Threads: 1, SaltLen: 16, KeyLen: 32}

func newTestServer(t *testing.T) (*httptest.Server, *devices.Service) {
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
	if _, err := svc.CreateUser(context.Background(), "other", "password-456"); err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(NewMux(Deps{Devices: svc}))
	t.Cleanup(srv.Close)
	return srv, svc
}

func doJSON(t *testing.T, method, url, token, body string) (int, map[string]any, http.Header) {
	t.Helper()
	var reader *strings.Reader
	if body != "" {
		reader = strings.NewReader(body)
	} else {
		reader = strings.NewReader("")
	}
	req, err := http.NewRequest(method, url, reader)
	if err != nil {
		t.Fatal(err)
	}
	if body != "" {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var out map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&out)
	return resp.StatusCode, out, resp.Header
}

func bind(t *testing.T, srv *httptest.Server, username, password, name, platform string) (int, map[string]any) {
	t.Helper()
	body := `{"username":"` + username + `","password":"` + password +
		`","device":{"name":"` + name + `","platform":"` + platform + `","app_version":"0.1.0"}}`
	status, out, _ := doJSON(t, http.MethodPost, srv.URL+"/api/v1/auth/bind", "", body)
	return status, out
}

func errCode(out map[string]any) string {
	e, _ := out["error"].(map[string]any)
	code, _ := e["code"].(string)
	return code
}

// TestFullFlow 覆盖验收流程：绑定两台 -> 列表互相可见 -> 解绑 -> token 401。
func TestFullFlow(t *testing.T) {
	srv, _ := newTestServer(t)

	status, phone := bind(t, srv, "lin", "password-123", "REDMI K80 Ultra", "android")
	if status != http.StatusCreated {
		t.Fatalf("bind phone status %d: %v", status, phone)
	}
	phoneToken, _ := phone["device_token"].(string)
	phoneID, _ := phone["device_id"].(string)
	if !auth.ValidTokenFormat(phoneToken) || phoneID == "" {
		t.Fatalf("bind response: %v", phone)
	}
	dev, _ := phone["device"].(map[string]any)
	if dev["is_self"] != true || dev["online"] != true || dev["platform"] != "android" {
		t.Fatalf("bind device object: %v", dev)
	}

	status, pc := bind(t, srv, "lin", "password-123", "天选6 Pro", "linux")
	if status != http.StatusCreated {
		t.Fatalf("bind pc status %d: %v", status, pc)
	}
	pcToken, _ := pc["device_token"].(string)
	pcID, _ := pc["device_id"].(string)

	// 列表：两台互相可见，is_self 正确。
	status, list, _ := doJSON(t, http.MethodGet, srv.URL+"/api/v1/devices", phoneToken, "")
	if status != http.StatusOK {
		t.Fatalf("list status %d: %v", status, list)
	}
	items, _ := list["items"].([]any)
	if len(items) != 2 {
		t.Fatalf("list items = %v", items)
	}
	seen := map[string]bool{}
	for _, it := range items {
		m, _ := it.(map[string]any)
		seen[m["id"].(string)] = m["is_self"].(bool)
		if m["online"] != true {
			t.Fatalf("device should be online: %v", m)
		}
	}
	if !seen[phoneID] || seen[pcID] {
		t.Fatalf("is_self map wrong: %v", seen)
	}

	// 心跳。
	status, hb, _ := doJSON(t, http.MethodPost, srv.URL+"/api/v1/devices/me/heartbeat", pcToken, "")
	if status != http.StatusOK || hb["inbox_pending_count"].(float64) != 0 || hb["server_time"] == "" {
		t.Fatalf("heartbeat: %d %v", status, hb)
	}

	// 手机远程解绑 PC，PC token 立即 401，列表只剩手机。
	status, _, _ = doJSON(t, http.MethodDelete, srv.URL+"/api/v1/devices/"+pcID, phoneToken, "")
	if status != http.StatusNoContent {
		t.Fatalf("revoke pc status %d", status)
	}
	status, out, _ := doJSON(t, http.MethodGet, srv.URL+"/api/v1/devices", pcToken, "")
	if status != http.StatusUnauthorized || errCode(out) != "unauthorized" {
		t.Fatalf("revoked token: %d %v", status, out)
	}
	_, list, _ = doJSON(t, http.MethodGet, srv.URL+"/api/v1/devices", phoneToken, "")
	if items, _ := list["items"].([]any); len(items) != 1 {
		t.Fatalf("list after revoke: %v", list)
	}

	// 解绑本机。
	status, _, _ = doJSON(t, http.MethodDelete, srv.URL+"/api/v1/devices/me", phoneToken, "")
	if status != http.StatusNoContent {
		t.Fatalf("revoke me status %d", status)
	}
	status, _, _ = doJSON(t, http.MethodGet, srv.URL+"/api/v1/devices", phoneToken, "")
	if status != http.StatusUnauthorized {
		t.Fatalf("self-revoked token status %d", status)
	}
}

func TestBindErrorsAndServerInfo(t *testing.T) {
	srv, _ := newTestServer(t)

	// server-info 无需认证，字段齐全。
	status, info, _ := doJSON(t, http.MethodGet, srv.URL+"/api/v1/server-info", "", "")
	if status != http.StatusOK || info["protocol_version"] != "1.1" || info["name"] != "RelayDrop" {
		t.Fatalf("server-info: %d %v", status, info)
	}
	limits, _ := info["limits"].(map[string]any)
	if limits["heartbeat_online_seconds"].(float64) != 90 ||
		limits["default_chunk_size"].(float64) != 4194304 ||
		limits["storage_quota"].(float64) != 10737418240 {
		t.Fatalf("limits: %v", limits)
	}
	features, _ := info["features"].(map[string]any)
	// websocket 自 T10 起为 true。
	if features["registration_enabled"] != false || features["websocket"] != true {
		t.Fatalf("features: %v", features)
	}

	// 密码错误 / 用户不存在：同一 401 invalid_credentials。
	for _, tc := range [][2]string{{"lin", "wrong-password"}, {"nobody", "password-123"}} {
		status, out := bind(t, srv, tc[0], tc[1], "x", "cli")
		if status != http.StatusUnauthorized || errCode(out) != "invalid_credentials" {
			t.Fatalf("bind %v: %d %v", tc, status, out)
		}
	}
	// 设备名缺失 -> 400；坏 JSON -> 400。
	status, out := bind(t, srv, "lin", "password-123", "", "cli")
	if status != http.StatusBadRequest || errCode(out) != "invalid_request" {
		t.Fatalf("empty name: %d %v", status, out)
	}
	status, out, _ = doJSON(t, http.MethodPost, srv.URL+"/api/v1/auth/bind", "", "{not json")
	if status != http.StatusBadRequest || errCode(out) != "invalid_request" {
		t.Fatalf("bad json: %d %v", status, out)
	}
	// 无 token 访问需认证接口 -> 401 unauthorized。
	status, out, _ = doJSON(t, http.MethodGet, srv.URL+"/api/v1/devices", "", "")
	if status != http.StatusUnauthorized || errCode(out) != "unauthorized" {
		t.Fatalf("no token: %d %v", status, out)
	}
	// 未知路径 -> 404 not_found；方法不对 -> 405 JSON。
	status, out, _ = doJSON(t, http.MethodGet, srv.URL+"/api/v1/nope", "", "")
	if status != http.StatusNotFound || errCode(out) != "not_found" {
		t.Fatalf("unknown path: %d %v", status, out)
	}
	status, _, hdr := doJSON(t, http.MethodGet, srv.URL+"/api/v1/auth/bind", "", "")
	if status != http.StatusMethodNotAllowed || hdr.Get("Allow") != http.MethodPost {
		t.Fatalf("wrong method: %d allow=%s", status, hdr.Get("Allow"))
	}
}

func TestCrossAccountIsolation(t *testing.T) {
	srv, _ := newTestServer(t)
	_, mine := bind(t, srv, "lin", "password-123", "phone", "android")
	_, theirs := bind(t, srv, "other", "password-456", "other-pc", "linux")
	myToken := mine["device_token"].(string)
	theirID := theirs["device_id"].(string)

	// 列表看不到对方。
	_, list, _ := doJSON(t, http.MethodGet, srv.URL+"/api/v1/devices", myToken, "")
	if items, _ := list["items"].([]any); len(items) != 1 {
		t.Fatalf("cross-account list leak: %v", list)
	}
	// 解绑对方设备 -> 404 device_not_found（不泄露存在性）。
	status, out, _ := doJSON(t, http.MethodDelete, srv.URL+"/api/v1/devices/"+theirID, myToken, "")
	if status != http.StatusNotFound || errCode(out) != "device_not_found" {
		t.Fatalf("cross-account revoke: %d %v", status, out)
	}
}

func TestProtocolVersionHeader(t *testing.T) {
	srv, _ := newTestServer(t)
	req, _ := http.NewRequest(http.MethodGet, srv.URL+"/api/v1/server-info", nil)
	req.Header.Set("X-RelayDrop-Protocol", "2.0")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var out map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&out)
	if resp.StatusCode != http.StatusUpgradeRequired || errCode(out) != "protocol_version_unsupported" {
		t.Fatalf("protocol 2.0: %d %v", resp.StatusCode, out)
	}
	details, _ := out["error"].(map[string]any)["details"].(map[string]any)
	if details["server_protocol_version"] != "1.1" {
		t.Fatalf("426 details: %v", details)
	}

	req, _ = http.NewRequest(http.MethodGet, srv.URL+"/api/v1/server-info", nil)
	req.Header.Set("X-RelayDrop-Protocol", "1.5") // 同主版本兼容
	resp2, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp2.Body.Close()
	if resp2.StatusCode != http.StatusOK {
		t.Fatalf("protocol 1.5 status %d", resp2.StatusCode)
	}
}

func TestClientIPTrustProxy(t *testing.T) {
	req := httptest.NewRequest(http.MethodPost, "/api/v1/auth/bind", nil)
	req.RemoteAddr = "10.0.0.1:1234"
	// 客户端伪造左侧值，反代追加真实来源在最右侧：取最右侧。
	req.Header.Set("X-Forwarded-For", "1.1.1.1, 2.2.2.2")
	if got := clientIP(req, true); got != "2.2.2.2" {
		t.Fatalf("trustProxy XFF = %s, want 2.2.2.2", got)
	}
	if got := clientIP(req, false); got != "10.0.0.1" {
		t.Fatalf("no trustProxy = %s, want RemoteAddr", got)
	}
	req.Header.Set("X-Forwarded-For", "garbage, also-bad")
	if got := clientIP(req, true); got != "10.0.0.1" {
		t.Fatalf("invalid XFF fallback = %s, want RemoteAddr", got)
	}
}
