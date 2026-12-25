package auth

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"time"
)

// GenerateToken 生成 device_token：32 字节密码学随机数，
// base64url 无填充编码（43 字符，protocol.md §1.2）。
// 返回明文（只在绑定响应出现一次）与服务端保存的 SHA-256 哈希。
func GenerateToken() (plain, hash string, err error) {
	var b [32]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", "", fmt.Errorf("auth: generate token: %w", err)
	}
	plain = base64.RawURLEncoding.EncodeToString(b[:])
	return plain, HashToken(plain), nil
}

// HashToken 计算 token 的 SHA-256 十六进制哈希（落库形式）。
func HashToken(plain string) string {
	sum := sha256.Sum256([]byte(plain))
	return hex.EncodeToString(sum[:])
}

// ValidTokenFormat 检查 token 是否为 43 字符 base64url 且解码为
// 32 字节。格式不对直接判 401，不查库。
func ValidTokenFormat(plain string) bool {
	if len(plain) != 43 {
		return false
	}
	b, err := base64.RawURLEncoding.DecodeString(plain)
	return err == nil && len(b) == 32
}

// Principal 是已通过认证的设备身份，由认证中间件注入请求 context。
//
// T03/T07 的用法（协调者约定的接口）：
//
//	p, ok := auth.DeviceFromContext(r.Context())
//	if !ok { /* 未过认证中间件，返回 401 */ }
//	// p.DeviceID / p.UserID 即当前设备与所属账号
type Principal struct {
	UserID     string
	DeviceID   string
	DeviceName string
	Platform   string
	// LastSeenAt 是认证时库里的 last_seen_at，中间件据此决定
	// 是否需要刷新（节流，避免每请求写库）。
	LastSeenAt time.Time
}

type principalContextKey struct{}

// WithPrincipal 把已认证设备身份注入 context（认证中间件调用）。
func WithPrincipal(ctx context.Context, p Principal) context.Context {
	return context.WithValue(ctx, principalContextKey{}, p)
}

// DeviceFromContext 取出中间件注入的设备身份。
// 第二个返回值 false 表示请求没经过认证中间件。
func DeviceFromContext(ctx context.Context) (Principal, bool) {
	p, ok := ctx.Value(principalContextKey{}).(Principal)
	return p, ok
}

// PrincipalFromContext 是 DeviceFromContext 的别名，语义相同。
func PrincipalFromContext(ctx context.Context) (Principal, bool) {
	return DeviceFromContext(ctx)
}
