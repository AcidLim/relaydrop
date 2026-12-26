/// Windows runner 通道：与 client/windows/runner/ 之间的
/// MethodChannel `relaydrop/windows`，与 Linux 的
/// `relaydrop/linux`（linux_window.dart）同构。
///
/// - Dart → runner：托盘（trayShow/traySetTooltip/traySetMenu/
///   trayHide）、通知气泡（notify）、窗口（showWindow/
///   hideWindow/presentWindow/setCloseToTray/quit）、文件选择
///   （pickFiles/pickDirectory）、开机自启（autostartIsEnabled/
///   autostartSetEnabled）、凭据管理器（secureRead/secureWrite/
///   secureDelete）；
/// - runner → Dart：onTrayClicked、onTrayMenuItem（菜单项 id）、
///   onNotificationTap（payload）、onFilesDropped（拖拽路径列表）、
///   onCloseIntercepted（关窗被拦截为最小化到托盘）。
///
/// 全部 Windows 组件共用同一个 [WindowsChannel] 实例：通道的
/// handler 只能注册一份，事件在这里分发成各条 Stream。
/// 非 Windows（或测试注入 enabled=false）时调用静默降级：
/// invoke 返回 null，调用方据此走各自的降级路径。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

final class WindowsChannel {
  WindowsChannel({MethodChannel? channel, bool? enabled})
      : _channel = channel ?? const MethodChannel('relaydrop/windows'),
        enabled = enabled ?? Platform.isWindows {
    if (this.enabled) {
      _channel.setMethodCallHandler(_handleCall);
    }
  }

  final MethodChannel _channel;

  /// 本机是否真的走 Windows runner（测试可强制开/关）。
  final bool enabled;

  final _trayClicked = StreamController<void>.broadcast();
  final _trayMenuItem = StreamController<String>.broadcast();
  final _notificationTap = StreamController<String>.broadcast();
  final _filesDropped = StreamController<List<String>>.broadcast();
  final _closeIntercepted = StreamController<void>.broadcast();

  Stream<void> get onTrayClicked => _trayClicked.stream;
  Stream<String> get onTrayMenuItem => _trayMenuItem.stream;
  Stream<String> get onNotificationTap => _notificationTap.stream;
  Stream<List<String>> get onFilesDropped => _filesDropped.stream;
  Stream<void> get onCloseIntercepted => _closeIntercepted.stream;

  Future<void> _handleCall(MethodCall call) async {
    switch (call.method) {
      case 'onTrayClicked':
        _trayClicked.add(null);
      case 'onTrayMenuItem':
        final id = call.arguments;
        if (id is String) _trayMenuItem.add(id);
      case 'onNotificationTap':
        final payload = call.arguments;
        _notificationTap.add(payload is String ? payload : '');
      case 'onFilesDropped':
        final paths = (call.arguments as List?)?.whereType<String>().toList() ??
            const <String>[];
        if (paths.isNotEmpty) _filesDropped.add(paths);
      case 'onCloseIntercepted':
        _closeIntercepted.add(null);
    }
  }

  /// 调用 runner 方法。未启用、runner 未实现（旧版本/测试环境）
  /// 或 runner 报错时返回 null 且不抛错——桌面能力缺失只能降级，
  /// 不能拖垮主流程。需要区分「取消」与「不可用」的调用方
  /// （文件选择）用 [invokeStrict]。
  Future<T?> invoke<T>(String method, [Object? arguments]) async {
    if (!enabled) return null;
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// 同 [invoke]，但 runner 明确报错时把 [PlatformException]
  /// 抛给调用方（文件选择靠它区分用户取消与对话框不可用）。
  Future<T?> invokeStrict<T>(String method, [Object? arguments]) async {
    if (!enabled) return null;
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      return null;
    }
  }

  Future<void> dispose() async {
    if (enabled) _channel.setMethodCallHandler(null);
    await _trayClicked.close();
    await _trayMenuItem.close();
    await _notificationTap.close();
    await _filesDropped.close();
    await _closeIntercepted.close();
  }
}
