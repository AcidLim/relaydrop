/// Windows 桌面设置持久化（非敏感配置）：接收目录、关窗到托盘。
///
/// 存 `%APPDATA%\RelayDrop\settings.json`，字段与 Linux 版
/// （linux_settings.dart）一致。token 等凭证不在这里，
/// 见 windows_secure_storage.dart。
library;

import 'dart:convert';
import 'dart:io';

/// %APPDATA% 目录；环境变量缺失时返回 null（设置不落盘，
/// 按默认值运行，不崩溃）。
Directory? windowsAppDataHome({Map<String, String>? environment}) {
  final env = environment ?? Platform.environment;
  final appData = env['APPDATA'];
  if (appData == null || appData.isEmpty) return null;
  return Directory(appData);
}

/// Windows 绝对路径判断：盘符路径（C:\...）或 UNC（\\...）。
bool isWindowsAbsolutePath(String path) {
  return RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path) || path.startsWith(r'\\');
}

/// 一份 Windows 桌面设置快照（语义同 LinuxDesktopSettings）。
final class WindowsDesktopSettings {
  const WindowsDesktopSettings({
    this.downloadDirectoryPath,
    this.closeToTray = true,
    this.silentStart = true,
  });

  /// 用户自定义接收目录（绝对路径）；null = 默认
  /// （系统下载目录/RelayDrop）。
  final String? downloadDirectoryPath;

  /// 关窗口时最小化到托盘（仅托盘注册成功时生效，默认开，
  /// 理由同 Linux：常驻才能及时收到新文件通知）。
  final bool closeToTray;

  /// 静默启动：开机自启时只进托盘、不弹窗口（自启项带
  /// --hidden 参数）。默认开；手动启动不受影响。
  final bool silentStart;

  WindowsDesktopSettings copyWith({
    String? downloadDirectoryPath,
    bool clearDownloadDirectory = false,
    bool? closeToTray,
    bool? silentStart,
  }) {
    return WindowsDesktopSettings(
      downloadDirectoryPath: clearDownloadDirectory
          ? null
          : (downloadDirectoryPath ?? this.downloadDirectoryPath),
      closeToTray: closeToTray ?? this.closeToTray,
      silentStart: silentStart ?? this.silentStart,
    );
  }

  Map<String, Object?> toJson() => {
    if (downloadDirectoryPath != null)
      'download_directory': downloadDirectoryPath,
    'close_to_tray': closeToTray,
    'silent_start': silentStart,
  };

  static WindowsDesktopSettings fromJson(Object? raw) {
    if (raw is! Map) return const WindowsDesktopSettings();
    final dir = raw['download_directory'];
    return WindowsDesktopSettings(
      downloadDirectoryPath: dir is String && isWindowsAbsolutePath(dir)
          ? dir
          : null,
      closeToTray: raw['close_to_tray'] is bool
          ? raw['close_to_tray'] as bool
          : true,
      silentStart: raw['silent_start'] is bool
          ? raw['silent_start'] as bool
          : true,
    );
  }
}

/// 设置文件读写：原子写（临时文件 + rename），损坏时按默认处理。
/// Windows 上 rename 不能覆盖已存在文件，先删旧文件再改名
/// （短暂窗口期崩溃会丢设置、回默认值，可接受）。
final class WindowsSettingsStore {
  WindowsSettingsStore({Directory? appDataHome})
    : _appDataHome = appDataHome ?? windowsAppDataHome();

  final Directory? _appDataHome;

  WindowsDesktopSettings? _cache;
  Future<void> _queue = Future<void>.value();

  File? get _file {
    final home = _appDataHome;
    if (home == null) return null;
    return File('${home.path}\\RelayDrop\\settings.json');
  }

  Future<WindowsDesktopSettings> load() async {
    final cached = _cache;
    if (cached != null) return cached;
    return _cache = await _readFromDisk();
  }

  /// 直接读磁盘（不走缓存）：多个 store 实例并存时，
  /// update 以磁盘最新值为准，避免旧缓存把别的实例
  /// 刚保存的开关状态覆盖回默认值。
  Future<WindowsDesktopSettings> _readFromDisk() async {
    var settings = const WindowsDesktopSettings();
    final file = _file;
    if (file != null && await file.exists()) {
      try {
        settings = WindowsDesktopSettings.fromJson(
          jsonDecode(await file.readAsString()),
        );
      } on FormatException {
        settings = const WindowsDesktopSettings();
      } on FileSystemException {
        settings = const WindowsDesktopSettings();
      }
    }
    return settings;
  }

  Future<WindowsDesktopSettings> update(
    WindowsDesktopSettings Function(WindowsDesktopSettings current) change,
  ) {
    final result = _queue.then((_) async {
      final next = change(await _readFromDisk());
      _cache = next;
      final file = _file;
      if (file != null) {
        await file.parent.create(recursive: true);
        final tmp = File('${file.path}.tmp');
        await tmp.writeAsString(jsonEncode(next.toJson()), flush: true);
        if (await file.exists()) await file.delete();
        await tmp.rename(file.path);
      }
      return next;
    });
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }
}
