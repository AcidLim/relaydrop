/// core_domain：纯业务层——实体、用例、仓储接口与文件源抽象。
/// 不含 IO 实现，禁止 import Flutter 与任何平台插件（AGENT.md 硬性规则）。
library;

export 'src/entities.dart';
export 'src/file_source.dart';
export 'src/repositories.dart';
export 'src/usecases.dart';
export 'src/validation.dart';
