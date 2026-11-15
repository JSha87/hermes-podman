#Requires -Version 7.0
[CmdletBinding()]
param([switch]$SkipPull)
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)
. "$PSScriptRoot\_common.ps1"
function New-Secret([int]$Bytes = 32) {
    $buffer = New-Object byte[] $Bytes
    [Security.Cryptography.RandomNumberGenerator]::Fill($buffer)
    [Convert]::ToHexString($buffer).ToLowerInvariant()
}
Write-Host "`n== Hermes / isolated rootless Podman deployment ==" -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $script:HermesStorageRoot | Out-Null
& "$PSScriptRoot\Preflight.ps1"
if ($LASTEXITCODE -ne 0) { throw 'Preflight failed. Do not deploy until all FAIL items are resolved.' }
if (-not (Test-Path -LiteralPath $script:HermesEnvFile)) {
    if (Test-Path -LiteralPath '.env' -PathType Leaf) {
        Copy-Item -LiteralPath '.env' -Destination $script:HermesEnvFile
        Write-Host 'Copied existing project .env into O:\hermes\.env; original left untouched.' -ForegroundColor Yellow
    } else {
    $envText = Get-Content -LiteralPath '.env.example' -Raw
    $envText = $envText.Replace('GENERATE_DASHBOARD_PASSWORD', (New-Secret 24))
    $envText = $envText.Replace('GENERATE_DASHBOARD_SECRET', (New-Secret 32))
    $envText = $envText.Replace('GENERATE_API_KEY', (New-Secret 32))
    $envText = $envText.Replace('GENERATE_SEARXNG_SECRET', (New-Secret 32))
    Set-Content -LiteralPath $script:HermesEnvFile -Value $envText -Encoding ascii -NoNewline
    Write-Warning 'Created O:\hermes\.env. Set OBSIDIAN_API_KEY and FILES_MCP_KEY in it, then re-run this script.'
    }
}
$envLines = Get-Content -LiteralPath $script:HermesEnvFile
$required = 'HERMES_DASHBOARD_BASIC_AUTH_USERNAME','HERMES_DASHBOARD_BASIC_AUTH_PASSWORD','HERMES_DASHBOARD_BASIC_AUTH_SECRET','API_SERVER_KEY','SEARXNG_SECRET','OBSIDIAN_API_KEY','FILES_MCP_KEY'
foreach ($key in $required) {
    $line = $envLines | Where-Object { $_ -match "^\s*$([regex]::Escape($key))\s*=" } | Select-Object -Last 1
    if (-not $line) { throw "Missing $key in .env" }
    $value = ($line -split '=',2)[1].Trim().Trim('"').Trim("'")
    if (-not $value -or $value -match '^(GENERATE_|SET_|CHANGE_ME)') { throw "Set a real value for $key in .env before continuing." }
}
& icacls $script:HermesEnvFile /inheritance:r /grant:r "${env:USERNAME}:(R,W)" *> $null
Invoke-Compose config --quiet

Write-Host 'Ensure sandbox mount directories exist on the Podman VM...' -ForegroundColor Cyan
& podman machine ssh -- sudo mkdir -p /opt/data/skills /opt/data/cache/documents /opt/data/cache/images /opt/data/cache/audio /opt/data/cache/videos /opt/data/cache/screenshots /opt/data/cache/web /opt/data/cache/delegation /opt/data/cache/spillover /opt/data/cache/generated /opt/data/images /opt/data/attachments /opt/data/composer-pastes
& podman machine ssh -- sudo chmod -R 777 /opt/data

Write-Host 'Building custom images (configuration is baked into images; no host bind mounts)...' -ForegroundColor Cyan
if ($SkipPull) { Invoke-Compose build } else { Invoke-Compose build --pull }
Write-Host 'Starting services...' -ForegroundColor Cyan
Remove-HostFwd
Invoke-Compose up -d
Write-Host 'Waiting for dashboard (up to 120 seconds)...'
$deadline = (Get-Date).AddSeconds(120); $up = $false
while ((Get-Date) -lt $deadline) {
    try { $r = Invoke-WebRequest -Uri 'http://127.0.0.1:9119' -SkipHttpErrorCheck -MaximumRedirection 0 -TimeoutSec 5; if ([int]$r.StatusCode -in 200,301,302,401) { $up = $true; break } } catch {}
    Start-Sleep -Seconds 3
}
if ($up) {
    Write-Host 'Hermes dashboard responded.' -ForegroundColor Green
    Write-Host 'Dashboard: http://localhost:9119'
    Write-Host 'API:       http://localhost:8642'
    Write-Host 'Credentials are in O:\hermes\.env; do not share that file.'
} else { Write-Warning 'Dashboard did not respond within 120 seconds. Inspect: podman compose --env-file O:\hermes\.env logs --tail 150 hermes' }
Write-Host 'If the Hermes volume already existed, push the new config: .\scripts\Sync-Config.ps1 -Push'
Write-Host 'Run .\scripts\Status.ps1, then .\scripts\Test-Hermes.ps1 for tool/MCP connectivity checks.'
