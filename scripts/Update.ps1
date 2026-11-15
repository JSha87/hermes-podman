#Requires -Version 7.0
[CmdletBinding()]
param([switch]$SkipBackup, [switch]$Prune)
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)
. "$PSScriptRoot\_common.ps1"
Assert-DeploymentPrerequisites

if (-not $SkipBackup) { & "$PSScriptRoot\Backup.ps1" }

Write-Host 'Ensure sandbox mount directories exist on the Podman VM...' -ForegroundColor Cyan
& podman machine ssh -- sudo mkdir -p /opt/data/skills /opt/data/cache/documents /opt/data/cache/images /opt/data/cache/audio /opt/data/cache/videos /opt/data/cache/screenshots /opt/data/cache/web /opt/data/cache/delegation /opt/data/cache/spillover /opt/data/cache/generated /opt/data/images /opt/data/attachments /opt/data/composer-pastes
& podman machine ssh -- sudo chmod -R 777 /opt/data

Write-Host 'Pulling updated base images and rebuilding the custom images...' -ForegroundColor Cyan
Invoke-Compose build --pull

Write-Host 'Removing dependent sidecar to allow recreation...' -ForegroundColor Yellow
# Use raw podman with error suppression so it doesn't fail if host-fwd is missing
& podman rm -f hermes-host-fwd *> $null

Write-Host 'Recreating the stack...' -ForegroundColor Cyan
Invoke-Compose up -d --force-recreate

if ($Prune) { Invoke-Podman image prune -f | Out-Null }

Write-Host 'Update complete. Review logs and verify persistence before removing old images.' -ForegroundColor Green
