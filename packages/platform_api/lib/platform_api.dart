/// 平台能力接口定义（只定义不实现）。
///
/// 八个接口：FilePicker、ShareIntent、Notifier、BackgroundKeeper、
/// Tray、SecureStorage、DownloadSink、Autostart。
/// 纯 Dart，不依赖 Flutter；Android/Linux 实现由 T08/T09 在 client 内
/// 提供并在 composition root 注入，页面与核心层只依赖本包接口，
/// 可用假实现替代以便预览与测试。
library;

export 'src/autostart.dart';
export 'src/background_keeper.dart';
export 'src/download_sink.dart';
export 'src/file_picker.dart';
export 'src/notifier.dart';
export 'src/secure_storage.dart';
export 'src/share_intent.dart';
export 'src/tray.dart';
