/// 开机自启：XDG autostart（freedesktop Desktop Application
/// Autostart Specification）。
///
/// 开启 = 在 `$XDG_CONFIG_HOME/autostart/relaydrop.desktop`
/// 写一份 .desktop；关闭 = 删除该文件。不写 `Hidden=true`
/// 占位文件，避免和用户/桌面环境自己管理的条目打架；
/// 读取时认 `Hidden=true` / `X-GNOME-Autostart-enabled=false`
/// 为已禁用（用户在系统设置里关掉时我们能如实显示）。
library;

import 'dart:io';

import 'package:platform_api/platform_api.dart';

import 'linux_settings.dart';

final class LinuxAutostart implements Autostart {
  LinuxAutostart({
    Directory? configHome,
    String? executablePath,
    this.iconName = 'send-to',
  })  : _configHome = configHome ?? xdgConfigHome(),
        _executablePath = executablePath ?? Platform.resolvedExecutable;

  final Directory? _configHome;
  final String _executablePath;

  /// 图标主题名。仓库暂无正式图标资产，先用系统主题的
  /// send-to；图标落地后改为 relaydrop（见 deploy/linux/）。
  final String iconName;

  @override
  bool get isSupported => _configHome != null;

  File? get _file {
    final home = _configHome;
    if (home == null) return null;
    return File('${home.path}/autostart/relaydrop.desktop');
  }

  @override
  Future<bool> isEnabled() async {
    final file = _file;
    if (file == null || !await file.exists()) return false;
    try {
      final content = await file.readAsString();
      for (final line in content.split('\n')) {
        final trimmed = line.trim();
        if (trimmed == 'Hidden=true' ||
            trimmed == 'X-GNOME-Autostart-enabled=false') {
          return false;
        }
      }
      return true;
    } on FileSystemException {
      return false;
    }
  }

  @override
  Future<void> setEnabled(bool enabled) async {
    final file = _file;
    if (file == null) return;
    if (!enabled) {
      if (await file.exists()) await file.delete();
      return;
    }
    await file.parent.create(recursive: true);
    await file.writeAsString(desktopEntryContent(
      executablePath: _executablePath,
      iconName: iconName,
    ));
  }

  /// 生成 autostart .desktop 内容（纯函数，便于测试）。
  static String desktopEntryContent({
    required String executablePath,
    String iconName = 'send-to',
  }) {
    return '''
[Desktop Entry]
Type=Application
Name=RelayDrop
Comment=自托管多端文件传输
Exec=${quoteExecArgument(executablePath)}
Icon=$iconName
Terminal=false
Categories=Network;FileTransfer;
X-GNOME-Autostart-enabled=true
''';
  }

  /// 按 Desktop Entry 规范引用 Exec 参数：含空格或特殊字符时
  /// 用双引号包裹并转义 `"`、`$`、`` ` ``、`\`。
  static String quoteExecArgument(String argument) {
    if (!argument.contains(RegExp(r'[\s"$`\\]'))) return argument;
    final escaped = argument
        .replaceAll('\\', '\\\\')
        .replaceAll('"', '\\"')
        .replaceAll('\$', '\\\$')
        .replaceAll('`', '\\`');
    return '"$escaped"';
  }
}
