#!/usr/bin/env bash
# Check for upstream releases, apply pinned updates safely, and verify socket-proxy filtering.
# Usage:
#   bash update.sh --check               # Check GitHub releases (read-only; used by monthly timer)
#   sudo bash update.sh --apply          # Backup ACME state, pull pinned images, reinstall, test filtering
#   sudo bash update.sh --test-socket-proxy  # Verify live socket-proxy API restrictions
set -Eeuo pipefail
set +x

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

src=$(cd -- "$(dirname -- "$0")" && pwd -P)
dest=/opt/traefik
compose_file="$src/compose.yaml"
compose_public_file="$src/compose.public.yaml"
if [[ ! -f "$compose_file" ]]; then
    compose_file="$dest/compose.yaml"
    compose_public_file="$dest/compose.public.yaml"
fi

extract_tag() {
    local image_prefix="$1"
    local file="$2"
    awk -v p="$image_prefix" '$1 == "image:" && index($2, p) == 1 {sub(p, "", $2); print $2; exit}' "$file"
}

verify_traefik_tag_parity() {
    local base_file="$1"
    local pub_file="$2"
    [[ -f "$pub_file" ]] || return 0
    local base_tag pub_tag
    base_tag=$(extract_tag "traefik:" "$base_file")
    pub_tag=$(extract_tag "traefik:" "$pub_file")
    [[ -n "$base_tag" && "$base_tag" == "$pub_tag" ]] ||
        die "Traefik image tag mismatch between ${base_file} (${base_tag:-missing}) and ${pub_file} (${pub_tag:-missing})"
}

check_updates() {
    verify_traefik_tag_parity "$compose_file" "$compose_public_file"

    local cur_traefik cur_sp latest_traefik latest_sp
    cur_traefik=$(extract_tag "traefik:" "$compose_file")
    cur_sp=$(extract_tag "lscr.io/linuxserver/socket-proxy:" "$compose_file")

    latest_traefik=$(curl -fsSL --max-time 15 https://api.github.com/repos/traefik/traefik/releases/latest \
        | python3 -c 'import json,sys; print(json.load(sys.stdin).get("tag_name","unknown"))')
    latest_sp=$(curl -fsSL --max-time 15 https://api.github.com/repos/linuxserver/docker-socket-proxy/releases/latest \
        | python3 -c 'import json,sys; print(json.load(sys.stdin).get("tag_name","unknown"))')

    printf 'Traefik:       pinned=%-18s latest=%s\n' "$cur_traefik" "$latest_traefik"
    printf 'Socket Proxy:  pinned=%-18s latest=%s\n' "$cur_sp" "$latest_sp"

    python3 - "$cur_traefik" "$latest_traefik" "$cur_sp" "$latest_sp" <<'PY'
import re, sys
ct, lt, cs, ls = sys.argv[1:5]
def major(tag):
    m = re.match(r"v?(\d+)\.", tag)
    return int(m.group(1)) if m else None

updates = []
if ct != lt:
    if major(ct) is not None and major(lt) is not None and major(lt) > major(ct):
        updates.append(f"MAJOR Traefik release available ({ct} -> {lt}); review breaking changes before manual upgrade.")
    else:
        updates.append(f"Traefik update available ({ct} -> {lt}). Review advisories, pin in compose.yaml and compose.public.yaml, then run 'sudo bash update.sh --apply'.")
if cs != ls:
    updates.append(f"Socket Proxy update available ({cs} -> {ls}). Review HAProxy rules/advisories, pin in compose.yaml, then run 'sudo bash update.sh --apply'.")

if not updates:
    print("All pinned infrastructure images are up to date.")
else:
    for msg in updates:
        print(f"NOTICE: {msg}")
PY
}

test_socket_proxy() {
    docker container inspect traefik-socket-proxy >/dev/null 2>&1 ||
        die "traefik-socket-proxy container is not running"

    local target_id sp_image
    target_id=$(docker inspect --format '{{.Id}}' traefik)
    [[ -n "$target_id" ]] || die "Could not inspect traefik container ID for non-destructive API test"
    sp_image=$(awk '$1 == "image:" && /socket-proxy/ {print $2; exit}' "$compose_file")
    [[ -n "$sp_image" ]] || die "Could not determine socket-proxy image from $compose_file"

    echo "Running non-destructive Docker API filtering checks against traefik-socket-proxy..."
    docker run --rm -i --network traefik-control --entrypoint sh "$sp_image" -s "$target_id" <<'EOF'
set -eu
target_id="$1"
check_http() {
    name="$1"; method="$2"; path="$3"; expected="$4"; extra_hdrs="${5:-}"
    code=$( (printf '%s %s HTTP/1.1\r\nHost: socket-proxy\r\nConnection: close\r\n%b\r\n' \
        "$method" "$path" "$extra_hdrs"; sleep 2) \
        | nc -w 5 socket-proxy 2375 | awk 'NR==1{print $2; exit}')
    if [ "$code" != "$expected" ]; then
        echo "FAIL $name: $method $path returned HTTP ${code:-none}, expected $expected" >&2
        exit 1
    fi
    echo "PASS $name ($method $path -> HTTP $code)"
}
check_http ping GET /_ping 200
check_http version GET /version 200
check_http containers GET /containers/json 200
check_http post_mutation POST /containers/create 403
check_http delete_mutation DELETE "/containers/${target_id}" 403
check_http exec_create POST "/containers/${target_id}/exec" 403
check_http archive_get GET "/containers/${target_id}/archive?path=/etc/hostname" 403
check_http archive_put PUT "/containers/${target_id}/archive?path=/tmp" 403
check_http changes_get GET "/containers/${target_id}/changes" 403
check_http export_get GET "/containers/${target_id}/export" 403
check_http logs_get GET "/containers/${target_id}/logs?stdout=1" 403
check_http top_get GET "/containers/${target_id}/top" 403
check_http ws_attach GET "/containers/${target_id}/attach/ws" 403 'Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n'
check_http info_get GET /info 403
check_http networks_get GET /networks 403
check_http volumes_get GET /volumes 403
check_http images_get GET /images/json 403
check_http secrets_get GET /secrets 403
EOF
}

apply_update() {
    [[ $EUID -eq 0 ]] || die "Run: sudo bash update.sh --apply"
    [[ -f "$src/install.sh" ]] || die "Run --apply from the traefik-config checkout directory"

    verify_traefik_tag_parity "$src/compose.yaml" "$src/compose.public.yaml"

    # Back up ACME storage files before pulling/restarting.
    local stamp
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    for acme_name in acme.json acme-public.json; do
        if [[ -f "$dest/data/${acme_name}" ]]; then
            install -d -m 0700 -o root -g root "$dest/backups"
            cp -p "$dest/data/${acme_name}" "$dest/backups/${acme_name}.${stamp}"
            chmod 0600 "$dest/backups/${acme_name}.${stamp}"
            echo "Backed up $dest/data/${acme_name} -> $dest/backups/${acme_name}.${stamp}"
        fi
    done

    # Pre-pull pinned images honoring active COMPOSE_FILE / PUBLIC_INGRESS_ENABLED.
    local pull_files=("$src/compose.yaml")
    if [[ -r "$dest/.env" ]]; then
        local active_compose pub_enabled
        active_compose=$(awk -F= '$1 == "COMPOSE_FILE" { sub(/^[^=]*=/, ""); gsub(/\r$/, ""); print; exit }' "$dest/.env")
        pub_enabled=$(awk -F= '$1 == "PUBLIC_INGRESS_ENABLED" { sub(/^[^=]*=/, ""); gsub(/\r$/, ""); print tolower($0); exit }' "$dest/.env")
        if [[ "$pub_enabled" == "true" || "$active_compose" == *"compose.public.yaml"* ]]; then
            [[ -f "$src/compose.public.yaml" ]] && pull_files+=("$src/compose.public.yaml")
        fi
    fi

    for img in $(awk '$1 == "image:" {print $2}' "${pull_files[@]}" | sort -u); do
        docker pull "$img"
    done

    # Reapply deployment and restart cleanly (preserving .env, secrets, and ACME storage).
    bash "$src/install.sh" --skip-dns

    # Verify Docker API filtering still blocks restricted endpoints after update.
    test_socket_proxy
}

case "${1:-}" in
    --check) check_updates ;;
    --apply) apply_update ;;
    --test-socket-proxy) test_socket_proxy ;;
    *)
        echo "Usage: $0 {--check | --apply | --test-socket-proxy}" >&2
        exit 1
        ;;
esac
