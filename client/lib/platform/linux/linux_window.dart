/// Linux 窗口控制与拖拽接收：与 GTK runner（client/linux/runner/
/// my_application.cc）之间的 MethodChannel `relaydrop/linux`。
///
/// - Dart → runner：showWindow / hideWindow / presentWindow /
///   setCloseToTray / quit；
/// - runner → Dart：onFilesDropped（拖拽文件到窗口，路径列表）、
///   onCloseIntercepted（关窗被拦截为最小化到托盘时通知一声）。
///
/// 非 Linux 或 runner 未实现时所有调用静默无操作。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;

final class LinuxWindowController {
  LinuxWindowController({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('relaydrop/linux') {
    if (Platform.isLinux) {
      _channel.setMethodCallHandler(_handleCall);
    }
  }

  final MethodChannel _channel;

  final _droppedFiles = StreamController<List<String>>.broadcast();
  final _closeIntercepted = StreamController<void>.broadcast();

  /// 拖拽到窗口的文件路径（目录由上层过滤）。
  Stream<List<String>> get onFilesDropped => _droppedFiles.stream;

  /// 关窗被拦截（已最小化到托盘）。
  Stream<void> get onCloseIntercepted => _closeIntercepted.stream;

  Future<void> _handleCall(MethodCall call) async {
    switch (call.method) {
      case 'onFilesDropped':
        final paths = (call.arguments as List?)?.whereType<String>().toList() ??
            const <String>[];
        if (paths.isNotEmpty) _droppedFiles.add(paths);
      case 'onCloseIntercepted':
        _closeIntercepted.add(null);
      case 'onWindowShown':
        // 从托盘恢复：Wayland 下 hide/show 后引擎可能不再
        // 提交新帧导致黑屏，强制刷一帧（runner 侧同时
        // queue_draw，见 my_application.cc redraw_view_cb）。
        WidgetsBinding.instance.scheduleForcedFrame();
    }
  }

  /// 调用 runner 方法；返回是否送达。失败不抛错（降级），
  /// 但调用方能知道没送达——关窗策略这类关键设置不能
  /// 静默丢失，集成层会据此重试。
  Future<bool> _invoke(String method, [Object? arguments]) async {
    if (!Platform.isLinux) return false;
    try {
      await _channel.invokeMethod<void>(method, arguments);
      return true;
    } on MissingPluginException {
      // 旧 runner / 测试环境：静默降级。
      return false;
    } on PlatformException {
      // 窗口操作失败不打扰主流程。
      return false;
    }
  }

  Future<void> showWindow() => _invoke('showWindow');
  Future<void> hideWindow() => _invoke('hideWindow');

  /// 显示并聚焦窗口（托盘点击、通知点击时用）。
  Future<void> presentWindow() => _invoke('presentWindow');

  /// 关窗是否拦截为隐藏到托盘。仅托盘已注册时集成层才会开启。
  /// 返回是否送达 runner，false 时集成层稍后重试。
  Future<bool> setCloseToTray(bool enabled) =>
      _invoke('setCloseToTray', enabled);

  /// 真正退出（托盘菜单「退出」）。
  Future<void> quit() => _invoke('quit');

  Future<void> dispose() async {
    if (Platform.isLinux) _channel.setMethodCallHandler(null);
    await _droppedFiles.close();
    await _closeIntercepted.close();
  }
}
