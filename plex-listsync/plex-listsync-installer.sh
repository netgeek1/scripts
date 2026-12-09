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

readonly SCRIPT_VERSION="1.1.2"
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
__PLS_PAYLOAD__ app=1.1.2 sha256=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
fh4/j5/Hz+Pn8fP4efz8XT7/B9hNgk4AiAQA
__PLS_PAYLOAD_END__
