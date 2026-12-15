# Hermes Agent on rootless Podman (Windows 11)

Runs [Hermes Agent](https://github.com/NousResearch/hermes-agent) and SearXNG in a rootless Podman machine (Hyper-V), with a local model served by Ollama on Windows and optional MCP servers for Obsidian and files.

| What | Address (this PC only) |
|---|---|
| Hermes Web (browser UI) | `http://127.0.0.1:9120` |
| Hermes API (browser extension, other clients) | `http://127.0.0.1:8642` |

Data lives in the named volumes `hermes-data` and `hermes-workspace`. Config, the Obsidian certificate and the socket-group hook are baked into the images.

```text
Windows host                         Podman VM (rootless, Hyper-V)
Ollama        :11434  <───────────   hermes  :9120 / :8642  ──> searxng :8080
Obsidian REST :27124  <── host-fwd   (shares hermes' network,
files MCP     :8090   <── host-fwd    relays 127.0.0.1 to Windows)
inbox MCP     :8091   <── host-fwd   sandboxes started through the Podman socket
```

`host-fwd` exists because the Obsidian certificate is issued for `127.0.0.1` and the files/inbox servers reject other `Host` headers.

> **Security:** the `hermes` container can use the Podman socket, so treat a signed-in user (or the agent) as able to control the Podman VM. Keep the ports bound to `127.0.0.1`.

## Contents

1. [Requirements](#requirements)
2. [Prerequisite 1: Ollama](#prerequisite-1-ollama)
3. [Prerequisite 2: Podman](#prerequisite-2-podman)
4. [Install Hermes](#install-hermes)
5. [Browser extension (optional)](#browser-extension-optional)
6. [Day-to-day operations](#day-to-day-operations)
7. [Troubleshooting](#troubleshooting)
8. [Scripts reference](#scripts-reference)

---

## Requirements

- Windows 11 edition with Hyper-V (Pro, Enterprise or Education), virtualization enabled in BIOS
- An administrator account
- A local NTFS drive with room for models, images and the VM (the VM disk below can grow to 100 GB)
- [PowerShell 7+](https://github.com/PowerShell/PowerShell) (`pwsh`), Git, and [NSSM](https://nssm.cc) on `PATH`
- A GPU is recommended. 16 GB of VRAM is a comfortable size for 9B to 20B models

### Choose your folders (do this first)

Pick any local, non-removable drive. Change the two paths below, run once, then **open a new terminal**. Every later command uses these variables.

```powershell
[Environment]::SetEnvironmentVariable('OLLAMA_ROOT', 'C:\AI\ollama', 'User')
[Environment]::SetEnvironmentVariable('PODMAN_ROOT', 'C:\AI\podman', 'User')
```

Avoid spaces in these paths. Optionally set `HERMES_BACKUP_DIR` the same way (default: `backups\` in the repo).

---

## Prerequisite 1: Ollama

Ollama runs on Windows as a service, so it can use your GPU directly.

### 1.1 Download and extract (normal PowerShell)

Every GPU type needs the base zip. **AMD GPUs** also need the ROCm zip, extracted into the same folder.

```powershell
New-Item -ItemType Directory -Force $env:OLLAMA_ROOT | Out-Null
cd $env:TEMP
$rel = 'https://github.com/ollama/ollama/releases/latest/download'
curl.exe -L -O "$rel/ollama-windows-amd64.zip"
Expand-Archive .\ollama-windows-amd64.zip -DestinationPath $env:OLLAMA_ROOT -Force

# AMD only
curl.exe -L -O "$rel/ollama-windows-amd64-rocm.zip"
Expand-Archive .\ollama-windows-amd64-rocm.zip -DestinationPath $env:OLLAMA_ROOT -Force
```

Add it to your `PATH`, then open a new terminal:

```powershell
$p = [Environment]::GetEnvironmentVariable('Path','User')
[Environment]::SetEnvironmentVariable('Path', "$env:OLLAMA_ROOT;$p", 'User')
```

### 1.2 Stop other copies

Quit any Ollama tray app or `ollama serve` window. If you run Ollama inside WSL, `wsl --shutdown`. This should print nothing:

```powershell
netstat -ano | findstr :11434
```

### 1.3 Create the service (elevated PowerShell)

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

`OLLAMA_ORIGINS=*` lets browser clients connect, including web pages you visit. Narrow it to specific origins if you don't need that. Keep `OLLAMA_HOST` on `127.0.0.1`.

### 1.4 Verify the GPU is used

```powershell
nssm status Ollama
curl.exe http://127.0.0.1:11434/api/version
Select-String "$env:OLLAMA_ROOT\logs\service.log" -Pattern 'inference compute|library='
```

The log should name your GPU library (for example `ROCm` or `CUDA`), not only `cpu`. If an AMD card shows CPU, check `Test-Path "$env:OLLAMA_ROOT\lib\ollama\rocm"`. If the files are there, run the service as your own account (elevated):

```powershell
nssm set Ollama ObjectName ".\$env:USERNAME" "<your Windows password>"
nssm restart Ollama
```

### 1.5 Pull the models

```powershell
ollama pull qwen3.5:9b          # default chat model in config.yaml
ollama pull llama3.2-vision     # vision
ollama pull mxbai-embed-large   # memory embeddings
```

The other entries under `providers.ollama-local.models` in `config.yaml` are optional.

### 1.6 Updating Ollama (elevated)

```powershell
nssm stop Ollama
Remove-Item "$env:OLLAMA_ROOT\lib" -Recurse -Force   # models and logs are kept
# repeat the download and extract commands from 1.1
nssm start Ollama
```

### 1.7 Updating models

Save as `Update-OllamaModels.ps1`:

```powershell
$models = ollama list | Select-Object -Skip 1 | ForEach-Object { ($_ -split '\s+')[0] }
$failed = @()
foreach ($m in $models) {
    ollama pull $m
    if ($LASTEXITCODE -ne 0) { $failed += $m }
}
if ($failed) { Write-Host "Failed: $($failed -join ', ')" -ForegroundColor Red }
```

Models you created from a Modelfile will show as failed. That is expected.

---

## Prerequisite 2: Podman

Podman CLI, machine data, config and temp files all go under `PODMAN_ROOT`. Hyper-V's own stores stay where Windows put them. Uninstall any existing Podman or Podman Desktop first, and don't install Podman Desktop afterwards.

### 2.1 Extract the CLI (elevated PowerShell)

Since Podman 5.7 the MSI ignores `INSTALLDIR`, so extract it instead. Download `podman-installer-windows-amd64.msi` from the [releases page](https://github.com/containers/podman/releases) to your Downloads folder.

```powershell
$app = "$env:PODMAN_ROOT\app"
Start-Process msiexec -Wait -ArgumentList "/a `"$HOME\Downloads\podman-installer-windows-amd64.msi`" /qb TARGETDIR=`"$app`""
Move-Item "$app\PFiles64\Podman\*" $app -Force
Remove-Item "$app\PFiles64" -Recurse -Force
'podman.exe','gvproxy.exe','win-sshproxy.exe' | ForEach-Object { "$_ : $(Test-Path "$app\$_")" }
```

All three should print `True`.

### 2.2 PATH and registry (new, non-admin terminal)

```powershell
$t = "$env:PODMAN_ROOT\app"
$p = [Environment]::GetEnvironmentVariable('Path','User') -split ';' | Where-Object { $_ -and $_ -ne $t -and $_ -notlike '*\Programs\Podman*' -and $_ -notlike '*\RedHat\Podman*' }
[Environment]::SetEnvironmentVariable('Path', ((@($t) + $p) -join ';'), 'User')
New-Item -Path 'HKCU:\SOFTWARE\Podman' -Force | Out-Null
Set-ItemProperty -Path 'HKCU:\SOFTWARE\Podman' -Name '(Default)' -Value $t
```

In another new terminal, `where.exe podman` should return the copy under `PODMAN_ROOT`.

### 2.3 Environment and provider config

```powershell
New-Item -ItemType Directory -Force "$env:PODMAN_ROOT\config", "$env:PODMAN_ROOT\temp" | Out-Null
[Environment]::SetEnvironmentVariable('XDG_CONFIG_HOME', "$env:PODMAN_ROOT\config", 'User')
[Environment]::SetEnvironmentVariable('CONTAINERS_MACHINE_PROVIDER', 'hyperv', 'User')
[Environment]::SetEnvironmentVariable('XDG_DATA_HOME', $null, 'User')   # must be unset for the junction

# No BOM, and no Windows folders shared into the VM
$toml = "[machine]`nprovider = `"hyperv`"`nvolumes = []`n"
$u8 = New-Object System.Text.UTF8Encoding($false)
New-Item -ItemType Directory -Force "$env:APPDATA\containers\containers.conf.d" | Out-Null
[IO.File]::WriteAllText("$env:APPDATA\containers\containers.conf", $toml, $u8)
[IO.File]::WriteAllText("$env:APPDATA\containers\containers.conf.d\99-podman-machine-provider.conf", $toml, $u8)
```

This overwrites an existing `containers.conf`, and `XDG_CONFIG_HOME` also affects other tools that read it. In a new terminal, confirm:

```powershell
$env:XDG_CONFIG_HOME; $env:CONTAINERS_MACHINE_PROVIDER; $env:XDG_DATA_HOME   # path, hyperv, empty
```

### 2.4 Junction for machine data

> **Warning:** this deletes anything already in the default machine folder, including existing Podman machines.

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

# Podman 6.x fails to pull if these are missing
"$env:PODMAN_ROOT\machine\hyperv\cache", "$env:PODMAN_ROOT\config\containers\podman\machine\hyperv", "$env:PODMAN_ROOT\temp\podman" |
    ForEach-Object { New-Item -ItemType Directory -Force $_ | Out-Null }
```

### 2.5 Hyper-V prep (elevated, once)

```powershell
podman system hyperv-prep
```

If that reports `unrecognized command`:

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

**Sign out of Windows and back in.**

### 2.6 Create and start the machine

```powershell
$env:TEMP = "$env:PODMAN_ROOT\temp"; $env:TMP = $env:TEMP   # this session only
podman machine init --cpus 4 --memory 8192 --disk-size 100 podman-machine-default
podman machine start
podman machine ssh -- findmnt -rn -t 9p -o TARGET,SOURCE    # should print nothing
podman machine list --format "{{.Name}} {{.VMType}}"         # hyperv
```

### 2.7 Verify rootless and enable the socket

```powershell
podman info --format '{{.Host.Security.Rootless}}'          # true
podman machine ssh -- systemctl --user enable --now podman.socket
```

### 2.8 Docker Compose V2

```powershell
Start-BitsTransfer -Source 'https://github.com/docker/compose/releases/download/v2.38.2/docker-compose-windows-x86_64.exe' -Destination "$env:PODMAN_ROOT\app\docker-compose.exe"
docker-compose.exe version
```

### 2.9 lazydocker (optional terminal UI)

```powershell
winget install --id JesseDuffield.Lazydocker -e
```

If it can't connect, get the pipe with `podman machine inspect --format '{{.ConnectionInfo.PodmanPipe.Path}}'`, then:

```powershell
[Environment]::SetEnvironmentVariable('DOCKER_HOST', 'npipe:////./pipe/podman-machine-default', 'User')
```

---

## Install Hermes

Clone this repository anywhere, and run the following from its root in PowerShell 7.

```text
docker-compose.yml   Dockerfile.hermes   Dockerfile.searxng   config.yaml
.env.example         02-socket-group.sh
obsidian\obsidian-local-rest-api.crt     searxng\settings.yml
scripts\*.ps1        scripts\start-machine.bat
```

If Windows blocks the scripts: `Get-ChildItem .\scripts\*.ps1 | Unblock-File`.

### 1. Create `.env`

```powershell
Copy-Item .env.example .env
```

| Key | Value |
|---|---|
| `HERMES_DASHBOARD_BASIC_AUTH_USERNAME` | your Hermes Web login name |
| `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD` | a strong password |
| `HERMES_DASHBOARD_BASIC_AUTH_SECRET` | random hex |
| `API_SERVER_KEY` | random hex |
| `SEARXNG_SECRET` | random hex |
| `OBSIDIAN_API_KEY` | from Obsidian's Local REST API plugin |
| `FILES_MCP_KEY` | bearer token of your files/inbox servers |
| `API_SERVER_CORS_ORIGINS` | empty unless you use a browser extension |
| `FIRECRAWL_API_KEY` | optional, for web page extraction |
| `TZ` | your time zone |

The `HERMES_DASHBOARD_...` names are historical: Hermes Web uses them for sign-in. Generate a random hex value with:

```powershell
[Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLower()
```

Never commit `.env`.

### 2. Obsidian and file servers (or skip them)

**To use them:** enable Obsidian's [Local REST API](https://github.com/coddingtonbear/obsidian-local-rest-api) plugin (HTTPS, port 27124) and save its certificate as `obsidian\obsidian-local-rest-api.crt`. The `files` (port 8090) and `inbox` (port 8091) MCP servers are **not included**; bring your own, offering the tools listed under `mcp_servers` in `config.yaml`.

**To skip them:**

- In `config.yaml`, set `enabled: false` under `mcp_servers` for `obsidian`, `files` and `inbox`.
- Put any placeholder text in `OBSIDIAN_API_KEY` and `FILES_MCP_KEY`.
- Create the file the image build expects: `New-Item -ItemType File -Force obsidian\obsidian-local-rest-api.crt`
- Expect the three matching `host-fwd` checks in `Test-Hermes.ps1` to fail.

### 3. Check Hermes Web is on in `config.yaml`

```yaml
webapp:
  enabled: true
  host: 0.0.0.0          # must be 0.0.0.0 inside the container
  port: 9120
  public_url: "http://127.0.0.1:9120"
```

### 4. Build, start and verify

```powershell
.\scripts\Preflight.ps1
.\scripts\Initialize.ps1
.\scripts\Sync-Config.ps1 -Push   # needed if the data volume already existed
.\scripts\Status.ps1
.\scripts\Test-Hermes.ps1
```

Preflight may warn about CPU limits or SELinux. `Status.ps1` reads `API_SERVER_KEY` from `.env` to test the API without printing it. With all services configured, every `Test-Hermes.ps1` line should read `[ OK ]`.

Open `http://127.0.0.1:9120`, sign in, and try `list my obsidian notes`.

### 5. Start at logon (optional)

`scripts\start-machine.bat` starts the machine and the stack, logging to `%TEMP%\hermes-start.log`. In **Task Scheduler** choose **Create Task**:

- **General:** run only when the user is logged on.
- **Triggers:** At log on, your account.
- **Actions:** start `cmd.exe` with arguments `/c "<full path to repo>\scripts\start-machine.bat"`.
- **Conditions / Settings:** untick "only on AC power" (desktops) and "stop the task if it runs longer than".

In Hyper-V Manager, set the Podman VM's automatic start action to **Nothing** so the two don't race.

---

## Browser extension (optional)

[Hermes Browser Extension](https://github.com/abundantbeing/hermes-browser-extension) adds a side panel. Tab control works only in Chromium browsers.

**Chrome, Edge or Brave:** build it (Node.js 20+), then **Load unpacked** and select the `dist\` folder.

```powershell
git clone https://github.com/abundantbeing/hermes-browser-extension.git
cd hermes-browser-extension
npm install
npm run build
```

**Firefox:** install it from [Mozilla Add-ons](https://addons.mozilla.org/firefox/addon/hermes-browser-extension/).

Add the extension's origin to `.env` (comma-separated for several browsers):

```ini
API_SERVER_CORS_ORIGINS=chrome-extension://<id>,moz-extension://<uuid>
```

Recreate the containers, then in the extension choose **Local gateway**, URL `http://127.0.0.1:8642`, and your `API_SERVER_KEY`.

```powershell
podman rm -f hermes-host-fwd
podman compose up -d
```

---

## Day-to-day operations

| You changed | Run |
|---|---|
| `config.yaml` | `.\scripts\Sync-Config.ps1 -Pull`, compare, then `-Push` |
| `.env` | `podman rm -f hermes-host-fwd` then `podman compose up -d` |
| compose or a Dockerfile, or you want to update Hermes | `.\scripts\Update.ps1` |
| something is badly broken | `.\scripts\Reset-Stack.ps1` (keeps volumes) |

The live config in the volume wins over the file in the repo, and Hermes may modify it, so pull and compare before pushing. A push replaces the live file.

If `.env` pins `HERMES_IMAGE` to a specific tag, updates stay on that version. To keep a rollback image: `podman tag localhost/hermes-agent:local localhost/hermes-agent:previous`.

```powershell
.\scripts\Stop.ps1                  # stop
.\scripts\Stop.ps1 -Down            # remove containers, keep volumes
.\scripts\Backup.ps1                # export both volumes
.\scripts\Backup.ps1 -IncludeEnv    # also copy .env (contains secrets)
```

**Don't** use `podman restart hermes` or `podman rm hermes`: the `host-fwd` sidecar shares its network.

### Models and unattended runs

- Small models can struggle with tool choice. Keep `tools.tool_search.enabled: off` and `reasoning_effort: medium`.
- To add a model, `ollama pull` it and list it under `providers.ollama-local.models`. Newer architectures may need a newer Ollama.
- For overnight work: keep approvals on `manual` (unanswered requests are denied after a timeout), have the agent commit and push its work (`container_persistent: false`), and stop Windows from sleeping.

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| Machine is created as WSL | `CONTAINERS_MACHINE_PROVIDER=hyperv` is missing. Redo 2.3 and open a new terminal. |
| "cannot find the path specified" on pull | Create the cache folders in 2.4. |
| `gvproxy PID file ... not found` | `Stop-Process -Name gvproxy, win-sshproxy -Force`, delete the `podman` folders under `%LOCALAPPDATA%\Temp` and `PODMAN_ROOT\temp`, start again. |
| "hyperv machines require admin authority" | Redo 2.5, then sign out and in. |
| Preflight reports the wrong storage location | Check the junction, `PODMAN_ROOT`, and that `XDG_DATA_HOME` is unset. |
| Preflight: VM uid is not 1000 | Set `PODMAN_SOCKET` in `.env` to the path it prints. |
| "has dependent containers" | `podman rm -f hermes-host-fwd`, then `podman compose up -d`. |
| `Invalid Host` or files/Obsidian unreachable | Check `host-fwd` is running (`podman ps`) and the Windows services are up. |
| Nothing on port 9120 | Check the `webapp:` block, then `podman exec hermes hermes webapp --status`. |
| Extension gets HTTP 403 | Add the exact origin it names to `API_SERVER_CORS_ORIGINS`, recreate. |
| API returns 401 | Wrong `API_SERVER_KEY`, or containers not recreated after editing `.env`. |
| Agent searches local files instead of Obsidian | Set `tool_search.enabled: off`, push, start a new session. |
| Terminal tool says Docker is unavailable | `podman logs hermes \| Select-String stage2-hook`, check the socket (2.7), then `podman compose build --no-cache hermes`. |
| `hermes-init` can't chown | `podman run --rm --user 0:0 --security-opt label=disable -v hermes-data:/opt/data alpine:3.22 chown -R 10000:10000 /opt/data` |
| Web extract returns 401 | Set a real `FIRECRAWL_API_KEY`, or leave it unused. |
| Ollama "forbidden by its access permissions" | Allow `ollama.exe` outbound in the firewall. |

---

## Scripts reference

| Script | Flags | What it does |
|---|---|---|
| `Preflight.ps1` | | Read-only environment checks |
| `Initialize.ps1` | `-SkipPull` | Validate `.env`, build, start, wait for Hermes Web |
| `Update.ps1` | `-SkipBackup`, `-Prune` | Back up, rebuild with newer base images, recreate |
| `Reset-Stack.ps1` | `-Force`, `-Backup`, `-Pull`, `-SkipSync`, `-SkipTest` | Clean rebuild, keeps volumes |
| `Sync-Config.ps1` | `-Pull`, `-Push`, `-NoRestart` | Copy `config.yaml` to or from the volume |
| `Status.ps1` | | Containers, logs, Hermes Web and API checks |
| `Test-Hermes.ps1` | | Connectivity checks for services, socket and sandbox |
| `Backup.ps1` | `-Destination`, `-IncludeEnv` | Export volumes |
| `Restore.ps1` | `-Volume`, `-Archive`, `-Force` | Import a volume archive |
| `Stop.ps1` | `-Down` | Stop or remove containers |
| `Teardown.ps1` | `-DryRun`, `-KeepVolumes`, `-KeepImages` | **Destructive.** Removes the stack, including data unless `-KeepVolumes` |
