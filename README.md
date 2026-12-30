# Hardened Traefik Homelab Infrastructure

HTTPS reverse proxy infrastructure for self-hosted Docker applications on Linux Mint using **Traefik v3**, **LinuxServer.io Docker Socket Proxy**, **Tailscale**, **DuckDNS** (ACME DNS-01 wildcard certificates), and **systemd**.

Supports private Tailscale-only ingress by default, plus an optional isolated public HTTPS plane (`traefik-public`) for applications that explicitly opt in to internet exposure.

## Architecture

Containers run under `/opt/traefik`, supervised by `traefik.service`:

1. **`traefik-socket-proxy`** (`lscr.io/linuxserver/socket-proxy:3.4.9-r0-ls109`)
   - Mediates all Docker API access over the `internal: true` `traefik-control` network with zero published host ports.
   - Allows only read-only discovery (`CONTAINERS=1`, `EVENTS=1`, `PING=1`, `VERSION=1`) and denies `NETWORKS`, mutations, `EXEC`, `ARCHIVE`, `CHANGES`, `EXPORT`, `LOGS`, `TOP`, lifecycle actions, and WebSocket `/attach/ws`.
2. **`traefik`** (`traefik:v3.8.2`) — Private plane (always enabled)
   - Runs as non-root `65532:65532`, `read_only: true`, `cap_drop: [ALL]`, `no-new-privileges:true`, `api.dashboard: false`.
   - Binds `${TAILSCALE_IP}:443 -> :8443` (`websecure`, `asDefault: true`).
   - Uses `providers.docker.constraints: "!Label(\`homelab.ingress\`, \`public\`)"` on network `proxy` with `/opt/traefik/data/acme.json` (`*.<private-subdomain>.duckdns.org`).
3. **`traefik-public`** (`traefik:v3.8.2`) — Public plane (optional, disabled by default)
   - Enabled via `compose.public.yaml` (`COMPOSE_FILE=compose.yaml:compose.public.yaml`) when `PUBLIC_INGRESS_ENABLED=true`.
   - Binds `${PUBLIC_BIND_IP}:443 -> :9443` (`publicsecure`, `asDefault: false`; never `0.0.0.0`).
   - Uses `providers.docker.constraints: "Label(\`homelab.ingress\`, \`public\`)"` on network `proxy-public` with isolated `/opt/traefik/data/acme-public.json` (`*.<public-subdomain>.duckdns.org`).
   - Mounts read-only `dynamic-public.yaml` (`tls.options.default` with `minVersion: VersionTLS12`, AEAD cipher suites, `sniStrict: true`; entrypoint middlewares `public-inflight@file` and `public-ratelimit@file` keyed on `RemoteAddr` via `ipStrategy.depth: 0`; opt-in `public-headers@file`) and writes JSON access logs.

### Network Segmentation

- **`traefik-control` (`internal: true`)**: Exclusive to `traefik-socket-proxy`, `traefik`, and (when enabled) `traefik-public`. Application containers never join this network.
- **`proxy` (external)**: Private Tailscale application network. `traefik-public` never joins `proxy`.
- **`proxy-public` (external, deterministic `${PUBLIC_NETWORK_SUBNET:-172.30.0.0/24}`)**: Public application network. `traefik-public` pins `${PUBLIC_TRAEFIK_IP:-172.30.0.2}` so public apps can restrict `TRUSTED_PROXIES` strictly to `traefik-public`. Private `traefik` never joins `proxy-public`.

> **Multi-app isolation note:** Do **not** set `com.docker.network.bridge.enable_icc=false` on `proxy-public`—Docker bridge ICC controls all container-to-container packets on that bridge, which also blocks `traefik-public` from reaching backends. If a future high-risk public app requires hard Layer-3 separation from other public apps, attach `traefik-public` and that app to a dedicated external bridge (`proxy-public-<app>`) instead.

## Pinned Versions

| Component | Pinned Image | Notes |
| --- | --- | --- |
| Traefik (private & public) | `traefik:v3.8.2` | Both `compose.yaml` and `compose.public.yaml` must pin the exact same tag (enforced by `install.sh` and `update.sh`). |
| Socket Proxy | `lscr.io/linuxserver/socket-proxy:3.4.9-r0-ls109` | Enforces read-only discovery with `NETWORKS=0`, `ALLOW_*=0`, and WebSocket attach denied. |

## Configuration Variables

Copy `.env.example` to `.env` (or let `install.sh` seed `/opt/traefik/.env`). Never commit `.env`, `.env.*`, `secrets/duckdns_token`, `acme.json`, or `acme-public.json`.

| Variable | Default | Purpose |
| --- | --- | --- |
| `DUCKDNS_SUBDOMAIN` | `your-subdomain` | Private Tailscale DuckDNS subdomain (without `.duckdns.org`). |
| `ACME_EMAIL` | `you@example.com` | Let's Encrypt account email. |
| `TAILSCALE_IP` | *(auto-discovered)* | Tailscale IPv4 bound by private `traefik`. |
| `ACME_CA_SERVER` | Let's Encrypt staging | ACME directory for private wildcard cert. |
| `DUCKDNS_SEQUENCE_INTERVAL` | `60` | Seconds between sequential DuckDNS API calls in lego. |
| `TZ` | `Etc/UTC` | Container timezone. |
| `PUBLIC_INGRESS_ENABLED` | `false` | Set to `true` to enable `traefik-public` and `traefik-public-dns.timer`. |
| `PUBLIC_DUCKDNS_SUBDOMAIN` | *(empty)* | Public DuckDNS subdomain (must differ from `DUCKDNS_SUBDOMAIN`). |
| `PUBLIC_BIND_IP` | *(empty)* | Reserved host LAN IPv4 for `traefik-public` (e.g., `192.168.1.50`; never `0.0.0.0`). |
| `PUBLIC_ACME_CA_SERVER` | Let's Encrypt staging | ACME directory for public wildcard cert (`/data/acme-public.json`). |
| `PUBLIC_NETWORK_SUBNET` | `172.30.0.0/24` | Deterministic RFC1918 subnet for `proxy-public`. |
| `PUBLIC_TRAEFIK_IP` | `172.30.0.2` | Pinned IPv4 for `traefik-public` on `proxy-public`. |
| `COMPOSE_FILE` | `compose.yaml` | Managed automatically by `install.sh` (`compose.yaml` or `compose.yaml:compose.public.yaml`). |

Existing private-only `/opt/traefik/.env` files without `PUBLIC_*` variables continue working unchanged with `PUBLIC_INGRESS_ENABLED=false`.

## Prerequisites

- **Host:** systemd Linux host (e.g., Debian/Ubuntu/Linux Mint) with Docker Engine 28+ (Compose v2 plugin), native Tailscale connected (`sudo tailscale up`), Python 3, `curl`, `dig` (`dnsutils`), `ip`, `ss`, and `flock`.
- **DuckDNS:** A free [DuckDNS](https://www.duckdns.org/) account with one subdomain for private Tailscale access (plus a second, distinct subdomain if enabling `PUBLIC_INGRESS_ENABLED=true`) and your account API token.
- **Public ingress only (optional):** A DHCP-reserved LAN IPv4 on your router (`PUBLIC_BIND_IP`) and a manual TCP `443` port-forwarding rule to that IP (enable router port forwarding only after local validation passes).

## Installation

### 1. Prepare `.env` and DuckDNS token

```bash
git clone https://github.com/JustAnotherSoftwareDeveloper/traefik-config.git
cd traefik-config
cp .env.example .env
chmod 600 .env
```

Set `DUCKDNS_SUBDOMAIN` and `ACME_EMAIL` in `.env` (leave `PUBLIC_INGRESS_ENABLED=false` for private-only, or fill `PUBLIC_*` to enable public ingress). Store your DuckDNS token in `secrets/duckdns_token`:

```bash
umask 077
printf '%s\n' 'PASTE_YOUR_DUCKDNS_TOKEN' > secrets/duckdns_token
chmod 600 secrets/duckdns_token
```

### 2. Run the installer

```bash
sudo bash install.sh
```

`install.sh` idempotently validates configuration, preserves existing `/opt/traefik/.env`, secrets, and ACME files, synchronizes `TAILSCALE_IP` and `COMPOSE_FILE`, creates `proxy` (and `proxy-public` with `--subnet "$PUBLIC_NETWORK_SUBNET"` when enabled), renders `traefik.yaml` (and `traefik-public.yaml` when enabled), stages `wait-for-interfaces.sh`, `reconcile-dns.sh`, `reconcile-public-dns.sh`, and systemd units, reconciles DNS (unless `--skip-dns`), starts `traefik.service`, enables/disables `traefik-public-dns.timer`, and verifies container health and `:443` listeners.

### 3. Staging-to-production certificate cutover

Verify staging issuance in `sudo journalctl -u traefik.service -n 50` and `/opt/traefik/data/acme*.json`.

For the private certificate:

```bash
sudo sed -i 's|^ACME_CA_SERVER=.*|ACME_CA_SERVER=https://acme-v02.api.letsencrypt.org/directory|' /opt/traefik/.env
sudo truncate -s 0 /opt/traefik/data/acme.json
sudo chown 65532:65532 /opt/traefik/data/acme.json && sudo chmod 600 /opt/traefik/data/acme.json
sudo bash install.sh --skip-dns
```

For the public certificate (when `PUBLIC_INGRESS_ENABLED=true`):

```bash
sudo sed -i 's|^PUBLIC_ACME_CA_SERVER=.*|PUBLIC_ACME_CA_SERVER=https://acme-v02.api.letsencrypt.org/directory|' /opt/traefik/.env
sudo truncate -s 0 /opt/traefik/data/acme-public.json
sudo chown 65532:65532 /opt/traefik/data/acme-public.json && sudo chmod 600 /opt/traefik/data/acme-public.json
sudo bash install.sh --skip-dns
```

## Adding Applications

### Private application (Tailscale only)

```yaml
services:
  myapp:
    networks:
      - proxy
    labels:
      - "traefik.enable=true"
      - "homelab.ingress=private"
      - "traefik.docker.network=proxy"
      - "traefik.http.routers.myapp.rule=Host(`myapp.${DUCKDNS_SUBDOMAIN}.duckdns.org`)"
      - "traefik.http.routers.myapp.entrypoints=websecure"
      - "traefik.http.services.myapp.loadbalancer.server.port=8080"

networks:
  proxy:
    name: proxy
    external: true
```

### Public application (explicit opt-in)

```yaml
services:
  mypublicapp:
    networks:
      - proxy-public
    labels:
      - "traefik.enable=true"
      - "homelab.ingress=public"
      - "traefik.docker.network=proxy-public"
      - "traefik.http.routers.mypublicapp.rule=Host(`app.${PUBLIC_DUCKDNS_SUBDOMAIN}.duckdns.org`)"
      - "traefik.http.routers.mypublicapp.entrypoints=publicsecure"
      - "traefik.http.services.mypublicapp.loadbalancer.server.port=8080"
      # Optional baseline security headers for apps without built-in headers:
      # - "traefik.http.routers.mypublicapp.middlewares=public-headers@file"

networks:
  proxy-public:
    name: proxy-public
    external: true
```

- Omit router-level `traefik.http.routers.<name>.tls=true` so routers inherit the entrypoint wildcard `certResolver` and `tls.options.default` (`sniStrict: true`).
- Publish zero host ports on application containers.
- Configure public apps that inspect `X-Forwarded-For` to trust only `172.30.0.2` (`PUBLIC_TRAEFIK_IP`).

## Public Dynamic DNS (`reconcile-public-dns.sh`)

When `PUBLIC_INGRESS_ENABLED=true`, `traefik-public-dns.timer` runs `/opt/traefik/reconcile-public-dns.sh` every 5 minutes (`OnBootSec=1min`, `RandomizedDelaySec=15s`). It is completely separate from private `reconcile-dns.sh` (which stays Tailscale `100.64.0.0/10` only) and fails closed if:

- `PUBLIC_DUCKDNS_SUBDOMAIN == DUCKDNS_SUBDOMAIN` or contains a placeholder,
- a Tailscale exit node is active (`tailscale status --json` `ExitNodeStatus != null`),
- `ip -4 route get 1.1.1.1` leaves via a different interface or source IP than `PUBLIC_BIND_IP` (VPN guard),
- two independent IPv4-forced lookups (`1.1.1.1/cdn-cgi/trace` and `api4.ipify.org`) disagree, or
- the discovered address is not globally routable IPv4 (rejecting RFC1918, `100.64.0.0/10`, loopback, link-local, multicast, and reserved ranges).

It clears any `AAAA` record on the public domain, skips no-op updates, passes the DuckDNS token strictly via `curl -4 --config -` stdin, and verifies apex and wildcard propagation against `@1.1.1.1`.

## Operations

| Task | Command |
| --- | --- |
| Service status | `systemctl status traefik.service` |
| Live logs | `sudo journalctl -u traefik.service -f` |
| Reconcile private DNS | `sudo /opt/traefik/reconcile-dns.sh` |
| Reconcile public DNS | `sudo systemctl start traefik-public-dns.service && sudo journalctl -u traefik-public-dns.service -n 20` |
| Public DNS timer | `systemctl list-timers traefik-public-dns.timer` |
| Check for image updates | `sudo systemctl start traefik-update-check.service && sudo journalctl -u traefik-update-check.service -n 20` |
| Test socket-proxy filtering | `sudo bash /opt/traefik/update.sh --test-socket-proxy` |

## Updates, Backups & Rollback

### Applying pinned updates

1. Review release notes and update pinned tags in `compose.yaml` (and the matching `traefik:` tag in `compose.public.yaml`).
2. Run `sudo bash update.sh --apply`. It backs up `acme.json` and `acme-public.json` (when present) to `/opt/traefik/backups/`, pulls pinned images, reapplies via `install.sh --skip-dns`, and verifies `--test-socket-proxy`.

### Disabling public ingress (rollback)

1. Set `PUBLIC_INGRESS_ENABLED=false` in `/opt/traefik/.env`.
2. Run `sudo bash install.sh --skip-dns`.
   `install.sh` resets `COMPOSE_FILE=compose.yaml`, removes `traefik-public` via `--remove-orphans`, stops and disables `traefik-public-dns.timer`, and leaves private `traefik`, `acme.json`, and backups untouched.

## Security Notes

- **Docker and UFW:** Docker `nat` `PREROUTING` rules for published ports bypass UFW's `INPUT` chain. Binding strictly to `${TAILSCALE_IP}:443` and `${PUBLIC_BIND_IP}:443`, publishing zero app ports, and auditing `DOCKER-USER` govern host exposure.
- **No port 80 / HTTP-01:** Only TCP `443` is exposed; certificates use DNS-01 exclusively.
- **Manual router cutover:** Validate all local positive and negative TLS/Host/network/firewall checks on `${PUBLIC_BIND_IP}:443` before enabling router TCP `443` port forwarding.
- **DuckDNS token & CT logs:** The DuckDNS token lives only in `/opt/traefik/secrets/duckdns_token` (`0400`, `65532:65532`). Wildcard certificates appear in public Certificate Transparency logs; DNS is not an access-control boundary.

## File layout

```text
compose.yaml                     # Private Traefik + hardened socket-proxy stack
compose.public.yaml              # Optional public traefik-public Compose override
traefik.yaml                     # Private Traefik static config template
traefik-public.yaml              # Public Traefik static config template
dynamic-public.yaml              # Public TLS options (sniStrict) & edge middlewares
.env.example                     # Public environment template (placeholders only)
.gitignore                       # Excludes .env*, secrets, backups, and acme*.json
LICENSE                          # Personal Use Only License
install.sh                       # Idempotent root installer & validator
update.sh                        # --check, --apply, --test-socket-proxy
reconcile-dns.sh                 # Private Tailscale-only DuckDNS updater
reconcile-public-dns.sh          # Fail-closed public residential IPv4 DuckDNS updater
wait-for-interfaces.sh           # Boot-time Tailscale + LAN bind-IP readiness check
systemd/
  traefik.service                # Foreground Compose lifecycle with health checks
  traefik-public-dns.service     # Public DuckDNS reconciliation oneshot
  traefik-public-dns.timer       # 5-minute public DuckDNS timer
  traefik-update-check.service   # Read-only upstream release check
  traefik-update-check.timer     # Monthly update check schedule
```

## References

- [Traefik v3 Documentation](https://doc.traefik.io/traefik/)
- [LinuxServer.io Docker Socket Proxy](https://docs.linuxserver.io/images/docker-socket-proxy/)
- [lego DuckDNS Provider](https://go-acme.github.io/lego/dns/duckdns/)
- [DuckDNS Specification](https://www.duckdns.org/spec.jsp)
- [Docker Engine Packet Filtering and Firewalls](https://docs.docker.com/engine/network/packet-filtering-firewalls/)
