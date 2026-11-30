package utils

import (
	"net/http"
	"strconv"
	"time"

	"github.com/go-chi/chi/v5"
	"github.com/go-chi/chi/v5/middleware"

	"github.com/TimurNurzhau/highload-ai-service/internal/metrics"
)

// MetricsMiddleware инкрементирует HTTPRequestsTotal и наблюдает HTTPRequestDuration.
// ВАЖНО: label "path" — это шаблон роута (например, "/ingest"), а не сырой URL,
// иначе кардинальность метрики взорвётся от query-параметров.
func MetricsMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		ww := middleware.NewWrapResponseWriter(w, r.ProtoMajor)
		next.ServeHTTP(ww, r)

		routePattern := chi.RouteContext(r.Context()).RoutePattern()
		if routePattern == "" {
			routePattern = "unmatched"
		}

		status := strconv.Itoa(ww.Status())
		metrics.HTTPRequestsTotal.WithLabelValues(r.Method, routePattern, status).Inc()
		metrics.HTTPRequestDuration.WithLabelValues(r.Method, routePattern).
			Observe(time.Since(start).Seconds())
	})
}
