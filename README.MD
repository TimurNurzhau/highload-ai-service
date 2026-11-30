# Сервис анализа метрик высокой нагрузки

Go-сервис принимает метрики по арендаторам, сохраняет последние данные в Redis и асинхронно анализирует поток: рассчитывает скользящее среднее и z-score, выявляет аномалии. Для наблюдения предусмотрены Prometheus и Grafana; для Kubernetes настроен HPA.

## Возможности

- Приём метрик через HTTP API.
- Проверка входных данных и сохранение последней метрики арендатора в Redis.
- Асинхронный анализ с использованием скользящего среднего и z-score.
- Обнаружение аномальных значений.
- Экспорт метрик приложения для Prometheus.
- Развёртывание в Kubernetes с HPA: от 2 до 4 реплик, целевая загрузка CPU — 70%.
- Сценарий нагрузки на Locust и скрипт проверки точности анализа.

## Технологии

Go, Redis, Docker Compose, Kubernetes, Helm, Prometheus, Grafana, Locust.

## Быстрый запуск

Нужны Docker и Docker Compose. Из корня проекта выполните:

```powershell
docker compose up -d --build
docker compose ps
```

Сервисы будут доступны по адресам:

- API: `http://localhost:8080`
- Prometheus: `http://localhost:9090`
- Grafana: `http://localhost:3000`

Для локальной конфигурации Grafana заданы логин и пароль `admin` / `admin`. Не используйте эти учётные данные в публичной или производственной среде.

Остановить сервисы:

```powershell
docker compose down
```

## HTTP API

### Проверка состояния

```http
GET /healthz
GET /readyz
```

`/healthz` проверяет, что приложение отвечает. `/readyz` дополнительно проверяет доступность Redis.

### Приём метрики

```http
POST /ingest
Content-Type: application/json
```

Пример для PowerShell:

```powershell
$body = @{
    tenant = "demo"
    timestamp = [DateTime]::UtcNow.ToString("o")
    cpu = 25
    rps = 100
} | ConvertTo-Json

Invoke-RestMethod `
  -Uri "http://localhost:8080/ingest" `
  -Method Post `
  -ContentType "application/json" `
  -Body $body
```

Поля запроса:

- `tenant` — идентификатор арендатора, обязателен.
- `timestamp` — время измерения, обязательно; не должно быть более чем на минуту в будущем.
- `cpu` — загрузка CPU от 0 до 100.
- `rps` — число запросов в секунду, неотрицательное.

### Получение анализа

```http
GET /analyze?tenant=demo
```

Анализ выполняется асинхронно, поэтому сразу после отправки метрики результат может быть ещё не готов.

Пример:

```powershell
Start-Sleep -Milliseconds 250
Invoke-RestMethod -Uri "http://localhost:8080/analyze?tenant=demo"
```

В ответе возвращаются `tenant`, `window_size`, `rolling_avg`, `zscore`, `is_anomaly` и `updated_at`.

### Метрики Prometheus

```http
GET /metrics
```

## Проверки

Запустить тесты Go с включённым race detector:

```powershell
go test -race ./...
```

Проверить конфигурацию Docker Compose:

```powershell
docker compose config --quiet
```

Проверить точность анализа на тестовом наборе данных:

```powershell
.\scripts\validate.ps1 -BaseUrl http://localhost:8080
```

Скрипт отправляет контрольные метрики и выводит точность скользящего среднего, долю ложноположительных результатов и полноту обнаружения аномалий.

## Нагрузочное тестирование

После запуска приложения подготовьте виртуальное окружение и установите зависимости Locust:

```powershell
python -m venv .venv-loadtest
.\.venv-loadtest\Scripts\python.exe -m pip install -r loadtest\requirements.txt
```

Запустите тест на пять минут:

```powershell
.\.venv-loadtest\Scripts\locust.exe `
  -f loadtest\locustfile.py `
  --host http://localhost:8080 `
  --users 100 `
  --spawn-rate 20 `
  --run-time 5m `
  --headless
```

Результат зависит от ресурсов компьютера и конфигурации среды. Нагрузочный тест сам по себе не подтверждает достижение заданного RPS или целевой задержки.

## Развёртывание в Kubernetes

Манифесты приложения, HPA и мониторинга находятся в `deploy\k8s\`. Значения Helm-чартов — в `deploy\helm\`.

Подробная последовательность команд для Minikube и Helm приведена в [`deploy/helm/README.md`](deploy/helm/README.md). Развёртывание требует Minikube, kubectl и Helm; перед запуском проверьте доступную Docker Desktop память.

## Структура проекта

- `cmd/server/` — точка входа приложения.
- `internal/handlers/` — HTTP-обработчики API.
- `internal/services/` — аналитика и бизнес-логика.
- `internal/storage/` — работа с Redis.
- `internal/metrics/` — метрики Prometheus.
- `deploy/k8s/` — Kubernetes-манифесты.
- `deploy/helm/` — настройки Helm и инструкции по развёртыванию.
- `loadtest/` — сценарий Locust.
- `scripts/` — вспомогательные скрипты проверки.