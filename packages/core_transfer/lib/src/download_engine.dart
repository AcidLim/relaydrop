/// 下载引擎：Range 续传 → 流式落盘 → 整文件哈希校验 →（可选）ack。
///
/// 前置条件：传输已被接收方 accept（protocol.md §6.4，未 accept 时
/// 服务端返回 409）。accept 是 UI 决策，不在引擎里擅自做；
/// ack 可由 [DownloadEngine.download] 的 acknowledgeOnSuccess 代劳，
/// 也可由调用方在全部文件落盘安置好后再调仓储 acknowledge。
///
/// 续传依据是 sink 里已落盘的字节数：引擎带 Range + If-Range(ETag)
/// 请求剩余部分；服务端忽略 Range 回 200 全文时，引擎截断重写。
/// 中途断流按重试策略从新的落盘长度继续，不从头来。
/// 哈希校验失败默认截断坏文件并抛 [HashMismatchException] 且不 ack，
/// 调用方重新下载即从头开始（protocol.md §6.5）。
library;

import 'dart:async';
import 'dart:math';

import 'package:core_protocol/core_protocol.dart' as protocol;

import 'cancel.dart';
import 'hashing.dart';
import 'progress.dart';
import 'retry.dart';
import 'sink.dart';

/// 待下载文件的声明（来自传输对象）。
class DownloadFileSpec {
  const DownloadFileSpec({
    required this.id,
    required this.name,
    required this.size,
    required this.sha256,
    this.mime,
  });

  factory DownloadFileSpec.fromTransferFile(protocol.TransferFile file) =>
      DownloadFileSpec(
        id: file.id,
        name: file.name,
        size: file.size,
        sha256: file.sha256,
        mime: file.mime,
      );

  final String id;

  /// 展示名（已清洗）。平台层据此决定落盘位置与同名去重。
  final String name;
  final int size;

  /// 整文件 SHA-256，下载后校验的期望值。
  final String sha256;
  final String? mime;
}

/// 一次下载任务的输入。
class DownloadJob {
  const DownloadJob({required this.transferId, required this.files});

  factory DownloadJob.fromTransfer(protocol.Transfer transfer) => DownloadJob(
    transferId: transfer.id,
    files: [
      for (final file in transfer.files)
        DownloadFileSpec.fromTransferFile(file),
    ],
  );

  final String transferId;
  final List<DownloadFileSpec> files;

  int get totalBytes => files.fold(0, (sum, f) => sum + f.size);
}

/// 为每个文件创建一个落盘 sink。平台层在此决定目录/文件名去重；
/// 同一文件重试下载时应返回指向同一残片的 sink（续传靠它）。
typedef DownloadSinkFactory = DownloadSink Function(DownloadFileSpec file);

/// 单文件下载结果。sink 已被引擎 close，内容已完整落盘并校验通过。
class DownloadedFile {
  const DownloadedFile({
    required this.spec,
    required this.sink,
    required this.resumedBytes,
  });

  final DownloadFileSpec spec;
  final DownloadSink sink;

  /// 本次开始时 sink 里已有的字节数（续传跳过的部分）。
  final int resumedBytes;
}

/// 下载成功结果。
class DownloadResult {
  const DownloadResult({
    required this.transferId,
    required this.files,
    required this.totalBytes,
    required this.acknowledged,
  });

  final String transferId;
  final List<DownloadedFile> files;
  final int totalBytes;

  /// 是否已向服务端 ack（acknowledgeOnSuccess 为 true 且成功）。
  final bool acknowledged;
}

class DownloadEngine {
  DownloadEngine(
    this._client, {
    this.retryPolicy = const RetryPolicy(),
    Sleeper sleeper = defaultSleeper,
    Random? random,
  }) : _sleeper = sleeper,
       _random = random;

  final protocol.RelayDropClient _client;
  final RetryPolicy retryPolicy;
  final Sleeper _sleeper;
  final Random? _random;

  /// 下载 [job] 的全部文件（顺序处理，单文件内单连接 Range 续传）。
  Future<DownloadResult> download(
    DownloadJob job, {
    required DownloadSinkFactory sinkFactory,
    CancelToken? cancelToken,
    void Function(TransferProgress progress)? onProgress,
    bool acknowledgeOnSuccess = false,
    bool discardOnHashMismatch = true,
  }) async {
    if (job.files.isEmpty) {
      throw ArgumentError('DownloadJob.files must not be empty');
    }
    final totalBytes = job.totalBytes;
    var completedBytes = 0;
    final results = <DownloadedFile>[];

    for (var i = 0; i < job.files.length; i++) {
      cancelToken?.throwIfCancelled();
      final spec = job.files[i];
      final sink = sinkFactory(spec);
      try {
        final resumedBytes = await _downloadFile(
          job.transferId,
          spec,
          sink,
          cancelToken: cancelToken,
          onBytes: (fileBytes) {
            onProgress?.call(
              TransferProgress(
                phase: TransferPhase.downloading,
                totalBytes: totalBytes,
                transferredBytes: completedBytes + fileBytes,
                transferId: job.transferId,
                currentFileIndex: i,
                currentFileName: spec.name,
                totalFiles: job.files.length,
                completedFiles: i,
              ),
            );
          },
        );
        onProgress?.call(
          TransferProgress(
            phase: TransferPhase.verifying,
            totalBytes: totalBytes,
            transferredBytes: completedBytes + spec.size,
            transferId: job.transferId,
            currentFileIndex: i,
            currentFileName: spec.name,
            totalFiles: job.files.length,
            completedFiles: i,
          ),
        );
        final actualHash = await sha256OfStream(sink.openRead());
        cancelToken?.throwIfCancelled();
        if (actualHash != spec.sha256) {
          if (discardOnHashMismatch) await sink.truncate(0);
          throw HashMismatchException(
            fileName: spec.name,
            expectedSha256: spec.sha256,
            actualSha256: actualHash,
          );
        }
        results.add(
          DownloadedFile(spec: spec, sink: sink, resumedBytes: resumedBytes),
        );
        completedBytes += spec.size;
      } finally {
        // 成功、失败、取消都关句柄；残片保留在 sink 背后供续传，
        // 下次下载由 sinkFactory 返回指向同一残片的新 sink。
        try {
          await sink.flush();
        } catch (_) {
          // flush 失败不掩盖原始结果/异常。
        }
        await sink.close();
      }
    }

    var acknowledged = false;
    if (acknowledgeOnSuccess) {
      cancelToken?.throwIfCancelled();
      onProgress?.call(
        TransferProgress(
          phase: TransferPhase.acknowledging,
          totalBytes: totalBytes,
          transferredBytes: totalBytes,
          transferId: job.transferId,
          totalFiles: job.files.length,
          completedFiles: job.files.length,
        ),
      );
      await withRetry(
        () => _client.ackTransfer(job.transferId),
        policy: retryPolicy,
        sleeper: _sleeper,
        cancelToken: cancelToken,
        random: _random,
      );
      acknowledged = true;
    }

    onProgress?.call(
      TransferProgress(
        phase: TransferPhase.completed,
        totalBytes: totalBytes,
        transferredBytes: totalBytes,
        transferId: job.transferId,
        totalFiles: job.files.length,
        completedFiles: job.files.length,
      ),
    );
    return DownloadResult(
      transferId: job.transferId,
      files: results,
      totalBytes: totalBytes,
      acknowledged: acknowledged,
    );
  }

  /// 下载单个文件到 sink，返回开始时已有的字节数。
  Future<int> _downloadFile(
    String transferId,
    DownloadFileSpec spec,
    DownloadSink sink, {
    CancelToken? cancelToken,
    required void Function(int fileBytes) onBytes,
  }) async {
    var existing = await sink.length();
    if (existing > spec.size) {
      // 残片比声明还大：内容不可信，清掉重来。
      await sink.truncate(0);
      existing = 0;
    }
    final resumedBytes = existing;
    onBytes(existing);
    if (existing == spec.size) return resumedBytes;

    await withRetry(
      () => _downloadAttempt(
        transferId,
        spec,
        sink,
        cancelToken: cancelToken,
        onBytes: onBytes,
      ),
      policy: retryPolicy,
      sleeper: _sleeper,
      cancelToken: cancelToken,
      random: _random,
    );
    return resumedBytes;
  }

  /// 一次下载尝试：从 sink 当前长度处 Range 续传。
  /// 断流/短读抛传输层错误，由 withRetry 从新长度重试。
  Future<void> _downloadAttempt(
    String transferId,
    DownloadFileSpec spec,
    DownloadSink sink, {
    CancelToken? cancelToken,
    required void Function(int fileBytes) onBytes,
  }) async {
    cancelToken?.throwIfCancelled();
    var existing = await sink.length();
    if (existing > spec.size) {
      await sink.truncate(0);
      existing = 0;
    }
    if (existing == spec.size) return;

    final protocol.DownloadResponse response;
    try {
      response = await _client.downloadFile(
        transferId: transferId,
        fileId: spec.id,
        rangeStart: existing > 0 ? existing : null,
        ifRangeEtag: existing > 0 ? '"${spec.sha256}"' : null,
      );
    } on protocol.RelayDropApiException catch (error) {
      if (error.code == protocol.RelayDropErrorCode.rangeNotSatisfiable &&
          existing > 0) {
        // 残片与服务端文件对不上（文件已被替换等）：清掉，
        // 转成可重试错误，下一轮从头下载。
        await sink.truncate(0);
        throw const protocol.RelayDropTransportException(
          'range not satisfiable for partial file; restarting',
        );
      }
      rethrow;
    }

    var written = existing;
    if (existing > 0 && response.statusCode == 200) {
      // 服务端忽略了 Range（或 If-Range 不匹配）回了全文：截断重写。
      await sink.truncate(0);
      written = 0;
      onBytes(0);
    } else if (response.statusCode == 206) {
      final range = response.contentRange;
      if (range == null || range.start != existing) {
        await response.body.listen((_) {}).cancel();
        throw protocol.RelayDropTransportException(
          'unexpected Content-Range: ${response.headers['content-range']} '
          'for resume offset $existing',
        );
      }
    }

    // 手动迭代以区分错误来源：网络流断开包装为可重试的传输层错误，
    // sink 落盘错误（磁盘满等）原样抛出、不重试。
    final iterator = StreamIterator(response.body);
    try {
      while (written < spec.size) {
        cancelToken?.throwIfCancelled();
        final bool hasNext;
        try {
          hasNext = await iterator.moveNext();
        } catch (error) {
          throw protocol.RelayDropTransportException(
            'download stream interrupted',
            cause: error,
          );
        }
        if (!hasNext) break;
        final piece = iterator.current;
        cancelToken?.throwIfCancelled();
        if (written + piece.length > spec.size) {
          // 服务端发多了：只取到声明大小为止，多余字节丢弃，
          // 正确性由随后的整文件哈希校验裁决。
          final allowed = spec.size - written;
          if (allowed > 0) {
            await sink.append(piece.sublist(0, allowed));
            written += allowed;
            onBytes(written);
          }
          break;
        }
        await sink.append(piece);
        written += piece.length;
        onBytes(written);
      }
    } finally {
      await iterator.cancel();
    }
    await sink.flush();
    cancelToken?.throwIfCancelled();
    if (written != spec.size) {
      throw protocol.RelayDropTransportException(
        'download ended early: $written of ${spec.size} bytes',
      );
    }
  }
}
