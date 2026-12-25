/// Android 平台实现测试（T08）：mock MethodChannel 验证 Dart 侧
/// 通道契约、安全存储迁移、通知/保活引用计数、分享缓冲、
/// 下载发布与集成 glue。Kotlin 侧未经 Gradle 编译（不打包约束），
/// 通道名/方法名/参数与 MainActivity.kt 逐项对照见 HANDOFF-T08.md。
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform_api/platform_api.dart';
import 'package:relaydrop_client/app/fake_platform.dart';
import 'package:relaydrop_client/platform/android/android_platform.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(AndroidPlatform.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> calls;
  late Map<String, Object? Function(MethodCall)> handlers;
  late AndroidPlatform platform;

  setUp(() {
    calls = [];
    handlers = {};
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      final handler = handlers[call.method];
      if (handler != null) return handler(call);
      return null;
    });
    platform = AndroidPlatform(channel: channel);
  });

  tearDown(() async {
    await platform.dispose();
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<void> simulateNativeCall(String method, Object? arguments) async {
    await messenger.handlePlatformMessage(
      AndroidPlatform.channelName,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall(method, arguments),
      ),
      (_) {},
    );
    // 让 broadcast stream 的事件派发完成。
    await Future<void>.delayed(Duration.zero);
  }

  List<MethodCall> callsNamed(String method) =>
      calls.where((c) => c.method == method).toList();

  group('纯函数', () {
    test('parseSharePayload 解析文件与文本，坏形状返回空', () {
      final payload = parseSharePayload({
        'files': [
          {'path': '/data/incoming/a/报告.pdf', 'name': '报告.pdf', 'size': 12},
          {'path': '', 'name': 'bad', 'size': 1},
          'junk',
        ],
        'text': 'hi',
      });
      expect(payload.files, hasLength(1));
      expect(payload.files.single.name, '报告.pdf');
      expect(payload.files.single.size, 12);
      expect(payload.text, 'hi');
      expect(parseSharePayload(null).isEmpty, isTrue);
      expect(parseSharePayload('junk').isEmpty, isTrue);
    });

    test('通知 payload 路由与进度百分比收敛', () {
      expect(navIndexForNotificationPayload('inbox'), 2);
      expect(navIndexForNotificationPayload('send'), 1);
      expect(navIndexForNotificationPayload('sent'), 3);
      expect(navIndexForNotificationPayload('unknown'), 0);
      expect(navIndexForNotificationPayload(null), 0);
      expect(notificationProgressPercent(null), -1);
      expect(notificationProgressPercent(0.456), 46);
      expect(notificationProgressPercent(1.5), 100);
      expect(notificationProgressPercent(-0.2), 0);
    });

    test('电池引导决策与 incoming 路径识别', () {
      expect(
        shouldShowBatteryGuidance(
          isIgnoringBatteryOptimizations: false,
          alreadyShown: false,
        ),
        isTrue,
      );
      expect(
        shouldShowBatteryGuidance(
          isIgnoringBatteryOptimizations: true,
          alreadyShown: false,
        ),
        isFalse,
      );
      expect(
        shouldShowBatteryGuidance(
          isIgnoringBatteryOptimizations: false,
          alreadyShown: true,
        ),
        isFalse,
      );
      expect(
        isIncomingCachePath('/data/files/relaydrop_incoming/u1/a.pdf'),
        isTrue,
      );
      expect(isIncomingCachePath('/storage/Download/a.pdf'), isFalse);
    });
  });

  group('AndroidSecureStorage', () {
    test('读写删走通道，参数正确', () async {
      final store = <String, String>{};
      handlers['secureRead'] = (call) => store[call.arguments['key']];
      handlers['secureWrite'] = (call) {
        store[call.arguments['key'] as String] =
            call.arguments['value'] as String;
        return null;
      };
      handlers['secureDelete'] = (call) {
        store.remove(call.arguments['key']);
        return null;
      };
      final storage = AndroidSecureStorage(platform);
      await storage.write('device_token', 'tok-1');
      expect(await storage.read('device_token'), 'tok-1');
      await storage.delete('device_token');
      expect(await storage.read('device_token'), isNull);
    });

    test('旧文件版凭证首次读取迁移进 Keystore 并删旧条目', () async {
      final legacy = InMemorySecureStorage();
      await legacy.write('device_token', 'old-tok');
      final native = <String, String>{};
      handlers['secureRead'] = (call) => native[call.arguments['key']];
      handlers['secureWrite'] = (call) {
        native[call.arguments['key'] as String] =
            call.arguments['value'] as String;
        return null;
      };
      final storage = AndroidSecureStorage(platform, legacyFallback: legacy);
      expect(await storage.read('device_token'), 'old-tok');
      expect(native['device_token'], 'old-tok');
      expect(await legacy.read('device_token'), isNull);
      // 第二次读走 native，不再碰 legacy。
      expect(await storage.read('device_token'), 'old-tok');
    });
  });

  group('AndroidNotifier / BackgroundKeeper', () {
    test('通知 show/cancel/权限与点击回传', () async {
      handlers['requestNotificationPermission'] = (_) => true;
      final notifier = AndroidNotifier(platform);
      expect(notifier.isSupported, isTrue);
      expect(await notifier.requestPermission(), isTrue);
      await notifier.show(
        const NotificationRequest(
          id: 'inbox-pending',
          title: '有新文件待接收',
          body: '1 个文件',
          payload: 'inbox',
        ),
      );
      await notifier.cancel('inbox-pending');
      final show = callsNamed('showNotification').single;
      expect(show.arguments['id'], 'inbox-pending');
      expect(show.arguments['payload'], 'inbox');
      expect(callsNamed('cancelNotification'), hasLength(1));

      final taps = <String>[];
      final sub = notifier.onTap.listen(taps.add);
      await simulateNativeCall('onNotificationTap', {'payload': 'inbox'});
      expect(taps, ['inbox']);
      await sub.cancel();
    });

    test('保活引用计数：并发只停一次，进度去重', () async {
      final keeper = AndroidBackgroundKeeper(platform);
      final lease1 = await keeper.acquireForTask(
        taskId: 'upload-1',
        reason: '正在发送',
        payload: 'send',
      );
      final lease2 = await keeper.acquireForTask(
        taskId: 'download-2',
        reason: '正在接收',
        payload: 'inbox',
      );
      expect(callsNamed('startTransferService'), hasLength(2));

      // 非当前任务的进度不更新通知；同百分比不重复发。
      await lease1.update(title: 't', body: 'b', percent: 10);
      await lease2.update(title: 't', body: 'b', percent: 20);
      await lease2.update(title: 't', body: 'b', percent: 20);
      await lease2.update(title: 't', body: 'b', percent: 30);
      expect(callsNamed('updateTransferService'), hasLength(2));

      await lease1.release();
      expect(callsNamed('stopTransferService'), isEmpty);
      await lease2.release();
      await lease2.release(); // 重复 release 无操作
      expect(callsNamed('stopTransferService'), hasLength(1));
    });
  });

  group('文件入口', () {
    test('SAF 选择解析为本地文件源，取消返回空', () async {
      handlers['pickFiles'] = (_) => [
        {
          'path': '/data/relaydrop_incoming/u/IMG.jpg',
          'name': 'IMG.jpg',
          'size': 99,
          'mime': 'image/jpeg',
        },
      ];
      final picker = AndroidFilePicker(platform);
      final picked = await picker.pickFiles();
      expect(picked.single.name, 'IMG.jpg');
      expect(picked.single.size, 99);

      handlers['pickFiles'] = (_) => <Object?>[];
      expect(await picker.pickFiles(), isEmpty);
    });

    test('运行中分享在订阅前缓冲，订阅后补发', () async {
      final shareIntent = AndroidShareIntent(platform);
      await simulateNativeCall('onShare', {
        'files': [
          {
            'path': '/data/relaydrop_incoming/u/a.txt',
            'name': 'a.txt',
            'size': 3,
          },
        ],
        'text': null,
      });
      final payload = await shareIntent.incoming.first;
      expect(payload.files.single.name, 'a.txt');
    });

    test('冷启动分享 initialPayload 只消费一次语义（通道返回 null）', () async {
      handlers['initialShare'] = (_) => {
        'files': [
          {
            'path': '/data/relaydrop_incoming/u/b.txt',
            'name': 'b.txt',
            'size': 1,
          },
        ],
        'text': null,
      };
      final shareIntent = AndroidShareIntent(platform);
      expect((await shareIntent.initialPayload())?.files.single.name, 'b.txt');
      handlers['initialShare'] = (_) => null;
      expect(await shareIntent.initialPayload(), isNull);
    });
  });

  group('AndroidDownloadSink', () {
    late Directory tempDir;
    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('relaydrop-android-');
    });
    tearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    test('流式写入后 complete 发布并清理暂存，重名用发布名', () async {
      String? publishedPath;
      handlers['publishDownload'] = (call) {
        publishedPath = call.arguments['path'] as String;
        // 发布时暂存文件内容应已完整落盘。
        expect(File(publishedPath!).readAsBytesSync(), [1, 2, 3, 4]);
        return {'name': '报告 (1).pdf', 'locationLabel': '下载/RelayDrop'};
      };
      final sink = AndroidDownloadSink(
        publisher: AndroidDownloadPublisher(platform),
        stagingDirectory: () async => tempDir,
      );
      final target = await sink.open(name: '报告.pdf', size: 4);
      await target.write([1, 2]);
      await target.write([3, 4]);
      await target.complete();
      expect(target.name, '报告 (1).pdf');
      expect(target.locationLabel, '下载/RelayDrop');
      expect(await File(publishedPath!).exists(), isFalse);
    });

    test('abort 清理暂存不发布', () async {
      final sink = AndroidDownloadSink(
        publisher: AndroidDownloadPublisher(platform),
        stagingDirectory: () async => tempDir,
      );
      final target = await sink.open(name: 'x.bin', size: 2);
      await target.write([9, 9]);
      await target.abort();
      expect(callsNamed('publishDownload'), isEmpty);
      expect(await tempDir.list().toList(), isEmpty);
    });
  });

  group('AndroidIntegration', () {
    test('start 订阅后 ready 并消费冷启动分享与通知点击', () async {
      handlers['initialShare'] = (_) => {
        'files': [
          {
            'path': '/data/relaydrop_incoming/u/c.txt',
            'name': 'c.txt',
            'size': 1,
          },
        ],
        'text': null,
      };
      handlers['initialNotificationPayload'] = (_) => 'inbox';
      final shares = <SharePayload>[];
      final taps = <String>[];
      final cancels = <String>[];
      final integration = AndroidIntegration(
        platform: platform,
        shareIntent: AndroidShareIntent(platform),
        notifier: AndroidNotifier(platform),
        onShare: shares.add,
        onNotificationTap: taps.add,
        onTransferCancel: cancels.add,
      );
      await integration.start();
      expect(callsNamed('ready'), hasLength(1));
      expect(shares.single.files.single.name, 'c.txt');
      expect(taps, ['inbox']);
      expect(callsNamed('cleanupIncoming'), hasLength(1));

      await simulateNativeCall('onTransferCancel', {'taskId': 'upload-1'});
      expect(cancels, ['upload-1']);
      await integration.dispose();
    });

    test('电池优化查询与申请走通道', () async {
      handlers['isIgnoringBatteryOptimizations'] = (_) => false;
      handlers['requestIgnoreBatteryOptimizations'] = (_) => true;
      final integration = AndroidIntegration(
        platform: platform,
        shareIntent: AndroidShareIntent(platform),
        notifier: AndroidNotifier(platform),
        onShare: (_) {},
        onNotificationTap: (_) {},
        onTransferCancel: (_) {},
      );
      expect(await integration.isIgnoringBatteryOptimizations(), isFalse);
      expect(await integration.requestIgnoreBatteryOptimizations(), isTrue);
    });
  });
}
