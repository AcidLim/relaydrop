/// 后台保活接口（Android 前台服务等）。
library;

/// 一次保活租约。传输期间持有，结束时 [release]。
abstract interface class BackgroundLease {
  Future<void> release();
}

/// 请求系统在后台保活进程（长传输期间）。
///
/// 桌面平台通常不需要，[isSupported] 为 false 且 [acquire]
/// 返回一个空操作租约，调用方无需分支判断。
abstract interface class BackgroundKeeper {
  bool get isSupported;

  /// 申请保活；[reason] 用于前台服务通知文案（如「正在发送 3 个文件」）。
  Future<BackgroundLease> acquire(String reason);
}
