#!/usr/bin/env bash
# Prepare a fresh Debian/Ubuntu host for the BarberBrody deployment.
#
#   sudo bash infrastructure/scripts/bootstrap-server.sh
#
# Installs Docker Engine + Compose v2 and enables the service. It does not open
# the firewall, change SSH or create users; do those explicitly (see output).
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: run as root (sudo bash $0)" >&2
    exit 1
fi

if [ ! -r /etc/os-release ]; then
    echo "ERROR: /etc/os-release not found; unsupported distribution" >&2
    exit 1
fi

. /etc/os-release
case "${ID:-}" in
    debian|ubuntu) ;;
    *) echo "ERROR: supported distributions are Debian and Ubuntu (found ${ID:-unknown})" >&2; exit 1 ;;
esac

echo "==> Installing packages"
apt-get update
apt-get install -y ca-certificates curl gnupg git openssl

echo "==> Adding the Docker repository"
install -m 0755 -d /etc/apt/keyrings
curl -fsSL "https://download.docker.com/linux/${ID}/gpg" \
    | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg

echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
https://download.docker.com/linux/${ID} ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list

apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

echo "==> Enabling Docker"
systemctl enable --now docker
docker compose version

cat <<'EOF'

Docker is ready. Next steps:
  1. DNS: point the public hostname at this host (A/AAAA).
  2. Firewall: allow inbound TCP 80 and 443 (Let's Encrypt + gateway).
     ufw allow 80/tcp && ufw allow 443/tcp
  3. Clone the deploy branch:
     git clone --branch feat/barberbrody-microservices https://github.com/Hanep77/barbershop.git
  4. Follow docs/deployment-guide.md sections 3-4:
     generate secrets, create .env.production, run infrastructure/scripts/deploy.sh.
  5. Never put this host on an untrusted network without a firewall: Docker
     publishes ports 80/443 directly.
EOF
