/// SHA-256 流式计算（边读边算，禁止整文件进内存）。
library;

import 'package:core_domain/core_domain.dart';
import 'package:crypto/crypto.dart';

/// 计算字节流的 SHA-256 小写十六进制。
Future<String> sha256OfStream(Stream<List<int>> stream) async {
  final digest = await sha256.bind(stream).first;
  return digest.toString();
}

/// 计算 [FileSource] 整文件哈希；同时校验实际字节数与声明的 size 一致，
/// 不一致抛 [FileSourceSizeMismatchException]（源在读取途中被改动等）。
///
/// [onBytes] 每读到一片回调累计字节数（哈希阶段进度）。
Future<String> sha256OfFileSource(
  FileSource source, {
  void Function(int bytesRead)? onBytes,
}) async {
  var total = 0;
  final counted = source.openRead().map((chunk) {
    total += chunk.length;
    onBytes?.call(total);
    return chunk;
  });
  final hash = await sha256OfStream(counted);
  if (total != source.size) {
    throw FileSourceSizeMismatchException(
      name: source.name,
      declaredSize: source.size,
      actualSize: total,
    );
  }
  return hash;
}

/// 单块字节的 SHA-256（上传时填 X-Chunk-Sha256 头）。
String sha256OfBytes(List<int> bytes) => sha256.convert(bytes).toString();

/// 文件源声明大小与实际读出字节数不一致。
class FileSourceSizeMismatchException implements Exception {
  const FileSourceSizeMismatchException({
    required this.name,
    required this.declaredSize,
    required this.actualSize,
  });

  final String name;
  final int declaredSize;
  final int actualSize;

  @override
  String toString() =>
      'FileSourceSizeMismatchException: "$name" declared '
      '$declaredSize bytes but produced $actualSize';
}

/// 下载完成但整文件哈希与声明不一致（protocol.md §6.5：
/// 不要 ack，删本地坏文件后在 accepted 状态重新下载）。
class HashMismatchException implements Exception {
  const HashMismatchException({
    required this.fileName,
    required this.expectedSha256,
    required this.actualSha256,
  });

  final String fileName;
  final String expectedSha256;
  final String actualSha256;

  @override
  String toString() =>
      'HashMismatchException: "$fileName" expected '
      '$expectedSha256, got $actualSha256';
}
