/// 传输引擎的 isolate 入口与消息协议。
///
/// 为什么需要 isolate：哈希与分块是 CPU+IO 混合负载，跑在 UI isolate
/// 会掉帧；且关页面不应中断传输。引擎本身无 Flutter 依赖、无全局状态，
/// 天然可在独立 isolate 运行，本文件给出标准入口与消息格式，
/// UI 侧只发命令、订阅状态事件。
///
/// 用法（组装层 T07）：
/// ```dart
/// // 平台侧顶层函数（必须是顶层/静态，才能 Isolate.spawn）
/// void transferIsolateMain(SendPort replyPort) {
///   runTransferIsolate(
///     replyPort,
///     resolveSource: (fileRef) => platformFileSource(fileRef['sourceRef']),
///     resolveSink: (spec, sinkRef) => platformDownloadSink(spec, sinkRef),
///   );
/// }
/// final receivePort = ReceivePort();
/// await Isolate.spawn(transferIsolateMain, receivePort.sendPort);
/// // 先收到 {'type':'ready','commandPort': SendPort}，之后用
/// // TransferIsolateCommand.* 构造命令发过去，状态事件从 receivePort 来。
/// ```
///
/// 文件引用（sourceRef/sinkRef）是不透明的平台句柄字符串
/// （如 SAF content URI、桌面文件路径），只由平台 resolver 在
/// isolate 内解释，核心层不解析、不拼路径——这与"核心层禁止路径
/// 字符串"不冲突：路径只存在于平台层边界。
///
/// 注意：命令里含 deviceToken（isolate 内存传递，不落盘不打日志）；
/// UI 侧不要把命令 Map 写进日志。
library;

import 'dart:async';
import 'dart:isolate';

import 'package:core_domain/core_domain.dart';
import 'package:core_protocol/core_protocol.dart' as protocol;

import 'download_engine.dart';
import 'queue.dart';
import 'retry.dart';
import 'sink.dart';
import 'upload_engine.dart';

/// 把命令里的文件引用解析为 [FileSource]（平台实现，运行在 isolate 内）。
/// [fileRef] 含 name/size/mime/sourceRef。
typedef FileSourceResolver = FileSource Function(Map<String, Object?> fileRef);

/// 把下载文件声明与不透明 sinkRef 解析为 [DownloadSink]（平台实现）。
typedef DownloadSinkResolver = DownloadSink Function(
  DownloadFileSpec spec,
  Object? sinkRef,
);

/// UI → isolate 的命令构造器（返回可跨 isolate 发送的 Map）。
abstract final class TransferIsolateCommand {
  static Map<String, Object?> startUpload({
    required String taskId,
    required Uri baseUri,
    required String deviceToken,
    required String recipientDeviceId,
    required List<Map<String, Object?>> files,
    String? message,
    int? preferredChunkSize,
    bool cancelServerTransferOnCancel = false,
  }) => {
    'type': 'start_upload',
    'taskId': taskId,
    'baseUri': baseUri.toString(),
    'deviceToken': deviceToken,
    'recipientDeviceId': recipientDeviceId,
    'files': files,
    'message': message,
    'preferredChunkSize': preferredChunkSize,
    'cancelServerTransferOnCancel': cancelServerTransferOnCancel,
  };

  /// [files] 每项含 id/name/size/sha256/mime/sinkRef。
  static Map<String, Object?> startDownload({
    required String taskId,
    required Uri baseUri,
    required String deviceToken,
    required String transferId,
    required List<Map<String, Object?>> files,
    bool acknowledgeOnSuccess = false,
  }) => {
    'type': 'start_download',
    'taskId': taskId,
    'baseUri': baseUri.toString(),
    'deviceToken': deviceToken,
    'transferId': transferId,
    'files': files,
    'acknowledgeOnSuccess': acknowledgeOnSuccess,
  };

  static Map<String, Object?> cancel(String taskId) => {
    'type': 'cancel',
    'taskId': taskId,
  };

  static Map<String, Object?> shutdown() => {'type': 'shutdown'};
}

/// isolate → UI 的状态事件（从 Map 解析）。
class TransferIsolateEvent {
  const TransferIsolateEvent({
    required this.taskId,
    required this.status,
    this.phase,
    this.transferredBytes = 0,
    this.totalBytes = 0,
    this.transferId,
    this.currentFileName,
    this.completedFiles = 0,
    this.totalFiles,
    this.errorCode,
    this.errorMessage,
  });

  final String taskId;

  /// queued / running / completed / failed / cancelled。
  final String status;

  /// TransferPhase 名字（running 时有）。
  final String? phase;
  final int transferredBytes;
  final int totalBytes;
  final String? transferId;
  final String? currentFileName;
  final int completedFiles;
  final int? totalFiles;

  /// 失败时的机器可读错误标识：协议错误为其 code（如 quota_exceeded），
  /// 其他异常为类型名（如 HashMismatchException）。UI 按它分支。
  final String? errorCode;
  final String? errorMessage;

  bool get isFinished =>
      status == 'completed' || status == 'failed' || status == 'cancelled';

  double get fraction => totalBytes <= 0
      ? (status == 'completed' ? 1 : 0)
      : (transferredBytes / totalBytes).clamp(0, 1).toDouble();

  factory TransferIsolateEvent.fromMap(Map<String, Object?> map) =>
      TransferIsolateEvent(
        taskId: map['taskId'] as String? ?? '',
        status: map['status'] as String? ?? '',
        phase: map['phase'] as String?,
        transferredBytes: (map['transferredBytes'] as num?)?.toInt() ?? 0,
        totalBytes: (map['totalBytes'] as num?)?.toInt() ?? 0,
        transferId: map['transferId'] as String?,
        currentFileName: map['currentFileName'] as String?,
        completedFiles: (map['completedFiles'] as num?)?.toInt() ?? 0,
        totalFiles: (map['totalFiles'] as num?)?.toInt(),
        errorCode: map['errorCode'] as String?,
        errorMessage: map['errorMessage'] as String?,
      );
}

/// 把队列状态编码为可发送的事件 Map。
Map<String, Object?> encodeTaskState(TransferTaskState state) {
  final error = state.error;
  return {
    'type': 'state',
    'taskId': state.id,
    'status': state.status.name,
    'phase': state.progress?.phase.name,
    'transferredBytes': state.progress?.transferredBytes ?? 0,
    'totalBytes': state.progress?.totalBytes ?? 0,
    'transferId': state.transferId,
    'currentFileName': state.progress?.currentFileName,
    'completedFiles': state.progress?.completedFiles ?? 0,
    'totalFiles': state.progress?.totalFiles,
    'errorCode': switch (error) {
      protocol.RelayDropApiException e => e.rawCode,
      null => null,
      _ => error.runtimeType.toString(),
    },
    'errorMessage': error?.toString(),
  };
}

/// isolate 入口主体。平台顶层函数调用它并注入 resolver（见文件头示例）。
///
/// 先向 [replyPort] 发 `{'type':'ready','commandPort':SendPort}`，
/// 之后接收 TransferIsolateCommand 构造的命令，
/// 状态事件以 encodeTaskState 的 Map 形式发回 [replyPort]。
/// 收到 shutdown 后取消全部任务并返回（isolate 随之可被杀）。
Future<void> runTransferIsolate(
  SendPort replyPort, {
  required FileSourceResolver resolveSource,
  required DownloadSinkResolver resolveSink,
  RetryPolicy retryPolicy = const RetryPolicy(),
  int maxConcurrentChunks = 3,
  int maxConcurrentTasks = 1,
}) async {
  final commandPort = ReceivePort();
  replyPort.send({'type': 'ready', 'commandPort': commandPort.sendPort});

  // 按 (baseUri, token) 缓存队列：同一服务器的任务共享一个队列排队，
  // 换服务器/重新绑定则新队列，互不阻塞。
  final queues = <String, TransferQueue>{};
  final subscriptions = <StreamSubscription<TransferTaskState>>[];

  TransferQueue queueFor(String baseUri, String deviceToken) {
    final key = '$baseUri\n$deviceToken';
    return queues.putIfAbsent(key, () {
      final client = protocol.RelayDropClient(
        baseUri: Uri.parse(baseUri),
        deviceToken: deviceToken,
      );
      final queue = TransferQueue(
        uploadEngine: UploadEngine(
          client,
          maxConcurrentChunks: maxConcurrentChunks,
          retryPolicy: retryPolicy,
        ),
        downloadEngine: DownloadEngine(client, retryPolicy: retryPolicy),
        maxConcurrentTasks: maxConcurrentTasks,
      );
      subscriptions.add(
        queue.states.listen((state) {
          replyPort.send(encodeTaskState(state));
        }),
      );
      return queue;
    });
  }

  await for (final raw in commandPort) {
    if (raw is! Map) continue;
    final command = raw.cast<String, Object?>();
    switch (command['type']) {
      case 'start_upload':
        final files = [
          for (final item in (command['files'] as List<Object?>? ?? const []))
            (item as Map).cast<String, Object?>(),
        ];
        queueFor(
          command['baseUri'] as String,
          command['deviceToken'] as String,
        ).enqueue(
          UploadTask(
            id: command['taskId'] as String,
            job: UploadJob(
              recipientDeviceId: command['recipientDeviceId'] as String,
              message: command['message'] as String?,
              preferredChunkSize: (command['preferredChunkSize'] as num?)
                  ?.toInt(),
              files: [for (final file in files) resolveSource(file)],
            ),
            cancelServerTransferOnCancel:
                command['cancelServerTransferOnCancel'] as bool? ?? false,
          ),
        );
      case 'start_download':
        final files = [
          for (final item in (command['files'] as List<Object?>? ?? const []))
            (item as Map).cast<String, Object?>(),
        ];
        final sinkRefs = <String, Object?>{
          for (final file in files) file['id'] as String: file['sinkRef'],
        };
        queueFor(
          command['baseUri'] as String,
          command['deviceToken'] as String,
        ).enqueue(
          DownloadTask(
            id: command['taskId'] as String,
            job: DownloadJob(
              transferId: command['transferId'] as String,
              files: [
                for (final file in files)
                  DownloadFileSpec(
                    id: file['id'] as String,
                    name: file['name'] as String,
                    size: (file['size'] as num).toInt(),
                    sha256: file['sha256'] as String,
                    mime: file['mime'] as String?,
                  ),
              ],
            ),
            sinkFactory: (spec) => resolveSink(spec, sinkRefs[spec.id]),
            acknowledgeOnSuccess:
                command['acknowledgeOnSuccess'] as bool? ?? false,
          ),
        );
      case 'cancel':
        for (final queue in queues.values) {
          queue.cancel(command['taskId'] as String);
        }
      case 'shutdown':
        for (final queue in queues.values) {
          await queue.dispose();
        }
        for (final subscription in subscriptions) {
          await subscription.cancel();
        }
        commandPort.close();
        return;
    }
  }
}
