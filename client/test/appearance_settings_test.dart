import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:relaydrop_client/app/appearance_settings.dart';

void main() {
  group('外观设置持久化', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('appearance_test_');
    });

    tearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    AppearanceSettingsStore store() =>
        AppearanceSettingsStore(directoryResolver: () async => dir);

    test('默认跟随系统主题色开、主题模式跟随系统', () async {
      final settings = await store().load();
      expect(settings.followSystemColor, isTrue);
      expect(settings.themeMode, ThemeMode.system);
    });

    test('关掉主题色后新实例读回关闭（模拟彻底退出重开）', () async {
      await store().update((c) => c.copyWith(followSystemColor: false));
      final reloaded = await store().load();
      expect(reloaded.followSystemColor, isFalse);
    });

    test('主题模式落盘读回', () async {
      await store().update((c) => c.copyWith(themeMode: ThemeMode.dark));
      final reloaded = await store().load();
      expect(reloaded.themeMode, ThemeMode.dark);
    });

    test('多实例交替更新互不覆盖', () async {
      final a = store();
      final b = store();
      await a.load();
      await b.load();
      await a.update((c) => c.copyWith(followSystemColor: false));
      await b.update((c) => c.copyWith(themeMode: ThemeMode.light));
      final reloaded = await store().load();
      expect(reloaded.followSystemColor, isFalse);
      expect(reloaded.themeMode, ThemeMode.light);
    });

    test('文件损坏时按默认处理', () async {
      await File('${dir.path}/appearance.json').writeAsString('not json');
      final settings = await store().load();
      expect(settings.followSystemColor, isTrue);
      expect(settings.themeMode, ThemeMode.system);
    });
  });
}
