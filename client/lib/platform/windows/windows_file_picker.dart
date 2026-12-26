/// Windows 文件选择：系统文件对话框（IFileOpenDialog，
/// runner 侧实现）。对话框不可用时降级为 T07 的路径填写
/// 选择器 [fallback]；用户点取消返回空列表（不降级弹窗）。
library;

import 'package:flutter/services.dart' show PlatformException;
import 'package:platform_api/platform_api.dart';

import '../local_files.dart';
import 'windows_channel.dart';

final class WindowsFilePicker implements FilePicker {
  WindowsFilePicker(
      {required WindowsChannel channel, required FilePicker fallback})
      : _channel = channel,
        _fallback = fallback;

  final WindowsChannel _channel;
  final FilePicker _fallback;

  @override
  Future<List<FileSource>> pickFiles({bool allowMultiple = true}) async {
    final List<String>? paths;
    try {
      paths = await _channel.invokeStrict<List<Object?>>(
        'pickFiles',
        {'allowMultiple': allowMultiple},
      ).then((value) => value?.whereType<String>().toList());
    } on PlatformException {
      return _fallback.pickFiles(allowMultiple: allowMultiple);
    }
    if (paths == null) {
      // runner 未实现/非 Windows：降级路径填写。
      return _fallback.pickFiles(allowMultiple: allowMultiple);
    }
    final sources = <FileSource>[];
    for (final path in paths) {
      try {
        sources.add(await LocalFileSource.fromPath(path));
      } catch (_) {
        // 选完又被删/无权限：跳过该文件，其余照常。
      }
    }
    return sources;
  }

  /// 弹系统目录选择器选接收目录；取消或不可用返回 null。
  Future<String?> pickDirectory() async {
    try {
      return await _channel.invokeStrict<String>('pickDirectory');
    } on PlatformException {
      return null;
    }
  }
}
