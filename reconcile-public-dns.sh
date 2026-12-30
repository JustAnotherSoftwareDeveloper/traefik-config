#!/usr/bin/env bash
# Reconcile the public DuckDNS A record to the host's current residential public IPv4.
# Fail-closed against VPNs, active Tailscale exit nodes, non-global IPs, and IPv6 leaks.
# Never modifies the private Tailscale DuckDNS subdomain and never exposes secrets in argv/logs.
set -Eeuo pipefail
set +x

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

env_file="${ENV_FILE:-/opt/traefik/.env}"
token_file="${TOKEN_FILE:-/opt/traefik/secrets/duckdns_token}"
verify_attempts="${VERIFY_ATTEMPTS:-6}"
verify_sleep="${VERIFY_SLEEP_SEC:-5}"

[[ -r "$env_file" ]] || die "Cannot read $env_file"

read_env() {
    local key="$1"
    awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); gsub(/\r$/, ""); print; exit }' "$env_file"
}

public_enabled="$(read_env PUBLIC_INGRESS_ENABLED)"
if [[ "${public_enabled,,}" != "true" ]]; then
    echo "Public ingress is disabled (PUBLIC_INGRESS_ENABLED=${public_enabled:-false}); skipping public DNS reconciliation."
    exit 0
fi

[[ -r "$token_file" ]] || die "Cannot read $token_file"

for cmd in tailscale ip curl dig python3; do
    command -v "$cmd" >/dev/null || die "Missing required command: $cmd"
done

private_subdomain="$(read_env DUCKDNS_SUBDOMAIN)"
public_subdomain="$(read_env PUBLIC_DUCKDNS_SUBDOMAIN)"
public_bind_ip="$(read_env PUBLIC_BIND_IP)"

validate_subdomain() {
    local name="$1"
    local val="$2"
    [[ $val =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "Invalid ${name}: '${val}'"
    case "${val,,}" in
        your-subdomain|your-private-subdomain|your-public-subdomain|example|changeme)
            die "Set ${name} to a real DuckDNS subdomain in $env_file"
            ;;
    esac
}

validate_subdomain "DUCKDNS_SUBDOMAIN" "$private_subdomain"
validate_subdomain "PUBLIC_DUCKDNS_SUBDOMAIN" "$public_subdomain"

[[ "$public_subdomain" != "$private_subdomain" ]] || \
    die "PUBLIC_DUCKDNS_SUBDOMAIN ('${public_subdomain}') must differ from DUCKDNS_SUBDOMAIN"

[[ -n "$public_bind_ip" ]] || die "PUBLIC_BIND_IP is empty in $env_file"

# Verify PUBLIC_BIND_IP is a valid non-loopback, non-Tailscale IPv4 assigned to a host interface.
addr_dump="$(ip -4 -o addr show)"
bind_iface="$(python3 - "$public_bind_ip" "$addr_dump" <<'PY'
import ipaddress, sys

raw_ip, addr_dump = sys.argv[1], sys.argv[2]
try:
    ip = ipaddress.IPv4Address(raw_ip)
except ValueError:
    sys.exit(f"Invalid PUBLIC_BIND_IP: {raw_ip}")

if ip.is_unspecified or ip.is_loopback or ip in ipaddress.IPv4Network("100.64.0.0/10"):
    sys.exit(f"PUBLIC_BIND_IP cannot be unspecified, loopback, or Tailscale CGNAT: {ip}")

matched = []
for line in addr_dump.splitlines():
    parts = line.split()
    if len(parts) < 4:
        continue
    iface = parts[1]
    addr = parts[3].split("/", 1)[0]
    if addr == str(ip):
        if iface == "lo" or iface.startswith("tailscale"):
            sys.exit(f"PUBLIC_BIND_IP {ip} is assigned to disallowed interface '{iface}'")
        matched.append(iface)

if not matched:
    sys.exit(f"PUBLIC_BIND_IP {ip} is not currently assigned to any local host interface")

print(matched[0])
PY
)"

# Guard 1: Abort if a Tailscale exit node is active.
ts_status_json="$(tailscale status --json)" || die "Failed to query 'tailscale status --json'"
python3 - "$ts_status_json" <<'PY'
import json, sys

try:
    data = json.loads(sys.argv[1])
except json.JSONDecodeError as exc:
    sys.exit(f"Invalid JSON from tailscale status --json: {exc}")

if data.get("ExitNodeStatus") is not None:
    sys.exit("Refusing public DNS update while a Tailscale exit node is active (ExitNodeStatus is set)")
PY

# Guard 2: Abort if outbound IPv4 routing leaves via a VPN/tunnel or mismatched interface/source IP.
route_info="$(ip -4 route get 1.1.1.1)" || die "Failed to inspect outbound IPv4 route via 'ip -4 route get 1.1.1.1'"
python3 - "$bind_iface" "$public_bind_ip" "$route_info" <<'PY'
import sys

expected_iface, expected_src, route_text = sys.argv[1], sys.argv[2], sys.argv[3]
tokens = route_text.split()

def token_after(key: str) -> str:
    try:
        idx = tokens.index(key)
        return tokens[idx + 1]
    except (ValueError, IndexError):
        return ""

route_dev = token_after("dev")
route_src = token_after("src")

if route_dev != expected_iface or route_src != expected_src:
    sys.exit(
        f"Refusing public DNS update: outbound IPv4 route uses dev='{route_dev}' src='{route_src}' "
        f"(expected dev='{expected_iface}' src='{expected_src}'; VPN or exit node may be active)"
    )
PY

# Discover residential public IPv4 from two independent IPv4-forced sources and require exact match.
cf_trace="$(curl -4 -fsS --max-time 15 https://1.1.1.1/cdn-cgi/trace)" || \
    die "Failed to query primary public IPv4 source (1.1.1.1/cdn-cgi/trace)"
ip_source_1="$(awk -F= '$1 == "ip" { gsub(/\r$/, "", $2); print $2; exit }' <<< "$cf_trace")"

ip_source_2="$(curl -4 -fsS --max-time 15 https://api4.ipify.org | tr -d '[:space:]')" || \
    die "Failed to query secondary public IPv4 source (api4.ipify.org)"

[[ -n "$ip_source_1" && -n "$ip_source_2" ]] || \
    die "Public IPv4 discovery returned an empty value (source1='${ip_source_1}', source2='${ip_source_2}')"

[[ "$ip_source_1" == "$ip_source_2" ]] || \
    die "Public IPv4 sources disagreed (source1='${ip_source_1}', source2='${ip_source_2}')"

public_ip="$ip_source_1"

# Strictly validate that the discovered IPv4 is globally routable.
python3 - "$public_ip" <<'PY'
import ipaddress, sys

try:
    ip = ipaddress.IPv4Address(sys.argv[1])
except ValueError:
    sys.exit(f"Discovered public address is not a valid IPv4 address: {sys.argv[1]}")

disallowed_nets = [
    ipaddress.IPv4Network("10.0.0.0/8"),
    ipaddress.IPv4Network("172.16.0.0/12"),
    ipaddress.IPv4Network("192.168.0.0/16"),
    ipaddress.IPv4Network("100.64.0.0/10"),
    ipaddress.IPv4Network("127.0.0.0/8"),
    ipaddress.IPv4Network("169.254.0.0/16"),
]
if (
    not ip.is_global
    or ip.is_private
    or ip.is_loopback
    or ip.is_link_local
    or ip.is_multicast
    or ip.is_reserved
    or ip.is_unspecified
    or any(ip in net for net in disallowed_nets)
):
    sys.exit(f"Refusing to publish non-global IPv4 address: {ip}")
PY

fqdn="${public_subdomain}.duckdns.org"
wildcard_probe="wildcard-check.${fqdn}"

duckdns_call() {
    local query="$1"
    local resp
    # Pass token via curl stdin config over IPv4 so it never appears in argv or logs.
    resp=$(python3 - "$token_file" "$query" <<'PY' | curl -4 -fsS --max-time 20 --config -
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
    [[ "$resp" == "OK" ]] || die "DuckDNS API returned '${resp}' for ${fqdn}"
}

current_a="$(dig +short +time=5 +tries=2 @1.1.1.1 A "$fqdn" | grep -E '^[0-9.]+$' | head -n1 || true)"
current_aaaa="$(dig +short +time=5 +tries=2 @1.1.1.1 AAAA "$fqdn" | grep -E ':' | head -n1 || true)"

if [[ -n "$current_aaaa" ]]; then
    echo "Clearing existing IPv6 (AAAA) record on ${fqdn} so no public IPv6 is published..."
    duckdns_call "domains=${public_subdomain}&clear=true"
    current_a=""
fi

if [[ "$current_a" != "$public_ip" ]]; then
    echo "Updating public DuckDNS A record: ${fqdn} -> ${public_ip}"
    duckdns_call "domains=${public_subdomain}&ip=${public_ip}"
else
    echo "Public DuckDNS A record already points to ${public_ip} (${fqdn})"
fi

# Verify public DNS propagation for apex and wildcard subdomain (IPv4 only, no AAAA).
verified=0
base_a=""
base_aaaa=""
wild_a=""
for (( attempt=1; attempt<=verify_attempts; attempt++ )); do
    base_a="$(dig +short +time=5 +tries=2 @1.1.1.1 A "$fqdn" | grep -E '^[0-9.]+$' | head -n1 || true)"
    base_aaaa="$(dig +short +time=5 +tries=2 @1.1.1.1 AAAA "$fqdn" | grep -E ':' | head -n1 || true)"
    wild_a="$(dig +short +time=5 +tries=2 @1.1.1.1 A "$wildcard_probe" | grep -E '^[0-9.]+$' | head -n1 || true)"
    if [[ "$base_a" == "$public_ip" && "$wild_a" == "$public_ip" && -z "$base_aaaa" ]]; then
        verified=1
        break
    fi
    if (( attempt < verify_attempts )); then
        sleep "$verify_sleep"
    fi
done

[[ "$verified" -eq 1 ]] || \
    die "Public DNS verification failed for ${fqdn} (A=${base_a}, wildcard A=${wild_a}, AAAA=${base_aaaa}, expected ${public_ip})"

echo "Verified public DNS: ${fqdn} and *.${fqdn} -> ${public_ip} (no AAAA)"
