# T05 — Dart 核心：协议客户端与传输引擎

你是一个参与 RelayDrop 项目的开发 agent。开工前先通读仓库根目录的 `AGENT.md`，
它是本项目的唯一共同依据；本提示词与 `AGENT.md` 冲突时以 `AGENT.md` 为准，
并在交付报告中指出冲突。只做本任务范围内的事，不顺手扩大范围。

- 分支名：`feat/T05-core-transfer`
- 依赖：T01 已合并（只依赖 protocol.md，不依赖服务端实现）
- 工作量定位：一个 PR 的规模。如果发现范围明显超出，停下来在报告中说明并建议拆分，不要硬做完。

## 目标

实现与 UI、平台完全解耦的 Dart 核心：core_protocol（模型+HTTP 客户端）、core_domain（实体与仓储接口）、core_transfer（分块上传/下载引擎）。纯逻辑，重点是可测试。

## 你可以修改的路径（文件所有权）

- `packages/core_protocol/`
- `packages/core_domain/`
- `packages/core_transfer/`

除此之外的路径一律不改。确实需要改动时，停下来在交付报告中说明原因，交协调者裁决。
`docs/protocol.md` 只有 T01 能改；你发现协议问题时记录在报告中，不要自行修改协议。

## 具体要求

1. core_protocol：按 protocol.md 定义模型（Device、Transfer、TransferFile、ServerInfo、错误码枚举）与 HTTP 客户端；错误统一映射为带 code 的异常类型；支持注入 http client 以便测试。
2. core_domain：实体、用例接口、仓储接口（DeviceRepository、TransferRepository）；不含 IO 实现，不 import Flutter。
3. core_transfer：上传引擎（分块、并发上限、失败重试与退避、断点续传先查位图、进度流、取消）、下载引擎（Range 续传、写 DownloadSink 抽象、完成后 SHA-256 校验）、传输队列（多任务排队、状态流）。文件源用抽象接口 {name,size,mime?,openRead()}，禁止使用路径字符串。
4. 引擎设计为可在独立 isolate 中运行：入口与消息协议写清，UI 侧只订阅状态流。
5. 单元测试：用假 HTTP 层测分块切分、重试、续传位图合并、取消、哈希校验失败路径；覆盖率不设硬指标，但核心分支都要有。

## 验收标准

- `dart analyze` 与 `dart test` 在三个包内通过（或 flutter 对应命令）。
- 报告中说明引擎的公开 API 一览，T07 能直接照着接线。

## 交付报告（写在 PR 描述或任务回复中）

1. 做了什么（一句话总结 + 要点列表）
2. 改动文件清单
3. 验证方式与结果（实际运行的命令与输出结论，不要只写“应该没问题”）
4. 遗留问题、风险与给后续任务的建议
5. 新增第三方依赖（如有）及理由

## 通用红线

- 不直接提交 main；不改其他任务名下的路径；不自行更换 AGENT.md 已定的技术选型。
- 安全：密码与 token 只存哈希；文件名清洗防路径穿越；接口校验账号归属；
  日志不打印 token、密码与文件内容；文件 IO 全程流式，不把整个文件读进内存。
- 不引入重型依赖；能用标准库或已有依赖解决的不要加新的。
