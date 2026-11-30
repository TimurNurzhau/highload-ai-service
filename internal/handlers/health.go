package handlers

import (
	"context"
	"net/http"
	"time"

	"github.com/TimurNurzhau/highload-ai-service/internal/storage"
)

// HealthHandler отдаёт /healthz и /readyz.
type HealthHandler struct {
	redis *storage.RedisCache
}

func NewHealthHandler(redis *storage.RedisCache) *HealthHandler {
	return &HealthHandler{redis: redis}
}

// Healthz — liveness: сервис жив, если процесс отвечает.
func (h *HealthHandler) Healthz(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte(`{"status":"ok"}`))
}

// Readyz — readiness: сервис готов, если Redis доступен.
func (h *HealthHandler) Readyz(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 500*time.Millisecond)
	defer cancel()
	w.Header().Set("Content-Type", "application/json")
	if err := h.redis.Ping(ctx); err != nil {
		w.WriteHeader(http.StatusServiceUnavailable)
		_, _ = w.Write([]byte(`{"status":"redis unavailable"}`))
		return
	}
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte(`{"status":"ready"}`))
}
