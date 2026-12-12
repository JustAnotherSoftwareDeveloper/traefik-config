#!/usr/bin/env bash
# Wait until tailscaled is running and the configured Tailscale IPv4 address is
# bound to a local interface before Traefik attempts to publish ${TAILSCALE_IP}:443.
set -Eeuo pipefail

env_file="${1:-/opt/traefik/.env}"
[[ -r "$env_file" ]] || { echo "Error: Missing $env_file" >&2; exit 1; }

expected_ip=$(awk -F= '/^TAILSCALE_IP=/{sub(/^[^=]*=/,""); print; exit}' "$env_file")
[[ -n "$expected_ip" ]] || { echo "Error: TAILSCALE_IP is empty in $env_file" >&2; exit 1; }

deadline=$((SECONDS + 60))
while (( SECONDS < deadline )); do
    live_ip=$(tailscale ip -4 2>/dev/null | head -n1 || true)
    if [[ -n "$live_ip" ]]; then
        if [[ "$live_ip" != "$expected_ip" ]]; then
            echo "Error: Tailscale IP changed ($expected_ip -> $live_ip). Rerun install.sh to update .env and DuckDNS." >&2
            exit 1
        fi
        if ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$expected_ip"; then
            exit 0
        fi
    fi
    sleep 2
done

echo "Error: Timed out waiting for Tailscale IPv4 $expected_ip on host interfaces" >&2
exit 1
