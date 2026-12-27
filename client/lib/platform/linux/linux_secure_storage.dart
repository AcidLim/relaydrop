/// Linux token 存储：优先 Secret Service（libsecret 的
/// `secret-tool` 命令行，底层走 org.freedesktop.secrets，
/// GNOME Keyring / KWallet 等都提供），不可用时降级为
/// T07 的应用私有目录 0600 文件（[fallback]）。
///
/// 二选一说明（T09 提示词要求）：选 libsecret 为主。
/// 理由：凭证进系统钥匙串、随登录会话解锁、其他进程读不到；
/// 代价是依赖系统装有 secret-tool 且有 Secret Service 提供者
/// （CachyOS + Noctalia 这类轻量桌面未必默认装 gnome-keyring，
/// 故必须有降级）。降级文件 0600 + 目录 0700，与 T07 行为一致，
/// 同一用户下的其他进程仍可读——这是降级时明示的取舍，
/// 设置页会显示当前实际后端（见 [backendLabel]）。
///
/// 用 secret-tool 子进程而非手写 org.freedesktop.secrets
/// D-Bus 协议：后者要处理 DH 会话协商与解锁提示流程，
/// 复杂度与出错面都大得多；secret-tool 是 libsecret 官方
/// CLI，值经 stdin 传入、不出现在进程参数里。
/// 环境变量 `RELAYDROP_SECRET_SERVICE=off` 可强制走文件后端
/// （排查钥匙串问题时用）：读写不调用 secret-tool，只在降级
/// 存储里留待清理标记，重新启用后首次读时清掉钥匙串旧值；
/// 但删除时仍会强制尝试清理钥匙串，避免旧 token 在钥匙串
/// 恢复后「复活」。清理失败时同样留待清理标记，下次读/写/删
/// 时先重试清理，标记存在期间不读钥匙串里的旧值。
library;

import 'dart:convert';
import 'dart:io';

import 'package:platform_api/platform_api.dart';

/// 子进程执行抽象（测试注入假实现）。
typedef SecretToolRunner
    = Future<({int exitCode, String stdout, String stderr})>
        Function(List<String> arguments, {String? stdin});

Future<({int exitCode, String stdout, String stderr})> _runSecretTool(
  List<String> arguments, {
  String? stdin,
}) async {
  final process = await Process.start('secret-tool', arguments);
  if (stdin != null) process.stdin.write(stdin);
  await process.stdin.close();
  final stdoutText = await process.stdout.transform(utf8.decoder).join();
  final stderrText = await process.stderr.transform(utf8.decoder).join();
  final exitCode = await process.exitCode;
  return (exitCode: exitCode, stdout: stdoutText, stderr: stderrText);
}

final class LinuxSecureStorage implements SecureStorage {
  LinuxSecureStorage({
    required SecureStorage fallback,
    SecretToolRunner? runner,
    bool? secretServiceEnabled,
  })  : _fallback = fallback,
        _runner = runner ?? _runSecretTool,
        _secretServiceEnabled = secretServiceEnabled ??
            Platform.environment['RELAYDROP_SECRET_SERVICE'] != 'off';

  final SecureStorage _fallback;
  final SecretToolRunner _runner;
  final bool _secretServiceEnabled;

  /// 本进程内 Secret Service 是否已确认可用/不可用。
  /// null = 未探测；一旦某次操作明确失败（命令不存在、
  /// 无提供者、用户取消解锁），本进程后续直接走文件后端，
  /// 避免每次读写都弹解锁框或刷错误。
  bool? _secretUsable;

  /// 当前实际后端说明（设置页展示；未探测时按配置预估）。
  String get backendLabel {
    if (!_secretServiceEnabled || _secretUsable == false) {
      return '本地文件（0600 权限）';
    }
    return '系统钥匙串（Secret Service）';
  }

  List<String> _attributes(String key) =>
      ['application', 'relaydrop', 'key', key];

  /// 钥匙串清理失败时在降级存储里留的待清理标记键。
  String _pendingDeleteKey(String key) => '$key.__pending_secret_delete__';

  /// 强制尝试清理钥匙串里的 [key]（不受本进程已判定不可用、
  /// 也不受强制文件后端开关影响）。成功（含本来就没有）时
  /// 删掉待清理标记并返回 true；失败时留标记返回 false，
  /// 不抛错、不阻塞调用方。
  Future<bool> _forceClearSecret(String key) async {
    final result = await _trySecret(
      ['clear', ..._attributes(key)],
      missIsOk: true,
      force: true,
    );
    if (result.ok) {
      await _fallback.delete(_pendingDeleteKey(key));
      return true;
    }
    await _fallback.write(_pendingDeleteKey(key), '1');
    return false;
  }

  /// 尝试一次 secret-tool 操作。
  /// 返回 (成功与否, stdout)。「查不到」不算失败——
  /// secret-tool lookup 未命中时退出码 1 且无 stderr 输出；
  /// 无提供者/命令缺失则有 stderr 或抛 ProcessException。
  Future<({bool ok, String stdout})> _trySecret(
    List<String> arguments, {
    String? stdin,
    bool missIsOk = false,
    bool force = false,
  }) async {
    if (!force && (!_secretServiceEnabled || _secretUsable == false)) {
      return (ok: false, stdout: '');
    }
    try {
      final result = await _runner(arguments, stdin: stdin);
      if (result.exitCode == 0) {
        if (!force) _secretUsable = true;
        return (ok: true, stdout: result.stdout);
      }
      if (missIsOk && result.stderr.trim().isEmpty) {
        _secretUsable = true;
        return (ok: true, stdout: '');
      }
      _secretUsable = false;
      return (ok: false, stdout: '');
    } on ProcessException {
      // secret-tool 未安装。
      _secretUsable = false;
      return (ok: false, stdout: '');
    }
  }

  @override
  Future<String?> read(String key) async {
    if (await _fallback.read(_pendingDeleteKey(key)) != null) {
      // 有待清理的旧值：先重试清理钥匙串；无论成败都只读
      // 降级存储（删除后为空、降级写入后为新值），绝不把
      // 钥匙串里的旧值读回来。强制文件后端时不调用
      // secret-tool，标记留待重新启用后首次读时清理。
      if (_secretServiceEnabled) await _forceClearSecret(key);
      return _fallback.read(key);
    }
    final result = await _trySecret(
      ['lookup', ..._attributes(key)],
      missIsOk: true,
    );
    if (result.ok) {
      // secret-tool 输出值后带一个换行；值本身不含尾随换行
      // （token/URL/JSON 均如此），只剥掉最后一个换行。
      var value = result.stdout;
      if (value.endsWith('\n')) value = value.substring(0, value.length - 1);
      if (value.isNotEmpty) return value;
      // 钥匙串里没有：可能是 T07 时代写在文件里，读一次文件
      // 做迁移兜底（下次写入会进钥匙串并删文件副本）。
      return _fallback.read(key);
    }
    return _fallback.read(key);
  }

  @override
  Future<void> write(String key, String value) async {
    final result = await _trySecret(
      ['store', '--label=RelayDrop $key', ..._attributes(key)],
      stdin: value,
    );
    if (result.ok) {
      // 已进钥匙串，删掉文件里的旧副本与待清理标记，
      // 避免两处不一致。
      await _fallback.delete(key);
      await _fallback.delete(_pendingDeleteKey(key));
      return;
    }
    // 降级写文件前强制清掉钥匙串里的旧值，防止之后钥匙串
    // 恢复时读到过期 token；清不掉则留待清理标记，
    // 标记存在期间 read 只认文件里的新值（不阻塞写入）。
    // 强制文件后端（env off）是排查开关，写时不调用
    // secret-tool，只留标记，重新启用后首次读时再清理。
    if (_secretServiceEnabled) {
      await _forceClearSecret(key);
    } else {
      await _fallback.write(_pendingDeleteKey(key), '1');
    }
    await _fallback.write(key, value);
  }

  @override
  Future<void> delete(String key) async {
    // 与 write 的降级路径一致：强制尝试清理钥匙串，不因
    // 本进程已判定不可用或强制文件后端而跳过；清理失败
    // 留待清理标记，钥匙串恢复后下次读/写/删时重试，
    // 期间旧值不会被读回。降级存储副本一并删除。
    await _fallback.delete(key);
    await _forceClearSecret(key);
  }
}
