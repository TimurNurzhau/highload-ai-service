package services

import (
	"math"
	"sync"
	"testing"
	"time"

	"github.com/TimurNurzhau/highload-ai-service/internal/models"
)

// TestRollingAverage проверяет, что avg по окну считается верно.
func TestRollingAverage(t *testing.T) {
	ta := NewTenantAnalytics("t1")
	for i := 1; i <= 10; i++ {
		ta.Add(float64(i))
	}
	res := ta.Snapshot()
	// avg(1..10) = 5.5
	if math.Abs(res.RollingAvg-5.5) > 1e-9 {
		t.Fatalf("rolling avg = %v, want 5.5", res.RollingAvg)
	}
	if res.WindowSize != 10 {
		t.Fatalf("window size = %d, want 10", res.WindowSize)
	}
}

// TestWindowCapsAt50 проверяет, что окно не растёт больше 50.
func TestWindowCapsAt50(t *testing.T) {
	ta := NewTenantAnalytics("t1")
	for i := 0; i < 100; i++ {
		ta.Add(1.0)
	}
	if res := ta.Snapshot(); res.WindowSize != WindowSize {
		t.Fatalf("window size = %d, want %d", res.WindowSize, WindowSize)
	}
}

func TestRollingAverageUsesLatestWindowAfterWrap(t *testing.T) {
	ta := NewTenantAnalytics("t1")
	for i := 1; i <= 60; i++ {
		ta.Add(float64(i))
	}

	res := ta.Snapshot()
	if res.WindowSize != WindowSize {
		t.Fatalf("window size = %d, want %d", res.WindowSize, WindowSize)
	}
	if math.Abs(res.RollingAvg-35.5) > 1e-9 {
		t.Fatalf("rolling avg = %v, want 35.5", res.RollingAvg)
	}
}

// TestZScoreAnomaly: константный профиль, затем резкий выброс -> аномалия.
func TestZScoreAnomaly(t *testing.T) {
	ta := NewTenantAnalytics("t1")
	for i := 0; i < 30; i++ {
		ta.Add(10.0)
	}
	res := ta.Add(100.0) // резкий выброс
	if !res.IsAnomaly {
		t.Fatalf("expected anomaly, z=%v", res.ZScore)
	}
	if math.Abs(res.ZScore) <= ZScoreThreshold {
		t.Fatalf("z-score = %v, want > %v", res.ZScore, ZScoreThreshold)
	}
}

func TestSnapshotReturnsLatestAnomaly(t *testing.T) {
	ta := NewTenantAnalytics("t1")
	for i := 0; i < 30; i++ {
		ta.Add(10.0)
	}

	added := ta.Add(100.0)
	snapshot := ta.Snapshot()

	if !snapshot.IsAnomaly {
		t.Fatal("snapshot lost the latest anomaly")
	}
	if snapshot.ZScore != added.ZScore || snapshot.WindowSize != added.WindowSize {
		t.Fatalf("snapshot = %+v, latest analysis = %+v", snapshot, added)
	}
}

// TestNoAnomalyOnConstant: stddev=0 -> не должно быть NaN и аномалии.
func TestNoAnomalyOnConstant(t *testing.T) {
	ta := NewTenantAnalytics("t1")
	for i := 0; i < 30; i++ {
		res := ta.Add(5.0)
		if res.IsAnomaly {
			t.Fatalf("unexpected anomaly on constant profile, z=%v", res.ZScore)
		}
		if math.IsNaN(res.ZScore) || math.IsInf(res.ZScore, 0) {
			t.Fatalf("z-score must not be NaN/Inf, got %v", res.ZScore)
		}
	}
}

// TestRaceConcurrentIngest — гоняем горутины, ловим data race через -race.
func TestRaceConcurrentIngest(t *testing.T) {
	ta := NewTenantAnalytics("t1")
	var wg sync.WaitGroup
	for i := 0; i < 50; i++ {
		wg.Add(1)
		go func(v float64) {
			defer wg.Done()
			ta.Add(v)
		}(float64(i))
	}
	wg.Wait()
	res := ta.Snapshot()
	if res.WindowSize != WindowSize {
		t.Fatalf("window size = %d, want %d", res.WindowSize, WindowSize)
	}
}

// TestAnalyticsServiceChannel — сквозной тест: Ingest -> канал -> Analyze.
func TestAnalyticsServiceChannel(t *testing.T) {
	log := newNopLogger(t)
	svc := NewAnalyticsService(log)
	defer svc.Stop()

	for i := 0; i < 20; i++ {
		svc.Ingest(mustMetric("t1", float64(i)))
	}

	// ждём, пока горутина обработает все 20 метрик (таймаут 2с)
	deadline := time.Now().Add(2 * time.Second)
	var res models.AnalysisResult
	var ok bool
	for time.Now().Before(deadline) {
		res, ok = svc.Analyze("t1")
		if ok && res.WindowSize == 20 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if !ok || res.WindowSize != 20 {
		t.Fatalf("after ingest: ok=%v window=%d, want window=20", ok, res.WindowSize)
	}
}

func TestAnalyticsServiceAnalyzeReturnsLatestAnomaly(t *testing.T) {
	svc := NewAnalyticsService(newNopLogger(t))
	defer svc.Stop()

	for i := 0; i < 30; i++ {
		svc.Ingest(mustMetric("t2", 10))
	}
	svc.Ingest(mustMetric("t2", 100))

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		res, ok := svc.Analyze("t2")
		if ok && res.WindowSize == 31 {
			if !res.IsAnomaly {
				t.Fatalf("latest result should be an anomaly, got z-score %v", res.ZScore)
			}
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("analytics service did not process all 31 metrics")
}

func TestAnalyticsServiceStopIsSafeWithConcurrentIngest(t *testing.T) {
	svc := NewAnalyticsService(newNopLogger(t))

	start := make(chan struct{})
	var producers sync.WaitGroup
	for i := 0; i < 16; i++ {
		producers.Add(1)
		go func() {
			defer producers.Done()
			<-start
			for j := 0; j < 1000; j++ {
				svc.Ingest(models.Metric{Tenant: "stop-test", RPS: float64(j)})
			}
		}()
	}

	close(start)
	svc.Stop()
	producers.Wait()
	svc.Stop()

	if svc.Ingest(models.Metric{Tenant: "stop-test", RPS: 1}) {
		t.Fatal("Ingest accepted a metric after Stop")
	}
}
