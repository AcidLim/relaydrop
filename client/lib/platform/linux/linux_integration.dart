/// Linux 桌面集成 glue：把托盘、通知、窗口、拖拽与 App 动作
/// （打开窗口、定位收件箱、退出、拖入文件）接起来。
///
/// 本类只依赖 platform_api 接口与回调，不 import app 层；
/// composition root（lib/app/providers.dart）负责注入回调。
/// 托盘未注册时自动降级：关窗不拦截（普通窗口行为、直接
/// 退出），通知照常发，设置页能看到降级状态。托盘注册状态
/// 后续变化（桌面壳晚启动、重启）时会重新应用关窗策略。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint;

import 'package:platform_api/platform_api.dart';

import 'linux_notifier.dart';
import 'linux_settings.dart';
import 'linux_tray.dart';
import 'linux_window.dart';

/// 通知 payload 约定（点击后定位到哪）。
abstract final class LinuxNotificationPayload {
  static const String inbox = 'inbox';
  static const String sent = 'sent';
  static const String home = 'home';
}

final class LinuxDesktopIntegration {
  LinuxDesktopIntegration({
    required LinuxTray tray,
    required LinuxNotifier notifier,
    required LinuxWindowController window,
    required LinuxSettingsStore settings,
    required void Function() onOpenHome,
    required void Function() onOpenInbox,
    required void Function() onOpenSent,
    required void Function(List<String> paths) onFilesDropped,
    this.startHidden = false,
  })  : _tray = tray,
        _notifier = notifier,
        _window = window,
        _settings = settings,
        _onOpenHome = onOpenHome,
        _onOpenInbox = onOpenInbox,
        _onOpenSent = onOpenSent,
        _onFilesDropped = onFilesDropped;

  final LinuxTray _tray;
  final LinuxNotifier _notifier;
  final LinuxWindowController _window;
  final LinuxSettingsStore _settings;
  final void Function() _onOpenHome;
  final void Function() _onOpenInbox;
  final void Function() _onOpenSent;
  final void Function(List<String> paths) _onFilesDropped;

  /// 静默启动（--hidden）：窗口初始隐藏、只进托盘；
  /// 托盘注册失败时降级为正常显示。
  final bool startHidden;

  final List<StreamSubscription<Object?>> _subscriptions = [];
  Timer? _policyRetryTimer;
  int _policyRetries = 0;
  bool _started = false;
  int _pendingCount = 0;

  Future<bool>? _trayReady;

  /// 托盘探测结果（设置页展示降级状态用，缓存避免反复探测）。
  Future<bool> get trayReady => _trayReady ??= _tray.probe();
  bool get traySupported => _tray.isSupported;
  bool get notifierSupported => _notifier.isSupported;

  List<TrayMenuItem> get _menu => [
        const TrayMenuItem(id: 'open', label: '打开 RelayDrop'),
        TrayMenuItem(
          id: 'inbox',
          label: _pendingCount > 0 ? '收件箱（$_pendingCount 待接收）' : '收件箱',
        ),
        const TrayMenuItem(id: 'separator', label: '-'),
        const TrayMenuItem(id: 'quit', label: '退出'),
      ];

  String get _tooltip =>
      _pendingCount > 0 ? 'RelayDrop · $_pendingCount 个文件待接收' : 'RelayDrop';

  /// 启动：探测托盘/通知、注册托盘、应用关窗策略、订阅事件。
  /// 重复调用无操作。任何一步失败都降级，不抛错。
  Future<void> start() async {
    if (_started) return;
    _started = true;

    _subscriptions.add(_tray.onClicked.listen((_) {
      unawaited(_window.presentWindow());
    }));
    _subscriptions.add(_tray.onMenuItemSelected.listen((id) {
      switch (id) {
        case 'open':
          _onOpenHome();
          unawaited(_window.presentWindow());
        case 'inbox':
          _onOpenInbox();
          unawaited(_window.presentWindow());
        case 'quit':
          unawaited(_window.quit());
      }
    }));
    _subscriptions.add(_notifier.onTap.listen((payload) {
      switch (payload) {
        case LinuxNotificationPayload.inbox:
          _onOpenInbox();
        case LinuxNotificationPayload.sent:
          _onOpenSent();
        default:
          _onOpenHome();
      }
      unawaited(_window.presentWindow());
    }));
    // 托盘注册状态变化（watcher 晚出现补注册、桌面壳重启后
    // 图标消失/回来）时重新应用关窗策略。旧代码只在 start()
    // 时应用一次：启动时托盘还没注册好，之后图标出现了，
    // 关窗却仍直接退出、托盘随之消失。
    _subscriptions.add(_tray.onRegisteredChanged.listen((registered) {
      debugPrint('RelayDrop: tray registered=$registered');
      _trayReady = Future.value(_tray.isSupported);
      unawaited(applyCloseToTrayPolicy());
    }));
    _subscriptions.add(_window.onFilesDropped.listen(_onFilesDropped));
    _subscriptions.add(_window.onCloseIntercepted.listen((_) {
      // 首次关窗到托盘时发一条通知说明 App 还在运行，
      // 避免用户以为已退出（同一 id 覆盖，不刷屏）。
      unawaited(_notifier.show(const NotificationRequest(
        id: 'minimized-to-tray',
        title: 'RelayDrop 仍在运行',
        body: '窗口已最小化到托盘，新文件到达时会通知你。',
        payload: LinuxNotificationPayload.home,
      )));
    }));

    await _notifier.probe();
    await _tray.show(tooltip: _tooltip, menu: _menu);
    _trayReady = Future.value(_tray.isSupported);
    await applyCloseToTrayPolicy();
    if (startHidden && !_tray.isRegistered) {
      // 静默启动但托盘不可用：降级正常显示，别藏丢窗口。
      debugPrint('RelayDrop: startHidden but no tray, showing window');
      await _window.presentWindow();
    }
  }

  /// 按设置 + 托盘注册状态应用关窗策略：设置开且托盘图标
  /// 已真正注册才拦截关窗（隐藏到托盘、进程驻留）；否则
  /// 关窗即退出（无托盘环境降级，不把窗口藏到找不回来的
  /// 地方）。送达 runner 失败时每秒重试（最多 5 次），避免策略
  /// 静默丢失。
  Future<void> applyCloseToTrayPolicy({bool isRetry = false}) async {
    if (!isRetry) _policyRetries = 0;
    final settings = await _settings.load();
    final enabled = settings.closeToTray && _tray.isRegistered;
    debugPrint(
      'RelayDrop: close-to-tray=$enabled '
      '(setting=${settings.closeToTray}, '
      'trayRegistered=${_tray.isRegistered})',
    );
    final delivered = await _window.setCloseToTray(enabled);
    _policyRetryTimer?.cancel();
    if (!delivered && _policyRetries < 5) {
      _policyRetries++;
      _policyRetryTimer = Timer(const Duration(seconds: 1), () {
        unawaited(applyCloseToTrayPolicy(isRetry: true));
      });
    }
  }

  /// 收件箱待接收数变化：更新托盘菜单/提示。
  Future<void> updatePendingCount(int count) async {
    if (count == _pendingCount) return;
    _pendingCount = count;
    await _tray.setTooltip(_tooltip);
    await _tray.setMenu(_menu);
  }

  /// 新文件到达通知（待接收数增加时由心跳路径调用）。
  Future<void> notifyNewFiles(int pendingCount) {
    return _notifier.show(NotificationRequest(
      id: 'inbox-pending',
      title: '有新文件待接收',
      body:
          pendingCount > 1 ? '收件箱里有 $pendingCount 个文件等待接收' : '收件箱里有 1 个文件等待接收',
      payload: LinuxNotificationPayload.inbox,
    ));
  }

  /// 发送完成通知。
  Future<void> notifySendCompleted() {
    return _notifier.show(const NotificationRequest(
      id: 'send-completed',
      title: '发送完成',
      body: '文件已送达服务器，等待对方接收',
      payload: LinuxNotificationPayload.sent,
    ));
  }

  /// 接收完成通知。
  Future<void> notifyDownloadCompleted(String summary) {
    return _notifier.show(NotificationRequest(
      id: 'download-completed',
      title: '接收完成',
      body: summary,
      payload: LinuxNotificationPayload.inbox,
    ));
  }

  Future<void> dispose() async {
    _policyRetryTimer?.cancel();
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
    await _tray.dispose();
    await _notifier.dispose();
    await _window.dispose();
  }
}
