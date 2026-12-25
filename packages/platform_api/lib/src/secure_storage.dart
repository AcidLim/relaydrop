/// 安全存储接口（Android Keystore / Linux Secret Service）。
library;

/// 安全存储的约定键名。账号密码永不落盘（只在绑定时用一次，
/// 见 docs/protocol.md §1.2），这里只存 device_token 等凭证。
abstract final class SecureStorageKeys {
  static const String deviceToken = 'device_token';
  static const String deviceId = 'device_id';
  static const String serverUrl = 'server_url';
}

/// 平台安全存储。实现由 T08/T09 提供；
/// 日志不得打印读出的值（token 红线）。
abstract interface class SecureStorage {
  Future<String?> read(String key);

  Future<void> write(String key, String value);

  Future<void> delete(String key);
}
