/// 文件源抽象（AGENT.md 最重要的一条）：核心层永远不使用文件路径字符串。
///
/// Android SAF / iOS 文件选择器给的不是路径；Linux 拖拽给的是路径，
/// 也由平台层包装成 [FileSource] 再交给核心。落盘侧的对应抽象是
/// core_transfer 的 DownloadSink。
library;

/// 一个待发送文件的只读流式来源。
abstract interface class FileSource {
  /// 展示名（可含路径分隔符，发送前由引擎清洗，见 sanitizeDisplayFileName）。
  String get name;

  /// 字节数。必须与 [openRead] 实际产出的总字节数一致，
  /// 否则引擎在哈希/上传阶段报错（不静默截断或补齐）。
  int get size;

  /// MIME 类型，未知为 null。
  String? get mime;

  /// 打开字节流。必须可重复调用：引擎先流式算整文件哈希（创建传输
  /// 需要），再流式分块上传；断点续传时还会再次打开并跳过已收块。
  /// 每次调用都从头产出全部字节，流式产出，禁止整文件读入内存。
  Stream<List<int>> openRead();
}

/// 用闭包实现的 [FileSource]，方便平台层快速适配
/// （如把 SAF 的 InputStream、桌面 File.openRead 包进来）。
class FunctionFileSource implements FileSource {
  const FunctionFileSource({
    required this.name,
    required this.size,
    this.mime,
    required Stream<List<int>> Function() opener,
  }) : _opener = opener;

  @override
  final String name;

  @override
  final int size;

  @override
  final String? mime;

  final Stream<List<int>> Function() _opener;

  @override
  Stream<List<int>> openRead() => _opener();
}

/// 内存中的 [FileSource]。只适合小内容（文本片段、测试夹具），
/// 大文件请用平台层的流式实现，勿把整文件读进内存再包进来。
class MemoryFileSource implements FileSource {
  MemoryFileSource({
    required this.name,
    required List<int> bytes,
    this.mime,
    this.chunkLength = 65536,
  }) : _bytes = List<int>.unmodifiable(bytes);

  @override
  final String name;

  @override
  final String? mime;

  /// openRead 的分片大小（模拟流式产出）。
  final int chunkLength;

  final List<int> _bytes;

  @override
  int get size => _bytes.length;

  @override
  Stream<List<int>> openRead() async* {
    var offset = 0;
    while (offset < _bytes.length) {
      final end = offset + chunkLength > _bytes.length
          ? _bytes.length
          : offset + chunkLength;
      yield _bytes.sublist(offset, end);
      offset = end;
    }
  }
}
