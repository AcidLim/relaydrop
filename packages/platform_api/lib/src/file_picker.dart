/// 文件来源抽象与文件选择接口。
///
/// 核心层永远不使用文件路径字符串（见 AGENT.md「文件抽象」）：
/// Android SAF、分享 Intent 等来源给的不是路径，只是一个可读流。
library;

/// 一个待发送的文件来源：只有展示名、大小与可读流，没有路径。
abstract interface class FileSource {
  /// 展示名（basename），会作为协议里的 `files[].name` 上报。
  String get name;

  /// 文件大小（字节）。
  int get size;

  /// MIME 类型，未知时为 null。
  String? get mime;

  /// 打开可读流。实现必须流式读取，不得把整个文件读入内存。
  /// 每次调用应返回一条新的流（哈希计算与上传各读一遍）。
  Stream<List<int>> openRead();
}

/// [FileSource] 的简单内存实现，供假数据、测试与文本类来源使用。
final class MemoryFileSource implements FileSource {
  const MemoryFileSource({required this.name, required this.bytes, this.mime});

  @override
  final String name;

  final List<int> bytes;

  @override
  final String? mime;

  @override
  int get size => bytes.length;

  @override
  Stream<List<int>> openRead() => Stream<List<int>>.value(bytes);
}

/// 平台文件选择器（Android SAF / Linux 文件对话框等）。
///
/// 实现由 T08/T09 在 client 内提供并在 composition root 注入；
/// 页面与核心层只依赖本接口，可用假实现替代以便预览与测试。
abstract interface class FilePicker {
  /// 打开选择器让用户挑文件；用户取消时返回空列表。
  Future<List<FileSource>> pickFiles({bool allowMultiple = true});
}
