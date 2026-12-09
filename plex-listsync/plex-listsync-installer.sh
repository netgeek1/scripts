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

readonly SCRIPT_VERSION="1.1.3"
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
__PLS_PAYLOAD__ app=1.1.3 sha256=d1396c00880031264d8da4dae31a6b681efaaca56c5e54ff1c38864a4c79b5b5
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
w+fh8/B5+Dx8Hj4Pn7/p5/8BXWAWQACwBAA=
__PLS_PAYLOAD_END__
