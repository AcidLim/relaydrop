/// Android 集成 glue（T08）：把分享入口、通知点击、前台通知
/// 取消动作接到 App 回调上，并提供电池优化引导与 incoming
/// 副本清理。只依赖 platform_api 与本目录实现，不 import app 层；
/// composition root（lib/app/providers.dart）注入回调。
library;

import 'dart:async';

import 'package:platform_api/platform_api.dart';

import 'android_channel.dart';
import 'android_files.dart';
import 'android_notifier.dart';

final class AndroidIntegration {
  AndroidIntegration({
    required AndroidPlatform platform,
    required AndroidShareIntent shareIntent,
    required AndroidNotifier notifier,
    required void Function(SharePayload payload) onShare,
    required void Function(String payload) onNotificationTap,
    required void Function(String taskId) onTransferCancel,
  }) : _platform = platform,
       _shareIntent = shareIntent,
       _notifier = notifier,
       _onShare = onShare,
       _onNotificationTap = onNotificationTap,
       _onTransferCancel = onTransferCancel;

  final AndroidPlatform _platform;
  final AndroidShareIntent _shareIntent;
  final AndroidNotifier _notifier;
  final void Function(SharePayload payload) _onShare;
  final void Function(String payload) _onNotificationTap;
  final void Function(String taskId) _onTransferCancel;

  final List<StreamSubscription<Object?>> _subscriptions = [];
  bool _started = false;

  /// 启动：先订阅事件再通知 Kotlin 就绪，最后消费冷启动的
  /// 分享与通知点击（顺序保证不丢事件）。重复调用无操作，
  /// 任何一步失败都降级不抛错。
  Future<void> start() async {
    if (_started) return;
    _started = true;
    _subscriptions.add(_shareIntent.incoming.listen(_onShare));
    _subscriptions.add(_notifier.onTap.listen(_onNotificationTap));
    _subscriptions.add(
      _platform.transferCancelStream.listen(_onTransferCancel),
    );
    await _platform.markReady();
    final initialShare = await _shareIntent.initialPayload();
    if (initialShare != null && !initialShare.isEmpty) {
      _onShare(initialShare);
    }
    final initialTap = await _notifier.initialPayload();
    if (initialTap != null && initialTap.isNotEmpty) {
      _onNotificationTap(initialTap);
    }
    // 清理过期的分享/SAF incoming 副本（默认 30 天）：
    // 未发送完的续传凭据若超过这个期限，文件可能已被清，
    // 上层会按「原文件不在」提示重新选择，不会静默失败。
    unawaited(
      _platform.invokeOrNull<int>('cleanupIncoming', {'maxAgeDays': 30}),
    );
  }

  Future<void> dispose() async {
    for (final sub in _subscriptions) {
      await sub.cancel();
    }
    _subscriptions.clear();
  }

  // ---- 电池优化白名单（T08 要求 5，可选引导） ----

  Future<bool> isIgnoringBatteryOptimizations() async =>
      await _platform.invokeOrNull<bool>('isIgnoringBatteryOptimizations') ??
      true;

  /// 拉起系统「忽略电池优化」申请页；返回是否成功拉起。
  /// 用户是否同意由系统决定，回来后用
  /// [isIgnoringBatteryOptimizations] 复查。
  Future<bool> requestIgnoreBatteryOptimizations() async =>
      await _platform.invokeOrNull<bool>('requestIgnoreBatteryOptimizations') ??
      false;
}
