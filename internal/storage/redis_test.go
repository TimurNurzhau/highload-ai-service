package storage

import (
	"context"
	"testing"
	"time"
)

// TestNewRedisCache проверяет, что обёртка создаётся и закрывается без паники.
func TestNewRedisCache(t *testing.T) {
	c := NewRedisCache("127.0.0.1:6379", "", 0, time.Minute)
	if c == nil {
		t.Fatal("NewRedisCache returned nil")
	}
	if err := c.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
}

// TestPingUnavailable: без живого Redis Ping должен вернуть ошибку,
// но не паниковать. Это доказывает, что клиент реально шлёт команду.
func TestPingUnavailable(t *testing.T) {
	c := NewRedisCache("127.0.0.1:6390", "", 0, time.Minute) // заведомо не тот порт
	defer c.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()

	if err := c.Ping(ctx); err == nil {
		t.Fatal("expected error from Ping on unreachable Redis, got nil")
	}
}
