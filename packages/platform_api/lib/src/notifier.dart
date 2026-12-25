/// 本地通知接口。
library;

/// 一条本地通知请求。
final class NotificationRequest {
  const NotificationRequest({
    required this.id,
    required this.title,
    required this.body,
    this.payload,
  });

  /// 调用方给定的稳定 ID，同一 ID 重发会覆盖旧通知。
  final String id;

  final String title;
  final String body;

  /// 点击通知时回传给 App 的不透明载荷（如 transfer_id）。
  final String? payload;
}

/// 本地通知（新文件到达、传输完成等）。实现由 T08/T09 提供。
abstract interface class Notifier {
  bool get isSupported;

  /// 请求通知权限（平台不需要时直接返回 true）。
  Future<bool> requestPermission();

  Future<void> show(NotificationRequest request);

  Future<void> cancel(String id);

  /// 用户点击通知时发出其 payload。
  Stream<String> get onTap;
}
