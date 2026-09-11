#!/usr/bin/env bash
# First-time (idempotent) server provisioning for Haus of Wellness on the shared droplet.
# Detects what's missing and only installs/creates what's needed.
# Must NOT disrupt Haus of Tech landing (/opt/haus-of-tech-landing, nginx hauseoftech, :3080).

provision_certbot_args() {
  local args=(-d "${DEPLOY_DOMAIN}")
  if [[ -n "${DEPLOY_API_DOMAIN:-}" ]]; then
    args+=(-d "${DEPLOY_API_DOMAIN}")
  fi
  if [[ "${DEPLOY_INCLUDE_WWW}" == "1" ]]; then
    args+=(-d "www.${DEPLOY_DOMAIN}")
  fi
  printf '%q ' "${args[@]}"
}

provision_server() {
  log_step_start "prov" "Provision server (${DEPLOY_SITE_NAME})"

  config_ensure || return 1
  config_assert_isolation || return 1
  ssh_setup_keys || return 1
  ssh_offer_config_alias

  ui_section "Provisioning plan (shared server — preserve landing)"
  echo "  Host:        ${DEPLOY_USER}@${DEPLOY_HOST}"
  echo "  Dir:         ${DEPLOY_REMOTE_DIR}  (compose in …/${DEPLOY_APP_SUBDIR})"
  echo "  Domains:     ${DEPLOY_DOMAIN} + ${DEPLOY_API_DOMAIN:-"(no api domain)"}"
  echo "  Ports:       web ${DEPLOY_APP_PORT}  api ${DEPLOY_API_PORT} (127.0.0.1)"
  echo "  Compose -p:  ${DEPLOY_COMPOSE_PROJECT}"
  echo "  Nginx site:  ${DEPLOY_NGINX_SITE}"
  echo "  Neighbor:    landing at /opt/haus-of-tech-landing (:3080) must stay up"
  echo "  System pkgs: install only if missing (Docker/Nginx/Certbot/UFW)"
  echo ""
  if ! ui_confirm "Proceed with provisioning?" Y; then
    log_step_skip "prov" "Provision server" "declined"
    return 0
  fi

  # --- Base packages ---
  if ssh_cmd "command -v curl >/dev/null && command -v git >/dev/null && command -v openssl >/dev/null"; then
    log_ok "Base packages already present — skipping apt install"
    change_record "(no changes) base apt packages already present"
  else
    log_info "Updating apt & installing base packages…"
    ssh_cmd "export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq
      apt-get install -y -qq ca-certificates curl gnupg lsb-release git ufw openssl \
        apt-transport-https software-properties-common >/dev/null"
    change_record "[ensured]   base apt packages (curl,git,ufw,openssl,…)"
  fi

  # --- Swap ---
  if ssh_cmd "test -f /swapfile || swapon --show | grep -q ."; then
    log_info "Swap already present"
    change_record "(no changes) swap already configured"
  else
    log_info "Creating 2G swapfile…"
    ssh_cmd "
      fallocate -l 2G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=2048
      chmod 600 /swapfile
      mkswap /swapfile
      swapon /swapfile
      grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
    "
    change_record "[created]   2G /swapfile"
  fi

  # --- Docker ---
  if ssh_cmd "command -v docker >/dev/null && docker compose version >/dev/null 2>&1"; then
    log_ok "Docker + Compose already installed"
    change_record "(no changes) Docker already installed"
  else
    log_info "Installing Docker Engine + Compose plugin…"
    ssh_cmd "
      export DEBIAN_FRONTEND=noninteractive
      install -m 0755 -d /etc/apt/keyrings
      if [[ ! -f /etc/apt/keyrings/docker.asc ]]; then
        curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
        chmod a+r /etc/apt/keyrings/docker.asc
      fi
      arch=\$(dpkg --print-architecture)
      codename=\$(. /etc/os-release && echo \"\$VERSION_CODENAME\")
      echo \"deb [arch=\${arch} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \${codename} stable\" \
        > /etc/apt/sources.list.d/docker.list
      apt-get update -qq
      apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
      systemctl enable --now docke
    "
    change_record "[installed] docker-ce, docker-compose-plugin"
  fi
  ssh_cmd "systemctl enable --now docker" || true
  log_ok "$(ssh_cmd 'docker --version; docker compose version')"

  # --- Nginx ---
  if ssh_cmd "command -v nginx >/dev/null"; then
    log_ok "Nginx already installed"
    change_record "(no changes) Nginx already installed"
  else
    log_info "Installing Nginx…"
    ssh_cmd "export DEBIAN_FRONTEND=noninteractive; apt-get install -y -qq nginx; systemctl enable --now nginx"
    change_record "[installed] nginx"
  fi

  # --- Certbot ---
  if ssh_cmd "command -v certbot >/dev/null"; then
    log_ok "Certbot already installed"
    change_record "(no changes) Certbot already installed"
  else
    log_info "Installing Certbot…"
    ssh_cmd "export DEBIAN_FRONTEND=noninteractive; apt-get install -y -qq certbot python3-certbot-nginx"
    change_record "[installed] certbot, python3-certbot-nginx"
  fi

  # --- UFW ---
  if ssh_cmd "ufw status 2>/dev/null | grep -qi 'Status: active'"; then
    log_ok "UFW already active — ensuring 22/80/443 allowed"
    ssh_cmd "
      ufw allow OpenSSH >/dev/null || true
      ufw allow 80/tcp >/dev/null || true
      ufw allow 443/tcp >/dev/null || true
      ufw status | head -20
    "
    change_record "(no changes) UFW already active (rules ensured)"
  else
    log_info "Configuring UFW (22/80/443)…"
    ssh_cmd "
      ufw allow OpenSSH >/dev/null
      ufw allow 80/tcp >/dev/null
      ufw allow 443/tcp >/dev/null
      ufw --force enable >/dev/null
      ufw status
    "
    change_record "[enabled]   ufw rules for 22, 80, 443"
  fi

  # --- Project directory / clone ---
  if ssh_cmd "test -d '${DEPLOY_REMOTE_DIR}/.git'"; then
    log_ok "Project already cloned at ${DEPLOY_REMOTE_DIR}"
    change_record "(no changes) repo already at ${DEPLOY_REMOTE_DIR}"
    git_prepare_private_remote "provision pull" || true
    if [[ -n "${DEPLOY_GITHUB_TOKEN:-}" ]]; then
      local authed origin_clean
      authed="$(git_authed_https_url)"
      origin_clean="$(git_https_url)"
      ssh_cmd "cd '${DEPLOY_REMOTE_DIR}' && git fetch $(printf '%q' "$authed") '${DEPLOY_BRANCH}:refs/remotes/origin/${DEPLOY_BRANCH}' && git checkout '${DEPLOY_BRANCH}' && git merge --ff-only 'origin/${DEPLOY_BRANCH}' && git remote set-url origin $(printf '%q' "$origin_clean")" || true
    else
      ssh_cmd "cd '${DEPLOY_REMOTE_DIR}' && git fetch origin && git checkout '${DEPLOY_BRANCH}' && git pull --ff-only origin '${DEPLOY_BRANCH}'" || true
    fi
  else
    log_info "Cloning → ${DEPLOY_REMOTE_DIR}"
    git_prepare_private_remote "provision clone" || return 1
    local clone_url
    clone_url="$(git_authed_https_url)"
    if ! ssh_cmd "mkdir -p '$(dirname "$DEPLOY_REMOTE_DIR")' && git clone --branch '${DEPLOY_BRANCH}' $(printf '%q' "$clone_url") '${DEPLOY_REMOTE_DIR}'"; then
      log_warn "Clone failed — prompting for GitHub PAT…"
      git_ensure_github_token || return 1
      clone_url="$(git_authed_https_url)"
      ssh_cmd "mkdir -p '$(dirname "$DEPLOY_REMOTE_DIR")' && git clone --branch '${DEPLOY_BRANCH}' $(printf '%q' "$clone_url") '${DEPLOY_REMOTE_DIR}'" || return 1
    fi
    ssh_cmd "cd '${DEPLOY_REMOTE_DIR}' && git remote set-url origin $(printf '%q' "$(git_https_url)")" || true
    change_record "[cloned]    $(git_https_url) → ${DEPLOY_REMOTE_DIR}"
  fi

  # .env is owned by the deploy .env step (copy root .env or edit on server).
  # Do not invent secrets here — only ensure the compose directory exists.
  local remote_env="$(deploy_remote_compose_dir)/.env"
  if ssh_cmd "test -f '${remote_env}'"; then
    log_ok "Server .env already present at ${remote_env}"
  else
    log_warn "No server .env yet — full deploy will ask to copy root .env or edit"
  fi

  # --- Nginx site (own file — never touch hauseoftech site) ---
  provision_nginx_site

  # --- Optional SSL ---
  if [[ -n "${DEPLOY_DOMAIN:-}" ]]; then
    local live="/etc/letsencrypt/live/${DEPLOY_DOMAIN}"
    if ssh_cmd "test -f '${live}/fullchain.pem'"; then
      log_ok "SSL cert already present for ${DEPLOY_DOMAIN}"
      change_record "(no changes) SSL cert already for ${DEPLOY_DOMAIN}"
    elif ui_confirm "Issue Let's Encrypt cert for ${DEPLOY_DOMAIN} (+ API domain)? (needs DNS → this server)" N; then
      local email
      email="$(ui_ask "Email for Let's Encrypt" "arnoldchrisoduor@gmail.com")"
      local cert_args
      cert_args="$(provision_certbot_args)"
      if ssh_cmd "certbot --nginx ${cert_args} --non-interactive --agree-tos -m '${email}' --redirect --cert-name '${DEPLOY_DOMAIN}'"; then
        change_record "[issued]    SSL cert for ${DEPLOY_DOMAIN}"
      else
        log_warn "Certbot failed — expected if DNS is not pointed here yet. Re-run after DNS."
      fi
    else
      log_info "Skipping SSL for now — nginx HTTP config is ready for when DNS points here"
    fi
  else
    log_info "No domain set — skipping SSL"
  fi

  # Verify landing nginx site still present
  if ssh_cmd "test -f /etc/nginx/sites-available/hauseoftech || test -f /etc/nginx/sites-enabled/hauseoftech"; then
    log_ok "Landing nginx site still present (hauseoftech)"
    change_record "(verified)  landing nginx site untouched"
  else
    log_warn "Landing nginx site not found — landing may not be provisioned yet"
  fi

  log_step_ok "prov" "Provision server" "complete"
}

provision_nginx_site() {
  local web_domain api_domain
  web_domain="${DEPLOY_DOMAIN:-${DEPLOY_HOST}}"
  api_domain="${DEPLOY_API_DOMAIN:-api.${web_domain}}"

  local tpl="${DEPLOY_ROOT}/deploy/templates/nginx-wellness.conf.tpl"
  if [[ ! -f "$tpl" ]]; then
    log_err "Missing nginx template: deploy/templates/nginx-wellness.conf.tpl"
    return 1
  fi

  local rendered
  rendered="$(sed \
    -e "s/__WEB_DOMAIN__/${web_domain}/g" \
    -e "s/__API_DOMAIN__/${api_domain}/g" \
    -e "s/__WEB_PORT__/${DEPLOY_APP_PORT}/g" \
    -e "s/__API_PORT__/${DEPLOY_API_PORT}/g" \
    "$tpl")"

  local remote_conf="/etc/nginx/sites-available/${DEPLOY_NGINX_SITE}"
  local remote_enabled="/etc/nginx/sites-enabled/${DEPLOY_NGINX_SITE}"

  # Never overwrite the landing site config
  if [[ "${DEPLOY_NGINX_SITE}" == "hauseoftech" ]]; then
    log_err "Refusing to write nginx site named hauseoftech (landing)"
    return 1
  fi

  local existing=""
  existing="$(ssh_cmd "cat '${remote_conf}' 2>/dev/null" || true)"
  if [[ "$existing" == "$rendered" ]]; then
    log_ok "Nginx site config already correct (${DEPLOY_NGINX_SITE})"
    change_record "(no changes) Nginx config already correct"
  else
    if ssh_cmd "test -f '${remote_conf}' && grep -q 'managed by Certbot' '${remote_conf}'"; then
      log_ok "Nginx site already has Certbot SSL — leaving untouched"
      change_record "(no changes) Nginx ${DEPLOY_NGINX_SITE} already SSL-managed"
    else
      printf '%s\n' "$rendered" | ssh_cmd "cat > '${remote_conf}'"
      change_record "[created]   ${remote_conf}"
      log_ok "Wrote ${remote_conf}"
    fi
  fi

  ssh_cmd "
    ln -sfn '${remote_conf}' '${remote_enabled}'
    nginx -t
    systemctl reload nginx
  "
  change_record "[enabled]   nginx site ${DEPLOY_NGINX_SITE} (nginx -t + reload)"
}
