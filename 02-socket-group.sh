#!/command/with-contenv bash
# Runs as root BEFORE privilege drop: give the unprivileged 'hermes' user access to the mounted
# Podman/Docker socket by adding it to the socket's group. (Hermes issue #16703.)

for sock in /var/run/docker.sock /run/docker.sock; do
    [ -S "$sock" ] || continue
    sock_gid=$(stat -c '%g' "$sock" 2>/dev/null) || continue
    [ -n "$sock_gid" ] || continue

    if id -G hermes 2>/dev/null | tr ' ' '\n' | grep -qx "$sock_gid"; then
        echo "[stage2-hook] hermes already in group $sock_gid for $sock"
        break
    fi

    sock_group=$(getent group "$sock_gid" 2>/dev/null | cut -d: -f1)
    if [ -z "$sock_group" ]; then
        sock_group="hostdocker"
        if ! groupadd -g "$sock_gid" "$sock_group" 2>/dev/null; then
            echo "[stage2-hook] Warning: groupadd failed; skipping."
            break
        fi
    fi

    if usermod -aG "$sock_group" hermes 2>/dev/null; then
        echo "[stage2-hook] Added hermes to group $sock_group (GID $sock_gid)"
    else
        echo "[stage2-hook] Warning: usermod failed; docker backend may fail."
    fi
    break
done
