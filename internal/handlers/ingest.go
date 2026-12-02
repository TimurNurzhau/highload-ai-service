package handlers

import (
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"time"

	"github.com/TimurNurzhau/highload-ai-service/internal/models"
	"github.com/TimurNurzhau/highload-ai-service/internal/services"
	"github.com/TimurNurzhau/highload-ai-service/internal/storage"
)

const maxTenantIDLength = 128

// IngestHandler принимает POST /ingest.
type IngestHandler struct {
	redis     *storage.RedisCache
	analytics *services.AnalyticsService
	log       *slog.Logger
}

func NewIngestHandler(redis *storage.RedisCache, analytics *services.AnalyticsService, log *slog.Logger) *IngestHandler {
	return &IngestHandler{redis: redis, analytics: analytics, log: log}
}

// Ingest принимает Metric, валидирует, кладёт в Redis и в аналитику.
func (h *IngestHandler) Ingest(w http.ResponseWriter, r *http.Request) {
	var m models.Metric
	dec := json.NewDecoder(r.Body)
	dec.DisallowUnknownFields()
	if err := dec.Decode(&m); err != nil {
		h.writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid json: " + err.Error()})
		return
	}
	var trailing json.RawMessage
	if err := dec.Decode(&trailing); err != io.EOF {
		if err == nil {
			err = errString("request body must contain a single JSON value")
		}
		h.writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid json: " + err.Error()})
		return
	}
	if err := validateMetric(m); err != nil {
		h.writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}

	if err := h.redis.SetLatest(r.Context(), m); err != nil {
		h.log.Error("redis set failed", "err", err, "tenant", m.Tenant)
		h.writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "storage error"})
		return
	}

	// неблокирующий: если канал переполнен — метрика уже в Redis, аналитика дропнет
	accepted := h.analytics.Ingest(m)

	h.writeJSON(w, http.StatusOK, map[string]any{
		"status":             "accepted",
		"tenant":             m.Tenant,
		"analytics_accepted": accepted,
	})
}

// validateMetric — правила валидации входных данных.
func validateMetric(m models.Metric) error {
	if m.Tenant == "" {
		return errString("tenant is required")
	}
	if len(m.Tenant) > maxTenantIDLength {
		return errString("tenant must be at most 128 bytes")
	}
	if m.Timestamp.IsZero() {
		return errString("timestamp is required")
	}
	if m.Timestamp.After(time.Now().Add(time.Minute)) {
		return errString("timestamp is too far in the future")
	}
	if m.CPU < 0 || m.CPU > 100 {
		return errString("cpu must be in [0,100]")
	}
	if m.RPS < 0 {
		return errString("rps must be >= 0")
	}
	return nil
}

type errString string

func (e errString) Error() string { return string(e) }

func (h *IngestHandler) writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
