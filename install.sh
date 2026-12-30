#!/usr/bin/env bash
# Idempotent installer for hardened Traefik (private Tailscale + opt-in public ingress)
# and LinuxServer.io Socket Proxy.
# Run as root from a trusted checkout: sudo bash install.sh [--skip-dns]
set -Eeuo pipefail
set +x
umask 077

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "Run: sudo bash install.sh"

skip_dns=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-dns) skip_dns=1 ;;
        -h|--help)
            echo "Usage: sudo bash install.sh [--skip-dns]"
            exit 0
            ;;
        *) die "Unknown argument: $1" ;;
    esac
    shift
done

src=$(cd -- "$(dirname -- "$0")" && pwd -P)
dest=/opt/traefik
units=/etc/systemd/system
traefik_uid=65532
traefik_gid=65532
unit_names=(
    traefik.service
    traefik-update-check.service
    traefik-update-check.timer
    traefik-public-dns.service
    traefik-public-dns.timer
)

for cmd in docker tailscale systemctl timedatectl python3 curl dig ip ss flock; do
    command -v "$cmd" >/dev/null || die "Missing prerequisite: $cmd"
done
[[ -x /usr/bin/docker ]] || die "Docker must be at /usr/bin/docker"
docker compose version >/dev/null || die "Docker Compose v2 is required"

# Verify compose.yaml and compose.public.yaml pin the exact same Traefik image tag.
python3 - "$src/compose.yaml" "$src/compose.public.yaml" <<'PY'
import pathlib, re, sys

def traefik_images(path: str) -> list[str]:
    text = pathlib.Path(path).read_text(encoding="utf-8")
    return re.findall(r"^\s*image:\s*(traefik:\S+)\s*$", text, flags=re.MULTILINE)

base_imgs = traefik_images(sys.argv[1])
pub_imgs = traefik_images(sys.argv[2])
if len(base_imgs) != 1 or len(pub_imgs) != 1 or base_imgs[0] != pub_imgs[0]:
    sys.exit(
        f"Traefik image tag mismatch between compose.yaml ({base_imgs}) "
        f"and compose.public.yaml ({pub_imgs}); pin both to the exact same tag."
    )
PY

exec 9>/run/lock/traefik-config.lock
flock -n 9 || die "Another traefik-config install/update process is running"

systemctl enable --now docker.service tailscaled.service

version=$(docker version --format '{{.Server.Version}}')
[[ $version =~ ^([0-9]+)\. ]] && (( BASH_REMATCH[1] >= 28 )) ||
    die "Docker Engine 28+ is required (found $version)"

# Verify Tailscale is connected and discover Tailscale IPv4 address.
ts_state=$(tailscale status --json | python3 -c 'import json,sys; print(json.load(sys.stdin).get("BackendState",""))')
[[ "$ts_state" == "Running" ]] || die "Tailscale is not connected (BackendState=$ts_state); run 'sudo tailscale up' first"

tailscale_ip=$(tailscale ip -4 | head -n1)
python3 - "$tailscale_ip" <<'PY'
import ipaddress, sys
ip = ipaddress.IPv4Address(sys.argv[1])
if ip not in ipaddress.IPv4Network("100.64.0.0/10"):
    sys.exit(f"Unexpected Tailscale IPv4 address: {ip}")
PY

# Protect unmanaged installations under /opt/traefik.
if [[ ! -f $dest/.managed-by-traefik-config ]]; then
    for path in "$dest"/compose.yaml "$dest"/traefik.yaml; do
        [[ ! -e $path ]] || die "Existing unmanaged installation found at $path"
    done
    for unit in "${unit_names[@]}"; do
        [[ ! -e $units/$unit ]] || die "Existing unmanaged systemd unit found: $unit"
    done
    install -d -m 0750 -o root -g root "$dest"
    install -d -m 0750 -o root -g "$traefik_gid" "$dest/secrets" "$dest/data"
    install -d -m 0700 -o root -g root "$dest/backups"
    touch "$dest/.managed-by-traefik-config"
else
    install -d -m 0750 -o root -g "$traefik_gid" "$dest/secrets" "$dest/data"
    install -d -m 0700 -o root -g root "$dest/backups"
fi

# Seed /opt/traefik/.env on first install without clobbering existing deployed config.
if [[ ! -e $dest/.env ]]; then
    if [[ -f $src/.env ]]; then
        install -m 0600 -o root -g root "$src/.env" "$dest/.env"
    else
        timezone=$(timedatectl show -p Timezone --value 2>/dev/null || echo "Etc/UTC")
        sed -e "s|^TAILSCALE_IP=.*|TAILSCALE_IP=$tailscale_ip|" \
            -e "s|^TZ=.*|TZ=$timezone|" "$src/.env.example" > "$dest/.env"
        chmod 0600 "$dest/.env"
        chown root:root "$dest/.env"
        echo "Created template $dest/.env — populate DUCKDNS_SUBDOMAIN and ACME_EMAIL, create $dest/secrets/duckdns_token, then rerun: sudo bash install.sh" >&2
        exit 1
    fi
fi

# Seed secret file from checkout if present on first install only.
if [[ ! -e $dest/secrets/duckdns_token && -f $src/secrets/duckdns_token ]]; then
    install -m 0400 -o "$traefik_uid" -g "$traefik_gid" "$src/secrets/duckdns_token" "$dest/secrets/duckdns_token"
fi

# Read PUBLIC_INGRESS_ENABLED (defaults to false for legacy private-only .env files).
public_enabled=$(awk -F= '$1 == "PUBLIC_INGRESS_ENABLED" { sub(/^[^=]*=/, ""); gsub(/\r$/, ""); print tolower($0); exit }' "$dest/.env")
if [[ -z "$public_enabled" ]]; then
    public_enabled="false"
elif [[ "$public_enabled" != "true" && "$public_enabled" != "false" ]]; then
    die "PUBLIC_INGRESS_ENABLED in $dest/.env must be 'true' or 'false' (got '${public_enabled}')"
fi

desired_compose_file="compose.yaml"
if [[ "$public_enabled" == "true" ]]; then
    desired_compose_file="compose.yaml:compose.public.yaml"
fi

# Keep TAILSCALE_IP and COMPOSE_FILE synchronized in /opt/traefik/.env.
python3 - "$dest/.env" "$tailscale_ip" "$desired_compose_file" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
updates = {
    "TAILSCALE_IP": sys.argv[2],
    "COMPOSE_FILE": sys.argv[3],
}
seen = set()
out = []
for line in p.read_text(encoding="utf-8").splitlines():
    matched = False
    for key, val in updates.items():
        if line.startswith(f"{key}="):
            out.append(f"{key}={val}")
            seen.add(key)
            matched = True
            break
    if not matched:
        out.append(line)
for key, val in updates.items():
    if key not in seen:
        out.append(f"{key}={val}")
p.write_text("\n".join(out) + "\n", encoding="utf-8")
PY
chmod 0600 "$dest/.env"
chown root:root "$dest/.env"

# Validate required configuration and secrets before touching running services.
[[ -f $dest/secrets/duckdns_token ]] ||
    die "Missing DuckDNS token file at $dest/secrets/duckdns_token (put your DuckDNS token there with chmod 0400)"

chown "$traefik_uid:$traefik_gid" "$dest/secrets/duckdns_token"
chmod 0400 "$dest/secrets/duckdns_token"

addr_dump=$(ip -4 -o addr show)
python3 - "$dest/.env" "$dest/secrets/duckdns_token" "$tailscale_ip" "$addr_dump" <<'PY'
import ipaddress, pathlib, re, sys

env = {}
for raw in pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
    line = raw.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    env[k.strip()] = v.strip()

ts_ip = sys.argv[3]
addr_dump = sys.argv[4]

placeholders = {"your-subdomain", "your-private-subdomain", "your-public-subdomain", "example", "changeme"}

sub = env.get("DUCKDNS_SUBDOMAIN", "")
if not re.fullmatch(r"[a-z0-9]([a-z0-9-]*[a-z0-9])?", sub) or sub.lower() in placeholders:
    sys.exit("Set a valid DUCKDNS_SUBDOMAIN in /opt/traefik/.env")

email = env.get("ACME_EMAIL", "")
if "@" not in email or email == "you@example.com":
    sys.exit("Set a valid ACME_EMAIL in /opt/traefik/.env")

ca = env.get("ACME_CA_SERVER", "")
if not ca.startswith("https://"):
    sys.exit("Set a valid HTTPS ACME_CA_SERVER in /opt/traefik/.env")

token = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8").strip()
if not token or "replace" in token.lower() or "your-" in token.lower():
    sys.exit("DuckDNS token in /opt/traefik/secrets/duckdns_token is empty or a placeholder")

pub_enabled = env.get("PUBLIC_INGRESS_ENABLED", "false").lower()
if pub_enabled not in ("true", "false"):
    sys.exit("PUBLIC_INGRESS_ENABLED must be 'true' or 'false'")

if pub_enabled == "true":
    pub_sub = env.get("PUBLIC_DUCKDNS_SUBDOMAIN", "")
    if not re.fullmatch(r"[a-z0-9]([a-z0-9-]*[a-z0-9])?", pub_sub) or pub_sub.lower() in placeholders:
        sys.exit("Set a valid PUBLIC_DUCKDNS_SUBDOMAIN in /opt/traefik/.env when PUBLIC_INGRESS_ENABLED=true")
    if pub_sub == sub:
        sys.exit("PUBLIC_DUCKDNS_SUBDOMAIN must differ from DUCKDNS_SUBDOMAIN")

    pub_ca = env.get("PUBLIC_ACME_CA_SERVER", "")
    if not pub_ca.startswith("https://"):
        sys.exit("Set a valid HTTPS PUBLIC_ACME_CA_SERVER in /opt/traefik/.env when PUBLIC_INGRESS_ENABLED=true")

    pub_bind_raw = env.get("PUBLIC_BIND_IP", "")
    try:
        pub_bind = ipaddress.IPv4Address(pub_bind_raw)
    except ValueError:
        sys.exit(f"Set a valid IPv4 PUBLIC_BIND_IP in /opt/traefik/.env (got '{pub_bind_raw}')")

    rfc1918 = (
        ipaddress.IPv4Network("10.0.0.0/8"),
        ipaddress.IPv4Network("172.16.0.0/12"),
        ipaddress.IPv4Network("192.168.0.0/16"),
    )
    if (
        pub_bind.is_unspecified
        or pub_bind.is_loopback
        or pub_bind in ipaddress.IPv4Network("100.64.0.0/10")
        or str(pub_bind) == ts_ip
        or not any(pub_bind in net for net in rfc1918)
    ):
        sys.exit(f"PUBLIC_BIND_IP must be a reserved RFC1918 LAN IPv4 (never 0.0.0.0, loopback, or Tailscale): {pub_bind}")

    matched_ifaces = []
    for line in addr_dump.splitlines():
        parts = line.split()
        if len(parts) < 4:
            continue
        iface = parts[1]
        addr = parts[3].split("/", 1)[0]
        if addr == str(pub_bind):
            if iface == "lo" or iface.startswith("tailscale"):
                sys.exit(f"PUBLIC_BIND_IP {pub_bind} is bound to disallowed interface '{iface}'")
            matched_ifaces.append(iface)
    if not matched_ifaces:
        sys.exit(f"PUBLIC_BIND_IP {pub_bind} is not assigned to any non-loopback, non-Tailscale host interface")

    subnet_raw = env.get("PUBLIC_NETWORK_SUBNET", "") or "172.30.0.0/24"
    try:
        subnet = ipaddress.IPv4Network(subnet_raw, strict=True)
    except ValueError:
        sys.exit(f"Invalid PUBLIC_NETWORK_SUBNET CIDR: '{subnet_raw}'")
    if not any(subnet.subnet_of(net) for net in rfc1918) or subnet.prefixlen > 30:
        sys.exit(f"PUBLIC_NETWORK_SUBNET must be an RFC1918 subnet with prefix <= /30: {subnet}")

    pub_traefik_raw = env.get("PUBLIC_TRAEFIK_IP", "") or "172.30.0.2"
    try:
        pub_traefik_ip = ipaddress.IPv4Address(pub_traefik_raw)
    except ValueError:
        sys.exit(f"Invalid PUBLIC_TRAEFIK_IP: '{pub_traefik_raw}'")
    if (
        pub_traefik_ip not in subnet
        or pub_traefik_ip == subnet.network_address
        or pub_traefik_ip == subnet.broadcast_address
        or pub_traefik_ip == subnet.network_address + 1
    ):
        sys.exit(f"PUBLIC_TRAEFIK_IP ({pub_traefik_ip}) must be a usable non-gateway host IP inside PUBLIC_NETWORK_SUBNET ({subnet})")
PY

public_bind_ip=$(awk -F= '$1 == "PUBLIC_BIND_IP" { sub(/^[^=]*=/, ""); gsub(/\r$/, ""); print; exit }' "$dest/.env")
public_network_subnet=$(awk -F= '$1 == "PUBLIC_NETWORK_SUBNET" { sub(/^[^=]*=/, ""); gsub(/\r$/, ""); print; exit }' "$dest/.env")
public_traefik_ip=$(awk -F= '$1 == "PUBLIC_TRAEFIK_IP" { sub(/^[^=]*=/, ""); gsub(/\r$/, ""); print; exit }' "$dest/.env")
public_network_subnet="${public_network_subnet:-172.30.0.0/24}"
public_traefik_ip="${public_traefik_ip:-172.30.0.2}"

# Preserve existing acme.json; initialize with strict 0600 ownership if absent.
if [[ ! -e $dest/data/acme.json ]]; then
    install -m 0600 -o "$traefik_uid" -g "$traefik_gid" /dev/null "$dest/data/acme.json"
else
    chown "$traefik_uid:$traefik_gid" "$dest/data/acme.json"
    chmod 0600 "$dest/data/acme.json"
fi

if [[ "$public_enabled" == "true" ]]; then
    if [[ ! -e $dest/data/acme-public.json ]]; then
        install -m 0600 -o "$traefik_uid" -g "$traefik_gid" /dev/null "$dest/data/acme-public.json"
    else
        chown "$traefik_uid:$traefik_gid" "$dest/data/acme-public.json"
        chmod 0600 "$dest/data/acme-public.json"
    fi
fi

# Check whether another process already holds ${TAILSCALE_IP}:443 (or ${PUBLIC_BIND_IP}:443).
port_owner=$(ss -H -tlnp "src ${tailscale_ip} sport = :443" 2>/dev/null || true)
if [[ -n "$port_owner" ]] && ! grep -q 'docker-proxy' <<<"$port_owner"; then
    die "Port ${tailscale_ip}:443 is already bound by another process: ${port_owner}. If Tailscale Serve is using port 443, review 'sudo tailscale serve status' and disable it before starting Traefik."
fi

if [[ "$public_enabled" == "true" ]]; then
    pub_port_owner=$(ss -H -tlnp "src ${public_bind_ip} sport = :443" 2>/dev/null || true)
    if [[ -n "$pub_port_owner" ]] && ! grep -q 'docker-proxy' <<<"$pub_port_owner"; then
        die "Port ${public_bind_ip}:443 is already bound by another process: ${pub_port_owner}."
    fi
fi

# Ensure shared external private application network exists.
if ! docker network inspect proxy >/dev/null 2>&1; then
    docker network create proxy >/dev/null
    echo "Created shared Docker network: proxy"
fi

# Ensure deterministic external public application network exists when public ingress is enabled.
if [[ "$public_enabled" == "true" ]]; then
    if ! docker network inspect proxy-public >/dev/null 2>&1; then
        docker network create --subnet "$public_network_subnet" proxy-public >/dev/null
        echo "Created public Docker network: proxy-public (${public_network_subnet})"
    else
        existing_subnets=$(docker network inspect proxy-public --format '{{range .IPAM.Config}}{{.Subnet}}{{println}}{{end}}')
        python3 - "$public_traefik_ip" "$existing_subnets" <<'PY'
import ipaddress, sys
target = ipaddress.IPv4Address(sys.argv[1])
subnets = [s.strip() for s in sys.argv[2].splitlines() if s.strip()]
for s in subnets:
    try:
        net = ipaddress.IPv4Network(s, strict=False)
    except ValueError:
        continue
    if target in net and target != net.network_address and target != net.broadcast_address:
        sys.exit(0)
sys.exit(
    f"Existing Docker network 'proxy-public' subnets ({subnets}) do not contain "
    f"PUBLIC_TRAEFIK_IP ({target}). Recreate proxy-public with --subnet or align PUBLIC_TRAEFIK_IP."
)
PY
    fi
fi

# Render static traefik.yaml (and traefik-public.yaml when enabled) cleanly without exposing secrets.
render_template() {
    local template_path="$1"
    local output_path="$2"
    python3 - "$template_path" "$output_path" "$dest/.env" <<'PY'
import pathlib, re, sys
src_text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
env = {}
for raw in pathlib.Path(sys.argv[3]).read_text(encoding="utf-8").splitlines():
    line = raw.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    env[k.strip()] = v.strip()

replacements = {
    "__DUCKDNS_SUBDOMAIN__": env.get("DUCKDNS_SUBDOMAIN", ""),
    "__ACME_EMAIL__": env.get("ACME_EMAIL", ""),
    "__ACME_CA_SERVER__": env.get("ACME_CA_SERVER", ""),
    "__PUBLIC_DUCKDNS_SUBDOMAIN__": env.get("PUBLIC_DUCKDNS_SUBDOMAIN", ""),
    "__PUBLIC_ACME_CA_SERVER__": env.get("PUBLIC_ACME_CA_SERVER", ""),
}
rendered = src_text
for token, value in replacements.items():
    if token in rendered:
        rendered = rendered.replace(token, value)

leftover = re.findall(r"__[A-Z0-9_]+__", rendered)
if leftover:
    sys.exit(f"Unrendered template placeholder(s) in {sys.argv[2]}: {sorted(set(leftover))}")

pathlib.Path(sys.argv[2]).write_text(rendered, encoding="utf-8")
PY
    chown root:"$traefik_gid" "$output_path"
    chmod 0640 "$output_path"
}

render_template "$src/traefik.yaml" "$dest/traefik.yaml"
if [[ "$public_enabled" == "true" ]]; then
    render_template "$src/traefik-public.yaml" "$dest/traefik-public.yaml"
fi

# Stage Compose files, dynamic public config, helper scripts, and systemd units.
install -m 0644 -o root -g root "$src/compose.yaml" "$dest/compose.yaml"
install -m 0644 -o root -g root "$src/compose.public.yaml" "$dest/compose.public.yaml"
install -m 0640 -o root -g "$traefik_gid" "$src/dynamic-public.yaml" "$dest/dynamic-public.yaml"
install -m 0750 -o root -g root "$src/wait-for-interfaces.sh" "$dest/wait-for-interfaces.sh"
install -m 0750 -o root -g root "$src/reconcile-dns.sh" "$dest/reconcile-dns.sh"
install -m 0750 -o root -g root "$src/reconcile-public-dns.sh" "$dest/reconcile-public-dns.sh"
install -m 0750 -o root -g root "$src/update.sh" "$dest/update.sh"
rm -f "$dest/wait-for-tailscale.sh"
for unit in "${unit_names[@]}"; do
    install -m 0644 -o root -g root "$src/systemd/$unit" "$units/$unit"
done

# Reconcile DuckDNS A record(s) unless explicitly skipped.
if [[ "$skip_dns" -eq 0 ]]; then
    "$dest/reconcile-dns.sh"
    if [[ "$public_enabled" == "true" ]]; then
        "$dest/reconcile-public-dns.sh"
    fi
fi

cd "$dest"
docker compose config --quiet

# Pull pinned images only if not already present locally.
for img in $(docker compose config --images); do
    if ! docker image inspect "$img" >/dev/null 2>&1; then
        docker pull "$img"
    fi
done

systemctl daemon-reload
systemctl enable traefik.service
systemctl restart traefik.service
systemctl enable --now traefik-update-check.timer
if [[ "$public_enabled" == "true" ]]; then
    systemctl enable --now traefik-public-dns.timer
else
    systemctl disable --now traefik-public-dns.timer 2>/dev/null || true
fi

# Wait for all active containers to report healthy.
deadline=$((SECONDS + 60))
sp_health="missing"
tr_health="missing"
pub_health="disabled"
while (( SECONDS < deadline )); do
    sp_health=$(docker inspect --format '{{.State.Health.Status}}' traefik-socket-proxy 2>/dev/null || echo "missing")
    tr_health=$(docker inspect --format '{{.State.Health.Status}}' traefik 2>/dev/null || echo "missing")
    if [[ "$public_enabled" == "true" ]]; then
        pub_health=$(docker inspect --format '{{.State.Health.Status}}' traefik-public 2>/dev/null || echo "missing")
    else
        pub_health="healthy"
    fi
    if [[ "$sp_health" == "healthy" && "$tr_health" == "healthy" && "$pub_health" == "healthy" ]]; then
        break
    fi
    sleep 2
done
[[ "$sp_health" == "healthy" && "$tr_health" == "healthy" && "$pub_health" == "healthy" ]] ||
    die "Containers failed health check (socket-proxy=$sp_health, traefik=$tr_health, traefik-public=$pub_health). Inspect: sudo journalctl -u traefik.service"

# Confirm listeners are bound on intended host IPs.
ss -H -tln "src ${tailscale_ip} sport = :443" | grep -q ":443" ||
    die "Private Traefik is not listening on ${tailscale_ip}:443"

if [[ "$public_enabled" == "true" ]]; then
    ss -H -tln "src ${public_bind_ip} sport = :443" | grep -q ":443" ||
        die "Public Traefik is not listening on ${public_bind_ip}:443"
fi

subdomain=$(awk -F= '$1 == "DUCKDNS_SUBDOMAIN" { sub(/^[^=]*=/, ""); gsub(/\r$/, ""); print; exit }' "$dest/.env")
ca_server=$(awk -F= '$1 == "ACME_CA_SERVER" { sub(/^[^=]*=/, ""); gsub(/\r$/, ""); print; exit }' "$dest/.env")

printf '\nTraefik infrastructure is healthy!\n'
printf 'Private HTTPS listener: https://%s:443 (tailnet only)\n' "$tailscale_ip"
printf 'Private wildcard domain: *.%s.duckdns.org\n' "$subdomain"
printf 'Private ACME server: %s\n' "$ca_server"
if [[ "$public_enabled" == "true" ]]; then
    pub_subdomain=$(awk -F= '$1 == "PUBLIC_DUCKDNS_SUBDOMAIN" { sub(/^[^=]*=/, ""); gsub(/\r$/, ""); print; exit }' "$dest/.env")
    pub_ca_server=$(awk -F= '$1 == "PUBLIC_ACME_CA_SERVER" { sub(/^[^=]*=/, ""); gsub(/\r$/, ""); print; exit }' "$dest/.env")
    printf 'Public HTTPS listener:  https://%s:443 (LAN bind for router TCP 443 forwarding)\n' "$public_bind_ip"
    printf 'Public wildcard domain: *.%s.duckdns.org\n' "$pub_subdomain"
    printf 'Public ACME server:     %s\n' "$pub_ca_server"
    printf 'Public proxy IP:        %s on proxy-public (%s)\n' "$public_traefik_ip" "$public_network_subnet"
    printf 'Public DDNS timer:      systemctl list-timers traefik-public-dns.timer\n'
else
    printf 'Public HTTPS ingress:   disabled (PUBLIC_INGRESS_ENABLED=false)\n'
fi
printf 'Service status:         systemctl status traefik.service\n'
printf 'Update check timer:     systemctl list-timers traefik-update-check.timer\n'
printf 'Verify socket-proxy:    sudo bash %s/update.sh --test-socket-proxy\n' "$dest"
