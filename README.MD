# Сервис анализа метрик высокой нагрузки

Go-сервис принимает метрики по арендаторам, сохраняет последние данные в Redis и асинхронно анализирует поток: рассчитывает скользящее среднее и z-score, выявляет аномалии. Для наблюдения предусмотрены Prometheus и Grafana; для Kubernetes настроен HPA.

## Возможности

- Приём метрик через HTTP API.
- Проверка входных данных и сохранение последней метрики арендатора в Redis.
- Асинхронный анализ с использованием скользящего среднего и z-score.
- Обнаружение аномальных значений.
- Экспорт метрик приложения для Prometheus.
- Развёртывание в Kubernetes с HPA: от 2 до 5 реплик, целевая загрузка CPU — 70%.
- Сценарий нагрузки на Locust, скрипт проверки точности и Go-бенчмарки аналитики.

## Технологии

Go, Redis, Docker Compose, Kubernetes, Helm, Prometheus, Grafana, Locust.

## Быстрый запуск

Нужны Docker и Docker Compose. Из корня проекта выполните:

```powershell
New-Item -ItemType Directory -Path logs -Force | Out-Null
$grafanaPasswordPath = "logs\grafana-admin-password.txt"
if (-not (Test-Path $grafanaPasswordPath)) {
    [System.IO.File]::WriteAllText(
        $grafanaPasswordPath,
        ([Guid]::NewGuid().ToString("N") + [Guid]::NewGuid().ToString("N"))
    )
}
$env:GRAFANA_ADMIN_PASSWORD = [System.IO.File]::ReadAllText($grafanaPasswordPath)
docker compose up -d --build
docker compose ps
```

Grafana login is `admin`; the generated password is stored in the Git-ignored
`logs/grafana-admin-password.txt`.

Сервисы будут доступны по адресам:

- API: `http://localhost:8080`
- Prometheus: `http://localhost:9090`
- Grafana: `http://localhost:3000`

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
- `analytics_accepted` в ответе — `false`, если очередь обработки переполнена
  или все места аналитики заняты обрабатываемыми tenant.

### Получение анализа

```http
GET /analyze?tenant=demo
```

Анализ выполняется асинхронно, поэтому сразу после отправки метрики результат может быть ещё не готов.
Состояние аналитики хранится отдельно в каждой реплике: каждая реплика удерживает
до 1000 tenant и вытесняет наименее недавно использовавшийся tenant при
достижении лимита. Неактивные более 10 минут данные удаляются при следующем
приёме метрики. После вытеснения `/analyze` для этого tenant вернёт 404.
Идентификатор tenant ограничен 128 байтами.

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

Перед развёртыванием `.\scripts\deploy-k8s.ps1` автоматически запускает
race-тесты Go, `go vet`, сборку Go-пакетов, проверку синтаксиса PowerShell и
Locust, а также проверку Docker Compose. Выполнить только этот этап и сохранить
результат в `logs/` можно командой:

```powershell
.\scripts\deploy-k8s.ps1 -PreflightOnly
```

Запустить тесты Go с включённым race detector:

```powershell
go test -race ./...
```

Redis round-trip integration test запускается, когда задан `REDIS_TEST_ADDR`;
без этой переменной он пропускается.

Запустить бенчмарки скользящего окна:

```powershell
go test ./internal/services -run '^$' -bench 'BenchmarkTenantAnalyticsAdd' -benchmem -count=3
```

Проверить конфигурацию Docker Compose:

```powershell
$env:GRAFANA_ADMIN_PASSWORD = "compose-validation-only"
docker compose config --quiet
Remove-Item Env:\GRAFANA_ADMIN_PASSWORD
```

Проверить точность анализа на тестовом наборе данных:

```powershell
.\scripts\validate.ps1 -BaseUrl http://localhost:8080
```

Скрипт проверяет health/readiness, отправляет контрольные метрики и отдельно
выводит MAPE/score скользящего среднего и метрики классификации аномалий:
accuracy, false-positive rate, recall и precision. При самостоятельном запуске
полный вывод сохраняется в `logs/validate-<timestamp>.log`; при запуске из
deploy-скрипта он попадает в общий transcript деплоя.

Для локального CPU-профиля при запущенном сервисе выполните
`.\scripts\profile.ps1 -Seconds 30`. Профиль, сводка `pprof -top` и transcript
сохраняются в `logs/`; этот шаг диагностический и не заменяет Locust-тест.

## GitHub Actions

Workflow `.github/workflows/ci.yml` запускается при push и pull request в `main`.
Он проверяет Go-тесты с race detector, `go vet`, сборку Go-пакетов, синтаксис
PowerShell-скриптов и Locust-сценария, Redis round-trip, конфигурацию Docker
Compose и сборку Docker-образа с проверкой лимита 300 MiB.
Развёртывание Minikube и нагрузочный тест требуют отдельного локального окружения
и в CI не запускаются.

## Уже проверенные результаты

Результаты ниже — запись предыдущих локальных проверок и первоначального
развёртывания в Minikube, а не текущий статус кластера. Они не заменяют
полноценный длительный нагрузочный тест; перед скриншотами запустите
автоматизированное развёртывание и обновите результаты фактическими логами.

Если профиль Minikube перегружен, можно безопасно остановить и затем заново
запустить только профиль проекта, не удаляя его данные:

```powershell
.\scripts\deploy-k8s.ps1 -RestartProfile
```

Этот режим сначала останавливает профиль, затем собирает образ и выполняет
обычный deploy. Он несовместим с `-Reset`.

### Go и локальный запуск

- `go test -race ./...` завершился успешно.
- На контрольном синтетическом наборе `scripts/validate.ps1` показывал 100% rolling-average score, 100% anomaly classification accuracy, 0% false-positive rate и 100% recall. Эти значения относятся только к синтетическому набору.
- В локальном Compose были проверены `/healthz`, `/readyz`, отправка метрик в `/ingest` и получение результата через `/analyze`.
- В локальном Compose страница pprof отвечала HTTP 200. Это подтверждает доступность endpoint, но не подтверждает наличие содержательного CPU-профиля под нагрузкой.
- Locust smoke-test выполнил 6 запросов без ошибок. Это короткая проверка доступности, а не подтверждение целевого RPS или задержки.

### Бенчмарк аналитики

Бенчмарк `TenantAnalytics.Add` выполнен на Windows/amd64, Intel Core i7-9750H CPU @ 2.60GHz:

| Сценарий | Результат | Аллокации |
| --- | ---: | ---: |
| Последовательная обработка | 133.5–135.4 ns/op | 0 B/op, 0 allocs/op |
| Параллельно, один тенант | 196.4–198.3 ns/op | 0 B/op, 0 allocs/op |
| Параллельно, 16 тенантов | 48.29–51.10 ns/op | 0 B/op, 0 allocs/op |

Это измерение ядра аналитики, а не пропускной способности всего HTTP-сервиса.

### Kubernetes и Redis

- Minikube, Kubernetes v1.37.0: узел `highload-ai-service` находился в состоянии `Ready`.
- Redis Pod `redis-master-0` был `Running`; `redis-cli ping` вернул `PONG`.
- Для Redis проверены `maxmemory = 128 MiB` и политика вытеснения `allkeys-lru`.
- Deployment `go-service` успешно завершил rollout; обе реплики были `Running` и `Ready`.
- HPA создан с минимумом 2, максимумом 5 реплик и целью CPU 70%.
- При первоначальной проверке HPA показывал `cpu: <unknown>/70%`, а `kubectl top pods` ещё не показывал метрики для Pods приложения. Масштабирование HPA пока не подтверждено.
- Ingress для `highload.local` создан, но ADDRESS был пустым; доступность маршрутов через Ingress ещё не проверена.
- Проверки Prometheus/Grafana и сбора метрик именно в Kubernetes ещё предстоит завершить.

## Нагрузочное тестирование

Для короткой проверки Locust против локального Compose подготовьте окружение:

```powershell
python -m venv .venv-loadtest
.\.venv-loadtest\Scripts\python.exe -m pip install -r loadtest\requirements.txt
```

Этот запуск — только smoke-test: указанное число пользователей само по себе
не подтверждает заданный RPS.

Для доказательного Kubernetes-теста, включая Ingress и наблюдение HPA, после
установки зависимостей запустите:

```powershell
.\scripts\deploy-k8s.ps1 -RunLoadTest
```

Скрипт сохраняет HTML/CSV-отчёты и логи в `logs/`, записывает HPA/Pod-снимки
каждые 15 секунд и возвращает ошибку, если тест длился меньше пяти минут,
средний RPS ниже 1000, p95 превышает порог или доля ошибок превышает 0,1%.
Порог p95 — 50 мс по умолчанию; для локального Minikube можно задать
`$env:MINIKUBE_LOADTEST_RELAXED = "1"` перед запуском, тогда допускается 150 мс.
Также проверяется, что HPA поднял число Ready-реплик выше минимального значения 2.
До успешного запуска эти показатели не считаются подтверждёнными.

Проверка маршрута Ingress выполняется через локальный port-forward с Host
`highload.local`; отдельный `minikube tunnel` не требуется. Port-forward процессы
работают в фоне, их PID сохраняются в `logs/deploy-k8s-port-forwards.json` и
останавливаются при следующем запуске deploy-скрипта. Прямой адрес Minikube
может быть недоступен с хоста Windows.

## Развёртывание в Kubernetes

Манифесты приложения, HPA, Ingress и мониторинга находятся в `deploy\k8s\`. Значения Helm-чартов — в `deploy\helm\`.

Подробная последовательность команд для Minikube и Helm приведена в [`deploy/helm/README.md`](deploy/helm/README.md). Развёртывание требует Minikube, kubectl и Helm; перед запуском проверьте доступную Docker Desktop память.

## Структура проекта

- `cmd/server/` — точка входа приложения.
- `internal/handlers/` — HTTP-обработчики API.
- `internal/services/` — аналитика, бизнес-логика и бенчмарки.
- `internal/storage/` — работа с Redis.
- `internal/metrics/` — метрики Prometheus.
- `deploy/k8s/` — Kubernetes-манифесты.
- `deploy/helm/` — настройки Helm и инструкции по развёртыванию.
- `loadtest/` — сценарий Locust.
- `scripts/` — вспомогательные скрипты проверки.