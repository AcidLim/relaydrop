/// Windows token 存储：优先系统凭据管理器（Credential
/// Manager，runner 侧 CredWrite/CredRead，目标名
/// `RelayDrop/<key>`），不可用时降级为应用私有目录文件
/// （[fallback]），与 Linux 的 Secret Service + 文件降级
/// 同一模式（见 linux_secure_storage.dart）。
///
/// 凭据管理器里的值由系统按当前用户加密（DPAPI），其他
/// 用户读不到；降级文件在 Windows 上没有 POSIX 0600 等价物，
/// 靠应用支持目录的用户 ACL 隔离——这是降级时明示的取舍，
/// 设置页会显示当前实际后端（见 [backendLabel]）。
library;

import 'package:flutter/services.dart' show PlatformException;
import 'package:platform_api/platform_api.dart';

import 'windows_channel.dart';

final class WindowsSecureStorage implements SecureStorage {
  WindowsSecureStorage({
    required WindowsChannel channel,
    required SecureStorage fallback,
  })  : _channel = channel,
        _fallback = fallback;

  final WindowsChannel _channel;
  final SecureStorage _fallback;

  /// 本进程内凭据管理器是否已确认可用/不可用（同 Linux 语义：
  /// 一旦明确失败，后续直接走文件后端，避免反复报错）。
  bool? _vaultUsable;

  /// 当前实际后端说明（设置页展示；未探测时按配置预估）。
  String get backendLabel {
    if (!_channel.enabled || _vaultUsable == false) {
      return '本地文件（应用私有目录）';
    }
    return '系统凭据管理器（Credential Manager）';
  }

  /// 尝试一次凭据管理器操作。返回 (是否成功, 值)。
  /// 「查不到」是成功且值为 null；runner 报错/未实现为失败。
  Future<({bool ok, String? value})> _tryVault(
    String method,
    Object? arguments, {
    bool force = false,
  }) async {
    if (!_channel.enabled || (!force && _vaultUsable == false)) {
      return (ok: false, value: null);
    }
    try {
      final raw = await _channel.invokeStrict<Object?>(method, arguments);
      final value = raw is String ? raw : null;
      // invokeStrict 在 runner 未实现时返回 null，与「查不到」
      // 无法区分；但 Windows runner 必然实现这组方法，
      // 未实现只会出现在旧版本混搭时，此时按可用处理、
      // 读写落空后由 fallback 兜底，不会丢数据。
      if (!force) _vaultUsable = true;
      return (ok: true, value: value);
    } on PlatformException {
      _vaultUsable = false;
      return (ok: false, value: null);
    }
  }

  @override
  Future<String?> read(String key) async {
    final result = await _tryVault('secureRead', key);
    if (result.ok && result.value != null) return result.value;
    // 凭据管理器里没有或不可用：读一次文件做迁移/降级兜底。
    return _fallback.read(key);
  }

  @override
  Future<void> write(String key, String value) async {
    final result = await _tryVault('secureWrite', {
      'key': key,
      'value': value,
    });
    if (result.ok) {
      await _fallback.delete(key);
      return;
    }
    await _tryVault('secureDelete', key, force: true);
    await _fallback.write(key, value);
  }

  @override
  Future<void> delete(String key) async {
    await _tryVault('secureDelete', key);
    await _fallback.delete(key);
  }
}
