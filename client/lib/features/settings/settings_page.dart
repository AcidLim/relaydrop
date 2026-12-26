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
    final followSystemColor = ref.watch(followSystemColorProvider);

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
          child: Column(
            children: [
              if (ref.watch(androidIntegrationProvider) != null)
                const ListTile(
                  leading: Icon(Icons.folder_outlined),
                  title: Text('保存目录'),
                  subtitle: Text('下载/RelayDrop（校验完成后自动发布）'),
                )
              else
                FutureBuilder<Directory>(
                  future: ref.read(downloadDirectoryProvider)(),
                  builder: (context, snapshot) {
                    return ListTile(
                      leading: const Icon(Icons.folder_outlined),
                      title: const Text('保存目录'),
                      subtitle: Text(snapshot.data?.path ?? '正在读取…'),
                    );
                  },
                ),
              // 桌面（Linux/Windows）可改接收目录（系统目录选择器）。
              if (ref.watch(desktopSettingsSupportedProvider)) ...[
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.drive_folder_upload_outlined),
                  title: const Text('更改保存目录'),
                  subtitle: const Text('默认保存在下载目录的 RelayDrop 子目录'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => unawaited(
                    ref
                        .read(desktopUiProvider.notifier)
                        .pickDownloadDirectory(),
                  ),
                ),
                if (ref.watch(desktopUiProvider).downloadDirectoryPath != null)
                  ListTile(
                    leading: const Icon(Icons.restart_alt_outlined),
                    title: const Text('恢复默认保存目录'),
                    onTap: () => unawaited(
                      ref
                          .read(desktopUiProvider.notifier)
                          .setDownloadDirectory(null),
                    ),
                  ),
              ],
            ],
          ),
        ),
        // T08：Android section（电池优化引导入口/token 后端），
        // 其他平台整段隐藏（走能力探测）。
        if (ref.watch(androidIntegrationProvider) case final integration?) ...[
          const SizedBox(height: RdSpacing.lg),
          Text('Android', style: theme.textTheme.titleMedium),
          const SizedBox(height: RdSpacing.sm),
          Card(
            child: Column(
              children: [
                FutureBuilder<bool>(
                  future: integration.isIgnoringBatteryOptimizations(),
                  builder: (context, snapshot) {
                    final ignoring = snapshot.data ?? false;
                    return ListTile(
                      leading: const Icon(Icons.battery_saver_outlined),
                      title: const Text('忽略电池优化'),
                      subtitle: Text(
                        ignoring
                            ? '已允许，后台传输不会被系统中断'
                            : '未允许：切到后台时大文件传输可能被中断，点按去设置',
                      ),
                      trailing: ignoring
                          ? const Icon(Icons.check_circle_outline)
                          : const Icon(Icons.chevron_right),
                      onTap: ignoring
                          ? null
                          : () => unawaited(
                              integration.requestIgnoreBatteryOptimizations(),
                            ),
                    );
                  },
                ),
                const Divider(height: 1),
                const ListTile(
                  leading: Icon(Icons.key_outlined),
                  title: Text('凭证存储'),
                  subtitle: Text('Android Keystore 加密存储，不进系统备份'),
                ),
              ],
            ),
          ),
        ],
        // 桌面 section（Linux/Windows：自启/托盘/token 后端），
        // 其他平台整段隐藏（走能力探测，不写平台分支文案）。
        if (ref.watch(autostartProvider).isSupported) ...[
          const SizedBox(height: RdSpacing.lg),
          Text('桌面', style: theme.textTheme.titleMedium),
          const SizedBox(height: RdSpacing.sm),
          Card(
            child: Column(
              children: [
                SwitchListTile(
                  secondary: const Icon(Icons.rocket_launch_outlined),
                  title: const Text('开机自启'),
                  subtitle: const Text('登录系统后自动启动 RelayDrop'),
                  value: ref.watch(desktopUiProvider).autostartEnabled,
                  onChanged: !ref.watch(desktopUiProvider).loaded
                      ? null
                      : (enabled) => unawaited(
                          ref
                              .read(desktopUiProvider.notifier)
                              .setAutostart(enabled),
                        ),
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.visibility_off_outlined),
                  title: const Text('静默启动'),
                  subtitle: const Text('开机自启时只进托盘，不弹出窗口'),
                  value: ref.watch(desktopUiProvider).silentStart,
                  onChanged: !ref.watch(desktopUiProvider).loaded
                      ? null
                      : (enabled) => unawaited(
                          ref
                              .read(desktopUiProvider.notifier)
                              .setSilentStart(enabled),
                        ),
                ),
                const Divider(height: 1),
                FutureBuilder<bool>(
                  future: ref.watch(desktopTrayReadyProvider),
                  builder: (context, snapshot) {
                    final trayAvailable = snapshot.data ?? false;
                    return SwitchListTile(
                      secondary: const Icon(Icons.minimize_outlined),
                      title: const Text('关闭窗口时最小化到托盘'),
                      subtitle: Text(
                        snapshot.hasData && !trayAvailable
                            ? '当前系统托盘不可用，'
                                  '已降级为关窗即退出；新文件仍会发通知'
                            : '保持后台运行以便及时收到新文件通知，'
                                  '从托盘菜单可真正退出',
                      ),
                      value: ref.watch(desktopUiProvider).closeToTray,
                      onChanged:
                          trayAvailable && ref.watch(desktopUiProvider).loaded
                          ? (enabled) => unawaited(
                              ref
                                  .read(desktopUiProvider.notifier)
                                  .setCloseToTray(enabled),
                            )
                          : null,
                    );
                  },
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.key_outlined),
                  title: const Text('凭证存储'),
                  subtitle: Text(ref.watch(secureStorageBackendLabelProvider)),
                ),
              ],
            ),
          ),
        ],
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
          onSelectionChanged: !ref.watch(appearanceProvider).loaded
              ? null
              : (selected) {
                  unawaited(
                    ref
                        .read(appearanceProvider.notifier)
                        .setThemeMode(selected.first),
                  );
                },
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          secondary: const Icon(Icons.palette_outlined),
          title: const Text('跟随系统主题色'),
          subtitle: const Text('用系统强调色生成配色；关掉则用 RelayDrop 品牌色'),
          value: followSystemColor,
          onChanged: !ref.watch(appearanceProvider).loaded
              ? null
              : (value) => unawaited(
                  ref
                      .read(appearanceProvider.notifier)
                      .setFollowSystemColor(value),
                ),
        ),
        const SizedBox(height: RdSpacing.lg),
        Text('关于', style: theme.textTheme.titleMedium),
        const SizedBox(height: RdSpacing.sm),
        const Card(
          child: ListTile(
            leading: Icon(Icons.swap_horiz_outlined),
            title: Text('RelayDrop 1.0.0'),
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
