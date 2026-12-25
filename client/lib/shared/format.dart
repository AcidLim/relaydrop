/// 展示格式化：文件大小、相对时间、过期倒计时。
library;

/// 字节数 → 人类可读（1024 进制）。
String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final text =
      value >= 100 ? value.toStringAsFixed(0) : value.toStringAsFixed(1);
  return '$text ${units[unit]}';
}

/// 「5 分钟前在线」式相对时间（入参为 UTC，内部按本地现在比较）。
String formatLastSeen(DateTime lastSeenAt, {DateTime? now}) {
  final diff = (now ?? DateTime.now().toUtc()).difference(lastSeenAt);
  if (diff.inMinutes < 1) return '刚刚在线';
  if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前在线';
  if (diff.inHours < 24) return '${diff.inHours} 小时前在线';
  return '${diff.inDays} 天前在线';
}

/// 过期倒计时，如「5 天 22 小时后过期」；已过返回「已过期」。
String formatExpiry(DateTime expiresAt, {DateTime? now}) {
  final diff = expiresAt.difference(now ?? DateTime.now().toUtc());
  if (diff.isNegative) return '已过期';
  if (diff.inDays >= 1) {
    return '${diff.inDays} 天 ${diff.inHours % 24} 小时后过期';
  }
  if (diff.inHours >= 1) {
    return '${diff.inHours} 小时 ${diff.inMinutes % 60} 分钟后过期';
  }
  return '${diff.inMinutes} 分钟后过期';
}

/// 本地日期时间展示，如「12月25日 20:45」（入参 UTC，内部转本地）。
String formatDateTime(DateTime utc) {
  final local = utc.toLocal();
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');
  return '${local.month}月${local.day}日 $hh:$mm';
}
