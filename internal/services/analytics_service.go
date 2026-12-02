package services

import (
	"log/slog"
	"sync"
	"time"

	"github.com/TimurNurzhau/highload-ai-service/internal/metrics"
	"github.com/TimurNurzhau/highload-ai-service/internal/models"
)

const (
	maxTrackedTenants = 1000
	tenantIdleTTL     = 10 * time.Minute
)

type tenantAnalyticsState struct {
	analytics *TenantAnalytics
	lastSeen  time.Time
	pending   int
}

type analyticsIngest struct {
	metric models.Metric
	state  *tenantAnalyticsState
}

// AnalyticsService — конкурентная обёртка над TenantAnalytics.
// Хендлеры шлют Metric в Ingest(), горутина складывает их в per-tenant окна.
type AnalyticsService struct {
	ingestCh      chan analyticsIngest
	mu            sync.RWMutex
	tenants       map[string]*tenantAnalyticsState
	maxTenants    int
	idleTTL       time.Duration
	log           *slog.Logger
	ingestMu      sync.RWMutex
	closed        bool
	stopOnce      sync.Once
	done          chan struct{}
}

func NewAnalyticsService(log *slog.Logger) *AnalyticsService {
	return newAnalyticsService(log, maxTrackedTenants, tenantIdleTTL)
}

func newAnalyticsService(log *slog.Logger, maxTenants int, idleTTL time.Duration) *AnalyticsService {
	s := &AnalyticsService{
		ingestCh:   make(chan analyticsIngest, 1000),
		tenants:    make(map[string]*tenantAnalyticsState),
		maxTenants: maxTenants,
		idleTTL:    idleTTL,
		log:        log,
		done:       make(chan struct{}),
	}
	go s.run()
	return s
}

// Ingest неблокирующий: при переполнении канала или отсутствии свободного
// места для активной аналитики точка отклоняется и логируется.
func (s *AnalyticsService) Ingest(m models.Metric) bool {
	s.ingestMu.RLock()
	defer s.ingestMu.RUnlock()
	if s.closed {
		return false
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if len(s.ingestCh) == cap(s.ingestCh) {
		s.log.Warn("analytics ingest channel full, dropping metric", "tenant", m.Tenant)
		return false
	}

	now := time.Now()
	s.evictIdleTenantsLocked(now)

	state, exists := s.tenants[m.Tenant]
	if !exists {
		if len(s.tenants) >= s.maxTenants && !s.evictLRUTenantLocked() {
			s.log.Warn("analytics tenant limit reached with no tenant available for eviction",
				"tenant", m.Tenant, "max_tenants", s.maxTenants)
			return false
		}
		state = &tenantAnalyticsState{analytics: NewTenantAnalytics(m.Tenant)}
		s.tenants[m.Tenant] = state
	}

	state.lastSeen = now
	state.pending++
	s.ingestCh <- analyticsIngest{metric: m, state: state}
	return true
}

// Analyze возвращает текущий снимок по тенанту.
func (s *AnalyticsService) Analyze(tenant string) (models.AnalysisResult, bool) {
	s.mu.RLock()
	state, ok := s.tenants[tenant]
	s.mu.RUnlock()
	if !ok {
		return models.AnalysisResult{}, false
	}
	result := state.analytics.Snapshot()
	if result.WindowSize == 0 {
		return models.AnalysisResult{}, false
	}
	return result, true
}

// run — единственный потребитель канала.
func (s *AnalyticsService) run() {
	defer close(s.done)
	for item := range s.ingestCh {
		result := item.state.analytics.Add(item.metric.RPS)
		metrics.CurrentRPS.WithLabelValues(item.metric.Tenant).Set(result.RollingAvg)
		if result.IsAnomaly {
			metrics.AnomaliesTotal.WithLabelValues(item.metric.Tenant).Inc()
		}

		s.mu.Lock()
		item.state.pending--
		s.mu.Unlock()
	}
}

func (s *AnalyticsService) evictIdleTenantsLocked(now time.Time) {
	for tenant, state := range s.tenants {
		if state.pending == 0 && now.Sub(state.lastSeen) >= s.idleTTL {
			s.evictTenantLocked(tenant)
		}
	}
}

func (s *AnalyticsService) evictLRUTenantLocked() bool {
	oldestTenant := ""
	var oldest time.Time
	for tenant, state := range s.tenants {
		if state.pending == 0 && (oldestTenant == "" || state.lastSeen.Before(oldest)) {
			oldestTenant = tenant
			oldest = state.lastSeen
		}
	}
	if oldestTenant == "" {
		return false
	}
	s.evictTenantLocked(oldestTenant)
	return true
}

func (s *AnalyticsService) evictTenantLocked(tenant string) {
	delete(s.tenants, tenant)
	metrics.CurrentRPS.DeleteLabelValues(tenant)
	metrics.AnomaliesTotal.DeleteLabelValues(tenant)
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
