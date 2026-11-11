#Requires -Version 7.0
[CmdletBinding()]
param([switch]$Down)
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)
. "$PSScriptRoot\_common.ps1"
Assert-DeploymentPrerequisites
if ($Down) { Invoke-Compose down } else { Invoke-Compose stop }
# Named volumes are intentionally retained. Never add -v here.
