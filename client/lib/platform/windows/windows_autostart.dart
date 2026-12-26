/// Windows 开机自启：注册表 HKCU\...\CurrentVersion\Run
/// （runner 侧读写，值名 RelayDrop，值为带引号的 exe 路径）。
///
/// 用 HKCU 而非 HKLM：不需要管理员权限，用户在任务管理器
/// 「启动」页也能看到并禁用，与设置页开关互相对账
/// （[isEnabled] 读的就是注册表实际状态）。
library;

import 'package:platform_api/platform_api.dart';

import 'windows_channel.dart';
import 'windows_settings.dart';

final class WindowsAutostart implements Autostart {
  WindowsAutostart(this._channel, {WindowsSettingsStore? settings})
      : _settings = settings ?? WindowsSettingsStore();

  final WindowsChannel _channel;
  final WindowsSettingsStore _settings;

  @override
  bool get isSupported => _channel.enabled;

  @override
  Future<bool> isEnabled() async {
    return await _channel.invoke<bool>('autostartIsEnabled') ?? false;
  }

  @override
  Future<void> setEnabled(bool enabled) async {
    // 静默启动时注册表命令带 --hidden（runner 侧拼参数）。
    final silent = (await _settings.load()).silentStart;
    await _channel.invoke<bool>('autostartSetEnabled', {
      'enabled': enabled,
      'silent': silent,
    });
  }
}
