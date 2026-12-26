/// 外观设置持久化（主题模式 + 是否跟随系统主题色）。
///
/// 全平台共用一份：存应用支持目录下
/// `relaydrop/appearance.json`。此前这两个开关只活在内存
/// provider 里，彻底退出再打开就变回默认（主题色默认开、
/// 主题模式默认跟随系统），本文件补上落盘。
library;

import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

/// 一份外观设置快照。
final class AppearanceSettings {
  const AppearanceSettings({
    this.themeMode = ThemeMode.system,
    this.followSystemColor = true,
  });

  final ThemeMode themeMode;

  /// 是否跟随系统主题色（默认开；关掉用品牌色）。
  final bool followSystemColor;

  AppearanceSettings copyWith({ThemeMode? themeMode, bool? followSystemColor}) {
    return AppearanceSettings(
      themeMode: themeMode ?? this.themeMode,
      followSystemColor: followSystemColor ?? this.followSystemColor,
    );
  }

  Map<String, Object?> toJson() => {
    'theme_mode': themeMode.name,
    'follow_system_color': followSystemColor,
  };

  static AppearanceSettings fromJson(Object? raw) {
    if (raw is! Map) return const AppearanceSettings();
    final mode = ThemeMode.values.where((m) => m.name == raw['theme_mode']);
    return AppearanceSettings(
      themeMode: mode.isEmpty ? ThemeMode.system : mode.first,
      followSystemColor: raw['follow_system_color'] is bool
          ? raw['follow_system_color'] as bool
          : true,
    );
  }
}

/// 设置文件读写：原子写（临时文件 + rename），损坏时按默认处理。
/// 目录解析可注入，测试用临时目录。
final class AppearanceSettingsStore {
  AppearanceSettingsStore({Future<Directory> Function()? directoryResolver})
    : _directoryResolver = directoryResolver ?? _defaultDirectory;

  final Future<Directory> Function() _directoryResolver;

  AppearanceSettings? _cache;
  Future<void> _queue = Future<void>.value();

  static Future<Directory> _defaultDirectory() async {
    final support = await getApplicationSupportDirectory();
    return Directory('${support.path}/relaydrop');
  }

  Future<File> get _file async =>
      File('${(await _directoryResolver()).path}/appearance.json');

  Future<AppearanceSettings> load() async {
    final cached = _cache;
    if (cached != null) return cached;
    return _cache = await _readFromDisk();
  }

  /// 直接读磁盘（不走缓存）：多个 store 实例并存时，
  /// update 以磁盘最新值为准，避免旧缓存把别的实例
  /// 刚保存的开关状态覆盖回默认值（同桌面设置 PR #32）。
  Future<AppearanceSettings> _readFromDisk() async {
    try {
      final file = await _file;
      if (await file.exists()) {
        return AppearanceSettings.fromJson(
          jsonDecode(await file.readAsString()),
        );
      }
    } on FormatException {
      // 损坏按默认处理，下次保存会覆盖。
    } on FileSystemException {
      // 读不到按默认处理。
    } catch (_) {
      // 目录解析失败（如 path_provider 插件不可用，CI
      // widget 测试环境）同样按默认处理：外观设置读不到
      // 绝不能让 App 启动/测试崩掉。
    }
    return const AppearanceSettings();
  }

  Future<AppearanceSettings> update(
    AppearanceSettings Function(AppearanceSettings current) change,
  ) {
    final result = _queue.then((_) async {
      final next = change(await _readFromDisk());
      _cache = next;
      try {
        final file = await _file;
        await file.parent.create(recursive: true);
        final tmp = File('${file.path}.tmp');
        await tmp.writeAsString(jsonEncode(next.toJson()), flush: true);
        await tmp.rename(file.path);
      } catch (_) {
        // 落盘失败（目录不可用等）保留内存状态，不抛错
        // 拖垮设置页；下次保存再试。
      }
      return next;
    });
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }
}
