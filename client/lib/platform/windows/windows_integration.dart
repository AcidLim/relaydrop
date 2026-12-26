/// Windows 桌面集成 glue：把托盘、通知、窗口、拖拽与 App
/// 动作接起来，与 linux_integration.dart 的
/// LinuxDesktopIntegration 同构（菜单/提示文案/通知 payload
/// 约定一致）。托盘注册失败时自动降级：关窗不拦截（直接
/// 退出），通知照常发，设置页能看到降级状态。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:platform_api/platform_api.dart';

import 'windows_notifier.dart';
import 'windows_settings.dart';
import 'windows_tray.dart';
import 'windows_window.dart';

/// 通知 payload 约定（点击后定位到哪，与 Linux 一致）。
abstract final class WindowsNotificationPayload {
  static const String inbox = 'inbox';
  static const String sent = 'sent';
  static const String home = 'home';
}

final class WindowsDesktopIntegration {
  WindowsDesktopIntegration({
    required WindowsTray tray,
    required WindowsNotifier notifier,
    required WindowsWindowController window,
    required WindowsSettingsStore settings,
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

  final WindowsTray _tray;
  final WindowsNotifier _notifier;
  final WindowsWindowController _window;
  final WindowsSettingsStore _settings;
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

  /// 托盘注册结果（设置页展示降级状态用）。
  Future<bool> get trayReady => _trayReady ??= Future.value(_tray.isRegistered);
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

  /// 启动：注册托盘、应用关窗策略、订阅事件。重复调用无操作，
  /// 任何一步失败都降级，不抛错。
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
        case WindowsNotificationPayload.inbox:
          _onOpenInbox();
        case WindowsNotificationPayload.sent:
          _onOpenSent();
        default:
          _onOpenHome();
      }
      unawaited(_window.presentWindow());
    }));
    _subscriptions.add(_window.onFilesDropped.listen(_onFilesDropped));
    _subscriptions.add(_window.onCloseIntercepted.listen((_) {
      unawaited(_notifier.show(const NotificationRequest(
        id: 'minimized-to-tray',
        title: 'RelayDrop 仍在运行',
        body: '窗口已最小化到托盘，新文件到达时会通知你。',
        payload: WindowsNotificationPayload.home,
      )));
    }));

    await _tray.show(tooltip: _tooltip, menu: _menu);
    if (!_tray.isRegistered) {
      // Explorer 刚启动/重启时 NIM_ADD 可能暂时失败：稍后重试
      // 一次，避免整会话没有托盘图标。
      debugPrint('RelayDrop: tray register failed, retrying');
      await Future<void>.delayed(const Duration(seconds: 1));
      await _tray.show(tooltip: _tooltip, menu: _menu);
      debugPrint('RelayDrop: tray registered=${_tray.isRegistered}');
    }
    _trayReady = Future.value(_tray.isRegistered);
    await applyCloseToTrayPolicy();
    if (startHidden && !_tray.isRegistered) {
      debugPrint('RelayDrop: startHidden but no tray, showing window');
      await _window.presentWindow();
    }
  }

  /// 按设置 + 托盘注册状态应用关窗策略（语义同 Linux 版：
  /// 设置开且托盘已注册才拦截关窗；送达失败每秒重试最多 5 次）。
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
      payload: WindowsNotificationPayload.inbox,
    ));
  }

  /// 发送完成通知。
  Future<void> notifySendCompleted() {
    return _notifier.show(const NotificationRequest(
      id: 'send-completed',
      title: '发送完成',
      body: '文件已送达服务器，等待对方接收',
      payload: WindowsNotificationPayload.sent,
    ));
  }

  /// 接收完成通知。
  Future<void> notifyDownloadCompleted(String summary) {
    return _notifier.show(NotificationRequest(
      id: 'download-completed',
      title: '接收完成',
      body: summary,
      payload: WindowsNotificationPayload.inbox,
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
