// Command relaydrop-server 是 RelayDrop 服务端入口。
//
// 用法：
//
//	relaydrop-server                 # 启动 HTTP 服务（默认子命令 serve）
//	relaydrop-server serve           # 同上
//	relaydrop-server user add <name> # 建号（不开放公开注册）
//
// 建号密码来源（按优先级）：环境变量 RELAYDROP_PASSWORD；
// 终端交互时无回显输入；非终端时从 stdin 读一行（便于脚本）。
//
// 配置走环境变量，零配置可本地启动：
//
//	RELAYDROP_ADDR        监听地址，默认 :8080
//	RELAYDROP_DATA_DIR    数据目录（SQLite 文件所在），默认 ./data
//	RELAYDROP_DB_PATH     数据库文件路径，默认 <data_dir>/relaydrop.db
//	RELAYDROP_STAGING_DIR 暂存文件目录，默认 <data_dir>/staging
//	RELAYDROP_SERVER_NAME server-info 里的名称，默认 RelayDrop
//	RELAYDROP_TRUST_PROXY 位于可信反代后时设 1（限流取 X-Forwarded-For
//	                      最右侧 IP；开启时直连端口必须不可达，见 F-01）
//	RELAYDROP_BIND_MAX_CONCURRENT / RELAYDROP_BIND_RATE_PER_IP /
//	RELAYDROP_BIND_RATE_GLOBAL
//	                      绑定并发与速率上限（默认 2 / 20 / 60，F-01）
//	RELAYDROP_RETENTION / RELAYDROP_CLEANUP_INTERVAL /
//	RELAYDROP_UPLOAD_TIMEOUT
//	                      保留期/清理间隔/上传超时时长（如 168h，F-02）；
//	                      优先于旧的 _DAYS/_HOURS 整数变量
//	RELAYDROP_MAX_FILE_SIZE / RELAYDROP_MAX_FILES_PER_TRANSFER /
//	RELAYDROP_MAX_TRANSFER_SIZE / RELAYDROP_STORAGE_QUOTA /
//	RELAYDROP_DEFAULT_CHUNK_SIZE / RELAYDROP_MIN_CHUNK_SIZE /
//	RELAYDROP_MAX_CHUNK_SIZE / RELAYDROP_RETENTION_DAYS /
//	RELAYDROP_UPLOAD_TIMEOUT_HOURS / RELAYDROP_HEARTBEAT_ONLINE_SECONDS
//	                      覆盖 server-info 的 limits（整数，字节/天/小时/秒）
//	RELAYDROP_WS_MAX_CONNECTIONS / RELAYDROP_WS_MAX_PER_DEVICE
//	                      WebSocket 连接上限（全局/单设备，T10）
package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"golang.org/x/term"

	"github.com/AcidLim/relaydrop/server/internal/auth"
	"github.com/AcidLim/relaydrop/server/internal/devices"
	"github.com/AcidLim/relaydrop/server/internal/httpapi"
	"github.com/AcidLim/relaydrop/server/internal/notify"
	"github.com/AcidLim/relaydrop/server/internal/storage"
	"github.com/AcidLim/relaydrop/server/internal/store"
	"github.com/AcidLim/relaydrop/server/internal/transfers"
)

// version 是服务端版本，server-info 的 server_version。
// 发布构建可用 -ldflags "-X main.version=x.y.z" 注入。
var version = "0.1.0"

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "relaydrop-server:", err)
		os.Exit(1)
	}
}

func run(args []string) error {
	switch {
	case len(args) == 0 || (len(args) == 1 && args[0] == "serve"):
		return serve()
	case len(args) == 3 && args[0] == "user" && args[1] == "add":
		return userAdd(args[2])
	case len(args) == 1 && (args[0] == "-h" || args[0] == "--help" || args[0] == "help"):
		fmt.Println(usage)
		return nil
	default:
		fmt.Fprintln(os.Stderr, usage)
		return errors.New("unknown command")
	}
}

const usage = `usage:
  relaydrop-server                 start HTTP server
  relaydrop-server serve           start HTTP server
  relaydrop-server user add <name> create account (password via RELAYDROP_PASSWORD or prompt)`

type config struct {
	addr              string
	dbPath            string
	stagingDir        string
	serverName        string
	trustProxy        bool
	limits            httpapi.Limits
	wsMaxConns        int
	wsMaxPerDevice    int
	bindMaxConcurrent int
	bindRatePerIP     int
	bindRateGlobal    int
	retention         time.Duration
	uploadTimeout     time.Duration
	cleanupInterval   time.Duration
}

func loadConfig() (config, error) {
	cfg := config{
		addr:       envOr("RELAYDROP_ADDR", ":8080"),
		serverName: envOr("RELAYDROP_SERVER_NAME", "RelayDrop"),
		limits:     httpapi.DefaultLimits(),
	}
	dataDir := envOr("RELAYDROP_DATA_DIR", "./data")
	cfg.dbPath = envOr("RELAYDROP_DB_PATH", filepath.Join(dataDir, "relaydrop.db"))
	cfg.stagingDir = envOr("RELAYDROP_STAGING_DIR", filepath.Join(dataDir, "staging"))
	if v := os.Getenv("RELAYDROP_TRUST_PROXY"); v == "1" || strings.EqualFold(v, "true") {
		cfg.trustProxy = true
	}
	int64Vars := []struct {
		env string
		dst *int64
	}{
		{"RELAYDROP_MAX_FILE_SIZE", &cfg.limits.MaxFileSize},
		{"RELAYDROP_MAX_TRANSFER_SIZE", &cfg.limits.MaxTransferSize},
		{"RELAYDROP_STORAGE_QUOTA", &cfg.limits.StorageQuota},
		{"RELAYDROP_DEFAULT_CHUNK_SIZE", &cfg.limits.DefaultChunkSize},
		{"RELAYDROP_MIN_CHUNK_SIZE", &cfg.limits.MinChunkSize},
		{"RELAYDROP_MAX_CHUNK_SIZE", &cfg.limits.MaxChunkSize},
	}
	for _, v := range int64Vars {
		if err := envInt64(v.env, v.dst); err != nil {
			return config{}, err
		}
	}
	intVars := []struct {
		env string
		dst *int
	}{
		{"RELAYDROP_MAX_FILES_PER_TRANSFER", &cfg.limits.MaxFilesPerTransfer},
		{"RELAYDROP_HEARTBEAT_ONLINE_SECONDS", &cfg.limits.HeartbeatOnlineSeconds},
	}
	for _, v := range intVars {
		n := int64(*v.dst)
		if err := envInt64(v.env, &n); err != nil {
			return config{}, err
		}
		*v.dst = int(n)
	}
	wsVars := []struct {
		env string
		dst *int
	}{
		{"RELAYDROP_WS_MAX_CONNECTIONS", &cfg.wsMaxConns},
		{"RELAYDROP_WS_MAX_PER_DEVICE", &cfg.wsMaxPerDevice},
	}
	for _, v := range wsVars {
		n := int64(*v.dst)
		if err := envInt64(v.env, &n); err != nil {
			return config{}, err
		}
		*v.dst = int(n)
	}
	// F-01 绑定并发与速率上限（正整数校验同 envInt64）。
	cfg.bindMaxConcurrent, cfg.bindRatePerIP, cfg.bindRateGlobal = 2, 20, 60
	bindVars := []struct {
		env string
		dst *int
	}{
		{"RELAYDROP_BIND_MAX_CONCURRENT", &cfg.bindMaxConcurrent},
		{"RELAYDROP_BIND_RATE_PER_IP", &cfg.bindRatePerIP},
		{"RELAYDROP_BIND_RATE_GLOBAL", &cfg.bindRateGlobal},
	}
	for _, v := range bindVars {
		n := int64(*v.dst)
		if err := envInt64(v.env, &n); err != nil {
			return config{}, err
		}
		*v.dst = int(n)
	}
	// F-02 时长配置：新变量优先，设置了就严格校验、禁止回退旧变量。
	var err error
	cfg.retention, err = envDuration("RELAYDROP_RETENTION", "RELAYDROP_RETENTION_DAYS", 24*time.Hour, 7*24*time.Hour)
	if err != nil {
		return config{}, err
	}
	cfg.uploadTimeout, err = envDuration("RELAYDROP_UPLOAD_TIMEOUT", "RELAYDROP_UPLOAD_TIMEOUT_HOURS", time.Hour, 24*time.Hour)
	if err != nil {
		return config{}, err
	}
	cfg.cleanupInterval, err = envDuration("RELAYDROP_CLEANUP_INTERVAL", "", 0, time.Hour)
	if err != nil {
		return config{}, err
	}
	// server-info 的整数天/小时字段按时长向上取整展示。
	cfg.limits.RetentionDays = ceilDivDuration(cfg.retention, 24*time.Hour)
	cfg.limits.UploadTimeoutHours = ceilDivDuration(cfg.uploadTimeout, time.Hour)
	return cfg, nil
}

// envDuration 解析时长配置：newKey 设置时用 time.ParseDuration
// （另支持 "7d" 天后缀），解析失败或非正数直接报错，不回退；
// 未设置时用旧整数变量 oldKey（单位 unit）；都未设用 fallback。
func envDuration(newKey, oldKey string, unit, fallback time.Duration) (time.Duration, error) {
	if v := os.Getenv(newKey); v != "" {
		d, err := parseDuration(v)
		if err != nil || d <= 0 {
			return 0, fmt.Errorf("invalid %s=%q: must be a positive duration (e.g. 168h)", newKey, v)
		}
		return d, nil
	}
	if oldKey != "" {
		n := int64(fallback / unit)
		if err := envInt64(oldKey, &n); err != nil {
			return 0, err
		}
		return time.Duration(n) * unit, nil
	}
	return fallback, nil
}

func parseDuration(v string) (time.Duration, error) {
	if strings.HasSuffix(v, "d") {
		days, err := strconv.ParseFloat(strings.TrimSuffix(v, "d"), 64)
		if err != nil {
			return 0, err
		}
		return time.Duration(days * float64(24*time.Hour)), nil
	}
	return time.ParseDuration(v)
}

func ceilDivDuration(d, unit time.Duration) int {
	n := int((d + unit - 1) / unit)
	if n < 1 {
		n = 1
	}
	return n
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func envInt64(key string, dst *int64) error {
	v := os.Getenv(key)
	if v == "" {
		return nil
	}
	n, err := strconv.ParseInt(v, 10, 64)
	if err != nil || n <= 0 {
		return fmt.Errorf("invalid %s=%q: must be a positive integer", key, v)
	}
	*dst = n
	return nil
}

// openService 打开数据库并装配 devices.Service（serve 与 user add 共用）。
func openService(cfg config) (*store.Store, *devices.Service, error) {
	st, err := store.Open(cfg.dbPath)
	if err != nil {
		return nil, nil, err
	}
	svc, err := devices.NewService(st, devices.Config{
		OnlineWindow:      time.Duration(cfg.limits.HeartbeatOnlineSeconds) * time.Second,
		BindMaxConcurrent: cfg.bindMaxConcurrent,
		BindRatePerIP:     cfg.bindRatePerIP,
		BindRateGlobal:    cfg.bindRateGlobal,
	})
	if err != nil {
		_ = st.Close()
		return nil, nil, err
	}
	return st, svc, nil
}

func serve() error {
	cfg, err := loadConfig()
	if err != nil {
		return err
	}
	st, svc, err := openService(cfg)
	if err != nil {
		return err
	}
	defer st.Close()

	logger := slog.New(slog.NewTextHandler(os.Stderr, nil))

	// 集成装配（M1）：传输服务与 T02 账号/设备共用同一 SQLite，
	// 暂存文件落 staging 目录；限制与 server-info 的 limits 同源。
	staging, err := storage.NewLocal(cfg.stagingDir)
	if err != nil {
		return err
	}
	transferStore := store.NewTransferStore(st.DB())
	if err := transferStore.MigrateTransfers(context.Background()); err != nil {
		return err
	}
	transferSvc := transfers.NewService(
		transferStore, staging, nil,
		transfers.Config{
			MaxFileSize:         cfg.limits.MaxFileSize,
			MaxFilesPerTransfer: cfg.limits.MaxFilesPerTransfer,
			MaxTransferSize:     cfg.limits.MaxTransferSize,
			StorageQuota:        cfg.limits.StorageQuota,
			DefaultChunkSize:    cfg.limits.DefaultChunkSize,
			MinChunkSize:        cfg.limits.MinChunkSize,
			MaxChunkSize:        cfg.limits.MaxChunkSize,
			Retention:           cfg.retention,
			UploadTimeout:       cfg.uploadTimeout,
			CleanupInterval:     cfg.cleanupInterval,
		})

	// T10 WebSocket 推送：Hub 管连接与定向推送；解绑时先断开
	// 该设备的 WS 并通知同账号其他设备，再清理传输暂存。
	hub := notify.NewHub(notify.Config{
		MaxConnections: cfg.wsMaxConns,
		MaxPerDevice:   cfg.wsMaxPerDevice,
	}, logger)
	// F-02：惰性过期/清理完成转换后推送 transfer.finished。
	transferSvc.SetExpiryNotifier(func(ev transfers.ExpiryEvent) {
		hub.PublishToDevices(
			[]string{ev.SenderDeviceID, ev.RecipientDeviceID},
			notify.Event{
				Type:              notify.EventTransferFinished,
				TransferID:        ev.TransferID,
				Status:            ev.Status,
				SenderDeviceID:    ev.SenderDeviceID,
				RecipientDeviceID: ev.RecipientDeviceID,
			})
	})
	mux := httpapi.NewMux(httpapi.Deps{
		Devices: svc,
		Logger:  logger,
		Config: httpapi.Config{
			ServerName:    cfg.serverName,
			ServerVersion: version,
			Limits:        cfg.limits,
			TrustProxy:    cfg.trustProxy,
		},
		OnDeviceRevoked: func(ctx context.Context, deviceID string) error {
			hub.RevokeDevice(deviceID)
			return transferSvc.OnDeviceRevoked(ctx, deviceID)
		},
	})
	httpapi.RegisterWebSocketRoutes(mux, httpapi.WebSocketDeps{
		Hub:  hub,
		Auth: svc,
	})

	// 传输路由注册到子 mux，整体套 T02 认证中间件后挂到主 mux；
	// CurrentDevice 把 auth.Principal 适配为 transfers.Principal。
	transferMux := http.NewServeMux()
	httpapi.RegisterTransferRoutes(transferMux, httpapi.TransferDeps{
		Service: transferSvc,
		CurrentDevice: func(r *http.Request) (transfers.Principal, bool) {
			p, ok := auth.DeviceFromContext(r.Context())
			if !ok {
				return transfers.Principal{}, false
			}
			return transfers.Principal{
				UserID: p.UserID, DeviceID: p.DeviceID, DeviceName: p.DeviceName,
			}, true
		},
	})
	authedTransfers := httpapi.RequireAuth(svc)(transferMux.ServeHTTP)
	mux.HandleFunc("/api/v1/transfers", authedTransfers)
	mux.HandleFunc("/api/v1/transfers/", authedTransfers)
	mux.HandleFunc("/api/v1/inbox", authedTransfers)
	srv := &http.Server{
		Addr: cfg.addr,
		// Observe 从状态变更的成功响应生成推送事件（notify 包内）。
		Handler: hub.Observe(mux),
		// 不设 WriteTimeout：后续分块下载可能持续很久（T03）。
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	go transferSvc.RunCleanupLoop(ctx, 0)
	errCh := make(chan error, 1)
	go func() { errCh <- srv.ListenAndServe() }()
	logger.Info("relaydrop-server listening", "addr", cfg.addr, "db", cfg.dbPath, "version", version)

	select {
	case err := <-errCh:
		if errors.Is(err, http.ErrServerClosed) {
			return nil
		}
		return err
	case <-ctx.Done():
		logger.Info("shutting down")
		hub.Close() // 劫持的 WS 连接不归 srv.Shutdown 管
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		return srv.Shutdown(shutdownCtx)
	}
}

func userAdd(username string) error {
	cfg, err := loadConfig()
	if err != nil {
		return err
	}
	password, err := readPassword()
	if err != nil {
		return err
	}
	st, svc, err := openService(cfg)
	if err != nil {
		return err
	}
	defer st.Close()

	user, err := svc.CreateUser(context.Background(), username, password)
	if errors.Is(err, store.ErrUsernameTaken) {
		return fmt.Errorf("username %q already exists", username)
	}
	if err != nil {
		return err
	}
	fmt.Printf("created user %s (id %s)\n", user.Username, user.ID)
	return nil
}

// readPassword 按优先级取建号密码：环境变量 > 终端无回显输入 >
// stdin 一行。密码不打印、不写日志。
func readPassword() (string, error) {
	if pw := os.Getenv("RELAYDROP_PASSWORD"); pw != "" {
		return pw, nil
	}
	if term.IsTerminal(int(os.Stdin.Fd())) {
		fmt.Fprint(os.Stderr, "Password: ")
		b, err := term.ReadPassword(int(os.Stdin.Fd()))
		fmt.Fprintln(os.Stderr)
		if err != nil {
			return "", fmt.Errorf("read password: %w", err)
		}
		return string(b), nil
	}
	line, err := bufio.NewReader(os.Stdin).ReadString('\n')
	if err != nil && line == "" {
		return "", fmt.Errorf("read password from stdin: %w", err)
	}
	return strings.TrimRight(line, "\r\n"), nil
}
