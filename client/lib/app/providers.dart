/// Composition root：Riverpod providers 与依赖注入。
///
/// T07 起全部接真 API：会话（绑定/恢复/心跳）、设备、收件箱、
/// 发件记录、发送状态都在这里，页面只订阅状态、调用动作。
/// 传输执行在独立 isolate（platform/transfer_runner.dart），
/// 状态活在 app 级 notifier 里，切换页面不中断传输。
/// T08/T09 替换 platform 实现时只改本文件的注入。
library;

import 'dart:async';
import 'dart:io';

import 'package:core_domain/core_domain.dart';
import 'package:core_protocol/core_protocol.dart' as protocol;
import 'package:core_transfer/core_transfer.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
// platform_api 的 Notifier（本地通知）与 Riverpod 的 Notifier 同名，
// 本文件用的是后者，故隐藏前者。
import 'package:platform_api/platform_api.dart'
    hide Notifier, FileSource, MemoryFileSource;
import 'package:platform_api/platform_api.dart' as platform_api show Notifier;

import '../data/error_messages.dart';
import '../data/relaydrop_service.dart';
import '../data/session_store.dart';
import '../platform/android/android_platform.dart';
import '../platform/default_platform.dart';
import '../platform/linux/linux_platform.dart';
import '../platform/windows/windows_platform.dart';
import '../platform/local_files.dart';
import '../platform/transfer_runner.dart';
import 'appearance_settings.dart';
import 'startup_args.dart';
import 'system_accent.dart';

/// 全局导航键：通用文件选择器靠它拿到 context 弹路径填写框。
final appNavigatorKey = GlobalKey<NavigatorState>();

// ---- 平台能力注入 ----
// T09：Linux 用 platform/linux/ 的实现（portal 选文件、
// Secret Service token、托盘/通知/自启）；
// T08：Android 用 platform/android/ 的实现（SAF 选文件、
// 分享 Intent、通知/前台服务、Keystore token、下载发布）；
// Windows 用 platform/windows/ 的实现（系统文件对话框、
// 凭据管理器、托盘/通知/自启，runner 通道 relaydrop/windows）；
// 其他平台保持 T07 通用实现与无操作降级。

bool get _isLinux => Platform.isLinux;
bool get _isAndroid => Platform.isAndroid;
bool get _isWindows => Platform.isWindows;
bool get _isDesktop => _isLinux || _isWindows;

/// Windows runner 通道单例（全部 Windows 组件共用一份 handler）。
final windowsChannelProvider = Provider<WindowsChannel>((ref) {
  final channel = WindowsChannel();
  ref.onDispose(() => unawaited(channel.dispose()));
  return channel;
});

/// Android 平台枢纽（单例）；非 Android 为 null。
final androidPlatformProvider = Provider<AndroidPlatform?>((ref) {
  if (!_isAndroid) return null;
  final platform = AndroidPlatform();
  ref.onDispose(() => unawaited(platform.dispose()));
  return platform;
});

final androidNotifierProvider = Provider<AndroidNotifier?>((ref) {
  final platform = ref.watch(androidPlatformProvider);
  return platform == null ? null : AndroidNotifier(platform);
});

final androidBackgroundKeeperProvider = Provider<AndroidBackgroundKeeper?>((
  ref,
) {
  final platform = ref.watch(androidPlatformProvider);
  return platform == null ? null : AndroidBackgroundKeeper(platform);
});

/// 后台保活（Android 前台服务；其他平台无操作）。
final backgroundKeeperProvider = Provider<BackgroundKeeper>(
  (ref) =>
      ref.watch(androidBackgroundKeeperProvider) ??
      const UnsupportedBackgroundKeeper(),
);

final androidDownloadPublisherProvider = Provider<AndroidDownloadPublisher?>((
  ref,
) {
  final platform = ref.watch(androidPlatformProvider);
  return platform == null ? null : AndroidDownloadPublisher(platform);
});

final filePickerProvider = Provider<FilePicker>((ref) {
  final fallback = PathEntryFilePicker(appNavigatorKey);
  final android = ref.watch(androidPlatformProvider);
  if (android != null) return AndroidFilePicker(android);
  if (_isLinux) return LinuxPortalFilePicker(fallback: fallback);
  if (_isWindows) {
    return WindowsFilePicker(
      channel: ref.watch(windowsChannelProvider),
      fallback: fallback,
    );
  }
  return fallback;
});

/// Linux 安全存储实例（设置页展示实际后端用）；非 Linux 为 null。
final linuxSecureStorageProvider = Provider<LinuxSecureStorage?>(
  (ref) => _isLinux
      ? LinuxSecureStorage(
          fallback: FileSecureStorage(
            directoryResolver: defaultSecureStorageDirectory,
          ),
        )
      : null,
);

/// Windows 安全存储实例（凭据管理器 + 文件降级）；非 Windows 为 null。
final windowsSecureStorageProvider = Provider<WindowsSecureStorage?>(
  (ref) => _isWindows
      ? WindowsSecureStorage(
          channel: ref.watch(windowsChannelProvider),
          fallback: FileSecureStorage(
            directoryResolver: defaultSecureStorageDirectory,
          ),
        )
      : null,
);

/// 设置页展示的凭证存储后端说明（按平台取实际后端）。
final secureStorageBackendLabelProvider = Provider<String>((ref) {
  return ref.watch(linuxSecureStorageProvider)?.backendLabel ??
      ref.watch(windowsSecureStorageProvider)?.backendLabel ??
      '本地文件（应用私有目录）';
});

final secureStorageProvider = Provider<SecureStorage>((ref) {
  final linux = ref.watch(linuxSecureStorageProvider);
  if (linux != null) return linux;
  final windows = ref.watch(windowsSecureStorageProvider);
  if (windows != null) return windows;
  final fileStorage = FileSecureStorage(
    directoryResolver: defaultSecureStorageDirectory,
  );
  final android = ref.watch(androidPlatformProvider);
  if (android != null) {
    // Keystore 加密存储；旧文件版凭证首次读取时自动迁移。
    return AndroidSecureStorage(android, legacyFallback: fileStorage);
  }
  return fileStorage;
});

/// Linux 桌面设置存储（接收目录、关窗到托盘）；非 Linux 为 null。
final linuxSettingsStoreProvider = Provider<LinuxSettingsStore?>(
  (ref) => _isLinux ? LinuxSettingsStore() : null,
);

/// Windows 桌面设置存储；非 Windows 为 null。
final windowsSettingsStoreProvider = Provider<WindowsSettingsStore?>(
  (ref) => _isWindows ? WindowsSettingsStore() : null,
);

/// 当前桌面平台是否支持改接收目录等桌面设置（设置页显隐用）。
final desktopSettingsSupportedProvider = Provider<bool>(
  (ref) =>
      ref.watch(linuxSettingsStoreProvider) != null ||
      ref.watch(windowsSettingsStoreProvider) != null,
);

/// 接收文件目录解析器（测试可覆盖为临时目录）。
/// Linux 上优先用户在设置里选的目录，否则默认下载目录/RelayDrop。
final downloadDirectoryProvider = Provider<Future<Directory> Function()>((ref) {
  // Android：先落应用私有暂存目录做 .part 续传与哈希校验，
  // 全部成功后发布到用户可见的下载/RelayDrop（见收件箱接线）。
  if (_isAndroid) return androidStagingDownloadDirectory;
  final linuxStore = ref.watch(linuxSettingsStoreProvider);
  final windowsStore = ref.watch(windowsSettingsStoreProvider);
  if (linuxStore == null && windowsStore == null) {
    return defaultDownloadDirectory;
  }
  return () async {
    final custom = linuxStore != null
        ? (await linuxStore.load()).downloadDirectoryPath
        : (await windowsStore!.load()).downloadDirectoryPath;
    if (custom != null) return Directory(custom);
    return defaultDownloadDirectory();
  };
});

final trayProvider = Provider<Tray>((ref) {
  if (_isLinux) return LinuxTray();
  if (_isWindows) return WindowsTray(ref.watch(windowsChannelProvider));
  return const UnsupportedTray();
});

final desktopNotifierProvider = Provider<platform_api.Notifier>((ref) {
  if (_isLinux) return LinuxNotifier();
  if (_isWindows) return WindowsNotifier(ref.watch(windowsChannelProvider));
  return const UnsupportedNotifier();
});

final autostartProvider = Provider<Autostart>((ref) {
  if (_isLinux) {
    return LinuxAutostart(settings: ref.watch(linuxSettingsStoreProvider));
  }
  if (_isWindows) {
    return WindowsAutostart(
      ref.watch(windowsChannelProvider),
      settings: ref.watch(windowsSettingsStoreProvider),
    );
  }
  return const UnsupportedAutostart();
});

/// Linux 桌面集成（托盘/通知/拖拽/窗口 glue）；非 Linux 为 null。
/// app.dart 监听本 provider 以确保启动时完成探测与托盘注册。
final linuxIntegrationProvider = Provider<LinuxDesktopIntegration?>((ref) {
  if (!_isLinux) return null;
  final integration = LinuxDesktopIntegration(
    tray: ref.watch(trayProvider) as LinuxTray,
    notifier: ref.watch(desktopNotifierProvider) as LinuxNotifier,
    window: LinuxWindowController(),
    settings: ref.watch(linuxSettingsStoreProvider)!,
    onOpenHome: () => ref.read(navIndexProvider.notifier).select(0),
    onOpenInbox: () => ref.read(navIndexProvider.notifier).select(2),
    onOpenSent: () => ref.read(navIndexProvider.notifier).select(3),
    onFilesDropped: (paths) => unawaited(_handleDroppedFiles(ref, paths)),
    startHidden: StartupArgs.startHidden,
  );
  ref.onDispose(() => unawaited(integration.dispose()));
  unawaited(integration.start());
  return integration;
});

/// Windows 桌面集成（同 Linux 版职责）；非 Windows 为 null。
final windowsIntegrationProvider = Provider<WindowsDesktopIntegration?>((ref) {
  if (!_isWindows) return null;
  final integration = WindowsDesktopIntegration(
    tray: ref.watch(trayProvider) as WindowsTray,
    notifier: ref.watch(desktopNotifierProvider) as WindowsNotifier,
    window: WindowsWindowController(ref.watch(windowsChannelProvider)),
    settings: ref.watch(windowsSettingsStoreProvider)!,
    onOpenHome: () => ref.read(navIndexProvider.notifier).select(0),
    onOpenInbox: () => ref.read(navIndexProvider.notifier).select(2),
    onOpenSent: () => ref.read(navIndexProvider.notifier).select(3),
    onFilesDropped: (paths) => unawaited(_handleDroppedFiles(ref, paths)),
    startHidden: StartupArgs.startHidden,
  );
  ref.onDispose(() => unawaited(integration.dispose()));
  unawaited(integration.start());
  return integration;
});

// ---- 桌面集成统一调度（Linux/Windows 二选一，非桌面无操作） ----

Future<void> desktopUpdatePendingCount(Ref ref, int count) async {
  await ref.read(linuxIntegrationProvider)?.updatePendingCount(count);
  await ref.read(windowsIntegrationProvider)?.updatePendingCount(count);
}

Future<void> desktopNotifyNewFiles(Ref ref, int pendingCount) async {
  await ref.read(linuxIntegrationProvider)?.notifyNewFiles(pendingCount);
  await ref.read(windowsIntegrationProvider)?.notifyNewFiles(pendingCount);
}

Future<void> desktopNotifySendCompleted(Ref ref) async {
  await ref.read(linuxIntegrationProvider)?.notifySendCompleted();
  await ref.read(windowsIntegrationProvider)?.notifySendCompleted();
}

Future<void> desktopNotifyDownloadCompleted(Ref ref, String summary) async {
  await ref.read(linuxIntegrationProvider)?.notifyDownloadCompleted(summary);
  await ref.read(windowsIntegrationProvider)?.notifyDownloadCompleted(summary);
}

Future<void> desktopApplyCloseToTrayPolicy(Ref ref) async {
  await ref.read(linuxIntegrationProvider)?.applyCloseToTrayPolicy();
  await ref.read(windowsIntegrationProvider)?.applyCloseToTrayPolicy();
}

/// 托盘是否已注册（设置页展示降级状态）；非桌面为 null。
final desktopTrayReadyProvider = Provider<Future<bool>?>((ref) {
  return ref.watch(linuxIntegrationProvider)?.trayReady ??
      ref.watch(windowsIntegrationProvider)?.trayReady;
});

/// Android 集成（分享入口/通知点击/前台通知取消/电池引导）；
/// 非 Android 为 null。app.dart 监听本 provider 确保启动时接线。
final androidIntegrationProvider = Provider<AndroidIntegration?>((ref) {
  final platform = ref.watch(androidPlatformProvider);
  if (platform == null) return null;

  SharePayload? pendingShare;
  var permissionAsked = false;
  var batteryChecked = false;

  void deliverShare(SharePayload payload) {
    if (payload.files.isEmpty) return;
    if (ref.read(sessionProvider).value?.isBound != true) {
      // 未绑定时先存着，绑定成功后自动带入发送页，不丢分享。
      pendingShare = payload;
      return;
    }
    ref.read(sendProvider.notifier).addFiles(payload.files.cast<FileSource>());
    ref.read(navIndexProvider.notifier).select(1);
  }

  late final AndroidIntegration integration;

  Future<void> onBound() async {
    final pending = pendingShare;
    if (pending != null) {
      pendingShare = null;
      deliverShare(pending);
    }
    if (!permissionAsked) {
      permissionAsked = true;
      // 绑定后才申请通知权限；被拒只是没通知，功能不受影响。
      await ref.read(androidNotifierProvider)?.requestPermission();
    }
    if (!batteryChecked) {
      batteryChecked = true;
      await _maybeShowBatteryGuidance(ref, integration);
    }
  }

  integration = AndroidIntegration(
    platform: platform,
    shareIntent: AndroidShareIntent(platform),
    notifier: ref.watch(androidNotifierProvider)!,
    onShare: deliverShare,
    onNotificationTap: (payload) => ref
        .read(navIndexProvider.notifier)
        .select(navIndexForNotificationPayload(payload)),
    onTransferCancel: (taskId) {
      if (taskId.startsWith('download-')) {
        ref
            .read(serviceProvider)
            .cancelDownload(taskId.substring('download-'.length));
      } else {
        ref.read(sendProvider.notifier).cancel();
      }
    },
  );
  ref.listen(sessionProvider, (previous, next) {
    if (next.value?.isBound == true) unawaited(onBound());
  });
  if (ref.read(sessionProvider).value?.isBound == true) {
    scheduleMicrotask(() => unawaited(onBound()));
  }
  ref.onDispose(() => unawaited(integration.dispose()));
  unawaited(integration.start());
  return integration;
});

/// 电池优化白名单引导（只提示一次）：未加白名单时弹说明，
/// 用户点「去设置」拉起系统申请页；拒绝/关闭都不再打扰，
/// 设置页仍保留入口可随时去开。
Future<void> _maybeShowBatteryGuidance(
  Ref ref,
  AndroidIntegration integration,
) async {
  final storage = ref.read(secureStorageProvider);
  const flagKey = 'battery_guidance_shown';
  final bool alreadyShown;
  try {
    alreadyShown = await storage.read(flagKey) == '1';
  } catch (_) {
    return; // 安全存储暂时不可用时不打扰用户，下次启动再判断。
  }
  final ignoring = await integration.isIgnoringBatteryOptimizations();
  if (!shouldShowBatteryGuidance(
    isIgnoringBatteryOptimizations: ignoring,
    alreadyShown: alreadyShown,
  )) {
    return;
  }
  final context = appNavigatorKey.currentContext;
  if (context == null || !context.mounted) return;
  try {
    await storage.write(flagKey, '1');
  } catch (_) {
    // 标记写失败最多下次再提示一次，不阻塞本次引导。
  }
  if (!context.mounted) return;
  final goSettings = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('让后台传输更稳'),
      content: const Text(
        'Android 的电池优化可能在切到后台后中断文件传输。'
        '建议允许 RelayDrop 忽略电池优化；不允许也能正常使用，'
        '只是大文件传输时最好保持 App 在前台。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('以后再说'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('去设置'),
        ),
      ],
    ),
  );
  if (goSettings == true) {
    await integration.requestIgnoreBatteryOptimizations();
  }
}

/// 拖拽文件到窗口：加入发送列表并跳发送页（未绑定时忽略，
/// 发送状态在未绑定时会被重置，留着也没用）。
Future<void> _handleDroppedFiles(Ref ref, List<String> paths) async {
  if (ref.read(sessionProvider).value?.isBound != true) return;
  final files = <FileSource>[];
  for (final path in paths) {
    try {
      files.add(await LocalFileSource.fromPath(path));
    } catch (_) {
      // 拖入的是目录或已删除文件：跳过。
    }
  }
  if (files.isEmpty) return;
  ref.read(sendProvider.notifier).addFiles(files);
  ref.read(navIndexProvider.notifier).select(1);
}

/// 桌面设置页状态（Linux/Windows 共用）：接收目录、关窗到
/// 托盘、开机自启。底层存储按平台分开（LinuxSettingsStore /
/// WindowsSettingsStore），这里只暴露平台无关的字段。
final class DesktopUiState {
  const DesktopUiState({
    this.downloadDirectoryPath,
    this.closeToTray = true,
    this.silentStart = true,
    this.autostartEnabled = false,
    this.loaded = false,
  });

  final String? downloadDirectoryPath;
  final bool closeToTray;
  final bool silentStart;
  final bool autostartEnabled;
  final bool loaded;

  DesktopUiState copyWith({
    String? downloadDirectoryPath,
    bool clearDownloadDirectory = false,
    bool? closeToTray,
    bool? silentStart,
    bool? autostartEnabled,
    bool? loaded,
  }) {
    return DesktopUiState(
      downloadDirectoryPath: clearDownloadDirectory
          ? null
          : (downloadDirectoryPath ?? this.downloadDirectoryPath),
      closeToTray: closeToTray ?? this.closeToTray,
      silentStart: silentStart ?? this.silentStart,
      autostartEnabled: autostartEnabled ?? this.autostartEnabled,
      loaded: loaded ?? this.loaded,
    );
  }
}

final desktopUiProvider = NotifierProvider<DesktopUiNotifier, DesktopUiState>(
  DesktopUiNotifier.new,
);

final class DesktopUiNotifier extends Notifier<DesktopUiState> {
  Future<void>? _loading;

  @override
  DesktopUiState build() {
    if (_isDesktop) scheduleMicrotask(() => unawaited(_ensureLoaded()));
    return const DesktopUiState();
  }

  /// 首次加载只跑一次；开关切换前先等它完成，避免加载
  /// 读到的旧状态在用户切换后把新状态覆盖回去。
  Future<void> _ensureLoaded() => _loading ??= _load();

  Future<void> _load() async {
    final linuxStore = ref.read(linuxSettingsStoreProvider);
    final windowsStore = ref.read(windowsSettingsStoreProvider);
    if (linuxStore == null && windowsStore == null) return;
    final downloadDirectoryPath = linuxStore != null
        ? (await linuxStore.load()).downloadDirectoryPath
        : (await windowsStore!.load()).downloadDirectoryPath;
    final closeToTray = linuxStore != null
        ? (await linuxStore.load()).closeToTray
        : (await windowsStore!.load()).closeToTray;
    final silentStart = linuxStore != null
        ? (await linuxStore.load()).silentStart
        : (await windowsStore!.load()).silentStart;
    state = DesktopUiState(
      downloadDirectoryPath: downloadDirectoryPath,
      closeToTray: closeToTray,
      silentStart: silentStart,
      autostartEnabled: await ref.read(autostartProvider).isEnabled(),
      loaded: true,
    );
  }

  Future<void> setDownloadDirectory(String? path) async {
    await _ensureLoaded();
    final linuxStore = ref.read(linuxSettingsStoreProvider);
    final windowsStore = ref.read(windowsSettingsStoreProvider);
    if (linuxStore != null) {
      await linuxStore.update(
        (current) => path == null
            ? current.copyWith(clearDownloadDirectory: true)
            : current.copyWith(downloadDirectoryPath: path),
      );
    } else if (windowsStore != null) {
      await windowsStore.update(
        (current) => path == null
            ? current.copyWith(clearDownloadDirectory: true)
            : current.copyWith(downloadDirectoryPath: path),
      );
    } else {
      return;
    }
    state = state.copyWith(
      downloadDirectoryPath: path,
      clearDownloadDirectory: path == null,
      loaded: true,
    );
  }

  /// 弹系统目录选择器选接收目录；取消则不变。
  Future<void> pickDownloadDirectory() async {
    final picker = ref.read(filePickerProvider);
    final String? path;
    if (picker is LinuxPortalFilePicker) {
      path = await picker.pickDirectory();
    } else if (picker is WindowsFilePicker) {
      path = await picker.pickDirectory();
    } else {
      return;
    }
    if (path != null) await setDownloadDirectory(path);
  }

  Future<void> setCloseToTray(bool enabled) async {
    await _ensureLoaded();
    final linuxStore = ref.read(linuxSettingsStoreProvider);
    final windowsStore = ref.read(windowsSettingsStoreProvider);
    if (linuxStore != null) {
      await linuxStore.update((c) => c.copyWith(closeToTray: enabled));
    } else if (windowsStore != null) {
      await windowsStore.update((c) => c.copyWith(closeToTray: enabled));
    } else {
      return;
    }
    state = state.copyWith(closeToTray: enabled, loaded: true);
    await desktopApplyCloseToTrayPolicy(ref);
  }

  /// 静默启动开关：保存设置；自启已开启时重写自启项，
  /// 让 --hidden 参数立即生效/移除。
  Future<void> setSilentStart(bool enabled) async {
    await _ensureLoaded();
    final linuxStore = ref.read(linuxSettingsStoreProvider);
    final windowsStore = ref.read(windowsSettingsStoreProvider);
    if (linuxStore != null) {
      await linuxStore.update((c) => c.copyWith(silentStart: enabled));
    } else if (windowsStore != null) {
      await windowsStore.update((c) => c.copyWith(silentStart: enabled));
    } else {
      return;
    }
    state = state.copyWith(silentStart: enabled, loaded: true);
    final autostart = ref.read(autostartProvider);
    if (await autostart.isEnabled()) {
      await autostart.setEnabled(true);
    }
  }

  Future<void> setAutostart(bool enabled) async {
    await _ensureLoaded();
    await ref.read(autostartProvider).setEnabled(enabled);
    state = state.copyWith(
      autostartEnabled: await ref.read(autostartProvider).isEnabled(),
      loaded: true,
    );
  }
}

/// 传输执行层（生产为 isolate 版；测试可覆盖为进程内版）。
final transferRunnerProvider = Provider<TransferRunner>((ref) {
  final runner = IsolateTransferRunner(
    fallback: InProcessTransferRunner(
      httpClientFactory: ref.watch(httpClientFactoryProvider),
    ),
  );
  ref.onDispose(() => unawaited(runner.dispose()));
  return runner;
});

/// HTTP 客户端工厂（null = 协议客户端自建；测试注入假 HTTP 层）。
final httpClientFactoryProvider = Provider<http.Client Function()?>(
  (ref) => null,
);

/// 心跳间隔（协议建议 30 秒；测试可设 Duration.zero 关闭）。
final heartbeatIntervalProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 30),
);

/// 服务层单例。token 失效时回调会话 notifier 跳回绑定页。
final serviceProvider = Provider<RelayDropService>((ref) {
  return RelayDropService(
    storage: ref.watch(secureStorageProvider),
    runner: ref.watch(transferRunnerProvider),
    downloadDirectory: ref.watch(downloadDirectoryProvider),
    httpClientFactory: ref.watch(httpClientFactoryProvider),
    onUnauthorized: () =>
        unawaited(ref.read(sessionProvider.notifier).handleUnauthorized()),
    onConnectivityChanged: (online) =>
        ref.read(sessionProvider.notifier).markConnectivity(online),
  );
});

// ---- 主题 ----

/// 外观设置存储（主题模式 + 跟随系统主题色，全平台落盘）。
final appearanceSettingsStoreProvider = Provider<AppearanceSettingsStore>(
  (ref) => AppearanceSettingsStore(),
);

/// 外观设置页状态：加载完成前 loaded=false，设置页禁用开关，
/// 避免闪默认值、也避免切换被加载读到的旧状态覆盖回去。
final class AppearanceUiState {
  const AppearanceUiState({
    this.settings = const AppearanceSettings(),
    this.loaded = false,
  });

  final AppearanceSettings settings;
  final bool loaded;
}

final appearanceProvider =
    NotifierProvider<AppearanceNotifier, AppearanceUiState>(
      AppearanceNotifier.new,
    );

final class AppearanceNotifier extends Notifier<AppearanceUiState> {
  Future<void>? _loading;

  @override
  AppearanceUiState build() {
    scheduleMicrotask(() => unawaited(_ensureLoaded()));
    return const AppearanceUiState();
  }

  /// 首次加载只跑一次；切换前先等它完成（同桌面设置 PR #32）。
  Future<void> _ensureLoaded() => _loading ??= _load();

  Future<void> _load() async {
    final settings = await ref.read(appearanceSettingsStoreProvider).load();
    state = AppearanceUiState(settings: settings, loaded: true);
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    await _ensureLoaded();
    final next = await ref
        .read(appearanceSettingsStoreProvider)
        .update((c) => c.copyWith(themeMode: mode));
    state = AppearanceUiState(settings: next, loaded: true);
  }

  Future<void> setFollowSystemColor(bool value) async {
    await _ensureLoaded();
    final next = await ref
        .read(appearanceSettingsStoreProvider)
        .update((c) => c.copyWith(followSystemColor: value));
    state = AppearanceUiState(settings: next, loaded: true);
  }
}

final themeModeProvider = Provider<ThemeMode>(
  (ref) => ref.watch(appearanceProvider).settings.themeMode,
);

/// 是否跟随系统主题色（默认开；关掉用品牌色）。
final followSystemColorProvider = Provider<bool>(
  (ref) => ref.watch(appearanceProvider).settings.followSystemColor,
);

/// 系统强调色（Android 动态取色 / Linux 桌面强调色），取不到为 null。
final systemAccentColorProvider = FutureProvider<Color?>(
  (ref) => fetchSystemAccentColor(),
);

// ---- 导航 ----

final navIndexProvider = NotifierProvider<NavIndexNotifier, int>(
  NavIndexNotifier.new,
);

final class NavIndexNotifier extends Notifier<int> {
  @override
  int build() => 0;

  void select(int index) => state = index;
}

// ---- 会话（绑定状态 + 心跳） ----

final class SessionState {
  const SessionState({
    this.binding,
    this.serverInfo,
    this.offline = false,
    this.notice,
    this.realtimeConnected = false,
  });

  final BindingInfo? binding;
  final ServerInfo? serverInfo;

  /// 服务器暂时连不上（绑定仍有效，恢复后自动刷新）。
  final bool offline;

  /// 一次性提示（如凭证失效原因），绑定页展示。
  final String? notice;

  /// WebSocket 事件通道是否已连接（T10）。未连接时靠心跳轮询兜底，
  /// 功能不缺失，只是新文件提示延迟到下个心跳周期。
  final bool realtimeConnected;

  bool get isBound => binding != null;

  SessionState copyWith({
    BindingInfo? binding,
    ServerInfo? serverInfo,
    bool? offline,
    String? notice,
    bool clearNotice = false,
    bool? realtimeConnected,
  }) {
    return SessionState(
      binding: binding ?? this.binding,
      serverInfo: serverInfo ?? this.serverInfo,
      offline: offline ?? this.offline,
      notice: clearNotice ? null : (notice ?? this.notice),
      realtimeConnected: realtimeConnected ?? this.realtimeConnected,
    );
  }
}

final sessionProvider = AsyncNotifierProvider<SessionNotifier, SessionState>(
  SessionNotifier.new,
);

final class SessionNotifier extends AsyncNotifier<SessionState> {
  Timer? _heartbeatTimer;
  protocol.RelayDropEventClient? _eventClient;
  bool _realtimeUnsupported = false;
  StreamSubscription<protocol.EventConnectionState>? _eventStatesSub;
  Timer? _eventRefreshTimer;
  final Set<String> _pendingRefreshes = {};

  RelayDropService get _service => ref.read(serviceProvider);

  @override
  Future<SessionState> build() async {
    ref.onDispose(() {
      _heartbeatTimer?.cancel();
      _eventRefreshTimer?.cancel();
      unawaited(_stopEvents());
    });
    final binding = await _service.restore();
    if (binding == null) {
      return SessionState(notice: _service.restoreNotice);
    }
    _startHeartbeat();
    _startEvents();
    return SessionState(
      binding: binding,
      serverInfo: _service.serverInfo,
      offline: _service.restoreOffline,
    );
  }

  /// 任意请求成功/传输层失败都更新离线状态（服务层回调），
  /// 横幅不再只等心跳清除。恢复在线时顺带全量刷新对账。
  void markConnectivity(bool online) {
    final current = state.value;
    if (current == null || !current.isBound) return;
    if (online && current.offline) {
      state = AsyncData(current.copyWith(offline: false));
      unawaited(refreshAll());
    } else if (!online && !current.offline) {
      state = AsyncData(current.copyWith(offline: true));
    }
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    final interval = ref.read(heartbeatIntervalProvider);
    if (interval == Duration.zero) return;
    _heartbeatTimer = Timer.periodic(interval, (_) => unawaited(_heartbeat()));
  }

  Future<void> _heartbeat() async {
    if (!_service.isBound) return;
    try {
      final result = await _service.heartbeat();
      if (_eventClient == null && !_realtimeUnsupported) {
        // 离线恢复后 server-info 可能还没拉到：补拉并启动推送订阅。
        if (_service.serverInfo == null) {
          try {
            await _service.refreshServerInfo();
          } catch (_) {
            // 拉不到就继续轮询，下个心跳再试。
          }
        }
        _startEvents();
      }
      final pending = ref.read(inboxPendingCountProvider);
      ref
          .read(inboxPendingCountProvider.notifier)
          .set(result.inboxPendingCount);
      // 托盘计数 + 待接收数增加时发桌面通知（非桌面无操作）。
      unawaited(desktopUpdatePendingCount(ref, result.inboxPendingCount));
      if (result.inboxPendingCount > pending) {
        unawaited(desktopNotifyNewFiles(ref, result.inboxPendingCount));
      }
      // T08：Android 新文件通知（点开进收件箱）；权限被拒时静默。
      final androidNotifier = ref.read(androidNotifierProvider);
      if (androidNotifier != null && result.inboxPendingCount > pending) {
        unawaited(
          androidNotifier.show(
            NotificationRequest(
              id: 'inbox-pending',
              title: '有新文件待接收',
              body: '${result.inboxPendingCount} 个文件在收件箱等你接收',
              payload: 'inbox',
            ),
          ),
        );
      }
      final current = state.value;
      if (current != null && current.offline) {
        markConnectivity(true);
      } else if (_eventClient?.isConnected != true) {
        // 轮询兜底（T10）：WebSocket 未连接（服务端不支持/断线退避中）
        // 时，每个心跳周期全量刷新，保证新文件与设备状态最终可见。
        await refreshAll();
      } else if (result.inboxPendingCount != pending) {
        // 已连接但待收数对不上（疑似漏事件）：刷新收件箱对账。
        await ref.read(inboxProvider.notifier).refresh();
      }
    } catch (error) {
      if (isUnauthorizedError(error)) return; // 回调已处理跳绑定页
      markConnectivity(false);
    }
  }

  /// 绑定（或重新绑定）。失败抛错，UI 显示 [userMessageForError]。
  Future<void> bind({
    required String serverUrl,
    required String username,
    required String password,
    required String deviceName,
  }) async {
    final binding = await _service.bind(
      serverUrl: serverUrl,
      username: username,
      password: password,
      deviceName: deviceName,
    );
    state = AsyncData(
      SessionState(binding: binding, serverInfo: _service.serverInfo),
    );
    _startHeartbeat();
    _startEvents();
    await refreshAll();
  }

  /// 解绑本机。服务器不可达时抛错，UI 可询问是否只清本地。
  Future<void> unbind({bool localOnly = false}) async {
    await _stopEvents();
    await _service.unbind(localOnly: localOnly);
    _heartbeatTimer?.cancel();
    ref.read(inboxPendingCountProvider.notifier).set(0);
    state = const AsyncData(SessionState(notice: '已解绑本机。'));
  }

  /// token 失效：清本地凭证并跳回绑定页（app.dart 按状态切换首页）。
  Future<void> handleUnauthorized() async {
    final current = state.value;
    if (current == null || !current.isBound) return;
    _heartbeatTimer?.cancel();
    await _stopEvents();
    await _service.clearLocalSession();
    ref.read(inboxPendingCountProvider.notifier).set(0);
    state = const AsyncData(SessionState(notice: '本机凭证已失效（可能已被解绑），请重新绑定。'));
  }

  // ---- WebSocket 事件订阅（T10） ----
  // 事件只做提示：收到事件后刷新对应列表，权威状态以 REST 为准；
  // 连接建立/重连/丢帧时全量对账。刷新做 300ms 合并，
  // 避免事件突发时连环请求。

  void _startEvents() {
    _realtimeUnsupported = false;
    unawaited(_stopEvents());
    final client = _service.createEventClient(
      onEvent: _onRealtimeEvent,
      onReconcile: (_) async => _scheduleRefresh({'devices', 'inbox', 'sent'}),
    );
    _eventClient = client;
    if (client == null) {
      // 服务端不支持推送时不再重试（信息未知时心跳会再试）；
      // 无论哪种都由心跳轮询兜底。
      _realtimeUnsupported = _service.serverInfo?.websocketEnabled == false;
      return;
    }
    _eventStatesSub = client.states.listen((connectionState) {
      final current = state.value;
      if (current == null) return;
      final connected =
          connectionState == protocol.EventConnectionState.connected;
      if (current.realtimeConnected != connected) {
        state = AsyncData(current.copyWith(realtimeConnected: connected));
      }
    });
    client.start();
  }

  Future<void> _stopEvents() async {
    // 先同步捕获并摘除引用：_startEvents 会紧接着装新客户端，
    // 本函数的 await 之后不能误停新客户端。
    final client = _eventClient;
    _eventClient = null;
    final sub = _eventStatesSub;
    _eventStatesSub = null;
    _eventRefreshTimer?.cancel();
    _eventRefreshTimer = null;
    _pendingRefreshes.clear();
    await sub?.cancel();
    await client?.stop();
  }

  void _onRealtimeEvent(protocol.RelayDropEvent event) {
    switch (event.type) {
      case protocol.RelayDropEventType.transferReady:
        _scheduleRefresh({'inbox'});
      case protocol.RelayDropEventType.transferUpdated:
      case protocol.RelayDropEventType.transferFinished:
        _scheduleRefresh({'inbox', 'sent'});
      case protocol.RelayDropEventType.deviceOnline:
      case protocol.RelayDropEventType.deviceOffline:
        _scheduleRefresh({'devices'});
      case protocol.RelayDropEventType.deviceRevoked:
        // 解绑会取消涉及该设备的未完成传输，全部刷新。
        _scheduleRefresh({'devices', 'inbox', 'sent'});
      default:
        break; // hello/pong/未知事件不直接刷新（hello 走对账回调）
    }
  }

  void _scheduleRefresh(Set<String> targets) {
    _pendingRefreshes.addAll(targets);
    _eventRefreshTimer?.cancel();
    _eventRefreshTimer = Timer(const Duration(milliseconds: 300), () {
      final pending = Set<String>.of(_pendingRefreshes);
      _pendingRefreshes.clear();
      if (pending.contains('devices')) {
        unawaited(ref.read(devicesProvider.notifier).refresh());
      }
      if (pending.contains('inbox')) {
        unawaited(ref.read(inboxProvider.notifier).refresh());
      }
      if (pending.contains('sent')) {
        unawaited(ref.read(sentProvider.notifier).refresh());
      }
    });
  }

  /// 刷新全部数据页（绑定成功、离线恢复后调用）。
  Future<void> refreshAll() async {
    await Future.wait([
      ref.read(devicesProvider.notifier).refresh(),
      ref.read(inboxProvider.notifier).refresh(),
      ref.read(sentProvider.notifier).refresh(),
    ]);
  }
}

/// 收件箱待接收（ready）数量，导航角标用。
/// 来源：心跳 inbox_pending_count 与收件箱刷新，两者取最新。
final inboxPendingCountProvider = NotifierProvider<PendingCountNotifier, int>(
  PendingCountNotifier.new,
);

final class PendingCountNotifier extends Notifier<int> {
  @override
  int build() => 0;

  void set(int count) => state = count;
}

// ---- 列表页通用状态 ----

final class ListPageState<T> {
  const ListPageState({
    this.items = const [],
    this.loading = false,
    this.errorMessage,
    this.hasLoaded = false,
  });

  final List<T> items;
  final bool loading;

  /// 最近一次刷新失败的文案（有旧数据时页面顶部横幅展示）。
  final String? errorMessage;
  final bool hasLoaded;
}

/// 设备/收件箱/发件记录共用的加载逻辑：会话绑定后自动首拉，
/// 下拉刷新保留旧数据，失败给文案不清空列表。
abstract class _ListNotifier<T> extends Notifier<ListPageState<T>> {
  List<T> _items = const [];
  bool _loading = false;
  bool _refreshQueued = false;
  String? _errorMessage;
  bool _hasLoaded = false;
  String? _loadedBindingId;

  Future<List<T>> fetch(RelayDropService service);

  void onLoaded(List<T> items) {}

  ListPageState<T> _snapshot() => ListPageState<T>(
    items: _items,
    loading: _loading,
    errorMessage: _errorMessage,
    hasLoaded: _hasLoaded,
  );

  @override
  ListPageState<T> build() {
    final session = ref.watch(sessionProvider).value;
    final bindingId = session?.binding?.deviceId;
    if (bindingId == null) {
      _items = const [];
      _hasLoaded = false;
      _loadedBindingId = null;
      _errorMessage = null;
    } else if (_loadedBindingId != bindingId && !_loading) {
      _loadedBindingId = bindingId;
      scheduleMicrotask(() => unawaited(refresh()));
    }
    return _snapshot();
  }

  Future<void> refresh() async {
    final service = ref.read(serviceProvider);
    if (!service.isBound) return;
    if (_loading) {
      // 刷新进行中又收到事件：排队再刷一次，避免漏掉最新状态。
      _refreshQueued = true;
      return;
    }
    _loading = true;
    state = _snapshot();
    try {
      _items = await fetch(service);
      _errorMessage = null;
      _hasLoaded = true;
      onLoaded(_items);
    } catch (error) {
      _errorMessage = userMessageForError(error);
      _hasLoaded = true;
    } finally {
      _loading = false;
      state = _snapshot();
      if (_refreshQueued) {
        _refreshQueued = false;
        scheduleMicrotask(() => unawaited(refresh()));
      }
    }
  }
}

// ---- 设备 ----

final devicesProvider =
    NotifierProvider<DevicesNotifier, ListPageState<Device>>(
      DevicesNotifier.new,
    );

final class DevicesNotifier extends _ListNotifier<Device> {
  @override
  Future<List<Device>> fetch(RelayDropService service) => service.devices();

  /// 远程解绑其他设备后刷新列表。
  Future<void> unbindDevice(String deviceId) async {
    await ref.read(serviceProvider).unbindDevice(deviceId);
    await refresh();
  }
}

// ---- 收件箱 ----

final inboxProvider = NotifierProvider<InboxNotifier, ListPageState<Transfer>>(
  InboxNotifier.new,
);

final class InboxNotifier extends _ListNotifier<Transfer> {
  @override
  Future<List<Transfer>> fetch(RelayDropService service) => service.inbox();

  @override
  void onLoaded(List<Transfer> items) {
    final ready = items.where((t) => t.status == TransferStatus.ready).length;
    scheduleMicrotask(() {
      ref.read(inboxPendingCountProvider.notifier).set(ready);
      unawaited(desktopUpdatePendingCount(ref, ready));
    });
  }

  /// 拒收（仅 ready）：成功后刷新收件箱与角标。
  Future<void> reject(String transferId) async {
    await ref.read(serviceProvider).reject(transferId);
    await refresh();
  }

  /// 接受并下载：进度写入 [downloadProgressProvider]，
  /// 页面切换不中断；完成（校验+ack）后刷新收件箱。
  /// 返回保存结果供 UI 提示；失败抛错供 UI 显示文案并保留重试入口。
  Future<DownloadOutcome> acceptAndDownload(Transfer transfer) async {
    final progressNotifier = ref.read(downloadProgressProvider.notifier);
    progressNotifier.set(
      transfer.id,
      const DownloadUiState(phase: TransferPhase.downloading),
    );
    // T08：Android 接收期间前台服务保活 + 进度通知。
    final lease = await ref
        .read(androidBackgroundKeeperProvider)
        ?.acquireForTask(
          taskId: 'download-${transfer.id}',
          reason: '正在接收文件',
          payload: 'inbox',
        );
    try {
      final rawOutcome = await ref
          .read(serviceProvider)
          .acceptAndDownload(
            transfer: transfer,
            onProgress: (progress) {
              progressNotifier.set(
                transfer.id,
                DownloadUiState(
                  phase: progress.phase,
                  fraction: progress.fraction,
                  transferredBytes: progress.transferredBytes,
                  totalBytes: progress.totalBytes,
                  currentFileName: progress.currentFileName,
                ),
              );
              unawaited(
                lease?.update(
                  title: '正在接收文件',
                  body: progress.currentFileName ?? '下载中…',
                  percent: notificationProgressPercent(progress.fraction),
                  payload: 'inbox',
                ),
              );
            },
          );
      // Android：暂存文件发布到下载/RelayDrop（失败保留暂存文件，
      // 不把已 ack 的下载报成失败）。
      final outcome = await _publishAndroidDownloads(ref, rawOutcome);
      progressNotifier.remove(transfer.id);
      unawaited(
        desktopNotifyDownloadCompleted(
          ref,
          '已保存 ${outcome.savedFileNames.join('、')} 到 ${outcome.directoryPath}',
        ),
      );
      final androidNotifier = ref.read(androidNotifierProvider);
      if (androidNotifier != null) {
        unawaited(
          androidNotifier.show(
            NotificationRequest(
              id: 'download-complete-${transfer.id}',
              title: '接收完成',
              body:
                  '已保存 ${outcome.savedFileNames.join('、')} 到 ${outcome.directoryPath}',
              payload: 'inbox',
            ),
          ),
        );
      }
      await refresh();
      return outcome;
    } catch (error) {
      progressNotifier.set(
        transfer.id,
        DownloadUiState(
          phase: TransferPhase.failed,
          errorMessage: userMessageForError(error),
          cancelled: error is TransferCancelledException,
        ),
      );
      final androidNotifier = ref.read(androidNotifierProvider);
      if (androidNotifier != null && error is! TransferCancelledException) {
        unawaited(
          androidNotifier.show(
            NotificationRequest(
              id: 'download-failed-${transfer.id}',
              title: '接收失败',
              body: userMessageForError(error),
              payload: 'inbox',
            ),
          ),
        );
      }
      await refresh();
      rethrow;
    } finally {
      await lease?.release();
    }
  }

  void cancelDownload(String transferId) =>
      ref.read(serviceProvider).cancelDownload(transferId);
}

/// 单笔收件下载的 UI 状态（进度/失败/取消），按 transferId 索引。
final class DownloadUiState {
  const DownloadUiState({
    required this.phase,
    this.fraction,
    this.transferredBytes = 0,
    this.totalBytes = 0,
    this.currentFileName,
    this.errorMessage,
    this.cancelled = false,
  });

  final TransferPhase phase;
  final double? fraction;
  final int transferredBytes;
  final int totalBytes;
  final String? currentFileName;
  final String? errorMessage;
  final bool cancelled;

  bool get isActive =>
      phase == TransferPhase.downloading ||
      phase == TransferPhase.verifying ||
      phase == TransferPhase.acknowledging ||
      phase == TransferPhase.queued;
}

/// Android 下载发布：把暂存目录里已校验的文件逐个流式发布到
/// 下载/RelayDrop 并删除暂存副本。任一文件发布失败时保留其
/// 暂存文件、位置说明回退暂存目录，用户仍能找回文件。
Future<DownloadOutcome> _publishAndroidDownloads(
  Ref ref,
  DownloadOutcome outcome,
) async {
  final publisher = ref.read(androidDownloadPublisherProvider);
  if (publisher == null) return outcome;
  final saved = <String>[];
  var allPublished = true;
  for (final name in outcome.savedFileNames) {
    final staging = File('${outcome.directoryPath}/$name');
    try {
      final published = await publisher.publish(path: staging.path, name: name);
      saved.add(published.name);
      if (await staging.exists()) await staging.delete();
    } catch (_) {
      allPublished = false;
      saved.add(name);
    }
  }
  return DownloadOutcome(
    savedFileNames: saved,
    directoryPath: allPublished ? '下载/RelayDrop' : outcome.directoryPath,
  );
}

final downloadProgressProvider =
    NotifierProvider<DownloadProgressNotifier, Map<String, DownloadUiState>>(
      DownloadProgressNotifier.new,
    );

final class DownloadProgressNotifier
    extends Notifier<Map<String, DownloadUiState>> {
  @override
  Map<String, DownloadUiState> build() => const {};

  void set(String transferId, DownloadUiState value) {
    state = {...state, transferId: value};
  }

  void remove(String transferId) {
    state = {...state}..remove(transferId);
  }
}

// ---- 发件记录 ----

final sentProvider = NotifierProvider<SentNotifier, ListPageState<Transfer>>(
  SentNotifier.new,
);

final class SentNotifier extends _ListNotifier<Transfer> {
  @override
  Future<List<Transfer>> fetch(RelayDropService service) =>
      service.sentTransfers();

  /// 取消自己发出的传输（uploading/ready）后刷新。
  Future<void> cancel(String transferId) async {
    await ref.read(serviceProvider).cancelSent(transferId);
    await refresh();
  }
}

// ---- 发送页状态 ----

final class SendState {
  const SendState({
    this.recipientDeviceId,
    this.files = const [],
    this.progress,
    this.phase,
    this.sending = false,
    this.cancelling = false,
    this.done = false,
    this.errorMessage,
    this.successMessage,
    this.transferId,
    this.resumeTransferId,
    this.pendingNotice,
  });

  final String? recipientDeviceId;
  final List<FileSource> files;

  /// null = 未开始；0.0–1.0 = 进度。
  final double? progress;
  final TransferPhase? phase;
  final bool sending;

  /// 已点取消、等待任务真正停下（UI 立即反馈）。
  final bool cancelling;
  final bool done;
  final String? errorMessage;

  /// 发送成功后的短暂提示（几秒后自动消失，详情看记录页）。
  final String? successMessage;

  /// 服务端传输 ID（创建后有值，失败重试靠它续传）。
  final String? transferId;

  /// 待续传的传输 ID（上次失败/进程重启恢复）。
  final String? resumeTransferId;

  /// 续传恢复提示文案。
  final String? pendingNotice;

  int get totalSize => files.fold<int>(0, (sum, f) => sum + f.size);

  bool get canSend => recipientDeviceId != null && files.isNotEmpty && !sending;

  bool get canRetry =>
      !sending &&
      errorMessage != null &&
      recipientDeviceId != null &&
      files.isNotEmpty;

  SendState copyWith({
    String? recipientDeviceId,
    List<FileSource>? files,
    double? progress,
    TransferPhase? phase,
    bool? sending,
    bool? cancelling,
    bool? done,
    String? errorMessage,
    String? successMessage,
    String? transferId,
    String? resumeTransferId,
    String? pendingNotice,
    bool clearProgress = false,
    bool clearError = false,
    bool clearSuccess = false,
    bool clearResume = false,
  }) {
    return SendState(
      recipientDeviceId: recipientDeviceId ?? this.recipientDeviceId,
      files: files ?? this.files,
      progress: clearProgress ? null : (progress ?? this.progress),
      phase: clearProgress ? null : (phase ?? this.phase),
      sending: sending ?? this.sending,
      cancelling: cancelling ?? this.cancelling,
      done: done ?? this.done,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      successMessage: clearSuccess
          ? null
          : (successMessage ?? this.successMessage),
      transferId: transferId ?? this.transferId,
      resumeTransferId: clearResume
          ? null
          : (resumeTransferId ?? this.resumeTransferId),
      pendingNotice: clearResume ? null : (pendingNotice ?? this.pendingNotice),
    );
  }
}

final sendProvider = NotifierProvider<SendNotifier, SendState>(
  SendNotifier.new,
);

final class SendNotifier extends Notifier<SendState> {
  String? _taskId;
  bool _pendingChecked = false;
  Timer? _successTimer;

  @override
  SendState build() {
    final session = ref.watch(sessionProvider).value;
    if (session?.isBound == true && !_pendingChecked) {
      _pendingChecked = true;
      scheduleMicrotask(() => unawaited(_restorePending()));
    }
    if (session?.isBound != true) {
      _pendingChecked = false;
      return const SendState();
    }
    return stateOrNull ?? const SendState();
  }

  /// 进程重启后恢复未完成上传：文件还在就预填发送页可一键续传。
  Future<void> _restorePending() async {
    if (state.files.isNotEmpty || state.sending) return;
    final pending = await ref.read(serviceProvider).pendingUpload();
    if (pending == null || pending.filePaths.isEmpty) return;
    final files = <FileSource>[];
    for (final path in pending.filePaths) {
      try {
        files.add(await LocalFileSource.fromPath(path));
      } catch (_) {
        // 原文件已不在：凭据无用，清掉并提示重新发送。
        await ref.read(serviceProvider).discardPendingUpload();
        state = state.copyWith(
          pendingNotice: '上次未发送完的文件已不在原位置，已放弃续传，请重新选择文件发送。',
        );
        return;
      }
    }
    state = state.copyWith(
      recipientDeviceId: pending.recipientDeviceId,
      files: files,
      resumeTransferId: pending.transferId,
      transferId: pending.transferId,
      pendingNotice: '检测到上次未发送完的传输，点「继续发送」只补传缺失的部分。',
    );
  }

  void selectRecipient(String deviceId) {
    if (state.sending) return;
    state = state.copyWith(
      recipientDeviceId: deviceId,
      done: false,
      clearError: true,
      clearSuccess: true,
      clearResume: deviceId != state.recipientDeviceId,
    );
  }

  void addFiles(List<FileSource> picked) {
    if (picked.isEmpty || state.sending) return;
    state = state.copyWith(
      files: [...state.files, ...picked],
      done: false,
      clearProgress: true,
      clearError: true,
      clearSuccess: true,
      clearResume: true,
    );
  }

  void removeFile(FileSource file) {
    if (state.sending) return;
    state = state.copyWith(
      files: state.files.where((f) => !identical(f, file)).toList(),
      done: false,
      clearSuccess: true,
      clearResume: true,
    );
  }

  /// 开始/重试/续传发送。进度回调更新状态，页面切换不中断
  /// （执行在传输 isolate，状态在本 notifier）。
  Future<void> start({String? message}) async {
    if (!state.canSend && !state.canRetry) return;
    final service = ref.read(serviceProvider);
    final taskId = service.newSendTaskId();
    _taskId = taskId;
    // 只认 resumeTransferId：transferId 在发送成功后仍保留，
    // 拿它续传会把已结束的传输当成功/失效，第二次发送发不出去。
    final resumeId = state.resumeTransferId;
    _successTimer?.cancel();
    state = state.copyWith(
      sending: true,
      cancelling: false,
      done: false,
      progress: 0,
      phase: TransferPhase.hashing,
      clearError: true,
      clearSuccess: true,
    );
    // T08：Android 发送期间前台服务保活 + 进度通知。
    final lease = await ref
        .read(androidBackgroundKeeperProvider)
        ?.acquireForTask(
          taskId: taskId,
          reason: '正在发送 ${state.files.length} 个文件',
          payload: 'send',
        );
    try {
      await service.send(
        taskId: taskId,
        recipientDeviceId: state.recipientDeviceId!,
        files: state.files,
        message: message,
        resumeTransferId: resumeId,
        onProgress: (progress) {
          if (_taskId != taskId) return;
          state = state.copyWith(
            progress: progress.fraction,
            phase: progress.phase,
            transferId: progress.transferId,
          );
          unawaited(
            lease?.update(
              title: '正在发送文件',
              body: progress.currentFileName ?? '上传中…',
              percent: notificationProgressPercent(progress.fraction),
              payload: 'send',
            ),
          );
        },
        onTransferCreated: (transferId) {
          if (_taskId != taskId) return;
          state = state.copyWith(
            transferId: transferId,
            resumeTransferId: transferId,
          );
        },
      );
      // 成功即清空已选文件与进度区：状态详情去记录页看，
      // 发送页只留一条短暂提示，避免进度条长期占位、
      // 也避免同一批文件被误点再发一次（Linux 本地文件此前不清）。
      final sentFiles = state.files;
      state = state.copyWith(
        sending: false,
        cancelling: false,
        done: true,
        files: const [],
        clearProgress: true,
        clearResume: true,
        successMessage: '已发送，等待对方接收。接收状态可在「记录」页查看。',
      );
      _successTimer?.cancel();
      _successTimer = Timer(const Duration(seconds: 5), () {
        if (state.done && state.successMessage != null) {
          state = state.copyWith(done: false, clearSuccess: true);
        }
      });
      unawaited(desktopNotifySendCompleted(ref));
      final androidNotifier = ref.read(androidNotifierProvider);
      if (androidNotifier != null) {
        unawaited(
          androidNotifier.show(
            NotificationRequest(
              id: 'send-complete-$taskId',
              title: '发送完成',
              body: '文件已送达服务器，等待对方接收',
              payload: 'sent',
            ),
          ),
        );
      }
      // 分享/SAF 的 incoming 副本发送成功后删除并移出列表，
      // 不占空间、也不会留下指向已删副本的重发入口；
      // 用户自己路径的文件不在 incoming 目录，不受影响。
      final incomingCopies = [
        for (final file in sentFiles)
          if (file is LocalFileSource && isIncomingCachePath(file.path)) file,
      ];
      if (incomingCopies.isNotEmpty) {
        for (final file in incomingCopies) {
          unawaited(
            File(file.path).delete().catchError((_) => File(file.path)),
          );
        }
      }
      await ref.read(sentProvider.notifier).refresh();
    } catch (error) {
      final cancelled = error is TransferCancelledException;
      state = state.copyWith(
        sending: false,
        cancelling: false,
        done: false,
        errorMessage: cancelled
            ? '已取消发送，服务器暂存已清理。'
            : userMessageForError(error),
        clearProgress: cancelled,
        clearResume: cancelled,
      );
      final androidNotifier = ref.read(androidNotifierProvider);
      if (androidNotifier != null && !cancelled) {
        unawaited(
          androidNotifier.show(
            NotificationRequest(
              id: 'send-failed-$taskId',
              title: '发送失败',
              body: userMessageForError(error),
              payload: 'send',
            ),
          ),
        );
      }
      await ref.read(sentProvider.notifier).refresh();
    } finally {
      await lease?.release();
      if (_taskId == taskId) _taskId = null;
    }
  }

  void cancel() {
    final taskId = _taskId;
    if (taskId == null || state.cancelling) return;
    // 立即给 UI 反馈；runner 关闭任务连接打断在途请求。
    state = state.copyWith(cancelling: true);
    ref.read(serviceProvider).cancelTask(taskId);
  }

  /// 放弃续传凭据并取消服务端未完成传输。
  Future<void> discardPending() async {
    await ref.read(serviceProvider).discardPendingUpload();
    state = state.copyWith(clearResume: true, clearError: true);
  }
}
