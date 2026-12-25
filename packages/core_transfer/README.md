# core_transfer

分块上传/下载引擎、传输队列与 isolate 入口。纯 Dart，不依赖 Flutter。
文件源用 core_domain 的 `FileSource`，落盘用本包的 `DownloadSink`，
核心层不使用路径字符串。

## 公开 API 一览（T07 接线照此）

```dart
final client = RelayDropClient(baseUri: serverUri, deviceToken: token);
final queue = TransferQueue(
  uploadEngine: UploadEngine(client),     // maxConcurrentChunks 默认 3
  downloadEngine: DownloadEngine(client),
);
queue.states.listen((state) { /* 更新 UI：status/progress/error */ });

final uploadId = queue.enqueue(UploadTask(
  job: UploadJob(recipientDeviceId: deviceId, files: [fileSource], message: '…'),
  onTransferCreated: (transferId) { /* 持久化，崩溃后 resumeUpload */ },
));

final downloadId = queue.enqueue(DownloadTask(
  job: DownloadJob.fromTransfer(transfer),       // 先 accept 再入队
  sinkFactory: (spec) => platformSinkFor(spec),  // 平台层决定落盘位置
  acknowledgeOnSuccess: true,
));

queue.cancel(uploadId);
final done = await queue.waitFor(downloadId);    // 失败看 done.error
```

- `UploadEngine.upload(job)`：哈希→创建→查位图→并发传缺失块→complete；
  `resumeUpload(transfer:, files:)` 断点续传。complete 的
  incomplete 自动补块、file_hash_mismatch 整文件重传一轮。
  创建传输非幂等，只重试 429。失败/取消后服务端保持 uploading 可续传。
- `DownloadEngine.download(job, sinkFactory:)`：Range 续传（依据 sink
  已落盘长度）、断流重试续传、整文件 SHA-256 校验、失败截断坏文件
  且不 ack（`HashMismatchException`）。
- `DownloadSink`：`length/append/flush/close/openRead/truncate`。
  与 platform_api 的对齐：建议 platform_api 采用同一形状，
  否则组装层写适配器；接口里不要出现 dart:io 类型。
- `CancelToken` 协作式取消；`RetryPolicy` 指数退避+抖动，
  尊重 Retry-After；`TransferProgress` 阶段与字节进度。
- isolate：平台顶层函数调 `runTransferIsolate(replyPort,
  resolveSource:…, resolveSink:…)`，UI 侧用
  `TransferIsolateCommand.*` 发命令、收 `TransferIsolateEvent`。
  sourceRef/sinkRef 是不透明平台句柄，只在 isolate 内由 resolver 解释。

## 依赖

`core_protocol`、`core_domain`（path），`crypto`（SHA-256 流式计算，
标准库无哈希实现）。
