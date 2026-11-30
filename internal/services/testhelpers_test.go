package services

import (
	"io"
	"log/slog"
	"testing"
	"time"

	"github.com/TimurNurzhau/highload-ai-service/internal/models"
)

func newNopLogger(t *testing.T) *slog.Logger {
	t.Helper()
	return slog.New(slog.NewTextHandler(io.Discard, nil))
}

func mustMetric(tenant string, rps float64) models.Metric {
	return models.Metric{
		Tenant:    tenant,
		Timestamp: time.Now().UTC(),
		CPU:       10,
		RPS:       rps,
	}
}
