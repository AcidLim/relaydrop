/// 下载落盘抽象。核心层不使用路径字符串（AGENT.md），
/// 引擎只往 [DownloadSink] 顺序追加字节，落到哪里、叫什么名、
/// 同名怎么去重，全部是平台层（T08/T09）的事。
///
/// 与 platform_api 的对齐说明：T04 在 packages/platform_api 并行定义
/// 平台能力接口。为避免跨包耦合与等待，下载引擎只依赖本文件定义的
/// [DownloadSink]；若 platform_api 的 DownloadSink 形状不同，
/// 组装层（T07/T08/T09）写一个十几行的适配器即可。建议 platform_api
/// 直接采用本接口的形状（length/append/flush/close/openRead/truncate），
/// 这样适配器退化为直通。注意不要用 dart:io 的 IOSink/File 出现在
/// 接口里——核心层要能在独立 isolate 与非 IO 平台编译。
library;

import 'dart:async';

/// 一个待落盘文件的追加式写入端，支持断点续传。
///
/// 语义约定（平台实现必须遵守）：
/// - [length] 是当前已落盘的字节数（上次中断的残片也算），
///   引擎据此决定 Range 起点；
/// - [append] 顺序追加，返回时字节必须已交给操作系统
///   （至少 flush 到文件），否则崩溃后 [length] 与实际内容不一致，
///   续传会拼出坏文件（最终哈希校验能发现，但要整文件重下）；
/// - [openRead] 从头流式读回已落盘内容，供引擎做整文件哈希校验。
///   若平台只能写不能读（如某些 SAF 场景），实现应让 [length]
///   在无法读回时返回 0 迫使引擎从头下载并增量校验——
///   第一版引擎统一走读回校验，平台层优先保证可读回；
/// - [truncate] 把长度截到指定值（0 = 清空重来）；
/// - [close] 释放句柄，之后不得再 append；重复 close 应无副作用。
abstract interface class DownloadSink {
  /// 已落盘字节数。
  Future<int> length();

  /// 顺序追加字节。
  Future<void> append(List<int> bytes);

  /// 把缓冲刷到持久存储。
  Future<void> flush();

  /// 释放句柄。
  Future<void> close();

  /// 从头流式读回已落盘内容（哈希校验用）。
  Stream<List<int>> openRead();

  /// 截断到 [length] 字节。
  Future<void> truncate(int length);
}

/// 内存中的 [DownloadSink]，供测试与小文件（如文本）使用。
/// 大文件请用平台层的流式落盘实现。
class MemoryDownloadSink implements DownloadSink {
  MemoryDownloadSink([List<int>? initial]) : _bytes = [...?initial];

  final List<int> _bytes;
  bool _closed = false;

  /// 当前全部字节（副本）。
  List<int> get bytes => List<int>.unmodifiable(_bytes);

  @override
  Future<int> length() async => _bytes.length;

  @override
  Future<void> append(List<int> bytes) async {
    if (_closed) throw StateError('append after close');
    _bytes.addAll(bytes);
  }

  @override
  Future<void> flush() async {}

  @override
  Future<void> close() async {
    _closed = true;
  }

  @override
  Stream<List<int>> openRead() async* {
    const chunkLength = 65536;
    var offset = 0;
    while (offset < _bytes.length) {
      final end = offset + chunkLength > _bytes.length
          ? _bytes.length
          : offset + chunkLength;
      yield _bytes.sublist(offset, end);
      offset = end;
    }
  }

  @override
  Future<void> truncate(int length) async {
    if (length < 0) {
      throw ArgumentError.value(length, 'length', 'must not be negative');
    }
    if (length < _bytes.length) _bytes.length = length;
    _closed = false;
  }
}
