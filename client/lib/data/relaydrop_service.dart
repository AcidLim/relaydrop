/// 客户端服务层：绑定/恢复会话、设备与传输查询、发送/接收编排。
///
/// UI（Riverpod notifiers）只调用本类；本类组装 core_domain 用例、
/// 仓储实现（repository.dart）与传输执行层（transfer_runner.dart）。
/// token 只存在于 [SessionStore] 与协议客户端内存，不进 UI 状态、
/// 不打日志；密码只在绑定请求里用一次。
library;

import 'dart:io';

import 'package:core_domain/core_domain.dart' as domain;
import 'package:core_protocol/core_protocol.dart' as protocol;
import 'package:core_transfer/core_transfer.dart';
import 'package:http/http.dart' as http;
import 'package:platform_api/platform_api.dart';

import '../platform/local_files.dart';
import '../platform/transfer_runner.dart';
import 'error_messages.dart';
import 'http_client_factory.dart';
import 'io_event_transport.dart';
import 'repository.dart';
import 'session_store.dart';

/// 本客户端声明的协议版本（protocol.md §9）。
const String clientProtocolVersion = '1.1';

/// 客户端版本（绑定时上报 app_version）。
const String clientAppVersion = '0.1.0';

/// 规范化用户填写的服务器地址：无 scheme 时补 https://，
/// 去掉末尾斜杠与 query/fragment，保留反代路径前缀。
/// 不合法（非 http/https、无主机、带账号密码）抛 [FormatException]。
Uri normalizeServerUrl(String raw) {
  var text = raw.trim();
  if (text.isEmpty) throw const FormatException('请填写服务器地址');
  if (!text.contains('://')) text = 'https://$text';
  final uri = Uri.tryParse(text);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    throw const FormatException('请输入 http(s):// 开头的服务器地址');
  }
  if (uri.userInfo.isNotEmpty) {
    throw const FormatException('服务器地址里不要带账号密码，账号在下面填写');
  }
  var path = uri.path;
  while (path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  return uri.replace(path: path, query: null, fragment: null);
}

/// 是否明文 HTTP 且非本机地址（需显式警告确认，AGENT.md §7）。
bool isInsecureRemoteUrl(Uri uri) {
  if (uri.scheme != 'http') return false;
  const localHosts = {'localhost', '127.0.0.1', '::1'};
  return !localHosts.contains(uri.host);
}

final class RelayDropService {
  RelayDropService({
    required SecureStorage storage,
    required TransferRunner runner,
    required Future<Directory> Function() downloadDirectory,
    http.Client Function()? httpClientFactory,
    domain.DevicePlatform? platform,
    void Function()? onUnauthorized,
    void Function(bool online)? onConnectivityChanged,
  })  : _store = SessionStore(storage),
        _runner = runner,
        _downloadDirectory = downloadDirectory,
        _httpClientFactory = httpClientFactory,
        _platform = platform ?? detectDevicePlatform(),
        _onUnauthorized = onUnauthorized,
        _onConnectivityChanged = onConnectivityChanged;

  final SessionStore _store;
  final TransferRunner _runner;
  final Future<Directory> Function() _downloadDirectory;
  final http.Client Function()? _httpClientFactory;
  final domain.DevicePlatform _platform;
  final void Function()? _onUnauthorized;

  /// 任意请求成功/传输层失败时通知上层更新离线横幅：
  /// 不再只靠心跳，刷新/发送/接收成功都应清除 offline。
  final void Function(bool online)? _onConnectivityChanged;

  BindingInfo? _binding;
  domain.ServerInfo? _serverInfo;
  RelayDropRepository? _repository;
  String? _deviceToken;
  int _taskCounter = 0;

  BindingInfo? get binding => _binding;
  domain.ServerInfo? get serverInfo => _serverInfo;
  bool get isBound => _binding != null && _repository != null;

  RelayDropRepository get _repo {
    final repo = _repository;
    if (repo == null) throw StateError('尚未绑定服务器');
    return repo;
  }

  protocol.RelayDropClient _newClient(Uri baseUri, {String? token}) {
    return protocol.RelayDropClient(
      baseUri: baseUri,
      deviceToken: token,
      httpClient: _httpClientFactory?.call() ?? createRelayDropHttpClient(),
      protocolVersion: clientProtocolVersion,
    );
  }

  /// 统一守卫：401 unauthorized（token 失效/被解绑）通知上层
  /// 跳回绑定页；其他错误原样上抛，UI 按 code 显示文案。
  Future<T> _guard<T>(Future<T> Function() action) async {
    try {
      final result = await action();
      _onConnectivityChanged?.call(true);
      return result;
    } catch (error) {
      if (isUnauthorizedError(error)) _onUnauthorized?.call();
      if (isTransportError(error)) _onConnectivityChanged?.call(false);
      rethrow;
    }
  }

  // ---- 会话：恢复 / 绑定 / 解绑 ----

  /// 启动时恢复已保存的绑定。
  ///
  /// - 无保存记录 → 返回 null（未绑定）；
  /// - token 已失效（401）→ 清本地记录，返回 null，
  ///   [restoreNotice] 说明原因；
  /// - 服务器连不上 → 仍返回绑定信息（离线状态，凭证保留），
  ///   [restoreOffline] 为 true，恢复连接后刷新即可。
  String? restoreNotice;
  bool restoreOffline = false;

  Future<BindingInfo?> restore() async {
    restoreNotice = null;
    restoreOffline = false;
    final saved = await _store.readBinding();
    if (saved == null) return null;
    final baseUri = normalizeServerUrl(saved.binding.serverUrl);
    final client = _newClient(baseUri, token: saved.deviceToken);
    final repository = RelayDropRepository(client);
    _binding = saved.binding;
    _deviceToken = saved.deviceToken;
    _repository = repository;
    try {
      final info = await repository.serverInfo();
      _serverInfo = info;
      _binding = saved.binding.copyWith(
        serverVersion: info.serverVersion,
        protocolVersion: info.protocolVersion,
        retentionDays: info.limits.retentionDays,
      );
      await _store.updateServerMeta(_binding!);
      // 心跳验证 token 仍有效（server-info 无需认证，证明不了凭证）。
      await repository.heartbeat();
    } catch (error) {
      if (isUnauthorizedError(error)) {
        await clearLocalSession();
        restoreNotice = '本机凭证已失效（可能已被解绑），请重新绑定。';
        return null;
      }
      // 连不上/服务器异常：保留绑定，离线进入主界面。
      restoreOffline = true;
    }
    return _binding;
  }

  /// 绑定流程：地址校验 → server-info 协商（可达 + 协议兼容）
  /// → POST auth/bind → token 存安全存储。密码不落盘。
  /// 已绑定时重新绑定：新绑定成功后尽力解绑旧设备记录。
  Future<BindingInfo> bind({
    required String serverUrl,
    required String username,
    required String password,
    required String deviceName,
  }) async {
    final baseUri = normalizeServerUrl(serverUrl);
    final client = _newClient(baseUri);
    final repository = RelayDropRepository(client);
    final protocolInfo = await client.serverInfo();
    if (!protocolInfo.isCompatibleWith(clientProtocolVersion)) {
      client.close();
      throw IncompatibleServerException(
        serverProtocolVersion: protocolInfo.protocolVersion,
        minProtocolVersion: protocolInfo.minProtocolVersion,
      );
    }
    final info = mapServerInfo(protocolInfo);
    final domain.BoundDevice bound;
    try {
      bound = await domain.BindDevice(repository).call(
        username: username,
        password: password,
        deviceName: deviceName,
        platform: _platform,
        appVersion: clientAppVersion,
      );
    } catch (_) {
      client.close();
      rethrow;
    }
    final oldRepository = _repository;
    final binding = BindingInfo(
      serverUrl: baseUri.toString(),
      username: username.trim(),
      deviceId: bound.device.id,
      deviceName: bound.device.name,
      serverVersion: info.serverVersion,
      protocolVersion: info.protocolVersion,
      retentionDays: info.limits.retentionDays,
    );
    await _store.saveBinding(binding: binding, deviceToken: bound.deviceToken);
    _binding = binding;
    _serverInfo = info;
    _repository = repository;
    _deviceToken = bound.deviceToken;
    if (oldRepository != null && !identical(oldRepository, repository)) {
      // 旧设备记录尽力解绑，避免设备列表堆积离线旧记录；失败不阻塞。
      try {
        await oldRepository.unbindSelf();
      } catch (_) {
        // 旧服务器不可达等：留待用户在设备列表手动解绑。
      }
      oldRepository.client.close();
    }
    return binding;
  }

  /// 解绑本机：先通知服务器吊销凭证，再清本地。
  /// [localOnly] 为 true 时只清本地（服务器不可达时的兜底，
  /// 服务端设备记录仍在，之后可在其他设备上远程解绑）。
  Future<void> unbind({bool localOnly = false}) async {
    if (!localOnly && _repository != null) {
      await _guard(() => domain.UnbindSelf(_repo).call());
    }
    await clearLocalSession();
  }

  /// 只清本地会话（token 失效、强制解绑时用）。
  Future<void> clearLocalSession() async {
    _repository?.client.close();
    _repository = null;
    _binding = null;
    _serverInfo = null;
    _deviceToken = null;
    await _store.clear();
  }

  /// 远程解绑同账号其他设备。
  Future<void> unbindDevice(String deviceId) =>
      _guard(() => domain.UnbindDevice(_repo).call(deviceId));

  // ---- 查询与状态动作 ----

  Future<List<domain.Device>> devices() => _guard(() => _repo.listDevices());

  Future<domain.Heartbeat> heartbeat() =>
      _guard(() => domain.SendHeartbeat(_repo).call());

  /// 创建 WebSocket 事件订阅客户端（T10）。未绑定、服务端信息
  /// 未知（离线恢复，待心跳恢复后刷新 server-info 再试）、或
  /// 服务端不支持推送（features.websocket=false）时返回 null，
  /// 调用方走心跳轮询兜底。
  /// token 只进连接闭包，不暴露给 UI 状态、不打日志。
  protocol.RelayDropEventClient? createEventClient({
    required void Function(protocol.RelayDropEvent event) onEvent,
    required Future<void> Function(protocol.ReconcileReason reason) onReconcile,
  }) {
    final repository = _repository;
    if (repository == null) return null;
    if (_serverInfo?.websocketEnabled != true) return null;
    final client = repository.client;
    return protocol.RelayDropEventClient(
      connect: () =>
          connectIoEvents(client.webSocketUri, client.webSocketHeaders),
      onEvent: onEvent,
      onReconcile: onReconcile,
      // 轮询兜底由现有心跳承担（见 providers 的 _heartbeat），
      // 不再叠加 onPoll，避免双重轮询。
    );
  }

  Future<domain.ServerInfo> refreshServerInfo() async {
    final info = await _guard(() => _repo.serverInfo());
    _serverInfo = info;
    final binding = _binding;
    if (binding != null) {
      _binding = binding.copyWith(
        serverVersion: info.serverVersion,
        protocolVersion: info.protocolVersion,
        retentionDays: info.limits.retentionDays,
      );
      await _store.updateServerMeta(_binding!);
    }
    return info;
  }

  /// 收件箱全量（游标翻页拉完；家用规模下页数很少，上限保护防死循环）。
  Future<List<domain.Transfer>> inbox() => _guard(() async {
        final items = <domain.Transfer>[];
        String? cursor;
        for (var page = 0; page < 20; page++) {
          final result = await domain.GetInbox(_repo).call(cursor: cursor);
          items.addAll(result.items);
          cursor = result.nextCursor;
          if (cursor == null) break;
        }
        return items;
      });

  /// 发件记录全量（同上）。
  Future<List<domain.Transfer>> sentTransfers() => _guard(() async {
        final items = <domain.Transfer>[];
        String? cursor;
        for (var page = 0; page < 20; page++) {
          final result =
              await domain.GetSentTransfers(_repo).call(cursor: cursor);
          items.addAll(result.items);
          cursor = result.nextCursor;
          if (cursor == null) break;
        }
        return items;
      });

  Future<domain.Transfer> getTransfer(String transferId) =>
      _guard(() => _repo.getTransfer(transferId));

  Future<domain.Transfer> reject(String transferId) =>
      _guard(() => domain.RejectTransfer(_repo).call(transferId));

  Future<domain.Transfer> cancelSent(String transferId) =>
      _guard(() => domain.CancelTransfer(_repo).call(transferId));

  // ---- 发送 ----

  String _nextTaskId(String kind) => '$kind-${++_taskCounter}';

  /// 发送文件（走传输 isolate）。成功后服务端状态 ready，
  /// 等对方在收件箱手动接收。失败保留续传凭据，
  /// 用同一批文件 + [resumeTransferId] 重试只补缺失块。
  Future<UploadOutcome> send({
    required String taskId,
    required String recipientDeviceId,
    required List<domain.FileSource> files,
    String? message,
    String? resumeTransferId,
    TransferProgressCallback? onProgress,
    void Function(String transferId)? onTransferCreated,
  }) async {
    try {
      return await _sendOnce(
        taskId: taskId,
        recipientDeviceId: recipientDeviceId,
        files: files,
        message: message,
        resumeTransferId: resumeTransferId,
        onProgress: onProgress,
        onTransferCreated: onTransferCreated,
      );
    } catch (error) {
      // 续传凭据失效（上一笔已被拒收/取消/过期，或服务端已无此
      // 传输）：清凭据并按新发送重来一次，而不是让用户对着
      // 一笔已结束的传输无限重试（真机死循环，2026-12-25）。
      final stale = resumeTransferId != null &&
          (error is ResumeStaleException ||
              (error is protocol.RelayDropApiException &&
                  error.code ==
                      protocol.RelayDropErrorCode.transferNotFound));
      if (!stale) rethrow;
      await _store.clearPendingUpload();
      return _sendOnce(
        taskId: taskId,
        recipientDeviceId: recipientDeviceId,
        files: files,
        message: message,
        resumeTransferId: null,
        onProgress: onProgress,
        onTransferCreated: onTransferCreated,
      );
    }
  }

  Future<UploadOutcome> _sendOnce({
    required String taskId,
    required String recipientDeviceId,
    required List<domain.FileSource> files,
    String? message,
    String? resumeTransferId,
    TransferProgressCallback? onProgress,
    void Function(String transferId)? onTransferCreated,
  }) async {
    final binding = _binding;
    final token = _deviceToken;
    if (binding == null || token == null) throw StateError('尚未绑定服务器');
    if (recipientDeviceId == binding.deviceId) {
      // UI 已排除本机，这里再挡一层（服务端也会 422 cannot_send_to_self）。
      throw const protocol.RelayDropApiException(
        statusCode: 422,
        code: protocol.RelayDropErrorCode.cannotSendToSelf,
        rawCode: 'cannot_send_to_self',
        message: 'cannot send to self',
      );
    }
    try {
      final outcome = await _runner.upload(
        taskId: taskId,
        baseUri: normalizeServerUrl(binding.serverUrl),
        deviceToken: token,
        recipientDeviceId: recipientDeviceId,
        files: files,
        message:
            (message == null || message.trim().isEmpty) ? null : message.trim(),
        resumeTransferId: resumeTransferId,
        onProgress: onProgress,
        onTransferCreated: (transferId) {
          onTransferCreated?.call(transferId);
          // 持久化续传凭据：进程被杀后仍能 resume（文件须为本地路径来源）。
          final paths = [
            for (final file in files)
              if (file is LocalFileSource) file.path,
          ];
          if (paths.length == files.length) {
            _store.savePendingUpload(
              PendingUpload(
                transferId: transferId,
                recipientDeviceId: recipientDeviceId,
                filePaths: paths,
                message: message,
              ),
            );
          }
        },
      );
      await _store.clearPendingUpload();
      _onConnectivityChanged?.call(true);
      return outcome;
    } on TransferCancelledException {
      // 用户取消：服务端传输一并取消释放配额，续传凭据作废。
      await _store.clearPendingUpload();
      rethrow;
    } catch (error) {
      if (isUnauthorizedError(error)) _onUnauthorized?.call();
      if (isTransportError(error)) _onConnectivityChanged?.call(false);
      rethrow;
    }
  }

  String newSendTaskId() => _nextTaskId('upload');
  String newDownloadTaskId(String transferId) => 'download-$transferId';

  void cancelTask(String taskId) => _runner.cancel(taskId);

  Future<PendingUpload?> pendingUpload() => _store.readPendingUpload();

  /// 放弃续传：取消服务端未完成传输（尽力）并清凭据。
  Future<void> discardPendingUpload() async {
    final pending = await _store.readPendingUpload();
    await _store.clearPendingUpload();
    if (pending != null && _repository != null) {
      try {
        await _repo.cancel(pending.transferId);
      } catch (_) {
        // 已结束/不可达：凭据已清，服务端靠过期清理。
      }
    }
  }

  // ---- 接收 ----

  /// 接受并下载一笔传输：ready 先 accept，下载到默认目录、
  /// 逐文件校验哈希、全部通过后 ack（引擎内完成），
  /// 最后 .part 残片改名为最终文件。校验失败不 ack，可重下。
  Future<DownloadOutcome> acceptAndDownload({
    required domain.Transfer transfer,
    TransferProgressCallback? onProgress,
  }) async {
    final binding = _binding;
    final token = _deviceToken;
    if (binding == null || token == null) throw StateError('尚未绑定服务器');
    var current = transfer;
    if (current.status == domain.TransferStatus.ready) {
      current = await _guard(
        () => domain.AcceptTransfer(_repo).call(transfer.id),
      );
    } else if (current.status != domain.TransferStatus.accepted) {
      // 状态已变（拒收/过期/取消）：刷新详情让 UI 按最新状态展示。
      current = await getTransfer(transfer.id);
      if (current.status == domain.TransferStatus.ready) {
        current = await _guard(
          () => domain.AcceptTransfer(_repo).call(transfer.id),
        );
      } else if (current.status != domain.TransferStatus.accepted) {
        throw const protocol.RelayDropApiException(
          statusCode: 409,
          code: protocol.RelayDropErrorCode.invalidStateTransition,
          rawCode: 'invalid_state_transition',
          message: 'transfer is not downloadable',
        );
      }
    }
    final directory = await _downloadDirectory();
    try {
      final outcome = await _runner.download(
        taskId: newDownloadTaskId(current.id),
        baseUri: normalizeServerUrl(binding.serverUrl),
        deviceToken: token,
        transferId: current.id,
        files: [
          for (final file in current.files)
            DownloadFileSpec(
              id: file.id,
              name: file.name,
              size: file.size,
              sha256: file.sha256,
              mime: file.mime,
            ),
        ],
        directory: directory,
        onProgress: onProgress,
      );
      _onConnectivityChanged?.call(true);
      return outcome;
    } catch (error) {
      if (isUnauthorizedError(error)) _onUnauthorized?.call();
      if (isTransportError(error)) _onConnectivityChanged?.call(false);
      rethrow;
    }
  }

  void cancelDownload(String transferId) =>
      _runner.cancel(newDownloadTaskId(transferId));

  Future<Directory> downloadDirectory() => _downloadDirectory();
}
