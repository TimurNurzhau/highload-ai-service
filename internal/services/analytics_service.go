package services

import (
	"log/slog"
	"sync"

	"github.com/TimurNurzhau/highload-ai-service/internal/metrics"
	"github.com/TimurNurzhau/highload-ai-service/internal/models"
)

// AnalyticsService — конкурентная обёртка над TenantAnalytics.
// Хендлеры шлют Metric в Ingest(), горутина складывает их в per-tenant окна.
type AnalyticsService struct {
	ingestCh chan models.Metric
	mu       sync.RWMutex
	tenants  map[string]*TenantAnalytics
	log      *slog.Logger
	ingestMu sync.RWMutex
	closed   bool
	stopOnce sync.Once
	done     chan struct{}
}

func NewAnalyticsService(log *slog.Logger) *AnalyticsService {
	s := &AnalyticsService{
		ingestCh: make(chan models.Metric, 1000),
		tenants:  make(map[string]*TenantAnalytics),
		log:      log,
		done:     make(chan struct{}),
	}
	go s.run()
	return s
}

// Ingest неблокирующий: если канал переполнен — дропаем точку и логируем.
func (s *AnalyticsService) Ingest(m models.Metric) bool {
	s.ingestMu.RLock()
	defer s.ingestMu.RUnlock()
	if s.closed {
		return false
	}

	select {
	case s.ingestCh <- m:
		return true
	default:
		s.log.Warn("analytics ingest channel full, dropping metric", "tenant", m.Tenant)
		return false
	}
}

// Analyze возвращает текущий снимок по тенанту.
func (s *AnalyticsService) Analyze(tenant string) (models.AnalysisResult, bool) {
	s.mu.RLock()
	ta, ok := s.tenants[tenant]
	s.mu.RUnlock()
	if !ok {
		return models.AnalysisResult{}, false
	}
	return ta.Snapshot(), true
}

// run — единственный потребитель канала.
func (s *AnalyticsService) run() {
	defer close(s.done)
	for m := range s.ingestCh {
		s.mu.RLock()
		ta, ok := s.tenants[m.Tenant]
		s.mu.RUnlock()
		if !ok {
			s.mu.Lock()
			if ta, ok = s.tenants[m.Tenant]; !ok {
				ta = NewTenantAnalytics(m.Tenant)
				s.tenants[m.Tenant] = ta
			}
			s.mu.Unlock()
		}
		result := ta.Add(m.RPS)
		metrics.CurrentRPS.WithLabelValues(m.Tenant).Set(result.RollingAvg)
		if result.IsAnomaly {
			metrics.AnomaliesTotal.WithLabelValues(m.Tenant).Inc()
		}
	}
}

// Stop закрывает канал и ждёт завершения горутины.
func (s *AnalyticsService) Stop() {
	s.stopOnce.Do(func() {
		s.ingestMu.Lock()
		s.closed = true
		close(s.ingestCh)
		s.ingestMu.Unlock()
		<-s.done
	})
}
