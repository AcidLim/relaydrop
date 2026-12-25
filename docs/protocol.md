# RelayDrop 协议契约

> 协议版本：`1.0`。本文是客户端与服务端之间接口的唯一契约，
> 由 T01 维护；任何修改单独走协议变更评审，并通知受影响任务。
> 总规划与产品定义见仓库根目录 `AGENT.md`，本文只写接口细节。

## 1. 通用约定

### 1.1 基础

- 基础路径：`/api/v1`。路径中的 `v1` 是协议主版本，见 §9 版本协商。
- 请求与响应体均为 JSON（`Content-Type: application/json; charset=utf-8`），
  例外：分块上传的请求体与文件下载的响应体是原始字节流。
- 所有 ID 为 UUIDv4 字符串（如 `3f6b0f62-1c2a-4b7e-9d01-2a3b4c5d6e7f`）。
- 所有时间字段为 UTC 的 RFC 3339 / ISO-8601 字符串，精确到秒，
  如 `2026-12-25T04:00:00Z`。客户端负责本地时区展示。
- 所有大小字段单位为字节（byte），整数。`sha256` 为小写十六进制 64 字符。
- 未知字段：客户端必须忽略响应中不认识的字段（向前兼容）；
  服务端忽略请求中不认识的字段，但必填字段缺失或类型错误返回 `400`。
- 列表接口统一用游标分页：请求参数 `limit`（默认 50，上限 200）与
  `cursor`（不透明字符串，首次请求不传）；响应含 `items` 与
  `next_cursor`（无下一页时为 `null`）。

### 1.2 认证

除 `GET /api/v1/server-info` 与 `POST /api/v1/auth/bind` 外，
所有接口都要求请求头：

```
Authorization: Bearer <device_token>
```

- `device_token` 在绑定时由服务端生成：32 字节密码学随机数，
  base64url 编码（43 字符，无填充）。服务端只保存其 SHA-256 哈希，
  明文只在绑定响应中出现一次，丢失只能重新绑定（产生新设备记录）。
- 账号密码只在绑定时使用一次，客户端不得保存密码；
  `device_token` 必须存平台安全存储（Android Keystore / Linux Secret Service）。
- token 无效、缺失或设备已被解绑（revoked）时返回 `401 unauthorized`。
- 账号归属校验：任何接口只能操作本账号的设备与传输。
  访问其他账号的资源一律返回 `404`（不泄露资源是否存在），不返回 `403`。

### 1.3 错误格式

所有错误响应统一为：

```json
{
  "error": {
    "code": "quota_exceeded",
    "message": "storage quota exceeded"
  }
}
```

- `code` 是稳定的机器可读字符串，客户端按 `code` 分支处理，
  不得解析 `message`。`message` 供人看（英文短句），不含内部细节
  （不泄露 SQL、路径、堆栈、其他账号信息）。
- 完整错误码表见 §8。

### 1.4 文件名规则

- 客户端在创建传输时提供的文件名是**展示名**，服务端永不使用它拼存储路径；
  存储路径由服务端以 `storage_key`（UUID）生成。
- 服务端清洗展示名：取 basename（去掉一切 `/`、`\` 前缀部分）、
  去除控制字符（U+0000–U+001F、U+007F）、首尾空白与点号；
  清洗后为空或超过 255 字节返回 `400 invalid_request`。
- 同一传输内允许重名文件，靠 `file_id` 区分；接收方落盘时自行去重命名。

## 2. 服务器信息与版本协商

### GET /api/v1/server-info

无需认证。客户端在绑定前用它确认地址可达、协议兼容与限制参数；
绑定后也可定期刷新限制。响应只包含非敏感信息。

响应 `200`：

```json
{
  "name": "RelayDrop",
  "server_version": "0.1.0",
  "protocol_version": "1.0",
  "min_protocol_version": "1.0",
  "features": {
    "websocket": false,
    "text_transfer": false,
    "registration_enabled": false
  },
  "limits": {
    "max_file_size": 2147483648,
    "max_files_per_transfer": 100,
    "max_transfer_size": 4294967296,
    "storage_quota": 10737418240,
    "default_chunk_size": 4194304,
    "min_chunk_size": 262144,
    "max_chunk_size": 16777216,
    "retention_days": 7,
    "upload_timeout_hours": 24,
    "heartbeat_online_seconds": 90
  }
}
```

字段说明：

| 字段 | 含义 |
|---|---|
| `protocol_version` | 服务端实现的协议版本（主.次） |
| `min_protocol_version` | 服务端接受的最低客户端协议版本 |
| `features.websocket` | 是否支持 WebSocket 推送（T10 前为 `false`） |
| `features.text_transfer` | 是否支持 `type=text` 传输（第一版 `false`） |
| `features.registration_enabled` | 是否开放注册（第一版恒为 `false`） |
| `limits.max_file_size` | 单文件上限（字节） |
| `limits.max_files_per_transfer` | 单次传输文件数上限 |
| `limits.max_transfer_size` | 单次传输总大小上限 |
| `limits.storage_quota` | 本账号暂存配额（见 §7.1） |
| `limits.default/min/max_chunk_size` | 分块大小默认与可协商范围（见 §5.2） |
| `limits.retention_days` | ready/accepted 保留天数 |
| `limits.upload_timeout_hours` | uploading 状态超时小时数 |
| `limits.heartbeat_online_seconds` | 心跳在线判定窗口（秒） |

以上数值是默认值，服务端可配置；客户端必须以响应值为准，不得硬编码。

版本协商规则见 §9。

## 3. 认证与设备

### 3.1 绑定设备

#### POST /api/v1/auth/bind

无需认证。用账号密码把当前设备绑定到账号，换取设备凭证。
账号由服务端初始化时创建，不开放注册。

请求：

```json
{
  "username": "lin",
  "password": "correct horse battery staple",
  "device": {
    "name": "REDMI K80 Ultra",
    "platform": "android",
    "app_version": "0.1.0"
  }
}
```

- `device.name`：1–64 字符，展示名，**不要求唯一**（见 §10 边界情况）。
- `device.platform`：枚举 `android | linux | windows | macos | ios | cli | unknown`，
  未知值按 `unknown` 处理，不报错。
- `device.app_version`：可选，自由字符串。

响应 `201`：

```json
{
  "device_id": "3f6b0f62-1c2a-4b7e-9d01-2a3b4c5d6e7f",
  "device_token": "q8J2xK9pLmN4vR7tYwZ1aB3cD5eF6gH8iJ0kL2mN4oP",
  "device": {
    "id": "3f6b0f62-1c2a-4b7e-9d01-2a3b4c5d6e7f",
    "name": "REDMI K80 Ultra",
    "platform": "android",
    "app_version": "0.1.0",
    "online": true,
    "last_seen_at": "2026-12-25T04:00:00Z",
    "created_at": "2026-12-25T04:00:00Z",
    "is_self": true
  }
}
```

错误：

- `401 invalid_credentials`：用户名或密码错误（不区分是哪一个）。
- `429 rate_limited`：绑定尝试过于频繁（服务端对同 IP + 用户名限流，
  响应带 `Retry-After` 头，单位秒）。
- `400 invalid_request`：字段缺失或 `device.name` 不合规。

### 3.2 设备列表

#### GET /api/v1/devices

返回同一账号下未解绑的全部设备（含本机），按 `created_at` 升序。
不分页（设备数天然很少）。

响应 `200`：

```json
{
  "items": [
    {
      "id": "3f6b0f62-1c2a-4b7e-9d01-2a3b4c5d6e7f",
      "name": "REDMI K80 Ultra",
      "platform": "android",
      "app_version": "0.1.0",
      "online": true,
      "last_seen_at": "2026-12-25T04:00:00Z",
      "created_at": "2026-12-25T03:00:00Z",
      "is_self": true
    },
    {
      "id": "7a1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d",
      "name": "天选6 Pro",
      "platform": "linux",
      "app_version": "0.1.0",
      "online": false,
      "last_seen_at": "2026-12-24T15:30:00Z",
      "created_at": "2026-12-24T10:00:00Z",
      "is_self": false
    }
  ]
}
```

- `online` 由心跳推导：`last_seen_at` 在
  `limits.heartbeat_online_seconds`（默认 90 秒）内为 `true`。
  任何带有效 token 的请求都会刷新 `last_seen_at`，心跳接口只是无事可做时的保活。
- 已解绑设备不出现在列表中。

### 3.3 心跳

#### POST /api/v1/devices/me/heartbeat

请求体为空（或 `{}`）。刷新本机 `last_seen_at`。

响应 `200`：

```json
{
  "server_time": "2026-12-25T04:00:30Z",
  "inbox_pending_count": 2
}
```

- `inbox_pending_count`：本机收件箱中 `ready` 状态的传输数，
  供客户端在无推送时轮询角标。建议心跳间隔 30 秒。

### 3.4 解绑设备

#### DELETE /api/v1/devices/me

解绑本机。响应 `204`（无响应体）。此后本机 token 立即失效。

#### DELETE /api/v1/devices/{device_id}

远程解绑同账号的其他设备（踢掉丢失的手机等）。响应 `204`。
目标不存在或不属于本账号返回 `404 device_not_found`；
目标就是本机时等同于 `DELETE /devices/me`。

解绑语义（两种方式一致）：

1. 设备标记 `revoked_at`，token 哈希作废，不物理删行（保留审计与历史快照）。
2. 涉及该设备的全部未完成传输（`uploading` / `ready` / `accepted`，
   无论发送方还是接收方）转为 `cancelled`，暂存文件立即删除，配额释放。
3. 已完成的传输记录保留，`sender_name_snapshot` 等快照字段不受影响。

## 4. 传输对象

传输（transfer）与文件（file）的 JSON 结构在所有接口中一致：

```json
{
  "id": "b2c3d4e5-f607-4819-a2b3-c4d5e6f70819",
  "type": "files",
  "status": "ready",
  "sender_device_id": "3f6b0f62-1c2a-4b7e-9d01-2a3b4c5d6e7f",
  "sender_name_snapshot": "REDMI K80 Ultra",
  "recipient_device_id": "7a1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d",
  "message": "照片在里面",
  "total_size": 10485760,
  "chunk_size": 4194304,
  "created_at": "2026-12-25T04:01:00Z",
  "ready_at": "2026-12-25T04:02:00Z",
  "expires_at": "2027-01-01T04:02:00Z",
  "finished_at": null,
  "files": [
    {
      "id": "c3d4e5f6-0718-492a-b3c4-d5e6f708192a",
      "name": "IMG_0001.jpg",
      "size": 10485760,
      "sha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
      "mime": "image/jpeg",
      "chunk_count": 3
    }
  ]
}
```

字段说明：

- `type`：`files` 或 `text`（预留，第一版只实现 `files`；
  `text` 时 `message` 为正文、`files` 为空数组）。
- `status`：见 §6 状态机。
- `sender_name_snapshot`：创建时的发送设备名快照，设备改名/解绑不影响展示。
- `message`：可选文本附言，最长 2000 字符，可为 `null`。
- `chunk_size`：本次传输的分块大小（创建时协商确定，见 §5.2）。
- `ready_at`：转入 `ready` 的时刻，未就绪为 `null`。
- `expires_at`：过期时刻。`uploading` 时为上传截止时刻
  （`created_at + upload_timeout_hours`）；转入 `ready` 后更新为
  `ready_at + retention_days`；终态后保留最后一次的值供展示。
- `finished_at`：进入终态的时刻，未结束为 `null`。
- `files[].chunk_count`：`ceil(size / chunk_size)`；`size` 为 0 时为 0
  （空文件无块，complete 时直接校验空哈希）。

## 5. 发送：创建、分块上传、完成

### 5.1 创建传输

#### POST /api/v1/transfers

请求：

```json
{
  "recipient_device_id": "7a1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d",
  "type": "files",
  "message": "照片在里面",
  "preferred_chunk_size": 4194304,
  "files": [
    {
      "name": "IMG_0001.jpg",
      "size": 10485760,
      "sha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
      "mime": "image/jpeg"
    }
  ]
}
```

- `type` 可省略，默认 `files`。`features.text_transfer` 为 `false` 时
  传 `text` 返回 `400 invalid_request`。
- `preferred_chunk_size` 可选，协商规则见 §5.2。
- `files` 至少 1 个；每个文件的 `sha256` 是整文件哈希，
  客户端在创建前算好（流式计算，不得整文件读入内存）。

响应 `201`：完整的传输对象（§4），`status` 为 `uploading`，
`files[].id` 即上传要用的 `file_id`，`chunk_size` 为协商结果。

创建时同步校验，任一失败不创建传输、不预留配额：

| 情况 | 状态码 | code |
|---|---|---|
| 接收设备不存在或不属于本账号 | 404 | `device_not_found` |
| 接收设备已被解绑 | 409 | `recipient_unavailable` |
| 接收设备就是发送设备本身 | 422 | `cannot_send_to_self` |
| 文件数超过 `max_files_per_transfer` | 422 | `too_many_files` |
| 单文件超过 `max_file_size` | 413 | `file_too_large` |
| 总大小超过 `max_transfer_size` | 413 | `transfer_too_large` |
| 预留后超过账号配额 | 507 | `quota_exceeded` |
| 文件名清洗后不合规、sha256 格式错误、message 超长 | 400 | `invalid_request` |

校验顺序：先查接收设备，再查文件清单合法性，最后查大小与配额。
配额在创建成功时按 `total_size` 全额预留（见 §7.1），
不是等上传完才扣——这是防超卖的硬性要求。

### 5.2 分块大小协商

- 客户端可在创建请求里带 `preferred_chunk_size`（字节）。
- 服务端把请求值夹取（clamp）到 `[min_chunk_size, max_chunk_size]`
  区间内，并向下取整到 256 KiB 的整数倍；未提供时用 `default_chunk_size`。
- 协商结果写在创建响应的 `chunk_size` 里，**以响应值为准**，
  本次传输全程不变。断点续传时也用同一个 `chunk_size`
  （传输对象里可查），不重新协商。

### 5.3 上传分块

#### PUT /api/v1/transfers/{transfer_id}/files/{file_id}/chunks/{index}

- `index` 从 0 开始，小于该文件的 `chunk_count`。
- 请求头必须带 `X-Chunk-Sha256: <本块字节的 sha256 小写十六进制>`。
- 请求体为原始字节。除最后一块外，每块长度必须恰好等于 `chunk_size`；
  最后一块长度为 `size - index * chunk_size`（1 到 `chunk_size` 字节）。
- 服务端流式落盘并校验块哈希：哈希不符返回 `422 chunk_hash_mismatch`，
  该块不记为已收到，客户端重传即可。
- **幂等**：重复 PUT 同一 `index` 且内容哈希一致，返回成功且不重复计配额
  （配额已在创建时预留，本就与块无关）；内容不同但哈希自洽时以最后一次为准覆盖。
- 只有发送设备能上传；传输不在 `uploading` 状态时返回
  `409 invalid_state_transition`。

响应 `200`：

```json
{
  "file_id": "c3d4e5f6-0718-492a-b3c4-d5e6f708192a",
  "index": 0,
  "received_chunks": 1,
  "chunk_count": 3
}
```

错误：`404 transfer_not_found` / `404 file_not_found`（含不属于本账号）、
`400 invalid_request`（index 越界、长度不对、缺 `X-Chunk-Sha256`）、
`422 chunk_hash_mismatch`、`409 invalid_state_transition`。

### 5.4 查询已收到的块（断点续传）

#### GET /api/v1/transfers/{transfer_id}/files/{file_id}

发送设备（续传前查进度）与接收设备（展示进度）都可调用。

响应 `200`：

```json
{
  "file_id": "c3d4e5f6-0718-492a-b3c4-d5e6f708192a",
  "size": 10485760,
  "chunk_size": 4194304,
  "chunk_count": 3,
  "received_chunks": 2,
  "bitmap": "Aw=="
}
```

块位图格式：

- `bitmap` 是 base64 编码的字节串，长度为 `ceil(chunk_count / 8)` 字节。
- 第 `i` 块对应第 `i / 8` 字节的第 `i % 8` 位（LSB 优先）：
  位为 1 表示该块已收到并通过哈希校验。
- 上例 `chunk_count=3`、`received_chunks=2`、`bitmap="Aw=="`
  解码为单字节 `0x03`，即第 0、1 块已收到，第 2 块未到。
- 超出 `chunk_count` 的高位恒为 0。
- `chunk_count` 为 0（空文件）时 `bitmap` 为空字符串 `""`。

断点续传流程：客户端重启后先 GET 本接口，按位图只补传缺失的块，
然后调 complete。服务端不要求块按顺序到达。

### 5.5 完成上传

#### POST /api/v1/transfers/{transfer_id}/complete

请求体为空。服务端校验每个文件的全部块已到齐、总大小与整文件
SHA-256 与创建时声明一致；全部通过后状态转 `ready`，
`ready_at` 置为当前时刻，`expires_at` 更新为 `ready_at + retention_days`。

响应 `200`：完整的传输对象（§4）。

- 块未到齐：`409 incomplete_upload`，响应错误体额外带
  `error.details.missing`（每文件缺失块数），状态保持 `uploading`。
- 整文件哈希不符：`422 file_hash_mismatch`，状态保持 `uploading`；
  客户端应查位图并重传可疑块后重试 complete。
- **幂等**：已是 `ready`（或更靠后的状态）时重复调用返回 `200` 与当前对象，
  不报错。已是终态（cancelled/rejected/expired/completed）返回
  `409 invalid_state_transition`。

`incomplete_upload` 错误示例：

```json
{
  "error": {
    "code": "incomplete_upload",
    "message": "some chunks are missing",
    "details": {
      "missing": [
        { "file_id": "c3d4e5f6-0718-492a-b3c4-d5e6f708192a", "missing_chunks": 1 }
      ]
    }
  }
}
```

## 6. 接收：收件箱、接受、下载、确认

### 6.1 状态机

```
uploading ──complete 校验通过──▶ ready ──接收方 accept──▶ accepted
   │                            │                        │
   │ 发送方 cancel / 上传超时     │ 接收方 reject /         │ 接收方 ack
   │ 任一端解绑                   │ 发送方 cancel / 过期     │ （下载并校验完成）
   ▼                            ▼                        ▼
cancelled                 rejected / expired /        completed
                          cancelled
```

- 终态：`completed`、`rejected`、`expired`、`cancelled`。
  进入任一终态，服务端删除全部暂存文件并释放配额预留。
- `accepted` 状态下下载中断不删文件，等 ack 或过期。
- 过期由服务端后台任务执行：`uploading` 超过 `upload_timeout_hours`
  转 `cancelled`；`ready` / `accepted` 超过 `retention_days` 转 `expired`。
  过期判定以 `expires_at` 为准，客户端展示倒计时也用它。
- 状态转换的合法性与幂等规则汇总：

| 动作 | 允许的源状态 | 重复调用（已在目标状态） |
|---|---|---|
| complete | `uploading` | `ready`/`accepted` 时返回 200 当前对象 |
| accept | `ready` | `accepted` 时返回 200 当前对象 |
| reject | `ready` | `rejected` 时返回 200 当前对象 |
| cancel | `uploading`、`ready` | `cancelled` 时返回 200 当前对象 |
| ack | `accepted` | `completed` 时返回 200 当前对象 |

  其他组合一律 `409 invalid_state_transition`。
  例：`accepted` 后不能 reject 或 cancel（已承诺接收，只能 ack 或等过期）；
  `ready` 前不能 accept。

### 6.2 收件箱与发件记录

#### GET /api/v1/inbox

本机为接收方、状态为 `ready` 或 `accepted` 的传输，
按 `ready_at` 倒序，游标分页（§1.1）。

#### GET /api/v1/transfers?role=sender

- `role` 必填，取值 `sender`（本机发送的）或 `recipient`（本机接收的，
  含全部状态，是收件箱的历史全集）。
- 可选过滤 `status`（单个状态值）。
- 按 `created_at` 倒序，游标分页。

两者响应同构：

```json
{
  "items": [ { "id": "b2c3d4e5-...", "status": "ready", "files": [] } ],
  "next_cursor": null
}
```

（`items` 内为 §4 的完整传输对象，此处省略字段。）

#### GET /api/v1/transfers/{transfer_id}

取单个传输详情。发送方与接收方设备可调用；
其他设备（含同账号第三方设备）返回 `404 transfer_not_found`。

### 6.3 接受与拒收

#### POST /api/v1/transfers/{transfer_id}/accept

仅接收设备可调用。`ready → accepted`。响应 `200` 传输对象。

#### POST /api/v1/transfers/{transfer_id}/reject

仅接收设备可调用，仅 `ready` 可拒。转 `rejected` 并删文件。
响应 `200` 传输对象。

#### POST /api/v1/transfers/{transfer_id}/cancel

仅发送设备可调用，`uploading` / `ready` 可取消。
转 `cancelled` 并删文件、释放配额。响应 `200` 传输对象。

### 6.4 下载文件

#### GET /api/v1/transfers/{transfer_id}/files/{file_id}/content

- 仅接收设备可调用，且传输状态必须为 `accepted`；
  `ready` 时调用返回 `409 invalid_state_transition`（先 accept 再下载）。
- **ack 前允许重复下载**：`accepted` 期间可多次完整下载，
  直到 ack 转 `completed` 删文件为止。这是为了支持下载损坏后重下。
- 响应头：
  - `Content-Type`：文件 `mime`，缺失时 `application/octet-stream`。
  - `Content-Disposition: attachment; filename*=UTF-8''<清洗后文件名的百分号编码>`
  - `ETag: "<sha256>"`（整文件哈希，带引号）。
  - `Accept-Ranges: bytes`。

Range 语义：

- 支持单段 Range：`Range: bytes=<start>-<end>`、`bytes=<start>-`、
  `bytes=-<suffix_length>`。满足时返回 `206` 与
  `Content-Range: bytes <start>-<end>/<size>`，`Content-Length` 为段长。
- 不带 Range 返回 `200` 全文。
- 起点越界（`start >= size`）返回 `416 range_not_satisfiable`，
  并带 `Content-Range: bytes */<size>`。
- 多段 Range（逗号分隔）不支持：服务端忽略该 Range 头，
  按 `200` 全文返回（RFC 9110 允许忽略无法满足的 Range）。
- `If-Range`：值与当前 `ETag` 一致时按 Range 返回 `206`；
  不一致时忽略 Range 返回 `200` 全文。
- 空文件（size 0）：`200`、`Content-Length: 0`；带 Range 返回 `416`。
- 服务端必须流式发送，禁止整文件读入内存。

### 6.5 确认收妥

#### POST /api/v1/transfers/{transfer_id}/ack

仅接收设备可调用。客户端在全部文件下载完成且逐个校验 SHA-256
与传输对象声明一致后调用。服务端转 `completed`、删暂存文件、
释放配额。响应 `200` 传输对象。

客户端校验失败时不要 ack：删掉本地坏文件后在 `accepted` 状态下重新下载。

## 7. 配额与过期规则

### 7.1 配额

- 配额按**账号**计：`limits.storage_quota` 是账号全部未完成传输
  （`uploading` / `ready` / `accepted`）的 `total_size` 之和上限。
- 创建传输时全额预留；进入终态时释放。上传进度不影响预留额。
- 因此“已上传字节数”与“配额占用”无关，客户端展示配额时用
  未完成传输的 `total_size` 合计估算即可。

### 7.2 过期与清理

- `uploading`：`created_at + upload_timeout_hours`（默认 24h）未 complete
  → `cancelled`，删已上传的块。
- `ready` / `accepted`：`ready_at + retention_days`（默认 7 天）未 ack
  → `expired`，删文件。
- 后台清理任务周期性执行上述转换，并回收孤儿文件
  （磁盘存在但数据库无记录的暂存文件）。
- 过期是服务端权威行为：客户端看到 `expires_at` 已过但状态未变的传输时，
  应按已过期展示并刷新列表，不要尝试 accept/download。

## 8. 错误码全表

| HTTP | code | 含义 | 客户端建议动作 |
|---|---|---|---|
| 400 | `invalid_request` | 字段缺失/类型错误/文件名不合规/参数越界 | 修请求，不要重试 |
| 401 | `unauthorized` | token 缺失、无效或设备已解绑 | 引导重新绑定 |
| 401 | `invalid_credentials` | 绑定时用户名或密码错误 | 提示用户检查后重试 |
| 404 | `device_not_found` | 设备不存在或不属于本账号 | 刷新设备列表 |
| 404 | `transfer_not_found` | 传输不存在或无权访问 | 刷新列表 |
| 404 | `file_not_found` | 文件不存在或不属于该传输 | 刷新传输详情 |
| 404 | `not_found` | 路径不存在（未知接口） | 检查客户端版本 |
| 409 | `recipient_unavailable` | 接收设备已被解绑 | 刷新设备列表，换目标 |
| 409 | `invalid_state_transition` | 当前状态不允许该动作 | 刷新传输状态后按状态机处理 |
| 409 | `incomplete_upload` | complete 时块未到齐 | 按位图补传后重试 |
| 413 | `file_too_large` | 单文件超过 `max_file_size` | 提示用户，勿重试 |
| 413 | `transfer_too_large` | 总大小超过 `max_transfer_size` | 拆分发送 |
| 416 | `range_not_satisfiable` | Range 起点越界 | 从头下载 |
| 422 | `cannot_send_to_self` | 接收设备是本机 | 换目标设备 |
| 422 | `too_many_files` | 文件数超上限 | 拆分发送 |
| 422 | `chunk_hash_mismatch` | 分块哈希校验失败 | 重传该块 |
| 422 | `file_hash_mismatch` | complete 时整文件哈希不符 | 查位图、重传可疑块 |
| 426 | `protocol_version_unsupported` | 协议主版本不兼容 | 提示升级客户端/服务端 |
| 429 | `rate_limited` | 请求过频（主要在 bind） | 按 `Retry-After` 等待 |
| 500 | `internal_error` | 服务端内部错误 | 稍后重试 |
| 503 | `storage_unavailable` | 暂存存储不可用 | 稍后重试 |
| 507 | `quota_exceeded` | 账号配额不足 | 等旧传输结束或联系管理员扩容 |

错误响应体格式见 §1.3；`incomplete_upload` 额外带 `error.details`（§5.5）。

## 9. 协议版本协商

- 客户端请求可带 `X-RelayDrop-Protocol: 1.0` 头声明自身协议版本；
  不带时服务端按路径主版本（`v1` → `1.0`）处理。
- 主版本相同、次版本不同：兼容。次版本新增字段与可选能力，
  靠 §1.1 的未知字段忽略规则与 `features` 开关降级。
- 主版本不同，或客户端版本低于 `min_protocol_version`：
  返回 `426 protocol_version_unsupported`，错误体 `details` 带
  `server_protocol_version` 与 `min_protocol_version`。
- 客户端启动时应先调 `server-info`，比较 `protocol_version` 主版本，
  不兼容时直接提示升级，不进入绑定流程。
- 破坏性变更必须升主版本并开新路径（`/api/v2`），旧路径至少保留一个大版本周期。

## 10. 边界情况汇总

1. **重复绑定同名设备**：允许，每次绑定生成新的 `device_id` 与 token，
   旧记录保留在设备列表中（可能长期离线）。客户端重装/清数据后应提示
   用户在设备列表里手动解绑旧记录；服务端不自动合并同名设备。
2. **解绑时有未完成传输**：全部转 `cancelled` 并删文件（§3.4），
   对端在列表刷新后看到状态变化；已 `accepted` 的也不例外。
3. **接收方已被解绑时发送**：创建传输返回 `409 recipient_unavailable`，
   不预留配额。接收方在上传途中被解绑的，按第 2 条处理，
   发送方后续 PUT/complete 返回 `409 invalid_state_transition`。
4. **超配额/超上限的报错时机**：全部在创建传输时同步判定（§5.1），
   上传途中不会因为配额被中途掐断；服务端磁盘真写满时
   PUT 返回 `503 storage_unavailable`。
5. **ack 前重复下载**：允许（§6.4）。ack 后文件已删，
   再下载返回 `409 invalid_state_transition`。
6. **空文件与零字节传输**：单个空文件合法（`chunk_count=0`，
   sha256 为空串哈希）；`files` 数组为空不合法（`400`）。
7. **同名文件**：同一传输内允许（§1.4）。
8. **时钟偏差**：所有过期与在线判定以服务端时间为准；
   客户端可用心跳返回的 `server_time` 校准展示。
9. **并发操作同一传输**：服务端以状态机做乐观并发控制——
   例如接收方 reject 与发送方 cancel 并发，先到者生效，
   后到者按幂等表（§6.1）返回 200 或 409，客户端以响应中的状态为准。

## 11. WebSocket 推送（预留，T10 实现）

第一版不实现，`features.websocket` 为 `false`，客户端靠心跳
`inbox_pending_count` 与手动刷新。预留约定（T10 落地时细化并升次版本）：

- 连接：`GET /api/v1/ws`，`Authorization` 头同 REST。
- 事件为 JSON 文本帧，形如 `{"event": "transfer.ready", "transfer_id": "..."}`，
  事件类型至少包含 `transfer.ready`、`transfer.finished`、`device.online`。
- 推送只作通知，权威状态永远以 REST 查询为准；断线重连后客户端全量刷新收件箱。
