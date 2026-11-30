package models

import "time"

// Metric — одна точка потока: метрика от устройства/тенанта.
type Metric struct {
	Tenant    string    `json:"tenant"`
	Timestamp time.Time `json:"timestamp"`
	CPU       float64   `json:"cpu"`
	RPS       float64   `json:"rps"`
}

// AnalysisResult — результат аналитики по окну.
type AnalysisResult struct {
	Tenant     string    `json:"tenant"`
	WindowSize int       `json:"window_size"`
	RollingAvg float64   `json:"rolling_avg"`
	ZScore     float64   `json:"zscore"`
	IsAnomaly  bool      `json:"is_anomaly"`
	UpdatedAt  time.Time `json:"updated_at"`
}
