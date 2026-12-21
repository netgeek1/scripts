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

readonly SCRIPT_VERSION="1.0.1"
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
        st "app requirements fully pinned" "! grep -vE '^([[:space:]]*#.*|[[:space:]]*|[A-Za-z0-9_.-]+==[0-9][A-Za-z0-9_.]*)$' $t/src/app/requirements.txt"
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
__KN_PAYLOAD__ app=1.0.1 sha256=ee10225c404cbfbee59674c2da98f05af50a33951cfe5f6823d1c05606c7f852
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
c3an2jj6k3/qB77pD3/D7/tZv3AwfrH7l/7Wx2/8zd/T/J76Tzx46xu+pf0zWv/Oydt/4Vd/y1s3
fuhvnXx9+G2r3/s//q5/8RP+8R/6C3/mG//0R3/8G3/7N//h37r+K//Rr//+5t3yL/6Vk6//T35a
8x//5l/yzse/6Ht+5u/YfOvpH/2Rk6//I9/0f/sp/9af/GfxP/wT1d/wk//in/8Zv7W+8n9a/+c/
53/4gd/1fe+//Z2v3/mJP/G3/Mrf8j3fuPHin/wHv7D8k7/3h7//P/r+5o3ffOufv/o3v+37u3d/
YOs3/t2f9L2/59v++h/7n87+aeEv/9LLL64++wU/f+0/HP3i8P/y9unByu/+1d/89u+Kf9svOfxb
//Sn/aq/cP8v/rKf+Pw3ft2jP3zzW37K8I/8yb/6V//0P/7uL/yqX/lbHv64//bZ33n19X/7J7z3
/X/uj7a/7cf/sd/+3/Zf/9bab//zg2/4Y39ltP+H/s3/V+lHfvbP+3lvv/c93/P3wnujH/drP179
Sz9l+Ce/8Wd1/tzPfb7y6tnjxg/+nL/yX375V/83f/9/+F3/+Vtv/uCDd97/SXef/boHHz37i7/4
+Wvv/5p/+Cf+wcYv/OGN9uf+9e/59T/+3/qz00Y3+oav+9m3f83Wv/eF77jxQ//7n+7+0PAv/sC/
7X/df/MXjn/yG7/0u5//8C8Yfcsve/6burOdX/Rtv/xb/sf/+91v+mdnf7XyB/7N//7zN/+9//Kn
f/urn/t7lS//nN+09kNf94Nf/803f8GXv++Lf++96p9t/fHfc++tvx6uf+5HXj288eTzP/9n/7R/
8C8u/43vHX3/69/3j9b/13c+913Rz/zv/ucPj/5Ot/j0B7ae/e7P9T73H6698VN//d/6n37vb3te
+zP//Df8zj9V+a/ud//GN/7vz//Ge//zb/jZp9//+/+7n3z2zv/yc/+TD39H8d//wd/yHX/j/1H5
/7H3JoBQdu3j8G0XifZFZRoVwtiXLNmJbCFLiMFgMmY0i31r0ypt0oq0p5CiVJZSKi1UKtqk0mJJ
9rLNd849iyH1PM/7e3/v9/9/39v7Pua+z3Kdc67rOtd2lpux9jVJaMOsF4ean548O+uMN9JjJ/Q1
xeZgXW/QrI1JxzuiFPL6ql0fnNz9deXlmue4xLnOl+Zr5uWt6Y+YsdDUaj05SL86/eOBmvmIeqzY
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
__KN_PAYLOAD_END__
