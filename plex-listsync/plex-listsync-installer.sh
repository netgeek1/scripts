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

readonly SCRIPT_VERSION="1.2.4"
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
__PLS_PAYLOAD__ app=1.2.4 sha256=e8491fa8e9822b168a807025bd64dd19a67042a3fb7f4f47cecc9f30d4c19059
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
__PLS_PAYLOAD_END__
