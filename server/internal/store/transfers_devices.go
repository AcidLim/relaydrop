package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
)

// DeviceInfo 是 T03 需要的设备信息子集（查接收设备是否存在/是否已解绑）。
type DeviceInfo struct {
	ID      string
	UserID  string
	Name    string
	Revoked bool
}

// LookupDeviceInAccount 在账号内查设备：不存在或不属于该账号返回
// found=false（protocol §1.2：跨账号一律 404，不泄露存在性）。
//
// 默认实现直接查 T02 维护的 devices 表（列名按 AGENT.md §3：
// id / user_id / name / revoked_at）。装配时若 T02 提供了等价的
// devices 服务接口，可在 transfers 层注入自己的 DeviceDirectory 替代。
func (s *TransferStore) LookupDeviceInAccount(ctx context.Context, userID, deviceID string) (DeviceInfo, bool, error) {
	var info DeviceInfo
	var revokedAt sql.NullString
	err := s.db.QueryRowContext(ctx, `
		SELECT id, user_id, name, revoked_at FROM devices
		WHERE id = ? AND user_id = ?`, deviceID, userID).
		Scan(&info.ID, &info.UserID, &info.Name, &revokedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return DeviceInfo{}, false, nil
	}
	if err != nil {
		return DeviceInfo{}, false, fmt.Errorf("store: lookup device: %w", err)
	}
	info.Revoked = revokedAt.Valid
	return info, true, nil
}
