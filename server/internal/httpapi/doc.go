// Package httpapi 是 HTTP 路由、认证中间件与统一错误格式。
// T02 实现 server-info/auth/devices 路由（auth_*/devices_* 文件）；
// T03 以独立文件追加 transfer 路由，复用 RequireAuth 与 WriteError。
package httpapi
