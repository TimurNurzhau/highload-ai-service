package services

import (
	"math"
	"sync"
	"time"

	"github.com/TimurNurzhau/highload-ai-service/internal/models"
)

const (
	WindowSize      = 50
	ZScoreThreshold = 2.0
)

// TenantAnalytics держит скользящее окно на 50 событий по одному тенанту.
// Все операции под мьютексом — потокобезопасно.
type TenantAnalytics struct {
	mu     sync.Mutex
	tenant string
	buf    [WindowSize]float64 // значения RPS (по ним считаем avg и z-score)
	head   int                 // индекс следующей записи
	count  int                 // сколько реально заполнено (0..WindowSize)
	latest models.AnalysisResult
}

func NewTenantAnalytics(tenant string) *TenantAnalytics {
	return &TenantAnalytics{tenant: tenant}
}

// Add добавляет точку и возвращает результат анализа.
func (t *TenantAnalytics) Add(rps float64) models.AnalysisResult {
	t.mu.Lock()
	defer t.mu.Unlock()

	// 1) кладём значение в кольцо
	t.buf[t.head] = rps
	t.head = (t.head + 1) % WindowSize
	if t.count < WindowSize {
		t.count++
	}

	// 2) считаем avg/std по окну, включающему текущее значение
	avg, std := t.statsLocked()
	z := 0.0
	isAnomaly := false
	if std >= 1e-9 && t.count > 1 {
		z = (rps - avg) / std
		isAnomaly = math.Abs(z) > ZScoreThreshold
	}

	result := models.AnalysisResult{
		Tenant:     t.tenant,
		WindowSize: t.count,
		RollingAvg: avg,
		ZScore:     z,
		IsAnomaly:  isAnomaly,
		UpdatedAt:  time.Now().UTC(),
	}
	t.latest = result
	return result
}

// Snapshot возвращает текущее состояние окна без добавления.
func (t *TenantAnalytics) Snapshot() models.AnalysisResult {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.count == 0 {
		return models.AnalysisResult{
			Tenant:    t.tenant,
			UpdatedAt: time.Now().UTC(),
		}
	}
	return t.latest
}

// statsLocked считает avg и std по заполненной части буфера.
// Вызывать только под t.mu.
func (t *TenantAnalytics) statsLocked() (avg, std float64) {
	if t.count == 0 {
		return 0, 0
	}
	n := float64(t.count)
	sum := 0.0
	for i := 0; i < t.count; i++ {
		sum += t.buf[i]
	}
	avg = sum / n
	if t.count == 1 {
		return avg, 0
	}
	ss := 0.0
	for i := 0; i < t.count; i++ {
		d := t.buf[i] - avg
		ss += d * d
	}
	std = math.Sqrt(ss / n)
	return avg, std
}
