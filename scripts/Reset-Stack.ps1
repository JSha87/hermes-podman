#Requires -Version 7.0
<#
.SYNOPSIS
  Complete teardown and clean rebuild of the Hermes stack. Volumes are NEVER touched.
.DESCRIPTION
  Removes, in dependency order: host-fwd sidecar, hermes (including UUID-prefixed variants),
  hermes-init, hermes-searxng, any Hermes sandbox containers, the compose network, and the two
  locally built images. Then rebuilds with --no-cache, starts the stack, pushes config.yaml into
  the hermes-data volume and runs the connectivity checks.
  Kept: hermes-data and hermes-workspace volumes.
#>
[CmdletBinding()]
param(
    [switch]$Backup,
    [switch]$Pull,
    [switch]$SkipSync,
    [switch]$SkipTest,
    [switch]$Force
)
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)
. "$PSScriptRoot\_common.ps1"

function Step([string]$m) { Write-Host "`n== $m ==" -ForegroundColor Cyan }
function Quiet([scriptblock]$b) { try { & $b *> $null } catch { } }

Assert-DeploymentPrerequisites

Write-Host @"

This will REMOVE the Hermes containers, sandbox containers, the compose network and the locally built images,
then rebuild everything from scratch (--no-cache).
Volumes hermes-data and hermes-workspace are kept.
"@ -ForegroundColor Yellow
if (-not $Force) {
    $a = Read-Host "Type YES to continue"
    if ($a -cne 'YES') { Write-Host 'Aborted.'; return }
}

Step 'searxng/settings.yml engines removed from defaults'
$st = Get-Content -LiteralPath 'searxng\settings.yml' -Raw
if ($st -match '(?s)remove:\s*(?<list>(?:\s*-\s*\S+[^\n]*\n)+)') { $Matches['list'].TrimEnd() | Write-Host } else { Write-Warning 'No engines.remove list found.' }

if ($Backup) { Step 'Backup'; & "$PSScriptRoot\Backup.ps1" }

Step 'Ensure sandbox mount directories exist on the Podman VM'
Invoke-Podman machine ssh -- sudo mkdir -p /opt/data/skills /opt/data/cache/documents /opt/data/cache/images /opt/data/cache/audio /opt/data/cache/videos /opt/data/cache/screenshots /opt/data/cache/web /opt/data/cache/delegation /opt/data/cache/spillover /opt/data/cache/generated /opt/data/images /opt/data/attachments /opt/data/composer-pastes
Invoke-Podman machine ssh -- sudo chmod -R 777 /opt/data

Step 'Stop and remove containers (dependency order)'

# 1. host-fwd FIRST so nothing depends on hermes
Quiet { & podman rm -f hermes-host-fwd }

# 2. Belt-and-braces: remove every container labelled with this compose project (catches UUID-prefixed)
$byLabel = @(& podman ps -a --filter 'label=com.docker.compose.project=hermes' --format '{{.Names}}' 2>$null)
foreach ($c in $byLabel) { Quiet { & podman rm -f --depend $c }; if ($c) { Write-Host "  removed $c" } }

# 3. Explicit UUID-prefixed hermes leftovers
$stale = @(& podman ps -a --format '{{.Names}}' 2>$null | Where-Object { $_ -match '^[0-9a-f]+_hermes$' })
foreach ($s in $stale) { Quiet { & podman rm -f --depend $s }; Write-Host "  removed stale $s" }

# 4. Standard names via compose down + direct removal
Quiet { Invoke-Compose down --remove-orphans }
foreach ($c in 'hermes','hermes-init','hermes-searxng') {
    Quiet { & podman rm -f --depend $c }
    Write-Host "  removed $c (if it existed)"
}

# 5. Sandbox containers created through the Podman socket
$sandboxes = @(& podman ps -a --filter 'label=hermes-agent=1' --format '{{.ID}}' 2>$null)
foreach ($id in $sandboxes) { if ($id) { Quiet { & podman rm -f $id }; Write-Host "  removed sandbox $id" } }

Step 'Remove network and locally built images'
Quiet { & podman network rm -f hermes-agent-net }
Quiet { & podman rmi -f localhost/hermes-agent:local localhost/hermes-searxng:local }

$left = @(& podman ps -a --format '{{.Names}}' 2>$null |
          Where-Object { $_ -match '^hermes' -or $_ -match '_hermes$' })
if ($left.Count) { throw "These containers are still present: $($left -join ', '). Re-run: podman rm -f --depend <name>" }
Write-Host 'Clean. Volumes kept:' -ForegroundColor Green
& podman volume ls --format '{{.Name}}' | Where-Object { $_ -like 'hermes-*' } | ForEach-Object { "  $_" }

Step 'Build images (--no-cache)'
if ($Pull) { Invoke-Compose build --no-cache --pull } else { Invoke-Compose build --no-cache }

Step 'Start stack'
try {
    Invoke-Compose up -d
    $actual = Get-HermesContainer
    if ($actual -ne 'hermes') {
        throw "Container is not named 'hermes' after up (got '$actual'). Aborting before config push."
    }
} catch {
    Write-Host "`nStartup failed. SearXNG logs:" -ForegroundColor Red
    & podman logs hermes-searxng --tail 40 2>&1
    Write-Host "`nhermes-init logs:" -ForegroundColor Red
    & podman logs hermes-init --tail 40 2>&1
    throw
}

Step 'Wait for Hermes dashboard (up to 120 s)'
$up = $false; $deadline = (Get-Date).AddSeconds(120)
while ((Get-Date) -lt $deadline) {
    try { $r = Invoke-WebRequest -Uri 'http://127.0.0.1:9119' -SkipHttpErrorCheck -MaximumRedirection 0 -TimeoutSec 5; if ([int]$r.StatusCode -in 200,301,302,401) { $up = $true; break } } catch {}
    Start-Sleep -Seconds 3
}
if ($up) { Write-Host 'Dashboard responded.' -ForegroundColor Green } else { Write-Warning 'Dashboard did not respond in 120 s. Check: podman logs hermes --tail 100' }

if (-not $SkipSync) { Step 'Push config.yaml into the hermes-data volume'; & "$PSScriptRoot\Sync-Config.ps1" -Push }

Step 'Verify SearXNG settings inside the running container'
& podman exec hermes-searxng sh -c 'grep -n -A8 "remove" /etc/searxng/settings.yml'

if (-not $SkipTest) { Step 'Connectivity checks'; & "$PSScriptRoot\Test-Hermes.ps1" }
Write-Host "`nReset complete." -ForegroundColor Green
