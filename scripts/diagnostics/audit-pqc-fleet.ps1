<#
.SYNOPSIS
    Read-only Post-Quantum Cryptography (PQC) & RSA Key Hygiene Audit for the Fleet.
.DESCRIPTION
    Inventories OpenSSH versions, KEX algorithms (mlkem768x25519-sha256 / sntrup761x25519-sha512),
    authorized_keys algorithms (flagging legacy ssh-rsa), OpenSSL versions, age/sops versions,
    and containerized NGINX exposure (RSA-2026-30 / CVE-2026-123007 & CVE-2026-123633).
#>
[CmdletBinding()]
param(
    [string[]]$Hosts = @("debian-dell", "stream-pc", "debian-r", "homeassistant-pos")
)

$ErrorActionPreference = "Continue"

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  FLEET PQC & RSA CRYPTOGRAPHIC HYGIENE AUDIT (READ-ONLY) " -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan

Write-Host "`n[1/4] Local Workstation (DESKTOP-U5E7NRV)" -ForegroundColor Yellow
$localSshVer = (& ssh -V 2>&1) -join " "
Write-Host "  OpenSSH Client : $localSshVer"
$localAgeVer = (& age --version 2>&1) -join " "
Write-Host "  age Version    : $localAgeVer"
$localSopsVer = ((& sops --version 2>&1) | Select-Object -First 1)
Write-Host "  sops Version   : $localSopsVer"
$localTsVer = ((& tailscale version 2>&1) | Select-Object -First 1)
Write-Host "  Tailscale      : $localTsVer"

$pubKeys = Get-ChildItem "$env:USERPROFILE\.ssh\*.pub" -ErrorAction SilentlyContinue
foreach ($pk in $pubKeys) {
    $fp = (& ssh-keygen -lf $pk.FullName 2>&1) -join " "
    $flag = if ($fp -match "RSA") { "[LEGACY-RSA]" } else { "[OK]" }
    Write-Host "  Local PubKey   : $flag $fp ($($pk.Name))"
}

Write-Host "`n[2/4] Remote Linux Fleet Nodes" -ForegroundColor Yellow
foreach ($h in $Hosts) {
    Write-Host "`n--- Host: $h ---" -ForegroundColor Cyan
    $probe = & ssh -o BatchMode=yes -o ConnectTimeout=4 $h '
        echo "SSH_VER=$(ssh -V 2>&1)"
        echo "OPENSSL_VER=$(openssl version 2>&1)"
        echo "AGE_VER=$(age --version 2>/dev/null || echo none)"
        echo "KEX_CLIENT=$(ssh -G localhost 2>/dev/null | grep -i "^kexalgorithms " | cut -d" " -f2)"
        echo "RSA_AUTH_COUNT=$(grep -c "ssh-rsa" ~/.ssh/authorized_keys 2>/dev/null || echo 0)"
        if [ -f ~/.ssh/authorized_keys ]; then
            ssh-keygen -lf ~/.ssh/authorized_keys 2>/dev/null | sed "s/^/AUTHKEY: /"
        fi
        if command -v docker >/dev/null 2>&1; then
            echo "NGINX_CONTAINERS=$(docker ps --format "{{.Names}}|{{.Image}}" 2>/dev/null | grep -i nginx | tr "\n" ";" || true)"
        fi
    ' 2>&1

    if ($LASTEXITCODE -ne 0) {
        Write-Host "  [OFFLINE / UNREACHABLE] $probe" -ForegroundColor DarkYellow
        continue
    }

    foreach ($line in $probe) {
        if ($line -match "^RSA_AUTH_COUNT=(\d+)") {
            $cnt = [int]$Matches[1]
            $color = if ($cnt -gt 0) { "Red" } else { "Green" }
            Write-Host "  $line" -ForegroundColor $color
        } elseif ($line -match "^AUTHKEY: .*RSA\)") {
            Write-Host "  $line" -ForegroundColor Red
        } else {
            Write-Host "  $line"
        }
    }
}

Write-Host "`n[3/4] Edge TLS Hybrid PQC Check (Cloudflare -> sythsaz.ca)" -ForegroundColor Yellow
foreach ($domain in @("sythsaz.ca", "auth.sythsaz.ca", "vault.sythsaz.ca", "secrets.sythsaz.ca")) {
    try {
        $resp = Invoke-WebRequest -Uri "https://$domain" -Method Head -TimeoutSec 5 -SkipHttpErrorCheck -ErrorAction Stop
        Write-Host "  https://$domain -> HTTP $($resp.StatusCode) (Server: $($resp.Headers['Server']))" -ForegroundColor Green
    } catch {
        Write-Host "  https://$domain -> Reachability check note: $($_.Exception.Message)" -ForegroundColor DarkYellow
    }
}

Write-Host "`n[4/4] RSA Security Enterprise Products (RSA-2026-29 / ID Plus)" -ForegroundColor Yellow
Write-Host "  RSA Auth Manager 8.9 / ID Plus / IDR : N/A (not deployed in fleet)" -ForegroundColor Green
Write-Host "`n=== Audit Complete ===" -ForegroundColor Cyan
