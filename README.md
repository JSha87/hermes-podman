# Hermes Agent on rootless Podman (Windows 11)

Complete deployment of [Hermes Agent](https://github.com/nousresearch/hermes) + SearXNG on a rootless Podman machine (Hyper-V) with host-side MCP servers for Obsidian, files, and inbox.

Everything that isn't disposable lives in **named volumes**. Config, the Obsidian CA certificate, and the socket-group hook are **baked into the images**. Dashboard (`http://localhost:9119`) and API (`http://localhost:8642`) are published to **loopback only**.

```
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

## Table of contents

- [Prerequisites](#prerequisites)
- [First-time install](#first-time-install)
- [Configuration reference](#configuration-reference)
- [Day-to-day operations](#day-to-day-operations)
- [Updating](#updating)
- [Troubleshooting](#troubleshooting)
- [Scripts reference](#scripts-reference)
- [Known limitations](#known-limitations)
- [One-page cheat sheet](#one-page-cheat-sheet)

---

## Prerequisites

### Companion guide — do this first

**Complete the "Podman on the O: Drive (Hyper-V, Rootless)" README through Step 10 before proceeding.** That guide leaves you with:

- `podman.exe` at `O:\Podman\app` (on PATH)
- `docker-compose.exe` at `O:\Podman\app` (on PATH)
- Podman machine `podman-machine-default` running, rootless, Hyper-V, data on `O:`
- Junction at `~/.local/share/containers/podman/machine` → `O:\Podman\machine` (required — `Preflight.ps1` enforces it)
- Rootless user socket enabled in the VM

Return here once those are in place.

### Software (Windows host)

- **Podman CLI** — installed via the companion guide. Rootless, Hyper-V provider. Verify: `podman --version` and `podman info --format '{{.Host.Security.Rootless}}'` returns `true`.
- **`podman system hyperv-prep`** — run once in an **Administrator** PowerShell if the companion guide has not already done it. Required before `podman machine init --provider hyperv` on a fresh Hyper-V host.
- **PowerShell 7+** (`pwsh.exe`) — `$PSVersionTable.PSVersion.Major` must be ≥ 7.
- **Standalone `docker-compose.exe`** — installed by the companion guide (Step 10) to `O:\Podman\app\docker-compose.exe`, already on PATH. Verify: `docker-compose.exe version`.
- **Ollama** running on the Windows host at `:11434`. Verify: `curl http://localhost:11434/api/version`.
- **Obsidian** with the **Local REST API plugin** enabled, listening on `:27124` (HTTPS). Export the plugin's CA cert to `obsidian\obsidian-local-rest-api.crt`.
- **files + inbox MCP servers** running on the Windows host at `:8090` / `:8091`. Any MCP-over-HTTP server works; the config expects MCP JSON-RPC over HTTP with a bearer token.

> **Do not install Podman Desktop's MSI.** The installer creates its own machine (usually WSL-backed) that collides with `podman-machine-default`. Use only the portable binary from the companion guide, and only if you want the GUI.

### Disk layout

The companion guide's junction enforces that Podman machine storage lives at `O:\Podman\machine`. The Hermes scripts verify this in `Assert-HermesStorageLocation`. Do **not** set `XDG_DATA_HOME` — the junction is the required method.

Hermes-specific paths:

| Item | Location |
|---|---|
| Env file | `O:\hermes\.env` |
| Backups | `O:\hermes\backups\` |
| Podman machine data | `O:\Podman\machine` (via junction from Step 5 of companion) |

### Podman machine

If the companion guide left you without a machine, or you want to recreate one:

```powershell
$env:TEMP = "O:\Temp"; $env:TMP = "O:\Temp"
podman machine init --provider hyperv --cpus 4 --memory 8192 --disk-size 100 podman-machine-default
podman machine start
podman machine ssh -- systemctl --user enable --now podman.socket
```

`--memory 8192` is required — `docker-compose.yml` alone caps `hermes` at 4 GB and `searxng` at 512 MB, and image builds need headroom on top.

Verify from Windows:

```powershell
podman --url "npipe:////./pipe/podman-machine-podman-machine-default" info --format '{{.Host.Security.Rootless}}'
# expected: true
```

### Repository layout

```
hermes-podman/
  config.yaml                   # agent config, pushed into volume
  docker-compose.yml            # services, networks, volumes
  Dockerfile.hermes             # agent image + baked config/CA/socket hook
  Dockerfile.searxng            # searxng image + settings.yml
  searxng/settings.yml
  obsidian/obsidian-local-rest-api.crt
  .env.example
  scripts/
    _common.ps1                 # shared helpers + Get-HermesContainer resolver
    Preflight.ps1               # pre-deploy checks
    Initialize.ps1              # first-time install
    Update.ps1                  # rebuild + up
    Reset-Stack.ps1             # nuke-and-pave (keeps volumes)
    Sync-Config.ps1             # push config.yaml into volume
    Status.ps1                  # containers + logs + dashboard
    Test-Hermes.ps1             # 11-point connectivity check
    Backup.ps1 / Restore.ps1
    Stop.ps1                    # stop (or down)
    Teardown.ps1                # full teardown (optionally keeps volumes)
```

---

## First-time install

Work from the repo root in a **PowerShell 7** prompt. Every command assumes you are in `L:\Documents\Scripts\Github\hermes-podman` (or wherever you cloned).

### 1. Create `O:\hermes\.env`

Copy `.env.example` to `O:\hermes\.env` and fill in **every** line below. The `Initialize.ps1` script refuses to proceed if any of the required keys are missing or contain placeholders.

```ini
# ── Required ──────────────────────────────────────────────────────────────
HERMES_DASHBOARD_BASIC_AUTH_USERNAME=admin
HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=replace-with-a-real-password
HERMES_DASHBOARD_BASIC_AUTH_SECRET=replace-with-a-64-hex-string
API_SERVER_KEY=replace-with-a-32-hex-string
SEARXNG_SECRET=replace-with-a-32-hex-string
OBSIDIAN_API_KEY=your-obsidian-local-rest-api-key
FILES_MCP_KEY=your-files-mcp-bearer-token

# ── Required for Web Extract ─────────────────────────────────────────────
# Get a free key at https://firecrawl.dev (no card). Leave it empty if you
# do NOT want Web Extract — Hermes will fall back and report the failure,
# but note that Web Extract is a first-class tool in this stack.
FIRECRAWL_API_KEY=

# ── Optional ─────────────────────────────────────────────────────────────
TZ=America/Toronto
HERMES_UID=10000
HERMES_GID=10000
PODMAN_SOCKET=/run/user/1000/podman/podman.sock

# Pin once the stack is healthy. See "Pinning base images" below.
# HERMES_BASE_IMAGE=docker.io/nousresearch/hermes-agent@sha256:...
# SEARXNG_BASE_IMAGE=docker.io/searxng/searxng@sha256:...
```

Generate hex values in PowerShell if you want:

```powershell
[Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLower()
```

Tighten permissions on the file:

```powershell
icacls O:\hermes\.env /inheritance:r /grant:r "${env:USERNAME}:(R,W)"
```

### 2. Put the Obsidian CA cert in place

```powershell
# From Obsidian → Local REST API plugin → "Download certificate"
# Save as obsidian\obsidian-local-rest-api.crt in this repo.
```

### 3. Run preflight

```powershell
.\scripts\Preflight.ps1
```

Expected: every line `[ OK ]`, except possibly the WARN lines about CPU limits and SELinux (both fine on Hyper-V rootless).

If anything FAILs, **stop and fix it**. The most common failures:

| FAIL | Fix |
|---|---|
| `Podman machine disk is stored under O:\hermes` | Redo Step 5 of the companion guide (junction). Confirm `XDG_DATA_HOME` is unset. |
| `Rootless Podman API socket exists in the VM` | `podman machine ssh -- systemctl --user enable --now podman.socket` |
| `No Windows host directories are shared into the VM` (as FAIL) | Disable any folder shares in Podman Desktop. |
| `podman: command not found` | Companion guide Step 3 (PATH). Open a new terminal. |

### 4. Build and start

```powershell
.\scripts\Initialize.ps1
```

This script:

1. Ensures `O:\hermes\.env` exists and has real values.
2. Runs `podman compose config --quiet` to validate.
3. Builds `localhost/hermes-agent:local` and `localhost/hermes-searxng:local`.
4. Removes `hermes-host-fwd` if present (dependency ordering).
5. Starts the stack.
6. Waits up to 120s for `http://127.0.0.1:9119` to respond.

If it stops at "Waiting for dashboard", check `podman logs hermes --tail 100`.

### 5. Push `config.yaml` into the volume

`config.yaml` at the repo root is **baked into the image**, but the **volume copy wins**. `hermes-init` seeds the volume from the image only on first run. Once the volume exists, you must push changes explicitly:

```powershell
.\scripts\Sync-Config.ps1 -Push
```

You'll see `Live config replaced; previous copy is config.yaml.prev in the data volume.` The previous live config is preserved as `config.yaml.prev` in the `hermes-data` volume.

### 6. Verify

```powershell
.\scripts\Status.ps1       # containers, logs, dashboard, key presence
.\scripts\Test-Hermes.ps1  # 11 connectivity checks
```

`Test-Hermes.ps1` should show **all 11 lines `[ OK ]`**. The final block should list **3 MCP servers enabled** (`obsidian`, `files`, `inbox`). `openspec` is intentionally disabled.

### 7. First conversation

Open the dashboard at `http://localhost:9119`, log in with the credentials from `.env`, and try:

```
list my obsidian notes
```

You should see a tool call `● Obsidian · obsidian list notes` (or `mcp__obsidian__obsidian_list_notes`). If you instead see `Search Files("*.md")` or `Terminal("find ...")`, jump to the **MCP tools not being used** row in Troubleshooting — this is the single most common issue and the fix is `tools.tool_search.enabled: off` in `config.yaml`.

---

## Configuration reference

### What lives where

| File | Owned by | How changes propagate |
|---|---|---|
| `config.yaml` (repo) | you | `Sync-Config.ps1 -Push` → `hermes-data` volume → read by `hermes` on restart |
| `docker-compose.yml` | you | `Update.ps1` → recreate containers |
| `Dockerfile.*` | you | `Update.ps1` → rebuild images |
| `searxng/settings.yml` | you | `Update.ps1` → rebuild `hermes-searxng` |
| `O:\hermes\.env` | you | `podman compose --env-file ... up -d --force-recreate <service>` (or `Update.ps1`) |
| `hermes-data` volume | runtime | persists across `Update.ps1`, wiped only by `Teardown.ps1` (default: kept) |

### `config.yaml` — the important bits

Full file lives at the repo root. The parts that matter for a working deployment:

```yaml
agent:
  reasoning_effort: medium           # low was observed to skip tool-search discovery
  max_turns: 150

tools:
  tool_search:
    enabled: off                     # CRITICAL: without this, MCP tools are hidden from
                                     # small models. Costs ~2-4k tokens per turn.

terminal:
  backend: docker
  docker_network: true               # sandboxes get NAT egress (pip install, curl)
  docker_image: docker.io/nikolaik/python-nodejs:python3.11-nodejs20
  lifetime_seconds: 300              # raise to 3600 to preserve pip installs across a session

web:
  backend: searxng
  search_backend: searxng
  extract_backend: firecrawl         # needs FIRECRAWL_API_KEY in .env

skills:
  disabled:
    - obhide                         # upstream typo; harmless
    # - obsidian                     # leave enabled so the agent gets vault hints

mcp_servers:
  obsidian:
    command: npx
    args: ["-y", "obsidian-mcp-server@3.2.12"]
    timeout: 90                      # 30s is tight for cold-cache npx after a volume wipe
    enabled: true
  files:
    url: http://127.0.0.1:8090/mcp
    enabled: true
  inbox:
    url: http://127.0.0.1:8091/mcp
    enabled: true
  openspec:
    enabled: false                   # binary not in image
```

**Gotcha — `tool_search: off`:** Hermes defers MCP tool schemas behind a `tool_search` bridge by default. Small local models (`gpt-oss:20b`) often skip the bridge and pick native `Search Files` / `Terminal` instead, which see only the sandbox filesystem and return `.bashrc` / `.gnupg`. `enabled: off` keeps all `mcp__*` tools eager. Accept the ~2–4k-token overhead; revert to `auto` only if you add many MCP servers.

**Gotcha — `reasoning_effort`:** `low` is unreliable for tool selection on 20b models. `medium` noticeably improves it. If you can afford larger models (`qwen3:14b`, `gemma4:26b`), swap them in for MCP-heavy work.

### `.env` — the required keys

`Initialize.ps1` refuses to proceed if any of these are missing or placeholders:

- `HERMES_DASHBOARD_BASIC_AUTH_USERNAME` — dashboard login
- `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD`
- `HERMES_DASHBOARD_BASIC_AUTH_SECRET` — session cookie signing key
- `API_SERVER_KEY` — API auth at `:8642`
- `SEARXNG_SECRET`
- `OBSIDIAN_API_KEY`
- `FILES_MCP_KEY`

Not required, but you'll want them:

- `FIRECRAWL_API_KEY` — free tier at firecrawl.dev. Without a real key, `Web Extract` returns 401 in ~0.3s.
- `TZ`
- `HERMES_BASE_IMAGE` / `SEARXNG_BASE_IMAGE` — pin once stable

---

## Day-to-day operations

### Editing `config.yaml`

```powershell
# 1. edit config.yaml in the repo
# 2. push it into the volume
.\scripts\Sync-Config.ps1 -Push
# 3. new Hermes session (tool list is cached per session)
```

To pull the current live config back into the repo:

```powershell
.\scripts\Sync-Config.ps1 -Pull     # writes config.live.yaml
```

### Editing `docker-compose.yml` or a Dockerfile

```powershell
.\scripts\Update.ps1                 # backup → build --pull → down host-fwd → up -d
```

Full clean rebuild (keeps volumes, discards images):

```powershell
.\scripts\Reset-Stack.ps1 -Force
```

### Stopping

```powershell
.\scripts\Stop.ps1                   # compose stop, containers remain
.\scripts\Stop.ps1 -Down             # compose down, containers removed
```

Volumes are **always kept** by these scripts.

### Backups

```powershell
.\scripts\Backup.ps1                 # exports hermes-data + hermes-workspace to O:\hermes\backups\
.\scripts\Backup.ps1 -IncludeEnv     # also copies .env (contains secrets)
```

Each backup is a `.tar.gz` with a `.sha256` sidecar. `Restore.ps1` verifies the hash before importing.

```powershell
.\scripts\Restore.ps1 -Volume hermes-data -Archive O:\hermes\backups\hermes-data-YYYYMMDD-HHMMSS.tar.gz -Force
```

### Never do this

```powershell
podman restart hermes        # ✘ orphans hermes-host-fwd (network_mode: service:hermes)
podman rm hermes             # ✘ fails with "has dependent containers"
```

Both commands break the sidecar's network namespace binding. The safe patterns:

```powershell
# For config-only changes:
.\scripts\Sync-Config.ps1 -Push

# For image/compose changes:
.\scripts\Update.ps1

# For env-only changes:
podman rm -f hermes-host-fwd
podman compose --env-file O:\hermes\.env up -d --force-recreate hermes
```

`Remove-HostFwd` is called automatically by `Update.ps1`, `Initialize.ps1`, and `Reset-Stack.ps1`.

---

## Updating

### Base image refresh (new Hermes release)

```powershell
.\scripts\Update.ps1
```

This pulls `nousresearch/hermes-agent:latest`, rebuilds `localhost/hermes-agent:local`, removes `hermes-host-fwd`, recreates the stack. Volumes stay.

After the update, run `Sync-Config.ps1 -Pull` to diff the newly-baked config against your live one. Upstream sometimes adds new keys; keep your customizations, cherry-pick anything new.

### Pinning base images

Once the stack is working:

```ini
# O:\hermes\.env
HERMES_BASE_IMAGE=docker.io/nousresearch/hermes-agent@sha256:abc123...
SEARXNG_BASE_IMAGE=docker.io/searxng/searxng@sha256:def456...
```

Then `Update.ps1` uses exactly those digests. Uncomment to pull `:latest` again if you want to try a new release.

### Full teardown (nuclear option)

```powershell
.\scripts\Teardown.ps1                     # confirms, backs up, removes everything
.\scripts\Teardown.ps1 -KeepVolumes        # keep data, discard images/networks
.\scripts\Teardown.ps1 -KeepVolumes -KeepImages  # just remove containers
.\scripts\Teardown.ps1 -DryRun             # preview only
```

`Teardown.ps1` scrubs the placeholder `FIRECRAWL_API_KEY=fc-yourkeyhere` from `.env` but preserves real keys.

---

## Troubleshooting

Real symptoms from this exact stack, in order of frequency.

| Symptom | Cause | Fix |
|---|---|---|
| Agent uses `Search Files` / `Terminal` for Obsidian/files/inbox, returns `.bashrc` / `.gnupg` | `tool_search` is `auto`; small models skip discovery and fall back to sandbox-local file tools | `tools.tool_search.enabled: off` in `config.yaml`, then `Sync-Config.ps1 -Push` and open a **new** session |
| "The Obsidian helper isn't available in this session" | Same as above, or `skills.disabled: [obsidian]` | Ensure `tool_search: off`; comment out `obsidian` from `skills.disabled` |
| `Web Extract` fails in ~0.3s with 401 | `FIRECRAWL_API_KEY` is a placeholder or invalid | `podman exec hermes env \| Select-String FIRECRAWL` — must not be `fc-yourkeyhere`. Update `.env`, then `podman compose up -d --force-recreate hermes` |
| `Web Extract` fails in ~0.1s with no HTTP error | `extract_backend` unset (falls back to broken local Chromium) OR `docker_network: false` | Set `web.extract_backend: firecrawl` AND `terminal.docker_network: true`; push and restart |
| `Terminal` returns empty in <0.3s | `terminal.docker_network: false` → `--network=none` sandbox | Set `docker_network: true`, push, restart |
| MCP tools missing in Hermes | `tool_search: auto`, or MCP toolset missing from `toolsets` / `platform_toolsets.cli` | `podman exec hermes hermes mcp list`; check `toolsets` and `tool_search.enabled: off` |
| Containers appear as `<uuid>_hermes` instead of `hermes` | A failed `compose up --force-recreate` couldn't remove `hermes` while `hermes-host-fwd` depended on it | Scripts tolerate this (`Get-HermesContainer` in `_common.ps1`). To normalize: `Reset-Stack.ps1` |
| `has dependent containers which must be removed` | `hermes-host-fwd` shares `hermes`'s network namespace | `podman rm -f hermes-host-fwd` first, then `podman rm -f hermes`. Or `Reset-Stack.ps1` |
| `host-fwd -> files MCP` FAILs (port 8090/8091 dead) | host-fwd orphaned by `podman restart hermes` | `podman rm -f hermes-host-fwd` then `podman compose up -d` |
| `Invalid Host` from files/inbox | host-fwd not running | `podman ps`; if missing: `podman compose --env-file O:\hermes\.env up -d` |
| `Docker is not available in this environment` from `Terminal` | Podman socket not mounted or permission denied | `podman logs hermes \| Select-String stage2-hook`; check `PODMAN_SOCKET` in `.env`; check `HERMES_UID` |
| Socket `permission denied` | SELinux label OR wrong UID | `podman machine ssh -- getenforce`; fallback: `HERMES_UID=0` + `HERMES_GID=0` in `.env`, then `Update.ps1` (less isolated) |
| Obsidian TLS/401 | Cert wrong, key wrong, or REST API not running on host | `podman exec hermes curl -sk -m 5 -w "%{http_code}" -H "Authorization: Bearer $OBSIDIAN_API_KEY" https://127.0.0.1:27124/` — expect `200` |
| `hermes-init` exits 1 (chown permission denied) | Volume owned by wrong UID from an old deployment | `podman run --rm --user 0:0 --security-opt label=disable -v hermes-data:/opt/data -v hermes-workspace:/workspace docker.io/library/alpine:3.22 chown -R 10000:10000 /opt/data /workspace` |
| Config changes ignored | Volume copy wins over baked image | Run `Sync-Config.ps1 -Push` |
| `Cannot connect to Podman` | Machine stopped | `podman machine start`; if Hyper-V: `$env:CONTAINERS_MACHINE_PROVIDER='hyperv'` |
| Sandbox image pull fails | Unqualified image name | Set `terminal.docker_image` to a fully-qualified ref; rootless Podman can't resolve short names without a TTY |
| `⚠ install out of sync (pnpm: not installed or outdated)` | Upstream base image expects pnpm for a bundled artifact | Cosmetic. Ignore unless tool failures accompany it. |
| `Dashboard: WARNING: Operation is not valid...` from `Status.ps1` | PowerShell `Invoke-WebRequest` quirk with `-MaximumRedirection 0` | Cosmetic. Dashboard is up if `HERMES_DASHBOARD_READY port=9119` appears in `podman logs hermes` |
| `podman machine init` fails with Hyper-V permission error | `podman system hyperv-prep` was never run | In admin PowerShell: `podman system hyperv-prep` |
| `podman machine init` says `podman-machine-default already exists` | A previous machine is registered in Hyper-V | `podman machine rm podman-machine-default --force` then retry |

### Verifying a fix

After any change, run all three:

```powershell
.\scripts\Status.ps1                    # is the container healthy? logs clean?
.\scripts\Test-Hermes.ps1               # all 11 checks green?
.\scripts\Sync-Config.ps1 -Pull         # does the live config match what you edited?
```

Then open a **new** Hermes session. Tool lists and skill content are cached per session; an existing chat will keep using stale tools until you start a new one.

---

## Scripts reference

Every script sources `scripts\_common.ps1` and calls `Assert-DeploymentPrerequisites` (rootless check, O: junction check, host-share warning).

| Script | Flags | What it does |
|---|---|---|
| `Preflight.ps1` | — | Read-only checks: rootless, junction, compose, container limits, socket, SELinux, host.containers.internal |
| `Initialize.ps1` | `-SkipPull` | First-time install: env validation → build → up → wait for dashboard |
| `Update.ps1` | `-SkipBackup`, `-Prune` | Backup → build `--pull` → remove host-fwd → up -d |
| `Reset-Stack.ps1` | `-Backup`, `-Pull`, `-SkipSync`, `-SkipTest`, `-Force` | Nuke containers/networks/images by compose label → rebuild `--no-cache` → push config → test. Volumes kept. |
| `Sync-Config.ps1` | `-Pull`, `-Push`, `-NoRestart` | Copy `config.yaml` between repo and `hermes-data` volume. Uses resolver so UUID-prefixed containers work. |
| `Status.ps1` | — | Containers, volumes, live logs, dashboard HTTP check, key presence |
| `Test-Hermes.ps1` | — | 11 checks: 3 containers, SearXNG JSON, Podman socket, sandbox, 3 MCP forwards, Ollama, keys |
| `Backup.ps1` | `-Destination`, `-IncludeEnv` | Stop hermes → export 2 volumes → tar.gz + sha256 → start hermes |
| `Restore.ps1` | `-Volume`, `-Archive`, `-Force` | Verify sha256 → import archive into volume |
| `Stop.ps1` | `-Down` | `compose stop` or `compose down`. Volumes always kept. |
| `Teardown.ps1` | `-DryRun`, `-Force`, `-KeepVolumes`, `-KeepImages`, `-SkipBackup` | Full teardown with backups and placeholder scrub. Confirms with `TEARDOWN`. |

### `Get-HermesContainer` (in `_common.ps1`)

Resolves the running `hermes` container tolerating UUID-prefixed names left behind by a failed `compose up --force-recreate`:

```powershell
$hermes = Get-HermesContainer
if ($hermes -ne 'hermes') { Write-Warning "Running as '$hermes' — consider Reset-Stack.ps1" }
```

All scripts that touch `hermes` by name use this resolver, so they keep working even when the container is misnamed. `Reset-Stack.ps1` is the only thing that *normalizes* the name.

---

## Known limitations

- **`openspec` MCP is disabled.** The `openspec-mcp-server` binary isn't in the base image. Enabling it requires a derived image with the binary and a bind-mounted project directory — not done here.
- **`inbox` reuses `FILES_MCP_KEY`.** If your inbox server supports a distinct token, split it in `.env` and `docker-compose.yml`.
- **Web Extract requires Firecrawl.** There is no local extractor in this stack. The `browser-use` path (Playwright in the sandbox) is broken because the sandbox image `nikolaik/python-nodejs` doesn't ship Chromium. If you want browser-based extraction, swap to `mcr.microsoft.com/playwright/python:v1.55.0-jammy` for the sandbox image and remove `extract_backend: firecrawl`.
- **Not tested against a real Podman on all hosts.** The stack is validated against rootless Podman on Hyper-V with SELinux-enforcing Fedora CoreOS. Rootful, WSL2, or non-SELinux hosts may need adjustments (`label=disable` may be unnecessary).
- **Windows host shares reduce isolation.** The scripts warn about `9p` mounts in `Assert-NoHostShares`. Keep them disabled unless you're intentionally sharing a directory into the VM.

---

## One-page cheat sheet

```powershell
# First install
.\scripts\Preflight.ps1
.\scripts\Initialize.ps1
.\scripts\Sync-Config.ps1 -Push
.\scripts\Test-Hermes.ps1

# After editing config.yaml
.\scripts\Sync-Config.ps1 -Push

# After editing compose or Dockerfile
.\scripts\Update.ps1

# After editing .env only
podman rm -f hermes-host-fwd
podman compose --env-file O:\hermes\.env up -d --force-recreate hermes

# Something is weird
.\scripts\Status.ps1
.\scripts\Test-Hermes.ps1
podman logs hermes --tail 200

# Full rebuild (volumes kept)
.\scripts\Reset-Stack.ps1 -Force

# Backup before anything risky
.\scripts\Backup.ps1 -IncludeEnv
```

The two commands that solve 90% of "MCP doesn't work":

```powershell
# Confirm live config matches repo
.\scripts\Sync-Config.ps1 -Pull
# Diff against repo config.yaml; if tool_search or extract_backend differ, push:
.\scripts\Sync-Config.ps1 -Push
# Then open a NEW chat session.
```
