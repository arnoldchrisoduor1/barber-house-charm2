#!/usr/bin/env bash
# One-shot remote provisioner for Haus of Wellness (idempotent).
# Prefer menu option 6 in deploy.sh — this script is a fallback for first setup.
# For private repos, set GITHUB_TOKEN in the environment before running.
set -euo pipefail

REMOTE_DIR="/opt/haus-of-wellness"
GIT_URL="${GIT_URL:-https://github.com/arnoldchrisoduor1/barber-house-charm2.git}"
BRANCH="main"
WEB_PORT="3081"
API_PORT="8081"
WEB_DOMAIN="wellness.hauseoftech.com"
API_DOMAIN="api.wellness.hauseoftech.com"
NGINX_SITE="wellness"
GITHUB_TOKEN="${GITHUB_TOKEN:-${DEPLOY_GITHUB_TOKEN:-}}"

if [[ -n "$GITHUB_TOKEN" ]]; then
  AUTHED_URL="https://x-access-token:${GITHUB_TOKEN}@github.com/${GIT_URL#https://github.com/}"
else
  AUTHED_URL="$GIT_URL"
fi

echo "==> Base packages (skip heavy work if already present)"
export DEBIAN_FRONTEND=noninteractive
if command -v curl >/dev/null && command -v git >/dev/null; then
  echo "base tools present"
else
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl gnupg lsb-release git ufw openssl \
    apt-transport-https software-properties-common
fi

echo "==> swap"
if [[ ! -f /swapfile ]]; then
  fallocate -l 2G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=2048
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  echo "swap created"
else
  echo "swap exists"
fi

echo "==> Docker"
if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
  echo "Docker already installed"
else
  install -m 0755 -d /etc/apt/keyrings
  if [[ ! -f /etc/apt/keyrings/docker.asc ]]; then
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
  fi
  arch="$(dpkg --print-architecture)"
  codename="$(. /etc/os-release && echo "$VERSION_CODENAME")"
  echo "deb [arch=${arch} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${codename} stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
systemctl enable --now docke

echo "==> Nginx"
if command -v nginx >/dev/null; then
  echo "Nginx already installed"
else
  apt-get install -y -qq nginx
fi
systemctl enable --now nginx

echo "==> Certbot"
if command -v certbot >/dev/null; then
  echo "Certbot already installed"
else
  apt-get install -y -qq certbot python3-certbot-nginx
fi

echo "==> UFW"
ufw allow OpenSSH >/dev/null || true
ufw allow 80/tcp >/dev/null || true
ufw allow 443/tcp >/dev/null || true
ufw --force enable || true

echo "==> Clone Haus of Wellness"
if [[ -d "${REMOTE_DIR}/.git" ]]; then
  echo "Already cloned"
  cd "$REMOTE_DIR"
  git fetch origin
  git checkout "$BRANCH"
  git pull --ff-only origin "$BRANCH" || true
else
  mkdir -p "$(dirname "$REMOTE_DIR")"
  git clone --branch "$BRANCH" "$AUTHED_URL" "$REMOTE_DIR"
  cd "$REMOTE_DIR"
  git remote set-url origin "$GIT_URL"
fi

echo "==> .env (single file for API + web)"
if [[ ! -f infra/docker/.env ]]; then
  if [[ -f .env.example ]]; then
    cp .env.example infra/docker/.env
  elif [[ -f .env ]]; then
    cp .env infra/docker/.env
  else
    echo "MISSING root .env.example — create infra/docker/.env manually" >&2
    exit 1
  fi
  echo "Created infra/docker/.env — EDIT SECRETS before up (or copy root .env via deploy.sh)"
fi

echo "==> Nginx site ${NGINX_SITE} (does not touch hauseoftech)"
cat > "/etc/nginx/sites-available/${NGINX_SITE}" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${WEB_DOMAIN};
    client_max_body_size 25m;
    location / {
        proxy_pass http://127.0.0.1:${WEB_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
    }
}
server {
    listen 80;
    listen [::]:80;
    server_name ${API_DOMAIN};
    client_max_body_size 25m;
    location / {
        proxy_pass http://127.0.0.1:${API_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
EOF
ln -sfn "/etc/nginx/sites-available/${NGINX_SITE}" "/etc/nginx/sites-enabled/${NGINX_SITE}"
nginx -t
systemctl reload nginx

echo "==> Provision complete for Haus of Wellness"
echo "Compose dir: ${REMOTE_DIR}/infra/docker"
echo "Next: transfer prebuilt images, then:"
echo "  docker compose -p haus-wellness -f compose.yml -f compose.prod.yml -f compose.shared.yml up -d --no-build"
echo "Then (after DNS): certbot --nginx -d ${WEB_DOMAIN} -d ${API_DOMAIN} --cert-name ${WEB_DOMAIN}"
