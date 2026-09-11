#!/usr/bin/env bash
# Single .env for API + web. Canonical local file: repo-root .env
# Runtime on server: $(deploy_remote_compose_dir)/.env

env_local_root_file() {
  echo "${DEPLOY_ROOT}/.env"
}

env_local_example_file() {
  echo "${DEPLOY_ROOT}/.env.example"
}

env_remote_file() {
  echo "$(deploy_remote_compose_dir)/.env"
}

env_print_checklist() {
  ui_section "One .env for backend + frontend — required keys"
  cat <<'EOF'
  REQUIRED:
    POSTGRES_USER  POSTGRES_PASSWORD  POSTGRES_DB  DATABASE_URL
    JWT_ACCESS_SECRET  JWT_REFRESH_SECRET
    S3_ACCESS_KEY  S3_SECRET_KEY

  Also used by web + API (same file):
    NEXT_PUBLIC_API_URL  API_URL  PUBLIC_WEB_URL  CORS_ORIGINS
    REDIS_URL  APP_ENV  SMTP_*  EMAIL_*  S3_*
EOF
  echo ""
}

# Ensure local compose dir has .env (copy from root if needed) for builds.
env_sync_local_compose_dotenv() {
  local root_env
  root_env="$(env_local_root_file)"
  local compose_env="${DEPLOY_ROOT}/infra/docker/.env"
  local example
  example="$(env_local_example_file)"

  if [[ -f "$root_env" ]]; then
    cp "$root_env" "$compose_env"
    log_info "Synced ${root_env} → infra/docker/.env"
    return 0
  fi
  if [[ -f "$compose_env" ]]; then
    log_info "Using existing infra/docker/.env (no root .env yet)"
    return 0
  fi
  if [[ -f "$example" ]]; then
    cp "$example" "$root_env"
    cp "$example" "$compose_env"
    log_warn "Created .env from .env.example — edit secrets before production"
    change_record "[created]   root .env + infra/docker/.env from .env.example"
    return 0
  fi
  log_err "No .env or .env.example found"
  return 1
}

env_review_pause() {
  log_step_start "env" ".env setup (API + web share one file)"

  env_print_checklist

  local remote_env
  remote_env="$(env_remote_file)"
  local root_env
  root_env="$(env_local_root_file)"
  local example
  example="$(env_local_example_file)"

  # Make sure local compose .env exists for any local build steps later
  env_sync_local_compose_dotenv || true

  if ssh_cmd "test -f '${remote_env}'"; then
    log_info "Server already has ${remote_env}"
    if ssh_cmd "grep -qE 'change-me|dev-access-secret|minio12345' '${remote_env}'"; then
      log_warn "Server .env still looks like a placeholder / local-dev file"
    fi
  else
    log_warn "No .env on server yet at ${remote_env}"
  fi

  echo ""
  echo "  How do you want to set the server .env?"
  echo "    a) Copy repo-root .env from this machine → server   [default if local .env exists]"
  echo "    b) Edit the server .env now (opens nano over SSH)"
  echo "    c) Seed server from .env.example, then edit"
  echo "    d) Keep whatever is already on the server / skip"
  local default="d"
  if [[ -f "$root_env" ]]; then
    default="a"
  elif ! ssh_cmd "test -f '${remote_env}'"; then
    default="c"
  fi
  local choice
  choice="$(ui_ask "Choice" "$default")"

  case "$choice" in
    a|A|"")
      if [[ ! -f "$root_env" ]]; then
        log_err "No local ${root_env} — create it (cp .env.example .env) first"
        log_step_fail "env" ".env setup" "missing local root .env"
        return 1
      fi
      env_sync_local_compose_dotenv || true
      scp -o IdentitiesOnly=yes -o ConnectTimeout=15 -i "$DEPLOY_SSH_KEY" \
        "$root_env" \
        "${DEPLOY_USER}@${DEPLOY_HOST}:${remote_env}" || {
        log_step_fail "env" ".env setup" "scp failed"
        return 1
      }
      change_record "[copied]    root .env → ${remote_env}"
      log_ok "Copied local root .env to server"
      if ui_confirm "Open nano on the server to review/edit after copy?" N; then
        ssh_tty "nano '${remote_env}'" || true
        change_record "[edited]    ${remote_env} via nano"
      fi
      ;;
    b|B)
      if ! ssh_cmd "test -f '${remote_env}'"; then
        if [[ -f "$root_env" ]]; then
          scp -o IdentitiesOnly=yes -i "$DEPLOY_SSH_KEY" "$root_env" \
            "${DEPLOY_USER}@${DEPLOY_HOST}:${remote_env}" || true
        elif [[ -f "$example" ]]; then
          scp -o IdentitiesOnly=yes -i "$DEPLOY_SSH_KEY" "$example" \
            "${DEPLOY_USER}@${DEPLOY_HOST}:${remote_env}" || true
        else
          ssh_cmd "touch '${remote_env}'"
        fi
      fi
      log_info "Opening nano on server — save & exit when done"
      ssh_tty "nano '${remote_env}'" || {
        log_warn "Interactive edit ended non-zero — continuing if file exists"
      }
      change_record "[edited]    ${remote_env} via nano"
      ;;
    c|C)
      if [[ ! -f "$example" ]]; then
        log_step_fail "env" ".env setup" "missing .env.example"
        return 1
      fi
      scp -o IdentitiesOnly=yes -i "$DEPLOY_SSH_KEY" "$example" \
        "${DEPLOY_USER}@${DEPLOY_HOST}:${remote_env}" || {
        log_step_fail "env" ".env setup" "scp example failed"
        return 1
      }
      change_record "[seeded]    ${remote_env} from .env.example"
      log_warn "Example copied — edit production secrets now"
      if ui_confirm "Open nano on the server now?" Y; then
        ssh_tty "nano '${remote_env}'" || true
        change_record "[edited]    ${remote_env} via nano"
      fi
      ;;
    d|D)
      if ! ssh_cmd "test -f '${remote_env}'"; then
        log_step_fail "env" ".env setup" "no server .env and skip chosen"
        return 1
      fi
      change_record "(no changes) kept existing server .env"
      log_ok "Keeping existing server .env"
      ;;
    *)
      log_step_fail "env" ".env setup" "unknown choice"
      return 1
      ;;
  esac

  # Soft validation
  if ssh_cmd "test -f '${remote_env}'"; then
    log_info "Server .env (review — secrets visible):"
    ssh_cmd "echo '-----'; sed 's/^/  /' '${remote_env}'; echo '-----'"
    if ssh_cmd "grep -qE '^(POSTGRES_PASSWORD|JWT_ACCESS_SECRET|JWT_REFRESH_SECRET|S3_SECRET_KEY)=\\s*$' '${remote_env}'"; then
      log_err "One or more required secrets are empty in server .env"
      log_step_fail "env" ".env setup" "empty required keys"
      return 1
    fi
  else
    log_step_fail "env" ".env setup" "server .env still missing"
    return 1
  fi

  ui_press_enter "Press Enter to continue deployment…"
  log_step_ok "env" ".env setup" "ready"
}
