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

readonly SCRIPT_VERSION="1.2.9"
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
__PLS_PAYLOAD__ app=1.2.9 sha256=5db14b9c6aa2b104619b1c597d4c694108fcd113fcd498e184bca4eac0351128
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
P99+/r/y8/8CK4D13QCoBwA=
__PLS_PAYLOAD_END__
