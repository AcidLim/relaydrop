/// 跟随系统主题色：强调色解析与种子色选择逻辑。
library;

import 'package:design_system/design_system.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:relaydrop_client/app/system_accent.dart';

void main() {
  group('Linux 强调色解析', () {
    test('KDE kdeglobals AccentColor', () {
      const content = '[General]\nAccentColor=61,174,233\n';
      expect(parseKdeAccentColor(content), const Color(0xFF3DAEE9));
      expect(parseKdeAccentColor('[General]\n'), isNull);
      expect(parseKdeAccentColor('AccentColor=300,0,0'), isNull);
    });

    test('GTK CSS accent_color', () {
      expect(
        parseGtkAccentColor('@define-color accent_color #cba6f7;'),
        const Color(0xFFCBA6F7),
      );
      expect(
        parseGtkAccentColor('@define-color accent_bg_color #1e66f5;'),
        const Color(0xFF1E66F5),
      );
      expect(
          parseGtkAccentColor('@define-color window_bg_color #fff;'), isNull);
    });

    test('GNOME accent-color 名称', () {
      expect(gnomeAccentColor("'purple'\n"), const Color(0xFF9141AC));
      expect(gnomeAccentColor("'blue'"), const Color(0xFF3584E4));
      expect(gnomeAccentColor("'unknown'"), isNull);
    });
  });

  group('种子色选择', () {
    const system = Color(0xFF9141AC);

    test('开关开且有系统色 → 系统色', () {
      expect(
        effectiveSeedColor(followSystem: true, systemAccent: system),
        system,
      );
    });

    test('开关关 → 品牌色（null）', () {
      expect(
        effectiveSeedColor(followSystem: false, systemAccent: system),
        isNull,
      );
    });

    test('取不到系统色 → 品牌色（null）', () {
      expect(
        effectiveSeedColor(followSystem: true, systemAccent: null),
        isNull,
      );
    });

    test('系统种子色改变配色，品牌色保持原样', () {
      final brand = RdTheme.light();
      final followed = RdTheme.light(seedColor: system);
      expect(followed.colorScheme.primary, isNot(brand.colorScheme.primary));
      expect(
        RdTheme.dark(seedColor: system).brightness,
        Brightness.dark,
      );
      // 深浅色下 onPrimary 与 primary 对比可读（不相等且亮度差明显）。
      for (final theme in [followed, RdTheme.dark(seedColor: system)]) {
        final scheme = theme.colorScheme;
        expect(
          (scheme.primary.computeLuminance() -
                  scheme.onPrimary.computeLuminance())
              .abs(),
          greaterThan(0.2),
        );
      }
    });
  });
}
