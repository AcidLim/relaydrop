/// 失败重试与退避策略（分块 PUT、下载段、complete 等共用）。
library;

import 'dart:async';
import 'dart:math';

import 'package:core_protocol/core_protocol.dart';

import 'cancel.dart';

/// 睡眠函数，可注入以便测试不真等。
typedef Sleeper = Future<void> Function(Duration duration);

Future<void> defaultSleeper(Duration duration) =>
    Future<void>.delayed(duration);

/// 指数退避 + 抖动。429 时优先尊重服务端的 Retry-After。
class RetryPolicy {
  const RetryPolicy({
    this.maxAttempts = 4,
    this.initialDelay = const Duration(milliseconds: 500),
    this.maxDelay = const Duration(seconds: 30),
    this.backoffMultiplier = 2.0,
    this.jitterFactor = 0.2,
  });

  /// 总尝试次数（含第一次）。4 = 首发 + 3 次重试。
  final int maxAttempts;
  final Duration initialDelay;
  final Duration maxDelay;
  final double backoffMultiplier;

  /// 抖动比例（0–1）：实际延迟在计算值的 ±jitterFactor 内随机，
  /// 避免多设备同时重试打爆小服务器。测试可设 0 求确定性。
  final double jitterFactor;

  /// 第 [attempt] 次失败（attempt 从 1 计）后、重试前的等待时长。
  Duration delayFor(int attempt, {Duration? retryAfter, Random? random}) {
    if (retryAfter != null) {
      // 尊重服务端，但封顶 5 分钟，避免异常值把队列挂死。
      const cap = Duration(minutes: 5);
      return retryAfter > cap ? cap : retryAfter;
    }
    var millis =
        initialDelay.inMilliseconds *
        pow(backoffMultiplier, attempt - 1).toDouble();
    if (millis > maxDelay.inMilliseconds) {
      millis = maxDelay.inMilliseconds.toDouble();
    }
    if (jitterFactor > 0) {
      final rng = random ?? Random();
      final jitter = millis * jitterFactor * (rng.nextDouble() * 2 - 1);
      millis += jitter;
    }
    return Duration(milliseconds: millis.round().clamp(0, 1 << 31).toInt());
  }
}

/// 错误是否值得重试：传输层错误（连不上/超时，靠协议幂等兜底）
/// 与协议标记可重试的 code（429/500/503/chunk_hash_mismatch）。
bool isRetryableError(Object error) {
  if (error is RelayDropTransportException) return true;
  if (error is RelayDropApiException) return error.isRetryable;
  return false;
}

/// 按 [policy] 执行 [operation]，可重试错误退避后重试，
/// 不可重试错误与取消立即抛出。
Future<T> withRetry<T>(
  Future<T> Function() operation, {
  required RetryPolicy policy,
  Sleeper sleeper = defaultSleeper,
  CancelToken? cancelToken,
  Random? random,
  bool Function(Object error)? isRetryable,
}) async {
  final retryable = isRetryable ?? isRetryableError;
  var attempt = 0;
  while (true) {
    attempt++;
    cancelToken?.throwIfCancelled();
    try {
      return await operation();
    } catch (error) {
      if (error is TransferCancelledException) rethrow;
      if (attempt >= policy.maxAttempts || !retryable(error)) rethrow;
      final retryAfter = error is RelayDropApiException
          ? error.retryAfter
          : null;
      final delay = policy.delayFor(
        attempt,
        retryAfter: retryAfter,
        random: random,
      );
      await _sleepCancellable(delay, sleeper, cancelToken);
    }
  }
}

Future<void> _sleepCancellable(
  Duration delay,
  Sleeper sleeper,
  CancelToken? cancelToken,
) async {
  if (cancelToken == null) {
    await sleeper(delay);
    return;
  }
  cancelToken.throwIfCancelled();
  await Future.any([sleeper(delay), cancelToken.whenCancelled]);
  cancelToken.throwIfCancelled();
}
