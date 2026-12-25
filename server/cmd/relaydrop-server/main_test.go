package main

import (
	"testing"
	"time"
)

func TestLoadConfigBindLimits(t *testing.T) {
	t.Setenv("RELAYDROP_BIND_MAX_CONCURRENT", "4")
	t.Setenv("RELAYDROP_BIND_RATE_PER_IP", "30")
	t.Setenv("RELAYDROP_BIND_RATE_GLOBAL", "90")
	cfg, err := loadConfig()
	if err != nil {
		t.Fatal(err)
	}
	if cfg.bindMaxConcurrent != 4 || cfg.bindRatePerIP != 30 || cfg.bindRateGlobal != 90 {
		t.Fatalf("bind limits = %d/%d/%d", cfg.bindMaxConcurrent, cfg.bindRatePerIP, cfg.bindRateGlobal)
	}
	for _, bad := range []string{"0", "-1", "abc", "1.5"} {
		t.Setenv("RELAYDROP_BIND_MAX_CONCURRENT", bad)
		if _, err := loadConfig(); err == nil {
			t.Fatalf("RELAYDROP_BIND_MAX_CONCURRENT=%q should fail", bad)
		}
	}
}

func TestLoadConfigDurations(t *testing.T) {
	// 新变量优先于旧变量。
	t.Setenv("RELAYDROP_RETENTION", "36h")
	t.Setenv("RELAYDROP_RETENTION_DAYS", "7")
	t.Setenv("RELAYDROP_UPLOAD_TIMEOUT", "90m")
	t.Setenv("RELAYDROP_CLEANUP_INTERVAL", "5m")
	cfg, err := loadConfig()
	if err != nil {
		t.Fatal(err)
	}
	if cfg.retention != 36*time.Hour || cfg.uploadTimeout != 90*time.Minute ||
		cfg.cleanupInterval != 5*time.Minute {
		t.Fatalf("durations = %s/%s/%s", cfg.retention, cfg.uploadTimeout, cfg.cleanupInterval)
	}
	if cfg.limits.RetentionDays != 2 || cfg.limits.UploadTimeoutHours != 2 {
		t.Fatalf("limits display = %dd/%dh", cfg.limits.RetentionDays, cfg.limits.UploadTimeoutHours)
	}
	// 优先项非法：报错且不回退旧变量。
	t.Setenv("RELAYDROP_RETENTION", "bogus")
	if _, err := loadConfig(); err == nil {
		t.Fatal("invalid RELAYDROP_RETENTION should fail without fallback")
	}
	t.Setenv("RELAYDROP_RETENTION", "-1h")
	if _, err := loadConfig(); err == nil {
		t.Fatal("negative RELAYDROP_RETENTION should fail")
	}
	// 旧变量兼容与默认值。
	t.Setenv("RELAYDROP_RETENTION", "")
	t.Setenv("RELAYDROP_RETENTION_DAYS", "3")
	cfg, err = loadConfig()
	if err != nil {
		t.Fatal(err)
	}
	if cfg.retention != 72*time.Hour {
		t.Fatalf("legacy retention = %s", cfg.retention)
	}
}
