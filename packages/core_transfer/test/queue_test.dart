import 'dart:async';

import 'package:core_protocol/core_protocol.dart' as protocol;
import 'package:core_transfer/core_transfer.dart';
import 'package:test/test.dart';

import 'fake_client.dart';

void main() {
  late FakeRelayDropClient fake;
  late TransferQueue queue;

  setUp(() {
    fake = FakeRelayDropClient(chunkSize: 4);
    queue = TransferQueue(
      uploadEngine: UploadEngine(fake, sleeper: (_) async {}),
      downloadEngine: DownloadEngine(fake, sleeper: (_) async {}),
    );
  });

  tearDown(() async {
    await queue.dispose();
  });

  UploadTask uploadTask(String name, List<int> bytes) => UploadTask(
        job: UploadJob(
          recipientDeviceId: 'phone',
          files: [MemoryFileSource(name: name, bytes: bytes)],
        ),
      );

  test('任务排队串行执行，状态流可观测', () async {
    fake.putDelay = const Duration(milliseconds: 20);
    final first = queue.enqueue(uploadTask('a.bin', List.filled(12, 1)));
    final second = queue.enqueue(uploadTask('b.bin', List.filled(8, 2)));

    // 入队后立刻：第一个 running，第二个 queued（并发上限 1）。
    expect(queue.stateOf(first)!.status, TransferTaskStatus.running);
    expect(queue.stateOf(second)!.status, TransferTaskStatus.queued);

    final firstDone = await queue.waitFor(first);
    final secondDone = await queue.waitFor(second);
    expect(firstDone.status, TransferTaskStatus.completed);
    expect(secondDone.status, TransferTaskStatus.completed);
    expect(firstDone.uploadResult, isNotNull);
    expect(firstDone.transferId, isNotNull);
    expect(queue.snapshot, hasLength(2));
  });

  test('取消排队中的任务：不运行、不创建传输', () async {
    fake.putDelay = const Duration(milliseconds: 30);
    final first = queue.enqueue(uploadTask('a.bin', List.filled(12, 1)));
    final second = queue.enqueue(uploadTask('b.bin', List.filled(8, 2)));
    queue.cancel(second);

    expect((await queue.waitFor(second)).status, TransferTaskStatus.cancelled);
    expect((await queue.waitFor(first)).status, TransferTaskStatus.completed);
    expect(fake.createCalls, 1);
  });

  test('失败任务状态带 error，不影响后续任务', () async {
    fake.createError = const protocol.RelayDropApiException(
      statusCode: 507,
      code: protocol.RelayDropErrorCode.quotaExceeded,
      rawCode: 'quota_exceeded',
      message: 'storage quota exceeded',
    );
    final failing = queue.enqueue(uploadTask('a.bin', [1]));
    final failedState = await queue.waitFor(failing);
    expect(failedState.status, TransferTaskStatus.failed);
    expect(failedState.error, isA<protocol.RelayDropApiException>());

    fake.createError = null;
    final ok = queue.enqueue(uploadTask('b.bin', [2]));
    expect((await queue.waitFor(ok)).status, TransferTaskStatus.completed);
  });

  test('重复任务 ID 报错', () async {
    queue.enqueue(
      UploadTask(
        id: 'fixed',
        job: UploadJob(
          recipientDeviceId: 'phone',
          files: [
            MemoryFileSource(name: 'a.bin', bytes: [1]),
          ],
        ),
      ),
    );
    expect(
      () => queue.enqueue(
        UploadTask(
          id: 'fixed',
          job: UploadJob(
            recipientDeviceId: 'phone',
            files: [
              MemoryFileSource(name: 'b.bin', bytes: [2]),
            ],
          ),
        ),
      ),
      throwsArgumentError,
    );
    await queue.waitFor('fixed');
  });

  test('下载任务走队列并 ack', () async {
    final content = List.generate(9, (i) => i);
    fake.contentByFile['file-1'] = content;
    final sink = MemoryDownloadSink();
    final id = queue.enqueue(
      DownloadTask(
        job: DownloadJob(
          transferId: 'transfer-1',
          files: [
            DownloadFileSpec(
              id: 'file-1',
              name: 'a.bin',
              size: content.length,
              sha256: sha256OfBytes(content),
            ),
          ],
        ),
        sinkFactory: (_) => sink,
        acknowledgeOnSuccess: true,
      ),
    );
    final done = await queue.waitFor(id);
    expect(done.status, TransferTaskStatus.completed);
    expect(done.downloadResult!.acknowledged, isTrue);
    expect(sink.bytes, content);
  });

  test('重试策略：指数退避、封顶、Retry-After 优先', () {
    const policy = RetryPolicy(
      initialDelay: Duration(milliseconds: 100),
      maxDelay: Duration(milliseconds: 250),
      jitterFactor: 0,
    );
    expect(policy.delayFor(1), const Duration(milliseconds: 100));
    expect(policy.delayFor(2), const Duration(milliseconds: 200));
    expect(policy.delayFor(3), const Duration(milliseconds: 250));
    expect(
      policy.delayFor(1, retryAfter: const Duration(seconds: 17)),
      const Duration(seconds: 17),
    );
    expect(
      policy.delayFor(1, retryAfter: const Duration(hours: 2)),
      const Duration(minutes: 5),
    );
  });

  test('哈希工具与空文件哈希一致', () async {
    expect(
      sha256OfBytes(const []),
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    );
    expect(
      await sha256OfStream(
        Stream.fromIterable([
          [1, 2],
          [3],
        ]),
      ),
      sha256OfBytes([1, 2, 3]),
    );
  });

  test('isolate 事件编码往返', () {
    const state = TransferTaskState(
      id: 'task-1',
      isUpload: true,
      status: TransferTaskStatus.failed,
      transferId: 'transfer-9',
      error: protocol.RelayDropApiException(
        statusCode: 507,
        code: protocol.RelayDropErrorCode.quotaExceeded,
        rawCode: 'quota_exceeded',
        message: 'storage quota exceeded',
      ),
    );
    final event = TransferIsolateEvent.fromMap(encodeTaskState(state));
    expect(event.taskId, 'task-1');
    expect(event.status, 'failed');
    expect(event.errorCode, 'quota_exceeded');
    expect(event.isFinished, isTrue);
  });
}
