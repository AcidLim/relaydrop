/// 测试/预览用的内存实现。生产 composition root（providers.dart）
/// 已改用真实现（platform/default_platform.dart + local_files.dart），
/// 本文件只供 widget 测试注入，不再被生产代码引用。
library;

import 'package:platform_api/platform_api.dart';

/// 内存版安全存储（测试用，进程结束即消失）。
final class InMemorySecureStorage implements SecureStorage {
  InMemorySecureStorage([Map<String, String>? initial])
      : _values = {...?initial};

  final Map<String, String> _values;

  /// 测试断言用：当前全部键值（注意含 token，只在测试里看）。
  Map<String, String> get values => Map.unmodifiable(_values);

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
