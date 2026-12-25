/// Android 通知与后台保活（T08 要求 2）。
///
/// - [AndroidNotifier]：事件通知（新文件/完成/失败），权限被拒时
///   show 静默无操作，功能本身不受影响（降级）；
/// - [AndroidBackgroundKeeper]：传输期间启动 dataSync 前台服务
///   + 进度通知，引用计数——多个传输并发时只起一个服务，
///   最后一个结束才停。进度更新只在百分比变化时发通道调用，
///   避免高频进度回调刷爆 MethodChannel。
library;

import 'dart:async';

import 'package:platform_api/platform_api.dart';

import 'android_channel.dart';

final class AndroidNotifier implements Notifier {
  AndroidNotifier(this._platform);

  final AndroidPlatform _platform;

  @override
  bool get isSupported => true;

  /// Android 13+ 申请 POST_NOTIFICATIONS；更低版本 Kotlin 侧
  /// 直接返回 true。被拒返回 false，调用方降级为无通知。
  @override
  Future<bool> requestPermission() async =>
      await _platform.invokeOrNull<bool>('requestNotificationPermission') ??
      false;

  @override
  Future<void> show(NotificationRequest request) async {
    await _platform.invokeOrNull<void>('showNotification', {
      'id': request.id,
      'title': request.title,
      'body': request.body,
      'payload': request.payload,
    });
  }

  @override
  Future<void> cancel(String id) async {
    await _platform.invokeOrNull<void>('cancelNotification', {'id': id});
  }

  @override
  Stream<String> get onTap => _platform.notificationTapStream;

  /// 冷启动点通知带入的 payload（只消费一次，没有为 null）。
  Future<String?> initialPayload() =>
      _platform.invokeOrNull<String>('initialNotificationPayload');
}

/// 一次保活租约（Android 版带进度更新能力）。
final class AndroidBackgroundLease implements BackgroundLease {
  AndroidBackgroundLease._(this._keeper, this.taskId);

  final AndroidBackgroundKeeper _keeper;

  /// 通知「取消」动作回传的任务 ID。
  final String taskId;

  bool _released = false;

  /// 更新进度通知。percent 0..100，-1 不确定。
  Future<void> update({
    required String title,
    required String body,
    required int percent,
    String? payload,
  }) async {
    if (_released) return;
    await _keeper._update(
      taskId: taskId,
      title: title,
      body: body,
      percent: percent,
      payload: payload,
    );
  }

  @override
  Future<void> release() async {
    if (_released) return;
    _released = true;
    await _keeper._release(taskId);
  }
}

final class AndroidBackgroundKeeper implements BackgroundKeeper {
  AndroidBackgroundKeeper(this._platform);

  final AndroidPlatform _platform;

  int _refCount = 0;
  String? _currentTaskId;
  int _lastPercent = -2;

  @override
  bool get isSupported => true;

  @override
  Future<BackgroundLease> acquire(String reason) =>
      acquireForTask(taskId: 'transfer', reason: reason);

  /// 带任务 ID 申请保活（通知取消动作靠它定位任务）。
  Future<AndroidBackgroundLease> acquireForTask({
    required String taskId,
    required String reason,
    String? payload,
  }) async {
    _refCount++;
    _currentTaskId = taskId;
    _lastPercent = -1;
    // 每个新任务都发 start：Kotlin 侧据此刷新通知标题/取消目标，
    // 服务已在跑时等价于 update，不会重复起服务。
    await _platform.invokeOrNull<void>('startTransferService', {
      'taskId': taskId,
      'title': reason,
      'body': '切到后台也会继续传输',
      'progress': -1,
      'payload': payload,
    });
    return AndroidBackgroundLease._(this, taskId);
  }

  Future<void> _update({
    required String taskId,
    required String title,
    required String body,
    required int percent,
    String? payload,
  }) async {
    // 只有当前展示的任务更新通知；百分比没变不重复发。
    if (taskId != _currentTaskId || percent == _lastPercent) return;
    _lastPercent = percent;
    await _platform.invokeOrNull<void>('updateTransferService', {
      'taskId': taskId,
      'title': title,
      'body': body,
      'progress': percent,
      'payload': payload,
    });
  }

  Future<void> _release(String taskId) async {
    if (_refCount > 0) _refCount--;
    if (_refCount > 0) return;
    _currentTaskId = null;
    _lastPercent = -2;
    await _platform.invokeOrNull<void>('stopTransferService');
  }
}

/// 不支持后台保活的平台（Linux 桌面等）的无操作实现。
final class UnsupportedBackgroundKeeper implements BackgroundKeeper {
  const UnsupportedBackgroundKeeper();

  @override
  bool get isSupported => false;

  @override
  Future<BackgroundLease> acquire(String reason) async => const _NoopLease();
}

final class _NoopLease implements BackgroundLease {
  const _NoopLease();

  @override
  Future<void> release() async {}
}
