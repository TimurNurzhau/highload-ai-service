package services

import (
	"fmt"
	"testing"
)

func BenchmarkTenantAnalyticsAdd(b *testing.B) {
	analytics := NewTenantAnalytics("benchmark")
	b.ReportAllocs()

	for i := 0; i < b.N; i++ {
		analytics.Add(float64(i % 1000))
	}
}

func BenchmarkTenantAnalyticsAddParallel(b *testing.B) {
	for _, tenantCount := range []int{1, 16} {
		b.Run(fmt.Sprintf("%d_tenants", tenantCount), func(b *testing.B) {
			tenants := make([]*TenantAnalytics, tenantCount)
			for i := range tenants {
				tenants[i] = NewTenantAnalytics(fmt.Sprintf("tenant-%d", i))
			}

			b.ReportAllocs()
			b.RunParallel(func(pb *testing.PB) {
				i := 0
				for pb.Next() {
					tenants[i%len(tenants)].Add(float64(i % 1000))
					i++
				}
			})
		})
	}
}
