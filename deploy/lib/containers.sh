#!/usr/bin/env bash
# Docker Compose bring-up on the server.
# Images are built locally, transferred, and docker-loaded — never compose --build.
# Before each load we snapshot :deploy → :previous for rollback.

_containers_compose() {
  deploy_compose_cmd
}

_containers_image_repo() {
  # haus-wellness-api:deploy → haus-wellness-api
  local img="${1:-}"
  echo "${img%%:*}"
}

# Snapshot currently running :deploy tags to :previous (+ dated tag) before overwrite.
_containers_snapshot_previous() {
  local stamp
  stamp="$(date -u '+%Y%m%d-%H%M%S')"
  log_info "Snapshotting current server images → :previous (and :pre-${stamp})…"
  ssh_cmd "
    set -e
    snap() {
      local deploy=\"\$1\"
      local repo=\"\${deploy%%:*}\"
      if docker image inspect \"\$deploy\" >/dev/null 2>&1; then
        docker tag \"\$deploy\" \"\${repo}:previous\"
        docker tag \"\$deploy\" \"\${repo}:pre-${stamp}\"
        echo \"snap \$deploy → :previous + :pre-${stamp}\"
      else
        echo \"no existing \$deploy to snapshot\"
      fi
    }
    snap '${DEPLOY_IMAGE_API}'
    snap '${DEPLOY_IMAGE_WEB}'
  " || true
  change_record "[snapshotted] server :deploy → :previous (+ :pre-${stamp})"
}

_containers_transfer_images() {
  log_info "Transferring prebuilt images to server…"
  local api_tar="${DEPLOY_ARTIFACTS_DIR}/haus-wellness-api.tar"
  local web_tar="${DEPLOY_ARTIFACTS_DIR}/haus-wellness-web.tar"
  if [[ ! -f "$api_tar" || ! -f "$web_tar" ]]; then
    log_err "Missing image artifacts under ${DEPLOY_ARTIFACTS_DIR}"
    log_err "Run a local build (menu 1/2) first so docker save produces the tars."
    return 1
  fi

  local remote_art="${DEPLOY_REMOTE_DIR}/deploy-artifacts"
  ssh_cmd "mkdir -p '${remote_art}'"
  scp -o IdentitiesOnly=yes -o ConnectTimeout=15 -i "$DEPLOY_SSH_KEY" \
    "$api_tar" "$web_tar" \
    "${DEPLOY_USER}@${DEPLOY_HOST}:${remote_art}/" || return 1

  log_info "docker load on server…"
  ssh_cmd "
    docker load -i '${remote_art}/haus-wellness-api.tar'
    docker load -i '${remote_art}/haus-wellness-web.tar'
    docker image ls | grep haus-wellness || true
  " || return 1
  change_record "[loaded]    ${DEPLOY_IMAGE_API} + ${DEPLOY_IMAGE_WEB} on server"
}

_containers_ensure_env() {
  local remote_env="$(deploy_remote_compose_dir)/.env"
  if ! ssh_cmd "test -f '${remote_env}'"; then
    log_err "No .env at ${remote_env} — use the .env step to copy root .env or edit on server"
    return 1
  fi
  env_sync_local_compose_dotenv || true
}

_containers_migrate() {
  log_info "Starting dependencies + running migrations…"
  if ! ssh_cmd "$(_containers_compose) up -d --no-build postgres redis minio"; then
    return 1
  fi
  if ! ssh_cmd "$(_containers_compose) run --rm --no-deps migrate"; then
    log_err "migrate failed — DB may be partially migrated; do NOT auto-rollback without care"
    return 1
  fi
  change_record "[migrated]  golang-migrate up (haus-wellness)"
}

_containers_seed_optional() {
  echo ""
  ui_warn "Seed is blocked when APP_ENV=production inside the binary."
  ui_warn "Demo seed mutates the DB. Prefer first-time / staging only."
  if ! ui_confirm "Run demo seed now (forces APP_ENV=local for the one-shot)?" N; then
    log_step_skip "seed" "Demo seed" "skipped"
    return 0
  fi
  if ! ui_confirm "Confirm: seed demo orgs/users onto this server DB?" N; then
    log_step_skip "seed" "Demo seed" "declined"
    return 0
  fi
  if ssh_cmd "$(_containers_compose) run --rm -e APP_ENV=local --no-deps api /app/seed"; then
    change_record "[seeded]    demo data (APP_ENV=local override)"
    log_ok "Seed completed"
  else
    log_err "Seed failed (non-fatal for container bring-up)"
    return 1
  fi
}

_containers_sync_compose_files() {
  log_info "Syncing compose + migrations to server via rsync (does not need git push)…"
  if ! command -v rsync >/dev/null 2>&1; then
    log_warn "rsync missing — falling back to scp of compose files"
    scp -o IdentitiesOnly=yes -i "$DEPLOY_SSH_KEY" \
      "${DEPLOY_ROOT}/infra/docker/compose.yml" \
      "${DEPLOY_ROOT}/infra/docker/compose.prod.yml" \
      "${DEPLOY_ROOT}/infra/docker/compose.shared.yml" \
      "${DEPLOY_ROOT}/infra/docker/Caddyfile" \
      "${DEPLOY_ROOT}/infra/docker/docker-entrypoint-web.sh" \
      "${DEPLOY_USER}@${DEPLOY_HOST}:$(deploy_remote_compose_dir)/" || return 1
    return 0
  fi
  ssh_cmd "mkdir -p '$(deploy_remote_compose_dir)' '${DEPLOY_REMOTE_DIR}/infra/migrations'"
  rsync -az -e "ssh -o IdentitiesOnly=yes -i ${DEPLOY_SSH_KEY}" \
    "${DEPLOY_ROOT}/infra/docker/compose.yml" \
    "${DEPLOY_ROOT}/infra/docker/compose.prod.yml" \
    "${DEPLOY_ROOT}/infra/docker/compose.shared.yml" \
    "${DEPLOY_ROOT}/infra/docker/Caddyfile" \
    "${DEPLOY_ROOT}/infra/docker/docker-entrypoint-web.sh" \
    "${DEPLOY_USER}@${DEPLOY_HOST}:$(deploy_remote_compose_dir)/" || return 1
  rsync -az -e "ssh -o IdentitiesOnly=yes -i ${DEPLOY_SSH_KEY}" \
    "${DEPLOY_ROOT}/infra/migrations/" \
    "${DEPLOY_USER}@${DEPLOY_HOST}:${DEPLOY_REMOTE_DIR}/infra/migrations/" || return 1
  change_record "[synced]    compose + migrations → server via rsync"
  log_ok "Compose files synced"
}

# Keep :deploy + :previous (+ a few :pre-*); prune everything else.
_containers_prune_server() {
  log_step_start "prune" "Server Docker prune"
  log_info "Pruning unused Docker data on server (keeping :deploy and :previous)…"
  ssh_cmd "
    set +e
    echo '=== before prune ==='
    docker system df || true
    echo '=== image prune ==='
    docker image prune -af --filter 'until=24h'
    echo '=== container prune ==='
    docker container prune -f
    echo '=== builder prune ==='
    docker builder prune -af --filter 'until=24h' 2>/dev/null || docker builder prune -f
    echo '=== volume prune (anonymous only) ==='
    docker volume prune -f
    # Drop old dated pre-* tags beyond the newest 3 per repo
    for repo in haus-wellness-api haus-wellness-web; do
      docker images --format '{{.Repository}}:{{.Tag}}' \"\$repo\" \
        | awk -F: '\$2 ~ /^pre-/ { print \$0 }' \
        | sort -r \
        | tail -n +4 \
        | while read -r ref; do
            echo \"removing old tag \$ref\"
            docker rmi \"\$ref\" 2>/dev/null || true
          done
    done
    echo '=== after prune ==='
    docker system df || true
    docker images | grep -E 'haus-wellness|REPOSITORY' || true
    set -e
  " || true
  change_record "[pruned]    server docker (kept :deploy + :previous)"
  log_step_ok "prune" "Server Docker prune"
}

# Restore :previous → :deploy and recreate app containers. DB is NOT reverted.
containers_rollback_to_previous() {
  log_step_start "rollback" "Rollback to :previous images"

  ui_warn "This retags haus-wellness-*:previous → :deploy and recreates api/worker/web."
  ui_warn "Database migrations are NOT rolled back — only use if schema is still compatible."

  if ! ssh_cmd "docker image inspect '$(_containers_image_repo "${DEPLOY_IMAGE_API}"):previous' >/dev/null 2>&1"; then
    log_step_fail "rollback" "Rollback to :previous" "no :previous API image on server"
    return 1
  fi
  if ! ssh_cmd "docker image inspect '$(_containers_image_repo "${DEPLOY_IMAGE_WEB}"):previous' >/dev/null 2>&1"; then
    log_warn "No :previous web image — will only rollback API if you continue"
  fi

  if ! ui_confirm "Roll back app containers to :previous now?" Y; then
    log_step_skip "rollback" "Rollback to :previous" "declined"
    return 1
  fi

  local api_repo web_repo
  api_repo="$(_containers_image_repo "${DEPLOY_IMAGE_API}")"
  web_repo="$(_containers_image_repo "${DEPLOY_IMAGE_WEB}")"

  if ! ssh_cmd "
    set -e
    docker tag '${api_repo}:previous' '${DEPLOY_IMAGE_API}'
    if docker image inspect '${web_repo}:previous' >/dev/null 2>&1; then
      docker tag '${web_repo}:previous' '${DEPLOY_IMAGE_WEB}'
    fi
    $(_containers_compose) up -d --no-build --force-recreate api worker web
    sleep 5
    $(_containers_compose) ps
  "; then
    log_step_fail "rollback" "Rollback to :previous" "failed"
    return 1
  fi

  change_record "[rollback]  restored :previous → :deploy (DB unchanged)"
  log_step_ok "rollback" "Rollback to :previous"
}

# Offer rollback after a failed bring-up / health check.
containers_offer_rollback_on_failure() {
  local reason="${1:-deploy failed}"
  echo ""
  ui_warn "Deploy problem: ${reason}"
  if ssh_cmd "docker image inspect '$(_containers_image_repo "${DEPLOY_IMAGE_API}"):previous' >/dev/null 2>&1"; then
    if ui_confirm "Roll back to previous images (:previous) now?" Y; then
      containers_rollback_to_previous || true
      return 0
    fi
  else
    log_warn "No :previous snapshot on server — cannot auto-rollback (first deploy?)"
  fi
  return 1
}

containers_up() {
  log_step_start "docker" "Load images → migrate → up -d --no-build"

  _containers_ensure_env || {
    log_step_fail "docker" "compose up" ".env missing"
    return 1
  }

  _containers_sync_compose_files || {
    log_step_fail "docker" "compose sync" "rsync/scp failed"
    return 1
  }

  # Always snapshot before we overwrite :deploy
  _containers_snapshot_previous

  _containers_transfer_images || {
    log_step_fail "docker" "image transfer/load" "failed"
    containers_offer_rollback_on_failure "image transfer/load failed"
    return 1
  }

  if ! ssh_cmd "docker image inspect '${DEPLOY_IMAGE_API}' >/dev/null && docker image inspect '${DEPLOY_IMAGE_WEB}' >/dev/null"; then
    log_step_fail "docker" "compose up" "images not present after load"
    containers_offer_rollback_on_failure "images missing after load"
    return 1
  fi

  if ! _containers_migrate; then
    log_step_fail "docker" "migrate" "failed — DB may have moved forward"
    ui_warn "Image rollback will NOT undo migrations. Proceed only if you understand the risk."
    containers_offer_rollback_on_failure "migrate failed"
    return 1
  fi

  set +e
  _containers_seed_optional
  set -e

  log_info "Bringing up app stack (no --build, no Caddy)…"
  if ! retry 2 5 "docker compose up" -- ssh_cmd \
    "$(_containers_compose) up -d --no-build --force-recreate api worker web"; then
    log_step_fail "docker" "docker compose up" "failed"
    containers_offer_rollback_on_failure "compose up failed"
    return 1
  fi

  # Quick internal health; offer rollback if apps are dead
  sleep 6
  local web_code api_code
  web_code="$(ssh_cmd "curl -sS -o /dev/null -w '%{http_code}' --max-time 8 http://127.0.0.1:${DEPLOY_APP_PORT}/login" 2>/dev/null || echo 000)"
  api_code="$(ssh_cmd "curl -sS -o /dev/null -w '%{http_code}' --max-time 8 http://127.0.0.1:${DEPLOY_API_PORT}/health" 2>/dev/null || echo 000)"
  if ! [[ "$web_code" =~ ^[23] ]] || ! [[ "$api_code" =~ ^[23] ]]; then
    log_err "Post-up health failed (web=${web_code} api=${api_code})"
    containers_offer_rollback_on_failure "post-up health web=${web_code} api=${api_code}"
    log_step_fail "docker" "compose up" "unhealthy after start"
    return 1
  fi

  _containers_prune_server

  change_record "[restarted] ${DEPLOY_COMPOSE_PROJECT} via compose up -d --no-build"
  ssh_cmd "$(_containers_compose) ps" || true
  log_step_ok "docker" "Load images → migrate → up -d --no-build" "web=${web_code} api=${api_code}"
}

containers_restart() {
  log_step_start "restart" "Restart containers (${DEPLOY_COMPOSE_PROJECT}, no rebuild)"

  if ! ssh_cmd "$(_containers_compose) restart api worker web postgres redis minio"; then
    log_step_fail "restart" "Restart containers" "failed"
    return 1
  fi
  change_record "[restarted] ${DEPLOY_COMPOSE_PROJECT} (compose restart)"
  ssh_cmd "$(_containers_compose) ps" || true
  log_step_ok "restart" "Restart containers"
}

# Menu option 8 — prefer :previous, allow custom tag.
containers_rollback_images() {
  log_step_start "rollback" "Image rollback (DB NOT reverted)"

  echo ""
  echo "  Rollback target:"
  echo "    a) :previous (last deploy snapshot)   [default]"
  echo "    b) Custom tag / image ref"
  echo "    c) List haus-wellness images on server"
  local choice
  choice="$(ui_ask "Choice" "a")"

  case "$choice" in
    c|C)
      ssh_cmd "docker images | grep -E 'haus-wellness|REPOSITORY' || true"
      choice="$(ui_ask "Now choose a/b" "a")"
      ;;
  esac

  case "$choice" in
    a|A|"")
      containers_rollback_to_previous
      return $?
      ;;
    b|B)
      ui_warn "Migrations are NOT rolled back."
      local api_tag web_tag
      api_tag="$(ui_ask "API image (e.g. haus-wellness-api:pre-20260101-120000)" "")"
      web_tag="$(ui_ask "Web image (e.g. haus-wellness-web:pre-…)" "")"
      if [[ -z "$api_tag" ]]; then
        log_step_skip "rollback" "Image rollback" "no API tag"
        return 0
      fi
      if ! ui_confirm "Retag and recreate from those images?" N; then
        log_step_skip "rollback" "Image rollback" "declined"
        return 0
      fi
      ssh_cmd "
        set -e
        docker tag '${api_tag}' '${DEPLOY_IMAGE_API}'
        if [[ -n '${web_tag}' ]]; then
          docker tag '${web_tag}' '${DEPLOY_IMAGE_WEB}'
        fi
        $(_containers_compose) up -d --no-build --force-recreate api worker web
      " || {
        log_step_fail "rollback" "Image rollback" "failed"
        return 1
      }
      change_record "[rollback]  custom ${api_tag} / ${web_tag:-none} (DB unchanged)"
      log_step_ok "rollback" "Image rollback" "${api_tag}"
      ;;
    *)
      log_step_fail "rollback" "Image rollback" "unknown choice"
      return 1
      ;;
  esac
}
