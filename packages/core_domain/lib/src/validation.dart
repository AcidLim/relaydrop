/// 纯校验/清洗规则（与 protocol.md §1.4/§5 对齐的客户端预检）。
///
/// 客户端预检只是为了早报错、少一次往返；服务端清洗与校验才是权威。
library;

import 'dart:convert';

/// 按 protocol.md §1.4 清洗展示名：取 basename（去掉一切 `/`、`\`
/// 前缀部分）、去除控制字符（U+0000–U+001F、U+007F）、首尾空白与点号。
///
/// 返回清洗后的名字；清洗后为空或超过 255 字节时返回 null
/// （服务端会以 400 invalid_request 拒绝，客户端应提前提示用户）。
String? sanitizeDisplayFileName(String raw) {
  var name = raw;
  final slash = name.lastIndexOf('/');
  final backslash = name.lastIndexOf(r'\');
  final cut = slash > backslash ? slash : backslash;
  if (cut >= 0) name = name.substring(cut + 1);
  name = name.replaceAll(RegExp(r'[\u0000-\u001F\u007F]'), '');
  name = name.trim();
  // 去掉首尾点号（含 ".." 这类纯点名），中间点号保留（扩展名）。
  name = name.replaceAll(RegExp(r'^\.+|\.+$'), '').trim();
  if (name.isEmpty) return null;
  if (utf8.encode(name).length > 255) return null;
  return name;
}

final _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

/// 是否为小写十六进制 64 字符的 SHA-256（protocol.md §1.1）。
bool isValidSha256Hex(String value) => _sha256Pattern.hasMatch(value);

/// 空文件的 SHA-256。
const emptySha256 =
    'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';

/// 文件的分块数：`ceil(size / chunkSize)`，空文件为 0（protocol.md §4）。
int chunkCountFor({required int size, required int chunkSize}) {
  if (chunkSize <= 0) {
    throw ArgumentError.value(chunkSize, 'chunkSize', 'must be positive');
  }
  if (size < 0) {
    throw ArgumentError.value(size, 'size', 'must not be negative');
  }
  if (size == 0) return 0;
  return (size + chunkSize - 1) ~/ chunkSize;
}

/// 设备展示名是否合规：1–64 字符（protocol.md §3.1）。
bool isValidDeviceName(String name) {
  final trimmed = name.trim();
  return trimmed.isNotEmpty && trimmed.length <= 64;
}

/// 传输附言是否合规：最长 2000 字符（protocol.md §4），null 合规。
bool isValidTransferMessage(String? message) =>
    message == null || message.length <= 2000;
