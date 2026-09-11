#!/usr/bin/env bash
# Local git status / commit / push for deploy-related artifacts only.
# Never stages private keys or .env files.
# Push failure is soft — image deploy uses SCP and does not require GitHub.

_git_ssh_setup() {
  # Prefer a key that actually authenticates to GitHub (Windows key often works; WSL copy can be mismatched).
  local candidates=(
    "${HOME}/.ssh/deploy-wellness-key"
    "${HOME}/.ssh/id_ed25519_do"
    "/mnt/c/Users/arnol/.ssh/id_ed25519"
    "/c/Users/arnol/.ssh/id_ed25519"
    "${HOME}/.ssh/id_ed25519"
  )
  local k safe
  for k in "${candidates[@]}"; do
    [[ -f "$k" ]] || continue
    safe="${HOME}/.ssh/git-push-key"
    cat "$k" > "${safe}.new" 2>/dev/null || continue
    mv -f "${safe}.new" "$safe"
    chmod 600 "$safe" 2>/dev/null || true
    if ssh -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=8 \
        -i "$safe" -p 443 git@ssh.github.com 2>&1 | grep -qi "successfully authenticated"; then
      export GIT_SSH_COMMAND="ssh -i ${safe} -o IdentitiesOnly=yes"
      log_info "Git push will use SSH key: ${safe}"
      return 0
    fi
    # Also try standard github.com:22
    if ssh -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=8 \
        -i "$safe" -T git@github.com 2>&1 | grep -qi "successfully authenticated"; then
      export GIT_SSH_COMMAND="ssh -i ${safe} -o IdentitiesOnly=yes"
      log_info "Git push will use SSH key: ${safe}"
      return 0
    fi
  done
  log_warn "No working GitHub SSH key found — push may fail (deploy can still SCP images)"
  return 0
}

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
    infra/docker
    deploy
    deploy.sh
    DEPLOY.md
    .env.example
    apps/web/scripts/e2e-stack.mjs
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
    '**/.env' 'infra/docker/.env' .env \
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
  _git_ssh_setup || true
  log_info "Pushing branch ${branch}…"

  if ! retry 3 3 "git push" -- git push -u origin "$branch"; then
    log_warn "git push failed — continuing without GitHub (images still deploy via SCP)"
    if ui_confirm "Continue deploy without push? (recommended — server gets images via SCP)" Y; then
      change_record "[skipped]   git push failed; continuing with SCP deploy"
      popd >/dev/null
      log_step_ok "git" "Commit & push" "commit ok; push skipped"
      return 0
    fi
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
