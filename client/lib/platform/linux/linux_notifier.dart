/// 桌面通知：org.freedesktop.Notifications（mako、dunst、
/// GNOME Shell、KDE 等都提供），纯 D-Bus 手写。
///
/// 点击通知（ActionInvoked 的 default 动作）经 [onTap]
/// 回传 payload，集成层据此聚焦窗口并定位收件箱。
/// 无通知服务时静默降级（isSupported=false、show 无操作）。
library;

import 'dart:async';

import 'package:dbus/dbus.dart';
import 'package:platform_api/platform_api.dart';

import 'linux_dbus.dart';

const String _notificationsName = 'org.freedesktop.Notifications';
const String _notificationsPath = '/org/freedesktop/Notifications';

final class LinuxNotifier implements Notifier {
  LinuxNotifier({LinuxDBus? bus}) : _bus = bus ?? LinuxDBus.session();

  final LinuxDBus? _bus;

  bool? _supported;
  bool _supportsActions = false;
  bool _listening = false;

  /// request.id → 服务端通知 ID（同 ID 重发覆盖、cancel 用）。
  final Map<String, int> _serverIds = {};

  /// 服务端通知 ID → payload（点击回传用）。
  final Map<int, String> _payloads = {};

  final _onTap = StreamController<String>.broadcast();

  @override
  bool get isSupported => _supported ?? _bus != null;

  @override
  Stream<String> get onTap => _onTap.stream;

  DBusRemoteObject? get _remote {
    final bus = _bus;
    if (bus == null) return null;
    return DBusRemoteObject(
      bus.client,
      name: _notificationsName,
      path: DBusObjectPath(_notificationsPath),
    );
  }

  /// 探测通知服务与 actions 能力（结果缓存）。
  Future<bool> probe() async {
    final bus = _bus;
    final remote = _remote;
    if (bus == null || remote == null) return _supported = false;
    if (!await bus.nameHasOwner(_notificationsName)) {
      return _supported = false;
    }
    try {
      final result = await remote
          .callMethod(_notificationsName, 'GetCapabilities', const [],
              replySignature: DBusSignature('as'))
          .timeout(const Duration(seconds: 2));
      final capabilities = result.returnValues[0].asStringArray();
      _supportsActions = capabilities.contains('actions');
      _supported = true;
    } catch (_) {
      // 有名字但调用失败：按不可用降级。
      _supported = false;
    }
    if (_supported == true) _listen();
    return _supported!;
  }

  void _listen() {
    final remote = _remote;
    if (remote == null || _listening) return;
    _listening = true;
    DBusRemoteObjectSignalStream(
      object: remote,
      interface: _notificationsName,
      name: 'ActionInvoked',
    ).listen((signal) {
      if (signal.values.length < 2) return;
      final serverId = signal.values[0].asUint32();
      final payload = _payloads.remove(serverId);
      _serverIds.removeWhere((_, id) => id == serverId);
      if (payload != null) _onTap.add(payload);
    }, onError: (_) {});
    DBusRemoteObjectSignalStream(
      object: remote,
      interface: _notificationsName,
      name: 'NotificationClosed',
    ).listen((signal) {
      if (signal.values.isEmpty) return;
      final serverId = signal.values[0].asUint32();
      _payloads.remove(serverId);
      _serverIds.removeWhere((_, id) => id == serverId);
    }, onError: (_) {});
  }

  @override
  Future<bool> requestPermission() async {
    // freedesktop 通知无权限申请流程；服务在即视为允许
    // （免打扰等由通知守护进程自行处理）。
    return probe();
  }

  @override
  Future<void> show(NotificationRequest request) async {
    final remote = _remote;
    if (remote == null) return;
    if (_supported == null && !await probe()) return;
    if (_supported != true) return;
    try {
      final result = await remote
          .callMethod(
            _notificationsName,
            'Notify',
            [
              const DBusString('RelayDrop'),
              DBusUint32(_serverIds[request.id] ?? 0),
              const DBusString('send-to'),
              DBusString(request.title),
              DBusString(request.body),
              DBusArray.string(
                _supportsActions ? const ['default', '打开'] : const [],
              ),
              DBusDict.stringVariant({
                'urgency': const DBusByte(1),
                'desktop-entry': const DBusString('com.relaydrop.RelayDrop'),
                'category': const DBusString('transfer'),
              }),
              const DBusInt32(-1),
            ],
            replySignature: DBusSignature('u'),
          )
          .timeout(const Duration(seconds: 3));
      final serverId = result.returnValues[0].asUint32();
      _serverIds[request.id] = serverId;
      final payload = request.payload;
      if (payload != null) _payloads[serverId] = payload;
    } catch (_) {
      // 通知发不出去不打扰用户主流程；下次 show 重新探测。
      _supported = null;
    }
  }

  @override
  Future<void> cancel(String id) async {
    final remote = _remote;
    final serverId = _serverIds.remove(id);
    if (remote == null || serverId == null) return;
    _payloads.remove(serverId);
    try {
      await remote.callMethod(_notificationsName, 'CloseNotification',
          [DBusUint32(serverId)]).timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  Future<void> dispose() => _onTap.close();
}
