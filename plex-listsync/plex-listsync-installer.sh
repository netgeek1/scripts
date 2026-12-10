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

readonly SCRIPT_VERSION="1.3.0"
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
__PLS_PAYLOAD__ app=1.3.0 sha256=372d062cb2e51bf52b5d621826668d808375a94b76a5f4f8192260f9a1f75dff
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
P99+/k1+/j/uOO9SAEgIAA==
__PLS_PAYLOAD_END__
