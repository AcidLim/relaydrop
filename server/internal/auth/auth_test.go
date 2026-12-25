package auth

import (
	"context"
	"strings"
	"testing"
	"time"
)

var fastParams = Params{MemoryKiB: 1024, Time: 1, Threads: 1, SaltLen: 16, KeyLen: 32}

func TestPasswordHashVerify(t *testing.T) {
	enc, err := HashPassword("correct horse battery staple", fastParams)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(enc, "$argon2id$v=19$m=1024,t=1,p=1$") {
		t.Fatalf("unexpected PHC encoding: %s", enc)
	}
	ok, err := VerifyPassword("correct horse battery staple", enc)
	if err != nil || !ok {
		t.Fatalf("correct password: ok=%v err=%v", ok, err)
	}
	ok, err = VerifyPassword("wrong password", enc)
	if err != nil || ok {
		t.Fatalf("wrong password: ok=%v err=%v", ok, err)
	}
	// 同密码两次哈希盐不同、编码不同。
	enc2, _ := HashPassword("correct horse battery staple", fastParams)
	if enc == enc2 {
		t.Fatal("hashes should differ due to random salt")
	}
	if _, err := VerifyPassword("x", "not-a-hash"); err == nil {
		t.Fatal("malformed hash should error")
	}
}

func TestTokenGenerateAndFormat(t *testing.T) {
	plain, hash, err := GenerateToken()
	if err != nil {
		t.Fatal(err)
	}
	if len(plain) != 43 || !ValidTokenFormat(plain) {
		t.Fatalf("token %q should be 43-char base64url", plain)
	}
	if hash != HashToken(plain) || len(hash) != 64 {
		t.Fatalf("hash mismatch: %s", hash)
	}
	if strings.Contains(hash, plain) {
		t.Fatal("hash must not contain plaintext")
	}
	for _, bad := range []string{"", "short", strings.Repeat("A", 44), strings.Repeat("!", 43)} {
		if ValidTokenFormat(bad) {
			t.Fatalf("token %q should be invalid", bad)
		}
	}
	plain2, _, _ := GenerateToken()
	if plain == plain2 {
		t.Fatal("tokens should be unique")
	}
}

func TestPrincipalContext(t *testing.T) {
	ctx := context.Background()
	if _, ok := DeviceFromContext(ctx); ok {
		t.Fatal("empty context should have no principal")
	}
	p := Principal{UserID: "u1", DeviceID: "d1"}
	got, ok := DeviceFromContext(WithPrincipal(ctx, p))
	if !ok || got != p {
		t.Fatalf("got %+v ok=%v", got, ok)
	}
}

func TestRateLimiter(t *testing.T) {
	l := NewRateLimiter(3, time.Minute)
	now := time.Unix(1700000000, 0)
	l.now = func() time.Time { return now }

	for i := 0; i < 3; i++ {
		if _, limited := l.Check("ip\x00lin"); limited {
			t.Fatalf("attempt %d should not be limited yet", i)
		}
		l.RecordFailure("ip\x00lin")
	}
	retry, limited := l.Check("ip\x00lin")
	if !limited || retry <= 0 || retry > time.Minute {
		t.Fatalf("should be limited with retry<=1m, got limited=%v retry=%s", limited, retry)
	}
	// 不同 key 不受影响。
	if _, limited := l.Check("ip\x00other"); limited {
		t.Fatal("other key should not be limited")
	}
	// 窗口滑过后解除。
	now = now.Add(61 * time.Second)
	if _, limited := l.Check("ip\x00lin"); limited {
		t.Fatal("should be unlimited after window")
	}
	// Reset 清除记录。
	l.RecordFailure("k")
	l.Reset("k")
	if _, limited := l.Check("k"); limited {
		t.Fatal("reset key should not be limited")
	}
}
