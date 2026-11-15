[[]]# Hermes Agent on rootless Podman (Windows 11)

Complete deployment of [Hermes Agent](https://github.com/nousresearch/hermes) + SearXNG on a rootless Podman machine (Hyper-V) with host-side MCP servers for Obsidian, files, and inbox.

Everything that isn't disposable lives in **named volumes**. Config, the Obsidian CA certificate, and the socket-group hook are **baked into the images**. Dashboard (`http://localhost:9119`) and API (`http://localhost:8642`) are published to **loopback only**.

```text
Windows host                              Podman VM (rootless, Hyper-V)
────────────────────────────────────      ──────────────────────────────────
Ollama :11434                             agent-net bridge
Obsidian REST API :27124                    ┌─ hermes ──────────────────────┐
files MCP :8090                             │  gateway :9119/:8642          │
inbox MCP :8091                             │  spawned sandboxes via sock   │
       ▲                                    │  (docker_network: true → NAT) │
       │ host.containers.internal           └───────────────────────────────┘
       │                                      ▲           ▲
       │                                      │            │
       │                              host-fwd sidecar   searxng :8080
       │                              (network_mode:      (internal only)
       │                               service:hermes,     │
       │                               relays 127.0.0.1    │
       │                               → host)             │
       │                                                   │
       └── hermes container reaches Obsidian/files/ ───---─┘
           inbox via 127.0.0.1 (host-fwd forwards)
```

**Why `host-fwd` exists:** the Obsidian certificate is issued for `127.0.0.1`, and the files/inbox MCP servers reject `Host: host.containers.internal`. Socat relays `127.0.0.1:27124`, `:8090`, `:8091` from inside Hermes' network namespace to the Windows host. `host-fwd` uses `network_mode: service:hermes` so it shares that namespace.

---

## Prerequisites

**Complete the "Podman on the O: Drive" README through Step 10 before proceeding.** That guide leaves you with:
- `podman.exe` at `O:\Podman\app`
- `docker-compose.exe` at `O:\Podman\app`
- Podman machine running, rootless, Hyper-V, data on `O:`
- Junction at `~/.local/share/containers/podman/machine` → `O:\Podman\machine`
- Rootless user socket enabled in the VM
- **Host shares disabled** (`volumes = []`)

### Software (Windows host)

- **Podman CLI** (Hyper-V provider). Verify: `podman info --format '{{.Host.Security.Rootless}}'` returns `true`.
- **PowerShell 7+** (`pwsh.exe`).
- **Standalone `docker-compose.exe`** on PATH.
- **Ollama** running on the Windows host at `:11434`.
- **Obsidian** with the **Local REST API plugin** enabled, listening on `:27124` (HTTPS).
- **files + inbox MCP servers** running on the Windows host at `:8090` / `:8091`.

> **Do not install Podman Desktop's MSI.** Use only the portable binary.

---

## First-time install

Work from the repo root in a **PowerShell 7** prompt.

### 1. Create `O:\hermes\.env`

Copy `.env.example` to `O:\hermes\.env` and fill in **every** line below. `Initialize.ps1` refuses to proceed if any keys are missing or contain placeholders.

```ini
HERMES_DASHBOARD_BASIC_AUTH_USERNAME=admin
HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=replace-with-a-real-password
HERMES_DASHBOARD_BASIC_AUTH_SECRET=replace-with-a-64-hex-string
API_SERVER_KEY=replace-with-a-32-hex-string
SEARXNG_SECRET=replace-with-a-32-hex-string
OBSIDIAN_API_KEY=your-obsidian-local-rest-api-key
FILES_MCP_KEY=your-files-mcp-bearer-token
FIRECRAWL_API_KEY=
TZ=America/Toronto
HERMES_UID=0
HERMES_GID=0
```

*(Note: `HERMES_UID` and `HERMES_GID` are set to `0` to allow the `s6` hook script to map the socket permissions correctly).*

Generate hex values in PowerShell:
```powershell
[Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLower()
```

### 2. Put the Obsidian CA cert in place
Save the cert from Obsidian → Local REST API plugin → "Download certificate" as `obsidian\obsidian-local-rest-api.crt`.

### 3. Run preflight

```powershell
.\scripts\Preflight.ps1
```
Expected: every line `[ OK ]`, except possibly WARN lines about CPU limits and SELinux (both fine on Hyper-V rootless).

### 4. Build and start

```powershell
.\scripts\Initialize.ps1
```

This script ensures `.env` is valid, builds the custom images, starts the stack, and waits for the dashboard.

### 5. Push `config.yaml` into the volume

`config.yaml` is baked into the image, but the **volume copy wins**. Once the volume exists, you must push changes explicitly:
```powershell
.\scripts\Sync-Config.ps1 -Push
```

### 6. Verify

```powershell
.\scripts\Status.ps1       # containers, logs, dashboard, key presence
.\scripts\Test-Hermes.ps1  # 11 connectivity checks
```
`Test-Hermes.ps1` should show **all 11 lines `[ OK ]`** and list **3 MCP servers** (`obsidian`, `files`, `inbox`).

### 7. First conversation

Open the dashboard at `http://localhost:9119`, log in, and try:
```
list my obsidian notes
```
You should see a tool call `● Obsidian · obsidian list notes`. If you see `Search Files("*.md")` instead, jump to the **MCP tools not being used** row in Troubleshooting.

---

## Configuration reference

### `config.yaml` — the important bits

```yaml
agent:
  reasoning_effort: medium           # low is unreliable for tool selection on 20b models
  max_turns: 150

tools:
  tool_search:
    enabled: off                     # CRITICAL: keeps MCP tools eager (costs ~2-4k tokens)

terminal:
  backend: docker
  docker_network: true               # sandboxes get NAT egress (pip install)
  docker_image: docker.io/nikolaik/python-nodejs:python3.11-nodejs20

web:
  backend: searxng
  search_backend: searxng
  extract_backend: firecrawl         # needs FIRECRAWL_API_KEY in .env

mcp_servers:
  obsidian:
    command: npx
    args: ["-y", "obsidian-mcp-server@3.2.12"]
    timeout: 90
    enabled: true
  files:
    url: http://127.0.0.1:8090/mcp
    enabled: true
  inbox:
    url: http://127.0.0.1:8091/mcp
    enabled: true
  openspec:
    enabled: false
```

**Gotcha — `tool_search: off`:** Hermes defers MCP tool schemas behind a `tool_search` bridge. Small local models (`gpt-oss:20b`) often skip the bridge and pick native `Search Files` / `Terminal` instead, which see only the sandbox filesystem. `enabled: off` keeps all `mcp__*` tools eager.

**Gotcha — `reasoning_effort`:** `low` is unreliable for tool selection on 20b models. Use `medium`.

---

## Day-to-day operations

### Editing `config.yaml`
```powershell
.\scripts\Sync-Config.ps1 -Push
# Then open a new Hermes session
```

### Editing `docker-compose.yml` or a Dockerfile
```powershell
.\scripts\Update.ps1
```

### Full clean rebuild (keeps volumes)
```powershell
.\scripts\Reset-Stack.ps1 -Force
```

### Stopping
```powershell
.\scripts\Stop.ps1                   # compose stop, containers remain
.\scripts\Stop.ps1 -Down             # compose down, containers removed
```

### Backups
```powershell
.\scripts\Backup.ps1                 # exports hermes-data + hermes-workspace
.\scripts\Backup.ps1 -IncludeEnv     # also copies .env
```

### Never do this
```powershell
podman restart hermes        # ✘ orphans hermes-host-fwd
podman rm hermes             # ✘ fails with "has dependent containers"
```

Safe patterns:
```powershell
# For config-only changes:
.\scripts\Sync-Config.ps1 -Push

# For image/compose changes:
.\scripts\Update.ps1

# For env-only changes:
podman rm -f hermes-host-fwd
podman compose --env-file O:\hermes\.env up -d --force-recreate hermes
```

---

## Troubleshooting

| Symptom                                                                                              | Cause                                                                                        | Fix                                                                                                                                                             |     |                                                                        |
| ---------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------- | --- | ---------------------------------------------------------------------- |
| Agent uses `Search Files` / `Terminal` for Obsidian, returns `.bashrc`                               | `tool_search` is `auto`; small models skip discovery                                         | `tools.tool_search.enabled: off`, push, new session                                                                                                             |     |                                                                        |
| `Web Extract` fails with 401                                                                         | `FIRECRAWL_API_KEY` is a placeholder                                                         | Update `.env`, recreate hermes                                                                                                                                  |     |                                                                        |
| `Terminal` returns empty                                                                             | `terminal.docker_network: false`                                                             | Set to `true`, push, restart                                                                                                                                    |     |                                                                        |
| `Invalid Host` from files/inbox                                                                      | host-fwd not running                                                                         | `podman ps`; if missing: `podman compose up -d`                                                                                                                 |     |                                                                        |
| `Docker is not available` from `Terminal`                                                            | Podman socket not mounted or permission denied                                               | `podman logs hermes \| Select-String stage2-hook`; check `HERMES_UID=0` in `.env`                                                                               |     |                                                                        |
| Socket `permission denied`                                                                           | SELinux label OR wrong UID                                                                   | Ensure `HERMES_UID=0` and `HERMES_GID=0` in `.env`                                                                                                              |     |                                                                        |
| `hermes-init` exits 1 (chown permission denied)                                                      | Volume owned by wrong UID                                                                    | `podman run --rm --user 0:0 --security-opt label=disable -v hermes-data:/opt/data alpine:3.22 chown -R 10000:10000 /opt/data`                                   |     |                                                                        |
| `Dashboard: WARNING: Operation is not valid...`                                                      | PowerShell quirk                                                                             | Cosmetic. Dashboard is up if `HERMES_DASHBOARD_READY` appears in logs                                                                                           |     |                                                                        |
| `Terminal` fails instantly with "Docker is not available"                                            | The base image's built-in `docker` binary expects a real Docker daemon, not a Podman socket. | Ensure `Dockerfile.hermes` **forces** the symlink: `ln -sf /usr/bin/podman-remote /usr/local/bin/docker` (do not use the `                                      |     | ` conditional). Rebuild with `podman compose build --no-cache hermes`. |
| `Error response from daemon: container ... has dependent containers which must be removed before it` | `hermes-host-fwd` shares the network namespace of `hermes` and blocks recreation.            | Run `podman rm -f hermes-host-fwd`, then `podman compose up -d --force-recreate hermes`. (Or just use `.\scripts\Update.ps1` which handles this automatically). |     |                                                                        |

### Verifying a fix
```powershell
.\scripts\Status.ps1
.\scripts\Test-Hermes.ps1
.\scripts\Sync-Config.ps1 -Pull         # Does the live config match what you edited?
```
Then open a **new** Hermes session.

---

## Scripts reference

| Script | Flags | What it does |
|---|---|---|
| `Preflight.ps1` | — | Read-only checks: rootless, junction, compose, limits, socket |
| `Initialize.ps1` | `-SkipPull` | Env validation → build → up → wait for dashboard |
| `Update.ps1` | `-SkipBackup`, `-Prune` | Backup → build `--pull` → remove host-fwd → up -d |
| `Reset-Stack.ps1` | `-Force` | Nuke containers → rebuild `--no-cache` → push config |
| `Sync-Config.ps1` | `-Pull`, `-Push` | Copy `config.yaml` between repo and volume |
| `Status.ps1` | — | Containers, volumes, logs, dashboard check |
| `Test-Hermes.ps1` | — | 11 checks: containers, SearXNG, socket, sandboxes, MCPs |
| `Backup.ps1` | `-IncludeEnv` | Export volumes to `O:\hermes\backups\` |
| `Restore.ps1` | `-Volume`, `-Archive` | Import archive into volume |
| `Stop.ps1` | `-Down` | Stop or down. Volumes always kept. |
| `Teardown.ps1` | `-KeepVolumes` | Full teardown. |