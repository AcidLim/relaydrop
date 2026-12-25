/// Composition root：Riverpod providers 与依赖注入。
///
/// T04 全部接假数据/假实现；T07 接真 API 时只改这里的数据来源，
/// T08/T09 在这里替换 platform_api 的真实现。
library;

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
// platform_api 的 Notifier（本地通知）与 Riverpod 的 Notifier 同名，
// 本文件用的是后者，故隐藏前者；需要通知接口的文件请用 as 前缀导入。
import 'package:platform_api/platform_api.dart' hide Notifier;

import '../demo/fake_data.dart';
import '../demo/models.dart';
import 'fake_platform.dart';

// ---- 平台能力（假实现，T08/T09 替换） ----

final filePickerProvider = Provider<FilePicker>((ref) => FakeFilePicker());

final secureStorageProvider =
    Provider<SecureStorage>((ref) => InMemorySecureStorage());

// ---- 主题 ----

final themeModeProvider =
    NotifierProvider<ThemeModeNotifier, ThemeMode>(ThemeModeNotifier.new);

final class ThemeModeNotifier extends Notifier<ThemeMode> {
  @override
  ThemeMode build() => ThemeMode.system;

  void set(ThemeMode mode) => state = mode;
}

// ---- 导航（设备页点「发送」可跨页跳转） ----

final navIndexProvider =
    NotifierProvider<NavIndexNotifier, int>(NavIndexNotifier.new);

final class NavIndexNotifier extends Notifier<int> {
  @override
  int build() => 0;

  void select(int index) => state = index;
}

// ---- 设备 ----

final devicesProvider = Provider<List<Device>>((ref) => FakeData.devices());

// ---- 绑定状态 ----

final bindingProvider =
    NotifierProvider<BindingNotifier, BindingInfo?>(BindingNotifier.new);

final class BindingNotifier extends Notifier<BindingInfo?> {
  @override
  BindingInfo? build() => FakeData.binding();

  /// 假绑定：只记录展示信息，密码不落盘（真流程见协议 §3.1）。
  void bind({
    required String serverUrl,
    required String username,
    required String deviceName,
  }) {
    state = BindingInfo(
      serverUrl: serverUrl,
      username: username,
      deviceName: deviceName,
      serverVersion: '0.1.0',
      protocolVersion: '1.0',
      retentionDays: 7,
    );
  }

  void unbind() => state = null;
}

// ---- 收件箱 ----

final inboxProvider =
    NotifierProvider<InboxNotifier, List<Transfer>>(InboxNotifier.new);

final class InboxNotifier extends Notifier<List<Transfer>> {
  @override
  List<Transfer> build() => FakeData.inbox();

  /// ready → accepted（假动作，T07 换成 POST /transfers/{id}/accept）。
  void accept(String transferId) {
    state = [
      for (final t in state)
        if (t.id == transferId)
          t.copyWith(status: TransferStatus.accepted)
        else
          t,
    ];
  }

  /// 拒收：从收件箱移除（服务端转 rejected 并删暂存文件）。
  void reject(String transferId) {
    state = state.where((t) => t.id != transferId).toList();
  }

  /// 下载并校验完成后的 ack（演示）：从收件箱移除。
  void acknowledge(String transferId) {
    state = state.where((t) => t.id != transferId).toList();
  }
}

/// 收件箱待接收（ready）数量，导航角标用。
final inboxPendingCountProvider = Provider<int>((ref) {
  return ref
      .watch(inboxProvider)
      .where((t) => t.status == TransferStatus.ready)
      .length;
});

// ---- 发送页状态 ----

final class SendState {
  const SendState({
    this.recipientDeviceId,
    this.files = const [],
    this.progress,
    this.sending = false,
    this.done = false,
  });

  final String? recipientDeviceId;
  final List<FileSource> files;

  /// null = 未开始；0.0–1.0 = 进度。
  final double? progress;

  final bool sending;
  final bool done;

  int get totalSize => files.fold(0, (sum, f) => sum + f.size);

  bool get canSend => recipientDeviceId != null && files.isNotEmpty && !sending;

  SendState copyWith({
    String? recipientDeviceId,
    List<FileSource>? files,
    double? progress,
    bool? sending,
    bool? done,
    bool clearProgress = false,
  }) {
    return SendState(
      recipientDeviceId: recipientDeviceId ?? this.recipientDeviceId,
      files: files ?? this.files,
      progress: clearProgress ? null : (progress ?? this.progress),
      sending: sending ?? this.sending,
      done: done ?? this.done,
    );
  }
}

final sendProvider =
    NotifierProvider<SendNotifier, SendState>(SendNotifier.new);

final class SendNotifier extends Notifier<SendState> {
  Timer? _timer;

  @override
  SendState build() {
    ref.onDispose(() => _timer?.cancel());
    return const SendState();
  }

  void selectRecipient(String deviceId) {
    state = state.copyWith(recipientDeviceId: deviceId, done: false);
  }

  void addFiles(List<FileSource> picked) {
    state = state.copyWith(
      files: [...state.files, ...picked],
      done: false,
      clearProgress: true,
    );
  }

  void removeFile(FileSource file) {
    state = state.copyWith(
      files: state.files.where((f) => !identical(f, file)).toList(),
    );
  }

  /// 进度演示：定时推进到 100%（真上传引擎在 core_transfer，T07 接入）。
  void startDemoSend() {
    if (!state.canSend) return;
    _timer?.cancel();
    state = state.copyWith(progress: 0, sending: true, done: false);
    _timer = Timer.periodic(const Duration(milliseconds: 120), (timer) {
      final next = (state.progress ?? 0) + 0.04;
      if (next >= 1) {
        timer.cancel();
        state = state.copyWith(progress: 1, sending: false, done: true);
      } else {
        state = state.copyWith(progress: next);
      }
    });
  }

  void cancelDemoSend() {
    _timer?.cancel();
    state = state.copyWith(sending: false, clearProgress: true);
  }
}
