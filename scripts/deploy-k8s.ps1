# scripts/deploy-k8s.ps1
# Полное развёртывание highload-ai-service в Minikube с нуля.
# Использование:
#   .\scripts\deploy-k8s.ps1            # обычный запуск (сохраняет существующий кластер)
#   .\scripts\deploy-k8s.ps1 -Reset     # удалить все minikube-профили и поднять заново

param(
    [switch]$Reset,
    [switch]$RunLoadTest
)

$ErrorActionPreference = "Stop"
$MINIKUBE_PROFILE = "highload-ai-service"
$ROOT = Split-Path -Parent $PSScriptRoot
Set-Location $ROOT

function Step($n, $msg) {
    Write-Host ""
    Write-Host "=== [$n] $msg ===" -ForegroundColor Cyan
}

function Assert-NativeCommandSuccess($operation) {
    if ($LASTEXITCODE -ne 0) {
        throw "$operation завершилась с кодом $LASTEXITCODE."
    }
}

function Open-TerminalWindow($title, $command) {
    $escapedRoot = $ROOT.Replace("'", "''")
    $escapedTitle = $title.Replace("'", "''")
    $windowCommand = "Set-Location -LiteralPath '$escapedRoot'; `$Host.UI.RawUI.WindowTitle = '$escapedTitle'; $command"
    $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($windowCommand))
    Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoExit", "-EncodedCommand", $encodedCommand) | Out-Null
}

function Test-LocalTcpPort([int]$port) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $client.Connect([System.Net.IPAddress]::Loopback, $port)
        return $true
    } catch [System.Net.Sockets.SocketException] {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Wait-ForTcpPort([int]$port, [int]$timeoutSeconds = 30) {
    $deadline = (Get-Date).AddSeconds($timeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (Test-LocalTcpPort $port) {
            return
        }
        Start-Sleep -Seconds 1
    }
    throw "Локальный порт $port не открылся за $timeoutSeconds секунд."
}

function Start-PortForwardWindow($title, $command, [int]$localPort) {
    if (Test-LocalTcpPort $localPort) {
        Write-Host "Порт $localPort уже занят; проверю доступный на нём сервис."
        return
    }
    Open-TerminalWindow $title $command
    Wait-ForTcpPort $localPort
}

function Wait-ForHttpEndpoint($url, [int]$timeoutSeconds = 60, $hostHeader = "") {
    $deadline = (Get-Date).AddSeconds($timeoutSeconds)
    $lastError = "нет HTTP-ответа"
    while ((Get-Date) -lt $deadline) {
        $request = [System.Net.HttpWebRequest]::Create($url)
        $request.Method = "GET"
        $request.Timeout = 5000
        $request.Proxy = $null
        if ($hostHeader) {
            $request.Host = $hostHeader
        }
        try {
            $response = $request.GetResponse()
            $statusCode = [int]$response.StatusCode
            $response.Close()
            if ($statusCode -ge 200 -and $statusCode -lt 300) {
                Write-Host "HTTP $statusCode $url"
                return
            }
            $lastError = "HTTP $statusCode"
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) {
                $response = $_.Exception.Response
                $lastError = "HTTP $([int]$response.StatusCode)"
                $response.Close()
            } else {
                $lastError = $_.Exception.Message
            }
        }
        Start-Sleep -Seconds 2
    }
    throw "Проверка $url не прошла за $timeoutSeconds секунд: $lastError"
}

# ---------------------------------------------------------------
Step "1/9" "Очистка старых профилей Minikube (если -Reset)"
if ($Reset) {
    $profiles = (minikube profile list -o json 2>$null | ConvertFrom-Json).valid
    if ($profiles) {
        foreach ($p in $profiles) {
            Write-Host "Удаляю профиль: $($p.Name)"
            minikube delete -p $p.Name
        }
    } else {
        Write-Host "Профилей нет — чисто"
    }
} else {
    Write-Host "Пропущено (запусти с -Reset, чтобы удалить всё)"
}

# ---------------------------------------------------------------
Step "2/9" "Запуск целевого профиля Minikube"
minikube start -p $MINIKUBE_PROFILE --driver=docker --cpus=2 --memory=2800mb
Assert-NativeCommandSuccess "Запуск Minikube"

# ---------------------------------------------------------------
Step "3/9" "Включение аддонов (metrics-server, ingress)"
minikube addons enable metrics-server -p $MINIKUBE_PROFILE
Assert-NativeCommandSuccess "Включение metrics-server"
minikube addons enable ingress -p $MINIKUBE_PROFILE
Assert-NativeCommandSuccess "Включение ingress"

# Ждём, пока metrics-server и ingress-controller поднимутся
Write-Host "Жду готовности metrics-server..."
kubectl wait --for=condition=available deployment/metrics-server -n kube-system --timeout=3m
Assert-NativeCommandSuccess "Ожидание metrics-server"
Write-Host "Жду готовности ingress-controller..."
kubectl wait --for=condition=available deployment/ingress-nginx-controller -n ingress-nginx --timeout=3m
Assert-NativeCommandSuccess "Ожидание ingress-controller"

# ---------------------------------------------------------------
Step "4/9" "Сборка и загрузка образа go-service:1.0"
if (-not (docker images -q go-service:1.0)) {
    docker build -t go-service:1.0 .
    Assert-NativeCommandSuccess "Сборка Docker-образа go-service:1.0"
} else {
    Write-Host "Образ go-service:1.0 уже собран"
}
minikube image load go-service:1.0 -p $MINIKUBE_PROFILE
Assert-NativeCommandSuccess "Загрузка образа go-service:1.0 в Minikube"

# ---------------------------------------------------------------
Step "5/9" "Helm-репозитории"
helm repo add bitnami https://charts.bitnami.com/bitnami --force-update
Assert-NativeCommandSuccess "Добавление Helm-репозитория bitnami"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
Assert-NativeCommandSuccess "Добавление Helm-репозитория prometheus-community"
# битый grafana-репо ломал repo update — удаляем, если он добавлен
$repos = helm repo list -o json | ConvertFrom-Json
Assert-NativeCommandSuccess "Получение списка Helm-репозиториев"
if ($repos | Where-Object { $_.name -eq "grafana" }) {
    helm repo remove grafana
    Assert-NativeCommandSuccess "Удаление Helm-репозитория grafana"
}
helm repo update
Assert-NativeCommandSuccess "Обновление Helm-репозиториев"

# ---------------------------------------------------------------
Step "6/9" "Redis через Helm"
$redisStatus = (helm list --filter '^redis$' --short 2>$null)
Assert-NativeCommandSuccess "Проверка Helm-релиза redis"
if ($redisStatus) {
    $st = (helm status redis -o json 2>$null | ConvertFrom-Json).info.status
    Assert-NativeCommandSuccess "Получение статуса Helm-релиза redis"
    Write-Host "Текущий статус redis: $st"
    if ($st -eq "failed" -or $st -eq "pending-install") {
        Write-Host "Удаляю failed-релиз redis..."
        helm uninstall redis
        Assert-NativeCommandSuccess "Удаление Helm-релиза redis"
    }
}
helm upgrade --install redis bitnami/redis -f deploy/helm/redis-values.yaml --wait --timeout 10m
Assert-NativeCommandSuccess "Установка Helm-релиза redis"

# ---------------------------------------------------------------
Step "7/9" "Применение манифестов приложения (Deployment, HPA, Ingress)"
kubectl apply -f deploy/k8s/go-service.yaml -f deploy/k8s/hpa.yaml -f deploy/k8s/ingress.yaml
Assert-NativeCommandSuccess "Применение манифестов приложения"
kubectl rollout status deployment/go-service --timeout=5m
Assert-NativeCommandSuccess "Ожидание rollout приложения"

# ---------------------------------------------------------------
Step "8/9" "Мониторинг (kube-prometheus-stack)"
$monStatus = (helm list --namespace monitoring --filter '^monitoring$' --short 2>$null)
Assert-NativeCommandSuccess "Проверка Helm-релиза monitoring"
if ($monStatus) {
    $st = (helm status monitoring --namespace monitoring -o json 2>$null | ConvertFrom-Json).info.status
    Assert-NativeCommandSuccess "Получение статуса Helm-релиза monitoring"
    Write-Host "Текущий статус monitoring: $st"
    if ($st -in @("failed", "pending-install", "pending-upgrade", "pending-rollback", "uninstalling")) {
        Write-Host "Удаляю незавершённый Helm-релиз monitoring..."
        helm uninstall monitoring -n monitoring --no-hooks --timeout 15m
        Assert-NativeCommandSuccess "Удаление Helm-релиза monitoring"
    }
}
helm upgrade --install monitoring prometheus-community/kube-prometheus-stack `
  --namespace monitoring --create-namespace `
  -f deploy/helm/kube-prometheus-stack-values.yaml `
  --wait --timeout 15m
Assert-NativeCommandSuccess "Установка Helm-релиза monitoring"

kubectl apply -f deploy/k8s/monitoring.yaml
Assert-NativeCommandSuccess "Применение манифестов мониторинга"

# ждём Grafana по label, а не по жёсткому имени
kubectl wait --for=condition=available deployment -l app.kubernetes.io/name=grafana -n monitoring --timeout=5m
Assert-NativeCommandSuccess "Ожидание готовности Grafana"

# ---------------------------------------------------------------
Step "9/9" "Открытие окон и проверка сервисов"
$tunnelProcesses = Get-CimInstance Win32_Process -Filter "Name = 'minikube.exe'" |
    Where-Object { $_.CommandLine -match '(^|\s)tunnel(\s|$)' -and $_.CommandLine -match [regex]::Escape($MINIKUBE_PROFILE) }
if ($tunnelProcesses) {
    Write-Host "Minikube tunnel уже запущен"
} else {
    Open-TerminalWindow "Minikube tunnel" "minikube tunnel -p $MINIKUBE_PROFILE"
}

Start-PortForwardWindow "API port-forward" "kubectl port-forward svc/go-service 18080:8080" 18080
Start-PortForwardWindow "Ingress port-forward" "kubectl port-forward -n ingress-nginx svc/ingress-nginx-controller 18081:80" 18081
Start-PortForwardWindow "Prometheus port-forward" "kubectl port-forward -n monitoring svc/monitoring-kube-prometheus-prometheus 9090:9090" 9090
Start-PortForwardWindow "Grafana port-forward" "kubectl port-forward -n monitoring svc/monitoring-grafana 3000:80" 3000

Write-Host ""
Write-Host "Проверка API liveness/readiness..."
Wait-ForHttpEndpoint "http://127.0.0.1:18080/healthz"
Wait-ForHttpEndpoint "http://127.0.0.1:18080/readyz"

Write-Host ""
Write-Host "Функциональная проверка аналитики..."
& (Join-Path $PSScriptRoot "validate.ps1") -BaseUrl "http://127.0.0.1:18080"

Write-Host ""
Write-Host "Проверка маршрута Ingress..."
Wait-ForHttpEndpoint "http://127.0.0.1:18081/healthz" 60 "highload.local"

Write-Host ""
Write-Host "Проверка Grafana и Prometheus..."
Wait-ForHttpEndpoint "http://127.0.0.1:3000/api/health"
Wait-ForHttpEndpoint "http://127.0.0.1:9090/-/ready"

$targetDeadline = (Get-Date).AddSeconds(90)
$goServiceTargets = @()
while ((Get-Date) -lt $targetDeadline) {
    $targetResponse = Invoke-RestMethod -Uri "http://127.0.0.1:9090/api/v1/targets?state=active" -TimeoutSec 10
    $goServiceTargets = @($targetResponse.data.activeTargets | Where-Object { $_.labels.job -like "*go-service*" })
    $unhealthyTargets = @($goServiceTargets | Where-Object { $_.health -ne "up" })
    if ($goServiceTargets.Count -gt 0 -and $unhealthyTargets.Count -eq 0) {
        break
    }
    Start-Sleep -Seconds 5
}
if ($goServiceTargets.Count -eq 0) {
    throw "Prometheus не обнаружил target go-service за 90 секунд."
}
if ($unhealthyTargets.Count -gt 0) {
    throw "Prometheus target go-service не в состоянии up: $($unhealthyTargets[0].health)."
}
Write-Host "Prometheus target go-service: up"

Write-Host ""
Write-Host "Проверка метрик HPA..."
$podMetrics = $null
$metricsError = ""
for ($attempt = 0; $attempt -lt 12 -and -not $podMetrics; $attempt++) {
    try {
        $podMetrics = kubectl top pods -l app=go-service --no-headers
        Assert-NativeCommandSuccess "Получение метрик Pod приложения"
    } catch {
        $metricsError = $_.Exception.Message
        Start-Sleep -Seconds 5
    }
}
if ($podMetrics) {
    $podMetrics | ForEach-Object { Write-Host $_ }
} else {
    Write-Warning "Metrics API пока не вернул CPU/память Pod: $metricsError"
}

$hpa = (kubectl get hpa go-service -o json | ConvertFrom-Json)
Assert-NativeCommandSuccess "Получение состояния HPA"
$cpuMetric = @($hpa.status.currentMetrics | Where-Object { $_.type -eq "Resource" -and $_.resource.name -eq "cpu" })
if ($cpuMetric.Count -eq 0 -or $null -eq $cpuMetric[0].resource.current.averageUtilization) {
    Write-Warning "HPA пока показывает CPU <unknown>; проверь metrics-server и kubectl top pods."
} else {
    Write-Host "HPA CPU: $($cpuMetric[0].resource.current.averageUtilization)%"
}

if ($RunLoadTest) {
    $locustPath = Join-Path $ROOT ".venv-loadtest\Scripts\locust.exe"
    if (-not (Test-Path $locustPath)) {
        throw "Locust не найден: $locustPath. Создай окружение по README или запусти без -RunLoadTest."
    }
    $quotedLocustPath = "'" + $locustPath.Replace("'", "''") + "'"
    $locustCommand = "& $quotedLocustPath -f 'loadtest\locustfile.py' --host http://127.0.0.1:18080 --users 200 --spawn-rate 40 --run-time 5m --headless"
    Open-TerminalWindow "Locust 5-minute load test" $locustCommand
}

Write-Host ""
Write-Host "--- Поды ---"
kubectl get pods
Assert-NativeCommandSuccess "Получение списка Pod"
Write-Host ""
Write-Host "--- HPA ---"
kubectl get hpa
Assert-NativeCommandSuccess "Получение списка HPA"
Write-Host ""
Write-Host "--- Ingress ---"
kubectl get ingress
Assert-NativeCommandSuccess "Получение списка Ingress"
Write-Host ""
Write-Host "--- Helm-релизы ---"
helm list -A
Assert-NativeCommandSuccess "Получение списка Helm-релизов"

Write-Host ""
Write-Host "=== Проверки завершены ===" -ForegroundColor Green
Write-Host "API:     http://127.0.0.1:18080"
Write-Host "Ingress: http://127.0.0.1:18081 (Host: highload.local)"
Write-Host "Prometheus: http://127.0.0.1:9090"
Write-Host "Grafana:    http://127.0.0.1:3000"
Write-Host "Оставь открытыми окна tunnel и port-forward, пока используешь сервисы."
if (-not $RunLoadTest) {
    Write-Host "Для отдельного пятиминутного Locust-теста запусти скрипт с параметром -RunLoadTest."
}