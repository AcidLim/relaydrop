package client

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestConfigSaveLoadAndPermissions(t *testing.T) {
	dir := t.TempDir()
	store, err := NewStore(dir, "")
	if err != nil {
		t.Fatal(err)
	}
	if store.Exists() {
		t.Fatal("空目录不应 Exists")
	}
	if _, _, err := store.Load(); !errors.Is(err, ErrNotBound) {
		t.Fatalf("Load 未绑定 err = %v", err)
	}

	cfg := &Config{
		Server: "https://nas.example.com", Username: "lin",
		DeviceID: "device-1", DeviceName: "天选6 Pro", BoundAt: time.Now().UTC(),
	}
	if err := store.Save(cfg, "secret-token"); err != nil {
		t.Fatal(err)
	}
	if !store.Exists() {
		t.Fatal("保存后应 Exists")
	}

	// token 与 config 必须是 0600，profile 目录 0700
	for _, p := range []string{store.tokenPath(), store.configPath()} {
		info, err := os.Stat(p)
		if err != nil {
			t.Fatal(err)
		}
		if perm := info.Mode().Perm(); perm != 0o600 {
			t.Errorf("%s 权限 = %o, want 600", p, perm)
		}
	}
	if info, _ := os.Stat(store.profileDir()); info.Mode().Perm() != 0o700 {
		t.Errorf("profile 目录权限 = %o, want 700", info.Mode().Perm())
	}

	loaded, token, err := store.Load()
	if err != nil {
		t.Fatal(err)
	}
	if token != "secret-token" || loaded.DeviceID != "device-1" || loaded.Server != cfg.Server {
		t.Fatalf("loaded = %+v token=%q", loaded, token)
	}

	// config.json 里不能出现 token 明文
	raw, _ := os.ReadFile(store.configPath())
	if string(raw) == "" || contains(string(raw), "secret-token") {
		t.Fatal("config.json 不应包含 token")
	}

	if err := store.Clear(); err != nil {
		t.Fatal(err)
	}
	if store.Exists() {
		t.Fatal("Clear 后不应 Exists")
	}
	if err := store.Clear(); err != nil {
		t.Fatalf("重复 Clear 应无错误: %v", err)
	}
}

func contains(s, sub string) bool {
	for i := 0; i+len(sub) <= len(s); i++ {
		if s[i:i+len(sub)] == sub {
			return true
		}
	}
	return false
}

func TestStoreProfileValidationAndXDG(t *testing.T) {
	for _, bad := range []string{"../evil", "a/b", ".hidden", "a b"} {
		if _, err := NewStore(t.TempDir(), bad); err == nil {
			t.Errorf("profile %q 应被拒绝", bad)
		}
	}
	store, err := NewStore(t.TempDir(), "work-1")
	if err != nil {
		t.Fatal(err)
	}
	if filepath.Base(store.profileDir()) != "work-1" {
		t.Fatalf("profileDir = %s", store.profileDir())
	}

	t.Setenv("XDG_CONFIG_HOME", "/tmp/xdg-test")
	dir, err := DefaultConfigDir()
	if err != nil || dir != "/tmp/xdg-test/relaydrop" {
		t.Fatalf("DefaultConfigDir = %q, %v", dir, err)
	}
}
