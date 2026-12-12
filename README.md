# Hardened Traefik Homelab Infrastructure

Secure, low-maintenance HTTPS reverse proxy infrastructure for self-hosted Docker applications on Linux Mint using **Traefik v3**, **LinuxServer.io Docker Socket Proxy**, **Tailscale**, **DuckDNS** (ACME DNS-01 wildcard certificates), and **systemd**.

## Architecture

Two permanent infrastructure containers run under `/opt/traefik`, supervised by `systemd`:

1. **`traefik-socket-proxy`** (`lscr.io/linuxserver/socket-proxy:3.4.9-r0-ls109`)
   - Mediates all Docker API access over an `internal: true` Docker network (`traefik-control`).
   - Never publishes host ports.
   - Allows only read-only discovery endpoints (`CONTAINERS=1`, `EVENTS=1`, `PING=1`, `VERSION=1`) and explicitly denies mutations, `EXEC`, `ARCHIVE`, `CHANGES`, `EXPORT`, `LOGS`, `TOP`, lifecycle actions, and WebSocket container attachment (`/containers/{id}/attach/ws`).
2. **`traefik`** (`traefik:v3.8.2`)
   - Runs as non-root (`65532:65532`) with a read-only root filesystem, `cap_drop: [ALL]`, and `no-new-privileges:true`.
   - Never mounts `/var/run/docker.sock`.
   - Publishes HTTPS **only** on `${TAILSCALE_IP}:443 -> :8443` (private Tailscale interface, no public exposure, no Tailscale Funnel, no router port forwarding).
   - Discovers applications on the shared external `proxy` network only when explicitly opted in via `traefik.enable=true`.
   - Terminates HTTPS using a centrally managed Let's Encrypt wildcard certificate (`*.<namespace>.duckdns.org`) issued via DuckDNS DNS-01 challenges and persisted in `/opt/traefik/data/acme.json` (`0600`).

### Network Segmentation

- **`traefik-control` (`internal: true`)**: Exclusive to `traefik` and `traefik-socket-proxy`. Application containers must **never** join this network.
- **`proxy` (external shared network)**: Connects `traefik` to opt-in application containers. Application databases remain on separate private backend networks.

## Pinned Versions & Security Advisories

| Component | Pinned Image | Security Notes |
| --- | --- | --- |
| Traefik | `traefik:v3.8.2` | Addresses `GHSA-42x2-976f-ph52` (static config secret redaction), `GHSA-p956-6gvv-mxqp` (`ForwardAuth`/path sanitization), and `GHSA-x5pf-cqh3-2gv8` / `GHSA-3rh5-223h-cpwr` (compression DoS). |
| Socket Proxy | `lscr.io/linuxserver/socket-proxy:3.4.9-r0-ls109` | Includes the August 2026 sensitive endpoint flags (`ALLOW_ARCHIVE`, `ALLOW_CHANGES`, `ALLOW_EXPORT`, `ALLOW_LOGS`, `ALLOW_TOP`) and November 2026 WebSocket `/attach/ws` protection (`POST=1` required). |

Live API inspection against Docker Engine `29.1.3` confirmed Traefik v3.8.2 only calls `HEAD /_ping`, `GET /v1.52/version`, `GET /v1.52/containers/json`, `GET /v1.52/containers/{id}/json`, and `GET /v1.52/events`. No additional Docker API permissions (`INFO`, `NETWORKS`, etc.) are enabled.

## Prerequisites

1. **Host tools**: systemd Linux host (Linux Mint), Docker Engine 28+ with Compose v2, native Tailscale connected to your tailnet (`sudo tailscale up`), Python 3, `curl`, `dig` (`dnsutils`), `ip`, `ss`, `flock`.
2. **DuckDNS account (free)**:
   - Sign in at [duckdns.org](https://www.duckdns.org/), register one free subdomain (`<namespace>.duckdns.org`), and copy your account API token.
   - Do **not** configure a public dynamic DNS cron job. `reconcile-dns.sh` explicitly points `<namespace>.duckdns.org` (and all `*.<namespace>.duckdns.org` subdomains) to your host's `tailscale ip -4` address only, and clears any IPv6 (`AAAA`) record.
3. **Tailscale ACLs / Grants**: Restrict access to this host's port `443` within your tailnet using Tailscale ACLs or grants. Do **not** enable Tailscale Funnel or router port forwarding.
4. **Free port `${TAILSCALE_IP}:443`**: If `tailscale serve` is currently listening on port `443`, review `sudo tailscale serve status` and disable/migrate it before starting Traefik. `install.sh` checks `${TAILSCALE_IP}:443` and refuses to clobber another listener.

## Installation

### 1. Prepare local configuration and secret (never commit these)

```bash
cd traefik-config
cp .env.example .env
chmod 600 .env
```

Edit `.env` and set:
- `DUCKDNS_SUBDOMAIN` (without `.duckdns.org`)
- `ACME_EMAIL`
- Leave `TAILSCALE_IP=` blank (auto-discovered via `tailscale ip -4`)
- Keep `ACME_CA_SERVER` set to **Let's Encrypt staging** for initial testing:
  `https://acme-staging-v02.api.letsencrypt.org/directory`

Save your DuckDNS token to `secrets/duckdns_token` (single line, no extra whitespace):

```bash
umask 077
printf '%s\n' 'PASTE_YOUR_DUCKDNS_TOKEN' > secrets/duckdns_token
chmod 600 secrets/duckdns_token
```

### 2. Run the installer

```bash
sudo bash install.sh
```

What `install.sh` does (idempotently):
- Verifies prerequisites and discovers `TAILSCALE_IP` via `tailscale ip -4`.
- Stages files under `/opt/traefik`, copies `.env` (`0600`, `root:root`) and `secrets/duckdns_token` (`0400`, `65532:65532`), and initializes `/opt/traefik/data/acme.json` (`0600`, `65532:65532`) without overwriting existing data.
- Ensures the external `proxy` Docker network exists.
- Renders `/opt/traefik/traefik.yaml` with your subdomain, ACME email, and ACME CA server.
- Runs `reconcile-dns.sh` to point `<namespace>.duckdns.org` exclusively to `TAILSCALE_IP` (no public IPv4/IPv6) and checks for local DNS rebinding protection.
- Installs and enables `traefik.service` (which waits for `TAILSCALE_IP` on boot via `wait-for-tailscale.sh`) and `traefik-update-check.timer`.
- Waits until both `traefik-socket-proxy` and `traefik` report `healthy` and `${TAILSCALE_IP}:443` is listening.

### 3. Verify staging certificate, then switch to production

Confirm Traefik issued a staging wildcard certificate for `*.<namespace>.duckdns.org`:

```bash
sudo journalctl -u traefik.service -n 50
sudo ls -la /opt/traefik/data/acme.json
```

Once staging succeeds with no ACME errors, switch to Let's Encrypt **production**:

```bash
sudo sed -i 's|acme-staging-v02\.api\.letsencrypt\.org|acme-v02.api.letsencrypt.org|' /opt/traefik/.env
sudo truncate -s 0 /opt/traefik/data/acme.json
sudo chown 65532:65532 /opt/traefik/data/acme.json
sudo chmod 600 /opt/traefik/data/acme.json
sudo bash install.sh --skip-dns
```

*(Truncating `acme.json` clears the staging certificate so Traefik immediately requests the publicly trusted production wildcard certificate.)*

## Adding Applications

Applications are deployed in their own repositories/Compose files without restarting or modifying Traefik:

```yaml
services:
  myapp:
    networks:
      - proxy
    labels:
      - "traefik.enable=true"
      - "traefik.http.routers.myapp.rule=Host(`myapp.${DUCKDNS_SUBDOMAIN}.duckdns.org`)"
      - "traefik.http.routers.myapp.entrypoints=websecure"
      - "traefik.http.services.myapp.loadbalancer.server.port=8080"

networks:
  proxy:
    name: proxy
    external: true
```

- Do **not** set `traefik.http.routers.<name>.tls=true` on individual routers unless you also specify `tls.certresolver`—in Traefik v3, setting `tls=true` on a router overrides the `websecure` entrypoint's default `certResolver` and wildcard domain configuration.
- Do not publish host ports on application containers once routed through Traefik.
- Keep application databases on separate private networks (not `proxy`, never `traefik-control`).
- Because `websecure` defines the wildcard certificate domain (`*.<namespace>.duckdns.org`) centrally, individual applications reuse the wildcard certificate automatically.

## Operations

| Task | Command |
| --- | --- |
| Service status | `systemctl status traefik.service` |
| Live logs | `sudo journalctl -u traefik.service -f` |
| Restart | `sudo systemctl restart traefik.service` |
| Reconcile DuckDNS IP | `sudo /opt/traefik/reconcile-dns.sh` |
| Check for updates now | `sudo systemctl start traefik-update-check.service && sudo journalctl -u traefik-update-check.service -n 20` |
| Next scheduled update check | `systemctl list-timers traefik-update-check.timer` |
| Test socket-proxy filtering | `sudo bash /opt/traefik/update.sh --test-socket-proxy` |

## Updates, Backups & Rollback

### Monthly update checks (no unattended upgrades)

`traefik-update-check.timer` runs `update.sh --check` on the 1st of each month at `03:30` local time (`Persistent=true`). It reports newer upstream tags to the journal and flags major-version releases without automatically mutating containers.

### Applying an update

1. Review upstream release notes and security advisories:
   - [Traefik Releases](https://github.com/traefik/traefik/releases)
   - [LinuxServer Socket Proxy Releases](https://github.com/linuxserver/docker-socket-proxy/releases)
2. Update the pinned image tag(s) in `compose.yaml` and commit to Git.
3. Run:
   ```bash
   cd traefik-config
   sudo bash update.sh --apply
   ```
   This backs up `/opt/traefik/data/acme.json` to `/opt/traefik/backups/`, pulls the newly pinned image(s), reapplies the deployment, checks health, and runs `--test-socket-proxy` to verify Docker API filtering still denies all restricted endpoints.

### Rollback

1. Revert the image tag(s) in `compose.yaml` (`git revert` or edit tag).
2. Re-run `sudo bash install.sh --skip-dns`.
3. If certificate storage was affected, stop `traefik.service`, restore `/opt/traefik/backups/acme.json.<timestamp>` to `/opt/traefik/data/acme.json` (`chown 65532:65532`, `chmod 0600`), and start `traefik.service`.

### Backups

Preserve `/opt/traefik/.env`, `/opt/traefik/secrets/duckdns_token`, and `/opt/traefik/data/acme.json` in encrypted off-host backups. (If `acme.json` is lost, Traefik can re-issue the wildcard certificate subject to Let's Encrypt rate limits.)

## Security Decisions, Remaining Risks & Assumptions

- **Shared DuckDNS TXT record**: DuckDNS supports one `_acme-challenge` TXT record per subdomain. Requesting only `*.<namespace>.duckdns.org` (rather than apex + wildcard together) ensures a single TXT challenge per renewal, avoiding overwrite races; `DUCKDNS_SEQUENCE_INTERVAL=60` adds pacing protection if additional challenges ever occur.
- **Container inspection metadata**: Allowing `CONTAINERS=1` lets `GET /containers/{id}/json` return container environment variables to Traefik. Keep secrets in Docker Compose secret files (`/run/secrets/...`) or root-only config files inside application containers rather than plaintext environment variables whenever supported.
- **DuckDNS token scope**: A DuckDNS token controls all subdomains on that DuckDNS account. It is stored outside Git in `/opt/traefik/secrets/duckdns_token` (`0400`, `65532:65532`), mounted only into Traefik via Docker secrets (`DUCKDNS_TOKEN_FILE`), and passed to `curl` via stdin in `reconcile-dns.sh` so it never appears in process arguments or logs.
- **Public DNS & Certificate Transparency**: Even though endpoints are reachable only over Tailscale, the DuckDNS record (`<namespace>.duckdns.org` → `100.x.y.z`) and wildcard certificate issuance in public CT logs are publicly discoverable. DNS is **not** an access-control boundary—Tailscale ACLs and application authentication are.
- **DNS rebinding protection**: Some home routers drop DNS answers resolving public domains to RFC 6598/CGNAT (`100.64.0.0/10`) addresses. `reconcile-dns.sh` checks local resolution; if blocked on a client network, configure Tailscale Global Nameservers (e.g., `1.1.1.1`) or allow `duckdns.org` in your router's DNS rebind exception list.

## Validation Checklist

Run after deployment (and after any socket-proxy update):

```bash
# 1. DNS points to Tailscale IPv4 only (no AAAA)
dig +short @1.1.1.1 A <namespace>.duckdns.org
dig +short @1.1.1.1 A todo.<namespace>.duckdns.org
dig +short @1.1.1.1 AAAA <namespace>.duckdns.org

# 2. Verify Traefik listens only on ${TAILSCALE_IP}:443
ss -tlnp | grep 443

# 3. Verify HTTPS & valid wildcard cert from a Tailscale client
curl -fsSI https://todo.<namespace>.duckdns.org/healthz

# 4. Verify Docker API filtering (mutations, archive, export, logs, top, exec, WS attach all return 403)
sudo bash /opt/traefik/update.sh --test-socket-proxy

# 5. Verify reboot persistence
sudo reboot
# After reboot:
systemctl status traefik.service
```

## References

- [Traefik Documentation](https://doc.traefik.io/traefik/)
- [LinuxServer.io Docker Socket Proxy](https://docs.linuxserver.io/images/docker-socket-proxy/)
- [lego DuckDNS Provider](https://go-acme.github.io/lego/dns/duckdns/)
- [DuckDNS Specification](https://www.duckdns.org/spec.jsp)
- [Docker Engine Security](https://docs.docker.com/engine/security/)
- [Tailscale Documentation](https://tailscale.com/docs/)
