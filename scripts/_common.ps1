# Shared helpers. No host-directory mounts are used by this project.
$script:Alpine = 'docker.io/library/alpine:3.22'
$script:HermesEnvFile = Join-Path (Split-Path -Parent $PSScriptRoot) '.env'

function Invoke-Podman {
    $errFile = (New-TemporaryFile).FullName
    try {
        $out = & podman @args 2>$errFile
        $code = $LASTEXITCODE
        if ($code -ne 0) { throw "podman $($args -join ' ') failed (exit $code): $(Get-Content -LiteralPath $errFile -Raw)" }
        return $out
    } finally { Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue }
}
function Invoke-Compose {
    & podman compose --env-file $script:HermesEnvFile @args
    if ($LASTEXITCODE -ne 0) { throw "podman compose $($args -join ' ') failed (exit $LASTEXITCODE)" }
}
function Get-MachineInfo {
    $json = (Invoke-Podman machine inspect | Out-String)
    return @($json | ConvertFrom-Json)[0]
}
function Assert-RootlessMachine {
    if (-not (Get-Command podman -ErrorAction SilentlyContinue)) { throw 'Podman CLI not found on PATH.' }
    $m = Get-MachineInfo
    if ($m.State -ne 'running') { throw "Podman machine '$($m.Name)' is not running. Start it with: podman machine start" }
    if ($m.Rootful) { throw 'The Podman machine is rootful; this deployment requires rootless mode.' }
    $rootless = (Invoke-Podman info --format '{{.Host.Security.Rootless}}' | Out-String).Trim()
    if ($rootless -ne 'true') { throw "Active engine did not report rootless=true (got '$rootless')." }
    return $m
}
function Assert-HermesStorageLocation {
    # Default Podman storage needs no check. Set PODMAN_ROOT if you moved machine data with a junction.
    if (-not $env:PODMAN_ROOT) { return }
    $expected = [IO.Path]::GetFullPath((Join-Path $env:PODMAN_ROOT 'machine')).TrimEnd('\')
    $machinePath = Join-Path $env:USERPROFILE '.local\share\containers\podman\machine'
    $item = Get-Item -LiteralPath $machinePath -Force -ErrorAction Stop
    if (-not $item.Attributes.ToString().Contains('ReparsePoint')) { throw "Podman machine path is not a junction: $machinePath" }
    $target = [string]$item.Target
    if ([IO.Path]::GetFullPath($target).TrimEnd('\') -ine $expected) {
        throw "Podman machine storage target is '$target'; expected '$expected'."
    }
}
function Assert-NoHostShares {
    $mounts = (Invoke-Podman machine ssh -- 'findmnt -rn -t 9p -o TARGET,SOURCE || true' | Out-String).Trim()
    if ($mounts) {
        Write-Warning "Host directory shares are mounted in the Podman VM (isolation reduced):`n$mounts"
    }
}
function Assert-DeploymentPrerequisites {
    Assert-RootlessMachine | Out-Null
    Assert-HermesStorageLocation
    Assert-NoHostShares
}
function Test-ContainerRunning([string]$Name) {
    $names = (& podman ps --filter "name=^${Name}$" --format '{{.Names}}' 2>$null) -join ''
    return ($names -eq $Name)
}
function Test-VolumeExists([string]$Name) {
    & podman volume exists $Name 2>$null
    return ($LASTEXITCODE -eq 0)
}

# Resolve the hermes container, tolerating UUID-prefixed names left behind by a failed
# `compose up --force-recreate` (e.g. 7aad9f124f35_hermes). The compose service label is
# the authoritative source; exact name and UUID-pattern are fallbacks.
function Get-HermesContainer {
    param([switch]$IncludeStopped)
    $psArgs = if ($IncludeStopped) { @('-a') } else { @() }

    # Prefer exact running name
    $exact = (& podman ps @psArgs --filter 'name=^hermes$' --format '{{.Names}}' 2>$null) -join ''
    if ($exact.Trim() -eq 'hermes') { return 'hermes' }

    # Then any container with the compose service label (catches UUID-prefixed)
    $byLabel = @(& podman ps @psArgs --filter 'label=com.docker.compose.service=hermes' --format '{{.Names}}' 2>$null |
                 Where-Object { $_ })
    if ($byLabel.Count -ge 1) { return $byLabel[0] }

    # Last resort: <uuid>_hermes pattern
    $byPattern = @(& podman ps @psArgs --format '{{.Names}}' 2>$null |
                   Where-Object { $_ -match '^[0-9a-f]+_hermes$' } |
                   Select-Object -First 1)
    if ($byPattern.Count -ge 1) { return $byPattern[0] }

    return $null
}

# Returns true if any container (running or stopped) has a UUID-prefixed hermes name.
function Test-HermesMisnamed {
    $hit = @(& podman ps -a --format '{{.Names}}' 2>$null | Where-Object { $_ -match '^[0-9a-f]+_hermes$' })
    return ($hit.Count -gt 0)
}

# host-fwd shares hermes' network namespace (network_mode: service:hermes). Podman refuses to recreate or remove
# hermes while that dependent container exists, so remove the sidecar first; compose re-creates it on 'up -d'.
function Remove-HostFwd {
    & podman rm -f hermes-host-fwd *> $null
}
