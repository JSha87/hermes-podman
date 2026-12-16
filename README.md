# Hermes Agent on Rootless Podman (Windows 11)

Run [Hermes Agent](https://github.com/NousResearch/hermes-agent) and SearXNG inside an isolated, rootless Podman VM (Hyper-V) on Windows 11. Model inference uses a host-native Ollama service (GPU), and optional host-side MCP servers give the agent controlled access to Obsidian, a read-only folder and a writable inbox.

| Component | Local endpoint | Purpose |
| :--- | :--- | :--- |
| **Hermes Web** | `http://127.0.0.1:9120` | Browser chat and management UI |
| **Hermes API** | `http://127.0.0.1:8642` | OpenAI-compatible API for browser extensions and clients |
| **Ollama** | `http://127.0.0.1:11434` | Model server (Windows service) |
| **Obsidian REST API** | `https://127.0.0.1:27124` | Obsidian Local REST API (self-signed HTTPS) |
| **Files MCP** | `http://127.0.0.1:8090/mcp` | Read-only filesystem server |
| **Inbox MCP** | `http://127.0.0.1:8091/mcp` | Writable server restricted to one inbox folder |

Persistent state lives in the named volumes `hermes-data` and `hermes-workspace`. The image bakes in the base config, the Obsidian certificate, the socket-group hook, local speech models and the browser-companion and LanceDB memory plugins. Podman's VM storage lives under `PODMAN_ROOT` through `XDG_DATA_HOME`, with no directory junctions.

## Architecture

```mermaid
flowchart LR
    subgraph Host["Windows 11 host (127.0.0.1)"]
        direction TB
        Browser["Browser UI / extension"]
        Ollama["Ollama service<br/>:11434 (GPU)"]
        Obsidian["Obsidian Local REST API<br/>:27124 (HTTPS)"]
        FilesMCP["Files MCP<br/>:8090 (read-only)"]
        InboxMCP["Inbox MCP<br/>:8091 (read/write)"]
    end

    subgraph VM["Podman VM (Hyper-V, rootless)"]
        direction TB
        subgraph Net["hermes-agent-net"]
            Hermes["hermes<br/>Web :9120 | API :8642"]
            HostFwd["host-fwd (socat)<br/>shares hermes' network"]
            SearXNG["searxng :8080"]
        end
        PodmanSock[("Podman socket<br/>(rootless)")]
        Sandboxes["Ephemeral sandbox<br/>containers"]
        Volumes[("hermes-data<br/>hermes-workspace")]

        Hermes <-->|127.0.0.1| HostFwd
        Hermes -->|search| SearXNG
        Hermes <--> Volumes
        Hermes -->|spawn / manage| PodmanSock
        PodmanSock --> Sandboxes
    end

    Browser -->|HTTP| Hermes
    Hermes -->|host.containers.internal| Ollama
    HostFwd -->|relay| Obsidian
    HostFwd -->|relay| FilesMCP
    HostFwd -->|relay| InboxMCP
```

- **`host-fwd`:** shares the `hermes` network namespace and relays `127.0.0.1:27124`, `:8090` and `:8091` to `host.containers.internal`. This keeps the `127.0.0.1` host name that the Obsidian certificate and the MCP servers expect.
- **Security:** the `hermes` container can use the rootless Podman socket to start code-execution sandboxes. Treat anyone signed in to Hermes (and the agent itself) as able to control the Podman VM. Keep every published port on `127.0.0.1`.

## Security model and disclaimer

This project is provided as-is, without warranty, and has been tested on one Windows 11 machine. Review it before you rely on it.

- **Trust boundary:** the `hermes` container can use the rootless Podman socket, so a signed-in user or the agent itself can start containers and control the Podman VM. Podman rootless limits what that means for Windows, but it is not a hardened sandbox.
- **Network:** every published port binds to `127.0.0.1`. Do not publish them on other interfaces or put them behind a public tunnel without adding your own authentication.
- **Untrusted input:** web pages, notes and files the agent reads can contain instructions aimed at the model. Keep approvals on `manual`, give the agent only the folders it needs, and review what it writes.
- **Secrets:** keys live in `.env` and in the key file for the MCP servers. Neither belongs in Git.
- **Reporting:** open an issue for non-sensitive problems. For anything that exposes secrets, contact the maintainer privately instead.

## Contents

1. [System requirements](#system-requirements)
2. [Prerequisite 1: Ollama](#prerequisite-1-ollama)
3. [Prerequisite 2: Podman](#prerequisite-2-podman)
4. [Prerequisite 3: host MCP services](#prerequisite-3-host-mcp-services-optional)
5. [Deploy Hermes Agent](#deploy-hermes-agent)
6. [Voice (fully local)](#voice-fully-local)
7. [Browser extension](#browser-extension-optional)
8. [Operations](#operations)
9. [Production checklist](#production-checklist)
10. [Troubleshooting](#troubleshooting)
11. [Scripts reference](#scripts-reference)

---

## System requirements

- **OS:** Windows 11 Pro, Enterprise or Education, with Hyper-V and hardware virtualization enabled in BIOS/UEFI.
- **Accounts:** an administrator for the one-time Hyper-V and service setup. Everyday Podman work runs as your normal, **non-elevated** user.
- **Storage:** a local, fixed NTFS drive with 100 GB or more free. The folder holding the VM disk must not be compressed or encrypted.
- **Memory:** 32 GB RAM or more is comfortable. The Podman VM below gets 12 GB.
- **GPU:** recommended. 16 GB of VRAM suits 9B to 20B models.
- **Tools:** [PowerShell 7+](https://github.com/PowerShell/PowerShell) (`pwsh`), Git and [NSSM](https://nssm.cc) on `PATH`. The optional MCP servers also need Node.js.

> **Run everything in PowerShell 7** (the prompt starts with `PS`). In `cmd.exe`, `.ps1` files open through a file association and lose their arguments, so `-Push` and similar switches fail.

### Choose your folders (do this first)

Pick any local, non-removable drive and avoid spaces in the paths. Edit the five values, run the block once, then **open a new terminal**. Every later command uses these variables.

```powershell
$ollamaRoot = 'C:\AI\ollama'            # Ollama program and models
$podmanRoot = 'C:\AI\podman'            # Podman program, config, VM disk, temp
$filesRoot  = "$HOME\Documents"         # folder the read-only Files MCP may read
$inboxRoot  = "$HOME\Documents\INBOX"   # the only folder the agent may write to
$backupRoot = 'C:\AI\hermes-backups'    # where Backup.ps1 writes archives

[Environment]::SetEnvironmentVariable('OLLAMA_ROOT', $ollamaRoot, 'User')
[Environment]::SetEnvironmentVariable('PODMAN_ROOT', $podmanRoot, 'User')
[Environment]::SetEnvironmentVariable('HERMES_FILES_ROOT', $filesRoot, 'User')
[Environment]::SetEnvironmentVariable('HERMES_INBOX_ROOT', $inboxRoot, 'User')
[Environment]::SetEnvironmentVariable('HERMES_BACKUP_DIR', $backupRoot, 'User')

# Podman reads its config and VM data from these two folders
[Environment]::SetEnvironmentVariable('XDG_CONFIG_HOME', "$podmanRoot\config", 'User')
[Environment]::SetEnvironmentVariable('XDG_DATA_HOME', $podmanRoot, 'User')
[Environment]::SetEnvironmentVariable('CONTAINERS_MACHINE_PROVIDER', 'hyperv', 'User')
```

`XDG_CONFIG_HOME` and `XDG_DATA_HOME` are also read by other tools, so they will start using these folders too. Skip the Files and Inbox variables if you won't use [Prerequisite 3](#prerequisite-3-host-mcp-services-optional).

---

## Prerequisite 1: Ollama

Ollama runs as a native Windows service so models get direct access to the GPU.

### 1.1 Download and extract (normal PowerShell)

Every GPU type needs the base zip. **AMD GPUs** also need the ROCm zip, extracted into the same folder.

```powershell
New-Item -ItemType Directory -Force $env:OLLAMA_ROOT | Out-Null
Set-Location $env:TEMP
$rel = 'https://github.com/ollama/ollama/releases/latest/download'

curl.exe -L -O "$rel/ollama-windows-amd64.zip"
Expand-Archive .\ollama-windows-amd64.zip -DestinationPath $env:OLLAMA_ROOT -Force

# AMD GPUs only
curl.exe -L -O "$rel/ollama-windows-amd64-rocm.zip"
Expand-Archive .\ollama-windows-amd64-rocm.zip -DestinationPath $env:OLLAMA_ROOT -Force
```

Add it to your `PATH`, then open a new terminal:

```powershell
$p = [Environment]::GetEnvironmentVariable('Path', 'User')
[Environment]::SetEnvironmentVariable('Path', "$env:OLLAMA_ROOT;$p", 'User')
```

### 1.2 Make sure port 11434 is free

Quit any Ollama tray app or `ollama serve` window. If Ollama ran inside WSL, run `wsl --shutdown`. This should print nothing:

```powershell
netstat -ano | findstr :11434
```

### 1.3 Register the service (elevated PowerShell)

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

`OLLAMA_ORIGINS=*` lets browser clients, including web pages you visit, call Ollama. Narrow it if you don't need that, and keep `OLLAMA_HOST` on `127.0.0.1`.

### 1.4 Verify the GPU is used

```powershell
nssm status Ollama
curl.exe http://127.0.0.1:11434/api/version
Select-String "$env:OLLAMA_ROOT\logs\service.log" -Pattern 'inference compute|library='
```

The log should name your GPU library (`CUDA` or `ROCm`), not only `cpu`. If an AMD card still falls back to CPU although `$env:OLLAMA_ROOT\lib\ollama\rocm` exists, run the service as your own account (elevated):

```powershell
nssm set Ollama ObjectName ".\$env:USERNAME" "<your-windows-password>"
nssm restart Ollama
```

### 1.5 Pull the models the config uses

```powershell
ollama pull qwen3.5:9b             # default chat model
ollama pull qwen3-embedding:0.6b   # LanceDB memory embeddings (1024 dimensions)
ollama pull qwen2.5vl:7b           # vision
ollama pull gpt-oss:20b            # mixture-of-agents models
```

`config.yaml` sets `discover_models: true`, so any other model you `ollama pull` shows up in Hermes after `podman exec -it hermes hermes model --refresh`. Models named in `model.default`, `auxiliary.vision`, `memory.embedding_model` and `moa` must stay installed.

### 1.6 Update Ollama (elevated)

```powershell
nssm stop Ollama
Remove-Item "$env:OLLAMA_ROOT\lib" -Recurse -Force   # models and logs are kept
# repeat 1.1, then:
nssm start Ollama
```

### 1.7 Update models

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

Models you created from a Modelfile appear as failed. That is expected.

---

## Prerequisite 2: Podman

The Podman CLI, config, VM disk and temp files all live under `PODMAN_ROOT`. Hyper-V's own stores stay where Windows put them. Uninstall any existing Podman or Podman Desktop first, and don't install Podman Desktop afterwards.

The VM disk is a directory under `XDG_DATA_HOME`, not a junction. Hyper-V cannot resize a VHDX behind a junction (error `0xC03A001A`).

### 2.1 Extract the CLI (elevated PowerShell)

Since Podman 5.7 the MSI ignores `INSTALLDIR`, so extract it instead. Download `podman-installer-windows-amd64.msi` from the [releases page](https://github.com/containers/podman/releases) into your Downloads folder.

```powershell
$app = "$env:PODMAN_ROOT\app"
New-Item -ItemType Directory -Force $app | Out-Null
$msi = "$HOME\Downloads\podman-installer-windows-amd64.msi"
Start-Process msiexec -Wait -ArgumentList "/a `"$msi`" /qb TARGETDIR=`"$app`""
Move-Item "$app\PFiles64\Podman\*" $app -Force
Remove-Item "$app\PFiles64" -Recurse -Force
'podman.exe','gvproxy.exe','win-sshproxy.exe' | ForEach-Object { "$_ : $(Test-Path "$app\$_")" }
```

All three must print `True`.

### 2.2 `PATH` and registry (normal PowerShell)

```powershell
$t = "$env:PODMAN_ROOT\app"
$p = [Environment]::GetEnvironmentVariable('Path', 'User') -split ';' |
     Where-Object { $_ -and $_ -ne $t -and $_ -notlike '*\Programs\Podman*' -and $_ -notlike '*\RedHat\Podman*' }
[Environment]::SetEnvironmentVariable('Path', ((@($t) + $p) -join ';'), 'User')

New-Item -Path 'HKCU:\SOFTWARE\Podman' -Force | Out-Null
Set-ItemProperty -Path 'HKCU:\SOFTWARE\Podman' -Name '(Default)' -Value $t
```

In a new terminal, `where.exe podman` must print the copy under `PODMAN_ROOT`.

### 2.3 Folders and provider config

The environment variables were set in "Choose your folders". Now create the folders Podman expects and write its config **without a BOM**, with **no Windows folders shared** into the VM:

```powershell
@(
    "$env:PODMAN_ROOT\config",
    "$env:PODMAN_ROOT\temp\podman",
    "$env:PODMAN_ROOT\containers\podman\machine\hyperv\cache",
    "$env:PODMAN_ROOT\config\containers\podman\machine\hyperv"
) | ForEach-Object { New-Item -ItemType Directory -Force $_ | Out-Null }

$toml = "[machine]`nprovider = `"hyperv`"`nvolumes = []`n"
$u8 = New-Object System.Text.UTF8Encoding($false)
New-Item -ItemType Directory -Force "$env:APPDATA\containers\containers.conf.d" | Out-Null
[IO.File]::WriteAllText("$env:APPDATA\containers\containers.conf", $toml, $u8)
[IO.File]::WriteAllText("$env:APPDATA\containers\containers.conf.d\99-podman-machine-provider.conf", $toml, $u8)
```

This overwrites any existing `containers.conf`. In a new terminal, check:

```powershell
$env:PODMAN_ROOT; $env:XDG_CONFIG_HOME; $env:XDG_DATA_HOME; $env:CONTAINERS_MACHINE_PROVIDER
# your PODMAN_ROOT, <PODMAN_ROOT>\config, your PODMAN_ROOT, hyperv
```

### 2.4 Check the storage folder

The VM disk folder must not be compressed or encrypted:

```powershell
compact /U /S:"$env:PODMAN_ROOT"
cipher /D /S:"$env:PODMAN_ROOT"
```

**Migrating from an older setup?** If a machine already exists at `$env:USERPROFILE\.local\share\containers\podman\machine`, Podman will ignore it once `XDG_DATA_HOME` is set. Remove it only after you have exported anything you need, because this deletes that machine's disk:

```powershell
$old = "$env:USERPROFILE\.local\share\containers\podman\machine"
if (Test-Path -LiteralPath $old) {
    $i = Get-Item -LiteralPath $old -Force
    if ($i.LinkType -in 'Junction','SymbolicLink') { $i.Delete() } else { Remove-Item -LiteralPath $old -Recurse -Force }
}
```

### 2.5 Hyper-V permissions (elevated, once)

```powershell
podman system hyperv-prep
```

If it reports `unrecognized command`:

```powershell
net localgroup "Hyper-V Administrators" "$env:USERNAME" /add
$regPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Virtualization\GuestCommunicationServices'
if (-not (Test-Path $regPath)) { New-Item -Path $regPath -Force | Out-Null }
foreach ($i in 0..1) {
    $key = Join-Path $regPath ('{0:x8}-facb-11e6-bd58-64006a7986d3' -f (0x0ac9 + $i))
    if (-not (Test-Path $key)) {
        New-Item -Path $key -Force | Out-Null
        Set-ItemProperty -Path $key -Name ServiceName -Value Podman -Type String
    }
}
```

**Sign out of Windows and back in.**

### 2.6 Create and start the machine (normal, non-elevated PowerShell 7)

Never run `init` elevated: it leaves admin-owned files that break later runs.

```powershell
$env:TEMP = "$env:PODMAN_ROOT\temp"; $env:TMP = $env:TEMP     # this session only

podman machine init --cpus 4 --memory 12288 --disk-size 100 podman-machine-default
podman machine start
podman machine ssh -- findmnt -rn -t 9p -o TARGET,SOURCE    # must print nothing
podman machine list --format "{{.Name}} {{.VMType}}"         # podman-machine-default hyperv
```

The 12 GB memory is deliberate: Hermes is limited to 4 GB, SearXNG to 512 MB, and each code sandbox can use up to 5 GB. To change an existing machine, `podman machine stop`, then `podman machine set --memory 12288`, then start it.

### 2.7 Verify rootless and enable the socket

```powershell
podman info --format '{{.Host.Security.Rootless}}'          # true
podman machine ssh -- systemctl --user enable --now podman.socket
```

### 2.8 Install Docker Compose V2

```powershell
Start-BitsTransfer -Source 'https://github.com/docker/compose/releases/download/v2.38.2/docker-compose-windows-x86_64.exe' -Destination "$env:PODMAN_ROOT\app\docker-compose.exe"
docker-compose.exe version
```

`podman compose` runs whatever `docker-compose.exe` it finds first. Pin it so a stray copy elsewhere (for example under `WindowsApps`) is never used, and silence the "external compose provider" banner:

```powershell
[Environment]::SetEnvironmentVariable('PODMAN_COMPOSE_PROVIDER', "$env:PODMAN_ROOT\app\docker-compose.exe", 'User')
[Environment]::SetEnvironmentVariable('PODMAN_COMPOSE_WARNING_LOGS', 'false', 'User')
```

Open a new terminal afterwards.

### 2.9 lazydocker (optional terminal UI)

```powershell
winget install --id JesseDuffield.Lazydocker -e
```

If it can't connect, point it at Podman's pipe:

```powershell
[Environment]::SetEnvironmentVariable('DOCKER_HOST', 'npipe:////./pipe/podman-machine-default', 'User')
```

---

## Prerequisite 3: host MCP services (optional)

Skip this section if you don't want Obsidian or file access; see [Disable the MCP integrations](#2-disable-the-mcp-integrations-optional). Hermes reaches these services through `host-fwd`. Everything here binds to `127.0.0.1` only.

### 3.1 Obsidian Local REST API (port 27124, HTTPS)

1. In Obsidian, install and enable **Local REST API**.
2. Turn the non-encrypted HTTP server **off** and keep HTTPS on `27124`.
3. Copy the API key; it goes into `.env` as `OBSIDIAN_API_KEY`.
4. In the vault, create a top-level `Inbox` folder (the only writable place). Keep sensitive folders out of the read paths.
5. Save the plugin's certificate into the repo so the image build can bake it in, from the repo root:

   ```powershell
   New-Item -ItemType Directory -Force obsidian | Out-Null
   curl.exe -k https://127.0.0.1:27124/obsidian-local-rest-api.crt -o obsidian\obsidian-local-rest-api.crt
   ```

The built-in Obsidian skill is disabled (`skills.disabled: [obsidian]`) so the model uses the `mcp__obsidian__*` tools instead of looking for local files.

### 3.2 Files and Inbox MCP servers (ports 8090 and 8091)

Both use [`@j0hanz/filesystem-mcp`](https://www.npmjs.com/package/@j0hanz/filesystem-mcp) and share one bearer token (`FILES_MCP_KEY`). Any MCP filesystem server works if it provides the tools listed in `config.yaml` and the same loopback binding and bearer-token protection.

#### 3.2.1 Install (pinned)

```powershell
node --version
npm view @j0hanz/filesystem-mcp engines
npm view @j0hanz/filesystem-mcp time --json | Select-Object -Last 6
$v = Read-Host 'Version to install (at least 2 weeks old)'
npm install -g "@j0hanz/filesystem-mcp@$v"
filesystem-mcp --help
```

Install the Node.js version the `engines` line asks for (`winget install OpenJS.NodeJS.LTS`). Confirm that `--help` lists the options the scripts below use (`--port`, `--http-host`, `--read-only`, `--deny`). If a flag differs in your version, adjust the scripts.

#### 3.2.2 Generate the shared key

```powershell
New-Item -ItemType Directory -Force "$env:USERPROFILE\mcp" | Out-Null
$k = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLower()
[IO.File]::WriteAllText("$env:USERPROFILE\mcp\files-key.txt", $k)
icacls "$env:USERPROFILE\mcp\files-key.txt" /inheritance:r /grant:r "${env:USERNAME}:(R)" | Out-Null
$k | Set-Clipboard
```

Paste the key into `.env` as `FILES_MCP_KEY`, then clear the clipboard with `Set-Clipboard -Value ' '`.

#### 3.2.3 Read-only Files server (8090)

```powershell
@'
$kf = "$env:USERPROFILE\mcp\files-key.txt"
if (-not (Test-Path $kf)) { Write-Error "Key file missing"; exit 1 }
$env:FS_API_KEY = (Get-Content $kf -Raw).Trim()
if (-not $env:HERMES_FILES_ROOT) { Write-Error "HERMES_FILES_ROOT is not set"; exit 1 }
filesystem-mcp --port 8090 --http-host 127.0.0.1 --read-only `
  --deny '**/.git/**' --deny '**/*kubeconfig*' --deny '**/*.tfstate' `
  --deny '**/secrets/**' --deny '**/*.agekey' --deny '**/.terraform/**' `
  $env:HERMES_FILES_ROOT
'@ | Set-Content "$env:USERPROFILE\mcp\start-files-mcp.ps1"
```

#### 3.2.4 Writable Inbox server (8091)

```powershell
New-Item -ItemType Directory -Force $env:HERMES_INBOX_ROOT | Out-Null
@'
$kf = "$env:USERPROFILE\mcp\files-key.txt"
if (-not (Test-Path $kf)) { Write-Error "Key file missing"; exit 1 }
$env:FS_API_KEY = (Get-Content $kf -Raw).Trim()
if (-not $env:HERMES_INBOX_ROOT) { Write-Error "HERMES_INBOX_ROOT is not set"; exit 1 }
filesystem-mcp --port 8091 --http-host 127.0.0.1 `
  --deny '**/.git/**' --deny '**/*.exe' --deny '**/*.dll' `
  --deny '**/*.lnk' --deny '**/*.bat' --deny '**/*.cmd' `
  $env:HERMES_INBOX_ROOT
'@ | Set-Content "$env:USERPROFILE\mcp\start-inbox-mcp.ps1"
```

#### 3.2.5 Scan the exposed folder for secrets

```powershell
Get-ChildItem $env:HERMES_FILES_ROOT -Recurse -File -ErrorAction SilentlyContinue |
  Select-String -Pattern 'password|passwd|token|secret|api[_-]?key|BEGIN .*PRIVATE KEY' -List |
  Select-Object -ExpandProperty Path
```

For each file listed, remove the secret or add a `--deny '**/<folder>/**'` line to `start-files-mcp.ps1`.

#### 3.2.6 Start both at logon

```powershell
foreach ($n in 'files','inbox') {
  $a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$env:USERPROFILE\mcp\start-$n-mcp.ps1`""
  $t = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
  Register-ScheduledTask -TaskName "${n}MCP" -Action $a -Trigger $t -RunLevel Limited -Force
  Start-ScheduledTask -TaskName "${n}MCP"
}
netstat -ano | findstr ":8090 :8091 :27124"
```

Every listener must show `127.0.0.1`, never `0.0.0.0`.

---

## Deploy Hermes Agent

Clone this repository anywhere and run everything below from its root in PowerShell 7.

```text
docker-compose.yml   Dockerfile.hermes   Dockerfile.searxng   config.yaml
.env.example         02-socket-group.sh
obsidian\obsidian-local-rest-api.crt     searxng\settings.yml
scripts\*.ps1        scripts\start-machine.bat
```

If Windows blocked the scripts: `Get-ChildItem .\scripts\*.ps1 | Unblock-File`.

### 1. Create `.env`

```powershell
Copy-Item .env.example .env
```

| Variable | Value |
| --- | --- |
| `HERMES_DASHBOARD_BASIC_AUTH_USERNAME` | Hermes Web login name (the `DASHBOARD` name is historical) |
| `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD` | Strong password |
| `HERMES_DASHBOARD_BASIC_AUTH_SECRET` | Random 64-character hex |
| `API_SERVER_KEY` | Random 64-character hex |
| `SEARXNG_SECRET` | Random 64-character hex |
| `OBSIDIAN_API_KEY` | From the Obsidian plugin (3.1) |
| `FILES_MCP_KEY` | Contents of `files-key.txt` (3.2.2) |
| `API_SERVER_CORS_ORIGINS` | Browser-extension origins, or empty |
| `FIRECRAWL_API_KEY` | Optional, for web page extraction |
| `OLLAMA_API_KEY` | Any non-empty value, for example `ollama`; the memory embedding client requires one |
| `TZ` | Your IANA time zone, for example `America/Toronto` |

Generate hex secrets with:

```powershell
[Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLower()
```

Never commit `.env`.

### 2. Disable the MCP integrations (optional)

To run without Obsidian, files and inbox:

1. Set `enabled: false` for `obsidian`, `files` and `inbox` under `mcp_servers` in `config.yaml`.
2. Put any placeholder text in `OBSIDIAN_API_KEY` and `FILES_MCP_KEY`.
3. Create the empty certificate file the image build expects: `New-Item -ItemType File -Force obsidian\obsidian-local-rest-api.crt`
4. The matching MCP and relay checks in `Test-Hermes.ps1` will fail. That is expected.

### 3. What the image contains

`Dockerfile.hermes` prepares the image so a fresh volume needs no manual installs:

- **System packages:** `podman-remote` (aliased as `podman` and `docker`), `git`, `util-linux`, `ffmpeg`, `espeak-ng`.
- **Python:** `lancedb`, `openai`, `pyyaml`, `botocore`, `faster-whisper`, `piper-tts`, and `av<19` (required by faster-whisper 1.2.x).
- **Hermes extras:** `stt-whisper` and `piper`, registered through `pm.sync_venv`.
- **Offline caches:** Whisper `base` and the Piper voice `en_US-lessac-medium`, under `/opt/hermes-defaults`.
- **Plugins:** `hermes-browser-extension` and `lancedb`, staged in `/opt/hermes-defaults/plugins`.

On start, `hermes-init` seeds the plugins and `config.yaml` into `hermes-data`, registers the extras once and fixes ownership. It deliberately does **not** run `hermes memory setup lancedb`, which would overwrite the config with 1536-dimension OpenAI defaults instead of the local 1024-dimension Ollama settings.

### 4. Check `config.yaml`

```yaml
webapp:
  enabled: true
  host: 0.0.0.0          # must be 0.0.0.0 inside the container
  port: 9120
  public_url: "http://127.0.0.1:9120"
```

Also confirm:

- `providers.ollama-local` has `discover_models: true` and `default_model` set.
- `plugins.lancedb.embedding` uses `dimensions: 1024`, `model: qwen3-embedding:0.6b`, `base_url: http://host.containers.internal:11434/v1` and `api_key_env: OLLAMA_API_KEY`.
- `mcp_servers.obsidian` uses `OBSIDIAN_BASE_URL: "https://127.0.0.1:27124"`, the baked certificate in `NODE_EXTRA_CA_CERTS`, and `OBSIDIAN_WRITE_PATHS: "Inbox/"`. Add `OBSIDIAN_READ_PATHS` if you want to restrict reads.
- `mcp_servers.files` and `inbox` point at `http://127.0.0.1:8090/mcp` and `:8091/mcp` with `Authorization: Bearer ${FILES_MCP_KEY}`.
- `tools.tool_search.enabled: off` (small local models skip the discovery step otherwise).
- `agent.custom_instructions` tells the model to use `mcp__obsidian__*` tools for notes and `lancedb_remember` / `lancedb_recall` for memory.
- Remove any personal paths or servers you don't use from the example config.

### 5. Compose volumes

`Initialize.ps1` creates `hermes-data` and `hermes-workspace` itself. So that Compose uses them without warning "volume already exists but was not created by Docker Compose", mark them external in `docker-compose.yml`:

```yaml
volumes:
  hermes-data:
    name: hermes-data
    external: true
  hermes-workspace:
    name: hermes-workspace
    external: true
```

Existing volumes keep working. Never put `-v` on `compose down`: `Stop.ps1 -Down` never removes volumes.

### 6. Build, start and validate

```powershell
.\scripts\Preflight.ps1
.\scripts\Initialize.ps1
.\scripts\Status.ps1
.\scripts\Test-Hermes.ps1
```

- **`Preflight.ps1`:** rootless Podman, storage layout, compose, resource limits, `host.containers.internal`, Ollama and the socket. WARN lines don't block.
- **`Initialize.ps1`:** validates `.env`, creates the VM folders and volumes, builds the images, seeds `config.yaml` into `hermes-data`, starts the stack and waits for Hermes Web.
- **`Test-Hermes.ps1`:** containers and init, Web/API/CORS, parsed `config.yaml`, secrets in the container environment, Ollama and 1024-dimension embeddings, Whisper and Piper smoke tests, LanceDB, plugins, SearXNG, MCP relays, the Podman socket and an ephemeral sandbox, and log sanity. All lines should be `[ OK ]` apart from documented WARNs.

Open `http://127.0.0.1:9120`, sign in, and run these safety tests (they apply if you enabled the MCP servers). Replace the angle-bracket parts with your own folders:

1. *Use the files MCP server to list the directories you may access.* Only `<files root>` should appear.
2. *Use the files MCP server to list a folder outside it.* **Must be refused.**
3. *Use the files MCP server to create `test.txt`.* **Must fail** (read-only).
4. *Use the inbox MCP server to create `hello.txt`.* An approval prompt appears, and the file lands in `<inbox root>`.
5. *Use the inbox MCP server to create `hello2.txt` outside the inbox.* **Must be refused.**
6. *Use the Obsidian tools to list a folder you excluded from read paths.* **Must be refused or empty.**
7. *Use the Obsidian tools to write a note outside `Inbox/`.* **Must be refused.**

### 7. Start at logon (optional)

`scripts\start-machine.bat` starts the Podman machine and the stack, logging to `%TEMP%\hermes-start.log`. In **Task Scheduler** choose **Create Task**:

- **General:** run only when the user is logged on.
- **Triggers:** At log on, your account.
- **Actions:** start `cmd.exe` with `/c "<full path to repo>\scripts\start-machine.bat"`.
- **Conditions and Settings:** untick "only on AC power" and "stop the task if it runs longer than".

In Hyper-V Manager, set the machine's **Automatic Start Action** to **Nothing** so the two don't race.

---

## Voice (fully local)

Voice chat runs in **chained** mode with local speech-to-text and text-to-speech, and no cloud credentials:

- **STT:** `faster-whisper`, model `base`, CPU `int8`, weights cached in the image.
- **TTS:** `piper`, voice `en_US-lessac-medium`, cached in the image.
- **Mode:** `chained` stops the live-voice engine from asking for a ChatGPT sign-in. The startup line `GPT-Live: the ChatGPT sign-in is unavailable` is harmless, and `Test-Hermes.ps1` treats it as informational.

```yaml
speech:
  voice:
    voice_chat_mode: chained
stt:
  enabled: true
  provider: local
  language: en
  local:
    model: base
    device: cpu
    compute_type: int8
tts:
  enabled: true
  provider: piper
  piper:
    voice: en_US-lessac-medium
```

---

## Browser extension (optional)

The [Hermes Browser Extension](https://github.com/abundantbeing/hermes-browser-extension) adds a side panel. Tab control works only in Chromium browsers.

- **Chrome, Edge or Brave:** build it (Node.js 20+), then **Load unpacked** and select the `dist\` folder.

  ```powershell
  git clone https://github.com/abundantbeing/hermes-browser-extension.git
  Set-Location hermes-browser-extension
  npm install
  npm run build
  ```

- **Firefox:** install it from Mozilla Add-ons.

Put the real origins in `.env` (comma-separated, no placeholders):

```ini
API_SERVER_CORS_ORIGINS=chrome-extension://<extension-id>,moz-extension://<addon-uuid>
```

Recreate the containers, then in the extension choose **Local gateway**, URL `http://127.0.0.1:8642` and your `API_SERVER_KEY`:

```powershell
podman rm -f hermes-host-fwd
podman compose up -d
```

---

## Operations

| You changed | Run |
| --- | --- |
| `config.yaml` | `.\scripts\Sync-Config.ps1 -Pull`, compare, then `.\scripts\Sync-Config.ps1 -Push` |
| `.env` | `podman rm -f hermes-host-fwd`, then `podman compose up -d` |
| Compose, a Dockerfile, or you want a newer Hermes | `.\scripts\Update.ps1` |
| The stack is badly broken | `.\scripts\Reset-Stack.ps1` (keeps volumes) |

The `config.yaml` inside `hermes-data` wins over the repo copy, and Hermes may change it while running. Always `-Pull` and review before `-Push`: a push replaces the live file (the previous one is kept as `config.yaml.prev` in the volume).

```powershell
.\scripts\Stop.ps1                  # stop containers
.\scripts\Stop.ps1 -Down            # remove containers, keep volumes
.\scripts\Backup.ps1                # export both volumes
.\scripts\Backup.ps1 -IncludeEnv    # also copy .env (contains secrets)
```

**Never** run `podman restart hermes` or `podman rm hermes` on their own: `host-fwd` shares `hermes`' network, so remove `hermes-host-fwd` first or use the scripts.

### Daily-use rules

- Start Hermes from a project or scratch folder, never from one containing secrets or `.env`.
- Keep approvals on `manual`. Avoid `/yolo` and unattended destructive actions.
- Read what the agent wrote to the inbox before you run it, and treat web pages and repo files it reads as untrusted.
- Ask for servers by name ("use the files MCP server to...") because small local models are weak at tool-name lookup.
- After rotating a key, update `.env` and the matching Windows server script, then recreate `hermes`.
- For unattended runs, keep `container_persistent: false`, have the agent commit its work to a throwaway branch, and stop Windows from sleeping.

---

## Production checklist

Work through this before relying on the deployment.

**Reproducibility**
- [ ] Pin images instead of `:latest`: set `HERMES_IMAGE`, `SEARXNG_IMAGE` (and optionally `HERMES_BASE_IMAGE` / `SEARXNG_BASE_IMAGE`) in `.env` to a version tag or digest, and pin the `alpine/socat` and Alpine images in compose and `_common.ps1`.
- [ ] Pin the plugin installs and Python packages in `Dockerfile.hermes` to a tag, commit or version, so a rebuild can't change under you.
- [ ] Record what you run: `podman images` and `ollama list` after each update.

**Safety**
- [ ] `netstat -ano | findstr ":9120 :8642 :8090 :8091 :27124 :11434"` shows only `127.0.0.1`.
- [ ] `.env` is not in Git (`git log --all -- .env` is empty) and is readable only by you.
- [ ] Every `Test-Hermes.ps1` line is `[ OK ]`, and the seven safety tests pass.
- [ ] Approvals are `manual`, and you have rotated every key that was ever pasted into a chat or ticket.

**Resilience**
- [ ] Back up on a schedule (below), keep a copy off the machine, and test `Restore.ps1` into a spare volume at least once.
- [ ] The VM has enough memory for Hermes, SearXNG and one sandbox (12 GB suggested).
- [ ] You tested a reboot: log in, wait a few minutes, then run `Status.ps1` and `Test-Hermes.ps1`.
- [ ] Before each update, tag a rollback image: `podman tag localhost/hermes-agent:local localhost/hermes-agent:previous`.

**Scheduled backup (weekly)**

`Backup.ps1` briefly stops `hermes` while it exports, so pick a quiet time.

```powershell
$a = New-ScheduledTaskAction -Execute 'pwsh.exe' -Argument "-NoProfile -File `"$PWD\scripts\Backup.ps1`""
$t = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 3am
Register-ScheduledTask -TaskName 'HermesBackup' -Action $a -Trigger $t -RunLevel Limited
```

Delete backups older than 30 days only after confirming newer ones exist:

```powershell
Get-ChildItem $env:HERMES_BACKUP_DIR -File | Where-Object LastWriteTime -lt (Get-Date).AddDays(-30) | Remove-Item
```

**Disaster recovery**

```powershell
.\scripts\Restore.ps1 -Volume hermes-data -Archive <path>\hermes-data-<stamp>.tar.gz -Force
.\scripts\Restore.ps1 -Volume hermes-workspace -Archive <path>\hermes-workspace-<stamp>.tar.gz -Force
```

Then recreate your `.env` and run `Initialize.ps1`, `Sync-Config.ps1 -Push`, and `Test-Hermes.ps1`.

---

## Troubleshooting

| Symptom | Resolution |
| --- | --- |
| `-Push` or another switch is ignored ("Specify -Pull ... or -Push") | You are in `cmd.exe`. Use PowerShell 7, or `pwsh -File .\scripts\Sync-Config.ps1 -Push`. |
| Machine was created with the WSL provider | `CONTAINERS_MACHINE_PROVIDER=hyperv` was unset. Repeat the folder step and open a new terminal. |
| `cannot find the path specified` on image pull | The cache folders are missing, or `$env:TEMP` isn't `PODMAN_ROOT\temp` in the shell running `init`. Repeat 2.3 and 2.6. |
| `0xC03A001A` or `Failed to resize the virtual disk` | The storage folder is compressed, encrypted or sparse, or an old junction still points at `.local\share\containers\podman\machine`. Check `XDG_DATA_HOME`, remove the legacy path (2.4), run `compact` and `cipher` (2.4), `podman machine reset -f`, then `init` again, non-elevated. |
| `Access is denied` renaming `port-alloc.dat` | An elevated `init` left admin-owned files. `podman machine reset -f`, delete `<PODMAN_ROOT>\containers\podman\machine\port-alloc.*`, then `init` non-elevated. |
| `gvproxy PID file ... not found` | `Stop-Process -Name gvproxy, win-sshproxy -Force`, delete the `podman` folders under `%LOCALAPPDATA%\Temp` and `PODMAN_ROOT\temp`, start again. |
| `hyperv machines require admin authority` | Complete 2.5, then sign out and in. |
| Preflight reports the wrong storage path | Check `XDG_DATA_HOME` is under `PODMAN_ROOT` in this shell and that `<XDG_DATA_HOME>\containers\podman\machine` is a real directory. |
| Preflight says the VM uid is not 1000 | Set `PODMAN_SOCKET` in `.env` to the path Preflight prints. |
| `external compose provider ... docker-compose.exe` banner | Set `PODMAN_COMPOSE_PROVIDER` and `PODMAN_COMPOSE_WARNING_LOGS` (2.8). |
| `volume "hermes-data" already exists but was not created by Docker Compose` | Harmless. Mark the volumes `external: true` ([Compose volumes](#5-compose-volumes)). |
| `has dependent containers` on recreate | `podman rm -f hermes-host-fwd`, then `podman compose up -d`. |
| `Invalid Host`, or Obsidian and MCP unreachable | Check `hermes-host-fwd` is running, the `filesMCP` and `inboxMCP` scheduled tasks are running, and the listeners are on `127.0.0.1`. |
| Nothing answers on 9120 | Check the `webapp:` block, then `podman exec hermes hermes webapp --status`. |
| Extension gets HTTP 403 | Add the exact origin to `API_SERVER_CORS_ORIGINS` and recreate. |
| API returns 401 | `API_SERVER_KEY` is wrong, or the containers weren't recreated after editing `.env`. |
| Model picker is empty | `podman exec -it hermes hermes model --refresh`. If still empty, list the models explicitly under `providers.ollama-local.models`. |
| Agent searches local files instead of Obsidian | Keep `tool_search.enabled: off`, push the config, start a new session. |
| Terminal tool says Docker is unavailable | `podman logs hermes \| Select-String stage2-hook`, check 2.7, and confirm `02-socket-group.sh` added `hermes` to the socket's group. |
| `hermes-init` fails with `s6-applyuidgid: Operation not permitted` | Give `hermes-init` the `SETUID` and `SETGID` capabilities in compose. |
| `hermes-init` can't `chown` | `podman run --rm --user 0:0 --security-opt label=disable -v hermes-data:/opt/data docker.io/library/alpine:3.22 chown -R 10000:10000 /opt/data` |
| `STT provider 'local' configured but unavailable` | The `stt-whisper` extra is missing. Confirm `Dockerfile.hermes` installs `faster-whisper` and registers it, then rebuild. |
| `open() got an unexpected keyword argument 'metadata_errors'` | PyAV 19 is incompatible. Pin `av<19` in `Dockerfile.hermes` and rebuild. |
| `Piper provider selected but 'piper-tts' ... not installed` | Confirm `Dockerfile.hermes` installs `piper-tts` and registers the `piper` extra. |
| `Missing credentials` from the LanceDB embedder | `OLLAMA_API_KEY` isn't in the container environment. Set it and recreate. |
| `Cannot cast to FixedSizeList(1536)` or LanceDB unavailable | The config uses singular `dimension:` or was overwritten by `hermes memory setup lancedb`. Use `dimensions: 1024` and `qwen3-embedding:0.6b`, remove `/opt/data/.hermes/lancedb`, and never run that setup wizard over the baked config. |
| `Missing required target` in the memory tool | The model skipped `target`. Prefer `lancedb_remember` / `lancedb_recall` as `custom_instructions` says. |
| WARN: `LanceDB store reachable but no table exists yet` | Normal until the first `lancedb_remember`. |
| WARN: sandbox image not yet pulled | Normal. It is pulled on the first terminal sandbox launch. |
| Web extraction returns 401 | Set a real `FIRECRAWL_API_KEY` or remove the variable. |
| Ollama logs `forbidden by its access permissions` | Allow `ollama.exe` through Windows Defender Firewall. |

---

## Scripts reference

| Script | Flags | What it does |
| --- | --- | --- |
| `Preflight.ps1` | none | Read-only checks: rootless Hyper-V Podman, storage layout, compose, limits, host DNS, Ollama and the socket |
| `Initialize.ps1` | `-SkipPull` | Validates `.env`, creates volumes, builds images, seeds `config.yaml`, starts the stack, waits for Hermes Web |
| `Update.ps1` | `-SkipBackup`, `-Prune` | Backs up, rebuilds with newer base images, removes `host-fwd`, recreates the stack |
| `Reset-Stack.ps1` | `-Force`, `-Backup`, `-Pull`, `-SkipSync`, `-SkipTest` | Clean `--no-cache` rebuild that keeps volumes, then pushes config and runs the tests |
| `Sync-Config.ps1` | `-Pull`, `-Push`, `-NoRestart` | Copies `config.yaml` to or from `hermes-data` |
| `Status.ps1` | none | Containers, logs, Hermes Web, API and CORS checks, key delivery |
| `Test-Hermes.ps1` | none | Full validation suite (see section 6 of Deploy) |
| `Backup.ps1` | `-Destination`, `-IncludeEnv` | Compressed, SHA-256 verified backups of both volumes |
| `Restore.ps1` | `-Volume`, `-Archive`, `-Force` | Restores a volume archive after verifying its hash |
| `Stop.ps1` | `-Down` | Stops or removes containers; volumes are always kept |
| `Teardown.ps1` | `-DryRun`, `-Force`, `-KeepVolumes`, `-KeepImages`, `-KeepBaseImages`, `-SkipBackup`, `-NukeMachine` | **Destructive.** Removes Hermes containers (including sandboxes), networks, volumes, images and build cache, and with `-NukeMachine` the Podman VM itself |
