/// Windows 本地通知：托盘气泡（Shell_NotifyIcon 的 NIF_INFO，
/// runner 侧实现，Windows 10/11 会进通知中心）。
///
/// 取舍说明：不用 WinRT Toast——那需要 AppUserModelID 注册与
/// 快捷方式落盘，未打包（zip 绿色版）时不可靠；托盘气泡在
/// 绿色版下开箱可用，代价是样式由系统决定、[cancel] 无法
/// 撤回已弹出的气泡（同 id 重发会覆盖内容，满足去重语义）。
/// 点击气泡时 runner 回传 payload，走 [onTap]。
library;

import 'dart:async';

import 'package:platform_api/platform_api.dart';

import 'windows_channel.dart';

final class WindowsNotifier implements Notifier {
  WindowsNotifier(this._channel);

  final WindowsChannel _channel;

  @override
  bool get isSupported => _channel.enabled;

  /// Windows 托盘气泡不需要运行时权限（用户可在系统设置里
  /// 整体关掉通知，那时气泡静默不弹，属系统级选择）。
  @override
  Future<bool> requestPermission() async => _channel.enabled;

  @override
  Future<void> show(NotificationRequest request) async {
    await _channel.invoke<bool>('notify', {
      'title': request.title,
      'body': request.body,
      'payload': request.payload ?? '',
    });
  }

  /// 气泡弹出后无法撤回；同 id 重发覆盖。空操作是明示取舍，
  /// 不是漏实现（见文件头说明）。
  @override
  Future<void> cancel(String id) async {}

  @override
  Stream<String> get onTap => _channel.onNotificationTap;

  Future<void> dispose() async {}
}
