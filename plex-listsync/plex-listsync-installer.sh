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

readonly SCRIPT_VERSION="1.2.7"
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
__PLS_PAYLOAD__ app=1.2.7 sha256=e14f3ec0dbf59bb751a0c37802db6671aa7627d999c42a2b00a950648fb4c9c1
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
__PLS_PAYLOAD_END__
