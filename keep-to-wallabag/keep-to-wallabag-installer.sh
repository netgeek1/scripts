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

readonly SCRIPT_VERSION="1.0.0"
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
__K2W_PAYLOAD__ app=1.0.0 sha256=afc19a1198b82d70bbf0e86da9c7c3a17e0391be3fee23d5b298418059145136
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
kpzR4CTZlGDwhvqFDQ/gRLVr7jO9m/C5l13ObOct1MchnjkylN6GV5u7bzZ3WOKtPzHXwiGkM5b/
bwNxz1tO/z/P3CkmsLysbC1jnyUrEyvcFXnZpJpempOtUs7QZWQfI9zZJG9sImWu0rOJ0dzEg+Xq
YmMfrJk5FqRx3SIvjbcaaxmrftros9iuon43FUn4srp78HH0IivMdUSY+0iNsCmelpIMr0TuczV1
vPylml3dgXcnTe1HKZqMu7y1G+bUTEvG+r+vfCZWrhTsB8VbUAr/xiotvy0V0rR8lo09BD/kjNRe
ZKrdev5y6/lves8F3WV3Pu0DcLVQjzjwxvElsjllsnzdlZMx51dUnX6CXJYqp+ClvP9md3drn/bI
Zqb8v77++Zv+aC6i+XeO8Qn13x+srX2t//5Pnv+LuHceTlGW+Z+O/2utP3qYj/9bfbD26Gv83z/x
51viU77gn8q3ShXCCa0wNSKmvk1SwxjRLEOFUt6cTmdI9N9Xz8+m8SiajyQa+iKazlj8603DcNxA
x5BBUJu+j9LaCNhTXIH+RXhxSDQ+gUGFIwQlBK8YZaiTYOkUjQjZuwwk7lCcTqJTJNzASNRTgoLe
No4PfmDx/PSMpv6v3edGrrkMT9SbbZ6bUnX174vBiWr//DNJ8u9XVy/GPVV9+HOrZZJQE6We6RVM
YVVKpDOaH/WT4P7NMHA0M/3px8ijV69jLBm8+qj1E3fqdDiZxu8jbT6SViys4T4npjvqK5ipn9fW
1vGm3W27fatrPzZa9L/VNrVZw1u7umgt9UqUHcxVAomYi7vBs6wtmSTSVQXEDvIkRqauEombJM/B
ZMWZf3ivnu3vvT3Y2u8+2zzY6m6/2vx1i3vlgtt8EjjWadSHFkxV63VEdvbrwfTU59fvGO34pSF7
c//Xkpl3+uFJFIzbxGWe0wJH9WQYjSq/7O+9Ut9dF5vfVLifzdevu//a2j/Y3tvtrGLTKzubz7Z2
iBU6bSBWybqPJw2+NA1hngqJbevWGecPzXQt7KEfSr7VKB53PHv49zW0sJ9ePmvu7Z3q/Dwd77tr
Z0k3d3gzkEPseEsP0atUtnb/pV5sPdve3O3Sru4ebu2+6IxjEj9m4ZQj1ULwiwR/szpxlcYoSOP/
8IN9yMl5hkNVx0Uax3X9vY7Yy9EoRPkwM+Ge2Zn3uMz6Go9j/O1cR7lKkytaw3jdvjugRSb1YXQC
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
__K2W_PAYLOAD_END__
