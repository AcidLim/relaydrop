/// 共享的 session D-Bus 连接与能力探测小工具。
///
/// 托盘（StatusNotifier）、通知（freedesktop Notifications）、
/// 文件选择（XDG portal）共用一条连接。所有探测都带超时、
/// 失败即降级：桌面环境千差万别，拿不到能力时不报错、
/// 不刷日志，退化为普通窗口模式（AGENT.md §7）。
library;

import 'dart:async';

import 'package:dbus/dbus.dart';

/// 进程内共享的 session bus。测试可注入自己的 [DBusClient]
/// （连到假总线），生产走 [LinuxDBus.session]。
final class LinuxDBus {
  LinuxDBus(this.client);

  final DBusClient client;

  static LinuxDBus? _shared;

  /// 共享实例；连不上 session bus（如无桌面会话）时返回 null。
  static LinuxDBus? session() {
    final existing = _shared;
    if (existing != null) return existing;
    try {
      return _shared = LinuxDBus(DBusClient.session());
    } catch (_) {
      return null;
    }
  }

  /// 某个 well-known name 是否有提供者（能力探测）。
  /// 超时/出错一律视为不可用。
  Future<bool> nameHasOwner(
    String name, {
    Duration timeout = const Duration(seconds: 2),
  }) async {
    try {
      return await client.nameHasOwner(name).timeout(timeout);
    } catch (_) {
      return false;
    }
  }
}
