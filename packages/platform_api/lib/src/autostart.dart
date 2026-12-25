/// 开机自启接口（Linux 桌面等）。
library;

/// 开机自启开关。不支持的平台 [isSupported] 为 false，
/// 设置页据此隐藏或禁用该项（走接口探测，不写平台分支）。
/// 实现由 T09 提供。
abstract interface class Autostart {
  bool get isSupported;

  Future<bool> isEnabled();

  Future<void> setEnabled(bool enabled);
}
