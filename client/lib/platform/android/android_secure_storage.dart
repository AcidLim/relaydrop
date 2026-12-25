/// Android 安全存储（T08 要求 4）：Keystore AES-256-GCM 加密的
/// SharedPreferences（Kotlin 侧 SecureKeyValueStore，等效
/// EncryptedSharedPreferences 且不引入已弃用的 security-crypto）。
///
/// 旧版 T07 的文件版存储若留有凭证，首次读取时迁移进 Keystore
/// 并删除旧条目，避免升级后被迫重新绑定。日志永不打印键值。
library;

import 'package:platform_api/platform_api.dart';

import 'android_channel.dart';

final class AndroidSecureStorage implements SecureStorage {
  AndroidSecureStorage(this._platform, {SecureStorage? legacyFallback})
    : _legacy = legacyFallback;

  final AndroidPlatform _platform;

  /// T07 文件版存储（迁移来源）；迁移完成后不再读它。
  final SecureStorage? _legacy;

  @override
  Future<String?> read(String key) async {
    final value = await _platform.invoke<String>('secureRead', {'key': key});
    if (value != null) return value;
    final legacy = _legacy;
    if (legacy == null) return null;
    final legacyValue = await legacy.read(key);
    if (legacyValue == null) return null;
    // 迁移：写入 Keystore 后删旧条目。写失败则抛错让上层知道，
    // 旧条目保留，下次启动还能再迁。
    await _platform.invoke<void>('secureWrite', {
      'key': key,
      'value': legacyValue,
    });
    await legacy.delete(key);
    return legacyValue;
  }

  @override
  Future<void> write(String key, String value) async {
    await _platform.invoke<void>('secureWrite', {'key': key, 'value': value});
    // 新值已进 Keystore，旧文件里的同名条目必须清掉，
    // 否则日后删 Keystore 条目时旧值会被误迁移回来。
    await _legacy?.delete(key);
  }

  @override
  Future<void> delete(String key) async {
    await _platform.invoke<void>('secureDelete', {'key': key});
    await _legacy?.delete(key);
  }
}
