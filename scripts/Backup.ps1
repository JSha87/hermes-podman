#Requires -Version 7.0
[CmdletBinding()]
param([string]$Destination = $(if ($env:HERMES_BACKUP_DIR) { $env:HERMES_BACKUP_DIR } else { Join-Path (Split-Path -Parent $PSScriptRoot) 'backups' }), [switch]$IncludeEnv)
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)
. "$PSScriptRoot\_common.ps1"
Assert-DeploymentPrerequisites
New-Item -ItemType Directory -Force -Path $Destination | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$hermes = Get-HermesContainer
$wasRunning = $hermes -and (Test-ContainerRunning $hermes)
function Compress-Gzip([string]$Source,[string]$Target) {
    $input = [IO.File]::OpenRead($Source)
    try { $output = [IO.File]::Create($Target); try { $gz = [IO.Compression.GZipStream]::new($output,[IO.Compression.CompressionLevel]::Optimal); try { $input.CopyTo($gz) } finally { $gz.Dispose() } } finally { $output.Dispose() } } finally { $input.Dispose() }
}
try {
    if ($wasRunning) { Invoke-Podman stop $hermes | Out-Null }
    foreach ($volume in 'hermes-data','hermes-workspace') {
        if (-not (Test-VolumeExists $volume)) { throw "Required volume missing: $volume" }
        $tar = Join-Path $Destination "$volume-$stamp.tar"
        $gz = "$tar.gz"
        Invoke-Podman volume export $volume --output $tar | Out-Null
        if (-not (Test-Path -LiteralPath $tar) -or (Get-Item -LiteralPath $tar).Length -eq 0) { throw "Volume export failed: $volume" }
        Compress-Gzip $tar $gz; Remove-Item -LiteralPath $tar -Force
        & tar.exe -tzf $gz *> $null
        if ($LASTEXITCODE -ne 0) { throw "Archive verification failed: $gz" }
        $hash = (Get-FileHash -LiteralPath $gz -Algorithm SHA256).Hash
        Set-Content -LiteralPath "$gz.sha256" -Value "$hash  $(Split-Path $gz -Leaf)" -Encoding ascii
        Write-Host "Created and verified $gz" -ForegroundColor Green
    }
    if ($IncludeEnv) { Copy-Item -LiteralPath $script:HermesEnvFile -Destination (Join-Path $Destination "env-$stamp.bak"); Write-Warning 'Backup contains secrets; protect it accordingly.' }
} finally { if ($wasRunning) { Invoke-Podman start $hermes | Out-Null } }
