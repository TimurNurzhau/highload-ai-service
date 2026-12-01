# scripts/deploy-k8s.ps1
# Полное развёртывание highload-ai-service в Minikube с нуля.
# Использование:
#   .\scripts\deploy-k8s.ps1            # обычный запуск (сохраняет существующий кластер)
#   .\scripts\deploy-k8s.ps1 -Reset     # пересоздать только профиль highload-ai-service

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
    Write-Host ""
    Write-Host "--- Minikube profile status ---"
    try {
        $minikubeStatus = minikube status -p $MINIKUBE_PROFILE 2>&1
        $minikubeExitCode = $LASTEXITCODE
        if ($minikubeStatus) {
            $minikubeStatus | ForEach-Object { Write-Host $_ }
        }
        if ($minikubeExitCode -ne 0) {
            Write-Warning "Получение состояния Minikube завершилось с кодом $minikubeExitCode."
        }
    } catch {
        Write-Warning "Получение состояния Minikube завершилось с ошибкой: $($_.Exception.Message)"
    }
    Invoke-KubectlDiagnostic -Title "Kubernetes API readiness" -Arguments @(
        "get", "--raw=/readyz?verbose", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Nodes" -Arguments @(
        "get", "nodes", "-o", "wide", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Application and Redis resources" -Arguments @(
        "get", "pods,svc,deploy,statefulset,hpa,ingress", "-n", "default", "-o", "wide", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Application logs" -Arguments @(
        "logs", "deployment/go-service", "--all-containers=true", "--tail=80", "--request-timeout=10s"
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

function Wait-ForKubernetesApi {
    param([int]$TimeoutSeconds = 90)

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastError = "API server не вернул готовность."
    while ((Get-Date) -lt $deadline) {
        try {
            $response = kubectl get --raw=/readyz --request-timeout=5s 2>&1
            $exitCode = $LASTEXITCODE
            if ($exitCode -eq 0 -and (($response -join "`n") -match "(?m)^ok\s*$")) {
                Write-Host "Kubernetes API ready."
                return
            }
            $lastError = ($response | ForEach-Object { "$_" }) -join " "
            if (-not $lastError) {
                $lastError = "kubectl завершился с кодом $exitCode."
            }
        } catch {
            $lastError = $_.Exception.Message
        }
        Start-Sleep -Seconds 5
    }

    Show-ClusterDiagnostics
    throw "Kubernetes API не стал готов за $TimeoutSeconds секунд: $lastError"
}

function Invoke-HelmWithRetry {
    param(
        [string]$Operation,
        [string[]]$Arguments,
        [int]$Attempts = 3
    )

    $lastError = ""
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try {
            $output = & helm @Arguments 2>&1
            $exitCode = $LASTEXITCODE
            if ($exitCode -eq 0) {
                return ,$output
            }
            $lastError = ($output | ForEach-Object { "$_" }) -join " "
            if (-not $lastError) {
                $lastError = "helm завершился с кодом $exitCode."
            }
        } catch {
            $lastError = $_.Exception.Message
        }

        if ($attempt -lt $Attempts) {
            Write-Warning "${Operation}: попытка $attempt/$Attempts не удалась: $lastError. Повтор через 5 секунд."
            Wait-ForKubernetesApi -TimeoutSeconds 30
            Start-Sleep -Seconds 5
        }
    }

    Show-ClusterDiagnostics
    throw "$Operation не выполнена после $Attempts попыток: $lastError"
}

function Open-TerminalWindow($title, $command, [switch]$RunAsAdmin) {
    $escapedRoot = $ROOT.Replace("'", "''")
    $escapedTitle = $title.Replace("'", "''")
    $safeTitle = $title -replace '[^A-Za-z0-9_-]', '-'
    $windowLogPath = Join-Path $script:LogDirectory "$($script:RunTimestamp)-$safeTitle.log"
    $escapedWindowLogPath = $windowLogPath.Replace("'", "''")
    $windowCommand = "Set-Location -LiteralPath '$escapedRoot'; `$Host.UI.RawUI.WindowTitle = '$escapedTitle'; Write-Host 'Лог окна: $escapedWindowLogPath'; & { $command } 2>&1 | Tee-Object -FilePath '$escapedWindowLogPath' -Append"
    $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($windowCommand))
    if ($RunAsAdmin) {
        Start-Process -FilePath "powershell.exe" `
            -ArgumentList @("-NoProfile", "-NoExit", "-EncodedCommand", $encodedCommand) `
            -Verb RunAs | Out-Null
    } else {
        Start-Process -FilePath "powershell.exe" `
            -ArgumentList @("-NoProfile", "-NoExit", "-EncodedCommand", $encodedCommand) | Out-Null
    }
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
    try {
        Wait-ForTcpPort $localPort 60
    } catch {
        Show-ClusterDiagnostics
        throw
    }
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

function Wait-ForIngressAddress {
    param([int]$TimeoutSeconds = 120)

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastError = "Ingress status does not contain an IP or hostname."
    while ((Get-Date) -lt $deadline) {
        try {
            $ingress = kubectl get ingress go-service -o json --request-timeout=10s | ConvertFrom-Json
            Assert-NativeCommandSuccess "Получение статуса Ingress"
            $addressRecord = @(
                $ingress.status.loadBalancer.ingress |
                    Where-Object { $_.ip -or $_.hostname } |
                    Select-Object -First 1
            )
            if ($addressRecord.Count -gt 0) {
                if ($addressRecord[0].ip) {
                    return [string]$addressRecord[0].ip
                }
                return [string]$addressRecord[0].hostname
            }
        } catch {
            $lastError = $_.Exception.Message
        }
        Start-Sleep -Seconds 5
    }

    Show-ClusterDiagnostics
    throw "Ingress ADDRESS не появился за $TimeoutSeconds секунд: $lastError. Убедитесь, что Minikube tunnel работает с правами администратора."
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
    $profiles = minikube profile list -o json 2>$null | ConvertFrom-Json
    Assert-NativeCommandSuccess "Получение списка профилей Minikube"
    $targetProfile = $profiles.valid |
        Where-Object { $_.Name -eq $MINIKUBE_PROFILE } |
        Select-Object -First 1
    if ($targetProfile) {
        Write-Host "Удаляю только профиль проекта: $MINIKUBE_PROFILE"
        minikube delete -p $MINIKUBE_PROFILE
        Assert-NativeCommandSuccess "Удаление профиля Minikube $MINIKUBE_PROFILE"
    } else {
        Write-Host "Профиль $MINIKUBE_PROFILE не найден — удалять нечего"
    }
} else {
    Write-Host "Пропущено (запусти с -Reset, чтобы пересоздать профиль проекта)"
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
Wait-ForKubernetesApi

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
try {
    kubectl wait --for=condition=available deployment/ingress-nginx-controller -n ingress-nginx --timeout=3m
    Assert-NativeCommandSuccess "Ожидание ingress-controller"
} catch {
    Show-ClusterDiagnostics
    throw
}

# ---------------------------------------------------------------
Step "4/9" "Сборка и загрузка образа go-service:1.0"
docker build -t go-service:1.0 .
Assert-NativeCommandSuccess "Сборка Docker-образа go-service:1.0"
$imageSizeOutput = docker image inspect go-service:1.0 --format '{{.Size}}'
Assert-NativeCommandSuccess "Получение размера Docker-образа"
$imageSizeBytes = [int64]::Parse(
    ([string]$imageSizeOutput).Trim(),
    [System.Globalization.CultureInfo]::InvariantCulture
)
$imageSizeMiB = $imageSizeBytes / 1MB
Write-Host ("Docker image size: {0:N1} MiB ({1} bytes)" -f $imageSizeMiB, $imageSizeBytes)
if ($imageSizeBytes -ge (300 * 1MB)) {
    throw "Docker-образ имеет размер $imageSizeMiB MiB; требуется меньше 300 MiB."
}
minikube image load go-service:1.0 -p $MINIKUBE_PROFILE
Assert-NativeCommandSuccess "Загрузка образа go-service:1.0 в Minikube"
Wait-ForKubernetesApi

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
$redisStatusOutput = Invoke-HelmWithRetry `
    -Operation "Проверка Helm-релиза redis" `
    -Arguments @("list", "--filter", "^redis$", "--short")
$redisStatus = ($redisStatusOutput -join "`n").Trim()
if ($redisStatus -match "(?i)^No releases found\.?$") {
    $redisStatus = ""
}
if ($redisStatus) {
    $redisReleaseOutput = Invoke-HelmWithRetry `
        -Operation "Получение статуса Helm-релиза redis" `
        -Arguments @("status", "redis", "-o", "json")
    $st = (($redisReleaseOutput -join "`n") | ConvertFrom-Json).info.status
    Write-Host "Текущий статус redis: $st"
    if ($st -eq "failed" -or $st -eq "pending-install") {
        Write-Host "Удаляю failed-релиз redis..."
        try {
            helm uninstall redis
            Assert-NativeCommandSuccess "Удаление Helm-релиза redis"
        } catch {
            Show-ClusterDiagnostics
            throw
        }
    }
}
Wait-ForKubernetesApi
try {
    helm upgrade --install redis bitnami/redis -f deploy/helm/redis-values.yaml --wait --timeout 10m
    Assert-NativeCommandSuccess "Установка Helm-релиза redis"
} catch {
    Show-ClusterDiagnostics
    throw
}
try {
    kubectl rollout status statefulset/redis-master -n default --timeout=5m
    Assert-NativeCommandSuccess "Ожидание Redis StatefulSet"
    Wait-ForServiceEndpoints "default" "redis-master"

    $redisPing = kubectl exec redis-master-0 -- redis-cli ping
    Assert-NativeCommandSuccess "Проверка Redis PING"
    if (($redisPing | Out-String).Trim() -ne "PONG") {
        throw "Redis вернул неожиданный ответ на PING: $($redisPing -join ' ')"
    }

    $redisMaxMemory = kubectl exec redis-master-0 -- redis-cli CONFIG GET maxmemory
    Assert-NativeCommandSuccess "Проверка Redis maxmemory"
    $redisMaxMemoryValues = @($redisMaxMemory | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    if ($redisMaxMemoryValues.Count -lt 2 -or $redisMaxMemoryValues[-1] -ne "134217728") {
        throw "Redis maxmemory ожидался 134217728 bytes (128 MiB), получено: $($redisMaxMemoryValues -join ' ')."
    }

    $redisEvictionPolicy = kubectl exec redis-master-0 -- redis-cli CONFIG GET maxmemory-policy
    Assert-NativeCommandSuccess "Проверка Redis maxmemory-policy"
    $redisPolicyValues = @($redisEvictionPolicy | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    if ($redisPolicyValues.Count -lt 2 -or $redisPolicyValues[-1] -ne "allkeys-lru") {
        throw "Redis maxmemory-policy ожидался allkeys-lru, получено: $($redisPolicyValues -join ' ')."
    }

    Write-Host "Redis проверен: PING=PONG, maxmemory=128 MiB, maxmemory-policy=allkeys-lru." -ForegroundColor Green
} catch {
    Invoke-KubectlDiagnostic -Title "Redis Pods, Service and endpoints" -Arguments @(
        "get", "pods,svc,endpoints", "-n", "default", "-l", "app.kubernetes.io/instance=redis", "-o", "wide", "--request-timeout=10s"
    )
    Invoke-KubectlDiagnostic -Title "Redis Pod logs" -Arguments @(
        "logs", "statefulset/redis-master", "-n", "default", "--all-containers=true", "--tail=80", "--request-timeout=10s"
    )
    Show-ClusterDiagnostics
    throw
}

# ---------------------------------------------------------------
Step "7/9" "Применение манифестов приложения (Deployment, HPA, Ingress)"
kubectl apply -f deploy/k8s/go-service.yaml -f deploy/k8s/hpa.yaml -f deploy/k8s/ingress.yaml
Assert-NativeCommandSuccess "Применение манифестов приложения"
kubectl rollout restart deployment/go-service
Assert-NativeCommandSuccess "Перезапуск приложения с обновлённым образом"
try {
    kubectl rollout status deployment/go-service --timeout=5m
    Assert-NativeCommandSuccess "Ожидание rollout приложения"
} catch {
    Show-ClusterDiagnostics
    throw
}

# ---------------------------------------------------------------
Step "8/9" "Мониторинг (kube-prometheus-stack)"
$monStatusOutput = Invoke-HelmWithRetry `
    -Operation "Проверка Helm-релиза monitoring" `
    -Arguments @("list", "--namespace", "monitoring", "--filter", "^monitoring$", "--short")
$monStatus = ($monStatusOutput -join "`n").Trim()
if ($monStatus -match "(?i)^No releases found\.?$") {
    $monStatus = ""
}
if ($monStatus) {
    $monitoringReleaseOutput = Invoke-HelmWithRetry `
        -Operation "Получение статуса Helm-релиза monitoring" `
        -Arguments @("status", "monitoring", "--namespace", "monitoring", "-o", "json")
    $st = (($monitoringReleaseOutput -join "`n") | ConvertFrom-Json).info.status
    Write-Host "Текущий статус monitoring: $st"
    if ($st -in @("failed", "pending-install", "pending-upgrade", "pending-rollback", "uninstalling")) {
        Write-Host "Удаляю незавершённый Helm-релиз monitoring..."
        try {
            helm uninstall monitoring -n monitoring --no-hooks --timeout 15m
            Assert-NativeCommandSuccess "Удаление Helm-релиза monitoring"
        } catch {
            Show-ClusterDiagnostics
            throw
        }
    }
}
Wait-ForKubernetesApi
try {
    helm upgrade --install monitoring prometheus-community/kube-prometheus-stack `
      --namespace monitoring --create-namespace `
      -f deploy/helm/kube-prometheus-stack-values.yaml `
      --wait --timeout 15m
    Assert-NativeCommandSuccess "Установка Helm-релиза monitoring"
} catch {
    Show-ClusterDiagnostics
    throw
}

try {
    Invoke-KubectlWithRetry `
        -Operation "Применение манифестов мониторинга" `
        -Arguments @("apply", "-f", "deploy/k8s/monitoring.yaml", "--request-timeout=30s")
} catch {
    Show-ClusterDiagnostics
    throw
}

# ждём Grafana по label, а не по жёсткому имени
try {
    kubectl wait --for=condition=available deployment -l app.kubernetes.io/name=grafana -n monitoring --timeout=5m
    Assert-NativeCommandSuccess "Ожидание готовности Grafana"
} catch {
    Show-ClusterDiagnostics
    throw
}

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
    Open-TerminalWindow "Minikube tunnel" "minikube tunnel -p $MINIKUBE_PROFILE" -RunAsAdmin
}
$ingressAddress = Wait-ForIngressAddress

Start-PortForwardWindow "API port-forward" "kubectl port-forward svc/go-service 18080:8080" 18080
Start-PortForwardWindow "Ingress port-forward" "kubectl port-forward -n ingress-nginx svc/ingress-nginx-controller 18081:80" 18081
Start-PortForwardWindow "Prometheus port-forward" "kubectl port-forward -n monitoring svc/monitoring-kube-prometheus-prometheus 9090:9090" 9090
Start-PortForwardWindow "Grafana port-forward" "kubectl port-forward -n monitoring svc/monitoring-grafana 3000:80" 3000

Write-Host ""
Write-Host "Проверка API liveness/readiness..."
try {
    Wait-ForHttpEndpoint "http://127.0.0.1:18080/healthz"
    Wait-ForHttpEndpoint "http://127.0.0.1:18080/readyz"
} catch {
    Show-ClusterDiagnostics
    throw
}

Write-Host ""
Write-Host "Функциональная проверка аналитики..."
try {
    & (Join-Path $PSScriptRoot "validate.ps1") -BaseUrl "http://127.0.0.1:18080" -NoTranscript
} catch {
    Show-ClusterDiagnostics
    throw
}

Write-Host ""
Write-Host "Проверка маршрута Ingress..."
try {
    Wait-ForHttpEndpoint "http://127.0.0.1:18081/healthz" 60 "highload.local"
    Write-Host "Ingress status address: $ingressAddress"
    Wait-ForHttpEndpoint "http://$ingressAddress/healthz" 60 "highload.local"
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

Write-Host ""
Write-Host "Проверка Grafana dashboard..."
$basicAuth = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("admin:admin"))
$grafanaHeaders = @{ Authorization = "Basic $basicAuth" }
try {
    $grafanaDatasources = Invoke-RestMethod `
        -Uri "http://127.0.0.1:3000/api/datasources" `
        -Headers $grafanaHeaders `
        -TimeoutSec 10
    $prometheusDatasource = @(
        $grafanaDatasources |
            Where-Object { $_.type -eq "prometheus" -and $_.uid -eq "prometheus" } |
            Select-Object -First 1
    )
    if ($prometheusDatasource.Count -eq 0) {
        $availableDatasourceUids = @(
            $grafanaDatasources |
                Where-Object { $_.type -eq "prometheus" } |
                ForEach-Object { $_.uid }
        ) -join ", "
        throw "Grafana dashboard expects Prometheus datasource UID 'prometheus'; available UIDs: $availableDatasourceUids."
    }
    Write-Host "Grafana Prometheus datasource UID: $($prometheusDatasource[0].uid)"
} catch {
    Show-ClusterDiagnostics
    throw
}

$dashboardDeadline = (Get-Date).AddSeconds(90)
$dashboardResponse = $null
$dashboardError = ""
while ((Get-Date) -lt $dashboardDeadline -and -not $dashboardResponse) {
    try {
        $candidate = Invoke-RestMethod `
            -Uri "http://127.0.0.1:3000/api/dashboards/uid/highload-ai-service" `
            -Headers $grafanaHeaders `
            -TimeoutSec 10
        if ($candidate.dashboard.uid -eq "highload-ai-service") {
            $dashboardResponse = $candidate
        }
    } catch {
        $dashboardError = $_.Exception.Message
    }
    if (-not $dashboardResponse) {
        Start-Sleep -Seconds 5
    }
}
if (-not $dashboardResponse) {
    Show-ClusterDiagnostics
    throw "Grafana dashboard highload-ai-service не появился за 90 секунд: $dashboardError"
}
$dashboardPanelCount = @($dashboardResponse.dashboard.panels).Count
if ($dashboardPanelCount -lt 3) {
    Show-ClusterDiagnostics
    throw "Grafana dashboard содержит только $dashboardPanelCount панелей; требуется минимум 3."
}
Write-Host "Grafana dashboard highload-ai-service: $dashboardPanelCount panels"

$targetDeadline = (Get-Date).AddSeconds(90)
$goServiceTargets = @()
$targetError = ""
while ((Get-Date) -lt $targetDeadline) {
    try {
        $targetResponse = Invoke-RestMethod -Uri "http://127.0.0.1:9090/api/v1/targets?state=active" -TimeoutSec 10
        $goServiceTargets = @($targetResponse.data.activeTargets | Where-Object { $_.labels.job -like "*go-service*" })
        $unhealthyTargets = @($goServiceTargets | Where-Object { $_.health -ne "up" })
        if ($goServiceTargets.Count -gt 0 -and $unhealthyTargets.Count -eq 0) {
            break
        }
    } catch {
        $targetError = $_.Exception.Message
    }
    Start-Sleep -Seconds 5
}
if ($goServiceTargets.Count -eq 0) {
    Show-ClusterDiagnostics
    throw "Prometheus не обнаружил target go-service за 90 секунд. Последняя ошибка: $targetError"
}
if ($unhealthyTargets.Count -gt 0) {
    Show-ClusterDiagnostics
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
if (-not $podMetrics) {
    throw "Metrics API не вернул метрики Pod'ов go-service; HPA нельзя считать проверенным."
}

kubectl get hpa go-service
Assert-NativeCommandSuccess "Вывод состояния HPA"
$hpaCpuUtilization = $null
$hpaMetricError = "CPU metric is not available yet."
for ($attempt = 1; $attempt -le 12 -and $null -eq $hpaCpuUtilization; $attempt++) {
    try {
        $hpa = kubectl get hpa go-service -o json --request-timeout=10s | ConvertFrom-Json
        Assert-NativeCommandSuccess "Получение состояния HPA"
        $cpuMetric = @($hpa.status.currentMetrics | Where-Object {
            $_.type -eq "Resource" -and $_.resource.name -eq "cpu"
        })
        if ($cpuMetric.Count -gt 0 -and $null -ne $cpuMetric[0].resource.current.averageUtilization) {
            $hpaCpuUtilization = $cpuMetric[0].resource.current.averageUtilization
            break
        }
    } catch {
        $hpaMetricError = $_.Exception.Message
    }
    if ($attempt -lt 12) {
        Start-Sleep -Seconds 5
    }
}
if ($null -eq $hpaCpuUtilization) {
    Show-ClusterDiagnostics
    throw "HPA не получил CPU-метрику за 60 секунд: $hpaMetricError"
}
$cpuTarget = @($hpa.spec.metrics | Where-Object {
    $_.type -eq "Resource" -and $_.resource.name -eq "cpu"
})
$hpaCpuTarget = $null
if ($cpuTarget.Count -gt 0) {
    $hpaCpuTarget = $cpuTarget[0].resource.target.averageUtilization
}
if ([int]$hpa.spec.minReplicas -ne 2 -or
    [int]$hpa.spec.maxReplicas -ne 5 -or
    $cpuTarget.Count -eq 0 -or
    [int]$hpaCpuTarget -ne 70) {
    Show-ClusterDiagnostics
    throw "HPA configuration mismatch: expected min=2, max=5, CPU target=70%."
}
Write-Host "HPA CPU: $hpaCpuUtilization%"
Write-Host "HPA configuration verified: min=2, max=5, CPU target=70%." -ForegroundColor Green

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
    $locustFile = Join-Path $ROOT "loadtest\locustfile.py"
    $locustReportBase = Join-Path $script:LogDirectory "locust-$($script:RunTimestamp)"
    $locustHtmlReport = "$locustReportBase.html"
    $locustStdout = "$locustReportBase.stdout.log"
    $locustStderr = "$locustReportBase.stderr.log"
    $locustArguments = '-f "{0}" --host http://127.0.0.1:18081 --users 200 --spawn-rate 40 --run-time 5m --headless --csv "{1}" --csv-full-history --html "{2}"' -f `
        $locustFile, $locustReportBase, $locustHtmlReport
    Write-Host "Locust HTML and CSV reports will be saved under logs/locust-$($script:RunTimestamp).*"

    $locustProcess = Start-Process -FilePath $locustPath `
        -ArgumentList $locustArguments `
        -WorkingDirectory $ROOT `
        -RedirectStandardOutput $locustStdout `
        -RedirectStandardError $locustStderr `
        -NoNewWindow `
        -PassThru
    $loadTestStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $loadTestDeadline = (Get-Date).AddMinutes(7)
    $sample = 0
    $maxReadyReplicasObserved = 0
    Write-Host "Собираю состояние HPA и метрики Pod'ов каждые 15 секунд до завершения Locust..."
    while ($true) {
        $locustProcess.Refresh()
        if ($locustProcess.HasExited) {
            break
        }
        if ((Get-Date) -ge $loadTestDeadline) {
            Stop-Process -Id $locustProcess.Id
            $loadTestStopwatch.Stop()
            throw "Locust не завершился за 7 минут; проверьте $locustStderr."
        }

        $sample++
        Write-Host ""
        Write-Host "Снимок нагрузки $sample — $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
        Invoke-KubectlDiagnostic -Title "HPA go-service" -Arguments @(
            "get", "hpa", "go-service", "-o", "wide", "--request-timeout=10s"
        )
        Invoke-KubectlDiagnostic -Title "go-service Pod metrics" -Arguments @(
            "top", "pods", "-n", "default", "-l", "app=go-service", "--request-timeout=10s"
        )
        try {
            $hpaSnapshot = kubectl get hpa go-service -o json --request-timeout=10s | ConvertFrom-Json
            Assert-NativeCommandSuccess "Получение HPA snapshot"
            $currentReplicas = [int]$hpaSnapshot.status.currentReplicas
            $desiredReplicas = [int]$hpaSnapshot.status.desiredReplicas
            $deploymentSnapshot = kubectl get deployment go-service -o json --request-timeout=10s | ConvertFrom-Json
            Assert-NativeCommandSuccess "Получение deployment snapshot"
            $readyReplicas = [int]$deploymentSnapshot.status.readyReplicas
            $maxReadyReplicasObserved = [Math]::Max($maxReadyReplicasObserved, $readyReplicas)
            Write-Host "Observed replicas: HPA current=$currentReplicas desired=$desiredReplicas; ready=$readyReplicas"
        } catch {
            Write-Warning "Не удалось прочитать HPA/deployment snapshot: $($_.Exception.Message)"
        }
        $locustProcess.Refresh()
        if (-not $locustProcess.HasExited) {
            Start-Sleep -Seconds 15
        }
    }

    $locustProcess.Refresh()
    $loadTestStopwatch.Stop()
    $locustExitCode = $locustProcess.ExitCode
    try {
        $finalDeployment = kubectl get deployment go-service -o json --request-timeout=10s | ConvertFrom-Json
        Assert-NativeCommandSuccess "Получение финального Deployment snapshot"
        $finalReadyReplicas = [int]$finalDeployment.status.readyReplicas
        $maxReadyReplicasObserved = [Math]::Max($maxReadyReplicasObserved, $finalReadyReplicas)
        Write-Host "Final go-service ready replicas: $finalReadyReplicas"
    } catch {
        Write-Warning "Не удалось прочитать финальный Deployment snapshot: $($_.Exception.Message)"
    }

    $locustStats = "$($locustReportBase)_stats.csv"
    if (-not (Test-Path $locustHtmlReport) -or -not (Test-Path $locustStats)) {
        throw "Locust не создал ожидаемые HTML/CSV-отчёты. Логи: $locustStdout и $locustStderr."
    }

    $statsRows = @(Import-Csv -LiteralPath $locustStats)
    $aggregate = $statsRows |
        Where-Object { $_.Type -eq "Aggregated" -or $_.Name -eq "Aggregated" } |
        Select-Object -First 1
    if (-not $aggregate) {
        throw "В отчёте Locust не найдена агрегированная строка: $locustStats."
    }

    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    $requestCount = [int]::Parse($aggregate.'Request Count', $culture)
    $failureCount = [int]::Parse($aggregate.'Failure Count', $culture)
    $requestsPerSecond = [double]::Parse($aggregate.'Requests/s', $culture)
    $averageLatencyMs = [double]::Parse($aggregate.'Average Response Time', $culture)
    $p95LatencyMs = [double]::Parse($aggregate.'95%', $culture)
    Write-Host ""
    Write-Host ("Locust result: requests={0}, failures={1}, average RPS={2:N1}, avg latency={3:N1} ms, p95={4:N1} ms" -f `
        $requestCount, $failureCount, $requestsPerSecond, $averageLatencyMs, $p95LatencyMs)
    Write-Host ("Locust duration: {0:N1} minutes" -f $loadTestStopwatch.Elapsed.TotalMinutes)
    Write-Host "Maximum observed ready go-service replicas: $maxReadyReplicasObserved"
    Write-Host "Locust reports: $locustHtmlReport and $locustStats"
    Write-Host "Locust logs: $locustStdout and $locustStderr"

    $loadTestFailures = @()
    if ($locustExitCode -ne 0) {
        $loadTestFailures += "Locust завершился с кодом $locustExitCode"
    }
    if ($loadTestStopwatch.Elapsed.TotalSeconds -lt 300) {
        $loadTestFailures += "Locust выполнялся меньше 5 минут"
    }
    if ($requestsPerSecond -lt 1000) {
        $loadTestFailures += "средний RPS ниже 1000"
    }
    if ($p95LatencyMs -ge 50) {
        $loadTestFailures += "p95 latency не ниже 50 ms"
    }
    if ($failureCount -gt 0) {
        $loadTestFailures += "есть неуспешные запросы"
    }
    if ($maxReadyReplicasObserved -lt 4) {
        $loadTestFailures += "HPA не поднял число Ready реплик go-service до 4"
    }
    if ($loadTestFailures.Count -gt 0) {
        throw "Нагрузочные критерии не выполнены: $($loadTestFailures -join '; '). Отчёты сохранены в logs/."
    }
    Write-Host "Нагрузочные критерии выполнены: average RPS >= 1000, p95 < 50 ms, failures = 0, ready replicas >= 4." -ForegroundColor Green
}

Write-Host ""
Write-Host "--- Приложение и Redis ---"
kubectl get pods,svc,deploy -n default -o wide
Assert-NativeCommandSuccess "Получение состояния приложения и Redis"
Write-Host ""
Write-Host "--- HPA ---"
kubectl get hpa go-service -o wide
Assert-NativeCommandSuccess "Получение состояния HPA"
Write-Host ""
Write-Host "--- Ingress ---"
kubectl get ingress -o wide
Assert-NativeCommandSuccess "Получение состояния Ingress"
Write-Host ""
Write-Host "--- Ingress controller ---"
Invoke-KubectlDiagnostic -Title "Ingress controller resources" -Arguments @(
    "get", "pods,svc", "-n", "ingress-nginx", "-o", "wide", "--request-timeout=10s"
)
Write-Host ""
Write-Host "--- Monitoring resources ---"
Invoke-KubectlDiagnostic -Title "Monitoring Pods and Services" -Arguments @(
    "get", "pods,svc", "-n", "monitoring", "-o", "wide", "--request-timeout=10s"
)
Invoke-KubectlDiagnostic -Title "ServiceMonitor and PrometheusRule" -Arguments @(
    "get", "servicemonitor,prometheusrule", "-n", "default", "--request-timeout=10s"
)
Write-Host ""
Write-Host "--- Current resource metrics ---"
Invoke-KubectlDiagnostic -Title "Node metrics" -Arguments @(
    "top", "nodes", "--request-timeout=10s"
)
Invoke-KubectlDiagnostic -Title "Application Pod metrics" -Arguments @(
    "top", "pods", "-n", "default", "-l", "app=go-service", "--request-timeout=10s"
)
Write-Host ""
Write-Host "--- Helm-релизы ---"
$helmReleases = Invoke-HelmWithRetry `
    -Operation "Получение списка Helm-релизов" `
    -Arguments @("list", "-A")
$helmReleases | ForEach-Object { Write-Host $_ }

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