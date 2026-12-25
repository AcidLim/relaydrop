/// 协作式取消。引擎在块与块之间、重试退避期间、流式读写期间检查令牌；
/// 已发出的单块 PUT / 单段下载无法从 http 包层面中止，会等它落定后
/// 再抛 [TransferCancelledException]（分块 PUT 幂等，落定无副作用）。
library;

import 'dart:async';

/// 传输被取消时抛出的异常。
class TransferCancelledException implements Exception {
  const TransferCancelledException([this.message = 'transfer cancelled']);

  final String message;

  @override
  String toString() => 'TransferCancelledException: $message';
}

/// 取消令牌：UI/队列持有，引擎只读。
class CancelToken {
  bool _cancelled = false;
  final Completer<void> _completer = Completer<void>();

  bool get isCancelled => _cancelled;

  /// 取消时完成的 Future，供退避等待等场景竞速。
  Future<void> get whenCancelled => _completer.future;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _completer.complete();
  }

  /// 已取消则抛 [TransferCancelledException]。
  void throwIfCancelled() {
    if (_cancelled) throw const TransferCancelledException();
  }
}
