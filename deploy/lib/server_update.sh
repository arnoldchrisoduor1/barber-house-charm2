#!/usr/bin/env bash
# Server-side git pull with dirty-tree / conflict handling.
# Private repos: prompts for a GitHub PAT and clones/pulls over HTTPS with the token.

server_update() {
  log_step_start "pull" "Server git pull"

  local remote_dir="$DEPLOY_REMOTE_DIR"
  local branch="$DEPLOY_BRANCH"
  local clone_url=""

  # Ensure directory exists / is a git repo
  if ! ssh_cmd "test -d '${remote_dir}/.git'"; then
    log_warn "Remote project not cloned yet at ${remote_dir}"
    if ui_confirm "Clone into ${remote_dir} now?" Y; then
      git_prepare_private_remote "first clone" || {
        log_step_fail "pull" "Server git pull" "no GitHub credentials"
        return 1
      }
      clone_url="$(git_authed_https_url)"
      if ! ssh_cmd "mkdir -p '$(dirname "$remote_dir")' && git clone --branch '${branch}' $(printf '%q' "$clone_url") '${remote_dir}'"; then
        # Retry once after forcing a token prompt (public assumption may have been wrong)
        log_warn "Clone failed — repo may be private. Prompting for a GitHub PAT…"
        git_ensure_github_token || {
          log_step_fail "pull" "Server git pull" "clone failed / no token"
          return 1
        }
        clone_url="$(git_authed_https_url)"
        if ! ssh_cmd "mkdir -p '$(dirname "$remote_dir")' && git clone --branch '${branch}' $(printf '%q' "$clone_url") '${remote_dir}'"; then
          log_step_fail "pull" "Server git pull" "clone failed"
          return 1
        fi
      fi
      # Point origin at the clean HTTPS URL (no token stored in remote .git/config)
      ssh_cmd "cd '${remote_dir}' && git remote set-url origin $(printf '%q' "$(git_https_url)")" || true
      change_record "[cloned]    $(git_https_url) → ${remote_dir}"
    else
      log_step_fail "pull" "Server git pull" "remote dir missing"
      return 1
    fi
  fi

  local before after status_out
  before="$(ssh_cmd "cd '${remote_dir}' && git rev-parse --short HEAD")"

  # Detect dirty tree
  status_out="$(ssh_cmd "cd '${remote_dir}' && git status --porcelain")" || true
  if [[ -n "$status_out" ]]; then
    log_warn "Server working tree is dirty:"
    echo "$status_out" | sed 's/^/    /'
    echo ""
    echo "  Options:"
    echo "    a) Abort"
    echo "    r) Reset hard to origin/${branch} (DESTRUCTIVE)"
    echo "    s) Stash, pull, then leave stash"
    local choice
    choice="$(ui_ask "Choose" "a")"
    case "$choice" in
      r|R)
        if ui_confirm "Really reset --hard on the server?" N; then
          git_prepare_private_remote "fetch/reset" || true
          _server_git_fetch_pull reset || {
            log_step_fail "pull" "Server git pull" "reset failed"
            return 1
          }
          change_record "[reset]     server git → origin/${branch}"
        else
          log_step_fail "pull" "Server git pull" "aborted (dirty tree)"
          return 1
        fi
        ;;
      s|S)
        ssh_cmd "cd '${remote_dir}' && git stash push -u -m 'deploy-auto-stash'"
        change_record "[stashed]   server dirty tree"
        ;;
      *)
        log_step_fail "pull" "Server git pull" "aborted (dirty tree)"
        return 1
        ;;
    esac
  fi

  if ! _server_git_fetch_pull pull; then
    log_warn "Fast-forward pull failed — possible divergence or auth issue"
    if ui_confirm "Retry with a (new) GitHub PAT?" Y; then
      DEPLOY_GITHUB_TOKEN=""
      git_ensure_github_token || {
        log_step_fail "pull" "Server git pull" "no token"
        return 1
      }
      if ! _server_git_fetch_pull pull; then
        if ui_confirm "Force reset server to origin/${branch}?" N; then
          _server_git_fetch_pull reset || {
            log_step_fail "pull" "Server git pull" "reset failed"
            return 1
          }
          change_record "[reset]     server git force → origin/${branch}"
        else
          log_step_fail "pull" "Server git pull" "pull failed"
          return 1
        fi
      fi
    elif ui_confirm "Force reset server to origin/${branch}?" N; then
      _server_git_fetch_pull reset || {
        log_step_fail "pull" "Server git pull" "reset failed"
        return 1
      }
      change_record "[reset]     server git force → origin/${branch}"
    else
      log_step_fail "pull" "Server git pull" "pull failed"
      return 1
    fi
  fi

  after="$(ssh_cmd "cd '${remote_dir}' && git rev-parse --short HEAD")"
  if [[ "$before" != "$after" ]]; then
    change_record "[pulled]    git ${before} → ${after}"
  else
    change_record "(no changes) server already at ${after}"
  fi
  log_step_ok "pull" "Server git pull" "${before} → ${after}"
}

# Fetch (with optional token URL) then either ff-pull or hard reset.
# Usage: _server_git_fetch_pull pull|reset
_server_git_fetch_pull() {
  local mode="${1:-pull}"
  local remote_dir="$DEPLOY_REMOTE_DIR"
  local branch="$DEPLOY_BRANCH"
  local authed
  local origin_clean
  origin_clean="$(git_https_url)"

  # Prefer tokenized URL for the fetch when we have a PAT; otherwise plain origin.
  if [[ -n "${DEPLOY_GITHUB_TOKEN:-}" ]]; then
    authed="$(git_authed_https_url)"
    if [[ "$mode" == "reset" ]]; then
      ssh_cmd "cd '${remote_dir}' && git fetch $(printf '%q' "$authed") && git reset --hard 'FETCH_HEAD' && git clean -fd && git remote set-url origin $(printf '%q' "$origin_clean")"
    else
      # fetch from authed URL into origin refs, then ff-only merge
      ssh_cmd "cd '${remote_dir}' && git fetch $(printf '%q' "$authed") '${branch}:refs/remotes/origin/${branch}' && git checkout '${branch}' && git merge --ff-only 'origin/${branch}' && git remote set-url origin $(printf '%q' "$origin_clean")"
    fi
  else
    # May prompt for token on failure via caller; try unauthenticated / existing credential first
    if [[ "$mode" == "reset" ]]; then
      ssh_cmd "cd '${remote_dir}' && git fetch origin && git reset --hard 'origin/${branch}' && git clean -fd"
    else
      ssh_cmd "cd '${remote_dir}' && git fetch origin && git checkout '${branch}' && git pull --ff-only origin '${branch}'"
    fi
  fi
}
