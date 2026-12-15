#Requires -Version 7.0
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)
. "$PSScriptRoot\_common.ps1"
Assert-DeploymentPrerequisites
Write-Host "Podman machine: rootless, storage checked" -ForegroundColor Green
Write-Host "`nContainers:"
Invoke-Compose ps
Write-Host "`nVolumes:"
Invoke-Podman volume ls

$hermes = Get-HermesContainer
if ($hermes) {
    Write-Host "`nHermes logs ($hermes):"
    Invoke-Podman logs --tail 60 $hermes
    if ($hermes -ne 'hermes') {
        Write-Warning "Container is named '$hermes' instead of 'hermes'. Consider: .\scripts\Reset-Stack.ps1"
    }
} else {
    Write-Warning 'No hermes container found (running or stopped).'
}

Write-Host "`nHermes Web:"
try { $r = Invoke-WebRequest -Uri 'http://127.0.0.1:9120' -SkipHttpErrorCheck -TimeoutSec 10; "HTTP $([int]$r.StatusCode)" } catch { Write-Warning $_.Exception.Message }

Write-Host "`nAPI server (key read from .env, value not displayed):"
function Get-EnvValue([string]$Key) {
    if (-not (Test-Path -LiteralPath $script:HermesEnvFile)) { return $null }
    $line = Get-Content -LiteralPath $script:HermesEnvFile |
            Where-Object { $_ -match "^\s*$([regex]::Escape($Key))\s*=" } | Select-Object -Last 1
    if (-not $line) { return $null }
    return ($line -split '=', 2)[1].Trim().Trim('"').Trim("'")
}
function Test-Api([string]$Label, [hashtable]$Headers) {
    try {
        $r = Invoke-WebRequest -Uri 'http://127.0.0.1:8642/v1/models' -Headers $Headers -SkipHttpErrorCheck -TimeoutSec 10
        $code = [int]$r.StatusCode
        if ($code -eq 200) { Write-Host "[ OK ] $Label" -ForegroundColor Green }
        else {
            $hint = switch ($code) { 401 { 'wrong API key' } 403 { 'origin not allowed' } default { 'unexpected response' } }
            Write-Host "[FAIL] $Label - HTTP $code ($hint)" -ForegroundColor Red
        }
    } catch { Write-Host "[FAIL] $Label - $($_.Exception.Message)" -ForegroundColor Red }
}
$apiKey = Get-EnvValue 'API_SERVER_KEY'
if (-not $apiKey) {
    Write-Warning 'API_SERVER_KEY is missing or empty in .env'
} else {
    Test-Api '/v1/models with API key' @{ Authorization = "Bearer $apiKey" }
    $origins = "$(Get-EnvValue 'API_SERVER_CORS_ORIGINS')" -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    foreach ($origin in $origins) {
        Test-Api "browser origin $origin" @{ Authorization = "Bearer $apiKey"; Origin = $origin }
    }
}

if ($hermes) {
    Write-Host "`nObsidian key delivery (value not displayed):"
    Invoke-Podman exec $hermes sh -c 'test -n "$OBSIDIAN_API_KEY" && echo PRESENT || echo MISSING'
    Write-Host "`nFiles/inbox MCP key delivery (value not displayed):"
    Invoke-Podman exec $hermes sh -c 'test -n "$FILES_MCP_KEY" && echo PRESENT || echo MISSING'
}
Write-Host "`nFor tool/MCP connectivity checks run: .\scripts\Test-Hermes.ps1"
