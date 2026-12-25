import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:relaydrop_client/app/app.dart';

Future<void> _pumpApp(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    const ProviderScope(child: RelayDropApp()),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('窄屏：底部导航 + 设备列表假数据', (tester) async {
    await _pumpApp(tester, const Size(400, 800));
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.byType(NavigationRail), findsNothing);
    expect(find.text('REDMI K80 Ultra'), findsOneWidget);
    expect(find.text('天选6 Pro'), findsOneWidget);
    expect(find.text('本机'), findsOneWidget);
  });

  testWidgets('宽屏：侧边导航栏', (tester) async {
    await _pumpApp(tester, const Size(1200, 800));
    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
  });

  testWidgets('收件箱：待接收、拒收后消失', (tester) async {
    await _pumpApp(tester, const Size(400, 800));
    await tester.tap(find.text('收件箱').last);
    await tester.pumpAndSettle();
    expect(find.text('IMG_0001.jpg'), findsOneWidget);
    expect(find.textContaining('后过期'), findsWidgets);

    await tester.tap(find.text('拒收').first);
    await tester.pumpAndSettle();
    expect(find.text('IMG_0001.jpg'), findsNothing);
  });

  testWidgets('发送页：选设备 + 选文件占位后可发送并出进度', (tester) async {
    await _pumpApp(tester, const Size(400, 900));
    await tester.tap(find.text('发送').last);
    await tester.pumpAndSettle();

    await tester.tap(find.text('天选6 Pro'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('选择文件（占位）'));
    await tester.pumpAndSettle();
    expect(find.text('IMG_0003.jpg'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, '发送'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.textContaining('正在发送到'), findsOneWidget);
    // 等演示进度跑完，避免 Timer 泄漏到测试结束。
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.textContaining('等待对方接收'), findsOneWidget);
  });

  testWidgets('绑定页：明文 HTTP 非本机地址显示警告', (tester) async {
    await _pumpApp(tester, const Size(400, 900));
    await tester.tap(find.text('设置').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('重新绑定'));
    await tester.pumpAndSettle();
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
  });
}
