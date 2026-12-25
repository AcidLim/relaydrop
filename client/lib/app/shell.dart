/// 自适应导航壳：窄屏底部导航、宽屏侧边导航栏，同一套页面组件。
///
/// 只按窗口宽度切换（布局层），业务代码不写平台判断分支。
/// IndexedStack 保活各页，传输状态在 app 级 notifier + isolate，
/// 切换页面不中断传输。
library;

import 'package:design_system/design_system.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../features/devices/devices_page.dart';
import '../features/inbox/inbox_page.dart';
import '../features/send/send_page.dart';
import '../features/sent/sent_page.dart';
import '../features/settings/settings_page.dart';
import 'providers.dart';

final class _Destination {
  const _Destination(this.label, this.icon, this.selectedIcon);

  final String label;
  final IconData icon;
  final IconData selectedIcon;
}

const List<_Destination> _destinations = [
  _Destination('设备', Icons.devices_outlined, Icons.devices),
  _Destination('发送', Icons.send_outlined, Icons.send),
  _Destination('收件箱', Icons.inbox_outlined, Icons.inbox),
  _Destination('记录', Icons.history_outlined, Icons.history),
  _Destination('设置', Icons.settings_outlined, Icons.settings),
];

const List<Widget> _pages = [
  DevicesPage(),
  SendPage(),
  InboxPage(),
  SentPage(),
  SettingsPage(),
];

class AppShell extends ConsumerWidget {
  const AppShell({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final index = ref.watch(navIndexProvider);
    final pending = ref.watch(inboxPendingCountProvider);
    final offline = ref.watch(sessionProvider).value?.offline ?? false;
    final onSelect = ref.read(navIndexProvider.notifier).select;

    Widget badgedIcon(_Destination d, {required bool selected}) {
      final icon = Icon(selected ? d.selectedIcon : d.icon);
      if (d.label != '收件箱' || pending == 0) return icon;
      return Badge(label: Text('$pending'), child: icon);
    }

    final content = Column(
      children: [
        if (offline)
          const WarningBanner(
            message: '暂时连不上服务器：列表可能不是最新，恢复连接后下拉刷新。',
          ),
        Expanded(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: RdBreakpoints.contentMaxWidth,
              ),
              child: IndexedStack(index: index, children: _pages),
            ),
          ),
        ),
      ],
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= RdBreakpoints.compact;
        if (!wide) {
          return Scaffold(
            appBar: AppBar(title: Text(_destinations[index].label)),
            body: content,
            bottomNavigationBar: NavigationBar(
              selectedIndex: index,
              onDestinationSelected: onSelect,
              destinations: [
                for (final d in _destinations)
                  NavigationDestination(
                    icon: badgedIcon(d, selected: false),
                    selectedIcon: badgedIcon(d, selected: true),
                    label: d.label,
                  ),
              ],
            ),
          );
        }

        return Scaffold(
          body: Row(
            children: [
              NavigationRail(
                selectedIndex: index,
                onDestinationSelected: onSelect,
                labelType: NavigationRailLabelType.all,
                leading: const Padding(
                  padding: EdgeInsets.symmetric(vertical: RdSpacing.md),
                  child: Icon(Icons.swap_horiz_outlined, size: 32),
                ),
                destinations: [
                  for (final d in _destinations)
                    NavigationRailDestination(
                      icon: badgedIcon(d, selected: false),
                      selectedIcon: badgedIcon(d, selected: true),
                      label: Text(d.label),
                    ),
                ],
              ),
              const VerticalDivider(width: 1),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    AppBar(title: Text(_destinations[index].label)),
                    Expanded(child: content),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
