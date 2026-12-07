#!/usr/bin/env bash
# Load / save deploy.config and gather connection settings interactively.

DEPLOY_CONFIG_FILE="${DEPLOY_ROOT}/deploy.config"

# Defaults — Haus of Wellness on shared droplet with Haus of Tech landing
DEPLOY_HOST="${DEPLOY_HOST:-77.216.213.105}"
DEPLOY_USER="${DEPLOY_USER:-root}"
DEPLOY_SSH_KEY="${DEPLOY_SSH_KEY:-$HOME/.ssh/id_ed25519}"
DEPLOY_SSH_ALIAS="${DEPLOY_SSH_ALIAS:-wellness-deploy}"
DEPLOY_REMOTE_DIR="${DEPLOY_REMOTE_DIR:-/opt/hauseoftech/barber-house-charm2}"
DEPLOY_APP_SUBDIR="${DEPLOY_APP_SUBDIR:-infra/docker}"
DEPLOY_DOMAIN="${DEPLOY_DOMAIN:-wellness.hauseoftech.com}"
DEPLOY_API_DOMAIN="${DEPLOY_API_DOMAIN:-api.wellness.hauseoftech.com}"
DEPLOY_APP_PORT="${DEPLOY_APP_PORT:-3081}"
DEPLOY_API_PORT="${DEPLOY_API_PORT:-8081}"
# HTTPS form so server clone/pull can use a PAT for private repos
DEPLOY_GIT_URL="${DEPLOY_GIT_URL:-https://github.com/arnoldchrisoduor1/barber-house-charm2.git}"
# Session-only; prompted when needed — never written to deploy.config
DEPLOY_GITHUB_TOKEN="${DEPLOY_GITHUB_TOKEN:-}"
DEPLOY_BRANCH="${DEPLOY_BRANCH:-main}"
DEPLOY_SITE_NAME="${DEPLOY_SITE_NAME:-haus-of-wellness}"
DEPLOY_COMPOSE_PROJECT="${DEPLOY_COMPOSE_PROJECT:-haus-wellness}"
DEPLOY_NGINX_SITE="${DEPLOY_NGINX_SITE:-wellness}"
DEPLOY_INCLUDE_WWW="${DEPLOY_INCLUDE_WWW:-0}"
DEPLOY_PUBLIC_URL="${DEPLOY_PUBLIC_URL:-}"
DEPLOY_API_PUBLIC_URL="${DEPLOY_API_PUBLIC_URL:-}"
# Always verify the co-hosted marketing landing page after deploy
DEPLOY_NEIGHBOR_URL="${DEPLOY_NEIGHBOR_URL:-https://hauseoftech.com}"
DEPLOY_NEIGHBOR_INTERNAL="${DEPLOY_NEIGHBOR_INTERNAL:-http://127.0.0.1:3080/}"
DEPLOY_IMAGE_API="${DEPLOY_IMAGE_API:-haus-wellness-api:deploy}"
DEPLOY_IMAGE_WEB="${DEPLOY_IMAGE_WEB:-haus-wellness-web:deploy}"
DEPLOY_ARTIFACTS_DIR="${DEPLOY_ARTIFACTS_DIR:-${DEPLOY_ROOT}/deploy/artifacts}"

# Reserved by Haus of Tech landing on this droplet — Wellness must not reuse.
_LANDING_REMOTE_DIR="/opt/haus-of-tech-landing"
_LANDING_COMPOSE="haus-of-tech"
_LANDING_NGINX="hauseoftech"
_LANDING_PORT="3080"

# Absolute paths derived from config
deploy_local_app_dir() {
  echo "${DEPLOY_ROOT}"
}

deploy_remote_compose_dir() {
  if [[ -z "${DEPLOY_APP_SUBDIR}" || "${DEPLOY_APP_SUBDIR}" == "." ]]; then
    echo "${DEPLOY_REMOTE_DIR}"
  else
    echo "${DEPLOY_REMOTE_DIR}/${DEPLOY_APP_SUBDIR}"
  fi
}

deploy_compose_files() {
  echo "-f compose.yml -f compose.prod.yml -f compose.shared.yml"
}

deploy_compose_cmd() {
  echo "cd '$(deploy_remote_compose_dir)' && docker compose -p '${DEPLOY_COMPOSE_PROJECT}' $(deploy_compose_files)"
}

# Refuse colliding with the landing page (or unsafe values).
config_assert_isolation() {
  local problems=0
  if [[ -z "${DEPLOY_REMOTE_DIR}" || "${DEPLOY_REMOTE_DIR}" == "/" ]]; then
    log_err "DEPLOY_REMOTE_DIR is empty or unsafe"
    problems=1
  fi
  if [[ "${DEPLOY_REMOTE_DIR}" == "${_LANDING_REMOTE_DIR}" ]]; then
    log_err "DEPLOY_REMOTE_DIR collides with landing page (${_LANDING_REMOTE_DIR})"
    problems=1
  fi
  if [[ "${DEPLOY_COMPOSE_PROJECT}" == "${_LANDING_COMPOSE}" ]]; then
    log_err "DEPLOY_COMPOSE_PROJECT collides with landing (${_LANDING_COMPOSE})"
    problems=1
  fi
  if [[ "${DEPLOY_NGINX_SITE}" == "${_LANDING_NGINX}" ]]; then
    log_err "DEPLOY_NGINX_SITE collides with landing (${_LANDING_NGINX})"
    problems=1
  fi
  if [[ "${DEPLOY_APP_PORT}" == "${_LANDING_PORT}" ]]; then
    log_err "DEPLOY_APP_PORT ${DEPLOY_APP_PORT} is taken by landing web"
    problems=1
  fi
  if [[ -z "${DEPLOY_COMPOSE_PROJECT}" ]]; then
    log_err "DEPLOY_COMPOSE_PROJECT must be set"
    problems=1
  fi
  if [[ -z "${DEPLOY_NGINX_SITE}" ]]; then
    log_err "DEPLOY_NGINX_SITE must be set"
    problems=1
  fi
  if ! [[ "${DEPLOY_APP_PORT}" =~ ^[0-9]+$ ]]; then
    log_err "DEPLOY_APP_PORT must be numeric"
    problems=1
  fi
  if ! [[ "${DEPLOY_API_PORT}" =~ ^[0-9]+$ ]]; then
    log_err "DEPLOY_API_PORT must be numeric"
    problems=1
  fi
  if [[ "${DEPLOY_APP_PORT}" == "${DEPLOY_API_PORT}" ]]; then
    log_err "Web and API host ports must differ"
    problems=1
  fi
  if [[ $problems -ne 0 ]]; then
    log_err "Aborting — fix deploy.config (shared-server isolation)"
    return 1
  fi
  return 0
}

config_load() {
  if [[ -f "$DEPLOY_CONFIG_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$DEPLOY_CONFIG_FILE"
  fi
  # Expand ~ or $HOME left literal from older saved configs
  DEPLOY_SSH_KEY="${DEPLOY_SSH_KEY/#\~/$HOME}"
  DEPLOY_SSH_KEY="${DEPLOY_SSH_KEY/\$HOME/$HOME}"
  if [[ -z "${DEPLOY_PUBLIC_URL:-}" ]]; then
    if [[ -n "${DEPLOY_DOMAIN:-}" ]]; then
      DEPLOY_PUBLIC_URL="https://${DEPLOY_DOMAIN}"
    else
      DEPLOY_PUBLIC_URL="http://${DEPLOY_HOST}"
    fi
  fi
  if [[ -z "${DEPLOY_API_PUBLIC_URL:-}" ]]; then
    if [[ -n "${DEPLOY_API_DOMAIN:-}" ]]; then
      DEPLOY_API_PUBLIC_URL="https://${DEPLOY_API_DOMAIN}"
    else
      DEPLOY_API_PUBLIC_URL="http://${DEPLOY_HOST}:${DEPLOY_API_PORT}"
    fi
  fi
  DEPLOY_ARTIFACTS_DIR="${DEPLOY_ARTIFACTS_DIR:-${DEPLOY_ROOT}/deploy/artifacts}"
}

config_save() {
  cat >"$DEPLOY_CONFIG_FILE" <<EOF
# Generated by deploy.sh — local only (gitignored)
DEPLOY_HOST='${DEPLOY_HOST}'
DEPLOY_USER='${DEPLOY_USER}'
DEPLOY_SSH_KEY='${DEPLOY_SSH_KEY}'
DEPLOY_SSH_ALIAS='${DEPLOY_SSH_ALIAS}'
DEPLOY_REMOTE_DIR='${DEPLOY_REMOTE_DIR}'
DEPLOY_APP_SUBDIR='${DEPLOY_APP_SUBDIR}'
DEPLOY_DOMAIN='${DEPLOY_DOMAIN}'
DEPLOY_API_DOMAIN='${DEPLOY_API_DOMAIN}'
DEPLOY_APP_PORT='${DEPLOY_APP_PORT}'
DEPLOY_API_PORT='${DEPLOY_API_PORT}'
DEPLOY_GIT_URL='${DEPLOY_GIT_URL}'
DEPLOY_BRANCH='${DEPLOY_BRANCH}'
DEPLOY_SITE_NAME='${DEPLOY_SITE_NAME}'
DEPLOY_COMPOSE_PROJECT='${DEPLOY_COMPOSE_PROJECT}'
DEPLOY_NGINX_SITE='${DEPLOY_NGINX_SITE}'
DEPLOY_INCLUDE_WWW='${DEPLOY_INCLUDE_WWW}'
DEPLOY_PUBLIC_URL='${DEPLOY_PUBLIC_URL}'
DEPLOY_API_PUBLIC_URL='${DEPLOY_API_PUBLIC_URL}'
DEPLOY_NEIGHBOR_URL='${DEPLOY_NEIGHBOR_URL}'
DEPLOY_NEIGHBOR_INTERNAL='${DEPLOY_NEIGHBOR_INTERNAL}'
DEPLOY_IMAGE_API='${DEPLOY_IMAGE_API}'
DEPLOY_IMAGE_WEB='${DEPLOY_IMAGE_WEB}'
EOF
  change_record "[saved]     deploy.config → ${DEPLOY_HOST} (${DEPLOY_USER})"
  log_ok "Saved ${DEPLOY_CONFIG_FILE}"
}

# Interactive (or reuse-saved) config collection.
config_ensure() {
  config_load

  if [[ -f "$DEPLOY_CONFIG_FILE" ]]; then
    log_info "Found saved config: ${DEPLOY_USER}@${DEPLOY_HOST}  key=${DEPLOY_SSH_KEY}"
    log_info "App: ${DEPLOY_SITE_NAME}  dir=${DEPLOY_REMOTE_DIR}  web=${DEPLOY_APP_PORT} api=${DEPLOY_API_PORT} nginx=${DEPLOY_NGINX_SITE}"
    if ui_confirm "Use saved server config?" Y; then
      config_load
      config_assert_isolation || return 1
      return 0
    fi
  fi

  ui_section "Server connection (Haus of Wellness — shared with landing on ${DEPLOY_HOST})"
  DEPLOY_HOST="$(ui_ask "Server host/IP" "$DEPLOY_HOST")"
  DEPLOY_USER="$(ui_ask "SSH user" "$DEPLOY_USER")"
  DEPLOY_SSH_KEY="$(ui_ask "SSH private key path" "$DEPLOY_SSH_KEY")"
  DEPLOY_SSH_ALIAS="$(ui_ask "SSH config alias" "$DEPLOY_SSH_ALIAS")"
  DEPLOY_REMOTE_DIR="$(ui_ask "Remote project directory" "$DEPLOY_REMOTE_DIR")"
  DEPLOY_APP_SUBDIR="$(ui_ask "Compose subdirectory" "$DEPLOY_APP_SUBDIR")"
  DEPLOY_DOMAIN="$(ui_ask "Web domain" "${DEPLOY_DOMAIN}")"
  DEPLOY_API_DOMAIN="$(ui_ask "API domain" "${DEPLOY_API_DOMAIN}")"
  DEPLOY_APP_PORT="$(ui_ask "Web host port (localhost bind)" "$DEPLOY_APP_PORT")"
  DEPLOY_API_PORT="$(ui_ask "API host port (localhost bind)" "$DEPLOY_API_PORT")"
  DEPLOY_COMPOSE_PROJECT="$(ui_ask "Docker Compose project name" "$DEPLOY_COMPOSE_PROJECT")"
  DEPLOY_NGINX_SITE="$(ui_ask "Nginx site name (sites-available/…)" "$DEPLOY_NGINX_SITE")"
  DEPLOY_GIT_URL="$(ui_ask "Git clone URL" "$DEPLOY_GIT_URL")"
  DEPLOY_BRANCH="$(ui_ask "Git branch" "$DEPLOY_BRANCH")"
  DEPLOY_NEIGHBOR_URL="$(ui_ask "Neighbor (landing) public URL" "${DEPLOY_NEIGHBOR_URL}")"
  DEPLOY_NEIGHBOR_INTERNAL="$(ui_ask "Neighbor internal URL" "${DEPLOY_NEIGHBOR_INTERNAL}")"

  if [[ -n "$DEPLOY_DOMAIN" ]]; then
    DEPLOY_PUBLIC_URL="https://${DEPLOY_DOMAIN}"
  else
    DEPLOY_PUBLIC_URL="http://${DEPLOY_HOST}"
  fi
  DEPLOY_PUBLIC_URL="$(ui_ask "Public web URL for reachability" "$DEPLOY_PUBLIC_URL")"
  if [[ -n "$DEPLOY_API_DOMAIN" ]]; then
    DEPLOY_API_PUBLIC_URL="https://${DEPLOY_API_DOMAIN}"
  else
    DEPLOY_API_PUBLIC_URL="http://127.0.0.1:${DEPLOY_API_PORT}"
  fi
  DEPLOY_API_PUBLIC_URL="$(ui_ask "Public API URL for reachability" "$DEPLOY_API_PUBLIC_URL")"

  config_assert_isolation || return 1

  if ui_confirm "Save this config to deploy.config?" Y; then
    config_save
  fi
}
