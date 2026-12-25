/// 下载落盘抽象。
///
/// 与文件来源对称：核心层不拼路径，落盘位置与重名去重由平台实现决定
/// （Android MediaStore/SAF 目录、Linux 接收目录等），见 AGENT.md。
library;

/// 一个正在写入的下载目标。
abstract interface class DownloadTarget {
  /// 最终展示名（实现可能因重名去重而改名）。
  String get name;

  /// 供 UI 展示的位置说明（如「下载/RelayDrop」），可为 null。
  /// 只是展示文案，核心层不得把它当路径使用。
  String? get locationLabel;

  /// 流式写入一块数据。不得要求整文件驻留内存。
  Future<void> write(List<int> chunk);

  /// 写入完成并落盘（哈希校验通过后调用）。
  Future<void> complete();

  /// 中止并清理半成品（拒收、校验失败、取消时调用）。
  Future<void> abort();
}

/// 下载落盘入口。实现由 T08/T09 提供。
abstract interface class DownloadSink {
  /// 为一个待接收文件打开写入目标。
  /// [name] 为协议里的展示名，实现负责清洗与重名去重。
  Future<DownloadTarget> open({
    required String name,
    required int size,
    String? mime,
  });
}
