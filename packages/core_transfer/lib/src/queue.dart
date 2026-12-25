/// 传输队列：多任务排队、并发上限、统一状态流。
///
/// UI 只订阅 [TransferQueue.states]（或轮询 [TransferQueue.snapshot]），
/// 关页面不影响传输——队列活在引擎/isolate 里，不活在页面里。
/// 默认同时只跑 1 个任务（家用上行带宽有限，串行更可预测），
/// 任务内部的块并发由 UploadEngine.maxConcurrentChunks 控制。
library;

import 'dart:async';

import 'cancel.dart';
import 'download_engine.dart';
import 'progress.dart';
import 'upload_engine.dart';

/// 队列任务：上传或下载。
sealed class TransferTask {
  const TransferTask({this.id});

  /// 调用方指定的任务 ID（便于 UI 对应列表项）；null 时队列自动生成。
  final String? id;
}

class UploadTask extends TransferTask {
  const UploadTask({
    super.id,
    required this.job,
    this.onTransferCreated,
    this.cancelServerTransferOnCancel = false,
  });

  final UploadJob job;

  /// 创建传输后回调（持久化 transferId 以便崩溃续传）。
  final void Function(String transferId)? onTransferCreated;

  /// 取消任务时是否顺带取消服务端传输释放配额。
  final bool cancelServerTransferOnCancel;
}

class DownloadTask extends TransferTask {
  const DownloadTask({
    super.id,
    required this.job,
    required this.sinkFactory,
    this.acknowledgeOnSuccess = false,
  });

  final DownloadJob job;
  final DownloadSinkFactory sinkFactory;
  final bool acknowledgeOnSuccess;
}

enum TransferTaskStatus { queued, running, completed, failed, cancelled }

/// 某个任务的当前状态快照（不可变，每次变化发新对象）。
class TransferTaskState {
  const TransferTaskState({
    required this.id,
    required this.isUpload,
    required this.status,
    this.progress,
    this.transferId,
    this.uploadResult,
    this.downloadResult,
    this.error,
  });

  final String id;
  final bool isUpload;
  final TransferTaskStatus status;

  /// 最近一次进度（排队中为 null）。
  final TransferProgress? progress;

  /// 服务端传输 ID（上传创建后/下载任务自带）。
  final String? transferId;

  final UploadResult? uploadResult;
  final DownloadResult? downloadResult;

  /// 失败原因（status=failed 时非 null）。按类型分支：
  /// RelayDropApiException 看 code，HashMismatchException 提示重下，
  /// RelayDropTransportException 提示网络问题可重试。
  final Object? error;

  bool get isFinished =>
      status == TransferTaskStatus.completed ||
      status == TransferTaskStatus.failed ||
      status == TransferTaskStatus.cancelled;

  TransferTaskState copyWith({
    TransferTaskStatus? status,
    TransferProgress? progress,
    String? transferId,
    UploadResult? uploadResult,
    DownloadResult? downloadResult,
    Object? error,
  }) => TransferTaskState(
    id: id,
    isUpload: isUpload,
    status: status ?? this.status,
    progress: progress ?? this.progress,
    transferId: transferId ?? this.transferId,
    uploadResult: uploadResult ?? this.uploadResult,
    downloadResult: downloadResult ?? this.downloadResult,
    error: error ?? this.error,
  );

  @override
  String toString() => 'TransferTaskState($id, ${status.name}, $progress)';
}

class _QueuedTask {
  _QueuedTask(this.task, this.state);

  final TransferTask task;
  TransferTaskState state;
  final CancelToken cancelToken = CancelToken();
  final Completer<TransferTaskState> done = Completer<TransferTaskState>();
}

class TransferQueue {
  TransferQueue({
    required UploadEngine uploadEngine,
    required DownloadEngine downloadEngine,
    this.maxConcurrentTasks = 1,
  }) : _uploadEngine = uploadEngine,
       _downloadEngine = downloadEngine {
    if (maxConcurrentTasks < 1) {
      throw ArgumentError.value(
        maxConcurrentTasks,
        'maxConcurrentTasks',
        'must be >= 1',
      );
    }
  }

  final UploadEngine _uploadEngine;
  final DownloadEngine _downloadEngine;

  /// 同时运行的任务数上限。
  final int maxConcurrentTasks;

  final _statesController = StreamController<TransferTaskState>.broadcast();
  final Map<String, _QueuedTask> _tasks = {};
  final List<String> _order = [];
  int _running = 0;
  int _nextAutoId = 1;
  bool _disposed = false;

  /// 状态变化流（广播）。新订阅者不会收到历史状态，
  /// 先读 [snapshot] 再订阅，或用 [waitFor] 等单个任务。
  Stream<TransferTaskState> get states => _statesController.stream;

  /// 全部任务的当前状态（按入队顺序，含已结束的，进程内保留）。
  List<TransferTaskState> get snapshot => [
    for (final id in _order) _tasks[id]!.state,
  ];

  TransferTaskState? stateOf(String id) => _tasks[id]?.state;

  /// 入队，返回任务 ID。重复 ID 抛 [ArgumentError]。
  String enqueue(TransferTask task) {
    if (_disposed) throw StateError('queue is disposed');
    final id = task.id ?? 'task-${_nextAutoId++}';
    if (_tasks.containsKey(id)) {
      throw ArgumentError('duplicate task id: $id');
    }
    final queued = _QueuedTask(
      task,
      TransferTaskState(
        id: id,
        isUpload: task is UploadTask,
        status: TransferTaskStatus.queued,
        transferId: task is DownloadTask ? task.job.transferId : null,
      ),
    );
    _tasks[id] = queued;
    _order.add(id);
    _emit(queued);
    _pump();
    return id;
  }

  /// 取消任务：排队中的直接标记取消不再运行；运行中的发取消令牌
  /// （协作式，见 CancelToken 说明）。已结束的任务无操作。
  void cancel(String id) {
    final queued = _tasks[id];
    if (queued == null || queued.state.isFinished) return;
    if (queued.state.status == TransferTaskStatus.queued) {
      queued.cancelToken.cancel();
      _finish(queued, TransferTaskStatus.cancelled);
    } else {
      queued.cancelToken.cancel();
    }
  }

  /// 等待任务结束，返回最终状态（失败不抛错，看 state.error）。
  Future<TransferTaskState> waitFor(String id) {
    final queued = _tasks[id];
    if (queued == null) {
      throw ArgumentError('unknown task id: $id');
    }
    return queued.done.future;
  }

  /// 取消全部未结束任务并关闭状态流。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final id in _order) {
      cancel(id);
    }
    await _statesController.close();
  }

  void _emit(_QueuedTask queued) {
    if (!_statesController.isClosed) {
      _statesController.add(queued.state);
    }
  }

  void _finish(_QueuedTask queued, TransferTaskStatus status, {Object? error}) {
    queued.state = queued.state.copyWith(status: status, error: error);
    _emit(queued);
    if (!queued.done.isCompleted) queued.done.complete(queued.state);
  }

  void _pump() {
    if (_disposed) return;
    for (final id in _order) {
      if (_running >= maxConcurrentTasks) return;
      final queued = _tasks[id]!;
      if (queued.state.status != TransferTaskStatus.queued) continue;
      _running++;
      queued.state = queued.state.copyWith(status: TransferTaskStatus.running);
      _emit(queued);
      unawaited(
        _run(queued).whenComplete(() {
          _running--;
          _pump();
        }),
      );
    }
  }

  Future<void> _run(_QueuedTask queued) async {
    void onProgress(TransferProgress progress) {
      queued.state = queued.state.copyWith(
        progress: progress,
        transferId: progress.transferId ?? queued.state.transferId,
      );
      _emit(queued);
    }

    try {
      switch (queued.task) {
        case UploadTask task:
          final result = await _uploadEngine.upload(
            task.job,
            cancelToken: queued.cancelToken,
            onProgress: onProgress,
            onTransferCreated: (transfer) {
              queued.state = queued.state.copyWith(transferId: transfer.id);
              _emit(queued);
              task.onTransferCreated?.call(transfer.id);
            },
            cancelServerTransferOnCancel: task.cancelServerTransferOnCancel,
          );
          queued.state = queued.state.copyWith(
            uploadResult: result,
            transferId: result.transfer.id,
          );
        case DownloadTask task:
          final result = await _downloadEngine.download(
            task.job,
            sinkFactory: task.sinkFactory,
            cancelToken: queued.cancelToken,
            onProgress: onProgress,
            acknowledgeOnSuccess: task.acknowledgeOnSuccess,
          );
          queued.state = queued.state.copyWith(downloadResult: result);
      }
      _finish(queued, TransferTaskStatus.completed);
    } on TransferCancelledException {
      _finish(queued, TransferTaskStatus.cancelled);
    } catch (error) {
      _finish(queued, TransferTaskStatus.failed, error: error);
    }
  }
}
