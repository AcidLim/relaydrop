# T08 Android 平台适配 · Handoff

日期：2026-12-25。状态：未完成，未合并。本分支仅保存已有未跟踪文件与交接说明，供后续接手者继续。

## 背景

RelayDrop Wave 0/1/2 与 F-01/F-02 安全修复已合并到 main，e2e 131 PASS / 0 FAIL / 0 SKIP。T08 是 Android 平台适配任务，规格见 `prompts/T08-android-platform.md`，目标是实现 platform_api 的 Android 侧：系统分享入口、SAF 文件流、通知、前台服务保活、安全存储与下载落盘。

## 本分支包含什么

三个 Kotlin 文件（此前为未跟踪状态，现随本分支保存）：

- `client/android/app/src/main/kotlin/com/relaydrop/relaydrop_client/RelayDropNotifications.kt`
- `client/android/app/src/main/kotlin/com/relaydrop/relaydrop_client/SecureKeyValueStore.kt`
- `client/android/app/src/main/kotlin/com/relaydrop/relaydrop_client/TransferForegroundService.kt`

它们只互相引用，未被 MainActivity / Dart 侧引用，未纳入 main 构建，未做真机验证。接手时请先审查其完整性与正确性，不要假设可用。

## 还没做的（按 T08 规格）

1. 分享 Intent（SEND / SEND_MULTIPLE）接收文件并跳选设备发送页，content URI 流式读取。
2. 传输前台服务 + 进度通知、完成/失败通知、通知权限申请与降级。
3. 接收文件落盘到用户可见目录（MediaStore 或 SAF），重名策略。
4. token 安全存储（EncryptedSharedPreferences 或等效），绑定信息不进备份。
5. 电池优化白名单引导（可选）；后台被杀后传输队列恢复或标记失败可重试。
6. Dart 侧 Android 平台实现类与注入（`client/lib/platform/android/`、`client/lib/app/` 注入文件）。

## 验收标准（原规格）

真机演示：从相册/文件管理器分享到 RelayDrop 并发送成功；传输中切后台不中断；收件通知可点开到收件箱。报告注明测试机型与 Android 版本、已知限制。目标机型为 REDMI K80 Ultra。

## 环境备注

- Flutter、Android SDK、JDK 曾在本机备齐，但 debug APK 未能产出，阻塞在构建环境（Gradle/Java 网络与 daemon 问题），不在代码。
- 部署决定走 Tailscale，不暴露公网端口；服务端部署包与 Linux 桌面版已产出。
- 未验证项：Docker 首跑、真实服务器部署、桌面托盘/拖拽/通知、CI、Android 真机。

## 约束提醒

- 不直接提交 main；不改 core_* 与 features 业务逻辑；不改 docs/protocol.md。
- 密码与 token 只存哈希；日志不打印 token/密码/文件内容；文件 IO 全程流式。
