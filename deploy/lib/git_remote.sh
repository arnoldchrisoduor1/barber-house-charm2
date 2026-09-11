#!/usr/bin/env bash
# GitHub remote helpers — HTTPS + PAT for private repos (token never written to disk by default).

# Prompt for a GitHub PAT if we don't already have one in the environment.
# Does NOT save to deploy.config (secrets stay out of the local config file).
git_ensure_github_token() {
  if [[ -n "${DEPLOY_GITHUB_TOKEN:-}" ]]; then
    return 0
  fi

  ui_section "GitHub access (private repo)"
  echo "  Server clone/pull needs a GitHub personal access token with repo read access."
  echo "  Create one at: https://github.com/settings/tokens"
  echo "  Scope: Contents (read) on this repository is enough."
  echo "  The token is kept in memory for this run only (not saved to deploy.config)."
  echo ""

  local token=""
  # Hidden input when a TTY is available
  if [[ -t 0 ]]; then
    read -r -s -p "  GitHub PAT: " token || true
    echo ""
  else
    token="$(ui_ask "GitHub PAT (will be visible — no TTY for hidden input)" "")"
  fi

  if [[ -z "$token" ]]; then
    log_err "No GitHub token provided — cannot clone/pull a private repo on the server"
    return 1
  fi

  DEPLOY_GITHUB_TOKEN="$token"
  export DEPLOY_GITHUB_TOKEN
  change_record "[auth]      GitHub PAT provided for this run (not saved)"
  log_ok "GitHub token set for this deploy run"
  return 0
}

# Normalize any github remote to https://github.com/owner/repo.git (no credentials).
git_https_url() {
  local url="${1:-$DEPLOY_GIT_URL}"
  # git@github.com:owner/repo.git
  if [[ "$url" =~ ^git@github\.com:(.+)$ ]]; then
    echo "https://github.com/${BASH_REMATCH[1]}"
    return 0
  fi
  # ssh://git@github.com/owner/repo.git
  if [[ "$url" =~ ^ssh://git@github\.com/(.+)$ ]]; then
    echo "https://github.com/${BASH_REMATCH[1]}"
    return 0
  fi
  # Already https (strip any embedded userinfo)
  if [[ "$url" =~ ^https://([^@]+@)?github\.com/(.+)$ ]]; then
    echo "https://github.com/${BASH_REMATCH[2]}"
    return 0
  fi
  echo "$url"
}

# HTTPS URL with embedded x-access-token for server-side git.
# Token is only interpolated into the remote command string for this session.
git_authed_https_url() {
  local bare
  bare="$(git_https_url "${1:-$DEPLOY_GIT_URL}")"
  if [[ -z "${DEPLOY_GITHUB_TOKEN:-}" ]]; then
    echo "$bare"
    return 0
  fi
  # https://github.com/owner/repo.git → https://x-access-token:TOKEN@github.com/owner/repo.git
  echo "${bare/https:\/\//https:\/\/x-access-token:${DEPLOY_GITHUB_TOKEN}@}"
}

# Shell-escape the authed URL for remote bash -c / ssh_cmd.
git_authed_https_url_q() {
  printf '%q' "$(git_authed_https_url "$@")"
}

# Ask once whether this is a private repo; if yes (or clone failed), ensure token.
git_prepare_private_remote() {
  local reason="${1:-private GitHub access}"
  log_info "Preparing GitHub remote for ${reason}"
  if [[ -n "${DEPLOY_GITHUB_TOKEN:-}" ]]; then
    return 0
  fi
  if ui_confirm "Is this GitHub repo private (needs a PAT to clone/pull on the server)?" Y; then
    git_ensure_github_token || return 1
  else
    log_info "Assuming public repo — cloning over plain HTTPS"
  fi
  return 0
}
