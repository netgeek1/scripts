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

readonly SCRIPT_VERSION="1.1.0"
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
__PLS_PAYLOAD__ app=1.1.0 sha256=23ae7f4e53a5628f2b6df5dd4a7e90f84decd933820a1bb8b8286a97800f634d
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
YAQA
__PLS_PAYLOAD_END__
