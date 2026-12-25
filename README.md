# RelayDrop

自托管的多端文件传输软件：给设备发快递，服务器是驿站。
绑定同一账号的设备互相可见，文件暂存在你自己的服务器上，
对方上线后在收件箱里手动接收或拒收，送达后服务器自动清理。

不是局域网直传（LocalSend），不是文件夹同步（Syncthing），
不是链接分享（Pingvin Share）——是 SFTP 中转流程的优雅版：
文件有明确收件设备、有收件箱与接受/拒收、每台设备独立凭证可单独吊销。

## 当前状态

原型阶段（Wave 0 完成：协议契约与仓库骨架）。
服务端与客户端业务代码尚未实现，按 `prompts/` 的任务拆分推进中。
首发平台：Android、Linux；服务端为 Go 单二进制，目标部署在
普通 Linux 服务器 / NAS / Docker（2 核 2G 绰绰有余）。

## 仓库布局

```
relaydrop/
├── AGENT.md            # 总规划与多 agent 协作手册（唯一共同依据）
├── docs/
│   └── protocol.md     # 协议契约：接口、状态机、错误码（实现照此写）
├── server/             # Go module：服务端 + CLI
│   ├── cmd/relaydrop-server/
│   ├── cmd/relaydrop-cli/
│   └── internal/       # auth / devices / transfers / storage /
│                       # notify / httpapi / store / client
├── client/             # Flutter App（组装层，工程由 T04 初始化）
├── packages/           # Dart 包（path 依赖）
│   ├── core_protocol/  # API 模型与客户端、错误码
│   ├── core_domain/    # 纯业务：实体、用例、仓储接口
│   ├── core_transfer/  # 分块上传/下载引擎、续传、哈希、队列
│   ├── design_system/  # 设计令牌与通用组件
│   └── platform_api/   # 平台能力接口（只定义，不实现）
├── deploy/             # Docker Compose / Caddy 示例（T11 完成）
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
[`docs/deploy.md`](docs/deploy.md)，出问题查 [`docs/faq.md`](docs/faq.md)。

**Docker Compose**（数据存在卷里，删容器不丢）：

```bash
docker compose -f deploy/docker-compose.yml up -d --build
docker compose -f deploy/docker-compose.yml run --rm relaydrop user add lin
curl http://127.0.0.1:8080/api/v1/server-info   # 有 JSON 返回即部署成功
```

**单二进制 + systemd**：`cd server && go build -o relaydrop-server ./cmd/relaydrop-server`，
把二进制装到 `/usr/local/bin/`、`deploy/relaydrop.service` 装到
`/etc/systemd/system/`，建专用用户后 `systemctl enable --now relaydrop`，
再 `relaydrop-server user add <账号>` 建号（细节见部署文档）。

服务端只讲明文 HTTP，加密靠部署方式：有域名用 Caddy 反代自动证书
（示例 `deploy/Caddyfile.example`）；没域名走 Tailscale
（客户端填 `http://100.x.y.z:8080`，流量在隧道内加密）或可信局域网；
自签证书因客户端尚不支持指纹固定暂时走不通。**明文端口不要直接
暴露在公网上。** 配置（监听地址、配额、保留天数等）全走环境变量，
表格见部署文档「配置项」。

## 本地验证（骨架阶段）

```bash
cd server
go vet ./...
go build ./...
go test ./...
```

需要 Go 1.23 或更高版本。Flutter 客户端工程由 T04 初始化，
在此之前 `client/` 与 `packages/` 只有 pubspec 占位与目录说明。
