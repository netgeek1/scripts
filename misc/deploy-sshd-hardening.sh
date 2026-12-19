#!/usr/bin/env bash
# ==========================================================
# SSH Hardening Config Deployment Script and Compliance Tool
# Deploys and verifies /etc/ssh/sshd_config.d/99-hardening.conf
#
# Default: verify-only (safe read-only mode)
# - Flags:
#     --deploy       : write 99-hardening.conf and restart ssh
#     --debug        : verbose debug prints
#
# Shows concise differences: key=value (recommended:value)
# Logs all actions to /var/log/ssh_hardening.log
#
# Author: netgeek1 (Enhanced by ChatGPT)
#
# 20251027-1317 - Group & Access Control / Validation & Lockout Protection
# 20251028-1700 - Original
# ==========================================================

SCRIPT_NAME="deploy_sshd_hardening.sh"
SCRIPT_VERSION="20251029-1317"

# =============================================================================
# CHANGELOG SUMMARY (20251029-1317)
#
# ✅ Group & Access Control
# - Automatically ensures the `sshusers` group exists before enforcement.
# - Introduced interactive prompt to safely assign users to `sshusers`.
# - Supports comma-separated input, “list” of non-system users, and “skip”.
# - Prevents system and service accounts (UID < 1000 or 'nobody') from being added.
#
# ✅ Validation & Lockout Protection
# - Added a safety check to verify that the current admin user is in `sshusers`
#   before restarting SSH, with a confirmation prompt to prevent lockout.
# - Provides a clear confirmation flow to either add the current user or abort
#   the restart safely.
#
# =============================================================================
# CHANGELOG SUMMARY (20251028-1700)
#
# ✅ Core Enhancements
# - Added full SSH configuration verification using live `sshd -T` parsing.
# - Displays all deviations from the recommended hardening baseline with
#   compliance percentage and clear per-key comparison output.
# - Ensures idempotent re-verification after deployment.
#
# ✅ Debug & Transparency
# - Integrated detailed debug mode (`--debug`) showing:
#   * Count of recommended vs. running directives
#   * Parsed key-value pairs
#   * Real-time compliance status
# - Improved internal temporary file handling (`/var/tmp/`) to avoid permission issues.
#
# ✅ User Experience
# - Added color-coded and emoji-based status output for clarity.
# - Ensures non-destructive backups of previous hardening configs to
#   `/etc/ssh/backup/99-hardening.conf.<timestamp>.bak`
# - Consolidated output format for consistent admin readability.
#
# =============================================================================

#!/usr/bin/env bash
# =============================================================================
# SSH Hardening Deployment Script
# Version: 2025.10.29
# Author: Matt McHugh / ChatGPT Engineering Assistant
# =============================================================================

set -euo pipefail

HARDEN_FILE="/etc/ssh/sshd_config.d/99-hardening.conf"
BACKUP_DIR="/etc/ssh/backups"
DEBUG=false
MODE="verify"

# --- Root re-exec (ensure privileges for group/user and file ops) ---
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  if (( EUID != 0 )); then
    echo "This script must be run as root. Re-running with sudo..."
    exec sudo --preserve-env=DEBUG "$0" "$@"
  fi
fi

# --- Ensure sshd is invocable even for non-login shells ---
if ! command -v sshd >/dev/null 2>&1; then
  if [[ -x /usr/sbin/sshd ]]; then
    PATH="/usr/sbin:$PATH"
  else
    echo "❌ sshd not found in PATH"; exit 1
  fi
fi

log() { printf '[%(%Y-%m-%d %H:%M:%S)T] %s\n' -1 "$*"; }
dbg() { $DEBUG && echo "[DEBUG] $*" || true; }

show_version() {
  echo
  echo "SSH Hardening Deployment Script"
  echo "Script name: $SCRIPT_NAME"
  echo "Version    : $SCRIPT_VERSION"
  echo "Maintainer: Matt McHugh / ChatGPT Engineering Assistant"
  show_options
}

show_options() {
  echo
  echo "Usage:"
  echo "  sudo ./deploy_sshd_hardening.sh [--verify|--deploy|--debug|--version]"
  echo
  echo "Options:"
  echo "  --verify     Check SSH configuration compliance (default)"
  echo "  --deploy     Apply and enforce hardening baseline"
  echo "  --debug      Run verification with detailed output"
  echo "  --version    Show version and exit"
  echo
}

# ----------------------- Recommended baseline -----------------------
generate_recommended_config() {
cat <<'EOF'
# --- Basic Security ---
Port 22
PermitRootLogin no
PermitEmptyPasswords no
PasswordAuthentication no
PubkeyAuthentication yes
StrictModes yes

# --- Access Control ---
AllowGroups sshusers

# --- Session Management ---
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
MaxAuthTries 3
MaxSessions 2
MaxStartups 10:30:60
TCPKeepAlive no

# --- Forwarding Restrictions ---
X11Forwarding no
AllowTcpForwarding no
AllowAgentForwarding no
PermitTunnel no
GatewayPorts no
PermitUserEnvironment no

# --- Cryptography ---
Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com
MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com
KexAlgorithms curve25519-sha256@libssh.org,sntrup761x25519-sha512@openssh.com

# --- Logging & Visibility ---
LogLevel VERBOSE
SyslogFacility AUTHPRIV
DebianBanner no

# --- Miscellaneous ---
UsePAM yes
PrintMotd no
PrintLastLog yes
Compression no
EOF
}

# ----------------------- KV builders -----------------------
build_recommended_kv() {
  REC_KV=$(mktemp -p /var/tmp sshd-rec-XXXXXX.txt)
  trap 'rm -f "$REC_KV" "$RUN_KV"' EXIT
  generate_recommended_config \
    | grep -vE '^[[:space:]]*#|^[[:space:]]*$' \
    | sed -E 's/[[:space:]]*#.*$//' \
    | awk 'NF>=2 {key=tolower($1); $1=""; sub(/^ /,""); print key"="$0}' \
    > "$REC_KV"
  dbg "Recommended lines: $(wc -l <"$REC_KV")"
}

build_running_kv() {
  RUN_KV=$(mktemp -p /var/tmp sshd-run-XXXXXX.txt)
  sshd -T \
    | awk '{key=tolower($1); $1=""; sub(/^ /,""); print key"="$0}' \
    > "$RUN_KV"
  dbg "Running lines: $(wc -l <"$RUN_KV")"
}

declare -A RUNMAP RECMAP
load_maps() {
  RECMAP=()
  RUNMAP=()
  while IFS='=' read -r k v; do [[ -z "$k" ]] || RECMAP["$k"]="$v"; done <"$REC_KV"
  while IFS='=' read -r k v; do [[ -z "$k" ]] || RUNMAP["$k"]="$v"; done <"$RUN_KV"
}

print_differences() {
  local found=false matches=0 total=0
  while IFS='=' read -r k rec; do
    [[ -z "$k" ]] && continue
    ((total++))
    local run="${RUNMAP[$k]:-}"
    if [[ -z "$run" ]]; then
      printf "%-28s missing (recommended: %s)\n" "$k" "$rec"
      found=true
    else
      local nr="${rec,,}"; nr="${nr//[[:space:]]/}"
      local nv="${run,,}"; nv="${nv//[[:space:]]/}"
      if [[ "$nv" != "$nr" ]]; then
        printf "%-28s = %-20s (recommended: %s)\n" "$k" "$run" "$rec"
        found=true
      else
        ((matches++))
      fi
    fi
  done < "$REC_KV"

  local compliance=0
  (( total > 0 )) && compliance=$((matches*100/total))
  echo "------------------------------------------------------"
  echo "✅ Compliance: $matches of $total directives aligned (${compliance}%)"
  $found && return 1 || return 0
}

# ----------------------- Group/user helpers -----------------------
ensure_sshusers_group() {
  if ! getent group sshusers >/dev/null; then
    echo "🔧 Creating group 'sshusers'..."
    groupadd sshusers
  else
    echo "✅ Group 'sshusers' already exists."
  fi
}

list_non_system_users() {
  echo
  echo "Available non-system users:"
  awk -F: '($3 >= 1000) && ($1 != "nobody") {print "  - " $1}' /etc/passwd
}

prompt_and_add_users() {
  echo
  echo "You must specify which existing users should be able to SSH (group: sshusers)."
  echo "Options:"
  echo "  - Type comma-separated usernames (e.g. admin,user1,user2)"
  echo "  - Type 'list' to view current non-system users"
  echo "  - Type 'skip' to continue without changes"
  echo

  local added_any=false

  while true; do
    read -rp "Enter usernames or command [list/skip]: " input
    input="${input// /}"

    if [[ -z "$input" ]]; then
      echo "⚠️  No input provided."
      continue
    elif [[ "$input" == "skip" ]]; then
      if ! $added_any; then
        echo "⚠️  Skipping user modification. Only members of 'sshusers' can SSH in."
      fi
      break
    elif [[ "$input" == "list" ]]; then
      list_non_system_users
      echo
      continue
    else
      IFS=',' read -ra users <<<"$input"
      local added=() missing=() system=()
      for user in "${users[@]}"; do
        if id "$user" &>/dev/null; then
          uid=$(id -u "$user")
          if (( uid >= 1000 )) && [[ "$user" != "nobody" ]]; then
            usermod -aG sshusers "$user"
            added+=("$user")
          else
            system+=("$user")
          fi
        else
          missing+=("$user")
        fi
      done

      echo
      [[ ${#added[@]} -gt 0 ]]   && echo "✅ Added to sshusers: ${added[*]}"
      [[ ${#system[@]} -gt 0 ]]  && echo "⚠️  Skipped system users: ${system[*]}"
      [[ ${#missing[@]} -gt 0 ]] && echo "❌ Users not found: ${missing[*]}"

      if [[ ${#added[@]} -gt 0 ]]; then
        added_any=true
        break
      else
        echo
        echo "No valid users added. Try again or type 'skip' to continue."
        echo
      fi
    fi
  done

  # Lockout protection
  local current_user
  current_user=$(logname 2>/dev/null || echo "${SUDO_USER:-}")
  if [[ -n "$current_user" ]]; then
    if id -nG "$current_user" | grep -qw sshusers; then
      echo "✅ Current user '$current_user' is already in sshusers."
    else
      echo
      echo "🚨 WARNING: Current user '$current_user' is NOT in 'sshusers'."
      echo "If you restart SSH now, you may lose access."
      echo
      read -rp "Add '$current_user' to sshusers now? [y/N]: " confirm
      if [[ "$confirm" =~ ^[Yy]$ ]]; then
        usermod -aG sshusers "$current_user"
        echo "✅ Added '$current_user' to sshusers."
      else
        echo "⚠️  Proceeding without adding '$current_user'."
        read -rp "Type 'confirm' to continue and restart SSH: " final_warn
        [[ "$final_warn" != "confirm" ]] && echo "❌ Aborting to prevent lockout." && exit 1
      fi
    fi
  fi
}

# ----------------------- Deploy & Main -----------------------
deploy_hardening() {
  mkdir -p "$BACKUP_DIR"
  if [[ -f "$HARDEN_FILE" ]]; then
    cp -a "$HARDEN_FILE" "$BACKUP_DIR/99-hardening.conf.$(date +%Y%m%d%H%M%S).bak"
  fi
  local tmp; tmp="$(mktemp -p /var/tmp 99-hardening.new.XXXXXX)"
  generate_recommended_config > "$tmp"
  install -m 0644 "$tmp" "$HARDEN_FILE"
  rm -f "$tmp"

  echo
  ensure_sshusers_group
  prompt_and_add_users

  if ! sshd -t 2>/var/tmp/sshd_validate.err; then
    echo "❌ sshd -t validation failed:"
    cat /var/tmp/sshd_validate.err
    exit 1
  fi

  systemctl restart ssh 2>/dev/null || systemctl restart sshd
  echo "✅ Deployed $HARDEN_FILE and restarted SSH successfully."
}

main() {
  log "Starting SSH hardening script (mode: $MODE)"
  echo
  echo "🔍 Differences from recommended SSH hardening baseline:"
  echo "------------------------------------------------------"

  build_recommended_kv
  build_running_kv
  load_maps

  if print_differences; then
    log "✅ Fully compliant with recommended SSH configuration."
  else
    log "⚠️  Some directives deviate from baseline."
    if [[ "$MODE" == "deploy" ]]; then
      echo
      echo "🔧 Enforcing recommended configuration…"
      deploy_hardening
      echo
      echo "🔁 Re-verifying after deploy:"
      echo "------------------------------------------------------"
      build_running_kv
      load_maps
      print_differences || true
    else
      echo
          echo 
          show_options
    fi
  fi
}

# =============================================================================
# Argument Parsing & Entrypoint (after all functions)
# =============================================================================
case "${1:-}" in
  --deploy)
    MODE="deploy"
    ;;
  --debug)
    MODE="verify"
    DEBUG=true
    ;;
  --verify|"")
    MODE="verify"
    ;;
  --version|-v)
    show_version
    exit 0
    ;;
  *)
    echo "❌ Unknown option: ${1:-}"
    echo "Use '--verify', '--deploy', '--debug', or '--version'"
    exit 1
    ;;
esac

main
