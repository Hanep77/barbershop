# Deployment Guide — Proxmox VE / VPS + Docker Compose

Target: one application host plus one PostgreSQL host.

| Host | Role | Suggested specs |
|---|---|---|
| `bb-app` | Docker Engine + Compose (Traefik, frontend, 4 services, Redis) | 4 vCPU, 8 GB RAM, 40 GB disk |
| `bb-db` | PostgreSQL 17 server | 2 vCPU, 4 GB RAM, 40 GB disk |

No Kubernetes, K3s or Swarm. Docker Compose is the only orchestrator. Deploy
from `feat/barberbrody-microservices`; `main` does not contain the latest
service-to-service and JWT-permission fixes.

> Every Compose command must pass `--project-directory .`. The Compose file
> lives in `infrastructure/docker/`, so without it build contexts, bind mounts
> and secret paths resolve inside that directory instead of the repository
> root.

## 1. Prepare the application host

On Debian 12 or Ubuntu 24.04:

```bash
git clone --branch feat/barberbrody-microservices https://github.com/Hanep77/barbershop.git
cd barbershop
sudo bash infrastructure/scripts/bootstrap-server.sh
```

The script installs Docker Engine, the Compose plugin and the Buildx plugin,
and enables the Docker service. It does not touch the firewall or SSH. The
equivalent manual steps are in the script; add your deployment user to the
`docker` group or use `sudo` for the commands below.

## 2. Prepare the database host

```bash
apt install -y postgresql
```

Bind PostgreSQL to the private network only
(`/etc/postgresql/*/main/postgresql.conf`):

```ini
listen_addresses = '10.10.10.11'
```

Allow the application host in `pg_hba.conf`:

```ini
host    all             all             10.10.10.10/32         scram-sha-256
```

Generate the secrets on the application host first (section 3), then copy the
`db_password_*.txt` files to the database host and provision one role and one
database per service:

```bash
sudo SECRETS_DIR=/path/to/secrets sh infrastructure/postgres/init.sh
```

Open PostgreSQL only to the application host (Proxmox firewall / `ufw`):

```bash
ufw allow from 10.10.10.10 to any port 5432 proto tcp
```

## 3. Get the code, secrets and environment

If the repository was not cloned in section 1:

```bash
git clone --branch feat/barberbrody-microservices https://github.com/Hanep77/barbershop.git
cd barbershop
```

Generate secrets (creates one app key and DB password per service, the internal
service token and the RSA JWT key pair):

```bash
bash infrastructure/scripts/generate-dev-secrets.sh
```

Do not re-run the generator on an existing deployment: it rotates every
`APP_KEY`, the database passwords and the JWT key pair.

Replace the placeholder credentials before enabling the integrations:

| Secret file | Value |
|---|---|
| `infrastructure/secrets/xendit_api_key.txt` | Xendit secret API key |
| `infrastructure/secrets/xendit_webhook_token.txt` | Xendit webhook verification token |
| `infrastructure/secrets/google_client_secret.txt` | Google OAuth client secret |
| `infrastructure/secrets/pusher_app_secret.txt` | Pusher app secret |

Or copy an existing production JWT key pair into
`infrastructure/secrets/jwt-private.pem` and `jwt-public.pem`. The private key
is mounted only into `identity-app` and `identity-worker`.

`jwt-private.pem` must be readable by the non-root `www-data` user inside the
container (`chmod 644`) because Compose bind-mounts file secrets with their host
permissions. The generator already does this; check it if you copy keys
manually.

Create the production environment file:

```bash
cp infrastructure/docker/.env.production.example .env.production
```

```dotenv
PUBLIC_URL=https://barberbrody.example.com
TRAEFIK_ENTRYPOINTS=websecure
ACME_EMAIL=admin@example.com
DB_HOST=10.10.10.11
DB_PORT=5432
DB_SSLMODE=require
GOOGLE_CLIENT_ID=...
PUSHER_APP_ID=...
PUSHER_APP_KEY=...
PUSHER_APP_CLUSTER=ap1
XENDIT_BASE_URL=https://api.xendit.co
COMPOSE_PARALLEL_LIMIT=1
```

The frontend bakes `PUSHER_APP_KEY` at build time; rebuild the `frontend`
service after changing it. `PUBLIC_URL` drives CORS, OAuth redirects and Xendit
callbacks, so it must match the public HTTPS origin exactly.

## 4. Deploy

```bash
bash infrastructure/scripts/deploy.sh
```

The script validates `.env.production` and the secret files, validates the
Compose configuration, builds the images (sequentially by default), starts the
stack, runs migrations for each service and executes the routing smoke test.
The commit that was deployed is written to `.deploy-version`.

Useful modes:

```bash
bash infrastructure/scripts/deploy.sh --skip-build    # reuse built images
bash infrastructure/scripts/deploy.sh --migrate-only  # migrations on a running stack
bash infrastructure/scripts/deploy.sh --no-smoke      # skip routing checks
bash infrastructure/scripts/deploy.sh --status        # container status
```

Equivalent manual commands:

```bash
docker compose --project-directory . \
  -f infrastructure/docker/compose.yaml \
  -f infrastructure/docker/compose.production.yaml \
  --env-file .env.production config

docker compose --project-directory . \
  -f infrastructure/docker/compose.yaml \
  -f infrastructure/docker/compose.production.yaml \
  --env-file .env.production up -d --build
```

## 5. Migrations

`deploy.sh` runs migrations automatically. To do it by hand, once per service:

```bash
for s in identity catalog booking payment; do
  docker compose --project-directory . \
    -f infrastructure/docker/compose.yaml \
    -f infrastructure/docker/compose.production.yaml \
    --env-file .env.production \
    run --rm --no-deps "${s}-app" php artisan migrate --force
done
```

Never point two services at the same database and never run a cross-service
migration.

## 6. DNS and TLS

- Point the `PUBLIC_URL` hostname A/AAAA record at the application host.
- Allow inbound TCP 80 and 443; the ACME HTTP challenge needs port 80.
- Traefik obtains the certificate from Let's Encrypt and stores it in the
  `traefik_acme` volume.
- `TRAEFIK_ENTRYPOINTS=websecure` makes every router listen on the TLS
  entrypoint; the static configuration redirects `:80` to `:443`.
- For local development use `compose.local.yaml` (HTTP only, Traefik on 8080).

## 7. Verify

```bash
PUBLIC_URL=https://barberbrody.example.com \
  bash infrastructure/scripts/smoke-test.sh

curl -fsS https://barberbrody.example.com/            # frontend
curl -fsS https://barberbrody.example.com/api/barbershop
curl -i -X POST https://barberbrody.example.com/api/payments/webhook/xendit
# expected: 401/503 when the token is missing/unconfigured, never 200
```

The smoke test checks the frontend, public catalog, unauthenticated responses
from each service, that `/internal/*` is not routed, and the Xendit webhook.
Then verify in the browser: register/login, create a barbershop, book a slot,
open the payment page and the admin dashboard.

`docker compose ps` should show every `app`/`web` container as `healthy`.
Workers intentionally have their healthcheck disabled.

## 8. Operations

- Wrapper for all Compose commands:
  ```bash
  alias bb='docker compose --project-directory . \
    -f infrastructure/docker/compose.yaml \
    -f infrastructure/docker/compose.production.yaml \
    --env-file .env.production'
  ```
- Logs: `bb logs -f --tail=100 <service>` (JSON logs capped at 10 MB × 3 files
  per container).
- Restart policy: `unless-stopped`.
- Health: `bb ps`; app containers check PHP-FPM TCP, web containers check
  `/up`, Redis checks `PING`.
- Scaling stateless services (web/app behind Traefik):
  ```bash
  bb up -d --scale catalog-app=2 --scale catalog-web=2
  ```
  No fixed `container_name` is used. Catalog uploads use the shared
  `catalog_storage` volume; all replicas must run on the same Docker host.
- Resource limits are per service (`mem_limit`, `cpus`). Adjust in
  `infrastructure/docker/compose.yaml`.
- Docker socket is exposed to Traefik only through the read-only
  `docker-socket-proxy` (`POST=0`).
- Never commit `.env.production` or `infrastructure/secrets`.

## 9. Rollback

```bash
git fetch --all
git switch --detach <previous-commit>
bash infrastructure/scripts/deploy.sh
```

Rebuild is required because images are built on the host. Database migrations
are forward-only; restore the database from backup if a migration must be
reverted. Take a PostgreSQL dump before every deploy that adds migrations.

## 10. Load testing / monitoring (later phase)

- `infrastructure/k6/booking-flow.js` provides a k6 scenario.
- Prometheus/Grafana/cAdvisor/Node Exporter are out of scope for this
  iteration; the compose file is ready for them under `infrastructure/monitoring/`.

## 11. Object storage for catalog images (optional)

Catalog image uploads use the disk selected by `IMAGE_DISK`. The default is
`public` (local volume + Catalog Nginx). Set `IMAGE_DISK=s3` to use any
S3-compatible store such as MinIO. The image already contains
`league/flysystem-aws-s3-v3`.

Environment (`.env.production`):

```dotenv
IMAGE_DISK=s3
AWS_DEFAULT_REGION=us-east-1
AWS_BUCKET=barberbrody-images
# Internal endpoint used by the API container (LAN, no TLS, no hairpin NAT).
AWS_ENDPOINT=http://192.168.43.160:9000
# Public URL written to the database; include the bucket for path-style URLs.
AWS_URL=https://storage.barberbrody.biz.id/barberbrody-images
AWS_USE_PATH_STYLE_ENDPOINT=true
```

Credentials are Docker secrets, not environment values:

```bash
printf '%s' '<access-key>' > infrastructure/secrets/s3_access_key.txt
printf '%s' '<secret-key>' > infrastructure/secrets/s3_secret_key.txt
chmod 644 infrastructure/secrets/s3_*.txt
```

`compose.yaml` maps them through `AWS_ACCESS_KEY_ID_FILE` and
`AWS_SECRET_ACCESS_KEY_FILE`; the entrypoint resolves `*_FILE` variables on
start.

Bucket requirements:

- Bucket `barberbrody-images` exists.
- A service user (for example `catalog`) with read/write access to that bucket.
- Anonymous read on the `barbershops/` prefix so `<img>` tags work without
  expiring presigned URLs.

Rollout:

1. Deploy with `IMAGE_DISK=public` first (safe, no behaviour change).
2. Create the bucket, user and public-read policy.
3. Set `IMAGE_DISK=s3` and rebuild Catalog:
   ```bash
   docker compose --project-directory . \
     -f infrastructure/docker/compose.yaml \
     -f infrastructure/docker/compose.production.yaml \
     --env-file .env.production build catalog-app catalog-worker
   bash infrastructure/scripts/deploy.sh --skip-build
   ```
4. Upload an image from the admin UI, open the returned `image_url`, delete it
   and confirm the object disappears from the bucket.

Old local uploads keep working after the switch because `image_url` is stored
per row; deletion picks the disk from the URL (`/storage/` uses the local
`public` disk, the configured `AWS_URL` prefix uses `s3`). To migrate existing
files, copy `storage/app/public/barbershops` into the bucket and rewrite the
`barberbrody_images.image_url` rows.

