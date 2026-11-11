#Requires -Version 7.0
[CmdletBinding()]
param([switch]$SkipBackup,[switch]$Prune)
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)
. "$PSScriptRoot\_common.ps1"
Assert-DeploymentPrerequisites
if (-not $SkipBackup) { & "$PSScriptRoot\Backup.ps1" }
Write-Host 'Pulling updated base images and rebuilding the custom images...' -ForegroundColor Cyan
Invoke-Compose build --pull
Remove-HostFwd
Invoke-Compose up -d
if ($Prune) { Invoke-Podman image prune -f | Out-Null }
Write-Host 'Update complete. Review logs and verify persistence before removing old images.' -ForegroundColor Green
