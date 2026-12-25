# RelayDrop — 总规划与多 Agent 协作手册

> 工作名 RelayDrop（暂定，可改名；改名只影响文案与包名，不影响协议）。
> 本文件是所有参与 agent 的**唯一共同依据**。每个 agent 开工前必须通读本文件，
> 然后只执行自己领到的那一份任务提示词（见 `prompts/` 目录）。
> 任务提示词与本文件冲突时，以本文件为准，并向协调者报告冲突。

---

## 1. 产品定义

自托管的多端文件传输软件。用户自己提供服务器或 NAS，客户端填写服务器地址、
账号、密码完成**设备绑定**；绑定同一账号的设备互相可见；向目标设备发送文件时
不要求对方在线，文件暂存在服务器上，对方上线后在收件箱里**手动接收或拒收**，
接收完成（客户端校验哈希并确认）或拒收/过期后，服务器删除暂存文件。

一句话模型：**给设备发快递，服务器是驿站。** 不是局域网直传（LocalSend），
不是文件夹同步（Syncthing），不是链接分享（Pingvin Share）。

动机来自作者现有的土办法：服务器上开 SFTP，手机把文件传上去，
再到电脑文件管理器里取。SFTP 能用，但它只是一个共享文件夹——
没有收件设备概念、没有通知、文件堆在目录里要手动清理、
凭证等于整个文件系统的访问权。RelayDrop 就是这套流程的优雅版：
文件有明确收件设备、有收件箱与接受/拒收、送达自动清理、
每台设备独立凭证可单独吊销。收发流程对标 LocalSend：
选文件、点设备、对方确认接收，就这么几步；
同时保留 SFTP 的优点——桌面端要和文件管理器融为一体
（拖拽发送、接收目录明确），而不是逼用户进 App 里翻找文件。

### 目标用户与首发平台

- 首要用户是作者本人：Android 手机 + Linux 桌面（CachyOS / Wayland）+ 一台
  2 核 2G 的 Ubuntu 服务器。架构必须在这套环境上跑得舒服。
- 首发平台：Android、Linux。Windows / macOS / iOS 在架构上预留，第二批做。
- 服务器部署目标：普通 Linux 服务器、NAS、Docker。单二进制或单容器，
  资源占用小（2 核 2G 绰绰有余），不依赖外部云服务。

### 非目标（第一版明确不做）

- 不做局域网直传 / P2P 打洞（第二版再考虑同局域网加速）。
- 不做端到端加密（架构预留字段，第一版靠 HTTPS + 自托管信任）。
- 不做公开注册、多用户社交、好友系统（数据模型预留 user_id，注册默认关闭）。
- 不做文件预览、在线编辑、网盘式目录浏览。
- 不做 iOS / Windows / macOS 客户端（只保证接口层不堵死）。

---

## 2. 总体架构

```
┌─────────────┐   ┌─────────────┐   ┌─────────────┐
│ Android App │   │  Linux App  │   │     CLI     │
└──────┬──────┘   └──────┬──────┘   └──────┬──────┘
       │  HTTPS (REST + 分块上传/Range 下载)  │
       │  WebSocket（在线状态与新文件推送，第二批）│
┌──────▼────────────────────────────────────▼──────┐
│              RelayDrop Server (Go 单二进制)        │
│  auth │ devices │ transfers │ storage │ notify    │
│  SQLite（元数据）        本地磁盘（文件暂存）        │
└───────────────────────────────────────────────────┘
```

### 技术选型（已定，不要在任务中自行更换）

| 部分 | 选型 | 理由 |
|---|---|---|
| 服务端 | Go，标准库 `net/http` 为主，尽量少依赖 | 单二进制、交叉编译、资源占用小、适合 NAS |
| 服务端数据库 | SQLite（纯 Go 驱动，如 modernc.org/sqlite） | 免 CGO、单文件、备份简单 |
| 密码哈希 | Argon2id（golang.org/x/crypto） | 现代标准 |
| 客户端 | Flutter（Dart） | 一套 UI 覆盖 Android/Linux/后续桌面与 iOS |
| 客户端状态管理 | Riverpod | 轻量、可测试、无样板代码膨胀 |
| CLI | Go，与服务端同一 module 的第二个 cmd | 脚本化、服务器间传文件、协议验证工具 |
| 部署 | 单二进制 + systemd，或 Docker Compose；HTTPS 由 Caddy 等反代终止 | 作者暂无域名，需兼容内网/Tailscale/自签场景，见 §7 |

### 仓库布局（monorepo）

```
relaydrop/
├── AGENT.md                  # 本文件
├── README.md
├── docs/
│   └── protocol.md           # 协议契约（T01 产出，后续变更走评审）
├── server/                   # Go module
│   ├── cmd/relaydrop-server/
│   ├── cmd/relaydrop-cli/
│   └── internal/
│       ├── auth/             # 账号、密码、设备凭证
│       ├── devices/          # 设备表、绑定/解绑、心跳
│       ├── transfers/        # 传输状态机、收件箱
│       ├── storage/          # 文件暂存、配额、清理（接口 + 本地实现）
│       ├── notify/           # 推送抽象（接口 + WebSocket 实现）
│       ├── httpapi/          # 路由、中间件、错误格式
│       └── store/            # SQLite 访问层
├── client/                   # Flutter App（组装层）
│   └── lib/
│       ├── app/              # 路由、主题装配、依赖注入（composition root）
│       └── features/         # devices / send / inbox / settings 页面
├── packages/                 # Dart 包（path 依赖，不引入 melos）
│   ├── core_protocol/        # API 模型与客户端、错误码
│   ├── core_domain/          # 纯业务：实体、用例、仓储接口
│   ├── core_transfer/        # 分块上传/下载引擎、续传、哈希、队列
│   ├── design_system/        # 设计令牌与通用组件
│   └── platform_api/         # 平台能力接口（只定义，不实现）
├── deploy/
│   ├── docker-compose.yml
│   └── Caddyfile.example
└── prompts/                  # 每个 agent 的任务提示词
```

### 客户端分层与依赖规则（硬性）

依赖方向单向：`features → core_domain → 接口`；平台实现接口；
**核心层（core_*）禁止 import Flutter UI 与任何平台插件**。

- `core_protocol`：与 `docs/protocol.md` 一一对应的模型与 HTTP 客户端。
- `core_domain`：实体（Device、Transfer、TransferFile）、用例
  （BindDevice、SendFiles、AcceptTransfer…）、仓储接口。不含 IO 实现。
- `core_transfer`：传输引擎。输入是抽象文件源（见下），输出是进度流与结果。
  跑在独立 isolate 中；UI 只是订阅者，关页面不影响传输。
- `design_system`：颜色/字体/间距令牌 + 通用组件。全平台共享视觉语言；
  布局自适应（手机底部导航、桌面侧边栏）放在 features 层，
  **禁止在业务代码里写 `if (isAndroid)` 式分支**，差异走接口与布局层。
- `platform_api`：只定义接口——FilePicker、ShareIntent、Notifier、
  BackgroundKeeper、Tray、SecureStorage、DownloadSink、Autostart。
  Android/Linux 各自在 client 内提供实现并在 composition root 注入。

**文件抽象（最重要的一条）**：核心层永远不使用文件路径字符串。
文件源抽象为 `{ name, size, mime?, openRead() -> Stream<List<int>> }`，
落盘抽象为 DownloadSink。原因：Android SAF、iOS 文件选择器给的不是路径。

### 服务端分层（模块化单体，不是微服务）

- 模块间只通过接口调用：`storage.Storage`（本地磁盘实现，预留 S3）、
  `notify.Notifier`（WebSocket 实现，预留 UnifiedPush/FCM）。
- 所有文件 IO 必须流式，禁止把整个文件读进内存（服务器只有 2G 内存）。
- 配置走环境变量 + 配置文件二选一，默认值必须能零配置本地跑起来。

---

## 3. 协议契约（摘要，细节以 docs/protocol.md 为准）

### 认证与设备绑定

- 账号由服务端初始化时创建（CLI 命令或环境变量），**不开放公开注册**。
- 绑定：`POST /api/v1/auth/bind`，body 含 username、password、
  device{name, platform, app_version}。成功返回 `device_id` 与
  `device_token`（随机 32 字节，服务端只存哈希）。之后所有请求带
  `Authorization: Bearer <device_token>`。账号密码只在绑定时用一次，
  客户端不得保存密码；device_token 存平台安全存储。
- 解绑：`DELETE /api/v1/devices/me`（本机解绑）或
  `DELETE /api/v1/devices/{id}`（远程踢掉其他设备）。
  解绑 = 吊销凭证 + 设备标记 revoked（不物理删行）+
  取消所有涉及该设备的未完成传输并删除暂存文件。
- 设备列表：`GET /api/v1/devices`，只返回同一账号的设备，
  含 name、platform、online、last_seen_at。online 由心跳推导：
  `POST /api/v1/devices/me/heartbeat`，90 秒内有心跳视为在线。

### 传输状态机

```
uploading ──全部文件上传完成──▶ ready ──接收方接受──▶ accepted
   │                            │                        │
   │ 发送方取消/超时              │ 拒收/过期/取消           │ 下载完成+ack
   ▼                            ▼                        ▼
cancelled                    rejected/expired          completed
（任一终态都删除服务器暂存文件；accepted 状态下下载中断不删，等 ack 或过期）
```

- 创建：`POST /api/v1/transfers`，body 含 recipient_device_id、
  files[{name, size, sha256, mime?}]、可选 message（文本附言）。
  服务端校验配额与单文件上限，预留空间，返回 transfer_id 与每个 file_id。
- 上传：`PUT /api/v1/transfers/{tid}/files/{fid}/chunks/{index}`，
  分块大小由服务端在创建响应中给出（默认 4 MiB），每块带
  `X-Chunk-Sha256` 头，服务端校验后落盘，重复 PUT 同一块必须幂等。
  `GET .../files/{fid}` 返回已收到的块位图，供断点续传。
- 完成上传：`POST /api/v1/transfers/{tid}/complete`，服务端校验每个文件
  完整性（大小 + SHA-256），通过后状态转 ready。
- 收件箱：`GET /api/v1/inbox`（本设备为接收方且状态 ready/accepted）。
  发件记录：`GET /api/v1/transfers?role=sender`。
- 接受：`POST /api/v1/transfers/{tid}/accept` → accepted。
  下载：`GET /api/v1/transfers/{tid}/files/{fid}/content`，支持 Range。
  确认：`POST /api/v1/transfers/{tid}/ack`，客户端校验全部文件哈希后调用，
  服务端转 completed 并删文件。
  拒收：`POST /api/v1/transfers/{tid}/reject`（仅 ready 可拒）。
  取消：`POST /api/v1/transfers/{tid}/cancel`（发送方，uploading/ready 可取消）。
- 过期：ready/accepted 超过保留期（默认 7 天）自动 expired 并删文件；
  uploading 超过 24 小时未完成自动 cancelled。后台清理任务负责，
  同时回收孤儿文件（磁盘有、数据库无）。

### 通用约定

- 基础路径 `/api/v1`；`GET /api/v1/server-info` 返回协议版本、服务端版本、
  功能开关、限制（最大文件、配额、保留天数、分块大小），客户端据此协商降级。
- 错误格式统一：`{"error": {"code": "quota_exceeded", "message": "..."}}`，
  code 是稳定的机器可读字符串，客户端按 code 分支，不解析 message。
- 文件名必须清洗（防路径穿越、控制字符、超长），服务端生成存储路径，
  永不直接使用客户端提供的文件名拼路径。
- 所有 ID 为 UUIDv4 字符串；时间一律 UTC ISO-8601。
- 文本传输预留：transfer.type = `files | text`，text 时 message 即正文、
  无文件。第一版可只实现 files，但模型与表结构要留好（后续合并剪贴板同步）。

### 数据模型（SQLite）

- `users(id, username UNIQUE, password_hash, created_at)`
- `devices(id, user_id FK, name, platform, app_version, token_hash,
  last_seen_at, created_at, revoked_at NULL)`
- `transfers(id, sender_device_id, recipient_device_id, sender_name_snapshot,
  type, message, status, total_size, created_at, expires_at, finished_at NULL)`
- `transfer_files(id, transfer_id FK, name, size, sha256, mime,
  storage_key, received_chunks BLOB/JSON, created_at)`

---

## 4. 任务拆分与并行计划

每个任务 = 一份提示词文件（`prompts/Txx-*.md`）= 一个 agent 的工作量，
控制在“一个 PR 能装下”的规模。任务之间靠**文件所有权**隔离冲突：
每个任务只许修改自己名下的路径。

### Wave 0 — 契约先行（串行，阻塞其余全部）

| ID | 任务 | 产出 |
|---|---|---|
| T01 | 协议契约 + 仓库骨架 | docs/protocol.md、目录骨架、CI 占位、README |

### Wave 1 — 五路并行（依赖 T01）

| ID | 任务 | 所有权路径 |
|---|---|---|
| T02 | 服务端：账号、绑定/解绑、设备列表、心跳 | server/internal/auth, devices, store(相关表) |
| T03 | 服务端：传输状态机、分块上传、下载、配额、清理 | server/internal/transfers, storage |
| T04 | Flutter：App 骨架、设计系统、自适应导航、假数据页面 | client/, packages/design_system |
| T05 | Dart：core_protocol + core_transfer 引擎与单元测试 | packages/core_protocol, core_transfer, core_domain |
| T06 | CLI 客户端：bind/devices/send/inbox/accept/reject | server/cmd/relaydrop-cli, server/internal/client |

### Wave 2 — 集成与平台（依赖 Wave 1 对应任务）

| ID | 任务 | 依赖 |
|---|---|---|
| T07 | 客户端接真 API：绑定、设备列表、发送、收件箱全流程 | T02 T03 T04 T05 |
| T08 | Android 平台适配：分享 Intent、SAF、通知、前台保活 | T04 T07 |
| T09 | Linux 平台适配：托盘、拖拽、通知、开机自启、打包 | T04 T07 |
| T10 | 在线推送：WebSocket 事件通道 + 客户端订阅 | T02 T03 T07 |
| T11 | 部署与文档：Docker Compose、Caddy 示例、备份说明、用户文档 | T02 T03 |
| T12 | 端到端测试与安全审查：脚本化 e2e、越权/穿越/配额用例 | Wave 1 全部 |

### Backlog（暂不派发，只留方向）

- L01 Windows / macOS 适配（托盘、右键菜单、分享扩展、签名打包）
- L02 iOS 适配（分享扩展、后台 URLSession、APNs）
- L03 端到端加密（设备密钥对、文件密钥封装、元数据加密）
- L04 同局域网直传加速（服务器只做信令，失败回退暂存）
- L05 文本/剪贴板传输（合并作者现有剪贴板同步服务）
- L06 多用户与联系人（邀请制注册、跨账号发送、防滥用）

---

## 5. 多 Agent 协作规则

1. **一个任务一个分支**：`feat/T02-server-auth-devices` 式命名；
   有条件时用独立 worktree。禁止直接提交 main。
2. **只改自己名下的路径**。需要改别人的路径或协议时，停下来在交付报告里
   说明，由协调者决定，不要顺手改。
3. **协议变更走 T01 的地盘**：`docs/protocol.md` 的任何修改单独成 PR，
   说明影响哪些任务；其余任务以合并后的契约为准。
4. **每个任务的交付报告**（写在 PR 描述或任务回复里）必须包含：
   做了什么、改了哪些文件、如何验证（命令与结果）、遗留问题与建议。
5. **验收以可运行为准**：服务端任务交 `go test ./...` 通过；
   Dart 任务交 `dart analyze` + `dart test`（或 flutter 对应命令）通过；
   集成任务交可复现的手工验证步骤或脚本。
6. **不引入重型依赖**。新增第三方依赖要在交付报告里说明理由；
   能用标准库/现有依赖解决的不要加新的。
7. **安全底线**（所有任务适用）：密码只存 Argon2id 哈希；token 只存哈希；
   文件名清洗防穿越；所有接口校验“只能操作自己账号的设备与传输”；
   错误信息不泄露内部细节；日志不打印 token 与文件内容。
8. 协调者（主 agent 或作者）负责：派发顺序、合并、冲突裁决、
   Wave 之间的集成验证。Wave 1 全部合并后先跑一次 T12 的冒烟再开 Wave 2。

---

## 6. 里程碑

- **M1 协议通**（Wave 0+1）：CLI 能绑设备、发文件、另一端收件箱接受并下载，
  哈希一致，服务器文件被清理。
- **M2 能用**（Wave 2）：Android 与 Linux App 完成真实互传，
  含离线暂存、拒收、过期、断点续传；部署文档齐全。
- **M3 好用**（Backlog 选做）：推送通知、文本传输、更多平台。

## 7. 已知约束与风险

- 作者暂无域名：HTTPS 方案需兼容三种部署——有域名走 Caddy 自动证书；
  无域名走 Tailscale/内网 HTTP（客户端对非 localhost 的明文连接要显式警告）；
  自签证书 + 客户端指纹固定（pinning）作为后续选项，T11 文档要写清。
- Android 后台限制：无 FCM 时靠打开 App 拉取 + 前台服务保活传输；
  即时推送依赖 T10 + UnifiedPush，作为增强项不阻塞 M2。
- 服务器带宽与磁盘是瓶颈：配额、保留期、单文件上限必须可配置且有保守默认值。
- Flutter Linux 桌面：托盘在不同桌面环境支持不一（作者用 Umbriel/Noctalia），
  T09 要做能力探测与降级（无托盘时退化为普通窗口 + 通知）。
