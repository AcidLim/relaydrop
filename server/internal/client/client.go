package client

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// Client 是 RelayDrop 协议客户端。一个 Client 对应一个服务器 + 一台已绑定设备
// （绑定前 Token 为空，只能调 ServerInfo 与 Bind）。
type Client struct {
	BaseURL    string // 规范化后的服务器根地址，如 https://example.com（可含路径前缀）
	Token      string // device_token，绑定后持有；不得打日志
	HTTPClient *http.Client
	UserAgent  string
}

// New 创建客户端。server 可写成 example.com:8080（自动补 http://）、
// http://host:port、https://host，甚至带 /api/v1 后缀（会被剥掉）。
func New(server, token string) (*Client, error) {
	base, err := NormalizeServerURL(server)
	if err != nil {
		return nil, err
	}
	return &Client{
		BaseURL: base,
		Token:   token,
		HTTPClient: &http.Client{
			// 不设整体超时：大文件分块/下载可能很久，靠 context 控制。
			Transport: &http.Transport{
				DialContext:           (&net.Dialer{Timeout: 10 * time.Second}).DialContext,
				TLSHandshakeTimeout:   10 * time.Second,
				ResponseHeaderTimeout: 60 * time.Second,
			},
		},
		UserAgent: "relaydrop-cli/0.1.0",
	}, nil
}

// NormalizeServerURL 规范化用户填写的服务器地址。
func NormalizeServerURL(server string) (string, error) {
	s := strings.TrimSpace(server)
	if s == "" {
		return "", errors.New("服务器地址为空")
	}
	if !strings.Contains(s, "://") {
		s = "http://" + s
	}
	u, err := url.Parse(s)
	if err != nil {
		return "", fmt.Errorf("服务器地址不合法: %w", err)
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return "", fmt.Errorf("服务器地址只支持 http/https，收到 %q", u.Scheme)
	}
	if u.Host == "" {
		return "", errors.New("服务器地址缺少主机名")
	}
	// 容忍用户把 API 基础路径也填进来。
	u.Path = strings.TrimSuffix(strings.TrimSuffix(u.Path, "/"), "/api/v1")
	u.RawQuery = ""
	u.Fragment = ""
	return strings.TrimSuffix(u.String(), "/"), nil
}

// IsPlainHTTPRemote 报告该地址是否为非本机的明文 HTTP。
// AGENT.md §7：对非 localhost 的明文连接要显式警告（token 与文件裸奔）。
func IsPlainHTTPRemote(server string) bool {
	u, err := url.Parse(server)
	if err != nil || u.Scheme != "http" {
		return false
	}
	host := u.Hostname()
	if host == "localhost" {
		return false
	}
	ip := net.ParseIP(host)
	return ip == nil || !ip.IsLoopback()
}

// IsCode 判断 err 是否为指定 code 的 APIError。
func IsCode(err error, code string) bool {
	var apiErr *APIError
	return errors.As(err, &apiErr) && apiErr.Code == code
}

// IsTransport 判断 err 是否为网络层错误。
func IsTransport(err error) bool {
	var tErr *TransportError
	return errors.As(err, &tErr)
}

func (c *Client) newRequest(ctx context.Context, method, path string, body io.Reader) (*http.Request, error) {
	req, err := http.NewRequestWithContext(ctx, method, c.BaseURL+"/api/v1"+path, body)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("X-RelayDrop-Protocol", ProtocolVersion)
	if c.UserAgent != "" {
		req.Header.Set("User-Agent", c.UserAgent)
	}
	if c.Token != "" {
		req.Header.Set("Authorization", "Bearer "+c.Token)
	}
	return req, nil
}

// parseError 把非 2xx 响应解析为 APIError；响应体不是统一错误格式时兜底合成。
func parseError(resp *http.Response) error {
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	var body struct {
		Error struct {
			Code    string          `json:"code"`
			Message string          `json:"message"`
			Details json.RawMessage `json:"details"`
		} `json:"error"`
	}
	apiErr := &APIError{Status: resp.StatusCode, RetryAfter: resp.Header.Get("Retry-After")}
	if err := json.Unmarshal(raw, &body); err == nil && body.Error.Code != "" {
		apiErr.Code = body.Error.Code
		apiErr.Message = body.Error.Message
		apiErr.Details = body.Error.Details
	} else {
		apiErr.Code = "http_" + strconv.Itoa(resp.StatusCode)
		apiErr.Message = strings.TrimSpace(resp.Status)
	}
	return apiErr
}

// doJSON 发 JSON 请求并把响应解码到 out（out 可为 nil，如 204）。
func (c *Client) doJSON(ctx context.Context, method, path string, in, out any) error {
	var body io.Reader
	if in != nil {
		raw, err := json.Marshal(in)
		if err != nil {
			return err
		}
		body = bytes.NewReader(raw)
	}
	req, err := c.newRequest(ctx, method, path, body)
	if err != nil {
		return err
	}
	if in != nil {
		req.Header.Set("Content-Type", "application/json; charset=utf-8")
	}
	resp, err := c.HTTPClient.Do(req)
	if err != nil {
		return &TransportError{Op: method + " " + path, Err: err}
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return parseError(resp)
	}
	if out == nil || resp.StatusCode == http.StatusNoContent {
		io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<20))
		return nil
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 16<<20)).Decode(out); err != nil {
		return fmt.Errorf("解析服务端响应失败: %w", err)
	}
	return nil
}

// ServerInfo 拉取服务器信息（无需认证，protocol.md §2）。
func (c *Client) ServerInfo(ctx context.Context) (*ServerInfo, error) {
	var info ServerInfo
	if err := c.doJSON(ctx, http.MethodGet, "/server-info", nil, &info); err != nil {
		return nil, err
	}
	return &info, nil
}

// Bind 用账号密码绑定本机，成功后把 token 存入 Client 并返回响应。
func (c *Client) Bind(ctx context.Context, username, password, deviceName, platform, appVersion string) (*BindResponse, error) {
	var req BindRequest
	req.Username = username
	req.Password = password
	req.Device.Name = deviceName
	req.Device.Platform = platform
	req.Device.AppVersion = appVersion
	var resp BindResponse
	if err := c.doJSON(ctx, http.MethodPost, "/auth/bind", req, &resp); err != nil {
		return nil, err
	}
	c.Token = resp.DeviceToken
	return &resp, nil
}

// Devices 返回同账号全部未解绑设备（含本机）。
func (c *Client) Devices(ctx context.Context) ([]Device, error) {
	var resp struct {
		Items []Device `json:"items"`
	}
	if err := c.doJSON(ctx, http.MethodGet, "/devices", nil, &resp); err != nil {
		return nil, err
	}
	return resp.Items, nil
}

// Heartbeat 刷新本机在线状态并拿到收件箱待处理数。
func (c *Client) Heartbeat(ctx context.Context) (*HeartbeatResponse, error) {
	var resp HeartbeatResponse
	if err := c.doJSON(ctx, http.MethodPost, "/devices/me/heartbeat", struct{}{}, &resp); err != nil {
		return nil, err
	}
	return &resp, nil
}

// UnbindSelf 解绑本机（DELETE /devices/me），此后 token 立即失效。
func (c *Client) UnbindSelf(ctx context.Context) error {
	return c.doJSON(ctx, http.MethodDelete, "/devices/me", nil, nil)
}

// UnbindDevice 远程解绑同账号的其他设备。
func (c *Client) UnbindDevice(ctx context.Context, deviceID string) error {
	return c.doJSON(ctx, http.MethodDelete, "/devices/"+url.PathEscape(deviceID), nil, nil)
}

// CreateTransfer 创建传输并预留配额（protocol.md §5.1）。
func (c *Client) CreateTransfer(ctx context.Context, req CreateTransferRequest) (*Transfer, error) {
	if req.Type == "" {
		req.Type = "files"
	}
	var t Transfer
	if err := c.doJSON(ctx, http.MethodPost, "/transfers", req, &t); err != nil {
		return nil, err
	}
	return &t, nil
}

// GetTransfer 取单个传输详情（发送方/接收方设备可调用）。
func (c *Client) GetTransfer(ctx context.Context, transferID string) (*Transfer, error) {
	var t Transfer
	if err := c.doJSON(ctx, http.MethodGet, "/transfers/"+url.PathEscape(transferID), nil, &t); err != nil {
		return nil, err
	}
	return &t, nil
}

// Inbox 返回本机收件箱（ready/accepted），游标分页。
func (c *Client) Inbox(ctx context.Context, limit int, cursor string) (*TransferPage, error) {
	q := url.Values{}
	if limit > 0 {
		q.Set("limit", strconv.Itoa(limit))
	}
	if cursor != "" {
		q.Set("cursor", cursor)
	}
	path := "/inbox"
	if len(q) > 0 {
		path += "?" + q.Encode()
	}
	var page TransferPage
	if err := c.doJSON(ctx, http.MethodGet, path, nil, &page); err != nil {
		return nil, err
	}
	return &page, nil
}

// ListTransfers 返回本机发送或接收的传输记录（protocol.md §6.2）。
func (c *Client) ListTransfers(ctx context.Context, role, status string, limit int, cursor string) (*TransferPage, error) {
	q := url.Values{"role": {role}}
	if status != "" {
		q.Set("status", status)
	}
	if limit > 0 {
		q.Set("limit", strconv.Itoa(limit))
	}
	if cursor != "" {
		q.Set("cursor", cursor)
	}
	var page TransferPage
	if err := c.doJSON(ctx, http.MethodGet, "/transfers?"+q.Encode(), nil, &page); err != nil {
		return nil, err
	}
	return &page, nil
}

func (c *Client) transferAction(ctx context.Context, transferID, action string) (*Transfer, error) {
	var t Transfer
	path := "/transfers/" + url.PathEscape(transferID) + "/" + action
	if err := c.doJSON(ctx, http.MethodPost, path, struct{}{}, &t); err != nil {
		return nil, err
	}
	return &t, nil
}

// Complete 完成上传，服务端校验整文件哈希后转 ready（幂等）。
func (c *Client) Complete(ctx context.Context, transferID string) (*Transfer, error) {
	return c.transferAction(ctx, transferID, "complete")
}

// Accept 接受传输（ready -> accepted，幂等）。
func (c *Client) Accept(ctx context.Context, transferID string) (*Transfer, error) {
	return c.transferAction(ctx, transferID, "accept")
}

// Reject 拒收传输（仅 ready，幂等）。
func (c *Client) Reject(ctx context.Context, transferID string) (*Transfer, error) {
	return c.transferAction(ctx, transferID, "reject")
}

// Cancel 取消自己发送的传输（uploading/ready，幂等）。
func (c *Client) Cancel(ctx context.Context, transferID string) (*Transfer, error) {
	return c.transferAction(ctx, transferID, "cancel")
}

// Ack 确认全部文件已下载并校验哈希，服务端删暂存文件（幂等）。
func (c *Client) Ack(ctx context.Context, transferID string) (*Transfer, error) {
	return c.transferAction(ctx, transferID, "ack")
}

// GetFileChunks 查询某文件已收到的块位图（断点续传，protocol.md §5.4）。
func (c *Client) GetFileChunks(ctx context.Context, transferID, fileID string) (*FileChunks, error) {
	path := "/transfers/" + url.PathEscape(transferID) + "/files/" + url.PathEscape(fileID)
	var fc FileChunks
	if err := c.doJSON(ctx, http.MethodGet, path, nil, &fc); err != nil {
		return nil, err
	}
	return &fc, nil
}

// UploadChunk 上传单个分块。body 必须恰好 size 字节，sha256Hex 为本块哈希。
func (c *Client) UploadChunk(ctx context.Context, transferID, fileID string, index int, body io.Reader, size int64, sha256Hex string) (*ChunkAck, error) {
	path := fmt.Sprintf("/transfers/%s/files/%s/chunks/%d",
		url.PathEscape(transferID), url.PathEscape(fileID), index)
	req, err := c.newRequest(ctx, http.MethodPut, path, body)
	if err != nil {
		return nil, err
	}
	req.ContentLength = size
	req.Header.Set("Content-Type", "application/octet-stream")
	req.Header.Set("X-Chunk-Sha256", sha256Hex)
	resp, err := c.HTTPClient.Do(req)
	if err != nil {
		return nil, &TransportError{Op: "PUT chunk", Err: err}
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, parseError(resp)
	}
	var ack ChunkAck
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&ack); err != nil {
		return nil, fmt.Errorf("解析分块响应失败: %w", err)
	}
	return &ack, nil
}

// Download 流式下载文件内容到 w（传输须已 accepted）。onProgress 可为 nil，
// 参数为累计已下载字节数。返回实际写入字节数，哈希校验由调用方做。
func (c *Client) Download(ctx context.Context, transferID, fileID string, w io.Writer, onProgress func(written int64)) (int64, error) {
	path := "/transfers/" + url.PathEscape(transferID) + "/files/" + url.PathEscape(fileID) + "/content"
	req, err := c.newRequest(ctx, http.MethodGet, path, nil)
	if err != nil {
		return 0, err
	}
	resp, err := c.HTTPClient.Do(req)
	if err != nil {
		return 0, &TransportError{Op: "GET content", Err: err}
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return 0, parseError(resp)
	}
	var written int64
	buf := make([]byte, 64<<10)
	for {
		n, rerr := resp.Body.Read(buf)
		if n > 0 {
			if _, werr := w.Write(buf[:n]); werr != nil {
				return written, fmt.Errorf("写入本地文件失败: %w", werr)
			}
			written += int64(n)
			if onProgress != nil {
				onProgress(written)
			}
		}
		if rerr == io.EOF {
			return written, nil
		}
		if rerr != nil {
			return written, &TransportError{Op: "GET content", Err: rerr}
		}
	}
}
