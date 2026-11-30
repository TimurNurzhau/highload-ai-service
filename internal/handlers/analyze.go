package handlers

import (
	"encoding/json"
	"net/http"

	"github.com/TimurNurzhau/highload-ai-service/internal/metrics"
	"github.com/TimurNurzhau/highload-ai-service/internal/services"
)

// AnalyzeHandler отдаёт GET /analyze.
type AnalyzeHandler struct {
	analytics *services.AnalyticsService
}

func NewAnalyzeHandler(analytics *services.AnalyticsService) *AnalyzeHandler {
	return &AnalyzeHandler{analytics: analytics}
}

// Analyze возвращает текущий снимок аналитики по тенанту.
func (h *AnalyzeHandler) Analyze(w http.ResponseWriter, r *http.Request) {
	tenant := r.URL.Query().Get("tenant")
	if tenant == "" {
		h.writeJSON(w, http.StatusBadRequest, map[string]string{"error": "tenant query param is required"})
		return
	}

	res, ok := h.analytics.Analyze(tenant)
	if !ok {
		h.writeJSON(w, http.StatusNotFound, map[string]string{"error": "tenant not found"})
		return
	}

	// обновляем метрики для Grafana
	metrics.CurrentRPS.WithLabelValues(tenant).Set(res.RollingAvg)
	if res.IsAnomaly {
		metrics.AnomaliesTotal.WithLabelValues(tenant).Inc()
	}

	h.writeJSON(w, http.StatusOK, res)
}

func (h *AnalyzeHandler) writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
