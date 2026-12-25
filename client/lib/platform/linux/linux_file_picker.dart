/// 文件选择：XDG Desktop Portal（org.freedesktop.portal.FileChooser），
/// Wayland 下的等效原生方案——由桌面环境弹系统对话框，
/// 不依赖 GTK 文件选择器在沙盒/合成器下的表现。
///
/// portal 不可用（无 xdg-desktop-portal、调用失败）时降级为
/// T07 的路径填写选择器 [fallback]，保证任何桌面都能选文件。
/// 用户在 portal 对话框点取消时返回空列表（不降级弹窗打扰）。
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dbus/dbus.dart';
import 'package:platform_api/platform_api.dart';

import '../local_files.dart';
import 'linux_dbus.dart';

const String _portalName = 'org.freedesktop.portal.Desktop';
const String _portalPath = '/org/freedesktop/portal/desktop';
const String _fileChooserInterface = 'org.freedesktop.portal.FileChooser';
const String _requestInterface = 'org.freedesktop.portal.Request';

final class LinuxPortalFilePicker implements FilePicker {
  LinuxPortalFilePicker({
    required FilePicker fallback,
    LinuxDBus? bus,
  })  : _fallback = fallback,
        _bus = bus ?? LinuxDBus.session();

  final FilePicker _fallback;
  final LinuxDBus? _bus;
  final _random = Random();

  @override
  Future<List<FileSource>> pickFiles({bool allowMultiple = true}) async {
    final uris = await _openFile(
      title: '选择要发送的文件',
      multiple: allowMultiple,
      directory: false,
    );
    if (uris == null) {
      // portal 不可用：降级路径填写。
      return _fallback.pickFiles(allowMultiple: allowMultiple);
    }
    final sources = <FileSource>[];
    for (final uri in uris) {
      final path = fileUriToPath(uri);
      if (path == null) continue;
      try {
        sources.add(await LocalFileSource.fromPath(path));
      } on ArgumentError {
        // 选中的是目录/已删除文件：跳过，不整批失败。
        continue;
      }
    }
    return sources;
  }

  /// 选择接收目录（设置页用）。portal 不可用或用户取消返回 null，
  /// 调用方保持原目录不变。
  Future<String?> pickDirectory() async {
    final uris = await _openFile(
      title: '选择接收目录',
      multiple: false,
      directory: true,
    );
    if (uris == null || uris.isEmpty) return null;
    final path = fileUriToPath(uris.first);
    if (path == null) return null;
    final stat = await FileStat.stat(path);
    return stat.type == FileSystemEntityType.directory ? path : null;
  }

  /// 调 portal OpenFile。返回 URI 列表；用户取消返回空列表；
  /// portal 不可用/出错返回 null（调用方决定降级）。
  Future<List<String>?> _openFile({
    required String title,
    required bool multiple,
    required bool directory,
  }) async {
    final bus = _bus;
    if (bus == null) return null;
    if (!await bus.nameHasOwner(_portalName)) return null;

    // handle_token 决定 Request 对象路径：
    // /org/freedesktop/portal/desktop/request/<sender>/<token>
    // sender 为唯一名去掉 ':'、'.' 换 '_'。先订阅 Response
    // 再发调用，避免对话框秒关时错过信号。
    final token =
        'relaydrop_${DateTime.now().microsecondsSinceEpoch}_${_random.nextInt(1 << 30)}';
    final uniqueName = await _uniqueName(bus);
    if (uniqueName == null) return null;
    final sender = uniqueName.substring(1).replaceAll('.', '_');
    final requestPath =
        '/org/freedesktop/portal/desktop/request/$sender/$token';

    final completer = Completer<List<String>?>();
    final subscription = DBusSignalStream(
      bus.client,
      interface: _requestInterface,
      name: 'Response',
      path: DBusObjectPath(requestPath),
    ).listen((signal) {
      if (completer.isCompleted) return;
      if (signal.values.length < 2) {
        completer.complete(null);
        return;
      }
      final response = signal.values[0].asUint32();
      if (response != 0) {
        // 1 = 用户取消，2 = 其他错误。取消返回空（不降级），
        // 错误返回 null（降级）。
        completer.complete(response == 1 ? const [] : null);
        return;
      }
      final results = signal.values[1].asStringVariantDict();
      final urisValue = results['uris'];
      completer.complete(
        urisValue == null
            ? const []
            : urisValue.asStringArray().toList(),
      );
    }, onError: (_) {
      if (!completer.isCompleted) completer.complete(null);
    });

    try {
      final portal = DBusRemoteObject(
        bus.client,
        name: _portalName,
        path: DBusObjectPath(_portalPath),
      );
      await portal
          .callMethod(
            _fileChooserInterface,
            'OpenFile',
            [
              const DBusString(''),
              DBusString(title),
              DBusDict.stringVariant({
                'handle_token': DBusString(token),
                'multiple': DBusBoolean(multiple),
                'directory': DBusBoolean(directory),
                'modal': const DBusBoolean(true),
              }),
            ],
            replySignature: DBusSignature('o'),
          )
          .timeout(const Duration(seconds: 5));
    } catch (_) {
      await subscription.cancel();
      return null;
    }

    try {
      // 用户可能在对话框里停留很久，给足时间；超时按取消处理。
      return await completer.future
          .timeout(const Duration(minutes: 10), onTimeout: () => const []);
    } finally {
      await subscription.cancel();
    }
  }

  Future<String?> _uniqueName(LinuxDBus bus) async {
    try {
      // nameHasOwner 调用已触发连接与 Hello，uniqueName 应已就绪。
      final name = bus.client.uniqueName;
      return name.isEmpty ? null : name;
    } catch (_) {
      return null;
    }
  }

  /// file:// URI → 本地路径（百分号解码）。非 file URI 返回 null。
  static String? fileUriToPath(String uri) {
    final parsed = Uri.tryParse(uri);
    if (parsed == null || parsed.scheme != 'file') return null;
    try {
      return parsed.toFilePath();
    } on UnsupportedError {
      return null;
    }
  }
}
