/// App 装配：主题（深/浅色）+ 按绑定状态切换首页。
///
/// 未绑定（含 token 失效被清）→ 绑定页；已绑定 → 自适应导航壳。
/// 服务器连不上但已绑定时仍进主界面，壳里显示离线横幅。
library;

import 'package:design_system/design_system.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../features/binding/binding_page.dart';
import 'providers.dart';
import 'system_accent.dart';
import 'shell.dart';

class RelayDropApp extends ConsumerWidget {
  const RelayDropApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // T09：确保 Linux 桌面集成（托盘探测/注册、通知、拖拽）启动；
    // 非 Linux 时 provider 为 null，无副作用。
    ref.watch(linuxIntegrationProvider);
    // Windows 桌面集成（托盘注册、通知、拖拽）；非 Windows 为 null。
    ref.watch(windowsIntegrationProvider);
    // T08：确保 Android 集成（分享/通知/取消动作）启动；
    // 非 Android 时 provider 为 null，无副作用。
    ref.watch(androidIntegrationProvider);
    final session = ref.watch(sessionProvider);
    final seed = effectiveSeedColor(
      followSystem: ref.watch(followSystemColorProvider),
      systemAccent: ref.watch(systemAccentColorProvider).value,
    );
    return MaterialApp(
      title: 'RelayDrop',
      debugShowCheckedModeBanner: false,
      navigatorKey: appNavigatorKey,
      theme: RdTheme.light(seedColor: seed),
      darkTheme: RdTheme.dark(seedColor: seed),
      themeMode: ref.watch(themeModeProvider),
      home: session.when(
        loading: () => const Scaffold(
          body: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.swap_horiz_outlined, size: 48),
                SizedBox(height: RdSpacing.md),
                CircularProgressIndicator(),
                SizedBox(height: RdSpacing.md),
                Text('正在恢复绑定状态…'),
              ],
            ),
          ),
        ),
        // restore() 内部已兜底，理论上不会到这里；兜底进绑定页。
        error: (error, stackTrace) => const BindingPage(),
        data: (state) => state.isBound ? const AppShell() : const BindingPage(),
      ),
    );
  }
}
