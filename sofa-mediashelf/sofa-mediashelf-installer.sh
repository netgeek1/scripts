#!/usr/bin/env bash
# =============================================================================
#  sofa-mediashelf-installer.sh
#  Installer and lifecycle manager for two self-hosted media apps (Docker):
#    Sofa        movie and TV tracker              https://github.com/jakejarvis/sofa
#    MediaShelf  one shelf across your streamers   https://github.com/ghltshubh/mediashelf
#  Install either one or both. Runs on any Docker host.
#
#  Version   : SCRIPT_VERSION below is the authoritative version string
#  Changelog : CHANGELOG.md (per-version history)
#  Docs      : README.md, QUICKSTART.md
#  Author    : netgeek1 & Claude (Anthropic)
#
#  Usage     : sudo ./sofa-mediashelf-installer.sh              interactive menu
#              sudo ./sofa-mediashelf-installer.sh --install    full install / reconfigure
#              sudo ./sofa-mediashelf-installer.sh --help       all CLI flags
#
#  Requires  : bash 4.4+, Ubuntu or Debian (amd64/arm64), root (re-execs via sudo)
#              Docker and other prerequisites are installed when missing.
#  License   : MIT (this script). Sofa is MIT, MediaShelf is AGPL-3.0-or-later; neither is
#              bundled here, both are downloaded from their own projects.
# =============================================================================
set -Eeuo pipefail
umask 022

readonly SCRIPT_VERSION="1.1.0"
readonly SCRIPT_NAME="sofa-mediashelf-installer"
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH

# -----------------------------------------------------------------------------
# PATHS (overridable via environment for testing; normal use leaves these alone)
# -----------------------------------------------------------------------------
SM_CONF_DIR="${SM_CONF_DIR:-/etc/sofa-mediashelf}"
SM_STATE_DIR="${SM_STATE_DIR:-/var/lib/sofa-mediashelf-installer}"
SM_LOG_DIR="${SM_LOG_DIR:-/var/log/sofa-mediashelf}"
SM_INSTALL_BIN="${SM_INSTALL_BIN:-/usr/local/sbin/sofa-mediashelf}"
SM_LOCK_FILE="${SM_LOCK_FILE:-/run/sofa-mediashelf-installer.lock}"
CRON_FILE="${CRON_FILE:-/etc/cron.d/sofa-mediashelf}"
DD_CONF_FILE="${DD_CONF_FILE:-/etc/docker-dashboard/dashboard.conf}"
GITHUB_BASE="${GITHUB_BASE:-https://github.com}"

CONF_FILE="$SM_CONF_DIR/sofa-mediashelf.conf"
SECRETS_FILE="$SM_CONF_DIR/secrets.enc"
KEY_FILE="$SM_CONF_DIR/.secrets.key"
LOG_KEEP=20

readonly PROJECT_NAME="sofa-mediashelf"
readonly LABEL="com.netgeek1.sofa-mediashelf.installer"
readonly SOFA_REPO="jakejarvis/sofa"
readonly MEDIASHELF_REPO="ghltshubh/mediashelf"
# Container-side ports: the apps' own, and the ones the bundled proxy listens on
declare -rA APP_PORT=( [sofa]=3000 [mediashelf]=8000 )
declare -rA GATE_PORT=( [sofa]=9001 [mediashelf]=9002 )
declare -rA APP_TITLE=( [sofa]="Sofa" [mediashelf]="MediaShelf" )
readonly ALL_APPS="sofa mediashelf"

# -----------------------------------------------------------------------------
# CONFIG MODEL (host/container settings -> $CONF_FILE)
# -----------------------------------------------------------------------------
CONF_KEYS=( INSTALL_DIR DATA_DIR BACKUP_DIR BACKUP_KEEP BACKUP_FORMAT BACKUP_PASSPHRASE_FILE BACKUP_SCHEDULE BACKUP_IMAGES
            BIND_ADDRESS HOST_IP TIMEZONE
            SOFA_ENABLED SOFA_SOURCE SOFA_IMAGE SOFA_VERSION SOFA_PORT SOFA_URL SOFA_LAN_ACCESS SOFA_CONTAINER SOFA_MEM_LIMIT
            SOFA_LOG_LEVEL SOFA_IMAGE_CACHE SOFA_OIDC_ISSUER_URL SOFA_OIDC_CLIENT_ID SOFA_OIDC_PROVIDER_NAME
            SOFA_OIDC_AUTO_REGISTER SOFA_DISABLE_PASSWORD_LOGIN
            MEDIASHELF_ENABLED MEDIASHELF_SOURCE MEDIASHELF_IMAGE MEDIASHELF_VERSION MEDIASHELF_PORT MEDIASHELF_URL
            MEDIASHELF_CONTAINER MEDIASHELF_MEM_LIMIT MEDIASHELF_COUNTRY MEDIASHELF_YTDLP MEDIASHELF_LOGIN_USER MEDIASHELF_CLIPPER
            TLS_MODE TLS_CERT_FILE TLS_KEY_FILE TRUSTED_PROXIES PROXY_IMAGE PROXY_CONTAINER
            SERVICE_USER SERVICE_UID SERVICE_GID RESTART_POLICY LOG_MAX_SIZE LOG_MAX_FILE BUILD_NETWORK SECRETS_BACKEND
            DASHBOARD_LINK SOFA_SUBDOMAIN MEDIASHELF_SUBDOMAIN )
declare -A CFG=()
declare -A CONF_HELP=(
    [INSTALL_DIR]="Compose file, proxy config and build source location"
    [DATA_DIR]="Persistent data: <DATA_DIR>/sofa, /mediashelf, /proxy"
    [BACKUP_DIR]="Where backups are written"
    [BACKUP_KEEP]="Backup archives to keep (oldest pruned)"
    [BACKUP_FORMAT]="host (restores on this host) | portable (passphrase-encrypted, restores on any host)"
    [BACKUP_PASSPHRASE_FILE]="Root-only file with the portable-backup passphrase, for unattended backups (empty = ask)"
    [BACKUP_SCHEDULE]="Daily backup time HH:MM, or off (each app stops for a few seconds)"
    [BACKUP_IMAGES]="yes | no: include Sofa's poster/image cache in backups (it re-downloads by itself)"
    [BIND_ADDRESS]="Host address to publish on (0.0.0.0 = all, or one IP; 127.0.0.1 behind a proxy on this host)"
    [HOST_IP]="This host's address on your network, used in links and sign-in checks (empty = detect it)"
    [TIMEZONE]="Container timezone"
    [SOFA_ENABLED]="yes | no: run Sofa"
    [SOFA_SOURCE]="pull (published image) | build (from the GitHub source on this host)"
    [SOFA_IMAGE]="Image name for pull"
    [SOFA_VERSION]="edge (upstream's own default, newest code) or a release such as 0.2.0"
    [SOFA_PORT]="Host port for Sofa"
    [SOFA_URL]="Main address you open Sofa at (empty = this host's IP and port). For this host's own IP or name the port is filled in"
    [SOFA_LAN_ACCESS]="yes | no: also accept Sofa sign-ins at this host's IP and name with SOFA_PORT, next to SOFA_URL"
    [SOFA_CONTAINER]="Container name"
    [SOFA_MEM_LIMIT]="Memory limit, e.g. 1g (empty = none)"
    [SOFA_LOG_LEVEL]="error | warn | info | debug | trace"
    [SOFA_IMAGE_CACHE]="yes | no: keep TMDB posters on disk (no = load them from TMDB)"
    [SOFA_OIDC_ISSUER_URL]="Single sign-on: issuer URL (empty = SSO off)"
    [SOFA_OIDC_CLIENT_ID]="Single sign-on: client ID (the client secret is kept in the vault)"
    [SOFA_OIDC_PROVIDER_NAME]="Single sign-on: button label"
    [SOFA_OIDC_AUTO_REGISTER]="yes | no: create accounts on first SSO login"
    [SOFA_DISABLE_PASSWORD_LOGIN]="yes | no: hide Sofa's email/password form (needs SSO)"
    [MEDIASHELF_ENABLED]="yes | no: run MediaShelf"
    [MEDIASHELF_SOURCE]="pull (published image) | build (from the GitHub source on this host)"
    [MEDIASHELF_IMAGE]="Image name for pull"
    [MEDIASHELF_VERSION]="Release such as 0.1.14, or latest"
    [MEDIASHELF_PORT]="Host port for MediaShelf"
    [MEDIASHELF_URL]="Address you open MediaShelf at; used for Spotify/Google sign-in (empty = http(s)://<host-ip>:<port>)"
    [MEDIASHELF_CONTAINER]="Container name"
    [MEDIASHELF_MEM_LIMIT]="Memory limit, e.g. 1g (empty = none)"
    [MEDIASHELF_COUNTRY]="Two-letter country for streaming availability (the app's own setting wins once saved there)"
    [MEDIASHELF_YTDLP]="yes | no: add yt-dlp for YouTube search (needs a local build, so it forces build)"
    [MEDIASHELF_LOGIN_USER]="Login name in front of MediaShelf, which has none of its own (empty = open to anyone on the network)"
    [MEDIASHELF_CLIPPER]="yes | no: let the MediaShelf clipper browser extension post lists without the login"
    [TLS_MODE]="off | files (your certificate) | internal (own CA, browsers warn until you trust it)"
    [TLS_CERT_FILE]="TLS_MODE=files: certificate with chain (PEM) on this host"
    [TLS_KEY_FILE]="TLS_MODE=files: private key (PEM, no passphrase)"
    [TRUSTED_PROXIES]="Your own reverse proxy's IPs/CIDRs, comma separated (empty = defaults)"
    [PROXY_IMAGE]="Caddy image for HTTPS and the MediaShelf login (pin)"
    [PROXY_CONTAINER]="Proxy container name"
    [SERVICE_USER]="Account the containers run as (nologin, not in docker group)"
    [SERVICE_UID]="Fixed UID for a new service account (empty = system-assigned)"
    [SERVICE_GID]="Fixed GID for a new service account (empty = system-assigned)"
    [RESTART_POLICY]="unless-stopped | always | on-failure | no"
    [LOG_MAX_SIZE]="docker json-file log size before rotation, e.g. 10m"
    [LOG_MAX_FILE]="docker log files to keep"
    [BUILD_NETWORK]="docker build network: default or host"
    [SECRETS_BACKEND]="auto | systemd-creds | openssl (vault encryption)"
    [DASHBOARD_LINK]="auto | yes | no: add docker-dashboard entries when it is installed on this host"
    [SOFA_SUBDOMAIN]="docker-dashboard name for Sofa (<name>.<domain>)"
    [MEDIASHELF_SUBDOMAIN]="docker-dashboard name for MediaShelf (<name>.<domain>)"
)

# -----------------------------------------------------------------------------
# SECRETS MODEL (encrypted -> $SECRETS_FILE)
# -----------------------------------------------------------------------------
SECRET_KEYS=( TMDB_TOKEN SOFA_AUTH_SECRET SOFA_OIDC_CLIENT_SECRET MEDIASHELF_PASS MEDIASHELF_HASH )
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
TMDB_FILE_OPT=""            # --tmdb-token-file
WORK_TMP=""
STOPPED_FOR_BACKUP=""
LOG_FILE=""
REAL_USER="${SUDO_USER:-root}"
PUID="" PGID=""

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
cleanup_tmp() {
    if [[ -n "$WORK_TMP" && -d "$WORK_TMP" ]]; then rm -rf -- "$WORK_TMP"; fi
    resume_after_backup
    return 0
}
trap cleanup_tmp EXIT

init_logging() {
    mkdir -p "$SM_LOG_DIR"
    chmod 750 "$SM_LOG_DIR"
    LOG_FILE="$SM_LOG_DIR/installer-$(date +%F_%H-%M-%S).log"
    : >"$LOG_FILE"
    chmod 640 "$LOG_FILE"
    local old
    while IFS= read -r old; do rm -f -- "$old"; done < <(ls -1t "$SM_LOG_DIR"/installer-*.log 2>/dev/null | tail -n +$((LOG_KEEP + 1)))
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
    tmp=$(mktemp "$(dirname "$path")/.sm-tmp.XXXXXX")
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

valid_yesno()    { [[ "$1" == yes || "$1" == no ]]; }
valid_opt_path() { [[ -z "$1" ]] || valid_abs_path "$1"; }
valid_version()  { [[ "$1" =~ ^[0-9A-Za-z][0-9A-Za-z._-]{0,127}$ ]]; }
valid_repo()     { [[ "$1" =~ ^[a-z0-9][a-z0-9._/:-]*$ && "$1" != *: && "$1" != */ ]]; }
is_semver()      { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
# scheme://host[:port], no path: the apps compare it with the browser's address bar
valid_app_url()  { [[ -z "$1" || "$1" =~ ^https?://([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?|\[[0-9A-Fa-f:]+\])(:[0-9]{1,5})?$ ]]; }
valid_url()      { [[ -z "$1" || "$1" =~ ^https?://[A-Za-z0-9._~:/%@+=,-]+$ ]]; }
valid_hhmm()     { [[ "$1" == off || "$1" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; }
valid_label()    { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]]; }
valid_text()     { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9\ ._-]{0,39}$ ]]; }
valid_client()   { [[ -z "$1" || "$1" =~ ^[A-Za-z0-9._:@/-]{1,200}$ ]]; }
valid_cidrs()    {
    [[ -z "$1" ]] && return 0
    local e a b; local -a list; IFS=, read -ra list <<<"$1"
    for e in "${list[@]}"; do
        a=${e%%/*}; b=""; [[ "$e" == */* ]] && b=${e#*/}
        valid_bind "$a" || return 1
        [[ "$e" != */* ]] || { [[ "$b" =~ ^[0-9]{1,3}$ ]] && (( 10#$b <= 128 )); } || return 1
    done
}

# validate_key KEY VALUE -> 0 if valid
validate_key() {
    local k=$1 v=$2
    case "$k" in
        INSTALL_DIR|DATA_DIR|BACKUP_DIR)       valid_abs_path "$v" && safe_path "$v" ;;
        BACKUP_KEEP|LOG_MAX_FILE)              valid_uint "$v" ;;
        BACKUP_FORMAT)                         in_list "$v" host portable ;;
        BACKUP_PASSPHRASE_FILE|TLS_CERT_FILE|TLS_KEY_FILE) valid_opt_path "$v" ;;
        BACKUP_SCHEDULE)                       valid_hhmm "$v" ;;
        BIND_ADDRESS)                          valid_bind "$v" ;;
        HOST_IP)                               [[ -z "$v" ]] || valid_bind "$v" ;;
        TIMEZONE)                              valid_tz "$v" ;;
        SOFA_ENABLED|MEDIASHELF_ENABLED|SOFA_LAN_ACCESS|BACKUP_IMAGES|SOFA_IMAGE_CACHE|SOFA_OIDC_AUTO_REGISTER|SOFA_DISABLE_PASSWORD_LOGIN|MEDIASHELF_YTDLP|MEDIASHELF_CLIPPER)
                                               valid_yesno "$v" ;;
        SOFA_SOURCE|MEDIASHELF_SOURCE)         in_list "$v" pull build ;;
        SOFA_IMAGE|MEDIASHELF_IMAGE)           valid_repo "$v" ;;
        SOFA_VERSION|MEDIASHELF_VERSION)       valid_version "$v" ;;
        SOFA_PORT|MEDIASHELF_PORT)             valid_port "$v" ;;
        SOFA_URL|MEDIASHELF_URL)               valid_app_url "$v" ;;
        SOFA_CONTAINER|MEDIASHELF_CONTAINER|PROXY_CONTAINER) valid_name "$v" ;;
        SOFA_MEM_LIMIT|MEDIASHELF_MEM_LIMIT)   valid_memlimit "$v" ;;
        SOFA_LOG_LEVEL)                        in_list "$v" error warn info debug trace ;;
        SOFA_OIDC_ISSUER_URL)                  valid_url "$v" ;;
        SOFA_OIDC_CLIENT_ID)                   valid_client "$v" ;;
        SOFA_OIDC_PROVIDER_NAME)               valid_text "$v" ;;
        MEDIASHELF_COUNTRY)                    [[ "$v" =~ ^[A-Z]{2}$ ]] ;;
        MEDIASHELF_LOGIN_USER)                 valid_webuser "$v" ;;
        TLS_MODE)                              in_list "$v" off files internal ;;
        TRUSTED_PROXIES)                       valid_cidrs "$v" ;;
        PROXY_IMAGE)                           valid_image "$v" ;;
        SERVICE_USER)                          valid_user "$v" ;;
        SERVICE_UID|SERVICE_GID)               valid_id "$v" ;;
        RESTART_POLICY)                        in_list "$v" unless-stopped always on-failure no ;;
        LOG_MAX_SIZE)                          valid_size "$v" ;;
        BUILD_NETWORK)                         in_list "$v" default host ;;
        SECRETS_BACKEND)                       in_list "$v" auto systemd-creds openssl ;;
        DASHBOARD_LINK)                        in_list "$v" auto yes no ;;
        SOFA_SUBDOMAIN|MEDIASHELF_SUBDOMAIN)   valid_label "$v" ;;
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

conf_quote()   { local v=$1; printf "'%s'" "${v//"'"/"'\\''"}"; }

conf_unquote() {
    local v=$1
    if [[ "$v" == \'*\' ]]; then
        v=${v:1:${#v}-2}
        v=${v//"'\\''"/"'"}
    fi
    printf '%s' "$v"
}

# -----------------------------------------------------------------------------
# CONFIG
# -----------------------------------------------------------------------------
set_default_config() {
    CFG=(
        [INSTALL_DIR]="/opt/sofa-mediashelf"
        [DATA_DIR]="/opt/sofa-mediashelf/data"
        [BACKUP_DIR]="/var/backups/sofa-mediashelf"
        [BACKUP_KEEP]="10"
        [BACKUP_FORMAT]="host"
        [BACKUP_PASSPHRASE_FILE]=""
        [BACKUP_SCHEDULE]="off"
        [BACKUP_IMAGES]="no"
        [BIND_ADDRESS]="0.0.0.0"
        [HOST_IP]=""
        [TIMEZONE]="$(detect_timezone)"
        [SOFA_ENABLED]="yes"
        [SOFA_SOURCE]="pull"
        [SOFA_IMAGE]="ghcr.io/jakejarvis/sofa"
        [SOFA_VERSION]="edge"
        [SOFA_PORT]="3000"
        [SOFA_URL]=""
        [SOFA_LAN_ACCESS]="yes"
        [SOFA_CONTAINER]="sofa"
        [SOFA_MEM_LIMIT]="1g"
        [SOFA_LOG_LEVEL]="info"
        [SOFA_IMAGE_CACHE]="yes"
        [SOFA_OIDC_ISSUER_URL]=""
        [SOFA_OIDC_CLIENT_ID]=""
        [SOFA_OIDC_PROVIDER_NAME]="SSO"
        [SOFA_OIDC_AUTO_REGISTER]="yes"
        [SOFA_DISABLE_PASSWORD_LOGIN]="no"
        [MEDIASHELF_ENABLED]="yes"
        [MEDIASHELF_SOURCE]="pull"
        [MEDIASHELF_IMAGE]="ghcr.io/ghltshubh/mediashelf"
        [MEDIASHELF_VERSION]="0.1.14"
        [MEDIASHELF_PORT]="8000"
        [MEDIASHELF_URL]=""
        [MEDIASHELF_CONTAINER]="mediashelf"
        [MEDIASHELF_MEM_LIMIT]="1g"
        [MEDIASHELF_COUNTRY]="US"
        [MEDIASHELF_YTDLP]="no"
        [MEDIASHELF_LOGIN_USER]="admin"
        [MEDIASHELF_CLIPPER]="yes"
        [TLS_MODE]="off"
        [TLS_CERT_FILE]=""
        [TLS_KEY_FILE]=""
        [TRUSTED_PROXIES]=""
        [PROXY_IMAGE]="caddy:2.11.9-alpine"
        [PROXY_CONTAINER]="sofa-mediashelf-proxy"
        [SERVICE_USER]="mediaapps"
        [SERVICE_UID]=""
        [SERVICE_GID]=""
        [RESTART_POLICY]="unless-stopped"
        [LOG_MAX_SIZE]="10m"
        [LOG_MAX_FILE]="3"
        [BUILD_NETWORK]="default"
        [SECRETS_BACKEND]="auto"
        [DASHBOARD_LINK]="auto"
        [SOFA_SUBDOMAIN]="sofa"
        [MEDIASHELF_SUBDOMAIN]="mediashelf"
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

save_config() {
    local k
    {
        printf '# %s settings -- written by %s v%s on %s\n' "$PROJECT_NAME" "$SCRIPT_NAME" "$SCRIPT_VERSION" "$(date '+%F %T')"
        printf '# Edit with the menu (Settings) or: %s --set KEY VALUE\n' "$(basename "$SM_INSTALL_BIN")"
        for k in "${CONF_KEYS[@]}"; do printf '%s=%s\n' "$k" "$(conf_quote "${CFG[$k]}")"; done
    } | write_file "$CONF_FILE" 600 root:root
    (( DRY_RUN )) || log_ok "Settings saved: $CONF_FILE"
}

show_config() {
    ensure_config
    local k
    printf '\n  %sSettings%s (%s)\n' "$B" "$NC" "$CONF_FILE"
    for k in "${CONF_KEYS[@]}"; do
        printf '    %-28s %-32s %s%s%s\n' "$k" "${CFG[$k]:-(empty)}" "$D" "${CONF_HELP[$k]}" "$NC"
    done
}

# Settings that only make sense together
check_config_consistency() {
    [[ -n "$(enabled_apps)" ]] || { log_error "Both apps are turned off; set SOFA_ENABLED or MEDIASHELF_ENABLED to yes."; return 1; }
    if app_on sofa && app_on mediashelf && [[ "${CFG[SOFA_PORT]}" == "${CFG[MEDIASHELF_PORT]}" ]]; then
        log_error "Sofa and MediaShelf cannot share port ${CFG[SOFA_PORT]}."; return 1
    fi
    if [[ "${CFG[TLS_MODE]}" == files ]]; then
        [[ -n "${CFG[TLS_CERT_FILE]}" && -n "${CFG[TLS_KEY_FILE]}" ]] || { log_error "TLS_MODE=files needs TLS_CERT_FILE and TLS_KEY_FILE."; return 1; }
    fi
    if [[ -n "${CFG[SOFA_OIDC_ISSUER_URL]}" && -z "${CFG[SOFA_OIDC_CLIENT_ID]}" ]] || [[ -z "${CFG[SOFA_OIDC_ISSUER_URL]}" && -n "${CFG[SOFA_OIDC_CLIENT_ID]}" ]]; then
        log_error "Single sign-on needs both SOFA_OIDC_ISSUER_URL and SOFA_OIDC_CLIENT_ID (or neither)."; return 1
    fi
    if [[ "${CFG[SOFA_DISABLE_PASSWORD_LOGIN]}" == yes && -z "${CFG[SOFA_OIDC_ISSUER_URL]}" ]]; then
        log_error "SOFA_DISABLE_PASSWORD_LOGIN=yes without single sign-on would lock you out."; return 1
    fi
    local -a names=("${CFG[SOFA_CONTAINER]}" "${CFG[MEDIASHELF_CONTAINER]}" "${CFG[PROXY_CONTAINER]}")
    [[ $(printf '%s\n' "${names[@]}" | sort -u | wc -l) -eq 3 ]] || { log_error "Container names must differ: ${names[*]}"; return 1; }
}

# -----------------------------------------------------------------------------
# APP HELPERS   (app = sofa | mediashelf)
# -----------------------------------------------------------------------------
app_key()      { printf '%s_%s' "${1^^}" "$2"; }                 # app_key sofa PORT -> SOFA_PORT
app_cfg()      { printf '%s' "${CFG[$(app_key "$1" "$2")]}"; }
app_on()       { [[ "$(app_cfg "$1" ENABLED)" == yes ]]; }
enabled_apps() { local a; for a in $ALL_APPS; do app_on "$a" && printf '%s ' "$a"; done; return 0; }
app_repo()     { if [[ "$1" == sofa ]]; then printf '%s' "$SOFA_REPO"; else printf '%s' "$MEDIASHELF_REPO"; fi; }
app_data()     { printf '%s/%s' "${CFG[DATA_DIR]}" "$1"; }
valid_app()    { in_list "$1" sofa mediashelf; }

# yt-dlp is not in the published MediaShelf image, so asking for it means building
app_source() {
    if [[ "$1" == mediashelf && "${CFG[MEDIASHELF_YTDLP]}" == yes ]]; then printf 'build'; else app_cfg "$1" SOURCE; fi
}
image_ref() {
    if [[ "$(app_source "$1")" == build ]]; then
        local suffix=""; [[ "$1" == mediashelf && "${CFG[MEDIASHELF_YTDLP]}" == yes ]] && suffix="-ytdlp"
        printf 'sofa-mediashelf/%s:%s%s' "$1" "$(app_cfg "$1" VERSION)" "$suffix"
    else
        printf '%s:%s' "$(app_cfg "$1" IMAGE)" "$(app_cfg "$1" VERSION)"
    fi
}
image_id()     { docker image inspect -f '{{.Id}}' "$1" 2>/dev/null || true; }

login_on()     { app_on mediashelf && [[ -n "${CFG[MEDIASHELF_LOGIN_USER]}" ]]; }
tls_on()       { [[ "${CFG[TLS_MODE]}" != off ]]; }
gate_on()      { tls_on || login_on; }                            # is the bundled Caddy proxy needed?

url_host()     { local h=${1#*://}; h=${h%%/*}; if [[ "$h" == \[* ]]; then h=${h%%]*}; printf '%s' "${h#[}"; else printf '%s' "${h%%:*}"; fi; }
host_addr() {
    local b=${CFG[BIND_ADDRESS]} ip
    if [[ "$b" == 0.0.0.0 || "$b" == "::" ]]; then ip=${CFG[HOST_IP]:-$(detect_ip)}; ip=${ip:-localhost}; else ip=$b; fi
    [[ "$ip" == *:* ]] && ip="[$ip]"
    printf '%s' "$ip"
}
# host_ips  -- this host's IPv4 addresses, the main one first, without Docker's own networks
host_ips() {
    { url_host "http://$(host_addr)"; printf '\n'
      if [[ "${CFG[BIND_ADDRESS]}" == 0.0.0.0 || "${CFG[BIND_ADDRESS]}" == "::" ]]; then
          ip -o -4 addr show scope global 2>/dev/null | awk '$2 !~ /^(docker|br-|veth|virbr|cni|flannel)/ {sub("/.*", "", $4); print $4}' || true
      fi
    } | awk 'NF && !s[$0]++'
}
own_host() {   # own_host HOST -> is it this host's own address or short name (so the app's own port applies)?
    local h=${1,,}
    [[ "$h" == localhost || "$h" == 127.0.0.1 || "$h" == "$(hostname -s | tr '[:upper:]' '[:lower:]')" ]] && return 0
    local all; all=$(host_ips); grep -qxF -- "$h" <<<"$all"
}
own_scheme() { if tls_on; then printf https; else printf http; fi; }
lan_url()    { printf '%s://%s:%s' "$(own_scheme)" "$(host_addr)" "$(app_cfg "$1" PORT)"; }

# app_url APP  -- the main address. On this host's own IP or name nothing but the published port can be right,
# so it is filled in (http://192.0.2.5 -> http://192.0.2.5:3000) and follows a later port change.
app_url() {
    local u h; u=$(app_cfg "$1" URL)
    [[ -n "$u" ]] || { lan_url "$1"; return 0; }
    h=$(url_host "$u")
    if [[ "${u%%://*}" == "$(own_scheme)" ]] && own_host "$h"; then
        [[ "$h" == *:* ]] && h="[$h]"
        u="$(own_scheme)://$h:$(app_cfg "$1" PORT)"
    fi
    printf '%s' "$u"
}

# Sofa checks the browser's address in three places, and all have to agree:
#   BETTER_AUTH_URL             decides the cookies: https:// makes them HTTPS-only, which breaks plain http://IP
#   BETTER_AUTH_TRUSTED_ORIGINS addresses that may sign in
#   CORS_ORIGIN                 one more address, besides BETTER_AUTH_URL, that may use the app after signing in
# So with an https:// name plus http://IP, the http address becomes the base and the name goes in CORS_ORIGIN.
sofa_lan_on() {   # single sign-on returns to one address only, so it keeps the main one
    [[ "${CFG[SOFA_LAN_ACCESS]}" == yes && -z "${CFG[SOFA_OIDC_ISSUER_URL]}" ]]
}
sofa_base_url() {
    local u; u=$(app_url sofa)
    if sofa_lan_on && [[ "$u" == https://* ]] && ! tls_on; then lan_url sofa; else printf '%s' "$u"; fi
}
sofa_cors_url() {
    local u; u=$(app_url sofa)
    if sofa_lan_on && [[ "$(sofa_base_url)" == "$u" ]]; then lan_url sofa; else printf '%s' "$u"; fi
}
sofa_origins() {   # every address Sofa accepts, one per line, the main one first
    local h
    { app_url sofa; printf '\n'
      if sofa_lan_on; then
          lan_url sofa; printf '\n'
          if ! tls_on; then      # over plain HTTP Sofa matches on the name used, so any own address works
              while read -r h; do [[ "$h" == *:* ]] && h="[$h]"; printf 'http://%s:%s\n' "$h" "${CFG[SOFA_PORT]}"; done < <(host_ips; hostname -s | tr '[:upper:]' '[:lower:]')
          fi
      fi
    } | awk 'NF && !s[$0]++'
}

# sofa_rejected  -- addresses Sofa refused since its container started, and still would
sofa_rejected() {
    local log ok o
    log=$(docker logs "${CFG[SOFA_CONTAINER]}" 2>&1 | grep -oE 'Invalid origin: https?://[^" ]+' | sed 's/^Invalid origin: //' | sort -u) || return 0
    ok=$(sofa_origins)
    while read -r o; do valid_app_url "$o" && ! grep -qxF -- "$o" <<<"$ok" && printf '%s\n' "$o"; done <<<"$log"
    return 0
}

# -----------------------------------------------------------------------------
# SECRETS VAULT (TMDB token, Sofa session secret, SSO client secret, MediaShelf login)
# -----------------------------------------------------------------------------
state_get() { cat "$SM_STATE_DIR/$1" 2>/dev/null || true; }

state_set() { (( DRY_RUN )) && return 0; mkdir -p "$SM_STATE_DIR"; printf '%s\n' "$2" >"$SM_STATE_DIR/$1"; }

set_conf_value() {   # set_conf_value KEY VALUE  (validates)
    local k=$1 v=$2
    in_list "$k" "${CONF_KEYS[@]}" || die "Unknown setting '$k'. Valid keys: ${CONF_KEYS[*]}"
    validate_key "$k" "$v" || die "Invalid value for $k: '$v' (${CONF_HELP[$k]})"
    CFG[$k]=$v
}

ensure_config() { (( CONFIG_LOADED )) || load_config; }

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

secrets_encrypt_to() {
    local backend=$1 out=$2 tmp
    mkdir -p "$(dirname "$out")"; chmod 700 "$(dirname "$out")"
    tmp=$(mktemp "$(dirname "$out")/.secrets.XXXXXX")
    {
        printf '# sofa-mediashelf-secrets v1 backend=%s\n' "$backend"
        case "$backend" in
            systemd-creds) systemd-creds encrypt --name=sofa-mediashelf-secrets - - ;;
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
    [[ "$hdr" == "# sofa-mediashelf-secrets v1 backend="* ]] || return 1
    backend=${hdr##*backend=}
    case "$backend" in
        systemd-creds) tail -n +2 "$SECRETS_FILE" | systemd-creds decrypt --name=sofa-mediashelf-secrets - - ;;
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

secrets_rekey() {
    load_secrets
    [[ -f "$SECRETS_FILE" ]] || die "No vault to re-encrypt yet."
    save_secrets
}

gen_password() { local p; p=$(openssl rand -base64 30 | tr -d '\n/+='); printf '%s' "${p:0:18}"; }

set_secret() {   # set_secret KEY VALUE  (saves the vault)
    load_secrets
    SECRETS[$1]=$2
    [[ "$1" == MEDIASHELF_PASS ]] && unset 'SECRETS[MEDIASHELF_HASH]'
    (( DRY_RUN )) || install -d -m 0700 "$SM_CONF_DIR"
    save_secrets
}

valid_token() { [[ "$1" =~ ^[A-Za-z0-9._-]{16,2000}$ ]]; }

# tmdb_check TOKEN  -- 0 accepted, 1 rejected, 2 could not ask. The token goes in on stdin, never on the command line.
tmdb_check() {
    local code
    code=$(printf 'header = "Authorization: Bearer %s"\n' "$1" \
        | curl -sS -m 15 -o /dev/null -w '%{http_code}' -K - https://api.themoviedb.org/3/authentication 2>/dev/null) || return 2
    case "$code" in 200) return 0 ;; 401) return 1 ;; *) return 2 ;; esac
}

# store_tmdb_token TOKEN
store_tmdb_token() {
    local t=$1 rc=0
    t=${t//[[:space:]]/}
    valid_token "$t" || { log_error "That does not look like a TMDB token (letters, digits, dots and dashes)."; return 1; }
    if [[ "$t" != ey* ]]; then
        log_error "That is the short TMDB API key. Sofa needs the long 'API Read Access Token' that starts with 'ey'."
        return 1
    fi
    if (( ! DRY_RUN )) && command -v curl >/dev/null 2>&1; then
        tmdb_check "$t" || rc=$?
        case "$rc" in
            0) log_ok "TMDB accepted the token" ;;
            1) log_error "TMDB rejected the token. Copy it again from https://www.themoviedb.org/settings/api"; return 1 ;;
            *) log_warn "Could not reach TMDB to check the token; saving it unchecked." ;;
        esac
    fi
    set_secret TMDB_TOKEN "$t"
}

wizard_tmdb() {
    printf '\n  %sTMDB token%s (movie and TV data; one free token serves both apps)\n' "$B" "$NC"
    load_secrets
    local t=""
    if [[ -n "$TMDB_FILE_OPT" ]]; then
        [[ -r "$TMDB_FILE_OPT" ]] || die "Cannot read $TMDB_FILE_OPT"
        IFS= read -r t <"$TMDB_FILE_OPT" || true
        store_tmdb_token "$t" || die "The token in $TMDB_FILE_OPT was not accepted."
        return 0
    fi
    if [[ -n "${SECRETS[TMDB_TOKEN]:-}" ]]; then
        log_ok "A token is in the vault"
        confirm "Replace it?" n || return 0
    fi
    is_tty && (( ! ASSUME_YES )) || return 0
    log_info "Get it at https://www.themoviedb.org/settings/api -> 'API Read Access Token' (the long one, starts with ey)."
    while :; do
        read -rsp "  Paste the token (hidden, Enter = skip): " t || true; echo
        [[ -z "$t" ]] && return 0
        store_tmdb_token "$t" && return 0
    done
}

# set_login_password [stdin]  -- 'stdin' (the --password action) may read a piped password; an unattended install never waits for one
set_login_password() {
    ensure_config
    [[ -n "${CFG[MEDIASHELF_LOGIN_USER]}" ]] || die "Set MEDIASHELF_LOGIN_USER first."
    local pw=""
    if is_tty && (( ! ASSUME_YES )); then
        while [[ ${#pw} -lt 8 ]]; do
            ask_secret pw "Password for ${CFG[MEDIASHELF_LOGIN_USER]} (8+ characters, Enter = generate one)"
            [[ -z "$pw" ]] && break
            [[ ${#pw} -lt 8 ]] && log_warn "Too short."
        done
    elif [[ "${1:-}" == stdin ]] && ! is_tty; then
        IFS= read -r pw || true
        [[ -z "$pw" || ${#pw} -ge 8 ]] || die "The password must be at least 8 characters."
    fi
    if [[ -z "$pw" ]]; then pw=$(gen_password); announce_password "$pw"; else run rm -f -- "$SM_CONF_DIR/initial-mediashelf-password"; fi
    set_secret MEDIASHELF_PASS "$pw"
}

announce_password() {   # shown once on screen and kept in a root-only file; never in the run log
    printf '  %s[ OK ]%s MediaShelf login: user %s%s%s  password %s%s%s\n' "$G" "$NC" "$B" "${CFG[MEDIASHELF_LOGIN_USER]}" "$NC" "$B" "$1" "$NC"
    (( DRY_RUN )) && return 0
    printf '%s\n' "$1" | write_file "$SM_CONF_DIR/initial-mediashelf-password" 600 root:root
    log_info "Also saved to $SM_CONF_DIR/initial-mediashelf-password (root only); delete it once you have stored the password."
}

# secrets_init  -- generate what can be generated, insist on what cannot
secrets_init() {
    log_step "Secrets"
    load_secrets
    if app_on sofa && [[ -z "${SECRETS[SOFA_AUTH_SECRET]:-}" ]]; then
        # A new secret on existing data would sign everybody out, so it is made once and then kept
        if (( DRY_RUN )); then log_info "[dry-run] would generate Sofa's session secret"
        else set_secret SOFA_AUTH_SECRET "$(openssl rand -hex 32)"; fi
    fi
    if login_on && [[ -z "${SECRETS[MEDIASHELF_PASS]:-}" ]]; then
        if (( DRY_RUN )); then log_info "[dry-run] would generate the MediaShelf login password"
        else local pw; pw=$(gen_password); announce_password "$pw"; set_secret MEDIASHELF_PASS "$pw"; fi
    fi
    if app_on sofa && [[ -z "${SECRETS[TMDB_TOKEN]:-}" ]]; then
        (( DRY_RUN )) || die "Sofa will not start without a TMDB token. Set it with --tmdb-token (or menu 2), or use --tmdb-token-file FILE."
        log_warn "[dry-run] no TMDB token yet; Sofa needs one"
    fi
    if [[ -n "${CFG[SOFA_OIDC_ISSUER_URL]}" && -z "${SECRETS[SOFA_OIDC_CLIENT_SECRET]:-}" ]]; then
        (( DRY_RUN )) || die "Single sign-on is configured but its client secret is missing (--oidc-secret, or menu 2)."
    fi
    if app_on mediashelf && ! login_on; then
        log_warn "MediaShelf has no login: anyone who can reach port ${CFG[MEDIASHELF_PORT]} can use it and any account you connect."
    fi
    log_ok "Vault: $SECRETS_FILE ($([[ -f "$SECRETS_FILE" ]] && secrets_file_backend || echo 'not created'))"
}

# -----------------------------------------------------------------------------
# PREFLIGHT / DOCKER ENGINE  (same approach as docker-base-install.sh)
# -----------------------------------------------------------------------------
preflight() {
    log_step "Preflight checks"
    ensure_config
    (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )) || die "bash 4.4+ required."
    check_config_consistency || die "Fix the settings above, then try again."
    detect_os
    local arch; arch=$(dpkg --print-architecture)
    [[ "$arch" == amd64 || "$arch" == arm64 ]] || die "Unsupported architecture: $arch"
    log_ok "OS: $OS_ID $OS_CODENAME ($arch)"
    ensure_prereqs
    if [[ "${CFG[TLS_MODE]}" == files ]]; then check_cert_pair || die "Fix the certificate settings, then try again."; fi
}

# tool -> Debian/Ubuntu package that provides it
declare -A PREREQ_PKG=(
    [curl]=curl [tar]=tar [gzip]=gzip [openssl]=openssl [ip]=iproute2 [ss]=iproute2 [awk]=gawk [sed]=sed
    [base64]=coreutils [sha256sum]=coreutils [flock]=util-linux [find]=findutils [getent]=libc-bin
    [useradd]=passwd [groupadd]=passwd [dpkg]=dpkg
)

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

ensure_service_account() {
    log_step "Service account"
    local u=${CFG[SERVICE_USER]} uid=${CFG[SERVICE_UID]} gid=${CFG[SERVICE_GID]}
    if id "$u" >/dev/null 2>&1; then
        log_ok "Account '$u' exists (uid $(id -u "$u"), gid $(id -g "$u"))"
    else
        local -a gargs=(--system) uargs=(--system --no-create-home --home-dir /nonexistent
                                          --shell /usr/sbin/nologin --comment "sofa-mediashelf service account")
        [[ -n "$gid" ]] && gargs+=(--gid "$gid")
        [[ -n "$uid" ]] && uargs+=(--uid "$uid")
        getent group "$u" >/dev/null || run groupadd "${gargs[@]}" "$u"
        run useradd "${uargs[@]}" --gid "$u" "$u"
        (( DRY_RUN )) || log_ok "Created system account '$u' (nologin, no home, not in docker group)"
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
# PORTS
# -----------------------------------------------------------------------------
port_listening() { ss -H -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1\$"; }
port_ours()      { docker ps --filter "label=com.docker.compose.project=$PROJECT_NAME" --format '{{.Ports}}' 2>/dev/null | grep -qE ":$1->"; }
port_free()      { ! port_listening "$1" || port_ours "$1"; }
port_owner() {
    local c; c=$(docker ps --format '{{.Names}} {{.Ports}}' 2>/dev/null | grep -E ":$1->" | awk '{print $1; exit}') || true
    [[ -n "$c" ]] && { printf "container '%s'" "$c"; return 0; }
    c=$(ss -H -ltnp 2>/dev/null | grep -E "[:.]$1 " | sed -n 's/.*users:(("\([^"]*\)".*/\1/p' | head -n1) || true
    printf '%s' "${c:+process '$c'}"
}
next_free_port() { local p=$1; while (( p < 65535 )); do port_free "$p" && { printf '%s' "$p"; return 0; }; p=$((p + 1)); done; printf '%s' "$1"; }

check_ports() {
    local a p bad=""
    for a in $(enabled_apps); do
        p=$(app_cfg "$a" PORT)
        port_free "$p" && continue
        log_error "Port $p for ${APP_TITLE[$a]} is already used by $(port_owner "$p" | grep . || echo 'another program'). Next free: $(next_free_port $((p + 1)))"
        bad=$a
    done
    [[ -z "$bad" ]] || die "Change the port (--set $(app_key "$bad" PORT) N, or menu 2), then apply again."
}

# -----------------------------------------------------------------------------
# CERTIFICATE (TLS_MODE=files): a checked copy the proxy account can read
# -----------------------------------------------------------------------------
check_cert_pair() {
    local c=${CFG[TLS_CERT_FILE]} k=${CFG[TLS_KEY_FILE]} a h
    [[ -r "$c" ]] || { log_error "Certificate not found: $c"; return 1; }
    [[ -r "$k" ]] || { log_error "Private key not found: $k"; return 1; }
    [[ "$(openssl x509 -in "$c" -noout -pubkey 2>/dev/null)" == "$(openssl pkey -in "$k" -passin pass: -pubout 2>/dev/null)" ]] \
        && openssl x509 -in "$c" -noout >/dev/null 2>&1 || { log_error "The certificate and key do not belong together, or are not readable PEM files."; return 1; }
    openssl x509 -in "$c" -noout -checkend 0 >/dev/null 2>&1 || { log_error "The certificate has expired: $c"; return 1; }
    openssl x509 -in "$c" -noout -checkend 1209600 >/dev/null 2>&1 || log_warn "The certificate expires within 14 days ($(openssl x509 -in "$c" -noout -enddate | cut -d= -f2))."
    for a in $(enabled_apps); do
        h=$(url_host "$(app_url "$a")")
        openssl x509 -in "$c" -noout -checkhost "$h" 2>/dev/null | grep -q 'does match' \
            || openssl x509 -in "$c" -noout -checkip "$h" 2>/dev/null | grep -q 'does match' \
            || log_warn "The certificate does not cover '$h': browsers will warn. Set $(app_key "$a" URL) to a name it covers."
    done
    return 0
}

tls_dir() { printf '%s/proxy/tls' "${CFG[DATA_DIR]}"; }

# deploy_cert -> 0 when a new pair was copied, 1 when nothing changed
deploy_cert() {
    local d; d=$(tls_dir)
    if [[ -f "$d/cert.pem" ]] && cmp -s "${CFG[TLS_CERT_FILE]}" "$d/cert.pem" && cmp -s "${CFG[TLS_KEY_FILE]}" "$d/key.pem"; then return 1; fi
    run install -d -m 0700 -o "$PUID" -g "$PGID" "$d"
    run install -m 0600 -o "$PUID" -g "$PGID" "${CFG[TLS_CERT_FILE]}" "$d/cert.pem"
    run install -m 0600 -o "$PUID" -g "$PGID" "${CFG[TLS_KEY_FILE]}" "$d/key.pem"
}

# cert_refresh  -- run nightly by cron: pick up a renewed certificate
cert_refresh() {
    ensure_config
    [[ "${CFG[TLS_MODE]}" == files ]] || { log_info "TLS_MODE is ${CFG[TLS_MODE]}: no certificate files to refresh."; return 0; }
    resolve_ids
    check_cert_pair || die "Certificate not refreshed; the running one was left in place."
    if deploy_cert; then
        run docker restart "${CFG[PROXY_CONTAINER]}" >/dev/null
        log_ok "New certificate in use (expires $(openssl x509 -in "${CFG[TLS_CERT_FILE]}" -noout -enddate | cut -d= -f2))"
    else
        log_ok "Certificate unchanged"
    fi
}

# -----------------------------------------------------------------------------
# BUNDLED PROXY (Caddy): HTTPS for both apps and the login in front of MediaShelf
# -----------------------------------------------------------------------------
caddy_file() { printf '%s/Caddyfile' "${CFG[INSTALL_DIR]}"; }

# login_hash  -- bcrypt of the MediaShelf password, made once by the pinned image (password on stdin)
login_hash() {
    login_on || return 0
    (( DRY_RUN )) && return 0
    load_secrets
    [[ -n "${SECRETS[MEDIASHELF_HASH]:-}" ]] && return 0
    local h
    h=$(printf '%s\n' "${SECRETS[MEDIASHELF_PASS]}" | docker run --rm -i --network none "${CFG[PROXY_IMAGE]}" caddy hash-password 2>/dev/null | tr -d '\r' | tail -n1) || true
    [[ "$h" == \$2* ]] || die "Could not hash the login password with ${CFG[PROXY_IMAGE]}."
    SECRETS[MEDIASHELF_HASH]=$h
    save_secrets
}

site_address() {   # site_address APP -> Caddy site address(es)
    local p=${GATE_PORT[$1]} h out="" s
    case "${CFG[TLS_MODE]}" in
        off)   printf 'http://:%s' "$p" ;;
        files) printf 'https://:%s' "$p" ;;
        internal)   # a certificate needs names: the app's URL, this host's name and address
            while read -r h; do
                [[ -z "$h" ]] && continue
                [[ "$h" == *:* ]] && h="[$h]"
                s="https://$h:$p"; out+="${out:+, }$s"
            done < <(printf '%s\n' "$(url_host "$(app_url "$1")")" "$(url_host "http://$(host_addr)")" "$(hostname -s)" localhost | awk 'NF && !s[tolower($0)]++')
            printf '%s' "$out" ;;
    esac
}

render_caddyfile() {
    local a first=""
    for a in $(enabled_apps); do first=${first:-$a}; done
    printf '# Generated by %s v%s -- do not edit; change settings with the installer.\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf '{\n\tadmin off\n\tpersist_config off\n\tauto_https disable_redirects\n'
    if [[ "${CFG[TLS_MODE]}" == internal ]]; then
        printf '\tskip_install_trust\n\tdefault_sni %s\n' "$(url_host "$(app_url "$first")")"
    fi
    printf '\tservers {\n'
    [[ -n "${CFG[TRUSTED_PROXIES]}" ]] && printf '\t\ttrusted_proxies static %s\n' "${CFG[TRUSTED_PROXIES]//,/ }"
    tls_on && printf '\t\tlistener_wrappers {\n\t\t\thttp_redirect\n\t\t\ttls\n\t\t}\n'
    printf '\t}\n}\n'
    for a in $(enabled_apps); do
        printf '\n%s {\n' "$(site_address "$a")"
        case "${CFG[TLS_MODE]}" in
            files)    printf '\ttls /tls/cert.pem /tls/key.pem\n' ;;
            internal) printf '\ttls internal\n' ;;
        esac
        if [[ "$a" == mediashelf ]] && login_on; then
            # Browsers fetch the app icon and manifest without credentials; the health check needs none
            printf '\t@open path /api/health /manifest.webmanifest /favicon.svg /apple-touch-icon.png /icon-*.png\n'
            printf '\thandle @open {\n\t\treverse_proxy mediashelf:%s\n\t}\n' "${APP_PORT[mediashelf]}"
            if [[ "${CFG[MEDIASHELF_CLIPPER]}" == yes ]]; then
                printf '\t# The clipper browser extension cannot send a login; only this one call is open\n'
                printf '\t@clipper {\n\t\tmethod POST\n\t\tpath /api/watchlist/import\n\t}\n'
                printf '\thandle @clipper {\n\t\treverse_proxy mediashelf:%s\n\t}\n' "${APP_PORT[mediashelf]}"
            fi
            printf '\thandle {\n\t\tbasic_auth {\n\t\t\t%s {$SM_MEDIASHELF_HASH}\n\t\t}\n' "${CFG[MEDIASHELF_LOGIN_USER]}"
            printf '\t\treverse_proxy mediashelf:%s {\n\t\t\theader_up -Authorization\n\t\t}\n\t}\n' "${APP_PORT[mediashelf]}"
        else
            printf '\treverse_proxy %s:%s\n' "$a" "${APP_PORT[$a]}"
        fi
        printf '}\n'
    done
}

# -----------------------------------------------------------------------------
# COMPOSE
# -----------------------------------------------------------------------------
compose_file() { printf '%s/docker-compose.yml' "${CFG[INSTALL_DIR]}"; }
port_spec() {   # port_spec HOSTPORT CONTAINERPORT
    local b=${CFG[BIND_ADDRESS]}
    [[ "$b" == *:* ]] && b="[$b]"
    printf '%s:%s:%s' "$b" "$1" "$2"
}

compose_common() {   # compose_common APP|proxy
    cat <<EOT
    pull_policy: never          # pulled or built by the installer, so updates never happen by surprise
    user: "$PUID:$PGID"
    restart: "${CFG[RESTART_POLICY]}"
    init: true
    read_only: true
    tmpfs:
      - "/tmp:size=256m,mode=1777"
    cap_drop: ["ALL"]
    security_opt: ["no-new-privileges:true"]
    stop_grace_period: 30s
    labels:
      $LABEL: "$SCRIPT_VERSION"
    logging:
      driver: json-file
      options:
        max-size: "${CFG[LOG_MAX_SIZE]}"
        max-file: "${CFG[LOG_MAX_FILE]}"
EOT
}

render_app_service() {
    local a=$1 mem
    printf '  %s:\n    image: "%s"\n    container_name: "%s"\n' "$a" "$(image_ref "$a")" "$(app_cfg "$a" CONTAINER)"
    compose_common
    mem=$(app_cfg "$a" MEM_LIMIT); [[ -n "$mem" ]] && printf '    mem_limit: "%s"\n' "$mem"
    printf '    volumes:\n      - "%s:/data"\n' "$(app_data "$a")"
    gate_on || printf '    ports:\n      - "%s"\n' "$(port_spec "$(app_cfg "$a" PORT)" "${APP_PORT[$a]}")"
    printf '    environment:\n      TZ: "%s"\n' "${CFG[TIMEZONE]}"
    if [[ "$a" == sofa ]]; then
        cat <<EOT
      TMDB_API_READ_ACCESS_TOKEN: "\${SM_TMDB_TOKEN:?start with $SCRIPT_NAME (it injects the secrets)}"
      BETTER_AUTH_SECRET: "\${SM_SOFA_AUTH_SECRET:?start with $SCRIPT_NAME (it injects the secrets)}"
      BETTER_AUTH_URL: "$(sofa_base_url)"
      BETTER_AUTH_TRUSTED_ORIGINS: "$(sofa_origins | paste -sd, -)"
      CORS_ORIGIN: "$(sofa_cors_url)"
      LOG_LEVEL: "${CFG[SOFA_LOG_LEVEL]}"
      IMAGE_CACHE_ENABLED: "$([[ "${CFG[SOFA_IMAGE_CACHE]}" == yes ]] && echo true || echo false)"
EOT
        if [[ -n "${CFG[TRUSTED_PROXIES]}" ]]; then
            # Sofa sees the bundled proxy (a private Docker address) as well as yours
            printf '      TRUSTED_PROXIES: "%s%s"\n' "${CFG[TRUSTED_PROXIES]}" "$(gate_on && echo ',172.16.0.0/12,192.168.0.0/16,10.0.0.0/8')"
        fi
        if [[ -n "${CFG[SOFA_OIDC_ISSUER_URL]}" ]]; then
            cat <<EOT
      OIDC_ISSUER_URL: "${CFG[SOFA_OIDC_ISSUER_URL]}"
      OIDC_CLIENT_ID: "${CFG[SOFA_OIDC_CLIENT_ID]}"
      OIDC_CLIENT_SECRET: "\${SM_SOFA_OIDC_CLIENT_SECRET:?start with $SCRIPT_NAME (it injects the secrets)}"
      OIDC_PROVIDER_NAME: "${CFG[SOFA_OIDC_PROVIDER_NAME]}"
      OIDC_AUTO_REGISTER: "$([[ "${CFG[SOFA_OIDC_AUTO_REGISTER]}" == yes ]] && echo true || echo false)"
      DISABLE_PASSWORD_LOGIN: "$([[ "${CFG[SOFA_DISABLE_PASSWORD_LOGIN]}" == yes ]] && echo true || echo false)"
EOT
        fi
    else
        cat <<EOT
      MEDIASHELF_COUNTRY: "${CFG[MEDIASHELF_COUNTRY]}"
      MEDIASHELF_OAUTH_REDIRECT_URI: "$(app_url mediashelf)/oauth2callback"
      TMDB_API_KEY: "\${SM_TMDB_TOKEN-}"
EOT
    fi
}

render_compose() {
    resolve_ids
    local a
    printf '# Generated by %s v%s -- do not edit; change settings with the installer.\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf '# Secrets are injected by the installer at start time and never written here.\n'
    printf 'name: %s\n\nservices:\n' "$PROJECT_NAME"
    for a in $(enabled_apps); do render_app_service "$a"; printf '\n'; done
    gate_on || return 0
    printf '  proxy:\n    image: "%s"\n    container_name: "%s"\n' "${CFG[PROXY_IMAGE]}" "${CFG[PROXY_CONTAINER]}"
    compose_common
    # The Caddy binary carries this file capability and will not start if it is dropped
    printf '    cap_add: ["NET_BIND_SERVICE"]\n    mem_limit: "128m"\n    depends_on:\n'
    for a in $(enabled_apps); do printf '      - %s\n' "$a"; done
    printf '    ports:\n'
    for a in $(enabled_apps); do printf '      - "%s"\n' "$(port_spec "$(app_cfg "$a" PORT)" "${GATE_PORT[$a]}")"; done
    printf '    volumes:\n      - "%s:/etc/caddy/Caddyfile:ro"\n' "$(caddy_file)"
    printf '      - "%s/proxy/data:/data"\n      - "%s/proxy/config:/config"\n' "${CFG[DATA_DIR]}" "${CFG[DATA_DIR]}"
    [[ "${CFG[TLS_MODE]}" == files ]] && printf '      - "%s:/tls:ro"\n' "$(tls_dir)"
    printf '    environment:\n      TZ: "%s"\n      SM_CONFIG_SUM: "%s"\n' "${CFG[TIMEZONE]}" "$(render_caddyfile | sha256sum | cut -c1-16)"
    login_on && printf '      SM_MEDIASHELF_HASH: "${SM_MEDIASHELF_HASH:?start with %s (it injects the secrets)}"\n' "$SCRIPT_NAME"
    return 0
}

write_compose() {
    log_step "Configuration files"
    resolve_ids
    render_compose | write_file "$(compose_file)" 644 root:root
    if gate_on; then
        render_caddyfile | write_file "$(caddy_file)" 640 "root:$PGID"
        if [[ "${CFG[TLS_MODE]}" == files ]]; then deploy_cert || true; fi
    fi
    (( DRY_RUN )) || log_ok "Compose file: $(compose_file)$(gate_on && printf '  proxy: %s' "$(caddy_file)")"
}

# compose_run ARGS...  -- docker compose for this project, secrets passed through its environment only
compose_run() {
    local f; f=$(compose_file)
    # dry-run first: in a dry-run install the compose file was only "written" (printed), so it doesn't exist yet
    if (( DRY_RUN )); then run docker compose -f "$f" -p "$PROJECT_NAME" "$@"; return 0; fi
    [[ -f "$f" ]] || die "No compose file yet ($f). Run --install or --apply first."
    load_secrets
    _log_file RUN "docker compose -f $f -p $PROJECT_NAME $*"
    SM_TMDB_TOKEN="${SECRETS[TMDB_TOKEN]:-}" SM_SOFA_AUTH_SECRET="${SECRETS[SOFA_AUTH_SECRET]:-}" \
    SM_SOFA_OIDC_CLIENT_SECRET="${SECRETS[SOFA_OIDC_CLIENT_SECRET]:-}" SM_MEDIASHELF_HASH="${SECRETS[MEDIASHELF_HASH]:-}" \
        docker compose -f "$f" -p "$PROJECT_NAME" "$@"
}
run_compose_logged() {
    if (( DRY_RUN )) || [[ -z "$LOG_FILE" ]]; then compose_run "$@"; else compose_run "$@" 2>&1 | tee -a "$LOG_FILE"; fi
}

container_state() {
    local v; v=$(docker inspect -f '{{.State.Status}}' "$1" 2>/dev/null | tr -d '[:space:]') || v=""
    printf '%s' "${v:-absent}"
}
container_restarts() { docker inspect -f '{{.RestartCount}}' "$1" 2>/dev/null || echo 0; }

# app_answers APP  -- the real test: the health page through the published port (and proxy, HTTPS, when used)
app_answers() {
    local a=$1 b=${CFG[BIND_ADDRESS]} h p scheme=http
    p=$(app_cfg "$a" PORT)
    [[ "$b" == 0.0.0.0 ]] && b=127.0.0.1
    [[ "$b" == "::" ]] && b="::1"
    [[ "$b" == *:* ]] && b="[$b]"
    tls_on && scheme=https
    h=$(url_host "$(app_url "$a")"); [[ "$h" == *:* ]] && h="[$h]"
    # --insecure: this checks that our own proxy answers on this host, not whether the certificate is trusted
    curl -fsS -m 5 --noproxy '*' --insecure --connect-to "::$b:$p" -o /dev/null "$scheme://$h:$p/api/health" 2>/dev/null
}

wait_ready() {   # wait_ready APP...
    (( DRY_RUN )) && return 0
    local a c i bad=0
    for a in "$@"; do
        c=$(app_cfg "$a" CONTAINER)
        for (( i = 0; i < ${READY_TRIES:-60}; i++ )); do
            if app_answers "$a"; then log_ok "${APP_TITLE[$a]} is up and answering"; continue 2; fi
            [[ "$(container_state "$c")" =~ ^(exited|dead|absent)$ ]] && break
            (( $(container_restarts "$c") > 2 )) && break
            if gate_on && (( $(container_restarts "${CFG[PROXY_CONTAINER]}") > 2 )); then c=${CFG[PROXY_CONTAINER]}; break; fi
            sleep 2
        done
        log_error "${APP_TITLE[$a]} is not answering (container '$c' $(container_state "$c")). Last log lines:"
        docker logs --tail 25 "$c" 2>&1 | sed 's/^/    /' >&2 || true
        bad=1
    done
    return "$bad"
}

# -----------------------------------------------------------------------------
# IMAGES (pull or build), and removal of the ones they replace
# -----------------------------------------------------------------------------
source_ref() {   # version -> Git ref in the upstream repository
    if is_semver "$1"; then printf 'v%s' "$1"
    elif [[ "$1" == edge || "$1" == latest || "$1" == main ]]; then printf 'main'
    else printf '%s' "$1"; fi
}

build_app() {   # build_app APP [nocache]
    local a=$1 v ref url dir sha
    v=$(app_cfg "$a" VERSION); ref=$(source_ref "$v"); dir="${CFG[INSTALL_DIR]}/src/$a"
    url="$GITHUB_BASE/$(app_repo "$a")/archive/$ref.tar.gz"
    log_step "Build ${APP_TITLE[$a]} from source ($ref)"
    if (( DRY_RUN )); then run curl -fsSL "$url" -o "$dir.tar.gz"; run docker build -t "$(image_ref "$a")" "$dir"; return 0; fi
    install -d -m 0755 "${CFG[INSTALL_DIR]}/src"
    curl -fsSL --retry 3 -m 300 "$url" -o "$dir.tar.gz.part" || { rm -f "$dir.tar.gz.part"; die "Could not download $url (does version '$v' exist?)"; }
    mv -f "$dir.tar.gz.part" "$dir.tar.gz"
    safe_path "$dir" || die "Unsafe source folder $dir"
    rm -rf -- "$dir"; install -d -m 0755 "$dir"
    tar -xzf "$dir.tar.gz" -C "$dir" --strip-components=1 --no-same-owner
    sha=$(gzip -dc "$dir.tar.gz" 2>/dev/null | head -c 1024 | tr -d '\0' | grep -oaE 'comment=[0-9a-f]{40}' | cut -d= -f2) || sha=""
    rm -f -- "$dir.tar.gz"
    local -a cmd=(docker build -t "$(image_ref "$a")" --label "$LABEL=$SCRIPT_VERSION")
    [[ "${CFG[BUILD_NETWORK]}" != default ]] && cmd+=(--network "${CFG[BUILD_NETWORK]}")
    [[ "${2:-}" == nocache ]] && cmd+=(--no-cache --pull)
    if [[ "$a" == sofa ]]; then
        local av; av=$(sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "$dir/apps/web/package.json" | head -n1)
        cmd+=(--build-arg "APP_VERSION=${av:-$v}" --build-arg "GIT_COMMIT_SHA=${sha:-unknown}" "$dir")
    else
        [[ "${CFG[MEDIASHELF_YTDLP]}" == yes ]] && cmd+=(--build-arg INCLUDE_YTDLP=1)
        cmd+=(-f "$dir/docker/Dockerfile" "$dir")
    fi
    run_logged "${cmd[@]}" || die "Building ${APP_TITLE[$a]} failed (see $LOG_FILE)."
    log_ok "Built $(image_ref "$a")${sha:+ from commit ${sha:0:12}}"
}

# get_image APP [force]  -- have the wanted image on this host
get_image() {
    local a=$1 mode=${2:-} ref; ref=$(image_ref "$a")
    if [[ -z "$mode" ]] && docker image inspect "$ref" >/dev/null 2>&1; then log_ok "${APP_TITLE[$a]} image present: $ref"; return 0; fi
    (( DRY_RUN )) || disk_guard
    if [[ "$(app_source "$a")" == build ]]; then build_app "$a" "$mode"; return; fi
    log_step "Pull ${APP_TITLE[$a]} ($ref)"
    run_logged docker pull "$ref" || die "Could not pull $ref. Check the version, or build it here: --set $(app_key "$a" SOURCE) build"
}

get_images() {   # get_images [force]
    local a
    for a in $(enabled_apps); do get_image "$a" "${1:-}"; done
    if gate_on && { [[ -n "${1:-}" ]] || ! docker image inspect "${CFG[PROXY_IMAGE]}" >/dev/null 2>&1; }; then
        log_step "Pull the proxy (${CFG[PROXY_IMAGE]})"
        run_logged docker pull "${CFG[PROXY_IMAGE]}" || die "Could not pull ${CFG[PROXY_IMAGE]}."
    fi
    return 0
}

current_refs() { local a; for a in $(enabled_apps); do image_ref "$a"; printf '\n'; done; gate_on && printf '%s\n' "${CFG[PROXY_IMAGE]}"; return 0; }
images_file()  { printf '%s/images' "$SM_STATE_DIR"; }

# record_images  -- remember which images this installer brought in: "<ref> <id>" per line
record_images() {
    (( DRY_RUN )) && return 0
    local r id f; f=$(images_file); mkdir -p "$SM_STATE_DIR"
    while read -r r; do id=$(image_id "$r"); [[ -n "$id" ]] && printf '%s %s\n' "$r" "$id"; done < <(current_refs) >>"$f"
    sort -u -o "$f" "$f"
}

# prune_old_images  -- remove images from that list that are no longer current. Only images this installer
# brought in are considered, and docker itself refuses to remove one a container still uses.
prune_old_images() {
    local f r id cur n=0 kept=0; f=$(images_file)
    [[ -s "$f" ]] || { log_ok "No older images to remove"; return 0; }
    cur=$(while read -r r; do printf '%s %s\n' "$r" "$(image_id "$r")"; done < <(current_refs))
    local keep_lines=""
    while read -r r id; do
        [[ -z "$r" ]] && continue
        if grep -qxF "$r $id" <<<"$cur"; then keep_lines+="$r $id"$'\n'; continue; fi
        docker image inspect "$id" >/dev/null 2>&1 || continue                  # already gone
        if (( DRY_RUN )); then log_info "[dry-run] docker image rm $r ($id)"; continue; fi
        if awk '{print $2}' <<<"$cur" | grep -qxF "$id"; then                    # same image under an old tag
            docker image rm "$r" >/dev/null 2>&1 || true; continue
        fi
        # by tag when the tag still points at the old image, else by ID (a moved tag such as edge leaves it untagged)
        [[ "$(image_id "$r")" == "$id" ]] && { docker image rm "$r" >/dev/null 2>&1 || true; }
        if docker image inspect "$id" >/dev/null 2>&1 && ! docker image rm "$id" >/dev/null 2>&1; then kept=$((kept + 1)); keep_lines+="$r $id"$'\n'
        else n=$((n + 1)); fi
    done <"$f"
    (( DRY_RUN )) && return 0
    printf '%s' "$keep_lines" >"$f"
    log_ok "Superseded images removed: $n$( (( kept )) && printf ', still in use: %s' "$kept" || true)"
}

# -----------------------------------------------------------------------------
# DISK SPACE: warning at 10% free or less, report and cleanup
# -----------------------------------------------------------------------------
DISK_WARN_PCT=${DISK_WARN_PCT:-10}
DISK_MIN_GB=${DISK_MIN_GB:-4}
docker_root() { local d; d=$(docker info -f '{{.DockerRootDir}}' 2>/dev/null) || d=""; printf '%s' "${d:-/var/lib/docker}"; }
existing_dir() { local p=$1; while [[ ! -d "$p" && "$p" != / ]]; do p=$(dirname "$p"); done; printf '%s' "$p"; }

# disk_low_list -- "<mount> <avail> <size> <pct free>" for each filesystem in use here that is low
disk_low_list() {
    local p
    for p in "${CFG[DATA_DIR]}" "${CFG[INSTALL_DIR]}" "${CFG[BACKUP_DIR]}" "$(docker_root)" /; do
        df -P -k "$(existing_dir "$p")" 2>/dev/null | awk 'NR==2'
    done | awk -v w="$DISK_WARN_PCT" '!seen[$6]++ && $2 > 0 {
        free = $4 * 100 / $2
        if (free <= w) printf "%s %.1fG %.1fG %.0f\n", $6, $4/1048576, $2/1048576, free }'
}

disk_banner() {
    local low mnt avail size pct; low=$(disk_low_list) || true
    [[ -z "$low" ]] && return 0
    printf '\n  %s!! LOW DISK SPACE !!%s\n' "$R" "$NC"
    while read -r mnt avail size pct; do
        printf '  %s%s: %s free of %s (%s%%)%s\n' "$R" "$mnt" "$avail" "$size" "$pct" "$NC"
    done <<<"$low"
    printf '  Databases, updates and backups fail on a full disk. Press %sK%s for disk use and cleanup.\n' "$B" "$NC"
}

# disk_guard -- before a pull or build: warn when low, refuse when it would fail part-way
disk_guard() {
    local low avail droot; low=$(disk_low_list) || true
    [[ -n "$low" ]] && log_warn "Low disk space: $(tr '\n' ';' <<<"$low" | sed 's/;$//') (mount, free, size, % free). See --disk."
    droot=$(docker_root)
    avail=$(df -P -k "$(existing_dir "$droot")" 2>/dev/null | awk 'NR==2{print $4}')
    if [[ -n "$avail" ]] && (( avail < DISK_MIN_GB * 1048576 )); then
        die "Less than $DISK_MIN_GB GB free for Docker ($droot). Free some space first (menu K, or --cleanup)."
    fi
}

leftovers() {   # copies kept by restores and updates, which nothing deletes on its own
    find "$(dirname "${CFG[DATA_DIR]}")" -maxdepth 1 -type d -name "$(basename "${CFG[DATA_DIR]}").pre-restore-*" 2>/dev/null
    [[ -d "${CFG[BACKUP_DIR]}" ]] && find "${CFG[BACKUP_DIR]}" -maxdepth 1 -type f -name 'pre-update-*.tar.gz' 2>/dev/null
    return 0
}

disk_report() {
    log_step "Disk use"
    printf '\n  %sFree space%s\n' "$B" "$NC"
    df -h "$(existing_dir "${CFG[DATA_DIR]}")" "$(existing_dir "${CFG[BACKUP_DIR]}")" "$(existing_dir "$(docker_root)")" 2>/dev/null \
        | awk 'NR==1 || !seen[$NF]++' | sed 's/^/    /'
    printf '\n  %sData and backups%s\n' "$B" "$NC"
    { du -sh "${CFG[DATA_DIR]}"/*/ "${CFG[DATA_DIR]}/sofa/images" "${CFG[BACKUP_DIR]}" 2>/dev/null || true; } | sort -rh | sed 's/^/    /'
    local l; l=$(leftovers)
    [[ -n "$l" ]] && { printf '\n  %sSafety copies from restores and updates%s\n' "$B" "$NC"; while read -r p; do du -sh "$p" 2>/dev/null; done <<<"$l" | sed 's/^/    /'; }
    if docker_up; then
        printf '\n  %sDocker totals (all projects)%s\n' "$B" "$NC"; docker system df 2>/dev/null | sed 's/^/    /'
    fi
    printf '\n'
}

clear_image_cache() {
    local d; d="$(app_data sofa)/images"
    [[ -d "$d" ]] || { log_info "No image cache."; return 0; }
    confirm "Delete Sofa's cached posters ($(du -sh "$d" | cut -f1))? They download again when viewed." n || return 0
    safe_path "$d" || die "Unsafe path $d"
    run find "$d" -type f -delete
    log_ok "Sofa image cache cleared"
}

clear_leftovers() {
    local l p; l=$(leftovers)
    [[ -n "$l" ]] || { log_info "No safety copies to remove."; return 0; }
    sed 's/^/    /' <<<"$l"
    confirm "Delete these older copies of your data for good?" n || return 0
    while read -r p; do safe_path "$p" && run rm -rf -- "$p"; done <<<"$l"
    log_ok "Safety copies removed"
}

disk_cleanup_menu() {
    ensure_config
    disk_report
    local c
    printf '  %sCleanup%s (each asks first)\n' "$B" "$NC"
    printf '   1) Superseded Sofa / MediaShelf / proxy images   (only ones this installer brought in)\n'
    printf '   2) Sofa image cache                             (posters; re-downloaded when viewed)\n'
    printf '   3) Safety copies from restores and updates\n'
    printf '   4) Docker build cache older than 7 days         (all projects)\n'
    printf '   5) Docker images no container uses              (all projects; re-pulled when needed)\n'
    printf '   0) Back\n'
    if ! is_tty; then log_info "Run this in a terminal to choose a cleanup."; return 0; fi
    ask c "Choice" "0"
    case "$c" in
        1) if confirm "Remove superseded images?" y; then prune_old_images; fi ;;
        2) clear_image_cache ;;
        3) clear_leftovers ;;
        4) if confirm "Remove Docker build cache older than 7 days (all projects)?" n; then run_logged docker builder prune -f --filter until=168h; fi ;;
        5) if confirm "Remove every Docker image no container uses (all projects)?" n; then run_logged docker image prune -a -f; fi ;;
    esac
    return 0
}

# -----------------------------------------------------------------------------
# STACK
# -----------------------------------------------------------------------------
ensure_dirs() {
    log_step "Folders"
    resolve_ids
    local a d
    run install -d -m 0755 -o root -g root "${CFG[INSTALL_DIR]}"
    run install -d -m 0750 -o root -g "$PGID" "${CFG[DATA_DIR]}"
    for a in $(enabled_apps) $(gate_on && echo proxy proxy/data proxy/config); do
        d="${CFG[DATA_DIR]}/$a"
        run install -d -m 0700 -o "$PUID" -g "$PGID" "$d"
        # After a restore or a UID change the content must belong to the service account
        if [[ -d "$d" ]] && [[ -n "$(find "$d" ! -uid "$PUID" -print -quit 2>/dev/null)" ]]; then
            run chown -R "$PUID:$PGID" "$d"; log_info "Re-owned $d to $PUID:$PGID"
        fi
    done
    run install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    (( DRY_RUN )) || log_ok "Data ${CFG[DATA_DIR]} (account ${CFG[SERVICE_USER]})  backups ${CFG[BACKUP_DIR]}"
}

install_self() {
    [[ "$SCRIPT_PATH" == "$SM_INSTALL_BIN" ]] && return 0
    run install -m 0755 "$SCRIPT_PATH" "$SM_INSTALL_BIN"
    (( DRY_RUN )) || log_ok "Manage it later with: sudo $(basename "$SM_INSTALL_BIN")"
}

stack_up() {
    log_step "Start"
    check_ports
    login_hash
    run_compose_logged up -d --remove-orphans
    # shellcheck disable=SC2046
    wait_ready $(enabled_apps) || return 1
    show_urls
}

stack_apply() {   # stack_apply [force]   (force: pull again / rebuild without cache)
    preflight
    install_docker
    check_ports
    ensure_service_account
    secrets_init
    ensure_dirs
    get_images "${1:-}"
    write_compose
    install_self
    stack_up || die "Not everything came up; see the log lines above. Your data is untouched."
    record_images
    prune_old_images
    cron_apply
    dashboard_register
    state_set last_apply "$(date '+%F %T')"
}

stack_stop() {
    log_step "Stop"
    ensure_config
    [[ -f "$(compose_file)" ]] || { log_info "Not installed."; return 0; }
    run_compose_logged down
    log_ok "Stopped (data kept in ${CFG[DATA_DIR]})"
}

# Through compose, so changed settings and secrets are picked up (docker restart would keep the old ones)
stack_restart() {
    log_step "Restart"
    ensure_config
    write_compose
    login_hash
    run_compose_logged up -d --force-recreate --remove-orphans
    # shellcheck disable=SC2046
    wait_ready $(enabled_apps)
    show_urls
}

address_hint() {   # address_hint APP  -- when the main address is not one this stack serves by itself
    local u; u=$(app_url "$1")
    own_host "$(url_host "$u")" && [[ "${u%%://*}" == "$(own_scheme)" ]] && return 0
    if [[ "$u" == https://* ]] && ! tls_on; then
        log_info "            (HTTPS name: your reverse proxy sends it to $(host_addr):$(app_cfg "$1" PORT))"
    fi
    return 0
}

show_urls() {
    ensure_config
    local a u o r
    for a in $(enabled_apps); do
        u=$(app_url "$a")
        log_info "$(printf '%-11s' "${APP_TITLE[$a]}") ${B}$u${NC}$([[ "$a" == mediashelf ]] && login_on && printf '  (login: %s)' "${CFG[MEDIASHELF_LOGIN_USER]}")"
        if [[ "$a" == sofa ]]; then
            while read -r o; do [[ "$o" == "$u" ]] || log_info "$(printf '%-11s' '') $o"; done < <(sofa_origins)
        elif [[ "$u" != "$(lan_url "$a")" ]]; then log_info "$(printf '%-11s' '') $(lan_url "$a")"; fi
        address_hint "$a"
    done
    if app_on sofa && [[ "${CFG[SOFA_LAN_ACCESS]}" == yes && -n "${CFG[SOFA_OIDC_ISSUER_URL]}" ]]; then
        log_info "Single sign-on is set up, so Sofa accepts only its main address."
    fi
    if [[ "${CFG[TLS_MODE]}" == internal ]]; then
        log_info "Browsers warn until you trust this certificate authority: ${CFG[DATA_DIR]}/proxy/data/caddy/pki/authorities/local/root.crt"
    fi
    if app_on sofa && docker_up; then
        while read -r r; do
            [[ -n "$r" ]] && log_warn "Sofa refused a sign-in or sign-up from $r (the page only says Registration failed or Login failed). Is it yours? Menu A > 7."
        done < <(sofa_rejected)
    fi
    return 0
}

show_status() {
    log_step "Status"
    ensure_config
    local a c id
    row() { printf '    %-14s %s\n' "$1" "$2"; }
    row "Installer" "v$SCRIPT_VERSION"
    row "State" "$([[ -f "$(compose_file)" ]] && echo installed || echo 'not installed')  (last apply: $(state_get last_apply | grep . || echo never))"
    row "Data" "${CFG[DATA_DIR]}  $(du -sh "${CFG[DATA_DIR]}" 2>/dev/null | cut -f1 || true)"
    row "HTTPS" "${CFG[TLS_MODE]}$([[ "${CFG[TLS_MODE]}" == files && -r "${CFG[TLS_CERT_FILE]}" ]] && printf '  expires %s' "$(openssl x509 -in "${CFG[TLS_CERT_FILE]}" -noout -enddate 2>/dev/null | cut -d= -f2)")"
    row "Backups" "${CFG[BACKUP_FORMAT]}, daily: ${CFG[BACKUP_SCHEDULE]}, newest: $(list_backups | head -n1 | xargs -r basename | grep . || echo none)"
    row "Vault" "$([[ -f "$SECRETS_FILE" ]] && printf '%s (%s)' "$SECRETS_FILE" "$(secrets_file_backend)" || echo 'not created')"
    row "Dashboard" "$(dashboard_state)"
    for a in $ALL_APPS; do
        printf '\n    %s%s%s\n' "$B" "${APP_TITLE[$a]}" "$NC"
        app_on "$a" || { row "State" "turned off"; continue; }
        c=$(app_cfg "$a" CONTAINER)
        if docker_up; then
            row "Container" "$c: $(container_state "$c")$(app_answers "$a" && echo ', answering' || echo ', not answering')"
            id=$(docker inspect -f '{{.Image}}' "$c" 2>/dev/null | cut -c8-19) || id=""
            row "Image" "$(image_ref "$a")${id:+  ($id)}"
        else row "Container" "docker not running"; fi
    done
    printf '\n    %sAddresses%s\n' "$B" "$NC"
    show_urls
    printf '\n'
}

show_logs() {   # show_logs WHAT [N] [follow]
    ensure_config
    local w=$1 n=${2:-100} c
    case "$w" in sofa|mediashelf) c=$(app_cfg "$w" CONTAINER) ;; proxy) c=${CFG[PROXY_CONTAINER]} ;; *) die "Logs of what? sofa, mediashelf or proxy." ;; esac
    if [[ "${3:-}" == follow ]]; then docker logs -f --tail "$n" "$c"; else docker logs --tail "$n" "$c" 2>&1; fi
}

# -----------------------------------------------------------------------------
# UPDATES  (safety copy first, automatic roll back when the new version does not come up)
# -----------------------------------------------------------------------------
latest_release() {   # newest release version of APP, from the redirect of /releases/latest
    local u; u=$(curl -fsSL -m 20 -o /dev/null -w '%{url_effective}' "$GITHUB_BASE/$(app_repo "$1")/releases/latest" 2>/dev/null) || return 1
    u=${u##*/tag/v}
    is_semver "$u" && printf '%s' "$u"
}
version_newer() { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]; }

check_updates() {
    ensure_config
    log_step "Check for updates"
    local a v l
    for a in $(enabled_apps); do
        v=$(app_cfg "$a" VERSION)
        l=$(latest_release "$a") || { log_warn "${APP_TITLE[$a]}: could not ask GitHub"; continue; }
        if ! is_semver "$v"; then log_info "${APP_TITLE[$a]}: follows '$v' (newest release: $l). An update fetches '$v' again."
        elif version_newer "$l" "$v"; then log_info "${APP_TITLE[$a]}: $v installed, ${B}$l available${NC}"
        else log_ok "${APP_TITLE[$a]}: $v is the newest release"; fi
    done
}

app_snapshot() {   # app_snapshot APP OUT  -- the app must be stopped
    ( umask 077; tar -C "${CFG[DATA_DIR]}" --exclude="$1/images" -czf "$2" "$1" )
}
app_rollback_data() {   # put a snapshot back, keeping the image cache
    local d; d=$(app_data "$1")
    safe_path "$d" || die "Unsafe path $d"
    find "$d" -mindepth 1 -maxdepth 1 ! -name images -exec rm -rf -- {} +
    tar -C "${CFG[DATA_DIR]}" -xzpf "$2" --numeric-owner
}

update_app() {   # update_app APP [VERSION]
    local a=$1 want=${2:-} cur c oldref oldid newid snap oldimg=yes
    require_installed
    app_on "$a" || { log_info "${APP_TITLE[$a]} is turned off."; return 0; }
    docker_up || die "Docker is not running."
    cur=$(app_cfg "$a" VERSION); c=$(app_cfg "$a" CONTAINER)
    if [[ -z "$want" ]]; then
        want=$cur
        if is_semver "$cur"; then
            want=$(latest_release "$a") || die "Could not find the newest ${APP_TITLE[$a]} release on GitHub."
            version_newer "$want" "$cur" || { log_ok "${APP_TITLE[$a]} $cur is already the newest release"; return 0; }
        fi
    fi
    valid_version "$want" || die "Invalid version '$want'"
    if is_semver "$cur" && is_semver "$want" && version_newer "$cur" "$want"; then
        log_warn "$want is older than $cur. An older version may not be able to read the newer database."
        confirm "Go back to $want anyway?" n || return 0
    elif [[ "$cur" != "$want" ]] && ! is_semver "$cur"; then
        log_warn "Moving from '$cur' to '$want' can be a step back; an older version may not read the newer database."
        confirm "Continue?" y || return 0
    fi
    log_step "Update ${APP_TITLE[$a]}: $cur -> $want"
    # What the container runs now, which is not always what the local tag points at (e.g. after a manual docker pull)
    oldref=$(image_ref "$a"); oldid=$(docker inspect -f '{{.Image}}' "$c" 2>/dev/null) || oldid=$(image_id "$oldref")
    record_images
    if (( DRY_RUN )); then log_info "[dry-run] would fetch the image, copy the data, restart, and roll back on failure"; return 0; fi
    # A second tag keeps the old image reachable when a moving tag (edge, latest) is pulled over it
    if [[ -n "$oldid" ]] && ! docker tag "$oldid" "sofa-mediashelf/rollback-$a:previous" 2>/dev/null; then
        log_warn "The image the container runs is no longer stored on this host, so only its data can be rolled back."
        confirm "Update anyway?" y || return 0
        oldimg=""
    fi
    CFG[$(app_key "$a" VERSION)]=$want
    ( get_image "$a" force ) || { docker image rm "sofa-mediashelf/rollback-$a:previous" >/dev/null 2>&1 || true; die "Nothing was changed: ${APP_TITLE[$a]} $cur keeps running."; }
    newid=$(image_id "$(image_ref "$a")")
    if [[ "$cur" == "$want" && "$newid" == "$oldid" ]]; then
        docker image rm "sofa-mediashelf/rollback-$a:previous" >/dev/null 2>&1 || true
        log_ok "${APP_TITLE[$a]} is already up to date"; return 0
    fi
    snap="${CFG[BACKUP_DIR]}/pre-update-$a-$(date +%Y%m%d-%H%M%S).tar.gz"
    docker stop -t 30 "$c" >/dev/null 2>&1 || true
    if ! { need_space "${CFG[BACKUP_DIR]}" "$(app_data "$a")" && app_snapshot "$a" "$snap"; }; then
        rm -f -- "$snap"; [[ -n "$oldid" && -n "$oldimg" ]] && docker tag "$oldid" "$oldref"
        docker start "$c" >/dev/null; die "Could not make the safety copy, so nothing was updated."
    fi
    log_ok "Safety copy: $snap"
    if ( write_compose; run_compose_logged up -d --remove-orphans; wait_ready "$a" ); then
        save_config
        docker image rm "sofa-mediashelf/rollback-$a:previous" >/dev/null 2>&1 || true
        record_images
        prune_old_images
        # keep the two newest safety copies of this app
        find "${CFG[BACKUP_DIR]}" -maxdepth 1 -name "pre-update-$a-*.tar.gz" | sort -r | tail -n +3 | while read -r c; do rm -f -- "$c"; done
        log_ok "${APP_TITLE[$a]} updated to $want"
        return 0
    fi
    log_error "The new version did not come up. Rolling back to $cur."
    docker stop -t 30 "$c" >/dev/null 2>&1 || true
    record_images
    app_rollback_data "$a" "$snap"
    if [[ -z "$oldid" || -z "$oldimg" ]] && [[ "$cur" == "$want" ]]; then
        # Starting the same broken image again could damage the data that was just put back
        die "The previous data is back in place, but the previous image is gone, so ${APP_TITLE[$a]} is left stopped. Choose a version that works: --update $a VERSION (safety copy: $snap)"
    fi
    [[ -n "$oldid" && -n "$oldimg" ]] && docker tag "$oldid" "$oldref"
    CFG[$(app_key "$a" VERSION)]=$cur
    write_compose
    run_compose_logged up -d --remove-orphans
    docker image rm "sofa-mediashelf/rollback-$a:previous" >/dev/null 2>&1 || true
    if wait_ready "$a"; then prune_old_images; die "Rolled back: ${APP_TITLE[$a]} runs its previous version with its previous data."; fi
    die "The roll back did not come up either. Your data is in $snap."
}

update_all() { local a rc=0; for a in $(enabled_apps); do ( update_app "$a" ) || rc=1; load_config; done; return "$rc"; }

# -----------------------------------------------------------------------------
# DOCKER-DASHBOARD (optional): custom-app entries, so each app gets a name, a card and the certificate
# -----------------------------------------------------------------------------
dd_conf_value() { [[ -f "$DD_CONF_FILE" ]] && sed -n "s/^$1=//p" "$DD_CONF_FILE" | head -n1 | tr -d "'\""; return 0; }
dd_stacks_dir() { local d; d=$(dd_conf_value STACKS_DIR); printf '%s' "${d:-/opt/stacks}"; }
dd_app_conf()   { printf '%s/custom/%s/app.conf' "$(dd_stacks_dir)" "$1"; }
dd_present()    { command -v docker-dashboard >/dev/null 2>&1 || [[ -f "$DD_CONF_FILE" ]]; }

dashboard_state() {
    local a n=""
    for a in $ALL_APPS; do [[ -f "$(dd_app_conf "$a")" ]] && n+="${n:+, }$a"; done
    if [[ -n "$n" ]]; then printf 'registered: %s' "$n"
    elif dd_present; then printf 'docker-dashboard found, not registered (DASHBOARD_LINK=%s)' "${CFG[DASHBOARD_LINK]}"
    else printf 'docker-dashboard not on this host'; fi
}

render_dd_conf() {
    # docker-dashboard brings its own HTTPS, so it talks to the app directly; only the MediaShelf login needs our
    # proxy. The two entries must name different containers: the dashboard gives each container one network name.
    local a=$1 svc=$1 port=${APP_PORT[$1]} tls=no desc
    if [[ "$a" == mediashelf ]] && login_on; then svc=proxy; port=${GATE_PORT[$a]}; tls_on && tls=yes; fi
    if [[ "$a" == sofa ]]; then desc="Movie and TV tracker"; else desc="One shelf across your streaming services"; fi
    cat <<EOT
# Written by $SCRIPT_NAME v$SCRIPT_VERSION, which starts and updates the app itself (MANAGED='no').
# Remove the next line to keep your own edits: the installer then leaves this file alone.
# sofa-mediashelf-managed
TITLE='${APP_TITLE[$a]}'
ENABLED='yes'
KIND='app'
MANAGED='no'
PROJECT='$PROJECT_NAME'
CONTAINER=''
SUBDOMAIN='$(app_cfg "$a" SUBDOMAIN)'
SERVICE='$svc'
PORT='$port'
TLS='$tls'
FLAGS='ws'
UPSTREAM_URL=''
HOST_HEADER='proxy'
FALLBACK_URL='$(tls_on && echo https || echo http)://$(host_addr):$(app_cfg "$a" PORT)/'
DESCRIPTION='$desc'
EOT
}

dashboard_register() {
    ensure_config
    [[ "${CFG[DASHBOARD_LINK]}" == no ]] && return 0
    if ! dd_present; then
        [[ "${CFG[DASHBOARD_LINK]}" == yes ]] && log_warn "DASHBOARD_LINK=yes but docker-dashboard was not found on this host."
        return 0
    fi
    log_step "docker-dashboard"
    local a f changed=0
    for a in $ALL_APPS; do
        f=$(dd_app_conf "$a")
        if [[ -f "$f" ]] && ! grep -qx '# sofa-mediashelf-managed' "$f"; then log_ok "$f was edited by hand; left alone"; continue; fi
        if ! app_on "$a"; then [[ -f "$f" ]] && { run rm -f -- "$f"; run rmdir --ignore-fail-on-non-empty "$(dirname "$f")"; changed=1; }; continue; fi
        if [[ -f "$f" ]] && diff -q <(render_dd_conf "$a") "$f" >/dev/null 2>&1; then continue; fi
        render_dd_conf "$a" | write_file "$f" 644 root:root; changed=1
    done
    if (( changed )); then log_ok "Entries written. Activate them with: ${B}sudo docker-dashboard --apply${NC}"; else log_ok "Entries up to date"; fi
}

# -----------------------------------------------------------------------------
# SCHEDULE (cron): daily backup, nightly certificate pickup
# -----------------------------------------------------------------------------
cron_apply() {
    local t=${CFG[BACKUP_SCHEDULE]} body=""
    if [[ "$t" != off ]]; then
        [[ "${CFG[BACKUP_FORMAT]}" == portable && -z "${CFG[BACKUP_PASSPHRASE_FILE]}" ]] \
            && log_warn "Daily portable backups need BACKUP_PASSPHRASE_FILE; without it they will fail."
        body+="$((10#${t##*:})) $((10#${t%%:*})) * * * root $SM_INSTALL_BIN --backup >/dev/null 2>&1"$'\n'
    fi
    [[ "${CFG[TLS_MODE]}" == files ]] && body+="41 4 * * * root $SM_INSTALL_BIN --cert-refresh >/dev/null 2>&1"$'\n'
    if [[ -z "$body" ]]; then
        if [[ -f "$CRON_FILE" ]]; then run rm -f -- "$CRON_FILE"; log_ok "Scheduled jobs removed"; fi
        return 0
    fi
    printf '# Written by %s; results are in %s\nSHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n%s' \
        "$SCRIPT_NAME" "$SM_LOG_DIR" "$body" | write_file "$CRON_FILE" 644 root:root
    command -v cron >/dev/null 2>&1 || command -v crond >/dev/null 2>&1 || log_warn "No cron daemon found (apt install cron): scheduled jobs will not run."
    (( DRY_RUN )) || log_ok "Schedule: $CRON_FILE (backup: $t$([[ "${CFG[TLS_MODE]}" == files ]] && echo ', certificate pickup: 04:41'))"
}

# -----------------------------------------------------------------------------
# BACKUP / RESTORE
# -----------------------------------------------------------------------------
readonly PORTABLE_MAGIC="SM-BACKUP v1 portable"
readonly PORTABLE_ITER=600000
readonly PASSPHRASE_MIN=12

get_passphrase() {
    local __var=$1 mode=$2 __p="" __src="" __b=""
    if [[ -n "$PASSPHRASE_FILE_OPT" ]]; then __src=$PASSPHRASE_FILE_OPT
    elif [[ -n "${SM_BACKUP_PASSPHRASE:-}" ]]; then __p=$SM_BACKUP_PASSPHRASE
    elif [[ -n "${CFG[BACKUP_PASSPHRASE_FILE]:-}" && -f "${CFG[BACKUP_PASSPHRASE_FILE]}" ]]; then __src=${CFG[BACKUP_PASSPHRASE_FILE]}
    fi
    if [[ -n "$__src" ]]; then
        [[ -r "$__src" ]] || die "Cannot read passphrase file $__src"
        [[ "$(stat -c %a "$__src")" =~ ^[4-7]00$ ]] || log_warn "$__src is readable by others; chmod 600 it."
        IFS= read -r __p <"$__src" || true
    elif [[ -z "$__p" ]]; then
        is_tty || die "A portable backup needs a passphrase: --passphrase-file FILE, SM_BACKUP_PASSPHRASE, or BACKUP_PASSPHRASE_FILE."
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

portable_encrypt() {
    printf '%s kdf=pbkdf2-sha256 iter=%s cipher=aes-256-cbc\n' "$PORTABLE_MAGIC" "$PORTABLE_ITER"
    openssl enc -aes-256-cbc -pbkdf2 -iter "$PORTABLE_ITER" -md sha256 -salt -pass fd:3 3<<<"$1"
}

is_portable_backup() { [[ "$(head -c ${#PORTABLE_MAGIC} "$1" 2>/dev/null)" == "$PORTABLE_MAGIC" ]]; }

portable_decrypt() {
    local hdr iter
    hdr=$(head -n1 "$1")
    [[ "$hdr" == "$PORTABLE_MAGIC "* ]] || return 1
    iter=$(sed -n 's/.* iter=\([0-9]*\).*/\1/p' <<<"$hdr")
    [[ "$iter" =~ ^[0-9]+$ ]] || return 1
    tail -c +$(( ${#hdr} + 2 )) "$1" | openssl enc -d -aes-256-cbc -pbkdf2 -iter "$iter" -md sha256 -pass fd:3 3<<<"$2"
}

list_backups() {   # newest first, both formats
    [[ -d "${CFG[BACKUP_DIR]}" ]] || return 0
    find "${CFG[BACKUP_DIR]}" -maxdepth 1 -type f \( -name 'sofa-mediashelf-*.tar.gz' -o -name 'sofa-mediashelf-*.smbak' \) \
        -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2-
}
prune_backups() {
    local old
    while IFS= read -r old; do rm -f -- "$old"; log_info "Pruned $old"; done < <(list_backups | tail -n +$(( CFG[BACKUP_KEEP] + 1 )))
}

# need_space DEST SRC  -- room for an uncompressed copy of SRC (without the image cache)?
need_space() {
    local need have
    need=$(du -sk --exclude='sofa/images' --exclude='images' "$2" 2>/dev/null | cut -f1)
    [[ "${CFG[BACKUP_IMAGES]}" == yes ]] && need=$(du -sk "$2" 2>/dev/null | cut -f1)
    have=$(df -P -k "$(existing_dir "$1")" | awk 'NR==2{print $4}')
    (( have > ${need:-0} + 51200 )) && return 0
    log_error "Not enough free space in $1: needs about $(( ${need:-0} / 1024 + 50 )) MB, has $(( have / 1024 )) MB."
    return 1
}

# The databases are copied with the apps stopped, which takes seconds and is always consistent.
stop_for_backup() {
    trap cleanup_tmp EXIT      # also inside the menu's subshell: whatever happens, the apps start again
    local a c
    for a in $(enabled_apps); do
        c=$(app_cfg "$a" CONTAINER)
        if [[ "$(container_state "$c")" == running ]]; then STOPPED_FOR_BACKUP+=" $c"; docker stop -t 30 "$c" >/dev/null; fi
    done
    [[ -n "$STOPPED_FOR_BACKUP" ]] && log_info "Paused:$STOPPED_FOR_BACKUP"
    return 0
}
resume_after_backup() {
    [[ -n "$STOPPED_FOR_BACKUP" ]] || return 0
    # shellcheck disable=SC2086
    if docker start $STOPPED_FOR_BACKUP >/dev/null; then log_info "Started again:$STOPPED_FOR_BACKUP"
    else log_error "Could not restart:$STOPPED_FOR_BACKUP"; fi
    STOPPED_FOR_BACKUP=""
}

do_backup() {
    ensure_config
    local fmt=${BACKUP_FORMAT_OPT:-${CFG[BACKUP_FORMAT]}} pp="" out x
    log_step "Backup ($fmt)"
    [[ -d "${CFG[DATA_DIR]}" ]] || die "Nothing to back up (${CFG[DATA_DIR]} missing)."
    out="${CFG[BACKUP_DIR]}/sofa-mediashelf-$(date +%Y%m%d-%H%M%S)"
    if (( DRY_RUN )); then log_info "[dry-run] would pause the apps, write $out.*, and start them again"; return 0; fi
    load_secrets
    [[ "$fmt" == portable ]] && get_passphrase pp new          # ask before anything stops
    install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    need_space "${CFG[BACKUP_DIR]}" "${CFG[DATA_DIR]}" || die "No backup made."
    local -a ex=()
    [[ "${CFG[BACKUP_IMAGES]}" == yes ]] || ex=(--exclude='sofa/images/*')
    trap cleanup_tmp EXIT
    WORK_TMP=$(mktemp -d "${CFG[BACKUP_DIR]}/.stage.XXXXXX")
    mkdir -p "$WORK_TMP/b/data"
    stop_for_backup
    # the certificate copy is not needed: it is taken again from TLS_CERT_FILE
    ( cd "${CFG[DATA_DIR]}" && for x in $ALL_APPS proxy; do [[ -d "$x" ]] && printf '%s\n' "$x"; done ) \
        | tar -C "${CFG[DATA_DIR]}" "${ex[@]}" --exclude='proxy/tls' -cf - -T - | tar -C "$WORK_TMP/b/data" -xf -
    resume_after_backup
    cp "$CONF_FILE" "$WORK_TMP/b/host.conf"
    if [[ "$fmt" == portable ]]; then
        ( umask 077; for x in "${!SECRETS[@]}"; do printf '%s=%s\n' "$x" "$(printf '%s' "${SECRETS[$x]}" | base64 -w0)"; done >"$WORK_TMP/b/secrets.env" )
    else
        if [[ -f "$SECRETS_FILE" ]]; then cp -p "$SECRETS_FILE" "$WORK_TMP/b/secrets.enc"; fi
        if [[ -f "$KEY_FILE" ]]; then cp -p "$KEY_FILE" "$WORK_TMP/b/secrets.key"; fi
    fi
    printf 'format=1\nkind=%s\ncreated=%s\nhost=%s\ninstaller=%s\nsofa=%s\nmediashelf=%s\n' "$fmt" "$(date '+%F %T %z')" \
        "$(hostname -s)" "$SCRIPT_VERSION" "${CFG[SOFA_VERSION]}" "${CFG[MEDIASHELF_VERSION]}" >"$WORK_TMP/b/manifest"
    ( cd "$WORK_TMP/b" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum >SHA256SUMS )
    if [[ "$fmt" == portable ]]; then
        out+=.smbak
        ( umask 077; tar -C "$WORK_TMP/b" --numeric-owner -czf - . | portable_encrypt "$pp" >"$out.part" ) || { rm -f -- "$out.part"; die "Encrypting the backup failed."; }
    else
        out+=.tar.gz
        ( umask 077; tar -C "$WORK_TMP/b" --numeric-owner -czf "$out.part" . ) || { rm -f -- "$out.part"; die "Writing the backup failed."; }
    fi
    mv -f -- "$out.part" "$out"; chmod 600 "$out"
    rm -rf -- "$WORK_TMP"; WORK_TMP=""
    log_ok "Backup written: $out ($(du -h "$out" | cut -f1))"
    if [[ "$fmt" == portable ]]; then
        log_warn "Without the passphrase this backup cannot be restored. Store the passphrase somewhere else."
    else
        log_warn "It holds your databases and the vault: keep it private."
        [[ "$(secrets_file_backend)" == systemd-creds ]] && log_warn "Its vault opens on THIS host only. For another host use --backup --portable."
    fi
    prune_backups
}

do_restore() {
    local file=$1 pp kind line k keep fresh=0 st saved
    [[ -f "$file" ]] || die "No such file: $file"
    log_step "Restore from $file"
    ensure_config
    command -v openssl >/dev/null 2>&1 || die "openssl is needed (apt-get install openssl)."
    trap cleanup_tmp EXIT
    WORK_TMP=$(mktemp -d "$(existing_dir "$(dirname "${CFG[DATA_DIR]}")")/.sm-restore.XXXXXX"); chmod 700 "$WORK_TMP"; st=$WORK_TMP
    if is_portable_backup "$file"; then
        get_passphrase pp existing
        portable_decrypt "$file" "$pp" 2>/dev/null | tar -xzf - -C "$st" --no-same-owner 2>/dev/null \
            || die "Cannot decrypt $file: wrong passphrase, or the file is damaged."
    else
        tar -xzf "$file" -C "$st" --no-same-owner || die "Not a readable backup: $file"
    fi
    [[ -f "$st/manifest" && -d "$st/data" && -f "$st/SHA256SUMS" && -f "$st/host.conf" ]] || die "$file is not a complete backup made by this installer."
    [[ -z "$(find "$st" ! -type f ! -type d -print -quit)" ]] || die "The backup contains links or special files; refusing."
    ( cd "$st" && sha256sum --quiet -c SHA256SUMS ) >/dev/null 2>&1 || die "Checksum mismatch: the backup is damaged."
    kind=$(sed -n 's/^kind=//p' "$st/manifest")
    log_ok "Checked: made on $(sed -n 's/^host=//p' "$st/manifest") at $(sed -n 's/^created=//p' "$st/manifest") (Sofa $(sed -n 's/^sofa=//p' "$st/manifest"), MediaShelf $(sed -n 's/^mediashelf=//p' "$st/manifest"))"

    # Open the backup's secrets before touching anything
    if [[ "$kind" == portable ]]; then
        SECRETS=()
        while IFS= read -r line; do
            [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
            k=${BASH_REMATCH[1]}
            in_list "$k" "${SECRET_KEYS[@]}" && SECRETS[$k]=$(printf '%s' "${BASH_REMATCH[2]}" | base64 -d)
        done <"$st/secrets.env"
    elif [[ -f "$st/secrets.enc" ]]; then
        local sf=$SECRETS_FILE kf=$KEY_FILE
        SECRETS_FILE="$st/secrets.enc"; KEY_FILE="$st/secrets.key"; SECRETS_LOADED=0
        load_secrets
        SECRETS_FILE=$sf; KEY_FILE=$kf
    fi
    SECRETS_LOADED=1

    [[ -f "$CONF_FILE" ]] || fresh=1
    if (( fresh )); then log_info "Nothing installed here yet: using the backup's settings."
    else log_info "Keeping this host's settings; restoring data, versions and secrets."; fi
    log_warn "This replaces the data of both apps in ${CFG[DATA_DIR]}. The current data is kept beside it."
    confirm_typed RESTORE || { log_info "Cancelled."; return 0; }
    (( DRY_RUN )) && { log_info "[dry-run] would stop, swap the data and start"; return 0; }

    saved=$CONF_FILE; CONF_FILE="$st/host.conf"
    if (( fresh )); then
        load_config
        CFG[SERVICE_UID]=""; CFG[SERVICE_GID]=""; CFG[SECRETS_BACKEND]=auto; CFG[TIMEZONE]=$(detect_timezone)
        if [[ ! "${CFG[BIND_ADDRESS]}" =~ ^(0\.0\.0\.0|::|127\.0\.0\.1|::1)$ ]] && ! ip -o addr show 2>/dev/null | grep -qwF -- "${CFG[BIND_ADDRESS]}"; then
            log_warn "BIND_ADDRESS ${CFG[BIND_ADDRESS]} is not on this host; using 0.0.0.0."; CFG[BIND_ADDRESS]=0.0.0.0
        fi
        if [[ "${CFG[TLS_MODE]}" == files && ! -r "${CFG[TLS_CERT_FILE]}" ]]; then
            log_warn "The certificate ${CFG[TLS_CERT_FILE]} is not on this host; HTTPS uses Caddy's own CA until you set it."; CFG[TLS_MODE]=internal
        fi
    else   # the databases belong to the versions they were made with
        local -A mine=(); for k in "${CONF_KEYS[@]}"; do mine[$k]=${CFG[$k]}; done
        load_config
        mine[SOFA_VERSION]=${CFG[SOFA_VERSION]}; mine[MEDIASHELF_VERSION]=${CFG[MEDIASHELF_VERSION]}
        for k in "${CONF_KEYS[@]}"; do CFG[$k]=${mine[$k]}; done
    fi
    CONF_FILE=$saved; CONFIG_LOADED=1

    preflight; install_docker
    if [[ -f "$(compose_file)" ]]; then stack_stop || true; fi
    keep="${CFG[DATA_DIR]}.pre-restore-$(date +%Y%m%d-%H%M%S)"
    if [[ -d "${CFG[DATA_DIR]}" ]]; then mv "${CFG[DATA_DIR]}" "$keep"; log_info "Previous data moved to $keep"; fi
    install -d -m 0755 "$(dirname "${CFG[DATA_DIR]}")"
    install -d -m 0750 "${CFG[DATA_DIR]}"
    tar -C "$st/data" -cf - . | tar -C "${CFG[DATA_DIR]}" -xf - --no-same-owner
    install -d -m 0700 "$SM_CONF_DIR"
    save_secrets              # sealed again with this host's own backend
    save_config
    stack_apply
    rm -rf -- "$WORK_TMP"; WORK_TMP=""
    log_ok "Restore complete"
}

# -----------------------------------------------------------------------------
# UNINSTALL
# -----------------------------------------------------------------------------
uninstall_stack() {
    log_step "Uninstall"
    ensure_config
    log_warn "Removes both apps' containers and images, the compose file and the schedule."
    log_info "Data (${CFG[DATA_DIR]}), settings and the vault are kept unless you also purge them. To drop only one app: --set SOFA_ENABLED no, then --apply."
    confirm_typed UNINSTALL || { log_info "Cancelled."; return 0; }
    local a f r
    if docker_up; then
        if [[ -f "$(compose_file)" ]]; then run_compose_logged down || true; fi
        while read -r r; do run docker image rm "$r" >/dev/null 2>&1 || log_info "Image kept (in use elsewhere, or already gone): $r"; done < <(current_refs)
    fi
    for a in $ALL_APPS; do
        f=$(dd_app_conf "$a")
        if [[ -f "$f" ]] && grep -qx '# sofa-mediashelf-managed' "$f"; then run rm -f -- "$f"; run rmdir --ignore-fail-on-non-empty "$(dirname "$f")"; fi
    done
    safe_path "${CFG[INSTALL_DIR]}/src" && run rm -rf -- "${CFG[INSTALL_DIR]}/src"
    run rm -f -- "$(compose_file)" "$(caddy_file)" "$CRON_FILE" "$SM_INSTALL_BIN" "$(images_file)"
    log_ok "Sofa and MediaShelf removed"
    if confirm "Also delete all data, settings and the vault?" n || [[ "$PURGE_OPT" == 1 ]]; then
        log_warn "This is permanent. Backups in ${CFG[BACKUP_DIR]} are kept."
        CONFIRM_KEYWORD=$([[ "$PURGE_OPT" == 1 ]] && echo PURGE-DATA || true)
        if confirm_typed PURGE-DATA; then
            safe_path "${CFG[DATA_DIR]}" && run rm -rf -- "${CFG[DATA_DIR]}"
            while read -r r; do safe_path "$r" && run rm -rf -- "$r"; done < <(leftovers | grep -F '.pre-restore-' || true)
            run rm -f -- "$CONF_FILE" "$SECRETS_FILE" "$KEY_FILE" "$SM_CONF_DIR/initial-mediashelf-password"
            run rmdir --ignore-fail-on-non-empty "${CFG[INSTALL_DIR]}" "$SM_CONF_DIR" 2>/dev/null || true
            run rm -rf -- "$SM_STATE_DIR"
            log_ok "Data and settings deleted"
        fi
    fi
    if id "${CFG[SERVICE_USER]}" >/dev/null 2>&1 && confirm "Remove the service account '${CFG[SERVICE_USER]}'?" n; then
        run userdel "${CFG[SERVICE_USER]}" || true
    fi
    return 0
}

# -----------------------------------------------------------------------------
# INSTALL WIZARD
# -----------------------------------------------------------------------------
# ask_valid KEY "Prompt"  -- '-' clears an optional value
ask_valid() {
    local k=$1 p=$2 v
    while :; do
        ask v "$p" "${CFG[$k]}"
        [[ "$v" == - ]] && v=""
        [[ "$k" == *_URL ]] && v=${v%/}
        [[ "$k" == MEDIASHELF_COUNTRY ]] && v=${v^^}
        validate_key "$k" "$v" && { CFG[$k]=$v; return 0; }
        log_warn "Invalid value for $k (${CONF_HELP[$k]})"
        if (( ASSUME_YES )) || ! is_tty; then die "Invalid value '$v' for $k"; fi
    done
}

ask_yesno() { if confirm "$2" "$([[ "${CFG[$1]}" == yes ]] && echo y || echo n)"; then CFG[$1]=yes; else CFG[$1]=no; fi; }

wizard_apps() {
    printf '\n  %sApps%s\n' "$B" "$NC"
    ask_yesno SOFA_ENABLED       "Install Sofa (movie and TV tracker)?"
    ask_yesno MEDIASHELF_ENABLED "Install MediaShelf (one shelf across your streaming services)?"
    [[ -n "$(enabled_apps)" ]] || { log_warn "Pick at least one."; is_tty && wizard_apps; }
    return 0
}

wizard_network() {
    printf '\n  %sAddresses%s\n' "$B" "$NC"
    local a k p other=""
    ask_valid BIND_ADDRESS "Publish on (0.0.0.0 = whole network, 127.0.0.1 = only this host's own proxy)"
    for a in $(enabled_apps); do
        k=$(app_key "$a" PORT); p=${CFG[$k]}
        if ! port_free "$p" || [[ "$p" == "$other" ]]; then
            log_info "Port $p is taken by $(port_owner "$p" | grep . || echo 'another program'); suggesting the next free one."
            p=$((p + 1)); while ! port_free "$p" || [[ "$p" == "$other" ]]; do p=$((p + 1)); done; CFG[$k]=$p
        fi
        ask_valid "$k" "${APP_TITLE[$a]} port"
        other=${CFG[$k]}
    done
}

wizard_tls() {
    printf '\n  %sHTTPS%s (Spotify/Google sign-in, installing as an app and offline use need it)\n' "$B" "$NC"
    printf '   off       plain HTTP, or HTTPS comes from a reverse proxy you already run\n'
    printf '   files     your own certificate, e.g. a wildcard (picked up again every night after renewal)\n'
    printf '   internal  a certificate made here; browsers warn until you trust it\n'
    ask_valid TLS_MODE "HTTPS mode"
    if [[ "${CFG[TLS_MODE]}" == files ]]; then
        ask_valid TLS_CERT_FILE "Certificate with chain (PEM)"
        ask_valid TLS_KEY_FILE  "Private key (PEM)"
    fi
    printf '\n  %sNames%s: the exact address you type in the browser, e.g. https://sofa.example.com ("-" = use this host'"'"'s IP)\n' "$B" "$NC"
    local a k dom; dom=$(dd_conf_value DOMAIN)
    for a in $(enabled_apps); do
        k=$(app_key "$a" URL)
        if [[ -z "${CFG[$k]}" && -n "$dom" && "${CFG[DASHBOARD_LINK]}" != no ]] && dd_present; then CFG[$k]="https://$(app_cfg "$a" SUBDOMAIN).$dom"; fi
        ask_valid "$k" "${APP_TITLE[$a]} address"
    done
    app_on sofa && ask_lan_access
    return 0
}

ask_lan_access() {
    [[ "$(app_url sofa)" == "$(lan_url sofa)" ]] && return 0
    ask_yesno SOFA_LAN_ACCESS "Also accept Sofa sign-ins at $(lan_url sofa)?"
}

choose_host_ip() {
    local -a ips; local i c cur; mapfile -t ips < <(host_ips); cur=$(detect_ip)
    printf '\n   0) Detect it each time (now: %s)\n' "${cur:-none found}"
    for i in "${!ips[@]}"; do printf '   %s) %s\n' "$((i + 1))" "${ips[$i]}"; done
    ask c "This host's address" 0
    if [[ "$c" == 0 ]]; then CFG[HOST_IP]=""
    elif [[ "$c" =~ ^[0-9]+$ ]] && (( c >= 1 && c <= ${#ips[@]} )); then CFG[HOST_IP]=${ips[$((c - 1))]}
    elif valid_bind "$c"; then CFG[HOST_IP]=$c
    else log_warn "Not an address: $c"; fi
}

# menu_addresses  -- which addresses work, and the usual ways to change that
menu_addresses() {
    ensure_config
    local ch r
    while :; do
        printf '\n  %sAddresses%s   host IP %s%s, Sofa port %s, MediaShelf port %s\n\n' "$B" "$NC" "$(host_addr)" \
            "$([[ -z "${CFG[HOST_IP]}" ]] && echo ' (detected)')" "${CFG[SOFA_PORT]}" "${CFG[MEDIASHELF_PORT]}"
        show_urls
        printf '\n   1) Use this host'"'"'s IP and port for both apps (automatic)\n'
        printf '   2) Use a name for Sofa, e.g. https://sofa.example.com\n'
        printf '   3) Use a name for MediaShelf\n'
        printf '   4) Accept Sofa sign-ins at the IP and port as well   [%s]\n' "${CFG[SOFA_LAN_ACCESS]}"
        printf '   5) Choose the host IP                                [%s]\n' "${CFG[HOST_IP]:-automatic}"
        printf '   6) Change ports\n'
        printf '   7) Accept an address Sofa refused\n'
        printf '   A) Save and apply   0) Back (discard unsaved)\n'
        read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) CFG[SOFA_URL]=""; CFG[MEDIASHELF_URL]="" ;;
            2) ask_valid SOFA_URL "Sofa address ('-' = automatic)" ;;
            3) ask_valid MEDIASHELF_URL "MediaShelf address ('-' = automatic)" ;;
            4) if [[ "${CFG[SOFA_LAN_ACCESS]}" == yes ]]; then CFG[SOFA_LAN_ACCESS]=no; else CFG[SOFA_LAN_ACCESS]=yes; fi ;;
            5) choose_host_ip ;;
            6) wizard_network ;;
            7) accept_refused ;;
            a) check_config_consistency && { save_config; menu_action stack_apply; return 0; } ;;
            0|"") CONFIG_LOADED=0; load_config; return 0 ;;
        esac
    done
}

# accept_refused  -- asks for each one: the log only shows what a browser claimed, so you confirm it is yours
accept_refused() {
    local r n=0; local -a list
    docker_up || { log_warn "Docker is not running."; return 0; }
    mapfile -t list < <(sofa_rejected)
    for r in "${list[@]}"; do
        [[ -n "$r" ]] || continue
        n=1
        if [[ "${r%%://*}" == "$(own_scheme)" ]] && own_host "$(url_host "$r")"; then
            confirm "$r is this host. Accept its IP and port?" y && CFG[SOFA_LAN_ACCESS]=yes
        else
            confirm "Is $r your own address for Sofa? It becomes the main address." n && CFG[SOFA_URL]=$r
        fi
    done
    (( n )) || log_info "Sofa has not refused any address since it last started."
    return 0
}

addresses_cli() {
    log_step "Addresses"
    show_urls
    printf '\n'
    log_info "Automatic, IP and port:   --set SOFA_URL \"\""
    log_info "A name:                   --set SOFA_URL https://sofa.example.com"
    log_info "IP and port besides it:   --set SOFA_LAN_ACCESS yes      then --apply"
}

wizard_login() {
    app_on mediashelf || return 0
    printf '\n  %sMediaShelf login%s (MediaShelf has none; Sofa has its own accounts)\n' "$B" "$NC"
    ask_valid MEDIASHELF_LOGIN_USER "Login name ('-' = no login)"
    if ! login_on; then log_warn "No login: anyone on the network can use MediaShelf and the accounts you connect to it."; return 0; fi
    ask_yesno MEDIASHELF_CLIPPER "Let the MediaShelf clipper browser extension add to your lists without the login?"
    load_secrets
    if [[ -z "${SECRETS[MEDIASHELF_PASS]:-}" ]] || confirm "Change the password?" n; then set_login_password; fi
}

wizard_mediashelf() { app_on mediashelf || return 0; ask_valid MEDIASHELF_COUNTRY "Country for streaming availability (two letters)"; }

wizard_paths() {
    printf '\n  %sPaths%s\n' "$B" "$NC"
    ask_valid INSTALL_DIR "Install folder"
    ask_valid DATA_DIR    "Data folder"
    ask_valid BACKUP_DIR  "Backup folder"
}

wizard_sources() {
    printf '\n  %sImages%s: pull = published image, build = compile from the GitHub source here (Sofa needs about 4 GB RAM)\n' "$B" "$NC"
    local a
    for a in $(enabled_apps); do
        ask_valid "$(app_key "$a" SOURCE)"  "${APP_TITLE[$a]} source (pull|build)"
        ask_valid "$(app_key "$a" VERSION)" "${APP_TITLE[$a]} version"
    done
    app_on mediashelf && ask_yesno MEDIASHELF_YTDLP "Add yt-dlp to MediaShelf for YouTube search (always builds here)?"
    return 0
}

wizard_sso() {
    printf '\n  %sSofa single sign-on%s (OpenID Connect; "-" turns it off)\n' "$B" "$NC"
    log_info "Callback URL for your identity provider: $(app_url sofa)/api/auth/oauth2/callback/oidc"
    ask_valid SOFA_OIDC_ISSUER_URL "Issuer URL"
    if [[ -z "${CFG[SOFA_OIDC_ISSUER_URL]}" ]]; then CFG[SOFA_OIDC_CLIENT_ID]=""; CFG[SOFA_DISABLE_PASSWORD_LOGIN]=no; return 0; fi
    ask_valid SOFA_OIDC_CLIENT_ID "Client ID"
    ask_valid SOFA_OIDC_PROVIDER_NAME "Button label"
    ask_yesno SOFA_OIDC_AUTO_REGISTER "Create Sofa accounts on first sign-in?"
    ask_yesno SOFA_DISABLE_PASSWORD_LOGIN "Hide Sofa's password form?"
    load_secrets
    if [[ -z "${SECRETS[SOFA_OIDC_CLIENT_SECRET]:-}" ]] || confirm "Replace the client secret?" n; then set_oidc_secret; fi
}
set_oidc_secret() {
    local s=""
    if is_tty; then ask_secret s "Client secret (hidden)"; else IFS= read -r s || true; fi
    [[ -n "$s" ]] || { log_warn "No client secret entered."; return 0; }
    set_secret SOFA_OIDC_CLIENT_SECRET "$s"
}

wizard_backup() {
    printf '\n  %sBackups%s\n' "$B" "$NC"
    ask_valid BACKUP_SCHEDULE "Daily backup at HH:MM, or off"
    ask_valid BACKUP_KEEP "Backups to keep"
    ask_valid BACKUP_FORMAT "Format (host|portable)"
    [[ "${CFG[BACKUP_FORMAT]}" == portable ]] && ask_valid BACKUP_PASSPHRASE_FILE "Passphrase file for unattended backups"
    return 0
}

full_install() {
    log_step "Install / reconfigure"
    ensure_config
    [[ -f "$CONF_FILE" ]] && log_info "Existing settings found; press Enter to keep each value."
    detect_os; ensure_prereqs          # the port check below needs ss
    wizard_apps
    wizard_network
    wizard_tls
    wizard_mediashelf
    wizard_login
    wizard_tmdb
    wizard_paths
    wizard_backup
    save_config
    stack_apply
    log_step "Done"
    show_urls
    app_on sofa && log_info "Sofa: open it now and create your account. The first account becomes the admin, and sign-up then closes."
    app_on mediashelf && log_info "MediaShelf: its setup asks for your country and which services you subscribe to. The TMDB key is already in place."
    return 0
}

require_installed() {
    ensure_config
    [[ -f "$(compose_file)" ]] || die "Not installed yet (menu 1 / --install)."
}

# -----------------------------------------------------------------------------
# MENUS
# -----------------------------------------------------------------------------
menu_settings() {
    ensure_config
    while :; do
        printf '\n  %sSettings%s   (changes take effect with A)\n' "$B" "$NC"
        printf '   1) Apps on/off        2) Ports and bind address   3) HTTPS and names\n'
        printf '   4) MediaShelf login   5) TMDB token               6) Sofa single sign-on\n'
        printf '   7) Images: pull/build, versions, yt-dlp           8) Backups\n'
        printf '   9) Paths              D) Addresses                E) Edit one setting   V) View all\n'
        printf '   A) Save and apply     W) Save only                0) Back (discard unsaved)\n'
        local ch k v; read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) wizard_apps ;;
            2) wizard_network ;;
            3) wizard_tls ;;
            4) wizard_login ;;
            5) wizard_tmdb ;;
            6) wizard_sso ;;
            7) wizard_sources ;;
            8) wizard_backup ;;
            9) wizard_paths ;;
            d) menu_addresses; return 0 ;;
            e) read -rp "  Setting name: " k || true; k=${k^^}
               if in_list "${k:-_}" "${CONF_KEYS[@]}"; then ask_valid "$k" "$k"; else log_warn "Unknown setting '$k' (V lists them)"; fi ;;
            v) show_config ;;
            w) check_config_consistency && save_config ;;
            a) check_config_consistency && { save_config; menu_action stack_apply; return 0; } ;;
            0|"") CONFIG_LOADED=0; load_config; return 0 ;;
        esac
    done
}

menu_updates() {
    menu_action check_updates
    printf '\n   1) Update everything   2) Sofa only   3) MediaShelf only   4) Choose a version   5) Update the proxy image\n   0) Back\n'
    local ch a v; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) menu_action update_all ;;
        2) menu_action update_app sofa ;;
        3) menu_action update_app mediashelf ;;
        4) ask a "App (sofa|mediashelf)" sofa; valid_app "$a" || { log_warn "Unknown app"; return 0; }
           ask v "Version" "$(app_cfg "$a" VERSION)"; menu_action update_app "$a" "$v" ;;
        5) ask_valid PROXY_IMAGE "Caddy image"; save_config; menu_action stack_apply ;;
    esac
    return 0
}

menu_logs() {
    printf '\n   1) Sofa   2) MediaShelf   3) Proxy   4) Follow one (Ctrl-C stops)   5) Installer log of the previous run\n   0) Back\n'
    local ch w f; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) menu_action show_logs sofa 100 ;;
        2) menu_action show_logs mediashelf 100 ;;
        3) menu_action show_logs proxy 100 ;;
        4) ask w "sofa, mediashelf or proxy" sofa; menu_action show_logs "$w" 50 follow ;;
        5) f=$(find "$SM_LOG_DIR" -name 'installer-*.log' 2>/dev/null | sort -r | sed -n 2p)
           if [[ -n "$f" ]]; then printf '\n  %s%s%s\n' "$B" "$f" "$NC"; tail -n 60 "$f" | sed 's/^/  /'; else log_info "No earlier run."; fi ;;
    esac
    return 0
}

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
    load_config; SECRETS_LOADED=0
    local inst="${Y}not installed${NC}" mode a st line=""
    [[ -f "$(compose_file)" ]] && inst="${G}installed${NC}"
    (( DRY_RUN )) && mode="${Y}DRY-RUN${NC}" || mode="${G}LIVE${NC}"
    if ! command -v docker >/dev/null 2>&1; then line="docker not installed (1 installs it)"
    elif ! docker_up; then line="docker not running"
    else
        for a in $ALL_APPS; do
            if app_on "$a"; then st=$(container_state "$(app_cfg "$a" CONTAINER)"); else st="off"; fi
            line+="${line:+   }${APP_TITLE[$a]}: $st"
        done
        gate_on && line+="   Proxy: $(container_state "${CFG[PROXY_CONTAINER]}")"
    fi
    printf '\n  %s+--------------------------------------------------------------+%s\n' "$C" "$NC"
    printf '  %s|%s  %sSofa + MediaShelf%s  v%-8s host: %-25s%s|%s\n' "$C" "$NC" "$B" "$NC" "$SCRIPT_VERSION" "$(hostname -s | cut -c1-25)" "$C" "$NC"
    printf '  %s+--------------------------------------------------------------+%s\n' "$C" "$NC"
    printf '  %b   Mode: %b\n  %s\n' "$inst" "$mode" "$line"
    disk_banner
    backup_banner
}

# backup_banner -- a schedule is set, the apps are installed, and nothing new was written for two days
backup_banner() {
    [[ "${CFG[BACKUP_SCHEDULE]}" != off && -f "$(compose_file)" && -f "$CRON_FILE" ]] || return 0
    [[ -n "$(find "$CRON_FILE" -mmin +2880 2>/dev/null)" ]] || return 0
    local n; n=$(list_backups | head -n1) || true
    [[ -n "$n" && -z "$(find "$n" -mmin +2880 2>/dev/null)" ]] && return 0
    printf '\n  %sThe daily backup has not run for 2 days or more.%s Check %s and that cron is running.\n' "$Y" "$NC" "$SM_LOG_DIR"
}

main_menu() {
    while :; do
        show_banner
        printf '\n  %sSetup%s\n' "$B" "$NC"
        printf '   1) Full install / reconfigure      2) Settings\n'
        printf '  %sOperate%s\n' "$B" "$NC"
        printf '   3) Apply (settings -> containers)  4) Updates...\n'
        printf '   5) Start   6) Stop   7) Restart    8) Status   9) Logs\n'
        printf '   A) Addresses (IP, port, names, sign-in)\n'
        printf '  %sMaintenance%s\n' "$B" "$NC"
        printf '   B) Backup   R) Restore...   K) Disk use and cleanup   U) Uninstall...\n'
        printf '   F) Pull / rebuild images again      T) Toggle dry-run   S) Self-test   0) Quit\n\n'
        local ch f; read -rp "  Choice: " ch || exit 0
        case "${ch,,}" in
            1) menu_action full_install ;;
            2) menu_settings ;;
            3) menu_action stack_apply ;;
            4) menu_updates ;;
            5) menu_action start_installed ;;
            6) menu_action stack_stop ;;
            7) menu_action restart_installed ;;
            8) menu_action show_status ;;
            9) menu_logs ;;
            a) menu_addresses ;;
            b) ask f "Backup type: 1 = this host only, 2 = portable (passphrase, any host)" "$([[ ${CFG[BACKUP_FORMAT]} == portable ]] && echo 2 || echo 1)"
               if [[ "$f" == 2 ]]; then BACKUP_FORMAT_OPT=portable; else BACKUP_FORMAT_OPT=host; fi
               menu_action do_backup; BACKUP_FORMAT_OPT="" ;;
            r) list_backups | head -n 5 | sed 's/^/    /' || true
               ask f "Backup to restore" "$(list_backups | head -n1 || true)"
               if [[ -n "$f" ]]; then menu_action do_restore "$f"; fi ;;
            k) menu_action disk_cleanup_menu ;;
            u) menu_action uninstall_stack ;;
            f) menu_action stack_apply force ;;
            t) DRY_RUN=$(( 1 - DRY_RUN )); log_info "Dry-run is now $( ((DRY_RUN)) && echo ON || echo OFF)"; continue ;;
            s) menu_action self_test ;;
            0|q) printf '\n  %sGoodbye!%s\n\n' "$G" "$NC"; exit 0 ;;
            *) printf '  %sInvalid choice%s\n' "$R" "$NC"; sleep 1; continue ;;
        esac
        pause
    done
}
start_installed()   { require_installed; stack_up; }
restart_installed() { require_installed; stack_restart; }

# -----------------------------------------------------------------------------
# SELF-TEST (no root, no Docker needed)
# -----------------------------------------------------------------------------
self_test() {
    log_step "Self-test ($SCRIPT_NAME v$SCRIPT_VERSION)"
    local pass=0 fail=0 t
    t=$(mktemp -d)
    # each test runs in a subshell: an 'exit' or a changed CFG value cannot leak into the next test
    st() { if ( set +e; set_default_config; LOG_FILE=""; eval "$2" ) >/dev/null 2>&1; then printf '  %s[PASS]%s %s\n' "$G" "$NC" "$1"; pass=$((pass + 1)); else printf '  %s[FAIL]%s %s\n' "$R" "$NC" "$1"; fail=$((fail + 1)); fi; }

    st "bash syntax"                        'bash -n "$SCRIPT_PATH"'
    st "every setting has default + help"   'for k in "${CONF_KEYS[@]}"; do [[ -v "CFG[$k]" && -n "${CONF_HELP[$k]:-}" ]] || exit 1; done; [[ ${#CFG[@]} -eq ${#CONF_KEYS[@]} && ${#CONF_HELP[@]} -eq ${#CONF_KEYS[@]} ]]'
    st "defaults validate"                  'for k in "${CONF_KEYS[@]}"; do validate_key "$k" "${CFG[$k]}" || exit 1; done; check_config_consistency'
    st "conf quote round-trip"              "[[ \"\$(conf_unquote \"\$(conf_quote \"it's \\\$x\")\")\" == \"it's \\\$x\" ]]"
    st "app URL rules"                      'valid_app_url https://sofa.example.com && valid_app_url http://10.0.0.5:3000 && valid_app_url "http://[::1]:3000" && ! valid_app_url sofa.example.com && ! valid_app_url https://x.com/path && ! valid_app_url "https://x.com\""'
    st "CIDR rules"                         'valid_cidrs "" && valid_cidrs 10.0.0.1,192.168.0.0/24 && ! valid_cidrs 10.0.0.0/999 && ! valid_cidrs "10.0.0.1;x"'
    st "version rules"                      'valid_version edge && valid_version 0.2.0 && ! valid_version "a/b" && ! valid_version "-x" && ! valid_version "1 2"'
    st "safe_path refuses system paths"     '! safe_path / && ! safe_path /opt && ! safe_path /home/x && ! safe_path /opt/x/../etc && safe_path /opt/sofa-mediashelf'
    st "host from URL"                      '[[ "$(url_host https://a.b:1/)" == a.b && "$(url_host "http://[::1]:3000")" == ::1 && "$(url_host http://h)" == h ]]'
    st "address follows port and HTTPS"     'CFG[BIND_ADDRESS]=10.1.1.1; CFG[SOFA_PORT]=3005; [[ "$(app_url sofa)" == http://10.1.1.1:3005 ]] && CFG[TLS_MODE]=internal && [[ "$(app_url sofa)" == https://10.1.1.1:3005 ]]'
    st "own IP: missing port filled in"     'CFG[HOST_IP]=10.9.9.9; CFG[SOFA_URL]=http://10.9.9.9; [[ "$(app_url sofa)" == http://10.9.9.9:3000 ]] && CFG[SOFA_PORT]=3111 && [[ "$(app_url sofa)" == http://10.9.9.9:3111 ]]'
    st "other names keep their port"        'CFG[HOST_IP]=10.9.9.9; CFG[SOFA_URL]=http://sofa.example.com; [[ "$(app_url sofa)" == http://sofa.example.com ]] && CFG[SOFA_URL]=https://10.9.9.9 && [[ "$(app_url sofa)" == https://10.9.9.9 ]]'
    st "Sofa: https name + http IP"         'CFG[HOST_IP]=10.9.9.9; CFG[SOFA_URL]=https://sofa.example.com; [[ "$(sofa_base_url)" == http://10.9.9.9:3000 && "$(sofa_cors_url)" == https://sofa.example.com ]] && o=$(sofa_origins) && grep -qx https://sofa.example.com <<<"$o" && grep -qx http://10.9.9.9:3000 <<<"$o"'
    st "Sofa: own HTTPS, name + IP"         'CFG[HOST_IP]=10.9.9.9; CFG[TLS_MODE]=files; CFG[SOFA_URL]=https://sofa.example.com:3000; [[ "$(sofa_base_url)" == https://sofa.example.com:3000 && "$(sofa_cors_url)" == https://10.9.9.9:3000 && $(sofa_origins | wc -l) -eq 2 ]]'
    st "Sofa: SSO keeps one address"        'CFG[SOFA_URL]=https://sofa.example.com; CFG[SOFA_OIDC_ISSUER_URL]=https://id.x; [[ "$(sofa_base_url)" == https://sofa.example.com && $(sofa_origins | wc -l) -eq 1 ]]'
    st "refused addresses are read from the log" 'CFG[HOST_IP]=10.9.9.9; docker() { echo "{\"msg\":\"Invalid origin: http://10.9.9.9:3000\"}"; echo "{\"msg\":\"Invalid origin: http://nas.lan:3000\"}"; }; [[ "$(sofa_rejected)" == http://nas.lan:3000 ]]'
    st "same port for both is refused"      'CFG[SOFA_PORT]=8000; ! check_config_consistency'
    st "both apps off is refused"           'CFG[SOFA_ENABLED]=no; CFG[MEDIASHELF_ENABLED]=no; ! check_config_consistency'
    st "SSO needs both halves"              'CFG[SOFA_OIDC_ISSUER_URL]=https://id.example.com; ! check_config_consistency'
    st "no password login without SSO"      'CFG[SOFA_DISABLE_PASSWORD_LOGIN]=yes; ! check_config_consistency'
    st "image names: pull, build, yt-dlp"   '[[ "$(image_ref sofa)" == ghcr.io/jakejarvis/sofa:edge ]] && CFG[SOFA_SOURCE]=build && [[ "$(image_ref sofa)" == sofa-mediashelf/sofa:edge ]] && CFG[MEDIASHELF_YTDLP]=yes && [[ "$(image_ref mediashelf)" == sofa-mediashelf/mediashelf:0.1.14-ytdlp ]]'
    st "source refs"                        '[[ "$(source_ref 0.2.0)" == v0.2.0 && "$(source_ref edge)" == main && "$(source_ref abc123)" == abc123 ]]'
    st "version compare"                    'version_newer 0.1.14 0.1.9 && ! version_newer 0.1.9 0.1.14 && ! version_newer 0.2.0 0.2.0'
    st "proxy only when needed"             'gate_on && CFG[MEDIASHELF_LOGIN_USER]="" && ! gate_on && CFG[TLS_MODE]=files && gate_on'
    st "compose: direct ports, no proxy"    'CFG[MEDIASHELF_LOGIN_USER]=""; c=$(render_compose); grep -qF "0.0.0.0:3000:3000" <<<"$c" && grep -qF "0.0.0.0:8000:8000" <<<"$c" && ! grep -q "^  proxy:" <<<"$c"'
    st "compose: proxy owns the ports"      'c=$(render_compose); grep -qF "0.0.0.0:3000:9001" <<<"$c" && grep -qF "0.0.0.0:8000:9002" <<<"$c" && ! grep -qF ":8000:8000" <<<"$c"'
    st "compose: one app only"              'CFG[SOFA_ENABLED]=no; c=$(render_compose); ! grep -q "^  sofa:" <<<"$c" && grep -q "^  mediashelf:" <<<"$c" && ! grep -q "9001" <<<"$c"'
    st "compose: no secrets inside"         'SECRETS_LOADED=1; SECRETS=([TMDB_TOKEN]=eyTOPSECRET [SOFA_AUTH_SECRET]=TOPSECRET [MEDIASHELF_PASS]=TOPSECRET [MEDIASHELF_HASH]=TOPSECRET); c=$(render_compose; render_caddyfile); ! grep -q TOPSECRET <<<"$c"'
    st "compose: hardened"                  'c=$(render_compose); [[ $(grep -c "read_only: true" <<<"$c") -eq 3 && $(grep -c "no-new-privileges" <<<"$c") -eq 3 && $(grep -c "cap_drop" <<<"$c") -eq 3 ]]'
    st "compose: Sofa gets its address"     'CFG[SOFA_LAN_ACCESS]=no; CFG[SOFA_URL]=https://sofa.example.com; c=$(render_compose); [[ $(grep -cF "\"https://sofa.example.com\"" <<<"$c") -eq 3 ]]'
    st "compose: MediaShelf OAuth redirect" 'CFG[MEDIASHELF_URL]=https://ms.example.com; grep -qF "https://ms.example.com/oauth2callback" <<<"$(render_compose)"'
    st "compose: SSO only when set"         '! grep -q OIDC_ <<<"$(render_compose)" && CFG[SOFA_OIDC_ISSUER_URL]=https://id.x && CFG[SOFA_OIDC_CLIENT_ID]=sofa && grep -q OIDC_CLIENT_SECRET <<<"$(render_compose)"'
    st "proxy: login guards MediaShelf only" 'c=$(render_caddyfile); [[ $(grep -c basic_auth <<<"$c") -eq 1 ]] && grep -qF "admin {\$SM_MEDIASHELF_HASH}" <<<"$c"'
    st "proxy: clipper rule optional"       'grep -q "/api/watchlist/import" <<<"$(render_caddyfile)" && CFG[MEDIASHELF_CLIPPER]=no && ! grep -q "/api/watchlist/import" <<<"$(render_caddyfile)"'
    st "proxy: your certificate"            'CFG[TLS_MODE]=files; c=$(render_caddyfile); [[ $(grep -c "tls /tls/cert.pem /tls/key.pem" <<<"$c") -eq 2 ]] && grep -q http_redirect <<<"$c"'
    st "proxy: internal CA names"           'CFG[TLS_MODE]=internal; CFG[SOFA_URL]=https://sofa.lan; grep -q "^https://sofa.lan:9001, " <<<"$(render_caddyfile)"'
    if command -v openssl >/dev/null 2>&1; then
        st "vault round-trip"               "KEY_FILE=$t/k; SECRETS_FILE=$t/s; printf 'TMDB_TOKEN=eA==\n' | secrets_encrypt_to openssl $t/s && [[ \"\$(secrets_decrypt)\" == 'TMDB_TOKEN=eA==' ]]"
        st "portable round-trip"            "printf hello | portable_encrypt 'passphrase-123' >$t/p && is_portable_backup $t/p && [[ \"\$(portable_decrypt $t/p passphrase-123)\" == hello ]]"
        st "portable: wrong passphrase"     "[[ \"\$(portable_decrypt $t/p wrong-passphrase 2>/dev/null | tr -d '\\0')\" != hello ]]"
        st "certificate must match key"     "cd $t; openssl req -x509 -newkey rsa:2048 -nodes -keyout a.key -out a.crt -days 30 -subj /CN=x -addext subjectAltName=DNS:*.example.com && openssl genrsa -out b.key 2048; CFG[TLS_CERT_FILE]=$t/a.crt; CFG[TLS_KEY_FILE]=$t/a.key; check_cert_pair && CFG[TLS_KEY_FILE]=$t/b.key && ! check_cert_pair"
    fi
    st "unattended login never waits on stdin" 'command -v timeout && SECRETS_LOADED=1 && ASSUME_YES=1 && DRY_RUN=1 && set_secret() { :; } && set_login_password < <(sleep 5) & p=$!; sleep 1; ! kill -0 $p 2>/dev/null'
    st "short TMDB key is refused"          'DRY_RUN=1; ! store_tmdb_token 0123456789abcdef0123456789abcdef'
    st "disk: 10% rule"                     '[[ -n "$(DISK_WARN_PCT=100 disk_low_list)" && -z "$(DISK_WARN_PCT=-1 disk_low_list)" ]]'
    st "cron: backup time"                  "CRON_FILE=$t/cron; CFG[BACKUP_SCHEDULE]=03:07; write_file() { cat >\"\$1\"; }; cron_apply; grep -q '^7 3 \* \* \* root .* --backup' $t/cron && CFG[BACKUP_SCHEDULE]=off && cron_apply && [[ ! -e $t/cron ]]"
    st "dashboard entry goes via the login" 'grep -qx "SERVICE=.proxy." <<<"$(render_dd_conf mediashelf)" && CFG[MEDIASHELF_LOGIN_USER]="" && grep -qx "SERVICE=.mediashelf." <<<"$(render_dd_conf mediashelf)"'
    st "dashboard entries use two containers" 'CFG[TLS_MODE]=files; grep -qx "SERVICE=.sofa." <<<"$(render_dd_conf sofa)" && grep -qx "TLS=.no." <<<"$(render_dd_conf sofa)" && grep -qx "SERVICE=.proxy." <<<"$(render_dd_conf mediashelf)" && grep -qx "TLS=.yes." <<<"$(render_dd_conf mediashelf)"'
    rm -rf "$t"
    printf '\n  %s passed, %s failed\n' "$pass" "$fail"
    (( fail == 0 ))
}

# -----------------------------------------------------------------------------
# CLI
# -----------------------------------------------------------------------------
PURGE_OPT=0
usage() {
    cat <<EOT
$SCRIPT_NAME v$SCRIPT_VERSION -- Sofa and MediaShelf on Docker: install and manage

Usage: sudo $(basename "$SCRIPT_PATH") [options] [action]

Actions (default: interactive menu)
  --install               Full install / reconfigure (wizard, vault, Docker, containers)
  --apply                 Put the saved settings into effect
  --refresh               Pull (or rebuild without cache) the current versions again, then apply
  --start | --stop | --restart
  --status                Settings, container state, addresses
  --addresses             Every address that works, and any Sofa refused
  --logs APP [N]          Last N log lines of sofa, mediashelf or proxy (default 100)
  --check-updates         Compare with the newest releases
  --update [APP [VER]]    Update both apps or one, optionally to a given version. Makes a safety copy first and
                          rolls back by itself when the new version does not come up
  --show-config           Print all settings
  --set KEY VALUE         Change one setting (see --show-config), then --apply
  --tmdb-token            Store the TMDB token (prompt, or one line on stdin)
  --password              Set the MediaShelf login password (prompt, or one line on stdin), then --restart
  --oidc-secret           Set Sofa's single sign-on client secret (prompt, or one line on stdin), then --restart
  --backup [--portable]   Back up data, settings and secrets. Portable: passphrase-encrypted, restores on any host
  --restore FILE          Restore a backup (keyword RESTORE); works on a host with nothing installed
  --cert-refresh          Pick up a renewed certificate (runs nightly with TLS_MODE=files)
  --disk                  Disk use       --cleanup   Disk use, then cleanup choices
  --prune-images          Remove superseded images this installer brought in
  --dashboard             Write the docker-dashboard entries
  --rekey                 Re-encrypt the vault with the configured SECRETS_BACKEND
  --uninstall [--purge]   Remove the apps (keyword UNINSTALL); --purge also deletes the data
  --self-test             Run the installer's tests (no root needed)
  --version | -h, --help

Options
  --dry-run               Show what would change; change nothing
  --yes                   Accept defaults for all prompts
  --tmdb-token-file FILE  Read the TMDB token from the first line of FILE
  --passphrase-file FILE  Portable backup passphrase (first line); or set SM_BACKUP_PASSPHRASE
  --confirm KEYWORD       Pre-answer a typed confirmation (UNINSTALL, RESTORE)

Unattended install
  sudo ./$(basename "$SCRIPT_PATH") --install --yes --tmdb-token-file /root/tmdb.token

Files
  $CONF_FILE   settings       $SECRETS_FILE   encrypted vault
  <DATA_DIR>/sofa, /mediashelf    databases       $SM_LOG_DIR/   run logs (newest $LOG_KEEP)
EOT
}

check_root() {
    [[ $EUID -eq 0 ]] && return 0
    command -v sudo >/dev/null 2>&1 || die "Run as root (sudo not found)."
    exec sudo -E bash "$SCRIPT_PATH" "$@"
}

acquire_lock() {
    exec 9>"$SM_LOCK_FILE"
    # a scheduled run waits for an open menu instead of skipping the night's backup
    if ! is_tty; then flock -w 1800 9 && return 0; fi
    flock -n 9 || die "Another $SCRIPT_NAME run is in progress ($SM_LOCK_FILE)."
}

set_tmdb_cli() {
    if [[ -n "$TMDB_FILE_OPT" ]] || is_tty; then wizard_tmdb; return; fi
    local t=""; IFS= read -r t || true
    store_tmdb_token "$t" || die "Token not saved."
}

main() {
    local action="menu" arg1="" arg2="" set_k="" set_v=""; local -a orig=("$@")
    need() { [[ -n "${2:-}" ]] || die "$1 needs a value"; }
    while (( $# )); do
        case "$1" in
            --install|--apply|--refresh|--start|--stop|--restart|--status|--addresses|--show-config|--check-updates|--tmdb-token|--password|--oidc-secret|--backup|--cert-refresh|--disk|--cleanup|--prune-images|--dashboard|--rekey|--uninstall|--self-test)
                             action=${1#--} ;;
            --logs)          action=logs; need "$1" "${2:-}"; arg1=$2; shift; [[ "${2:-}" =~ ^[0-9]+$ ]] && { arg2=$2; shift; } ;;
            --update)        action=update
                             if [[ -n "${2:-}" && "$2" != --* ]]; then valid_app "$2" || die "Unknown app '$2' (sofa or mediashelf)"; arg1=$2; shift
                                 if [[ -n "${2:-}" && "$2" != --* ]]; then arg2=$2; shift; fi
                             fi ;;
            --set)           action="set"; (( $# >= 3 )) || die "--set needs KEY VALUE"; set_k=$2; set_v=$3; shift 2 ;;
            --restore)       action=restore; need "$1" "${2:-}"; arg1=$2; shift ;;
            --portable)      BACKUP_FORMAT_OPT=portable ;;
            --host-bound)    BACKUP_FORMAT_OPT=host ;;
            --purge)         PURGE_OPT=1 ;;
            --passphrase-file) need "$1" "${2:-}"; PASSPHRASE_FILE_OPT=$2; shift ;;
            --tmdb-token-file) need "$1" "${2:-}"; TMDB_FILE_OPT=$2; shift ;;
            --dry-run)       DRY_RUN=1 ;;
            --yes|-y)        ASSUME_YES=1 ;;
            --confirm)       need "$1" "${2:-}"; CONFIRM_KEYWORD=$2; shift ;;
            --version)       printf '%s v%s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"; exit 0 ;;
            -h|--help)       usage; exit 0 ;;
            *)               die "Unknown option '$1' (see --help)" ;;
        esac
        shift
    done

    if [[ "$action" == self-test ]]; then
        set_default_config; CONFIG_LOADED=1
        if self_test; then exit 0; else exit 1; fi
    fi

    check_root "${orig[@]}"
    init_logging
    acquire_lock
    _log_file INFO "$SCRIPT_NAME v$SCRIPT_VERSION action=$action dry_run=$DRY_RUN user=$REAL_USER"
    load_config

    case "$action" in
        menu)          is_tty || die "No terminal; use a CLI action (see --help)."; main_menu ;;
        install)       full_install ;;
        apply)         stack_apply ;;
        refresh)       stack_apply force ;;
        start)         start_installed ;;
        stop)          stack_stop ;;
        restart)       restart_installed ;;
        status)        show_status ;;
        addresses)     addresses_cli ;;
        logs)          show_logs "$arg1" "${arg2:-100}" ;;
        show-config)   show_config ;;
        check-updates) check_updates ;;
        update)        require_installed; if [[ -n "$arg1" ]]; then update_app "$arg1" "$arg2"; else update_all; fi ;;
        set)           set_conf_value "$set_k" "$set_v"; save_config; log_info "Run --apply to put it into effect." ;;
        tmdb-token)    set_tmdb_cli; log_info "Run --restart to put it into effect." ;;
        password)      set_login_password stdin; log_info "Run --restart to put it into effect." ;;
        oidc-secret)   set_oidc_secret; log_info "Run --restart to put it into effect." ;;
        backup)        do_backup ;;
        restore)       do_restore "$arg1" ;;
        cert-refresh)  cert_refresh ;;
        disk)          disk_report ;;
        cleanup)       disk_cleanup_menu ;;
        prune-images)  prune_old_images ;;
        dashboard)     dashboard_register ;;
        rekey)         secrets_rekey ;;
        uninstall)     uninstall_stack ;;
    esac
    _log_file INFO "Finished action=$action"
}

main "$@"
