/// 本机绑定会话的持久化：服务器地址、账号、设备信息与 device_token。
///
/// 全部经 platform_api 的 [SecureStorage] 接口读写。T07 的默认实现是
/// 应用私有目录里的 0600 权限文件（见 platform/local_files.dart），
/// T08/T09 换成 Android Keystore / Linux Secret Service 时本文件不动。
/// 账号密码永不落盘（只在绑定请求里用一次，protocol.md §1.2）；
/// token 不进日志、不进 UI 状态（只存在于本存储与协议客户端内存）。
library;

import 'dart:convert';

import 'package:platform_api/platform_api.dart';

/// 本机绑定信息（设置页展示用，不含 token）。
final class BindingInfo {
  const BindingInfo({
    required this.serverUrl,
    required this.username,
    required this.deviceId,
    required this.deviceName,
    required this.serverVersion,
    required this.protocolVersion,
    required this.retentionDays,
  });

  final String serverUrl;
  final String username;
  final String deviceId;
  final String deviceName;
  final String serverVersion;
  final String protocolVersion;
  final int retentionDays;

  BindingInfo copyWith({
    String? serverVersion,
    String? protocolVersion,
    int? retentionDays,
  }) {
    return BindingInfo(
      serverUrl: serverUrl,
      username: username,
      deviceId: deviceId,
      deviceName: deviceName,
      serverVersion: serverVersion ?? this.serverVersion,
      protocolVersion: protocolVersion ?? this.protocolVersion,
      retentionDays: retentionDays ?? this.retentionDays,
    );
  }
}

/// 一笔未完成上传的续传凭据：进程被杀/发送失败后，凭 transferId
/// 与原文件路径走引擎 resumeUpload 只补缺失块（protocol.md §5.4）。
/// 文件路径只存在于平台层边界（本地文件选择的结果），核心层不拼路径。
final class PendingUpload {
  const PendingUpload({
    required this.transferId,
    required this.recipientDeviceId,
    required this.filePaths,
    this.message,
  });

  final String transferId;
  final String recipientDeviceId;
  final List<String> filePaths;
  final String? message;

  Map<String, Object?> toJson() => {
        'transfer_id': transferId,
        'recipient_device_id': recipientDeviceId,
        'file_paths': filePaths,
        if (message != null) 'message': message,
      };

  static PendingUpload? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final transferId = raw['transfer_id'];
    final recipientId = raw['recipient_device_id'];
    final paths = raw['file_paths'];
    if (transferId is! String || recipientId is! String || paths is! List) {
      return null;
    }
    return PendingUpload(
      transferId: transferId,
      recipientDeviceId: recipientId,
      filePaths: [
        for (final p in paths)
          if (p is String) p
      ],
      message: raw['message'] as String?,
    );
  }
}

/// SecureStorage 之上的会话读写。键名复用 [SecureStorageKeys]，
/// 展示用元数据用本文件定义的键。
final class SessionStore {
  SessionStore(this._storage);

  final SecureStorage _storage;

  static const String _usernameKey = 'username';
  static const String _deviceNameKey = 'device_name';
  static const String _serverVersionKey = 'server_version';
  static const String _protocolVersionKey = 'protocol_version';
  static const String _retentionDaysKey = 'retention_days';
  static const String _pendingUploadKey = 'pending_upload';

  static const List<String> _allKeys = [
    SecureStorageKeys.deviceToken,
    SecureStorageKeys.deviceId,
    SecureStorageKeys.serverUrl,
    _usernameKey,
    _deviceNameKey,
    _serverVersionKey,
    _protocolVersionKey,
    _retentionDaysKey,
    _pendingUploadKey,
  ];

  /// 保存一次成功绑定的全部信息（含 token）。
  Future<void> saveBinding({
    required BindingInfo binding,
    required String deviceToken,
  }) async {
    await _storage.write(SecureStorageKeys.serverUrl, binding.serverUrl);
    await _storage.write(SecureStorageKeys.deviceId, binding.deviceId);
    await _storage.write(SecureStorageKeys.deviceToken, deviceToken);
    await _storage.write(_usernameKey, binding.username);
    await _storage.write(_deviceNameKey, binding.deviceName);
    await _storage.write(_serverVersionKey, binding.serverVersion);
    await _storage.write(_protocolVersionKey, binding.protocolVersion);
    await _storage.write(_retentionDaysKey, '${binding.retentionDays}');
    // 新绑定与旧续传凭据无关（旧传输属于旧设备凭证）。
    await _storage.delete(_pendingUploadKey);
  }

  /// 只更新展示用元数据（server-info 刷新后），不动 token。
  Future<void> updateServerMeta(BindingInfo binding) async {
    await _storage.write(_serverVersionKey, binding.serverVersion);
    await _storage.write(_protocolVersionKey, binding.protocolVersion);
    await _storage.write(_retentionDaysKey, '${binding.retentionDays}');
  }

  /// 读回绑定信息与 token；任一关键字段缺失视为未绑定（返回 null）。
  Future<({BindingInfo binding, String deviceToken})?> readBinding() async {
    final serverUrl = await _storage.read(SecureStorageKeys.serverUrl);
    final deviceId = await _storage.read(SecureStorageKeys.deviceId);
    final token = await _storage.read(SecureStorageKeys.deviceToken);
    if (serverUrl == null || deviceId == null || token == null) return null;
    final binding = BindingInfo(
      serverUrl: serverUrl,
      username: await _storage.read(_usernameKey) ?? '',
      deviceId: deviceId,
      deviceName: await _storage.read(_deviceNameKey) ?? '',
      serverVersion: await _storage.read(_serverVersionKey) ?? '',
      protocolVersion: await _storage.read(_protocolVersionKey) ?? '',
      retentionDays:
          int.tryParse(await _storage.read(_retentionDaysKey) ?? '') ?? 7,
    );
    return (binding: binding, deviceToken: token);
  }

  /// 清除全部会话数据（解绑 / token 失效）。
  Future<void> clear() async {
    for (final key in _allKeys) {
      await _storage.delete(key);
    }
  }

  Future<void> savePendingUpload(PendingUpload pending) =>
      _storage.write(_pendingUploadKey, jsonEncode(pending.toJson()));

  Future<PendingUpload?> readPendingUpload() async {
    final raw = await _storage.read(_pendingUploadKey);
    if (raw == null) return null;
    try {
      return PendingUpload.fromJson(jsonDecode(raw));
    } on FormatException {
      return null;
    }
  }

  Future<void> clearPendingUpload() => _storage.delete(_pendingUploadKey);
}
