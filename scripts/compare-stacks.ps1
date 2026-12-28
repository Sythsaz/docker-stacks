<#
.SYNOPSIS
    Visually diffs compiled local vs remote Docker compose stacks using VS Code.
    Sanitizes absolute path expansions, cross-OS line endings, and path separators
    to eliminate all false-positive drift.
.EXAMPLE
    .\scripts\compare-stacks.ps1 -Stack "all"
#>
[CmdletBinding()]
param(
    [string[]]$Stack = @('all'),
    [switch]$NoGui
)

$ErrorActionPreference = 'Stop'

# Domain-to-host mapping matching deploy-remote.ps1
$localBase = "$env:USERPROFILE\Docker\stacks"
$sshKey = "$env:USERPROFILE\.ssh\id_ed25519"
$domainMap = @{
    "dell-server"       = @{ User = "hassio"; Host = "10.0.20.221"; RemoteBase = "/home/hassio/docker" }
    "homeassistant-pos" = @{ User = "hassio"; Host = "10.0.20.222"; RemoteBase = "/home/hassio/docker" }
    "Justice"           = @{ User = "jusparr"; Host = "100.79.211.101"; RemoteBase = "/home/jusparr/docker/stacks" }
}

# Map SOPS Age key to the correct infrastructure path
$env:SOPS_AGE_KEY_FILE = "$env:USERPROFILE\.config\sops\age\keys.txt"

# Clean temp directory to prevent indefinite clutter accumulation
$diffTempDir = Join-Path ([System.IO.Path]::GetTempPath()) "docker-diffs"
if (Test-Path -LiteralPath $diffTempDir) { Get-ChildItem -LiteralPath $diffTempDir -Force | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue }
else { New-Item -ItemType Directory -Path $diffTempDir -Force | Out-Null }

# Ensure BOM-less UTF-8 encoding for Linux compatibility in VS Code
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function ConvertTo-CanonicalConfig {
    param(
        [string]$RawJson,
        [string]$BaseDir,
        [string]$SecTempDir = ""
    )
    $baseFwd = ($BaseDir -replace '\\', '/').TrimEnd('/') + '/'
    $secFwd = if ($SecTempDir) { ($SecTempDir -replace '\\', '/').TrimEnd('/') + '/secrets/' } else { "" }

    function ConvertTo-NormalizedNode($Node) {
        if ($null -eq $Node) { return $null }
        if ($Node -is [string]) {
            $sNorm = $Node -replace '\\', '/'
            if ($secFwd -and $sNorm -imatch ('^' + [regex]::Escape($secFwd))) {
                return $sNorm -ireplace ('^' + [regex]::Escape($secFwd)), '/dev/shm/'
            }
            if ($sNorm -imatch ('^' + [regex]::Escape($baseFwd))) {
                return $sNorm -ireplace ('^' + [regex]::Escape($baseFwd)), './'
            }
            return $Node
        }
        if ($Node -is [System.Management.Automation.PSCustomObject]) {
            $ordered = [ordered]@{}
            foreach ($prop in ($Node.PSObject.Properties | Sort-Object Name)) {
                $ordered[$prop.Name] = ConvertTo-NormalizedNode $prop.Value
            }
            return $ordered
        }
        if ($Node -is [System.Collections.IList]) {
            return , @($Node | ForEach-Object { ConvertTo-NormalizedNode $_ })
        }
        return $Node
    }

    return (ConvertTo-NormalizedNode ($RawJson | ConvertFrom-Json) | ConvertTo-Json -Depth 100)
}

$targetStacks = @()
if ($Stack -contains 'all') {
    foreach ($dom in @("dell-server", "homeassistant-pos", "Justice")) {
        $domPath = Join-Path $localBase $dom
        if (Test-Path -LiteralPath $domPath) {
            $targetStacks += Get-ChildItem -LiteralPath $domPath -Directory | ForEach-Object { "$dom/$($_.Name)" }
        }
    }
}
else {
    $targetStacks = $Stack
}

foreach ($s in $targetStacks) {
    $domainPart = ($s -split '[/\\]')[0]
    if (-not $domainMap.ContainsKey($domainPart)) {
        Write-Host "[SKIP] Unknown domain '$domainPart' for stack $s" -ForegroundColor Yellow
        continue
    }
    $targetInfo = $domainMap[$domainPart]
    $remoteUser = $targetInfo.User
    $remoteHost = $targetInfo.Host
    $remoteBase = $targetInfo.RemoteBase
    $sshArgs = @("-q", "-i", $sshKey, "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=5", "${remoteUser}@${remoteHost}")

    # Initialize paths BEFORE the compilation logic
    $localDir = Join-Path $localBase ($s -replace '/', '\')
    $remoteDir = "$remoteBase/$s"
    
    if (-not (Test-Path "$localDir\compose.yaml")) {
        Write-Host "[SKIP] Local compose.yaml not found for $s" -ForegroundColor Yellow
        continue
    }

    if ($s -eq "dell-server/security") {
        Write-Host "Compiling SOPS-encrypted Root of Trust: $s" -ForegroundColor Magenta
        
        $serviceName = ($s -split '[/\\]')[-1]
        $secTemp = Join-Path $diffTempDir $serviceName
        New-Item -ItemType Directory -Path $secTemp -Force | Out-Null
        Get-ChildItem -LiteralPath $localDir -Force | Copy-Item -Destination $secTemp -Recurse -Force

        $encFiles = Get-ChildItem -LiteralPath "$localDir\secrets" -Filter "*.enc"
        New-Item -ItemType Directory -Path "$secTemp\secrets" -Force | Out-Null
        
        # Decrypt locally
        foreach ($file in $encFiles) {
            $decName = $file.Name -replace '\.enc$', ''
            sops --decrypt --output "$secTemp\secrets\$decName" "$($file.FullName)"
        }

        # Rewrite local compose to mount decrypted secrets
        $composeContent = (Get-Content "$secTemp\compose.yaml" -Raw -Encoding UTF8) -replace '/dev/shm/([a-zA-Z0-9_.-]+)', './secrets/$1'
        [System.IO.File]::WriteAllText("$secTemp\compose.yaml", $composeContent, $utf8NoBom)
        
        $localConfig = (docker compose -f "$secTemp\compose.yaml" config --format json 2>$null) -join "`n"

        # Transfer to remote RAM disk for compilation (bypasses persistent storage)
        # Wrapped in try/finally to guarantee secret cleanup from /dev/shm on error
        $remoteSecretNames = @()
        try {
            foreach ($file in $encFiles) {
                $decName = $file.Name -replace '\.enc$', ''
                $remoteSecretNames += $decName
                # Copy via SCP and set mode 600 in RAM disk
                $localPath = "$secTemp\secrets\$decName"
                scp -i "$sshKey" -o BatchMode=yes -o StrictHostKeyChecking=yes -q "$localPath" "${remoteUser}@${remoteHost}:/dev/shm/$decName"
                ssh @sshArgs "chmod 600 /dev/shm/$decName"
            }

            $remoteConfig = (ssh @sshArgs "cd $remoteDir && docker compose config --format json 2>/dev/null") -join "`n"
        }
        finally {
            # Guaranteed remote RAM disk cleanup — runs even on SSH/Docker errors
            foreach ($decName in $remoteSecretNames) {
                ssh @sshArgs "rm -f /dev/shm/$decName" 2>$null
            }
            # Guaranteed local temp cleanup
            if (Test-Path -LiteralPath $secTemp) {
                Remove-Item -LiteralPath $secTemp -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        if ([string]::IsNullOrWhiteSpace($localConfig) -or [string]::IsNullOrWhiteSpace($remoteConfig)) {
            Write-Host "  [ERROR] Compilation failed for $s." -ForegroundColor Red
            continue
        }
        
        # Override $localDir temporarily so Step 2 sanitization works seamlessly
        $localDir = $secTemp
    } 
    else {
        Write-Host "Compiling and evaluating drift for: $s" -ForegroundColor Cyan
        
        $localConfig = (docker compose -f "$localDir\compose.yaml" config --format json 2>$null) -join "`n"
        $remoteConfig = (ssh @sshArgs "cd $remoteDir && docker compose config --format json 2>/dev/null") -join "`n"
        
        if ([string]::IsNullOrWhiteSpace($localConfig)) {
            Write-Host "  [ERROR] Local compilation failed for $s. Check syntax." -ForegroundColor Red
            continue
        }
        if ([string]::IsNullOrWhiteSpace($remoteConfig)) {
            Write-Host "  [ERROR] Remote compilation failed or stack does not exist on Dell server for $s" -ForegroundColor Red
            continue
        }
    }

    $secDir = if ($s -eq "dell-server/security") { $secTemp } else { "" }
    $normLocal = (ConvertTo-CanonicalConfig -RawJson $localConfig  -BaseDir $localDir  -SecTempDir $secDir) -replace "`r", ""
    $normRemote = (ConvertTo-CanonicalConfig -RawJson $remoteConfig -BaseDir $remoteDir) -replace "`r", ""

    if ($normLocal -ceq $normRemote) {
        Write-Host "  [SYNCED] No configuration drift detected." -ForegroundColor DarkGreen
    }
    else {
        $msg = if ($NoGui) { "  [DRIFT DETECTED]" } else { "  [DRIFT DETECTED] Launching VS Code..." }
        Write-Host $msg -ForegroundColor Yellow
        $safeName = $s -replace '[/\\]', '-'
        $localTemp = Join-Path $diffTempDir "local_$safeName.json"
        $remoteTemp = Join-Path $diffTempDir "remote_$safeName.json"

        [System.IO.File]::WriteAllText($localTemp, $normLocal, $utf8NoBom)
        [System.IO.File]::WriteAllText($remoteTemp, $normRemote, $utf8NoBom)

        if (-not $NoGui) {
            code --diff $localTemp $remoteTemp
        }
    }
}

Write-Host "`n[COMPLETE] Drift evaluation finished." -ForegroundColor Green
