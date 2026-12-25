import 'package:core_protocol/core_protocol.dart' as protocol;
import 'package:core_transfer/core_transfer.dart';
import 'package:test/test.dart';

import 'fake_client.dart';

void main() {
  late FakeRelayDropClient fake;
  late List<Duration> sleeps;

  UploadEngine engine({
    int maxConcurrentChunks = 3,
    RetryPolicy retryPolicy = const RetryPolicy(
      maxAttempts: 4,
      initialDelay: Duration(milliseconds: 100),
      jitterFactor: 0,
    ),
  }) =>
      UploadEngine(
        fake,
        maxConcurrentChunks: maxConcurrentChunks,
        retryPolicy: retryPolicy,
        sleeper: (delay) async {
          sleeps.add(delay);
        },
      );

  setUp(() {
    fake = FakeRelayDropClient(chunkSize: 4);
    sleeps = [];
  });

  test('planChunks 切分（含空文件与尾块）', () {
    expect(planChunks(size: 0, chunkSize: 4), isEmpty);
    expect(planChunks(size: 10, chunkSize: 4), [
      const ChunkRange(index: 0, offset: 0, length: 4),
      const ChunkRange(index: 1, offset: 4, length: 4),
      const ChunkRange(index: 2, offset: 8, length: 2),
    ]);
  });

  test('完整上传：哈希→创建→分块→complete，文件名清洗', () async {
    final progress = <TransferProgress>[];
    String? createdId;
    final result = await engine().upload(
      UploadJob(
        recipientDeviceId: 'phone',
        message: '照片',
        files: [
          MemoryFileSource(
            name: '../../etc/photo.jpg',
            bytes: List.generate(10, (i) => i),
            mime: 'image/jpeg',
            chunkLength: 3,
          ),
          MemoryFileSource(name: 'empty.txt', bytes: const []),
        ],
      ),
      onProgress: progress.add,
      onTransferCreated: (transfer) => createdId = transfer.id,
    );

    expect(result.transfer.status, protocol.TransferStatus.ready);
    expect(result.totalBytes, 10);
    expect(result.resumedBytes, 0);
    expect(createdId, result.transfer.id);
    expect(fake.lastCreateFiles!.map((f) => f.name), [
      'photo.jpg',
      'empty.txt',
    ]);
    // 10 字节 / 4 字节块 = 3 块；空文件 0 块。
    expect(fake.putLog, hasLength(3));
    expect(progress.last.phase, TransferPhase.completed);
    expect(progress.last.fraction, 1);
    expect(progress.any((p) => p.phase == TransferPhase.hashing), isTrue);
    // 服务端拼回的内容与源一致。
    final fileId = result.transfer.files.first.id;
    expect(fake.contentByFile[fileId], List.generate(10, (i) => i));
  });

  test('并发上限生效且确实并行', () async {
    fake.putDelay = const Duration(milliseconds: 30);
    await engine(maxConcurrentChunks: 3).upload(
      UploadJob(
        recipientDeviceId: 'phone',
        files: [MemoryFileSource(name: 'big.bin', bytes: List.filled(40, 7))],
      ),
    );
    expect(fake.putLog, hasLength(10));
    expect(fake.maxInFlightPuts, lessThanOrEqualTo(3));
    expect(fake.maxInFlightPuts, greaterThan(1));
  });

  test('传输层失败退避重试后成功', () async {
    // 先创建一笔拿到 fileId 再注入失败太绕：改用 putFailures 的通配方式——
    // 这里直接预知假服务端的 ID 规则（transfer-1 / file-2）。
    fake.putFailures['file-2:1'] = [
      const protocol.RelayDropTransportException('conn reset'),
      const protocol.RelayDropTransportException('conn reset'),
    ];
    final result = await engine().upload(
      UploadJob(
        recipientDeviceId: 'phone',
        files: [MemoryFileSource(name: 'a.bin', bytes: List.filled(12, 1))],
      ),
    );
    expect(result.transfer.status, protocol.TransferStatus.ready);
    expect(sleeps, [
      const Duration(milliseconds: 100),
      const Duration(milliseconds: 200),
    ]);
  });

  test('重试耗尽后抛出，服务端传输保持 uploading 可续传', () async {
    fake.putFailures['file-2:0'] = List.generate(
      10,
      (_) => const protocol.RelayDropTransportException('down'),
    );
    await expectLater(
      engine(
        retryPolicy: const RetryPolicy(maxAttempts: 3, jitterFactor: 0),
      ).upload(
        UploadJob(
          recipientDeviceId: 'phone',
          files: [MemoryFileSource(name: 'a.bin', bytes: List.filled(4, 1))],
        ),
      ),
      throwsA(isA<protocol.RelayDropTransportException>()),
    );
    expect(fake.putLog.where((entry) => entry == 'file-2:0'), hasLength(3));
    expect(
      fake.transfers.values.single.status,
      protocol.TransferStatus.uploading,
    );
  });

  test('不可重试的业务错误立即抛出', () async {
    fake.putFailures['file-2:0'] = [
      const protocol.RelayDropApiException(
        statusCode: 409,
        code: protocol.RelayDropErrorCode.invalidStateTransition,
        rawCode: 'invalid_state_transition',
        message: 'not uploading',
      ),
    ];
    await expectLater(
      engine().upload(
        UploadJob(
          recipientDeviceId: 'phone',
          files: [MemoryFileSource(name: 'a.bin', bytes: List.filled(4, 1))],
        ),
      ),
      throwsA(isA<protocol.RelayDropApiException>()),
    );
    expect(fake.putLog, hasLength(1));
    expect(sleeps, isEmpty);
  });

  test('断点续传：只补位图缺失的块', () async {
    final bytes = List.generate(14, (i) => i); // 4 块：4/4/4/2
    final transfer = await fake.createTransfer(
      recipientDeviceId: 'phone',
      files: [
        protocol.CreateTransferFile(
          name: 'a.bin',
          size: bytes.length,
          sha256: sha256OfBytes(bytes),
        ),
      ],
    );
    final fileId = transfer.files.single.id;
    // 模拟上次已传完第 0、2 块。
    for (final index in [0, 2]) {
      final chunk = bytes.sublist(index * 4, index * 4 + 4);
      await fake.putChunk(
        transferId: transfer.id,
        fileId: fileId,
        index: index,
        bytes: chunk,
        chunkSha256: sha256OfBytes(chunk),
      );
    }
    fake.putLog.clear();

    final result = await engine().resumeUpload(
      transfer: transfer,
      files: [MemoryFileSource(name: 'a.bin', bytes: bytes)],
    );
    expect(result.transfer.status, protocol.TransferStatus.ready);
    expect(result.resumedBytes, 8);
    expect(fake.putLog.toSet(), {'$fileId:1', '$fileId:3'});
  });

  test('complete 返回 incomplete 时查位图补块再重试', () async {
    fake.completeIncompleteOnce = true;
    final result = await engine().upload(
      UploadJob(
        recipientDeviceId: 'phone',
        files: [MemoryFileSource(name: 'a.bin', bytes: List.filled(8, 3))],
      ),
    );
    expect(result.transfer.status, protocol.TransferStatus.ready);
    expect(fake.completeCalls, 2);
  });

  test('file_hash_mismatch 时整文件覆盖重传一轮', () async {
    // complete 前把服务端存的第 0 块改坏（等长），整文件哈希必不符。
    fake.onBeforeCompleteOnce = () {
      final fileId = fake.chunksByFile.keys.single;
      fake.chunksByFile[fileId]![0] = [99, 99, 99, 99];
    };
    final result = await engine().upload(
      UploadJob(
        recipientDeviceId: 'phone',
        files: [MemoryFileSource(name: 'a.bin', bytes: List.filled(8, 3))],
      ),
    );
    expect(result.transfer.status, protocol.TransferStatus.ready);
    expect(fake.completeCalls, 2);
    // 首轮 2 块 + 重传 2 块。
    expect(fake.putLog, hasLength(4));
  });

  test('取消：上传开始前取消则不发任何块', () async {
    final token = CancelToken();
    await expectLater(
      engine().upload(
        UploadJob(
          recipientDeviceId: 'phone',
          files: [MemoryFileSource(name: 'a.bin', bytes: List.filled(12, 1))],
        ),
        cancelToken: token,
        onProgress: (progress) {
          if (progress.phase == TransferPhase.uploading) token.cancel();
        },
      ),
      throwsA(isA<TransferCancelledException>()),
    );
    expect(fake.putLog, isEmpty);
    // 默认不取消服务端传输，保留续传机会。
    expect(fake.cancelCalls, 0);
  });

  test('取消并要求释放配额时顺带 cancel 服务端传输', () async {
    final token = CancelToken();
    await expectLater(
      engine().upload(
        UploadJob(
          recipientDeviceId: 'phone',
          files: [MemoryFileSource(name: 'a.bin', bytes: List.filled(12, 1))],
        ),
        cancelToken: token,
        cancelServerTransferOnCancel: true,
        onProgress: (progress) {
          if (progress.phase == TransferPhase.uploading) token.cancel();
        },
      ),
      throwsA(isA<TransferCancelledException>()),
    );
    expect(fake.cancelCalls, 1);
  });

  test('创建传输的配额错误不重试、直接抛出', () async {
    fake.createError = const protocol.RelayDropApiException(
      statusCode: 507,
      code: protocol.RelayDropErrorCode.quotaExceeded,
      rawCode: 'quota_exceeded',
      message: 'storage quota exceeded',
    );
    await expectLater(
      engine().upload(
        UploadJob(
          recipientDeviceId: 'phone',
          files: [
            MemoryFileSource(name: 'a.bin', bytes: [1]),
          ],
        ),
      ),
      throwsA(
        isA<protocol.RelayDropApiException>().having(
          (e) => e.code,
          'code',
          protocol.RelayDropErrorCode.quotaExceeded,
        ),
      ),
    );
    expect(fake.createCalls, 1);
  });

  test('创建传输被 429 明确拒绝时可重试', () async {
    fake.createRateLimitTimes = 2;
    final result = await engine().upload(
      UploadJob(
        recipientDeviceId: 'phone',
        files: [
          MemoryFileSource(name: 'a.bin', bytes: [1, 2, 3]),
        ],
      ),
    );
    expect(result.transfer.status, protocol.TransferStatus.ready);
    expect(fake.createCalls, 3);
  });

  test('文件源大小与实际不符时哈希阶段报错', () async {
    final lying = FunctionFileSource(
      name: 'a.bin',
      size: 10,
      opener: () => Stream.value([1, 2, 3]),
    );
    await expectLater(
      engine().upload(UploadJob(recipientDeviceId: 'phone', files: [lying])),
      throwsA(isA<FileSourceSizeMismatchException>()),
    );
    expect(fake.createCalls, 0);
  });

  test('清洗后为空的文件名提前报错', () async {
    await expectLater(
      engine().upload(
        UploadJob(
          recipientDeviceId: 'phone',
          files: [
            MemoryFileSource(name: '...', bytes: [1]),
          ],
        ),
      ),
      throwsArgumentError,
    );
    expect(fake.createCalls, 0);
  });

  test('resumeUpload 对已 ready 的传输直接返回', () async {
    final bytes = [1, 2, 3];
    final result = await engine().upload(
      UploadJob(
        recipientDeviceId: 'phone',
        files: [MemoryFileSource(name: 'a.bin', bytes: bytes)],
      ),
    );
    final resumed = await engine().resumeUpload(
      transfer: result.transfer,
      files: [MemoryFileSource(name: 'a.bin', bytes: bytes)],
    );
    expect(resumed.resumedBytes, 3);
  });

  test('resumeUpload 对已拒收的传输抛 ResumeStaleException', () async {
    final bytes = [1, 2, 3];
    final result = await engine().upload(
      UploadJob(
        recipientDeviceId: 'phone',
        files: [MemoryFileSource(name: 'a.bin', bytes: bytes)],
      ),
    );
    final rejected = protocol.Transfer(
      id: result.transfer.id,
      type: result.transfer.type,
      status: protocol.TransferStatus.rejected,
      senderDeviceId: result.transfer.senderDeviceId,
      senderNameSnapshot: result.transfer.senderNameSnapshot,
      recipientDeviceId: result.transfer.recipientDeviceId,
      totalSize: result.transfer.totalSize,
      chunkSize: result.transfer.chunkSize,
      files: result.transfer.files,
    );
    await expectLater(
      engine().resumeUpload(
        transfer: rejected,
        files: [MemoryFileSource(name: 'a.bin', bytes: bytes)],
      ),
      throwsA(isA<ResumeStaleException>()),
    );
  });

  test('createTransfer 传输层失败退避重试（幂等键不变）', () async {
    fake.createTransportFailTimes = 2;
    final result = await engine().upload(
      UploadJob(
        recipientDeviceId: 'phone',
        files: [MemoryFileSource(name: 'a.bin', bytes: [1, 2, 3])],
      ),
    );
    expect(result.transfer.status, protocol.TransferStatus.ready);
    expect(fake.createCalls, 3);
    expect(fake.lastIdempotencyKey, isNotNull);
  });
}
