# RelayDrop 端到端测试（T12）

脚本化 e2e + 安全用例，一键运行、逐项断言、输出汇总。
只依赖 Python 3 标准库与 Go 工具链，不引入新依赖。

## 运行

```bash
# 仓库根目录
./tests/e2e/run.sh
# 或
python3 tests/e2e/run_e2e.py
```

选项：

| 选项 | 作用 |
|---|---|
| `--keep`（或 `E2E_KEEP=1`） | 保留临时目录（服务端数据、日志、CLI 配置），便于排查 |
| `--fail-fast` | 首个 FAIL 即停（缺省收集全部结果再汇总） |
| `--strict-expiry` | 过期转换未观察到时记 FAIL 而非 SKIP（见下） |

环境变量 `GO` 可指定 go 可执行文件；缺省依次找
`~/workspace/tools/go/bin/go` 与 `PATH` 中的 `go`。

退出码：全部 PASS（允许 SKIP）为 0，任一 FAIL 为 1。

## 它做了什么

脚本在临时目录里现编译 `relaydrop-server` / `relaydrop-cli`，
以小限额配置起服务端（回环随机端口）：单文件 1 MiB、单次 2 MiB、
账号配额 3 MiB、单次最多 3 文件、分块 256 KiB、保留期 1 天。
建 `alice` / `bob` 两账号后，用 CLI 绑定 4 台设备
（alice×3、bob×1，后续再绑/解绑临时设备），分节验证：

- **主流程**：CLI 互发（含空文件、多分块）→ 收件箱 → accept 下载
  → SHA-256 校验 → ack → 服务端暂存清理；重复 ack 幂等；
  completed 后 reject/accept/cancel/complete/下载均 409。
- **离线暂存 / 拒收 / 取消**：接收方不操作时保持 ready；
  WebSocket 收到 `hello` 与 `transfer.ready`；心跳待处理数；
  CLI 拒收与重复拒收；发送方取消（CLI 无 cancel 子命令，走原始 API）。
- **分块异常**：块哈希错误 422 且不记位图、重复 PUT 幂等、
  未齐 complete 409 带 missing 明细、整文件哈希错误 422 带
  details 且保持 uploading、重传修复；Range 206/416、ETag、
  ack 前重复下载。
- **越权**：跨账号 GET/accept/reject/cancel/ack/complete/进度/
  下载/上传/解绑/建传输一律 404；同账号第三方 404；
  发送方/接收方角色不符 404；无权与不存在响应不可区分。
- **恶意文件名**：`../`、绝对路径、反斜杠穿越、控制字符、
  首尾点号/空白的清洗结果；空名、纯点名、超 255 字节（含多字节）
  返回 400；暂存目录外不落文件。
- **限额与配额**：单文件/总大小/文件数/发给自己；
  配额预留、按账号计、取消释放后可再创建。
- **Idempotency-Key**：同 key 重放返回同一传输（请求体不同也以
  已有为准）、不同设备同 key 独立、非法 key 400、终态后重放
  返回旧传输、不重复预留。
- **认证与协议**：无/伪造 token 401、密码错误与用户不存在
  不可区分、绑定失败 10 次后 429 + `Retry-After`、协议头
  426/400、405 + `Allow`、未知路径 404、畸形 JSON 400
  且错误体不泄漏内部细节。
- **WebSocket 鉴权**：无 token 401、query 传 token 401、
  非升级请求 400、应用层 ping/pong、二进制帧 close 1003。
- **过期**：断言 `expires_at = ready_at + 保留期`；到期转换
  见下「已知缺口」。
- **解绑**：本机解绑与远程解绑后 token 立即 401、未完成传输
  转 cancelled 并清理暂存、向已解绑设备发送 409。
- **落盘与日志**：密码 Argon2id PHC、token 只存 SHA-256、
  数据库不含明文、服务端日志不含密码/token、CLI token 文件
  0600、数据/暂存目录权限。

## 已知缺口：过期转换无法在 e2e 时限内观察

服务端保留期配置最小粒度为天（`RELAYDROP_RETENTION_DAYS >= 1`），
后台清理固定每小时一轮且启动时不先跑一轮。脚本把一笔 ready
传输的 `expires_at` 改到过去后等待 2 秒，状态仍为 ready，
且 accept 仍成功——这两项记为 **SKIP** 并指向
`docs/security-review.md` 的 F-02。清理逻辑本身由
`server/internal/transfers` 单元测试 `TestCleanupExpiryAndOrphans`
覆盖（假时钟）。服务端支持秒级保留期/清理间隔配置后，
把这两项 SKIP 改为真断言即可（`--strict-expiry` 已预留）。

## 说明

- 脚本只在临时目录读写，不碰仓库工作区与真实数据；结束默认删除。
- 绑定限流用例用不存在的用户名探针（dummy 哈希同样走 Argon2），
  不会锁住脚本自己的账号；整套运行约 10 秒量级，
  其中大半是 Argon2 校验（多次绑定 + 限流探针）。
- 安全审查结论见 `docs/security-review.md`。
