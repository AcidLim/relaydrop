/// Linux 平台实现入口（T09）：托盘、拖拽、通知、开机自启、
/// portal 文件选择、Secret Service token 存储、接收目录设置。
///
/// composition root 在 Linux 上注入这里的实现，非 Linux 平台
/// 用本文件的 Unsupported* 无操作实现（设置页据 isSupported
/// 隐藏对应项，业务代码不写平台分支）。
library;

import 'dart:async';

import 'package:platform_api/platform_api.dart';

export 'linux_autostart.dart';
export 'linux_dbus.dart';
export 'linux_file_picker.dart';
export 'linux_integration.dart';
export 'linux_notifier.dart';
export 'linux_secure_storage.dart';
export 'linux_settings.dart';
export 'linux_tray.dart';
export 'linux_window.dart';

/// 不支持托盘的平台（Android 等）的无操作实现。
final class UnsupportedTray implements Tray {
  const UnsupportedTray();

  @override
  bool get isSupported => false;

  @override
  Future<void> show({
    required String tooltip,
    List<TrayMenuItem> menu = const [],
  }) async {}

  @override
  Future<void> setTooltip(String tooltip) async {}

  @override
  Future<void> setMenu(List<TrayMenuItem> menu) async {}

  @override
  Future<void> hide() async {}

  @override
  Stream<void> get onClicked => const Stream.empty();

  @override
  Stream<String> get onMenuItemSelected => const Stream.empty();
}

/// 不支持桌面通知的平台的无操作实现（Android 通知由 T08 提供）。
final class UnsupportedNotifier implements Notifier {
  const UnsupportedNotifier();

  @override
  bool get isSupported => false;

  @override
  Future<bool> requestPermission() async => false;

  @override
  Future<void> show(NotificationRequest request) async {}

  @override
  Future<void> cancel(String id) async {}

  @override
  Stream<String> get onTap => const Stream.empty();
}

/// 不支持开机自启的平台的无操作实现。
final class UnsupportedAutostart implements Autostart {
  const UnsupportedAutostart();

  @override
  bool get isSupported => false;

  @override
  Future<bool> isEnabled() async => false;

  @override
  Future<void> setEnabled(bool enabled) async {}
}
