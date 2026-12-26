/// 进程启动参数（main 写入，composition root 读取）。
///
/// --hidden / --silent：静默启动（开机自启项带此参数），
/// 窗口不弹出、只进托盘；托盘不可用时集成层降级为正常
/// 显示，避免窗口藏到找不回来的地方。手动启动不带参数，
/// 正常显示。
library;

abstract final class StartupArgs {
  static bool startHidden = false;

  static void parse(List<String> args) {
    startHidden = args.contains('--hidden') || args.contains('--silent');
  }
}
