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

readonly SCRIPT_VERSION="1.2.3"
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
__PLS_PAYLOAD__ app=1.2.3 sha256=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
+Hp8Pb4eX4+vx9ff5fW/ASg//bQAWAcA
__PLS_PAYLOAD_END__
