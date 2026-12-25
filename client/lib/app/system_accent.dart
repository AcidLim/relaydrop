/// 跟随系统主题色：取系统强调色作 Material 3 种子色，取不到回退品牌色。
///
/// - Android：经平台通道读系统动态取色（Material You，
///   API 31+ 的 system_accent1 色板），不加第三方依赖。
/// - Linux：依次读 KDE kdeglobals 的 AccentColor、GTK CSS 的
///   accent_color、GNOME gsettings 的 accent-color 名称。
/// - 其他平台/取不到：null，调用方回退品牌种子色。
library;

import 'dart:io';

import 'package:flutter/services.dart';

const _channel = MethodChannel('com.relaydrop/platform');

/// 取系统强调色；任何失败都返回 null（回退品牌色），不抛错。
Future<Color?> fetchSystemAccentColor() async {
  try {
    if (Platform.isAndroid) {
      final value = await _channel.invokeMethod<int>('getSystemAccentColor');
      return value == null ? null : Color(value);
    }
    if (Platform.isLinux) return await _linuxAccentColor();
  } catch (_) {
    return null;
  }
  return null;
}

Future<Color?> _linuxAccentColor() async {
  final home = Platform.environment['HOME'];
  if (home != null) {
    // KDE / 部分桌面：kdeglobals [General] AccentColor=r,g,b
    final kde = await _readFile('$home/.config/kdeglobals');
    final fromKde = kde == null ? null : parseKdeAccentColor(kde);
    if (fromKde != null) return fromKde;
    // GTK 主题（含 matugen 等生成的配色）：@define-color accent_color #rrggbb;
    for (final path in [
      '$home/.config/gtk-4.0/gtk.css',
      '$home/.config/gtk-3.0/gtk.css',
    ]) {
      final css = await _readFile(path);
      final fromCss = css == null ? null : parseGtkAccentColor(css);
      if (fromCss != null) return fromCss;
    }
  }
  // GNOME：gsettings accent-color 是颜色名（blue/teal/...）。
  try {
    final result = await Process.run('gsettings', [
      'get',
      'org.gnome.desktop.interface',
      'accent-color',
    ]).timeout(const Duration(seconds: 2));
    if (result.exitCode == 0) {
      return gnomeAccentColor('${result.stdout}');
    }
  } catch (_) {
    // 没有 gsettings 就回退品牌色。
  }
  return null;
}

Future<String?> _readFile(String path) async {
  try {
    return await File(path).readAsString();
  } catch (_) {
    return null;
  }
}

/// 解析 kdeglobals 里的 `AccentColor=r,g,b`。
Color? parseKdeAccentColor(String content) {
  final match = RegExp(
    r'^\s*AccentColor\s*=\s*(\d{1,3})\s*,\s*(\d{1,3})\s*,\s*(\d{1,3})',
    multiLine: true,
  ).firstMatch(content);
  if (match == null) return null;
  final parts = [for (var i = 1; i <= 3; i++) int.parse(match.group(i)!)];
  if (parts.any((v) => v > 255)) return null;
  return Color.fromARGB(255, parts[0], parts[1], parts[2]);
}

/// 解析 GTK CSS 里的 `@define-color accent_color #rrggbb;`
/// （也认 accent_bg_color）。
Color? parseGtkAccentColor(String content) {
  final match = RegExp(
    r'@define-color\s+accent(?:_bg)?_color\s+#([0-9a-fA-F]{6})\b',
  ).firstMatch(content);
  if (match == null) return null;
  return Color(0xFF000000 | int.parse(match.group(1)!, radix: 16));
}

/// GNOME accent-color 名称 → 官方强调色值。
Color? gnomeAccentColor(String raw) {
  final name = raw.trim().replaceAll("'", '').toLowerCase();
  const colors = {
    'blue': Color(0xFF3584E4),
    'teal': Color(0xFF2190A4),
    'green': Color(0xFF3A944A),
    'yellow': Color(0xFFC88800),
    'orange': Color(0xFFED5B00),
    'red': Color(0xFFE62D42),
    'pink': Color(0xFFD56199),
    'purple': Color(0xFF9141AC),
    'slate': Color(0xFF6F8396),
  };
  return colors[name];
}

/// 主题种子色选择：开关开且取到系统色 → 系统色；否则 null（品牌色）。
Color? effectiveSeedColor({required bool followSystem, Color? systemAccent}) {
  return followSystem ? systemAccent : null;
}
