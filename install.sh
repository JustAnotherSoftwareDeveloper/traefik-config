#!/usr/bin/env bash
# Idempotent installer for hardened Traefik + LinuxServer.io Socket Proxy.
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
)

for cmd in docker tailscale systemctl timedatectl python3 curl dig ip ss flock; do
    command -v "$cmd" >/dev/null || die "Missing prerequisite: $cmd"
done
[[ -x /usr/bin/docker ]] || die "Docker must be at /usr/bin/docker"
docker compose version >/dev/null || die "Docker Compose v2 is required"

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

# Keep TAILSCALE_IP synchronized with live `tailscale ip -4`.
python3 - "$dest/.env" "$tailscale_ip" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
ts_ip = sys.argv[2]
lines = p.read_text(encoding="utf-8").splitlines()
updated = False
out = []
for line in lines:
    if line.startswith("TAILSCALE_IP="):
        out.append(f"TAILSCALE_IP={ts_ip}")
        updated = True
    else:
        out.append(line)
if not updated:
    out.append(f"TAILSCALE_IP={ts_ip}")
p.write_text("\n".join(out) + "\n", encoding="utf-8")
PY
chmod 0600 "$dest/.env"
chown root:root "$dest/.env"

# Validate required configuration and secrets before touching running services.
[[ -f $dest/secrets/duckdns_token ]] ||
    die "Missing DuckDNS token file at $dest/secrets/duckdns_token (put your DuckDNS token there with chmod 0400)"

chown "$traefik_uid:$traefik_gid" "$dest/secrets/duckdns_token"
chmod 0400 "$dest/secrets/duckdns_token"

python3 - "$dest/.env" "$dest/secrets/duckdns_token" <<'PY'
import pathlib, re, sys
env = {}
for raw in pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
    line = raw.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    env[k.strip()] = v.strip()

sub = env.get("DUCKDNS_SUBDOMAIN", "")
if not re.fullmatch(r"[a-z0-9]([a-z0-9-]*[a-z0-9])?", sub) or sub == "your-subdomain":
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
PY

# Preserve existing acme.json; initialize with strict 0600 ownership if absent.
if [[ ! -e $dest/data/acme.json ]]; then
    install -m 0600 -o "$traefik_uid" -g "$traefik_gid" /dev/null "$dest/data/acme.json"
else
    chown "$traefik_uid:$traefik_gid" "$dest/data/acme.json"
    chmod 0600 "$dest/data/acme.json"
fi

# Check whether another process (such as Tailscale Serve) already holds ${TAILSCALE_IP}:443.
port_owner=$(ss -H -tlnp "src ${tailscale_ip} sport = :443" 2>/dev/null || true)
if [[ -n "$port_owner" ]] && ! grep -q 'docker-proxy' <<<"$port_owner"; then
    die "Port ${tailscale_ip}:443 is already bound by another process: ${port_owner}. If Tailscale Serve is using port 443, review 'sudo tailscale serve status' and disable it before starting Traefik."
fi

# Ensure shared external application network exists.
if ! docker network inspect proxy >/dev/null 2>&1; then
    docker network create proxy >/dev/null
    echo "Created shared Docker network: proxy"
fi

# Render static traefik.yaml cleanly without exposing secrets.
python3 - "$src/traefik.yaml" "$dest/traefik.yaml" "$dest/.env" <<'PY'
import pathlib, sys
src_text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
env = {}
for raw in pathlib.Path(sys.argv[3]).read_text(encoding="utf-8").splitlines():
    line = raw.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    env[k.strip()] = v.strip()

rendered = (
    src_text
    .replace("__DUCKDNS_SUBDOMAIN__", env["DUCKDNS_SUBDOMAIN"])
    .replace("__ACME_EMAIL__", env["ACME_EMAIL"])
    .replace("__ACME_CA_SERVER__", env["ACME_CA_SERVER"])
)
out = pathlib.Path(sys.argv[2])
out.write_text(rendered, encoding="utf-8")
PY
chown root:"$traefik_gid" "$dest/traefik.yaml"
chmod 0640 "$dest/traefik.yaml"

# Stage Compose, helper scripts, and systemd units.
install -m 0644 -o root -g root "$src/compose.yaml" "$dest/compose.yaml"
install -m 0750 -o root -g root "$src/wait-for-tailscale.sh" "$dest/wait-for-tailscale.sh"
install -m 0750 -o root -g root "$src/reconcile-dns.sh" "$dest/reconcile-dns.sh"
install -m 0750 -o root -g root "$src/update.sh" "$dest/update.sh"
for unit in "${unit_names[@]}"; do
    install -m 0644 -o root -g root "$src/systemd/$unit" "$units/$unit"
done

# Reconcile DuckDNS A record to Tailscale IPv4 unless explicitly skipped.
if [[ "$skip_dns" -eq 0 ]]; then
    "$dest/reconcile-dns.sh"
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

# Wait for both containers to report healthy.
deadline=$((SECONDS + 60))
while (( SECONDS < deadline )); do
    sp_health=$(docker inspect --format '{{.State.Health.Status}}' traefik-socket-proxy 2>/dev/null || echo "missing")
    tr_health=$(docker inspect --format '{{.State.Health.Status}}' traefik 2>/dev/null || echo "missing")
    if [[ "$sp_health" == "healthy" && "$tr_health" == "healthy" ]]; then
        break
    fi
    sleep 2
done
[[ "$sp_health" == "healthy" && "$tr_health" == "healthy" ]] ||
    die "Containers failed health check (socket-proxy=$sp_health, traefik=$tr_health). Inspect: sudo journalctl -u traefik.service"

# Confirm Traefik is listening on ${TAILSCALE_IP}:443 only.
ss -H -tln "src ${tailscale_ip} sport = :443" | grep -q ":443" ||
    die "Traefik is not listening on ${tailscale_ip}:443"

subdomain=$(awk -F= '/^DUCKDNS_SUBDOMAIN=/{sub(/^[^=]*=/,""); print; exit}' "$dest/.env")
ca_server=$(awk -F= '/^ACME_CA_SERVER=/{sub(/^[^=]*=/,""); print; exit}' "$dest/.env")

printf '\nTraefik infrastructure is healthy!\n'
printf 'HTTPS listener: https://%s:443 (tailnet only)\n' "$tailscale_ip"
printf 'Wildcard domain: *.%s.duckdns.org\n' "$subdomain"
printf 'ACME server: %s\n' "$ca_server"
printf 'Service status: systemctl status traefik.service\n'
printf 'Update check timer: systemctl list-timers traefik-update-check.timer\n'
printf 'Verify socket-proxy filtering: sudo bash %s/update.sh --test-socket-proxy\n' "$dest"
