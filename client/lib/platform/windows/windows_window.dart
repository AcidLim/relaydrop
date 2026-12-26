/// Windows 窗口控制与拖拽接收（runner 侧实现，与
/// linux_window.dart 的 LinuxWindowController 同构）。
library;

import 'dart:async';

import 'windows_channel.dart';

final class WindowsWindowController {
  WindowsWindowController(this._channel);

  final WindowsChannel _channel;

  /// 拖拽到窗口的文件路径（目录由上层过滤）。
  Stream<List<String>> get onFilesDropped => _channel.onFilesDropped;

  /// 关窗被拦截（已最小化到托盘）。
  Stream<void> get onCloseIntercepted => _channel.onCloseIntercepted;

  Future<void> showWindow() async {
    await _channel.invoke<bool>('showWindow');
  }

  Future<void> hideWindow() async {
    await _channel.invoke<bool>('hideWindow');
  }

  /// 显示并聚焦窗口（托盘点击、通知点击时用）。
  Future<void> presentWindow() async {
    await _channel.invoke<bool>('presentWindow');
  }

  /// 关窗是否拦截为隐藏到托盘。仅托盘已注册时集成层才会开启。
  /// 返回是否送达 runner，false 时集成层稍后重试。
  Future<bool> setCloseToTray(bool enabled) async {
    return await _channel.invoke<bool>('setCloseToTray', enabled) ?? false;
  }

  /// 真正退出（托盘菜单「退出」）。
  Future<void> quit() async {
    await _channel.invoke<bool>('quit');
  }

  Future<void> dispose() async {}
}
