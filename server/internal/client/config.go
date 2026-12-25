package client

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// ErrNotBound 表示本地还没有绑定记录（或 token 文件缺失）。
var ErrNotBound = errors.New("尚未绑定设备")

// Config 是本地保存的绑定信息。注意：绝不保存账号密码，
// device_token 单独存在权限 0600 的 token 文件里，不进这个 JSON。
type Config struct {
	Server     string    `json:"server"`
	Username   string    `json:"username"`
	DeviceID   string    `json:"device_id"`
	DeviceName string    `json:"device_name"`
	BoundAt    time.Time `json:"bound_at"`
}

// Store 管理一个 profile 的本地配置。
// 布局：<Dir>/profiles/<Profile>/config.json 与 <Dir>/profiles/<Profile>/token。
// 第一版 CLI 只用单 profile，但路径已为多 profile 预留。
type Store struct {
	Dir     string
	Profile string
}

var profileNameRe = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]*$`)

// DefaultConfigDir 返回 XDG 配置目录下的 relaydrop 子目录：
// $XDG_CONFIG_HOME/relaydrop，缺省 ~/.config/relaydrop。
func DefaultConfigDir() (string, error) {
	if xdg := os.Getenv("XDG_CONFIG_HOME"); xdg != "" {
		return filepath.Join(xdg, "relaydrop"), nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("找不到用户主目录: %w", err)
	}
	return filepath.Join(home, ".config", "relaydrop"), nil
}

// NewStore 创建配置存储。dir 为空时用 DefaultConfigDir；profile 为空时用 "default"。
func NewStore(dir, profile string) (*Store, error) {
	if dir == "" {
		var err error
		dir, err = DefaultConfigDir()
		if err != nil {
			return nil, err
		}
	}
	if profile == "" {
		profile = "default"
	}
	if !profileNameRe.MatchString(profile) || strings.Contains(profile, "..") {
		return nil, fmt.Errorf("profile 名不合法: %q（只允许字母、数字、.、_、-）", profile)
	}
	return &Store{Dir: dir, Profile: profile}, nil
}

func (s *Store) profileDir() string {
	return filepath.Join(s.Dir, "profiles", s.Profile)
}

func (s *Store) configPath() string { return filepath.Join(s.profileDir(), "config.json") }
func (s *Store) tokenPath() string  { return filepath.Join(s.profileDir(), "token") }

// Exists 报告本地是否已有绑定记录（config 与 token 都在）。
func (s *Store) Exists() bool {
	if _, err := os.Stat(s.configPath()); err != nil {
		return false
	}
	if _, err := os.Stat(s.tokenPath()); err != nil {
		return false
	}
	return true
}

// Load 读取配置与 token。未绑定时返回 ErrNotBound。
func (s *Store) Load() (*Config, string, error) {
	raw, err := os.ReadFile(s.configPath())
	if errors.Is(err, os.ErrNotExist) {
		return nil, "", ErrNotBound
	}
	if err != nil {
		return nil, "", fmt.Errorf("读取配置失败: %w", err)
	}
	var cfg Config
	if err := json.Unmarshal(raw, &cfg); err != nil {
		return nil, "", fmt.Errorf("配置文件损坏（%s）: %w", s.configPath(), err)
	}
	tokenRaw, err := os.ReadFile(s.tokenPath())
	if errors.Is(err, os.ErrNotExist) {
		return nil, "", ErrNotBound
	}
	if err != nil {
		return nil, "", fmt.Errorf("读取 token 失败: %w", err)
	}
	token := strings.TrimSpace(string(tokenRaw))
	if token == "" || cfg.Server == "" {
		return nil, "", ErrNotBound
	}
	return &cfg, token, nil
}

// Save 原子地保存配置与 token。目录 0700，token 文件强制 0600，
// config.json 同样 0600（里面虽无凭证，但含服务器与设备信息）。
func (s *Store) Save(cfg *Config, token string) error {
	dir := s.profileDir()
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("创建配置目录失败: %w", err)
	}
	// MkdirAll 不改已存在目录的权限，显式收紧。
	_ = os.Chmod(s.Dir, 0o700)
	_ = os.Chmod(filepath.Join(s.Dir, "profiles"), 0o700)
	_ = os.Chmod(dir, 0o700)

	raw, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return err
	}
	if err := writeFileAtomic(s.configPath(), append(raw, '\n'), 0o600); err != nil {
		return fmt.Errorf("保存配置失败: %w", err)
	}
	if err := writeFileAtomic(s.tokenPath(), []byte(token+"\n"), 0o600); err != nil {
		return fmt.Errorf("保存 token 失败: %w", err)
	}
	return nil
}

// Clear 删除本地绑定记录（解绑后调用）。文件不存在不算错误。
func (s *Store) Clear() error {
	var firstErr error
	for _, p := range []string{s.tokenPath(), s.configPath()} {
		if err := os.Remove(p); err != nil && !errors.Is(err, os.ErrNotExist) && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

// writeFileAtomic 先写同目录临时文件再 rename，避免写一半崩溃留下坏文件。
// 权限在 rename 前就设好，token 不会有短暂的世界可读窗口。
func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), ".tmp-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName) // rename 成功后此 Remove 无操作
	if err := tmp.Chmod(perm); err != nil {
		tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmpName, path)
}
