# RelayDrop

自托管的多端文件传输软件：给设备发快递，服务器是驿站。
绑定同一账号的设备互相可见，文件暂存在你自己的服务器上，
对方上线后在收件箱里手动接收或拒收，送达后服务器自动清理。

不是局域网直传（LocalSend），不是文件夹同步（Syncthing），
不是链接分享（Pingvin Share）——是 SFTP 中转流程的优雅版：
文件有明确收件设备、有收件箱与接受/拒收、每台设备独立凭证可单独吊销。

## 当前状态

核心已完成并在真实环境跑通（2026-12-25）：

- **服务端 + CLI**（Go 单二进制，自带 SQLite）：账号/设备绑定、
  分块断点续传、离线暂存（默认保留 7 天）、手动接收/拒收、
  WebSocket 推送、协议 1.1、绑定并发限流与惰性过期检查
  （F-01/F-02 安全修复）等均已实现；端到端测试
  131 PASS / 0 FAIL / 0 SKIP。
- **Android 客户端**（Flutter）：已完成并合并到 main，包括
  Android 平台适配（系统分享发送、通知保活、安全存储、
  接收文件落「下载/RelayDrop」等）、发送修复、发送成功后
  清空、跟随系统主题色。已在 REDMI K80 Ultra 上真机验证。
- **Linux 客户端**（Flutter）：已完成，可绑定、收发文件。
- **真实部署已验证**：服务端部署在 Ubuntu 服务器（2 核 2G），
  单二进制 + systemd，只走 Tailscale、不暴露公网端口；
  安全组放行 UDP 41641 后，手机/电脑与服务器 Tailscale 直连。
  Android 与 Linux 双向发送、拒收、重试均已真机验证成功。
- **文档齐全**：部署指南、迁移清单、运维手册、FAQ 与
  安全审查报告都在 `docs/` 下。
- **尚未验证**：Docker 部署首跑、CI。Docker 配置已备好
  （`deploy/`），但还没在真实环境完整跑过一遍，别当已验证用。
- **计划中**：Windows 端、release 签名；macOS / iOS 以后再说。

首发平台：Android、Linux；服务端目标部署在普通 Linux 服务器 /
NAS / Docker（2 核 2G 绰绰有余）。

## 仓库布局

```
relaydrop/
├── AGENT.md            # 总规划与多 agent 协作手册（唯一共同依据）
├── docs/
│   ├── protocol.md     # 协议契约：接口、状态机、错误码（实现照此写）
│   ├── deploy.md       # 部署指南：Docker / systemd、HTTPS 三种场景、配置项
│   ├── migrate.md      # 服务端迁移清单：换服务器/到期搬家
│   ├── operations.md   # 服务器运维手册：日常检查、备份升级、故障排查
│   ├── faq.md          # 常见问题速查
│   └── security-review.md  # 安全审查报告
├── server/             # Go module：服务端 + CLI
│   ├── cmd/relaydrop-server/
│   ├── cmd/relaydrop-cli/
│   └── internal/       # auth / devices / transfers / storage /
│                       # notify / httpapi / store / client
├── client/             # Flutter App（Android / Linux）
├── packages/           # Dart 包（path 依赖）
│   ├── core_protocol/  # API 模型与客户端、错误码
│   ├── core_domain/    # 纯业务：实体、用例、仓储接口
│   ├── core_transfer/  # 分块上传/下载引擎、续传、哈希、队列
│   ├── design_system/  # 设计令牌与通用组件
│   └── platform_api/   # 平台能力接口（只定义，不实现）
├── deploy/             # Docker Compose / Caddy / systemd 单元与配置示例
├── tests/e2e/          # 端到端测试脚本
└── prompts/            # 每个 agent 的任务提示词（T01–T12）
```

## 怎么读这个仓库

1. 先读 [`AGENT.md`](AGENT.md)：产品定义、架构、技术选型、
   任务拆分与多 agent 协作规则都在里面，它是唯一共同依据。
2. 写任何客户端/服务端代码前读 [`docs/protocol.md`](docs/protocol.md)：
   每个接口的方法、路径、请求/响应示例、错误码全表都在里面。
3. 领任务看 [`prompts/`](prompts/)：`00-coordinator.md` 是协调者手册，
   `T01`–`T12` 是各任务提示词，含文件所有权与验收标准。

## 部署

服务端是 Go 单二进制（自带 SQLite，不依赖外部服务），
两种部署方式任选，完整步骤、HTTPS 场景、备份恢复见
[`docs/deploy.md`](docs/deploy.md)，换服务器见
[`docs/migrate.md`](docs/migrate.md)，日常运维见
[`docs/operations.md`](docs/operations.md)，出问题查
[`docs/faq.md`](docs/faq.md)。

**Docker Compose**（数据存在卷里，删容器不丢）：

```bash
docker compose -f deploy/docker-compose.yml up -d --build
docker compose -f deploy/docker-compose.yml run --rm relaydrop user add lin
curl http://127.0.0.1:8080/api/v1/server-info   # 有 JSON 返回即部署成功
```

**单二进制 + systemd**（已在真实服务器验证）：`cd server && go build -o relaydrop-server ./cmd/relaydrop-server`，
把二进制装到 `/usr/local/bin/`、`deploy/relaydrop.service` 装到
`/etc/systemd/system/`，建专用用户后 `systemctl enable --now relaydrop`，
再 `relaydrop-server user add <账号>` 建号（细节见部署文档）。
走 Tailscale 时**先 `tailscale up` 登录拿到 `100.x` 地址**，
把配置里的监听地址改成它，再启动服务；验证用
`curl http://100.x.y.z:8080/api/v1/server-info`（填 Tailscale
地址，不是 `127.0.0.1`）。

服务端只讲明文 HTTP，加密靠部署方式：有域名用 Caddy 反代自动证书
（示例 `deploy/Caddyfile.example`）；没域名走 Tailscale
（客户端填 `http://100.x.y.z:8080`，流量在隧道内加密；手机/电脑
可用 FlClash 内置 Tailscale 出站，不必装官方 App，见部署文档）
或可信局域网；自签证书因客户端尚不支持指纹固定暂时走不通。
**明文端口不要直接暴露在公网上。** 配置（监听地址、配额、
保留天数等）全走环境变量，表格见部署文档「配置项」。

## 本地验证

```bash
# 服务端与 CLI（需要 Go 1.23 或更高版本）
cd server
go vet ./...
go build ./...
go test ./...

# 客户端（需要 Flutter ≥ 3.47；Android 构建还需 JDK 17 与 Android SDK 36）
cd ../client
flutter pub get
flutter analyze
flutter test
flutter build apk --debug     # Android
flutter build linux           # Linux 桌面
```

端到端测试脚本在 `tests/e2e/`。CI 尚未接通，以上命令目前靠
本地手动跑。
