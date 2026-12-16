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
    # Supported layouts:
    #   1) Hyper-V junctionless: XDG_DATA_HOME points under PODMAN_ROOT,
    #      machine at <XDG_DATA_HOME>\containers\podman\machine (real directory).
    #   2) Hyper-V layout already on disk under PODMAN_ROOT even if the current
    #      shell lacks XDG_DATA_HOME.
    #   3) Legacy junction: C:\Users\<user>\.local\share\containers\podman\machine
    #      is a junction to <PODMAN_ROOT>\machine.
    $root = $null
    if (-not [string]::IsNullOrWhiteSpace($env:PODMAN_ROOT)) {
        $root = [IO.Path]::GetFullPath($env:PODMAN_ROOT).TrimEnd('\')
    } else {
        $u = [Environment]::GetEnvironmentVariable('PODMAN_ROOT', 'User')
        if (-not [string]::IsNullOrWhiteSpace($u)) {
            $root = [IO.Path]::GetFullPath($u).TrimEnd('\')
        }
    }

    if (-not $root) { return 'default (PODMAN_ROOT not set)' }

    $xdgData = $env:XDG_DATA_HOME
    if ([string]::IsNullOrWhiteSpace($xdgData)) {
        $xdgData = [Environment]::GetEnvironmentVariable('XDG_DATA_HOME', 'User')
    }
    if ([string]::IsNullOrWhiteSpace($xdgData)) {
        $xdgData = [Environment]::GetEnvironmentVariable('XDG_DATA_HOME', 'Machine')
    }

    if (-not [string]::IsNullOrWhiteSpace($xdgData)) {
        $dataHome = [IO.Path]::GetFullPath($xdgData).TrimEnd('\')
        $underRoot = $dataHome.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or
                     $dataHome.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)
        if (-not $underRoot) {
            throw "XDG_DATA_HOME ('$dataHome') must be under PODMAN_ROOT ('$root') for isolated storage."
        }

        $machinePath = Join-Path $dataHome 'containers\podman\machine'
        if (-not (Test-Path -LiteralPath $machinePath)) {
            throw "Podman machine storage path does not exist: $machinePath"
        }

        $item = Get-Item -LiteralPath $machinePath -Force -ErrorAction Stop
        if ($item.Attributes.ToString().Contains('ReparsePoint')) {
            throw "Podman machine path must be a real directory when XDG_DATA_HOME is set: $machinePath"
        }
        return "XDG_DATA_HOME -> $machinePath"
    }

    # Fallback: Hyper-V layout exists on disk even if XDG_DATA_HOME is unset in this shell.
    $hypervDir = Join-Path $root 'containers\podman\machine'
    if (Test-Path -LiteralPath $hypervDir) {
        $item = Get-Item -LiteralPath $hypervDir -Force -ErrorAction Stop
        if (-not $item.Attributes.ToString().Contains('ReparsePoint')) {
            return "Hyper-V layout on disk (XDG_DATA_HOME not set in this shell) -> $hypervDir"
        }
    }

    # Legacy junction layout
    $expected = [IO.Path]::GetFullPath((Join-Path $root 'machine')).TrimEnd('\')
    $machinePath = Join-Path $env:USERPROFILE '.local\share\containers\podman\machine'
    if (-not (Test-Path -LiteralPath $machinePath)) {
        throw "Podman machine path missing: $machinePath (set XDG_DATA_HOME=$root or create the junction)"
    }

    $item = Get-Item -LiteralPath $machinePath -Force -ErrorAction Stop
    if (-not $item.Attributes.ToString().Contains('ReparsePoint')) {
        throw "Podman machine path is not a junction and XDG_DATA_HOME is unset: $machinePath"
    }

    $target = [string]$item.Target
    if ([IO.Path]::GetFullPath($target).TrimEnd('\') -ine $expected) {
        throw "Podman machine storage target is '$target'; expected '$expected'."
    }
    return "junction -> $expected"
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
