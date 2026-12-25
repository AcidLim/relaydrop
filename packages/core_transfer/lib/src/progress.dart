/// 传输进度模型：引擎回调与队列状态流共用。
library;

/// 传输所处阶段。
enum TransferPhase {
  /// 排队等待（队列）。
  queued,

  /// 上传前流式计算整文件哈希。
  hashing,

  /// 正在创建传输（POST /transfers）。
  creating,

  /// 分块上传中。
  uploading,

  /// 上传完成确认中（POST complete，含补块轮次）。
  completing,

  /// 下载中（Range 续传）。
  downloading,

  /// 下载后整文件哈希校验中。
  verifying,

  /// 确认收妥中（POST ack）。
  acknowledging,

  /// 成功结束。
  completed,

  /// 失败结束。
  failed,

  /// 被取消。
  cancelled,
}

/// 一次进度快照。[transferredBytes] 的含义随阶段而定：
/// hashing 阶段是已哈希字节数；uploading 阶段是服务端已确认字节数
/// （含断点续传跳过的部分）；downloading 阶段是已落盘字节数
/// （含续传前缀）。同一阶段内单调不减。
class TransferProgress {
  const TransferProgress({
    required this.phase,
    required this.totalBytes,
    required this.transferredBytes,
    this.transferId,
    this.currentFileIndex,
    this.currentFileName,
    this.totalFiles,
    this.completedFiles = 0,
  });

  final TransferPhase phase;

  /// 服务端传输 ID；创建前（hashing 阶段）为 null。
  /// UI 应在拿到它后持久化，崩溃重启后靠 resumeUpload 续传。
  final String? transferId;
  final int totalBytes;
  final int transferredBytes;
  final int? currentFileIndex;
  final String? currentFileName;
  final int? totalFiles;
  final int completedFiles;

  /// 0–1。totalBytes 为 0（全是空文件）时按阶段给 0 或 1。
  double get fraction {
    if (totalBytes <= 0) {
      return phase == TransferPhase.completed ? 1 : 0;
    }
    return (transferredBytes / totalBytes).clamp(0, 1).toDouble();
  }

  @override
  String toString() =>
      'TransferProgress(${phase.name}, '
      '$transferredBytes/$totalBytes)';
}
