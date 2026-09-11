#!/usr/bin/env bash
# Local git status / commit / push for deploy-related artifacts only.
# Never stages private keys or .env files.

git_local_push() {
  log_step_start "git" "Commit & push to GitHub"

  pushd "$DEPLOY_ROOT" >/dev/null

  echo ""
  git status --short --branch
  echo ""

  if ! ui_confirm "Commit & push deploy-related changes?" Y; then
    popd >/dev/null
    log_step_skip "git" "Commit & push" "declined"
    return 0
  fi

  # Stage known deploy artifacts — never private keys / local env / image tars
  local paths=(
    apps/web/prebuilt-next.tar.gz
    apps/api/prebuilt-api.tar.gz
    infra/docke
    deploy
    deploy.sh
    DEPLOY.md
  )
  local p
  for p in "${paths[@]}"; do
    if [[ -e "$p" ]]; then
      git add -- "$p"
    fi
  done

  # Explicitly unstage secrets if somehow added
  git reset HEAD -- \
    hauseoftech hauseoftech.pub \
    '*.pem' deploy.config deploy.log \
    deploy/artifacts \
    '**/.env' 'infra/docker/.env' \
    2>/dev/null || true

  if git diff --cached --quiet; then
    log_info "Nothing staged to commit"
  else
    local default_msg
    default_msg="deploy(wellness): $(date '+%Y-%m-%d %H:%M:%S')"
    local msg
    msg="$(ui_ask "Commit message" "$default_msg")"

    if ! git commit -m "$msg"; then
      popd >/dev/null
      log_step_fail "git" "Commit & push" "git commit failed"
      return 1
    fi
    change_record "[committed] ${msg}"
    log_ok "Committed locally"
  fi

  local branch
  branch="$(git rev-parse --abbrev-ref HEAD)"
  log_info "Pushing branch ${branch}…"

  if ! retry 3 3 "git push" -- git push -u origin "$branch"; then
    popd >/dev/null
    log_step_fail "git" "Commit & push" "git push failed"
    return 1
  fi

  local sha
  sha="$(git rev-parse --short HEAD)"
  change_record "[pushed]    origin/${branch} @ ${sha}"
  popd >/dev/null
  log_step_ok "git" "Commit & push" "${branch}@${sha}"
}
