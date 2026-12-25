package transfers

import (
	"context"
	"time"
)

// CleanupResult 汇总一次清理的动作数（日志/测试用）。
type CleanupResult struct {
	UploadsCancelled int // uploading 超时转 cancelled
	TransfersExpired int // ready/accepted 过期转 expired
	OrphansRemoved   int // 孤儿暂存文件删除数
	TempRemoved      int // 残留临时文件删除数
}

// Cleanup 执行一轮过期清理与孤儿回收（protocol §7.2）：
//   - uploading 超过 upload_timeout（expires_at 到期）→ cancelled
//   - ready/accepted 超过保留期（expires_at 到期）→ expired
//   - 磁盘有、未完成传输无记录的暂存文件 → 删除
//
// 过期判定以 expires_at 为准（创建时为上传截止，ready 后为保留截止）。
func (s *Service) Cleanup(ctx context.Context) (CleanupResult, error) {
	var result CleanupResult
	now := s.now().UTC()

	expired, err := s.store.ListExpired(ctx, now, 500)
	if err != nil {
		return result, err
	}
	for _, tr := range expired {
		unlock := s.lockTransfer(tr.ID)
		// 与惰性过期同一条条件更新路径：只有赢家删暂存/推事件，
		// 与请求路径并发时不重复处理（F-02）。
		ok, err := s.expireIfDueLocked(ctx, tr)
		if err != nil {
			unlock()
			return result, err
		}
		if ok {
			if tr.Status == StatusCancelled {
				result.UploadsCancelled++
			} else {
				result.TransfersExpired++
			}
		}
		unlock()
	}

	// 孤儿回收：磁盘上存在但不属于任何未完成传输、且修改时间
	// 超出上传超时的 key（F-02）。年龄门槛避免误删 chunk 上传
	// 与惰性取消竞态中刚落盘、DB 尚未对齐的文件；终态残留与
	// 删文件失败的孤儿在超过门槛后被兜底删除。
	active, err := s.store.ActiveStorageKeys(ctx)
	if err != nil {
		return result, err
	}
	onDisk, err := s.storage.List(ctx)
	if err != nil {
		return result, err
	}
	orphanCutoff := now.Add(-s.cfg.UploadTimeout)
	for _, key := range onDisk {
		if active[key] {
			continue
		}
		mod, err := s.storage.ModTime(ctx, key)
		if err != nil {
			s.logger.Error("stat orphan failed", "err", err)
			continue
		}
		if mod.After(orphanCutoff) {
			continue
		}
		if err := s.storage.Delete(ctx, key); err != nil {
			s.logger.Error("delete orphan failed", "err", err)
			continue
		}
		result.OrphansRemoved++
	}
	if n, err := s.storage.SweepTemp(ctx, time.Hour); err == nil {
		result.TempRemoved = n
	}
	return result, nil
}

// RunCleanupLoop 先立即执行一轮 Cleanup（处理停机期间到期
// 数据，F-02），再周期性执行，直到 ctx 取消。装配层以
// goroutine 启动；interval <= 0 时用 cfg.CleanupInterval。
func (s *Service) RunCleanupLoop(ctx context.Context, interval time.Duration) {
	if interval <= 0 {
		interval = s.cfg.CleanupInterval
	}
	if _, err := s.Cleanup(ctx); err != nil && ctx.Err() == nil {
		s.logger.Error("startup cleanup failed", "err", err)
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if _, err := s.Cleanup(ctx); err != nil {
				s.logger.Error("cleanup failed", "err", err)
			}
		}
	}
}

// OnDeviceRevoked 是设备解绑时的文件清理钩子，供 T02 的
// Deps.OnDeviceRevoked 挂载（protocol §3.4）：涉及该设备的全部
// 未完成传输转 cancelled 并删除暂存文件。
//
// 无论 T02 是否已在自己的事务里先把状态改成 cancelled，本钩子都
// 能收尾：未完成的先取消再删文件；已是终态的直接删残留暂存
// （Delete 幂等，已删文件无副作用）。签名与常见钩子形态一致：
// func(ctx context.Context, deviceID string) error。
func (s *Service) OnDeviceRevoked(ctx context.Context, deviceID string) error {
	all, err := s.store.TransfersInvolvingDevice(ctx, deviceID, false)
	if err != nil {
		return err
	}
	now := s.now().UTC()
	for _, tr := range all {
		unlock := s.lockTransfer(tr.ID)
		if !IsTerminal(tr.Status) {
			if _, err := s.store.Transition(ctx, tr.ID,
				[]string{StatusUploading, StatusReady, StatusAccepted},
				StatusCancelled, nil, nil, &now); err != nil {
				unlock()
				return err
			}
		}
		s.deleteStaging(ctx, tr)
		unlock()
	}
	return nil
}
