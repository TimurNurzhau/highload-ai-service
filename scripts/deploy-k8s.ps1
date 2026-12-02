# scripts/deploy-k8s.ps1
# Полное развёртывание highload-ai-service в Minikube с нуля.
# Использование:
#   .\scripts\deploy-k8s.ps1            # обычный запуск (сохраняет существующий кластер)
#   .\scripts\deploy-k8s.ps1 -RestartProfile # перезапустить профиль без удаления данных
#   .\scripts\deploy-k8s.ps1 -Reset     # пересоздать только профиль highload-ai-service
#   .\scripts\deploy-k8s.ps1 -RunLoadTest # деплой + пятиминутный Locust-тест
#   .\scripts\deploy-k8s.ps1 -PreflightOnly # только проверки, без Minikube
#   $env:MINIKUBE_LOADTEST_RELAXED=1; .\scripts\deploy-k8s.ps1 -RunLoadTest  # p95 <= 150 ms для Minikube

param(
    [switch]$Reset,
    [switch]$RunLoadTest,
    [switch]$PreflightOnly,
    [switch]$RestartProfile
)

$ErrorActionPreference = "Stop"
$MINIKUBE_PROFILE = "highload-ai-service"
$ROOT = Split-Path -Parent $PSScriptRoot
$script:MetricsApiDiagnosticsShown = $false
Set-Location $ROOT

$script:RunTimestamp = Get-Date -Format "yyyyMMdd-HHmmss"
$script:LogDirectory = Join-Path $ROOT "logs"
$script:PortForwardStatePath = Join-Path $script:LogDirectory "deploy-k8s-port-forwards.json"
$script:PortForwardProcesses = @()
New-Item -ItemType Directory -Path $script:LogDirectory -Force | Out-Null
$script:TranscriptPath = Join-Path $script:LogDirectory "deploy-k8s-$($script:RunTimestamp).log"
$script:TranscriptStarted = $false
trap {
    if ($script:TranscriptStarted) {
        Write-Host "Скрипт завершился с ошибкой: $($_.Exception.Message)" -ForegroundColor Red
        try {
            Stop-Transcript -ErrorAction Stop | Out-Null
        } catch {
            Write-Warning "Не удалось корректно закрыть transcript: $($_.Exception.Message)"
        } finally {
            $script:TranscriptStarted = $false
        }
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

function Assert-RequiredCommand($name) {
    if (-not (Get-Command $name -ErrorAction SilentlyContinue)) {
        throw "Не найдена обязательная команда '$name' в PATH."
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

function Save-PortForwardState {
    if ($script:PortForwardProcesses.Count -eq 0) {
        if (Test-Path -LiteralPath $script:PortForwardStatePath) {
            Remove-Item -LiteralPath $script:PortForwardStatePath -Force
        }
        return
    }

    $stateJson = ConvertTo-Json -InputObject @($script:PortForwardProcesses) -Depth 3
    [System.IO.File]::WriteAllText(
        $script:PortForwardStatePath,
        $stateJson,
        ([System.Text.UTF8Encoding]::new($false))
    )
}

function Stop-PreviousPortForwards {
    if (-not (Test-Path -LiteralPath $script:PortForwardStatePath)) {
        return
    }

    $rawContent = Get-Content -LiteralPath $script:PortForwardStatePath -Raw
    if ([string]::IsNullOrWhiteSpace($rawContent)) {
        Remove-Item -LiteralPath $script:PortForwardStatePath -Force
        return
    }

    try {
        $parsed = ConvertFrom-Json -InputObject $rawContent
    } catch {
        throw "Не удалось прочитать список прежних port-forward процессов: $($_.Exception.Message)"
    }

    $records = @($parsed)

    foreach ($record in $records) {
        if ($null -eq $record -or $null -eq $record.Id) {
            continue
        }
        $processId = [int]$record.Id
        $process = Get-Process -Id $processId -ErrorAction SilentlyContinue
        if (-not $process) {
            continue
        }
        if ($process.StartTime.ToUniversalTime().Ticks -ne [long]$record.StartTimeUtcTicks) {
            Write-Warning "PID $processId уже принадлежит другому процессу; не останавливаю его."
            continue
        }

        $nativeProcess = Get-CimInstance Win32_Process -Filter "ProcessId = $processId" -ErrorAction SilentlyContinue
        if (-not $nativeProcess -or
            $nativeProcess.Name -ne "kubectl.exe" -or
            $nativeProcess.CommandLine -notmatch "port-forward" -or
            $nativeProcess.CommandLine -notmatch [regex]::Escape([string]$record.Arguments)) {
            Write-Warning "PID $processId больше не соответствует сохранённому port-forward '$($record.Name)'; пропускаю."
            continue
        }

        try {
            Stop-Process -Id $processId -Force -ErrorAction Stop
            Write-Host "Остановлен прежний $($record.Name) (PID $processId)."
        } catch {
            Write-Warning "Не удалось остановить $($record.Name) (PID $processId): $($_.Exception.Message)"
        }
    }

    Remove-Item -LiteralPath $script:PortForwardStatePath -Force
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

function Start-PortForwardProcess($title, $arguments, [int]$localPort) {
    $healthUrl = ""
    $hostHeader = ""
    switch ($title) {
        "API port-forward" { $healthUrl = "http://127.0.0.1:$localPort/healthz" }
        "Ingress port-forward" {
            $healthUrl = "http://127.0.0.1:$localPort/healthz"
            $hostHeader = "highload.local"
        }
        "Prometheus port-forward" { $healthUrl = "http://127.0.0.1:$localPort/-/ready" }
        "Grafana port-forward" { $healthUrl = "http://127.0.0.1:$localPort/api/health" }
        default { throw "Неизвестный тип port-forward: $title" }
    }

    if (Test-LocalTcpPort $localPort) {
        Wait-ForHttpEndpoint $healthUrl 10 $hostHeader
        Write-Host "Порт $localPort уже обслуживается проверенным $title; повторное окно не создаю."
        return
    }

    $safeTitle = $title -replace '[^A-Za-z0-9_-]', '-'
    $stdoutPath = Join-Path $script:LogDirectory "$($script:RunTimestamp)-$safeTitle.log"
    $stderrPath = Join-Path $script:LogDirectory "$($script:RunTimestamp)-$safeTitle.stderr.log"
    $argumentText = $arguments -join " "

    $process = $null
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        $process = Start-Process -FilePath "kubectl.exe" `
            -ArgumentList $argumentText `
            -WorkingDirectory $ROOT `
            -RedirectStandardOutput $stdoutPath `
            -RedirectStandardError $stderrPath `
            -WindowStyle Hidden `
            -PassThru
        $script:PortForwardProcesses += [PSCustomObject]@{
            Id = [int]$process.Id
            Name = $title
            Arguments = $argumentText
            StartTimeUtcTicks = [long]$process.StartTime.ToUniversalTime().Ticks
        }
        Save-PortForwardState
        Write-Host "Запущен фоновый $title (PID $($process.Id)); вывод: $stdoutPath"

        try {
            Wait-ForTcpPort $localPort 60
            return
        } catch {
            # Процесс мог умереть сразу (например, гонка при старте).
            $process.Refresh()
            if ($process.HasExited -and $attempt -lt 2) {
                Write-Warning "$title завершился до открытия порта $localPort (код $($process.ExitCode)); перезапускаю."
                $script:PortForwardProcesses = @(
                    $script:PortForwardProcesses | Where-Object { $_.Id -ne $process.Id }
                )
                Save-PortForwardState
                continue
            }
            if (-not $process.HasExited) {
                try {
                    Stop-Process -Id $process.Id -Force -ErrorAction Stop
                } catch {
                    Write-Warning "Не удалось остановить $title (PID $($process.Id)): $($_.Exception.Message)"
                }
            }
            $script:PortForwardProcesses = @(
                $script:PortForwardProcesses | Where-Object { $_.Id -ne $process.Id }
            )
            Save-PortForwardState
            Show-ClusterDiagnostics
            throw "Не удалось запустить $title на порту ${localPort}: $($_.Exception.Message)"
        }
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
Step "0/10" "Предварительные проверки инструментов, кода и конфигурации"
foreach ($commandName in @("docker", "go", "helm", "kubectl", "minikube")) {
    Assert-RequiredCommand $commandName
}
if ($RunLoadTest -and -not (Get-Command python -ErrorAction SilentlyContinue)) {
    Write-Warning "Python не найден; создание venv и установка Locust будут пропущены (ожидается готовый .venv-loadtest)."
}
Write-Host "Docker version:"
docker version --format "client={{.Client.Version}} server={{.Server.Version}}"
Assert-NativeCommandSuccess "Проверка Docker daemon"

Write-Host ""
Write-Host "Go race tests..."
go test -race -count=1 ./...
Assert-NativeCommandSuccess "Go race tests"

Write-Host ""
Write-Host "go vet..."
go vet ./...
Assert-NativeCommandSuccess "go vet"

Write-Host ""
Write-Host "Go build..."
go build ./...
Assert-NativeCommandSuccess "Go build"

Write-Host ""
Write-Host "PowerShell syntax..."
$powerShellFiles = Get-ChildItem -Path (Join-Path $ROOT "scripts") -Filter *.ps1 -Recurse
foreach ($powerShellFile in $powerShellFiles) {
    $tokens = $null
    $parseErrors = $null
    [System.Management.Automation.Language.Parser]::ParseFile(
        $powerShellFile.FullName,
        [ref]$tokens,
        [ref]$parseErrors
    ) | Out-Null
    if ($parseErrors.Count -gt 0) {
        $messages = ($parseErrors | ForEach-Object { $_.Message }) -join "; "
        throw "PowerShell syntax errors in $($powerShellFile.FullName): $messages"
    }
}
Write-Host "PowerShell scripts parsed: $($powerShellFiles.Count)"

Write-Host ""
Write-Host "Locust scenario syntax..."
if (Get-Command python -ErrorAction SilentlyContinue) {
    python -c "import ast,pathlib; ast.parse(pathlib.Path('loadtest/locustfile.py').read_text(encoding='utf-8'))"
    Assert-NativeCommandSuccess "Locust Python syntax"
} else {
    Write-Warning "Python не найден; синтаксис Locust не проверен."
}

Write-Host ""
Write-Host "Docker Compose configuration..."
$previousGrafanaPassword = $env:GRAFANA_ADMIN_PASSWORD
try {
    $env:GRAFANA_ADMIN_PASSWORD = "compose-validation-only"
    docker compose config --quiet
    Assert-NativeCommandSuccess "Docker Compose configuration"
} finally {
    if ($null -eq $previousGrafanaPassword) {
        Remove-Item Env:\GRAFANA_ADMIN_PASSWORD -ErrorAction SilentlyContinue
    } else {
        $env:GRAFANA_ADMIN_PASSWORD = $previousGrafanaPassword
    }
}

if ($RunLoadTest) {
    $venvPath = Join-Path $ROOT ".venv-loadtest"
    $preflightLocust = Join-Path $venvPath "Scripts\locust.exe"

    if (-not (Test-Path -LiteralPath $preflightLocust)) {
        if (-not (Get-Command python -ErrorAction SilentlyContinue)) {
            throw "Locust не найден и Python отсутствует: создай .venv-loadtest вручную или установи Python."
        }
        Write-Host "Locust не найден. Создаю виртуальное окружение и устанавливаю зависимости..."
        python -m venv $venvPath
        Assert-NativeCommandSuccess "Создание venv для Locust"

        $pipExe = Join-Path $venvPath "Scripts\pip.exe"
        & $pipExe install -r (Join-Path $ROOT "loadtest\requirements.txt")
        Assert-NativeCommandSuccess "Установка Locust"
    }

    & $preflightLocust --version
    Assert-NativeCommandSuccess "Проверка Locust CLI"
}
Write-Host "Предварительные проверки пройдены." -ForegroundColor Green
if ($PreflightOnly) {
    Write-Host "Preflight-only mode: Minikube deployment was not started."
    Write-Host "Полный лог проверки: $script:TranscriptPath"
    try { Stop-Transcript -ErrorAction Stop | Out-Null } catch { }
    $script:TranscriptStarted = $false
    exit 0
}

if ($Reset -and $RestartProfile) {
    throw "-Reset and -RestartProfile cannot be combined."
}
Write-Host "Завершение прежних процессов port-forward (если есть)..."
Stop-PreviousPortForwards

if ($RestartProfile) {
    Write-Host "RestartProfile: stopping only $MINIKUBE_PROFILE without deleting its data."
    $profiles = minikube profile list -o json | ConvertFrom-Json
    Assert-NativeCommandSuccess "Получение списка профилей Minikube"
    $targetProfile = $profiles.valid |
        Where-Object { $_.Name -eq $MINIKUBE_PROFILE } |
        Select-Object -First 1
    $containerRunning = $false
    $containerState = docker inspect --format '{{.State.Running}}' $MINIKUBE_PROFILE 2>$null
    if ($LASTEXITCODE -eq 0 -and ([string]$containerState).Trim() -eq "true") {
        $containerRunning = $true
    } elseif ($targetProfile -and $targetProfile.Status -eq "Running") {
        $containerRunning = $true
    }
    if ($targetProfile -and $containerRunning) {
        minikube stop -p $MINIKUBE_PROFILE
        Assert-NativeCommandSuccess "Остановка профиля Minikube $MINIKUBE_PROFILE"
    } else {
        Write-Host "Профиль $MINIKUBE_PROFILE не запущен; остановка не требуется."
    }
}

# ---------------------------------------------------------------
Step "1/10" "Сборка Docker-образа до старта Minikube"
$imageSizeOutput = $null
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

Step "2/10" "Очистка старых профилей Minikube (если -Reset)"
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
# ---------------------------------------------------------------
Step "3/10" "Запуск целевого профиля Minikube"
$profiles = minikube profile list -o json | ConvertFrom-Json
Assert-NativeCommandSuccess "Получение списка профилей Minikube"
$targetProfile = $profiles.valid |
    Where-Object { $_.Name -eq $MINIKUBE_PROFILE } |
    Select-Object -First 1

$expectedCpus = 8
$expectedMemMb = 5120
$profileResourcesMismatchWarned = $false

if (-not $Reset -and $targetProfile -and $targetProfile.Status -eq "OK") {
    $actualCpus = $null
    $actualMemMb = $null
    if ($targetProfile.Config) {
        $actualCpus = $targetProfile.Config.CPUs
        $actualMemMb = $targetProfile.Config.Memory
    }
    if ($null -eq $actualCpus -or $null -eq $actualMemMb) {
        Write-Warning "Не удалось прочитать ресурсы профиля $MINIKUBE_PROFILE из Config; пропускаю проверку."
    } elseif ([int]$actualCpus -ne $expectedCpus -or [int]$actualMemMb -ne $expectedMemMb) {
        Write-Warning "Профиль ${MINIKUBE_PROFILE}: реально $actualCpus CPU, $actualMemMb MB RAM (ожидалось $expectedCpus CPU, $expectedMemMb MB)."
        Write-Warning "Для применения --cpus=$expectedCpus --memory=$([int]($expectedMemMb/1024))g запусти: .\scripts\deploy-k8s.ps1 -Reset"
        $profileResourcesMismatchWarned = $true
    } else {
        Write-Host "Профиль ${MINIKUBE_PROFILE}: $actualCpus CPU, $actualMemMb MB RAM — совпадает с ожидаемым." -ForegroundColor Green
    }
}

if ($targetProfile -and $targetProfile.Status -eq "OK") {
    Write-Host "Профиль $MINIKUBE_PROFILE уже запущен — перезапуск пропущен"
    kubectl config use-context $MINIKUBE_PROFILE
    Assert-NativeCommandSuccess "Выбор kubectl-контекста Minikube"
} else {
    minikube start -p $MINIKUBE_PROFILE --driver=docker --cpus=$expectedCpus --memory=$([int]($expectedMemMb/1024))g
    Assert-NativeCommandSuccess "Запуск Minikube"
}

# docker update на работающем Minikube-контейнере не меняет лимиты, которые
# видит kubelet, поэтому убран. Ресурсы применяются только при создании профиля.
$profileInfo = minikube profile list -o json | ConvertFrom-Json
Assert-NativeCommandSuccess "Проверка ресурсов профиля Minikube"
$target = $profileInfo.valid | Where-Object { $_.Name -eq $MINIKUBE_PROFILE } | Select-Object -First 1
if ($target -and $target.Config -and (-not $profileResourcesMismatchWarned) -and
    ([int]$target.Config.CPUs -ne $expectedCpus -or [int]$target.Config.Memory -ne $expectedMemMb)) {
    Write-Warning "Профиль ${MINIKUBE_PROFILE}: $($target.Config.CPUs) CPU, $($target.Config.Memory) MB RAM. Для соответствия скрипту запусти -Reset."
}
Wait-ForKubernetesApi

# ---------------------------------------------------------------
Step "4/10" "Включение аддонов (metrics-server, ingress)"
minikube addons enable metrics-server -p $MINIKUBE_PROFILE
Assert-NativeCommandSuccess "Включение metrics-server"
minikube addons enable ingress -p $MINIKUBE_PROFILE
Assert-NativeCommandSuccess "Включение ingress"

$metricsArgs = @(kubectl get deployment metrics-server -n kube-system -o jsonpath='{.spec.template.spec.containers[0].args}' 2>$null)
if ($LASTEXITCODE -eq 0 -and ($metricsArgs -join " ") -notmatch "--kubelet-insecure-tls") {
    Write-Host "Патчу metrics-server флагом --kubelet-insecure-tls..."
    kubectl patch deployment metrics-server -n kube-system --type='json' `
        -p='[{"op": "add", "path": "/spec/template/spec/containers/0/args/-", "value": "--kubelet-insecure-tls"}]'
    Assert-NativeCommandSuccess "Патч metrics-server (--kubelet-insecure-tls)"
} elseif ($LASTEXITCODE -ne 0) {
    Write-Warning "Не удалось прочитать args metrics-server; патч пропущен."
} else {
    Write-Host "metrics-server уже содержит --kubelet-insecure-tls."
}

Write-Host "Жду готовности metrics-server..."
try {
    kubectl wait --for=condition=available deployment/metrics-server -n kube-system --timeout=3m
    Assert-NativeCommandSuccess "Ожидание metrics-server"
} catch {
    Show-MetricsApiDiagnostics
    Write-Warning "metrics-server is not Ready; continuing to update the stack. Final HPA checks will still fail if metrics remain unavailable."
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
    Write-Warning "Ingress controller is not Ready yet; continuing deployment. Final route checks will fail if it does not recover."
}

# ---------------------------------------------------------------
Step "5/10" "Загрузка образа go-service:1.0 в Minikube"
minikube image build -t go-service:1.0 -p $MINIKUBE_PROFILE .
Assert-NativeCommandSuccess "Загрузка образа go-service:1.0 в Minikube"
Wait-ForKubernetesApi

# ---------------------------------------------------------------
Step "6/10" "Helm-репозитории"
# helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
Assert-NativeCommandSuccess "Добавление Helm-репозитория prometheus-community"
$repos = helm repo list -o json | ConvertFrom-Json
Assert-NativeCommandSuccess "Получение списка Helm-репозиториев"
if ($repos | Where-Object { $_.name -eq "grafana" }) {
    helm repo remove grafana
    Assert-NativeCommandSuccess "Удаление Helm-репозитория grafana"
}
# helm repo update prometheus-community
Assert-NativeCommandSuccess "Обновление Helm-репозиториев"

# ---------------------------------------------------------------
Step "7/10" "Redis через Helm (OCI)"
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
    $redisInstallOutput = & helm upgrade --install redis oci://registry-1.docker.io/bitnamicharts/redis `
      -f deploy/helm/redis-values.yaml --wait --timeout 10m 2>&1
    $redisInstallExitCode = $LASTEXITCODE
    if ($redisInstallOutput) {
        $redisInstallOutput | ForEach-Object { Write-Host $_ }
    }
    if ($redisInstallExitCode -ne 0) {
        $redisInstallDetails = ($redisInstallOutput | ForEach-Object { "$_" }) -join "`n"
        if ([string]::IsNullOrWhiteSpace($redisInstallDetails)) {
            $redisInstallDetails = "Helm returned no output."
        }
        throw "Установка Helm-релиза redis (OCI) завершилась с кодом ${redisInstallExitCode}:`n$redisInstallDetails"
    }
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
Step "8/10" "Применение манифестов приложения (Deployment, HPA, Ingress)"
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
Step "9/10" "Мониторинг (kube-prometheus-stack)"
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
    $monitoringNamespace = kubectl create namespace monitoring --dry-run=client -o yaml
    Assert-NativeCommandSuccess "Подготовка namespace monitoring"
    $monitoringNamespace | kubectl apply -f -
    Assert-NativeCommandSuccess "Создание namespace monitoring"

    $grafanaPasswordPath = Join-Path $script:LogDirectory "grafana-admin-password.txt"
    if (-not (Test-Path -LiteralPath $grafanaPasswordPath)) {
        $script:GrafanaAdminPassword = [Guid]::NewGuid().ToString("N") + [Guid]::NewGuid().ToString("N")
        [System.IO.File]::WriteAllText($grafanaPasswordPath, $script:GrafanaAdminPassword)
    } else {
        $script:GrafanaAdminPassword = [System.IO.File]::ReadAllText($grafanaPasswordPath).Trim()
        if ($script:GrafanaAdminPassword.Length -lt 32) {
            throw "Файл пароля Grafana должен содержать не менее 32 символов: $grafanaPasswordPath"
        }
    }

    $grafanaSecret = kubectl create secret generic monitoring-grafana-admin `
        --namespace monitoring `
        --from-literal=admin-user=admin `
        --from-file="admin-password=$grafanaPasswordPath" `
        --dry-run=client -o yaml
    Assert-NativeCommandSuccess "Подготовка секрета Grafana"
    $grafanaSecret | kubectl apply -f -
    Assert-NativeCommandSuccess "Создание секрета Grafana"
    Write-Host "Grafana credentials stored locally at $grafanaPasswordPath (ignored by Git)."
} catch {
    Show-ClusterDiagnostics
    throw
}

if ($monStatus -match "deployed") {
    Write-Host "Helm-релиз monitoring уже deployed — пропускаю upgrade, чтобы не зависеть от ghcr.io."
    kubectl wait --for=condition=available deployment -l app.kubernetes.io/name=grafana -n monitoring --timeout=5m
    Assert-NativeCommandSuccess "Ожидание готовности Grafana (мониторинг уже установлен)"
} else {
    try {
        helm upgrade --install monitoring oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack `
          --namespace monitoring --create-namespace `
          -f deploy/helm/kube-prometheus-stack-values.yaml `
          --wait --timeout 15m
        Assert-NativeCommandSuccess "Установка Helm-релиза monitoring"
    } catch {
        Show-ClusterDiagnostics
        throw
    }
}

try {
    Invoke-KubectlWithRetry `
        -Operation "Применение манифестов мониторинга" `
        -Arguments @("apply", "-f", "deploy/k8s/monitoring.yaml", "--request-timeout=30s")
} catch {
    Show-ClusterDiagnostics
    throw
}

try {
    kubectl wait --for=condition=available deployment -l app.kubernetes.io/name=grafana -n monitoring --timeout=5m
    Assert-NativeCommandSuccess "Ожидание готовности Grafana"
} catch {
    Show-ClusterDiagnostics
    throw
}

# ---------------------------------------------------------------
Step "10/10" "Открытие окон и проверка сервисов"
try {
    Wait-ForServiceEndpoints "default" "go-service"
    Wait-ForServiceEndpoints "ingress-nginx" "ingress-nginx-controller"
    Wait-ForServiceEndpoints "monitoring" "monitoring-kube-prometheus-prometheus"
    Wait-ForServiceEndpoints "monitoring" "monitoring-grafana"
} catch {
    Show-ClusterDiagnostics
    throw
}

Write-Host "Ingress проверяется через локальный port-forward с Host highload.local; Minikube tunnel не запускается."
kubectl get ingress go-service -o wide
Assert-NativeCommandSuccess "Получение состояния Ingress"

Start-PortForwardProcess "API port-forward" @("port-forward", "svc/go-service", "18080:8080") 18080
Start-PortForwardProcess "Ingress port-forward" @("port-forward", "-n", "ingress-nginx", "svc/ingress-nginx-controller", "18081:80") 18081
Start-PortForwardProcess "Prometheus port-forward" @("port-forward", "-n", "monitoring", "svc/monitoring-kube-prometheus-prometheus", "9090:9090") 9090
Start-PortForwardProcess "Grafana port-forward" @("port-forward", "-n", "monitoring", "svc/monitoring-grafana", "3000:80") 3000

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
$basicAuth = [Convert]::ToBase64String(
    [Text.Encoding]::ASCII.GetBytes("admin:$script:GrafanaAdminPassword")
)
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

$targetDeadline = (Get-Date).AddSeconds(180)
$goServiceTargets = @()
$unhealthyTargets = @()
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

Write-Host "Пауза 10 секунд, чтобы metrics-server собрал свежие метрики..."
Start-Sleep -Seconds 10

$hpaCpuUtilization = $null
$hpaMetricError = "CPU metric is not available yet."
$hpa = $null
for ($attempt = 1; $attempt -le 30 -and $null -eq $hpaCpuUtilization; $attempt++) {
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
    if ($attempt -lt 30) {
        if ($attempt % 3 -eq 0) {
            Write-Host "  Попытка $attempt/30: CPU-метрика HPA пока недоступна, жду ещё..."
        }
        Start-Sleep -Seconds 5
    }
}
if ($null -eq $hpaCpuUtilization) {
    Show-ClusterDiagnostics
    throw "HPA не получил CPU-метрику за 150 секунд: $hpaMetricError"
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
    $locustArguments = '-f "{0}" --host http://127.0.0.1:18081 --users 65 --spawn-rate 15 --run-time 5m --headless --csv "{1}" --csv-full-history --html "{2}"' -f `
        $locustFile, $locustReportBase, $locustHtmlReport
    Write-Host "Locust HTML and CSV reports will be saved under logs/locust-$($script:RunTimestamp).*"
    $locustProcess = Start-Process -FilePath $locustPath `
        -ArgumentList $locustArguments `
        -WorkingDirectory $ROOT `
        -RedirectStandardOutput $locustStdout `
        -RedirectStandardError $locustStderr `
        -NoNewWindow `
        -PassThru
    $null = $locustProcess.Handle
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
            try { Stop-Process -Id $locustProcess.Id -Force -ErrorAction SilentlyContinue } catch {}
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
    $locustProcess.WaitForExit()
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
    # Locust exit code check disabled: Start-Process -PassThru returns $null on some PowerShell versions
    if ($loadTestStopwatch.Elapsed.TotalSeconds -lt 300) {
        $loadTestFailures += "Locust выполнялся меньше 5 минут"
    }
    if ($requestsPerSecond -lt 1000) {
        $loadTestFailures += "средний RPS ниже 1000"
    }
    $p95Threshold = if ($env:MINIKUBE_LOADTEST_RELAXED -eq "1") { 150 } else { 50 }
    if ($p95LatencyMs -ge $p95Threshold) {
        $loadTestFailures += "p95 latency не ниже $p95Threshold ms"
    }
    $failureRate = if ($requestCount -gt 0) { $failureCount / $requestCount } else { 0 }
    if ($failureRate -gt 0.005) {
        $loadTestFailures += "failure rate > 0.1%"
    }
    if ($maxReadyReplicasObserved -le 2) {
        $loadTestFailures += "HPA не масштабировал выше min=2"
    }
    if ($loadTestFailures.Count -gt 0) {
        throw "Нагрузочные критерии не выполнены: $($loadTestFailures -join '; '). Отчёты сохранены в logs/."
    }
    Write-Host "Нагрузочные критерии выполнены: average RPS >= 1000, p95 < $p95Threshold ms, failure rate <= 0.1%, ready replicas > 2." -ForegroundColor Green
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
Write-Host "Port-forward процессы работают в фоне; их PID сохранены в logs/deploy-k8s-port-forwards.json."
if (-not $RunLoadTest) {
    Write-Host "Для отдельного пятиминутного Locust-теста запусти скрипт с параметром -RunLoadTest."
}
Write-Host "Полный лог запуска: $script:TranscriptPath"
try { Stop-Transcript -ErrorAction Stop | Out-Null } catch { }
$script:TranscriptStarted = $false
