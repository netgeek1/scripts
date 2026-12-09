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

readonly SCRIPT_VERSION="1.2.0"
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
__PLS_PAYLOAD__ app=1.2.0 sha256=e00e54d7ad720f73c0b20cd9b8a39c79093a9c059e0872094bbd87d930d83818
H4sIAAAAAAACA+w8W2wjWVZZECAVuwiJh5B2Wd2pnp4u9/iZxEnaPTWMO3F3ZzqJo9iZnlYmlCpV
13ZN7Cpv3XIek4nEBwLx0q6QFu2ChAAtSPzxxwc/CBYh7ccKJEDwu3whsfwsH/DBNOece6tcdsrp
np7uHsSkumNX3ce55573ufeW1wLnkIcdr8/nXthVhmtpcZG+4Zr+XliuVObKy+WFhfnFyhKVLy8v
LMyx8txLuEYiskPG5j6j1zVmPs9Lu8bYsM9PCn1PROLUd5gT+JHt+Txk3sDucmxwZ+T1I3ZwOtmy
4PnAin6fh0XRY0YQ1phLwskOoL3LCtEU5GJOu0bg6q2Gtb5Zv9dgnmBDz/e5y3o85Mz2XRYc8TD0
XPugz9mxF/VYoUDwCnbYZUbU4ywZlw1tIbhAmF4k0nAFjyLP7+aKbPs06gU+tHQOYTaC2TCMGtLz
mT0clkL+lZEX8gH3I1GMTqIiwrsbhMxmnVG/f8pCPgwDd+R4iBLhkkcQ6fGANq4H4KM848UuQQC6
0tC1hWJloSD63qBwEASHx0E4eEv07PnqUu0N2edNbF4fQeNQ1JjPoy7nhxX2Glvt2yOXM6PuR70w
GHoOEPA5s7++cy81D3MmytrdneYme/Vs3PZco8717W3rncZOa725ZVaK88Wypm3U7zQ2WBB2i8GQ
+4k8iSIJVDHyoj439QnZ0Nl7GqNrZjeXCyf0hpEX+Ka+DZ1BUkEIHCwQwJC+fUrQSIiO7cjpycdO
GAwY3rJjfiC8CGTAeBAMeGSz11nXHhbAloIs5Z4CBZBMQcO/epaa9vlT9LQld039Uu7qmtbYeodt
P2rfb26tNbfaD3fW2407j9qN1eZaw6yocWT97tad3bt3GzuNtXHF+ra11bRW66v3G9ba+s5Exdp6
q35no2HhvcLcgnarD5JWGy1rrd6umyXXBuIkZQ+am412neCVDiXhkrrt5k7bXCmvANdXm9uPMvWJ
laLBxVJtZ3dLacgCKwxAoYaxYrNCmN2HvfYaCwes0JkBcowDK+GnRoM4vUEA1miH2a+H71IF4g+g
BoeuF7LCkMkJpyYHlU4vOPZZBdxdpUafM1oh7OVymSVEg9J4WoQE/BWHp2DFlPRooMNbgV8Ig4Bs
qss79qgf3WaTpi0c+QKsGrMF2TZERvDwyHPASjpOMPIjasxtt6jttho7aVS1h82dB8AvQkBrvLvd
bDUYcemd5sbuZoPt6YSunme6mo++r2n3G/WN9n2SCUDX8yMYz+6bC2UBj5E34MEoMpfwAV1wVBjy
0Atcc57qQx6FHhfmAgnH6uYaDKLoQMOMSYGPPW73ox4Oeo01fTD0QYiOAw31KBwGgteIHMLpcXeE
5AAVgamSbmMFUIf1wdmAYh8h1aAQXUkYOFyIoiaH7458zwlCHwcsHOBnuUj/akgLKj3GzwrdFuQQ
gkqWVJGcNBVRD6XoUCUxLoAcFkCKaIouPyqJ3kB2BSYBKoV+0MVYjcrwA0hQgz+Y+TP6f6Tji44x
MMhbrlZnxX/yfiL+W6pWludY9Sr+e+EX8r8Yjjody7FBO0r/J/hfKS8tzV/x/9Pgf7HrRV7XD0L+
fPl/Sf5XLi8uTPF/fmlx+Sr/ezn5H2QKwcCOPMfG5MQBpxVBMgORBEpFUbupzV1dnx39LxcrS8Vb
z9cNfHz7X1msVK/s/6fI/0p1vnJraXG+Wl1eLFcXVxbLt5ZemP0Hvk/xf2FxsXpl/1/GVepBvlZy
aO2gNLGGQilWxOEBP6xhzxbcsiHhokeZe83N/QbA+MHjx48//OW//O3rX3jlR37n8Of3/uhzc3Of
U/C/Cn/fhvp/+qmf7s39wsPvTtc/6Xq8lsf/s665b0Gbt+Dmn+Hvh+D+h69M+vPQ/8WV5Uq5ugJq
uLgMqrtSWbz1wuK/Svmi/i8sV670/9PXfxFBODjw/C7o+kEYHAsewt37wSj07T7cYQcvgBu56gM3
AuocLsg24OV6NnZ+vPgvX/32a//Y/vK0/v86/P0d6O7XP/wx79//5A/+Zrp+2Ld97P+1ny38yvf/
7Wvfma7/Nfj7Vehf+tsvN//8r6v/kFX/i1D/xb/Y//qXXv3eD6brcaYI/7f884Pag+83LtRHkApB
g/959U//kH3p8F+z8P/Pjx4/1r71x994tLzyUVb9d6B+88/+I/f3f/W9n/u49k/a2ceP/+vGL/3e
o+/+tzXd/zdxfgD/m7/7E7UvfqPGpuuvf+HxzR/9yc//zAfH/lb6Prafv4+NPpL288fh9vNXJvEz
bf9psX9tfafYrt97afl/9UL+v1C9yv9fytXyur4djUJeYyv24vJyp3pr2Z1fcSvL88srtzrlpZWV
pZXy0oFTrV4py/9T/Y9j+Rd1Xa7/1eXq8vz0+Y+lq/jvJa3/vVIaibB04Pkl7h/FW42aruva5GmL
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
__PLS_PAYLOAD_END__
