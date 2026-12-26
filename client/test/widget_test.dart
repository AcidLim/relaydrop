/// Widget 测试：假服务端 + 内存存储注入，覆盖未绑定→绑定、
/// 设备列表、发送、收件箱接收/拒收、明文 HTTP 警告、离线横幅。
library;

import 'dart:io';

import 'package:core_domain/core_domain.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:relaydrop_client/app/app.dart';
import 'package:relaydrop_client/app/appearance_settings.dart';
import 'package:relaydrop_client/app/fake_platform.dart';
import 'package:relaydrop_client/app/providers.dart';
import 'package:relaydrop_client/data/relaydrop_service.dart';
import 'package:relaydrop_client/platform/default_platform.dart';
import 'package:relaydrop_client/platform/transfer_runner.dart';

import 'fake_backend.dart';

void main() {
  late FakeRelayDropBackend backend;
  late InMemorySecureStorage storage;
  late Directory tempDir;
  late Directory downloadDir;

  setUp(() async {
    backend = FakeRelayDropBackend(chunkSize: 1024);
    storage = InMemorySecureStorage();
    tempDir = await Directory.systemTemp.createTemp('relaydrop-widget-');
    downloadDir = Directory('${tempDir.path}/downloads');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  RelayDropService makeService(
    InMemorySecureStorage store, {
    Directory? downloads,
  }) {
    return RelayDropService(
      storage: store,
      runner: InProcessTransferRunner(httpClientFactory: () => backend),
      downloadDirectory: () async => downloads ?? downloadDir,
      httpClientFactory: () => backend,
      platform: DevicePlatform.linux,
    );
  }

  /// 先用服务层把本机绑定好（种子），再启动 App 验证恢复与页面。
  Future<RelayDropService> seedBoundSelf({String name = '天选6 Pro'}) async {
    final service = makeService(storage);
    await service.bind(
      serverUrl: 'http://localhost:8080',
      username: 'lin',
      password: 'correct-password',
      deviceName: name,
    );
    return service;
  }

  Future<void> pumpApp(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          secureStorageProvider.overrideWithValue(storage),
          downloadDirectoryProvider.overrideWithValue(
            () async => downloadDir,
          ),
          transferRunnerProvider.overrideWithValue(
            InProcessTransferRunner(httpClientFactory: () => backend),
          ),
          httpClientFactoryProvider.overrideWithValue(() => backend),
          heartbeatIntervalProvider.overrideWithValue(Duration.zero),
          // 桌面/Android 集成与系统主题色会碰宿主机 D-Bus/进程
          // （CI runner 有 session bus 时托盘探测留下 pending
          // timer，6 个 widget 测试全挂）；UI 测试与宿主机隔离。
          linuxIntegrationProvider.overrideWithValue(null),
          windowsIntegrationProvider.overrideWithValue(null),
          androidIntegrationProvider.overrideWithValue(null),
          systemAccentColorProvider.overrideWith((ref) async => null),
          // 外观设置存临时目录：不碰宿主机 path_provider
          // （CI 无插件实现，加载抛 MissingPluginException
          // 曾让发送/收件箱 2 个测试挂掉）。
          appearanceSettingsStoreProvider.overrideWithValue(
            AppearanceSettingsStore(
              directoryResolver: () async => tempDir,
            ),
          ),
          // 文件选择走路径填写框，不碰 xdg-desktop-portal。
          filePickerProvider.overrideWithValue(
            PathEntryFilePicker(appNavigatorKey),
          ),
        ],
        child: const RelayDropApp(),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// 真 IO 链条（选文件校验、下载落盘）需要多轮
  /// 「真异步推进 + pump」才能走完，轮询到目标出现为止。
  Future<void> settleUntil(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 120; i++) {
      if (finder.evaluate().isNotEmpty) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('未绑定：进入绑定页，明文 HTTP 非本机显示警告，绑定成功进设备页', (tester) async {
    backend.seedDevice(name: 'REDMI K80 Ultra', platform: 'android');
    await pumpApp(tester, const Size(400, 900));
    expect(find.text('绑定设备'), findsWidgets);
    expect(find.textContaining('明文 HTTP'), findsNothing);

    await tester.enterText(
      find.widgetWithText(TextFormField, '服务器地址'),
      'http://192.168.1.10:8080',
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('明文 HTTP'), findsOneWidget);

    await tester.enterText(
      find.widgetWithText(TextFormField, '服务器地址'),
      'http://localhost:8080',
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('明文 HTTP'), findsNothing);

    await tester.enterText(find.widgetWithText(TextFormField, '账号'), 'lin');
    await tester.enterText(
      find.widgetWithText(TextFormField, '密码'),
      'wrong-password',
    );
    await tester.tap(find.widgetWithText(FilledButton, '绑定'));
    await tester.pumpAndSettle();
    expect(find.textContaining('账号或密码不正确'), findsOneWidget);

    await tester.enterText(
      find.widgetWithText(TextFormField, '密码'),
      'correct-password',
    );
    await tester.tap(find.widgetWithText(FilledButton, '绑定'));
    await tester.pumpAndSettle();
    // 进主界面设备页：本机 + 预置的手机。
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.text('REDMI K80 Ultra'), findsOneWidget);
    expect(find.text('本机'), findsOneWidget);
  });

  testWidgets('已绑定宽屏：侧边导航栏 + 设备列表真数据', (tester) async {
    await seedBoundSelf();
    backend.seedDevice(name: 'REDMI K80 Ultra', platform: 'android');
    backend.seedDevice(name: 'Ubuntu 服务器', platform: 'cli', online: false);
    await pumpApp(tester, const Size(1200, 800));
    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.text('天选6 Pro'), findsOneWidget);
    expect(find.text('REDMI K80 Ultra'), findsOneWidget);
    expect(find.text('Ubuntu 服务器'), findsOneWidget);
  });

  testWidgets('发送页：发送完成清空文件与进度，记录页待接收', (tester) async {
    final self = await seedBoundSelf();
    final phoneStorage = InMemorySecureStorage();
    final phone = makeService(phoneStorage);
    await phone.bind(
      serverUrl: 'http://localhost:8080',
      username: 'lin',
      password: 'correct-password',
      deviceName: 'REDMI K80 Ultra',
    );
    expect(self.isBound, isTrue);

    final file = File('${tempDir.path}/hello.txt');
    await tester.runAsync(() => file.writeAsString('hello relaydrop'));

    await pumpApp(tester, const Size(400, 1000));
    await tester.tap(find.text('发送').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('REDMI K80 Ultra'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('选择文件'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, '文件路径'),
      file.path,
    );
    await tester.tap(find.text('添加'));
    await settleUntil(tester, find.text('hello.txt'));
    expect(find.text('hello.txt'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, '发送'));
    await settleUntil(tester, find.textContaining('等待对方接收'));
    expect(find.textContaining('等待对方接收'), findsOneWidget);
    // 成功后已选文件与进度条清空，发送按钮回到不可用，
    // 不能对同一批文件再点一次发送。
    expect(find.text('hello.txt'), findsNothing);
    expect(find.text('还没有选择文件'), findsOneWidget);
    expect(find.text('100%'), findsNothing);
    final sendButton = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '发送'),
    );
    expect(sendButton.onPressed, isNull);
    // 不单独设发件箱入口，接收状态去记录页看。
    expect(find.text('发件箱'), findsNothing);
    expect(find.textContaining('「记录」页'), findsOneWidget);

    // 成功提示几秒后自动消失，不长期占位。
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.textContaining('等待对方接收'), findsNothing);

    await tester.tap(find.text('记录').last);
    await tester.pumpAndSettle();
    expect(find.text('hello.txt'), findsOneWidget);
    expect(find.text('待接收'), findsOneWidget);
  });

  testWidgets('收件箱：接收下载落盘并 ack，列表清空', (tester) async {
    final self = await seedBoundSelf(name: 'REDMI K80 Ultra');
    final senderId = backend.seedDevice(name: '天选6 Pro', platform: 'linux');
    final bytes = 'hello relaydrop'.codeUnits;
    backend.seedReadyTransfer(
      senderId: senderId,
      recipientId: self.binding!.deviceId,
      fileName: 'IMG_0001.jpg',
      bytes: bytes,
      // sha256('hello relaydrop')
      sha256:
          '1079b108a27d00a3be50c1b6ec0d67ddeea42f914fa126ea2d5f853fef15fe13',
      message: '照片在里面',
    );

    await pumpApp(tester, const Size(400, 1000));
    await tester.tap(find.text('收件箱').last);
    await tester.pumpAndSettle();
    expect(find.text('IMG_0001.jpg'), findsOneWidget);
    expect(find.textContaining('后过期'), findsWidgets);

    await tester.tap(find.widgetWithText(FilledButton, '接收'));
    await settleUntil(tester, find.text('收件箱是空的'));
    expect(find.text('IMG_0001.jpg'), findsNothing);
    expect(find.text('收件箱是空的'), findsOneWidget);
    final saved = File('${downloadDir.path}/IMG_0001.jpg');
    final savedBytes = await tester.runAsync(saved.readAsBytes);
    expect(savedBytes, bytes);
  });

  testWidgets('收件箱：拒收后消失', (tester) async {
    final self = await seedBoundSelf(name: 'REDMI K80 Ultra');
    final senderId = backend.seedDevice(name: '天选6 Pro', platform: 'linux');
    backend.seedReadyTransfer(
      senderId: senderId,
      recipientId: self.binding!.deviceId,
      fileName: 'backup.log',
      bytes: 'log data'.codeUnits,
      // sha256('log data')
      sha256:
          '25426a1ef3e0740ea7427f5c248cd980eef17d53a2751a600b7ee5d2af3c9375',
    );

    await pumpApp(tester, const Size(400, 1000));
    await tester.tap(find.text('收件箱').last);
    await tester.pumpAndSettle();
    expect(find.text('backup.log'), findsOneWidget);
    await tester.tap(find.text('拒收'));
    await tester.pumpAndSettle();
    expect(find.text('backup.log'), findsNothing);
    expect(find.text('收件箱是空的'), findsOneWidget);
  });

  testWidgets('已绑定但服务器连不上：进主界面并显示离线横幅', (tester) async {
    await seedBoundSelf();
    backend.offline = true;
    await pumpApp(tester, const Size(400, 900));
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.textContaining('连不上服务器'), findsWidgets);
  });
}
