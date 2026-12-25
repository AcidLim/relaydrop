/// core_transfer：分块上传/下载引擎、传输队列与 isolate 入口。
/// 纯 Dart，禁止 import Flutter（AGENT.md 硬性规则）；
/// 文件源用 core_domain 的 FileSource 抽象，落盘用本包的 DownloadSink，
/// 核心层不使用路径字符串。
library;

export 'package:core_domain/core_domain.dart'
    show FileSource, FunctionFileSource, MemoryFileSource;

export 'src/cancel.dart';
export 'src/download_engine.dart';
export 'src/hashing.dart';
export 'src/isolate_runner.dart';
export 'src/progress.dart';
export 'src/queue.dart';
export 'src/retry.dart';
export 'src/sink.dart';
export 'src/upload_engine.dart';
