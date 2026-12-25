/// 平台默认实现（Flutter 侧）：默认目录 + 通用文件选择。
///
/// T07 先用通用实现打通闭环，T08/T09 在 composition root
/// （lib/app/providers.dart）替换为 Android SAF / Linux 原生
/// 对话框与拖拽、系统安全存储，页面代码不动。
library;

import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:platform_api/platform_api.dart';

import 'local_files.dart';

/// 凭证文件所在目录：应用支持目录下的 relaydrop 子目录
/// （Android 应用私有、Linux `~/.local/share/<app>/relaydrop`）。
Future<Directory> defaultSecureStorageDirectory() async {
  final support = await getApplicationSupportDirectory();
  return Directory('${support.path}/relaydrop');
}

/// 接收文件默认目录：系统下载目录下的 RelayDrop 子目录；
/// 平台没有下载目录时退到应用文档目录下的 RelayDrop。
Future<Directory> defaultDownloadDirectory() async {
  final downloads = await getDownloadsDirectory();
  final base = downloads ?? await getApplicationDocumentsDirectory();
  return Directory('${base.path}/RelayDrop');
}

/// 通用文件选择器：填写/粘贴文件完整路径（每行一个）。
///
/// 这是 T07 的占位式通用实现：Linux 上可直接用；Android 上受系统
/// 权限限制，多数路径读不到，T08 必须换成 SAF 系统选择器。
/// 界面文案已向用户明说这一点，不假装是原生选择器。
final class PathEntryFilePicker implements FilePicker {
  PathEntryFilePicker(this._navigatorKey);

  final GlobalKey<NavigatorState> _navigatorKey;

  @override
  Future<List<FileSource>> pickFiles({bool allowMultiple = true}) async {
    final context = _navigatorKey.currentContext;
    if (context == null) return const [];
    final paths = await showDialog<List<String>>(
      context: context,
      builder: (context) => _PathEntryDialog(allowMultiple: allowMultiple),
    );
    if (paths == null || paths.isEmpty) return const [];
    final sources = <FileSource>[];
    for (final path in paths) {
      sources.add(await LocalFileSource.fromPath(path));
    }
    return sources;
  }
}

class _PathEntryDialog extends StatefulWidget {
  const _PathEntryDialog({required this.allowMultiple});

  final bool allowMultiple;

  @override
  State<_PathEntryDialog> createState() => _PathEntryDialogState();
}

class _PathEntryDialogState extends State<_PathEntryDialog> {
  final _controller = TextEditingController();
  String? _error;
  bool _checking = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _confirm() async {
    final paths = _controller.text
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    if (paths.isEmpty) {
      setState(() => _error = '请填写至少一个文件的完整路径');
      return;
    }
    if (!widget.allowMultiple && paths.length > 1) {
      setState(() => _error = '这里只能选择一个文件');
      return;
    }
    setState(() {
      _checking = true;
      _error = null;
    });
    for (final path in paths) {
      final stat = await File(path).stat();
      if (stat.type != FileSystemEntityType.file) {
        if (!mounted) return;
        setState(() {
          _checking = false;
          _error = '找不到这个文件，或它不是普通文件：\n$path';
        });
        return;
      }
    }
    if (mounted) Navigator.of(context).pop(paths);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: const Text('选择文件'),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '填写要发送文件的完整路径，每行一个。'
              '（当前是通用实现；系统文件选择器将在后续版本接入，'
              'Android 上部分路径可能因系统权限读不到。）',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _controller,
              autofocus: true,
              minLines: 2,
              maxLines: 5,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: '文件路径',
                hintText: '/home/lin/Downloads/example.pdf',
                errorText: _error,
                border: const OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _checking ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _checking ? null : _confirm,
          child: const Text('添加'),
        ),
      ],
    );
  }
}
