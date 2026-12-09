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

readonly SCRIPT_VERSION="1.1.6"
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
__PLS_PAYLOAD__ app=1.1.5 sha256=2cbc2de5945aa36943e198678ac919751984165ea5e374bbedd9033f4750088d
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
__PLS_PAYLOAD_END__
