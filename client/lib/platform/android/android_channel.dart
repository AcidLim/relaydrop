/// Android 平台实现枢纽（T08）。
///
/// Dart 与 Kotlin 之间只用一条 MethodChannel
/// （[AndroidPlatform.channelName]），契约如下，改任何一侧必须
/// 同步另一侧并更新 HANDOFF-T08.md 的对照表：
///
/// Dart → Kotlin：
/// - `ready` → null（Dart 已订阅事件，Kotlin 此后可推送）
/// - `secureRead {key}` → String?；`secureWrite {key, value}`；
///   `secureDelete {key}`
/// - `requestNotificationPermission` → bool
/// - `showNotification {id, title, body, payload}`；
///   `cancelNotification {id}`
/// - `startTransferService / updateTransferService
///   {taskId, title, body, progress, payload}`（progress 0..100，
///   -1 不确定）；`stopTransferService`
/// - `pickFiles {allowMultiple}` →
///   `[{path, name, size, mime}]`（SAF 选中后流式落到受控
///   incoming 目录，返回本地路径；取消返回空列表）
/// - `initialShare` → `{files: [...], text: String?}` 或 null
///   （冷启动分享，只消费一次）
/// - `initialNotificationPayload` → String?（冷启动点通知，只消费一次）
/// - `publishDownload {path, name, mime}` →
///   `{name, locationLabel}`（流式发布到下载/RelayDrop，
///   重名自动去重；不删除源文件，由 Dart 决定）
/// - `isIgnoringBatteryOptimizations` → bool；
///   `requestIgnoreBatteryOptimizations` → bool（是否成功拉起系统页）
/// - `cleanupIncoming {maxAgeDays}` → int（删除过期 incoming 副本数）
///
/// Kotlin → Dart：
/// - `onShare {files, text}`（App 运行中收到分享）
/// - `onNotificationTap {payload}`
/// - `onTransferCancel {taskId}`（前台通知「取消」动作）
///
/// 为什么分享/SAF 文件要先流式落一份到 incoming 目录：现有传输
/// isolate 只传本地路径（transfer_runner.dart），续传凭据也只存
/// 路径；content URI 的临时授权在进程被杀后不保证还在。流式拷贝
/// 内存占用恒定，代价是多一份磁盘副本，发送成功后删除、过期自动
/// 清理（见 android_integration.dart 与 providers 的接线）。
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:platform_api/platform_api.dart';

import '../local_files.dart';

/// 一次分享/选择带入的本地文件描述（Kotlin 侧已流式落盘）。
final class AndroidIncomingFile {
  const AndroidIncomingFile({
    required this.path,
    required this.name,
    required this.size,
    this.mime,
  });

  final String path;
  final String name;
  final int size;
  final String? mime;

  /// 转成同时满足 core_domain 与 platform_api 的文件源。
  /// 展示名用 provider 给的原始名（incoming 目录里的文件名已清洗，
  /// 与展示名可能略有差异，以展示名为准上报协议）。
  LocalFileSource toFileSource() =>
      LocalFileSource(path: path, size: size, name: name);

  static AndroidIncomingFile? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<Object?, Object?>();
    final path = map['path'];
    final name = map['name'];
    final size = map['size'];
    if (path is! String || path.isEmpty) return null;
    if (name is! String || name.isEmpty) return null;
    if (size is! num || size < 0) return null;
    final mime = map['mime'];
    return AndroidIncomingFile(
      path: path,
      name: name,
      size: size.toInt(),
      mime: mime is String && mime.isNotEmpty ? mime : null,
    );
  }
}

/// 解析 Kotlin 传来的分享载荷；形状不对时返回空载荷不崩溃。
SharePayload parseSharePayload(Object? raw) {
  if (raw is! Map) return const SharePayload();
  final map = raw.cast<Object?, Object?>();
  final files = <FileSource>[];
  final rawFiles = map['files'];
  if (rawFiles is List) {
    for (final entry in rawFiles) {
      final file = AndroidIncomingFile.tryParse(entry);
      if (file != null) files.add(file.toFileSource());
    }
  }
  final text = map['text'];
  return SharePayload(
    files: files,
    text: text is String && text.isNotEmpty ? text : null,
  );
}

/// 通知 payload → 导航下标（与 shell.dart 的目的地顺序一致：
/// 0 设备 / 1 发送 / 2 收件箱 / 3 记录 / 4 设置）。未知 payload 回首页。
int navIndexForNotificationPayload(String? payload) => switch (payload) {
  'send' => 1,
  'inbox' => 2,
  'sent' => 3,
  _ => 0,
};

/// 是否为 incoming 副本路径（发送成功后可安全删除的受控副本）。
bool isIncomingCachePath(String path) =>
    path.replaceAll('\\', '/').contains('/relaydrop_incoming/');

/// 进度分数 → 通知百分比；未知/越界收敛到 -1（不确定）或 0..100。
int notificationProgressPercent(double? fraction) {
  if (fraction == null || fraction.isNaN) return -1;
  return (fraction.clamp(0.0, 1.0) * 100).round();
}

/// 是否该弹电池优化引导：未加白名单且从未提示过才弹。
bool shouldShowBatteryGuidance({
  required bool isIgnoringBatteryOptimizations,
  required bool alreadyShown,
}) => !isIgnoringBatteryOptimizations && !alreadyShown;

/// Android 平台枢纽：持有通道、事件流缓冲与各接口实现。
///
/// 事件在 Dart 订阅前到达时先缓冲，订阅后补发，避免冷启动分享/
/// 点通知在集成层就绪前丢失。
final class AndroidPlatform {
  AndroidPlatform({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName) {
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  static const String channelName = 'com.relaydrop/platform';

  final MethodChannel _channel;

  final List<SharePayload> _bufferedShares = [];
  final List<String> _bufferedTaps = [];
  final List<String> _bufferedCancels = [];

  late final StreamController<SharePayload> _shares =
      StreamController<SharePayload>.broadcast(onListen: _flushShares);
  late final StreamController<String> _taps =
      StreamController<String>.broadcast(onListen: _flushTaps);
  late final StreamController<String> _cancels =
      StreamController<String>.broadcast(onListen: _flushCancels);

  Stream<SharePayload> get shareStream => _shares.stream;
  Stream<String> get notificationTapStream => _taps.stream;
  Stream<String> get transferCancelStream => _cancels.stream;

  void _flushShares() {
    if (!_shares.hasListener) return;
    final pending = List<SharePayload>.of(_bufferedShares);
    _bufferedShares.clear();
    for (final payload in pending) {
      _shares.add(payload);
    }
  }

  void _flushTaps() {
    if (!_taps.hasListener) return;
    final pending = List<String>.of(_bufferedTaps);
    _bufferedTaps.clear();
    for (final payload in pending) {
      _taps.add(payload);
    }
  }

  void _flushCancels() {
    if (!_cancels.hasListener) return;
    final pending = List<String>.of(_bufferedCancels);
    _bufferedCancels.clear();
    for (final taskId in pending) {
      _cancels.add(taskId);
    }
  }

  Future<Object?> _handleNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'onShare':
        final payload = parseSharePayload(call.arguments);
        if (!payload.isEmpty) {
          if (_shares.hasListener) {
            _shares.add(payload);
          } else {
            _bufferedShares.add(payload);
          }
        }
      case 'onNotificationTap':
        final args = call.arguments;
        final payload = args is Map ? args['payload'] : null;
        if (payload is String && payload.isNotEmpty) {
          if (_taps.hasListener) {
            _taps.add(payload);
          } else {
            _bufferedTaps.add(payload);
          }
        }
      case 'onTransferCancel':
        final args = call.arguments;
        final taskId = args is Map ? args['taskId'] : null;
        if (taskId is String && taskId.isNotEmpty) {
          if (_cancels.hasListener) {
            _cancels.add(taskId);
          } else {
            _bufferedCancels.add(taskId);
          }
        }
    }
    return null;
  }

  /// 集成层订阅完事件后调用：通知 Kotlin 可以推送运行中事件。
  Future<void> markReady() async {
    try {
      await _channel.invokeMethod<void>('ready');
    } on PlatformException {
      // 通道不可用（非 Android 测试环境等）时静默降级。
    } on MissingPluginException {
      // 同上。
    }
  }

  /// 调用 Kotlin 方法；通道缺失/平台异常时返回 null 而不抛，
  /// 供「降级不崩溃」的通知/保活/电池类调用使用。
  /// 安全存储与文件类调用不走这里（失败必须让上层知道）。
  Future<T?> invokeOrNull<T>(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<T?> invoke<T>(String method, [Object? arguments]) =>
      _channel.invokeMethod<T>(method, arguments);

  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
    await _shares.close();
    await _taps.close();
    await _cancels.close();
  }
}
