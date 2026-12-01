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
$script:MetricsApiDiagnosticsShown = $false
Set-Location $ROOT

$script:RunTimestamp = Get-Date -Format "yyyyMMdd-HHmmss"
$script:LogDirectory = Join-Path $ROOT "logs"
New-Item -ItemType Directory -Path $script:LogDirectory -Force | Out-Null
$script:TranscriptPath = Join-Path $script:LogDirectory "deploy-k8s-$($script:RunTimestamp).log"
$script:TranscriptStarted = $false
trap {
    if ($script:TranscriptStarted) {
        Write-Host "Скрипт завершился с ошибкой: $($_.Exception.Message)" -ForegroundColor Red
        Stop-Transcript | Out-Null
        $script:TranscriptStarted = $false
    }
    throw
}
Start-Transcript -Path $script:TranscriptPath -Force | Out-Null
$script:TranscriptStarted = $true
Write-Host "Лог запуска: $script:TranscriptPath"

function Step($n, $msg) {
    Write-Host ""
    Write-Host "=== [$n] $msg ===" -ForegroundColor Cyan
}

function Assert-NativeCommandSuccess($operation) {
    if ($LASTEXITCODE -ne 0) {
        throw "$operation завершилась с кодом $LASTEXITCODE."
    }
}

function Invoke-KubectlDiagnostic {
    param(
        [string]$Title,
        [string[]]$Arguments
    )

    Write-Host ""
    Write-Host "--- $Title ---"
    try {
        $output = & kubectl @Arguments 2>&1
        $exitCode = $LASTEXITCODE
        if ($output) {
            $output | ForEach-Object { Write-Host $_ }
        }
        if ($exitCode -ne 0) {
            Write-Warning "$Title завершилась с кодом $exitCode."
        }
    } catch {
        Write-Warning "$Title завершилась с ошибкой: $($_.Exception.Message)"
    }
}

function Invoke-DockerDiagnostic {
    param(
        [string]$Title,
        [string[]]$Arguments
    )

    Write-Host ""
    Write-Host "--- $Title ---"
    try {
        $output = & docker @Arguments 2>&1
        $exitCode = $LASTEXITCODE
        if ($output) {
            $output | ForEach-Object { Write-Host $_ }
        }
        if ($exitCode -ne 0) {
            Write-Warning "$Title завершилась с кодом $exitCode."
        }
    } catch {
        Write-Warning "$Title завершилась с ошибкой: $($_.Exception.Message)"
    }
}

function Show-MetricsApiDiagnostics {
    param([switch]$Force)

    if ($script:MetricsApiDiagnosticsShown -and -not $Force) {
        return
    }
    $script:MetricsApiDiagnosticsShown = $true

    Step "Диагностика Metrics API" "Проверка APIService, metrics-server и его endpoint"
    Invoke-KubectlDiagnostic -Title "APIService status" -Arguments @(
        "get", "apiservice", "v1beta1.metrics.k8s.io", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "APIService details" -Arguments @(
        "describe", "apiservice", "v1beta1.metrics.k8s.io", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "metrics-server Pods" -Arguments @(
        "get", "pods", "-n", "kube-system", "-l", "k8s-app=metrics-server", "-o", "wide", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "metrics-server Service" -Arguments @(
        "get", "svc", "metrics-server", "-n", "kube-system", "-o", "wide", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "metrics-server Endpoints" -Arguments @(
        "get", "endpoints", "metrics-server", "-n", "kube-system", "-o", "wide", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "metrics-server logs" -Arguments @(
        "logs", "deployment/metrics-server", "-n", "kube-system", "--tail=80", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "metrics-server previous logs" -Arguments @(
        "logs", "deployment/metrics-server", "-n", "kube-system", "--previous", "--tail=80", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "kube-system events" -Arguments @(
        "get", "events", "-n", "kube-system", "--sort-by=.lastTimestamp", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Metrics API nodes response" -Arguments @(
        "get", "--raw=/apis/metrics.k8s.io/v1beta1/nodes", "--request-timeout=10s"
    )
}

function Show-ClusterDiagnostics {
    Step "Диагностика кластера" "Состояние узла, Metrics API, Ingress, Grafana и ресурсы Docker"
    Invoke-KubectlDiagnostic -Title "Nodes" -Arguments @(
        "get", "nodes", "-o", "wide", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Node conditions and events" -Arguments @(
        "describe", "node", $MINIKUBE_PROFILE, "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Ingress controller Pods" -Arguments @(
        "get", "pods", "-n", "ingress-nginx", "-o", "wide", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Ingress controller Service and endpoints" -Arguments @(
        "get", "svc,endpoints", "ingress-nginx-controller", "-n", "ingress-nginx", "-o", "wide", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Ingress namespace events" -Arguments @(
        "get", "events", "-n", "ingress-nginx", "--sort-by=.lastTimestamp", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Ingress controller current logs" -Arguments @(
        "logs", "deployment/ingress-nginx-controller", "-n", "ingress-nginx", "--all-containers=true", "--tail=80", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Ingress controller previous logs" -Arguments @(
        "logs", "deployment/ingress-nginx-controller", "-n", "ingress-nginx", "--all-containers=true", "--previous", "--tail=80", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Grafana Pods" -Arguments @(
        "get", "pods", "-n", "monitoring", "-l", "app.kubernetes.io/name=grafana", "-o", "wide", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Grafana Service and endpoints" -Arguments @(
        "get", "svc,endpoints", "monitoring-grafana", "-n", "monitoring", "-o", "wide", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Grafana current logs" -Arguments @(
        "logs", "deployment/monitoring-grafana", "-n", "monitoring", "--all-containers=true", "--tail=80", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Grafana previous logs" -Arguments @(
        "logs", "deployment/monitoring-grafana", "-n", "monitoring", "--all-containers=true", "--previous", "--tail=80", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Metrics API node metrics" -Arguments @(
        "top", "nodes", "--request-timeout=10s"
    )
    Show-MetricsApiDiagnostics -Force
    Invoke-DockerDiagnostic -Title "Minikube Docker resource usage" -Arguments @(
        "stats", "--no-stream", $MINIKUBE_PROFILE
    )
}

function Get-MetricsServerRestartSnapshot {
    $pods = kubectl get pods -n kube-system -l k8s-app=metrics-server -o json | ConvertFrom-Json
    Assert-NativeCommandSuccess "Получение состояния перезапусков metrics-server"

    $snapshot = @{}
    foreach ($pod in $pods.items) {
        $restartCount = 0
        foreach ($containerStatus in @($pod.status.containerStatuses)) {
            $restartCount += [int]$containerStatus.restartCount
        }
        $snapshot[$pod.metadata.uid] = [PSCustomObject]@{
            Name = $pod.metadata.name
            RestartCount = $restartCount
        }
    }

    if ($snapshot.Count -eq 0) {
        throw "Не найдено Pod'ов metrics-server для проверки restart count."
    }
    return ,$snapshot
}

function Invoke-KubectlWithRetry {
    param(
        [string]$Operation,
        [string[]]$Arguments,
        [int]$Attempts = 3
    )

    $lastError = ""
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try {
            & kubectl @Arguments
            if ($LASTEXITCODE -eq 0) {
                return
            }
            $lastError = "kubectl завершился с кодом $LASTEXITCODE"
        } catch {
            $lastError = $_.Exception.Message
        }

        if ($attempt -lt $Attempts) {
            Write-Warning "${Operation}: попытка $attempt/$Attempts не удалась: $lastError. Повтор через 5 секунд."
            Start-Sleep -Seconds 5
        }
    }

    throw "$Operation не выполнена после $Attempts попыток: $lastError"
}

function Open-TerminalWindow($title, $command) {
    $escapedRoot = $ROOT.Replace("'", "''")
    $escapedTitle = $title.Replace("'", "''")
    $safeTitle = $title -replace '[^A-Za-z0-9_-]', '-'
    $windowLogPath = Join-Path $script:LogDirectory "$($script:RunTimestamp)-$safeTitle.log"
    $escapedWindowLogPath = $windowLogPath.Replace("'", "''")
    $windowCommand = "Set-Location -LiteralPath '$escapedRoot'; `$Host.UI.RawUI.WindowTitle = '$escapedTitle'; Write-Host 'Лог окна: $escapedWindowLogPath'; & { $command } 2>&1 | Tee-Object -FilePath '$escapedWindowLogPath' -Append"
    $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($windowCommand))
    Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoProfile", "-NoExit", "-EncodedCommand", $encodedCommand) | Out-Null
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

function Wait-ForTcpPort([int]$port, [int]$timeoutSeconds = 60) {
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
    Start-Sleep -Seconds 2
    Wait-ForTcpPort $localPort 60
}

function Wait-ForServiceEndpoints {
    param(
        [string]$Namespace,
        [string]$Service,
        [int]$TimeoutSeconds = 120
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $endpoints = kubectl get endpoints $Service -n $Namespace -o json --request-timeout=10s | ConvertFrom-Json
        Assert-NativeCommandSuccess "Получение endpoints сервиса $Namespace/$Service"

        $readyEndpointCount = 0
        foreach ($subset in $endpoints.subsets) {
            $readyEndpointCount += @($subset.addresses).Count
        }
        if ($readyEndpointCount -gt 0) {
            Write-Host "Service $($Namespace)/$($Service): ready endpoints=$readyEndpointCount"
            return
        }
        Start-Sleep -Seconds 5
    }

    throw "У сервиса $Namespace/$Service нет Ready endpoints за $TimeoutSeconds секунд."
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
$profiles = minikube profile list -o json | ConvertFrom-Json
Assert-NativeCommandSuccess "Получение списка профилей Minikube"
$targetProfile = $profiles.valid |
    Where-Object { $_.Name -eq $MINIKUBE_PROFILE } |
    Select-Object -First 1
if ($targetProfile -and $targetProfile.Status -eq "Running") {
    Write-Host "Профиль $MINIKUBE_PROFILE уже запущен — перезапуск пропущен"
    kubectl config use-context $MINIKUBE_PROFILE
    Assert-NativeCommandSuccess "Выбор kubectl-контекста Minikube"
} else {
    minikube start -p $MINIKUBE_PROFILE --driver=docker --cpus=2 --memory=2800mb
    Assert-NativeCommandSuccess "Запуск Minikube"
}

# ---------------------------------------------------------------
Step "3/9" "Включение аддонов (metrics-server, ingress)"
minikube addons enable metrics-server -p $MINIKUBE_PROFILE
Assert-NativeCommandSuccess "Включение metrics-server"
minikube addons enable ingress -p $MINIKUBE_PROFILE
Assert-NativeCommandSuccess "Включение ingress"

# Ждём, пока metrics-server и ingress-controller поднимутся
Write-Host "Жду готовности metrics-server..."
try {
    kubectl wait --for=condition=available deployment/metrics-server -n kube-system --timeout=3m
    Assert-NativeCommandSuccess "Ожидание metrics-server"
} catch {
    Show-MetricsApiDiagnostics
    throw
}
$metricsServerRestartSnapshot = Get-MetricsServerRestartSnapshot

Write-Host "Проверяю доступность Metrics API..."
$metricsApiAvailable = $false
$metricsApiError = ""
for ($attempt = 1; $attempt -le 6 -and -not $metricsApiAvailable; $attempt++) {
    try {
        $metricsApiResponse = kubectl get --raw=/apis/metrics.k8s.io/v1beta1/nodes --request-timeout=5s
        Assert-NativeCommandSuccess "Проверка Metrics API"
        if (-not $metricsApiResponse) {
            throw "Metrics API вернул пустой ответ."
        }
        $metricsApiAvailable = $true
    } catch {
        $metricsApiError = $_.Exception.Message
        if ($attempt -lt 6) {
            Start-Sleep -Seconds 5
        }
    }
}
if ($metricsApiAvailable) {
    Write-Host "Metrics API доступен."
} else {
    Write-Warning "Metrics API не стал доступен после 6 попыток: $metricsApiError"
    Show-MetricsApiDiagnostics
}

Write-Host "Жду готовности ingress-controller..."
kubectl wait --for=condition=available deployment/ingress-nginx-controller -n ingress-nginx --timeout=3m
Assert-NativeCommandSuccess "Ожидание ingress-controller"

# ---------------------------------------------------------------
Step "4/9" "Сборка и загрузка образа go-service:1.0"
docker build -t go-service:1.0 .
Assert-NativeCommandSuccess "Сборка Docker-образа go-service:1.0"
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
kubectl rollout restart deployment/go-service
Assert-NativeCommandSuccess "Перезапуск приложения с обновлённым образом"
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

Invoke-KubectlWithRetry `
    -Operation "Применение манифестов мониторинга" `
    -Arguments @("apply", "-f", "deploy/k8s/monitoring.yaml", "--request-timeout=30s")

# ждём Grafana по label, а не по жёсткому имени
kubectl wait --for=condition=available deployment -l app.kubernetes.io/name=grafana -n monitoring --timeout=5m
Assert-NativeCommandSuccess "Ожидание готовности Grafana"

# ---------------------------------------------------------------
Step "9/9" "Открытие окон и проверка сервисов"
try {
    Wait-ForServiceEndpoints "default" "go-service"
    Wait-ForServiceEndpoints "ingress-nginx" "ingress-nginx-controller"
    Wait-ForServiceEndpoints "monitoring" "monitoring-kube-prometheus-prometheus"
    Wait-ForServiceEndpoints "monitoring" "monitoring-grafana"
} catch {
    Show-ClusterDiagnostics
    throw
}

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
try {
    Wait-ForHttpEndpoint "http://127.0.0.1:18081/healthz" 60 "highload.local"
} catch {
    Show-ClusterDiagnostics
    throw
}

Write-Host ""
Write-Host "Проверка Grafana и Prometheus..."
try {
    Wait-ForHttpEndpoint "http://127.0.0.1:3000/api/health"
    Wait-ForHttpEndpoint "http://127.0.0.1:9090/-/ready"
} catch {
    Show-ClusterDiagnostics
    throw
}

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
Write-Host "Проверка метрик узла и Pod'ов..."
$nodeMetrics = $null
$allPodMetrics = $null
$podMetrics = $null
$metricsError = ""
for ($attempt = 0; $attempt -lt 12 -and (-not $nodeMetrics -or -not $allPodMetrics -or -not $podMetrics); $attempt++) {
    try {
        if (-not $nodeMetrics) {
            $nodeMetrics = kubectl top nodes --no-headers
            Assert-NativeCommandSuccess "Получение метрик узлов"
        }
        if (-not $allPodMetrics) {
            $allPodMetrics = kubectl top pods -n default --no-headers
            Assert-NativeCommandSuccess "Получение метрик Pod'ов namespace default"
        }
        if (-not $podMetrics) {
            $podMetrics = kubectl top pods -n default -l app=go-service --no-headers
            Assert-NativeCommandSuccess "Получение метрик Pod приложения"
        }
    } catch {
        $metricsError = $_.Exception.Message
        if ($attempt -lt 11) {
            Start-Sleep -Seconds 5
        }
    }
}
if ($nodeMetrics) {
    Write-Host "kubectl top nodes:"
    $nodeMetrics | ForEach-Object { Write-Host $_ }
} else {
    Write-Warning "Metrics API не вернул метрики узла: $metricsError"
}
if ($allPodMetrics) {
    Write-Host "kubectl top pods -n default:"
    $allPodMetrics | ForEach-Object { Write-Host $_ }
} else {
    Write-Warning "Metrics API не вернул метрики Pod'ов namespace default: $metricsError"
}
if ($podMetrics) {
    Write-Host "Метрики Pod'ов go-service:"
    $podMetrics | ForEach-Object { Write-Host $_ }
} else {
    Write-Warning "Metrics API не вернул метрики Pod'ов go-service: $metricsError"
}
if (-not $nodeMetrics -or -not $allPodMetrics -or -not $podMetrics) {
    Show-ClusterDiagnostics
}

kubectl get hpa go-service
Assert-NativeCommandSuccess "Вывод состояния HPA"
$hpa = (kubectl get hpa go-service -o json | ConvertFrom-Json)
Assert-NativeCommandSuccess "Получение состояния HPA"
$cpuMetric = @($hpa.status.currentMetrics | Where-Object { $_.type -eq "Resource" -and $_.resource.name -eq "cpu" })
if ($cpuMetric.Count -eq 0 -or $null -eq $cpuMetric[0].resource.current.averageUtilization) {
    Write-Warning "HPA пока показывает CPU <unknown>; проверь metrics-server и kubectl top pods."
} else {
    Write-Host "HPA CPU: $($cpuMetric[0].resource.current.averageUtilization)%"
}

$currentMetricsServerRestartSnapshot = Get-MetricsServerRestartSnapshot
foreach ($podUid in $currentMetricsServerRestartSnapshot.Keys) {
    $currentPod = $currentMetricsServerRestartSnapshot[$podUid]
    Write-Host "metrics-server $($currentPod.Name): restart count $($currentPod.RestartCount)"
    if ($metricsServerRestartSnapshot.ContainsKey($podUid)) {
        $previousRestartCount = $metricsServerRestartSnapshot[$podUid].RestartCount
        if ($currentPod.RestartCount -gt $previousRestartCount) {
            Write-Warning "metrics-server перезапускался во время деплоя: $previousRestartCount -> $($currentPod.RestartCount)."
        } else {
            Write-Host "Новых перезапусков metrics-server во время деплоя нет."
        }
    } else {
        Write-Warning "Pod metrics-server был пересоздан во время деплоя; restart count сброшен для нового Pod."
    }
}

if ($RunLoadTest) {
    $locustPath = Join-Path $ROOT ".venv-loadtest\Scripts\locust.exe"
    if (-not (Test-Path $locustPath)) {
        throw "Locust не найден: $locustPath. Создай окружение по README или запусти без -RunLoadTest."
    }
    $quotedLocustPath = "'" + $locustPath.Replace("'", "''") + "'"
    $locustReportBase = Join-Path $script:LogDirectory "locust-$($script:RunTimestamp)"
    $locustHtmlReport = "$locustReportBase.html"
    $quotedLocustReportBase = "'" + $locustReportBase.Replace("'", "''") + "'"
    $quotedLocustHtmlReport = "'" + $locustHtmlReport.Replace("'", "''") + "'"
    $locustCommand = "& $quotedLocustPath -f 'loadtest\locustfile.py' --host http://127.0.0.1:18081 --users 200 --spawn-rate 40 --run-time 5m --headless --csv $quotedLocustReportBase --csv-full-history --html $quotedLocustHtmlReport"
    Open-TerminalWindow "Locust 5-minute load test" $locustCommand
    Write-Host "Locust HTML and CSV reports will be saved under logs/locust-$($script:RunTimestamp).*"

    Write-Host "Собираю состояние HPA и метрики Pod'ов во время пятиминутного теста..."
    for ($sample = 1; $sample -le 21; $sample++) {
        Write-Host ""
        Write-Host "Снимок нагрузки $sample/21 — $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
        Invoke-KubectlDiagnostic -Title "HPA go-service" -Arguments @(
            "get", "hpa", "go-service", "-o", "wide", "--request-timeout=10s"
        )
        Invoke-KubectlDiagnostic -Title "go-service Pod metrics" -Arguments @(
            "top", "pods", "-n", "default", "-l", "app=go-service", "--request-timeout=10s"
        )
        if ($sample -lt 21) {
            Start-Sleep -Seconds 15
        }
    }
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
Write-Host "Полный лог запуска: $script:TranscriptPath"
Stop-Transcript | Out-Null
$script:TranscriptStarted = $false