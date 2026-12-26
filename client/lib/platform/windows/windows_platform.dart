/// Windows 平台实现入口：托盘、拖拽、通知、开机自启、系统
/// 文件选择、凭据管理器 token 存储、接收目录设置。
///
/// composition root 在 Windows 上注入这里的实现；与 Linux 版
/// （platform/linux/linux_platform.dart）同构，页面与核心层
/// 只依赖 platform_api 接口。原生侧在 client/windows/runner/
/// （MethodChannel `relaydrop/windows`）。
library;

export 'windows_autostart.dart';
export 'windows_channel.dart';
export 'windows_file_picker.dart';
export 'windows_integration.dart';
export 'windows_notifier.dart';
export 'windows_secure_storage.dart';
export 'windows_settings.dart';
export 'windows_tray.dart';
export 'windows_window.dart';
