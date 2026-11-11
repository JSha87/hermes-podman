#Requires -Version 7.0
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)
. "$PSScriptRoot\_common.ps1"
$script:bad = 0

$hermesName = Get-HermesContainer
if (-not $hermesName) {
    Write-Host "[FAIL] no hermes container found (running or stopped)" -ForegroundColor Red
    Write-Host "       Start the stack: podman compose --env-file O:\hermes\.env up -d" -ForegroundColor Red
    exit 1
}
if ($hermesName -ne 'hermes') {
    Write-Host "[WARN] hermes is running as '$hermesName' (UUID-prefixed). Fix with: .\scripts\Reset-Stack.ps1" -ForegroundColor Yellow
}

function Check([string]$Name, [string]$Cmd, [string]$Expect = '') {
    $out = (& podman exec $hermesName sh -c $Cmd 2>&1 | Out-String).Trim()
    $ok = ($LASTEXITCODE -eq 0) -and ((-not $Expect) -or ($out -match $Expect))
    if ($ok) { Write-Host "[ OK ] $Name" -ForegroundColor Green }
    else { Write-Host "[FAIL] $Name`n       $($out -replace "`n","`n       ")" -ForegroundColor Red; $script:bad++ }
}

Write-Host "`n== Hermes tool / MCP connectivity ==" -ForegroundColor Cyan
Write-Host "[ OK ] container $hermesName running" -ForegroundColor Green
foreach ($n in 'hermes-searxng','hermes-host-fwd') {
    if (Test-ContainerRunning $n) { Write-Host "[ OK ] container $n running" -ForegroundColor Green }
    else { Write-Host "[FAIL] container $n is not running (podman compose up -d)" -ForegroundColor Red; $script:bad++ }
}
Check 'SearXNG JSON API (web search backend)' "curl -s -m 15 'http://searxng:8080/search?q=test&format=json' | head -c 200" '"query"'
Check 'Podman socket reachable as the app user (docker terminal backend)' 'docker version --format "{{.Server.Version}}" 2>&1 || podman version --format "{{.Server.Version}}"'
Check 'Sandbox image can be pulled/started via the socket' 'docker run --rm docker.io/library/alpine:3.22 echo sandbox-ok' 'sandbox-ok'
Check 'host-fwd -> Obsidian REST API (127.0.0.1:27124)' 'curl -sk -m 10 -o /dev/null -w "%{http_code}" https://127.0.0.1:27124/' '^(200|401|403)$'
Check 'host-fwd -> files MCP (127.0.0.1:8090)' 'curl -s -m 10 -o /dev/null -w "%{http_code}" http://127.0.0.1:8090/mcp' '^[1-5][0-9][0-9]$'
Check 'host-fwd -> inbox MCP (127.0.0.1:8091)' 'curl -s -m 10 -o /dev/null -w "%{http_code}" http://127.0.0.1:8091/mcp' '^[1-5][0-9][0-9]$'
Check 'Ollama reachable (host.containers.internal:11434)' 'curl -s -m 10 http://host.containers.internal:11434/api/version' 'version'
Check 'FILES_MCP_KEY and OBSIDIAN_API_KEY present in container' 'test -n "$FILES_MCP_KEY" && test -n "$OBSIDIAN_API_KEY"'
Write-Host "`nSocket hook log:" -ForegroundColor Cyan
& podman logs $hermesName 2>&1 | Select-String 'stage2-hook' | Select-Object -Last 3
Write-Host "`nMCP servers as Hermes sees them:" -ForegroundColor Cyan
& podman exec $hermesName sh -c 'hermes mcp list 2>&1 | head -30'
if ($script:bad) { Write-Host "`n$($script:bad) check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host "`nAll connectivity checks passed." -ForegroundColor Green
