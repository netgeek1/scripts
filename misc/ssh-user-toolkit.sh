#!/usr/bin/env bash
# =============================================================================
# ssh-user-toolkit.sh
#
# One tool for SSH access on Debian/Ubuntu (and RHEL-family where noted):
#   - verify   : read-only compliance check of the running sshd config
#   - deploy   : write the hardening drop-in, with lockout guard + auto-rollback
#   - add-user : create a user, install/validate SSH keys, grant sshusers/sudo
#   - grant    : add existing users to the sshusers group
#   - genpass  : EFF diceware passphrase generator (CSPRNG-backed)
#   - rollback : restore a previous sshd config snapshot
#   - cleanup  : disk-space cleanup (backups, package cache, journal)
#
# Replaces: add-sudo-user.sh, deploy-sshd-hardening.sh, password-generator.sh
#
# Author : netgeek1 & Claude (Anthropic)
# License: MIT (see LICENSE)
# =============================================================================

set -euo pipefail

SCRIPT_NAME="ssh-user-toolkit.sh"
SCRIPT_VERSION="1.0.0"
SCRIPT_AUTHOR="netgeek1 & Claude (Anthropic)"

# ----------------------------- Configuration ---------------------------------
# Every value below can be overridden from the environment.
SSH_DIR="${SSH_DIR:-/etc/ssh}"
SSHD_MAIN="${SSHD_MAIN:-$SSH_DIR/sshd_config}"
SSHD_DROPIN_DIR="${SSHD_DROPIN_DIR:-$SSH_DIR/sshd_config.d}"
# 00- prefix on purpose: sshd uses the FIRST value it reads, and drop-ins are
# read in lexical order. A 99- file loses to e.g. 50-cloud-init.conf.
HARDEN_FILE="${HARDEN_FILE:-$SSHD_DROPIN_DIR/00-hardening.conf}"
LEGACY_HARDEN_FILE="${LEGACY_HARDEN_FILE:-$SSHD_DROPIN_DIR/99-hardening.conf}"
BACKUP_DIR="${BACKUP_DIR:-$SSH_DIR/backups}"
BACKUP_KEEP="${BACKUP_KEEP:-10}"
LOG_FILE="${LOG_FILE:-/var/log/ssh-user-toolkit.log}"
SSH_GROUP="${SSH_GROUP:-sshusers}"
SHARED_GROUP="${SHARED_GROUP:-shared}"
ROLLBACK_SECONDS="${ROLLBACK_SECONDS:-300}"
SSH_PORT="${SSH_PORT:-}"            # empty = keep the port(s) sshd uses now
DISK_WARN_PCT="${DISK_WARN_PCT:-10}" # warn when free space <= this percent
RUN_DIR="${RUN_DIR:-/run/ssh-user-toolkit}"

WORDLIST_URL="${WORDLIST_URL:-https://www.eff.org/files/2016/07/18/eff_large_wordlist.txt}"
WORDLIST_SHA256="${WORDLIST_SHA256:-}" # optional pin; checked when set
if [[ -z "${WORDLIST_FILE:-}" ]]; then
  if (( EUID == 0 )); then
    WORDLIST_FILE="/usr/local/share/ssh-user-toolkit/eff_large_wordlist.txt"
  else
    WORDLIST_FILE="${XDG_CACHE_HOME:-$HOME/.cache}/ssh-user-toolkit/eff_large_wordlist.txt"
  fi
fi

# Hardening baseline crypto (filtered at runtime to what this OpenSSH supports)
REC_CIPHERS="chacha20-poly1305@openssh.com,aes256-gcm@openssh.com"
REC_MACS="hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com"
REC_KEX="mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com,curve25519-sha256,curve25519-sha256@libssh.org"

DEBUG=false
ASSUME_YES=false
NO_ROLLBACK=false
FORCE=false
ORIG_ARGS=("$@")
TMP_FILES=()

# ------------------------------- Output --------------------------------------
if [[ -t 1 ]]; then
  C_RED=$'\e[31m'; C_GRN=$'\e[32m'; C_YEL=$'\e[33m'; C_BLU=$'\e[36m'; C_BLD=$'\e[1m'; C_RST=$'\e[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BLD=""; C_RST=""
fi

_log_file() {
  # Append to log file only when we can write it; never fail the script.
  if [[ -w "$LOG_FILE" ]] || { [[ ! -e "$LOG_FILE" ]] && [[ -w "$(dirname "$LOG_FILE")" ]]; }; then
    printf '[%(%Y-%m-%d %H:%M:%S)T] %s\n' -1 "$*" >>"$LOG_FILE" 2>/dev/null || true
  fi
}
info() { printf '%s[INFO]%s %s\n' "$C_BLU" "$C_RST" "$*"; _log_file "INFO $*"; }
ok()   { printf '%s[ OK ]%s %s\n' "$C_GRN" "$C_RST" "$*"; _log_file "OK   $*"; }
warn() { printf '%s[WARN]%s %s\n' "$C_YEL" "$C_RST" "$*" >&2; _log_file "WARN $*"; }
err()  { printf '%s[FAIL]%s %s\n' "$C_RED" "$C_RST" "$*" >&2; _log_file "FAIL $*"; }
dbg()  { if $DEBUG; then printf '[DEBUG] %s\n' "$*"; fi; }
die()  { err "$*"; exit 1; }

# One private temp dir per run, created in the main shell so mktmp works
# inside $(...) and everything is removed on exit. Exit code is preserved.
WORK_DIR="$(mktemp -d -p "${TMPDIR:-/var/tmp}" ssh-user-toolkit.XXXXXX)"
cleanup_tmp() {
  local rc=$? f
  rm -rf "$WORK_DIR"
  for f in "${TMP_FILES[@]}"; do rm -f "$f"; done
  return "$rc"
}
trap cleanup_tmp EXIT
mktmp() { mktemp -p "$WORK_DIR" tmp.XXXXXX; }

confirm() { # confirm "question" [default y|n]
  local q="$1" def="${2:-n}" ans prompt="[y/N]"
  [[ "$def" == "y" ]] && prompt="[Y/n]"
  if $ASSUME_YES; then return 0; fi
  read -rp "$q $prompt: " ans || ans=""
  ans="${ans:-$def}"
  [[ "$ans" =~ ^[Yy]$ ]]
}

require_root() {
  (( EUID == 0 )) && return 0
  [[ -f "$0" ]] || die "Run as root (cannot re-exec via sudo when piped)."
  echo "This action needs root. Re-running with sudo..."
  exec sudo --preserve-env=DEBUG,HARDEN_FILE,SSH_GROUP,SHARED_GROUP,SSH_PORT,ROLLBACK_SECONDS,WORDLIST_FILE,WORDLIST_SHA256 -- "$0" "${ORIG_ARGS[@]}"
}

ensure_sshd() {
  if ! command -v sshd >/dev/null 2>&1; then
    if [[ -x /usr/sbin/sshd ]]; then PATH="/usr/sbin:$PATH"; else die "sshd not found (is openssh-server installed?)"; fi
  fi
  # Ubuntu 22.10+ socket activation: /run/sshd only exists after the first
  # connection, and sshd -t / -T refuse to run without it.
  if [[ ! -d /run/sshd ]] && (( EUID == 0 )); then
    install -d -m 0755 /run/sshd; dbg "created /run/sshd"
  fi
  local e; e="$(mktmp)"
  if ! sshd -T >/dev/null 2>"$e"; then
    err "sshd -T failed - cannot read the effective config:"; cat "$e" >&2
    exit 1
  fi
}

# ------------------------------ Disk check -----------------------------------
# Standard: banner when free space <= DISK_WARN_PCT of total, with cleanup.
DISK_LOW=false
check_disk() {
  local seen="" mp line used size avail pct_free dev
  DISK_LOW=false
  for mp in / /var "$SSH_DIR"; do
    [[ -d "$mp" ]] || continue
    line="$(df -P "$mp" 2>/dev/null | awk 'NR==2')" || continue
    [[ -z "$line" ]] && continue
    dev="$(awk '{print $1}' <<<"$line")"
    [[ " $seen " == *" $dev "* ]] && continue
    seen+=" $dev"
    size="$(awk '{print $2}' <<<"$line")"; used="$(awk '{print $3}' <<<"$line")"; avail="$(awk '{print $4}' <<<"$line")"
    (( size > 0 )) || continue
    pct_free=$(( avail * 100 / size ))
    if (( pct_free <= DISK_WARN_PCT )); then
      DISK_LOW=true
      printf '%s%s' "$C_RED" "$C_BLD"
      echo "=================================================================="
      printf ' LOW DISK SPACE: %s has %d%% free (%s KB of %s KB, %s KB used)\n' "$mp" "$pct_free" "$avail" "$size" "$used"
      echo " Run: $SCRIPT_NAME cleanup   (or menu option 7)"
      echo "=================================================================="
      printf '%s' "$C_RST"
      _log_file "WARN low disk: $mp ${pct_free}% free"
    fi
  done
}

cmd_cleanup() {
  require_root
  check_disk
  echo
  info "Disk usage before cleanup:"; df -h / /var 2>/dev/null | awk '!seen[$1]++'
  echo
  if [[ -d "$BACKUP_DIR" ]]; then
    local count; count="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'sshd-*.tgz' | wc -l)"
    if (( count > BACKUP_KEEP )) && confirm "Prune sshd backups to the newest $BACKUP_KEEP (have $count)?" y; then
      prune_backups; ok "Backups pruned."
    fi
  fi
  if command -v apt-get >/dev/null 2>&1 && confirm "Clean apt package cache (apt-get clean + autoremove)?" y; then
    apt-get clean && apt-get -y autoremove --purge >/dev/null && ok "apt cache cleaned."
  elif command -v dnf >/dev/null 2>&1 && confirm "Clean dnf cache?" y; then
    dnf clean all >/dev/null && ok "dnf cache cleaned."
  fi
  if command -v journalctl >/dev/null 2>&1 && confirm "Vacuum systemd journal to 200M?" y; then
    journalctl --vacuum-size=200M >/dev/null 2>&1 && ok "Journal vacuumed."
  fi
  if [[ -f "$LOG_FILE" ]] && (( $(stat -c %s "$LOG_FILE") > 5242880 )) && confirm "Trim $LOG_FILE to last 2000 lines?" y; then
    local t; t="$(mktmp)"; tail -n 2000 "$LOG_FILE" >"$t" && cat "$t" >"$LOG_FILE" && ok "Log trimmed."
  fi
  echo
  info "Disk usage after cleanup:"; df -h / /var 2>/dev/null | awk '!seen[$1]++'
}

# --------------------------- sshd service helpers ----------------------------
ssh_unit() {
  if grep -q '^ssh\.service' <<<"$(systemctl list-unit-files ssh.service 2>/dev/null)"; then
    echo ssh
  else
    echo sshd
  fi
}

have_systemd() { [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; }

restart_sshd() {
  if ! have_systemd; then
    warn "systemd not running; restart sshd manually to apply changes."
    SSHD_RESTARTED=false; return 0
  fi
  local unit; unit="$(ssh_unit)"
  # Ubuntu 22.10+ socket activation: Port lives in ssh.socket via a generator.
  if systemctl is-active --quiet ssh.socket 2>/dev/null; then
    systemctl daemon-reload
    systemctl restart ssh.socket
  fi
  systemctl restart "$unit"
  SSHD_RESTARTED=true
}
SSHD_RESTARTED=false

reload_sshd() {
  if have_systemd; then systemctl reload "$(ssh_unit)" 2>/dev/null || restart_sshd; else warn "Reload sshd manually."; fi
}

validate_sshd() {
  local e; e="$(mktmp)"
  if sshd -t 2>"$e"; then return 0; fi
  err "sshd -t validation failed:"; cat "$e" >&2; return 1
}

# --------------------------- Group / user helpers ----------------------------
ensure_group() {
  if getent group "$1" >/dev/null; then dbg "group $1 exists"; else groupadd "$1"; ok "Created group '$1'."; fi
}

admin_group() {
  if getent group sudo >/dev/null; then echo sudo
  elif getent group wheel >/dev/null; then echo wheel
  else echo ""; fi
}

user_home() { getent passwd "$1" | cut -d: -f6; }

valid_username() { [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; }

list_non_system_users() {
  echo "Non-system users:"
  awk -F: '($3 >= 1000) && ($1 != "nobody") {print "  - " $1}' /etc/passwd
}

group_members_with_keys() {
  # Prints members of SSH_GROUP that have a non-empty authorized_keys.
  local members u h
  members="$(getent group "$SSH_GROUP" | cut -d: -f4 | tr ',' ' ')"
  # include users whose primary group is SSH_GROUP
  local gid; gid="$(getent group "$SSH_GROUP" | cut -d: -f3)"
  [[ -n "$gid" ]] && members+=" $(awk -F: -v g="$gid" '$4==g{print $1}' /etc/passwd | tr '\n' ' ')"
  for u in $members; do
    h="$(user_home "$u")"
    [[ -n "$h" && -s "$h/.ssh/authorized_keys" ]] && echo "$u"
  done | sort -u
}

grant_ssh_users() { # comma list
  local input="$1" u uid
  local -a ulist=() added=() missing=() system=()
  ensure_group "$SSH_GROUP"
  IFS=',' read -ra ulist <<<"${input// /}"
  for u in "${ulist[@]}"; do
    [[ -z "$u" ]] && continue
    if id "$u" &>/dev/null; then
      uid="$(id -u "$u")"
      if (( uid >= 1000 )) && [[ "$u" != "nobody" ]]; then usermod -aG "$SSH_GROUP" "$u"; added+=("$u"); else system+=("$u"); fi
    else
      missing+=("$u")
    fi
  done
  (( ${#added[@]} ))   && ok "Added to $SSH_GROUP: ${added[*]}"
  (( ${#system[@]} ))  && warn "Skipped system accounts: ${system[*]}"
  (( ${#missing[@]} )) && warn "Not found: ${missing[*]}"
  (( ${#added[@]} > 0 ))
}

cmd_grant() {
  require_root
  local input="${1:-}"
  if [[ -z "$input" ]]; then
    while true; do
      read -rp "Usernames (comma-separated), 'list', or 'skip': " input || input="skip"
      case "${input// /}" in
        skip|"") return 0 ;;
        list) list_non_system_users ;;
        *) grant_ssh_users "$input" && break || echo "No valid users added. Try again or 'skip'." ;;
      esac
    done
  else
    grant_ssh_users "$input" || return 1
  fi
}

# ------------------------- Hardening baseline --------------------------------
filter_supported() { # type list -> supported subset (comma list), order kept
  local type="$1" wanted="$2" supported item
  local -a items=() out=()
  supported="$(ssh -Q "$type" 2>/dev/null)" || { printf '%s' "$wanted"; return; }
  IFS=',' read -ra items <<<"$wanted"
  for item in "${items[@]}"; do grep -qxF "$item" <<<"$supported" && out+=("$item"); done
  local IFS=','; printf '%s' "${out[*]}"
}

current_ports() {
  if [[ -n "$SSH_PORT" ]]; then echo "$SSH_PORT"; return; fi
  local p; p="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}' | sort -un | tr '\n' ' ')"
  echo "${p:-22}"
}

current_allowgroups() {
  # Union of SSH_GROUP and any AllowGroups already in our file(s).
  local f groups="$SSH_GROUP"
  for f in "$HARDEN_FILE" "$LEGACY_HARDEN_FILE"; do
    [[ -f "$f" ]] || continue
    groups+=" $(awk 'tolower($1)=="allowgroups"{$1=""; print}' "$f")"
  done
  tr ' ' '\n' <<<"$groups" | awk 'NF && !seen[$0]++' | tr '\n' ' ' | sed 's/ $//'
}

supports_directive() { # check sshd knows a keyword (e.g. DebianBanner)
  grep -qx "${1,,}" <<<"$(sshd -T 2>/dev/null | awk '{print $1}')"
}

generate_recommended_config() {
  local port ciphers macs kex
  ciphers="$(filter_supported cipher "$REC_CIPHERS")"
  macs="$(filter_supported mac "$REC_MACS")"
  kex="$(filter_supported kex "$REC_KEX")"
  echo "# Managed by $SCRIPT_NAME $SCRIPT_VERSION - do not edit by hand."
  echo "# Re-run '$SCRIPT_NAME deploy' to change. Author: $SCRIPT_AUTHOR"
  echo
  echo "# --- Basic Security ---"
  for port in $(current_ports); do echo "Port $port"; done
  cat <<'EOF'
PermitRootLogin no
PermitEmptyPasswords no
PasswordAuthentication no
PubkeyAuthentication yes
StrictModes yes
EOF
  if supports_directive KbdInteractiveAuthentication; then echo "KbdInteractiveAuthentication no"
  else echo "ChallengeResponseAuthentication no"; fi
  echo
  echo "# --- Access Control ---"
  echo "AllowGroups $(current_allowgroups)"
  cat <<'EOF'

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

EOF
  echo "# --- Cryptography (filtered to what this OpenSSH supports) ---"
  [[ -n "$ciphers" ]] && echo "Ciphers $ciphers"
  [[ -n "$macs" ]] && echo "MACs $macs"
  [[ -n "$kex" ]] && echo "KexAlgorithms $kex"
  echo
  echo "# --- Logging & Visibility ---"
  echo "LogLevel VERBOSE"
  echo "SyslogFacility AUTHPRIV"
  supports_directive DebianBanner && echo "DebianBanner no"
  cat <<'EOF'

# --- Miscellaneous ---
UsePAM yes
PrintMotd no
PrintLastLog yes
Compression no
EOF
}

# --------------------------- Verify engine -----------------------------------
declare -A RECMAP RUNMAP
REC_KEYS=()

kv_from_stream() {
  # key=value with repeated keys joined by spaces (sshd -T prints one line per
  # AllowGroups entry / Port, so a plain map would keep only the last one).
  awk '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ {next}
    { sub(/[[:space:]]+#.*$/, ""); k=tolower($1); $1=""; sub(/^[[:space:]]+/, "");
      if (k in v) v[k]=v[k]" "$0; else { v[k]=$0; order[++n]=k } }
    END { for (i=1;i<=n;i++) print order[i]"="v[order[i]] }'
}

load_maps() {
  local k v
  RECMAP=(); RUNMAP=(); REC_KEYS=()
  while IFS='=' read -r k v; do [[ -n "$k" ]] && { RECMAP["$k"]="$v"; REC_KEYS+=("$k"); }; done \
    < <(generate_recommended_config | kv_from_stream)
  while IFS='=' read -r k v; do [[ -n "$k" ]] && RUNMAP["$k"]="$v"; done \
    < <(sshd -T 2>/dev/null | kv_from_stream)
  dbg "Recommended directives: ${#RECMAP[@]}  Running directives: ${#RUNMAP[@]}"
}

normalize() { # key value
  local k="$1" v="${2,,}"
  case "$k" in
    allowgroups|allowusers|port) tr ' ' '\n' <<<"$v" | awk 'NF' | sort -u | tr '\n' ' ' ;;
    *) printf '%s' "${v//[[:space:]]/}" ;;
  esac
}

where_set() { # show which config file lines set a key (first match wins)
  local key="$1"
  grep -HniE "^[[:space:]]*${key}[[:space:]]" "$SSHD_MAIN" "$SSHD_DROPIN_DIR"/*.conf 2>/dev/null \
    | sed 's/^/      set in: /' | head -5 || true
}

print_differences() {
  local k rec run matches=0 total=0 found=false
  for k in "${REC_KEYS[@]}"; do
    total=$((total + 1))
    rec="${RECMAP[$k]}"; run="${RUNMAP[$k]:-}"
    if [[ -z "$run" ]]; then
      printf '  %-24s missing            (recommended: %s)\n' "$k" "$rec"; found=true
    elif [[ "$(normalize "$k" "$run")" != "$(normalize "$k" "$rec")" ]]; then
      printf '  %-24s = %-18s (recommended: %s)\n' "$k" "$run" "$rec"; found=true
      $DEBUG && where_set "$k"
    else
      matches=$((matches + 1)); dbg "match $k=$run"
    fi
  done
  local pct=0; (( total > 0 )) && pct=$(( matches * 100 / total ))
  echo "  ------------------------------------------------------------"
  echo "  Compliance: $matches of $total directives aligned (${pct}%)"
  ! $found
}

check_include_order() {
  # Drop-ins only take effect if sshd_config includes them BEFORE its own
  # directives (first value wins). Warn if not.
  if ! grep -qE '^[[:space:]]*Include[[:space:]]+.*sshd_config\.d' "$SSHD_MAIN" 2>/dev/null; then
    warn "$SSHD_MAIN has no 'Include $SSHD_DROPIN_DIR/*.conf' - the drop-in will be ignored."
    return 1
  fi
  local inc_line first_dir
  inc_line="$(grep -nE '^[[:space:]]*Include[[:space:]]+.*sshd_config\.d' "$SSHD_MAIN" | head -1 | cut -d: -f1)"
  first_dir="$(grep -nvE '^[[:space:]]*(#|$|Include)' "$SSHD_MAIN" | head -1 | cut -d: -f1)"
  if [[ -n "$first_dir" ]] && (( first_dir < inc_line )); then
    warn "$SSHD_MAIN sets directives (line $first_dir) before its Include (line $inc_line); those override the drop-in."
  fi
  local f
  for f in "$SSHD_DROPIN_DIR"/*.conf; do
    [[ -f "$f" && "$f" != "$HARDEN_FILE" ]] || continue
    if [[ "$(basename "$f")" < "$(basename "$HARDEN_FILE")" ]]; then
      warn "$(basename "$f") sorts before $(basename "$HARDEN_FILE") and wins on any shared directive."
    fi
  done
  return 0
}

cmd_verify() {
  require_root; ensure_sshd
  info "Verifying running sshd config against baseline ($SCRIPT_NAME $SCRIPT_VERSION)"
  check_include_order || true
  [[ -f "$LEGACY_HARDEN_FILE" && "$LEGACY_HARDEN_FILE" != "$HARDEN_FILE" ]] && \
    warn "Legacy $(basename "$LEGACY_HARDEN_FILE") present; 'deploy' will migrate it."
  echo
  echo "Differences from recommended baseline:"
  load_maps
  if print_differences; then ok "Fully compliant."; return 0; fi
  warn "Some directives deviate. Run '$SCRIPT_NAME deploy' to enforce (use --debug to see where each is set)."
  return 1
}

# --------------------------- Backup / rollback -------------------------------
LAST_SNAPSHOT=""
snapshot_config() {
  mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
  LAST_SNAPSHOT="$BACKUP_DIR/sshd-$(date +%Y%m%d-%H%M%S-%3N).tgz"
  [[ -e "$LAST_SNAPSHOT" ]] && LAST_SNAPSHOT="${LAST_SNAPSHOT%.tgz}-$$.tgz"
  tar -C "$SSH_DIR" -czf "$LAST_SNAPSHOT" "$(basename "$SSHD_MAIN")" "$(basename "$SSHD_DROPIN_DIR")" 2>/dev/null \
    || tar -C "$SSH_DIR" -czf "$LAST_SNAPSHOT" "$(basename "$SSHD_MAIN")"
  ok "Snapshot saved: $LAST_SNAPSHOT"
}

restore_files() { # snapshot -> put files back (no restart)
  local snap="$1"
  if grep -q "^$(basename "$SSHD_DROPIN_DIR")/" <<<"$(tar -tzf "$snap")"; then rm -rf "$SSHD_DROPIN_DIR"; fi
  tar -C "$SSH_DIR" -xzf "$snap"
}

prune_backups() {
  find "$BACKUP_DIR" -maxdepth 1 -type f -name 'sshd-*.tgz' -printf '%T@ %p\n' 2>/dev/null \
    | sort -rn | awk -v keep="$BACKUP_KEEP" 'NR>keep{print $2}' | xargs -r rm -f
}

write_restore_script() { # snapshot -> path of restore script
  local snap="$1" rs="$RUN_DIR/restore.sh"
  mkdir -p "$RUN_DIR"; chmod 700 "$RUN_DIR"
  cat >"$rs" <<EOF
#!/usr/bin/env bash
# Auto-generated by $SCRIPT_NAME: restore sshd config from snapshot.
set -u
logger -t ssh-user-toolkit "Restoring sshd config from $snap" 2>/dev/null || true
if grep -q '^$(basename "$SSHD_DROPIN_DIR")/' <<<"\$(tar -tzf "$snap")"; then rm -rf "$SSHD_DROPIN_DIR"; fi
tar -C "$SSH_DIR" -xzf "$snap"
if systemctl is-active --quiet ssh.socket 2>/dev/null; then systemctl daemon-reload; systemctl restart ssh.socket; fi
systemctl restart $(ssh_unit) 2>/dev/null || true
echo "\$(date '+%F %T') ROLLBACK restored $snap" >>"$LOG_FILE" 2>/dev/null || true
rm -f "$RUN_DIR/timer.pid"
EOF
  chmod 700 "$rs"; printf '%s' "$rs"
}

ROLLBACK_MODE=""
arm_rollback() { # snapshot
  local rs; rs="$(write_restore_script "$1")"
  if have_systemd && command -v systemd-run >/dev/null 2>&1; then
    systemctl stop ssh-user-toolkit-rollback.timer 2>/dev/null || true
    systemctl reset-failed ssh-user-toolkit-rollback.service 2>/dev/null || true
    systemd-run --quiet --unit=ssh-user-toolkit-rollback --on-active="${ROLLBACK_SECONDS}s" /bin/bash "$rs"
    ROLLBACK_MODE="systemd"
  else
    setsid nohup bash -c "sleep $ROLLBACK_SECONDS; bash '$rs'" >/dev/null 2>&1 &
    echo $! >"$RUN_DIR/timer.pid"; ROLLBACK_MODE="pid"
  fi
  warn "Auto-rollback armed: config reverts in ${ROLLBACK_SECONDS}s unless you confirm."
}

disarm_rollback() {
  case "$ROLLBACK_MODE" in
    systemd) systemctl stop ssh-user-toolkit-rollback.timer 2>/dev/null || true ;;
    pid) [[ -f "$RUN_DIR/timer.pid" ]] && kill "$(cat "$RUN_DIR/timer.pid")" 2>/dev/null; rm -f "$RUN_DIR/timer.pid" ;;
  esac
  ROLLBACK_MODE=""
  ok "Auto-rollback cancelled. New config kept."
}

cmd_rollback() {
  require_root
  local snap="${1:-}" i=1 files=()
  if [[ -z "$snap" ]]; then
    mapfile -t files < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'sshd-*.tgz' 2>/dev/null | sort -r)
    (( ${#files[@]} )) || die "No snapshots in $BACKUP_DIR."
    echo "Available snapshots (newest first):"
    for snap in "${files[@]}"; do printf '  %2d) %s\n' "$i" "$(basename "$snap")"; i=$((i + 1)); done
    read -rp "Restore which [1]: " i || i=1; i="${i:-1}"
    [[ "$i" =~ ^[0-9]+$ ]] && (( i >= 1 && i <= ${#files[@]} )) || die "Invalid choice."
    snap="${files[$((i - 1))]}"
  fi
  [[ -f "$snap" ]] || die "Snapshot not found: $snap"
  confirm "Restore $(basename "$snap") and restart sshd?" n || { info "Cancelled."; return 0; }
  local chosen; chosen="$WORK_DIR/restore.tgz"; cp -a "$snap" "$chosen"
  snapshot_config   # snapshot current state first, so rollback is reversible
  restore_files "$chosen"
  if ! validate_sshd; then
    warn "Restored config fails validation; putting the pre-rollback state back."
    restore_files "$LAST_SNAPSHOT"; die "Rollback aborted."
  fi
  restart_sshd
  ok "Restored $(basename "$snap") (previous state saved as $(basename "$LAST_SNAPSHOT"))."
}

# ------------------------------- Deploy --------------------------------------
lockout_guard() {
  local current_user members
  current_user="${SUDO_USER:-$(logname 2>/dev/null || true)}"
  if [[ -n "$current_user" && "$current_user" != "root" ]]; then
    if grep -qx "$SSH_GROUP" <<<"$(id -nG "$current_user" 2>/dev/null | tr ' ' '\n')"; then
      ok "Current user '$current_user' is in $SSH_GROUP."
    else
      warn "Current user '$current_user' is NOT in $SSH_GROUP; SSH logins for them will be refused."
      if confirm "Add '$current_user' to $SSH_GROUP now?" y; then usermod -aG "$SSH_GROUP" "$current_user"; ok "Added."; fi
    fi
  else
    warn "Running as root directly; PermitRootLogin will be set to 'no'."
  fi
  members="$(group_members_with_keys)"
  if [[ -z "$members" ]]; then
    err "No member of '$SSH_GROUP' has an authorized_keys file. With PasswordAuthentication no, NOBODY could log in."
    $FORCE || die "Refusing to deploy. Add a user with keys first ('$SCRIPT_NAME add-user'), or use --force."
    warn "--force given; continuing anyway."
  else
    ok "Members of $SSH_GROUP with keys: $(tr '\n' ' ' <<<"$members")"
  fi
}

cmd_deploy() {
  require_root; ensure_sshd
  info "Deploying hardening baseline to $HARDEN_FILE"
  check_include_order || { $FORCE || die "Fix the Include line first (or --force)."; }

  echo; echo "Current differences:"; load_maps
  if print_differences && [[ -f "$HARDEN_FILE" ]]; then
    ok "Already compliant; nothing to deploy."; return 0
  fi
  echo

  ensure_group "$SSH_GROUP"
  if ! $ASSUME_YES; then
    echo "Who should be allowed to SSH in? (group: $SSH_GROUP)"
    cmd_grant || true
  fi
  lockout_guard

  echo; echo "Proposed $HARDEN_FILE:"; echo "------------------------------------------------------------"
  generate_recommended_config | sed 's/^/  /'
  echo "------------------------------------------------------------"
  confirm "Write this config and restart sshd?" n || { info "Cancelled; nothing changed."; return 0; }

  snapshot_config
  local snap="$LAST_SNAPSHOT" tmp; tmp="$(mktmp)"
  generate_recommended_config >"$tmp"
  mkdir -p "$SSHD_DROPIN_DIR"
  install -m 0644 "$tmp" "$HARDEN_FILE"
  if [[ -f "$LEGACY_HARDEN_FILE" && "$LEGACY_HARDEN_FILE" != "$HARDEN_FILE" ]]; then
    rm -f "$LEGACY_HARDEN_FILE"; ok "Migrated legacy $(basename "$LEGACY_HARDEN_FILE") (AllowGroups merged; copy in snapshot)."
  fi

  if ! validate_sshd; then
    warn "Restoring snapshot because validation failed."
    restore_files "$snap"
    die "Deploy aborted; previous config restored (no restart was done)."
  fi

  if ! $NO_ROLLBACK && have_systemd; then arm_rollback "$snap"; fi
  restart_sshd
  $SSHD_RESTARTED && ok "sshd restarted with new config."

  if [[ -n "$ROLLBACK_MODE" ]]; then
    echo
    echo "${C_BLD}Open a NEW terminal and confirm you can still log in over SSH.${C_RST}"
    echo "Keep this session open. If you do nothing, the old config returns in ${ROLLBACK_SECONDS}s."
    local ans=""
    read -rt "$ROLLBACK_SECONDS" -p "Type KEEP once the new login works: " ans || true
    echo
    if [[ "$ans" == "KEEP" ]]; then disarm_rollback; else warn "Not confirmed; rollback timer left running."; return 1; fi
  fi

  prune_backups
  echo; echo "Re-verifying:"; load_maps
  if ! print_differences; then
    warn "Some directives still differ - another file or Match block sets them first:"
    local k
    for k in "${REC_KEYS[@]}"; do
      if [[ "$(normalize "$k" "${RUNMAP[$k]:-}")" != "$(normalize "$k" "${RECMAP[$k]}")" ]]; then echo "    $k"; where_set "$k"; fi
    done
  fi
}

# ---------------------------- Passphrases ------------------------------------
rand_below() { # uniform integer in [0, n) from /dev/urandom (rejection sampling)
  local n="$1" r limit
  limit=$(( (4294967296 / n) * n ))
  while :; do
    r="$(od -An -N4 -tu4 /dev/urandom | tr -d ' \n')"
    (( r < limit )) && { echo $(( r % n )); return; }
  done
}

validate_wordlist() { # file -> 0 if it looks like the EFF large list
  local f="$1"
  [[ -s "$f" ]] || return 1
  [[ "$(wc -l <"$f")" -eq 7776 ]] || return 1
  grep -qvE $'^[1-6]{5}\t[a-z-]+$' "$f" && return 1
  [[ "$(cut -f2 "$f" | sort -u | wc -l)" -eq 7776 ]] || return 1
  if [[ -n "$WORDLIST_SHA256" ]]; then
    [[ "$(sha256sum "$f" | awk '{print $1}')" == "$WORDLIST_SHA256" ]] || return 1
  fi
  return 0
}

ensure_wordlist() {
  if validate_wordlist "$WORDLIST_FILE"; then return 0; fi
  [[ -e "$WORDLIST_FILE" ]] && warn "Existing wordlist $WORDLIST_FILE failed validation; re-downloading."
  command -v curl >/dev/null 2>&1 || die "curl is required to download the wordlist (or set WORDLIST_FILE)."
  local dir tmp; dir="$(dirname "$WORDLIST_FILE")"
  mkdir -p "$dir"; chmod 755 "$dir"
  tmp="$(mktemp -p "$dir" .wordlist.XXXXXX)"; TMP_FILES+=("$tmp")
  info "Downloading EFF large wordlist..." >&2
  curl -fsSL --proto '=https' --tlsv1.2 "$WORDLIST_URL" -o "$tmp" || die "Wordlist download failed."
  validate_wordlist "$tmp" || die "Downloaded wordlist failed validation (expected 7776 diceware entries)."
  chmod 644 "$tmp"; mv -f "$tmp" "$WORDLIST_FILE"
  info "Wordlist saved: $WORDLIST_FILE (sha256 $(sha256sum "$WORDLIST_FILE" | awk '{print $1}'))" >&2
  info "Tip: pin it with WORDLIST_SHA256=<hash> to detect tampering." >&2
}

WORDS=()
load_words() { [[ ${#WORDS[@]} -gt 0 ]] || mapfile -t WORDS < <(cut -f2 "$WORDLIST_FILE"); }

capfirst() { printf '%s%s' "$(tr '[:lower:]' '[:upper:]' <<<"${1:0:1}")" "${1:1}"; }

GEN_ENTROPY=0
GEN_OUT=""
generate_passphrase() { # words delim profile -> sets GEN_OUT and GEN_ENTROPY (no subshell)
  local count="$1" delim="$2" profile="$3" req_cap=0 req_num=0 req_spec=0
  local specials='!@#$%*-_=+' i idx cap_any=0 add_num add_spec out bits
  [[ -n "$delim" ]] && specials="${specials//"$delim"/}"
  case "$profile" in
    PCI)  req_cap=1; req_num=1; req_spec=1 ;;
    DOD)  (( count < 8 )) && count=8; req_cap=1; req_num=1; req_spec=1 ;;
    NCSC) (( count < 4 )) && count=4 ;;
    NIST|*) : ;;
  esac
  ensure_wordlist; load_words
  local w=()
  for (( i = 0; i < count; i++ )); do w+=("${WORDS[$(rand_below ${#WORDS[@]})]}"); done
  for i in "${!w[@]}"; do
    if (( $(rand_below 2) )); then w[i]="$(capfirst "${w[i]}")"; cap_any=1; fi
  done
  (( req_cap && !cap_any )) && { idx=$(rand_below "$count"); w[idx]="$(capfirst "${w[idx]}")"; }
  if (( req_num )); then add_num=1; else add_num=$(rand_below 2); fi
  (( add_num )) && { idx=$(rand_below "$count"); w[idx]="${w[idx]}$(rand_below 10)"; }
  if (( req_spec )); then add_spec=1; else add_spec=$(rand_below 2); fi
  (( add_spec )) && { idx=$(rand_below "$count"); w[idx]="${w[idx]}${specials:$(rand_below ${#specials}):1}"; }
  out="${w[0]}"; for (( i = 1; i < count; i++ )); do out+="$delim${w[i]}"; done
  # Conservative entropy: words + per-word case bit + digit/symbol value+position
  # (+1 bit for the optional coin flip when not required).
  bits="$(awk -v c="$count" -v n="$add_num" -v s="$add_spec" -v rn="$req_num" -v rs="$req_spec" -v ns="${#specials}" 'BEGIN{
      e = c*log(7776)/log(2) + c
      if (n) e += log(10)/log(2) + log(c)/log(2) + (rn?0:1)
      if (s) e += log(ns)/log(2) + log(c)/log(2) + (rs?0:1)
      printf "%.1f", e }')"
  GEN_ENTROPY="$bits"
  GEN_OUT="$out"
}

cmd_genpass() {
  local count=6 delim="-" profile="NIST" num=1 quiet=false a
  while (( $# )); do
    a="$1"
    case "$a" in
      -w|--words) count="$2"; shift ;;
      -d|--delimiter) delim="$2"; shift ;;
      -p|--profile) profile="${2^^}"; shift ;;
      -n|--count) num="$2"; shift ;;
      -q|--quiet) quiet=true ;;
      -h|--help) usage; return 0 ;;
      *) # legacy positional args, any order: number=words, profile name, else delimiter
        if [[ "$a" =~ ^[0-9]+$ ]]; then count="$a"
        elif [[ "${a^^}" =~ ^(NIST|PCI|DOD|NCSC)$ ]]; then profile="${a^^}"
        else delim="$a"; fi ;;
    esac
    shift
  done
  [[ "$count" =~ ^[0-9]+$ ]] && (( count >= 3 && count <= 20 )) || die "Word count must be 3-20."
  [[ "$num" =~ ^[0-9]+$ ]] && (( num >= 1 && num <= 50 )) || die "Count must be 1-50."
  [[ "$profile" =~ ^(NIST|PCI|DOD|NCSC)$ ]] || die "Profile must be NIST, PCI, DOD or NCSC."
  local i
  case "$profile" in DOD) (( count < 8 )) && count=8 ;; NCSC) (( count < 4 )) && count=4 ;; esac
  if ! $quiet; then
    echo; echo "==============================="; echo "   Secure Passphrase Generator"; echo "==============================="
    echo "Profile: $profile   Words: $count   Separator: '$delim'"
  fi
  for (( i = 0; i < num; i++ )); do
    generate_passphrase "$count" "$delim" "$profile"
    if $quiet; then printf '%s\n' "$GEN_OUT"; else printf '  %s   (~%s bits)\n' "$GEN_OUT" "$GEN_ENTROPY"; fi
  done
  $quiet || echo
}

# ------------------------------ Add user -------------------------------------
read_keys_into() { # dest-file ; reads from stdin, validates, dedupes, appends
  local dest="$1" line nadd=0 bad=0 t
  t="$(mktmp)"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -z "${line// /}" || "$line" =~ ^[[:space:]]*# ]] && continue
    if ssh-keygen -l -f /dev/stdin <<<"$line" >/dev/null 2>&1; then
      if grep -qxF "$line" "$dest" "$t" 2>/dev/null; then info "Duplicate key skipped"; continue; fi
      printf '%s\n' "$line" >>"$t"; nadd=$((nadd + 1))
      info "Key OK: $(ssh-keygen -l -f /dev/stdin <<<"$line" 2>/dev/null)"
    else
      bad=$((bad + 1)); warn "Rejected invalid key line: ${line:0:40}..."
    fi
  done
  cat "$t" >>"$dest"
  KEYS_ADDED=$nadd
  (( bad == 0 )) || warn "$bad invalid line(s) ignored."
}

cmd_add_user() {
  require_root
  local username="" sudo_choice="" key_file="" gh_user="" shared=true pw_mode="" a
  while (( $# )); do
    a="$1"
    case "$a" in
      -u|--user) username="$2"; shift ;;
      --sudo) sudo_choice=y ;;
      --no-sudo) sudo_choice=n ;;
      --key-file) key_file="$2"; shift ;;
      --github) gh_user="$2"; shift ;;
      --no-shared) shared=false ;;
      --password) pw_mode="$2"; shift ;;
      *) die "Unknown add-user option: $a" ;;
    esac
    shift
  done

  [[ -n "$username" ]] || read -rp "New username: " username
  valid_username "$username" || die "Invalid username '$username' (lowercase, start with letter/_, max 32)."

  ensure_group "$SSH_GROUP"
  local created=false
  if id "$username" &>/dev/null; then
    info "User '$username' already exists; updating groups and keys."
  else
    if [[ -f /etc/debian_version ]] && command -v adduser >/dev/null 2>&1; then
      adduser --disabled-password --gecos "" --shell /bin/bash "$username" >/dev/null
    else
      useradd -m -s /bin/bash "$username"
    fi
    created=true; ok "Created user '$username'."
  fi

  # Password (only used for sudo/console; SSH is key-only)
  if $created || [[ -n "$pw_mode" ]]; then
    if [[ -z "$pw_mode" ]]; then
      echo "Password (for sudo/console; SSH stays key-only):"
      echo "  1) generate a passphrase (default)   2) type one   3) none (locked)"
      read -rp "Choice [1]: " a || a=1
      case "${a:-1}" in 2) pw_mode=prompt ;; 3) pw_mode=none ;; *) pw_mode=generate ;; esac
    fi
    case "$pw_mode" in
      generate)
        local pass; generate_passphrase 6 "-" NIST; pass="$GEN_OUT"; GEN_OUT=""
        chpasswd <<<"$username:$pass"
        echo; echo "${C_BLD}Password for $username (shown once - store it now):${C_RST} $pass"; echo
        unset pass
        _log_file "INFO password generated for $username (not logged)" ;;
      prompt) passwd "$username" ;;
      none) passwd -l "$username" >/dev/null; warn "Password locked: sudo will not work unless NOPASSWD is configured." ;;
      *) die "--password must be generate|prompt|none" ;;
    esac
  fi

  # Groups
  local admin; admin="$(admin_group)"
  if [[ -z "$sudo_choice" ]]; then confirm "Grant sudo access to $username?" n && sudo_choice=y || sudo_choice=n; fi
  if [[ "$sudo_choice" == y ]]; then
    [[ -n "$admin" ]] || die "Neither 'sudo' nor 'wheel' group exists."
    usermod -aG "$admin" "$username"; ok "Added $username to $admin."
  fi
  local groups="$SSH_GROUP"
  if $shared; then ensure_group "$SHARED_GROUP"; groups+=",$SHARED_GROUP"; fi
  usermod -aG "$groups" "$username"; ok "Added $username to: ${groups//,/ }"

  # SSH keys (appended, validated, de-duplicated - never overwrites)
  local home ssh_dir ak pgroup
  home="$(user_home "$username")"; [[ -d "$home" ]] || die "Home directory for $username not found."
  pgroup="$(id -gn "$username")"
  ssh_dir="$home/.ssh"; ak="$ssh_dir/authorized_keys"
  install -d -m 700 -o "$username" -g "$pgroup" "$ssh_dir"
  [[ -f "$ak" ]] || install -m 600 -o "$username" -g "$pgroup" /dev/null "$ak"
  KEYS_ADDED=0
  if [[ -n "$key_file" ]]; then
    [[ -r "$key_file" ]] || die "Cannot read $key_file"
    read_keys_into "$ak" <"$key_file"
  elif [[ -n "$gh_user" ]]; then
    info "Fetching https://github.com/$gh_user.keys"
    local k; k="$(mktmp)"
    curl -fsSL --proto '=https' "https://github.com/$gh_user.keys" -o "$k" || die "Could not fetch GitHub keys for $gh_user."
    read_keys_into "$ak" <"$k"
  else
    echo "Paste SSH public key(s) for $username, then press Ctrl+D (empty = skip):"
    read_keys_into "$ak"
  fi
  chown "$username:$pgroup" "$ak"; chmod 600 "$ak"
  if (( KEYS_ADDED > 0 )); then ok "$KEYS_ADDED key(s) added to $ak"
  elif [[ -s "$ak" ]]; then info "No new keys; existing authorized_keys kept."
  else warn "$username has NO SSH keys and cannot log in over SSH yet."; fi

  # Make sure the hardening file (if present) allows SSH_GROUP
  ensure_sshd
  if [[ -f "$HARDEN_FILE" ]]; then
    if ! grep -qw "$SSH_GROUP" <<<"$(awk 'tolower($1)=="allowgroups"' "$HARDEN_FILE")"; then
      if grep -qiE '^[[:space:]]*AllowGroups' "$HARDEN_FILE"; then
        sed -i -E "s/^([[:space:]]*AllowGroups.*)$/\1 $SSH_GROUP/I" "$HARDEN_FILE"
      else
        echo "AllowGroups $SSH_GROUP" >>"$HARDEN_FILE"
      fi
      validate_sshd && reload_sshd && ok "AllowGroups updated and sshd reloaded."
    fi
  else
    info "No $HARDEN_FILE yet - run '$SCRIPT_NAME deploy' to enforce the baseline."
  fi
  ok "User '$username' ready."
}

# ------------------------------- Menu / CLI ----------------------------------
usage() {
  cat <<EOF
$SCRIPT_NAME $SCRIPT_VERSION  -  $SCRIPT_AUTHOR

Usage: $SCRIPT_NAME [command] [options]
  (no command on a terminal opens the menu)

Commands:
  verify   [--debug]                  Read-only compliance check (exit 1 if non-compliant)
  deploy   [--yes] [--no-rollback] [--force] [--debug]
                                      Write $(basename "$HARDEN_FILE"), restart sshd, auto-rollback
  add-user [-u NAME] [--sudo|--no-sudo] [--key-file F | --github USER]
           [--no-shared] [--password generate|prompt|none]
  grant    [user1,user2]              Add existing users to '$SSH_GROUP'
  genpass  [-w WORDS] [-d DELIM] [-p NIST|PCI|DOD|NCSC] [-n COUNT] [-q]
           (legacy: genpass 8 _ PCI  - positional, any order)
  rollback [snapshot.tgz]             Restore a config snapshot from $BACKUP_DIR
  cleanup                             Disk cleanup (backups, package cache, journal)
  menu | version | help

Environment overrides: HARDEN_FILE SSH_GROUP SHARED_GROUP SSH_PORT ROLLBACK_SECONDS
  BACKUP_DIR BACKUP_KEEP LOG_FILE WORDLIST_FILE WORDLIST_SHA256 DISK_WARN_PCT
EOF
}

menu() {
  local c
  while true; do
    echo
    echo "${C_BLD}=== $SCRIPT_NAME v$SCRIPT_VERSION ===${C_RST}"
    check_disk
    cat <<EOF
  1) Verify SSH compliance (read-only)
  2) Deploy hardening baseline
  3) Add a new user
  4) Grant SSH access to existing users
  5) Generate passphrase(s)
  6) Roll back to a previous SSH config
  7) Disk cleanup$($DISK_LOW && printf '   %s<-- recommended%s' "$C_RED" "$C_RST")
  8) Help / version
  0) Exit
EOF
    read -rp "Choose: " c || exit 0
    case "$c" in
      1) cmd_verify || true ;;
      2) cmd_deploy || true ;;
      3) cmd_add_user || true ;;
      4) cmd_grant || true ;;
      5) cmd_genpass -n 3 || true ;;
      6) cmd_rollback || true ;;
      7) cmd_cleanup || true ;;
      8) usage ;;
      0|q|Q) exit 0 ;;
      *) echo "Invalid choice." ;;
    esac
  done
}

validate_env() {
  local p
  for p in $SSH_PORT; do
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 )) || die "SSH_PORT '$p' is not a valid port."
  done
  [[ "$ROLLBACK_SECONDS" =~ ^[0-9]+$ ]] && (( ROLLBACK_SECONDS >= 30 )) || die "ROLLBACK_SECONDS must be >= 30."
  [[ "$DISK_WARN_PCT" =~ ^[0-9]+$ ]] || die "DISK_WARN_PCT must be a number."
  valid_username "$SSH_GROUP" || die "SSH_GROUP '$SSH_GROUP' is not a valid group name."
}

main() {
  validate_env
  local cmd="${1:-}"
  [[ $# -gt 0 ]] && shift
  # global flags may appear anywhere after the command
  local rest=() a
  for a in "$@"; do
    case "$a" in
      --debug) DEBUG=true ;;
      --yes|-y) ASSUME_YES=true ;;
      --no-rollback) NO_ROLLBACK=true ;;
      --force) FORCE=true ;;
      *) rest+=("$a") ;;
    esac
  done
  if (( ${#rest[@]} )); then set -- "${rest[@]}"; else set --; fi

  case "$cmd" in
    "")       if [[ -t 0 ]]; then require_root; menu; else cmd_verify; fi ;;
    menu)     require_root; menu ;;
    verify|--verify) check_disk; cmd_verify ;;
    deploy|--deploy) check_disk; cmd_deploy ;;
    add-user|adduser) check_disk; cmd_add_user "$@" ;;
    grant)    cmd_grant "$@" ;;
    genpass|password) cmd_genpass "$@" ;;
    rollback) cmd_rollback "$@" ;;
    cleanup)  cmd_cleanup ;;
    --debug)  DEBUG=true; cmd_verify ;;
    version|--version|-v) echo "$SCRIPT_NAME $SCRIPT_VERSION  ($SCRIPT_AUTHOR)" ;;
    help|--help|-h) usage ;;
    *) err "Unknown command: $cmd"; usage; exit 2 ;;
  esac
}

main "$@"
