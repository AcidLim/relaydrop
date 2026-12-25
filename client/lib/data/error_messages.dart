/// 把协议/传输层异常映射成给用户看的中文文案。
///
/// 分支只看稳定的错误 code（protocol.md §1.3/§8），永远不解析
/// 服务端 message。UI 层统一调用 [userMessageForError]，不要各页
/// 自己拼错误文案。
library;

import 'dart:io';

import 'package:core_domain/core_domain.dart';
import 'package:core_protocol/core_protocol.dart';
import 'package:core_transfer/core_transfer.dart';

import '../platform/transfer_runner.dart' show LocalTransferException;

/// 服务器协议版本与本客户端不兼容（绑定前 server-info 协商失败）。
class IncompatibleServerException implements Exception {
  const IncompatibleServerException({
    required this.serverProtocolVersion,
    required this.minProtocolVersion,
  });

  final String serverProtocolVersion;
  final String minProtocolVersion;

  @override
  String toString() =>
      'IncompatibleServerException(server=$serverProtocolVersion, '
      'min=$minProtocolVersion)';
}

/// 是否 token 失效（401 unauthorized）：UI 应清本地凭证并跳回绑定页。
bool isUnauthorizedError(Object error) =>
    error is RelayDropApiException &&
    error.code == RelayDropErrorCode.unauthorized;

/// 是否连不上服务器（传输层错误）：UI 应提示离线，不要清凭证。
bool isTransportError(Object error) => error is RelayDropTransportException;

/// 任意异常 → 用户可读文案。未知异常给兜底文案，不泄露内部细节。
String userMessageForError(Object error) {
  return switch (error) {
    RelayDropApiException e => _apiMessage(e),
    RelayDropTransportException e => '连不上服务器：请检查服务器地址与网络，或确认服务器正在运行。'
        '已绑定的凭证不会因此丢失，恢复连接后下拉刷新即可。'
        '${_transportDetail(e)}',
    LocalTransferException e => '本地处理失败：${_truncate(e.detail)}。'
        '这不是网络问题，请重新选择文件后再试。',
    FileSystemException e => '读取本地文件失败：${e.message}'
        '${e.path == null ? '' : '（${e.path}）'}，请重新选择文件后再试。',
    ResumeStaleException _ => '上一笔传输已结束（被拒收/取消/过期），请重新发送。',
    IncompatibleServerException e => '服务器协议版本（${e.serverProtocolVersion}，最低要求 '
        '${e.minProtocolVersion}）与本客户端不兼容，请升级客户端或服务端。',
    HashMismatchException e => '文件「${e.fileName}」下载后校验失败，已丢弃坏文件，'
        '可以重新下载（不会向服务器确认收妥）。',
    FileSourceSizeMismatchException e => '文件「${e.name}」在读取途中大小变了，可能已被修改，'
        '请重新选择后再发送。',
    TransferCancelledException _ => '已取消。',
    DomainValidationException e => e.message,
    ArgumentError e => '${e.message ?? '参数不合法'}',
    FormatException e => e.message,
    _ => '操作失败，请稍后重试。',
  };
}

String _apiMessage(RelayDropApiException e) {
  return switch (e.code) {
    RelayDropErrorCode.quotaExceeded => '服务器暂存空间不足（账号配额已满）：等之前的传输被接收、拒收或过期后'
        '再试，或联系服务器管理员扩容。',
    RelayDropErrorCode.cannotSendToSelf => '不能发送给本机，请换一台目标设备。',
    RelayDropErrorCode.recipientUnavailable => '目标设备已被解绑，请刷新设备列表后换一台设备。',
    RelayDropErrorCode.deviceNotFound => '设备不存在或已解绑，请刷新设备列表。',
    RelayDropErrorCode.transferNotFound => '这笔传输不存在或已结束，请刷新列表。',
    RelayDropErrorCode.fileNotFound => '传输中的文件已不存在，请刷新后重试。',
    RelayDropErrorCode.invalidCredentials => '账号或密码不正确，请检查后重试。',
    RelayDropErrorCode.unauthorized => '本机凭证已失效（可能已被解绑），请重新绑定。',
    RelayDropErrorCode.rateLimited => e.retryAfter == null
        ? '操作太频繁，请稍等一会儿再试。'
        : '操作太频繁，请 ${e.retryAfter!.inSeconds} 秒后再试。',
    RelayDropErrorCode.fileTooLarge => '有文件超过服务器的单文件大小上限，无法发送。',
    RelayDropErrorCode.transferTooLarge => '这次发送的总大小超过服务器上限，请拆成几次发送。',
    RelayDropErrorCode.tooManyFiles => '一次发送的文件数超过服务器上限，请拆成几次发送。',
    RelayDropErrorCode.invalidStateTransition => '这笔传输的状态已变化，请刷新列表后按最新状态操作。',
    RelayDropErrorCode.incompleteUpload => '上传还没完整，点「重试」会只补传缺失的部分。',
    RelayDropErrorCode.chunkHashMismatch => '有一块数据在传输途中损坏，点「重试」会重传。',
    RelayDropErrorCode.fileHashMismatch => '服务器校验文件哈希不一致，点「重试」会重新上传。',
    RelayDropErrorCode.rangeNotSatisfiable => '下载续传位置已失效，请重新下载。',
    RelayDropErrorCode.protocolVersionUnsupported => '协议版本不兼容，请升级客户端或服务端。',
    RelayDropErrorCode.storageUnavailable => '服务器暂存存储暂时不可用，请稍后重试。',
    RelayDropErrorCode.internalError => '服务器内部错误，请稍后重试。',
    RelayDropErrorCode.invalidRequest => '请求不合法（文件名、附言或参数问题），请修改后重试。',
    RelayDropErrorCode.notFound => '服务器接口不存在，可能是客户端与服务端版本不匹配。',
    RelayDropErrorCode.unknown => '服务器返回了未知错误（${e.rawCode}），请稍后重试。',
  };
}


/// 传输层错误的真实原因（拨号被重置/超时等），附在文案后
/// 方便排查；不含 token/密码（协议层异常不带凭证）。
String _transportDetail(RelayDropTransportException e) {
  var detail = e.cause?.toString() ?? e.message;
  // isolate 回传时 message 可能嵌着整串 toString，剥掉前缀。
  detail = detail
      .replaceFirst('RelayDropTransportException: ', '')
      .replaceFirst('network error (cause: ', '')
      .replaceFirst('failed reading response (cause: ', '');
  if (detail.endsWith(')')) detail = detail.substring(0, detail.length - 1);
  detail = _truncate(detail.trim());
  return detail.isEmpty ? '' : '（详情：$detail）';
}

String _truncate(String text) =>
    text.length <= 160 ? text : '${text.substring(0, 160)}…';
