/// Windows 系统托盘：Shell_NotifyIcon（runner 侧实现）。
///
/// 与 Linux 不同，Windows 托盘是系统标配，不需要探测桌面环境；
/// [show] 成功（runner 返回 true）即视为已注册，关窗到托盘
/// 策略据此开启。runner 不可用时 [isSupported] 为 false，
/// 集成层退化为关窗即退出，与 Linux 降级语义一致。
library;

import 'dart:async';

import 'package:platform_api/platform_api.dart';

import 'windows_channel.dart';

final class WindowsTray implements Tray {
  WindowsTray(this._channel);

  final WindowsChannel _channel;

  bool _registered = false;

  /// 托盘图标是否已真正注册到系统托盘。
  bool get isRegistered => _registered;

  @override
  bool get isSupported => _channel.enabled && _registered;

  static List<Map<String, Object?>> _menuArgs(List<TrayMenuItem> menu) => [
        for (final item in menu)
          {'id': item.id, 'label': item.label, 'enabled': item.enabled},
      ];

  @override
  Future<void> show({
    required String tooltip,
    List<TrayMenuItem> menu = const [],
  }) async {
    final ok = await _channel.invoke<bool>('trayShow', {
      'tooltip': tooltip,
      'menu': _menuArgs(menu),
    });
    _registered = ok ?? false;
  }

  @override
  Future<void> setTooltip(String tooltip) async {
    await _channel.invoke<bool>('traySetTooltip', tooltip);
  }

  @override
  Future<void> setMenu(List<TrayMenuItem> menu) async {
    await _channel.invoke<bool>('traySetMenu', _menuArgs(menu));
  }

  @override
  Future<void> hide() async {
    await _channel.invoke<bool>('trayHide');
    _registered = false;
  }

  @override
  Stream<void> get onClicked => _channel.onTrayClicked;

  @override
  Stream<String> get onMenuItemSelected => _channel.onTrayMenuItem;

  Future<void> dispose() => hide();
}
