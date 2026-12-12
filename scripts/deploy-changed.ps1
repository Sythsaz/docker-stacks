[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$SinceRef = "HEAD~1",
    [switch]$DryRun,
    [switch]$SkipHealthCheck
)

$ErrorActionPreference = 'Stop'

$sshKey = "$env:USERPROFILE\.ssh\id_ed25519"
$dellSsh = @("-i", $sshKey, "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "hassio@10.0.20.221")

$tierOrder = @(
    "dell-server/security",
    "dell-server/infrastructure",
    "dell-server/auth",
    "dell-server/vaultwarden",
    "dell-server/home-assistant",
    "homeassistant-pos/home-assistant",
    "dell-server/media",
    "dell-server/mcp",
    "dell-server/web",
    "dell-server/observability",
    "dell-server/stream-tts",
    "Justice/infrastructure",
    "Justice/home-assistant",
    "Justice/mcp",
    "Justice/media",
    "Justice/observability"
)

$changedFiles = @(& git diff --name-only "$SinceRef..HEAD" -- stacks/)
if ($LASTEXITCODE -ne 0) { throw "git diff failed for range $SinceRef..HEAD" }

$changedStacks = @(
    $changedFiles | ForEach-Object {
        if ($_ -match '^stacks/([^/]+/[^/]+)/') { $Matches[1] }
    } | Select-Object -Unique
)

if ($changedStacks.Count -eq 0) {
    Write-Host "No stack changes detected since $SinceRef." -ForegroundColor Yellow
    return
}

$orderedStacks = @(
    $tierOrder | Where-Object { $_ -in $changedStacks }
    $changedStacks | Where-Object { $_ -notin $tierOrder }
)

$ttsNames = @("kokoro-stream", "piper-stream", "whisper-stream")
$runningTts = @()
if (-not $DryRun -and ($orderedStacks -contains "dell-server/stream-tts")) {
    $runningTts = @(& ssh @dellSsh "docker ps --format '{{.Names}}'" | Where-Object { $_ -in $ttsNames })
}

foreach ($stack in $orderedStacks) {
    Write-Host "`n[DEPLOY] $stack" -ForegroundColor Cyan
    & (Join-Path $PSScriptRoot "deploy-remote.ps1") -Stack $stack -Action "up -d" -DryRun:$DryRun
}

if (-not $DryRun -and ($orderedStacks -contains "dell-server/stream-tts")) {
    $ttsToStop = @($ttsNames | Where-Object { $_ -notin $runningTts })
    if ($ttsToStop.Count -gt 0) {
        Write-Host "[TTS] Restoring stopped state for: $($ttsToStop -join ', ')" -ForegroundColor Yellow
        & ssh @dellSsh "docker stop $($ttsToStop -join ' ')"
    }
}

if (-not $DryRun -and ($changedFiles -contains "stacks/dell-server/security/config/Dockerfile.trivy")) {
    Write-Host "`n[BUILD] Rebuilding security-trivy on dell-server..." -ForegroundColor Cyan
    & ssh @dellSsh "docker build --pull -t security-trivy -f /home/hassio/docker/dell-server/security/config/Dockerfile.trivy /home/hassio/docker/dell-server/security/config"
    if ($LASTEXITCODE -ne 0) { throw "Remote security-trivy build failed with exit code $LASTEXITCODE" }
}

if (-not $DryRun -and -not $SkipHealthCheck) {
    & (Join-Path $PSScriptRoot "remote-health.ps1") -Target all
}