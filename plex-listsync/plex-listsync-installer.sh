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

readonly SCRIPT_VERSION="1.1.4"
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
__PLS_PAYLOAD__ app=1.1.4 sha256=f7b6d0b431f009ff5310bb9822d4e978d2097c7beabc32c90301cd1bec00cdf9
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
tACY/F73axT+bEfpai9rSqEeRLbUj6ihYtdq+aLkUg5tLAIV9hIFHzRP9BT4B4dOIopVtCq6m0DG
i8gSx8ahUzjCzvNtOuWfw6aeOXSWjRfnTaiJRYR5DAMRDbezxYxR+kK1DJ9snRy/+/nFM8tnVvnw
2b5HxtqXPzW1I0rXfqc8+U7EIYFn/+kQtnv4+ney3p+OPtR7P/ijGaWRIrVLVPSh6PSqWvTjd2+8
V5HbIuud+eM9nUT/TKfes4toOo3HVosmH25v0cVZuo2t0C5V0TyaoDLOeFOpFr1Vn752GqVfe2/H
C9I6ugnd797beTxJFpM1jiLr/yuWd5xl8TQHrmR1fDaZYc3cQ92j7Rm2T7uILs6SgkOe6ugpfrK7
iC+805/xHX0zNeVn5H+AhOj6CPh4HRvnV1XE9hQ/QXnuOKq3ehidZOrBqjvKZ7dOL7ViG5qh5zeO
BgjIU9Gst/LJmVx+Z2bNSVb4yi3v1bdJZmdgz46UZlz6EJO9UzUtb/GTTINpoHppzX5eNycXi/Gi
Zs5/xE/OWsMXptAL/iyLBr/pFqPHa02L8ZP3M3C+1J1qXrGFz87jJ64Or6LsKmYV2Sskoizb3BHV
LeDiU3KDKnfrOX1yqZffadpVSUyNw6lVoxSu6pqnl3XzgrvrO/is2ZuzLis+Os+m+vnlYN1iKdPK
CDn99Dy1fL1Vm76XT4h/8SNHDDRt0h+fmo/FDN73WB98+HkxXHz6XFM7sQguz3T2amjIE8QqYHVx
1YIHIekUP9nNt97JT91Y9ax4ganvJs3vNrikrs6i6Q1JxeQtoxrFLnLeU/XNblzxm7XVXUXGyfxi
MWQfwVKPT+STXah6ZwrLLobiqPvTi9fPbdANDhNJjr5NLbqhLhgl9qYnyBdPDAYGC5KiakD3A8s3
h21tRYUEosG1RWoWhsA1yIbz5Coag9xEUWReg1x3k4U++SFRE6gffFKgbkjthUEXkZ5qWdp+2/Qa
5DtgG8EUTcy4hqacWUj/effq4FDSp0MJTa+BWVBnFWWpps5Ndy1fnXSwP0sbLoBfM/yIF5zH0zmI
oRjdHnoENeOp5lM6o2EfCp2B95uURjaBBmtDXL/ctp+q13cucHJjPOCtAuU4Bccb4yVfKFvOaPha
uWyuqUdOSUUaQny+ZLqIdUgcc6D6ffXJma9YH/SrdC6sq6i69NXWs6enT1+++aGv1ni+AFEpuHT0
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
__PLS_PAYLOAD_END__
