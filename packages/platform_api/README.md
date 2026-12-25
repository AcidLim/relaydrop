# platform_api

平台能力接口定义（只定义不实现，纯 Dart）：

- `FilePicker` / `FileSource` — 文件选择与文件来源抽象（无路径，只有流）
- `ShareIntent` — 系统分享入口
- `Notifier` — 本地通知
- `BackgroundKeeper` — 后台保活租约（Android 前台服务）
- `Tray` — 系统托盘（含能力探测与降级约定）
- `SecureStorage` — 安全存储（只存 device_token 等，永不存密码）
- `DownloadSink` / `DownloadTarget` — 下载落盘抽象（核心层不拼路径）
- `Autostart` — 开机自启

由 T04 定义；Android/Linux 实现由 T08/T09 在 client 内提供，
并在 composition root 注入。页面预览与测试可用假实现替代。
