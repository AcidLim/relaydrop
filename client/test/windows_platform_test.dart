/// Windows 平台实现测试：mock runner 通道（relaydrop/windows）
/// 验证 Dart 侧契约。原生 C++ 侧只能靠 GitHub Actions 的
/// windows runner 编译验证，真机行为待 Windows 实机测试。
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform_api/platform_api.dart';
import 'package:relaydrop_client/app/fake_platform.dart';
import 'package:relaydrop_client/platform/windows/windows_platform.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channelName = 'relaydrop/windows';
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> calls;
  late Map<String, Object? Function(MethodCall call)> handlers;

  WindowsChannel makeChannel() =>
      WindowsChannel(channel: const MethodChannel(channelName), enabled: true);

  setUp(() {
    calls = [];
    handlers = {};
    messenger.setMockMethodCallHandler(const MethodChannel(channelName), (
      call,
    ) async {
      calls.add(call);
      final handler = handlers[call.method];
      if (handler != null) return handler(call);
      return true;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(const MethodChannel(channelName), null);
  });

  group('WindowsTray', () {
    test('show 成功后 isRegistered/isSupported 为真，菜单参数透传', () async {
      final tray = WindowsTray(makeChannel());
      expect(tray.isSupported, isFalse);
      await tray.show(
        tooltip: 'RelayDrop',
        menu: const [TrayMenuItem(id: 'open', label: '打开 RelayDrop')],
      );
      expect(tray.isRegistered, isTrue);
      expect(tray.isSupported, isTrue);
      final call = calls.single;
      expect(call.method, 'trayShow');
      final args = call.arguments as Map;
      expect(args['tooltip'], 'RelayDrop');
      expect((args['menu'] as List).single['id'], 'open');
    });

    test('show 失败（runner 返回 false）时降级为不支持', () async {
      handlers['trayShow'] = (_) => false;
      final tray = WindowsTray(makeChannel());
      await tray.show(tooltip: 'RelayDrop');
      expect(tray.isRegistered, isFalse);
      expect(tray.isSupported, isFalse);
    });
  });

  group('WindowsNotifier / WindowsAutostart', () {
    test('notify 透传 title/body/payload', () async {
      final notifier = WindowsNotifier(makeChannel());
      expect(notifier.isSupported, isTrue);
      expect(await notifier.requestPermission(), isTrue);
      await notifier.show(
        const NotificationRequest(
          id: 'inbox-pending',
          title: '有新文件待接收',
          body: '收件箱里有 1 个文件等待接收',
          payload: 'inbox',
        ),
      );
      final args = calls.single.arguments as Map;
      expect(args['title'], '有新文件待接收');
      expect(args['payload'], 'inbox');
    });

    test('autostart 读写走通道', () async {
      handlers['autostartIsEnabled'] = (_) => true;
      final autostart = WindowsAutostart(makeChannel());
      expect(await autostart.isEnabled(), isTrue);
      await autostart.setEnabled(false);
      expect(calls.last.method, 'autostartSetEnabled');
      expect(calls.last.arguments, {'enabled': false, 'silent': true});
    });
  });

  group('WindowsSecureStorage', () {
    test('凭据管理器可用时读写走通道并清文件副本', () async {
      final vault = <String, String>{};
      handlers['secureWrite'] = (call) {
        final args = call.arguments as Map;
        vault[args['key'] as String] = args['value'] as String;
        return true;
      };
      handlers['secureRead'] = (call) => vault[call.arguments as String];
      handlers['secureDelete'] = (call) {
        vault.remove(call.arguments as String);
        return true;
      };
      final fallback = InMemorySecureStorage({'device_token': 'old'});
      final storage = WindowsSecureStorage(
        channel: makeChannel(),
        fallback: fallback,
      );

      await storage.write('device_token', 'secret');
      expect(await storage.read('device_token'), 'secret');
      expect(fallback.values, isEmpty);
      expect(storage.backendLabel, contains('凭据管理器'));

      await storage.delete('device_token');
      expect(await storage.read('device_token'), isNull);
    });

    test('凭据管理器报错时降级文件后端', () async {
      handlers['secureWrite'] = (_) =>
          throw PlatformException(code: 'secure_write_failed');
      handlers['secureRead'] = (_) =>
          throw PlatformException(code: 'secure_read_failed');
      handlers['secureDelete'] = (_) => true;
      final fallback = InMemorySecureStorage();
      final storage = WindowsSecureStorage(
        channel: makeChannel(),
        fallback: fallback,
      );

      await storage.write('device_token', 'secret');
      expect(fallback.values['device_token'], 'secret');
      expect(storage.backendLabel, contains('本地文件'));
      expect(await storage.read('device_token'), 'secret');
    });
  });

  group('WindowsFilePicker', () {
    test('系统对话框返回路径时构造 FileSource，取消返回空', () async {
      final tempDir = await Directory.systemTemp.createTemp('rd_win_test');
      addTearDown(() => tempDir.delete(recursive: true));
      final file = File('${tempDir.path}/hello.txt');
      await file.writeAsString('hello');

      handlers['pickFiles'] = (_) => [file.path];
      final picker = WindowsFilePicker(
        channel: makeChannel(),
        fallback: _EmptyPicker(),
      );
      final picked = await picker.pickFiles();
      expect(picked.single.name, 'hello.txt');
      expect(picked.single.size, 5);

      handlers['pickFiles'] = (_) => <String>[];
      expect(await picker.pickFiles(), isEmpty);
    });

    test('对话框不可用时降级 fallback', () async {
      handlers['pickFiles'] = (_) =>
          throw PlatformException(code: 'pick_failed');
      final picker = WindowsFilePicker(
        channel: makeChannel(),
        fallback: _EmptyPicker(),
      );
      expect(await picker.pickFiles(), isEmpty);
    });
  });

  group('WindowsSettingsStore', () {
    test('设置落盘后可重读，Windows 路径校验生效', () async {
      final tempDir = await Directory.systemTemp.createTemp('rd_win_settings');
      addTearDown(() => tempDir.delete(recursive: true));
      final store = WindowsSettingsStore(appDataHome: tempDir);
      await store.update(
        (c) => c.copyWith(
          downloadDirectoryPath: r'D:\Downloads\RelayDrop',
          closeToTray: false,
        ),
      );
      final reloaded = await WindowsSettingsStore(appDataHome: tempDir).load();
      expect(reloaded.downloadDirectoryPath, r'D:\Downloads\RelayDrop');
      expect(reloaded.closeToTray, isFalse);
    });

    test('多实例交替更新不互相覆盖开关状态', () async {
      final tempDir = await Directory.systemTemp.createTemp('rd_win_settings2');
      addTearDown(() => tempDir.delete(recursive: true));
      final a = WindowsSettingsStore(appDataHome: tempDir);
      final b = WindowsSettingsStore(appDataHome: tempDir);
      await a.load();
      await b.load();
      await a.update((c) => c.copyWith(silentStart: false));
      await b.update((c) => c.copyWith(closeToTray: false));
      final reloaded = await WindowsSettingsStore(appDataHome: tempDir).load();
      expect(reloaded.silentStart, isFalse);
      expect(reloaded.closeToTray, isFalse);
    });

    test('fromJson 拒绝非 Windows 绝对路径', () {
      final settings = WindowsDesktopSettings.fromJson({
        'download_directory': '/home/lin/Downloads',
        'close_to_tray': true,
      });
      expect(settings.downloadDirectoryPath, isNull);
      expect(isWindowsAbsolutePath(r'C:\Users\lin'), isTrue);
      expect(isWindowsAbsolutePath(r'\\nas\share'), isTrue);
      expect(isWindowsAbsolutePath('relative/path'), isFalse);
    });
  });

  group('WindowsDesktopIntegration', () {
    test('start 注册托盘并应用关窗策略，待接收数更新菜单', () async {
      final tempDir = await Directory.systemTemp.createTemp('rd_win_int');
      addTearDown(() => tempDir.delete(recursive: true));
      final channel = makeChannel();
      final integration = WindowsDesktopIntegration(
        tray: WindowsTray(channel),
        notifier: WindowsNotifier(channel),
        window: WindowsWindowController(channel),
        settings: WindowsSettingsStore(appDataHome: tempDir),
        onOpenHome: () {},
        onOpenInbox: () {},
        onOpenSent: () {},
        onFilesDropped: (_) {},
      );
      await integration.start();
      expect(await integration.trayReady, isTrue);
      // 默认 closeToTray=true 且托盘已注册 → 拦截关窗。
      final policy = calls.lastWhere((c) => c.method == 'setCloseToTray');
      expect(policy.arguments, isTrue);

      await integration.updatePendingCount(2);
      final menuCall = calls.lastWhere((c) => c.method == 'traySetMenu');
      final menu = menuCall.arguments as List;
      expect(menu[1]['label'], contains('2 待接收'));

      await integration.notifyNewFiles(2);
      expect(calls.last.method, 'notify');
      await integration.dispose();
    });
  });
}

final class _EmptyPicker implements FilePicker {
  @override
  Future<List<FileSource>> pickFiles({bool allowMultiple = true}) async =>
      const [];
}
