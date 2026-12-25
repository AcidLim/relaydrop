package notify

// 本文件是 RFC 6455 WebSocket 服务端的最小实现，只用标准库。
//
// 为什么不用 coder/websocket 等第三方库：AGENT.md 要求服务端
// 标准库为主、依赖克制；本项目只需要服务端单向推送 JSON 文本帧
// + ping/pong/close 控制帧，不需要压缩扩展、子协议协商、
// 客户端拨号等完整功能。手写子集约 300 行，行为完全可控，
// 且有原始 TCP 帧级测试 + Dart 客户端互通演示兜底。
// 若将来需要 permessage-deflate 或浏览器客户端，再评估引入库。
//
// 支持：握手校验、文本/二进制消息（含分片重组）、ping→pong、
// close 握手、客户端帧强制掩码、消息大小上限。
// 不支持：扩展（RSV 位非 0 直接协议错误）、子协议。

import (
	"bufio"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"
)

// WebSocket 操作码（RFC 6455 §5.2）。
const (
	opContinuation = 0x0
	opText         = 0x1
	opBinary       = 0x2
	opClose        = 0x8
	opPing         = 0x9
	opPong         = 0xA
)

// WebSocket 关闭码（RFC 6455 §7.4）。
const (
	CloseNormal          = 1000
	CloseGoingAway       = 1001
	CloseProtocolError   = 1002
	CloseUnsupportedData = 1003
	CloseMessageTooBig   = 1009
	CloseTryAgainLater   = 1013
)

var (
	// ErrNotWebSocket 表示请求不是合法的 WebSocket 升级请求。
	ErrNotWebSocket = errors.New("notify: not a websocket upgrade request")
	// ErrClosed 表示对端已发送 close 帧（或连接已关闭）。
	ErrClosed = errors.New("notify: websocket closed")
)

const wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

// WSConn 是一条已完成握手的 WebSocket 连接。
// 写操作可并发调用（内部互斥）；读操作只能由一个 goroutine 调用。
type WSConn struct {
	netConn net.Conn
	reader  *bufio.Reader

	writeMu   sync.Mutex
	closeSent atomic.Bool
	tcpClosed atomic.Bool

	maxMessageBytes int64
	writeTimeout    time.Duration
	// onActivity 在收到 ping/pong 时调用，供上层延长读截止时间。
	onActivity func()
}

// Accept 校验升级请求并完成握手，劫持连接返回 WSConn。
// 校验失败返回 ErrNotWebSocket（调用方映射为 400），
// 此时尚未写任何响应。maxMessageBytes 是单条消息上限（<=0 用 64KiB）。
func Accept(w http.ResponseWriter, r *http.Request, maxMessageBytes int64, writeTimeout time.Duration) (*WSConn, error) {
	if r.Method != http.MethodGet ||
		!headerHasToken(r.Header, "Upgrade", "websocket") ||
		!headerHasToken(r.Header, "Connection", "upgrade") ||
		r.Header.Get("Sec-WebSocket-Version") != "13" {
		return nil, ErrNotWebSocket
	}
	key := r.Header.Get("Sec-WebSocket-Key")
	rawKey, err := base64.StdEncoding.DecodeString(key)
	if err != nil || len(rawKey) != 16 {
		return nil, ErrNotWebSocket
	}
	hijacker, ok := w.(http.Hijacker)
	if !ok {
		return nil, fmt.Errorf("notify: response writer does not support hijack")
	}
	netConn, buf, err := hijacker.Hijack()
	if err != nil {
		return nil, fmt.Errorf("notify: hijack: %w", err)
	}
	sum := sha1.Sum([]byte(key + wsGUID))
	accept := base64.StdEncoding.EncodeToString(sum[:])
	// 握手响应手写：劫持后 http.Server 不再管理这条连接。
	// 鉴权走 Authorization 头（非 Cookie），不存在 CSWSH 问题，
	// 故不校验 Origin（原生客户端本就不带 Origin）。
	_, err = fmt.Fprintf(buf,
		"HTTP/1.1 101 Switching Protocols\r\n"+
			"Upgrade: websocket\r\n"+
			"Connection: Upgrade\r\n"+
			"Sec-WebSocket-Accept: %s\r\n\r\n", accept)
	if err == nil {
		err = buf.Flush()
	}
	if err != nil {
		_ = netConn.Close()
		return nil, fmt.Errorf("notify: write handshake: %w", err)
	}
	if maxMessageBytes <= 0 {
		maxMessageBytes = 64 << 10
	}
	if writeTimeout <= 0 {
		writeTimeout = 10 * time.Second
	}
	// buf.Reader 可能已缓冲客户端先发的帧，必须沿用。
	return &WSConn{
		netConn:         netConn,
		reader:          buf.Reader,
		maxMessageBytes: maxMessageBytes,
		writeTimeout:    writeTimeout,
	}, nil
}

func headerHasToken(h http.Header, name, token string) bool {
	for _, value := range h.Values(name) {
		for _, part := range strings.Split(value, ",") {
			if strings.EqualFold(strings.TrimSpace(part), token) {
				return true
			}
		}
	}
	return false
}

// SetReadDeadline 设置读截止时间（心跳超时判定用）。
func (c *WSConn) SetReadDeadline(t time.Time) {
	_ = c.netConn.SetReadDeadline(t)
}

// ReadMessage 读一条完整消息（重组分片，自动回复 ping、
// 处理 pong 与 close）。返回操作码（opText/opBinary）与载荷。
// 对端正常关闭时返回 ErrClosed；协议错误时先发 close 帧再返回错误。
func (c *WSConn) ReadMessage() (int, []byte, error) {
	var (
		msgOp   int
		payload []byte
		started bool
	)
	for {
		fin, op, data, err := c.readFrame()
		if err != nil {
			return 0, nil, err
		}
		switch op {
		case opPing:
			c.activity()
			if err := c.writeFrame(opPong, data); err != nil {
				return 0, nil, err
			}
		case opPong:
			c.activity()
		case opClose:
			// 回复 close 帧完成握手（RFC 6455 §5.5.1），然后关 TCP。
			_ = c.sendClose(CloseNormal, "")
			c.CloseTCP()
			return 0, nil, ErrClosed
		case opText, opBinary:
			if started {
				return 0, nil, c.protocolError("new message before fragmented message finished")
			}
			msgOp, payload, started = op, data, true
			if fin {
				return c.finishMessage(msgOp, payload)
			}
		case opContinuation:
			if !started {
				return 0, nil, c.protocolError("continuation frame without message")
			}
			payload = append(payload, data...)
			if int64(len(payload)) > c.maxMessageBytes {
				_ = c.sendClose(CloseMessageTooBig, "message too big")
				c.CloseTCP()
				return 0, nil, fmt.Errorf("notify: message exceeds %d bytes", c.maxMessageBytes)
			}
			if fin {
				return c.finishMessage(msgOp, payload)
			}
		default:
			return 0, nil, c.protocolError("unknown opcode")
		}
	}
}

func (c *WSConn) finishMessage(op int, payload []byte) (int, []byte, error) {
	if op == opText && !utf8.Valid(payload) {
		return 0, nil, c.protocolError("text message is not valid UTF-8")
	}
	return op, payload, nil
}

func (c *WSConn) activity() {
	if c.onActivity != nil {
		c.onActivity()
	}
}

func (c *WSConn) protocolError(msg string) error {
	_ = c.sendClose(CloseProtocolError, msg)
	c.CloseTCP()
	return fmt.Errorf("notify: protocol error: %s", msg)
}

// readFrame 读一帧。客户端帧必须掩码（RFC 6455 §5.1），
// 控制帧不得分片且载荷 <=125 字节（§5.5）。
func (c *WSConn) readFrame() (fin bool, op int, payload []byte, err error) {
	var header [2]byte
	if _, err := io.ReadFull(c.reader, header[:]); err != nil {
		return false, 0, nil, err
	}
	fin = header[0]&0x80 != 0
	if header[0]&0x70 != 0 {
		return false, 0, nil, c.protocolError("RSV bits set without negotiated extension")
	}
	op = int(header[0] & 0x0F)
	masked := header[1]&0x80 != 0
	if !masked {
		return false, 0, nil, c.protocolError("client frame not masked")
	}
	length := int64(header[1] & 0x7F)
	switch length {
	case 126:
		var ext [2]byte
		if _, err := io.ReadFull(c.reader, ext[:]); err != nil {
			return false, 0, nil, err
		}
		length = int64(binary.BigEndian.Uint16(ext[:]))
	case 127:
		var ext [8]byte
		if _, err := io.ReadFull(c.reader, ext[:]); err != nil {
			return false, 0, nil, err
		}
		length = int64(binary.BigEndian.Uint64(ext[:]))
		if length < 0 {
			return false, 0, nil, c.protocolError("invalid frame length")
		}
	}
	isControl := op >= opClose
	if isControl && (!fin || length > 125) {
		return false, 0, nil, c.protocolError("invalid control frame")
	}
	if !isControl && length > c.maxMessageBytes {
		_ = c.sendClose(CloseMessageTooBig, "message too big")
		c.CloseTCP()
		return false, 0, nil, fmt.Errorf("notify: frame exceeds %d bytes", c.maxMessageBytes)
	}
	var mask [4]byte
	if _, err := io.ReadFull(c.reader, mask[:]); err != nil {
		return false, 0, nil, err
	}
	payload = make([]byte, length)
	if _, err := io.ReadFull(c.reader, payload); err != nil {
		return false, 0, nil, err
	}
	for i := range payload {
		payload[i] ^= mask[i%4]
	}
	return fin, op, payload, nil
}

// WriteText 发送一条文本消息（服务端帧不掩码）。
func (c *WSConn) WriteText(payload []byte) error {
	return c.writeFrame(opText, payload)
}

// WritePing 发送原生 ping 控制帧，对端自动回 pong。
func (c *WSConn) WritePing() error {
	return c.writeFrame(opPing, nil)
}

func (c *WSConn) writeFrame(op int, payload []byte) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	return c.writeFrameLocked(op, payload)
}

func (c *WSConn) writeFrameLocked(op int, payload []byte) error {
	if c.tcpClosed.Load() {
		return ErrClosed
	}
	_ = c.netConn.SetWriteDeadline(time.Now().Add(c.writeTimeout))
	var header []byte
	switch {
	case len(payload) < 126:
		header = []byte{0x80 | byte(op), byte(len(payload))}
	case len(payload) <= 0xFFFF:
		header = make([]byte, 4)
		header[0] = 0x80 | byte(op)
		header[1] = 126
		binary.BigEndian.PutUint16(header[2:], uint16(len(payload)))
	default:
		header = make([]byte, 10)
		header[0] = 0x80 | byte(op)
		header[1] = 127
		binary.BigEndian.PutUint64(header[2:], uint64(len(payload)))
	}
	if _, err := c.netConn.Write(header); err != nil {
		return err
	}
	if len(payload) > 0 {
		if _, err := c.netConn.Write(payload); err != nil {
			return err
		}
	}
	return nil
}

// sendClose 发送 close 帧（只发一次）。写锁被慢写占住时
// 不阻塞等待：直接放弃发帧，由调用方关 TCP。
func (c *WSConn) sendClose(code int, reason string) error {
	if !c.closeSent.CompareAndSwap(false, true) {
		return nil
	}
	if len(reason) > 123 {
		reason = reason[:123]
	}
	payload := make([]byte, 2+len(reason))
	binary.BigEndian.PutUint16(payload, uint16(code))
	copy(payload[2:], reason)
	if !c.writeMu.TryLock() {
		return ErrClosed
	}
	defer c.writeMu.Unlock()
	return c.writeFrameLocked(opClose, payload)
}

// Close 发 close 帧后关闭 TCP（服务端主动断开：慢消费者、
// 解绑、关机等）。重复调用无副作用。
func (c *WSConn) Close(code int, reason string) {
	_ = c.sendClose(code, reason)
	c.CloseTCP()
}

// CloseTCP 直接关闭底层 TCP，不发 close 帧。
func (c *WSConn) CloseTCP() {
	if c.tcpClosed.CompareAndSwap(false, true) {
		_ = c.netConn.Close()
	}
}
