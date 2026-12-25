package auth

import (
	"sync"
	"time"
)

// RateLimiter 是绑定接口的基础限流：同一 key（IP + 用户名）在
// 窗口内失败次数达到上限后拒绝尝试，直到最早的失败滑出窗口。
// 内存实现即可——单机部署、重启清零可接受；多实例部署时需换共享存储。
type RateLimiter struct {
	mu          sync.Mutex
	maxFailures int
	window      time.Duration
	now         func() time.Time
	failures    map[string][]time.Time
}

// NewRateLimiter 创建限流器。maxFailures<=0 时用默认值 10，
// window<=0 时用默认值 15 分钟。
func NewRateLimiter(maxFailures int, window time.Duration) *RateLimiter {
	if maxFailures <= 0 {
		maxFailures = 10
	}
	if window <= 0 {
		window = 15 * time.Minute
	}
	return &RateLimiter{
		maxFailures: maxFailures,
		window:      window,
		now:         time.Now,
		failures:    make(map[string][]time.Time),
	}
}

// Check 判断 key 当前是否被限流。被限流时返回建议等待时长
// （用于 429 的 Retry-After 头）。
func (l *RateLimiter) Check(key string) (retryAfter time.Duration, limited bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := l.now()
	recent := l.pruneLocked(key, now)
	if len(recent) < l.maxFailures {
		return 0, false
	}
	// 最早一次失败滑出窗口后即可再试。
	return recent[0].Add(l.window).Sub(now), true
}

// RecordFailure 记录一次失败尝试。
func (l *RateLimiter) RecordFailure(key string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := l.now()
	l.failures[key] = append(l.pruneLocked(key, now), now)
	// 防内存膨胀：key 数过大时清掉全部已过期的记录。
	if len(l.failures) > 10000 {
		for k := range l.failures {
			l.pruneLocked(k, now)
		}
	}
}

// Reset 在成功后清除该 key 的失败记录。
func (l *RateLimiter) Reset(key string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	delete(l.failures, key)
}

// pruneLocked 删除窗口外的失败记录并返回保留的部分。调用方须持锁。
func (l *RateLimiter) pruneLocked(key string, now time.Time) []time.Time {
	cutoff := now.Add(-l.window)
	kept := l.failures[key][:0]
	for _, t := range l.failures[key] {
		if t.After(cutoff) {
			kept = append(kept, t)
		}
	}
	if len(kept) == 0 {
		delete(l.failures, key)
		return nil
	}
	l.failures[key] = kept
	return kept
}

// AttemptLimiter 是绑定尝试速率限流（F-01）：按单 IP 与全局两个
// 维度统计每分钟尝试次数，尝试即计数（不等校验失败），与
// RateLimiter 的连续失败熔断叠加。窗口为滑动窗口。
type AttemptLimiter struct {
	mu     sync.Mutex
	perIP  int
	global int
	window time.Duration
	now    func() time.Time
	byIP   map[string][]time.Time
	all    []time.Time
}

// NewAttemptLimiter 创建尝试限流器。perIP/global<=0 时取默认值
// 20/60，window<=0 时取 1 分钟。
func NewAttemptLimiter(perIP, global int, window time.Duration) *AttemptLimiter {
	if perIP <= 0 {
		perIP = 20
	}
	if global <= 0 {
		global = 60
	}
	if window <= 0 {
		window = time.Minute
	}
	return &AttemptLimiter{
		perIP: perIP, global: global, window: window,
		now: time.Now, byIP: make(map[string][]time.Time),
	}
}

// Allow 记录一次尝试并判断是否放行。被限流时不计数（避免窗口被
// 拒绝请求无限延长），返回建议等待时长（窗口剩余，至少 1 秒由
// 调用方取整保证）。
func (l *AttemptLimiter) Allow(ip string) (retryAfter time.Duration, limited bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := l.now()
	cutoff := now.Add(-l.window)
	l.all = pruneTimes(l.all, cutoff)
	l.byIP[ip] = pruneTimes(l.byIP[ip], cutoff)
	if len(l.byIP[ip]) == 0 {
		delete(l.byIP, ip)
	}
	if len(l.byIP[ip]) >= l.perIP {
		return l.byIP[ip][0].Add(l.window).Sub(now), true
	}
	if len(l.all) >= l.global {
		return l.all[0].Add(l.window).Sub(now), true
	}
	l.byIP[ip] = append(l.byIP[ip], now)
	l.all = append(l.all, now)
	if len(l.byIP) > 10000 {
		for k := range l.byIP {
			if kept := pruneTimes(l.byIP[k], cutoff); len(kept) == 0 {
				delete(l.byIP, k)
			} else {
				l.byIP[k] = kept
			}
		}
	}
	return 0, false
}

func pruneTimes(ts []time.Time, cutoff time.Time) []time.Time {
	kept := ts[:0]
	for _, t := range ts {
		if t.After(cutoff) {
			kept = append(kept, t)
		}
	}
	return kept
}
