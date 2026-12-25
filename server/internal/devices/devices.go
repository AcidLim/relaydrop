package devices

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/AcidLim/relaydrop/server/internal/auth"
	"github.com/AcidLim/relaydrop/server/internal/store"
)

// 业务错误，httpapi 据此映射协议错误码。
var (
	// ErrInvalidCredentials：用户名或密码错误，不区分是哪一个（401）。
	ErrInvalidCredentials = errors.New("devices: invalid credentials")
	// ErrUnauthorized：token 缺失/无效/设备已解绑（401）。
	ErrUnauthorized = errors.New("devices: unauthorized")
	// ErrDeviceNotFound：设备不存在或不属于本账号（404）。
	ErrDeviceNotFound = errors.New("devices: device not found")
	// ErrInvalidInput：字段不合规（400），具体原因在包装信息里。
	ErrInvalidInput = errors.New("devices: invalid input")
)

// RateLimitedError 表示绑定尝试被限流（429），带 Retry-After 时长。
type RateLimitedError struct {
	RetryAfter time.Duration
}

func (e *RateLimitedError) Error() string {
	return fmt.Sprintf("devices: rate limited, retry after %s", e.RetryAfter.Round(time.Second))
}

// Config 是 Service 的可调参数，零值取生产默认值。
type Config struct {
	// OnlineWindow：last_seen_at 在此窗口内视为在线（默认 90s）。
	OnlineWindow time.Duration
	// PasswordParams：Argon2id 参数（默认 auth.DefaultParams）。
	PasswordParams auth.Params
	// BindMaxFailures / BindFailureWindow：绑定限流（默认 10 次/15 分钟）。
	BindMaxFailures   int
	BindFailureWindow time.Duration
	// BindMaxConcurrent：同时进行的密码校验上限（F-01，默认 2）。
	BindMaxConcurrent int
	// BindRatePerIP / BindRateGlobal：每分钟绑定尝试上限
	// （F-01，默认 20 / 60，尝试即计数）。
	BindRatePerIP  int
	BindRateGlobal int
}

// Service 是账号与设备业务服务。
type Service struct {
	store     *store.Store
	cfg       Config
	limiter   *auth.RateLimiter
	attempts  *auth.AttemptLimiter
	bindSem   chan struct{} // 密码校验并发信号量（F-01）
	dummyHash string        // 用户不存在时拿它走一遍校验，抹平响应时序
	now       func() time.Time
	// verifyPassword 可注入（测试统计并发校验数用）。
	verifyPassword func(password, encoded string) (bool, error)
}

// NewService 创建 Service。cfg 零值字段取默认值。
func NewService(st *store.Store, cfg Config) (*Service, error) {
	if cfg.OnlineWindow <= 0 {
		cfg.OnlineWindow = 90 * time.Second
	}
	if cfg.PasswordParams.MemoryKiB == 0 {
		cfg.PasswordParams = auth.DefaultParams
	}
	if cfg.BindMaxConcurrent < 0 || cfg.BindRatePerIP < 0 || cfg.BindRateGlobal < 0 {
		return nil, fmt.Errorf("devices: bind limits must not be negative")
	}
	if cfg.BindMaxConcurrent == 0 {
		cfg.BindMaxConcurrent = 2
	}
	// dummy 哈希用与真实相同的参数生成，保证时序接近。
	dummy, err := auth.HashPassword("relaydrop-dummy-password-for-timing", cfg.PasswordParams)
	if err != nil {
		return nil, err
	}
	return &Service{
		store:          st,
		cfg:            cfg,
		limiter:        auth.NewRateLimiter(cfg.BindMaxFailures, cfg.BindFailureWindow),
		attempts:       auth.NewAttemptLimiter(cfg.BindRatePerIP, cfg.BindRateGlobal, time.Minute),
		bindSem:        make(chan struct{}, cfg.BindMaxConcurrent),
		dummyHash:      dummy,
		now:            time.Now,
		verifyPassword: auth.VerifyPassword,
	}, nil
}

// OnlineWindow 返回在线判定窗口（server-info 的
// heartbeat_online_seconds 应与之一致）。
func (s *Service) OnlineWindow() time.Duration { return s.cfg.OnlineWindow }

// CreateUser 建号（服务端子命令调用，不开放公开注册）。
// 用户名 1–64 字符、不含空白与控制字符；密码至少 8 字符。
func (s *Service) CreateUser(ctx context.Context, username, password string) (store.User, error) {
	username = strings.TrimSpace(username)
	if err := validateUsername(username); err != nil {
		return store.User{}, err
	}
	if utf8.RuneCountInString(password) < 8 {
		return store.User{}, fmt.Errorf("%w: password must be at least 8 characters", ErrInvalidInput)
	}
	hash, err := auth.HashPassword(password, s.cfg.PasswordParams)
	if err != nil {
		return store.User{}, err
	}
	return s.store.CreateUser(ctx, store.User{
		Username:     username,
		PasswordHash: hash,
		CreatedAt:    s.now().UTC(),
	})
}

func validateUsername(username string) error {
	n := utf8.RuneCountInString(username)
	if n == 0 || n > 64 {
		return fmt.Errorf("%w: username must be 1-64 characters", ErrInvalidInput)
	}
	for _, r := range username {
		// Unicode 空白（含全角空格等）与控制字符一律拒绝（protocol §3.1）。
		if unicode.IsSpace(r) || unicode.IsControl(r) {
			return fmt.Errorf("%w: username must not contain whitespace or control characters", ErrInvalidInput)
		}
	}
	return nil
}

// BindInput 是绑定请求里的设备信息（protocol.md §3.1）。
type BindInput struct {
	Name       string
	Platform   string
	AppVersion string
}

// BindResult 是绑定成功的结果。Token 明文只在此出现一次。
type BindResult struct {
	Device store.Device
	Token  string
}

// Bind 用账号密码绑定一台新设备并签发 device_token。
// clientIP 用于限流 key（IP + 用户名）；传空字符串时只按用户名限流。
func (s *Service) Bind(ctx context.Context, clientIP, username, password string, in BindInput) (BindResult, error) {
	username = strings.TrimSpace(username)
	limitKey := clientIP + "\x00" + username
	// F-01 严格顺序：① IP/全局速率限流（尝试即计数）→
	// ② 无阻塞信号量（满则立即 429，不做密码校验）→
	// ③ 既有连续失败熔断。不存在用户名的 dummy 校验同样
	// 占用信号量，成本一致、防枚举。
	if retryAfter, limited := s.attempts.Allow(clientIP); limited {
		return BindResult{}, &RateLimitedError{RetryAfter: retryAfter}
	}
	select {
	case s.bindSem <- struct{}{}:
	default:
		return BindResult{}, &RateLimitedError{RetryAfter: time.Second}
	}
	defer func() { <-s.bindSem }()
	if retryAfter, limited := s.limiter.Check(limitKey); limited {
		return BindResult{}, &RateLimitedError{RetryAfter: retryAfter}
	}
	name := strings.TrimSpace(in.Name)
	if n := utf8.RuneCountInString(name); n == 0 || n > 64 {
		return BindResult{}, fmt.Errorf("%w: device.name must be 1-64 characters", ErrInvalidInput)
	}
	if utf8.RuneCountInString(in.AppVersion) > 64 {
		return BindResult{}, fmt.Errorf("%w: device.app_version too long", ErrInvalidInput)
	}
	if username == "" || password == "" {
		return BindResult{}, fmt.Errorf("%w: username and password are required", ErrInvalidInput)
	}

	user, err := s.store.UserByUsername(ctx, username)
	if err != nil && !errors.Is(err, store.ErrNotFound) {
		return BindResult{}, err
	}
	// 用户不存在也走一遍 Argon2 校验，避免时序泄露账号是否存在。
	hash := s.dummyHash
	if err == nil {
		hash = user.PasswordHash
	}
	ok, verr := s.verifyPassword(password, hash)
	if verr != nil {
		return BindResult{}, verr
	}
	if err != nil || !ok {
		s.limiter.RecordFailure(limitKey)
		return BindResult{}, ErrInvalidCredentials
	}
	s.limiter.Reset(limitKey)

	plain, tokenHash, err := auth.GenerateToken()
	if err != nil {
		return BindResult{}, err
	}
	now := s.now().UTC()
	dev, err := s.store.CreateDevice(ctx, store.Device{
		UserID:     user.ID,
		Name:       name,
		Platform:   NormalizePlatform(in.Platform),
		AppVersion: in.AppVersion,
		TokenHash:  tokenHash,
		LastSeenAt: now,
		CreatedAt:  now,
	})
	if err != nil {
		return BindResult{}, err
	}
	return BindResult{Device: dev, Token: plain}, nil
}

// NormalizePlatform 把平台字符串归一化到协议枚举，未知值按
// unknown 处理、不报错（protocol.md §3.1）。
func NormalizePlatform(p string) string {
	switch strings.ToLower(strings.TrimSpace(p)) {
	case "android", "linux", "windows", "macos", "ios", "cli":
		return strings.ToLower(strings.TrimSpace(p))
	default:
		return "unknown"
	}
}

// Authenticate 校验 Bearer token 并返回设备身份。
// token 格式不对、无对应设备或设备已解绑一律 ErrUnauthorized。
func (s *Service) Authenticate(ctx context.Context, token string) (auth.Principal, error) {
	if !auth.ValidTokenFormat(token) {
		return auth.Principal{}, ErrUnauthorized
	}
	dev, err := s.store.DeviceByTokenHash(ctx, auth.HashToken(token))
	if errors.Is(err, store.ErrNotFound) {
		return auth.Principal{}, ErrUnauthorized
	}
	if err != nil {
		return auth.Principal{}, err
	}
	return auth.Principal{
		UserID:     dev.UserID,
		DeviceID:   dev.ID,
		DeviceName: dev.Name,
		Platform:   dev.Platform,
		LastSeenAt: dev.LastSeenAt,
	}, nil
}

// RefreshLastSeen 在 last_seen_at 过旧时刷新它。任意带有效 token 的
// 请求都会刷新在线状态（protocol.md §3.2），节流到最多每 15 秒写一次库。
func (s *Service) RefreshLastSeen(ctx context.Context, p auth.Principal) error {
	now := s.now().UTC()
	if now.Sub(p.LastSeenAt) < 15*time.Second {
		return nil
	}
	return s.store.TouchDevice(ctx, p.DeviceID, now)
}

// View 是设备对外的展示形态（含 online/is_self 推导字段）。
type View struct {
	Device store.Device
	Online bool
	IsSelf bool
}

// ViewOf 把 store.Device 转成展示形态。
func (s *Service) ViewOf(d store.Device, selfDeviceID string) View {
	return View{
		Device: d,
		Online: s.now().UTC().Sub(d.LastSeenAt) <= s.cfg.OnlineWindow,
		IsSelf: d.ID == selfDeviceID,
	}
}

// ListDevices 返回本账号未解绑的全部设备（含本机）。
func (s *Service) ListDevices(ctx context.Context, p auth.Principal) ([]View, error) {
	devs, err := s.store.ListDevicesByUser(ctx, p.UserID)
	if err != nil {
		return nil, err
	}
	views := make([]View, 0, len(devs))
	for _, d := range devs {
		views = append(views, s.ViewOf(d, p.DeviceID))
	}
	return views, nil
}

// Heartbeat 刷新本机 last_seen_at，返回服务器时间与收件箱
// ready 状态传输数（protocol.md §3.3）。
func (s *Service) Heartbeat(ctx context.Context, p auth.Principal) (serverTime time.Time, inboxPending int, err error) {
	now := s.now().UTC()
	if err := s.store.TouchDevice(ctx, p.DeviceID, now); err != nil {
		return time.Time{}, 0, err
	}
	n, err := s.store.CountInboxPending(ctx, p.DeviceID)
	if err != nil {
		return time.Time{}, 0, err
	}
	return now, n, nil
}

// Revoke 解绑 targetDeviceID（可以是本机，也可以是同账号其他设备）。
// 目标不存在、不属于本账号或已解绑返回 ErrDeviceNotFound。
// 未完成传输的 DB 取消在 store 层同一事务完成；暂存文件清理
// 由调用方（httpapi 的 OnDeviceRevoked 钩子）负责。
func (s *Service) Revoke(ctx context.Context, p auth.Principal, targetDeviceID string) error {
	err := s.store.RevokeDevice(ctx, p.UserID, targetDeviceID, s.now().UTC())
	if errors.Is(err, store.ErrNotFound) {
		return ErrDeviceNotFound
	}
	return err
}
