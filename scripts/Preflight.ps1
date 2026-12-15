#Requires -Version 7.0
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)
. "$PSScriptRoot\_common.ps1"
$failed = $false
function Test-Step([string]$Name, [scriptblock]$Body, [switch]$WarnOnly) {
    try { $detail = & $Body; Write-Host "[ OK ] $Name$(if ($detail) { ' - ' + $detail })" -ForegroundColor Green }
    catch {
        $msg = ($_.Exception.Message -split "`n")[0]
        if ($WarnOnly) { Write-Host "[WARN] $Name - $msg" -ForegroundColor Yellow }
        else { Write-Host "[FAIL] $Name - $msg" -ForegroundColor Red; $script:failed = $true }
    }
}
Write-Host "`n== Hermes isolated rootless Podman preflight ==" -ForegroundColor Cyan
Test-Step 'Podman engine is running and rootless' { $m = Assert-RootlessMachine; "machine $($m.Name)" }
Test-Step 'Podman machine storage location' { Assert-HermesStorageLocation; if ($env:PODMAN_ROOT) { "junction -> $env:PODMAN_ROOT\machine" } else { 'default (PODMAN_ROOT not set)' } }
Test-Step 'No Windows host directories are shared into the VM' { Assert-NoHostShares; 'checked (warnings allowed)' } -WarnOnly
Test-Step 'Compose provider is available' {
    $v = (& podman compose version 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $v -notmatch 'Docker Compose') { throw $v }
    ($v -split "`n" | Select-Object -Last 1)
}
Test-Step 'Container memory and PID limits work' { Invoke-Podman run --rm --memory 256m --pids-limit 100 $script:Alpine true | Out-Null; 'memory=256m, pids=100' }
Test-Step 'Container CPU limits work' -WarnOnly { Invoke-Podman run --rm --cpus 1 $script:Alpine true | Out-Null; 'cpus=1' }
Test-Step 'host.containers.internal resolves for Ollama connectivity' { $r = (Invoke-Podman run --rm $script:Alpine getent hosts host.containers.internal | Out-String).Trim(); if (-not $r) { throw 'no DNS answer' }; $r }
Test-Step 'Ollama API reachable from the VM' -WarnOnly { $r = (Invoke-Podman run --rm $script:Alpine wget -q -T 5 -O - http://host.containers.internal:11434/api/version | Out-String).Trim(); if (-not $r) { throw 'no response' }; $r }
Test-Step 'Rootless Podman API socket exists in the VM (needed for the docker terminal backend)' -WarnOnly {
    $uid = (Invoke-Podman machine ssh -- 'id -u' | Out-String).Trim()
    $sock = "/run/user/$uid/podman/podman.sock"
    $r = (Invoke-Podman machine ssh -- "test -S $sock && echo present || echo missing" | Out-String).Trim()
    if ($r -ne 'present') { throw "$sock missing. Run: podman machine ssh -- systemctl --user enable --now podman.socket" }
    if ($uid -ne '1000') { throw "VM uid is $uid, not 1000: set PODMAN_SOCKET=$sock in the project .env" }
    $sock
}
Test-Step 'SELinux mode in the VM (compose sets label=disable on hermes)' -WarnOnly {
    (Invoke-Podman machine ssh -- 'getenforce' | Out-String).Trim()
}
if ($script:failed) { Write-Host "`nPreflight FAILED. Do not deploy until FAIL items are resolved." -ForegroundColor Red; exit 1 }
Write-Host "`nPreflight passed. Review WARN items before deployment." -ForegroundColor Green
exit 0
