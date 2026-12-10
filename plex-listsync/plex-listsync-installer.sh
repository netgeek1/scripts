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

readonly SCRIPT_VERSION="1.2.6"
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
__PLS_PAYLOAD__ app=1.2.6 sha256=d30cdc60ced131eeea188a7873dcbe746dacda925d6e771f15b3831bc434ac24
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
335++/nt57ef335++/nt5/+nn/8DZzgb0wCABwA=
__PLS_PAYLOAD_END__
