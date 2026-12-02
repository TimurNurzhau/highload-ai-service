package handlers

import (
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/TimurNurzhau/highload-ai-service/internal/models"
)

func TestIngestRejectsMultipleJSONValues(t *testing.T) {
	handler := NewIngestHandler(
		nil,
		nil,
		slog.New(slog.NewTextHandler(io.Discard, nil)),
	)
	body := `{"tenant":"tenant-1","timestamp":"2020-01-01T00:00:00Z","cpu":10,"rps":100} {}`
	request := httptest.NewRequest(http.MethodPost, "/ingest", strings.NewReader(body))
	response := httptest.NewRecorder()

	handler.Ingest(response, request)

	if response.Code != http.StatusBadRequest {
		t.Fatalf("status = %d, want %d", response.Code, http.StatusBadRequest)
	}
}

func TestValidateMetric(t *testing.T) {
	validMetric := models.Metric{
		Tenant:    "tenant-1",
		Timestamp: time.Now(),
		CPU:       0,
		RPS:       0,
	}

	tests := []struct {
		name    string
		metric  models.Metric
		wantErr string
	}{
		{name: "valid lower bounds", metric: validMetric},
		{
			name: "empty tenant",
			metric: func() models.Metric {
				m := validMetric
				m.Tenant = ""
				return m
			}(),
			wantErr: "tenant is required",
		},
		{
			name: "tenant too long",
			metric: func() models.Metric {
				m := validMetric
				m.Tenant = strings.Repeat("a", maxTenantIDLength+1)
				return m
			}(),
			wantErr: "tenant must be at most 128 bytes",
		},
		{
			name: "missing timestamp",
			metric: func() models.Metric {
				m := validMetric
				m.Timestamp = time.Time{}
				return m
			}(),
			wantErr: "timestamp is required",
		},
		{
			name: "timestamp too far in future",
			metric: func() models.Metric {
				m := validMetric
				m.Timestamp = time.Now().Add(2 * time.Minute)
				return m
			}(),
			wantErr: "timestamp is too far in the future",
		},
		{
			name: "CPU below range",
			metric: func() models.Metric {
				m := validMetric
				m.CPU = -0.1
				return m
			}(),
			wantErr: "cpu must be in [0,100]",
		},
		{
			name: "CPU above range",
			metric: func() models.Metric {
				m := validMetric
				m.CPU = 100.1
				return m
			}(),
			wantErr: "cpu must be in [0,100]",
		},
		{
			name: "negative RPS",
			metric: func() models.Metric {
				m := validMetric
				m.RPS = -0.1
				return m
			}(),
			wantErr: "rps must be >= 0",
		},
		{
			name: "valid upper CPU bound",
			metric: func() models.Metric {
				m := validMetric
				m.CPU = 100
				return m
			}(),
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := validateMetric(tt.metric)
			if tt.wantErr == "" {
				if err != nil {
					t.Fatalf("validateMetric() error = %v, want nil", err)
				}
				return
			}
			if err == nil || err.Error() != tt.wantErr {
				t.Fatalf("validateMetric() error = %v, want %q", err, tt.wantErr)
			}
		})
	}
}
