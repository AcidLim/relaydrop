/// 系统托盘接口（Linux 桌面等）。
library;

/// 托盘菜单项。
final class TrayMenuItem {
  const TrayMenuItem({
    required this.id,
    required this.label,
    this.enabled = true,
  });

  /// 点击时通过 [Tray.onMenuItemSelected] 回传的 ID。
  final String id;

  final String label;
  final bool enabled;
}

/// 系统托盘。不同桌面环境支持不一（见 AGENT.md §7）：
/// 不支持时 [isSupported] 为 false，调用方退化为普通窗口 + 通知，
/// 不得因此崩溃。实现由 T09 提供（含能力探测与降级）。
abstract interface class Tray {
  bool get isSupported;

  Future<void> show({
    required String tooltip,
    List<TrayMenuItem> menu = const [],
  });

  Future<void> setTooltip(String tooltip);

  Future<void> setMenu(List<TrayMenuItem> menu);

  Future<void> hide();

  /// 用户点击托盘图标本体。
  Stream<void> get onClicked;

  /// 用户选中某个菜单项，发出其 [TrayMenuItem.id]。
  Stream<String> get onMenuItemSelected;
}
