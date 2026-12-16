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
& "$PSScriptRoot\Preflight.ps1"
if ($LASTEXITCODE -ne 0) { throw 'Preflight failed. Do not deploy until all FAIL items are resolved.' }

# Check for .env in the project root
if (-not (Test-Path -LiteralPath $script:HermesEnvFile)) {
    $examplePath = Join-Path (Split-Path -Parent $PSScriptRoot) '.env.example'
    if (-not (Test-Path -LiteralPath $examplePath)) {
        throw "Neither .env nor .env.example found in the project root."
    }

    $envText = Get-Content -LiteralPath $examplePath -Raw
    $envText = $envText.Replace('GENERATE_DASHBOARD_PASSWORD', (New-Secret 24))
    $envText = $envText.Replace('GENERATE_DASHBOARD_SECRET', (New-Secret 32))
    $envText = $envText.Replace('GENERATE_API_KEY', (New-Secret 32))
    $envText = $envText.Replace('GENERATE_SEARXNG_SECRET', (New-Secret 32))

    Set-Content -LiteralPath $script:HermesEnvFile -Value $envText -Encoding ascii -NoNewline
    Write-Warning "Created .env in the project root. Set OBSIDIAN_API_KEY and FILES_MCP_KEY in it, then re-run this script."
    return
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

$configPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'config.yaml'
if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
    throw "Required config.yaml not found at $configPath."
}

Write-Host 'Ensure sandbox mount directories exist on the Podman VM...' -ForegroundColor Cyan
& podman machine ssh -- sudo mkdir -p /opt/data/skills /opt/data/cache/documents /opt/data/cache/images /opt/data/cache/audio /opt/data/cache/videos /opt/data/cache/screenshots /opt/data/cache/web /opt/data/cache/delegation /opt/data/cache/spillover /opt/data/cache/pruned /opt/data/cache/generated /opt/data/images /opt/data/attachments /opt/data/composer-pastes
& podman machine ssh -- sudo chmod -R 777 /opt/data

Write-Host 'Building custom images (configuration is baked into images; no host bind mounts)...' -ForegroundColor Cyan
if ($SkipPull) { Invoke-Compose build } else { Invoke-Compose build --pull }

Write-Host 'Seeding required config.yaml into hermes-data volume...' -ForegroundColor Cyan
foreach ($v in 'hermes-data','hermes-workspace') { if (-not (Test-VolumeExists $v)) { Invoke-Podman volume create $v | Out-Null } }
Invoke-Podman run --rm -v 'hermes-data:/v' $script:Alpine sh -c 'if [ -f /v/config.yaml ]; then cp -p /v/config.yaml /v/config.yaml.prev; fi' | Out-Null
$helper = 'hermes-init-sync-' + [guid]::NewGuid().ToString('N').Substring(0,8)
Invoke-Podman create --name $helper -v 'hermes-data:/v' $script:Alpine sleep 600 | Out-Null
try {
    Invoke-Podman start $helper | Out-Null
    Invoke-Podman cp $configPath "${helper}:/tmp/config.yaml" | Out-Null
    Invoke-Podman exec $helper sh -c 'cp /tmp/config.yaml /v/config.yaml && chown 10000:10000 /v/config.yaml' | Out-Null
} finally { & podman rm -f $helper *> $null }
Write-Host 'Seeded config.yaml into hermes-data.' -ForegroundColor Green

Write-Host 'Starting services...' -ForegroundColor Cyan
Remove-HostFwd
Invoke-Compose up -d

Write-Host 'Waiting for Hermes Web (up to 120 seconds)...'
$deadline = (Get-Date).AddSeconds(120); $up = $false
while ((Get-Date) -lt $deadline) {
    try { $r = Invoke-WebRequest -Uri 'http://127.0.0.1:9120' -SkipHttpErrorCheck -TimeoutSec 5; if ([int]$r.StatusCode -in 200,401) { $up = $true; break } } catch {}
    Start-Sleep -Seconds 3
}
if ($up) {
    Write-Host 'Hermes Web responded.' -ForegroundColor Green
    Write-Host 'Hermes Web: http://localhost:9120'
    Write-Host 'API:       http://localhost:8642'
    Write-Host 'Credentials are in .env (project root); do not share that file.'
} else { Write-Warning 'Hermes Web did not respond within 120 seconds. Inspect: podman compose logs --tail 150 hermes' }
Write-Host 'Run .\scripts\Status.ps1, then .\scripts\Test-Hermes.ps1 for tool/MCP connectivity checks.'
