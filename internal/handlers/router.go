package handlers

import (
	"log/slog"
	"net/http"

	"github.com/go-chi/chi/v5"
	"github.com/prometheus/client_golang/prometheus/promhttp"

	"github.com/TimurNurzhau/highload-ai-service/internal/services"
	"github.com/TimurNurzhau/highload-ai-service/internal/storage"
	"github.com/TimurNurzhau/highload-ai-service/internal/utils"
)

// NewRouter собирает chi-роутер и вешает глобальное middleware на весь роутер.
func NewRouter(
	redis *storage.RedisCache,
	analytics *services.AnalyticsService,
	log *slog.Logger,
	rl *utils.RateLimiter,
) http.Handler {
	health := NewHealthHandler(redis)
	ingest := NewIngestHandler(redis, analytics, log)
	analyze := NewAnalyzeHandler(analytics)

	r := chi.NewRouter()

	// ГЛОБАЛЬНОЕ middleware на весь роутер — порядок важен:
	// recover первым (ловит паники в остальных), затем logger, metrics, ratelimit.
	r.Use(utils.Recover(log))
	r.Use(utils.Logger(log))
	r.Use(utils.MetricsMiddleware)
	r.Use(rl.Middleware)

	r.Get("/healthz", health.Healthz)
	r.Get("/readyz", health.Readyz)
	r.Post("/ingest", ingest.Ingest)
	r.Get("/analyze", analyze.Analyze)
	r.Handle("/metrics", promhttp.Handler())

	return r
}
