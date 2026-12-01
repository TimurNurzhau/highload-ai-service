package storage

import (
	"context"
	"os"
	"testing"
	"time"

	"github.com/TimurNurzhau/highload-ai-service/internal/models"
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

func TestRedisLatestMetricRoundTrip(t *testing.T) {
	addr := os.Getenv("REDIS_TEST_ADDR")
	if addr == "" {
		t.Skip("REDIS_TEST_ADDR is not set")
	}

	cache := NewRedisCache(addr, "", 0, 30*time.Second)
	t.Cleanup(func() {
		if err := cache.Close(); err != nil {
			t.Errorf("Close: %v", err)
		}
	})

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	want := models.Metric{
		Tenant:    "redis-test-" + time.Now().UTC().Format("20060102150405.000000000"),
		Timestamp: time.Now().UTC().Truncate(time.Millisecond),
		CPU:       42.5,
		RPS:       123.75,
	}
	if err := cache.SetLatest(ctx, want); err != nil {
		t.Fatalf("SetLatest: %v", err)
	}
	got, err := cache.GetLatest(ctx, want.Tenant)
	if err != nil {
		t.Fatalf("GetLatest: %v", err)
	}
	if got == nil {
		t.Fatal("GetLatest returned nil metric")
	}
	if got.Tenant != want.Tenant || !got.Timestamp.Equal(want.Timestamp) ||
		got.CPU != want.CPU || got.RPS != want.RPS {
		t.Fatalf("GetLatest = %+v, want %+v", got, want)
	}
}
