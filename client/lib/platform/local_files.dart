/// 通用/平台默认的本地文件实现（纯 dart:io，不依赖 Flutter，
/// 因此能在传输 isolate 里直接使用）。
///
/// T07 先用这套打通闭环，细化留给 T08/T09：
/// - 文件选择：路径填写式选择器（见 default_platform.dart），
///   T08 换 Android SAF、T09 换 Linux 原生对话框/拖拽；
/// - token 存储：应用私有目录 0600 文件，T08/T09 换系统安全存储；
/// - 下载落盘：默认下载目录下的 RelayDrop 子目录 + .part 残片续传，
///   T08/T09 再接 MediaStore / 接收目录设置。
library;

import 'dart:convert';
import 'dart:io';

import 'package:core_domain/core_domain.dart' as domain;
import 'package:core_transfer/core_transfer.dart' as transfer;
import 'package:platform_api/platform_api.dart' as platform;

/// 当前运行平台 → 协议 device.platform（绑定时上报）。
/// 这是 composition/platform 层的探测，不是业务代码里的平台分支。
domain.DevicePlatform detectDevicePlatform() {
  if (Platform.isAndroid) return domain.DevicePlatform.android;
  if (Platform.isLinux) return domain.DevicePlatform.linux;
  if (Platform.isWindows) return domain.DevicePlatform.windows;
  if (Platform.isMacOS) return domain.DevicePlatform.macos;
  if (Platform.isIOS) return domain.DevicePlatform.ios;
  return domain.DevicePlatform.unknown;
}

/// 绑定页的默认设备名：桌面用主机名，手机给一个可改的占位名
/// （T08 接入机型名后替换）。
String defaultDeviceName() {
  final hostname = Platform.localHostname.trim();
  if (hostname.isNotEmpty && hostname != 'localhost') return hostname;
  return switch (detectDevicePlatform()) {
    domain.DevicePlatform.android => 'Android 手机',
    domain.DevicePlatform.linux => 'Linux 电脑',
    _ => '我的设备',
  };
}

/// 按扩展名猜 MIME（猜不到为 null，服务端按 octet-stream 处理）。
String? guessMimeType(String name) {
  final dot = name.lastIndexOf('.');
  if (dot < 0) return null;
  return switch (name.substring(dot + 1).toLowerCase()) {
    'jpg' || 'jpeg' => 'image/jpeg',
    'png' => 'image/png',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'heic' => 'image/heic',
    'mp4' => 'video/mp4',
    'mov' => 'video/quicktime',
    'mp3' => 'audio/mpeg',
    'wav' => 'audio/wav',
    'pdf' => 'application/pdf',
    'txt' || 'log' || 'md' => 'text/plain',
    'json' => 'application/json',
    'zip' => 'application/zip',
    'gz' => 'application/gzip',
    'tar' => 'application/x-tar',
    _ => null,
  };
}

/// 本地文件来源：同时满足 core_domain 与 platform_api 的 FileSource
/// （两者形状一致），流式读取、每次 openRead 都是新流。
/// [path] 只存在于平台层边界，核心层只看到 name/size/mime/字节流。
final class LocalFileSource implements domain.FileSource, platform.FileSource {
  LocalFileSource({required this.path, required this.size, String? name})
      : name = name ?? _basename(path),
        mime = guessMimeType(name ?? _basename(path));

  /// 从路径构造（校验存在且为普通文件，大小取文件系统值）。
  static Future<LocalFileSource> fromPath(String path) async {
    final file = File(path);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw ArgumentError('不是可读文件：$path');
    }
    return LocalFileSource(path: path, size: stat.size);
  }

  final String path;

  @override
  final String name;

  @override
  final int size;

  @override
  final String? mime;

  @override
  Stream<List<int>> openRead() => File(path).openRead();

  static String _basename(String path) {
    final normalized = path.replaceAll('\\', '/');
    final cut = normalized.lastIndexOf('/');
    return cut >= 0 ? normalized.substring(cut + 1) : normalized;
  }
}

/// 应用私有目录文件版 [platform.SecureStorage]。
///
/// 全部键值存一个 JSON 文件，原子写（临时文件 + rename），
/// POSIX 上尽力 chmod 0600、目录 0700。注意：这不是系统钥匙串，
/// 只是 T07 的通用默认实现；T08/T09 必须换成 Android Keystore /
/// Linux Secret Service 后再面向真实用户分发。
final class FileSecureStorage implements platform.SecureStorage {
  FileSecureStorage({required Future<Directory> Function() directoryResolver})
      : _directoryResolver = directoryResolver;

  final Future<Directory> Function() _directoryResolver;

  Map<String, String>? _cache;
  File? _resolvedFile;
  Future<void> _queue = Future<void>.value();

  Future<File> _file() async {
    final resolved = _resolvedFile;
    if (resolved != null) return resolved;
    final dir = await _directoryResolver();
    await dir.create(recursive: true);
    await _chmod(dir.path, '700');
    return _resolvedFile = File('${dir.path}/secure_storage.json');
  }

  Future<Map<String, String>> _load() async {
    final cached = _cache;
    if (cached != null) return cached;
    final file = await _file();
    var values = <String, String>{};
    if (await file.exists()) {
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map) {
          values = {
            for (final entry in decoded.entries)
              if (entry.value is String)
                entry.key.toString(): entry.value as String,
          };
        }
      } on FormatException {
        // 文件损坏时按空存储处理（用户重新绑定即可），不崩溃。
        values = {};
      }
    }
    return _cache = values;
  }

  Future<void> _persist() async {
    final file = await _file();
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(_cache ?? {}), flush: true);
    await _chmod(tmp.path, '600');
    await tmp.rename(file.path);
    await _chmod(file.path, '600');
  }

  /// 串行化读写，避免并发写互相覆盖。
  Future<T> _serialized<T>(Future<T> Function() action) {
    final result = _queue.then((_) => action());
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  @override
  Future<String?> read(String key) =>
      _serialized(() async => (await _load())[key]);

  @override
  Future<void> write(String key, String value) => _serialized(() async {
        (await _load())[key] = value;
        await _persist();
      });

  @override
  Future<void> delete(String key) => _serialized(() async {
        if ((await _load()).remove(key) != null) await _persist();
      });

  Future<void> _chmod(String path, String mode) async {
    if (Platform.isWindows) return;
    try {
      await Process.run('chmod', [mode, path]);
    } on ProcessException {
      // 尽力而为：Android 等环境可能没有 chmod，应用私有目录本身已隔离。
    }
  }
}

/// 下载落盘：默认目录下的确定性 .part 残片 + 完成后改名去重。
///
/// 残片名含 fileId，同一文件重试/重启后仍指向同一残片，
/// 引擎据残片长度 Range 续传；哈希校验与 ack 都成功后
/// [finalize] 才改成展示名（重名自动加「 (1)」后缀），
/// 避免半成品被误认成完整文件。
final class DirectoryDownloadSink implements transfer.DownloadSink {
  DirectoryDownloadSink({
    required this.directory,
    required this.transferId,
    required this.spec,
  });

  final Directory directory;
  final String transferId;
  final transfer.DownloadFileSpec spec;

  RandomAccessFile? _handle;

  String get _safeName =>
      domain.sanitizeDisplayFileName(spec.name) ?? 'download';

  /// 残片文件（续传依据）。
  File get partFile => File('${directory.path}/.$_safeName.${spec.id}.part');

  @override
  Future<int> length() async {
    final file = partFile;
    return await file.exists() ? file.length() : 0;
  }

  Future<RandomAccessFile> _open() async {
    await directory.create(recursive: true);
    return _handle ??= await partFile.open(mode: FileMode.append);
  }

  @override
  Future<void> append(List<int> bytes) async {
    final handle = await _open();
    await handle.writeFrom(bytes);
  }

  @override
  Future<void> flush() async => _handle?.flush();

  @override
  Future<void> close() async {
    final handle = _handle;
    _handle = null;
    await handle?.close();
  }

  @override
  Stream<List<int>> openRead() async* {
    final file = partFile;
    if (await file.exists()) yield* file.openRead();
  }

  @override
  Future<void> truncate(int length) async {
    await close();
    await directory.create(recursive: true);
    final handle = await partFile.open(mode: FileMode.append);
    try {
      await handle.truncate(length);
      await handle.flush();
    } finally {
      await handle.close();
    }
  }

  /// 下载+校验+ack 全部成功后调用：残片改名为最终展示名，
  /// 返回最终文件名（供 UI 提示保存位置）。
  Future<String> finalize() async {
    await close();
    await directory.create(recursive: true);
    final target = await _deduplicatedTarget();
    if (await partFile.exists()) {
      await partFile.rename(target.path);
    } else if (spec.size == 0) {
      // 空文件引擎可能从未 append，残片不存在：补一个空文件。
      await target.create();
    }
    return _basenameOf(target.path);
  }

  Future<File> _deduplicatedTarget() async {
    final name = _safeName;
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    var candidate = File('${directory.path}/$name');
    var counter = 1;
    while (await candidate.exists()) {
      candidate = File('${directory.path}/$stem ($counter)$ext');
      counter++;
    }
    return candidate;
  }

  static String _basenameOf(String path) =>
      path.substring(path.lastIndexOf('/') + 1);
}
