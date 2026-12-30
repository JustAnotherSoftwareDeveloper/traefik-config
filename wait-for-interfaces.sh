#!/usr/bin/env bash
# Wait until configured Tailscale IPv4 (and, when PUBLIC_INGRESS_ENABLED=true,
# the reserved LAN PUBLIC_BIND_IP) are assigned to host interfaces before Traefik starts.
set -Eeuo pipefail

env_file="${1:-/opt/traefik/.env}"
timeout_sec="${WAIT_TIMEOUT_SEC:-60}"
[[ -r "$env_file" ]] || { echo "Error: Missing $env_file" >&2; exit 1; }

read_env() {
    local key="$1"
    awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); gsub(/\r$/, ""); print; exit }' "$env_file"
}

expected_ts_ip="$(read_env TAILSCALE_IP)"
[[ -n "$expected_ts_ip" ]] || { echo "Error: TAILSCALE_IP is empty in $env_file" >&2; exit 1; }

public_enabled="$(read_env PUBLIC_INGRESS_ENABLED)"
public_bind_ip=""
if [[ "${public_enabled,,}" == "true" ]]; then
    public_bind_ip="$(read_env PUBLIC_BIND_IP)"
    [[ -n "$public_bind_ip" ]] || { echo "Error: PUBLIC_BIND_IP is empty while PUBLIC_INGRESS_ENABLED=true in $env_file" >&2; exit 1; }
    python3 - "$public_bind_ip" "$expected_ts_ip" <<'PY'
import ipaddress, sys
pub_raw, ts_raw = sys.argv[1], sys.argv[2]
try:
    pub = ipaddress.IPv4Address(pub_raw)
except ValueError:
    sys.exit(f"Error: Invalid PUBLIC_BIND_IP: {pub_raw}")
if pub.is_unspecified or pub.is_loopback or pub in ipaddress.IPv4Network("100.64.0.0/10") or pub_raw == ts_raw:
    sys.exit(f"Error: Disallowed PUBLIC_BIND_IP: {pub}")
PY
fi

has_ts_ip() {
    local live_ip
    live_ip="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
    [[ -n "$live_ip" ]] || return 1
    if [[ "$live_ip" != "$expected_ts_ip" ]]; then
        echo "Error: Tailscale IP changed ($expected_ts_ip -> $live_ip). Rerun install.sh to update .env and DuckDNS." >&2
        exit 1
    fi
    ip -4 -o addr show | awk '{split($4, a, "/"); print a[1]}' | grep -Fxq "$expected_ts_ip"
}

has_public_bind_ip() {
    ip -4 -o addr show | awk -v target="$public_bind_ip" '
        {
            iface = $2
            split($4, a, "/")
            if (a[1] == target && iface != "lo" && iface !~ /^tailscale/) {
                found = 1
                exit 0
            }
        }
        END { exit(found ? 0 : 1) }
    '
}

deadline=$((SECONDS + timeout_sec))
while true; do
    ts_ready=0
    pub_ready=1

    if has_ts_ip; then
        ts_ready=1
    fi

    if [[ -n "$public_bind_ip" ]]; then
        pub_ready=0
        if has_public_bind_ip; then
            pub_ready=1
        fi
    fi

    if (( ts_ready == 1 && pub_ready == 1 )); then
        exit 0
    fi

    if (( SECONDS >= deadline )); then
        break
    fi
    sleep 2
done

if ! has_ts_ip; then
    echo "Error: Timed out waiting for Tailscale IPv4 ${expected_ts_ip} on host interfaces" >&2
fi
if [[ -n "$public_bind_ip" ]] && ! has_public_bind_ip; then
    echo "Error: Timed out waiting for LAN IPv4 ${public_bind_ip} on a non-loopback, non-Tailscale host interface" >&2
fi
exit 1
