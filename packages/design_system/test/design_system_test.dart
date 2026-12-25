import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('核心组件可渲染（浅色）', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: RdTheme.light(),
        home: Scaffold(
          body: ListView(
            children: [
              const DeviceCard(
                name: '天选6 Pro',
                platformIcon: Icons.laptop_outlined,
                platformLabel: 'Linux',
                online: true,
              ),
              const TransferProgressBar(
                progress: 0.5,
                label: '正在发送',
                detailLabel: '5 MB / 10 MB',
              ),
              RdPrimaryButton(label: '发送', onPressed: () {}),
              const WarningBanner(message: '明文 HTTP 警告'),
            ],
          ),
        ),
      ),
    );
    expect(find.text('天选6 Pro'), findsOneWidget);
    expect(find.text('50%'), findsOneWidget);
    expect(find.text('发送'), findsOneWidget);
    expect(find.text('明文 HTTP 警告'), findsOneWidget);
  });

  testWidgets('空状态与深色主题可渲染', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: RdTheme.dark(),
        home: const Scaffold(
          body: EmptyState(
            icon: Icons.inbox_outlined,
            title: '收件箱是空的',
            message: '有文件到达时会显示在这里',
          ),
        ),
      ),
    );
    expect(find.text('收件箱是空的'), findsOneWidget);
  });
}
