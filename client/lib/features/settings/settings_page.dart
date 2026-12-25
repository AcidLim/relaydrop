/// 设置页：服务器地址、绑定状态、解绑入口占位、主题。
library;

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../binding/binding_page.dart';

class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final binding = ref.watch(bindingProvider);
    final themeMode = ref.watch(themeModeProvider);

    return ListView(
      padding: const EdgeInsets.all(RdSpacing.md),
      children: [
        Text('服务器与绑定', style: theme.textTheme.titleMedium),
        const SizedBox(height: RdSpacing.sm),
        Card(
          child: Column(
            children: [
              if (binding == null)
                const ListTile(
                  leading: Icon(Icons.link_off_outlined),
                  title: Text('尚未绑定'),
                  subtitle: Text('绑定服务器后才能与其他设备互传文件'),
                )
              else ...[
                ListTile(
                  leading: const Icon(Icons.dns_outlined),
                  title: Text(binding.serverUrl),
                  subtitle: Text(
                    '服务端 ${binding.serverVersion} · '
                    '协议 ${binding.protocolVersion} · '
                    '暂存保留 ${binding.retentionDays} 天',
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.person_outline),
                  title: Text(binding.username),
                  subtitle: Text('本机设备名：${binding.deviceName}'),
                ),
              ],
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.link_outlined),
                title: Text(binding == null ? '绑定设备' : '重新绑定'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (context) => const BindingPage(),
                    ),
                  );
                },
              ),
              if (binding != null)
                ListTile(
                  leading: Icon(
                    Icons.link_off_outlined,
                    color: theme.colorScheme.error,
                  ),
                  title: Text(
                    '解绑本机',
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                  subtitle: const Text('吊销本机凭证并取消未完成传输（占位）'),
                  onTap: () => _confirmUnbind(context, ref),
                ),
            ],
          ),
        ),
        const SizedBox(height: RdSpacing.lg),
        Text('外观', style: theme.textTheme.titleMedium),
        const SizedBox(height: RdSpacing.sm),
        SegmentedButton<ThemeMode>(
          segments: const [
            ButtonSegment(
              value: ThemeMode.system,
              label: Text('跟随系统'),
              icon: Icon(Icons.brightness_auto_outlined),
            ),
            ButtonSegment(
              value: ThemeMode.light,
              label: Text('浅色'),
              icon: Icon(Icons.light_mode_outlined),
            ),
            ButtonSegment(
              value: ThemeMode.dark,
              label: Text('深色'),
              icon: Icon(Icons.dark_mode_outlined),
            ),
          ],
          selected: {themeMode},
          onSelectionChanged: (selected) {
            ref.read(themeModeProvider.notifier).set(selected.first);
          },
        ),
        const SizedBox(height: RdSpacing.lg),
        Text('关于', style: theme.textTheme.titleMedium),
        const SizedBox(height: RdSpacing.sm),
        const Card(
          child: ListTile(
            leading: Icon(Icons.swap_horiz_outlined),
            title: Text('RelayDrop 0.1.0'),
            subtitle: Text('自托管多端文件传输 · 给设备发快递，服务器是驿站'),
          ),
        ),
      ],
    );
  }

  Future<void> _confirmUnbind(BuildContext context, WidgetRef ref) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('解绑本机？'),
        content: const Text(
          '解绑后本机凭证立即失效，涉及本机的未完成传输会被取消，'
          '服务器上的暂存文件将被删除。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('解绑'),
          ),
        ],
      ),
    );
    if (confirmed == true && context.mounted) {
      ref.read(bindingProvider.notifier).unbind();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已解绑（演示，未调用服务器）')),
      );
    }
  }
}
