# Bundle changes

## 2026-11-10 (rev 3) - clean reset
- New `scripts/Reset-Stack.ps1`: full teardown in dependency order (host-fwd -> hermes -> init -> searxng, sandboxes, network, built images), `--no-cache` rebuild, start, config push, checks. Volumes are never removed.
- `Remove-HostFwd` helper; Initialize/Update/Sync-Config remove the sidecar before `up -d` (Podman refuses to recreate `hermes` while a container sharing its network namespace exists).

## 2026-11-10 (rev 2) - hermes-init failed on an existing volume
- `hermes-init`: `label=disable`, plus `DAC_READ_SEARCH` and `FOWNER`; chown errors now warn instead of failing the whole stack.

## 2026-11-10 - tool/MCP fixes
- config.yaml rebuilt from the known-good Docker config: restored `mcp-files`/`mcp-obsidian`/`mcp-openspec` in `toolsets` and `obsidian`/`files`/`inbox`/`openspec` in `platform_toolsets.cli` (without these Hermes exposes no MCP tools), plus Obsidian read paths and tool allowlists.
- Restored the `host-fwd` socat sidecar (now targets `host.containers.internal`). Obsidian/files/inbox MCP use `127.0.0.1` again (cert is issued for 127.0.0.1; files/inbox reject other Host headers). Obsidian TLS verification is back on.
- `files` MCP is a native `url:` entry again (the `npx mcp-remote` variant needed `--allow-http` and extra network at startup).
- `FILES_MCP_KEY` is now passed into the container (it was never in compose, so files/inbox auth could not work) and is required by `Initialize.ps1`.
- Sandbox image fully qualified (`docker.io/nikolaik/python-nodejs:...`); the unverified `nousresearch/hermes-sandbox:desktop` is gone. Terminal limits restored from the Docker config.
- `security_opt: label=disable` on hermes (SELinux in the Podman VM blocks socket access otherwise); `DOCKER_HOST`/`CONTAINER_HOST` point at the mounted socket; `docker` shim added in the image if the base has none.
- `02-socket-group.sh` converted from CRLF to LF (a CR in the shebang made the hook fail silently) and baked into the image instead of bind-mounted from Windows.
- Hermes runs as the image's unprivileged user by default (`HERMES_UID/GID` default 10000; set both to 0 in `.env` as a fallback).
- Restored `shm_size`, memory/CPU/pids limits on hermes.
- `Sync-Config.ps1` now chowns the pushed config to 10000:10000 and restarts through compose so the sidecar returns.
- New `Test-Hermes.ps1`; Preflight checks the Podman socket and SELinux mode.
- `.env` also accepts the old `HERMES_IMAGE` / `SEARXNG_IMAGE` names.

## Earlier
- Named volumes only; config and Obsidian CA baked into derived images; guarded Podman machine scripts; secrets in `O:\hermes\.env`.
