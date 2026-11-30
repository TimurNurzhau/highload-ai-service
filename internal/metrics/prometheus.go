package metrics

import (
	"github.com/prometheus/client_golang/prometheus"
)

// HTTPRequestsTotal — счётчик HTTP-запросов по method/path/status.
var HTTPRequestsTotal = prometheus.NewCounterVec(
	prometheus.CounterOpts{
		Name: "http_requests_total",
		Help: "Total number of HTTP requests",
	},
	[]string{"method", "path", "status"},
)

// HTTPRequestDuration — гистограмма latency.
// Бакеты кастомные, чтобы histogram_quantile покрывал SLO < 50 мс.
var HTTPRequestDuration = prometheus.NewHistogramVec(
	prometheus.HistogramOpts{
		Name:    "http_request_duration_seconds",
		Help:    "HTTP request latency in seconds",
		Buckets: []float64{0.001, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1},
	},
	[]string{"method", "path"},
)

// AnomaliesTotal — счётчик обнаруженных аномалий по тенанту.
var AnomaliesTotal = prometheus.NewCounterVec(
	prometheus.CounterOpts{
		Name: "anomalies_total",
		Help: "Total number of detected anomalies",
	},
	[]string{"tenant"},
)

// CurrentRPS — текущий RPS (rolling average) по тенанту.
var CurrentRPS = prometheus.NewGaugeVec(
	prometheus.GaugeOpts{
		Name: "current_rps",
		Help: "Current rolling average RPS per tenant",
	},
	[]string{"tenant"},
)

// Register регистрирует все метрики в переданном регистраторе.
// Вызывать один раз из main.
func Register(reg prometheus.Registerer) {
	reg.MustRegister(HTTPRequestsTotal, HTTPRequestDuration, AnomaliesTotal, CurrentRPS)
}
