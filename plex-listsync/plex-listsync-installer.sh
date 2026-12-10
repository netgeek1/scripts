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

readonly SCRIPT_VERSION="1.4.0"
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
__PLS_PAYLOAD__ app=1.4.0 sha256=4226a8f5c59deae07043f9cc04c8d7b6696f0895920ddb9ce3a01cd65732e7ff
H4sIAAAAAAACA+w8S2wkSVYeVruC2l2E+HOLyZ6ezvLU1y5/umZymGq7utvTtstylbun8VipcGZU
VY6zMmszsvwZr5GQALEsnwviAuIAaCUuCIHQSlzQSFxA2gtCiD0uB+C0BxBCq11o3ouI/JWzunt6
untg19ldVZnxefHi/V9EpNd964gFfcdlcy/sqsG13GiIX7imfxdX6vW52kptcXGhUV8W5Ssri4tz
pDb3Eq4JD2lAyNwP6HWNGM/zKlwjZOyy07Lr8JCfeRaxfC+kjscC4ozogGGDWxPHDcnhWbZl2fGA
Fa7LggofEt0PmsQWwkkOob1NyuEU5EqxcE2Aa3Xb5sZW606bOJyMHc9jNhmygBHq2cQ/ZkHg2PTQ
ZeTECYekXBbwyjQYED0cMhKPS8aUc8YRphPyNFzOwtDxBsUK2TkLh74HLa0jmA0nFIZRQzoeoeNx
NWBfmjgBGzEv5JXwNKwgvNt+QCjpT1z3jARsHPj2xHIQJYFLCUGkxwPa2A6AD0uEVQYCAtBVDN1c
rNQXy9x1RuVD3z868YPRO3xIF5aWm2/JPm9j89YEGge8STwWDhg7qpPXyZpLJzYjessLh4E/diwg
4HNmf2v3TmoexkyUC7d3O1vktfOk7UVBdG7t7Jj327vdjc62Ua80KrVCYbN1q71J/GBQ8cfMi+WJ
V4RAVUIndJmhZWRDI+8XiLhmdrMZtwJnHDq+Z2g70BkkFYTAwgIODHHpmYAmhOiEhtZQPvYDf0Tw
lpywQ+6EIAP6PX/EQkreIAM6LoMtBVkqPgUKIJlcDP/aeWraF0/Rk0ruGtpjuasVCu3t+2TnYe9u
Z3u9s917sLvRa9962GuvddbbRl2NI+v3tm/t3b7d3m2vJxUbO+Z2x1xrrd1tm+sbu5mK9Y1u69Zm
28R7hbkJ7dbuxa02u+Z6q9cyqjYF4sRl9zpb7V5LwKseScLFdTud3Z6xWlsFrq91dh7m6hOphqPL
pYXdvW2lIYukPAKFGkeKTcpBfh/y+uskGJFyfwbIBAdSxe+CGMQajnywRruEvhG8JyoQfwA1OrKd
gJTHRE44NTmotIb+iUfq4O7qTfE9oxXCXqnVSEw0KI2mJZCAT2V8BlZMSU8BdHjb98qB7wubarM+
nbjhmyRr2oKJx8GqEcqFbUNkOAuOHQuspGX5Ey8UjRm1K4W9bns3jWrhQWf3HvBLIFBov7fT6baJ
4NL9zubeVpvsawJdrUQ0NR/toFC4225t9u4KmQB0HS+E8ahrLNY4PIbOiPmT0FjGB3TBYXnMAse3
jQVRH7AwcBg3FoVwrG2twyCKDmKYhBT4OGTUDYc46DXS8cDQ+wE6DjTUk2Dsc9YU5ODWkNkTJAeo
CExV6DZWAHWIC84GFPsYqQaF6EoC32KcVwpy+MHEcyw/8HDA8iF+1yriXxNpIUpP8LsubstyCC5K
llWRnLQoEj2UokOVxLgMclgGKRJTtNlxlQ9HsiswCVApu/4AYzVRhl9AgiZ8YObP6P+Rji86xsAg
b2VpaVb8J+8z8d/yUn1ljixdxX8v/EL+V4JJv29aFLSj+n+C//Xa8vLCFf8/Df5XBk7oDDw/YM+X
/4/J/2q1xuIU/xeWGytX+d/Lyf8gU/BHNHQsismJBU4rhGQGIgmUikphvjB3df3g6H+tUl+u3Hy+
buDj2/96o750Zf8/Rf7XlxbqN5cbC0tLK43aUmO1Ubu5/MLsP/B9iv+LjcbSlf1/GVd1CPla1RJr
B9XMGopIsUIGD/hljoeUM5NCwiUeZe41N/dVgPEfjx49+tOL2ue6r3z9O6/9eZP+4Stzc68o+L8N
n7+B+smP/7v+s9VXV6frn3Q9Wi/h/1nX3B9Dm3fg5p/g80Nw/5krk/489L+xulKvLa2CGjZWQHVX
642bLyz+A2t/Sf8XVxpX+v/p6z/3J4HFOGj6YeCfcBbAnVzgiYvgJlkdhYcPoItHXbjjIcSSI8cb
wD1Cdny4kXbj0aNv/MXnJz/yd3/5ta/dvJmxB2OXetjAN//h2/9674fD6fqvwOfroOuVn/z7b332
/u/+23T9b8Dnq1C/76zMv/5LX3Cm638dZR7qF3+1fj75he/81XT9b8KnAfXO9z56+M3Fr/5+3vif
h/rf63zjF0//69s/kVf/z//z6NHPP/rs8S9/77v/OV3PQ0itYIJ/YnzzbvOPfmXnUj1QHuf/a9vd
xd/5l8VaHv6nAP8fS9+68dpn/van8+q3of6jg/CVn/nu/EfT9U+6bIcivx791l+/S+tnH35luv/2
I2/+Cz/2ofdzn7v+UydfzD6hPf4DaPNn/y3t8Rfh/kevTOz/K/svFvvXN3Yrvdadl5b/L13K/xeX
rvL/l3J1nYFHw0nAmmSVNlZW+ks3V+yFVbu+srCyerNfW15dXV6tLR9aS0tXyvJ9qv9RLP+irsfr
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
bz/ffr79fPv59vPt52/9+X8Asnv6nADACAA=
__PLS_PAYLOAD_END__
