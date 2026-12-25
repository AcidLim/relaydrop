// Package storage 文件暂存接口与本地磁盘实现：分块落盘、配额、孤儿清理。由 T03 实现。
package storage

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// ErrNotFound 表示暂存文件不存在。
var ErrNotFound = errors.New("storage: object not found")

// ErrHashMismatch 表示写入内容的 SHA-256 与声明不一致。
var ErrHashMismatch = errors.New("storage: chunk hash mismatch")

// ErrSizeMismatch 表示写入字节数与声明不一致。
var ErrSizeMismatch = errors.New("storage: chunk size mismatch")

// Storage 是文件暂存抽象。key 由服务端生成（UUID），实现不得用客户端
// 文件名拼路径。所有 IO 流式进行，禁止整文件进内存。
type Storage interface {
	// Create 预建一个 size 字节的暂存对象（稀疏文件），已存在则截断重建。
	Create(ctx context.Context, key string, size int64) error
	// WriteChunk 把 r 的内容流式写入 key 的 offset 处，并校验长度与
	// SHA-256。校验失败时不保证 offset 处内容不变（调用方以位图为准，
	// 未记为已收到的块会被重传覆盖）。
	WriteChunk(ctx context.Context, key string, offset, length int64, wantSHA256 string, r io.Reader) error
	// Open 打开暂存对象供流式读取（支持 Seek 以便 Range 下载）。
	Open(ctx context.Context, key string) (io.ReadSeekCloser, error)
	// Hash 流式计算暂存对象的大小与 SHA-256。
	Hash(ctx context.Context, key string) (size int64, sha256Hex string, err error)
	// Delete 删除暂存对象；不存在视为成功（幂等）。
	Delete(ctx context.Context, key string) error
	// List 列出全部暂存对象的 key，供孤儿回收比对。
	List(ctx context.Context) ([]string, error)
	// SweepTemp 删除超过 maxAge 的残留临时文件，返回删除个数。
	SweepTemp(ctx context.Context, maxAge time.Duration) (int, error)
	// ModTime 返回暂存对象的修改时间（孤儿回收按年龄判定，F-02）。
	ModTime(ctx context.Context, key string) (time.Time, error)
}

const tempPrefix = ".tmp-"

// Local 是 Storage 的本地磁盘实现：每个暂存对象一个文件，文件名为 key。
type Local struct {
	root string
}

// NewLocal 创建（或打开）root 目录下的本地暂存存储。
func NewLocal(root string) (*Local, error) {
	if err := os.MkdirAll(root, 0o750); err != nil {
		return nil, fmt.Errorf("storage: create root: %w", err)
	}
	return &Local{root: root}, nil
}

// validKey 只允许 UUID 形态的 key，杜绝路径穿越。
func validKey(key string) bool {
	if len(key) != 36 {
		return false
	}
	for i, c := range key {
		switch i {
		case 8, 13, 18, 23:
			if c != '-' {
				return false
			}
		default:
			if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
				return false
			}
		}
	}
	return true
}

func (l *Local) path(key string) (string, error) {
	if !validKey(key) {
		return "", fmt.Errorf("storage: invalid key %q", key)
	}
	return filepath.Join(l.root, key), nil
}

func (l *Local) Create(_ context.Context, key string, size int64) error {
	p, err := l.path(key)
	if err != nil {
		return err
	}
	f, err := os.OpenFile(p, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o640)
	if err != nil {
		return fmt.Errorf("storage: create: %w", err)
	}
	defer f.Close()
	if size > 0 {
		if err := f.Truncate(size); err != nil {
			return fmt.Errorf("storage: truncate: %w", err)
		}
	}
	return nil
}

func (l *Local) WriteChunk(_ context.Context, key string, offset, length int64, wantSHA256 string, r io.Reader) error {
	p, err := l.path(key)
	if err != nil {
		return err
	}
	// 先流式写入临时文件并校验，校验通过再拷入目标偏移，
	// 避免坏块污染已落盘内容。
	tmp, err := os.CreateTemp(l.root, tempPrefix+"*")
	if err != nil {
		return fmt.Errorf("storage: create temp: %w", err)
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName)

	h := sha256.New()
	// 多读 1 字节以检测超长。
	n, err := io.Copy(io.MultiWriter(tmp, h), io.LimitReader(r, length+1))
	if err != nil {
		tmp.Close()
		return fmt.Errorf("storage: write temp: %w", err)
	}
	if n != length {
		tmp.Close()
		return ErrSizeMismatch
	}
	if hex.EncodeToString(h.Sum(nil)) != wantSHA256 {
		tmp.Close()
		return ErrHashMismatch
	}
	if _, err := tmp.Seek(0, io.SeekStart); err != nil {
		tmp.Close()
		return fmt.Errorf("storage: seek temp: %w", err)
	}
	dst, err := os.OpenFile(p, os.O_WRONLY, 0o640)
	if err != nil {
		tmp.Close()
		if errors.Is(err, os.ErrNotExist) {
			return ErrNotFound
		}
		return fmt.Errorf("storage: open target: %w", err)
	}
	defer dst.Close()
	defer tmp.Close()
	if _, err := dst.Seek(offset, io.SeekStart); err != nil {
		return fmt.Errorf("storage: seek target: %w", err)
	}
	if _, err := io.CopyN(dst, tmp, length); err != nil {
		return fmt.Errorf("storage: copy chunk: %w", err)
	}
	if err := dst.Sync(); err != nil {
		return fmt.Errorf("storage: sync: %w", err)
	}
	return nil
}

func (l *Local) Open(_ context.Context, key string) (io.ReadSeekCloser, error) {
	p, err := l.path(key)
	if err != nil {
		return nil, err
	}
	f, err := os.Open(p)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, ErrNotFound
		}
		return nil, fmt.Errorf("storage: open: %w", err)
	}
	return f, nil
}

func (l *Local) Hash(_ context.Context, key string) (int64, string, error) {
	f, err := l.Open(context.Background(), key)
	if err != nil {
		return 0, "", err
	}
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(h, f)
	if err != nil {
		return 0, "", fmt.Errorf("storage: hash read: %w", err)
	}
	return n, hex.EncodeToString(h.Sum(nil)), nil
}

func (l *Local) Delete(_ context.Context, key string) error {
	p, err := l.path(key)
	if err != nil {
		return err
	}
	if err := os.Remove(p); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("storage: delete: %w", err)
	}
	return nil
}

func (l *Local) List(_ context.Context) ([]string, error) {
	entries, err := os.ReadDir(l.root)
	if err != nil {
		return nil, fmt.Errorf("storage: list: %w", err)
	}
	var keys []string
	for _, e := range entries {
		if e.IsDir() || strings.HasPrefix(e.Name(), tempPrefix) {
			continue
		}
		if validKey(e.Name()) {
			keys = append(keys, e.Name())
		}
	}
	sort.Strings(keys)
	return keys, nil
}

func (l *Local) SweepTemp(_ context.Context, maxAge time.Duration) (int, error) {
	entries, err := os.ReadDir(l.root)
	if err != nil {
		return 0, fmt.Errorf("storage: list: %w", err)
	}
	cutoff := time.Now().Add(-maxAge)
	removed := 0
	for _, e := range entries {
		if !strings.HasPrefix(e.Name(), tempPrefix) {
			continue
		}
		info, err := e.Info()
		if err != nil {
			continue
		}
		if info.ModTime().Before(cutoff) {
			if err := os.Remove(filepath.Join(l.root, e.Name())); err == nil {
				removed++
			}
		}
	}
	return removed, nil
}

func (l *Local) ModTime(_ context.Context, key string) (time.Time, error) {
	p, err := l.path(key)
	if err != nil {
		return time.Time{}, err
	}
	info, err := os.Stat(p)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return time.Time{}, ErrNotFound
		}
		return time.Time{}, fmt.Errorf("storage: stat: %w", err)
	}
	return info.ModTime(), nil
}
