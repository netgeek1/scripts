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

readonly SCRIPT_VERSION="1.2.1"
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
__PLS_PAYLOAD__ app=1.2.1 sha256=5fda88a16cf8377bf020484fc468ef0707cb5e5613435b1b25cd4f9525706e51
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
__PLS_PAYLOAD_END__
