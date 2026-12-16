# Hermes Agent on Rootless Podman (Windows 11)

Production deployment guide for running [Hermes Agent](https://github.com/NousResearch/hermes-agent) and SearXNG inside an isolated, rootless Podman virtual machine (Hyper-V) on Windows 11, backed by a host-native Ollama service for GPU-accelerated inference and optional MCP integrations for Obsidian and local file/inbox services.

| Component | Local Endpoint | Purpose |
| :--- | :--- | :--- |
| **Hermes Web** | `http://127.0.0.1:9120` | Browser-based chat and management interface |
| **Hermes API** | `http://127.0.0.1:8642` | REST/OpenAI-compatible API for browser extensions and external clients |

Persistent state is stored in the named Podman volumes `hermes-data` and `hermes-workspace`. Base configuration, the Obsidian TLS certificate, and the container socket-group hook are baked into the custom container images.

## Architecture

```mermaid
flowchart LR
    subgraph Host["Windows 11 Host (127.0.0.1)"]
        direction TB
        Browser["Browser UI / Extension"]
        Ollama["Ollama Service<br/>:11434 (GPU)"]
        Obsidian["Obsidian Local REST API<br/>:27124 (HTTPS)"]
        FilesMCP["Files MCP Server<br/>:8090"]
        InboxMCP["Inbox MCP Server<br/>:8091"]
    end

    subgraph VM["Podman VM (Hyper-V, Rootless)"]
        direction TB
        subgraph Net["hermes-agent-net"]
            Hermes["hermes<br/>Web :9120 | API :8642"]
            HostFwd["host-fwd (socat)<br/>Shared network namespace"]
            SearXNG["searxng<br/>:8080"]
        end
        PodmanSock[("Podman Socket<br/>(Rootless)")]
        Sandboxes["Ephemeral Sandbox<br/>Containers"]
        Volumes[("Named Volumes<br/>hermes-data<br/>hermes-workspace")]

        Hermes <-->|127.0.0.1| HostFwd
        Hermes -->|Search| SearXNG
        Hermes <--> Volumes
        Hermes -->|Spawn / Manage| PodmanSock
        PodmanSock --> Sandboxes
    end

    Browser -->|HTTP| Hermes
    Hermes -->|host.containers.internal| Ollama
    HostFwd -->|Relay| Obsidian
    HostFwd -->|Relay| FilesMCP
    HostFwd -->|Relay| InboxMCP

```

* **`host-fwd` Sidecar:** Shares `hermes`'s network namespace and relays `127.0.0.1` traffic to the Windows host. This preserves the `127.0.0.1` `Host` header required by the Obsidian self-signed certificate and the local `files`/`inbox` MCP servers.
* **Security Notice:** The `hermes` container has access to the rootless Podman socket to orchestrate ephemeral code-execution sandboxes. Treat any authenticated Hermes user or agent session as having control over the Podman VM, and keep all published ports strictly bound to `127.0.0.1`.

## Table of Contents

1. [System Requirements](https://www.google.com/search?q=%23system-requirements)
2. [Prerequisite 1: Ollama (Windows Host)](https://www.google.com/search?q=%23prerequisite-1-ollama-windows-host)
3. [Prerequisite 2: Podman (Hyper-V)](https://www.google.com/search?q=%23prerequisite-2-podman-hyper-v)
4. [Deploy Hermes Agent](https://www.google.com/search?q=%23deploy-hermes-agent)
5. [Browser Extension (Optional)](https://www.google.com/search?q=%23browser-extension-optional)
6. [Day-to-Day Operations](https://www.google.com/search?q=%23day-to-day-operations)
7. [Troubleshooting](https://www.google.com/search?q=%23troubleshooting)
8. [Scripts Reference](https://www.google.com/search?q=%23scripts-reference)

---

## System Requirements

* **OS:** Windows 11 Pro, Enterprise, or Education with Hyper-V and hardware virtualization enabled in BIOS/UEFI.
* **Privileges:** Local Administrator access for initial service and Hyper-V configuration.
* **Storage:** Local NTFS volume with at least 100 GB free for LLM weights, container images, and the Podman VM disk.
* **Tooling:** [PowerShell 7+](https://github.com/PowerShell/PowerShell) (`pwsh`), Git, and [NSSM](https://nssm.cc) available on `PATH`.
* **Hardware:** Discrete GPU recommended (16 GB+ VRAM is ideal for 9B–20B parameter models).

### Configure Storage Paths

Select local, non-removable directories without spaces for Ollama and Podman, set the user environment variables below, and **open a new terminal** before proceeding:

```powershell
[Environment]::SetEnvironmentVariable('OLLAMA_ROOT', 'O:\ollama', 'User')
[Environment]::SetEnvironmentVariable('PODMAN_ROOT', 'O:\podman', 'User')

```

*(Optional)* Set `HERMES_BACKUP_DIR` to customize where volume backups are written (defaults to `backups\` in the repository root).

---

## Prerequisite 1: Ollama (Windows Host)

Running Ollama natively as a Windows service gives models direct access to host GPU acceleration.

### 1.1 Download and Extract (Standard PowerShell)

All systems require the base Windows archive. **AMD GPUs** also require the ROCm archive extracted into the same directory:

```powershell
New-Item -ItemType Directory -Force $env:OLLAMA_ROOT | Out-Null
Set-Location $env:TEMP
$rel = '[https://github.com/ollama/ollama/releases/latest/download](https://github.com/ollama/ollama/releases/latest/download)'

curl.exe -L -O "$rel/ollama-windows-amd64.zip"
Expand-Archive .\ollama-windows-amd64.zip -DestinationPath $env:OLLAMA_ROOT -Force

# AMD GPUs only
curl.exe -L -O "$rel/ollama-windows-amd64-rocm.zip"
Expand-Archive .\ollama-windows-amd64-rocm.zip -DestinationPath $env:OLLAMA_ROOT -Force

```

Add `OLLAMA_ROOT` to your user `PATH`, then open a new terminal:

```powershell
$p = [Environment]::GetEnvironmentVariable('Path', 'User')
[Environment]::SetEnvironmentVariable('Path', "$env:OLLAMA_ROOT;$p", 'User')

```

### 1.2 Ensure Port 11434 Is Free

Close any Ollama desktop tray instances or standalone `ollama serve` processes. If Ollama was previously installed in WSL, run `wsl --shutdown`. Verify nothing is bound to port `11434`:

```powershell
netstat -ano | findstr :11434

```

### 1.3 Register the Windows Service (Elevated PowerShell)

```powershell
$o = $env:OLLAMA_ROOT
New-Item -ItemType Directory -Force "$o\logs" | Out-Null

nssm install Ollama "$o\ollama.exe" serve
nssm set Ollama AppDirectory $o
nssm set Ollama AppEnvironmentExtra "OLLAMA_MODELS=$o\models" "OLLAMA_HOST=127.0.0.1:11434" "OLLAMA_CONTEXT_LENGTH=32768" "OLLAMA_ORIGINS=*"
nssm set Ollama AppStdout "$o\logs\service.log"
nssm set Ollama AppStderr "$o\logs\service.log"
nssm set Ollama AppRotateFiles 1
nssm set Ollama AppRotateOnline 1
nssm set Ollama AppRotateBytes 10485760
nssm set Ollama Start SERVICE_DELAYED_AUTO_START
nssm start Ollama

```

> **Note:** `OLLAMA_ORIGINS=*` allows browser extensions and local web clients to query Ollama directly. Restrict this value to specific origins if external browser access is not needed, and keep `OLLAMA_HOST` bound to `127.0.0.1`.

### 1.4 Verify GPU Offloading

```powershell
nssm status Ollama
curl.exe [http://127.0.0.1:11434/api/version](http://127.0.0.1:11434/api/version)
Select-String "$env:OLLAMA_ROOT\logs\service.log" -Pattern 'inference compute|library='

```

Confirm the log reports your GPU backend (`CUDA` or `ROCm`) rather than `cpu`. If an AMD GPU falls back to CPU despite `$env:OLLAMA_ROOT\lib\ollama\rocm` existing, configure the service to run under your Windows user account (elevated PowerShell):

```powershell
nssm set Ollama ObjectName ".\$env:USERNAME" "<your-windows-password>"
nssm restart Ollama

```

### 1.5 Pull Required Models

```powershell
ollama pull qwen3.5:9b          # Default chat model configured in config.yaml
ollama pull llama3.2-vision     # Vision model
ollama pull mxbai-embed-large   # Embedding model for long-term memory

```

Additional models listed under `providers.ollama-local.models` in `config.yaml` are optional.

### 1.6 Updating Ollama (Elevated PowerShell)

```powershell
nssm stop Ollama
Remove-Item "$env:OLLAMA_ROOT\lib" -Recurse -Force   # Preserves models and logs
# Repeat the download and extraction commands from Step 1.1
nssm start Ollama

```

### 1.7 Updating Pulled Models

Save the following snippet as `Update-OllamaModels.ps1`:

```powershell
$models = ollama list | Select-Object -Skip 1 | ForEach-Object { ($_ -split '\s+')[0] }
$failed = @()
foreach ($m in $models) {
    ollama pull $m
    if ($LASTEXITCODE -ne 0) { $failed += $m }
}
if ($failed) { Write-Host "Failed: $($failed -join ', ')" -ForegroundColor Red }

```

*(Custom models built locally from a `Modelfile` will report as failed during `ollama pull`; this is expected.)*

---

## Prerequisite 2: Podman (Hyper-V)

All Podman binaries, VM images, configuration files, and temporary directories are isolated under `PODMAN_ROOT`. Uninstall any existing Podman or Podman Desktop installations before starting, and do not install Podman Desktop afterward.

### 2.1 Extract Podman Binaries (Elevated PowerShell)

Because Podman 5.7+ ignores `INSTALLDIR` during standard MSI installs, perform an administrative extraction of `podman-installer-windows-amd64.msi` from the [Podman Releases](https://github.com/containers/podman/releases) page:

```powershell
$app = "$env:PODMAN_ROOT\app"
Start-Process msiexec -Wait -ArgumentList "/a `"$env:PODMAN_ROOT\installation\podman-installer-windows-amd64.msi`" /qb TARGETDIR=`"$app`""
Move-Item "$app\PFiles64\Podman\*" $app -Force
Remove-Item "$app\PFiles64" -Recurse -Force
'podman.exe', 'gvproxy.exe', 'win-sshproxy.exe' | ForEach-Object { "$_ : $(Test-Path "$app\$_")" }

```

All three binaries must report `True`.

### 2.2 Configure `PATH` and Registry (Standard PowerShell)

```powershell
$t = "$env:PODMAN_ROOT\app"
$p = [Environment]::GetEnvironmentVariable('Path', 'User') -split ';' |
    Where-Object { $_ -and $_ -ne $t -and $_ -notlike '*\Programs\Podman*' -and $_ -notlike '*\RedHat\Podman*' }
[Environment]::SetEnvironmentVariable('Path', ((@($t) + $p) -join ';'), 'User')

New-Item -Path 'HKCU:\SOFTWARE\Podman' -Force | Out-Null
Set-ItemProperty -Path 'HKCU:\SOFTWARE\Podman' -Name '(Default)' -Value $t

```

Open a new terminal and verify `where.exe podman` resolves to `$env:PODMAN_ROOT\app\podman.exe`.

### 2.3 Configure Provider and Environment Variables

```powershell
New-Item -ItemType Directory -Force "$env:PODMAN_ROOT\config", "$env:PODMAN_ROOT\temp" | Out-Null
[Environment]::SetEnvironmentVariable('XDG_CONFIG_HOME', "$env:PODMAN_ROOT\config", 'User')
[Environment]::SetEnvironmentVariable('CONTAINERS_MACHINE_PROVIDER', 'hyperv', 'User')
[Environment]::SetEnvironmentVariable('XDG_DATA_HOME', $null, 'User')   # Must remain unset for the junction

# Write UTF-8 (no BOM) config disabling automatic host volume mounts
$toml = "[machine]`nprovider = `"hyperv`"`nvolumes = []`n"
$u8 = New-Object System.Text.UTF8Encoding($false)
New-Item -ItemType Directory -Force "$env:APPDATA\containers\containers.conf.d" | Out-Null
[IO.File]::WriteAllText("$env:APPDATA\containers\containers.conf", $toml, $u8)
[IO.File]::WriteAllText("$env:APPDATA\containers\containers.conf.d\99-podman-machine-provider.conf", $toml, $u8)

```

Open a new terminal and confirm the variables are active:

```powershell
$env:XDG_CONFIG_HOME; $env:CONTAINERS_MACHINE_PROVIDER; $env:XDG_DATA_HOME

```

### 2.4 Create Machine Storage Junction

> **Warning:** This removes any existing data in `%USERPROFILE%\.local\share\containers\podman\machine`, including prior Podman VMs.

```powershell
New-Item -ItemType Directory -Force "$env:PODMAN_ROOT\machine" | Out-Null
$link = "$env:USERPROFILE\.local\share\containers\podman\machine"
if (Test-Path $link) {
    $i = Get-Item $link -Force
    if ($i.LinkType -eq 'Junction') { $i.Delete() } else { Remove-Item $link -Recurse -Force }
}
New-Item -ItemType Directory -Force (Split-Path $link) | Out-Null
New-Item -ItemType Junction -Path $link -Target "$env:PODMAN_ROOT\machine"
Get-Item $link | Select-Object LinkType, Target

# Required cache directories for Podman 6.x image pulls
"$env:PODMAN_ROOT\machine\hyperv\cache", "$env:PODMAN_ROOT\config\containers\podman\machine\hyperv", "$env:PODMAN_ROOT\temp\podman" |
    ForEach-Object { New-Item -ItemType Directory -Force $_ | Out-Null }

```

### 2.5 Prepare Hyper-V Permissions (Elevated PowerShell, Once)

```powershell
podman system hyperv-prep

```

If `hyperv-prep` is not recognized by your Podman build, configure the group membership and guest communication registry keys manually:

```powershell
net localgroup "Hyper-V Administrators" "$env:USERNAME" /add
$regPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Virtualization\GuestCommunicationServices'
foreach ($i in 0..1) {
    $key = Join-Path $regPath ('{0:x8}-facb-11e6-bd58-64006a7986d3' -f (0x0ac9 + $i))
    if (-not (Test-Path $key)) {
        New-Item -Path $key -Force | Out-Null
        Set-ItemProperty -Path $key -Name ServiceName -Value Podman -Type String
    }
}

```

**Sign out of Windows and sign back in** so group membership changes take effect.

### 2.6 Initialize and Start the Podman Machine

```powershell
$env:TEMP = "$env:PODMAN_ROOT\temp"; $env:TMP = $env:TEMP
podman machine init --cpus 4 --memory 8192 --disk-size 100 podman-machine-default
podman machine start
podman machine ssh -- findmnt -rn -t 9p -o TARGET,SOURCE    # Must return empty (no host mounts)
podman machine list --format "{{.Name}} {{.VMType}}"         # Expected: podman-machine-default hyperv

```

### 2.7 Verify Rootless Mode and Enable Podman Socket

```powershell
podman info --format '{{.Host.Security.Rootless}}'          # Expected: true
podman machine ssh -- systemctl --user enable --now podman.socket

```

### 2.8 Install Docker Compose V2

```powershell
Start-BitsTransfer -Source '[https://github.com/docker/compose/releases/download/v2.38.2/docker-compose-windows-x86_64.exe](https://github.com/docker/compose/releases/download/v2.38.2/docker-compose-windows-x86_64.exe)' -Destination "$env:PODMAN_ROOT\app\docker-compose.exe"
docker-compose.exe version

```

### 2.9 Install lazydocker (Optional)

```powershell
winget install --id JesseDuffield.Lazydocker -e

```

If `lazydocker` cannot detect the socket automatically, retrieve the named pipe path with `podman machine inspect --format '{{.ConnectionInfo.PodmanPipe.Path}}'` and set `DOCKER_HOST`:

```powershell
[Environment]::SetEnvironmentVariable('DOCKER_HOST', 'npipe:////./pipe/podman-machine-default', 'User')

```

---

## Deploy Hermes Agent

Clone this repository to a local directory and execute all commands below from the repository root in PowerShell 7:

```text
docker-compose.yml   Dockerfile.hermes   Dockerfile.searxng   config.yaml
.env.example         02-socket-group.sh
obsidian\obsidian-local-rest-api.crt     searxng\settings.yml
scripts\*.ps1        scripts\start-machine.bat

```

If Windows blocks downloaded scripts, unblock them first:

```powershell
Get-ChildItem .\scripts\*.ps1 | Unblock-File

```

### 1. Create and Populate `.env`

```powershell
Copy-Item .env.example .env

```

| Variable | Description |
| --- | --- |
| `HERMES_DASHBOARD_BASIC_AUTH_USERNAME` | Username for Hermes Web sign-in |
| `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD` | Strong password for Hermes Web sign-in |
| `HERMES_DASHBOARD_BASIC_AUTH_SECRET` | Random 64-character hex string |
| `API_SERVER_KEY` | Random 64-character hex string for API authentication |
| `SEARXNG_SECRET` | Random 64-character hex string for SearXNG |
| `OBSIDIAN_API_KEY` | Token from Obsidian's Local REST API plugin |
| `FILES_MCP_KEY` | Bearer token for your local `files` and `inbox` MCP servers |
| `API_SERVER_CORS_ORIGINS` | Comma-separated extension origins (leave empty if unused) |
| `FIRECRAWL_API_KEY` | Optional API key for Firecrawl web page extraction |
| `TZ` | IANA time zone (e.g., `America/Toronto`) |

Generate cryptographically random hex secrets with:

```powershell
[Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLower()

```

> **Security:** Never commit `.env` to version control.

### 2. Configure Obsidian and File MCP Servers (Optional)

**To enable MCP integrations:**

1. Enable the [Obsidian Local REST API](https://github.com/coddingtonbear/obsidian-local-rest-api) plugin (HTTPS on port `27124`) and export its certificate to `obsidian\obsidian-local-rest-api.crt`.
2. Ensure your external `files` (port `8090`) and `inbox` (port `8091`) MCP servers are running on Windows and exposing the tools defined under `mcp_servers` in `config.yaml`.

**To disable MCP integrations:**

1. Set `enabled: false` for `obsidian`, `files`, and `inbox` under `mcp_servers` in `config.yaml`.
2. Populate `OBSIDIAN_API_KEY` and `FILES_MCP_KEY` in `.env` with placeholder strings.
3. Create an empty certificate placeholder so the image build succeeds:
```powershell
New-Item -ItemType File -Force obsidian\obsidian-local-rest-api.crt

```


4. Expect the corresponding three `host-fwd` checks in `Test-Hermes.ps1` to report failures.

### 3. Verify Web UI Settings in `config.yaml`

Confirm the `webapp` block is configured to bind to all container interfaces:

```yaml
webapp:
  enabled: true
  host: 0.0.0.0          # Must be 0.0.0.0 inside the container
  port: 9120
  public_url: "[http://127.0.0.1:9120](http://127.0.0.1:9120)"

```

### 4. Build, Start, and Validate

```powershell
.\scripts\Preflight.ps1
.\scripts\Initialize.ps1
.\scripts\Status.ps1
.\scripts\Test-Hermes.ps1

```

* `Preflight.ps1` may emit non-blocking warnings for CPU limits or SELinux.
* `Initialize.ps1` validates `.env` and `config.yaml`, ensures sandbox cache directories exist in the Podman VM, builds the custom images, seeds `config.yaml` into `hermes-data`, and starts the Compose stack.
* When all integrations are active, every check in `Test-Hermes.ps1` will report `[ OK ]`.

Open `http://127.0.0.1:9120`, sign in with your `.env` credentials, and verify end-to-end tool execution.

### 5. Auto-Start at Windows Logon (Optional)

`scripts\start-machine.bat` starts the Podman VM and brings up the Hermes stack, writing logs to `%TEMP%\hermes-start.log`. Configure it via **Task Scheduler** (**Create Task**):

* **General:** Select **Run only when user is logged on**.
* **Triggers:** **At log on** for your user account.
* **Actions:** Start `cmd.exe` with arguments `/c "<full-path-to-repo>\scripts\start-machine.bat"`.
* **Conditions & Settings:** Uncheck **Start the task only if the computer is on AC power** and **Stop the task if it runs longer than**.

In **Hyper-V Manager**, set the `podman-machine-default` VM's **Automatic Start Action** to **Nothing** to prevent startup contention with Task Scheduler.

---

## Browser Extension (Optional)

The [Hermes Browser Extension](https://github.com/abundantbeing/hermes-browser-extension) provides a browser side panel (active tab control is supported in Chromium-based browsers).

* **Chrome, Edge, or Brave:** Build the extension with Node.js 20+, then load the `dist\` directory via **Load unpacked** in `chrome://extensions`:
```powershell
git clone [https://github.com/abundantbeing/hermes-browser-extension.git](https://github.com/abundantbeing/hermes-browser-extension.git)
Set-Location hermes-browser-extension
npm install
npm run build

```


* **Firefox:** Install from [Mozilla Add-ons](https://addons.mozilla.org/firefox/addon/hermes-browser-extension/).

Add your extension origin(s) to `.env`:

```ini
API_SERVER_CORS_ORIGINS=chrome-extension://<extension-id>,moz-extension://<addon-uuid>

```

Recreate the containers to apply the updated environment variables, then configure the extension with **Local gateway**, URL `http://127.0.0.1:8642`, and your `API_SERVER_KEY`:

```powershell
podman rm -f hermes-host-fwd
podman compose up -d

```

---

## Day-to-Day Operations

| Change / Scenario | Command |
| --- | --- |
| Modified `config.yaml` | `.\scripts\Sync-Config.ps1 -Pull`, diff changes, then `.\scripts\Sync-Config.ps1 -Push` |
| Modified `.env` | `podman rm -f hermes-host-fwd; podman compose up -d` |
| Updated `docker-compose.yml`, Dockerfiles, or Hermes image | `.\scripts\Update.ps1` |
| Stack unresponsive or broken state | `.\scripts\Reset-Stack.ps1` *(preserves volumes)* |

> **Configuration Precedence:** The live `config.yaml` inside `hermes-data` takes precedence over the repository file and may be updated at runtime by Hermes. Always `-Pull` and review changes before running `-Push`.

To tag a known-good image before updating:

```powershell
podman tag localhost/hermes-agent:local localhost/hermes-agent:previous

```

### Lifecycle & Backup Commands

```powershell
.\scripts\Stop.ps1                  # Stop containers
.\scripts\Stop.ps1 -Down            # Stop and remove containers (preserves volumes)
.\scripts\Backup.ps1                # Export hermes-data and hermes-workspace archives
.\scripts\Backup.ps1 -IncludeEnv    # Export volumes and back up .env (contains secrets)

```

> **Important:** Never run `podman restart hermes` or `podman rm hermes` directly without removing `hermes-host-fwd` first, as `host-fwd` is attached to `hermes`'s network namespace.

### Model & Unattended Execution Best Practices

* **Small Models:** Keep `tools.tool_search.enabled: off` and `reasoning_effort: medium` in `config.yaml` to improve tool-selection reliability on 9B–14B models.
* **Adding Models:** Pull the model via `ollama pull <model>` and register it under `providers.ollama-local.models` in `config.yaml`.
* **Unattended / Overnight Runs:** Keep tool approvals set to `manual` (unanswered prompts time out and deny safely), configure `container_persistent: false` so sandboxes stay clean, and disable Windows sleep while tasks are running.

---

## Troubleshooting

| Symptom | Resolution |
| --- | --- |
| Machine created with WSL provider | `CONTAINERS_MACHINE_PROVIDER=hyperv` was unset. Repeat Step 2.3 and open a new terminal. |
| `cannot find the path specified` during image pull | Create the required cache directories listed in Step 2.4. |
| `gvproxy PID file ... not found` | Run `Stop-Process -Name gvproxy, win-sshproxy -Force`, delete `podman` folders under `%LOCALAPPDATA%\Temp` and `$env:PODMAN_ROOT\temp`, and restart the machine. |
| `hyperv machines require admin authority` | Complete Step 2.5, then sign out of Windows and sign back in. |
| Preflight reports wrong storage path | Verify the junction in Step 2.4, `PODMAN_ROOT`, and that `XDG_DATA_HOME` is unset. |
| Preflight reports VM UID is not `1000` | Set `PODMAN_SOCKET` in `.env` to the exact socket path printed by Preflight. |
| `has dependent containers` on recreate | Run `podman rm -f hermes-host-fwd` before `podman compose up -d`. |
| `Invalid Host` or Obsidian/MCP unreachable | Verify `hermes-host-fwd` is running (`podman ps`) and the Windows host services are listening. |
| Port `9120` not responding | Verify the `webapp:` configuration in `config.yaml`, then run `podman exec hermes hermes webapp --status`. |
| Browser extension receives HTTP `403` | Add the exact origin shown in the browser console to `API_SERVER_CORS_ORIGINS` in `.env` and recreate containers. |
| API returns HTTP `401` | Verify `API_SERVER_KEY` matches `.env` and recreate containers after any `.env` edit. |
| Agent searches local files instead of Obsidian | Set `tools.tool_search.enabled: off` in `config.yaml`, push config, and start a new session. |
| Terminal tool reports Docker unavailable | Check `podman logs hermes | Select-String stage2-hook`, verify Step 2.7, and run `podman compose build --no-cache hermes`. |
| `hermes-init` fails `chown` | Run `podman run --rm --user 0:0 --security-opt label=disable -v hermes-data:/opt/data alpine:3.22 chown -R 10000:10000 /opt/data`. |
| Web extraction returns HTTP `401` | Provide a valid `FIRECRAWL_API_KEY` in `.env` or remove the variable. |
| Ollama logs `forbidden by its access permissions` | Allow `ollama.exe` through Windows Defender Firewall. |

---

## Scripts Reference

| Script | Flags | Description |
| --- | --- | --- |
| `Preflight.ps1` | *(none)* | Runs read-only validation checks on Hyper-V, Podman, paths, and permissions |
| `Initialize.ps1` | `-SkipPull` | Validates `.env` and `config.yaml`, creates VM cache directories, builds images, seeds config, and starts the stack |
| `Update.ps1` | `-SkipBackup`, `-Prune` | Backs up volumes, pulls updated base images, rebuilds, and recreates containers |
| `Reset-Stack.ps1` | `-Force`, `-Backup`, `-Pull`, `-SkipSync`, `-SkipTest` | Performs a clean container/image rebuild while preserving persistent volumes |
| `Sync-Config.ps1` | `-Pull`, `-Push`, `-NoRestart` | Synchronizes `config.yaml` between the repository and the `hermes-data` volume |
| `Status.ps1` | *(none)* | Displays container states, recent logs, and Hermes Web/API health checks |
| `Test-Hermes.ps1` | *(none)* | Runs end-to-end connectivity checks for SearXNG, Podman socket, sandboxes, Ollama, and MCP servers |
| `Backup.ps1` | `-Destination`, `-IncludeEnv` | Exports compressed backups of `hermes-data` and `hermes-workspace` |
| `Restore.ps1` | `-Volume`, `-Archive`, `-Force` | Restores a volume from a backup archive |
| `Stop.ps1` | `-Down` | Stops containers or removes them while keeping persistent volumes |
| `Teardown.ps1` | `-DryRun`, `-Force`, `-KeepVolumes`, `-KeepImages`, `-SkipBackup` | **Destructive.** Removes containers, networks, VM cache directories, images, and volumes (unless `-KeepVolumes` is passed) |
