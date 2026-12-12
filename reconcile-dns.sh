#!/usr/bin/env bash
# Reconcile the DuckDNS A record to the host's Tailscale IPv4 address only.
# Never publishes public IPv4 or IPv6 addresses, and never passes the token in CLI args.
set -Eeuo pipefail
set +x

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

env_file="${ENV_FILE:-/opt/traefik/.env}"
token_file="${TOKEN_FILE:-/opt/traefik/secrets/duckdns_token}"

[[ -r "$env_file" ]] || die "Cannot read $env_file"
[[ -r "$token_file" ]] || die "Cannot read $token_file"

for cmd in tailscale curl dig python3 getent; do
    command -v "$cmd" >/dev/null || die "Missing required command: $cmd"
done

subdomain=$(awk -F= '/^DUCKDNS_SUBDOMAIN=/{sub(/^[^=]*=/,""); print; exit}' "$env_file")
[[ $subdomain =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "Invalid DUCKDNS_SUBDOMAIN: '$subdomain'"
[[ "$subdomain" != "your-subdomain" ]] || die "Set DUCKDNS_SUBDOMAIN in $env_file"

tailscale_ip=$(tailscale ip -4 2>/dev/null | head -n1 || true)
[[ -n "$tailscale_ip" ]] || die "Could not determine Tailscale IPv4 via 'tailscale ip -4'"

python3 - "$tailscale_ip" <<'PY'
import ipaddress, sys
ip = ipaddress.IPv4Address(sys.argv[1])
if ip not in ipaddress.IPv4Network("100.64.0.0/10"):
    sys.exit(f"Refusing to publish non-Tailscale IPv4 address: {ip}")
PY

fqdn="${subdomain}.duckdns.org"
wildcard_probe="wildcard-check.${fqdn}"

duckdns_call() {
    local query="$1"
    local resp
    # Pass token via curl stdin config so it never appears in process args or logs.
    resp=$(python3 - "$token_file" "$query" <<'PY' | curl -fsS --max-time 20 --config -
import sys, urllib.parse
token_path, extra_query = sys.argv[1], sys.argv[2]
with open(token_path, "r", encoding="utf-8") as f:
    token = f.read().strip()
if not token or "replace-with" in token.lower():
    sys.exit("DuckDNS token file is empty or contains a placeholder")
url = f"https://www.duckdns.org/update?{extra_query}&token={urllib.parse.quote(token, safe='')}"
print(f'url = "{url}"')
PY
    )
    [[ "$resp" == "OK" ]] || die "DuckDNS API returned '$resp' for $fqdn"
}

current_a=$(dig +short +time=5 +tries=2 @1.1.1.1 A "$fqdn" | grep -E '^[0-9.]+$' | head -n1 || true)
current_aaaa=$(dig +short +time=5 +tries=2 @1.1.1.1 AAAA "$fqdn" | grep -E ':' | head -n1 || true)

if [[ -n "$current_aaaa" ]]; then
    echo "Clearing existing IPv6 (AAAA) record on $fqdn so no public IPv6 is published..."
    duckdns_call "domains=${subdomain}&clear=true"
    current_a=""
fi

if [[ "$current_a" != "$tailscale_ip" ]]; then
    echo "Updating DuckDNS A record: $fqdn -> $tailscale_ip"
    duckdns_call "domains=${subdomain}&ip=${tailscale_ip}"
else
    echo "DuckDNS A record already points to $tailscale_ip ($fqdn)"
fi

# Verify public DNS propagation for base and wildcard subdomain (IPv4 only, no IPv6).
verified=0
for _ in 1 2 3 4 5 6; do
    base_a=$(dig +short +time=5 +tries=2 @1.1.1.1 A "$fqdn" | grep -E '^[0-9.]+$' | head -n1 || true)
    base_aaaa=$(dig +short +time=5 +tries=2 @1.1.1.1 AAAA "$fqdn" | grep -E ':' | head -n1 || true)
    wild_a=$(dig +short +time=5 +tries=2 @1.1.1.1 A "$wildcard_probe" | grep -E '^[0-9.]+$' | head -n1 || true)
    if [[ "$base_a" == "$tailscale_ip" && "$wild_a" == "$tailscale_ip" && -z "$base_aaaa" ]]; then
        verified=1
        break
    fi
    sleep 5
done

[[ "$verified" -eq 1 ]] || die "DNS verification failed for $fqdn (A=$base_a, wildcard A=$wild_a, AAAA=$base_aaaa, expected $tailscale_ip)"
echo "Verified public DNS: $fqdn and *.$fqdn -> $tailscale_ip (no AAAA)"

# Check local system resolver for router DNS rebinding protection blocking 100.64.0.0/10.
local_a=$(getent ahostsv4 "$wildcard_probe" 2>/dev/null | awk '{print $1; exit}' || true)
if [[ "$local_a" != "$tailscale_ip" ]]; then
    echo "Warning: Local resolver returned '${local_a:-nothing}' for $wildcard_probe (expected $tailscale_ip)." >&2
    echo "Warning: Your router/ISP DNS may enforce DNS rebinding protection on 100.64.0.0/10." >&2
    echo "Warning: Configure Tailscale Global Nameservers (e.g. 1.1.1.1) or allow duckdns.org in your router." >&2
else
    echo "Verified local DNS resolution: $wildcard_probe -> $local_a"
fi
