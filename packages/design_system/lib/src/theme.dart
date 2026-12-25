/// 主题装配：深/浅色，简洁工具风。
library;

import 'package:material_ui/material_ui.dart';

import 'tokens.dart';

abstract final class RdTheme {
  /// [seedColor] 为系统强调色时整套配色跟随系统；null 用品牌色。
  static ThemeData light({Color? seedColor}) =>
      _base(Brightness.light, seedColor);

  static ThemeData dark({Color? seedColor}) =>
      _base(Brightness.dark, seedColor);

  static ThemeData _base(Brightness brightness, Color? seedColor) {
    final scheme = ColorScheme.fromSeed(
      seedColor: seedColor ?? RdColors.seed,
      brightness: brightness,
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: scheme.surface,
      cardTheme: CardThemeData(
        elevation: 0,
        color: scheme.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(RdRadius.md),
          side: BorderSide(color: scheme.outlineVariant),
        ),
        margin: EdgeInsets.zero,
      ),
      inputDecorationTheme: InputDecorationTheme(
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(RdRadius.sm),
        ),
        filled: true,
        fillColor: scheme.surfaceContainerLow,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: scheme.surfaceContainer,
        indicatorColor: scheme.secondaryContainer,
      ),
      navigationRailTheme: NavigationRailThemeData(
        backgroundColor: scheme.surfaceContainer,
        indicatorColor: scheme.secondaryContainer,
      ),
    );
  }
}
