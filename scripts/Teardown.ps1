#Requires -Version 7.0
<#
.SYNOPSIS
  Destructive teardown of the Hermes stack.
.DESCRIPTION
  Removes:
    • All hermes* containers (including sandboxes via labels/ancestor, and UUID-prefixed)
    • All hermes-* volumes (unless -KeepVolumes)
    • hermes-agent-net and any hermes-* network
    • All hermes* images (localhost builds, base images, sandbox image, plugin cache)
    • Hermes-stack base images (alpine, socat, searxng) unless -KeepBaseImages
    • /opt/data and /tmp/hermes-* inside the Podman VM (unless -KeepVolumes)
    • Podman build cache
    • Placeholder FIRECRAWL_API_KEY line in .env
    • Optionally the Podman machine itself with -NukeMachine
  Backups of hermes-data and hermes-workspace are written unless -SkipBackup or -KeepVolumes.
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$Force,
    [switch]$KeepVolumes,
    [switch]$KeepImages,
    [switch]$KeepBaseImages,
    [switch]$SkipBackup,
    [switch]$NukeMachine,
    [string]$BackupRoot = (Join-Path (Split-Path -Parent $PSScriptRoot) 'backups'),
    [string]$EnvPath    = (Join-Path (Split-Path -Parent $PSScriptRoot) '.env')
)

$ErrorActionPreference = 'Stop'

function Log  { param($m,[ConsoleColor]$c='Cyan'); Write-Host "==> $m" -ForegroundColor $c }
function Ok   { param($m) Write-Host "  ✓ $m" -ForegroundColor Green }
function Skip { param($m) Write-Host "  - $m" -ForegroundColor DarkGray }
function Warn { param($m) Write-Host "  ! $m" -ForegroundColor Yellow }

function Run-Podman {
    param([string[]]$PodmanArgs, [switch]$AllowFail)
    if ($DryRun) { Skip "[dry-run] podman $($PodmanArgs -join ' ')"; return 0 }
    & podman @PodmanArgs | Out-Host
    $rc = $LASTEXITCODE
    if ($rc -ne 0 -and -not $AllowFail) { throw "podman $($PodmanArgs -join ' ') failed (exit $rc)" }
    return $rc
}

if (-not (Get-Command podman -ErrorAction SilentlyContinue)) { throw 'podman not found in PATH.' }

if ($NukeMachine) {
    if (-not $Force -and -not $DryRun) {
        Write-Host ''
        Write-Host 'NukeMachine ENABLED — this will also destroy the Podman VM (podman-machine-default),' -ForegroundColor Red
        Write-Host 'its disk image (100+ GB), and any other pods/volumes/images on that VM.' -ForegroundColor Red
        Write-Host 'Only proceed if this is a dedicated Hermes machine.' -ForegroundColor Red
        Write-Host ''
        $a = Read-Host 'Type exactly NUKE-MACHINE to proceed'
        if ($a -cne 'NUKE-MACHINE') { throw 'Aborted.' }
    }
} else {
    & podman info *> $null
    if ($LASTEXITCODE -ne 0) { throw 'podman is not reachable (is the machine running?).' }
}

if (-not $Force -and -not $DryRun) {
    Write-Host ''
    Write-Host 'This will DESTROY the following:' -ForegroundColor Red
    Write-Host '  • All containers: hermes*, *_hermes, hermes-init, hermes-searxng, hermes-host-fwd, sandboxes (hermes-agent=1 label / hermes-sandbox:desktop ancestor)'
    Write-Host '  • Networks: hermes-agent-net and any hermes-* network'
    if (-not $KeepVolumes) {
        Write-Host '  • Volumes: hermes-data, hermes-workspace, and any hermes-* volume (DATA LOSS)' -ForegroundColor Red
        Write-Host '  • VM-side data: /opt/data and /tmp/hermes-*' -ForegroundColor Yellow
    }
    if (-not $KeepImages) {
        Write-Host '  • Images: all hermes* (localhost builds, docker.io/nousresearch/hermes-*, sandbox)' -ForegroundColor Yellow
        if (-not $KeepBaseImages) {
            Write-Host '  • Base images: alpine:latest, alpine:3.22, alpine/socat:1.8.0.3, searxng/searxng:latest' -ForegroundColor Yellow
        }
    }
    Write-Host '  • Podman build cache and dangling images/networks'
    Write-Host "  • Placeholder FIRECRAWL_API_KEY line in $EnvPath" -ForegroundColor Yellow
    if ($NukeMachine) { Write-Host '  • THE ENTIRE PODMAN VM (podman-machine-default)' -ForegroundColor Red }
    Write-Host ''
    if ($SkipBackup -and -not $KeepVolumes) { Warn 'Volume backups are DISABLED (-SkipBackup)' }
    elseif (-not $KeepVolumes)              { Write-Host "  Backups will be written to: $BackupRoot" -ForegroundColor Green }
    Write-Host ''
    $answer = Read-Host 'Type exactly TEARDOWN to proceed'
    if ($answer -cne 'TEARDOWN') { throw 'Aborted.' }
}

$fixedVols   = @('hermes-data','hermes-workspace')
$fixedImgs   = @('localhost/hermes-agent:local','localhost/hermes-searxng:local')
$baseImgs    = @(
    'docker.io/library/alpine:latest',
    'docker.io/library/alpine:3.22',
    'docker.io/alpine/socat:1.8.0.3',
    'docker.io/searxng/searxng:latest'
)
$hermesBaseImgs = @(
    'docker.io/nousresearch/hermes-agent:latest',
    'docker.io/nousresearch/hermes-sandbox:desktop'
)

# ---------------------------------------------------------------------------
Log 'Pre-flight snapshot'
# ---------------------------------------------------------------------------
$allVolsBefore = @(& podman volume ls --format '{{.Name}}' 2>$null)
$hermesVolsBefore = @($allVolsBefore | Where-Object { $_ -like 'hermes-*' -or $_ -like 'hermes_*' })
if ($hermesVolsBefore) { Ok "Hermes volumes detected: $($hermesVolsBefore -join ', ')" } else { Skip 'no hermes volumes' }

$allImgsBefore = @(& podman images --format '{{.Repository}}:{{.Tag}}' 2>$null)
$hermesImgsBefore = @($allImgsBefore | Where-Object { $_ -match 'hermes' })
if ($hermesImgsBefore) { Ok "Hermes images detected: $($hermesImgsBefore -join ', ')" } else { Skip 'no hermes images' }

# ---------------------------------------------------------------------------
if (-not $KeepVolumes -and -not $SkipBackup) {
    Log 'Backing up volumes'
    if (-not $DryRun) { New-Item -ItemType Directory -Force -Path $BackupRoot | Out-Null }
    $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
    foreach ($v in ($fixedVols + $hermesVolsBefore | Select-Object -Unique)) {
        & podman volume inspect $v *> $null
        if ($LASTEXITCODE -ne 0) { Skip "$v (does not exist)"; continue }
        $dest = Join-Path $BackupRoot "$v-$ts.tar.gz"
        if ($DryRun) { Skip "[dry-run] $v -> $dest"; continue }
        Write-Host "  $v -> $dest"
        $p = Start-Process -FilePath 'podman' -NoNewWindow -Wait -PassThru `
            -ArgumentList @('run','--rm','--userns=keep-id','-v',"${v}:/v:ro",'docker.io/library/alpine:latest','tar','--exclude=*.sock','-czf','-','-C','/v','.') `
            -RedirectStandardOutput $dest
        if ($p.ExitCode -notin 0,1) { throw "Backup of $v failed (exit $($p.ExitCode))" }
        & tar -tzf $dest *> $null
        if ($LASTEXITCODE -ne 0) { throw "Backup of $v failed verification (tar -tzf)" }
        (Get-FileHash -Algorithm SHA256 -LiteralPath $dest).Hash | Set-Content "$dest.sha256" -Encoding ascii
        Ok "$v ($([math]::Round((Get-Item $dest).Length/1MB,2)) MB, sha256 written)"
    }
} else {
    Skip 'volume backups skipped'
}

# ---------------------------------------------------------------------------
Log 'Removing all hermes containers (comprehensive)'
# ---------------------------------------------------------------------------
$byName     = @(podman ps -a --format '{{.Names}}' 2>$null | Where-Object { $_ -like 'hermes*' -or $_ -like '*_hermes' -or $_ -like 'hermes_*' })
$byCompose  = @(podman ps -a --filter 'label=com.docker.compose.project=hermes' --format '{{.Names}}' 2>$null)
$byAgent    = @(podman ps -a --filter 'label=hermes-agent=1' --format '{{.Names}}' 2>$null)
$bySandbox  = @(podman ps -a --filter 'label=hermes-sandbox=1' --format '{{.Names}}' 2>$null)
$byAnc1     = @(podman ps -a --filter 'ancestor=nousresearch/hermes-sandbox:desktop' --format '{{.Names}}' 2>$null)
$byAnc2     = @(podman ps -a --filter 'ancestor=docker.io/nousresearch/hermes-sandbox:desktop' --format '{{.Names}}' 2>$null)
$byOldAnc   = @(podman ps -a --filter 'ancestor=docker.io/nikolaik/python-nodejs:python3.11-nodejs20' --format '{{.Names}}' 2>$null)

$names = @($byName + $byCompose + $byAgent + $bySandbox + $byAnc1 + $byAnc2 + $byOldAnc | Where-Object { $_ } | Sort-Object -Unique)
if ($names.Count -eq 0) { Skip 'no hermes containers found' }

# host-fwd first: it depends on hermes' netns
foreach ($n in ($names | Where-Object { $_ -match 'host-fwd' })) {
    Write-Host "  rm -f $n (dependency)"
    Run-Podman -PodmanArgs @('rm','-f','--depend',$n) -AllowFail | Out-Null
}
foreach ($n in ($names | Where-Object { $_ -notmatch 'host-fwd' })) {
    Write-Host "  rm -f $n"
    Run-Podman -PodmanArgs @('rm','-f','--depend',$n) -AllowFail | Out-Null
}
if ($names.Count -gt 0) { Ok "$($names.Count) container(s) removed" }

# Catch any stragglers by label
$leftover = @(podman ps -a --filter 'label=com.docker.compose.project=hermes' --format '{{.Names}}' 2>$null)
foreach ($n in $leftover) {
    Write-Host "  rm -f $n (leftover)"
    Run-Podman -PodmanArgs @('rm','-f','--depend',$n) -AllowFail | Out-Null
}

# ---------------------------------------------------------------------------
Log 'Removing hermes networks'
# ---------------------------------------------------------------------------
$allNets = @(podman network ls --format '{{.Name}}' 2>$null)
$hermesNets = @($allNets | Where-Object { $_ -like 'hermes*' -or $_ -eq 'hermes-agent-net' })
foreach ($net in $hermesNets) {
    Write-Host "  network rm -f $net"
    Run-Podman -PodmanArgs @('network','rm','--force',$net) -AllowFail | Out-Null
}
if ($hermesNets.Count -eq 0) { Skip 'no hermes networks found' } else { Ok "$($hermesNets.Count) network(s) removed" }

# ---------------------------------------------------------------------------
if (-not $KeepVolumes) {
    Log 'Removing all hermes volumes'
    $allVols = @(podman volume ls --format '{{.Name}}' 2>$null)
    $targetVols = @($allVols | Where-Object { $_ -like 'hermes*' -or $_ -like 'hermes_*' })
    if ($targetVols.Count -eq 0) { Skip 'no hermes volumes found' }
    foreach ($v in $targetVols) {
        Write-Host "  volume rm -f $v"
        Run-Podman -PodmanArgs @('volume','rm','--force',$v) -AllowFail | Out-Null
    }
    if ($targetVols.Count -gt 0) { Ok "$($targetVols.Count) volume(s) removed" }

    Log 'Cleaning VM-side sandbox data'
    if (-not $DryRun) {
        & podman machine ssh -- sudo rm -rf /opt/data *> $null
        Ok '/opt/data removed from VM'
        & podman machine ssh -- sh -c 'rm -rf /tmp/hermes-* /tmp/hermes-stt-* /tmp/hermes-tts-* 2>/dev/null || true' *> $null
        Ok '/tmp/hermes-* removed from VM'
    } else {
        Skip '[dry-run] sudo rm -rf /opt/data in VM'
        Skip '[dry-run] rm -rf /tmp/hermes-* in VM'
    }
} else {
    Skip 'volumes and VM-side /opt/data kept (-KeepVolumes)'
}

# ---------------------------------------------------------------------------
if (-not $KeepImages) {
    Log 'Removing hermes images (localhost builds + base + sandbox)'
    $allImgs = @(podman images --format '{{.Repository}}:{{.Tag}}' 2>$null)
    $hermesImgs = @($allImgs | Where-Object { $_ -match 'hermes' })
    $targetImgs = @($fixedImgs + $hermesImgs + $hermesBaseImgs | Select-Object -Unique)
    foreach ($img in $targetImgs) {
        Write-Host "  rmi -f $img"
        Run-Podman -PodmanArgs @('rmi','--force',$img) -AllowFail | Out-Null
    }
    if ($targetImgs.Count -gt 0) { Ok "$($targetImgs.Count) image(s) removed" } else { Skip 'no hermes images found' }

    if (-not $KeepBaseImages) {
        Log 'Removing Hermes-stack base images (alpine, socat, searxng)'
        foreach ($img in $baseImgs) {
            Write-Host "  rmi -f $img"
            Run-Podman -PodmanArgs @('rmi','--force',$img) -AllowFail | Out-Null
        }
        Ok 'base images removed'
    } else {
        Skip 'base images kept (-KeepBaseImages)'
    }
} else {
    Skip 'images kept (-KeepImages)'
}

# ---------------------------------------------------------------------------
if (Test-Path -LiteralPath $EnvPath) {
    Log "Scrubbing placeholder from $EnvPath"
    $envBackup = "$EnvPath.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    if (-not $DryRun) {
        Copy-Item -LiteralPath $EnvPath -Destination $envBackup -Force
        $lines = Get-Content -LiteralPath $EnvPath
        $clean = $lines | Where-Object { $_ -notmatch '^\s*FIRECRAWL_API_KEY\s*=\s*(fc-yourkeyhere)?\s*$' }
        $clean | Set-Content -LiteralPath $EnvPath -Encoding utf8NoBOM
        Ok "backed up to $envBackup; placeholder line removed (real keys preserved)"
    } else { Skip "[dry-run] would back up to $envBackup and scrub placeholder" }
} else { Skip "$EnvPath not found" }

# ---------------------------------------------------------------------------
Log 'Pruning build cache, dangling images, unused networks, anonymous volumes'
Run-Podman -PodmanArgs @('builder','prune','--force')       -AllowFail | Out-Null
Run-Podman -PodmanArgs @('image','prune','--force','--all') -AllowFail | Out-Null
Run-Podman -PodmanArgs @('network','prune','--force')       -AllowFail | Out-Null
if (-not $KeepVolumes) {
    Run-Podman -PodmanArgs @('volume','prune','--force')    -AllowFail | Out-Null
}
Ok 'pruned'

# ---------------------------------------------------------------------------
if ($NukeMachine) {
    Log 'Nuking Podman machine (podman-machine-default)'
    if (-not $DryRun) {
        & podman machine stop *> $null
        & podman machine rm -f podman-machine-default *> $null
        Ok 'podman machine removed'
        Remove-Item -Force -ErrorAction SilentlyContinue "$env:TEMP\podman\podman-machine-default-api.sock"
        Remove-Item -Force -ErrorAction SilentlyContinue "$env:TEMP\podman\podman-machine-default*"
        Ok 'podman socket artifacts cleaned from %TEMP%\podman'
    } else {
        Skip '[dry-run] podman machine stop; podman machine rm -f podman-machine-default'
    }
}

# ---------------------------------------------------------------------------
Log 'Post-teardown verification'
$residuals = @()

$c = @(& podman ps -a --format '{{.Names}}' 2>$null | Where-Object { $_ -like 'hermes*' -or $_ -like '*_hermes' -or $_ -like 'hermes_*' })
if ($c.Count) { $residuals += "Containers still present: $($c -join ', ')" }

$v = @(& podman volume ls --format '{{.Name}}' 2>$null | Where-Object { $_ -like 'hermes*' -or $_ -like 'hermes_*' })
if ($v.Count -and -not $KeepVolumes) { $residuals += "Volumes still present: $($v -join ', ')" }

$i = @(& podman images --format '{{.Repository}}:{{.Tag}}' 2>$null | Where-Object { $_ -match 'hermes' })
if ($i.Count -and -not $KeepImages) { $residuals += "Hermes images still present: $($i -join ', ')" }

$n = @(& podman network ls --format '{{.Name}}' 2>$null | Where-Object { $_ -like 'hermes*' })
if ($n.Count) { $residuals += "Networks still present: $($n -join ', ')" }

if ($residuals.Count -eq 0) {
    Ok 'No residual hermes containers, volumes, images, or networks'
} else {
    foreach ($r in $residuals) { Warn $r }
}

Write-Host ''
Log 'Current state'
Write-Host 'Containers:' -ForegroundColor Cyan
podman ps -a --format '  {{.Names}}  {{.Status}}' 2>$null
Write-Host 'Volumes:' -ForegroundColor Cyan
podman volume ls --format '  {{.Name}}' 2>$null
Write-Host 'Images (hermes-related):' -ForegroundColor Cyan
$imgs = podman images --format '  {{.Repository}}:{{.Tag}}  {{.ID}}' 2>$null | Select-String hermes
if ($imgs) { $imgs } else { '  (none)' }

Write-Host ''
Log 'Next steps to rebuild cleanly'
Write-Host '  1. Edit .env — set real secrets (API_SERVER_KEY, dashboard password/secret, SEARXNG_SECRET,'
Write-Host '     OBSIDIAN_API_KEY, FILES_MCP_KEY). FIRECRAWL_API_KEY is optional.'
Write-Host '  2. Ensure host services are running: Ollama on 127.0.0.1:11434, and (optionally) Obsidian REST API'
Write-Host '     on 127.0.0.1:27124 + files MCP on 8090 + inbox MCP on 8091.'
Write-Host '  3. Ensure Ollama models are pulled: qwen3.5:9b, qwen3-embedding:0.6b, qwen2.5vl:7b, gpt-oss:20b.'
Write-Host '  4. .\scripts\Initialize.ps1     (build + seed + start)'
Write-Host '  5. .\scripts\Test-Hermes.ps1    (full end-to-end validation, ~88 checks)'
Write-Host ''
if ($NukeMachine) {
    Write-Host '  Podman machine was nuked — re-run the "Prerequisite 2: Podman" steps in the README' -ForegroundColor Yellow
    Write-Host '  before Initialize.ps1.' -ForegroundColor Yellow
}
