package httpapi

// 本文件由 T03 维护：传输相关路由注册（protocol §5/§6）。
//
// 与 T02 的装配方式：T02 的认证中间件把 auth.Principal 注入 context，
// 装配层构造 TransferDeps 时用 CurrentDevice 适配：
//
//	deps := httpapi.TransferDeps{
//	    Service: transferService,
//	    CurrentDevice: func(r *http.Request) (transfers.Principal, bool) {
//	        p, ok := auth.DeviceFromContext(r.Context())
//	        if !ok {
//	            return transfers.Principal{}, false
//	        }
//	        return transfers.Principal{
//	            UserID: p.UserID, DeviceID: p.DeviceID, DeviceName: p.DeviceName,
//	        }, true
//	    },
//	}
//	httpapi.RegisterTransferRoutes(mux, deps)
//
// 其中 mux 是 T02 httpapi.NewMux(deps) 返回的 *http.ServeMux，
// 本函数在其上追加传输路由。未注入 CurrentDevice 时默认从
// WithPrincipal 写入的 context 取（测试/演示用）。

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"

	"github.com/AcidLim/relaydrop/server/internal/transfers"
)

// CurrentDeviceFunc 从请求中取出已认证设备身份。
type CurrentDeviceFunc func(r *http.Request) (transfers.Principal, bool)

// TransferDeps 是 RegisterTransferRoutes 的依赖。
type TransferDeps struct {
	Service       *transfers.Service
	CurrentDevice CurrentDeviceFunc // nil 时用默认 context 取值
}

type principalContextKey struct{}

// WithPrincipal 把 Principal 写入 context（默认 CurrentDevice 的来源，
// 供测试与演示脚本使用；生产装配走 T02 的 auth 中间件 + 适配函数）。
func WithPrincipal(ctx context.Context, p transfers.Principal) context.Context {
	return context.WithValue(ctx, principalContextKey{}, p)
}

// PrincipalFromContext 读取 WithPrincipal 写入的 Principal。
func PrincipalFromContext(ctx context.Context) (transfers.Principal, bool) {
	p, ok := ctx.Value(principalContextKey{}).(transfers.Principal)
	return p, ok
}

// RegisterTransferRoutes 在 mux 上注册全部传输路由。
// 逐方法注册（不用无方法 pattern 做兜底，避免与通配路由冲突 panic）。
func RegisterTransferRoutes(mux *http.ServeMux, deps TransferDeps) {
	h := &transferHandlers{svc: deps.Service, currentDevice: deps.CurrentDevice}
	if h.currentDevice == nil {
		h.currentDevice = func(r *http.Request) (transfers.Principal, bool) {
			return PrincipalFromContext(r.Context())
		}
	}
	mux.HandleFunc("POST /api/v1/transfers", h.create)
	mux.HandleFunc("GET /api/v1/transfers", h.list)
	mux.HandleFunc("GET /api/v1/transfers/{id}", h.get)
	mux.HandleFunc("PUT /api/v1/transfers/{id}/files/{fid}/chunks/{index}", h.uploadChunk)
	mux.HandleFunc("GET /api/v1/transfers/{id}/files/{fid}", h.fileProgress)
	mux.HandleFunc("GET /api/v1/transfers/{id}/files/{fid}/content", h.download)
	mux.HandleFunc("POST /api/v1/transfers/{id}/complete", h.complete)
	mux.HandleFunc("POST /api/v1/transfers/{id}/accept", h.accept)
	mux.HandleFunc("POST /api/v1/transfers/{id}/reject", h.reject)
	mux.HandleFunc("POST /api/v1/transfers/{id}/cancel", h.cancel)
	mux.HandleFunc("POST /api/v1/transfers/{id}/ack", h.ack)
	mux.HandleFunc("GET /api/v1/inbox", h.inbox)
}

type transferHandlers struct {
	svc           *transfers.Service
	currentDevice CurrentDeviceFunc
}

func (h *transferHandlers) principal(w http.ResponseWriter, r *http.Request) (transfers.Principal, bool) {
	p, ok := h.currentDevice(r)
	if !ok {
		writeError(w, &transfers.Error{Status: 401, Code: "unauthorized", Message: "unauthorized"})
		return transfers.Principal{}, false
	}
	return p, true
}

func writeTransferJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

// writeError 输出统一错误信封（protocol §1.3）。
func writeError(w http.ResponseWriter, err error) {
	var apiErr *transfers.Error
	if !errors.As(err, &apiErr) {
		apiErr = &transfers.Error{Status: 500, Code: "internal_error", Message: "internal error"}
	}
	body := map[string]any{
		"error": map[string]any{
			"code":    apiErr.Code,
			"message": apiErr.Message,
		},
	}
	if apiErr.Details != nil {
		body["error"].(map[string]any)["details"] = apiErr.Details
	}
	writeTransferJSON(w, apiErr.Status, body)
}

func (h *transferHandlers) create(w http.ResponseWriter, r *http.Request) {
	p, ok := h.principal(w, r)
	if !ok {
		return
	}
	var in transfers.CreateInput
	dec := json.NewDecoder(io.LimitReader(r.Body, 1<<20))
	if err := dec.Decode(&in); err != nil {
		writeError(w, &transfers.Error{Status: 400, Code: "invalid_request", Message: "invalid JSON body"})
		return
	}
	tr, err := h.svc.Create(r.Context(), p, in)
	if err != nil {
		writeError(w, err)
		return
	}
	writeTransferJSON(w, http.StatusCreated, tr)
}

func parsePagination(w http.ResponseWriter, r *http.Request) (limit int, cursor string, ok bool) {
	limit = 50
	if raw := r.URL.Query().Get("limit"); raw != "" {
		v, err := strconv.Atoi(raw)
		if err != nil || v < 1 {
			writeError(w, &transfers.Error{Status: 400, Code: "invalid_request", Message: "invalid limit"})
			return 0, "", false
		}
		limit = v
		if limit > 200 {
			limit = 200
		}
	}
	return limit, r.URL.Query().Get("cursor"), true
}

func (h *transferHandlers) list(w http.ResponseWriter, r *http.Request) {
	p, ok := h.principal(w, r)
	if !ok {
		return
	}
	limit, cursor, ok := parsePagination(w, r)
	if !ok {
		return
	}
	result, err := h.svc.List(r.Context(), p,
		r.URL.Query().Get("role"), r.URL.Query().Get("status"), limit, cursor)
	if err != nil {
		writeError(w, err)
		return
	}
	writeTransferJSON(w, http.StatusOK, result)
}

func (h *transferHandlers) inbox(w http.ResponseWriter, r *http.Request) {
	p, ok := h.principal(w, r)
	if !ok {
		return
	}
	limit, cursor, ok := parsePagination(w, r)
	if !ok {
		return
	}
	result, err := h.svc.Inbox(r.Context(), p, limit, cursor)
	if err != nil {
		writeError(w, err)
		return
	}
	writeTransferJSON(w, http.StatusOK, result)
}

func (h *transferHandlers) get(w http.ResponseWriter, r *http.Request) {
	p, ok := h.principal(w, r)
	if !ok {
		return
	}
	tr, err := h.svc.Get(r.Context(), p, r.PathValue("id"))
	if err != nil {
		writeError(w, err)
		return
	}
	writeTransferJSON(w, http.StatusOK, tr)
}

func (h *transferHandlers) uploadChunk(w http.ResponseWriter, r *http.Request) {
	p, ok := h.principal(w, r)
	if !ok {
		return
	}
	index, err := strconv.ParseInt(r.PathValue("index"), 10, 64)
	if err != nil {
		writeError(w, &transfers.Error{Status: 400, Code: "invalid_request", Message: "invalid chunk index"})
		return
	}
	result, err := h.svc.UploadChunk(r.Context(), p,
		r.PathValue("id"), r.PathValue("fid"), index,
		r.Header.Get("X-Chunk-Sha256"), r.Body)
	if err != nil {
		writeError(w, err)
		return
	}
	writeTransferJSON(w, http.StatusOK, result)
}

func (h *transferHandlers) fileProgress(w http.ResponseWriter, r *http.Request) {
	p, ok := h.principal(w, r)
	if !ok {
		return
	}
	progress, err := h.svc.FileProgress(r.Context(), p, r.PathValue("id"), r.PathValue("fid"))
	if err != nil {
		writeError(w, err)
		return
	}
	writeTransferJSON(w, http.StatusOK, progress)
}

type transitionFunc func(ctx context.Context, p transfers.Principal, id string) (*transfers.Transfer, error)

func (h *transferHandlers) transition(fn transitionFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		p, ok := h.principal(w, r)
		if !ok {
			return
		}
		tr, err := fn(r.Context(), p, r.PathValue("id"))
		if err != nil {
			writeError(w, err)
			return
		}
		writeTransferJSON(w, http.StatusOK, tr)
	}
}

func (h *transferHandlers) complete(w http.ResponseWriter, r *http.Request) {
	h.transition(h.svc.Complete)(w, r)
}

func (h *transferHandlers) accept(w http.ResponseWriter, r *http.Request) {
	h.transition(h.svc.Accept)(w, r)
}

func (h *transferHandlers) reject(w http.ResponseWriter, r *http.Request) {
	h.transition(h.svc.Reject)(w, r)
}

func (h *transferHandlers) cancel(w http.ResponseWriter, r *http.Request) {
	h.transition(h.svc.Cancel)(w, r)
}

func (h *transferHandlers) ack(w http.ResponseWriter, r *http.Request) {
	h.transition(h.svc.Ack)(w, r)
}

// download 实现 protocol §6.4 的 Range 语义（单段；多段忽略按全文）。
func (h *transferHandlers) download(w http.ResponseWriter, r *http.Request) {
	p, ok := h.principal(w, r)
	if !ok {
		return
	}
	file, content, err := h.svc.Download(r.Context(), p, r.PathValue("id"), r.PathValue("fid"))
	if err != nil {
		writeError(w, err)
		return
	}
	defer content.Close()

	etag := `"` + file.SHA256 + `"`
	mime := "application/octet-stream"
	if file.Mime != nil && *file.Mime != "" {
		mime = *file.Mime
	}
	header := w.Header()
	header.Set("Content-Type", mime)
	header.Set("Content-Disposition",
		"attachment; filename*=UTF-8''"+url.PathEscape(file.Name))
	header.Set("ETag", etag)
	header.Set("Accept-Ranges", "bytes")

	start, end, ranged, satisfiable := parseRange(r.Header.Get("Range"), file.Size)
	// If-Range 与 ETag 不一致时忽略 Range 返回全文。
	if ranged && r.Header.Get("If-Range") != "" && r.Header.Get("If-Range") != etag {
		ranged = false
	}
	if ranged && !satisfiable {
		header.Set("Content-Range", fmt.Sprintf("bytes */%d", file.Size))
		writeError(w, &transfers.Error{
			Status: 416, Code: "range_not_satisfiable", Message: "range not satisfiable"})
		return
	}
	if !ranged {
		start, end = 0, file.Size-1
	}
	length := end - start + 1
	if file.Size == 0 {
		length = 0
	}
	header.Set("Content-Length", strconv.FormatInt(length, 10))
	if ranged {
		header.Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, file.Size))
		w.WriteHeader(http.StatusPartialContent)
	} else {
		w.WriteHeader(http.StatusOK)
	}
	if length > 0 {
		if _, err := content.Seek(start, io.SeekStart); err != nil {
			return
		}
		_, _ = io.CopyN(w, content, length)
	}
}

// parseRange 解析单段 Range。返回 ranged=false 表示无 Range 或应忽略
// （多段/语法不识别）；satisfiable=false 表示起点越界（416）。
func parseRange(header string, size int64) (start, end int64, ranged, satisfiable bool) {
	if header == "" || !strings.HasPrefix(header, "bytes=") {
		return 0, 0, false, true
	}
	spec := strings.TrimPrefix(header, "bytes=")
	if strings.Contains(spec, ",") {
		return 0, 0, false, true // 多段不支持：忽略，返回全文
	}
	dash := strings.Index(spec, "-")
	if dash < 0 {
		return 0, 0, false, true
	}
	startStr, endStr := spec[:dash], spec[dash+1:]
	if startStr == "" {
		// 后缀段 bytes=-N
		n, err := strconv.ParseInt(endStr, 10, 64)
		if err != nil || n <= 0 {
			return 0, 0, false, true
		}
		if size == 0 {
			return 0, 0, true, false
		}
		if n > size {
			n = size
		}
		return size - n, size - 1, true, true
	}
	start, err := strconv.ParseInt(startStr, 10, 64)
	if err != nil || start < 0 {
		return 0, 0, false, true
	}
	if start >= size {
		return 0, 0, true, false
	}
	end = size - 1
	if endStr != "" {
		e, err := strconv.ParseInt(endStr, 10, 64)
		if err != nil || e < start {
			return 0, 0, false, true
		}
		end = e
		if end > size-1 {
			end = size - 1
		}
	}
	return start, end, true, true
}
