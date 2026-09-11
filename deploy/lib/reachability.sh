#!/usr/bin/env bash
# Public + internal reachability checks with retry/backoff.
# Always verifies the co-hosted Haus of Tech landing page after Wellness deploy.
# NEVER triggers automatic DB/image rollback on failure.

reachability_check() {
  log_step_start "reach" "Reachability check (${DEPLOY_SITE_NAME})"

  local url="${DEPLOY_PUBLIC_URL}"
  local api_url="${DEPLOY_API_PUBLIC_URL:-}"
  local app_port="${DEPLOY_APP_PORT}"
  local api_port="${DEPLOY_API_PORT}"
  local ok_public=0
  local ok_internal=0
  local ok_api=0
  local ok_neighbor=1

  log_info "Internal web: curl http://127.0.0.1:${app_port}/login"
  set +e
  local internal_out
  internal_out="$(ssh_cmd "curl -sS -o /dev/null -w '%{http_code}' --max-time 8 http://127.0.0.1:${app_port}/login" 2>/dev/null)"
  local irc=$?
  set -e
  if [[ $irc -eq 0 && "$internal_out" =~ ^[23] ]]; then
    log_ok "Web container responds on :${app_port} (HTTP ${internal_out})"
    ok_internal=1
  else
    log_err "Web NOT responding on localhost:${app_port} (code=${internal_out:-none})"
  fi

  log_info "Internal API: curl http://127.0.0.1:${api_port}/health"
  set +e
  local api_out
  api_out="$(ssh_cmd "curl -sS -o /dev/null -w '%{http_code}' --max-time 8 http://127.0.0.1:${api_port}/health" 2>/dev/null)"
  local arc=$?
  set -e
  if [[ $arc -eq 0 && "$api_out" =~ ^[23] ]]; then
    log_ok "API responds on :${api_port} (HTTP ${api_out})"
    ok_api=1
  else
    log_err "API NOT responding on localhost:${api_port} (code=${api_out:-none})"
  fi

  log_info "Public web check: ${url}"
  local attempt=1
  local max=4
  local delay=3
  set +e
  while (( attempt <= max )); do
    local code
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 -L "$url" 2>/dev/null)"
    local crc=$?
    if [[ $crc -eq 0 && "$code" =~ ^[23] ]]; then
      log_ok "Public web URL healthy (HTTP ${code})"
      ok_public=1
      break
    fi
    log_warn "Public web attempt ${attempt}/${max}: code=${code:-err} — retry in ${delay}s"
    sleep "$delay"
    delay=$(( delay + 2 ))
    attempt=$(( attempt + 1 ))
  done
  set -e

  if [[ -n "$api_url" ]]; then
    log_info "Public API check: ${api_url}/health"
    set +e
    local acode
    acode="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 -L "${api_url}/health" 2>/dev/null)"
    set -e
    if [[ "$acode" =~ ^[23] ]]; then
      log_ok "Public API healthy (HTTP ${acode})"
    else
      log_warn "Public API check code=${acode:-err} (DNS/SSL pending is OK)"
    fi
  fi

  # Neighbor: always check landing when configured (standing post-deploy check)
  if [[ -n "${DEPLOY_NEIGHBOR_INTERNAL:-}" ]]; then
    log_info "Neighbor internal: ${DEPLOY_NEIGHBOR_INTERNAL}"
    set +e
    local nint
    nint="$(ssh_cmd "curl -sS -o /dev/null -w '%{http_code}' --max-time 8 '${DEPLOY_NEIGHBOR_INTERNAL}'" 2>/dev/null)"
    set -e
    if [[ "$nint" =~ ^[23] ]]; then
      log_ok "Landing still up internally (HTTP ${nint})"
      change_record "(verified)  neighbor internal ${DEPLOY_NEIGHBOR_INTERNAL} still up"
    else
      log_err "Landing INTERNAL check FAILED (code=${nint:-err}) — Wellness deploy may have disrupted it"
      ok_neighbor=0
    fi
  fi

  if [[ -n "${DEPLOY_NEIGHBOR_URL:-}" ]]; then
    log_info "Neighbor public: ${DEPLOY_NEIGHBOR_URL}"
    set +e
    local ncode
    ncode="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 -L "$DEPLOY_NEIGHBOR_URL" 2>/dev/null)"
    local nrc=$?
    set -e
    if [[ $nrc -eq 0 && "$ncode" =~ ^[23] ]]; then
      log_ok "Neighbor public still healthy (HTTP ${ncode})"
      change_record "(verified)  neighbor ${DEPLOY_NEIGHBOR_URL} still up"
    else
      # Public failure alone is soft if DNS for landing is fine but SSL pending —
      # only fail hard when internal also failed, or when public was expected.
      log_warn "Neighbor public check code=${ncode:-err} (non-fatal if internal OK)"
    fi
  fi

  if [[ $ok_neighbor -eq 0 ]]; then
    log_step_fail "reach" "Reachability" "landing neighbor DOWN — investigate before more deploys"
    ui_warn "No automatic rollback was performed (DB-affecting rollback is manual only)."
    return 1
  fi

  if [[ $ok_internal -eq 1 && $ok_api -eq 1 && $ok_public -eq 1 ]]; then
    log_step_ok "reach" "Reachability check" "web+api+public OK"
    return 0
  elif [[ $ok_internal -eq 1 && $ok_api -eq 1 && $ok_public -eq 0 ]]; then
    log_warn "Containers OK on localhost; public URL failed (DNS/SSL not ready yet is OK)"
    log_step_ok "reach" "Reachability check" "internal OK; public pending DNS/SSL"
    return 0
  elif [[ $ok_internal -eq 1 || $ok_api -eq 1 ]]; then
    log_step_ok "reach" "Reachability check" "partial OK"
    return 0
  else
    log_step_fail "reach" "Reachability" "web and API internal checks failed"
    ui_warn "No automatic rollback was performed (DB-affecting rollback is manual only)."
    return 1
  fi
}
