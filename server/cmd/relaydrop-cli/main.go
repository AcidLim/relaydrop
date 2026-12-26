// Command relaydrop-cli 是 RelayDrop 命令行客户端。
//
// 子命令：bind / devices / send / inbox / accept / reject / unbind / status。
// 协议实现见 server/internal/client，契约见 docs/protocol.md。
// 所有命令支持 --json（结果写 stdout，进度与警告写 stderr，方便脚本调用）。
package main

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"text/tabwriter"
	"time"

	"github.com/AcidLim/relaydrop/server/internal/client"
)

const version = "1.0.0"

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr, os.Stdin, os.Getenv))
}

type app struct {
	stdout io.Writer
	stderr io.Writer
	stdin  io.Reader
	getenv func(string) string

	jsonOut   bool
	server    string // --server 覆盖
	profile   string
	configDir string
}

func run(args []string, stdout, stderr io.Writer, stdin io.Reader, getenv func(string) string) int {
	a := &app{
		stdout: stdout, stderr: stderr, stdin: stdin, getenv: getenv,
		server:    getenv("RELAYDROP_SERVER"),
		profile:   getenv("RELAYDROP_PROFILE"),
		configDir: getenv("RELAYDROP_CONFIG_DIR"),
	}
	// 全局标志（子命令前）；子命令后也可写，见 addCommonFlags。
	for len(args) > 0 {
		arg := args[0]
		switch {
		case arg == "--json":
			a.jsonOut = true
			args = args[1:]
		case arg == "--help" || arg == "-h" || arg == "help":
			if len(args) > 1 {
				return a.cmdHelp(args[1])
			}
			fmt.Fprint(a.stdout, helpText)
			return 0
		case arg == "--version" || arg == "version":
			fmt.Fprintf(a.stdout, "relaydrop-cli %s (protocol %s)\n", version, client.ProtocolVersion)
			return 0
		case strings.HasPrefix(arg, "--server="):
			a.server = strings.TrimPrefix(arg, "--server=")
			args = args[1:]
		case strings.HasPrefix(arg, "--profile="):
			a.profile = strings.TrimPrefix(arg, "--profile=")
			args = args[1:]
		case strings.HasPrefix(arg, "--config-dir="):
			a.configDir = strings.TrimPrefix(arg, "--config-dir=")
			args = args[1:]
		case arg == "--server" || arg == "--profile" || arg == "--config-dir":
			if len(args) < 2 {
				return a.usageError(arg + " 需要一个参数")
			}
			switch arg {
			case "--server":
				a.server = args[1]
			case "--profile":
				a.profile = args[1]
			case "--config-dir":
				a.configDir = args[1]
			}
			args = args[2:]
		case strings.HasPrefix(arg, "-"):
			return a.usageError("未知全局标志: " + arg)
		default:
			goto dispatch
		}
	}
dispatch:
	if len(args) == 0 {
		fmt.Fprint(a.stderr, helpText)
		return 2
	}
	ctx := context.Background()
	cmd, rest := args[0], args[1:]
	switch cmd {
	case "bind":
		return a.cmdBind(ctx, rest)
	case "devices":
		return a.cmdDevices(ctx, rest)
	case "send":
		return a.cmdSend(ctx, rest)
	case "inbox":
		return a.cmdInbox(ctx, rest)
	case "accept":
		return a.cmdAccept(ctx, rest)
	case "reject":
		return a.cmdReject(ctx, rest)
	case "unbind":
		return a.cmdUnbind(ctx, rest)
	case "status":
		return a.cmdStatus(ctx, rest)
	default:
		return a.usageError("未知子命令: " + cmd)
	}
}

const helpText = `relaydrop-cli — RelayDrop 命令行客户端（自托管多端文件传输）

用法:
  relaydrop-cli [全局标志] <子命令> [子命令标志] [参数...]

子命令:
  bind     绑定本机到服务器账号（换取设备凭证）
  devices  列出同账号的全部设备
  send     发送文件到某台设备: send <设备名或ID> <文件...>
  inbox    查看收件箱（待接收的传输）
  accept   接受并下载传输: accept <transfer-id> [--out 目录]
  reject   拒收传输: reject <transfer-id>
  unbind   解绑本机（或 --device <id> 远程解绑其他设备）
  status   查看服务器信息与本机绑定状态
  version  显示版本

全局标志（可写在子命令前或后）:
  --json            以 JSON 输出结果（进度/警告仍走 stderr）
  --server <url>    服务器地址（覆盖配置；bind 时必填或交互输入）
  --profile <name>  配置 profile 名（默认 default，为多配置预留）
  --config-dir <dir> 配置目录（默认 $XDG_CONFIG_HOME/relaydrop 或 ~/.config/relaydrop）
  --help            显示本帮助；relaydrop-cli help <子命令> 看子命令用法

环境变量:
  RELAYDROP_SERVER / RELAYDROP_PROFILE / RELAYDROP_CONFIG_DIR  同名标志的默认值
  RELAYDROP_PASSWORD  bind 时的密码（避免交互输入；注意环境变量可能被同机进程看到）

示例:
  relaydrop-cli bind --server https://nas.example.com --username lin --device-name "天选6 Pro"
  relaydrop-cli devices
  relaydrop-cli send "REDMI K80 Ultra" ./photo.jpg ./notes.pdf
  relaydrop-cli inbox
  relaydrop-cli accept <transfer-id> --out ~/Downloads
  relaydrop-cli reject <transfer-id>
  relaydrop-cli status --json
  relaydrop-cli unbind

退出码: 0 成功; 1 一般错误; 2 用法错误; 3 未绑定/认证失效; 4 资源不存在; 5 配额或大小超限
`

var cmdHelpText = map[string]string{
	"bind":    "用法: relaydrop-cli bind --server <url> --username <账号> [--device-name <名>] [--force]\n密码从终端交互读取（不回显、不进 shell 历史），或用环境变量 RELAYDROP_PASSWORD。\n已绑定时需 --force 才会覆盖旧绑定（旧设备记录需另行 unbind 清理）。\n",
	"devices": "用法: relaydrop-cli devices [--json]\n列出同账号全部设备（在线状态由心跳推导）。\n",
	"send":    "用法: relaydrop-cli send [--message <附言>] [--chunk-size <字节>] <设备名或ID> <文件...>\n设备名重名时请改用 devices 输出的 ID。分块上传并显示进度。\n",
	"inbox":   "用法: relaydrop-cli inbox [--limit <n>] [--json]\n列出本机待接收（ready/accepted）的传输。\n",
	"accept":  "用法: relaydrop-cli accept <transfer-id> [--out <目录>]\n接受传输、下载全部文件、逐个校验 SHA-256，全部通过后才向服务端 ack（服务端随即删暂存文件）。\n同名文件自动改名 \"name (1).ext\"；已存在且哈希一致的文件跳过下载。\n",
	"reject":  "用法: relaydrop-cli reject <transfer-id> [--yes]\n拒收传输，服务端删除暂存文件。\n",
	"unbind":  "用法: relaydrop-cli unbind [--device <设备ID>] [--yes]\n不带 --device 解绑本机并清除本地凭证；带 --device 远程解绑其他设备。\n解绑会取消涉及该设备的全部未完成传输。\n",
	"status":  "用法: relaydrop-cli status [--json]\n显示服务器信息、限制参数与本机绑定状态（含收件箱待处理数）。\n",
}

func (a *app) cmdHelp(cmd string) int {
	if text, ok := cmdHelpText[cmd]; ok {
		fmt.Fprint(a.stdout, text)
		return 0
	}
	return a.usageError("未知子命令: " + cmd)
}

// ---- 通用辅助 ----

func (a *app) newFlagSet(name string) *flag.FlagSet {
	fs := flag.NewFlagSet(name, flag.ContinueOnError)
	fs.SetOutput(a.stderr)
	fs.BoolVar(&a.jsonOut, "json", a.jsonOut, "JSON 输出")
	fs.StringVar(&a.server, "server", a.server, "服务器地址")
	fs.StringVar(&a.profile, "profile", a.profile, "配置 profile")
	fs.StringVar(&a.configDir, "config-dir", a.configDir, "配置目录")
	fs.Usage = func() {
		if text, ok := cmdHelpText[name]; ok {
			fmt.Fprint(a.stderr, text)
		}
		fs.PrintDefaults()
	}
	return fs
}

// parseInterspersed 允许标志与位置参数混写（如 accept <id> --out dir），
// 标准 flag 包做不到这一点。-- 之后全部按位置参数处理。
func parseInterspersed(fs *flag.FlagSet, args []string) ([]string, error) {
	var positional []string
	for len(args) > 0 {
		if args[0] == "--" {
			positional = append(positional, args[1:]...)
			break
		}
		if err := fs.Parse(args); err != nil {
			return nil, err
		}
		rest := fs.Args()
		if len(rest) == 0 {
			break
		}
		positional = append(positional, rest[0])
		args = rest[1:]
	}
	return positional, nil
}

func (a *app) usageError(msg string) int {
	fmt.Fprintf(a.stderr, "错误: %s\n运行 relaydrop-cli --help 查看用法\n", msg)
	return 2
}

// fail 输出友好错误并返回退出码。--json 时错误 JSON 写 stderr，stdout 保持干净。
func (a *app) fail(err error) int {
	code, hint, exit := classifyError(err)
	if a.jsonOut {
		payload := map[string]any{"error": map[string]any{
			"code": code, "message": err.Error(), "hint": hint,
		}}
		raw, _ := json.Marshal(payload)
		fmt.Fprintln(a.stderr, string(raw))
		return exit
	}
	fmt.Fprintf(a.stderr, "错误: %s\n", friendlyMessage(err))
	if hint != "" {
		fmt.Fprintf(a.stderr, "建议: %s\n", hint)
	}
	return exit
}

func classifyError(err error) (code, hint string, exit int) {
	if errors.Is(err, client.ErrNotBound) {
		return "not_bound", "先运行 relaydrop-cli bind --server <地址> --username <账号> 绑定本机", 3
	}
	if client.IsTransport(err) {
		return "network_error", "检查服务器地址是否正确、服务器是否在线、网络是否可达（status 可测连通性）", 1
	}
	var apiErr *client.APIError
	if errors.As(err, &apiErr) {
		switch apiErr.Code {
		case "unauthorized", "invalid_credentials":
			exit = 3
		case "device_not_found", "transfer_not_found", "file_not_found", "not_found":
			exit = 4
		case "quota_exceeded", "file_too_large", "transfer_too_large", "too_many_files":
			exit = 5
		default:
			exit = 1
		}
		return apiErr.Code, apiErr.Hint(), exit
	}
	return "error", "", 1
}

func friendlyMessage(err error) string {
	if errors.Is(err, client.ErrNotBound) {
		return "尚未绑定设备"
	}
	if client.IsTransport(err) {
		return "无法连接服务器: " + err.Error()
	}
	var apiErr *client.APIError
	if errors.As(err, &apiErr) {
		return fmt.Sprintf("服务端返回 %s（HTTP %d）: %s", apiErr.Code, apiErr.Status, apiErr.Message)
	}
	return err.Error()
}

func (a *app) printJSON(v any) {
	raw, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		fmt.Fprintln(a.stderr, "错误: JSON 编码失败:", err)
		return
	}
	fmt.Fprintln(a.stdout, string(raw))
}

func (a *app) store() (*client.Store, error) {
	return client.NewStore(a.configDir, a.profile)
}

// loadClient 读取本地绑定并构造已认证客户端。
func (a *app) loadClient() (*client.Client, *client.Config, *client.Store, error) {
	store, err := a.store()
	if err != nil {
		return nil, nil, nil, err
	}
	cfg, token, err := store.Load()
	if err != nil {
		return nil, nil, store, err
	}
	server := cfg.Server
	if a.server != "" && a.server != cfg.Server {
		fmt.Fprintf(a.stderr, "警告: --server %s 与绑定时的服务器 %s 不同，凭证可能无效\n", a.server, cfg.Server)
		server = a.server
	}
	c, err := client.New(server, token)
	if err != nil {
		return nil, nil, store, err
	}
	return c, cfg, store, nil
}

func (a *app) warnPlainHTTP(server string) {
	if client.IsPlainHTTPRemote(server) {
		fmt.Fprintf(a.stderr, "警告: %s 是非本机的明文 HTTP，设备凭证与文件内容在网络上裸奔；建议改用 HTTPS 或 Tailscale/内网\n", server)
	}
}

func (a *app) isTTY() bool {
	f, ok := a.stdin.(*os.File)
	if !ok {
		return false
	}
	info, err := f.Stat()
	return err == nil && info.Mode()&os.ModeCharDevice != 0
}

// promptLine 从终端读一行（带提示，写 stderr 不污染 stdout）。
func (a *app) promptLine(label string) (string, error) {
	fmt.Fprint(a.stderr, label)
	reader := bufio.NewReader(a.stdin)
	line, err := reader.ReadString('\n')
	if err != nil && line == "" {
		return "", err
	}
	return strings.TrimSpace(line), nil
}

// confirm 危险操作确认：--yes 直接放行；交互终端问 y/N；非交互且无 --yes 拒绝。
func (a *app) confirm(yes bool, question string) (bool, error) {
	if yes {
		return true, nil
	}
	if !a.isTTY() {
		return false, errors.New("非交互环境下请加 --yes 确认")
	}
	answer, err := a.promptLine(question + " [y/N] ")
	if err != nil {
		return false, err
	}
	return strings.EqualFold(answer, "y") || strings.EqualFold(answer, "yes"), nil
}

// ---- bind ----

func (a *app) cmdBind(ctx context.Context, args []string) int {
	fs := a.newFlagSet("bind")
	username := fs.String("username", "", "账号")
	deviceName := fs.String("device-name", "", "设备名（默认主机名）")
	force := fs.Bool("force", false, "覆盖已有绑定")
	pos, err := parseInterspersed(fs, args)
	if err != nil {
		return 2
	}
	if len(pos) > 0 {
		return a.usageError("bind 不接受位置参数")
	}
	store, err := a.store()
	if err != nil {
		return a.fail(err)
	}
	if store.Exists() && !*force {
		cfg, _, _ := store.Load()
		name := ""
		if cfg != nil {
			name = fmt.Sprintf("（已绑定到 %s，设备 %s）", cfg.Server, cfg.DeviceName)
		}
		return a.fail(fmt.Errorf("本机已绑定%s；确要重新绑定请加 --force（旧设备记录之后可用 unbind --device 清理）", name))
	}

	server := a.server
	if server == "" && a.isTTY() {
		server, err = a.promptLine("服务器地址（如 https://nas.example.com）: ")
		if err != nil {
			return a.fail(err)
		}
	}
	if server == "" {
		return a.usageError("缺少服务器地址：--server <url> 或环境变量 RELAYDROP_SERVER")
	}
	if *username == "" && a.isTTY() {
		*username, err = a.promptLine("账号: ")
		if err != nil {
			return a.fail(err)
		}
	}
	if *username == "" {
		return a.usageError("缺少账号：--username <账号>")
	}
	if *deviceName == "" {
		*deviceName, _ = os.Hostname()
		if *deviceName == "" {
			*deviceName = "cli"
		}
	}

	c, err := client.New(server, "")
	if err != nil {
		return a.fail(err)
	}
	a.warnPlainHTTP(c.BaseURL)

	// 绑定前先确认地址可达与协议兼容（protocol.md §9）。
	info, err := c.ServerInfo(ctx)
	if err != nil {
		return a.fail(fmt.Errorf("无法获取服务器信息: %w", err))
	}
	if major := strings.SplitN(info.ProtocolVersion, ".", 2)[0]; major != "1" {
		return a.fail(fmt.Errorf("服务端协议版本 %s 与客户端 %s 不兼容，请升级客户端", info.ProtocolVersion, client.ProtocolVersion))
	}

	password := a.getenv("RELAYDROP_PASSWORD")
	if password == "" {
		password, err = a.readPassword("密码: ")
		if err != nil {
			return a.fail(err)
		}
	}
	if password == "" {
		return a.fail(errors.New("密码为空"))
	}

	resp, err := c.Bind(ctx, *username, password, *deviceName, "cli", version)
	if err != nil {
		return a.fail(err)
	}
	cfg := &client.Config{
		Server: c.BaseURL, Username: *username,
		DeviceID: resp.DeviceID, DeviceName: resp.Device.Name, BoundAt: time.Now().UTC(),
	}
	if err := store.Save(cfg, resp.DeviceToken); err != nil {
		return a.fail(fmt.Errorf("绑定成功但保存本地配置失败（凭证已签发，设备 ID %s）: %w", resp.DeviceID, err))
	}
	if a.jsonOut {
		a.printJSON(map[string]any{
			"bound": true, "server": cfg.Server, "username": cfg.Username,
			"device_id": cfg.DeviceID, "device_name": cfg.DeviceName,
			"server_version": info.ServerVersion, "protocol_version": info.ProtocolVersion,
		})
		return 0
	}
	fmt.Fprintf(a.stdout, "绑定成功: %s 作为设备「%s」(%s) 绑定到 %s\n",
		*username, cfg.DeviceName, cfg.DeviceID, cfg.Server)
	return 0
}

// readPassword 读密码：终端时关回显；管道输入时读一行。
func (a *app) readPassword(label string) (string, error) {
	if a.isTTY() {
		fmt.Fprint(a.stderr, label)
		pw, err := readPasswordNoEcho(a.stdin.(*os.File))
		fmt.Fprintln(a.stderr)
		return pw, err
	}
	reader := bufio.NewReader(a.stdin)
	line, err := reader.ReadString('\n')
	if err != nil && line == "" {
		return "", errors.New("无法读取密码：请在终端交互输入，或设置环境变量 RELAYDROP_PASSWORD")
	}
	return strings.TrimRight(line, "\r\n"), nil
}

// ---- devices ----

func (a *app) cmdDevices(ctx context.Context, args []string) int {
	fs := a.newFlagSet("devices")
	pos, err := parseInterspersed(fs, args)
	if err != nil {
		return 2
	}
	if len(pos) > 0 {
		return a.usageError("devices 不接受位置参数")
	}
	c, _, _, err := a.loadClient()
	if err != nil {
		return a.fail(err)
	}
	devices, err := c.Devices(ctx)
	if err != nil {
		return a.fail(err)
	}
	if a.jsonOut {
		a.printJSON(map[string]any{"items": devices})
		return 0
	}
	if len(devices) == 0 {
		fmt.Fprintln(a.stdout, "没有设备（异常：至少应有本机）")
		return 0
	}
	w := tabwriter.NewWriter(a.stdout, 0, 4, 2, ' ', 0)
	fmt.Fprintln(w, "名称\t平台\t状态\t最后在线\tID")
	for _, d := range devices {
		name := d.Name
		if d.IsSelf {
			name += "（本机）"
		}
		online := "离线"
		if d.Online {
			online = "在线"
		}
		fmt.Fprintf(w, "%s\t%s\t%s\t%s\t%s\n", name, d.Platform, online, formatTime(d.LastSeenAt), d.ID)
	}
	w.Flush()
	return 0
}

// ---- send ----

func (a *app) cmdSend(ctx context.Context, args []string) int {
	fs := a.newFlagSet("send")
	message := fs.String("message", "", "文本附言（最长 2000 字符）")
	chunkSize := fs.Int64("chunk-size", 0, "期望分块大小（字节，服务端会夹取协商）")
	pos, err := parseInterspersed(fs, args)
	if err != nil {
		return 2
	}
	if len(pos) < 2 {
		return a.usageError("用法: send <设备名或ID> <文件...>")
	}
	target, paths := pos[0], pos[1:]

	c, cfg, _, err := a.loadClient()
	if err != nil {
		return a.fail(err)
	}
	devices, err := c.Devices(ctx)
	if err != nil {
		return a.fail(err)
	}
	recipient, err := resolveDevice(devices, target)
	if err != nil {
		return a.fail(err)
	}
	if recipient.IsSelf || recipient.ID == cfg.DeviceID {
		return a.fail(&client.APIError{Status: 422, Code: "cannot_send_to_self", Message: "cannot send to self"})
	}

	files := make([]*client.LocalFile, 0, len(paths))
	var total int64
	for _, p := range paths {
		if !a.jsonOut {
			fmt.Fprintf(a.stderr, "计算哈希: %s\n", p)
		}
		f, err := client.PrepareLocalFile(p)
		if err != nil {
			return a.fail(err)
		}
		files = append(files, f)
		total += f.Size
	}
	if !a.jsonOut {
		fmt.Fprintf(a.stderr, "发送 %d 个文件（%s）到「%s」…\n", len(files), humanSize(total), recipient.Name)
	}
	lastPercent := -1
	progress := func(p client.Progress) {
		if a.jsonOut {
			return
		}
		percent := 100
		if p.BytesTotal > 0 {
			percent = int(p.BytesDone * 100 / p.BytesTotal)
		}
		if percent == lastPercent && p.BytesDone != p.BytesTotal {
			return
		}
		lastPercent = percent
		fmt.Fprintf(a.stderr, "\r上传 %s: %s / %s (%d%%)   ", p.FileName, humanSize(p.BytesDone), humanSize(p.BytesTotal), percent)
		if p.BytesDone == p.BytesTotal {
			fmt.Fprintln(a.stderr)
		}
	}
	transfer, err := c.Send(ctx, recipient.ID, *message, *chunkSize, files, progress)
	if err != nil {
		if !a.jsonOut {
			fmt.Fprintln(a.stderr)
		}
		return a.fail(err)
	}
	if a.jsonOut {
		a.printJSON(transfer)
		return 0
	}
	fmt.Fprintf(a.stdout, "发送成功: 传输 %s 已就绪（ready），等待「%s」接收；过期时间 %s\n",
		transfer.ID, recipient.Name, formatTime(transfer.ExpiresAt))
	return 0
}

// resolveDevice 按 ID 或名称解析目标设备；重名时要求用 ID。
func resolveDevice(devices []client.Device, target string) (*client.Device, error) {
	for i := range devices {
		if devices[i].ID == target {
			return &devices[i], nil
		}
	}
	var matches []*client.Device
	for i := range devices {
		if devices[i].Name == target {
			matches = append(matches, &devices[i])
		}
	}
	switch len(matches) {
	case 1:
		return matches[0], nil
	case 0:
		return nil, &client.APIError{Status: 404, Code: "device_not_found",
			Message: fmt.Sprintf("找不到设备 %q", target)}
	default:
		ids := make([]string, len(matches))
		for i, m := range matches {
			ids[i] = m.ID
		}
		return nil, fmt.Errorf("设备名 %q 有 %d 台重名，请改用 ID: %s", target, len(matches), strings.Join(ids, ", "))
	}
}

// ---- inbox ----

func (a *app) cmdInbox(ctx context.Context, args []string) int {
	fs := a.newFlagSet("inbox")
	limit := fs.Int("limit", 50, "最多列出条数（1-200）")
	pos, err := parseInterspersed(fs, args)
	if err != nil {
		return 2
	}
	if len(pos) > 0 {
		return a.usageError("inbox 不接受位置参数")
	}
	if *limit < 1 || *limit > 200 {
		return a.usageError("--limit 须在 1-200 之间")
	}
	c, _, _, err := a.loadClient()
	if err != nil {
		return a.fail(err)
	}
	page, err := c.Inbox(ctx, *limit, "")
	if err != nil {
		return a.fail(err)
	}
	if a.jsonOut {
		a.printJSON(page)
		return 0
	}
	if len(page.Items) == 0 {
		fmt.Fprintln(a.stdout, "收件箱是空的")
		return 0
	}
	w := tabwriter.NewWriter(a.stdout, 0, 4, 2, ' ', 0)
	fmt.Fprintln(w, "传输ID\t来自\t状态\t文件\t大小\t过期\t附言")
	for _, t := range page.Items {
		msg := ""
		if t.Message != nil {
			msg = *t.Message
		}
		fmt.Fprintf(w, "%s\t%s\t%s\t%d\t%s\t%s\t%s\n",
			t.ID, t.SenderNameSnapshot, t.Status, len(t.Files), humanSize(t.TotalSize), formatTime(t.ExpiresAt), msg)
		for _, f := range t.Files {
			fmt.Fprintf(w, "  └ %s\t\t\t\t%s\t\t\n", f.Name, humanSize(f.Size))
		}
	}
	w.Flush()
	if page.NextCursor != nil {
		fmt.Fprintf(a.stdout, "（还有更多，用 --limit 调大条数查看）\n")
	}
	return 0
}

// ---- accept ----

func (a *app) cmdAccept(ctx context.Context, args []string) int {
	fs := a.newFlagSet("accept")
	outDir := fs.String("out", ".", "下载目录")
	pos, err := parseInterspersed(fs, args)
	if err != nil {
		return 2
	}
	if len(pos) != 1 {
		return a.usageError("用法: accept <transfer-id> [--out 目录]")
	}
	transferID := pos[0]
	c, _, _, err := a.loadClient()
	if err != nil {
		return a.fail(err)
	}
	if err := os.MkdirAll(*outDir, 0o755); err != nil {
		return a.fail(fmt.Errorf("无法创建下载目录: %w", err))
	}

	// accept 幂等：ready -> accepted，已 accepted 重复调用返回当前对象。
	transfer, err := c.Accept(ctx, transferID)
	if err != nil {
		return a.fail(err)
	}
	if transfer.Status == "completed" {
		return a.fail(fmt.Errorf("传输 %s 已完成接收，服务端暂存文件已删除", transferID))
	}

	type savedFile struct {
		Name string `json:"name"`
		Path string `json:"path"`
		Size int64  `json:"size"`
	}
	var saved []savedFile
	for _, file := range transfer.Files {
		path, err := a.downloadOne(ctx, c, transfer.ID, file, *outDir)
		if err != nil {
			// 校验/下载失败不 ack：文件留在 accepted，可重新 accept 重下。
			return a.fail(fmt.Errorf("下载 %s 失败（未 ack，可重新运行 accept 重试）: %w", file.Name, err))
		}
		saved = append(saved, savedFile{Name: file.Name, Path: path, Size: file.Size})
		if !a.jsonOut {
			fmt.Fprintf(a.stdout, "已保存: %s (%s)\n", path, humanSize(file.Size))
		}
	}

	// 全部文件下载且哈希校验通过后才 ack（protocol.md §6.5）。
	acked, err := c.Ack(ctx, transferID)
	if err != nil {
		return a.fail(fmt.Errorf("文件已下载校验通过，但 ack 失败（服务端暂存未删，可重新运行 accept 补 ack）: %w", err))
	}
	if a.jsonOut {
		a.printJSON(map[string]any{"transfer": acked, "files": saved})
		return 0
	}
	fmt.Fprintf(a.stdout, "接收完成: 传输 %s 已确认（completed），服务端暂存已清理\n", transferID)
	return 0
}

// downloadOne 下载单个文件：先落 .part 临时文件并边下边算哈希，
// 大小与 SHA-256 都对上才改名到最终位置。已存在且哈希一致则跳过。
func (a *app) downloadOne(ctx context.Context, c *client.Client, transferID string, file client.TransferFile, outDir string) (string, error) {
	safeName := client.SanitizeFilename(file.Name, "file-"+shortID(file.ID))
	dest := filepath.Join(outDir, safeName)
	if hash, size, err := client.HashFile(dest); err == nil && size == file.Size && hash == file.SHA256 {
		if !a.jsonOut {
			fmt.Fprintf(a.stderr, "%s 已存在且校验一致，跳过下载\n", dest)
		}
		return dest, nil
	}

	tmp, err := os.CreateTemp(outDir, ".relaydrop-*.part")
	if err != nil {
		return "", err
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName) // 成功 rename 后无操作

	hasher := sha256.New()
	lastPercent := -1
	written, err := c.Download(ctx, transferID, file.ID, io.MultiWriter(tmp, hasher), func(n int64) {
		if a.jsonOut || file.Size == 0 {
			return
		}
		percent := int(n * 100 / file.Size)
		if percent != lastPercent {
			lastPercent = percent
			fmt.Fprintf(a.stderr, "\r下载 %s: %s / %s (%d%%)   ", file.Name, humanSize(n), humanSize(file.Size), percent)
		}
	})
	if !a.jsonOut && file.Size > 0 {
		fmt.Fprintln(a.stderr)
	}
	if err != nil {
		tmp.Close()
		return "", err
	}
	if err := tmp.Close(); err != nil {
		return "", err
	}
	if written != file.Size {
		return "", fmt.Errorf("大小不符: 期望 %d 字节，收到 %d 字节", file.Size, written)
	}
	if got := hex.EncodeToString(hasher.Sum(nil)); got != file.SHA256 {
		return "", fmt.Errorf("SHA-256 校验失败: 期望 %s，实际 %s（本地坏文件已删除，未 ack）", file.SHA256, got)
	}
	_ = os.Chmod(tmpName, 0o644)
	finalPath := client.UniquePath(outDir, safeName)
	if err := os.Rename(tmpName, finalPath); err != nil {
		return "", err
	}
	return finalPath, nil
}

// ---- reject / unbind ----

func (a *app) cmdReject(ctx context.Context, args []string) int {
	fs := a.newFlagSet("reject")
	yes := fs.Bool("yes", false, "跳过确认")
	pos, err := parseInterspersed(fs, args)
	if err != nil {
		return 2
	}
	if len(pos) != 1 {
		return a.usageError("用法: reject <transfer-id> [--yes]")
	}
	c, _, _, err := a.loadClient()
	if err != nil {
		return a.fail(err)
	}
	ok, err := a.confirm(*yes, fmt.Sprintf("拒收传输 %s？服务端将删除暂存文件。", pos[0]))
	if err != nil {
		return a.fail(err)
	}
	if !ok {
		fmt.Fprintln(a.stdout, "已取消")
		return 0
	}
	transfer, err := c.Reject(ctx, pos[0])
	if err != nil {
		return a.fail(err)
	}
	if a.jsonOut {
		a.printJSON(transfer)
		return 0
	}
	fmt.Fprintf(a.stdout, "已拒收传输 %s，服务端暂存已清理\n", transfer.ID)
	return 0
}

func (a *app) cmdUnbind(ctx context.Context, args []string) int {
	fs := a.newFlagSet("unbind")
	deviceID := fs.String("device", "", "远程解绑的设备 ID（缺省解绑本机）")
	yes := fs.Bool("yes", false, "跳过确认")
	pos, err := parseInterspersed(fs, args)
	if err != nil {
		return 2
	}
	if len(pos) > 0 {
		return a.usageError("unbind 不接受位置参数")
	}
	c, cfg, store, err := a.loadClient()
	if err != nil {
		return a.fail(err)
	}

	if *deviceID != "" && *deviceID != cfg.DeviceID {
		ok, err := a.confirm(*yes, fmt.Sprintf("远程解绑设备 %s？其未完成传输将被取消。", *deviceID))
		if err != nil {
			return a.fail(err)
		}
		if !ok {
			fmt.Fprintln(a.stdout, "已取消")
			return 0
		}
		if err := c.UnbindDevice(ctx, *deviceID); err != nil {
			return a.fail(err)
		}
		if a.jsonOut {
			a.printJSON(map[string]any{"unbound_device_id": *deviceID})
			return 0
		}
		fmt.Fprintf(a.stdout, "已解绑设备 %s\n", *deviceID)
		return 0
	}

	ok, err := a.confirm(*yes, fmt.Sprintf("解绑本机「%s」？未完成传输将被取消，本地凭证会被清除。", cfg.DeviceName))
	if err != nil {
		return a.fail(err)
	}
	if !ok {
		fmt.Fprintln(a.stdout, "已取消")
		return 0
	}
	err = c.UnbindSelf(ctx)
	if err != nil && !client.IsCode(err, "unauthorized") {
		// 网络等错误时保留本地凭证，方便重试；401 说明服务端已解绑，可清本地。
		return a.fail(err)
	}
	if clearErr := store.Clear(); clearErr != nil {
		return a.fail(fmt.Errorf("服务端已解绑，但清除本地配置失败: %w", clearErr))
	}
	if a.jsonOut {
		a.printJSON(map[string]any{"unbound": true, "device_id": cfg.DeviceID})
		return 0
	}
	fmt.Fprintf(a.stdout, "已解绑本机「%s」，本地凭证已清除\n", cfg.DeviceName)
	return 0
}

// ---- status ----

func (a *app) cmdStatus(ctx context.Context, args []string) int {
	fs := a.newFlagSet("status")
	pos, err := parseInterspersed(fs, args)
	if err != nil {
		return 2
	}
	if len(pos) > 0 {
		return a.usageError("status 不接受位置参数")
	}

	store, err := a.store()
	if err != nil {
		return a.fail(err)
	}
	cfg, token, loadErr := store.Load()
	bound := loadErr == nil

	server := a.server
	if server == "" && bound {
		server = cfg.Server
	}

	result := map[string]any{"bound": bound}
	if bound {
		result["server"] = cfg.Server
		result["username"] = cfg.Username
		result["device_id"] = cfg.DeviceID
		result["device_name"] = cfg.DeviceName
		result["bound_at"] = cfg.BoundAt
	}

	var info *client.ServerInfo
	var heartbeat *client.HeartbeatResponse
	var netErr error
	if server != "" {
		c, err := client.New(server, token)
		if err != nil {
			return a.fail(err)
		}
		info, netErr = c.ServerInfo(ctx)
		if netErr == nil {
			result["server_info"] = info
			if bound {
				heartbeat, netErr = c.Heartbeat(ctx)
				if netErr == nil {
					result["inbox_pending_count"] = heartbeat.InboxPendingCount
					result["server_time"] = heartbeat.ServerTime
				}
			}
		}
		if netErr != nil {
			code, hint, _ := classifyError(netErr)
			result["error"] = map[string]any{"code": code, "message": netErr.Error(), "hint": hint}
		}
	}

	if a.jsonOut {
		a.printJSON(result)
		if netErr != nil {
			return 1
		}
		return 0
	}

	if !bound {
		fmt.Fprintln(a.stdout, "绑定状态: 未绑定")
		fmt.Fprintln(a.stdout, "建议: 运行 relaydrop-cli bind --server <地址> --username <账号> 绑定本机")
	} else {
		fmt.Fprintf(a.stdout, "绑定状态: 已绑定\n服务器: %s\n账号: %s\n本机设备: %s (%s)\n绑定时间: %s\n",
			cfg.Server, cfg.Username, cfg.DeviceName, cfg.DeviceID, cfg.BoundAt.Local().Format("2006-01-02 15:04"))
		a.warnPlainHTTP(cfg.Server)
	}
	if server == "" {
		return 0
	}
	if netErr != nil {
		fmt.Fprintf(a.stdout, "服务器连通性: 失败（%s）\n", friendlyMessage(netErr))
		_, hint, _ := classifyError(netErr)
		if hint != "" {
			fmt.Fprintf(a.stdout, "建议: %s\n", hint)
		}
		return 1
	}
	fmt.Fprintf(a.stdout, "服务器: %s %s（协议 %s）\n", info.Name, info.ServerVersion, info.ProtocolVersion)
	fmt.Fprintf(a.stdout, "限制: 单文件 ≤ %s，单次 ≤ %s / %d 个文件，账号配额 %s，保留 %d 天\n",
		humanSize(info.Limits.MaxFileSize), humanSize(info.Limits.MaxTransferSize),
		info.Limits.MaxFilesPerTransfer, humanSize(info.Limits.StorageQuota), info.Limits.RetentionDays)
	if heartbeat != nil {
		fmt.Fprintf(a.stdout, "收件箱待处理: %d\n", heartbeat.InboxPendingCount)
	}
	return 0
}

// ---- 格式化 ----

func humanSize(n int64) string {
	const unit = 1024
	if n < unit {
		return strconv.FormatInt(n, 10) + " B"
	}
	div, exp := int64(unit), 0
	for v := n / unit; v >= unit && exp < 5; v /= unit {
		div *= unit
		exp++
	}
	return fmt.Sprintf("%.1f %ciB", float64(n)/float64(div), "KMGTPE"[exp])
}

func formatTime(t *time.Time) string {
	if t == nil {
		return "-"
	}
	return t.Local().Format("2006-01-02 15:04")
}

func shortID(id string) string {
	if len(id) > 8 {
		return id[:8]
	}
	return id
}
