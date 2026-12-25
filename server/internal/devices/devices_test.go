package devices

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/AcidLim/relaydrop/server/internal/auth"
	"github.com/AcidLim/relaydrop/server/internal/store"
)

var fastParams = auth.Params{MemoryKiB: 1024, Time: 1, Threads: 1, SaltLen: 16, KeyLen: 32}

func newTestService(t *testing.T) (*Service, *store.Store) {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	svc, err := NewService(st, Config{PasswordParams: fastParams})
	if err != nil {
		t.Fatal(err)
	}
	return svc, st
}

func TestBindSuccessAndWrongPassword(t *testing.T) {
	svc, _ := newTestService(t)
	ctx := context.Background()
	if _, err := svc.CreateUser(ctx, "lin", "password-123"); err != nil {
		t.Fatal(err)
	}

	res, err := svc.Bind(ctx, "1.2.3.4", "lin", "password-123",
		BindInput{Name: "REDMI K80 Ultra", Platform: "android", AppVersion: "0.1.0"})
	if err != nil {
		t.Fatal(err)
	}
	if res.Device.ID == "" || !auth.ValidTokenFormat(res.Token) {
		t.Fatalf("bad bind result: %+v", res)
	}
	// 库里只存 token 哈希。
	if res.Device.TokenHash != auth.HashToken(res.Token) {
		t.Fatal("stored token_hash should be sha256 of token")
	}
	p, err := svc.Authenticate(ctx, res.Token)
	if err != nil || p.DeviceID != res.Device.ID {
		t.Fatalf("authenticate: p=%+v err=%v", p, err)
	}

	// 密码错误与用户不存在返回同一错误，不区分。
	if _, err := svc.Bind(ctx, "1.2.3.4", "lin", "wrong-password",
		BindInput{Name: "x", Platform: "linux"}); !errors.Is(err, ErrInvalidCredentials) {
		t.Fatalf("wrong password err = %v", err)
	}
	if _, err := svc.Bind(ctx, "1.2.3.4", "nobody", "password-123",
		BindInput{Name: "x", Platform: "linux"}); !errors.Is(err, ErrInvalidCredentials) {
		t.Fatalf("unknown user err = %v", err)
	}
	// 设备名不合规 -> invalid input；未知平台归一化 unknown。
	if _, err := svc.Bind(ctx, "1.2.3.4", "lin", "password-123",
		BindInput{Name: "  ", Platform: "linux"}); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("empty device name err = %v", err)
	}
	res2, err := svc.Bind(ctx, "1.2.3.4", "lin", "password-123",
		BindInput{Name: "mystery", Platform: "plan9"})
	if err != nil || res2.Device.Platform != "unknown" {
		t.Fatalf("unknown platform: %+v err=%v", res2.Device, err)
	}
}

func TestRevokeInvalidatesToken(t *testing.T) {
	svc, _ := newTestService(t)
	ctx := context.Background()
	_, _ = svc.CreateUser(ctx, "lin", "password-123")
	a, _ := svc.Bind(ctx, "1.1.1.1", "lin", "password-123", BindInput{Name: "phone", Platform: "android"})
	b, _ := svc.Bind(ctx, "1.1.1.1", "lin", "password-123", BindInput{Name: "pc", Platform: "linux"})
	pa, _ := svc.Authenticate(ctx, a.Token)

	// 远程解绑 b，b 的 token 立即失效，a 不受影响。
	if err := svc.Revoke(ctx, pa, b.Device.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := svc.Authenticate(ctx, b.Token); !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("revoked token err = %v", err)
	}
	if _, err := svc.Authenticate(ctx, a.Token); err != nil {
		t.Fatalf("surviving token err = %v", err)
	}
	// 重复解绑 / 解绑不存在的设备 -> device not found。
	if err := svc.Revoke(ctx, pa, b.Device.ID); !errors.Is(err, ErrDeviceNotFound) {
		t.Fatalf("double revoke err = %v", err)
	}
	if err := svc.Revoke(ctx, pa, "00000000-0000-4000-8000-000000000000"); !errors.Is(err, ErrDeviceNotFound) {
		t.Fatalf("revoke missing err = %v", err)
	}
	// 解绑本机后 token 失效。
	if err := svc.Revoke(ctx, pa, pa.DeviceID); err != nil {
		t.Fatal(err)
	}
	if _, err := svc.Authenticate(ctx, a.Token); !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("self-revoked token err = %v", err)
	}
}

func TestListOnlyOwnAccountDevices(t *testing.T) {
	svc, _ := newTestService(t)
	ctx := context.Background()
	_, _ = svc.CreateUser(ctx, "lin", "password-123")
	_, _ = svc.CreateUser(ctx, "other", "password-456")
	a, _ := svc.Bind(ctx, "1.1.1.1", "lin", "password-123", BindInput{Name: "phone", Platform: "android"})
	_, _ = svc.Bind(ctx, "1.1.1.1", "lin", "password-123", BindInput{Name: "pc", Platform: "linux"})
	c, _ := svc.Bind(ctx, "2.2.2.2", "other", "password-456", BindInput{Name: "other-pc", Platform: "linux"})

	pa, _ := svc.Authenticate(ctx, a.Token)
	views, err := svc.ListDevices(ctx, pa)
	if err != nil {
		t.Fatal(err)
	}
	if len(views) != 2 {
		t.Fatalf("lin should see 2 devices, got %d", len(views))
	}
	for _, v := range views {
		if v.Device.ID == c.Device.ID {
			t.Fatal("must not see other account's device")
		}
	}
	if !views[0].IsSelf || views[1].IsSelf {
		t.Fatalf("is_self wrong: %+v", views)
	}
	// 跨账号解绑 -> device not found（不泄露存在性）。
	if err := svc.Revoke(ctx, pa, c.Device.ID); !errors.Is(err, ErrDeviceNotFound) {
		t.Fatalf("cross-account revoke err = %v", err)
	}
}

func TestHeartbeatAndOnlineWindow(t *testing.T) {
	svc, _ := newTestService(t)
	ctx := context.Background()
	base := time.Date(2026, 12, 25, 4, 0, 0, 0, time.UTC)
	svc.now = func() time.Time { return base }
	_, _ = svc.CreateUser(ctx, "lin", "password-123")
	a, _ := svc.Bind(ctx, "1.1.1.1", "lin", "password-123", BindInput{Name: "phone", Platform: "android"})
	pa, _ := svc.Authenticate(ctx, a.Token)

	// 绑定即在线；91 秒无心跳后离线（默认窗口 90s）。
	views, _ := svc.ListDevices(ctx, pa)
	if !views[0].Online {
		t.Fatal("freshly bound device should be online")
	}
	svc.now = func() time.Time { return base.Add(91 * time.Second) }
	views, _ = svc.ListDevices(ctx, pa)
	if views[0].Online {
		t.Fatal("device should be offline after 91s without heartbeat")
	}
	// 心跳刷新后恢复在线，inbox_pending_count 无传输表时为 0。
	serverTime, pending, err := svc.Heartbeat(ctx, pa)
	if err != nil || pending != 0 || !serverTime.Equal(base.Add(91*time.Second)) {
		t.Fatalf("heartbeat: t=%v pending=%d err=%v", serverTime, pending, err)
	}
	views, _ = svc.ListDevices(ctx, pa)
	if !views[0].Online {
		t.Fatal("device should be online after heartbeat")
	}
}

func TestBindRateLimit(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	svc, err := NewService(st, Config{
		PasswordParams:    fastParams,
		BindMaxFailures:   3,
		BindFailureWindow: time.Minute,
	})
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	_, _ = svc.CreateUser(ctx, "lin", "password-123")
	for i := 0; i < 3; i++ {
		_, _ = svc.Bind(ctx, "9.9.9.9", "lin", "wrong-password", BindInput{Name: "x", Platform: "cli"})
	}
	// 第 4 次即使密码正确也被限流。
	_, err = svc.Bind(ctx, "9.9.9.9", "lin", "password-123", BindInput{Name: "x", Platform: "cli"})
	var rl *RateLimitedError
	if !errors.As(err, &rl) || rl.RetryAfter <= 0 {
		t.Fatalf("expected rate limited, got %v", err)
	}
	// 换 IP 不受影响。
	if _, err := svc.Bind(ctx, "8.8.8.8", "lin", "password-123",
		BindInput{Name: "x", Platform: "cli"}); err != nil {
		t.Fatalf("different IP should bind fine: %v", err)
	}
}

func TestCreateUserValidation(t *testing.T) {
	svc, _ := newTestService(t)
	ctx := context.Background()
	if _, err := svc.CreateUser(ctx, "lin", "short"); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("short password err = %v", err)
	}
	if _, err := svc.CreateUser(ctx, "bad name", "password-123"); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("username with space err = %v", err)
	}
	// Unicode 空白（全角空格）同样拒绝（protocol §3.1）。
	if _, err := svc.CreateUser(ctx, "bad\u3000name", "password-123"); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("username with ideographic space err = %v", err)
	}
	if _, err := svc.CreateUser(ctx, "lin", "password-123"); err != nil {
		t.Fatal(err)
	}
	if _, err := svc.CreateUser(ctx, "lin", "password-123"); !errors.Is(err, store.ErrUsernameTaken) {
		t.Fatalf("duplicate username err = %v", err)
	}
}

// TestBindConcurrentLimit 是 F-01 并发验收：24 路不同用户名并行
// 错误绑定，同时密码校验数不超过上限，超出快速 429。
func TestBindConcurrentLimit(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	svc, err := NewService(st, Config{
		PasswordParams:    fastParams,
		BindMaxConcurrent: 2,
		BindRatePerIP:     1000,
		BindRateGlobal:    1000,
	})
	if err != nil {
		t.Fatal(err)
	}
	// 注入慢校验并统计并发峰值（dummy 哈希路径同样经过）。
	var mu sync.Mutex
	cur, peak := 0, 0
	svc.verifyPassword = func(password, encoded string) (bool, error) {
		mu.Lock()
		cur++
		if cur > peak {
			peak = cur
		}
		mu.Unlock()
		time.Sleep(50 * time.Millisecond)
		mu.Lock()
		cur--
		mu.Unlock()
		return false, nil
	}
	ctx := context.Background()
	const n = 24
	errs := make([]error, n)
	start := time.Now()
	var wg sync.WaitGroup
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			_, errs[i] = svc.Bind(ctx, "9.9.9.9",
				fmt.Sprintf("ghost-%d", i), "wrong-password",
				BindInput{Name: "x", Platform: "cli"})
		}(i)
	}
	wg.Wait()
	elapsed := time.Since(start)
	limited, invalid := 0, 0
	for _, err := range errs {
		var rl *RateLimitedError
		switch {
		case errors.As(err, &rl):
			if rl.RetryAfter <= 0 {
				t.Fatalf("429 without Retry-After: %v", err)
			}
			limited++
		case errors.Is(err, ErrInvalidCredentials):
			invalid++
		default:
			t.Fatalf("unexpected err: %v", err)
		}
	}
	if peak > 2 {
		t.Fatalf("concurrent verifies peak = %d, want <= 2", peak)
	}
	if invalid != 2 || limited != n-2 {
		t.Fatalf("invalid=%d limited=%d, want 2/%d", invalid, limited, n-2)
	}
	if elapsed > 5*time.Second {
		t.Fatalf("24 parallel binds took %s, want well under 21.1s", elapsed)
	}
	t.Logf("24 parallel binds: peak=%d invalid=%d limited=%d elapsed=%s",
		peak, invalid, limited, elapsed)
}

// TestBindAttemptRateLimit 是 F-01 速率验收：尝试即计数，
// 单 IP 与全局上限分别生效。
func TestBindAttemptRateLimit(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	svc, err := NewService(st, Config{
		PasswordParams: fastParams,
		BindRatePerIP:  3,
		BindRateGlobal: 5,
	})
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	_, _ = svc.CreateUser(ctx, "lin", "password-123")
	// 同 IP 3 次尝试（成败都计数）后第 4 次被速率限流。
	for i := 0; i < 3; i++ {
		_, _ = svc.Bind(ctx, "1.1.1.1", "lin", "wrong-password",
			BindInput{Name: "x", Platform: "cli"})
	}
	_, err = svc.Bind(ctx, "1.1.1.1", "lin", "password-123",
		BindInput{Name: "x", Platform: "cli"})
	var rl *RateLimitedError
	if !errors.As(err, &rl) || rl.RetryAfter <= 0 {
		t.Fatalf("per-IP limit: err = %v", err)
	}
	// 换 IP 还能尝试 2 次（全局共 5 次），第 6 次全局限流。
	for i := 0; i < 2; i++ {
		_, _ = svc.Bind(ctx, "2.2.2.2", "lin", "wrong-password",
			BindInput{Name: "x", Platform: "cli"})
	}
	_, err = svc.Bind(ctx, "3.3.3.3", "lin", "password-123",
		BindInput{Name: "x", Platform: "cli"})
	if !errors.As(err, &rl) {
		t.Fatalf("global limit: err = %v", err)
	}
}
