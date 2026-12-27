# RelayDrop 安全审查报告（T12）

> 审查日期：2026-12-25。基线：`main` @ `df80dcc`（含 T07/T09/T10/T11
> 与协议 1.1；**T08 Android 适配未合并，不在审查范围内**，相关风险
> 单独标注为 R-01）。方法：通读服务端 / CLI / Flutter 客户端 /
> Dart 包 / 部署文件源码 + 脚本化 e2e 实跑（`tests/e2e/`，
> 129 PASS / 0 FAIL / 2 SKIP，SKIP 为 F-02 已知缺口）+
> 依赖清单与漏洞扫描。本任务只加测试与报告，未改业务代码；
> 每个发现给出复现、影响、修复建议与建议归属。

## 结论摘要

**未发现高危问题。** 核心安全面（密码/token 哈希存储、跨账号与
角色越权一律 404、文件名清洗与存储路径隔离、配额预留、分块与
整文件哈希校验、幂等键、绑定限流、WebSocket 鉴权与慢消费者、
日志/错误不泄漏凭证）实现与协议一致，并有 e2e 用例逐项实证。

发现按严重程度：中 2 项、低 6 项、提示 3 项，另有范围外风险
1 项。最值得先修的是绑定接口的 Argon2 并发放大（F-01，
2 核 2G 目标机上可被未认证请求打满 CPU/内存）与过期强制的
滞后（F-02，保留期承诺最多滞后 1 小时且无法 e2e 验证）。

| 编号 | 严重程度 | 标题 | 建议归属 |
|---|---|---|---|
| F-01 | 中 | 绑定接口无并发上限，Argon2 可被未认证并行请求放大 | T02（auth/httpapi） |
| F-02 | 中 | 过期靠每小时清理、无惰性拦截、保留期粒度为天 | T03（transfers）+ 装配层 |
| F-03 | 低 | Linux token 降级存储：删除可能残留钥匙串旧值等 | T09（Linux 平台）/ T07 |
| F-04 | 低 | Go 依赖与基础镜像明显落后（无可达已知漏洞） | 协调者 + T11（部署） |
| F-05 | 低 | 除绑定外无限流、请求体无空闲超时、慢上传占传输锁 | T02/T03（httpapi/transfers） |
| F-06 | 低 | 文件权限依赖 umask：暂存组可读、DB 可能世界可读 | T03（storage/store）/ T06（CLI） |
| F-07 | 低 | 配额是逻辑预留，无全局磁盘配额/余量检查 | T03 + T11（文档） |
| F-08 | 低 | CLI 服务器地址保留 userinfo、裸主机默认明文 HTTP | T06（CLI） |
| F-09 | 提示 | device_token 无过期、单账号设备数无上限 | T02 / 协议评审 |
| F-10 | 提示 | 设备名/附言含控制字符可注入 CLI 终端输出 | T02/T06 |
| F-11 | 提示 | 配置关系未校验（限额互相矛盾、整数溢出理论面） | 装配层 / T03 |
| R-01 | 范围外 | Android token 仍走文件存储（T08 未合并） | T08，发布前必须关闭 |

---

## 发现详情

### F-01（中，已修复）绑定接口无并发上限，Argon2 可被未认证并行请求放大

> 修复状态（2026-12-25）：已按修复建议实现——密码校验并发信号量
> （`RELAYDROP_BIND_MAX_CONCURRENT` 默认 2）、单 IP/全局尝试速率
> 限流（尝试即计数）、X-Forwarded-For 取最右侧 IP。24 路并行
> 用例验证同时校验数不超过上限、超出快速 429。

- **位置**：`server/internal/devices/devices.go` `Bind`；
  `server/internal/auth/ratelimit.go`；`server/internal/auth/password.go`
  （Argon2id 参数 64 MiB / t=3 / p=2）。
- **问题**：限流器按「IP + 用户名」计**失败次数**，且在校验前
  `Check`、校验失败后才 `RecordFailure`。因此：
  1. 并行发出的尝试在记录失败前全部通过检查，限流对并发无效；
  2. 换用户名即可绕开单 key 上限（不存在的用户走 dummy 哈希，
     成本相同）；
  3. 没有全局/单 IP 速率限制，也没有「同时进行的密码校验数」
     上限。每个校验占用 64 MiB 内存与 2 线程 CPU 数百毫秒，
     未认证攻击者可线性放大服务端 CPU/内存占用。目标部署是
     2 核 2G 小服务器（AGENT.md §1），几十路并行即可打满。
- **复现**（本机 1.5 CPU 实测，临时实例）：单次错误绑定
  401 耗时 0.26s；12 路并行、不同用户名的错误绑定全部进入
  Argon2 校验，墙钟 12.3s（CPU 饱和）；24 路为 21.1s。
  内存工作集按参数为并发数 × 64 MiB（理论值，未实测 RSS）。
  顺序失败限流本身有效（e2e 已验证 10 次失败后 429）。
- **影响**：未认证远程 DoS（CPU/内存），合法绑定与文件传输
  被拖慢或 OOM。需服务端端口可达攻击者；走 Tailscale/内网
  部署时暴露面小，公网 + Caddy 部署时真实存在。
- **修复建议**：给密码校验加信号量（如同时最多 2–4 个，
  超出快速 429）；限流改为「尝试即计数」并增加单 IP 与全局
  令牌桶；`RELAYDROP_TRUST_PROXY` 开启时确保直连端口不可达
  （否则伪造 `X-Forwarded-For` 绕过 IP 维度，文档已警告）。
- **归属**：T02（auth/devices/httpapi）。

### F-02（中，已修复）过期靠每小时清理、无惰性拦截、保留期粒度为天

> 修复状态（2026-12-25）：已实现惰性过期检查（事务条件更新、
> 只有赢家删暂存/推事件）、启动首轮清理、时长配置
> （`RELAYDROP_RETENTION`/`RELAYDROP_CLEANUP_INTERVAL`/
> `RELAYDROP_UPLOAD_TIMEOUT`）、孤儿年龄门槛回收。e2e expiry
> 两项已改真断言，`--strict-expiry` 131 PASS / 0 FAIL / 0 SKIP。

- **位置**：`server/cmd/relaydrop-server/main.go`（清理间隔
  硬编码 1 小时、`RELAYDROP_RETENTION_DAYS` 整数天、
  `RELAYDROP_UPLOAD_TIMEOUT_HOURS` 整数小时）；
  `server/internal/transfers/cleanup.go` `RunCleanupLoop`
  （首轮在 ticker 首次触发时，启动不先跑）；
  `service.go` 状态转换不查 `expires_at`。
- **问题**：
  1. ready/accepted 到期后，最多再等 1 小时清理才转 expired
     并删文件；服务端停机期间到期的，重启后还要再等 1 小时。
     在此窗口内接收方 accept/download/ack 仍成功——
     「保留 7 天后删除」的承诺实际是「7 天 + 最多 1 小时
     + 停机时长」。uploading 超时同理可继续上传/complete。
  2. 保留期/上传超时最小粒度天/小时、清理间隔不可配置，
     过期路径无法做真机 e2e（只能靠假时钟单测，
     `TestCleanupExpiryAndOrphans` 已覆盖清理逻辑本身）。
- **复现**：e2e `expiry` 一节——把一笔 ready 传输的
  `expires_at` 改到过去，2 秒后状态仍为 ready 且 accept
  返回 200（记为 SKIP，`--strict-expiry` 可转 FAIL）。
- **影响**：数据保留期被静默延长；对「文件只在服务器放
  N 天」的隐私预期是实质偏差。协议 §7.2 要求客户端按已过期
  展示，但服务端是权威方，不应只靠客户端自觉。
- **修复建议**：状态转换（accept/download/complete/upload）
  前做惰性过期检查（到期即转 expired/cancelled 并删暂存）；
  启动时先跑一轮清理；保留期/清理间隔支持 duration 配置
  （如 `RELAYDROP_RETENTION=168h`、`RELAYDROP_CLEANUP_INTERVAL`），
  顺带让 e2e 能真跑过期。协议层面无需变更。
- **归属**：T03（transfers）+ 服务端装配层；配置项文档归 T11。

### F-03（低）Linux token 降级存储的残留与窗口

> 修复状态（2026-12-27，Issue #19）：问题 1 已修复——
> `delete()` 与 `write()` 降级路径一致，强制尝试清理
> Secret Service 与降级存储两处（不受本进程已判定不可用、
> 也不受强制文件后端开关影响）；清理失败时在降级存储留
> 待清理标记，标记存在期间 `read()` 只认降级存储并重试
> 清理，旧 token 不再复活。回归测试覆盖「已判定不可用后
> 恢复时删除」「删除时不可用→恢复后不复活」「强制文件
> 后端时删除仍清理」。问题 2、3 未在本项范围内，仍待处理。

- **位置**：`client/lib/platform/linux/linux_secure_storage.dart`；
  `client/lib/platform/local_files.dart` `FileSecureStorage`。
- **问题**：
  1. `delete()` 在本进程已判定 Secret Service 不可用
     （`_secretUsable == false`）时直接跳过钥匙串清理、只删
     文件副本。钥匙串里若有旧 token，下次启动钥匙串恢复后
     `read()` 会读回旧值——「清除会话/解绑后本地凭证复活」。
     `write()` 的降级路径已用 `force: true` 清钥匙串，
     `delete()` 没有，属不一致遗漏。
  2. `backendLabel` 在未探测时乐观显示「系统钥匙串
     （Secret Service）」，实际可能已降级文件，设置页会误导
     用户对凭证存放位置的判断。
  3. `FileSecureStorage._persist()` 先以默认权限写临时文件
     （`secure_storage.json.tmp`，固定名）、写完才 `chmod 600`。
     目录 0700 时窗口影响有限，但目录 chmod 是尽力而为
     （失败静默），且固定临时名在共享目录场景有符号链接
     跟随面（应用私有目录内风险低）。
- **复现**：代码路径审查；现有单测覆盖了「secret-tool 不存在
  时降级」与「强制文件后端」，未覆盖「钥匙串先有值、删除时
  不可用、恢复后读回」序列。
- **影响**：解绑/清会话后旧 token 可能在本地复活（服务端
  已吊销的 token 本身无用；但「只清本地不清服务端」场景下
  会话被恢复，共用机器上有隐私影响）。降级文件本身
  0600 + 目录 0700、同用户进程可读，是已明示的取舍，不算缺陷。
- **修复建议**：`delete()` 对钥匙串清理同样 `force: true`
  并在失败时记录待清理标记；`backendLabel` 未探测时显示
  「未探测/自动」或先做一次无副作用探测；临时文件改随机名
  并在写入前设 0600（或先 chmod 空文件再写内容）。
- **归属**：T09（Linux 平台）；`FileSecureStorage` 本体归 T07。

### F-04（低）Go 依赖与基础镜像明显落后（无可达已知漏洞）

- **位置**：`server/go.mod`；`deploy/Dockerfile`。
- **现状**（2026-12-25 实测）：
  - `go list -m -u all`：直接依赖 `golang.org/x/crypto`
    v0.31.0（最新 v0.62.0）、`golang.org/x/term` v0.27.0
    （v0.49.0）、`modernc.org/sqlite` v1.34.5（v1.64.0）
    均落后多个大版本；传递依赖同理。
  - `govulncheck ./...`（x/vuln v1.11.0）：**代码可达漏洞
    0 个**、导入包漏洞 0 个；模块层面有 21 个已知漏洞
    （GO-2025-3487 等）但均不在调用路径上。
  - Dockerfile 基础镜像 `golang:1.23-alpine` 与
    `alpine:3.20` 均已过支持期；`go.mod` 声明 go 1.23。
  - Dart 侧健康：`flutter pub outdated`（client）直接依赖
    仅 `path_provider` 2.1.6 → 2.1.7 一个补丁级落后，
    另有 10 个传递依赖可升级，无大版本落后。
- **影响**：当前无可利用面，但 SQLite/加密库长期不更新会
  累积风险，且旧工具链拿不到标准库安全修复。
- **修复建议**：排期升级 Go 工具链与直接依赖（注意
  modernc.org/sqlite 大版本升级需回归测试）；CI 加
  `govulncheck`；基础镜像升到受支持版本并考虑 digest 锁定。
- **归属**：协调者（依赖升级）+ T11（Dockerfile）。

### F-05（低）除绑定外无限流、请求体无空闲超时、慢上传占传输锁

- **位置**：`server/cmd/relaydrop-server/main.go`（
  `ReadHeaderTimeout` 10s、`IdleTimeout` 120s，故意不设
  `ReadTimeout`/`WriteTimeout`）；`transfers/service.go`
  `UploadChunk` 全程持 per-transfer 锁；
  `storage.WriteChunk` 流式拷贝无截止时间。
- **问题**：已认证接口与未认证的 token 校验（每请求查库）
  都没有速率限制；分块上传/下载连接可无限慢速拖住
  （slowloris 式），且慢上传期间同传输的 cancel/complete/
  状态转换被锁阻塞。WebSocket 侧已有连接数上限与写超时，
  不在此列。
- **影响**：自托管单用户场景影响有限；端口公网可达时，
  未认证请求可刷 DB 查询，已认证的失控客户端可占连接与锁。
- **修复建议**：给分块上传/下载加「空闲无进展」截止
  （按字节进度续期，而非总时长）；per-transfer 锁只罩
  状态校验与位图更新、文件拷贝移出临界区（或分段锁）；
  认证失败（401）做轻量 IP 限流。
- **归属**：T02/T03。

### F-06（低）文件权限依赖 umask

- **位置**：`storage/storage.go`（暂存目录 0750、文件 0640，
  且 `MkdirAll` 不收紧已存在目录）；`store/auth_store.go`
  （数据目录 0700 同样只对新建生效；SQLite 文件本身权限
  由 umask 决定）；`cmd/relaydrop-cli/main.go` 下载落盘后
  显式 `chmod 0644`。
- **现状**：e2e 环境 umask 0007 下 DB 文件为 0640、暂存
  文件不对其他用户可读；但 Docker 镜像默认 umask 0022 下
  `/data` 卷内 DB/WAL 文件将是 0644（卷目录本身默认 0755），
  同机其他用户/容器可读数据库（内含密码哈希、token 哈希、
  文件名、附言）。systemd 部署有 `StateDirectoryMode=0700`
  兜底，Docker 部署没有等价收紧。CLI 下载文件无条件 0644，
  忽略用户 umask 的更严设置。
- **修复建议**：服务端启动时显式收紧数据/暂存目录权限
  （或检测过宽时告警）；暂存与 DB 文件按 0600 创建
  （进程 umask 设 0077 或创建后 chmod）；Dockerfile 建
  `/data` 时 `chmod 700`；CLI 去掉显式 0644、尊重 umask。
- **归属**：T03（storage/store）+ T11（Dockerfile）+ T06（CLI）。

### F-07（低）配额是逻辑预留，无全局磁盘配额/余量检查

- **位置**：`store/transfers_store.go` `CreateTransfer`
  （按账号未完成传输 `total_size` 之和校验）；
  `storage.Create` 稀疏预建文件。
- **问题**：配额按账号计、无全局上限，多账号配额之和可远超
  磁盘；稀疏文件意味着创建时不占真实空间，磁盘写满在上传
  中途才以 503 暴露，且写满会影响宿主机其他服务。
  分块写入先落临时文件再拷贝，瞬时占用约 2 倍块大小。
- **影响**：单用户自托管主要是「配额配得比磁盘大」的自伤面；
  文档应提示配额与磁盘容量的关系。
- **修复建议**：可选全局配额或创建时检查文件系统余量
  （statfs）；部署文档写明配额之和应小于数据卷容量。
- **归属**：T03 + T11（文档）。

### F-08（低）CLI 服务器地址处理弱于 App

- **位置**：`server/internal/client/client.go`
  `NormalizeServerURL`；`cmd/relaydrop-cli/main.go` `cmdBind`。
- **问题**：
  1. URL 中的 userinfo（`https://user:pass@host`）被保留，
     并随服务器地址存入 `config.json`、出现在警告与
     `status` 输出中；App 侧已明确拒绝带账号密码的地址。
  2. 裸主机名默认补 `http://`（App 默认 `https://`）；
     非本机明文 HTTP 绑定只打 stderr 警告、不要求确认，
     脚本场景下警告易被忽略，密码与 token 明文上路。
- **修复建议**：拒绝带 userinfo 的地址；裸主机默认 https，
  或明文非本机时要求 `--allow-insecure-http` 显式确认。
- **归属**：T06（CLI）。

### F-09（提示）device_token 无过期、单账号设备数无上限

- token 为 32 字节随机、服务端只存 SHA-256、解绑即吊销，
  设计本身没问题；但 token 永不过期、无轮换，绑定次数
  （设备行数）无上限。凭证泄漏后的窗口靠用户手动解绑。
  建议：设备数软上限（如 32）+ 设置页展示 last_seen 引导
  清理旧设备；token 过期/轮换走协议评审，不必急于第一版。
- **归属**：T02 / 协议评审。

### F-10（提示）设备名/附言控制字符可注入 CLI 终端输出

- 设备名只校验长度（1–64 字符），message 只校验长度，
  均可含 ESC 等控制字符；CLI `devices`/`inbox` 用
  tabwriter 原样打印，恶意（或被攻陷的）同账号设备可
  向其他设备用户的终端注入转义序列/伪造行。文件名已在
  服务端清洗控制字符，不在此列；App 图形界面不受影响。
- 修复建议：绑定时拒绝设备名中的控制字符；CLI 打印
  设备名/附言前做控制字符转义。
- **归属**：T02（校验）/ T06（打印）。

### F-11（提示）配置关系未校验

- 环境变量只校验为正整数，不校验关系：如
  `MIN_CHUNK_SIZE > MAX_CHUNK_SIZE`、配额小于单文件上限、
  保留天数极大导致 `time.Duration` 溢出等，属管理员自伤面，
  但启动时快速失败比运行时行为怪异更好。传输创建的
  `total_size` 累加在极端限额配置下理论可溢出 int64，
  正常配置（文件数 ≤100、单文件 ≤2 GiB）不可达。
- 修复建议：`loadConfig` 增加关系校验；`total` 累加用
  带溢出检查的加法并先查单文件上限。
- **归属**：服务端装配层 / T03。

### R-01（范围外风险）Android token 仍走文件存储

- T08 未合并：当前树的 Android 构建使用
  `FileSecureStorage`（应用私有目录 0600 文件），token
  不进 Android Keystore。应用私有目录本身有系统隔离，
  风险低于桌面降级文件，但与协议 §1.2「必须存平台安全
  存储」的要求仍有差距。**面向真实用户发布 Android 版前，
  T08 必须关闭此项**；本报告不对其余 Android 面（SAF、
  分享 Intent、通知）做结论。
- **归属**：T08。

---

## 审查清单逐项结论

「查过且无问题」明确写出，避免假阴性。证据列中 e2e 指
`tests/e2e/run_e2e.py` 对应分节实跑通过。

| 清单项 | 结论 | 证据 |
|---|---|---|
| 密码存储 | ✅ Argon2id（64 MiB/t=3/p=2、16B 盐、PHC 串），常量时间比较；用户不存在走 dummy 哈希抹平时序；密码不落盘、不进日志 | 代码审查 + e2e storage/auth |
| token 存储（服务端） | ✅ 32B 密码学随机、只存 SHA-256、解绑置空哈希立即失效 | e2e storage/unbind |
| token 存储（CLI） | ✅ 独立 token 文件 0600、目录 0700、原子写、config.json 不含 token | e2e setup |
| token 存储（Linux App） | ⚠️ 优先 Secret Service（secret-tool，值走 stdin 不进 argv），降级 0600 文件；删除残留等见 F-03 | 代码审查 |
| token 存储（Android） | ⚠️ 范围外，见 R-01 | — |
| 客户端不存密码 | ✅ App/CLI 均只在绑定请求中使用，绑定页用后清空输入框 | 代码审查 |
| 日志敏感信息 | ✅ 服务端日志只有地址/路径/ID/错误，无 token/密码/文件内容；e2e 实扫日志与 DB 无明文 | grep 全量 + e2e storage/logs |
| 错误信息泄漏 | ✅ 统一错误信封、内部错误对外只给 `internal_error`、跨账号与不存在同为 404、绑定不区分用户不存在/密码错误 | e2e authz/auth/protocol |
| 限流 | ⚠️ 绑定顺序失败限流有效（10 次/15 分钟/IP+用户名，429+Retry-After）；并发与全局面见 F-01/F-05 | e2e auth + 并行探针 |
| 文件权限 | ⚠️ 见 F-06（依赖 umask） | e2e setup/main/storage |
| 路径穿越 | ✅ 展示名清洗（basename/控制字符/255 字节）、存储 key 为服务端 UUID 且有形态校验、接收方落盘再清洗一遍 | e2e filenames |
| 越权（跨账号/第三方/角色） | ✅ 全部 404 且不改变状态 | e2e cross-account |
| 配额与上限 | ✅ 创建时全额预留、事务内校验、按账号计、终态释放；全局磁盘面见 F-07 | e2e limits/quota |
| 分块/整文件哈希 | ✅ 块哈希+长度校验、坏块不记位图、complete 整文件校验带 details | e2e chunk-errors |
| 幂等与终态重复操作 | ✅ ack/reject/cancel/accept/complete 按协议幂等表；Idempotency-Key 重放/跨设备/终态语义正确 | e2e main/idempotency |
| SQL 注入 | ✅ 全部参数化查询；唯一拼接是 `PRAGMA table_info` 的内部常量表名 | 代码审查 |
| 请求体大小 | ✅ bind JSON 64 KiB、create JSON 1 MiB 上限；分块按声明长度多读 1 字节检测超长 | 代码审查 |
| WebSocket 鉴权 | ✅ 只认 `Authorization` 头、query token 拒绝、非升级 400；不校验 Origin 因无 Cookie 鉴权（无 CSWSH） | e2e websocket-auth |
| WebSocket 慢消费者 | ✅ 每连接 64 帧有界缓冲、满即 close 1013、写超时 10s、发布不阻塞；连接上限全局 256/账号 64/设备 4，超限升级前 429；客户端消息 64 KiB 上限、强制掩码、RSV 拒绝 | 代码审查 + e2e ws（二进制帧 1003、ping/pong、事件定向） |
| WebSocket 事件定向 | ✅ 传输事件只发收发设备、设备事件只发同账号其他设备，载荷只含 ID 与状态 | 代码审查 + e2e offline |
| TLS/明文连接 | ✅ 无跳过证书校验的代码；App 非本机明文 HTTP 弹警告确认、裸地址默认 https；CLI 面见 F-08；服务端只讲 HTTP、靠 Caddy/Tailscale，文档已明示勿裸奔公网 | 代码审查 |
| 部署加固 | ✅ Docker 非 root、只读根文件系统、cap_drop ALL、no-new-privileges、默认只绑回环；systemd 专用用户 + StateDirectory 0700 + 沙箱选项；`TRUST_PROXY` 默认关且文档警告 | 代码审查（权限细节见 F-06） |
| 依赖清单与已知漏洞 | ⚠️ 见下节与 F-04 | go list / govulncheck / pub outdated |
| 随机数与 ID | ✅ token/UUID/storage_key 均 `crypto/rand`，UUIDv4 形态正确 | 代码审查 |
| 并发状态机 | ✅ per-transfer 锁 + DB 原子 Transition 乐观并发；配额在事务内预留 | 代码审查 + 既有单测 |

## 依赖清单（2026-12-25 实测）

### Go（`server/go.mod`，go 1.23）

直接依赖：

| 模块 | 当前 | 最新 | 备注 |
|---|---|---|---|
| golang.org/x/crypto | v0.31.0 | v0.62.0 | Argon2id |
| golang.org/x/term | v0.27.0 | v0.49.0 | 终端读密码 |
| modernc.org/sqlite | v1.34.5 | v1.64.0 | 纯 Go SQLite |

`go list -m all` 含主模块共 26 个模块（传递依赖如
modernc.org/libc v1.55.3、golang.org/x/sys v0.28.0），
`go list -m -u all` 显示绝大多数有新版。
`govulncheck ./...`：**可达漏洞 0、导入包漏洞 0**；
模块层已知漏洞 21 个，均不在调用路径。结论见 F-04。

### Dart / Flutter

直接依赖（client + packages）：`material_ui`、`flutter_riverpod`、
`path_provider`、`http`、`dbus`、`crypto` 及本地 path 包。
`flutter pub outdated`（client，含锁文件）：直接依赖仅
`path_provider` 2.1.6 → 2.1.7 补丁级落后；传递依赖 10 个
可升级（jni、path_provider_* 等），无大版本落后、无已知
漏洞提示。packages 各包无独立锁文件，以 client 锁为准。

## e2e 覆盖与结果

`./tests/e2e/run.sh` 一键运行（约 11 秒）：现编译服务端与
CLI、小限额配置起服、建号、CLI 绑设备，覆盖主流程
（互发哈希、离线暂存、拒收、取消、解绑失效）、安全用例
（跨账号/角色越权、恶意文件名、超配额/超上限、分块哈希
错误、重复 ack、终态重复操作、Idempotency-Key 重放、
绑定限流、WebSocket 鉴权）与落盘/日志检查。
结果：**129 PASS / 0 FAIL / 2 SKIP**；2 个 SKIP 均为
F-02 过期转换不可观察（`--strict-expiry` 可转 FAIL）。
用例明细与运行方式见 `tests/e2e/README.md`。

未覆盖（靠代码审查或既有单测）：慢消费者断开（需灌满
64 帧缓冲，notify 包单测覆盖）、清理任务过期转换
（假时钟单测覆盖）、Android 面（T08 未合并）、
真实 HTTPS/Caddy 部署、断点续传跨进程重启
（core_transfer 单测覆盖）。

## 残余风险与前提

- **无端到端加密**（第一版既定非目标）：服务端能看到文件
  明文与元数据（文件名、附言、设备名）。自托管信任模型下
  可接受；若服务端与账号不完全可信，需 L03 立项。
- **传输安全依赖部署**：服务端只讲明文 HTTP，必须经
  Caddy HTTPS、Tailscale 或可信内网访问；明文端口暴露
  公网等于 token 与文件裸奔（部署文档已警告）。
- **单机内存限流**：绑定限流与 WS 连接计数均为进程内状态，
  多实例部署时失效（当前单二进制定位下可接受）。
- 本报告结论基于基线 commit 的静态审查 + 本地 e2e；
  未做模糊测试、未做真实公网暴露面扫描、未审 T08。
