/// App 装配：主题（深/浅色）+ 自适应导航壳。
library;

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'providers.dart';
import 'shell.dart';

class RelayDropApp extends ConsumerWidget {
  const RelayDropApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return MaterialApp(
      title: 'RelayDrop',
      debugShowCheckedModeBanner: false,
      theme: RdTheme.light(),
      darkTheme: RdTheme.dark(),
      themeMode: ref.watch(themeModeProvider),
      home: const AppShell(),
    );
  }
}
