package client

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"mime"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode"
)

// LocalFile 是待发送的本地文件（已算好整文件哈希，流式计算）。
type LocalFile struct {
	Path   string
	Name   string // 展示名，取 basename
	Size   int64
	SHA256 string
	Mime   string
}

// PrepareLocalFile 校验文件并流式计算 SHA-256（不整文件读入内存）。
func PrepareLocalFile(path string) (*LocalFile, error) {
	info, err := os.Stat(path)
	if err != nil {
		return nil, fmt.Errorf("无法访问 %s: %w", path, err)
	}
	if !info.Mode().IsRegular() {
		return nil, fmt.Errorf("%s 不是普通文件（目录请先打包）", path)
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, fmt.Errorf("无法打开 %s: %w", path, err)
	}
	defer f.Close()
	hash, written, err := HashReader(f)
	if err != nil {
		return nil, fmt.Errorf("读取 %s 失败: %w", path, err)
	}
	if written != info.Size() {
		return nil, fmt.Errorf("%s 在计算哈希时大小发生变化，请重试", path)
	}
	name := filepath.Base(path)
	return &LocalFile{
		Path:   path,
		Name:   name,
		Size:   info.Size(),
		SHA256: hash,
		Mime:   mime.TypeByExtension(filepath.Ext(name)),
	}, nil
}

// HashReader 流式计算 SHA-256，返回小写十六进制与字节数。
func HashReader(r io.Reader) (string, int64, error) {
	h := sha256.New()
	n, err := io.Copy(h, r)
	if err != nil {
		return "", n, err
	}
	return hex.EncodeToString(h.Sum(nil)), n, nil
}

// HashFile 流式计算本地文件 SHA-256。
func HashFile(path string) (string, int64, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", 0, err
	}
	defer f.Close()
	return HashReader(f)
}

// Progress 是一次发送的进度快照（按已确认上传的字节计）。
type Progress struct {
	FileName   string
	FileIndex  int // 0 起
	FileCount  int
	ChunkIndex int
	ChunkCount int
	BytesDone  int64
	BytesTotal int64
}

// ProgressFunc 接收进度回调；每块上传成功后调用一次。
type ProgressFunc func(Progress)

const maxChunkAttempts = 3

// Send 创建传输并分块上传全部文件，最后 complete 转 ready。
// 分块大小以创建响应协商结果为准（protocol.md §5.2）。
// 单块失败（网络错误、5xx、块哈希不符）自动重试最多 3 次；
// complete 报 incomplete_upload 时按位图补传缺失块再 complete 一次。
func (c *Client) Send(ctx context.Context, recipientDeviceID, message string, preferredChunkSize int64, files []*LocalFile, onProgress ProgressFunc) (*Transfer, error) {
	if len(files) == 0 {
		return nil, errors.New("没有要发送的文件")
	}
	specs := make([]FileSpec, len(files))
	var total int64
	for i, f := range files {
		specs[i] = FileSpec{Name: f.Name, Size: f.Size, SHA256: f.SHA256, Mime: f.Mime}
		total += f.Size
	}
	created, err := c.CreateTransfer(ctx, CreateTransferRequest{
		RecipientDeviceID:  recipientDeviceID,
		Message:            message,
		PreferredChunkSize: preferredChunkSize,
		Files:              specs,
	})
	if err != nil {
		return nil, err
	}
	if len(created.Files) != len(files) {
		return nil, fmt.Errorf("服务端返回的文件数（%d）与请求（%d）不一致", len(created.Files), len(files))
	}
	if created.ChunkSize <= 0 {
		return nil, fmt.Errorf("服务端返回了非法的 chunk_size: %d", created.ChunkSize)
	}

	var done int64
	report := func(fi, ci, cc int) {
		if onProgress != nil {
			onProgress(Progress{
				FileName: files[fi].Name, FileIndex: fi, FileCount: len(files),
				ChunkIndex: ci, ChunkCount: cc, BytesDone: done, BytesTotal: total,
			})
		}
	}

	// created.Files 与请求同序（protocol.md §5.1 响应即完整传输对象）。
	for i, remote := range created.Files {
		chunkCount := remote.ChunkCount
		for index := 0; index < chunkCount; index++ {
			size := chunkLen(files[i].Size, created.ChunkSize, index)
			if err := c.uploadChunkWithRetry(ctx, created.ID, remote.ID, files[i], index, created.ChunkSize, size); err != nil {
				return nil, fmt.Errorf("上传 %s 第 %d/%d 块失败: %w", files[i].Name, index+1, chunkCount, err)
			}
			done += size
			report(i, index, chunkCount)
		}
		if chunkCount == 0 {
			report(i, 0, 0) // 空文件也报一次进度
		}
	}

	completed, err := c.Complete(ctx, created.ID)
	if err != nil && IsCode(err, "incomplete_upload") {
		// 按位图补传缺失块（protocol.md §5.4/§5.5），再 complete 一次。
		if fillErr := c.fillMissingChunks(ctx, created, files); fillErr != nil {
			return nil, fillErr
		}
		completed, err = c.Complete(ctx, created.ID)
	}
	if err != nil {
		return nil, err
	}
	return completed, nil
}

func chunkLen(fileSize, chunkSize int64, index int) int64 {
	remaining := fileSize - int64(index)*chunkSize
	if remaining > chunkSize {
		return chunkSize
	}
	return remaining
}

func (c *Client) fillMissingChunks(ctx context.Context, t *Transfer, files []*LocalFile) error {
	for i, remote := range t.Files {
		fc, err := c.GetFileChunks(ctx, t.ID, remote.ID)
		if err != nil {
			return err
		}
		for _, index := range fc.MissingChunks() {
			size := chunkLen(files[i].Size, t.ChunkSize, index)
			if err := c.uploadChunkWithRetry(ctx, t.ID, remote.ID, files[i], index, t.ChunkSize, size); err != nil {
				return fmt.Errorf("补传 %s 第 %d 块失败: %w", files[i].Name, index+1, err)
			}
		}
	}
	return nil
}

// uploadChunkWithRetry 从本地文件按偏移读一块、算块哈希并上传，失败重试。
// 每次尝试都重新打开 SectionReader，body 不复用已消费的 reader。
func (c *Client) uploadChunkWithRetry(ctx context.Context, transferID, fileID string, file *LocalFile, index int, chunkSize, size int64) error {
	var lastErr error
	for attempt := 1; attempt <= maxChunkAttempts; attempt++ {
		err := func() error {
			f, err := os.Open(file.Path)
			if err != nil {
				return err
			}
			defer f.Close()
			offset := int64(index) * chunkSize
			section := io.NewSectionReader(f, offset, size)
			hash, n, err := HashReader(section)
			if err != nil {
				return err
			}
			if n != size {
				return fmt.Errorf("文件 %s 在上传时大小发生变化", file.Path)
			}
			body := io.NewSectionReader(f, offset, size)
			_, err = c.UploadChunk(ctx, transferID, fileID, index, body, size, hash)
			return err
		}()
		if err == nil {
			return nil
		}
		lastErr = err
		if !isRetryable(err) || attempt == maxChunkAttempts {
			break
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Duration(attempt) * 300 * time.Millisecond):
		}
	}
	return lastErr
}

func isRetryable(err error) bool {
	if IsTransport(err) || IsCode(err, "chunk_hash_mismatch") || IsCode(err, "storage_unavailable") {
		return true
	}
	var apiErr *APIError
	if errors.As(err, &apiErr) && apiErr.Status >= 500 {
		return true
	}
	return false
}

// SanitizeFilename 把服务端给的展示名清洗成可安全落盘的文件名
// （与 protocol.md §1.4 服务端规则一致，接收方再做一遍防穿越）。
// 清洗后为空时返回 fallback。
func SanitizeFilename(name, fallback string) string {
	// 取 basename：同时处理 / 与 \ 分隔符。
	if idx := strings.LastIndexAny(name, `/\`); idx >= 0 {
		name = name[idx+1:]
	}
	var b strings.Builder
	for _, r := range name {
		if r < 0x20 || r == 0x7f || unicode.IsControl(r) {
			continue
		}
		b.WriteRune(r)
	}
	cleaned := strings.Trim(b.String(), " .")
	if cleaned == "" || cleaned == "." || cleaned == ".." {
		return fallback
	}
	// 截断到 255 字节且不切碎 UTF-8。
	for len(cleaned) > 255 {
		cleaned = cleaned[:len(cleaned)-1]
	}
	cleaned = strings.TrimRight(cleaned, " .")
	if cleaned == "" {
		return fallback
	}
	return cleaned
}

// UniquePath 在 dir 内为 name 找一个不冲突的路径：
// 已存在时依次尝试 "name (1).ext"、"name (2).ext"……
func UniquePath(dir, name string) string {
	candidate := filepath.Join(dir, name)
	if _, err := os.Stat(candidate); errors.Is(err, os.ErrNotExist) {
		return candidate
	}
	ext := filepath.Ext(name)
	stem := strings.TrimSuffix(name, ext)
	for i := 1; ; i++ {
		candidate = filepath.Join(dir, fmt.Sprintf("%s (%d)%s", stem, i, ext))
		if _, err := os.Stat(candidate); errors.Is(err, os.ErrNotExist) {
			return candidate
		}
	}
}
