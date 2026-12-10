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

readonly SCRIPT_VERSION="1.2.5"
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
__PLS_PAYLOAD__ app=1.2.5 sha256=919e154722cace158a63470cf431a5232cbb64af767cce8725fb56fb4961b71c
H4sIAAAAAAACA+w8TWwjWVoZYNGomEWLAAEHpDfV293lHtuxkzhJp6dG407c3ZlO4ih2pqeVCaVK
1bNdk3KVt145P5PJAYGEFhAITntAIKFd7XHRXjnAIiQkTqAFiQviBloJcQFOi6b5vu+9Kpedcrqn
p7sHManu2FXv53vf+/6/9155LXQOedTxfD7z0q4KXIsLC/QN1+T3/FK1OlNZqszPzy1UF6l8aWl+
foZVZl7BNRSxHTE28yW9rjHzRV7aNcYGPj8p+Z6IxWngMCcMYtsLeMS8vt3l2ODu0PNjdnA63rLk
BcAK3+dRWfSYEUYrzCXhZAfQ3mWleAJyuaBdI3D1VsNa36zfbzBPsIEXBNxlPR5xZgcuC494FHmu
feBzduzFPVYqEbySHXWZEfc4S8dlA1sILhCmF4ssXMHj2Au6hTLbPo17YQAtnUOYjWA2DKOG9AJm
DwazEf/G0It4nwexKMcncRnh3QsjZrPO0PdPWcQHUegOHQ9RIlyKCCI7HtDG9QB8XGS83CUIQFca
emW+XJ0vCd/rlw7C8PA4jPrvip49V1tceVv2eQeb14fQOBIrLOBxl/PDKrvBVn176HJm1IO4F4UD
zwECvmD213fuZ+ZhTkVZu7fT3GRfPxu1Pdeoc31723q/sdNab26Z1fJcuaZpG/W7jQ0WRt1yOOBB
Kk+iTAJVjr3Y56Y+Jhs6+1BjdE3t5nLhRN4g9sLA1LehM0gqCIGDBQIY4tunBI2E6NiOnZ587ERh
n+EtO+YHwotBBoyHYZ/HNnuLde1BCWwpyFLhGVAAyRQ0/NfPMtM+f4aetuSuqV/KXV3TGlvvs+3H
7QfNrbXmVvvRznq7cfdxu7HaXGuYVTWOrN/durt7715jp7E2qljftraa1mp99UHDWlvfGatYW2/V
7240LLxXmFvQbvVh2mqjZa3V23Vz1rWBOGnZw+Zmo10neLOHknBp3XZzp20uV5Yrmrba3H6cq09s
Nu5fLNV2dreUhsyzUh8UapAoNitF+X3YjRss6rNSZwrIEQ5sFj81GsTp9UOwRjvMfiv6gCoQfwDV
P3S9iJUGTE44MzmodHrhccCq4O6qK/Q5pRXCXqpUWEo0KE2mRUjAX3lwClZMSY8GOrwVBqUoDMmm
urxjD/34Dhs3bdEwEGDVmC3ItiEygkdHngNW0nHCYRBTY267ZW231djJoqo9au48BH4RAlrjg+1m
q8GIS+83N3Y3G2xPJ3T1ItPVfPR9TXvQqG+0H5BMALpeEMN4tm/OVwQ8xl6fh8PYXMQHdMFxacAj
L3TNOaqPeBx5XJjzJByrm2swiKIDDTMiBT72uO3HPRz0GmsGYOjDCB0HGuphNAgFXyFyCKfH3SGS
A1QEpkq6jRVAHeaDswHFPkKqQSG6kih0uBBlTQ7fHQaeE0YBDlg6wM9Kmf6tIC2o9Bg/q3RbkkMI
KllURXLSVEQ9lKJDlcS4BHJYAimiKbr8aFb0+rIrMAlQKflhF2M1KsMPIMEK/MHMn9P/Ix1fdoyB
Qd5SrTYt/pP3Y/HfYq26NMNqV/HfS7+Q/+Vo2OlYjg3aMft/gv/VyuLi3BX/vwj+l7te7HWDMOIv
lv+X5H+VysL8BP/nFheWrvK/V5P/QaYQ9u3Yc2xMThxwWjEkMxBJoFSUtVvazNX15dH/Srm6WL79
Yt3AZ7f/1YVq7cr+f4H8r9bmqrcXF+ZqtaWFSm1heaFye/Gl2X/g+wT/5xcWalf2/1Vcsz3I12Yd
WjuYHVtDoRQr5vCAH9agZwtu2ZBw0aPMvWZmfgdg/OeTJ08++c2//MPrX33zK93/+Y39P31tZuY1
Bf/34e+vof5rv/DDH3/3v7+1Nln/tOvJWhH/T7tmvg1t3oWbf4K/n4D7n7wy6S9C/xeWl6qV2jKo
4cISqO5ydeH2S4v/qpWL+j+/VL3S/y9e/0UM4WDfC7qg6wdReCx4BHcfhcMosH24ww5eCDdy1Qdu
BNQ5XJBtwMv1bOz85Pf+4j27evrxN//kX781pv+/DX9/B7r7g/34tV/68a0fTNYPfDvA/qH1D//x
bw9fjyfrvwl/vwX9b/zo3zszP/9TP5dX/2tQ/1ff/f4f/fJ33vqVyXqcKcLf/d7Pdt/+g9dfv1Af
QyoEDW68sbzxz0tf8fPw/69PnzzRvv2dbz1eWv40r/5voZ7/+fy9R3//Nz+crH8G/UT0nvzj9370
/T/7l9Nfnez/uzg/gL/nLd268etveJP117/65NZPf+2NX/z4ONjK3if284+x0afSfv4M3L5xZRK/
1PafFvvX1nfK7fr9V5b/1y7k//O1q/z/lVwtrxvY8TDiK2zZXlha6tRuL7lzy251aW5p+Xansri8
vLhcWTxwarUrZfl/qv9JLP+yrsv1f3GuslibPP9B679X+v8K1v/enB2KaPbAC2Z5cJRsNWq6rmvj
py1K6hjG59oq19ROuRtyQRtvGUCzKZzZHdu1o2i2FQbwRZt5dybOftiuKwGoeJNJwJpvO4eCGWnc
ytrhgFUrgCXhnSLHdlqtImtH9mHMjjybPQ6Hgdc5LVxoNxiKHhdFrYnbrZwDVu9x3z+lW4Y7xpgg
Aw14VBoKPEIShbhBB0V2ZrtR7jN6AgnBdtfL2vty83aFASBmWWov17K0Zzy3seE5PMBtzc31NjHL
6w/CKGadYeDEYeiLpKDXt53kPkxLI57cCTxiEydPcs8S6JYWeH2ujXrJ6WrE2I5vi0Omqu7hQ5Ht
cDEAVvIi+0iESNAidHK9CFhcTLoXYc6BayEMS1aF0WkGpIUoJXBbcJ+OrzKQ5BFTi+RepSTJo0xH
kieZpYxmTBKTPmKAP3pQcpMWgLBpWoZBzGQ6nUvRNXXqAUrGGLjbfmDRDroJBC+DUnlRGJS7PDb0
jZaVVuPurV6QzbfrrdYlzbFaNd9qWi0M0HY3pg2QbSE7MRNx1jUNjyqYklWGZQV2n1sWcCPGxX+r
E/ouj0xdPsJQ6BWcMOh43T19s/6Btdrcaje22tZGY+t++4G+D6Dm2C2G2bv6GuvSaq4+tGCeQCWr
ud0GQrWoz5k+APpayXEAfYXN1QBNMTwA1YlDMAgCyvZ0sEh2dKrvQx3ICPeOuHWAS09QuVirzS+e
ayQnJomIASMXtFG2enen+UiyIJEZzYpR2a0ByB7aBUDknKXXtURvmeey0juApMvxbITlhC5ttvOT
AYgqbeanmJ9rFh1c4C5ASzWn3DjiQWwUNE1zeYepQyUWntgxOkFhhXb83031tHwc2QOBNVSBXbAE
7Ilxy466YEdu3To8xjvVFS+vw1I5GpXiZQMqSs/UISHvYxvN61irEOlmk1VC+wA86w9sQFKeHzPs
MpoylA8WRiBBxdFohfRsUmbMqWDwPB1Yb3cMDEpzYQwITCcIwTwdrlyAHXGITYPUroCEh10vSKjq
AsyFSrUI/Hr06FEJbSfQ3nPsmIOY3LxrC8+BtrbfnzwfdvN8hIIaoxNcoLiWqVZcUWwF62/0RbfI
UEDMhUpFcUc1VtbPCA/Ne7aP9hA6hJEJEordCgXZUQEj4bDCQ0MBUfTIYbEC346GXHs6u1XrA5Az
4/m4/UJ4jarwLpqGA94BW2sphOXUAbk4mfc1xsGOnrKBHfcg2ojZrDzX8zE4Q678vY/8L1JAQZ6L
9QAl0bMPuUhP8yidR50+OWVe4PjgPt2EtAm9aJQ3wTQmo+gEACk/yZBXIYmK6YlJKXvCEjzOYpBW
Ubk2oT1Zuz+uR7TERX2tNCIxUqbYHTBn4zwBeoArEAYYvEEq12JQVuV7+gel1RCsYBCX2qcDXmrS
KUpB5l0PQgGi39Fzu92LQMzG27fqm43mzvr99a28Lju8A5oDwdV26HvOaTJEKVLleX1WcSGDMIxC
P+1Bfl7P6gX20vDEWOlzXyCyoAaSoOSIU5kqEEnVkzHVSqBGF1lyIDQTT6R8kmAB3rtZl0LQvcDl
JxOwc2IsdJLlMW9P3gz6lntx39cnhrIH3iwd5csbEiumzCaVvZzZFNNKGYVZMciPMOUia6u5u7Pa
sNqPtxutTMPEqVvqvKIwzw5X2NGejiYL2As2hUHoeYTH9kYRAEYe66uNVhnSjr4wCud5EA9h9hLc
me7bBxyjEQAsbzHyAP21weLI4uQBK2D+vdAVsiJ52D+/YC/TKx/Lh+tba3koKgtm8QDPrbtmsvau
no3CqKk672lByjQATRZp2/pafbsNIeqoqYyAnB5YAmGiATKS1fr2Tv1h21p9UN9ptzKw4757kLRH
KlGfo8L4ZBIQm2t3FYScCX0EaTYlVVZyct5MOr6322o/qrdX0VusPqzfzzK/43snYKdBj0fcH0P8
3sb6B9v19k5zw0o4nsHfy+BP3dQ2xfoI18nWHKO3nNaN9yH2zbaWlZYivzBV4+R0c+NefXejnZlK
3xMCZa4Pfj+ZBIn95nqrtb5139psro0hj7pmku8e+WNZW3hRVku91iAm1T4pz1V9aGYlDaaYALVp
MjwAm60e/NAGsR3FAoPhMw0GzS4MdhC6p5m4B/HBgQ0B8XsQkykdc6meoGPQgcMN7FqExNGJL3p2
DOn091qQ0NEAqWOXsJxhBGNm50LFAT9Oi2Fa/qmlZg3tiwRItkON8QWescYuktQUAkDcsLc/Htoj
zr6cmKF7gMC4O4eqPSzeTwcGiJaXYARBD5iIvkhrIVXxXIhDDGiW0iVpdYEK0yJXvaW4QOgJ+4hC
ngSMmdwUMAyqaNLM4ujYcjTyNMeXsNh8BskZialcLILUDDL1XOmRVRa1S6RH5LExhGCTUtOx0Gwl
m9iD0ZcMW2EQY8jb/WKWM1B4ENl4aj1pkzyix0hCL1mXPimfMRldWpZcgLAsQ0dq6YWyO+xDogiY
Fsnhg6TPAbX7HpgdcKImHgX3MeAEbGepSzHXG6kwyTzTkxhuzYNBhYcdATndjmMIoPAtiDsMU2J0
s+b4m1p0U6ZBzkcaHYpxxsgZ5Ecs/YuMeRa1xuTiTFIMwvqwLzN57JlVqWnan3QpkiObYgEaJwMI
lyCnP/tQgvsQlyPK5fL+Ob48IUVKHpAcl5bCdPHqgRKgfBknSdQCtccYhRfZCcYPrmfr+9KvnpBT
TSVMTtZ2XVplqEwak2RKFwxIZto+rrmRzUPyjVkXQmbCvuDLRl6gEkwFERdUDTI8Ev3CCP8UlpxF
oYBo4YSfAtVNCZVEMOQTR3mNWx4OyG5RuDcWc+CYKsZA7A6xzM1k9O5lBpK4lNIXrTaEysrWWH0e
dXnq1I08BIGWhREkyZm3TFZ9ivUVn8P2rsvFyOewvOJyu0vYm/T54oIKyDCGgs3SK0cXIguqzLUJ
supSMy3isVJMiIGysg7ghNhpL9rTVaKskoNIxtx7OiIEZbgGIFGKI6/bhSRSLpGObLJcihuizlLy
HPCT2IJnQ4DBtU8MGotET47KgVn4EpaKOyJoFjlFFiM+Ki6EsQMI6LMY0ytZpgyqI077CyiHCZ57
pWptZb9Q+Mw5FuFsJlk/0bTIaAoA2IRplD0RAmH6dmzg+r4Ag2fqYEWGuLxK08K5p5OajHnBddA0
wC7iTPUIPSXOVyfviNshuo0vUsHD+OypdCwvwKma+CFtMgYAOc61z/uQv8K4tBvjAlzKRnhwIRmB
3qrN/igLwRVkcirUFbsRldOy/QSjPF8GyOWKK5RbQXj8nN4rDPzTPM+FTZDmWQ+WWb+BQcHQ2sHQ
9sEGIBATP4pJNoIMppRhBFi9j1ekRUMIo/K9Xp1egfMEs31cx8ZVMzQx3Qjff6O1rduXWZI8wuHJ
rfyYHirkWlZCPF3Xt6GQGW6Erx0EhRVGr+fJ5UCV9MqdRCOMaI2vC5IUAAU46CEu26n1SPmKN+7h
ldlqzw7wFW2gYQ+Tbdwme55AI58LND3Fg6lsBHOB68Oy8Usm/cjIXk757mhVcQIiVku7QdYVH43C
9PjubfBs79AJ4dzBsJGFtQa0GzG6DSXIN8lOjku2IX4plnu4UQj0UBvFqNz4vupon5hJgUeeY0WL
9mRH+7UQH0POKFJm5/oRnxwJmkTDOMmLupDpJ0kQgSbaBRM6MvBQS/GXoLJ8trYw5qMVa0Sr40Ui
XmE0ebL7tHeNvjwx4ZLVCyofQb+ARkpNR7kkJYpGKJk9IoqUOFWsVhqUV7OjaJrktXFHmtDr2agm
Y1SO2PguvMQEnEuIuIOmealmEQUVw4CZyPMy0/OyD30XfAqpOrTDrW9kYcq8WWImc6TelkdxvP6J
jvxRzmSEJe1holP2p4bzdTnBmCw9vhCcvP3s2MHNWEbmNz+5SbE01NA2SPI+/1Dw5J1pG7AF+2KD
JBXK4wnGpGEghVCGYQ8kZz8xAlJTXpURUDviuaqp6lRAu5JJgff20wyD3oNO45LkzK/Uoj0dLKVM
bTMTAhBJOH126xa6aE4IHSonjQANjG5wGzWJvXAxVW2yJmEb3Ha8wCM3nqbdcDMMXFA3PRs/jAmX
EhzM12B8CkhAxeExQV7+5sMBN5zCOaHkIEp8L+25v3+eS2Y1WxNmOJ3Us29jTIA2ERG9lPDYQNpX
2UUREQPOBFd0SzjsadIkK3NTbM4WKNXQ6UlZCuQBG5pZCjVrZAD2CIztULSatBshmDWekJDIrvzE
4YOYNegLzQVlxs4Ke8p1DbD/hr3C7m408HcFcuYAUHI5YMtDQuYeipWdI1bHPZterBeH3kBX7LXp
N1lgZvtJeMkvuOm9/TwP93wsHefmZ48zRnEEnaKI+oAi7lDubq019Sk2/HTAGdajRVW9EgP1asUJ
YCnqJnp6iddBkMf2yNzJLmOW7qJ5zZAYFzQEhoVyDWky6B2rfObYN2Nz76B2MLtrQ9lxj6NzICeZ
2KXns8l4YikAIfOc/BQ4U5+YZbRgwEZ6jYIO4Bn0SpaZ7vpHXaGSWa7MZFVJDf7ABIxv5e4qTmyG
j8C44BxR27PsI69oss74+mgpg27pDDNJ4FPUwRvj5vXH1/vX3dL1B9c3r7duFs7xB1X0qZvpOMvs
WiY+YxjrBXdQ5MADxeYw7pSWpyxqPsvCZudm7sqmfoZf5+k+/AQzERMTP3JTHHCPHj/Oj7VlXSbF
gdmGPoQbafALzUCcyH5CJsmMdH1HpjQKEwxLKJVNY1oZvj6rXbkkAv4si14YYkmJTGJTuQcHibYU
P2DcRGB0YVeXWgKjz84LslMkSTImbGNuiezoaBWFNIBHFhh3I0Vo+iqaXORSqxbyQUFItutwUd04
KEyXKlp9EMLugqSosFAhLeSJTkkF5g4jjISRWWBN7sg6T8b5aky0ITDrNLB9Xkc6xYlOc6ROfIKs
Vhumq/EJBszJz+94QWxQ2tP3aDU0yxVr9HM185WCWoiKK3jYDXWd9DwnkiBZzYyooBmAR0aKXl4E
0dHPANC5IjJYM1o5TxdVxnF1EVP1FpvcrzkF7yJUTjFamh/FuAreHnkc1ZMKDUxdoW+hoLJWmVMA
MfZzZ/zUqebOmCWGhY5FC1rvwNAdlzxSJPEs1qXrvoSWSZ9FOSWTPovglKOAduL+l71/327jSPJG
0fmbT1EudzeqLBC86GIbMqUtS3Jb07KkLdLumQ9io4tAgUQTQGFQAC9N4az9NHut8xznTc6TnPhF
RGZlVhVAUJY9s8/XmmkTVZXXyMjIiMi40HK1zAMu6Ii36NOxk9EhHDnrH2wTSjSDvVo9AasJdwga
hFa1RFI+faIObZ02GJYdnn4NLwryJJ8PPMVgcdqBwNUoCR0DEu8D25LKEo/cto2ysliWoT8mtTl1
yIHbtdVjouwULA+RTdbOoh3WzuaLceRoQasq0ItkRKOMYs9ajKqXDMTcKtNsKr0V6g6ZWp6uruWC
IF/BTTJcxgtatRMSuS38GljRhjTUMJdo9gJDF9VQjVX43BulyYyQePLZbjHUn6DEwMmpscMW/rUI
rXpYLrD2KqM0E0g1eiQRDzWcdmnDUZE8uqC95+u4jUqd2J3uaTpJZ4jXEsVW3V23EXXcMxLNcd2x
euBSYu3IDX3XBXcuIwv9WYEBPX+PspNhZE0YPLzs+fjF/XRsUeBYj37irarDPFKuXhcgWe61i8wn
V5IXl64yWpczeq/LRYX4x3+XiGuxmUdxkPM9cyRDcggzz7BGuNA1hoXamgWmz2Z1QWzGw0kEHqAq
B0z42N+FqTL92a0dMTVmGCn62Z0nw1E0iT/bHqQjZ6LqSBZuKmiNtzvf5Re9J7VT5kAVajcWUal1
WO2zBYOAigsRp3M1LCEmjC8KtgEdEEvKb4fz6yj3uVLayLlbWPQY5VKQQfj28qoTckBTvbsUvTQ1
cewVBw6g9AAyuvIt3EY/aNzknYY1PWkcd8bHy0bIjY1FUzLOiH9gVclZdhnGtawvIOBZsDBSjEUw
8b9QB2JxMJFZHG/ElBummrg1hlyngcqN42UQsQeWeasiK32IQ2ZDRA0EkJT2RFy3fLBgLC1fDT8c
lwu0UE+1MKeLWSI6dq/UeQpehUBRYCmAIT0qI004SsXUdcerLOyJYCFbWVI5NkeN6Idf9uK+X/Li
PgpXy7msx8UDMWa/uF91qRjnsJkJj356cUICeNIPnnFoyeAoO0+hLQO9S/uPjUIfEgtLMTSOZ+9e
BX+heRNvqyFpc1/N7zNAF/fD9d2b9qKL+7Htudxime/YBKukedMiD5/g1WSnAp1X4VJwf38bOoak
NycZrZhlu/4Kw9M4E6M9l1uehtZqiNcjveJt1j9pEYsbPAms+dwTtB82b2vaonbHiJ2Xw9EoGBCJ
lTvOxqsJ25bwcM/R8YLoz6iyVDmuMfot96w19C64678vDfAQK44wBkDmwTwlTAdWHlRXqmDo9WA5
m8+neXsHBLzlg2nn/o6/45oB7lzG0OloBzC4vr8s5Ne9h1X6xfYdYvnA/lvAxQe7e+1akN9mesNz
nKUDALEM2/lZYtHpMluM+gB1K3jnI8WtWMSYtDHqtEqkRPkUC+P38qMQMyvdW+lw090Ej6Va4gp7
8k+irmyILpeVmGq+M5+JX14IRf14SAsbb91tw7Mrb280xNn86kVBTWpHzu67YVmecY9p+t5V65k8
vuuJRiewcyrQGdzgBhtyLDRAIBvNQF/Gy+BGbejsaUcf6X117HKBxveyfIDz1WzZgM+dSOJMo4km
7j4XHRqxXm9wQksrdxgz4A0Ps7wE71V9c9kDHT8/0Ar83jw5S6yLyfnECZRtLjs+E3crGCt+poHv
vFfVM4tT+c53Uza5QM0dvhOp53t5e4mFzdReR9ULc6KqTSbX0bSwd4CCAQzjVKU6079321sHKaPR
WHXL2Hdog4zS8bONfj/Jy3cG7tB8xTXZ9fptw4zUfXHs+AG3XR1ocC+ADNWX802LdIc4vx6xBLXu
BAgdT2inFfu2GTyM4+XWbTuGh3hAI7YPGC/tzeFAjcK7i9kIBcrvSlbsdveaeO0rB9UMiqkerAVA
/d1JDU5Ps9FoDUrjs4PR8Gb3V9Loyjzknq683fR2nXv9x9hvYsBjmOWbTnf1nwS0dQxiOKqP0tBW
KNb8q9GU/YIVsMSE8yaWe0gewt5uvKEMO2cn79rNxmBE0IoSfv8m2+/OULCbFGCmSayysqpsA+3C
cQC6vW+O2VEGk/GH5ouS7LwTSvD97hwSkgET00dCjgqJ9NQIeO3RVf8MlM/CRx0be3fqpiLZYUg1
nJxbXba+OkUecI07WoMbACoHbJo7wI+Nt/AsvSAwrdnEUuC2g+m3A++Nv5xt9lYPicWn7XvmvzSU
LIER0e4yvhM8P6NBvQlmY3wggz/RzxxcVy4e28RnOQouZbxUKVP1iRUlTlGi7DFa2Wr28sw4F1/0
qvpH28+OGeYKM/+yP2+0sV5utfuY+oYWc7V3mLADiXx5BCr134XVqMJIV60eMvqx63tCbASBr74y
i2i4fd937vebrHv9pxMSFe0Otsy6iXdlT7loLBERPOTekEmvQC4tgsG08kkyzc+yecm4zYpH/426
f07FcwCTRPwAD6dEyJiuGUYj3gDiK22zDcTZPPszQrx2C6uyM9rgXjeuXNayi767dEYm74SWzIhY
TQNu+k2oc607CP5jdJS4TOPm+TI14t+d3WPzveLXo+DBt3rITDID2UDd8QtG0kCrlqx5M+zNkmmq
4nqTe2sGfO+eHzyKyyECiND1sllfZs82CdSa3iFAXoPuWQy9nLcyMQxX3tAoFxbinxn568ZpVGxX
vfiTNglgciCAgVBDc1PDQ5Jm4qZO6gA34yVg1Ak6eTKejtKDzlzWqhl0xfDZqdhpf3N8vMF+66cn
i9O1G45LfM4d94mbq7iSuOPxohMo001Zk/8hB00vy86H6dpDtqtlPudSDBzbFWZWBd6OiYcacw74
8j6KCZis9wjVtBFc6HSUgEhgNAOlS5svLZu7F0urM8JbsSqIVkzq5ymWMkgChQonx+NwaNGbdJ73
iB4F4jBonR88tJk45Etdu7WlLrVUhy1iUfk/4qydWIzqp6OUBIQ6nFqLS2rF9BlRyQDTafn3kDQm
2S9vnmvYrMhE0SoSuNLZe50H2WDAlxuvn72Jt7qHz3542X337OhHRn4OC0Z4E83Cv3Webf+vZPuf
u9vftro728c3e8393d3lH8phhrSb+shGJg4OwiuVoqMZENGIuz++PTxaE6nrSG0w59uFsKPuS9a5
MCpSJWowikCDCHZfvkGiyxexpwOyMaQkvFIUXkx6HEbpKeKKmSA8OxqnjBbrT3AV1luBg70/0fky
/Gd6QHtrlP4JZ6P5gEv5bj+jn6sg9R16aE+frIWYxHmKpuuBZgICFMvYGsMbi+pxHLdWix2vpmuA
i+rCPqzivCtXgAO+A2zv7NyUx7NsP9r9ZnfnZroMq3d8m9901WNABZ8VBYgY986ABVjgh7v7cW1E
jhkiW8KsvOnfLiLkmxsNDb7QJhaZLJz3tbkVfM5/XtSPrDdP59siA4dqCAbsaxH3yHStipUan8xg
zWUeXeauxfoouRaq0MidmHvzLLja2yOMp8MpuQyOnr8LHn67uxsbL5EKqK3pOt9w5kNwXN2iPQ22
+tzemT0fZXkRsW+T7V5FOwzvQOPbtiStWbe4lYuicotNmYODd7se3r09fIkr4dqOsfmZbHDNqBAZ
6Oib1kcHNdE+p4vxtItK60zgL89wGKtR/bQmNqC9YEHW2AMeDxGVi4hDpdZekaMxlK6/Fj+h8Z5X
vlzmLcSVi1BvtQ37JnYFa2zYvevpwXCCtHTlC06CQREEsQDuEf+K5glOzQMD2SbNMx1nEz31xeuD
ILQN2/a4pZ7oVQTaCOgK8EvYuXOU2siiT0WJy2Ur6uyVEVIKxJr0CQgM9RaSQfdTiXvixHjBN4Ty
ncXCNBYrpKsTlTdX0yC0MyEL+grYSyCvRVKMtYe2owpuVPaO7U0joPZGQ3u+m8jLMpTemC8Nr3PY
Jl509lg8ZxtpfYULmD2VaPvpRWioBlc8QO5cvaF2LbFnuK+qOESx+ZKppzmFHX2zDIyEzNHwpGUi
Ztom8a02IjOSWoMr5yzBa+DHljR+6y16RALw4sjc2/+akw7vtW/Q49IGmizo1oMYPHTNdQEgll4N
59GuayODyRJnJhDcW7ut1+xa2/ZeDSjh8lsM50v2gHKcChEV9pQ1HEHUB72eUedpL2i1WrW5rxEh
wqHCPROmhd2vCZMcIJemTGXFs6rXCbNzowipGzLHUGiv7cUP7lAgginoBFFwvBbM5QadPsxarYkF
V2DqINwObqhGYSXZkUf2T6Hn45JVEHugsB6DSoXDySBzb07KjeP3zXBZ00bPtmFdpNc381Vw0+s0
4IxLowqDewG9b/M7lrb4JcBs3Fyh5IwNJwbCqDt5hV1qIC0GEVrsp7A4ZtNQp015G8a2odiD+8SB
OvWZroU6CtDoJ8vPgVJwl3RQCu3k8z6c5tkKPXJ8PFe5bda0avz8294sN3Te1xhD9ZO/STsNQnZg
W9W7c/uP4+0/9oM//tj+408NoT3UPEkzXIBqqjN/4ziGsRC9UId/aq7espI6BFmnkopqVHWpDsdR
HjMu0cKLp7CseMnfuGbFPTxON8bim7qIAWHdmtKB4zjRE30CeTjL8vmByQ4PK0ai1GwhcevpYFfY
tXqVkYULmGS1AyWCHXuufZQj4CP1/BHk5iMQ6aPO4CON8DgUn4IDRbl0NqtB533ICzQ1kxmA59ft
jomB73Z1knJO/ysj8P9/5f8pMvv9N+T/2dt9tHe/nP9r9+Gj3X/l//k9/q1K9OPpyqyxAfQoDX3b
cDQpHNLo+RkJ98PFGFF2koCo3HyRjAKin2k6aSHDDgn+p8L0ZQF0LlXLhuCaqFaejgbNLaS6WZye
MYOoekkif3KXhkQm0FIOEfR/Hli9BrvQc0QijlCE4y/gCOM0HpOfIG4FHIGCeLcFiXfzZHSebyFq
EYy5iylwVeqa36TBi/TiCOk6gneapIQEqhfvYpoJCON2YG6UOVAQT6WRG206TOk4aBLGTa9JhJtd
s18CK8YDjRWlQA7Fx2a6mLMleHCS9M4DDtKPZ1c7jDsqHLJ5EMHt3GQwQYw9jmUhUfMQqFR9+fn+
azuAQEHjnCcnslIG9gzf6Kfr4PUQEUMJSIga3zT+RVDd92bZaCQxuuA5gjnJHRlcMEnykzfJiXQ0
T85TToMEDGDo4CjmG6RTiOtbzzRmeYDIbSwdRz+/f00H/fPDQxrWiOPWmwBvyQSOo1iY2bDfpykY
a/ng51fWDTrhiMwzqprkaevXZlPqZdNr85s4tJmXWWkxGUIUx7BtFqI8m6xLtlSfXonnoXLfFLEu
HEmTn6sJmPzkRVuEil0Arlb8NGpsKqT5gDw9DPFQrUCFS0Ws9rf7+/eDKCd2bo5sOIXMSR+ITbDa
47X9mVJOp9qbwd9IlYiEhVC9NXWf890ZXkIXHG8dvjxEmqXD7g+vXr+ULqEAb/0jG5roRC+eIeT6
q/cwiVdSJdGJqfarP7959ab7/mX5fiLa4VQiH3dAlMzfbfOjix9Qqu/Qnx6LKab8ZTqiVlIpt5jC
LY0afhVvdUeSkKjQR71GaqJ4E20YBB9aoOAf2QkoWsKYEUR4nZ/BtdkALcZVzwvZz8bIIG8RI5qN
2R2rrVQn0BdBJrc1CpdW8BKEV0wYvoQB5GxU6GNAXzOmD/xNPH0l7MGMuEZQLLMpSaTLkeRsPp8t
H4sUjxB3Qkavh+mon3O+E2NhEAkJg6M2gEYbltaIe3Gzy1BryExEf4YnizmPhglNRFRZ7+fPICGm
COJCpFSuEdFKTns11bGyuoK6BhVh5t+cUzQMRkCAMpYQdMmMwIEwM6x94Va6Eo2GQ3Q6VS+Jq0/L
IxZFf6B0mNtgCPBNbxQqMQ3p0HkFlSsPqTg2+a4FxFNWSFxdh2qOUe6KyQQI/ZlgVwDlH/1sS5RB
6DzhW89ImIg2JbFlSyPjX2cZFmmSlTvKEN/PDKdh+2uReC4jpiVi7yiOYoPWMQAtlUvblzh/cxz8
xep0B8loxMeZv0TsWsVBlmA/g5L9Kox05egQ4MwlwWAxGm0zxp7OYO/NvZwPp0EVB9oBbVQctMnk
WrgDgtywz4cV7tfP+LDXsBowi86m24tpLm2OUbHUZojIkeEO+89ygRCOhXOoyIqWFSMJbTk3DM7B
0RAjFzc9w6jQcVXZBdMpoWX+2DnUbFuEHCSC9c4JRNKOvDuFgSaDYDqiN1bsPfpF4p61g/M0ncrp
jPWXTEzGMEkDG4IRoRm1g0M6PAkR99rBy2mIA4DfhwDIkezmU/Azwp/pjuYzGse4rBeHWoTvHJ3B
alUKBwu5WKLDGIk9oBeyYqhDwDqmAKi1653wpeH0dsbXzK9y2CSQqzzAVnuj7QYRStFpbliZvzLW
vpoHz2BI36S351CAt1otE2mWN7vhr6Qvu3lZVcc8mTCgMm/sRFnRVvCWUVLPCXo9h6smnYe0cg6e
8u3ydcvt4q9nWUMDYBIyPKXJEz9yzutk2Dnx6iZ27lBPtiB6p5+IDV2MJ/Fj6ubdqzfb2PlU1FSE
yl4cXDHDAtCnuAjTwIilATi3k+GYc3FijTi0U979B9bGrh3CMc7gs2L9OS8vL1vOwpWWqv7iM2TE
RiutUTbKxtn77LIZdMBTca1tvnO9mh+vq24nYxZsXVlDg7hPXRLCBP2FA5u2vhnCYpgcNHQC21qk
sXIsCDxIrXZ6IxI1vjpoKEX5Kesno8YxdXKSnWz3khkw7x/J5fccH9iWJjFouD2Wsit6YFKDcSPn
2Sh9w8dUJ5kNCVhIWXTQOExToVhy6qJX5zv1AsrVCIaV924l+rxiABJ8A+E1Qzr9eShch2cVJE6T
UDkhk8SMM0rY1+Hylvvv2oZbZtG2eaU3biPpECc2oNlJfOCdxvHnHGHROg/1N2vdjJ2kgtNOMprT
2lW7th+9fkd3AJZFxALw1Kw7JWdXmGKlErdaN/wqkNgReujAOO6PXV7f2vCXTBz3d/cf+qeHHB4w
LzSiKefMGE7O6Uzm04IYiYAHb26wqMqmk/iMOPLr15zh5dWX4CPLY6eNUDUBv+IsAB2k8wVBXC+G
8+sVeGIJnHBTrZP55DVBfVXpGmo0S9nfg06RQAhIkBA0igmPhl4ROkBbZsIrOmGGClXbBqz6Jxwn
aziYsxN6EAamyUWrvAyh3OF8MRgoH16wG9PRIlcmHKjIV/dsGSB8DCewAevy2GFdtLKJVeoICfmW
h+8zOnO47cuhqmtIrhmp8ifJlTOsZQNKa4x03a1injjoc8znNzmqAdmND6XNDqIN9tFxack5GgVf
Wa5ceFsEq1he9DXQxI6p1DXM087GU8dAgrvOnyttDASJ2EAk8BLYtBoSfrkKKFSrWAeLak0AQt5u
Tgx+W1Ast/795zd/qRi9IofC9UfmpnDp/nGW5otx+pHPcEgr9ILmkUYizUfj6yB+ysmonn5M+pwK
oXj3kX7x37rb0llo7IUs9/7RyqMfEVqfdg//jfgNM6PZIv8IDjCOlNejbuezhMY++yjX5vnHdDrM
kaLwKVVmMfBD/96KEZDs+hHq1qIKbKAmc6JHnFLoI4mGF6zdz7LJR1jC7e3yn3k68Qf0MfLHJ5IV
NVjfseqho1E6mH+cDU/P5vHHCELfR673EcjwkYSwNCZQ0vihBFs9jaKVjyA3H1mT/XG8mKcfFxP+
MyJ58WN/mPNfxNv7OAzwmwXojxNVbNM6j7ILfVnfFQ3ijx8xoKcR8fsfz+IPJ62v4j9YFeLW1st3
rw7fvnhZo7Bsf8i/ikQ0/3iY4v7+4y8QANOPrxExhSQ/fftSluPj8zPWDlIfTvvMKQXfizKRjbIi
a+Fj3OrFLktKqtT5UhzSI7eiX5zz7Zn0pO1K/mlVUZu06EZzGZnMf4XRaVm5aXRXKTskk7TKORr1
HgCKISsYPwme9S9gDtePA45p3Lf3OGNrgSp5DqDZb/XTdIofkVFRqOVvgpyOdmSi2LZXVaHvcmFG
Ka9Da31GjVR9LiomX9kFQrTTirJpRg5r2ooB1i+I4ckAN64RfhiVBAe5t6CDUC9WHCgZNlZiRgGE
RHglTq7QIvrtWZCwmwbCMXHQGRqozlrDTLbLxo2OMSJqVbJsukkiCLR6JVV47al3Nup6BthUXnHG
pFLr2lkxvDwDd7ZH5oWIV7q8dGqiR65ciNsXwbQ6MLhQQL1dAnkQMchjP52LA7nsYlV20k5d6yaa
aqJ74uQfaW8OYle4RsokZrPcT+7hrW52UV1VjjjKHnacRIHX5TYUsIHfDBtg3AucGSYrEaPW/nWB
SAZ6DRYlhZdfs2rmgygJLeRwG6cc/p65CTuEBeSRUdar9gvgmLQltWt4Q8Batm4wuyUMMguwT/ji
LA+IsIXl8EH553LKIcqptJh+WSr503AyHEO//eKdRr1quRfwOII5AhYUzz9mSPEjNxWEHGymBROl
nVfvmvSelkWuVa7gSjA0RZliWjP1bheh6rvdiG/ng5MkTw8kw5UxO3206ywqSrVQCJSU/9I6mDOg
NZOtyenMSybptuKtVG4zt56SE8/BJIvdCGrcnc5AA5uD4HifASq17rWoaIcZK14VkAJKKJQkMTii
2M3P1h0DnoeM/ohM5QKU97ihppPpACvLcq1Z0nBZ9V/YxHdm86NlM1caoXStbpcxt9ttGauyJcBf
PXEqMfueIGbf7gbj0cfCQiOZ5Jd8V/nj0dG74MZrVtLC3ACMrkmnceYqFlFN63gdq8RY0ALrHP75
JV9wc8bdHWNoHvPts+vlgQyk8+Tk9vbe/ey0R7WeJie0lu2TUTI5r2mXeVXbchO2F0UCmlpcq4x9
oJ1xUzs30sKymqPAhXudIb8dkjga6IAuc8SYiitW9IXzzwa347bwtpC6rdrjQbsqPhKpRtKSS8iU
N95WXt4sWoIEhbcHTkjbUY3DEDVHW48tO4vtRttzMZ0iZFQ3IxFiaJxMzB506UsF345o2S7zgiun
5/YqgmvdsuwayoBz/6UkNLC2Ki2+kYJNfrE8cCUpkycOsrmGnI85cj0nzDPdxOXRiGsQ81CSqvoG
gXnaqAsVGPeFR+1UNCUQuuWHMBdL51DvE5kbEXXxE04QFSxTaXHUcct8Zyv7mCrBZx0+z4ydnaWq
DAWVL9Kwg7UZl0MMmQx1fCHOzpJUZ0Wo0TrydSPwWBKbQRU7DW7HBIrUMIx+WMUSEtkhQtUwAkbe
OJmQb+lzkim5xMBvFK5LeM5bfEmJfVV8IQZh5hwv+y6GcBQtAJPxK3yP22laD9ReIFcsdCyor0Zu
bW0sTC6T4fwd+JYcuiTZPaHM7ftrZrv19UqtthlQZZsViX5Tc869EC1HOWRmHXvBGlFYfxPtQ9jd
tE8HLWEfUmHPOtUmj30f/KfWmNtZrGjmrZUvSnKyBhf0p9k8U9Az8YFEOkoPHrR2HWefh2W6IAvw
jkbfEi6ozO44BSbJxfDULI9o4ei/y990D4orwYhk72ivGpO4bnPxqBkPSbLoLWD7wxEUrg/nMnaH
42H5A0oTuPKHmzo33nrE1QoozkxkaeJbTzIk5hylYhBAMkcudhmSpQCaMrGSapgJNGo5BQEFDiHg
Xwt3gT4QSvxBmeuo5wmICq7w3ruDZ+dtfp3q7geVDnMtg0mh+Hkrdqkch42NSNlHbDCJ6HdMcujo
EuEHxM50SOLO20nq28tZHY+JvwCLiFbSYxd565eJpAbtrVsFi0KeOFnk16KESiZyLUO9GiGi14e/
F0k2JqDqZJCtTjckH6lOyzCEjj9gcqLfDAeF4p2QeJJD5klesOFsOvsZMTvX+BEqqijg1rvSUglv
1SuFoNmhYZSCPGOQlvPE9+KULDoU8KstbvT5wuFZO5jCkFptHo0Vdi5e7ZIVSIvXhlPjVWUHS8/K
FCcQ7Sj2tUVARA3Qwn6Vg7Py0XHpshTR4Mz3u1XX16ajQqoKADdegFc06WvU6I3qTcTHicrLTpIc
OWaK7PXbdqIUdpM5nay9rjiYleYoPsK6I0Vl05XoDwJOfdc0pqTacp/Vp06B1kjFedoTBINL5I9x
p4PgwqwXusJx16dTqZ8D8KhAJ8lVXGS6MD2Z2dk4baqLlRhtlmI8z6bXajtZtrmHPK+mr3YrGzP8
kgG+JRsJplbVTLe8ECwmYnK/vZ7JQnhZJwZYg7VIjZZ7vhMZ4S1aQQfelXxKv0nnyPOFITwbjZ6b
wEbGe1IeiyhnZvYHQadX+L0V5JZ6ZM/x0nKbzI9yywrVGpFbRD9WPd5x7CkstZfbAWCGw0I3AoSL
0TY13dCm2cfPjxrRLtxE2IuD7YoNuQWqI0eWv7NlwyG7KXOhee4FhCu+FiFADejaigKKEq74okUQ
5zjkrIy28CS7RCAj9V5tsze6KV3HpDpRo7v889oWXxbT6tB4EbiVRypvvc2NH76SkQvq/i21q/mE
r3A4deA92HNCFMcFalgXFes+a+MLiteFUy14EuweuwMYJ1cRfWWMQlc2XJ4OCv4pGU5enOW8GtRv
LzXxZRUFWO4s9vQ7MXjl1OjWq4athu3+VUSRdB6s62SzB3evI1frKGN7dGv7bmzQE52DxFbWg51a
31aHGTWgZOacG+ZR94PIjY4laoy4FTxjhxvbBxRh8DuSuyb6AdI7T2EaPJePl3wjlch47QzFvFlt
kJgrzDXhLh2zNrA65zPWRYst3UqrO8LSLD/BMKtGfeJRpT67JVLiisuaGlQ2C0eplFaOY486MsSc
sO8ZZwyzLgmzQJNb3dSQHvc4qSCqI5ow2A+CG0O+OPIxbctbmqwK0raPTya7JXllA+oKiMRLl8vC
KXnXqWDQDIYymOJajnBX72tZ3eJdB7l1214kAySm63XOj91U2zw8Go0IrM3AGSCUapyZIu0tZvwN
qsa3tEf5LVU8JE5E4ttxaz0PCBvRoJLy0f164BV24ppgyuaSZ6qxXiqr7YnL1c/EEDy3S+8eIdK8
nz8YZ4K8N8xMJUrcmrOMzzCEK2eq6YQTqjkRpHVWgXpR98SLpZ7I2qh+LknbfiK3Seo/NERG+Mg4
PRCRZUprfHBOCe0Kfq10u+5gFisPsLc4CCGM6fDGuz0EhnS58QOJDOpiBEpLiB7lGb/8URGqW1bi
oGjTaw1vOlgJv9axJAQvXz1pV3xpHOjQ/a7LPVY0AlN2AzrQqphtFH6Y+7dcihkkpATfBV/f0qBh
wbuDUXLa1Psf2Vw2MrCENGoGvB2R+gWNd9pfH7u9GtqLDcWysUej6jn9laPqcbIMJgNt7VyJQVtG
YW/4Psw+TEDJDIlo2xkJqWjzlPjGvmLkZohIWydM3NsUsgWreI7e//zSIy/tYuWXq2VjFmfnkUIu
rpITnp5PUtwKq40z2quDWMHkQWlPb4VtQ13UTFfm0YiZ7d9TTvG5gFUExpcT7i4mHLHrILE2YNkm
m8oMG8gDLk9989VXFbGAGfhfLQVU2f16sWCdEMCZnDiXetuOCRQ5XK4VA4auwdVdkrgRjc0YZJKk
2ueqA7aEC5LL5LrQ5FgBcpSMT/rsO95eyd5zSNLKYWgma2WDIhx0ds7p1g7C8PaTMTUSXo0NkYFK
du6Efe+EoySfdzk0z4G7dJUicoWDUoav9qKwVIvhJgCxVDrt+7u7x5WCuDSo7XT1KW6im/tGcWvA
IeftTaiIgHsVgxJ8jaLX8fReha5Ql5neyH1fEUa9jfu3KmatsV5bzDu2vWOjBm2Zu3Nll3W/l26w
uG4xPtT2zuQajXytjQK3U1oSE/fXGjol7EBXQzErlkzpSgWC7aywrbLURaPNt4POecEnJxJonm2R
rEEUjl/XGqpPrLVq9o5vDw1qKZDKcPLoqiJSL66WR3XK+QM26M7sHFvZvEDLzmbwv8s7EXQ2mJKh
fGZO8uxgqhPpSSdsAz0tq6fpZ9Ex08mGfKDIxfbyP47eP3t+1P13OLDOwOdGCcdJiXqDU+JFnrD9
O7FI+TzguyBkVc7xHqbRerMZzfCC8O5II4TOmlQojh8XVWlKEF8Gp4KUwcePxEZDxQHVfy63q3lr
nEyjiHvtILY/PKyrn9DxIWI1Ou1PstkYl3j4Hs3ROoRJjTce7XzI7+0QfxkG9JI4t3HkVFXLsQOC
upmu/cRvW/+1SGfXhxoaIArP9okNv98MWrSA21J7m+3N5dWR/LROW/TqRy7kuXIVdRvHIY/GLjTm
Ep0FT4OzFngQja8btIOIxgKR3cQPiFwz/1gnHbfyERJC7zaDb3a54WUxV6DcoQDVQhFfR+mc/dR/
MC7sB8FACCps7nFiFG38+PLZCyBLeLZHnxUWZw9obrNslB401DVnxWy31bHO/3gkL51eXh29/Il7
qXoK1jkIVpzkxMGvCWcHp9WT6x/VceggiOJiuXd27hBlAC4JE867W4k1sCq4gINTqIvesRUKpyGD
sfPsNW4YnvOVUtPKm49dpKQmWb/RarXsfbGHos9IrOdVio8RqZ8OBUInbBxGLBepYsU8bhPh2BE+
QwobVGkl/X5UU9NDs1I76/v0J6ki6F8hggI2hMDeOIz7jUx+LJf1t7b6WGsBsbGvA5Irz4V6TRaj
kfks1/q0r4I//QnlvjiAGk9han68lHgcseMJJIORxZaVKJMJdw3ybJxGV5jMF1ctk1k6OovR6Rdn
xZsrl4egbzzLK2+WK177k+dpAFIWDMzzRDzeWOwD/C869TMBQ4ng8VaMYwO/dFTUZdBSBZKeCkCZ
z0ZORQdcF9Nl+3jAIwM8smLyKME0DD+K1xnhFkuY00V+JoWk/aVPNKlIhdZlfLC4+xxD+cLuPB6Q
vw9ja5BuVt/be0Qe9RSTBp7esgttyfiY6LfZx9SKxXE9dJwDR+gkfYgf83gJT7y9eEbvzeSB3mfD
uTsmISdPpRPZiNJH0e7qDei34pejdWijVd3p3Cv91+/kC7xx1pfRSraXs9Y0BqIYBa4T+UUI99kY
VxoSgwWKDrtkaJSErNM5weLGHEm9PDeENnxslo1KPg4slx+VF/dGx23PgcgAua4HQ/cbuMctAfhe
EDbK3Todf1E0iLkXlY3XZ1wibIOTW0l6TSPHj509NjhxplA6zeckfDw287Kep3b8gxMDNY/lxLT8
TXU6YzOOWV7sKeAg+8PR+13dk8VZgl0ozOGoeInsT8PYpe4oVp1x3qJFjst7xaNcDBQExhHKxWYb
+dy+js2Gflyi3XNziuQtDsv0NCgzV/IBSE9fXGLrk067zE8Ogn2Mwr74TgJPg8iAke0Mj1tnSR7R
CUfrY95gR1OThhHGK6Z0eMdQvXfvsaWkS0v7fOLHBe1K0W6SfFptcXvmu61gR8Pb5Y8lYk9bIu3k
EiSvJuYPditVaOKQpA2JAHUc8e6Mmp6l/Vx6ipLgwcNd4ers/Z5x1x7mwf/r210TGYi7jVvB9xlC
UcFRsggFdrLoE/CbkroxwY0nWz5cc7lp2m85ZH0hKdOwxPpAp8YDYkTGydU7DkYkH+mxK8GJ6Psj
BGBzzP1eJHPVWSDwLorLELoimzx8gOCdljeG4Af0biKdViq/hv2R/uJ4VgXLPNUxoLTkRxD2GaJz
hNaGvFPoz3c6G/p9717siR7s0cRHmGFmgGy0scwWN53yzuYC2JtUwinOUICzLuGgrYqHgpZgsmUq
yaWRKc5lhwqCRauuoYJSE89KVrgt8+VLZUUuWeY+k1ETKs1giVTKg8tZMjXMtirr+EiKfSZtzvmg
yjzYSQEmFhFZEp2VOBgDB/CWw0lfeLGr0kb+4oT3payYrOFTTiI34ZBSHLOBQ2MwRKOURqsWOHQ8
x2GA6BLyYHS9TkUitcJ2Bd6FYMRIBGcQp2/bDAAD6DqwERAmI7YP1eBxzkjY13pVXzIn6szsE7fP
169+enVkCAYcbsXZBUmaTcNU75qmduHF4FnVmbO/nth9V9Mh7/5f2yGM/IaIRai0DTSTLa8DNcTd
172s45OdK/tFcCemtd6lJeRP94K9Mg/r8MxLUc+4+6t8mG92lnPNYxcjW9lgkKfzd8xN8+6DsMIn
yFWrP8xZZxm7Z/4JPsrCflfQP3rnwP87D/51sBpub5cA9hAAszdjjz1e/qRmGRv24Gj8qtUsOCih
b5vQqi+cZbDjMuEGsUXKnVwSxLPLlpyHRxlkWLtSJ1n/Wr/8mLLrvfLs9ehUsO2rWyjoMZWjNcVh
gqHizb17fKDQprzvjl6M8+XoIzzNEF1m7UbXmYn1pD2kHpuD68xlin+nrYn/MV1Fs3G5cY1xcLfm
LRNAe8Y/Hnkv09tYGSDEiJ+QNDHsyVUbGxe3g0sOEXmm8WBot9H5Q6d05gT+1EC8g+EVgZ4d+Tid
R4oLTKf/WT5H8B534Utqws0UV6GjicSgbRhBrtTlsEztYDUhqekGVjR80ot6mnu6U0PF2LyGoGzc
qB03JonfxHB8mneT0XxtAyY+SXuSzSP8Omg0juNSS5LWlIfTdpbjafG7xSLlj0c/va7XA1v9Faf2
4pToeh3FlKMrPaDxicM50VOZM+JO8faWHpWEFt8Ows7fwuObR7vNZYhCjYPw//t//d9hw1Fcfxfl
F6cf2cG287cnx189aX319LsPOx/2nnCr7jTu79bPgxci32weOLR0LtV18YOlFeHaTJit2NwRMiOW
4kRLW/Pk9E0CrxlPQUXSs3gbsQiW3qLVrnxn36KaDxLsqnBMKoDzgEHT4UsoFpKMZfpiNmoHnq+J
Jth1UFSV+yqiKb/fDIwY3faEbVaZuxdDEm8NkDVqnGNvXE3e9yo2iMhAI1zG0R/zmKN1b239+dnR
S/eGpuZu5ldcgODAMtKwd4oRQvin2nAySWdH4GqBZtyEcM746CuVhpPeaIEYFjica5VJZgXgoNUW
2clRNMDs5nYttxuNki1ItyWBkHMdoB/emPdOjD+/jsHfAnsVOT19uVF3fZ9liAxbwADztKa1/tzm
NjFb7sxQLwKcelUVNp1kDHNWjGlcaInULJcPQ1wZJ725RHf1gqpy1GUJljZJExgziEzG7uu4ncW1
fXEJNpxvAO18mkwIUYGxF3SYNVW4QQx9Cz2jDlwBwBIhAD/EWv/H7lBEs5h7bX3BbyqqRdb7+Opi
ol52VajSmtVommjDLv6xLtDokUJnknq/JY+MS/ICZxAeAQRsPPRpmWyH1KzrHm/Lu/5LuaeVlcbE
bdwTTp/Ali2JBnJs5Bqx0aZSECoWRD9+/zb4KbmiDftiMUlbASID7oGNfNAMnnOE3WCfHxHK+r14
M7E9wf7u/l4rOCKu7ShFqPnXz75/+br7ny+fvS+HbvrQ+pB/5VaNPvRvHizdyExSmS+by7U7reYx
Yj9FNLKPhxzg6hUCXB3xTirCW0V2vMW7+OlHJ/6VOwQewUcdPf/d2/34Jr0MXtpoXvRUG8fKhrN6
w1ekHJHqtYb6OkSor39HgJRnHALsvYkIJo/Ps7Et9cMsTT8eafgxCdH8Jrulx8MiJhnmJY801PcJ
7hs7Hy63j+/5Aa/ErGY2nMo5H80LK1i+VDWeQgZRBE3ocJsRSIaTi2E+BEGQ9NdIRwXDAA4lfzLs
D4nAZCPqm1D1n+ks274c9okTUdJi4kk3gFJX6OQaBm3OKjQQSaUPUSY9BUnJCf14M1DzeqheE22C
fSQb8Fo72zkrzcQ0juDGNtyIY+9mpWiBuiSj4T/p4H/zw1+ew0eUDa/dMnSup6cZjNHOYjZVeT4w
BtCCh/niBBic3wv5dEQbxkiWi+FQLTC/JRH1I9VN8eDFgnLcQoo/+PzyGMaOt4jkuEovXL9J0Wnx
WxrV3E2GxQULz+O5HQDvHh5wWB2nca2ypqmtoIgRJWBWbOGI5l0RqcTzji15XRNqziqqxhew0igy
Y7J9NCdfSy4d06mmoFVXAeIjpKsXkgDurOXlXzCdLrlsYvZqXMz/bQZ7IOnebB3gFx0X4RxkacX2
F1ELiWmOicR8iAxh4ph0/sjGpWE0TQfFyhbgdFd8P65E+ZkDoxFAUccwZ4PrufEexKwB3VvMkHNz
42crxnU2t5EONV5he0uSdjJNy/a2EvxK1M8HUJ4XaWyMAxMnXyxZ1rMTM+f6UaNaFqSHnmOzJgxE
Ah1GsmLTwxBMAo3o7mf0k1IdYiwmp8fxxu6KjusPR+9CYf6IqcUrIpA5sdtM6Cy8KiJvxbfbExtf
KNeumM2Kg51Aw2gZN0jDkB0EUbRhxD1rf+e9LiasxbRlsUNb73NZNmM1PhMKLmu9F5djy8BHhIM0
AEQdBs+xh+umhSLmfsm0/lRbYZd+I8X8MfCiqGjMXBhaF+0cw4Jep9g2YFw62avv75azjuqYTosh
hXF7VWpobXFdJJNSaMhBKGuc5Od58CG8gcW2HW/jePn0A5Hcw1TUSyaFQYEaboaDcPMk6YMw0qHm
AVSsk7ZrNS5z5aSpeYPh0TnmP42njaU5ppF9qxWuTJKt8FJOtA5kt4HErk/QuDEr1VA/Oehws4kn
nAihuSMQ7jr3ugk78Swe1ILjM2BqGJaQdD02fiJo07SfS1YMdjkfis8LHP1bd4FrQc2ty2nvLDN5
zkzPNmedoNMRJMkEiUbqYLwh4bBpqwxDZaNcIcRVyzrN1AeyWQUrq9jNISa7Rv8sKWkGLE0Ed8OR
YDaCl8DJicP6vQGXceVOJPGK3W82H5UDIhL0jcOhOXHOY9fvUGI8N03WkKYXVLxZCRve1JwcTQ0s
7/hbUledUM52NhuXn/5ne93NJeS+20YpLFLaMRu7L1/hXMGKdNzPXjNBms3TmXvUuPTeMS32NhKU
V8UeqQxmZ4dENertXvCoQuOHA+e4trH6S0hSG2eHxtaRGjxfO8ij/3z38pCG2BFUtW0eH1fOms5x
XVCdSozBTSLHBNvB2RC5dBC31vggrhlzt+oC0Gnvu14Zw4GzamX3WGqGeCs7cSdCUo9YmMUsPbRV
2fdTpEGQM1QzLAcEKuU3ypEF03yrQAA/HkNhjGAXTvCbYVp6qUxEbP34qEX5zEeJx51lHCEOA5ID
wRbFl9A9EcIJ8icXTocsHmhhzlpdRjOCNpUphxUTIjPJiBbbYTeKYTfshDrylpiChk17Rv9/Yzpt
EOlpxMv1pIcOPZtzjIUFzpCeIxsdy/V8EYNmp5w2+UZYsYZzbURn5S71ovdCzdu6My0490WmBbkQ
ImL5fjFRCsAiHC4kJQMTbsdcYkcQbEkUMAH2Ro5bhrYgvRQO/Lyg6OjOudMr8ejU25amnKqm+GJ1
j5Pny4mr4OYQQzq7IRPtdvBqPM1yVoyEULEm8OAb643vlwFH6tdKrEbhoCvSj6Clpq6TaxiWcw9c
TOecG6ImgIjFegluNCxpDXjnkowEJkOIgVyEmkdza8k7G4I6/ufXlpxdWqBwG0pH5j4DZ88/Saot
xifnkG4g7ol9tUO9/5DAAJ6cBKvCzrxQDpiWNWi1zPKgmCW7vVfggbdFfPhC1RIfOyHJ2P7lYJUS
w6VMzuSL+MeIkylo3suJbVzeNIL/o4God+mo04C9H3INcUg2KcWv1CGn0ViR2r2a5V0AQFuHh8av
NCPB0lxme/yQsespqF6x1u3yNpFMlGbtxSvBzUWJ3JPVA2BTNJKhN23iWwMKTiHhbPCRrm7ROA9f
qrdX9G/b3yqdHtB2/5Xj4bgZhoWZA6txeZaysT3nVRYCyBtT9iKc55hi1IUY4cS7J+kZondzImE2
kRkiB6gagphUPsRa9bLZc9gitIOLYT/N8s6wf8zmXIVGnTMBBvliPE5mGjgNZ3TQ4LE0WATBWBqt
4K2e7G22iduSjEw9tE+jnzTmJmONWX6aPl9bDQdDpES95msCk2qwSF/T2jJciziq23yDuB2MotLN
oOtDghBCrpXhhQRUjSIfErjFgKbBAYh5JWCRJ9cEhnipACGwcP14xWawBJNsgDfY+BK7PcQHdaUH
nbiC2dVVSzz728HVY0ugIml1yAYvb7ly6zy9ziOMOC7bW0Fjig+8Ws7QxHiTVwf6ZAW0NcgsdXaO
vmg3yMqCsfhHcnlYPIEuOo8n2Yl5Oq7aJQKs4C8vOufHJUPD3AFP7oHHbSYw4+Y/NKm8ZX4Vo7c0
kQNY4q8UND/dksuSSVulHg9X6sZ+ZbZzlgFrLW/QVahyBX4LAy6ZiEP/qfHiXc7JNx0nj87hHMEi
pQFIClTUwJANi2gL4TYlgtHScst3AVnGUUy7wASQQ90us9rgDws95o1eHuCeQq/7zf79qNt3KdY/
iSpQA2VnlJDz+Y/Errz/LzOTiJ22MBKuYDCFKpMbEs/P3ESI7mIEW0bPi428LDTsmDRr2Q2bKpKL
nskFdYX9ETfkqtnZtPycmf1rOcxSSV99jmY5vgR9EB/Tp6FLiSGcXohI2qQfqqY2bsRoi68rqJaB
7yAVdjOf1yuY+ehviplXM7hMZpOSQvnnXCidWP2qSlRh1baqVoU58XDiPRoxQRxrZiAi0FPOkooB
C5RbJsTo+kVAa9WwiSLGrNObi2qc/+uFQ9xQGLw1oKgbPkC18dbt27K9rorb5xjWtSO2hayeBx88
sUbFoqyLCks4qJkQOkyiyj2Nw9viLpe0MPA7SMu9cOZk7uoxzGZcrQqz/y2baaIYOUdcsMsUfMK/
L23cjVk252t4mzDYhijj+4tiE9XHZty6NZyuDY3ypXWD2Ak0xaDyHmM6YSXdl4hREHWQ5XZKuHmG
q9NtI2JwDrGgn6WSfyAyVw7hGOaJoZotxO4lSHTrlUlc3JI4ci+3CP4M6YwK5lw6ErwXNZUmeWsW
iRPjIjoaR49O7RVHNtVUJl6gITYBdWX5LzF5+j5MRmr+uWCTpjnhUHYemL0suIWouaNMJNB3koOW
QciJqbb8UOgFVjLCMyOOrdIwCWQtP67KO7W5bbOwTnI8PTaOO1+3j2ukdZLQC5GeV1blZXF08Tl8
kD6fK8abiIapODXSQnp7piDkplxQca2NZyUJomQuMsJjHd5ja158kvYS7MTS/KgPOzkGg43SLpqr
g/LZusFJJ8Tbk0RxeaknXR0BY9GZrw1RN9LjBJWIMWDcPOD/FrBmF0oMioduDkdvLUohbofzToga
EhtFWRQUc0VWOS6ZV7G5VVVQMRJKMpcgiM7g0yIsmxFO9ajlb512JAbQXwX7Eg0MD1YHEB+7FIyP
POgbTF8qQZAcJAI21kOP5T5Iad3RVRcl+PbjTq+J9/1r4oIsbxLNRHqhNYFIDQ0mB3DRmP5FCDgT
2B7ok/P7mhsAt1E3Ug4LmX7cwnIJRbFKoZVRVgxrFJpYIHZvuoFAiBgSZjgfRdMkn1jH2C7pHCVI
k0alt5/4CloPaVFvuF/VvhWQS7Q3FawlRo8fj8TMtY3kXTfzZRDdXC9jRm1l/+art2B9i1ZT4AzK
vrOBWnL3s75pSkQPUc46n/lZPpYGb6kLFY9Ur1IiOQWdYysQZETi7brD54FylQDlWq3NPTT/OLgh
wS/aMxDpGohYosqhL7sayaxLRFGoXCNuGSLD1izlEd52vzQIIXbW0nAVMXSKPdByOot1ezgYkTsh
Y26daBAx3poTzrleoLMhLrXu3D0UXazrA4KfCisKQFbAuw3pe9tead2dtLiF8r+482IulkOKFVcW
TkncV9SE5sF+gqlF2zvWKmd29VAsn4HmgpkEoH/717//+f/o8N0BuW1Nr3+zPnA3+ujBA/5L/0p/
9+/vPaTfX+/ev7//YO8Rv//6668f/Vuw+3sAYAHGOwj+d11/CP8kO1xxnmmOa7UdvHB8w9SvC7k2
pqNkONlmY2t5K7odRLu+nrOaAQJxyn648NmEzDLLTkbpuG3yqeXNoMioFcyRiq6pF0WJXJUNZ+yS
tyWcj7wGS68slwrD0MvDrhiyjkgmsMydnCIhCDEjyaip4YryuScO4eVfsjHxWPwKiXtaW4cpUUq9
apb0zH2N8dgPoFLdmWfnREh33r16A6vfawlxCr0b3m9zIuCf37+WMMDpnD3m3hFIg/eHh8EAOoJX
L3jiLGBvRRwfPFD/j37cksJIbqvAUN8OHrAcbTAnoBqtrWeL+Vk2Q2LRdH6apud7wZ+C56OEGgqi
Z5P5GXG/Q+LLXhPXPclJHiQ5ko3lVdKAngKX9uYZRgfmd5abX7TQc9xwm+eZLZ+fLebDkX26tlW4
UfOgRiW2E1kS83jO8C/6Sq+GmW1RWAb7iEUoepv0trbev3zx7PkR5JAOrQ9MsfvH4RaBv3v48vn7
l0dl4/no6TCOOk//dBw9bV9tM6bzsn2U/yZTWr1r/OniL//u9ZDOTb5LvrluzigSH8Sdv/3pQ/4h
bBzfI06C1rf76kVtj7M8/9BCbx9a84uduLO7/W2yPdg+vvmmCSnx+5fP3r98X1vzBL4osw/5vbjz
bPt/Jdv/pKqtLtXc2+eqarPKA+oyJlbiRVaCMMNyVoIHswZQUoNcJqNznVilBfy7sJEruzjfizY8
OcQxHb2Ab9ZMrinBrV3E7LhfiddoBL6Lws5c+pmP+yfdi/tYCTsg3FEagoGQiyEKmVxbsnpuMlhc
FbbrjIDnhXm2WhO9PlSU6f7l5X+iDXrx7OejH7vvnh0euhoFRBTNW+nkYjjLVE8cr5xUURL3Gq6A
pCHvYSoO3TfCbV0fEJxAy0AeNXCqjY8K5NYYu6XVwSRU+bwGCxi2INYHEnzbuLrRMskmUvBLkWIH
sQG9xnklyl1YdxN7LBU1GLFbXbbC3aoqXGQvbF5VE14QbHI/z7ghbi37A8oW/CAEHU9RHgbqA85P
Fv7xP7f/ON7+Yz/444/tP/7U/uOhGBzQOSBs93Zoe4Kfk3iM2XRV810/I1pVaSD6tcEkqhgDkYgR
3KC99nd7u8vg7V/wDdn/IIC6GdS2qZt2a2+wzOPwt1Gi143nh2evXtOLwowKYu7aoanbhN2nDDHC
R4UVooWX97FPp6x1NiimG4512E/ZB1BOiRb0Semsy2+HcyISBWytO+SViujhMWEOpLmbKxHiSHpr
BjdXarZwSk00YshzNvmQ7UQGSa0fOwkwOQRvh+YhSmdOetEZS16EsSp+WRPWNDd2rO71ynPf46p4
yEruSstsmT+hGZlI8tQFHD2KEfOkj4+rC3rDIOo0xHFzKRyGeam8GL1/HNguPdNhbpckc4LgB2+w
rAd48/Yo+OHtz29eeHUAIVSB0Q6AZeXtrRKFlP0UAtoEK/xhSPU68urY0fNoIwGXMgutHgnD0wWE
/XhF83xMwOsGFKUdROba6/n8ihaWjxqoXqQd9m1m9QzRZE2cjWgLrNPf1F74XhA5xxg11EV1JN6p
ObJisbtbTM4n2eVkvVbC74MWQDlYjFWs/uRioXyEruw5dXMs3G7cixUPLu5rfzPtnhrq7FXzn8hK
1vVrFxMf77iYs+R8vm418b0r1zF8bbQzR0rFIes6WGd8sMfKN+bmiB23axyumwT3emzN/8EIDvvu
RFDgThPJ03Q2cyZCO7XXafBbk/MVSINdBfvHG0uSqEDXBAeX6ym7jaVsuGIS0mPtpuJPa4aPtb4U
yjZL+gkPPCSBAb989qjXuTyu9RCqhcKlmX9weXDJMNBpJs4km8Fl7Twfk9B2ehcbftYgNm7sEBtU
n9ppwHTG7Zhe0+pKx0tXh+dHgS/NiM/OSzk4a4FY8TZDxvq+5dVM0mUcmJo6mlru6pydiPgc5Vnq
cP4k3u2ccFD6eV1w/Ekf15SvdYjmlVDcQszvV4R8HTHKDkLJf90HZwJWqzj6Y8sKWF6q8cf/xUep
W586V2jdOBNa4v73mkTYCWAvUmZLXnRt2HgUcr7qj8jiuJ9SsxAjidDY1zIIfSvt8c/WLy/fIwei
aevuGU7XclT2btsbYx9pykV0RpCq8+4CWZ31tHjx7OhZ98Wr93Fp7GyVJwD0CyJVdH9BvG2awhVg
/6uv9gn5fhp+H/Ar6Mrp8zybJyP/uz9lzUtZupcvsOXD5OAgeO7wbO7q6okMZ5abvNNwWLvGcaeB
b4acsSU3K4W3Gz6/wZT6oIH69q1NfM2WRtilxU4fMFu1ogIbJFH5sBADsaWK2b1ukfDAGViqbGpc
nvah2WmRysdGL2RwfLo4sVIr/R4Ne4YXdQTMHCGbFuKCyIcQ+66I+kPeGXbPoZgGvjfnWGfHKYS6
UdmzyaIkjnghGXZj5PYu2BSucaLUkp3QmEHwjZ5eH+VzZY/1my4dziJ4vufALtyyzIiVzJXt0FPe
tGavLTx0sePwJ5XPV06GV8M6iOYSDYd4EXVmcNDiZlowumy1QbvdOUvjZVOxFY5ODfMNr7p4pQdL
A3FpxqmUcrHO1sDnUo0p0qbT+T1vABam5eHEWkRPssayqSftsBiYHOhoi86cYn80vY6FvbhpJKzz
G/6TqDEssSNtgz83PJOVBlpkUPAIJajh6tKupsuMeF15wXQBgYwZ04udMdO7KSsmOsblT1IDKtLR
iWK3jWQzwasoLm0/2ATlDhMyyufaKJ9ervkDJ03gVuxHHusIGE7M2rGfwENMi70h8KuivONBDt95
vKaze7qYu/nk6A1Lg+fudu9lo5FGW0Y6LIkb0QXSuM85bSO2F6LDKRFDIV6nTDe357CkaZXZPwVF
uxaoVR4rL1gSWz644l2ddRrVJnCBGnr+8k4LkOCQ+PgmU3oszz6fKXt7O7gBlOwO7MgjW1zQ8zEh
MDFvbLxhqIvmlmmo4Zpulbc//NCgo99n7QaaD8SjGtyBvEdYmTIBCdRM5MZ2yM9yj1kZv04eK+zJ
swDIiuK4VmijeWmdLVVQcRt0ks1w8hihe8E5mUKzNM9GdII0Kjfeerv+8v37t+/LtZBCSOpwf52G
uYcOBaCuncWKK25tntFcTaH4d0fHjXt0NkpCv/qF06wwgjB3z5tGGn/MKbrwIqwem++LO5kgQqJT
EwgwdjbzTK63WeNJfLBsXVQJjzvbe7vt48phuM1Dm8HYLIEKlYd8MzN0aoic6AT5HfNqnPWZAFKj
LEQ13v6F8U8/Z+eWOjPMDxvLCtLdRFp4MJwM87NUabQ3hmDbe17modoPyE1UTkMkzkh+mxWbqTAp
b9cuWWCtEEqrPqtf9NijwqNhvyk6Ip2JUkdL0CuZj3wUN3oy3tWMfVcushd4zpMOeWBSIkR6IBkV
NQVl4ssXtrZMxJevfFHzypA8ufKzboqd9jfHVafVYsBB8AUJYp32AygrQx8YxlbbgCKfp9PNQYHS
VXbsokJ36vu+dDuumdXe7vGqjrV0m+d132nbFJF8xe2goPf0JRc7Hb2AKa4KeKM14D8AbG3pnUEc
l5iOQ2ZVZul/LcAcB8oVcl19qZShsvufexew9QTgH0gnLAVUeO2ESGM9tOla1Vz7Hz4RoMlG6Xg6
v3YpSepRkn9UqAekLs0btZj04eFaPbtwOXyDuS2gD2VCk5YITVomNG2BSursbuGPJxDq4lrq/vOb
F2/fvOT2F53GnKtQOwskNZzwudlnRQDewGl9yiQl0J/yXg8Dei2/eNMtVhAAiQaFDM1Ka44J1x6u
xLUbsyrE1/dmw5MU8aBqFvmw8EDQq/g6ofwE3JHeAres2qpyktqE7zcNmwmOWVzcPZzoEaiFGhI2
6sQep1re0nJopVe3IoSHueLy+csWX8KRBDe2vLIohVrDSyjHlPUkd5PB1ZORgiya1GXQ3ZeSqZXf
KWlfTe7UuBm0142/UXFOuXI9UyQTnWSqW5apF0L/swHoAa5wO+2HRG5+E8cNM4VethgZX84E5uTU
Zg2+GV2zZs1oBjOkQgV6iRzdoo07SWcVQQJdyCecoPmS6h3czBCdRhgs8HaPkfFlNj9JE5aykEib
+QS/ZX4fuVgmJQ0xPmXfJFOH5tKlN+kMyrPSeOz7QCVah9vUy2EqEhvJalL0gag96qKkdxat6/Go
rDagLpC7zi1QVX9QIaDNVXGJpEOXkGTGHoC667hdgc2OvfzNRE72DY7AjqYAwig77eINgqR7sjxG
xyY5eoFhLHMifkmlOW+ydQxYM+aILXfc4ZRsEfBdzRHEkJeeqwzra8c+6PZOoTY11EwjPqAe2+Z2
tvcf4vQR7dAo4ax8KM8yJl5EdinxVOZxi+Fw5Qg4il/qii3KWNCuuKQVsmVY4Uec2XqFyoeJCZIu
Ot/YV1Or1QEVUzXLaw5F/AEiLScpZRNfMIXdLhv/d7ucRbobqpr6OicI9aEgv5wR7YlE202Q/5el
5f9c+09z9v9WJqDr7T/vP3qw98i3/9zbffjw4b/sP/+77D99U0q2TviZGOitl7D0ZHopzoeFT4/U
4FTj24a6Q25qi+VBoRqzdp5BdjnhqLxGDSb2l8arcM4m5vDll3ACHLS3ODZsM2I5MkSegpToPlxi
zsGuREoym+pSxQmgzIMq88HzwGuuH0NBvMiD93zLuXPIV5zG9JLTV0IxBr2dZsfQLJfFZR8uJVs8
eQ+WND2aJkOCjnsOzeDJV0HEbQ35gkHevHohBnRcmIHnSXetLayEkXpySb2wQCJNo3UQUOE+BFy6
CX5tFuoSoWP6WSt4NQ/EDlVgYFykmDP51WamJbPSjSw/2dRz6y8vX76jo/P+7tbhj2//GkiCMIen
1EXhNZ6mM4OqkTjRMAolo0u4m1n/Zr13heVi5BuMZTkHUlMOzLtkQ2wDpYqYjLW7FKFVWpE0SGjV
lVxNozQ53C5NvUiTxlNKRV4E3F9WxSdGCgSri6ZwCKKzl3A7gznDQbiYD7a/QSyYPBiU3PRw68us
AQ9ycObx75He9zWDXyD58+/Nhtb33MPM98I/zFjfGctUknMi40bXd8R73E05j51trHX7WK8G2M40
mWfjYa8rrIOAljapgT2hfxfVryP+r3bBwNL6yErb9sJYOTfk5fEYbbc0Vvg1y/i1TwRdkz5pl3WH
fR+BkL8qitJCG1HRaTi5q6mBkGMLaEvGqU86Eh9yr69m8NVX55efMk07Hne+FcG0flxVqTNtyeAi
GkwNmD5Lwm1D9/Mgco6PWDCq6mlO9PkgiosgCX8FedOKyE8jZKHtHTwgF+ow3qw/gZog43SM1R4E
NkwChsNhZZzGabvcLJ07HfsCtjL6k6V6d2Ox5SBT3TrrQc/AprCGrlgTcoiFDeL7Ydgdb8zHHa58
XNhXOl8dYDtRHD4ttN9KZYA/NgWQG4yKu166y1hoCiozlVaKJXAmZl8WRtK/hXJj1Txs9/7oWT/M
uSMRIXPm2GJUVnDOiY9qzJXsKnFD/irJcICCxx3+fMx4O2dn2zlSqmgos7aY+17pFWjblXqdPkWZ
VO5y6YQF/ARwrkGNlWjBHS99YBore6pjDbcl+lmfTe1LxuKdm3AGF8pzAgIcJPudczgXQNHx1VfR
TTgd9u1b/D5eYh/iWf0oC0vAmyWu0MxFMLo67rTBvhwbZ3PiTyPhZpvCn1VM+om4PFcG7iSdXyLg
DWLmWLLYBCgNQ67ct6VInr8HU7VuNuBQqqKQKbYPi+7OCo7yOa0233LjS3js3bd74bhlT/GxXyJf
cG0acWwZnluJyFT1otmIw2gwPMqFC5Lm3YNTjVpndxMSPriD2VbQkK4b4smM8AB6LCB2pTiyzTPm
H4md9M7UGWFLDxPFhOsVvidJnvIu41kQCimIBNtmjG7qtd6zlupsDJQDDc3qMSC8Am74WhMD4NzY
iBOAqhTfMVO8Yb0v4pU6uKAiUgiMx7CNdzoV41vijlKHsud5xUDYEBGz4Yqa4s/mNhUvq7bOlcD+
qq7icCuukUXRjii0i9l3Ztio+vG4FFyPpb1SU+U6XoO9FU1xRHcMC7ignoJ3BruJYmyBPulyowp2
/h3za+1CPxgTtFsWw7RVtxi27aJlU6wMj6Y1eVvG9XuAaqy88ygwEzvl7jBSwZxDN99lH60HzSrs
/jQMpmk6zAZfCBUKC8w+mZCk4sX1KYrHBY+uIQuLS/1qAFGfYjocTmVlpg4ZdsrdQquqMJ3eRpum
vwFtMgO+jTJNP5kyTcvrOv1MlGn6O1Gm6WenTBbovzNdmv4GdGm6OV2q7pG7wsuhUbfsn98Pd61E
QTC1s1QDXfbfqLV3ObHEpVwUjyXBApfw65mxLV9oSTRUSnLq3EdOUg6JfGWuq1nUSOyE/HtrXbKT
YkuAxEZoXgfC2YPwOAng/5ecAiieKSV1uNKJwy6uFS0U87GgrBEQeQm9YSzis+EtKzW/Zj3tWpLU
wXLFlTFOZdnjykUWdp1qG3sAfsLOmF94r/FUIrorfF+sr2B6acSSZY1rymfR4hjjEQ2xVViSCOgR
jLN31hFoH1vn796ZG7ypiJ/Pa49LxhqetV31eXyuHitF6aBxM182guiGOm3wasF4RuNMhyv70MWq
6aHUcju4x00roUTjes+wre+VVuGLIW0ruzX0ZIOOg0uSBrX8ZtOrHK1rAGjK3gV8pVOkpvV3Xquf
AXQVQnxrp3cDm+P4VpADcX/T57imx5tz9dZtdBuclY0bjtjaq9ohGwpzW/7cxD/AWOHVzewtXwBR
qZ1/T0eja/6phmnoprDt1UaiypIVJuGwGqzr46/25glORWhWjce7auxd22HdxLTJ889FaGDPJ2pz
+iHmFYVSw70dCMPwmep/+SJPL87odDTKFC7dDNRaUe+T2GixFbxMemcw0+lnsNTBHRr+JrNTNveG
cV7j6bIldiNZdp4Hmjy9t5jNYAktHg95hps3zqfAgUo1OKHmcZCYOUVSt97cCQAJLT3G51sxVpaK
jpV+BuaE83gQmqILPB9Bu4ELW2B+MoJ50nUgzbRsfhwq538Kl8caMHWUdyfZJa5H+QcHYdYECtZn
H6UqamibusERA9FCmWOQt5+miNbJlxrx8soBlDdTOWyJKXMcVKxCvfBTKdRaopG1pqXOEhhryrKE
VnO01epxb999RZ5L1uGZ4YlC6MyON6x6LfPQJWUkCiqvVJ9TK2G5T5CmGIoQWgeBBuF7fkX0czjX
0HuctUU8BmpIQmNt9rair5AvR05Z9+ykB/NmaDhrxB+lH8fLeobHyVjXXtk18ZaM7BzC1EsFnQWj
jNaUpHG+sa0fPbalYRfLdyGj28n2r1whaVdOLm91XvArpjm+YQE68tYs4J7pkRhKLFO4RvooFmbG
3OpQffzwFK9fBK/ohqshIzdJ2nRXJ45FRP2SVP2yvfFMBpkbOMRZmC6+OWSF0cv3/aqZHTdYK/fc
impmJpuhmsUp5FCN0K0GmmZFWCkXJlsjysu9unBLNWNj5DkO7tHggsgQfgSXpvOJmhksiJ0Ikotk
OIIJ9GNGLs2vOE+u40/dH3dip6wlBN+OHQSGqQq7HAHlc+2rpH5X+TTPoXc8HMvRBZGABUYnMEiJ
N9tT3EjYNnJ6qFtMDqkVu4sYCv/6jwOW+xdxTdtIvGqHoplbUdhF30FY4CxcXX0ArNqX0pOG+U3y
H0DMGUUj+xqIO+TgAyWM1jRRqPOc5etNqYjB5H52OZHA+o8l0QTfYSa9NFBNFRDFpGzkUL/Zgtij
yTz+NZR/jXzlwN+wUWvXoOC1brm8XoXVJcGo7sBwRDyc4fZc905lPnuxn1acvVhm/WrVk3Vc3trl
OvUyz30i0MtC5+8CcrMnuaplzwCN2typt+49d84r+HlPoK0snGHmmbsx5ahLBvGynijUKrirFFUI
9AqKiqNKOTQuv5jdQoJXzdauZw0fepSc+xQZl97ZoJjohiFhOBbMSpSfjhyUhz0PE2d3Rh0zVWsX
UANZhGKGEDecl+BoNBnHHtCMjOR0c1yHQmh2c9yx0KTF83FoMRe5He25AjsPW8jlxjCtwFMDNdis
k1dsVVHoIdEJuz3eov8unZrllZmdsz71SkHoNV9ZE4dmrNUl1lHTioaujp56OkcPHEFkE6OxicRw
rmzUitn/KvLLojheCq94HP9OhHiN8tSnlpUB/l508/nKBQo3QUOXtDpr/f8k4uqs0R3IqzPZz0Jg
qb3yPvYE/P+htNQB3p2p6d1A+HvR05qFuDtBLcU9ca9EK9r5OnfW23eue4l0y/wKZabV8Tugh+LP
HGu9BIlhTiCYmzBnSDMpou6E45tDZQqL6w2RPoQLh2jKoTdkrzci93OXMnxm48i7As/CZxAWvre9
s5S2gdpR+teCaN/Ypk/6WVm/3oTP5MF0NiTBqTBhJNH0mklHoZdHUmRuMQ8i8XG3Tu3ixt7UxIF5
XFaCr1bua0IumE7YbL5JrzfvmgA/mrPr09XAGCp8OGWsEIV5sPRj1+QO5vj0XpxtuXPvuXHHYJih
Ii/Az8Iunb+0Xsd8dPKS+VvD9HnvINgrp4lFn4UhrJakBUw6cj3BgXoTDTKF+wkJVRWXIoxUTia+
qO8IeVijvu5LMYy+rNbuV6iBUkqPDxXnJqzcyjNdllUFsXGCBIapa+ocV3v2Fep6vNWkuC/alTJd
qHW6tqaDZgYdOqeOPprI5KmhlwW21VDGvqMNVqZx7Wjckl17YWcHc1qrn3R6Sjbspyjnty4qKZne
2o7KqoWaawtfgK7trp7XwzhDc1rcOoCVi1wegBT0BzAd6WSn9eoyHop367xuKMDr28cB9+v6QeDk
PUaytv7KkUg2ipVDqcooK8ejSAa7cESY/GwLU2UvVw6hUtQfBDiT49uGc9vilMjQJmOpLJA7kE9c
obobCkkNWnjhER3XMNA4OsAY3PTL4Xz5NLr9PECx8mEwqxB/Ori5z362vuxnZlj0AL19FhIzyhub
7+pRnUhwax3jpbiWA9n639P/X91EfrMMUOv9/x8+ePToYdn///7Xe//y///v8v9XR0pi7dNTiY2/
9Ve45Ob6Bd7mNjQMM3QFGd2xUpYw3tRIJrlAOfClddLk+sFFNlqM0+ZWkp/nJnftRO6a8HRuC8+T
Id5TW1SiqSlgE5KxRMqe52Jr07SZniS8ya93ZS+yIhWZiLxkR9fJeLRV9mJ/+9NL8SOnw6GUOwZp
ZorvYJB1/xFvbGjoQbCjABpO8mE/rQWG6eWntz+/4YRIWifc2BdKcgLXgJn4UVprO8itP7980z38
+XuZjx9HPNx6foTUMfZrq/TZAuPlD89+fn10CFFM5EVxeG0HnTDLewm7PYSn2aifcgDVk2QgYZJJ
Wp+wxU14ks5Gw0kiRqIX6YSWjO896ARA0B/+PR0SpnK1s4y/l87fcDLgOPaz5J//VHfbFIm7aOG6
yWUy60vf+bCHH0PJImGySTjhlPlh0R9mPOp0MqvpajCjYZ3RaY8yi8mQzYnwu5/2kr52nuAOfGR8
V8T5FzBJx+PrVRDRqX3y2LdKIEnnl9ns3JmJHSINa7n16qcX33ef//jsPa9eFM6zaVfyLLB8l00X
o2TmvMH3dHJKOHBmHoeT/jDhWYwyGNp1Z+rgEZ5kV91sMKhbK6nK2b/djuRFLMN6+cvLN4JUBova
QZheaGiZAoDd01F2kjpf97/dx1eA2X27f78AtX27h7eVwSliFqUefO2ho/3w6P4ef2C/W3338Ntv
wuXWyze/dN88++mlsyucWOq8lVocnhkViXC8e/3yP7pHb//y8o2OxyuOlW5pug0pfwQQPXv3ijNc
VStQeWxUvw5Vef3q8GhNNbHi8Ab2/tmLZ+/frx6aGHp4VQ7fvnGrLLe2tnqjJM+Dl5OLX5JZhOBd
VrP0nlhDJHcFD/oFkdPuBR3agFwRL2Bxks+H8wWOKeiKYbAB4qa0dwx7zEQ0e6DfomxSR2E0SAcG
cYFUKp1FiK0FJ11ISKUcU/ylZQt3CecIJ6PQDCrkqGMR14ztlLovuF6Ew6J1mAxSeTaBRDjy/pYW
aiHOhTsagUezMkwTOgJjirKTf/gj5a7Mp2YgbR9oH26QME4YS0fqiHZml6hUL+unfkzA7gCf8vn1
KDWlL4f9+dnB3v5uESiDZM/hbF2EleJAaQbFiWIa6M1no7u04Bw7pokxDEa6HDfkKxg0lVy+wx1V
oXfck9MdSzOQesemRTkZJcGaqx1CFrzCwFjzsAE3FRlh1As0bEtS8jExmdA3Ax8v7ge0s4K/pNdY
hCAJ3iNF/TMOxR4cYX9ANYYBp/2Ce0LuneFcrHJpIw2deBQ0OD9TX2mcnGjI2n5zEkCRkOsJB3NP
1GbFyLiaYIhKcev014UzHnVNoV7ucpUBnVECzajq+v4sPxdAXZ6lNNuZnbKCk6MWEfxO6QidBDir
NOnnZWLLLHLZ+NFTTeZ4EItlttU+C05PsnkqxkiKyjM+guNW8EaOwWA+yxaIIWpiCuVI0Ra5Q8mT
60JZbdlDsfoUSCSXTsKWjXMYipcMzftgFeatXDati+wHXjpFm4eKhuQFaxyErVbrhj53th+0TUDx
dBLRGzYk/EYDy5q4u26MIypTQQ+FJgzGeCkZY3PAIIicNCLBE/7sOCPwkAkhLx6E1nW2imsY/qo+
I76XdXut21W4z8HVROJsQcNfD+et4F2Sqynt/f1tZLtActHZ6hugsKGNNOxhwywQrUk2O6V52iwi
T7g7kmmqcKiLYzLjvKCCTWpEN59P8/bODhLY+N3s3N/xk5g1JQ1tfnAT6j5AkIv0etnkY48AcLD3
0At+Yrt6Lz8q+p4y1GUfVa6RAm8Rohvk3OMMgi0TMXIZP/Z2NM0aTtK0iS02mHDBXZxCQIsHu3tO
hJdZj21qE6wnAx2GfNW1DiuIJbhME5pilR09XQmTBiHPYJYOiJ70SwTbDp4njuzn2C3BDXYUcgvS
8JbxfxMiNYPD5CJVyZh4nOSURDlf92XWjWcoCdAciV4XTafSsPxTBbgNF7iNiwcNDY17cZ9zgShL
JUdi6SxqBojNr/tYzq11J6xLcupOJHv1p8/KOFqmuoNWjtmJdKzoFBIPpdjgHFPr46PoTWLqUXSV
2U12uKIFKjgYXgk9d47ewkGMCiy9lBmhxN6NYjdDWDrDkYlUFxq1kDOFFUemoqKWJc6Wmjhh5hcX
kVAXsxImQjogHge7ydL5ypqVWaq+rCbaCbdThLjifWbSZ2gKDmOoWyTtnfXUcZN2uqKaOP1o4hQ1
8uEPkpLjgI3abcP8UtrdtasttP/w7c/vn7/sHv3nu5eHXHheeCSHJpmGFyWrn4uZiDleHXORSOI+
Ssx9MRdx3Wt9R2EYkPRLMSvKCOeFzONjSpQZhd8TcE3fCe3hUirdU/tLm6eKi0JY74JWzJ27Cn52
AS0FVKRWedvzzJYaagPjiO2l2ay+gXgF2iCtwA6F/tqcWt6c3fFK+boJSeCIIiD/bOTOBrkCm17y
CwU/ffDCZpjj7/LysoV2kTJ7p2xQUplUyHPhXYDs7MyDc6ti2bGi0RVT1RAYNzzoNkZoknrBARx/
OT6UYDkvOBWpA4noaYqhp0iz7WgyGDQWRCnxu7zgqttAdOfKNzf0v0KQNtAYt9rRLPxbevGhf/P1
8g8II3khFGkz0PFQA+7GSjBJIHgC0sWmDBMq8KX8g6dO7AUVuJFBdtmKNr2AuoWfr9MEYfEgKNvp
8DuhmKMEmdlc/3aQBVPwcjiZiAaOw1uXQpp07HdYN6LEihXVhQhOSqs0IhKfzk6yq/7nRt+i5Q0R
+LWtsBaDK+1WZ1yZ1K/DZNUbfW4AGXUUZsEK5A1gBG3VbVu8rt0qjPxJ/ToAcXK5wtexJs5quUQB
Nmhm2GYSZqGcj8PsBNu8Mk0kEzlNc8LIA9H75Mkg7XJQ0GJ/0XuXK3FPc/foK2Loo8FmYBkIfMWr
21akR6tAvKMyKP/57KfXDvUYJ9MpWI5sUMO6VFcF/W2tPLLyxXTKeRMCTRLGXv42Vm/XM4sY+Gxd
0/SvGJa5DI/J+FYkj+ubzIqmlglvi0uOLrhLsaaWOw8THsoZQDajWqE5mp3gPP1OtRg3JXC0jRXc
2GI8TmbX7tbAOPTtsWG+7IstP5mcl5jOb8P75JHPanXNY1ffgH5c0YQmk5OgsxIh1W2k8BHsmpI6
f8tRVrmrwpHQVvJ6p3ZHyUk6EtCWrqhqohjPWN/sOYkSB9k9uWbyQI+T3mjRT0tM+Xvd3bOUjrDh
Rcq6yHYwT6/mEiEy5QjqujVwQaqRx5PAhFkwKaJEd6XdtOXzqxc534Dy2PhgFoYeZJSzu2WDQRAd
pWyGKgJAoaYyDRcWiyITrZRpNBWIIHdTJCdB+95q3Zby+ie5V8QJWmsDC0iQRL0C5AC5yhzfqK8D
LpLzwpRzk8CU7TI1s5tG8/kYpoHFZJvz0ezKSMHN2sE4viW60S0UwxlFlJWlRKG++tpJBFm8rG6S
28ZTMdbksE61sqTBYz9VZlwx/YkKgtuUgwXkXGKHV7RDLpIVxjyvxVnNlXcb9dY8lQmtjjS1aTeT
TCP+X6fzx9aullZad+Bcw2O0NhjKynWxSsueoV0b06twddb0Taeo4zEeRqcZKMRNQyJYm7SbNh0n
q2wkubJqbSTGtZ96tlZJRSc0S9N5Kc95y+fv1qP6OtJvjtnbju2K/S9H3a92W7W8+1KCsAzSFLH0
/SjfUJKmU9Z46Z5paoIEfgwSR0tUaZhOFy7lDJ0PGtYqViKedFzUOO6s1z5x2PwaABdEw5/n1DIq
PpymHhUG6Roif5kg5fGtCCulmUIfl9tdyQJZuSBPZ6DkXWsMy2+cmZYmJd81yEp5uflbjUGnDmSe
aW0Mhn+VG1jHSbmtreeoCkNSOqY2WMSpBKax7ghLPQnZzAdnYbE8xRm4aYh4qqtLuiKCMh+Gw5Nb
jhDNFVCwCEatBKyV8Dp+CwPWA3D6cAnVvu1E7uHEYX5xNqnnSgBJ9yxNwGUhxxTfVJdj6jv9lh2Q
ZKSFA4zGj3GugLmbcpTI/mDER70F1SDUS+68q1MQtBNlYSV4j6lfMmqqBU7tOLU3eOdQUxW3qjqD
4epR8LNq6/QY0zbpcOA2JbC1ziYPhqeTrEqndWAVhCBs9ChFh34fW+uUUjhdi/PiOtM2rVY9tUKx
x+OVKS2TftrWAUviOr+FpZM67doZs+BTEcRTUtXVY5abmoGbcdOC67wt/VFXIGyEOtQq9Rgvvdyl
NVBsb60BMaBr8VH3uAjpP4mKt+0lm7DA7hivYNOmITqhv2Ch5Gtu6wWQPHbTq+lQ7wzbwaNdKBxy
agAmGNRPNruWeJiuqcRyh4vkji2UQ/zbSvoRs3k4GY4XY+MMHOw1jQNBl2Sw7LKrBeiTXLw57Z3x
Z2ET2sFJlo2ilRKKW1Y5e3Z0Sy7gRgOsMrMuOtDyXbACVGiUJjnH9zT319zoYjJOJslp3YeC86m2
jQwqfPEGN4wEENxtej4rOiTTJLEXw8F1N89Ht03VKWknulVsjQKB0ytZfdVeyWUKK5voRWF6Ue7c
KSfvnaIr+MLQGHNV7/pWGbHp/d/qFuWG2iAkrhgUdU3IVVquSfdkMenLFjCAZBuF7nyW5GdVnCp1
kk2pm+E/U1PQh6DeHQGC1irulgm6Zhi3zXCUTE4XhFgattyxA7FfZOuLyecsPZUNWiqs7+3FniWQ
VE71mCX7krhKgmzBO822ZDNoJryCrMjA2PXfSkfHxWV/If3IxbXeyjGy1IzYNOAg+KzDPzhy7mb4
6Fkv3rJeRexqhyYZpON8VAjk5b9eTE+pi7T6aX0fsyyjcydjaV1PSQVH5QtrcUFms8mQ9q2hHTNz
gMhbn06snptE+hqOhvProk/vLeY6mdDx14PG75b2/muRoFK3iOmnTZY/mFlIOpqZEyXaYPUtPeVp
MuNIWu7s9WVTYB6r5jwXBDRSt71qLiNgfgsCmgZcCntnBPRsYf9HI2C+MQLmZdwLk9HoE3AlX4cr
t6ED2KkuGyPYhtyXbANPq4x7v9sbg1GgTtoezhbFnG8O3yGYnP9aTM7XYbKyvG5q5jp+V7575j9c
s2mlCXNJslImH/aNhSauMrCcHL/GNY0whrX4yC8hcpV84qdVja31ta8qbadSgpMrSW+8L/U1R1eN
OY85J6MI3Y/C5NAkyvI8D8oIT9OOU9DPYFjE2OAa9hrJwNY3Jv7yy+DPNqH3yXVQcqLaDkiamecc
WIIjBGbEVyGx4TydIEiE3ARwiugPE2M1Bf4xnVzUWMgenqWjUdCg05U4yIbkydb8RdZpKnI19gfU
TtwKDqmZUbr9X4uMk6HmmTX6GUJ9OyX4OcGHpVl/+dhsi8V8Wg9rWlVNInCxiTGX7cQsRygzCv6Y
HzT+mDfC4I8BQ1+s6GkGxDMjeF8UchyZxocPjUYYx/662WzVkj5cM1YrTDmZpMhMzpD42ckfiELl
BO0t18sNOd9tfGffiQ3kUcyR4QaMqBXpzEeHnSJVFzFQyTmhxoxzrIvBe1PigXazc8nYXSlZ2MbX
FmXNJd+3REUaCIEirp6wcDKhyqKJNfhqI3tWobBcy3oeMRs3hEc0g15dZ0pctYiPTEOEY0Nkiicn
OYvSjBtFufnYZFXFKhJrPS00SIO+DJUzo9KXJh7edv/6/u2b1/8ZfJSn5+9fPjsyD0fvf37zvBns
Zo92d+NSetW8NehzS4M+IqZsmmR1cKaZzQHZok1qzmAqj6xAeTbHG/GtAxUCRgBAFlBxu943rz/L
pqoszAaBJEjmCOalILJbruK3DNxVa0PjicsJ1lq0HdUeQ5Qa9l4DH11zDdXXaImpuT3DEpdSbOQa
ZyOafrZEoUrroLqcZSNDNZGYiB1Ao2JPRw0CQzqZNz42hiQu0h8UpPWlX3ADbzSDWc8e0LRth1fB
PDcvYrNjp+X94W7GUPpmo+W0zpb7E1P5shcK9KpnLbi5RrHGv/UMtzWjb+U4Ju6dJx42dWqSZ9YN
lY3m71Ivn/OupFom+i4bajJF4IjxcqGKabLfDRwI7td00JcARTACldb2kH6reNw3+v6ieV20uh72
a3owxc0cvK7KbQMvNm2Yy65p1RTEHZULvi0XRxMcIw6OHhWn9zxbkPyc62OLmI7Z/CSlDS+cwijL
po8DZjlBBybBfjAeTtjg90BM/mTirTvhre2l1g9BZgSlTAv/Ie5y2zZJLNeYX07j4Ltgb393E8yU
+zBlq5jJ6iazU2W3yqbN6ttKE9zepuG6NwvBjr6zWlTlPHm70f62UOCTkNPf4LvHaoYfmaHl0GDg
F5yHmTzcajXbuJngDjaR45E9BhAAKoD5IlvhS6QxdazGwNhmklmg4IR29rlvoU9DqmFATdhyatDl
YEbJaX6AxXQAcyCYZ8FSsk+Bn5XDMErIKgU3rsHdpnYK2IqpG3yrtGzNgnAXpUWJOaLaNbO/8HEU
8NCr4QzJ5IxEItes2UTDBBCj28jh5NXnY6+WdbqFIWJfRg7WdRNuu+PchtYXjOT2tlXhO+/kqmQ7
hzHNAgKKyFyIigWueMAQGzA/BegDi/hJ+yu45oFwX4KUuLpjwuSmtQi9dYubQrpaxbWAs4quKcra
bT3wmS7l20qXPM6RZHmsu3BAHhdU2cXKfMdVRkC4I7fPqWNwUrn5qk1i7XEU3s3ZCsJTHKh5bon/
XQyerNPIhkvAq1iYSlX4Vnf+/53sa0XUrOVla1br9tkrvVII/Bp0s6MNjWSOrejj2PrRVs8w4/MD
E9eRDbamO8weF5E3E2dZ9ae/k0tbN16TyLvA4JVAnFQNsWrxWt3GWchNhnI+6IjTfjeZW4+/LmRw
GvDBQ4jV2bR0Kvw10diqc5cbCabD3nmwmDJ7NBhOhvmZk5RjnPRTdqd3+nMCPc56yNaT58lpWlgg
9omT5ZPvwOMp7hXDFASjfpl2F9YzpzPE7z8Ivt3lawOPlxIpdO+hE4AqKJgn/P9o1EbcJzqIASaW
nvTow4icgCqacWKUeuP7zg7cYx8ASDchoOiP6WVrmHdZFK91IYr0Jgslp1CnF86NcwgkzYAZf1+m
8futssXz3Px5Ih5W7rKAa9svYY4BsecfUcfS37VlM0tMJBSs8SZpBBAZADftsZdu88ETXXgjiNYx
0VZDX9rP62BfG/NGl1LhCj4efgRDdSVAFTaMp20/c4Ok8fDzEcm+EbaYLwtIf4NQMn2ZpjkpZ3Bj
sT7Y2cFNGfj5xyU1omIJIy6PymieJAYAMU2xNXcfZadduG9Gk4N9Oi/avgZ2NbkJR0k+32YKlp1C
rb9SGxRSgVxyMs8TKb2O1N0u+9IbTnh8ECoJX81xGA5ZzwEVjFnhF8Wd7Un7eDOi6dk82UY/m3ZC
ok5JNAo1NOAYo/Ih0iTWxelRUOHvQVbTAS3YvM2W3oYvT9XHwVh6Gv/OopFSnINhn7X37PYfyyro
UyDpnyCENJBCtNEKXuLm3PqFam/BWYLdEOQkkmoCupVipaNWqjfl+WxKkRlrOUv+LYMz15HF2C3r
0leMlqtyfefY1XNMxCS+S5SrL2EH0qm3XIUWpZ9WbZPrG+X10MgM5kuRPu8yGZ1Hkyb8rw88z7wJ
ySVZLxlxVZeAOi46E/XPKTF5klP3goXY+lzIrIg/51ARs+g8bkF+mUW1AfjDwgtjgjqQkN1XXjCI
cl1OVCsVV4erV9hI4dU5hcQCQkeBM4Hr3ZrPyLY+XtW6D9NzVu8wVilwhnl/eDqcR2tSEdEamysN
nJLncX1GAF7sC15s8Ko7CO0+Oq+WXZ3bzGnBlZ4qaMHOHwyl9YsFXLmo0XZU4XJRwCXyXyNSk4SN
KUC1AlYlOF3EdXOv9FuD4yvhIfsJd+pehJEKmnhosc5v2yKl1fAxPYbkBFKLm1+mtEavZWnHpKmX
MH2iSWcHu8VtKr8g9uaB8atbu6XLzufmOsZfNC016bB17Za/ti2+kvOowMyjcxfeWAkr9zyebeZy
urUc32yrPFSjvEr6XXuxZgaAOCyeZ4+knHf0JS7f4V93r7m6dw8jXaXaOxe+0jKnGFDW/Sjr7qf3
XKVGdFjaSfUCBZXqb05q8qPU5Qqp1YEUp6d3DisE47ucqFYoXcw7k2P3vuHTlCteRnGsPge2UHOY
nK/MmkH1cvtHDsEzYdlQy2o++gBGl8wzly5nTYTQk1l2maczT9/Lt4fuZbW/jrwjotXxspprr7Hj
yuJf2AuEi1UZGPkW9oD/WGUF002M4adnh3/xlRVUzDEImM6ykxGOcGbw6VttJJBGzipVwsHtbABu
PlB3hXYQ3TR6M5IfiJdotINOq9UiJqTBnLd5Rtga5TfTK5gt7DruhSRuaHXhsVAxIHzr22g/zeAd
iS3BYkLI0zuDp11sRZfhnM0OWLcrI+L4ZvTIzjgzIveoEOTD00kysgupILNCzcNdkmnYe0OhYCi6
+qfoW5e6hGbYbCsNhR5GLobTcquluUGcJBJAEATvGsoyyLWbShltz4QBQnpyaUK36N/wYxjbaC42
oQHHcyoCMhzc+5B/FXWebf+vZPufx/o3OP7qaRwcCoTo+8G9P7AKeOLrc8ftjaO7Ng7oX/BcYWCa
DvC2IV7y8DtVGCBw0HWQcfA10DEPhcEnjluns2wxjfbs/Gp5xgKk5zaLOpaDF8kLn7LKz44ghRSk
BloH9wwY2tUpJpytdJuDEdJeQcy2UYY4cIxtNc5aNSu+bixa3N/Q4/J6Rh/692Jasg8fsa6te0/x
UF09s4LjGrU20V/t69iwR2MD8X3/ghHE9TPH/0aKld8u+vdt8b/3v97/uhL/e/fB7r/if/93xf9+
R/jQljT1iaRC4oBnkvu8aQPp8TMfzpNrtinbes8hufksiBwNedOmXsrNrdY1HbOe/6XoAkUBTaz4
OEOKIQktPp4mM9nT40IZx601tnqL2QzxaVjINWfYNpwx5xoUIg+iVxwfrYim0gzozBOJxR6eXGXb
S9eVF4mi2N1qS3mS4sI0l5RR2D+ICZlzQE+ogRGhWAAomZ6DedZPrn91MHJhTMyTpLAohR4//PHt
X4k+Pdw14ggJKXPfdHEQ3mj8K80yFktycH0FDVG8hGQaDUJiHpATDsF5GsQlhG7wLI3YI2JSEXWD
eFHRQDmJoV7ZEAdYqCAZQwdvvA2hzLxmH2bqegfy1g4i9EBWfBr64dMiP3AXA9uJ+CUWo+ZRRVVT
48KvceHXuLA1PljybOsO/d6Gfm/yWMy/Dx+pSGfnCzwysraY6jVVuCweh87XQjZiZrfir8dKHj1e
KzxpyuM+j+uPmvNjNsVL6Udcz7ezN7PrxCp7txQEowi5X04EZnSRNw3ZpwXbqby1cbp0viAwq/s8
z+bJCC9u6MVyWWggsdvEYVa8+Zi3K7VrXnOj5kFadNxr6YUwisWe707SS/Xb8nPD5NW3cpGXl9y8
iiZc4DsZopmMmloatcQ8ciYo/e1GB1JHGie9mVUg8kqDBx9MfFtqKJlMOkTU2+B+nct1qCILg5N6
OXDjhDBrksFUOqN2anL0JJOOLuFx4f363MYdhawaIIZtTYIYxemiky3l+ZFqq5dMNRahG6RkTJJP
YQyActN0hmtV4uX2H7phCuUrpxc/cJpkltE8PIEQxXeTu8FXXwXfVqGzy6ZbYl4juqvRBiMrEp0V
o3u4646OmtGhaYM0Lv1VHtSvzJLnBGVh1G/fJTrKyliRxmjfWpS31rvXO2sucSFtCORKFElx5Jd4
lgjEDL+Q49rIksVO4ggiB2sjpxQj4CziNyFHvLPfQYho2OYV/z7mezRMuh3otVBYkAamV8PJIHPE
1WJLCOWzW4I69bV1BgxyYGH4tVpyqteRTmxT4RsTMoXzFmtcLU3dpCyaHzyUN1g/btsXLrN4a2AV
CVwgjvh6a2Q4RAhQyfiknwTjA/7SNkm7tABOWgcTxq4Jy+Uk7XfNypmbOPPsyX7M0CiIvLv8kl6W
Om0WpK90svr9+blqtfWBGT2XjaAWoSZjP5hEeaQrWuIr9Ntbq1lfgjI0VdySm6xW1WlArLaks3Wm
RAXpO4daVtA3b0+Mqj15M6KGaOguUrCyX0i54OztGGrvRSFrcAQfxdL+YsaOLfNckgTlGf/WyDjs
gwONk4ROoNly2J+tghzXBHipD2jTroR0qeCwbx+0Ao+dQivwmNvnzNmMlv7FCDp2UVIIO/LXRlGP
0aZnkoJb/b/6CDNMJMwLmww2t4Jf+6+476y/PiqPdo0a2UMOd2utvOtjPDHU87iItlGf/xtTlrzU
/RTKxbC96fRphVWgY0GUMRypphs8vsaxs6VsqHMI1ZyZwCTCktNnY4hrDnQRs4S4kkRqEhef2HBy
8Pmbp8hYoMkE2cxEReo4jJe1t7scsGIxq4cA8cedCnN8XE3hV39duUny9tsXjufpZnJ2149TNOBY
LRGsO+Gz7AY+dUlavoqL3NdOk8edNkTr4xWp3jeF1PrL3bPkgs0PVIR0k5jbHVzfP0QInBdXtYM3
Cw3Z/IzDxF/FxyuuUydzZwQuTOvXT8+piyIr+UU5/7od+tYtaM6x8qILT8KntjAmX6a/qIj0F65E
rxVEpN8IE5xGHVn/whX1pVGV9VdAD8me+/18NTm5Fd2f9fugExugOzq6O91ejeto7xYkr0F0kV0Z
0e2gVoEGuPIrQPOepW1JkVADnyAqPOOygpuJw7vDyAXzjMmJAze8uDuYjKrAQmq2ckvpRuAdbS0f
bwddmc+rOfE4M8oIjNM1DHsJz/qgrVHNMRaXOXfXqMcPn2p0DJ0rcyNUIBU1aqKbnBDZCzWs1vEd
5/Imm6dtLwQfsy39YmZmWno6A26XSQ7tLVsq0ykZ3ulI8KbY8rOWJOdIGMMO3aLthdbcnO/DXL1W
YoezNLqfu8Txs0ylE7nKcJLtcnbpvM6Ofy3zOF3NOzqS/7TEOk5rWMd6zq8kPU1vY/44ZDDscRLk
V0pnAK7E8SuFeCzFCNSRf6hd3cKj3+Zznx4b+buYZdYpt8oBEQUCWjH+JPYGisoybxJUmVord9Zf
k96VWbIpWM32aJrsq8K18sPSPVAmn4lhcieq6TY2YZx81elKtmk14P7FTn0Gdmojzueu7NRGPNp6
dgrN/Ure4edpv3ZjtIN7N5ZvWcKt9MYezstfyTlwm7DvtFzEpzNrUWcQ3gtueLctwxLTRn3Q5+3g
ZqafOH8yujyON+RUKpcTPkfnzsI51vzYw1uuEgtW4n7IX+gz2b3S9waRwrXBgC/Phj1Ep3CjKq8w
0tS4THWH0KokfNz66vjLK3mRn2oDLnNrLZH94yWSC9weLdkSNV/r9+lKDuVSeM9YTqSRl2NEV8e7
OaZbjYlBzjplQ7hRWFNc+guHw4OxWrLLA362PA5uyMSGvdCRXcYrlRkO00E11zMdNYcE1anfK5KW
sTAXVux00LNsL7zBoVJaeaXZVy290xO6eSV3ZFQcY+WH9WTYSA2cne7AGNbb11cVynxVPiO4I3NG
/MaybgkXjY9T/D9J4LW3tCskXbuNGdx6iVux/Pos2zx8b1ww/V1NM3rLCcap751/T0ejaxnGJ23t
IsGiNZBRzyDZ6Kpj32yjz7N+dhveW815++aqIzYoyEmqoiUbGpgLOnUQlMvEKm6yeHbAnXba4+Qq
Ku5qm8FuTQXnLndb1hZN1NIXfKhHeIk1UF6ilWviYzb3t2adVuMwalocXrVNuQsCRxw8KbpbvW/7
HYMJxxLZu6i/XdRfBuOMb1QCZOuasTVUEE3T2bbEvZjG4R1kmP4a4UBAZjeevzhfBvY6PK+Rrp27
cnNzHfu3ovUSRI/KVG8Oqd2o0jDHES4FIeYuKtvddKUiK7+v+OJMh30VSWvGXqM3wTfE5tEiPDpq
Y+XxiIL1a1/rgcBdLODEy3fqdhvKu7C4Oac+/dv9NbtfoCu7/srmpqjf+tLRce1upJZXi91jxIMz
mNsMQAnULgJkYIV71sjSgcnWrzrTAOYiTYfaRNoVDSJzKalqqwyXu3dTURWxQeEmIalN4t9CpgcA
DY25U5NffcXx7vVQKRGSST0BkVAzhNI3YrCy/DSg6JwKgDPvNZVu4nBZJosT2ZKEv+vUFIVBFlOj
SSXroocdhfK2ECM2sb+ot6K4UzqI/qrsS6tSHqhe1p2QmHusipVSyqdU1l3CSKVskedsl7Ldi7H4
aK8ZteS0uBv/FzrmgP1l7GQRqBtfe2ut4Vl4i62w6N4AtIVoG4pAR265KBsgBOg4mVzHj2/D7pDj
J1kzZOCexpjqX0DEaQWIICZYEvwjW8wmyYg4tV4266vBtCeYGemzIhpvuLjr4IITLhsM2kG94TcD
pmTxjT15aY35zrg9M0TpSi02j5mhm7u2qvi+9W//+vd5/D/kMuH6v8X/4+H9R/uPyv4fD3Yf/sv/
47/P/wMOHHoJYy2++Gak6fDbwubWCTi/1s9hlppfCJKyVbxmsSo3z4vZiEZ3f6vkAvGlTACp3dJE
8iJiIpwN1nFeSXvnxlzsK0lSIalPgl46mw8Hwx5o+Mm1za4TVXJkxI+pLx2EEjJE1y7CO/eS0ai1
pSWo+Rx0tWsicEfmQ2pUVHnrFYGjt5ilKkH+VYrS8f/zs5rEle9ev/yP7o8vn714+f6QBdBnPbQE
EZT29QhToFZ3/pFnnE3iP7YBmO13s6y/6HEpv72iyPPRMJ3Mt1/16b8EinRWYyJVqrzc2trqjZJc
eF2JkFjWvWnEqs8SakXRM4K35rN3r2ITzTy9Krns2jBYB/d3m8SUIqrk2PhlTFensjTZVLzAqW7C
APXdn67IGSDxIgtghIyVyFPMdrQozkaJehIH0fOid2JJUdrewp+ZrG7uiuunjlm0Ix4B5xrr6HCO
a6J6sveibCRJNr4iRUxwT8En8c/zgzPAE7A7kD8FYPXvGuZMNszBmjQzXmhbO0Bna+iWqHgfrAR4
ekVMwnDS1VXtsvuvgxxUOY5Fy2W8DzgpCcTcRU7V+hzy+sHu3m2LOkv/QR2k4sDGkDcLN2txDeTf
7Eq7kedyM2thc0Zqff4TeNznJiSVmsubOP2z7CSNOBu1Uh/rbfPnl0fBd/Tlyc6QN+z8Oogmadrn
GD48nNiJzdbIzhuQh3tn8GIe9uPgI70EdWyIS88il1fiIS4xxIsobuuRCSnAEdjEDCQs0GctdVoW
yPTQTPBA53kbYhweSnSfKkJoeCfJmoRgLljyX49n2qy4k9PAr6cpt9zqsndCt7sSl/Z3d9cEzDIN
Z+fUarQWNTTokX7UxXTItZ93XWdbxK6t7xc4gJo0SrnBAmkCgns+eKaYNznF0k22XBH8GK1xCDYl
e+xnsIB7wWSeifskbOHU7RQ5FmgPsMqbttlZBrE+GKSXdOhe5xY/NQn9CqK2VeeQHzFr8DRu7+xE
nb/tHN97GkdP2232646fRjutr+Kn8OemlqQBxNpg3ajnitQ7E8aDhn2DlPDt4KZLkvlszsixbIXu
STKu4BMaFeci4k0QigUzRODG2dzzv28GhWd48fu+pI0iFnp3VzqS3ePDokx05QQZTuZO1gcaIMOW
VQwcgQqPwIu9/a9bu/R/e3hot/lPh/4eu8cet2Zlw4ZtoCGpMMZpMsnVa9blOp1AfPM8HQ2aDCWU
e5H1zsG+URut4Oc8tatPkvgK8Tl8/exN8OodJMxZmiNYMtwor5Ix9cl8IK303rf7rb1H32A6u20G
myMdO5eItHbNtWRHjRsYsp7/nZLsAW+YnLq8waiX7Rss6dImdunsSrpV2vX1sRQH4Q1wY6nYNckv
kU6Vtgu3a+6ac49vHUp2EI+xFZA2ZBSNVsD7DynD66EYNp6DR+ZeG17rjVpepQkEXOjpSBVclloX
woGwIDlPnKfhzB1Y3+V0sQ78VoKvJnzlHSEpLk3sG8KCApMwQROG6yFz5A6dyg3LCDC/EK6+31oF
xlcT6U4sBQ516xHU3qTzy2x2Tr9qemDX97MsAzxn6YAIKbEXEVQ74zHyv/cF3mAc6/sdcJhLsJvU
ax0EVy/GbWuR/46LIf1tsA44toewsACIN4VJZSZBJCHkV6M+bZjHNR/MjluBBN5GjB3QM3lHQiOh
3L5/N62LkGFzMstWqcYgsstzQ1WWxaSk0VspjR8coJ7Y8EC5PQ6ESkxdm3d7XY961AF5+BQ/8AdI
uLZcj0IF+pTw0TtdBuEhVI+sL8eh6y2kDJ02zY9HR+9gZJDMXbscaFQxxbZoAuREoopmafhGvw6F
/fPNg9Iku2yDqws4B2jRknspXpqAUffb0SZ5wUR487G7Adue8aAVPLdDLw479dJMVl4nhVY7IvFo
m0UNYqcIQS9hgssh7dWMiNkB2jHC4zAiIDwE/0DEbT+JATNH9JrL2MDdPG8rzBRskUBmrpEoLX9u
oxtEYXHUwEmQ9jYYwVR4XO/bAAkYwqakEe0jmgEe3sCRmCnl7GLYE3GbbZYqlhHwfSVeCpr7LDA8
j7vFlaMSb9iw5Gxvjd9xZWYeainfuRfsqyo8bBWqjK6EP3ecAwnds/4Gig1ih9/9fLTz4uXrl0cv
d969PTwyXhG8/EZ7wjkrCKA/T/oZU93Yi/T6v7FqxESSNhD/XdQk/zurSioNIpaeKy+XGxy41NcS
eq+NJV/GyxIugxss1NKnVjMTqbDsiKvoOu7x6eWrFUNNjnK9Y6r5jXZuQsml29e8hUjAa5yIitfy
yB8kaaV5jye8Tk5TvsrX9/IYLytGI3wlOO5JqRc2gTenVzy2E8SO7xrFzIbz9Od1Y8IYmL4GsyGd
Y6NrENlQk0rnkvvXFDFv4qUPaajEPMKG6109DQCXtVfYUnrLmNhzfs+gMApeYyiMm3IT/A/hN9jj
RVi3XGJdlPGAmRHP70XGx9fjJoQEXtuRxKWUW+iqGiu6Hps18vaNbczGQ7AuT9z9srGWKuqCUc8K
dVUR0fqXV16L1q39eu1SEe+omw2icXHw3IgVT1NijDcbcB1oLIV8JHL+4Ma4nyDcJKKLi1/KnxfD
IhVlJULsKeO4jAglBbvFbqGAajU4H4byEQP5iGGwjqd1L4Y659TmGuX5+GbppSh9HE77IDBB+cre
FxJViQpcSNRDTi7GlsKMdhrrmKOFFiGSC2+fFVGYulOkoK9cZ+TDf6Z05FfPfElZcBDsOpkscIPv
gKdul/u8xN6+03DtUfXVVzf2nshobbYP0Tcnkqe/zkVSUUBSrmPwbgwYmKoYUvGTIoW7tLbk9TAd
9QWHxkU4dDYQ0IA5phl+x901bdO5PO7GbpycAmb3DnhgZYMeGh1HAUeRJwfSWR1LZ3LK1MdzECMX
oLjYAh44VhXYLUiXPjn9S3rdDm40IlszaIjHJH6JUyZ99Avik+wzDeaPorzT6B9MqOBQprTDbiuh
eutIcP3u40gSFXwcVA/CnRv61WnQidc4Xu74YTCGk95o0U9f88wO9nwG2izUGHjEXHQEODWDPWge
q0E3xFhxU0ugLwNu2LPEYct/orWD4RXSK6TjEzqqCvpsouPrwCzwXUqRTjSsmx7sPfdgN1my1fe1
DQ9ZJzV0YQ4pbxksLupzCCD2+SoilimwCmSqRnMf37ZUbpK3m9k5rRJRCpIdJ8USgcD6K+TM2Hqi
dQCecRU8kh4d1KDLc6ezASSlOCmKuYBwzphyUsP1VLDGx9XLn8iZoBt5cEGsTVaUruwXs7EYEW7Z
V9Nhn7fR6uNoKlAun5mur675fUSn+EHIwwvj1ZSuXUW96R1Qb1qHerKbNK/41Nth8WrsAunjdZai
x3fAMTt/wSzp4LdEq3DKobacKmYIr6i1Vy/0bP8VAW4+GXHtKGW613KLU0TOLMXkHLshOQkHG/CF
ubnWoJvXwi2MK6usnfXTUTpPu4avclZlZsJA1msUQlERhB6JMM3s3HDOp/N4aTvyYz84DdGH7uxc
gkTSDxwow752vZgN+b5MhBDo/ugbjocxS7jJdEp/F6fDSW6Ce9UMhThJ0SVhsTGuq9ihoqZbGuq6
2b77+ShcTQ3RqswjLpCXBn9A/6sBgGZyWwmDuwP+ltHIO9N6sSjWf1PQ4BNX39m8lWW3PfiLPv1/
1JqXJjhdv9B2ypVl1lnbAjwOO/G7Q3paXeNK28VSGOh0JdhF3WLX5fHlM6B8Yt2y50un1QrNExQv
tyf8XRG1z5H7C9FRYuAipKxhbr03w6IMcs8sbfbCwtH2V3K+dw7Uq3IPpAhIYAjJeUcx7FZmOhmB
PfTkNP9c/R8krVkmYdyvcg+bifLm3+kQvZaE9UqpOwn+a/yj6sLzr/WOukUzYK4HCpXA6hQsGmOB
gzNfrEiMdHFbNionwHM5w9J/t7DMGa/reSUTxjIdI3VdSTXF78suyjWBvk0hL1x3Ol4VsLsS7Nt2
clGqXx8s/HNZsiY9dtmC+ySfi0O1ZdX3ZbGHVSBasjW+nvJtnhhA/3SNbfxM6mmE6/Pbr3G8Wxr3
Tode3abPl8sa9W6kfkoKSG9EERc+oP+ao4xtymvkuh+zsSpYJW4NlzOROyWMohH7FEqWztMziGsF
eA517xRSExUTz3NOzE4P6EkyYYXmpxZzvpxl/Fb0EyGPRB+XReatBfvpaEUvfQyNovCFMiNZyDj8
fhe2VzausUV0AHyk0+Ilc+KOFua9uUlfIfTY8XKp5Qrdo8KvdFCqm2lTov4W6+UtsybX1bLtYrXY
YkUVwLzCmFwQITlW7wwvfs5RiJXB71690Vzdzo0knwTarj0PClMKcZ0txTr34oBTkWMHS/ilhqi+
tGaVK3BHWtCCEPyomO3aHROywWnicAV1eTCmpga59mpjCTkKlQzG+ya3j/zN3aZoZu3FgrQRNG7c
1sQ7NV42zJ1DaV2czeyxk/niRCbf8hcuks0xHU4O/EEPJzKVQtN910Dy9QHlA0swZc4wByJJg444
3Js40RmqEHmeTJhe8QRAUUpzL+IDcVj5VvAWBkl+IVUgJmt8+BwH1JK1YzIJWECgvh9jS7x6s01A
m8vVKA9BDLhh90QfW2Hp9rVAZ5D3xYl36UOPqoFAaj/VP8+ZCSrrHDTmAj4uQyP3LPKzrh153e5n
OUXzP3TFQxskYap0gVNCNI0/YildGTykxSWewG6pRMVFuhW8wWIGGjjR5phpGW7b9tzm63/EZ9l+
MocPojZvfKvVfV1EBDqotEeiO+o0LU3qaNtBxihJWIRhPFZPnqTPKSSFaouZzk1jds66d6OwET92
o5VfBhG6hGFFXErQS40BYNp/Uw1K4tIRthEFrm5PkxFHtmixjJ9z592+szgzg7U2KbYBrc4KKmQz
OPiIruF5WNKyR+ulxkTDRH2LORYtzIl4SSfiKUSj1QIGmmde+bTlCgX2dXTZAjFpBvhh+ASSP4yB
T9PrjPV6evmrfDevNSYgiw2NiATTN9d0pfDuToJSsDHYwMMiPULTyXbj3Vee2zApZlf4ec+090pg
vbqsZwPuAAobpP6xARk0LJCXVMfhtAf8YGoNS7VKwoo7Urk4hUzipIKPP334nPCiFMtfVuEJTvyp
PxKiVFEYCGWYLSZEhwpklWAEhR/hY02RnYPFgX0cmw9wIJx4haBT6+dxNpyz0VLeg1FfV0RW2q2c
M6nstHGnrbom44qiXQWEAMAgfKGDoY2WzOhI1NJATsECJnLHNXlWVi3D2XBeH+No/UCwbAOie32Y
qzHxMENr+yPhzFRCQjg7FW/vxtPGMt5gcBGNzmxs/rl2a58hvYK/uQ1e/05oXUEh0HZC6qPsr5bA
n7nIU5CeFXDGr3s+RO+e8osqUPntJ0EtSS+twx2BQ72agAZrA31qoUKgmp0jYCJWFbTfLOqMM3lG
4Q4t4V7c2d47duyxmKiKfc/tF0UChHYJJk42F49eG0ViQbeXv9kWH+enZTtaN2yzMkRMk6lovY3q
J6zUWlSuDwm2igYU+Okj9zp6RFMp2fTV81c2ITUYyi6YjPVMLjT8JTFXrWTTwAssU/hWNqTxfoNp
EQctnhRlG5+HwcPW/68FMaWwpsfDi1eHz9/+8vL9cidRtbEM4weaooXgU3uTeoCb2dCYEh+ghS4J
TzDSa00X89+ETwT6EThC4VIEP63BNCepL2Lr1JbBLn6w+8D7WO/EWIZ6uI5Zddz3OLg80u2A+8Q5
/yuYVjMWRQcjWHUnUUmzOUtbJK1Fs7Dzt2T7n7vb3x7fY/02HUt56TiyF731bIPF0R+GE4fztuc6
510UxYzNw9hWS0Y585ucEycAOeMliTj58yhL4GwkqZ7//POrFxaJR8OTqtmlQ/vWGV+aWJ1zzxB2
dcr7GScnY50Dj9VMK3Ipt/BrB3u7TTO2A/2rXpspJy3sZRxoHG03g+29gglvSuDcdLIYc6bxaGbT
NzKJsyw730pArsBNEQSHQvSw2riZI3tI0DcJh73cjNPmqrUIPvNcDCfRTJgX1jd1Jy5Ayjw3k9ti
BtcSfdWO1uVv/OxY3tkP1LiuafmRWCkcHDAOcOFjtX7c52ChJ3l0HWw7X3nIe1Jm+5Fzy4D4a0PP
lSx4IutWuk/wFpTm4GWhP+EIjAP9Trz/N0549c+kurfBT4KdwAl/Ij4u+LnSdeOrr84vjdnmOg29
Rj/0wjbVeFrou2Q6ZFvzNVr7ungt1vXi2btXHOh2lfOF53WBe8Vn0+H2X9jUnYauvYPrWR+IBOrC
7Wdq3P7zM9kT670vOjzfY+LjJNH6DnOf4Q71uXOxF9Z5YfjeMeeXK+z+Ef1TQzOULaMhgZeXEdEW
MIcdqXPHOA9er2aSFVtRUIIuAipCE0g/Sio0E14UnAjvdTe6gw2Q2rBuyxzkAWJ7QywGGrrLWR+v
qlOLIZa+Q429kU39/CK8FVyDcOcGDS7FukAnaGWEW2MlIEoeNW+DIvjhDzCuV4ijp++d8KD7AcQC
dnO7D96ql3JUzmbwAF4682FCeyBILohDhBdvM3hYPHhEEGY31INekOrSo7e9GLRlv54ZEXgrVZVD
KOtf897hQR+J3wcgYwSIVzBn82BkICQLwuGcnSsFNAgykeRMMTSFhj1mFYPK5fGaejK8vZaK16wj
XMgY7xWp6DeW4gDtrVhEnIccS2J/17X5q8a94Hud+rUd9u8Qx4Lb8dJnFJxYETaYiq3xYPq2JtBH
ZRW9KYjY5YfrGBOaJacph8lA/JROmwBx7PHWdbMwTRVVtuo510Mm2+rzGMjWCm4UZUgqqvWFMqJS
DQ3qArldSyJrzXTLrtb6ajR0y5YmDn4Nj/cpJFTNHquU9LYJuNZYv3oORrQOTmky4ad6s/lriuxM
PDlLxW9mK5fWl39DqVjIHYk3dw23v5If6a3hRyRrgsuN9Gq4kd6Gfp8kwJaCv69hRKxlwTo+obeW
T7hf5RN8JqZnvUOXaxRBhrF45DEWK1acp+N/+KKMRbeC5fP4ONZmUkBHBWvxkm+7+HgPIgnXGav3
9JC4hEhCd8btoHPTGPbtZddH64Fib8PmySl7r5wleZdv+JbHa1iLVdkUpF/XBr9TWFiIFXotcpfZ
DpKji8PFvQQCIPPCMhuPROyHvbzCS3hWG2x0Pi6OqELR5xgqvdIPF96HC/2wtToMs4RLrjcIH7s6
b1XPjqva2aqh+KoOaZ2c0eFJgbSigllQY3+iNen1D3gbqxWYBgQL0+kwJyzFt+ccmbpcALZkbyck
0Z+HcbzSHIVQl8bmui/6uMu29uAiNsn3Ig44ql8RQmH1LC5t40ZXn1h8pXwrDoY73N0K/MNlxNzJ
kVeMy6i+aFOUxuGGDyhxSe4QC8hxmL/y8BJ7Qn7aduRzdaPNJwdr4hyszjBXHbLSY+nQT+yRv24+
LCIVySL9qMMIckDbi/PdZxOo0875lDknngwRkowtHXFpowWUonzvD43yryRfa+DlMiNVkJX2oQYX
uNFT/oehhG0PBzDnAr7RYF/xHF6aKRSf/f3l8y3rV6KszEyqYrO/I/+fxEagn1tYh538muSHsRH7
N+EgLKOwv3tHLcHvG/95JqGTxkge3ZpfzX/f+M+7u/uPyvGfSfL5+l/xn3+Pf4NRkp8fHNxv7bXu
b/HDdp716M1u6+vW7lY+RMy87cv0BG/T+cHBHpXc3bIvtnscKhjvv6H3p4vJsJfNJgcH+/cRK3DL
bDF60bq/33q49e76P5/99Prg4BF9vr+lBnwHBw9ae1+39rd6s+vpPDudJdOza3ophfoiEl2NRzKs
vX8Ffv+s+18y0ue/WQD4tft/j749vF+O//7w0d6/9v9/V/x3viBUpJDAYH6JWZpnIxhlSqjOLREa
9e1MD7Nc7dmMqjO09hbFXZPITMafyohKy9bWK7HgnKVyJ9nLQIXmJoFtIreRr16YXHGckQMZL6D/
EuF1Rx5w5RhIAgpzsTuOW1svEchMZgj2jiQUJKHpt1mlDnMBxGTT7xO2Q83n2VTilmYIUUiiMPub
JaMRfezhKjbNqeFfGfi+l1+Yn8NsRTR8E/wehJa40mSebPHUJJp8i9hDJJeyEfL5uRpCn6sUhNVU
eDliNuBolqa48n95VBt5PojumeiJp7Qgi5MWrdCOmfJO3iP+aZ7H4dbR+2d/OeqCCzNxPqkK/Fbm
s+R83sLNAS3l97UlzlJeyf5JK5ud7twPt968PPrh9av/6P759dvvn712y19eXrao98FoeMUjmS/6
C/pvNt3b3WGXRlomOsPS83z7dJSdJKPWPL8oGnz+9uc3R+9fvTz8xDbZjAOMvjT77z8fHv312dHz
H7t//j9fl6aVt/5BBIdNC7hVPun+axRuYSDvnh29f+vVQO/TZD7LRjIG7v1GQ9mRkCA9Xy93iCsX
WD//8dn7I04GIKLQfCbXH5zWz/yG23w2XYzYjsn+hOgwmQ97wyn2At/dOY/09SS7ygYD6hnfigeR
T8SCI+13AZMRWGHzZkffNIsy44z2gl/IvHJKgUr4hfSN9ggfWa9DeeH0p+7UXiH7zpbbWgoWlmEn
8h0omAMtfrnjwIwWpTszEJOvxasmDFIuuxiYLoKUcF9W4hAuprTYXnH7plmsYrefXLuruiNF8dYt
hUnWFOPXquQUw4zSPOcXKydJn7wZZpMu7dZuMjQVnRelyYX0DqOaZ2b0Fzveq3UTpLK3zo7KmKkt
t74M/n2BJBpw8pgmvfPkNA049CS7zBAN14iO10TpWRvgbU7xXJrOMoTumEFlwKkvJYoiJEyATdIs
xc6mf/fs+V+e/fmlg0eTwRXG+EaoCe+z8RRv3s2IoAe/cGQQetuf8NsXw3ySXrMh0PiKa/6UcK2z
kzGefvz+bUBvgihDhjA6A2KzIZI5N/BsijjXR79wE1PtCloDUAt+eTZacEsL+osykg3kXZr0iKmX
N1PnDUIQj4eLMW+VglJ1D1++/+XVc55qFE6K6Z2dZNtjGXOfJyNzTv6ZTbanmDM/Y5TbdASgOzO6
7emIhevwjIe2SgcfTnWosc06csin9dq8I1Lw+fyqCJFp8lUS8Umv5nq5otZwTagO8qYwG6MsO19M
jX8Li/jbs3RATM8ZcwEnhF6sIOKm+dalO5wM591uJOHMCyWJa5eQJxepye/o3vKLx/po0MpdNcWh
DMxxMZYyLdVFdFzLCtzt/vysVNJEny5UM34BHRvybcmvUn1nuGjDfYSBgaZw5iSTJUuiNeqg0hDA
t0m25Z6xmfWsW3wH8KLOKJmcVivh7QJXsaJYTSdhTdVZegpNX6WyvNeqPx+Wq4KJ6fKlM+rhyVQU
qbhbcVd36uVpjzjl1XXle139Lo+ZUbEISmS/mvRCxV2Js/wwnutyAjeuud6UU6wDt58El2fXsgvY
5hC8sTGplYK/2o4K/I7dOKKtxp7hbCfOzSQrXy+BxZqUKQoVTZHfw8Hf2IvpqptE85O4d3ZGi5/M
SeCYsi5/hmwT0f24vQ4yOPrE3BBCA/Y+B9Lnq76UGLKy7XX1/m//26pVtO82Ym4aW/koTacR8pny
/bTZ7IIs79Hd9jNk+ePUHYKryAxxfxfqS52Zb7F9O1CKm8PPtMJAWbvCeNAlNrfPXiBDL0ehQxJK
VyCsBnbpfshIapS+hVN6OVQmillTNjZnE5DelkPLM970RtbiuAfwJz2LwvT630Mff74MLh6IT1zS
gwWSHCC+U5Ah4SJCDv/J/WoO5u9p4xLvceP1uQy3VlvZCzzZJq/LRnlmyU3t6g6R3KA3RiAj8QKL
0xqJOryxA5eOSmxja28nfz3L0fXxgdctoRclWNfTXa9bDTPqruvWauBrDU1cfO0OhpO+Ii2xCmye
JxoClzjxsRWFKBua76a877BHJU128xJNLxnXlr52qKa3mLRm6G7nRnrBGtEvRA0YdWUABzrO0oW2
jRFb04HDxsih4W1Xdj9osqm4H8GnwDzeSlyOdpKWL87idunYhgpIQtl0kz7RdefCygUaOqxHc1Yo
rbFRHAxniF01nHWRmrWr5skH3GIZIFEB2hJ18izTiPXjvLHsW1rCFQ9mGrTBgRZnYkkPStlViXv8
HnY+xUmrBvtq43kEFUOTs4PP+vCH4xDa+PZY9GKNPzVwWjfoGGo8tpkOk0lAfbITxzw5LeKdhJGJ
FN0gppjOTJwfLwlz2MH5pVQJY6ehgPMt0HZq5GGwA7FkdpGOgsP5oj/M8kZIfF86GF6JmySsKwuj
w3QAI2x2xeSEtEnQaDfgqW7mBjUfJo6IHiPG3vnwQqenTt2gmtNAwR5EPx8GF3nw81+0jDpZ498z
hd6YpLmAeOdkxHo9aoQGBoN0GH72RgAmyPFkDrebxaQ3XzDNDYanExptn5OmSSpdMEBD44Vk74Hd
WNXUXDLpil+OGORXiIIgRVhY+fLUrbch8KNCIm4lD2s3sQ0pn8yGCU+TvTs0gnXXvI4cDI2dfTyH
lbcOe+f20NpSzlgDFwb6vVGW8w/ZhDOG++S6a1bS+GLIfzvHGr/EY9BIGPsv3znDDL7k5YC42Ux8
iMudjaP/ijnXt8nvLS8vJITcBRo0zXTae8fVwOq8AFFHti7Gd2zIkDTY4XdxXTaV3NBoQwyUdBKY
vYBjnsemBxX3icbCxjYzN66Fexqmuc03bsFcHyDKfmbJMq9yoaBBB8F02Dvv4nfEC3ZZ4M/K4dM4
UKG+W3zphBfiGUQEeTEahbI0hEm7ikO6GvURNarscWnyimj1bsd2ZXZl3p3d4/pAX9oI2K6b2a5r
g8X037xSF7AgdGJI1f8bhNFNZKrNUiIUxIDgGPIb9I8o489M/xpxp/0AnrhbGwHbB5Oy0byo7KZf
jxy66IKwRIC7QiHEx8zW6bTv0+5cs4uWFdwo94+Dr4bBcSXTDvcNLCHWxiyHsoXYDe3gRt8uGYP0
YeMIr4Jq2iCoZ8rDglwbmvG6e0/KTzLpSM6WNSK5YdBO3DE5PkkOa1UGtPAL2q/dc2UGC3GP5aRU
Z32ilpkMK609PaPDjNi/mURJzoN3Z0OaSDY94xeHc9Y6FWmQxt75hiVmpaeOqhQW/64+IuZfv8TB
GqunWQdmpRzs0E5DQFQ1yGSKKaSyk1TMHZV3Av12021oM32fhzPeecflLUZ4EAm6J+zzL8eLbRrd
11D/sUc/O7Ni08w8h0fe/vKGA34Z27+lOQxXE9oVYQrHDomtYEI9WVXUHNeaOX428R8KroJHZgWY
ioxGsqhXgnpqANW33S5DomAgejRcE6/RBKCkrwpgyQWRMJEBWx10ar3YeDjbJGBvF1lPwn3/i6SB
8UbvSTRGeboyxIEJ4GcbYM1BpPUqTv5exD47pfVKBarjqBJ09c+2Sqsl/Xpr5fr0lMOYiUZTMhiX
1lJtVkUT0q1Y97n2iaFbV+ulV1OSW/JuMucYlZIyquO+Pg62g/uPdneD7wInaIEUNPueNfcrOi+0
Y9MsF52Iucde7mQJgXJHKha6fFf5qI5RN9WM6X63bQzbfwXXyUJ1XEKc6m1ISVXcrqqXm+hUsg52
F7MhMJQA2x6m80H78rTNk2nvt3bbWXZSc90Sns5MHhpU9Qe7jNerOcs+fC7ttzqWim9Fx0cMoGq/
/K6uVgmQqFa31s2asrWj8PBJvOS0QYIrbj4FAd2oGNC3OuVMC8OJBFOtBs0oX6nUb+v6EBqerr9I
KCikT6JymvspHFerYv9pYI2ozrGEZP9Zup0o6UB0BJdQGgv0yuKUCEehzhcJyCX0xme/RPQ1p3ki
5JmEvv40I8A2NewSLiCQeyAPFpP5cGTiNFmbIXvD73EyvDNRjS9Gmk7kkWmKLb+HzJZq988Nih/F
cBLtwYdxnFxFElqAvjmLWRffuaQGm4rKC3+gBEMDeESsyzBVhQtrvCATLetpkVHOFoSoVjtr1LEO
ITDHrMGtkgr3lk0M/unB7l4zeLB7v07OrRy+BgWtbyI7JK1AMILCbHghlylwaLbxLoUJN5jXb4W3
05qK/nf9+EyiLR5euf21amJGb+SuWkHG4CgkyxqhWFxCi1OWvGuucv5j+11yOpzwEY2f6bY4zEj+
G/E13qoJWc1jAeiA208OtAu+jmU8xrk3orMb92L4Lhi8MgMsAki3uQwrO5y94F4Hm7lIDJ/PFE7h
LB1NkYOH0yw4CjUnMvCbH/7yvBn0ZxkSsFwM8+EJIQstE4k/yBQ/S2jfwzrvn+ks274c9kFx5PyD
Zm+cIFsAIlfS+p6e0RoF/7WAzFmEiae1cUzrWuDakxHhYMRdQ6mvTLotHmqKU9XXSs7enJ2vnYaQ
QfQ0o8n0zmJO+Pt84LQBT8bpKOlRNx8W+7t732LVG4hb5b3+pv51j143wkb5dV9f10ac+ZCzJUiA
GVknKBuoBrJK7sSnWA0SZFjx16qIWHM7hIC/HpSy8ckQRxrAFLPs8S47///8v8e0eNtPgikdMfSz
Dmx/Evu1vgNUO9e/wVjzY/IxmcQ6bZ712svv8MdFP19w6vl3s+zqOsQ8kG+o/H6zeD6c+/bli1dH
r96+kaHBqBVnPpbiq86H6EPn+Cn9groNqT85pTykio+LCVtaRfaF0efHTz/m07Q3TEbmzce+Uek/
zYPeYv5xRWzamT13gshURXHtIf5I8EoIJXrUdOR9mKXjJJ/DF/WjHrPSmWllZYcf+vdoFT7m84+T
/sdZH+z4ZIhmkdrQ1K57RwL6cIwjwrwYDBEUbu3sHpxHAdWbJcFZn6C0OOt/pP+nZq6ImThLJr20
HzPU4w/HDHWkBaA1eRVvvXv/8odX/1Feor9FY7nsyPWy46M8N/KPYuFEMNBfJPlfJTN+JkZxjBTv
eePpirESpjzb/l/HnQ+XrQ/bx19FT9uB9yK+2W3uLxv5UyBu9PTgw2FsHfhXK/FL8UIORU1kSrq3
SsTXILkzo9Fg2BP1oGSETkTPLcEYh5N82Of4WFH4Z+RGPlnkQmiJzjyiMZUyZakOr+AFJadBcehc
uPvToUUXhhaFwXbbv/HFGXYh0TZ4gBfmApW6bFdOYOWIL6xDJ1EINt7DwJxoajQuuYipoSQa+Fvi
C3GpckqPO+SRIpIiwAoql2zUX/Sz7HJHyztJL6lbpRkMKRASjMYXqVHsIKgJj+QpgnUWVHrLqKgA
f7mboCWIog/9mwfL+EOs26HoyFc36RUS/0HYLCSTkNwX0Z7DF2t/+NNpj8U+IoqP7UljgF90M8nk
/pBqySb05oz/Ejd0sOd46Gr5L8qzR7vmaxE1mBOTg581n3SO3tX13BwcHC6SaTNtyvbHYDv4GPCp
et/8eBAAVDQ8NMwCAlc62KtgLbfLnrylODEYKH/s7B7HK77sHZd9omWTm2jd7j2N6I2rF84FLXh+
lkGJjRta1oCrClnqirMH6+qNOlnuN+9xY3aP68FdUQmXLS7MZZw0gjA6ORGSOeivIVcI8O9dzsnl
6fKTI7ZhRJ323q57K6dx9kvK15Xaak8lW8iPs+Fp0QiecA51N23NVig1i8seiX6j2orifmiDVv1L
ozBWDbIX5I1VEvQVt0jconmoS0W7Itzd0DCFGL2jCUe6BH6P6RXv10eeM1eot4eSK25ao/tuEDm+
qXbCx7k5atAChPVdRHzaDobx7YRZr1OQXWSWTM6hX2DiCfR3bkjvHInORp/7LnjQvsNBMUmHcDLS
fTPBRTQAIXsSAe+zSWMenC7SPF+59xTnMbIN0b4o6qCoQc/i46YYWtRYh6Q2s7iGz5Br4mE/dOPz
atoVE3j3Lvjs6zSNg8NwDrX8YJQlc2dmzkfNfISM5hAPtdeiKN52e0U8i12b3hxqqMi18DjACWa5
Mgnupj+HxU94vrlsmxdhSo9cDEEw3zNCsEuugaUiXFqwsqPpBJmKK8050TV1DUwEYx2+hb8THrtY
Bj5efOiaWMcavYzHiR/OctjcafhjsoIUQVK46oWpeuFWBYC7v7x61n3/7M1fWK/G+rJ2sN+su+tq
c+JgY1BAT2aB2H+PVdrdSzqNYFhLA+C3TpYKnbPmLGdNx3h4BcrAOJ5rdiI4gEQ/XQevhyAAZ0OI
btdQMPCxKokiTqhttnCSTjg7SYCuA0RYFUJRHLgn6RwGUuxemF4lvblJN3+a4OzkwXDcOk6mU0x7
W4pxMxLZjy2fRtfBZToaSTIroRaQ1mf0XnuSrErROGNvy4Q45Mthz+EQeAM0ZR2KHRKXmQGe24oE
gG6WsOGkmpwHrLRg4piOdAT6swvN2w2VdN8RfsaI4N0sFeHuS2VsWKYMLOJsXOmXPjyh9/z6grq+
QNdOZ7z1ZX8rhlQ/mE4uxni8yCqdXKCT/eArKuHxcUVzDt3hGy0pXoyj9N3mIRWn2Kg3v7IpWUrc
3p+xHySDCQcAdjxnYTManFwHr+jFztEvL050id2QwHErILGE/XoRENFRsUMBN3UU7MyV5mk6aZpP
TWejqcZdsyfipxPFqTb5RSmUMC0f/2zfGtlfwgobL45y7sHFpBIhkI9v6HPm1pDBWH6sN2iwpco6
2aHN5LfKLoxWrFXYFBfllTri7k+MTGVg5eSK5fmINZOcmsYeqsrQOQCSipLfzma3w2MxWXEJ3Hj8
0obS8d97/BLuWJ81GtWQT2ZThB9XoRHjr8VVozhwAynXuMacYY+wG656wQd5cg2f94bjJc6kfmuj
VJLrZlZvYGIXQWV4LxR2EWV5nRGJgRadbGlfweXG5RYorsgzeZchCDqt2U7yoHbRkr6uttdhzflN
lGbFGG9f2ZXVVub7XG17Y9B5bKhP/QwcjD3wnhDRzj6trGtN150HqSkPW5XOJPnlgYxvU1r5pdEQ
GhaIcUSu6SI6l1qBcj0xsRzXAceJAUvhIL8sdWULKIV0d20V58Se83Oj112TwDvYeFeSscENPozK
ZQ+51o8Si8q5UHFbrc99aw5jawRQTZRj8rkUSXI02UvnhoaxPNYoZtc2tcvtOXQc3GIr9XRyy+mM
IpKXtiaHlaOyNXlsvL3uJDgjgFXtHm74htMWj5eCvVEeM79y0zj6Rdj1hocmDcaMhkxbHvLGsrkm
p59Y9Jp8J+wNPkQyuJ+k7prWj35pLHkDtW9t/gbxHuXOrJhTp/3NcSxZesKg1WqFRr3oTJt4x29K
awgBWRBkIxhqWReAXk4mMJBtmu9jM0Ct0Gnv7R/Hy/Uzqwzd9Ebj3tsvDbwSBLKrllAcwnSWXPrs
rrhZ3G6KWmShqAQUnWWX4gJ66SRrPfkHWJTskjcmdRKXFJn0qckpCIVoqdcGmhJFXXZZoblFZWrd
VIZ4jXwR9lbj5B/1G2pjNRKT6QSGJnk2YXFxEmg4TjZedWh6MUTOakF9m8CSecmIz9uoharD1lA1
k/PGJEiittwkzs6LYfmFZGBeiQfGXMrJmmODP2Idp0KR5KPKUFJF3bU8QWNaxNAEtkwrBqbS/3Rr
lUHJzxORoadFntVhf9lohZ8tRbSJrSSmETNOHd+d5bnIfvmsZ52KXOOOxQwRUelrEVuxOEDM5fts
5Pmumsgz1HgLvbTmFzvV2IuetS0nmnl/eMgxMdjnSpKAs09aXXtBJJZjXpIdNDBIU6YxtHoIySEp
bDRNkl3P2I3gCEKmLsybhVjkcEgF/Gatnlj6Glqipi9GM3VMK/jqRff9y/KFcDTk9PImxzynl8fN
rbn2L65pyz2W6dYsy0CGXh61wGnhemxyilJxPY0ScRmVWrT/CPzYhe4KIZBF19xkOVIXKqcjkbWl
aompKSqaDZ6OOBK9a/BSU1htnagwcskMT1oXUDrmbpqwk1GGpMFhoIYgRe24RHluztvBBY/1vCm+
JQz+FiTNZDSK0JKTRKeXADzIR4kCaDYKjaXN+hC/rvuCZR/RHG4I5Q2Ls/ivhnHlZ+YiTJTlyDlu
bF0jy4REDMaho4v2vfuGrJGrMfmujErIoaafl3RZTELNSYG3Lp9b6WZD9YnxZfTB6fgqOLBcqUx2
LpfFqQXGE62vYL/g3DH/IVTtuAeTkmDl3GNKhG69ZG56l877Dp6xsvmgfNJwkOXyO53Ouisw1j8f
lE+lUmsXm7a24uD0LmsxtppzkSnMisNwplwRp7FbfxzAjksDwkXVUyHeqlu6HU51TbTtbztE1HY4
Ahw/Pf0SRK4ZLFrsKOqQCBi+IXTaKOsZDFV/gJZsJ4JCy31GqDX7bKP/jtceOmLEySeHPXYQo4de
naf21DGt6iy+w58nOonv8OeJOUxwdkPvbFgLEcsMe0HQ6hgWIpRLJwtA87q85p5vVH4bR2qCRCeX
Rq9ijacHoYz+ptgBS53DTbEJljvMF5t494WdNf56uLOKja45+lwEg3XlLRjGRVyWg1+4AbsKFJGy
ih9u7Lp1y17wWuriw400bvivcFxe8wB1EajOUXF+YddgPZbhEoR7olYCaUabJtKtN0GIKG56/oyL
blziXNh0uO9jLK8YztsV29vd3WiRS4taZMBcu7C37g5/KyAm3OUknRmi8klQUe+oijvReu+hdRto
nO7Y+a7bJ+lofd9oTa7IN+uXXS86Df7QOO40TH34OVYGZIbgaozqNsK7QtgwIy28OtS4XVDXMNCR
68khN4QTicUwXZyMhr3AjKvgsH8VwZilxC6Pad+zRXv+m2KYSjOfhDCrPRi88QcTSCckQhduCSUA
Z54IWFmVX0cjHGHH9wMpDbNAbOMLUiCl6wpSkw/EZhYwLipwfrFL/HC3yVQGl1QcIKNr/WwkAuOi
SC9wixDmI5T6UFQpFLtU/5pTxwSw1CNeAlo4oT473JqEXeNKPjJR+VvwBJeppTPIuHLaNHKStJh7
WuYGB2AlFagrhgB3a7WPktibWheO76Q2DjMu+t1BsP+wGGjfuZjRoBModiDuRyYEz4FVrkv8HYl0
V7yV57LLtfUG79fEwGmXPWTW2LUVjs9l4yDlJGHPs8qm12Wfb3Gobso41Eio1kDIVID+J/bEEeNQ
4/j0zbN5Muqyhw0nEhevnHV2t4WTTNnHBqt47GP77Sdx2W6XJCpmw5EU2W4AznssTL2H0bew1Bzn
kvXTp2xHc6ZuWa9eYJpgsyM3OnIpQjMfYt8N+0/s8eFh4iCUU85hYsNV6OgNur/ZoB0tdQRzGggE
J6kebXZIVZWvg81Mj8q4PJ4XRp+8HuINKwk1HfFfUZCVM0XQAw+fovHcofHsBRSVKX98i4z+ObfV
77mlKs5lVa6Bc2/1uiT9rt8ClTWEj/xw4lptdz7kTXa98baFKLN5VzjqMnawp/9WNBvGXb3sUl93
GeaKzPP5h/7Nw+be7pK1HNl53N6EkrExIEo7+S5HpabZrK4dP6VNf6e259q2AihsEyZs7x2v6wo6
h/ad+7mo9lPqpnwTWn8V9UpCcNGxiugEjQAZSoNHu/dlKm35Nd/du39/99v7QCUe7jd7e998W+Ze
V6OcaGY1bnF3nl+wXtLinByBzcDoE62+9jLnoxukOr9ovRj25u+ZsYqGWeuQ9bev3nJT2CuphAmd
HYQf5g63qhFnJWIoftp8XxBNJUq9K5tKp52ZE5AFr0BVdLNpLPjuMM/2C43UgiCqWcS0H31zbPmQ
7hzOOCXTH+GYhr3ztF9DMNF3u6yENeOoqF/LaldcNWu/cN1I5t4NBKjm7RvO9MIjTientBxnIuCH
k2yybd/QYKnoHdvzWqi2qUqL29sV+BmsnvncJX+rWAsqpJGOgiMywZJdActxzYvYNrwQ0krsImae
zeAtGM3KpcRrumhKU8uho5hjXR9o+OZZW92TbdnRdReG8bKk334bx77Rn2vftw5RrIJZmwamdW/R
Lw8HxgAW4TvckHlF/Myy6YG1NPDKxxtRMFZKr9S1WmKBTAzrjykbU7o4gLxw0rrH/RnLlV0p04Ul
F25OQFNfj91yKou6G7IiXAmwijkuE7HkWxOfYqXoJqdulWRKsuIK0SyEMUMOmpKY2udIPde9OhFL
g+YHR9mUpM/gLOmz176IU4LyEt5COjZHRUOg0+Bb72B/eyS2zkojJWr+RufEv/+1+3/+/PL9f7IX
swQ05WtJmD4dXk960R+0zXbwXH580Qz+YNjadvBaf+Et82Tt4NVkLk8w3m4HR8C4H/iB3mL3fk+N
vRPRlT/mh/SSTpUvYs4oMHU/RbZ7MxCNs9jW/pqB6Uh7bAamD+0s1jwFaR9xA24Ivv2U/mQniMEL
X4JA70jr+ipmaidN7VmPAfF5ei9c6n/iIuePebDE/1GXy60lR8zXvWWTL9yiKTo/9TaVJnbQXYVc
C/6Wss5qBW/T0Vvam/3mQ2bSqM31d9xFHglj9clhJ3DjkAeXs2xyqlZx1H8zSMZTOvkn9J/xFR7n
U4tsADl7kr9/+ebFqzd/Dr27BHwVulxozFWYePf23c+vn72Xg5ndGk5GEsXdnPxh24GKeWdD11tW
wI/D68ldnfZ+XdZXESbK+qB9ow+qrQBM45QiBRrBi6YT/vT2l1cv1ym9Dn98+1c26tOF5Wq0QLUp
mUNBYYQ+oh/LLSc2h5emdTBMkSCKr6JMdORXfWD7kBP1Bks5WdtOjHdEVrfBb1+9YGaL7X57JPgm
rGPtnSFafN+Lpc2aS4kc5WUCKqivR3klVpQNlWzpzR91zMaJ5UTSfNrfqxNUF4kpb41itlwTUttJ
Xy0juYXZWRszZVW8FJEiNXpfir2Wq/HnRn0WqpZSLJRqo45EnzMBMUWthlhLkvx/szyOO7vHRujP
c+wVTuXDDbtBkGqOrIJWIHI5t0obgXpdrlJCsDlWMWTuw1FdewTf/cAUu6ywQKKNSD1HQMpDP2y1
0vJKNMWhXJ1HPRO8ym6SUgNDzWx9mxqhV7IH6/l+sM6ZwKZfkFDxn1W8l3AeRUKs6Gw+HlUcXjiA
djogoNIBOE/O0yJINh0ik3PNZydxpPhb4+jtO3AWxn5zx745+iU4FItR7CgixdbbBXUPAgzAk21Q
jKU06+5epCmn4wcmFWx3M0M6JfQQyRXAR7UqyaHIowZVNoMeX73RjfXLrTVd5fIGFwymergBPz/s
01EWEV1r8shi3/P6n3Te8vzlax77NnbGDAVDu2VPp3w7wm11qM/gXrDHXiH6O/iONeH8XXVO/EyL
4ef0qIK9cTZLBwfhDqPDTudv4fG9nbDztyfHXz2Bm3/nb98d3+w193d3lwi38dV3O8mTRpOXuUPT
btPAykru+YooFk5AhIpAY4QajUd4qzDjCzT1wsw6gSaudO0Gg9rbXRcIyl3CSpSNUrEaacnZrWtZ
OsNTOXc4+oqpriaWMtE4hIU/KAXb2T7WSDureKDLbDbqF9oI96V11tZx6FrUZLrazDjhBxruO563
bbJhs/Y16uwXi65aEswq0uIH+rdpJn6gf2v4ruLgL3KYQDjbAQoDOk52KGQVy/45HI2SnYctoiew
bCTG4ATJBLxcj7FhElaEhrvfRDKbWy5UHYCYuHCgvZrYamX0QWI0T0ZZj6h2sphnCAJkE6gkkg3T
XqhtJLc6+OiJrXcRSd258N3OKLlGHyJj9LLTCd8MR8IpzhIEF8TNMQz3gsUUOnNj4sSZlADnIsDd
RmpyhBXiEFnr9pQm9LSlN7YaH7F2n2u3neryJhd3h3HWX4w853FbsKW2yqtGR/N4//Lw7etfXr53
UuTZ6oSYzhRtokcxnuWP5qFpElwa6zf+Wjx63+VKuO0bM3klrCGGU8q+80qWLtyd8qUvppa9x5ai
9tH9XvRsnkxuRnsroqAxj/rd00hxEe+NlrKyNZewT/q12Bf8uXhEvj/FO3dVR/m8YLneyxdOscEX
cVQcme844UjG/iLbxldZPYgj3lZezj7iu0yaO2GZ88LDnJAICncTe0Gy2XgM7AAsi0UrLmZPAbmu
s1ucilasbutIFhFsbaGBFtisRq/2FRbsPl3Kiztkw7AkcPMSpzMr/cuWlhtlOx+xttAwEo5B2GDi
7KFRXrhD263k7D/fG5yNdNwqdbY6n8UzgRGflpwPOVjGbBWRX+UtU/Oomv5wf9fYb6zODGgz47kE
uldOsbdedXOYziWYQSkoOAdwkBx8rN9wj2WbcXFlAGiZ2w7mFloh3g3d3Os4j8fLYt5G8t/61dJ7
+UT/+dmG9jdFhqvqak1JNHJWy1nDmqXj7S/ZviXkMFyZmgbJ1HBlKoqsVvBedj3RhX46GSajHY6Q
fG33+caIcKclKofq/k3hv6pVgyBAl7YP1DVY06xG+C4K6KvjVexZOfx2bdhtG/rFM49rV0NuN6vR
y1fE1w7DGtbUDafd/hzBtJfreNLdCk9aBEfaPAqT4i2dTDkE/j5x9rqJkhz2gMS8IOYwUpddJKOh
5OINESn5W04zTcNJRkj6dw3LSgRjfUDSln6R+cjLb+gl8ZC8KyyHq4GgV5snJm5If43j3SYmWkbH
UPNg0wwGjTo+m062VuiTAmMI6tABFxt+DQ33tm7VmFEMZk1LNbu22J9FtPDNEzFUtldp/xaIW8qY
0HbyJbigWIabbr8S6S0siWstiws/vSIVwr/9Fv+IqO0IT7nzb7/Vv1369/XDh/yX/pX/yu+vd+/f
33+w9wi/9+jNo38LHv7b7/BvAVVdEPzb/6b/nPUfTvrpVQu6gt9g/R89eFC//ntfP7j/8H5p/fd3
93f/Ldj91/r/5v++++LF2+dH//nuJes5n2x99wUx9b5Q8zEQWpi3AxItT9P0fC/4U/B8lCyIzEXP
JvOzWTYd9mIq+JrYmkmetoOfXh2RdEHNoVW+JD5A6m28IPpNf1g8ghRMtP4gXMwH29+E5jUo4EF4
MUwvoXIIzfXzQcjx3A+EezLB3VnUTEbbeS8ZpQd7aIT1u0+8SXwnSl/6iFsAIqqjg3BI7YaB6IRx
5dJuonI+v0a5IGjDx/Zme/vktP3l7mDvwd63j7e3p8kkHbW/3Pt6r7//gJ5HCGf25X5y//79Pj1y
Evkv00fptykex4s5ff3m5NtHyX16pIODPj5Mdnf78rTf/vLB4NveAC3DBo6/3r+f0ONJ0sfTw/sP
TugpO29/eX9w8u3DXXAFX92cZFfb+fCfdEa2TzgZ6Da9waeTrH99M05mp8NJe/fxgADX3nswvdrZ
az14GOTXOYnf24thcxu8bLotL5qH6WmWBj+/ar7PTrJ51syTSb4Nn9fBY6S2hip70m9fJLMI0Igf
97JRNtNnNnNDz3Iu3/SH+XSUXLcHBP3Hp8mUu39M7NHpZFtifPXY6+TxNOmDu2rv7U6vgr1vqJCd
yXyejdt79JrEbGKrpCNAOq6OhxckfkxCAGsc2jlRsvPrx/NsSvP/5zbTtPbDxxjO9uWMxoP/FOMN
zvZuACVAM23vPaJhGOh5hYKcOrpxJ07Lx/OeJBfVSWPO1S6paHCyoNlNbpx5TIgp1bk7kybOZUJ9
zghYftUWagukysN5XDe+FraUN3JgZfzYmfX+VHCnMrQv9/f3T+4/rC54dbzeIsnwZkl/uMjbgKlZ
7EdYa6r0uLeY5dQkp3UhZGBEHU7OCOfmxVDaZxkxdCtmux8XBVvT2ZCW7fqmgh4MlvXg+nJvb0+g
cZkiJ0SbjiCn6T5u+GsHQVvUBzleOKMnrMBNff8mmya94fy6TXvQTFzz16P0cDIlvjZP4UrTBHRp
0RNvFXZ7e7t7n3kVsOFcqD9mckq7cfePdlAdKL4OODEgkZfjGykCVTyK2KEy7AbJeDi6bi+G2+Ns
khHm9tImCdA0rCRv2lc1WDdOhpMbSwweGGIwTq62dUj3d3elaC4yhd1uE44Kat+3nE98bcDof5LU
EKVv6mmSbH1LgXZrd3Grl8z6uW3zdDbsP8Z/aE3GUyjPgSSL8SRvz9IpCbdwu8u2B8N5czycwPBu
/z413NwbzOJYKOSupTq26wcyY+7rZhXRu8Pyf+Msv1DcfaeH4Oy+PTSC3eCB4kaxUI9X0I9ixzwG
Omwz1cIFVpuNjXpJnj4W07ttrD96b+0+SMdFz60Ll/5+I4OaY9/cFBjp7OBRMiX+wvx4/JlAAzoz
ICG/fTbskxTOYzhrzvsWMb+mhr7d8IyitubInLHNGNamo0iAI4+jdDCX9m/uDGOXKOydEHFOuKWZ
EMpg7qHKl3u9/Qf7fQH12XBqMXY4wTi3eYsUSEFT+bo4/fB4H2hC/9stAYzx1TslHtzfe7BfRpnL
M9pbvOwp7dRi99BQWtm5P9L+/YTmIt+IinofHyR7g72BfvTr7Sf7ew929dOl9+l+//7+3jfcI3Xm
gjY7j5fcSYV0sx+C9xov5BRNevP8pjolQzaZaLaIAMyvLc48AJyclVciU1lmVJ3O0jqS/4kEnlfI
4jToD9PTM8Gkh/u71Q3uTo0Gsy2Tox622caqzf/dxgsMt08cd3a6kjD9qpOKB29msqsAhuXhN49A
N799dHEZF2NotzEIhBFzRzM7PUmi3Sb+r/XIKR20zoo9jXkHzPJtsqtrOATT5km/dIA90gNMAf71
g4szfznc2oP5jU+ZnRGBja0fTu2Rhnu94eB6WwUm/ridTvo1p5iY16XzmztSSueYYLypHCqrSDI6
HaWnNJpbmdFi9YNHekrhgN3kyN37lscxmDFMQLUZnapnvW31ySg5SUfrx3TfnJVghXKfnfBBy90+
0lV06gTSS2XVHtUzIj57zO0gN9pGbHyLCm3EnhCULKRM5f+D7wujgvv6FsxXfCONrmxnKQu0+jva
/nKeJTkhuxHVBog+93jGW0SRXvbfo/L5IlLIJpiK0xXSl1eCKH4JTx8UW8whn8WshUS6fKaVJfd3
a2llMcFWOrPiAoazXScifNkfzuioKHOyLW50psyYzEboxXc7qpj4bkc1KBD1VZ+SzqCw+O5s78l3
kFOf/OnLbx89fPCY6uApKGlCqBhKQ6Qc9g9C+hs+YVXzdyK4sCXq9hxKEXg79YiDzw/CbBI+eUEv
TjJi277bkaL19bir8AlcJPL1JW1UvicazuKW8nma53yr8ORQf60vj4uI8ImT8nl98XO+tQ+f6O39
n5Lx9DGbe8Pa5Zae2BIcExklE62p79yK3+0QuPkHlsbAVlY9fKILZj9jeRhR7CqAIQmf/DxB1th+
0YGtpqPS0ioWh9wQqnw/n4RBNumNhr1zeXOoVy1RTDClZ2+w7hgZMtzQhTtUQUcg4HeQ5J5siQbx
4Ff8C/oGzUSFqOId9z3friAlBtofXphXJO+V0LkMDDv/2WLyJrvEzN8vJgExdPVLXC4/4IDAUsm4
BwjG3FKfjYKBH9SlyQ0Cz1GN0J9OWF0gRjQmvURwCXvlJJihs2wxMoveCp7L4htDspaiXtSnpqh0
XBrMenyrGy31/mKYnAI++EsiPIk1eUBSbTab+0hN8C+vA86rMGCiRcgjXMM2KPMuH8nhk2c8J7Wl
yRUGbPgUXM6IwOYK1EYeMGVoorx52YRJB6xlYSJ9mBLJLcyHADqOHFkElyTin7doigwiGvoTTd2x
ArhiEPLYVKhs5yds6TfrawNpggxa1Ia6g0jwapj7TfoZoi2ughFrEmRTyc8n9cXo7DU4rZ/599n9
J+9TcAwMGdqJ9+0nlqCffDfns+K7+Qw/nxwC/1Ii3vQbz0d09p6mM/v8nqN52McXBOfhKJfnHbSx
Y9rD2cPDRscYNb/BX+5Xhrpjx1oe9WuElwDzu4LC5PN0arGzipm9bHp9hNiEjRE1RO00YhD56bVF
Sg8WdERzq1o4fBJNMl6u63ROu4Q+lwasP6h/oTyfhajxoVhH0PS0/HQyhryYOGuxUZ/1hX7cQonS
K+xhPqBR6yU/yhBLNZlvtYOi4+NJpbF+1luMCQtxhf1ylOLn99ev+lFjOJ7+QDu3Ebe4JHp6Na7p
6bsd7kV7ZNUjh40/CDnWE8NJ2wrZEGFKBy7fo1sC4zJSDBreiVzNThSWq3FYQw6ZVBH2j9PxCdQo
GTa+HoZPgmTAnqOy+VvOWWvRpXazvZ3YjfQmGafFpqOJ2Qex67CPbxdzmntun18TO6lZ9uy76nbk
IdgdCdC+h0tHdVd+XoQ2vFsdThd83aejNdFsZQoNYmurt+D2KEv6MOsQlgZHKB8GbFmy5kwUJHhm
I3ixGaeEzm7jsBnOinaCiKNME8LJrga9Lw6b6SI/S5FlWmqVgrA5hxLHfvAthmEyR4fJf1JZEuRx
8I1yycBQWGKrRwB6YBcS7uUtTF9wDu78ezoaXfNPHmstxmJFsFI62e+zK/foMQSTQYZvtbvsiZLO
z4tVhsOvw6qC+78zVqGBbJpOvofHOLE+BbpckliXXbbwMWrsnMj3nUazMR3l+oTj5S19D/R5AwQ0
4gkzl2Igdxvu8RhPZodsQ+TJAsXC+Mh6lAVqaUWoqljRBu0qDfZJECXELhIWDRdjnHwTNuiXCNxa
jC/ZiYFPZ4RWpxmIoJPjphnkw1MblxvpbngS0f4Pz+hlb7Top/1YeTJCaGqVxHeJUDaDt4bSU7O6
GJNkRNMX2G2a9Tqd9GbXU2JTHnvDO0/Taa7Br4lOI1LHYjJC21RKLLAQU380orJ5Og++f//2r4cv
33ffvX/7w6vXLw8Idc9bwVvaE1OsDwGMxtTLsvMhEfX51ZzBJMciDYJ3HIcghzuPjqEVvFGfjbN0
Jmm1+JhiQkHLAuUo7bbp6jPhUKBZ0Hc5Bs1hYIDjU/+kv4b2O4QfoFxB+FeeqgKA0sFK0Lj1XBUo
Phf4OSerpSz9k9NVlMPcdbFycx+iwJZhDF+kJ4uVXCE1+SPNeSPGkMrixxrGsMpgW7qnlQ2FY+71
u+H41Hx8NT51JBt7T1lcVG2qsDdEt8x51ozOl6QEdg8K2Bl17pPvRMdKvL45LqChIA5LXrvtQlsX
Wi5ZWLD3HEXDMGSKNazjYPm18PHhQCYBZ8w+y+DjcIAgA6XWzDF2MUzkGLQNe+0LVpp75rCmPzqJ
utfSWPgEx5qkGUIEUBIP5YSNtLcYORc5dl3CqQjSqcdf2sHZsfAK1BNx3q5H2ESWmTAOfa9eFNxE
HSfBgenofL0YwoJE/Q0K13C2EZ0yseL2Hge4IJghyToNCnlIBuxRM9TwEuYYd6UqwR2z4/KLHo+0
DlW+cXHN4soK1HnWv0Bukn6bxOZkCubXDC0Pon8/fPsmtuhkxU21BahZOm2DMBhU9CDc2/XRpnGD
PcShIsbX6gV1w1HJ24HNRgHa0To7yagkcjDsjK+38/liMICdrETtawedm7DHLmIhFFFB0kGkhG1e
Y3YNRXICNuO3r8Pl8XK5bIBO6vjthErMRQ1IZfvWKk3EtuOZTtxiDpyB5tsYmn7xOYJafvSndAaF
glzv4jg0bRBu5C7+MHoxWwlX61ZAHHAg1JROcuIGjaqDXRYR3jGvxSgXN34TMdgxDa9j8URhu0b/
UcFWZsoBBLA6G1K5n9+/9ne/T+ecMUrOEmCjT+v2vt1v7T36prXb2tsNirCYwvJAwr2/z8Ez6EQh
OYaYo/BJRTn25NU7dgRFouZMQos4kxEqRtv/LBM2gLPDDuet4DvQjiemy+/YB+mJ1XoRPeQBSCke
hi1iRsOJZwPcLrDXeMBBfopmnVYR2xykSFs+THuLWeotIo3whRo6tUqn2UpiuxH1r6zCBSwSr7tz
IMNzFDej6sHgYgDXnNTtxwf26xQMaDYYyOQBbUQ0HbJfLq0EAYZZVSTbNowfgx7r067pClWHeb4A
u0iVBHxfyVD7QxLs5gpEBFzi/niOqmiEv4awwMU80aJlfwPNAX5JlC84YqfgiSwH59VJSmjw//2/
/m+n57a/7jK1NctzBF+GFad+ZR3E0UfXzTC+IbtoGy9EEraIOJc64QgbRKNOZiSSrehMvoInlzgV
5XH+snF9jmJ4pyMfgfAOL3pRA7ME53iUOoq0Our82vQm4WYNX8K7WGa7Iw8IJcI5ZIIEvib56tP8
1tOZ+YoIym74D7WNp6mNjicZoMH4YTjDebwxVUS0GmQvQ+w+3ErMN0QKeCy3kukQLjZ3xwoTIG3T
jmzsKp8gp5M7sbKVZjfkaDfEIDRZwaBPWWzRHU2nQSSOcswTIvaBSWwiro6OayLuSVKhAgFRjfYw
nQ/al6dtLtjeb+22s+xkc6R4bvxlNwEkD6pwsKpvSvwW79qcejveHb82XTFOzrDJpn9msyjwvY9m
11tMwOabW+xfsb+tIo9oR6HK23i9/kLcn52yGBXXApdbbYFXJM4kmzJ/9w+nO31lPmVmVMWXHWl9
DWu1emml9ypbpdyHy121H+4+fLiCVG3c0ydTpw2xh3v5HBv+PckGtPQRh0g5uTbUHQxGOCZuA3Sd
GHopFsafxPGuBtaMm91wXb7+5utvPn1dtKtP5SXeZxztHaPbvDM49HSlUheJEUqT3EHVHTaA2tHQ
WaVe/89FMhrOr4uLiE17/i+paLKblDr+8cX23u43u9MKt5Oc3gGSyWm5/tup2rxUeWKxSgs/gRXX
7sbZZDjPZiShyo+7aXZqGpSMBjDswV8wu8S22lZvFSlWbk1p/nPszcNsssnelGKffW/m3OyGe/Ob
b7/59lfQTOnq99mb2tkd9ub84tfvS+310/ZlGeXXHbPSj90t5jxNRqPKGTtYzEm4rrxW1Kq8T6+G
+bzuw3Q4yubV1mHSUnkr4b8rr6Gmv+2k34w6GVz6naiTdreemPyKVumXYik3Ds5PHvPPQKqkm89B
qn568T3uloKIFQagUOYNqwglglJ+Z9Fwg/UmwQdd3JnjqpvZyovPQxYGclZoFQqThG0l5F59wrdz
OeQNvorU60xzmxhBOzCBiu0r/Re3AtEQJSRA54iWzyMJkhEkLqqOC0io3/iC7/PqRM/V3NSamtZp
Ro1t6l10o4fWdHXDdTYV+mpRdqfbGq3bUjvGENrD+quXl2zr9yY4w2Xyqssm0xybwF8koy6XNhg1
WcBWJ0RI6oNwN0SehIOQzr+Qb3zoVasqNEz6OwgHr5EDb+uXC5VOhN1HbQSX2fuG/qwUFWrugtAU
Y6teutvL9kbOg/knIVkr2BWAIP86ti0Kso28Rjr0rDU3JASvEfRLLgpoRTfGg796lpNO9ZU6c44u
lresdUuX6nSpzvr1QgCIOs34EdJsSW4fJAkn8KcYQJO24ygobG6maUaEhHbnaQpdKSB4gPQAPJg1
6s6Swejm02M57zeZmj/2tprDWraSNXvD3IxZqB2dIOm6WTKVNxF0iObFK5WmPDk1xe1qhdrpPdTp
3bf4vykmGgvpTZniPLVG1XehQkImHRrEtsRiQSwWVwskQK+nS+ZcQXKXbDIYnraux6NVbJ72JIqp
vDtG8CfDQAWcAh1aSeJV6T9B9AX9t3uBHM/W5Cvtx2XGy9QTF83wify9jRN7LnkYUZ8vk6azlOjG
isXWYfdsna4UL1G6CCxgXGHtCXgWnwgh4vWdaNEulVyLTXsPHuz+ZuyhWSfkmtH9FD55nZ36myv/
JDTTK6k8H4VPfuHfwdHrwyAS/UxTZcFmkPFVTg6r9sdyI4DsAaDMYEM03FVcw0LebXcV18PF8uZB
lFzCuLxZmBA2g1arVb3Fr9AqiYnu2Bn4CyD2MOngJ7mq8WnQeleAwirh6Jdb2z/kq5zb7qlvMwks
3Diw92YCMVzO/5UphJHmmVDc7gsCdJIqsJ7iS/5fhullQADlgOj9YI07U00rhJBoQ0cxyk5vqUkH
CMcmZWPTPmSGH/iNWJ+65qhsH7Fha/Z4cRr0D8tbGiossLBfKuZXPlOv5layszY0Mf0Mdsvs0WEM
umuNEIwv16cbL7uuPuv9cuoMj9S15w7Go9LHjBMQrPAm4gjfM7YhkCtk0KGmqpJ3VLmlBsV8SoqZ
ZWH1OLT5TmptiuHXAYsrhu8KEz58+4nFGHtBIvZ4hUUylRBzZCvzsVd9+ORNJk1fp/NW8I7v6n3A
smjmjqeG5OyzvaHAN/gHMUgTYsaqg30S1Tr2PC7syu7vijsSQ1IRJi5Palr2MIDTEC5tXfJsQG6s
2Qqz8kiXrB+cpLRDxcZH3BGETsTl5ZOjzBh5YGhsyzBPiOTXeEmVHaR+hr+SeEYJEkGWMp0T2vQz
ZqKuGR+ajqDdTyHP55pmwlyBTb2VVWivXFyzIWcKJV5oZ0ldIrDz2XwNJWK1uOKDFFCb+sSHz0gt
QcvObX3B5/nVnLOyYG3FK67uKOq7Ey5svanyj4wXPElDDent91n/2hLE2sAMTnCBR7vl4ALWbrVu
MIN5eCvp1iHUUe+ino71xWi1rbAhaHIx3eJIazBpaoGLosOb34RPXhDmg+p9osPiShr8h6ih68ce
SFnORpzP8aPmQMIfrPuTCgZgV6zEALj4KQqg3EoEkCGXDfjPUhJzsMlyNQuapXzRKpZfLBYe8lea
GnRS3w2f5OfD6Xc7Q7HmgryYIT4VpxiAoeAMjocNTn3cZ6XCT8WWlCrOhrXm6jS0bGTn86w3Zyvy
zLhkTW/hik3Ft4NBKFZOaf9J8GwEuye2XBoMbDbp3M6No+Ja46gJrRO/BZHBDIjuGbMpJgxtxyka
nbHxfOiTbUuADSM9tTMQG7eTJz+/efGWjf3nmQh5s3HbmMebpp/L+2IPsoH3N+k4NE3ecW8JKgJB
PFSEme2ofntpkxJ9LHSd7dAKajOxNrC8E0KvRGZsF8Hl1+xDuBaXa3RNqLOhfC8+cR5WYQSDLoe/
LV81sM+cL4ZLaQlvXxaf1XbMiC/1MrYYiB39IgfebTL2S2GnNpMSZWyFDoLDaPJSiW9mne7hp+TK
sOo1UJEcAbcpnEKN/2C2QZVNhJKJj3Zh6djFR9REEmc4dylsoRdZjMdVmzsZWS7fyuoDgSYxVwWr
s2M4m0DrxOFdL2DFW3JTZbYpXoM3OWeFcBxa+rPkUipgb/lIUBVQuTuxup/1fuBx1gm4X0+vbhWL
tZEfV8jIj0pNbGBAZJxIV0v3RoFig1Pfjs5Zt1hIwmjWYRRvggjcq1ogFnrGO7V/lmHjc8o1XNj9
mBUE4k7t5GdgmZ2WBrMhwgQ0Pr1Jg7g8cflZ3sSVRa5Xd1SENt0QPGbm2Nvr1SEyGPbMrEOtTXqF
K60KCnItlqeqSW/kpcAJJIPoXWEpJrAN24Cbiri9Esf9oV+O1mwHU7Q6BfZz2mSdLkfQ6YVqtq5z
RMoQE4dfr1/KNsSrhiTbvMbzatd6XrkUvF6f6NCdrFBAlg4jUXcMOev9qgMLViVPEPGisAALdgJj
laIS4crTDtJf+MRk3CJArDI0XHEOrro8SVbMlFubhtXzdA0tMzLQ9GK9PujO/BfVQjhpEyXhnTz+
OoHDsGaipBz5oXWEvzb9veCnWxQ/xHzdiTWs8ZifTkfXps+3f7mVJxS5nINW2X35Xd6bDae0IPD+
hsZ42JuHj7dGUATigmoxGjWDn+yvwyP7E2EogP7mmQMXIY0RwuU83iJem/DuD0h+1A8OngSrokYM
+7EpnOacVgKlD2kgk9MoD54+5Szxs5TZjWin86fvnoSN453TJnJQPAmim/BPYTvkiC1hM/wOv0dz
/HyCn6f42Qgb9PO/Fhm/b+D9l/e/fRwuO73j2PZO60G9/yFijpnebiVM+QaLiRx5Vl4ekhBzMp9I
Gm0d+YirDtkpGizXiNPNaUaZ4ONHmsRjRAqeI3EV/kuvInVFJ/6MyvzpT4H73JonrI2tfw37GnDU
0IUE4fc/Hx29fRMGT2tbaPP6xI85Ht88yM6LNUIs0WvkRB4E0SS5GJ4m82wGC+yphGMqOh/m4grE
M7qaI+V3cpkM4S1TqdbiKzgG1Tx+LB3OZ4v0MScC77E7ZISs4Rx4mLr+IjtHg3f7t7MDDpToGuzh
cOyD0L9+9qYt+2XYwyRHMAbZ0uLDSQ53ywTZ7IhRVRnJ4Y4zYqNQQpJ64bp+bsVVHKUkR7PfBwLL
mKNFWtFMlUAF9iFiDODNnSO/L5fpIOTAcRhj6e1mgN/2Y6c2Z022X8UHQHdLFBqvRcLOAJdRoPSA
LT8RVX02p11DNCBFkp6kj0NREotIDygEItsyEfmQM5YNDsLHxUcknKX3u+479hwrv9Qo1/peEuJm
uclJ+vxsOOpHdEBxjQHNKI9iHSiOB/swP0yVqXwPAhvtNpEkNZ2czs/MuBlHGY0sZNKrtPc8I6li
0o9YkwWYeMjlIjp9GSAH8QgNUa+zlCTGFEOQtPQG+pIpmio+Df7+PJsiOc8fbuYtOpGGBP4PE2QT
5ZEtkVw4zf9OmyuEysym49EjkZMQQ8FRhER4Pp+N7j1nQAHnhYBovyRECVlwqcbj8gsztFCGFpY6
p7UhaB7JFWwUxaCONS2MiHrtP9zd1cnz/luNrHHAx0VEkGkG2KeP/T0r459VkVYWkzqZ6YK/yfqp
DiOPEDRW68L85dTBAtTJdYWejUbv9WYEL5N+X5qd8eCXW5Y2O4NExEU7sLlQdDnygHElaFANvGSK
IfQU9QFjcE8AMDBeEV5ZEyA8x1LmteyNUmTqFqDPW90z7qV7JvmR/NWoaYjZnKZ2+i2J9NTng11d
ndIBlEyHEfF8Zxmt4GJGJy6Ih3sKYRmEKg9S2gcRF7oxVTSRUpurUW+bpIun0dwspSNbDx7hnOR4
cjocXEcyiDY7xNAmS/tLe9QAqW+Wj3UD9+3oTE6kxyuOg1mL8BxUEn9xwkkEPruqU07n3prOspMR
0ktS0c5x3PpHNpzILsW9zYyEwUl6GUgSLSrOWSb53A05LVYY3LMpnDj7WDTFwlN9+j3ltY91k2hO
pv5jF+doeV+A5YkuMDLD/Vw8ZhaCgzjGlfW+QA9q7IEeePnRhx6zhOEvcXaDqcPFchTKZcyCFeaE
KCnwSA5s7gNdE0Gf8YmvjugAbNqSMf+iZwTwmE5fsDV0Err5HJOTfMvuXeLxZ9eyFbMZ7b4o/LLI
REHzobG8TAizTpi4tJQTxXIwggMV79zWFWpeyR7EvOkEOj0d0RnGGfeuGAFOYkaqNW1zDAC9MHIa
Z2YyX9V43gJvChZqvo1VP7E3FfPYUjrnpZS1YYniwA/9s7KGuWCWCva2l9CpuiAniIEr+RhIGhf7
EyavcxgZwFQerMdhXCAiUc9plDWDKZBBUXVqDq0WM8/9BfHOUdIMznmdODM8uEJCx4TwMOmcHzeD
jLHdxW9pthlcFHvvHPTabf0xb3Uw7tlj+trKCSP4FN/eK5bhHL2iTI96Mn9oK94g6zM9EG2fR1Th
WHaQM4oT2hhY4Pg25OoIqI6dxQdX/kQzDsvoL+SwmUaHTXBoZpnOldPA4oF1x9WBLpwqHGJm6OSm
g9r44gsaJeeip9eGD7sQYUWaovdG2ehtD6cb27v2VReFIGY9zM+z0Q/DKz41tQnAfHKhkkZ1uLSu
znjbdpSP/REUNVXFHEuj+A/eoh2cSG/4azS5sP3nNUBsBihQ0EXw/FphiT9yMEDxqoRKtkCx1v4n
BhfsJiNZu46mlUZqEsRP6HRU708srjVKIjTuiKZf3rIp0fFx7GEBCTKYJB0Oh+k8OmxZJ/JOqHla
8i7IAXd4rMeLTOQPdN5dxa0hLdXsx6OfXlM7P7XEOKxr6spAj1vjZBpB9FWQ/X29RusPNzSs1lmS
R8S/PNW1VC6PDuJCcy0UzND6xh9uuLtlo0k/+/SHb1y1dhw+wUujsfm7OSRFJCixUG6zCmtiGzJP
0AUpqgGSy8zVwfXchSJ19lS4OUyVeOaWaE/o6XFQqnUQdFqtVn5cRatlRUAHbVW0+cnyGmCawj+/
PAI+7NDDDl8c8jgOVxeyCSm5IB3oiIEcl5jH8ALz/6mlSShZvjfU6jEjswbclAfjKxy5e0Q4m8fM
Y7Dhj2yJ0sz8wM08Q+GpVHPhT+TdzzUTadKR8Zin3G+Zl48/ebzKcIcI8tYPlUtyhS/5nrbGdDgm
p0glzKvGKFc68Gz0Z9XDDMYA7pxPbvrvU0aoFyRSRPT0VYB7L1qJ7HWGBHCqJwIahdtEekuAs0B1
YMYqrFXrLsH4KrKknKqPHVERG+HwSLc+cRLX8ozuHxeF0B7o/xfnrYS1Bk+Dhqd3PEF8M+sdINnG
JV6faiIbgaQUPW9pW6DLWiSsNCfhwjdooc82G0+D6LyFZOv0arfSWHYePmHbJ9zSQ71omiNSVpmD
LUjN/eEGrS61wt+xONp5ARq5bTjg/Y7UsCJXg9w4Lwn/5nTu8DE+MjbeRgbXnSmBlH2S3OEJd8JD
Wg2wedctEwTxaWnsHsDaNPI070VUHjYasZ0BsGvYH+F40ZbfQLjPXe8Z7LCjFqwa4CuAA5hact5Y
FWbI6BZAtqZmrQsQXKNs86Lcp3KCQfa92EA0g7//4Sab4FAIdmjMDKzl320pE9mW0w1T0bcn/yDG
QjiAHGNSSz8xHfX4wxPlD4kXRtrlZclkrEm9FfWt9ejSXg/IIOTsizq0nhfH3OLfy2GwwycwIPzD
zdmSrefczxc4tC6WrqND6eCiZedA1P6q08DwVtGDVsC8wGBmZVYQIvdB4INmJninnKlBPxZQvrgi
YdRFPdMOa/tmLTHq4Yru15MhY3nnuGAwSQhRhgFGjFyCVyLSVW+zZMp46JY0pFSUyXHsNciXL25b
f+dbGyC0+VqzWmn/734zdrG9pqxzUN4O7nGDtlyLLQ+XpWZgtulNDHabMi2FNx2gOOFNYSLnczpY
SnCPOucWfy5iRani1d+ZzMimYgmgq/tqGQB9LMrQS9a56igm1vIwdEY9axmbTnfm3yWaLvRL59YF
mrGj5CRqaI1G/FiFLj4cgby2taX2FVG7xs7xu53kiQswVli5nVZo6x9u6M+SSSYaEnWfpa7uJFjH
cWtrwC1TdllqR6fydwlh2qfSdB5LYnFESkX5eV+/SDtziSofLzFveMXg2kB/faGnFY6akGiVwWz5
HAtv67Q4o7WfDNmg/Snmw/pO/1RC7q8AR5N3ItWU4cnyJI2RS4M7JH7S65OBJajy3cnsSWimiLCr
fxe5xRIf7kkgA2sItHoQPgirxq1sK3yNsDemqYbRDtDpgnsHApL8MspuUDUTsr7MampJR8MlVJAD
59cULo67MALM9USjX2Gsak0VxQzLR3wZMXmv1PdSFZaiaPrCSt2SLS92eNVg2Qwesr6ywo5r9gzY
OKiXg1wDCS9mNVgAxBdqmBeF/5ktgjO45S78lCePrZX6Ik8l3Kd8N7xsK4CvUjK5vkyun+JsVZbN
sn0ug/z2sGD55Oi+OVfaWwx3WbC5aFo3QBh7anaFRDP4xmrUN2aDLaR8EZ/BA/l+IeI9n03YZeNC
w/TFwp0gv9n5WyfZ/ucx/rO7/e291vbxV+0POx92doYtOJxHC4IJWrQxNoEXi4IhG9O3RYuDiUU7
f5MIh0+5hTj60OlQm8n2oN06vvfh+GPnbx922k+//JAf34uj9of+vfhpRCUPv4qf/mFnaEc5lh7H
nb1jZtgv09nzBPfdEBs7+8fQuY4791k2DCWEXRjLywfHes4VN78fdu79YcdeZzl6l8XjqlCBU4Wg
nSK7iBqiNzk9B+6pbW6TYgkMUeebzXotU/R3R3/ZMXmA/nAzX4bHf7cpD2r09oVvCBvPfDr6szvE
Svxn54hP2ABoNWyKCc3T4EYPejyK+r/YBtyD7oPHJg8N7ZjRCObHxlckkIC3YncjeT9YTWhALGmm
6AXGIy4zd9s4FrBFA46GQm9eLCWTxTD0zBWb803kQN5bOct1hqqyMhTXPrYPXPo4NNEFF9shtTki
6zvPEUmETF/MrLa6BIG9LwS2glhAbzb/GLoAGBUCVGd4/NhFtgKyLLlL2pt2gOgTcmIVeMXcXWjh
7grADBKDsn/nyrQNRi1Y8i5D+NI9/TD5MDliU2X2UDK24MYhN3dj6YBDdiwLgXit4NU8eP7jszd/
fnnIFmpt9aK3peCbxPeMbAK/mPbx8++gHaNWJgaRLePvyQIvjKlwHIoXi+8KqvHvPdcaOSWZGjlN
Ou7uJhuGXj5ZoUN78OUm2tS4FXcaXTFMMdsqmikbX81SDnJRNPR3DSqqzjQoYB1qTFqik5RJ3yRt
YV3gac2oyKvvhQv2Ek79fSMa8nfeL4xtO8QRThCB9Of3r55n4yl1OJnTRIfENe4AV/9e7A3GGudI
rRCHz3PG1mgI7e1LoRJy5DW+WlxBFJhQxjFLLAXTPY2tXp8YMuvwVlEWcooBnLngp6d6S97HEoY0
DJZ/RESKSjLSVKWj30wuqkpEdipw3vKFbBoOEf4C79H7RCT8qa9UEflgAnZ66grwwT1rYUiNlXTn
brP9UrNerj7j+ZwzDZG++qo7vo6XbfvKtOzMet2Q/l6fyUF8HTQtw1+dbbIqRcMTEKOp6rGsAsIR
q0QMAs2k4ZDcUeOUyAIVu/MwbZDbDtAGcXRgInD0S7i0XjAq0/zdmQ9JdLR+g4zHMKyoYkxHGM0w
Xla0LaWWTFYkNNbTxiRrGI1fjPy1sV4LFAVCYa8lmXC+sFeOISctAa6bb7QJ4KOjlx2oI81C+qt1
12yoIGkK8j4y/pihkSvNkOpmTFWV+jsoR03GviyIsWg54tTMeJ8E5q1D+FEDwqXpXdVXCp9VQIW5
gwGrbavhjhjCbrFHpd1GcQA40qrbBX/w0oL8Xe/iHHL3jzXk7v/H3r8tN3JkbaLgf82niILURSAF
gCCZByVSlJrKpEos5WknKalqU2wwCATIEAEECgHwUEyajY3Z7Ju527ZtbC7mHeZyzOZyHqWfZNa3
1nIP9ziAYEqqv3um1P1XEhEefvbl6/gtZZtB8ZQUGROYG9rpU4dfsyFUHKQPiyzhyUszonvSnfBZ
+lUWKHeKQEwjRzlRdZCwVyJXVRFZVUW0XFUR+aqKqpMWPehssA/lPRtUJ3kfMUL1fmOlDUW9lZue
F8Cp1OQR5Xdm2pQpmKdKL80D/M8dhxM23ceIRJxCfah/eC9FKXVnlVMS05Abvz9EzpY4MEkHl55V
24wkR7vnzBZmyhwWa4l1dFjZhNVqbNq4JyAPxWkTw/Aq2wNa3Lt1DdCj82/dsE/uVj+arFh6SJA0
q5PuHi4z5XaVIzeAS2FVN4Z13Wav5WuhcvrneHBqZfu+qH7xpq/eegPDL3pvzTJx1bUv+FzN69cN
f82Yz859paSEjmjdNlFkt/n7jK8ulMzablW0/SLz8KLPOSbP/XieL33H3vHYB/sD9X4vGB7NLokH
MsW2dDxgBzEbduvTz9pXo/hrtt0jlQr2Ev2u2S9MnGrD6j5q8tJELTcY9uYN/JtFWZTnbwdlMu+J
S+/LuXjm4dGFE+sIUTWGQTs02IA0e6FQQhqGnJfQ8gUhE5SqG96JfKajobRYPmkIu+Bf9dSAe8bA
16JRo6QgKWfB4do8n+4IxKSWZ9cHyrnlWGVFSSqeverpwNhL9O/2mDa086UCi4n+zckqVWLY0iWU
LWiWsRnc2mjo8t2lKkcozDjdR081Q1oasd8N42dyl+2KbCtqcIuV+QRtwqiPrgpaojI50HWsX6rY
+YNVOktOT8FjRLwsqp0rCs4UrpLnIUQ9r2e0CZx5m8Dv2cBVFKTRYoJnISQGo6LwwQe1KMz9DCYQ
61MwvS9si4xmUfjeVv9qVOIXaxxhZf8wBMenkTJZDEfFW8t2ZlXfBvzbLVY+BT9EN2lTsmTQv+/3
35pfnFhmGs5IlkOapywh9YeDA+QNU60MX0vYSpxEzwFnMBkV2wFDtkImRNUsXzSdLKT8gmt/vfvW
ZHmJkEkxRKhjO+Dk4vHcILggypQzhbtj4/l3ATkwtPysfTNQjI6dzXsWrpwWVs2h3celnkBMYBwH
1FlfA9HrI5dRwSEftTWMnU3GEnSVsj+jYVCMs67BQKs1Mttm3lZY+9oWM7kGhUq/adsXPZOG9Qiw
kPwn2yjsr0zp4H6FjAv4BP8ef9OW9Mr8GZ407k4yC8wlj2Ex0/fE+s3m8ifrEfmvadi/UCcA27D8
kIQm8rdElMHVPW2b/LbEKpk/2SJoXwjrZEPUKieJBvdGZ73HaTCP5jQgDQweGP65dlG7M3fc3FqX
dWIuebwON5os5qVLnPASq4a0GZxaFwqsbOKAGTaCU/UxcMLVlcYnbRPHnZWykd2WkaVi92l1s88z
re41JrHsUzd2SXpR0ENn9ZlXf57R8xfBI377ouw7UQxXfnkgr50FPM0437IN//ntdWb69/im9RJu
TPDBxYhecNnVi83atf504CqO1SjBvl6H4pQjTjZddZVhs7fmsM459Hi+YfjW0afVR80gbuS9etgb
Z5QeQet8XHTHARwaHbK5BoN8U+LJJnQXhj11wVE/idrXvt+FetUFqM05BCcFFzr2mGGp4s4Afmg6
0zJFBSRzp0bXB83I+LlTaEghUz//RJYv5VwAZCp8J6SUTXdgXSfK3UMqnZmtu95SX2Zjp/r8Nr47
Nl/suB7ML3y/35roXmweSqNJHRlNaibZj1bUndoPvPvGfeFRKc9dJUrvcv0x0xgKplI+6BtB02yy
w4hpNHuD2M0+VIgRX0zd0h46V1AKLO8UNzuZQVxhjIOag4nXJLmyicSgSB+kmvjPN8XVwWrk8AIH
gxQEap6qacq3dSnFZkeNeZIUsisV8DCtafzI3wp0erMB/CypLFGpa6FSUGVF2WkHqk40hum2gCQ6
sPoP8up5VuLVI4SLAQkBqsEKMlgwx5yBkc6QJJRue14/LrXU5YyzeBqOeKet3UcuiMFLoM/XM+st
JA+OUWIGus+bPPiCfiEoYnpDkqiliXwt9IvxF77sQTyXtHvw4WXvu/29168grICCwgmlN0tJwDs6
4nSsxEyDfyXeFn8arxEqoVkBLzfA9x+zwydn02IB0f2cudnc9zaRGUOabHyFf75W++FX+OdrieEw
GTro0/ez+BKOy7LDgJqIp/9VS3zjdYGZJu4D/4WCL80f/9Upknpf2Q3MX3pN2z9Ne96HFttZUrE9
4PPx4PSeztoSqfuN7SVzMWaS919hH+am+urqqk3iGpO+wWk7mZ3xPG9sbm0/1ion0Xw4iq9782S6
2eFqNS8eFt/+dTZKTsMRWggDtn9Ak5sMaPNH7bN28OOBLBmSZJ4lM445N1n+eCiTIb3SFn9dpHOe
bpkrYWdRSpMv8we/XmmN0hhPTPanaS9NZKoO9F/6jB9JQxjXNJzPkhG3lGbVuy0Np1UtBelocYbf
V8kMMdOLCV3egxb7Y6cMqKwN4Unc78UDWX76F1+R2Id/Pnva2SbpZN7Z3N7uPMefl4PT7pebm18+
R7IOSQmNcFBG8kNAO51fiJIwZ2gD8b17JS7sldjbK3oeS/YHynGGZd4ZI4jyG7LQklKF95RTJUNL
c50sY6C6PfOHdIOfpzKrN1QH3vxd/5XsM/LuKpYYBnr8MzN9cgdxRadJMtJWR9GcZGpiKgb3DScr
yQNyKIsSlg2tUlOW3FefyWxiZscSK0OmuDImmz79KOxLlHF2pvHpDq+4+E045ua/xUVMu+Hvu2+4
H5/xdMoydH+ZBMxkdQM+zviJGnunN92ANguuuwHxQXh+CfN8+2xOZeGZ2cEzTTKw2elwH+5eOLfA
93uv3xfugBprHd6H+HuuyWg5f4G96nE3DKMIoaoCOstfhH0xkBp1GG3y4RDJs9QM3xBEhDBFPl26
SyuuFWw7umMVyms9lZboJF4AwyqBfxC09H1iSW6C/TevTjcOf3p1Cl1Lu1ZK1msmNT3RYJJFND29
Mxx2z3gr5LAZ0JVDF+1P8SBKmsH3i9GiGexOkXri8KcvxIEomUXUQZsakt3zhMLbBPU6F8wi0Hwg
GfeCtlSflTmSBXrifihdz5HkmvZpXaDjr6Loghi1w2RKi8no9EGdS7b1O2zXRjs4VGDgmeaHjRhE
inPJ0mKgcWnNIce1Hye0VnE/JlKf5a3ffb/fZSci5bngH4tsAMRkEQ0lpovuAXVcqU2G19kUhuOp
P42DyRSZoyfRzRfNYHx9HbwJUWw+zaa2GUzxFTRpmDn6fT5a6PxP+/PgfRT2k/6FdN0l8LW9ayKk
MZw2Q/qZ9mchiUZOEUxLM7g6j2lIDN6QcmaiMXuQ0UIBocMkihG/KWUmR+ENp8x+P4uGdDh1eGYB
aGXtVEmvXGJd81lssKovnC0Hjs1x8lLMKlUMAsTskgROSETM6GpdCs8mjbmUpLY7ufF4+mim97ND
R5rCRAzitA8I4aZHC5t5Yts29W21n3zBGQwmie5tbYFW3iRBlucGPS48TRgjh855OEBnieQ4zrYi
prAGzKoN8EuENZ9Rs3q7N233+YuSz5xr0P0qe3z0ed2CiKqZ47ikori8Iudx1Ud6++U/ksclHxH/
4ZTN9qvVNpZ8Q9yR/UZ9xS6im7T+pm1Pc08Zq7RR+j1fRrYOYsOS6WIkV/Qc2RJwL5fNizByzofh
iK+uaHJG++Ucf06SScv8LKvC3oVuLbD68v2FGuRXKD9YAjQ/ZtEoCtPIluzPYnBezv3H3y8GdGn0
I+/5saMZE4NtTol1YDS29XTmmcWl71BGs8aWFaVMcRFYeNnXV44qtqaUuJZpv2jWOFA8rxZWpTC9
BuZOVh46+foFnUdoi4n04dzS5a+RdBLL/fkt/3tXlpElhfrq4g56GA7x/yY4EQ2N/L6rnagmRsEC
Vdc1Y1gGQVy7ywG8SpHpORRhJwbg5VzsmwoTyDNQmj0HAHvKdH9twxGNf2OZjt3xapyYAEIf39CM
T8ATsBDfQEmKNq2iyXVBVJRDR9d5lwN91fTkDtZnfgycPbkcQxZ+zgZOVm109wyVd0CJ9+bScfIO
rBzopZgX7hvuSfFYTqKrGvZu9oRO2qVYTc6hcBjCInvDIs0r/Xe7w+ddgSOKddIh6bEc49RBI+8x
f4pP38STeLwYB/YBsavLqxQHWK5RlL6m3rNoMpM6/mL/yklTehmmfSYOxAfy2W8CKYhYQuQIPPwJ
nEPcGsbBn4NhSKxEetOoNVS39wXagUDTA6uIBr4Dy2hEnK3Oltd5p/w8wYvDxJZ1y7m1Y3aEaLnT
kz151u6YipdP5KY/kbYNe1Y5dUHFQQVxpg3l3QpZH2insAjHGzfxduzntwkvU50JYiLGK1tLo3zf
Jqts1juNdrPYy76d4NyPYqqgs20Bwkozu4hgC9WEK2flsDLomAt08doD/OESLOrYB45gUWcGiPaL
DiL47//b/x5kgXqK+Jw3iJ68ChF19vnt+K7N4Qu4KuCA+FLuhEDEl0yAgnmXdbXKVIZe7MTQRDRQ
NyEvqDOq7IAv3KOkntLi7fieCBexdxz2wY+7ZojSVp2PjmjOA+Izr87pFDZM5c7VSr0v3qxCFpFP
s8kERvS0g7zvGbNmgtOtrFkTVyu94VSc1pZTYdz1AF74vi1e65nXvtMP9usN5xx/mQH2Oi5W4pvA
ny4DtwIcseA2FcGt1IVmYBAJPWvKCw+DEBlLcf1nCtqj+bHrj8a3heUMjhtlGEfuVe6EKpwbJsyk
P6Zq8w+/sfTC2noqGI4c4eCbikpNz9uA3/6ZBMV67Rs+9+u5S632dV1PGltnLQVYN/7fB21rTsWQ
p+U347QdD/hynBocr8vqy3FqLUT3kpvcbLE2qnHvdNyfR85hyy4zXDtrOTdWsjubz+LEtV0mCOwy
otP03NnMyajxqYtFknE1IV8ym8mDJlIctHVLfJYFJ1Z310Cd5iYOh4MDrkt5U8Ue22w0rAvCJdvr
tDLTqfsaL+OkPU758n72+M6h/KWXFoaSB7WouiWMmk4pQf0ePwwfup2xIKM0s5RB8RaNhkK+TSBe
odBgMeMkYGLNa0sfrRVd2gIQ2pK+3APZtyrF/JM1hnt3i8tyu95BfGXcirK0eKfc3dcpu16BxPim
RUQ5UFcH+Cw9fjAOm/pWulcnVeoNTwngS0bJB+pYE+CyxMVez2chddU4+RXwyOqmBHsjLKVKBmie
pHgghVDv1BUtrfPDEiAyZLIPIKYRx8wmPEurPCd7h4Br1BrT8D9lnaNbd9rO+BGx6zUaLr1fpe/O
LeD1H0/Lup+/DEqA0ZxF0I95kjNwRUCSLdtCDCWZXHNoH3e+azrROHa4T9kKYpS1LVoHAY3pzVDW
Y1znortwQ31jB8vxFqPqsoDBOq5uYCHy1Leiy7Jp0xgEnnSaJjmLfCZnuWvOT83RuNFbo9e0SqI7
gRxSs38XPsWGGTUtXcZpDO9hpPvoyo2XPZQ8GPax8c4qPOjxVusSD9QMii5X+efgWQ0jZ7phfxrI
XU3tLFV0zQa8Q8y7Hz2tPqmlfrTu5NfgEsBWWWw1OHbIL61DMx1lfKW4rLwIiipJfqm4evzWZBZq
OBCU1sFGy0jGILcGfqJvTdYe970JyrGufx61dElKUY3hkPyH6jA8f6VPVGa8KPcU1EF4uWvcOXM9
B19ISc5C45dxd6yW0hwz5eXkpZbMHAy9suYxeuhTdi/DS9MpKnteOH/j9l329dWIP6tyYmw6Esfn
9Sxpit+/8sPDQXE2V0CFfJQ5KkowsQpLMm+SFCTv1vdpzH3S9s7sp7H6BvdGOQezGRt2/5uTWEBv
rdD2mS81JUjRRdqjEZIrsZsduOlltTs8ujo68/3gncuJmJKxZP9w2J9TYknAjphrI7sb4oHofDP6
poVc3fgtXW2oohnIVVIgXDYqRC+YIvVy7ppy4iV3ht5ACi1bQsJoN3UazvVURsdsb8y95elhl9xN
lVQif2GVEIni9VVKI5oqRmeXWgWBKF5zhu3waEOj/OpzyhIlaJhWq27DUhLgXI9lh7xwWfpnW/jq
O29vOqlpctAk2a610EXqvGn2oIYL/QVhQRlyCG/ImkMIGcPY3+YN3xsOSQYYpDm/4XFnoIqlrnJO
fh4bwsTOVoo2QucIGCrzRPRT8TzHO7opgQySlgX6kQxBmbj1TVDfn1tYFEelh9gO5CLRMJDJPB6x
ck/CSaANRKr5qN3wIX/MPACnm86CDrwZbN7nIOiNuhBi5OVVchZ2eikKPFCzF/SrMmMC3uUji1i6
k3jH2gqBPj54kXSIfmf7ytGMDBRfAgtQaHlgIRW/AOy/AP8P2mra9jFvMtjSCbuQD8SjW1ifeE7k
0mBvKCLthOrabLSnRI6g+6hvN+7adJnFc4movQvq/AMmAb43v6ndNcTFryul6K+7z28HbUm09w3G
wn8eTY5ZZxsc0aZQde0xXyn0SA/ucU3j1U20ZmHsJ6hahmAymuAX4AVjKIAAEkwjHqR3KaulB21E
kDPQVBZ6a2bMvsrw6WxArp1Ynrkcgp0fN1TcGpy7QfEw/cihTF5ij1sbgmDyFZkkxDa4STy4pHSt
ZGeLD6/UQzKbu7lhjaVHbSa4R51jjSAc5iHYFGLJp2JMIxJA+CCcSjB3XCq2DMfZ3ejSf+klPeQk
HNNwRudUM37w3NHmt8TqZJ8Lcw6bgQJ1GgxJIPHIdwKa/QBUHZ4KJ/y4BHtN7ybfDJDBSZvoRC1X
RJHIMYj1qYn0OKlIgemzfcwz5jULpTiSSK/Hmgwu44RESEjxJ2e29ZSFpls1L+7BjFD93VFE4h4E
pz8f9WBgecpHJsgFfreysMG6zTDfWN5Pdv/DJwX1pq1M3NY08fzSEdnKVhiW22Uk7dR+Z3C0y/sN
9qy831ll3PH66SicALk7xa9Q3ZQaS8dhK199HFmr7/ff5rouaqwp7aarZDaoFZYgnmAQ8E3rJ+Mp
mISdGqChl051PFnWuZO7tZKEjty//VfLZ1b4PhTtAQEgn/TXTCe4tN33+8QI3aynXPPyOfWqXX1e
2cJqOwyMD5wHiSgQH76exON+Uxa+iFis0DhsDrIv7bZmYCID+5J/6wPAlMTeoPSH6JLaBzQIS68A
BXkFVzsOl85wQWwoV5DBjfgVwbHUqybzNNVJsCE1xZzPdDxzjqZd221ZZS/N+eaXyG6aX/nc6JdT
L7/wSnuxKjXyPGwZ2f9rFwF8FQJoFMbuDrk3v3o00pvJBFl9EM5ah+iEDzE01l15BusqBTJdu6Z6
l6WYSK4xamM8BVKkajSESLFLMEl8yaRh4QpcAcl4X3FcELvyeuCqTq7M/yZgsMdfIF1mreWiqf63
1sfW5/wY+geTs2d7SyKBpzgGyLnQniRXIqldnaOHdeduTonMifbGqmiISDTQL4QotbZqIonYD1go
u0X6TPRanAHoVLF03QzshdHV15byimqaqJzqqF3qIY94A5KIbzc8P3VpgjxRRAf3EbGEMT3rhfR9
507MdmUSkpMOIyflmQX2UDh5cZyDEiOmzXCKVjrDDLJJaSWMSWvcgGmDnllNqtGIyRLIK1OdrzMz
i+TaQR3ZFlgCgHMVp16STfW7F8b9G/FEwsS2XS7W3RUiccbVsqY/k3lMU0v+pvEgh5VbylsLiqV4
3+ACEvdtx61ecnaeKrBpw+u36sySa80TGHIasCnnpF1VED1RQVQGtUEUioiXxLltsN3bCGHUjI8M
825Kd5XFmDeAhcSPxkNNw9dbzEagvZLKdafW4xu3BmkCOaSBloKsxdWfAmyeJyQCsAldW4b2D0nK
aqV0oXQ3OeW8qYKPFYK78O3p10DzZdUBCeeeN4JoInYcIsGioDlNJERKqhb5RomHU/grqSEDz9R0
stFVQPuD5NhIEBNdHNBm8Cacn5NMcE0djRWppRk8aZi0MBa+MgPzfNh6TZPR6KThZsn6E/FkYuxy
wHM1vsMyEwzbOS3hJJxnJp/galmHChl4fGXEnd1QOYkZ4RhK0gaSeDE8C+NJuwSmo+Tr2ouH4M24
LM9DDms7r8XL1GJ69zIM8TyhMWhYgYCuZAG/ma+Seyk+bK1n3POTT16ScnjZH6Gr9TXyQltYicuy
7ovgtFo/dppfk9dUaV45toK+AIF2G6o4VvJTUH/xaxaxF6q8WrCOCcAIhrfqBgsWgfCI/w1Y16TK
7jtwZAtVaeEvu93//OfA+QU7khYT5RVnJXAKZIkJMoBayeSZV0ycrq4kyuklTN5GjX3jxCyXDKLr
Jpm6fGiOKT8HpEXvH2SrtRQ2yuSSfFFE0TmdHShoVTWMjksXoJYnYvUtXIs4X5nrRDOw9mIp6VTu
XkpZuYrkUt8q8G5wKs0AihsxfnUE+4TwpO4G33549/PB3ofe3tvdb1/vvdq5YTyjc7rtWi22DDTa
BgapPUciJWY6OLyvnctaNSCWNSTm43QUlaJr6GCDxXQprIZcbtplL7FTSYYUUydDZZjWfSQbJ50s
3N5OjAMXLUsJkEnOfj5ol8Q5XBY9OVVKKAUhkox6F14mIgSx0ZZuC4J7pRAsrz+/nad1LWsn5PPb
SwOspDkp7SJVadCcIr4CDXUpO8B9KYdmNSW0O/rTT71FNKE8xcuVwJnwGDJ4GkdbHzIeDFwJiJ2u
xnxxXA5MOa8H+kISgxe24LsfTO+1lPdtGbpKq6yz7KrOveW/XPgeNWMLZk+5TdvyPHRBwWRNMobd
NXa7aYKlLPmqlRysD0hZBiAOosmAqst0CI870+sXY+JS40lrnky7j6FS8JRFpqU63fhhyrkpDb6H
EX/nCbHe/QviFiMJjDVRVVQ+pacJaA2LRxiUmN/CIfhalk4Y8yOnx6Cafd1Fetl/dwnVygUyZpqQ
3WamsjAQMzL0ksVYFUvJg5aho+lh09BGWQ05Brp7lwKKq7Ah7AKmo1gq1AamRAdH4+AJ0hvG6jFM
g59UP+Bcsvo9cBdTrzoaQ5czuGiJ64+3V6DbxJzxxGYOw5/WoVfR6eIs6xH/rBqq/RCb7KWQrexT
j46VV1ClQ0JHvksgoWXVye8VwGfK0n2albxo5FKWLJNADSuxgS5sgCZm+RZODpTmDwTA/M5cvyiS
S2K9KgBlUNpv3iEXCliq2ZMi5mBFJoe5NZbTbRiI+mKKox8GRKsW86gBVndF21jZyDnTRNNNXMPG
Tmw3RugbKHL7ncbK/DJhc2cIbbvDecJ2+gCrWD4TeOnkyG69KAkvhQPRBSsfLtShQsAwT8/EPFYp
L0ih72mKi7FFmA5OEKljH1lRwvAr9KmCbZbCddLr/fEZqw0hl+3OiX+hDR2xp/pvWaMBJgKLxD1z
wGNXHQqWbDEb3Xk6iTOWagBj6SK/LRmmZePoWt/78OHdB6mYn93BcH2Swey/p/WW19jDPRF5qEQW
XPe97PMUCkq4GN1S9RzNo+o7jQv7mOXdmEQ1quIgMv5cyPwORA+0cp5ccalWzW/ldTy5AArv7Zlo
CnsjPOBQn2+IOm7ww40mF+BO5gvwQy0QzuIw9x4ADwGet1iL/iKIxwgk1+ejuTQdj8/SHv0yn7ld
pGEPSRA4Dfvgl2o/Iq4M5324GI1aTADM61+cjDgnxocaysdBV30Q9JE7XTyvTMVyMyunVjoAM1uP
2AROIHzyy4Rj1zbgSSehU6lSAlvsLlvqOi+xZov9ZfKe/7ZLT3+bstmicL4jhdwQhmQUhROia/WM
3hhHi0ZXKI4+dfqOWj6EV/LRLLzKf4FH7lD99l/zuAxxTdXTjecLHCD/7Mngi/PmolvnKz5g0ijU
Em4cF1zpmZJM3j7e5/yNcV/iMuYD7YQ89Jt0fXbS/oxOEC2WBOVZKiShHTXEXXR5V25MJ2cv4K74
9HFTXFGyT0txaVekLycvlhLHao0DBH+5WQ8YGkDc9TP3KYfxuBAMuKzsBTcqT76L2dm8OqfcYsq5
jLSuFR1WMON/sk0WQTqHA03fTszLGIGpaHo4aHPuqkG9plhmwwLhn1nCz3FE9QLJt43ebRjGg4i/
BOQCbEhuCqRE6FKDdyWA27P2r2kyqTu+XX/i9KAY0gCpeRHITacb3ef18UT07w8P3/N6cSLT+SKt
8JIpMkef7BezGkegbOPFEg/BLNOfRORCCcqMApRm3wT1Q4eVksgudRpM47OJ4DNlboN4BpfYcq9B
5/J+tfd673CvoKfaEBalhGksV4ux/HYI1r1MJ0rCGL8TnWhB8ZkgCwJt9RV0nz7Su8q9G0buNSJy
qUy8E1SLykZz6gP6lya2sfgXmsyGsZbgX6G/LU6QffLukjZoPIgYlqn49K8/L8uHoyT6IZolJ2Ki
bMRWK/DCmujLVQGXRazVS8tHlaS3N9kbLk16Yj99Az0nMfyShgx7LhiKMrWji0BcSEJ82f71qudA
Y1vpO3M2yLBqPWH0edH3IfG6o7UtVSGYwmVqhE/rQXE41R3IypaqMUTm9OBOef79BDRl9qFP8MaU
ntGeG9K2QyUPP3GVe/O+XVv1+miIb4eK9ZCtFhSadaj+NQThEgr+ToPVfZptt2C+doeKbAuCybA7
CKdzNfv4BM7Ib0tNPkv4kppJcxeE2sbKgtkSBoadR1O2asTDm/obkyOvZxppMuPSDLYkONE3o2TZ
H1LimMS/uiwzKd329fSyv7JZ8IUkk7CAYrn8tp/iNMtGMEa7vzTgD9Ks6/rNRFPHw07Nr9mpOjaw
dtlrJqmpmspSx5FbMg/cNfzcio48YTykYRb7NFfqSlYE0EdfWM+1Vey2CN6MZhJqUP80q+2qCyC7
Y0NarGVxFD/PknmksytuI868fbK7+W9LDooDLZPyneOn7B1njjxeepjXVshOopPC45azmie1+Vu9
JMTyM/wHeYUl4kvfampEK8l9dAYnEQY6vInmjdqLZUN/nZz94QMfJWffTHY42feLEqs0UG+0/yYe
Bo+k7+hBf5aMRgBg3LG/vo/is/N5yciGyl97SIOWyc48CeGaFvGVUBOWXLEiFU7nipjlQJKTzZMs
tiqly4N6z8jks6jF0VSp+EjV9UsxbcIT0E0JbBAepcYrZA8BHANTqOoOaBrgaLCkWXHuRZqs1HyL
pRhxHmpgOFJDJYl97z/KDHy8IfNZyzR3Rox6iexJRoqSv1mD6uRQWj2x0ZpEJbS5vOR8LC9Op4eY
wv4sns6/pr+YpaF/z+fj0ddr//Hv/4r/kSy/wa417enNH9UGUIefPn7M/9J/uX8fbz3rbP9Hh/5n
e+vx5lM83+xsbW//R9D5V0zAAj55QfD/r+tfq9XWfHyYVgbWzBsjqFueCyoXcE84+vJDtYsMPHyZ
jBYkB64dRH0iJ9A8ppBb/a9B6qJJf3YzxQXESuTvotkkArtHFV1EgJIH6C4DML8+6B3svfywd9j7
Ye/vzTUlgeeCJMvOJRxsyVpOINNkNV8yOBo8HeMJLk+G82X3y/aaOM8TO0fNnkXRxWbw5+DlKFxQ
Z+u7E+iNpnG/sfaayPAkjbrBm/3DNcyT5nUQBaP5hbwL5m8ip0TQT81PDNj8naTmr1lk/qKWxERg
H8Rj+3KxiAdrazwLPKbkbBZOz2/aQ54tk2NC5q4Z7E9IyosHh/CLW1t7tXu423u1/wHR+CmxDZfx
LJm0cfHVaEbxlsk4w9rReu0dHu6//ctB77v913vyyRR+lcw/mKqaCK53FhLfHe4e7t37kd0r9MXL
3Zff72UdK/2gH9L9RWX33r7svf+w993+38BV0MJ2Lze7tbU3uwc/4MEj/a+2ttYDx8FRJzqd7Q+v
E+hJ19Y+C14lc2wHNAW/JBGscTmGcu2mvFnpDrI7J2RAI4RwcjI2uRkjGGJMXAumjDfl+93D7+Es
WJeL2pGEFLwcy1FrFt8imrNNtyht99LXHD/RH8XEA/Wkh2XFDCJ9dUUzTtZS3Y+Us7gseQ/uIau/
sfb+wzssuJ5KHnttGk8EKTgfd5M99fzsaXHXDt79+OHlXu/w7+/3TMKRIPgsQ5Kiyfapkmoy65KO
9WIC8PPW13n07C8UOxuuY2KOcTABu1mS7eC2Zpqix4eMCIN0BKfRCJKTRQm0Hid1xeQNODSiqXjf
zeDNDefoawbnMYjlTcNA4NQMdr7X7D3tcsBbCaR+HSiTqeRhMBD4WUtZshW3reUtiRstt1L/8cPr
fGUC8NN9UGWSn65usICagSJ9cm6MfAN2kNrIKg04aYWGAM83DkQWyp+mShDL8q3l0rJQlSXt5ZvL
fcR6dttq1oDFAH/A5EMVrNNlJymbtzntLYWo9WfO5PB4wE7mpmSZbU6YrEYvt4CtdXmNBvHe5gZQ
6Pt6SVaYrCWLRP6AvmdJB3SSNswccZYUezQXWZ4CEGfbZoaevvrSfEffvOdv7LgiJ5UAyV2nmk0g
aydL+PKAduLraBCYzcyrtMGJK5CzwtT8GTEUE5UxVfINUwu1j5RPBhYizTBD6E8vRZeSwfj+ffqd
YGxlndx39qm0nw06vn8zltcnY545+WQqKufUMg/sLH8TSLrLQq25bAZllKdQ62v7jZ6ifKVuwoSs
s8srffPqWwYOKa/RzyBj6lxe44ETtr6eBrl7pNBElidi9fl9SaeReFE/o4Qkp6FqSUZ/s39wQGxk
7827V3vCGCiyGue4bNqUlWtra4NoGHDYT9f1MI0n8zo44Db+p96wBaMrOlu5suCO2/ifx/VG+zy6
Pupudo71A6O9Nvxq7tNba4Kp0ZwxbnM32GxmTx0GCDfFmnt/fyYZahwA5hc82zTp/Wg2l2irCH6p
uC4eCRs4iOkumQOUCLqXfjhZ5/gzg7fFETkp54vbf++1xnuBbyukJJL4xJrwUPqDI7xuevNRatbs
rulXgVuDq1AuTj8cmYRcXTDXkk3hTOYCCbUKteBK5GqUK40HpiafTWX37NzHekbyvcgXE2Z16XBn
STLvDdmDuAeW3jz/x4Kkn/mNCWuUx17tfoeSSUzcWnb1CzFytr3mWolRK2oLJxO60vp0NNClEMyk
D6taGI2w1v/a0Zj8G4Xh0F0ZRynj86EY3VjE1swGWpa6qt0wM1Ld2Gpj55OeG7q//zh3Av39azQa
3Uh5pxbnT0UmR47O/GFUMMuuTeKZ78Z5csVM0E/BwTmiMHLv9QSnPVPP0XFVCa3KLeD2MUVGpQUv
1W3NAJzZ3WVCE3vnYOPp+VPOZDLmIXnnwJNWbv0jSd8s0qh3I9yuu3fVqaHLma9r1jKYr1uofnkX
5fRiJgZKEi5r2slkMe9Rj0AktzqcR8FwHbRBo2F8Xb0/eQUsephtTIlWmo70mb/cY5L1uJdO5DOd
kNkCfQBCaU1jmO3DrSdMv/jy6mmf6fF2x63YRP1hGc0VwRdmvXHstZ9y82ap73K3in7iXyk1IYc2
GSVjk+XuZXfX2wc2yN2cCxvkXjKrLGlrOS/ovaxsRrFNUJ09iK6IbkiRJ6DrwywUvsax8LmZYOyg
yruVe2XubmdK3kZXgclVWdiGAhyYwdQ6B4OjkHg8hor5WLQ1w9wW0GizbSX7x6lU0QP96atpqHyR
3jgAgWWEsuZCBVrqW15EAybLC1lMwOWvBR6wjG4VMQOWl3IxAcuHlr1Utq6E4rsXlu7wPLXEHvrM
8R741P9UJ8r7sScqUbMVoUIu1XtmmmROutIwnoOwvNFH3byb01sap2zu8ApZRUS526aV23rytE5f
UAuIjCdWlVi8MwQ6eDgKoputi7oY3ulpOIx6p08f62dUrWVyVf1YF1+drts18SGExDSf6XvFz4f2
vJ7pSRuFEXBpfggXUDtPpvYh+FSM0vkwjNMo+AAHwXEkfpP+1OETjrGDxp6oxoKRXklAFVuB3iPB
YmIVqu2aNyuOXveLYNg2A3cG58xqJH9ZwnP/JHHfPm2i8Hmt9gdOVx9cJIeQDkw4u86XmaP5rLgN
h20z7mxcR6No4g3ouGzWUEl03Y+mc88+ACUCPV4+igOvf6brJLVoZ6CV9Ecq3miDb2BQFusNNaIr
18MZBLApcbk6+/0FvIQHMt2AKIINhy0CQAyhE0vVZF3UZSbiCcMPMeJ1+r4ZDOL+vBHw1/x6gmq7
HmnKH+asbfrfo+mxuzfpielwmnW4GbgbbooNBawev6vLxoREg93W5nG32IE2taP3KWDtbu9sRUfy
HX0GdzU5ydq3q3B0ofJWao1z2r1arfZ3gBBBOzSZk2BJDAJmieaKLSEsaDS4dzBv3BgDSDqS+cv8
q8xRwDjoG7x0zR7ZYG64PfOhzFn2KeJP3XqZGttbqYm4g6wqt7GcqcFfVWkT1Wh7v9O1YropEz2O
ZmdRzwgBdQFCprXJ5vo7eHMwyowBvZY9KAeAwZfrmH5JZkx8EGPD8syLMw7waL25hk8PKsG3gshZ
98/BReVWx65hx0jYJIkMRFP8Ub9s2FLRKB66h+jSHCE2lHqHi2rSl34j+Um5bGq7jfKTBNcNaJrM
KNjkyya7wuk2JsHommE3Pbtko/RUF1U9thS3A/gDvx7wupz+gGgkfbFTW8yHrS+JYhFRHJ77jbBV
e4fNuG32QBmeZ/UTu3QGLX0dpbLH+k1+loodbQb+hzoH4eSmPpVDEiOvnQNrZikKPjzKztBxo9ht
93WbljWazYHnlRNiGv7BK6t7+eLn6qOz6Fc5SudZpSJZrVijCBdN1NDI34ioztBCbxXssfxxSk8d
3wN1Hj29CVjNEajiLw3qp9EQfItpXzIko0twHGjYkwk5jQMEqRlZHVdLyFcQwueFuEFpZ7kG51Th
hXvgXO2dOdQok83QZ8Fme6u91RWNLlL0FvSP7eBbHgIDarA6/SqUPNrdjY2gju831bEsnpskx3E/
HBE5ehGANeoTuZ23nTb3h0aneRDRQY48F19iaF5p8LU0mb1kh12a6puUQ/cXc9sNBPdlLSxwfUIx
ytMFFVHD4b103hZ05K6wqVwerqYV1nJbHrVJ3naQP5uynUFljp51j9f8gs68ozzLWA65qmcb6cBs
ICYnhhtyeCDW7UxCgUhjGm/3jJKCjABaGo+ruWkvOv8+dzYy/gOQNnNP2TcezbjMHafUK9rMeGYf
4809QiFtibjfu5rRbVOXr5LTX7UPCbycL0gsn6V1Q5/pB6R5LtsAYh6LkBc7EBuVjx1PlUWCL3Kb
fuoFNxDRjOkyPW3ix7vezx/evX399+Cj/KLrfvfQ/Dj88OPbl82gkzztdBrZBULvhgOuZUjbsHa1
CklnOj5YjKd1Gl6TXjVp9gfRZL6zha9T2um9MO3H8Q5viIYZv8FI5P7KAsjMgajkCI9CLOimOYsv
id3mDlMV2CoAt5GFfmF3k+8SpTngr8IbxGXZzVR2bSJuK3/Z+5fKfZuNasidpKX7rXzPle47K9A6
l4y/03LXMrqi8ypopbmZfUmjU8AvG9/WtXOoa8Qknl2E6lRyfT07jMvn6mHztHSOCjPB3cGsSe6B
mi8OU806agZC6unYiezOItQR066GPjibiDe4nbI9xoymNyehNElDMjyp8vjiKueAqUnODDNFeu3l
Z8n2wEgmGQ7lTnDr8Cpd4iAsH6EDKGP371aUK+w0S8fKiB8+rkO0k2lulBBD9+OmLpuZXJGF+Opp
FCQW+XC5vELchMhxdk64PH5k85KJdQ8ScezwMymneBKXT4CdhKwKnQLqeMnw5fp3IPYCWAz4HoMe
g/3hkDqCdkl+27nLQpXnrmfMhyPpqnLanxhT8EjfHh+5Cmjc01SvzKrzuTxwCtJd0fBYNncdfwem
LffK4WGaUDw5K+AzJZNkNg5H8T+jnuj8Z6O6U8CjCasIDzKqxu8l9zJ/Sczj2vvXe3/rvX/34ZC6
vL31uNOx5vpC9xcZTVrffE5s5tMv2532Zmcdjnnrhgdz33S5xvV2sDsYCI+KEoLvNEkCWNHGbDyX
ixPTrYyoyXYMp1dFEOVvJllxADImU2RApu0Rj5jujcL0vI0MxSJss9fnIIlSWOBHSXIRjOKLKDhP
0vlRF1UfH23gUByjUuP4yc0hOm46BR3B+WVdGqSOBhhdunvoU0tGwd3WF3qsOKxuWvd0zYuCik+/
1PeziFguBDrMav/tKGz9c7f1vx7rv53W8y/areNH4G2bwcLZbIsC3ys0HZlFnfrqXOQbKtOo/3J0
RPWFreFu67tu+/iLX44/Hv23je43n/2SHn/RqHd/GXzR+Aao0fT7UeObz9EiIJPb+95wxoXhSNOy
mk2e3SYvXJMda6lH4/bZLFlMU19fPqzdyjeG87+7xbd3t+JATfd5d529z2d1u0upTJ0r1et+JvO9
vrHeuKsZdsJs2JyqTJst2dmm4JFHMIggMZU4zs482xEM28L+eRfRDScZh33AOR+X2+tBfXurBSMV
Q+P/EEEbtH75mJ7jN0CRgl22zAWspW3SRv7rz4fis86aopu/NmSYQT0aT+c3G4sJ+8FmTA68oNFw
xeajpQPmitkM2eof325v3dFgLoqa8drltt2cF54oRv2pCUm8EJwE1oNCYbFVUsvj2pq/4Z05u9zG
tPkzBhSDy20zVep8yX5yMNWoO3AzUH6Q6YCEG4TFqYTXcBqsh4vBOoLI43GjrX5M3BrsoVPV0HFt
1C6sO1QROptixpncuM47DM6z0sQrolNud9hF0ZgznujCvF0USz12SnnmAqOcBnSIo5g+2jz2lYSY
gNRVa6UlJiq1IXB9JMHt1IJHQb0FqwMeNYL/EjxuNPy7m6YXmTTodEoTckroaa3AY6y6H+njEo5G
54ZeZnpNsXLUfwJDyxYMhEQMomv9+/BmKo/zeoMwTUv3JZMCUROUaNg52aK5mg5fH7i+X98E77CP
xlGIoFQaH+9d0drQBUtyH9BRM/0NwmuigiIzO9PaMyQdX40uOcqNpqg2Gr8bm6AXHzW71oOqiS8X
JCYB3j1dL/Z2waWx/kvtq6+Pv/icFr73/fdv3hRK1486m8e/DD5u0cpvE1tN/zyh359bH0F7z/qi
4AfdANZ/ltjG0xHiAoQwImL2h2wGo9kM+/1IzgGgdcq1eBk7ihVjsFVw1zK5Teuf1rS+XZlPo38P
1/tcueRocJlMe2V4ii6mobhJMaV6VS9yGxVjMLg7dE+i6rsua/sYzZ7psugIjMrNbDrWlpkL2Ru7
dVrKBu4RlBjFh0Qh5nUqqvKM78oEZhstdbwR0YdfBR08p7++Doj7qx6M7UU38Ou2MP2dFlVQ86yZ
dXuem0F25J0pe1gLYTBhyAdHCGRd7NG1IeT87JrtWETf7GyID5cwAYbkNonc0RzYT48LZg4+DLrO
86XrnPV8/XZ+t26Myd9/333zxggrGpOmgD8r//dZMGJHVfm8bgGD+LdG/jXs8WlH13N0SYu1zcHs
JYpOk9Yd1XjmxOZvf+uZJjNmmL8zvTZWqEEd4prsENdoVHLNYJlvt+4+5xQfZ5Ubw7SCPKGo2NkR
Wy1xFzehDAHuw2YQtc/aAdqWphmgN7VOAjiW/hMItD0p5qpKfHvLPUqSZcUKmysvPNCd2msd3242
t2U6MNFZR3Qhlu1BE2azrv1fxyCJu17vBqfEZ2E0ayXmHmlCTD65nk50vam0lNJMnnKKHM7JGdZk
CQXRe+A8xOmQtKDZ9+INVJ8YmYItStKsZqn12kJxGgEv5LJZ4RbXbyeYhsECKU5wmvjOwETcmkbW
uREII1kzXDkS8DHH67Zuu8Z7BDGtg0/ohV0S3aLclFd1eaM6H8YSVbe54sWRtrFqT7gee5S4EnZf
4kpsHSwIZt1S/z7/uEvqcbezQEGX7rkRhKv2TAUmzQ7MudfoFYmY604rnEHcdMu4AvqqKui4dM7U
La6pbnF29rxoiJVnTvW1Zu4g1hB7c7tOkqIEynrVeruKSUXM8G7atxInwNxJ1LHgM2N+VHpV5Lrv
n1WHUiBLGarzwzNrZTNY0suG5YjcRebiUCU4t4GGq6y8NXPhohOOGAzNfvAjTrX21MqabJ7PBcDU
lm0Ksd4Li8hD0ve+s2Rj+dzfP+8S8mqryx0X7kLmVe6vvdz+9vUDmYbsO8s28ESmvqTHvkbKOykc
l+UfUk27XkEGHrINbyP3OBRE41E8ZhjMedaY+ASX8LCGMtInysjiz685D8hDusQNuIxsByA3Ban1
Pm72IY3keFmVHvH17+YihYj+zLWHf36Cc48FDyj37LmtzRYT9Vq2cDwa4WBxb8wD47N/e3dX5v9j
m3qI8w/fT+WuP66bVr0uHWXK2oS0KF1lMoXfWWftI8MV0c9GvlHXTII2Cs4v6dyxPuvsp/Ml85/O
j6SLx8x3Kem0fT5qPe44DhI5G60zdam1zzJEAzsS1plwxwNfo+pBO1jMh2Yg+7Z1Szxqujitz9Y5
IaGotYlJxS1H/2eqvDOoEc5wuWXTaJNTVBu1jN/xki7SfNfYDQhxCQg+RGQOKqh1paK7huuy5jVl
fD9h7CvWvFa9zaeNarfybIdOV92YWoW/LX8H/B9Dl/8YDKB78H+ePC7g/2zSz3/j//xn4f8U8S9q
erOvcdyyZKYBQ3MF1GDozOOZuDtl2D1ANIgFbphTtCUzYpewkzfbJh0tfxF0Ra1/JZH+iseZBnUH
BoEYGxLF8dckunpEBzeDBigDUKBC5RGMoyi8hCdDM1AUg/U0j2PQDBwIgLoBpscR32oDMXlm04Z1
xfydS3/VdGCWT28YY7meBwlp0gTM+iSvMgQAohtZDNxuBwbKgv/rMoT14uxcLfIW6EIlXdhG4KoA
08XVpNEN8jAZG6bBNVZJ67IFArMNUwYvb8QOSLJYTJLieTuA+UUyaWppNp3O1CAiICxX8SR9EQzD
eLRAxqZkuBaFs1EczfQb8Wy6AIsTIk+PojT+Vvgl8I0uUFI5yhKXMD+ULbU/odwSaCV9Y1jaA/6p
vBhGCZ6JDU4G4VBS0fKONXtV1T51nS/elpgbb5+S9Dubt1hBcEb8QOrts3S0OGtSS8JdzCKaiHDQ
ShdTgSJvmGP4zdrB3oef9l86mDkGw8PFHshC7eRV00aBH7nPDJLHgUYDy+rvDohToLe/cujsZHhd
HXpcG065jFZpIRHC6zzojenR99++C96Efo+cZ9k/we44/GcyCV6eh5NJNHJ6NL6+v0fnp0kLvbCQ
CuEsHEOPl6EpmB69N6++8DplHwfvRwtWWPoF/ffB+1k0jhfjJVHay//L17eXptFkTlTJGfh0PEXL
MkI7otYU/bMQMYvTOAfIYQZ6iFfuEPEgOPwJz/hd1tL8lIN/sRH9AN0afNSi+WXZZtvFK6rPn0fz
1E6jV8z8cNoO59N7l5d70aJu2PWNwj5QR0u69V5feYsrz7JV84rl3krPj6v7pKvTd1dHa8sgPZDj
qlu2LO/xSpch66B56Kz+vGpNzhejRcWaf49X3lnDg6zSc3mthwbvbI+BeFPRY7wKfiLKl/hLLSc2
99r7+YmnIyipu4xYhe4JCfmTlgzEDIuo+IQxCIrDesWv/N0rz+zeNUWyFgcTp0Wt3LQ1Sy6q1gW3
6wd6bcmbdy5LXnq/s+ZnF/1lh6W4V4ag9JOzxMF6Mn36Tl8B/+57ycCe9cm+3M1e5j8IvkN79OKn
xWDx6WvN/UQVUl822MtBtj2JrSJSF5UdeGKSDvHK7b7zTP+0nTW/DS3I2rtJ5g+bXNZ0p+Hkhrli
DlU3nRJ8CjiiyTu3c/l3zlV3GWYgU+eLgQB0FEZ8oK/cSs2zrLL0fKBAPT/sv33lgu6BL+xKGqSm
Zd2gRgbH3gwU+e6bDANPGEnjv0CUygmMFzca1T4Ra3DlbDUHQ+yKeMNZfBmOiG/irJxvia+7SRs1
BgHgLvA4RFLgYWjruUlXlp5buXVxm/gx8XdENuoT+N1LC02VWcRz6sHNkVDSY6GElzeDWTOyinHf
N3LTQ+s3kg7Gc+vChcljgR8M6mfRBBE/N8Rw04ioZUg1nzIYC/uWGww9X6U2F3Eow13w+35oHj+4
wvFNhoDlVKjiFIk3GUpWrm6V0fDY4KUsaUelpPweAgh5PFlENsVoJlD9tvZU5su3R+MqyIVVDZXX
frf2cvdw9/W7v/TMGZ8viFWqX3gqS35nQkvZi/zI1nXMEJ8/7b/a+9A7PISDz5dP2Qn4Mxi1IdES
89We3nS9jI3jBF4K4oieZWs1b20gsvFfYLj1MxIaB401TQ1NDbFe7HfSUVvRDE6+iymw8qC2o/Y4
4kl0eDCXiJNOtfZSoLEdHSaXN5FTUmldZML5nMgn57tytIWFpkrcbIaBg3oWtGwHzqL5mB9OG8FX
qN7XFX+C+nCpGtG1SLw7WGaPsF5zGuEmSb4ahXixwuSVRIo5o7ChYg8P6EJHENFViNlyK51WRcCx
a6bVPNX78+umOoRkPme3NlMMlrEbOIlj7vh0ye3PWjESd5ChRevI4gGpKZ2qfAzX7Z1vXIgZt9o1
wRP7nw/zhTJ6fs1YwvWh2FE37Cg2BJCfPpWskNKXHfmnGRj4tx1TQw9P1OxWsN7N2KvDGl0RlFBm
StbxHM2sp0o2Y+LfARNE/q3nruBERbkBEXrQhszgtOwgYUrAeNRU0Axc2mUOo7vIfG/qCrObgo6g
dGm8Ca7xpxu8Hht85eDgiqsDTKyyUBriJWXnlxt6N9nZBtRefpKNwevsSDi6Y+Oq0g3oEc3OMa/B
mbMGMgzXUah8oqRc65a7WTpJwaPgmTNRf/2593735Q+7f2ENE23cfyyAEQFPV1y5BzeT/nvJLZXW
P1fPqG7wUv74UzP4nE7dnHo7RsSy/PUnybMxNZ/Zr8z3DF2qH9nvOXMS0ka8hcaMlWf8193aXc06
6WaZrqoObVYFz2k3q+lOIpisgq4pq2IcvVPWrjK+TZQuP8EFS/NM9w2R8QQJeUTF2P7rjweHP+8e
vvy+95f/hTanwpTJAZS/mwGSutG+3rmtaQaU1qGCXUHnAfceGt8Gr+PdUgkLRagWXj763FlX4K8h
neupgELd1nQZasYJjlHJZBXQ8M9739bucmFaSvdNDkb25dZEij34yXEQQKcjp8HZ6mVu2nrVNEqh
F0qOyZSYFbOq7lmh53Zx9ciw55zjVSh4937Yl+4feXx0XJhTuMeoq7BtVfxT9HHWaNVR/PWqZZp5
CMFSEQIeIbK7M4QVL1Ki7l1fyFFHI5GQQIu6bM5JQwMptG4E50xoeyqkcstAKluvTrvzU05JarTP
R9QBmaoEUYp1H9wl8zZxfHWy1Ivu/FM9mWeV+mDuBCtUp46gXJm9wuSh8F4xR5pfltw1Znpcqy0V
d9gbKp2aiI1ytsCWpe2HbXqR7cNLj9fmugyv7V/yxsGcpvZIBPfjgmcWypiqUZb+LF65MlZ6deQW
L27lU5pHCSiZXpw5s5ORUQ+HwUzNxdmygBNEvlTR4fy53+N/kIV4JQflSfKPsBt8+3qv09ksNnpb
PptHPJ1ykR5LpreVZ3d6UTK5PFXTi5Xn1v3ojP0e0YNfr2oe0hRwI+q0cA3jf8ekEtsSICoXZ0oD
LKYlZ0z1qICDQaRBUD/ud+n6CudBFMLgpGfZurHNE2uLzTGmHg/KuxfHEkeeY7PlzBexiIqbAT4Z
MvZ7iNdanmUEQUEfjFLLWcWmn6WxK824u7aLRu8qd5vBO/vE3XZ/9ziNKZ7OZ3VqyL8HJMD/95Fq
xWyu+gARQQdx2ge5zs9yOusri9sUDzHATyMEM7qezwzbyzPZW75cVNGRod4mTrmMagqInGNApZuP
zaRqrbYi+fqtvUZQ97rWvX58fCS+5cfiO+rs1KC2hNep4fphls02sf8qWCDDYGAyEgdfBwc2EW7t
D7huYI5jJ/8aBNqeXrrm7rCb1pXFXIYLS9M7BQ8mi1SLJ/3RYhD1wgEJW2DDhlDxFPTRbmtjIh7z
+J/MIjLSMyMAD4mVg2byIxTWH8NBmgP/9uS/O2cw7cWUQ69kv+iL+TknXNc9t6FCT7UgZEuS+Cri
fshZ/cRnkSbzScdQIMARnEUcp9UMNjXGG+7ECDoE/kbwlXzNvBeKfgUm09VKoNtHNbxjXzf8US7M
CRDCo0fySV4ge4DEixkCAzQzJYlHTKMeHstm0RfsGtAL45nzisTho+7j4zytMU6eILd1PcAzE240
H/n1SrBDU/pBy4B/23E6iM/iOd1p9lKxVbD3v+cizFP5tXjGGniFZB6OelPmi2ktuMHN3MhzFx6n
Tt3Rdcso31EXS2aA+XnwiIFN667wba5ENjqGs5ueN41Ldld+VjP4mJ7V099LF/1OPISe1i4TGk5I
hWn0beKWK41xt1KUJa322RznDtNNdRqH8UkPJZQ7ftLpNO7c0RirwKqD4TPL1OhB7W6iXUPgvUJi
YXA1UNzEkT8FaOE4ixnExeF8rHfHAMxbYScUWoVpowcRvdjosHY7uLjLWqvd6qCO1u1X68eNu1Zn
k/5/rbzqeVJZ8aiq4nnC1W5utba1WhPwdXRmApcsP2l1NhwxaNq2mpuSkEFbx/Gaw6A64QBnYyOV
FPVYthCCsqhDE+GKbTATV2ciDc7Gxy4JoE9yGoySu/xHjTZQZVLAXagTG+qGp1BNjbt28ANKei9S
dmSqn40bXtCK7iK+xXRqGMCtWTPq9xl9czQ5buSGoxGtCYe739Z0i3VLzySbISM2JOkK8/M7CSgx
K4O6QEpr6lAYz2+kXONT6YPLb4lu7e3ez1VqtbfRVblGzdzV3eC1/oWnTPq6wf5kjl84Td3gFf3v
n0CBPhd60Q0OcWGI7RC6OfoW6qRuQI291x+qnqMZ4sKl+jmpnltpBtqy9MC4ZnZNm3KLSyu2wYaa
mqMB3SjBLe3CQWSh1XvMq2BR9UG73YYVlc3ikokWirCyfmVTY2eJM8liIETP6BKchKMPcpn8nQ4w
1oLB+vYH6AayDO0Pgjv8P79tZIv4z2qa03FQkfRf2Qfthfzr6Vh7JGcNVrpIZel5NZtizFfH/BVk
wjIh4/fkz+fJgLNTG9/RNjNK/NTYrcCBplE0UQ40C+EF4WFrzAz41nVnZMIBol6pv5XVj/8ZRKN5
yOV3VM4388OsDBEDZWTk6y+WfJ1hohnVLZO9EtVtFWt/1N2CqMqnFqk8OsijwWxTF2MgpjGBxjcE
6Go5E1MzxxnSjF3pirJCDVi/nHDy8kMVSI5qb979tL9HZL6SrzuqHXz/7mfQbfzbO9jbPXj3dokH
nttD1eZSO7Tnjp1woP9JtPS0KXIKevv3Q3XwXwWPjQreAz9fZuOtUJV8ZlKNpwHrOsSzWyuAZim5
l33IPKHVCWAGLRUGFtRvqcl2r9cfhWna69FfuA16vTsfSd5hWAwinQ/Gf3/TYs8ZsLbs1u5hCzfV
0gTpcjvXvz88fB/cepN6Z7UHTk8Ugo7nIm+kXd6fe/sA5/poQKeIEZTXpY3146POsYku5+zn4LO+
WS+EA0f32z/sve+h6Q3OymOFQRwj/RCJgsrsxbATTCy4Ck6HFKtPrL3kKtcJr1yuOkbt9MTfghaX
NhPrEuauLhekvKjN7atLjx90R0U5Rt5W0FhFKCdCoB0ruWvBSeKC3VEsmJpz9+ZGL/dwXiwXDQl0
HVb/8bXqTaoEcVfstgoWHJFjR5SkBV9VisTdA7C28Lq+SQWIHfeER7yWoWx3aLTPO40S5xZRLT+E
ieB7URkIL7Z6MS8NFDWuAry8RKVtnImBh8iOG6zx0YBBIhwHxBeB5DBhZaWqHvgq5gzmc6L1bR99
xjnNhVQaZT0goYPK3AU/Zs1oxd1AT7s2OzD51Nkl8hZzcCfLwOE3jmPhUo0oMhVhdAhKcQckIeya
rz3yqhOAcHoythRuiaBOA+lHCode5KeW8UFY1YbLbHyqcOVKclVaF0dR0JU+2+9GyviUdN/tnaeF
UVfTP/j4fMKJ2fvb+/0P+2//4h0bE4/qHpuy2+htYsLiWuwsy3crY5jcq6Y3u5Xda93dulxdnx1I
RtyDWkHSNnOzKVzJ06KyPoeWjAlSSX1FUfx/IHHEhHIrzznrWUO99OS25pm2OOlegdNnhYUYDO5y
G9BXhG52Vt2yApbjj35NwRNiT2+/2VlzEHPAwds4NMdj49NmDNhOhah3O1VezmozXUWLCpBwzsSp
l7NiFqZoyVW1+r4yyqLa8quq/FbQBNP+WYOlMTtgWThtUMiGHc9vmvdcA+KDn3g3xzpHi0KYvUDE
d46fyl2qn2JKXWJOLZ8HOzJgeNBFaQClpnmPE7WlTP3UbcPpvQRODac64Yr2smTec1Qn23xZSnGz
88w56VI/vHNau0pmo0Ft2dFUx/iHmigesENxnDhpp/XNRwfe//jt6/2XYs/mAA1lDJtuOIVz4zX9
uAfPvtL0YhZcY4V7K9tQA0uSml68gDsdv1uKQBMuXffCqMUFXL30e4wkvuoCMDL8Dl939bqDdb8s
t5XjQJbL54ModPh7eBZ1tKBZ7DIQ+QLcuZfBs7Fs+9fMJFzGoYy/a4mBkzBcIsepWg5BVQk95Djt
+J9Ic/JeB2UvZEW11aCnZVa6lFPvOlaYI0mDeixFNcbDGcOVMdVyfk8MeMg5TNONcbRhQz4yB2ed
8B0BuecF2/HkH+XeqTcrN6NxHssbqTtm7EbwKNh2OThDNGSL9cR7hlr1DDb5y6JUgPkO5N+HAGh0
hWFibjnVTG6KZcpZ+9S9jzlAMFnL7wliiu9l9ko5sd8nled5GE88vFcDC0V9MRZND8PVteYZAmxh
tMxIykEfaY0NCJyKPuu3pi477IYFhHNb4l1rm+EomvvaGBm4DLcV/HaaYIcr8fZnmQARP9Yui4Ai
awk1P3zb5aWwbOJPmUuPYaD8xAeg5iCrcS7JRuYrsBRu9uLOwZe6Ok9GkY8yVWUuLra/xHtMSWAH
fh1VFmS827wHgsv5woPeKgJvZYrPJeiSJbUtxdhy3Pb0Xqky0suWLtvzZlJRZCl1fxGooRQlVYC0
mWFUv20yGjpU2yHCsgUNhoc9YRzRIsgfZq8f4YPjIxuOdrx8LfVr0HiN9CsNFqEmhR2R6u+/iv2V
GvktmfC4bpkftwk1U8WxuWf1cVuTUddLgloqZr8M/8Vcnia1daNi0KZVdvmWbHdV8meTly0veuCa
2Cm5L5ZPkM0eXzZBmqj2PlnNzULf5IDS1adM768Nuc7SeTTFhEmiDUDxVM7XAxm23CSk0Qq64N/u
N8onIVOJyLz70VR60hziKqXufOGnspNl4iUOK6csMrWXDLZU8kovOKlJcDsstFtenpeyG5g+VwqP
BQX0KuOfJAIsZMhqiSy3gk7q1iVW6xxcS49JHkMkYPDREEzTkcZvxE/7n/0/xn+7mfT/IOi3FfDf
nm0/2erk8N86nSeP/43/9p+F/ybwtwsgQPTPoxT+w0wOiXcwiPSztXd0g1KZrmF2mNdNkfqJERgN
Tq4kiqOnqE+ftb5WzFprVaYnnIHKx+clMrG2x6INP0L7mrNa742YWoYSAjnv9EBL5qY+sCsG/AWo
Mdo2FpFk8rsjkA37k/moBILsHJneiYJ6mGTm71nYjwAtZ0HKfiVKNwltPReSoEZ/TUch30f4l0T2
7HF0HSdLYc7WejR6hgSFn4rpUvs1Pag31nopYPbcFzThk7m8gdlb3OsWk4koahhpAMpnJJxglY+y
9lgSaL04VnkWn52x9wf/FIyCo+M7U2dlbzTwjQv5kLLOhwU0zNuLbsBYnCTQBIX81nihntCXDS82
SyvNorPUskD9rY9TkzVgFE8icQb1rEX8B8OIwmtzyHH66//l++5/edP9Lwck3dEdmZ7d1e4bgj49
4kk6Nrci2mxUlIGO2nsAAFeD4DqdwcY0rB3hCB9rH5okTtFp0qB7k9+e1ssFP1ilj7zGnMvOeOvx
XA1rxFlKSpKas4azOXZeXTfDTm0cThYh0IygkNiRbSObHOW4d00gSUQ72G81J6cqJzcJ+RSrxQkH
BynEJoMsSxNvTeaPJClcOMLuugl080r6YdTfDdbp2XpQl8xfSMOFY7UOY2k4cJKzN6GamJxFYIzP
BTdyHSmOqSTaGDGmo6FzyHYyFykrQ8PJZQSmztnT2Mb/+OKG7mdJR2ycH7JDcsh/1Wk2iA3foXpo
/ohHO4MjUnbk9C86dwzE0+Uu0K9squlZ9uOBOE01TCBVgH+W+TYNwmicmEXF1tipebdMi5dYBilZ
xXxTMD60WxXIv6p/6w3DPhRzdSdw331f13+dWaXJf4903ynvoWhI9xXdYV6WSyweVlQ/tuulCU8Z
NxlQFpIcupg0ncpU50yHAljj+OmcaCl5UBJuaLNfwlsx7s/NgAqaYDeTAvrGyYipI77lwpkam9kq
nAh88b2wJ692D3cFuAMR4RMfj5lBkvHY1OMpARxYj6y9h8CUuOCevyN0iYvBrLqa34VG7V1H/cVc
MjaATmGPExsxSRbp6Cao04lOAnY9O73hLOlpow0eyKGTDUURGUQuueB8QZZkhP1/LOJZVD/FL8yg
pPeqhpj+LOCWaW7oBogB9dqfJSlHysGCAAeRq+gUmD7BZdoO1gegSXAUjvrskCxgPxjRehW8S7ZJ
StBd0M8hYsZ4KyzfYm1qhYkie+GbVCHermJGqz1EobpU3dRnr9+9/KG39zeS75zfb7/1tobujK4T
vI0q2v1RkkbOsc7mW51nnHdywZr7NcTFQPPFN1Oq8d5nRGDS3KVbtT7EqTKDxXGtMiOT6KoXD/iw
lBH1jPHS4opkPownsWLk87Z1D00tuVDkLw8rX7k2+8PI+wZ03yX1cq/xbShawnJliN6Xyspqum5w
5DRBnOdO39CmKigrfVz0payIiU10OVMdXjY/NLdH9uexw6KajJq10imuvNMyPrZkZzrjKL0qGKff
e2kSJ2SZiiyd6YXpBSfizh5lG7DvOFRU5AH0MhDTgaQvOH3gtO9kK5Y4SuNaKZZENwu0SBwQoCJG
NRboY5N0j/3RaGGRCxQiISc1rM8TVoDF0JLT2kes2OP8IDBDOagJLCrSNrp2EqvZMckOZQfxujVg
oZjeorGyVcWVQnfrmpLZKGBVQ8kuqNjKJqdfyGhtGJzOBdfZ8AKjxoplIsWsNyZ3sBH8aSfYLPP2
/bCYQBxQjechZ6dVdlEzzkTXxMVgUPSYUxLwy5xrsd+43xDnKEIvjjq06iZJ0fHaEoXukXKAJk1k
bn5KQMLuHQySSCj/C1jFWJy7eScoV/xnqzAIvg5+TI1WoNEud+OtJ8Yh2DDQ4hFUmlcn9BMvflK3
lULJi/XU4dxfCOFyM4s5bH1tFa65RnV/4JyRGwecMDKQhWrzTFAPkYaCe2DVHmlTNSN8OEchG8dT
d7ZU4gJBvQWFW48H0HrWb5V+3d2ur7u7R0QdFn/hJR58IfQcYXvZVr4LxADRqNiBfFr8qeZ+1N6/
3n3b1eOMkAAWoNB3ZPkMZwZRHrqdF0aKwh6Re2KQ2/Hs9SAkq7QxaIgKEIJB/WVGAwPRI0lmTCZe
kkp5DlSngxAMEPDZaDsQ//Xa63apL1XtdDG3O/wdbO1YnY2/RqPRTWoXKtNa8X3KVapqvehfRZcS
Xcdg7zM5z3trr2GrDqgYea7q7LKwdTvkfLORU9T5Sj9aj8HI5rpy79toahNtyZdOs/35tePp8HJ+
7diwTOQMO706tH0cg1J5Cbx6WpZo0Xan0VgmkroCzU6FZOjsKWh2eqc3bF8rYsZousLCzVNql5ab
u5CQbIT0Opq16tjNWrdCnrLKiASBjvLZBc1Hg+ZwCxaTVclgeAjL7T+ZldcLtMjbcL1JdJbZM26P
0nmj/CslH38qJx9+0iMjv+YHaTL8lFsXcVh0xY7sJx5MCz+1MC0m2Q/ontTbdFnjhwJWu/wyk093
jht3pdUp9UZ6SGuxUkosPbrjEfuUOG/qu2KVg9NY9dRqe0GQb/HqrqIB78j408qvfvtiE9dbuW72
pOTFm9K1M7g7tVr5bJeerYdaevMWXoeVgwcd9OepMTKU9mKcwtu8R51lcKDqvVx5LfzmHd8xG92o
783MQT/8h67oo0f+64xmyvnmjGhudz4RN74mkXL+vnnIGfxud//13ivVmBOXVK8F9YsomoJhsRE5
Zwn8YXj7scej0mnxc6w1CjRZ3pf4WlQfMvnkSJfueG1lfkxuauW7MrYrd8xh61EbUptTWDo3tjKg
Xueasrz0MjnbwczlqvMkcSN0y9LW+sRWlakquJ0eeC7zgW6OXISrfOXndfO0idNGIVQQ+lOg1+SF
IVUGQNvBYjLNn5wbVzWiX3aD+V0lr8tuBE3rRVC7vbBYw+s95rDZ+HNJm8i1Nc2NlalRzI3JVg3q
+IQ9/kqUwhkVn+TJdta1YIBgWFa08YZ9qcqaeXgK6DcoX8R4yiFn7eCtcuNXYSk77miraO6ybQhh
1LBTRgItEZWLYcefBVsNzyjs5Sn9FCFVt3zR3JwbhpigdwqRpWUMD5cV56rUKmDa8EyPZs5R8c/I
w0iWQnvt3NqplBNzx0jgdnozQMBC9dorHjhDi6dO18RNe6307nBEC03ozgMtlrZsBr/vri3nLUqZ
Cf/EqXCiBpLCyZPnEswEzFQeg79cD/XOWoLot9qNu9oA8jeqvefvqo6xu1Ozeyf7rla14OWinYx1
256tPBsyik9TT2UomQXgtO+TyPMw7V0lswtP7ygqtXByU79gXkCkz/bNeFTLHJcrtlzFf5xN91Qd
DDWJSNqTkIFGxVsJGi/cr7l+9vQ3lGxR4WbLfJ/NSLurrTlutuKW1dB7ViiLrN+1Gg7MjC4HkV6+
Z4ObaF6r2BO6JbLv3Y+gA83UUMJ8vDDqhVqJt+eDJqVp0rikOxwnZshPiaRaKSBCcdrrJ6OUr4TT
tOcq80sYS9tINU8J/aZDHssVnH+QAvEPUCbyFOU1irUHC5y+DnJl7WKpHnHZIh7pBZM1xogcrnLH
7pPqJTFb4Qh/HDmryY66xO0eV14rPWFRC7u1eEPeP4f32hjK7QXHuUu+fOaSix5j5V6d3/QkeNZM
3XnUv+hx3C+1rmfQDqex7ELVzYTquBZI61J9pcyuod7cmeoNLZu5d0CkQ9qoa73ltaoJByGxYrTr
pZNwSpR4/nssy++zSBUTqVpL63HIAh2xKnXn+Kzf2i1PLOzduth/auJAZM5CuWRnKWLHZRHZlZFN
+dn0OHmxdmytzcBewTt8SCp0AvBpZ92B4ffCWF2qSJ731ao+16zq1N44ho1rc6vTQHTa006TtRU7
7PNXuZN02VXbXETYKZto9rc05uElRKbyCrEGvOE8gruNMROX7DiidDuS1Uh6esR0/LixnP/onzu1
DuLhUL9uSpMOrPY91fAQDffcP19eXE+0bxVXfR99e6f11Yk3GYckP53emA27vF6cFQbn7p8fdbc7
x917z1vGrNtJiNL+LD6N6uUsZ1mTfDwNoA0jhijEgca3ivO+JFIAtu0qHfM6F9A5vZWjvj5f/7R+
zSJiJU3PPrkfrVX7sapYco84ssKu6SeL0cBAZw3EX1rOi94YdUeIIBZxBf6CI5j0a/WpnqzPrf90
rerSA+5YHzxUp7TAdJacutLzYgIjDRFuk3CMPnboi6YJqdF2nMf9cGT8T4xIBc/hCmLFLR1lXy5Z
aO51tW4109TWQB6n4qoVTgTwTPU+Ntyu0O5R98lx9SaxjoIP6C+LZDGjZRsW/pyTBiw/ExUmxKGV
MW6nd+Y6bNEuR513fOtxY8svvFXEo+QCbn59qPb6npj0icpdA6zWNZMn24JmfKtTvTGEH1rCC62k
cPc4sq6jHAYvQZv4dta/E5ahbEdXTuOnbIfzB+wDLGZ3bSVK1/qatsBdbbV+ujO/gs1JCYseIOy7
RpUlxmFKC5Ban2gnuWebGr1Ntj+HNTHzssOYica7W/uEQxaUVNRYZYPd+x0L+O6ITIS1O+Ti1BGf
D7SumvXFg9JXG2JTQWLdHGrm9OTd0arWW7Z6hYdCzqtjeR3OZSQq2+zGO404qoiYrpL+La/V1Z6E
DkPetHJxlSS9qlLzPv3QMFMQQZK7q92jGuwa7Q7d6Cjv2oKLoay+BmkV5yu4cGdsyeNGPhiL/ZBF
U6L4dI6bI5XslbnvWUHw2lHXlGlduAoR6ox7oqC+HvsGAdtQqdK/1BfHjCC3cL/Oih4P/kKaPgHv
LunxLzcaWyxgTpcKRjL2hVBObefXWUFR+eusxCVDZQklHrcSkN/VGerZwTh23F9nd6V+c6WjUWzK
iyUefgVq6uyLJ43ykLzMxX/00I1gq+rZWInGfRvBtFK6C/wOpmW+VnZWslzBZp2zD4uLbZotrrSs
2grL4DT4KUvxB8BvVd+e/Eav91JnBcftMDxN9IIqtVnYwMY2+8r36H2JH/QoIX6HpAEDM2CzolQ4
SA+Brzq66fo9tk7vx9ZXio3M7gbSBesWt4bRV+BjkchLlrZUZWFkaJKBexHwvkrt32Xu+45P/TJn
9ZXcSx2X/9xsOG7+R9fGHyR3RFdsxExS10wk1b2YwNaskQY5ivQ7m+mMLGw5AbiJsZK9oFTJsUuF
hVNHFCjsM5aNJq7M6YCd0WT/8f82/qjkYuXj4zaLQ1oSGHFPcEQWtishELx+LLdYkqAJmziDN9pR
sevuXtdjs+2ws+S5ebJ+HLS4hXXd2VQ8JaZm/d0P66bx9eRiXRtfd9pd97ieBwbquH4La4wq7mm9
7doZWDeks9ZYQ0/CEp2Fk81bnxiYaBOkJfkFWVASe2ktnMZQ4OszYFrSE/ugGLBVt5IDxwcAI3g9
DS63g3Wkof0hulkP6ttb2PNEXefE+sBPXCNOvuZUtQl7fbAVdXDaTmZnjXbwPkyRFooFhKI2qOb7
TaPNF3yyUN0HqJh2GWYuOOQYSRhMU7UnuZ7D8JBmGEZr82xnqFASkOLOzGKSwco50/O4s1k1N2Zq
+IxAPZXGZxIInKizN5tJuOvMEEhMZ4lbeKNdq+6YRtI4fWLsYsgCzrM0Ha3cT0a4L3TReKavv+RH
eA1bYTSbx0OkDojWl3XdtFVzgtWrrGV5C5YNVvxWVPyZw0BKIkd44ySPdOwkbiQCkpKAUJ0no0FT
E42cGo8iE7U4ik/Zic1PKVnunsxxLOlc+SPlFrOMsK77sTcW342wEERwjxnYDKfW4KfSQmk6gYIH
aRnS1cgxahp53ExCkXcwb47czzhdHWM5tMU2dMOwxM6COoX/6Mso5xmZ0zuLgZv76Guc70MuAh4e
iQrxXGPlMU069UMzeOBRAmW/WTFNjrmZNyvJk7xBVS2r0TQI32WTgLcDmkHJrmg0A2c/NEt2yHJ1
K1sLsyIcIpcZgSvt557bvJl2jOguWBckhXU1E9GMNO5IrPedxPnEwWwEX08a6Q1xQXZVMCFnSPaa
SwchU04VHnWf5hV4junjNqbV5wZo+a22k58CfZAeisoznmfp1GqNEpUnjoaOgKjY005lixxpTJ22
Aya24WnnjrjkWVSMEEJqsRINCP6qT9gH0lXzCDMzSQzSvlg41DW1YaPZ77VxZ9RzXcjnemCKWr8P
nyVtGvSroE4dPKPWJLk831H9EN04ldAjSzp9e6rISqcusdbZgI5qJxArqLrMIQcaVFg1Fb0NPSrC
sbKKq5aTBpbpku/T6KC6yu8ZNKgqXPVhXT52olfvypJNYEHuNx7T/zX+COn6AWY7b03zdjtW0mZ3
MzFeulVyk1zzYI7shlLhrDrmnBHZF+M6i7yNzJaM6TpyiCNW+xIYCqkJqaoyZ0/unANXR2gGn2Su
cN16HyF3ouUkEOGSDQfu9s0S1+o7qeiSRA0QPtTgu1VLn2VzGAdrVh9mz3OEyebFkSIq5TjU0NKl
ooB5l4MFpxpycsO9TnaO+oe6Cb/K4unKcy3FEtn1VP5++fn0T36RkWXsFYfgms4vAaq518lUv+Aw
9E/2/tS5NodF+iMh9/IE35fnkvLWzdxMacNNkpXCU6CDnPE1upAsg12tEF5BFcz+2103ybpnI1Ad
L6twEKPDCBomYMdGtHSajhHUGMP7TOqWBVeKGnkazdhA0Qy2nvD8dBouJYMHE1tI6EuLcW785RW2
phuUYJ27eDd3Zg/0Vmb8FSvc42uXMtnF8MsjL/TySMIuj3GrmCCy41KUU2k649N7FYy6N6Yj/upe
Nj2Xi9WOVq0ppexvuUxjweON+SzPHXv9KnHDnCcDSFdHVP5IFBTs0nikabQ0o6r0Q/t3vAJqKo23
aWCElc3VrxmjujeLgNtjcmStxAg3Kvt+XBqYEPPUDSrCEuABzd1DLMolDbu7xC1jweOo2xwtwxhJ
vpryZQ+A/epRd9kzWcCNX9EyjokrXm6BxxCNErLO5RnKQZbe/HaSfEvG4PJWy1eqtKW4We6WoBut
clarAkmJdvimQoaL5lVfBxAjgzjVb6J5o/aHia3Am612CuC35pp3YGdzAbGV8ReVIbSVXxQk30U8
CCzyV5qd89ytrQRbimHBbZ4IG0kuRZClgDenkTA8MY83cmz1M6woGyT+soqvMoPvIplz91Y/uqsV
QiyoJCexFuW5vbCOVwxl5yjIKcl/HQFZwWo4tSCpHb1fEvMmxmnUASGY/r3LLNVTxV5iTVs0EPXl
DP75Q6I4yZXAMGdQcyXBbW76uEp7zwxmj5msopBiz0abvwCa2RrQ0hebLk4mp5+psGG5G5k6QgzK
TrBZdoAZwH3H5Sp4yg0Y070evdaqZQzSM4almmEcekd3zQDlRulmA9VrRTPareboVZPUH27Q8l1j
tZHdQ6VsweDWpEM2XQVWinuS83qr39mAxRteWbmKpVtOvyppmKU/jSUBowUiVUykdo8lfKkZ/D4G
V5yEhYU1IUu/D3fr+BJYDhdZWJjDFX40GnLyUKrKIUI2rDK3iHjC8b9WmyN5LqjmF78nlxz2+3Nh
3Zo5jrl5P9e8gi686fEmRjtd6YjBQQlGXDRQWaAa3ET3ftJYrf9eja/+HbTg+dmpUDHfw0hX6Zn/
KJrw8AP/AKal9Drm3RmznXb5pvAzWPkrqDmwPGZmmr/knGxWK7IJ7FskiDd8N8pv6hotvuoB0Ixv
Gqpy7qrcqKAIrpuuALrRw692gs5DGF/2m8XwnNVQ+ta0iIfrqUnCZhiXzJeKCOPSCMAaVcF4oYtp
uT/fz15VjQexPpWrwASKKD9JINlRxFJkN4RzGiUVFp+vpi5gk6ez6VE5zGC1c1zF0lSQDZRq7QRh
+YGR24Zv2YoS5g7iMun9l/Vw7dP3wxe34Z3k1aVdm95ZPGoghtK03A7veLTjkAEU/wVcyG+mOGWj
XE6DVp+t6nrYfVJ03AppsXSfVLpVZvQNJwbylRG1ugGTFvO7p1g63EMDprP2Ccxsmefm758+LUvJ
AHYOx743WHg6lhBjXswT5IO76g3mLtdWq9XeglKYWgYsUMH1Icvu3BR3PStuih2L0wgagiS4j9aQ
lXK8XS6XkJZ17PsGWq1/fg/cR8GGweNgroz/oI5VoPMrOzkZOLBn3v0Qo6eab8z0gxjPaHYZjnrn
RLWwVTzG0iBNH95Mo2VY01yzzZNLv752L5lTZOXeKek21Gj4g27C8bRuF4+VgfaX8LEy+gyOD8M0
G5/r/6IsEzcPaic+dywizCkdXSOVQTxVKGoJxp3PsmnhXqkmqp1ORzE9a9YaEp+rny7LCnZ+TgLy
GAo3cPaajUHhcbS6rqucuidNW+EKG9gNYTF5MNYdbpdKzqOd8RiO3PTlYKeDh4DD1p8e1zwASyB1
+Y0OcC1UpTffdFzWsFK8RX/TCucgdBAZcY1E7TifjMEL5zVkfOSM7Baoyj/N9ah91gZA60hYBIE/
buDQEqXAMNccZWF48/tNo5kFZrT076+0kcoJ3lm6rwceHUVadX7dECEP5zybOM1FYQgk3UbJ1MDV
i9eAfWfCYfTyyZbBwbJg0KMKB2WUZRIzc/x4eYPP5BxpdCq8T61uf2ZQ/cVRWAMkDJ08Vgj3YTwr
LKkkhuZMF0qrNBaU226Ba6Sm5VH5riiOE5nqeRjcNxkQz6Xd6jpW2UkMTY9YSQ5Mr293liV3vA8f
m1d+EWl23aoLrMAY4BPsrQriD+2iKeIj6ReTb3gHV2ckP/CcEk+R+7MV+8NU3FleF7Nfj9U7uCy5
i3TNFrUJGpZkE/HPSPP+/B32g2VZPH43HgdODUHdt8g3nLHifR2LCz5uEKdgIySAw7W4E3fyIyrS
JA3rTqYoy1rm88sE9RQ+XZyxKGSxDqkbbK6Z00V684ekd8GIOD9LwBleygfXWGGhUNGKmVZMm/fP
5G/PTPH/c5kh8gP8nbIY+NCJxn+fF9XPtGUe5bIUiFbW9upBSQs4tMVxqKJ9qeEuskEKrnn88l5I
fATaWquEtMH3JMcVcMV3RcBzpgDJ0CsFTT5tHq7iaF2PMLsZ5c51PW3koM29ne33GIdInVmkarmk
NcKszPq7JEUQL8FwyDFyxUAczhvkotzYIvRS+oGrqwL8Zq0UB8Ots1QLVmykXNlC5UyL5WoD+L4O
SxR8ZfmISpQCWdJXdfwcDjMg+iBNsjyqWPNBEik2xYDfjLvBLeA2hWTwt84KDzhzj9XIiUqnGagN
39nSfHFknAavdxnYqS3PR9Y7BU11uUMWrrRwYjVSaqBZ8qwNxPYts4RoLx+YkMv4JXTN6I5a28gH
d+cG3S3PPPIZdg9tMZ5xGUxeVYltmAsTphUKA6RflKOLDCG6NEF4FkLzPqRaiDsdeBpoJImYyEQ7
IXgFf5/+uclQzUxxTnnTLXcMmSsmjkHPLd/YUNBY/TJOFr4wuiDBJG5PSVAY1tjpmW0C0FGJY/R4
cAq/6GYJNidH5+c6ngvm/c0dd4zGD+9kSXBbOaE1EVx0yLAb7nT/3uquvcu2763s2jvdvT6VhX+j
Zi4Ty0oj87/M7wDOd26mThgVJJc5z/nr8078pTA99VLXw2ovw1WKq9thmbM5oHq7xknXpgB3fGfB
lyIwBjzgiwC3n4T/jEu0+dwhj9iVZaKgK42d1hlsfOzMs9zw9VKS90c6OvNG+eRg4EJA7+8X3Mgd
sxGOmB4j/0HJvWU8grlYRajjpwUcQqn7P2P+Z05It/Eff2j+52dPnlTkf9a/3fzPnWdPn27+R/Dk
3/mf/4XrzwiOkvDvX5v/e+vp43z+763O0+1/5//+z8n/jWSQvCOCOuf3nt7Mz5PJdtAa0z0GDB7i
CUl86idIf9FKgw27hRprbxOk1GZsZUWbJ5qYxoMo6BO1l9zcrFEWdDW6pS6ildNxL8nAzWlCCwm4
05ssF3c0nnISVP1tRrK21jt8857RhqVAe3wxwN/16Swaxtc7tVHaQsEW3WpJ2o4ml/EsmRzVXh/0
oKFg0cjTXqA+8P0hR2vlPvnh3Zs9UWtUfnhhAr1ynx7svfywd9j7Ye/v/GkNI5CeXUQ3LToy24+f
PH325fNa/sO373oHL7/fe/Xj6z1ptbbplmEuEuV2fzz8vvfjARUybCPNn/QvnqTRbF7vNP0emx+D
eMZu3T2GR+/1IPe02xyxodN9E45HGT+x97izZV9huxE/spt7rW9PZ8kVtV3+Uqaq/F06J25pDL/k
8teSzKjqW0Rnlb/CCckNxEAM7E0uX5N4Fc3qGG77IBxG8tvHGcjKMX5In7jF+WyB3FX12p9oUXqX
IbLkjsLx6SDkNLtADplw4ura3tufuoiTksdt+3EvpQMWzuoohnn/cHCArI90ZL765prmHnBJxPnt
1Dbbndo3X381ow7bZ1v07OuvwIlPotHXX7HH5NfWweSrDXmw9hWEE/P6kPjVN+F8Fl8H9c3nz583
TLGvEMN+lsxuvmZ2+6sN+/urMzhCx+n7aDYOX8eTix2SfYkVq30dk7zS3diYzzub29ud59tfbaAo
tTiiUl+fz+fTlF6zDNgGsWrPLze49g3ihVtj7sZXG1z4qw3upd/ZA9AiJIQvdhJM/kp9REQAdWL7
2ebzLzvawdLGXi0Qg/oeOcsPr5KgvtXZerzq7Hw9l5l4+nx7c/txvpUNu0QbtH5fgx6uvd07/O71
/t8Y3u2KaOcvc1PjL3P8Ht30aOT0GAPtcSfob+Jdk4n5pcXYLNyjTl1Fg18mnghSozE8bW1utra2
fpl/F4/GdDfsTc5od5w3fplv/jJ/NxoEeP7LHD+rPn5e8jFVeMCWw0/8fhPPYB97yOdE3lp+FXTg
gSqxUiWHP+U6sBsc0OSaf7vBAU9vsCX10Gk0K7T+1fnW14fv3gebneAN1j/9aoOefDWHmo3+mdH/
0XqHwTldPjs12TOy01tEkTdqAZOandp17Wv+Png3oT0U0obAdxtUwbrt9vry+uiW3jC1YKP61dD/
cJ/c6rK+0wxgpNr7XPXYaNLbr1HIdHG9YSnld3Trc7LALHFgZqGhH3C9JQkNiCTMN0hGxXCSXkVI
+AjzOfEO3EG2vdhM8L1eTLdir1dHEkMH09lReS+mMIi1nZJ53Gd8K9FAEiVRu3BawHOtHVdfM3j0
aBrOwrHbBuAM6B2rfxBQlNG1Wrcsv86tRDv3Mk3ekWaEftrZvmMkqUv3pYN6WmhKyNPK7RQr15af
P9l+/pReqitUzVLQ2l1F80KPnz7b3AhH84gYgnnMmR3nnNmlvD8yyGebJnzA9CBNetubT5/2NtH0
jwc1J7yg9n04I7byfTKH4pFTfNJNdJDQRppFs/U0OJhD8i/ppadTIgo4659vzC/zGSC4MBb0qPaP
BTGwqsY7mBITO2u9Kc2EZsdTnMdNdw6zOjjlzQzyVjzrgZnFe7pGHxMjR/+fndOS6YJu9Hh+g+V4
fpfDuq3o5+tFPx7CIPSQTj7d3nz22OmoqaS0l1udzafo5daT2op9ehXOLh7WoWedJ1vbToe4hqre
PGttbpXN2ZedfP/KWlxtn6jm0B/EP+Aj6483Px3/4An4SzL4ZzwahcGbeLJIQRBr3TJtGye6ZiCJ
URROAq5TcJceMnnPH5NIvekemZL2OfiYVVjOVG5t44rrbJctrIzkZ6LcwY/T4BWgDPgwlOsNeSQS
XmngZdldcHHKnXrIcL7c3Hry5bY7nEInygfzhO/rp9WD+Q4+MaAg3y1mcbJIH3iyt7/sPHa7xdX9
2VZW2qnO81aHzvhWdacefli8pTYnpdj05pMK2rJV2ZfVSO3DSM2zzXuJ+fvzeJSkyfTcaWRFq1jZ
lG9iH2wu2Qdvwpsh0ZTgZ05l/8Bt8NwdTr6mqlMmC1HZoeyi6Abfk4zbT8as6X5Iv7Y3nzzdfuJ2
rqLW8s3yrNWh//9k5Xn3d1SncmgvoVEPXhJT97Dh+COB3M+JsvYgmpWMgK7Szn2znIkNDzxv3g52
ailf7af3rnYm/jywI1vepDjVVBHEzpOyntxzLZrXd8a7TDnmHt+Qjx65KCKZK4la0XqmtFpKihhA
DMR3bOw6i9lopwaBn4RgvOlubz3udGhADOqnvk38dyuFQcyAdBfrFciDIwO8yIovPGN1mX5b8anC
EpV2St51n3357MusV/LQ1NoMZkky7w2TEZ03TlZKstF41aNE1344onNks5zXvn+VDTILJ8wCHHgz
1C5ieIZYlukH+WmCH84TwRBgpGXEj+sn/GdT3tvnS7tam8YTPmJb24/xpR+STi+WE43afBZeIE7i
toZvTHdRU8hwkz2eU/OMBEvalef+w+h6GtPTXoh6Ond+ZEVqxcwDbERka0vrRt3bxs+XofVMY5EO
dg9ZurQXTfqzm+k8GlDlEIuI25wMemNGwGe5z5UlnRAHOQxllva6I1rOwivj8aZ4JnuHh/tv/3LQ
+27/9R7cT/oJfAF3aov5sPVlrdFml8CcbAqP79n8bTLfn9RLDkQTzSz7RFcOOnP2B0nr+MDdW0eb
OJi0zsel9eyb7u+9fdl7/2Hvu/2/VTe6h/1cd52jKkgAMvdikY91m5YdcwkVPLVUhv4exX2v9iWd
oNL3ty11vdk9+OGBNRFtEbTvjOZwqMQDF4+XZbAYT1O00mis+RtVtqLu195FNEUMb0822urbs2wO
vbeV8wT0NaalSg8ThLMplXbQfWZnGs2JFohSjYieaTuIFTxdMrfy8W/cJJW1lm3yplKzT+8Uz0qz
dFLyC3hJ1J1vlQcs18jx4DIXKzvKeUUyMCSOw2c8JKKYUK73gByM3VWTP7pIdj0Vh5jUyUfhxwUf
lcUEo/IjhSbJ5F0nWx8yPgIiYBD3OS69GcSDndr1Vq3hFc/CHI40sIi31daTrruTAANQ+2VScz2D
sxlsVJGn2mAxHTGabqDoOdPKon6CA0FgXvoBPEm+/7775k1lKZfmOevtLW5DIvXtZcVLt+Jtxbf4
LE3zewixVUapOg1nxP7Zkh8ODpoGVnFJn4+AR6cIUU24gDK6p/wZK4jUtWGunDix8bIIyaN6LTMX
ISPh8+csNlm1qBocgcXqW08AW9bZeizvm4GYRdy0j+n5fUMWL67qEdfTc0ZesoM2vy95iOhTpvxs
BqJgLZDlSTQfjuLrHvwh6SdMKsw5GGNMfqXEacvvuKljnl7W1axjl4z+OBslp+GI+R8xPixdx2wZ
s0WiRoEPkZNZXMHBmVkS0Yaf3kUIeJUHyLW2IBiqrK9o3unN/HLFvvByr9aVJTM1v+SJEoMOZsVf
bbRLfP0sGRWo+ErV+wNxavMmtMF9sHYejEV+4GAcN37nNuWccJPGbFMc+DTuX/ROBfLIGzcj9JSr
pN7hMqwQ0p8b4bhAPbQmT8T1iEhFddutbUi4S6iymQc7FEZ3KqVQug4Zft5W+Z5OQZ5KarbKGHcU
b4n/L+//k0xn8TAv8GWdzy8hy189QZC5mkGIHDClmo5C3LC5ZWWBhYbBl2TEGD1PbN0Q4uywdjEm
vi2gANoCrE8MT22UEawo7IpY/iTaT6O8K1t2W+G3foWbxQq3yitQvmdK3WXYb/MXvjTy5jW1flxB
jd0pgmi00r1pL8UCuaWObxUOUj8Z0z01Z2McwCpTXoMBcUTTqHCt9+fXHIChVtMcH1FABzoyA8GD
ekadSzYJlmPHuYgbJfuuojbnEqFLsqLQj5OLCXDfD88Zjnbl2jGVO087242qNTLzV2e4VcUg+U3L
RK3RrGyW01UE3NThzV6TVBcwbCQTtlBzOggFnmcv/vl126QGdPlT2MsrB7ACB7MCK8NtCPOi9IrN
uEURks4yADsvw1kcTuYpbUI4LMgexPH5gzbgL4utTicy1qhfFp1O2LEmKX55+pAdmLcDdYPd4IdJ
TIcpeEeb5c1NOodR7iF7Om8ResC3xmj6gE8cZfgDvnqbiO57dx7s4st/3RExlkVjkmMTmHNgrjgf
w0eD4O2dhCpecNPPZXD4k5wUG8kgEblxqv4yHB/WDTIL9VVlzdnsBvVvGsERO/PT+rJbiai6u4Fv
SmBXtk7jeGm9/vxL3VqnhrRNpESums+CMWM3TMOzyFjqAkF8Djg3JcnXY959ITWJiBQBdRqGM86E
EKiNRV8GV/EkfegJXbZDjlhgr9h03NtGU4YgkcCVRF/K3s/C/LZb9bhRajqfJJOWzHM/md7A4xg6
smyCq1bV3XyMRV+2iYu6HCWg4Wiuri5MQ0fhaTT6o67x1ayyDyAou5NJFHyI+xF9nLdgllWzbJ9U
GBn9nfMvvNRhbiY+R6yhvGU+4/lynXHMunOMKccJ0dG6X4Dg9bZboF77y3mSzk8XuHRSeH1uPm0E
e9fzaII45L1BLAFszaB+tFpRGrpbjsUPlKwkTLuX0eQsgh/93mRwJmqvqs6+CWeX0Yj2ymIQJ+l6
UPy2QYyEC2dzypo4uqSfPuX//RKaGv7reTuQJx9oDjcRpP24GbxMRovxJNjin7liIvgwaQdj7789
TKbBYTSRh7XqZVDP8Db7yujhqx9RPyEmz9rBh+Q0YY0nw1sdjGi5U1F3ECWdRZe43xWzGmqepdor
DFVUUZusEHLrZ81Vgb9HtFrcV/jKT6EC/smYuRXy6bhVYajGfKvl4H+ZsJ/yl5ubXz4Pfl1MLki0
zhQ0nXs1f5mKz9X2Xea0fXy6ls0Yd0p0dkazJ79KlX5ZQfAW1PPGEi7c5yrKZFvWVy9mox4nXSva
7VZcAQ4NdFr/ACSD1B5/UdjmMb9cMjtz+mMWDYaCrtgJ4NJO23DUjq5D0L0N2EPTjXCDFekbp/mV
MwnfUBvEWJiqiFeHC+rFlXbhHkOBg00HpB36Y63MdsAEHnXvOC1InIiW4iDpDD7MpGOhUpqFxfOG
vShCjvozljM7XKATl0tyXqO8U0gtvyOE86g6XYJsV1Snz0B4Zw8xyCB1hUwskRdWQwZEt9j+brSS
yXQTfguKrbvDWViynOMK2GJ+sv083TliK76z+U+zdvbBYm496dSaOZOOLMnObblpJ6urn9X1XUTU
V1KeM+ckUCLYq6bSLJR5R8NrvYE0PMw1rXVvPJ0XqnLQRLKSB4bLmrsD4RDxnYKU61mWwmZABL7f
DAbNIMqZn2wc91E+5FttVmk/ZDS/2mlytkgd65VhuW5Dg+V8ZJVM8MFuOkqsTXhk94vlnuB5VHzO
IrjrcsNmNJIMiIalWRINsweV73GWbYi8IRxRxAZu/pwNkcP4rH0zZsOjxBPtZKFFSwg9VVhmTUVk
0euD3vvXe3/rHb77Ye9t7b46jJtMSS0fdl/tfviwrB61gGtqryaG+VBLeclMZFXQwgP8G/30doaI
kfjLSUqils0KxurWbCecLd1EtCWohXt0RbLNcvohXvfGPV/KUbrnSxpAarZGGg6jnrs/JMjDQSTQ
Ccpl+FqyxFT7kUfdVK9kztRKOrPSWmTjAMnDQo8vM2dIHZb+HR+59I8jGDJ6V6Gf1zoKdI/qAnoD
ovAsxgTVKOBVS7ajIXWotqjjK18Rjov5DQsi2j2lnWYtmFiybgZkxpnF6aiyIzYjm+2BfYJ6vcVa
YjedjryjhcuMBnkz6dPdJ/eZmk/1yDUzh7OCIB1PRvEk6iEtOgvQAib6EH+rIxM4SyMwzlycbJ29
CqT+Wp4G98ror4swnpOwHkyFViNk2gUetPFEK6fzRRUEECkQNPqPRYKJeeCcLfex4Zmbr6ef16+d
bH3UmjNt0ny9WsEXXXPgrHe17KxTtb/8si5Vr9fg+XZZGFl41cMG5g1xGg7A0hekqeQi4yo+hGz5
1VR8M/5lmSPUxLyRZcm7geHC+RliSnMc+C8Txm+nu712t4Q+6VQwIYlmPaLX9eSioQkrsGpP/Dys
NBbOTmu6fX+nW0H4y6QVkEhQIahqVa8ZAC6CZug0uR70NKmtrc+RPmjY11RdTnSpkHlK4Y1tLqHi
8GmE+dW8mhFfw0sJ4JZoZgCIVt+uq55ZPTjJaCCnBrv4Otu++q30h8uiAv4jV4dIPKaexsNqcCaR
bxMbLC8aXx/xUGs8iya9QTxj3DDb7DKHRqoE01haWQY1AK+vjIoAunnOpDH4c9BJnj17RtJl8rTT
yUm+RVxGk8xtTqK16aYsJvciMuiMULYOz/2NMjyX+aozIFrQCTafGeiXXya1+w+Xt2n4VmGAnybS
x2RVNQqLpHBZjGqZwreh5V7BLSP8tFqQxJdyISvPh2kTMy3uuwYbmxsqNF/NPK2wZQqNEyH19owp
B/elkU1YVTAJago/zd6XJ7JpexxekHQ2S0u2Kveul1woBO1qm8jd6tJoizk42aLV+yjjaOAiS6z5
S4d5goHfson4savph45qf2NG8Y2mqquzvWb/VdpAMeJiPecSBTSoPRCJ7xP+29xE4AbwZ35moQIe
ETRkxxawWrbFTP9uh7/M483WytpoxLPQFBybpF6N+0/j8j6wgwtXfaw6PsfNkfjDFbUyDhD0ynfE
JLkqQ1wHBsPTJgfMELXb7PiaUNcX1YR8+BkAdp42GQs63XH9uRlT+97WnqOxdgb3vsx+T5PTzoYt
wNectIGBfpcP6gnaedioOnZUnafdDijpl93tpVvnN/Xwy2aw7Xbxs4Cb9SHsJed1OA86cARGppA8
RH0UzkY398/7k98w79yEGRb+t8pxuRogtcQ9rHruypj6OE3YmbQHJL/FTC2LF1E0TSWzzkPOxVmS
OIq6v9CvmqAMq03BZRIzu4LL9YJptRV8Gw6q9Xy+wg4tN/H1cbms5s6gTTxdHUHjIFjKJFDNNvHZ
rc1SmBEj1cKBy8lcy/jTgeNfxraHFcm98WEzBo1L++vO4R+SWXxmnLua8gsw+a5Nx7w0/CS9xsqv
ZbpV2g9AyDL1iBEBKXMLmAWeZp8YXqxQSTAhgzGXWDDqspbBILnKJ4xS5fqyyWU1UJWbps6wOiUu
mbu1gv1ERo30LM4kFNhwnTYkkxbIpLnStWRBx2tK/MHOEw7rmXLem25Q5/yDinDqgVXmsasj6Mz5
3DLO/5y5OkdIyEFYlnS+WdLNiq1RLTpQPyR7UzWryEWMCgdnTg7F8ZLvhPZ5H9rDdKy5oES9VrY1
yisCBCdrEow8u5iwwq+Pijr3qS5X4hbLFZvE8j5Qs4kTUtRoPnvm+5XwHc/UU2wEcCZZGVe5JCLk
SDKAHB+1Nm22Z545sfs4sYuAL4N9Uu2UGUAO864ChpOyPiGDOmMUvheKfp5mKH2CUvFHYeUIRA9n
V3oQTk72sU1PLWXZ/qjFG42l+Bzsl7wxndECDqC7yWN0lIdPm/Im05fReWpSMHkn6BN3918LJfV9
/+07IoEl9W1++fz5p1V5uDiNg8OfilU+266C5KFjM1O4pw3JTlY+N1zOw9x49qWLW9OPI7Bm38Wi
IL9rGu/8Jy5Iy+H5LB4hIch92DtmW1YvFidi7cFRLlW/8XtgL3YrQt4fV8YXrPBfWQjCt9Wx9YUo
fxOQrMeIj0TuMOTOOx2u+4UjOoU/FnTjoANDds1I21hqUEuhTC93X36/BzUQZ/Ux1DVOS0swMvJR
EY196C5gXeLoMRO/XrUKCNmqMZhFtPGisswetj2SdfPC5lJ9NdMLdt7IyKN8VSzUhvqOCbRyBY9C
9mOg67/Hs9VjHWyD1uV8llzVNQVIvZYMh2wrKDDlRMYv434EdplZcWzhGR3De0OALH1uO1XUTUeb
OnBcbUQxIDeDSODn9XVBGIf8YaoTUwfXmGrMJ2routRDwk++fMxrRSeqf0GHinXAp+Pa3d3v2Glp
BNU2Gr9DtXxAksVkzo5oBpE0F4YVA2ksGvQMRenJsSqsyKzPs6NNYviTjOAbiARTG0ePGYpI0p4Q
v6EQP2R3VTKnvC0rQZQKdIo6oxoNtjcL5wJVXnvGclcifhr6+C7v9GXnyPD9zvzM+o5X0GbnN4Wk
uEG2R33JziDZq/UMyc2OpAa0BnylWNqtLBOiDTaXWgmPajjGkkC2Zy9qthfqK51seTKdxWMkfnZp
bPtsfk8KTvrwMoF9AYGaZ+YDPMZc905vxBSJWw132xN4n/GCWUykZ21IBV4lgyjt134Xh7AlCyrO
tFhVmYad2kTVZ94q51VjV70h1qYHbH3YWy2/VYwxXdK4dyTmxGC454EaqTGQ8Q0fhM3HnkPakyU7
j7O5LOaNqni5zM/hR1bHMkcbT0h4IJ485/Rg92JJTM1v2bfgvzePKw29VbuQI75zoVznIR1xpBua
0R2RAlK3Nz8nieWGyFc8LIT+ZhiY34oLay6rZY6bNv/9V9HWIFwhGfh586gnqkYpS2jn5flavcZh
hAObS/mcXvZFc6zeWk3JcC3eTG5aWfc/Z6g5dt9W12hU6CqMl++BTOweI78M6rU0PuPkQQtXIE9G
g95pk/+58Xb+tx/e/Xyw96HpPNLFERfNteJJ1U/UUVS7X1LOqyfjNvQys/OGA+7OWLfSvf9vJvzt
ueMnX1BNPPBsj0Pvqhuzt0eVa3C5+Wsx9yPL7ilfWPQmHKm1H9p+47iykoxEmDggPVrdwFn6B9CK
Sg5qQcdbF7Eiz9UD6D5MVv1xWUqsf8FCgXBlSbVqvNvr/XE7MnlfGvfprlY+MNBiOYdtVYiT3Ppm
lZsvejKpdZ9X04BpMyniWnu3xIduxYpzk21cdnMs2+ZmVVt5lvYhjbncZpGNvFN0kNXBYYxnrej1
zf521PrVXRE3xbtGNZjL8fJbfKFRvgyiwrXiNE75YE4l+20et8W3qLjncRadsRce5zhIw9ryprX0
Cu0ZSVuJ0opGyH6SXMRR2ptfF6zi9IhR1z8L3kbztB9Oo+D7w8P3wUv+BJHR0S+TtgoaiG36ZX74
4ce9X+Yb5g/oxOW/X+aqgdof/DK/zKOPsxzx2ffz+fTdZHTTu7q68qv9bvf1gVtvhzHVF7PIrXSr
rFITe5DrnlZI9TCS0S/zf/4yoZv4IsIaTyLPYwOilbmlJXzZnTP6P3hdON1djlxRt9kJOfLkXMfM
PzULooC/IRVYlvPwHvQZOw+1pskWlc29Qrx486U5Fquie7yYo3LIhNr7UXhTiLqvlSYHYFMKFRvb
Ym8Q77k/GSYSsSRw8vj7+bP/sky1XRoUBWS2ZgGEZzniTmPZKpWHXtU88PvNbrA3ZfNBtyatHwgy
S/mMGmVKeq82xTRuiW32aa2WJ5s5krHs29tTEj4an/TteqZ40Qu7G5Q4293drTcaq3pmejQxHIRT
iQGkj5zWzmNQupt8cymDZ4Y37fPThIri1G3wtpLsggzvSZ3JolkGzhk2bS1x6TTNNgPYi9CZSpxA
MyFu0RK8aJtCD7eHWln8DaIJW4nnkH4WhN2RO4iXr973fvzwOrNe+89xt9SWJSvPGeDM51bKaqzC
IJqv9Map8p90+la/h0ErDoOGbS623Wn8icpj4UWptl1IZm0lcXE0mVcgWuZD5vylOo/C0fxcgDOj
eXi/fpSbF+q+IR//s9ZoAwjxqKZJakBJdtu9nv7s9Ro+6JlbRTiNNySHEtdRCeOWj9QyMXAMgZGu
sqfHzjnt8dZd8lWmchzbAKVedrLzs6hr3ZuRoEOXKXH0D5tI/X6j1mhrUsV+MqAb7XHnceOBVbTb
+P/RvL8BV52rwSdVCW28Lo6KcukGOPsNbKmlNc6yBS6tROZ1Q9kOhdBENt7omtWsS3mwjsd6/YNY
m2Wu3jPdlX3WTNOe3Fzm6++yE2zbttqMvYOD/XdvBfbVeIkW7Q16yjgPfVlAhKJ45ve++XDJ/v+N
eKj8oYoIRpljQguRnGX3/f5DwxTLK8/M5D7JdrfEojBu3QHLYUZn/o7bgv+bLO8SLwtdftvScUlP
/2UouJUYmuBk/sCpetzp3D9F01lCV+W4hLBx8H101VMXEZWV81x06ZnXT02vdcu9//S9VtV7459W
Scy95sxXGgJRHLLEwPQkh5zknC/13ivLIO8L4zpkhQN8yKCP7/Gsoz4iL3oGCl2gKxIVI2Mh2oIM
h1XdvK+x8uWVBmSWzBpTcyvQ45AdvX16/Ie1UTDHhAtig3Lrudu2+RSb5sf7Xc7KRzURw8COHFer
caEld3OO0OcO6GbjAVWZa/5y0m+fz+FM9Zuqyzi4PIH1azEZHolBffrYe3PO1lrJChr/M2SnE/he
hGncD5D9UL5pnz59zIjpxKDLnHZpQmljRvyscfep09kMaAywUu6cLxtEKYvurDsz1N7C19bW1mK4
XkHF0euxZarXG8N+1FPnHMu84ymRgX9x/t/pOcxd4e+bA3h5/t+nj7efPcnn/322ufnv/L//Ofl/
eTd0A+SaPIuCX+lWoW3eDH6cDJJm8H4UTpoBBMsAcVz4qBm8isOzCZHYuM9e7afRSDJYtRbT9tpu
ME76F/RhdL0hodcbB0gZARgz+CbCH5IBf+FZQcfuhaYFVgiPQCK/tDtUck6NZm+vksVo8CkZhIEO
9qCMwdI7og/2gZN/2KYT5tyEi9loFJ+KNjSwJRChG62cbzj0Ew63iTipzFi3uYebSzIPL/vYyULc
XJqDeFklTj7i5pJsxI2V0hH/DpmGeeaHozC9MFP+HX7IFR8Pb+Bny8FvufS9/N1VNLv4Z7RQr6TJ
makCYW893ajl6YuXJige0MEof6PH6uF5jad0AKveRNdx8senO+YIbqwb4rn5h0onLbvqHVx0nwWt
3/yf0A7j5CYASMzR1mcXTUHvagYwn4nNXPmvzOmXjXg/RNCQwhg6u2g4zpz6uYlQkGpqf1mwz5xx
Mx3WNCXvLf69YwfPtbVvdw/2wKSIT7agIIgadhORh9pHBJq52GHESm1/+XQbGGKwKmbl4Mu6C4Ub
A/M+A2Dd4y9LQr1rm1vOV3BM/T4K54Lm+6QZPH/8nKvedgrBQ/fHKXegQ/Vu4oZtqDus5zCPzj/p
dHxQZ+T1HRLvnnraY3Qe8ulrkHpVJ2uNGZIE1WMeKlAMPdnsBq77Ls3o/uBhASTz8MxmLiVeBVY2
+gnhzfZBz7npwt3aq28BBUMEn1jDaIo/6ljAxtrL3devD0Re4Y22IzQD3hj9i5qF3Br36w7Glu4u
JSv129ob+HW8TCZz4tg4gdLF1R2+/a+opX0aDel4mchbqbB/fmE8dbgL1iFGS7XFJ8eSLCZ+KrYS
/+g+9TyrmY2tebDs3FfYXPIfK4sr/O/fWrifW4esemgEf9oJ+GAXKoKtN1S+nG3XVjZwWzJDF9aa
5pEHjaRYdX8OMbPjEGDE0f4gmszjYRzNdmpv9l8BWGNGB2IwunlLBJ+eUYXoI71wcpk/3qw1cs3p
YSRuXje2Nk+/05LmX8WzCLnXb3boxF8wpahteglnM/gSgyxufXXCM+o0S9qXkpecH6RtKXB3fF/f
NpAsd2R6SH+WdPANXQW40ndY8n/17ZElN8ewRdFaci4Rdpk/oFXZgfedV6yxQjdcSqDdQZiM6c94
IDDwLkG9cCbp0smfYckCPZQ/j+88lDh0zgvVMaBxx5VjHw/yIxwPKofl1L3x1ezi6w3aYKPBDDvb
HD/5jfvAHZ83a0ex+M3GpV0+ml1A3ccU8fiT+y0Kucp+S/XZcgAxKeuz7ZyylpZ4hLOzFCmJYlr6
9iydjmI+hlCOQEvZ1ifNmo/SFzP06b2D9cXd5WUNXYsb+RnK5mAQMeTrfdOw8VVMf7uTMRszExDb
CbmnLxqQgPIP6M1Yl5K7YpqnUmLaqm6bwUOWNiWbNrswte7pKF1GBVY6hMXz5iA82dNW2ZWS3Tcd
mXwI/pG5ffQof2qaGRewT58QLRfm63mnE3wRTBrSOZIiefNGk8U4msFLJ9dNb/E+nTTYBfVH54yL
Svjr6M7ViquIe/dy26SJ1vtOda/1cr7BknObbdJS84raifXJ6gYfVFGzzaINMCClxTVPxveuJjYw
5sZAp20y74bx4GvGZQQzAnTKv+wdshPL3uu9wz2oud2B1qm4doioCf1w6YkZZAlHUXPMfQ5/Iq1K
TmRpL/tW1HiBS/BkqmS1v2M4vwZ/O4QBP9OyehOOxUWn832yrJ2fWdI8dus4ou+r5nJzQzsoszlb
bTaRjeEf9Zk7l7PcXBr+9neaTb9O2fIls8J1b5m6C1wwbzn6Dv6TGih+WxPlqaRqMey02n2i4ZCI
ZT2La/35PJwHoaP2ETzuecKA3ZjeLr2eRFeiYhoxxLuhuM2AxGJGooH0DtUU9WEeUW9CC7JKf3Nb
dHTOMhxAulM5MLb8Bqk9JZFI8+nZGEDWfg1zIhF7jpJ85glGt5BXyo7fXVV7EMEyuseeZCTPHZe7
tn0WfPHjtBm0WHYso19HtWer99/plN3eW/JtFghpRLatZ1sdLynz/kS9jL20PSwCG5ntmS+0sW8N
pOleOgOknKNsQZLSZ+0O/b9NwXjC8jdVB2dg5NfEBWZoXKzsJ91b1NiWqnpQZNzV1qz+rn3If9VJ
biKasZMVBXQZMr0ByYR4hYm0IgJWvZHLflz/PTMe00BMLmGWux6S0/jwzatvf9j7u9HBhKd96shD
Mhs7jdcEt9Wp7vrmn4hHCM92clt41YDa8lTIy5Mc5zrNGYZL+iyzsFM72Nvz+vyPWZrV5YG/ZmjA
RqorLSagmpnHgYuq3eNMoD0DMFwvw9puqmJI0ELYx/r1ppuc2TmBRVANg4giWo1sng32dtfJceUh
uBjkFlEysTqoKefUjX+2ONuox4E91eYy5i17YkBaqW7sHpNwucJN3MnDvH+49+ZgSSqLct1YVd6L
gqpr7b7MFi5NElrE00HcpHGa+6voYWHc+ETnuVffsh/szDHZ0yPdqyVKp4KbzySc0oaDh+Nw2FtQ
R6odflyfUac9UTHBei+jaZs6gTJEK7ZTNwe/uSyQQapR5A+Ox3R9aXPXdsaLDZGH5IFt98+dLzBw
bbwp1QHoNGuYXUKBmzOjC73eP5LAheMs7q9/vgyyDJ/DB93BeyYyQavDsRfOU7kMnRPglsswiyPP
x0fYDKDpR9fzet/tlAQgmt6C9So0dl/4rhu7Ky1ZPwTO1PjjFC7kneeN+/NBllUlIrGpjLkIgN89
8+vTWXj4GM30LcN2liJCSZh3MrSxseYAhU1HizTwLqD1NEDIiZoFwRmKVdEYea7Okf1p/xVnAEJ0
SgW7e/R4k1mcO2dvGrXFrQ2RkST39iuXcyJ5nEn8481Sau7kPrSs0t/AADpbaDKf3TCbBbgcxIVv
aqbmiQBg9M8hyalW/cjO0DHb3RgHUzGUskPZn6fOCWOqAssRg5uhuSVApUchL3DIRlnUA2lOxCvE
4nGOUDx3cgAwmpMG6jUDAJZFrLzO98E23wxGydmOxkqOuxrdX7lLTI0drnRJwQJD3QxAdHMP76nA
4Z8r0aBNKiAmSS7H3JDcVMtbyLafNODfCLxamM20B9AleGNpjs4zxpH7A++EKiJfTa9Xqd4j5znx
4sgKBAYBrkrUyeaCZOhwcnVOH3WDUTQkqXFkDBxVOhyWgxpLOVVqgbUHg+D0JjhHYi3bzErnKju+
+dPrbiEsq2aauCKBF7kivMPln727ynRlI8gwN86kUKNMni893R+3ZzR+OMkOT8QZW5YxBCvVZ9lF
qY4TLkvfzjgPma0+TwiWzNfK5IGmgqRS7/z9duKQP42iL+hlHEDaC2dRb5IgcwyQtoophn7XQ+md
mG1HIN92BXIfDwk8gtnHnkDe6VQaUVUe/wPOfPHaPxfm0rDhcCv6T+K/cXx77M8vsD66EXuaxHHF
lcVUFIzMr77NCoidN99TfIMOCHo65jETqnBCXsNLgKWou2YJ0tzSzd7kTi276B1OTizhBjHjT8TH
QTtJfeAXHiQeDjcjV2euqxjFkaB2LUXem3tnDTAm1TEU9gtLylcsbw6pFF1FR/FZYIliUFcM6Fgy
ASYT1j6ifUchyijD08z3v3NPgPQWpviGTk2ghhLqGapnmhlnljyq+KgWI+zzuHyfGg2nk69ECRKA
9ZmbT1fcsb9d11lwAvn9tzXToNt+dlc6W9ab/yN7gRzfLSM7RyCN0ClnQw/WdZDrEkYhGQEhEEHj
wGDgT5bLV6j2A09+wN5kZXUH9UlCtxqSLHqbKt9mlRBWuq+uwnSyDi+1QQRi72vocnsrN13ZLlMS
/GExeZMMouVUuFarGThUrhPOaJyCFKPknAIcC1nmwemjT/5OpLwSO64qcLEELK4HBNYiLu8SOFoX
42WERCKs9uP9nO/SPMFZyHTPe5e5qEouFUUTXwblx8qMEyvkBz8B8z/Dg88yAJTi9eN1JUY/G2Jz
qIH4oNGtoJPgthH3nCKtJ2MD2KVf0BZeWwEDUDo0aTR8nGPZJHn8onuH+qDhcqwu+Hkm7XaB2nEK
pX0pdtI/EGNb7L6f56HwmQO0qLkbZv8oqd1bgjrX6VJkbSZTTVdUYShu6TRXfmF33tEENJ/jE6f5
jBUlI5kqSuRbV+S6fwKmSzrv75ZpeZ+zAjSXaxWN5s5N1TYOWUcBS6GQqG7AyUngXZ4G6WI85iva
uJwrJ1jZ/YpMF7pTgCDc4nVMzpZltihsDJMxJTem8rEXc2QWU/QUxfp/8UhqH4PvFHYb103w8ZdJ
rbwzyzuyatKZ0k4MTQaa25goMScQ4OQBjUbwRbB5V9ql+3pyTpfW/BT2Ce1Nm5PNl8w0t5eO6Bqr
d9p5dLy5d1X4ZkppyTdN5r7OLJUZ4xjOXiVXk9LIcSZ9TPfy9fAIG0suwOzeLGNSOYvbfWLUffIS
Q/T3rMDsMImC+w8e0nVRyCG1w9GCugGrZTip3YObDoh0huH+VHlK473dS6Hp3qmF+6sEi7ekjKLx
3pe5gmeFtVCNTAh7sKRVPsNNbyE8OZCZP7hogAUFeyX4T4rUnM/MHGnSqR7D36Um+hdyi6oTyqFf
Up9tLSTcKCfv3JM+9e804vahDJGthHx2gUFJm6zCJJbtLYi/O0eYoWOz0XLJAT55o2X3coEh8M0j
q9bg5Wg0du/KwOZM4PtNaPwW08DN/mv0RkTPemwGqDvQ90vRRCNHvqNmH7tJZKBPBNlMFmfnLFcB
E/WMbaiKPY/lZnh8FboAj7fyLqtMSpKXJbBBxHxLu8QODAivjFwjYd9lhPt3MmCIUseHGCgd1JLm
l63QkTE2UV1ikCkNhtaD3afLNu6Hox5bkzmJTQpYVMnEVnLQPWlHI9Tg29L7bnf/9e93GFfJqOGU
qUhoUfkpjtD+hDGigIIRwE1HMzxUVDWO0hSY3PfJ+pfbwTpq/CG6Wc8DX3L9BvSyRHeEfEI0sbIF
q3DLPmlmVTglrkkR3vG9eP3x/kvO7s1aspwoYkIdfQqUDUYhmClXusEWBNJtCemqp8QNgtT7Orca
WxUqG2Ftw4I4Q2CybTZWKP1F4CqIpHzZdcQ6IdAeP6RWPSdEAqm8LidRBPWeq/ATB55Vbkvj6nOc
KVEq07pPfGvNH3khrnIGGTHJVdOZY6R5aTLFFaKPV0RzlFR19M8AxjWbandFFb8/t+qNpfpS9ceC
Bq43S1l2zwGy0VOJEZpfbnRON/tbg+2o9Xj4pNN6uvlsq/Xl9vPHrfDJ6dP+s8GX0fNhx4GFL8fQ
ALwR0qDR8I2e1aH9TYnj3hEXrnA67dmwKS+HEfLH8DSwDoK9D5tVToX0osJBsNQHr9JFsOaNX1hl
N0TYCS0+blSCYgjTLe01eTYqN5ITPLa03M5O8NI7o8s+kBuTp182VL12/Y0bSLdD0/bn053N4FsS
w+ikyyyence/XozGkwRBmWljiR9lvrojaSYaHLu1Zk9r2ZlgpfyKh+L8NOlNkzRm2sKu1auDMOYQ
IBG4+Rdg4NDldxa1g01Q5S22FhzQjRgFj/HgOX5vm1cPTczCjbwOmfAHP6ZNIf2bjI75OkFGrYN4
DMC4xnJMUL+vLiCm34D7xq2/CslyHF4bVLdeSmJtNGCYPMbrB2ean9uxA1tIh+v94d6HA0VKPDJI
c0tMaoCgQys9RjtjDv8meB1Xkd7cR6ZT/CEQR2qFVAPhGKkHZ8hY9mskVBNZNojU5Efy0OTRKk5k
TdAOCj+eLmVQy77h5D/fsmBQ2/34LR+DB6KsZHbo6PrH2aonx3j98qXCaetJVB4XPHQmVn8xSWZj
Yg3/GfX4oqAbYonzRb22+Xyrvfn0S7i0d1izZO4S90V3e+txZ2nSTs063yZ5fcOrxjxdqYqytn9b
p4CWTN+9N70AfEDWwfybeyo7Gg46nW73ybHXJ/t0pQ7xp4UTgHuXk8/3YqizdAUH1QBedNmObnrT
xeko7terYgOawe2jR/LynpKN35SH2HOm59RAuAcdwNhgs8NRE08CINQuUytUItahpmN3J2iNyyZd
pdXKOolbYbT5UYlLjn6iomV0TQJBPFnZCeeecUCcGSUkuZ4n6by7WbuPvAnsRht7tToHgBbSiJSY
Y93nNy43N07PJKGDj9hfxam8tCMgrni4SNn/i+qo/GDdjmk9OI9IOoJzW8piiQ//07dABssrfCuK
Xc1ESLdoKOTTfFaqFTgjdlton66vXibR6Gb11cuSx5pK0lFRVYOwEuIOepn5cBZNBgAOznkgODrn
IdaAP+Q9MozPWJ1VmSYma78bSKBhE5WYCGsMtFtrHGUx179MYF+Aiw1c5/gX+1GXfSPq39JXR106
V4VjcUX885lNU0bMXFkud4TBwZmCPTR4UyIG5zSqc0gNn8pGhdXMhOGZ5JPN4HQxDzbMbg5i1gRj
DyzTMiud4Fs6r+ZhO3ft4w7993Hto+QF4kNFa+UrVbrB35NFMF4Ql3YaBWezcAIdbxhIISrQDqiG
nVX/Q/51VhEeiPEvWPlL7uhLuI8FH4M3ostxmv7olOKM7wFKY2eZJgG9ToSFYx1hlmZ7aTfYkP23
gcmbpw8bzEvVvT18NKabf/B/ZXP2xzSTW4Y/5D93bX/blr130v41a7PzL/jvgaPx7MYPGg27HSl7
L7q23cngh+hmRR5fvQF6DOZWEHmmzu2ymPQM6G09T9iWsFVTumr0vIoH2G/aQkuFp6mT1fmocH1w
JmSYbXocDNo7iy8ja6eD5v5yu0dN5KegHMbTwJy5+NOX26DvGTac6EPyvzOG6zQZICxGwT6JOeNM
0RnoJ2PVDhbjaVq/rYULOEFfwiWaRVvxVAynMQ+pdnzXaOtnjQwhtD0TP5fajpsGPLngqOLo5q/n
p3/px+/iv+7/+M/9zbfxX5+3b9Gpu3Z/azSp3WdL5QmlGWNk+DpVC/Hi0hNkVuVQSwJ/qb4KtmRY
E4ze4PWB7EDaPT/s/X1n/fZy+2691nR3bDS5rKeNCvZK9aOsiBbGOJ5wbtTfwmT5fcWClTBcS6zs
NO6HfoJGtHu83lbxW1INdHKNlVZWj0ONLu1WCNhDKz4qtXkZTlckMpwcUyIOwynEzCmA/2l5oFT4
ZzRL8GwxYdN5Uc4pyxjIGfwQTz9dpOdOAj/EWzcllzn9WICkwsQ/VTs/GzGsg39ZQj8vgV8/zDlr
QdUBey03wE4OVAS+1G8ZkgEM7RjeM2gwK9coywI94XCvTubUKF6ayrSi69m0reXkLP8tTrOZiiVw
y+Vn0SjJEQMODblnBTDpO/1n8WCn9hr6yAkjlyGpTlmO5BGywVsLDcwIjx75z+BLZHeGRsoLXUuu
IKD5BWCC6WWh2rloDm4RneRw7E8bxLGP34y1Y+tHds6hg92yhz6XXM5341Ffb78M+gD3EFAfZ+hy
GniSHpelQYQpqjdIsiVP2ed83pQh64a/B8S6rmkKkenQBNlC63v0uBlsHsPpoFFyEvIOyysOo/Ov
H8ZbjtLE/9Jgnt6XC7DqJInTl1K4N/HZjOG5V6RzSBYI4c+qP3undBNDk8uqowrWwmMiJM/PUsQN
LVah5uEd6+dmyumrECDFQIhUwrHCZT6J0vrB3uHh/tu/SBKPaidEy6XUqU90c503VsD8/x9J9/YA
vVn5fKr6oI+I7IlavaFLWExp9wyirqR7Wm7s/LRUGu7klM1Nto+vowGMJivu4+g67M/F7NWD22cK
8WAeq++Vs4M/C9ZhTXo5S5JBui4w14c/8XHu4o8xThZ7oo1urA8TYiqQHHJCR+syMjC1on25jOka
RetO+FUh+6X6a7J/Picz6l3FEzDJlxKcXqi9pqmvcblsdzp3D9c427qHi9HIre5Jh+pruP5a668W
k7OIVir4c/BqFp7RX93g+2RCl+zuOEE66PM4ItFjvctj3nz+5TbR2tk8SSb5+YoCzLtx7Vvvrn/6
nFyGs5jEKbfrW5iJ6pFtF0bGkTDUKQmMuApvAvZC61rHMwUtQPN2KLqaTedLHh1GVr7IenzvG1G+
v5veaErG+1wHlMtDRQ3ohj9LiFKf3vT4g3uTuz64f0+WTvfz3HT/DhPyfPkCP65scOkA5Z71a/0d
On6nBudimijR9/J35/EEZsl+WSZFFUrm1/79ZNzGkK46nPXP4bENmS6TKoBR0CzkI+cOQA6Sz7i1
HCS3JrxGheL3WJIYmZNweEnBtQr+uCwvuAH3NsgakDK4MBt6GbtJJI2taqxvOtqPAfSSTBcjOgjz
Gw6grqR63papbO8xx1Z7a+bEbF3TXNLkO7e8YaCPhP/2IIxSSZZZ+5bYy/45JMsx7ih158Ey7yjG
SJl5cEmFH6KUFfbB3mU8Kq+XizrMvnKnWh3xa1OG1OTwN5Uk9Zt7IGgEnDSDoaGKWePl92lppOX8
2skm7n9ne2EyTAK2PjhbRCwRBVfnkYRd6oEJ0vAmrfSClmlvBm428aOiycUeupTzNxMbcFYw/587
Dh5Z+bo4jbE4d5S1ZyDKWBFIneVhx/9ka5z77tViagd8/JDr2n6qlR0vM/meW+AuNnzbeWkc2wqW
qF1y36Jd2m/njaogbFgeiSGMGY5bQB6R0SPhbZl3S9HkjSZ/Yi9ML4DfJ7kbV/ZfyhxuTHZGx+nm
SFao96uI4qZEpUV0GI76yewl9Cg0waaJw7+/3zvo/dVtopFTSP8Q3bw8j/oXK3sxwhEnGrBuEVE8
VkvLjkYzTsBbIUsZ5BlIKrN/rOUuhw/5fPA29REk785mXhkz+wc8xTPHUP6ZBcg+IuL/6NFFN/jg
UL2HKF6g6rs6v3EiQDFNoqnGYstTV04olWVtv1h4rbyHk4vKpWWdfGZopz5VFm232+osiVKrgA8g
rk4840CeaFGB5HKpQhL9LG79q2RGs0DMJccVRFk4DTz2H7bwqPY0ScZ1XazcHT2DkwMmMHM4YNNE
vQbkGecs3LMj0ET1FsA69+5d5cwj5jcuN7NvWO3/+Pd/Mrkbf2gbyPL17MmTivxf+reb/6vzbGvz
2X8ET/6d/+tftf7yT8tE1p7/7utfnf+t8+Tp5tN8/rftJ1v/zv/2r/jvsz9tnMaTjfR87bOcI5if
f63V4hj5OTHReaSRFgmrcyLDvHFeBINE/FgG8Tyoz6KW+SyZUCXsG9loU2MfJO8bOHi56Li5eRSO
dTNmnmgoRi8GuCKlV6pIMflvZ+1c3+kl+7ZRO6ZMF6njNMy/7ZXecOJ2gzqUOHgQTS6Nyx8bC1ls
+RM97V2GcPJjXU+cBqMkmXISO2pLpyyZkHgxjSwYJSJXcAlLDKIo+dwY9maQjyPn6t14e8zYiknu
Xu58fqv+By/fvf1u/y9I9NZtqUPR3drhTu3zlxv+FNTWFmNkTus8e7Y2vhjEtN7ToPb5YS34+BEe
SfNgc+0oaE3o2e33VHe3dVcLjoM//zlwSuNFLdj6emMQXW5MSP5d+2GnVlvDvA0h7m0g16RHb9rT
m8D9MyvgvMmeYG/xfU5dGVKDQ+3DbfDDzufDF8RyR+HFi+BuDWGKpr8/oBCNgorUiV0YBBtB65p6
GLTGIf07pRV+TCXDsdmCaNoZRPCRs4Giss0G/Mqp3n9qvS+wx8Q2EfXPk6B2JAt57FSFszDkYNR4
IjsmHiPeL/j6z1vOl+yYEXToMU37hodwIKVkEYbx2vu/00hICh9jj7Qug+kNbYvJNsZYeNpYy/XL
4F18/kNQlyL09/u/N2paMB6MouDzOoLFgi/+S9oo7Q9JadNgPVczBJEpTI8vpK+d9YAkqzfB/tvD
NQFd6dr1myeL/nngVJwBKJjEBbrEh+7h9Gecs61++MvBjgONQ8f9PBqNmIE0gbc7By+3OpvbeEl8
8yAFIZouZtMkJZoAcZbTBdC68FfwpzkLQXCYKhFZS65ano3ZAjTSKtBJzfexYUeZGQqJha59HrKr
Z8sNlmYYtY+tloU4Mw/iM5KZo5ahXWlDR/o5/glQ1Qua5jTsexisGds9Lps9Z5YS9i4OR4HYKXVM
DOVDX3Q1tyf9D1Hc9Y/rLeOmO2BzcMrT1gymYKfZ8ffd272AkxDRr9nZYhxNsvn68JJW6EXw4bW7
UPkVdsObzSrjy8/r9vCVl/1I0kTQGgTrv8zWaer9kbslX5CwUNl8FiOfNf66tHGn5NKms3Jew3Jo
sOtxGdx30PyvcoeYU2Qw5Ec04H3x+e2Hl90vnJBJuio+//Dyjp6/pue2R3j6+i6rvb7my6OlR2iz
83yTj1DGBPD5mE67AfRro6ilG2BdvY/e7r7Z2+GcNuu8l9LAAw0sWwa6XbMFaHuP8/Mrz5yZ5ZM2
oPd1TRLKNLrh3mC+4nkOnqaFCxb/a0ANW3JN8jnlP3BZOg5CXiV6xXx4qReRVlr7/L/WpGb3sEvB
0u9fV35vF02KrbJSW50vn+Kl0IrzZEQkLyNjtEDDUXgmi9EM2LXcoYheA9F11Kd23/+9Jvcd94ur
tcUasm09aCC6Pf9MvEnmlBMPdj7/05qPwHUR09Xa6lCd9NrjGpiDXHJDvAgYPyd4QuzPVUi9//xP
L3zyx0+lYto2/Z3Pv6mgjNhEuUPG4ECfz/q/w9kcGp9VdGHWl090xxaGIDzLv57/N8nf/weT/x9v
bf1b/v9Xrv+rhHifGTzM/pj1XyL/bz/BO0/+3+T1/7f8/y+Q/4Pf1a2fxNScKG4SZLPU0w1ekpg6
jhdj3DlhcBnP5gtiQ1MSsaNJU+AIiPnlFNwkLiWoL53T7TzGI5MImnE9WKEbfLuIR/PlKgnIzvRf
K/jb5fA06D5/HnwRXG9uXlLn6k+edzoNeve14WZIVCdmHKE4P719uZ4GV9FpiqMxB2hsPDdV6eN4
eEMXNf2Q8kH9aedLqs+pbjpLrnF947eUgY1QHJhNZVQTCRLPt7a28aWdoVfR5WGSjNIgS2xFZbaC
etbVkO521JeywqCfJBcx8iNQvexwKyYFkj7AkKWQcTjWFJdSN/Oh0aqIj+Bujg0+LSy9SKKhBgee
xm8/vPv5YO9DD6BEvf03u3/Z41rjCfC00Aegg87iAXiRoN5qMTBFi2QC1vmsqsL4vTclsSwlPd8Z
RKdxOOme0rTRAMetlKShte8+vHsTfH5bLH63xvXsvn/f+2nvw8H+u7c7m+2t9pO117vf7r0OktlZ
G96BVmuVtnnLt9nsnUuf1dJTUQt+WTP2k4rPBxEdjpjltZ2a3Rtf6GYqHJiy01L32m6s0KjFCvn8
1hnv3QpfSnbodKe2dIVra2t7b38KXu19u7/7tkdT/vZw7+2rnUlCA5lHs7AP37S1Dz++pc05b8Ga
IwA2aJ/4ZPNQT3nQwimcJObUtwDLPyYhlE6H6XDfzNw1iIAe/0mC/3XOspxEo1Ex3w5pkClY8Ui8
XfXBIPo1vFwQiz+jsxK2+tEMCaypgijVfoLbnA2DjctwhoSyG9TvDclB+khLjEj4SKnEIp1tpOfh
LNrgPm3Q/7XP5+NR8U08GUTX/G5t7eW7938XEZDInBTlMF9W6U5HqdlmLS7D89k/HyeDAOzY/eVl
jfYP3r/e/fsO6CY0fDsb8/F045zY3OD9h3fwfYV+UZ6qj3pw8PLD3h4dj+2nT6+JwF5vPV77kQ5T
sEm3/WaX/3ft+73d14ffv/x+7+UPtHi87CQs7mx3UvoJmMxkMd95ih/cmdY0msXJQN/PojmEoh1Z
o5dvXgVHNV01+Da0+gxYLpbPxWxEc28VvGEaLF4EC8QTsTPveiF7IIjsBtx2N/QYrDcD06HHjdox
Tcvhh7+/f7f/9pCavW8Wqfz/DPyf2UV/FP+/jP97vNnJ83/037/5v/9c+49h3DIzDCMCThM6q+3g
Q8Q7Js3YlXgItixg5FsGUr4iUpVcPcByweqPhWOKeL/z+a1DZLotl8rcrb1WqkNHbpScpWsFW0Tt
8/f4n9e1gAu2/7a52VpM4mvPSPHzzud1EeI/vxXC1W05lOsOir7+gno2uA5aw83G2vcP+mCrsSZK
B+3C8+fU2f7FmmVGW8L8Bp3q+uhuY90NXfD9adAK+1BIvN7AVeZpXOKdzgvVrxwFfwpaUW7cG9S6
aJqOgs/joEWc85MOFG6DRDUSnfbWiyCmAdbjLzYbDVWsfEbsZCC8a5pCid41Nygxf8w6Mr/HHKUy
j0zQoWHOcZFN6yUNtpNYluGM9hc4VWauQaXjmfLL4Kt/3EdIWjxpr2mLrUGcQl8uczcbnjKRBx9P
kywJXGlKcWFCc5tMr4IWVYmdNUmuByGYFPwZTy+f6ixyvd48Frj7/C0cgM93+HJunmvLPvVqFMbi
8OX71uv9A+J1cMlsN4eYkFm0SImRH8zwupvj9blO/tirTiwwrEPrlNhbVCelJ/g40BMDU09Q/7w+
GAatczkcvqErvLoI1t9+2NnZup3OaAWDzzfv1hvEreUNOJ8Jv5XSWp4m110VFwydOA8hPwULUA+2
F0xDsKFI3BFOw9N4FM8hEoF3NdTDGHSlwhdrGeJEVm2d2MMW8sk2oc/06xoQCZlK0jlV5HLm2QY2
KDt9SsXtNY8XdAchP4bxTDSZ8lMjjOyNLrrWVku1rfT+kvbauLVgCINfrFKw1TInpcWBKjunYRrT
3m1hTlrIW09VzHZ4CdyvgHA/R7WnizPa9GctbO4d3gklL7FpojTdsXsmKyQKXzhAEU+8s/5o3WtG
KHPLoL7tdJqd7Gka/5PElc9/bn7+fc1yX+PwOh4D9sirx0zDMArnC+rKzuEsnKQjmLTfwEP6A9Kh
z5yCGTRvS+kBBJWsyvCUvuiejsLJhWx9s1QFxbJRmzoqWLvd7ZWEgxENXgCTGqNQIWnLpP1lirf1
n6V5/R/jv/aAFX9icPwD9b9L+L/O5lbe/6fzePPf+r9/yX+PHm30etMbQXnvrdHPR236udY+o/v4
UXs8WHu9/3Lv7cHeWrWCbc0IEWvqsfFvx8r/af77sLf76s0erfMfbP+pPP+bT7aePi76fxJJ+Pf5
/5fo/71zvbYGhfogDR49ApCX60zQtMDbom3OotQF4ZoDxMH+sosdShRVkY8eCf+P1AxpNBmsCXQs
C450Da/PJT4yoeY/cCrJjYNkQv88egTu8dGjd9DIcJ7njeCv0Wh0Y35w8udHj9pray0qJkZY+ohR
tYSLrByH11CAbHptqgTBN48e+RIxSSxUJ0oIhJraekfE1KRwQW8FY+gCeSI0+KUbEEt0MW86c3GY
TIPNDnWDJziLrf9wcMB12JItE6nEHejSpBHFTWgyR5jKpiTFZoRzTJrCviKIK+UAGoZKp04QN05s
m008CAY5CzVmRghK+jlRdCvyYzmgVVaVsrG2cPdyvebZQFNe+u2Ui06J16X/S+FeoOgVtPzWI5M/
C1XKoykHvM/8hhpMEPeDDRhOaL7rIXH3N2xRn2PWEfOkCyB29qtkMRoouHoDQQyHDAs/kYnjLUcP
ffD1R4/WNKL/0aMfie01GxMlASg+SdJ53E/VcZNKr+2zaxTHTyBHT0RSzmwQwewhptNMUEmpy9Np
U7eHjQSirplLU0wl43BCUgOnaUVnMcMtU8mguTaOJovWYBZfRhP74awbnFTfwye0/UXVco+mJfj/
/L9os/SjCVzg3uwfrq2dnJys6cbl4/vf/4//E/7//+3/HRSOgPNODwCvbFDPvGSaFeetUfw2eyDA
gXU9L4i4adLe/O//x/8ZMZ+ceShVBBPakhyQs/8q9eI+xFM5njj+xI74qHU5PaMt8FZisnAoNztN
KfG7/ce12cFTa3+ly+ZnHJ2mvv9/+MN3aWqdMV6CL+TF99C3Q3hMG/e1+X+gNiFqIIxM1tZcK6ot
Z9teTlaz2CFI7Eqx4dYamzyWTFrQBmItecnb7XaDN9XaZ58B8HAeTZATaLMdHH0QFQ98BNPj+meb
rZnzoLG2RUX2ZVPT2y2zwRtr2/TiOxbPoYyHr9RiCrpKMhydIPxL5bdVgkeRFhdp4U3r9Ib/baw9
plr+IpFE4vx5EQmpZMgPquExLEt43cJr4Dq16HWLXzfWntDnP4taahYNo1k06cOLlOaPCFd4KiZQ
NtZRVU+gO2ot4pYt2uKSLSrJlSYK8vqUan3t3BpZ3VTLUz59LX2V1dVYe0affZ9cWTI4u8CEPmsR
gWxxLEeLnzXWvszmlL3SbcdBY5rBy9f7TRuCRzV8mVEVp+tMj/qjuGVKNtaeU70HUX+BCGr67jnQ
//lHY22zw8s1UlYAgv9iyuvdaTG94AnQx1QcO+OHCS4ydUllP/w45SFtbrYu8K4l7/hTfkcfYr8c
Sigc3QwJeoYvtlpz/2GDWINWi/fjJtTX2Z5bW/sY/Izr5CORgwiA8Njn9ANB38BDpO/s/1HZH08X
k/kCDMkrNiAHQNWl62M8ePoYT8PZ+OnjJuufNtLFIKGqeNkFL/ejuS/i1LkP0CJu3XgoGaoUx4lB
H3ehFAm2g798G3zYfUPMFl0+uSpfhlO6MkGct798HLz51lw+wRZ9ZW8gGvgT1IJKmaqwkoYOOVCJ
idLETFtpn/vVCxpxoHnplAZ/ZA4JIxc8QtYCS62JiV1UFU9gsVzDPifaDuoYQyM/iN3RyFAXpG/J
sD7kY64Fl4Ot5gugqfAT4CNi9LZieaywSX+n0tDlmsc/7b/nCdfnNN0Op4pbDk3dQxM/BjVjUTRr
pWl86dU7416NinKkGF+C9c19hkvN40QL9bx59S3TiMIkmhcu35n/mBfmPWJ8P5bwnfqV/xFOCh0u
pRvMIpCozxu6vVHNhOSjWx2DPpObFwACgkFgsxF8B7Wzfrz2Gc7OYhLCvXgAVS6zZ6qBhRMD9Pxf
dr581hSLQLAeDmjJ1k3K4TNixsRH3eheG90VuttqWS+C1k2UyqV1yBYMQzCtFDFMoFalRWsyfAHx
f7MuX2ocvi1l3h0II0mMN3FSfehF+YFWlx3t6Szim48ZLprnoUMYtAzwFbIP9fXLvTWDRuV66TCV
hex2DcEAal8RyxCnC5gkVfQBv6GNS/Yl7fi5juvRI+YqzQSdENed3tB9OTabDWH4POlNjscHM0Jz
MUBCSocRkBYCKHinbTnO4JTRXYc5xl3FTDSNU6tv43L/i64fSD/1CMeZ7p3ZjeRlp3sYspfajh49
UtuQWWrDv19E0TQNgFnDYEsTUwXtikvsozaTLf4T3SKOKg1OZKyDVn8WDdKToH7K4TrzhJs6fP8G
2BEzjlKbcaAIYFiwWd9No8nBwWuzAUHwxfTAYL7fohPs/870DM3FE4ncz8AonHlhFbXunUgjwI23
vfbFrDUuUBmJM0upsiGKFcugEEzNSdLcfysCOVIZGC7NbCG6+NBfcEYvSTrQLRGNTyOAxxnSQD04
2SB+xT9KG+msf0J7dy5bL7WGPd6Nrucfw01iFzNqE/uLoYN6TXGRoH5SCALsXm61n7QfnzSagdqb
c7MmmggTw4KX51E4ooGxqYZE+Sd8tB49ks3ZGoTp+WkSYsfIUso3fINrdCAJDXSjJeOWTO6c5pSz
qBPJpTsgOI2IBjTaYNr2zdGk9kl6w7amo+R4hKTiEuLMGJ2tdvCdZgRDUCQH/9EeBKHyS7aFDpXs
dfa5g4EOkqQEKuFG4b0zShNdZ16yaN7PLVk8iQFVxrypqfJkrY7rna24p2I6Y2tuo008DtBeZJ+w
cw9HNxKvsn4ZmYYYiEtqov0yjuS8QJ5v8yFZO1Enm68w0V93QcU3TiTIMWGbDM3cCZNzjJpEcnh7
ARydxiqCP07ElUOTuSu8g09WofEcd0o79e9Ql8D+hsbXDCfLJw4odG3cep8F+b2ytvYzFiv/2Gfh
6ievdg++//bd7odXvdf7b3/YCRfzBBt37l0mssnW5DDRQ9qkG7LfcutEXW5DpD7RYb7Zfbv7l71X
O+uTZJ1G8sHumkK3zHAFa++KHqWsGCsU5C3IGhyeYATN1E8MkiB3pP3VIEGOnK8xkBA4bAMZ0Ku3
B3I25OcVnX68DBwvODrfWOHceWyBWgh1kxPd5NBBNg/PIiUj3kx0NWzSTqEQ+UEi8bThnCsV7xOO
OpbzgHMrLERu2GprFtknV/UoCi85DzgdJChlhs5JRTP5NZ4kJ5xeVO+zZDiUe8gpd/Djt6/evdnd
f3tiM4qb2cYJT5R1dhwePDRAPlyz5PqmklDASBvNg2/3377q7b569WGPGDprEj5pSsRk+XfmWPwA
SyjL8sxZEVWMoHY6jc5jvXG5C11L36HAJaZOJph1kMxVivSAo8XPXAWwaAbamRRGV/5ycX5t7Tvm
t9SH2XBc7WCP7zlPcBeqzJ4HuAuwvpCC4bM9CY5STZXy+D75nrr3NRSINMoDZDQ+XczntPBEhV7q
0imroysFuqE3PklIfKtjF05hlqd6UAe4FtmScwSKx2fnxITUfpww6aTWTF5b1WvyKFlTSXxRPFLN
eFv10dBsUoXSrRTsi3o3yL1uUJ71CghYF8IE9QDzutkNMhiXNPjv/9v/zqv26BFY2L2JweUk8vvh
NTTuQ2dlJXWNZdxY8DNO4/FcPPej6xDYYIGh9sWMUCfMerpNcWo73IkkVgVHj9ubWKLNFm/UxWzk
rc22/ymnMjbaJ2UOqcKfnEcarSoQi9J57JrpNApZUYihQfyLB9FpOGMe6L23dnJ67MzLOnCcrIjB
ToJR4pxeCJWTy5KZUOkAi7LZOmwV1wESLrbZIZOj1PhBDaxuCUIiSwa+VNzG0pFcN490UsD9fYCK
f7ffx0B0foO6ckeX24ZBbNg538Kcb7UAuEMUIZZgyJC/t3O/hdJzauA1bc4FcWuo8ySanDR03j9E
ZzQafvrjwYms1vK5tPOx3c0Ckh0kV8zHdzFLiHLIWOcPzoOeLdJI68sfNtkFclBMeHd7jTOO2JxJ
OU3P90Iqiqoe0RdUqhNo7rYxd9utOQrw5NHmgpaM7p9WPODtKwASjd+sVaDWmIA9biWmllbrV1sJ
bgH8g05geX+r8oGae4LmnrRm/ErGwq9NG+yN1RJJsMVIdfOblpp6Gp7SolJLQa08RStPW7T7WNHp
9N9skMdd2kpiQJJDEhl6JEpy43cejq4Qu8MpdMSKx15ockplDcH7Ne2eEWtJ/M9I3oLoadJgrdKe
kdXXGe1+B2poFWKsvB9Dopo5TQ8GphHdtUPd66xpiCPwQRL8QZIYX2NPuBdPts0Up9yWf8iyU/Wk
S32XW5cEF3sTq8idNoTsm6/BphuJDXRuN/OiEr8whr5OBcIYrLiR7ubhKVOHvyRGSjVmy7p7Jyj4
HdQPhmIYC6MxL4JCxJP+aMFqxq3vdpmGvMTkQU+M6u2A2LjpDNwwGLKCYieUbhB5n8EL+THLgW7/
wvQiDWo/nycI8wJZpWa/QcZXwPO6m0A447hQ76NH7+0CwoPQdgqSbcntz8KomXBzoeyzRRMWTLE1
YnoX2CocvcXHk3seQ/xCRMuE8WXN4F/BG5CtmUGdNggIxJPHLcNuNRrZfnjaZQMxn6D3ziYUI6lc
4Niy+E0XrfkTl04UMy6xXrmpscbTVctMCxbuNOqHC3b8XlNMd4gLWeJupuGRnAe9n9t8TCR8jWd2
HF/LrVnPG7OBUxpe0CReJcYajtqkO801/H34Uza39C+9uMKyCDQ07e8f6BftIHNBZ/plM8f+ORJm
biB3h87gs67RV/zZGrExm7gYuTgbiM8ZyFb9nGNOl3aTmdh/MGbJDBcALN5VOIGTAILew3TtXUqy
FEtEe+PxTZr14Muu8MxoqckC9uhGzvEHMetHxorOKL5MNZ6V2oT4zH6LY7WYGjYItBHZdpRvlMXC
0WOBiMqpmkNYkiERgQHIbZ06ZwRp8DIHOjWD4JCPGJ5pS9imthXlbNiYjooePWq8UCSSIa0FiYzJ
9EakQ+mKxDhOb5jFP3k/WpxhRg8WU5ybjVdab3qiukmPBYEzQVBXR4KGIRMkxxqpsB2wjC/HDCGS
yKEwZX6Fv/2z4dQfPWIoKWUGAPM04q3KwxFdp931vK3FP+E0Cvqsch00PZ7OL8IJG0QUHtMtP5Bt
JOULjiqs4vNMtL5jDsq0A5OokRFuMIIBE8N3GBkTBBzfqUeVMDnGf6JttqyK5iqchnODaJ4N94XI
XoJhLklMRHuTJEz6Xtqz5xMGzvOKfloOj89DNPimMPm8meCw0W63HVqPVrg5HmrKm5Y1dLymOJHQ
UwA3WpddOpk5AZnxQ6sySa5AmEXKpJrXU9s65D0EF84G6sMBOfgUsppSCiLUdNxlwgGXHnBSRodc
l/iWFLai6GqZTRO2HrmdHcn5MZTlVSZs0WCRICVnhkQ59x3Ldpi5H1V0VB9ygz5aJuup3WG5yOfK
eiTlWS2SaPkMgRFjDocj02SwSIgbcmY2vpWgWQ+j0ciLOUu0IlTJ3ZLVXyZjBoe4wUNphveriU2S
/a/d4WuVBzwTLDozUl2PFLe+aIbpZlszemIax+vdt8H+e7F9nNjEqidB3cGzszrqplckzmmwlabK
Pc2DcifM0aZh0Xz1zTwcXTDrnlldpYLTGzPTzB8WqmK9ZZouVP45ecRgcO0BCZz9+UlTIctmwgPt
vzd7hFeBKB/t+XVOQGcAs8yqrQVGfEMX9t+3aY3lzBf7AEFxgVRhPB20KU2oxszc2MlwiAvcG8uh
TJ0R42JYTcA1WysPSFDwKwzSMNqhn8TDXUaW7xPzmlVrAKQ3ZhExc6TD4kpX1mAgAjwBYKmjFnWI
+wAywmvIQ0uMcApNmI4T1dgd+lU8beElKyCj9Ov2V/Hga3fGdduaaYaOIZybX9SHCYmq4KagctUx
8FnQNKyBU5XqG7gv01l8icXef0/cEn1LYv1pzKQumcv8NXHEqf/v3r9N4QtGXBxC09Am7vvJCITB
rR2s4HU0xkTzTOCYGWXPiT1pOgk5ruCtOgMwhwA3EXclU7FpgD5yoMgABPhncc9TVw2Y+KhjvNcR
7YOe0QniLR/kEiJDHQpICLoaa422MIRDuiZRCQSgCNYycJpt1eyzoQ/3p+xt7RibXznQ2BqJsmMm
um17YOHjCHLDa9lUa9tNavaXAjGsQeFK9fFpZ9UMjjWSOmKRVYXztxYG2TKam2To7l4WeNczyykT
cg/rgS7r82SQdsUV9g3/InGubmhw0md8Npzb8KbBogPxjweZuydPMZycduFRYfcx7BG8GeaXJw3V
pXm9QnDVlhh8mOeVbDW4JKZxCgxxlQGMXtGqzfAhJL1RrOzBo0f//f/6/wSFeEOkoKHqTqs+orsv
2J8MEwi7AS7DfdXJipzKZ4OF1WbQ5yofPfqJpIHgb29ei2SbE19VsrUWdeQ0oImi4qif+JbXSXIh
Yhz+JzzF9Ou1Ca0hUyXcsww4QIM8cVdw57rkvxO2tQr8BpuIxVQjcVD+5ydtdx2/pTtmqPIk1N6S
c1mVBtSHF2x/y5ZQI9hT9a6GuEbjs6v+bpK/9ZXpFR0ELvb31gMsbV+PRyeO2pTtaMprsywXmhtU
aCvma11zLJx8Je6hX2+8FulvYxdHoS+ACoaHL3glbeSb102Wmz3aUif49h3np5SJAxJ7jY2oYLud
ORvFF8wd2FhWOuWc7DRA0o5AFJ/G71klD3PaRNXKXhnspV6mT8cfa3p679dRtg3DtiVuTqUKXHEy
YfFBpKPIugHR0OwRvbq6aoNnwsEbnLaT2dkJpLO/JjFri78lCUuFKFqK2VgGGI3DeGQvH4iFr9km
a04PF3r0KKTLJIQjft3aMRr2SBpKj+Fs2wM5ioZzo1vPziINEMcQRI+tSDBYnzFuSYhK2WxdPaAN
Y+UgehSfGLVOFj9wDr4xZJb4JmLkXRGMwJ6TAMKeR+KTTvf6BvEWlxFwIGaiUHZVcHRWZswHjeGC
zr9YfM3wWIy8HtRsjarfgIoTsLp8Y05gx2uofzlfPsrUz8ap0O8QtV5gXpUsdXkvyNnhHsg5HxMb
wpzZ9JzGI84NeoSxbaBKaYqEvNQYoAmpkGtLjo/otcS/QozN0c1fT1iAum/D857FH2pVENk1VIFj
xQNwaKablUyo6Qd296lvb4Fnh/sYez67jDnDKLEuQ+RLopI5V3W951V5xRtARVnzykIgqVXkB+Re
QFJ7PCtMnGHaRfpJEQnttyhERNvQ5A0uxDVPSRZc4hnzXG4B+YLFjhgyYCML9ecRD8PiX6NuHr5a
vy0LwxUxI73OYdgoiD1jwhGm1lq0vdWys2vGb7C2LVnazrtYvmSld7D/SsM+WOkNfkbpkzER1+Eo
0uiKeuq1unk4xIpV6WAmHPVx4eVGAkChjTC7K1ImaUKNlJl0uEz270BX6XaBQknDjZT0vI2ucKKc
m0cJFr2iPdXlnSnSe068zXnmsOLV0gF8ZwxYTJHAtCrL/OOHfbw2JsgTEh66cTQfdq/Oujy27la7
002SU6r0tRF6VT2hRgAw3DeiQNFxsMZ7F9FIzk1IC2BWxp4wfSKLhLE+dayF48ozLbaQlY6ua0MJ
lbIG9WlmlDE7QBbYqsxTrWqpJUYdD9gQs2ZYSwk5mFwwMzNxGFS7Z9jblLai2iYjazPmTDb8WRvT
B8mQl/8wa0fN8LXQ9If4g68c+xFiMCBkfV1jSsnmEGhC04iowwDCGw45e/CzDlNwcsck418y288q
b4Cw9d1gDwFjvdErcS7qC2nw0SMtblouTI0Lj2+6TTuYF8fYKh0DkIkPsyuNFRJNj0iatLrGTZoN
FCoeies1AptULeoevLUDW/9Bf5ackgzHvIK2b9kOVg6Ib4hBJ2NS1db6eccJZi2XcoPZMr0mvHLW
5sgnaqvJZwAQbDze5caThivM1lVbtPtL6d3j+2y0etGtrclPAzCx4JsiUdl8HM2gaMqqwgCyyhzv
WMeJY8zXOKtZpsZw8OjRD3QbQDyesAbKPatsenOoK50v2+BG1tiGdDRkx1p2sovBbNG8OpQ3J62L
M+5IyeNLn6XQy7lv5TVRytPy0g66VqTEhvBmkxL6Uj7BIDhRwQmlfq9jyZPOkydy0kHbpzlfCPYb
Lhh3CkRMpogRS+hiqxtqLvp9Q8kgq3+weZQ4RGEQGUlYGxPtD/hJUZ+E9pTCNymUPbSmDYFasFUv
YJvema7Ej4jz4iXXLSdRRUr78O0LcSETO6Hyq45IulaHEypVsoGZ0R1KzZk9/sT4BfANLvaEuvEb
Fu9P496tVn07B8ysgWU1nk9IiSUawFAZXxaD73EwyFgx9T4cs4vGd7jxAoTjsMO1Tg5zn0VXhjXX
U8PsF4lLMXMBisoTl7OdrOKw9OzLZ18SryFfsr/3SffL518+p2dSTQPbG+bqyEjfAdu1VNkMJRQv
q9fShjhTnATSabtFg48VRzBTmGEZDKctR1Dq+JCtV1k9Ik6/4WBTKH74IX/zHX+TelzENCT233GY
8idOfdTy07cBTcAGJ8XcYFktNeP7X/ztU9a/jCFoW6uEFl9X3y1Wa+ba/P5Va7PzZWdqWjoMz7j2
3QnzxQM6WxpLxJYFcwnkOHbguuLmm4dnQd2YJ3LcXoMpsrmc5bgaA53cMEC8mUnIDI7XU+vsYu+K
chZYXV7gFHGSScTGL4IlMb6kyjhk59uNaaYk2ThpAk03oesFkR/CAF1PheAxY8z3VJ6wi6RSyg2a
sThCXgVvaOnLs7IYoyE0nHUbiNTgSdmfWF1Vga8A9b/CqM75bjHaBg0fevToZ1O9kEqjcWids185
5oanTcNKRKYz/RiyAwNzBE41TSystXw8ejScxSBm624Zf97scszS1GhHN9rt9gmTA55RJYtWvajI
CsXJQdQN+0XRPOb9hlKrII7FSpEFdGncgz5HRczQziK1Vgr2r2qRefCSQpedgYhTSdI5cxbYxNSb
rSeS1FU0etYqwqox2+emjuTAV0r7A7PjCTi4AKywEP3GmiKEsf6EYzod6ybJOatF2IregLUmoYCO
sZAdnqZNjuoXr1hrtafNZKyLrCSCq3jKeAHGPdFFplPFqW7pJ+3NzDyLi2ofwVEaNhqLsalwIVlb
MuLq4EuOKYSlOjEuFNGEjR25DeJ78wb1Cg+ORpA1g28RJGqBLz6y+kKjaE30vDQq66exLladYNAZ
qLwNd8uYj2yzwjE7FSWJsbBhSFKPEPB4njnaiHhjusdZHbDv8tgiOpSCk4YZRsl0iUAxnoYz8de3
9rdm/rLXVUU36TAlcDw6WIYhAWJSdPpoWxfwSaIaAk5zdmnSCvOqcdeoRxyyKIMqNfnLjoBdX591
raq+6Vo4cSTTprNyMk74WXDaUGlK1yhL5G3C8OVcU7nNDhu5m2q4dKEwmtkm0JQnJi5nHsaj7FRI
ezRXSEcGBgS1sbDLAWbmFxM+ZAuiOk2AFi83yBwQG4QqsXfLCwNZ7oS8iQcgiBiuoumNcTZ7pXGM
WAlWzcVz493F3BbAGelZV2aJ7aCajtxArWR4hNwp2HmVT4w4+g43oK7ZAd371DBHtNBhHyB3uDpQ
c4SCWDYCk8dHPnqL1Uyt8xO95IW2BkaLezJkhEuISlxrzb5IhsOaVmZPsvaBVaQIjTOU3EvP1+W9
qN1pZn/YNXv3gx0AP2PISFaHSHPqCCS+0EAmuTHOMbPInLsmZwJPjPlprqHFUHbJJcVXmFPDvSgx
BZldLzvjaWApTDRVE87YNtkHK4s9bZl+2ehP+GFXwykRW9KEDffsDAiS1K0FdryZcbZKMEAJzIvU
pUZTjxQD1SzG43B2wzIgll3OwrkZnnEKuopcryAzn5ccTEOd+yLbyNJPYuVn6Dyth1mfdeQRpPUS
lHPj8PUk0yrZKtjLSVL28FEexVPxGfpobqotcfNc9ZZyXEA/soItVQ1bKjkcqZd1CXnUoe1JeqeR
3THmZLoXDJw2ONAw4di+vx68e9u014DJqCj17Y9z9e1iszjAUoji5TbbMjKi2wwoC30JEydWl43A
Y9yI7zfv2vQiBiSotvIOh5HvJHjqfgz2eE+zj6WCUzrjNh0dIPaRfefmRRWCja0zS57RYx4GT77a
6NgVdGzPrpLucCDnf0h0NhrUgvq5QCcQYxRFkj5apxxRbRuB3UV7JspN7nKMYSEqbb59PZ0J1Sau
s9Dh/RTMr2JmQEJ1nuUqTDtqkfgoyTklom3iXW3EzzTlzjNIFSlNlkSkDIddVbvFc+XVfdfBR4/E
RWTuOg0ywhML+WkJFBdkbHpRxonkPAzF+dCg7VjSUYd6TTkxrsweW+EVzO1W6uGHeWRnQw4XyXk0
0zu/v9IhgyPF29NspJNfPp44PA7Psc/sKBuvM85D4PiH19k5FP/tIDXz5ipM3kShuYm80/1WFMYf
g2/VKTvnfckqeDNnxs2db8s6w4uxMcLE5kDMjK/lUOrKWiwYnlpGAmF3yJgIPNNNPpy6u+hPVQBU
+ZF31QLmuonnu8xulZCsmmoYwwcObgiH4um5magzkTKSmrGVd496a0vBN+G1SD1c9GU4ZfqqqqsQ
XI0JBDUiWnDSOQl2XACT7KUKWES2XxrINo130QAVluUQTTs1/IbcNEqDdbo9SzPbOmxiFjMZG3bt
zLIVN82B9Em3DXv/s3IZzfKrR49e2KBJNTlphJwEVYL4AeaHO/J0KSKRiVcxV4HOhznfUjsrXF86
zL+7CdOmHQobyLHNW8EuANxcksEYE6lZokeP1MoqZ0ej/5rG0wNp8oYm0uLKBv1rQbiqOb2BZ4yR
M61/gs4Ha3BniIWZiHDO+IEm2Qh4VnYaRi/ojhKNr/UmUZ9p2dNE4FOr9V9zfcbdGBiFMWdVLvdf
3AAwV5J3EweQTtoEG3JXHcrVJZlmUbgUF4lNlOT2WvPombDf/E77ZiIjTFAiy0vQF+jtrHErp1FT
V3hdvnMcNncZRFGWVnz8GNyDA3lpCNT3hfDvDOmuSjoNi8FAEBIiGkXRZIknmYE2iYe88+CXYZ3J
1PfOBNOynuK92VyPzDGwTh4a+UkdtUcJux6CN2vDsJbqagPyJGSP2sOdqnmoFGlxLvfDlMUI9stm
gUMuSVlIXAfq0Y/3Yi1luQtfpZkaJ3Prc3xr4RMf1HSi3Ijomq8ahYNQOCFBW4rwjamh02trjErC
1zAvt7o0BA4Op+GkuBviqfDGU+ZbazctdD/GavDGkLiX1ESBAXO7XSBG7/TS9i4xoXhLbrGcukCw
8UzkjugJfE7Dv6iHzm7OD5HJjdwIMzZ4jEJaf8hvBZv//pzdLqZMbBWYQK8IjB9OqWCCMjbSOrG7
vVGCf55REeEG4knxcnbITeaLxoTHr8XqKW11uyM2Ik6MrOBSEimmOdcc1cuNFQOMbQaVyEYPs+Nh
b0JlUtyv3Y2uVz2QldRLdCF2LWZY++DhM1xQTmoWz8xaLzgK0fITKcIqeS+KbU2v0bNIZKFMkMms
TZr3LEqmbEbIoSv6cob/Wb5r6/mPuwXP10zJkeE08iGDe9ZI3G8MC1BmppYYAHCZl5GxLKRZIImM
T5yVMvRFs4l9FEZROUBH5EvfXZaHKg4BFLT2EjPCQOHQ46HgxINnN8aSIad1EDZHQD5fILYzEgSl
nNEOH+YNfw6GRM7YZHhLVGj8+Gi0VeZjcyh8FUOYKQiMJVbkR9/kK9tcCJd+mWelDOyCEK1vxW3r
Huk6i0Q0qkyHTWRhygrF4SWrbLLby40Ss1o/BT7lYjUmXcJQbBiLa00OitEGQnRmP3m+cYxMzJV2
1c2IWfS6eGtf8q1+1eAzalPXNzPlNO0ZurPEOGBkAN3ZseGvUI4JsfVXAz7MiK1tqhNlLkNnRXa7
oSgi8LEYX6IpZj0dbWZhU9QyrIwvi/k/QE6m2y8aCSUDsAnkYxBncXeF2n+ZNM859JJZZNRNqlbZ
tobKtbXdzPUmtV5PGjPLPG73QbIZTJYmqw3LYM6tx/uzniHoms0czzKlJn9joFkRtmnhraEGEYrM
PhnCVui9YT9PJTIWOgdGzrEW19TtiKVsQd1SlkJvskKZxdanQ8bLDdpbTvMxT6wHTDbg8BS2VWk9
q/P9/tvSBul5MxC3+Bux7bCz5wFWceAgwLn0Qc+9bkEX3xbMrvqx+T4ecerSjPoD4RisjkXd2z6W
Or0RWeXYdKhmmw/DHWAXhbDMX6wtgTVqVgCklnPmUpkl0eRnCl3Mv2u053tsmhCJOR0pVzqRWGwB
0XP90eyZeWwD9lfVRvowBJ5G0oZQZxnHDBYB5LU6J8RsNF3QInapkvRRboCLdT1jK6mBH7BjZ8c9
3Rii11S74ki25ME8nC9Szmkv6n2houhiIWUa7ZnFtGkFYNt1NfbYLckdUmWxDyrgX11zdQ1Th5vl
UAaQauhscL6xaODSLJH1FhN9oybvcqooqjHRghasBYeGD7xgbAI+JA7wAt140J1LdAcxeSdjpkwn
zeBEPfvwp95hJw07HQbLwbWeGNRCOouskGwqLCNHJI4VqqtulgBcidiW2vPrecPoiiTCm+5ENsF4
ittQ9ER0g8hlx5YDz2Yym0EZXjP+GeEZrTESTdJBUL6Kb8uawF+bwfjoFB9dkMVspowdzLGwWPjE
ifKldPLhEGPJGZ9cs2ayVE4q2LxGN2M+bKMc5p8tn8N6ON5lFoVC9ZqpCJnmHmf0CboSBAKTq8EG
jWYN26hVaJY0wl78Nr5U4RsHzLiknBFa1Ht0Poly4TJJZheRQtAJjolYZ/S9sXiSCGel/9QGO5q+
6wRz20JoxZRC97R628/CK2s71GGLtHSezB1jTD9bSjblyqQ4+46n/scpqIhdYrFl4NRhw1oHC7Pc
9bck1fTDKQd6jEOkMMvce5311dEVcjdIH4g9O4uk+VeORscDABVG0XzHjBU3IGgzGfwY7/dEoiJm
kSWTZ2ZDH14lLWqCSQWWZHYjlkUBgnIFBJpNzX6hIe5CvWAVllqNu/JlHAbZRWm8woybiTjuOr7F
aXZI2TyLJhVCREx26kXsSM1O29yGeAQIk2wPCDPbcBOPByIlsBevAfGXUVp3oRnPSFuzlMygjuTv
NwL7+68/U1s0VTytUKWHgg/AR8RIsZfgXgddOhXhFHOqGbUhI8OMJjyX+CLwjT8Qk2R2GfC+lsSM
g0y+kJtyRpshTKO2mQa7fbQ1TEZ2OmUHiiC0q90RHa7xzOVlMR1sdBHfMLJB7twRIl7w62oHJ6xg
PzG6Qz2xnFDj5LaP4x/O57O7E/ZtXRPaxIqVG9FJ03AsPvhVDO261ZRLn7rAZyQuZxoJ6ID83cPJ
PBEvI4thjk5NHNJgArlYwgGOIC4uErB0E9XatureMByNAC/Bo8ycX+HNpCKKAMuk8g0JXFSSpWYi
Vcm0tZjKG6SKORH5oQZXgJq4ArB1mV7VTFzQPGG8S3G1Y7d+VDsdxTQoAcLUYLUrkR2YqtSwuMB/
grAG3L89UZzKQMbxNTYYjSSlLoxDxFCFulqsyUss0IfqXpOZ/OStwXWchXMztepSYfkLof9cn3Wf
euI6rq8iHIG778KXpGkh7D5KdI8HUQFnMNbAiO9JfSmCYKMd5HAp2PJ8YuLvfRgKjl7EyXE7tATO
gFiH4dDBK+hWIC+UQi64yAq8f6Anz6AX2oI64GENhF5oPrxu7hm9NxAPPLEZeKiJH4M9lgE9K5ys
Mu+PfpXtBh7sYFfayheqSl70eJ6UJ81vyA9qnDhg1vGfISGD4V2Ienar4goFOu5+5EKvLge78KP9
wQvClNrhc9IIAO6guYJx6NbiXH3yZ1YDwumYz+WbzxH4uoENzmqaP1ONyvokIEGVY7sBwkOaclBc
Z/IHSqdtrkfIEbNPstH0rme1XNdrpBl8cMMEcn7etKHUHft3QRHMuvAmmUAVZ/S3dFaNdQiiury0
kr756IAXE6eHjpOsm6gl7Sqbq0yUYBzcHIRXoeUYuL//qRNguuBOwM/MG1ubmKpNdRZSuozpqoJ8
NVwgCwH+Uh0h/jQaNvw9jUcJC2V8654A5xwXRwOyGXsFe48AQHeS61Zxiq0SV6e4clL1khqaYARl
+FLvsdFJiy96N7/VqyEkPxZRcz8qFWdmz/G1dDy0mU8GK2SccD8i3Eu8lviqBdPySP+zkZthgMzl
4Oz5chMEaXN/O7oWDrp+IXpX9vgRj9lZRIS0D4HWXptPA98NlTXSYHOn4kWSsWrqvf2ePdnEjHmj
+lSJGg1FYaGKPk71IuZd3MavRZdRcRm/laL1tJEZG7AIfzPojdk98ncojY0ToCm5bg31crW5n+gS
aeywZ+PfMEadpPhcNVTM7HgvVb9k1M5soB5YaMoCZFlb9M/ECTEF0W7GeT8LBdyBk2rCgfMZSlRm
BfOt6XRdDqAH8D3TTMKCLJwfODWuSYgpW858KWZm4+HOWi2GD/eHCUcVNvcZzogtTLK3skWbRcwm
2q7HLnoCm5h5rN6yOBZ8TD6j83tPP2bGufXMCeuFZ3bUYBsTqMA2b8dyV2Yroh3ph5Hl7F6+vcgI
pkVD0YZvJiqrVa0+SMfHTsXwxTQThzyG8DLL/HW0x7S8ZVEPH03oEXeXb6mllWahSsYkp4A2mebc
8WccLGbG3Qjfo0OaqUq3A3NB1ipT3+dMeq9ZQD9NrgeqncIGsY7fVgx0WTuL88W5t1jjJcKpRB+C
BLnJGHV/z5MBk3j4+ORSLhrMxKGrVdsWz3TlLBWgLYvCl6oVxtm8Z2wj2/kp8VxNUb1x8gqV8QS9
UjzEWYfDGrLMbVpTdnojNgCNYl4S90zVBjqxZC48o5IKYRzQjOWkwZXUrS8Po+Asne8Gd2deco4k
m6a/2V3PA/FOUrO7UNd5eJYHxNCZ6spsFmEjM7xiH0CSQQMt4qJrmhRdCwvqqECix0FMsMUZG+zH
t6/enbQ9lT+bxnRnfGTvytx1k/limfWwSiyJbHIdgqyfTzwXF35G7fYC/xKiKLpc6k+c8+K0ng30
Jfv6QejbgEeP4A5L/iwtk3WpjOKBgR6YrqqiN857XxgEZumwRMQZSV7habioi+Dt+MRam6kOxyvQ
1GSccFPhXE2xeFdH17QPVenn0xqTHyqSvEMs9QrnwrYOb5vIoK0p3o6Vi/7s7pp8J3mfWn+nbIPl
FtxdDVs37LlCiGaRTr/GP3P4jIY/SUyMce00iUTYZEEnAei5adktPhEc+LqZjjMO2TV06BT2xMmg
4RFgs+8mgszFrjaCLeo4/6gtBL2DkogR+CeOdqChWU+8cfBU0U5JDIFXtq9tKcdaUE6reSsBbRiK
HahuJTKfbWQFzGJz5xPBjAcafN3ioziJVgjawFwQVT1LkJqKVRehRsByiFV4wwwXGmcLiVpm45mF
k5ZUKiacirkgOnLswCnRWHWd92YWM5jNTzRKJcEQr4qEh4i/tmWbnxXHvIrO6cCN3VH7luZ2caJ3
ZJtirdXJmGnh2+AcTJrxnlcKqU8zb5mnDeM5bLGHhtDGsbnJSDm7k8EGNLsSviJ1fpeVQoDYeAx9
L8Ks+JryIqM7T7uAINz8sitgqOwJZbQvNtUNHcOTw/03e//ru7d7J7AUZv3Q0xpyYNTVOdsdNSwS
Zx7MAF/ZxpwmnuWWVjqRubKHprI1hPWC+2hujykuIGNaw13MgeVl/y2i4WdiZLXz+KSjDmFwM9S8
fIZtMsfJzDTbqcfWeJkPQcp3Lvc+61zW+taTRr5yE6Lq4R6YTB7CWAKWELmzjPgredVovnHf1NW1
A3ITI3PRvYW8Zhkuu6ZWz3qx3TECLuRlJ/TzZ8R25kI7xay1mLAXCBSVO4Ybc2BossPuaH+M3MsU
x2R45nZOosnlie1Po+u8Vx3yyZ+oSO8ynJ1kwbxpFnSRZcfj4y63tR7dxDjOKaMLAwKj+52Y2FWn
BraROq2r9OKLYxq/IOcaewQ3fMxUZTLPgnLLvOtL8Af++//9/xKcOCG4diHH8WTJUoYuPbNLubmF
/axvhBc440tAmFacxxcZxeDK5PpQC3ZylgPccN04ZW1zgBzMMnHUmdbxUzSD5e3w9YEamKAioV+u
+loUZcJwNINcfG3qBBSLX6MiyLtJmVShEtTLgBMbRs1N29MuP6dFV7Ok1xU3TrL0UlRJjIZhjwLf
8S2+cdzbU0DcNSmBxKZ0g5OEUfihFjuDEmqCv05pQUL8QcLRJOKXp9GMtmU4YgXbZTSJ+/xXSrcr
hCX+exrTluXPzhN9PxnO8M8s/Oc/Yykk5DyZ9UI4oklradzHH/F4cIp/5/qvRXOSHyRhJNzPaCJ6
PusAjh+LScyCMP4eRH0avDQXMmQhboifaLTReHxTNVbb6U/uo6YC9jqpfVG/ORbvQsPzF2IXugHs
yuyND1smX1N62TjUTmmdibr/WQiFQxhsuFfJIZdvM/fm0DhHaDx3Zks1cb85D11Gmc3S0BqYM2tc
VlSVK1dBZfwi6yYoUlSIjUKQs7AKM3FVGVnR356AimBTCUrzAg8dAuQ6CxA5TM8jN8LOiYgaRUhI
wZIuh9CjQh4H3HGsoJVdJXI5W8ZWkv8JP/jCkCCB7obK2Nd0gKXTKq9ie19qJ/3beYXO2ft3aZek
WnD4qs2IM0UT6NfHDJ/iaTsoz9W+tlb7IDgXNYPmmATDiI3Bjnvrz/cy2HmVoBr9gJ7tepLH8zXf
fZzPkfoWc8ROArYcALdDPjmIM02bWfIGvWlAmx894q1xliQDu+wucAJRQig01lw1uUZ4fDQRZhpj
d3oTKKtdljwdiUyypIDG7e1jbsCeU1xTPc6o3AUbu0zHNFhtaEDX2L/ID1auhlopaxKvBUaqGtcF
RlYAcjx+JkZWW3mLirZQuTwH++w7fWZh1sWWeUflmrZ4hgLl9RX++VrScm58hX++PnnB7oKC8y6y
LxQSBuHV93cvIN+B2rKqMLRY8U5Ih5aBQbOizy/lHd0dtKKTgbElJdPFKOS7LYQcGk+xB/mmSK7p
ZsdNot7mQF85uZI0PL2rKLoY8Q1knoyJLTv3H93QSZcnEgPnfKUUPXvmjcNXzxbHkvlc1rN5ytR/
YZBzqm20bRo4YAartO+2aCMqwowZWdquCXbJ2nfNzqushMO7OKtAfGJvZtaAbsYepk4XazGlTurf
ZhF7g/DG+435NFxCVb3JpEc7rhfGsvAxVNQ9VgXfX7U7yvuOyP4rrIlCA+qa2A8bFoiDc40FvNti
uizF6azq0Ks5n0Z3NkpOiSMSR+qtMqe2tpcBMTOxRpMzqvRcpnjSMj85rCmQagUunbMqaz+tJ9l9
FND4002G1zy94ynzTxP+Z3wtD+f8ayrvzkcL/sXOJdD3N5kx4IEIRT0QIJq6XdJgwznItL9/nNj5
g7VVb2Ga1/fhfJbcM6ke8dZ2g3QkzqIndJWNBsqa0gZqMbBJqj2le+yaGPIYWHUIOoeLRtqfhTaO
XFQhQu6G1oGv2Ad+Q0v0tLNt+NKu+Xve2dze7jyXH5f04svNzS+fwxHHKFVwj7GeRb2fIpUSrKfe
vn8qlavKEUY6IwqIl5FG5wneO1sHP+kOi0Pmv+kaoxs2O2NEP3tKQLUsa7/dmuWB20ENbVQ7fGBA
Ep3e2mSv8Diyn9RP+KbZGKW49SS2QN+rFcg4ybitsVTA+BCFSdmThyVyVQ/nQ+YDQkhaIWd5AlUI
ksV9uqGvLj+T/05oN+BK/HsU8iUYBrgwGLpR/Rjw9mdkn9cAPRs1ltnHgnwYZDZJWW5sW5rx95yr
WW/mjRPfY2GVSl1EP73lpV697IO6WFhAUky14rvzgVWxdCLHJJuprucNtdIn+YcIZBYMxOlsWLBe
cGZu6857H5Cb128hHSB+4NLbCPpnCsS/QvkhsUj6w3idmpLSL+xsODTa70mMBR/tPTeqHM6Q7kX5
Unf/vvumsJ2/9d51eYfkPquzrNqT7WtIQ2+ACBmaBEuG9Kut9hNBxGIVN4cXTRJlobRGunGNflWe
W7wHjWNivfTT9mZQYH5lceBdIjEp3UBvr2bw/bfvgjch/fEeaFqgoV80g8PFadxkBHPAudCD91HY
T/oXwLhakAh2+BN9uBgt6DdIaPBTPIiSZvAqTifRDb4HCmJysViD+n0SjZrBdyHO1VkCwRrhVJzg
lpqhPxQiZndywwr3Jgmyi4Fk+5hFdMpdQ4qYf7vB7jj8p/HbGZjEAf/f9r5tuY0sy66f+RVpTEQX
oE6Ad6mK6u4xRVISp3gbkqrqdkeHABJJKlsgwEECYrGiHvzq8Ks/wH/gf5ov8V5r733OyQSo0jjc
EzG2ONMlAsw8efJc9tnXtVaSzhgItjKXUZ9Xy42sNZqFIabG0COrLMvWeEuq+U+V08Ho3wrjYI/Z
wTua1uJVB9EikRmy1rXlED2vmyqxSk9sehg/yBGxsq19khU2HLGuIf4SE8SBv188dK1XOP5JVhET
yMV0RPFUXks/RK0rt8vQcS1hySbcNimHqdllqmcQaYRZ/JNOEGssK5VvLDsm9H5ZhykSXzquHWEq
9DHqwnNFDfwfPCKdjyGx41A3PC7vUOKEYU2HaXutPk6XTEy4ImfBNVwcOqt+yI9mhIioRrHpN3Ad
sc2FCAhHUHNUPZm7X11Tnki79PSI8L/8QavV8KfuTZn9Vmxi0TKqxz4VpNesyODhkfNFkw/+Wiqc
0Ie17vpaJ19846XaFV19s+ANw8neXxiNZIBNsxozEBuvMuEQpISRjanJYypZLztFsET2YpxY6wYy
FNuOcOCAqolO5waMaoFLexDbdGXRTzoruFhtHBzWgBWd2DMjh7YVe3mtmNZ04RbLJ2l/Th6iThnv
+lDWWZ7rAWZi2srYz4tQHCe9tKKQL+mjGxQo5VYO5Vn5Scby5fKne7lJm+dJFeIK9HgXoe6lEwfu
Xo6LD9jytSzseq8Yn6rJYw1ty9tZ+T1r8LDqxonMyglD4TIgJ16qRw1tj3UCMSMgT+rJUTtWvPDM
GE9YY0t/FM++mhs9looRd9sD5MfU18nzS06vJrevZaRoxIzoTpYidRyKDwy8zHV+Zi8+3mvxGyYl
wNwqax+DguDl8ZA9xagY6NriqjXV6jGxJhiMSG+B+DSaW6dcSXrH/OjAa0ZWoAc/lQazekVIqICx
AqKKiZ0ZKVuNxRqBD5bQOesE+7fKDFMtYpON7mPq2zb0+tTXHukbithFy7klQhBZ7mTFWFm3XqNp
mFfFYKaFH9MZrDxmPgwYGnoGNWFvOpETmdTSWVvWyl0H8ADJn3ZEd7grIXdEG3gGFzbOoo6xrpLJ
WZ9knm896ZlkAKfKnbq1QXhBPy8nWaQgH0hZqnU+fN3dlC7XUyn19TK6/e+8UE8rCSK3ZEiXjGU+
z16NMKkKP3ZeIPNgPMsOPpUjWeZicbAH6p4eGbkf426s1WKewkMsS9UTUrl/oA5hmpTfL4411FmZ
pYME0aGsAgP1hOxcV05Q7sQ9OmO8KA8B+JnVSQzKMeqdArKu/BlnlX2VtX7bYpgUZgE2grxFK7kc
kIpDRWcE8nngsWrvs5pkAhtgbz7r1O7JNNDElU8flQPChduPB2JFjETJxXXVN3637qAPA9lTRB5s
XSr8xMX8imPRWlk5nCnajHnllf1KvprB3TYDmKbtgva7C6zCd9/rYW+FvV5gNYCw45nUkmXaSlCl
X/QYj3W03+lHwjjgg/FeRYC3gA3KrxIcZ4UHx5dijA4nDZdDt2s4QSyVt5yBKoarlKojZUTFknAK
WkX20kjVfOolruyfanTMHcgjr0mWMscwJYnBC+IzZ5vdbYKfw7tF8Od4R1yHlKZPw9GwVqnQFYr2
A1/6xEFIKuNOWpZvEEg2Ijo0iWuAVHZpb4Yzy6B8LF4STDVWeavwzhVqEl8ZudJCDAgRgLvGsYXv
vNTQ0ut5fe6g5wtZuGBYauauWOOe0TUwgjlkN+083ZBsfqY8Mp4ZMKVZePXsGVKf0thzbQIIm4qE
L8ZyXLsPRc1NUKrcCh3xu/RlWMSYkmE84MhOktoRCKgd2QApIkmwl3Axf1OLzXohy3Z50hkvLcG0
3W1EtfKFnDEA5S2ge+YxzG9A4Y7I8A2K5h1ZVGmgx3FcE2hgQorrqLI6kCQUjmbuVT3yBrC+cgBY
BFBq6GYjLDvnI/V6iG5mFJXdB2IK3iOeG/DzdLveifwV2Qp/VNYmQRdIgqsPuZaRy3iNh9qFe9n7
5c+FaDlIbUJqgxm2IVCstMmIUDeWBl6zHFIuMCguA7D/hdB9sW4zyZAl3QyqP56MRA8nkaqcu3pl
Ma4eSB+Xh7sTmfst+B0s3SwF878rxvM82zsC1ZEV2KiH5NveenYsfxS7aVHA9jsrK/1+fyVb72Sv
5+RpZNtM7w2Ck2Sj2UYn0sK1CQCSB77PPMJzyPwMHdW/s5JtduhYeZQGtjrZueaQAlhENqIsxI58
v90B/Md0Jr8+x6+iTGfZC1zMY2Ql+7bj+CDZdx1wfkgHSJrl9HtlHBECslv9vfQk4sTnDYh26duJ
tAsBIVPAyusCCJjITI0/Z50mpmyW7XdA+PtRhFN4UZAsTR9Xsled7NXg+uNc3uBcXwD6WPauk70b
+9Bmlx1ZM7e3oq9IoxRw2QXGdnTTZb1RJib9P8/LGWfmCzFe1j8zfSFv4aH8eQBuVkscybMwi7MP
VX0K4wj6K/KIGfsTuA0UWdtDdBtZQjLyC1bUnje4Sprnj4UIhnY1v8JaTXqx5PGWzr36aUDY8OZw
59S0qA+wahClZdnvoMuN4LqVlWpsF3xBuW4VPONYi/a9r1vr+qauUSs/7cIGL6YOHXh3DwGvBYiW
Af2gUPV2POam7gSmBk0w4+h40nFcofrELd8K9kxrmJfeDW6LyO/AbWKnT/d+rnHRQlmRYr2J3WVy
xNQvfdS2rIbn8r8XmjbDnbbKVDcuE8V0x6KJE2B3fmvbTm+0yU0mCiX9I6BvsoZTU/kxbXkdSF8x
9tM1tXT32EO/4wb3JQT1nCjuGx3PSA1fyXQ2cm9yyJj6s3nldqcuIjLFzRBp40gdvExkznCBWCIj
3YxOvwiiuhDx4GiQI4vEJHYyRfHiWRTZU6jVC3csFB/WSTMcN2ZhXNN8LdbXEIXJAavp/UdFdG34
X5kA8wmgia8s7VAr2rJaerc/M3YlU4IBIoZTGzvq/oMc10U3oun0e/ej6mrwMdRtn7tMtGXP32Fi
XPGhecjNLJxPWbmsZZcn2/VdlKY1uLtkAdOAsS3xK232350cnlxc7h4diZ2xj3hyaZCkRjdHliol
SAJU1Hx6WySO24YsT3LTNF3K4HyzodvoBMGf1LCfLqL0D8I6TSpnbZ9acTg5SSanRRYdD4R829vA
6c9CIPhxx8PPHxn9btcPi790u49F9dc+QS5xQmRtoPup+8rJi3kNPLomkpWUPEhqE40izLHu/VxW
2WKPo3RmRLzbtVqSfipv1eAy8WQXNKRgdGZLG7y0r79N7vvarH2JMMVNcf14jaVZl22d5H6RbdYh
CITsLyccBNM1VlW6nLjAYZy6CnfTPPjVvd6OpCDrsLlCdqPyE4TOfNQqQzzGenGkD9eHfibVUG5G
1WB/QY58idSQm02S9X25TCMLSCjZabOkrAxFvA88RUPnITSzv7w+PDpgzxfJeXQNUYoYZ6kdIDei
M1uuY676Af1+TvfKYifZlA6LWsLD0RetYLoqI7VaU2VXE9Hd/T2cA38EWlQ/a3O7xBwRdNglZD9k
9q8GdlmibT99QmHuQRul6pUtH5jD3x/8Ofth9+jdARqlHr/qp8Ug5mjzfA67IfTIFZK+nrTJKEdd
pX0/FWVEuSkU/2vMyplqNiwDk1ttF2jbKluxzV1c/zVsQ1VQMXV4MkQ/ymlVL5hYJJsXyuTYbjXx
bqUCmJeQvRhdLRTohR120sDcBXY/yOuGld5eIo/jXnXxaB0Hjkfy3S+JTUR2J7mKjj2rNgls4TS5
9WAIowM5A2EwHmqJ3um7S+3kbcpyx6f5wh0m6oSXP0I8O7INlpgeB4hMqejkL5ZIun94rp/tQMLa
+fH0fL8fqAqqKNc3E7OrsfjyxbUXl4GtMJwI4CD/JWyjpcVafizY0L9HF1GOsirGdn2jcaFYnGJM
iDanDXM9WaSlMoHrYOzvXu5+pj0SXfJv0uNV2a9WQxNRJKoQ14g8XEhzVKGJW0wm6rDkelrQvOF1
puThwmFZfQw5nJQJvezCAR/1KIt1Ov1Xu3vfvzuLfYfg0d1ULY6J8quG/RZKatKWvj84OGNT62u+
30i5YHgWbQT44UCUlRMOh1eHJ/vvd/f3zw8uLnjvWo//11e4FnoWEnEBpFXEFSv1gvfkWRsveMd6
33E8UUvC8gUMxU/2sm9PLy7fn52ec/X3v1379gXfyoQQpHj77eXlmfVq7/Tkcvfw5OD8/cnuMYVH
f2FExKhKZH0NXcGTDlz/Rhp6305B3eP2l76lreviPN59c/CZBx7JuhvZ9mZ1Uhue+D+k5IOdOkKf
Xitj1v89GcjjY23aLg7e86n6QDm8J+Odzd76ZrcalXfdq8nkowitO39b5aplm+37krWp6AGSpf5z
9WGwsf18py82xm3hiZX9V+8Oj/bfnxxcyv7/ng8xxYu/48jsi5k1kkUS5m7Et0xm7vvT4wPZYrGf
Oo6zYnC3qr/ufNrobfe2+jGtZ2knaz2zVo8Pjt8fHR4f6rLYuE3asMoALQQ0j90fGGH1lzs//fFC
lsjBye6rowOKt/4jiWxZz7kc3pXp+DGlp7wdQ1OtN3h2fupnVl97kf66E3Qc8CnIjo9iI1agh9hE
EwIUIBqya3CftOSywjkKgjRbDSulLZvV73Z+lPFjeDNrQVNAeCwO5YxtjFBjoQ2Lq3Iw3vHlxcVG
gVFbtlxttWbqk7W+vfm8dlttwnhjqFaVq7DYviGUT5gLqFE/y3y+rEVxGI+IBbbzKthD/d13l2/f
v5OuqEAHMXofSKYwKzpRnKhfBpl4vewgrBv7uq3YIQ3w/L40+sPh3oG1vpp8cbhf+/zmcD+Ihygd
VhFgm/g/vyxIfdNf3ICEej2wVSeS93L3HMLx6HDvz2xbTUNaHvfFcNlXSL5jHEZTubtQ+A0xajwx
8VKfrs1vt4IgWZypo9M37493//T+4vC/HPB1/YuwEdbX7viHTSrh1GBpt0wns+Q0vjjYOz+4vHiP
E+ngREcKQ0KtVTH2+tVjNSvuht1r0eQqpm73gTdZVaN+7Th7fXp+vHuZSCqMuumYfYP/Tw7EpT6C
WL5fa/ps9+Li7O05toW/oAqYX4gR1tUgR+kw/gwXuTMiPkfrS+fjAYK2Q1NL51bjKVv54u2r093z
fZmEk+9rI6G/5CqudMp2PmsVxLYu3r3aPz2Ws5HtcAHiNyDTWwSdkZHh5G6gkLMLzSaFUd/1Ak+5
5aWEJbqDcKAYnrMP06Lw9ZqGz4NpruUWsIIH94OrclTOEMcAfL9DL8j7dZFWh5oVGVM5BfpIEbgM
4rFxXqPsk0htiE9wsTjL22DYVZIOV8nEJKUilCU8dWRE/TQZze8CzRGCau4uJEMXg/noP8mVvVmO
wYEuHtK5sJJwhrEw+LIGg6p6FVKIXuff9AUY1g+NmW9I1IWGqCg8Srcij2oFy5inh2XT2HBotxqU
r+hTP5ZJ9j9fvg2ZZ+WKYezIxVKryJbTf+352hrHnYlDMXGDw6sAw4rbAo80+/WqecSiZ+UsqIlM
jGCqj8XZPS9iihwD/vmHk708k/9wNAPg+n7x6XIyGVU+h9IjaCUeXeVtmq6T4Mc/JCdAL7al4Afm
apLVWEmTV5OfoLJeDzwROPE8k+waUb50SWOze4vmNrN2XjbuLx32i39FMs9jyKFp9pJreG7paPJI
LZxG4DaqKQF/xpNLg7O7SrDqPByh88LYamzC7XyG+cOSQ0rWMHeUO6SJVIYur+T2DpzuiPsWT11A
qK9qC9lR6tGRc8vuCKjZfiIyu4yLbsxD844hSYANAo8Eyc3ImKlmESYZoHQgmIO/ag5EZNI7sWFr
FL2Q/vEr0WJHvaXJEqwMYZpXYQgnhihBNBKmY74OAAwm0mHnng1k+lR/cczT1LZdLWbXDduz9qmH
3Vr3JkTGcOw700SWtONbt1BD5CBIF/WQtBu+nNyFjLe4aBVX0+vVRVO7ree6hiNgL+eZWcEhvrL6
dJt20pitrlLpl+yNh5tfGmIdg2ts4/eu7f5xFQ/z0ej9rZqM1ctKU93XWM1oj+XXQdZ2nmhV5XJo
9ULFdZLWb4K7nbRkJ1I5TUm7q+UPgC2krbP6RYTaqtsgwbEQ0ltXNc1CNTCje441vHFJLnuSOVPD
s+CZDa9Vh25DznAC1UbJY9BEnTo/ON26zafZrCfnS94wiFejpRa56KeFZ7BpAm3wIi823Vts7bwW
z/tQyBmDhMd8wTHtEBhps9ELEw2SgOwaIZibNt4faIgh/xaCq2k/PeELDu657rOe/LW+pz0AmLU3
1mjXdRRaz7wxPLeX5qKZIzX6UYOPZ5B9Pv7lJRUW7yJJ7OMKHeJ+5tV8sUpMqaztVTiPAdkckEFq
Kk2P9GSetGjX5ik+qmhHK3SwBwTCYRFs1vSMii8iX98VljtudCwDM9o5ECaM10VfIZghjRVLlJI5
q1RhdcoBnNhXRTHmKExRPcDQeDkddpEs+0j9bV6ZQpjUCbmeatVBpg4wY7lxesjhwkqEcJLpLWhY
hoSpoNYITj+lVI5V5BVjMpaXaoCa6IqPjEsaigE9wdNi0/a8VtvZsVS9WAjA6tpYeNlRUlGRcR9D
lMsIxrTxUNbUrWrp/NAPhsV9oTm0DXYFnDM8ty1hODIYOBkzpgiwMjnGSkYsEo740logSdD+eMK+
FkQYord2LODjKLmTZphdPZrLT5MzkT9vCWlY8QmNmza/kCNIkTDVRPHIUriEFLA9cFR1WX+0dDva
JOMMmthllROe4Raozuq4tftNBjRHoFIglUbioAxek8+Sj13ERwDt4uDRSqoi5pDhC29s25oiAVxY
vKGFPBTCNWsKpQcLVYXGpaxLiCfZTaCVU6vZ2Rp1EVEaJWA+9PRCKNsKqgEeiaHgOaF6Gs60hk1L
BIhdWYYk0+xf5mUxg9FGObEhBtV0Mgcr/AexHYHfCZyLR7HqJyG/SeyqBfDKliXz0kaKIaaWanoL
iEeEFI9xxDxQL+UJdw/hJ8mHDPzeVmwH4qlg1PReBq9lwXi0CCcxykpJdHA1nzkVAe3zoqb5lJWB
5pZTVJxpJWNCk9BOGH0ZgCiyz9IMLPQ3pT/4pCBTTnj/S8R7SvOiF6gVlqNFfX5kUFknj1jNWifm
YB2MqweWlA20wLXFgCpS+g/PiDw5AY4sG6RXT0F+tMwY4fziAX6Jq2L2UBTjJNkk7HP0R5cgXjsG
E2JjeOQTueMa4X/J5MjsO77lVggWxQQhmYKWKj29+8fI0NiS+wbjJClLNuwjkxEMMRdksNJTPRyb
XvjQb+obMQ3gX//b/8zWnuxykgewQaTBoxpVBPEstP6Do+NJpwuTiXUeMqyLO53Xlg8knQ3wEOAl
mHhuc6vehk0emQga1rCw5YIWWe+JncT7sQQ82aP+KpaugvagtlDma0HGmRyiKs42N7qo9ZdXKMBS
aw9lsdVENRmC3+wq3felbgWQ1TVflmXywPwZGMNheFPzxmI/oz4DbGP2xgf6++H402BUDt171IrR
DS0Mt6qJOCZODsYRtiqTHbpcNN1e65uCQOXLozSCIDe/zq0Ra6SxZNwuwMJZIwYAw7svnyoxMD61
an53h0WjJQZTmweifVJKcIx21YwhgJGRAjJ5ERCRlq4cjmjFvtHGiWusuIxciKysijRWLQyMgTUF
QHR119Qom3UAaft4PrRDWDcB5Y32V3k2LWtuZnUtKdBVF2KFZ1486FLw4lbY2j5xmG4vd4u4/8rH
GnHNRmIsS0u2UWBnQmZjbAsHfhoTAHZgdUhG4s6yBleHlOXQTVrFjW/Q3sXKTV3XTerG3L09+RIO
vGXNN8kLmw9g56Py2KRJxCVURzwIxpiq9szYDBcfK1IdSkXk71t4Kdc3A8ZUcFhD24afUK9TzDUj
ixv+bW5VIYscXotIybqoFRvSeEd5kD8G+utBQ43sedpNSU7UBepTPsTNVg1QiWaq/JX/huPneWRT
xMHDVl8T93dpys9TTYd0oSeyfnYNjk3Tt2DH6XFNVgItfyAtgfGMJ2wY7GWEJneaBvcT7CZumbCz
b4qHIkVPr1fx6b76pVahFEqTHFje5HQdD7RFJK2t7TVvmywML75VC+dlFO6JixhMYw/TgUY2mINH
yk7u0HBktezOHfUyapRtVQEQ+SE9+vmaqJ26npOMGXDvVdj9hRWbGiagjpFWsz4gWsDsYS+zbTv0
qmZfdLg3iqxWzQtx8JfnVAafr3erxAjkcOoq6KQCyKtUg2vABt7LtIlcyBTQkPpn0MfyqPXeRm8r
iN5hSUpBr5pUQgkt2gxAd8bLWDrfXOQ63bGDY282Hf1uT8fC8x2BMI2wZAhymSxYyBUkqvf0iXWP
HL++1SdyDpSJ487wQERbui7GYtauHB9eml59dLh3cHJx8Ne2/SK24W/+zj///O5w73uGjHt3w7/T
M9bk5/nWFv+Vn8a/65vbm5u/WXuxtrm5sbX+nN+/ePF87TfZ2m/+HX7m2GlZ9pv/T3/+obFuxQ4U
RUWLmVaIh+EbUdYuD1hNbMbFjsIFpeAKxsb6tpjc4/kMLp3zg9394wNZVBS7MLe7V49dNbvHIirm
phRTiFJFCy5DNYXxKyCApuVV4RgKE0ZSzUgP1WWE1rd4wdq2w0LtMy9l9d3VfDybe44BDDatI6s+
rHDb9uru2G5wx/aqD1lMPGdipFY5AS/GXByNM9BildNyjPjkIQUPy5qRjLMkElOOS1Ted6WZeEy+
dI8PDzNGTwkb7lWRdKa69xN39FQfdoP/93jHP+4gKc5YDnGKlQy5W5aLDKAIzYVYPhXcSWLa5tp7
nIQq4xZuCanysjqYFxcQslhr/HvNHPhjX6dso5e9GdDmYL0BTnhYLvCt0KPiiYnWGCI72YkSNGCZ
LKaAUi+Cw+N3RgCpR3dCESmq4uFZnhW9W2QXfrfRW3/+LfIL1/pZexkZJLkgIxXkS6JnyFQ/6Z2A
9wKJenj8DqlOufrgcnLPHDOJcIb863//X3qWvJG3OxzfTJ7pR2Zg/+n4yBRInmT9P3Vxb5cN95MU
MEujvBKp1dZNlm311rnL4EG9npBgCtE6rfOOGfQ0CpxP8Rca2zj8h1c90erYk8GnAaQhfg2JvPiA
m/Ave8alj28WLN5n6i0yAzSak7PJ5GUW+rqxrGt0bSMY8EsWcE8ngBlArGpUao6uaeWEZIrfPkOo
KNBgHoKDdrxTFrObnYfbHbaxs9Fb25lMrvr6Es7EKKtGw37ZL6lvPQ/IL0RsRPcCk5RoXpFLKqk0
Y8ManByFEdNhbjlfSr1CvZWwuwTOqy9o8aXuyTGE0MAyW8iRZ/gX/1InIlQ7SHqhaqB3YVKvxtbO
JKByckcCR6c+t5gCEvoT74loBKbebPZqvo/Z4ErOk5J1n3H302JJrXg11ax+0780Ryihm6XnzgbV
i3t9Fl1ITHwIDEw7TKKkQ0DRNBZ5mtxfBdiTGisqyc4SYlSVYVtwqmgIGS+VtZWjorNiXuzo85Yu
O1CJIkmz/npexwqyunR7013HfnX261wliur2448qH2T1apEYK8cBSno5IayxtRmJxasm3FwMe0e2
bcKMhbKDsBPhlg9AbTcK9HJXKCf82EMHsEnRS6s5U2a0e7fMa4YqLp+T4dzokAK9ldaDlMhXCTau
rlvLD8nadcaQTm6aAMEMtX3rt+eRxZC7BhbY5uF+L64xzuZ2L1r8nM3FNJkOcTvObIbqXg6YayEt
yDDamH2o+U+II0mrhOJ4QxLCsQamuKlgOizF+NPi/YGhPOFaj9A1M2jwGrLRWAsjX/ur5LX9FD0v
tJU8NtamnqQO4YBIZThETWdMrnxellRUly2eRfS0b2Zxg2cGYyem7dK93lOPm/mmLNAj4znX5XcT
sBq2NFJaJL4cI47zBtOI4Wgy+eiPFsWykIn6MJlFoPPBgzesnQqenAGSgZI3dL+O5kh+jrSdsEiF
H37bvS2x6VacuHwnDssiJ33wGs4CBZ5fMFVQl2qBfD4FqOeCBgbqDWAakBSibvQp049O9FgI0O2n
9AksQ2xvxFLjFw145dw6kYH8OEtpvXIWmUJqYHu/DKeQqhmFUTc66hz9ndzMfioTZLeGMn43+AnZ
KDXuMJ5gj4sAcM1vQgpQVpfWWeqYAxeC9S9eUu+5Hd14LLFvMQob2+hURAauIQAvdjdBxXSEvhRh
Lw8TbpDPjkS9MML68oOfdlTkfGA+6pgJZouIo+i8yR3+flJDi5NhHcLjVWu+fa0QczsciGFSoRjl
VkSWe/KpycWMhUQoOrnUIL/W10BehQneXjLBF4rbKJ98Fcp8SOsbaxtrTz7WL8Xvjiu5swgPaYBP
aCo3mMfsxdI15g3aAvv1pzo2YtrYy2SRfsFyixuliQIYmHSf6EjzeuvQAuZg81VXzpqhlZT+1/xv
Tk9SEWOQRm8MTgTIqEis/kDO6snYQAID4ynAAmsHwen3AULKlcJDUTsWiN2eac07HLnwXCxnx3NE
UIOezibTFSW86Tk4mBInzwgQRTe1GL0G2FX3A9YLl+F3ZreppjUd1AhGlTYg9RLnfIFsKufBaipR
vgiWlC+h7KxpRQHbDEcm6hl6mUe+y1Aebahgej548FV951qmi+rrFC658hQQ4wxpsCerWRyTUKiO
nCDkALrvf/y3uOx5/JSWs95O+EMz5/aa3omhfRwBnmCmY9RS+KOhYYTVJ80g3Gy25EU+GVquEvPw
bJ0VqouYgysJiM9YHEKcY0yNu/DLWRZYJpHeoqWcohICwwFA6A3iQG2GcYG2zv5zoweMdSUvA17Y
zJWLxRXfIYzkgSdFflOF0dW6BmVDVFcC8rZYywGDaWXlIoRXCGb4jwsjtdzJ/US5+zLvds/chnz1
D2Ir79TcbQvRISyP5Ocf1DhM17K+3MvwkqbirTyJwVdvb/JZ1IPlrXjea6NXS/AGVr4gNSLcb1M5
LJ+4jeAEtc4vx3h5IpN05TOhPXVdKiiXmguywO4/OzULKaTs0dLkUcsdzZtpo/Qi6qMvQy7mFyWL
fjahmseM7vpaW2aXrZiC95lMUy/A8ZRTWxe4ZjHpVCSi5VWu/FsyTv9D+P/33u6evDk4On3z9wv/
/Er8Z3tre/1FM/6z/Xzra/zn3yf+o6n+Ik1WVnZFSop05V43aZtnClaup6IckA8TxU8Ys2oFB45V
qzPFW/HYR4876g4LwRTSRVzsnR+eXb7/4eD84vD0pM+oyNPBlz5bkB3Je9+/t8e8f683ooQBXqp7
MAqpVunRlpgEBxr0lR/0xspBufrHu/90et47PjyR/57tXu69NTUwAmV8Qqh525A57MO//tf/Advg
eXd9oyt2MD7yWHE9P+BaNzQeuJWoZyhIBipm2WAtUdkNhFrsntixDKxtrHteAVSYs8GtJqTLCXar
Gcd+P1MKnA2bDlNRHycPdBRqfWIshNpa6yrwTzW4KWaPKE/L4yO3XWtHEQnC/YrDbM8GDOG1gapX
VsqXpjRUsfSwTjeO/8I/gfT7nQz1gVq6BfH/nUcPFXJaQ/3033T04ZdKpIu0OjjdCiUP3Npe6xqu
9USeKV1QrE0kYzArQ673RIzcI5W9GKrUlO7FBA/YO8S8tJM3HhOWGpKHfCz0XnMr2i0doZ2ncz8U
RX1J9gd4R1pIl8D1dEHOmA6OjA/Flx542n1kgqD6j4ztK7jisDWhBhstt0F7yxOVxjawdcATVmV+
tQ6BetMX1i6W5JV8/VFLMZFKoRZiBUJj4+12sHMgDaJUWOTCIGurbY7VDnpb2gocROmPTqDx1Knt
FfjOQ9mR6wSEdDJ7EzOL7aRgqfePPiep4mqXcjOFh9YeeTWfzSbj+J4TZA/fl0RX5zaNJTi+Wfcs
p37gG3ip0NhKhcbWMqFxFzHeHRs8j9S/j9rjXN9Nu1kXHFsKqq9GvVvY8qaXP5g50w7+TE/dkTeN
7AzOTsDFCeTcGga+laIa+rzMuGeJDj4Dga8817LT6ECJLTFjiUE0owr/Rre2ZeJrhP+aeXFeVnI7
L+jz6D2Nkq8jN34MdC90ghg6voPjvx6UU9YR38keKJFU55DtDq/OO1iYvgwcH9t+ASB/miKSq8zh
++gtssSKkmOlwUgayJqBnCethIuT/FEMOS1eLNliDLGuVAEi8+DMA4RFDXofBQLvRrPpQAZiJzsv
MWT47nwOSVKKwjquZGXt0KB9VYhEgtQwh8r+XBY9Rva32f50cEt23beT8YS+ffnZvUNSvDxY1g8c
2MkiQ5/Xv/t2ExUmswmrV9DJCPiPt6j+j2D/E8j/rM1XPWAs82fRHuTNvkewvZNWr8fdglm8eiLV
2+X1oDJc+bCiY1TwY5I+7oS8jFzr2x3eQCsKm1Sh2i0nPa/RpHquYB6rs1mHtZWF5PEAkIeyfTbv
S8Sat4YNYtBwD4w6XrH9m3ngPUNbCAID4QPSxQKxQdPksvZ+ii+cwjp3UEoPISxXIyNCp2uEzNTR
iMf4NUVjyASCfJeea8uGUaTyFLuGY+DS9CWSU5E14DiCn0vL01w8vM0L9WMTEq39/DmfOBp1lsrm
rSWyeWupbN5MZfNmTTavfacKXSRYTvw/3H11IbyZrkNfAVxdMiFYjv6n6+vi3gPjC/n54ZSmWrOQ
TpGRqNy43lGNbqtOTOgnFkLDhsd0qOJg3bHsDG4cDtkwDf3SuWOalr+OxuF0WZfG2IUVzOSOQeV9
p6/JyyiCpyOtKYjtDotpCRsffyqd8BpT3FqGKN5SwIZxesDXpAAz/a0g0vZhMgFPVCY8aMGhEtHJ
bFstgoxztViriXEkq4xTL+z5bejaQVLGwDVo+QY6TmEgsFWMyaTx1Fj1ECRAcV8TK4PKiiEcH0UO
8fEsa/uCs6olw5/ST5Tl83FI/TZJzd52vehCETthxJFgraHfRrXQc6GtSkcpFkx1sBqbuF+MfIFe
1aQwglHg4N8Oh7jDhepBWOcPMld8EWlTTH0YzJQoqLTlSpdrqL0KacZOTR75ELiStGeWcP5ED220
cGXNy55IdkvWBzWFZk9bSaUxQWiJMZZiq0H5bQARLax+cthNQHTqec0PHyYjjvhLO9PyrJwF8y2U
9LOzBY5s7Ucv66/1ueM1HRwaDi0HtMuj+eHXiMfjA9FUOHvkQMQNGiPxuuXArDOdj9yGsqAidSpk
cZUjJrCfFA8tMQeHCl5HfgSEEG8CW1S7dZj9iBR/ooxcFD/1EJNsdRZOgu3v/CTIzfGnFbNe9wmd
X/dH2GLcItxnSw+PzSWHx+bSw2MjPTw2lh0e3IN07zOvMPHq18+OjVh5u/RqFvXXUxWvgDBWVDG9
Mv3zDnMW+175/CCH7xPJii1Lm3mypDLntMSu9JY0otTy1ZzEFVhc/WfKkK5ab5+HWjkzP6pqgqCO
PfPUxYBv48WaZQppZyr0w8C0oya+EBfd9YeJqo7qAYGIZ7Ikj9m+Vpm+BwRYPHVuLZXuBy1BvTy6
CEC36swgVZuG3XJPxyNPiGbIKDJ5wHV6d387ldMZcxVwV9R1reV7mpJnPivPc0uKckPmamQ5maRl
t8qUY+xANJuW1+7ulxWku/EFJYM6Cwc3gcBnaUHwQDlbLpfcoQm/stxux2VFj4Mm2DEowwJaU2a4
dBOlsb2kf9457mRNgdmpMZykElcWwU9sT4W05fUBoae93dvovLR9EirdkhUZb2xv9db5tI2a3Nj6
rAa5sUQIbCwVAuupEFh/UghgXh0oTquKIfXUHg3DrXpLXTSsR9Egbew4O3BIUbbdmLbdzFhW1WZU
3NA5k6vor2Fhi15VjIYWjS8g0cMKHkwtACPm9+SzQugJGZQ1gMUah4VJgAR7YGFA4mSa98GWQgjL
KNLX0O0IQtCCP5qfQ0G2qaxapq9n/Y46MNHY4krWnffEJvPy+MTRzKYVNTDZBFRCcQRRT3m6VL8X
utKQrQ76oGITb3R4tmN8TCKZo/DqLXuZdEFg5cKgMP2Kf4EtYBpTn8isioR4Pynpy581gcfIA6bX
x8Bx8jhKBV3gABlAGgB7r5kAuK1ee69saKMR5n+rtkE3PrtB15ds0PVelmS/26LRRVDbHqrmNGd1
6e5eS3f32vLdDU+llVMXlsnRcFr+ju7KPLVX6pt8zVZ/mkeCtb4fKWM0P6Ptyp6mfzp6vo7seYMI
zoGtB1PdCneqCmEqFrJJEtNCoaNsjule84fu1FJosItIQpWH4skJs05I1gHVOo+SPF/K9VVXNrlD
FpJY5DJq5yGG4Yme9DINQPLspltScq0EXjHIoLUQZlIQ2IX3N1gFcic6HieBZ3bEALrM/klnG/NU
T56x2dDSmbSVPLE04fmMJz0IflLdpoYnKB+6ycA7+r18G5Lag4r16xk6dAZzqBdnhGH0yqalPhMT
ywZl9stkErUoTZVXpBt3cQCjZwxakX+ZT+gLmN7O7xAdzEPVikEU0aA3b1Vt0+wwvZ/J0lkzh8rX
vpM/9GLmi+W6mDQuI9pFMrp0Q6MO1o6buKTbPBrDqOYhd6zyrIII3eYoNom24hiiZjSF9TxIbFFO
ba8x9rH4mHn2ohjo5CsJ3eC2nsUThr/mkjCfsb5Zg2uvzdY8T+xw3zDa6vvMtFiRVG7H6+433m94
INQZhlsVXsKzsYDy6DKIAYYqtah3Ag+dyos6RXBN4cstJUr1Fq+bhtKii88sdiQLcnSht+ZObLhk
QZOltlBCHOADPoxHk0HSNJUiEieIoeO9rA+euXPRLXU1WKfk7A3jZ9LognybD8b7G0NrSnZjrt0I
GKwM9bR6g8wux5+Qx42qd0UhhVcU69rVANE5+Jc7O01rPH8J1aHO5mLuVu1YcSct95OGzplfRMpS
c8mmHChmvNSQEvXAzi2gWD2FbKjrjZHKKgKa52kC1bKAX76gPnr5omgkI8PjDE5191LBk9pA0rVP
VMSRkiCNOtMSxcD5xQU2hu00LrOX8sjJx9LcYUwukge6IGg6OFT7IpukxcoUTB20s9kbkcqAsbsV
C24dp9PGWsvgP6Xp1sUIDtct/OG7Fp/mPhFkDaFhD9bVwmp475b9pRWCsNKIfHcxm9/cJEeNBdgi
O3loQb1LDMwR5A6iCy/XkCEwiQPMXhQl4TJdzSAipLZDk2s9sbl2GCQ0J8Sqb9Vw0siylS3WoD+j
CZ5V48E9qzJwwA5LeS38ggTGTIPks6nsu9ydUVcF1MsAupw7mtBdWYsCqQeQa1v21OA6lBE3VU0o
Z8fQ5wmEIWpak1QRicikdbQLXnSW50xq6vK3nQaUpkLIuSqXpwdb3uQnMqZcq36BgNOiXOezipq6
usgDzQuZigz2mZjY9F6ros5Lq0AOPQ0A5fA/PJFY2HdvQX3CkAynqOlforSog9OBdHTNGSvOTra1
5uEDFk45Q02ebW248ZrQ3lDvSX0KPKq6yuYM/mMGPiY6cwFiylOPEZJSIV3LDcYLMjasdVsLaojt
uCWWw3rvebQc1hupQh5ZQqqQmIDz++x2Lvtf157MZKXwf6FaPqKeUolt3hdO67SgXl+fkCC8NARl
Yy31khJ7U4lUUrZnDxM43VBbZ+BBg1CKX8Om1A1shYqDkLoea2RXY4WsbXkvhsWdVoi3YCPYNflC
SWujoFUflpSq5tkiiGHgjGcqm8jIFD6AUJT8bP4Qucrc+k4klyfIUWzTyJCCWUIXShLTiushkNsm
TQT/SoAXQxvuY5UFUEPhcHt85krBg1u6VWq91iWXrMHESPb7hrK+kI+vsS9byi85i3LrY8Ubt5cu
6e1fX9LUD7FAu0ujpOuW4+a1RjGn5L52cCISKTZbKVrgOLsqh2UaLL8fzausdS77mSfpFhJjRvO7
cbbBj61c/ij6EOtYmFgknVzX07aF+qLLYtzi1gYFKQ52RKhxhNzXYvfaRPYIZbwkTYiGpD1DxzxW
oX6JYR1mf02kfxVOdHTlBDqUflIvlJxDKOriV1OPzltHXGHkThtUCf90SO8JNTtcS8NS2Z5hg6ED
/oXYDNqmw896LoS8DXuftVttI7AcZpYO2WlhJ7Xa78YMtnbQ/fbFfcGKvgNtWb/cp19/Autnbz7j
dwc/GUeFXSjf9Xq9DsphdQhVZGt9qA6nPKzdeoMD7GquJNztjbX1551soS1mwM2H5SSRNCgL0iQY
vOeMkWtPGWq3jgfTT8XI7qq+0TfblTMqO2e9Jrr8phiPh4/ZpVhMg4+TT9XHR/leHvUKRuCHAcsp
ZUW1iL8mNtX8ivPRSh7Ybr0djG6yV4Oh5dUMEI4fIlggD/wtv9uXJTHK3pZ3cJ21LF9lN2YNxeBp
SEhaBtrWcAQaPm1OuTFYaE2VSM10wzi/5Y46m8xmRfT2XExEgk1pxF7McIr+ITv7UMqjJ/cf4rcy
IkeWBglddnV3dVcDlaWoOFMdhPmwmkMDAaQrmJ38NQnUtKNlYncEbTIzj1bKHWKYyi+qdp3JNwec
8rIawgCnuW3UTmDpKpByFSLB7dbFPfZV9xhJUKgtvZ7cEWXzk4rA5O8ta9U4tSxlHylXkAhwGKF6
JXhdeexGqKorPK6ZuITsBy3axLoP5XTduxREIGs3tnKnbi3OzEgeVDpkhgaspk0wNByTNCLK7ijO
L8IKChjmZc1IEImCzfXfZU4eVZXo8lcQXD1aE8exw1AGn2A88GqpCuQOikBppeYxW6sxOwlZWiYB
J57+poVYeZr+wKpCKxuPoGVKKUCcO8aomN/UDEJps9LJo92TztJTEkeSSUDpzN29UQVf17zLclln
6aG4lR6KW8sOxauCm45b2Q+P+qGo+Zu1C5Q/Zsq6pNuShZQyVq8aUjyv7XY1GXfgQyir0jL2/dRs
/1xMJ92Hcjj7kDNTy/IRNdekA8/nuEs8b+Y73w+uLQX7ej6V4aAjr2YdZ0p0NkBVXzFGfChAdqN3
ofheHmZAG1rAXMLemhGJg0vnISnIwUkRvsxav21liebbkt60arfIs0wmm4uttdNCt1pyDa7ci6me
irlEgVUxBWtsPgk85JM1bgdthLOTreop/JYjS7e8onp77qvnE8N4njDVIEKKaDJsL8mGJP6HLu4b
vixn2Uu9J8qJyqVgebD07Jr8S7K1LQXKREnNoVYxstblUQspWyUCDpnmEHFlFVPYMbYOel0a1pO2
u2qSuJWKgIhDagMGOGXHHA7pfrLrDSQzjlZA64WvIGYPEk85PfXswAP1czm0y2lv8m4ExYI1z/fQ
s1jsIZ4f4JNSajeuIrgIu/Svy6IApt6962iOuvN/rJYtESZbXyZMtpYLk81UmDTSEb/lR68Occ6S
IBLlum0WECjKc13AbMbDOGujztGQ72U27+CPRJqYrmz1o+M9HSWnRtUQfTFXCjBSZ5KyaKgsMojh
h6nDokGoa9nQ1Ftihqm/DZecq6rqBJSVMI4EG8xAQHQL654KgCGSyKMiJomu89DFUKrh9ENk6XAV
y4FMcdCPJobO6q/ZVnkyyAyXNKR40QHYNX47615HKY0ZgaK/EMzNWXmH7RVScDQFSk5Nh8KsYaJ4
3kmC2LJAgcB05YcPZLJ+CGUChviLRXtfXn+snFerVvBIiiyDuJBH5QkeckDZjkuKiX9UYOwWy6Ai
sGzV4GDa8doVrBnNlqTgQ2eRs8dYO5GAylkAqWkoh7E8gKu4FfEUWljSytGoFmIsCwD4UWUJ+FQF
9FXNzkiqnxzf30YJS8JSWrCg+nJADLq0O5X0cKZ5FX1u8r6VM9OxD+fadDJyI7VNaaIqoEqSPBqA
anCI3kwGh4tJNIjk1VV9iSNvDSq2s/u2kgxELXIYaDD3Gjk8BJg13ZeeW1rzbcgpUftEHooAc+I1
c5KX15OkTHup8Nr8MuG1uVx4baTCa+NzwiscqoZNJ2ZcXV5tLF0fcVL95GpVAc+hgPcK5K2tniYN
BknJihOznVKcXSg+c+vuOsIXsnmNmyzotM01o0rNIMzOs2dXygr4QS0kxxqXowTIAErV4rVcg8RZ
b9cHICGj15N96vBLfMA3oWWrO5gBB1wWe8tDN6WvG8BIYB1l7XRJu0eY1pveCAUpXbVeSRc1yRhh
4HXq6arAXU+5Y5lH/VU2IJ+4FQ2xq7ahdOGx7lJ3FvZpHuKivL97DYMZH0NxAXfzitWQjCdhtP1d
U/mlyexM9NGBqmLTLiPGoRitZ3svlvBVSVA+FWWsTFAN1RDiQzdgybAf/CuekbynIoTxLxr851aN
3YlV7TOzX9Om228vj486vLuOSLVsu2582XbdWL5d19Ptuv4F23Vxm65/fpvqugxQ6j1ZMXrort49
MpKgycmKjuaxrCD4uW/buH4nCAwZGCZOo9h/F1WryIv5CLcdRGvqvAsHoimGTASjaaj1mbKxWmei
KrXSEKjnNzNWtlQI6Jnx7FkgwYk7WnoK2Du1G9I0VFMptSJ2PNGImG02jfW37aW5MfTyioWgJjns
zdx8qb2IFyTNuH2qGr8nK3bgjOVY3nLyqQHJpg5gSYTH1hOm5K7bVcCyKrvVBMp+dS1ThMORv7zH
7oyffNOaTMBJGfIxtJRnMnVNjHp6nCV6i11feaT7XAttfHSog9GsZX0LQrmNHDZ1OM80885K0gyz
OwiQdH/BqlYEpVSGaApLcp2lYrCMMJEeWZugsfCBkMzX5j4502n+BLCj2ulkfGY+JPQnh8xVZd+8
p+DXC5Ye0OtftuPXl+/4tXTHry3b8YvgkPUNj1Ao0skTei+/MnA30eZb3w4thNWdL4c2vJxflTme
MILjT744E4NxgrSOs9F8BvfB5Q9y63w0z1N0NGTTVePiES2AamXycc646rgY5dlrxAXH4Pic0QlI
/FZ5kPzS8L0BiG4+lA3XUYg8VjOZ3H/2bE8xzrAnr9VDO64ho41Mv6smgLSbRfAyi2gbspjen7Vv
izGeCC9H5XhiHQRjuPHpYDRUtcqLVhO6Mge764UC3T8n1KToXNNZkS8iemGpsoSFVVt0w1BIIZVz
MrRYq9KjI9louiOPIdPuNat2IeFYgPPsmaKJmrGSfO9IuZ9KVAQaaGmPuTGQrf4g1TOWFtFbImt8
qvkNqHzAKPmkEpLFwmXFJIE8YuRlbfOm5GHI8kTo5sgMLacY+jxaHpyBBfjCSH9npwG64R3QdBHp
Q3wytHB9NVMmRW6xtIcwiLnCQQ2N2WM4eMxTRCYDiBwW9HX40uN6jClDE9BIRV8P9n8ra9dxhN0x
33mZOHnroVUxA+Ah1egnA0y2rcN8EiqSL30azueApOa2c4o3IZIlp7OgarL6BaPa02mWsFc7oWzQ
DQNsEEh9zBj3x5pRHvaIApZpeoWDe7YtsTwnhieH2VJqfBlE5arjLSX2uzQxv0eymK3GxHA/3E/Y
W3SnG86lmfF6yz9dnJ4son9CTGCD0XIdDqOYjE5NCz1qPoQO3cDP5LYs3gJSULT6UWdnQedCd6AW
YDUEKeDhVk8LSgVwqls9ASOoVOKyBmcACbaSwgCwDUO4TgTU4djKKhWD5GfR9DTj7lZeP8DQtpBa
aM7PlpX9T2XTgbRajWGGN+/LCnYtpt3zTWrU1kmZjnqu7gd0saLCVrRNsQhGsw8/99PSsITaG4Eq
529HuxUcGjPfDMovKEuVmNE3o0H1sVvxXKpK6PTdcEceb+4qkngveyNC8HoyHdMfCZ1xOigrjXCt
Pw+FfY5OldUfv7kl2iLQ0zRvKp7KIsuxayGYLSfD5V+S05YHQ4p5emFFW7DAFarcF5V562x1yoae
ues0dZPRg7pEJVnjvJTTYcw9Ar9TwEPeUamRsbhAlBWalf3IpttWUobsSjr6MJnedeWstER1/Qux
7BRPOc/+9OnmCiv1p/X1T+PrXGdy1QZPTh14CuUI7XipQWCJHxpFvH0/7iKnJI9ZYpl+HvAITjjZ
zSkp6u540pVDpHsvZ385Km6Zc21+QHqjySg8Ig0ySu1k0zrBvK8ooIupSA0swQcnu6+ODvZlGB6L
qlP/mzEIy9/0MTvZ7O7+pnqJOf8oxrhzEzs1cb9x/6vdiwPj86v/4fjg+P3R4fHhpTS9vr35/K5j
ewtCmFV1/aOL93713v6Z6fbJlzLq79+eXkgLC/5UVrDilY2Q2OgSPMRzVedO7mXvxk6o4Wm8tdbu
aLWH9Lqd7Hkn/DGsOEwrhUP5M50J1cd6K0xW9JMuyTHb/M5zzAKvlQv5D9JQMbaagMw8BTbfnyrO
QXRPJ5skfmBK2jJNfC3VxNeamviLGuwAT4LFfbfGfcc38UEAZK4MUHeIUvpx8sRJmiw3RWQL8Ujk
Lyp1xxWA++xyMJysWllCwumxKuN7KxrDqKsqbRd5JpOpRc6ZO6S6fz3I7FmBUIgAE6+V15Vn86Hk
nJG2RxwRPAVAStvtcuS6Mbuvj/PVMACoEFCIxJxAng1EIbP1QD2W0XDlisdM/U3OKtfrDUKsJple
/t8UBq5QKOqjewWDftnX78WSvTO+8r6u9ByknGMr/fwERKEt3XwmoZm8pnUhNcJOhYY5JFv9THQr
pItZjG80uNYSVHuoPbCrcwNUNREwVkoeRqDjdW0pwyHxRlSd5YZSqyWwkFgeoLnVgm44UML1THfK
IPKui4rGoKx6T4Pk7CykdDtUQlczcwz+AFcQKy7wF2fVYwWOFbOIwMNJNUGreszG0EWfAerzvuNK
xScq1+2+NjDsimY4rPqrl2fHUNOgAF9cHHXMR7uM6U61wIhTwSXmei4UuI9gBsUs8RWwIcrx3xTn
xDE8rK4Ch7lHvc2P46uYAlO6vMC5I7Nd3E6ZebmT5Hy7DECVojK991dF5V+Vb2X3rV6L3TK5ayT2
ogoAOSU4M9r9490TWV77f/hmPPkGNUbzK6Xvyfq8oa+TRQlfmUMGwfiRxrGVoohJaaxNQhnWeNjL
zkMZB/Qckzx2SGoiNpzNitzaB5VTCs/KlGsmRieQqn85+aslS/uYWKp0zMs2PTGYKhoU4hpLgF2S
QjieK/EYayNRrXulCeeDae/2Z2cI5qbsG+Bpv+MVAgtYpvCN1dA/zHoYowSUdioLb0E/U4W53p8+
MpfyThRh5VwYOvSxEuDkbjYzfY6VLjI8jDt4G+mJtxVOPF9VGiXHsoyMIN4LR1T1JZi7SH+gBe06
j6o8RSXSEt8CgULFmIPMDOTSuFwpozwEpb4lPdB+1G3VbtY95oFgJU8pZAJoUURC7njQvyqvmSjI
99cAxgLtrFEmaFGryXvDv6MEpoYtVn5SJlzLKVafQKAJyhXhP0+JBVC0JaecHGRWYTYsyIPIeF0t
ZVpRFV2j0BTsaXEjvfygEZN7oAgOVExrTUYnOiWUW4CbsaRk7j5FypC1b0eTK8Uuu6cSRQYBbSu6
MsyHsuouFHNOqnLUno9Dq7tnhy89oycYsXCNlBqexMzcDTzTWB8T/Sp1gxZ24+C+0IvUCyUtpTOI
+gLOjSO7RGaFPKKgDB507TDz6mryk/xu6eF5rXSvPqUyf5SIqCGBBiIv/Ofd4yM1T8O+XQonr9lw
wcPm1BnLCmfBskL7jcQ2omwp9Q0/MW8L2oYYMnUc1L7axZ1YUus3Wm15iN4zIj5iUn21kAjPkhG3
PjkKsQIqEO1YrnvDqURXbN2L1PYzXgeHeRAyNcvS/sOaZY0GEYFs/7HigsdTDYKMX0Oy2ZeR8IDX
x8o7dWeGqQ/I7QpKMhklDlmgkyiD9EgrBYp79X7yFCAhCkjaUJ4JtYepp9CkRc+bEIOLmti4S+V/
RF/AIIAnIvd8zerYDIkHghs4qwA/xaD/KtwOhZVJsumO+TRODBJeLl/F5M5sZzDHCWka8SPnTH4f
zqcKg+PpK87jx0/d+b2eCirj2458XS+Y66jaHlx1BDu3QY4AXYmVlSA99DUrtfd4N+oT7wF6/X8q
xp/efxpMoc07bZgVWWiiArWDQnVddUSvAQ2WKsXMiioN0p9JbpMJFcEUJI8jSEeYiBU5mlc1Cydr
wxmXWywZb93JPYCmWa1W1KF5h+U45Oqu+jZoaaLkYuUjoUVSh40eJCIfkYT7HwTzO/0xptm/6zM+
j/+9tr29td7A/37+Ynv9K/73v8fP8eFlZCJGkjaJO0Rf7NBJAcKy26L4uC7fKExJMcTnqid/6Igq
tjcaQPtt745xPNyX152VlbNiyn2kIVg4l8UYEItlTOF8g5RN2YY4xm+p/JhSTDS1yZUnsAyIG7nC
2C+QIic3s4eBlcKIYjARfQSyQcwjog2oWqWnSVuT/+0OuKjlIUNRXldMiPmfggoDYTctja0q+o9j
+pmY+foE2gsYo2plRja/nP0Ea9uQPsm7gq9lvsgcziNL0aJJNdLBzl3CizY6WiHAZkAG9d5Z8HyC
sQGSmw4RKxUePpghHt6krFZu5tOxuj/xuiL9JnwiLE83LhUCnd7lyVjrbUThJTnD4EpEMd9Fl4CY
0WVw8pSVdkJn1f4kOonIPsWdZpW0gbiE1wEs4hU8OwS+hWzWOFb9NcU0uHx7kF2cvr78cff8IDu8
yM7OT3843D/Yz1q7F/K5lWc/Hl6+PX13mckV57snl3/OTl9nuyd/zr4/PNnPs4M/nZ0fXFxkp+cr
h8dnR4cH8t3hyd7Ru/3DkzfZK7nv5FTWOdyg0ujlaYYHWlOHBxdo7PjgHFwIl7uvDo8OL/+cr7w+
vDxBm69Pz+XYPds9vzzce3e0e56dvTs/O704kMfvS7Mnhyevz+UpB8cHJ5c9eap8lx38IB+yi7e7
R0d41MruO+n9OfqX7Z2e/fn88M3by+zt6dH+gXz56kB6Bs+wPkpeau9o9/A4z/Z34e7hXafSyvkK
LtPeZT++PcBXeN6u/P/e5eHpCV5j7/Tk8lw+5vKW55fh1h8PLw7ybPf88AID8vr89DhfwXDKHads
RO47OdBWMNRZbUbkEnx+d3EQGsz2D3aPpK0L3IxX9ItlNrvdLpZUOR12UbbzmBAG8PvKPXQWdoGy
oghCzvwuH8ZDWkbpmjXtT8OZ1Yry40CjI2K17itZzJkrCfYDERd/HGLtVrb2/Arkiqt6efcSDjr9
fSVr/LQTP1Qwhhb8es4y7d69Odwx0KXM7QFT5zViS6HdVxf73c0uhKion8v6dg+XzqxaZUgKjlkP
NX3Zq10V40k5u17125gZazX+ivV8jyh1F3hHy1u4r25WE8yes0dYSV88tI+Du9Hq/SP+wc1ieUD/
/NJ3nwPD+vbjYHo3mExvpR2RxqKfSyuD+xK6NrTViZws9x8ea68iq/TXW3+8HqymLaBQprhBqs5P
d6T+Obt47QOz/O1mpRxqq/EmmBwhdPhF43NX3s6L0a0o8FdybKzGu+EcakQe09Z+vanm3WnY0QKX
6YgtabB5+cIXRurTjM/g0FdnO93FFvKTR31UBobgqMTOoO1Nc2aFHtGw94dUHHYivWq7NqMBmVGr
mRDibYvkx7t08pUYI8zaR2/k6018bYHErP3GL2SIUW48vFz90/p6xwKK8QIRZvuAr78pNN2ML0Qf
kEZkQ05JnrI2RodHTo9FvrLENxFNcbH0J8hk5RENH13IEjCshvoZXk5XCBcPaMSXooBYnLtkCT0P
Xc1KLCunBq1E+LqroZe5AB7Or2dqrhl29SvW4BPITYWwiObJtNLir6D9wbGLi2ND7JvesjIQ2ThS
xQy6Ux7buHpk5Y8ZVKqjKDiZ1yjauFpKUb7ymUyyWiJZM4ksppCt7N4NfsbZotljORPHYsLYFySK
pfO6ks5rcHvkCSG4YxrgRdVr8h/QIvz68/Xn68/Xn68/X3++/nz9+frz9efrz9efrz9ff77+fP35
+vP/0s//BhuH12sAgAcA
__PLS_PAYLOAD_END__
