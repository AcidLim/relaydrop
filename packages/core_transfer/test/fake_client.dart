/// 内存假服务端：子类化 RelayDropClient 覆盖数据面方法，
/// 模拟分块存储、位图、complete 校验与 Range 下载。
/// 协议线格式本身由 core_protocol 的测试覆盖，这里只测引擎逻辑。
library;

import 'dart:async';
import 'dart:convert';

import 'package:core_protocol/core_protocol.dart';
import 'package:core_transfer/core_transfer.dart';

class FakeRelayDropClient extends RelayDropClient {
  FakeRelayDropClient({this.chunkSize = 4})
      : super(baseUri: Uri.parse('http://fake.invalid'));

  int chunkSize;
  int _seq = 0;

  final Map<String, Transfer> transfers = {};
  final Map<String, Map<int, List<int>>> chunksByFile = {};
  final Map<String, List<int>> contentByFile = {};

  // 观测点
  final List<String> putLog = [];
  final List<int?> downloadRangeStarts = [];
  int createCalls = 0;
  String? lastIdempotencyKey;
  int completeCalls = 0;
  int downloadCalls = 0;
  int ackCalls = 0;
  int cancelCalls = 0;
  int maxInFlightPuts = 0;
  int _inFlightPuts = 0;
  List<CreateTransferFile>? lastCreateFiles;

  // 故障注入
  Duration putDelay = Duration.zero;
  Object? createError;
  int createRateLimitTimes = 0;
  int createTransportFailTimes = 0;
  final Map<String, List<Object>> putFailures = {};
  bool completeIncompleteOnce = false;
  void Function()? onBeforeCompleteOnce;
  bool ignoreRange = false;
  bool rangeNotSatisfiableOnce = false;

  /// 每次下载流在产出这么多字节后断开（队列，逐次消费）。
  final List<int> downloadFailAfterBytes = [];

  Transfer _withStatus(Transfer t, TransferStatus status) => Transfer(
        id: t.id,
        type: t.type,
        status: status,
        senderDeviceId: t.senderDeviceId,
        senderNameSnapshot: t.senderNameSnapshot,
        recipientDeviceId: t.recipientDeviceId,
        message: t.message,
        totalSize: t.totalSize,
        chunkSize: t.chunkSize,
        createdAt: t.createdAt,
        readyAt: t.readyAt,
        expiresAt: t.expiresAt,
        finishedAt: t.finishedAt,
        files: t.files,
      );

  @override
  Future<Transfer> createTransfer({
    required String recipientDeviceId,
    required List<CreateTransferFile> files,
    String? message,
    int? preferredChunkSize,
    TransferType type = TransferType.files,
    String? idempotencyKey,
  }) async {
    createCalls++;
    lastIdempotencyKey = idempotencyKey;
    lastCreateFiles = files;
    if (createRateLimitTimes > 0) {
      createRateLimitTimes--;
      throw const RelayDropApiException(
        statusCode: 429,
        code: RelayDropErrorCode.rateLimited,
        rawCode: 'rate_limited',
        message: 'slow down',
        retryAfter: Duration(milliseconds: 1),
      );
    }
    if (createTransportFailTimes > 0) {
      createTransportFailTimes--;
      throw const RelayDropTransportException('network error');
    }
    if (createError != null) throw createError!;
    final id = 'transfer-${++_seq}';
    final transfer = Transfer(
      id: id,
      type: type,
      status: TransferStatus.uploading,
      senderDeviceId: 'self',
      senderNameSnapshot: 'self',
      recipientDeviceId: recipientDeviceId,
      message: message,
      totalSize: files.fold(0, (sum, f) => sum + f.size),
      chunkSize: chunkSize,
      files: [
        for (final file in files)
          TransferFile(
            id: 'file-${++_seq}',
            name: file.name,
            size: file.size,
            sha256: file.sha256,
            mime: file.mime,
            chunkCount:
                file.size == 0 ? 0 : (file.size + chunkSize - 1) ~/ chunkSize,
          ),
      ],
    );
    transfers[id] = transfer;
    for (final file in transfer.files) {
      chunksByFile[file.id] = {};
    }
    return transfer;
  }

  @override
  Future<FileChunkState> getFileChunkState(
    String transferId,
    String fileId,
  ) async {
    final transfer = transfers[transferId]!;
    final file = transfer.files.firstWhere((f) => f.id == fileId);
    final received = chunksByFile[fileId]!.keys.toSet();
    final bitmap = List<int>.filled((file.chunkCount + 7) ~/ 8, 0);
    for (final index in received) {
      bitmap[index ~/ 8] |= 1 << (index % 8);
    }
    return FileChunkState.fromJson({
      'file_id': fileId,
      'size': file.size,
      'chunk_size': transfer.chunkSize,
      'chunk_count': file.chunkCount,
      'received_chunks': received.length,
      'bitmap': file.chunkCount == 0 ? '' : base64.encode(bitmap),
    });
  }

  @override
  Future<ChunkUploadResult> putChunk({
    required String transferId,
    required String fileId,
    required int index,
    required List<int> bytes,
    required String chunkSha256,
  }) async {
    _inFlightPuts++;
    if (_inFlightPuts > maxInFlightPuts) maxInFlightPuts = _inFlightPuts;
    try {
      if (putDelay > Duration.zero) await Future<void>.delayed(putDelay);
      putLog.add('$fileId:$index');
      final failures = putFailures['$fileId:$index'];
      if (failures != null && failures.isNotEmpty) {
        throw failures.removeAt(0);
      }
      if (sha256OfBytes(bytes) != chunkSha256) {
        throw const RelayDropApiException(
          statusCode: 422,
          code: RelayDropErrorCode.chunkHashMismatch,
          rawCode: 'chunk_hash_mismatch',
          message: 'chunk hash mismatch',
        );
      }
      chunksByFile[fileId]![index] = List<int>.of(bytes);
      final transfer = transfers[transferId]!;
      final file = transfer.files.firstWhere((f) => f.id == fileId);
      return ChunkUploadResult(
        fileId: fileId,
        index: index,
        receivedChunks: chunksByFile[fileId]!.length,
        chunkCount: file.chunkCount,
      );
    } finally {
      _inFlightPuts--;
    }
  }

  @override
  Future<Transfer> completeTransfer(String transferId) async {
    completeCalls++;
    final hook = onBeforeCompleteOnce;
    if (hook != null) {
      onBeforeCompleteOnce = null;
      hook();
    }
    final transfer = transfers[transferId]!;
    if (completeIncompleteOnce) {
      completeIncompleteOnce = false;
      throw RelayDropApiException(
        statusCode: 409,
        code: RelayDropErrorCode.incompleteUpload,
        rawCode: 'incomplete_upload',
        message: 'some chunks are missing',
        details: {
          'missing': [
            {'file_id': transfer.files.first.id, 'missing_chunks': 1},
          ],
        },
      );
    }
    for (final file in transfer.files) {
      final chunks = chunksByFile[file.id]!;
      if (chunks.length != file.chunkCount) {
        throw const RelayDropApiException(
          statusCode: 409,
          code: RelayDropErrorCode.incompleteUpload,
          rawCode: 'incomplete_upload',
          message: 'some chunks are missing',
        );
      }
      final assembled = <int>[
        for (var i = 0; i < file.chunkCount; i++) ...chunks[i]!,
      ];
      if (sha256OfBytes(assembled) != file.sha256) {
        throw const RelayDropApiException(
          statusCode: 422,
          code: RelayDropErrorCode.fileHashMismatch,
          rawCode: 'file_hash_mismatch',
          message: 'file hash mismatch',
        );
      }
      contentByFile[file.id] = assembled;
    }
    final ready = _withStatus(transfer, TransferStatus.ready);
    transfers[transferId] = ready;
    return ready;
  }

  @override
  Future<DownloadResponse> downloadFile({
    required String transferId,
    required String fileId,
    int? rangeStart,
    int? rangeEnd,
    String? ifRangeEtag,
  }) async {
    downloadCalls++;
    downloadRangeStarts.add(rangeStart);
    final content = contentByFile[fileId]!;
    if (rangeNotSatisfiableOnce && rangeStart != null) {
      rangeNotSatisfiableOnce = false;
      throw const RelayDropApiException(
        statusCode: 416,
        code: RelayDropErrorCode.rangeNotSatisfiable,
        rawCode: 'range_not_satisfiable',
        message: 'out of range',
      );
    }
    if (rangeStart != null &&
        rangeStart >= content.length &&
        content.isNotEmpty) {
      throw const RelayDropApiException(
        statusCode: 416,
        code: RelayDropErrorCode.rangeNotSatisfiable,
        rawCode: 'range_not_satisfiable',
        message: 'out of range',
      );
    }
    final start = (rangeStart != null && !ignoreRange) ? rangeStart : 0;
    final slice = content.sublist(start);
    final failAfter = downloadFailAfterBytes.isEmpty
        ? null
        : downloadFailAfterBytes.removeAt(0);
    Stream<List<int>> body() async* {
      if (failAfter != null && failAfter < slice.length) {
        yield slice.sublist(0, failAfter);
        throw Exception('connection reset');
      }
      // 分小片产出，模拟流式。
      var offset = 0;
      while (offset < slice.length) {
        final end = offset + 3 > slice.length ? slice.length : offset + 3;
        yield slice.sublist(offset, end);
        offset = end;
      }
    }

    return DownloadResponse(
      statusCode: start > 0 ? 206 : 200,
      body: body(),
      headers: const {},
      contentLength: slice.length,
      contentRange: start > 0
          ? ContentRange(
              start: start,
              end: content.length - 1,
              totalSize: content.length,
            )
          : null,
      etag: '"${sha256OfBytes(content)}"',
    );
  }

  Transfer _ensureTransfer(String transferId) => transfers.putIfAbsent(
        transferId,
        () => Transfer(
          id: transferId,
          type: TransferType.files,
          status: TransferStatus.accepted,
          senderDeviceId: 'peer',
          senderNameSnapshot: 'peer',
          recipientDeviceId: 'self',
          totalSize: 0,
          chunkSize: chunkSize,
          files: const [],
        ),
      );

  @override
  Future<Transfer> ackTransfer(String transferId) async {
    ackCalls++;
    final done =
        _withStatus(_ensureTransfer(transferId), TransferStatus.completed);
    transfers[transferId] = done;
    return done;
  }

  @override
  Future<Transfer> cancelTransfer(String transferId) async {
    cancelCalls++;
    final cancelled = _withStatus(
      _ensureTransfer(transferId),
      TransferStatus.cancelled,
    );
    transfers[transferId] = cancelled;
    return cancelled;
  }
}
