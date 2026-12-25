# 任务提示词索引

每个文件是一份可直接复制给一个 agent 的完整提示词。派发顺序与并行关系见 `../AGENT.md` 第 4 节，协调者先读 `00-coordinator.md`。

- [T01 协议契约与仓库骨架](T01-protocol-scaffold.md) — 依赖：无（Wave 0，阻塞其余全部任务，必须最先完成并合并）
- [T02 服务端：账号、设备绑定与心跳](T02-server-auth-devices.md) — 依赖：T01 已合并
- [T03 服务端：传输状态机与文件暂存](T03-server-transfers.md) — 依赖：T01 已合并（与 T02 并行；认证中间件若未就绪，先用接口抽象 + 测试替身，不要改 T02 的路径）
- [T04 Flutter App 骨架、设计系统与假数据页面](T04-flutter-shell.md) — 依赖：T01 已合并
- [T05 Dart 核心：协议客户端与传输引擎](T05-core-transfer.md) — 依赖：T01 已合并（只依赖 protocol.md，不依赖服务端实现）
- [T06 CLI 客户端](T06-cli.md) — 依赖：T01 已合并（按 protocol.md 开发；与 T02/T03 并行，联调在三者都合并后由协调者组织）
- [T07 客户端接真 API 全流程](T07-client-integration.md) — 依赖：T02、T03、T04、T05 已合并
- [T08 Android 平台适配](T08-android-platform.md) — 依赖：T04、T07 已合并
- [T09 Linux 平台适配](T09-linux-platform.md) — 依赖：T04、T07 已合并（目标环境：CachyOS + Wayland，Umbriel/Noctalia 桌面）
- [T10 在线推送：WebSocket 事件通道](T10-websocket-push.md) — 依赖：T02、T03、T07 已合并
- [T11 部署与用户文档](T11-deploy-docs.md) — 依赖：T02、T03 已合并
- [T12 端到端测试与安全审查](T12-e2e-security.md) — 依赖：Wave 1 全部合并（T02–T06）；Wave 2 完成后复跑一轮
