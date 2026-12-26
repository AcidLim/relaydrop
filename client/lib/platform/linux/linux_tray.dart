/// 系统托盘：StatusNotifierItem + com.canonical.dbusmenu，
/// 纯 D-Bus 手写（经 dbus 包），不依赖原生插件。
///
/// 能力探测：先查 `org.kde.StatusNotifierWatcher` 是否有
/// 提供者（Waybar、KDE、带 appindicator 扩展的 GNOME 等提供；
/// 裸 Wayland 合成器如部分 Umbriel/Noctalia 配置可能没有）。
/// 没有 watcher 时 [isSupported] 为 false、[show] 静默无操作，
/// App 退化为普通窗口 + 桌面通知，不报错、不刷日志；
/// 之后 watcher 出现（NameOwnerChanged）会自动补注册，
/// 并经 [LinuxTray.onRegisteredChanged] 通知上层重新应用
/// 关窗到托盘策略（否则托盘晚注册时关窗仍会直接退出）。
library;

import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:platform_api/platform_api.dart';

import 'linux_dbus.dart';

const String _watcherName = 'org.kde.StatusNotifierWatcher';
const String _itemInterface = 'org.kde.StatusNotifierItem';
const String _menuInterface = 'com.canonical.dbusmenu';

final class LinuxTray implements Tray {
  LinuxTray({LinuxDBus? bus, this.iconName = 'send-to'})
      : _bus = bus ?? LinuxDBus.session();

  final LinuxDBus? _bus;

  /// 图标主题名（仓库暂无正式图标资产，先用系统主题图标；
  /// 图标落地后改 relaydrop，见 deploy/linux/README.md）。
  final String iconName;

  bool _supported = false;
  bool _wantShown = false;
  bool _registered = false;
  bool _objectsRegistered = false;
  String _tooltip = 'RelayDrop';
  List<TrayMenuItem> _menu = const [];
  int _menuRevision = 1;

  final _clicked = StreamController<void>.broadcast();
  final _menuSelected = StreamController<String>.broadcast();
  final _registeredChanged = StreamController<bool>.broadcast();
  Future<void>? _registering;
  StreamSubscription<DBusSignal>? _watcherSubscription;

  late final _itemObject = _StatusNotifierItemObject(this);
  late final _menuObject = _DbusMenuObject(this);

  String get _busName => 'org.kde.StatusNotifierItem-$pid-1';

  @override
  bool get isSupported => _supported;

  /// 托盘图标是否已真正注册到 watcher（用户看得见、点得到）。
  /// 关窗到托盘策略以此为准，而不是 [isSupported]（watcher
  /// 存在但注册未完成/失败时隐藏窗口会让用户找不到入口）。
  bool get isRegistered => _registered;

  /// [isRegistered] 变化通知：watcher 晚出现补注册成功、
  /// watcher 消失、注册失败时发出，上层据此重新应用关窗策略。
  Stream<bool> get onRegisteredChanged => _registeredChanged.stream;

  void _setRegistered(bool value) {
    if (_registered == value) return;
    _registered = value;
    if (!_registeredChanged.isClosed) _registeredChanged.add(value);
  }

  @override
  Stream<void> get onClicked => _clicked.stream;

  @override
  Stream<String> get onMenuItemSelected => _menuSelected.stream;

  /// 探测 watcher 是否存在（结果缓存到 [isSupported]）。
  Future<bool> probe() async {
    final bus = _bus;
    if (bus == null) return _supported = false;
    _supported = await bus.nameHasOwner(_watcherName);
    return _supported;
  }

  @override
  Future<void> show({
    required String tooltip,
    List<TrayMenuItem> menu = const [],
  }) async {
    _tooltip = tooltip;
    _menu = menu;
    _wantShown = true;
    _watchForWatcher();
    if (await probe()) await _register();
  }

  @override
  Future<void> setTooltip(String tooltip) async {
    _tooltip = tooltip;
    if (_registered) {
      await _itemObject.emitSignal(_itemInterface, 'NewToolTip');
      await _itemObject.emitSignal(_itemInterface, 'NewTitle');
    }
  }

  @override
  Future<void> setMenu(List<TrayMenuItem> menu) async {
    _menu = menu;
    _menuRevision++;
    if (_registered) {
      await _menuObject.emitSignal(_menuInterface, 'LayoutUpdated', [
        DBusUint32(_menuRevision),
        DBusInt32(0),
      ]);
    }
  }

  @override
  Future<void> hide() async {
    _wantShown = false;
    await _unregister();
  }

  Future<void> dispose() async {
    await _watcherSubscription?.cancel();
    await hide();
    await _clicked.close();
    await _menuSelected.close();
    await _registeredChanged.close();
  }

  void _watchForWatcher() {
    final bus = _bus;
    if (bus == null || _watcherSubscription != null) return;
    _watcherSubscription = DBusSignalStream(
      bus.client,
      interface: 'org.freedesktop.DBus',
      name: 'NameOwnerChanged',
      path: DBusObjectPath('/org/freedesktop/DBus'),
    ).listen((signal) async {
      if (signal.values.length < 3) return;
      final name = signal.values[0].asString();
      if (name != _watcherName) return;
      final newOwner = signal.values[2].asString();
      _supported = newOwner.isNotEmpty;
      if (_supported && _wantShown && !_registered) {
        await _register();
      } else if (!_supported) {
        // watcher 没了：图标随之消失，保留对象与 bus name，
        // 等它回来时重新 Register；同时通知上层关掉关窗拦截，
        // 否则窗口隐藏后无托盘入口可恢复。
        _setRegistered(false);
      }
    }, onError: (_) {});
  }

  Future<void> _register() {
    // show() 与 NameOwnerChanged 可能并发触发注册，只跑一份，
    // 否则重复 registerObject/requestName 会互相打架，
    // 失败一方的清理还会把成功一方的注册拆掉。
    return _registering ??= _registerOnce().whenComplete(() {
      _registering = null;
    });
  }

  Future<void> _registerOnce() async {
    final bus = _bus;
    if (bus == null || _registered) return;
    try {
      if (!_objectsRegistered) {
        await bus.client.registerObject(_itemObject);
        await bus.client.registerObject(_menuObject);
        _objectsRegistered = true;
      }
      await bus.client.requestName(_busName);
      final watcher = DBusRemoteObject(
        bus.client,
        name: _watcherName,
        path: DBusObjectPath('/StatusNotifierWatcher'),
      );
      await watcher.callMethod(_watcherName, 'RegisterStatusNotifierItem',
          [DBusString(_busName)]).timeout(const Duration(seconds: 3));
      _supported = true;
      _setRegistered(true);
    } catch (_) {
      // 注册失败按不可用降级，不打扰用户。
      _supported = false;
      await _unregister();
    }
  }

  Future<void> _unregister() async {
    final bus = _bus;
    _setRegistered(false);
    _objectsRegistered = false;
    if (bus == null) return;
    try {
      await bus.client.unregisterObject(_itemObject);
    } catch (_) {}
    try {
      await bus.client.unregisterObject(_menuObject);
    } catch (_) {}
    try {
      await bus.client.releaseName(_busName);
    } catch (_) {}
  }

  Map<String, DBusValue> get _itemProperties => {
        'Category': const DBusString('ApplicationStatus'),
        'Id': const DBusString('relaydrop'),
        'Title': DBusString(_tooltip),
        'Status': const DBusString('Active'),
        'WindowId': const DBusInt32(0),
        'IconName': DBusString(iconName),
        'IconThemePath': const DBusString(''),
        'OverlayIconName': const DBusString(''),
        'AttentionIconName': const DBusString(''),
        'ItemIsMenu': const DBusBoolean(false),
        'Menu': DBusObjectPath('/MenuBar'),
        'ToolTip': DBusStruct([
          DBusString(iconName),
          DBusArray(DBusSignature('(iiay)')),
          const DBusString('RelayDrop'),
          DBusString(_tooltip),
        ]),
      };
}

final class _StatusNotifierItemObject extends DBusObject {
  _StatusNotifierItemObject(this._tray)
      : super(DBusObjectPath('/StatusNotifierItem'));

  final LinuxTray _tray;

  @override
  List<DBusIntrospectInterface> introspect() => [
        DBusIntrospectInterface(_itemInterface, methods: [
          DBusIntrospectMethod('Activate', args: [
            DBusIntrospectArgument(
                DBusSignature('i'), DBusArgumentDirection.in_,
                name: 'x'),
            DBusIntrospectArgument(
                DBusSignature('i'), DBusArgumentDirection.in_,
                name: 'y'),
          ]),
          DBusIntrospectMethod('SecondaryActivate', args: [
            DBusIntrospectArgument(
                DBusSignature('i'), DBusArgumentDirection.in_,
                name: 'x'),
            DBusIntrospectArgument(
                DBusSignature('i'), DBusArgumentDirection.in_,
                name: 'y'),
          ]),
          DBusIntrospectMethod('ContextMenu', args: [
            DBusIntrospectArgument(
                DBusSignature('i'), DBusArgumentDirection.in_,
                name: 'x'),
            DBusIntrospectArgument(
                DBusSignature('i'), DBusArgumentDirection.in_,
                name: 'y'),
          ]),
        ], signals: [
          DBusIntrospectSignal('NewTitle'),
          DBusIntrospectSignal('NewIcon'),
          DBusIntrospectSignal('NewToolTip'),
          DBusIntrospectSignal('NewStatus', args: [
            DBusIntrospectArgument(
                DBusSignature('s'), DBusArgumentDirection.out,
                name: 'status'),
          ]),
        ], properties: [
          for (final name in _tray._itemProperties.keys)
            DBusIntrospectProperty(
              name,
              _tray._itemProperties[name]!.signature,
              access: DBusPropertyAccess.read,
            ),
        ]),
      ];

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall methodCall) async {
    if (methodCall.interface != _itemInterface) {
      return DBusMethodErrorResponse.unknownInterface();
    }
    switch (methodCall.name) {
      case 'Activate':
      case 'SecondaryActivate':
        _tray._clicked.add(null);
        return DBusMethodSuccessResponse();
      case 'ContextMenu':
      case 'Scroll':
        // 右键菜单由 host 用 Menu 属性自行拉起；滚轮不处理。
        return DBusMethodSuccessResponse();
      default:
        return DBusMethodErrorResponse.unknownMethod();
    }
  }

  @override
  Future<DBusMethodResponse> getProperty(String interface, String name) async {
    if (interface != _itemInterface) {
      return DBusMethodErrorResponse.unknownInterface();
    }
    final value = _tray._itemProperties[name];
    if (value == null) return DBusMethodErrorResponse.unknownProperty();
    return DBusGetPropertyResponse(value);
  }

  @override
  Future<DBusMethodResponse> getAllProperties(String interface) async {
    if (interface != _itemInterface) {
      return DBusMethodErrorResponse.unknownInterface();
    }
    return DBusGetAllPropertiesResponse(_tray._itemProperties);
  }
}

final class _DbusMenuObject extends DBusObject {
  _DbusMenuObject(this._tray) : super(DBusObjectPath('/MenuBar'));

  final LinuxTray _tray;

  Map<String, DBusValue> get _properties => {
        'Version': const DBusUint32(3),
        'TextDirection': const DBusString('ltr'),
        'Status': const DBusString('normal'),
        'IconThemePath': DBusArray.string(const []),
      };

  /// 菜单项布局节点 (ia{sv}av)。label 为 '-' 时渲染为分隔线。
  DBusStruct _layoutNode(int id, TrayMenuItem? item) {
    final properties = <String, DBusValue>{};
    final children = <DBusValue>[];
    if (item == null) {
      properties['children-display'] = const DBusString('submenu');
      for (var i = 0; i < _tray._menu.length; i++) {
        children.add(DBusVariant(_layoutNode(i + 1, _tray._menu[i])));
      }
    } else if (item.label == '-') {
      properties['type'] = const DBusString('separator');
      properties['visible'] = const DBusBoolean(true);
    } else {
      properties['label'] = DBusString(item.label);
      properties['enabled'] = DBusBoolean(item.enabled);
      properties['visible'] = const DBusBoolean(true);
    }
    return DBusStruct([
      DBusInt32(id),
      DBusDict.stringVariant(properties),
      DBusArray(DBusSignature('v'), children),
    ]);
  }

  @override
  List<DBusIntrospectInterface> introspect() => [
        DBusIntrospectInterface(_menuInterface, methods: [
          DBusIntrospectMethod('GetLayout', args: [
            DBusIntrospectArgument(
                DBusSignature('i'), DBusArgumentDirection.in_,
                name: 'parentId'),
            DBusIntrospectArgument(
                DBusSignature('i'), DBusArgumentDirection.in_,
                name: 'recursionDepth'),
            DBusIntrospectArgument(
                DBusSignature('as'), DBusArgumentDirection.in_,
                name: 'propertyNames'),
            DBusIntrospectArgument(
                DBusSignature('u'), DBusArgumentDirection.out,
                name: 'revision'),
            DBusIntrospectArgument(
                DBusSignature('(ia{sv}av)'), DBusArgumentDirection.out,
                name: 'layout'),
          ]),
          DBusIntrospectMethod('Event', args: [
            DBusIntrospectArgument(
                DBusSignature('i'), DBusArgumentDirection.in_,
                name: 'id'),
            DBusIntrospectArgument(
                DBusSignature('s'), DBusArgumentDirection.in_,
                name: 'eventId'),
            DBusIntrospectArgument(
                DBusSignature('v'), DBusArgumentDirection.in_,
                name: 'data'),
            DBusIntrospectArgument(
                DBusSignature('u'), DBusArgumentDirection.in_,
                name: 'timestamp'),
          ]),
          DBusIntrospectMethod('AboutToShow', args: [
            DBusIntrospectArgument(
                DBusSignature('i'), DBusArgumentDirection.in_,
                name: 'id'),
            DBusIntrospectArgument(
                DBusSignature('b'), DBusArgumentDirection.out,
                name: 'needUpdate'),
          ]),
        ], signals: [
          DBusIntrospectSignal('LayoutUpdated', args: [
            DBusIntrospectArgument(
                DBusSignature('u'), DBusArgumentDirection.out,
                name: 'revision'),
            DBusIntrospectArgument(
                DBusSignature('i'), DBusArgumentDirection.out,
                name: 'parent'),
          ]),
        ], properties: [
          DBusIntrospectProperty('Version', DBusSignature('u'),
              access: DBusPropertyAccess.read),
          DBusIntrospectProperty('TextDirection', DBusSignature('s'),
              access: DBusPropertyAccess.read),
          DBusIntrospectProperty('Status', DBusSignature('s'),
              access: DBusPropertyAccess.read),
          DBusIntrospectProperty('IconThemePath', DBusSignature('as'),
              access: DBusPropertyAccess.read),
        ]),
      ];

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall methodCall) async {
    if (methodCall.interface != _menuInterface) {
      return DBusMethodErrorResponse.unknownInterface();
    }
    switch (methodCall.name) {
      case 'GetLayout':
        return DBusMethodSuccessResponse([
          DBusUint32(_tray._menuRevision),
          _layoutNode(0, null),
        ]);
      case 'GetGroupProperties':
        // (ai,as) -> a(ia{sv})：返回全部菜单项属性。
        return DBusMethodSuccessResponse([
          DBusArray(DBusSignature('(ia{sv})'), [
            for (var i = 0; i < _tray._menu.length; i++)
              DBusStruct([
                DBusInt32(i + 1),
                (_layoutNode(i + 1, _tray._menu[i]).children[1]),
              ]),
          ]),
        ]);
      case 'GetProperty':
        final id = methodCall.values[0].asInt32();
        final name = methodCall.values[1].asString();
        if (id < 1 || id > _tray._menu.length) {
          return DBusMethodErrorResponse.invalidArgs('unknown menu id');
        }
        final props = _layoutNode(id, _tray._menu[id - 1])
            .children[1]
            .asStringVariantDict();
        final value = props[name];
        if (value == null) return DBusMethodErrorResponse.unknownProperty();
        return DBusMethodSuccessResponse([DBusVariant(value)]);
      case 'Event':
        final id = methodCall.values[0].asInt32();
        final eventId = methodCall.values[1].asString();
        if (eventId == 'clicked' &&
            id >= 1 &&
            id <= _tray._menu.length &&
            _tray._menu[id - 1].enabled) {
          _tray._menuSelected.add(_tray._menu[id - 1].id);
        }
        return DBusMethodSuccessResponse();
      case 'EventGroup':
        final events = methodCall.values[0].asArray();
        for (final event in events) {
          final parts = event.asStruct();
          final id = parts[0].asInt32();
          if (parts[1].asString() == 'clicked' &&
              id >= 1 &&
              id <= _tray._menu.length &&
              _tray._menu[id - 1].enabled) {
            _tray._menuSelected.add(_tray._menu[id - 1].id);
          }
        }
        return DBusMethodSuccessResponse([DBusArray.int32(const [])]);
      case 'AboutToShow':
        return DBusMethodSuccessResponse([const DBusBoolean(false)]);
      case 'AboutToShowGroup':
        return DBusMethodSuccessResponse([
          DBusArray.int32(const []),
          DBusArray.int32(const []),
        ]);
      default:
        return DBusMethodErrorResponse.unknownMethod();
    }
  }

  @override
  Future<DBusMethodResponse> getProperty(String interface, String name) async {
    if (interface != _menuInterface) {
      return DBusMethodErrorResponse.unknownInterface();
    }
    final value = _properties[name];
    if (value == null) return DBusMethodErrorResponse.unknownProperty();
    return DBusGetPropertyResponse(value);
  }

  @override
  Future<DBusMethodResponse> getAllProperties(String interface) async {
    if (interface != _menuInterface) {
      return DBusMethodErrorResponse.unknownInterface();
    }
    return DBusGetAllPropertiesResponse(_properties);
  }
}
