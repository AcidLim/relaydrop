/// 分块上传引擎：哈希 → 创建 → 查位图 → 并发传缺失块 → complete。
///
/// 设计要点：
/// - 文件源只认 core_domain 的 FileSource 抽象，禁止路径字符串；
/// - 单遍流式读源文件切块，块字节在内存中等待并发 PUT，
///   内存上界 ≈ maxConcurrentChunks × chunk_size（默认 3 × 4 MiB）；
/// - 断点续传先查服务端位图，只补缺失块（protocol.md §5.4）；
/// - complete 返回 incomplete_upload 时自动查位图补块再重试；
///   file_hash_mismatch 时整文件重传一轮（位图显示全收时无从定位坏块，
///   分块 PUT 幂等覆盖是唯一可靠修复），再失败则抛出；
/// - 创建传输带 Idempotency-Key（protocol §5.1），传输层失败
///   由协议客户端自动重试一次、429 由本引擎重试，复用同一键，
///   不会建出两笔或双倍预留配额；
/// - 失败/取消后服务端传输保持 uploading，调用方可凭 transferId
///   稍后 resumeUpload（24 小时内），或显式 cancel 释放配额。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

import 'package:core_domain/core_domain.dart';
import 'package:core_protocol/core_protocol.dart' as protocol;

import 'cancel.dart';
import 'hashing.dart';
import 'progress.dart';
import 'retry.dart';

/// 一次发送任务的输入。
class UploadJob {
  const UploadJob({
    required this.recipientDeviceId,
    required this.files,
    this.message,
    this.preferredChunkSize,
  });

  final String recipientDeviceId;

  /// 待发送文件，至少 1 个。每个源的 openRead 必须可重复调用
  /// （先哈希、后上传）。
  final List<FileSource> files;

  /// 文本附言，最长 2000 字符。
  final String? message;

  /// 期望分块大小，服务端夹取协商（protocol.md §5.2），
  /// 以创建响应的 chunk_size 为准。
  final int? preferredChunkSize;
}

/// 上传成功结果（服务端状态已转 ready）。
class UploadResult {
  const UploadResult({
    required this.transfer,
    required this.totalBytes,
    required this.resumedBytes,
  });

  /// complete 返回的传输对象（status=ready）。
  final protocol.Transfer transfer;
  final int totalBytes;

  /// 本次运行开始时服务端已收到的字节数（续传跳过的部分）。
  final int resumedBytes;
}

/// 一块的下标与字节范围。
class ChunkRange {
  const ChunkRange({
    required this.index,
    required this.offset,
    required this.length,
  });

  final int index;
  final int offset;
  final int length;

  @override
  bool operator ==(Object other) =>
      other is ChunkRange &&
      other.index == index &&
      other.offset == offset &&
      other.length == length;

  @override
  int get hashCode => Object.hash(index, offset, length);

  @override
  String toString() => 'ChunkRange($index, $offset+$length)';
}

/// 把文件切成块范围。空文件返回空列表。
List<ChunkRange> planChunks({required int size, required int chunkSize}) {
  final count = chunkCountFor(size: size, chunkSize: chunkSize);
  return [
    for (var i = 0; i < count; i++)
      ChunkRange(
        index: i,
        offset: i * chunkSize,
        length: min(chunkSize, size - i * chunkSize),
      ),
  ];
}

/// 续传凭据已失效：服务端传输已进入终态（被拒收/取消/过期/完成），
/// 不能再补块。调用方应清掉续传凭据、按新发送重新创建，
/// 而不是把同一笔已结束的传输无限重试（真机 2026-12-25：
/// 上一笔被对方拒收后点重试，旧代码抛 StateError 并被误报
/// 「连不上服务器」，永远发不出去）。
class ResumeStaleException implements Exception {
  const ResumeStaleException(this.status);

  /// 服务端传输当前状态（wire 名）。
  final String status;

  @override
  String toString() => 'ResumeStaleException(status=$status)';
}

class UploadEngine {
  UploadEngine(
    this._client, {
    this.maxConcurrentChunks = 3,
    this.retryPolicy = const RetryPolicy(),
    this.maxCompleteRounds = 3,
    Sleeper sleeper = defaultSleeper,
    Random? random,
  })  : _sleeper = sleeper,
        _random = random {
    if (maxConcurrentChunks < 1) {
      throw ArgumentError.value(
        maxConcurrentChunks,
        'maxConcurrentChunks',
        'must be >= 1',
      );
    }
  }

  final protocol.RelayDropClient _client;

  /// 单文件内并发 PUT 的块数上限（文件之间顺序处理）。
  final int maxConcurrentChunks;

  final RetryPolicy retryPolicy;

  /// complete 失败后补块重试的最大轮数。
  final int maxCompleteRounds;

  final Sleeper _sleeper;
  final Random? _random;

  String _newIdempotencyKey() {
    final random = _random ?? Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
        '${hex.substring(20)}';
  }

  /// 完整发送：哈希全部文件 → 创建传输 → 上传 → complete。
  ///
  /// [onTransferCreated] 在创建成功、开始上传前回调，调用方应把
  /// transfer.id 与文件清单持久化，进程被杀后才能 resumeUpload。
  /// [cancelServerTransferOnCancel] 为 true 时，取消会顺带
  /// POST cancel 释放服务端配额；默认 false（保留续传机会）。
  Future<UploadResult> upload(
    UploadJob job, {
    CancelToken? cancelToken,
    void Function(TransferProgress progress)? onProgress,
    void Function(protocol.Transfer transfer)? onTransferCreated,
    bool cancelServerTransferOnCancel = false,
  }) async {
    if (job.files.isEmpty) {
      throw ArgumentError('UploadJob.files must not be empty');
    }
    if (!isValidTransferMessage(job.message)) {
      throw ArgumentError('message exceeds 2000 characters');
    }
    final names = <String>[];
    for (final file in job.files) {
      final sanitized = sanitizeDisplayFileName(file.name);
      if (sanitized == null) {
        throw ArgumentError(
          'file name is not usable after sanitizing: "${file.name}"',
        );
      }
      names.add(sanitized);
    }
    final totalBytes = job.files.fold(0, (sum, f) => sum + f.size);

    // 阶段 1：流式算整文件哈希（创建传输需要声明 sha256）。
    final hashes = <String>[];
    var hashedBefore = 0;
    for (var i = 0; i < job.files.length; i++) {
      cancelToken?.throwIfCancelled();
      final file = job.files[i];
      final hash = await sha256OfFileSource(
        file,
        onBytes: (read) {
          onProgress?.call(
            TransferProgress(
              phase: TransferPhase.hashing,
              totalBytes: totalBytes,
              transferredBytes: hashedBefore + read,
              currentFileIndex: i,
              currentFileName: names[i],
              totalFiles: job.files.length,
              completedFiles: i,
            ),
          );
        },
      );
      hashes.add(hash);
      hashedBefore += file.size;
    }

    // 阶段 2：创建传输（非幂等，只重试明确被拒的 429）。
    cancelToken?.throwIfCancelled();
    onProgress?.call(
      TransferProgress(
        phase: TransferPhase.creating,
        totalBytes: totalBytes,
        transferredBytes: 0,
        totalFiles: job.files.length,
      ),
    );
    // 每次创建意图一个幂等键（protocol §5.1）：传输层重试
    // （协议客户端内自动一次 + 这里的 429 重试）都复用同一键，
    // 服务端只落一笔、不重复预留配额。
    final idempotencyKey = _newIdempotencyKey();
    final transfer = await withRetry(
      () => _client.createTransfer(
        idempotencyKey: idempotencyKey,
        recipientDeviceId: job.recipientDeviceId,
        message: job.message,
        preferredChunkSize: job.preferredChunkSize,
        files: [
          for (var i = 0; i < job.files.length; i++)
            protocol.CreateTransferFile(
              name: names[i],
              size: job.files[i].size,
              sha256: hashes[i],
              mime: job.files[i].mime,
            ),
        ],
      ),
      policy: retryPolicy,
      sleeper: _sleeper,
      cancelToken: cancelToken,
      random: _random,
      // 带幂等键：传输层失败（拨号被重置等）也可安全退避重试，
      // 服务端按幂等键只落一笔。真机经 FlClash Tailscale 出站
      // 新连接偶发连续失败，只重试一次不够。
      isRetryable: (error) =>
          error is protocol.RelayDropTransportException ||
          (error is protocol.RelayDropApiException &&
              error.code == protocol.RelayDropErrorCode.rateLimited),
    );
    onTransferCreated?.call(transfer);

    try {
      return await _uploadToTransfer(
        transfer,
        job.files,
        cancelToken: cancelToken,
        onProgress: onProgress,
      );
    } on TransferCancelledException {
      if (cancelServerTransferOnCancel) {
        try {
          await _client.cancelTransfer(transfer.id);
        } catch (_) {
          // 尽力而为：取消服务端传输失败不掩盖原始取消。
        }
      }
      rethrow;
    }
  }

  /// 断点续传：对已创建（uploading）的传输补传缺失块并 complete。
  ///
  /// [files] 必须与创建时同序、同大小（按下标与服务端 files 对应，
  /// 服务端可能清洗过展示名，故不校验名字）。
  /// 传输已 ready/accepted 时直接返回（complete 幂等语义）；
  /// 已是终态抛 [StateError]。
  Future<UploadResult> resumeUpload({
    required protocol.Transfer transfer,
    required List<FileSource> files,
    CancelToken? cancelToken,
    void Function(TransferProgress progress)? onProgress,
  }) async {
    if (transfer.status == protocol.TransferStatus.ready ||
        transfer.status == protocol.TransferStatus.accepted) {
      return UploadResult(
        transfer: transfer,
        totalBytes: transfer.totalSize,
        resumedBytes: transfer.totalSize,
      );
    }
    if (transfer.status != protocol.TransferStatus.uploading) {
      throw ResumeStaleException(transfer.status.wireName);
    }
    _validateFileCorrespondence(transfer, files);
    return _uploadToTransfer(
      transfer,
      files,
      cancelToken: cancelToken,
      onProgress: onProgress,
    );
  }

  void _validateFileCorrespondence(
    protocol.Transfer transfer,
    List<FileSource> files,
  ) {
    if (files.length != transfer.files.length) {
      throw ArgumentError(
        'expected ${transfer.files.length} files, '
        'got ${files.length}',
      );
    }
    for (var i = 0; i < files.length; i++) {
      if (files[i].size != transfer.files[i].size) {
        throw ArgumentError(
          'file $i size mismatch: source ${files[i].size}, '
          'transfer declares ${transfer.files[i].size}',
        );
      }
    }
  }

  Future<UploadResult> _uploadToTransfer(
    protocol.Transfer transfer,
    List<FileSource> files, {
    CancelToken? cancelToken,
    void Function(TransferProgress progress)? onProgress,
  }) async {
    _validateFileCorrespondence(transfer, files);
    if (files.isEmpty) {
      throw ArgumentError('transfer has no files to upload');
    }
    final totalBytes = transfer.totalSize;
    // 每文件服务端已确认字节数（位图/PUT 成功时更新）。
    final confirmed = List<int>.filled(files.length, 0);
    var resumedBytes = 0;
    var forceReuploadAll = false;

    void report(TransferPhase phase, int fileIndex) {
      onProgress?.call(
        TransferProgress(
          phase: phase,
          totalBytes: totalBytes,
          transferredBytes: confirmed.fold(0, (a, b) => a + b),
          transferId: transfer.id,
          currentFileIndex: fileIndex,
          currentFileName: transfer.files[fileIndex].name,
          totalFiles: files.length,
          completedFiles: fileIndex,
        ),
      );
    }

    for (var round = 0; round <= maxCompleteRounds; round++) {
      for (var i = 0; i < files.length; i++) {
        cancelToken?.throwIfCancelled();
        final remote = transfer.files[i];
        final state = await withRetry(
          () => _client.getFileChunkState(transfer.id, remote.id),
          policy: retryPolicy,
          sleeper: _sleeper,
          cancelToken: cancelToken,
          random: _random,
        );
        final ranges = planChunks(
          size: remote.size,
          chunkSize: transfer.chunkSize,
        );
        final missing = forceReuploadAll
            ? {for (final range in ranges) range.index}
            : state.missingChunks.toSet();
        confirmed[i] = ranges
            .where((r) => !missing.contains(r.index))
            .fold(0, (sum, r) => sum + r.length);
        if (round == 0) resumedBytes += confirmed[i];
        report(TransferPhase.uploading, i);
        if (missing.isEmpty) continue;
        await _uploadMissingChunks(
          transfer: transfer,
          fileIndex: i,
          source: files[i],
          ranges: ranges,
          missing: missing,
          cancelToken: cancelToken,
          onChunkConfirmed: (range) {
            confirmed[i] += range.length;
            report(TransferPhase.uploading, i);
          },
        );
      }
      cancelToken?.throwIfCancelled();
      report(TransferPhase.completing, files.length - 1);
      try {
        final completed = await withRetry(
          () => _client.completeTransfer(transfer.id),
          policy: retryPolicy,
          sleeper: _sleeper,
          cancelToken: cancelToken,
          random: _random,
        );
        onProgress?.call(
          TransferProgress(
            phase: TransferPhase.completed,
            totalBytes: totalBytes,
            transferredBytes: totalBytes,
            transferId: transfer.id,
            totalFiles: files.length,
            completedFiles: files.length,
          ),
        );
        return UploadResult(
          transfer: completed,
          totalBytes: totalBytes,
          resumedBytes: resumedBytes,
        );
      } on protocol.RelayDropApiException catch (error) {
        final isIncomplete =
            error.code == protocol.RelayDropErrorCode.incompleteUpload;
        final isHashMismatch =
            error.code == protocol.RelayDropErrorCode.fileHashMismatch;
        if ((!isIncomplete && !isHashMismatch) || round == maxCompleteRounds) {
          rethrow;
        }
        if (isHashMismatch) {
          if (forceReuploadAll) rethrow;
          // 位图全收但整文件哈希不对：无从定位坏块，整文件覆盖重传一轮。
          forceReuploadAll = true;
        }
        // incomplete：下一轮查位图补缺失块。
      }
    }
    throw StateError('unreachable: complete rounds exhausted');
  }

  /// 单遍流式读源文件，只把缺失块派发给并发 PUT。
  Future<void> _uploadMissingChunks({
    required protocol.Transfer transfer,
    required int fileIndex,
    required FileSource source,
    required List<ChunkRange> ranges,
    required Set<int> missing,
    required void Function(ChunkRange range) onChunkConfirmed,
    CancelToken? cancelToken,
  }) async {
    final remote = transfer.files[fileIndex];
    final slicer = _ChunkSlicer();
    final inFlight = <Future<void>>{};
    Object? firstError;
    StackTrace? firstStackTrace;
    var totalRead = 0;
    var nextChunk = 0;

    Future<void> dispatch(ChunkRange range, List<int> bytes) async {
      late final Future<void> task;
      task = withRetry(
        () => _client.putChunk(
          transferId: transfer.id,
          fileId: remote.id,
          index: range.index,
          bytes: bytes,
          chunkSha256: sha256OfBytes(bytes),
        ),
        policy: retryPolicy,
        sleeper: _sleeper,
        cancelToken: cancelToken,
        random: _random,
      ).then((_) {
        onChunkConfirmed(range);
      }).catchError((Object error, StackTrace stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }).whenComplete(() {
        inFlight.remove(task);
      });
      inFlight.add(task);
      if (inFlight.length >= maxConcurrentChunks) {
        await Future.any(inFlight);
      }
    }

    Future<void> emitFullChunks({required bool endOfStream}) async {
      while (nextChunk < ranges.length) {
        final range = ranges[nextChunk];
        final isLast = nextChunk == ranges.length - 1;
        if (slicer.buffered < range.length) {
          if (endOfStream && isLast && slicer.buffered > 0) {
            // 源文件比声明短：按实际字节派发后由大小校验报错，
            // 不把短块发给服务端（服务端会 400 长度不对）。
            break;
          }
          return;
        }
        final bytes = slicer.take(range.length);
        nextChunk++;
        if (missing.contains(range.index)) {
          cancelToken?.throwIfCancelled();
          if (firstError != null) return;
          await dispatch(range, bytes);
          if (firstError != null) return;
        }
      }
    }

    await for (final piece in source.openRead()) {
      cancelToken?.throwIfCancelled();
      totalRead += piece.length;
      slicer.add(piece);
      await emitFullChunks(endOfStream: false);
      if (firstError != null) break;
    }
    if (firstError == null) {
      await emitFullChunks(endOfStream: true);
    }
    await Future.wait(inFlight);
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStackTrace!);
    }
    cancelToken?.throwIfCancelled();
    if (totalRead != source.size || nextChunk != ranges.length) {
      throw FileSourceSizeMismatchException(
        name: source.name,
        declaredSize: source.size,
        actualSize: totalRead,
      );
    }
  }
}

/// 流式切片器：把任意大小的输入片拼成定长块，不做整文件缓冲。
class _ChunkSlicer {
  final Queue<List<int>> _pieces = Queue<List<int>>();
  int _headOffset = 0;
  int buffered = 0;

  void add(List<int> piece) {
    if (piece.isEmpty) return;
    _pieces.add(piece);
    buffered += piece.length;
  }

  /// 取出恰好 [length] 字节（调用方保证 buffered >= length）。
  List<int> take(int length) {
    final result = Uint8List(length);
    var written = 0;
    while (written < length) {
      final head = _pieces.first;
      final available = head.length - _headOffset;
      final count = min(available, length - written);
      result.setRange(written, written + count, head, _headOffset);
      written += count;
      _headOffset += count;
      if (_headOffset == head.length) {
        _pieces.removeFirst();
        _headOffset = 0;
      }
    }
    buffered -= length;
    return result;
  }
}
