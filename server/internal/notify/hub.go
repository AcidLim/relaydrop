package notify

import (
	"encoding/json"
	"errors"
	"log/slog"
	"sync"
	"sync/atomic"
	"time"
)

// ErrTooManyConnections 表示连接数达到上限（全局/账号/设备任一），
// HTTP 层映射为 429 rate_limited，客户端退避后重试或走轮询兜底。
var ErrTooManyConnections = errors.New("notify: too many websocket connections")

// Config 是 Hub 的上限与心跳参数，零值取默认值。
// 服务器只有 2 核 2G：上限的目的是防失控客户端把连接与内存吃满，
// 家用规模（个位数设备）离默认值很远。
type Config struct {
	MaxConnections  int           // 全局连接上限，默认 256
	MaxPerUser      int           // 单账号连接上限，默认 64
	MaxPerDevice    int           // 单设备连接上限，默认 4（App+CLI+调试）
	SendBuffer      int           // 每连接待发事件缓冲，默认 64；满即断慢消费者
	PingInterval    time.Duration // 服务端原生 ping 间隔，默认 30s
	PongWait        time.Duration // 无任何帧（含 pong）的读超时，默认 75s
	WriteTimeout    time.Duration // 单帧写超时，默认 10s
	MaxMessageBytes int64         // 客户端单条消息上限，默认 64KiB
}

func (c Config) withDefaults() Config {
	if c.MaxConnections <= 0 {
		c.MaxConnections = 256
	}
	if c.MaxPerUser <= 0 {
		c.MaxPerUser = 64
	}
	if c.MaxPerDevice <= 0 {
		c.MaxPerDevice = 4
	}
	if c.SendBuffer <= 0 {
		c.SendBuffer = 64
	}
	if c.PingInterval <= 0 {
		c.PingInterval = 30 * time.Second
	}
	if c.PongWait <= 0 {
		c.PongWait = 75 * time.Second
	}
	if c.WriteTimeout <= 0 {
		c.WriteTimeout = 10 * time.Second
	}
	if c.MaxMessageBytes <= 0 {
		c.MaxMessageBytes = 64 << 10
	}
	return c
}

// Hub 管理全部 WebSocket 连接并按账号/设备定向推送事件。
//
// 定向规则：
//   - 传输事件按设备 ID 定向（收发双方设备），设备 ID 全局唯一，
//     只有该设备以有效 token 建立的连接能收到，不跨账号泄露；
//   - 设备上下线/解绑事件按账号广播（排除事件主体设备本身）。
//
// 慢消费者策略：每连接有界缓冲，发布永不阻塞；缓冲满说明
// 对端读不动（网络假死或客户端 bug），直接断开该连接，
// 客户端重连后靠 REST 对账补齐状态——事件只是提示，丢弃安全。
type Hub struct {
	cfg    Config
	logger *slog.Logger
	now    func() time.Time

	mu       sync.Mutex
	closed   bool
	conns    map[*Conn]struct{}
	byDevice map[string]map[*Conn]struct{}
	byUser   map[string]map[*Conn]struct{}
}

// NewHub 创建 Hub。logger 可空。
func NewHub(cfg Config, logger *slog.Logger) *Hub {
	if logger == nil {
		logger = slog.Default()
	}
	return &Hub{
		cfg:      cfg.withDefaults(),
		logger:   logger,
		now:      time.Now,
		conns:    make(map[*Conn]struct{}),
		byDevice: make(map[string]map[*Conn]struct{}),
		byUser:   make(map[string]map[*Conn]struct{}),
	}
}

// Config 返回生效配置（httpapi 握手时取消息上限等参数）。
func (h *Hub) Config() Config { return h.cfg }

// ConnCount 返回当前连接总数（含握手中的预留）。
func (h *Hub) ConnCount() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	return len(h.conns)
}

// Reserve 为已通过鉴权的设备预留一个连接名额。
// 分两步（Reserve → 握手 → Attach）是为了在升级前就能以
// 普通 HTTP 错误拒绝超限连接，而不是升级后再发 close 帧。
// 握手失败时调用方必须 Conn.Close 释放名额。
func (h *Hub) Reserve(userID, deviceID string) (*Conn, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.closed ||
		len(h.conns) >= h.cfg.MaxConnections ||
		len(h.byUser[userID]) >= h.cfg.MaxPerUser ||
		len(h.byDevice[deviceID]) >= h.cfg.MaxPerDevice {
		return nil, ErrTooManyConnections
	}
	c := &Conn{
		hub:      h,
		userID:   userID,
		deviceID: deviceID,
		send:     make(chan []byte, h.cfg.SendBuffer),
		done:     make(chan struct{}),
	}
	h.conns[c] = struct{}{}
	addTo(h.byDevice, deviceID, c)
	addTo(h.byUser, userID, c)
	return c, nil
}

func addTo(m map[string]map[*Conn]struct{}, key string, c *Conn) {
	set, ok := m[key]
	if !ok {
		set = make(map[*Conn]struct{})
		m[key] = set
	}
	set[c] = struct{}{}
}

func removeFrom(m map[string]map[*Conn]struct{}, key string, c *Conn) {
	if set, ok := m[key]; ok {
		delete(set, c)
		if len(set) == 0 {
			delete(m, key)
		}
	}
}

// PublishToDevices 把事件定向推给指定设备的全部连接（去重）。
// Seq 与 TS 由 Hub 统一赋值（调用方传的会被覆盖）。
func (h *Hub) PublishToDevices(deviceIDs []string, ev Event) {
	h.mu.Lock()
	targets := make(map[*Conn]struct{})
	for _, id := range deviceIDs {
		for c := range h.byDevice[id] {
			if c.attached {
				targets[c] = struct{}{}
			}
		}
	}
	h.mu.Unlock()
	h.deliver(targets, ev)
}

// PublishToUser 把事件广播给账号的全部连接，可排除某台设备
// （设备上下线事件不发给主体设备自己）。
func (h *Hub) PublishToUser(userID, excludeDeviceID string, ev Event) {
	h.mu.Lock()
	targets := make(map[*Conn]struct{})
	for c := range h.byUser[userID] {
		if c.attached && c.deviceID != excludeDeviceID {
			targets[c] = struct{}{}
		}
	}
	h.mu.Unlock()
	h.deliver(targets, ev)
}

// deliver 非阻塞投递；缓冲满的连接按慢消费者断开。
// 序号按连接独立分配（见 Event.Seq 说明），故逐连接序列化；
// 家用规模下目标连接个位数，成本可忽略。
func (h *Hub) deliver(targets map[*Conn]struct{}, ev Event) {
	if len(targets) == 0 {
		return
	}
	ev.TS = h.now().UTC().Truncate(time.Second)
	for c := range targets {
		perConn := ev
		perConn.Seq = c.seq.Add(1)
		payload, err := json.Marshal(perConn)
		if err != nil {
			// Event 字段全是基础类型，理论上不会失败。
			h.logger.Error("notify: marshal event", "err", err)
			continue
		}
		select {
		case c.send <- payload:
		default:
			// 不阻塞发布者（HTTP 请求路径）；断开后客户端重连对账。
			go c.Close(CloseTryAgainLater, "slow consumer")
		}
	}
}

// RevokeDevice 处理设备解绑：通知同账号其他设备、
// 关闭该设备的全部连接（凭证已吊销，不能再收推送）。
// 设备当前无连接时无事可做——其他设备靠 REST 刷新看到列表变化，
// 因为此时 Hub 不知道该设备属于哪个账号（不查库，保持 notify 无存储依赖）。
func (h *Hub) RevokeDevice(deviceID string) {
	h.mu.Lock()
	var userID string
	targets := make([]*Conn, 0, len(h.byDevice[deviceID]))
	for c := range h.byDevice[deviceID] {
		userID = c.userID
		c.suppressOffline = true // 已发 device.revoked，不再发 offline
		targets = append(targets, c)
	}
	h.mu.Unlock()
	if userID != "" {
		h.PublishToUser(userID, deviceID, Event{
			Type:     EventDeviceRevoked,
			DeviceID: deviceID,
		})
	}
	for _, c := range targets {
		c.Close(CloseNormal, "device revoked")
	}
}

// Close 关闭全部连接（服务关机时调用；劫持的连接不归
// http.Server.Shutdown 管，必须自己收尾）。
func (h *Hub) Close() {
	h.mu.Lock()
	h.closed = true
	targets := make([]*Conn, 0, len(h.conns))
	for c := range h.conns {
		c.suppressOffline = true
		targets = append(targets, c)
	}
	h.mu.Unlock()
	for _, c := range targets {
		c.Close(CloseGoingAway, "server shutting down")
	}
}

// unregister 把连接移出索引，返回它是否是该设备最后一条
// 已附着连接（决定是否广播 device.offline）。
func (h *Hub) unregister(c *Conn) (wasLastAttached bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	delete(h.conns, c)
	removeFrom(h.byDevice, c.deviceID, c)
	removeFrom(h.byUser, c.userID, c)
	if !c.attached {
		return false
	}
	for other := range h.byDevice[c.deviceID] {
		if other.attached {
			return false
		}
	}
	return true
}

// Conn 是一条已预留/已附着的设备连接。
type Conn struct {
	hub      *Hub
	userID   string
	deviceID string
	send     chan []byte
	done     chan struct{}

	seq             atomic.Uint64 // 本连接投递序号（hello 为 0）
	closeOnce       sync.Once
	attached        bool                   // 受 hub.mu 保护
	suppressOffline bool                   // 受 hub.mu 保护（解绑/关机时不发 offline）
	ws              atomic.Pointer[WSConn] // Attach 与并发 Close（解绑）之间无数据竞争
}

// Attach 把握手完成的 WS 连接附着到预留名额上，启动读写泵，
// 发送 hello 首帧；这是该设备第一条连接时广播 device.online。
// Attach 后调用方用 Wait 等待连接结束。
func (c *Conn) Attach(ws *WSConn) {
	h := c.hub
	c.ws.Store(ws)
	select {
	case <-c.done:
		// 握手期间已被解绑/关机关闭：不再启动泵。
		ws.Close(CloseNormal, "connection closed")
		return
	default:
	}
	ws.onActivity = func() {
		ws.SetReadDeadline(h.now().Add(h.cfg.PongWait))
	}
	ws.SetReadDeadline(h.now().Add(h.cfg.PongWait))

	h.mu.Lock()
	c.attached = true
	first := true
	for other := range h.byDevice[c.deviceID] {
		if other != c && other.attached {
			first = false
			break
		}
	}
	hello, _ := json.Marshal(Event{
		Type:                EventHello,
		Seq:                 0,
		TS:                  h.now().UTC().Truncate(time.Second),
		DeviceID:            c.deviceID,
		PingIntervalSeconds: int(h.cfg.PingInterval.Seconds()),
	})
	// hello 必须是首帧：在锁内入队。发布者同样持锁挑选 attached
	// 连接，故不可能有事件抢在 hello 前入队；缓冲此时为空，
	// 入队不会阻塞（SendBuffer 经 withDefaults 保证 >=1）。
	c.send <- hello
	h.mu.Unlock()
	go c.writePump()
	go c.readPump()
	if first {
		h.PublishToUser(c.userID, c.deviceID, Event{
			Type:     EventDeviceOnline,
			DeviceID: c.deviceID,
		})
	}
}

// Wait 阻塞到连接结束（对端关闭、慢消费者断开、解绑、关机）。
func (c *Conn) Wait() { <-c.done }

// Close 主动断开连接并发 close 帧（code/reason 见 RFC 6455）。
// 幂等，可并发调用。
func (c *Conn) Close(code int, reason string) {
	c.closeOnce.Do(func() {
		close(c.done)
		wasLast := c.hub.unregister(c)
		if ws := c.ws.Load(); ws != nil {
			ws.Close(code, reason)
		}
		c.announceOffline(wasLast)
	})
}

// teardown 是读泵发现对端已关闭/出错时的收尾：不回 close 帧
// （对端已关或连接已坏），只关 TCP 并注销。
func (c *Conn) teardown() {
	c.closeOnce.Do(func() {
		close(c.done)
		wasLast := c.hub.unregister(c)
		if ws := c.ws.Load(); ws != nil {
			ws.CloseTCP()
		}
		c.announceOffline(wasLast)
	})
}

func (c *Conn) announceOffline(wasLastAttached bool) {
	if !wasLastAttached {
		return
	}
	c.hub.mu.Lock()
	suppress := c.suppressOffline || c.hub.closed
	c.hub.mu.Unlock()
	if suppress {
		return
	}
	c.hub.PublishToUser(c.userID, c.deviceID, Event{
		Type:     EventDeviceOffline,
		DeviceID: c.deviceID,
	})
}

func (c *Conn) writePump() {
	ws := c.ws.Load()
	ticker := time.NewTicker(c.hub.cfg.PingInterval)
	defer ticker.Stop()
	for {
		select {
		case payload := <-c.send:
			if err := ws.WriteText(payload); err != nil {
				c.teardown()
				return
			}
		case <-ticker.C:
			if err := ws.WritePing(); err != nil {
				c.teardown()
				return
			}
		case <-c.done:
			return
		}
	}
}

// readPump 只处理客户端→服务端的应用层 ping；
// 其他消息忽略（协议未定义客户端上行事件，忽略保向前兼容），
// 二进制消息直接断开（本协议只有 JSON 文本帧）。
func (c *Conn) readPump() {
	ws := c.ws.Load()
	for {
		op, payload, err := ws.ReadMessage()
		if err != nil {
			c.teardown()
			return
		}
		// 收到任何消息都算活性，延长读截止。
		ws.SetReadDeadline(c.hub.now().Add(c.hub.cfg.PongWait))
		if op == opBinary {
			c.Close(CloseUnsupportedData, "binary messages not supported")
			return
		}
		var msg struct {
			Event string `json:"event"`
		}
		if json.Unmarshal(payload, &msg) == nil && msg.Event == "ping" {
			pong, _ := json.Marshal(Event{
				Type: EventPong,
				Seq:  c.seq.Load(),
				TS:   c.hub.now().UTC().Truncate(time.Second),
			})
			select {
			case c.send <- pong:
			default:
				go c.Close(CloseTryAgainLater, "slow consumer")
				return
			}
		}
	}
}
