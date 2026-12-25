import 'package:core_transfer/core_transfer.dart';
import 'package:test/test.dart';

import 'fake_client.dart';

void main() {
  late FakeRelayDropClient fake;
  late List<int> content;
  late DownloadFileSpec spec;

  DownloadEngine engine() => DownloadEngine(
        fake,
        retryPolicy: const RetryPolicy(
          maxAttempts: 4,
          initialDelay: Duration(milliseconds: 10),
          jitterFactor: 0,
        ),
        sleeper: (_) async {},
      );

  DownloadJob job() => DownloadJob(transferId: 'transfer-1', files: [spec]);

  setUp(() {
    fake = FakeRelayDropClient();
    content = List.generate(20, (i) => i * 3 % 256);
    fake.contentByFile['file-1'] = content;
    spec = DownloadFileSpec(
      id: 'file-1',
      name: 'a.bin',
      size: content.length,
      sha256: sha256OfBytes(content),
    );
  });

  test('完整下载并校验哈希，可选 ack', () async {
    final sink = MemoryDownloadSink();
    final result = await engine().download(
      job(),
      sinkFactory: (_) => sink,
      acknowledgeOnSuccess: true,
    );
    expect(sink.bytes, content);
    expect(result.acknowledged, isTrue);
    expect(fake.ackCalls, 1);
    expect(result.files.single.resumedBytes, 0);
  });

  test('Range 续传：从残片长度处继续', () async {
    final sink = MemoryDownloadSink(content.sublist(0, 7));
    final result = await engine().download(job(), sinkFactory: (_) => sink);
    expect(fake.downloadRangeStarts, [7]);
    expect(sink.bytes, content);
    expect(result.files.single.resumedBytes, 7);
  });

  test('服务端忽略 Range 回 200 全文时截断重写', () async {
    fake.ignoreRange = true;
    // 残片前缀是坏的：若引擎错误地拼接，哈希校验必失败。
    final sink = MemoryDownloadSink([99, 99, 99]);
    await engine().download(job(), sinkFactory: (_) => sink);
    expect(sink.bytes, content);
  });

  test('下载中途断流后从新落盘长度续传', () async {
    fake.downloadFailAfterBytes.add(5);
    final sink = MemoryDownloadSink();
    await engine().download(job(), sinkFactory: (_) => sink);
    expect(fake.downloadRangeStarts, [null, 5]);
    expect(sink.bytes, content);
  });

  test('416 时清残片从头下载', () async {
    fake.rangeNotSatisfiableOnce = true;
    final sink = MemoryDownloadSink(content.sublist(0, 6));
    await engine().download(job(), sinkFactory: (_) => sink);
    expect(fake.downloadRangeStarts, [6, null]);
    expect(sink.bytes, content);
  });

  test('残片比声明还大时清掉重下', () async {
    final sink = MemoryDownloadSink(List.filled(30, 1));
    await engine().download(job(), sinkFactory: (_) => sink);
    expect(fake.downloadRangeStarts, [null]);
    expect(sink.bytes, content);
  });

  test('已完整落盘时不发请求，只校验', () async {
    final sink = MemoryDownloadSink(content);
    final result = await engine().download(job(), sinkFactory: (_) => sink);
    expect(fake.downloadCalls, 0);
    expect(result.files.single.resumedBytes, content.length);
  });

  test('哈希校验失败：抛错、截断坏文件、不 ack', () async {
    fake.contentByFile['file-1'] = List.filled(20, 42); // 与 spec 哈希不符
    final sink = MemoryDownloadSink();
    await expectLater(
      engine().download(
        job(),
        sinkFactory: (_) => sink,
        acknowledgeOnSuccess: true,
      ),
      throwsA(isA<HashMismatchException>()),
    );
    expect(await sink.length(), 0);
    expect(fake.ackCalls, 0);
  });

  test('空文件下载', () async {
    fake.contentByFile['file-1'] = const [];
    final emptySpec = DownloadFileSpec(
      id: 'file-1',
      name: 'empty.txt',
      size: 0,
      sha256: sha256OfBytes(const []),
    );
    final sink = MemoryDownloadSink();
    final result = await engine().download(
      DownloadJob(transferId: 't', files: [emptySpec]),
      sinkFactory: (_) => sink,
    );
    expect(result.totalBytes, 0);
    expect(fake.downloadCalls, 0);
  });

  test('取消后残片保留供续传', () async {
    final token = CancelToken();
    final sink = MemoryDownloadSink(content.sublist(0, 4));
    await expectLater(
      engine().download(
        job(),
        sinkFactory: (_) => sink,
        cancelToken: token,
        onProgress: (progress) {
          if (progress.phase == TransferPhase.downloading &&
              progress.transferredBytes > 4) {
            token.cancel();
          }
        },
      ),
      throwsA(isA<TransferCancelledException>()),
    );
    final partial = await sink.length();
    expect(partial, greaterThan(4));
    expect(partial, lessThan(content.length));
    expect(sink.bytes, content.sublist(0, partial));
  });

  test('多文件顺序下载，进度累计', () async {
    final content2 = List.generate(5, (i) => 100 + i);
    fake.contentByFile['file-2'] = content2;
    final spec2 = DownloadFileSpec(
      id: 'file-2',
      name: 'b.bin',
      size: content2.length,
      sha256: sha256OfBytes(content2),
    );
    final sinks = <String, MemoryDownloadSink>{};
    final progress = <TransferProgress>[];
    final result = await engine().download(
      DownloadJob(transferId: 't', files: [spec, spec2]),
      sinkFactory: (file) => sinks[file.id] = MemoryDownloadSink(),
      onProgress: progress.add,
    );
    expect(result.totalBytes, 25);
    expect(sinks['file-1']!.bytes, content);
    expect(sinks['file-2']!.bytes, content2);
    expect(progress.last.phase, TransferPhase.completed);
    expect(progress.last.completedFiles, 2);
  });
}
