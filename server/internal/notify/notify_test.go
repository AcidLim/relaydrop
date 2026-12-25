package notify

import (
	"bufio"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// --- 原始 WebSocket 测试客户端（帧级，不依赖第三方库） ---

type wsClient struct {
	conn   net.Conn
	reader *bufio.Reader
}

func dialWS(t *testing.T, srv *httptest.Server, userID, deviceID string) *wsClient {
	t.Helper()
	addr := strings.TrimPrefix(srv.URL, "http://")
	conn, err := net.DialTimeout("tcp", addr, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	keyBytes := make([]byte, 16)
	_, _ = rand.Read(keyBytes)
	key := base64.StdEncoding.EncodeToString(keyBytes)
	fmt.Fprintf(conn,
		"GET /ws?user=%s&device=%s HTTP/1.1\r\nHost: %s\r\n"+
			"Upgrade: websocket\r\nConnection: Upgrade\r\n"+
			"Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n",
		userID, deviceID, addr, key)
	reader := bufio.NewReader(conn)
	status, err := reader.ReadString('\n')
	if err != nil || !strings.Contains(status, "101") {
		t.Fatalf("handshake status %q err %v", status, err)
	}
	for {
		line, err := reader.ReadString('\n')
		if err != nil {
			t.Fatal(err)
		}
		if line == "\r\n" {
			break
		}
	}
	return &wsClient{conn: conn, reader: reader}
}

// readFrame 读一帧服务端帧（不掩码）。
func (c *wsClient) readFrame(t *testing.T) (int, []byte) {
	t.Helper()
	_ = c.conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	var header [2]byte
	if _, err := io.ReadFull(c.reader, header[:]); err != nil {
		t.Fatalf("read frame header: %v", err)
	}
	op := int(header[0] & 0x0F)
	length := int64(header[1] & 0x7F)
	switch length {
	case 126:
		var ext [2]byte
		_, _ = io.ReadFull(c.reader, ext[:])
		length = int64(binary.BigEndian.Uint16(ext[:]))
	case 127:
		var ext [8]byte
		_, _ = io.ReadFull(c.reader, ext[:])
		length = int64(binary.BigEndian.Uint64(ext[:]))
	}
	payload := make([]byte, length)
	if _, err := io.ReadFull(c.reader, payload); err != nil {
		t.Fatalf("read frame payload: %v", err)
	}
	return op, payload
}

// readEvent 读一帧文本事件并解析（跳过原生 ping 并自动回 pong）。
func (c *wsClient) readEvent(t *testing.T) Event {
	t.Helper()
	for {
		op, payload := c.readFrame(t)
		switch op {
		case opPing:
			c.writeFrame(t, opPong, payload)
			continue
		case opText:
			var ev Event
			if err := json.Unmarshal(payload, &ev); err != nil {
				t.Fatalf("event json %q: %v", payload, err)
			}
			return ev
		default:
			t.Fatalf("unexpected opcode %d payload %q", op, payload)
		}
	}
}

// writeFrame 写一帧掩码客户端帧。
func (c *wsClient) writeFrame(t *testing.T, op int, payload []byte) {
	t.Helper()
	c.writeFrameFin(t, true, op, payload)
}

func (c *wsClient) writeFrameFin(t *testing.T, fin bool, op int, payload []byte) {
	t.Helper()
	var mask [4]byte
	_, _ = rand.Read(mask[:])
	first := byte(op)
	if fin {
		first |= 0x80
	}
	var header []byte
	switch {
	case len(payload) < 126:
		header = []byte{first, 0x80 | byte(len(payload))}
	case len(payload) <= 0xFFFF:
		header = make([]byte, 4)
		header[0], header[1] = first, 0x80|126
		binary.BigEndian.PutUint16(header[2:], uint16(len(payload)))
	default:
		t.Fatalf("test payload too large")
	}
	frame := append(header, mask[:]...)
	for i, b := range payload {
		frame = append(frame, b^mask[i%4])
	}
	if _, err := c.conn.Write(frame); err != nil {
		t.Fatalf("write frame: %v", err)
	}
}

func newHubServer(t *testing.T, hub *Hub) *httptest.Server {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("GET /ws", func(w http.ResponseWriter, r *http.Request) {
		conn, err := hub.Reserve(r.URL.Query().Get("user"), r.URL.Query().Get("device"))
		if err != nil {
			http.Error(w, "too many", http.StatusTooManyRequests)
			return
		}
		cfg := hub.Config()
		ws, err := Accept(w, r, cfg.MaxMessageBytes, cfg.WriteTimeout)
		if err != nil {
			conn.Close(CloseNormal, "handshake failed")
			http.Error(w, "bad upgrade", http.StatusBadRequest)
			return
		}
		conn.Attach(ws)
		conn.Wait()
	})
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	t.Cleanup(hub.Close)
	return srv
}

func TestHelloAndTargetedPublish(t *testing.T) {
	hub := NewHub(Config{PingInterval: time.Hour}, nil)
	srv := newHubServer(t, hub)

	phone := dialWS(t, srv, "user1", "phone")
	if ev := phone.readEvent(t); ev.Type != EventHello || ev.DeviceID != "phone" {
		t.Fatalf("phone first frame = %+v, want hello", ev)
	}
	pc := dialWS(t, srv, "user1", "pc")
	if ev := pc.readEvent(t); ev.Type != EventHello {
		t.Fatalf("pc first frame = %+v, want hello", ev)
	}
	// pc 上线通知发给同账号的 phone。
	if ev := phone.readEvent(t); ev.Type != EventDeviceOnline || ev.DeviceID != "pc" {
		t.Fatalf("phone got %+v, want device.online pc", ev)
	}
	other := dialWS(t, srv, "user2", "stranger")
	_ = other.readEvent(t) // hello

	// 传输事件只定向收发双方，不串账号。
	hub.PublishToDevices([]string{"phone", "pc"}, Event{
		Type: EventTransferReady, TransferID: "t1", Status: "ready",
		SenderDeviceID: "phone", RecipientDeviceID: "pc",
	})
	evPC := pc.readEvent(t)
	evPhone := phone.readEvent(t)
	if evPC.Type != EventTransferReady || evPC.TransferID != "t1" {
		t.Fatalf("pc event = %+v", evPC)
	}
	// 序号按连接独立计：pc 首个事件 seq=1；phone 先收到
	// device.online(seq=1)，transfer.ready 为 seq=2，不误报丢帧。
	if evPC.Seq != 1 || evPhone.Seq != 2 {
		t.Fatalf("per-conn seq pc=%d phone=%d, want 1 and 2", evPC.Seq, evPhone.Seq)
	}
	// stranger 不应收到任何东西（短超时验证）。
	_ = other.conn.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
	var buf [2]byte
	if _, err := io.ReadFull(other.reader, buf[:]); err == nil {
		t.Fatalf("stranger received unexpected frame %v", buf)
	}
}

func TestAppPingPongAndFragmentation(t *testing.T) {
	hub := NewHub(Config{PingInterval: time.Hour}, nil)
	srv := newHubServer(t, hub)
	c := dialWS(t, srv, "u", "d")
	_ = c.readEvent(t) // hello

	// 应用层 ping（分片发送）→ pong 事件。
	c.writeFrameFin(t, false, opText, []byte(`{"event":"pi`))
	c.writeFrameFin(t, true, opContinuation, []byte(`ng"}`))
	if ev := c.readEvent(t); ev.Type != EventPong {
		t.Fatalf("got %+v, want pong", ev)
	}
	// 原生 ping → 原生 pong 帧，载荷原样。
	c.writeFrame(t, opPing, []byte("abc"))
	op, payload := c.readFrame(t)
	if op != opPong || string(payload) != "abc" {
		t.Fatalf("native pong op=%d payload=%q", op, payload)
	}
	// 未知上行消息忽略，连接保持。
	c.writeFrame(t, opText, []byte(`{"event":"whatever"}`))
	c.writeFrame(t, opText, []byte(`{"event":"ping"}`))
	if ev := c.readEvent(t); ev.Type != EventPong {
		t.Fatalf("after unknown msg got %+v, want pong", ev)
	}
}

func TestUnmaskedFrameRejected(t *testing.T) {
	hub := NewHub(Config{PingInterval: time.Hour}, nil)
	srv := newHubServer(t, hub)
	c := dialWS(t, srv, "u", "d")
	_ = c.readEvent(t)
	// 未掩码文本帧（违反 RFC 6455 §5.1）→ close 1002。
	_, _ = c.conn.Write([]byte{0x81, 0x02, 'h', 'i'})
	op, payload := c.readFrame(t)
	if op != opClose || len(payload) < 2 ||
		binary.BigEndian.Uint16(payload) != CloseProtocolError {
		t.Fatalf("op=%d payload=%v, want close 1002", op, payload)
	}
}

func TestBinaryMessageRejected(t *testing.T) {
	hub := NewHub(Config{PingInterval: time.Hour}, nil)
	srv := newHubServer(t, hub)
	c := dialWS(t, srv, "u", "d")
	_ = c.readEvent(t)
	c.writeFrame(t, opBinary, []byte{1, 2, 3})
	op, payload := c.readFrame(t)
	if op != opClose || binary.BigEndian.Uint16(payload) != CloseUnsupportedData {
		t.Fatalf("op=%d payload=%v, want close 1003", op, payload)
	}
}

func TestDeviceOfflineBroadcast(t *testing.T) {
	hub := NewHub(Config{PingInterval: time.Hour}, nil)
	srv := newHubServer(t, hub)
	phone := dialWS(t, srv, "u", "phone")
	_ = phone.readEvent(t)
	pc := dialWS(t, srv, "u", "pc")
	_ = pc.readEvent(t)
	_ = phone.readEvent(t) // device.online pc

	pc.conn.Close()
	if ev := phone.readEvent(t); ev.Type != EventDeviceOffline || ev.DeviceID != "pc" {
		t.Fatalf("got %+v, want device.offline pc", ev)
	}
}

func TestRevokeDevice(t *testing.T) {
	hub := NewHub(Config{PingInterval: time.Hour}, nil)
	srv := newHubServer(t, hub)
	phone := dialWS(t, srv, "u", "phone")
	_ = phone.readEvent(t)
	pc := dialWS(t, srv, "u", "pc")
	_ = pc.readEvent(t)
	_ = phone.readEvent(t) // online

	hub.RevokeDevice("pc")
	if ev := phone.readEvent(t); ev.Type != EventDeviceRevoked || ev.DeviceID != "pc" {
		t.Fatalf("got %+v, want device.revoked pc", ev)
	}
	// pc 连接被服务端关闭。
	op, _ := pc.readFrame(t)
	if op != opClose {
		t.Fatalf("pc op=%d, want close", op)
	}
	// 不再补发 device.offline（revoked 已涵盖）。
	_ = phone.conn.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
	var buf [2]byte
	if _, err := io.ReadFull(phone.reader, buf[:]); err == nil {
		t.Fatalf("unexpected extra frame after revoked: %v", buf)
	}
}

func TestConnectionLimits(t *testing.T) {
	hub := NewHub(Config{MaxConnections: 3, MaxPerUser: 2, MaxPerDevice: 1}, nil)
	c1, err := hub.Reserve("u1", "d1")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := hub.Reserve("u1", "d1"); err != ErrTooManyConnections {
		t.Fatalf("per-device limit err = %v", err)
	}
	c2, err := hub.Reserve("u1", "d2")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := hub.Reserve("u1", "d3"); err != ErrTooManyConnections {
		t.Fatalf("per-user limit err = %v", err)
	}
	c3, err := hub.Reserve("u2", "d4")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := hub.Reserve("u3", "d5"); err != ErrTooManyConnections {
		t.Fatalf("global limit err = %v", err)
	}
	// 释放后可再预留。
	c1.Close(CloseNormal, "")
	if _, err := hub.Reserve("u3", "d5"); err != nil {
		t.Fatalf("after release: %v", err)
	}
	c2.Close(CloseNormal, "")
	c3.Close(CloseNormal, "")
	hub.Close()
}

func TestSlowConsumerDisconnected(t *testing.T) {
	hub := NewHub(Config{SendBuffer: 2, PingInterval: time.Hour, WriteTimeout: time.Second}, nil)
	defer hub.Close()
	conn, err := hub.Reserve("u", "d")
	if err != nil {
		t.Fatal(err)
	}
	// net.Pipe 无缓冲：写泵写 hello 时阻塞（对端没人读），
	// 后续事件填满缓冲后，发布应断开该慢消费者且不阻塞发布者。
	serverEnd, clientEnd := net.Pipe()
	defer clientEnd.Close()
	ws := &WSConn{
		netConn:         serverEnd,
		reader:          bufio.NewReader(serverEnd),
		maxMessageBytes: 64 << 10,
		writeTimeout:    time.Second,
	}
	conn.Attach(ws)
	for i := 0; i < 10; i++ {
		hub.PublishToDevices([]string{"d"}, Event{Type: EventTransferReady, TransferID: "t"})
	}
	select {
	case <-conn.done:
	case <-time.After(3 * time.Second):
		t.Fatal("slow consumer was not disconnected")
	}
	if hub.ConnCount() != 0 {
		t.Fatalf("conn count = %d, want 0", hub.ConnCount())
	}
}

func TestObserveMiddleware(t *testing.T) {
	hub := NewHub(Config{PingInterval: time.Hour}, nil)
	srv := newHubServer(t, hub)
	pc := dialWS(t, srv, "u", "pc")
	_ = pc.readEvent(t) // hello

	backend := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if strings.HasSuffix(r.URL.Path, "/cancel") {
			w.WriteHeader(http.StatusConflict)
			_, _ = w.Write([]byte(`{"error":{"code":"invalid_state_transition"}}`))
			return
		}
		_, _ = w.Write([]byte(`{"id":"t9","status":"ready",` +
			`"sender_device_id":"phone","recipient_device_id":"pc"}`))
	})
	observed := httptest.NewServer(hub.Observe(backend))
	defer observed.Close()

	resp, err := http.Post(observed.URL+"/api/v1/transfers/t9/complete", "application/json", nil)
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("complete resp %v err %v", resp, err)
	}
	resp.Body.Close()
	if ev := pc.readEvent(t); ev.Type != EventTransferReady || ev.TransferID != "t9" {
		t.Fatalf("got %+v, want transfer.ready t9", ev)
	}

	// 失败响应不发事件。
	resp, err = http.Post(observed.URL+"/api/v1/transfers/t9/cancel", "application/json", nil)
	if err != nil || resp.StatusCode != 409 {
		t.Fatalf("cancel resp %v err %v", resp, err)
	}
	resp.Body.Close()
	_ = pc.conn.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
	var buf [2]byte
	if _, err := io.ReadFull(pc.reader, buf[:]); err == nil {
		t.Fatalf("event published for failed transition: %v", buf)
	}
}
