[CmdletBinding()]
param(
    [ValidateRange(1, 300)]
    [int]$Seconds = 30,
    [string]$PprofUrl = "http://localhost:6060",
    [string]$OutputPath = (Join-Path $env:TEMP "highload-ai-service-cpu.pprof")
)

$ErrorActionPreference = "Stop"
$profileUri = "{0}/debug/pprof/profile?seconds={1}" -f $PprofUrl.TrimEnd("/"), $Seconds
Invoke-WebRequest -Uri $profileUri -OutFile $OutputPath
if (-not (Test-Path -LiteralPath $OutputPath)) {
    throw "CPU profile was not written to $OutputPath."
}

go tool pprof -top $OutputPath
if ($LASTEXITCODE -ne 0) {
    throw "go tool pprof failed with exit code $LASTEXITCODE."
}
