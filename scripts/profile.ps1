[CmdletBinding()]
param(
    [ValidateRange(1, 300)]
    [int]$Seconds = 30,
    [string]$PprofUrl = "http://localhost:6060",
    [string]$OutputPath
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$logDirectory = Join-Path $repoRoot "logs"
New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
if (-not $OutputPath) {
    $OutputPath = Join-Path $logDirectory "cpu-$stamp.pprof"
}
$OutputPath = [System.IO.Path]::GetFullPath($OutputPath)
$outputDirectory = Split-Path -Parent $OutputPath
New-Item -ItemType Directory -Path $outputDirectory -Force | Out-Null
$topOutputPath = [System.IO.Path]::ChangeExtension($OutputPath, ".top.txt")
$transcriptPath = Join-Path $logDirectory "profile-$stamp.log"
$script:TranscriptStarted = $false
Start-Transcript -Path $transcriptPath -Force | Out-Null
$script:TranscriptStarted = $true
trap {
    if ($script:TranscriptStarted) {
        Write-Host "CPU profiling failed: $($_.Exception.Message)" -ForegroundColor Red
        Stop-Transcript | Out-Null
        $script:TranscriptStarted = $false
    }
    throw
}

$profileUri = "{0}/debug/pprof/profile?seconds={1}" -f $PprofUrl.TrimEnd("/"), $Seconds
Invoke-WebRequest -Uri $profileUri -OutFile $OutputPath
$profileFile = Get-Item -LiteralPath $OutputPath -ErrorAction SilentlyContinue
if (-not $profileFile -or $profileFile.Length -eq 0) {
    throw "CPU profile is missing or empty: $OutputPath."
}

$pprofOutput = & go tool pprof -top $OutputPath 2>&1
$pprofExitCode = $LASTEXITCODE
$pprofOutput | Tee-Object -FilePath $topOutputPath
if ($pprofExitCode -ne 0) {
    throw "go tool pprof failed with exit code $pprofExitCode."
}
Write-Host "CPU profile: $OutputPath"
Write-Host "Profile summary: $topOutputPath"
Write-Host "Run log: $transcriptPath"
Stop-Transcript | Out-Null
$script:TranscriptStarted = $false
