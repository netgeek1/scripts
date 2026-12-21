#!/usr/bin/env bash
# =============================================================================
#  keep-to-wallabag-installer.sh
#  Installer and lifecycle manager for keep-to-wallabag: moves the links saved in Google Keep (from a Google
#  Takeout export) into wallabag. Two containers: the keep-to-wallabag web app (upload the Takeout zip, import
#  through the wallabag API, check what wallabag fetched, "Needs you" list) and a Chromium "browser" container
#  on a virtual screen that loads the pages wallabag's server could not fetch and that you can watch and sign
#  in to sites with (noVNC in the web UI) (Docker)
#
#  Version   : SCRIPT_VERSION below is the authoritative version string
#  Changelog : CHANGELOG.md (per-version history)
#  Docs      : README.md
#  Author    : netgeek1 & Claude (Anthropic)
#
#  Usage     : sudo ./keep-to-wallabag-installer.sh              interactive menu
#              sudo ./keep-to-wallabag-installer.sh --install    full install / reconfigure
#              sudo ./keep-to-wallabag-installer.sh --help       all CLI flags
#
#  Requires  : bash 4.4+, Ubuntu or Debian (amd64/arm64), root (re-execs via sudo)
#              Self-contained: the app source (Dockerfile + app/ + browser/) is embedded at the
#              end of this file. Docker and other prerequisites are installed when missing.
#  License   : MIT
# =============================================================================
set -Eeuo pipefail
umask 022

readonly SCRIPT_VERSION="1.0.1"
readonly SCRIPT_NAME="keep-to-wallabag-installer"
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"
readonly SCRIPT_DIR

# -----------------------------------------------------------------------------
# PATHS (overridable via environment for testing; normal use leaves these alone)
# -----------------------------------------------------------------------------
KW_CONF_DIR="${KW_CONF_DIR:-/etc/keep-to-wallabag}"
KW_STATE_DIR="${KW_STATE_DIR:-/var/lib/keep-to-wallabag-installer}"
KW_LOG_DIR="${KW_LOG_DIR:-/var/log/keep-to-wallabag}"
KW_INSTALL_BIN="${KW_INSTALL_BIN:-/usr/local/sbin/keep-to-wallabag}"
KW_LOCK_FILE="${KW_LOCK_FILE:-/run/keep-to-wallabag-installer.lock}"

CONF_FILE="$KW_CONF_DIR/keep-to-wallabag.conf"
SECRETS_FILE="$KW_CONF_DIR/secrets.enc"
KEY_FILE="$KW_CONF_DIR/.secrets.key"
LOG_KEEP=20

readonly PROJECT_NAME="keep-to-wallabag"
readonly CONTAINER_PORT=8080
readonly PAYLOAD_MARK="__K2W_PAYLOAD__"
readonly PAYLOAD_END="__K2W_PAYLOAD_END__"   # payload sits in a never-executed heredoc (shellcheck-clean)
# Pinned default. Override with --set BASE_IMAGE ...
readonly DEFAULT_BASE_IMAGE="python:3.13-slim-bookworm"
readonly DEFAULT_BROWSER_BASE_IMAGE="debian:bookworm-slim"
# docker-dashboard integration (custom app folder); its own config may move STACKS_DIR
DD_CONF_FILE="${DD_CONF_FILE:-/etc/docker-dashboard/dashboard.conf}"

# -----------------------------------------------------------------------------
# CONFIG MODEL (host/container settings -> $CONF_FILE). The wallabag connection, links and run history live
# in the app's data volume (DATA_DIR/app); the browser profile (your site sign-ins) in DATA_DIR/browser.
# -----------------------------------------------------------------------------
CONF_KEYS=( INSTALL_DIR DATA_DIR BACKUP_DIR BACKUP_KEEP BACKUP_SCHEDULE BIND_ADDRESS HOST_PORT CONTAINER_NAME IMAGE_NAME
            BASE_IMAGE BUILD_NETWORK
            BROWSER_PROFILE BROWSER_BASE_IMAGE BROWSER_MEM_LIMIT TIMEZONE AUTH_USER SERVICE_USER SERVICE_UID SERVICE_GID
            RESTART_POLICY MEM_LIMIT LOG_MAX_SIZE LOG_MAX_FILE SECRETS_BACKEND BACKUP_FORMAT BACKUP_PASSPHRASE_FILE
            DASHBOARD_LINK DASHBOARD_SUBDOMAIN )
declare -A CFG=()
declare -A CONF_HELP=(
    [INSTALL_DIR]="Build context + compose file location"
    [DATA_DIR]="Persistent data: app/ (settings, links database, logs) + browser/ (browser profile); service account only"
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
    [AUTH_USER]="Basic-auth username for the web UI (empty = no login; password is kept in the vault)"
    [SERVICE_USER]="Service account the container runs as (nologin, not in docker group)"
    [SERVICE_UID]="Fixed UID for a new service account (empty = system-assigned)"
    [SERVICE_GID]="Fixed GID for a new service account (empty = system-assigned)"
    [RESTART_POLICY]="unless-stopped | always | on-failure | no"
    [MEM_LIMIT]="App container memory limit, e.g. 384m (empty = none)"
    [LOG_MAX_SIZE]="docker json-file log size before rotation, e.g. 10m"
    [LOG_MAX_FILE]="docker log files to keep"
    [SECRETS_BACKEND]="auto | systemd-creds | openssl (vault for the web UI password and the app's encryption key)"
    [BACKUP_FORMAT]="host (restores on this host) | portable (passphrase-encrypted, restores on any host)"
    [BACKUP_PASSPHRASE_FILE]="Root-only file holding the portable-backup passphrase, for unattended backups (empty = ask)"
    [DASHBOARD_LINK]="auto | yes | no: add a docker-dashboard custom-app entry (name, card, wildcard cert) when it is installed"
    [DASHBOARD_SUBDOMAIN]="docker-dashboard name for the web UI (-> https://<name>.<domain>)"
)

# -----------------------------------------------------------------------------
# SECRETS MODEL (encrypted -> $SECRETS_FILE)
# -----------------------------------------------------------------------------
SECRET_KEYS=( AUTH_PASS APP_KEY )   # APP_KEY encrypts the wallabag client secret and password the app stores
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
    mkdir -p "$KW_LOG_DIR"
    chmod 750 "$KW_LOG_DIR"
    LOG_FILE="$KW_LOG_DIR/installer-$(date +%F_%H-%M-%S).log"
    : >"$LOG_FILE"
    chmod 640 "$LOG_FILE"
    local old
    while IFS= read -r old; do rm -f -- "$old"; done < <(ls -1t "$KW_LOG_DIR"/installer-*.log 2>/dev/null | tail -n +$((LOG_KEEP + 1)))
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
    tmp=$(mktemp "$(dirname "$path")/.k2w-tmp.XXXXXX")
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
        AUTH_USER)                       valid_webuser "$v" ;;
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
        [INSTALL_DIR]="/opt/keep-to-wallabag"
        [DATA_DIR]="/opt/keep-to-wallabag/data"
        [BACKUP_DIR]="/var/backups/keep-to-wallabag"
        [BACKUP_KEEP]="10"
        [BACKUP_SCHEDULE]="off"
        [BIND_ADDRESS]="0.0.0.0"
        [HOST_PORT]="8093"
        [CONTAINER_NAME]="keep-to-wallabag"
        [IMAGE_NAME]="keep-to-wallabag"
        [BASE_IMAGE]="$DEFAULT_BASE_IMAGE"
        [BUILD_NETWORK]="default"
        [BROWSER_PROFILE]="disk"
        [BROWSER_BASE_IMAGE]="$DEFAULT_BROWSER_BASE_IMAGE"
        [BROWSER_MEM_LIMIT]="2g"
        [TIMEZONE]="$(detect_timezone)"
        [AUTH_USER]=""
        [SERVICE_USER]="keepwallabag"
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
        [DASHBOARD_SUBDOMAIN]="keepimport"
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
        printf '# Edit with the menu (Settings) or: %s --set KEY VALUE\n' "$(basename "$KW_INSTALL_BIN")"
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
# SECRETS VAULT (web UI password)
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
        printf '# keep-to-wallabag-secrets v1 backend=%s\n' "$backend"
        case "$backend" in
            systemd-creds) systemd-creds encrypt --name=keep-to-wallabag-secrets - - ;;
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
    [[ "$hdr" == "# keep-to-wallabag-secrets v1 backend="* ]] || return 1
    backend=${hdr##*backend=}
    case "$backend" in
        systemd-creds) tail -n +2 "$SECRETS_FILE" | systemd-creds decrypt --name=keep-to-wallabag-secrets - - ;;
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
        log_warn "Web UI login is OFF (AUTH_USER empty). Anyone who can reach port ${CFG[HOST_PORT]} can read and change your wallabag through it."
    elif [[ -z "${SECRETS[AUTH_PASS]:-}" ]]; then
        if (( DRY_RUN )); then log_info "[dry-run] would generate a web UI password for '${CFG[AUTH_USER]}'"
        else
            pw=$(openssl rand -base64 18 | tr -d '\n/+=' | cut -c1-16)
            SECRETS[AUTH_PASS]=$pw; changed=1
        fi
    else
        log_ok "Web UI login '${CFG[AUTH_USER]}': password present in the vault ($(secrets_file_backend))"
    fi
    (( changed )) && save_secrets
    if [[ -n "$pw" ]]; then
        printf '%s\n' "$pw" | write_file "$KW_CONF_DIR/initial-web-password" 600 root:root
        log_ok "Generated web UI password for '${CFG[AUTH_USER]}': ${B}${pw}${NC}"
        log_info "Also saved to $KW_CONF_DIR/initial-web-password (root-only). Change it with menu 2 > 3 or --password, then delete that file."
    fi
    return 0
}

# set_web_password  -- prompt (or stdin with --yes) for a new web UI password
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
    run rm -f -- "$KW_CONF_DIR/initial-web-password"
    log_ok "Web UI password updated (takes effect on restart)."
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
                                          --shell /usr/sbin/nologin --comment "keep-to-wallabag service account")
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

# Embedded source: the end of this file holds "__K2W_PAYLOAD__ app=X sha256=Y" followed by a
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
        PAYLOAD_TMP=$(mktemp -d "${TMPDIR:-/tmp}/k2w-src.XXXXXX")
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
    [[ "$SCRIPT_PATH" == "$KW_INSTALL_BIN" ]] && return 0
    run install -m 0755 "$SCRIPT_PATH" "$KW_INSTALL_BIN"
    run cp -f "$SCRIPT_PATH" "${CFG[INSTALL_DIR]}/src/$(basename "$SCRIPT_PATH")"
    log_ok "Installer available as $KW_INSTALL_BIN"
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
# The web UI password and the app encryption key are injected by the installer at start time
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
      KW_AUTH_USER: "${CFG[AUTH_USER]}"
      KW_SECRET_KEY: "\${KW_SECRET_KEY:?start with $SCRIPT_NAME (it injects the app encryption key)}"
EOF
    if browser_on; then
        printf '      KW_BROWSER_CDP: "http://browser:9223"\n      KW_BROWSER_VNC_HOST: "browser"\n'
    fi
    if [[ -n "${CFG[AUTH_USER]}" ]]; then
        printf '      KW_AUTH_PASS: "${KW_AUTH_PASS:?start with %s (it injects the web UI password)}"\n' "$SCRIPT_NAME"
    fi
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

# compose_run ARGS...  -- docker compose for this project; web UI password + app key injected via the environment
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
    if [[ -n "${CFG[AUTH_USER]}" ]]; then
        [[ -n "${SECRETS[AUTH_PASS]:-}" ]] || die "Web UI password missing from the vault (run --password or --install)."
        KW_SECRET_KEY="${SECRETS[APP_KEY]}" KW_AUTH_PASS="${SECRETS[AUTH_PASS]}" docker compose "${g[@]}" "$@"
    else
        KW_SECRET_KEY="${SECRETS[APP_KEY]}" docker compose "${g[@]}" "$@"
    fi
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
                --label "com.netgeek1.keep-to-wallabag.installer=$SCRIPT_VERSION")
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
                --label "com.netgeek1.keep-to-wallabag.installer=$SCRIPT_VERSION")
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

# prune_old_images -- each build tags its images with the version (keep-to-wallabag:1.0.0, keep-to-wallabag-browser:1.0.0),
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
    done < <(docker images --filter "label=com.netgeek1.keep-to-wallabag.installer" \
                 --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -v ':<none>$' | sort -u)
    (( DRY_RUN )) && { log_info "[dry-run] docker image prune --filter dangling=true --filter label=com.netgeek1.keep-to-wallabag.installer"; return 0; }
    out=$(docker image prune -f --filter dangling=true --filter label=com.netgeek1.keep-to-wallabag.installer 2>&1) || {
        log_warn "Could not remove untagged keep-to-wallabag images: $out"; }
    freed=$(grep -i 'reclaimed space' <<<"$out" | sed 's/.*: *//')
    log_ok "Old keep-to-wallabag images removed: $n older version tag(s)${freed:+, untagged ones freed $freed}; kept the current ($(current_app_version))${kept:+ and $kept a container still uses}"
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
    printf '   1) Old keep-to-wallabag images        (safe: this app'"'"'s older versions no container uses)\n'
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

# disk_report -- where the space goes: the data folder, its parts, keep-to-wallabag images, Docker's totals
disk_report() {
    log_step "Disk use"
    local d="${CFG[DATA_DIR]}"
    printf '\n  %sFree space%s\n' "$B" "$NC"
    df -h "$d" "${CFG[INSTALL_DIR]}" "$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)" 2>/dev/null \
        | awk 'NR==1 || !seen[$1]++' | sed 's/^/    /'
    printf '\n  %sData folder %s%s\n' "$B" "$d" "$NC"
    du -sh "$d"/* 2>/dev/null | sort -rh | head -n 12 | sed 's/^/    /'
    printf '\n  %skeep-to-wallabag images (old untagged ones show as <none>)%s\n' "$B" "$NC"
    docker image ls --filter label=com.netgeek1.keep-to-wallabag.installer \
        --format '    {{.Repository}}:{{.Tag}}  {{.Size}}  {{.CreatedSince}}' 2>/dev/null
    printf '\n  %sDocker totals%s\n' "$B" "$NC"
    docker system df 2>/dev/null | sed 's/^/    /'
    printf '\n  Remove old keep-to-wallabag images: sudo %s --prune-images\n' "$(basename "$SCRIPT_PATH")"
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
    log_info "Web UI: ${B}http://${ip}:${CFG[HOST_PORT]}/${NC}$([[ -n "${CFG[AUTH_USER]}" ]] && printf '  (login: %s)' "${CFG[AUTH_USER]}")"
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
    printf '    %-16s %s\n' "Login" "$([[ -n "${CFG[AUTH_USER]}" ]] && echo "${CFG[AUTH_USER]} (basic auth)" || echo "OFF")"
    printf '    %-16s %s\n' "Data" "${CFG[DATA_DIR]}"
    printf '    %-16s %s\n' "Links" "$(link_counts | sed 's/ /  /g')"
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

state_get() { cat "$KW_STATE_DIR/$1" 2>/dev/null || true; }
state_set() { (( DRY_RUN )) && return 0; mkdir -p "$KW_STATE_DIR"; printf '%s\n' "$2" >"$KW_STATE_DIR/$1"; }

# diag_report [FILE]  -- app diagnostics (secrets removed) plus host and container facts, to a root-only file
diag_report() {
    ensure_config
    local out=${1:-$KW_LOG_DIR/diagnostics-$(date +%Y%m%d-%H%M%S).txt}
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
    log_ok "Diagnostics report: $out ($(wc -l <"$out") lines; wallabag secrets removed -- read it before sharing)"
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
# Written by $SCRIPT_NAME v$SCRIPT_VERSION. keep-to-wallabag's own installer starts and updates it
# (MANAGED='no'); docker-dashboard only adds the name, card, DNS entry, certificate and health checks.
# Remove this line to keep your own edits: $SCRIPT_NAME then leaves this file alone.
# keep-to-wallabag-managed
TITLE='Keep to wallabag'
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
DESCRIPTION='Import Google Keep links into wallabag'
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
    if [[ -f "$f" ]] && ! grep -qx '# keep-to-wallabag-managed' "$f"; then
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
    if grep -qx '# keep-to-wallabag-managed' "$f"; then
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
readonly PORTABLE_MAGIC="K2W-BACKUP v1 portable"
readonly PORTABLE_ITER=600000
readonly PASSPHRASE_MIN=12

# list_backups  -- newest first, both formats
list_backups() {
    [[ -d "${CFG[BACKUP_DIR]}" ]] || return 0
    find "${CFG[BACKUP_DIR]}" -maxdepth 1 -type f \( -name 'keep-to-wallabag-*.tar.gz' -o -name 'keep-to-wallabag-*.k2wbak' \) \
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
    local out; out="${CFG[BACKUP_DIR]}/keep-to-wallabag-$(date +%Y%m%d-%H%M%S).tar.gz"
    run install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    local -a items=("${CFG[DATA_DIR]#/}" "${CONF_FILE#/}")
    [[ -f "$SECRETS_FILE" ]] && items+=("${SECRETS_FILE#/}")
    [[ -f "$KEY_FILE" ]] && items+=("${KEY_FILE#/}")
    # the browser profile (site sign-ins, cache) and uploaded/temporary Takeout files are left out
    local -a ex=(--exclude="${CFG[DATA_DIR]#/}/browser" --exclude="${CFG[DATA_DIR]#/}/app/uploads"
                 --exclude="${CFG[DATA_DIR]#/}/app/tmp")
    if (( DRY_RUN )); then run tar -czf "$out" "${ex[@]}" -C / "${items[@]}"; return 0; fi
    ( umask 077; tar -czf "$out" "${ex[@]}" -C / "${items[@]}" )
    chmod 600 "$out"
    log_ok "Backup written: $out ($(du -h "$out" | cut -f1))"
    log_warn "The archive holds the vault with its key (and so the wallabag client secret and password the app stores): keep it private."
    [[ "$(secrets_file_backend)" == systemd-creds ]] && \
        log_warn "Vault backend is systemd-creds (host/TPM-bound): this backup restores on THIS host only. Use --backup --portable to restore elsewhere."
    prune_backups
}

# Daily automatic backups (BACKUP_SCHEDULE, off by default): a cron entry runs `--scheduled-backup`, which makes a normal backup (host or
# portable, per BACKUP_FORMAT; pruned to BACKUP_KEEP) and writes the result to the app's data folder
# (backup-status.json), so the app shows the last backup and alerts when one failed.
CRON_FILE=${CRON_FILE:-/etc/cron.d/keep-to-wallabag-backup}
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
    line="$((10#$mm)) $((10#$hh)) * * * root $KW_INSTALL_BIN --scheduled-backup >>/var/log/keep-to-wallabag-backup.log 2>&1"
    if (( DRY_RUN )); then log_info "[dry-run] $CRON_FILE: $line"; return 0; fi
    printf '# keep-to-wallabag daily backup (BACKUP_SCHEDULE=%s); written by the installer\nSHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n%s\n' \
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
    file=$(ls -1t "${CFG[BACKUP_DIR]}"/keep-to-wallabag-* 2>/dev/null | head -n 1)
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
#   --passphrase-file, then $KW_BACKUP_PASSPHRASE, then BACKUP_PASSPHRASE_FILE, then a prompt
get_passphrase() {
    local __var=$1 mode=$2 __p="" __src="" __b=""
    if [[ -n "$PASSPHRASE_FILE_OPT" ]]; then __src=$PASSPHRASE_FILE_OPT
    elif [[ -n "${KW_BACKUP_PASSPHRASE:-}" ]]; then __p=$KW_BACKUP_PASSPHRASE
    elif [[ -n "${CFG[BACKUP_PASSPHRASE_FILE]:-}" && -f "${CFG[BACKUP_PASSPHRASE_FILE]}" ]]; then __src=${CFG[BACKUP_PASSPHRASE_FILE]}
    fi
    if [[ -n "$__src" ]]; then
        [[ -r "$__src" ]] || die "Cannot read passphrase file $__src"
        [[ "$(stat -c %a "$__src")" =~ ^[4-7]00$ ]] || log_warn "$__src is readable by others; chmod 600 it."
        IFS= read -r __p <"$__src" || true
    elif [[ -z "$__p" ]]; then
        is_tty || die "A portable backup needs a passphrase: --passphrase-file FILE, KW_BACKUP_PASSPHRASE, or BACKUP_PASSPHRASE_FILE."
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
    local out; out="${CFG[BACKUP_DIR]}/keep-to-wallabag-$(date +%Y%m%d-%H%M%S).k2wbak"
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
    log_info "  sudo ./keep-to-wallabag-installer.sh --restore $(basename "$out")"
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
    if grep -vqE "^(${CFG[DATA_DIR]#/}(/.*)?|${KW_CONF_DIR#/}(/.*)?)$" <<<"$list"; then
        die "Archive contains paths outside ${CFG[DATA_DIR]} and $KW_CONF_DIR; refusing."
    fi
    local vb; vb=$(tar -xzOf "$file" "${SECRETS_FILE#/}" 2>/dev/null | head -n1 | sed -n 's/.*backend=//p')
    [[ "$vb" == systemd-creds ]] && log_warn "This archive's vault is host/TPM-bound (systemd-creds): it restores only on the host that made it."
    log_warn "This replaces ${CFG[DATA_DIR]} (wallabag connection, links database) and the installer vault/settings."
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
    st=$(mktemp -d "${TMPDIR:-/tmp}/k2w-restore.XXXXXX"); chmod 700 "$st"
    # shellcheck disable=SC2064
    trap "rm -rf -- '$st'; trap - RETURN" RETURN
    portable_decrypt "$file" "$pp" 2>/dev/null | tar -xzf - -C "$st" --no-same-owner 2>/dev/null \
        || die "Cannot decrypt $file: wrong passphrase, or the file is damaged."
    [[ -f "$st/manifest" && -f "$st/secrets.env" && -d "$st/data" && -f "$st/SHA256SUMS" ]] \
        || die "$file is not a complete keep-to-wallabag backup."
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
        log_info "Keeping this host's container settings ($CONF_FILE); restoring the data, web UI password and app key."
    fi
    log_warn "This replaces ${CFG[DATA_DIR]} (wallabag connection, links database), the web UI password and the app key."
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
    install -d -m 0700 "$KW_CONF_DIR"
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
    log_info "Entries already in wallabag stay there (tags keep-import / keep-import-failed); remove them there if you want."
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
    run rm -f -- "$KW_INSTALL_BIN"
    dashboard_unregister
    log_ok "keep-to-wallabag removed."
    if confirm "Also purge data, settings and the vault (links database, wallabag connection, browser profile)?" n; then
        log_warn "Purging is permanent. Make a backup first if unsure (--backup)."
        if confirm_typed PURGE-DATA; then
            safe_path "${CFG[DATA_DIR]}" && run rm -rf -- "${CFG[DATA_DIR]}"
            run rm -f -- "$CONF_FILE" "$SECRETS_FILE" "$KEY_FILE" "$KW_CONF_DIR/initial-web-password"
            run rmdir --ignore-fail-on-non-empty "${CFG[INSTALL_DIR]}" "$KW_CONF_DIR" 2>/dev/null || true
            run rm -rf -- "$KW_STATE_DIR"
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
    log_step "Install / reconfigure keep-to-wallabag"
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
    log_info "Next, in the web UI: Settings (wallabag URL, API client ID/secret, username, password), Save, Test;"
    log_info "      Dashboard: drop your Google Takeout zip, then Start import. Pages that need a sign-in or a"
    log_info "      CAPTCHA land in 'Needs you': deal with them in the Browser view.  QUICKSTART.md walks through it."
    log_info "Manage it later with: sudo $(basename "$KW_INSTALL_BIN")"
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
    printf '\n  %sWeb UI login%s (HTTP basic auth; the app holds your wallabag login)\n' "$B" "$NC"
    local def=${CFG[AUTH_USER]} v
    [[ -f "$CONF_FILE" ]] || def=${def:-admin}
    while :; do
        ask v "Login username ('-' = no login)" "${def:--}"
        [[ "$v" == "-" ]] && v=""
        valid_webuser "$v" && break
        log_warn "Letters, digits and _ . @ - only (max 64)."
        (( ASSUME_YES )) || ! is_tty && die "Invalid AUTH_USER '$v'"
    done
    CFG[AUTH_USER]=$v
    [[ -z "$v" ]] && { log_warn "No login: anyone who can reach the port can read and change your wallabag through it."; return 0; }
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
            (( DRY_RUN )) || { install -d -m 0700 "$KW_CONF_DIR"; save_secrets; }
            run rm -f -- "$KW_CONF_DIR/initial-web-password"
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
        printf '   2) Web UI login        (username on/off, then restart)\n'
        printf '   3) Web UI password     (change or generate, then restart)\n'
        printf '   V) View settings       0) Back\n'
        local ch; read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) menu_host_settings ;;
            2) wizard_login; save_config; [[ -f "$(compose_file)" ]] && menu_action stack_apply nobuild ;;
            3) menu_action set_web_password; [[ -f "$(compose_file)" ]] && menu_action stack_restart ;;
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
        4) ls -1t "$KW_LOG_DIR"/installer-*.log 2>/dev/null | head -n 10 | sed 's/^/  /'
           local f; f=$(ls -1t "$KW_LOG_DIR"/installer-*.log 2>/dev/null | sed -n 2p)
           [[ -n "$f" ]] && { printf '\n  %sPrevious run: %s%s\n' "$B" "$f" "$NC"; tail -n 40 "$f" | sed 's/^/  /'; } ;;
    esac
    return 0
}

menu_uninstall() {
    printf '\n   1) Uninstall keep-to-wallabag (keyword UNINSTALL; data kept unless purged)\n   0) Back\n'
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
    st "port 8093 valid / 70000 invalid"   'valid_port 8093 && ! valid_port 70000 && ! valid_port 0'
    st "bind 0.0.0.0 / ::1 valid"          'valid_bind 0.0.0.0 && valid_bind ::1 && ! valid_bind 999.1.1.1'
    st "web user rules"                    'valid_webuser "" && valid_webuser user@x.net && ! valid_webuser "a b" && ! valid_webuser "a:b"'
    st "safe_path refuses /, /opt, /home/x" '! safe_path / && ! safe_path /opt && ! safe_path /home/username && safe_path /opt/keep-to-wallabag'
    st "safe_path refuses .."              '! safe_path /opt/x/../etc'
    st "abs path rejects spaces / \$"      '! valid_abs_path "/opt/a b" && ! valid_abs_path "/opt/\$x" && valid_abs_path /opt/x'
    st "image pin accepts digest"          "valid_image python:3.13-slim-bookworm && valid_image \"python:3.13@sha256:$(printf 'a%.0s' {1..64})\""
    # (render once into a variable: 'render | grep -q' trips pipefail when grep closes the pipe early)
    st "compose renders without login"     'CFG[AUTH_USER]=""; c=$(render_compose); grep -q "KW_AUTH_USER: \"\"" <<<"$c" && ! grep -q KW_AUTH_PASS <<<"$c"'
    st "compose requires injected password" 'CFG[AUTH_USER]=user; c=$(render_compose); grep -qF "KW_AUTH_PASS: \"\${KW_AUTH_PASS:?" <<<"$c"'
    st "compose hardened"                  'c=$(render_compose); grep -q "read_only: true" <<<"$c" && grep -q cap_drop <<<"$c" && grep -q no-new-privileges <<<"$c"'
    st "compose has no secrets"            'SECRETS[AUTH_PASS]=topsecret123; SECRETS[APP_KEY]=appkey987; CFG[AUTH_USER]=user; c=$(render_compose); ! grep -q topsecret123 <<<"$c" && ! grep -q appkey987 <<<"$c"'
    st "compose requires injected app key" 'c=$(render_compose); grep -qF "KW_SECRET_KEY: \"\${KW_SECRET_KEY:?" <<<"$c"'
    st "compose has app + browser services" 'c=$(render_compose); grep -q "^  app:" <<<"$c" && grep -q "^  browser:" <<<"$c" && ! grep -q "^  kometa:" <<<"$c"'
    st "app data volume only"              'c=$(render_compose); a=$(sed -n "/^  app:/,/^  browser:/p" <<<"$c"); grep -qF "${CFG[DATA_DIR]}/app:/data\"" <<<"$a" && [[ $(grep -c ":/data" <<<"$a") -eq 1 ]]'
    st "app gets disk warning threshold"   'c=$(render_compose); grep -qF "DISK_WARN_PCT: \"10\"" <<<"$c"'
    st "browser service: no ports, hardened" 'c=$(render_compose); b=$(sed -n "/^  browser:/,\$p" <<<"$c"); [[ -n "$b" ]] && ! grep -q "ports:" <<<"$b" && grep -q "read_only: true" <<<"$b" && grep -qF "cap_drop: [\"ALL\"]" <<<"$b"'
    st "app gets browser endpoints"        'c=$(render_compose); grep -qF "KW_BROWSER_CDP: \"http://browser:9223\"" <<<"$c" && grep -qF "KW_BROWSER_VNC_HOST: \"browser\"" <<<"$c"'
    st "browser memory profile = tmpfs"    'CFG[BROWSER_PROFILE]=memory; c=$(render_compose); grep -qF "PROFILE_DIR: \"/tmp/profile\"" <<<"$c" && ! grep -qF "/browser:/profile" <<<"$c"'
    st "browser disk profile = volume"     'CFG[BROWSER_PROFILE]=disk; c=$(render_compose); grep -qF "${CFG[DATA_DIR]}/browser:/profile\"" <<<"$c"'
    st "browser profile defaults to disk"  '[[ "${CFG[BROWSER_PROFILE]}" == disk ]]'
    st "browser build cmd + context"       'c=$(browser_build_cmd); grep -qx -- "BROWSER_BASE_IMAGE=${CFG[BROWSER_BASE_IMAGE]}" <<<"$c" && [[ "$(tail -n1 <<<"$c")" == "${CFG[INSTALL_DIR]}/src/browser" ]]'
    st "dashboard subdomain rules"         'validate_key DASHBOARD_SUBDOMAIN keepimport && ! validate_key DASHBOARD_SUBDOMAIN "-x" && ! validate_key DASHBOARD_SUBDOMAIN "A_B"'
    st "dashboard entry is MANAGED=no"     'c=$(render_dd_conf); grep -qx "MANAGED='"'"'no'"'"'" <<<"$c" && grep -qx "PROJECT='"'"'keep-to-wallabag'"'"'" <<<"$c" && grep -qx "# keep-to-wallabag-managed" <<<"$c"'
    st "port spec brackets IPv6"           'CFG[BIND_ADDRESS]=::1; [[ "$(port_spec)" == "[::1]:8093:8080" ]]'
    st "openssl present"                   'command -v openssl'
    st "openssl vault round-trip"          "KEY_FILE=$t/k SECRETS_FILE=$t/s; printf 'AUTH_PASS=eA==\n' | secrets_encrypt_to openssl $t/s && [[ \"\$(secrets_decrypt)\" == 'AUTH_PASS=eA==' ]]"
    st "portable encrypt round-trip"       "printf 'hello' | portable_encrypt 'passphrase-123' >$t/p && is_portable_backup $t/p && [[ \"\$(portable_decrypt $t/p 'passphrase-123')\" == hello ]]"
    st "portable wrong passphrase fails"   "! portable_decrypt $t/p 'wrong-passphrase' 2>/dev/null | grep -q hello"
    st "build cmd pins base + label"       'c=$(build_cmd); grep -qx -- "BASE_IMAGE=${CFG[BASE_IMAGE]}" <<<"$c" && grep -q "com.netgeek1.keep-to-wallabag.installer" <<<"$c"'
    st "disk: low list parses df"          'f=$(DISK_WARN_PCT=100 disk_low_list); [[ -n "$f" ]] && awk "NF==4" <<<"$f" | grep -q . ; [[ -z "$(DISK_WARN_PCT=0 disk_low_list)" ]]'
    st "old images: label-scoped prune"    'f=$(declare -f prune_old_images); grep -q "dangling=true" <<<"$f" && grep -q "label=com.netgeek1.keep-to-wallabag.installer" <<<"$f" && declare -f stack_build | grep -q prune_old_images'
    st "daily backup: cron entry"           '( CRON_FILE=$(mktemp); DRY_RUN=0; CFG[BACKUP_SCHEDULE]=03:07; CFG[BACKUP_FORMAT]=host; backup_schedule_apply >/dev/null 2>&1; grep -q "^7 3 \* \* \* root .*--scheduled-backup" "$CRON_FILE"; r=$?; CFG[BACKUP_SCHEDULE]=off; backup_schedule_apply >/dev/null 2>&1; [[ $r -eq 0 && ! -e "$CRON_FILE" ]] )'
    st "daily backup: status for the app"   '( d=$(mktemp -d); mkdir -p "$d/app" "$d/b"; CFG[DATA_DIR]=$d; CFG[BACKUP_DIR]=$d/b; ensure_config() { :; }; do_backup() { echo x >"$d/b/keep-to-wallabag-1.tar.gz"; }; scheduled_backup >/dev/null 2>&1; grep -q "\"ok\": true" "$d/app/backup-status.json" && do_backup() { echo "ERROR: No space left on device"; return 1; } && ! scheduled_backup >/dev/null 2>&1 && grep -q "\"ok\": false" "$d/app/backup-status.json" && grep -q "No space left" "$d/app/backup-status.json"; r=$?; rm -rf "$d"; exit $r )'
    st "old images: older version tags too" '( docker() { case "$1 $2" in "ps -a") echo "keep-to-wallabag:1.24.0";; "images --filter") printf "%s\n" keep-to-wallabag:1.25.0 keep-to-wallabag-browser:1.25.0 keep-to-wallabag:1.24.1 keep-to-wallabag-browser:1.24.1 keep-to-wallabag:1.24.0 "keep-to-wallabag:<none>";; "rmi keep-to-wallabag:1.24.1"|"rmi keep-to-wallabag-browser:1.24.1") echo "$2" >>"$T";; rmi*) return 1;; image*) echo "Total reclaimed space: 0B";; esac; }; current_app_version() { echo 1.25.0; }; T=$(mktemp); DRY_RUN=0; prune_old_images >/dev/null 2>&1; r=$(sort "$T" | tr "\n" " "); rm -f "$T"; [[ "$r" == "keep-to-wallabag-browser:1.24.1 keep-to-wallabag:1.24.1 " ]] )'
    st "build cmd nocache pulls"           'c=$(build_cmd nocache); grep -qx -- --no-cache <<<"$c" && grep -qx -- --pull <<<"$c"'
    if has_payload; then
        st "embedded payload checksum"     "extract_payload $t/src"
        st "embedded app version = header" "[[ \"\$(app_version_of $t/src)\" == \"\$(payload_field app)\" ]]"
        st "payload has app modules"       "[[ -f $t/src/app/keep.py && -f $t/src/app/wallabag.py && -f $t/src/app/worker.py && -f $t/src/app/browser.py ]]"
        st "app requirements fully pinned" "! grep -vE '^([[:space:]]*#.*|[[:space:]]*|[A-Za-z0-9_.-]+==[0-9][A-Za-z0-9_.]*)$' $t/src/app/requirements.txt"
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
    docker run --rm --read-only --tmpfs /tmp --user 10001:10001 --entrypoint python3 -e KW_DATA=/tmp/k2w \
        -e TMPDIR=/tmp -e KW_SECRET_KEY=self-test \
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
    printf '  %s|%s  %skeep-to-wallabag%s  v%-8s host: %-21s%s|%s\n' "$C" "$NC" "$B" "$NC" "$SCRIPT_VERSION" "$(hostname -s | cut -c1-21)" "$C" "$NC"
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
        printf '   C) Link counts       (how many links are saved, failed, need you...)\n'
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
$SCRIPT_NAME v$SCRIPT_VERSION -- keep-to-wallabag (Google Keep links -> wallabag, with a built-in browser) installer and lifecycle manager

Usage: sudo $(basename "$SCRIPT_PATH") [options] [action]

Actions (default: interactive menu)
  --install              Full install / reconfigure (wizard, vault, Docker, account, build, start)
  --apply                Re-render compose, build the image if missing/changed, start
  --rebuild              Rebuild both images without cache (re-pulls the base images), start
  --start | --stop | --restart
  --status               Settings, container health, URL, link counts, docker-dashboard entry
  --logs [N]             Last N app container log lines (default 100)
  --counts               Link counts (saved, failed, needs you, ...)
  --disk                 Disk use: free space, the data folder, keep-to-wallabag images, Docker totals
  --prune-images         Remove old (untagged) keep-to-wallabag images left by earlier updates
  --cleanup              Disk use, then cleanup choices (each asks first). The menu warns when a disk has 10% or
                         less free (DISK_WARN_PCT=n to change); builds stop below 3 GB free
  --diag [FILE]          Write a diagnostics report (secrets removed) to FILE
                         (default /var/log/keep-to-wallabag/diagnostics-<time>.txt, root-only)
  --dashboard            Write / refresh the docker-dashboard custom-app entry
  --settings             Settings menu (login, password, container)
  --show-config          Print container/host settings
  --set KEY VALUE        Change one container/host setting (see --show-config), then --apply
  --password             Set the web UI password (prompt; reads one line from stdin when piped), then --restart
  --backup [--portable]  Archive data + settings + vault to BACKUP_DIR. --portable: encrypted with a passphrase and
                         restorable on any host (BACKUP_FORMAT=portable makes that the default)
  --scheduled-backup     What the daily backup runs (BACKUP_SCHEDULE, cron): --backup, then its result for the app
  --restore FILE         Restore an archive (keyword RESTORE). Portable backups (.k2wbak) also restore onto a
                         machine with nothing installed: prerequisites, Docker, build and start included
  --passphrase-file FILE Portable backup passphrase (first line), for scripts; or set KW_BACKUP_PASSPHRASE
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
  sudo $(basename "$KW_INSTALL_BIN") --set BIND_ADDRESS 127.0.0.1 && sudo $(basename "$KW_INSTALL_BIN") --apply
  sudo $(basename "$KW_INSTALL_BIN") --set BROWSER_MEM_LIMIT 3g && sudo $(basename "$KW_INSTALL_BIN") --apply
  echo 'N3w-Passw0rd' | sudo $(basename "$KW_INSTALL_BIN") --password && sudo $(basename "$KW_INSTALL_BIN") --restart

Files
  $CONF_FILE    container/host settings (0600)
  $SECRETS_FILE             encrypted vault (web UI password, app encryption key)
  <DATA_DIR>/app/settings.json                    wallabag connection + fetch settings (secrets encrypted)
  <DATA_DIR>/app/k2w.db                           links, notes without links, import history (SQLite)
  <DATA_DIR>/app/logs/app.log                     what the runs did
  <DATA_DIR>/browser/                             browser profile (your site sign-ins; BROWSER_PROFILE=disk)
  $KW_LOG_DIR/installer-*.log    run logs (newest $LOG_KEEP kept)
EOF
}

check_root() {
    [[ $EUID -eq 0 ]] && return 0
    command -v sudo >/dev/null 2>&1 || die "Run as root (sudo not found)."
    exec sudo -E bash "$SCRIPT_PATH" "$@"
}

acquire_lock() {
    exec 9>"$KW_LOCK_FILE"
    flock -n 9 || die "Another $SCRIPT_NAME run is in progress ($KW_LOCK_FILE)."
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
: <<'__K2W_PAYLOAD_END__'
__K2W_PAYLOAD__ app=1.0.1 sha256=4da2cbf49e7585cc8c438f75393109d934f98c420c5783841e6e6b7aec99faa8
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
9/8BQi5YZACAAgA=
__K2W_PAYLOAD_END__
