/// 协议错误码（protocol.md §8）与统一异常类型。
///
/// 客户端按 [RelayDropApiException.code] 分支处理，永远不解析 message。
library;

/// 服务端错误码。未知 code（协议次版本新增）映射为 [unknown]，
/// 原始字符串保留在 [RelayDropApiException.rawCode] 中。
enum RelayDropErrorCode {
  invalidRequest('invalid_request'),
  unauthorized('unauthorized'),
  invalidCredentials('invalid_credentials'),
  deviceNotFound('device_not_found'),
  transferNotFound('transfer_not_found'),
  fileNotFound('file_not_found'),
  notFound('not_found'),
  recipientUnavailable('recipient_unavailable'),
  invalidStateTransition('invalid_state_transition'),
  incompleteUpload('incomplete_upload'),
  fileTooLarge('file_too_large'),
  transferTooLarge('transfer_too_large'),
  rangeNotSatisfiable('range_not_satisfiable'),
  cannotSendToSelf('cannot_send_to_self'),
  tooManyFiles('too_many_files'),
  chunkHashMismatch('chunk_hash_mismatch'),
  fileHashMismatch('file_hash_mismatch'),
  protocolVersionUnsupported('protocol_version_unsupported'),
  rateLimited('rate_limited'),
  internalError('internal_error'),
  storageUnavailable('storage_unavailable'),
  quotaExceeded('quota_exceeded'),
  unknown('');

  const RelayDropErrorCode(this.wireName);

  /// 协议中的字符串形式。
  final String wireName;

  static RelayDropErrorCode fromWire(String? value) {
    for (final code in values) {
      if (code != unknown && code.wireName == value) return code;
    }
    return unknown;
  }

  /// 该错误是否值得原样重试（退避后）。
  ///
  /// [chunkHashMismatch] 可重传同一块（传输途中损坏时服务端未记收）；
  /// [incompleteUpload] / [fileHashMismatch] 需要先补块/重传再 complete，
  /// 不属于"原样重试"，由上传引擎单独处理，故此处为 false。
  bool get isRetryable => switch (this) {
    RelayDropErrorCode.rateLimited ||
    RelayDropErrorCode.internalError ||
    RelayDropErrorCode.storageUnavailable ||
    RelayDropErrorCode.chunkHashMismatch => true,
    _ => false,
  };
}

/// 服务端返回的业务错误（protocol.md §1.3）。
class RelayDropApiException implements Exception {
  const RelayDropApiException({
    required this.statusCode,
    required this.code,
    required this.rawCode,
    required this.message,
    this.details,
    this.retryAfter,
  });

  /// HTTP 状态码。
  final int statusCode;

  /// 机器可读错误码枚举。
  final RelayDropErrorCode code;

  /// 服务端返回的原始 code 字符串（未知 code 时靠它排查）。
  final String rawCode;

  /// 供人看的英文短句，不得用于分支判断。
  final String message;

  /// `error.details` 原样保留（如 incomplete_upload 的 missing 列表、
  /// protocol_version_unsupported 的版本信息）。
  final Map<String, Object?>? details;

  /// `Retry-After` 头解析结果（主要出现在 429）。
  final Duration? retryAfter;

  bool get isRetryable => code.isRetryable;

  @override
  String toString() => 'RelayDropApiException($statusCode $rawCode: $message)';
}

/// 传输层错误：连不上、超时、响应不是合法协议 JSON 等。
///
/// 与 [RelayDropApiException] 区分：这类错误通常可退避重试，
/// 且不代表服务端拒绝了请求（请求可能已经到达，靠协议幂等性兜底：
/// 分块 PUT 幂等、状态动作幂等表见 protocol.md §6.1）。
class RelayDropTransportException implements Exception {
  const RelayDropTransportException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() =>
      'RelayDropTransportException: $message'
      '${cause == null ? '' : ' (cause: $cause)'}';
}
