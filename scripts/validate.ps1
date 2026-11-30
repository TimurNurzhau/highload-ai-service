[CmdletBinding()]
param(
    [string]$BaseUrl = "http://localhost:8080"
)

$ErrorActionPreference = "Stop"
$base = $BaseUrl.TrimEnd("/")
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

$accuracy = 100.0 * (1.0 - ($sumRelativeError / $sampleCount))
$falsePositiveRate = 100.0 * $falsePositive / $normalSamples
$recall = 100.0 * $truePositive / $anomalyIndexes.Count

Write-Output ("Accuracy: {0:N1}%" -f $accuracy)
Write-Output ("False Positive Rate: {0:N1}%" -f $falsePositiveRate)
Write-Output ("Anomaly Recall: {0:N1}%" -f $recall)

if ($accuracy -le 70.0) {
    throw "Accuracy must be greater than 70%."
}
if ($falsePositiveRate -ge 10.0) {
    throw "False Positive Rate must be below 10%."
}
