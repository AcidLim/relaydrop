/// Linux 桌面设置持久化（非敏感配置）：接收目录、关窗到托盘。
///
/// 存 `$XDG_CONFIG_HOME/relaydrop/settings.json`（默认
/// `~/.config/relaydrop/settings.json`）。token 等凭证不在这里，
/// 见 linux_secure_storage.dart。
library;

import 'dart:convert';
import 'dart:io';

/// XDG config 目录：优先 XDG_CONFIG_HOME（须为绝对路径），
/// 否则 `~/.config`。找不到 HOME 时返回 null。
Directory? xdgConfigHome({Map<String, String>? environment}) {
  final env = environment ?? Platform.environment;
  final xdg = env['XDG_CONFIG_HOME'];
  if (xdg != null && xdg.startsWith('/')) return Directory(xdg);
  final home = env['HOME'];
  if (home == null || home.isEmpty) return null;
  return Directory('$home/.config');
}

/// 一份 Linux 桌面设置快照。
final class LinuxDesktopSettings {
  const LinuxDesktopSettings({
    this.downloadDirectoryPath,
    this.closeToTray = true,
    this.silentStart = true,
  });

  /// 用户自定义接收目录（绝对路径）；null = 默认
  /// （系统下载目录/RelayDrop，通常即 ~/Downloads/RelayDrop）。
  final String? downloadDirectoryPath;

  /// 关窗口时最小化到托盘（仅托盘可用时生效）。
  /// 默认开：RelayDrop 需要常驻才能及时收到「新文件到达」通知；
  /// 托盘不可用时自动退化为关窗即退出，见 linux_integration.dart。
  final bool closeToTray;

  /// 静默启动：开机自启时只进托盘、不弹窗口（自启项带
  /// --hidden 参数）。默认开；手动启动不受影响。
  final bool silentStart;

  LinuxDesktopSettings copyWith({
    String? downloadDirectoryPath,
    bool clearDownloadDirectory = false,
    bool? closeToTray,
    bool? silentStart,
  }) {
    return LinuxDesktopSettings(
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

  static LinuxDesktopSettings fromJson(Object? raw) {
    if (raw is! Map) return const LinuxDesktopSettings();
    final dir = raw['download_directory'];
    return LinuxDesktopSettings(
      downloadDirectoryPath: dir is String && dir.startsWith('/') ? dir : null,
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
final class LinuxSettingsStore {
  LinuxSettingsStore({Directory? configHome})
    : _configHome = configHome ?? xdgConfigHome();

  final Directory? _configHome;

  LinuxDesktopSettings? _cache;
  Future<void> _queue = Future<void>.value();

  File? get _file {
    final home = _configHome;
    if (home == null) return null;
    return File('${home.path}/relaydrop/settings.json');
  }

  Future<LinuxDesktopSettings> load() async {
    final cached = _cache;
    if (cached != null) return cached;
    return _cache = await _readFromDisk();
  }

  /// 直接读磁盘（不走缓存）：多个 store 实例并存时，
  /// update 以磁盘最新值为准，避免旧缓存把别的实例
  /// 刚保存的开关状态覆盖回默认值。
  Future<LinuxDesktopSettings> _readFromDisk() async {
    var settings = const LinuxDesktopSettings();
    final file = _file;
    if (file != null && await file.exists()) {
      try {
        settings = LinuxDesktopSettings.fromJson(
          jsonDecode(await file.readAsString()),
        );
      } on FormatException {
        settings = const LinuxDesktopSettings();
      } on FileSystemException {
        settings = const LinuxDesktopSettings();
      }
    }
    return settings;
  }

  Future<LinuxDesktopSettings> update(
    LinuxDesktopSettings Function(LinuxDesktopSettings current) change,
  ) {
    final result = _queue.then((_) async {
      final next = change(await _readFromDisk());
      _cache = next;
      final file = _file;
      if (file != null) {
        await file.parent.create(recursive: true);
        final tmp = File('${file.path}.tmp');
        await tmp.writeAsString(jsonEncode(next.toJson()), flush: true);
        await tmp.rename(file.path);
      }
      return next;
    });
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }
}
