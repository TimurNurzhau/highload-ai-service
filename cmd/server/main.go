package main

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	_ "net/http/pprof"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/prometheus/client_golang/prometheus"

	"github.com/TimurNurzhau/highload-ai-service/internal/handlers"
	"github.com/TimurNurzhau/highload-ai-service/internal/metrics"
	"github.com/TimurNurzhau/highload-ai-service/internal/services"
	"github.com/TimurNurzhau/highload-ai-service/internal/storage"
	"github.com/TimurNurzhau/highload-ai-service/internal/utils"
)

func main() {
	log := slog.New(slog.NewTextHandler(os.Stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))

	// config из env
	addr := envOr("HTTP_ADDR", ":8080")
	redisAddr := envOr("REDIS_ADDR", "127.0.0.1:6379")
	redisPassword := envOr("REDIS_PASSWORD", "")
	rateRPS := 1000.0
	rateBurst := 2000

	// метрики — регистрируем один раз
	metrics.Register(prometheus.DefaultRegisterer)

	// redis
	redis := storage.NewRedisCache(redisAddr, redisPassword, 0, time.Minute)
	defer redis.Close()

	// проверка Redis на старте (не критично, но логируем)
	pingCtx, pingCancel := context.WithTimeout(context.Background(), 2*time.Second)
	if err := redis.Ping(pingCtx); err != nil {
		log.Warn("redis ping failed at startup", "err", err)
	} else {
		log.Info("redis connected", "addr", redisAddr)
	}
	pingCancel()

	// аналитика (goroutine + channel)
	analytics := services.NewAnalyticsService(log)
	defer analytics.Stop()

	// rate limiter
	rl := utils.NewRateLimiter(rateRPS, rateBurst)

	// роутер
	router := handlers.NewRouter(redis, analytics, log, rl)

	srv := &http.Server{
		Addr:              addr,
		Handler:           router,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      10 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	// graceful shutdown
	go func() {
		log.Info("server listening", "addr", addr)
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Error("listen failed", "err", err)
			os.Exit(1)
		}
	}()

	var pprofServer *http.Server
	if pprofAddr := os.Getenv("PPROF_ADDR"); pprofAddr != "" {
		pprofServer = &http.Server{
			Addr:              pprofAddr,
			Handler:           http.DefaultServeMux,
			ReadHeaderTimeout: 5 * time.Second,
		}
		go func() {
			log.Info("pprof listening", "addr", pprofAddr)
			if err := pprofServer.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
				log.Error("pprof listen failed", "err", err)
			}
		}()
	}

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGINT, syscall.SIGTERM)
	<-stop

	log.Info("shutdown signal received")
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := srv.Shutdown(ctx); err != nil {
		log.Error("graceful shutdown failed", "err", err)
	}
	if pprofServer != nil {
		if err := pprofServer.Shutdown(ctx); err != nil {
			log.Error("pprof shutdown failed", "err", err)
		}
	}
	log.Info("server stopped")
}

func envOr(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}
