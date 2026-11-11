#Requires -Version 7.0
[CmdletBinding(SupportsShouldProcess)]
param([Parameter(Mandatory)][ValidateSet('hermes-data','hermes-workspace')][string]$Volume,[Parameter(Mandatory)][string]$Archive,[switch]$Force)
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)
. "$PSScriptRoot\_common.ps1"
Assert-DeploymentPrerequisites
if (-not (Test-Path -LiteralPath $Archive -PathType Leaf)) { throw "Archive not found: $Archive" }
$sha = "$Archive.sha256"
if (Test-Path -LiteralPath $sha) {
    $expected = ((Get-Content -LiteralPath $sha -Raw).Trim() -split '\s+')[0]
    if ((Get-FileHash -LiteralPath $Archive -Algorithm SHA256).Hash -ne $expected) { throw 'SHA-256 mismatch.' }
} else { Write-Warning 'No SHA-256 sidecar found; archive integrity is not verified.' }
if (-not (Test-VolumeExists $Volume)) { Invoke-Podman volume create $Volume | Out-Null }
$probe = (Invoke-Podman run --rm -v "${Volume}:/v:ro" $script:Alpine sh -c 'ls -A /v | head -n 1' | Out-String).Trim()
if ($probe -and -not $Force) { throw "Volume '$Volume' is not empty. Refusing to overlay it; use -Force only after a backup." }
$hermes = Get-HermesContainer
$wasRunning = $hermes -and (Test-ContainerRunning $hermes)
$tmp = $null
try {
    if ($wasRunning) { Invoke-Podman stop $hermes | Out-Null }
    $tar = $Archive
    if ($Archive -like '*.gz') {
        $tmp = Join-Path ([IO.Path]::GetTempPath()) ("hermes-restore-" + [guid]::NewGuid().ToString('N') + '.tar')
        $input = [IO.File]::OpenRead((Resolve-Path -LiteralPath $Archive).Path)
        try { $gz = [IO.Compression.GZipStream]::new($input,[IO.Compression.CompressionMode]::Decompress); try { $output = [IO.File]::Create($tmp); try { $gz.CopyTo($output) } finally { $output.Dispose() } } finally { $gz.Dispose() } } finally { $input.Dispose() }
        $tar = $tmp
    }
    if (-not $PSCmdlet.ShouldProcess($Volume,"Import $Archive")) { return }
    Invoke-Podman volume import $Volume $tar | Out-Null
    Write-Host "Restored $Archive into $Volume." -ForegroundColor Green
} finally { if ($tmp -and (Test-Path -LiteralPath $tmp)) { Remove-Item -LiteralPath $tmp -Force }; if ($wasRunning) { Invoke-Podman start $hermes | Out-Null } }
