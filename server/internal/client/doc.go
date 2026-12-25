// Package client 是 RelayDrop 协议（docs/protocol.md）的 Go 客户端实现，
// 供 relaydrop-cli 使用，也可被集成测试复用。
//
// 职责边界：只做 HTTP 协议、本地配置（XDG + token 文件）与分块传输编排，
// 不做终端交互与输出格式化（那是 cmd/relaydrop-cli 的事）。
// 全部文件 IO 流式进行，不把整个文件读入内存。
package client
