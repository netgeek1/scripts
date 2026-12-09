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

readonly SCRIPT_VERSION="1.1.1"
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
__PLS_PAYLOAD__ app=1.1.1 sha256=c0b14325a9c2ed770f30e4a7ac10c30e8700975fc0cea7cd0906e6ab59b9c770
H4sIAAAAAAACA+xc63LbRrL2bzzFLLwVAQ4JUpYt5yiLVGiJthXrViIVJ8WwUBAwJLECAS4G1GVV
evfT3TMDAiRIy47iPVVn6QoFzLVv0/31zDAHaXDFs1EU82d/2acNn91Xr+gvfJb/7rzZ3n7WftPe
2Xn5anuXyt+82dl5xtrPvsFnLnI/Y+zZ/9PPc+Y+5cd4ztgs5rfNOBK5uEsCFqRJ7kcJz1g09ccc
G7ydR3HOLu+qLZtRAqqIY545YsKsNNtjIRknu4T2IWvmSyM7tvGchuv0ut7hced9l0WCzaIk4SGb
8IwzPwlZes2zLAr9y5izmyifsGaTxmv62ZhZ+YSzYl4284XgAseMclEeV/A8j5Kx7bCzu3ySJtAy
uAJuBPNhGjVllDB/Nmtl/F/zKONTnuTCyW9zB8d7l2bMZ6N5HN+xjM+yNJwHEZJEtDRwiPJ8IJsw
guHzBuPOmEYAudLUezvO9k5TxNG0eZmmVzdpNv1ZTPyXr3f3/iH7/ITNO3NonIk9lvB8zPnVNvuO
7cf+POTM6iT5JEtnUQACfGL1d87fl/hw15JsvDs/PWZ/v1+0fTCoc+fszPu1e947PD1xtx34ZxhH
nbfdI5ZmYyed8aSwJ+GQQTl5lMfcNSu2YbI/DEaftd1CLoIsmuVRmrjmGXQGSwUjCLBAgEJi/45G
IyO68fNgIl9HWTpl+Mhu+KWIcrAB62M65bnPvmdjf9YEXwq2ZD+CBLBMQdP//b7E9sMjevpSu665
UbumYXRPfmVnv/c/nJ4cnJ70P50f9rtvf+93908Puu62mkfWX5y8vXj3rnvePVhUHJ55J6fefmf/
Q9c7ODyvVBwc9jpvj7oePivKPWi3/7FoddTzDjr9jtsKfRBOUfbx9Ljb79B4rSspuKLu7PS87/7Q
/qFtGPunZ7/XrifWyqerpcb5xYlaITusOYUFNdMLmzWz+j7su+9YNmXN0ZohFzSwFn4bNEkwmabg
jc6Z/332G1Ug/TDU9CqMMtacMclwiTmoDCbpTcK2Idxt79H3mlY49pt2mxVCg1LNFhEB/zmzO/Bi
ynoMWMMnadLM0pR8ashH/jzOf2RV15bNEwFejfmCfBsSI3h2HQXgJYMgnSc5NeZ+6BgXve55mVTj
0+n5R9AXEWB0fzs77XUZaenX06OL4y4bmESu2WCm4sccGsaHbueo/4FsAsiNkhzm82N3py3gNY+m
PJ3n7i6+YAjOmzOeRWnovqT6jOdZxIW7Q8axf3wAkyg50DQLUeDrhPtxPsFJn7PTBBx9mmHgQEc9
z2ap4HskDhFMeDhHccASAVZpbWMFSIfFEGxgYV+j1KAQQ0mWBlwIx5DTj+dJFKRZghM2L/G77dC/
PZQFld7g9zY9NuUUgkp2VZFkmoqoh1roUCUpboIdNsGKiMWQX7fEZCq7gpKAlGacjhGrURl+gQj2
4D/g/CvjP8rxr8YYCPLevH69Dv/J5wr+2329/eYZe/1f/PeXfxbr6D+F/1+92W7vLOP/3de7/8X/
3wT//601F1nrMkpaPLnWocYwTdOoou2mguF/CioZCimFKcAmdLylgVrFOK1zP/SzrNVLE/hDzvzH
Jezvh6EcQKTzDDwjkwMbMeByAGQiB987BcTO+ukMQhlQSXQXxLHzXq/B+pl/lbPryGe/QwSMRnf2
SrvZXEy4aBinGG45pBKtXziAeHpkiBgAcKMMwHfPBaYQWYoOGor8UriRcQZCCgiCXRw6xq8yeO9B
EObM81Qs9zzjkbj9CAJ3gmHt+LBPyoqmszTLIcNIgjxNY6ELJlM/0M9pUZpx/SQwxcr1m4xZILei
ACKWsegl2TVIsaPYF1dMVb3DlwY752IGquQN9k+RokAb0AniGai4obs3gOck9HAMT1al2V1pSA9J
0uP24LmY/zJLb0DG+lUiDf2G9hGlC7bILIpXmGPBsjaOogAsyjBKWmAuBGhMPkxDQVsoqWjpov/B
I5jkglQdWDlRlibOmOeWCTC2qMYQbdqy+Vmn19vQHKtVc8DcPYBNBxdH6yYot5CdII9D5GEYiEdd
qQ/L8xJ/yj0PRJ77eRR4ozQOeeaa8hWmQtcP2cUoGg/M485v3j5kCd2TvnfUPXnf/2AOYaiX7AWs
oJev1J9Kl97p/kcP+AQpeadnfRBUj/rcm5DQjj2N+cw99vI1kCnml7A+8hRWvYCygQlux8/uzCHU
gSFwAF/e5R34Cajcff16Z/fBIGNwyQ4smNk2Cu05b89PP0kVaMMwvBxXtAcpExoxEvLAis9zvThZ
BPj9JyASEBasIy9IQ0JU/HYG9kiIraD8wfAInUJ+7y6Wh9O9hizBsg3DALzNVObgYVpmjRJ7j2Dd
z8VidG4yfyawhiqwC5aA07Be+NkYnMWLF1c3+KS64icascKOFqX48YEUtZhUJhj920cfWmmVotx8
cj3oBEBn05kPRMpNAst30F+hfUCaCRbUWMxmFwloac61w+CmCbjosDIMWrNdGQTYSSBDSa/2VsYG
rD/PksJ5gIWnY8DgSqohjPmqvd0AfX369KmJDhJkHwV+zsFMtt76IgqgrR9PlzcBth4WJKg5RsmK
xI1StdKKUiu4eGsqxg2GBuK+areVdlRj5eKs9Mp958fo9KBDmrlgodjNtmVHNRgZh5deWWoQJY8a
Favh+9mcG59Xt2p9CXZmfZ22n0TXuBR+RtdwyUfgaz1FsGQdiMs1388ZBz96x2Z+PgFIAem8TN7+
DRGPq6Aeo/4bhBooPLEJkCQm/hUXRcqm1jyu6ds7SNmCGGJkqEWr5UWz/A1co57FpAFQ8ssK+RaW
qJSuXYoTCU/wvExBUUXlxtLqKfv96jrCaRzq6xWwwyqU4o/AnVV1AvKAUCAscHizwq7FzFHlA/O3
5n4KXjDJm/27GW+e0laZIPduJqkA0x+Ztd3eZWBm1fa9znH39Pzw/eFJXZdzPoKVAwjqLI2j4E5P
0cxUeV2ffR+4JAqzNC56UJw3y+sCexm4LdD80x8wWVgGUqAUiAubskmk6s1a6yVwRTeY3vUr4YlC
T3JYGO/nckih0aMk5LdLY9cAKQySTiXaUzSDvs4kn8bm0lT+LGrRfk3dlFixhpvC9mq4aRSVEoV5
OdiPcEk3Tu/04ny/6/V/P+v2Sg11UPfUppRw76/22PXARJcF6gWfwgBfXuPezAIBIPI43O/2HMgt
psKyH+pGvALu5XD3ZuxfckQjMLB8ROQB69cHjyOL9QtWAP+TNBSyQr8MH1b8ZfGpp/Lj4clBHYnK
g3k8wcOJ0FXvjnq37EVTtannQV40g5Usiradg85ZHyDqoqlEQMEEPIFw0QFZCgs7/fPOx763/6Fz
3u+Vxs6n4aVuj1KiPtd2lRk9xPHBWzVCDUP/hFyaMidPH4+4uuMvF73+p05/H6PF/sfO+7LyR3F0
C34a1vFC+xXC3x0d/nbW6Z+fHnla4yX6oxL91E3mBc7hgtbl1hzRW03r7q+AfcutZaWnxC9c1Vhv
YXffdS6O+iVWppEQaHNTiPuaCTL748Ne7/DkvXd8elAhHteaS7F7EY9lrf1UXkudXYnlZa/La5c+
NPN0gzUuQDI2m1+Cz1YvceqD2S6wwGz+qMmg2cpkl2l4V8I9SA9ObAnA70lOrrQSUiNBe91JwC3s
2mBhFOSrkR0hnflLDxI6mqAI7HKsYJ7BnGVeqDjhN0UxsBXfeYpraN+ggWQ7XDGxwI107CJFTRAA
cMNgWIX2SHMsGbPMCAiohnOoGmDxsJgYRvQiTRGAHnARU1HUQqoShYBDLGhWyEW3WpHCOuRq9pQW
iDzhXxPk0cO4+sFGGNQ2pJvF2bHlYuZ1gU+r2H2E5SzMVO4IQWoGmXqt9cgqj9pp6xF1akwBbFJq
WoFme+XEHpy+VNgeA4whH4eNsmag8DLz8WhCt9GvGDE09JJ1xZuKGcvo0vPkBoTnWSZKy7SdcD6F
RBEobVDAB0t/CdKeRuB2IIi6uN8fI+AEalvUpVEbjRRMcu9NjeEOIphURNgRiDP9PAcAhUddPzJM
iTHMutXjeHpwaJKHxYpORVUxkoN6xDJdVcxjljUmF/dSYgDr06nM5LFneUmtW/26S4MC2RoP0L2d
AVyCnP7+DzncH7gd4TjO8AFPyKRJQfXyHQU1a615TWARoH1Ztxq1QO0NovAGu0X8EEa+OZRx9ZaC
amFhklk/DGmXob3sTDRLKw6kxHaMG2vk81B8Fe9CxCz5FzxRjhKVYKoRcdfUIscjybcX9BdjSS5s
G8lChj8zalgISiMYiomLvCZ05jPyWwT3KpgD51QYA6m7wrKwlNGHmxwkaamQL3ptgMrK13hTno15
EdStOgJBlvZiJKmZ7122/RnvK/6E7z2Um5Ff4XnFZr9L1Lv0/XSgAjKMuWAtOldeQRZUWesTZNVG
Ny3ySikmxCBZWQfjpNhpkA1MlSir5CCTmHtgIkFQhnsAkqQ8i8ZjSCLlFunCJ8utuDmuWUqeE36b
e/BuCXC4/q1Fc5HpyVk5KAtP2hXuyKBZFjRYjvQoXAhzJwDoyxTTubsrQXXG6RAB7VDTOWhuv94b
2vYX51hEs6uzfpJpgxELMLALbDiRSEEwUz+3cBNfgMNzTfAic9xeJbaQ94KpZcwLoYPYAL+InJoZ
Rkrk16ToiGcepo+n5fBS5Z5KK3kBsuril/TJCABqguuUTyF/hXnpyCWEcSkb4clKMgK9VZvhIgvB
HWQKKtQVu5GUi7KhpqgulgFxteYK5V6S3nxl9EqT+K4ucmETlHk5gpX2b2BScLR+Mvdj8AE4iItf
DZ2NoIIpZVgMrC5dNGjTEGBUfdTr0D2HSDA/xn1s3DVDFzPO8JID7W39zyZPUie4Gdh0xG/qYb2s
08IzTROQTxpDlATe5bkgNIsSAiUghBtmFc7Ppm06RQdeWCE9O3jSpeDxF+ih1s3EJT/zuIgAPWRX
7EhxUiaoYIXS0QBCq8KS1S0PagmR+v7Blp0yKZJKApBnd9W4erlwMXQIC6sMFoRVELQ+xMgIoJa0
fFEj6FwWEad1aTfW72rg0hQC0nnXVMe3imghzzSlFMCdZIjUUFlgZj/Kukhu6Ko58QIScA16XNDN
bwM+y1mX/qAhEP4K9jaQw56DdP/l77G3R128nlQjArR3GEWldfktqlrtJuznt+ji9QWkKIEcHd3R
NCKoUNaKt7iws9O2lZfO23gSBBUOfilrqqiMbLU0oxrNAjpKVvQ1jG9gvsT4yLyHgR6UkNObhGBl
4XGqtIZIqTw8dWQycwcwSqCIyMY1bi166PEG5INUTyq0IkxbQmFLfx1J8IrCGNZy/FlWazlm2rHQ
xQBBl3oxtcOD+4JIPKjYCIqILJe+G5Ill74b7MbPEkpTQV2OfsHsFdBtCHEsnQOSLOmfNcEkGmzb
rvOPFENbIA0wq1onKau+MsBsgkq47VkJPliwcE+y2q1EzUJ6CTq4mgha2l2tVNBBq1RxXB5bR/KF
WqIqTepAtuQOylMXQR7bQldymwRdcByCLmI+tUoQYRUfADQHKi27cpQC3ZdOT8pdZulMzrYAe5I1
wdf3Koug3K4cf0ku0zlo7ZKzrUJ+W6jRLTnQls4wC3SvlKq9xjp7DmLuZ2DEyZNBfHWjZgnby6jR
ojsutQatQAo12IjzlzhBsKdCEuSh0cyDBQdNhHUNa68KADXeBAzjjTlgThAQjFpgwbqFqOjOIA3E
XGA94bLFRsq1f1cKL2Xqi5RzYQFBdY0GeHBlFft7FbsMqvZF8wyKpmhjATxiqUpfKq5c3TtCl1XO
SSQ/Qrk8ewnnOzcZlCt1QSN6+KsDVBGZ11kzUeEK2oSxJEklx0wc1mwVKh3j8c0GBUO11i46G0iJ
LMQAxQl7NhZq34TCfhvP8eFPu5ZiGEwDKXj0cj+KrcR+sjUIISeR1+NYTjevls0aS1v/ENfBT7Us
Y7U+VLGg1SarrsICSNWvA+nEIa6aS4aJO5ML2IATACSl0ii/s0QVlcJCFuXG8rrfcivcc6LU/nZg
0k86VGIvt8pgiGGlOdoAth6ZJylTuIXGCNnWvRhsFfuyW8PBdPiwZdJgUxwMkqsU8ANe8xGT9Ma0
a6EvSqCyvUtGMZWJSbUGJpDbcYnkYvgoUK5BNaA1ktxgCztvDR+YRXcQdanK+aHCNgmGkPhcFMnS
mrDr1IfHe0vqq8HD9nIDB/tZprzoNc9ox9m0v4gxs398cMmu+B3+wgBcSHHMskwhnlh+FYl01Cn3
JVGjopVn8uaXiTsNAOjd7S8lmW6EBnGEBn548BnK6RaouQwKyrYO9Z7anxH2l5oFmPHCAaAhb9GA
W9IUtxBObDWYKrQf2L3apS1MBiqhfJV2WgQZXbKlVUD3bJe3iMuM+CU2GjjEl/OiSAP/dYJmLkf5
AppR3niHSSzJe93c1NZV9NMLaOBbBzaCffPkKin93oY2Wl49WYiQFitvMrLq9bDVzRp5N7n1D4C3
P7Vo+bRoz6k+eNDyonrEwxsRkdzv8JM7a6a35V1C6eh1Zwoa6fnN4ZoNKi0pnRYoSa1Ep7DkGySV
pZuc1reDL9XrpgPgV15+Ld8r3cODinLBsHTTdK+8kcC+ZwhEQok+VBMvQhiySzBk0xaNWbprWxql
KG2w17b9YHxuxRCJLlBcvCC9sDajkTp29OZZjA2Wy5bOSYvVq3/2tZaoBluw6m4UQP0GZI1Nz9I4
3mDSWF2yaLwvXdWkTjgrxj2rt1mAH5VVV95UJevXPyVDMp2yScO4Ze3/xGDpaMMo5Q9LpK3JTssk
9emHFSFXgg1/ZLSImT/2o4RI2G7bjwSCOV0jrl1sJEb87cOSff8ly++LpVAsUhQzMAFKwLabzuPk
MlBTlK6YfH5u+unHspj0jVvabUyvBqb8DZ8HzzzRYiL/CMax4iIrWByLK361GgNltcRRQ32iCtOs
3MBGklbvX1e6y6Wvrt251OMLzxu1ANXxph7OxYdHL+GMX4OYNixi2eBzgemvE+99VZ17dB/azPgI
lu+kWqg9mQ8ol7Uf7C+S5xMe2erfROlbduw7eBSIuoS8Eww4q5QlKuClMpvVW5cyE1q0WL6TuLLU
ih1ofX31OlhN4ot5WprMNQfJyzdGrUcnt+svKKnbhwtei4MAvJJpVfMR3Jf6JlBjVUZKa/WSUZVe
9az9URJ48UIrUaP96u2sb8dseQ9dMST3OVq4ZDYx7sk1VTZjeee+YtyPBOkrkuOLnxs5IvFnYpLm
FSmV0qP/4AYa/aLf5QOTHhDDKSfk8gq6Mu1HSBx3kTZKHBs8pcRrl7A60LAecThir5x40CXwsup0
Tj4wCzcj02oguFEdQl3fLBNBf/RJB+5I0/B0ImHR86A91PUrN0eUeLCuXjJJqiXL1IXvBZDU0qp1
axUOg8yfcZWuN2i2BqPDK+Hu2suX0MHRBWkWSu7pYA9GUxtxmK/hbwzl72pKpZIxJFeWAJXzQuJP
bPx1dOr7U7eB/VWLBGXiSsFgUgO8SaVjNmM3FFMuHi8tCaMu0RH+dBZzd5BLXTWYx+iXQ6WOg70f
hsNHrLeQX87HGxcctXjKFfeVi0v+XvUrwotiYNlvSp38Hwk0QZpeRXxjkPVUm6dUxah0AExgVcq7
dE6a81vcmxvRCZhlgzBp38Oc56PmDxKFzmIfnQRSM1J+6fGqxfFLqlUcYak8mrPWMHUxQ1Uynymp
0P9jh35wa53wXATgj5i8kmY7dWbzv+z962LbRrIvjq7PegoEyYyAhKQoyVfakrdjKxNPfNuWnMxs
mouBSFDCiCQ4BKjLKPx6HuA84nmSU7e+4UJSjjNr/8+ZrDUWAfS9q6urq6t+NbXYlxgPS0l9KKmK
WrBN/5fstVNNUcN4HMMBoYqmVtKSmAJ8QVJSg2mV/O84aUzTn9++EMfMQPlpGhw42HtvMi8djcg0
6PXzt+FW//j5D0f9989PfiTiJ8dToJtg7v9393nz/0TNf7Wbj1v9nWbvdrex124vvyk6skk11b5z
ytMKHfgK/rdqiKDF/R/fHZ+s8AU9EUOmvGkOO6hWwGLEZ8sLDOKSuDt44qbeP3qLeFkvQ0cHpL0U
2YEv8C+nA3LUe4aeq8rNa0c8YWGy/ozGqHIrcLD7Z9hfkn/FB7C2xvGfcW9UH/Bmqz9M4WfdSD3F
Gjqzw5Ujxp6EwWz1oCmTczONrQn6gUE+8hRutXxSi60YXMzO4kOd5D03fJFZ4sg/z/NZZ2fnttie
ZedB+1F753a29I2h1+59h1Pooj7wD2OVtIYCSvQsJADMeHCOVIATfL+9F1b6fMwROwE9MkAYEymU
1GboVGz726K1rfJ25Ylzvq7UBd/9P8evJB3kcd7kM7Av1hRIfS2QHomvlalSPGAV1VxlwVVmm32O
oxvmCtuZ5dWdp9717i5QPGxO0ZV38uK9d/9xux0yAFfFUGv7T0ILyRKUuPqmPIHzeKHvzF6M08z4
hG+y3Mtkh807EJiU1gDGJEc9p6ohCIolNrgPFt21Hbp7d3yE9v6VFePiJ7ZBOQNzZICtb1aNP6Hw
JGaLyayPmVbZkV6d42YslqmzCu9zfcGC4HMH1B5gKpcBgXGU78llUDF1p5IgT6G9F6UvV1kLPZcD
zFdvCLqJdeAKQ1BtAcimMVNgyjfFC04YA+Nmbwb3hH4FeYS75oEa2Qb0M56kU9n1SaWJ7LqJBqIh
225XaZs2GnQZ8Cs0FiUclECTT0mJS2lL6uxaHxxDWNMhDAKNegsxJYcxe9ZYXkT4DcFi5iELjWaG
ZHaC4uJqKIK2OqSHvjTshSGvJFJs6wDLDkq0UVo7ujbB2BiME72/K2wfbspgQpeGNxka+Fx2d+l4
ToaG8govYHblRDuML33FNSjjAULwyQ21bc44x/sqx5FfG0GqfAJNaOmbuWFwyBwnpy2FyaCLxG+V
mD+IjYlSOYENrhg/Arl1S2/BI+KImi1zd+8hYRfudm6xxqWGMjB8616IMnTFdQGOWHyd5EGbvWzE
Fwg6C5IZj+DuymW9YtXqsncrhhK9NExzviY3AvJo4O0CcUfOSMPhBYIcHF/HA6/ValVCaEJWW28w
UI5A5H8BlGQNcqHLkJbdEwZdP71QipCqJiMlmSZjxVj6OZw5DxR6JPp5wRTQ1efaaVdHY8fGlMnQ
X6CtRceT3nU1wf7Gc/sb1PwbtKfns33dAXYqy0HAmFd0dA+3feiIgpCi3vT7E9iH+33pEi+3rf/6
z3//z8Z/VCLMH4UBuRr/8f7+PcQGtfEfd9v3H7b/g//47/ivDujROeTqW0I8AG3L223rCEReji/O
QSpPFhOE3Y084GL5Ihp7GcjM8bSFCIsgsZ8xt049PCyVryS9m3Qxz+LxqLGFUIeLs3Pi7KJQAPbG
SnDEuEP1QoJ4ULmnDyTkQHaO5RH8O7pbegQ+A+1R0FVhyzvBMiYpuoF6cFi/yLagQfk5lGS6QFmh
anoTey/jyxNEcvPeC34dSEIv34fQE2SFTU9dBSHqI3cFTjqivEIbmJQKg3bDa5C95jdoVMh3HF7g
H6PruAyyzxamswWiMcYT7zQaXHiE34TPtloHlcsodGZegE5XCtwO3S+xTnGotDChSXHd9FASgHbm
0SnPlBp7Gt/gzY33OkFnchgkBBRqKOta1LkN5ul47CUE5hgxDhcrt9EBAUQ2fhOdckV5dBETDCZS
AI0OqsZJ9XuGcvbWc4GzIRR9EmuDjx9ee995L46PoVljgjTKeEAG0RTdJgTOfwhdoEMgVvjxlXYC
igisYw5Zoyxu/V40zUE6u1G/E2iog6yJ2rNVyJrVWJrUaJHOZhHQuiUP0nMZbdMFsdwCuuvjKFUK
iUrZBIkEF9I5LWEwAU9EQKGizuO9vX0vgAMu0H8TZGAtGcIHkAK0jmdlfSqVVanUpog1kKM+kBwe
kBuyqEnDjS9RYxNuHR8dI9zmcf+HV6+PuEpUU7X+kSZTUQAjpjyix6PhqvAlRqmA3K/+8vbV2/6H
o6IWMdghSLnfdpADqb9N9aOPP1D1tQN/GAxdpb+Kx1BKzOkWM7TAhoJfhVv9MQNTmlPja4SoDDc5
s6LcChPk/SM9RfYVEWV4Ab7OztGLRw1aiArZl7x41VVg1gKpMkU5DM0HmcV48sJLWacq49LyjpDL
8kUjhpAAGjOnJmSmKTED+sZOLRJ2AIRCZE9qBXq3gwwRbfN8vmRg+VEyz3LmmTdJPB5mhHun7gED
5lfok4SDBqsT5oiDWFgog1AaIlTCn+R0kVNriKsEwILlFu0cPdQJkR/4Jiv7sZQMFmYsbaVDBVSN
LAPzmFgJXkAEiEOJjBq6E81hOJLpEz4jUSl9LJW9rO2sVyCix8UWszrOE6ZLZdAI0H1M4Avn9GGH
eZt6pACF/hG6A3k7475EYPPQIM54hbtUhtuj6VZ/BEdmYvpu3xZw2IZmxegpzSmH1gZMtcWqy8Aq
CfqNAo40aarP5mjOSLVcJDOvPHgdDyg8paApN7yHwqQlQ2LpeH10TluiuF6i1V86ay5mGZc5wYyF
Mn1EI/B3yMeCEvgI95jjCdCULFMJ8z3jcCpeNk6w5bAGk7GntnNg6iXymc1gPrMnFuvXZcH2DkcT
OAEOpRx+d4b2RzQEszG80ZBtJz8zLkHHu4jjGe9hOKUMZanu3YE7R7AYcLuGHnW8Y9higG/tdryj
mY+ck977OCAnvAzOcNdnKUaWAu1kuNnxfA2R8aGXBOxUYjSF9sOsN4UtC5HREAdBH8+sld9VCZDN
2ca3Xyt5aGdyQ1IdudbjOs88pNG3Uq4XYCrY89SG/wtR7Kvce452og14e4H6HTg+hx1embRKlBTC
dWmqR7JmyYXFNO43CiY8oy3vHZGkMFh4DRMzRndwCYwjdEqXJzct0+UJgYLjMNDFfMcjHUYGO9jV
1VXLGoRCt6t15D4RCZbSGqfjdJJ+SK8aXheFD8rVJPX8dd5blZ2YBpahOr8qrVrPVKd0D0ZVfuGu
ActINWGRRAfb0oGmJNmubQusZCy1OxiDcPvtwbaszjfpMBpv96CS0/S0OYjmOIv/iK6+R5wPT6cG
wTtpTjhtTQ20bLHdCMA6jt8Sr+xG8wQGC/ETD7aP45hXP7P+2pLYaxHI9taHvYTKpBzUPC+yyuxR
XAvYFQinSr/2l2vuPCoLbqnRb9KUfVYZyeSsG41zt13jOxQWdUFIGMGI7xA64s52b5Pu9qzyfRHG
N1kFSAHAM6NBnlwm+U3NVZGeWubJrdN8+jqZXtSlrpi+eUxGkbB+PB4tL4IhMb0eJ04SODNxMuhZ
TSXEljFrR42t/PEn0Qo+eH4KD8wGG5S0yBFXsBCMOdAyBSDvyPLFaLQxFWMzNiRfz81US1a9Qudx
45mQGV/tEOgks/Eiu0P3kXZKeRUD3fm/aRDYwQ9kkys82tePhJuuNBRylq0ai3JOHAh+u/my+GOH
Yrn1149vfyrZSARIxr8RG06mo/S3eZwt4NBC3AZ3f3gB/YgDPjIHkxsvfEboeM9+i4ZDlI3Nu9/g
F/31K7o899X1EofIAD7zm5bvfsNYFsBuf8vnETRs/tswRn/o7Ld4lmQIiPoMUpDM9Gn43W8g0v2W
U3COmpog0Z9+g3+8ZwHsVL+dh59OW9+G3+gT2NbW0ftXx+9eHlWc9zqfsm8DFtB+O47RS/e3n9Mx
jslrdAsFwUveHnHTfntxTocrqMMqnzZK73s+i9HNU6CvMZTvEF8+ccpjPnYdsddNYGd0kxNspUL5
7ZRg3OWEr6ILqINfoAA0zc168WyoDiUxeV3AmYmgTkVngscDaWLmHXrPh5d45zcMPUI/Gmqd10Rf
szNiJmpBWkOQjPFHoARVMW+IEBpVt4z1Alqt57t2ZaqV/NrXV2xQSNmwrHSvlV5CTXjQJxOwDE0G
SrdMPyPaBw24sv9yfUWjBI4yzoSOfFFCWaOEAjre1xKsHw0hsAtG1OEVBL+3bMxnskVDV2nyrIWG
Sq8FkKJTvMG1blwxVwmsVnd5keNtqajvjGmyuKBgXsfKBNILzShEwr7uFY2XY8VDRhc0EWGtXV+3
AmeidiLWT4IqdaRowYx6pzDkXkBDHgrSRRnxMr2sA/ntVpWucFciWROn/4gHOSpMjP03d2I+JxiC
3lbl7KaX5VklbBIyI46IACjtGhLQGDlq81I2VFYPo1rCqLzkX6C7lmgRg8iYMpNKruwK1kIoxElM
0RFoD9RNWKA8OU4H5XpxcBSYZuUc3sJgLVu32Lsl3jqbYZ+S3jHzgLH5RR/p7EtZHgLnFF4MvzSX
fAMHnQlqOV6+F9f+ln1ZMVYABah++DGF9oqiB4gDRiEa43Xtzqv3DXgP08JaqWu0l0pUUuKY2han
30dQu34/oJsM7zTK4gPCWNR36w/a1qRiqhYmQk5Kf2Ee1B7QmvPSpKgABbsbnXEtl9vMdrFgqXgw
TUMbqY2qkx4IBBoyHOczDpWYMGhS1M0Mha7MSCFJyCgxvn6D4oKs2gYcM0D5EajMZii/o4IaFhIy
ziydS9SUoghWNNLaxEBw861lM3tB5nStfp8ot99vqTv3JQ5/ecexjC7IdNA7PEBU2A3aI4/mNiua
Zlek6v3x5OS9d+sUuyS+dovDaMMxKItVM4liZkDzWGbGTBY4z/5fjuh+gICrd5Q1TUjKe9uUDYF8
4dy4vrz3H63yINez6BTmsnM6juAgWy6Xbqh0yQ28p+pr79FKWiu1fSSVUVE7t1zCsoxmaI97lbWS
bhJbU0mDrjJ0pA9LpkLGwnGDywWduMmsbqtye5CqzEdg1QfQvSs8Cd06S3l5u2gxERiTNtwhdUUV
VpFQHCw9snIxyw2W52I2Q7/4fjpPzhJlSafWoM1fSvR2AtN2lRmpHJ47dQz3KityV25w5r5k6EN9
r9civSQaHpnpQXu5InuC03K2ip1PCOMOld+BqiYstobtH0mGYsT3W/Q+7mBeHXcEH6VSPt/jUZF/
sHCxtDb1IbC5MXAXF5oSuGCRS7M1op3mqc7sUuokO3PlPNV2sggtCxSQ3kQzQNFmUvSjloQ+XYmQ
RTjkqTYcrWRftzweSxAzIGN3m8pRaDiCNeNixxSISDcRD8hjpMhbO0TY6jqnqbBLbPitjOsS3YM0
vcQgvgq9gIAwt7aXPZtCCCoAB5Poy/+AdxQwH5h7gZDLqBnA/GIQ0JHC/OgqSvL3KLdkqAHh1eNz
376/IbFbXteqJlWDSsvM4GXHap97ycf3Ii5QlXhBqnuOp+6N8PA/hI0WqA8R5efdcpE919HomTZs
syYrmDtz5R4lCdbRHvqzNE9l6In54Il0HB/ca7Uti8b7Rb7AE/AeQ6qzFFQUd6wE0+gyOVPTw7oj
+Hf5h65BSpON4ewdFOyAS3uV8tjHVhMdwslisMCrU3ITuznOue2WxEPnD1SaoL+Sv6kF99otrvKA
YvWEpyZcu5NhJJ1xzNdCcObI+HaO8QzxUpAvmbdVB7YrJQUeCtyEkP5aqIh3B6EgHxSljmqZALhg
jYnyHczX1xmvi00zqnRIatGBJeGw8Y5teAhsggxuyBB2NA3gdwjn0PEV+lixTU4Cxx0Miu6YG2gd
j3IyQ3uGVjQgPyBtfL7fdvhW3cHCnCdOF9kNK6EivLuFl1CrOkQMhujEACcbhRo1HaX1wMT8EfK0
lEBoGT1Hp/JNSVCYvOuDTHJMMslLMjKK5x8RmGiFsbQJC4kDt9pfAFI4s15KhJodaEYByQ4bqSVP
/G52SVMhD7/YLQVfMPaTqPsCY3QmJiPKYi1j1x3GD5bklZgRNKtkRe4Y6eAOBCuKHAoQ9UW8UMl4
fHRe3DqubJEiGJ27zgVi39+wVEjlA8Ctg2KFRboaNXijIqGQWTak55XEaLqqi+Ta0LGgWPpRDjvr
oE+AqMU+siOErEhW2fTZxY2HU941lCWOlDwk9amVoDWW4zysCRVexe4OIqiRXugat7sh7ErDDAce
M8BOcm2Fj1E1qd5pMArRxTIQheYYL9LZjRgHFe0T8TwvlkN6KSuTxYKxomYbEXatrJluOX6mChZu
2FktZCGGlgV0sE1apO2Wvb8DG6ElWiIHWpW0S7+Nc0QExyY8H49fKO9tXm7KmdtAOajeH3jdAVsO
4agadgs1kntMYbq5OH7HqjWMsNLVerxe6CgspZb1A6CaQ4duREFkmzcoeluK3u6Fy4JrXMeY1JLF
K5llKXaLpI5o2u7K5gU3haVNUmiWOagX5qvBOVJD1xESEJKwjy+SBMHcfA5eoxJT9AwMsigXmOhy
o1JXCakWNF6fft7o5EvTrS60F9GpqKX81lnc+MNVMlJCWb+FcjvCg3Bz6qInxcDCYQsNaWhzXhAV
CiAqbKFqZfMOvXbPbgBGlIGvRFFYlcYE0SGkabwC2sudhfuebZtwVI2ZMRmI6UWqbSwxhC4kY8ko
yY2FsGzJkKUpZsFiLhzqFR2XaUWvZjskF9N17C6r8rpsFxaZfZCU8BpMRgRSw6WoQDhyynW08PYU
WK4vaC910YGxv5AgoQxuSvhlQHZ8Tmh41oJFXQahnsaDxZy+oYbn3XR8Q28h4zFsAL4JOjVYOhjd
m0x9Qedjfz1wEls+c9hlpVufiR9hibc5p5TyZ+DDLzSjs1cuF7901gQuRX6v9pASAsEKFkKsA6Hw
iHVYrqoVC5FLJ82Tg+jAtpfC3kinYsheI0bYYBLNQ1bii9UrbPIg2iiLw/ENK/OV5ehZchmbbbJw
qWlRFp3ZkIUSwAXaoOAb59IGKaQv4XwIdcamCEzN7p+yVX/9oxBUvxTWMUG1kV0avuniTLi5eg0T
/9uOGMlV0V2dJ013q14b6G1G/OBAsmJvA/9T7l4uCGWAbAgn04frYryJ5NMfjaOzhqjdeXFp1Cl2
l214tBwRVhgL73Ye9uxalRGzDtDtbLzVAlZtqwYExEpsoCOVCzPocCv0xcqn+acpbuKKRXR0j5hV
dDhUOV6UlixiFBPpSIdh05yhSEcn65MPH48c9tIxM7+sP5LQKSIPZOTCMjuh7rksxc5QfyfeqXeQ
xptm4T2DmivlKkQWW9QUNJbOv1M8dLeYOgbjimd3l85OyOB9HHvnEV7dbCiqbSCG2aLM7bfflqQx
kpt+t/BVlrKqpbFVshehhFOwq45uE3Jkf7lS+kpsO5fN4Si+9oDHpjRkHEWoIOfMk7NzoJur6MYc
oLXcPo4mp0Nyb+qUparSBqg6qMUwAy+WXlBsxgPfX78bxkqYrjDXUCORXlgwghiAPMv75D18YE9X
KQlryynCvV/h/FtOhkpXdOrtdvbb7V4pIepnKyut37kVWp5rf7RiOFSoXZl8VGHroOaosZabT3gv
GG6+TC284asVA8vXwauOMjWtMBRa5F1dXk9pnFrqmlIOhLLGC5cFlNe0D3M7+3CF8rPyOpjKKUyJ
wpHSNiURYQdWcMmS0Uhce1bTlRkzFs1RBL2w43UvjGwcMXAhmX1o2xPccm3DkyGI06JE6a2HmtFc
Rw4F/Gif+vRpAR9dTlPEo9ygOrVydGb1Aku2FoP7nd/xiX2DLilup/rEzxalEjk6HRb0CN/FWecd
9Iuo82A3m0d0w7p19LeTD89fnPT/ih4jc5Rtg4jcd4PB6Azkj0MykAWxKMs9UrtjqJsM36ODpFwi
BXN8AXR3Iogz8wYkCsMnJit0CY8sozMmSu+330B0xiCCqGXN+CIra02iWRBQrV3EikSXpvInrPgY
sT+s8qfpfIL3Jfg9yLF0tEYT/Lpg51P23Q7IlL4HL0FamwRWVjHSOYBRV93Vn+ht65+LeH5zLE5s
gX++B6L3fsNrwQQ2OXeTLNL51Qn/1O4R8OpHSoSeFPZbybvd86k1eqKxL8G598w7b6HcIXhNXscL
oC2olFKeboFtBxxKp8NWNsYoPe2G96hNBS9NX5HkjnlQ9Sji13Gck2PYD8pn7MAbIUO1c6Y0TUFo
BgljPX+FU0oOKqE2m1MXRr0n1lhCyXhcarVa+j7JGdfncP40ZUlWyISgc+h+GMj0WFPD4wcfwifU
lvNQd7AVDYfw/MRbythiD8+TXGjQeN/AMFMlyTinorAOU24rT1+jcvUFadPlhPQLnpDcUtx0YQiT
BaVyzVwr/OtW8hW+ydJJHKT4mAIjJRL885+9tCVGPhm2Acjc8JOdHeQD8XyC5mXsGojHADMdWCrI
I2dw0oCSTCuV/0qoDd55HEenm8+KKUSmh+scnUqNUHaRinLY9J7o25FTmA82QbfpHZpcINOzOd3L
zDNDazh/OrC5LJdM0wZSJ7OgsXlJscoscvWIiMv9y1oDEFGKdOZENKchQH9HGFNYhHQPk+X6daho
/8mWdZBEx1ZcaLicsxa5qT7zikuYPyDBwBdruYdPnAboST088PawFfrFU4bLgVdfIbvsJr0WHC+C
PMTZUG9wNUCRit3iK4wTSO9oVL/7Tk2Np5fMMnT5EiUsMZQFAyLjUMgD8KF7bcVVcMvEKWsgsG3M
v5LhWH4RUp/NbFC8CDBfQvMMf55KHfD7u+9Chz2TgS0xpkBaikMFZKHIURVPVEgJkLIghZUcG04e
DzCCOquzdsySgdUnXomxcp1lp8QOI6uRWy15jGb8AoaMvHXFnVlcJiVT5l3NI0hD/QudVcnUT3se
ba3zwh6kGg3cfgSyWXCNia5De1WeYh9opJ96+6FFz3j5mKCL+ROPDEE8sQvAO1qL6HiOeLx4iEMg
3zYQKn36ztt1iJ20JurN0m5HyHf/QlMs29gDX+RImzEkytmze99KRyMQQd5Hc9wtkZtOF2Pip19d
t4ZJRgK/O0S4ROqG4z4Oh+mZw7iI6xFt2XRCVZleWb2+glamVy2GvThJcW/WvaMgpvzlxxjPo9JE
pzF7em7M7ldfgiFuSAfjgGsQu4pvvvuO1iGwkX3VRDUpt3qJPlHL9pz7jf9zKAFrUNeoi/m44zmG
EQJ53TFNFPFI2I+s+4an9pOOs23YUjW7FiM5qJ29Z+Sbe+0QWNEyDP4EJ0yynN5i+4s4mvZ5zfEt
Lqknbb0wwfCJdIliqIGSI6UvIW5HV9bZkB2DsgUMgQ/CpE+yJPRTezw4YcbILZyiWtAv1AkXTACQ
KYnWlP7FuL/ddq9U2k0czW3TBjKo48awOhO9tlrfPgs/Zd9+CoJPw9t7y/ATeTe5RlmTQgMaquhJ
C7HO0C5IVd4gNaB6vxeW7MVzVGKiA5m0IScdcq7uoTnQYjxdo1nNlJimM4ZVasRAmhrWqBMVPr2r
QnRg6u+1GxZ4jIonQwGpC5cFZA5DCDuiJyR2nzgmMgLZhrA1RGIt7wO1KaNzLpusCr0T8XGqbsOb
Tc964cYX39ZVGfmBYGL6SMjmNb4slheQcsLAVxYc/XoVaVXIANKUejueOGSsu1AvKMsK1sF43URm
dti0LjXLDV+r4VdaDLURaHNjtDVuaTV6tUVhwXsOYwZC4zs0rWxfiPuDrQbMU7wYZSQXQS+6JZO8
luevx8dlorEc4mRIG/pOPWIchBylAxuiyXaKgH1DXUGqCbsI7ZtIdhFtKOCBhgMh0CiBBDTErb8h
Htrh0q6q6/PSIKUS/yyEf8BJIps3S0HwJ8/WFo/OLHBaFB4silWMUC+6orUUxlCanlH15vaRzCMH
QHWLeXyss9INJMO9o9IYsynrTbSmsQDmHSBsFbYdO+MaY2hETr0yeEhDfWOkIzhIIAqLtlMyAcdK
WVmvk+IXNi7t9tgvcQqsxV9jFcykOU297VvdnG0zsdtUEq0TfrvdW26r2K0I+nGr6t8GgsXYnSsJ
duQHKu4rc2jID+1BQn+V0ZIgnI94MstvGmQ4lAzNuhmcR9Oz+JkM9tdeBX4JOcFaICa45efmNlUB
pCDITUJLoOO9msxS+IlaUjT8i/CGZCLCztceuU1LpuE8ZVAV8QPmyUDeB8yYNcm03R7YM0tQAHQH
T/ye1JUcttcyndA0CQwbY9w40TbkUYEYEc2izID/c3MzIIkkMCraeKwkH1zJ/4It1rSPV7WQDdVE
d+G+SEpsZuQwbbR8U8FBKFqWlCy+mNzLA9NLMisojQe+NW7Pis/CobFnWdrSoeWgTp6y15zVeePW
h+4fTJtwvgbavN32/tc2GnPH4+42nnq3e2JpLCFd8ZUoP7e3YVmsYb5QA9688AAA6VPT6BW3FV7J
HDq7i/TLWutmrjvF+yPGp1Jzz+YvNkIVIlKVWdumZMRNb2jsOzUU5M9v3eCMZXZN4dR8zt6pqV+X
v1Xgi2KjEYPo1seVVS07ESFJ+GMjIH1E9KhTMQA0qIuk1O5o0UEGB9gAK3sDiuA8EU9/75xIhLAF
VSQ0ZXwdFqDZ+bNnsPMmdfGKVsmBLOrRv39QlI81wYSQ99sim0t0q8phlwgSN5GVFmIkoce8wlZD
my00zWJ7u2ehH26092j2jvdvcbEWQhajqp7gGc0Wc8g0uqV9cE3LTcBLnKbPCSPwtb4an6fobmAB
amnLNZLHzWGi2mp1a62jgbZeYEpFyz34EQj149kjVIGYbkqBmBzLPCqg2wloxXjfents04MPJnBX
z+4krQrc1RAnLkJBfrqdM0wYs3HEHJXlKoGOytStcR/WLQI5DO25hyEzWeo8Lz4pxShWRIi8C9hf
+QXdxgLT6Vj8h6+N3SsyNXIddN2/zZcgaN8sQ7oCu+FRyleMdmWJmqFajdLv9N1hZn+WNw2+ZGLJ
zfpMz/zRrcpC4DISohG4acWShYORXa2UMwonT7d6/z+K/3yRTuI8+sPgn9fgP9+79+D+wyL+8/7D
3f/gP/9P4T//RPRAobvP5hxK/hd0isjkC7kOTEfJWetmMhZBdTzmAwohatFphJFdte2OIJtK2Zzf
uyRQnsZWlF3wOWa+mE7ZwxKfLnRicZ1HiNAFHMmVKicTQ2iCE4QNB+Se9Ey+ouSR/W4I4EpkXwTy
VQ830WRchOj96d2bIwaprUbNNd/Jf527qbF6v4ZMOzJAFlJmcTBULW/efXyL6Ly+5PE33qwRuKly
mOGMCXOtG7n1l6O3/eOP33N/fIdc/K0XJx9eW19bhc96MI5+eP7x9YkFcMkHHQTtSrNBNCclyRni
lpKZ9mk0YiXBIAKSoI+n8XyMPlds2R1POdqZn8H+iFo0+j1LgFIp23lK3wtnEX86IiOQefSvfyWc
RSF79qOraD7kurNkgD+SyRABofxc/hpkI3pYDJOUWh1P5xVVjebQrHN01oU0i2mCFkhsjB4PQGbj
yvEQHo0VSBmhpdKYxJPJTd2ISNc+u+0FI9YpW49bPdFN7CHm2Ks3L7/vv/jx+QeaPZAd0llf4aIB
OaSzxTiaW2/wezw9Axo4V48gySQR9QJ1xlneh1bH3N70up+ORlVzxVlxRJyK+EXIzTr6+egtE5Wi
Ijh/xpe8teybAeyfjdPT2Pq693iPYnPDMNtv9/bNUOu3u/i21DghTJPq3kOHHPWHB/u77FpwZt7d
f/zIX24dvf25//b5myNrVRgUhYyWUkuHEsdgIK+P/tY/effT0Vtpj5McZxqO8clFfCPpT3CInr9/
9dPR36syQHpcqG4eyPL61fHJimzzaBjN507DPjx/+fzDh/qmIZEXshy/e2tnWWpoh6Pp5c/RPMAo
RFYIsSljUsOB7ytgp/1L2LRx5LxAdpRscZqBxLnAbQrhoxU4vPBevM5C71d0k0X+zQdW5RAEBcKG
ASIfpIrnAWpKURFs+QiKlM1fWjpxHyPvQWN91Sifwiexd6FBq+i/pHwBbhat42gU87OLCieJ8G7F
aQ2PR6PUTGWdiW0K0tN/uC2lqtSnhsdlH0gd0Ei05YZJz9S1CsjD6VUfuBRivwgyh1iy9kf4Kctv
xrFKfZUM83OCNZBGAOPoD5N5Ac7OgW83G0rDMzuKKmCQz8d3KcHadlQRhGLZx+TBt+y+4BTl74ju
t2vvnHZbGh7n62lXzyyGM4F9OmX3hgmMkRR+GY21LW3/rJS2AHUnGGclbylLIUnPsgY0f+hiWT3W
h6IKFRWFQA6iDIUS1ShqQYwwhKzGjDOlDgICIuM8/tL1RfzoqUOWLgESjpJrgfQ33VBWQf4tJFje
QsHdbaxsu7f09UUoNwchp2DdYmjTYIwY03TYLlzeyQKWtAYQng3sERWf5MlAX49hdrbZYK9HBlQi
FRUIiFSOVkdlc/QEGXPcW23Gad95oOIZUsmxGIMr8rlaNLKYt+vTg7hrsW6AnS50wfSSy23rmwqm
iuN3Hz+8OOqf/P390TElzq0A47CY0zFZj1p+5ENRaHR582bPNr6QDljfIdcV6CsiDaCUYa945wtl
VXq8OzfTWoWAhfRFAa1V7wcF1TunEkEFyte2FTklRbmjPwBpP7cgJejZHmhOINKBiA6OupdzUBem
niWBVF0dGheXYKTj4b5CLQ2Xsn1Lf5fb5QunW6e9nL6qQ4ygW7gR1b3RMHvF4YcPjn+WDbyL5RLM
bPV9qNUpn/pCqwAjfxCmHpXKiu2aQmu6WsACpntvId8O0/ayoAHDO9WKIWGR0zJSR1xISyjjK3E1
RDFGrMRBEjENzYRL3/yy0YJtMRFffhrePlyilUR8ueIquTR01FSPqrGAIJlOkHVhWdEUEnzN/3mv
Xlrjd8q+DJi7TzBN8SVKjvSMJg7kbzM3XaV3zDHHIOZiSAj3elUlvEqmUz5MkDrP7cppV38vuSG4
MyoT4Z0WZmkMLD6eg4A9/NLka0rekIBf6wwrKbhUbrnHpU79PkoWEfhLD5CSrLEXdBbeYIxQ8F63
xKvKLY+R26nfN0B4BukT2HNhiHRtxRRm2FDIJDhrtEBtDeNsoFaCLp6Fjz4pobcK0VBJhM1AWu4T
WohZX/DelkoqLBgK9jUc19SxrykHrS3PyABmAY4RIqD8/fmb1xb3mESzGYoc6ahCdCnPCta3Vbtl
ITIeDBYappKEAlsWb1cqsKmRyuDZFesaqn5lJGcLPOkiny1Iaa48htB+iSyeVC5+2/VRX9NH6ZKd
zVh9ozDbrAZQeCBfbc2W8+awW05GRfE46sKMNLaYTBCNPXTKUG97SvjSL7QnnYCAJWR/0D+H+SmU
4Xxy2Gc5O2smawqQjzVFTNAagnCukZbhhOs7hfBBuY8HOpVS+q8lyrJ0xUdlJ5NT+xD9+NBzpFeh
jLMJTrs04tHZIhmSIPunN8Qe7CM2r+d5DJtWchnTQapDTr0MBYrh9G7UYkDtLpxwxgs0/SDJBNYB
7ENTggFX0rd6YSwr+PRSe/rg81bGZNjgM464+Tq5LN2ClspPMycJQ/0nGmVhkJIr063WO94uG1rf
plwMUXtNqZYGHiDL2TLShjinEefLpk7JSV+Rt/J+rNzeS3aVa5atDdydFo9qzALltdLAOy/LlLqu
PSW/ylOyTKg60ClioqqIukFM6oUlV/TAcL0Gc3fkqYzzVOlGqQlKG6fQDrntHDq3NTr76g7B6J1W
x83etJppKtfNN3H+hAJpoSsBEIcsCroCni8cA8G6ptTOi7ZwGSgGsjHTUKuoYDF6ly5Ke5QdAYaw
Sr3b7Q/UkG3VkG1qyDY1ZJsasi32P8fUkG1cWiutgDDujITlUtauydkCWG3LFbJWk/oq/qv2unV7
ZwnIFNtTUW0ZhOFrsZCLY/IW4THa4RGwTB9kzTS8KQUkpUcvslQ1pYKBxVMqq+nE7V3oEcXUujZp
9LqrVUBYzLBigA3TKKBEaGkhLGLaWAyW8EROMwm/4vfWEiynJubbK5ZbK4do4TyLyYWorxrdpzdW
Twud4u9ilFcCwsdv5clVDclTyY2NoV/FAlaJM3Zpq8UanRJ3oA0mcbYlIIRs7GeZnCdkkWxNj9ne
cD9jpQ7ZJvOMqF3QajbklSmlnlkWWA4YzemaLQRRtwRizVFMEdVSoT23hNGUPVkIdxc+L5tmIDK8
bXYJgTrfpUw4JH1xAEXMVdJ831oLmKNl6nqXLh1ISxV3vPWxaERgNiplqia08lEw29GYpAM9VCNf
lOZZX7rAZMcauxLSi8pfuCStHJzKdkptiFoDRRV7NS7GBqjeCj6Kyky2MSkTNgcqc5tdCbg3mYSJ
LPJpaViJIIAaHU7Rhd89fdtVACXRNE8TS6gRVGrZX9/n+/2+IPTY0ySfmtJgopqCRZA+g9JiswJ5
ED1ptsEUV0NZOhECBGEx1tirfmv+w/0hA+Mq0irUGC4LEIKlUexsrRhiHF1Nj7LG+aT8hvWsHe+2
arC7vaXNRNDmlZmO706YP4gG5xYANT0yYAwZi8CXB2089WdQAF7pkE0XXi/CsravXpY7lMSOrmUx
/46wfvSEwAAei0lfhdvapQtqtDvtw0EovepLAo0nYpV3Tp9ZTOhwfKXaw4edVoR2BarTZ6pSvbaC
q3F6QnXqC4Dr0AI2oUIX00k0jc6qPhjJp1w2iJJ9ckIBwQUoBBLguGqq0k1SRYJ4kYxu+lk2XtdV
K6XuqOUoaQg4vubZFxXSQL0r6MVIkc93u+U7s7o7bblHq0Pj8MVJRdETqumF8gQjhi3cTxcYmzKz
xoEcIfr5PMrOyyRRqATR4ybJvzQWjTsAcv+CA6Avydd00L6FX9fDcTQ9WwBd8MhyZQqyRL7wymUL
kHl8xuurkFje68sxzd8gnegCVVJpWFjmIDrhnXpbMCFQHa7hCoIfwCCIcrjRvG5uHV7YhktutohY
KlqsCrDocy5+aZvTo2PMsGa+ZNZs1YwhOnwbX3OcZ+v1YnYGVcTlT6vrQI9dOGXTYVs2OYWHX/yi
FuAknSZsUEtLf674P791l3l93y6jZBydJmMMHarrdN5iX6dT2L0GhPKzurx/LiLM1Be4UVNk8YNm
I2Qlo6Y+OjNUvaYm9oUp9F5eKiNf0T5nTIDq0Kyva4sEmK0hQFWARYDZnQnQMY35v5oAs40JMCvS
nh+Nx59BK9kqWllHDnNCAbyZWQXZL8kkDmYZ787WF4ZmetJpvbdqErO+WWIDU3L2eyk5W0XJIrEa
c9xqcZW/O/4ClLOhDwPqoqH2SI1hbHT4QJpOPLc45gXKzgY/0ks8MRVgfGdlXarMapU6dWZFlOHa
OMQ4v0b/CPiAroFweolFdTZTZ//4mjpRPI5TozTQbtdK2HMGyPiKUg59FaPG1rUt+vpr7y8xtAHN
GtHRqmBT3fTgMJJnHtmrYHxJjJmHSPN5TP6grFvHtK1PU2WXhuJfPL2siPt5fB6Px9427K4gAG4T
lmumcW/FhjqwdekHUE7Y8o45pMY/F2mOod2zVBvOJKh9ncH4xcZ2hot1p4/Mn+iUDvOhzZPKiHWX
mxpF6YrUlPjcK+9P2cH2n7Jt3/uTFzCAK16yXxp0MH8bp2j706ftbR0/Rk0HDCLPHRWN68A340oI
/3zssRpGz2aIyeIdzdpkTulzyzZ8HyeX6I/IPumuXTuyyAZPRpzl3gJvYFyS2DF4xIgXcwHkActN
W9GhI1pCoHaWp4+d0pjLVSa9YMQ3Fx+DR5HQsxJhAOWJIy/9g3q7O9KC0NGUVDUUQUYzH1buOXmt
LlFWXRE2kXAkVPLoNKPTMFGIFbNjMiNsV2jWdxiYfTIzhDMaclMpLAV8aeDDu/4vH969ff137zd+
evHh6PmJejj58PHti4bXTh+0rZB/HNsia42GVNIIY25dbRrVYnTe4pgRhH9r7nMyTanUMuqWngvY
LSicaNZCisAB0gNVjZT6NftRs74PI1OSb3WO/mdThEqdngGJESU44OjFwa2bG2iPa3sDL+zoE6SX
0FcT+NE2exCVi6SYqbthnOICLiYOCsWinn2xICfC71D7OE/HinPCqz75hARmTQfbMAzxNN/+bRvB
kOAPJoT5hV9D2Je3G958oDdpWLbJtZdn6kWoVuysuD7sxehz3RRJUQO1V8dRmd0ldorC7QZqQ88X
RLUjGBrHV1ICqJS2ZJDgqeN+Q7pm8NpFyUTF3yUf4QwxjnfbSNC5xLSdige7hSSO0EUVFVBahq7h
0nZ7of24p1T2pniZtKoa9ipqUMlVH5yqimUjXWxaMKVdUapKiNdM9vBt2TQa4TZi0eiJ2cHzdAFn
6EweWyB4zPPTGBY8SwvjNJ098UjsRD4w9fa8STIlw9kDNp3jjrfuRLe6liraVTFXrNBlTV0k7PMT
ejlD2PjdvfYmlMlXWspSgQKt9qEl9r48js6yg0ChKdxhEySTdkIevPWb9k1CM5VoD82m1rxa71jD
3cT4yMMFCqYsa0dzNmSgOAkeRYOmtiH10JPUZ1bDXYwctEl3p5J/V85Xy5hHlHbDmd4t/2c3xZIQ
W7lD2q2V4Bfrey/0IiNg8VWrsM1arFvrK5kfJ1uJjVr6WtHa8spQFvlogDbuq0jFQsUkjvElnN0T
e1pXIVzrXbR2gKZl64vSEixEmkPgOlp70pp42I9yDRXUR9kdltDB/QZhJBaM+H9B1LvCCSRPvVky
uPAWM2Koo2SaZOdepNa5N4GDFPnkWPUZVK5gPkAECIrqaeAl1gVZ7PP1LNZLK99cmZ/NYergzeM2
KRsd7sty6+59Cy7CM+w2IhRchMVDP3/C90N5i7obUYssr8zNAzyyg8BMmUCQVwNpneBlK8n6JLxX
Gu8HCiMdUs5QCWfwFHIUYRoeiQquFOTWW95I80z9OWTfBntakM/vFShHDXExUElJCLhryToAKHTE
Z6pxOqlEFm4AFe1sSHbx3qFMvMaNqdh2tV6vsFZXjX2l46wK7c3jijt/RPAnzJwwC5mkwkY0t3E+
rOCYuMRc6YHrG8FkJ3DmV0VziKdbTfWIcfqgvUQJ4ElB+SBUQoRLrVJn1WhOt/PpNNSGpuP0rI8h
WoPpwZ6O/aj1NvXshiDWm8i7oARUBtaeH31IQO6chDlAqVexuvXSMgVpSOfZgS/suXpDsrUDwuNF
lJZoP93mtNPbjGk6hg660C92nmHXdXZpk9tFdGeU+z6FcWLkGcOFv0e2Go9gwvKO9+qlctiXIoEG
lHmX8qwyhbSoDM18kyHp/PoEVcKzIE/eNl49beOpaDu/hF8t7wjv27RHltSmoqVkIMRKSLlaQdQ6
iFbf33+xY9Sc9CIFy/LRuW1CXopGWbBULJ8EFKQYN3PKJq59xLhFF0tgdzNnusy5axiXDRKrC6X5
oOE/MAhmGszxKhpfBFNIEN8cOD4xU5BqMQA7ZXUClRrj+KlYxhcEOIQwbHiXuO6nZTWRVt1dSHiL
CzeeZTHmt7F/nmIe1P/Zr6Dh1fGHMS9SmWTs1GrOZWw4cWUqguPie1NpBe4JlK/SKrSy9Eld6e6Y
XtCBkKhKBifJhslZkleNoeX3p5SguEtehGFlUprsS5pslEN3MDDo+KKcttr6p1BCAa3MJQsyEKdR
Wj1ZSCtMKJUxqa1CL824BO5rdPemqi7NUNWMVWGcLsOqvpfqraDx2vHg9YQ3cWqtVpOJQxarPCY1
UWqdAPFjPBUhq8X7IsaHlUsGzTumKnTaEHjS+UHb3MHQCxBv7imPlpVLuuj2qRS47qSpSBZdMqnb
cue2RXHTHC4wd/jcpdNWhBp348vbkm6lxDffKjZVKQaiYV+r4gMDBu1a6p9GeOHJl04orThyh3tJ
tuLCz96MZJYqtbSkBFe7GJKs/ZHn3cWA1Gc+amGnyux4Wla5YqZqXesGUddrI8Wb3dPZh2UEw7vs
qHYUomnP1lBWhY2vlKccQLcyUjS6lMsleiYh3cpXYj8iTk4ypbOhpPVO4xFGCEBLK5KZC9c5hWC6
BsJQLrqcK65Nr7Zsir/UisRLUiLeK4B5403MAcedVKoF4oRY9pvnxz+5qgVItvWH4H/hcSFJ/6fw
v/b293f3y/hf+//B//qfwv96D894fTxHdwU2LL1psO07GgyIo2fG2/U7QjWCI9jOX+Px+IZ+/l7Q
rRqoLTmXZ1tbH59X+L4ROM6PR89fHn1gQKDnA2Q5aEgKVD5OONLBDmJh4/nzb03sZ/P9PB0uBgxR
7ZRnkrwYJ3B+ab4awr/JKImLXibEgdzMBs0GS2A/T41a6sK+fJEzo0wWwvx6z9+/CpUxR3xdwi4x
0N8N79tvJQBwR5/LanzslN2nc2dk20uJEDKrMZlir1czGD4RGbo6k/4Gk5NdBJYBTfCCF6Z2EHIw
dahMzs+VT4o94/KpqybthFpAnhJdaU5PWx8qSqLGzsRkS0eE3fFRocijxdYe2cF5Q2IoH/AfM47y
t0agYEPbg7sa44bGKJKDL/YHAvtyr727blTn8T9g5GKGAKeua7jXFuVA972+BHV09ph5C1eHCpH4
BoXZF0q5Jb6IsifL1BRtUyYD9stx6M7fESayo7L5Tq3dW59tTYdi14MGqg0BHTWvDWSpGHUNbcwW
tDE7iynaoLznRwt6QTtt4MY+EWfyl9o+ncyPerqDuKD6Ca35/GbDfvoFSFaJP6zqGs2BkQzHN2/x
dcgG2xnbxqok6k24VBo5HjpoiW2swh45Wvi5ZZ1Mhww+8IDVEN2M8yYxafC0tdT6emODrqrTshAN
ep1fbdE56Cqa5mRc55kDUP2hiJyOJJLogCLbXedBwHZMDDJdIjJSLwuyLHuVcftIbd5lSqDXuiVh
4a4bqyqrXArLaMTrSBRYt7qwpRoeEuGH6KSP1S+3veBYmgi86rUaIM2wVDhUOibyBBAZXzqPifVV
7FRR7Md4FP+SuFv3223rggFZhelEJUmOymtv5xZ+dbdhkW33ljtoq2d42S6iDCfTwRh26r8sgOQO
div52rff3urNUfGH5nHOGDrS6ooEbGaP3bGcZSZ4glbk/wbYokSH0E5TzgFqQmt3WNY/nNEHLgWb
Xu92RZdBCdZ6ps0LXXAP3bRSyB6cwd9w3n7D2Qo7OztB6zsK2wMlVmq+cEObTKqPTJXnNdIrNOiU
MZFgPlm1Uu1CY/H49Ucy/s6h5C5rFCWX67RTWNAFl1HUuORpTghoFHtIoWjhO5rthp7ZjB/boY2R
pYnc++6A6KJ4xwPEQSo0TAIHKCq44JWOsbCqD45oFDokwCzbfFVpYPC9DZ0lBqbKs0J0VDpRwoko
Ui68VOOqcyUm1yfdQLuSy0J+emHy8+MXM4qKBoyW7QXIEaJZIiKhvC/uZwSXKClbkxv8pcD739zg
Mn7O+XhPSC/WC4qOHGhLjbkdB7tagGFxULRFUE/L3VedFgWU+AD+VbKJa7lsaQhA6OKdgqGI2Y2Y
PR8FpJjMiLczNXom6NOAmGtp8CzuDkKMklcgGUdOI1gpeMCaWDPmq5+SzPpCUCXaqY4NmvlxaTRx
C7IzkYyOKs4KvWVaslAR3Ox6F7pWbJ9JIg0gURUmD8FsgoV6r+3Oq+Vc3V72oaqJ+SXjR+gR1rGE
7b8bHrkMmflyplku2yVtx8wWxbuJ+MxKM4ydg9PrVQI8G198pJhOpPB6/+qt2OUYg4IZ7QRSrjE3
1x6iCUmL1LSSnpTediFJz6ISeikoHjQoxBNqaIdLkIR4WIFkumq7TWLrfqBt3UuNUTnFhdrJjVMo
xvDYGOebZShvL1MsZqWExGWADGSXxkgSIUhEIjwV5sVazI5eMluccudb7sSJ5fcsmR64jU4sd7cv
GRvE0wyT+4wBl0Amx8gxIABm4YoReYFeUcCvqAPIUQp9377Fzmi4kpb3DtEj3EQZjNslokvVo2f4
WgNTuOcfRFM2bYe6n+CSePW2CYOW81mQmoCxRjKCS4ePMBHM96E1FjEiOSN7X5zaixgf5W4CVf0q
zgYJQQVUUL637dzix6WyucewtQYkrGr10xVjg3Hc+5gcPRQG0Uz4AkG7G+bwfDgULBaKAielbLO+
xSipWt5bAt1gcym0Q7khf4eWkq91XR1SKeAVUPMwJwtrLj4aozL7xuNUcmSCrUlqBE7DMDBh4QKd
MM8aCiQGY2YmGMe0sKVsxBHLy2WwmFO0VF4yZlj/mCg5dZTOwRTP48KY49jVcAWN1OMSHtF80Vvh
ivgud9S9RCFRX+1QVwjxjUeVeoEfiyfZ9axlC+n6dXDVwsXd8PCH2rcxDr1caDecygjdUU6VIger
ANcKEehAZhsPbbo/jN9KRGVdIKJYgQsqMWApuBS0FLrlyPt4KLZp1ummqh1E6d218EMjqgDOL7dQ
GWsPeku63aXJYNm3JPmO6EHlSgq5CocHu6VwepAzgmWqFX5+83nED3G3LXgYAJcACjXECAmQIG/h
7xIpdqBWcQ2JPjFuO6MUDXpJL4F2V4UDojl4VN6ycfj4YZIN0NWrz0dIWK04uyUrozst1ZplSnTG
ZFcaQh6Ul9IYj30JVWpC9yAqQNqHCd0cT+ucEZzKF7qrG4LMg+NgQY+JeaimddyWeMGtUOE2LjsO
q7j9bHsZbtC4AFqnFjb9XLm0zzGYr7u4FV3/m8i6RELI24HQT9JfNIM/t4nHsJ5S4Xdo5BcmwUl2
JhZBTig14zhK2ynxDEiq5qGsdrjjMK8c6mpLmDoaNXTqDv6q9QJdWbqH1Or9X8lQ06CgjtBRqrv/
HTX/1W4+7lGwavhfkBVoVuP+V/MWLSL9gMYpenvWix93IDlNUa/wuSN6VGYMEvKWAk0j1w/Iso/j
zIUc/ewvH1+9tPxET8tK32QlXJ1W/Sqs1tzR8a/Cx8/UQYHaqrpFG6johSX64cFuu6HadiB/eYpO
Y7SThoyEhM8Gts1ds1M3PApBFE8XEzIXwGixVpsyva+TKnHBeO23KF0Y+UQfoeeWgEJ8RcDbl5tt
x5R1hbWMFAAUNWcOR4dEeLQGpLgxE82bHtygKtRqrc0EHZvB3MG3RtK4qSj5AYeFg1ZgEyhxj+c9
oNh60WkW3HhN6ys1eZfTNB9YqkGvCYU4tuXeIc9bQQnoTCiGt7DXFn7lsMb4HYSGR1YM2S+kb9PX
4N6OZ12ESxAJ+Olc3uTn6VDdx3777cWVTFC2Sq1GpbgXsFnFBWxWh/NSUrVV3dzrG9nn71+RgWHd
naxzGYuXAc9nSfMnusWDpkvtiIKx+hIez/jN53Jv9/H5snxDq4zx1aBl1be1/g7UuXO561fd3LpX
3jDcDufVN37Qf3UrWtAekp1bcRr9vxydUPwuznPHK1anVtXJwgUfH7D7yZCtL+BHwevmg3jSoCk3
rXXjPrOtvSC2G4gUgFoCMtoWtYYmBM3GlTHj+vgPl/7aURn5Oxx0Hjga7tvcj3Dp199s77XblnPM
dISAuIEaLrbPlotpatcrSFGC/v7a2/NQBwptaXj7eJAexGS42vDukbdqEgGpe4Jng0fs++bB4XVT
vDYdCZCkmmGsbbfoD2o7AfA48/CcpsMbBhzG5p7wnTXH9JQeIOSXMzqOtekBWTNbij4ssCt4IwzK
ZqA2BMgSSimmx9evGMEa65JU4YoZfP/umAnbuKXhJBxgeTXThxsezF8DJnG3vHv7mhb9FXYNj8v5
7OF0xGOWMl1zBfEVg9bCTghntm4HWtRzVCIGf7hclMmyVa31OCYGOY9HCwymzNTt3crcgRD448nJ
e+/W6dhSS4aiAC9zmAZe5g7OZdBWoFx3KZ2LDFjB/wcbGuCM/FsqkIWGIFyuYv36AqZoOzNYyY33
d7IbmPWJ4pCGKbs7xkBb6CwNs95r35Gh/td//vs8+0+c0WQeY4i0rJVf5/9e+892e+/Bg4L9J6zC
h/+x//x3/DcaR9nFwcF+a7e1v0UPzSwdwJt262GrvZUlGN+9eRWf4ts4PzjYhZTtLf2iOSDjSHz/
CN6fUQC5+fTgYG+/1YYXilvAi9b+Xuv+1vsb9KQ6OHgAn/e35K7l4OBea/dha29rML+Z5enZPJqd
38BLTjRklns9GXOzdv+z1L/o+ueQI9kfZgC+ev0/2N8t23/ff9D+z/r/n7L/JrWQEAUjDLkpJGYd
XSTG49HWEcGRyNu57MuZXHUo+dfXBp1Gw6Bj0+pYtWgEs2xtveKrt3nMmqhBilwIbzHpGj9iHdSr
l9qVmdDyM8+Er4NTuI5SJ1BJKiLoJGxtHUWDcxVpJ4GWQsvRK6RDBynU1KG7iHxn1H50ouYQ1SkG
Hcy8gAwnyZUb/uQI1BL+7mjTg+xS/UzSGmt46gcIXePktAUnGhDq5Cu8o+eyvTxlMVxUZTga055/
Mo9jVPoenVQa1nvBdyr61BmM/oLDy6n+7WQDkPvyLPS3Tj48/4nCxmIRKgvaE+Xz6CJv4alRxaMt
pTiPadqGp610fraz72+9PTr54fWrv/X/8vrd989f2+kxyh3UPhon19SSfDFcwL/pbLe9g6aDaNII
G1Z8kTUx5m80buXZpSnwBSJPf3hFIXc/p0y6ryUMdir2rx+PT355fvLix/5f/vfrQrey1j+Au9BV
FJVK29o/4cCGDXn//OTDOycH1j6LEMOK20C136IhMlALnKO55pvljr8lY61jMkvs4HzOR1/Utujf
JnIy+TjITwJxzZNBMqNAzB33keMyS1jmjv0gsX2pU/Gwj2MypsjB8mZH3jRMmkkKhO8mUq+sVMgS
3ETyRmpEoB6nQn5h1Sce1k4i/U6n21oyFRbHTkcFskeLXu5YY4bRKudqxPireQXfp+kVQWjKJHAK
+2UpSPhiBpPtJNdvGmYW+0OC/9bPO5wU39qpsJMVyej10o0w7vQzv6ztJHxyephO+7Ba+1GiMlov
ioHF4R22Kk9V6y93nFerOghp1/YO0qiuLbe+9v4Kq41ua7xZNLiIzsjzb56LR2jAbhbeDbB1BL3w
nMXJFmWzOYwX4mmNkjHia4iDIJ6MKeo47x/Won///MVPz/9ix++ejq6xjW+Zm9A6m8zwzfs5cG/v
ZyieYsYPp/T2ZZJN4xu665lcU843EeU6P0U4e//H79958MYLEDAQVQqhWhBRTgU8n83QFPxnKmIm
VaGLCnILenk+XlBJC/iLadjZ6X0cDUCC5zcz6433Ho6CyWJCS8Vwqv7x0YefX7044hDwU9O989O0
OeE2D6kz3OfoX+m0OcM+0zO2sglbAFanWtfE8GFUBDWtzuLJn0lTTTztY9qaV7pVccIX+bVWlr6P
54hQQhev8XUuCpsM9YMpYydkDZYsxml6sZgpuyNSTTTn8QgknHPa8k+BvDh+uAJg6PeTaZL3+wEK
RMY91VU9UxwBMTqwFbnsAjEetTJbvXLMDbNMvzlNS3QoXVt5jtq9j88LKZVLglEpuQmkbQKlhGaa
bn6ruViG/Yj2IeNocjpk06tO4bJoXbA20wQU0lDZdFDEtNeA8rZhvsmD+PjlTGXU/IqsjJZfzmyj
6Psfj4tZUYjpk7Eo5sMnHTKbjsD9khuBlY89kuvz8veq/H1qM5Gi8XbXX90Ae1usAv/dl1kokWjS
Zh9npGqKH2pdV9GlwRXSmUSMCXTIhoZDYaEDGCBkjOWaEh2ggJJueO9xwXPaACbBTkk+CXO1Lnhc
P8QgKjWfI0oSjup9ntb7YcPbbxdMB9a3ydwUfaEBxjnVA4wPMsLqRtDxyrQv/Ow1UxW91GaMPvEy
pc011vRF30pMFtrhfGQg1/nQujGN7ZY5eAXxzV99F9L2a+/yHhsPRgO8nmEO61pPKR7HB6rkX5EO
gjbyvwfBEMGvnDqX/la9uQePJ91L9uliUk25yl0mUA7mdKtOLCB/E0zCmPXc2zvbIUZ2KviE6jtH
/ruGqm1PzlVT6PhzynwWwi9VFH5vg7jvdar1yvtKm14J9EOIFvZSuqLk87LNG4ivBwjhhqyRv6v0
rmUjpBTM4CLTKxgYFL52IaczmTBnWN3OLdeCcwS/0N1h3OcGHEg7CzeHys65qoJC39nyRHov3hN4
WHHdMu0R0OD96lqX7mq1DRpmLo3H2rFY2eICnLe0YGe9UyanU1e8ZvEQNwDRhAI5KZcRK36NuzU7
vAG7V70eSQ+0ojWjZJ7leLSA40Ee98WW5IBKtGYOGxcYEihwUefqGBJjcDY2Fi7HmmekQmrwOltp
Mo+CUzGi/aPaaMe7mqfTsw7Oy/yGNFUpxbis6HkLTltBtZ1NMVHVEFTl+QKjQHYyB4Sr2MffaPZU
SeBb65Yj5i6uLHr3xTZQlKHMqiQZS5iu2kqr5WxnIxWRbj0XxoQei2qodlyxl2JKdzOlhYNOsIgh
IVYAlbYw1JwmbFFN4xbu77lf2E/eab2z1JR8Xou0pHz3dAG09waSr2Sv6Tjr6S6t3pYhj7UZy+yf
bxVmi+t15srGgSx6MLHQXBkOWazSWJboly6+XYxGu28SpRlDVMVZP8rJPZXxKLr2657X9PYftNve
UwdolBKq9USHw5rKjXw5SzOWKpSqdLmTRjCUOyr6jzou2tKzWF/cVgVBtKvtYLPdVz0KkqZOJwXC
qYiq6J5GOuUTDAUh45B+/cU8QQqFge0kcT7qXJ11qDOdvVa7k6anFSd6/2yufOkxq9vYZYn6VpsI
2UF+tZRS/AhD4hAGxb8tvqvKVRhIzFY1142KtJWtcOiJTXGkQBjXiMFqhQCUgTNaUljpVAnJlP2o
y/bPxVN79bKutoZ2jpMmNCizPnbIVSqQFd4TykY6qDKGCZ9AEc1IWEeM9qR+Sd4sTViRcZjzKO9w
NqNXlr8Fpu/7aJWG90bUG+jZLIWBbYiHB172zECKybzFNE/GXIZy/5prkFQrMo443DYomyByGiPy
WYxLfrfdNpFysUASafC4uouGUpPoOmADZfhmTWYVtENBCpuxxIV/UAbDAvAR3Vx9FHYxiA8ur9Fi
PPaX1bxIHW8MI6o836gDjcUI1DaraKtwCFqziNFQDA4+DTig7FdY/Zc3X0WC2u4Km7msITAYhXly
CauJ7zCNqytNg6a8YTFA+0YnqNXtU2Ah1Lxi+SsPWkTeUR7VsTH07OZpDTBZUVQ8I8GvQgXyt+b7
6CyZ0haNP+PmC9S6okCxq0wZq0AIqS0EgXdG1tJcBWn8iI4Vph0qdvA7U3At2jJiR3QoDYcFN2vB
1jiqvrA7xhcyyj6PxzMM2M0uF+l88gW8LhzpGIXoFUdAYBcvztM0o2tsVi2L6xXn5cv1U8bCpytk
8cP4jgrT7MYcT7DCeucIBKpBi07qKjsDfLa/A9bU7ey2becBcS2fO74a9cc3SUewA1bUh3lyZgrB
pwQP55uWpjMUisXTERsMyy5NkXjp0LRBqe4pyw+LEcpu1JYNX7udez0qUT0Y9BTLr6DaWSRRhMhh
tASpiAAC6DX2Tr9e7bUhB+sN3DAoGTtg7NsOGKR2sFwvbFAWLAG3qDaaUTe9JFzvPIz0vZ0hKgOw
yekF7qrkI4lEHWef78WhPTeeevfW+jDbLmpxgqYasqRgeHkgeKUNVTiHs0WcZbUrSigeW7Yh0Zuk
FoEq4jQfN6VPk2MViWrAMUGYwlxdxLHoWTBqgjNCGoTO3ahZgZGhTBTYOqwD5JVYoohfWL/8TMxP
NOuxZTLHlJsmhVcXE6QibHctKVR2PEELLrux5g5LxVkOYzI0bIXUUSo4PSyWW6gZHeLlW240ah5a
Za9P7cQfpp0Gwwv/mDhiCuiLsl6qrJd2VjXAytIpGOTXGhKhsKX8JbmMJQQU+fJZ5lCo+kR91Ct4
sXPy88vTBldhe/eFLe/jlI210OnBknMxwNzMknJJws3iGNGk+ZOIuoJYZsWFrHRuL3gBfnXAPems
9dxlj0B1O1fE+lqQm4rDZIl7LNAeVTuw9JWOa6Uji05VFIQSjZxVJdhQAOH8umVU4Sa9UAEeuFnb
xg0rgpkV+wOFdts9XrQkj0Il5d3EGiDOyHhSGk0KH01n2dRj4/ZzGUKv/+72s6diubETu6mieXd8
PY0bYUk9adVYg8CmWj9RxFYNOJ9bmIPOEyLS6afavFpvbT1wTn7YKlWmws5T+zZdGmr96sN72Ze+
y370vbv40VsNojuJeLpmBWMSxoqrwLGwcKqULztuPtx0C+EEprysjbjFc4ekDZfM1kCm9xxAAeSG
He8W3d4Y1VwydDuPeuHSXxl7+Tsv8L1Wq0Vcw64MJBbxGoUzQQ28VV80axQrYx5duZyb74LuAosp
wGKGy85TAkWBoi3cr9N/4OpLr2itYgSDQsgF+CTRADjeBV8tYVEsAKdXJfoymaF0lRl3SPRiVhd1
8KmaDjYW0OLWWQuxe+CIBtOGHulwBpklmegJIm+SXBMkqXWZwL7WULeC6soKSmGHvoy0onNoFFn9
ht2ZCSLQxgO0XiTFFwzmV0sHSv1mIfokw2Iwpc8Kgn2A1zPDSuX2bKtOQfFxyiB3MwPZlQyX2y3/
y4VgFdtvPmrPCYW0P88yFmMyjuRG82ArCxZzBI6Er8aNzRjACC3CS8eaQBnLQuEtrKWVX+6U3dyc
2xuCP/hwfExmfJMF2rYTniTZkleV5wWsiYQzu8GRwQJGcUwcBmYPrQgZWEEgnExIAttZDtmYGJVs
5s1GFtxm/OatAd8cKV4iqhQlXCJc8auX/Q9HDFSK4iMS3twPEkIqVXClhFTafd78P0rNYUJ+FWss
8i2MZQ2lH5200Iwc1YPTM0wVVvMolgQxEwYNguHHVehEM8SbeRXNtoDuGo9ZjOSsYTlcAmdUCzwe
k9emaGrqEovuDBIjwkFyquOYWDef4xTx53T0R5M7LHCe24uOd+kER6Lhb6EQFY3HAZZkQTsMIhwe
hFLCBFhs4MO7+AwBp0OlYmKdazmAkvLIpi0BVwQWR0Ej6Q1JavhvFhMeMz2ToaovZ7fA2m50Xn5F
ofXGE9865bkmCLVxkUqtMgGacIwoXBAHxJGdAt/y3sZVl6rZ8GSgsKjd4VQncncsa8+DSqZ0YH1b
34afsu8+BcGn4e29ZfiJEH0tBVq1EGnp/VCEZKzeYFfCF6vnPSeW+RDprLDTEFhR8Z10Z5VqiY6Q
B8VdqVDa5aal1WycjnIT21axLxKHqdkM5yIVEXzR6u0A+qJ8WILyrsDlF6duh1ATgbf99w4wtR1y
WqGnZ18jk2t4CwpvY7MIdJVHb49xOlAUKvfLLV5OMAot+xm9Q/SzdrSerNx0+FKAdg697aBZMby6
iPWuo0qVXjzFP4fSiaf451BtJrh3E763iBa4sRjxAkarq0QIn9U5egDV6+KcO3AP2TqJVE7IGF9C
zmP6Mm7kc+tvzQpYSh9uzSJY7pBcLKgQvrm3w78O7dSJ0RVbn01gg3Pg16spjJLYIge9sH0MDIlw
WqEP291m1bQbWUtMRqiQ7Vv6yxKXUzwOtfGtsU7vX+k5WE1leK1ANUEpHhcjRQPr5pn1MLC1qvkL
TrqC97DHpkt193B6+SJWz9iuiiy9ZpILk2qgLVdO7NrV4S4Fja8c/o5REWubknnKamuUVQtoEu/o
/q5aJ4TZvqJujfW8Yb10ld/dpg/bve62yo/xAUoNUk3I4tULwcUHrgYHZtJVAnRgWwYQrDPIvTGh
Pi9Ox8nAU+0KC3jgn8kw5jGIyxNY9xFHmfgjKUxFzPkcgqm/EXfaT+C+eIQ219yFAU6dI2BpVn4f
j7AOO65dQaGZhrCVbYEhStu0oAJoXOwMbrXJAxpT6Cm+324Ql0H969k0ncd9bbfBTmOLWJkYrTuE
uQQld/JlDkVmj79n11E+d7LFs6mu5Z3YpdLYU4QyucQE6dfQCd4LFPYgZRqoUY8Yz5BBmzNFA3KT
bA3uVr3NC5usaJOAp5wbNzNK+vTA27tvGjq0FLpipIrJDticRVkUH2idL75peOycY97yc9GIm5Rk
uGEPK+xcO0WLixX3xVhO9bWbSJJ4U1ay0qgQnwt35abcqcQAonbI9VuVfK6LQP1P6BxHlIGGZSNG
ATL6ZLEBnd4VK4/OCuBaY3RRtNnAWey51L5+Jxb5XBT1cx9OVCSGIyCoXgBYjAj1DkWvEanJNQ+y
drwzvAJD/QwJ2K9eYjdRzA5sh+6CUzltYk+T4aHePhxKHPm8y1lCrF9Hjk6jh5s12tJRA4HwgeA0
lq2tECnIVvla1Ez8qEjLk9wYU9B8sHUlhy+xjv9CgqScMThuDj0Fk9zi8SEKoUGR84drzuhfcln9
O5dUyVipLDXgTpEMKBDXyiVQmkO0uU7Y2Gg2hqbM/e6nrEGmRs6yYGU2rQpLXUYG2/BvSbNRFU+l
7g7HPjLn+afh7f3GbntJWo70ojCnNcNO9/mYuhAyuhQfqRM+g0V/p7JzKVsGyO8AJTR3e6uqQp1D
5871XJbrKVRTtI2tvoh6RRIGRQBLLzD+F8im3oP2Pnelw7/y9u7+fvvxPpISNffR7u6jx0XptZ7k
WDMrrtb9PLuU4LdqHdAWiEECWJ+o9bVXGW3dyKqzy9bLZJB/IMEqSNLWMelvX72jonCtxFR1PD/w
P+WWtCpOsriJ80+lnKSjKQNr2GdTrrQ7N0yLXiFXkcUm8BX9JEv3jEZqASOKpR4cqHrkTc+KKEex
sNxbbYndMrgQowSXYWLdnaISVrWjpH4tql2h0arerxBhPnduIJBrrl9wqhZqcTw9g+k45wO+P02n
Tf2GYsvkdyzPKaFcpigt1pfL46eoeu5Kl/StZGsoI41wOeQshDZiMrAExUD8y0wElxLahCkxtYN5
MRVb4ZqiiCi4opDc8w/E43zeEXNXnXZ800eTM57Sx4/D0LVfsc1WVhGKVjBL0Uhp/TX6ZTTl0TEI
Hb8+49FYvDHXF+RO+nAjDkZK6Vpdq2YWCB6zepvSbvBmA3I84GWNuz3mK7sCOI9mF7rnB4ZHyLZb
RN+puiEz7i9IVSRxKQ+Yx8rfofboxrtumWUysGeJaZrDmGIHDUZTdSVSKHX1EUtwPryTdAanT+88
GpIVOB+nmOTZXYIrVlvFNo/ONgev2muO4xxVHcIjGehjo33ir7/0//fHow9/xwO7z/6ZdC35Gtj/
8c10EHwjZXa8F/zjq4b3jRJrO95r+YVvSSbreK+mOT8hBErHO0GK+4Ee4C2u3u+hsPd8dKWP2TG8
hF3lq5BAUGb2p0BXrxrS8KQerq/hqYqkxoan6pDKQoFWiYdoh34L4zuM4U96il7RaA7oyR1pVV2m
p7rTUJ42+mNb4g8spf4dL3L+lHlL/D+ocrm1JJAPWVsaL2aNpujizFlUgkUjqwrhYdwlpY27jWzT
lVva273GfRLSoMzVd9wG+kbwooiE6MYhY79ULyBzC6i/4UWTGez8U/hnco2P+UwTGw450tLJh6O3
L1+9/Yvv3CXgV4lCpjXmcph4/+79x9fPP/DGfBnNE9QtsL+KTIbfsUZFvdNoG1oUcN2KnXNXt7PX
q4CJ4cNEUR+0p/RBlRmQ0ggFyZBRBs9d/827n18drVJ6Hf/47heykpOJpWwwQb1lVU1MwuhKBz+W
W5avh76IQf4wSmIEsKOrKOWv/mqI1I5i96uht+SdtWOsZ1w341cvSdjCM3E2gINvRDrWwTmMWjx0
0A1Ic8meiA54meG+Dudl30Pt+a35zZ+kzRjFWM02fNe/l7V4PgYDeK1X7HIFyMEhuui0OSwRtWSN
sLPSB6fO/4ZPkZE44OFay1QopE3qNKqWgm9NudAiIHWgkmoNsaSE8//tshd2270i7DVIgVSwH67c
sgyvQCwJKtWNYFI6wJI5lmmyBOjVDXMYvv2BOHZRYYHYQIF49SIr913XdOHlJWT3hK/Og4FyhtSL
pFAALxh/rUXYoGAPNnD9S6w9gUy/8IRKMX9rZC+WPAyGX3CeT8Yl2+3vUWqORzCosAHm0QVrsXg3
GifTC8HblMhT+G375N17lCzekDZ+29vRb05+9o5RAb9NKwqD2umALCle9mADnLMNJqNT2oQPNEFo
QirD9oMmFWR3M0cEOKwh4CuA38SqJENFHhQoZzPU4zNilbZ+WZvTVi5vcMGgsvsbyPPJELayAPha
g1oWuh5N/4L9lvrPX7PQtbFTZihlt5vSmo7pdoTK6kKd3nfeLhk8y2/vKWnC6bvonOgZJiMsR7J2
hn37fB6PDvwdIoed7n/7ve92/O5/H/a+PfyUfRt0//tp73a3sdduL5+F8OLpTnS43aBp7kK3O9Cw
opI7F20s+bh9ysi5zUMYEq3kLB9o1KFG/NvXHmbcA031YWbVgSYsVW07F+62VzkW2lPoiOoVySpO
S9ZqXSnSKZnKusORV8R1BQtPIrqKCH9QcC5s9rRnYbUMdJXOx0PL39B6aYLXcztkLirA+TYzTvgB
mvue+q2L3NZAo9tV9oumqhbQLgiqgSQ/kL8N1fED+Vshd5mN36BK4eFsB0m4FA3Gf5P+KxmPo537
LeAnaNkIggFIFk9cNOJQCQk1rsb7DYQPW3Ohag2I8jPmKIAcXqXOmx0EzdNxOgCuHS3ydIJe/ArS
KmK0Xn2httG51aJH59h6lyOp3Re62xlHN1gHnzEG6dmUboYDlhTn0UyHhY2m3mKGOnNl4oSBUkmP
aBymN1KTg9CD+KWr15RgEOvUG1uNj0m7T7k7VnZ+k3Fw1kk6XIwd/y+dsCW2ynWtg358ODp+9/rn
ow8WqqfODoRpdVFj07LxLH1UDw2Fyaus3+ireXS+85VwxzVmclJoQwwrlX7npCxcuFvpC19ULn2P
zUn1o/3d1KyeFJysvhWRoVGP8t3RSFES542k0mdrSqGf5KtZF/TZPCJEqdCdPavjLLdjJNEXwmii
izhIjmCdqPzKU/IWaSq3O3GGCyRGkrWuQO5SyJwsMmcmlC8QESrclaMm44s5AuwIRRZNVpRM7wJ8
XaeX+GhatrqtYlnAsKWEbSyBzGrkal/GgjwBC1DeHK8z8mzc9HiuT/+8pPlGWfeHrS2oO8qGi4yJ
RlNrDY0zO4CtLCU7VLrj2EhGOnaWKludL+KZQIQPU06bHFrGbBkkEX5L3DwoI7butTeIyaPAPCui
8hjcndWqm+M4Z3iAAsgUil8CG0r6jcoYPLWAQty3Heybrw/xNhTQoGs92nF31Ml/63ef3iviu31W
jDRntmZwNLJmy5rDiqmj5c/RCBjCBl2ZGorIxHBF4oW1vA+86oEvDONpEo13CHHnRq/zjQnhTlNU
hH76Q8e/rlRFIEguHXdQV1BNo4wYZRLIq95yw4hvlTBO2nvbMY/rlCGcGmU0rBq8Jt+vEE1teKbO
lwBnWq6SSdslmdTADmyObyB0CztThgf+IUj2sogoQBwKL4hh4/nJ9DIaJwwf7jco0ppHU62D26PE
i1/gtCVfuD/88hG8BBmSVoWWcAVYqN48MbIh4gQXqgNCNLeORs0Zm4Y32q6Ss2Fna/kuK1CGoBYf
sKnh9/DwUoQzd+WywawqqWLVmvVp0Kc2B/YrLa/C+jWEW0Dg61j4e/ZQLP1Nl1+B9RpL4krLYuOn
Z6D1/hNM6f+p8Z9IZt/5w+rAKE8P79+vjf9Gv934T+32g//y7v8n/tO/c/6T6TC+bqEu5t8Z/2v3
3t7e/sNS/L/de/+J//Xv+O/pVy/fvTj5+/sj0iMfbj39Cg5N7qHxN2+zqFaQ0I5rBac3KA5LpUv4
A4zGgC9gf4Q/dPxELQPspQf+Ih81H/nqNe4wB/5lEl+hSsdX1/sH/lUyzM8PWDpt0gO6WiYY1LeZ
DaJxfLCLhZD+/NDpxFNWqsNHvGWBTWt84CdQru+xzh2vtDoNzJzlN5jO8zrow3zbbJ6edb5uj3bv
7T5+0mzOomk87ny9+3B3uHcPnqG0uPP1XrS/vz+ER4or8nX8IH4c4+NkkcPXR6ePH0T78AgbM3y8
H7XbQ37a63x9b/R4MMKS0caQvu7vR/B4Gg3x6f7+vVN4Si86X++PTh/fb6PU9e3taXrdzJJ/gQzS
OU3nIG804Q1+whC9t5NofpZMO+0nIxi4zu692fXObuvefY+DsTYXSaPJ8Vj4ReM4Pktj7+Orxof0
NM3TRhZNsyb6FI+eYKQTvCqYDjuX0TzA0QifDNJxOpdnMiPEmlnuuR0mGYY66oxg9J+cRTOq/gmI
n2fTJsMDDcir58ksGqL02tltz6693UeQSPckz9NJZxdeZymKrVwRjnRYbg9NSPgEDlmk0elkwMku
bp7k6Qz6/68m8bTO/SfYnObVHNqD/5j2eue7tzhKOJpxZ/cBNEONnpPIy6CiW7vjMH3U72l0We40
9rlcJST1ThfQu+mt1Y8pCP3Sd6vTIBlOoc45DJabtYW5eaSKzXlS1b4WLimn5UiV4ROr13szpp1S
077e29s73b9fnvBye51J4ubNo2GyyDo4pmqyH+BcQ6Yng8U8gyIJhhWIgQg1mZ4DzeWmKZ3zFATm
mt7uhSZhC+MMRfOb2xJ50LCsHq6vd3d3eTSu4uTsPO/AFmQVPUQLispGwBJ1hxxfWK0HqkBLiOFt
OosGSX7TgTWoOi4BUzB1Mp3BuSGL0VWpgaMLkx45s9Ae7LZ3v/As4IKzR/0JsVNYje0/6UZ1UbF4
MDiPBxfAXnq3nASvOjCJbiqN3SiaJOObziJpTtJpCpQ7iBsv4HyVjqOsoV9VUN0kSqa3mhncU8xg
El03pUn77TYnzfjMppfblIDT9PuW9YmuZYj8T6MKpvSomifx0tccqF25iluDaD7MdJln82T4BP+B
OZnM8HICiWQxmWadeTyLoxzdGtPmKMkbk2SKho17+1BwY3c0D0PmkG3NdXTV97jHVNdtHdO7w/Q/
sqafOe6eVYN3vq83Da/t3RPaMBP1pIZ/mBXzBMmhSVwLLwg7ZMw1iLL4CZs2NnH+sfZW+148MTW3
Lm3++4gbleO6uTUUaa3gcTQD+UL9ePKFhgb5zGicXnXOk+EQTs3YhvNGPtSE+RAKerzhHgVlwSYE
IglRWAe2Ih4cfhzHo5zLv73zGNtMYfcUmHNEJc2ZUXq5Qypf7w727u0NeajPk5mm2GSK7WzSEjFE
AV15aHY/fNxHMoH/tQsDRvTq7BL39kGKL5LM1TmsLZr2GFaqWT3QlFZ64bZ0uB9BX/gbcFHn471o
d7Q7ko9uvr1ob/deWz5dOZ/2h/t7u4+oRqjMHtr0IlxSJSXWTX4ezmt8wbtoNMiz23KXFNskptkC
BpDfaJq5h+NkzbwwmdI0Y9bZPK5i+Z/J4GmGNE0j/yF+es6UdH+vXV7gdtegMU3uHNTQJBu2Dv3b
xBfY3CFI3OlZLWP6XTsVNV71pC0DjJadjx4g33z84PIqNG3odLARiNJmt2Z+dhoF7Qb+X+uBldpr
nZs1jf32SOTbZFVXSAiqzNNhYQN7IBuYDPjDe5fn7nTYuUf5rcuZrRahGFvdnMotDe9Nk9FNUw5M
9LEZT4cVuxibL8b57R05pbVNEN2UNpU6loyVjuMzaM1aYdTMvvdAdincYDfZcncfUztGcxoT5NpE
TuW9Xpd6OI5O4/HqNu2rvRJFocwVJ9yhpWofyCxaeTyupTRrD6oFEVc8pnIQy3wjMb4FiTYST2CU
9EipzP+L7mMDI309RuErvOVCa8tZ8gTVf8eyv87TKANiV0e1EaL7PZnTEhGi5/X3oLi/8ClkE0rF
3RVPX04K4PgFOr1nlpjFPk2vmUXacqY+S+61K3ml6WArnuvjAjanWXVE+HqYzGGrKEqyLSp0LsIY
94b5xdMdUUw83RENCh71RZ8Sz1Fh8fR89/ApnlMP//z14wf37z2BPPjkFTQhkAxT45EyGR748Nc/
JFX+Uz64kKVvM0elCHqTUSDVAz+d+ocv4cVpCmLb0x1OWp2PqvIP0QUlW51Sox4eClzImvQSrBXS
S3TUNenxosc/tEI0rU5+QVYR/qFYR/w5msyekDk9WhPZWZ/uwKjRDxxhNUQ8ef6hjLv+jKNM860H
E+UK//DjFIO1DMVKP7OySbsktZxufSoIs3yfT30vnQ7GyeCC3xzLjVQQwtDAs9NYu43UQSro0m4q
UxXS0VM8kB1usSLw4Hf85w0VtbAmUE5pVHfeLNEWNnSYXKpXcGwrUGVxMHT/54vp2/QKe/5hMfVA
Lque5GL6UTTOYsmkvCh44gv57eFDLuwfPvcwjrCY2WSCxU02Ud4VnKXhFRe0nXlE1A1Mr1420NoD
DWnRevo4Bm5hLIvQ5oNAJQ3uJPCtrGWRxg4MUnGw6ETKs8o/D6uTAQ9Xgyqf6ff5/uGHGHceaiaQ
wr7+RCexw6c58Zyn+Rx/Hh6j8XgMTAB+4/MJ8PCzeK6fPxDqhn58CZ1Oxhk/72AZO6o85GHUbKwY
W01v8C/Vy03d0W0ttvo1wkCgEFVD4lkezzSNO/0Ctk0pxlACFOAfBtOUJvUmzsOnO/C5ULn8gLKY
jL/ICiFGWbU6hIN+/pqAXTxH/our4vmQMXTXLIv4GrXtxLQx1xE9chMLOUmW0Y0CXnRYKmyYDhYT
oCi8Nj4ax/jz+5tXw2A7mcx+gCWxHbYoJdb0alJR09MdqkVqJHWUR+oon/CVaJykLJ8u/2fAv+nu
2vdop0SWazZXGhpis5RNdxStRUO/dqF/gJZPTvFoncKAKc566EUj8tZkvl25OisXzrupXhRvo0ls
FhB0TD+wLYV+fLfIoe+Zfn4NIoZEgtHvykuLmqBXFw7tB3SjKK+wL0vQaj+vommz138+WQMzFEFB
EbaUuoa2x2k0RFMK3h/P0yvmsmTNsQG3t6IqKrjqDnLxZG7K8QJCdgaC41WNrNxw8dkiO4+zsCG5
CsBnFrcnvAXXShfN1Abn3t8hLRzucEcZw74yTyeW9bNY4WMN5LZBtbxDcxPcYHb+Go/HN/ST2lq7
n+BMSWe/T6/tbUQxTBoy/Fa5yg6FdX5ZqlJSXxVVGYnwzlSFBaSzePo9emmDMGTI5QpE/fSqhR+D
7Z1T/r6z3diejTN52gZCegffPXnegACVyEqSChulraM9auPp/JjsdhzB0kyMS6wnqSfWTUCqQhUd
5F2Fxh56QeS9OAcqShYT3PmmZETPqNeSjC5eQRqM50BWZykyQfIaUB4fGZxbFRY2BoijTgR7PzyH
l4PxYhgPQxF2gKChVDjSMSrYHD0khJ+q2cU2tbyTc/0CV1uWE8pKPB3Mb2YgcjxxmncRx7NMAKeB
TyM6xmI6poDi52z8Tzj24zGkxVit339498vx0Yf++w/vfnj1+ugASPei5b2DNTHD+YEBgzYN0vQi
AaaeX+c0TLwtQiNoxRHsN7rQSBta3lvxkziP5xyVhbYpYhQwLagwg9U2q98Tjnk0DX/nbVBtBmpw
XO4fDVfwfovx41DWMP7aXZUHoLCxwmis3Vd5FF/w+Fk7q+Ysw9OzOs6h7j9I4bU3u1ZLF0S2l/Hp
olbCgyJ/hD5XCHllwVfzMMh0EkOHhFuRVPk0mZypj68mZ7qR1j2UuYjYVCGrGGhRiqxonanPjMM9
Mw5KXXf4lHVoIIMr1o+HV5CW+LVdLmpjfC3xsjj1gVAolHAlFEDHXzxIWj4yBASC29kgPk/RR+AA
nfQLpakt6TKR0Jq6YKd8pjB1j+hX1Ae7Sv+GC/MPcYuidU4ImnCG4t0ykNpCL8oY+y0iKP945siK
unG6LTQD1QyZlt4JLggtGCiHuFcvjWRQJRUQsBvslZcJWgiIvb5xrSYbyxkxHirviYcKYJgRDOmF
5rrosTglkYLgGVqagM1ph2lHrZ7sckAtrSKVRzataVqpIZ3nw0uM7THswNkymqEgq5qWecFfj9+9
DTU56WOg3PVWTJ2UARSMHPHA3227ZLN9i2uIoBYmN+JFdEuo3h1PR3NAPtA6P00hJcYw2JncNLN8
MRqhnSmj3nW87q0/IBcrHzUUXtRFpIEmzTG5ViK4P5nB69f+srdcLreR50n7dYcKgkLFkPLyLZIN
eiO/5Lv759JxTTnoTJM3sWnyxd3dK2XLN/H8DGNK0L6BW5sqA2gjs+mHo26iiIiuyi0PpFmPOSPs
yiDZgZAY5bTpnMUEj5hVUpRNG3/IkdYyra4S11ght0IvUaJWErBxEFBs2ZDLffzwuobFWc3jcB9I
iC6bQ5oEktx9vNfaffCo1W7ttjv7e/fa7WItJ2hgvWk97H0grFBJBj75jSrXKJBGgeILlZDbP0z8
6Rxk1prK+CsKLew8X2znzxvnJ2i1O/FRROc6vhwE29hLFIpPYkvTUEXyr1VtjIGpmD3NM/d2hx8Q
34ACW3gRGsBn9SxyLcsjZh2gmg2dGjrK/U1DdnFQSNxNsTlJHm5MagihgSGVEFAMBBF2M9qAKNCN
shXNErT7vztVKNSmTSvSgDouqcfTO8kHpWI3FBM2pCAsskRBnzPZfLiezbyAvXdoo0WHbBVtgf2v
LH8p1NBKWHuvNp795kTxQjnxbTKQ1Cjj9VFdFDtT3bU4ccG6O31tOmOEGL/Jon+uod3jCKQjCfm1
mKLspK5+fsf61poO4B1G17HxfP0EW6ruMlviVQ4uldrCDRhEg3RGm+Y/rOrklfqUqlaZLztc+mft
V1z7ZhvW/fb9+zWsauOaPps7bUg9VMuXWPAfQOCCqQ8It+H0RnF31Mf5kwQO0FOSkjiZH35hMWJO
xW44Lw8fPXz0+fMiVX2uLPEhJQhqbN3mlaEVfJ8z9RGtvdDJHcy6Q1YDO4LnU6j1fy+icZLfGE3t
pjX/kzOqkAuFin982dxtP2rPStJOdHaHkYzOivnfzeSi2NCwllPJlMPf8HRbUd0knSZ5Ogexn3/c
7bhcUSDDrONtOEWVR8DeoeFkO/Z12Z2WJhf/JdbmcTrdZG1ysi++NjMqdsO1+ejxo8e/g2dyVf+e
tSmV3WFt5pe/f11KrZ+3Loskv2qb5Xr0alH7aTQel/bY0SJfzOPSayGt0vv4Go7QVR9myTjNy6Uj
8ELpLWMSl16jHnPdTr8Zd1K09G/iTlLdambyO0qFX0KlVDhKfvyYfQFWxdV8CVb15uX3qHz3AgyY
RRxKvSG9C8O6ZHc+Gm4w33DwwSruLHFV9az2ZuiYDgMc6V1fqOCxaB7LxeOUri8yPG/QXY3c96jr
lgC1A1PUvn4r/4Ut73WMdzgRHKAzhPCmlnjRGE9ckB1vaDCcJ92AfFlF04XYaGn7rCp1kzLouovC
6Vjbe204zyrDUMxn7qQCl7yteEq+Qv6hZ47fbjVHZGX01jvH27Y6Db4qjuxGL6Nxn1Iripou0JjB
R5zcA7/tI3j7gQ/7n09qdHjVKh8apsMdxKgWOLN19VKiwo7QftBBxIvdR52yDs1sB2UFOxZF1Cq3
kvo2cjujxvwLiKzltXlAMCg0LltMSIalAr9mrkw3ZwSvEYmIta8woxvTwS+OzVatrg3Lbukb/z7U
0odaKqdoV01RuzxyruXY6tropPX5NRHjU0gXwAbC1bWJXVxfMlTWd1/q29fVbTo5ykRvUzkxi7VV
310WJnMOa1mSYR+b87GVxgIDFVcvVcVqMQhDOh0lZ62bybhO8pGaWFeT9ScI0qJkCo9CFaOiDsQ3
+McLvoJ/+5cYi1WbicTDsCiLqHzs6uMf8t91wskLjpeG+dEFG+/pYSnVTLY0e6Dz9Dl5YfEHKBWF
JWkXBk/TExBEuLoSSdqHlCupaffevfYfJjGpecKYECJe+oev0zNPH2MI//izyOwSna1v+lk29g9/
pt/eyevjCunobqvEXCeZacq8ILpCI9GGMR9qeK1Wq3zrZw2V3FbRAd+6l3QHku/P49EbvoVwhbpi
YXW3mCc/ry3/mG4p1t1rrTMHMvbAuIbmPGJ4mfcLrXR1UKUFv96oGMmCs6DlBF0K/pzEVx4MKAEQ
D70V5u0VpQBhYRnSinF6tiYniKuEBUiGZkMUh3+gN2x5Zpui0X3qhqXJ9uIUWNx4bKv4orUYE/uG
lmJPd76Y6TnjPLKDFYmF8psIaHxWEgjPh776Rijm7LxQTUhDv15uwDwbbkxsAOowCWzBqE/4SsVj
IxmIuvsHp2b8xCLfl3tAtV6rNwe+7Dv5mSG2120OR7wTbsbeuG1m8yQcEUJmZUPkqk3zTXStaLNi
VBiEcqUcS6LLU7lC4D9lqbINgiLZ67PVFtmzsXzDQFaZLTCaDX0xmZTvT7llGX8r7ns8mtHYYr07
yjrUkzyhf1dlGpsGb3owUckr6CYj2FHLems4j644A/IdlwjKHJmqY7OU+eAHamcVR384u167D0gh
P9ZsCg8KRWxwGaQspuu3M7Xza/Sz9eSc9s1EAkXTDbV54wVorCS3yUZAvlP55ykufML0R+XLj6lh
EHcqJzuP5rTqVEmjeYLOJtufX6QiXOo4/ywu4tIkV+/v7mp8rxcEtZn8cDqr939uDJkhV5HWJrWi
3ThPlKg4MjTVSmfjGE6WrvsNSEui9ymAImnnHzx1hp1aGnebfjVesRxU0nIXyBBwk3m6GqMwSkoE
PAtzHynarwA9ylG6aA9S1yRe5hWmiW1tmmhz8GpB2OI7qZGcC5sRCwUcuLluw8IbgkP0mzK3ed6O
p24YWFSqPQrRGdg/VJDuMBB1l8Y1+2DNyduLanpKpc388n66gpcpuWl2uVpqqhFyR3mdjAu5EE9L
uQS958cV5udlX8aSIT0j4yipfOw6JcKLOI9VfS/paY3QCcJXazBOM9qAXqCJ4rg6R717yGw2vlF1
vvupQjbFPygJopSpDCvJa1evy6fZYJ7MYELQ1QGPSMkg959sjVHyBdlhuhiPG94b/ev4RP9Enysk
f/VMLp+Ik42Ohk+2BnD2yr1vEF176B0cenUuUskwVInjjHBLMTXH7Qwy79kzCkM4j0ncCHa6f356
6G/3duAQN8CEwa3/Z7/jk++q3/Cf4u9xjj8P8ecZ/tz2t+HnPxcpvd/G91/vP37iL7uDXqhrh/mA
2r8JSGKGt1ujxXQgsOkwYsEkgzrRodm79ThHzul5QMMnXk5BDASnGINFZmf4kuYP5V94Bfk96BGu
Ta8DPcPvRPktIXwMFENQJTAJHkx9jIGGSB0Q5K3+OdXSP2d4V/UBIxAeVhVEi6ghlT4GgRHqvAd/
oJTlVkSMXXcymiUBcJTzdNjwKDgh2s9zLDruLULFwlE6yb1RjIHbKNGtyiI4sB3KBrVtEu0KWnO7
5Ip0PjTIpRgt07NkdBNwIzpkOjNKQORYhk8IWSEnAOXbJYzH/AZmZKhbpyBdoY8YE3Rw7gUYA49g
nkZe8NW8lV54v/3mDfEvnp7YM1bP6oyiUbVm8xSk+UmGSbu9sPWPNJkG/qcpTfT5HESNKZx3GQMY
khNIPqYNfEL19b3vNAItgScHM5x4yA+/ZzT3IU2DhpQdPtlaGpqD6X2JCyq4xJaptXX5hAiUnKvD
0nxfYg2iA8MaaPqxDnHwiYbDo0uYEmQZeE4P/NMYjr7xYorm4UAoMdLRLQ0T1YFVxy1kppBL7IBx
YOMWt/ln3GsoFCMONk7N1s6OZ8PRR6fZll75FFTtmHaHdP58PA78rw3QG/QH2nIUAWWdYjNOW8Ln
cDqIwJEU71zWNea85jWI/W7l6dnZOA58Agy/JgI4DYmoVpRNJthycrcKJ1aV1RWetZDzUfDAJs76
aQvVYDCxrZwrxHG2XnJa7eEVeq4XFZBHeYBPKcI6yUgZx1Br4oAN0xx1MHhJjlv/cWgIC9jvLEgb
3gwnV0hvpgJEt4jVDhfAaYOo4V3QuFOgKuTxQF4R0FXUveg1vJSo16ZXLrbhXZq1dIEXFXbpT2jp
IptPn8DXVgYzHAfthtfcNcN6gbVimgHUpP7A0rrFIDTwkLWiPIAMPV4RVitOgdBxwsJ1xNLloepZ
kxmPFZEpjodxmGm4jmFpjPVEXdDk8fTBaxRNeeq0eIqBsBgJhcI1f/UVtJJCY8HrS1kzl7y1cVHw
Xh1NHXKnIBUwYFNsSnVdMClWZR1dxZMtE+jeySnahJALxX/wLZaD28Nb+hpML0NVQFYxAg0PExgm
lc8XsWRY4h/m0njGFq7B9Gsmyv1EfcUb6IAHvishahCGz0tHXrcrKp6GZxSuQINdVurwW1KT9nqh
M4WDBW5byKmP4zw4bmnb764vmIRZH9cmVdgTXs8d+QY2n+uwlUyBU/548uY1lPOmxQrsvsrLDe21
JtEsQClHhuzX1YeXb26hWa3zKAtAmHgmcwlHWNoVlpaSgtmJYrzb30ic3e0G/BzCH1QxqakHERBf
KuH8V7Vj+dSdpT34brEy1rCHp1N7v0c+UjFIT+RzVjOuF/YoQmXPgA9iqLQhbuNZiwVleHriFXId
eN1Wq5X1ymS13CoKK8gZhWze6I0fJRj/L0cnSA878LBDl+HUjuP6RBrcnhLC7opAIWFBkvMvsf9v
WgJojyk1q3lCxCxAAvygTHwDe42wmPGENnzyhuUlUeiZi25CPWQBR4RUtyPvP1Z0BKR0HF3cBlrq
5ZPPbq9Ivz46rw59EVksuUq+xy0JzNnweNaI5Aq7lYZIEZF7NMHBzWkbhX+fEUG9xPiF8PQthrNt
w0ykr1MEO5YjAZKR3wS+WRg4PajWmNFppW7e2cm4KCbKlijd1Avh+ESWPmzrN/yM1T8xibA8ZN5f
XbQihNmA3mw7R8xT9NvUl/ocuYj9kOXQue1xeIKLlpSFfFmS+KXiGFNngxKG5Lf6zAsuWhi4CV61
S4WlF/4h+RfiNS+eJFVxwMpKfdAJobhvbrHUpWT4FSdHKjdDw4qlA1rvGGZiHE/PEMqaorGrlxyi
OKA9eKzuoUNJKyuTwV5cltylDnd9DP6NMtdNSzl3Pyu03RmwDrQcjpsBpEdbkFD3AKkrGY5xe5GS
3wIn0FY3dBGOK+ykNYX3aGCAGzCUZL3Rp1X/hCNQhkS02nIHLZp08azHgXRMQfo9LVB4/es3t+kU
NwVvB9pMg7X8VadSiB0UugSSvqPwziwBZNgmdhRv8bWYI9ydinAHgimGcFkWQHgaUJvJr2/GlloT
xI3gvS/ownxe9qjEX4tQPf4h+jV/c3u+JHdl+/MlblqXS9ttuLBxwbQTWI4769AwfCvkATOgXmBj
5kU5Ds+/B547NHOmOxErFfnRaeGrazgZ2qSnyskovigRjGS0v54mROXdnpEO4UQgAgM0LqQUNBOB
zHqHjolEh3ZKxUqxDjom2gWSns0u61dS0CFBq68VsxUPf3WL0ZPtFKVteuAg/x0VqNPhJg4F2sWQ
MsTKXWYV39zCnyVxgCALJSqOZhampDmfn9eWhkOl0i4L5chZ5ldGGhhCatheOOYOAhpg+nwoX7ic
nIGcnC9zDFCb0B3yM2xXelFilgi/6iHHdBhlRRpqNEfPUwmJEYCY49t1UqeZ6J+ezg991SBEOfiV
xWm9Jqgm7iHex2CpB/49rfEnSFb/8G3KEFw36ESlitpWZ05geng7/Oc/e/xLSD3ExaYQoooSkKS0
tCC8OAlzqiKx4cJ+gEQujBZ++aGovuSEoCQREBdA9ngllnyi1GJlxFf6JMeAxaElQnnLhnefdFol
KVGQz/CWRQwLDlg4Ie6gtRw4EF+R4dJ8Evh/TxfeORp5Lly4OsbiQH6/wKhpdJNK35WI1fLQzCea
3lxFN8+Q5YskoaURW257d2wkEd5Rbi+EJZjmLo30hUULIfsspCnln4xEw3sker3Pls5o3Vsn+vlA
7oGDsX0uQCY3bsktMnHBBmlCMzpjKhpT2gwdSDQ0C7S4UPxDnUxhOPISfdPSH/oK8qeL9n30kw4a
+ilcdipyUfBryIJ/e89aDOVF2Sho9vJXI6ZcUh8Wc/lOIUH5J+2J9GsWDS6EMeuK+YF9Q/k3qctI
F5i1FJYSrAP1k5aD/kCaQOb0T7a8+kGCzr2RUe8T5Eo3hw7p2JeoS8CyLvylYpS5ZpEyMJfUX+sg
CPRTOcUpTXHKF8sgKehtDWc2tYzggGHLhmbdFmOkYEqnrlFNKn2xqvVfkMwyDlV4WqJzVXxJZTcS
yjUOYlVWlce0VtmrET2S140uT336M5xC50+8b+nrk6p8fJ1Wm/OYP1sTeEqiyDULRGWC/+b22uxf
hrlDv7fL0C/iasE7SEmNIvxT87Svjm3WIyI4yd8nLCix4NMR8YV4vuClFYQsR17HvPKCJL5xw0vC
oqRFEtI4645bybBXFpGAWnGR5aItf1ZxuuDb1ANfxPNcbfb+oSs8eCqUGySxFsGvpWMNSTFkaLNU
9ja8JirGmUUGq0T7XCD1BYVVqFghcT93RVZPZc5W1jWCA6fSnmNabqiWcWoVTPoItVK/JBPa/eY2
WfZUjgNbq/TE1cUQsJKFk6JkqXELzbgcQWrcInURLx/W3mFb2EaLmnLysyMFOfuN/cHhUo6sFmfL
QnvUMCJ+fQWeicaJxB4j6uMwsR25S1e0i5md+kU6u7E8bu4koj2sENF4IYKM1vLQRgMWOcVqlVDh
QBMMxtVyRDh79UvzEqNwpwtUmKoBuokNX6BjSqBmOemh+pwuJejGZkCT5n0HT6h4nd2E/hO9xonN
Dco6Xld5BDIE13v84UX/h1dHr1+qIOIqLHgHlbfokAjSzofjY+/jh9f4UyHhQAoBDLncQbG4R4dK
EzXczk6+SYX8GuOAI1U+xT+HO9SFnaf455D1xMp5D7K+nyeXqByhfYQwl/Dt/5IUz5wmkBBAbeCA
4ZDwhfrxv6wkmZNL70qU06la/1T1ORkLUIh3yK6DmNc2VqfI7Dy6lbQrq0F+9RLpsDDUV1dXLZB6
aSkPT1vp/IzGeWd3b/+eFOmEOqdiBTIDJ1//Ohunp9EYa4g8QoQE6Zgjosats5b38ZinDKTY+Cyd
31CrFKAHdmU6gk9Sow6dzmPF4hmmErAryvCPKymRK6OBMT9VfVnKQ3UsfyEbveKKTBB2qikzxds1
jWZ1NXnZeHGGz1fpfIxX7FPYjIZN0vlkZJAuFZmI8lQRBpqHXK9e0p+vH7T3QdrO27v7++3H+PNy
eNp5tLv76DH68TEEF97/4ugiLSEo4iwii+xQKkjW0kpSopXEoRVZjxX0gekI0YooY5xBt3Z4otnb
kmjKKpJM86lMkpmxuCP1g5tB7zMe1RsoA7/8Xf6yYyp/u0pYTwqvfyEhhk3VqKDTNB1LrRydBzbJ
4brumJTUIYuzCGPZkSLFm3FdecrpUY2OZlaKTVFhxDZd/lGiS0xjUabSG0VXlPwmmlD133Ose+/v
z99QO76m4eRp6HyaeiQ0dDxazviIJfZPbzoeEAsCnQ1hX8f3lykMcussh7R4zG7jO7JO7qB+ntqw
fGLtAj8evX5f2gN8MjN8H+FvkmBSNswzAj3uDaM4HiqATTZMVJCx6owNRD4aoV+93EuFDLAJR1yE
Mcq8mm0FyQ72WLEMRZhyrAlW4gWaRKYt7xUKhnBunsNCffXm5enOyc8vTxETr+VXsnXfRacVOECr
O4Se+ZbZYcODLQc22p+TYZw2vB8X40XDe44RCb2Tn7+jHkzSedzyDGoMjo1weA0IKGNBIgLCe0be
bAEkNfBUlGI1qJKRm15gyb60CUpF59arOL4Y33gn6Qwmk7x04OSOKVuSD8k1bHknbFqJ3okEHRWT
TSLBTMFkYOVcm8WO/Y9TmKtkkACrNziBz9+/6sA4T0WropHoQSwGHtryXsA+kLFa1J+Ors0QRpOZ
O4zD6cx7mWTT+Oa7hje5vvbeRJgsn5mhbXgzzAXsb4IjB8/n44WM/2yQe+/jaJAOLrjpNoP3j66B
kSaocYrgMRvMI8Q4NUlwWBRQMVlrZeS0PCHPFw5IrX1IaYJFieTB+Re624KuxCNYnNI9NQEws3qo
uFU2s/YtL6dhRv4FTwqYy1QXG2yKCSRPGtnEXsIBCiV8ummXssTalyuzOYn/fKrRK06Zlcj+bPGR
BgsRwyQbIPhPw+GFjSKzbany9lr3v/POIzTVFdqWGmDmFT4av1fGyNEplE/wtnE0xMYCyzFajBnL
9KTR0cdgfOLDhyuoaT3Um5b9/klFNmsbtHOZ1104PCuflJBvFnoVBSXVBVmv6zLJ7lfMxK8rMoH8
YaU19Kq1ZxV5QDrSeeSO5CK+yeCcq1dzXwSrLKzMT5uRLgPEsHS2GPMWnaO3Ge7LVePCgpyVMRrT
1hVPz4BezvHnNJ021WNVEXovtEvBiwravwgnk54ifiDlgnqYx+M4ymKdcjBPUPKy9j/KvxjCpgHH
fft9z9L0oGVUSSmj8WoDONY6VhXUdlSukgaSFH/EcfHy8nIgnyzVoi+c2DfaHBg1MkYpqjlFyQmf
0ebXpB+hTdFFg4MyAevDdQubv9zWsb0IHNjx77LKMzVDdczFEvUKZEb0zPuVNQ78vPR/Fc2C2J6L
7mZOdltswLss+Atxktk5KnZ+VRadaNb6q7Y6F5zoCi9itNcWoftQX3nCikBLkkqdcSiXlGi3pC4p
XXN51T+2CMWJeIZKP6xTK05E1zFFHYQYzVu6u2XBh0iQCy3XkWIfCFit2iUJvReUd5Ko7Nd0lSjA
6uflJv0kCqzt6CWry9d199fyspzGVz7SrnkDK+2SbwHOUeEwCvxhdENHmpfyd79N612M08plwiLp
0znGKgN63if5FLO+SabJZDHx9AsQV1cXyZe+VCIrMVW5Z/F0zmX8Rf8qnKZkM8wGxBxADqS1j/jv
84QQ2IOTn1FySJqjxPuzN4pAlMhuQj8UXdV3WA8eaPooKmIFPxDguhxt9tp7TuOt9HmKH05SndZO
Z5eOo8NMyx4e8+Zhq60KXj2Qu+5A6jr0WgUGXLtQkTkDQTm7gmkDUAod4YhwU4div7lNaZoCYogp
X8boUsJquk03IdalXF1qVz5X731uOOekns+22PI9M3p+Nib2WSonZacI6DgW2MRrx8KXUtBRR7+w
DhYBCUBAL9IJ7//z//p/e+bWVRwIixevv77EwO4wdJNl61c0OsetAqrxXvCe4PHxxRygMJwAOU+J
UBnZTn7pSPlUQTPxvNDigWYK+M5eSuJhRX3y3gPjAvEuHirHq44OckB1BbR0WBPsgZx5hcEEQlW4
tbVC68s7K7NFhNppEIN5QexzaG+y4pih3D5FNGvg1gpfCKVH303UXFY6RqS035a3dWO/YLUDb5Mh
A12mG/+vUNv9ilU+ZV1lzY7ebWzYXbZmV6G2lbeNczugKFyuXNIrvHMJjIK2mysLTbNbaMmgF1YZ
Qdtbuen07FwJYQoZDYotvnym+YW+u6gROAqMg3YqSDU7b6E35y9wUAz8Z7Tutwubmn8YyEqj20bN
AbaZLXxze9zS14PY5Vn1zjhrJUPaHGfKcP+yfnOc6RuPteymMFqkjQrXDsd6PA1LLLs0jiz6Jljd
+iw16tCv9l1cOkYjfDk6zc4tYk7H4edOFpyM6xn5itFM7zSQbNIjJPG1MbWob64L6K8HjiH879XI
puKcsBuG+kr9ku6fFLr+r4VLuTtI0o6kfLlePF5anL9y08KuFA3n6nYJpaYTThCssStwPYHJ+SvO
DLwBKt7i8YjZt4IRKSUaLuYUcSfP8PqzxW3Ut8JcF3pKrGjLGh+dTTnmV/py19lbbJHbtnahLeOW
laXlPWW5rlF6vjx2OcnKLifIXS3niqx3Z18PtGSbBKG9dUKhTveEAb4gp2v0bIDdEFk+EMY8gqZy
nyt8HgKVgm7XV3Il5bcMp3i0RoTWSWCkLKCXFc4OCHIp4Q5UeDLhVWIY8x0tMYuBi6Um8fCvTONg
1521jDzC93phaPP7Tdpu7QJO+/FtVfOLm0GF84U1CZKZBtl4X6HbwyoSIt+x9BpVokzeHdWIsGdJ
n0wKfCmra9QX3glPsHHaTXA7Z92FthKh18bZ6xZ71aEDBum4Op52wxFbgQ6dTRvqQuB+u6GwPjgb
r+WOWj++pXGDr0qvqZVESzZrFsMjyGaEUVXTZZIlUDOhR3R4xzMvGVZBv1bWRqUXfSK1DshADa9s
QlR8jzKrEuRUM/Sj8rEVzDkuoqMIcIk+rub+Xfiyht0pMmZ78H0Vx5JIDQ0V+EnKEOAcI1eyCcYT
r6ySpI/iu0NfFVBNaPmoaYMRScMANHYJ9Ea+KhAY+7u8M6ZsDre0WUpZjWGx/LvqMBz7m89UZjyp
tnyTTjhQKPaY2ZZwTzglgZq4aWyKlVQCWVKdjj9KSmMw56RVr7GFLmd3AEMaVlKmeZb8lRVoVe6r
MWWrM8prWCeObwKDweG2r3rxeF8daHgAr+58ZAzvSPmpDks8bowxUTRT+zzhPm05a/bzRH1lxCyS
gyLGUNO/Wokl984abZ/KKQgTZSdvh0dwTLqOWXCzy4osZhQRcwJdJt+kw2hccMkEoWTCYBKW+HMK
IgmKI2rbMHtDMmSdr+FvksjWjd/C1oZFNDzeSkqMSyQXvcGUuZe111QzL94zZAcS99UKFgbU1A6t
7amKj+nWqH3L0cOu2JtquURxw6pgEuXtq5JHNOQYbTa1GgZR3uaU2OHwhrB667PSAicIVa11u2El
C7C2x6pFXtos3bXNcvXSoU0L6cQiTpRXDNUqZc5XYoyoaFAs6P+CPnkMBoQeTkSQvsUIyU/aJfPQ
tYYbh+LFXSR43DOwiJWmchbci7bqJ2OrxWyICmVYR+h1YFCkC7KjjTCj3CK00wIDzpjj1jMveJWr
COy2Sg9OzjcE1MqBfKd5Mibl3hztutCGAodoHrdC14FBjQM68sNakI43vN11BoJOr0vOrg5MjzWx
s0tW4CE3ewJPtRAp+K3gqfuBTnd4U9dq+dr5wlJ8FF1obVcMaRA8G7qyNCNDcdLCCSjVPNRuW98h
zgcjfQxbcrX9xHEsNa6RUzKJHrKFMos+SQ7skiWfb27F63UKZe2GrRmwI9R9BPvhsgWbWZK3SEO7
9AJ6wCsB2jef+cuQTfw6nAp+Lb+5HbYYt+0Z9oV+dqc90tl6XSAKUdf2aEuBV7Jwe2TTCsxeuVqV
+v4rFs1dYGtxtrVGn68EFUDoiAw9HmbLjNTSwxZ6Y5LXjLYu99WI6U/G2UgdBs3A0sgV3JFcR94y
aRBYi/jcqcl64rrGO1HhoRBBTgFqI5NMLIUIhS24OLVfQdl20HU4s9nEjbex8KpFDLfb7rG/wVcj
e71ZCCwuFyMeQcHXKIQvBWywudgqX3Gb0Ln93Ep4Sag7s2gO61QgfmjsgPg1s/qV49YD8eB0sjOg
cuwDupCa2DH/Dm5INBSXBkem7Jak9ib3GsC4rIviwg7kvVJADGbKc+HXGkRFV+wjmbGoWah0CkS0
NtJkUBrLxN9HQ/fPB0p1lIWqWb5jx696KKb8mITt+BkLpGjFL1XW9Iz0x7+6zbICv+ug7+HqdpL5
H2YpqTd1YWy2NudrppU90oVt0C27yYgBKe02Lq+r243iWXW7TWHU8OB0HE0RHSDDp0jMlMKV/dCF
b94PU+v7V28LTS+GzihOQTLFTpQDaqwc6mS6qnG/LquQ+al9pQiAheaw3IdJ+8mwNLp6OFFKk2gi
2xmVvHpMnWI3H1c3hDP6nuN6YI8CtuHrU3ijkluRdgCOlMHm0OTUZA3ryPh3F7+GiiuIL1Ip3gum
/hBfQv2I+0KnVwSlfommdhRJRTuiGNckBJ6pLAgNS51ijKWpDMKKWIawPAuGph3dbJ5lgW6UuOGP
ECyzOPOF3q/mXm7ijWixDmk3j5rq7F8MTr6WAa4KzFPAhLRxIGVnUk5DH1iy1mGnnIA90v4SIHKd
Ahm2XVW8LVJMGVwQ6pjMQEiQJMKkyCSYAlCGyrnxK/uApKyvyC+ITHkRceUqnr+IUGy3oBf/O2r+
q9183PsO0Rf9pg3L+N/N35rf0GvUPyhQr/099myd4TJAXJfWNL3ik9rVObYwsPbmDNgca2+0igaY
RIjtQhel5p7PJxGdgQ5lt8mQlQtsDIBBtlM62OkNoyOfNedl1TRwOdFR29yDXxEBwhFfEzy9tXkC
vxHfa/sViIQJvOtHkL+95Gu7qhOSBblTOOWpCU7sGabJsRZK0oMxUpKiPp3hCNKVUqB1mCu8a/Xl
Bl5twDutSVUaMZ4C/qSKc3VmapLse1DrbJsBa0jGYzHqhbOp5HuizL/Rn4iF2JYtxdpUwSfOpP6s
6Y5kQQ437G+WDAt+/5WyNTVGrG9wA2LzbcusnsM4n4r3f+i0W3Rm6bUAg0aE+zcjiNNND6K/ykGU
O7UDHAqYF/u57dC9tzqEQTWOmPvruxnsVU8j7xzIUnHeIcfaENzN/mI+Rt4LxZzF+YHfpx3Xx9ME
QhKnM0SFVHfdVVmf7kSHNCAxwjTAtqV4/whOWc0MNpTOLiGYqyJoWaFzF+Y9PWx5v0SkOoDDuWON
wJqIA4tJ0FFQrSY4RDIcFOcR5mElfsolhBo1jwcW8aSAPuAcGzMsjA2c0PDeRPk5nAmuoaEqglTD
ux8q6CkNgWeAQe82X7N0PP41tJH4vgKZjC+7zKnIF/8OLUz4BBdaIUlY7xSA6GbIZiWUL1cZsdQE
VTgxozuGsLQhI61GZ1EyZcWKe9yuyO0/WQk/UbVUReS5y2JtFbV4Ri0mey9hdeQpIq7zUBO/zsgP
wmZLBdSOu831nFr+62dPSXlA8Cz9EXW1rkaeeQspcems+8Q7rdePnRbn5DUUWlSObaAvQEe7HVEc
C/spqb/oMx2xF6K8WpCOCR39lWzV8RZ0BMJX9NcjXZMou5cokS1EpYW/NLn/+c+e9YT3SJKMlVcE
MWMlMCgzy19d6N6iYuJ0cyVRQS+hgFrF943Any6x45c2kN3lXXHsXNBXmnhCOzazNVxFXwo8tghr
ByRzOj8WzLtCn61+2nwB1fLArL7neIiQyzaiGer7Yk5pFW5vSiZdDYDd9ypkkwq7CMsRffwCdPaJ
0JK6433/4d0vx0cf+kdvn3//+ujlwQ16zMKinsJ00M1A2AISTi8SkBdyBGsjoYPc+1oFZLwhiKwR
CB+nRDlltAjprLeYrYSJ4M1NmuyAx1XAVqkyCfpB1e4is1j40Wj29qsy4IJpqQDmKNyfD1sVfg6X
ZUtOOSVUguowaueFg3aGTmxA0i2GOao9BPPnb27zLJC0ekC+ub1UQEFsyGQmqU6DZiVxFWhYlogD
1JbT+WHF1KgU0hx5dOH9gCdU43VdMTwH9cHArVja+ojwTdCUAMTpegwTy+RApXNaIB8IWqxMgu9+
Uq2XVE7eKrSQZlVjyVSdWku/bDgaucZmDJrqO+0qODVyfinCfFQUvynajQP+AcTmoIdA1zfD9kBt
tL2m2fhVsSqGO5FoY1AHig2oCbkgNQgJEcIz3dgLJvrC3crHoLymfCdEryrXipoxvGiyMYujQUFt
HY4ZDawxgf28Br2MTxdnpkX0WNdVEz4D/n3BC9FkdVZmdQF1WhFsyA8SY00Vx88bwKlUgeSqmbwg
KXqtDPOrsznuYBN2cJX/am43joWLobc/HCWWakPBJAUc9sLOWn+1UdluopALQakVcLeYZDI+ZeIF
ooSt0ZGIFzO8F44wANgij0MU3ja87anqOcpyvzYYTV16j/1GciMMtSFLVtlSvD8+TekCL0L9sSVL
4W3gHe55SmD2VYPD1HpR4TCJJjEXdJy+EBMBDoVwesYXPrUSMCf6EYa47C2Dw0GwqtL3sRaO1Q4M
WU8gTxkQWpf8anJGijA8aTzPYUcGgo7J9vr3zNEQBwIniVqmEck37wpOGRzZl7/aWSu78ut7mCjO
gMTXZ+n701QuasmBBMRv/mWua389VgE2sxiVX8SWjBG6B5JMSKUYjyGPSxyBWEcBt4F3fUQvIQpi
vBiPm0T86vOnqa+vfX9VFrGoShp25EZZXmk7sSVSaiAruCJwx/JX47qG98gK1WCEugwMtTKFhRaY
BaDussMOLwF5axWIpXyIrjgTnOeKOfCVXb9tSpAN5jBw2XnKvkKalNji3Edz8E4ygRHZmU3PnqAV
1YN7Db4hN1nL5/DNieTXJyspvP4gRCEciD0ek8cyWxEbqw5r97hgaCqT9oIq5TcYOhSthnCTqLQP
WcxwRaqyNrxHx3n/SldZxsIbDQW5HnagCfrLYdWjYQtOEvF0GPgCsTQqrd5iAJzSutWVLnfU7qEj
5CAGCi93DnczGlIwiwJb0LFrNJ3ocDVfYbyasBR6xj45lAPPVF/el3e4z76u34yty95/scJwyaCp
sqMg6maI2+NZ/pkXnFj7ITuciC1TlpxNGTbGWDPhO7TUqzZmsjjwy6PXRydHpePzDu8zFTt/9Wmd
DlEnKH9VqWqyywF9Y1VNSR8DkwB7/2K2gUrGxa+XQ9yOOsQpyf3YHPD0yZBuDypeWxCNp642+WmO
bQZxHCM7HfIp4Ny45cNvfCYIGLz2lWcNX6LfYNi5eTKMCS2m/Pavv/A7lPzwF1eGawSOO98Jv77L
gdcy5K7qsQ4l80TfHFafdC5bFWcddearQPbflpveSwVlDXQrZx7cx+D9bJ5eQpfxmgl9L6q0ITbQ
Zwmw+rL1j6u+hUCrj1DmDtRAQjonisflK9nUaY6UZt/KAtW+uxRxvbFtJZawI+xt4gJC3rEF5e7U
N8CkrapfDg4OCiONP1MS/CVirlJbf4aRGLcMaG4kwY7qCG0dCdZ97o4w70j8yc3QUxgHVC+KmfMl
KhHbIakU2HS5fEVmt/s8VUF3ng+jWS6qZZdbKYl6pVp5hZDh6yDskdSxsai8QhophIV70xL/9b6q
pCFRCPfYAcpV1YrJBEmrOwJzVLp+gFMRbN1BdjnY+OrhCeXKNGhRARD8cwzzSNFOCNGXysGcq7XN
S4kDSn/IcPK1CqTDhGs+E3/MRB2fWcaijNa9DLU+BhpgzCwtA02W/T/HXLNWrkB4le+0dcwmd0Nu
zPrPuhnadAKYOna4Rt/Yav8yT/NYRpevpq1x+2yT1jsithdlK1jQPCg/WLaQznLmeGSrFvOWt17Y
kEGhfvNaLfLN4hZd4cb1Nf6Hhw86p126NzO0AwTTlOOUn+FFNIGp3cR56D9Z1fXX6dkf3vFxevZs
enCv3a6S4YYUTUHar2zu8RW3HVswmKfjMYK8HeinH+Pk7Dyv6NlIhGUHzUxLzMZaiUO6kLkSy9eC
RyeQHVcg+Xpkpou6IxPhGTYPDGhD8XviJgdhZjuMQHLy9QlaG9khYRSKHJd4hYj76PJNHKq+ATr8
yIpq2YAwu0hmmcqbmBDO5xFIeVXhFNYvZQJX3eHx9I0uRZ2JXmBwVXUk4t+k07JjS2weS4Etn1uU
PqBAmtXJYfWAhCdBd5/ukHwCf8/zyfhw67/+898f+x8c8nfIFKA1u/mj6kCU1Af37tFf+K/wd//e
w4cP/qv9sL2/v3dv9wG+323v3XvwX1773zEAC7Qh8rz/f51/3/e3XDyLpgGXJcLwAi2/oS4GJTFk
I/wginkCSr1Mxws4IG4dxwNgTehUleGB1s2NbDOeDuY3M9zMEO3U+yGeT+Ocw8lcxAh9jSChBBj7
+rh/fPTiw9FJ/6ejvze2hJ2eM/IlXYaTcxg5cCGShin5ksCcIooFixsxwY+SuVhri419QTSEas/i
+GLX+7P3YhwtoLHB8ykqlGbJINx6DSx9msUd782rky0cJ8GhZ82jekKcePUbWDNsDqfqETusfqeZ
+jWP1S+oiS869Itkoj8uFslwa4tGgfqUns2j2flNa0SjpTDxeewa3qspHP+S4Qna8WxtvXx+8rz/
8tUH9B7OQAS5TObpFOOMBz6MKH6lLYFguGC+jk5OXr39y3H/h1evjzgLxsllWUQV1UBnYGsiMd/J
85OjtZk0rUCOF89f/HhkGlaZYRDBXghpj96+6L//cPTDq7+hhAIT27nc7fhbb54f/4QvvpX//K2t
PkovZCUvw9n68DpFBerW1tfeSxP4F+0o+MSNG23EW3hGxAr7maaciABY0OUsRtcV3mXh/emNssPH
ISOifP/85Ec0bgp407dOVQK2jNPhN8pf0fusBTsykHvlZ7L3HowTkKf63MKqZApBu76gOZwG5/P6
dsC0rP5O0dN0+eHW+w/vcMJlVVLf/VkyZWTTop+AeevYBcPkbh2/+/jhxVH/5O/vj1SABM/72iDf
wGC7XElUnAH51HkXUwRrbh4W0X6/E6xfNHXhKxYLw6zjmf9ufVUVvD4hBAuETz+Nx3gK06hmnsId
DQRD1CNT7obgEze8Nzfea4L2PU+QWd6ECrLDV1jfTrVr6iUHnQoI8ABR8TLGjVeQ3aYmExzCrmt1
TWz2R7UEHz+8LhbGgCSdOxXG8aEChV3S8ASZkLD8ixXoTkolm1RgBgbWcaTNjwMNPQ5DxQhLxdoK
YSSgyIr6itUVMpECXtdqKtCYxXcYfNQRy3DpQTLjlgNtCaSmO3Iq5sAdKJmq4mnWMSxMiQ4Wui51
dYkKoVtjmQtUd1ARxcLUpJGT79B2A5Iug7SjxoiiOuiluTC46sicdZ0G7XnzqfkB8rynPLpfsQV9
Dme4U0E/N/WYABV3qCe5joeeImaapR0C2keMfVXy1yBQTOW8KqfoKNPQ4BiiRrmxZwbjAH5+IK6/
c0zMXdhgsp5Of2BMINPIVxadcv2m08l6Yqwuj/s8t+Jf1BROoTDu2FjK43G4uVKpBfT1Ks5TKvW1
ziOrqFioDfBuGru60Dcvvyegg+oS3YgXqszVJR5bbrbbmVfYR0pVGFz7zcf3BaxGkEVdBHwOpgHF
wnn/zavjYxAj+2/evTxiwUCQoCjGXEOHjNva2hrGI4/cFDq2ZV0yzQOUgFv4TxDqhPEVrK1CWpSO
W/jPvSBsncfX3c5uuycZlCY801HDnay3+m7Gl+jl0L3dhnlrCUC4U2zZ+zfNDu0fGNSEPZx8lmrI
kLLhpkaWTalFhJIMYxW9p4OSLUOvn3FDMPpOqRTcj6gYEQmToSrJlRGrmiAEWmxFMRlLivU9wzam
ad4fkW9qH+Vp9f6fCzh65DfKB4pfO6W7DUqnCYhKZt9lTmDRnARmSLBULC2aTmE/GVBIZz+PUJJz
MRhLvWG59t/bGwXWX+oObFRJnBGYFyaD7QJkivlQ0kJTpRlqROor26zvtMwKXXfpj4DW4fc/4vH4
htNbpVg/BcYYA9SVVgIj33V0BLtiM87TK5JAfvaOz9Fku/BdVmnWV+V0e3UppCg7gd1GFUac+qzQ
kDR1KT+m/jnK0PD+AYU9mFCXnHXgHBVu3SUJeRZZ3L9hUdOmXTE16FDYV19f8RXLZpZb3URevTgS
Q2EJl740Ml3kfWgRcqi9NoGuqy0fCDQeJdf19EkzoKGGdGXkw3bTz7KxvHOnewIHLWql5SYJKwRD
8jKcoS8Oj/rl3n3iX7Rz9KXN8Hq/bResXIRwGhV/pt0qCHtO/RlVr6Z6WWDpksXl5z6zQx25joCM
CpuiTfX6hfaIVetCe8RWjCodcyWd4yFbldZwbOWBoxeifT5WrMg5HctL4zfrk+NsYSQIaKR2Y6NW
qY3TGpK38ZWnAtuVyJBRxgympbUwyGWB+qO4mAtc6SvJsgRdaciK6ccqVKDG3OHzxa+2zG8sNLEq
RunbuGKa+1YnEe+q6kQaQGz1Z8YSq+JbZQfj1alsALHqrpmPIlNVcHx7wxIKL3JLpKGvLTOAz/1P
FJJEj33WRypSRP1tpdLRqHEpQkOo7PnwCg0ydYrGR2+hn0zc0RWGIGDNagtmbu/+gwByQA3oRgty
YmuYnKENueN0zYrRgHW1aPibRaO4f/rgnmSDYrWEKbq/gC1oOnbT2LIPjyv5XL4L2DaqrgOjpAxL
PaDU9BINM/U4qdJH6NiFvbQyRkkWY9B05KJszegOHWYhhxxUlwPXWBAsJJwOWVEv+4i3mGptZst3
RsVSqn7njVqq41bnrFGN+ZdmPOsHidr2eQOF2X3/DxyuAUqR5G82VL6vMl5qjPJ5mQxHLdVv06/u
OJ46HepVjRoWEl8P4lnuKOfxBA+vV/fi2GmfavpprCYBVYJuT9lGbPgMb4b56gQqkZnr4xpEFESQ
cmX0Bwu03R3ycCOeCV6gkDoe4QVgxUIxpokyzcA88dYFBPEA8je8YTLIQ49y0+cpFttxWFNxMZu6
4d/urGfTJrxRDc5MgxueTXAzJCgE9nCbuqpPGJWs09ztdcoNaEE9sp8iBtbtUhfU5XyQDe3OeCVL
266i8YWctzJ9MybN833/74hYgqqZaR4lwIX7OEowVnQNQQeNkFqHdws36vYhG/P4GUMptRSwH5AH
P9p3DqYzN1SfyshjZrLCluCUS9xY70oNdAcwRdmVFfT87qxynViM1PeFthXVTB7oSTw/i/vqEBAw
airMjRnrH9AsgyApFEIu0yAvAEJqDXD4OfIpyEEEJEkjz1Y1CF7pjDUa52AhmJfh+wJ3HVzUkjpS
DVk44oUgsIF4hj+Cy1CnisfJyF5El2oJ0S2ls7igJPnoVlIclMuG1BtWryS0wUA1j+oF3bfSfVlp
dav7uPiaMPqcS8GwclWX9Sw6FdWDvtJuOSjrElY68EjIceAv8lHzEXAsYIqjc7cSulI+oDvUFpmS
jM5N+fKxOBzlFjUoaVjsbDS9CWa8GhKMdmWBHWnWgRm7ZrH0wnL77M8tmL94niPKT+G0ErorrKrs
1bNcKA8WnVvkOMtNoXyE2rBEPkU0sISwuPVhcRYZBWbdHSv7AJpmtUtZexOduacR49zQ2tOrTGbO
EKZee8gyG5oBuXyWJtF0CdFQaVczeZwpviz0PnOSNows4wL1WD2GY1c6SQb9qzlwgYBzpaf/kDak
aEZ6AceleRaodQMPeMqitCHCHpFof3GA4rzIF5OZbF1o7NmCR2E8QxaZab3A2wY+vOv/8uHd29d/
937jJ2DDz0/Uw8mHj29fNLx2+qDdDs3Chm+jIZUyGmJg7U2WGq2v4WIyC6B7DfjUgNEfxtP8YA9z
Z4t53I+yQZIc0GEoVP1XQFfUXp4AHjk0+bXnC+mFvYqFaM6SSxCDqMFQBJIKIhTwRD/R1OTaiejo
yDfoxaKJqYqdoZdLkQm7PGAdsUEJhbW+kt6qaa6S7vRBw+IJLqUV2CU2RcaVIecKI/sCeieoLdob
qKPHUOaIbtPJbiKAlNvbZjGuHqu7jdPKMSqNBDUHR40BpH33mAIlS68JzaIvfYd9bR5jGQlQNerp
zEC8Qf5maIwEAGdMIq4SuqRkBZG92H7IQsRh4HM1RMQ4h6VR0i1QEqMBEzvwbq2tpQMMX7N96UCV
GLbcUN7Tw8wNq2J+mDlAkZuHOaxghnbmhkybGlyWUek4FpYkSc64Wo5Mx0OWr/WYUHp8MONixO07
iZ66+0b6LK/E1QOgB8EUIUMADa/oPt/EWjhJHmpyaR/D8yUZCSH+N1BJkezsaYHC3XbQeFgnEFEa
ugOjEnbla69rKwZR3IRyeVSt7PzCSgh7hbPANhGceKrDLyXc0xGYTCm2+njpewBtwajhM4T2m/v/
TZHqn3V2drr//Snb/uQ/Pex99w1MQf/HH9+8KaUOuu3d3qfhb3vddnMfiA/+3Ifnb/T1olRX3Io+
cP8jffUOg3s6RpOiIJ7MclRevfvJMMh4PscF3eWDKrrrYnE8vPY1oZk0pGTClUEa5NvChr5da+ib
KXMdaohigZemAyqc4SihKD2ZeJfTcGgSaGpBRwcUaHFIWxSJPlgU6B37oHx5Rz6FMFp26N6dgPtI
ScM7KU4BTADWS7MBv6W+bHDu9F1fuZiOO9qTBJOPQMjLA0gqq969iEGSxJraTo8g41OP4r7Dr0Nv
98Gj+s7oVnQ8t2yNSNhuQgG+o4sJTm5mrGZpeD8jp6ff1pDdrYbIc4LA0laMU9+9JuesWcCn/Ws6
hedzMxp8A0UzGipNRgPEMxgDnbVXOqTRYpB5zlfOs2n59m2+3FaqsB9/7Lx5o7SvYs4qTsQb//e1
N4aFpbIH2gmZnsVoONTLBw6UOTZJkrXUwuyn4vGaBYFFWFbEUZv89b0aj5hiZhi3C4d1gxLkOq9B
13mho38G1sJDCoyl+7z5f3q3e8tvCM30rJYwVC0YEgULtihir8mWJsoKykONoIRHxrq5asIiyrSK
E5el+wbZfp+T2QKFe4hcI0qsSlYiLmcYGNm23+zd7jb2eThwoE1DZCJW0aCy0NuW9m9jJ7fD5XbH
O42GHvZmq+IMy1XwObbQ0qnMN6TmVBK0hFcRr5pit6YrOIjsA+cRrg6OgGLy811GgOqHKz5362ol
II9TFyaHHtBErhoVqnH7dorDMFwgmiuuJtozcCBuVSXbVAkMl9UkKhxjDeANiFO7bhrRCJrDDz+j
FXpKhESpKqfo6kplPJRyLNBh8dgMINy0JVSOXkpUCF2+UCG6DAIdM82S20l3uXOUNbuxCPjGzbON
jzdt2WLKNseC3kax1bZvM2CtVi0ULE01S11kugIdSoIyZnKp15BLPT16jiHVxiMnpxo1dlAiije3
2w1vm23snWIdqiJWkRBkhLSt4gqzsBKlL5hNmq34VVnaXj+qFqdAQHYszrXs9qtGsKKVoZaI7Emm
5Gilbe0GYum2MWkWLM2nZGwcKXpwjdWl9Eys1huscyzYzvmriIJVkiwiUpfku3vVG64e+/Xjztby
urjCcnFDgBfmnnd//fmOQoPJp8UGGsjMPfrQTYnIToIKoOWHTCLM1bCBu5DhbWwvB0eSlVBqBK2T
m8rYoqFChlWcEbKIIIs/Dwny9C5NogpsQbaNvrZGGNlQmr1LJQVZVo6KmPuLXfCgM5C5mKDHz7ia
0H5H1fcSt/58MRWbC+0VLPZZ2v1WvVAWR7fLZdXtha7qLlcXtD9VX1zYl0xBwA0lztrA0yI3ldgU
PpvG6ldKKoLHsFiprUzAOkoa/Sy3dLQy+lm+YvyzvMtN7JHcJaxTt7nbvNfu9Oo0mdbQZVqLSd5d
dA0aEONOhq4Nk+MVpt3FGh7TbfMWZNRscRrMtyn2AsjqLKTiLrfd8FSRS+VwZnWXalaVNigal7q2
dRte0UQYb5+gLNCqCu2W0a4QC4Bn+rsM7Qs3pyp1c40qsXLJW/VkPgvrjWIMhc42JUwpwiVL5f+r
mOsf4wO82v/33v39+7sF/9/d9sO9//j//k/5/5b933zZnrfIb4GRdFEquUI4MdR4JnO+2TO+u+jR
lDAOGUHKp3OQeZAcd1sqfA7l8Drs/nLFnj6C7ZN5geUGxSHO8dc0vvoWVp9xDapyoIJE1UbU4zjC
QIhQgHgxbWdFP6aGZ7kABQp6EdfpXguh1OYa5rzDmt4CXHfDwl87vSHwtaDoJNiAAZgP4NBJLkAU
YRAr2G95ypWN/usQtt3i7FyUz9rRTY6rGBEKtfJo33A1DTte0U1uR1W49W46vlHT5jH+HloVcaB5
umvjySK+kuQtD9HlOPKHpCaHWeYhGfM8DAWYPfFGUTJeIMJ0OtqKo/k4ieeShy/xLlBOgQZrxJff
636Nwp/tKF3tZU0p1IPIlvoRNVTsWi1flFzKoW1FoMJeouCD5omeQkvh0DlEsYpWRXcTyHgRWeLY
OHQKR9h53qRT/hls6plDZ9l4cdaAmlhEmMcwENGwmS1mjFEYqmX4bOv46MPPr15YPrPKh8/2PTLW
vvypoR1RuvY75cl3LA4JPPvPh7Ddw9d/kPX+dHRd7/3gj2aURorULlHRddHpVbXox+/feW8it0XW
O/PHez6J/pVOvRfn0XQaj60WTa7Xt+j8NG1iK7RLVTSPJqiMM95UqkXv1afvnEbp19778YK0jm5C
97v3fh5PksVkhaPI6v+K5R1lWTzNgStZHZ9NZlgz91D3qDnD9mkX0cVpUnDIUx09wU92F/GFd/Iz
vqNvpqb8lPwPkBBdHwEfr2Pj/LKK2J7jJyjPHUf1Vg+jk0w9WHVH+Wzt9FIrmtAMPb9xNEAEo4pm
vZdPzuTyOzNrTrLCV255r75NMjsDe3akNOPShwjmnappeY+fZBpMA9VLa/bzujk5X4wXNXP+I35y
1hq+MIWe82dZNPhNtxg9XmtajJ+8n4Hzpe5U84otfHYeP3N1eBVlVzGryF4hEWVpckdUt4CLT8kN
qtytl/TJpV5+p2lXJTE1DqdWjVK4qmueXtTNC+6uH+CzZm/Ouqz46Dyb6ucXg1WLpUwrI+T007PU
8vVWbfpBPiH+xY8cMc60SX98bj4WM3g/YH3w4efFcPH5c03txCK4PNPZy6EhTxCrgNXFVQsehKQT
/GQ333onP3Vj1bPiBaa+mzS/2+CSujqLpjckFZO3jGoUu8h5z9U3u3HFb9ZWdxkZJ/PzxZB9BEs9
PpZPdqHqnSksOx+Ko+5Pr96+tEE3OEwgOfo2tOiGumCU2BueIF88MxgYLEiKqgHdDyzfHLa1FRUS
iAZXFqlZGAJXIBvOk8toDHITRRF5C3LdTRb65IdETaB+8EmBuiG1FwZdRHqq5db226bXIN8B2wim
aGLGNTTkzEL6z7tXB4eSPh1KaHoNzII6qyhLNXVuumv56qSD/bm14QL4NcOPeMFZPJ2DGIrRzaFH
UDOeaj6nMxr2odAZeL9JaWQTaLA2xPXLbfuJen3nAic3xgPeKlCOU3C8MV7yhbLljIavlcvminrk
lFSkIQQ0TKaLmKtBatIHqt9Xn5z5ivVBv0rnwrqKqktfbr14fvL89bu/9NUazxcgKgUXjt6Rvinr
djKY6uqyegTx8/Orl0cf+icnaKXz6MG9dhuPQVmc44kWhK/W7KbjxOOYpGhqwDZXuL7caB3aF0IZ
IRB04xkcGofhloSygopIufWFFM36aDZOYeecIVYG6t6gPjLuZUUcBRUlS5t6FSRD41mKSEqvjIS5
0IDPhHkO7JOA8C2VX6mqCluZkWehHnhN3YCzOJ/QyxmGc4TiXYXvZ+gAV+oC7WuFd8erLhUwurZt
zM3o/2HJNLo0eBVG0VYvtFX03W2XsSFovFwyT7YLndUZexOwjtY8BYP8uiFWHcZw7FajTnP8WwuE
ekmri3d/0orBcQfRnqUMY/oOVclQFc2Vb5fuDUFCuHX2PTqI/0UHBNQo59eEJRaM+DJ0R/dih8E9
ISt96HNbDvhPw1MIFAeqhD6+kbuz0hXcnEwz9M0pmgxW3QdLf7pzbW5iRoyNNPAeofjVsTmwDIBt
c0VZaCMScJq6k3gfgP0RfX/Ds3mXWoz2JNO+KTNMtgbSg8qpcQbYp6w7NB87tOXgwmV7Bbwn5YkS
a2ZOm1/uyN6kRxvRPoqDrG6tzros0fWUvUnHg1cwOj2agzNrDrgbtrVP9UBxuuYtNbNykLxvvYfW
QP31l/775y9+ev4X0jAB4f5zgW5qiCeDW+7xzXTwnkHns+AbMW/qeC/4x1cN7xtYdTm0dtKBPPzr
K8bsnalsOpfKT9BFkknnJxR2hKB9ixozUp7Rr+XWEpcTT6mBwK9btKYIGtOOKWnJxrpaQdfgWeHd
C1WqqF0lF9s4W72CS9fFc6EbYOMpgnuzirH114/HJ788P3nxY/8v/xuIU5ASeAHy74aH0R6Arg9u
fUFTbp6Ivz3qPCTy8A7N43LlCQuTQCk0fZDdmleEgIjmCfr+M9CDTIOvLNkIGIFnASv+5eh7f1mw
SBa+r4Kz4EpQEVYotjGuiL12m1eDRepqezG7SsOTrSas9P6qWCYzEFbUrNprBd7ryZUlQ+Zvlmkg
4106ZkKKfvh1t1caU7RxEXtfXSsbmchrU2ndUvzHVVNVcxeGJUcINOtg6jZOnmj8pYk8cLYvDF4B
PWHrd426ptZJKCh2UjbGgJ8CeQqkWlNBqmnTTE35GcUqUtrnLjSAhypFg/zA9S81JiOWwY2JyWKP
P5RjzKPEkPLA26A4seakwvQWxi9Z9qL48OllxV6jhse+eoXklngDqdHqcoVYoNMC+SGZXhg6vHRk
bSpLydruJq+sxGFou3xw75XMqzCNKhrTws/ylst9hU9dO3mZlE9hHC94dC7OrNExbNQPLTd8NTQX
Zyt43QyBV+v4cHHdH9Ef+NLZyMp4mv4z6njfvz5qt3fLld5Wj2aXhpM30h5Hjdh4dGcXFYNLQzW7
2Hhs7UxnZLyILfjHle84u6OLJAf1FiM6YpVIlujeeXEmPEDD6lAoJYcLWG7Q4v/18VUHtq8o9zAW
poZH1LZoearvYguCqSODEvXissQlT25IvObL7tBlYkDDCu77Gua1VRQZkaFgG5RSy5rFhhvxpcPV
2FTbwUqXtdSmIBc+k9rWN4/iG+HbfB5ARe4+wL5sX+ZUy9fmog/gI+gwyQbIroujnM0HIuI22MwL
XsFGhWewfK7EXhrJ/urpgoK6inv7vbCWazKOhXWBCjsfXZPKbbU+km/f6m0Ey96Wsrd7vS4biPfY
ANSiVM9fIev4uP2QyKarePXSW2C0Ek+FKvMOvWMdIcv/A7YbvI4jS30fD7R92XTV3qGJ1j6L2QIX
Tk3/FGUwniQ/mQ7Gi2Hcj4Zw2EIxbIQqnpI+2q5tAswjT/5FIiKBzREI2QhEOdRM/oYK69+iYVbA
H3TOf0urM63FjPynmF7kQ35OkRiF5nbk0FN/ENIp4fjKx/2IIoSw4SEM5v224kANjvR6QFZ7vAKv
ztEmGNFW0NXUe8q5SfbCpE9RyLS1Etjsro/fyGANf1Qf5tjn79tvOUvxQHaHEy+OEApAc5USZMQs
7uNrJhb5QKYB/SiZW5/gONzt3OsVeY2y1ER2G8gCniufoXzslsseCw1uB0wD/m0l2TA5S3LY0/Sm
oosgE37HzpeG8pDNW5UnYZpH4/6M5GKYC6pwt9DzwoZHYZgOZN4M5+t2cMoUMCd1vo+AHYF9+FZb
Il06RvObvjOMK6irOKrGU7qv9fRr+aLbiLvwU/8yhe5EkBh63wJpufYy7paT0kmrdZbjusPhhjKV
1fe0jylEOr7fbodLuzfqVmDTztCaJW50p3p3sV7F4J1EfMNga6Coiq47BFhDzzj+4cZhZZa9Y4jC
W4kSSrXi1UYfj+jlSkf+7fBiaWrzb6VT3W2da7sXLpvtXfh/v7roPK0teFxXcJ5Ssbt7zX0pVnlt
dc+U95GWJ7XOhtz+VN1ac1Ph96fL6G1ZAqpl0382UaeSsh5LJ0LPKmgQBwydao8kKk65C5xNejYL
gCwFDUbFXv5RXAZEmeRREwIQQ20fEygpXLa8nzCl8yEjQ6bgbBI6nidCRbSLydDgyMOIKPX7HPJ0
p72w0B1xS0WbLSRzIbFO5Zqka8iYLpJkhun9kr1C1MxgWchKfTEoTPIbThd+Ln+w5S3Wrb09+qVO
rfY2vqrWqKm9uuO9ll/4llhfx3s1zfEJV1PHewn/foUc6BvmFx2P4jnz3SHq5iAvqpM6HlT2Xh5E
PQcjxMGfq/RzXDzV0vCkZm6BMs3sqDp5F+dadIWhXDXHQ9hRvFugwmGs0R37JKvgpMqLVquFt6h0
Lc5RrVARVtUuMzR6lCgqFXYE+BlsgtNo/IE3k7/DAsa5IFyaV0NsBqKMvxpiWHpv6daNgLX/U1UT
IjAkyf6dbZBW8F9Hx9qHc9Zwo42Up55ms8GX+WJdv8GZsOqQ8SXl8zwdUqQ7ZTvaIkGJ3qp7K5RA
MXC7SKDGDxcZD93GzBFiL7B6xhIglsvlN035+M8wHucRpT+Qc74aHxJlgBmIIMO5v1uR28B/KNUt
sb0K1W2daN/t7OFRlVYtogm3EcqXxKYO9gGExhQ1vhHCQVULMb5aznia0TNdk5a5AemXUwqEeCIH
kq7/5t3Pr46AzdfKdV3/+Md3vyDfxr/946Pnx+/errDAs1so2lyoB2iuZ/n0/D9ESw9EUVDQ6993
1cE/9e4pFbyDv7jqjrdGVfK1CluYeaTrYMtuKQA1S+la8cFYQosRwBy1VNgxL7iFKlv9PgV+7vfh
F+4G/f7SBbO0BBYFvuLiga6vmu9zhqQtu9U0rES2ZVOCLfLuHFD0+FtnUJdae2C1RNBWaCyKl7Sr
27O2DWhcHw9hFRG22zbXsd3rtnvKRZwiKaKc9Wy75NMbr7//0Pu+AxwzPKt2+EXmGEtGxCqvui/G
e4KpRkjB1cHJgqm+L7kqNMJJVyiOAKqc429JiwvERLqE3NblIisva3MHYtLjes5BUnJ01wWEmxzK
gRFIwyr2WpQkcYM9EEAX39p7C73nfbh4LGcNCeo6tP7jUPQmdQdx+9itFSy4RHrWURImfNNTJO49
MPqT6DrYhQQgjjuHR/zMXdlvQ28ft8MK4xZWLd9FiKB9UQQIx0F6kVd6eypTAZpe4NLaz0RhPJjl
hrfx8ZCQHiwDxCcewyiTslJUD7QVUwTDHHh9y4WQsVZzCc23qgVw6IA0S++jqUYK7qjwrlLtUMVT
JJPIWxyDJU8Dud9YhoUrNaIIlo69Q6cUu0Pshy7xGmOnOIliex5PNIdbcVCHjgxI71UpT62Sg3BW
Q1vY+NzDlX2Sq9O6WIqCDrdZ5xuL4FPRfLt1jhZGTE3/4OXzGSvm6G/vX3149fYvzrJRTqX2sqna
jd6myi2uScaytLcSEMlaNb2iVjKvtal1tbreLMiU3NKm6RWHbaNqMzQlz8rK+gIwIA6QnNQ3PIr/
X3QcUf7YInPO+/qinlty6ztXWxT3oyTpk8KCLwyWBQJ0FaG77U1JlhFv3N5vCQJC4ujtd9tbFuwN
SvDaD82y2Pi8EUOAppLruh4qJ2adGq7yjQrC2ZyxUS8F5ikN0YqtanO6Usoif/VWVb0rSIA5d63h
TaNZYFYo3FI0vCS/aazZBtgGP3V2jm3yFsXD7AV6fBfkqcKm+jlXqSuuU6vHQfcMgThgo1SoULOi
xYncpczc6BGj2VoGJxenMuAC2bJi3AtcxxCfCSmoKE+tkw60w1mn/lU6Hw/9VUtTDOPvekVxBwrF
5URxg7RtPjbg/cfvX796wffZ5KAhgmHDdqewdryG6/fg3K80HJ8F+7LC3pW1q4FmSQ3HX8Aeji8W
pUS5SweOGzWbgIuVfp9AMzedAAJBPaDtLggsWNdV8PqWAVkBaRy90NHew7lRxxokkIbBSy0hezpB
hMJV5O+rQbhMIu5/RzMDK2Age45DseSCKif0iPy0k38hovd76ZTekMlEWSluslW3dBlF/7JuYboc
ianHScXHw+rDlbqqpRBD2OERhVHKdibxjnb5MAbOMuAHjOdKE3bgnH9EeofWbFyN+HmsriSwrrFD
71tv35bgFNNgEuuz9QzU6lzYFDeLygPMD8j+XQiAsMMCE0nLmQSTEEBSChwi5n0kAaKQtXqfAKF4
rbBXKYl9mWhC51EydUBbFbYTtEXdaDpArPZtnmLAGgtL9aQauRHmWCG5ydFn+1aVpbsdalQ3uyai
Wl0NedGsq2Os4DLsWvDZqoIMrtjan84E6PGj72XRoUjfhKoH9+7ykkU2tqcsIEErPD62AfAteDQK
ZxMaW4GVmLEXSwsk6uo8HccuVFTddXG5/hXWY8IC22jXUXeDjN921+BoWTkc/KwyepZRfK6AiKwo
bSVQlmW2J/tK3SU9k3QVzatBxSQrufsTTy5KMaUcIDUIuui3VVAVi2tbTJhJUGF46BVGHi2M/KFo
vYsZel3tjtZbPZeSG3m8ePpVOotAlSyOcPHrt2J3psZuTco9rlNlx61czURxrPZZed2SeHhBhVNL
zehX4b+ozVNF1wtrOq1qJZNvjsNRd/5s0LTdZRh0mMqqYZCIWOtOZHa4ywa5jW4+MLJL7fCmleXx
DIcFVwl6yI5GtaNyR7GsMAhZvIHG9/dbhxK9G8UHj7vrMyXryWKhnGrpHnFqG1l1iMQlSRj8qvSK
zlaer7KLBH4OvdtRqd7q9DSVHU+1ufaIWFIzb9L/acrwQYp5VpzYNtA83dosaZtcaOE1nLrQ38/7
TbFF1ZAQoc7+81/Ff4T/djMd/EHQbxvgv+3ff/Bgr4D/Bul3/4P/9j+F/8YYtgtEgBicxxnaDxOj
BNlBwcrPt97BDgppOkrYIVk385qHHsEoKrBbjokCb7E8edc8FOBZfasMbwox6wkLM2ttHdHRhl5h
/RI2T3aUBGpGJQSGd5Gl7pHR+ACxK4aUA/k01q1uRNLpF0cgGw2m+bgCguwcg00Cb3UwydTveTSI
EVpOg5RxhGj1hHOSpCsBzLYwADMhdqIFiqqs9RpeBOFWP0MAPfsDDOU05y94oc2Gc4vplFUwOlo5
xoMgZY4I7TjYOoL6PDk7M/GSGX2g21uqMmtbIy5tlMhFfLUylsAqby86HkFlwlHFKwXPww9i43wZ
Ol5XUqjxu5I7A2hvMMkUqP84mcZs5uncA9EPQvlEe8wReeBv/+nHzp/edP50DOc22Bezs6W/rgvy
tkuD1FM7IdYZ1qRB7bPzAvFVFcDqbI63RyO/i4uzJ21owEEJ1om406vgmTBfNqzBJm2kOcYGaDs8
GquRD9IkRwzxrTmc50h5gRDDgT+JposIcYpQ1XDAZMPUjOkOLNkRg4FRvJGI1qTcH+EyOJuD6Dds
eR8EYpDIkeSgKa3paIwUdeMJwWrfJUihl0EL/3EleBUNGEvbUvYEhjpP6FcATQKZ9wDKgYaDQHSG
tj2G1uUXEDxh23Sonw0V013CoJuHVTY/wyiepDwkjCVx4Dvct4mFyeUEx891r0gxo55ohLUVvVR/
FA1QYRVYDu3290D+WkMDI/g+nmfEWT0JQQ480w50hGsKx18y60E3UVQZ4oHjA5bDHGJsytooh6gY
Ff92oDJJxS8q3PB0ACS04ksGuepQSUNqhwnAtlE8Ogwb6mj0raFRZ/bPpuij63iwyBlyf7QYj4m0
cTJhH5mmi2x84wVAf6lHtkencHTAPS+0SZhiu2gyjgb/XCTzODjFJwTA4NB79XDAX3tUPpwsgB0k
iOg5mKcZOUShohjtAK7iU4Ru8S6zlrc9xHWC9qDxgOxOGdMF271dh+Lx8vnJ81oQD2znCF2DCMij
AkDF5PZbUAstVDK2vqqKvUz7aWuEiQIuuiHvXr978VP/6G8g4FvPb793zDPELK1j+ehiEa3BOM1i
i0rNeIuNhPWNua1ithFMzzmMF7GsTNx6z2C9ZAUOXBvDPB7Qbkvuizwi0/iqnwwJSbqK0ZhdWJIL
6vQomSaCZ05UaS8UP71Q4eNtXHPZwvWDOvDJzr3ZFqG8wWyJQWoyTYVudvVjzxId6J1AQJV7W8st
jXxRQSSWmquSCRG8ufNR4c0bwiCJ9cDrXltBmqRYHUiVIzKxDZfodEQdQuJloFXsWILwMwRPw6in
FjY6b6dIQbc4TNvJEI+xwa0MwhL9KNDSi2oFIYM1QiFuu0YLsRsWpG1Xcj+HBo111Al7CkEi8J2c
1pl+kF9b1xUv8mtLEaXMX8lyxRoZOPVjyFs7lEZf0sLo7LfDcJXdq819D2q2MUuRjUJc//SGlGRl
x28JHFSat0rlMhNDKTTIGIHuJX5Ez44fs0HEkFqzQsZ/cClQkOGxOiSUctgI7gx1YbV6x6hqHWvJ
oiLWGURrmh0NtRP9140poHbQYssVgH61RhD5gExDV2dxHKjprXagVlj6uAC43IbNze4KJWmzOFpH
9sCFy8riZIFi9CWtZZIlyS1aUo95SVbeoQEtXpHQY1XWqW261Od5xRqvljUVOOvAHVb6VDODwPJq
J0PTdHGbqZwQ5ebu+9VDWLkK7qpyLapaUaiihc+BNvFQm6kzfWUr4GCEByloLPni1xMo0BeOgjka
fDEybivqVWdqNXJ4aLv7NH37rfvZsCxeiRQaxK7jM7BXfbY0dwnhLivlh+evXh+9lHOp950X+F6A
oXXx3kxbtJ6leJ9E9EQWA8IiVQjgEjvk7xW3GPVLgbN0ZS569u65FzpKKSfYkd49WMpXu0Bhxy9G
0qV9tazuKixgHRa4YNlexaspbYPA8jELt6aFljHx3NqXnQEo07hko5YR9mBm5WU7jq1KateMs6fC
NlJLyqk1t6Pvna3VLK6Sp4m0iJJpT417X06KtMZscZbfs7UjgipRH9zxvOvFzgrIj814xGYdKPIA
zZnKq0sGzCYls7BMPr9uwvFEo1u75fZ1XxN/kXGOk9PMMtLsCjwpWvW4AsZ5lPWv0vmFpkuqj4Tg
aHoTXHhfHaABHGJ7tm4mY99YNtSQXM1/FDPrVO4mVYjiPtsUhTVf2aukxEAK7ezLMwZvAyoya4Kl
bm0coXra2WzOUWdTJlnxzaHzD9/A4eVXTkCyODIyHXnKAeG8mzj3a2hCSMLktzPhEcSEsWTu+sST
Kv2Ki+K7DUpV8Gw+T2iFfgVB5m2be5GWn3SGGr2oPLJ4uUt7t+JeUSJ6xnbDcw8gLpOWg0d/kiCi
2u4enD68b70H7QZJCwekCK+4cEY6ng9Q99T+rGlOLxB2dYDn3oEz3ZW7vDLHv+h8pkTiMIeOtdEC
hw2gH7fzwZJ3VXgQIwQyc6jeXYkS7J4pWx2761+Y/oG8re34Xli8BSKjE4ljyY4x1mkf4x5WHdj5
HR7SuzrkZq8+mGLP3fZ1qZVb+zu0rsM0O3+Nx+ObzGlu6VrcHhmpjDxo0j492fYdOXnjWNUXtvQG
niIqPd0qqxE3tIt6Q40yfVkzcT+svn0zAfHGdx36qtCcztCrIivH3W3N6pE2GOBqtE3G8pCraleK
UJVDbdXzOcP9B1jT1/MM+sICR6/yMGSpo6JTEqk6NRKGvqdskU60D98rlGzjdAANCBTWY65Bjmq0
byN0lxzfdNwWa+VmT2tN6BxSb2cmByOOUaju2KCscKtGjaGCHsK/4R8FGCeDO0gXY7G1hJq5qWXz
nxWq1zXqV3Nhy0rWIQYRJv6v6UJAuAiVHesRH+VluE4vqWYCVzm/V2+2e16TatgWRS8kz7zgdvvd
T9uq8u30Ylsq37bq3V7aupM7auVFpQ7Fq+uvTcQWaBCKpmX+ZAJWMJ2WU2C0L1ruNd/dzSUCNrxV
OB8ZHlm+uqF7vI2kb8lwmqbj4LPFYhkytcC5OZkEU8c3mL/aC9+5NiMdZQxiXGjDC2TdDvzuEdR6
q6WRQ+o3vvotr2MDUjrihB25FRUsHCVTHrT2oq1OWvb1xiCaSfzeOh22hFWO5yTLNLy9+yIuqd0L
myO3lR2vwvXDvuZcqollpakLrVmt4RXXCdYncTD13krr2rIiu+sosbuswO7BD63k61Wag3LVIvzp
RldLqfpzl3IRyB7ZqbQkXAU5U5rpLkBT6d6KjAfSRJLTqCRUu0MPRS2X+NKQZwzXic4r6JLfKLWr
AqA1T4cYnb0L6RUeLBJgV1AFBGCK2yHt621gXgr9bSirajm3SG4y2e/PYzTYUZABksIwH1pjNu8C
USSsbXuvUg2T0NANa5QweN6j5h1gDAGMDlR7DB+hBQZ6dWuXVWD6MMANzkngyXLiuuwrUETBza4/
3EMDqODOyuM/dlHt3wGl77Z7aurVs4V5yABq1bVWz1RlTUmjfDKyJMDaUa3T3sNJ3D3AkPU8zfo2
2qVx8HM4tId++Efi1dYfJemrcMieZZ9buIWo1TbV3lvU5ihdCywIr1rxS7POCxusG+q+YbnNWaDi
mASdtsrI3mp5ECEj+CrjYqHJEVCAO63s90xWyoht17mVTEu/pFCClITpx3Kn3pN6G14KsmG3kxNx
PWCH6mzVEhkfk3EXS0feLfxdmjPzTOwSCE4nHj7huxH4BJ0fIzo52agbq6I1CBq1imn2DhHOy+Mu
bSjy+4YZ8kUyLNdaHjsFr1wl8jtxReKsZ1BGC8NKDTxw5ITVS1cn9G4VZJpqOV7M2+RdvPP7wqpm
oggRYWo6uHpR1y5svSjDeuoqr9wy2MKaU3XlkbpelCOwERHWlGroy8hxltpBy3L3279blosGg5wF
jEZBrmusl+3U1fs66WbLtQNYoVJB25K+On/YxihURWf9YlY1iKR5Z+nPzrxWCLQTh1t1hgkVkuAG
4p7TkILU90cs0ruvwDtsrZWbBlFnQgfx1UThup0XgPnZcd3ZcmdF3my5oG+4mZGWkC1ciKXzMzQN
Jl+OoAHhnt8WsOsqiRI2DrydNOSExRm2Y1EU+2ATjTSkERimctZwFioyuOp9RBgQsdqoOoViS5Qm
W8+xR1ubiYjo6YChxEYWRXx3Gy0ZgAlGKltqU2e0OYR+3I6WNDEUWLx8o/N/I5VX9XI13W8+Wmu2
qy/ikW68XHD3QwmqP1w457QIgccXeYou9lf9YU42wsYk+C0KXaqUIQloeEtlALMarDLVIquJmqhy
4R1OOhqZCDyD8zKUjqT1zRJThm6D8zUWDEUbVe4HugDwD0Q9rXaLkL0YY8DqQ6kb0fDcgICrdsCu
Hc8vo3H/PF3MkUm1qe9tN+4g4miuijxIJWvoIXg69Cxv8FMEOjuoaDYexfEH8KnJLNCTRwoF/cS6
LO69MY7Ebioqp/IrYVqpUwfJeWhc+mkf614rTG/LwhTxwNWwUKuq4cB11lWO1ufnIHUjLDiBi4kb
DPnA5Kq4jn3AXeP5XmLzQ00QOqQi9vWA6oWUeXwwmeBNFuQcHrTxJZqey6MLlYnO+1xWMZDhdwe1
iHG7lsYYZ4pI9HfNsHNC/Bo9x5JrxL7D9UkwexjeEkE0CORO2y65qzmIW2ctCVCBpy22bw5x0QKn
wG5uWQoHwgj+QsOoRoGgIeX3U6mkdoAPVtL10OGjiFRHn0M2wcJ1bgZOnIAUgwS+nc6U0wnbKuhv
njIFFycBPQ0HZg7IorfmkgjTEouZW1blJjqHCNF8+aP1gypUhliZy9Wv4pM9cZcgGOTClDLWFrkb
Ca/yolGuutFczLwAAR/pVTVVlPuJ4H/UDWobd4ghn03EVyvUCbmBoLkCGT8E++1VeBnrDOBp5hex
ABbVbWAlGRCzIG3VMH/UVqgkrtdK2fnKWbgyIsWOFzQD4lpmZuwPU5MZhzpFrz25nKvyquOm6aSq
l6u8ydw10ljv+qUzrHIAy7e+vP83+SPt/Ncf6v/98P79Gv9v+W37f7cfPkD/7/v/8f/+t/j/8/zj
v332BPu3+v8/2H24e7/g/78H6f/j//8/4/+PXoJEEV5A/v2zm/w8ne57zYm3mCY5fvIUUK/XzLwd
TULh1luEVs7JdFJc9eFUliXDGOSI8Zh980n8IT9IdNq/iDd2x1/hgY8Y+GUH/OzG+OLHkxk5e8qz
6snWVv/kzXvk4pKgNbkY4u9gNo9BMDzwx1kTEzaBKadZK55eJvN02vVfH/fRqZEOyo7DI5bHoRWi
cpaf3r05Yk/I2owXyqSykPX46MWHo5P+T0d/5xA52ANu2UV804Qls3/v/oOHjx77xYxv3/WPX/x4
9PLj6yOu1d+107RmIMBhuucfT37sfzyGRAqYEMaP25dMsxg2IpBLnRarh2Eyp3vMPlk/9/vojtBq
kd2BDPdNNBmb3fjoXntPf0Jyg538eeGzfFWoSpUfeaiqv2lMo5rP7AdVlxfEqZpPuEIKHdkikwmv
fzS9fJ1iZIgAu9s6jkYxPyv4SEgFqU06BJ3vg4gPbV2g21vgfwWT0r+M5hQzfHI6jLwxpWxQzJyO
5x+9/bmDVp/8uqUzg2gSISAoJsNx/3CMAbxPYck8fXYNY4+GjBj/3d9ttf1nh0/n0GD9bg/eHT4d
nEfTaTw+fEq3IYe/KMXb0x1+sfUUNW7q8wlIwG8iELOvvWD38ePHoUr2VCHvHpJpytMd/fz0DG/+
kux9PJ9Er5PpxYFENTxECPzOzk6et3f399uP95/uYFKocQypDs/zfJbBZ1IFtpBZtfJLicQOgnhz
Qs14ukOJn+5QK93GHiMvQtiIciPRQmajNuIVODRi/+Hu40dtaWBlZS8XU5ip94hycHKVesFee+/e
pqNzmPNIPHi8v7t/r1jLjp6iHZi/QwrS8/bo5IfXr/6GGgD/Cnjnp1yV+CnH5/FNH6F+P+XY0T41
An5TkCH1JMlIh9GHRl3Fw09T5+bThz48aO7uNvf2PuU/JOMJ7A1H0zOgjvPwU777KX83Hnr4/lOO
j3WZH1dkhgKP6Zj7mfl38R0e5u6SHdhb0y0CFnxyNt2skJOfCw14TgGj1N+OiuG0x+XAalQztP30
fO/w5N17RCGm+FbZ0x1485TC+8KfOfwP5jvy4CAxOvCZZpjSm8CRd3yPWM2Bf+0fcnysd1OgoQgI
AvPtQAHbutnbq8uDXXpHlYKE6hYD/1Cb7OJM22EEsKfS+kLxSGjc2kOKoyVN3A41p/wBdn3yMzY+
x0Z1Cg8IMQlnZIqUgHIDh5uJptkV4gozHHbkUQNJPaoRL/r9BHbFfj9A/+dSqGQ6Yi5meHprWSmL
DgmYl81f2CzAv7BqoPChXHohiGjHDaqJkVIPyF9/aPiaXxnB4pbxcrVJTcfrClTAg/b+skfmN/bH
3rK+KmZPG9dTLlxqfnx///EDjJzHfo6+5qD+slw9n1MzNPVEm4xoPjiX0LAFZcA/KSorh2nloEe9
ovrhn9QXs6T9Tp3Zwq1fbvbuLnaILLo6TilkQGhFFe3IkuYQkXafnHZYrOmODdmzG2IXU92S+832
/aqWVFVhJVGfFcKRouY+zcW339rWp0ZRJHdzfZVaNAwwKQIhjCGT0YYQ91q/p4yPF/PxgY+bMWxQ
+KUD57V2GzpEYDGizaDfzSweQNP8unLZ/q7rR7ME1hgLpfiORFnJW5N1Hg0jcnmoaBR/6zx89PCR
aRW/VKU2vHma5v1ROsZw4ki8wLcm/qYes/9cROMkv9HgBf6PL00njdWAUqwKMfgXydC3FtNP/EgA
rPB4nrJBG44fGTNJFvrZ4O/6/cqm+rMEoYh8PAxgTtc+Cj7cX52dYXQwaBvmUc3FkhzEcXknmEHu
y/h6lsDbfoTltJdLF3ZHbwHHSIgneGgM1FGshY8vIg10Q+wWdRI8dVk/ng7mN7M8HkLhyLLyfjQd
9idRdkH23+ORzeetuzJeDJW4QBbbZ0BwArAR49qjk5NXb/9y3P/h1eujhge1p6jlO/AX+aj5yA9b
pOwr7Bt4dTDP36b5q2lQsSAaWM2qLDJzeJ4lfS5Bhoc2bXV3cWHCPPcqy3mlmn/09kX//YejH179
rb7SI6TnwNYe17AAWLI0yT0h06plzhYBp5rLMOqvU/qKRkDq9XVzWW+eH/90x5KAt7DrjuE5dOd2
x8mjaRkuJrMMawnDLZdQmRSFXkF6mKGpTp8JbXPyrBpD52vtOAEvZF4q/JBQi4RLW6bm8zMLlgQj
FgI/k3rQnOJ0xdhy5t9JJLWlVhF5Q7jZ5zeKRqVROSjFCVRY3HeZrrF1haU2VrJXcZIYy3yyhssl
XiQefPtwqpsjdfn8o8PRNiSwwtItRZv/dKtMf7DwrtjJGsnKwjKCz2N0tSAENfqVDOE0sWc75yEc
oL4v68oNNZHV3v2OTUlojOfDAccG+jIjGNaxJ3+44CCZsSem3LPapK5Hooe+PtnKDHgl9eOPnTdv
alPZPM+ab2dyQzbI05sVTd2GuxXt4nA8L9LQxELfARkYxD+d8sPxcUMFzVjR5i76MYm7QgM9kjAY
gPxMxKPhWglXlsHBZFXo1G7gG1UOuk8/fvwYRVd9ZBFlYMMLfFezgW4y7b17DcEJZZVFaO9K5+u6
zO5J9T0OsnNyA9CdVs+X1EVskzmYNDw+/JTYsooYhVCx8IjqDpIclKKkOFNu/A5uuI46lV0GonLR
UwY/zsbpKeEF+jErBlbOo5lGM0lQKZqBFs4s9sHBGlk4E48+v4kYDqt2AdmaELxVr2orVm+1Jr/c
sC003Zs1ZcVI5Zc0UKxswVFxZ9sK0VTk4hsV73bEKs0Z0JDaoHUw2Bd+wIXRC79wnbxOqEqlUil3
fJYMLvqnbJDv9FsCO6iTqX0wfYebYdWRFNmAOhyXuIeU5BxxHSZSU9x+cx9PuCu4shoH3ZU5ouFU
ciiZB+PMtVdN0xmyp4qS1Xjs2714C/J/dfvvt7Wu4G7wSqsaX5xCK1RQ/2qOh8ghcarZOMIdtjCt
dGCBbtAmGZOl/H1dNh7idLeeq9AxOGttCgiWDDNOg6PHVJHwT+D90Mtl1bTrAr93C9wtF7hXXYDI
PTNobjqlQy//6hhMLf8aau/VcONyNKUN9k29KZbYLTR8r7SQBukE9qmcFGXoOZnRHAxBIprFpW2d
0RO1RrMgR5ScALqqIwQmZ7hzBZFQ+GBrI66CVKwpzdpEwkZdoo8So+jknNyYNy4dh/LgQXs/rJsj
NX4MLihm2r9rmqA2GJXdar6KBjUEQETCHzsxplPSHvuEUFUNzWfLp6jLru3ABhLMBqIM1cHCi/Ar
UrEWaQ/t35KBeFB8DqG5UzG3C5SIhbxQfRpTTV2fpnS/9Wh399Fj7x+L6QUGLtRT3l4rlRrx05ZE
LwuSKE3nKlmUGsXypJI6BYW+SiA1CRsetTxcQSHO3FfyXTpLwWkRDmTxoEKntOEMEOKBVfsHjHCS
6R3ICnVS0I6bSTPtUZOGh9gOn2HxKjS+TMat+DpCOt3hoHXRDh3ydk6LM6ew77E0ZLGoRgE2jFcX
F1cKCn/1IdaCObQx4ovnWjpVYtkHVg1sXyCpLIRuG68fUglUv3OLclH2enFHrHAkvsBGXG7V+wFj
eiuRaCXHaAYiRz321d3wqKdh+TZWFqCPPw+s/5ZFZAxKSrphO6yt31BuxAeELAFnWUGjEPNB9Ui6
3eygSxpmi/hPTT2v8BZt7z6W6aobeEoObqvVDhY+sCnrBzh/ex9IoU4Ax4znjLSqCjWu7QeCT+J0
JHQMy6XUo8ksLxVl2X2alHTpSCntjpD/10GJAztaj6jhnULrGt6w4cUF1YjG2+gWYTVEn5INInJZ
8E/Ts4WNiqd29dtIuRN2tQCEd3cNS8DaxZu8QTndfXwfl9/T9mBfB62GhiwB8g5GCLBAliikfKXs
XRufD+plO5QDY5KygtFDgVWaPrRIeX3cf//66G/9k3c/Hb3115WhrnAqSvnw/OXzDx9WlSPaWZAZ
eWFAiXfV4laMhCkCJh5RRLGdDmXwdT3+stAbROtWc5a+VeSEa0uICMMBp5dr5Bgms4LswkCca3Ly
UlqTEzqQKdLIolHct+mDjQNMHzMZILvfNV2WKYbSuw53E5lHramN5LnKUphw+mg1pbxfVx21uQzN
/3pdm//1Gg6/qzk7ShklvgdlEf5i38IRghI5TsMKclSsDosty5/VM0L2FL9jQljyFN6p5oKYJU4F
sRlrFGfj2oaoTce0QL/Bcp3JWqHTm42dpYWbGXTyZjqAvY/3M1HtyZJrmMvQ0oE5mWJAHZjEYUyH
NPaYustdoAGTRDQ9vmjE4ljjzeX7RR7cr+K/tpNrQal2Zy60GSOTJlCn1S1pNZ/PSiOHbhtobPjP
RYoDc8cxW33/QyOXb2ffBNehGTuozRo2rj7IascsviaDS2drOdiGYj992uait328lb0s9Sy66iMB
E0GcRkMU6UunKUL/FKniQ0RaSQVmSU9aOMKSSDbSInnHU1I4vUNbxIIE/mlKqASwt/vLFfxJhoIY
STzvA78O0otQIA1w1u67IXWgLxRMVzV7faObXvRp2vTgSFATj0GKek3BvGC64/lpej2kt3Z51ukD
un0NxRWOLjVnnkofzgJItd196GFxNhnDGqcSke/iuULw25xcN12zsnDS8ZBXDVLxtSHfKkztEpg2
u9fTiUeVE96tBGsQaTfRRtaMd+YG15ESz+Jpf5jMCblfV7vqsh0KwWGsLMyYqDccNGf0T82JNXp/
9trpw4cP4XSZPmi3CyffcggghXqVw9FaNZMnsyVIkRwICM3AR+eFoKfnPF4Boxi2vd2HymXo09Rf
v7gcoqFdhWASGwgwYooKS5PkYBaj3r1pb8FNdfhpNvEkvlIK2Xg8VJ040mxaohyAqaJS9fXC0wYk
U6ocGKlDMyodXq2NNdRPyeJBsM4E5qzIZK0oUmVSrYgjtZ6IbFLnSpskwTGJ1tORkWjQfANE8xeW
8ITKZy0m4sNzAajp+n8jQfGNYHoFZJL66mUWYjKQYp2LDzGE9z8j/MId/9vdRaNC9Fv6hQ4VqK2H
Llvq5s1g6YwyWHd/1W2sLhUXUhdtLWEIenIc98P1q3F1G+jyhYruiY7PuoIH+XBDrYzl7brxHjFN
r6rcytF2/0GDjDmB2+22XU2obSehzBFdmIODBxxCKTuwbY3IcXhtbY+xspbxaV+lW8b4vabb7N1L
yBRhY22n7mM9d+tVW/eq/aDTRk76qLO/knR+VwsfcUQpy2efqnX99DmgZJR7bTRSQeCQoh9+HM3H
N+vH/f7vGHeqQnUL/60zqlGoHGWYlYqry/qxqxLqJSZu1lexr0l4wlAsmQRxusO6oIAtWlD+Czz5
HPFN7hRsIdHcK9hSLwqtuoDvo2G9ns9V2GHNDczdqz6r2SOowXTrrTtLkaygZI29dSsQUh3LXEK0
cCjlmGtPDi5j3X2WYvCtugiW+1V1oXGpn5aW/JDOkzN18djgJ8QCKIfuahTjJBhEd6QH9Kzsl6J8
dbaqYMCUZh8EXpyhCkN3CtJecYMhkTe9YXo1rQ4Tv2pwSQ1UZ0IgIywX5ivGbqt0fyKB7g6cQSiJ
4TJsiLrLrnZ5Wwe8a3gzkA8O7ksICayo4wVtOwDjClRyDvdI65bADHKS6qxDQgH8vKLxjYpm1pBG
/dFBA4HXi4pOjCtccxJJaUU+5n1ORr2Yehp2Xi3zImlUF1QZUaKL0TV6zp5brbrcSFqsVmyCyHtH
zSaukLJG8+HDXmjDThTCXXloDGwxo9VxKSusFRXGfbe5q2FxaeT43seyq0e3V7yflHtK41hFsis7
UXGoDeMiS97bTyRuema8u9lX54/ysWLXLoKQupN/lcmscXw5LccF5uRhuNJLiWxmdmZzmMAh6m6K
nkrVrj0qfV+ZqojOkwxZ1DeyKnq0XL8tVJT34/fvgAVWlLf76PHjzyvyZHGaeCc/l4t8uL+s8SSD
ZTMXN0FSadW5k1E62+vp0cNHts/YIIlRNPshYQX5sqEsx+7vW8lOzufJGFFP1nmWKbKsn6w8zUFI
nUVn1KpdOiOWPLPsLed5jTvWvVrbtw3+qzKP+77e76vkgaacZWQZ0ZIoLIbCeofFtf5wBKvwY0k3
jnxgRKYZWQunGrklc6YXz1/8eIRqIIIuUtw1ySpTEKZRtxxzdWRPYMA+XjgS/7hq+mGFTjDFDRAI
L64KIq3rg7Nu8bC5Ul9N/IKMNwx75FzlRC1U3xGDFqng24jsGGD779No9UkHG8K8nM/Tq0CiTQd+
OhrRXUFJKAc2fpkMYhSXSRRHEp7DMlxrnqr5c8sqIlANbUjHcWsDjoHnZmQS+Hh9XTqM4/lDFcdX
HVSiilSHJXRs7sGmkY/u0VzBihpcSCin89OJv1x+wUZzJVhsGH6BYmmBpIspCFzdttIjFE2Ek3GO
nsR9xVH6vKxKMzLnsN1SJXZ/ahi+ct9TpZFls+KIcNpj5jdi5tdAmChmcyLbkhJEuEC7rDPyobP9
eZRzrBf/IZ27UrbTkNfLotGXHiMl91vjwzHKRADfbf8uc0nbAaQ7oFQDBlCWNcQ7O6LHwRzQlqJ5
t4hMaAm3u/KWsOvjMmb8177eqOm+UD7JYPOb2TyZIPawzWNbZzlKZytYOGS8TPF+AZ0IzlQGfI1j
3T+94atI3NVwb7uP1mc0YcK2G97DFp4KnEKGcTbwv4hB2IoJJVmHZpWH4cCfivrMmeWiauyqP8K5
6WNEJ7xv1fJW2f9hReXOkshBwLDXA1TiEwDODS2E3XuOQdr9FZSHkWWg8rDOltvYOXwkdSxJtMkU
Dg8gkxeMHjQtVth7/h66Rfl7t1d70VtHheSNVDAzPo9giYPAjfcTcYZQLP38HE4sN8C+klHJLcVg
J3zPoDgF6M6CNK3++1+srYHz0Hk6dMEBoSWiRgnCWu92Uq7cocT/L3vXutxEkqX/11NkC09bEipd
jKEHOTQTwgjwtG0ctqGbaAi5JJWsWiSVtqpkW2BHdOwzdOyv/b0PsY/TT7LnO3myLrrZMA27E425
WKrKe55bnjyXvguEnYvYHF50teY4zhHAl5xLek3Nb07Gj9tYEsxeKygkWFD5RK9mi12Re/lc6J2P
3R7gOnUQ9Ye9dqfEv2YZcH9y/PKnk9ZxKfVIdkTbZVqL6ClVxDpUhr+kXKadRMQQDhYvFqfCTC1T
faXZ+M/GHvtxYU2+oE9E6JGT4W8jnQZrhT3w8juvaZQ1db6l/MKml+CXJuOQ/gvvVjaS0AUJ260E
n+oqtfWfQCBWik1TwmnZxBUhsj+B2OOeqjuqLwmD+RU2CtQK+I3F6fdzDO357qjsmvCahdsUVndG
GKiuUsh2V5/buf1NGjc12npR81kBTTx4zKJoe9qbNYZzd2x4brGNne6cnFarreprXo79lM7SIuai
7HhTyOaPuN1b2ZjTamW+ge+ULn/1ULRt4k1htXfxu/WseypuJ+zVy60CG9NpOBYcibPXKGl8DNxz
Nr3jgHihk1vftZS+Q3/meC1E6Y43j13ff++5YTu6WrgKp0ccouueOnSjsOtMXPXi9PRI7XIVuOq4
b8dlOV3AAeVtdHr8qvU2qpgPUITrn7eRqJ32em+ji/lQVXx4uPciiiYvkSbk8vIy2+yz5v5Jut0q
B+CaBm660a1ljRqHg7nhSYPUDrvWv40+vB0TJ37vYo/HbsZMA+cpw6W1P016zegfTC1Sw13vSgnP
E313we4mA5kzf5Xo9zoaCUnjyVmme4s7dLwOuZLJsZmsvfgcZ9ZLYuvLWXPRnYxEQYm1Fq7w4csd
DZ3ZghtYbmkkOb4/oWKjuNgBohXujfu+9hjWscfw+fEPf1mnzzYbkRkgQoWUFrzC17uAF9bt0tJe
tDlqHCmtVletCd8Z1HO69xPtKrx8RY0GJbxVhWI6j4ltUjWXmyebcyRjXd2PHTpxFD6r7maibRGG
XVdLLOxubjYLhbuaY2ZootNzJhEflalSqreBB0o3m+8u5GhOzqw86PhUFFhXYbDiiwsdb4oGk7iw
9FI4bPpaY8dpui0pXBJhMCsD15gFSRddEtIbFoORDbchD7Hp+WolCyB0auNjTVvGuXDCHaYnsfv0
qP3qeD+5ss4+B2/JrQvDPnfrZqrHR6vCXQREU0s4ziqjydTY8rcIaIvToGkbxtaceJ+pMdayKLXW
xMmsLCTOc8fRihBL835y2a0auM4wGuhITm7k3K4U5e41da/oyh9yhTIi8/ySk4imoCTNcrstX9vt
QjYKR7oJZ+JVdMBdbmNlXJF59yzj+NaGp1t4F5gepfC0zaC7plaiZxzFXkntBLPnV1H2uh3QQYeY
KUn0n7aQUr+SK5QlFXXX7xFH265uFz6xiXIZf92oW4F9zmXvs5qECl42R45yYQWSfQUgtbbFINng
pY3oda2I2CExnUjijdwr1q2ulcGqGdHr30m0WWffHQhUdlkdTTBZW2fgnxYn+EI71ma0Tk72Xh7q
OGTGNHTxkkGwLID/8zIvCAkrNQ/7puIa+P8nA3RxRTkixHkJxZ8QkTybR3uf6pu4vPHkbjxLstMg
MV2Yt0DA+rhXQRbitmD0prd3jWmFbH/c07slI/1qYdlWBnWCJPMFl2q7Wr19iSaBT6xytISwTQIX
EYlNsnc5K89L0UtxXqqaUQvIHX0+rK0avTFKW0nMM92ZWuL3sDhl7fjS1gHH2ybj5qLJ3rKcL9nD
uExZ4tN8yqTf3WJOR2OkDlJRChfoinaF0XMh2oJw+KuGeVtny7dXd6BXyewxdXcHeizZ/zL0+Iv1
sXAH40xJDJrbz2Y5Dr5fMl+OmhzCnVoigYGtNy7vJoUu4c1zhH4OQWuFT2jKsPmLcbc8iGBB9U81
l0hw8wR2LjGRpAMgAfXRdjYDGl/R6hQS3geHLU1gcOGEXlchVL6uU+482uYQniSg6zWt04ISYLr8
rHDzuctZUjQHXE02BusmsVRET+07C9SZjc9ZluXB3goqjnabr6Pa7REujdpikRML73hKZOAz8n9o
4lX5ojlGPiP/z1bth2/5f77Gj+y//mUbt6zBV8z/U93e3no0n//nwcPqt/w/X+Pn3neVjjeuhAPr
nsrmAdKhUJQGCWXbCo54kTtG5p5s4jJcwTuwbSHA2VE9nxPDuT0vUvnAtU01f0yNcLjZQpk6O56O
Q1zeIzkQ9JkaAiM6HwswcjJKomtuYO74ld+XUW2GCncIcca08tzY6WWIVqkfU6aO1NLsSxiqcqZ0
JeV8p/JIbCcOcUZXw47VrEA2+Vl0uu1o4IUKyd1QIaS+ZMl8GP5MaNzSKEx1wb7Y1HZAJ7TzgUo7
QJbMN+IkQdRxnSS7IzCSRKxzrNgd0yTtNjY+ihPn7svDZ3vPYTJXtyval/PGOm3kNnYr2SXIWVME
L1bVH36wRu97Hu33ROU2TnPq+hqOepGqWb8oe0zPPr6gtuv2TU69U99/r1Kl8SKntv5W6bkXlfF0
OLR+bBAXi00MOVFUht6UJzOV/pgUSL1JngC2mO/RUPrUYV/G8FH92Njo76gOnY3f76gbCz6eZrw/
ohDNgorkkSJBVZR9RSNU9sih3xPa4W0qSTxWJV2nJqGumcGjMZJsiCFTux+k3R3AmD4zu92Br3K/
6I18l2oqCUqG2JWAGG8EWzr1t++3UjXZbF5V6TEteyXjHisZcnkT+p519IZm0vVHI8CIfRHn56I5
LjwtWHPj0hBaVxs/qrwuQp+P3hRyUtDrDV21wWmK1f2/hIWl44kCZ6I251qGo8QEKugdPdbqpjpt
HR+ovcNTS2e3rMf7F/nT7kClGo4BP2dy+8oWn6aRM7viLEAdPz9ppI76hO4DdzjkAF5KtMCNk92t
au0BXl6yeTsRosk0IDGfaILr0EA452eoJOyXcs4dEBymSkTW/EtGk4zJrIPNpF0gTJ0fYyGeZWKZ
E7pUzOGLx0VH3mvbjuNomAfe+ZhOQnFGyLAgM93AL4WmdmiZQ6eb+Pyks9oGo2Wrl5zeeOew9KBI
t+12ttYcJLHXnSRn5cEl5fNWVm2/dGdq1cc13pmEt/CyTyaw3RifD10bESpoVzYlIMRh86DVuEBg
gU2+Xww5Isu84XEGfODbbEBHlTOPd+bWSj8jLMtsYI/e5yXLGaN+IU0Y7zDNrepfH82lbXfpdEKY
l9OkxAahx/9EahgIbE2uGV74A4h2yh1f8WrHbRb0zqVZBkjx98QjEi2Q12tsfJeYJTJSvveIxNlV
ap5eZ6g3c/I1mLqjwqHrTtRDYkPsorbx3U4WDPmpbpjWudvY+PsKCMWqz8EZu/tvBN0/ADyNyxYP
IejqKrLFC1PQvOPPI/+Z8/z/s/Pf9tbWt/Pf19z/p8jeHCAYyZfZ/zXnvwcP8S5z/qvx/n87/32F
859q/JE/dEyZO4qZDJ4s9dbVLh1TRt50BCnMURdeEE2dIR3SAtcdl7RbIgk/kEsgLvtoL/FTNF4r
aoY4BFDJqScwBlh/JMXZiX5s9fNFv6Pqjx+r++qqVrugweUfPq5WCwrhAkTsoKMaCWMhie2vD3fp
mHnpdkKgBomDPp0gTVPy2OvPiEPTF11e5R9V/0rtpZqbBP6V5/JhVMrAPU1H/TGNUUskSD7e2nqA
mvEKPXUvTn04vNa2fihX6U+tTmW2VD4ZqkPiLLu78YFRLjULaBeWMzgvU1mSPiE5hZBxOdELmGGd
xabUrOHazsPkrcFzhEFGHj7J6MvLKLae7SfNk1Z776D5vMWtemMYkmIMYugCuUflbZtvOWwnOOcz
/12PsH80UJKotGTkjZ7b8ZxxvUPLRhMc2eHQG1nPjl8eqI2Pi8VvLG6neXTUft06xpVso1amP9Z+
80lrX/nBeRn3trHWIiwzyJfZ5Gk+17tgRU69tYzf/4rq8CYJPDbJbeRi2LgvwLSAMMuwJZ/pu3CH
TuPUsBsfU/O9uUNNR+9wI7d2h3OW1Tp8rZ62nuw1D9u05IenrcOnjbE/5lAjDh2PLlzr+NUhAWdk
nxP26Ugk6J8O/OahYLmygYVj32C9DUfm0ciFdZAZcNes3BWIgKD/2Mf/KVzWmGhO1KZunyYZ0vp1
3IDvF+RBz/0352JK8nmA9NZ21w0ir8+JbUIZJ6TcoK8qF05QoeoVGrfcKRWlxJCE/pBKTMOgEg6c
wK3wmOLrlcU33rjnXvE7y9p9efRGn76IzOmiQ5rBkFV6k2FowMzmMrye3cHI7ymIY7eX13u0d3K0
33zTAN2EhqdRiUaTCnLSqaPjl7BJgH5JP5VEROpk97jVIvR48OjRFRHYq61ti+84asTta3X+33rR
au6fvth90dr9kTbPRJhpPKiG9FXCMDQe4QsPxp64gef35H3gRoge2dB7tHvwVP2Sk13jsFxdfeGp
U30HQ1r7WMHnhGq6o6ZlesxmFptic5clshVc41UEDTbjuBCN7ULuHS3L6fGbo5d7h6fU7W2rSOX/
FeQ/A0VfSv5fJ/9t16rz8h/9fJP//m/1/0ZwS9Tw7jgKZhOfcLWsjl3t2Z2IK14fYpnqDiEzePTm
kkiVf/kJmuuQSLo9TamijxobH1NEpm6nqcyNtS9Uh1Bu6J+H1oIuOrdxhP/2c4oLln+u1ezp2LvK
KKl/amzktfJg46MmXHU7RbmI6V2r7pRG1rtSdr9WsF58UoWtgqWVHTKEx49psN33ViyM2lr4VdXV
7RFvw7ZQoag7UbbThSJkvwJWltH0eI3qjuh1flHfKdudm3eFetcq81/UhqdskpwfVqEZ6/miCamW
t3aURxPMe/drhYIodO6ROKm07BqGUKLWDQcl4Y9FR5b3WKIU4ZEJ+phE+zkpsiQ3J1rsJJGlHxB8
QVJl4RpUGhb7XAJy9as9RTP0xmVLerR7Xgh9qV67oN9hIg85nhaZWDHiltjMMKGz9yeXyqYmAVlj
/6rnQEjBR29y8UhWkdvNrOOCdD/PhRXk/JRczt1za0nVTItasDjdPbL3905I1gGTeVDqY0ECdxqS
IN8L8Lo+J+tzm1w505zWwLPurrpE3y66MMHgd0owBqp+ld/I9/rKHmjkyF50OJfv1ebhcaOx9XES
0A6qjRrM0HMLCvx7Wt4KaS87/lVdjguGTgwcnJ8UouJysohw4kAMhbutM3E63tCLcCSC7Gqoh7nQ
0w3uSCfZZvMkHtpI31uCWj7bVo9IyMTtlVSsQOVEvwUAKFqRhstWRhZMT0J/6SNzjuhi6atY3sYc
Xet1bVs0u/T+gmBtZE9DgNXbWBlp2wZTbLZpanTYHMW2sSY2jKGoiaDBW5CuheAXEZrtTM8J6M9t
AHeDIWHJSwCNG4aNGGaSQvreAjGiSCZubBY3M91oykyNhx6fK6qlavI09D7QcWXjp9LGi1wsfY2c
K29EL3qZdswy9F0nQqi5xmngjEOEnysdwH/1GObIQaog3M7P2UTVFnqAg0rSpNOhGvXO0Bm/16Bv
tmpBoW3UtSnVbwzuMUsCYrg9BDbiWcghaSvMpXS/W382jW/2p9xjxZ++cPqC+t818l+1tmD/Ud2u
fdP/fZWfYrHSbk9mHNmw3bboa7FMX63yOfHjYnnUs/b3dluHJy1rtYLNMocIS27s/7TY9K/3c9xq
Pj1o0T5/4fuf1fj/8MGD7UcL9n8Pvp3/vpL+P4PXlgWFei9UxeIRPU/lcwqTrFNa2xznZg4hw4+0
QzfEX5hYFYta0A9ZCae9Pvl4SMx2M2JZL/KJ2uikKpUTTudTLEJGLBZfQu/iuvT8H+5wOOOPxWJZ
7UV0ACEBjYro612qwEFcVg/ybRE5W0hQCrUxl2OFIwiPxeK5MyFpDxQMJxE0fyqHkgFVHMoRROI2
mOvkIckvnCQ9ZGW5nlbkK16rZEFSc7dOMHpjCRbyJJxh6CuOyAsrMVunwDRCesjWYNK72H9wcxID
KX00KluWaa6jty21H8Xioiq4WKyT3EyE26dnQzwpIV+LqlVlzLhY4d05mKl9D6Zr4r+Jt9aEFoOE
e5ICdQKXWVk9o/Xn01yX3ZyUzB9bDb005C1zWcOpgxPvTePfxHPgKTuYG52FaQeCnosbBX0rmZwB
QpWnHSrJdpRMG4WSUQXLLcTIGTvIct+ZsXEPerdNI72SNXLHU7sXeBfuOK5I54uz1SzurKDhIylN
BwueijnwhrANmTjIoTHGTM60YGXD/Nw0hYZKFqLhdQd0CggHHZ9myiM+Hzne0NaBHmzYTvpYGa04
uU1vYp2dnVka/xj51O+//Yq///k/cyodQHfyTmCagU7lE9uS0gqEKizWTR4AAyyVP0XAjxJHZiqR
iP37b//B+Yc5jaoAJ6GLCaOfCeGj7Uy9ccoaNHX4k7ZSIyMZPpVyCMHZucQf9sOtxZOn3v5BrOIn
4HhJ3v9XdvppipgnHKJR39cvXkBbzkliCrf1+Rtak1RTFaXpIvXNzXDK0XK5XOBycd8xuaQKCcGM
SQ6TSCFVMEaUFRYMZtix7t1TPw1mZlcnwykho0oopGXJG2eI8/XMUJvUbmgSFdNepkB7DAUaFvbj
7DIldfD0CWgLV8HEmCiydiVMLTjTa160krARSR+QorsZ9iFUd+ARXXUuDWIlRDAd+3cOMXq+GxJf
sgK351Otmb45dSJNrpl70LcMF6hb1rV67rAOS55f0yLi+iiLc6h9bV3bts3/qNZh+pZOyK/KQ2X6
jKD5iFN/I/wna7YunVi7UaAeBOShL+n3va7nDKUFxLUnihgDqZr4k+nQCSoR0t2gJ1gkCyMopXvK
u1e4XCGiSDSqgLES76AxMi4jpD4Ypo6yLxPdKj8sV4n5XksZIfrsS8YpCmM8YGtqcxvnCEURgtBb
uLbn4mC/9I521wBdmBAMDO6Yr70Bw1msKxGZhPZPjLy9iMbX7AlTTAENajJ6boYxCKZQdDM9ftmu
ZRJJgmAYknycA1GCDc3/81h8PUgHuNUd+ATT3KFe8TfNg31WoAr7J64CgGBBibYmAHAxzy8tlxmY
zRlxARiPpZhFyO3MLcZ8/NoiseuNjs8E+cl1aYWEbIM8aITU+6pv0LS5hV4V08ziJnMIJEF8AdKS
OgJYWa9JbPFL6sV0OC2p5oS2XJ2+vq8ZNS5PjU28jKqsdrWzq3mQdhMQoIQQ4IjPl5vwX35rGVmE
TUzMneTADVxNIQgj6XmxqJuK50GLgV/g804kMAOD0b4PXZpQAMg1qM9Mn7bQMpJVmYmoDu8VgjTo
j7RtL1icZGCnPTS9sQwJCs/gASADzKboRIpeZMEcbIC3jWplsedazdCGLn/khGFdcQg/LE9cyY9l
Ml1OFgumLnEPxrkNRAmCDpEaDF+0odr5YeKEkb7nOTNhRIIwZLcCpEQjNnWmXh3vl1WTyGkIK1Lu
Hjo/yJoEKB6RhE1gpM8YkJASoSSlNGrPEZGVcz9keI7FWN1o82iPZZ98n6RLkuQILC9gTbCSRhEl
cfUthQGfGNh6erAgSDxKQm1NaEvKUFr6BJ8Q6qEn/LqiK/Dirho5k5pEoAFJXz3JmAnQHC9JMhzO
1OnJ65I6H/odYgmIbcVy8xRXdgTSmhyNsJ6atvJ4aE/ZpBldLzAOGvQy1rFyUMXiq7HhSYRLtOY7
1OEMqzQ+d/n4hUCERGO4FeoyxYNumXCx2ErxKGqdjajCbuBM3B2N/kTzVQc3ayH2yh9h9QHcbhiC
h7HHu+7Vu6I3YCZ5LZqImPL6aaewdnP2kj2v6K2s0KI4AQRCfsdCB0rH8oDG7gvPSfyWtCuQviu7
Vi85LWxJPfeHdOJRz2n7QM1bo9GMfj1pPjttltSuQ+SQvp5MCT7H4N4nzefIAMGiypl78fuv/31G
M+JRJoKW4JKRtgT47j42U3HMKAVMBx69d2c76thna/1TLLMv1mcH1EaXWK/XNXgVgKNO4fYqHjBE
e0yjGOoJQZQbxLx4jsylhvr7r7/JHuwSlBKDkTfiQ6+Z56dMjWgSs0ZTRYQtAokzdpPX23pWUmec
58FEgT0TdMZIUkPg42xaFl4Y+qnHniVaCGC5u67OdEpgdHLOu49PHacfOfjQ5T3HJ5dgAb9jkRFf
MEozPD0qMPYWvFm0ygJkW1IB9UiK7bOAgJRANEfGFeTlQC6hGZBS4yjyekUx89MKCmx7sTiXzoIQ
UG5xLYgWNA1Y42B7WWgHPuLKRR+ZJQ+RZLmV08e+Pgo6HW5IHqbEFGGnCwoMy0KTxeLCGxqSTJx3
KkxkEMmpUELUMh0a/D5h+7TjpWQReuk6XSIe9GE4BXl8LfKKxSKMEhHmqReO3Rnqg6X676dqd4CN
GiJUHJDz3AexgTBZgvRC3dAHncgWQHcJKYSnfDKY9npwXHxGLOnC5f06R5oZqzlyPrCN2RBiMBjw
GBqmZBhlxfuspQiPCV5MnNkEM235yYGG9EbogL0aL2E+Zdbd4hjEvD/j5Hqeb0K5LQYJHQ041nld
kkjGJ6B9E8aRDwPSqG5whVDDbO5SAWYu/re9b1tuYzuyfMdXVKgjRgC7CJC6nWPIdgxFUhJaFMkm
qXPscTgEkCiSsIhLowBJdJzniZiYt/mC+YP5J3/J5FqZufeuAqijnnG3XwA7bBGo2rVrX3LnZeXK
AZYjF9dxBsJoCmBAVCF5w4n0GOfxl217NOwcruh4Ys2La9GkS7U1vYtbW8bCPJS1wTeV19AYp/6b
x4aNmy/hpt3DKmGqEBN3SD6Hl2GV0n8GmHA5bZnUHXzmapzK1DVRreubb0Q59FLzZKGnh37c0gc2
0rdUTcNVieBoiuewt6vn2O3o5hYIt5KIRHV3ikEyGY2X4wwM5aoP2CGojKLqBay31TVS8TwD26g8
XoRDHppSVT+vNA0bHfLVe6xnube5Xl/hZS9prJA5MmzyNVbsaHGPhXJZqIuvpEZJcSXHUKJHqCJp
WsvakV+v08ht5vGUQz09g4w5yp7kBgmOGGMYTqbE3g+6iQIRXLCt+Dy9oa5qqjVLRE+66USGeVno
1+hwJ9pwD3ZrXbsuUuHLMOGoi844hciXbG4BrEgDhkPvn4ShWXH9xk7Iv4r2TXtFzMmBtK2ehOsl
8Rr0O5dt2Y6HfD7fFYmXA5I2izbK00aEtR0zboi02dC+Oa4p0qQR2WZf5ATTnVfRuZ0vt6XvQjWh
ckBDPMaYBCYtmjecnAbSNpHZCIiNOmxlM6lRODX9QtZtxf+kvTy3JSUKJvpIieTlC+TLdG2DJqRF
cXw3nUI/WM4sbRw8tQrpZ8U5yzkVedL2hVdmf/vv/0t6uQWmzLCO8VB3s94W49yqqTr5pLJf3zIZ
nyfOl/nURze6BAy+A2WPsCyuaqwek0qeK1DVlN2I9/2QKHZms6uhCUEh/eb6QtkvUy95zeMyha+j
1eZPvdNWOJPUqbpqklVHJfN3oQbIhrfwRD2/0D08VkwVKhn/FO/1x9S3qysd9qcMUfRL01nzraSW
GFcyBYgriH6ERdYPfDr9rFmZ2a2tk1kRerC1JbLusrgdWQ/p7DBcXGO3nfFadl2vF0Nw6q6uVDXY
2qoHZRCoe/J6T766ulsOMZTVaVWXGkkOSZtLOBOxXIPyU2kLM06aw57ajSeyYiZhbHOZNVhisj8G
nwuXHB51i/LTUli4Ka6mM9Un7EVkDOWKYnI1v59RaJEtqvG0DV9OQQfOPLgG/a1pKKpfGKOPzTKG
1eQOOkvORxsHAFZBj+SVNP7lZjgJFWdFYdsw1l5uTlDawpxmW+ZcsmmXRkSSfCAUVrdcVNJU21bd
Grq4zOHBco7hY8JqHuCRAKhDu4OeXDv99ZCRZ01ZssKIKzjI0jL5c+lce5SpMMYuo4LPIWqgKe82
Ebv6wq6Qq6PAvtORkudDlpnyydONgUfRveShfjG4uwL9PrW0gbvIPBYcVylW6IBhQmw2fSMNTYiY
VVuF8uuRL1pm5j/Sgcbg1avsYdWADratJ8+pCQq5c1zIYEC4Nfue2WPA4t/pT319tLu4ujgJeepS
SmpyunRXLMFP7WzvGrC2gePKfGEw32u5SEfC1zOAb7KBAVBVzgEMYDs79xQdKqSwuMJwUNSKbUbP
pzcDfwpdU5AfC8jRytBkg2rH2tnK2+IF+mbbpf4tubl/sKeF310o9c0XSlNkLnvnbog42N0o7uAy
W07CjkS5ik8FnRJy2HzCgewzbY95malDceeHnR2NS6UCyty25D4prhesWzG9bmQcveWs1IPKxqK9
+LpAODvhhqkIQKML8JFrBt51eaws75Z6qoOj0DuqavNEbpcZxxtiXic4mkF0p/lxieZI+XX/GOYt
pNEwEU98DbknFWGriiCCGSo4IRGob8gT9UxMt0o4cXQQ9owKFiuaIu7D2RHI/OO2v1wuFlAQ98/P
Ef8WzWc6Nxk1ZTYZ/TKDrC/mwqzo8wf990dwofbdEzBmhdG5dVPeQwPqVtWKjt1BmWj4j0yPfpRJ
z11qyXfu2kRvVenR8Dkg4LIQ/GfXwtEd0DfioR5zkH6YMY/LzhfL6+vUqq/cy6fWFNIAWpDzgsYx
epEGv7qQ/i6tEESCGkhh3YbbMGP12elcIwiTitGSy0bAJqkqInvDz3DYDbuZcfcmuljzX85Pjltb
wTE6gJHLoaYF2jbVLiwZZ/9NDyhdy1gSvo7CgvbdpAsL908Sx+gXESQQJvBXGN3JIDmG5TljaslL
dKQHxYwNW6O2J/gV6rXUlQY9hrFQuDY99qXK7XKizp2T5QLCMg8/m9Cuwo6ACbpOzyFT2IH40Ebp
bIAny4zDKoqjD+UoLHf6OLAo0XUsJ0T91GdiAYnyMb9sW180GA0lyVIKKB8seufRNywJlRswFlT3
ZSgxa5ofsI+uoN4Wv+632vFV0/gTY8VENFUf0F3Rqk2bC6FLuZlNt9WLSrPnrmBwI5k0RkZDXDGJ
rlQUbMZkUL6BFpDaPmyQYiwGSl/6mNjI4frHCznl/MCE0j1tZ6+CaWWmZcQiOJ6gikngvqTHpb6w
trZUH9UikZB+4SXkYVQCaObK78X4EjPAqN1ooc3B9oA6hQ5wIWk7ciKh47yEZ00727+D44MiUPUD
3d4wuGxK/0sIt27pbL6vhH55NBFUbZYYtB89PmQQV4FvzeCp7s/500fpzkcLJ/ezjjy5X/Liyg+t
XCFzFouWhvgIGc+HYHR5RfyXMUIqj1a7dklUVhaD2qiqhFNdFSK9yGcOxuLMPCqQjJ9FbQPUP6wp
nU0z8SsCwNSzstHYi2oIO8TgtmmakCK37CdXNpNKmkx71sUX4Um5XxOWqIb3e8d6Q1wq2Ge8vGKZ
igodg3zcz26UDgvV20nrKS39ZUl5ad4lPAlhtJZbAHEYxSCnhtCo7N1gwN59gQ+x+Iru65j0FChG
SFd52yiXw2nW7jyMS6vXRkjSpzOg3F5ClCD9areVvYYXxm5u/BPeYzkBXo1wiya1pR93fvwhV8My
e0yW1MfuSLwpJoX6Id3Ga3W/o3/b2yFJe/te5ppwowqSrksLdh+ZNXqonZxnzQ+XMiHLzgEz9GVc
x8MXzzqD+fjFs5ZFDHh3BFyI5cPcMR7bNDwMOzgK1+SZFksP99oV+4cxbOHZangG3UZfgYZCEo3q
i4iaQKmztAmwxNPU3ZfdsDAbaGuLR1A4gaBU3IuSOo4LbTLlGMPflt0yWJAgs7TpDHkys5aIzylO
nIiAlP2Dt3BHsbVJO/iNzRHF/tYW7BHTR+FP+lTcx8CNJ9f5ZPJ7NQsu8UBVGLa2oj77GRJ8C54U
MaL0hYbbYusOEaW6OH2/fckYn4U4ohyQdQb3xPn5kS8lZGZpjpZ0yd8QUmI0+Yv6I0Xs0oAh6jTL
EmCP2WHpXGEvRS+Lddh9nBayzO1Ic4EA4V9gr/jU0/y6bzeeAX0yc8YOHCI8FSy2JE/ud0R+Vld8
p5xfyRgYKC7kNo5p0NIsX2K50dxSpgw7Q3iJDugK/WX3M1BWzwA87RkSxTJuL2sLQsHYI0f63QLr
AlZlJbRrN55zO2xtGSA14E4RFildQxeFA4ALhU4NsivGWbd1QBcyjk05PuRov5t+EeXlRdsFFZ0Y
wPYO4NvpJ8nwpWbDp6oY1aipGqkaKucZvBTTk4KkprhRTkzoBFGMSbfT+S36+fsu5FRHbRaF52R/
+tcPvf135xd7Zxft8fDPzcqfLfP01Ueg0fgZT6h/zdhpwBM3xS4+F7tj7+zg41Hv+N3voEX3NfaQ
4IF16Bq6PORLkWYdHcXaYkHVFIBt+7r0+u/3jvfeHB787vFk+li01ZXOcOqpGZJDRg6aRjNAbthq
+7fDKRigf9/noXYld2nvDo7Pdfr0zy+yPvFjllBVKOQuWS+qQOmG0wWXN8DtSC13Xtgir7wSXJNX
AznvjN8yjInKk+FUiU8BpzwLk73ynkYO22/E9cGFy60KMlluSC5GDly9AYu+4NTL6x1BkEC9fYM7
BsIhyxfqCG836hM8mfaDt1jRT7qNk+vOP7w6OHm/1zvuB2+ezw7W7VSd5HigRVOicxyMQPes97lu
2SPjUn551Ts++Lh3cHB2KOZ7yO/su/SeNNbfqiPYzt7Bk0SNmke57PECWPfEg8xedIOwuqKdsNCR
jeAwCk3VTN7KJlM+PUK4oLQF7scyDGjEIDZV/h6LZFmqkOpAP1yIuP5Kn+m4gA5mqQpYF5PpF80A
4XdrXrAhY6MmnaxQQHYtxg1/fhnizqpPSJOKMpUmixhtqg6YZ3qoDNNJvoHqxMlTM2Hg4NOseXlP
nE8HUCGGcqSvl6Se1Ev/WcOlCh5pBdQV7zeEcYbihzzrDNOrbiIk9w9VG7dypNQqtrZ+psUWbAPq
ywxnu3NfleDP07vluOhm/YjiBzqkKnhY3SGlH9XL0P8+DOOVn3TRBwWb37UNulE3+A3ifwkcXWGw
GT5QbBf7E8/o42kG2ykTuxOulJLKSNgrg7IG8ykZUegXk8/9bDxFDkTqsc0DUTNMjQEyCfhmyYjo
XkRuhvM49+G+Fn1lQgQnIwlYifpcBCpdqwgHo9PIRKXjVxIXPINILXijkpabeewPCzHSLaAN5MAA
a5FopcFQFV3Gl/qRTvghotA+WafN+FUsE33ONpocipQ4s4+Toso33U/ZQyFE1lJtm7Es0n5IbQkR
zxQNbTlZVSC05gndfWPlQDmnRjdw9gfu15SLV1NMMvcSPNad1Ylb8s2H3oE9ypH6fOJoYR6pOhqs
eYmpLK6lw4sWFSXZcSEKjzOXBrWuRwrEA0OCtVEbUcPySw+ecJ+jDxQMiF/4uVeRDyJOTyYKI8HA
UxK2s72USdc4PNzFSGiQxSIU6jJUmfxezjrL/jkvFsuZWoE1U0/2H9CtWCSAYfHzpIUbDONrpohb
AnmiW+ZZOF5bDajxsC7QwNMWwVP38k+xyM5ULYBdoxFrpLk8l2dQh8+yF/jnFN37oeXMMRU63B95
7WJZZtlvWtnR9MYTvRjhiVyuzpQeM78qzRxLMwxaioyFyV8o10CadHPQWtU8qFQ0ZEbJbIPPq1b2
ijGHLDvTHsORk31oZR8mPqzZRSu7mN7c3EGW33NbZucY17vrbRTlyLKdVvavS7E5PcVm/6jXILJD
WbotXWRkZ1k1R6QfDec/0XL+cx83jP6KDjdlfZncwxlKyyw3czaPgXZOSk7rI2TMqVllT1B1AQIa
AoWX95nNsA2QjPlPPJKUXGKBP9MF3YHNmTc09XY0eZAAx29To6f0LrD1vv5rOuvrY9IvsSr4T2BH
sj8dcxyORtfF1f0V1AxSgYQF2wrtQlEAwBbaHgYA82MyOq4M5L5Q7shpsgsGo+DlwvZlxo02Z/Ux
AD+xLqj72p3TtXXqt4U1xsnjWd7xiGli69fXYngJPZVVvnOWoBu+O/xj9tPe0YdDNPrTqPgiPxnI
Oj14pnMadY6h4Wk5ibMeXs33fZ+opsVa50BT1MXxbEHBBv0ZxNvQKsvFcDRxGFY6dda2Bu6wgiFv
4Q/4c1huuqcQlMST30pXzYMgLbRv/spnoQOz2zlSKKMjot+e3ZWXg099RyY6JmHC0CNf2p4/L8So
tyVtDfD9uGNSr49JR3X/wlNrDSx9u2sj9BbXTO9g62dNxmwRgM6WkzvAHWC7zJbzGzjdX8LBwNHs
fzjuHYttenQUZ6F0sWHjI62m3/3iBjei5nTKQtYqxU2HXdBvk0wZC6+xZz4dZOOUdiZDtYNOPlzo
i7l3z9SUNF02MaOomA/UTsSO91Wu4g8aJ0WV/sNcJge9M/2bgzwfY/n+fHJ2wD00M7y0on3tRGo8
YNxUdoOe7KrZy7jqXMIHclvcYTC+GvoYdjGWrKJV3xXArR1YNOIXOUAHpM5chaj2UwuMc/L25Pzi
4+nJGUesv0OLbIe/wBvBDU7XV7J/UsJVHaxQ74mN0MPaz5pfKNYBFWXZqm34oek/fpkVsu3uE+yS
GXTX19qeh+zZ3BrPFFakPmo2A8bIM3tCXrdqmaZg4op3QYGVcc5VqNMl7LLVaouQE5VNP+i6QirS
SDn9B4wO9P+r2CtPnr/o9rPh6IYI8X0VXKNFFCJ2KqUPe3/4Xkzz970Ljnfyl1zyRGXj0x+fjfuc
UoZrrgYz9YfZ+3SCqct2L3rvD//byTFfAALjMUD7F4n9SmMrGKqYDCYUcmUESlg+38poPG3vPiWD
7LbzyeJXUZL0AEz24fnh/tnhxfnHV3v77w6PD3R64FPCP6qO1ax5cfq+xaEjFqi863sf9t99OP34
+uTs/Z4OA95C+2OSVoykwSfpehDD/fXiNCIffUmlzhCO7Vq/R+i1XMD1hq++dZ45FOXweO/V0aG+
N6SFjXwA0cUjjGGeCAhUZExZbc2ALWzNoDzpP5uL8ewaoUqPy9txMYwuizqu7Go6u9cxV7BM5XHp
5Hfi19UluY5YmJfvPn/6guviVcqKHVWkcVi8kIlYPDEVL6kAmnvGbcz/9HWbK2SjVIgF/GYB5++k
EZpNBfuHrYiJ02lsbfXGla940tEMksUxmoxUUF8Wiy9FJE0o86D8mWlreRvF1RKQbUT014QvNHax
AvzJYxB9HbebCqrJdBu5ALP56LO8uMiQfnD9PwZcA0eiukk05KIEhWoq65Xv6hY6fF8aGdco96I0
6WdulYg3M1NfCZmlaXkeoSeoLREeIu9sQYfSog6lhx0UoZZAhFR7yZqvi/mkkAGQm3RHBiXlMf0Z
Fii58HCquWdlc1FhYaA9hQsh864Eovh6VNyxRrr5A23ts34KelpxjxDgtd45ogEq9180+/avj/DD
dDO4ZFoVb8hNYTA4PknxJ9LLnRfAfcG2peqmkU8ddhnG0V3Ix6JXUfGT/dEE6qZ5b0ZeAiwzDzU8
05a+BSERe4/Xq1J2QPwp8OBWM4fwDorZ9cpJeFKMow2NHANDjq5roP9VHZIF2NBoEY56oqfpgmkr
S3dO7kw0v8rtjqZrDJqxBk5G+Nk6LvbgmHqAX95XbKSvT3y/FV5NtlTFMwOAFqgWPWZX4VVUxfeB
jdqOr0nvlYY5Uq7FfhIwgCNshTryO3kiGU6qkkTW+B6z8xSQyuGW58UdGEwA22RMV4ZmHH5IB4ui
At2mhxznUTEENCueUSbKSk84AnhRl0s3bkJ3yquwfK0YCNGVBvJITfwoJosVh4DWVK9od5W/LKik
DXAwOqn9J7sWS9iUuDWNuQQv1HA+rAZ+RUmt2oR5kEvW4tqwaIeHneVfTKCWZ81YaoRtdPLsgSKU
wcvTefgZpnDY/lA59kvcwC+NcIoBJLbxW1eZf89ycz46rNurroXayZqcu9CfVQKGFdRa3yr0YW2S
uZxyOHMkzmKGY5Ld3lEPqh7++QqqOcDn6k+yYfuWz78fc1GdXKrwMLoaT8Fbsdpwe7WtMzsBtWxh
8B+vOOqYIbd+vHUnhvG2DZrkc9pWbTp0NxlrixeM5vo8OTzhAlt5UEyqiJqWTWiuMlZl0npwdBNH
Hf0AgP360iOH//SmtvzC4bK9Ra95xVC3cZBXebJDt0DLLN13EwgxVdTUYSYPLhX/SMwRQw+avDWA
1iWzBUVhPrqyIpKj+XB7JoOvAAcRSXnqYiM/S9CbtCGXuEzpgdQfUbMQAUUHdsCNKvgKtDIV6gQO
mBwto8lA1Z3AZ3btD9Dke/V3T6d5QtdhnEADOeD9RBsZStVQJ+msctXXYkMhjIJETZB6tRNKJDre
/XLLPvTruf0bqL8NlBqzGDjAHOuQigUA3jKwF+ClW4awjLmFAWqttAMtHgYsORmUYI/dJXBo687F
+U8AKKb+gMuIieZprQfXeEqVG52lRlB5ndCwYyihPTipg5E5GMZxriedBh7Q07FmP+JEQ9IXxMFY
FSwkShTAWiPYMXXUyPa6WIgqABodDflYazh0sqZB8bjGyalhmFf60DTVxUCvHhnVWBi1lqCiezyy
LQqT/YqTFU13DVxIJQRrAh2qYX+RrABYsGfmabriIGLn6wBwxdLAi+NCMqCzlUnC1GwZgrtKKo5s
BDBUXC00K2MwJEQw4O51+8QUo5hgzegPu5emEBtOK82ABvQ1Zk1j3MKKTi+rruJ2NdX6GqMVDQbu
mzThWezkuzSR2bQx3EZYrA0jDqvoWlGt0O1G7RWdsfVom4ZMewsFEGhSVCVO5zFDPfYWZOwxqPlI
UagQZ2RzhwjH/RY8kfWjytTFfCobrChvRUmVpihSveZpVBIh4K385RaB+g84HDX4ED1TEOZ9M9Qn
y+w3vPdZ1jSjR35uATj7aE3110dyy8B8eGr0V6kXuoCGhYhf1cnWjm/BM2V+lf3tf/zvbOdbfU8C
Fk92dhi2V2w1CdmzMZanigTu0+Lr4GrBMprN/UTfQftIrUtySg3lqkHYkTdlurw2xryLrKN/XPyE
LCfm9N1AreXL7CU5XvoWRHnBC+h5gkEmKUhF6+O6kA9ENioGmfbC9cLWK2LLIjmWqQjppA+UlcOe
XxYrsOF2iIMAKjjSCA/hvNgQYh3YO0Sl5Vcy1vSJldSQNLsz9yyufDU/Ek9ywcWkO9Qw5q40nPlq
01HMKB4QYMokB1RJroi3NcSO5yuG4Z0PvvjZUdrqv8aho7EBE2nmVFpJbGGXXeviTnPz9vv3WrK9
XmTN1UokutOw4Y/ktSZl0Wi8711g3orsT0ZY/eem/UOu3PA8P/Sp4CT/IfzPu7tPd57V+Z9/eL7h
f/9H8D/jdBW5YPW/XsNF7u4yzVqfm96Ci4uhUThMtHBDtvscpCBLIvADsbhxmgCptYCE1H27GyDE
WXMaILg7z53VSpH/Hc0DcKQ+/Bmt78+NWJt7AE4ag+nXPBrmxUPhEwXBwkIC0gG5sWscJvSKD+5Q
ICYG0V+6Hku5S6AXgFkYusefPStYc8stU16PgocBzjjCR0oprPFCMCZfr0ZanDaSmFWFcytO49ch
t5hb1NN7CFasU/aknb0ZUD0JVIjIU4XrikCWEADVxsi/ecy0cx5EqzFWnrofzo6yfzZ0fvJVRP/J
ybS8GwZAba5kIz5eu7950t598SPQsTtdESDUdS7QWld1Ciym0UJzotg6aDRxsPztf/4fPS7fSGd7
k+upHk9bRFT84f2RMZgjGpT1/7CNe7fZcD8JHSkzgOjUoDs6DJSbkSPQQgHyK5QnKEbDy/Z0fmPH
trnm8AeuJKLx81PeYVj+z8/03NcRIvYf+nNrzfOcGhMPo5G7+NyZIpYMz8sd4N5RR6BdEL/dgmNo
OJrDgvlw1sv6y/mkK3r2dffLTZdtdJ+0d7rT6WWf91/djRB86B3I3JkfvUYG6xwcgcjoAZriX6qj
oJ67uzAiOnaPHHZZhRU+Uj7YKlvyd7T4UnfGBKJgYCEjzXHXBK5/Ww7uwDjkiVpKkihaHQyu0IUa
/bB2xvnttN/j4SXVrStZL3j+aYyohP78UmHos2iI+omeBipUTtxicCkyeURoX9yDt1AYA/mDaZDG
rDEJXxpBBpmppOeFpdap+1+x3lHPZ3Zs0PC7IDVQJRxWQsZVzCeKbn9XMSuQd6jav32/JdOyFS/b
UknyrB2S/0g50ZwVU5GtrUZg0PFcOaC3NUhkCYfY3NEFrytOmY/9TfcCLaxSvzDjsfAE04lVINPk
Hw8/DAu2S4ZSbTOyA6yy6AefcIU2Zx1JLXRhwFE53NfSikytZqZCUlfyd3PP1ENy/9CXHubRjJHR
PM2AXJP9yGs8qTkU34o5kF8q3pxWJRFU268R9URvay2jMawxzubzhH6Hs7kaDmkRk39qM1RltgH2
NQSMjJ9NiU9YLwBeD2mVePg3JLWZqA+MmwpIyLUEf1yk5cBS/3Ft60EGHCK/gfdUvuZvM9aYheI7
qq32cTik6OmQXi91kp1nilBpuEoVO64mnLEz+3PcatNDf/opc466tQZaQFZfaH4QHU4Wckoy+d08
U3aCbxESbGmOl+ptFasSppYn0XfjsNSJp6L30KK7ZKO0C0KGAFQB7itludIl9KIdGSG7IAeWSWcE
RAHRc8bHjlUKB2JlIxBYyy9Yo9H1L2qc6blTbfU/nGvkzB2OecbXk5+wm14Goa/DwnMrZZpzt3I4
BJUmtu9kc2LXjgdfs6c7lYc4t9oK/Vv9mxCOyqrCcZVQWvsXL6n23E7KQGaLUXjyHJ1KuG37i+lM
UzfK/mp3Ex7KQBT8S1oawSe8PxjP+rlTEK+OsL784GtXdziU1rHY94iArpB7svNO/YF/p17NHMMK
qsVq803jm+tyIIY8VjWWkzCGBM64B5+aXExnWCSZk0uV+pBljXWCn6+Z4POr0fb1CEvEV6Fy6T/Z
ebLz4GP9UvzbuRq74GcZQXkQCcL2+5Y/haZy42XMfli7xrxBW2C//lQnU0kbe5ks0u9YbnGjPMDE
8mBH6tdbh9aREFZetXFa9x5GagnEVUYkEDQeppKebis+4YwqNc8i4wG3I1WWFM/rzAcgxWtUdKyT
dya9ow7Wm6wjjNBCuQNQ+4MWah2FsBPrOEuwmAMNpQJWifmD5lKOFqDzPwgWHXe55tJ5+hLpmkhY
ypdUqbwoZsbOS2s+cS4vCBq8myKncREzO8WaM7j/aFE2GNE2HizN5K3k/mkbOFk8DfCFpQFGsOFL
x6yPFn44rQ4UTp7XIbXwVqyGbsX8X/Ei4v8qhAjTb+L/G9/hO0crafWP4eiB29SFGbI9fnSdAsXr
v9lrQ8lHkDx7vhasadD3fC3qPZIrWItG6lemCJegQ5QPBt5jwD3JBa605cSIdiy1s58tTJY8SAPA
DoVz5Jl7jTXnVOlihoU9LyauNuLbZ6WMu4oBDY6IcmFkh3zLjXf3/+ez/3bv+M3h0cmb/8ASgL/i
//3hyc7Tuv/3+fOnG//vf47/VxH4IuwajT2Rk2KWUARZWjuK6nxRo2VORvcvUwUjTohRQwAdfh0R
HITZzQbQju7uu2rKB3cswnj98/2z3unFx58Oz857J8d9+lW/UXKNLbA2n9z78aM95uNHvRFgIljY
M1A36hHt/toYY10M5K1+0htLp4rov9/7l5Oz9vvesfzv6d7F/ls7UyNS9PNuW/5jmTX2B5j8RdF6
sb37ZHvnR/5ZJ627Hn1Vogkgt3kX34EVJwASXbme+U4hltcOfLCd8T0Hpc9URrWG8VaPoib3SIGe
TVzfDeX6xPhTbmGR23uIPeby/SevQxJBNVBhAIoaGcrJOEA+EyhF1QlUfuA/cyZBywVUSJHFWrNM
IbbWGvqqibZbW0Z7UFT5AGE+KyGdZ9WSA/WO5MiKAJ5M1SAw/UtzuZv20la3GZeDlnMwkwXIDE/D
aJNwq6y+SKn97C2IY/C0aCsDJTY7tINtjuUNJ//eKGyCtq4c0EbeS3i3AUiyG02QMgrFvMKfGP5y
9IRTLH4azfptY8D2aCqWLkaPtPw1Dn7ipeDrUyg3oSc+OqT7JA3tckZO/rzOh2koExKZmWrrOY54
FfKfWGo6deiULinG3dW7l1xnOC9CZYxBRpcjnfPgz2Teks09sT90b/Ato7YdWiuLwnhvw5AgzTmM
hKFqlXlTLzBOlwi38w1n+13W7Xim3tSm0/sPfF+21u74nXTH76zb8eWaihTpht+R58M4/WaFCrhA
dp+HFsLq/n+rVSHrI1SryP7+1SpyL1XRasdiD2WXeypysmsx0S49zKlpnsKJKhTt6mi/rpYhaLLs
gFYdKN2gleceT7nxqzTy1gPz8XChmLelTZYqIzUPpJXoXL2qab5qUmKpkniORS0WXDYQUl49g05J
TQ1TuhF5jBHBwQ+dOAjVe2xadfJ9wk6OuVMndTs7N3xTWqZD/YlFpUKKvLy++2l8aleDTVqizdnm
1Xr12jUp8fy6klVR6JI7dwQ+ahGrAcnIGVjxn0V4pJ0GNbr7sopjo6u9fJDyPl/hu7cYHJCWhbsq
h6Ck2c4q5QBCCpsI9kcVpn/Z/4+yZr0uHw+KYeulsxnKQyrBHDBDMnNUM1TbcVuH+aSvki99Es7n
Or9vhfiHhAYliYhS1yhI7w3gswp5XklQUMIDTbI3CxCsRsb77I91/mffIxr8UdeEu5mbgdb8IT7z
6HhueUsV8mUjRbbVWMy3ozc44bnVnW6O1lDQAbeAAHfVDw0xQbiREe0GMRmJcp0iV2alDuqsVbPs
fhex8HfRCkO3epBRmJlZw2KBoJAzeHtAVfpUw4O1nLk9uxv8VTQ9ZYm+kdcPYQcyuDO/bF4Y4znw
3ExFAaRVx7WYjUpwF2DaPd+pkrCC47ZS82OGJJPi6xWS1PsdJf76az83817B5SGTCBxRq6lEvhkU
6ilLlTHC67tB+Wm75LlUjsZyWG2HO/J487ZGjtvZGxGCV1NWJ1SdcT4YlVqbbvdFYLJzR0NWffzT
Z6ItghIMGPRuWuP1duA8UIYLd/mXwTQR2UpWE9fJGMoLKzp3uLQqVLkvKnl6sjplQy9sNVYYumNB
iapKssN5Gc2HEb+Wp8UkupapT9o8lEoj+1VSF0KhMFklm1Qfr7+gbILFz/LsD5+vL7FSv+7ufgYz
G2eyY4Mnpw7g4XKE2oY+niaAdE1Zs+89/aua95U/mPSVr0vNzD2hlTDwvMIzB7XRs+B8RcFRpCJ1
NVm4eV+UrepvIfW3qY/pZpbsizyO7ho++9r9SS5v9Yckm7fJlN2W7S0IYaY29o/OP/rV+wenptsn
X8qofwRjQF9xyulCIekiXlkpZkplp8vcfVajzG8nlDNGe1xtDYZuWzlzAJvsgm1nDWt8psJBCWRY
uyNthegKP+kChU03e/obYwWMKMxYqgpF2lV3sHzHMN+fS85BTLpJNkn8gw7ldZr4TqqJ79Q18R/4
pxo2dhKs7rsd7rvzauH3bH3hdy+tQV6M+TBUcW+uL+GOso/1Eu7gZ15Twr2VVH9R3d8NmuhxZwrF
POEatQLBGPXleEzC3XscEbmxoa4h8kCq7k0gfx0t6kwdPBvouQl52EqLERJLZabAvep6vbldKpLp
5d9TGLhCob52R3kH/XKVVKLvhKpGoQoqVueZIIO7Smj6rjS7q4ahh97UY+reQnSr6Wiy0OTw2d3g
StNn+g/kIULA1NO8W+50IuzOZpNIP1VnuaHUakl4BkxxU362QHSn6XSZZUQmrGxNhR+S1SRKzlgP
SZPgljgBaBVYtn2SYl9lIv4WD/ED9MMm+CwHtEZP0bk4fZ/w+7Ysg/wheuGURHo9OzFm6dtswN9B
BSxdXmV0ldm7mRPq1vXMkccJy2ugvv138LciWaLK3op6GJcKmnROjJaVMxm43DbmbxZpNGCoZqci
wnZPSsq2MQ0xuScwEPkhOVDLphtZrpoMckVSK5n/Vr6GtSqvUlKpbAoHh+uJwVRRcFQ9sTN4EHV3
JMdY87bO4UQKJ49pBdqmlseSVsJSJJoPaUNMneS6mdw7xzwq3iQkivQrGfnamOzsqFQ1zIxrKBSc
X0nEBKON6CDeRnriPQsnnq8qihMiLyMCzHvhwTFfgs5QJzfNeTbqzlWVp0AFGnwrr1Flgl4MbhKu
PZVRzlqsviU90LQGvOiEfmnuCcunIWF5PyUKWYmptux1QDTEEmp8f8uWfIDVM/CjkmsNuv0iqSIt
Vr4eG6t1ytUn8O8q7N1Usv1tcrI5IT9/o2QNGoXiYY1LjSSma9JTW9EpoeAWT4BRLXc9Kihrrq2i
rW2tVKbsrC0oWcsmxdGpriQ3YuEaGWl1PczMeOABF31MUtKyYtB68ikvuvZK1ukMguOCc+NpbxHa
kxunJrbUF107oVh0qBOdVwqBVKc0N17wRlYpvZzmHss9a/EMSeljLDjHbnlueze5GKA+2m8EMnac
45Z/fR6VI2ob9/VU977axbKzHROZlmzBhkuqtWAhM1E1ry/aUILlm/mt+sY1pxJdsVUvUtPPeB0c
sgrJ1KyrzBFTqlHNZwkBb/uPoI4vCRGwsZLg63lgq00QN7ze36hMywXTZ+AAkLREtDlk5QUsXa5W
ArrGSUDwibJiDaBJi5431UrrzEjdpvJ/R1/AIFQtnV5nz3aoLxkrvpzQWswgkHXV5oGFklcG59yp
aLvZd3BMA14a/+Scyb+Hod6eespC9gT/2l7O9FQwups6n09OMp/WA2w+WkCP9DujiuWXUOpWeHeQ
gA+9fj3xDsW10ehAOyhU11VHdI1QB4WDVymFq6Q68mJ0hGmBtM5IeZ9YjYqWnJ1srdwDaJg4HMGc
F01vZO0lRWB1fBs8kpeef6oQZqh/Bk98kjps9CAR+Ui2nQ184x/5sRzJ/9BnfBv/sfP8+bPdGv7j
xQ/Pdzf4j/+Mz/veRcyh3Z/O7uejm1sRB1ctOlwAtr8pik+78o0WjSiG+Ltsyw8tUSv37wbQ5Jt7
Exx1s9FVq9E4LeaUCRpOhqNcDBuxviZanHlekIUEKgkrfk5NwQfvSDa9hINCZTNSrxqMYyP9f3q9
+MLCYDioynIquhXknJh6S+pGFDh6MjKN6tG53QF3O0p3iiLeMIHsPwV1LLCrTCepL9x/jjQWavtg
jMrGYqrMK+gnMg6G9K+OC76W+VVzOMKk6cslCHNKhuww2LmfVqJZ3zWutOSMxey9dwYEmGJsxqOF
DRFJKL7cmlMhvMmobFwv5xN15eJ1RZJP+cS/KC2FQR8BgaGnfCpaq1qSihkcXCq5rS+ByXQxCg6r
Uamd0Fm1n0S/Ap9EEYoH80xKXmeOx8NLhTxJWoKh+nbSdRTMeHuYnZ+8vvh57+ww651np2cnP/UO
Dg+yR3vn8vejPPu5d/H25MNFJlec7R1f/DE7eZ3tHf8xe9c7Psizwz+cslLGyVmj9/70qHco3/WO
948+HPSO32Sv5L7jE1nncOlKoxcnGR5oTfUOz9HY+8MzYOEu9l71jnoXf8wbr3sXx2jz9cmZqBCn
e2cXvf0PR3tn2emHs9OT80N5/IE0e9w7fn0mTzl8f3h80ZanynfZ4U/yR3b+du/oCI9qgPb15Az9
y/ZPTv941nvz9iJ7e3J0cChfvjqUnsHLrY+Sl9o/2uu9z7ODPbiueNeJtHLWwGXau+znt4f4Cs/b
k//uX/ROjvEa+yfHF2fyZy5veXYRbv25d36YZ3tnvXMMyOuzk/d5A8Mpd5ywEbnv+FBbwVBnlRmR
S/D3h/PD0GB2cLh3JG2d42a8ol+M2rvb21hSkaMoAsb4fenexoQtBGzlRoRO+qUlKnPk1TUbag/D
wVI2FDXs1QxtX8lizlzhsQ9EXPx4iuuNbO3lJRKDOsZjcgFno/67kdU+zcSnFgy7FR9lqDlmnsol
CwhBL1MXDsy214iThXZfnR9sP92GEBVVel3fZnBPLcoOw2twMnvY7Pte7bKYTEeLq47fxvqiVtaP
n70ZIu7bT9o7D7QwK687fovcfXoPi++7h/Z+ML7rzO7xf7hZrCjo0t/77ssSOKVPg/l4MJ3fdJRp
dxtm32A2gt0AzXsqJ8vs9r7yKrJKf731+6tBJ22BLFGsrvB1fIcOnp6/9oFZ/3aLkRxqnXgTzKcQ
Bv2u8RmPbpbF3Y0YI5dybHTi3SztXI2ipq39elP1u9MQqgVh0xFb02D98pUvDGu+ws4xMh+Aur4t
fCmP+jQgoDSW1hpYUgFNswa9u2HvD6k4dGNqYLMyozQ0WTWmZUHOrCmSH+/Syhsx3pk1j97I10/x
tQVFs+Ybv5DhUrmxd9H5w+5uy4Kj8QJUZkf+8nWh0Dm+EP1ZGl0O+Jg8TYGKzpuc3pe8scbPEt0K
qKqGZGUe0fA3BsSDMx9VzvDRvAF5xxK9L0UBsZj9aA5HU6ms+Sz5W3qeXSnC190mxvwmAni4vFqo
6WnFS14RrA8xPFIhLKJ5Oi8JdMqC9gcnNS6ODbFvektjILLxThUz6E55bOPynoz+ZhyqjoLXz0Np
ChtXg0fljW+g4iqguDogLsLhGnvjwV9xtigSLicILoLfvgP0ls5rI53X4MLJk2T23DPs5EXVA7Sx
bjefzWfz2Xw2n81n89l8Np/NZ/PZfDafzWfz2Xw2n81n89l8Np/NZ/PZfDafzWfz2Xw2n81n89l8
Np/NZ/PZfDafzWfz2Xw2n7/r5/8CviEwTACIBAA=
__PLS_PAYLOAD_END__
