#!/usr/bin/env bash
# Local builds for Haus of Wellness: Go binaries + Next.js + Docker images.
# Server never compiles — it only docker-loads prebuilt images and runs compose up --no-build.
# Builds must run under WSL/Linux (Git Bash lacks rsync and breaks Go path handling).

_build_is_wsl_or_linux() {
  if grep -qi microsoft /proc/version 2>/dev/null; then
    return 0
  fi
  case "$(uname -s 2>/dev/null)" in
    Linux) return 0 ;;
    *) return 1 ;;
  esac
}

_build_is_git_bash() {
  [[ -n "${MSYSTEM:-}" ]] || [[ "$(uname -s 2>/dev/null)" == MINGW* ]] || [[ "$(uname -s 2>/dev/null)" == MSYS* ]]
}

# Safe .env loader — does not `source` (avoids "Haus of Wellness" → command not found).
_build_load_env_file() {
  local f="$1"
  [[ -f "$f" ]] || return 1
  log_info "Loading env from ${f}"
  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    key="${BASH_REMATCH[1]}"
    val="${BASH_REMATCH[2]}"
    # Strip surrounding quotes
    if [[ "$val" =~ ^\"(.*)\"$ ]]; then val="${BASH_REMATCH[1]}"; fi
    if [[ "$val" =~ ^\'(.*)\'$ ]]; then val="${BASH_REMATCH[1]}"; fi
    export "${key}=${val}"
    log_info "  env ${key}=$([[ "$key" == *SECRET* || "$key" == *PASSWORD* ]] && echo '***' || echo "$val")"
  done < "$f"
}

_build_require_linux() {
  if _build_is_wsl_or_linux; then
    log_info "Build host OK (WSL/Linux): $(uname -a | cut -d' ' -f1-3)"
    return 0
  fi

  log_err "Builds must run under WSL (or Linux), not Git Bash / CMD."
  log_err "Git Bash breaks Go paths and usually has no rsync."
  echo ""
  echo "  Open Ubuntu/WSL and run:"
  echo "    cd /mnt/c/dev/barber-house-charm2"
  echo "    ./deploy.sh"
  echo ""

  if _build_is_git_bash && command -v wsl.exe >/dev/null 2>&1; then
    if ui_confirm "Re-launch this deploy under WSL now?" Y; then
      local win_root
      win_root="$(cygpath -w "${DEPLOY_ROOT}" 2>/dev/null || echo "C:\\dev\\barber-house-charm2")"
      log_info "Handing off to WSL…"
      # Use //wsl$ style via wsl path
      exec wsl.exe -e bash -lc "cd /mnt/c/dev/barber-house-charm2 && exec ./deploy.sh"
    fi
  fi
  return 1
}

_build_resolve_docker() {
  if [[ -n "${DOCKER_BIN:-}" && -x "${DOCKER_BIN}" ]]; then
    return 0
  fi
  local candidates=(
    "docker"
    "docker.exe"
    "/mnt/c/Program Files/Docker/Docker/resources/bin/docker.exe"
    "/mnt/c/Program Files/Docker/Docker/resources/bin/docker"
  )
  local c
  for c in "${candidates[@]}"; do
    if [[ "$c" == */* ]]; then
      if [[ -x "$c" ]]; then
        DOCKER_BIN="$c"
        return 0
      fi
    elif command -v "$c" >/dev/null 2>&1; then
      DOCKER_BIN="$(command -v "$c")"
      return 0
    fi
  done
  return 1
}

_build_ensure_docker() {
  if ! _build_resolve_docker; then
    log_err "Docker CLI not found — install Docker Desktop / enable WSL integration"
    return 1
  fi
  export DOCKER_BIN
  log_info "Docker CLI: ${DOCKER_BIN}"
  if "$DOCKER_BIN" info >/dev/null 2>&1; then
    log_info "Docker engine reachable"
    return 0
  fi
  log_warn "Docker engine not reachable — trying to start Docker Desktop…"
  local desktop="/mnt/c/Program Files/Docker/Docker/Docker Desktop.exe"
  if [[ -f "$desktop" ]]; then
    cmd.exe /c start "" "C:\\Program Files\\Docker\\Docker\\Docker Desktop.exe" >/dev/null 2>&1 || true
  fi
  local i
  for i in $(seq 1 60); do
    if "$DOCKER_BIN" info >/dev/null 2>&1; then
      log_ok "Docker engine ready after ~$((i * 5))s"
      return 0
    fi
    log_info "… waiting for Docker ($i/60)"
    sleep 5
  done
  log_err "Docker engine did not start"
  return 1
}

_build_run() {
  # Log + run a long command with full stdout/stderr visible
  local label="$1"
  shift
  log_info "▶ ${label}"
  log_info "  \$ $*"
  local rc=0
  "$@" || rc=$?
  if [[ $rc -ne 0 ]]; then
    log_err "✖ ${label} failed (exit ${rc})"
    return "$rc"
  fi
  log_ok "✔ ${label}"
  return 0
}

_build_api_binaries() {
  log_info "═══ Go API cross-compile (linux/amd64) ═══"
  if ! command -v go >/dev/null 2>&1; then
    log_err "go not found in PATH"
    return 1
  fi
  log_info "go version: $(go version)"
  local out="${DEPLOY_ROOT}/apps/api/prebuilt/linux-amd64"
  mkdir -p "$out"
  (
    cd "${DEPLOY_ROOT}/apps/api"
    export GOOS=linux GOARCH=amd64 CGO_ENABLED=0
    if [[ -d vendor ]]; then
      export GOFLAGS=-mod=vendor
      log_info "Using vendored modules (GOFLAGS=-mod=vendor)"
    fi
    log_info "Building ./cmd/api → ${out}/api"
    go build -o "$out/api" ./cmd/api
    log_info "Building ./cmd/worker → ${out}/worker"
    go build -o "$out/worker" ./cmd/worker
    log_info "Building ./cmd/migrate → ${out}/migrate"
    go build -o "$out/migrate" ./cmd/migrate
    log_info "Building ./cmd/seed → ${out}/seed"
    go build -o "$out/seed" ./cmd/seed
    ls -lh "$out"
  ) || return 1
  log_info "Packing prebuilt-api.tar.gz…"
  tar -czf "${DEPLOY_ROOT}/apps/api/prebuilt-api.tar.gz" -C "${DEPLOY_ROOT}/apps/api/prebuilt" linux-amd64
  change_record "[built]     apps/api/prebuilt-api.tar.gz (api+worker+migrate+seed)"
  log_ok "API tarball ready ($(du -h "${DEPLOY_ROOT}/apps/api/prebuilt-api.tar.gz" | awk '{print $1}'))"
}

_build_web_next() {
  log_info "═══ Next.js production standalone build ═══"
  local build_root="${BUILD_ROOT:-${HOME}/haus-web-build}"

  if [[ -f "${DEPLOY_ROOT}/.env" ]]; then
    _build_load_env_file "${DEPLOY_ROOT}/.env" || true
  elif [[ -f "${DEPLOY_ROOT}/infra/docker/.env" ]]; then
    _build_load_env_file "${DEPLOY_ROOT}/infra/docker/.env" || true
  fi
  export NEXT_PUBLIC_API_URL="${NEXT_PUBLIC_API_URL:-https://api.wellness.hauseoftech.com}"
  export API_URL="${API_URL:-http://api:8080}"
  log_info "NEXT_PUBLIC_API_URL=${NEXT_PUBLIC_API_URL}"
  log_info "API_URL=${API_URL}"

  export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
  # shellcheck disable=SC1091
  if [[ -s "${NVM_DIR}/nvm.sh" ]]; then
    log_info "Loading nvm…"
    . "${NVM_DIR}/nvm.sh"
    nvm use 22 || nvm install 22
  fi
  log_info "node=$(command -v node && node -v) npm=$(command -v npm && npm -v || true)"

  if ! command -v pnpm >/dev/null 2>&1; then
    log_info "Installing pnpm@9 globally…"
    _build_run "npm i -g pnpm@9" npm i -g pnpm@9
  fi
  log_info "pnpm=$(pnpm -v)"

  if ! command -v rsync >/dev/null 2>&1; then
    log_err "rsync required for web build — install in WSL: sudo apt install rsync"
    return 1
  fi

  mkdir -p "$build_root"
  log_info "Syncing sources → ${build_root}"
  _build_run "rsync workspace" rsync -a --delete --info=stats2 \
    --exclude node_modules --exclude .next --exclude 'apps/web/.next' \
    --exclude vendor --exclude .git --exclude '**/node_modules' \
    --exclude docs/node_modules --exclude docs/dist \
    --exclude deploy/artifacts \
    "${DEPLOY_ROOT}/" "${build_root}/"

  pushd "$build_root" >/dev/null
  log_info "Working directory: $(pwd)"
  _build_run "pnpm install" bash -c 'pnpm install --frozen-lockfile || pnpm install'
  log_info "Building contracts package…"
  pnpm --filter @haus/contracts build || log_warn "contracts build soft-failed — continuing"
  log_info "Building @haus/web (Next.js) — this often takes 3–10 minutes…"
  if ! pnpm --filter @haus/web build; then
    popd >/dev/null
    log_err "Next.js build failed — see logs above"
    return 1
  fi
  popd >/dev/null

  local next_dir="${build_root}/apps/web/.next"
  log_info "Checking standalone output under ${next_dir}"
  if [[ ! -d "${next_dir}/standalone" || ! -d "${next_dir}/static" ]]; then
    log_err "Missing .next/standalone or .next/static under ${next_dir}"
    ls -la "${next_dir}" 2>/dev/null || true
    return 1
  fi
  log_info "standalone + static present"

  log_info "Packing prebuilt-next.tar.gz…"
  tar -czf "${DEPLOY_ROOT}/apps/web/prebuilt-next.tar.gz" -C "$next_dir" standalone static
  change_record "[built]     apps/web/prebuilt-next.tar.gz (Next standalone)"
  log_ok "Web tarball ready ($(du -h "${DEPLOY_ROOT}/apps/web/prebuilt-next.tar.gz" | awk '{print $1}'))"
}

_build_docker_images() {
  log_info "═══ Docker image build (local) ═══"
  _build_ensure_docker || return 1

  local compose_dir="${DEPLOY_ROOT}/infra/docker"
  pushd "$compose_dir" >/dev/null
  log_info "compose dir: $(pwd)"
  log_info "Building images haus-wellness-api:deploy + haus-wellness-web:deploy…"
  if ! "$DOCKER_BIN" compose -f compose.yml build --progress=plain api web; then
    popd >/dev/null
    return 1
  fi
  popd >/dev/null

  mkdir -p "${DEPLOY_ARTIFACTS_DIR}"
  local api_tar="${DEPLOY_ARTIFACTS_DIR}/haus-wellness-api.tar"
  local web_tar="${DEPLOY_ARTIFACTS_DIR}/haus-wellness-web.tar"
  log_info "Saving images → deploy/artifacts/…"
  _build_run "docker save api" "$DOCKER_BIN" save -o "$api_tar" "${DEPLOY_IMAGE_API}"
  _build_run "docker save web" "$DOCKER_BIN" save -o "$web_tar" "${DEPLOY_IMAGE_WEB}"
  change_record "[built]     Docker images ${DEPLOY_IMAGE_API} + ${DEPLOY_IMAGE_WEB} (saved)"
  log_ok "Image artifacts: $(du -h "$api_tar" "$web_tar" | tr '\n' ' ')"
}

_build_prune_local() {
  _build_ensure_docker || return 0
  log_info "═══ Local Docker prune ═══"
  "$DOCKER_BIN" image prune -f || true
  "$DOCKER_BIN" builder prune -f --filter "until=12h" || true
  change_record "[pruned]    local docker image/builder cache"
  log_ok "Local Docker prune done"
}

build_local() {
  log_step_start "build" "Local Go + Next + Docker images"

  _build_require_linux || {
    log_step_fail "build" "Local build" "need WSL/Linux"
    return 1
  }

  env_sync_local_compose_dotenv || {
    log_step_fail "build" "Local build" "missing .env — cp .env.example .env"
    return 1
  }

  echo ""
  echo "  What to build?"
  echo "    a) Full (API binaries + Next + Docker images)   [default]"
  echo "    b) API + images only"
  echo "    c) Web + images only"
  echo "    d) Docker images only (reuse existing prebuilt-*.tar.gz)"
  local choice
  choice="$(ui_ask "Choice" "a")"

  local do_api=0 do_web=0 do_images=1
  case "$choice" in
    a|A|"") do_api=1; do_web=1 ;;
    b|B) do_api=1 ;;
    c|C) do_web=1 ;;
    d|D) ;;
    *) log_step_fail "build" "Local build" "invalid choice"; return 1 ;;
  esac

  log_info "Plan: api=${do_api} web=${do_web} images=${do_images}"

  if [[ $do_api -eq 1 ]]; then
    _build_api_binaries || { log_step_fail "build" "Go API build" "failed"; return 1; }
  elif [[ ! -f "${DEPLOY_ROOT}/apps/api/prebuilt-api.tar.gz" ]]; then
    log_step_fail "build" "Local build" "missing apps/api/prebuilt-api.tar.gz"
    return 1
  fi

  if [[ $do_web -eq 1 ]]; then
    _build_web_next || { log_step_fail "build" "Next.js build" "failed"; return 1; }
  elif [[ ! -f "${DEPLOY_ROOT}/apps/web/prebuilt-next.tar.gz" ]]; then
    log_step_fail "build" "Local build" "missing apps/web/prebuilt-next.tar.gz"
    return 1
  fi

  if [[ $do_images -eq 1 ]]; then
    _build_docker_images || { log_step_fail "build" "Docker image build" "failed"; return 1; }
    _build_prune_local
  fi

  log_step_ok "build" "Local Go + Next + Docker images" "artifacts ready"
}
