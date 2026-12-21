#!/usr/bin/env bash
# =============================================================================
#  keepnotes-installer.sh
#  Installer and lifecycle manager for keepnotes: a self-hosted Google Keep (notes, checklists, colours,
#  labels, pin/archive/trash, images, reminders by web push / ntfy / Gotify / email, sharing between users,
#  Google Takeout import). Two containers: the keepnotes web app, and a Chromium "browser" container on a
#  virtual screen that saves readable copies of the pages linked in notes; admins watch it and sign in to
#  sites through noVNC in the web UI (Docker)
#
#  Version   : SCRIPT_VERSION below is the authoritative version string
#  Changelog : CHANGELOG.md (per-version history)
#  Docs      : README.md
#  Author    : netgeek1 & Claude (Anthropic)
#
#  Usage     : sudo ./keepnotes-installer.sh              interactive menu
#              sudo ./keepnotes-installer.sh --install    full install / reconfigure
#              sudo ./keepnotes-installer.sh --help       all CLI flags
#
#  Requires  : bash 4.4+, Ubuntu or Debian (amd64/arm64), root (re-execs via sudo)
#              Self-contained: the app source (Dockerfile + app/ + browser/) is embedded at the
#              end of this file. Docker and other prerequisites are installed when missing.
#  License   : MIT
# =============================================================================
set -Eeuo pipefail
umask 022

readonly SCRIPT_VERSION="1.0.0"
readonly SCRIPT_NAME="keepnotes-installer"
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"
readonly SCRIPT_DIR

# -----------------------------------------------------------------------------
# PATHS (overridable via environment for testing; normal use leaves these alone)
# -----------------------------------------------------------------------------
KN_CONF_DIR="${KN_CONF_DIR:-/etc/keepnotes}"
KN_STATE_DIR="${KN_STATE_DIR:-/var/lib/keepnotes-installer}"
KN_LOG_DIR="${KN_LOG_DIR:-/var/log/keepnotes}"
KN_INSTALL_BIN="${KN_INSTALL_BIN:-/usr/local/sbin/keepnotes}"
KN_LOCK_FILE="${KN_LOCK_FILE:-/run/keepnotes-installer.lock}"

CONF_FILE="$KN_CONF_DIR/keepnotes.conf"
SECRETS_FILE="$KN_CONF_DIR/secrets.enc"
KEY_FILE="$KN_CONF_DIR/.secrets.key"
LOG_KEEP=20

readonly PROJECT_NAME="keepnotes"
readonly CONTAINER_PORT=8080
readonly PAYLOAD_MARK="__KN_PAYLOAD__"
readonly PAYLOAD_END="__KN_PAYLOAD_END__"   # payload sits in a never-executed heredoc (shellcheck-clean)
# Pinned default. Override with --set BASE_IMAGE ...
readonly DEFAULT_BASE_IMAGE="python:3.13-slim-bookworm"
readonly DEFAULT_BROWSER_BASE_IMAGE="debian:bookworm-slim"
# docker-dashboard integration (custom app folder); its own config may move STACKS_DIR
DD_CONF_FILE="${DD_CONF_FILE:-/etc/docker-dashboard/dashboard.conf}"

# -----------------------------------------------------------------------------
# CONFIG MODEL (host/container settings -> $CONF_FILE). Notes, users, images and saved pages live in the
# app's data volume (DATA_DIR/app); the browser profile (site sign-ins) in DATA_DIR/browser.
# -----------------------------------------------------------------------------
CONF_KEYS=( INSTALL_DIR DATA_DIR BACKUP_DIR BACKUP_KEEP BACKUP_SCHEDULE BIND_ADDRESS HOST_PORT CONTAINER_NAME IMAGE_NAME
            BASE_IMAGE BUILD_NETWORK
            BROWSER_PROFILE BROWSER_BASE_IMAGE BROWSER_MEM_LIMIT TIMEZONE AUTH_USER COOKIE_SECURE SERVICE_USER SERVICE_UID SERVICE_GID
            RESTART_POLICY MEM_LIMIT LOG_MAX_SIZE LOG_MAX_FILE SECRETS_BACKEND BACKUP_FORMAT BACKUP_PASSPHRASE_FILE
            DASHBOARD_LINK DASHBOARD_SUBDOMAIN )
declare -A CFG=()
declare -A CONF_HELP=(
    [INSTALL_DIR]="Build context + compose file location"
    [DATA_DIR]="Persistent data: app/ (notes database, images, saved pages, logs) + browser/ (browser profile); service account only"
    [BACKUP_DIR]="Where --backup writes archives"
    [BACKUP_KEEP]="Backup archives to keep (oldest pruned)"
    [BACKUP_SCHEDULE]="Daily automatic backup at HH:MM (host time; BACKUP_FORMAT decides host or portable), or off"
    [BIND_ADDRESS]="Host address to publish on (0.0.0.0 = all, or one IP; 127.0.0.1 behind a reverse proxy)"
    [HOST_PORT]="Host TCP port for the web UI (HTTP)"
    [CONTAINER_NAME]="Docker container name"
    [IMAGE_NAME]="Local image name (tag = app version)"
    [BASE_IMAGE]="Python base image (pin by tag or @sha256 digest)"
    [BUILD_NETWORK]="docker build network: default or host (host helps behind a local proxy)"
    [BROWSER_PROFILE]="disk | memory: where the browser keeps its profile (disk keeps your site sign-ins across restarts; memory forgets them)"
    [BROWSER_BASE_IMAGE]="Base image of the browser container (Debian with chromium; pin by tag or @sha256 digest)"
    [BROWSER_MEM_LIMIT]="Browser container memory limit, e.g. 2g (empty = none)"
    [TIMEZONE]="Container timezone (log times)"
    [AUTH_USER]="First admin account, created on first start (password kept in the vault; --password resets it in the app too)"
    [COOKIE_SECURE]="yes | no: mark the sign-in cookie Secure (yes when you only reach keepnotes over HTTPS, e.g. behind docker-dashboard)"
    [SERVICE_USER]="Service account the container runs as (nologin, not in docker group)"
    [SERVICE_UID]="Fixed UID for a new service account (empty = system-assigned)"
    [SERVICE_GID]="Fixed GID for a new service account (empty = system-assigned)"
    [RESTART_POLICY]="unless-stopped | always | on-failure | no"
    [MEM_LIMIT]="App container memory limit, e.g. 384m (empty = none)"
    [LOG_MAX_SIZE]="docker json-file log size before rotation, e.g. 10m"
    [LOG_MAX_FILE]="docker log files to keep"
    [SECRETS_BACKEND]="auto | systemd-creds | openssl (vault for the first admin password and the app's encryption key)"
    [BACKUP_FORMAT]="host (restores on this host) | portable (passphrase-encrypted, restores on any host)"
    [BACKUP_PASSPHRASE_FILE]="Root-only file holding the portable-backup passphrase, for unattended backups (empty = ask)"
    [DASHBOARD_LINK]="auto | yes | no: add a docker-dashboard custom-app entry (name, card, wildcard cert) when it is installed"
    [DASHBOARD_SUBDOMAIN]="docker-dashboard name for the web UI (-> https://<name>.<domain>)"
)

# -----------------------------------------------------------------------------
# SECRETS MODEL (encrypted -> $SECRETS_FILE)
# -----------------------------------------------------------------------------
SECRET_KEYS=( AUTH_PASS APP_KEY )   # APP_KEY signs sessions and encrypts the secrets the app stores (SMTP, ntfy/Gotify tokens, push key)
declare -A SECRETS=()
SECRETS_LOADED=0
CONFIG_LOADED=0

# -----------------------------------------------------------------------------
# RUNTIME STATE
# -----------------------------------------------------------------------------
DRY_RUN=0
ASSUME_YES=0
CONFIRM_KEYWORD=""
BACKUP_FORMAT_OPT=""        # --portable / --host-bound override BACKUP_FORMAT
PASSPHRASE_FILE_OPT=""      # --passphrase-file
SOURCE_OVERRIDE=""
SRC_DIR="" SRC_KIND="" PAYLOAD_TMP=""
COMPOSE_QUIET=0
LOG_FILE=""
REAL_USER="${SUDO_USER:-root}"
PUID="" PGID=""
APP_VERSION=""

# -----------------------------------------------------------------------------
# COLORS / LOGGING
# -----------------------------------------------------------------------------
if [[ -t 1 ]]; then
    R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; C=$'\e[36m'; B=$'\e[1m'; D=$'\e[2m'; NC=$'\e[0m'
else
    R=""; G=""; Y=""; C=""; B=""; D=""; NC=""
fi

_log_file() {
    [[ -n "$LOG_FILE" ]] || return 0
    printf '[%s] [%-6s] %s\n' "$(date '+%F %T')" "$1" "$2" >>"$LOG_FILE" 2>/dev/null || true
}
log_info()  { printf '  %s\n' "$*"; _log_file INFO "$*"; }
log_ok()    { printf '  %s[ OK ]%s %s\n' "$G" "$NC" "$*"; _log_file OK "$*"; }
log_warn()  { printf '  %s[WARN]%s %s\n' "$Y" "$NC" "$*" >&2; _log_file WARN "$*"; }
log_error() { printf '  %s[FAIL]%s %s\n' "$R" "$NC" "$*" >&2; _log_file ERROR "$*"; }
log_step()  { printf '\n%s==>%s %s%s%s\n' "$C" "$NC" "$B" "$*" "$NC"; _log_file STEP "$*"; }
die()       { log_error "$*"; exit 1; }

on_err() {
    local rc=$?
    _log_file ERROR "rc=$rc line=${BASH_LINENO[0]} cmd=${BASH_COMMAND}"
    printf '  %s[FAIL]%s rc=%s at line %s: %s\n' "$R" "$NC" "$rc" "${BASH_LINENO[0]}" "$BASH_COMMAND" >&2
}
trap on_err ERR
cleanup_tmp() { [[ -n "$PAYLOAD_TMP" && -d "$PAYLOAD_TMP" ]] && rm -rf -- "$PAYLOAD_TMP"; return 0; }
trap cleanup_tmp EXIT

init_logging() {
    mkdir -p "$KN_LOG_DIR"
    chmod 750 "$KN_LOG_DIR"
    LOG_FILE="$KN_LOG_DIR/installer-$(date +%F_%H-%M-%S).log"
    : >"$LOG_FILE"
    chmod 640 "$LOG_FILE"
    local old
    while IFS= read -r old; do rm -f -- "$old"; done < <(ls -1t "$KN_LOG_DIR"/installer-*.log 2>/dev/null | tail -n +$((LOG_KEEP + 1)))
}

# -----------------------------------------------------------------------------
# GENERIC HELPERS
# -----------------------------------------------------------------------------
is_tty() { [[ -t 0 ]]; }

# run CMD...  -- execute (or print in dry-run). Never pass secrets as arguments.
run() {
    if (( DRY_RUN )); then
        printf '  %s[dry-run]%s %s\n' "$D" "$NC" "$*"
        _log_file DRYRUN "$*"
        return 0
    fi
    _log_file RUN "$*"
    "$@"
}

# run_logged CMD...  -- like run, but also tees command output into the run log
run_logged() {
    if (( DRY_RUN )); then run "$@"; return 0; fi
    _log_file RUN "$*"
    if [[ -n "$LOG_FILE" ]]; then
        "$@" 2>&1 | tee -a "$LOG_FILE"
    else
        "$@"
    fi
}

# write_file PATH MODE OWNER:GROUP  (content on stdin), atomic
write_file() {
    local path=$1 mode=$2 owner=$3 tmp
    if (( DRY_RUN )); then
        cat >/dev/null
        printf '  %s[dry-run]%s write %s (mode %s, %s)\n' "$D" "$NC" "$path" "$mode" "$owner"
        _log_file DRYRUN "write $path"
        return 0
    fi
    mkdir -p "$(dirname "$path")"
    tmp=$(mktemp "$(dirname "$path")/.kn-tmp.XXXXXX")
    cat >"$tmp"
    chmod "$mode" "$tmp"
    chown "$owner" "$tmp"
    mv -f "$tmp" "$path"
    _log_file WRITE "$path"
}

# ask VAR "Prompt" "default"
ask() {
    local __var=$1 __prompt=$2 __def=${3-} __in=""
    if (( ASSUME_YES )) || ! is_tty; then printf -v "$__var" '%s' "$__def"; return 0; fi
    read -rp "  ${__prompt} [${__def}]: " __in || true
    printf -v "$__var" '%s' "${__in:-$__def}"
}

# ask_secret VAR "Prompt"  -- hidden, confirmed; empty input returns empty
ask_secret() {
    local __var=$1 __prompt=$2 __a="" __b=""
    if ! is_tty; then printf -v "$__var" '%s' ""; return 0; fi
    while :; do
        read -rsp "  ${__prompt}: " __a || true; echo
        if [[ -z "$__a" ]]; then printf -v "$__var" '%s' ""; return 0; fi
        read -rsp "  Confirm: " __b || true; echo
        [[ "$__a" == "$__b" ]] && break
        log_warn "Entries did not match, try again (Enter on an empty prompt skips)."
    done
    printf -v "$__var" '%s' "$__a"
}

# confirm "Question" [y|n]  -- --yes / no TTY returns the default answer
confirm() {
    local q=$1 def=${2:-n} a=""
    if (( ASSUME_YES )) || ! is_tty; then [[ $def == y ]]; return; fi
    if [[ $def == y ]]; then read -rp "  $q [Y/n]: " a || true; else read -rp "  $q [y/N]: " a || true; fi
    a=${a:-$def}
    [[ ${a,,} == y* ]]
}

# confirm_typed KEYWORD  -- destructive-action gate. CLI: --confirm KEYWORD
confirm_typed() {
    local kw=$1 a=""
    if [[ -n "$CONFIRM_KEYWORD" ]]; then [[ "$CONFIRM_KEYWORD" == "$kw" ]]; return; fi
    is_tty || { log_error "Non-interactive: pass --confirm $kw to proceed."; return 1; }
    read -rp "  Type ${B}${kw}${NC} to proceed (anything else cancels): " a || true
    [[ "$a" == "$kw" ]]
}

pause() { is_tty && { read -rp "  Press Enter to continue..." _ || true; }; return 0; }

in_list() { local n=$1; shift; local x; for x in "$@"; do [[ "$x" == "$n" ]] && return 0; done; return 1; }

# safe_path PATH -- refuse to rm -rf system or top-level paths
safe_path() {
    local p=${1%/}
    [[ "$p" == /* ]] || return 1
    case "$p" in
        ""|/|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/media|/mnt|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var|/var/lib|/var/log) return 1 ;;
    esac
    [[ "$p" =~ ^/home/[^/]+$ ]] && return 1
    [[ "$p" == *..* ]] && return 1
    [[ $(tr -cd '/' <<<"$p" | wc -c) -ge 2 ]]
}

# -----------------------------------------------------------------------------
# VALIDATORS
# -----------------------------------------------------------------------------
valid_abs_path() { [[ "$1" == /* && "$1" != *..* && "$1" != *" "* && "$1" != *'$'* && "$1" != *'"'* ]]; }
valid_port()     { [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
valid_ipv4()     {
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o; for o in "${BASH_REMATCH[@]:1}"; do (( 10#$o <= 255 )) || return 1; done
}
valid_bind()     { valid_ipv4 "$1" || [[ "$1" =~ ^[0-9A-Fa-f:]+$ && "$1" == *:* ]]; }
valid_name()     { [[ "$1" =~ ^[a-z0-9][a-z0-9_.-]{0,62}$ ]]; }
valid_user()     { [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,30}$ ]]; }
valid_webuser()  { [[ -z "$1" || "$1" =~ ^[A-Za-z0-9_.@-]{1,64}$ ]]; }
valid_id()       { [[ -z "$1" ]] || { [[ "$1" =~ ^[0-9]{1,6}$ ]] && (( 10#$1 >= 100 && 10#$1 < 65534 )); }; }
valid_uint()     { [[ "$1" =~ ^[0-9]{1,4}$ ]] && (( 10#$1 >= 1 )); }
valid_size()     { [[ "$1" =~ ^[0-9]{1,6}[kmg]$ ]]; }
valid_memlimit() { [[ -z "$1" ]] || valid_size "$1"; }
valid_image()    { [[ "$1" =~ ^[a-z0-9][a-z0-9._/:-]*(@sha256:[0-9a-f]{64})?$ && "$1" != *'$'* ]]; }
valid_tz()       { [[ "$1" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+){0,2}$ ]]; }

# validate_key KEY VALUE -> 0 if valid
validate_key() {
    local k=$1 v=$2
    case "$k" in
        INSTALL_DIR|DATA_DIR|BACKUP_DIR) valid_abs_path "$v" && safe_path "$v" ;;
        BACKUP_KEEP|LOG_MAX_FILE)        valid_uint "$v" ;;
        BACKUP_SCHEDULE)                 [[ "$v" == off || "$v" =~ ^([01]?[0-9]|2[0-3]):[0-5][0-9]$ ]] ;;
        BIND_ADDRESS)                    valid_bind "$v" ;;
        HOST_PORT)                       valid_port "$v" ;;
        CONTAINER_NAME|IMAGE_NAME)       valid_name "$v" ;;
        BASE_IMAGE|BROWSER_BASE_IMAGE)   valid_image "$v" ;;
        BROWSER_MEM_LIMIT)               valid_memlimit "$v" ;;
        BROWSER_PROFILE)                 in_list "$v" memory disk ;;
        DASHBOARD_LINK)                  in_list "$v" auto yes no ;;
        DASHBOARD_SUBDOMAIN)             [[ "$v" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]] ;;
        BUILD_NETWORK)                   in_list "$v" default host ;;
        TIMEZONE)                        valid_tz "$v" ;;
        AUTH_USER)                       [[ -n "$v" ]] && valid_webuser "$v" ;;
        COOKIE_SECURE)                   in_list "$v" yes no ;;
        SERVICE_USER)                    valid_user "$v" ;;
        SERVICE_UID|SERVICE_GID)         valid_id "$v" ;;
        RESTART_POLICY)                  in_list "$v" unless-stopped always on-failure no ;;
        MEM_LIMIT)                       valid_memlimit "$v" ;;
        LOG_MAX_SIZE)                    valid_size "$v" ;;
        SECRETS_BACKEND)                 in_list "$v" auto systemd-creds openssl ;;
        BACKUP_FORMAT)                   in_list "$v" host portable ;;
        BACKUP_PASSPHRASE_FILE)          [[ -z "$v" ]] || valid_abs_path "$v" ;;
        *) return 1 ;;
    esac
}

# -----------------------------------------------------------------------------
# DETECTION
# -----------------------------------------------------------------------------
detect_timezone() {
    local tz=""
    tz=$(timedatectl show -p Timezone --value 2>/dev/null || true)
    [[ -z "$tz" && -f /etc/timezone ]] && tz=$(head -n1 /etc/timezone)
    [[ -z "$tz" && -L /etc/localtime ]] && tz=$(readlink /etc/localtime | sed 's#.*/zoneinfo/##')
    valid_tz "${tz:-}" && printf '%s' "$tz" || printf 'UTC'
}

detect_ip() {
    local a=""
    command -v ip >/dev/null 2>&1 && a=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}' || true)
    [[ -z "$a" ]] && a=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
    printf '%s' "$a"
}

have_docker() { command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; }
docker_up()   { have_docker && docker info >/dev/null 2>&1; }

# -----------------------------------------------------------------------------
# CONFIG
# -----------------------------------------------------------------------------
conf_quote()   { local v=$1; printf "'%s'" "${v//"'"/"'\\''"}"; }
conf_unquote() {
    local v=$1
    if [[ "$v" == \'*\' ]]; then
        v=${v:1:${#v}-2}
        v=${v//"'\\''"/"'"}
    fi
    printf '%s' "$v"
}

set_default_config() {
    CFG=(
        [INSTALL_DIR]="/opt/keepnotes"
        [DATA_DIR]="/opt/keepnotes/data"
        [BACKUP_DIR]="/var/backups/keepnotes"
        [BACKUP_KEEP]="10"
        [BACKUP_SCHEDULE]="off"
        [BIND_ADDRESS]="0.0.0.0"
        [HOST_PORT]="8095"
        [CONTAINER_NAME]="keepnotes"
        [IMAGE_NAME]="keepnotes"
        [BASE_IMAGE]="$DEFAULT_BASE_IMAGE"
        [BUILD_NETWORK]="default"
        [BROWSER_PROFILE]="disk"
        [BROWSER_BASE_IMAGE]="$DEFAULT_BROWSER_BASE_IMAGE"
        [BROWSER_MEM_LIMIT]="2g"
        [TIMEZONE]="$(detect_timezone)"
        [AUTH_USER]="admin"
        [COOKIE_SECURE]="no"
        [SERVICE_USER]="keepnotes"
        [SERVICE_UID]=""
        [SERVICE_GID]=""
        [RESTART_POLICY]="unless-stopped"
        [MEM_LIMIT]="512m"
        [LOG_MAX_SIZE]="10m"
        [LOG_MAX_FILE]="3"
        [SECRETS_BACKEND]="auto"
        [BACKUP_FORMAT]="host"
        [BACKUP_PASSPHRASE_FILE]=""
        [DASHBOARD_LINK]="auto"
        [DASHBOARD_SUBDOMAIN]="notes"
    )
}

load_config() {
    set_default_config
    if [[ -f "$CONF_FILE" ]]; then
        local line k v
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
            k=${BASH_REMATCH[1]}; v=$(conf_unquote "${BASH_REMATCH[2]}")
            if in_list "$k" "${CONF_KEYS[@]}"; then
                if validate_key "$k" "$v"; then CFG[$k]=$v
                else log_warn "Ignoring invalid $k='$v' in $CONF_FILE (using '${CFG[$k]}')"; fi
            fi
        done <"$CONF_FILE"
    fi
    CONFIG_LOADED=1
}
ensure_config() { (( CONFIG_LOADED )) || load_config; }

save_config() {
    local k
    {
        printf '# %s settings -- written by %s v%s on %s\n' "$PROJECT_NAME" "$SCRIPT_NAME" "$SCRIPT_VERSION" "$(date '+%F %T')"
        printf '# Edit with the menu (Settings) or: %s --set KEY VALUE\n' "$(basename "$KN_INSTALL_BIN")"
        for k in "${CONF_KEYS[@]}"; do printf '%s=%s\n' "$k" "$(conf_quote "${CFG[$k]}")"; done
    } | write_file "$CONF_FILE" 600 root:root
    log_ok "Settings saved: $CONF_FILE"
}

set_conf_value() {   # set_conf_value KEY VALUE  (validates)
    local k=$1 v=$2
    in_list "$k" "${CONF_KEYS[@]}" || die "Unknown setting '$k'. Valid keys: ${CONF_KEYS[*]}"
    validate_key "$k" "$v" || die "Invalid value for $k: '$v' (${CONF_HELP[$k]})"
    CFG[$k]=$v
}

show_config() {
    ensure_config
    local k
    printf '\n  %sContainer / host settings%s (%s)\n' "$B" "$NC" "$CONF_FILE"
    for k in "${CONF_KEYS[@]}"; do
        printf '    %-22s %-34s %s%s%s\n' "$k" "${CFG[$k]:-(empty)}" "$D" "${CONF_HELP[$k]}" "$NC"
    done
}

# -----------------------------------------------------------------------------
# SECRETS VAULT (first admin password, app key)
# -----------------------------------------------------------------------------
systemd_version() { systemctl --version 2>/dev/null | awk 'NR==1 {print $2+0}'; }

secrets_backend_resolve() {
    local b=${CFG[SECRETS_BACKEND]:-auto} v
    if [[ "$b" == auto ]]; then
        b=openssl
        if command -v systemd-creds >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
            v=$(systemd_version); [[ "${v:-0}" -ge 250 ]] && b=systemd-creds
        fi
    fi
    printf '%s' "$b"
}

ensure_keyfile() {
    [[ -s "$KEY_FILE" ]] && return 0
    ( umask 077; openssl rand -base64 48 | tr -d '\n' >"$KEY_FILE" )
    chmod 400 "$KEY_FILE"
    log_info "Created local secrets key $KEY_FILE (root-only)."
}

# secrets_encrypt_to BACKEND OUTFILE  (plaintext payload on stdin; never touches disk unencrypted)
secrets_encrypt_to() {
    local backend=$1 out=$2 tmp
    mkdir -p "$(dirname "$out")"; chmod 700 "$(dirname "$out")"
    tmp=$(mktemp "$(dirname "$out")/.secrets.XXXXXX")
    {
        printf '# keepnotes-secrets v1 backend=%s\n' "$backend"
        case "$backend" in
            systemd-creds) systemd-creds encrypt --name=keepnotes-secrets - - ;;
            openssl)       ensure_keyfile
                           openssl enc -aes-256-cbc -pbkdf2 -iter 250000 -salt -a -pass "file:$KEY_FILE" ;;
            *)             return 1 ;;
        esac
    } >"$tmp" || { rm -f "$tmp"; return 1; }
    chmod 600 "$tmp"
    mv -f "$tmp" "$out"
}

secrets_decrypt() {
    local hdr backend
    hdr=$(head -n1 "$SECRETS_FILE")
    [[ "$hdr" == "# keepnotes-secrets v1 backend="* ]] || return 1
    backend=${hdr##*backend=}
    case "$backend" in
        systemd-creds) tail -n +2 "$SECRETS_FILE" | systemd-creds decrypt --name=keepnotes-secrets - - ;;
        openssl)       tail -n +2 "$SECRETS_FILE" | openssl enc -d -aes-256-cbc -pbkdf2 -iter 250000 -a -pass "file:$KEY_FILE" ;;
        *)             return 1 ;;
    esac
}

secrets_file_backend() { head -n1 "$SECRETS_FILE" 2>/dev/null | sed -n 's/.*backend=//p'; }

load_secrets() {
    (( SECRETS_LOADED )) && return 0
    SECRETS=()
    if [[ -f "$SECRETS_FILE" ]]; then
        local payload line k
        payload=$(secrets_decrypt) || die "Cannot decrypt $SECRETS_FILE (backend: $(secrets_file_backend)). Was the host key / TPM changed?"
        while IFS= read -r line; do
            [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
            k=${BASH_REMATCH[1]}
            in_list "$k" "${SECRET_KEYS[@]}" || continue
            SECRETS[$k]=$(printf '%s' "${BASH_REMATCH[2]}" | base64 -d)
        done <<<"$payload"
    fi
    SECRETS_LOADED=1
}

save_secrets() {
    local k payload="" backend
    if (( DRY_RUN )); then log_info "[dry-run] would save encrypted secrets to $SECRETS_FILE"; return 0; fi
    backend=$(secrets_backend_resolve)
    for k in "${!SECRETS[@]}"; do
        payload+="$k=$(printf '%s' "${SECRETS[$k]}" | base64 -w0)"$'\n'
    done
    printf '%s' "$payload" | secrets_encrypt_to "$backend" "$SECRETS_FILE" \
        || die "Encrypting secrets with backend '$backend' failed."
    log_ok "Secrets saved encrypted ($backend): $SECRETS_FILE"
}

# secrets_init  -- APP_KEY (app encryption key) always; a login user also needs a password in the vault
secrets_init() {
    load_secrets
    local changed=0 pw=""
    if [[ -z "${SECRETS[APP_KEY]:-}" ]]; then
        if (( DRY_RUN )); then log_info "[dry-run] would generate the app encryption key"
        else
            SECRETS[APP_KEY]=$(openssl rand -base64 48 | tr -d '\n'); changed=1
            log_ok "Generated the app encryption key (kept in the vault; it encrypts the API keys you enter in the web UI)"
        fi
    fi
    if [[ -z "${CFG[AUTH_USER]}" ]]; then
        log_warn "Web UI login is OFF (AUTH_USER empty). Anyone who can reach port ${CFG[HOST_PORT]} can read everyone's notes."
    elif [[ -z "${SECRETS[AUTH_PASS]:-}" ]]; then
        if (( DRY_RUN )); then log_info "[dry-run] would generate an admin password for '${CFG[AUTH_USER]}'"
        else
            pw=$(openssl rand -base64 18 | tr -d '\n/+=' | cut -c1-16)
            SECRETS[AUTH_PASS]=$pw; changed=1
        fi
    else
        log_ok "Admin '${CFG[AUTH_USER]}': password present in the vault ($(secrets_file_backend))"
    fi
    (( changed )) && save_secrets
    if [[ -n "$pw" ]]; then
        printf '%s\n' "$pw" | write_file "$KN_CONF_DIR/initial-web-password" 600 root:root
        log_ok "Generated the admin password for '${CFG[AUTH_USER]}': ${B}${pw}${NC}"
        log_info "Also saved to $KN_CONF_DIR/initial-web-password (root-only). Change it with menu 2 > 3 or --password, then delete that file."
    fi
    return 0
}

# set_web_password  -- prompt (or stdin with --yes) for a new admin password
set_web_password() {
    ensure_config
    [[ -n "${CFG[AUTH_USER]}" ]] || die "Set a login user first (menu 2 > 3, or --set AUTH_USER name)."
    load_secrets
    local pw=""
    if is_tty && (( ! ASSUME_YES )); then
        while [[ ${#pw} -lt 8 ]]; do
            ask_secret pw "New password for ${CFG[AUTH_USER]} (8+ chars, Enter = generate one)"
            [[ -z "$pw" ]] && break
            [[ ${#pw} -lt 8 ]] && log_warn "Too short."
        done
    elif ! is_tty; then
        IFS= read -r pw || true
    fi
    if [[ -z "$pw" ]]; then
        pw=$(openssl rand -base64 18 | tr -d '\n/+=' | cut -c1-16)
        log_ok "Generated password: ${B}${pw}${NC}"
    fi
    SECRETS[AUTH_PASS]=$pw
    save_secrets
    run rm -f -- "$KN_CONF_DIR/initial-web-password"
    # the app keeps its own (hashed) passwords: set it there too when it is running
    if (( ! DRY_RUN )) && docker_up && is_running; then
        if printf '%s\n' "$pw" | docker exec -i "${CFG[CONTAINER_NAME]}" python3 /app/app.py set-password "${CFG[AUTH_USER]}" --admin >/dev/null; then
            log_ok "Password for '${CFG[AUTH_USER]}' set in keepnotes (and in the vault)."
        else
            log_warn "Saved in the vault, but the app did not accept it; check --logs."
        fi
    else
        log_ok "Admin password saved in the vault; keepnotes uses it when it creates the account on first start."
        log_info "Already installed? Start it, then run --password again to change the password inside the app."
    fi
}

secrets_rekey() {
    load_secrets
    [[ -f "$SECRETS_FILE" ]] || die "No vault to re-encrypt yet."
    save_secrets
}

# -----------------------------------------------------------------------------
# PREFLIGHT / DOCKER ENGINE  (same approach as docker-base-install.sh)
# -----------------------------------------------------------------------------
OS_ID="" OS_CODENAME=""
detect_os() {
    [[ -f /etc/os-release ]] || die "Cannot identify OS (/etc/os-release missing)."
    local id like
    id=$(. /etc/os-release; printf '%s' "${ID:-}")
    like=$(. /etc/os-release; printf '%s' "${ID_LIKE:-}")
    OS_CODENAME=$(. /etc/os-release; printf '%s' "${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}")
    case "$id" in
        ubuntu|debian) OS_ID=$id ;;
        *) if [[ "$like" == *ubuntu* ]]; then OS_ID=ubuntu
           elif [[ "$like" == *debian* ]]; then OS_ID=debian
           else die "Unsupported OS '$id'. Ubuntu or Debian required."; fi ;;
    esac
    [[ -n "$OS_CODENAME" ]] || die "Cannot determine release codename."
}

preflight() {
    log_step "Preflight checks"
    ensure_config
    (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )) || die "bash 4.4+ required."
    detect_os
    local arch; arch=$(dpkg --print-architecture)
    [[ "$arch" == amd64 || "$arch" == arm64 ]] || die "Unsupported architecture: $arch"
    log_ok "OS: $OS_ID $OS_CODENAME ($arch)"
    ensure_prereqs
    init_source
    log_ok "Source: $SRC_KIND ($SRC_DIR, app v$(app_version_of "$SRC_DIR"))"
}

# tool -> Debian/Ubuntu package that provides it
declare -A PREREQ_PKG=(
    [curl]=curl [tar]=tar [gzip]=gzip [openssl]=openssl [ip]=iproute2 [awk]=gawk [sed]=sed
    [base64]=coreutils [sha256sum]=coreutils [flock]=util-linux [find]=findutils [getent]=libc-bin
    [useradd]=passwd [groupadd]=passwd [dpkg]=dpkg
)

ensure_prereqs() {
    local -a pkgs=() missing=() t
    for t in "${!PREREQ_PKG[@]}"; do
        command -v "$t" >/dev/null 2>&1 || { missing+=("$t"); in_list "${PREREQ_PKG[$t]}" "${pkgs[@]}" || pkgs+=("${PREREQ_PKG[$t]}"); }
    done
    [[ -s /etc/ssl/certs/ca-certificates.crt ]] || { missing+=(ca-certificates); pkgs+=(ca-certificates); }
    if (( ${#pkgs[@]} )); then
        log_warn "Missing prerequisites: ${missing[*]} -> installing: ${pkgs[*]}"
        run_logged apt-get update
        DEBIAN_FRONTEND=noninteractive run_logged apt-get install -y --no-install-recommends "${pkgs[@]}"
        log_ok "Prerequisites installed"
    else
        log_ok "Prerequisites present (curl, openssl, iproute2, gawk, coreutils, util-linux, ...)"
    fi
}

install_docker() {
    log_step "Docker Engine"
    if have_docker; then
        log_ok "Docker present: $(docker --version | sed 's/Docker version //') / compose $(docker compose version --short 2>/dev/null)"
        if ! docker buildx version >/dev/null 2>&1 && dpkg -s docker-ce >/dev/null 2>&1; then
            log_info "Adding docker-buildx-plugin (BuildKit builder)"
            DEBIAN_FRONTEND=noninteractive run_logged apt-get install -y docker-buildx-plugin
        fi
    else
        log_info "Docker Engine + compose plugin not found; installing Docker CE from download.docker.com"
        local -a conflicts=() p
        for p in docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc; do
            dpkg -s "$p" >/dev/null 2>&1 && conflicts+=("$p")
        done
        if (( ${#conflicts[@]} )); then
            log_warn "Conflicting distro packages installed: ${conflicts[*]}"
            confirm "Remove them so Docker CE can be installed?" y || die "Cannot continue with conflicting packages."
            run_logged apt-get remove -y "${conflicts[@]}"
        fi
        run_logged apt-get update
        run_logged apt-get install -y ca-certificates curl
        run install -m 0755 -d /etc/apt/keyrings
        run curl -fsSL "https://download.docker.com/linux/$OS_ID/gpg" -o /etc/apt/keyrings/docker.asc
        run chmod a+r /etc/apt/keyrings/docker.asc
        printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/%s %s stable\n' \
            "$(dpkg --print-architecture)" "$OS_ID" "$OS_CODENAME" \
            | write_file /etc/apt/sources.list.d/docker.list 644 root:root
        run_logged apt-get update
        DEBIAN_FRONTEND=noninteractive run_logged apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
        log_ok "Docker CE installed"
    fi
    (( DRY_RUN )) && return 0
    if ! docker_up; then
        log_info "Starting the Docker daemon"
        systemctl enable --now docker >/dev/null 2>&1 || service docker start >/dev/null 2>&1 || true
        local i; for (( i = 0; i < 20; i++ )); do docker_up && break; sleep 1; done
    fi
    docker_up || die "Docker daemon is not running (systemctl status docker; journalctl -u docker)."
    log_ok "Docker daemon running ($(docker info -f '{{.ServerVersion}}' 2>/dev/null))"
}

# -----------------------------------------------------------------------------
# SERVICE ACCOUNT
# -----------------------------------------------------------------------------
ensure_service_account() {
    log_step "Service account"
    local u=${CFG[SERVICE_USER]} uid=${CFG[SERVICE_UID]} gid=${CFG[SERVICE_GID]}
    if id "$u" >/dev/null 2>&1; then
        log_ok "Account '$u' exists (uid $(id -u "$u"), gid $(id -g "$u"))"
    else
        local -a gargs=(--system) uargs=(--system --no-create-home --home-dir /nonexistent
                                          --shell /usr/sbin/nologin --comment "keepnotes service account")
        [[ -n "$gid" ]] && gargs+=(--gid "$gid")
        [[ -n "$uid" ]] && uargs+=(--uid "$uid")
        getent group "$u" >/dev/null || run groupadd "${gargs[@]}" "$u"
        run useradd "${uargs[@]}" --gid "$u" "$u"
        log_ok "Created system account '$u' (nologin, no home, not in docker group)"
    fi
    if grep -qx docker <<<"$(id -nG "$u" 2>/dev/null | tr ' ' '\n')"; then
        log_warn "'$u' is in the docker group; that grants root-equivalent access. Remove with: gpasswd -d $u docker"
    fi
    resolve_ids
}

resolve_ids() {
    local u=${CFG[SERVICE_USER]}
    if id "$u" >/dev/null 2>&1; then
        PUID=$(id -u "$u"); PGID=$(id -g "$u")
    else
        PUID=${CFG[SERVICE_UID]:-10001}; PGID=${CFG[SERVICE_GID]:-10001}   # dry-run / not created yet
    fi
}

# -----------------------------------------------------------------------------
# SOURCE (Dockerfile + app/ from the repo checkout, installed copy under INSTALL_DIR/src)
# -----------------------------------------------------------------------------
is_source_dir() { [[ -f "$1/Dockerfile" && -f "$1/app/app.py" && -f "$1/app/static/index.html" && -f "$1/browser/Dockerfile" && -f "$1/browser/start.sh" ]]; }

# Embedded source: the end of this file holds "__KN_PAYLOAD__ app=X sha256=Y" followed by a
# base64 tar.gz of Dockerfile + app/ + browser/ (+ docs). --build-standalone regenerates it.
payload_header() { grep -m1 "^${PAYLOAD_MARK} " "$SCRIPT_PATH" 2>/dev/null || true; }
has_payload()    { [[ -n "$(payload_header)" ]]; }
payload_field()  { payload_header | tr ' ' '\n' | sed -n "s/^$1=//p"; }
payload_b64()    { awk -v m="$PAYLOAD_MARK " -v e="$PAYLOAD_END" '$0 == e {exit} f {print} index($0, m) == 1 {f = 1}' "$SCRIPT_PATH"; }
script_body()    { awk -v h=": <<'$PAYLOAD_END'" -v m="$PAYLOAD_MARK " '$0 == h || index($0, m) == 1 {exit} {print}' "$1"; }

# extract_payload DIR  -- verify and unpack the embedded source into DIR
extract_payload() {
    local d=$1 sum
    mkdir -p "$d"
    payload_b64 | base64 -d >"$d/.payload.tgz" || return 1
    sum=$(sha256sum "$d/.payload.tgz" | cut -d' ' -f1)
    [[ "$sum" == "$(payload_field sha256)" ]] || { log_error "Embedded source is corrupt (sha256 $sum != $(payload_field sha256))."; return 1; }
    tar -xzf "$d/.payload.tgz" -C "$d" --no-same-owner
    rm -f "$d/.payload.tgz"
    is_source_dir "$d"
}

# init_source  -- sets SRC_DIR/SRC_KIND (call directly, not in $(...))
#   order: --source DIR, repository checkout next to this script, embedded copy, installed copy
init_source() {
    [[ -n "$SRC_DIR" ]] && return 0
    ensure_config
    if [[ -n "$SOURCE_OVERRIDE" ]]; then
        is_source_dir "$SOURCE_OVERRIDE" || die "--source $SOURCE_OVERRIDE has no Dockerfile + app/app.py + app/static/index.html + browser/Dockerfile + browser/start.sh"
        SRC_DIR=$(readlink -f "$SOURCE_OVERRIDE"); SRC_KIND="--source"; return 0
    fi
    if is_source_dir "$SCRIPT_DIR"; then SRC_DIR=$SCRIPT_DIR; SRC_KIND="checkout"; return 0; fi
    if has_payload; then
        PAYLOAD_TMP=$(mktemp -d "${TMPDIR:-/tmp}/kn-src.XXXXXX")
        extract_payload "$PAYLOAD_TMP" || die "Could not unpack the embedded source from $SCRIPT_PATH."
        SRC_DIR=$PAYLOAD_TMP; SRC_KIND="embedded"; return 0
    fi
    if is_source_dir "${CFG[INSTALL_DIR]}/src"; then SRC_DIR="${CFG[INSTALL_DIR]}/src"; SRC_KIND="installed"; return 0; fi
    die "No app source: this copy of the installer has no embedded source and no Dockerfile + app/ + browser/ next to it. Use the release installer or pass --source DIR."
}

# build_standalone OUT  -- write a self-contained installer (this script + embedded source)
build_standalone() {
    local out=$1 tmp sum ver
    init_source
    ver=$(app_version_of "$SRC_DIR")
    tmp=$(mktemp -d)
    local -a items=(Dockerfile app browser) f
    for f in .dockerignore README.md QUICKSTART.md CHANGELOG.md LICENSE; do [[ -e "$SRC_DIR/$f" ]] && items+=("$f"); done
    tar -C "$SRC_DIR" --exclude=__pycache__ --exclude='*.pyc' --sort=name --mtime='2000-01-01 00:00Z' \
        --owner=0 --group=0 --numeric-owner -cf - "${items[@]}" | gzip -9n >"$tmp/p.tgz"
    sum=$(sha256sum "$tmp/p.tgz" | cut -d' ' -f1)
    {
        script_body "$SCRIPT_PATH"
        printf ": <<'%s'\n" "$PAYLOAD_END"
        printf '%s app=%s sha256=%s\n' "$PAYLOAD_MARK" "$ver" "$sum"
        base64 -w 76 "$tmp/p.tgz"
        printf '%s\n' "$PAYLOAD_END"
    } >"$tmp/out.sh"
    chmod 755 "$tmp/out.sh"
    bash -n "$tmp/out.sh" || { rm -rf "$tmp"; die "Generated installer failed a syntax check."; }
    mv -f "$tmp/out.sh" "$out"
    rm -rf "$tmp"
    log_ok "Wrote $out (installer v$SCRIPT_VERSION + app v$ver from $SRC_KIND $SRC_DIR, $(du -h "$out" | cut -f1))"
}

app_version_of() { sed -n 's/^__version__ = "\([0-9][0-9.]*\)".*/\1/p' "$1/app/app.py" | head -n1; }

sync_source() {
    log_step "Build context"
    local src dst=${CFG[INSTALL_DIR]}/src
    init_source; src=$SRC_DIR
    APP_VERSION=$(app_version_of "$src")
    [[ "$APP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Cannot read __version__ from $src/app/app.py"
    if [[ "$src" == "$(readlink -f "$dst" 2>/dev/null || true)" ]]; then
        log_ok "Using installed source $dst (app v$APP_VERSION)"
        return 0
    fi
    run mkdir -p "$dst"
    run rm -rf "$dst/app.new"
    run cp -a "$src/app" "$dst/app.new"
    run find "$dst/app.new" -name __pycache__ -type d -prune -exec rm -rf {} +
    # The embedded source has fixed timestamps (reproducible installer). docker build's context sync treats a file
    # with the same size and mtime as unchanged, so give the copy fresh mtimes or a same-length edit is missed.
    run find "$dst/app.new" -exec touch -m {} +
    run rm -rf "$dst/app"
    run mv "$dst/app.new" "$dst/app"
    run cp -f "$src/Dockerfile" "$dst/Dockerfile"
    run install -d -m 0755 "$dst/browser"
    run install -m 0644 "$src/browser/Dockerfile" "$dst/browser/Dockerfile"
    run install -m 0644 "$src/browser/start.sh" "$dst/browser/start.sh"
    [[ -f "$src/.dockerignore" ]] && run cp -f "$src/.dockerignore" "$dst/.dockerignore"
    local f; for f in README.md QUICKSTART.md CHANGELOG.md LICENSE; do [[ -f "$src/$f" ]] && run cp -f "$src/$f" "$dst/$f"; done
    log_ok "Copied app v$APP_VERSION from $src to $dst"
}

install_self() {
    [[ "$SCRIPT_PATH" == "$KN_INSTALL_BIN" ]] && return 0
    run install -m 0755 "$SCRIPT_PATH" "$KN_INSTALL_BIN"
    run cp -f "$SCRIPT_PATH" "${CFG[INSTALL_DIR]}/src/$(basename "$SCRIPT_PATH")"
    log_ok "Installer available as $KN_INSTALL_BIN"
}

current_app_version() {
    [[ -n "$APP_VERSION" ]] && { printf '%s' "$APP_VERSION"; return 0; }
    if [[ -n "$SRC_DIR" ]]; then app_version_of "$SRC_DIR"; return 0; fi
    local d
    for d in "$SOURCE_OVERRIDE" "$SCRIPT_DIR" "${CFG[INSTALL_DIR]}/src"; do
        [[ -n "$d" ]] && is_source_dir "$d" && { app_version_of "$d"; return 0; }
    done
    has_payload && { payload_field app; return 0; }
    printf unknown
}

# -----------------------------------------------------------------------------
# COMPOSE
# -----------------------------------------------------------------------------
compose_file() { printf '%s/docker-compose.yml' "${CFG[INSTALL_DIR]}"; }
image_ref()    { printf '%s:%s' "${CFG[IMAGE_NAME]}" "$(current_app_version)"; }
browser_image_ref() { printf '%s-browser:%s' "${CFG[IMAGE_NAME]}" "$(current_app_version)"; }
browser_on()   { return 0; }   # the browser container is part of the app

port_spec() {
    local b=${CFG[BIND_ADDRESS]}
    [[ "$b" == *:* ]] && b="[$b]"
    printf '%s:%s:%s' "$b" "${CFG[HOST_PORT]}" "$CONTAINER_PORT"
}

browser_container() { printf '%s-browser' "${CFG[CONTAINER_NAME]}"; }

render_compose() {
    resolve_ids
    cat <<EOF
# Generated by $SCRIPT_NAME v$SCRIPT_VERSION -- do not edit; change settings with the installer.
# The first admin password and the app encryption key are injected by the installer at start time
# and never written here.
name: $PROJECT_NAME

services:
  app:
    image: "$(image_ref)"
    pull_policy: never          # built locally by the installer (--apply / --rebuild)
    container_name: "${CFG[CONTAINER_NAME]}"
    user: "$PUID:$PGID"
    restart: "${CFG[RESTART_POLICY]}"
    init: true
    read_only: true
    tmpfs:
      - "/tmp:size=64m,mode=1777"
    cap_drop: ["ALL"]
    security_opt: ["no-new-privileges:true"]
    environment:
      TZ: "${CFG[TIMEZONE]}"
      DISK_WARN_PCT: "${DISK_WARN_PCT:-10}"
      KN_ADMIN_USER: "${CFG[AUTH_USER]}"
      KN_COOKIE_SECURE: "$([[ "${CFG[COOKIE_SECURE]}" == yes ]] && echo 1 || echo 0)"
      KN_SECRET_KEY: "\${KN_SECRET_KEY:?start with $SCRIPT_NAME (it injects the app encryption key)}"
EOF
    if browser_on; then
        printf '      KN_BROWSER_CDP: "http://browser:9223"\n      KN_BROWSER_VNC_HOST: "browser"\n'
    fi
    printf '      KN_ADMIN_PASS: "${KN_ADMIN_PASS:?start with %s (it injects the first admin password)}"\n' "$SCRIPT_NAME"
    cat <<EOF
    ports:
      - "$(port_spec)"
    volumes:
      - "${CFG[DATA_DIR]}/app:/data"
EOF
    [[ -n "${CFG[MEM_LIMIT]}" ]] && printf '    mem_limit: "%s"\n' "${CFG[MEM_LIMIT]}"
    cat <<EOF
    logging:
      driver: json-file
      options:
        max-size: "${CFG[LOG_MAX_SIZE]}"
        max-file: "${CFG[LOG_MAX_FILE]}"
EOF
    browser_on || return 0
    cat <<EOF

  browser:
    image: "$(browser_image_ref)"
    pull_policy: never          # built locally by the installer
    container_name: "$(browser_container)"
    user: "$PUID:$PGID"
    restart: "${CFG[RESTART_POLICY]}"
    init: true
    read_only: true
    # nothing published: noVNC, VNC and DevTools are reachable only by the app on this compose network
    shm_size: "1g"
    cap_drop: ["ALL"]
    security_opt: ["no-new-privileges:true"]
    environment:
      TZ: "${CFG[TIMEZONE]}"
      HOME: "/tmp/home"
EOF
    if [[ "${CFG[BROWSER_PROFILE]}" == disk ]]; then
        cat <<EOF
      PROFILE_DIR: "/profile"
    tmpfs:
      - "/tmp:size=512m,mode=1777"
    volumes:
      - "${CFG[DATA_DIR]}/browser:/profile"
EOF
    else
        cat <<EOF
      PROFILE_DIR: "/tmp/profile"
    tmpfs:
      - "/tmp:size=1g,mode=1777"
EOF
    fi
    [[ -n "${CFG[BROWSER_MEM_LIMIT]}" ]] && printf '    mem_limit: "%s"\n' "${CFG[BROWSER_MEM_LIMIT]}"
    cat <<EOF
    logging:
      driver: json-file
      options:
        max-size: "${CFG[LOG_MAX_SIZE]}"
        max-file: "${CFG[LOG_MAX_FILE]}"
EOF
}

write_compose() {
    render_compose | write_file "$(compose_file)" 644 root:root
    log_ok "Compose file: $(compose_file)"
}

# compose_run ARGS...  -- docker compose for this project; admin password + app key injected via the environment
compose_run() {
    local f; f=$(compose_file)
    # dry-run first: in a dry-run install the compose file was only "written" (printed), so it doesn't exist yet
    if (( DRY_RUN )); then run docker compose -f "$f" -p "$PROJECT_NAME" "$@"; return 0; fi
    [[ -f "$f" ]] || die "No compose file yet ($f). Run --install or --apply first."
    local -a g=(-f "$f" -p "$PROJECT_NAME")
    (( COMPOSE_QUIET )) && g=(--progress quiet "${g[@]}")
    _log_file RUN "docker compose ${g[*]} $*"
    load_secrets
    [[ -n "${SECRETS[APP_KEY]:-}" ]] || die "App encryption key missing from the vault (run --install or --apply)."
    [[ -n "${SECRETS[AUTH_PASS]:-}" ]] || die "Admin password missing from the vault (run --password or --install)."
    KN_SECRET_KEY="${SECRETS[APP_KEY]}" KN_ADMIN_PASS="${SECRETS[AUTH_PASS]}" docker compose "${g[@]}" "$@"
}

container_state() {
    local v; v=$(docker inspect -f '{{.State.Status}}' "${CFG[CONTAINER_NAME]}" 2>/dev/null | tr -d '[:space:]') || v=""
    printf '%s' "${v:-absent}"
}
container_health() {
    local v; v=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}}' "${CFG[CONTAINER_NAME]}" 2>/dev/null | tr -d '[:space:]') || v=""
    printf '%s' "${v:-absent}"
}
is_running() { [[ "$(container_state)" == running ]]; }

wait_healthy() {
    (( DRY_RUN )) && return 0
    local i h
    for (( i = 0; i < 45; i++ )); do
        h=$(container_health)
        case "$h" in
            healthy)   log_ok "Container healthy"; return 0 ;;
            unhealthy) break ;;
        esac
        [[ "$(container_state)" =~ ^(exited|dead|absent)$ ]] && break
        sleep 2
    done
    log_error "Container did not become healthy (state $(container_state), health $(container_health)). Last log lines:"
    docker logs --tail 25 "${CFG[CONTAINER_NAME]}" 2>&1 | sed 's/^/    /' >&2 || true
    return 1
}

# -----------------------------------------------------------------------------
# STACK
# -----------------------------------------------------------------------------
ensure_dirs() {
    log_step "Folders"
    resolve_ids
    run install -d -m 0755 -o root -g root "${CFG[INSTALL_DIR]}"
    run install -d -m 0700 -o "$PUID" -g "$PGID" "${CFG[DATA_DIR]}"
    run install -d -m 0700 -o "$PUID" -g "$PGID" "${CFG[DATA_DIR]}/app"
    if [[ "${CFG[BROWSER_PROFILE]}" == disk ]]; then
        run install -d -m 0700 -o "$PUID" -g "$PGID" "${CFG[DATA_DIR]}/browser"
    fi
    # The data dir must belong to the service account (e.g. after a UID change)
    if [[ -d "${CFG[DATA_DIR]}" ]] && [[ -n "$(find "${CFG[DATA_DIR]}" ! -uid "$PUID" -print -quit 2>/dev/null)" ]]; then
        run chown -R "$PUID:$PGID" "${CFG[DATA_DIR]}"
        log_info "Re-owned ${CFG[DATA_DIR]} to $PUID:$PGID"
    fi
    run install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    log_ok "Install ${CFG[INSTALL_DIR]}  data ${CFG[DATA_DIR]}/{app,browser} (${PUID}:${PGID}, 0700)  backups ${CFG[BACKUP_DIR]}"
}

# build_cmd [nocache]  -- prints the docker build argv, one per line
build_cmd() {
    local -a a=(docker build -t "$(image_ref)"
                --build-arg "BASE_IMAGE=${CFG[BASE_IMAGE]}"
                --build-arg "APP_VERSION=$(current_app_version)"
                --label "com.netgeek1.keepnotes.installer=$SCRIPT_VERSION")
    [[ "${CFG[BUILD_NETWORK]}" != default ]] && a+=(--network "${CFG[BUILD_NETWORK]}")
    [[ "${1:-}" == nocache ]] && a+=(--no-cache --pull)
    a+=("${CFG[INSTALL_DIR]}/src")
    printf '%s\n' "${a[@]}"
}

# browser_build_cmd [nocache]  -- docker build argv for the browser image, one per line
browser_build_cmd() {
    local -a a=(docker build -t "$(browser_image_ref)"
                --build-arg "BROWSER_BASE_IMAGE=${CFG[BROWSER_BASE_IMAGE]}"
                --build-arg "APP_VERSION=$(current_app_version)"
                --label "com.netgeek1.keepnotes.installer=$SCRIPT_VERSION")
    [[ "${CFG[BUILD_NETWORK]}" != default ]] && a+=(--network "${CFG[BUILD_NETWORK]}")
    [[ "${1:-}" == nocache ]] && a+=(--no-cache --pull)
    a+=("${CFG[INSTALL_DIR]}/src/browser")
    printf '%s\n' "${a[@]}"
}

stack_build() {   # stack_build [nocache]
    (( DRY_RUN )) || disk_guard
    log_step "Build image $(image_ref)"
    local -a cmd; mapfile -t cmd < <(build_cmd "${1:-}")
    run_logged "${cmd[@]}"
    log_ok "Image $(image_ref) built (base ${CFG[BASE_IMAGE]})"
    if browser_on; then
        log_step "Build image $(browser_image_ref)"
        mapfile -t cmd < <(browser_build_cmd "${1:-}")
        run_logged "${cmd[@]}"
        log_ok "Image $(browser_image_ref) built (base ${CFG[BROWSER_BASE_IMAGE]}, Debian's chromium)"
    fi
    prune_old_images
}

# prune_old_images -- each build tags its images with the version (keepnotes:1.0.0, keepnotes-browser:1.0.0),
# so older versions would pile up after updates. Removes every image labelled by this installer except the
# current version's, and any image a container (running or stopped) still uses; then the untagged ones. Images other
# projects use are never touched.
prune_old_images() {
    local keep_a keep_b used ref n=0 kept=0 out freed
    keep_a=$(image_ref); keep_b=$(browser_image_ref)
    used=$(docker ps -a --format '{{.Image}}' 2>/dev/null | sort -u) || used=""
    while read -r ref; do
        [[ -z "$ref" || "$ref" == "$keep_a" || "$ref" == "$keep_b" ]] && continue
        if grep -qxF "$ref" <<<"$used"; then kept=$((kept + 1)); continue; fi
        if (( DRY_RUN )); then log_info "[dry-run] docker rmi $ref"; continue; fi
        if docker rmi "$ref" >/dev/null 2>&1; then n=$((n + 1)); else kept=$((kept + 1)); fi
    done < <(docker images --filter "label=com.netgeek1.keepnotes.installer" \
                 --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -v ':<none>$' | sort -u)
    (( DRY_RUN )) && { log_info "[dry-run] docker image prune --filter dangling=true --filter label=com.netgeek1.keepnotes.installer"; return 0; }
    out=$(docker image prune -f --filter dangling=true --filter label=com.netgeek1.keepnotes.installer 2>&1) || {
        log_warn "Could not remove untagged keepnotes images: $out"; }
    freed=$(grep -i 'reclaimed space' <<<"$out" | sed 's/.*: *//')
    log_ok "Old keepnotes images removed: $n older version tag(s)${freed:+, untagged ones freed $freed}; kept the current ($(current_app_version))${kept:+ and $kept a container still uses}"
}

# disk_low_list -- one line per filesystem (data folder, install folder, Docker's root) with 10% or less free:
# "<mount> <avail> <size> <pct free>". DISK_WARN_PCT overrides 10.
DISK_WARN_PCT=${DISK_WARN_PCT:-10}
disk_paths() {
    local droot; droot=$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || true)
    printf '%s\n' "${CFG[DATA_DIR]}" "${CFG[INSTALL_DIR]}" "${droot:-/var/lib/docker}" /
}
disk_low_list() {
    local p
    for p in $(disk_paths); do
        while [[ ! -e "$p" && "$p" != / ]]; do p=$(dirname "$p"); done
        df -P -k "$p" 2>/dev/null | awk 'NR==2'
    done | awk -v w="$DISK_WARN_PCT" '!seen[$6]++ && $2 > 0 {
        free = $4 * 100 / $2
        if (free <= w) printf "%s %.1fG %.1fG %.0f\n", $6, $4/1048576, $2/1048576, free }'
}

# disk_banner -- red warning under the menu header when a filesystem is low
disk_banner() {
    local low; low=$(disk_low_list) || true
    [[ -z "$low" ]] && return 0
    printf '\n  %s!! LOW DISK SPACE !!%s\n' "$R" "$NC"
    while read -r mnt avail size pct; do
        printf '  %s%s: %s free of %s (%s%%)%s\n' "$R" "$mnt" "$avail" "$size" "$pct" "$NC"
    done <<<"$low"
    printf '  Saving settings, builds and updates fail on a full disk. Press %sK%s for disk use and cleanup.\n' "$B" "$NC"
}

# disk_guard -- before a build: warn on low space; refuse below 3 GB free on Docker's disk (a build needs ~2 GB)
disk_guard() {
    local low; low=$(disk_low_list) || true
    [[ -z "$low" ]] && return 0
    log_warn "Low disk space: $(tr '\n' ';' <<<"$low" | sed 's/;$//')  (mount avail size %free). Run --disk."
    local droot avail_k; droot=$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)
    avail_k=$(df -P -k "$droot" 2>/dev/null | awk 'NR==2{print $4}')
    if [[ -n "$avail_k" ]] && (( avail_k < 3145728 )); then
        die "Less than 3 GB free for Docker ($droot): a build would fail part-way. Free space first (menu K, or --disk / --prune-images)."
    fi
}

# disk_cleanup_menu -- what can be removed, safest first; each asks first
disk_cleanup_menu() {
    disk_report
    local f
    printf '  %sCleanup%s (each asks first)\n' "$B" "$NC"
    printf '   1) Old keepnotes images        (safe: this app'"'"'s older versions no container uses)\n'
    printf '   2) Docker build cache over 7 days  (all projects: they rebuild a bit slower once)\n'
    printf '   3) Unused Docker images            (all projects: images no container uses; re-pulled when needed)\n'
    printf '   4) Stopped containers              (all projects)\n'
    printf '   0) Back\n'
    ask f "Choice" "1"
    case "$f" in
        1) prune_old_images ;;
        2) confirm "Remove Docker build cache older than 7 days (all projects)?" && run_logged docker builder prune -f --filter until=168h ;;
        3) confirm "Remove every Docker image no container uses (all projects)?" && run_logged docker image prune -a -f ;;
        4) confirm "Remove all stopped containers (all projects)?" && run_logged docker container prune -f ;;
        *) return 0 ;;
    esac
    printf '\n'; df -h "${CFG[DATA_DIR]}" 2>/dev/null | sed 's/^/    /'
}

# disk_report -- where the space goes: the data folder, its parts, keepnotes images, Docker's totals
disk_report() {
    log_step "Disk use"
    local d="${CFG[DATA_DIR]}"
    printf '\n  %sFree space%s\n' "$B" "$NC"
    df -h "$d" "${CFG[INSTALL_DIR]}" "$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)" 2>/dev/null \
        | awk 'NR==1 || !seen[$1]++' | sed 's/^/    /'
    printf '\n  %sData folder %s%s\n' "$B" "$d" "$NC"
    du -sh "$d"/* 2>/dev/null | sort -rh | head -n 12 | sed 's/^/    /'
    printf '\n  %skeepnotes images (old untagged ones show as <none>)%s\n' "$B" "$NC"
    docker image ls --filter label=com.netgeek1.keepnotes.installer \
        --format '    {{.Repository}}:{{.Tag}}  {{.Size}}  {{.CreatedSince}}' 2>/dev/null
    printf '\n  %sDocker totals%s\n' "$B" "$NC"
    docker system df 2>/dev/null | sed 's/^/    /'
    printf '\n  Remove old keepnotes images: sudo %s --prune-images\n' "$(basename "$SCRIPT_PATH")"
    printf '  Docker build cache (all projects): docker builder prune   (your call: it is shared)\n\n'
}

run_compose_logged() {
    if (( DRY_RUN )); then compose_run "$@"; return 0; fi
    if [[ -n "$LOG_FILE" ]]; then compose_run "$@" 2>&1 | tee -a "$LOG_FILE"; else compose_run "$@"; fi
}

stack_up() {
    log_step "Start containers"
    run_compose_logged up -d --no-build --remove-orphans
    wait_healthy
    show_urls
}

stack_apply() {   # stack_apply [build|nobuild|nocache]
    local mode=${1:-build}
    preflight
    install_docker
    ensure_service_account
    secrets_init
    ensure_dirs
    sync_source
    write_compose
    install_self
    if [[ "$mode" != nobuild ]] || ! docker image inspect "$(image_ref)" >/dev/null 2>&1 \
       || { browser_on && ! docker image inspect "$(browser_image_ref)" >/dev/null 2>&1; }; then
        stack_build "$([[ "$mode" == nocache ]] && echo nocache || true)"
    fi
    stack_up
    dashboard_register
    backup_schedule_apply
    state_set last_apply "$(date '+%F %T') app v$(current_app_version)"
}

stack_stop() {
    log_step "Stop container"
    ensure_config
    [[ -f "$(compose_file)" ]] || { log_info "Not installed."; return 0; }
    run_compose_logged down
    log_ok "Stopped both containers (data kept in ${CFG[DATA_DIR]})"
}

# Restart via compose so a changed password / login user / key is picked up (docker restart keeps the old env)
stack_restart() {
    log_step "Restart container"
    ensure_config
    write_compose
    run_compose_logged up -d --no-build --force-recreate --remove-orphans
    wait_healthy
    show_urls
}

show_urls() {
    ensure_config
    local ip b=${CFG[BIND_ADDRESS]}
    if [[ "$b" == 0.0.0.0 || "$b" == "::" ]]; then ip=$(detect_ip); ip=${ip:-localhost}; else ip=$b; fi
    [[ "$ip" == *:* ]] && ip="[$ip]"
    log_info "Web UI: ${B}http://${ip}:${CFG[HOST_PORT]}/${NC}  (admin: ${CFG[AUTH_USER]})"
    [[ "$b" == 127.0.0.1 || "$b" == ::1 ]] && log_info "Bound to loopback: publish it through your reverse proxy (e.g. ${CFG[DASHBOARD_SUBDOMAIN]}.<domain> with the wildcard cert)."
    return 0
}

link_counts() {   # "total=.. ok=.. failed=.." from the app (empty when it isn't running)
    is_running || return 0
    docker exec "${CFG[CONTAINER_NAME]}" python3 /app/app.py counts 2>/dev/null || true
}

show_status() {
    log_step "Status"
    ensure_config
    local cfg_state="not installed"
    [[ -f "$(compose_file)" ]] && cfg_state="installed"
    printf '    %-16s %s\n' "Installer" "v$SCRIPT_VERSION ($SCRIPT_PATH)"
    printf '    %-16s %s\n' "State" "$cfg_state  (last apply: $(state_get last_apply || true))"
    printf '    %-16s %s\n' "Image" "$(image_ref)  base ${CFG[BASE_IMAGE]}"
    printf '    %-16s %s\n' "Publish" "$(port_spec)"
    printf '    %-16s %s\n' "Login" "${CFG[AUTH_USER]} (first admin; more users in the web UI: Admin)"
    printf '    %-16s %s\n' "Data" "${CFG[DATA_DIR]}"
    printf '    %-16s %s\n' "Counts" "$(link_counts | sed 's/ /  /g')"
    printf '    %-16s %s\n' "Browser" "profile on ${CFG[BROWSER_PROFILE]}; watch it and sign in to sites from the web UI: Browser"
    printf '    %-16s %s\n' "Dashboard" "$(dashboard_state)"
    printf '    %-16s %s\n' "Account" "${CFG[SERVICE_USER]} ($(id -u "${CFG[SERVICE_USER]}" 2>/dev/null || echo '?'):$(id -g "${CFG[SERVICE_USER]}" 2>/dev/null || echo '?'))"
    printf '    %-16s %s\n' "Vault" "$( [[ -f "$SECRETS_FILE" ]] && echo "$SECRETS_FILE ($(secrets_file_backend))" || echo "not created")"
    if docker_up; then
        printf '    %-16s %s / health %s\n' "Container" "$(container_state)" "$(container_health)"
        if browser_on; then
            printf '    %-16s %s / health %s\n' "Browser ctr" "$(docker inspect -f '{{.State.Status}}' "$(browser_container)" 2>/dev/null || echo absent)" \
                "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}}' "$(browser_container)" 2>/dev/null || echo absent)"
        fi
        is_running && show_urls
    else
        printf '    %-16s %s\n' "Container" "docker not running"
    fi
    return 0
}

show_logs() {   # show_logs [N] [follow] [browser]
    ensure_config
    local n=${1:-100} c=${CFG[CONTAINER_NAME]}
    [[ "${3:-}" == browser ]] && c=$(browser_container)
    if [[ "${2:-}" == follow ]]; then docker logs -f --tail "$n" "$c"
    else docker logs --tail "$n" "$c" 2>&1; fi
}

state_get() { cat "$KN_STATE_DIR/$1" 2>/dev/null || true; }
state_set() { (( DRY_RUN )) && return 0; mkdir -p "$KN_STATE_DIR"; printf '%s\n' "$2" >"$KN_STATE_DIR/$1"; }

# diag_report [FILE]  -- app diagnostics (secrets removed) plus host and container facts, to a root-only file
diag_report() {
    ensure_config
    local out=${1:-$KN_LOG_DIR/diagnostics-$(date +%Y%m%d-%H%M%S).txt}
    (( DRY_RUN )) && { log_info "[dry-run] would write the diagnostics report to $out"; return 0; }
    mkdir -p -- "$(dirname -- "$out")"
    local tmp; tmp=$(mktemp) || die "mktemp failed"
    {
        printf '== Host\n  installer %s v%s\n  %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION" "$(uname -srm)"
        [[ -r /etc/os-release ]] && printf '  %s\n' "$(. /etc/os-release; echo "$PRETTY_NAME")"
        if docker_up; then
            printf '  docker %s, compose %s\n' "$(docker version --format '{{.Server.Version}}' 2>/dev/null || true)" \
                "$(docker compose version --short 2>/dev/null || true)"
            printf '\n== Containers\n'
            docker ps -a --filter "name=^${CFG[CONTAINER_NAME]}" \
                --format '  {{.Names}}  {{.Image}}  {{.Status}}' 2>/dev/null || true
        else
            printf '  Docker is not running\n'
        fi
        printf '\n== Installer settings\n'
        { show_config 2>&1 || true; } | sed 's/^/  /'
        printf '\n'
        if docker_up && is_running; then
            docker exec "${CFG[CONTAINER_NAME]}" python3 /app/app.py diag 2>&1 || true
        else
            printf '(the app container is not running, so the app part of the report is missing)\n'
        fi
        if docker_up; then
            printf '\n== Browser container log (last 30)\n'
            { show_logs 30 "" browser 2>&1 || true; } | sed 's/^/  /'
        fi
    } >"$tmp" 2>&1 || true
    install -m 600 -o root -g root -- "$tmp" "$out" 2>/dev/null || { cp -- "$tmp" "$out"; chmod 600 -- "$out"; }
    rm -f -- "$tmp"
    log_ok "Diagnostics report: $out ($(wc -l <"$out") lines; secrets removed -- read it before sharing)"
}

# -----------------------------------------------------------------------------
# DOCKER-DASHBOARD (optional): a custom-app entry so it gets a name, a card and the wildcard cert
# -----------------------------------------------------------------------------
dd_stacks_dir() {
    local d=""
    [[ -f "$DD_CONF_FILE" ]] && d=$(sed -n "s/^STACKS_DIR=//p" "$DD_CONF_FILE" | head -n1 | tr -d "'\"")
    printf '%s' "${d:-/opt/stacks}"
}
dd_app_dir() { printf '%s/custom/%s' "$(dd_stacks_dir)" "$PROJECT_NAME"; }
dd_present() { command -v docker-dashboard >/dev/null 2>&1 || [[ -f "$DD_CONF_FILE" ]] || [[ -d "$(dd_stacks_dir)/custom" ]]; }

dashboard_state() {
    if [[ -f "$(dd_app_dir)/app.conf" ]]; then printf 'registered (%s)' "$(dd_app_dir)/app.conf"
    elif dd_present; then printf 'docker-dashboard found, not registered (DASHBOARD_LINK=%s)' "${CFG[DASHBOARD_LINK]}"
    else printf 'docker-dashboard not installed'; fi
}

render_dd_conf() {
    local ip; ip=$(detect_ip)
    cat <<EOF
# Written by $SCRIPT_NAME v$SCRIPT_VERSION. keepnotes's own installer starts and updates it
# (MANAGED='no'); docker-dashboard only adds the name, card, DNS entry, certificate and health checks.
# Remove this line to keep your own edits: $SCRIPT_NAME then leaves this file alone.
# keepnotes-managed
TITLE='keepnotes'
ENABLED='yes'
KIND='app'
MANAGED='no'
PROJECT='$PROJECT_NAME'
CONTAINER=''
SUBDOMAIN='${CFG[DASHBOARD_SUBDOMAIN]}'
SERVICE='app'
PORT='$CONTAINER_PORT'
TLS='no'
FLAGS='ws'
UPSTREAM_URL=''
HOST_HEADER='proxy'
FALLBACK_URL='http://${ip:-localhost}:${CFG[HOST_PORT]}/'
DESCRIPTION='Notes, lists and reminders (self-hosted Keep)'
EOF
}

dashboard_register() {
    ensure_config
    [[ "${CFG[DASHBOARD_LINK]}" == no ]] && return 0
    if ! dd_present; then
        [[ "${CFG[DASHBOARD_LINK]}" == yes ]] && log_warn "DASHBOARD_LINK=yes but docker-dashboard was not found on this host."
        return 0
    fi
    log_step "docker-dashboard"
    local d f; d=$(dd_app_dir); f="$d/app.conf"
    if [[ -f "$f" ]] && ! grep -qx '# keepnotes-managed' "$f"; then
        log_ok "Custom app entry $f exists and was edited by hand; left alone."
        return 0
    fi
    if [[ -f "$f" ]] && diff -q <(render_dd_conf) "$f" >/dev/null 2>&1; then
        log_ok "docker-dashboard entry up to date ($f)"
        return 0
    fi
    run install -d -m 0755 "$d"
    render_dd_conf | write_file "$f" 644 root:root
    log_ok "docker-dashboard entry written: $f"
    log_info "Apply it with: ${B}sudo docker-dashboard --apply${NC}  (then https://${CFG[DASHBOARD_SUBDOMAIN]}.<your domain>)"
}

dashboard_unregister() {
    local f; f="$(dd_app_dir)/app.conf"
    [[ -f "$f" ]] || return 0
    if grep -qx '# keepnotes-managed' "$f"; then
        run rm -f -- "$f"
        run rmdir --ignore-fail-on-non-empty "$(dd_app_dir)" 2>/dev/null || true
        log_ok "docker-dashboard entry removed (run: sudo docker-dashboard --apply)"
    else
        log_info "docker-dashboard entry $f was edited by hand; remove it with docker-dashboard's menu."
    fi
}

# -----------------------------------------------------------------------------
# BACKUP / RESTORE
# -----------------------------------------------------------------------------
readonly PORTABLE_MAGIC="KN-BACKUP v1 portable"
readonly PORTABLE_ITER=600000
readonly PASSPHRASE_MIN=12

# list_backups  -- newest first, both formats
list_backups() {
    [[ -d "${CFG[BACKUP_DIR]}" ]] || return 0
    find "${CFG[BACKUP_DIR]}" -maxdepth 1 -type f \( -name 'keepnotes-*.tar.gz' -o -name 'keepnotes-*.knbak' \) \
        -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2-
}

prune_backups() {
    local old
    while IFS= read -r old; do rm -f -- "$old"; log_info "Pruned $old"; done \
        < <(list_backups | tail -n +$(( CFG[BACKUP_KEEP] + 1 )))
}

do_backup() {
    ensure_config
    local fmt=${BACKUP_FORMAT_OPT:-${CFG[BACKUP_FORMAT]}}
    if [[ "$fmt" == portable ]]; then do_backup_portable; return; fi
    log_step "Backup (this host)"
    [[ -d "${CFG[DATA_DIR]}" ]] || die "Nothing to back up (${CFG[DATA_DIR]} missing)."
    local out; out="${CFG[BACKUP_DIR]}/keepnotes-$(date +%Y%m%d-%H%M%S).tar.gz"
    run install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    local -a items=("${CFG[DATA_DIR]#/}" "${CONF_FILE#/}")
    [[ -f "$SECRETS_FILE" ]] && items+=("${SECRETS_FILE#/}")
    [[ -f "$KEY_FILE" ]] && items+=("${KEY_FILE#/}")
    # left out: the browser profile (site sign-ins, cache) and Takeout zips still being read
    local -a ex=(--exclude="${CFG[DATA_DIR]#/}/browser" --exclude="${CFG[DATA_DIR]#/}/app/uploads"
                 --exclude="${CFG[DATA_DIR]#/}/app/tmp")
    if (( DRY_RUN )); then run tar -czf "$out" "${ex[@]}" -C / "${items[@]}"; return 0; fi
    ( umask 077; tar -czf "$out" "${ex[@]}" -C / "${items[@]}" )
    chmod 600 "$out"
    log_ok "Backup written: $out ($(du -h "$out" | cut -f1))"
    log_warn "The archive holds the vault with its key and every note, image and saved page: keep it private."
    [[ "$(secrets_file_backend)" == systemd-creds ]] && \
        log_warn "Vault backend is systemd-creds (host/TPM-bound): this backup restores on THIS host only. Use --backup --portable to restore elsewhere."
    prune_backups
}

# Daily automatic backups (BACKUP_SCHEDULE, off by default): a cron entry runs `--scheduled-backup`, which makes a normal backup (host or
# portable, per BACKUP_FORMAT; pruned to BACKUP_KEEP) and writes the result to the app's data folder
# (backup-status.json), so the app shows the last backup and alerts when one failed.
CRON_FILE=${CRON_FILE:-/etc/cron.d/keepnotes-backup}
backup_schedule_apply() {
    local t=${CFG[BACKUP_SCHEDULE]:-off}
    if [[ "$t" == off ]]; then
        [[ -f "$CRON_FILE" ]] && { run rm -f "$CRON_FILE"; log_ok "Daily backup turned off"; }
        return 0
    fi
    if [[ "${CFG[BACKUP_FORMAT]}" == portable && -z "${CFG[BACKUP_PASSPHRASE_FILE]}" ]]; then
        log_warn "Daily backup: BACKUP_FORMAT is portable but BACKUP_PASSPHRASE_FILE is empty, so a backup at $t would fail. Set BACKUP_PASSPHRASE_FILE or BACKUP_FORMAT host."
    fi
    local hh=${t%%:*} mm=${t##*:} line
    line="$((10#$mm)) $((10#$hh)) * * * root $KN_INSTALL_BIN --scheduled-backup >>/var/log/keepnotes-backup.log 2>&1"
    if (( DRY_RUN )); then log_info "[dry-run] $CRON_FILE: $line"; return 0; fi
    printf '# keepnotes daily backup (BACKUP_SCHEDULE=%s); written by the installer\nSHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n%s\n' \
        "$t" "$line" >"$CRON_FILE"
    chmod 644 "$CRON_FILE"
    command -v cron >/dev/null 2>&1 || command -v crond >/dev/null 2>&1 || \
        log_warn "No cron daemon found: install cron (apt install cron) for the daily backup to run."
    log_ok "Daily backup at $t (keeps ${CFG[BACKUP_KEEP]}, ${CFG[BACKUP_FORMAT]} format): $CRON_FILE"
}

# scheduled_backup -- what the cron entry runs: a backup, then its result for the app
scheduled_backup() {
    ensure_config
    local status="${CFG[DATA_DIR]}/app/backup-status.json" out rc file size msg
    out=$( ( do_backup ) 2>&1 ); rc=$?
    printf '%s\n' "$out"
    file=$(ls -1t "${CFG[BACKUP_DIR]}"/keepnotes-* 2>/dev/null | head -n 1)
    size=$([[ -n "$file" ]] && du -h "$file" | cut -f1)
    msg=$(grep -E 'ERROR|FAIL|die|No space|Cannot|cannot' <<<"$out" | tail -n 1 | sed 's/\x1b\[[0-9;]*m//g; s/"/\\"/g' | cut -c1-300)
    [[ -d "${CFG[DATA_DIR]}/app" ]] || return $rc
    printf '{"ok": %s, "ts": %s, "file": "%s", "size": "%s", "msg": "%s"}\n' \
        "$([[ $rc -eq 0 ]] && echo true || echo false)" "$(date +%s)" "$(basename "${file:-}")" "${size:-}" \
        "${msg:-$([[ $rc -eq 0 ]] || echo "backup exited with $rc")}" >"$status.tmp" && mv -f "$status.tmp" "$status"
    chmod 644 "$status" 2>/dev/null || true
    return $rc
}

# get_passphrase VAR new|existing
#   --passphrase-file, then $KN_BACKUP_PASSPHRASE, then BACKUP_PASSPHRASE_FILE, then a prompt
get_passphrase() {
    local __var=$1 mode=$2 __p="" __src="" __b=""
    if [[ -n "$PASSPHRASE_FILE_OPT" ]]; then __src=$PASSPHRASE_FILE_OPT
    elif [[ -n "${KN_BACKUP_PASSPHRASE:-}" ]]; then __p=$KN_BACKUP_PASSPHRASE
    elif [[ -n "${CFG[BACKUP_PASSPHRASE_FILE]:-}" && -f "${CFG[BACKUP_PASSPHRASE_FILE]}" ]]; then __src=${CFG[BACKUP_PASSPHRASE_FILE]}
    fi
    if [[ -n "$__src" ]]; then
        [[ -r "$__src" ]] || die "Cannot read passphrase file $__src"
        [[ "$(stat -c %a "$__src")" =~ ^[4-7]00$ ]] || log_warn "$__src is readable by others; chmod 600 it."
        IFS= read -r __p <"$__src" || true
    elif [[ -z "$__p" ]]; then
        is_tty || die "A portable backup needs a passphrase: --passphrase-file FILE, KN_BACKUP_PASSPHRASE, or BACKUP_PASSPHRASE_FILE."
        while :; do
            read -rsp "  Backup passphrase: " __p || true; echo
            [[ "$mode" == existing ]] && break
            if (( ${#__p} < PASSPHRASE_MIN )); then log_warn "Use at least $PASSPHRASE_MIN characters."; continue; fi
            read -rsp "  Confirm passphrase: " __b || true; echo
            [[ "$__p" == "$__b" ]] && break
            log_warn "Entries did not match, try again."
        done
    fi
    [[ -n "$__p" ]] || die "Empty passphrase."
    [[ "$mode" == new && ${#__p} -lt $PASSPHRASE_MIN ]] && die "The backup passphrase must be at least $PASSPHRASE_MIN characters."
    printf -v "$__var" '%s' "$__p"
}

# portable_encrypt PASS < plaintext > file   (header line, then openssl ciphertext)
portable_encrypt() {
    printf '%s kdf=pbkdf2-sha256 iter=%s cipher=aes-256-cbc\n' "$PORTABLE_MAGIC" "$PORTABLE_ITER"
    openssl enc -aes-256-cbc -pbkdf2 -iter "$PORTABLE_ITER" -md sha256 -salt -pass fd:3 3<<<"$1"
}

is_portable_backup() { [[ "$(head -c ${#PORTABLE_MAGIC} "$1" 2>/dev/null)" == "$PORTABLE_MAGIC" ]]; }

# portable_decrypt FILE PASS > plaintext
portable_decrypt() {
    local hdr iter
    hdr=$(head -n1 "$1")
    [[ "$hdr" == "$PORTABLE_MAGIC "* ]] || return 1
    iter=$(sed -n 's/.* iter=\([0-9]*\).*/\1/p' <<<"$hdr")
    [[ "$iter" =~ ^[0-9]+$ ]] || return 1
    tail -c +$(( ${#hdr} + 2 )) "$1" | openssl enc -d -aes-256-cbc -pbkdf2 -iter "$iter" -md sha256 -pass fd:3 3<<<"$2"
}

do_backup_portable() {
    log_step "Backup (portable)"
    [[ -d "${CFG[DATA_DIR]}" ]] || die "Nothing to back up (${CFG[DATA_DIR]} missing)."
    load_secrets
    local out; out="${CFG[BACKUP_DIR]}/keepnotes-$(date +%Y%m%d-%H%M%S).knbak"
    if (( DRY_RUN )); then log_info "[dry-run] would write the passphrase-encrypted archive $out"; return 0; fi
    local pp; get_passphrase pp new
    install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    local st; st=$(mktemp -d "${CFG[BACKUP_DIR]}/.stage.XXXXXX")
    chmod 700 "$st"
    # shellcheck disable=SC2064
    trap "rm -rf -- '$st'; trap - RETURN" RETURN
    mkdir -p "$st/b/data"
    tar -C "${CFG[DATA_DIR]}" --exclude=./browser --exclude=./app/uploads --exclude=./app/tmp -cf - . | tar -C "$st/b/data" -xf -
    [[ -f "$CONF_FILE" ]] && cp "$CONF_FILE" "$st/b/host.conf"
    ( umask 077; : >"$st/b/secrets.env"
      for k in "${SECRET_KEYS[@]}"; do
          [[ -n "${SECRETS[$k]:-}" ]] && printf '%s=%s\n' "$k" "$(printf '%s' "${SECRETS[$k]}" | base64 -w0)" >>"$st/b/secrets.env"
      done
      true )
    {
        printf 'format=1\ncreated=%s\nhost=%s\ninstaller=%s\napp=%s\ndata_dir=%s\n' "$(date '+%F %T %z')" \
            "$(hostname -s 2>/dev/null || hostname)" "$SCRIPT_VERSION" "$(current_app_version 2>/dev/null || true)" "${CFG[DATA_DIR]}"
    } >"$st/b/manifest"
    ( cd "$st/b" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum >SHA256SUMS )
    ( umask 077; tar -C "$st/b" --numeric-owner -czf - . | portable_encrypt "$pp" >"$out.part" ) \
        || { rm -f -- "$out.part"; die "Encrypting the backup failed."; }
    mv -f -- "$out.part" "$out"; chmod 600 "$out"
    log_ok "Portable backup written: $out ($(du -h "$out" | cut -f1))"
    log_info "Encrypted with your passphrase (AES-256, PBKDF2-SHA256 x$PORTABLE_ITER). Restore anywhere with:"
    log_info "  sudo ./keepnotes-installer.sh --restore $(basename "$out")"
    log_warn "Without the passphrase this backup cannot be restored. Store the passphrase separately."
    prune_backups
}

do_restore() {
    local file=$1
    [[ -f "$file" ]] || die "No such file: $file"
    if is_portable_backup "$file"; then do_restore_portable "$file"; return; fi
    log_step "Restore from $file"
    ensure_config
    local list; list=$(tar -tzf "$file") || die "Not a readable tar.gz: $file"
    grep -qE "^${CFG[DATA_DIR]#/}/?$" <<<"$list" || die "Archive has no ${CFG[DATA_DIR]} (different DATA_DIR?)."
    if grep -vqE "^(${CFG[DATA_DIR]#/}(/.*)?|${KN_CONF_DIR#/}(/.*)?)$" <<<"$list"; then
        die "Archive contains paths outside ${CFG[DATA_DIR]} and $KN_CONF_DIR; refusing."
    fi
    local vb; vb=$(tar -xzOf "$file" "${SECRETS_FILE#/}" 2>/dev/null | head -n1 | sed -n 's/.*backend=//p')
    [[ "$vb" == systemd-creds ]] && log_warn "This archive's vault is host/TPM-bound (systemd-creds): it restores only on the host that made it."
    log_warn "This replaces ${CFG[DATA_DIR]} (notes, users, images, saved pages) and the installer vault/settings."
    confirm_typed RESTORE || { log_info "Cancelled."; return 0; }
    (( DRY_RUN )) && { log_info "[dry-run] would stop, extract, restart"; return 0; }
    stack_stop || true
    local keep; keep="${CFG[DATA_DIR]}.pre-restore-$(date +%Y%m%d-%H%M%S)"
    [[ -d "${CFG[DATA_DIR]}" ]] && mv "${CFG[DATA_DIR]}" "$keep" && log_info "Previous data moved to $keep"
    tar -xzf "$file" -C / --no-same-owner --no-overwrite-dir
    CONFIG_LOADED=0; SECRETS_LOADED=0
    load_config
    load_secrets
    ensure_service_account
    ensure_dirs
    write_compose
    stack_up
}

# restore_host_settings STAGE  -- fresh host: adopt the backup's container/host settings, minus host-specific ones
restore_host_settings() {
    local st=$1 saved=$CONF_FILE
    [[ -f "$st/host.conf" ]] || return 0
    CONF_FILE="$st/host.conf"; CONFIG_LOADED=0; load_config; CONF_FILE=$saved
    CFG[SERVICE_UID]=""; CFG[SERVICE_GID]=""; CFG[SECRETS_BACKEND]=auto
    CFG[TIMEZONE]=$(detect_timezone)
    case "${CFG[BIND_ADDRESS]}" in
        0.0.0.0|::|127.0.0.1|::1) ;;
        *) grep -qw -- "${CFG[BIND_ADDRESS]}" <<<"$(ip -o addr show 2>/dev/null)" || {
               log_warn "BIND_ADDRESS ${CFG[BIND_ADDRESS]} is not on this host; using 0.0.0.0."; CFG[BIND_ADDRESS]=0.0.0.0; } ;;
    esac
    CONFIG_LOADED=1
}

do_restore_portable() {
    local file=$1 pp st line k
    log_step "Restore portable backup $file"
    ensure_config
    command -v openssl >/dev/null 2>&1 || die "openssl is needed to decrypt the backup (apt-get install openssl)."
    get_passphrase pp existing
    st=$(mktemp -d "${TMPDIR:-/tmp}/kn-restore.XXXXXX"); chmod 700 "$st"
    # shellcheck disable=SC2064
    trap "rm -rf -- '$st'; trap - RETURN" RETURN
    portable_decrypt "$file" "$pp" 2>/dev/null | tar -xzf - -C "$st" --no-same-owner 2>/dev/null \
        || die "Cannot decrypt $file: wrong passphrase, or the file is damaged."
    [[ -f "$st/manifest" && -f "$st/secrets.env" && -d "$st/data" && -f "$st/SHA256SUMS" ]] \
        || die "$file is not a complete keepnotes backup."
    [[ -z "$(find "$st" -type l -print -quit)" ]] || die "The backup contains symbolic links; refusing."
    ( cd "$st" && sha256sum --quiet -c SHA256SUMS ) >/dev/null 2>&1 || die "Checksum mismatch: the backup is damaged."
    local b_host b_created b_app
    b_host=$(sed -n 's/^host=//p' "$st/manifest"); b_created=$(sed -n 's/^created=//p' "$st/manifest")
    b_app=$(sed -n 's/^app=//p' "$st/manifest")
    log_ok "Passphrase OK, checksums verified: made on ${b_host:-?} at ${b_created:-?} (app v${b_app:-?})"
    local fresh=0; [[ -f "$CONF_FILE" ]] || fresh=1
    if (( fresh )); then
        log_info "No install on this host: using the backup's container settings (paths, port, login user)."
    else
        log_info "Keeping this host's container settings ($CONF_FILE); restoring the data, admin password and app key."
    fi
    log_warn "This replaces ${CFG[DATA_DIR]} (notes, users, images, saved pages), the admin password and the app key."
    confirm_typed RESTORE || { log_info "Cancelled."; return 0; }
    (( DRY_RUN )) && { log_info "[dry-run] would stop, restore data + password, build and start"; return 0; }
    (( fresh )) && restore_host_settings "$st"
    SECRETS=()
    while IFS= read -r line; do
        [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
        k=${BASH_REMATCH[1]}
        in_list "$k" "${SECRET_KEYS[@]}" && SECRETS[$k]=$(printf '%s' "${BASH_REMATCH[2]}" | base64 -d)
    done <"$st/secrets.env"
    SECRETS_LOADED=1
    if [[ -f "$(compose_file)" ]] && docker_up; then stack_stop || true; fi
    ensure_service_account
    resolve_ids
    local keep; keep="${CFG[DATA_DIR]}.pre-restore-$(date +%Y%m%d-%H%M%S)"
    [[ -d "${CFG[DATA_DIR]}" ]] && mv "${CFG[DATA_DIR]}" "$keep" && log_info "Previous data moved to $keep"
    install -d -m 0755 "$(dirname "${CFG[DATA_DIR]}")"
    install -d -m 0700 -o "$PUID" -g "$PGID" "${CFG[DATA_DIR]}"
    tar -C "$st/data" -cf - . | tar -C "${CFG[DATA_DIR]}" -xf - --no-same-owner
    chown -R "$PUID:$PGID" "${CFG[DATA_DIR]}"
    log_ok "Data restored to ${CFG[DATA_DIR]} (owner ${CFG[SERVICE_USER]})"
    install -d -m 0700 "$KN_CONF_DIR"
    (( ${#SECRETS[@]} )) && save_secrets           # sealed with THIS host's backend (TPM if available)
    save_config
    stack_apply build
    log_ok "Restore complete."
}

# -----------------------------------------------------------------------------
# UNINSTALL
# -----------------------------------------------------------------------------
uninstall_stack() {
    log_step "Uninstall"
    ensure_config
    log_warn "Removes the containers, the app and browser images, the compose file and build context (${CFG[INSTALL_DIR]}/src)."
    log_info "Export notes first if you want a copy: web UI Settings > Export (or --backup)."
    log_info "Data (${CFG[DATA_DIR]}), settings and the vault are kept unless you also purge them."
    confirm_typed UNINSTALL || { log_info "Cancelled."; return 0; }
    if docker_up && [[ -f "$(compose_file)" ]]; then
        run_compose_logged down --rmi local || true
    fi
    docker_up && run docker image rm "$(image_ref)" >/dev/null 2>&1 || true
    [[ -f "$CRON_FILE" ]] && run rm -f "$CRON_FILE"            # the daily backup goes with the install
    docker_up && run docker image rm "$(browser_image_ref)" >/dev/null 2>&1 || true
    safe_path "${CFG[INSTALL_DIR]}/src" && run rm -rf -- "${CFG[INSTALL_DIR]}/src"
    run rm -f -- "$(compose_file)"
    run rm -f -- "$KN_INSTALL_BIN"
    dashboard_unregister
    log_ok "keepnotes removed."
    if confirm "Also purge data, settings and the vault (every user's notes, images, saved pages, browser profile)?" n; then
        log_warn "Purging is permanent. Make a backup first if unsure (--backup)."
        if confirm_typed PURGE-DATA; then
            safe_path "${CFG[DATA_DIR]}" && run rm -rf -- "${CFG[DATA_DIR]}"
            run rm -f -- "$CONF_FILE" "$SECRETS_FILE" "$KEY_FILE" "$KN_CONF_DIR/initial-web-password"
            run rmdir --ignore-fail-on-non-empty "${CFG[INSTALL_DIR]}" "$KN_CONF_DIR" 2>/dev/null || true
            run rm -rf -- "$KN_STATE_DIR"
            log_ok "Data and settings purged."
        fi
    fi
    if id "${CFG[SERVICE_USER]}" >/dev/null 2>&1 && confirm "Remove service account '${CFG[SERVICE_USER]}'?" n; then
        run userdel "${CFG[SERVICE_USER]}" || true
        getent group "${CFG[SERVICE_USER]}" >/dev/null && run groupdel "${CFG[SERVICE_USER]}" || true
    fi
}

# -----------------------------------------------------------------------------
# FULL INSTALL (wizard)
# -----------------------------------------------------------------------------
full_install() {
    log_step "Install / reconfigure keepnotes"
    ensure_config
    [[ -f "$CONF_FILE" ]] && log_info "Existing settings found; press Enter to keep each value."
    wizard_network
    wizard_login
    wizard_paths
    dd_present && wizard_dashboard
    save_config
    stack_apply build
    log_step "Done"
    show_urls
    log_info "Next: sign in as '${CFG[AUTH_USER]}'. Settings > Import from Google Keep takes your Takeout zip; Admin adds users"
    log_info "      and the SMTP server; Settings > Reminder notifications sets up push, ntfy, Gotify or email."
    log_info "      Web push needs HTTPS (docker-dashboard or another reverse proxy).  QUICKSTART.md walks through it."
    log_info "Manage it later with: sudo $(basename "$KN_INSTALL_BIN")"
}

ask_valid() {   # ask_valid KEY "Prompt"
    local k=$1 p=$2 v
    while :; do
        ask v "$p" "${CFG[$k]}"
        validate_key "$k" "$v" && { CFG[$k]=$v; return 0; }
        log_warn "Invalid value for $k (${CONF_HELP[$k]})"
        if (( ASSUME_YES )) || ! is_tty; then die "Invalid value '$v' for $k"; fi
    done
}

wizard_network() {
    printf '\n  %sNetwork%s\n' "$B" "$NC"
    ask_valid BIND_ADDRESS "Bind address (0.0.0.0 = all interfaces, 127.0.0.1 = reverse proxy only)"
    ask_valid HOST_PORT    "Host port"
    ask_valid TIMEZONE     "Timezone"
}

wizard_login() {
    printf '\n  %sAdmin account%s (the first admin; add other users in the web UI)\n' "$B" "$NC"
    local def=${CFG[AUTH_USER]} v
    [[ -f "$CONF_FILE" ]] || def=${def:-admin}
    while :; do
        ask v "Admin username" "${def:-admin}"
        [[ -n "$v" ]] && valid_webuser "$v" && break
        log_warn "Letters, digits and _ . @ - only (max 64)."
        (( ASSUME_YES )) || ! is_tty && die "Invalid AUTH_USER '$v'"
    done
    CFG[AUTH_USER]=$v
    load_secrets
    if [[ -z "${SECRETS[AUTH_PASS]:-}" ]] || confirm "Change the password for '$v'?" n; then
        local pw=""
        if is_tty && (( ! ASSUME_YES )); then
            while [[ ${#pw} -lt 8 ]]; do
                ask_secret pw "Password for $v (8+ chars, Enter = generate one)"
                [[ -z "$pw" ]] && break
                [[ ${#pw} -lt 8 ]] && log_warn "Too short."
            done
        fi
        if [[ -n "$pw" ]]; then
            SECRETS[AUTH_PASS]=$pw
            (( DRY_RUN )) || { install -d -m 0700 "$KN_CONF_DIR"; save_secrets; }
            run rm -f -- "$KN_CONF_DIR/initial-web-password"
        else
            unset 'SECRETS[AUTH_PASS]'   # secrets_init generates and shows one
        fi
    fi
}

wizard_dashboard() {
    printf '\n  %sdocker-dashboard%s (%s)\n' "$B" "$NC" "$(dashboard_state)"
    ask_valid DASHBOARD_LINK      "Add a docker-dashboard entry (auto|yes|no)"
    ask_valid DASHBOARD_SUBDOMAIN "Name under your domain"
}

wizard_paths() {
    printf '\n  %sPaths%s\n' "$B" "$NC"
    ask_valid INSTALL_DIR "Install directory"
    ask_valid DATA_DIR    "Data directory"
    ask_valid BACKUP_DIR  "Backup directory"
}

wizard_container() {
    printf '\n  %sContainer%s\n' "$B" "$NC"
    ask_valid CONTAINER_NAME  "Container name"
    ask_valid IMAGE_NAME      "Image name"
    ask_valid BASE_IMAGE      "Base image (pin)"
    ask_valid BUILD_NETWORK   "Build network (default|host)"
    ask_valid BROWSER_PROFILE    "Browser profile on disk or in memory (disk|memory)"
    ask_valid BROWSER_BASE_IMAGE "Browser base image (pin)"
    ask_valid BROWSER_MEM_LIMIT  "Browser memory limit (e.g. 2g, empty = none)"
    ask_valid RESTART_POLICY  "Restart policy"
    ask_valid MEM_LIMIT       "App memory limit (e.g. 512m, empty = none)"
    ask_valid LOG_MAX_SIZE    "Docker log max size"
    ask_valid LOG_MAX_FILE    "Docker log files kept"
    ask_valid BACKUP_KEEP     "Backup archives to keep"
}

wizard_account() {
    printf '\n  %sService account%s\n' "$B" "$NC"
    ask_valid SERVICE_USER "Account name"
    ask_valid SERVICE_UID  "UID for a new account (empty = auto)"
    ask_valid SERVICE_GID  "GID for a new account (empty = auto)"
    ask_valid SECRETS_BACKEND "Vault backend (auto|systemd-creds|openssl)"
}

require_installed() {
    ensure_config
    [[ -f "$(compose_file)" ]] || die "Not installed yet (menu 1 / --install)."
}

# -----------------------------------------------------------------------------
# MENUS
# -----------------------------------------------------------------------------
menu_host_settings() {
    ensure_config
    while :; do
        show_config
        printf '\n   1) Network (bind, port, timezone)   2) Paths   3) Containers (image pins, limits, logs, backups)\n'
        printf '   4) Service account / vault          5) docker-dashboard   6) Edit one key\n'
        printf '   A) Save + apply   W) Save only   R) Re-encrypt vault   0) Back (discard unsaved)\n'
        local ch k v; read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) wizard_network ;;
            2) wizard_paths ;;
            3) wizard_container ;;
            4) wizard_account ;;
            5) wizard_dashboard ;;
            6) read -rp "  Key: " k || true; [[ -n "$k" ]] && { ask v "$k" "${CFG[$k]:-}"; ( set_conf_value "$k" "$v" ) && CFG[$k]=$v; } ;;
            w) save_config ;;
            a) save_config; menu_action stack_apply build; return 0 ;;
            r) save_config; menu_action secrets_rekey ;;
            0|"") CONFIG_LOADED=0; load_config; return 0 ;;
        esac
    done
}

menu_settings() {
    while :; do
        printf '\n  %sSettings%s\n' "$B" "$NC"
        printf '   1) Container / host    (port, bind, paths, image pins, account, vault, dashboard)\n'
        printf '   2) Admin account       (the first admin user'"'"'s name)\n'
        printf '   3) Admin password      (change or generate; also set in the running app)\n'
        printf '   V) View settings       0) Back\n'
        local ch; read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) menu_host_settings ;;
            2) wizard_login; save_config; [[ -f "$(compose_file)" ]] && menu_action stack_apply nobuild ;;
            3) menu_action set_web_password ;;
            v) show_config ;;
            0|"") return 0 ;;
        esac
    done
}

menu_logs() {
    ensure_config
    printf '\n   1) App log (last 100)        2) Follow app log (Ctrl-C to stop)\n'
    printf '   3) Browser container log      4) Installer run logs\n'
    printf '   5) Diagnostics report (file)\n   0) Back\n'
    local ch; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) show_logs 100 | sed 's/^/  /' ;;
        2) show_logs 50 follow || true ;;
        3) show_logs 60 "" browser | sed 's/^/  /' ;;
        5) diag_report ;;
        4) ls -1t "$KN_LOG_DIR"/installer-*.log 2>/dev/null | head -n 10 | sed 's/^/  /'
           local f; f=$(ls -1t "$KN_LOG_DIR"/installer-*.log 2>/dev/null | sed -n 2p)
           [[ -n "$f" ]] && { printf '\n  %sPrevious run: %s%s\n' "$B" "$f" "$NC"; tail -n 40 "$f" | sed 's/^/  /'; } ;;
    esac
    return 0
}

menu_uninstall() {
    printf '\n   1) Uninstall keepnotes (keyword UNINSTALL; data kept unless purged)\n   0) Back\n'
    local ch; read -rp "  Choice: " ch || return 0
    [[ "$ch" == 1 ]] && menu_action uninstall_stack
    return 0
}

# -----------------------------------------------------------------------------
# SELF-TEST
# -----------------------------------------------------------------------------
self_test() {
    log_step "Self-test ($SCRIPT_NAME v$SCRIPT_VERSION)"
    local pass=0 fail=0 t
    t=$(mktemp -d)
    # each test runs in a subshell: an 'exit' or a changed CFG value cannot leak into the next test
    st() { if ( eval "$2" ) >/dev/null 2>&1; then printf '  %s[PASS]%s %s\n' "$G" "$NC" "$1"; pass=$((pass + 1)); else printf '  %s[FAIL]%s %s\n' "$R" "$NC" "$1"; fail=$((fail + 1)); fi; }

    st "bash syntax"                       'bash -n "$SCRIPT_PATH"'
    st "version is semver"                 '[[ "$SCRIPT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]'
    st "conf quote round-trip"             "[[ \"\$(conf_unquote \"\$(conf_quote \"it's \\\$x\")\")\" == \"it's \\\$x\" ]]"
    st "every CONF_KEY has a default"      'for k in "${CONF_KEYS[@]}"; do [[ -v "CFG[$k]" ]] || exit 1; done'
    st "every CONF_KEY has help text"      'for k in "${CONF_KEYS[@]}"; do [[ -n "${CONF_HELP[$k]:-}" ]] || exit 1; done'
    st "defaults all validate"             'for k in "${CONF_KEYS[@]}"; do validate_key "$k" "${CFG[$k]}" || exit 1; done'
    st "port 8095 valid / 70000 invalid"   'valid_port 8095 && ! valid_port 70000 && ! valid_port 0'
    st "bind 0.0.0.0 / ::1 valid"          'valid_bind 0.0.0.0 && valid_bind ::1 && ! valid_bind 999.1.1.1'
    st "web user rules"                    'valid_webuser "" && valid_webuser user@x.net && ! valid_webuser "a b" && ! valid_webuser "a:b"'
    st "safe_path refuses /, /opt, /home/x" '! safe_path / && ! safe_path /opt && ! safe_path /home/username && safe_path /opt/keepnotes'
    st "safe_path refuses .."              '! safe_path /opt/x/../etc'
    st "abs path rejects spaces / \$"      '! valid_abs_path "/opt/a b" && ! valid_abs_path "/opt/\$x" && valid_abs_path /opt/x'
    st "image pin accepts digest"          "valid_image python:3.13-slim-bookworm && valid_image \"python:3.13@sha256:$(printf 'a%.0s' {1..64})\""
    # (render once into a variable: 'render | grep -q' trips pipefail when grep closes the pipe early)
    st "login is mandatory"                '! validate_key AUTH_USER "" && validate_key AUTH_USER admin'
    st "compose seeds the first admin"     'CFG[AUTH_USER]=boss; c=$(render_compose); grep -qF "KN_ADMIN_USER: \"boss\"" <<<"$c" && grep -qF "KN_ADMIN_PASS: \"\${KN_ADMIN_PASS:?" <<<"$c"'
    st "cookie secure flag"                'CFG[COOKIE_SECURE]=yes; c=$(render_compose); grep -qF "KN_COOKIE_SECURE: \"1\"" <<<"$c"'
    st "compose hardened"                  'c=$(render_compose); grep -q "read_only: true" <<<"$c" && grep -q cap_drop <<<"$c" && grep -q no-new-privileges <<<"$c"'
    st "compose has no secrets"            'SECRETS[AUTH_PASS]=topsecret123; SECRETS[APP_KEY]=appkey987; CFG[AUTH_USER]=user; c=$(render_compose); ! grep -q topsecret123 <<<"$c" && ! grep -q appkey987 <<<"$c"'
    st "compose requires injected app key" 'c=$(render_compose); grep -qF "KN_SECRET_KEY: \"\${KN_SECRET_KEY:?" <<<"$c"'
    st "compose has app + browser services" 'c=$(render_compose); grep -q "^  app:" <<<"$c" && grep -q "^  browser:" <<<"$c" && ! grep -q "^  kometa:" <<<"$c"'
    st "app data volume only"              'c=$(render_compose); a=$(sed -n "/^  app:/,/^  browser:/p" <<<"$c"); grep -qF "${CFG[DATA_DIR]}/app:/data\"" <<<"$a" && [[ $(grep -c ":/data" <<<"$a") -eq 1 ]]'
    st "app gets disk warning threshold"   'c=$(render_compose); grep -qF "DISK_WARN_PCT: \"10\"" <<<"$c"'
    st "browser service: no ports, hardened" 'c=$(render_compose); b=$(sed -n "/^  browser:/,\$p" <<<"$c"); [[ -n "$b" ]] && ! grep -q "ports:" <<<"$b" && grep -q "read_only: true" <<<"$b" && grep -qF "cap_drop: [\"ALL\"]" <<<"$b"'
    st "app gets browser endpoints"        'c=$(render_compose); grep -qF "KN_BROWSER_CDP: \"http://browser:9223\"" <<<"$c" && grep -qF "KN_BROWSER_VNC_HOST: \"browser\"" <<<"$c"'
    st "browser memory profile = tmpfs"    'CFG[BROWSER_PROFILE]=memory; c=$(render_compose); grep -qF "PROFILE_DIR: \"/tmp/profile\"" <<<"$c" && ! grep -qF "/browser:/profile" <<<"$c"'
    st "browser disk profile = volume"     'CFG[BROWSER_PROFILE]=disk; c=$(render_compose); grep -qF "${CFG[DATA_DIR]}/browser:/profile\"" <<<"$c"'
    st "browser profile defaults to disk"  '[[ "${CFG[BROWSER_PROFILE]}" == disk ]]'
    st "browser build cmd + context"       'c=$(browser_build_cmd); grep -qx -- "BROWSER_BASE_IMAGE=${CFG[BROWSER_BASE_IMAGE]}" <<<"$c" && [[ "$(tail -n1 <<<"$c")" == "${CFG[INSTALL_DIR]}/src/browser" ]]'
    st "dashboard subdomain rules"         'validate_key DASHBOARD_SUBDOMAIN keepimport && ! validate_key DASHBOARD_SUBDOMAIN "-x" && ! validate_key DASHBOARD_SUBDOMAIN "A_B"'
    st "dashboard entry is MANAGED=no"     'c=$(render_dd_conf); grep -qx "MANAGED='"'"'no'"'"'" <<<"$c" && grep -qx "PROJECT='"'"'keepnotes'"'"'" <<<"$c" && grep -qx "# keepnotes-managed" <<<"$c"'
    st "port spec brackets IPv6"           'CFG[BIND_ADDRESS]=::1; [[ "$(port_spec)" == "[::1]:8095:8080" ]]'
    st "openssl present"                   'command -v openssl'
    st "openssl vault round-trip"          "KEY_FILE=$t/k SECRETS_FILE=$t/s; printf 'AUTH_PASS=eA==\n' | secrets_encrypt_to openssl $t/s && [[ \"\$(secrets_decrypt)\" == 'AUTH_PASS=eA==' ]]"
    st "portable encrypt round-trip"       "printf 'hello' | portable_encrypt 'passphrase-123' >$t/p && is_portable_backup $t/p && [[ \"\$(portable_decrypt $t/p 'passphrase-123')\" == hello ]]"
    st "portable wrong passphrase fails"   "! portable_decrypt $t/p 'wrong-passphrase' 2>/dev/null | grep -q hello"
    st "build cmd pins base + label"       'c=$(build_cmd); grep -qx -- "BASE_IMAGE=${CFG[BASE_IMAGE]}" <<<"$c" && grep -q "com.netgeek1.keepnotes.installer" <<<"$c"'
    st "disk: low list parses df"          'f=$(DISK_WARN_PCT=100 disk_low_list); [[ -n "$f" ]] && awk "NF==4" <<<"$f" | grep -q . ; [[ -z "$(DISK_WARN_PCT=0 disk_low_list)" ]]'
    st "old images: label-scoped prune"    'f=$(declare -f prune_old_images); grep -q "dangling=true" <<<"$f" && grep -q "label=com.netgeek1.keepnotes.installer" <<<"$f" && declare -f stack_build | grep -q prune_old_images'
    st "daily backup: cron entry"           '( CRON_FILE=$(mktemp); DRY_RUN=0; CFG[BACKUP_SCHEDULE]=03:07; CFG[BACKUP_FORMAT]=host; backup_schedule_apply >/dev/null 2>&1; grep -q "^7 3 \* \* \* root .*--scheduled-backup" "$CRON_FILE"; r=$?; CFG[BACKUP_SCHEDULE]=off; backup_schedule_apply >/dev/null 2>&1; [[ $r -eq 0 && ! -e "$CRON_FILE" ]] )'
    st "daily backup: status for the app"   '( d=$(mktemp -d); mkdir -p "$d/app" "$d/b"; CFG[DATA_DIR]=$d; CFG[BACKUP_DIR]=$d/b; ensure_config() { :; }; do_backup() { echo x >"$d/b/keepnotes-1.tar.gz"; }; scheduled_backup >/dev/null 2>&1; grep -q "\"ok\": true" "$d/app/backup-status.json" && do_backup() { echo "ERROR: No space left on device"; return 1; } && ! scheduled_backup >/dev/null 2>&1 && grep -q "\"ok\": false" "$d/app/backup-status.json" && grep -q "No space left" "$d/app/backup-status.json"; r=$?; rm -rf "$d"; exit $r )'
    st "old images: older version tags too" '( docker() { case "$1 $2" in "ps -a") echo "keepnotes:1.24.0";; "images --filter") printf "%s\n" keepnotes:1.25.0 keepnotes-browser:1.25.0 keepnotes:1.24.1 keepnotes-browser:1.24.1 keepnotes:1.24.0 "keepnotes:<none>";; "rmi keepnotes:1.24.1"|"rmi keepnotes-browser:1.24.1") echo "$2" >>"$T";; rmi*) return 1;; image*) echo "Total reclaimed space: 0B";; esac; }; current_app_version() { echo 1.25.0; }; T=$(mktemp); DRY_RUN=0; prune_old_images >/dev/null 2>&1; r=$(sort "$T" | tr "\n" " "); rm -f "$T"; [[ "$r" == "keepnotes-browser:1.24.1 keepnotes:1.24.1 " ]] )'
    st "build cmd nocache pulls"           'c=$(build_cmd nocache); grep -qx -- --no-cache <<<"$c" && grep -qx -- --pull <<<"$c"'
    if has_payload; then
        st "embedded payload checksum"     "extract_payload $t/src"
        st "embedded app version = header" "[[ \"\$(app_version_of $t/src)\" == \"\$(payload_field app)\" ]]"
        st "payload has app modules"       "[[ -f $t/src/app/notes.py && -f $t/src/app/links.py && -f $t/src/app/notify.py && -f $t/src/app/takeout.py && -f $t/src/app/vendor/Readability.js ]]"
        st "payload has PWA files"         "[[ -f $t/src/app/static/sw.js && -f $t/src/app/static/manifest.webmanifest && -f $t/src/app/static/icons/icon-192.png ]]"
        st "payload browser entrypoint"    "[[ -f $t/src/browser/start.sh ]] && sh -n $t/src/browser/start.sh"
    else
        st "source checkout next to script" 'is_source_dir "$SCRIPT_DIR"'
    fi
    rm -rf "$t"
    printf '\n  %s passed, %s failed\n' "$pass" "$fail"
    (( fail == 0 ))
}

app_self_test() {
    log_step "App tests inside image $(image_ref)"
    ensure_config
    docker run --rm --read-only --tmpfs /tmp --user 10001:10001 --entrypoint python3 -e KN_DATA=/tmp/kn \
        -e TMPDIR=/tmp -e KN_SECRET_KEY=self-test -e KN_NO_BACKGROUND=1 \
        "$(image_ref)" -m unittest discover -s /app/tests -v
}

# -----------------------------------------------------------------------------
# MAIN MENU
# -----------------------------------------------------------------------------
menu_action() {
    local rc
    set +e
    ( set -e; "$@" )
    rc=$?
    set -e
    (( rc == 0 )) || log_warn "Action '$1' ended with rc=$rc (see $LOG_FILE)"
    return 0
}

show_banner() {
    load_config
    local inst="${Y}not installed${NC}" ctr="docker not running" mode
    [[ -f "$(compose_file)" ]] && inst="${G}installed${NC}"
    if ! command -v docker >/dev/null 2>&1; then ctr="docker not installed (installed by 1)"
    elif docker_up; then ctr="$(container_state) / $(container_health)"; fi
    (( DRY_RUN )) && mode="${Y}DRY-RUN${NC}" || mode="${G}LIVE${NC}"
    printf '\n  %s+------------------------------------------------------------+%s\n' "$C" "$NC"
    printf '  %s|%s  %skeepnotes%s  v%-8s host: %-21s%s|%s\n' "$C" "$NC" "$B" "$NC" "$SCRIPT_VERSION" "$(hostname -s | cut -c1-21)" "$C" "$NC"
    printf '  %s+------------------------------------------------------------+%s\n' "$C" "$NC"
    printf '  State: %b   Container: %s   Mode: %b\n' "$inst" "$ctr" "$mode"
    disk_banner
}

main_menu() {
    while :; do
        show_banner
        printf '\n  %sSetup%s\n' "$B" "$NC"
        printf '   1) Full install / reconfigure\n   2) Settings (login, password, container)\n'
        printf '  %sOperate%s\n' "$B" "$NC"
        printf '   3) Apply             (re-render, build if needed, start)\n'
        printf '   4) Rebuild image     (no cache, re-pull base, start)\n'
        printf '   5) Start   6) Stop   7) Restart\n'
        printf '   8) Status            9) Logs (app, browser)\n'
        printf '   C) Counts            (users, notes, images, reminders, saved pages)\n'
        printf '   D) docker-dashboard  (write / refresh the custom-app entry)\n'
        printf '  %sMaintenance%s\n' "$B" "$NC"
        printf '   B) Backup   R) Restore...   U) Uninstall...   K) Disk use & cleanup\n'
        printf '   T) Toggle dry-run   S) Self-test   0) Quit\n\n'
        local ch f; read -rp "  Choice: " ch || exit 0
        case "${ch,,}" in
            1) menu_action full_install ;;
            2) menu_settings ;;
            3) menu_action stack_apply build ;;
            4) menu_action stack_apply nocache ;;
            5) menu_action stack_up ;;
            6) menu_action stack_stop ;;
            7) menu_action stack_restart ;;
            8) menu_action show_status ;;
            9) menu_logs ;;
            c) ensure_config; is_running || { log_warn "The app container is not running (menu 5)."; pause; continue; }
               link_counts | tr ' ' '\n' | sed 's/^/    /' ;;
            d) menu_action dashboard_register ;;
            b) printf '   1) This host only (default for BACKUP_FORMAT=%s)   2) Portable: passphrase-encrypted, any host\n' "${CFG[BACKUP_FORMAT]}"
               ask f "Backup type" "$([[ ${CFG[BACKUP_FORMAT]} == portable ]] && echo 2 || echo 1)"
               if [[ "$f" == 2 ]]; then BACKUP_FORMAT_OPT=portable; else BACKUP_FORMAT_OPT=host; fi
               menu_action do_backup; BACKUP_FORMAT_OPT="" ;;
            r) list_backups | head -n 5 | sed 's/^/    /'
               ask f "Archive to restore" "$(list_backups | head -n1)"
               [[ -n "$f" ]] && menu_action do_restore "$f" ;;
            u) menu_uninstall ;;
            k) menu_action disk_cleanup_menu ;;
            t) DRY_RUN=$(( 1 - DRY_RUN )); log_info "Dry-run is now $( ((DRY_RUN)) && echo ON || echo OFF)"; continue ;;
            s) menu_action self_test; docker_up && docker image inspect "$(image_ref)" >/dev/null 2>&1 && menu_action app_self_test ;;
            0|q) printf '\n  %sGoodbye!%s\n\n' "$G" "$NC"; _log_file INFO "Session ended"; exit 0 ;;
            *) printf '  %sInvalid choice%s\n' "$R" "$NC"; sleep 1; continue ;;
        esac
        SECRETS_LOADED=0
        pause
    done
}

# -----------------------------------------------------------------------------
# CLI
# -----------------------------------------------------------------------------
usage() {
    cat <<EOF
$SCRIPT_NAME v$SCRIPT_VERSION -- keepnotes (self-hosted Google Keep with saved page copies) installer and lifecycle manager

Usage: sudo $(basename "$SCRIPT_PATH") [options] [action]

Actions (default: interactive menu)
  --install              Full install / reconfigure (wizard, vault, Docker, account, build, start)
  --apply                Re-render compose, build the image if missing/changed, start
  --rebuild              Rebuild both images without cache (re-pulls the base images), start
  --start | --stop | --restart
  --status               Settings, container health, URL, counts, docker-dashboard entry
  --logs [N]             Last N app container log lines (default 100)
  --counts               Users, notes, images, reminders and saved-page counts
  --disk                 Disk use: free space, the data folder, keepnotes images, Docker totals
  --prune-images         Remove old (untagged) keepnotes images left by earlier updates
  --cleanup              Disk use, then cleanup choices (each asks first). The menu warns when a disk has 10% or
                         less free (DISK_WARN_PCT=n to change); builds stop below 3 GB free
  --diag [FILE]          Write a diagnostics report (secrets removed) to FILE
                         (default /var/log/keepnotes/diagnostics-<time>.txt, root-only)
  --dashboard            Write / refresh the docker-dashboard custom-app entry
  --settings             Settings menu (login, password, container)
  --show-config          Print container/host settings
  --set KEY VALUE        Change one container/host setting (see --show-config), then --apply
  --password             Set the first admin's password (vault + the running app; prompt, or one line from stdin)
  --backup [--portable]  Archive data + settings + vault to BACKUP_DIR. --portable: encrypted with a passphrase and
                         restorable on any host (BACKUP_FORMAT=portable makes that the default)
  --scheduled-backup     What the daily backup runs (BACKUP_SCHEDULE, cron): --backup, then its result for the app
  --restore FILE         Restore an archive (keyword RESTORE). Portable backups (.knbak) also restore onto a
                         machine with nothing installed: prerequisites, Docker, build and start included
  --passphrase-file FILE Portable backup passphrase (first line), for scripts; or set KN_BACKUP_PASSPHRASE
  --rekey                Re-encrypt the vault with the configured SECRETS_BACKEND
  --uninstall            Remove containers/image/build files (keyword UNINSTALL; data kept unless purged)
  --self-test            Run installer tests (no root needed)
  --build-standalone OUT Write a self-contained installer (this script + app source) to OUT
  --app-self-test        Run the app's tests inside the built image
  --version | -h, --help

Options
  --dry-run              Show what would change; change nothing
  --yes                  Accept defaults for all prompts (non-interactive)
  --source DIR           Repository checkout to build from (default: next to this script)
  --confirm KEYWORD      Pre-answer a typed confirmation (UNINSTALL, PURGE-DATA, RESTORE)

Examples
  sudo $(basename "$KN_INSTALL_BIN") --set BIND_ADDRESS 127.0.0.1 && sudo $(basename "$KN_INSTALL_BIN") --apply
  sudo $(basename "$KN_INSTALL_BIN") --set BROWSER_MEM_LIMIT 3g && sudo $(basename "$KN_INSTALL_BIN") --apply
  echo 'N3w-Passw0rd' | sudo $(basename "$KN_INSTALL_BIN") --password && sudo $(basename "$KN_INSTALL_BIN") --restart

Files
  $CONF_FILE    container/host settings (0600)
  $SECRETS_FILE             encrypted vault (first admin password, app encryption key)
  <DATA_DIR>/app/keepnotes.db                     users, notes, labels, reminders, link previews (SQLite)
  <DATA_DIR>/app/files/                           note images
  <DATA_DIR>/app/copies/l<id>/                    saved readable page copies and their images
  <DATA_DIR>/app/logs/app.log                     what the app did
  <DATA_DIR>/browser/                             browser profile (your site sign-ins; BROWSER_PROFILE=disk)
  $KN_LOG_DIR/installer-*.log    run logs (newest $LOG_KEEP kept)
EOF
}

check_root() {
    [[ $EUID -eq 0 ]] && return 0
    command -v sudo >/dev/null 2>&1 || die "Run as root (sudo not found)."
    exec sudo -E bash "$SCRIPT_PATH" "$@"
}

acquire_lock() {
    exec 9>"$KN_LOCK_FILE"
    flock -n 9 || die "Another $SCRIPT_NAME run is in progress ($KN_LOCK_FILE)."
}

main() {
    local action="menu" arg1=""; local -a set_kv=() orig=("$@")
    while (( $# )); do
        case "$1" in
            --install)       action=install ;;
            --apply)         action=apply ;;
            --rebuild)       action=rebuild ;;
            --start)         action=start ;;
            --stop)          action=stop ;;
            --restart)       action=restart ;;
            --status)        action=status ;;
            --logs)          action=logs; [[ "${2:-}" =~ ^[0-9]+$ ]] && { arg1=$2; shift; } ;;
            --settings)      action=settings ;;
            --show-config)   action=showconfig ;;
            --set)           action="set"; (( $# >= 3 )) || die "--set needs KEY VALUE"; set_kv=("$2" "$3"); shift 2 ;;
            --password)      action=password ;;
            --counts)        action=counts ;;
            --disk)          action=disk ;;
            --prune-images)  action=pruneimages ;;
            --cleanup)       action=cleanup ;;
            --diag)          action=diag; [[ -n "${2:-}" && "${2:0:2}" != "--" ]] && { arg1=$2; shift; } ;;
            --dashboard)     action=dashboard ;;
            --backup)        action=backup ;;
            --scheduled-backup) action=scheduledbackup ;;
            --portable)      BACKUP_FORMAT_OPT=portable ;;
            --host-bound)    BACKUP_FORMAT_OPT=host ;;
            --passphrase-file) PASSPHRASE_FILE_OPT=${2:-}; [[ -n "$PASSPHRASE_FILE_OPT" ]] || die "--passphrase-file needs FILE"; shift ;;
            --restore)       action=restore; arg1=${2:-}; [[ -n "$arg1" ]] || die "--restore needs FILE"; shift ;;
            --rekey)         action=rekey ;;
            --uninstall)     action=uninstall ;;
            --self-test)     action=selftest ;;
            --build-standalone) action=standalone; arg1=${2:-}; [[ -n "$arg1" ]] || die "--build-standalone needs OUT"; shift ;;
            --app-self-test) action=appselftest ;;
            --dry-run)       DRY_RUN=1 ;;
            --yes|-y)        ASSUME_YES=1 ;;
            --source)        SOURCE_OVERRIDE=${2:-}; [[ -n "$SOURCE_OVERRIDE" ]] || die "--source needs DIR"; shift ;;
            --confirm)       CONFIRM_KEYWORD=${2:-}; shift ;;
            --version)       printf '%s v%s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"; exit 0 ;;
            -h|--help)       usage; exit 0 ;;
            *)               die "Unknown option '$1' (see --help)" ;;
        esac
        shift
    done

    if [[ "$action" == selftest ]]; then
        set_default_config; CONFIG_LOADED=1
        if self_test; then exit 0; else exit 1; fi
    fi
    if [[ "$action" == standalone ]]; then
        set_default_config; CONFIG_LOADED=1
        build_standalone "$arg1"; exit 0
    fi

    check_root "${orig[@]}"
    init_logging
    acquire_lock
    _log_file INFO "================================================"
    _log_file INFO "$SCRIPT_NAME v$SCRIPT_VERSION started action=$action dry_run=$DRY_RUN"
    _log_file INFO "User: $(id -un) (real: $REAL_USER)  PID: $$"
    _log_file INFO "================================================"
    load_config

    case "$action" in
        menu)        is_tty || die "No terminal; use a CLI action (see --help)."; main_menu ;;
        install)     full_install ;;
        apply)       stack_apply build ;;
        rebuild)     stack_apply nocache ;;
        start)       require_installed; stack_up ;;
        stop)        stack_stop ;;
        restart)     require_installed; stack_restart ;;
        status)      show_status ;;
        logs)        show_logs "${arg1:-100}" ;;
        settings)    is_tty || die "Settings menu needs a terminal."; menu_settings ;;
        showconfig)  show_config ;;
        set)         set_conf_value "${set_kv[0]}" "${set_kv[1]}"; save_config
                     log_info "Run --apply to put it into effect." ;;
        password)    set_web_password; log_info "Run --restart to put it into effect." ;;
        counts)      require_installed; is_running || die "The app container is not running (--start)."; link_counts ;;
        disk)        require_installed; disk_report ;;
        pruneimages) prune_old_images ;;
        cleanup)     require_installed; disk_cleanup_menu ;;
        diag)        diag_report "${arg1:-}" ;;
        dashboard)   dashboard_register ;;
        backup)      do_backup ;;
        scheduledbackup) scheduled_backup ;;
        restore)     do_restore "$arg1" ;;
        rekey)       secrets_rekey ;;
        uninstall)   uninstall_stack ;;
        appselftest) app_self_test ;;
    esac
    _log_file INFO "Finished action=$action"
}

main "$@"
exit $?
: <<'__KN_PAYLOAD_END__'
__KN_PAYLOAD__ app=1.0.0 sha256=9f11c3d8ab2b8fc6407633c5a1d0cdfb4a9b7585bbee02283294533dc1650913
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
/05+6Pt++ns3V//EV/2hv3H97Q/8lv/iv+52v+2DX/wLg586/sZv/u+/em+v+d2f8+i3LX3lja/8
a49e+HXt293P+47Hv+8/fduvXnvhK//njeKf+77f+Cv8T3hfEHzb133NP/P+8dd819/42aW3yv/p
u/7tr//pH/qLf/J0MPnnf2Lwp77qX7xz+hN/6lt+99lPv/v7/tyrf/ds9V/8pX//d8//8h//yd/z
eeVf9APq/7/puV/T+uMP/+Dv+sk/XP43r33OP/yZ7/tf/9q/2/25r/iZ9offuvr8F934sfLa3/2V
X/QLXvyPp/Vv/aX/r6/t7V85r3/5P/zab/3cr1wbf3b5f/zZjTs/8o3Dn/3iqHv1e37ida/yeT/z
Zx81rn/xX936ntaNRsn7nrff/dk/8Y//4L/8i2/9se94+1cFNz/zrV/01c+99F2f+8G/80f++I9s
/C9Ln/G/fOWX/Y3Pe+vGl/z4Y//v/aNv/51f8i3v3Dj8Q/+V97u2vM/8ma/7wf/5Nz75Cz/9nbs/
+vU//vuna3c+Z/LFH/jS85d+/It/7jO+8eiP/v3/9rP+9Ve89XXdz/imv77+bf/rT/ySH/zC5i/+
Pz7nM37Zh3+g/gU/1vB/6g9739/4ur/9U//kY5/zX559XufxRz/4D7/4x76x/5nvXP2evQ/+kk98
3X/4kxuFV780/9u+6U99wxf829X2n18bfBMRcj+x+hm/59d/6Ote+cX/Re/D4WeGH3zp2t6f/unv
eee7Hr52cqNSP/jBH/qez/n+z/zjX/Yr+6Mn23/9J9996Sf+aONbap+798pnfkHri5q/6ujVH/lN
X/DKlR/7yaPPCL50+dv+5Xf+3C/8d9/7I3/hs//8O3/2s7/j877/21e/+ad+x3c3bpa+4ZvHn/E/
fWHj3/2eX/Pau1//LV/yB9dfefhnfvroM/705/y/f/Ev+8H/GP2LP1f51s//K3/5i769tvQbVv/T
L/8H3/Od3/Xmqx978cbnfu7v/ebf+y2fvfbkZ/77X1n6/G/78e/+H7+7ceX3XPtPz//El3535+b3
bPyuf/yLvu2Pfunf+4F/dfKz+b/xa88/svzoa79m5X8YfkPwB1493lv6w7/p8179zuj3/5r9n/zZ
L/z1P3L7r/y6z338uz547/uvfsEvHvzpH/zRH/3z/+7rPvzrv/n33v0Ff/PRP3r+xf/2F77x3X/p
z7S+9LN+4Dv+Zu/FL65+x1/uf+YP/O3h7vf+N/+/4k9/+Vd/9atvfMu3/NPg1vAX/LZ3l//6Lx78
4Gd/Wfsv/YrHS8+f3K9/3y//2z/88d/0v/+zf/Cdf+SVl7/vzmtv/qKbj377nXce/ZVvePzCm7/l
X/y5f772K398rfWB//Jbfsdn/bK/OKl3ws/84Jdf/y0bv/XDX3nlx/79n+/82OCvfM9/m/vg//4j
h5//0q/9usc//rXDL/h1j393Z7r19V/6jV/wL/8/Nz/nP578aPlP/jd/50NXf+sP/9KveP4D/7T8
8V/+u1d+7IPf9xmfd/VrP/5dH/mnb1T+YvPP/tFbr/y9YPUDP/38/pUHH/qaL//Cf/5z5//Vtw2/
+8Xv+qnVf/PaB74q/JK/9X++ffCPOoWH37Px6A9/oPuB/2HlpV/yO37yX/2x3/+4+hf+07f+oR8q
/9Xbnb//2f/+8d9/4//81i8//u4/8bc+/+S1f/0r/qe3/2Dhd37f7/3Kv/+/lSdf+6Pdz/rVX/Y3
ftc/+avf/ge+7DsOPvBv73/WP/oNX/Gtf/Onj77s677+9/2rM/87f+aH3/iL3/6b/9Gv+O6/9tdL
X/PLdv/I82vf+Z1v/4fTL/nQK6/9qv7R9g//nv/jW/7a8x+ovrv08q//uc/7nl/9/dXXK5O/s37w
jcEf+LrqN/+2L3jx9/7QP934tb/0J/7N3/7EH/6+W69e/Vcf+gd3z8+/5Nt/6oe/9zf/6hc2f+1n
fsH/9uo3f1/09V/6R7/31r/9HV//gS/59jD4YPnBD/yCt/67r/+s79/6/M/7mre/7Is+8PfXCh/4
wc7HPvBNf/U7P/Al/w+nwOYf+tYv/NA/+fLf+Pv/n9/4HR/8og/vfOHan/7N3/VDnz34DTd2f8t/
/Q0f+v2/qfmz/+FfL3/ur3zwS77rq6vf8QO/4M4vrb51/K9rn/nK3/pjn/hnv/PX/Jsf/uvhz33D
L9reGH/wt/6Hr/2/2HsPgKaWrWF00xFEsBdUYlABgdARKdJBkCYgRUAIIUAkJJhCbzasiA2x0uyi
gigoKkVRVCxYUMGGqFgoIl1peTM7hYDoOed+97vv/9+73nvI3tNnrTWrzZrZiWPfliQNbl5pfnjv
+p8pbyRufR5zXEQSI7VttfPGxEeHEP+xNWIWt0Vk6G4m932kLqqu/XLl9bT85ivVMy7eajSZ2pe5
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
__KN_PAYLOAD_END__
