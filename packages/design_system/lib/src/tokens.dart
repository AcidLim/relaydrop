/// 设计令牌：颜色、间距、圆角、断点。
///
/// 全平台共享同一套视觉语言；布局自适应（底部导航/侧边栏）由
/// features 层按 [RdBreakpoints] 切换，不写平台判断分支。
library;

import 'package:material_ui/material_ui.dart';

/// 语义颜色。表面/文本等中性色走 Material [ColorScheme]（深浅色自动适配），
/// 这里只放跨主题稳定的语义色与品牌种子色。
abstract final class RdColors {
  /// 品牌种子色（Material 3 由它生成整套深/浅色方案）。
  static const Color seed = Color(0xFF1F6FEB);

  /// 设备在线。
  static const Color online = Color(0xFF2DA44E);

  /// 设备离线（中性灰，深浅色下都可读）。
  static const Color offline = Color(0xFF8B949E);

  /// 警告（如明文 HTTP 连接）。
  static const Color warning = Color(0xFFD29922);
}

/// 间距令牌（4 的倍数）。
abstract final class RdSpacing {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 16;
  static const double lg = 24;
  static const double xl = 32;
  static const double xxl = 48;
}

/// 圆角令牌。
abstract final class RdRadius {
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double pill = 999;
}

/// 布局断点：宽度小于 [compact] 用底部导航，否则侧边导航栏。
abstract final class RdBreakpoints {
  static const double compact = 720;

  /// 内容区最大宽度（宽屏下不无限拉伸）。
  static const double contentMaxWidth = 880;
}
