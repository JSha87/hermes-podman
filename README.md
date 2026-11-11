# Hermes Agent on rootless Podman (Windows 11)

Hermes + SearXNG on a rootless Podman machine (Hyper-V). State lives in named volumes; config, the Obsidian CA certificate and the socket-group hook are baked into the images. Dashboard (`http://localhost:9119`) and API (`http://localhost:8642`) are published to loopback only.

```
Windows: Ollama :11434, Obsidian REST :27124, files MCP :8090, inbox MCP :8091
            ^ host.containers.internal
Podman VM (rootless)
  agent-net
    hermes  --(127.0.0.1 via host-fwd sidecar)--> Obsidian / files / inbox
       |    --(/var/run/docker.sock = rootless podman.sock)--> disposable sandbox containers
       +--> searxng :8080
```

## Prerequisites
- Podman CLI + machine installed per your guide (data on `O:`), PowerShell 7, standalone `docker-compose` on PATH.
- Put the Obsidian CA cert at `obsidian\obsidian-local-rest-api.crt`.
- A real `OBSIDIAN_API_KEY` and `FILES_MCP_KEY` in `O:\hermes\.env` (see `.env.example`).
- Podman's user socket enabled in the VM: `podman machine ssh -- systemctl --user enable --now podman.socket`

## Install / update
```powershell
.\scripts\Preflight.ps1
.\scripts\Initialize.ps1          # builds images, starts the stack
.\scripts\Sync-Config.ps1 -Push   # REQUIRED if the hermes-data volume already existed: pushes config.yaml into it
.\scripts\Status.ps1
.\scripts\Test-Hermes.ps1         # SearXNG, Podman socket, Obsidian/files/inbox forwards, Ollama
```
After editing `config.yaml`: `.\scripts\Sync-Config.ps1 -Push`. After editing compose or a Dockerfile: `.\scripts\Update.ps1`.
Full clean rebuild (keeps volumes): `.\scripts\Reset-Stack.ps1 [-Backup] [-Pull] [-Force]`.
Other scripts: `Stop.ps1 [-Down]`, `Backup.ps1`, `Restore.ps1`.

## How tools and MCP are wired
- **Toolsets:** `config.yaml` lists the MCP toolsets under `toolsets` and `platform_toolsets.cli`. Removing them hides the MCP tools even when the servers connect.
- **Host MCP servers:** Hermes reaches Obsidian/files/inbox on `127.0.0.1` inside its own network namespace. The `host-fwd` sidecar shares that namespace and relays to `host.containers.internal`. This is needed because the Obsidian certificate is issued for 127.0.0.1 and the files/inbox servers reject other `Host` headers.
- **Web search:** `web.backend: searxng`, URL from `SEARXNG_URL=http://searxng:8080`, JSON format enabled in `searxng/settings.yml`.
- **Terminal:** `terminal.backend: docker` talks to the rootless Podman socket mounted at `/var/run/docker.sock`. That socket is full control of this Podman user's containers (the VM has no Windows shares, so Windows files stay out of reach). Sandboxes use `docker.io/nikolaik/python-nodejs:python3.11-nodejs20` with networking off (`docker_network: false`).

## Troubleshooting
| Symptom | Check |
|---|---|
| MCP tools missing in Hermes | `podman exec hermes hermes mcp list`; confirm toolset entries in the live config (`Sync-Config.ps1 -Pull`) |
| `Invalid Host` from files/inbox | host-fwd not running: `podman ps`, then `podman compose --env-file O:\hermes\.env up -d` |
| Obsidian TLS/401 | key in `.env`; cert file; `Test-Hermes.ps1` forward check |
| Socket `permission denied` | `podman logs hermes \| Select-String stage2-hook`; SELinux label (`getenforce`); fallback: `HERMES_UID=0` and `HERMES_GID=0` in `.env`, then `Update.ps1` |
| Sandbox image pull fails | image must be fully qualified; `podman exec hermes docker pull <image>` |
| `hermes-init` exits 1 (chown permission denied) | `podman logs hermes-init`; repair once: `podman run --rm --user 0:0 --security-opt label=disable -v hermes-data:/opt/data -v hermes-workspace:/workspace docker.io/library/alpine:3.22 chown -R 10000:10000 /opt/data /workspace` |
| `has dependent containers which must be removed` | the host-fwd sidecar shares hermes' network namespace: `podman rm -f hermes-host-fwd`, or run `Reset-Stack.ps1` |
| Config changes ignored | the volume copy wins over the baked one: run `Sync-Config.ps1 -Push` |
| `Cannot connect to Podman` | `podman machine start`; set `CONTAINERS_MACHINE_PROVIDER=hyperv` for your terminal if the machine is Hyper-V |

## Notes
- Pin `HERMES_BASE_IMAGE` / `SEARXNG_BASE_IMAGE` to a tag or digest once things work; `:latest` can change config schema under you.
- `openspec` MCP is disabled (binary not in the image).
- `inbox` reuses `FILES_MCP_KEY`; give it its own key if your inbox server supports one.
- Not tested against a real Podman here: run `Preflight.ps1` and `Test-Hermes.ps1` as the gate.
