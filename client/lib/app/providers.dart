/// Composition root：Riverpod providers 与依赖注入。
///
/// T07 起全部接真 API：会话（绑定/恢复/心跳）、设备、收件箱、
/// 发件记录、发送状态都在这里，页面只订阅状态、调用动作。
/// 传输执行在独立 isolate（platform/transfer_runner.dart），
/// 状态活在 app 级 notifier 里，切换页面不中断传输。
/// T08/T09 替换 platform 实现时只改本文件的注入。
library;

import 'dart:async';
import 'dart:io';

import 'package:core_domain/core_domain.dart';
import 'package:core_protocol/core_protocol.dart' as protocol;
import 'package:core_transfer/core_transfer.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
// platform_api 的 Notifier（本地通知）与 Riverpod 的 Notifier 同名，
// 本文件用的是后者，故隐藏前者。
import 'package:platform_api/platform_api.dart'
    hide Notifier, FileSource, MemoryFileSource;

import '../data/error_messages.dart';
import '../data/relaydrop_service.dart';
import '../data/session_store.dart';
import '../platform/default_platform.dart';
import '../platform/local_files.dart';
import '../platform/transfer_runner.dart';

/// 全局导航键：通用文件选择器靠它拿到 context 弹路径填写框。
final appNavigatorKey = GlobalKey<NavigatorState>();

// ---- 平台能力注入（通用默认实现，T08/T09 替换） ----

final filePickerProvider = Provider<FilePicker>(
  (ref) => PathEntryFilePicker(appNavigatorKey),
);

final secureStorageProvider = Provider<SecureStorage>(
  (ref) => FileSecureStorage(directoryResolver: defaultSecureStorageDirectory),
);

/// 接收文件默认目录解析器（测试可覆盖为临时目录）。
final downloadDirectoryProvider =
    Provider<Future<Directory> Function()>((ref) => defaultDownloadDirectory);

/// 传输执行层（生产为 isolate 版；测试可覆盖为进程内版）。
final transferRunnerProvider = Provider<TransferRunner>((ref) {
  final runner = IsolateTransferRunner(
    fallback: InProcessTransferRunner(
      httpClientFactory: ref.watch(httpClientFactoryProvider),
    ),
  );
  ref.onDispose(() => unawaited(runner.dispose()));
  return runner;
});

/// HTTP 客户端工厂（null = 协议客户端自建；测试注入假 HTTP 层）。
final httpClientFactoryProvider = Provider<http.Client Function()?>(
  (ref) => null,
);

/// 心跳间隔（协议建议 30 秒；测试可设 Duration.zero 关闭）。
final heartbeatIntervalProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 30),
);

/// 服务层单例。token 失效时回调会话 notifier 跳回绑定页。
final serviceProvider = Provider<RelayDropService>((ref) {
  return RelayDropService(
    storage: ref.watch(secureStorageProvider),
    runner: ref.watch(transferRunnerProvider),
    downloadDirectory: ref.watch(downloadDirectoryProvider),
    httpClientFactory: ref.watch(httpClientFactoryProvider),
    onUnauthorized: () =>
        unawaited(ref.read(sessionProvider.notifier).handleUnauthorized()),
  );
});

// ---- 主题 ----

final themeModeProvider =
    NotifierProvider<ThemeModeNotifier, ThemeMode>(ThemeModeNotifier.new);

final class ThemeModeNotifier extends Notifier<ThemeMode> {
  @override
  ThemeMode build() => ThemeMode.system;

  void set(ThemeMode mode) => state = mode;
}

// ---- 导航 ----

final navIndexProvider =
    NotifierProvider<NavIndexNotifier, int>(NavIndexNotifier.new);

final class NavIndexNotifier extends Notifier<int> {
  @override
  int build() => 0;

  void select(int index) => state = index;
}

// ---- 会话（绑定状态 + 心跳） ----

final class SessionState {
  const SessionState({
    this.binding,
    this.serverInfo,
    this.offline = false,
    this.notice,
    this.realtimeConnected = false,
  });

  final BindingInfo? binding;
  final ServerInfo? serverInfo;

  /// 服务器暂时连不上（绑定仍有效，恢复后自动刷新）。
  final bool offline;

  /// 一次性提示（如凭证失效原因），绑定页展示。
  final String? notice;

  /// WebSocket 事件通道是否已连接（T10）。未连接时靠心跳轮询兜底，
  /// 功能不缺失，只是新文件提示延迟到下个心跳周期。
  final bool realtimeConnected;

  bool get isBound => binding != null;

  SessionState copyWith({
    BindingInfo? binding,
    ServerInfo? serverInfo,
    bool? offline,
    String? notice,
    bool clearNotice = false,
    bool? realtimeConnected,
  }) {
    return SessionState(
      binding: binding ?? this.binding,
      serverInfo: serverInfo ?? this.serverInfo,
      offline: offline ?? this.offline,
      notice: clearNotice ? null : (notice ?? this.notice),
      realtimeConnected: realtimeConnected ?? this.realtimeConnected,
    );
  }
}

final sessionProvider =
    AsyncNotifierProvider<SessionNotifier, SessionState>(SessionNotifier.new);

final class SessionNotifier extends AsyncNotifier<SessionState> {
  Timer? _heartbeatTimer;
  protocol.RelayDropEventClient? _eventClient;
  bool _realtimeUnsupported = false;
  StreamSubscription<protocol.EventConnectionState>? _eventStatesSub;
  Timer? _eventRefreshTimer;
  final Set<String> _pendingRefreshes = {};

  RelayDropService get _service => ref.read(serviceProvider);

  @override
  Future<SessionState> build() async {
    ref.onDispose(() {
      _heartbeatTimer?.cancel();
      _eventRefreshTimer?.cancel();
      unawaited(_stopEvents());
    });
    final binding = await _service.restore();
    if (binding == null) {
      return SessionState(notice: _service.restoreNotice);
    }
    _startHeartbeat();
    _startEvents();
    return SessionState(
      binding: binding,
      serverInfo: _service.serverInfo,
      offline: _service.restoreOffline,
    );
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    final interval = ref.read(heartbeatIntervalProvider);
    if (interval == Duration.zero) return;
    _heartbeatTimer = Timer.periodic(interval, (_) => unawaited(_heartbeat()));
  }

  Future<void> _heartbeat() async {
    if (!_service.isBound) return;
    try {
      final result = await _service.heartbeat();
      if (_eventClient == null && !_realtimeUnsupported) {
        // 离线恢复后 server-info 可能还没拉到：补拉并启动推送订阅。
        if (_service.serverInfo == null) {
          try {
            await _service.refreshServerInfo();
          } catch (_) {
            // 拉不到就继续轮询，下个心跳再试。
          }
        }
        _startEvents();
      }
      final pending = ref.read(inboxPendingCountProvider);
      ref
          .read(inboxPendingCountProvider.notifier)
          .set(result.inboxPendingCount);
      final current = state.value;
      if (current != null && current.offline) {
        state = AsyncData(current.copyWith(offline: false));
        await refreshAll();
      } else if (_eventClient?.isConnected != true) {
        // 轮询兜底（T10）：WebSocket 未连接（服务端不支持/断线退避中）
        // 时，每个心跳周期全量刷新，保证新文件与设备状态最终可见。
        await refreshAll();
      } else if (result.inboxPendingCount != pending) {
        // 已连接但待收数对不上（疑似漏事件）：刷新收件箱对账。
        await ref.read(inboxProvider.notifier).refresh();
      }
    } catch (error) {
      if (isUnauthorizedError(error)) return; // 回调已处理跳绑定页
      final current = state.value;
      if (current != null && !current.offline) {
        state = AsyncData(current.copyWith(offline: true));
      }
    }
  }

  /// 绑定（或重新绑定）。失败抛错，UI 显示 [userMessageForError]。
  Future<void> bind({
    required String serverUrl,
    required String username,
    required String password,
    required String deviceName,
  }) async {
    final binding = await _service.bind(
      serverUrl: serverUrl,
      username: username,
      password: password,
      deviceName: deviceName,
    );
    state = AsyncData(
      SessionState(binding: binding, serverInfo: _service.serverInfo),
    );
    _startHeartbeat();
    _startEvents();
    await refreshAll();
  }

  /// 解绑本机。服务器不可达时抛错，UI 可询问是否只清本地。
  Future<void> unbind({bool localOnly = false}) async {
    await _stopEvents();
    await _service.unbind(localOnly: localOnly);
    _heartbeatTimer?.cancel();
    ref.read(inboxPendingCountProvider.notifier).set(0);
    state = const AsyncData(SessionState(notice: '已解绑本机。'));
  }

  /// token 失效：清本地凭证并跳回绑定页（app.dart 按状态切换首页）。
  Future<void> handleUnauthorized() async {
    final current = state.value;
    if (current == null || !current.isBound) return;
    _heartbeatTimer?.cancel();
    await _stopEvents();
    await _service.clearLocalSession();
    ref.read(inboxPendingCountProvider.notifier).set(0);
    state = const AsyncData(
      SessionState(notice: '本机凭证已失效（可能已被解绑），请重新绑定。'),
    );
  }

  // ---- WebSocket 事件订阅（T10） ----
  // 事件只做提示：收到事件后刷新对应列表，权威状态以 REST 为准；
  // 连接建立/重连/丢帧时全量对账。刷新做 300ms 合并，
  // 避免事件突发时连环请求。

  void _startEvents() {
    _realtimeUnsupported = false;
    unawaited(_stopEvents());
    final client = _service.createEventClient(
      onEvent: _onRealtimeEvent,
      onReconcile: (_) async => _scheduleRefresh({'devices', 'inbox', 'sent'}),
    );
    _eventClient = client;
    if (client == null) {
      // 服务端不支持推送时不再重试（信息未知时心跳会再试）；
      // 无论哪种都由心跳轮询兜底。
      _realtimeUnsupported = _service.serverInfo?.websocketEnabled == false;
      return;
    }
    _eventStatesSub = client.states.listen((connectionState) {
      final current = state.value;
      if (current == null) return;
      final connected =
          connectionState == protocol.EventConnectionState.connected;
      if (current.realtimeConnected != connected) {
        state = AsyncData(current.copyWith(realtimeConnected: connected));
      }
    });
    client.start();
  }

  Future<void> _stopEvents() async {
    // 先同步捕获并摘除引用：_startEvents 会紧接着装新客户端，
    // 本函数的 await 之后不能误停新客户端。
    final client = _eventClient;
    _eventClient = null;
    final sub = _eventStatesSub;
    _eventStatesSub = null;
    _eventRefreshTimer?.cancel();
    _eventRefreshTimer = null;
    _pendingRefreshes.clear();
    await sub?.cancel();
    await client?.stop();
  }

  void _onRealtimeEvent(protocol.RelayDropEvent event) {
    switch (event.type) {
      case protocol.RelayDropEventType.transferReady:
        _scheduleRefresh({'inbox'});
      case protocol.RelayDropEventType.transferUpdated:
      case protocol.RelayDropEventType.transferFinished:
        _scheduleRefresh({'inbox', 'sent'});
      case protocol.RelayDropEventType.deviceOnline:
      case protocol.RelayDropEventType.deviceOffline:
        _scheduleRefresh({'devices'});
      case protocol.RelayDropEventType.deviceRevoked:
        // 解绑会取消涉及该设备的未完成传输，全部刷新。
        _scheduleRefresh({'devices', 'inbox', 'sent'});
      default:
        break; // hello/pong/未知事件不直接刷新（hello 走对账回调）
    }
  }

  void _scheduleRefresh(Set<String> targets) {
    _pendingRefreshes.addAll(targets);
    _eventRefreshTimer?.cancel();
    _eventRefreshTimer = Timer(const Duration(milliseconds: 300), () {
      final pending = Set<String>.of(_pendingRefreshes);
      _pendingRefreshes.clear();
      if (pending.contains('devices')) {
        unawaited(ref.read(devicesProvider.notifier).refresh());
      }
      if (pending.contains('inbox')) {
        unawaited(ref.read(inboxProvider.notifier).refresh());
      }
      if (pending.contains('sent')) {
        unawaited(ref.read(sentProvider.notifier).refresh());
      }
    });
  }

  /// 刷新全部数据页（绑定成功、离线恢复后调用）。
  Future<void> refreshAll() async {
    await Future.wait([
      ref.read(devicesProvider.notifier).refresh(),
      ref.read(inboxProvider.notifier).refresh(),
      ref.read(sentProvider.notifier).refresh(),
    ]);
  }
}

/// 收件箱待接收（ready）数量，导航角标用。
/// 来源：心跳 inbox_pending_count 与收件箱刷新，两者取最新。
final inboxPendingCountProvider =
    NotifierProvider<PendingCountNotifier, int>(PendingCountNotifier.new);

final class PendingCountNotifier extends Notifier<int> {
  @override
  int build() => 0;

  void set(int count) => state = count;
}

// ---- 列表页通用状态 ----

final class ListPageState<T> {
  const ListPageState({
    this.items = const [],
    this.loading = false,
    this.errorMessage,
    this.hasLoaded = false,
  });

  final List<T> items;
  final bool loading;

  /// 最近一次刷新失败的文案（有旧数据时页面顶部横幅展示）。
  final String? errorMessage;
  final bool hasLoaded;
}

/// 设备/收件箱/发件记录共用的加载逻辑：会话绑定后自动首拉，
/// 下拉刷新保留旧数据，失败给文案不清空列表。
abstract class _ListNotifier<T> extends Notifier<ListPageState<T>> {
  List<T> _items = const [];
  bool _loading = false;
  bool _refreshQueued = false;
  String? _errorMessage;
  bool _hasLoaded = false;
  String? _loadedBindingId;

  Future<List<T>> fetch(RelayDropService service);

  void onLoaded(List<T> items) {}

  ListPageState<T> _snapshot() => ListPageState<T>(
        items: _items,
        loading: _loading,
        errorMessage: _errorMessage,
        hasLoaded: _hasLoaded,
      );

  @override
  ListPageState<T> build() {
    final session = ref.watch(sessionProvider).value;
    final bindingId = session?.binding?.deviceId;
    if (bindingId == null) {
      _items = const [];
      _hasLoaded = false;
      _loadedBindingId = null;
      _errorMessage = null;
    } else if (_loadedBindingId != bindingId && !_loading) {
      _loadedBindingId = bindingId;
      scheduleMicrotask(() => unawaited(refresh()));
    }
    return _snapshot();
  }

  Future<void> refresh() async {
    final service = ref.read(serviceProvider);
    if (!service.isBound) return;
    if (_loading) {
      // 刷新进行中又收到事件：排队再刷一次，避免漏掉最新状态。
      _refreshQueued = true;
      return;
    }
    _loading = true;
    state = _snapshot();
    try {
      _items = await fetch(service);
      _errorMessage = null;
      _hasLoaded = true;
      onLoaded(_items);
    } catch (error) {
      _errorMessage = userMessageForError(error);
      _hasLoaded = true;
    } finally {
      _loading = false;
      state = _snapshot();
      if (_refreshQueued) {
        _refreshQueued = false;
        scheduleMicrotask(() => unawaited(refresh()));
      }
    }
  }
}

// ---- 设备 ----

final devicesProvider =
    NotifierProvider<DevicesNotifier, ListPageState<Device>>(
  DevicesNotifier.new,
);

final class DevicesNotifier extends _ListNotifier<Device> {
  @override
  Future<List<Device>> fetch(RelayDropService service) => service.devices();

  /// 远程解绑其他设备后刷新列表。
  Future<void> unbindDevice(String deviceId) async {
    await ref.read(serviceProvider).unbindDevice(deviceId);
    await refresh();
  }
}

// ---- 收件箱 ----

final inboxProvider = NotifierProvider<InboxNotifier, ListPageState<Transfer>>(
  InboxNotifier.new,
);

final class InboxNotifier extends _ListNotifier<Transfer> {
  @override
  Future<List<Transfer>> fetch(RelayDropService service) => service.inbox();

  @override
  void onLoaded(List<Transfer> items) {
    final ready = items.where((t) => t.status == TransferStatus.ready).length;
    scheduleMicrotask(
      () => ref.read(inboxPendingCountProvider.notifier).set(ready),
    );
  }

  /// 拒收（仅 ready）：成功后刷新收件箱与角标。
  Future<void> reject(String transferId) async {
    await ref.read(serviceProvider).reject(transferId);
    await refresh();
  }

  /// 接受并下载：进度写入 [downloadProgressProvider]，
  /// 页面切换不中断；完成（校验+ack）后刷新收件箱。
  /// 返回保存结果供 UI 提示；失败抛错供 UI 显示文案并保留重试入口。
  Future<DownloadOutcome> acceptAndDownload(Transfer transfer) async {
    final progressNotifier = ref.read(downloadProgressProvider.notifier);
    progressNotifier.set(
      transfer.id,
      const DownloadUiState(phase: TransferPhase.downloading),
    );
    try {
      final outcome = await ref.read(serviceProvider).acceptAndDownload(
            transfer: transfer,
            onProgress: (progress) {
              progressNotifier.set(
                transfer.id,
                DownloadUiState(
                  phase: progress.phase,
                  fraction: progress.fraction,
                  transferredBytes: progress.transferredBytes,
                  totalBytes: progress.totalBytes,
                  currentFileName: progress.currentFileName,
                ),
              );
            },
          );
      progressNotifier.remove(transfer.id);
      await refresh();
      return outcome;
    } catch (error) {
      progressNotifier.set(
        transfer.id,
        DownloadUiState(
          phase: TransferPhase.failed,
          errorMessage: userMessageForError(error),
          cancelled: error is TransferCancelledException,
        ),
      );
      await refresh();
      rethrow;
    }
  }

  void cancelDownload(String transferId) =>
      ref.read(serviceProvider).cancelDownload(transferId);
}

/// 单笔收件下载的 UI 状态（进度/失败/取消），按 transferId 索引。
final class DownloadUiState {
  const DownloadUiState({
    required this.phase,
    this.fraction,
    this.transferredBytes = 0,
    this.totalBytes = 0,
    this.currentFileName,
    this.errorMessage,
    this.cancelled = false,
  });

  final TransferPhase phase;
  final double? fraction;
  final int transferredBytes;
  final int totalBytes;
  final String? currentFileName;
  final String? errorMessage;
  final bool cancelled;

  bool get isActive =>
      phase == TransferPhase.downloading ||
      phase == TransferPhase.verifying ||
      phase == TransferPhase.acknowledging ||
      phase == TransferPhase.queued;
}

final downloadProgressProvider =
    NotifierProvider<DownloadProgressNotifier, Map<String, DownloadUiState>>(
  DownloadProgressNotifier.new,
);

final class DownloadProgressNotifier
    extends Notifier<Map<String, DownloadUiState>> {
  @override
  Map<String, DownloadUiState> build() => const {};

  void set(String transferId, DownloadUiState value) {
    state = {...state, transferId: value};
  }

  void remove(String transferId) {
    state = {...state}..remove(transferId);
  }
}

// ---- 发件记录 ----

final sentProvider =
    NotifierProvider<SentNotifier, ListPageState<Transfer>>(SentNotifier.new);

final class SentNotifier extends _ListNotifier<Transfer> {
  @override
  Future<List<Transfer>> fetch(RelayDropService service) =>
      service.sentTransfers();

  /// 取消自己发出的传输（uploading/ready）后刷新。
  Future<void> cancel(String transferId) async {
    await ref.read(serviceProvider).cancelSent(transferId);
    await refresh();
  }
}

// ---- 发送页状态 ----

final class SendState {
  const SendState({
    this.recipientDeviceId,
    this.files = const [],
    this.progress,
    this.phase,
    this.sending = false,
    this.done = false,
    this.errorMessage,
    this.transferId,
    this.resumeTransferId,
    this.pendingNotice,
  });

  final String? recipientDeviceId;
  final List<FileSource> files;

  /// null = 未开始；0.0–1.0 = 进度。
  final double? progress;
  final TransferPhase? phase;
  final bool sending;
  final bool done;
  final String? errorMessage;

  /// 服务端传输 ID（创建后有值，失败重试靠它续传）。
  final String? transferId;

  /// 待续传的传输 ID（上次失败/进程重启恢复）。
  final String? resumeTransferId;

  /// 续传恢复提示文案。
  final String? pendingNotice;

  int get totalSize => files.fold<int>(0, (sum, f) => sum + f.size);

  bool get canSend => recipientDeviceId != null && files.isNotEmpty && !sending;

  bool get canRetry =>
      !sending &&
      errorMessage != null &&
      recipientDeviceId != null &&
      files.isNotEmpty;

  SendState copyWith({
    String? recipientDeviceId,
    List<FileSource>? files,
    double? progress,
    TransferPhase? phase,
    bool? sending,
    bool? done,
    String? errorMessage,
    String? transferId,
    String? resumeTransferId,
    String? pendingNotice,
    bool clearProgress = false,
    bool clearError = false,
    bool clearResume = false,
  }) {
    return SendState(
      recipientDeviceId: recipientDeviceId ?? this.recipientDeviceId,
      files: files ?? this.files,
      progress: clearProgress ? null : (progress ?? this.progress),
      phase: clearProgress ? null : (phase ?? this.phase),
      sending: sending ?? this.sending,
      done: done ?? this.done,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      transferId: transferId ?? this.transferId,
      resumeTransferId:
          clearResume ? null : (resumeTransferId ?? this.resumeTransferId),
      pendingNotice: clearResume ? null : (pendingNotice ?? this.pendingNotice),
    );
  }
}

final sendProvider =
    NotifierProvider<SendNotifier, SendState>(SendNotifier.new);

final class SendNotifier extends Notifier<SendState> {
  String? _taskId;
  bool _pendingChecked = false;

  @override
  SendState build() {
    final session = ref.watch(sessionProvider).value;
    if (session?.isBound == true && !_pendingChecked) {
      _pendingChecked = true;
      scheduleMicrotask(() => unawaited(_restorePending()));
    }
    if (session?.isBound != true) {
      _pendingChecked = false;
      return const SendState();
    }
    return stateOrNull ?? const SendState();
  }

  /// 进程重启后恢复未完成上传：文件还在就预填发送页可一键续传。
  Future<void> _restorePending() async {
    if (state.files.isNotEmpty || state.sending) return;
    final pending = await ref.read(serviceProvider).pendingUpload();
    if (pending == null || pending.filePaths.isEmpty) return;
    final files = <FileSource>[];
    for (final path in pending.filePaths) {
      try {
        files.add(await LocalFileSource.fromPath(path));
      } catch (_) {
        // 原文件已不在：凭据无用，清掉并提示重新发送。
        await ref.read(serviceProvider).discardPendingUpload();
        state = state.copyWith(
          pendingNotice: '上次未发送完的文件已不在原位置，已放弃续传，请重新选择文件发送。',
        );
        return;
      }
    }
    state = state.copyWith(
      recipientDeviceId: pending.recipientDeviceId,
      files: files,
      resumeTransferId: pending.transferId,
      transferId: pending.transferId,
      pendingNotice: '检测到上次未发送完的传输，点「继续发送」只补传缺失的部分。',
    );
  }

  void selectRecipient(String deviceId) {
    if (state.sending) return;
    state = state.copyWith(
      recipientDeviceId: deviceId,
      done: false,
      clearError: true,
      clearResume: deviceId != state.recipientDeviceId,
    );
  }

  void addFiles(List<FileSource> picked) {
    if (picked.isEmpty || state.sending) return;
    state = state.copyWith(
      files: [...state.files, ...picked],
      done: false,
      clearProgress: true,
      clearError: true,
      clearResume: true,
    );
  }

  void removeFile(FileSource file) {
    if (state.sending) return;
    state = state.copyWith(
      files: state.files.where((f) => !identical(f, file)).toList(),
      done: false,
      clearResume: true,
    );
  }

  /// 开始/重试/续传发送。进度回调更新状态，页面切换不中断
  /// （执行在传输 isolate，状态在本 notifier）。
  Future<void> start({String? message}) async {
    if (!state.canSend && !state.canRetry) return;
    final service = ref.read(serviceProvider);
    final taskId = service.newSendTaskId();
    _taskId = taskId;
    final resumeId = state.resumeTransferId ?? state.transferId;
    state = state.copyWith(
      sending: true,
      done: false,
      progress: 0,
      phase: TransferPhase.hashing,
      clearError: true,
    );
    try {
      await service.send(
        taskId: taskId,
        recipientDeviceId: state.recipientDeviceId!,
        files: state.files,
        message: message,
        resumeTransferId: resumeId,
        onProgress: (progress) {
          if (_taskId != taskId) return;
          state = state.copyWith(
            progress: progress.fraction,
            phase: progress.phase,
            transferId: progress.transferId,
          );
        },
        onTransferCreated: (transferId) {
          if (_taskId != taskId) return;
          state = state.copyWith(
            transferId: transferId,
            resumeTransferId: transferId,
          );
        },
      );
      state = state.copyWith(
        sending: false,
        done: true,
        progress: 1,
        phase: TransferPhase.completed,
        clearResume: true,
      );
      await ref.read(sentProvider.notifier).refresh();
    } catch (error) {
      final cancelled = error is TransferCancelledException;
      state = state.copyWith(
        sending: false,
        done: false,
        errorMessage:
            cancelled ? '已取消发送，服务器暂存已清理。' : userMessageForError(error),
        clearProgress: cancelled,
        clearResume: cancelled,
      );
      await ref.read(sentProvider.notifier).refresh();
    } finally {
      if (_taskId == taskId) _taskId = null;
    }
  }

  void cancel() {
    final taskId = _taskId;
    if (taskId != null) ref.read(serviceProvider).cancelTask(taskId);
  }

  /// 放弃续传凭据并取消服务端未完成传输。
  Future<void> discardPending() async {
    await ref.read(serviceProvider).discardPendingUpload();
    state = state.copyWith(clearResume: true, clearError: true);
  }
}
