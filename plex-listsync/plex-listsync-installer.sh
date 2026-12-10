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

readonly SCRIPT_VERSION="1.2.2"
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
__PLS_PAYLOAD__ app=1.2.2 sha256=e1c773679dc163cce587572d85309fe091c7879f502c0c675515196e77f68d62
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
o+zQwAgkXa92emcctA692zkjk2RL52E7NxA4uXwPg7tKieiRphF/cszk3+P1UingPH3Fkfv5a7Be
6K6gMj7fTiLd71BGG5ejTg0l5K1all+C9NCigAbeA/T67RzQWleoXM8fLbnH9pyE91njMUgSUhA/
JrnVNRXBkHfq7M90hIlYka15T7NwshzOuMJiyfjqfuEBNM1qtaIOzTus5iFXd8+XQU8TJTcrHwkt
kjpsdCMR+Ygk3L8IytfXD+Of+T99xh/jf+0/f37Yxf/6/ofnB4/4X/8fx7vT68hPhJRtAneK9tin
ywKA5feTyacDOaOgJZMxfje78oe+KGavpiV04Xw4x2axqO76OzuXkyVXlQZk4WoW00DslzlF9Qck
cMqixKZ+T1XIVGQSXNW3ns5Skm1ih5FgEDDWH1ZfSiuMETWhFu0EkkKMJWIPqJKle0uupQB2BxzW
4GAUVXbHRJr/KSg0gcAVYZzoTY7JaE7DqdYD+qjZWdVK7or3BGr7mB7K2YSfZZ7JAq4kS9iigTXV
zi5c3otuOt2RFiqtRknfzkLpNfpmVq2si1i38OWjmeXhS6pm58N6OVdnqFJONjWfCDvUTU2FQKOv
uZ5r9Y2ovwRnLG9FMPNbdAqIUV0Fl0/V6EvoqNqfREMh0WGomTZIl/A5Szwefh6w3NCW0qhW+zPF
ULh+e5KNLl5f/zS8OslOR9nl1cWPp8cnx1lvOJLfvSL76fT67cX760yuuBqeX/+SXbzOhue/ZP92
en5cZCc/X16djEbZxdXO6bvLs9MTOXd6/urs/fHp+Zvspdx3fiHzHE5RafT6IsMDranTkxEae3dy
BSzE6+HL07PT61+Knden1+do8/XFlWzCl8Or69NX78+GV9nl+6vLi9GJPP5Ymj0/PX99JU85eXdy
fr0rT5Vz2cmP8iMbvR2eneFRO8P38vZXeL/s1cXlL1enb95eZ28vzo5P5OTLE3kz+In1UfJRr86G
p++K7HgI5w/vupBWrnZwmb5d9tPbE5zC84by36vr04tzfMari/PrK/lZyFdeXYdbfzodnRTZ8Op0
hA55fXXxrthBd8odF2xE7js/0VbQ1VlrROQS/H4/OgkNZscnwzNpa4Sb8Yl+sYzmYDDAlIo0yBEw
kOcb99cldK2KJ4Q8PnpzbsUMn06K9pw1XVCDm82O4uNCv1OmZq4rmcyZqwx2QMTFwwHX7mVpr29B
rrBnRLLXcNfpv3eyzpEnXqlgGm14+Zxlyn19azhnoFmZEwSGz2tEmkK7L0fHg2cDCFFRRre92wIO
nlWzxwAV3LQeePq2T7udzOtqdbfntzFP1ir+eQwXiFkPgH60vYVF82EvQfC5fIDN9M1d+1DOpnuL
B/zPiH2hjX7rt68bZPp8Kpezsl7eSzsijeckky0XFTRv6K617CyLjw+tT5FZ+uetP9yVe2kLKJtR
OtjfZoT+vRy99o7Z/nWrSja1vXgTDJAQSPym/plV9+vJ9F7U+VvZNvbi3XAVdeKQaWt/3lT37jQI
aWHMtMe2NNi9fOOEgfp2ozXY9NX1TuexBQDlUZ9KAooGtyVWBi1xGjc79I+GtT+m4nAU6VXy1ogG
nEatbULANxfJj2/pFzsxYpjlZ2/k9DOctrBilr/xCxlwlBtPr/d+PjjoW3gxXiDC7BgcUB8mmnzG
D6JHSOOzIcOkSFkbovujoP+i2NniqYiGudj9NfJauUXDYxdyBgy5ob2HV8sdyDsCJb4QBcSi3hUL
6rnpao5i1Tg1SCPC1x0PcJuqAB6v71ZqvLEmU16LFfmEdVMhLKK5XjZaCha0P7h5cXFsiO+mt+yU
IhunqphBdypiG7cPrAMy80p1FIUq84pF61dLMCp2/iCvrJVW1k0piwllO8NZ+Tv2Fs0lK5hGFtPH
viFtLB3XnXRcgxOkSAjBHOGADL70ofzl7cPH4/F4PB6Px+PxeDwej8fj8Xg8Ho/H4/F4PB6Px+Px
eDwej8fjr3n8Nwo1k3sACAcA
__PLS_PAYLOAD_END__
