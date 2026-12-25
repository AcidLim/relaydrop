/// 设置页：服务器与绑定状态、服务器限制、接收目录、解绑、主题。
library;

import 'dart:async';
import 'dart:io';

import 'package:design_system/design_system.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/providers.dart';
import '../../data/error_messages.dart';
import '../../shared/format.dart';
import '../binding/binding_page.dart';

class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final session = ref.watch(sessionProvider).value;
    final binding = session?.binding;
    final serverInfo = session?.serverInfo;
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
                    '暂存保留 ${binding.retentionDays} 天'
                    '${session?.offline == true ? ' · 当前连不上' : ''}',
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: Icon(
                    session?.realtimeConnected == true
                        ? Icons.sensors
                        : Icons.sensors_off_outlined,
                  ),
                  title: const Text('实时推送'),
                  subtitle: Text(
                    serverInfo?.websocketEnabled == false
                        ? '服务端不支持，新文件靠定时刷新提示'
                        : session?.realtimeConnected == true
                            ? '已连接，新文件到达立即提示'
                            : '未连接，暂时靠定时刷新提示（自动重连中）',
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.person_outline),
                  title: Text(binding.username),
                  subtitle: Text('本机设备名：${binding.deviceName}'),
                ),
                if (serverInfo != null) ...[
                  const Divider(height: 1),
                  ListTile(
                    leading: const Icon(Icons.storage_outlined),
                    title: const Text('服务器限制'),
                    subtitle: Text(
                      '单文件上限 ${formatBytes(serverInfo.limits.maxFileSize)} · '
                      '单次上限 ${formatBytes(serverInfo.limits.maxTransferSize)} · '
                      '账号配额 ${formatBytes(serverInfo.limits.storageQuota)}',
                    ),
                  ),
                ],
              ],
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.link_outlined),
                title: Text(binding == null ? '绑定设备' : '重新绑定'),
                subtitle: binding == null
                    ? null
                    : const Text('重新绑定会生成新的设备记录，旧记录会尽力自动解绑'),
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
                  subtitle: const Text('吊销本机凭证并取消未完成传输'),
                  onTap: () => unawaited(_confirmUnbind(context, ref)),
                ),
            ],
          ),
        ),
        const SizedBox(height: RdSpacing.lg),
        Text('接收文件', style: theme.textTheme.titleMedium),
        const SizedBox(height: RdSpacing.sm),
        Card(
          child: FutureBuilder<Directory>(
            future: ref.read(downloadDirectoryProvider)(),
            builder: (context, snapshot) {
              return ListTile(
                leading: const Icon(Icons.folder_outlined),
                title: const Text('保存目录'),
                subtitle: Text(snapshot.data?.path ?? '正在读取…'),
              );
            },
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
    if (confirmed != true || !context.mounted) return;
    try {
      await ref.read(sessionProvider.notifier).unbind();
      // 会话状态切换后首页自动变绑定页，这里无需再提示。
    } catch (error) {
      if (!context.mounted) return;
      // 服务器不可达时给兜底：只清本地（服务端记录之后可远程解绑）。
      final localOnly = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('没能通知服务器'),
          content: Text(
            '${userMessageForError(error)}\n\n'
            '可以只清除本机绑定信息；服务器上的设备记录仍在，'
            '之后可在其他设备上远程解绑它。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('保留绑定'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('只清本机'),
            ),
          ],
        ),
      );
      if (localOnly == true && context.mounted) {
        await ref.read(sessionProvider.notifier).unbind(localOnly: true);
      }
    }
  }
}
