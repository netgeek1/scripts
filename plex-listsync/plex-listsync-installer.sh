#!/usr/bin/env bash
# =============================================================================
#  plex-listsync-installer.sh
#  Installer and lifecycle manager for plex-listsync: builds Plex collections, playlists and
#  watchlists from list websites. Two containers: the plex-listsync web app (lists, sources Kometa
#  lacks, streaming-service lists, Plex watchlist pushes, Overseerr/Jellyseerr requests, scheduler), Kometa
#  (collections, playlists, Radarr/Sonarr) driven by a small runner script, and an optional Chromium
#  "browser" container you sign in to streaming services with (Docker)
#
#  Version   : SCRIPT_VERSION below is the authoritative version string
#  Changelog : CHANGELOG.md (per-version history)
#  Docs      : README.md
#  Author    : netgeek1 & Claude (Anthropic)
#
#  Usage     : sudo ./plex-listsync-installer.sh              interactive menu
#              sudo ./plex-listsync-installer.sh --install    full install / reconfigure
#              sudo ./plex-listsync-installer.sh --help       all CLI flags
#
#  Requires  : bash 4.4+, Ubuntu or Debian (amd64/arm64), root (re-execs via sudo)
#              Self-contained: the app source (Dockerfile + app/ + kometa/ runner + browser/) is embedded at the
#              end of this file. Docker and other prerequisites are installed when missing.
#  License   : MIT
# =============================================================================
set -Eeuo pipefail
umask 022

readonly SCRIPT_VERSION="1.1.5"
readonly SCRIPT_NAME="plex-listsync-installer"
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"
readonly SCRIPT_DIR

# -----------------------------------------------------------------------------
# PATHS (overridable via environment for testing; normal use leaves these alone)
# -----------------------------------------------------------------------------
LS_CONF_DIR="${LS_CONF_DIR:-/etc/plex-listsync}"
LS_STATE_DIR="${LS_STATE_DIR:-/var/lib/plex-listsync-installer}"
LS_LOG_DIR="${LS_LOG_DIR:-/var/log/plex-listsync}"
LS_INSTALL_BIN="${LS_INSTALL_BIN:-/usr/local/sbin/plex-listsync}"
LS_LOCK_FILE="${LS_LOCK_FILE:-/run/plex-listsync-installer.lock}"

CONF_FILE="$LS_CONF_DIR/plex-listsync.conf"
SECRETS_FILE="$LS_CONF_DIR/secrets.enc"
KEY_FILE="$LS_CONF_DIR/.secrets.key"
LOG_KEEP=20

readonly PROJECT_NAME="plex-listsync"
readonly CONTAINER_PORT=8080
readonly PAYLOAD_MARK="__PLS_PAYLOAD__"
readonly PAYLOAD_END="__PLS_PAYLOAD_END__"   # payload sits in a never-executed heredoc (shellcheck-clean)
# Pinned default. Override with --set BASE_IMAGE ...
readonly DEFAULT_BASE_IMAGE="python:3.13-slim-bookworm"
# Pinned Kometa release (official image). Override with --set KOMETA_IMAGE ...
readonly DEFAULT_KOMETA_IMAGE="kometateam/kometa:v2.5.4"
readonly DEFAULT_BROWSER_BASE_IMAGE="debian:bookworm-slim"
# docker-dashboard integration (custom app folder); its own config may move STACKS_DIR
DD_CONF_FILE="${DD_CONF_FILE:-/etc/docker-dashboard/dashboard.conf}"

# -----------------------------------------------------------------------------
# CONFIG MODEL (host/container settings -> $CONF_FILE). Lists, connections and run history live in
# the app's data volume (DATA_DIR/app); Kometa's config, cache and logs in DATA_DIR/kometa.
# -----------------------------------------------------------------------------
CONF_KEYS=( INSTALL_DIR DATA_DIR BACKUP_DIR BACKUP_KEEP BIND_ADDRESS HOST_PORT CONTAINER_NAME IMAGE_NAME
            BASE_IMAGE BUILD_NETWORK KOMETA_IMAGE KOMETA_MEM_LIMIT
            BROWSER_ENABLED BROWSER_PROFILE BROWSER_BASE_IMAGE BROWSER_MEM_LIMIT TIMEZONE AUTH_USER SERVICE_USER SERVICE_UID SERVICE_GID
            RESTART_POLICY MEM_LIMIT LOG_MAX_SIZE LOG_MAX_FILE SECRETS_BACKEND BACKUP_FORMAT BACKUP_PASSPHRASE_FILE
            DASHBOARD_LINK DASHBOARD_SUBDOMAIN )
declare -A CFG=()
declare -A CONF_HELP=(
    [INSTALL_DIR]="Build context + compose file location"
    [DATA_DIR]="Persistent data: app/ (lists, connections, history) + kometa/ (Kometa config, cache, logs); service account only"
    [BACKUP_DIR]="Where --backup writes archives"
    [BACKUP_KEEP]="Backup archives to keep (oldest pruned)"
    [BIND_ADDRESS]="Host address to publish on (0.0.0.0 = all, or one IP; 127.0.0.1 behind a reverse proxy)"
    [HOST_PORT]="Host TCP port for the web UI (HTTP)"
    [CONTAINER_NAME]="Docker container name"
    [IMAGE_NAME]="Local image name (tag = app version)"
    [BASE_IMAGE]="Python base image (pin by tag or @sha256 digest)"
    [BUILD_NETWORK]="docker build network: default or host (host helps behind a local proxy)"
    [KOMETA_IMAGE]="Kometa image (official kometateam/kometa; pin by tag or @sha256 digest)"
    [KOMETA_MEM_LIMIT]="Kometa container memory limit, e.g. 2g (empty = none)"
    [BROWSER_ENABLED]="yes | no: run the Chromium browser container you sign in to streaming services with"
    [BROWSER_PROFILE]="memory | disk: where the browser keeps its profile (memory: sessions come back from the app's encrypted copy after a restart)"
    [BROWSER_BASE_IMAGE]="Base image of the browser container (Debian with chromium; pin by tag or @sha256 digest)"
    [BROWSER_MEM_LIMIT]="Browser container memory limit, e.g. 1536m (empty = none)"
    [TIMEZONE]="Container timezone (the schedule's fixed times use it)"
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
SECRET_KEYS=( AUTH_PASS APP_KEY )   # APP_KEY encrypts the app's stored API keys and tokens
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
    mkdir -p "$LS_LOG_DIR"
    chmod 750 "$LS_LOG_DIR"
    LOG_FILE="$LS_LOG_DIR/installer-$(date +%F_%H-%M-%S).log"
    : >"$LOG_FILE"
    chmod 640 "$LOG_FILE"
    local old
    while IFS= read -r old; do rm -f -- "$old"; done < <(ls -1t "$LS_LOG_DIR"/installer-*.log 2>/dev/null | tail -n +$((LOG_KEEP + 1)))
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
    tmp=$(mktemp "$(dirname "$path")/.pls-tmp.XXXXXX")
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
        BIND_ADDRESS)                    valid_bind "$v" ;;
        HOST_PORT)                       valid_port "$v" ;;
        CONTAINER_NAME|IMAGE_NAME)       valid_name "$v" ;;
        BASE_IMAGE|KOMETA_IMAGE|BROWSER_BASE_IMAGE) valid_image "$v" ;;
        KOMETA_MEM_LIMIT|BROWSER_MEM_LIMIT) valid_memlimit "$v" ;;
        BROWSER_ENABLED)                 in_list "$v" yes no ;;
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
        [INSTALL_DIR]="/opt/plex-listsync"
        [DATA_DIR]="/opt/plex-listsync/data"
        [BACKUP_DIR]="/var/backups/plex-listsync"
        [BACKUP_KEEP]="10"
        [BIND_ADDRESS]="0.0.0.0"
        [HOST_PORT]="8087"
        [CONTAINER_NAME]="plex-listsync"
        [IMAGE_NAME]="plex-listsync"
        [BASE_IMAGE]="$DEFAULT_BASE_IMAGE"
        [BUILD_NETWORK]="default"
        [KOMETA_IMAGE]="$DEFAULT_KOMETA_IMAGE"
        [KOMETA_MEM_LIMIT]="2g"
        [BROWSER_ENABLED]="yes"
        [BROWSER_PROFILE]="memory"
        [BROWSER_BASE_IMAGE]="$DEFAULT_BROWSER_BASE_IMAGE"
        [BROWSER_MEM_LIMIT]="1536m"
        [TIMEZONE]="$(detect_timezone)"
        [AUTH_USER]=""
        [SERVICE_USER]="plexlistsync"
        [SERVICE_UID]=""
        [SERVICE_GID]=""
        [RESTART_POLICY]="unless-stopped"
        [MEM_LIMIT]="384m"
        [LOG_MAX_SIZE]="10m"
        [LOG_MAX_FILE]="3"
        [SECRETS_BACKEND]="auto"
        [BACKUP_FORMAT]="host"
        [BACKUP_PASSPHRASE_FILE]=""
        [DASHBOARD_LINK]="auto"
        [DASHBOARD_SUBDOMAIN]="lists"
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
        printf '# Edit with the menu (Settings) or: %s --set KEY VALUE\n' "$(basename "$LS_INSTALL_BIN")"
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
        printf '# plex-listsync-secrets v1 backend=%s\n' "$backend"
        case "$backend" in
            systemd-creds) systemd-creds encrypt --name=plex-listsync-secrets - - ;;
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
    [[ "$hdr" == "# plex-listsync-secrets v1 backend="* ]] || return 1
    backend=${hdr##*backend=}
    case "$backend" in
        systemd-creds) tail -n +2 "$SECRETS_FILE" | systemd-creds decrypt --name=plex-listsync-secrets - - ;;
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
        log_warn "Web UI login is OFF (AUTH_USER empty). Anyone who can reach port ${CFG[HOST_PORT]} can change your lists and use your Plex token."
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
        printf '%s\n' "$pw" | write_file "$LS_CONF_DIR/initial-web-password" 600 root:root
        log_ok "Generated web UI password for '${CFG[AUTH_USER]}': ${B}${pw}${NC}"
        log_info "Also saved to $LS_CONF_DIR/initial-web-password (root-only). Change it with menu 2 > 3 or --password, then delete that file."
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
    run rm -f -- "$LS_CONF_DIR/initial-web-password"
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
                                          --shell /usr/sbin/nologin --comment "plex-listsync service account")
        [[ -n "$gid" ]] && gargs+=(--gid "$gid")
        [[ -n "$uid" ]] && uargs+=(--uid "$uid")
        getent group "$u" >/dev/null || run groupadd "${gargs[@]}" "$u"
        run useradd "${uargs[@]}" --gid "$u" "$u"
        log_ok "Created system account '$u' (nologin, no home, not in docker group)"
    fi
    if id -nG "$u" 2>/dev/null | tr ' ' '\n' | grep -qx docker; then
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
is_source_dir() { [[ -f "$1/Dockerfile" && -f "$1/app/app.py" && -f "$1/app/static/index.html" && -f "$1/kometa/kometa-runner.sh" && -f "$1/browser/Dockerfile" ]]; }

# Embedded source: the end of this file holds "__PLS_PAYLOAD__ app=X sha256=Y" followed by a
# base64 tar.gz of Dockerfile + app/ + kometa/ + browser/ (+ docs). --build-standalone regenerates it.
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
        is_source_dir "$SOURCE_OVERRIDE" || die "--source $SOURCE_OVERRIDE has no Dockerfile + app/app.py + app/static/index.html + kometa/kometa-runner.sh + browser/Dockerfile"
        SRC_DIR=$(readlink -f "$SOURCE_OVERRIDE"); SRC_KIND="--source"; return 0
    fi
    if is_source_dir "$SCRIPT_DIR"; then SRC_DIR=$SCRIPT_DIR; SRC_KIND="checkout"; return 0; fi
    if has_payload; then
        PAYLOAD_TMP=$(mktemp -d "${TMPDIR:-/tmp}/pls-src.XXXXXX")
        extract_payload "$PAYLOAD_TMP" || die "Could not unpack the embedded source from $SCRIPT_PATH."
        SRC_DIR=$PAYLOAD_TMP; SRC_KIND="embedded"; return 0
    fi
    if is_source_dir "${CFG[INSTALL_DIR]}/src"; then SRC_DIR="${CFG[INSTALL_DIR]}/src"; SRC_KIND="installed"; return 0; fi
    die "No app source: this copy of the installer has no embedded source and no Dockerfile + app/ + kometa/ + browser/ next to it. Use the release installer or pass --source DIR."
}

# build_standalone OUT  -- write a self-contained installer (this script + embedded source)
build_standalone() {
    local out=$1 tmp sum ver
    init_source
    ver=$(app_version_of "$SRC_DIR")
    tmp=$(mktemp -d)
    local -a items=(Dockerfile app kometa browser) f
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
    run install -d -m 0755 "$dst/kometa"
    run install -m 0644 "$src/kometa/kometa-runner.sh" "$dst/kometa/kometa-runner.sh"
    run install -d -m 0755 "$dst/browser"
    run install -m 0644 "$src/browser/Dockerfile" "$dst/browser/Dockerfile"
    run install -m 0644 "$src/browser/start.sh" "$dst/browser/start.sh"
    [[ -f "$src/.dockerignore" ]] && run cp -f "$src/.dockerignore" "$dst/.dockerignore"
    local f; for f in README.md QUICKSTART.md CHANGELOG.md LICENSE; do [[ -f "$src/$f" ]] && run cp -f "$src/$f" "$dst/$f"; done
    log_ok "Copied app v$APP_VERSION from $src to $dst"
}

install_self() {
    [[ "$SCRIPT_PATH" == "$LS_INSTALL_BIN" ]] && return 0
    run install -m 0755 "$SCRIPT_PATH" "$LS_INSTALL_BIN"
    run cp -f "$SCRIPT_PATH" "${CFG[INSTALL_DIR]}/src/$(basename "$SCRIPT_PATH")"
    log_ok "Installer available as $LS_INSTALL_BIN"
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
browser_on()   { [[ "${CFG[BROWSER_ENABLED]}" == yes ]]; }

port_spec() {
    local b=${CFG[BIND_ADDRESS]}
    [[ "$b" == *:* ]] && b="[$b]"
    printf '%s:%s:%s' "$b" "${CFG[HOST_PORT]}" "$CONTAINER_PORT"
}

kometa_container() { printf '%s-kometa' "${CFG[CONTAINER_NAME]}"; }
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
      - "/tmp:size=32m,mode=1777"
    cap_drop: ["ALL"]
    security_opt: ["no-new-privileges:true"]
    environment:
      TZ: "${CFG[TIMEZONE]}"
      LS_AUTH_USER: "${CFG[AUTH_USER]}"
      LS_SECRET_KEY: "\${LS_SECRET_KEY:?start with $SCRIPT_NAME (it injects the app encryption key)}"
EOF
    if browser_on; then
        printf '      LS_BROWSER_CDP: "http://browser:9223"\n      LS_BROWSER_VNC_HOST: "browser"\n'
    fi
    if [[ -n "${CFG[AUTH_USER]}" ]]; then
        printf '      LS_AUTH_PASS: "${LS_AUTH_PASS:?start with %s (it injects the web UI password)}"\n' "$SCRIPT_NAME"
    fi
    cat <<EOF
    ports:
      - "$(port_spec)"
    volumes:
      - "${CFG[DATA_DIR]}/app:/data"
      - "${CFG[DATA_DIR]}/kometa:/kometa"
EOF
    [[ -n "${CFG[MEM_LIMIT]}" ]] && printf '    mem_limit: "%s"\n' "${CFG[MEM_LIMIT]}"
    cat <<EOF
    logging:
      driver: json-file
      options:
        max-size: "${CFG[LOG_MAX_SIZE]}"
        max-file: "${CFG[LOG_MAX_FILE]}"

  kometa:
    image: "${CFG[KOMETA_IMAGE]}"
    pull_policy: missing        # pinned tag; the installer pulls it on --apply / --rebuild
    container_name: "$(kometa_container)"
    user: "$PUID:$PGID"
    restart: "${CFG[RESTART_POLICY]}"
    init: true
    # plex-listsync owns the schedule: this runner starts Kometa once per request from the app
    entrypoint: ["/bin/sh", "/runner/kometa-runner.sh"]
    command: []
    cap_drop: ["ALL"]
    security_opt: ["no-new-privileges:true"]
    environment:
      TZ: "${CFG[TIMEZONE]}"
      KOMETA_CONFIG_DIR: "/config"
      HOME: "/config/.home"
      PYTHONDONTWRITEBYTECODE: "1"
    volumes:
      - "${CFG[DATA_DIR]}/kometa:/config"
      - "${CFG[INSTALL_DIR]}/src/kometa/kometa-runner.sh:/runner/kometa-runner.sh:ro"
    healthcheck:
      test: ["CMD-SHELL", "test -n \"\$\$(find /config/.plex-listsync/runner.heartbeat -mmin -3 2>/dev/null)\""]
      interval: 60s
      timeout: 10s
      start_period: 30s
      retries: 3
EOF
    [[ -n "${CFG[KOMETA_MEM_LIMIT]}" ]] && printf '    mem_limit: "%s"\n' "${CFG[KOMETA_MEM_LIMIT]}"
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
    shm_size: "512m"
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
        LS_SECRET_KEY="${SECRETS[APP_KEY]}" LS_AUTH_PASS="${SECRETS[AUTH_PASS]}" docker compose "${g[@]}" "$@"
    else
        LS_SECRET_KEY="${SECRETS[APP_KEY]}" docker compose "${g[@]}" "$@"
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
    run install -d -m 0700 -o "$PUID" -g "$PGID" "${CFG[DATA_DIR]}/kometa"
    if browser_on && [[ "${CFG[BROWSER_PROFILE]}" == disk ]]; then
        run install -d -m 0700 -o "$PUID" -g "$PGID" "${CFG[DATA_DIR]}/browser"
    fi
    # The data dir must belong to the service account (e.g. after a UID change)
    if [[ -d "${CFG[DATA_DIR]}" ]] && [[ -n "$(find "${CFG[DATA_DIR]}" ! -uid "$PUID" -print -quit 2>/dev/null)" ]]; then
        run chown -R "$PUID:$PGID" "${CFG[DATA_DIR]}"
        log_info "Re-owned ${CFG[DATA_DIR]} to $PUID:$PGID"
    fi
    run install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    log_ok "Install ${CFG[INSTALL_DIR]}  data ${CFG[DATA_DIR]}/{app,kometa} (${PUID}:${PGID}, 0700)  backups ${CFG[BACKUP_DIR]}"
}

# build_cmd [nocache]  -- prints the docker build argv, one per line
build_cmd() {
    local -a a=(docker build -t "$(image_ref)"
                --build-arg "BASE_IMAGE=${CFG[BASE_IMAGE]}"
                --build-arg "APP_VERSION=$(current_app_version)"
                --label "com.netgeek1.plex-listsync.installer=$SCRIPT_VERSION")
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
                --label "com.netgeek1.plex-listsync.installer=$SCRIPT_VERSION")
    [[ "${CFG[BUILD_NETWORK]}" != default ]] && a+=(--network "${CFG[BUILD_NETWORK]}")
    [[ "${1:-}" == nocache ]] && a+=(--no-cache --pull)
    a+=("${CFG[INSTALL_DIR]}/src/browser")
    printf '%s\n' "${a[@]}"
}

stack_build() {   # stack_build [nocache]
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
}

kometa_pull() {   # kometa_pull [force]
    if [[ "${1:-}" != force ]] && (( ! DRY_RUN )) && docker image inspect "${CFG[KOMETA_IMAGE]}" >/dev/null 2>&1; then
        log_ok "Kometa image ${CFG[KOMETA_IMAGE]} present"
        return 0
    fi
    log_step "Pull Kometa image ${CFG[KOMETA_IMAGE]}"
    run_logged docker pull "${CFG[KOMETA_IMAGE]}"
    log_ok "Kometa image ready"
}

run_compose_logged() {
    if (( DRY_RUN )); then compose_run "$@"; return 0; fi
    if [[ -n "$LOG_FILE" ]]; then compose_run "$@" 2>&1 | tee -a "$LOG_FILE"; else compose_run "$@"; fi
}

stack_up() {
    log_step "Start container"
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
    kometa_pull "$([[ "$mode" == nocache ]] && echo force || true)"
    stack_up
    dashboard_register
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

list_count() {
    local f="${CFG[DATA_DIR]}/app/settings.json"
    [[ -f "$f" ]] || { printf '0'; return 0; }
    grep -c '"outputs"' "$f" 2>/dev/null || printf '0'
}

runner_state() {
    local f="${CFG[DATA_DIR]}/kometa/.plex-listsync/runner.state" st rc ts
    [[ -f "$f" ]] || { printf 'not started yet'; return 0; }
    read -r st rc ts <"$f" || true
    case "$st" in
        done)    printf 'last run rc=%s at %s' "$rc" "$(date -d "@${ts:-0}" '+%F %T' 2>/dev/null || echo "?")" ;;
        running) printf 'running since %s' "$(date -d "@${rc:-0}" '+%F %T' 2>/dev/null || echo "?")" ;;
        *)       printf '%s' "$st" ;;
    esac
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
    printf '    %-16s %s\n' "Data" "${CFG[DATA_DIR]}  ($(list_count) lists)"
    printf '    %-16s %s\n' "Kometa" "${CFG[KOMETA_IMAGE]}  runner: $(runner_state)"
    printf '    %-16s %s\n' "Browser" "$(browser_on && printf 'on (profile in %s), open it from the web UI: Sessions > Open browser' "${CFG[BROWSER_PROFILE]}" || printf 'off (BROWSER_ENABLED=no)')"
    printf '    %-16s %s\n' "Dashboard" "$(dashboard_state)"
    printf '    %-16s %s\n' "Account" "${CFG[SERVICE_USER]} ($(id -u "${CFG[SERVICE_USER]}" 2>/dev/null || echo '?'):$(id -g "${CFG[SERVICE_USER]}" 2>/dev/null || echo '?'))"
    printf '    %-16s %s\n' "Vault" "$( [[ -f "$SECRETS_FILE" ]] && echo "$SECRETS_FILE ($(secrets_file_backend))" || echo "not created")"
    if docker_up; then
        printf '    %-16s %s / health %s\n' "Container" "$(container_state)" "$(container_health)"
        printf '    %-16s %s / health %s\n' "Kometa ctr" "$(docker inspect -f '{{.State.Status}}' "$(kometa_container)" 2>/dev/null || echo absent)" \
            "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}}' "$(kometa_container)" 2>/dev/null || echo absent)"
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

show_logs() {   # show_logs [N] [follow] [kometa]
    ensure_config
    local n=${1:-100} c=${CFG[CONTAINER_NAME]}
    [[ "${3:-}" == kometa ]] && c=$(kometa_container)
    [[ "${3:-}" == browser ]] && c=$(browser_container)
    if [[ "${2:-}" == follow ]]; then docker logs -f --tail "$n" "$c"
    else docker logs --tail "$n" "$c" 2>&1; fi
}

kometa_run_log() {   # last Kometa run output (written by the runner)
    ensure_config
    local f="${CFG[DATA_DIR]}/kometa/.plex-listsync/last-run.log"
    [[ -f "$f" ]] || { log_info "No Kometa run yet."; return 0; }
    tail -n "${1:-120}" "$f"
}

state_get() { cat "$LS_STATE_DIR/$1" 2>/dev/null || true; }
state_set() { (( DRY_RUN )) && return 0; mkdir -p "$LS_STATE_DIR"; printf '%s\n' "$2" >"$LS_STATE_DIR/$1"; }

# -----------------------------------------------------------------------------
# SYNC (host side, without the browser)
# -----------------------------------------------------------------------------
# sync_now  -- one full run in the foreground (resolve lists, Kometa, Seerr, watchlists)
sync_now() {
    ensure_config
    is_running || die "The app container is not running (menu 5 / --start)."
    (( DRY_RUN )) && { run docker exec "${CFG[CONTAINER_NAME]}" python3 /app/app.py run; return 0; }
    log_step "Sync now (this can take a while: Kometa runs too)"
    if docker exec "${CFG[CONTAINER_NAME]}" python3 /app/app.py run; then log_ok "Sync finished OK"
    else log_warn "Sync finished with errors (details in the web UI dashboard, or --logs)"; return 1; fi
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
# Written by $SCRIPT_NAME v$SCRIPT_VERSION. plex-listsync's own installer starts and updates it
# (MANAGED='no'); docker-dashboard only adds the name, card, DNS entry, certificate and health checks.
# Remove this line to keep your own edits: $SCRIPT_NAME then leaves this file alone.
# plex-listsync-managed
TITLE='Plex List Sync'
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
DESCRIPTION='Plex collections, playlists and watchlists from lists'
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
    if [[ -f "$f" ]] && ! grep -qx '# plex-listsync-managed' "$f"; then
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
    if grep -qx '# plex-listsync-managed' "$f"; then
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
readonly PORTABLE_MAGIC="PLS-BACKUP v1 portable"
readonly PORTABLE_ITER=600000
readonly PASSPHRASE_MIN=12

# list_backups  -- newest first, both formats
list_backups() {
    [[ -d "${CFG[BACKUP_DIR]}" ]] || return 0
    find "${CFG[BACKUP_DIR]}" -maxdepth 1 -type f \( -name 'plex-listsync-*.tar.gz' -o -name 'plex-listsync-*.plsbak' \) \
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
    local out; out="${CFG[BACKUP_DIR]}/plex-listsync-$(date +%Y%m%d-%H%M%S).tar.gz"
    run install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    local -a items=("${CFG[DATA_DIR]#/}" "${CONF_FILE#/}")
    [[ -f "$SECRETS_FILE" ]] && items+=("${SECRETS_FILE#/}")
    [[ -f "$KEY_FILE" ]] && items+=("${KEY_FILE#/}")
    local -a ex=(--exclude="${CFG[DATA_DIR]#/}/kometa/logs" --exclude="${CFG[DATA_DIR]#/}/kometa/.plex-listsync/run.env"
                 --exclude="${CFG[DATA_DIR]#/}/browser")
    if (( DRY_RUN )); then run tar -czf "$out" "${ex[@]}" -C / "${items[@]}"; return 0; fi
    ( umask 077; tar -czf "$out" "${ex[@]}" -C / "${items[@]}" )
    chmod 600 "$out"
    log_ok "Backup written: $out ($(du -h "$out" | cut -f1))"
    log_warn "The archive holds the vault with its key (and so every API key and token you entered): keep it private."
    [[ "$(secrets_file_backend)" == systemd-creds ]] && \
        log_warn "Vault backend is systemd-creds (host/TPM-bound): this backup restores on THIS host only. Use --backup --portable to restore elsewhere."
    prune_backups
}

# get_passphrase VAR new|existing
#   --passphrase-file, then $LS_BACKUP_PASSPHRASE, then BACKUP_PASSPHRASE_FILE, then a prompt
get_passphrase() {
    local __var=$1 mode=$2 __p="" __src="" __b=""
    if [[ -n "$PASSPHRASE_FILE_OPT" ]]; then __src=$PASSPHRASE_FILE_OPT
    elif [[ -n "${LS_BACKUP_PASSPHRASE:-}" ]]; then __p=$LS_BACKUP_PASSPHRASE
    elif [[ -n "${CFG[BACKUP_PASSPHRASE_FILE]:-}" && -f "${CFG[BACKUP_PASSPHRASE_FILE]}" ]]; then __src=${CFG[BACKUP_PASSPHRASE_FILE]}
    fi
    if [[ -n "$__src" ]]; then
        [[ -r "$__src" ]] || die "Cannot read passphrase file $__src"
        [[ "$(stat -c %a "$__src")" =~ ^[4-7]00$ ]] || log_warn "$__src is readable by others; chmod 600 it."
        IFS= read -r __p <"$__src" || true
    elif [[ -z "$__p" ]]; then
        is_tty || die "A portable backup needs a passphrase: --passphrase-file FILE, LS_BACKUP_PASSPHRASE, or BACKUP_PASSPHRASE_FILE."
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
    local out; out="${CFG[BACKUP_DIR]}/plex-listsync-$(date +%Y%m%d-%H%M%S).plsbak"
    if (( DRY_RUN )); then log_info "[dry-run] would write the passphrase-encrypted archive $out"; return 0; fi
    local pp; get_passphrase pp new
    install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    local st; st=$(mktemp -d "${CFG[BACKUP_DIR]}/.stage.XXXXXX")
    chmod 700 "$st"
    # shellcheck disable=SC2064
    trap "rm -rf -- '$st'; trap - RETURN" RETURN
    mkdir -p "$st/b/data"
    tar -C "${CFG[DATA_DIR]}" --exclude=./kometa/logs --exclude=./kometa/.plex-listsync/run.env --exclude=./browser -cf - . | tar -C "$st/b/data" -xf -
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
    log_info "  sudo ./plex-listsync-installer.sh --restore $(basename "$out")"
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
    if grep -vqE "^(${CFG[DATA_DIR]#/}(/.*)?|${LS_CONF_DIR#/}(/.*)?)$" <<<"$list"; then
        die "Archive contains paths outside ${CFG[DATA_DIR]} and $LS_CONF_DIR; refusing."
    fi
    local vb; vb=$(tar -xzOf "$file" "${SECRETS_FILE#/}" 2>/dev/null | head -n1 | sed -n 's/.*backend=//p')
    [[ "$vb" == systemd-creds ]] && log_warn "This archive's vault is host/TPM-bound (systemd-creds): it restores only on the host that made it."
    log_warn "This replaces ${CFG[DATA_DIR]} (lists, connections, Kometa config) and the installer vault/settings."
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
        *) ip -o addr show 2>/dev/null | grep -qw -- "${CFG[BIND_ADDRESS]}" || {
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
    st=$(mktemp -d "${TMPDIR:-/tmp}/pls-restore.XXXXXX"); chmod 700 "$st"
    # shellcheck disable=SC2064
    trap "rm -rf -- '$st'; trap - RETURN" RETURN
    portable_decrypt "$file" "$pp" 2>/dev/null | tar -xzf - -C "$st" --no-same-owner 2>/dev/null \
        || die "Cannot decrypt $file: wrong passphrase, or the file is damaged."
    [[ -f "$st/manifest" && -f "$st/secrets.env" && -d "$st/data" && -f "$st/SHA256SUMS" ]] \
        || die "$file is not a complete plex-listsync backup."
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
    log_warn "This replaces ${CFG[DATA_DIR]} (lists, connections, Kometa config), the web UI password and the app key."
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
    rm -f -- "${CFG[DATA_DIR]}/kometa/.plex-listsync/runner.state" "${CFG[DATA_DIR]}/kometa/.plex-listsync/run.request"
    install -d -m 0700 "$LS_CONF_DIR"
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
    log_info "Collections and playlists Kometa made stay in Plex (label plex-listsync); remove them there if you want."
    log_info "Data (${CFG[DATA_DIR]}), settings and the vault are kept unless you also purge them."
    confirm_typed UNINSTALL || { log_info "Cancelled."; return 0; }
    if docker_up && [[ -f "$(compose_file)" ]]; then
        run_compose_logged down --rmi local || true
    fi
    docker_up && run docker image rm "$(image_ref)" >/dev/null 2>&1 || true
    docker_up && run docker image rm "$(browser_image_ref)" >/dev/null 2>&1 || true
    safe_path "${CFG[INSTALL_DIR]}/src" && run rm -rf -- "${CFG[INSTALL_DIR]}/src"
    run rm -f -- "$(compose_file)"
    run rm -f -- "$LS_INSTALL_BIN"
    dashboard_unregister
    if docker_up && docker image inspect "${CFG[KOMETA_IMAGE]}" >/dev/null 2>&1 && confirm "Also remove the Kometa image ${CFG[KOMETA_IMAGE]}?" n; then
        run docker image rm "${CFG[KOMETA_IMAGE]}" >/dev/null 2>&1 || true
    fi
    log_ok "plex-listsync removed."
    if confirm "Also purge data, settings and the vault (lists, API keys, Kometa config and cache)?" n; then
        log_warn "Purging is permanent. Make a backup first if unsure (--backup)."
        if confirm_typed PURGE-DATA; then
            safe_path "${CFG[DATA_DIR]}" && run rm -rf -- "${CFG[DATA_DIR]}"
            run rm -f -- "$CONF_FILE" "$SECRETS_FILE" "$KEY_FILE" "$LS_CONF_DIR/initial-web-password"
            run rmdir --ignore-fail-on-non-empty "${CFG[INSTALL_DIR]}" "$LS_CONF_DIR" 2>/dev/null || true
            run rm -rf -- "$LS_STATE_DIR"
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
    log_step "Install / reconfigure plex-listsync"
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
    log_info "Next, in the web UI: Connections (Plex URL + token, TMDb key; Trakt, Seerr, Radarr/Sonarr as needed),"
    browser_on && log_info "      Sessions > Open browser to sign in to your streaming services yourself, then Save session."
    log_info "      Save, Test, then Lists > Add list, Save, and Dashboard > Run now.  QUICKSTART.md walks through it."
    log_info "Manage it later with: sudo $(basename "$LS_INSTALL_BIN")"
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
    printf '\n  %sWeb UI login%s (HTTP basic auth; the app holds your Plex token and API keys)\n' "$B" "$NC"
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
    [[ -z "$v" ]] && { log_warn "No login: anyone who can reach the port can change your lists and use your Plex token."; return 0; }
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
            (( DRY_RUN )) || { install -d -m 0700 "$LS_CONF_DIR"; save_secrets; }
            run rm -f -- "$LS_CONF_DIR/initial-web-password"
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
    ask_valid KOMETA_IMAGE    "Kometa image (pin)"
    ask_valid KOMETA_MEM_LIMIT "Kometa memory limit (e.g. 2g, empty = none)"
    ask_valid BROWSER_ENABLED  "Browser container for streaming sign-ins (yes|no)"
    if [[ "${CFG[BROWSER_ENABLED]}" == yes ]]; then
        ask_valid BROWSER_PROFILE    "Browser profile in memory or on disk (memory|disk)"
        ask_valid BROWSER_BASE_IMAGE "Browser base image (pin)"
        ask_valid BROWSER_MEM_LIMIT  "Browser memory limit (e.g. 1536m, empty = none)"
    fi
    ask_valid RESTART_POLICY  "Restart policy"
    ask_valid MEM_LIMIT       "Memory limit (e.g. 256m, empty = none)"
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
    printf '   3) Last Kometa run output     4) Kometa runner container log\n'
    printf '   5) Installer run logs         6) Browser container log\n   0) Back\n'
    local ch; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) show_logs 100 | sed 's/^/  /' ;;
        2) show_logs 50 follow || true ;;
        3) kometa_run_log 150 | sed 's/^/  /' ;;
        4) show_logs 60 "" kometa | sed 's/^/  /' ;;
        6) show_logs 60 "" browser | sed 's/^/  /' ;;
        5) ls -1t "$LS_LOG_DIR"/installer-*.log 2>/dev/null | head -n 10 | sed 's/^/  /'
           local f; f=$(ls -1t "$LS_LOG_DIR"/installer-*.log 2>/dev/null | sed -n 2p)
           [[ -n "$f" ]] && { printf '\n  %sPrevious run: %s%s\n' "$B" "$f" "$NC"; tail -n 40 "$f" | sed 's/^/  /'; } ;;
    esac
    return 0
}

menu_uninstall() {
    printf '\n   1) Uninstall plex-listsync (keyword UNINSTALL; data kept unless purged)\n   0) Back\n'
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
    st "port 8087 valid / 70000 invalid"   'valid_port 8087 && ! valid_port 70000 && ! valid_port 0'
    st "bind 0.0.0.0 / ::1 valid"          'valid_bind 0.0.0.0 && valid_bind ::1 && ! valid_bind 999.1.1.1'
    st "web user rules"                    'valid_webuser "" && valid_webuser user@x.net && ! valid_webuser "a b" && ! valid_webuser "a:b"'
    st "safe_path refuses /, /opt, /home/x" '! safe_path / && ! safe_path /opt && ! safe_path /home/username && safe_path /opt/plex-listsync'
    st "safe_path refuses .."              '! safe_path /opt/x/../etc'
    st "abs path rejects spaces / \$"      '! valid_abs_path "/opt/a b" && ! valid_abs_path "/opt/\$x" && valid_abs_path /opt/x'
    st "image pin accepts digest"          "valid_image python:3.13-slim-bookworm && valid_image \"python:3.13@sha256:$(printf 'a%.0s' {1..64})\""
    # (render once into a variable: 'render | grep -q' trips pipefail when grep closes the pipe early)
    st "compose renders without login"     'CFG[AUTH_USER]=""; c=$(render_compose); grep -q "LS_AUTH_USER: \"\"" <<<"$c" && ! grep -q LS_AUTH_PASS <<<"$c"'
    st "compose requires injected password" 'CFG[AUTH_USER]=user; c=$(render_compose); grep -qF "LS_AUTH_PASS: \"\${LS_AUTH_PASS:?" <<<"$c"'
    st "compose hardened"                  'c=$(render_compose); grep -q "read_only: true" <<<"$c" && grep -q cap_drop <<<"$c" && grep -q no-new-privileges <<<"$c"'
    st "compose has no secrets"            'SECRETS[AUTH_PASS]=topsecret123; SECRETS[APP_KEY]=appkey987; CFG[AUTH_USER]=user; c=$(render_compose); ! grep -q topsecret123 <<<"$c" && ! grep -q appkey987 <<<"$c"'
    st "compose requires injected app key" 'c=$(render_compose); grep -qF "LS_SECRET_KEY: \"\${LS_SECRET_KEY:?" <<<"$c"'
    st "compose has app + kometa services" 'c=$(render_compose); grep -q "^  app:" <<<"$c" && grep -q "^  kometa:" <<<"$c" && grep -qF "image: \"${CFG[KOMETA_IMAGE]}\"" <<<"$c"'
    st "kometa runs the runner, read-only"  'c=$(render_compose); grep -qF "entrypoint: [\"/bin/sh\", \"/runner/kometa-runner.sh\"]" <<<"$c" && grep -qF "kometa-runner.sh:/runner/kometa-runner.sh:ro" <<<"$c"'
    st "kometa healthcheck escapes \$"     'c=$(render_compose); grep -qF "\$\$(find /config/.plex-listsync/runner.heartbeat" <<<"$c"'
    st "both containers share kometa dir"  'c=$(render_compose); grep -qF "${CFG[DATA_DIR]}/kometa:/kometa\"" <<<"$c" && grep -qF "${CFG[DATA_DIR]}/kometa:/config\"" <<<"$c"'
    st "kometa image pinned (not latest)"  '[[ "$DEFAULT_KOMETA_IMAGE" =~ :v[0-9]+\.[0-9]+\.[0-9]+$ ]]'
    st "browser service: no ports, hardened" 'c=$(render_compose); b=$(sed -n "/^  browser:/,\$p" <<<"$c"); [[ -n "$b" ]] && ! grep -q "ports:" <<<"$b" && grep -q "read_only: true" <<<"$b" && grep -qF "cap_drop: [\"ALL\"]" <<<"$b"'
    st "app gets browser endpoints"        'c=$(render_compose); grep -qF "LS_BROWSER_CDP: \"http://browser:9223\"" <<<"$c" && grep -qF "LS_BROWSER_VNC_HOST: \"browser\"" <<<"$c"'
    st "browser memory profile = tmpfs"    'CFG[BROWSER_PROFILE]=memory; c=$(render_compose); grep -qF "PROFILE_DIR: \"/tmp/profile\"" <<<"$c" && ! grep -qF "/browser:/profile" <<<"$c"'
    st "browser disk profile = volume"     'CFG[BROWSER_PROFILE]=disk; c=$(render_compose); grep -qF "${CFG[DATA_DIR]}/browser:/profile\"" <<<"$c"'
    st "browser off = no service, no env"  'CFG[BROWSER_ENABLED]=no; c=$(render_compose); ! grep -q "^  browser:" <<<"$c" && ! grep -q LS_BROWSER_CDP <<<"$c"'
    st "browser build cmd + context"       'c=$(browser_build_cmd); grep -qx -- "BROWSER_BASE_IMAGE=${CFG[BROWSER_BASE_IMAGE]}" <<<"$c" && [[ "$(tail -n1 <<<"$c")" == "${CFG[INSTALL_DIR]}/src/browser" ]]'
    st "dashboard subdomain rules"         'validate_key DASHBOARD_SUBDOMAIN lists && ! validate_key DASHBOARD_SUBDOMAIN "-x" && ! validate_key DASHBOARD_SUBDOMAIN "A_B"'
    st "dashboard entry is MANAGED=no"     'c=$(render_dd_conf); grep -qx "MANAGED='"'"'no'"'"'" <<<"$c" && grep -qx "PROJECT='"'"'plex-listsync'"'"'" <<<"$c" && grep -qx "# plex-listsync-managed" <<<"$c"'
    st "port spec brackets IPv6"           'CFG[BIND_ADDRESS]=::1; [[ "$(port_spec)" == "[::1]:8087:8080" ]]'
    st "openssl present"                   'command -v openssl'
    st "openssl vault round-trip"          "KEY_FILE=$t/k SECRETS_FILE=$t/s; printf 'AUTH_PASS=eA==\n' | secrets_encrypt_to openssl $t/s && [[ \"\$(secrets_decrypt)\" == 'AUTH_PASS=eA==' ]]"
    st "portable encrypt round-trip"       "printf 'hello' | portable_encrypt 'passphrase-123' >$t/p && is_portable_backup $t/p && [[ \"\$(portable_decrypt $t/p 'passphrase-123')\" == hello ]]"
    st "portable wrong passphrase fails"   "! portable_decrypt $t/p 'wrong-passphrase' 2>/dev/null | grep -q hello"
    st "build cmd pins base + label"       'c=$(build_cmd); grep -qx -- "BASE_IMAGE=${CFG[BASE_IMAGE]}" <<<"$c" && grep -q "com.netgeek1.plex-listsync.installer" <<<"$c"'
    st "build cmd nocache pulls"           'c=$(build_cmd nocache); grep -qx -- --no-cache <<<"$c" && grep -qx -- --pull <<<"$c"'
    if has_payload; then
        st "embedded payload checksum"     "extract_payload $t/src"
        st "embedded app version = header" "[[ \"\$(app_version_of $t/src)\" == \"\$(payload_field app)\" ]]"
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
    docker run --rm --read-only --tmpfs /tmp --user 10001:10001 --entrypoint python3 -e LS_DATA=/tmp/pls \
        -e LS_KOMETA_DIR=/tmp/pls-kometa -e LS_NO_SCHEDULER=1 \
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
    printf '  %s|%s  %splex-listsync%s  v%-8s host: %-21s%s|%s\n' "$C" "$NC" "$B" "$NC" "$SCRIPT_VERSION" "$(hostname -s | cut -c1-21)" "$C" "$NC"
    printf '  %s+------------------------------------------------------------+%s\n' "$C" "$NC"
    printf '  State: %b   Container: %s   Mode: %b\n' "$inst" "$ctr" "$mode"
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
        printf '   8) Status            9) Logs (app, Kometa)\n'
        printf '   N) Sync now          (all lists, Kometa, Seerr, watchlists; in the foreground)\n'
        printf '   D) docker-dashboard  (write / refresh the custom-app entry)\n'
        printf '  %sMaintenance%s\n' "$B" "$NC"
        printf '   B) Backup   R) Restore...   U) Uninstall...\n'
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
            n) menu_action sync_now ;;
            d) menu_action dashboard_register ;;
            b) printf '   1) This host only (default for BACKUP_FORMAT=%s)   2) Portable: passphrase-encrypted, any host\n' "${CFG[BACKUP_FORMAT]}"
               ask f "Backup type" "$([[ ${CFG[BACKUP_FORMAT]} == portable ]] && echo 2 || echo 1)"
               if [[ "$f" == 2 ]]; then BACKUP_FORMAT_OPT=portable; else BACKUP_FORMAT_OPT=host; fi
               menu_action do_backup; BACKUP_FORMAT_OPT="" ;;
            r) list_backups | head -n 5 | sed 's/^/    /'
               ask f "Archive to restore" "$(list_backups | head -n1)"
               [[ -n "$f" ]] && menu_action do_restore "$f" ;;
            u) menu_uninstall ;;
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
$SCRIPT_NAME v$SCRIPT_VERSION -- plex-listsync (lists -> Plex collections, playlists, watchlists) installer and lifecycle manager

Usage: sudo $(basename "$SCRIPT_PATH") [options] [action]

Actions (default: interactive menu)
  --install              Full install / reconfigure (wizard, vault, Docker, account, build, start)
  --apply                Re-render compose, build the image if missing/changed, start
  --rebuild              Rebuild the app image without cache (re-pulls the base and Kometa images), start
  --start | --stop | --restart
  --status               Settings, container health, URL, lists, Kometa runner, docker-dashboard entry
  --logs [N]             Last N app container log lines (default 100)
  --kometa-log [N]       Last N lines of the last Kometa run (default 120)
  --sync                 Run every list now in the foreground (lists, Kometa, Seerr, watchlists)
  --dashboard            Write / refresh the docker-dashboard custom-app entry
  --settings             Settings menu (login, password, container)
  --show-config          Print container/host settings
  --set KEY VALUE        Change one container/host setting (see --show-config), then --apply
  --password             Set the web UI password (prompt; reads one line from stdin when piped), then --restart
  --backup [--portable]  Archive data + settings + vault to BACKUP_DIR. --portable: encrypted with a passphrase and
                         restorable on any host (BACKUP_FORMAT=portable makes that the default)
  --restore FILE         Restore an archive (keyword RESTORE). Portable backups (.plsbak) also restore onto a
                         machine with nothing installed: prerequisites, Docker, build and start included
  --passphrase-file FILE Portable backup passphrase (first line), for scripts; or set LS_BACKUP_PASSPHRASE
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
  sudo $(basename "$LS_INSTALL_BIN") --set BIND_ADDRESS 127.0.0.1 && sudo $(basename "$LS_INSTALL_BIN") --apply
  sudo $(basename "$LS_INSTALL_BIN") --set KOMETA_IMAGE kometateam/kometa:v2.5.4 && sudo $(basename "$LS_INSTALL_BIN") --apply
  sudo $(basename "$LS_INSTALL_BIN") --sync && sudo $(basename "$LS_INSTALL_BIN") --kometa-log 200
  echo 'N3w-Passw0rd' | sudo $(basename "$LS_INSTALL_BIN") --password && sudo $(basename "$LS_INSTALL_BIN") --restart

Files
  $CONF_FILE    container/host settings (0600)
  $SECRETS_FILE             encrypted vault (web UI password, app encryption key)
  <DATA_DIR>/app/settings.json                    lists, profiles, connections (secrets encrypted)
  <DATA_DIR>/app/state.json                       run history, watchlist/Seerr memory
  <DATA_DIR>/kometa/config.yml                    Kometa config, generated by the app on every run
  <DATA_DIR>/kometa/.plex-listsync/last-run.log   output of the last Kometa run
  $LS_LOG_DIR/installer-*.log    run logs (newest $LOG_KEEP kept)
EOF
}

check_root() {
    [[ $EUID -eq 0 ]] && return 0
    command -v sudo >/dev/null 2>&1 || die "Run as root (sudo not found)."
    exec sudo -E bash "$SCRIPT_PATH" "$@"
}

acquire_lock() {
    exec 9>"$LS_LOCK_FILE"
    flock -n 9 || die "Another $SCRIPT_NAME run is in progress ($LS_LOCK_FILE)."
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
            --sync)          action=sync ;;
            --kometa-log)    action=kometalog; [[ "${2:-}" =~ ^[0-9]+$ ]] && { arg1=$2; shift; } ;;
            --dashboard)     action=dashboard ;;
            --backup)        action=backup ;;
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
        sync)        require_installed; sync_now ;;
        kometalog)   kometa_run_log "${arg1:-120}" ;;
        dashboard)   dashboard_register ;;
        backup)      do_backup ;;
        restore)     do_restore "$arg1" ;;
        rekey)       secrets_rekey ;;
        uninstall)   uninstall_stack ;;
        appselftest) app_self_test ;;
    esac
    _log_file INFO "Finished action=$action"
}

main "$@"
exit $?
: <<'__PLS_PAYLOAD_END__'
__PLS_PAYLOAD__ app=1.1.5 sha256=36aea92e65c0a5c73bfd6860c822562d9388caa185f1e680ff6ca6057a90789f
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
f1/+vvx9+fuf4u//B3qeDdkA2AQA
__PLS_PAYLOAD_END__
