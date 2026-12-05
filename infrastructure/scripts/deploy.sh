#!/usr/bin/env bash
# Build, migrate and start the BarberBrody production stack on one Docker host.
#
#   bash infrastructure/scripts/deploy.sh                 # build + up + migrate + smoke
#   bash infrastructure/scripts/deploy.sh --skip-build     # reuse existing images
#   bash infrastructure/scripts/deploy.sh --migrate-only   # run migrations on a running stack
#   bash infrastructure/scripts/deploy.sh --no-smoke       # skip routing checks
#   bash infrastructure/scripts/deploy.sh --status         # show container status
#
# Requires: Docker Engine + Compose v2, .env.production at the repo root and
# populated files in infrastructure/secrets/. See docs/deployment-guide.md.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
COMPOSE_BASE="$ROOT/infrastructure/docker/compose.yaml"
COMPOSE_PROD="$ROOT/infrastructure/docker/compose.production.yaml"
ENV_FILE="${ENV_FILE:-$ROOT/.env.production}"
SECRETS_DIR="${SECRETS_DIR:-$ROOT/infrastructure/secrets}"
SERVICES=(identity catalog booking payment)

DO_BUILD=1
DO_UP=1
DO_MIGRATE=1
DO_SMOKE=1
STATUS_ONLY=0

usage() {
    awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "${BASH_SOURCE[0]}"
}

log() { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --skip-build) DO_BUILD=0 ;;
        --skip-migrate) DO_MIGRATE=0 ;;
        --migrate-only) DO_BUILD=0; DO_UP=0; DO_SMOKE=0 ;;
        --no-smoke) DO_SMOKE=0 ;;
        --status) STATUS_ONLY=1 ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1 (use --help)" ;;
    esac
    shift
done

compose() {
    docker compose \
        --project-directory "$ROOT" \
        -f "$COMPOSE_BASE" \
        -f "$COMPOSE_PROD" \
        --env-file "$ENV_FILE" \
        "$@"
}

env_value() {
    sed -n "s/^[[:space:]]*$1=//p" "$ENV_FILE" | tail -n 1 \
        | tr -d '\r' | sed -e 's/^"//' -e 's/"$//'
}

require_secret() {
    local name="$1"
    [ -s "$SECRETS_DIR/$name" ] || die "missing or empty secret: $SECRETS_DIR/$name"
}

require_secret_file() {
    local name="$1"
    [ -f "$SECRETS_DIR/$name" ] || die "missing secret file: $SECRETS_DIR/$name"
}

preflight() {
    command -v docker >/dev/null 2>&1 || die "docker is not installed"
    docker compose version >/dev/null 2>&1 || die "docker compose v2 is not available"
    command -v curl >/dev/null 2>&1 || warn "curl not found; smoke test will be skipped"

    [ -f "$ENV_FILE" ] || die "missing $ENV_FILE (copy infrastructure/docker/.env.production.example)"
    [ -f "$COMPOSE_BASE" ] || die "missing $COMPOSE_BASE"
    [ -f "$COMPOSE_PROD" ] || die "missing $COMPOSE_PROD"

    local public_url acme_email entrypoints
    public_url="$(env_value PUBLIC_URL)"
    acme_email="$(env_value ACME_EMAIL)"
    entrypoints="$(env_value TRAEFIK_ENTRYPOINTS)"

    [ -n "$public_url" ] || die "PUBLIC_URL is empty in $ENV_FILE"
    [ -n "$acme_email" ] || die "ACME_EMAIL is empty in $ENV_FILE (required by the production overlay)"
    case "$public_url" in
        https://*) ;;
        *) warn "PUBLIC_URL is not https:// ($public_url); TLS redirects may break integrations" ;;
    esac
    if [ -n "$entrypoints" ] && [ "$entrypoints" != "websecure" ]; then
        warn "TRAEFIK_ENTRYPOINTS=$entrypoints; production expects websecure"
    elif [ -z "$entrypoints" ]; then
        warn "TRAEFIK_ENTRYPOINTS is unset; default 'web' will bypass the TLS entrypoint"
    fi

    local key
    for key in identity catalog booking payment; do
        require_secret "app_key_${key}.txt"
        require_secret "db_password_${key}.txt"
    done
    require_secret internal_token.txt
    require_secret jwt-private.pem
    require_secret jwt-public.pem

    local external
    for external in \
        xendit_api_key.txt \
        xendit_webhook_token.txt \
        google_client_secret.txt \
        pusher_app_secret.txt \
        s3_access_key.txt \
        s3_secret_key.txt; do
        require_secret_file "$external"
        if [ ! -s "$SECRETS_DIR/$external" ]; then
            warn "$external is empty; that integration stays disabled"
        fi
    done

    if [ "$(env_value IMAGE_DISK)" = "s3" ]; then
        [ -s "$SECRETS_DIR/s3_access_key.txt" ] || die "IMAGE_DISK=s3 but s3_access_key.txt is empty"
        [ -s "$SECRETS_DIR/s3_secret_key.txt" ] || die "IMAGE_DISK=s3 but s3_secret_key.txt is empty"
    fi

    # File secrets are bind-mounted with host permissions and read by the
    # non-root www-data user, so 0600 makes the JWT key unreadable.
    if command -v stat >/dev/null 2>&1; then
        local mode
        mode="$(stat -c '%a' "$SECRETS_DIR/jwt-private.pem" 2>/dev/null || true)"
        if [ -n "$mode" ] && [ "$mode" != "644" ] && [ "$mode" != "640" ] && [ "$mode" != "444" ]; then
            warn "jwt-private.pem mode is $mode; identity containers may fail with 'Permission denied' (use chmod 644)"
        fi
    fi

    if [ -z "$(env_value PUSHER_APP_KEY)" ]; then
        warn "PUSHER_APP_KEY is empty; realtime notifications stay disabled"
    fi
}

run_migrations() {
    local service
    for service in "${SERVICES[@]}"; do
        log "Migrating ${service}_db"
        compose run --rm --no-deps "${service}-app" php artisan migrate --force
    done
}

run_smoke() {
    local attempts=3 attempt
    for attempt in $(seq 1 "$attempts"); do
        log "Smoke test (attempt ${attempt}/${attempts})"
        if PUBLIC_URL="$(env_value PUBLIC_URL)" bash "$ROOT/infrastructure/scripts/smoke-test.sh"; then
            return 0
        fi
        [ "$attempt" -eq "$attempts" ] && die "smoke test failed"
        sleep 10
    done
}

record_version() {
    local sha
    sha="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    printf '%s\n' "$sha" > "$ROOT/.deploy-version"
    log "Deployed commit: $sha"
}

preflight

if [ "$STATUS_ONLY" -eq 1 ]; then
    compose ps
    exit 0
fi

log "Validating compose configuration"
compose config >/dev/null

if [ "$DO_BUILD" -eq 1 ]; then
    log "Building images (COMPOSE_PARALLEL_LIMIT=${COMPOSE_PARALLEL_LIMIT:-1})"
    COMPOSE_PARALLEL_LIMIT="${COMPOSE_PARALLEL_LIMIT:-1}" DOCKER_BUILDKIT=1 compose build
fi

if [ "$DO_UP" -eq 1 ]; then
    log "Starting stack"
    compose up -d --remove-orphans
fi

if [ "$DO_MIGRATE" -eq 1 ]; then
    run_migrations
fi

if [ "$DO_SMOKE" -eq 1 ]; then
    if command -v curl >/dev/null 2>&1; then
        run_smoke
    else
        warn "curl not found; skipping smoke test"
    fi
fi

record_version
log "Current status"
compose ps
