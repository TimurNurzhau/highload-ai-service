package storage

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/redis/go-redis/v9"

	"github.com/TimurNurzhau/highload-ai-service/internal/models"
)

const latestKeyPrefix = "metric:latest:"

// RedisCache — тонкая обёртка над go-redis.
type RedisCache struct {
	client *redis.Client
	ttl    time.Duration
}

func NewRedisCache(addr, password string, db int, ttl time.Duration) *RedisCache {
	return &RedisCache{
		client: redis.NewClient(&redis.Options{
			Addr:     addr,
			Password: password,
			DB:       db,
		}),
		ttl: ttl,
	}
}

// Ping проверяет доступность Redis (для health/ready).
func (c *RedisCache) Ping(ctx context.Context) error {
	return c.client.Ping(ctx).Err()
}

// SetLatest сохраняет последнюю метрику тенанта с TTL.
func (c *RedisCache) SetLatest(ctx context.Context, m models.Metric) error {
	b, err := json.Marshal(m)
	if err != nil {
		return fmt.Errorf("marshal metric: %w", err)
	}
	return c.client.Set(ctx, latestKeyPrefix+m.Tenant, b, c.ttl).Err()
}

// GetLatest возвращает последнюю метрику тенанта.
// Если ключа нет — возвращает (nil, nil), чтобы хендлер отдал 404.
func (c *RedisCache) GetLatest(ctx context.Context, tenant string) (*models.Metric, error) {
	b, err := c.client.Get(ctx, latestKeyPrefix+tenant).Bytes()
	if errors.Is(err, redis.Nil) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("redis get: %w", err)
	}
	var m models.Metric
	if err := json.Unmarshal(b, &m); err != nil {
		return nil, fmt.Errorf("unmarshal metric: %w", err)
	}
	return &m, nil
}

// Close закрывает соединение.
func (c *RedisCache) Close() error {
	return c.client.Close()
}
