# RelayDrop

[English](README.md) | [简体中文](README.zh-CN.md)

自托管的多端文件传输软件：给自己的设备发快递，服务器是驿站。

绑定同一账号的设备互相可见，文件暂存在你自己的服务器上，
对方不在线也能发——上线后在收件箱里手动接收或拒收，
送达后服务器自动清理。

RelayDrop 不是局域网直传（LocalSend），不是文件夹同步
（Syncthing），不是链接分享（Pingvin Share）。它是我以前
「手机传服务器、电脑用 SFTP 取」那套流程的优雅版：
文件有明确的收件设备，有收件箱与接受/拒收，
每台设备独立凭证、可单独吊销。

## 功能特性

- **按设备投递**——发给账号下绑定的某台设备，服务端维护设备表。
- **离线暂存**——对方不在线也能发，文件在服务器上等
  （默认保留 7 天），接收或拒收后自动删除。
- **分块断点续传**，带哈希校验。
- **WebSocket 实时推送**，断线自动回退轮询。
- **每台设备独立 token**，服务端只存哈希，解绑即吊销。
- **服务端单二进制**（Go + 内嵌 SQLite），附 CLI 客户端。
- **一套 Flutter UI** 覆盖 Android、Linux、Windows，
  各平台单独适配：Android 系统分享发送；桌面端托盘、
  拖拽、通知、开机自启、静默启动。
- **经安全审查加固**——绑定限流与并发上限、惰性过期检查，
  脚本化端到端测试 131 项覆盖完整收发/拒收流程。

## 平台支持

| 组件 | 状态 |
| --- | --- |
| Android 客户端 | ✅ |
| Linux 客户端 | ✅ |
| Windows 客户端 | ✅ |
| 服务端（Linux，单二进制或 Docker） | ✅ |
| CLI 客户端 | ✅ |
| macOS / iOS | 计划中 |

当前版本：**1.0.0**。

## 快速开始

你需要一台自己的服务器——小 VPS、NAS 或任何 Linux 机器，
2 核 2G 绰绰有余。

### 1. 部署服务端

Docker Compose：

```bash
docker compose -f deploy/docker-compose.yml up -d --build
docker compose -f deploy/docker-compose.yml run --rm relaydrop user add <账号>
curl http://127.0.0.1:8080/api/v1/server-info
```

或单二进制 + systemd。两种方式、HTTPS 场景、配置项、
备份升级见 [docs/deploy.md](docs/deploy.md)。

服务端本身讲明文 HTTP，加密靠部署方式：

- **域名 + 反向代理**（如 Caddy，自动证书），或
- **Tailscale**——不用域名、不暴露公网端口，
  客户端填服务器的 `100.x` 地址，或
- 可信局域网。

**明文端口不要直接暴露在公网上。**

### 2. 安装客户端并绑定

从 [Releases](https://github.com/AcidLim/relaydrop/releases)
下载客户端，填服务器地址，用刚创建的账号绑定。
每台设备绑一次，之后互相可见。

### 3. 发送

选文件、选设备、发送。对方在收件箱里接收或拒收——
在线立刻到，不在线等上线。

## 下载

Android、Linux、Windows 客户端与服务端包发布在
[Releases 页面](https://github.com/AcidLim/relaydrop/releases)，
附 SHA256 校验和与构建来源证明。Release 由 GitHub Actions
在推送 `v*` 标签时自动构建，Android 包用维护者的正式密钥签名。

## 从源码构建

服务端与 CLI（Go 1.23+）：

```bash
cd server
go build -o relaydrop-server ./cmd/relaydrop-server
go build -o relaydrop-cli ./cmd/relaydrop-cli
go test ./...
```

客户端（Flutter；Android 构建还需 JDK 17 与 Android SDK 36）：

```bash
cd client
flutter pub get
flutter analyze
flutter test
flutter build apk --release      # Android
flutter build linux --release    # Linux
flutter build windows --release  # Windows
```

CI 在每次推送时构建并测试全部组件，见 `.github/workflows/ci.yml`。

## 文档

- [docs/protocol.md](docs/protocol.md)——协议契约：接口、状态机、错误码
- [docs/deploy.md](docs/deploy.md)——部署指南：Docker / systemd、
  HTTPS 场景、配置项
- [docs/migrate.md](docs/migrate.md)——服务端迁移清单
- [docs/operations.md](docs/operations.md)——运维手册：日常检查、
  备份升级、故障排查
- [docs/faq.md](docs/faq.md)——常见问题
- [docs/security-review.md](docs/security-review.md)——安全审查报告
- [docs/roadmap.md](docs/roadmap.md)——Roadmap
- [AGENT.md](AGENT.md)——产品定义与架构

## 仓库布局

```
relaydrop/
├── server/    # Go module：服务端 + CLI
├── client/    # Flutter App（Android / Linux / Windows）
├── packages/  # 共享 Dart 包（协议、业务、传输、UI）
├── deploy/    # Docker Compose / Caddy / systemd 示例
├── docs/      # 协议、部署、运维、FAQ
└── tests/     # 端到端测试脚本
```

## 许可证

RelayDrop 是自由软件，以
[GNU 通用公共许可证 v3.0](LICENSE) 发布。

## 为什么做 RelayDrop？

RelayDrop 的起点是一个很简单的问题：传文件不该这么麻烦。

我想要一个轻量、快速的工具，不用为了发个文件一直挂着 QQ、微信这种重量级聊天软件。

我很喜欢 LocalSend（https://localsend.org/）的简洁和速度，但它只能在局域网里用，设备不在同一个网络时就不行了。

我正好有一台闲置服务器，一个具体的需求，和一个想法。

找了一圈，没找到完全符合我想要的方案，于是决定自己做一个。

RelayDrop 就是这样诞生的个人项目。它为了解决我自己的问题，探索一种我觉得有意思的做法，也希望能帮到有同样需求的人。

我没想做一个给所有人用的产品，只是想做一个按我想要的方式工作的东西。
