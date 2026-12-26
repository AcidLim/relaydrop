/// RelayDrop 客户端入口。
library;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app/app.dart';
import 'app/startup_args.dart';

void main(List<String> args) {
  StartupArgs.parse(args);
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ProviderScope(child: RelayDropApp()));
}
