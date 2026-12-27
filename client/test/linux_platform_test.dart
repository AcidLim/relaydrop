/// T09 Linux 平台实现测试：设置/自启/token 存储纯逻辑 +
/// 假 D-Bus 总线上的托盘、通知、portal 协议实测
/// （无桌面环境也能验证降级与注册流程）。
library;

import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform_api/platform_api.dart';
import 'package:relaydrop_client/platform/linux/linux_platform.dart';
import 'package:relaydrop_client/platform/local_files.dart';

void main() {
  group('LinuxSettingsStore', () {
    late Directory tempDir;
    setUp(() async => tempDir = await Directory.systemTemp.createTemp());
    tearDown(() async => tempDir.delete(recursive: true));

    test('默认关窗到托盘开、无自定义目录；更新后新实例读回', () async {
      final store = LinuxSettingsStore(configHome: tempDir);
      final initial = await store.load();
      expect(initial.closeToTray, isTrue);
      expect(initial.silentStart, isTrue);
      expect(initial.downloadDirectoryPath, isNull);

      await store.update(
        (c) => c.copyWith(
          downloadDirectoryPath: '/home/lin/Downloads/RelayDrop',
          closeToTray: false,
        ),
      );
      final reloaded = await LinuxSettingsStore(configHome: tempDir).load();
      expect(reloaded.downloadDirectoryPath, '/home/lin/Downloads/RelayDrop');
      expect(reloaded.closeToTray, isFalse);
    });

    test('多实例交替更新不互相覆盖开关状态', () async {
      final a = LinuxSettingsStore(configHome: tempDir);
      final b = LinuxSettingsStore(configHome: tempDir);
      await a.load();
      await b.load();
      await a.update((c) => c.copyWith(silentStart: false));
      // b 的缓存还是旧值，更新时须以磁盘为准，不能把
      // silentStart 覆盖回 true。
      await b.update((c) => c.copyWith(closeToTray: false));
      final reloaded = await LinuxSettingsStore(configHome: tempDir).load();
      expect(reloaded.silentStart, isFalse);
      expect(reloaded.closeToTray, isFalse);
    });

    test('设置文件损坏时按默认处理不崩溃', () async {
      final file = File('${tempDir.path}/relaydrop/settings.json');
      await file.parent.create(recursive: true);
      await file.writeAsString('not json{{{');
      final settings = await LinuxSettingsStore(configHome: tempDir).load();
      expect(settings.closeToTray, isTrue);
    });
  });

  group('LinuxAutostart', () {
    late Directory tempDir;
    setUp(() async => tempDir = await Directory.systemTemp.createTemp());
    tearDown(() async => tempDir.delete(recursive: true));

    test('开关写删 autostart .desktop', () async {
      final autostart = LinuxAutostart(
        configHome: tempDir,
        executablePath: '/usr/bin/relaydrop',
      );
      expect(autostart.isSupported, isTrue);
      expect(await autostart.isEnabled(), isFalse);

      await autostart.setEnabled(true);
      expect(await autostart.isEnabled(), isTrue);
      final content = await File('${tempDir.path}/autostart/relaydrop.desktop')
          .readAsString();
      expect(content, contains('Exec=/usr/bin/relaydrop --hidden'));
      expect(content, contains('Type=Application'));

      await autostart.setEnabled(false);
      expect(await autostart.isEnabled(), isFalse);
    });

    test('静默启动关时 Exec 不带 --hidden', () async {
      final store = LinuxSettingsStore(configHome: tempDir);
      await store.update((c) => c.copyWith(silentStart: false));
      final autostart = LinuxAutostart(
        configHome: tempDir,
        executablePath: '/usr/bin/relaydrop',
        settings: store,
      );
      await autostart.setEnabled(true);
      final content = await File('${tempDir.path}/autostart/relaydrop.desktop')
          .readAsString();
      expect(content, contains('Exec=/usr/bin/relaydrop\n'));
      expect(content, isNot(contains('--hidden')));
    });

    test('Hidden=true 视为已禁用；Exec 路径带空格时引用', () async {
      final file = File('${tempDir.path}/autostart/relaydrop.desktop');
      await file.parent.create(recursive: true);
      await file.writeAsString('[Desktop Entry]\nHidden=true\n');
      final autostart = LinuxAutostart(
        configHome: tempDir,
        executablePath: '/opt/my apps/relaydrop',
      );
      expect(await autostart.isEnabled(), isFalse);
      expect(
        LinuxAutostart.quoteExecArgument('/opt/my apps/relaydrop'),
        '"/opt/my apps/relaydrop"',
      );
      expect(
        LinuxAutostart.quoteExecArgument('/usr/bin/relaydrop'),
        '/usr/bin/relaydrop',
      );
    });
  });

  group('LinuxSecureStorage', () {
    test('Secret Service 可用时进钥匙串并删文件副本', () async {
      final keyring = <String, String>{};
      final fallback = _MemoryStorage({'device_token': 'old-file-token'});
      final storage = LinuxSecureStorage(
        fallback: fallback,
        runner: (args, {stdin}) async {
          final key = args.last;
          switch (args.first) {
            case 'store':
              keyring[key] = stdin!;
              return (exitCode: 0, stdout: '', stderr: '');
            case 'lookup':
              final value = keyring[key];
              return value == null
                  ? (exitCode: 1, stdout: '', stderr: '')
                  : (exitCode: 0, stdout: '$value\n', stderr: '');
            case 'clear':
              keyring.remove(key);
              return (exitCode: 0, stdout: '', stderr: '');
            default:
              return (exitCode: 2, stdout: '', stderr: 'bad args');
          }
        },
      );

      // 钥匙串里没有时读文件兜底（T07 迁移）。
      expect(await storage.read('device_token'), 'old-file-token');

      await storage.write('device_token', 'new-token');
      expect(keyring['device_token'], 'new-token');
      expect(await fallback.read('device_token'), isNull);
      expect(await storage.read('device_token'), 'new-token');
      expect(storage.backendLabel, contains('钥匙串'));

      await storage.delete('device_token');
      expect(keyring, isEmpty);
    });

    test('secret-tool 不存在时降级 0600 文件后端', () async {
      final fallback = _MemoryStorage();
      final storage = LinuxSecureStorage(
        fallback: fallback,
        runner: (args, {stdin}) async =>
            throw const ProcessException('secret-tool', []),
      );
      await storage.write('device_token', 'file-token');
      expect(await fallback.read('device_token'), 'file-token');
      expect(await storage.read('device_token'), 'file-token');
      expect(storage.backendLabel, contains('0600'));
    });

    test('RELAYDROP_SECRET_SERVICE=off 等效开关强制文件后端', () async {
      final fallback = _MemoryStorage();
      var runnerCalled = false;
      final storage = LinuxSecureStorage(
        fallback: fallback,
        secretServiceEnabled: false,
        runner: (args, {stdin}) async {
          runnerCalled = true;
          return (exitCode: 0, stdout: '', stderr: '');
        },
      );
      await storage.write('k', 'v');
      expect(runnerCalled, isFalse);
      expect(await storage.read('k'), 'v');
    });

    // env off 写新值不碰钥匙串，但留待清理标记；重新启用后
    // 首次读清掉钥匙串旧值、读文件新值，旧 token 不复活。
    test('强制文件后端写入后重新启用，旧钥匙串值不复活', () async {
      final keyring = <String, String>{'k': 'old-token'};
      final fallback = _MemoryStorage();
      var runnerCalled = false;
      Future<({int exitCode, String stdout, String stderr})> runner(
        List<String> args, {
        String? stdin,
      }) async {
        runnerCalled = true;
        final key = args.last;
        switch (args.first) {
          case 'lookup':
            final value = keyring[key];
            return value == null
                ? (exitCode: 1, stdout: '', stderr: '')
                : (exitCode: 0, stdout: '$value\n', stderr: '');
          case 'clear':
            keyring.remove(key);
            return (exitCode: 0, stdout: '', stderr: '');
          default:
            return (exitCode: 2, stdout: '', stderr: 'bad args');
        }
      }

      final forced = LinuxSecureStorage(
        fallback: fallback,
        secretServiceEnabled: false,
        runner: runner,
      );
      await forced.write('k', 'new-token');
      expect(runnerCalled, isFalse);
      expect(await forced.read('k'), 'new-token');
      expect(runnerCalled, isFalse);

      final restarted = LinuxSecureStorage(
        fallback: fallback,
        runner: runner,
      );
      expect(await restarted.read('k'), 'new-token');
      expect(keyring, isEmpty);
    });

    // #19 回归：本进程已判定 Secret Service 不可用后，
    // delete 仍须强制尝试清理钥匙串，不能跳过。
    test('delete 强制清理钥匙串，不因已判定不可用而跳过', () async {
      final keyring = <String, String>{'device_token': 'old-token'};
      var available = false;
      final fallback = _MemoryStorage();
      final storage = LinuxSecureStorage(
        fallback: fallback,
        runner: (args, {stdin}) async {
          if (!available) {
            return (exitCode: 1, stdout: '', stderr: 'no provider');
          }
          final key = args.last;
          switch (args.first) {
            case 'store':
              keyring[key] = stdin!;
              return (exitCode: 0, stdout: '', stderr: '');
            case 'lookup':
              final value = keyring[key];
              return value == null
                  ? (exitCode: 1, stdout: '', stderr: '')
                  : (exitCode: 0, stdout: '$value\n', stderr: '');
            case 'clear':
              keyring.remove(key);
              return (exitCode: 0, stdout: '', stderr: '');
            default:
              return (exitCode: 2, stdout: '', stderr: 'bad args');
          }
        },
      );

      // 不可用期间降级写文件，本进程判定不可用。
      await storage.write('device_token', 'file-token');
      expect(storage.backendLabel, contains('0600'));

      // 钥匙串恢复后同一进程内 delete：必须真清钥匙串。
      available = true;
      await storage.delete('device_token');
      expect(keyring, isEmpty);
      expect(await fallback.read('device_token'), isNull);
      expect(await storage.read('device_token'), isNull);
    });

    // #19 回归：删除时钥匙串不可用不报错、不残留读回；
    // 恢复后（新进程）旧 token 被清理，不复活。
    test('删除时不可用留待清理标记，恢复后旧 token 不复活', () async {
      final keyring = <String, String>{'device_token': 'old-token'};
      var available = false;
      final fallback = _MemoryStorage({'device_token': 'file-token'});
      SecretToolRunner runner() => (args, {stdin}) async {
            if (!available) {
              return (exitCode: 1, stdout: '', stderr: 'no provider');
            }
            final key = args.last;
            switch (args.first) {
              case 'lookup':
                final value = keyring[key];
                return value == null
                    ? (exitCode: 1, stdout: '', stderr: '')
                    : (exitCode: 0, stdout: '$value\n', stderr: '');
              case 'clear':
                keyring.remove(key);
                return (exitCode: 0, stdout: '', stderr: '');
              default:
                return (exitCode: 2, stdout: '', stderr: 'bad args');
            }
          };

      final storage = LinuxSecureStorage(fallback: fallback, runner: runner());
      // 不可用时删除不抛错，文件副本已删，旧值读不回来。
      await storage.delete('device_token');
      expect(await fallback.read('device_token'), isNull);
      expect(await storage.read('device_token'), isNull);
      expect(keyring['device_token'], 'old-token'); // 尚清不掉

      // 钥匙串恢复 + 新进程实例：首次读先清理旧值，不复活。
      available = true;
      final restarted =
          LinuxSecureStorage(fallback: fallback, runner: runner());
      expect(await restarted.read('device_token'), isNull);
      expect(keyring, isEmpty);
      // 标记已清，后续正常读写不受影响。
      expect(fallback.values, isEmpty);
    });

    // #19：强制文件后端（env off）时 delete 仍清钥匙串旧值。
    test('强制文件后端时 delete 仍清理钥匙串', () async {
      final keyring = <String, String>{'k': 'old-token'};
      final fallback = _MemoryStorage({'k': 'v'});
      final storage = LinuxSecureStorage(
        fallback: fallback,
        secretServiceEnabled: false,
        runner: (args, {stdin}) async {
          if (args.first == 'clear') keyring.remove(args.last);
          return (exitCode: 0, stdout: '', stderr: '');
        },
      );
      await storage.delete('k');
      expect(keyring, isEmpty);
      expect(await fallback.read('k'), isNull);
    });
  });

  test('fileUriToPath 解码百分号、拒绝非 file URI', () {
    expect(
      LinuxPortalFilePicker.fileUriToPath('file:///home/lin/a%20b.txt'),
      '/home/lin/a b.txt',
    );
    expect(
      LinuxPortalFilePicker.fileUriToPath('https://example.com/x'),
      isNull,
    );
  });

  group('假 D-Bus 总线', () {
    late DBusServer server;
    late DBusAddress address;
    final clients = <DBusClient>[];

    DBusClient newClient() {
      final client = DBusClient(address);
      clients.add(client);
      return client;
    }

    setUp(() async {
      server = DBusServer();
      address = await server.listenAddress(
        DBusAddress.unix(dir: Directory.systemTemp),
      );
    });

    tearDown(() async {
      for (final client in clients) {
        await client.close();
      }
      clients.clear();
      await server.close();
    });

    test('无 watcher 时托盘降级：isSupported=false 且 show 不抛错', () async {
      final tray = LinuxTray(bus: LinuxDBus(newClient()));
      await tray.show(tooltip: 'RelayDrop');
      expect(tray.isSupported, isFalse);
      await tray.dispose();
    });

    test('有 watcher 时托盘注册、菜单与点击事件通', () async {
      // 假 watcher。
      final watcherClient = newClient();
      final watcher = _FakeWatcher();
      await watcherClient.registerObject(watcher);
      await watcherClient.requestName('org.kde.StatusNotifierWatcher');

      final tray = LinuxTray(bus: LinuxDBus(newClient()));
      final menuClicks = <String>[];
      final iconClicks = <void>[];
      tray.onMenuItemSelected.listen(menuClicks.add);
      tray.onClicked.listen(iconClicks.add);

      await tray.show(
        tooltip: 'RelayDrop · 2 个文件待接收',
        menu: const [
          TrayMenuItem(id: 'open', label: '打开 RelayDrop'),
          TrayMenuItem(id: 'inbox', label: '收件箱（2 待接收）'),
          TrayMenuItem(id: 'separator', label: '-'),
          TrayMenuItem(id: 'quit', label: '退出'),
        ],
      );
      expect(tray.isSupported, isTrue);
      expect(watcher.registeredServices, hasLength(1));
      final service = watcher.registeredServices.single;
      expect(service, startsWith('org.kde.StatusNotifierItem-'));

      // host 侧读属性、拉菜单、点菜单项、点图标。
      final host = newClient();
      final item = DBusRemoteObject(
        host,
        name: service,
        path: DBusObjectPath('/StatusNotifierItem'),
      );
      final properties = await item.getAllProperties(
        'org.kde.StatusNotifierItem',
      );
      expect(properties['Id']!.asString(), 'relaydrop');
      expect(properties['Title']!.asString(), contains('2 个文件'));
      expect(properties['Menu']!.asObjectPath().value, '/MenuBar');

      final menu = DBusRemoteObject(
        host,
        name: service,
        path: DBusObjectPath('/MenuBar'),
      );
      final layout = await menu.callMethod(
        'com.canonical.dbusmenu',
        'GetLayout',
        [const DBusInt32(0), const DBusInt32(-1), DBusArray.string(const [])],
        replySignature: DBusSignature('u(ia{sv}av)'),
      );
      final root = layout.returnValues[1].asStruct();
      final children = root[2].asArray();
      expect(children, hasLength(4));
      final inboxNode = children[1].asVariant().asStruct();
      expect(
        inboxNode[1].asStringVariantDict()['label']!.asString(),
        contains('收件箱'),
      );

      await menu.callMethod('com.canonical.dbusmenu', 'Event', [
        const DBusInt32(2),
        const DBusString('clicked'),
        DBusVariant(const DBusString('')),
        const DBusUint32(0),
      ]);
      await item.callMethod('org.kde.StatusNotifierItem', 'Activate', [
        const DBusInt32(0),
        const DBusInt32(0),
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(menuClicks, ['inbox']);
      expect(iconClicks, hasLength(1));

      await tray.dispose();
    });

    test('通知：发送带 default 动作、点击回传 payload', () async {
      final serviceClient = newClient();
      final notifications = _FakeNotifications();
      await serviceClient.registerObject(notifications);
      await serviceClient.requestName('org.freedesktop.Notifications');

      final notifier = LinuxNotifier(bus: LinuxDBus(newClient()));
      expect(await notifier.probe(), isTrue);
      final taps = <String>[];
      notifier.onTap.listen(taps.add);

      await notifier.show(
        const NotificationRequest(
          id: 'inbox-pending',
          title: '有新文件待接收',
          body: '收件箱里有 1 个文件等待接收',
          payload: 'inbox',
        ),
      );
      expect(notifications.lastNotify, isNotNull);
      final args = notifications.lastNotify!;
      expect(args[0].asString(), 'RelayDrop');
      expect(args[3].asString(), '有新文件待接收');
      expect(args[5].asStringArray(), contains('default'));

      await notifications.emitSignal(
        'org.freedesktop.Notifications',
        'ActionInvoked',
        [const DBusUint32(42), const DBusString('default')],
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(taps, ['inbox']);
      await notifier.dispose();
    });

    test('无通知服务时降级不抛错', () async {
      final notifier = LinuxNotifier(bus: LinuxDBus(newClient()));
      expect(await notifier.probe(), isFalse);
      await notifier.show(
        const NotificationRequest(id: 'x', title: 't', body: 'b'),
      );
      await notifier.dispose();
    });

    test('portal 选文件：Response 的 URI 转成本地文件源', () async {
      final tempFile = File(
        '${Directory.systemTemp.path}/relaydrop-portal-test.txt',
      );
      await tempFile.writeAsString('hello');
      addTearDown(() async {
        if (await tempFile.exists()) await tempFile.delete();
      });

      final portalClient = newClient();
      final portal = _FakePortal(
        busClient: portalClient,
        uris: ['file://${tempFile.path}'],
      );
      await portalClient.registerObject(portal);
      await portalClient.requestName('org.freedesktop.portal.Desktop');

      final picker = LinuxPortalFilePicker(
        fallback: _UnusedPicker(),
        bus: LinuxDBus(newClient()),
      );
      final picked = await picker.pickFiles();
      expect(picked, hasLength(1));
      expect(picked.single.name, 'relaydrop-portal-test.txt');
      expect(picked.single.size, 5);
      // LocalFileSource 同时满足发送流程的接口形状。
      expect(picked.single, isA<LocalFileSource>());
    });

    test('portal 不可用时降级到 fallback 选择器', () async {
      var fallbackUsed = false;
      final picker = LinuxPortalFilePicker(
        fallback: _CallbackPicker(() async {
          fallbackUsed = true;
          return const [];
        }),
        bus: LinuxDBus(newClient()),
      );
      expect(await picker.pickFiles(), isEmpty);
      expect(fallbackUsed, isTrue);
    });

    test('watcher 晚出现时托盘补注册并通知，watcher 消失时通知注销', () async {
      final tray = LinuxTray(bus: LinuxDBus(newClient()));
      final changes = <bool>[];
      tray.onRegisteredChanged.listen(changes.add);

      // 启动时无 watcher（桌面壳还没起来）：不注册、不报错。
      await tray.show(tooltip: 'RelayDrop');
      expect(tray.isSupported, isFalse);
      expect(tray.isRegistered, isFalse);

      // watcher 之后出现：自动补注册并发出通知。
      final watcherClient = newClient();
      await watcherClient.registerObject(_FakeWatcher());
      await watcherClient.requestName('org.kde.StatusNotifierWatcher');
      await _waitFor(() => tray.isRegistered);
      expect(changes, [true]);

      // watcher 消失（桌面壳重启）：通知注销，上层可关掉关窗拦截。
      await watcherClient.releaseName('org.kde.StatusNotifierWatcher');
      await _waitFor(() => !tray.isRegistered);
      expect(changes, [true, false]);

      await tray.dispose();
    });

    test('集成层：托盘晚注册/消失时重新应用关窗到托盘策略', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final closeToTrayCalls = <bool>[];
      const channel = MethodChannel('relaydrop/linux');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'setCloseToTray') {
          closeToTrayCalls.add(call.arguments as bool);
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final tempDir = await Directory.systemTemp.createTemp();
      addTearDown(() => tempDir.delete(recursive: true));
      final bus = LinuxDBus(newClient());
      final integration = LinuxDesktopIntegration(
        tray: LinuxTray(bus: bus),
        notifier: LinuxNotifier(bus: bus),
        window: LinuxWindowController(channel: channel),
        settings: LinuxSettingsStore(configHome: tempDir),
        onOpenHome: () {},
        onOpenInbox: () {},
        onOpenSent: () {},
        onFilesDropped: (_) {},
      );

      // 无托盘启动：关窗不拦截（降级为直接退出）。
      await integration.start();
      await _waitFor(() => closeToTrayCalls.isNotEmpty);
      expect(closeToTrayCalls.last, isFalse);

      // 托盘之后注册成功：策略必须重新应用为拦截关窗，
      // 否则关窗直接退出、托盘随之消失（真机 bug）。
      final watcherClient = newClient();
      await watcherClient.registerObject(_FakeWatcher());
      await watcherClient.requestName('org.kde.StatusNotifierWatcher');
      await _waitFor(
        () => closeToTrayCalls.isNotEmpty && closeToTrayCalls.last,
      );
      expect(closeToTrayCalls.last, isTrue);

      // 托盘消失：策略关掉，关窗恢复直接退出，不藏窗口。
      await watcherClient.releaseName('org.kde.StatusNotifierWatcher');
      await _waitFor(
        () => closeToTrayCalls.isNotEmpty && !closeToTrayCalls.last,
      );
      expect(closeToTrayCalls.last, isFalse);

      await integration.dispose();
    });
  });
}

/// 轮询等待条件成立（D-Bus 信号异步到达），超时抛错让测试失败。
Future<void> _waitFor(bool Function() condition) async {
  for (var i = 0; i < 100; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  throw StateError('等待条件超时');
}

final class _MemoryStorage implements SecureStorage {
  _MemoryStorage([Map<String, String>? initial]) : values = {...?initial};

  final Map<String, String> values;

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

final class _UnusedPicker implements FilePicker {
  @override
  Future<List<FileSource>> pickFiles({bool allowMultiple = true}) {
    throw StateError('不应降级到 fallback');
  }
}

final class _CallbackPicker implements FilePicker {
  _CallbackPicker(this._callback);

  final Future<List<FileSource>> Function() _callback;

  @override
  Future<List<FileSource>> pickFiles({bool allowMultiple = true}) =>
      _callback();
}

final class _FakeWatcher extends DBusObject {
  _FakeWatcher() : super(DBusObjectPath('/StatusNotifierWatcher'));

  final List<String> registeredServices = [];

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall methodCall) async {
    if (methodCall.name == 'RegisterStatusNotifierItem') {
      registeredServices.add(methodCall.values[0].asString());
      return DBusMethodSuccessResponse();
    }
    return DBusMethodErrorResponse.unknownMethod();
  }
}

final class _FakeNotifications extends DBusObject {
  _FakeNotifications()
      : super(DBusObjectPath('/org/freedesktop/Notifications'));

  List<DBusValue>? lastNotify;

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall methodCall) async {
    switch (methodCall.name) {
      case 'GetCapabilities':
        return DBusMethodSuccessResponse([
          DBusArray.string(const ['actions', 'body']),
        ]);
      case 'Notify':
        lastNotify = methodCall.values;
        return DBusMethodSuccessResponse([const DBusUint32(42)]);
      case 'CloseNotification':
        return DBusMethodSuccessResponse();
      default:
        return DBusMethodErrorResponse.unknownMethod();
    }
  }
}

final class _FakePortal extends DBusObject {
  _FakePortal({required this.busClient, required this.uris})
      : super(DBusObjectPath('/org/freedesktop/portal/desktop'));

  final DBusClient busClient;
  final List<String> uris;

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall methodCall) async {
    if (methodCall.name != 'OpenFile') {
      return DBusMethodErrorResponse.unknownMethod();
    }
    final options = methodCall.values[2].asStringVariantDict();
    final token = options['handle_token']!.asString();
    final sender = methodCall.sender!.substring(1).replaceAll('.', '_');
    final requestPath =
        '/org/freedesktop/portal/desktop/request/$sender/$token';
    // 模拟用户选完文件：异步发 Response 信号。
    scheduleMicrotask(() async {
      await busClient.emitSignal(
        path: DBusObjectPath(requestPath),
        interface: 'org.freedesktop.portal.Request',
        name: 'Response',
        values: [
          const DBusUint32(0),
          DBusDict.stringVariant({'uris': DBusArray.string(uris)}),
        ],
      );
    });
    return DBusMethodSuccessResponse([DBusObjectPath(requestPath)]);
  }
}
