/// Android 文件入口与落盘（T08 要求 1、3）。
///
/// - [AndroidFilePicker]：SAF 系统选择器（ACTION_OPEN_DOCUMENT），
///   Kotlin 侧把选中文件流式落到受控 incoming 目录后返回路径；
/// - [AndroidShareIntent]：分享 Intent（冷启动 + 运行中）；
/// - [AndroidDownloadPublisher]：把已校验的暂存文件流式发布到
///   用户可见的「下载/RelayDrop」（MediaStore，重名自动去重）；
/// - [AndroidDownloadSink]：platform_api 的 DownloadSink 适配，
///   暂存文件流式写入、complete 时发布、abort 时清理。
///
/// 主接收流程（transfer_runner 的 .part 续传 + 哈希校验 + ack）
/// 仍写应用私有暂存目录，全部成功后由 providers 调 publisher
/// 发布——这样续传残片不暴露给用户，发布失败时文件仍在暂存
/// 目录可找回，不会因发布问题把已 ack 的下载报成失败。
library;

import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:platform_api/platform_api.dart';

import '../local_files.dart';
import 'android_channel.dart';

final class AndroidFilePicker implements FilePicker {
  AndroidFilePicker(this._platform);

  final AndroidPlatform _platform;

  @override
  Future<List<FileSource>> pickFiles({bool allowMultiple = true}) async {
    final raw = await _platform.invoke<List<Object?>>('pickFiles', {
      'allowMultiple': allowMultiple,
    });
    if (raw == null) return const [];
    return [
      for (final entry in raw)
        if (AndroidIncomingFile.tryParse(entry) case final file?)
          file.toFileSource(),
    ];
  }
}

final class AndroidShareIntent implements ShareIntent {
  AndroidShareIntent(this._platform);

  final AndroidPlatform _platform;

  @override
  bool get isSupported => true;

  @override
  Stream<SharePayload> get incoming => _platform.shareStream;

  @override
  Future<SharePayload?> initialPayload() async {
    final raw = await _platform.invokeOrNull<Object?>('initialShare');
    if (raw == null) return null;
    final payload = parseSharePayload(raw);
    return payload.isEmpty ? null : payload;
  }
}

/// 发布结果：最终展示名（可能因重名去重改名）与位置说明。
final class PublishedDownload {
  const PublishedDownload({required this.name, required this.locationLabel});

  final String name;
  final String locationLabel;
}

final class AndroidDownloadPublisher {
  AndroidDownloadPublisher(this._platform);

  final AndroidPlatform _platform;

  /// 流式发布暂存文件到下载/RelayDrop。不删除源文件，
  /// 调用方在确认成功后自行清理暂存副本。
  Future<PublishedDownload> publish({
    required String path,
    required String name,
    String? mime,
  }) async {
    final raw = await _platform.invoke<Map<Object?, Object?>>(
      'publishDownload',
      {'path': path, 'name': name, 'mime': mime ?? guessMimeType(name)},
    );
    final publishedName = raw?['name'];
    final location = raw?['locationLabel'];
    return PublishedDownload(
      name: publishedName is String && publishedName.isNotEmpty
          ? publishedName
          : name,
      locationLabel: location is String && location.isNotEmpty
          ? location
          : '下载/RelayDrop',
    );
  }
}

/// platform_api DownloadSink 的 Android 实现：先流式写暂存文件，
/// [DownloadTarget.complete] 时发布到下载/RelayDrop。
final class AndroidDownloadSink implements DownloadSink {
  AndroidDownloadSink({
    required AndroidDownloadPublisher publisher,
    required Future<Directory> Function() stagingDirectory,
  }) : _publisher = publisher,
       _stagingDirectory = stagingDirectory;

  final AndroidDownloadPublisher _publisher;
  final Future<Directory> Function() _stagingDirectory;
  int _counter = 0;

  @override
  Future<DownloadTarget> open({
    required String name,
    required int size,
    String? mime,
  }) async {
    final dir = await _stagingDirectory();
    await dir.create(recursive: true);
    // 暂存名与展示名无关（防穿越/重名），发布时才用展示名去重。
    final staging = File(
      '${dir.path}/.publish-${DateTime.now().microsecondsSinceEpoch}'
      '-${_counter++}.part',
    );
    return _AndroidDownloadTarget(
      publisher: _publisher,
      stagingFile: staging,
      displayName: name,
      mime: mime,
    );
  }
}

final class _AndroidDownloadTarget implements DownloadTarget {
  _AndroidDownloadTarget({
    required this.publisher,
    required this.stagingFile,
    required this.displayName,
    required this.mime,
  });

  final AndroidDownloadPublisher publisher;
  final File stagingFile;
  final String displayName;
  final String? mime;

  IOSink? _sink;
  String? _publishedName;
  String? _locationLabel;
  bool _finished = false;

  @override
  String get name => _publishedName ?? displayName;

  @override
  String? get locationLabel => _locationLabel;

  @override
  Future<void> write(List<int> chunk) async {
    if (_finished) throw StateError('download target already finished');
    _sink ??= stagingFile.openWrite();
    _sink!.add(chunk);
  }

  @override
  Future<void> complete() async {
    if (_finished) return;
    _finished = true;
    await _sink?.flush();
    await _sink?.close();
    _sink = null;
    if (!await stagingFile.exists()) {
      await stagingFile.create(recursive: true);
    }
    final published = await publisher.publish(
      path: stagingFile.path,
      name: displayName,
      mime: mime,
    );
    _publishedName = published.name;
    _locationLabel = published.locationLabel;
    await stagingFile.delete();
  }

  @override
  Future<void> abort() async {
    if (_finished) return;
    _finished = true;
    await _sink?.close();
    _sink = null;
    if (await stagingFile.exists()) await stagingFile.delete();
  }
}

/// Android 接收暂存目录：应用私有支持目录下，.part 残片续传与
/// 哈希校验在这里完成，成功后再发布到下载/RelayDrop。
Future<Directory> androidStagingDownloadDirectory() async {
  final support = await getApplicationSupportDirectory();
  return Directory('${support.path}/relaydrop/downloads-staging');
}
