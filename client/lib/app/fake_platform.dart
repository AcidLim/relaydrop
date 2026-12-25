/// platform_api 的假实现：仅供 T04 假数据预览与测试。
///
/// T08/T09 提供 Android/Linux 真实现后，在 composition root
/// （lib/app/providers.dart）替换注入即可，页面代码不动。
library;

import 'package:platform_api/platform_api.dart';

/// 假文件选择器：每次返回一组演示文件（不读真实磁盘）。
final class FakeFilePicker implements FilePicker {
  int _round = 0;

  static const List<(String, int, String)> _samples = [
    ('IMG_0003.jpg', 8388608, 'image/jpeg'),
    ('会议纪要.pdf', 1048576, 'application/pdf'),
    ('dotfiles-backup.tar.gz', 20971520, 'application/gzip'),
    ('screenshot.png', 3145728, 'image/png'),
  ];

  @override
  Future<List<FileSource>> pickFiles({bool allowMultiple = true}) async {
    final start = (_round * 2) % _samples.length;
    _round++;
    final count = allowMultiple ? 2 : 1;
    return List<FileSource>.generate(count, (i) {
      final (name, size, mime) = _samples[(start + i) % _samples.length];
      // 只声明大小、不真造字节：openRead 给空流，T04 不真正上传。
      return _FakeFileSource(name: name, size: size, mime: mime);
    });
  }
}

final class _FakeFileSource implements FileSource {
  const _FakeFileSource({
    required this.name,
    required this.size,
    required this.mime,
  });

  @override
  final String name;

  @override
  final int size;

  @override
  final String? mime;

  @override
  Stream<List<int>> openRead() => const Stream<List<int>>.empty();
}

/// 内存版安全存储（预览用，进程结束即消失；真实现走 Keystore/Secret Service）。
final class InMemorySecureStorage implements SecureStorage {
  final Map<String, String> _values = {};

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async {
    _values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    _values.remove(key);
  }
}
