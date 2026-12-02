[CmdletBinding()]
param(
    [string]$BaseUrl = "http://127.0.0.1:18080",
    [switch]$NoTranscript
)

$ErrorActionPreference = "Stop"
$base = $BaseUrl.TrimEnd("/")
$logDirectory = Join-Path (Split-Path -Parent $PSScriptRoot) "logs"
New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
$script:TranscriptPath = Join-Path $logDirectory "validate-$(Get-Date -Format 'yyyyMMdd-HHmmss').log"
$script:TranscriptStarted = $false
if (-not $NoTranscript) {
    Start-Transcript -Path $script:TranscriptPath -Force | Out-Null
    $script:TranscriptStarted = $true
    Write-Host "Validation log: $script:TranscriptPath"
}
trap {
    if ($script:TranscriptStarted) {
        Write-Host "Validation failed: $($_.Exception.Message)" -ForegroundColor Red
        if ($script:TranscriptStarted) {
            if ($script:TranscriptStarted) {
                Stop-Transcript | Out-Null
                $script:TranscriptStarted = $false
            }
        }
    }
    throw
}

$health = Invoke-RestMethod -Uri "$base/healthz" -TimeoutSec 5
if ($health.status -ne "ok") {
    throw "Health check failed: expected status 'ok', got '$($health.status)'."
}
$readiness = Invoke-RestMethod -Uri "$base/readyz" -TimeoutSec 5
if ($readiness.status -ne "ready") {
    throw "Readiness check failed: expected status 'ready', got '$($readiness.status)'."
}
Write-Host "Health and readiness checks passed."

$tenant = "validation-" + [Guid]::NewGuid().ToString("N")
$anomalyIndexes = @(40, 60, 80, 100)
$window = New-Object 'System.Collections.Generic.Queue[double]'
$previousUpdatedAt = ""
$sumRelativeError = 0.0
$truePositive = 0
$falsePositive = 0
$trueNegative = 0
$falseNegative = 0
$normalSamples = 0
$sampleCount = 100

for ($i = 1; $i -le $sampleCount; $i++) {
    $expectedAnomaly = $anomalyIndexes -contains $i
    if ($expectedAnomaly) {
        $rps = 500.0
    } else {
        $rps = 98.0 + ($i % 5)
        $normalSamples++
    }

    $payload = @{
        tenant = $tenant
        timestamp = (Get-Date).ToUniversalTime().ToString("o")
        cpu = 25.0
        rps = $rps
    } | ConvertTo-Json -Compress

    $ingest = Invoke-RestMethod -Uri "$base/ingest" -Method Post `
        -ContentType "application/json" -Body $payload
    if (-not $ingest.analytics_accepted) {
        throw "Analytics dropped sample $i."
    }

    $expectedWindowSize = [Math]::Min($i, 50)
    $result = $null
    $deadline = (Get-Date).AddSeconds(3)
    while ((Get-Date) -lt $deadline) {
        try {
            $candidate = Invoke-RestMethod -Uri "$base/analyze?tenant=$tenant"
            $candidateUpdatedAt = [string]$candidate.updated_at
            if ($candidate.window_size -eq $expectedWindowSize -and
                $candidateUpdatedAt -ne $previousUpdatedAt) {
                $result = $candidate
                break
            }
        } catch {
            $statusCode = 0
            if ($_.Exception.Response) {
                $statusCode = [int]$_.Exception.Response.StatusCode
            }
            if ($statusCode -ne 404) {
                throw
            }
        }
        Start-Sleep -Milliseconds 25
    }

    if ($null -eq $result) {
        throw "Analytics did not process sample $i within 3 seconds."
    }
    $previousUpdatedAt = [string]$result.updated_at

    $window.Enqueue($rps)
    if ($window.Count -gt 50) {
        $window.Dequeue() | Out-Null
    }
    $expectedAverage = [double](($window.ToArray() | Measure-Object -Average).Average)
    $actualAverage = [double]$result.rolling_avg
    $sumRelativeError += [Math]::Abs($actualAverage - $expectedAverage) / $expectedAverage

    $actualAnomaly = [bool]$result.is_anomaly
    if ($expectedAnomaly -and $actualAnomaly) {
        $truePositive++
    } elseif ($expectedAnomaly) {
        $falseNegative++
    } elseif ($actualAnomaly) {
        $falsePositive++
    } else {
        $trueNegative++
    }
}

$rollingAverageMape = 100.0 * ($sumRelativeError / $sampleCount)
$rollingAverageScore = 100.0 - $rollingAverageMape
$classificationAccuracy = 100.0 * ($truePositive + $trueNegative) / $sampleCount
$falsePositiveRate = 100.0 * $falsePositive / $normalSamples
$recall = 100.0 * $truePositive / $anomalyIndexes.Count
$precision = 0.0
if (($truePositive + $falsePositive) -gt 0) {
    $precision = 100.0 * $truePositive / ($truePositive + $falsePositive)
}

Write-Output ("Rolling Average MAPE: {0:N1}%" -f $rollingAverageMape)
Write-Output ("Rolling Average Score (100% - MAPE): {0:N1}%" -f $rollingAverageScore)
Write-Output ("Anomaly Classification Accuracy: {0:N1}%" -f $classificationAccuracy)
Write-Output ("False Positive Rate: {0:N1}%" -f $falsePositiveRate)
Write-Output ("Anomaly Recall: {0:N1}%" -f $recall)
Write-Output ("Anomaly Precision: {0:N1}%" -f $precision)

if ($rollingAverageScore -le 70.0) {
    throw "Rolling average score must be greater than 70%."
}
if ($classificationAccuracy -le 70.0) {
    throw "Anomaly classification accuracy must be greater than 70%."
}
if ($falsePositiveRate -ge 10.0) {
    throw "False Positive Rate must be below 10%."
}
if ($recall -lt 100.0) {
    throw "Anomaly Recall must be 100% on the validation dataset."
}
Stop-Transcript | Out-Null
$script:TranscriptStarted = $false
