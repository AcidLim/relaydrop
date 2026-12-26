/// Windows 开机自启：注册表 HKCU\...\CurrentVersion\Run
/// （runner 侧读写，值名 RelayDrop，值为带引号的 exe 路径）。
///
/// 用 HKCU 而非 HKLM：不需要管理员权限，用户在任务管理器
/// 「启动」页也能看到并禁用，与设置页开关互相对账
/// （[isEnabled] 读的就是注册表实际状态）。
library;

import 'package:platform_api/platform_api.dart';

import 'windows_channel.dart';

final class WindowsAutostart implements Autostart {
  WindowsAutostart(this._channel);

  final WindowsChannel _channel;

  @override
  bool get isSupported => _channel.enabled;

  @override
  Future<bool> isEnabled() async {
    return await _channel.invoke<bool>('autostartIsEnabled') ?? false;
  }

  @override
  Future<void> setEnabled(bool enabled) async {
    await _channel.invoke<bool>('autostartSetEnabled', enabled);
  }
}
