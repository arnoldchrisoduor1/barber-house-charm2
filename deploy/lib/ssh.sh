#!/usr/bin/env bash
# SSH key setup, remote helpers, optional ~/.ssh/config alias.
# Works from Git Bash (MINGW) and WSL — copies the authorized Windows key to ~/.ssh with safe perms.

ssh_cmd() {
  # shellcheck disable=SC2086
  ssh -o BatchMode=yes \
      -o IdentitiesOnly=yes \
      -o ConnectTimeout=15 \
      -i "$DEPLOY_SSH_KEY" \
      "${DEPLOY_USER}@${DEPLOY_HOST}" \
      "$@"
}

ssh_tty() {
  ssh -o IdentitiesOnly=yes \
      -o ConnectTimeout=15 \
      -i "$DEPLOY_SSH_KEY" \
      -t "${DEPLOY_USER}@${DEPLOY_HOST}" \
      "$@"
}

# Run a remote bash script via stdin (safer than quoting hell).
ssh_bash() {
  ssh -o BatchMode=yes \
      -o IdentitiesOnly=yes \
      -o ConnectTimeout=15 \
      -i "$DEPLOY_SSH_KEY" \
      "${DEPLOY_USER}@${DEPLOY_HOST}" \
      "bash -s" <<EOF
set -euo pipefail
$*
EOF
}

# Install a private key into ~/.ssh with mode 600 (OpenSSH rejects world-readable keys).
_ssh_install_safe_key() {
  local src="$1"
  local dest="${2:-${HOME}/.ssh/deploy-wellness-key}"
  if [[ ! -f "$src" ]]; then
    return 1
  fi
  mkdir -p "${HOME}/.ssh"
  chmod 700 "${HOME}/.ssh" 2>/dev/null || true
  # Write to temp then replace — avoids "Permission denied" on locked dest
  local tmp="${dest}.new.$$"
  if ! cat "$src" > "$tmp" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$dest" 2>/dev/null || {
    # Fallback: use unique name if dest is locked
    dest="${HOME}/.ssh/deploy-wellness-key.$$"
    mv -f "$tmp" "$dest"
    chmod 600 "$dest" 2>/dev/null || true
  }
  if command -v icacls.exe >/dev/null 2>&1; then
    local win
    win="$(cygpath -w "$dest" 2>/dev/null || true)"
    if [[ -n "$win" ]]; then
      icacls.exe "$win" /inheritance:r >/dev/null 2>&1 || true
      icacls.exe "$win" /grant:r "$USERNAME:(R)" >/dev/null 2>&1 || true
    fi
  fi
  echo "$dest"
}

# Ordered candidates for the droplet-authorized key (Windows id_ed25519).
_ssh_candidate_keys() {
  local c
  for c in \
    "${DEPLOY_SSH_KEY:-}" \
    "${HOME}/.ssh/deploy-wellness-key" \
    "${HOME}/.ssh/id_ed25519_do" \
    "${HOME}/.ssh/id_ed25519" \
    "/c/Users/${USER:-arnol}/.ssh/id_ed25519" \
    "/c/Users/arnol/.ssh/id_ed25519" \
    "/mnt/c/Users/arnol/.ssh/id_ed25519" \
    "${DEPLOY_ROOT}/../.ssh/id_ed25519"
  do
    [[ -n "$c" && -f "$c" ]] || continue
    # Skip known-unauthorized repo RSA key unless explicitly configured
    if [[ "$c" == *hauseoftech && "${DEPLOY_SSH_KEY:-}" != *hauseoftech ]]; then
      continue
    fi
    printf '%s\n' "$c"
  done
}

ssh_setup_keys() {
  log_step_start "ssh" "SSH key setup"

  mkdir -p "${HOME}/.ssh"
  chmod 700 "${HOME}/.ssh" 2>/dev/null || true

  DEPLOY_SSH_KEY="${DEPLOY_SSH_KEY/#\~/$HOME}"

  # Translate Git-Bash /c/Users/... → WSL /mnt/c/Users/... when running under WSL
  if [[ -d /mnt/c && "$DEPLOY_SSH_KEY" =~ ^/[a-zA-Z]/ && ! -f "$DEPLOY_SSH_KEY" ]]; then
    local drive="${DEPLOY_SSH_KEY:1:1}"
    local rest="${DEPLOY_SSH_KEY:2}"
    local wsl_path="/mnt/${drive,,}${rest}"
    if [[ -f "$wsl_path" ]]; then
      DEPLOY_SSH_KEY="$wsl_path"
    fi
  fi

  local chosen="" src
  while IFS= read -r src; do
    [[ -z "$src" ]] && continue
    # Prefer a safely permissioned copy under ~/.ssh
    if [[ "$src" == /mnt/c/* || "$src" == /c/* || "$src" == /cygdrive/* ]]; then
      chosen="$(_ssh_install_safe_key "$src" "${HOME}/.ssh/deploy-wellness-key")" || continue
    else
      chmod 600 "$src" 2>/dev/null || true
      chosen="$src"
    fi
    # Probe this key quickly before committing
    if ssh -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=8 \
        -i "$chosen" "${DEPLOY_USER}@${DEPLOY_HOST}" "echo ok" >/dev/null 2>&1; then
      DEPLOY_SSH_KEY="$chosen"
      log_ok "SSH key works: ${DEPLOY_SSH_KEY}"
      break
    fi
    chosen=""
  done < <(_ssh_candidate_keys | awk 'NF && !seen[$0]++')

  if [[ -z "$chosen" || -z "${DEPLOY_SSH_KEY:-}" || ! -f "$DEPLOY_SSH_KEY" ]]; then
    log_step_fail "ssh" "SSH key setup" "no working key for ${DEPLOY_USER}@${DEPLOY_HOST}"
    log_info "Authorized key on this droplet is your Windows ~/.ssh/id_ed25519"
    log_info "From Git Bash, set deploy.config DEPLOY_SSH_KEY to /c/Users/arnol/.ssh/id_ed25519"
    return 1
  fi

  log_info "Testing SSH: ${DEPLOY_USER}@${DEPLOY_HOST} with ${DEPLOY_SSH_KEY}"
  if ! retry 3 2 "SSH connect" -- ssh_cmd "echo ssh-ok"; then
    log_step_fail "ssh" "SSH key setup" "permission denied"
    return 1
  fi

  # Persist a portable path for next run (Git Bash + WSL friendly via safe copy name)
  if [[ -f "${DEPLOY_ROOT}/deploy.config" ]]; then
    if grep -q '^DEPLOY_SSH_KEY=' "${DEPLOY_ROOT}/deploy.config"; then
      sed -i.bak "s|^DEPLOY_SSH_KEY=.*|DEPLOY_SSH_KEY='${DEPLOY_SSH_KEY}'|" "${DEPLOY_ROOT}/deploy.config" \
        && rm -f "${DEPLOY_ROOT}/deploy.config.bak"
    fi
  fi

  change_record "[auth]      SSH ok with ${DEPLOY_SSH_KEY}"
  log_step_ok "ssh" "SSH key setup"
}

ssh_offer_config_alias() {
  local cfg="${HOME}/.ssh/config"
  local block
  block="$(cat <<EOF
Host ${DEPLOY_SSH_ALIAS}
  HostName ${DEPLOY_HOST}
  User ${DEPLOY_USER}
  IdentityFile ${DEPLOY_SSH_KEY}
  IdentitiesOnly yes
EOF
)"

  ui_section "SSH config alias"
  echo "  Preview of block to write to ${cfg}:"
  echo "${C_DIM}${block}${C_RESET}" | sed 's/^/  /'

  if ! ui_confirm "Create/update SSH alias '${DEPLOY_SSH_ALIAS}'?" Y; then
    log_step_skip "ssh-cfg" "SSH config alias" "declined"
    return 0
  fi

  mkdir -p "${HOME}/.ssh"
  touch "$cfg"
  chmod 600 "$cfg"

  if grep -qE "^Host[[:space:]]+${DEPLOY_SSH_ALIAS}([[:space:]]|$)" "$cfg" 2>/dev/null; then
    local tmp
    tmp="$(mktemp)"
    awk -v host="$DEPLOY_SSH_ALIAS" '
      BEGIN { skip=0 }
      /^Host[[:space:]]+/ {
        if ($2 == host) { skip=1; next }
        else { skip=0 }
      }
      skip == 0 { print }
    ' "$cfg" >"$tmp"
    cat "$tmp" >"$cfg"
    rm -f "$tmp"
    change_record "[updated]   ~/.ssh/config Host ${DEPLOY_SSH_ALIAS}"
  else
    change_record "[created]   ~/.ssh/config Host ${DEPLOY_SSH_ALIAS}"
  fi

  {
    echo ""
    echo "$block"
  } >>"$cfg"

  log_ok "You can now: ssh ${DEPLOY_SSH_ALIAS}"
  log_step_ok "ssh-cfg" "SSH config alias" "${DEPLOY_SSH_ALIAS}"
}
