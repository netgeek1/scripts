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

readonly SCRIPT_VERSION="1.2.8"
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

# plan_now  -- Plan (dry run): what a run would change; changes nothing
plan_now() {
    ensure_config
    is_running || die "The app container is not running (menu 5 / --start)."
    (( DRY_RUN )) && { run docker exec "${CFG[CONTAINER_NAME]}" python3 /app/app.py plan; return 0; }
    log_step "Plan (dry run): reading every enabled list and comparing with Plex; nothing is changed"
    docker exec "${CFG[CONTAINER_NAME]}" python3 /app/app.py plan | sed 's/^/  /'
    log_info "Every title is listed in the web UI: Plan & changes."
}

# journal_show  -- what recent runs changed (undo from the web UI: Plan & changes)
journal_show() {
    ensure_config
    is_running || die "The app container is not running (menu 5 / --start)."
    docker exec "${CFG[CONTAINER_NAME]}" python3 /app/app.py journal | sed 's/^/  /'
}

# diag_report [FILE]  -- app diagnostics (secrets removed) plus host and container facts, to a root-only file
diag_report() {
    ensure_config
    local out=${1:-$LS_LOG_DIR/diagnostics-$(date +%Y%m%d-%H%M%S).txt}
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
            printf '\n== Kometa runner container log (last 40)\n'
            { show_logs 40 "" kometa 2>&1 || true; } | sed 's/^/  /'
            printf '\n== Browser container log (last 30)\n'
            { show_logs 30 "" browser 2>&1 || true; } | sed 's/^/  /'
        fi
    } >"$tmp" 2>&1 || true
    install -m 600 -o root -g root -- "$tmp" "$out" 2>/dev/null || { cp -- "$tmp" "$out"; chmod 600 -- "$out"; }
    rm -f -- "$tmp"
    log_ok "Diagnostics report: $out ($(wc -l <"$out") lines; keys and tokens removed -- read it before sharing)"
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
    printf '   5) Installer run logs         6) Browser container log\n'
    printf '   7) Diagnostics report (file)  8) Change journal (what runs changed)\n   0) Back\n'
    local ch; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) show_logs 100 | sed 's/^/  /' ;;
        2) show_logs 50 follow || true ;;
        3) kometa_run_log 150 | sed 's/^/  /' ;;
        4) show_logs 60 "" kometa | sed 's/^/  /' ;;
        6) show_logs 60 "" browser | sed 's/^/  /' ;;
        7) diag_report ;;
        8) journal_show ;;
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
        st "payload has journal/plan/diag" "[[ -f $t/src/app/journal.py && -f $t/src/app/plan.py && -f $t/src/app/diag.py ]]"
        st "runner quotes test-run limits" "grep -qF -- '--run-collections \"\$RC\"' $t/src/kometa/kometa-runner.sh"
    else
        st "source checkout next to script" 'is_source_dir "$SCRIPT_DIR"'
        st "runner quotes test-run limits" "grep -qF -- '--run-collections \"\$RC\"' \"\$SCRIPT_DIR/kometa/kometa-runner.sh\""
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
        printf '   P) Plan (dry run)    (what a run would change; changes nothing)\n'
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
            p) menu_action plan_now ;;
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
  --plan                 Plan (dry run): what a run would change, list by list; changes nothing
  --journal              What recent runs changed (undo it in the web UI: Plan & changes)
  --diag [FILE]          Write a diagnostics report (keys/tokens removed) to FILE
                         (default /var/log/plex-listsync/diagnostics-<time>.txt, root-only)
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
            --plan)          action=plan ;;
            --journal)       action=journal ;;
            --diag)          action=diag; [[ -n "${2:-}" && "${2:0:2}" != "--" ]] && { arg1=$2; shift; } ;;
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
        plan)        require_installed; plan_now ;;
        journal)     require_installed; journal_show ;;
        diag)        diag_report "${arg1:-}" ;;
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
__PLS_PAYLOAD__ app=1.2.8 sha256=1e79cf48bdcb3db2464c616b86c02c42bcee234df4ea11f0e33dc809a1890868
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
+IgEAKgHAA==
__PLS_PAYLOAD_END__
