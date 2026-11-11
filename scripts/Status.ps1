#Requires -Version 7.0
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)
. "$PSScriptRoot\_common.ps1"
Assert-DeploymentPrerequisites
Write-Host "Podman machine: rootless, storage under O:\hermes\podman-machine" -ForegroundColor Green
Write-Host "`nContainers:"
Invoke-Compose ps
Write-Host "`nVolumes:"
Invoke-Podman volume ls

$hermes = Get-HermesContainer
if ($hermes) {
    Write-Host "`nHermes logs ($hermes):"
    Invoke-Podman logs --tail 60 $hermes
    if ($hermes -ne 'hermes') {
        Write-Warning "Container is named '$hermes' instead of 'hermes'. Consider: .\scripts\Reset-Stack.ps1"
    }
} else {
    Write-Warning 'No hermes container found (running or stopped).'
}

Write-Host "`nDashboard:"
try { $r = Invoke-WebRequest -Uri 'http://127.0.0.1:9119' -MaximumRedirection 0 -SkipHttpErrorCheck -TimeoutSec 10; "HTTP $([int]$r.StatusCode)" } catch { Write-Warning $_.Exception.Message }

if ($hermes) {
    Write-Host "`nObsidian key delivery (value not displayed):"
    Invoke-Podman exec $hermes sh -c 'test -n "$OBSIDIAN_API_KEY" && echo PRESENT || echo MISSING'
    Write-Host "`nFiles/inbox MCP key delivery (value not displayed):"
    Invoke-Podman exec $hermes sh -c 'test -n "$FILES_MCP_KEY" && echo PRESENT || echo MISSING'
}
Write-Host "`nFor tool/MCP connectivity checks run: .\scripts\Test-Hermes.ps1"
