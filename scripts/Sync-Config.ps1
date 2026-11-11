#Requires -Version 7.0
[CmdletBinding()]
param([switch]$Pull,[switch]$Push,[switch]$NoRestart)
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)
. "$PSScriptRoot\_common.ps1"
Assert-DeploymentPrerequisites
if ($Pull -and $Push) { throw 'Choose only one of -Pull or -Push.' }
if (-not $Pull -and -not $Push) { throw 'Specify -Pull to export live config, or -Push to replace it from the baked project config.' }

$hermes = Get-HermesContainer
if (-not $hermes) { throw 'No hermes container found (running or stopped). Start the stack first.' }
if ($hermes -ne 'hermes') {
    Write-Warning "hermes is running as '$hermes' (UUID-prefixed from a failed recreate)."
    Write-Warning 'Recommended fix: .\scripts\Reset-Stack.ps1'
}

if ($Pull) {
    Invoke-Podman cp "${hermes}:/opt/data/config.yaml" 'config.live.yaml' | Out-Null
    Write-Host 'Saved live config to config.live.yaml.' -ForegroundColor Green
    return
}

if (-not (Test-Path -LiteralPath 'config.yaml' -PathType Leaf)) { throw 'config.yaml not found.' }
$wasRunning = Test-ContainerRunning $hermes
try {
    if ($wasRunning) { Invoke-Podman stop $hermes | Out-Null }   # also stops the host-fwd sidecar (shares hermes' network namespace)
    if (Test-VolumeExists 'hermes-data') {
        Invoke-Podman run --rm -v 'hermes-data:/v' $script:Alpine sh -c 'if [ -f /v/config.yaml ]; then cp -p /v/config.yaml /v/config.yaml.prev; fi' | Out-Null
    }
    $helper = 'hermes-config-sync-' + [guid]::NewGuid().ToString('N').Substring(0,8)
    Invoke-Podman create --name $helper -v 'hermes-data:/v' $script:Alpine sleep 600 | Out-Null
    try {
        Invoke-Podman start $helper | Out-Null
        Invoke-Podman cp 'config.yaml' "${helper}:/tmp/config.yaml" | Out-Null
        Invoke-Podman exec $helper sh -c 'cp /tmp/config.yaml /v/config.yaml && chown 10000:10000 /v/config.yaml' | Out-Null
    } finally { & podman rm -f $helper *> $null }
    Write-Host 'Live config replaced; previous copy is config.yaml.prev in the data volume.' -ForegroundColor Green
} finally { if ($wasRunning -and -not $NoRestart) { Remove-HostFwd; Invoke-Compose up -d } }
