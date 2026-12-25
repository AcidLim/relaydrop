# core_domain

纯业务层：实体、用例、仓储接口与文件源抽象。不含 IO 实现，
不依赖 Flutter，零运行时依赖。

## 内容

- 实体：`Device`、`Transfer`、`TransferFile`、`ServerInfo`、
  `BoundDevice`、`Heartbeat`（与协议 DTO 独立演进，映射在组装层）。
- `FileSource` 抽象 `{name, size, mime?, openRead()}`：
  核心层永远不使用路径字符串（AGENT.md）。附 `FunctionFileSource`
  与 `MemoryFileSource`（仅小文件/测试）。
- 仓储接口：`DeviceRepository`、`TransferRepository`（控制面；
  分块数据面是 core_transfer 引擎的职责）。
- 用例：`BindDevice`、`ListSendTargets`、`SendHeartbeat`、
  `UnbindSelf`、`UnbindDevice`、`GetInbox`、`GetSentTransfers`、
  `AcceptTransfer`、`RejectTransfer`、`CancelTransfer`、
  `AcknowledgeTransfer`。含参数预检，服务端校验仍是权威。
- 校验工具：`sanitizeDisplayFileName`（协议 §1.4）、
  `isValidSha256Hex`、`chunkCountFor` 等。
