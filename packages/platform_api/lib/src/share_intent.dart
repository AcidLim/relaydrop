/// 系统分享入口接口（Android 分享 Intent、桌面「打开方式」等）。
library;

import 'file_picker.dart';

/// 一次外部分享带入的内容。
final class SharePayload {
  const SharePayload({this.files = const [], this.text});

  /// 分享进来的文件（可能为空，如纯文本分享）。
  final List<FileSource> files;

  /// 分享进来的文本（可能为 null）。
  final String? text;

  bool get isEmpty => files.isEmpty && (text == null || text!.isEmpty);
}

/// 监听系统分享。平台不支持时 [isSupported] 为 false，
/// [incoming] 不发出任何事件。
abstract interface class ShareIntent {
  bool get isSupported;

  /// App 运行期间收到的分享。
  Stream<SharePayload> get incoming;

  /// App 冷启动时由分享带入的内容（没有则为 null），只应消费一次。
  Future<SharePayload?> initialPayload();
}
