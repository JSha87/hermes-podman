#Requires -Version 7.0
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$Force,
    [switch]$KeepVolumes,
    [switch]$KeepImages,
    [switch]$SkipBackup,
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
& podman info *> $null
if ($LASTEXITCODE -ne 0) { throw 'podman is not reachable (is the machine running?).' }

if (-not $Force -and -not $DryRun) {
    Write-Host ''
    Write-Host 'This will DESTROY the following:' -ForegroundColor Red
    Write-Host '  • All containers whose name starts with "hermes" or ends with "_hermes" (incl. UUID-prefixed & sandboxes)'
    Write-Host '  • Network hermes-agent-net'
    if (-not $KeepVolumes) {
        Write-Host '  • Volumes hermes-data, hermes-workspace  (DATA LOSS)' -ForegroundColor Red
        Write-Host '  • Sandbox bind-mount directories at /opt/data inside the Podman VM' -ForegroundColor Yellow
    }
    if (-not $KeepImages)  { Write-Host '  • Images localhost/hermes-agent:local, localhost/hermes-searxng:local (and any hermes* tags)' }
    Write-Host "  • Placeholder FIRECRAWL_API_KEY line in $EnvPath" -ForegroundColor Yellow
    Write-Host ''
    if ($SkipBackup -and -not $KeepVolumes) { Warn 'Volume backups are DISABLED (-SkipBackup)' }
    elseif (-not $KeepVolumes)              { Write-Host "  Backups will be written to: $BackupRoot" -ForegroundColor Green }
    Write-Host ''
    $answer = Read-Host 'Type exactly TEARDOWN to proceed'
    if ($answer -cne 'TEARDOWN') { throw 'Aborted.' }
}

$vols   = @('hermes-data','hermes-workspace')
$images = @('localhost/hermes-agent:local','localhost/hermes-searxng:local')

if (-not $KeepVolumes -and -not $SkipBackup) {
    Log 'Backing up volumes'
    if (-not $DryRun) { New-Item -ItemType Directory -Force -Path $BackupRoot | Out-Null }
    $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
    foreach ($v in $vols) {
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

Log 'Removing hermes containers'
$byName  = @(podman ps -a --format '{{.Names}}' | Where-Object { $_ -like 'hermes*' -or $_ -like '*_hermes' })
$byLabel = @(podman ps -a --filter 'label=com.docker.compose.project=hermes' --format '{{.Names}}')
$byImage = @(podman ps -a --filter 'ancestor=docker.io/nikolaik/python-nodejs:python3.11-nodejs20' --format '{{.Names}}')
$names   = @($byName + $byLabel + $byImage | Sort-Object -Unique)
if ($names.Count -eq 0) { Skip 'none found' }
foreach ($n in ($names | Where-Object { $_ -match 'host-fwd' })) { Write-Host "  rm -f $n (dependency)"; Run-Podman -PodmanArgs @('rm','-f',$n) -AllowFail | Out-Null }
foreach ($n in ($names | Where-Object { $_ -notmatch 'host-fwd' })) { Write-Host "  rm -f $n"; Run-Podman -PodmanArgs @('rm','-f',$n) -AllowFail | Out-Null }
Ok "$($names.Count) container(s) removed"

Log 'Removing network hermes-agent-net'
Run-Podman -PodmanArgs @('network','rm','--force','hermes-agent-net') -AllowFail | Out-Null
Ok 'network removed'

if (-not $KeepVolumes) {
    Log 'Removing volumes'
    foreach ($v in $vols) { Run-Podman -PodmanArgs @('volume','rm','--force',$v) -AllowFail | Out-Null }
    Ok 'volumes removed'

    Log 'Cleaning /opt/data inside Podman VM'
    if (-not $DryRun) {
        & podman machine ssh -- sudo rm -rf /opt/data *> $null
        Ok '/opt/data removed from VM'
    } else { Skip '[dry-run] sudo rm -rf /opt/data in VM' }
} else { Skip 'volumes kept (-KeepVolumes)' }

if (-not $KeepImages) {
    Log 'Removing locally built images'
    $extraHermesImgs = @(podman images --format '{{.Repository}}:{{.Tag}}' | Where-Object { $_ -match 'hermes' -and $_ -notin $images })
    foreach ($img in (@($images + $extraHermesImgs) | Sort-Object -Unique)) {
        Run-Podman -PodmanArgs @('rmi','--force',$img) -AllowFail | Out-Null
    }
    Ok 'images removed'
} else { Skip 'images kept (-KeepImages)' }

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

Log 'Pruning dangling images / unused networks'
Run-Podman -PodmanArgs @('image','prune','--force')   -AllowFail | Out-Null
Run-Podman -PodmanArgs @('network','prune','--force') -AllowFail | Out-Null
Ok 'pruned'

Write-Host ''
Log 'Current state'
Write-Host 'Containers:' -ForegroundColor Cyan
podman ps -a --format '  {{.Names}}  {{.Status}}'
Write-Host 'Volumes:' -ForegroundColor Cyan
podman volume ls --format '  {{.Name}}'
Write-Host 'Hermes images:' -ForegroundColor Cyan
$imgs = podman images --format '  {{.Repository}}:{{.Tag}}  {{.ID}}' | Select-String hermes
if ($imgs) { $imgs } else { '  (none)' }

Write-Host ''
Log 'Next steps to rebuild cleanly'
Write-Host '  1. Edit .env — set a REAL FIRECRAWL key, or leave the var out entirely'
Write-Host '  2. .\scripts\Initialize.ps1     (seeds config.yaml into the fresh volume)'
Write-Host '  3. .\scripts\Update.ps1         (build + up)'
Write-Host '  4. .\scripts\Sync-Config.ps1 -Push  (only if you edited config.yaml post-init)'
