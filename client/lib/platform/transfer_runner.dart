/// 传输执行层：把 core_transfer 引擎跑在独立 isolate 里，
/// UI 只是订阅者，切换页面/关页面不中断传输（T07 要求 6）。
///
/// - 生产默认 [IsolateTransferRunner]：长驻 isolate 内串行执行任务
///   （家用上行带宽有限，串行更可预测；单任务内分块并发由引擎控制），
///   命令/事件都是可跨 isolate 的 Map，token 只在内存命令里传递、
///   不落盘不打日志。isolate 起不来时自动回退进程内执行；
/// - [InProcessTransferRunner]：同一套语义的进程内实现，
///   供测试与回退使用。
///
/// 失败语义：协议错误重建为 [RelayDropApiException]（code 保留，
/// UI 按 code 分支，如 quota_exceeded / unauthorized）；
/// 哈希不一致重建为 [HashMismatchException]；取消为
/// [TransferCancelledException]。上传失败（非取消）时服务端传输
/// 保持 uploading，凭 transferId 可 resume 只补缺失块；
/// 用户主动取消则顺带取消服务端传输释放配额。
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:core_domain/core_domain.dart' as domain;
import 'package:core_protocol/core_protocol.dart' as protocol;
import 'package:core_transfer/core_transfer.dart';
import 'package:http/http.dart' as http;

import '../data/http_client_factory.dart';
import 'local_files.dart';

/// 一次上传的结果（服务端已转 ready，等待对方接收）。
final class UploadOutcome {
  const UploadOutcome({required this.transferId, required this.totalBytes});

  final String transferId;
  final int totalBytes;
}

/// 一次下载的结果（全部文件落盘、校验通过并已 ack）。
final class DownloadOutcome {
  const DownloadOutcome(
      {required this.savedFileNames, required this.directoryPath});

  /// 最终落盘文件名（可能因重名去重而改名）。
  final List<String> savedFileNames;

  /// 保存目录（展示用）。
  final String directoryPath;
}

typedef TransferProgressCallback = void Function(TransferProgress progress);

/// 本地错误（文件读不到、参数问题、isolate 内部异常等），
/// 不是网络问题。旧代码把 isolate 里一切未知错误都误报成
/// 「连不上服务器」，真机排查时完全看不出真实原因；
/// 现在保留原始类型与文案透传到 UI。
final class LocalTransferException implements Exception {
  const LocalTransferException(this.detail);

  final String detail;

  @override
  String toString() => 'LocalTransferException: $detail';
}

abstract interface class TransferRunner {
  /// 发送 [files] 到 [recipientDeviceId]。[resumeTransferId] 非 null
  /// 时续传一笔已创建的 uploading 传输（files 必须与创建时同序同大小）。
  /// [onTransferCreated] 在拿到服务端 transferId 时回调（持久化续传凭据）。
  Future<UploadOutcome> upload({
    required String taskId,
    required Uri baseUri,
    required String deviceToken,
    required String recipientDeviceId,
    required List<domain.FileSource> files,
    String? message,
    String? resumeTransferId,
    TransferProgressCallback? onProgress,
    void Function(String transferId)? onTransferCreated,
  });

  /// 下载一笔已 accept 的传输的全部文件到 [directory]，
  /// 校验通过后自动 ack，再把 .part 残片改名为最终文件名。
  Future<DownloadOutcome> download({
    required String taskId,
    required Uri baseUri,
    required String deviceToken,
    required String transferId,
    required List<DownloadFileSpec> files,
    required Directory directory,
    TransferProgressCallback? onProgress,
  });

  /// 协作式取消（块与块之间生效；上传取消会释放服务端配额）。
  void cancel(String taskId);

  Future<void> dispose();
}

/// 进程内实现：直接用引擎。测试与 isolate 回退共用。
final class InProcessTransferRunner implements TransferRunner {
  InProcessTransferRunner({http.Client Function()? httpClientFactory})
      : _httpClientFactory = httpClientFactory;

  /// 测试注入假 HTTP 层用；生产为 null 时用
  /// [createRelayDropHttpClient]（私网直连、短 idle）。
  final http.Client Function()? _httpClientFactory;

  final Map<String, CancelToken> _tokens = {};
  final Map<String, http.Client> _clients = {};
  Future<void> _tail = Future<void>.value();
  bool _disposed = false;

  /// 串行执行队列：与 isolate 版语义一致（同时只跑一个任务）。
  Future<T> _enqueue<T>(String taskId, Future<T> Function(CancelToken) run) {
    final token = CancelToken();
    _tokens[taskId] = token;
    final result = _tail.then((_) {
      if (_disposed) throw const TransferCancelledException();
      return run(token);
    });
    _tail = result.then((_) {}, onError: (_) {});
    return result.whenComplete(() => _tokens.remove(taskId));
  }

  @override
  Future<UploadOutcome> upload({
    required String taskId,
    required Uri baseUri,
    required String deviceToken,
    required String recipientDeviceId,
    required List<domain.FileSource> files,
    String? message,
    String? resumeTransferId,
    TransferProgressCallback? onProgress,
    void Function(String transferId)? onTransferCreated,
  }) {
    return _enqueue(taskId, (token) async {
      final httpClient =
          _httpClientFactory?.call() ?? createRelayDropHttpClient();
      _clients[taskId] = httpClient;
      final client = protocol.RelayDropClient(
        baseUri: baseUri,
        deviceToken: deviceToken,
        httpClient: httpClient,
      );
      String? createdTransferId = resumeTransferId;
      try {
        final engine = UploadEngine(client);
        final UploadResult result;
        if (resumeTransferId != null) {
          final transfer = await client.getTransfer(resumeTransferId);
          onTransferCreated?.call(transfer.id);
          result = await engine.resumeUpload(
            transfer: transfer,
            files: files,
            cancelToken: token,
            onProgress: onProgress,
          );
        } else {
          result = await engine.upload(
            UploadJob(
              recipientDeviceId: recipientDeviceId,
              files: files,
              message: message,
            ),
            cancelToken: token,
            onProgress: onProgress,
            onTransferCreated: (transfer) {
              createdTransferId = transfer.id;
              onTransferCreated?.call(transfer.id);
            },
            cancelServerTransferOnCancel: true,
          );
        }
        return UploadOutcome(
          transferId: result.transfer.id,
          totalBytes: result.totalBytes,
        );
      } catch (error) {
        if (error is! TransferCancelledException && !token.isCancelled) {
          rethrow;
        }
        // 取消时已关闭任务连接打断在途请求，引擎内的服务端取消
        // 多半没发出去；用新连接尽力释放配额。
        if (createdTransferId != null) {
          await _cancelServerTransfer(
            baseUri,
            deviceToken,
            createdTransferId!,
          );
        }
        throw const TransferCancelledException();
      } finally {
        _clients.remove(taskId);
        httpClient.close();
      }
    });
  }

  Future<void> _cancelServerTransfer(
    Uri baseUri,
    String deviceToken,
    String transferId,
  ) async {
    final httpClient =
        _httpClientFactory?.call() ?? createRelayDropHttpClient();
    try {
      await protocol.RelayDropClient(
        baseUri: baseUri,
        deviceToken: deviceToken,
        httpClient: httpClient,
        // 取消后的清理不等满 30 秒，UI 要尽快落定。
        requestTimeout: const Duration(seconds: 5),
      ).cancelTransfer(transferId);
    } catch (_) {
      // 尽力而为：失败靠服务端过期清理，不掩盖原始取消。
    } finally {
      httpClient.close();
    }
  }

  @override
  Future<DownloadOutcome> download({
    required String taskId,
    required Uri baseUri,
    required String deviceToken,
    required String transferId,
    required List<DownloadFileSpec> files,
    required Directory directory,
    TransferProgressCallback? onProgress,
  }) {
    return _enqueue(taskId, (token) async {
      final httpClient =
          _httpClientFactory?.call() ?? createRelayDropHttpClient();
      _clients[taskId] = httpClient;
      final client = protocol.RelayDropClient(
        baseUri: baseUri,
        deviceToken: deviceToken,
        httpClient: httpClient,
      );
      try {
        final engine = DownloadEngine(client);
        final result = await engine.download(
          DownloadJob(transferId: transferId, files: files),
          sinkFactory: (spec) => DirectoryDownloadSink(
            directory: directory,
            transferId: transferId,
            spec: spec,
          ),
          cancelToken: token,
          onProgress: onProgress,
          acknowledgeOnSuccess: true,
        );
        final saved = <String>[];
        for (final file in result.files) {
          saved.add(await (file.sink as DirectoryDownloadSink).finalize());
        }
        return DownloadOutcome(
          savedFileNames: saved,
          directoryPath: directory.path,
        );
      } catch (error) {
        if (error is! TransferCancelledException && token.isCancelled) {
          throw const TransferCancelledException();
        }
        rethrow;
      } finally {
        _clients.remove(taskId);
        httpClient.close();
      }
    });
  }

  @override
  void cancel(String taskId) {
    _tokens[taskId]?.cancel();
    // 关闭该任务的 HTTP 客户端，打断正在等响应的请求
    // （只靠步骤间检查 token 要等 30 秒超时才生效）。
    _clients[taskId]?.close();
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    for (final token in _tokens.values) {
      token.cancel();
    }
    for (final client in _clients.values) {
      client.close();
    }
  }
}

/// isolate 实现。文件必须为 [LocalFileSource]（命令里只传路径引用，
/// isolate 内重建文件源；SAF 等非路径来源由 T08 在 resolver 层扩展）。
final class IsolateTransferRunner implements TransferRunner {
  IsolateTransferRunner({TransferRunner? fallback})
      : _fallback = fallback ?? InProcessTransferRunner();

  final TransferRunner _fallback;

  Isolate? _isolate;
  SendPort? _commandPort;
  ReceivePort? _receivePort;
  ReceivePort? _errorPort;
  Future<void>? _starting;
  bool _spawnFailed = false;
  bool _disposed = false;

  final Map<String, _PendingTask> _pending = {};

  Future<bool> _ensureStarted() async {
    if (_spawnFailed || _disposed) return false;
    if (_commandPort != null) return true;
    try {
      await (_starting ??= _start());
      return _commandPort != null;
    } catch (_) {
      // isolate 起不来（极少数平台限制）：回退进程内，功能不中断。
      _spawnFailed = true;
      return false;
    }
  }

  Future<void> _start() async {
    final receivePort = ReceivePort();
    final errorPort = ReceivePort();
    _receivePort = receivePort;
    _errorPort = errorPort;
    final ready = Completer<SendPort>();
    receivePort.listen((Object? raw) {
      if (raw is! Map) return;
      final event = raw.cast<String, Object?>();
      if (event['type'] == 'ready') {
        if (!ready.isCompleted) {
          ready.complete(event['commandPort'] as SendPort);
        }
        return;
      }
      _onEvent(event);
    });
    errorPort.listen((Object? raw) {
      // isolate 崩溃：全部在途任务按传输层错误失败，可重试；
      // 后续任务回退进程内。
      _spawnFailed = true;
      final error = protocol.RelayDropTransportException(
        'transfer isolate crashed',
        cause: raw,
      );
      for (final task in _pending.values) {
        if (!task.completer.isCompleted) task.completer.completeError(error);
      }
      _pending.clear();
    });
    _isolate = await Isolate.spawn(
      _transferIsolateMain,
      receivePort.sendPort,
      onError: errorPort.sendPort,
      errorsAreFatal: false,
      debugName: 'relaydrop-transfer',
    );
    _commandPort = await ready.future.timeout(const Duration(seconds: 10));
  }

  void _onEvent(Map<String, Object?> event) {
    final taskId = event['taskId'] as String? ?? '';
    final task = _pending[taskId];
    if (task == null) return;
    final transferId = event['transferId'] as String?;
    if (transferId != null && transferId != task.transferId) {
      task.transferId = transferId;
      task.onTransferCreated?.call(transferId);
    }
    final status = event['status'] as String? ?? '';
    if (status == 'running' || status == 'queued') {
      task.onProgress?.call(
        TransferProgress(
          phase: _phaseFromName(event['phase'] as String?),
          totalBytes: (event['totalBytes'] as num?)?.toInt() ?? 0,
          transferredBytes: (event['transferredBytes'] as num?)?.toInt() ?? 0,
          transferId: transferId,
          currentFileName: event['currentFileName'] as String?,
          totalFiles: (event['totalFiles'] as num?)?.toInt(),
          completedFiles: (event['completedFiles'] as num?)?.toInt() ?? 0,
        ),
      );
      return;
    }
    _pending.remove(taskId);
    if (task.completer.isCompleted) return;
    switch (status) {
      case 'completed':
        task.completer.complete(event);
      case 'cancelled':
        task.completer.completeError(const TransferCancelledException());
      default:
        task.completer.completeError(_errorFromEvent(event));
    }
  }

  Future<Map<String, Object?>> _runCommand(
    String taskId,
    Map<String, Object?> command, {
    TransferProgressCallback? onProgress,
    void Function(String transferId)? onTransferCreated,
  }) async {
    final task = _PendingTask(
      onProgress: onProgress,
      onTransferCreated: onTransferCreated,
    );
    _pending[taskId] = task;
    _commandPort!.send(command);
    return task.completer.future;
  }

  @override
  Future<UploadOutcome> upload({
    required String taskId,
    required Uri baseUri,
    required String deviceToken,
    required String recipientDeviceId,
    required List<domain.FileSource> files,
    String? message,
    String? resumeTransferId,
    TransferProgressCallback? onProgress,
    void Function(String transferId)? onTransferCreated,
  }) async {
    final localFiles = <LocalFileSource>[];
    for (final file in files) {
      if (file is! LocalFileSource) {
        // 非路径来源无法跨 isolate：进程内执行（语义一致）。
        return _fallback.upload(
          taskId: taskId,
          baseUri: baseUri,
          deviceToken: deviceToken,
          recipientDeviceId: recipientDeviceId,
          files: files,
          message: message,
          resumeTransferId: resumeTransferId,
          onProgress: onProgress,
          onTransferCreated: onTransferCreated,
        );
      }
      localFiles.add(file);
    }
    if (!await _ensureStarted()) {
      return _fallback.upload(
        taskId: taskId,
        baseUri: baseUri,
        deviceToken: deviceToken,
        recipientDeviceId: recipientDeviceId,
        files: files,
        message: message,
        resumeTransferId: resumeTransferId,
        onProgress: onProgress,
        onTransferCreated: onTransferCreated,
      );
    }
    final event = await _runCommand(
      taskId,
      {
        'type': 'start_upload',
        'taskId': taskId,
        'baseUri': baseUri.toString(),
        'deviceToken': deviceToken,
        'recipientDeviceId': recipientDeviceId,
        'message': message,
        'resumeTransferId': resumeTransferId,
        'files': [
          for (final file in localFiles)
            {'path': file.path, 'name': file.name, 'size': file.size},
        ],
      },
      onProgress: onProgress,
      onTransferCreated: onTransferCreated,
    );
    return UploadOutcome(
      transferId: event['transferId'] as String? ?? resumeTransferId ?? '',
      totalBytes: (event['totalBytes'] as num?)?.toInt() ?? 0,
    );
  }

  @override
  Future<DownloadOutcome> download({
    required String taskId,
    required Uri baseUri,
    required String deviceToken,
    required String transferId,
    required List<DownloadFileSpec> files,
    required Directory directory,
    TransferProgressCallback? onProgress,
  }) async {
    if (!await _ensureStarted()) {
      return _fallback.download(
        taskId: taskId,
        baseUri: baseUri,
        deviceToken: deviceToken,
        transferId: transferId,
        files: files,
        directory: directory,
        onProgress: onProgress,
      );
    }
    final event = await _runCommand(
        taskId,
        {
          'type': 'start_download',
          'taskId': taskId,
          'baseUri': baseUri.toString(),
          'deviceToken': deviceToken,
          'transferId': transferId,
          'directoryPath': directory.path,
          'files': [
            for (final file in files)
              {
                'id': file.id,
                'name': file.name,
                'size': file.size,
                'sha256': file.sha256,
                'mime': file.mime,
              },
          ],
        },
        onProgress: onProgress);
    return DownloadOutcome(
      savedFileNames: [
        for (final name in (event['savedFileNames'] as List<Object?>? ?? []))
          if (name is String) name,
      ],
      directoryPath: directory.path,
    );
  }

  @override
  void cancel(String taskId) {
    _fallback.cancel(taskId);
    _commandPort?.send({'type': 'cancel', 'taskId': taskId});
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    _commandPort?.send({'type': 'shutdown'});
    _isolate?.kill(priority: Isolate.beforeNextEvent);
    _receivePort?.close();
    _errorPort?.close();
    await _fallback.dispose();
  }
}

final class _PendingTask {
  _PendingTask({this.onProgress, this.onTransferCreated});

  final Completer<Map<String, Object?>> completer =
      Completer<Map<String, Object?>>();
  final TransferProgressCallback? onProgress;
  final void Function(String transferId)? onTransferCreated;
  String? transferId;
}

TransferPhase _phaseFromName(String? name) {
  for (final phase in TransferPhase.values) {
    if (phase.name == name) return phase;
  }
  return TransferPhase.queued;
}

Object _errorFromEvent(Map<String, Object?> event) {
  final errorCode = event['errorCode'] as String? ?? '';
  final errorMessage = event['errorMessage'] as String? ?? 'transfer failed';
  if (errorCode == 'HashMismatchException') {
    return HashMismatchException(
      fileName: event['currentFileName'] as String? ?? '',
      expectedSha256: '',
      actualSha256: '',
    );
  }
  if (errorCode == 'FileSourceSizeMismatchException') {
    return FileSourceSizeMismatchException(
      name: event['currentFileName'] as String? ?? '',
      declaredSize: 0,
      actualSize: 0,
    );
  }
  if (errorCode == 'RelayDropTransportException') {
    return protocol.RelayDropTransportException(errorMessage);
  }
  if (errorCode == 'ResumeStaleException') {
    final match = RegExp(r'status=(\w+)').firstMatch(errorMessage);
    return ResumeStaleException(match?.group(1) ?? 'unknown');
  }
  final code = protocol.RelayDropErrorCode.fromWire(errorCode);
  if (code != protocol.RelayDropErrorCode.unknown) {
    return protocol.RelayDropApiException(
      statusCode: (event['errorStatus'] as num?)?.toInt() ?? 0,
      code: code,
      rawCode: errorCode,
      message: errorMessage,
      retryAfter: switch (event['retryAfterSeconds']) {
        final num seconds => Duration(seconds: seconds.toInt()),
        _ => null,
      },
    );
  }
  // 未知错误多为本地问题（文件/参数/isolate 内部），
  // 不再误报传输层；保留原始类型与文案供 UI 展示排查。
  return LocalTransferException(
    errorCode.isEmpty ? errorMessage : '$errorCode: $errorMessage',
  );
}

// ---------------------------------------------------------------------------
// isolate 内部：串行任务执行 + 事件回传。顶层函数才能 Isolate.spawn。
// ---------------------------------------------------------------------------

void _transferIsolateMain(SendPort replyPort) {
  final commandPort = ReceivePort();
  replyPort.send({'type': 'ready', 'commandPort': commandPort.sendPort});

  final tokens = <String, CancelToken>{};
  final clients = <String, http.Client>{};
  Future<void> tail = Future<void>.value();

  // 取消后用新连接尽力取消服务端传输释放配额
  // （任务连接已被 cancel 关闭打断在途请求）。
  Future<void> cancelServerTransfer(
    Map<String, Object?> command,
    String? transferId,
  ) async {
    if (transferId == null) return;
    final httpClient = createRelayDropHttpClient();
    try {
      await protocol.RelayDropClient(
        baseUri: Uri.parse(command['baseUri'] as String),
        deviceToken: command['deviceToken'] as String,
        httpClient: httpClient,
        requestTimeout: const Duration(seconds: 5),
      ).cancelTransfer(transferId);
    } catch (_) {
      // 尽力而为，失败靠服务端过期清理。
    } finally {
      httpClient.close();
    }
  }

  void emit(Map<String, Object?> event) => replyPort.send(event);

  Map<String, Object?> stateEvent(
    String taskId,
    String status, {
    TransferProgress? progress,
    String? transferId,
    Object? error,
    List<String>? savedFileNames,
  }) {
    return {
      'type': 'state',
      'taskId': taskId,
      'status': status,
      'phase': progress?.phase.name,
      'transferredBytes': progress?.transferredBytes ?? 0,
      'totalBytes': progress?.totalBytes ?? 0,
      'transferId': transferId ?? progress?.transferId,
      'currentFileName': progress?.currentFileName,
      'completedFiles': progress?.completedFiles ?? 0,
      'totalFiles': progress?.totalFiles,
      'savedFileNames': savedFileNames,
      'errorCode': switch (error) {
        protocol.RelayDropApiException e => e.rawCode,
        null => null,
        _ => error.runtimeType.toString(),
      },
      'errorStatus': switch (error) {
        protocol.RelayDropApiException e => e.statusCode,
        _ => null,
      },
      'retryAfterSeconds': switch (error) {
        protocol.RelayDropApiException e => e.retryAfter?.inSeconds,
        _ => null,
      },
      // 异常文案不含 token/密码（协议客户端与引擎均不打印凭证）。
      'errorMessage': error?.toString(),
    };
  }

  Future<void> runUpload(Map<String, Object?> command) async {
    final taskId = command['taskId'] as String;
    final token = tokens[taskId]!;
    final httpClient = createRelayDropHttpClient();
    clients[taskId] = httpClient;
    final client = protocol.RelayDropClient(
      baseUri: Uri.parse(command['baseUri'] as String),
      deviceToken: command['deviceToken'] as String,
      httpClient: httpClient,
    );
    String? transferId = command['resumeTransferId'] as String?;
    try {
      emit(stateEvent(taskId, 'running', transferId: transferId));
      final files = <LocalFileSource>[
        for (final raw in (command['files'] as List<Object?>))
          () {
            final file = (raw as Map).cast<String, Object?>();
            return LocalFileSource(
              path: file['path'] as String,
              size: (file['size'] as num).toInt(),
              name: file['name'] as String?,
            );
          }(),
      ];
      final engine = UploadEngine(client);
      void onProgress(TransferProgress progress) {
        transferId = progress.transferId ?? transferId;
        emit(
          stateEvent(
            taskId,
            'running',
            progress: progress,
            transferId: transferId,
          ),
        );
      }

      final UploadResult result;
      if (transferId != null) {
        final transfer = await client.getTransfer(transferId!);
        emit(stateEvent(taskId, 'running', transferId: transfer.id));
        result = await engine.resumeUpload(
          transfer: transfer,
          files: files,
          cancelToken: token,
          onProgress: onProgress,
        );
      } else {
        result = await engine.upload(
          UploadJob(
            recipientDeviceId: command['recipientDeviceId'] as String,
            files: files,
            message: command['message'] as String?,
          ),
          cancelToken: token,
          onProgress: onProgress,
          onTransferCreated: (transfer) {
            transferId = transfer.id;
            emit(stateEvent(taskId, 'running', transferId: transfer.id));
          },
          cancelServerTransferOnCancel: true,
        );
      }
      emit(
        stateEvent(
          taskId,
          'completed',
          transferId: result.transfer.id,
          progress: TransferProgress(
            phase: TransferPhase.completed,
            totalBytes: result.totalBytes,
            transferredBytes: result.totalBytes,
            transferId: result.transfer.id,
          ),
        ),
      );
    } on TransferCancelledException {
      await cancelServerTransfer(command, transferId);
      emit(stateEvent(taskId, 'cancelled', transferId: transferId));
    } catch (error) {
      // 连接被 cancel 关闭时引擎可能抛传输错误而非取消异常；
      // token 已取消则按取消上报。
      if (token.isCancelled) {
        await cancelServerTransfer(command, transferId);
        emit(stateEvent(taskId, 'cancelled', transferId: transferId));
      } else {
        emit(
          stateEvent(taskId, 'failed', transferId: transferId, error: error),
        );
      }
    } finally {
      clients.remove(taskId);
      httpClient.close();
      tokens.remove(taskId);
    }
  }

  Future<void> runDownload(Map<String, Object?> command) async {
    final taskId = command['taskId'] as String;
    final token = tokens[taskId]!;
    final transferId = command['transferId'] as String;
    final directory = Directory(command['directoryPath'] as String);
    final httpClient = createRelayDropHttpClient();
    clients[taskId] = httpClient;
    final client = protocol.RelayDropClient(
      baseUri: Uri.parse(command['baseUri'] as String),
      deviceToken: command['deviceToken'] as String,
      httpClient: httpClient,
    );
    try {
      emit(stateEvent(taskId, 'running', transferId: transferId));
      final specs = <DownloadFileSpec>[
        for (final raw in (command['files'] as List<Object?>))
          () {
            final file = (raw as Map).cast<String, Object?>();
            return DownloadFileSpec(
              id: file['id'] as String,
              name: file['name'] as String,
              size: (file['size'] as num).toInt(),
              sha256: file['sha256'] as String,
              mime: file['mime'] as String?,
            );
          }(),
      ];
      final result = await DownloadEngine(client).download(
        DownloadJob(transferId: transferId, files: specs),
        sinkFactory: (spec) => DirectoryDownloadSink(
          directory: directory,
          transferId: transferId,
          spec: spec,
        ),
        cancelToken: token,
        onProgress: (progress) => emit(
          stateEvent(
            taskId,
            'running',
            progress: progress,
            transferId: transferId,
          ),
        ),
        acknowledgeOnSuccess: true,
      );
      final saved = <String>[];
      for (final file in result.files) {
        saved.add(await (file.sink as DirectoryDownloadSink).finalize());
      }
      emit(
        stateEvent(
          taskId,
          'completed',
          transferId: transferId,
          savedFileNames: saved,
          progress: TransferProgress(
            phase: TransferPhase.completed,
            totalBytes: result.totalBytes,
            transferredBytes: result.totalBytes,
            transferId: transferId,
          ),
        ),
      );
    } on TransferCancelledException {
      emit(stateEvent(taskId, 'cancelled', transferId: transferId));
    } catch (error) {
      if (token.isCancelled) {
        emit(stateEvent(taskId, 'cancelled', transferId: transferId));
      } else {
        emit(
          stateEvent(taskId, 'failed', transferId: transferId, error: error),
        );
      }
    } finally {
      clients.remove(taskId);
      httpClient.close();
      tokens.remove(taskId);
    }
  }

  commandPort.listen((Object? raw) {
    if (raw is! Map) return;
    final command = raw.cast<String, Object?>();
    switch (command['type']) {
      case 'start_upload':
        final taskId = command['taskId'] as String;
        tokens[taskId] = CancelToken();
        emit(stateEvent(taskId, 'queued'));
        tail = tail.then((_) => runUpload(command));
      case 'start_download':
        final taskId = command['taskId'] as String;
        tokens[taskId] = CancelToken();
        emit(stateEvent(taskId, 'queued'));
        tail = tail.then((_) => runDownload(command));
      case 'cancel':
        final taskId = command['taskId'] as String;
        tokens[taskId]?.cancel();
        // 关闭任务连接打断在途请求，不等步骤间检查/超时。
        clients[taskId]?.close();
      case 'shutdown':
        for (final token in tokens.values) {
          token.cancel();
        }
        for (final client in clients.values) {
          client.close();
        }
        commandPort.close();
    }
  });
}
