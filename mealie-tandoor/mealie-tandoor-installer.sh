#!/usr/bin/env bash
# =============================================================================
#  mealie-tandoor-installer.sh
#  Installer and lifecycle manager for two self-hosted recipe managers (Docker):
#    Mealie   recipes, meal plans, shopping lists   https://github.com/mealie-recipes/mealie
#    Tandoor  recipes, meal plans, shopping lists   https://github.com/TandoorRecipes/recipes
#  Install either one or both. Includes a small web page that imports recipes from Instagram links and captions
#  into them, without AI. Runs on any Docker host.
#
#  Version   : SCRIPT_VERSION below is the authoritative version string
#  Changelog : CHANGELOG.md (per-version history)
#  Docs      : README.md, QUICKSTART.md
#  Author    : netgeek1 & Claude (Anthropic)
#
#  Usage     : sudo ./mealie-tandoor-installer.sh              interactive menu
#              sudo ./mealie-tandoor-installer.sh --install    full install / reconfigure
#              sudo ./mealie-tandoor-installer.sh --help       all CLI flags
#
#  Requires  : bash 4.4+, Ubuntu or Debian (amd64/arm64), root (re-execs via sudo)
#              Docker and other prerequisites are installed when missing.
#  License   : MIT (this script). Mealie is AGPL-3.0, Tandoor is AGPL-3.0 with extra terms; neither is
#              bundled here, both are downloaded from their own projects.
# =============================================================================
set -Eeuo pipefail
umask 022

readonly SCRIPT_VERSION="1.7.0"
readonly SCRIPT_NAME="mealie-tandoor-installer"
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH

# -----------------------------------------------------------------------------
# PATHS (overridable via environment for testing; normal use leaves these alone)
# -----------------------------------------------------------------------------
MT_CONF_DIR="${MT_CONF_DIR:-/etc/mealie-tandoor}"
MT_STATE_DIR="${MT_STATE_DIR:-/var/lib/mealie-tandoor-installer}"
MT_LOG_DIR="${MT_LOG_DIR:-/var/log/mealie-tandoor}"
MT_INSTALL_BIN="${MT_INSTALL_BIN:-/usr/local/sbin/mealie-tandoor}"
MT_LOCK_FILE="${MT_LOCK_FILE:-/run/mealie-tandoor-installer.lock}"
CRON_FILE="${CRON_FILE:-/etc/cron.d/mealie-tandoor}"
DD_CONF_FILE="${DD_CONF_FILE:-/etc/docker-dashboard/dashboard.conf}"
GITHUB_BASE="${GITHUB_BASE:-https://github.com}"
IPV6_PROC="${IPV6_PROC:-/proc/net/if_inet6}"

CONF_FILE="$MT_CONF_DIR/mealie-tandoor.conf"
SECRETS_FILE="$MT_CONF_DIR/secrets.enc"
KEY_FILE="$MT_CONF_DIR/.secrets.key"
LOG_KEEP=20

readonly PROJECT_NAME="mealie-tandoor"
readonly LABEL="com.netgeek1.mealie-tandoor.installer"
readonly MEALIE_REPO="mealie-recipes/mealie"
readonly TANDOOR_REPO="TandoorRecipes/recipes"
# Container-side ports: the apps' own, and the ones the bundled HTTPS proxy listens on
declare -rA APP_PORT=( [mealie]=9000 [tandoor]=8080 [importer]=8000 )
declare -rA GATE_PORT=( [mealie]=9001 [tandoor]=9002 [importer]=9003 )
declare -rA APP_TITLE=( [mealie]="Mealie" [tandoor]="Tandoor" [importer]="Importer" )
declare -rA APP_HEALTH=( [mealie]="/api/app/about" [tandoor]="/accounts/login/" [importer]="/health" )
readonly ALL_APPS="mealie tandoor"                    # have data, backups and updates
readonly ALL_SERVICES="$ALL_APPS importer"            # have an address

# -----------------------------------------------------------------------------
# CONFIG MODEL (host/container settings -> $CONF_FILE)
# -----------------------------------------------------------------------------
CONF_KEYS=( INSTALL_DIR DATA_DIR BACKUP_DIR BACKUP_KEEP BACKUP_FORMAT BACKUP_PASSPHRASE_FILE BACKUP_SCHEDULE
            BIND_ADDRESS HOST_IP TIMEZONE
            ADMIN_SETUP ADMIN_USER ADMIN_EMAIL
            MEALIE_ENABLED MEALIE_IMAGE MEALIE_VERSION MEALIE_PORT MEALIE_URL MEALIE_CONTAINER MEALIE_MEM_LIMIT
            MEALIE_DB MEALIE_SIGNUP
            TANDOOR_ENABLED TANDOOR_IMAGE TANDOOR_VERSION TANDOOR_PORT TANDOOR_URL TANDOOR_HOSTS TANDOOR_CONTAINER
            TANDOOR_MEM_LIMIT TANDOOR_WORKERS TANDOOR_SIGNUP TANDOOR_IMPORT_LIMIT
            IMPORTER_ENABLED IMPORTER_IMAGE IMPORTER_PORT IMPORTER_URL IMPORTER_CONTAINER IMPORTER_MEM_LIMIT
            POSTGRES_IMAGE POSTGRES_MEM_LIMIT
            SMTP_HOST SMTP_PORT SMTP_SECURITY SMTP_USER SMTP_FROM
            TLS_MODE TLS_CERT_FILE TLS_KEY_FILE TRUSTED_PROXIES PROXY_IMAGE PROXY_CONTAINER
            SERVICE_USER SERVICE_UID SERVICE_GID RESTART_POLICY LOG_MAX_SIZE LOG_MAX_FILE SECRETS_BACKEND
            DASHBOARD_LINK MEALIE_SUBDOMAIN TANDOOR_SUBDOMAIN IMPORTER_SUBDOMAIN )
declare -A CFG=()
declare -A CONF_HELP=(
    [INSTALL_DIR]="Compose file and proxy config location"
    [DATA_DIR]="Persistent data: <DATA_DIR>/mealie, /tandoor, /proxy"
    [BACKUP_DIR]="Where backups are written"
    [BACKUP_KEEP]="Backup archives to keep (oldest pruned)"
    [BACKUP_FORMAT]="host (restores on this host) | portable (passphrase-encrypted, restores on any host)"
    [BACKUP_PASSPHRASE_FILE]="Root-only file with the portable-backup passphrase, for unattended backups (empty = ask)"
    [BACKUP_SCHEDULE]="Daily backup time HH:MM, or off (each app pauses while it is copied)"
    [BIND_ADDRESS]="Host address to publish on (0.0.0.0 = all, or one IP; 127.0.0.1 behind a proxy on this host)"
    [HOST_IP]="This host's address on your network, used in links and by Tandoor's address check (empty = detect it)"
    [TIMEZONE]="Container timezone"
    [ADMIN_SETUP]="yes | no: create the first admin account in each app (no = do it yourself in the browser)"
    [ADMIN_USER]="Name of that first admin account"
    [ADMIN_EMAIL]="Email address of that first admin account"
    [MEALIE_ENABLED]="yes | no: run Mealie"
    [MEALIE_IMAGE]="Image name"
    [MEALIE_VERSION]="Release such as 3.33.0, or latest / nightly"
    [MEALIE_PORT]="Host port for Mealie"
    [MEALIE_URL]="Main address you open Mealie at (empty = this host's IP and port); used in invitation and email links"
    [MEALIE_CONTAINER]="Container name (its database, if any, gets -db added)"
    [MEALIE_MEM_LIMIT]="Memory limit, e.g. 1g (empty = none)"
    [MEALIE_DB]="sqlite (fine for a household) | postgres (many users, fuzzy search, or data on network storage)"
    [MEALIE_SIGNUP]="yes | no: let anyone who can open Mealie create an account"
    [TANDOOR_ENABLED]="yes | no: run Tandoor"
    [TANDOOR_IMAGE]="Image name"
    [TANDOOR_VERSION]="Release such as 2.7.11, or latest / beta"
    [TANDOOR_PORT]="Host port for Tandoor"
    [TANDOOR_URL]="Main address you open Tandoor at (empty = this host's IP and port)"
    [TANDOOR_HOSTS]="More names Tandoor may be opened at, comma separated (its own IPs and TANDOOR_URL are always accepted)"
    [TANDOOR_CONTAINER]="Container name (its database gets -db added)"
    [TANDOOR_MEM_LIMIT]="Memory limit, e.g. 2g (empty = none)"
    [TANDOOR_WORKERS]="Web server processes; each takes about 200 MB"
    [TANDOOR_IMPORT_LIMIT]="Recipe imports per person per hour; one Instagram recipe takes about 3 to 6 (Tandoor itself uses 60)"
    [TANDOOR_SIGNUP]="yes | no: let anyone who can open Tandoor create an account"
    [IMPORTER_ENABLED]="yes | no: run the recipe importer page (Instagram links and pasted captions)"
    [IMPORTER_IMAGE]="Python image the importer runs in"
    [IMPORTER_PORT]="Host port for the importer"
    [IMPORTER_URL]="Main address you open the importer at (empty = this host's IP and port)"
    [IMPORTER_CONTAINER]="Container name"
    [IMPORTER_MEM_LIMIT]="Memory limit, e.g. 192m (empty = none)"
    [POSTGRES_IMAGE]="PostgreSQL image, not an -alpine one. Move to a new major version with --db-upgrade IMAGE"
    [POSTGRES_MEM_LIMIT]="Memory limit per database, e.g. 512m (empty = none)"
    [SMTP_HOST]="Mail server for invitations and password resets, both apps (empty = no mail)"
    [SMTP_PORT]="Mail server port"
    [SMTP_SECURITY]="starttls | ssl | none"
    [SMTP_USER]="Mail server login (empty = none; the password is kept in the vault)"
    [SMTP_FROM]="Sender address"
    [TLS_MODE]="off | files (your certificate) | internal (own CA, browsers warn until you trust it)"
    [TLS_CERT_FILE]="TLS_MODE=files: certificate with chain (PEM) on this host"
    [TLS_KEY_FILE]="TLS_MODE=files: private key (PEM, no passphrase)"
    [TRUSTED_PROXIES]="Your own reverse proxy's IPs/CIDRs, comma separated (empty = defaults)"
    [PROXY_IMAGE]="Caddy image for HTTPS (pin)"
    [PROXY_CONTAINER]="Proxy container name"
    [SERVICE_USER]="Account the containers run as (nologin, not in docker group)"
    [SERVICE_UID]="Fixed UID for a new service account (empty = system-assigned)"
    [SERVICE_GID]="Fixed GID for a new service account (empty = system-assigned)"
    [RESTART_POLICY]="unless-stopped | always | on-failure | no"
    [LOG_MAX_SIZE]="docker json-file log size before rotation, e.g. 10m"
    [LOG_MAX_FILE]="docker log files to keep"
    [SECRETS_BACKEND]="auto | systemd-creds | openssl (vault encryption)"
    [DASHBOARD_LINK]="auto | yes | no: add docker-dashboard entries when it is installed on this host"
    [MEALIE_SUBDOMAIN]="docker-dashboard name for Mealie (<name>.<domain>)"
    [TANDOOR_SUBDOMAIN]="docker-dashboard name for Tandoor (<name>.<domain>)"
    [IMPORTER_SUBDOMAIN]="docker-dashboard name for the importer (<name>.<domain>)"
)

# -----------------------------------------------------------------------------
# SECRETS MODEL (encrypted -> $SECRETS_FILE)
# -----------------------------------------------------------------------------
SECRET_KEYS=( TANDOOR_SECRET_KEY TANDOOR_DB_PASSWORD MEALIE_DB_PASSWORD ADMIN_PASSWORD SMTP_PASSWORD )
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
IMPORT_TO=""                # --to
IMPORT_REPLACE=0            # --replace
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
    mkdir -p "$MT_LOG_DIR"
    chmod 750 "$MT_LOG_DIR"
    LOG_FILE="$MT_LOG_DIR/installer-$(date +%F_%H-%M-%S).log"
    : >"$LOG_FILE"
    chmod 640 "$LOG_FILE"
    local old
    while IFS= read -r old; do rm -f -- "$old"; done < <(ls -1t "$MT_LOG_DIR"/installer-*.log 2>/dev/null | tail -n +$((LOG_KEEP + 1)))
}

# -----------------------------------------------------------------------------
# GENERIC HELPERS
# -----------------------------------------------------------------------------
is_tty() { [[ -t 0 ]]; }
# has GREP-ARGS  -- for pipes: grep -q stops reading early, which under pipefail can turn a match into a failure
has() { grep "$@" >/dev/null; }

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
    tmp=$(mktemp "$(dirname "$path")/.mt-tmp.XXXXXX")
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
valid_hhmm()     { [[ "$1" == off || "$1" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; }
valid_label()    { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]]; }

valid_email()    { [[ "$1" =~ ^[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9]([A-Za-z0-9.-]{0,180}[A-Za-z0-9])?$ ]]; }
valid_host()     { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,250}[A-Za-z0-9])?$ ]]; }
valid_hosts()    { [[ -z "$1" ]] && return 0; local h; local -a l; [[ "$1" != *, ]] || return 1; IFS=, read -ra l <<<"$1"; for h in "${l[@]}"; do valid_host "$h" || return 1; done; }
# The -alpine images cannot create a database as an unprivileged account, so they are refused
valid_pgimage()  { valid_image "$1" && [[ "$1" != *alpine* && "$(pg_major "$1")" =~ ^[0-9]+$ ]]; }
pg_major()       { local t=${1%%@*}; t=${t##*/}; [[ "$t" == *:* ]] || return 0; t=${t##*:}; printf '%s' "${t%%[!0-9]*}"; }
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
        MEALIE_ENABLED|TANDOOR_ENABLED|IMPORTER_ENABLED|ADMIN_SETUP|MEALIE_SIGNUP|TANDOOR_SIGNUP) valid_yesno "$v" ;;
        ADMIN_USER)                            [[ "$v" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] ;;
        ADMIN_EMAIL)                           valid_email "$v" && [[ "${v,,}" != changeme@example.com ]] ;;
        MEALIE_IMAGE|TANDOOR_IMAGE)            valid_repo "$v" ;;
        MEALIE_VERSION|TANDOOR_VERSION)        valid_version "$v" ;;
        MEALIE_PORT|TANDOOR_PORT|IMPORTER_PORT|SMTP_PORT) valid_port "$v" ;;
        MEALIE_URL|TANDOOR_URL|IMPORTER_URL)   valid_app_url "$v" ;;
        TANDOOR_HOSTS)                         valid_hosts "$v" ;;
        MEALIE_CONTAINER|TANDOOR_CONTAINER|IMPORTER_CONTAINER|PROXY_CONTAINER) valid_name "$v" && (( ${#v} >= 2 )) ;;
        MEALIE_MEM_LIMIT|TANDOOR_MEM_LIMIT|IMPORTER_MEM_LIMIT|POSTGRES_MEM_LIMIT) valid_memlimit "$v" ;;
        MEALIE_DB)                             in_list "$v" sqlite postgres ;;
        TANDOOR_IMPORT_LIMIT)                  valid_uint "$v" && (( ${#v} <= 6 && 10#$v >= 1 )) ;;
        TANDOOR_WORKERS)                       valid_uint "$v" && (( 10#$v <= 32 )) ;;
        POSTGRES_IMAGE)                        valid_pgimage "$v" ;;
        SMTP_HOST)                             [[ -z "$v" ]] || valid_host "$v" ;;
        SMTP_SECURITY)                         in_list "$v" starttls ssl none ;;
        SMTP_USER)                             [[ -z "$v" || "$v" =~ ^[A-Za-z0-9._%+@=-]{1,200}$ ]] ;;
        SMTP_FROM)                             [[ -z "$v" ]] || valid_email "$v" ;;
        TLS_MODE)                              in_list "$v" off files internal ;;
        TRUSTED_PROXIES)                       valid_cidrs "$v" ;;
        PROXY_IMAGE|IMPORTER_IMAGE)            valid_image "$v" ;;
        SERVICE_USER)                          valid_user "$v" ;;
        SERVICE_UID|SERVICE_GID)               valid_id "$v" ;;
        RESTART_POLICY)                        in_list "$v" unless-stopped always on-failure no ;;
        LOG_MAX_SIZE)                          valid_size "$v" ;;
        SECRETS_BACKEND)                       in_list "$v" auto systemd-creds openssl ;;
        DASHBOARD_LINK)                        in_list "$v" auto yes no ;;
        MEALIE_SUBDOMAIN|TANDOOR_SUBDOMAIN|IMPORTER_SUBDOMAIN) valid_label "$v" ;;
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
        [INSTALL_DIR]="/opt/mealie-tandoor"
        [DATA_DIR]="/opt/mealie-tandoor/data"
        [BACKUP_DIR]="/var/backups/mealie-tandoor"
        [BACKUP_KEEP]="10"
        [BACKUP_FORMAT]="host"
        [BACKUP_PASSPHRASE_FILE]=""
        [BACKUP_SCHEDULE]="off"
        [BIND_ADDRESS]="0.0.0.0"
        [HOST_IP]=""
        [TIMEZONE]="$(detect_timezone)"
        [ADMIN_SETUP]="yes"
        [ADMIN_USER]="admin"
        [ADMIN_EMAIL]="admin@example.com"
        [MEALIE_ENABLED]="yes"
        [MEALIE_IMAGE]="ghcr.io/mealie-recipes/mealie"
        [MEALIE_VERSION]="3.33.0"
        [MEALIE_PORT]="9925"
        [MEALIE_URL]=""
        [MEALIE_CONTAINER]="mealie"
        [MEALIE_MEM_LIMIT]="1g"
        [MEALIE_DB]="sqlite"
        [MEALIE_SIGNUP]="no"
        [TANDOOR_ENABLED]="yes"
        [TANDOOR_IMAGE]="vabene1111/recipes"
        [TANDOOR_VERSION]="2.7.11"
        [TANDOOR_PORT]="9926"
        [TANDOOR_URL]=""
        [TANDOOR_HOSTS]=""
        [TANDOOR_CONTAINER]="tandoor"
        [TANDOOR_MEM_LIMIT]="2g"
        [TANDOOR_WORKERS]="3"
        [TANDOOR_IMPORT_LIMIT]="2000"
        [TANDOOR_SIGNUP]="no"
        [IMPORTER_ENABLED]="yes"
        [IMPORTER_IMAGE]="python:3.13-alpine"
        [IMPORTER_PORT]="9927"
        [IMPORTER_URL]=""
        [IMPORTER_CONTAINER]="recipe-importer"
        [IMPORTER_MEM_LIMIT]="192m"
        [POSTGRES_IMAGE]="postgres:17"
        [POSTGRES_MEM_LIMIT]="512m"
        [SMTP_HOST]=""
        [SMTP_PORT]="587"
        [SMTP_SECURITY]="starttls"
        [SMTP_USER]=""
        [SMTP_FROM]=""
        [TLS_MODE]="off"
        [TLS_CERT_FILE]=""
        [TLS_KEY_FILE]=""
        [TRUSTED_PROXIES]=""
        [PROXY_IMAGE]="caddy:2.11.9-alpine"
        [PROXY_CONTAINER]="mealie-tandoor-proxy"
        [SERVICE_USER]="recipeapps"
        [SERVICE_UID]=""
        [SERVICE_GID]=""
        [RESTART_POLICY]="unless-stopped"
        [LOG_MAX_SIZE]="10m"
        [LOG_MAX_FILE]="3"
        [SECRETS_BACKEND]="auto"
        [DASHBOARD_LINK]="auto"
        [MEALIE_SUBDOMAIN]="mealie"
        [TANDOOR_SUBDOMAIN]="tandoor"
        [IMPORTER_SUBDOMAIN]="recipe-import"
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
        printf '# Edit with the menu (Settings) or: %s --set KEY VALUE\n' "$(basename "$MT_INSTALL_BIN")"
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
    [[ -n "$(enabled_apps)" ]] || { log_error "Both apps are turned off; set MEALIE_ENABLED or TANDOOR_ENABLED to yes."; return 1; }
    local a dup
    dup=$(for a in $(enabled_services); do app_cfg "$a" PORT; printf '\n'; done | sort | uniq -d | head -n1)
    [[ -z "$dup" ]] || { log_error "Port $dup is set for more than one of Mealie, Tandoor and the importer."; return 1; }
    if [[ "${CFG[TLS_MODE]}" == files ]]; then
        [[ -n "${CFG[TLS_CERT_FILE]}" && -n "${CFG[TLS_KEY_FILE]}" ]] || { log_error "TLS_MODE=files needs TLS_CERT_FILE and TLS_KEY_FILE."; return 1; }
    fi
    if [[ -n "${CFG[SMTP_HOST]}" && -z "${CFG[SMTP_FROM]}" ]]; then log_error "SMTP_HOST needs a sender address in SMTP_FROM."; return 1; fi
    local -a names=("${CFG[MEALIE_CONTAINER]}" "${CFG[TANDOOR_CONTAINER]}" "${CFG[IMPORTER_CONTAINER]}" "${CFG[PROXY_CONTAINER]}" "$(db_container mealie)" "$(db_container tandoor)")
    [[ $(printf '%s\n' "${names[@]}" | sort -u | wc -l) -eq 6 ]] || { log_error "Container names must differ: ${names[*]}"; return 1; }
}

# -----------------------------------------------------------------------------
# APP HELPERS   (app = mealie | tandoor)
# -----------------------------------------------------------------------------
app_key()      { printf '%s_%s' "${1^^}" "$2"; }                 # app_key mealie PORT -> MEALIE_PORT
app_cfg()      { printf '%s' "${CFG[$(app_key "$1" "$2")]}"; }
app_on()       { [[ "$(app_cfg "$1" ENABLED)" == yes ]]; }
enabled_apps() { local a; for a in $ALL_APPS; do app_on "$a" && printf '%s ' "$a"; done; return 0; }

enabled_services() { enabled_apps; if app_on importer; then printf 'importer '; fi; }
app_repo()     { if [[ "$1" == mealie ]]; then printf '%s' "$MEALIE_REPO"; else printf '%s' "$TANDOOR_REPO"; fi; }
app_data()     { printf '%s/%s' "${CFG[DATA_DIR]}" "$1"; }
valid_app()    { in_list "$1" mealie tandoor; }

image_ref() {   # Mealie tags its releases v3.33.0, Tandoor 2.7.11
    local v; v=$(app_cfg "$1" VERSION)
    [[ "$1" == mealie ]] && is_semver "$v" && v="v$v"
    printf '%s:%s' "$(app_cfg "$1" IMAGE)" "$v"
}
image_id()     { docker image inspect -f '{{.Id}}' "$1" 2>/dev/null || true; }

# Databases: Tandoor always has its own PostgreSQL, Mealie only with MEALIE_DB=postgres
app_db()       { [[ "$1" == tandoor || "${CFG[MEALIE_DB]}" == postgres ]]; }
any_db()       { local a; for a in $(enabled_apps); do app_db "$a" && return 0; done; return 1; }
db_container() { printf '%s-db' "$(app_cfg "$1" CONTAINER)"; }
db_dir()       { printf '%s/db' "$(app_data "$1")"; }
app_files()    { if [[ "$1" == mealie ]]; then printf files; else printf media; fi; }      # what is backed up besides the database
app_env_file() { printf '%s/%s.env' "$MT_CONF_DIR" "$1"; }

tls_on()       { [[ "${CFG[TLS_MODE]}" != off ]]; }
gate_on()      { tls_on; }                                        # the bundled Caddy proxy only does HTTPS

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

app_hosts() {   # every name and address APP can be opened at without an extra setting, the main one first
    local h
    { url_host "$(app_url "$1")"; printf '\n'; host_ips; hostname -s | tr '[:upper:]' '[:lower:]'
      [[ "$1" == tandoor && -n "${CFG[TANDOOR_HOSTS]}" ]] && tr ',' '\n' <<<"${CFG[TANDOOR_HOSTS]}"
      printf 'localhost\n127.0.0.1\n'
    } | while read -r h; do [[ "$h" == *:* ]] && h="[$h]"; printf '%s\n' "$h"; done | awk 'NF && !s[tolower($0)]++'
}
# Tandoor (Django) answers "Bad Request (400)" at a name that is not in ALLOWED_HOSTS. The container's own names
# are there for a reverse proxy that passes them on.
tandoor_allowed() { { app_hosts tandoor; printf 'tandoor\n%s\n' "${CFG[TANDOOR_CONTAINER]}"; } | awk 'NF && !s[tolower($0)]++' | paste -sd, -; }
# Forms are accepted from the page's own address; these cover a reverse proxy that does not say it uses HTTPS
tandoor_origins() {
    local h
    { app_url tandoor; printf '\n'
      while read -r h; do printf '%s://%s:%s\n' "$(own_scheme)" "$h" "${CFG[TANDOOR_PORT]}"; done < <(app_hosts tandoor)
      [[ -n "${CFG[TANDOOR_HOSTS]}" ]] && tr ',' '\n' <<<"${CFG[TANDOOR_HOSTS]}" | sed 's#^#https://#'
      true
    } | awk 'NF && !s[$0]++' | paste -sd, -
}
# tandoor_rejected  -- names Tandoor refused since its container started, and still would
tandoor_rejected() {
    local log ok h
    log=$(docker logs "${CFG[TANDOOR_CONTAINER]}" 2>&1 | grep -oE "Invalid HTTP_HOST header: '[^']+'" | sed "s/^[^']*'//; s/'\$//" | sort -u) || return 0
    ok=$(tandoor_allowed | tr ',' '\n')
    while read -r h; do
        [[ -n "$h" ]] || continue
        h=$(url_host "http://$h"); valid_host "$h" && ! grep -qixF -- "$h" <<<"$ok" && printf '%s\n' "${h,,}"
    done <<<"$log" | sort -u
    return 0
}

# -----------------------------------------------------------------------------
# SECRETS VAULT (Tandoor's secret key, database passwords, first admin password, mail password)
# -----------------------------------------------------------------------------
state_get() { cat "$MT_STATE_DIR/$1" 2>/dev/null || true; }

state_set() { (( DRY_RUN )) && return 0; mkdir -p "$MT_STATE_DIR"; printf '%s\n' "$2" >"$MT_STATE_DIR/$1"; }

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
        printf '# mealie-tandoor-secrets v1 backend=%s\n' "$backend"
        case "$backend" in
            systemd-creds) systemd-creds encrypt --name=mealie-tandoor-secrets - - ;;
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
    [[ "$hdr" == "# mealie-tandoor-secrets v1 backend="* ]] || return 1
    backend=${hdr##*backend=}
    case "$backend" in
        systemd-creds) tail -n +2 "$SECRETS_FILE" | systemd-creds decrypt --name=mealie-tandoor-secrets - - ;;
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

# -----------------------------------------------------------------------------
# FIRST ADMIN ACCOUNT
# Mealie starts with a published default login (changeme@example.com), and Tandoor lets the first visitor create the
# admin. Both are closed right after the first start, unless ADMIN_SETUP=no.
# -----------------------------------------------------------------------------
# The password always arrives on stdin, never on a command line.
readonly MEALIE_PY='
import sys
from mealie.core.security.security import hash_password
from mealie.db.db_setup import session_context
from mealie.repos.repository_factory import AllRepositories
mode, name, mail = sys.argv[1:4]
pw = sys.stdin.readline().rstrip("\n")
with session_context() as s:
    users = AllRepositories(s, group_id=None, household_id=None).users
    if mode == "first":
        u = users.get_one("changeme@example.com", "email")
        if not u:
            print("MT:exists"); sys.exit(0)
    else:
        u = users.get_one(name, "username") or users.get_one(mail.lower(), "email")
        if not u:
            print("MT:nouser"); sys.exit(0)
    users.update_password(u.id, hash_password(pw))
    u = users.get_one(u.id)
    if mode == "first":
        u.username, u.full_name, u.email = name, name, mail.lower()
    u.login_attemps, u.locked_at = 0, None
    users.update(u.id, u)
    print("MT:ok")
'
readonly TANDOOR_PY='
import os, sys
from django.contrib.auth.models import User
from django.contrib.auth.password_validation import validate_password
from django.core.exceptions import ValidationError
from django_scopes import scopes_disabled
from allauth.account.models import EmailAddress
from cookbook.helper.permission_helper import create_space_for_user
mode, name, mail = os.environ["MT_MODE"], os.environ["MT_NAME"], os.environ["MT_MAIL"]
pw = sys.stdin.readline().rstrip("\n")
def run():
    with scopes_disabled():
        if mode == "first":
            if User.objects.exists():
                return "exists"
            u = User(username=name, email=mail, is_superuser=True, is_staff=True)
        else:
            u = User.objects.filter(username=name).first()
            if not u:
                return "nouser"
        try:
            validate_password(pw, user=u)
        except ValidationError as e:
            return "weak " + " ".join(e.messages)
        u.set_password(pw)
        u.save()
        if mode == "first":
            create_space_for_user(u)
            EmailAddress.objects.create(user=u, email=mail, primary=True, verified=True)
        return "ok"
print("MT:" + run())
'
app_python() {   # app_python APP MODE  (password on stdin) -> ok | exists | nouser | weak ... | failed
    local c out; c=$(app_cfg "$1" CONTAINER)
    if [[ "$1" == mealie ]]; then
        out=$(docker exec -i "$c" python -c "$MEALIE_PY" "$2" "${CFG[ADMIN_USER]}" "${CFG[ADMIN_EMAIL]}" 2>&1) || true
    else
        out=$(docker exec -i -e MT_MODE="$2" -e MT_NAME="${CFG[ADMIN_USER]}" -e MT_MAIL="${CFG[ADMIN_EMAIL]}" "$c" \
            /opt/recipes/venv/bin/python manage.py shell -c "$TANDOOR_PY" 2>&1) || true
    fi
    if grep -q '^MT:' <<<"$out"; then sed -n 's/^MT://p' <<<"$out" | tail -n1; else _log_file ERROR "$1 account step: $(tail -n 5 <<<"$out")"; printf 'failed'; fi
}
app_unclaimed() {   # app_unclaimed APP -> does it still have its default login, or no account at all?
    if [[ "$1" == mealie ]]; then app_curl mealie /api/app/about/startup-info 2>/dev/null | has '"isFirstLogin":true'
    else app_curl tandoor /accounts/login/ -o /dev/null -w '%{redirect_url}' 2>/dev/null | has '/setup/'; fi
}
admin_setup() {
    (( DRY_RUN )) && return 0
    local a r pw="" made="" said=""
    for a in $(enabled_apps); do
        app_unclaimed "$a" || continue
        if [[ "${CFG[ADMIN_SETUP]}" == no ]]; then
            if [[ "$a" == mealie ]]; then log_warn "Mealie still has its public default login (changeme@example.com / MyPassword). Sign in and change it now."
            else log_warn "Tandoor has no account yet: the first person to open it becomes the admin. Open it now."; fi
            continue
        fi
        [[ -n "$said" ]] || log_step "First admin account"; said=1
        load_secrets
        pw=${SECRETS[ADMIN_PASSWORD]:-}
        if [[ -z "$pw" ]]; then pw=$(gen_password); set_secret ADMIN_PASSWORD "$pw"; fi
        r=$(app_python "$a" first <<<"$pw")
        case "$r" in
            ok)     log_ok "${APP_TITLE[$a]}: account '${CFG[ADMIN_USER]}' created"; made=1 ;;
            exists) ;;
            *)      log_error "${APP_TITLE[$a]}: the admin account could not be created ($r). It is still open to anyone: sign in and claim it now." ;;
        esac
    done
    [[ -z "$made" ]] || announce_password "$pw"
}
announce_password() {   # shown on screen and kept in a root-only file; never in the run log
    printf '  %s[ OK ]%s Sign in as %s%s%s with password %s%s%s\n' "$G" "$NC" "$B" "${CFG[ADMIN_USER]}" "$NC" "$B" "$1" "$NC"
    printf '%s\n' "$1" | write_file "$MT_CONF_DIR/initial-admin-password" 600 root:root
    log_info "Also in $MT_CONF_DIR/initial-admin-password (root only); delete it once you have stored the password."
}
# set_admin_password  -- new password for ADMIN_USER in every running app; also the way back in after a lost one
set_admin_password() {
    require_installed
    local pw="" a r
    if is_tty; then
        while [[ ${#pw} -lt 10 ]]; do
            ask_secret pw "New password for ${CFG[ADMIN_USER]} (10+ characters, Enter = generate one)"
            [[ -z "$pw" ]] && break
            [[ ${#pw} -lt 10 ]] && log_warn "Too short."
        done
    else
        IFS= read -r pw || true
        [[ -z "$pw" || ${#pw} -ge 10 ]] || die "The password must be at least 10 characters."
    fi
    if (( DRY_RUN )); then log_info "[dry-run] would set the password of '${CFG[ADMIN_USER]}'"; return 0; fi
    local gen=""; if [[ -z "$pw" ]]; then pw=$(gen_password); gen=1; fi
    local done_any=""
    for a in $(enabled_apps); do
        [[ "$(container_state "$(app_cfg "$a" CONTAINER)")" == running ]] || { log_warn "${APP_TITLE[$a]} is not running; skipped."; continue; }
        r=$(app_python "$a" reset <<<"$pw")
        case "$r" in
            ok)     log_ok "${APP_TITLE[$a]}: password of '${CFG[ADMIN_USER]}' changed"; done_any=1 ;;
            nouser) log_warn "${APP_TITLE[$a]} has no account '${CFG[ADMIN_USER]}' (set ADMIN_USER to an existing one)." ;;
            *)      log_error "${APP_TITLE[$a]}: $r" ;;
        esac
    done
    [[ -n "$done_any" ]] || die "No password was changed."
    set_secret ADMIN_PASSWORD "$pw"
    if [[ -n "$gen" ]]; then announce_password "$pw"; else run rm -f -- "$MT_CONF_DIR/initial-admin-password"; fi
}
set_smtp_password() {
    local s=""
    if is_tty; then ask_secret s "Mail server password (hidden)"; else IFS= read -r s || true; fi
    [[ -n "$s" ]] || { log_warn "No password entered."; return 0; }
    set_secret SMTP_PASSWORD "$s"
}

set_secret() {   # set_secret KEY VALUE  (saves the vault)
    load_secrets
    SECRETS[$1]=$2
    (( DRY_RUN )) || install -d -m 0700 "$MT_CONF_DIR"
    save_secrets
}

# secrets_init  -- generate what can be generated, insist on what cannot
secrets_init() {
    log_step "Secrets"
    load_secrets
    local k; local -a need=()
    # Made once and then kept: new ones would lock the databases and sign everybody out
    app_on tandoor && need+=(TANDOOR_SECRET_KEY TANDOOR_DB_PASSWORD)
    app_on mealie && app_db mealie && need+=(MEALIE_DB_PASSWORD)
    for k in "${need[@]}"; do
        [[ -n "${SECRETS[$k]:-}" ]] && continue
        if (( DRY_RUN )); then log_info "[dry-run] would generate $k"; else SECRETS[$k]=$(openssl rand -hex 32); save_secrets; fi
    done
    if [[ -n "${CFG[SMTP_HOST]}" && -n "${CFG[SMTP_USER]}" && -z "${SECRETS[SMTP_PASSWORD]:-}" ]]; then
        (( DRY_RUN )) || die "SMTP_USER is set but its password is missing (--smtp-password, or menu 2 > 5)."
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
                                          --shell /usr/sbin/nologin --comment "mealie-tandoor service account")
        [[ -n "$gid" ]] && gargs+=(--gid "$gid")
        [[ -n "$uid" ]] && uargs+=(--uid "$uid")
        getent group "$u" >/dev/null || run groupadd "${gargs[@]}" "$u"
        run useradd "${uargs[@]}" --gid "$u" "$u"
        (( DRY_RUN )) || log_ok "Created system account '$u' (nologin, no home, not in docker group)"
    fi
    if id -nG "$u" 2>/dev/null | tr ' ' '\n' | has -x docker; then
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
port_listening() { ss -H -ltn 2>/dev/null | awk '{print $4}' | has -E "[:.]$1\$"; }
port_ours()      { docker ps --filter "label=com.docker.compose.project=$PROJECT_NAME" --format '{{.Ports}}' 2>/dev/null | has -E ":$1->"; }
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
    for a in $(enabled_services); do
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
        openssl x509 -in "$c" -noout -checkhost "$h" 2>/dev/null | has 'does match' \
            || openssl x509 -in "$c" -noout -checkip "$h" 2>/dev/null | has 'does match' \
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
# BUNDLED PROXY (Caddy): HTTPS for both apps
# -----------------------------------------------------------------------------
caddy_file() { printf '%s/Caddyfile' "${CFG[INSTALL_DIR]}"; }

site_address() {   # site_address APP -> Caddy site address(es)
    local p=${GATE_PORT[$1]} h out="" s
    case "${CFG[TLS_MODE]}" in
        files) printf 'https://:%s' "$p" ;;
        internal)   # a certificate needs names: everything the app can be opened at
            while read -r h; do s="https://$h:$p"; out+="${out:+, }$s"; done < <(app_hosts "$1")
            printf '%s' "$out" ;;
    esac
}

render_caddyfile() {
    local a first=""
    for a in $(enabled_services); do first=${first:-$a}; done
    printf '# Generated by %s v%s -- do not edit; change settings with the installer.\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf '{\n\tadmin off\n\tpersist_config off\n\tauto_https disable_redirects\n'
    if [[ "${CFG[TLS_MODE]}" == internal ]]; then
        printf '\tskip_install_trust\n\tdefault_sni %s\n' "$(url_host "$(app_url "$first")")"
    fi
    printf '\tservers {\n'
    [[ -n "${CFG[TRUSTED_PROXIES]}" ]] && printf '\t\ttrusted_proxies static %s\n' "${CFG[TRUSTED_PROXIES]//,/ }"
    printf '\t\tlistener_wrappers {\n\t\t\thttp_redirect\n\t\t\ttls\n\t\t}\n\t}\n}\n'
    for a in $(enabled_services); do
        printf '\n%s {\n' "$(site_address "$a")"
        if [[ "${CFG[TLS_MODE]}" == files ]]; then printf '\ttls /tls/cert.pem /tls/key.pem\n'; else printf '\ttls internal\n'; fi
        printf '\treverse_proxy %s:%s\n}\n' "$a" "${APP_PORT[$a]}"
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

# Tandoor's web server always listens on IPv6 as well and stops with an error on a host without it. There it gets
# its own configuration back minus that one line, read from the image so it stays that of the installed version.
nginx_template() { printf '%s/tandoor-nginx.template' "${CFG[INSTALL_DIR]}"; }
write_nginx_template() {
    app_on tandoor && [[ ! -e "$IPV6_PROC" ]] || return 0
    if (( DRY_RUN )); then log_info "[dry-run] no IPv6 on this host: would write $(nginx_template)"; return 0; fi
    local t
    t=$(docker run --rm --network none --entrypoint cat "$(image_ref tandoor)" /opt/recipes/http.d/Recipes.conf.template | grep -v 'listen \[::\]') \
        || die "Could not read Tandoor's web server configuration from $(image_ref tandoor)."
    printf '%s\n' "$t" | write_file "$(nginx_template)" 644 root:root
    log_info "This host has no IPv6: Tandoor's web server listens on IPv4 only"
}

compose_common() {   # compose_common [rw]
    cat <<EOT
    pull_policy: never          # pulled by the installer, so updates never happen by surprise
    user: "$PUID:$PGID"
    restart: "${CFG[RESTART_POLICY]}"
    read_only: $([[ "${1:-}" == rw ]] && echo false || echo true)
    cap_drop: ["ALL"]
    security_opt: ["no-new-privileges:true"]
    labels:
      $LABEL: "$SCRIPT_VERSION"
    logging:
      driver: json-file
      options:
        max-size: "${CFG[LOG_MAX_SIZE]}"
        max-file: "${CFG[LOG_MAX_FILE]}"
EOT
}

render_db_service() {
    local a=$1
    printf '  %s-db:\n    image: "%s"\n    container_name: "%s"\n' "$a" "${CFG[POSTGRES_IMAGE]}" "$(db_container "$a")"
    compose_common
    [[ -n "${CFG[POSTGRES_MEM_LIMIT]}" ]] && printf '    mem_limit: "%s"\n' "${CFG[POSTGRES_MEM_LIMIT]}"
    cat <<EOT
    shm_size: "128m"
    stop_grace_period: 60s
    tmpfs: ["/tmp:mode=1777", "/var/run/postgresql:mode=1777"]
    networks: [data]
    volumes:
      - "$(db_dir "$a"):/var/lib/postgresql/data"
    environment:
      TZ: "${CFG[TIMEZONE]}"
      PGDATA: "/var/lib/postgresql/data"
      POSTGRES_USER: "$a"
      POSTGRES_DB: "$a"
      POSTGRES_PASSWORD: "\${MT_${a^^}_DB_PASSWORD:?start with $SCRIPT_NAME (it injects the secrets)}"
    healthcheck:
      test: ["CMD", "pg_isready", "-q", "-h", "127.0.0.1", "-U", "$a"]
      interval: 5s
      timeout: 5s
      retries: 60
EOT
}

smtp_env() {   # the same mail server, in each app's own variable names
    [[ -n "${CFG[SMTP_HOST]}" ]] || return 0
    local sec=${CFG[SMTP_SECURITY]}
    if [[ "$1" == mealie ]]; then
        local s=TLS; [[ $sec == ssl ]] && s=SSL; [[ $sec == none ]] && s=NONE
        printf '      SMTP_HOST: "%s"\n      SMTP_PORT: "%s"\n      SMTP_AUTH_STRATEGY: "%s"\n      SMTP_FROM_EMAIL: "%s"\n      SMTP_FROM_NAME: "Mealie"\n' \
            "${CFG[SMTP_HOST]}" "${CFG[SMTP_PORT]}" "$s" "${CFG[SMTP_FROM]}"
        [[ -n "${CFG[SMTP_USER]}" ]] && printf '      SMTP_USER: "%s"\n      SMTP_PASSWORD: "${MT_SMTP_PASSWORD:?start with %s (it injects the secrets)}"\n' "${CFG[SMTP_USER]}" "$SCRIPT_NAME"
    else
        printf '      EMAIL_HOST: "%s"\n      EMAIL_PORT: "%s"\n      EMAIL_USE_TLS: "%s"\n      EMAIL_USE_SSL: "%s"\n      DEFAULT_FROM_EMAIL: "%s"\n' \
            "${CFG[SMTP_HOST]}" "${CFG[SMTP_PORT]}" "$([[ $sec == starttls ]] && echo 1 || echo 0)" "$([[ $sec == ssl ]] && echo 1 || echo 0)" "${CFG[SMTP_FROM]}"
        [[ -n "${CFG[SMTP_USER]}" ]] && printf '      EMAIL_HOST_USER: "%s"\n      EMAIL_HOST_PASSWORD: "${MT_SMTP_PASSWORD:?start with %s (it injects the secrets)}"\n' "${CFG[SMTP_USER]}" "$SCRIPT_NAME"
    fi
    return 0
}

render_app_service() {
    local a=$1 mem d; d=$(app_data "$a")
    printf '  %s:\n    image: "%s"\n    container_name: "%s"\n' "$a" "$(image_ref "$a")" "$(app_cfg "$a" CONTAINER)"
    # Tandoor writes its web server configuration into its own program folder at every start
    if [[ "$a" == tandoor ]]; then compose_common rw; else compose_common; printf '    init: true\n'; fi
    mem=$(app_cfg "$a" MEM_LIMIT); [[ -n "$mem" ]] && printf '    mem_limit: "%s"\n' "$mem"
    printf '    stop_grace_period: 30s\n    tmpfs: ["/tmp:mode=1777"]\n    networks: [default%s]\n' "$(app_db "$a" && echo ', data')"
    app_db "$a" && printf '    depends_on:\n      %s-db:\n        condition: service_healthy\n' "$a"
    gate_on || printf '    ports:\n      - "%s"\n' "$(port_spec "$(app_cfg "$a" PORT)" "${APP_PORT[$a]}")"
    [[ -s "$(app_env_file "$a")" ]] && printf '    env_file:\n      - "%s"\n' "$(app_env_file "$a")"
    printf '    volumes:\n'
    if [[ "$a" == mealie ]]; then
        cat <<EOT
      - "$d/files:/app/data"
    environment:
      TZ: "${CFG[TIMEZONE]}"
      PUID: "$PUID"
      PGID: "$PGID"
      BASE_URL: "$(app_url mealie)"
      ALLOW_SIGNUP: "$([[ "${CFG[MEALIE_SIGNUP]}" == yes ]] && echo true || echo false)"
EOT
        [[ -n "${CFG[TRUSTED_PROXIES]}" ]] && printf '      HOST_IP: "%s%s"\n' "${CFG[TRUSTED_PROXIES]}" "$(gate_on && echo ',172.16.0.0/12,192.168.0.0/16,10.0.0.0/8')"
        if app_db mealie; then
            cat <<EOT
      DB_ENGINE: "postgres"
      POSTGRES_SERVER: "mealie-db"
      POSTGRES_PORT: "5432"
      POSTGRES_USER: "mealie"
      POSTGRES_DB: "mealie"
      POSTGRES_PASSWORD: "\${MT_MEALIE_DB_PASSWORD:?start with $SCRIPT_NAME (it injects the secrets)}"
EOT
        else printf '      DB_ENGINE: "sqlite"\n'; fi
    else
        cat <<EOT
      - "$d/media:/opt/recipes/mediafiles"
      - "$d/static:/opt/recipes/staticfiles"
$([[ -e "$IPV6_PROC" ]] || printf '      - "%s:/opt/recipes/http.d/Recipes.conf.template:ro"\n' "$(nginx_template)")
    environment:
      TZ: "${CFG[TIMEZONE]}"
      HOME: "/tmp"
      TANDOOR_PORT: "${APP_PORT[tandoor]}"
      GUNICORN_WORKERS: "${CFG[TANDOOR_WORKERS]}"
      DRF_THROTTLE_RECIPE_URL_IMPORT: "${CFG[TANDOOR_IMPORT_LIMIT]}/hour"
      SECRET_KEY: "\${MT_TANDOOR_SECRET_KEY:?start with $SCRIPT_NAME (it injects the secrets)}"
      ALLOWED_HOSTS: "$(tandoor_allowed)"
      CSRF_TRUSTED_ORIGINS: "$(tandoor_origins)"
      ENABLE_SIGNUP: "$([[ "${CFG[TANDOOR_SIGNUP]}" == yes ]] && echo 1 || echo 0)"
      DB_ENGINE: "django.db.backends.postgresql"
      POSTGRES_HOST: "tandoor-db"
      POSTGRES_PORT: "5432"
      POSTGRES_USER: "tandoor"
      POSTGRES_DB: "tandoor"
      POSTGRES_PASSWORD: "\${MT_TANDOOR_DB_PASSWORD:?start with $SCRIPT_NAME (it injects the secrets)}"
EOT
    fi
    smtp_env "$a"
}

importer_dir() { printf '%s/importer' "${CFG[INSTALL_DIR]}"; }
render_importer_service() {
    local a
    printf '  importer:\n    image: "%s"\n    container_name: "%s"\n' "${CFG[IMPORTER_IMAGE]}" "${CFG[IMPORTER_CONTAINER]}"
    compose_common
    printf '    init: true\n'
    [[ -n "${CFG[IMPORTER_MEM_LIMIT]}" ]] && printf '    mem_limit: "%s"\n' "${CFG[IMPORTER_MEM_LIMIT]}"
    printf '    tmpfs: ["/tmp:mode=1777"]\n    networks: [default]\n    command: ["python3", "-u", "/app/importer.py"]\n'
    gate_on || printf '    ports:\n      - "%s"\n' "$(port_spec "${CFG[IMPORTER_PORT]}" "${APP_PORT[importer]}")"
    printf '    volumes:\n      - "%s:/app:ro"\n      - "%s:/data"\n    environment:\n' "$(importer_dir)" "$(app_data importer)"
    printf '      TZ: "%s"\n      PYTHONDONTWRITEBYTECODE: "1"\n      PYTHONIOENCODING: "utf-8"\n      MT_VERSION: "%s"\n      MT_PORT: "%s"\n      MT_TRUST_XFF: "%s"\n      MT_DATA: "/data"\n      MT_DELAY: "%s"\n      MT_APP_SUM: "%s"\n' \
        "${CFG[TIMEZONE]}" "$SCRIPT_VERSION" "${APP_PORT[importer]}" "$(gate_on && echo 1 || echo 0)" "${IMPORT_DELAY:-3}" "$(emit_importer | sha256sum | cut -c1-16)"
    for a in $(enabled_apps); do
        printf '      MT_%s_API: "http://%s:%s"\n      MT_%s_URL: "%s"\n' "${a^^}" "$a" "${APP_PORT[$a]}" "${a^^}" "$(app_url "$a")"
    done
}
write_importer() {
    app_on importer || return 0
    run install -d -m 0755 -o root -g root "$(importer_dir)"
    emit_importer | write_file "$(importer_dir)/importer.py" 644 root:root
}

render_compose() {
    resolve_ids
    local a
    printf '# Generated by %s v%s -- do not edit; change settings with the installer.\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf '# Secrets are injected by the installer at start time and never written here.\n'
    printf 'name: %s\n\nservices:\n' "$PROJECT_NAME"
    for a in $(enabled_services); do
        if [[ "$a" == importer ]]; then render_importer_service; printf '\n'; continue; fi
        render_app_service "$a" | sed '/^$/d'; printf '\n'
        if app_db "$a"; then render_db_service "$a"; printf '\n'; fi
    done
    if gate_on; then
        printf '  proxy:\n    image: "%s"\n    container_name: "%s"\n' "${CFG[PROXY_IMAGE]}" "${CFG[PROXY_CONTAINER]}"
        compose_common
        # The Caddy binary carries this file capability and will not start if it is dropped
        printf '    init: true\n    tmpfs: ["/tmp:mode=1777"]\n    cap_add: ["NET_BIND_SERVICE"]\n    mem_limit: "128m"\n    depends_on:\n'
        for a in $(enabled_services); do printf '      - %s\n' "$a"; done
        printf '    ports:\n'
        for a in $(enabled_services); do printf '      - "%s"\n' "$(port_spec "$(app_cfg "$a" PORT)" "${GATE_PORT[$a]}")"; done
        printf '    volumes:\n      - "%s:/etc/caddy/Caddyfile:ro"\n' "$(caddy_file)"
        printf '      - "%s/proxy/data:/data"\n      - "%s/proxy/config:/config"\n' "${CFG[DATA_DIR]}" "${CFG[DATA_DIR]}"
        [[ "${CFG[TLS_MODE]}" == files ]] && printf '      - "%s:/tls:ro"\n' "$(tls_dir)"
        printf '    environment:\n      TZ: "%s"\n      MT_CONFIG_SUM: "%s"\n\n' "${CFG[TIMEZONE]}" "$(render_caddyfile | sha256sum | cut -c1-16)"
    fi
    printf 'networks:\n  default: {}\n'
    any_db && printf '  data:\n    internal: true          # the databases reach nothing but their own app\n'
    return 0
}

write_compose() {
    log_step "Configuration files"
    resolve_ids
    write_nginx_template
    write_importer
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
    local mail=${SECRETS[SMTP_PASSWORD]:-}
    _log_file RUN "docker compose -f $f -p $PROJECT_NAME $*"
    MT_TANDOOR_SECRET_KEY="${SECRETS[TANDOOR_SECRET_KEY]:-}" MT_TANDOOR_DB_PASSWORD="${SECRETS[TANDOOR_DB_PASSWORD]:-}" \
    MT_MEALIE_DB_PASSWORD="${SECRETS[MEALIE_DB_PASSWORD]:-}" MT_SMTP_PASSWORD="$mail" \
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

app_curl() {   # app_curl APP PATH [CURL ARGS]  -- ask the app for a page the way a browser on this host would
    local a=$1 path=$2 b=${CFG[BIND_ADDRESS]} h p scheme=http; shift 2
    p=$(app_cfg "$a" PORT)
    [[ "$b" == 0.0.0.0 ]] && b=127.0.0.1
    [[ "$b" == "::" ]] && b="::1"
    [[ "$b" == *:* ]] && b="[$b]"
    tls_on && scheme=https
    h=$(url_host "$(app_url "$a")"); [[ "$h" == *:* ]] && h="[$h]"
    # --insecure: this checks that our own proxy answers on this host, not whether the certificate is trusted
    curl -fsS -m 10 --noproxy '*' --insecure --connect-to "::$b:$p" "$@" "$scheme://$h:$p$path"
}

# app_answers APP  -- the real test: a page through the published port (and proxy, HTTPS, when used)
app_answers() { app_curl "$1" "${APP_HEALTH[$1]}" -o /dev/null 2>/dev/null; }

wait_ready() {   # wait_ready APP...
    (( DRY_RUN )) && return 0
    local a c i bad=0
    for a in "$@"; do
        c=$(app_cfg "$a" CONTAINER)
        for (( i = 0; i < ${READY_TRIES:-240}; i++ )); do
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
# IMAGES, and removal of the ones they replace
# -----------------------------------------------------------------------------
# get_image APP [force]  -- have the wanted image on this host
get_image() {
    local a=$1 mode=${2:-} ref; ref=$(image_ref "$a")
    if [[ -z "$mode" ]] && docker image inspect "$ref" >/dev/null 2>&1; then log_ok "${APP_TITLE[$a]} image present: $ref"; return 0; fi
    (( DRY_RUN )) || disk_guard
    log_step "Pull ${APP_TITLE[$a]} ($ref)"
    run_logged docker pull "$ref" || die "Could not pull $ref. Does that version exist, and does this host reach the internet?"
}

get_images() {   # get_images [force]
    local a r
    for a in $(enabled_apps); do get_image "$a" "${1:-}"; done
    for r in $(app_on importer && printf '%s\n' "${CFG[IMPORTER_IMAGE]}") $(any_db && printf '%s\n' "${CFG[POSTGRES_IMAGE]}") $(gate_on && printf '%s\n' "${CFG[PROXY_IMAGE]}"); do
        [[ -z "${1:-}" ]] && docker image inspect "$r" >/dev/null 2>&1 && continue
        log_step "Pull $r"
        run_logged docker pull "$r" || die "Could not pull $r."
    done
    return 0
}

current_refs() {
    local a; for a in $(enabled_apps); do image_ref "$a"; printf '\n'; done
    app_on importer && printf '%s\n' "${CFG[IMPORTER_IMAGE]}"
    any_db && printf '%s\n' "${CFG[POSTGRES_IMAGE]}"
    gate_on && printf '%s\n' "${CFG[PROXY_IMAGE]}"
    return 0
}
images_file()  { printf '%s/images' "$MT_STATE_DIR"; }

# record_images  -- remember which images this installer brought in: "<ref> <id>" per line
record_images() {
    (( DRY_RUN )) && return 0
    local r id f; f=$(images_file); mkdir -p "$MT_STATE_DIR"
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
        if awk '{print $2}' <<<"$cur" | has -xF "$id"; then                    # same image under an old tag
            docker image rm "$r" >/dev/null 2>&1 || true; continue
        fi
        # by tag when the tag still points at the old image, else by ID (a moved tag such as edge leaves it untagged)
        [[ "$(image_id "$r")" == "$id" ]] && { docker image rm "$r" >/dev/null 2>&1 || true; }
        # Removing by ID can take every tag with it, so an image that carries a tag of yours is left alone
        if [[ -n "$(docker image inspect -f '{{range .RepoTags}}{{println .}}{{end}}' "$id" 2>/dev/null | awk 'NF')" ]]; then
            if [[ "$(image_id "$r")" == "$id" ]]; then kept=$((kept + 1)); keep_lines+="$r $id"$'\n'; fi
        elif docker image inspect "$id" >/dev/null 2>&1 && ! docker image rm "$id" >/dev/null 2>&1; then kept=$((kept + 1)); keep_lines+="$r $id"$'\n'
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

# disk_notice  -- the same warning inside Tandoor, as its space message (a bar at the top for every signed-in user).
# A message you wrote yourself is never replaced. The importer page shows it too; Mealie has no place for one.
readonly NOTICE_MARK="Low disk space on the server"
readonly NOTICE_PY='
import os
from django_scopes import scopes_disabled
from cookbook.models import Space
mark, text = os.environ["MT_MARK"], os.environ["MT_TEXT"]
with scopes_disabled():
    for s in Space.objects.all():
        if s.message == "" or s.message.startswith(mark):
            Space.objects.filter(pk=s.pk).update(message=text[:512])
print("MT:ok")
'
disk_notice() {
    ensure_config
    (( DRY_RUN )) && return 0
    local low mounts text=""; low=$(disk_low_list) || true
    mounts=$(awk '{print $1}' <<<"$low" | paste -sd' ' -)
    [[ -n "$low" ]] && text="$NOTICE_MARK: $(awk '{printf "%s%s has %s free of %s (%s%%)", (NR>1 ? ", " : ""), $1, $2, $3, $4}' <<<"$low"). Ask the administrator to run mealie-tandoor --cleanup."
    if app_on importer && [[ -d "$(importer_dir)" && "$(cat "$(importer_dir)/notice.txt" 2>/dev/null)" != "$text" ]]; then
        printf '%s\n' "$text" | write_file "$(importer_dir)/notice.txt" 644 root:root
    fi
    app_on tandoor && docker_up && [[ "$(container_state "${CFG[TANDOOR_CONTAINER]}")" == running ]] || return 0
    [[ "$mounts" == "$(state_get disk_notice)" ]] && return 0          # only when something changed: this starts a Python process
    if docker exec -e MT_MARK="$NOTICE_MARK" -e MT_TEXT="$text" "${CFG[TANDOOR_CONTAINER]}" \
        /opt/recipes/venv/bin/python manage.py shell -c "$NOTICE_PY" 2>/dev/null | has '^MT:ok'; then
        state_set disk_notice "$mounts"
        if [[ -n "$text" ]]; then log_warn "Low disk space: the warning is now shown in Tandoor"; else log_ok "Disk space is fine again: warning removed from Tandoor"; fi
    fi
    return 0
}

leftovers() {   # copies kept by restores, updates and database upgrades, which nothing deletes on its own
    find "$(dirname "${CFG[DATA_DIR]}")" -maxdepth 1 -type d -name "$(basename "${CFG[DATA_DIR]}").pre-restore-*" 2>/dev/null
    find "${CFG[DATA_DIR]}" -mindepth 2 -maxdepth 2 -type d -name 'db.pre-upgrade-*' 2>/dev/null
    [[ -d "${CFG[BACKUP_DIR]}" ]] && find "${CFG[BACKUP_DIR]}" -maxdepth 1 -type f -name 'pre-update-*.tar.gz' 2>/dev/null
    return 0
}

disk_report() {
    log_step "Disk use"
    printf '\n  %sFree space%s\n' "$B" "$NC"
    df -h "$(existing_dir "${CFG[DATA_DIR]}")" "$(existing_dir "${CFG[BACKUP_DIR]}")" "$(existing_dir "$(docker_root)")" 2>/dev/null \
        | awk 'NR==1 || !seen[$NF]++' | sed 's/^/    /'
    printf '\n  %sData and backups%s\n' "$B" "$NC"
    { du -sh "${CFG[DATA_DIR]}"/*/*/ "${CFG[BACKUP_DIR]}" 2>/dev/null || true; } | sort -rh | sed 's/^/    /'
    local l; l=$(leftovers)
    [[ -n "$l" ]] && { printf '\n  %sSafety copies from restores and updates%s\n' "$B" "$NC"; while read -r p; do du -sh "$p" 2>/dev/null; done <<<"$l" | sed 's/^/    /'; }
    if docker_up; then
        printf '\n  %sDocker totals (all projects)%s\n' "$B" "$NC"; docker system df 2>/dev/null | sed 's/^/    /'
    fi
    printf '\n'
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
    printf '   1) Superseded images                            (only ones this installer brought in)\n'
    printf '   2) Safety copies from restores and updates\n'
    printf '   3) Docker build cache older than 7 days         (all projects)\n'
    printf '   4) Docker images no container uses              (all projects; re-pulled when needed)\n'
    printf '   0) Back\n'
    if ! is_tty; then log_info "Run this in a terminal to choose a cleanup."; return 0; fi
    ask c "Choice" "0"
    case "$c" in
        1) if confirm "Remove superseded images?" y; then prune_old_images; fi ;;
        2) clear_leftovers ;;
        3) if confirm "Remove Docker build cache older than 7 days (all projects)?" n; then run_logged docker builder prune -f --filter until=168h; fi ;;
        4) if confirm "Remove every Docker image no container uses (all projects)?" n; then run_logged docker image prune -a -f; fi ;;
    esac
    disk_notice
    return 0
}

# -----------------------------------------------------------------------------
# DATABASES (PostgreSQL): dump, load, and moving to a new major version
# Copies are always made as dumps, so they load on another architecture and in a newer PostgreSQL.
# -----------------------------------------------------------------------------
db_version_on_disk() { cat "$(db_dir "$1")/PG_VERSION" 2>/dev/null || true; }

db_wait() {   # db_wait APP  -- over TCP: during first-time setup the server only answers on its socket
    local i c; c=$(db_container "$1")
    for (( i = 0; i < 90; i++ )); do
        docker exec "$c" pg_isready -q -h 127.0.0.1 -U "$1" >/dev/null 2>&1 && return 0
        [[ "$(container_state "$c")" =~ ^(exited|dead|absent)$ ]] && break
        sleep 2
    done
    log_error "The database of ${APP_TITLE[$1]} is not ready. Last log lines:"
    docker logs --tail 15 "$c" 2>&1 | sed 's/^/    /' >&2 || true
    return 1
}

db_dump() {   # db_dump APP OUT
    local c; c=$(db_container "$1")
    [[ "$(container_state "$c")" == running ]] || docker start "$c" >/dev/null 2>&1 || { log_error "The database container '$c' does not exist; start the apps first."; return 1; }
    db_wait "$1" || return 1
    ( umask 077; docker exec "$c" pg_dump -h /var/run/postgresql -U "$1" -Fc "$1" >"$2" ) && [[ "$(head -c 5 "$2")" == PGDMP ]] \
        || { log_error "Dumping the database of ${APP_TITLE[$1]} failed."; return 1; }
}

# db_load_pending  -- a dump waiting as <data>/<app>/db.dump replaces that app's database. Restores, roll backs and
# upgrades put it there; it is only removed once it is loaded, so an interrupted run simply continues.
db_load_pending() {
    local a d dump
    for a in $(enabled_apps); do
        app_db "$a" || continue
        d=$(db_dir "$a"); dump="$(app_data "$a")/db.dump"
        [[ -f "$dump" ]] || continue
        log_step "Load the ${APP_TITLE[$a]} database"
        safe_path "$d" || die "Unsafe path $d"
        compose_run rm -sfv "$a" "$a-db" >/dev/null 2>&1 || true
        rm -rf -- "$d"; install -d -m 0700 -o "$PUID" -g "$PGID" "$d"
        compose_run up -d --no-deps "$a-db" >/dev/null 2>&1 || die "Could not start the database of ${APP_TITLE[$a]}."
        db_wait "$a" || die "The database was not loaded; the dump is still in $dump."
        docker exec -i "$(db_container "$a")" pg_restore -h /var/run/postgresql -U "$a" -d "$a" --no-owner --exit-on-error --single-transaction <"$dump" \
            || die "Loading the database failed; the dump is still in $dump."
        rm -f -- "$dump"
        log_ok "${APP_TITLE[$a]} database loaded"
    done
    return 0
}

# db_check  -- things about the databases that need your decision before anything starts
db_check() {
    local a v want last; want=$(pg_major "${CFG[POSTGRES_IMAGE]}")
    for a in $(enabled_apps); do
        app_db "$a" && [[ ! -f "$(app_data "$a")/db.dump" ]] || continue
        v=$(db_version_on_disk "$a")
        [[ -z "$v" || "$v" == "$want" ]] || die "The ${APP_TITLE[$a]} database was made by PostgreSQL $v and ${CFG[POSTGRES_IMAGE]} cannot open it. Convert it with --db-upgrade ${CFG[POSTGRES_IMAGE]}, or go back with --set POSTGRES_IMAGE postgres:$v"
    done
    last=$(state_get mealie_db)
    if app_on mealie && [[ -n "$last" && "$last" != "${CFG[MEALIE_DB]}" && -d "$(app_data mealie)/files" ]]; then
        log_warn "Mealie changes from $last to ${CFG[MEALIE_DB]} and starts there with an EMPTY database. To take your recipes along:"
        log_info "  1. in Mealie, before this change: Settings > Admin Settings > Backups > Create"
        log_info "  2. after it: the same page, and restore that backup (it stays in the list)"
        confirm "Is the backup made, and shall Mealie switch now?" n || die "Nothing changed. Go back with: --set MEALIE_DB $last"
    fi
    return 0
}

# db_upgrade IMAGE  -- convert the databases to another PostgreSQL version; the old files stay until you clean up
db_upgrade() {
    local img=$1 old a ts c; local -a list=()
    require_installed
    docker_up || die "Docker is not running."
    validate_key POSTGRES_IMAGE "$img" || die "Invalid image '$img' (${CONF_HELP[POSTGRES_IMAGE]})"
    old=${CFG[POSTGRES_IMAGE]}
    for a in $(enabled_apps); do app_db "$a" && list+=("$a"); done
    (( ${#list[@]} )) || die "No PostgreSQL database is in use."
    a=$(db_version_on_disk "${list[0]}")          # the setting may already name the new version
    if [[ -n "$a" && "$a" != "$(pg_major "$old")" ]]; then old="postgres:$a"; CFG[POSTGRES_IMAGE]=$old; fi
    (( $(pg_major "$img") >= $(pg_major "$old") )) || die "$img is older than $old; a dump does not load into an older version."
    if [[ "$(pg_major "$img")" == "$(pg_major "$old")" ]]; then
        log_info "Same major version: nothing to convert, only the image changes."
        CFG[POSTGRES_IMAGE]=$img; save_config; stack_apply; return 0
    fi
    log_step "Database upgrade: $old -> $img"
    log_info "The apps are offline until it is done, usually a minute or two."
    confirm "Continue?" y || return 0
    (( DRY_RUN )) && { log_info "[dry-run] would dump, convert and restart"; return 0; }
    disk_guard; run_logged docker pull "$img" || die "Could not pull $img. Nothing was changed."
    record_images
    trap cleanup_tmp EXIT
    WORK_TMP=$(mktemp -d "${CFG[DATA_DIR]}/.mt-dump.XXXXXX")
    stop_for_backup
    if ! ( docker image inspect "$old" >/dev/null 2>&1 || run_logged docker pull "$old"; write_compose >/dev/null
           for a in "${list[@]}"; do compose_run up -d --no-deps "$a-db" >/dev/null 2>&1; done ); then die "Could not start the databases with $old. Nothing was changed."; fi
    for a in "${list[@]}"; do db_dump "$a" "$WORK_TMP/$a.dump" || die "Nothing was changed."; done
    STOPPED_FOR_BACKUP=""
    compose_run down -v >/dev/null 2>&1
    ts=$(date +%Y%m%d-%H%M%S)
    for a in "${list[@]}"; do mv "$(db_dir "$a")" "$(app_data "$a")/db.pre-upgrade-$ts"; mv "$WORK_TMP/$a.dump" "$(app_data "$a")/db.dump"; done
    CFG[POSTGRES_IMAGE]=$img
    # shellcheck disable=SC2046
    if ( ensure_dirs; write_compose; db_load_pending; run_compose_logged up -d --remove-orphans; wait_ready $(enabled_apps) ); then
        save_config; record_images; prune_old_images
        log_ok "Databases now run on $img. The old files are kept as db.pre-upgrade-$ts; menu K removes them."
        return 0
    fi
    log_error "The upgrade did not work. Going back to $old."
    record_images
    CFG[POSTGRES_IMAGE]=$old
    compose_run down -v >/dev/null 2>&1 || true
    for a in "${list[@]}"; do
        c=$(db_dir "$a"); safe_path "$c" || die "Unsafe path $c"
        rm -rf -- "$c"; rm -f -- "$(app_data "$a")/db.dump"; mv "$(app_data "$a")/db.pre-upgrade-$ts" "$c"
    done
    write_compose; run_compose_logged up -d --remove-orphans
    # shellcheck disable=SC2046
    wait_ready $(enabled_apps) || die "The old databases are back in place, but not every app answers; see above."
    prune_old_images
    die "Everything runs on $old again, with the same data as before."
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
    for a in $(app_on mealie && echo mealie mealie/files) $(app_on tandoor && echo tandoor tandoor/media tandoor/static) $(gate_on && echo proxy proxy/data proxy/config) $(app_on importer && echo importer); do
        run install -d -m 0700 -o "$PUID" -g "$PGID" "${CFG[DATA_DIR]}/$a"
    done
    for a in $(enabled_apps); do app_db "$a" && run install -d -m 0700 -o "$PUID" -g "$PGID" "$(db_dir "$a")"; done
    # After a restore or a UID change the content must belong to the service account
    for a in $ALL_APPS importer proxy; do
        d="${CFG[DATA_DIR]}/$a"
        if [[ -d "$d" ]] && [[ -n "$(find "$d" ! -uid "$PUID" -print -quit 2>/dev/null)" ]]; then
            run chown -R "$PUID:$PGID" "$d"; log_info "Re-owned $d to $PUID:$PGID"
        fi
    done
    run install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    (( DRY_RUN )) || log_ok "Data ${CFG[DATA_DIR]} (account ${CFG[SERVICE_USER]})  backups ${CFG[BACKUP_DIR]}"
}

install_self() {
    [[ "$SCRIPT_PATH" == "$MT_INSTALL_BIN" ]] && return 0
    run install -m 0755 "$SCRIPT_PATH" "$MT_INSTALL_BIN"
    (( DRY_RUN )) || log_ok "Manage it later with: sudo $(basename "$MT_INSTALL_BIN")"
}

stack_up() {
    log_step "Start"
    check_ports
    (( DRY_RUN )) || db_load_pending
    log_info "The first start prepares the databases and can take a few minutes."
    run_compose_logged up -d --remove-orphans
    # shellcheck disable=SC2046
    wait_ready $(enabled_services) || return 1
    admin_setup
    show_urls
}

stack_apply() {   # stack_apply [force]   (force: pull the images again)
    preflight
    install_docker
    check_ports
    db_check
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
    app_on mealie && state_set mealie_db "${CFG[MEALIE_DB]}"
    state_set last_apply "$(date '+%F %T')"
    disk_notice
}

stack_stop() {
    log_step "Stop"
    ensure_config
    [[ -f "$(compose_file)" ]] || { log_info "Not installed."; return 0; }
    run_compose_logged down -v          # -v: only the empty volumes the images declare; your data is in folders
    (( DRY_RUN )) || docker network rm "${PROJECT_NAME}_data" >/dev/null 2>&1 || true       # left over when the last database app was turned off
    log_ok "Stopped (data kept in ${CFG[DATA_DIR]})"
}

# Through compose, so changed settings and secrets are picked up (docker restart would keep the old ones)
stack_restart() {
    log_step "Restart"
    ensure_config
    write_compose
    run_compose_logged up -d --force-recreate --remove-orphans
    # shellcheck disable=SC2046
    wait_ready $(enabled_services)
    admin_setup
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
    local a u r
    for a in $(enabled_services); do
        u=$(app_url "$a")
        log_info "$(printf '%-9s' "${APP_TITLE[$a]}") ${B}$u${NC}"
        [[ "$u" == "$(lan_url "$a")" ]] || log_info "$(printf '%-9s' '') $(lan_url "$a")"
        address_hint "$a"
    done
    if [[ "${CFG[TLS_MODE]}" == internal ]]; then
        log_info "Browsers warn until you trust this certificate authority: ${CFG[DATA_DIR]}/proxy/data/caddy/pki/authorities/local/root.crt"
    fi
    if app_on tandoor && docker_up; then
        while read -r r; do
            [[ -n "$r" ]] && log_warn "Tandoor refused to open at the name '$r' (the page only says Bad Request). Is it yours? Menu A > 6."
        done < <(tandoor_rejected)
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
    row "Mail" "${CFG[SMTP_HOST]:-off}"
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
            if app_db "$a"; then row "Database" "$(db_container "$a"): $(container_state "$(db_container "$a")"), PostgreSQL $(db_version_on_disk "$a" | grep . || echo '?')"
            else row "Database" "SQLite"; fi
            app_answers "$a" && app_unclaimed "$a" && log_warn "${APP_TITLE[$a]} has no admin account of yours yet: run --apply, or claim it in the browser."
        else row "Container" "docker not running"; fi
        [[ -s "$(app_env_file "$a")" ]] && row "Extra options" "$(app_env_file "$a")"
    done
    printf '\n    %sImporter%s\n' "$B" "$NC"
    if app_on importer; then
        docker_up && row "Container" "${CFG[IMPORTER_CONTAINER]}: $(container_state "${CFG[IMPORTER_CONTAINER]}")$(app_answers importer && echo ', answering' || echo ', not answering')"
    else row "State" "turned off"; fi
    printf '\n    %sAddresses%s\n' "$B" "$NC"
    show_urls
    printf '\n'
}

show_logs() {   # show_logs WHAT [N] [follow]
    ensure_config
    local w=$1 n=${2:-100} c
    case "$w" in mealie|tandoor) c=$(app_cfg "$w" CONTAINER) ;; importer) c=${CFG[IMPORTER_CONTAINER]} ;; mealie-db|tandoor-db) c=$(db_container "${w%-db}") ;; proxy) c=${CFG[PROXY_CONTAINER]} ;;
        *) die "Logs of what? mealie, tandoor, importer, mealie-db, tandoor-db or proxy." ;; esac
    if [[ "${3:-}" == follow ]]; then docker logs -f --tail "$n" "$c"; else docker logs --tail "$n" "$c" 2>&1; fi
}

# -----------------------------------------------------------------------------
# UPDATES  (safety copy first, automatic roll back when the new version does not come up)
# -----------------------------------------------------------------------------
latest_release() {   # newest release version of APP, from the redirect of /releases/latest
    local u; u=$(curl -fsSL -m 20 -o /dev/null -w '%{url_effective}' "$GITHUB_BASE/$(app_repo "$1")/releases/latest" 2>/dev/null) || return 1
    u=${u##*/tag/}; u=${u#v}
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

app_snapshot() {   # app_snapshot APP OUT  -- the app must be stopped, its database may run
    local t rc=0; t=$(mktemp -d "${CFG[BACKUP_DIR]}/.snap.XXXXXX")
    mkdir "$t/$1"
    if app_db "$1"; then db_dump "$1" "$t/$1/db.dump" || rc=1; fi
    (( rc )) || ( umask 077; tar -czf "$2" -C "${CFG[DATA_DIR]}" "$1/$(app_files "$1")" -C "$t" "$1" ) || rc=1
    rm -rf -- "$t"
    return "$rc"
}
app_rollback_data() {   # put a snapshot back; the database dump is loaded by db_load_pending
    local d; d="$(app_data "$1")/$(app_files "$1")"
    safe_path "$d" || die "Unsafe path $d"
    find "$d" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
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
    if [[ -n "$oldid" ]] && ! docker tag "$oldid" "mealie-tandoor/rollback-$a:previous" 2>/dev/null; then
        log_warn "The image the container runs is no longer stored on this host, so only its data can be rolled back."
        confirm "Update anyway?" y || return 0
        oldimg=""
    fi
    CFG[$(app_key "$a" VERSION)]=$want
    ( get_image "$a" force ) || { docker image rm "mealie-tandoor/rollback-$a:previous" >/dev/null 2>&1 || true; die "Nothing was changed: ${APP_TITLE[$a]} $cur keeps running."; }
    newid=$(image_id "$(image_ref "$a")")
    if [[ "$cur" == "$want" && "$newid" == "$oldid" ]]; then
        docker image rm "mealie-tandoor/rollback-$a:previous" >/dev/null 2>&1 || true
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
        admin_setup
        save_config
        docker image rm "mealie-tandoor/rollback-$a:previous" >/dev/null 2>&1 || true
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
    db_load_pending
    run_compose_logged up -d --remove-orphans
    docker image rm "mealie-tandoor/rollback-$a:previous" >/dev/null 2>&1 || true
    if wait_ready "$a"; then prune_old_images; die "Rolled back: ${APP_TITLE[$a]} runs its previous version with its previous data."; fi
    die "The roll back did not come up either. Your data is in $snap."
}

update_all() { local a rc=0; for a in $(enabled_apps); do ( update_app "$a" ) || rc=1; load_config; done; return "$rc"; }

# -----------------------------------------------------------------------------
# DOCKER-DASHBOARD (optional): custom-app entries, so each app gets a name, a card and the certificate
# -----------------------------------------------------------------------------
dd_conf_value() { [[ -f "$DD_CONF_FILE" ]] && sed -n "s/^$1=//p" "$DD_CONF_FILE" | head -n1 | tr -d "'\""; return 0; }
dd_stacks_dir() { local d; d=$(dd_conf_value STACKS_DIR); printf '%s' "${d:-/opt/stacks}"; }
dd_app_conf()   { printf '%s/custom/%s/app.conf' "$(dd_stacks_dir)" "${1/#importer/recipe-importer}"; }
dd_present()    { command -v docker-dashboard >/dev/null 2>&1 || [[ -f "$DD_CONF_FILE" ]]; }

dashboard_state() {
    local a n=""
    for a in $ALL_SERVICES; do [[ -f "$(dd_app_conf "$a")" ]] && n+="${n:+, }$a"; done
    if [[ -n "$n" ]]; then printf 'registered: %s' "$n"
    elif dd_present; then printf 'docker-dashboard found, not registered (DASHBOARD_LINK=%s)' "${CFG[DASHBOARD_LINK]}"
    else printf 'docker-dashboard not on this host'; fi
}

render_dd_conf() {
    # docker-dashboard brings its own HTTPS, so it talks to the app directly
    local a=$1 desc
    if [[ "$a" == mealie ]]; then desc="Recipes, meal plans and shopping lists"; else desc="Recipes, meal plans and shopping lists (Tandoor)"; fi
    [[ "$a" == importer ]] && desc="Import recipes from Instagram into Mealie and Tandoor"
    cat <<EOT
# Written by $SCRIPT_NAME v$SCRIPT_VERSION, which starts and updates the app itself (MANAGED='no').
# Remove the next line to keep your own edits: the installer then leaves this file alone.
# mealie-tandoor-managed
TITLE='$([[ "$a" == importer ]] && printf 'Recipe importer' || printf '%s' "${APP_TITLE[$a]}")'
ENABLED='yes'
KIND='app'
MANAGED='no'
PROJECT='$PROJECT_NAME'
CONTAINER=''
SUBDOMAIN='$(app_cfg "$a" SUBDOMAIN)'
SERVICE='$a'
PORT='${APP_PORT[$a]}'
TLS='no'
FLAGS='ws'
UPSTREAM_URL=''
HOST_HEADER='proxy'
FALLBACK_URL='$(own_scheme)://$(host_addr):$(app_cfg "$a" PORT)/'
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
    for a in $ALL_SERVICES; do
        f=$(dd_app_conf "$a")
        if [[ -f "$f" ]] && ! grep -qx '# mealie-tandoor-managed' "$f"; then log_ok "$f was edited by hand; left alone"; continue; fi
        if ! app_on "$a"; then [[ -f "$f" ]] && { run rm -f -- "$f"; run rmdir --ignore-fail-on-non-empty "$(dirname "$f")"; changed=1; }; continue; fi
        if [[ -f "$f" ]] && diff -q <(render_dd_conf "$a") "$f" >/dev/null 2>&1; then continue; fi
        render_dd_conf "$a" | write_file "$f" 644 root:root; changed=1
    done
    if (( changed )); then log_ok "Entries written. Activate them with: ${B}sudo docker-dashboard --apply${NC}"; else log_ok "Entries up to date"; fi
}

# -----------------------------------------------------------------------------
# SCHEDULE (cron): daily backup, nightly certificate pickup, hourly disk check for the warning in Tandoor and the importer
# -----------------------------------------------------------------------------
cron_apply() {
    local t=${CFG[BACKUP_SCHEDULE]} body=""
    if [[ "$t" != off ]]; then
        [[ "${CFG[BACKUP_FORMAT]}" == portable && -z "${CFG[BACKUP_PASSPHRASE_FILE]}" ]] \
            && log_warn "Daily portable backups need BACKUP_PASSPHRASE_FILE; without it they will fail."
        body+="$((10#${t##*:})) $((10#${t%%:*})) * * * root $MT_INSTALL_BIN --backup >/dev/null 2>&1"$'\n'
    fi
    [[ "${CFG[TLS_MODE]}" == files ]] && body+="41 4 * * * root $MT_INSTALL_BIN --cert-refresh >/dev/null 2>&1"$'\n'
    { app_on tandoor || app_on importer; } && body+="23 * * * * root $MT_INSTALL_BIN --disk-notice >/dev/null 2>&1"$'\n'
    if [[ -z "$body" ]]; then
        if [[ -f "$CRON_FILE" ]]; then run rm -f -- "$CRON_FILE"; log_ok "Scheduled jobs removed"; fi
        return 0
    fi
    printf '# Written by %s; results are in %s\nSHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n%s' \
        "$SCRIPT_NAME" "$MT_LOG_DIR" "$body" | write_file "$CRON_FILE" 644 root:root
    command -v cron >/dev/null 2>&1 || command -v crond >/dev/null 2>&1 || log_warn "No cron daemon found (apt install cron): scheduled jobs will not run."
    (( DRY_RUN )) || log_ok "Schedule: $CRON_FILE (backup: $t$([[ "${CFG[TLS_MODE]}" == files ]] && echo ', certificate pickup: 04:41'))"
}

# -----------------------------------------------------------------------------
# BACKUP / RESTORE
# -----------------------------------------------------------------------------
readonly PORTABLE_MAGIC="MT-BACKUP v1 portable"
readonly PORTABLE_ITER=600000
readonly PASSPHRASE_MIN=12

get_passphrase() {
    local __var=$1 mode=$2 __p="" __src="" __b=""
    if [[ -n "$PASSPHRASE_FILE_OPT" ]]; then __src=$PASSPHRASE_FILE_OPT
    elif [[ -n "${MT_BACKUP_PASSPHRASE:-}" ]]; then __p=$MT_BACKUP_PASSPHRASE
    elif [[ -n "${CFG[BACKUP_PASSPHRASE_FILE]:-}" && -f "${CFG[BACKUP_PASSPHRASE_FILE]}" ]]; then __src=${CFG[BACKUP_PASSPHRASE_FILE]}
    fi
    if [[ -n "$__src" ]]; then
        [[ -r "$__src" ]] || die "Cannot read passphrase file $__src"
        [[ "$(stat -c %a "$__src")" =~ ^[4-7]00$ ]] || log_warn "$__src is readable by others; chmod 600 it."
        IFS= read -r __p <"$__src" || true
    elif [[ -z "$__p" ]]; then
        is_tty || die "A portable backup needs a passphrase: --passphrase-file FILE, MT_BACKUP_PASSPHRASE, or BACKUP_PASSPHRASE_FILE."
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
    find "${CFG[BACKUP_DIR]}" -maxdepth 1 -type f \( -name 'mealie-tandoor-*.tar.gz' -o -name 'mealie-tandoor-*.mtbak' \) \
        -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2-
}
prune_backups() {
    local old
    while IFS= read -r old; do rm -f -- "$old"; log_info "Pruned $old"; done < <(list_backups | tail -n +$(( CFG[BACKUP_KEEP] + 1 )))
}

# need_space DEST SRC  -- room for an uncompressed copy of SRC?
need_space() {
    local need have
    need=$(du -sk --exclude='static' --exclude='db.pre-upgrade-*' "$2" 2>/dev/null | cut -f1)
    have=$(df -P -k "$(existing_dir "$1")" | awk 'NR==2{print $4}')
    (( have > ${need:-0} + 51200 )) && return 0
    log_error "Not enough free space in $1: needs about $(( ${need:-0} / 1024 + 50 )) MB, has $(( have / 1024 )) MB."
    return 1
}

# The apps pause while their files and databases are copied, so both belong to the same moment. PostgreSQL keeps running.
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
    out="${CFG[BACKUP_DIR]}/mealie-tandoor-$(date +%Y%m%d-%H%M%S)"
    if (( DRY_RUN )); then log_info "[dry-run] would pause the apps, write $out.*, and start them again"; return 0; fi
    load_secrets
    [[ "$fmt" == portable ]] && get_passphrase pp new          # ask before anything stops
    install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    need_space "${CFG[BACKUP_DIR]}" "${CFG[DATA_DIR]}" || die "No backup made."

    for x in $ALL_APPS; do
        if ! app_on "$x" && [[ -d "$(app_data "$x")" ]]; then log_warn "${APP_TITLE[$x]} is turned off, so its data is NOT in this backup. It stays in $(app_data "$x")."; fi
    done
    trap cleanup_tmp EXIT
    WORK_TMP=$(mktemp -d "${CFG[BACKUP_DIR]}/.stage.XXXXXX")
    mkdir -p "$WORK_TMP/b/data"
    stop_for_backup
    # the certificate copy is not needed: it is taken again from TLS_CERT_FILE
    ( cd "${CFG[DATA_DIR]}" && for x in $(app_on mealie && echo mealie/files) $(app_on tandoor && echo tandoor/media) importer proxy; do if [[ -d "$x" ]]; then printf '%s\n' "$x"; fi; done ) \
        | tar -C "${CFG[DATA_DIR]}" --exclude='proxy/tls' -cf - -T - | tar -C "$WORK_TMP/b/data" -xf -
    for x in $(enabled_apps); do
        if app_db "$x"; then mkdir -p "$WORK_TMP/b/data/$x"; db_dump "$x" "$WORK_TMP/b/data/$x/db.dump" || die "No backup made."; fi
    done
    resume_after_backup
    mkdir "$WORK_TMP/b/env"
    for x in $ALL_APPS; do if [[ -s "$(app_env_file "$x")" ]]; then cp "$(app_env_file "$x")" "$WORK_TMP/b/env/$x.env"; fi; done
    cp "$CONF_FILE" "$WORK_TMP/b/host.conf"
    if [[ "$fmt" == portable ]]; then
        ( umask 077; for x in "${!SECRETS[@]}"; do printf '%s=%s\n' "$x" "$(printf '%s' "${SECRETS[$x]}" | base64 -w0)"; done >"$WORK_TMP/b/secrets.env" )
    else
        if [[ -f "$SECRETS_FILE" ]]; then cp -p "$SECRETS_FILE" "$WORK_TMP/b/secrets.enc"; fi
        if [[ -f "$KEY_FILE" ]]; then cp -p "$KEY_FILE" "$WORK_TMP/b/secrets.key"; fi
    fi
    printf 'format=1\nkind=%s\ncreated=%s\nhost=%s\ninstaller=%s\nmealie=%s\ntandoor=%s\n' "$fmt" "$(date '+%F %T %z')" \
        "$(hostname -s)" "$SCRIPT_VERSION" "${CFG[MEALIE_VERSION]}" "${CFG[TANDOOR_VERSION]}" >"$WORK_TMP/b/manifest"
    ( cd "$WORK_TMP/b" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum >SHA256SUMS )
    if [[ "$fmt" == portable ]]; then
        out+=.mtbak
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
    # the importer's Clean up page changes nothing without a recent backup
    if app_on importer && [[ -d "$(importer_dir)" ]]; then date +%s | write_file "$(importer_dir)/backup.txt" 644 root:root; fi
}

do_restore() {
    local file=$1 pp kind line k keep fresh=0 st saved
    [[ -f "$file" ]] || die "No such file: $file"
    log_step "Restore from $file"
    ensure_config
    command -v openssl >/dev/null 2>&1 || die "openssl is needed (apt-get install openssl)."
    trap cleanup_tmp EXIT
    WORK_TMP=$(mktemp -d "$(existing_dir "$(dirname "${CFG[DATA_DIR]}")")/.mt-restore.XXXXXX"); chmod 700 "$WORK_TMP"; st=$WORK_TMP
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
    log_ok "Checked: made on $(sed -n 's/^host=//p' "$st/manifest") at $(sed -n 's/^created=//p' "$st/manifest") (Mealie $(sed -n 's/^mealie=//p' "$st/manifest"), Tandoor $(sed -n 's/^tandoor=//p' "$st/manifest"))"

    # Open the backup's secrets before touching anything. The mail password belongs to this host's settings.
    local mailpw=""
    if [[ -f "$CONF_FILE" && -f "$SECRETS_FILE" ]]; then load_secrets; mailpw=${SECRETS[SMTP_PASSWORD]:-}; fi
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
        if [[ ! "${CFG[BIND_ADDRESS]}" =~ ^(0\.0\.0\.0|::|127\.0\.0\.1|::1)$ ]] && ! ip -o addr show 2>/dev/null | has -wF -- "${CFG[BIND_ADDRESS]}"; then
            log_warn "BIND_ADDRESS ${CFG[BIND_ADDRESS]} is not on this host; using 0.0.0.0."; CFG[BIND_ADDRESS]=0.0.0.0
        fi
        if [[ "${CFG[TLS_MODE]}" == files && ! -r "${CFG[TLS_CERT_FILE]}" ]]; then
            log_warn "The certificate ${CFG[TLS_CERT_FILE]} is not on this host; HTTPS uses Caddy's own CA until you set it."; CFG[TLS_MODE]=internal
        fi
    else   # the databases belong to the versions they were made with
        local -A mine=(); for k in "${CONF_KEYS[@]}"; do mine[$k]=${CFG[$k]}; done
        load_config
        mine[MEALIE_VERSION]=${CFG[MEALIE_VERSION]}; mine[TANDOOR_VERSION]=${CFG[TANDOOR_VERSION]}; mine[MEALIE_DB]=${CFG[MEALIE_DB]}
        for k in "${CONF_KEYS[@]}"; do CFG[$k]=${mine[$k]}; done
    fi
    CONF_FILE=$saved; CONFIG_LOADED=1
    (( fresh )) || [[ -z "$mailpw" ]] || SECRETS[SMTP_PASSWORD]=$mailpw
    if [[ -n "${CFG[SMTP_USER]}" && -z "${SECRETS[SMTP_PASSWORD]:-}" ]]; then
        log_warn "No mail password for '${CFG[SMTP_USER]}' here: mail login is switched off until you set it again (menu 2 > 5)."; CFG[SMTP_USER]=""
    fi

    preflight; install_docker
    if [[ -f "$(compose_file)" ]]; then stack_stop || true; fi
    keep="${CFG[DATA_DIR]}.pre-restore-$(date +%Y%m%d-%H%M%S)"
    if [[ -d "${CFG[DATA_DIR]}" ]]; then mv "${CFG[DATA_DIR]}" "$keep"; log_info "Previous data moved to $keep"; fi
    install -d -m 0755 "$(dirname "${CFG[DATA_DIR]}")"
    install -d -m 0750 "${CFG[DATA_DIR]}"
    tar -C "$st/data" -cf - . | tar -C "${CFG[DATA_DIR]}" -xf - --no-same-owner
    install -d -m 0700 "$MT_CONF_DIR"
    for k in $ALL_APPS; do    # extra app options: this host's own win
        if [[ -f "$st/env/$k.env" && ! -s "$(app_env_file "$k")" ]]; then install -m 0600 -o root -g root "$st/env/$k.env" "$(app_env_file "$k")"; fi
    done
    rm -f -- "$MT_STATE_DIR/mealie_db" "$MT_STATE_DIR/disk_notice"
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
    log_info "Data (${CFG[DATA_DIR]}), settings and the vault are kept unless you also purge them. To drop only one app: --set MEALIE_ENABLED no, then --apply."
    confirm_typed UNINSTALL || { log_info "Cancelled."; return 0; }
    local a f r
    if docker_up; then
        if [[ -f "$(compose_file)" ]]; then stack_stop || true; fi
        while read -r r; do run docker image rm "$r" >/dev/null 2>&1 || log_info "Image kept (in use elsewhere, or already gone): $r"; done < <(current_refs)
    fi
    for a in $ALL_SERVICES; do
        f=$(dd_app_conf "$a")
        if [[ -f "$f" ]] && grep -qx '# mealie-tandoor-managed' "$f"; then run rm -f -- "$f"; run rmdir --ignore-fail-on-non-empty "$(dirname "$f")"; fi
    done

    run rm -f -- "$(importer_dir)/importer.py" "$(importer_dir)/notice.txt" "$(importer_dir)/backup.txt"
    [[ ! -d "$(importer_dir)" ]] || run rmdir --ignore-fail-on-non-empty "$(importer_dir)"
    run rm -f -- "$(compose_file)" "$(caddy_file)" "$(nginx_template)" "$CRON_FILE" "$MT_INSTALL_BIN" "$(images_file)"
    log_ok "Mealie and Tandoor removed"
    if confirm "Also delete all data, settings and the vault?" n || [[ "$PURGE_OPT" == 1 ]]; then
        log_warn "This is permanent. Backups in ${CFG[BACKUP_DIR]} are kept."
        CONFIRM_KEYWORD=$([[ "$PURGE_OPT" == 1 ]] && echo PURGE-DATA || true)
        if confirm_typed PURGE-DATA; then
            safe_path "${CFG[DATA_DIR]}" && run rm -rf -- "${CFG[DATA_DIR]}"
            while read -r r; do safe_path "$r" && run rm -rf -- "$r"; done < <(leftovers | grep -F '.pre-restore-' || true)
            run rm -f -- "$CONF_FILE" "$SECRETS_FILE" "$KEY_FILE" "$MT_CONF_DIR/initial-admin-password" "$(app_env_file mealie)" "$(app_env_file tandoor)"
            run rmdir --ignore-fail-on-non-empty "${CFG[INSTALL_DIR]}" "$MT_CONF_DIR" 2>/dev/null || true
            run rm -rf -- "$MT_STATE_DIR"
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
        validate_key "$k" "$v" && { CFG[$k]=$v; return 0; }
        log_warn "Invalid value for $k (${CONF_HELP[$k]})"
        if (( ASSUME_YES )) || ! is_tty; then die "Invalid value '$v' for $k"; fi
    done
}

ask_yesno() { if confirm "$2" "$([[ "${CFG[$1]}" == yes ]] && echo y || echo n)"; then CFG[$1]=yes; else CFG[$1]=no; fi; }

wizard_apps() {
    printf '\n  %sApps%s (run both to compare them; each imports the other'"'"'s recipes)\n' "$B" "$NC"
    ask_yesno MEALIE_ENABLED  "Install Mealie?"
    ask_yesno TANDOOR_ENABLED "Install Tandoor?"
    [[ -n "$(enabled_apps)" ]] || { log_warn "Pick at least one."; is_tty && wizard_apps; }
    ask_yesno IMPORTER_ENABLED "Add the recipe importer page (Instagram links and pasted captions, no AI)?"
    app_on mealie && ask_valid MEALIE_DB "Mealie database (sqlite|postgres)"
    return 0
}

wizard_network() {
    printf '\n  %sAddresses%s\n' "$B" "$NC"
    local a k p used=" "
    ask_valid BIND_ADDRESS "Publish on (0.0.0.0 = whole network, 127.0.0.1 = only this host's own proxy)"
    for a in $(enabled_services); do
        k=$(app_key "$a" PORT); p=${CFG[$k]}
        if ! port_free "$p" || [[ "$used" == *" $p "* ]]; then
            log_info "Port $p is taken by $(port_owner "$p" | grep . || echo 'another program'); suggesting the next free one."
            p=$((p + 1)); while ! port_free "$p" || [[ "$used" == *" $p "* ]]; do p=$((p + 1)); done; CFG[$k]=$p
        fi
        ask_valid "$k" "${APP_TITLE[$a]} port"
        used+="${CFG[$k]} "
    done
}

wizard_tls() {
    printf '\n  %sHTTPS%s (installing as an app on a phone and offline use need it)\n' "$B" "$NC"
    printf '   off       plain HTTP, or HTTPS comes from a reverse proxy you already run\n'
    printf '   files     your own certificate, e.g. a wildcard (picked up again every night after renewal)\n'
    printf '   internal  a certificate made here; browsers warn until you trust it\n'
    ask_valid TLS_MODE "HTTPS mode"
    if [[ "${CFG[TLS_MODE]}" == files ]]; then
        ask_valid TLS_CERT_FILE "Certificate with chain (PEM)"
        ask_valid TLS_KEY_FILE  "Private key (PEM)"
    fi
    printf '\n  %sNames%s: the exact address you type in the browser, e.g. https://mealie.example.com ("-" = use this host'"'"'s IP)\n' "$B" "$NC"
    local a k dom; dom=$(dd_conf_value DOMAIN)
    for a in $(enabled_services); do
        k=$(app_key "$a" URL)
        if [[ -z "${CFG[$k]}" && -n "$dom" && "${CFG[DASHBOARD_LINK]}" != no ]] && dd_present; then CFG[$k]="https://$(app_cfg "$a" SUBDOMAIN).$dom"; fi
        ask_valid "$k" "${APP_TITLE[$a]} address"
    done
    return 0
}

wizard_accounts() {
    printf '\n  %sFirst admin account%s (Mealie ships with a public default login, Tandoor lets the first visitor become admin)\n' "$B" "$NC"
    ask_yesno ADMIN_SETUP "Create your own admin account in new installs, with a generated password?"
    if [[ "${CFG[ADMIN_SETUP]}" == yes ]]; then
        ask_valid ADMIN_USER  "User name"
        ask_valid ADMIN_EMAIL "Email address"
    fi
    return 0
}
wizard_signup() {
    app_on mealie  && ask_yesno MEALIE_SIGNUP  "Let anyone who can open Mealie create an account?"
    app_on tandoor && ask_yesno TANDOOR_SIGNUP "Let anyone who can open Tandoor create an account?"
    return 0
}
wizard_mail() {
    printf '\n  %sMail%s (optional: invitations and password resets, same server for both apps; "-" = off)\n' "$B" "$NC"
    ask_valid SMTP_HOST "Mail server"
    [[ -n "${CFG[SMTP_HOST]}" ]] || return 0
    ask_valid SMTP_SECURITY "Security (starttls|ssl|none)"
    ask_valid SMTP_PORT "Port"
    while :; do
        ask_valid SMTP_FROM "Sender address"
        [[ -n "${CFG[SMTP_FROM]}" ]] && break
        log_warn "Mail needs a sender address."
        is_tty && (( ! ASSUME_YES )) || die "Set SMTP_FROM."
    done
    ask_valid SMTP_USER "Login name ('-' = none)"
    [[ -n "${CFG[SMTP_USER]}" ]] || return 0
    load_secrets
    if [[ -z "${SECRETS[SMTP_PASSWORD]:-}" ]] || confirm "Change the mail password?" n; then set_smtp_password; fi
}
wizard_versions() {
    printf '\n  %sVersions%s (an installed app is better updated with menu 4, which can roll back)\n' "$B" "$NC"
    local a
    for a in $(enabled_apps); do ask_valid "$(app_key "$a" VERSION)" "${APP_TITLE[$a]} version"; done
    app_on tandoor && ask_valid TANDOOR_WORKERS "Tandoor web processes (about 200 MB each)"
    return 0
}
edit_extra() {
    local f; f=$(app_env_file "$1")
    if [[ ! -f "$f" ]]; then
        local doc="https://docs.mealie.io/documentation/getting-started/installation/backend-config/"
        [[ "$1" == tandoor ]] && doc="https://docs.tandoor.dev/system/configuration/"
        printf '# Extra options for %s, one NAME=value per line. All of them: %s\n# Put values with a $ in single quotes. What the installer sets itself wins over this file.\n' "${APP_TITLE[$1]}" "$doc" \
            | write_file "$f" 600 root:root
    fi
    log_info "File: $f"
    if is_tty && (( ! DRY_RUN )); then open_editor "$f" || true; fi
    log_info "Apply (A, or --apply) puts it into effect."
}

open_editor() {
    local e=${EDITOR:-}; [[ -n "$e" ]] || e=$(command -v nano || command -v vi || true)
    [[ -n "$e" ]] || { log_warn "No text editor found (apt install nano)."; return 1; }
    "$e" "$1"
}

# -----------------------------------------------------------------------------
# IMPORT A RECIPE (terminal version of the importer page)
# -----------------------------------------------------------------------------
IMPORT_TOKENS="" IMPORT_NOTE=""
# importer_run ACTION TARGETS  -- text on stdin; the sign-in goes through stdin as well, never on a command line
importer_run() { { printf '@tokens\n%s\n%s\n' "$IMPORT_TOKENS" "$2"; cat; } | docker exec -i "${CFG[IMPORTER_CONTAINER]}" python3 /app/importer.py "$1"; }

# import_login TARGETS  -- once per run: Tandoor allows only a few sign-ins a minute
# Split ingredients, merge duplicates, fix units and names of recipes the apps already have: a backup here, the rest on the page
clean_recipes() {
    require_installed
    app_on importer || die "The importer is turned off (--set IMPORTER_ENABLED yes, then --apply)."
    docker_up && [[ "$(container_state "${CFG[IMPORTER_CONTAINER]}")" == running ]] || die "The importer is not running (menu 5 / --start)."
    log_step "Clean up recipes"
    log_info "First a backup, so you can go back. The apps are away for up to a minute."
    do_backup
    (( ! DRY_RUN )) || return 0
    # shellcheck disable=SC2046
    wait_ready $(enabled_apps) || log_warn "Wait until both apps answer before you start."
    log_ok "Now open $(app_url importer)/#cleanup, sign in and choose Start."
    log_info "To undo everything later: sudo mealie-tandoor --restore FILE, with the backup file named above."
}
import_login() {
    local user=${CFG[ADMIN_USER]} pw rc err="$WORK_TMP/login"
    load_secrets; pw=${SECRETS[ADMIN_PASSWORD]:-}
    while :; do
        if [[ -n "$pw" ]]; then
            rc=0; IMPORT_TOKENS=$(printf '%s\n%s\n%s\n' "$user" "$pw" "$1" | docker exec -i "${CFG[IMPORTER_CONTAINER]}" python3 /app/importer.py login 2>"$err") || rc=$?
            (( rc == 0 )) && return 0
            log_warn "$(cat "$err")"
            (( rc == 4 )) || die "Could not sign in."
        fi
        is_tty || die "The stored password of '$user' is no longer right. Set a new one with --password, or import in a terminal."
        ask user "Your user name in the app" "$user"
        read -rsp "  Password: " pw || true; echo
        [[ -n "$pw" ]] || { log_info "Cancelled."; return 1; }
    done
}

# import_one FILE TARGETS MODE  -- MODE: single (you check it), new (several links: shows each recipe before saving and
# skips apps that have it), replace (the same, but overwrites the recipe in apps that have it). -> 0 saved, 1 failed, 2 you have it already, 3 not saved by choice, 4 sign-in expired, 6 stop the list
import_one() {
    local t=$1 to=$2 mode=$3 rc=0 gaps="" save=save line name doc="$WORK_TMP/recipe.txt" err="$WORK_TMP/messages" act=read
    IMPORT_NOTE=""
    [[ "$mode" == new ]] && act=readnew
    [[ "$mode" == replace ]] && { act=readall; save=replace; }
    importer_run "$act" "$to" <"$t" >"$doc" 2>"$err" || rc=$?
    case $rc in
        0) ;;
        3) gaps=$(sed -n 's/^# !! //p' "$doc" | paste -sd' ' -) ;;
        4) return 4 ;;
        5) IMPORT_NOTE=$(cat "$doc"); return 2 ;;
        *) IMPORT_NOTE=$(cat "$err"); IMPORT_NOTE=${IMPORT_NOTE:-the importer stopped}; return 1 ;;
    esac
    if [[ "$mode" == single && -s "$err" ]]; then
        log_warn "$(cat "$err")"
        if (( IMPORT_REPLACE )); then save=replace
        elif is_tty && (( ! ASSUME_YES )); then
            line=""; while ! in_list "${line:-_}" replace copy; do read -rp "  Replace it (including any changes made to it), or save another copy? (replace|copy): " line || return 3; done
            [[ "$line" == copy ]] || save=replace
        else (( ASSUME_YES )) || { IMPORT_NOTE="Add --replace to overwrite it, or --yes to save another copy."; return 1; }; fi
    fi
    line=$(sed -n 's/^# save to: //p' "$doc"); [[ -z "$line" ]] || to=$line
    line=$(sed -n 's/^# lines not used: //p' "$doc")
    [[ -z "$line" || -n "$gaps" || "$mode" == single ]] || log_info "$line line(s) of the caption not used"
    if ! is_tty; then
        [[ -z "$gaps" ]] || { IMPORT_NOTE="The caption could not be split completely: $gaps Import it on the importer page or in a terminal, where you can correct it."; return 1; }
    elif [[ -n "$gaps" || ( "$mode" == single && $ASSUME_YES == 0 ) ]]; then
        [[ -z "$gaps" ]] || { log_warn "$gaps The caption is at the end of the file: move its lines to the right section."; pause; }
        open_editor "$doc" || { IMPORT_NOTE="no editor"; return 1; }
    fi
    while :; do
        name=$(sed -n 's/^Name: *//p' "$doc" | head -n1)
        if [[ "$mode" != single ]] && is_tty && (( ! ASSUME_YES )); then
            while :; do
                printf '\n'; sed '/^\[Not used\]$/,$d; /^#/d; /^[A-Z][a-z ]*: *$/d; s/^/    /' "$doc"
                [[ "$save" != replace ]] || log_warn "If you have this recipe, saving replaces it, including any changes made to it."
                read -rp "  s = save in ${to% }, e = edit, k = skip, q = stop here: " line || line=q
                case "${line,,}" in
                    s) break ;;
                    e) open_editor "$doc" || true ;;
                    k) IMPORT_NOTE="skipped by you"; return 3 ;;
                    q) return 6 ;;
                esac
            done
            name=$(sed -n 's/^Name: *//p' "$doc" | head -n1)
        elif is_tty && [[ "$mode" == single || -n "$gaps" ]]; then confirm "$([[ $save == replace ]] && echo Replace || echo Save) '$name' in ${to% }?" y || { IMPORT_NOTE="skipped by you"; return 3; }; fi
        (( DRY_RUN )) && { log_info "[dry-run] would save '$name'"; return 0; }
        rc=0; importer_run "$save" "$to" <"$doc" >"$WORK_TMP/saved" 2>"$err" || rc=$?
        while IFS= read -r line; do log_ok "$line"; done <"$WORK_TMP/saved"
        (( rc == 0 )) && { [[ ! -s "$err" ]] || log_warn "$(cat "$err")"; return 0; }
        (( rc == 4 )) && return 4
        IMPORT_NOTE=$(cat "$err")
        # one app has it now: only the other is left, and "new" finds that out by itself
        is_tty && [[ ! -s "$WORK_TMP/saved" ]] && (( ! ASSUME_YES )) || return 1
        log_warn "$IMPORT_NOTE"
        confirm "Correct the recipe and try again?" y || return 1
        open_editor "$doc" || return 1
    done
}

import_recipe() {   # import_recipe [LINKS|-]
    local in=${1:-} to=${IMPORT_TO:-} t rc link=""
    require_installed
    app_on importer || die "The importer is turned off (--set IMPORTER_ENABLED yes, then --apply)."
    docker_up && [[ "$(container_state "${CFG[IMPORTER_CONTAINER]}")" == running ]] || die "The importer is not running (menu 5 / --start)."
    log_step "Import recipes"
    trap cleanup_tmp EXIT
    WORK_TMP=$(mktemp -d); chmod 700 "$WORK_TMP"; t="$WORK_TMP/input"
    if [[ "$in" == - ]]; then
        cat >"$t"
        # the links came from a file: the review still needs the keyboard
        if (( ! ASSUME_YES )) && { : </dev/tty; } 2>/dev/null && [[ -t 1 ]]; then exec </dev/tty; fi
    elif [[ -n "$in" ]]; then printf '%s\n' "$in" >"$t"
    else
        is_tty || die "Give one or more links, or - to read links or a caption from stdin."
        read -rp "  Instagram links, with spaces between (Enter = paste links or a caption in the editor): " link || true
        if [[ -n "$link" ]]; then printf '%s\n' "$link" >"$t"; else : >"$t"; open_editor "$t" || return 1; fi
    fi
    [[ -n "$(tr -d '[:space:]' <"$t")" ]] || { log_info "Nothing to import."; return 0; }
    is_tty || (( ASSUME_YES || DRY_RUN )) || die "Recipes are shown for review before they are saved, and that needs a terminal. Add --yes to save without review."
    # split needs no sign-in, so a wrong list is noticed first
    local -a items=()
    { printf '\n\n\n'; cat "$t"; } | docker exec -i "${CFG[IMPORTER_CONTAINER]}" python3 /app/importer.py split >"$WORK_TMP/items" 2>"$WORK_TMP/messages" || die "$(cat "$WORK_TMP/messages")"
    mapfile -t items <"$WORK_TMP/items"

    if [[ -z "$to" ]]; then
        to=both
        if app_on mealie && app_on tandoor; then ask to "Save to (mealie|tandoor|both)" both; fi
    fi
    in_list "$to" mealie tandoor both || die "Choose mealie, tandoor or both."
    if [[ "$to" == both ]]; then to=$(enabled_apps); else app_on "$to" || die "${APP_TITLE[$to]} is turned off."; fi
    import_login "$to" || return 0
    if (( ${#items[@]} > 1 )); then import_many "$to"; return; fi

    while :; do
        rc=0; import_one "$t" "$to" single || rc=$?
        case $rc in
            0|3) (( rc == 0 )) || log_info "Not saved."; return 0 ;;
            4)   log_warn "The sign-in has expired."; import_login "$to" || return 1 ;;
            *)   log_warn "$IMPORT_NOTE"
                 is_tty && (( ! ASSUME_YES )) && [[ ! -s "$WORK_TMP/saved" && ! -s "$WORK_TMP/recipe.txt" ]] || die "Not everything was saved."
                 confirm "Paste the caption in the editor now?" y || return 1
                 printf '\n\n' >>"$t"; open_editor "$t" || return 1 ;;
        esac
    done
}

# import_many TARGETS  -- works through items[] one at a time; what fails is listed at the end, where it can be tried again
import_many() {
    local to=$1 n=${#items[@]} i rc mode ch saved=0 known=0 skipped=0 left=0 stopped=0 asked="" f="$WORK_TMP/item"
    local -a queue=() url=() why=() state=()
    for (( i = 0; i < n; i++ )); do url[i]=${items[i]#* }; queue+=("$i"); state[i]="wait"; printf '%s' "${items[i]%% *}" | base64 -d >"$f.$i"; done
    mode=skip; (( IMPORT_REPLACE )) && mode=replace
    if [[ "$mode" == skip ]] && is_tty && (( ! ASSUME_YES )); then
        while :; do ask mode "Recipes you already have: skip them, or replace them with what is read now (skip|replace)" skip; in_list "$mode" skip replace && break; done
    fi
    log_info "$n links. $( (( ASSUME_YES )) && echo "Saved without review (--yes)" || echo "Nothing is saved until you have checked it"); recipes you already have are $([[ $mode == replace ]] && echo replaced || echo skipped)."
    [[ "$mode" == replace ]] || mode=new
    while (( ${#queue[@]} )); do
        for i in "${queue[@]}"; do
            printf '\n  %s%s of %s%s  %s\n' "$B" "$((i + 1))" "$n" "$NC" "${url[i]}"
            [[ -z "$asked" ]] || while (( SECONDS - asked < ${IMPORT_DELAY:-3} )); do sleep 0.5; done
            asked=$SECONDS
            rc=0; import_one "$f.$i" "$to" "$mode" || rc=$?
            if (( rc == 4 )); then
                log_warn "The sign-in has expired."; import_login "$to" || die "Stopped. Run it again with the same links: saved ones are skipped."
                rc=0; import_one "$f.$i" "$to" "$mode" || rc=$?
            fi
            why[i]=$IMPORT_NOTE
            case $rc in
                0) state[i]=saved ;;
                2) state[i]=known; asked=""; log_info "Skipped, you already have it: $IMPORT_NOTE" ;;
                6) log_info "Stopped. To go on, run it again with $([[ $mode == replace ]] && echo "the links that are left." || echo "the same links: saved ones are skipped.")"; stopped=1; break ;;
                3) state[i]=skip; log_info "Skipped" ;;
                *) state[i]=failed; log_warn "Not saved: ${IMPORT_NOTE:-sign-in refused}" ;;
            esac
        done
        saved=0; known=0; skipped=0; left=0; queue=()
        for (( i = 0; i < n; i++ )); do case ${state[i]} in saved) saved=$((saved + 1)) ;; known) known=$((known + 1)) ;; skip) skipped=$((skipped + 1)) ;; *) left=$((left + 1)) ;; esac; done
        log_step "Result: $saved saved, $known already there, $skipped skipped, $left $( (( stopped )) && echo "not done" || echo "not saved")"
        (( left && ! stopped )) || break
        for (( i = 0; i < n; i++ )); do [[ "${state[i]}" != failed ]] || printf '    %s) %s\n       %s\n' "$((i + 1))" "${url[i]}" "${why[i]}"; done
        is_tty && (( ! ASSUME_YES )) || break
        printf '\n'
        for (( i = 0; i < n; i++ )); do
            [[ "${state[i]}" == failed ]] || continue
            read -rp "  Link $((i + 1)): r = try again, p = paste its caption, Enter = leave it: " ch || ch=""
            case "${ch,,}" in
                r) queue+=("$i") ;;
                p) printf '%s\n\n' "${url[i]}" >"$f.$i"; if open_editor "$f.$i"; then queue+=("$i"); fi ;;
            esac
        done
        asked=""
    done
    (( left == 0 || stopped )) || exit 1          # listed above already, so no error line on top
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
    local ch
    while :; do
        printf '\n  %sAddresses%s   host IP %s%s, Mealie port %s, Tandoor port %s\n\n' "$B" "$NC" "$(host_addr)" \
            "$([[ -z "${CFG[HOST_IP]}" ]] && echo ' (detected)')" "${CFG[MEALIE_PORT]}" "${CFG[TANDOOR_PORT]}"
        show_urls
        printf '\n   1) Use this host'"'"'s IP and port for both apps (automatic)\n'
        printf '   2) Use a name for Mealie, e.g. https://mealie.example.com\n'
        printf '   3) Use a name for Tandoor\n'
        printf '   4) Choose the host IP                    [%s]\n' "${CFG[HOST_IP]:-automatic}"
        printf '   5) Change ports\n'
        printf '   6) Accept a name Tandoor refused\n'
        printf '   7) More names for Tandoor                [%s]\n' "${CFG[TANDOOR_HOSTS]:-none}"
        printf '   A) Save and apply   0) Back (discard unsaved)\n'
        read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) CFG[MEALIE_URL]=""; CFG[TANDOOR_URL]="" ;;
            2) ask_valid MEALIE_URL "Mealie address ('-' = automatic)" ;;
            3) ask_valid TANDOOR_URL "Tandoor address ('-' = automatic)" ;;
            4) choose_host_ip ;;
            5) wizard_network ;;
            6) accept_refused ;;
            7) ask_valid TANDOOR_HOSTS "Names, comma separated ('-' = none)" ;;
            a) check_config_consistency && { save_config; menu_action stack_apply; return 0; } ;;
            0|"") CONFIG_LOADED=0; load_config; return 0 ;;
        esac
    done
}

# accept_refused  -- asks for each one: the log only shows what a browser claimed, so you confirm it is yours
accept_refused() {
    local r; local -a list
    docker_up || { log_warn "Docker is not running."; return 0; }
    mapfile -t list < <(tandoor_rejected)
    (( ${#list[@]} )) || { log_info "Tandoor has not refused any name since it last started."; return 0; }
    for r in "${list[@]}"; do
        confirm "Is '$r' your own name for Tandoor?" n && CFG[TANDOOR_HOSTS]+="${CFG[TANDOOR_HOSTS]:+,}$r"
    done
    return 0
}

addresses_cli() {
    log_step "Addresses"
    show_urls
    printf '\n'
    log_info "Automatic, IP and port:   --set TANDOOR_URL \"\"        (MEALIE_URL works the same way)"
    log_info "A name:                   --set TANDOOR_URL https://tandoor.example.com"
    log_info "More names for Tandoor:   --set TANDOOR_HOSTS a.lan,b.lan      then --apply"
}

wizard_paths() {
    printf '\n  %sPaths%s\n' "$B" "$NC"
    ask_valid INSTALL_DIR "Install folder"
    ask_valid DATA_DIR    "Data folder"
    ask_valid BACKUP_DIR  "Backup folder"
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
    wizard_accounts
    wizard_mail
    wizard_paths
    wizard_backup
    save_config
    stack_apply
    log_step "Done"
    show_urls
    [[ -f "$MT_CONF_DIR/initial-admin-password" ]] && log_info "Sign in as '${CFG[ADMIN_USER]}'. The password is in $MT_CONF_DIR/initial-admin-password (root only)."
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
        printf '   4) Accounts, sign-up  5) Mail server              6) Versions\n'
        printf '   7) Extra app options (SSO, LDAP, ...)             8) Backups\n'
        printf '   9) Paths              D) Addresses                E) Edit one setting   V) View all\n'
        printf '   A) Save and apply     W) Save only                0) Back (discard unsaved)\n'
        local ch k; read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) wizard_apps ;;
            2) wizard_network ;;
            3) wizard_tls ;;
            4) wizard_accounts; wizard_signup
               if [[ -f "$(compose_file)" ]] && confirm "Set a new password for '${CFG[ADMIN_USER]}' now?" n; then menu_action set_admin_password; SECRETS_LOADED=0; fi ;;
            5) wizard_mail ;;
            6) wizard_versions ;;
            7) ask k "Options of which app (mealie|tandoor)" mealie
               if valid_app "$k"; then edit_extra "$k"; else log_warn "Unknown app"; fi ;;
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
    printf '\n   1) Update everything   2) Mealie only   3) Tandoor only   4) Choose a version\n   5) HTTPS proxy image   6) PostgreSQL to a new major version       0) Back\n'
    local ch a v; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) menu_action update_all ;;
        2) menu_action update_app mealie ;;
        3) menu_action update_app tandoor ;;
        4) ask a "App (mealie|tandoor)" mealie; valid_app "$a" || { log_warn "Unknown app"; return 0; }
           ask v "Version" "$(app_cfg "$a" VERSION)"; menu_action update_app "$a" "$v" ;;
        5) ask_valid PROXY_IMAGE "Caddy image"; save_config; menu_action stack_apply ;;
        6) ask v "New PostgreSQL image" "${CFG[POSTGRES_IMAGE]}"; menu_action db_upgrade "$v" ;;
    esac
    return 0
}

menu_logs() {
    printf '\n   1) Mealie   2) Tandoor   3) Tandoor database   4) Proxy   5) Follow one (Ctrl-C stops)\n   6) Installer log of the previous run   7) Importer   0) Back\n'
    local ch w f; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) menu_action show_logs mealie 100 ;;
        2) menu_action show_logs tandoor 100 ;;
        3) menu_action show_logs tandoor-db 100 ;;
        4) menu_action show_logs proxy 100 ;;
        7) menu_action show_logs importer 100 ;;
        5) ask w "mealie, tandoor, importer, mealie-db, tandoor-db or proxy" mealie; menu_action show_logs "$w" 50 follow ;;
        6) f=$(find "$MT_LOG_DIR" -name 'installer-*.log' 2>/dev/null | sort -r | sed -n 2p)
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
        for a in $ALL_SERVICES; do
            if app_on "$a"; then st=$(container_state "$(app_cfg "$a" CONTAINER)"); else st="off"; fi
            line+="${line:+   }${APP_TITLE[$a]}: $st"
        done
        gate_on && line+="   Proxy: $(container_state "${CFG[PROXY_CONTAINER]}")"
    fi
    printf '\n  %s+--------------------------------------------------------------+%s\n' "$C" "$NC"
    printf '  %s|%s  %sMealie + Tandoor%s  v%-8s host: %-26s%s|%s\n' "$C" "$NC" "$B" "$NC" "$SCRIPT_VERSION" "$(hostname -s | cut -c1-25)" "$C" "$NC"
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
    printf '\n  %sThe daily backup has not run for 2 days or more.%s Check %s and that cron is running.\n' "$Y" "$NC" "$MT_LOG_DIR"
}

main_menu() {
    while :; do
        show_banner
        printf '\n  %sSetup%s\n' "$B" "$NC"
        printf '   1) Full install / reconfigure      2) Settings\n'
        printf '  %sOperate%s\n' "$B" "$NC"
        printf '   3) Apply (settings -> containers)  4) Updates...\n'
        printf '   5) Start   6) Stop   7) Restart    8) Status   9) Logs\n'
        printf '   A) Addresses (IP, port, names)     P) New admin password\n'
        printf '   I) Import recipes from Instagram   C) Clean up recipes\n'
        printf '  %sMaintenance%s\n' "$B" "$NC"
        printf '   B) Backup   R) Restore...   K) Disk use and cleanup   U) Uninstall...\n'
        printf '   F) Pull images again               T) Toggle dry-run   S) Self-test   0) Quit\n\n'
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
            p) menu_action set_admin_password ;;
            i) menu_action import_recipe ;;
            c) menu_action clean_recipes ;;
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
# RECIPE IMPORTER (the embedded app; written to <INSTALL_DIR>/importer/importer.py)
# -----------------------------------------------------------------------------
emit_importer() {
    cat <<'IMPORTER_PY'
#!/usr/bin/env python3
"""Recipe importer: turns an Instagram link or a pasted caption into a recipe in Mealie and/or Tandoor.

No AI: it reads the usual caption layouts, shows the result for correction, and only then saves.
Part of mealie-tandoor-installer. Author: netgeek1 & Claude (Anthropic). License: MIT.
Standard library only. People sign in with their own Mealie or Tandoor account; nothing is stored on disk.
"""
import base64
import hashlib
import html
import http.cookies
import http.server
import json
import os
import re
import secrets
import sys
import threading
import time
import types
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
import uuid

VERSION = os.environ.get("MT_VERSION", "dev")
APPS = {k: v for k, v in (("mealie", os.environ.get("MT_MEALIE_API", "")), ("tandoor", os.environ.get("MT_TANDOOR_API", ""))) if v}
PUBLIC = {"mealie": os.environ.get("MT_MEALIE_URL", ""), "tandoor": os.environ.get("MT_TANDOOR_URL", "")}
TITLE = {"mealie": "Mealie", "tandoor": "Tandoor"}
NOTICE = os.environ.get("MT_NOTICE", "/app/notice.txt")
TRUST_XFF = os.environ.get("MT_TRUST_XFF") == "1"
UA = "Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0"
MAX_BODY = 14 * 1024 * 1024
MAX_IMAGE = 8 * 1024 * 1024
MAX_TEXT = 60000
MAX_LINKS = 100
DELAY = float(os.environ.get("MT_DELAY", "3"))            # seconds between two links, so Instagram is not hammered


class Problem(Exception):
    """An error whose text is meant for the person using the page."""


# ---------------------------------------------------------------------------
# CAPTION PARSER
# ---------------------------------------------------------------------------
BULLET = re.compile(r"^\s*(?:(?:[*•▪▫◦●○▢☐☑✅✔🔸🔹▶►➡→·‣⁃]|[-–—](?=\s))\ufe0f?\s*)+")
KEYCAP = re.compile(r"^\s*([0-9])\ufe0f?\u20e3\s*")
NUMBER = re.compile(r"^\s*(?:step\s*(\d{1,2})\s*[.):\-–]?\s*|(\d{1,2})\s*[.)]\s*(?!\d))", re.I)
FRAC = "¼½¾⅓⅔⅕⅖⅗⅘⅙⅚⅛⅜⅝⅞"
QTY = re.compile(r"^(?:about |approx\.? |~ ?|c\.? ?)?(?:\d|[%s]|(?:an?|one|two|three|half an?|a few)\s+\w|(?:pinch|dash|handful|splash|drizzle|knob|juice|zest|salt|pepper|black pepper|sea salt|olive oil|cooking spray|oil spray)\b)" % FRAC, re.I)
COOK = re.compile(r"\b(add|bake|beat|blend|boil|bring|brush|chill|chop|coat|combine|cook|cover|crimp|cut|dice|dip|divide|drain|drizzle|flip|fold|freeze|fry|garnish|grate|grill|heat|knead|layer|let|marinate|mash|melt|mix|peel|place|pour|preheat|press|put|refrigerate|remove|rest|roast|roll|season|serve|shape|shred|simmer|slice|spoon|spread|sprinkle|steam|stir|toast|top|toss|transfer|whisk|wrap|air ?fry)\b", re.I)
SOCIAL = re.compile(r"(link in (?:my )?bio|follow (?:me|us|@|for)|\bcomment\b.{0,40}\b(?:below|and|for|to|recipe)\b|save (?:this|it|for later)|share (?:this|it|with)|tag (?:a|someone|your)|\bdm me\b|double tap|turn on notifications|full recipe (?:on|in|at)|what should i make)", re.I)
H_METHOD = re.compile(r"^(?:the )?(?:method|directions?|instructions?|steps?|how to(?: make(?: it| them| this)?)?|preparation|prep|procedure|to make|here'?s how|cooking)\b.{0,24}$", re.I)
H_INGR = re.compile(r"^(?:the |all )?(?:ingredients?|(?:what )?you(?:'|’)?(?: wi)?ll need|what you need|shopping list)\b.{0,40}$", re.I)
H_NUTR = re.compile(r"^(?:approx\.? |estimated |the )?(?:macros?|nutrition\w*|calories|per (?:serving|portion|slice|piece))\b.{0,40}$", re.I)
H_NOTE = re.compile(r"^(?:notes?|tips?|top tips?|pro tips?|storage|substitutions?|swaps?|optional)\b.{0,24}$", re.I)
INLINE = re.compile(r"^(ingredients?|method|directions?|instructions?|steps?|macros?|nutrition|notes?|tips?)\s*(?:\([^)]{0,40}\))?\s*:\s*(\S.*)$", re.I)
H_RECIPE = re.compile(r"^(?:the |full |my )*recipe\s*(?:\([^)]{0,40}\))?$", re.I)
H_VERDICT = re.compile(r"^(?:the |my |final |our |overall )*(?:verdict|thoughts|review|rating|score|taste test|conclusion)\b.{0,20}$", re.I)
CREDIT = re.compile(r"\b(?:credits?|inspired by|inspiration|adapted from|original recipe|recipe (?:by|from|via)|shout ?-?out|idea from)\b", re.I)
DOTS = "•▪▫◦●○▢☐☑✅✔🔸🔹▶►‣⁃"                                   # never part of a sentence, unlike * and -
DOT = re.compile("[%s]\ufe0f?" % DOTS)
NUTR_WORD = r"(?:k?cal(?:ories)?s?|protein|carb(?:ohydrate)?s?|fats?|fib(?:re|er))"


RATING = re.compile(r"(\b\d{1,2}(?:[.,]\d+)?\s*/\s*10\b(?!\s*(?:cup|tsp|tbsp|oz|lb|g|kg|ml|l)\b)|\b\d(?:\.\d)?\s*/\s*5 stars?\b|\b(?:not )?worth (?:the hype|it)\b|^(?:verdict|rating|score)\b)", re.I)
EPISODE = re.compile(r"\b(?:episode|ep\.?|day|part|week|no\.?|recipe)\s*#?\s*\d{1,4}\b(?:\s*(?:of|/)\s*\d+)?", re.I)
NOT_FOOD = re.compile(r"^(?:optional toppings?|full recipe|base recipe|my version|get creative!?|freeze|enjoy!?|verdict|other .{0,20}thoughts|eat them)$", re.I)
FACT = re.compile(r"^[~≈]?\s*(?:\d[\d.,]*\s*g?\s*(?:of )?%s|%s\s*(?:\([^)]*\))?\s*[:\-–—=]\s*[~≈]?\s*\d.*|makes (?:about )?\d.{0,60}|macros?\b.{0,40})$" % (NUTR_WORD, NUTR_WORD), re.I)


def pick_name(intro):
    """-> (name, rest of the introduction, series, is the name only that of a series?)
    'Hype or Hoax | Episode 296' names the series, so the dish is looked for on the lines after it."""
    lines, series = [], []
    for i, x in enumerate(intro):
        m = EPISODE.search(x)
        if m:
            after = x[m.end():].strip(" -–—|:.,")
            after = re.sub(r"^of\b[^:]*:\s*", "", after)                       # "Day 12 of quick dinners: beef tacos"
            series.append((x[:len(x) - len(after)] if after else x).strip(" -–—|:.,"))
            if not x[:m.start()].strip(" -–—|:.,(#") and lines and i == 1:      # the episode has a line of its own
                series.insert(0, lines.pop())
            if after:
                lines.append(after)
        else:
            lines.append(x)
    doubt = bool(series and not lines)
    if doubt:
        lines, series = [EPISODE.sub("", series[0]).strip(" -–—|:.,()#") or series[0]], series[1:] if len(series) > 1 else series
    if not lines:
        return "", "", series, False
    first = lines[0]
    m = re.match(r"^(.{4,90}?)(?:[.!?](?=\s|$)|\s[-–—|]\s|$)", first)
    name = m.group(1) if m else first[:90].rsplit(" ", 1)[0]
    rest = [first[len(m.group(0)) if m else 0:].strip(" -–—|")] + lines[1:]
    return name, " ".join(x for x in rest if x), series, doubt


def shorten(text, limit=200):
    """-> (the first sentences up to about the limit, the rest)"""
    if len(text) <= limit:
        return text, ""
    ends = [m.end() for m in re.finditer(r"[.!?](?=\s)", text) if m.end() <= limit]
    cut = ends[-1] if ends else text.rfind(" ", 0, limit)
    return text[:cut].strip() + ("" if ends else " ..."), text[cut:].strip()


def strip_wrapper(text):
    """Instagram's page preview wraps the caption: '4,987 likes, 560 comments - user on December 14, 2026: "..."'."""
    author = ""
    m = re.match(r'^\s*(?:[^\n"“]{0,120}? - )?([\w.]{1,40}) on [A-Z][a-z]+ \d{1,2}, \d{4}\s*: ["“]', text)
    if m:
        author = m.group(1)
    else:
        m = re.match(r'^\s*[^\n"“]{1,120} on Instagram\s*: ["“]', text)
    if m:
        text = re.sub(r'["”]\s*\.?\s*$', "", text[m.end():])
    return text, author


def tidy(text):
    text = html.unescape(text).replace("\r\n", "\n").replace("\r", "\n")
    text = re.sub("[\u200b-\u200f\u2028-\u202e\u2060\ufeff]", "", text).replace("\u00a0", " ")
    return re.sub(r"[ \t]+", " ", text).strip()


def plain(s):
    """A line without emoji and markdown decoration."""
    s = "".join(c for c in s if c in "°℃℉" or unicodedata.category(c) not in ("So", "Sk", "Cs", "Co", "Cn") and c not in "\ufe0f\u20e3\u200d")
    return re.sub(r"\s+", " ", s.replace("**", "").replace("__", "")).strip(" *_~|")


def unflatten(text):
    """Put the line breaks back into a caption that arrived as one long line."""
    if text.count("\n") >= 4 or len(text) < 120:
        return text
    text = re.sub(r"\b(MACROS|NUTRITION|METHOD|INGREDIENTS)(?=[A-Z][a-z])", r"\n\1\n", text)
    text = re.sub(r"(?:(?<=\s)|^)((?:[A-Z][A-Z&/'’ -]{2,32}|(?:Ingredients|Method|Directions|Instructions|Steps|Macros|Nutrition|Notes))(?: \([^)]{1,30}\))?:)\s*", r"\n\1\n", text)
    text = re.sub(r"\s+(?=[*•▪▫◦●▢☐✅🔸🔹►➡·‣]\ufe0f?\s)", "\n", text)
    if len(re.findall(r"\s[-–] (?=[\d%s])" % FRAC, text)) >= 3:
        text = re.sub(r"\s+(?=[-–] [\d%s])" % FRAC, "\n", text)
    pos, n = 0, 1
    while n < 60:                                        # only a real 1. 2. 3. sequence, so "bake at 180. 20 min" survives
        m = re.compile(r"(?:(?<=\s)|^)%d[.)]\s+(?=\S)" % n).search(text, pos)
        if not m or (n == 1 and not re.compile(r"\s2[.)]\s").search(text, m.end())):
            break
        text = text[:m.start()].rstrip(" ") + "\n" + text[m.start():]
        pos, n = m.end() + 1, n + 1
    return text


def info_only(t):
    """'330 kcal', 'Prep 10 min', 'Serves 2', 'High protein': facts about a dish, neither its name nor an ingredient"""
    t = re.sub(r"\d[\d.,]*\s*(?:g|grams?|kcal|cals?|min(?:ute)?s?|h(?:ou)?rs?)?\b", " ", t, flags=re.I)
    t = re.sub(NUTR_WORD + r"|\b(?:high|low|only|just|under|over|about|approx|per|serv(?:es|ings?|e)|portions?|bowl|makes|yields?|people|prep(?:aration)?|cook(?:ing)?|total|time|ready|done|in|of|and|with|each|for|a|an|macros?|g|diet|friendly)\b", " ", t, flags=re.I)
    return not re.search(r"\w", t)


def break_lines(text):
    """A bullet starts a new line, also when it is stuck to the text in front of it ('diced• 2 eggs'); so does the next number
    of a list ('soggy.2. Dice'). A bullet that only separates facts ('330 kcal • 50g protein') stays."""
    out = []
    text = re.sub(r"(?<=[a-z.!?)])(?=(?:Ingredients|Method|Directions|Instructions|How to make)\b[^\n.]{0,24}:)", "\n", text)
    for ln in text.split("\n"):
        parts = [x.strip() for x in DOT.split(ln)]
        rest = [x for x in parts[1:] if x]
        facts = [info_only(x) for x in parts if x]
        listed = not parts[0] or parts[0].endswith(":") or re.search(r"\S[%s]" % DOTS, ln) or any(not info_only(x) and (QTY.match(x) or COOK.match(x)) for x in rest)
        if rest and listed and sum(facts) * 2 < len(facts):
            out += ([parts[0]] if parts[0] else []) + ["\u2022 " + x for x in rest]
        else:
            out.append(ln)
    return re.sub(r"(?<=[a-z][.!)])[ ]*(?=(?:[2-9]|1\d)[.)] +[A-Z])", "\n", "\n".join(out))


def split_list(s):
    """Split 'a, b (c, d), e' at the commas outside brackets."""
    out, depth, cur = [], 0, ""
    for i, c in enumerate(s):
        depth += (c == "(") - (c == ")")
        if c in ",;" and depth <= 0 and not (c == "," and s[i - 1:i].isdigit() and s[i + 1:i + 2].isdigit()):
            out.append(cur)
            cur = ""
        else:
            cur += c
    return [x.strip(" .") for x in out + [cur] if x.strip(" .")]


def nutrition(text):
    label = re.findall(NUTR_WORD + r"\s*[:\-–—=]?\s*[~≈]?\s*\d", text, re.I)
    number = re.findall(r"\d\s*g?\s*(?:of )?" + NUTR_WORD, text, re.I)
    out = {}
    for key, word in (("calories", r"k?cal(?:ories)?s?"), ("protein", "protein"), ("carbs", r"carb(?:ohydrate)?s?"), ("fat", r"fats?"), ("fiber", r"fib(?:re|er)")):
        if len(label) >= len(number):
            m = re.search(r"\b" + word + r"\s*[:\-–—=]?\s*[~≈]?\s*(\d[\d,]*(?:\.\d+)?)", text, re.I)
        else:
            m = re.search(r"(\d[\d,]*(?:\.\d+)?)\s*g?\s*(?:of )?" + word + r"\b", text, re.I)
        if m:
            out[key] = m.group(1).replace(",", "")
    return out


def minutes(text, what):
    m = re.search(r"\b" + what + r"(?:ing)?(?: time)?\s*[:\-–]\s*(?:(\d+)\s*h(?:ou)?rs?)?\s*(?:(\d+)\s*m(?:in(?:ute)?s?)?)?", text, re.I)
    return int(m.group(1) or 0) * 60 + int(m.group(2) or 0) if m else 0


def parse_caption(text):
    """-> dict with name, description, servings, ingredients, steps (heading lines end with ':'), nutrition, tags, leftover"""
    text, author = strip_wrapper(tidy(text[:MAX_TEXT]))
    caption = text.strip()
    tags = list(dict.fromkeys(t.lower() for t in re.findall(r"(?<!\w)#(\w{2,40})", text)))
    text = re.sub(r"(?<!\w)#\w+", "", text)
    text = break_lines(unflatten(text))
    lines, gap, blank = [], [], False                                  # gap: was there an empty line in front?
    for ln in (x.strip() for x in text.split("\n")):
        if plain(ln) or KEYCAP.match(ln):
            lines.append(ln)
            gap.append(blank)
            blank = False
        else:
            blank = True

    def shape(ln):
        """-> (bulleted, numbered, text)"""
        m = KEYCAP.match(ln)
        if m:
            return False, True, plain(ln[m.end():])
        bul = BULLET.match(ln)
        if bul and ln.startswith("**"):
            bul = None
        body = ln[bul.end():] if bul else ln
        m = NUMBER.match(plain(body)) if not bul else None
        if m:
            return False, True, plain(body)[m.end():].strip()
        return bool(bul), False, plain(body)

    intro, ingr, steps, notes, left, nutr_text = [], [], [], [], [], ""
    extra, credit, numbered = [], [], 0                                # extra: talk around the recipe, left out on purpose
    mode = None
    for i, ln in enumerate(lines):
        bul, num, t = shape(ln)
        if not t:
            continue
        if not num and (RATING.match(t) or RATING.search(t) and len(t) <= 70 and not COOK.search(t)) and not H_VERDICT.match(t):
            extra.append(t)                                            # "Worth the hype (9.3/10)"
            continue
        if not num and CREDIT.search(t) and (re.search(r"@\w", t) or not bul and re.match(r"(?:recipe |full |all )?(?:credit|inspir|adapted|recipe by|recipe from)", t, re.I)):
            credit.append(re.split(r"\s[—–-]\s|(?<=[.!])\s", t)[0].rstrip(" .!") + ".")
            continue
        key = t.rstrip(":").strip()
        head = t.endswith(":") or (len(key) > 2 and key.upper() == key and key.lower() != key and not re.search(r"\d", key))
        nxt = next((shape(x) for x in lines[i + 1:] if shape(x)[2]), (False, False, ""))
        # --- headings
        if not num and len(key) <= 60:
            if H_INGR.match(key) and not QTY.match(key):
                m = INLINE.match(t)
                mode = "ingr"
                if m:
                    ingr += split_list(m.group(2))
                continue
            if H_RECIPE.match(key) and not bul and (nxt[0] or QTY.match(nxt[2])):
                mode = "ingr"
                continue
            if H_VERDICT.match(key) and not bul and (head or len(key) <= 24):
                mode = "extra"
                continue
            m = INLINE.match(t)
            if H_METHOD.match(key) and (head or len(key) <= 24) and not bul and not m:
                mode = "steps"
                continue
            if H_NUTR.match(key) and (head or len(re.sub(r"\([^)]*\)", "", key)) <= 24) and not re.search(r"\d", re.sub(r"\([^)]*\)", "", key)):
                mode = "nutr"
                continue
            if H_NOTE.match(key) and head:
                mode = "notes"
                continue
            if head and len(key) <= 40 and not bul:
                title = (key.capitalize() if key.upper() == key else key) + ":"
                if QTY.match(nxt[2]) and not nxt[1] or (nxt[0] and mode != "steps"):
                    mode = "ingr"
                    ingr.append(title)
                    continue
                if mode == "steps" or nxt[1]:
                    mode = "steps"
                    steps.append(title)
                    continue
        m = INLINE.match(t) if not (bul or num) else None
        if m:
            word, rest = m.group(1).lower(), m.group(2)
            if word.startswith("ingr"):
                mode = "ingr"
                ingr += split_list(rest)
                continue
            if word.startswith(("macro", "nutr")):
                mode, nutr_text = "nutr", nutr_text + " " + rest
                continue
            if word.startswith(("note", "tip")):
                notes.append(rest)
                continue
            mode = "steps"
            steps += [s.strip() for s in re.split(r"(?<=[.!])\s+(?=[A-Z])", rest) if s.strip()]
            continue
        # --- content
        if len(re.findall(r"\d[^\w]*\s*g?\s*(?:of )?" + NUTR_WORD + "|" + NUTR_WORD + r"\s*[:\-–=]?\s*\d", t, re.I)) >= 3:
            nutr_text += " " + t
            continue
        if mode == "extra":
            extra.append(t)
            continue
        soc = None if num else SOCIAL.search(t)
        if soc:
            if not (intro or ingr or steps) and len(t[:soc.start()].strip()) >= 8 and not t.lower().startswith("wait"):
                intro.append(t[:soc.start()].strip(" -–|,"))        # "Tuscan chicken - comment RECIPE for ..."
                t = t[soc.start():]
            extra.append(t)
            continue
        if mode == "nutr":
            if re.search(r"\d", t):
                nutr_text += " " + t
            else:
                left.append(t)
            continue
        if mode == "notes":
            notes.append(t)
            continue
        if mode == "ingr":
            if num and not (QTY.match(t) and len(t) <= 80):
                mode = "steps"
                steps.append(t)
            elif not bul and not QTY.match(t) and COOK.match(t) and len(t) > 45:
                mode = "steps"
                steps.append(t)
            elif not bul and len(t) > 160:
                left.append(t)
            else:
                ingr.append(t)
            continue
        if mode == "steps":
            numbered += num
            if numbered and not num and not bul:                       # after 1. 2. 3. a loose line is not a new step
                if not gap[i] and steps and not is_heading(steps[-1]):
                    steps[-1] += " " + t
                    continue
                if not COOK.search(t[:40]):
                    left.append(t)
                    continue
            steps.append(t)
            continue
        if num:
            mode = "ingr" if QTY.match(t) and len(t) <= 60 and not COOK.match(t) else "steps"
            (ingr if mode == "ingr" else steps).append(t)
            numbered += mode == "steps"
        elif QTY.match(t) and len(t) <= 100 and (bul or intro or ingr) and not COOK.search(t.split(",")[0][20:]):
            ingr.append(t)
        elif bul:
            (steps if (ingr and COOK.match(t)) or (len(t) > 90 and (COOK.match(t) or t.endswith("."))) else ingr).append(t)
        elif ingr and COOK.search(t):
            steps.append(t)
        elif ingr or steps:
            left.append(t)
        else:
            intro.append(t)

    if len(ingr) == 1 and len(split_list(ingr[0])) >= 3:             # everything on one line
        ingr = split_list(ingr[0])
    if len(steps) == 1 and len(ingr) > 1:
        steps = [x for x in re.split(r"(?<=[.!])\s+(?=[A-Z])", steps[0]) if x]
    intro = [x for x in intro if not re.match(r"^(?:serves|makes|servings?:?|yields?:?) ?:?\s*\d+(?:\s*[-–]\s*\d+)?(?: \w+)?\.?$", x, re.I)]
    lead = re.match(r"(?:[^.!?|]{3,60}(?:[.!?|]+\s*|$))+?", intro[0]) if intro else None
    if lead and info_only(lead.group(0)):                            # "330 calories. 50g protein. Quick and easy.": no dish is named
        name, desc, series, doubt = "", " ".join(intro), [], False
    else:
        name, desc, series, doubt = pick_name(intro)
    desc, more = shorten(desc)
    extra = series + ([more] if more else []) + extra
    desc = "\n".join(x for x in [desc] + credit if x)
    heads = [x for x in ingr if is_heading(x)]
    if (doubt or not name) and ingr and heads == ingr[:1] and len(plain(re.sub(r"\([^)]*\)", "", heads[0])).split()) >= 3 and not re.match(r"for ", heads[0], re.I):
        name, doubt = re.sub(r"\s*\([^)]*\)", "", ingr.pop(0)).strip(" :"), False          # the dish, written as the only heading
    # facts and headings that ended up between the ingredients or steps
    nutr_text += " " + " ".join(x for x in ingr + steps if FACT.match(x) and re.search(NUTR_WORD, x, re.I))
    out_of_place = [x for x in ingr + steps if FACT.match(x) or NOT_FOOD.match(x) or re.fullmatch(r"(?:[A-Z][a-z]+[A-Z]\w+\s*){2,}", x)]
    extra += out_of_place
    ingr, steps = [x for x in ingr if x not in out_of_place], [x for x in steps if x not in out_of_place]
    m = re.search(r"\b(?:serves|serving size|servings?|yields?|makes)\s*:?\s*(?:about )?(\d+(?:\s*[-–]\s*\d+)?)(?: ((?!servings?\b)[a-z]{3,15}))?", text, re.I)
    servings = ""
    if m:
        servings = m.group(1) + (" " + m.group(2) if m.group(2) and re.match("(?:yield|make)", m.group(0), re.I) else " servings")
    else:
        m = re.search(r"\b(\d+) (?:servings|portions)\b", text, re.I)
        servings = m.group(0) if m else ""
    if not servings:
        m = re.search(r"^\W*ingredients?\s*\(\s*(?:for |makes )?(\d{1,2}) (?!items?\b|ingredients?\b|cups?\b|min|g\b|ml\b|oz\b)([a-z]{3,15})\s*\)", text, re.I | re.M)
        servings = "%s %s" % m.groups() if m else ""                  # "Ingredients (1 bowl)"
    facts = nutrition(nutr_text.strip() or " ".join(x for x in re.split(r"[.!?|\n]", " ".join(intro)) if info_only(x)))
    prep, cook = minutes(text, "prep"), minutes(text, "cook")
    if not prep and not cook:
        m = re.search(r"\b(?:done|ready|made|on the table) in (?:just |only |under |about )?(\d{1,3}) ?min", text, re.I)
        prep = int(m.group(1)) if m else 0
    if notes:
        desc = (desc + "\n\n" if desc else "") + "Notes: " + " ".join(notes)
    return {"name": name.strip(" .,:;!"), "description": desc, "servings": servings, "ingredients": ingr, "steps": steps,
            "nutrition": facts, "prep": prep, "cook": cook,
            "doubts": ["The name looks like the title of a series, not of a dish."] if doubt else [],
            "tags": tags, "leftover": left, "extra": extra, "author": author, "caption": caption, "source": "", "image": ""}


def is_heading(line):
    return line.endswith(":") and len(line) <= 60


def problems(r):
    out = []
    if not (r.get("name") or "").strip():
        out.append("No name found.")
    if not any(not is_heading(x) for x in r.get("ingredients") or []):
        out.append("No ingredients found.")
    if not any(not is_heading(x) for x in r.get("steps") or []):
        out.append("No steps found.")
    return out


def to_check(r):
    """Reasons to show a recipe before it is saved: what is missing, and what is probably wrong"""
    return problems(r) + list(r.get("doubts") or [])


# ---------------------------------------------------------------------------
# HTTP CLIENT
# ---------------------------------------------------------------------------
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


INTERNET = urllib.request.build_opener(NoRedirect)                                       # honours a proxy in the environment
LOCAL = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect)


def call(opener, method, url, body=None, headers=None, timeout=30, limit=MAX_BODY):
    req = urllib.request.Request(url, data=body, method=method, headers=headers or {})
    try:
        with opener.open(req, timeout=timeout) as r:
            data = r.read(limit + 1)
            if len(data) > limit:
                raise Problem("The answer from %s is too large." % urllib.parse.urlsplit(url).hostname)
            return r.status, r.headers, data
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read(200000)
    except (urllib.error.URLError, OSError, ValueError) as e:
        raise Problem("Could not reach %s (%s)." % (urllib.parse.urlsplit(url).hostname, getattr(e, "reason", e)))


# ---------------------------------------------------------------------------
# INSTAGRAM  (only its own hosts are ever contacted, so the page cannot be used to reach anything else)
# ---------------------------------------------------------------------------
LINK = re.compile(r"https?://(?:www\.|m\.)?(?:instagram\.com|instagr\.am)/[^\s\"'<>]+", re.I)


def host_ok(url, *suffixes):
    u = urllib.parse.urlsplit(url)
    h = (u.hostname or "").lower()
    try:
        port = u.port
    except ValueError:
        return False
    return u.scheme == "https" and port in (None, 443) and not u.username and any(h == s or h.endswith("." + s) for s in suffixes)


def post_url(link):
    """The plain address of a post, without tracking parameters; None for a share link that has to be followed first"""
    path = urllib.parse.urlsplit(link).path
    m = re.search(r"/(reels?|p|tv)/([\w-]{5,40})", path)
    if m and "/share/" not in path:
        return "https://www.instagram.com/%s/%s/" % ("reel" if m.group(1).startswith("reel") else m.group(1), m.group(2))
    if re.match(r"/share/", path):
        return None
    raise Problem("That is not a link to an Instagram post or reel.")


def meta(page, prop):
    for tag in re.findall(r"<meta\b[^>]*>", page, re.I):
        attrs = {k.lower(): (a or b) for k, a, b in re.findall(r"([\w:-]+)\s*=\s*(?:\"([^\"]*)\"|'([^']*)')", tag)}
        if (attrs.get("property") or attrs.get("name") or "").lower() == prop:
            return html.unescape(attrs.get("content", ""))
    return ""


def fetch_post(link):
    """-> (post address, caption or '', photo address or '')"""
    url = post_url(link) or "https://www.instagram.com" + urllib.parse.urlsplit(link).path
    for _ in range(5):
        if not host_ok(url, "instagram.com", "instagr.am"):
            break
        code, headers, body = call(INTERNET, "GET", url, headers={"User-Agent": UA, "Accept": "text/html", "Accept-Language": "en"}, timeout=15)
        if code in (301, 302, 303, 307, 308) and headers.get("Location"):
            url = urllib.parse.urljoin(url, headers["Location"])
            if "/accounts/login" in url:
                break
            continue
        if code != 200:
            break
        page = body.decode("utf-8", "replace")
        caption = max(meta(page, "og:description"), meta(page, "og:title"), meta(page, "description"), key=len)
        found = meta(page, "og:url") or url
        try:
            clean = post_url(found) or post_url(url)
        except Problem:
            clean = None
        return clean or link, caption if "on Instagram" in caption or strip_wrapper(caption)[1] else "", meta(page, "og:image")
    try:
        return post_url(url) or link, "", ""
    except Problem:
        return post_url(link) or link, "", ""


def sniff(data):
    for magic, kind in ((b"\xff\xd8\xff", "jpeg"), (b"\x89PNG", "png"), (b"GIF8", "gif")):
        if data.startswith(magic):
            return kind
    return "webp" if data[:4] == b"RIFF" and data[8:12] == b"WEBP" else ""


def fetch_photo(url):
    if not url or not host_ok(url, "cdninstagram.com", "fbcdn.net"):
        return b""
    try:
        code, _, data = call(INTERNET, "GET", url, headers={"User-Agent": UA}, timeout=20, limit=MAX_IMAGE)
    except Problem:
        return b""
    return data if code == 200 and sniff(data) else b""


# ---------------------------------------------------------------------------
# MEALIE AND TANDOOR
# ---------------------------------------------------------------------------
class Expired(Problem):
    def __init__(self, app):
        super().__init__("Your %s sign-in has expired. Sign in again; your text stays here." % TITLE[app])
        self.app = app


class Busy(Problem):
    """The app refuses more requests for a while (Tandoor counts its "recipe from source" calls per hour)"""
    def __init__(self, app, seconds):
        wait = "%d minutes" % -(-seconds // 60) if seconds > 90 else "%d seconds" % seconds if seconds else "a while"
        super().__init__("%s allows no more imports for now. Try again in %s; nothing is lost." % (TITLE[app], wait))


def api(app, token, method, path, data=None, raw=None, ctype="application/json", ok=(200, 201, 204), timeout=60):
    headers = {"Accept": "application/json"}
    if token:
        headers["Authorization" if app == "mealie" else "X-Session-Token"] = "Bearer " + token if app == "mealie" else token
    body = raw if raw is not None else (json.dumps(data).encode() if data is not None else None)
    if body is not None:
        headers["Content-Type"] = ctype
    code, _, out = call(LOCAL, method, APPS[app] + path, body, headers, timeout)
    if code == 401 and token:
        raise Expired(app)
    if code == 429 and token:
        m = re.search(rb"(\d+) second", out or b"")
        raise Busy(app, int(m.group(1)) if m else 0)
    if ok and code not in ok:
        try:
            d = json.loads(out)
            d = d.get("detail", d) if isinstance(d, dict) else d
            text = d.get("message") or d.get("msg") or json.dumps(d) if isinstance(d, dict) else str(d)
        except ValueError:
            text = "error %d" % code
        if code == 403:
            text = "your account may not do this there"
        raise Problem("%s: %s" % (TITLE[app], text[:300]))
    try:
        return code, json.loads(out) if out else None
    except ValueError:
        return code, None


def sign_in(app, user, password):
    """-> token, or '' when the app does not accept them"""
    if app == "mealie":
        form = urllib.parse.urlencode({"username": user, "password": password, "remember_me": "true"}).encode()
        code, d = api(app, "", "POST", "/api/auth/token", raw=form, ctype="application/x-www-form-urlencoded", ok=None)
        if code == 423:
            raise Problem("Mealie has locked this account after too many wrong passwords.")
        return (d or {}).get("access_token", "") if code == 200 else ""
    code, d = api(app, "", "POST", "/_allauth/app/v1/auth/login",
                  {"email" if "@" in user else "username": user, "password": password}, ok=None)
    if code == 429:
        raise Problem("Tandoor is refusing sign-ins for a while after too many attempts.")
    if code == 401 and any(f.get("id") == "mfa_authenticate" for f in ((d or {}).get("data") or {}).get("flows", [])):
        raise Problem("This Tandoor account uses two-factor sign-in, which the importer does not support.")
    return ((d or {}).get("meta") or {}).get("session_token", "") if code == 200 else ""


def multipart(fields, name, data):
    b = "----mt" + secrets.token_hex(12)
    out = b""
    for k, v in fields.items():
        out += ('--%s\r\nContent-Disposition: form-data; name="%s"\r\n\r\n%s\r\n' % (b, k, v)).encode()
    kind = sniff(data)
    out += ('--%s\r\nContent-Disposition: form-data; name="%s"; filename="photo.%s"\r\nContent-Type: image/%s\r\n\r\n'
            % (b, name, "jpg" if kind == "jpeg" else kind, kind)).encode() + data + ("\r\n--%s--\r\n" % b).encode()
    return out, "multipart/form-data; boundary=" + b


def schema_org(r):
    n = r.get("nutrition") or {}
    d = {"@context": "https://schema.org", "@type": "Recipe", "name": r["name"], "description": r.get("description", ""),
         "recipeIngredient": [x for x in r["ingredients"] if not is_heading(x)],
         "recipeInstructions": [{"@type": "HowToStep", "text": x} for x in r["steps"] if not is_heading(x)]}
    if r.get("source"):
        d["url"] = r["source"]
    if r.get("servings"):
        d["recipeYield"] = r["servings"]
    if r.get("tags"):
        d["keywords"] = ", ".join(r["tags"])
    for key, field in (("prep", "prepTime"), ("cook", "cookTime")):
        if r.get(key):
            d[field] = "PT%dM" % r[key]
    if n:
        d["nutrition"] = {"@type": "NutritionInformation"}
        for key, field, unit in (("calories", "calories", "kcal"), ("protein", "proteinContent", "g"), ("carbs", "carbohydrateContent", "g"), ("fat", "fatContent", "g"), ("fiber", "fiberContent", "g")):
            if n.get(key):
                d["nutrition"][field] = "%s %s" % (n[key], unit)
    return d


def headings(lines):
    """{index among the real lines: heading in front of it}"""
    out, i, cur = {}, 0, ""
    for x in lines:
        if is_heading(x):
            cur = x[:-1].strip()
        else:
            if cur:
                out[i] = cur
            cur, i = "", i + 1
    return out


def mealie_replace(token, r, old):
    """Overwrite a recipe but keep what belongs to it: tags, categories, rating, last made, comments, meal plans.
    Mealie reads the new text into a temporary recipe first; the old one is only touched once that has worked. -> slug, warnings"""
    data = dict(schema_org(r), name="importer " + secrets.token_hex(6))
    _, tmp = api("mealie", token, "POST", "/api/recipes/create/html-or-json", {"data": json.dumps(data), "includeTags": False})
    path = "/api/recipes/" + urllib.parse.quote(tmp)
    try:
        _, new = api("mealie", token, "GET", path)
    finally:
        api("mealie", token, "DELETE", path, ok=None)
    keep = ("description", "recipeIngredient", "recipeInstructions", "nutrition", "recipeServings", "recipeYield", "recipeYieldQuantity",
            "prepTime", "performTime", "cookTime", "totalTime", "prepTimeSeconds", "performTimeSeconds", "totalTimeSeconds", "orgURL")
    patch = {k: new[k] for k in keep if k in new}
    for x in patch.get("recipeInstructions") or []:
        x.pop("id", None)
    for x in patch.get("recipeIngredient") or []:
        x.pop("referenceId", None)
    path = "/api/recipes/" + urllib.parse.quote(old["id"])
    if re.sub(r" \(\d+\)$", "", old["name"]) != r["name"]:       # "Soup (1)" is Mealie's own name for a second "Soup"
        try:
            _, d = api("mealie", token, "PATCH", path, dict(patch, name=r["name"]))
            return (d or {}).get("slug") or old["id"], []
        except Expired:
            raise
        except Problem as e:
            if "exist" not in str(e).lower():
                raise
            api("mealie", token, "PATCH", path, patch)
            return old["id"], ["it keeps the name '%s', because another recipe is called '%s'" % (old["name"], r["name"])]
    api("mealie", token, "PATCH", path, patch)
    return old["id"], []


def save_mealie(token, r, photo, old=None):
    warn = []
    if old:
        slug, warn = mealie_replace(token, r, old)
    else:
        _, slug = api("mealie", token, "POST", "/api/recipes/create/html-or-json", {"data": json.dumps(schema_org(r)), "includeTags": bool(r.get("tags"))})
    path = "/api/recipes/" + urllib.parse.quote(slug)
    hs = headings(r["steps"])
    _, d = api("mealie", token, "GET", path)
    d["recipeIngredient"] = mealie_rows(token, r["ingredients"])
    for i, t in hs.items():
        if i < len(d["recipeInstructions"]):
            d["recipeInstructions"][i]["title"] = t
    api("mealie", token, "PATCH", path, {k: d[k] for k in ("recipeIngredient", "recipeInstructions")})
    if photo:
        body, ctype = multipart({"extension": "jpg" if sniff(photo) == "jpeg" else sniff(photo)}, "image", photo)
        try:
            api("mealie", token, "PUT", path + "/image", raw=body, ctype=ctype)
        except Problem as e:
            warn.append("the photo was not saved (%s)" % e)
    _, me = api("mealie", token, "GET", "/api/users/self", ok=None)
    group = (me or {}).get("groupSlug") or "home"
    if r.get("rating") and me:
        api("mealie", token, "POST", "/api/users/%s/ratings/%s" % (me["id"], urllib.parse.quote(slug)), {"rating": r["rating"], "isFavorite": False}, ok=None)
    return "%s/g/%s/r/%s" % (PUBLIC["mealie"], group, slug), warn


UNITS = set("""g gr gram grams kg kilo kilos mg ml cl dl l liter liters litre litres cup cups c tbsp tbsps tbs tablespoon tablespoons tsp tsps
teaspoon teaspoons oz ounce ounces floz lb lbs pound pounds pint pints quart quarts gallon can cans tin tins jar jars bottle bottles carton cartons pack packs packet
packets package packages pkg bag bags box boxes tub tubs pot pots tube tubes sachet sachets container containers block blocks pinch pinches dash dashes handful handfuls
splash splashes drizzle drizzles squeeze drop drops knob knobs scoop scoops spoon spoons slice slices piece pieces clove cloves stick sticks stalk stalks sprig sprigs
bunch bunches head heads sheet sheets rasher rashers fillet fillets portion portions serving servings bowl bowls inch cm part parts wedge wedges cube cubes leaf leaves shot shots sprinkle sprinkles squirt squirts punnet punnets
ear ears ball balls strip strips loaf loaves x small medium large el tl prise dose dosen bund zehe zehen stück packung becher glas cucharada cucharadas cucharadita taza""".split())
COUNTED = re.compile(r"^(.+?) (sticks?|stalks?|cloves?|sprigs?|slices?|rashers?|fillets?)$", re.I)


def fix_tandoor(x):
    """Tandoor takes every word behind the amount as the unit ('2 celery stick' = 2 'celery' of 'stick') and can leave remarks in the food name"""
    food = x.get("food")
    if not isinstance(food, dict) or not food.get("name"):
        return
    unit = (x.get("unit") or {}).get("name", "") if isinstance(x.get("unit"), dict) else ""
    name, note = food["name"], []
    m = re.match(r"((?:juice|zest|zest and juice|juice and zest|rind) of)$", name, re.I)
    if m and unit:                                       # "Juice of 1 lime"
        name, x["unit"], unit = unit, None, ""
        note.append(m.group(1).lower())
    if unit and not any(u in UNITS for u in re.split(r"[/.\s]+", unit.lower()) if u):
        name, x["unit"], unit = unit + " " + name, None, ""
    m = re.match(r"^([^()]+?)\s*\(([^()]*)\)$", name)
    if m:
        name = m.group(1)
        note.append(m.group(2).strip())
    m = re.match(r"^\(([^()]*)\)\s*(\w.*)$", name)                      # "1 cup (240ml) stock"
    if m:
        name = m.group(2)
        note.append(m.group(1).strip())
    if ", " in name:
        name, _, more = name.partition(", ")
        note.insert(0, more)
    m = None if unit else COUNTED.match(name)
    if m and x.get("amount"):
        name, x["unit"] = m.group(1), {"name": m.group(2)}
    x["food"] = {"name": name[:128]}
    x["note"] = ", ".join(n for n in note + [(x.get("note") or "").strip()] if n)[:256]


def tandoor_rows(lines):
    """Lines as they stand in the editor -> ingredients for Tandoor"""
    out = []
    for ln in lines:
        x = {"food": None, "unit": None, "amount": 0, "note": "", "is_header": False, "no_amount": False, "original_text": ln[:512], "order": len(out)}
        if is_heading(ln):
            x.update(note=ln[:-1].strip()[:256], is_header=True, no_amount=True, original_text="")
        else:
            i = KITCHEN.read(ln)
            if not KITCHEN.clear(i):
                i = {"q": 0, "u": "", "f": ln, "n": ""}
            x.update(tandoor_row(i))
        out.append(x)
    return out


def tandoor_row(i):
    unit = {"name": i["u"]} if i["u"] and i["q"] else None
    if unit and KITCHEN.plurals.get(i["u"]):
        unit["plural_name"] = KITCHEN.plurals[i["u"]]
    food = {"name": i["f"][:128]}
    if KITCHEN.plural(i["f"]):
        food["plural_name"] = KITCHEN.plural(i["f"])
    return {"food": food, "unit": unit, "amount": round(i["q"], 3), "no_amount": not i["q"], "note": (i["n"] if unit or not i["u"] else " ".join([i["u"], i["n"]]).strip())[:256]}


def facts_line(desc, n):
    """Tandoor has no nutrition fields to fill in, so the facts are the last line of the description"""
    facts = ", ".join("%s %s" % (n[k], u) for k, u in (("calories", "kcal"), ("protein", "g protein"), ("carbs", "g carbs"), ("fat", "g fat"), ("fiber", "g fiber")) if n.get(k))
    return ((desc[:510 - len(facts) - 2].rstrip() + "\n" if desc else "") + facts if facts else desc)[:512]


def save_tandoor(token, r, photo, old=None):
    src = dict(schema_org(r), description="")            # Tandoor would copy a long description into the first step
    n = r.get("nutrition") or {}
    _, out = api("tandoor", token, "POST", "/api/recipe-from-source/", {"data": json.dumps(src)})
    d = (out or {}).get("recipe")
    if not d:
        raise Problem("Tandoor: %s" % ((out or {}).get("msg") or "it did not understand the recipe"))
    d["description"] = facts_line(r.get("description", ""), n)
    d["name"] = r["name"][:128]
    d["servings"], d["servings_text"] = d.get("servings") or 1, (d.get("servings_text") or "")[:32]
    for k in ("working_time", "waiting_time"):
        d[k] = d.get(k) or 0
    d["keywords"] = [{"name": t, "label": t} for t in r.get("tags") or []]
    d["source_url"] = r.get("source", "")
    hs = headings(r["steps"])
    for si, step in enumerate(d.get("steps", [])):
        if si in hs:
            step["name"] = hs[si][:128]
        step["ingredients"] = [] if si else tandoor_rows(r["ingredients"])
    if old:                                              # everything not mentioned here stays: keywords, rating, books, meal plans
        fields = ("name", "description", "steps", "servings", "servings_text", "working_time", "waiting_time", "source_url") + (("keywords",) if d["keywords"] else ())
        _, made = api("tandoor", token, "PATCH", "/api/recipe/%d/" % old["id"], {k: d[k] for k in fields})
    else:
        _, made = api("tandoor", token, "POST", "/api/recipe/", d)
    warn = []
    if photo:
        body, ctype = multipart({}, "image", photo)
        try:
            api("tandoor", token, "PUT", "/api/recipe/%d/image/" % made["id"], raw=body, ctype=ctype)
        except Problem as e:
            warn.append("the photo was not saved (%s)" % e)
    return "%s/recipe/%d" % (PUBLIC["tandoor"], made["id"]), warn


RECENT = {}                                              # (token, address) -> (time, answer): each question to Tandoor counts towards its limit


def tandoor_copies(token, url):
    now = time.time()
    for k in [k for k, v in list(RECENT.items()) if now - v[0] > 60]:
        RECENT.pop(k, None)
    if (token, url) not in RECENT:
        _, d = api("tandoor", token, "POST", "/api/recipe-from-source/", {"url": url, "data": json.dumps({"name": "x"})})
        RECENT[token, url] = now, (d or {}).get("duplicates") or []
    return RECENT[token, url][1]


def saved_copies(tokens, source):
    """Recipes that already have this source -> [{"app", "name", "id"}]. An Instagram post is known by its code: /p/CODE/, /reel/CODE/ and
    /someone/p/CODE/ are the same post."""
    out = []
    if not source:
        return out
    m = re.match(r"https?://(?:www\.)?instagram\.com/(?:[\w.]+/)?(?:reels?|p|tv)/([\w-]{5,40})", source, re.I)
    code = m.group(1) if m else ""
    same = lambda url: re.search(r"/(?:reels?|p|tv)/%s(?![\w-])" % re.escape(code), url or "")
    for app, token in tokens.items():
        try:
            if app == "mealie":
                rule = 'orgURL LIKE "%%/%s%%"' % code if code else 'orgURL = "%s"' % source.replace('"', "")
                q = urllib.parse.urlencode({"queryFilter": rule, "perPage": 50})
                _, d = api(app, token, "GET", "/api/recipes?" + q)
                found = [{"name": x["name"], "id": x["slug"]} for x in (d or {}).get("items", []) if not code or same(x.get("orgURL"))]
            else:
                found = []
                for url in dict.fromkeys([source] + ["https://www.instagram.com/%s/%s/" % (k, code) for k in ("p", "reel") if code]):
                    found += [x for x in tandoor_copies(token, url) if x["id"] not in [y["id"] for y in found]]
            out += [{"app": app, "name": x["name"], "id": x["id"]} for x in found]
        except (Expired, Busy):                          # not knowing is not the same as "you do not have it"
            raise
        except Problem:
            pass
    return out


def describe(copies):
    return ["%s (%s)" % (c["name"], TITLE[c["app"]]) for c in copies]


def split_input(text):
    """Text with several links -> one item per post, each with the caption pasted below it, if any"""
    text = (text or "").strip()
    cuts, end = [], 0
    for m in LINK.finditer(text):
        try:
            clean = post_url(m.group(0)) or m.group(0)
        except Problem:
            continue
        # A link inside a pasted caption belongs to that caption; one on its own line, or right after another link, starts a new post
        line = text[text.rfind("\n", 0, m.start()) + 1:m.start()]
        if not cuts or len(text[end:m.start()].strip()) < 80 or re.match(r"^[\s\d.)*•\-–]*$", line):
            cuts.append((m.start(), clean))
        end = m.end()
    items, seen = [], {}
    for i, (start, clean) in enumerate(cuts):
        part = text[start if i else 0:cuts[i + 1][0] if i + 1 < len(cuts) else len(text)].strip()
        key = clean.rstrip("/").rsplit("/", 1)[-1] if "/share/" not in clean else clean
        if key in seen:
            if len(part) > len(items[seen[key]]["text"]) + 80:
                items[seen[key]]["text"] = part
            continue
        seen[key] = len(items)
        items.append({"text": part, "source": clean})
    if len(items) > MAX_LINKS:
        raise Problem("That is %d links; at most %d at a time." % (len(items), MAX_LINKS))
    if len(items) == 1:
        items[0]["text"] = text
    return items or [{"text": text, "source": ""}]


def via_mealie(token, link):
    """Mealie fetches pages the way a browser does, which gets through where a plain request is turned away.
    It can only do that by creating a recipe, so that one is read and removed again. -> (caption, recipe or None, photo)"""
    _, slug = api("mealie", token, "POST", "/api/recipes/create/url", {"url": link, "includeTags": False}, timeout=120)
    path = "/api/recipes/" + urllib.parse.quote(slug)
    photo = b""
    try:
        _, d = api("mealie", token, "GET", path)
        if d.get("image"):
            code, _, data = call(LOCAL, "GET", APPS["mealie"] + "/api/media/recipes/%s/images/original.webp" % d["id"], timeout=20, limit=MAX_IMAGE)
            photo = data if code == 200 and sniff(data) else b""
    finally:
        api("mealie", token, "DELETE", path, ok=None)
    ingr = [x.get("display") or x.get("note") or "" for x in d.get("recipeIngredient") or []]
    steps = [x.get("text", "") for x in d.get("recipeInstructions") or []]
    caption = d.get("description") or ""
    if len(ingr) > 1 and steps:                          # an AI provider is set up in Mealie and has done the work already
        return caption, {"name": d.get("name", ""), "description": caption, "servings": str(d.get("recipeYield") or ""),
                         "ingredients": ingr, "steps": steps}, photo
    return caption, None, photo


def us_kitchen(r, us=True, check=True):
    """The ingredients written as amount, unit, food (note), and with us=True everything in cups, ounces and °F. Checks the servings against the calories."""
    out, unclear, total, known = [], [], 0, 0
    for ln in r["ingredients"]:
        if is_heading(ln):
            out.append(KITCHEN.words(ln) if us else ln)
            continue
        found = KITCHEN.rows(ln, us)
        if not found or not all(KITCHEN.clear(x) for x in found):
            out.append(KITCHEN.text(ln) if us else ln)
            unclear.append(ln)
            continue
        for x in found:
            total += x["kc"] or 0
            known += bool(x["kc"])
            line = KITCHEN.written(x)
            if line not in out:
                out.append(line)
    r["ingredients"] = out
    if unclear:
        r["doubts"].append("Not understood as amount, unit and food: %s." % "; ".join("'%s'" % x[:60] for x in unclear[:5]))
    if not us:
        return
    r["steps"] = [KITCHEN.text(x) for x in r["steps"]]
    r["description"] = "\n".join(KITCHEN.text(x) for x in r["description"].split("\n"))
    r["name"] = re.sub(r"\byoghurt", lambda m: "Yogurt" if m[0][0] == "Y" else "yogurt", r["name"], flags=re.I)
    if not check:
        return
    try:
        stated = float(r["nutrition"].get("calories") or 0)
    except ValueError:
        stated = 0
    if stated < 20 or known < 3:
        return
    n = re.match(r"\d+", r["servings"])
    portions = total / stated
    if not n:
        guess = max(1, round(portions))
        r["servings"] = "%d servings" % guess if guess > 1 else "1 serving"
        if guess > 1:
            r["description"] = (r["description"] + "\n" if r["description"] else "") + "About %d servings, estimated from the calories." % guess
            r["doubts"].append("The caption does not say how many servings this makes. %d is an estimate from the calories." % guess)
    elif int(n[0]) > 1 and 0.6 < portions < 1.5:
        r["doubts"].append("%g calories look like those of the whole recipe, not of one of %s servings." % (stated, n[0]))
    elif not 0.5 < portions / int(n[0]) < 2:
        r["doubts"].append("Calories and servings do not fit together: %g calories, %s servings, but the ingredients add up to about %d calories." % (stated, n[0], round(total, -1)))


def read_input(text, tokens, us=True):
    """Whatever was pasted (a link, a caption, or both) -> recipe for the editor, photo bytes"""
    text = (text or "").strip()
    if not text:
        raise Problem("Paste a link or a caption first.")
    m = LINK.search(text)
    rest = (text[:m.start()] + text[m.end():]).strip() if m else text
    source, photo, note, ready, photo_url = "", b"", "", None, ""
    if m:
        try:
            source, caption, photo_url = fetch_post(m.group(0))
        except Problem as e:
            if not rest and not LINK.fullmatch(text):
                raise
            source, caption = "", ""
            note = str(e)
            source = post_url(m.group(0)) or m.group(0)
        photo = fetch_photo(photo_url)
        if len(rest) < 80 and not caption and tokens.get("mealie"):
            try:
                caption, ready, photo = via_mealie(tokens["mealie"], source)
            except Expired:
                raise
            except Problem:
                pass                                     # its answer is only "something went wrong"
        if len(rest) < 80:
            rest = caption
        if not rest and not ready:
            raise Problem("Instagram did not give out the caption for this link%s. Copy the caption from the post and paste it below the link." % (" (%s)" % note.rstrip(".") if note else ""))
    r = parse_caption(rest)
    if ready:
        r.update(ready, leftover=[], extra=[], doubts=[])
    us_kitchen(r, us)
    r["source"], r["image"] = source, photo_url if photo else ""
    if r["author"] and "@" + r["author"] not in r["description"]:
        r["description"] = (r["description"] + "\n" if r["description"] else "") + "By @%s on Instagram." % r["author"]
    return r, photo


def check_recipe(r):
    """What the page or the editor sent back, reduced to what is expected"""
    def text(k, n):
        return tidy(str(r.get(k) or ""))[:n]

    def rows(k):
        v = r.get(k) or []
        v = v.split("\n") if isinstance(v, str) else v
        return [x for x in (tidy(str(i)).replace("\n", " ") for i in v[:400]) if x]
    out = {"name": text("name", 250), "description": text("description", 5000), "servings": text("servings", 100), "source": text("source", 500),
           "ingredients": rows("ingredients"), "steps": rows("steps"), "tags": [t[:60] for t in rows("tags")][:30],
           "nutrition": {}, "prep": 0, "cook": 0}
    if out["source"] and not re.match(r"https?://\S+$", out["source"]):
        out["source"] = ""
    for k in ("calories", "protein", "carbs", "fat", "fiber"):
        m = re.search(r"\d+(?:\.\d+)?", str((r.get("nutrition") or {}).get(k) or "").replace(",", ""))
        if m:
            out["nutrition"][k] = m.group(0)
    for k in ("prep", "cook"):
        m = re.search(r"\d{1,4}", str(r.get(k) or ""))
        out[k] = int(m.group(0)) if m else 0
    m = re.fullmatch(r"[1-5]", str(r.get("rating") or ""))
    out["rating"] = int(m[0]) if m else 0
    bad = problems(out)
    if bad:
        raise Problem(" ".join(bad).replace("found", "entered"))
    return out


SAVE = {"mealie": save_mealie, "tandoor": save_tandoor}


def save_all(tokens, targets, r, photo, replace=False):
    """One app failing does not stop the other. replace: overwrite the recipe that has the same source. -> list of results"""
    out = []
    for app in targets:
        res = {"app": app, "title": TITLE[app]}
        try:
            if app not in tokens:
                raise Problem("Not signed in to %s." % TITLE[app])
            RECENT.clear()
            old = saved_copies({app: tokens[app]}, r["source"]) if replace else []
            res["url"], res["warnings"] = SAVE[app](tokens[app], r, photo, old[0] if old else None)
            res["replaced"] = bool(old)
            RECENT.clear()
            if len(old) > 1:
                res["warnings"].append("there are %d copies from this link; only '%s' was replaced" % (len(old), old[0]["name"]))
        except Expired as e:
            res.update(error=str(e), expired=True)
        except Problem as e:
            res["error"] = str(e)
        out.append(res)
    return out


# ---------------------------------------------------------------------------
# KITCHEN  (an ingredient line -> amount, unit, food and note; metric -> US measures; British -> US names)
# Rules only, no network. Kept in one function, so its many short names stay out of the rest of the program.
# ---------------------------------------------------------------------------
def make_kitchen():
    FR = {c: unicodedata.numeric(c) for c in '¼½¾⅐⅑⅒⅓⅔⅕⅖⅗⅘⅙⅚⅛⅜⅝⅞'}
    N = '(?:\\d+\\s+\\d+\\s*[/⁄]\\s*\\d+|\\d+\\s*[/⁄]\\s*\\d+|\\d*\\s?[%s]|\\d+(?:[.,]\\d+)?)' % ''.join(FR)
    UN = {
        'g': 'g gr gram grams grammes', 'kg': 'kg kilo kilos kilogram kilograms', 'ml': 'ml milliliter milliliters millilitre millilitres',
        'l': 'l litre litres liter liters', 'tsp': 'tsp tsps teaspoon teaspoons', 'tbsp': 'tbsp tbsps tbs tablespoon tablespoons', 'cup': 'cup cups',
        'oz': 'oz ounce ounces', 'lb': 'lb lbs pound pounds', 'tin': 'tin tins', 'can': 'can cans', 'jar': 'jar jars',
        'packet': 'packet packets pack packs sachet sachets pkt', 'scoop': 'scoop scoops', 'handful': 'handful handfuls', 'slice': 'slice slices',
        'sheet': 'sheet sheets', 'clove': 'clove cloves', 'stalk': 'stalk stalks stick sticks', 'sprig': 'sprig sprigs', 'pinch': 'pinch pinches',
        'dash': 'dash dashes', 'splash': 'splash splashes', 'squeeze': 'squeeze squeezes', 'drizzle': 'drizzle drizzles', 'head': 'head heads',
        'block': 'block blocks', 'container': 'container containers tub tubs', 'bag': 'bag bags', 'shot': 'shot shots', 'strip': 'strip strips',
        'piece': 'piece pieces', 'serving': 'serving servings', 'drop': 'drop drops', 'cube': 'cube cubes', 'fillet': 'fillet fillets',
        'bunch': 'bunch bunches', 'rasher': 'rasher rashers', 'spray': 'spray sprays', 'sprinkle': 'sprinkle sprinkles', 'squirt': 'squirt squirts',}
    UK = {w: k for k, v in UN.items() for w in v.split()}
    SIZE = '(?:whole(?! (?:milk|wheat|grain|berr|cranb|oat|spelt))|extra[- ]large|large|medium(?:[- ]sized)?|small|big|heaped|heaping|level|generous|standard|tiny|good|thin|thick)'
    VAGUE = re.compile('^(?:(?:just )?(?:an? )?(?:very |generous |small |light |tiny |big |large |healthy |good |quick |little |couple of |few )*(?:pinch|dash|splash|squeeze|drizzle|sprinkle|touch|handful|squirt|spray|sprays|bit|amount|drop|half a squeeze|few|spoonful|another sprinkle|plenty)\\b|to taste|as desired|as needed|to (?:top|garnish|serve|finish|season)|for (?:topping|serving|garnish|dusting)|optional|of (?:your )?cho|juice (?:of|from)|zest of|your|(?:a )?half|another|on top|plenty|some|enough)', re.I)

    def num(s):
        s = s.strip()
        m = re.match('(\\d+)\\s+(\\d+)\\s*[/⁄]\\s*(\\d+)$', s)
        if m:
            return int(m[1]) + int(m[2]) / int(m[3])
        m = re.match('(\\d+)\\s*[/⁄]\\s*(\\d+)$', s)
        if m:
            return int(m[1]) / int(m[2])
        if s[-1] in FR:
            return int(s[:-1].strip() or 0) + FR[s[-1]]
        return float(s.replace(',', '.'))

    def sing(w):
        X = {'leaves': 'leaf', 'potatoes': 'potato', 'tomatoes': 'tomato', 'cookies': 'cookie', 'berries': 'berry', 'halves': 'half', 'loaves': 'loaf'}
        if w in X:
            return X[w]
        if len(w) <= 3 or not w.endswith('s') or w.endswith(('ss', 'us', 'is')):
            return w
        if w.endswith('ies'):
            return w[:-3] + 'y'
        if w.endswith(('ches', 'shes', 'xes')):
            return w[:-2]
        return w[:-1]

    def words(s):
        return [sing(w) for w in re.findall('[a-z]+', unicodedata.normalize('NFKD', s.lower()))]

    def paren(s):
        """take out (...) incl. nested -> rest, [inside]"""
        out, ins, d, cur = ([], [], 0, '')
        for c in s:
            if c == '(':
                if d:
                    cur += c
                d += 1
            elif c == ')':
                if d:
                    d -= 1
                if d:
                    cur += c
                elif cur:
                    ins.append(cur.strip())
                    cur = ''
                    out.append(' ')
            elif d:
                cur += c
            else:
                out.append(c)
        if cur:
            ins.append(cur.strip())
        return (re.sub('\\s+([,;])', '\\1', ' '.join(''.join(out).split())), ins)
    AMT = re.compile('^(?:~|approx\\.?|about|around|roughly)?\\s*(%s)(?:\\s*(?:-|–|to)\\s*(%s))?\\s*(?:x\\s+(?=\\d))?' % (N, N), re.I)

    def lead(s):
        """leading amount and unit -> qty, hi, unit, sizes, rest | None"""
        m = AMT.match(s)
        if not m or re.match('\\s*%', s[m.end():]) or re.match('-(?:cal|ingredient|minute)', s[m.end():], re.I):
            return None
        q, hi, rest = (num(m[1]), num(m[2]) if m[2] else None, s[m.end():].strip())
        size = []
        while True:
            k = re.match(SIZE + '\\b[- ]*', rest, re.I)
            if not k or not rest[k.end():].strip():
                break
            w = rest[:k.end()].strip().lower()
            if w != 'whole':
                size.append(w)
            rest = rest[k.end():].strip()
        unit = ''
        k = re.match('([A-Za-z]+)\\.?(?=\\s|$|/|,)', rest)
        if k and k[1].lower() in UK and (not re.match('\\s*of\\s*$', rest[k.end():])):
            unit = UK[k[1].lower()]
            rest = rest[k.end():]
            k = re.match('/([A-Za-z]+)\\b', rest)
            if k and k[1].lower() in UK:
                rest = rest[k.end():]
            rest = re.sub('^\\s*of\\b\\s*', '', rest).strip()
            k = re.match(SIZE + '\\s+(?=\\w)', rest, re.I)
            while k:
                if k[0].strip().lower() != 'whole':
                    size.append(k[0].strip().lower())
                rest = rest[k.end():]
                k = re.match(SIZE + '\\s+(?=\\w)', rest, re.I)
        return (q, hi, unit, size, rest.strip())

    def split(line):
        src = ' '.join(line.replace('⁄', '/').split())
        opt = False
        src = re.sub('^(?:(\\d+)\\s*(?:x|×)\\s*)?(\\d+(?:\\.\\d+)?\\s?-?(?:g|ml|oz|ounce))\\s+(tin|can|jar|packet|pack|container|tub|block|bag)s?\\s+(?:of\\s+)?(?=\\w)([^(]+)', lambda k: '%s %s %s (%s) ' % (k[1] or 1, k[3], k[4].strip(), k[2]), src, flags=re.I).strip()
        m = re.match('optional\\s*[:\\-–—]?\\s*', src, re.I)
        if m and len(src) > m.end() + 2 and (not src.lower().startswith('optional (')):
            src = src[m.end():]
            opt = True
        src = re.sub('^((?:%s)[ -]?inch(?:es)?\\s+(?:piece|knob|stick|cube|chunk)s?)\\s+(?:of\\s+)?([^,(]+)' % N, lambda k: '%s (%s) ' % (k[2].strip(), k[1]), src, flags=re.I).strip()
        U = '(?:cups?|tablespoons?|tbsps?|teaspoons?|tsps?)'
        src = re.sub('^((?:%s)\\s*%s)\\s+(?:plus|\\+|and)\\s+((?:%s)\\s*%s)\\s+(?:of\\s+)?([^,(]+)' % (N, U, N, U), lambda k: '%s %s (plus %s) ' % (k[1], k[3].strip(), k[2]), src, flags=re.I).strip()
        src = re.sub('^((?:%s)\\s*(?:g|kg|ml|l|oz|lbs?|cups?|tbsp|tsp))\\s*/\\s*((?:%s)\\s*(?:g|kg|ml|l|fl oz|oz|lbs?|cups?|tbsp|tsp))\\s+([a-zA-Z][^(]*)' % (N, N), lambda k: '%s %s (%s) ' % (k[1], k[3].strip(), k[2]), src, flags=re.I).strip()
        s, ins = paren(src)
        notes = []
        m = re.match('^(.+?)\\s+(?:—|–|-)\\s+(.+)$', s) or re.match('^(.+?)\\s*(?:—)\\s*(.+)$', s)
        name = after = ''
        L = lead(s)
        if m and (not L):
            name, after = (m[1].strip(), m[2].strip(' .'))
            L = lead(after)
            if L:
                rest = L[4]
            else:
                v = re.match('^(?:(?:an? )?(?:small |tiny |light )?)(pinch|dash|splash|squeeze|drizzle|handful)$', after, re.I)
                return fin(0, None, '', [], name, [after] + ins, opt, src)
            q, hi, u, size = L[:4]
            if rest and set(words(rest)) <= set(words(name)):
                rest = ''
            return fin(q, hi, u, size, name, ([rest] if rest else []) + ins, opt, src)
        if L:
            q, hi, u, size, rest = L
            k = re.match('^(.+?)\\s+(?:—|–|-)\\s+(.+)$', rest)
            if k:
                rest = k[1]
                notes.append(k[2])
            return fin(q, hi, u, size, rest, notes + ins, opt, src)
        m = re.match('^(?:an?\\s+)?((?:small|big|large|generous|good|light|tiny)\\s+)?(pinch|dash|splash|squeeze|handful|drizzle|spray|sprinkle|knob)\\s+of\\s+(.+)$', s, re.I) or re.match('^()(pinch|dash)\\s+(.+)$', s, re.I)
        if m:
            return fin(0, None, '', [], m[3], [((m[1] or '') + m[2]).strip().lower()] + ins, opt, src)
        m = re.match('^(half|quarter)\\s+(?:an?\\s+|of\\s+an?\\s+)(.+)$', s, re.I)
        if m:
            return fin(0.5 if m[1].lower() == 'half' else 0.25, None, '', [], m[2], ins, opt, src)
        return fin(0, None, '', [], s, ins, opt, src)
    LOOSE = re.compile('^(?:an?\\s+)?((?:(?:very|tiny|small|little|light|big|large|generous|good|healthy|quick)\\s+)*)(pinch|dash|splash|squeeze|drizzle|handful|sprinkle|squirt)\\b(?! of\\b)[\\s/]*', re.I)

    def loose(x):
        """'salt (a small pinch)' has an amount as well: 1 pinch"""
        if x['q'] or x['u']:
            return x
        parts = re.split(',\\s*(?![^()]*\\))', x['n'])
        for k, p in enumerate(parts):
            m = LOOSE.match(p)
            if m and (not re.search('spray', x['f'])):
                left = ' '.join((t for t in ((m[1] or '').strip().lower(), p[m.end():].strip()) if t))
                parts[k:k + 1] = [left] if left else []
                x.update(q=1.0, u=m[2].lower(), n=', '.join(parts))
                break
        else:
            m = re.match('^(lemon|lime|orange) zest$', x['f'], re.I)
            z = re.match('^(?:zest )?(?:from|of) (%s)(?: an?)? (?:lemon|lime|orange)s?\\b,?\\s*' % N, x['n'], re.I)
            if m and z:
                x.update(q=num(z[1]), f=m[1].lower(), n=', '.join((t for t in ('zest of', x['n'][z.end():]) if t)))
        return x

    def fin(q, hi, u, size, food, notes, opt, src):
        food = food.strip(' ,;.:')
        pre = []
        m = re.match('^(juice(?: and zest)?|zest(?: and juice)?) of (?:%s |an? )?(.+)$' % N, food, re.I)
        if m:
            k = re.match('^(?:juice|zest)[^\\d%s]*of (%s)' % (''.join(FR), N), food, re.I)
            if not q and k:
                q = num(k[1])
            pre.append(m[1].lower() + ' of')
            food = m[2]
        w = food.split()
        if q and len(w) > 1 and (not u):
            a = sing(w[0].lower())
            r = words(' '.join(w[1:]))
            if a in r and w[0][0].islower() and (w[1][0].isupper() or len(r) == 1):
                food = ' '.join(w[1:])
        if u and q and (len(w) > 1) and (UK.get(w[-1].lower()) == u):
            food = ' '.join(w[:-1])
        k = re.match(SIZE + '\\s+(?=\\w)', food, re.I)
        while k and k[0].strip().lower() not in ('whole',) and food[k.end():]:
            size = size + [k[0].strip().lower()] if k[0].strip().lower() not in size else size
            food = food[k.end():]
            k = re.match(SIZE + '\\s+(?=\\w)', food, re.I)
        m = re.match('^((?:raw |lean )?(?:boneless|skinless)(?:(?:\\s*,\\s*|\\s+(?:and |& )?)(?:boneless|skinless))*)\\s*,?\\s+(?=\\w)', food, re.I)
        if m:
            pre.append(re.sub('\\s*,\\s*', ' and ', m[1].lower()))
            food = food[m.end():]
        if ', ' in food:
            food, _, x = food.partition(', ')
            pre.append(x)
        m = re.match('^(.*\\w)\\s+(to taste|to garnish|to serve|to top|for serving|for topping|as needed|plus extra.*)$', food, re.I)
        if m:
            food = m[1]
            pre.append(m[2].lower())
        fw = set(words(food))
        n = []
        for x in size:
            n.append(x)
        if hi:
            n.append('%g-%g' % (q, hi))
        for x in pre + notes:
            x = re.sub('(?:^|(?<=, ))/ ?(?=\\S)', '', x.strip(' ,;.')).strip(' /')
            if not x:
                continue
            parts = [p.strip() for p in x.split(';')]
            for p in parts:
                p = re.sub('^(?:approx\\.?|about|~)\\s*', lambda k: '~' if re.match('\\s*\\d|\\s*[½¼¾⅓⅔]', p[k.end():]) else k[0], p, flags=re.I).replace('~ ', '~')
                if words(p) and set(words(p)) <= fw and (not re.search('\\d', p)):
                    continue
                if p.lower() in (y.lower() for y in n):
                    continue
                n.append(p)
        if opt and (not any(('optional' in x.lower() for x in n))):
            n.append('optional')
        return {'q': round(q or 0, 3), 'u': u, 'f': food.strip(' ,;'), 'n': ', '.join(n)}
    PREP = '(?:(?:finely|freshly|thinly|roughly|coarsely|pre-?|un)?-?\\s*(?:diced|grated|chopped|shredded|sliced|cooked|uncooked|mashed|melted|crumbled|crushed|minced|peeled|drained|roasted|toasted|scrambled|shaved|desiccated|boiled|baked|packed|raw|fresh|ripe|dry|dried|defrosted|unsweetened|warm|hot|boiling|softened|cold|soaked|pitted|deveined)|very|hard-boiled|finely|whole|natural|plain|pure|generous)'
    KEEP = ('unsweetened applesauce', 'unsweetened coconut', 'unsweetened shredded', 'unsweetened chocolate', 'whole milk', 'whole chicken', 'whole wheat', 'whole grain', 'whole cranberr', 'whole berry', 'diced tomato', 'chopped tomato', 'crushed tomato', 'crushed pineapple', 'dry white', 'dry red', 'dry sherry', 'dry mustard', 'dry yeast', 'dry milk', 'hot pepper', 'hot dog', 'hot chil', 'hot italian', 'baked beans', 'cooked ham', 'roasted red', 'roasted peanut', 'fresh mozz', 'grated parmesan cheese blend', 'hot sauce', 'dried mixed herbs', 'crushed tomatoes', 'chopped tomatoes', 'desiccated coconut', 'sun-dried', 'sundried', 'sun dried', 'ground', 'dry roasted', 'crushed red', 'whole wheat', 'fresh lemon', 'wholegrain', 'dried cranberries', 'raw honey', 'dried parsley', 'mixed dried')

    def lists(line):
        """'Salt, pepper & garlic — to taste' / 'Seasonings — Salt, pepper, paprika (to taste)' -> one line each"""
        s = ' '.join(line.split())
        e = re.match('^(.{1,20}?)\\s+(?:each)(?:\\s+of)?\\s*:?\\s+(.+)$', s, re.I)
        if e and re.match('^[\\d½¼¾⅓⅔⅛]|^(?:a )?(?:pinch|dash)\\b', e[1], re.I) and ('(' not in s):
            parts = [x for x in re.split('\\s*,\\s*(?:and |& )?|\\s+(?:&|\\+|and)\\s+', e[2]) if x]
            if len(parts) > 1:
                return ['%s %s' % (e[1], x) for x in parts]
        m = re.match('^(?:optional )?(?:seasonings?|spices|toppings?)(?:\\s*\\(.*?\\))?\\s*(?:—|–|-|:)\\s*(.+)$', s, re.I)
        body, tail = (s, '')
        if m:
            body = m[1]
        elif re.match('^\\d|^[½¼¾⅓⅔⅛]', s):
            return [line]
        p = re.search('\\(([^()]*)\\)\\s*$', body)
        par = ''
        if p:
            par = p[1]
            body = body[:p.start()].strip()
        k = re.match('^(.*?)\\s*(?:—|–| - |,|:)?\\s*\\b(to taste.*|optional.*|to season.*|for seasoning.*|to garnish|to serve)$', body, re.I)
        if k:
            body, tail = (k[1], k[2])
        body = re.sub('\\s*(?:—|–|:)\\s*$', '', body).strip(' ,')
        body = re.sub(',?\\s*\\betc\\.?$', '', body)
        parts = [x.strip() for x in re.split('\\s*,\\s*(?:and |& |plus )?|\\s+(?:&|\\+|and)\\s+', body) if x.strip()]
        spice = 'salt|pepper|paprika|garlic|oregano|cumin|herbs|thyme|chilli|chili|onion powder|cinnamon|seasoning|vanilla|sweetener|flakes'
        if len(parts) > 1 and all((re.search(spice, x, re.I) and len(x.split()) <= 4 for x in parts)):
            return [x + ' — ' + (', '.join((y for y in [tail, par] if y)) or 'to taste') for x in parts]
        if m and len(parts) == 1 and re.search(spice, parts[0], re.I):
            return [parts[0] + ' — ' + (', '.join((y for y in [tail, par] if y)) or 'to taste')]
        return [line]

    def food(s):
        """split() result -> preparation words moved from the food to the note"""
        f = s['f'].lower().replace('’', "'")
        pre = []
        f = f.replace('yoghurt', 'yogurt').replace('fibre', 'fiber')
        f = re.sub('^(?:optional|extra(?!-)) (?=\\w)', '', f)
        f = re.sub('^(?:freshly )?ground (black|white) pepper$', '\\1 pepper', f)
        while True:
            if any((f.startswith(k) for k in KEEP)):
                break
            m = re.match(PREP + '(?:,)?(?:\\s+and)?\\s+(?=\\w)', f)
            if not m:
                break
            pre.append(m[0].strip(' ,'))
            f = f[m.end():]
        return (f.strip(), pre)
    NAMES = {
        'beef mince': 'ground beef', 'minced beef': 'ground beef', 'lean beef mince': 'lean ground beef', 'pork mince': 'ground pork',
        'turkey mince': 'ground turkey', 'chicken mince': 'ground chicken', 'lamb mince': 'ground lamb', 'double cream': 'heavy cream',
        'whipping cream': 'heavy cream', 'red chilli': 'red chili pepper', 'green chilli': 'green chili pepper', 'bicarbonate of soda': 'baking soda',
        'strong white bread flour': 'bread flour', 'soured cream': 'sour cream', 'red kidney beans': 'kidney beans', 'chickpeas/garbanzo beans': 'chickpeas',
        'celery stick': 'celery', 'celery sticks': 'celery', 'spg seasoning': 'SPG seasoning', 'unflavoured yogurt': 'yogurt', 'unflavored yogurt': 'yogurt',
        'chicken thigh': 'chicken thighs', 'honey or sugar free maple syrup': 'honey or maple syrup', 'maple syrup or honey': 'honey or maple syrup',
        'butternut squash': 'butternut squash', 'frozen southern-style hash browns': 'southern-style frozen hash browns', 'tangerine': 'tangerine',
        'apples': 'apple', 'bananas': 'banana', 'egg': 'egg', 'eggs': 'egg', 'cucumbers': 'cucumber', 'carrots': 'carrot', 'onions': 'onion',
        'lemons': 'lemon', 'limes': 'lime', 'oranges': 'orange', 'tangerines': 'tangerine', 'dates': 'dates', 'date': 'dates', 'potatoes': 'potato',
        'sweet potatoes': 'sweet potato', 'pecans': 'pecans', 'pecan': 'pecans', 'tomatoes': 'tomato', 'red onions': 'red onion', 'figs': 'figs',
        'all purpose flour': 'all-purpose flour', 'plain flour': 'all-purpose flour', 'flour': 'all-purpose flour', 'self raising flour': 'self-rising flour',
        'self-raising flour': 'self-rising flour', 'courgette': 'zucchini', 'courgettes': 'zucchini', 'aubergine': 'eggplant',
        'eggplant/aubergine': 'eggplant', 'rocket': 'arugula', 'coriander': 'cilantro', 'prawns': 'shrimp', 'swede': 'rutabaga', 'spring onion': 'green onion',
        'spring onions': 'green onion', 'green onions': 'green onion', 'spring onions / green onions': 'green onion',
        'spring onions/green onions': 'green onion', 'capsicum': 'bell pepper', 'peppers': 'bell pepper', 'pepper/ capsicums': 'bell pepper',
        'mixed peppers': 'bell pepper', 'red pepper': 'red bell pepper', 'red peppers': 'red bell pepper', 'red bell peppers': 'red bell pepper',
        'green pepper': 'green bell pepper', 'pepper': 'black pepper', 'ground pepper': 'black pepper', 'cayenne': 'cayenne pepper',
        'ground cinnamon': 'cinnamon', 'ground cumin': 'cumin', 'ground ginger': 'ground ginger', 'turmeric powder': 'turmeric', 'paprika powder': 'paprika',
        'chilli powder': 'chili powder', 'chilli flakes': 'red pepper flakes', 'chili flakes': 'red pepper flakes', 'chilli': 'chili pepper',
        'chilli oil': 'chili oil', 'chili crisp oil': 'chili crisp', 'chilli flakes or cayenne': 'red pepper flakes or cayenne', 'chilli sauce': 'chili sauce',
        'garlic clove': 'garlic', 'garlic cloves': 'garlic', 'lazy garlic': 'minced garlic', 'easy garlic': 'minced garlic',
        'garlic granules': 'granulated garlic', 'corn kernels': 'corn', 'sweetcorn': 'corn', 'cornflour': 'cornstarch',
        'potato starch or cornflour / cornstarch': 'potato starch or cornstarch', 'icing sugar': 'powdered sugar', 'powdered gelatine': 'gelatin powder',
        'digestives or nice biscuits': 'digestive biscuits or graham crackers', 'mixed herbs': 'dried mixed herbs', 'mixed dried herbs': 'dried mixed herbs',
        'baby tomatoes': 'cherry tomatoes', 'cherry tomato': 'cherry tomatoes', 'sundried tomatoes': 'sun-dried tomatoes',
        'sun dried tomatoes': 'sun-dried tomatoes', 'chopped tomatoes': 'diced tomatoes',
        'italian crushed tomatoes with herbs': 'canned crushed tomatoes with herbs', 'passata': 'tomato passata', 'passata / tomato sauce': 'tomato passata',
        'reduced salt tomato sauce': 'low-sodium tomato sauce', 'parm': 'parmesan', 'parmesan cheese': 'parmesan', 'parmigiano reggiano': 'parmesan',
        'mozzarella cheese': 'mozzarella', 'feta cheese': 'feta', 'feta/cheese': 'feta', 'cheddar cheese': 'cheddar', 'sharp cheddar cheese': 'sharp cheddar',
        'camembert': 'camembert', 'dill pickles': 'dill pickles', 'gherkins': 'pickles', 'gherkins/pickles': 'pickles', 'pickle juice': 'pickle brine',
        'vanilla': 'vanilla extract', 'vanilla essence': 'vanilla extract', 'cocoa powder': 'unsweetened cocoa powder',
        'baking cocoa': 'unsweetened cocoa powder', 'cocoa or cacao powder': 'unsweetened cocoa powder', 'cacao powder': 'cacao powder',
        'baking chocolate/cocoa': 'baking chocolate', 'milled chia seeds': 'chia seeds', 'ground flax': 'ground flaxseed', 'flaxseed': 'ground flaxseed',
        'porridge oats': 'rolled oats', 'oats': 'rolled oats', 'rolled or instant oats': 'rolled or instant oats', 'choc chips': 'chocolate chips',
        'choc baking chips': 'chocolate chips', 'sugar free choc chips': 'sugar-free chocolate chips',
        'sugar free chocolate chips': 'sugar-free chocolate chips', 'semi sweet chocolate chips': 'semisweet chocolate chips',
        'low sugar milk chocolate chips': 'low-sugar milk chocolate chips', 'choc protein powder': 'chocolate protein powder',
        'chocolate whey protein powder': 'chocolate protein powder', 'vanilla whey protein powder': 'vanilla protein powder',
        'pbfit powder': 'peanut butter powder', 'powdered peanut butter': 'peanut butter powder', 'smooth peanut butter': 'peanut butter',
        'creamy peanut butter': 'peanut butter', 'almonds': 'almonds', 'almond': 'almonds', 'tortilla wrap': 'tortilla', 'tortilla wraps': 'tortilla',
        'wrap': 'tortilla', 'wraps': 'tortilla', 'mini wrap': 'mini tortilla', 'low cal tortilla': 'low-calorie tortilla',
        'low-carb tortillas': 'low-carb tortilla', 'wrap/flatbread or pita': 'tortilla or flatbread', 'rice paper sheets': 'rice paper',
        'rice paper roll': 'rice paper', 'egg whites': 'egg whites', 'egg white': 'egg whites', 'liquid egg whites': 'liquid egg whites',
        'stevia sweetener': 'stevia', 'stevia drops': 'liquid stevia', 'monkfruit sweetener': 'monk fruit sweetener',
        'powdered monk fruit sweetener': 'powdered monk fruit sweetener', 'powdered monkfruit sweetener': 'powdered monk fruit sweetener',
        'powdered monk fruit blend': 'powdered monk fruit sweetener', 'monk fruit drops': 'liquid monk fruit sweetener', 'allulose sweetener': 'allulose',
        'granular sweetener': 'sweetener', 'zero cal sweetener': 'sweetener', '0-cal sweetener': 'sweetener', 'sweetener of choice': 'sweetener',
        'liquid or powdered sweetener': 'sweetener', 'sugar free maple syrup': 'sugar-free maple syrup', 'zero sugar maple syrup': 'sugar-free maple syrup',
        'zero-calorie maple syrup': 'sugar-free maple syrup', 'sugar free caramel topping': 'sugar-free caramel sauce',
        'sugar-free caramel topping': 'sugar-free caramel sauce', 'sugar free jelly powder': 'sugar-free Jell-O mix',
        'sugar-free jelly/jello gelatin': 'sugar-free Jell-O mix', 'oil spray': 'cooking spray', 'spray oil': 'cooking spray',
        '0-calorie cooking spray': 'cooking spray', 'zero-calorie cooking spray': 'cooking spray', 'virgin olive oil': 'extra-virgin olive oil',
        'oil': 'cooking oil', 'light mayonnaise': 'light mayo', 'low fat mayo': 'light mayo', 'wholegrain mustard': 'whole-grain mustard',
        'veggie bouillon seasoning': 'vegetable bouillon powder', 'bacon medallions': 'canadian bacon', 'bacon medallions / canadian bacon': 'canadian bacon',
        'bacon medallion': 'canadian bacon', 'lean ham': 'ham', 'chicken breasts': 'chicken breast', 'skinless chicken breast': 'chicken breast',
        'lean chicken breast mince / ground chicken': 'ground chicken', '5% beef mince': 'lean ground beef', '5% lean beef mince': 'lean ground beef',
        '5% lean cooked mince': 'lean ground beef', '95% lean ground beef mince / approx. 1.3 lb': 'lean ground beef',
        'extra-lean ground beef': 'lean ground beef', 'lean ground turkey': 'ground turkey', 'lamb or beef mince': 'ground lamb or beef',
        'salmon fillet': 'salmon', 'salmon fillets': 'salmon', 'salmon filet': 'salmon', 'prosciutto crudo': 'prosciutto', 'crab meat': 'crab meat',
        'pepperoni slices': 'pepperoni', 'tuna': 'tuna', 'tuna in spring water': 'tuna', 'tuna in spring water/own juice': 'tuna',
        'tuna in springwater': 'tuna', 'tuna in water': 'tuna', 'risoni / orzo': 'orzo', 'orzo pasta': 'orzo', 'macaroni pasta': 'macaroni',
        'protein pasta elbows': 'protein elbow pasta', 'bowtie pasta': 'bow-tie pasta', 'potato gnocchi': 'gnocchi', 'sourdough bread': 'sourdough bread',
        'berries + sugar free maple syrup': 'berries and sugar-free maple syrup', 'arboria rice': 'arborio rice', 'date': 'dates',
        'head of cabbage': 'cabbage', 'head of cauliflower': 'cauliflower', 'broccoli florets': 'broccoli', 'basil leaves': 'basil',
        'desiccated coconut': 'shredded coconut', 'coconut shavings': 'shredded coconut', 'shelled walnuts': 'walnuts', 'mini round potatoes': 'baby potatoes',
        'runner beans': 'green beans', 'canned peaches or fresh peaches': 'canned peaches', 'plum tomatoes': 'plum tomatoes',
        'cherry or plum tomatoes': 'cherry tomatoes', 'plum or cherry tomatoes': 'cherry tomatoes', 'biscoff biscuit': 'Biscoff cookie',
        'biscoff spread': 'Biscoff spread', 'caster sugar': 'sugar', 'single cream': 'light cream', 'light coconut milk': 'light coconut milk',
        'lite coconut milk': 'light coconut milk', 'semi-skimmed milk': '2% milk', 'light milk': 'low-fat milk', 'milk of choice': 'milk',
        'touch of salt': 'salt', 'flaky salt': 'flaky sea salt', 'fleur de sel / fancy salt / rock salt lol': 'flaky sea salt', 'pink salt': 'salt',
        'pink himalayan salt': 'salt', 'coffee': 'coffee', 'instant espresso': 'instant espresso powder', 'seasoning of choice': 'seasoning of choice',
        'seasonings of choice': 'seasoning of choice', 'seasonings': 'seasoning of choice', "seasoning's of your choice": 'seasoning of choice',
        'any seasonings you want': 'seasoning of choice', 'spices': 'seasoning of choice', 'spices of choice': 'seasoning of choice',
        'topping of choice': 'topping of choice', 'toppings': 'topping of choice', 'fruit of choice': 'fruit of choice', 'berry of choice': 'berries',
        'fruit or berries of choice': 'fruit of choice', 'dash ground cinnamon': 'cinnamon', 'bbq seasoning packet': 'BBQ seasoning',
        'bbq seasoning': 'BBQ seasoning', 'bbq sauce': 'BBQ sauce', 'fajita seasoning packet': 'fajita seasoning',
        'peri-peri seasoning packet': 'peri-peri seasoning', 'taco recipe base seasoning': 'taco seasoning', 'ice': 'ice cubes',
        'squeeze of lemon': 'lemon juice', 'tabasco': 'hot sauce', 'butternut squash': 'butternut squash', 'canned pumpkin puree': 'pumpkin puree',
        'canned pumpkin': 'pumpkin puree', 'pumpkin purée': 'pumpkin puree',
        'strawberries & mini dark chocolate chips': 'strawberries and mini dark chocolate chips', 'rapeseed oil': 'canola oil',
        'black/white sesame seeds': 'sesame seeds', 'sesame seed': 'sesame seeds', 'cheese slice': 'cheese',
        'reduced fat american plastic cheese': 'reduced-fat american cheese', 'eat lean shredded cheese': 'low-fat shredded cheese',
        'low fat grated cheese': 'low-fat shredded cheese', 'reduced-fat cheese': 'reduced-fat shredded cheese', 'light shredded cheddar': 'light cheddar',
        'reduced-fat sharp cheddar cheese': 'reduced-fat sharp cheddar', 'reduced-fat extra mature / extra sharp cheddar': 'reduced-fat sharp cheddar',
        'reduced-fat mozzarella cheese': 'light mozzarella', 'low fat mozzarella': 'light mozzarella', 'low-moisture light mozzarella': 'light mozzarella',
        'fat-free mozzarella': 'fat-free mozzarella', 'dark chocolate / 70%+': 'dark chocolate', '70%+ dark chocolate': 'dark chocolate',
        'milk/dark chocolate': 'dark or milk chocolate', 'green grapes': 'grapes', 'whole dry oats': 'rolled oats', 'white cheddar cheese': 'white cheddar',
        'greek yogurt': 'greek yogurt', 'cocoa': 'unsweetened cocoa powder', 'dairy milk': 'milk', 'lettuce': 'lettuce', 'raw honey': 'honey',
        'cooking oil': 'cooking oil', 'salted butter': 'salted butter', 'nori': 'nori', 'frozen berries': 'frozen mixed berries',
        'frozen summer berries': 'frozen mixed berries', 'mixed berries': 'mixed berries', 'frozen bananas': 'frozen banana',
        'avocado oil or cooking oil of choice': 'avocado oil', 'flavoring extract': 'flavoring extract', 'tomato': 'tomato', 'broccoli': 'broccoli',
        'reduced fat puff pastry': 'reduced-fat puff pastry', 'reduced fat green pesto': 'reduced-fat green pesto',}
    N0 = 'nonfat greek yogurt'

    def canon(f):
        n = ''
        f = f.strip()
        if f in NAMES:
            return (NAMES[f], n)
        if 'greek yogurt' in f:
            if re.search('high[- ]protein', f):
                return ('high-protein greek yogurt', '' if 'vanilla' not in f else 'plain or vanilla')
            if re.search('vanilla', f):
                return ('vanilla greek yogurt', '')
            if re.search('\\b0%|fat[- ]free|non-?fat', f):
                return (N0, '')
            if re.search('low[- ]fat|\\blight\\b', f):
                return ('low-fat greek yogurt', '')
            if '5%' in f:
                return ('full-fat greek yogurt', '5% fat')
            return ('greek yogurt', '')
        if 'cottage cheese' in f:
            if re.search('high[- ]protein', f):
                return ('high-protein cottage cheese', '')
            if re.search('\\b0%|fat[- ]free', f):
                return ('fat-free cottage cheese', '')
            if re.search('low[- ]fat|1%', f):
                return ('low-fat cottage cheese', '')
            return ('cottage cheese', '')
        if re.search('^(?:light|low[- ]fat|reduced[- ]fat|1/3 less fat|philadelphia light) ?cream cheese$', f):
            return ('light cream cheese', '')
        if f in ('vanilla protein yogurt', 'protein yogurt'):
            return (f, '')
        return (f, n)
    D = [
        ('chickpeas', 165), ('almond flour', 100), ('almond meal', 100), ('oat flour', 100), ('flour', 125), ('protein powder', 0),
        ('peanut butter powder', 112), ('cocoa', 85), ('cacao', 85), ('yogurt', 240), ('cottage cheese', 225), ('cream cheese', 240), ('sour cream', 230),
        ('light cream', 240), ('honey', 340), ('syrup', 320), ('peanut butter', 256), ('tahini', 240), ('oats', 90), ('chia', 165), ('flaxseed', 110),
        ('powdered sugar', 120), ('powdered monk', 130), ('monk fruit', 200), ('allulose', 200), ('erythritol', 200), ('sweetener', 200), ('sugar', 200),
        ('cornstarch', 128), ('starch', 128), ('baking powder', 200), ('baking soda', 240), ('mayo', 235), ('mustard', 245), ('ketchup', 245),
        ('applesauce', 245), ('pumpkin puree', 245), ('pumpkin seeds', 130), ('chocolate chips', 170), ('sesame seeds', 145), ('walnut', 117), ('pecan', 110),
        ('almond milk', 240), ('almond', 140), ('hazelnut', 135), ('peanuts', 145), ('mixed nuts', 140), ('cranberries', 120), ('shredded coconut', 80),
        ('coconut milk', 240), ('coconut oil', 218), ('oil', 216), ('salted butter', 227), ('milk', 240), ('stock', 240), ('broth', 240), ('espresso', 240),
        ('coke', 240), ('bbq sauce', 270), ('pesto', 240), ('peri-peri sauce', 250), ('pizza sauce', 250), ('marinara', 250), ('passata', 245),
        ('tomato sauce', 245), ('tomato paste', 262), ('caramel', 300), ('jam', 320), ('spread', 256), ('nutritional yeast', 70), ('psyllium', 80),
        ('gelatin powder', 150), ('breadcrumbs', 60), ('soy sauce', 255), ('garlic paste', 240), ('minced garlic', 240), ('blueberr', 148), ('raspberr', 123),
        ('strawberr', 150), ('berries', 140), ('cherries', 150), ('spinach', 30), ('arugula', 20), ('peas', 140), ('corn', 160), ('rice paper', 0),
        ('egg whites', 243), ('sriracha', 250), ('burger sauce', 240), ('hot sauce', 240), ('worcestershire', 275), ('stevia', 200), ('balsamic', 300),
        ('edamame', 155), ('seasoning', 130), ('granola', 110), ('instant coffee', 48), ('jalape', 90), ('capers', 140), ('pickle', 150), ('salt', 280),
        ('cinnamon', 125), ('vanilla extract', 208), ('lemon juice', 240), ('lime juice', 240), ('vinegar', 240),]

    def dens(f):
        f = f.lower().replace('greek high', 'greek')
        if f in ('water', 'hot water'):
            return 240
        if f == 'butter':
            return 227
        if re.search('rice paper|jell-o|cake|butternut|watermelon|bread|peanut butter cup', f):
            return 0
        for k, d in D:
            if k in f:
                return d
        return 0

    def near(x, opts):
        return min(opts, key=lambda o: abs(o - x))
    CUPF = [0, 0.25, 1 / 3, 0.5, 2 / 3, 0.75, 1]

    def cups(c):
        """amount in cups -> (qty, unit)"""
        if c >= 0.23:
            w = int(c)
            q = w + near(c - w, CUPF)
            t = c * 16
            if c < 1 and abs(q - c) / c > 0.15:
                return (round(t * 2) / 2, 'tbsp')
            return (round(q, 3), 'cup')
        t = c * 16
        if t >= 0.9:
            return (max(1, round(t * 2) / 2), 'tbsp')
        s = t * 3
        return (near(s, [0.125, 0.25, 0.5, 0.75, 1, 1.5, 2, 2.5]), 'tsp')

    def ounces(g):
        """grams -> ounces or pounds"""
        oz = g / 28.35
        if oz >= 15.5:
            lb = oz / 16
            q = round(lb * 4) / 4
            if abs(q - lb) / lb <= 0.03:
                return (q, 'lb')
            if oz > 30:
                return (round(lb * 4) / 4, 'lb')
            return (float(round(oz)), 'oz')
        if oz >= 6:
            return (round(oz * 2) / 2, 'oz')
        if oz >= 1:
            return (near(oz, [i / 4 for i in range(4, 26)]), 'oz')
        return (round(near(oz, [0.125, 0.25, 1 / 3, 0.5, 2 / 3, 0.75, 1]), 3), 'oz')

    def tidyq(q, u):
        """an odd decimal from a caption -> something a measuring cup has"""
        if u == 'cup':
            w = int(q)
            return round(w + near(q - w, CUPF), 3) if q >= 0.23 else q
        if u == 'tbsp':
            return max(0.5, round(q * 2) / 2)
        if u == 'tsp':
            return near(q, [i / 8 for i in (1, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 28, 32, 36, 40)]) if q < 5 else round(q)
        if u == 'lb':
            a, b = ounces(q * 453.6)
            return (a, b)
        return q

    def to_us(q, u, food):
        """-> qty, unit, weight note"""
        d = dens(food)
        if u == 'kg':
            q, u = (q * 1000, 'g')
        if u == 'l':
            q, u = (q * 1000, 'ml')
        if u == 'ml':
            a, b = cups(q / 240)
            return (a, b, '')
        if u == 'g':
            if food == 'garlic':
                return (max(1, round(q / 4)), 'clove', '')
            if food == 'parmesan' and q < 28:
                return cups(q / 90) + ('',)
            if 'protein powder' in food and q <= 130:
                s = q / 30
                r = round(s * 2) / 2
                if r and abs(r - s) <= 0.1:
                    return (r, 'scoop', '%s oz' % ('%g' % ounces(q)[0]))
                return cups(q / 125) + ('%g oz' % ounces(q)[0] if q >= 28 else '',)
            if d:
                a, b = cups(q / d)
                w = ounces(q)
                return (a, b, '%g %s' % w if b == 'tbsp' and a >= 5 and ('milk' not in food) and ('water' not in food) or (b == 'cup' and d not in (240,)) or (b == 'cup' and 'yogurt' in food) or (b == 'cup' and 'cheese' in food) else '')
            return ounces(q) + ('',)
        return (q, u, '')
    FT = {
        74: 165, 150: 300, 157: 315, 160: 325, 165: 325, 170: 340, 175: 350, 180: 350, 185: 365, 190: 375, 195: 385, 200: 400, 205: 400, 210: 410, 218: 425,
        220: 425, 230: 450, 240: 475,}

    def f_of(c):
        return FT.get(c) or int(round((c * 9 / 5 + 32) / 5) * 5)
    FRS = {0.125: '⅛', 0.25: '¼', 1 / 3: '⅓', 0.333: '⅓', 0.5: '½', 2 / 3: '⅔', 0.667: '⅔', 0.75: '¾'}

    def show(q):
        w = int(q)
        r = q - w
        for k, v in FRS.items():
            if abs(r - k) < 0.02:
                return (str(w) if w else '') + v
        return '%g' % round(q, 2)

    def us_text(s, foods=()):
        """temperatures and amounts in running text"""
        s = s.replace('º', '°')
        s = re.sub('(\\d+)\\s*degrees?\\s*(?:celsius|c\\b)', '\\1°C', s, flags=re.I)
        s = re.sub('(\\d+)\\s*degrees?\\s*(?:fahrenheit|f\\b)', '\\1°F', s, flags=re.I)
        T = '\\d{2,3}(?:\\s*[–-]\\s*\\d{2,3})?\\s*°?\\s*'
        F = '(?:approx\\.?|~|about)?\\s*(' + T + 'F\\b(?:\\s*fan)?(?:\\s*/\\s*' + T + 'F\\b(?:\\s*conventional)?)?)\\s*'
        C = '(?:approx\\.?|~|about)?\\s*' + T + 'C\\b(?:\\s*fan(?:-forced)?)?(?:\\s*/\\s*' + T + 'C\\b)?\\s*'
        s = re.sub('(' + T + 'F\\b(?:\\s*fan)?)\\s*\\(\\s*' + C + '\\)', '\\1', s)
        s = re.sub('(' + T + 'F\\b(?:\\s*fan)?)\\s*/\\s*' + C.rstrip('\\s*') + '(?=\\W|$)', '\\1', s)
        s = re.sub(T + 'C\\b(?:\\s*fan(?:-forced)?)?\\s*\\(\\s*' + F + '\\)', '\\1', s)
        s = re.sub(T + 'C\\b(?:\\s*fan(?:-forced)?)?\\s*/\\s*' + F.rstrip('\\s*'), '\\1 ', s)

        def t(m):
            a = f_of(int(m[1]))
            b = f_of(int(m[2])) if m[2] else None
            return '%d%s°F' % (a, '–%d' % b if b else '')
        s = re.sub('(\\d{2,3})(?:\\s*[–-]\\s*(\\d{2,3}))?\\s*°\\s*C\\b', t, s)
        s = re.sub('(\\d{2,3})\\s*C\\b(?=[ ,./)]|$)', lambda m: '%d°F' % f_of(int(m[1])) if int(m[1]) >= 100 else m[0], s)
        s = re.sub('(\\d+)\\s*°?\\s*F\\b', '\\1°F', s)
        s = re.sub('\\s*\\(~?\\d+x\\d+\\s?cm\\)', '', s)
        M = '\\d+(?:[.,]\\d+)?(?:\\s*[–-]\\s*\\d+(?:[.,]\\d+)?)?\\s?(?:g|kg|ml|cl|l|litres?|liters?|cm|mm)\\b'
        I = '(?:approx\\.?|~|about)?\\s*(?:\\d+|[¼½¾⅓⅔⅛])[\\d.,/ ¼½¾⅓⅔⅛–-]*\\s?(?:fl\\.? oz|oz|lbs?|cups?|tbsp|tsp|tablespoons?|teaspoons?|inch(?:es)?|in)\\b[^()]*'
        s = re.sub('\\(\\s*~?\\s*%s\\s*\\)' % M, '', s) if re.search('(?:cups?|tbsp|oz|lbs?|tablespoons?|teaspoons?|inch|tin)\\s*\\(\\s*~?\\s*%s\\s*\\)' % M, s) else s

        def g(m):
            a = m[0]
            nums = [float(x.replace(',', '.')) for x in re.findall('\\d+(?:[.,]\\d+)?', a)]
            u = re.search('[a-zA-Z]+$', a)[0].lower()
            rest = m.string[m.end():m.end() + 45].lower()
            if u == 'g' and re.match('\\s*(?:of )?(?:protein|carb|fat\\b|fibre|fiber|sugar)', rest) and (not re.match('\\s*(?:of )?protein (?:powder|yog)', rest)):
                return a
            if u in ('cm', 'mm'):
                v = [n / (2.54 if u == 'cm' else 25.4) for n in nums]
                return '–'.join(('%s' % show(near(x, [i / 4 for i in range(1, 80)])) for x in v)) + ' in'
            if u.startswith('lit'):
                u = 'l'
            if u == 'l' and nums[0] >= 1:
                return '–'.join((show(round(n * 1.057 * 2) / 2) for n in nums)) + ' quart'
            r = [to_us(n, u, re.split(',|\\.| and | with |\\)', rest)[0]) for n in nums]
            if len(r) == 2 and r[0][1] != r[1][1]:
                return a
            un = r[0][1]
            many = max((x[0] for x in r)) > 1 and un in ('cup', 'scoop')
            return '–'.join((show(x[0]) for x in r)) + ' ' + un + ('s' if many else '')
        s = re.sub('%s\\s*\\(\\s*(%s)\\)' % (M, I), lambda m: re.sub('^\\s*(?:approx\\.?|~)\\s*', '', m[1]).strip(), s)
        s = re.sub(M, g, s)
        s = re.sub('\\b3\\.4 fl oz\\b', '6½ tbsp', s)
        s = re.sub('\\b(?:356|360)°F', '350°F', s)
        s = s.replace('392°F', '400°F').replace('320°F', '325°F')
        s = re.sub('([\\d⅓⅔½¼¾]+) cups?\\s*/\\s*24 ?oz', '\\1-cup (24 oz)', s)
        s = re.sub('\\b([\\d⅓⅔½¼¾]+) cups (container|bowl|meal prep|oven-safe|Pyrex)', '\\1-cup \\2', s).replace('bowl size: 3-cup (24 oz)', 'bowl size: 3 cups / 24 oz').replace('such as an 3', 'such as a 3')
        s = re.sub('(?<=[a-zF])\\((?=or\\b)', ' (', s)
        return re.sub('\\s+([,.;)])', '\\1', re.sub(' {2,}', ' ', s)).strip()
    KC = [
        ('nonfat greek', 57), ('low-fat greek', 75), ('high-protein greek', 65), ('vanilla greek', 80), ('greek yogurt', 75), ('protein yogurt', 60),
        ('yogurt', 65), ('fat-free cottage', 62), ('low-fat cottage', 75), ('cottage', 85), ('light cream cheese', 150), ('cream cheese', 300),
        ('boursin', 400), ('light mozz', 220), ('fat-free mozz', 150), ('mozzarella', 290), ('parmesan', 400), ('feta', 265), ('reduced-fat', 270),
        ('light cheddar', 290), ('light shredded', 280), ('low-fat shredded', 270), ('camembert', 300), ('cheddar', 405), ('cheese', 300),
        ('protein powder', 385), ('peanut butter powder', 400), ('peanut butter', 600), ('tahini', 600), ('cocoa', 300), ('cacao', 350),
        ('sugar-free maple', 40), ('maple', 262), ('honey', 304), ('sugar-free cara', 80), ('sugar-free choc', 420), ('chocolate', 560), ('almond milk', 15),
        ('coconut milk', 70), ('skim', 35), ('2% milk', 48), ('soy milk', 45), ('milk', 50), ('light cream', 200), ('sour cream', 190), ('oat flour', 380),
        ('almond flour', 600), ('almond meal', 600), ('flour', 350), ('starch', 350), ('breadcrumbs', 370), ('oats', 375), ('orzo', 355), ('pasta', 355),
        ('macaroni', 355), ('lasagna sh', 355), ('gnocchi', 165), ('rice cakes', 385), ('rice paper', 340), ('rice vinegar', 20), ('rice', 355),
        ('sourdough', 250), ('bread', 250), ('puff pastry', 330), ('tortilla', 290), ('ground chicken', 125), ('chicken breast', 115), ('chicken thigh', 125),
        ('rotisserie', 165), ('chicken sausage', 180), ('ground turkey', 130), ('turkey bacon', 150), ('turkey', 110), ('ground beef', 135), ('lamb', 200),
        ('canadian bacon', 130), ('ham', 110), ('prosciutto', 240), ('pepperoni', 300), ('chorizo', 330), ('salmon', 200), ('shrimp', 85), ('tuna', 105),
        ('imitation crab', 90), ('egg whites', 50), ('egg yolk', 320), ('egg', 143), ('sweet potato', 86), ('potato', 77), ('avocado oil', 884), ('oil', 884),
        ('butternut', 45), ('butter', 720), ('avocado', 160), ('banana', 89), ('apple cider', 0), ('unsweetened applesauce', 42), ('apple', 52),
        ('dates', 280), ('date', 280), ('strawberr', 33), ('raspberr', 52), ('blueberr', 57), ('berries', 50), ('cherries', 55), ('mango', 60),
        ('watermelon', 30), ('grapes', 69), ('orange', 47), ('fig', 74), ('peaches', 45), ('chia', 486), ('flax', 530), ('walnut', 654), ('pecan', 690),
        ('hazelnut', 628), ('almond', 580), ('peanuts', 567), ('mixed nuts', 600), ('pumpkin seeds', 560), ('sesame seeds', 570), ('pumpkin', 34),
        ('shredded coconut', 600), ('light mayo', 280), ('mayo', 680), ('pesto', 330), ('bbq sauce', 150), ('peri-peri sauce', 80), ('marinara', 50),
        ('pizza sauce', 50), ('tomato paste', 82), ('sun-dried', 200), ('chickpeas', 130), ('beans', 95), ('tofu', 85), ('edamame', 120), ('peas', 80),
        ('corn', 90), ('psyllium', 200), ('gelatin powder', 340), ('biscoff spread', 584), ('jam', 250), ('nutritional yeast', 350), ('seasoning', 250),
        ('spinach', 23), ('onion', 40), ('carrot', 41), ('pepper', 30), ('tomato', 20), ('broccoli', 34), ('cauliflower', 25), ('cucumber', 15),
        ('zucchini', 17), ('cabbage', 25), ('celery', 15), ('mushroom', 22), ('eggplant', 25), ('lettuce', 15), ('garlic', 140), ('sweetener', 0),
        ('stock', 3), ('broth', 5), ('bone broth', 15),]
    EACH = {
        'dates': 12, 'figs': 50, 'pecans': 1.5, 'mushrooms': 15, 'baby potatoes': 30, 'egg': 50, 'egg whites': 33, 'egg yolk': 18, 'banana': 110,
        'frozen banana': 110, 'apple': 150, 'onion': 150, 'red onion': 150, 'white onion': 150, 'yellow onion': 150, 'cucumber': 300, 'carrot': 60,
        'bell pepper': 120, 'red bell pepper': 120, 'green bell pepper': 120, 'avocado': 140, 'tortilla': 50, 'mini tortilla': 25, 'low-calorie tortilla': 40,
        'low-carb tortilla': 45, 'chicken breast': 175, 'lemon': 0, 'lime': 0, 'orange': 130, 'zucchini': 150, 'sweet potato': 200, 'potato': 170,
        'tomato': 100, 'canadian bacon': 25, 'chicken sausages': 65, 'rice paper': 10, 'tangerine': 75, 'shallot': 40, 'garlic': 4, 'green onion': 15,
        'eggplant': 400, 'rice cakes': 9, 'ladyfingers': 11, 'baby potatoes': 30, 'Biscoff cookie': 8, 'oreo thins': 7,}
    UG = {'tbsp': 15, 'tsp': 5, 'cup': 240, 'oz': 28.35, 'lb': 454, 'scoop': 30, 'clove': 4, 'slice': 25, 'sheet': 10, 'can': 400, 'tin': 400}

    def metric(notes):
        """notes -> (grams, ml, cup/tbsp text, imperial weight text, notes without any of them)"""
        g = ml = None
        vol = []
        wt = []
        keep = []
        for part in [x.strip() for x in re.split(',\\s*(?![^()]*\\))|;\\s*', notes) if x.strip()]:
            segs = [y.strip() for y in re.split('\\s+/\\s+|(?<=[a-z])/(?=~?\\d)', part)]
            left = []
            for y in segs:
                z = re.sub('^(?:~|approx\\.?|about|roughly|around|nearly|just under|slightly under)\\s*', '', y, flags=re.I).strip()
                m = re.match('^(%s)(?:\\s*(?:-|–|to)\\s*(%s))?\\s*(?:packed\\s+)?(g|kg|ml|mL|oz|fl oz|lbs?|scoops?|cups?|tbsps?|tsps?|teaspoons?|tablespoons?)\\b\\s*(.*)$' % (N, N), z.replace(',', '') if re.match('^\\d,\\d{3}', z) else z, re.I)
                if m:
                    q = num(m[1])
                    q = (q + num(m[2])) / 2 if m[2] and num(m[2]) > q else q
                    u = m[3].lower()
                    t = m[4].strip()
                    if u == 'g':
                        g = q
                        left += [t] if t and t not in ('each', 'total') else []
                        continue
                    if u == 'kg':
                        g = q * 1000
                        continue
                    if u == 'ml':
                        ml = q
                        left += [t] if t else []
                        continue
                    if u in ('oz', 'lb', 'lbs'):
                        wt.append((q, u.rstrip('s'), t))
                        left += [t] if t and t != 'total' else []
                        continue
                    if u in ('fl oz', 'scoop', 'scoops'):
                        continue
                    vol.append((q, {'cups': 'cup', 'tablespoon': 'tbsp', 'tablespoons': 'tbsp', 'tbsps': 'tbsp', 'teaspoon': 'tsp', 'teaspoons': 'tsp', 'tsps': 'tsp'}.get(u, u), t, z))
                    continue
                left.append(y)
            if left:
                keep.append(' / '.join(left))
        return (g, ml, vol, wt, keep)

    def usnote(s):
        s = us_text(s)
        s = re.sub('\\bfibre\\b', 'fiber', s)
        s = s.replace('yoghurt', 'yogurt').replace('favourite', 'favorite').replace('unflavoured', 'unflavored')
        return s

    def line(t, ctx):
        t = re.sub('(\\d),(\\d{3})(?=\\s?ml)', '\\1\\2', t, flags=re.I)
        t = re.sub('(\\d+(?:\\.\\d+)?)\\s?(g|ml|oz)\\s?[–-]\\s?(\\d+(?:\\.\\d+)?)\\s?\\2\\b', '\\1-\\3\\2', t)
        s = split(t)
        f0, pre = food(s)
        f, xn = canon(f0)
        if f is None or f == '':
            return None
        notes = s['n']
        if xn:
            notes = ', '.join((x for x in (xn, notes) if x))
        q, u = (s['q'], s['u'])
        if f0.startswith('celery stick'):
            u = 'stalk'
        if q and (not u) and re.search(' fill?ets?$', f0):
            u = 'fillet'
        if f == 'canadian bacon' and q and (not u):
            u = 'slice'
        if u == 'stalk' and 'butter' in f:
            q, u = (q / 2, 'cup')
        if u == 'serving' and 'protein powder' in f:
            u = 'scoop'
        if q and u == '' and re.match('^\\d+$', str(int(q))) and False:
            pass
        g, ml, vol, wt, keep = metric(notes)
        drop = {'sun-dried', 'dry', 'dried', 'plain', 'natural', 'pure', 'unsweetened', 'generous', 'uncooked', 'raw', 'fresh', 'canned', 'very', 'ripe'}
        P = []
        for p in pre:
            p = re.sub('\\bunsweetened\\b', '', p).strip(' ,')
            if not p or p in ('plain', 'natural', 'pure'):
                if 'unsweetened' in p or 'unsweetened' in pre:
                    pass
                continue
            if p == 'boiled' and f == 'egg':
                p = 'boiled'
            if p in f:
                continue
            P.append(p)
        if 'unsweetened' in pre and 'unsweetened' not in f and ('almond milk' in f or 'milk' in f):
            f = 'unsweetened ' + f
        if not q and (not u):
            if vol:
                v = vol.pop(0)
                r = re.match('^(%s)\\s*(?:-|–|to)\\s*(%s)' % (N, N), v[3])
                q, u = (num(r[1]) if r else v[0], v[1])
                if r:
                    keep.insert(0, '%s–%s' % (show(num(r[1])), show(num(r[2]))))
                if v[2] and (not set(words(v[2])) <= set(words(f))):
                    keep.append(v[2])
                q = tidyq(round(q, 3), u)
                wt = []
                if u in ('tbsp', 'tsp'):
                    g = None
            elif g or ml:
                q, u = (g, 'g') if g else (ml, 'ml')
            elif wt:
                q, u = (wt[0][0], wt[0][1])
                wt = []
        keep = P + [k for k in keep if k.lower() not in (x.lower() for x in P)]
        G = None
        if u == 'g':
            G = q
        elif u == 'kg':
            G = q * 1000
        elif u == 'ml':
            G = q * (1.35 if 'honey' in f else 1.3 if 'syrup' in f else 0.92 if 'oil' in f else 1)
        elif g and (not u or u in ('tin', 'can', 'cup', 'tbsp', 'tsp', 'packet', 'scoop', 'container', 'block', 'jar', 'head', 'serving')):
            G = g
        elif g and u in ('slice', 'sheet'):
            G = g
        elif u == 'cup':
            G = q * (dens(f) or 150)
        elif u in ('tbsp', 'tsp'):
            G = q * (dens(f) or 150) / (16 if u == 'tbsp' else 48)
        elif u in UG:
            G = q * UG[u] * (1.75 if u == 'can' and False else 1)
        elif q and (not u):
            G = q * EACH.get(f, 0) or None
        hi = re.search('\\b(\\d+(?:\\.\\d+)?)-(\\d+(?:\\.\\d+)?)\\b', ', '.join(keep))
        if u in ('g', 'kg', 'ml', 'l'):
            cap = [v for v in vol if v[1] in ('cup', 'tbsp', 'tsp')]
            if cap and u == 'g' and (q >= 20) and dens(f) and (not re.search('seasoning|caper', f)) and (not 0.72 < cap[0][0] * {'cup': 1, 'tbsp': 1 / 16, 'tsp': 1 / 48}[cap[0][1]] * dens(f) / q < 1.38) and (not cap[0][2]):
                vol = [v for v in vol if v is not cap[0]]
                cap = []
            w = [x for x in wt if x[1] in ('oz', 'lb')]
            d = dens(f)
            oq, ou = (q, u)
            if (u == 'ml' or d or (oq < 20 and cap and (cap[0][1] != 'cup'))) and cap and (oq < 20 or not cap[0][2].startswith(('dice', 'slice', 'chop', 'grat', 'shred', 'floret', 'pack', 'crumb'))):
                v = cap[0]
                q, u = (tidyq(round(v[0], 3), v[1]), v[1])
                vol = [x for x in vol if x is not v]
                if u == 'cup' and q > 0.2 and (ou == 'g'):
                    keep.append('%s %s' % ('%g' % ounces(oq)[0], ounces(oq)[1]))
            elif True:
                q, u, n = to_us(q, u, f)
                if n:
                    keep.append(n)
            if hi and hi[1] != hi[2]:
                a, b = (float(hi[1]), float(hi[2]))
                x, y = (to_us(a, ou, f), to_us(b, ou, f))
                if x[1] == y[1] and x[1] == u and (x[0] != y[0]):
                    keep = [k.replace(hi[0], '%s–%s' % (show(x[0]), show(y[0]))) for k in keep]
                else:
                    keep = [k for k in keep if k != hi[0]]
            for v in vol:
                if v[2]:
                    keep.append('about ' + v[3])
                elif u in ('oz', 'lb'):
                    keep.append('about ' + v[3])
        else:
            if hi:
                keep = [k.replace('-', '–') if re.fullmatch('[\\d.]+-[\\d.]+', k) else k for k in keep]
            if vol:
                for v in vol:
                    if v[1] != u:
                        keep.append('about ' + v[3])
            elif wt and u not in ('cup', 'tbsp', 'tsp', 'oz', 'lb'):
                keep.append('%s%g %s' % ('' if u in ('can', 'tin', 'jar', 'packet', 'container', 'bag', 'block') else 'about ', wt[0][0], wt[0][1]))
            elif g and (not wt):
                if u in ('tin', 'jar', 'packet', 'container', 'bag', 'block', 'head', 'can'):
                    a = ounces(g)
                    keep.append('%g %s' % a)
                elif not u and g >= 50 and (f not in ('egg',)):
                    a = ounces(g)
                    keep.append('about %g %s' % a)
                elif u == 'cup' and g >= 60:
                    a = ounces(g)
                    keep.append('%g %s' % a)
            elif wt and u == 'cup':
                a = ounces(g) if g else wt[0]
                keep.append('%g %s' % (a[0], a[1]))
        if u == 'tin':
            u = 'can'
        if not u and q:
            q = round(near(q, [w + p for w in range(int(q), int(q) + 2) for p in (0, 0.25, 1 / 3, 0.5, 2 / 3, 0.75) if w + p > 0]), 3) if q < 20 else round(q)
        if u == 'can':
            keep = [k for k in keep if k.lower() != 'canned']
        if f == 'rice paper' and (not u) and q:
            u = 'sheet'
        if f == 'garlic' and (not u) and q:
            u = 'clove'
        keep = [usnote(k) for k in keep]
        seen = []
        fw = set(words(f))
        for k in keep:
            k = k.strip(' ,;/')
            k = re.sub('^(?:used|adjusted|approx|total|dry weight|whole|of your choosing|raw equivalent|flesh|pinch of salt|total;?)$', '', k, flags=re.I)
            k = re.sub('^[.\\s–-]+(?=\\D)', '', k)
            if '@' in k:
                continue
            if any((a != k and re.search('\\b%s$' % re.escape(k), a) and re.match('about \\S', a) for a in keep)):
                continue
            if len(fw) > 1 and fw <= set(words(k)) and (not re.search('\\d|\\bor\\b', k)):
                k = re.sub('\\s+', ' ', re.sub(re.escape(f) + 's?', '', k, flags=re.I)).strip(' ,')
            me = re.fullmatch('(?:about|approx\\.?|~)?\\s*(%s)\\s*(cup|tbsp|tsp|oz|lb|can|clove)s?\\b\\s*(.*)' % N, k, re.I)
            if me and q and (me[2].lower() == u) and (abs(num(me[1]) - q) <= 0.07 * q):
                k = me[3].strip(' ,')
            if not k or k.lower() in (x.lower() for x in seen):
                continue
            w = set(words(k)) - {'or', 'and', 'of', 'the'}
            if w and w <= fw and (not re.search('\\d', k)):
                continue
            seen.append(k)
        n = ', '.join(seen)
        n = re.sub('\\s+', ' ', n)
        n = re.sub('(?<=, )To taste\\b', 'to taste', n)
        n = re.sub('(\\d) (?=[¼½¾⅓⅔⅛])', '\\1', n)
        n = re.sub('(?<=, )A(?= )', 'a', n)
        n = re.sub('\\b(\\d*\\.\\d+)(?=\\s?(?:cups?|oz|fl oz|tbsp|tsp|lbs?)\\b)', lambda m: show(near(float(m[1]), [w + p for w in range(int(float(m[1])), int(float(m[1])) + 2) for p in (0, 0.125, 0.25, 1 / 3, 0.5, 2 / 3, 0.75) if w + p > 0])), n)
        n = re.sub('\\b(\\d+ )?([1-3])\\s?[/⁄]\\s?([2348])(?=\\s?(?:cups?|oz|tbsp|tsp|lbs?|an?|medium|large|small)\\b)', lambda m: (m[1] or '').strip() + show(int(m[2]) / int(m[3])), n)
        if n[:1].isupper() and (not re.match("[A-Z]{2}|I\\b|I'|Granny|Frank|Philad|Loughn|PBfit|PBFit|Forno|Leggos|Biscoff", n)):
            n = n[0].lower() + n[1:]
        f = re.sub('\\bgreek\\b', 'Greek', f)
        f = re.sub('\\bdijon\\b', 'Dijon', f)
        f = re.sub('\\bitalian\\b', 'Italian', f)
        f = re.sub('\\bworcestershire\\b', 'Worcestershire', f)
        f = re.sub('\\bmsg\\b', 'MSG', f)
        f = re.sub("\\bnando's\\b", "Nando's", f)
        f = re.sub('\\boreo\\b', 'Oreo', f)
        f = re.sub('\\bcoke zero\\b', 'Coke Zero', f)
        f = re.sub('\\bboursin\\b', 'Boursin', f)
        f = re.sub('\\bamerican\\b', 'American', f)
        f = re.sub('\\bcanadian\\b', 'Canadian', f)
        f = re.sub('\\bcajun\\b', 'Cajun', f)
        f = re.sub('\\bkewpie\\b', 'Kewpie', f)
        k = next((v for a, v in KC if a in f.lower()), None)
        kc = G * k / 100 if G and k is not None else None if q and u not in ('tsp',) and (G is None) and (k is None) else 0
        x = loose({'q': q, 'u': u, 'f': f, 'n': n})
        q, u, f, n = (x['q'], x['u'], x['f'], x['n'])
        return {'q': round(q or 0, 3), 'u': u, 'f': f, 'n': n, 'o': t, 'kc': kc, 'G': G}
    NOTFOOD = re.compile('^(?:~?\\d+(?:\\.\\d+)?\\s*g?\\s*)?(?:calories|protein|carbs|fat|freeze|full recipe|get creative|chocolate shell|sauce)$', re.I)

    WORDS = [("yoghurt", "yogurt"), ("flavour", "flavor"), ("favourite", "favorite"), ("colour", "color"), ("centre", "center"), ("fibre", "fiber"), ("caramelis", "carameliz"),
             ("aluminium", "aluminum"), ("courgette", "zucchini"), ("prawn", "shrimp"), ("shrimps", "shrimp"), ("cornflour", "cornstarch"), ("coriander", "cilantro"), ("rocket", "arugula"),
             ("spring onion", "green onion"), ("tin foil", "foil"), ("jacket potato", "baked potato"), ("savoury", "savory"), ("mould", "mold"), ("chilli", "chili"), ("gelatine", "gelatin"),
             ("beef mince", "ground beef"), ("chicken mince", "ground chicken"), ("turkey mince", "ground turkey"), ("the mince", "the ground meat"), ("baking tin", "baking pan"),
             ("loaf tin", "loaf pan"), ("cake tin", "cake pan"), ("muffin tin", "muffin pan"), ("tomato tin", "tomato can"), ("the tin of", "the can of"), ("tin of", "can of"), ("sweetcorn", "corn"),
             ("baking paper", "parchment paper"), ("greaseproof paper", "parchment paper"), ("aubergine", "eggplant"), ("choc chips", "chocolate chips"), ("gherkin", "pickle"),
             ("bacon medallion", "Canadian bacon"), ("capsicum", "bell pepper"), ("icing sugar", "powdered sugar"), ("greek yogurt", "Greek yogurt")]
    WORDS = [(re.compile(r"\b" + re.escape(a) if a != "flavour" else a, re.I), b) for a, b in WORDS]
    PLURAL = {"can": "cans", "jar": "jars", "packet": "packets", "scoop": "scoops", "slice": "slices", "sheet": "sheets", "clove": "cloves", "stalk": "stalks", "head": "heads", "block": "blocks",
              "container": "containers", "bag": "bags", "strip": "strips", "piece": "pieces", "fillet": "fillets", "sprig": "sprigs", "handful": "handfuls", "cup": "cups", "bunch": "bunches",
              "pinch": "pinches", "dash": "dashes", "splash": "splashes", "squeeze": "squeezes", "drizzle": "drizzles", "sprinkle": "sprinkles", "shot": "shots"}

    def us_words(s):
        for a, b in WORDS:
            s = a.sub(lambda m: b[0].upper() + b[1:] if m[0][0].isupper() else b, s)
        return s

    def rows(text, us=True):
        """One line of a caption -> the ingredients in it ('Salt, pepper & garlic' are three)"""
        out = []
        for one in lists(" ".join(text.split())):
            if us:
                x = line(one, None)
                if not x:
                    continue
                x["n"] = us_words(x["n"]).replace("~", "about ")
            else:
                x = loose(split(one))
                f, pre = food(x)
                pre = [p for p in pre if p not in ("plain", "natural", "pure", "generous")]
                x = {"q": x["q"], "u": x["u"], "f": x["f"][-len(f):] if f else "", "n": ", ".join(t for t in pre + [x["n"]] if t).replace("~", "about "), "kc": None}
            out.append(x)
        return out

    def clear(x, text=""):
        """Is this really an ingredient? Anything else stays plain text"""
        return bool(x["f"]) and len(x["f"]) <= 60 and len(x["f"].split()) <= 7 and not re.search(r"[\d:;+(@]|\bmixed with\b|\bplus\b", re.sub(r"\d+\s?%", "", x["f"])) and x["q"] < 10000

    def written(x):
        """-> '¾ cup light cream cheese (7 oz)', which splits into the same parts again"""
        many = x["q"] > 1 and x["u"] in PLURAL
        food = plural_food(x["f"]) if x["q"] > 1 and not x["u"] and plural_food(x["f"]) else x["f"]
        return " ".join(t for t in (show(x["q"]) if x["q"] else "", PLURAL[x["u"]] if many else x["u"], food, "(%s)" % x["n"].replace("(", "[").replace(")", "]") if x["n"] else "") if t)

    def read(text):
        """The way back, for a line someone may have edited"""
        x = split(text)
        x["n"] = x["n"].replace("[", "(").replace("]", ")").replace("~", "about ")
        x["f"] = ONE.get(x["f"].lower(), x["f"]) if not x["u"] else x["f"]
        return x

    def plural_food(name):
        """'bell pepper' -> 'bell peppers', for things that are counted"""
        return (re.sub(r"(?<=[^aeiou])y$", "ie", name) + ("es" if re.search(r"(?:tomato|potato|mango)$", name) else "s")) if name in EACH and not name.endswith("s") and name != "garlic" else None

    ONE = {plural_food(n): n for n in EACH if plural_food(n)}
    return types.SimpleNamespace(rows=rows, clear=clear, written=written, read=read, text=lambda s: us_words(us_text(s)), words=us_words, plural=plural_food, plurals=PLURAL, show=show, units=frozenset(UN) | {"packet"})


KITCHEN = make_kitchen()


# ---------------------------------------------------------------------------
# INGREDIENTS AS AMOUNT, UNIT, FOOD AND NOTE  (split by KITCHEN; this links them to foods and units in Mealie)
# ---------------------------------------------------------------------------
SAME_WORD = {"cookies": "cookie", "brownies": "brownie", "smoothies": "smoothie", "pies": "pie", "leaves": "leaf", "halves": "half", "loaves": "loaf",
             "knives": "knife", "calves": "calf", "leaf": "leaf", "potatoes": "potato", "tomatoes": "tomato", "mangoes": "mango", "avocadoes": "avocado",
             "swiss": "swiss", "brussels": "brussels", "molasses": "molasses", "veggies": "veggie", "chillies": "chilli", "chilies": "chili"}
# canonical name: (plural, short form, show the short form, use fractions, other spellings)
STD_UNITS = {
    "gram": ("grams", "g", True, False, "gr gm gms grammes gramme"), "kilogram": ("kilograms", "kg", True, False, "kilo kilos kgs"),
    "milligram": ("milligrams", "mg", True, False, ""), "milliliter": ("milliliters", "ml", True, False, "millilitre millilitres mls"),
    "centiliter": ("centiliters", "cl", True, False, "centilitre centilitres"), "deciliter": ("deciliters", "dl", True, False, "decilitre decilitres"),
    "liter": ("liters", "l", True, False, "litre litres ltr"), "teaspoon": ("teaspoons", "tsp", True, True, "tsps teasp"),
    "tablespoon": ("tablespoons", "tbsp", True, True, "tbsps tbs tblsp tablesp"), "cup": ("cups", "", False, True, "c"),
    "ounce": ("ounces", "oz", True, True, "ozs"), "pound": ("pounds", "lb", True, True, "lbs"), "fluid ounce": ("fluid ounces", "fl oz", True, True, "floz"),
    "pint": ("pints", "", False, True, "pt"), "quart": ("quarts", "", False, True, "qt"), "gallon": ("gallons", "", False, True, "gal")}
UNIT_KEYS = {x: k for k, (pl, ab, _, _, more) in STD_UNITS.items() for x in [k, pl, ab] + more.split() if x}
FRACTION = {c: unicodedata.numeric(c) for c in "¼½¾⅐⅑⅒⅓⅔⅕⅖⅗⅘⅙⅚⅛⅜⅝⅞"}
ANY_NUMBER = re.compile(r"(\d+)\s+(\d+)\s*[/⁄]\s*(\d+)|(\d+)\s*[/⁄]\s*(\d+)|(\d+)?\s*([%s])|(\d+(?:[.,]\d+)?)" % "".join(FRACTION))
SMALL_WORDS = set("a an of the and or x plus with into to for each about approx".split())
BACKUP_NOTE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "backup.txt")
KNOWN = {}                                               # (token, kind) -> (time, {key: food or unit})


def singular(w):
    if w in SAME_WORD:
        return SAME_WORD[w]
    if len(w) <= 3 or not w.endswith("s") or w.endswith(("ss", "us", "is")):
        return w
    if w.endswith("ies"):
        return w[:-3] + "y"
    if w.endswith(("ches", "shes", "xes", "sses")):
        return w[:-2]
    return w[:-1]


def fold(s):
    return "".join(c for c in unicodedata.normalize("NFKD", s or "") if not unicodedata.combining(c)).lower()


def word_list(s):
    return [singular(w) for w in re.findall(r"[^\W\d_]+", fold(s))]


def food_key(name):
    return " ".join(singular(w) for w in re.findall(r"[^\W_]+%?", fold(name)))


def unit_key(name):
    k = " ".join(fold(name).replace(".", " ").split())
    return UNIT_KEYS.get(k) or UNIT_KEYS.get(singular(k)) or food_key(name)


def numbers(s):
    out = []
    for m in ANY_NUMBER.finditer(s or ""):
        w, n, d, n2, d2, w3, f, plainly = m.groups()
        if d and int(d):
            out.append(int(w) + int(n) / int(d))
        elif d2 and int(d2):
            out.append(int(n2) / int(d2))
        elif f:
            out.append(int(w3 or 0) + FRACTION[f])
        elif plainly:
            out.append(float(plainly.replace(",", ".")))
    return out


def amount(s):
    """What someone typed as an amount: 2, 0.5, 1/2, 1 1/2, ½ -> number; empty -> 0"""
    s = str(s or "").strip()
    n = numbers(s)
    if s and (len(n) != 1 or ANY_NUMBER.sub("", s).strip()):
        raise Problem("'%s' is not an amount. Use a number such as 2, 0.5 or 1 1/2." % s[:30])
    return round(n[0], 3) if n else 0


def is_plain(x):
    return not x.get("food") and not x.get("unit") and not x.get("referencedRecipe") and bool(line_text(x))


def line_text(x):
    return (x.get("note") or x.get("originalText") or x.get("display") or "").strip()


def mealie_known(token, kind):
    """{key: food or unit}, from names, plurals, short forms and aliases"""
    if (token, kind) not in KNOWN or time.time() - KNOWN[token, kind][0] > 30:
        _, d = api("mealie", token, "GET", "/api/%s?perPage=-1" % kind)
        index, key = {}, food_key if kind == "foods" else unit_key
        for x in (d or {}).get("items") or []:
            for n in [x["name"], x.get("pluralName"), x.get("abbreviation"), x.get("pluralAbbreviation")] + [a["name"] for a in x.get("aliases") or []]:
                if n:
                    k = key(n)
                    index[k] = best([index[k], x]) if k in index else x          # of "onion" and "Onions" the first
        for k in [k for k, v in list(KNOWN.items()) if time.time() - v[0] > 600]:
            KNOWN.pop(k, None)
        KNOWN[token, kind] = time.time(), index
    return KNOWN[token, kind][1]


def mealie_item(token, kind, name, exact=False):
    """The food or unit with this name; made when Mealie does not have it. exact: a food that is only written differently ('Onions') gets this name"""
    name = " ".join(name.split())[:128]
    index, key = mealie_known(token, kind), (food_key if kind == "foods" else unit_key)(name) or name.lower()
    if kind == "units":
        new = {"name": singular(name.lower()), "pluralName": KITCHEN.plurals.get(singular(name.lower()))}
        if key in STD_UNITS:
            pl, ab, short, frac, _ = STD_UNITS[key]
            new = {"name": key, "pluralName": pl, "abbreviation": ab, "useAbbreviation": short, "fraction": frac}
    else:
        new = {"name": name, "pluralName": KITCHEN.plural(name)}
    if key not in index:
        _, index[key] = api("mealie", token, "POST", "/api/" + kind, new)
    elif exact and ((index[key]["name"], index[key].get("pluralName")) != (name, new["pluralName"]) if kind == "foods" else new["pluralName"] and not index[key].get("pluralName") and (key not in STD_UNITS or index[key]["name"] == key)):
        try:
            _, index[key] = api("mealie", token, "PUT", "/api/%s/%s" % (kind, index[key]["id"]), dict(index[key], **(new if kind == "foods" else {"pluralName": new["pluralName"]})))
        except (Expired, Busy):
            raise
        except Problem:                                  # another food has exactly this name; merging duplicates is a step of its own
            pass
    return index[key]


def mealie_row(token, i, text, title="", exact=False):
    """{q, u, f, n} -> an ingredient of a Mealie recipe"""
    unit = mealie_item(token, "units", i["u"], exact) if i["u"] and i["q"] else None
    return {"quantity": i["q"], "unit": unit, "food": mealie_item(token, "foods", i["f"], exact), "note": i["n"] if unit or not i["u"] else " ".join([i["u"], i["n"]]).strip(),
            "title": title, "originalText": text, "display": "", "referenceId": str(uuid.uuid4())}


def mealie_rows(token, lines):
    """Lines as they stand in the editor -> ingredients for Mealie"""
    out, title = [], ""
    for ln in lines:
        if is_heading(ln):
            title = ln[:-1].strip()
            continue
        i = KITCHEN.read(ln)
        if KITCHEN.clear(i):
            out.append(mealie_row(token, i, ln, title))
        else:
            out.append({"quantity": 0, "unit": None, "food": None, "note": ln, "title": title, "originalText": ln, "display": "", "referenceId": str(uuid.uuid4())})
        title = ""
    return out


def split_lines(token, rows):
    """Split the plain lines of a Mealie ingredient list, in place -> (number done, [doubtful ones])"""
    done, doubt = 0, []
    for x in [x for x in rows if is_plain(x)]:
        text = line_text(x)
        found = KITCHEN.rows(text, us=False)
        if found and all(KITCHEN.clear(i) for i in found):
            new = [mealie_row(token, i, x.get("originalText") or text) for i in found]             # "salt + pepper" are two
            x.update({k: v for k, v in new[0].items() if k not in ("title", "referenceId")})
            at = next(k for k, y in enumerate(rows) if y is x) + 1
            rows[at:at] = new[1:]
            done += 1
        else:
            i = found[0] if len(found) == 1 else {"q": 0, "u": "", "f": text, "n": ""}
            doubt.append({"quantity": i["q"], "unit": i["u"], "food": i["f"], "note": i["n"], "ref": x["referenceId"], "text": text})
    return done, doubt


# ---------------------------------------------------------------------------
# CLEAN UP  (what is already in Mealie and Tandoor)
# ---------------------------------------------------------------------------
def backup_age():
    """Seconds since the installer's last backup, or None"""
    try:
        with open(BACKUP_NOTE, encoding="ascii") as f:
            return max(0, int(time.time() - int(f.read(20).strip())))
    except (OSError, ValueError):
        return None


def need_backup():
    age = backup_age()
    if age is None or age > 86400:
        raise Problem("There is no backup from the last 24 hours, so nothing was changed. On the host, run: sudo mealie-tandoor --clean-recipes")


def pages(token, path):
    """Every item of a Tandoor list"""
    out, n = [], 1
    while n < 500:
        _, d = api("tandoor", token, "GET", "%s%spage_size=100&page=%d" % (path, "&" if "?" in path else "?", n))
        out += (d or {}).get("results") or []
        if not (d or {}).get("next"):
            return out
        n += 1
    return out


def post_key(url):
    m = re.search(r"instagram\.com/(?:[\w.]+/)?(?:reels?|p|tv)/([\w-]{5,40})", url or "", re.I)
    return m.group(1) if m else (url or "").strip().rstrip("/")


def bad_name(n):
    return bool(info_only(n) or len(n) > 90 or re.match(r"\s*(?:[@#]|https?:|\d+ ?(?:k?cals?|calories)\b)", n, re.I) or "instagram" in n.lower()
                or re.search(r"\b(?:episode|ep\.?|part|day)\s*#?\s*\d+", n, re.I) or n.strip().lower() in ("recipe", "full recipe", "untitled", "new recipe"))


def clean_list(tokens):
    out = {"mealie": [], "tandoor": []}
    if "mealie" in tokens:
        _, d = api("mealie", tokens["mealie"], "GET", "/api/recipes?perPage=-1&orderBy=name&orderDirection=asc")
        out["mealie"] = [{"id": x["slug"], "name": x["name"]} for x in (d or {}).get("items") or []]
    if "tandoor" in tokens:
        out["tandoor"] = [{"id": x["id"], "name": x["name"]} for x in pages(tokens["tandoor"], "/api/recipe/")]
    return out


def mealie_path(slug):
    return "/api/recipes/" + urllib.parse.quote(str(slug), safe="")


def clean_split(token, slug):
    """Split one Mealie recipe: what is clear is saved, the rest is returned"""
    need_backup()
    code, d = api("mealie", token, "GET", mealie_path(slug), ok=(200, 404))
    if code == 404:
        return {"done": 0, "doubt": []}
    done, doubt = split_lines(token, d.get("recipeIngredient") or [])
    if done:
        api("mealie", token, "PATCH", mealie_path(slug), {"recipeIngredient": d["recipeIngredient"]})
    return {"done": done, "doubt": doubt}


def clean_lines(token, slug, lines):
    """Save the lines someone corrected"""
    need_backup()
    _, d = api("mealie", token, "GET", mealie_path(slug))
    rows, n = {x["referenceId"]: x for x in d.get("recipeIngredient") or []}, 0
    for l in lines[:200]:
        x = rows.get(l.get("ref"))
        if not x or not is_plain(x) or line_text(x) != l.get("text"):
            raise Problem("'%s' was changed in Mealie in the meantime. Check the recipes again." % str(l.get("text"))[:60])
        new = {"quantity": amount(l.get("quantity")), **{k: tidy(str(l.get(k) or "")).replace("\n", " ")[:n] for k, n in (("unit", 60), ("food", 128), ("note", 500))}}
        if not new["food"]:
            raise Problem("Enter a food for '%s', or choose Leave as text." % l["text"][:60])
        if new["unit"] and not new["quantity"]:
            raise Problem("'%s' has a unit but no amount." % l["text"][:60])
        i = {"q": new["quantity"], "u": new["unit"], "f": new["food"], "n": new["note"]}
        x.update({k: v for k, v in mealie_row(token, i, x.get("originalText") or l["text"]).items() if k not in ("title", "referenceId")})
        n += 1
    api("mealie", token, "PATCH", mealie_path(slug), {"recipeIngredient": d["recipeIngredient"]})
    return {"done": n}


def best(items, prefer=()):
    """Of names that mean the same, the one to keep: a standard one, singular, lower case, with its hyphen"""
    plain_name = lambda n: " ".join(fold(n).replace("-", " ").split())
    return min(items, key=lambda x: (x["name"] not in prefer, x["name"] not in STD_UNITS, food_key(x["name"]) != plain_name(x["name"]), sum(c.isupper() for c in x["name"]), -x["name"].count("-"), len(x["name"]), str(x["id"])))


def twins(items, key, prefer=()):
    """Foods or units with the same name but for case, accents, plural or short form"""
    groups = {}
    for x in items:
        k = key(x["name"])
        if k:
            groups.setdefault(k, []).append(x)
    out = []
    for g in groups.values():
        if len(g) > 1:
            to = best(g, prefer)
            out.append({"to": {"id": to["id"], "name": to["name"]}, "from": [{"id": x["id"], "name": x["name"]} for x in g if x is not to]})
    return sorted(out, key=lambda x: x["to"]["name"].lower())


def known_unit(name):
    return unit_key(name) in STD_UNITS or any(u in UNITS or singular(u) in UNITS for u in re.split(r"[/.\s]+", name.lower()) if u)


def tandoor_line(x):
    unit, food = (x.get("unit") or {}).get("name") or "", (x.get("food") or {}).get("name") or ""
    n = float(x.get("amount") or 0)
    return " ".join(t for t in ("%g" % round(n, 2) if n else "", "[%s]" % unit if unit else "", food, "(%s)" % x["note"] if x.get("note") else "") if t)


REMARK = re.compile(r", |\(|^(?:juice|zest|rind) of$", re.I)
OPEN = ("food", "unit", "note")


def remarks(token):
    """Ingredients in Tandoor with a remark in the name of the food ("apple, diced"), and a unit that is one or none"""
    out = []
    for f in pages(token, "/api/food/"):
        if REMARK.search(f["name"]):
            for x in pages(token, "/api/ingredient/?food=%d" % f["id"]):
                new = dict(x)
                if x.get("unit") and not known_unit(x["unit"]["name"]):
                    continue
                fix_tandoor(new)
                if tandoor_line(new) != tandoor_line(x):
                    out.append((x, new))
    return out


def drop_unused(token, kind, i):
    """Delete a Tandoor food or unit that nothing uses any more"""
    _, d = api("tandoor", token, "GET", "/api/ingredient/?%s=%d&page_size=1" % (kind, i))
    if (d or {}).get("results") != []:
        return 0
    for what in ("cascading", "nulling", "protecting"):
        code, d = api("tandoor", token, "GET", "/api/%s/%d/%s/?cache=false" % (kind, i, what), ok=None)
        if code != 200 or not isinstance(d, dict) or d.get("results") != []:
            return 0
    return int(api("tandoor", token, "DELETE", "/api/%s/%d/" % (kind, i), ok=None)[0] == 204)


def wrong_units(token):
    """Units in Tandoor that are not units ("celery"), with what their lines would become"""
    out = []
    for u in pages(token, "/api/unit/"):
        if known_unit(u["name"]):
            continue
        lines = pages(token, "/api/ingredient/?unit=%d" % u["id"])
        show = []
        for x in lines[:3]:
            new = dict(x)
            fix_tandoor(new)
            show.append({"old": tandoor_line(x), "new": tandoor_line(new)})
        out.append({"id": u["id"], "name": u["name"], "count": len(lines), "lines": show})
    more = remarks(token)
    if more:
        out.append({"id": "remarks", "name": "Remarks in food names, moved to the note", "count": len(more), "lines": [{"old": tandoor_line(a), "new": tandoor_line(b)} for a, b in more[:3]]})
    return out


def clean_units(token, ids):
    need_backup()
    done, gone = 0, 0
    if "remarks" in ids:
        foods = set()
        for x, new in remarks(token):
            foods.add(x["food"]["id"])
            api("tandoor", token, "PATCH", "/api/ingredient/%d/" % x["id"], {k: new[k] for k in OPEN})
            done += 1
        for f in foods:
            drop_unused(token, "food", f)
    for i in [i for i in ids if i != "remarks"][:500]:
        i = int(i)
        code, u = api("tandoor", token, "GET", "/api/unit/%d/" % i, ok=(200, 404))
        if code == 404 or known_unit(u["name"]):
            continue
        foods = set()
        for x in pages(token, "/api/ingredient/?unit=%d" % i):
            if x.get("food"):
                foods.add(x["food"]["id"])
            fix_tandoor(x)
            if not x.get("food"):                        # nothing but an amount and this word: it is the food
                x["food"], x["unit"] = {"name": u["name"]}, None
            api("tandoor", token, "PATCH", "/api/ingredient/%d/" % x["id"], {k: x[k] for k in OPEN})
            done += 1
        gone += drop_unused(token, "unit", i)
        for f in foods:
            drop_unused(token, "food", f)
    return {"done": done, "gone": gone}


def clean_merge(tokens, sets):
    """Merge foods or units; checked against a fresh list, so only real twins are merged"""
    need_backup()
    done, errors, now = 0, [], {}
    for s in sets[:2000]:
        app, kind, to = s.get("app"), s.get("kind"), str(s.get("to"))
        if app not in tokens or kind not in ("foods", "units"):
            continue
        if (app, kind) not in now:
            now[app, kind] = {str(x["to"]["id"]): x for x in find_twins(tokens[app], app, kind)}
        g = now[app, kind].get(to)
        for x in g["from"] if g else []:
            try:
                if app == "mealie":
                    word = kind[:-1].capitalize()
                    api(app, tokens[app], "PUT", "/api/%s/merge" % kind, {"from" + word: x["id"], "to" + word: to})
                else:
                    api(app, tokens[app], "PUT", "/api/%s/%d/merge/%d/" % (kind[:-1], int(x["id"]), int(to)), {})
                done += 1
            except (Expired, Busy):
                raise
            except Problem as e:
                errors.append("%s: %s" % (x["name"], e))
    KNOWN.clear()
    return {"done": done, "errors": errors[:20]}


def find_twins(token, app, kind):
    if app == "mealie":
        _, d = api(app, token, "GET", "/api/%s?perPage=-1" % kind)
        items = (d or {}).get("items") or []
    else:
        items = pages(token, "/api/%s/" % kind[:-1])
    return twins(items, food_key if kind == "foods" else unit_key, KITCHEN.units if app == "tandoor" and kind == "units" else ())


def all_recipes(tokens, seen=None):
    """[{app, id, name, source, url, date}]; Tandoor lists no source, so its recipes are opened one by one"""
    out = []
    if "mealie" in tokens:
        _, me = api("mealie", tokens["mealie"], "GET", "/api/users/self")
        _, d = api("mealie", tokens["mealie"], "GET", "/api/recipes?perPage=-1")
        out += [{"app": "mealie", "id": x["slug"], "uid": x["id"], "name": x["name"], "source": x.get("orgURL") or "", "date": (x.get("createdAt") or "")[:10],
                 "url": "%s/g/%s/r/%s" % (PUBLIC["mealie"], (me or {}).get("groupSlug") or "home", x["slug"])} for x in (d or {}).get("items") or []]
    if "tandoor" in tokens:
        for x in pages(tokens["tandoor"], "/api/recipe/"):
            if seen is None or x["id"] not in seen:
                code, d = api("tandoor", tokens["tandoor"], "GET", "/api/recipe/%d/" % x["id"], ok=(200, 403, 404))
                if code != 200:
                    continue
                if seen is not None:
                    seen[x["id"]] = d.get("source_url") or ""
                source = d.get("source_url") or ""
            else:
                source = seen[x["id"]]
            out.append({"app": "tandoor", "id": x["id"], "name": x["name"], "source": source, "date": (x.get("created_at") or "")[:10], "url": "%s/recipe/%d" % (PUBLIC["tandoor"], x["id"])})
    return out


def same_posts(recipes):
    groups = {}
    for r in recipes:
        if r["source"]:
            groups.setdefault((r["app"], post_key(r["source"])), []).append(r)
    return [sorted(g, key=lambda r: r["date"]) for g in groups.values() if len(g) > 1]


def clean_check(tokens, seen):
    """Everything besides the ingredients"""
    recipes = all_recipes(tokens, seen)
    names = {}
    for r in recipes:
        if bad_name(r["name"]):
            names.setdefault((post_key(r["source"]) or "%s %s" % (r["app"], r["id"])), []).append(r)
    return {"twins": [dict(g, app=a, kind=k) for a in tokens for k in ("units", "foods") for g in find_twins(tokens[a], a, k)],
            "units": wrong_units(tokens["tandoor"]) if "tandoor" in tokens else [],
            "names": [{"name": g[0]["name"], "source": g[0]["source"], "recipes": [{k: r[k] for k in ("app", "id", "url")} for r in g]} for g in names.values()],
            "copies": same_posts(recipes)}


def clean_names(tokens, items):
    need_backup()
    done, errors = 0, []
    for x in items[:500]:
        name = tidy(str(x.get("name") or "")).replace("\n", " ")[:128]
        if not name:
            continue
        for r in x.get("recipes") or []:
            try:
                if r.get("app") == "mealie" and "mealie" in tokens:
                    api("mealie", tokens["mealie"], "PATCH", mealie_path(r["id"]), {"name": name})
                elif r.get("app") == "tandoor" and "tandoor" in tokens:
                    api("tandoor", tokens["tandoor"], "PATCH", "/api/recipe/%d/" % int(r["id"]), {"name": name})
                else:
                    continue
                done += 1
            except (Expired, Busy):
                raise
            except Problem as e:
                errors.append("%s: %s" % (name, "another recipe already has this name" if "exist" in str(e).lower() else e))
    return {"done": done, "errors": errors[:20]}


def clean_copies(tokens, keep, seen):
    """Of recipes from the same post, delete all but the chosen one. The groups are looked up again, so nothing else can be deleted."""
    need_backup()
    done, errors = 0, []
    chosen = {(k.get("app"), str(k.get("id"))) for k in keep}
    for g in same_posts(all_recipes(tokens, seen)):
        if len([r for r in g if (r["app"], str(r["id"])) in chosen]) != 1:
            continue
        for r in g:
            if (r["app"], str(r["id"])) in chosen:
                continue
            try:
                api(r["app"], tokens[r["app"]], "DELETE", mealie_path(r["id"]) if r["app"] == "mealie" else "/api/recipe/%d/" % r["id"])
                done += 1
            except (Expired, Busy):
                raise
            except Problem as e:
                errors.append("%s: %s" % (r["name"], e))
    return {"done": done, "errors": errors[:20]}


# --- a file with recipes that were cleaned up elsewhere: {"format": "recipe-cleanup", "recipes": [...]}
def apply_plan(tokens, rows, seen):
    """Which recipes the file means. A recipe that is to be dropped is only deleted from an app that has the one to keep."""
    live, jobs, missing = all_recipes(tokens, seen), [], []
    uid = {r["uid"]: r for r in live if r["app"] == "mealie"}
    post = {}
    for r in sorted(live, key=lambda r: r["date"]):
        if r["source"]:
            post.setdefault((r["app"], post_key(r["source"])), []).append(r)
    info = {x["id"]: x for x in rows}

    def find(app, x):
        found = post.get((app, post_key(x["source"])), [])
        if app == "mealie":
            r = uid.get(x["id"])
            if r and post_key(r["source"]) == post_key(x["source"]):
                return [r]
            return [] if x.get("drop") or len(found) != 1 else found
        k = info.get(x.get("drop"))
        if k and post_key(k["source"]) == post_key(x["source"]):          # two recipes from one post: the first is the one to keep
            return found[1:]
        return found[:1] if not k else found
    for x in rows:
        k = info.get(x.get("drop"))
        for app in tokens:
            mine = find(app, x)
            stays = [r for r in find(app, k) if r not in mine] if k else []
            if not mine and not k:
                missing.append({"app": app, "name": x["name"]})
            for r in mine:
                jobs.append({"recipe": x["id"], "app": app, "id": r["id"], "name": r["name"], "url": r["url"], "do": "delete" if stays else "update", "keep": k["name"] if stays else ""})
    return {"jobs": sorted(jobs, key=lambda j: j["do"] != "delete"), "missing": missing}


def fingerprint(name, description, rows, steps):
    """To notice changes made since the export. Names of foods and units are left out, because merging duplicates changes them."""
    flat = lambda t: " ".join((t or "").split())
    return hashlib.sha256(json.dumps([flat(name), flat(description), [["%g" % round(q or 0, 2), flat(n)] for q, n in rows], [flat(t) for t in steps]], ensure_ascii=False).encode()).hexdigest()[:16]


def apply_job(tokens, job, x, force):
    need_backup()
    app, do = job["app"], job["do"]
    token = tokens[app]
    path = mealie_path(job["id"]) if app == "mealie" else "/api/recipe/%d/" % int(job["id"])
    code, d = api(app, token, "GET", path, ok=(200, 404))
    if code == 404:
        return {"gone": True}
    if post_key(d.get("orgURL") if app == "mealie" else d.get("source_url")) != post_key(x["source"]):
        raise Problem("This is not the recipe the file means, so it was left alone.")
    if do == "delete":
        api(app, token, "DELETE", path)
        return {"deleted": True}
    rows = [{"q": float(i.get("quantity") or 0), "u": str(i.get("unit") or "")[:60], "f": str(i.get("food") or "")[:128], "n": str(i.get("note") or "")[:500],
             "title": str(i.get("title") or "")[:200], "text": str(i.get("original") or "")[:500]} for i in x["ingredients"][:200]]
    steps = [{"title": str(t.get("title") or "")[:200], "text": str(t["text"])[:5000]} for t in x["steps"][:200]]
    n = {k: str(v) for k, v in (x.get("nutrition") or {}).items() if v}
    name, desc, servings = str(x["name"])[:128], str(x.get("description") or "")[:5000], max(0, float(x.get("servings") or 0))
    label, notes = str(x.get("yield") or "")[:32], [{"title": str(t.get("title") or "")[:200], "text": str(t["text"])[:5000]} for t in (x.get("notes") or [])[:20]]
    if app == "mealie":
        now = fingerprint(d["name"], d.get("description"), [(i.get("quantity"), i.get("note")) for i in d.get("recipeIngredient") or []], [t["text"] for t in d.get("recipeInstructions") or []])
        if now == fingerprint(name, desc, [(i["q"], i["n"]) for i in rows], [t["text"] for t in steps]):
            return {"same": True}
        before = x.get("before") or []               # as exported, or as an earlier cleanup file left it
        if now not in ([before] if isinstance(before, str) else before) and not force:
            return {"changed": True}
        old = links(d.get("recipeIngredient"))
        new = [mealie_row(token, i, i["text"], i["title"], exact=True) for i in rows]
        patch = {"name": name, "description": desc, "recipeIngredient": new, "recipeInstructions": [dict(t, summary="", ingredientReferences=[]) for t in steps], "recipeServings": servings,
                 "recipeYieldQuantity": servings if label else 0, "recipeYield": label,
                 "nutrition": dict(d.get("nutrition") or {}, **{{"calories": "calories", "protein": "proteinContent", "carbs": "carbohydrateContent", "fat": "fatContent", "fiber": "fiberContent"}[k]: v for k, v in n.items()})}
        if notes:
            patch["notes"] = notes
        if name == d["name"]:
            patch.pop("name")
        try:
            api(app, token, "PATCH", path, patch)
        except (Expired, Busy):
            raise
        except Problem as e:
            if "exist" in str(e).lower() and "name" in patch:
                return {"taken": name}
            raise
        return {"done": True, "old": sorted(old - links(new))}
    # Tandoor keeps steps and ingredients that are merely left out, and their foods with them. So the old ones are written over, and what is left is deleted.
    spare = [t["id"] for t in d.get("steps") or []]
    mine = [i["id"] for t in d.get("steps") or [] for i in t.get("ingredients") or []]
    old = links(i for t in d.get("steps") or [] for i in t.get("ingredients") or [])
    new = []
    for i in rows:
        base = {"food": None, "unit": None, "amount": 0, "note": "", "is_header": False, "no_amount": False, "original_text": i["text"]}
        if i["title"]:
            new.append(dict(base, note=i["title"][:256], is_header=True, no_amount=True, original_text=""))
        new.append(dict(base, **tandoor_row(i)))
    want = [(i["food"] or {}).get("name") for i in new]
    text = [{"title": "", "text": "\n\n".join("**%s**\n\n%s" % (t["title"], t["text"]) if t["title"] else t["text"] for t in notes)}] if notes and not steps else steps
    todo = [{"name": t["title"][:128], "instruction": t["text"], "ingredients": [] if k else new, "time": 0, "order": k, "show_as_header": False, "show_ingredients_table": True} for k, t in enumerate(text)]
    blank = {"food": None, "unit": None, "amount": 0, "note": "", "is_header": True, "no_amount": True, "original_text": ""}
    more_rows, more_steps = mine[len(new):], spare[len(todo):]
    new += [dict(blank) for _ in more_rows]
    for k, i in enumerate(new):
        i.update({"order": k}, **({"id": mine[k]} if k < len(mine) else {}))
    todo += [{"name": "", "instruction": "", "ingredients": [], "time": 0, "order": len(todo) + k} for k in range(len(more_steps))]
    for k, t in enumerate(todo[:len(spare)]):
        t["id"] = spare[k]
    _, d = api(app, token, "PATCH", path, {"name": name, "description": facts_line(desc, n), "servings": max(1, round(servings)), "servings_text": label, "steps": todo})
    for kind, ids in (("ingredient", more_rows), ("step", more_steps)):
        for i in ids:
            api(app, token, "DELETE", "/api/%s/%d/" % (kind, i))
    got = [i for t in d["steps"] for i in t["ingredients"]]
    for i, w in zip(sorted(got, key=lambda i: i["order"]), want):         # Tandoor finds "Chia seeds" for "chia seeds"
        if w and i["food"]["name"] != w and i["food"]["name"].lower() == w.lower():
            api(app, token, "PATCH", "/api/food/%d/" % i["food"]["id"], {"name": w, "plural_name": KITCHEN.plural(w)}, ok=None)
    return {"done": True, "old": sorted(old - links(got))}


def links(rows):
    """The foods and units some ingredients use: 'foods ID', 'units ID'"""
    return {"%s %s" % (kind, i[one]["id"]) for i in rows or [] for kind, one in (("foods", "food"), ("units", "unit")) if i.get(one)}


def clean_unused(tokens, app, items):
    """Foods and units the replaced ingredients used: delete those that no recipe and no shopping list uses any more"""
    need_backup()
    gone, token, listed = 0, tokens[app], set()
    if app == "mealie":
        _, d = api(app, token, "GET", "/api/households/shopping/items?perPage=-1")
        listed = {x.get(k) for x in (d or {}).get("items") or [] for k in ("foodId", "unitId")}
    for x in items[:50]:
        kind, i = str(x).split()
        if kind not in ("foods", "units"):
            continue
        if app == "tandoor":
            gone += drop_unused(token, kind[:-1], int(i))
            continue
        i = str(uuid.UUID(i))
        rule = urllib.parse.quote('recipeIngredient.%sId = "%s"' % (kind[:-1], i))
        _, d = api(app, token, "GET", "/api/recipes?perPage=1&queryFilter=" + rule)
        if i not in listed and (d or {}).get("total") == 0:
            gone += int(api(app, token, "DELETE", "/api/%s/%s" % (kind, i), ok=None)[0] == 200)
    KNOWN.clear()
    return {"gone": gone}


def clean(path, s, data):
    t, seen = s["tokens"], s.setdefault("sources", {})
    if path == "state":
        return {"backup": backup_age()}
    if path == "list":
        need_backup()
        seen.clear()
        return clean_list(t)
    if path == "check":
        return clean_check(t, seen)
    if path in ("split", "lines"):
        if "mealie" not in t:
            raise Problem("Sign in to Mealie first.")
        return clean_split(t["mealie"], data["slug"]) if path == "split" else clean_lines(t["mealie"], data["slug"], data["lines"])
    if path == "merge":
        return clean_merge(t, data["sets"])
    if path == "units" and "tandoor" in t:
        return clean_units(t["tandoor"], data["ids"])
    if path == "names":
        return clean_names(t, data["items"])
    if path == "copies":
        return clean_copies(t, data["keep"], seen)
    if path == "plan":
        need_backup()
        seen.clear()
        return apply_plan(t, data["recipes"][:5000], seen)
    if path == "apply":
        return apply_job(t, data["job"], data["recipe"], data.get("force") is True)
    if path == "unused" and data["app"] in t:
        return clean_unused(t, data["app"], data["ids"])
    raise Problem("Not found")


# ---------------------------------------------------------------------------
# PAPRIKA  (Paprika Recipe Manager 3 and later: a .paprikarecipes file is a ZIP of gzipped JSON files, one per recipe)
# The browser packs and unpacks the file, so its size does not matter here; this side turns one recipe into the other form.
# ---------------------------------------------------------------------------
DATA = os.environ.get("MT_DATA", "/data")
SHOW = {"tablespoon": "tbsp", "teaspoon": "tsp", "ounce": "oz", "pound": "lb", "gram": "g", "kilogram": "kg", "milliliter": "ml", "liter": "l", "fluid ounce": "fl oz"}
PLAIN_FRACTION = {"½": "1/2", "⅓": "1/3", "⅔": "2/3", "¼": "1/4", "¾": "3/4", "⅛": "1/8", "⅜": "3/8", "⅝": "5/8", "⅞": "7/8", "⅕": "1/5", "⅖": "2/5", "⅗": "3/5", "⅘": "4/5", "⅙": "1/6", "⅚": "5/6"}


def paprika_uid(recipe_id):
    """Always the same for the same Mealie recipe"""
    return str(uuid.uuid5(uuid.NAMESPACE_URL, "mealie-tandoor:" + recipe_id)).upper()


def address_key(url):
    """The same page, whichever way its address is written"""
    key = post_key(url)
    if not key or not re.match(r"https?://", key, re.I):
        return key
    u = urllib.parse.urlsplit(key)
    query = [(k, v) for k, v in urllib.parse.parse_qsl(u.query) if not re.match(r"utm_|fbclid|igsh|gclid", k)]
    return re.sub(r"^(?:www|m)\.", "", (u.hostname or "")) + u.path.rstrip("/") + ("?" + urllib.parse.urlencode(query) if query else "")


def name_key(name):
    return " ".join(re.findall(r"\w+", fold(re.sub(r"\s*\(\d+\)$", "", name or ""))))


def duration(s):
    """'1 hr 20 min', '45 minutes', 'PT1H20M', '1:30' -> minutes"""
    s = str(s or "").lower()
    m = re.match(r"^\s*(\d+):(\d\d)\s*$", s)
    if m:
        return int(m[1]) * 60 + int(m[2])
    h = re.search(r"(\d+(?:[.,]\d+)?)\s*h", s)
    n = re.search(r"(\d+)\s*m", s)
    total = (float(h[1].replace(",", ".")) * 60 if h else 0) + (int(n[1]) if n else 0)
    if not total and re.match(r"^\s*\d+\s*$", s):
        total = int(s)
    return min(9999, round(total))


def paprika_lines(text):
    """Paprika's own marks: **bold**, *italic*, [name](address), [photo:x], [recipe:x]"""
    text = re.sub(r"\[photo:[^\]]*\]", "", str(text or ""))
    text = re.sub(r"\[recipe:([^\]]*)\]", r"\1", text)
    text = re.sub(r"\[([^\]\n]+)\]\((?:https?://)?[^)\s]+\)", r"\1", text)
    text = re.sub(r"(?<![\w*])\*([^*\n]+)\*(?![\w*])", r"\1", text)
    out = []
    for ln in tidy(text).split("\n"):
        ln = plain(BULLET.sub("", ln))
        if ln:
            key = ln.rstrip(":").strip()
            head = len(ln) <= 60 and (ln.endswith(":") or key.upper() == key and key.lower() != key and len(key) > 3 and not re.search(r"\d", key))
            out.append((key.capitalize() if key.upper() == key else key) + ":" if head else ln)
    return out


def from_paprika(doc, us=True):
    """A recipe as Paprika wrote it -> the form the editor uses"""
    said = lambda k: tidy(str(doc.get(k) or ""))
    steps = []
    for ln in paprika_lines(doc.get("directions")):
        steps.append(ln if is_heading(ln) else re.sub(r"^(?:step\s*)?\d{1,2}\s*[.):]\s+(?=\S)", "", ln, flags=re.I))
    url = said("source_url")
    url = url if re.match(r"https?://\S+$", url) else ""
    source = said("source")
    notes = "\n".join(x.rstrip(":") if is_heading(x) else x for x in paprika_lines(doc.get("notes")))
    about = [" ".join(paprika_lines(doc.get("description"))), "Notes: " + notes if notes else "", "Source: " + source if source and not url else ""]
    facts = re.sub(r"\b(?:un)?(?:saturated|poly\w*|mono\w*|trans)[ -]*(?:un\w+ )?fats?\s*:?\s*[\d.,]+\s*m?g?|\bcalories from fat\s*:?\s*[\d.,]+", " ", said("nutritional_info"), flags=re.I)
    servings = said("servings")
    if re.fullmatch(r"\d+", servings):
        servings += " serving" if servings == "1" else " servings"
    servings = re.sub(r"^(?:serves|servings|makes|yields?)\s*:?\s*(\d.*)$", lambda m: m[1] + ("" if re.search(r"[a-z]", m[1], re.I) else " servings"), servings, flags=re.I)
    try:
        rating = max(0, min(5, int(doc.get("rating") or 0)))
    except (TypeError, ValueError):
        rating = 0
    r = {"name": tidy(str(doc.get("name") or "")).replace("\n", " ")[:250], "description": "\n\n".join(x for x in about if x)[:5000], "servings": servings[:100], "source": url[:500],
         "ingredients": paprika_lines(doc.get("ingredients"))[:400], "steps": steps[:400], "nutrition": nutrition(facts), "prep": duration(doc.get("prep_time")), "cook": duration(doc.get("cook_time")),
         "tags": [tidy(str(t))[:60] for t in (doc.get("categories") or []) if isinstance(t, str) and t.strip()][:30], "rating": rating,
         "doubts": [], "leftover": [], "extra": [], "caption": "\n\n".join(x for x in (said("ingredients"), said("directions"), said("notes")) if x), "image": ""}
    us_kitchen(r, us, check=False)
    return r


def paprika_known(live, r, uid):
    """-> (the recipe in this app that is the same one, or None; another one that only has the same name, or None)"""
    src, name, other = address_key(r["source"]), name_key(r["name"]), None
    for x in live:
        if x.get("uid") and paprika_uid(x["uid"]) == uid or src and address_key(x["source"]) == src:
            return x, None
        if name and name_key(x["name"]) == name:
            if not src or not x["source"]:
                return x, None
            other = x
    return None, other


def paprika_read(s, data):
    if "live" not in s:
        s["live"] = all_recipes(s["tokens"])
    r = from_paprika(data["recipe"], data.get("units") != "caption")
    targets, have = [], []
    for app in [a for a in s["tokens"] if a in (data.get("targets") or [])]:
        same, namesake = (None, None) if data.get("copy") else paprika_known([x for x in s["live"] if x["app"] == app], r, str(data["recipe"].get("uid") or "").upper())
        if same:
            have.append({"app": app, "name": same["name"]})
            continue
        targets.append(app)
        if namesake:
            r["doubts"].append("%s has another recipe with this name, from a different address." % TITLE[app])
    if not targets:
        return {"known": describe(have), "name": r["name"]}
    return dict(r, targets=targets, problems=to_check(r), duplicates=[])


def mealie_line(x):
    """One Mealie ingredient as a line that Paprika can scale: '1 1/2 cups milk (warm)'"""
    if x.get("referencedRecipe"):
        return x.get("display") or x["referencedRecipe"].get("name") or ""
    q, unit, food = x.get("quantity") or 0, x.get("unit") or {}, x.get("food") or {}
    note = (x.get("note") or "").strip()
    if not unit and not food:
        return ("%s %s" % (KITCHEN.show(q), note) if q and q != 1 else note).strip() or (x.get("originalText") or "").strip()
    number = re.sub(r"(\d*)([%s])" % "".join(PLAIN_FRACTION), lambda m: (m[1] + " " if m[1] else "") + PLAIN_FRACTION[m[2]], KITCHEN.show(q)) if q else ""
    u = SHOW.get(unit.get("name"), unit.get("name") or "")
    if q > 1 and u == unit.get("name"):
        u = unit.get("pluralName") or KITCHEN.plurals.get(u) or u
    f = (food.get("pluralName") if q > 1 and not unit else None) or food.get("name") or ""
    return " ".join(t for t in (number, u, f, "(%s)" % note if note and (food or unit) else note) if t)


def to_paprika(d):
    """A Mealie recipe -> Paprika's form, without the photo"""
    rows, steps = [], []
    for x in d.get("recipeIngredient") or []:
        if x.get("title"):
            rows.append(x["title"].rstrip(":") + ":")
        rows.append(mealie_line(x))
    for x in d.get("recipeInstructions") or []:
        if x.get("title"):
            steps.append(x["title"].rstrip(":") + ":")
        steps.append((x.get("text") or "").strip())
    n = d.get("nutrition") or {}
    facts = [(k, n.get(f), u) for k, f, u in (("Calories", "calories", ""), ("Protein", "proteinContent", " g"), ("Carbohydrates", "carbohydrateContent", " g"), ("Fat", "fatContent", " g"), ("Fiber", "fiberContent", " g"),
                                              ("Sugar", "sugarContent", " g"), ("Sodium", "sodiumContent", " mg"))]
    count = d.get("recipeYieldQuantity") or d.get("recipeServings") or 0
    label = (d.get("recipeYield") or "").strip()
    url = d.get("orgURL") or ""
    who = re.search(r"By @([\w.]+) on Instagram", d.get("description") or "")
    host = re.sub(r"^www\.", "", urllib.parse.urlsplit(url).hostname or "") if url else ""

    def spell(key):                                      # Mealie has a text, or seconds
        t = d.get(key)
        m = duration(t) if re.match(r"^P", str(t or "")) else 0 if t else round((d.get(key + "Seconds") or 0) / 60)
        return " ".join(x for x in ("%d hr" % (m // 60) if m >= 60 else "", "%d min" % (m % 60) if m % 60 else "") if x) if m else str(t or "")
    tags = [t["name"] for k in ("recipeCategory", "tags") for t in d.get(k) or []]
    doc = {"uid": paprika_uid(d["id"]), "name": d["name"], "ingredients": "\n".join(x for x in rows if x), "directions": "\n\n".join(x for x in steps if x), "description": d.get("description") or "",
           "notes": "\n\n".join("\n".join(t for t in ((x.get("title") or "").strip(), (x.get("text") or "").strip()) if t) for x in d.get("notes") or []),
           "nutritional_info": "\n".join("%s: %s%s" % (k, v, u if re.fullmatch(r"[\d.,\s]+", str(v)) else "") for k, v, u in facts if v),
           "servings": ("%g %s" % (count, label or ("serving" if count == 1 else "servings")) if count else label), "prep_time": spell("prepTime"), "cook_time": spell("performTime"),
           "total_time": spell("totalTime"), "difficulty": "", "source": "Instagram, @" + who[1] if who else host, "source_url": url, "image_url": None, "rating": max(0, min(5, round(d.get("rating") or 0))),
           "categories": list(dict.fromkeys(tags)), "created": (d.get("createdAt") or "")[:19].replace("T", " ") or time.strftime("%Y-%m-%d %H:%M:%S"),
           "photo": None, "photo_hash": None, "photo_large": None, "photo_data": None, "photos": [], "scale": None}
    doc["hash"] = hashlib.sha256(json.dumps([doc, d.get("image")], sort_keys=True).encode()).hexdigest().upper()
    return doc


def exported(new=None):
    """{Mealie recipe: what its last export looked like}. Survives restarts; it is part of the installer's backup."""
    path = os.path.join(DATA, "paprika-export.json")
    with LOCK:
        try:
            with open(path, encoding="utf-8") as f:
                old = json.load(f)
        except (OSError, ValueError):
            old = {}
        if new:
            old.update(new)
            try:
                with open(path + ".new", "w", encoding="utf-8") as f:
                    json.dump(old, f)
                os.replace(path + ".new", path)
            except OSError as e:
                raise Problem("The file is complete, but the importer could not remember what was exported (%s). The next export has everything again." % e.strerror)
    return old


def paprika(path, s, data):
    t = s["tokens"]
    if path == "start":
        s["live"] = all_recipes(t)
        return {"count": len(s["live"])}
    if path == "read":
        return paprika_read(s, data)
    if "mealie" not in t:
        raise Problem("Sign in to Mealie first: the export takes the recipes from there.")
    if path == "list":
        _, d = api("mealie", t["mealie"], "GET", "/api/recipes?perPage=-1&orderBy=name&orderDirection=asc")
        return {"recipes": [{"slug": x["slug"], "name": x["name"]} for x in (d or {}).get("items") or []], "before": len(exported())}
    if path == "card":
        code, d = api("mealie", t["mealie"], "GET", mealie_path(data["slug"]), ok=(200, 404))
        if code == 404:
            return {"skip": True}
        doc, last = to_paprika(d), exported().get(d["id"])
        if data.get("changed") and last == doc["hash"]:
            return {"skip": True}
        photo = ""
        if d.get("image"):
            code, _, raw = call(LOCAL, "GET", APPS["mealie"] + "/api/media/recipes/%s/images/original.webp" % d["id"], timeout=30, limit=MAX_IMAGE)
            photo = "data:image/%s;base64,%s" % (sniff(raw), base64.b64encode(raw).decode()) if code == 200 and sniff(raw) else ""
        return {"recipe": doc, "id": d["id"], "photo": photo, "again": bool(last) and last != doc["hash"]}
    if path == "done":
        exported({str(uuid.UUID(k)): str(v)[:64] for k, v in list(data["hashes"].items())[:20000]})
        return {}
    raise Problem("Not found")


# ---------------------------------------------------------------------------
# TERMINAL MODE  (the installer's menu runs this inside the container)
# stdin: user, password, target apps (one per line), then the text. After "login", user is @tokens and password its answer.
# ---------------------------------------------------------------------------
def to_doc(r, photo_url):
    bad = to_check(r)
    n = r["nutrition"]
    out = ["# Check the recipe, correct what is wrong, save and close the editor. Lines starting with # are ignored.",
           "# One ingredient or step per line. A line ending with : is a heading, such as  Crust:"]
    out += ["# !! " + b for b in bad]
    out += ["Name: " + r["name"], "Servings: " + r["servings"], "Source: " + r["source"], "Photo: " + photo_url,
            "Prep minutes: %s" % (r["prep"] or ""), "Cook minutes: %s" % (r["cook"] or ""),
            "Calories: " + n.get("calories", ""), "Protein: " + n.get("protein", ""), "Carbs: " + n.get("carbs", ""), "Fat: " + n.get("fat", ""), "Fiber: " + n.get("fiber", ""), "Tags:"]
    if r["tags"]:
        out.append("# hashtags found: " + ", ".join(r["tags"]))
    out += ["", "[Description]", r["description"], "", "[Ingredients]"] + r["ingredients"] + ["", "[Steps]"] + r["steps"]
    if r["leftover"] or bad:
        out += ["", "[Not used]"] + (r["leftover"] if not bad else r["caption"].split("\n"))
    return "\n".join(out) + "\n"


def from_doc(text):
    r, sec, photo = {"nutrition": {}, "ingredients": [], "steps": [], "tags": []}, "", ""
    desc = []
    for ln in text.split("\n"):
        ln = ln.strip()
        if ln.startswith("#"):
            continue
        m = re.match(r"^\[(description|ingredients|steps|not used)\]$", ln, re.I)
        if m:
            sec = m.group(1).lower()
        elif sec == "":
            k, _, v = ln.partition(":")
            k, v = k.strip().lower(), v.strip()
            if k in ("name", "servings", "source"):
                r[k] = v
            elif k == "photo":
                photo = v
            elif k in ("prep minutes", "cook minutes"):
                r[k.split()[0]] = v
            elif k in ("calories", "protein", "carbs", "fat", "fiber"):
                r["nutrition"][k] = v
            elif k == "tags":
                r["tags"] = [t.strip(" #") for t in v.split(",") if t.strip(" #")]
        elif sec == "description":
            desc.append(ln)
        elif sec in ("ingredients", "steps") and ln:
            r[sec].append(ln)
    r["description"] = "\n".join(desc).strip()
    return r, photo


def terminal(action):
    user, password, targets = (sys.stdin.readline().rstrip("\n") for _ in range(3))
    text = sys.stdin.read()
    targets = [t for t in targets.split() if t in APPS]
    if action == "split":
        for x in split_input(text):
            print(base64.b64encode(x["text"].encode()).decode(), x["source"] or "-")
        return 0
    tokens = {}
    if user == "@tokens":
        tokens = json.loads(base64.b64decode(password))
        targets = [t for t in targets if t in tokens]
    for app in targets if user != "@tokens" else []:
        tok = sign_in(app, user, password)
        if tok:
            tokens[app] = tok
        else:
            print("%s did not accept that user name and password." % TITLE[app], file=sys.stderr)
            return 4
    if action == "login":
        print(base64.b64encode(json.dumps(tokens).encode()).decode())
        return 0
    if action in ("read", "readnew", "readall"):         # readnew: only for the target apps that do not have it yet; readall: do not mention them
        wanted = {t: tokens[t] for t in targets}
        m = LINK.search(text)
        if action == "readnew" and m:
            copies = saved_copies(wanted, post_url(m.group(0)))
            if {c["app"] for c in copies} >= set(wanted):
                print(", ".join(describe(copies)))
                return 5
        r, _ = read_input(text, tokens)
        copies = saved_copies(wanted, r["source"])
        have = {c["app"] for c in copies}
        if action == "readnew" and have >= set(wanted):
            print(", ".join(describe(copies)))
            return 5
        if action == "read":
            for d in describe(copies):
                print("Already saved: " + d, file=sys.stderr)
        elif action == "readnew":
            print("# save to: " + " ".join(t for t in targets if t not in have))
        if r["leftover"]:
            print("# lines not used: %d" % len(r["leftover"]))
        sys.stdout.write(to_doc(r, r["image"]))
        return 3 if to_check(r) else 0
    r, photo_url = from_doc(text)
    results = save_all(tokens, targets, check_recipe(r), fetch_photo(photo_url), replace=action == "replace")
    for x in results:
        if x.get("error"):
            print(x["error"], file=sys.stderr)
        else:
            print("%s in %s: %s" % ("Replaced" if x["replaced"] else "Saved", x["title"], x["url"]))
            for w in x["warnings"]:
                print("%s: %s" % (x["title"], w), file=sys.stderr)
    return 4 if any(x.get("expired") for x in results) else 1 if any(x.get("error") for x in results) else 0


# ---------------------------------------------------------------------------
# WEB SERVER
# ---------------------------------------------------------------------------
SESSIONS, FAILS, LOCK = {}, {}, threading.Lock()
SESSION_DAYS = 14


def throttle(ip, failed=False):
    now = time.time()
    with LOCK:
        for k in [k for k, v in FAILS.items() if v[-1] < now - 600]:
            del FAILS[k]
        if failed:
            FAILS.setdefault(ip, []).append(now)
        return len([t for t in FAILS.get(ip, []) if t > now - 600]) >= 10


class Handler(http.server.BaseHTTPRequestHandler):
    server_version, sys_version, protocol_version = "recipe-importer", "", "HTTP/1.1"
    timeout = 60

    def log_message(self, fmt, *args):
        print("%s %s" % (self.client_ip(), re.sub(r"\?\S*", "", fmt % args)), flush=True)

    def client_ip(self):
        xff = self.headers.get("X-Forwarded-For", "") if getattr(self, "headers", None) else ""
        return xff.split(",")[-1].strip() if TRUST_XFF and xff else self.client_address[0]

    def send(self, code, body, ctype="application/json", extra=()):
        if not isinstance(body, bytes):
            body = json.dumps(body).encode() if ctype == "application/json" else body.encode()
        self.send_response(code)
        for k, v in (("Content-Type", ctype + "; charset=utf-8"), ("Content-Length", str(len(body))), ("Cache-Control", "no-store"),
                     ("X-Content-Type-Options", "nosniff"), ("Referrer-Policy", "no-referrer"),
                     ("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; manifest-src 'self'; form-action 'none'; base-uri 'none'; frame-ancestors 'none'"), *extra):
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def session(self):
        c = http.cookies.SimpleCookie()
        try:
            c.load(self.headers.get("Cookie", ""))
        except http.cookies.CookieError:
            pass
        sid = c["mt_import"].value if "mt_import" in c else ""
        with LOCK:
            for k in [k for k, v in SESSIONS.items() if v["until"] < time.time()]:
                del SESSIONS[k]
            return sid, SESSIONS.get(sid)

    def state(self, s):
        try:
            with open(NOTICE, encoding="utf-8") as f:
                notice = f.read(1000).strip()
        except OSError:
            notice = ""
        return {"version": VERSION, "delay": DELAY, "user": s["user"] if s else "", "notice": notice if s else "",
                "apps": [{"id": a, "title": TITLE[a], "on": bool(s and a in s["tokens"])} for a in APPS]}

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        if path == "/api/state":
            self.send(200, self.state(self.session()[1]))
        elif path == "/health":
            self.send(200, {"ok": True})
        elif path in FILES:
            self.send(200, FILES[path][1], FILES[path][0])
        else:
            self.send(404, {"error": "Not found"})

    def do_POST(self):
        try:
            size = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            size = -1
        # The custom header cannot be sent from another website without permission, which is never given
        if size < 0 or size > MAX_BODY or self.headers.get("X-Requested-With") != "recipe-importer":
            self.close_connection = True
            return self.send(413 if size > MAX_BODY else 400, {"error": "Request refused."})
        try:
            data = json.loads(self.rfile.read(size) or b"{}")
            if not isinstance(data, dict):
                raise ValueError
        except ValueError:
            return self.send(400, {"error": "Request not understood."})
        sid, s = self.session()
        path = urllib.parse.urlsplit(self.path).path
        try:
            if path == "/api/login":
                return self.login(sid, s, data)
            if not s:
                return self.send(401, {"error": "Please sign in."})
            if path == "/api/logout":
                with LOCK:
                    SESSIONS.pop(sid, None)
                return self.send(200, self.state(None))
            if path == "/api/split":
                return self.send(200, {"items": split_input(str(data.get("text") or ""))})
            if path == "/api/read":
                text = str(data.get("text") or "")
                # one of several links: apps that have the recipe already are left out, before Instagram is asked
                wanted = {a: t for a, t in s["tokens"].items() if a in (data.get("batch") or [])}
                m = LINK.search(text)
                if data.get("batch") and not wanted:
                    raise Problem("Choose at least one app you are signed in to.")
                mode = data.get("mode") or "skip"
                if wanted and m and mode == "skip":
                    copies = saved_copies(wanted, post_url(m.group(0)))
                    if {c["app"] for c in copies} >= set(wanted):
                        return self.send(200, {"known": describe(copies)})
                r, photo = read_input(text, s["tokens"], data.get("units") != "caption")
                r["photo"] = "data:image/%s;base64,%s" % (sniff(photo), base64.b64encode(photo).decode()) if photo else ""
                copies = saved_copies(s["tokens"], r["source"])
                r["problems"], r["duplicates"] = to_check(r), describe(copies)
                r["targets"] = list(wanted)
                if wanted and mode == "skip":
                    r["targets"] = [a for a in wanted if a not in {c["app"] for c in copies}]
                    if not r["targets"]:
                        return self.send(200, {"known": describe([c for c in copies if c["app"] in wanted])})
                return self.send(200, r)
            if path.startswith("/api/paprika/"):
                return self.send(200, paprika(path[13:], s, data))
            if path.startswith("/api/clean/"):
                return self.send(200, clean(path[11:], s, data))
            if path == "/api/save":
                targets = [a for a in APPS if a in (data.get("targets") or [])]
                if not targets:
                    raise Problem("Choose at least one app to save to.")
                photo = b""
                if data.get("photo"):
                    m = re.match(r"data:image/[\w+.-]+;base64,(.+)$", str(data["photo"]), re.S)
                    try:
                        photo = base64.b64decode(m.group(1), validate=True) if m else b""
                    except ValueError:
                        photo = b""
                    if not sniff(photo) or len(photo) > MAX_IMAGE:
                        raise Problem("The photo must be a JPEG, PNG, GIF or WebP file of at most 8 MB.")
                recipe = check_recipe(data.get("recipe") or {})
                results = save_all(s["tokens"], targets, recipe, photo, replace=data.get("replace") is True)
                if "live" in s:                          # so a Paprika file that has the recipe twice is noticed
                    s["live"] += [{"app": x["app"], "id": "", "name": recipe["name"], "source": recipe["source"]} for x in results if not x.get("error")]
                for x in results:
                    if x.get("expired"):
                        s["tokens"].pop(x["app"], None)
                return self.send(200, {"results": results, "state": self.state(s)})
            return self.send(404, {"error": "Not found"})
        except Expired as e:
            if s:
                s["tokens"].pop(e.app, None)
            self.send(409, {"error": str(e), "state": self.state(s)})
        except Busy as e:
            self.send(429, {"error": str(e)})
        except Problem as e:
            self.send(422, {"error": str(e)})
        except (KeyError, TypeError, ValueError, AttributeError, IndexError) as e:
            print("unexpected: %s: %s" % (type(e).__name__, e), flush=True)
            self.send(500, {"error": "Something in the answer was not as expected. The importer's log has the details."})

    def login(self, sid, s, data):
        ip = self.client_ip()
        if throttle(ip):
            return self.send(429, {"error": "Too many attempts. Wait ten minutes."})
        user, password = str(data.get("user") or "").strip(), str(data.get("password") or "")
        want = [a for a in APPS if data.get("app") in (None, "", a)]
        if not user or not password:
            raise Problem("Enter your user name and password.")
        tokens, errors = {}, []
        for a in want:
            try:
                tok = sign_in(a, user, password)
                if tok:
                    tokens[a] = tok
            except Problem as e:
                errors.append(str(e))
        if not tokens:
            throttle(ip, failed=True)
            return self.send(403, {"error": " ".join(errors) or "%s did not accept that user name and password." % " and ".join(TITLE[a] for a in want)})
        with LOCK:
            old = SESSIONS.pop(sid, None) if s else None
            sid = secrets.token_urlsafe(32)
            s = SESSIONS[sid] = {"user": old["user"] if old else user, "tokens": {**(old["tokens"] if old else {}), **tokens}, "until": time.time() + SESSION_DAYS * 86400}
        secure = "; Secure" if self.headers.get("X-Forwarded-Proto", "").split(",")[0].strip() == "https" else ""
        self.send(200, self.state(s), extra=[("Set-Cookie", "mt_import=%s; Path=/; HttpOnly; SameSite=Lax; Max-Age=%d%s" % (sid, SESSION_DAYS * 86400, secure))])


PAGE = """<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Recipe importer</title><link rel="stylesheet" href="/app.css"><link rel="icon" href="/icon.svg"><link rel="manifest" href="/manifest.webmanifest">
<meta name="theme-color" content="#1f5c4d"></head><body>
<header><h1>Recipe importer</h1><nav id="who" hidden><span id="apps"></span><button id="logout" class="link" type="button">Sign out</button></nav></header>
<main>
<p id="notice" class="bar warn" role="status" hidden></p>
<p id="error" class="bar bad" role="alert" hidden></p>
<section id="login" hidden><h2 id="loginTitle">Sign in</h2><p id="loginHelp"></p>
<form id="loginForm"><label>User name or email<input id="user" autocomplete="username" autocapitalize="none" required></label>
<label>Password<input id="password" type="password" autocomplete="current-password" required></label>
<div class="row"><button>Sign in</button><button id="loginCancel" class="quiet" type="button" hidden>Cancel</button></div></form></section>
<section id="paste" hidden><h2>Instagram links or a caption</h2>
<form id="readForm"><textarea id="text" rows="5" aria-label="Instagram links or a caption" placeholder="https://www.instagram.com/reel/..."></textarea>
<div class="row"><button>Read recipe</button><span class="hint">Several links: one per line. If a link alone does not work, paste its caption below it.</span></div>
<label class="inline">Amounts <select id="units"><option value="us">US: cups, ounces, °F</option><option value="caption">As in the caption</option></select></label></form></section>
<section id="toClean" hidden><h2>Recipes you already have</h2><p class="hint">Split ingredients into amount, unit and food, and fix duplicates, wrong units and bad names.</p><div class="row"><button id="openClean" class="quiet" type="button">Clean up recipes</button></div></section>
<section id="pap" hidden><h2>Paprika Recipe Manager</h2>
<h3>From Paprika</h3><p class="hint">In Paprika, export your recipes as <b>Paprika Recipe Format</b>, then choose that file here. Recipes you already have are skipped, clear ones are saved, and the rest are shown for you to check.</p>
<div class="row"><label class="file">Choose Paprika file<input id="papFile" type="file" accept=".paprikarecipes,.paprikarecipe,application/zip"></label></div>
<h3>To Paprika</h3><p class="hint">Makes a file from the recipes in Mealie. Open it in Paprika with Import.</p>
<div class="row"><select id="papWhat" aria-label="What to export"><option value="changed">New and changed since the last export</option><option value="all">All recipes</option></select><button id="papGo" class="quiet" type="button">Make the file</button><button id="papStop" class="quiet" type="button" hidden>Stop</button></div>
<progress id="papBar" value="0" max="1" aria-label="Recipes done" hidden></progress><p id="papStatus" role="status"></p><div id="papNotes"></div></section>
<div id="clean" hidden>
<section><h2>Clean up recipes</h2><p id="backup" class="bar"></p>
<p id="cleanHelp" class="hint">Splits every Mealie ingredient that is still plain text. Clear lines are saved at once; you check the doubtful ones. After that it lists duplicates, wrong units and bad names, and changes those only when you say so.</p>
<progress id="cleanBar" value="0" max="1" aria-label="Recipes done" hidden></progress><p id="cleanStatus" role="status"></p>
<div class="row"><button id="cleanStart" type="button">Start</button><button id="cleanStop" class="quiet" type="button" hidden>Stop</button><button id="cleanEnd" class="quiet" type="button">Back to import</button></div></section>
<section id="fileBox"><h2>Apply a cleaned-up recipe file</h2><p class="hint">Changes the recipes named in the file in place: photos, tags, ratings and meal plans stay. You see what will happen before anything changes. Recipes you edited in Mealie since the export are left alone; in Tandoor, edits to these recipes are replaced.</p>
<div class="row"><label class="file">Choose file<input id="cleanFile" type="file" accept=".json,application/json"></label></div><div id="plan"></div></section>
<div id="parts"></div></div>
<section id="batch" hidden><h2 id="batchTitle" role="status"></h2><progress id="bar" value="0" max="1" aria-label="Links done"></progress>
<fieldset id="batchTargets"><legend>Save to</legend></fieldset><fieldset id="batchMode"><legend>Recipes I already have</legend><label><input type="radio" name="mode" value="skip" checked> Skip</label><label><input type="radio" name="mode" value="replace"> Replace</label></fieldset><p id="batchHelp" class="hint"></p>
<div class="row"><button id="start" type="button">Start</button><button id="retry" class="quiet" type="button" hidden>Retry failed links</button><button id="stop" class="quiet" type="button" hidden>Stop</button><button id="batchEnd" class="quiet" type="button">Start over</button></div>
<ol id="items"></ol></section>
<section id="done" hidden><h2>Result</h2><ul id="results"></ul><div class="row"><button id="again" type="button">Import another</button></div></section>
<form id="edit" hidden>
<h2 id="fixTitle" hidden></h2><p id="problems" class="bar warn" hidden></p><div id="dupBox" class="bar warn" hidden><p id="dups"></p><label><input type="radio" name="dup" value="replace"> Replace it, including any changes made to it</label><label><input type="radio" name="dup" value="copy"> Save another copy</label></div>
<div class="cols"><div>
<label>Name<input id="name" maxlength="250"></label>
<div class="grid"><label>Servings<input id="servings"></label><label>Prep, minutes<input id="prep" inputmode="numeric"></label><label>Cook, minutes<input id="cook" inputmode="numeric"></label></div>
<label>Ingredients <small>one per line; a line ending with : is a heading</small><textarea id="ingredients" rows="12"></textarea></label>
<label>Steps <small>one per line</small><textarea id="steps" rows="12"></textarea></label>
<label>Description<textarea id="description" rows="3"></textarea></label>
<div class="grid"><label>Calories<input id="calories" inputmode="decimal"></label><label>Protein, g<input id="protein" inputmode="decimal"></label><label>Carbs, g<input id="carbs" inputmode="decimal"></label><label>Fat, g<input id="fat" inputmode="decimal"></label><label>Fiber, g<input id="fiber" inputmode="decimal"></label></div>
<label>Tags <small>separated by commas</small><input id="tags"></label><button id="useTags" class="link" type="button" hidden></button>
<label>Source<input id="source"></label>
</div><aside>
<div id="photoBox"><img id="photo" alt="Recipe photo" hidden><div class="row"><label class="file">Choose photo<input id="file" type="file" accept="image/jpeg,image/png,image/webp,image/gif"></label><button id="noPhoto" class="link" type="button" hidden>Remove photo</button></div></div>
<h3>Not used</h3><p id="leftover" class="orig"></p>
<h3>Original</h3><p id="caption" class="orig"></p>
</aside></div>
<div class="save"><fieldset id="targets"><legend>Save to</legend></fieldset><button id="saveBtn">Save recipe</button><button id="cancel" class="quiet" type="button">Start over</button><button id="halt" class="link" type="button" hidden>Stop</button></div>
</form>
</main><footer id="foot"></footer><script src="/app.js"></script></body></html>"""

CSS = """:root{--bg:#f4f6f4;--card:#fff;--ink:#1c2522;--dim:#5b6863;--line:#cfd8d3;--main:#1f5c4d;--on:#fff;--warn:#fff1cc;--wi:#5c4300;--bad:#fbdedb;--bi:#7c1c13;--ok:#dcefe5;--oi:#17493a}
@media(prefers-color-scheme:dark){:root{--bg:#141a18;--card:#1d2523;--ink:#e6ece9;--dim:#9fada7;--line:#3a4642;--main:#7cc9b3;--on:#10201b;--warn:#4a3a0c;--wi:#ffe6a3;--bad:#51201b;--bi:#ffc9c3;--ok:#1f3f34;--oi:#bfe8d8}}
*{box-sizing:border-box}[hidden]{display:none!important}
body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.5 system-ui,sans-serif}
header{display:flex;flex-wrap:wrap;gap:.25rem 1rem;align-items:center;justify-content:space-between;padding:.75rem 1rem;background:var(--card);border-bottom:1px solid var(--line)}
h1{font-size:1.15rem;margin:0}h2{font-size:1.1rem;margin:0 0 .5rem}h3{font-size:.95rem;margin:1.25rem 0 .25rem}
#apps{display:flex;flex-wrap:wrap;gap:.25rem 1rem}nav{display:flex;flex-wrap:wrap;gap:.75rem;align-items:center;font-size:.9rem;color:var(--dim)}
main{max-width:70rem;margin:0 auto;padding:1rem}section{max-width:44rem;background:var(--card);border:1px solid var(--line);border-radius:8px;padding:1rem;margin-bottom:1rem}
label{display:block;margin:0 0 .85rem;font-weight:600;font-size:.92rem}small{font-weight:400;color:var(--dim)}
input,textarea{display:block;width:100%;margin-top:.25rem;padding:.55rem .65rem;font:inherit;font-weight:400;color:var(--ink);background:var(--card);border:1px solid var(--line);border-radius:6px}
textarea{resize:vertical;line-height:1.55}
:focus-visible{outline:2px solid var(--main);outline-offset:1px}
button,.file{font:inherit;font-weight:600;min-height:2.75rem;padding:.5rem 1rem;border-radius:6px;border:1px solid var(--main);background:var(--main);color:var(--on);cursor:pointer}
button:disabled{opacity:.6;cursor:wait}.quiet,.file{background:transparent;color:var(--main)}.link{background:none;border:0;color:var(--main);padding:.25rem;text-decoration:underline;font-weight:400}
.file{display:inline-flex;align-items:center;margin:0;position:relative}.file input{position:absolute;inset:0;opacity:0;cursor:pointer;margin:0}.file:focus-within{outline:2px solid var(--main);outline-offset:1px}
.row{display:flex;flex-wrap:wrap;gap:.5rem .75rem;align-items:center;margin-top:.6rem}.hint{color:var(--dim);font-size:.9rem}
.bar{padding:.65rem .85rem;border-radius:6px;margin:0 0 1rem}.warn{background:var(--warn);color:var(--wi)}.bad{background:var(--bad);color:var(--bi)}.good{background:var(--ok);color:var(--oi)}
.cols{display:grid;grid-template-columns:minmax(0,3fr) minmax(0,2fr);gap:1.5rem}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(7rem,1fr));gap:0 .75rem;align-items:end}
#photo{display:block;max-width:100%;max-height:20rem;border-radius:6px}.orig{white-space:pre-wrap;overflow-wrap:anywhere;font-size:.9rem;color:var(--dim);margin:0;user-select:text}
.save{position:sticky;bottom:0;display:flex;flex-wrap:wrap;gap:.5rem 1rem;align-items:center;background:var(--bg);border-top:1px solid var(--line);padding:.75rem 0}
fieldset{border:0;margin:0;padding:0;display:flex;flex-wrap:wrap;gap:0 1rem;align-items:center}legend{float:left;font-weight:600;margin-right:1rem}
fieldset label{display:flex;gap:.4rem;align-items:center;margin:0;min-height:2.75rem;font-weight:400}fieldset input{width:1.15rem;height:1.15rem;margin:0}
progress{display:block;width:100%;height:.6rem;accent-color:var(--main);margin:.25rem 0 .75rem}
#items{margin:1rem 0 0;padding:0;list-style:none}#items li{border-top:1px solid var(--line);padding:.6rem 0;overflow-wrap:anywhere}#items .st{display:block;font-size:.9rem;color:var(--dim)}#items li.bad{background:none}#items li.bad .st{color:var(--bi);background:var(--bad);border-radius:6px;padding:.3rem .55rem;margin-top:.25rem}#items .now{font-weight:600;color:var(--main)}#items button{min-height:2.5rem;font-size:.92rem}
#dups{margin:0 0 .35rem}#dupBox label{display:flex;gap:.5rem;align-items:center;margin:0;min-height:2.5rem;font-weight:400}#dupBox input{width:1.15rem;height:1.15rem;margin:0;flex:none}
#parts section{max-width:none}#parts ul{margin:.5rem 0;padding:0;list-style:none}#parts li{border-top:1px solid var(--line);padding:.6rem 0;overflow-wrap:anywhere}#parts .was{margin:0 0 .35rem;font-weight:600}#parts .sub{color:var(--dim);font-size:.9rem;font-weight:400}
.line{display:grid;grid-template-columns:6rem 8rem minmax(0,2fr) minmax(0,3fr) auto;gap:0 .6rem;align-items:end}.line label{margin:0;font-weight:400}.pick{display:flex;gap:.55rem;align-items:flex-start;margin:0;font-weight:400;min-height:2.25rem}.pick input{width:1.15rem;height:1.15rem;margin:.2rem 0 0;flex:none}.off{opacity:.55}
select{max-width:100%;font:inherit;color:var(--ink);background:var(--card);border:1px solid var(--line);border-radius:6px;padding:.5rem .65rem;min-height:2.75rem}.inline{display:flex;flex-wrap:wrap;gap:.35rem .75rem;align-items:center;margin:.75rem 0 0}details{margin:.35rem 0 .75rem}summary{cursor:pointer;min-height:2rem;color:var(--main)}#plan ul{margin:.5rem 0;padding-left:1.25rem}#plan li{overflow-wrap:anywhere}
a{color:var(--main)}footer{text-align:center;color:var(--dim);font-size:.85rem;padding:1rem}
@media(max-width:48rem){.line{grid-template-columns:1fr 1fr}.line label:nth-child(n+3){grid-column:1/-1}.cols{grid-template-columns:minmax(0,1fr)}}"""

JS = r"""'use strict';
const $=id=>document.getElementById(id);let st={apps:[]},photo='',loginApp='',busy=false,batch=null,fixing=null,cleaning=false;
const show=(id,on)=>{$(id).hidden=!on};
function msg(id,t){$(id).textContent=t||'';show(id,!!t)}
async function post(path,data){let r;try{r=await fetch(path,{method:'POST',headers:{'Content-Type':'application/json','X-Requested-With':'recipe-importer'},body:JSON.stringify(data||{})})}
 catch(e){throw new Error('The importer does not answer. Check your connection and try again.')}
 let d={};try{d=await r.json()}catch(e){}
 if(d.state)state(d.state);if(r.status===401){st.user='';view()}
 if(!r.ok){const e=new Error(d.error||'Error '+r.status);e.signin=r.status===401||r.status===409;e.pause=r.status===429;throw e}return d}
async function work(btn,label,fn){if(busy)return;busy=true;const old=btn.textContent;btn.textContent=label;btn.disabled=true;msg('error','');
 try{await fn()}catch(e){msg('error',e.message);window.scrollTo(0,0)}finally{busy=false;btn.textContent=old;btn.disabled=false}}
function state(s){st=s;view()}
function view(){const on=!!st.user;show('who',on);show('login',!on||!!loginApp);show('paste',on&&!batch&&!cleaning);show('toClean',on&&!batch&&!cleaning);show('pap',on&&!batch&&!cleaning);show('clean',on&&cleaning);show('batch',on&&!!batch);if(!on){show('done',false)}
 msg('notice',st.notice);$('foot').textContent='Recipe importer '+st.version;
 const names=st.apps.map(a=>a.title);const la=st.apps.find(a=>a.id===loginApp);
 $('loginTitle').textContent=la?'Sign in to '+la.title:'Sign in';
 $('loginHelp').textContent=la?'':'Use your '+names.join(' or ')+' account.';show('loginCancel',!!la);
 const box=$('apps');box.textContent='';st.apps.forEach(a=>{if(a.on){const s=document.createElement('span');s.textContent=a.title+' connected';box.append(s)}
  else{const b=document.createElement('button');b.type='button';b.className='link';b.textContent='Sign in to '+a.title;b.onclick=()=>{loginApp=a.id;view();$('user').focus()};box.append(b)}});
 ['targets','batchTargets'].forEach(id=>{const t=$(id),pref=prefs(),was=Object.fromEntries([...t.querySelectorAll('input[data-on]')].map(i=>[i.value,i.checked]));t.querySelectorAll('label').forEach(x=>x.remove());
 st.apps.forEach(a=>{const l=document.createElement('label'),i=document.createElement('input');i.type='checkbox';i.value=a.id;i.disabled=!a.on;if(a.on)i.dataset.on=1;i.checked=a.on&&(was[a.id]??pref[a.id]??true);l.append(i,a.title+(a.on?'':' (not signed in)'));t.append(l)})})}
function prefs(){try{return JSON.parse(localStorage.getItem('targets')||'{}')}catch(e){return{}}}
function keep(targets){try{localStorage.setItem('targets',JSON.stringify({...prefs(),...Object.fromEntries(st.apps.filter(a=>a.on).map(a=>[a.id,targets.includes(a.id)]))}))}catch(e){}}
const chosen=id=>[...$(id).querySelectorAll('input:checked')].map(i=>i.value);
$('loginForm').onsubmit=e=>{e.preventDefault();work(e.submitter||e.target.querySelector('button'),'Signing in...',async()=>{const s=await post('/api/login',{user:$('user').value,password:$('password').value,app:loginApp});$('password').value='';loginApp='';state(s);setTimeout(shared)})};
$('loginCancel').onclick=()=>{loginApp='';msg('error','');view()};
$('logout').onclick=()=>work($('logout'),'Signing out...',async()=>{state(await post('/api/logout'));reset()});
function tick(){const p=prefs();['targets','batchTargets'].forEach(id=>$(id).querySelectorAll('input[data-on]').forEach(i=>i.checked=p[i.value]??true))}
function reset(){batch=null;fixing=null;show('fixTitle',false);$('cancel').textContent='Start over';view();tick();show('edit',false);show('done',false);$('text').value='';msg('error','');setPhoto('')}
function setPhoto(p){photo=p;show('photo',!!p);show('noPhoto',!!p);if(p)$('photo').src=p;else $('photo').removeAttribute('src');$('file').value=''}
const F=['name','servings','description','source'];
$('readForm').onsubmit=e=>{e.preventDefault();work(e.submitter||e.target.querySelector('button'),'Reading...',async()=>{const text=$('text').value,s=await post('/api/split',{text});
 if(s.items.length>1){openBatch(s.items);return}
 fill(await post('/api/read',{text,units:units()}))})};
const units=()=>$('units').value;$('units').onchange=()=>{try{localStorage.setItem('units',units())}catch(e){}};try{$('units').value=localStorage.getItem('units')==='caption'?'caption':'us'}catch(e){}
function fill(r){F.forEach(k=>$(k).value=r[k]||'');['prep','cook'].forEach(k=>$(k).value=r[k]||'');['calories','protein','carbs','fat','fiber'].forEach(k=>$(k).value=(r.nutrition||{})[k]||'');
 $('ingredients').value=r.ingredients.join('\n');$('steps').value=r.steps.join('\n');$('tags').value='';
 const u=$('useTags');show('useTags',r.tags.length>0);u.textContent='Use the hashtags: '+r.tags.join(', ');u.onclick=()=>{$('tags').value=r.tags.join(', ');show('useTags',false)};
 $('leftover').textContent=[...r.leftover,...(r.extra.length?[(r.leftover.length?'\n':'')+'Left out on purpose:',...r.extra]:[])].join('\n')||'Everything was placed.';$('caption').textContent=r.caption;setPhoto(r.photo);
 msg('problems',r.problems.length?r.problems.join(' ')+' Correct it below; the original is beside or under the form.':'');
 $('dups').textContent='Already saved from this link: '+r.duplicates.join(', ');show('dupBox',r.duplicates.length>0);document.querySelectorAll('#dupBox label').forEach(l=>l.hidden=false);document.querySelectorAll('input[name=dup]').forEach(i=>i.checked=false);
 show('done',false);show('edit',true);$('edit').scrollIntoView({block:'start'})}
$('file').onchange=()=>{const f=$('file').files[0];if(!f)return;if(f.size>8*1024*1024){msg('error','The photo must be at most 8 MB.');return}const r=new FileReader();r.onload=()=>setPhoto(r.result);r.readAsDataURL(f)};
$('noPhoto').onclick=()=>setPhoto('');
$('cancel').onclick=()=>{if(fixing){fixing('skip');return}reset();window.scrollTo(0,0)};$('again').onclick=()=>{reset();$('text').focus()};
$('edit').onsubmit=e=>{e.preventDefault();const targets=chosen('targets'),dup=document.querySelector('input[name=dup]:checked');if(!fixing&&!$('dupBox').hidden&&!dup){msg('error','You already have this recipe. Choose Replace or Save another copy.');window.scrollTo(0,0);return}const replace=fixing?batch.mode==='replace':!!dup&&dup.value==='replace';
 work($('saveBtn'),'Saving...',async()=>{const v=k=>$(k).value;const recipe={nutrition:{}};[...F,'prep','cook','ingredients','steps'].forEach(k=>recipe[k]=v(k));['calories','protein','carbs','fat','fiber'].forEach(k=>recipe.nutrition[k]=v(k));recipe.tags=v('tags').split(',').map(s=>s.trim()).filter(Boolean);recipe.rating=fixing?rating:0;
 const d=await post('/api/save',{recipe,targets,photo,replace});
 if(fixing){const it=batch.now;note(it,d.results);d.results.forEach(x=>{if(!x.error){const i=$('targets').querySelector('input[value='+x.app+']');if(i)i.checked=false}});
  const bad=d.results.filter(x=>x.error);if(bad.some(x=>x.expired)){fixing('signin');return}if(bad.length)throw new Error(bad.map(x=>x.error).join(' '));fixing('saved');return}
 keep(targets);
 const ul=$('results');ul.textContent='';let bad=0;d.results.forEach(x=>{const li=document.createElement('li');if(x.error){bad++;li.textContent=x.error}else{const a=document.createElement('a');a.href=x.url;a.target='_blank';a.rel='noopener';a.textContent='Open in '+x.title;li.append(x.replaced?'Replaced. ':'Saved. ',a);x.warnings.forEach(w=>li.append(' Note: '+w+'.'))}ul.append(li);
  if(!x.error){const i=$('targets').querySelector('input[value='+x.app+']');if(i)i.checked=false}});
 show('done',true);if(!bad){show('edit',false)}window.scrollTo(0,0)})};
// ---- clean up: ingredients of all recipes first, then the lists that need a decision
let halt=false;const plural=(n,w)=>n+' '+w+(n===1?'':'s');
async function backupLine(){const b=(await post('/api/clean/state')).backup,p=$('backup'),ok=b!==null&&b<86400;p.className='bar '+(ok?'good':'warn');
 p.textContent=ok?'Last backup: '+(b<120?'just now':b<7200?Math.round(b/60)+' minutes ago':Math.round(b/3600)+' hours ago')+'. You can go back to it.':'Make a backup first. On the host, run: sudo mealie-tandoor --clean-recipes';$('cleanStart').disabled=!ok;return ok}
function openClean(){cleaning=true;show('edit',false);show('done',false);$('parts').textContent='';$('plan').textContent='';$('cleanStatus').textContent='';show('cleanBar',false);$('cleanStart').textContent='Start';view();window.scrollTo(0,0);backupLine().catch(e=>msg('error',e.message))}
$('openClean').onclick=openClean;$('cleanEnd').onclick=()=>{cleaning=false;msg('error','');history.replaceState(null,'','/');view();window.scrollTo(0,0)};$('cleanStop').onclick=()=>{halt=true};
document.addEventListener('visibilitychange',()=>{if(!document.hidden&&cleaning&&!busy&&st.user)backupLine().catch(()=>{})});
function part(title,help){const s=el('section');s.append(el('h2',title));if(help)s.append(el('p',help,'hint'));$('parts').append(s);return s}
function finish(s,btn,fn){const row=el('div','','row'),b=el('button',btn),n=el('span','','hint');b.type='button';n.setAttribute('role','status');row.append(b,n);s.append(row);
 b.onclick=()=>work(b,'Saving...',async()=>{const d=await fn(n);if(d){s.querySelectorAll('ul').forEach(x=>x.remove());b.remove();n.textContent=d.text;(d.errors||[]).forEach(e=>s.append(el('p',e,'bar bad')))}})}
$('cleanStart').onclick=()=>work($('cleanStart'),'Working...',async()=>{if(!await backupLine())return;halt=false;$('parts').textContent='';show('cleanStop',true);show('cleanEnd',false);show('cleanBar',true);const bar=$('cleanBar'),say=t=>$('cleanStatus').textContent=t;let done=0,at=0;const doubt=[],failed=[];
 try{say('Listing your recipes...');const all=await post('/api/clean/list'),M=all.mealie;bar.value=0;bar.max=M.length||1;
  for(const r of M){if(halt)break;say('Recipe '+(at+1)+' of '+M.length+': '+r.name);
   try{const d=await post('/api/clean/split',{slug:r.id});done+=d.done;if(d.doubt.length)doubt.push({r,lines:d.doubt})}catch(e){if(e.signin||e.pause)throw e;failed.push(r.name+': '+e.message)}bar.value=++at}
  const lines=doubt.reduce((n,x)=>n+x.lines.length,0);if(lines)doubtful(doubt,lines);if(failed.length){const s=part(plural(failed.length,'recipe')+' could not be read');const u=el('ul');failed.forEach(f=>u.append(el('li',f)));s.append(u)}
  const sum=(M.length?plural(done,'ingredient')+' split in '+plural(at,'recipe')+'; '+(lines?plural(lines,'line')+' to check below':'nothing to check')+'.':'');
  if(halt){say('Stopped after '+at+' of '+M.length+'. '+sum+' Start again to go on: finished lines are skipped.');return}
  say(sum+' Looking for duplicates, wrong units and bad names...');const c=await post('/api/clean/check');rest(c);
  say(sum+(c.twins.length+c.units.length+c.names.length+c.copies.length?'':' No duplicates, wrong units or bad names found.'))
 }catch(e){say('Stopped after '+at+' recipes. '+plural(done,'ingredient')+' split so far.');throw e}finally{show('cleanStop',false);show('cleanEnd',true);backupLine().catch(()=>{})}}).then(()=>{$('cleanStart').textContent='Check again'});
// ---- a file with cleaned-up recipes: plan first, then one recipe after the other
function details(parent,label,items){if(!items.length)return;const d=el('details'),u=el('ul');d.append(el('summary',label));items.forEach(t=>u.append(el('li',t)));d.append(u);parent.append(d)}
$('cleanFile').onchange=()=>{const f=$('cleanFile').files[0],box=$('plan');if(!f)return;work($('cleanStart'),'Working...',async()=>{box.textContent='';let F;try{F=JSON.parse(await f.text())}catch(e){F={}}$('cleanFile').value='';
 if(F.format!=='recipe-cleanup'||!Array.isArray(F.recipes))throw new Error('This is not a cleaned-up recipe file.');if(!await backupLine())throw new Error('Make a backup first. On the host, run: sudo mealie-tandoor --clean-recipes');
 const say=el('p','Looking up '+plural(F.recipes.length,'recipe')+'. This can take a minute.');say.setAttribute('role','status');box.append(say);
 let P;try{P=await post('/api/clean/plan',{recipes:F.recipes.map(r=>({id:r.id,source:r.source,name:r.name,drop:r.drop}))})}catch(e){say.remove();throw e}
 say.remove();const u=el('ul');st.apps.filter(a=>a.on).forEach(a=>{const n=d=>P.jobs.filter(j=>j.app===a.id&&j.do===d).length,m=P.missing.filter(x=>x.app===a.id).length;u.append(el('li',a.title+': '+n('update')+' to change, '+n('delete')+' to delete'+(m?', '+m+' not found':'')+'.'))});box.append(u);
 st.apps.filter(a=>!a.on).forEach(a=>box.append(el('p','Not signed in to '+a.title+', so nothing changes there. To include it, sign in at the top and choose the file again.','bar warn')));
 details(box,'Recipes to delete',P.jobs.filter(j=>j.do==='delete').map(j=>title(j.app)+': '+j.name+' (stays: '+j.keep+')'));details(box,'Not found',P.missing.map(x=>title(x.app)+': '+x.name));
 if(P.jobs.length)runner(box,F,P.jobs)})};
function runner(box,F,jobs){const by=Object.fromEntries(F.recipes.map(r=>[r.id,r])),bar=el('progress'),s=el('p'),row=el('div','','row'),D=jobs.filter(j=>j.do==='delete').length,go=el('button','Change '+plural(jobs.length-D,'recipe')+(D?' and delete '+D:'')),stop=el('button','Stop','quiet');go.type=stop.type='button';s.setAttribute('role','status');bar.setAttribute('aria-label','Recipes done');bar.hidden=stop.hidden=true;row.append(go,stop);box.append(bar,s,row);
 let left=jobs,quit=false,force=false;const n={done:0,deleted:0,same:0,gone:0},old={},changed=[],bad=[];stop.onclick=()=>{quit=true};
 go.onclick=()=>work(go,'Working...',async()=>{quit=false;stop.hidden=bar.hidden=false;$('cleanEnd').hidden=true;$('cleanFile').disabled=true;let lock=null;try{lock=await navigator.wakeLock.request('screen')}catch(e){}
  bar.max=left.length;let at=0;const taken=[];
  const one=async(j,last)=>{const d=await post('/api/clean/apply',{job:j,recipe:by[j.recipe],force});if(d.taken&&!last){taken.push(j);return}if(d.taken){bad.push(title(j.app)+': '+j.name+': another recipe is already called '+d.taken);return}if(d.changed){changed.push(j);return}
   Object.keys(n).forEach(k=>{if(d[k])n[k]++});(d.old||[]).forEach(f=>(old[j.app]=old[j.app]||new Set()).add(f))};
  const sum=()=>n.done+' changed, '+n.deleted+' deleted'+(n.same?', '+n.same+' were already done':'')+(n.gone?', '+n.gone+' no longer there':'')+'.';
  const all=async(L,last)=>{while(L.length&&!quit){const j=L[0];s.textContent='Recipe '+Math.min(at+1,bar.max)+' of '+bar.max+': '+j.name+' ('+title(j.app)+')';try{await one(j,last)}catch(e){if(e.signin||e.pause)throw e;bad.push(title(j.app)+': '+j.name+': '+e.message)}L.shift();bar.value=++at}};
  try{await all(left,false);if(!quit){at-=taken.length;await all(taken,true)}else left.push(...taken);
   if(quit){s.textContent='Stopped. '+sum()+' '+left.length+' left.';return}
   for(const [app,ids] of Object.entries(old)){const I=[...ids];let g=0;for(let i=0;i<I.length;i+=20){s.textContent='Removing foods and units nothing uses any more in '+title(app)+': '+i+' of '+I.length;g+=(await post('/api/clean/unused',{app,ids:I.slice(i,i+20)})).gone}n[app]=g;delete old[app]}
   s.textContent='Finished. '+sum()+Object.keys(n).filter(k=>k==='mealie'||k==='tandoor').map(k=>' '+n[k]+' unused foods and units removed from '+title(k)+'.').join('');details(box,plural(bad.length,'recipe')+' with a problem',bad);
   go.hidden=true;if(changed.length&&!force){const L=changed.splice(0),q=el('div','','bar warn');q.append(el('p',plural(L.length,'recipe')+' changed in Mealie since the export and left alone.'));details(q,'Show them',L.map(j=>j.name));const b=el('button','Apply to these as well, replacing the changes');b.type='button';b.onclick=()=>{q.remove();left=L;force=true;go.hidden=false;go.click()};q.append(b);box.append(q)}
  }catch(e){s.textContent='Stopped. '+sum()+' Choose Apply again to go on.';throw e}finally{stop.hidden=true;$('cleanEnd').hidden=false;$('cleanFile').disabled=false;if(lock)lock.release().catch(()=>{});backupLine().catch(()=>{})}}).then(()=>{if(left.length)go.textContent='Go on with '+plural(left.length,'recipe')})}
function field(row,name,value,label){const l=el('label',label),i=el('input');i.name=name;i.value=value||'';if(name==='quantity')i.inputMode='decimal';l.append(i);row.append(l);return i}
function doubtful(list,total){const s=part(plural(total,'ingredient line')+' to check','These stay plain text until you save them. Correct the fields, or choose Leave as text.'),ul=el('ul');s.append(ul);const rows=[];
 list.forEach(({r,lines})=>lines.forEach(l=>{const li=el('li'),was=el('p',l.text,'was');was.append(el('span',' '+r.name,'sub'));const g=el('div','','line'),f={quantity:field(g,'quantity',l.quantity||'','Amount'),unit:field(g,'unit',l.unit,'Unit'),food:field(g,'food',l.food,'Food'),note:field(g,'note',l.note,'Note')};
  const b=el('button','Leave as text','link');b.type='button';const o={li,r,l,f,off:false};b.onclick=()=>{o.off=!o.off;g.classList.toggle('off',o.off);Object.values(f).forEach(i=>i.disabled=o.off);b.textContent=o.off?'Split it':'Leave as text'};g.append(b);li.append(was,g);ul.append(li);rows.push(o)}));
 finish(s,'Save these lines',async n=>{let ok=0,bad=0;const by=new Map();rows.filter(o=>!o.off&&o.li.isConnected).forEach(o=>by.set(o.r.id,[...(by.get(o.r.id)||[]),o]));
  for(const [slug,L] of by){L.forEach(o=>o.li.querySelectorAll('.bar').forEach(x=>x.remove()));
   try{const d=await post('/api/clean/lines',{slug,lines:L.map(o=>({ref:o.l.ref,text:o.l.text,...Object.fromEntries(Object.entries(o.f).map(([k,i])=>[k,i.value]))}))});ok+=d.done;L.forEach(o=>o.li.remove())}
   catch(e){if(e.signin)throw e;bad+=L.length;L[0].li.append(el('p',e.message,'bar bad'))}}
  if(bad){n.textContent=ok+' saved, '+bad+' not: see the message at the line.';const x=s.querySelector('.bad');if(x)x.scrollIntoView({block:'center'});return}
  const left=rows.filter(o=>o.off).length;return{text:plural(ok,'line')+' saved'+(left?', '+left+' left as text':'')+'.'}})}
function pick(ul,label,sub,on){const li=el('li'),l=el('label','','pick'),i=el('input'),t=el('span',label);i.type='checkbox';i.checked=on;[].concat(sub||[]).forEach(x=>{t.append(el('br'),el('span',x,'sub'))});l.append(i,t);li.append(l);ul.append(li);return i}
function link(url,text){const a=el('a',text);a.href=url;a.target='_blank';a.rel='noopener';return a}
function rest(c){
 if(c.units.length){const s=part('Wrong units in Tandoor','Words that Tandoor took for a unit. Untick any that really is one.'),ul=el('ul');s.append(ul);
  const P=c.units.map(u=>[u,pick(ul,u.name+' ('+(u.count?plural(u.count,'ingredient'):'not used')+')',u.count?u.lines.map(l=>l.old+'  \u2192  '+l.new):'Will be removed',true)]);
  finish(s,'Fix the ticked units',async()=>{const d=await post('/api/clean/units',{ids:P.filter(p=>p[1].checked).map(p=>p[0].id)});return{text:plural(d.done,'ingredient')+' fixed, '+plural(d.gone,'unit')+' removed. Choose Check again to look for new duplicates.'}})}
 if(c.twins.length){const s=part('Duplicate foods and units','All recipes switch to the first name; the others are removed. Untick what should stay apart.'),ul=el('ul');s.append(ul);
  const P=c.twins.map(g=>[g,pick(ul,g.to.name+'  \u2190  '+g.from.map(x=>x.name).join(', '),title(g.app)+', '+(g.kind==='foods'?'food':'unit'),true)]);
  finish(s,'Merge the ticked ones',async()=>{const d=await post('/api/clean/merge',{sets:P.filter(p=>p[1].checked).map(([g])=>({app:g.app,kind:g.kind,to:g.to.id}))});return{text:d.done+' merged.',errors:d.errors}})}
 if(c.names.length){const s=part('Names to check','These do not look like the name of a dish. Leave a name as it is to keep it.'),ul=el('ul');s.append(ul);
  const P=c.names.map(g=>{const li=el('li'),l=el('label','Name'),i=el('input');i.value=g.name;i.maxLength=128;l.append(i);const p=el('p','','sub');g.recipes.forEach(r=>p.append(link(r.url,'Open in '+title(r.app)),' '));if(/^https?:/.test(g.source))p.append(link(g.source,'Original post'));li.append(l,p);ul.append(li);return[g,i]});
  finish(s,'Save the names',async()=>{const X=P.filter(([g,i])=>i.value.trim()&&i.value.trim()!==g.name);const d=await post('/api/clean/names',{items:X.map(([g,i])=>({name:i.value,recipes:g.recipes}))});return{text:plural(X.length,'name')+' changed.',errors:d.errors}})}
 if(c.copies.length){const s=part('Recipes saved twice','From the same post. Choose which one to keep; the others are deleted, also from meal plans. Groups without a choice stay as they are.'),ul=el('ul');s.append(ul);
  c.copies.forEach((g,k)=>{const li=el('li');li.append(el('p',title(g[0].app),'was'));g.forEach(r=>{const l=el('label','','pick'),i=el('input'),t=el('span','Keep '+r.name+' ');i.type='radio';i.name='copy'+k;i.value=JSON.stringify({app:r.app,id:r.id});t.append(el('span','added '+r.date+' ','sub'),link(r.url,'Open'));l.append(i,t);li.append(l)});ul.append(li)});
  finish(s,'Delete the others',async()=>{const keep=[...s.querySelectorAll('input:checked')].map(i=>JSON.parse(i.value));if(!keep.length)throw new Error('Choose which recipe to keep first.');const d=await post('/api/clean/copies',{keep});return{text:plural(d.done,'recipe')+' deleted.',errors:d.errors}})}}
// ---- Paprika files: a ZIP with one gzipped JSON file per recipe, packed and unpacked here in the browser
const through=async(data,kind)=>new Uint8Array(await new Response(new Blob([data]).stream().pipeThrough(kind)).arrayBuffer());
function needStreams(){if(!window.DecompressionStream||!window.CompressionStream)throw new Error('This browser is too old for Paprika files. Use a current Chrome, Edge, Firefox or Safari.')}
async function unzip(f){const tail=new DataView(await f.slice(Math.max(0,f.size-65557)).arrayBuffer());let e=tail.byteLength-22;while(e>=0&&tail.getUint32(e,true)!==0x06054b50)e--;
 if(e<0)throw new Error('This is not a Paprika export. In Paprika, choose Paprika Recipe Format.');
 const count=tail.getUint16(e+10,true),size=tail.getUint32(e+12,true),at=tail.getUint32(e+16,true);if(count===65535||at===4294967295)throw new Error('This file is too large. Export fewer recipes at a time, for example one category.');
 const d=new DataView(await f.slice(at,at+size).arrayBuffer()),out=[];let p=0;
 for(let i=0;i<count&&p+46<=d.byteLength;i++){const method=d.getUint16(p+10,true),len=d.getUint32(p+20,true),n=d.getUint16(p+28,true),x=d.getUint16(p+30,true),c=d.getUint16(p+32,true),head=d.getUint32(p+42,true),name=new TextDecoder().decode(new Uint8Array(d.buffer,p+46,n));p+=46+n+x+c;
  if(/\.paprikarecipe$/i.test(name)&&!/(^|\/)\._|__MACOSX/.test(name))out.push({name:name.replace(/^.*\//,'').replace(/\.paprikarecipe$/i,''),load:async()=>{const h=new DataView(await f.slice(head,head+30).arrayBuffer()),s=head+30+h.getUint16(26,true)+h.getUint16(28,true);let b=new Uint8Array(await f.slice(s,s+len).arrayBuffer());if(method===8)b=await through(b,new DecompressionStream('deflate-raw'));return card(b)}})}
 return out}
async function card(b){return JSON.parse(new TextDecoder().decode(b[0]===31&&b[1]===139?await through(b,new DecompressionStream('gzip')):b))}
const CRC=(()=>{const t=new Uint32Array(256);for(let i=0;i<256;i++){let c=i;for(let k=0;k<8;k++)c=c&1?0xEDB88320^(c>>>1):c>>>1;t[i]=c>>>0}return t})();
function crc(b){let c=0xFFFFFFFF;for(let i=0;i<b.length;i++)c=CRC[(c^b[i])&255]^(c>>>8);return(c^0xFFFFFFFF)>>>0}
function zipper(){const parts=[],dir=[];let at=0,n=0;return{add(name,b){const f=new TextEncoder().encode(name),h=new DataView(new ArrayBuffer(30)),c=new DataView(new ArrayBuffer(46)),s=crc(b);
  h.setUint32(0,0x04034b50,true);h.setUint16(4,20,true);h.setUint16(6,2048,true);h.setUint16(12,33,true);h.setUint32(14,s,true);h.setUint32(18,b.length,true);h.setUint32(22,b.length,true);h.setUint16(26,f.length,true);
  c.setUint32(0,0x02014b50,true);c.setUint16(4,20,true);c.setUint16(6,20,true);c.setUint16(8,2048,true);c.setUint16(14,33,true);c.setUint32(16,s,true);c.setUint32(20,b.length,true);c.setUint32(24,b.length,true);c.setUint16(28,f.length,true);c.setUint32(42,at,true);
  parts.push(new Blob([h,f,b]));dir.push(c,f);at+=30+f.length+b.length;n++},end(){const d=new Blob(dir),e=new DataView(new ArrayBuffer(22));e.setUint32(0,0x06054b50,true);e.setUint16(8,n,true);e.setUint16(10,n,true);e.setUint32(12,d.size,true);e.setUint32(16,at,true);return new Blob([...parts,d,e],{type:'application/octet-stream'})}}}
async function jpeg(src,side){const i=await createImageBitmap(await(async()=>{const m=/^data:([^;]+);base64,(.*)$/s.exec(src),b=atob(m[2]),a=new Uint8Array(b.length);for(let k=0;k<a.length;k++)a[k]=b.charCodeAt(k);return new Blob([a],{type:m[1]})})()),z=Math.min(1,side/Math.max(i.width,i.height)),c=document.createElement('canvas');c.width=Math.max(1,Math.round(i.width*z));c.height=Math.max(1,Math.round(i.height*z));const x=c.getContext('2d');x.fillStyle='#fff';x.fillRect(0,0,c.width,c.height);x.drawImage(i,0,0,c.width,c.height);i.close();return c.toDataURL('image/jpeg',.88)}
$('papFile').onchange=()=>{const f=$('papFile').files[0];if(!f)return;work($('papGo'),'Reading...',async()=>{needStreams();let L;const sig=new Uint8Array(await f.slice(0,2).arrayBuffer());$('papFile').value='';
 if(sig[0]===31&&sig[1]===139)L=[{name:f.name.replace(/\.paprikarecipe$/i,''),load:async()=>card(new Uint8Array(await f.arrayBuffer()))}];else L=await unzip(f);
 if(!L.length)throw new Error('There are no recipes in this file.');msg('papStatus','Looking up the recipes you already have...');try{await post('/api/paprika/start')}finally{msg('papStatus','')}
 openBatch(L.map(x=>({text:'',source:'',name:x.name,load:x.load})))})};
async function fromPaprika(it,to,mode,check){it.status='read';it.msg='';it.links=[];const doc=await it.load(),pic=(doc.photos||[]).map(p=>p&&p.data).find(Boolean)||doc.photo_data;['photos','photo_data','photo_large'].forEach(k=>delete doc[k]);
 const r=await post('/api/paprika/read',{recipe:doc,targets:to,units:units(),copy:mode==='copy'});it.name=r.name||it.name;it.url=r.source||'';it.notes=[];
 if(r.known){it.status='known';it.msg='You already have it: '+r.known.join(', ')+'.';return}
 r.photo='';if(pic){try{r.photo=await jpeg('data:image/jpeg;base64,'+pic.replace(/\s/g,''),2000)}catch(e){it.notes.push('the photo could not be read')}}
 if(r.problems.length){if(!check){it.status='later';return}$('tags').value='';await review(it,r,'paprika');return}
 const d=await post('/api/save',{recipe:r,targets:r.targets,photo:r.photo,replace:false});note(it,d.results);const bad=d.results.filter(x=>x.error);if(bad.some(x=>x.expired)){const e=new Error('Your sign-in has expired.');e.signin=true;throw e}
 if(bad.length)throw new Error(bad.map(x=>x.error).join(' '));it.status='saved'}
let papHalt=false;$('papStop').onclick=()=>{papHalt=true};
$('papGo').onclick=()=>work($('papGo'),'Working...',async()=>{needStreams();papHalt=false;const changed=$('papWhat').value==='changed',say=t=>msg('papStatus',t),bar=$('papBar'),z=zipper(),hashes={},again=[],bad=[],names=new Set();$('papNotes').textContent='';say('Listing your recipes...');show('papStop',true);$('papWhat').disabled=$('papFile').disabled=true;let n=0;
 try{const all=(await post('/api/paprika/list')).recipes;bar.max=all.length||1;bar.value=0;show('papBar',true);
  for(const r of all){if(papHalt)break;say('Recipe '+(bar.value+1)+' of '+all.length+': '+r.name);
   try{const c=await post('/api/paprika/card',{slug:r.slug,changed});if(!c.skip){if(c.photo){try{c.recipe.photo_data=(await jpeg(c.photo,1200)).split(',')[1];c.recipe.photo=c.recipe.uid+'.jpg';c.recipe.photo_hash=c.recipe.hash}catch(e){bad.push(r.name+': without its photo')}}
     let f=(c.recipe.name.replace(/[\\/:*?"<>|\u0000-\u001f]/g,' ').replace(/\s+/g,' ').trim()||'Recipe').slice(0,100),k=2;const base=f;while(names.has(f.toLowerCase()))f=base+' '+k++;names.add(f.toLowerCase());
     z.add(f+'.paprikarecipe',await through(JSON.stringify(c.recipe),new CompressionStream('gzip')));hashes[c.id]=c.recipe.hash;n++;if(c.again)again.push(c.recipe.name)}}catch(e){if(e.signin||e.pause)throw e;bad.push(r.name+': '+e.message)}
   bar.value++}
  if(papHalt){say('Stopped. No file was made.');return}
  if(!n){say(changed?'Nothing is new or changed since the last export.':'There are no recipes to export.');return}
  const a=el('a'),d=new Date(),p=x=>String(x).padStart(2,'0');a.href=URL.createObjectURL(z.end());a.download='Mealie-'+d.getFullYear()+p(d.getMonth()+1)+p(d.getDate())+'-'+p(d.getHours())+p(d.getMinutes())+'.paprikarecipes';document.body.append(a);a.click();a.remove();setTimeout(()=>URL.revokeObjectURL(a.href),600000);
  say(plural(n,'recipe')+' written to '+a.download+'. Import it in Paprika.');
  if(again.length){const b=el('div','','bar warn');b.append(el('p',plural(again.length,'recipe')+' changed since you last exported '+(again.length===1?'it':'them')+'. If Paprika shows one twice after the import, delete the older one.'));details(b,'Show them',again);$('papNotes').append(b)}
  details($('papNotes'),plural(bad.length,'recipe')+' with a problem',bad);await post('/api/paprika/done',{hashes})
 }finally{show('papStop',false);show('papBar',false);$('papWhat').disabled=$('papFile').disabled=false}});
// ---- several links: one after the other; every recipe is shown for review, nothing is saved before that
const sleep=ms=>new Promise(r=>setTimeout(r,ms)),title=id=>(st.apps.find(a=>a.id===id)||{}).title||id;
const STATUS={wait:'Waiting',read:'Reading...',fix:'Check it below, then save or skip it',later:'To check, after the others'};
function openBatch(items){document.querySelector('input[name=mode][value=skip]').checked=true;batch={items:items.map(x=>({text:x.text,url:x.source,load:x.load,name:x.name||'',status:'wait',msg:'',links:[],caption:''})),running:false,stop:false,now:null,pap:!!items[0].load};show('batchMode',!batch.pap);show('done',false);show('edit',false);view();tick();draw();window.scrollTo(0,0)}
function note(it,results){results.forEach(x=>{if(!x.error){it.links.push(x);it.notes=(it.notes||[]).concat(x.warnings)}})}
function el(tag,text,cls){const e=document.createElement(tag);if(text)e.textContent=text;if(cls)e.className=cls;return e}
let rating=0;
function draw(){if(!batch)return;const I=batch.items,n=s=>I.filter(i=>i.status===s).length,done=I.length-I.filter(i=>STATUS[i.status]).length,bad=n('error'),run=batch.running;
 $('batchTitle').textContent=run?(batch.pap?'Recipe ':'Reviewing ')+Math.min(done+1,I.length)+' of '+I.length:done===I.length?'Finished: '+n('saved')+' of '+I.length+' saved'+(n('known')?', '+n('known')+' you already have':'')+(I.length>n('saved')+n('known')?', '+(I.length-n('saved')-n('known'))+' not':''):done?'Stopped after '+done+' of '+I.length:plural(I.length,batch.pap?'recipe':'link')+' found';
 $('bar').max=I.length;$('bar').value=done;show('start',!run&&n('wait')+n('later')>0);$('start').textContent=done?'Continue':'Start';show('retry',!run&&bad>1);show('stop',run);show('batchEnd',!run);$('batchTargets').disabled=$('batchMode').disabled=run;
 $('batchHelp').textContent=run?'Keep this page open until it is finished.':done===I.length?'':batch.pap?'Clear recipes are saved at once. Doubtful ones are shown at the end for you to check.':'Each recipe is shown for you to check. Nothing is saved until you choose Save recipe.';
 const ol=$('items');ol.textContent='';I.forEach((it,k)=>{const li=el('li','',it.status==='error'?'bad':'');const a=el(it.url?'a':'span',it.name||it.url.replace(/^https:\/\/www\./,''));if(it.url){a.href=it.url;a.target='_blank';a.rel='noopener noreferrer'}li.append((k+1)+'. ',a);
  const s=el('span','','st'+(STATUS[it.status]&&it.status!=='wait'?' now':''));
  if(it.status==='saved'){s.append(it.links.length&&it.links.every(x=>x.replaced)?'Replaced. ':'Saved. ')}else s.append(STATUS[it.status]||it.msg,' ');
  it.links.forEach(x=>{const o=el('a','Open in '+x.title);o.href=x.url;o.target='_blank';o.rel='noopener';s.append(o,' ')});
  if(it.links.length&&(it.notes||[]).length)s.append('Note: '+it.notes.join('; ')+'.');li.append(s);
  if(!run&&['error','known','skip'].includes(it.status)){const row=el('div','','row'),b=(t,f)=>{const x=el('button',t,'quiet');x.type='button';x.onclick=f;row.append(x)};
   if(it.status==='known'){if(!it.load)b('Replace it',()=>go([it],'replace'));b('Save another copy',()=>go([it],'copy'))}else b(it.status==='skip'?'Open again':'Try again',()=>go([it]));
   if(it.status==='error'&&!it.load){b('Paste caption',()=>{row.hidden=true;const t=el('textarea');t.rows=6;t.setAttribute('aria-label','Caption of link '+(k+1));const r2=el('div','','row'),ok=el('button','Read caption');ok.type='button';ok.onclick=()=>{if(!t.value.trim())return;it.caption=t.value;go([it])};r2.append(ok);li.append(t,r2);t.focus()})}
   li.append(row)}ol.append(li)})}
async function one(it,to,mode){it.status='read';it.msg='';if(mode!=='skip')it.links=[];batch.mode=mode;draw();
 const text=it.caption?it.url+'\n'+it.caption:it.text,r=await post('/api/read',{text,batch:to,mode,units:units()});
 if(r.known){it.status=it.links.length?'saved':'known';it.msg='Skipped, you already have it: '+r.known.join(', ')+'.';return false}
 it.name=r.name;it.notes=[];return review(it,r,mode)}
async function review(it,r,mode){const targets=r.targets;
 it.status='fix';batch.now=it;batch.mode=mode;draw();fill(r);if(mode==='paprika'){$('tags').value=r.tags.join(', ');show('useTags',false);rating=r.rating||0}else rating=0;document.querySelectorAll('#dupBox label').forEach(l=>l.hidden=true);if(mode==='replace'&&r.duplicates.length)$('dups').textContent+='. Saving replaces it, including any changes made to it.';$('targets').querySelectorAll('input[data-on]').forEach(i=>i.checked=targets.includes(i.value));
 $('fixTitle').textContent='Recipe '+(batch.items.indexOf(it)+1)+' of '+batch.items.length;show('fixTitle',true);$('cancel').textContent='Skip this one';show('halt',true);$('edit').scrollIntoView({block:'start'});
 const how=await new Promise(res=>{fixing=res});fixing=null;show('fixTitle',false);show('halt',false);$('cancel').textContent='Start over';
 if(how!=='signin'){show('edit',false);setPhoto('')}
 if(how==='saved'){it.name=$('name').value||it.name;it.status='saved'}else if(how==='skip'){it.status='skip';it.msg='Skipped by you.'}else if(how==='signin'){show('edit',false);const e=new Error('Your sign-in has expired.');e.signin=true;throw e}else it.status='wait';
 msg('error','');window.scrollTo(0,0);return true}
async function go(list,how){if(batch.running)return;const to=chosen('batchTargets');if(!to.length){msg('error','Choose at least one app to save to.');window.scrollTo(0,0);return}
 keep(to);msg('error','');const me=batch,mode=how||document.querySelector('input[name=mode]:checked').value;me.running=true;me.stop=false;let lock=null;try{lock=await navigator.wakeLock.request('screen')}catch(e){}
 let asked=0;list.forEach(i=>i.status='wait');
 const pap=me.pap?async()=>{let k=0;for(const check of[false,true])for(const it of list){if(me.stop)return;if(it.status!==(check?'later':'wait'))continue;
   try{await fromPaprika(it,to,mode,check)}catch(e){if(e.pause||e.signin){it.status='wait';msg('error',e.message.replace(/ Sign in again.*/,'')+(e.signin?' Sign in again at the top, then choose Continue.':' Then go on with the list below.'));window.scrollTo(0,0);return}it.status='error';it.msg=e.message}
   if(check||++k%8===0)draw()}}:null;if(pap)await pap();else for(const it of list){if(me.stop)break;if(asked){draw();while(Date.now()-asked<st.delay*1000&&!me.stop)await sleep(100);if(me.stop)break}
  const t0=Date.now();try{asked=await one(it,to,mode)?t0:0}catch(e){asked=t0;if(e.pause){it.status='wait';msg('error',e.message+' Then go on with the list below.');window.scrollTo(0,0);break}if(e.signin){it.status='wait';msg('error',e.message.replace(/ Sign in again.*/,'')+' Sign in again at the top, then choose Continue.');window.scrollTo(0,0);break}it.status='error';it.msg=e.message}
  draw()}
 me.running=false;me.now=null;if(lock)lock.release().catch(()=>{});draw()}
$('start').onclick=()=>go(batch.items.filter(i=>i.status==='wait'||i.status==='later'));$('retry').onclick=()=>go(batch.items.filter(i=>i.status==='error'));
$('stop').onclick=()=>{batch.stop=true;$('batchTitle').textContent='Stopping after this one...';if(fixing)fixing('stop')};$('halt').onclick=()=>$('stop').click();$('batchEnd').onclick=()=>{reset();$('text').focus()};
window.addEventListener('beforeunload',e=>{if(batch&&batch.running)e.preventDefault()});
window.addEventListener('hashchange',()=>{if(location.hash==='#cleanup'&&st.user&&!batch)openClean()});
function shared(){if(location.hash==='#cleanup'&&st.user){openClean();return}const q=new URLSearchParams(location.search);const t=[q.get('title'),q.get('text'),q.get('url')].filter(Boolean).join('\n');if(!t||!st.user)return;history.replaceState(null,'','/');$('text').value=t;$('readForm').requestSubmit()}
fetch('/api/state').then(r=>r.json()).then(s=>{state(s);shared()}).catch(()=>msg('error','The importer does not answer.'));
"""

ICON = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="14" fill="#1f5c4d"/><path d="M32 13v22m-9-8 9 9 9-9" fill="none" stroke="#fff" stroke-width="5" stroke-linecap="round" stroke-linejoin="round"/><path d="M13 39h38c0 8-6 13-13 13H26c-7 0-13-5-13-13z" fill="#fff"/></svg>"""

MANIFEST = json.dumps({"name": "Recipe importer", "short_name": "Importer", "start_url": "/", "display": "standalone", "background_color": "#f4f6f4", "theme_color": "#1f5c4d",
                       "icons": [{"src": "/icon.svg", "sizes": "any", "type": "image/svg+xml"}],
                       "share_target": {"action": "/", "method": "GET", "params": {"title": "title", "text": "text", "url": "url"}}})
FILES = {"/": ("text/html", PAGE), "/app.css": ("text/css", CSS), "/app.js": ("text/javascript", JS), "/icon.svg": ("image/svg+xml", ICON),
         "/manifest.webmanifest": ("application/manifest+json", MANIFEST)}


def main():
    if len(sys.argv) > 1:
        try:
            sys.exit(terminal(sys.argv[1]))
        except Expired as e:
            print(e, file=sys.stderr)
            sys.exit(4)
        except Problem as e:
            print(e, file=sys.stderr)
            sys.exit(1)
    http.server.ThreadingHTTPServer.daemon_threads = True
    srv = http.server.ThreadingHTTPServer(("0.0.0.0", int(os.environ.get("MT_PORT", "8000"))), Handler)
    print("recipe importer %s listening" % VERSION, flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
IMPORTER_PY
}

# -----------------------------------------------------------------------------
# SELF-TEST (no root, no Docker needed)
# -----------------------------------------------------------------------------
self_test() {
    log_step "Self-test ($SCRIPT_NAME v$SCRIPT_VERSION)"
    local pass=0 fail=0 t
    t=$(mktemp -d)
    # each test runs in a subshell: an 'exit' or a changed CFG value cannot leak into the next test
    st() { if ( set +e; set_default_config; CFG[HOST_IP]=10.9.9.9; MT_CONF_DIR=$t/none; IPV6_PROC=/; LOG_FILE=""; eval "$2" ) >/dev/null 2>&1; then printf '  %s[PASS]%s %s\n' "$G" "$NC" "$1"; pass=$((pass + 1)); else printf '  %s[FAIL]%s %s\n' "$R" "$NC" "$1"; fail=$((fail + 1)); fi; }

    st "bash syntax"                        'bash -n "$SCRIPT_PATH"'
    st "every setting has default + help"   'for k in "${CONF_KEYS[@]}"; do [[ -v "CFG[$k]" && -n "${CONF_HELP[$k]:-}" ]] || exit 1; done; [[ ${#CFG[@]} -eq ${#CONF_KEYS[@]} && ${#CONF_HELP[@]} -eq ${#CONF_KEYS[@]} ]]'
    st "defaults validate"                  'for k in "${CONF_KEYS[@]}"; do validate_key "$k" "${CFG[$k]}" || exit 1; done; check_config_consistency'
    st "conf quote round-trip"              "[[ \"\$(conf_unquote \"\$(conf_quote \"it's \\\$x\")\")\" == \"it's \\\$x\" ]]"
    st "app URL rules"                      'valid_app_url https://mealie.example.com && valid_app_url http://10.0.0.5:9925 && valid_app_url "http://[::1]:9925" && ! valid_app_url mealie.example.com && ! valid_app_url https://x.com/path && ! valid_app_url "https://x.com\""'
    st "CIDR rules"                         'valid_cidrs "" && valid_cidrs 10.0.0.1,192.168.0.0/24 && ! valid_cidrs 10.0.0.0/999 && ! valid_cidrs "10.0.0.1;x"'
    st "host list rules"                    'valid_hosts "" && valid_hosts a.lan,b && ! valid_hosts "a," && ! valid_hosts "*" && ! valid_hosts "a b"'
    st "version rules"                      'valid_version latest && valid_version 3.33.0 && ! valid_version "a/b" && ! valid_version "-x" && ! valid_version "1 2"'
    st "PostgreSQL image rules"             'valid_pgimage postgres:17 && valid_pgimage postgres:17.6-bookworm && ! valid_pgimage postgres:17-alpine && ! valid_pgimage postgres && ! valid_pgimage postgres:latest && [[ "$(pg_major reg.lan:5000/postgres:18.1)" == 18 ]]'
    st "Mealie's public default is refused" '! validate_key ADMIN_EMAIL ChangeMe@example.com && validate_key ADMIN_EMAIL me@example.com'
    st "safe_path refuses system paths"     '! safe_path / && ! safe_path /opt && ! safe_path /home/x && ! safe_path /opt/x/../etc && safe_path /opt/mealie-tandoor'
    st "host from URL"                      '[[ "$(url_host https://a.b:1/)" == a.b && "$(url_host "http://[::1]:3000")" == ::1 && "$(url_host http://h)" == h ]]'
    st "address follows port and HTTPS"     'CFG[BIND_ADDRESS]=10.1.1.1; CFG[MEALIE_PORT]=3005; [[ "$(app_url mealie)" == http://10.1.1.1:3005 ]] && CFG[TLS_MODE]=internal && [[ "$(app_url mealie)" == https://10.1.1.1:3005 ]]'
    st "own IP: missing port filled in"     'CFG[TANDOOR_URL]=http://10.9.9.9; [[ "$(app_url tandoor)" == http://10.9.9.9:9926 ]] && CFG[TANDOOR_PORT]=3111 && [[ "$(app_url tandoor)" == http://10.9.9.9:3111 ]]'
    st "other names keep their port"        'CFG[MEALIE_URL]=http://mealie.example.com; [[ "$(app_url mealie)" == http://mealie.example.com ]] && CFG[MEALIE_URL]=https://10.9.9.9 && [[ "$(app_url mealie)" == https://10.9.9.9 ]]'
    st "Tandoor accepts name, IP and extras" 'CFG[TANDOOR_URL]=https://t.example.com; CFG[TANDOOR_HOSTS]=nas.lan; a=",$(tandoor_allowed),"; for h in t.example.com 10.9.9.9 nas.lan localhost tandoor; do [[ "$a" == *",$h,"* ]] || exit 1; done; [[ "$a" != *"*"* ]]'
    st "Tandoor form origins"               'CFG[TANDOOR_URL]=https://t.example.com; CFG[TANDOOR_HOSTS]=nas.lan; o=",$(tandoor_origins),"; [[ "$o" == *,https://t.example.com,* && "$o" == *,http://10.9.9.9:9926,* && "$o" == *,https://nas.lan,* ]]'
    st "refused names are read from the log" 'docker() { echo "Invalid HTTP_HOST header: '"'10.9.9.9:9926'"'. You may"; echo "Invalid HTTP_HOST header: '"'Nas.lan:9926'"'. You may"; echo "Invalid HTTP_HOST header: '"'x\$(id)'"'."; }; [[ "$(tandoor_rejected)" == nas.lan ]]'
    st "same port twice is refused"         'CFG[MEALIE_PORT]=9926; ! check_config_consistency && CFG[MEALIE_PORT]=9927 && ! check_config_consistency && CFG[IMPORTER_ENABLED]=no && check_config_consistency'
    st "both apps off is refused"           'CFG[MEALIE_ENABLED]=no; CFG[TANDOOR_ENABLED]=no; ! check_config_consistency'
    st "container name clash is refused"    'CFG[MEALIE_CONTAINER]=tandoor-db; ! check_config_consistency'
    st "mail needs a sender"                'CFG[SMTP_HOST]=mail.lan; ! check_config_consistency && CFG[SMTP_FROM]=a@b.lan && check_config_consistency'
    st "image names"                        '[[ "$(image_ref mealie)" == ghcr.io/mealie-recipes/mealie:v3.33.0 && "$(image_ref tandoor)" == vabene1111/recipes:2.7.11 ]] && CFG[MEALIE_VERSION]=latest && [[ "$(image_ref mealie)" == *:latest ]]'
    st "version compare"                    'version_newer 2.7.11 2.7.9 && ! version_newer 2.7.9 2.7.11 && ! version_newer 3.33.0 3.33.0'
    st "compose: direct ports, no proxy"    'c=$(render_compose); grep -qF "0.0.0.0:9925:9000" <<<"$c" && grep -qF "0.0.0.0:9926:8080" <<<"$c" && ! grep -q "^  proxy:" <<<"$c"'
    st "compose: proxy owns the ports"      'CFG[TLS_MODE]=files; c=$(render_compose); grep -qF "0.0.0.0:9925:9001" <<<"$c" && grep -qF "0.0.0.0:9926:9002" <<<"$c" && ! grep -qF ":9925:9000" <<<"$c"'
    st "compose: one app only"              'CFG[TANDOOR_ENABLED]=no; c=$(render_compose); grep -q "^  mealie:" <<<"$c" && ! grep -qi "tandoor-db\|^  tandoor:\|postgres\|MT_TANDOOR_API" <<<"$c"'
    st "compose: Mealie on PostgreSQL"      'CFG[MEALIE_DB]=postgres; c=$(render_compose); grep -q "^  mealie-db:" <<<"$c" && grep -qF "POSTGRES_SERVER: \"mealie-db\"" <<<"$c"'
    st "compose: databases are not published" 'CFG[MEALIE_DB]=postgres; c=$(render_compose); [[ $(grep -c "ports:" <<<"$c") -eq 3 && $(grep -c "networks: \[data\]" <<<"$c") -eq 2 ]] && grep -q "internal: true" <<<"$c"'
    st "compose: no secrets inside"         'SECRETS_LOADED=1; for k in "${SECRET_KEYS[@]}"; do SECRETS[$k]=TOPSECRET; done; CFG[MEALIE_DB]=postgres; CFG[SMTP_HOST]=m.lan; CFG[SMTP_USER]=u; CFG[TLS_MODE]=internal; c=$(render_compose; render_caddyfile); ! grep -q TOPSECRET <<<"$c"'
    st "compose: hardened"                  'CFG[TLS_MODE]=files; c=$(render_compose); [[ $(grep -c "no-new-privileges" <<<"$c") -eq 5 && $(grep -c "cap_drop" <<<"$c") -eq 5 && $(grep -c "^    user: " <<<"$c") -eq 5 && $(grep -c "read_only: true" <<<"$c") -eq 4 ]]'
    st "compose: sign-up stays closed"      'c=$(render_compose); grep -qF "ALLOW_SIGNUP: \"false\"" <<<"$c" && grep -qF "ENABLE_SIGNUP: \"0\"" <<<"$c"'
    st "compose: mail in both dialects"     'CFG[SMTP_HOST]=m.lan; CFG[SMTP_FROM]=a@b.lan; CFG[SMTP_SECURITY]=ssl; c=$(render_compose); grep -qF "SMTP_AUTH_STRATEGY: \"SSL\"" <<<"$c" && grep -qF "EMAIL_USE_SSL: \"1\"" <<<"$c" && grep -qF "EMAIL_USE_TLS: \"0\"" <<<"$c" && ! grep -q "SMTP_USER\|EMAIL_HOST_USER" <<<"$c"'
    st "compose: IPv4-only host"            '! grep -q nginx.template <<<"$(render_compose)" && IPV6_PROC=/nonexistent && grep -qF "mealie-tandoor/tandoor-nginx.template:/opt/recipes/http.d/Recipes.conf.template:ro" <<<"$(render_compose)"'
    st "compose: extra options file"        "MT_CONF_DIR=$t; echo A=1 >$t/mealie.env; c=\$(render_compose); grep -qF '$t/mealie.env' <<<\"\$c\" && ! grep -qF tandoor.env <<<\"\$c\""
    st "proxy: your certificate"            'CFG[TLS_MODE]=files; c=$(render_caddyfile); [[ $(grep -c "tls /tls/cert.pem /tls/key.pem" <<<"$c") -eq 3 ]] && grep -q http_redirect <<<"$c"'
    st "proxy: internal CA names"           'CFG[TLS_MODE]=internal; CFG[MEALIE_URL]=https://mealie.lan; grep -q "^https://mealie.lan:9001, " <<<"$(render_caddyfile)"'
    st "database of another version stops"  "CFG[DATA_DIR]=$t/dd; mkdir -p $t/dd/tandoor/db; echo 16 >$t/dd/tandoor/db/PG_VERSION; MT_STATE_DIR=$t/ns; ! ( db_check ) && CFG[POSTGRES_IMAGE]=postgres:16 && ( db_check )"
    st "Mealie database switch asks first"  "CFG[DATA_DIR]=$t/de; mkdir -p $t/de/mealie/files $t/st; echo sqlite >$t/st/mealie_db; MT_STATE_DIR=$t/st; ASSUME_YES=1; ( db_check ) && CFG[MEALIE_DB]=postgres && ! ( db_check )"
    if command -v openssl >/dev/null 2>&1; then
        st "vault round-trip"               "KEY_FILE=$t/k; SECRETS_FILE=$t/s; printf 'ADMIN_PASSWORD=eA==\n' | secrets_encrypt_to openssl $t/s && [[ \"\$(secrets_decrypt)\" == 'ADMIN_PASSWORD=eA==' ]]"
        st "portable round-trip"            "printf hello | portable_encrypt 'passphrase-123' >$t/p && is_portable_backup $t/p && [[ \"\$(portable_decrypt $t/p passphrase-123)\" == hello ]]"
        st "portable: wrong passphrase"     "[[ \"\$(portable_decrypt $t/p wrong-passphrase 2>/dev/null | tr -d '\\0')\" != hello ]]"
        st "certificate must match key"     "cd $t; openssl req -x509 -newkey rsa:2048 -nodes -keyout a.key -out a.crt -days 30 -subj /CN=x -addext subjectAltName=DNS:*.example.com && openssl genrsa -out b.key 2048; CFG[TLS_CERT_FILE]=$t/a.crt; CFG[TLS_KEY_FILE]=$t/a.key; check_cert_pair && CFG[TLS_KEY_FILE]=$t/b.key && ! check_cert_pair"
    fi
    st "disk: 10% rule"                     '[[ -n "$(DISK_WARN_PCT=100 disk_low_list)" && -z "$(DISK_WARN_PCT=-1 disk_low_list)" ]]'
    st "cron: backup time and disk check"   "CRON_FILE=$t/cron; CFG[BACKUP_SCHEDULE]=03:07; write_file() { cat >\"\$1\"; }; cron_apply; grep -q '^7 3 \* \* \* root .* --backup' $t/cron && grep -q -- --disk-notice $t/cron && CFG[BACKUP_SCHEDULE]=off && CFG[TANDOOR_ENABLED]=no && CFG[IMPORTER_ENABLED]=no && cron_apply && [[ ! -e $t/cron ]]"
    st "dashboard entries"                  'grep -qx "PORT=.9000." <<<"$(render_dd_conf mealie)" && grep -qx "SERVICE=.tandoor." <<<"$(render_dd_conf tandoor)"'
    st "compose: importer"                  'c=$(render_compose); grep -qF "0.0.0.0:9927:8000" <<<"$c" && grep -qF "MT_MEALIE_API: \"http://mealie:9000\"" <<<"$c" && CFG[IMPORTER_ENABLED]=no && ! grep -qi importer <<<"$(render_compose)"'
    st "compose: importer change restarts it" 'a=$(render_compose | grep MT_APP_SUM); emit_importer() { echo other; }; b=$(render_compose | grep MT_APP_SUM); [[ -n "$a" && "$a" != "$b" ]]'
    if command -v python3 >/dev/null 2>&1; then
        emit_importer >"$t/importer.py"
        st "importer: reads a caption"      "cd $t && python3 -c 'import importer as m; r=m.parse_caption(\"Quick soup\\n\\nBase:\\n- 1 onion\\n- 2 cups stock\\n\\nMethod:\\n1. Fry the onion.\\n2. Simmer at 90°C.\"); assert r[\"name\"]==\"Quick soup\" and r[\"ingredients\"]==[\"Base:\",\"1 onion\",\"2 cups stock\"] and r[\"steps\"][1]==\"Simmer at 90°C.\"'"
        st "importer: rating, series, amounts" "cd $t && python3 -c 'import importer as m; r=m.parse_caption(\"Hype or Hoax | Episode 296\\n✅ Worth the Hype (9.31/10)\\n• Broth — 960ml / 4 cups\\n• Beans — 1 tin (16 oz)\\n1. Pour the broth.\\n2. Add the beans.\"); m.us_kitchen(r); assert r[\"ingredients\"]==[\"4 cups broth\",\"1 can Beans (16 oz)\".lower()] and len(r[\"steps\"])==2 and r[\"doubts\"]'"
        st "importer: macros, verdict, credit" "cd $t && python3 -c 'import importer as m; r=m.parse_caption(\"Bean Soup — So good.\\n\\nFull Recipe (Makes 5 Servings)\\n* Broth — 1 cup\\n\\nMethod:\\n1. Pour it.\\n2. Heat it.\\n\\nMacros & Fibre (Per Serving — 1 of 5)\\n* Calories: ~178 cals\\n* Fibre: ~7g\\n\\nVerdict\\n9/10 — Thick.\\n\\nFull credit to @someone for the idea — go.\"); assert r[\"steps\"]==[\"Pour it.\",\"Heat it.\"] and r[\"nutrition\"]=={\"calories\":\"178\",\"fiber\":\"7\"} and r[\"name\"]==\"Bean Soup\" and r[\"description\"].endswith(\"@someone for the idea.\") and not r[\"leftover\"]'"
        st "importer: bullets without spaces" "cd $t && python3 -c 'import importer as m; r=m.parse_caption(\"330 calories. 50g protein. Quick.\\n\\nIngredients (1 bowl):• 1 tin tuna, drained• 2 celery stick, diced\\nDressing:• 1 tbsp brine• Salt\\n\\nMethod:\\n1. Dice.\\n2. Mix.\"); assert r[\"name\"]==\"\" and r[\"servings\"]==\"1 bowl\" and r[\"ingredients\"]==[\"1 tin tuna, drained\",\"2 celery stick, diced\",\"Dressing:\",\"1 tbsp brine\",\"Salt\"] and len(r[\"steps\"])==2, r'"
        st "importer: amount, unit, food, note" "cd $t && python3 -c 'import importer as m; K=m.KITCHEN; w=lambda t: [K.written(x) for x in K.rows(t)]; assert w(\"200g light cream cheese\")==[\"¾ cup light cream cheese (7 oz)\"] and w(\"2 Courgettes, diced\")==[\"2 zucchinis (diced)\"] and len(w(\"Salt, pepper & garlic powder — to taste\"))==3 and not K.clear(K.rows(\"egg yolk + sesame seeds\")[0]) and K.read(\"1½ tsp cumin (ground)\")[\"q\"]==1.5'"
        st "importer: loose and measured amounts" "cd $t && python3 -c 'import importer as m; K=m.KITCHEN; w=lambda t: K.written(K.rows(t)[0]); assert w(\"Fresh spinach — A generous handful (approx. 30g / 1 cup)\")==\"1 cup spinach (fresh, a generous handful)\" and w(\"Salt — a small pinch\")==\"1 pinch salt (small)\" and w(\"60g chickpeas (approx. ¼ cup)\")==\"⅓ cup chickpeas (2 oz)\" and w(\"Syrup — a splash (approx. 30ml)\")==\"2 tbsp syrup (a splash)\"'"
        st "importer: metric to US in steps"  "cd $t && python3 -c 'import importer as m; T=m.KITCHEN.text; assert T(\"Bake at 180°C for 20 min\")==\"Bake at 350°F for 20 min\" and T(\"200°C / 400°F\")==\"400°F\" and T(\"Over 40g protein\")==\"Over 40g protein\"'"
        st "importer: names, keys, file check" "cd $t && python3 -c 'import importer as m; assert m.amount(\"1 1/2\")==1.5 and m.food_key(\"Onions\")==m.food_key(\"onion\") and m.unit_key(\"tbsp\")==\"tablespoon\" and m.bad_name(\"330 calories\") and not m.bad_name(\"Tuna salad\") and m.fingerprint(\"a  b\",\"\",[(0.333,\"x\")],[])==m.fingerprint(\"a b\",None,[(0.33,\"x\")],[])'"
        st "importer: reads a Paprika recipe" "cd $t && python3 -c 'import importer as m; r=m.from_paprika({\"name\":\"Loaf\",\"ingredients\":\"1 1/2 pounds ground beef (80/20)\\n**For the glaze:**\\n1 cup whole milk\",\"directions\":\"1. Mix.\\n\\n2. Bake.\",\"servings\":\"Serves 6\",\"cook_time\":\"1 hr 5 min\",\"nutritional_info\":\"Saturated Fat: 9g\\nFat: 24g\",\"rating\":4}); assert r[\"ingredients\"]==[\"1½ lb ground beef (80/20)\",\"For the glaze:\",\"1 cup whole milk\"] and r[\"steps\"]==[\"Mix.\",\"Bake.\"] and (r[\"servings\"],r[\"cook\"],r[\"nutrition\"],r[\"rating\"])==(\"6 servings\",65,{\"fat\":\"24\"},4), r'"
        st "importer: writes a Paprika recipe" "cd $t && python3 -c 'import importer as m; d={\"id\":\"x\",\"name\":\"Loaf\",\"recipeServings\":4,\"recipeIngredient\":[{\"title\":\"Base\",\"quantity\":1.5,\"unit\":{\"name\":\"cup\",\"pluralName\":\"cups\"},\"food\":{\"name\":\"milk\"},\"note\":\"warm\"}],\"recipeInstructions\":[{\"text\":\"Mix.\"},{\"text\":\"Bake.\"}]}; p=m.to_paprika(d); assert p[\"ingredients\"]==\"Base:\\n1 1/2 cups milk (warm)\" and p[\"directions\"]==\"Mix.\\n\\nBake.\" and p[\"servings\"]==\"4 servings\" and p[\"uid\"]==m.to_paprika(d)[\"uid\"], p'"
        st "importer: several links"        "cd $t && python3 -c 'import importer as m; a,b=[\"https://www.instagram.com/reel/\"+x*6+\"/\" for x in \"AB\"]; f=lambda t:[i[\"source\"] for i in m.split_input(t)]; assert f(a+\"?x=1 \"+b+\"\\n\"+a)==[a,b] and f(a+\"\\n\"+\"word \"*40+b)==[a] and f(\"just text\")==[\"\"]'"
        st "importer: only Instagram hosts" "cd $t && python3 -c 'import importer as m; assert m.host_ok(\"https://www.instagram.com/reel/x\",\"instagram.com\") and not m.host_ok(\"https://instagram.com.evil.com/\",\"instagram.com\") and not m.host_ok(\"https://192.168.0.1/\",\"instagram.com\") and not m.LINK.search(\"http://127.0.0.1/reel/abcdef\")'"
    fi
    st "pipes survive a match on line one"  'set -o pipefail; for _ in 1 2 3 4 5; do seq 200000 | has -x 1 || exit 1; done'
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
$SCRIPT_NAME v$SCRIPT_VERSION -- Mealie and Tandoor on Docker: install and manage

Usage: sudo $(basename "$SCRIPT_PATH") [options] [action]

Actions (default: interactive menu)
  --install               Full install / reconfigure (wizard, vault, Docker, containers, admin accounts)
  --apply                 Put the saved settings into effect
  --refresh               Pull the current versions again (also PostgreSQL and the proxy), then apply
  --start | --stop | --restart
  --status                Settings, container state, addresses
  --addresses             Every address that works, and any name Tandoor refused
  --logs WHAT [N]         Last N log lines of mealie, tandoor, importer, mealie-db, tandoor-db or proxy (default 100)
  --import [LINK...|-]    Import from one or more Instagram links, or from links or a caption on stdin (-).
                          One link: you can correct the recipe before it is saved. Several: one after the other,
                          each recipe is shown before it is saved, and ones you have are skipped
  --clean-recipes         Make a backup, then open the way for the importer's Clean up page: split ingredients in
                          Mealie, merge duplicate foods and units, fix wrong units, bad names and double recipes,
                          or apply a file with cleaned-up recipes
  --check-updates         Compare with the newest releases
  --update [APP [VER]]    Update both apps or one, optionally to a given version. Makes a safety copy first and
                          rolls back by itself when the new version does not come up
  --db-upgrade IMAGE      Convert the databases to a newer PostgreSQL, e.g. postgres:18; goes back if that fails
  --show-config           Print all settings
  --set KEY VALUE         Change one setting (see --show-config), then --apply
  --extra APP             Edit extra app options such as single sign-on (<conf>/APP.env), then --apply
  --password              New password for ADMIN_USER in both apps (prompt, or one line on stdin)
  --smtp-password         Store the mail server password (prompt, or one line on stdin), then --apply
  --backup [--portable]   Back up data, settings and secrets. Portable: passphrase-encrypted, restores on any host
  --restore FILE          Restore a backup (keyword RESTORE); works on a host with nothing installed
  --cert-refresh          Pick up a renewed certificate (runs nightly with TLS_MODE=files)
  --disk                  Disk use       --cleanup   Disk use, then cleanup choices
  --disk-notice           Show or clear the low disk space warning in Tandoor and the importer (runs hourly)
  --prune-images          Remove superseded images this installer brought in
  --dashboard             Write the docker-dashboard entries
  --rekey                 Re-encrypt the vault with the configured SECRETS_BACKEND
  --uninstall [--purge]   Remove the apps (keyword UNINSTALL); --purge also deletes the data
  --self-test             Run the installer's tests (no root needed)
  --version | -h, --help

Options
  --dry-run               Show what would change; change nothing
  --to APP                With --import: mealie, tandoor or both (default: every app that is on)
  --replace               With --import: overwrite recipes you already have from the same link, including your changes
  --yes                   Accept defaults for all prompts; with --import: save without review
  --passphrase-file FILE  Portable backup passphrase (first line); or set MT_BACKUP_PASSPHRASE
  --confirm KEYWORD       Pre-answer a typed confirmation (UNINSTALL, RESTORE)

Unattended install
  sudo ./$(basename "$SCRIPT_PATH") --install --yes

Files
  $CONF_FILE   settings       $SECRETS_FILE   encrypted vault
  <DATA_DIR>/mealie, /tandoor    recipes and databases       $MT_LOG_DIR/   run logs (newest $LOG_KEEP)
EOT
}

check_root() {
    [[ $EUID -eq 0 ]] && return 0
    command -v sudo >/dev/null 2>&1 || die "Run as root (sudo not found)."
    exec sudo -E bash "$SCRIPT_PATH" "$@"
}

acquire_lock() {
    exec 9>"$MT_LOCK_FILE"
    # a scheduled run waits for an open menu instead of skipping the night's backup
    if ! is_tty; then flock -w 1800 9 && return 0; fi
    flock -n 9 || die "Another $SCRIPT_NAME run is in progress ($MT_LOCK_FILE)."
}

main() {
    local action="menu" arg1="" arg2="" set_k="" set_v=""; local -a orig=("$@")
    need() { [[ -n "${2:-}" ]] || die "$1 needs a value"; }
    while (( $# )); do
        case "$1" in
            --install|--apply|--refresh|--start|--stop|--restart|--status|--addresses|--show-config|--check-updates|--password|--smtp-password|--backup|--cert-refresh|--disk|--disk-notice|--cleanup|--prune-images|--dashboard|--rekey|--uninstall|--self-test)
                             action=${1#--} ;;
            --logs)          action=logs; need "$1" "${2:-}"; arg1=$2; shift; [[ "${2:-}" =~ ^[0-9]+$ ]] && { arg2=$2; shift; } ;;
            --update)        action=update
                             if [[ -n "${2:-}" && "$2" != --* ]]; then valid_app "$2" || die "Unknown app '$2' (mealie or tandoor)"; arg1=$2; shift
                                 if [[ -n "${2:-}" && "$2" != --* ]]; then arg2=${2#v}; shift; fi
                             fi ;;
            --db-upgrade)    action=db-upgrade; need "$1" "${2:-}"; arg1=$2; shift ;;
            --clean-recipes) action=clean-recipes ;;
            --import)        action=import; while [[ -n "${2:-}" && ( "$2" == - || "$2" != -* ) ]]; do arg1+="${arg1:+$'\n'}$2"; shift; done ;;
            --to)            need "$1" "${2:-}"; in_list "$2" mealie tandoor both || die "--to needs mealie, tandoor or both"; IMPORT_TO=$2; shift ;;
            --replace)       IMPORT_REPLACE=1 ;;
            --extra)         action=extra; need "$1" "${2:-}"; valid_app "$2" || die "Unknown app '$2' (mealie or tandoor)"; arg1=$2; shift ;;
            --set)           action="set"; (( $# >= 3 )) || die "--set needs KEY VALUE"; set_k=$2; set_v=$3; shift 2 ;;
            --restore)       action=restore; need "$1" "${2:-}"; arg1=$2; shift ;;
            --portable)      BACKUP_FORMAT_OPT=portable ;;
            --host-bound)    BACKUP_FORMAT_OPT=host ;;
            --purge)         PURGE_OPT=1 ;;
            --passphrase-file) need "$1" "${2:-}"; PASSPHRASE_FILE_OPT=$2; shift ;;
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
    # The hourly disk check gives way to anything else that runs, and keeps no log of its own
    if [[ "$action" == disk-notice ]] && ! is_tty; then
        exec 9>"$MT_LOCK_FILE"; flock -n 9 || exit 0
        load_config; disk_notice; exit 0
    fi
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
        db-upgrade)    db_upgrade "$arg1" ;;
        import)        import_recipe "$arg1" ;;
        clean-recipes) clean_recipes ;;
        extra)         edit_extra "$arg1" ;;
        set)           set_conf_value "$set_k" "$set_v"; save_config; log_info "Run --apply to put it into effect." ;;
        password)      set_admin_password ;;
        smtp-password) set_smtp_password; log_info "Run --apply to put it into effect." ;;
        backup)        do_backup ;;
        restore)       do_restore "$arg1" ;;
        cert-refresh)  cert_refresh ;;
        disk)          disk_report ;;
        disk-notice)   disk_notice ;;
        cleanup)       disk_cleanup_menu ;;
        prune-images)  prune_old_images ;;
        dashboard)     dashboard_register ;;
        rekey)         secrets_rekey ;;
        uninstall)     uninstall_stack ;;
    esac
    _log_file INFO "Finished action=$action"
}

main "$@"#!/usr/bin/env bash
# =============================================================================
#  mealie-tandoor-installer.sh
#  Installer and lifecycle manager for two self-hosted recipe managers (Docker):
#    Mealie   recipes, meal plans, shopping lists   https://github.com/mealie-recipes/mealie
#    Tandoor  recipes, meal plans, shopping lists   https://github.com/TandoorRecipes/recipes
#  Install either one or both. Includes a small web page that imports recipes from Instagram links and captions
#  into them, without AI. Runs on any Docker host.
#
#  Version   : SCRIPT_VERSION below is the authoritative version string
#  Changelog : CHANGELOG.md (per-version history)
#  Docs      : README.md, QUICKSTART.md
#  Author    : netgeek1 & Claude (Anthropic)
#
#  Usage     : sudo ./mealie-tandoor-installer.sh              interactive menu
#              sudo ./mealie-tandoor-installer.sh --install    full install / reconfigure
#              sudo ./mealie-tandoor-installer.sh --help       all CLI flags
#
#  Requires  : bash 4.4+, Ubuntu or Debian (amd64/arm64), root (re-execs via sudo)
#              Docker and other prerequisites are installed when missing.
#  License   : MIT (this script). Mealie is AGPL-3.0, Tandoor is AGPL-3.0 with extra terms; neither is
#              bundled here, both are downloaded from their own projects.
# =============================================================================
set -Eeuo pipefail
umask 022

readonly SCRIPT_VERSION="1.6.1"
readonly SCRIPT_NAME="mealie-tandoor-installer"
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH

# -----------------------------------------------------------------------------
# PATHS (overridable via environment for testing; normal use leaves these alone)
# -----------------------------------------------------------------------------
MT_CONF_DIR="${MT_CONF_DIR:-/etc/mealie-tandoor}"
MT_STATE_DIR="${MT_STATE_DIR:-/var/lib/mealie-tandoor-installer}"
MT_LOG_DIR="${MT_LOG_DIR:-/var/log/mealie-tandoor}"
MT_INSTALL_BIN="${MT_INSTALL_BIN:-/usr/local/sbin/mealie-tandoor}"
MT_LOCK_FILE="${MT_LOCK_FILE:-/run/mealie-tandoor-installer.lock}"
CRON_FILE="${CRON_FILE:-/etc/cron.d/mealie-tandoor}"
DD_CONF_FILE="${DD_CONF_FILE:-/etc/docker-dashboard/dashboard.conf}"
GITHUB_BASE="${GITHUB_BASE:-https://github.com}"
IPV6_PROC="${IPV6_PROC:-/proc/net/if_inet6}"

CONF_FILE="$MT_CONF_DIR/mealie-tandoor.conf"
SECRETS_FILE="$MT_CONF_DIR/secrets.enc"
KEY_FILE="$MT_CONF_DIR/.secrets.key"
LOG_KEEP=20

readonly PROJECT_NAME="mealie-tandoor"
readonly LABEL="com.netgeek1.mealie-tandoor.installer"
readonly MEALIE_REPO="mealie-recipes/mealie"
readonly TANDOOR_REPO="TandoorRecipes/recipes"
# Container-side ports: the apps' own, and the ones the bundled HTTPS proxy listens on
declare -rA APP_PORT=( [mealie]=9000 [tandoor]=8080 [importer]=8000 )
declare -rA GATE_PORT=( [mealie]=9001 [tandoor]=9002 [importer]=9003 )
declare -rA APP_TITLE=( [mealie]="Mealie" [tandoor]="Tandoor" [importer]="Importer" )
declare -rA APP_HEALTH=( [mealie]="/api/app/about" [tandoor]="/accounts/login/" [importer]="/health" )
readonly ALL_APPS="mealie tandoor"                    # have data, backups and updates
readonly ALL_SERVICES="$ALL_APPS importer"            # have an address

# -----------------------------------------------------------------------------
# CONFIG MODEL (host/container settings -> $CONF_FILE)
# -----------------------------------------------------------------------------
CONF_KEYS=( INSTALL_DIR DATA_DIR BACKUP_DIR BACKUP_KEEP BACKUP_FORMAT BACKUP_PASSPHRASE_FILE BACKUP_SCHEDULE
            BIND_ADDRESS HOST_IP TIMEZONE
            ADMIN_SETUP ADMIN_USER ADMIN_EMAIL
            MEALIE_ENABLED MEALIE_IMAGE MEALIE_VERSION MEALIE_PORT MEALIE_URL MEALIE_CONTAINER MEALIE_MEM_LIMIT
            MEALIE_DB MEALIE_SIGNUP
            TANDOOR_ENABLED TANDOOR_IMAGE TANDOOR_VERSION TANDOOR_PORT TANDOOR_URL TANDOOR_HOSTS TANDOOR_CONTAINER
            TANDOOR_MEM_LIMIT TANDOOR_WORKERS TANDOOR_SIGNUP TANDOOR_IMPORT_LIMIT
            IMPORTER_ENABLED IMPORTER_IMAGE IMPORTER_PORT IMPORTER_URL IMPORTER_CONTAINER IMPORTER_MEM_LIMIT
            POSTGRES_IMAGE POSTGRES_MEM_LIMIT
            SMTP_HOST SMTP_PORT SMTP_SECURITY SMTP_USER SMTP_FROM
            TLS_MODE TLS_CERT_FILE TLS_KEY_FILE TRUSTED_PROXIES PROXY_IMAGE PROXY_CONTAINER
            SERVICE_USER SERVICE_UID SERVICE_GID RESTART_POLICY LOG_MAX_SIZE LOG_MAX_FILE SECRETS_BACKEND
            DASHBOARD_LINK MEALIE_SUBDOMAIN TANDOOR_SUBDOMAIN IMPORTER_SUBDOMAIN )
declare -A CFG=()
declare -A CONF_HELP=(
    [INSTALL_DIR]="Compose file and proxy config location"
    [DATA_DIR]="Persistent data: <DATA_DIR>/mealie, /tandoor, /proxy"
    [BACKUP_DIR]="Where backups are written"
    [BACKUP_KEEP]="Backup archives to keep (oldest pruned)"
    [BACKUP_FORMAT]="host (restores on this host) | portable (passphrase-encrypted, restores on any host)"
    [BACKUP_PASSPHRASE_FILE]="Root-only file with the portable-backup passphrase, for unattended backups (empty = ask)"
    [BACKUP_SCHEDULE]="Daily backup time HH:MM, or off (each app pauses while it is copied)"
    [BIND_ADDRESS]="Host address to publish on (0.0.0.0 = all, or one IP; 127.0.0.1 behind a proxy on this host)"
    [HOST_IP]="This host's address on your network, used in links and by Tandoor's address check (empty = detect it)"
    [TIMEZONE]="Container timezone"
    [ADMIN_SETUP]="yes | no: create the first admin account in each app (no = do it yourself in the browser)"
    [ADMIN_USER]="Name of that first admin account"
    [ADMIN_EMAIL]="Email address of that first admin account"
    [MEALIE_ENABLED]="yes | no: run Mealie"
    [MEALIE_IMAGE]="Image name"
    [MEALIE_VERSION]="Release such as 3.33.0, or latest / nightly"
    [MEALIE_PORT]="Host port for Mealie"
    [MEALIE_URL]="Main address you open Mealie at (empty = this host's IP and port); used in invitation and email links"
    [MEALIE_CONTAINER]="Container name (its database, if any, gets -db added)"
    [MEALIE_MEM_LIMIT]="Memory limit, e.g. 1g (empty = none)"
    [MEALIE_DB]="sqlite (fine for a household) | postgres (many users, fuzzy search, or data on network storage)"
    [MEALIE_SIGNUP]="yes | no: let anyone who can open Mealie create an account"
    [TANDOOR_ENABLED]="yes | no: run Tandoor"
    [TANDOOR_IMAGE]="Image name"
    [TANDOOR_VERSION]="Release such as 2.7.11, or latest / beta"
    [TANDOOR_PORT]="Host port for Tandoor"
    [TANDOOR_URL]="Main address you open Tandoor at (empty = this host's IP and port)"
    [TANDOOR_HOSTS]="More names Tandoor may be opened at, comma separated (its own IPs and TANDOOR_URL are always accepted)"
    [TANDOOR_CONTAINER]="Container name (its database gets -db added)"
    [TANDOOR_MEM_LIMIT]="Memory limit, e.g. 2g (empty = none)"
    [TANDOOR_WORKERS]="Web server processes; each takes about 200 MB"
    [TANDOOR_IMPORT_LIMIT]="Recipe imports per person per hour; one Instagram recipe takes about 3 to 6 (Tandoor itself uses 60)"
    [TANDOOR_SIGNUP]="yes | no: let anyone who can open Tandoor create an account"
    [IMPORTER_ENABLED]="yes | no: run the recipe importer page (Instagram links and pasted captions)"
    [IMPORTER_IMAGE]="Python image the importer runs in"
    [IMPORTER_PORT]="Host port for the importer"
    [IMPORTER_URL]="Main address you open the importer at (empty = this host's IP and port)"
    [IMPORTER_CONTAINER]="Container name"
    [IMPORTER_MEM_LIMIT]="Memory limit, e.g. 192m (empty = none)"
    [POSTGRES_IMAGE]="PostgreSQL image, not an -alpine one. Move to a new major version with --db-upgrade IMAGE"
    [POSTGRES_MEM_LIMIT]="Memory limit per database, e.g. 512m (empty = none)"
    [SMTP_HOST]="Mail server for invitations and password resets, both apps (empty = no mail)"
    [SMTP_PORT]="Mail server port"
    [SMTP_SECURITY]="starttls | ssl | none"
    [SMTP_USER]="Mail server login (empty = none; the password is kept in the vault)"
    [SMTP_FROM]="Sender address"
    [TLS_MODE]="off | files (your certificate) | internal (own CA, browsers warn until you trust it)"
    [TLS_CERT_FILE]="TLS_MODE=files: certificate with chain (PEM) on this host"
    [TLS_KEY_FILE]="TLS_MODE=files: private key (PEM, no passphrase)"
    [TRUSTED_PROXIES]="Your own reverse proxy's IPs/CIDRs, comma separated (empty = defaults)"
    [PROXY_IMAGE]="Caddy image for HTTPS (pin)"
    [PROXY_CONTAINER]="Proxy container name"
    [SERVICE_USER]="Account the containers run as (nologin, not in docker group)"
    [SERVICE_UID]="Fixed UID for a new service account (empty = system-assigned)"
    [SERVICE_GID]="Fixed GID for a new service account (empty = system-assigned)"
    [RESTART_POLICY]="unless-stopped | always | on-failure | no"
    [LOG_MAX_SIZE]="docker json-file log size before rotation, e.g. 10m"
    [LOG_MAX_FILE]="docker log files to keep"
    [SECRETS_BACKEND]="auto | systemd-creds | openssl (vault encryption)"
    [DASHBOARD_LINK]="auto | yes | no: add docker-dashboard entries when it is installed on this host"
    [MEALIE_SUBDOMAIN]="docker-dashboard name for Mealie (<name>.<domain>)"
    [TANDOOR_SUBDOMAIN]="docker-dashboard name for Tandoor (<name>.<domain>)"
    [IMPORTER_SUBDOMAIN]="docker-dashboard name for the importer (<name>.<domain>)"
)

# -----------------------------------------------------------------------------
# SECRETS MODEL (encrypted -> $SECRETS_FILE)
# -----------------------------------------------------------------------------
SECRET_KEYS=( TANDOOR_SECRET_KEY TANDOOR_DB_PASSWORD MEALIE_DB_PASSWORD ADMIN_PASSWORD SMTP_PASSWORD )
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
IMPORT_TO=""                # --to
IMPORT_REPLACE=0            # --replace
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
    mkdir -p "$MT_LOG_DIR"
    chmod 750 "$MT_LOG_DIR"
    LOG_FILE="$MT_LOG_DIR/installer-$(date +%F_%H-%M-%S).log"
    : >"$LOG_FILE"
    chmod 640 "$LOG_FILE"
    local old
    while IFS= read -r old; do rm -f -- "$old"; done < <(ls -1t "$MT_LOG_DIR"/installer-*.log 2>/dev/null | tail -n +$((LOG_KEEP + 1)))
}

# -----------------------------------------------------------------------------
# GENERIC HELPERS
# -----------------------------------------------------------------------------
is_tty() { [[ -t 0 ]]; }
# has GREP-ARGS  -- for pipes: grep -q stops reading early, which under pipefail can turn a match into a failure
has() { grep "$@" >/dev/null; }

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
    tmp=$(mktemp "$(dirname "$path")/.mt-tmp.XXXXXX")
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
valid_hhmm()     { [[ "$1" == off || "$1" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; }
valid_label()    { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]]; }

valid_email()    { [[ "$1" =~ ^[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9]([A-Za-z0-9.-]{0,180}[A-Za-z0-9])?$ ]]; }
valid_host()     { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,250}[A-Za-z0-9])?$ ]]; }
valid_hosts()    { [[ -z "$1" ]] && return 0; local h; local -a l; [[ "$1" != *, ]] || return 1; IFS=, read -ra l <<<"$1"; for h in "${l[@]}"; do valid_host "$h" || return 1; done; }
# The -alpine images cannot create a database as an unprivileged account, so they are refused
valid_pgimage()  { valid_image "$1" && [[ "$1" != *alpine* && "$(pg_major "$1")" =~ ^[0-9]+$ ]]; }
pg_major()       { local t=${1%%@*}; t=${t##*/}; [[ "$t" == *:* ]] || return 0; t=${t##*:}; printf '%s' "${t%%[!0-9]*}"; }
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
        MEALIE_ENABLED|TANDOOR_ENABLED|IMPORTER_ENABLED|ADMIN_SETUP|MEALIE_SIGNUP|TANDOOR_SIGNUP) valid_yesno "$v" ;;
        ADMIN_USER)                            [[ "$v" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] ;;
        ADMIN_EMAIL)                           valid_email "$v" && [[ "${v,,}" != changeme@example.com ]] ;;
        MEALIE_IMAGE|TANDOOR_IMAGE)            valid_repo "$v" ;;
        MEALIE_VERSION|TANDOOR_VERSION)        valid_version "$v" ;;
        MEALIE_PORT|TANDOOR_PORT|IMPORTER_PORT|SMTP_PORT) valid_port "$v" ;;
        MEALIE_URL|TANDOOR_URL|IMPORTER_URL)   valid_app_url "$v" ;;
        TANDOOR_HOSTS)                         valid_hosts "$v" ;;
        MEALIE_CONTAINER|TANDOOR_CONTAINER|IMPORTER_CONTAINER|PROXY_CONTAINER) valid_name "$v" && (( ${#v} >= 2 )) ;;
        MEALIE_MEM_LIMIT|TANDOOR_MEM_LIMIT|IMPORTER_MEM_LIMIT|POSTGRES_MEM_LIMIT) valid_memlimit "$v" ;;
        MEALIE_DB)                             in_list "$v" sqlite postgres ;;
        TANDOOR_IMPORT_LIMIT)                  valid_uint "$v" && (( ${#v} <= 6 && 10#$v >= 1 )) ;;
        TANDOOR_WORKERS)                       valid_uint "$v" && (( 10#$v <= 32 )) ;;
        POSTGRES_IMAGE)                        valid_pgimage "$v" ;;
        SMTP_HOST)                             [[ -z "$v" ]] || valid_host "$v" ;;
        SMTP_SECURITY)                         in_list "$v" starttls ssl none ;;
        SMTP_USER)                             [[ -z "$v" || "$v" =~ ^[A-Za-z0-9._%+@=-]{1,200}$ ]] ;;
        SMTP_FROM)                             [[ -z "$v" ]] || valid_email "$v" ;;
        TLS_MODE)                              in_list "$v" off files internal ;;
        TRUSTED_PROXIES)                       valid_cidrs "$v" ;;
        PROXY_IMAGE|IMPORTER_IMAGE)            valid_image "$v" ;;
        SERVICE_USER)                          valid_user "$v" ;;
        SERVICE_UID|SERVICE_GID)               valid_id "$v" ;;
        RESTART_POLICY)                        in_list "$v" unless-stopped always on-failure no ;;
        LOG_MAX_SIZE)                          valid_size "$v" ;;
        SECRETS_BACKEND)                       in_list "$v" auto systemd-creds openssl ;;
        DASHBOARD_LINK)                        in_list "$v" auto yes no ;;
        MEALIE_SUBDOMAIN|TANDOOR_SUBDOMAIN|IMPORTER_SUBDOMAIN) valid_label "$v" ;;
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
        [INSTALL_DIR]="/opt/mealie-tandoor"
        [DATA_DIR]="/opt/mealie-tandoor/data"
        [BACKUP_DIR]="/var/backups/mealie-tandoor"
        [BACKUP_KEEP]="10"
        [BACKUP_FORMAT]="host"
        [BACKUP_PASSPHRASE_FILE]=""
        [BACKUP_SCHEDULE]="off"
        [BIND_ADDRESS]="0.0.0.0"
        [HOST_IP]=""
        [TIMEZONE]="$(detect_timezone)"
        [ADMIN_SETUP]="yes"
        [ADMIN_USER]="admin"
        [ADMIN_EMAIL]="admin@example.com"
        [MEALIE_ENABLED]="yes"
        [MEALIE_IMAGE]="ghcr.io/mealie-recipes/mealie"
        [MEALIE_VERSION]="3.33.0"
        [MEALIE_PORT]="9925"
        [MEALIE_URL]=""
        [MEALIE_CONTAINER]="mealie"
        [MEALIE_MEM_LIMIT]="1g"
        [MEALIE_DB]="sqlite"
        [MEALIE_SIGNUP]="no"
        [TANDOOR_ENABLED]="yes"
        [TANDOOR_IMAGE]="vabene1111/recipes"
        [TANDOOR_VERSION]="2.7.11"
        [TANDOOR_PORT]="9926"
        [TANDOOR_URL]=""
        [TANDOOR_HOSTS]=""
        [TANDOOR_CONTAINER]="tandoor"
        [TANDOOR_MEM_LIMIT]="2g"
        [TANDOOR_WORKERS]="3"
        [TANDOOR_IMPORT_LIMIT]="2000"
        [TANDOOR_SIGNUP]="no"
        [IMPORTER_ENABLED]="yes"
        [IMPORTER_IMAGE]="python:3.13-alpine"
        [IMPORTER_PORT]="9927"
        [IMPORTER_URL]=""
        [IMPORTER_CONTAINER]="recipe-importer"
        [IMPORTER_MEM_LIMIT]="192m"
        [POSTGRES_IMAGE]="postgres:17"
        [POSTGRES_MEM_LIMIT]="512m"
        [SMTP_HOST]=""
        [SMTP_PORT]="587"
        [SMTP_SECURITY]="starttls"
        [SMTP_USER]=""
        [SMTP_FROM]=""
        [TLS_MODE]="off"
        [TLS_CERT_FILE]=""
        [TLS_KEY_FILE]=""
        [TRUSTED_PROXIES]=""
        [PROXY_IMAGE]="caddy:2.11.9-alpine"
        [PROXY_CONTAINER]="mealie-tandoor-proxy"
        [SERVICE_USER]="recipeapps"
        [SERVICE_UID]=""
        [SERVICE_GID]=""
        [RESTART_POLICY]="unless-stopped"
        [LOG_MAX_SIZE]="10m"
        [LOG_MAX_FILE]="3"
        [SECRETS_BACKEND]="auto"
        [DASHBOARD_LINK]="auto"
        [MEALIE_SUBDOMAIN]="mealie"
        [TANDOOR_SUBDOMAIN]="tandoor"
        [IMPORTER_SUBDOMAIN]="recipe-import"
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
        printf '# Edit with the menu (Settings) or: %s --set KEY VALUE\n' "$(basename "$MT_INSTALL_BIN")"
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
    [[ -n "$(enabled_apps)" ]] || { log_error "Both apps are turned off; set MEALIE_ENABLED or TANDOOR_ENABLED to yes."; return 1; }
    local a dup
    dup=$(for a in $(enabled_services); do app_cfg "$a" PORT; printf '\n'; done | sort | uniq -d | head -n1)
    [[ -z "$dup" ]] || { log_error "Port $dup is set for more than one of Mealie, Tandoor and the importer."; return 1; }
    if [[ "${CFG[TLS_MODE]}" == files ]]; then
        [[ -n "${CFG[TLS_CERT_FILE]}" && -n "${CFG[TLS_KEY_FILE]}" ]] || { log_error "TLS_MODE=files needs TLS_CERT_FILE and TLS_KEY_FILE."; return 1; }
    fi
    if [[ -n "${CFG[SMTP_HOST]}" && -z "${CFG[SMTP_FROM]}" ]]; then log_error "SMTP_HOST needs a sender address in SMTP_FROM."; return 1; fi
    local -a names=("${CFG[MEALIE_CONTAINER]}" "${CFG[TANDOOR_CONTAINER]}" "${CFG[IMPORTER_CONTAINER]}" "${CFG[PROXY_CONTAINER]}" "$(db_container mealie)" "$(db_container tandoor)")
    [[ $(printf '%s\n' "${names[@]}" | sort -u | wc -l) -eq 6 ]] || { log_error "Container names must differ: ${names[*]}"; return 1; }
}

# -----------------------------------------------------------------------------
# APP HELPERS   (app = mealie | tandoor)
# -----------------------------------------------------------------------------
app_key()      { printf '%s_%s' "${1^^}" "$2"; }                 # app_key mealie PORT -> MEALIE_PORT
app_cfg()      { printf '%s' "${CFG[$(app_key "$1" "$2")]}"; }
app_on()       { [[ "$(app_cfg "$1" ENABLED)" == yes ]]; }
enabled_apps() { local a; for a in $ALL_APPS; do app_on "$a" && printf '%s ' "$a"; done; return 0; }

enabled_services() { enabled_apps; if app_on importer; then printf 'importer '; fi; }
app_repo()     { if [[ "$1" == mealie ]]; then printf '%s' "$MEALIE_REPO"; else printf '%s' "$TANDOOR_REPO"; fi; }
app_data()     { printf '%s/%s' "${CFG[DATA_DIR]}" "$1"; }
valid_app()    { in_list "$1" mealie tandoor; }

image_ref() {   # Mealie tags its releases v3.33.0, Tandoor 2.7.11
    local v; v=$(app_cfg "$1" VERSION)
    [[ "$1" == mealie ]] && is_semver "$v" && v="v$v"
    printf '%s:%s' "$(app_cfg "$1" IMAGE)" "$v"
}
image_id()     { docker image inspect -f '{{.Id}}' "$1" 2>/dev/null || true; }

# Databases: Tandoor always has its own PostgreSQL, Mealie only with MEALIE_DB=postgres
app_db()       { [[ "$1" == tandoor || "${CFG[MEALIE_DB]}" == postgres ]]; }
any_db()       { local a; for a in $(enabled_apps); do app_db "$a" && return 0; done; return 1; }
db_container() { printf '%s-db' "$(app_cfg "$1" CONTAINER)"; }
db_dir()       { printf '%s/db' "$(app_data "$1")"; }
app_files()    { if [[ "$1" == mealie ]]; then printf files; else printf media; fi; }      # what is backed up besides the database
app_env_file() { printf '%s/%s.env' "$MT_CONF_DIR" "$1"; }

tls_on()       { [[ "${CFG[TLS_MODE]}" != off ]]; }
gate_on()      { tls_on; }                                        # the bundled Caddy proxy only does HTTPS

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

app_hosts() {   # every name and address APP can be opened at without an extra setting, the main one first
    local h
    { url_host "$(app_url "$1")"; printf '\n'; host_ips; hostname -s | tr '[:upper:]' '[:lower:]'
      [[ "$1" == tandoor && -n "${CFG[TANDOOR_HOSTS]}" ]] && tr ',' '\n' <<<"${CFG[TANDOOR_HOSTS]}"
      printf 'localhost\n127.0.0.1\n'
    } | while read -r h; do [[ "$h" == *:* ]] && h="[$h]"; printf '%s\n' "$h"; done | awk 'NF && !s[tolower($0)]++'
}
# Tandoor (Django) answers "Bad Request (400)" at a name that is not in ALLOWED_HOSTS. The container's own names
# are there for a reverse proxy that passes them on.
tandoor_allowed() { { app_hosts tandoor; printf 'tandoor\n%s\n' "${CFG[TANDOOR_CONTAINER]}"; } | awk 'NF && !s[tolower($0)]++' | paste -sd, -; }
# Forms are accepted from the page's own address; these cover a reverse proxy that does not say it uses HTTPS
tandoor_origins() {
    local h
    { app_url tandoor; printf '\n'
      while read -r h; do printf '%s://%s:%s\n' "$(own_scheme)" "$h" "${CFG[TANDOOR_PORT]}"; done < <(app_hosts tandoor)
      [[ -n "${CFG[TANDOOR_HOSTS]}" ]] && tr ',' '\n' <<<"${CFG[TANDOOR_HOSTS]}" | sed 's#^#https://#'
      true
    } | awk 'NF && !s[$0]++' | paste -sd, -
}
# tandoor_rejected  -- names Tandoor refused since its container started, and still would
tandoor_rejected() {
    local log ok h
    log=$(docker logs "${CFG[TANDOOR_CONTAINER]}" 2>&1 | grep -oE "Invalid HTTP_HOST header: '[^']+'" | sed "s/^[^']*'//; s/'\$//" | sort -u) || return 0
    ok=$(tandoor_allowed | tr ',' '\n')
    while read -r h; do
        [[ -n "$h" ]] || continue
        h=$(url_host "http://$h"); valid_host "$h" && ! grep -qixF -- "$h" <<<"$ok" && printf '%s\n' "${h,,}"
    done <<<"$log" | sort -u
    return 0
}

# -----------------------------------------------------------------------------
# SECRETS VAULT (Tandoor's secret key, database passwords, first admin password, mail password)
# -----------------------------------------------------------------------------
state_get() { cat "$MT_STATE_DIR/$1" 2>/dev/null || true; }

state_set() { (( DRY_RUN )) && return 0; mkdir -p "$MT_STATE_DIR"; printf '%s\n' "$2" >"$MT_STATE_DIR/$1"; }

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
        printf '# mealie-tandoor-secrets v1 backend=%s\n' "$backend"
        case "$backend" in
            systemd-creds) systemd-creds encrypt --name=mealie-tandoor-secrets - - ;;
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
    [[ "$hdr" == "# mealie-tandoor-secrets v1 backend="* ]] || return 1
    backend=${hdr##*backend=}
    case "$backend" in
        systemd-creds) tail -n +2 "$SECRETS_FILE" | systemd-creds decrypt --name=mealie-tandoor-secrets - - ;;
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

# -----------------------------------------------------------------------------
# FIRST ADMIN ACCOUNT
# Mealie starts with a published default login (changeme@example.com), and Tandoor lets the first visitor create the
# admin. Both are closed right after the first start, unless ADMIN_SETUP=no.
# -----------------------------------------------------------------------------
# The password always arrives on stdin, never on a command line.
readonly MEALIE_PY='
import sys
from mealie.core.security.security import hash_password
from mealie.db.db_setup import session_context
from mealie.repos.repository_factory import AllRepositories
mode, name, mail = sys.argv[1:4]
pw = sys.stdin.readline().rstrip("\n")
with session_context() as s:
    users = AllRepositories(s, group_id=None, household_id=None).users
    if mode == "first":
        u = users.get_one("changeme@example.com", "email")
        if not u:
            print("MT:exists"); sys.exit(0)
    else:
        u = users.get_one(name, "username") or users.get_one(mail.lower(), "email")
        if not u:
            print("MT:nouser"); sys.exit(0)
    users.update_password(u.id, hash_password(pw))
    u = users.get_one(u.id)
    if mode == "first":
        u.username, u.full_name, u.email = name, name, mail.lower()
    u.login_attemps, u.locked_at = 0, None
    users.update(u.id, u)
    print("MT:ok")
'
readonly TANDOOR_PY='
import os, sys
from django.contrib.auth.models import User
from django.contrib.auth.password_validation import validate_password
from django.core.exceptions import ValidationError
from django_scopes import scopes_disabled
from allauth.account.models import EmailAddress
from cookbook.helper.permission_helper import create_space_for_user
mode, name, mail = os.environ["MT_MODE"], os.environ["MT_NAME"], os.environ["MT_MAIL"]
pw = sys.stdin.readline().rstrip("\n")
def run():
    with scopes_disabled():
        if mode == "first":
            if User.objects.exists():
                return "exists"
            u = User(username=name, email=mail, is_superuser=True, is_staff=True)
        else:
            u = User.objects.filter(username=name).first()
            if not u:
                return "nouser"
        try:
            validate_password(pw, user=u)
        except ValidationError as e:
            return "weak " + " ".join(e.messages)
        u.set_password(pw)
        u.save()
        if mode == "first":
            create_space_for_user(u)
            EmailAddress.objects.create(user=u, email=mail, primary=True, verified=True)
        return "ok"
print("MT:" + run())
'
app_python() {   # app_python APP MODE  (password on stdin) -> ok | exists | nouser | weak ... | failed
    local c out; c=$(app_cfg "$1" CONTAINER)
    if [[ "$1" == mealie ]]; then
        out=$(docker exec -i "$c" python -c "$MEALIE_PY" "$2" "${CFG[ADMIN_USER]}" "${CFG[ADMIN_EMAIL]}" 2>&1) || true
    else
        out=$(docker exec -i -e MT_MODE="$2" -e MT_NAME="${CFG[ADMIN_USER]}" -e MT_MAIL="${CFG[ADMIN_EMAIL]}" "$c" \
            /opt/recipes/venv/bin/python manage.py shell -c "$TANDOOR_PY" 2>&1) || true
    fi
    if grep -q '^MT:' <<<"$out"; then sed -n 's/^MT://p' <<<"$out" | tail -n1; else _log_file ERROR "$1 account step: $(tail -n 5 <<<"$out")"; printf 'failed'; fi
}
app_unclaimed() {   # app_unclaimed APP -> does it still have its default login, or no account at all?
    if [[ "$1" == mealie ]]; then app_curl mealie /api/app/about/startup-info 2>/dev/null | has '"isFirstLogin":true'
    else app_curl tandoor /accounts/login/ -o /dev/null -w '%{redirect_url}' 2>/dev/null | has '/setup/'; fi
}
admin_setup() {
    (( DRY_RUN )) && return 0
    local a r pw="" made="" said=""
    for a in $(enabled_apps); do
        app_unclaimed "$a" || continue
        if [[ "${CFG[ADMIN_SETUP]}" == no ]]; then
            if [[ "$a" == mealie ]]; then log_warn "Mealie still has its public default login (changeme@example.com / MyPassword). Sign in and change it now."
            else log_warn "Tandoor has no account yet: the first person to open it becomes the admin. Open it now."; fi
            continue
        fi
        [[ -n "$said" ]] || log_step "First admin account"; said=1
        load_secrets
        pw=${SECRETS[ADMIN_PASSWORD]:-}
        if [[ -z "$pw" ]]; then pw=$(gen_password); set_secret ADMIN_PASSWORD "$pw"; fi
        r=$(app_python "$a" first <<<"$pw")
        case "$r" in
            ok)     log_ok "${APP_TITLE[$a]}: account '${CFG[ADMIN_USER]}' created"; made=1 ;;
            exists) ;;
            *)      log_error "${APP_TITLE[$a]}: the admin account could not be created ($r). It is still open to anyone: sign in and claim it now." ;;
        esac
    done
    [[ -z "$made" ]] || announce_password "$pw"
}
announce_password() {   # shown on screen and kept in a root-only file; never in the run log
    printf '  %s[ OK ]%s Sign in as %s%s%s with password %s%s%s\n' "$G" "$NC" "$B" "${CFG[ADMIN_USER]}" "$NC" "$B" "$1" "$NC"
    printf '%s\n' "$1" | write_file "$MT_CONF_DIR/initial-admin-password" 600 root:root
    log_info "Also in $MT_CONF_DIR/initial-admin-password (root only); delete it once you have stored the password."
}
# set_admin_password  -- new password for ADMIN_USER in every running app; also the way back in after a lost one
set_admin_password() {
    require_installed
    local pw="" a r
    if is_tty; then
        while [[ ${#pw} -lt 10 ]]; do
            ask_secret pw "New password for ${CFG[ADMIN_USER]} (10+ characters, Enter = generate one)"
            [[ -z "$pw" ]] && break
            [[ ${#pw} -lt 10 ]] && log_warn "Too short."
        done
    else
        IFS= read -r pw || true
        [[ -z "$pw" || ${#pw} -ge 10 ]] || die "The password must be at least 10 characters."
    fi
    if (( DRY_RUN )); then log_info "[dry-run] would set the password of '${CFG[ADMIN_USER]}'"; return 0; fi
    local gen=""; if [[ -z "$pw" ]]; then pw=$(gen_password); gen=1; fi
    local done_any=""
    for a in $(enabled_apps); do
        [[ "$(container_state "$(app_cfg "$a" CONTAINER)")" == running ]] || { log_warn "${APP_TITLE[$a]} is not running; skipped."; continue; }
        r=$(app_python "$a" reset <<<"$pw")
        case "$r" in
            ok)     log_ok "${APP_TITLE[$a]}: password of '${CFG[ADMIN_USER]}' changed"; done_any=1 ;;
            nouser) log_warn "${APP_TITLE[$a]} has no account '${CFG[ADMIN_USER]}' (set ADMIN_USER to an existing one)." ;;
            *)      log_error "${APP_TITLE[$a]}: $r" ;;
        esac
    done
    [[ -n "$done_any" ]] || die "No password was changed."
    set_secret ADMIN_PASSWORD "$pw"
    if [[ -n "$gen" ]]; then announce_password "$pw"; else run rm -f -- "$MT_CONF_DIR/initial-admin-password"; fi
}
set_smtp_password() {
    local s=""
    if is_tty; then ask_secret s "Mail server password (hidden)"; else IFS= read -r s || true; fi
    [[ -n "$s" ]] || { log_warn "No password entered."; return 0; }
    set_secret SMTP_PASSWORD "$s"
}

set_secret() {   # set_secret KEY VALUE  (saves the vault)
    load_secrets
    SECRETS[$1]=$2
    (( DRY_RUN )) || install -d -m 0700 "$MT_CONF_DIR"
    save_secrets
}

# secrets_init  -- generate what can be generated, insist on what cannot
secrets_init() {
    log_step "Secrets"
    load_secrets
    local k; local -a need=()
    # Made once and then kept: new ones would lock the databases and sign everybody out
    app_on tandoor && need+=(TANDOOR_SECRET_KEY TANDOOR_DB_PASSWORD)
    app_on mealie && app_db mealie && need+=(MEALIE_DB_PASSWORD)
    for k in "${need[@]}"; do
        [[ -n "${SECRETS[$k]:-}" ]] && continue
        if (( DRY_RUN )); then log_info "[dry-run] would generate $k"; else SECRETS[$k]=$(openssl rand -hex 32); save_secrets; fi
    done
    if [[ -n "${CFG[SMTP_HOST]}" && -n "${CFG[SMTP_USER]}" && -z "${SECRETS[SMTP_PASSWORD]:-}" ]]; then
        (( DRY_RUN )) || die "SMTP_USER is set but its password is missing (--smtp-password, or menu 2 > 5)."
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
                                          --shell /usr/sbin/nologin --comment "mealie-tandoor service account")
        [[ -n "$gid" ]] && gargs+=(--gid "$gid")
        [[ -n "$uid" ]] && uargs+=(--uid "$uid")
        getent group "$u" >/dev/null || run groupadd "${gargs[@]}" "$u"
        run useradd "${uargs[@]}" --gid "$u" "$u"
        (( DRY_RUN )) || log_ok "Created system account '$u' (nologin, no home, not in docker group)"
    fi
    if id -nG "$u" 2>/dev/null | tr ' ' '\n' | has -x docker; then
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
port_listening() { ss -H -ltn 2>/dev/null | awk '{print $4}' | has -E "[:.]$1\$"; }
port_ours()      { docker ps --filter "label=com.docker.compose.project=$PROJECT_NAME" --format '{{.Ports}}' 2>/dev/null | has -E ":$1->"; }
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
    for a in $(enabled_services); do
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
        openssl x509 -in "$c" -noout -checkhost "$h" 2>/dev/null | has 'does match' \
            || openssl x509 -in "$c" -noout -checkip "$h" 2>/dev/null | has 'does match' \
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
# BUNDLED PROXY (Caddy): HTTPS for both apps
# -----------------------------------------------------------------------------
caddy_file() { printf '%s/Caddyfile' "${CFG[INSTALL_DIR]}"; }

site_address() {   # site_address APP -> Caddy site address(es)
    local p=${GATE_PORT[$1]} h out="" s
    case "${CFG[TLS_MODE]}" in
        files) printf 'https://:%s' "$p" ;;
        internal)   # a certificate needs names: everything the app can be opened at
            while read -r h; do s="https://$h:$p"; out+="${out:+, }$s"; done < <(app_hosts "$1")
            printf '%s' "$out" ;;
    esac
}

render_caddyfile() {
    local a first=""
    for a in $(enabled_services); do first=${first:-$a}; done
    printf '# Generated by %s v%s -- do not edit; change settings with the installer.\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf '{\n\tadmin off\n\tpersist_config off\n\tauto_https disable_redirects\n'
    if [[ "${CFG[TLS_MODE]}" == internal ]]; then
        printf '\tskip_install_trust\n\tdefault_sni %s\n' "$(url_host "$(app_url "$first")")"
    fi
    printf '\tservers {\n'
    [[ -n "${CFG[TRUSTED_PROXIES]}" ]] && printf '\t\ttrusted_proxies static %s\n' "${CFG[TRUSTED_PROXIES]//,/ }"
    printf '\t\tlistener_wrappers {\n\t\t\thttp_redirect\n\t\t\ttls\n\t\t}\n\t}\n}\n'
    for a in $(enabled_services); do
        printf '\n%s {\n' "$(site_address "$a")"
        if [[ "${CFG[TLS_MODE]}" == files ]]; then printf '\ttls /tls/cert.pem /tls/key.pem\n'; else printf '\ttls internal\n'; fi
        printf '\treverse_proxy %s:%s\n}\n' "$a" "${APP_PORT[$a]}"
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

# Tandoor's web server always listens on IPv6 as well and stops with an error on a host without it. There it gets
# its own configuration back minus that one line, read from the image so it stays that of the installed version.
nginx_template() { printf '%s/tandoor-nginx.template' "${CFG[INSTALL_DIR]}"; }
write_nginx_template() {
    app_on tandoor && [[ ! -e "$IPV6_PROC" ]] || return 0
    if (( DRY_RUN )); then log_info "[dry-run] no IPv6 on this host: would write $(nginx_template)"; return 0; fi
    local t
    t=$(docker run --rm --network none --entrypoint cat "$(image_ref tandoor)" /opt/recipes/http.d/Recipes.conf.template | grep -v 'listen \[::\]') \
        || die "Could not read Tandoor's web server configuration from $(image_ref tandoor)."
    printf '%s\n' "$t" | write_file "$(nginx_template)" 644 root:root
    log_info "This host has no IPv6: Tandoor's web server listens on IPv4 only"
}

compose_common() {   # compose_common [rw]
    cat <<EOT
    pull_policy: never          # pulled by the installer, so updates never happen by surprise
    user: "$PUID:$PGID"
    restart: "${CFG[RESTART_POLICY]}"
    read_only: $([[ "${1:-}" == rw ]] && echo false || echo true)
    cap_drop: ["ALL"]
    security_opt: ["no-new-privileges:true"]
    labels:
      $LABEL: "$SCRIPT_VERSION"
    logging:
      driver: json-file
      options:
        max-size: "${CFG[LOG_MAX_SIZE]}"
        max-file: "${CFG[LOG_MAX_FILE]}"
EOT
}

render_db_service() {
    local a=$1
    printf '  %s-db:\n    image: "%s"\n    container_name: "%s"\n' "$a" "${CFG[POSTGRES_IMAGE]}" "$(db_container "$a")"
    compose_common
    [[ -n "${CFG[POSTGRES_MEM_LIMIT]}" ]] && printf '    mem_limit: "%s"\n' "${CFG[POSTGRES_MEM_LIMIT]}"
    cat <<EOT
    shm_size: "128m"
    stop_grace_period: 60s
    tmpfs: ["/tmp:mode=1777", "/var/run/postgresql:mode=1777"]
    networks: [data]
    volumes:
      - "$(db_dir "$a"):/var/lib/postgresql/data"
    environment:
      TZ: "${CFG[TIMEZONE]}"
      PGDATA: "/var/lib/postgresql/data"
      POSTGRES_USER: "$a"
      POSTGRES_DB: "$a"
      POSTGRES_PASSWORD: "\${MT_${a^^}_DB_PASSWORD:?start with $SCRIPT_NAME (it injects the secrets)}"
    healthcheck:
      test: ["CMD", "pg_isready", "-q", "-h", "127.0.0.1", "-U", "$a"]
      interval: 5s
      timeout: 5s
      retries: 60
EOT
}

smtp_env() {   # the same mail server, in each app's own variable names
    [[ -n "${CFG[SMTP_HOST]}" ]] || return 0
    local sec=${CFG[SMTP_SECURITY]}
    if [[ "$1" == mealie ]]; then
        local s=TLS; [[ $sec == ssl ]] && s=SSL; [[ $sec == none ]] && s=NONE
        printf '      SMTP_HOST: "%s"\n      SMTP_PORT: "%s"\n      SMTP_AUTH_STRATEGY: "%s"\n      SMTP_FROM_EMAIL: "%s"\n      SMTP_FROM_NAME: "Mealie"\n' \
            "${CFG[SMTP_HOST]}" "${CFG[SMTP_PORT]}" "$s" "${CFG[SMTP_FROM]}"
        [[ -n "${CFG[SMTP_USER]}" ]] && printf '      SMTP_USER: "%s"\n      SMTP_PASSWORD: "${MT_SMTP_PASSWORD:?start with %s (it injects the secrets)}"\n' "${CFG[SMTP_USER]}" "$SCRIPT_NAME"
    else
        printf '      EMAIL_HOST: "%s"\n      EMAIL_PORT: "%s"\n      EMAIL_USE_TLS: "%s"\n      EMAIL_USE_SSL: "%s"\n      DEFAULT_FROM_EMAIL: "%s"\n' \
            "${CFG[SMTP_HOST]}" "${CFG[SMTP_PORT]}" "$([[ $sec == starttls ]] && echo 1 || echo 0)" "$([[ $sec == ssl ]] && echo 1 || echo 0)" "${CFG[SMTP_FROM]}"
        [[ -n "${CFG[SMTP_USER]}" ]] && printf '      EMAIL_HOST_USER: "%s"\n      EMAIL_HOST_PASSWORD: "${MT_SMTP_PASSWORD:?start with %s (it injects the secrets)}"\n' "${CFG[SMTP_USER]}" "$SCRIPT_NAME"
    fi
    return 0
}

render_app_service() {
    local a=$1 mem d; d=$(app_data "$a")
    printf '  %s:\n    image: "%s"\n    container_name: "%s"\n' "$a" "$(image_ref "$a")" "$(app_cfg "$a" CONTAINER)"
    # Tandoor writes its web server configuration into its own program folder at every start
    if [[ "$a" == tandoor ]]; then compose_common rw; else compose_common; printf '    init: true\n'; fi
    mem=$(app_cfg "$a" MEM_LIMIT); [[ -n "$mem" ]] && printf '    mem_limit: "%s"\n' "$mem"
    printf '    stop_grace_period: 30s\n    tmpfs: ["/tmp:mode=1777"]\n    networks: [default%s]\n' "$(app_db "$a" && echo ', data')"
    app_db "$a" && printf '    depends_on:\n      %s-db:\n        condition: service_healthy\n' "$a"
    gate_on || printf '    ports:\n      - "%s"\n' "$(port_spec "$(app_cfg "$a" PORT)" "${APP_PORT[$a]}")"
    [[ -s "$(app_env_file "$a")" ]] && printf '    env_file:\n      - "%s"\n' "$(app_env_file "$a")"
    printf '    volumes:\n'
    if [[ "$a" == mealie ]]; then
        cat <<EOT
      - "$d/files:/app/data"
    environment:
      TZ: "${CFG[TIMEZONE]}"
      PUID: "$PUID"
      PGID: "$PGID"
      BASE_URL: "$(app_url mealie)"
      ALLOW_SIGNUP: "$([[ "${CFG[MEALIE_SIGNUP]}" == yes ]] && echo true || echo false)"
EOT
        [[ -n "${CFG[TRUSTED_PROXIES]}" ]] && printf '      HOST_IP: "%s%s"\n' "${CFG[TRUSTED_PROXIES]}" "$(gate_on && echo ',172.16.0.0/12,192.168.0.0/16,10.0.0.0/8')"
        if app_db mealie; then
            cat <<EOT
      DB_ENGINE: "postgres"
      POSTGRES_SERVER: "mealie-db"
      POSTGRES_PORT: "5432"
      POSTGRES_USER: "mealie"
      POSTGRES_DB: "mealie"
      POSTGRES_PASSWORD: "\${MT_MEALIE_DB_PASSWORD:?start with $SCRIPT_NAME (it injects the secrets)}"
EOT
        else printf '      DB_ENGINE: "sqlite"\n'; fi
    else
        cat <<EOT
      - "$d/media:/opt/recipes/mediafiles"
      - "$d/static:/opt/recipes/staticfiles"
$([[ -e "$IPV6_PROC" ]] || printf '      - "%s:/opt/recipes/http.d/Recipes.conf.template:ro"\n' "$(nginx_template)")
    environment:
      TZ: "${CFG[TIMEZONE]}"
      HOME: "/tmp"
      TANDOOR_PORT: "${APP_PORT[tandoor]}"
      GUNICORN_WORKERS: "${CFG[TANDOOR_WORKERS]}"
      DRF_THROTTLE_RECIPE_URL_IMPORT: "${CFG[TANDOOR_IMPORT_LIMIT]}/hour"
      SECRET_KEY: "\${MT_TANDOOR_SECRET_KEY:?start with $SCRIPT_NAME (it injects the secrets)}"
      ALLOWED_HOSTS: "$(tandoor_allowed)"
      CSRF_TRUSTED_ORIGINS: "$(tandoor_origins)"
      ENABLE_SIGNUP: "$([[ "${CFG[TANDOOR_SIGNUP]}" == yes ]] && echo 1 || echo 0)"
      DB_ENGINE: "django.db.backends.postgresql"
      POSTGRES_HOST: "tandoor-db"
      POSTGRES_PORT: "5432"
      POSTGRES_USER: "tandoor"
      POSTGRES_DB: "tandoor"
      POSTGRES_PASSWORD: "\${MT_TANDOOR_DB_PASSWORD:?start with $SCRIPT_NAME (it injects the secrets)}"
EOT
    fi
    smtp_env "$a"
}

importer_dir() { printf '%s/importer' "${CFG[INSTALL_DIR]}"; }
render_importer_service() {
    local a
    printf '  importer:\n    image: "%s"\n    container_name: "%s"\n' "${CFG[IMPORTER_IMAGE]}" "${CFG[IMPORTER_CONTAINER]}"
    compose_common
    printf '    init: true\n'
    [[ -n "${CFG[IMPORTER_MEM_LIMIT]}" ]] && printf '    mem_limit: "%s"\n' "${CFG[IMPORTER_MEM_LIMIT]}"
    printf '    tmpfs: ["/tmp:mode=1777"]\n    networks: [default]\n    command: ["python3", "-u", "/app/importer.py"]\n'
    gate_on || printf '    ports:\n      - "%s"\n' "$(port_spec "${CFG[IMPORTER_PORT]}" "${APP_PORT[importer]}")"
    printf '    volumes:\n      - "%s:/app:ro"\n    environment:\n' "$(importer_dir)"
    printf '      TZ: "%s"\n      PYTHONDONTWRITEBYTECODE: "1"\n      PYTHONIOENCODING: "utf-8"\n      MT_VERSION: "%s"\n      MT_PORT: "%s"\n      MT_TRUST_XFF: "%s"\n      MT_DELAY: "%s"\n      MT_APP_SUM: "%s"\n' \
        "${CFG[TIMEZONE]}" "$SCRIPT_VERSION" "${APP_PORT[importer]}" "$(gate_on && echo 1 || echo 0)" "${IMPORT_DELAY:-3}" "$(emit_importer | sha256sum | cut -c1-16)"
    for a in $(enabled_apps); do
        printf '      MT_%s_API: "http://%s:%s"\n      MT_%s_URL: "%s"\n' "${a^^}" "$a" "${APP_PORT[$a]}" "${a^^}" "$(app_url "$a")"
    done
}
write_importer() {
    app_on importer || return 0
    run install -d -m 0755 -o root -g root "$(importer_dir)"
    emit_importer | write_file "$(importer_dir)/importer.py" 644 root:root
}

render_compose() {
    resolve_ids
    local a
    printf '# Generated by %s v%s -- do not edit; change settings with the installer.\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf '# Secrets are injected by the installer at start time and never written here.\n'
    printf 'name: %s\n\nservices:\n' "$PROJECT_NAME"
    for a in $(enabled_services); do
        if [[ "$a" == importer ]]; then render_importer_service; printf '\n'; continue; fi
        render_app_service "$a" | sed '/^$/d'; printf '\n'
        if app_db "$a"; then render_db_service "$a"; printf '\n'; fi
    done
    if gate_on; then
        printf '  proxy:\n    image: "%s"\n    container_name: "%s"\n' "${CFG[PROXY_IMAGE]}" "${CFG[PROXY_CONTAINER]}"
        compose_common
        # The Caddy binary carries this file capability and will not start if it is dropped
        printf '    init: true\n    tmpfs: ["/tmp:mode=1777"]\n    cap_add: ["NET_BIND_SERVICE"]\n    mem_limit: "128m"\n    depends_on:\n'
        for a in $(enabled_services); do printf '      - %s\n' "$a"; done
        printf '    ports:\n'
        for a in $(enabled_services); do printf '      - "%s"\n' "$(port_spec "$(app_cfg "$a" PORT)" "${GATE_PORT[$a]}")"; done
        printf '    volumes:\n      - "%s:/etc/caddy/Caddyfile:ro"\n' "$(caddy_file)"
        printf '      - "%s/proxy/data:/data"\n      - "%s/proxy/config:/config"\n' "${CFG[DATA_DIR]}" "${CFG[DATA_DIR]}"
        [[ "${CFG[TLS_MODE]}" == files ]] && printf '      - "%s:/tls:ro"\n' "$(tls_dir)"
        printf '    environment:\n      TZ: "%s"\n      MT_CONFIG_SUM: "%s"\n\n' "${CFG[TIMEZONE]}" "$(render_caddyfile | sha256sum | cut -c1-16)"
    fi
    printf 'networks:\n  default: {}\n'
    any_db && printf '  data:\n    internal: true          # the databases reach nothing but their own app\n'
    return 0
}

write_compose() {
    log_step "Configuration files"
    resolve_ids
    write_nginx_template
    write_importer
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
    local mail=${SECRETS[SMTP_PASSWORD]:-}
    _log_file RUN "docker compose -f $f -p $PROJECT_NAME $*"
    MT_TANDOOR_SECRET_KEY="${SECRETS[TANDOOR_SECRET_KEY]:-}" MT_TANDOOR_DB_PASSWORD="${SECRETS[TANDOOR_DB_PASSWORD]:-}" \
    MT_MEALIE_DB_PASSWORD="${SECRETS[MEALIE_DB_PASSWORD]:-}" MT_SMTP_PASSWORD="$mail" \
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

app_curl() {   # app_curl APP PATH [CURL ARGS]  -- ask the app for a page the way a browser on this host would
    local a=$1 path=$2 b=${CFG[BIND_ADDRESS]} h p scheme=http; shift 2
    p=$(app_cfg "$a" PORT)
    [[ "$b" == 0.0.0.0 ]] && b=127.0.0.1
    [[ "$b" == "::" ]] && b="::1"
    [[ "$b" == *:* ]] && b="[$b]"
    tls_on && scheme=https
    h=$(url_host "$(app_url "$a")"); [[ "$h" == *:* ]] && h="[$h]"
    # --insecure: this checks that our own proxy answers on this host, not whether the certificate is trusted
    curl -fsS -m 10 --noproxy '*' --insecure --connect-to "::$b:$p" "$@" "$scheme://$h:$p$path"
}

# app_answers APP  -- the real test: a page through the published port (and proxy, HTTPS, when used)
app_answers() { app_curl "$1" "${APP_HEALTH[$1]}" -o /dev/null 2>/dev/null; }

wait_ready() {   # wait_ready APP...
    (( DRY_RUN )) && return 0
    local a c i bad=0
    for a in "$@"; do
        c=$(app_cfg "$a" CONTAINER)
        for (( i = 0; i < ${READY_TRIES:-240}; i++ )); do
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
# IMAGES, and removal of the ones they replace
# -----------------------------------------------------------------------------
# get_image APP [force]  -- have the wanted image on this host
get_image() {
    local a=$1 mode=${2:-} ref; ref=$(image_ref "$a")
    if [[ -z "$mode" ]] && docker image inspect "$ref" >/dev/null 2>&1; then log_ok "${APP_TITLE[$a]} image present: $ref"; return 0; fi
    (( DRY_RUN )) || disk_guard
    log_step "Pull ${APP_TITLE[$a]} ($ref)"
    run_logged docker pull "$ref" || die "Could not pull $ref. Does that version exist, and does this host reach the internet?"
}

get_images() {   # get_images [force]
    local a r
    for a in $(enabled_apps); do get_image "$a" "${1:-}"; done
    for r in $(app_on importer && printf '%s\n' "${CFG[IMPORTER_IMAGE]}") $(any_db && printf '%s\n' "${CFG[POSTGRES_IMAGE]}") $(gate_on && printf '%s\n' "${CFG[PROXY_IMAGE]}"); do
        [[ -z "${1:-}" ]] && docker image inspect "$r" >/dev/null 2>&1 && continue
        log_step "Pull $r"
        run_logged docker pull "$r" || die "Could not pull $r."
    done
    return 0
}

current_refs() {
    local a; for a in $(enabled_apps); do image_ref "$a"; printf '\n'; done
    app_on importer && printf '%s\n' "${CFG[IMPORTER_IMAGE]}"
    any_db && printf '%s\n' "${CFG[POSTGRES_IMAGE]}"
    gate_on && printf '%s\n' "${CFG[PROXY_IMAGE]}"
    return 0
}
images_file()  { printf '%s/images' "$MT_STATE_DIR"; }

# record_images  -- remember which images this installer brought in: "<ref> <id>" per line
record_images() {
    (( DRY_RUN )) && return 0
    local r id f; f=$(images_file); mkdir -p "$MT_STATE_DIR"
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
        if awk '{print $2}' <<<"$cur" | has -xF "$id"; then                    # same image under an old tag
            docker image rm "$r" >/dev/null 2>&1 || true; continue
        fi
        # by tag when the tag still points at the old image, else by ID (a moved tag such as edge leaves it untagged)
        [[ "$(image_id "$r")" == "$id" ]] && { docker image rm "$r" >/dev/null 2>&1 || true; }
        # Removing by ID can take every tag with it, so an image that carries a tag of yours is left alone
        if [[ -n "$(docker image inspect -f '{{range .RepoTags}}{{println .}}{{end}}' "$id" 2>/dev/null | awk 'NF')" ]]; then
            if [[ "$(image_id "$r")" == "$id" ]]; then kept=$((kept + 1)); keep_lines+="$r $id"$'\n'; fi
        elif docker image inspect "$id" >/dev/null 2>&1 && ! docker image rm "$id" >/dev/null 2>&1; then kept=$((kept + 1)); keep_lines+="$r $id"$'\n'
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

# disk_notice  -- the same warning inside Tandoor, as its space message (a bar at the top for every signed-in user).
# A message you wrote yourself is never replaced. The importer page shows it too; Mealie has no place for one.
readonly NOTICE_MARK="Low disk space on the server"
readonly NOTICE_PY='
import os
from django_scopes import scopes_disabled
from cookbook.models import Space
mark, text = os.environ["MT_MARK"], os.environ["MT_TEXT"]
with scopes_disabled():
    for s in Space.objects.all():
        if s.message == "" or s.message.startswith(mark):
            Space.objects.filter(pk=s.pk).update(message=text[:512])
print("MT:ok")
'
disk_notice() {
    ensure_config
    (( DRY_RUN )) && return 0
    local low mounts text=""; low=$(disk_low_list) || true
    mounts=$(awk '{print $1}' <<<"$low" | paste -sd' ' -)
    [[ -n "$low" ]] && text="$NOTICE_MARK: $(awk '{printf "%s%s has %s free of %s (%s%%)", (NR>1 ? ", " : ""), $1, $2, $3, $4}' <<<"$low"). Ask the administrator to run mealie-tandoor --cleanup."
    if app_on importer && [[ -d "$(importer_dir)" && "$(cat "$(importer_dir)/notice.txt" 2>/dev/null)" != "$text" ]]; then
        printf '%s\n' "$text" | write_file "$(importer_dir)/notice.txt" 644 root:root
    fi
    app_on tandoor && docker_up && [[ "$(container_state "${CFG[TANDOOR_CONTAINER]}")" == running ]] || return 0
    [[ "$mounts" == "$(state_get disk_notice)" ]] && return 0          # only when something changed: this starts a Python process
    if docker exec -e MT_MARK="$NOTICE_MARK" -e MT_TEXT="$text" "${CFG[TANDOOR_CONTAINER]}" \
        /opt/recipes/venv/bin/python manage.py shell -c "$NOTICE_PY" 2>/dev/null | has '^MT:ok'; then
        state_set disk_notice "$mounts"
        if [[ -n "$text" ]]; then log_warn "Low disk space: the warning is now shown in Tandoor"; else log_ok "Disk space is fine again: warning removed from Tandoor"; fi
    fi
    return 0
}

leftovers() {   # copies kept by restores, updates and database upgrades, which nothing deletes on its own
    find "$(dirname "${CFG[DATA_DIR]}")" -maxdepth 1 -type d -name "$(basename "${CFG[DATA_DIR]}").pre-restore-*" 2>/dev/null
    find "${CFG[DATA_DIR]}" -mindepth 2 -maxdepth 2 -type d -name 'db.pre-upgrade-*' 2>/dev/null
    [[ -d "${CFG[BACKUP_DIR]}" ]] && find "${CFG[BACKUP_DIR]}" -maxdepth 1 -type f -name 'pre-update-*.tar.gz' 2>/dev/null
    return 0
}

disk_report() {
    log_step "Disk use"
    printf '\n  %sFree space%s\n' "$B" "$NC"
    df -h "$(existing_dir "${CFG[DATA_DIR]}")" "$(existing_dir "${CFG[BACKUP_DIR]}")" "$(existing_dir "$(docker_root)")" 2>/dev/null \
        | awk 'NR==1 || !seen[$NF]++' | sed 's/^/    /'
    printf '\n  %sData and backups%s\n' "$B" "$NC"
    { du -sh "${CFG[DATA_DIR]}"/*/*/ "${CFG[BACKUP_DIR]}" 2>/dev/null || true; } | sort -rh | sed 's/^/    /'
    local l; l=$(leftovers)
    [[ -n "$l" ]] && { printf '\n  %sSafety copies from restores and updates%s\n' "$B" "$NC"; while read -r p; do du -sh "$p" 2>/dev/null; done <<<"$l" | sed 's/^/    /'; }
    if docker_up; then
        printf '\n  %sDocker totals (all projects)%s\n' "$B" "$NC"; docker system df 2>/dev/null | sed 's/^/    /'
    fi
    printf '\n'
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
    printf '   1) Superseded images                            (only ones this installer brought in)\n'
    printf '   2) Safety copies from restores and updates\n'
    printf '   3) Docker build cache older than 7 days         (all projects)\n'
    printf '   4) Docker images no container uses              (all projects; re-pulled when needed)\n'
    printf '   0) Back\n'
    if ! is_tty; then log_info "Run this in a terminal to choose a cleanup."; return 0; fi
    ask c "Choice" "0"
    case "$c" in
        1) if confirm "Remove superseded images?" y; then prune_old_images; fi ;;
        2) clear_leftovers ;;
        3) if confirm "Remove Docker build cache older than 7 days (all projects)?" n; then run_logged docker builder prune -f --filter until=168h; fi ;;
        4) if confirm "Remove every Docker image no container uses (all projects)?" n; then run_logged docker image prune -a -f; fi ;;
    esac
    disk_notice
    return 0
}

# -----------------------------------------------------------------------------
# DATABASES (PostgreSQL): dump, load, and moving to a new major version
# Copies are always made as dumps, so they load on another architecture and in a newer PostgreSQL.
# -----------------------------------------------------------------------------
db_version_on_disk() { cat "$(db_dir "$1")/PG_VERSION" 2>/dev/null || true; }

db_wait() {   # db_wait APP  -- over TCP: during first-time setup the server only answers on its socket
    local i c; c=$(db_container "$1")
    for (( i = 0; i < 90; i++ )); do
        docker exec "$c" pg_isready -q -h 127.0.0.1 -U "$1" >/dev/null 2>&1 && return 0
        [[ "$(container_state "$c")" =~ ^(exited|dead|absent)$ ]] && break
        sleep 2
    done
    log_error "The database of ${APP_TITLE[$1]} is not ready. Last log lines:"
    docker logs --tail 15 "$c" 2>&1 | sed 's/^/    /' >&2 || true
    return 1
}

db_dump() {   # db_dump APP OUT
    local c; c=$(db_container "$1")
    [[ "$(container_state "$c")" == running ]] || docker start "$c" >/dev/null 2>&1 || { log_error "The database container '$c' does not exist; start the apps first."; return 1; }
    db_wait "$1" || return 1
    ( umask 077; docker exec "$c" pg_dump -h /var/run/postgresql -U "$1" -Fc "$1" >"$2" ) && [[ "$(head -c 5 "$2")" == PGDMP ]] \
        || { log_error "Dumping the database of ${APP_TITLE[$1]} failed."; return 1; }
}

# db_load_pending  -- a dump waiting as <data>/<app>/db.dump replaces that app's database. Restores, roll backs and
# upgrades put it there; it is only removed once it is loaded, so an interrupted run simply continues.
db_load_pending() {
    local a d dump
    for a in $(enabled_apps); do
        app_db "$a" || continue
        d=$(db_dir "$a"); dump="$(app_data "$a")/db.dump"
        [[ -f "$dump" ]] || continue
        log_step "Load the ${APP_TITLE[$a]} database"
        safe_path "$d" || die "Unsafe path $d"
        compose_run rm -sfv "$a" "$a-db" >/dev/null 2>&1 || true
        rm -rf -- "$d"; install -d -m 0700 -o "$PUID" -g "$PGID" "$d"
        compose_run up -d --no-deps "$a-db" >/dev/null 2>&1 || die "Could not start the database of ${APP_TITLE[$a]}."
        db_wait "$a" || die "The database was not loaded; the dump is still in $dump."
        docker exec -i "$(db_container "$a")" pg_restore -h /var/run/postgresql -U "$a" -d "$a" --no-owner --exit-on-error --single-transaction <"$dump" \
            || die "Loading the database failed; the dump is still in $dump."
        rm -f -- "$dump"
        log_ok "${APP_TITLE[$a]} database loaded"
    done
    return 0
}

# db_check  -- things about the databases that need your decision before anything starts
db_check() {
    local a v want last; want=$(pg_major "${CFG[POSTGRES_IMAGE]}")
    for a in $(enabled_apps); do
        app_db "$a" && [[ ! -f "$(app_data "$a")/db.dump" ]] || continue
        v=$(db_version_on_disk "$a")
        [[ -z "$v" || "$v" == "$want" ]] || die "The ${APP_TITLE[$a]} database was made by PostgreSQL $v and ${CFG[POSTGRES_IMAGE]} cannot open it. Convert it with --db-upgrade ${CFG[POSTGRES_IMAGE]}, or go back with --set POSTGRES_IMAGE postgres:$v"
    done
    last=$(state_get mealie_db)
    if app_on mealie && [[ -n "$last" && "$last" != "${CFG[MEALIE_DB]}" && -d "$(app_data mealie)/files" ]]; then
        log_warn "Mealie changes from $last to ${CFG[MEALIE_DB]} and starts there with an EMPTY database. To take your recipes along:"
        log_info "  1. in Mealie, before this change: Settings > Admin Settings > Backups > Create"
        log_info "  2. after it: the same page, and restore that backup (it stays in the list)"
        confirm "Is the backup made, and shall Mealie switch now?" n || die "Nothing changed. Go back with: --set MEALIE_DB $last"
    fi
    return 0
}

# db_upgrade IMAGE  -- convert the databases to another PostgreSQL version; the old files stay until you clean up
db_upgrade() {
    local img=$1 old a ts c; local -a list=()
    require_installed
    docker_up || die "Docker is not running."
    validate_key POSTGRES_IMAGE "$img" || die "Invalid image '$img' (${CONF_HELP[POSTGRES_IMAGE]})"
    old=${CFG[POSTGRES_IMAGE]}
    for a in $(enabled_apps); do app_db "$a" && list+=("$a"); done
    (( ${#list[@]} )) || die "No PostgreSQL database is in use."
    a=$(db_version_on_disk "${list[0]}")          # the setting may already name the new version
    if [[ -n "$a" && "$a" != "$(pg_major "$old")" ]]; then old="postgres:$a"; CFG[POSTGRES_IMAGE]=$old; fi
    (( $(pg_major "$img") >= $(pg_major "$old") )) || die "$img is older than $old; a dump does not load into an older version."
    if [[ "$(pg_major "$img")" == "$(pg_major "$old")" ]]; then
        log_info "Same major version: nothing to convert, only the image changes."
        CFG[POSTGRES_IMAGE]=$img; save_config; stack_apply; return 0
    fi
    log_step "Database upgrade: $old -> $img"
    log_info "The apps are offline until it is done, usually a minute or two."
    confirm "Continue?" y || return 0
    (( DRY_RUN )) && { log_info "[dry-run] would dump, convert and restart"; return 0; }
    disk_guard; run_logged docker pull "$img" || die "Could not pull $img. Nothing was changed."
    record_images
    trap cleanup_tmp EXIT
    WORK_TMP=$(mktemp -d "${CFG[DATA_DIR]}/.mt-dump.XXXXXX")
    stop_for_backup
    if ! ( docker image inspect "$old" >/dev/null 2>&1 || run_logged docker pull "$old"; write_compose >/dev/null
           for a in "${list[@]}"; do compose_run up -d --no-deps "$a-db" >/dev/null 2>&1; done ); then die "Could not start the databases with $old. Nothing was changed."; fi
    for a in "${list[@]}"; do db_dump "$a" "$WORK_TMP/$a.dump" || die "Nothing was changed."; done
    STOPPED_FOR_BACKUP=""
    compose_run down -v >/dev/null 2>&1
    ts=$(date +%Y%m%d-%H%M%S)
    for a in "${list[@]}"; do mv "$(db_dir "$a")" "$(app_data "$a")/db.pre-upgrade-$ts"; mv "$WORK_TMP/$a.dump" "$(app_data "$a")/db.dump"; done
    CFG[POSTGRES_IMAGE]=$img
    # shellcheck disable=SC2046
    if ( ensure_dirs; write_compose; db_load_pending; run_compose_logged up -d --remove-orphans; wait_ready $(enabled_apps) ); then
        save_config; record_images; prune_old_images
        log_ok "Databases now run on $img. The old files are kept as db.pre-upgrade-$ts; menu K removes them."
        return 0
    fi
    log_error "The upgrade did not work. Going back to $old."
    record_images
    CFG[POSTGRES_IMAGE]=$old
    compose_run down -v >/dev/null 2>&1 || true
    for a in "${list[@]}"; do
        c=$(db_dir "$a"); safe_path "$c" || die "Unsafe path $c"
        rm -rf -- "$c"; rm -f -- "$(app_data "$a")/db.dump"; mv "$(app_data "$a")/db.pre-upgrade-$ts" "$c"
    done
    write_compose; run_compose_logged up -d --remove-orphans
    # shellcheck disable=SC2046
    wait_ready $(enabled_apps) || die "The old databases are back in place, but not every app answers; see above."
    prune_old_images
    die "Everything runs on $old again, with the same data as before."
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
    for a in $(app_on mealie && echo mealie mealie/files) $(app_on tandoor && echo tandoor tandoor/media tandoor/static) $(gate_on && echo proxy proxy/data proxy/config); do
        run install -d -m 0700 -o "$PUID" -g "$PGID" "${CFG[DATA_DIR]}/$a"
    done
    for a in $(enabled_apps); do app_db "$a" && run install -d -m 0700 -o "$PUID" -g "$PGID" "$(db_dir "$a")"; done
    # After a restore or a UID change the content must belong to the service account
    for a in $ALL_APPS proxy; do
        d="${CFG[DATA_DIR]}/$a"
        if [[ -d "$d" ]] && [[ -n "$(find "$d" ! -uid "$PUID" -print -quit 2>/dev/null)" ]]; then
            run chown -R "$PUID:$PGID" "$d"; log_info "Re-owned $d to $PUID:$PGID"
        fi
    done
    run install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    (( DRY_RUN )) || log_ok "Data ${CFG[DATA_DIR]} (account ${CFG[SERVICE_USER]})  backups ${CFG[BACKUP_DIR]}"
}

install_self() {
    [[ "$SCRIPT_PATH" == "$MT_INSTALL_BIN" ]] && return 0
    run install -m 0755 "$SCRIPT_PATH" "$MT_INSTALL_BIN"
    (( DRY_RUN )) || log_ok "Manage it later with: sudo $(basename "$MT_INSTALL_BIN")"
}

stack_up() {
    log_step "Start"
    check_ports
    (( DRY_RUN )) || db_load_pending
    log_info "The first start prepares the databases and can take a few minutes."
    run_compose_logged up -d --remove-orphans
    # shellcheck disable=SC2046
    wait_ready $(enabled_services) || return 1
    admin_setup
    show_urls
}

stack_apply() {   # stack_apply [force]   (force: pull the images again)
    preflight
    install_docker
    check_ports
    db_check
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
    app_on mealie && state_set mealie_db "${CFG[MEALIE_DB]}"
    state_set last_apply "$(date '+%F %T')"
    disk_notice
}

stack_stop() {
    log_step "Stop"
    ensure_config
    [[ -f "$(compose_file)" ]] || { log_info "Not installed."; return 0; }
    run_compose_logged down -v          # -v: only the empty volumes the images declare; your data is in folders
    (( DRY_RUN )) || docker network rm "${PROJECT_NAME}_data" >/dev/null 2>&1 || true       # left over when the last database app was turned off
    log_ok "Stopped (data kept in ${CFG[DATA_DIR]})"
}

# Through compose, so changed settings and secrets are picked up (docker restart would keep the old ones)
stack_restart() {
    log_step "Restart"
    ensure_config
    write_compose
    run_compose_logged up -d --force-recreate --remove-orphans
    # shellcheck disable=SC2046
    wait_ready $(enabled_services)
    admin_setup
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
    local a u r
    for a in $(enabled_services); do
        u=$(app_url "$a")
        log_info "$(printf '%-9s' "${APP_TITLE[$a]}") ${B}$u${NC}"
        [[ "$u" == "$(lan_url "$a")" ]] || log_info "$(printf '%-9s' '') $(lan_url "$a")"
        address_hint "$a"
    done
    if [[ "${CFG[TLS_MODE]}" == internal ]]; then
        log_info "Browsers warn until you trust this certificate authority: ${CFG[DATA_DIR]}/proxy/data/caddy/pki/authorities/local/root.crt"
    fi
    if app_on tandoor && docker_up; then
        while read -r r; do
            [[ -n "$r" ]] && log_warn "Tandoor refused to open at the name '$r' (the page only says Bad Request). Is it yours? Menu A > 6."
        done < <(tandoor_rejected)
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
    row "Mail" "${CFG[SMTP_HOST]:-off}"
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
            if app_db "$a"; then row "Database" "$(db_container "$a"): $(container_state "$(db_container "$a")"), PostgreSQL $(db_version_on_disk "$a" | grep . || echo '?')"
            else row "Database" "SQLite"; fi
            app_answers "$a" && app_unclaimed "$a" && log_warn "${APP_TITLE[$a]} has no admin account of yours yet: run --apply, or claim it in the browser."
        else row "Container" "docker not running"; fi
        [[ -s "$(app_env_file "$a")" ]] && row "Extra options" "$(app_env_file "$a")"
    done
    printf '\n    %sImporter%s\n' "$B" "$NC"
    if app_on importer; then
        docker_up && row "Container" "${CFG[IMPORTER_CONTAINER]}: $(container_state "${CFG[IMPORTER_CONTAINER]}")$(app_answers importer && echo ', answering' || echo ', not answering')"
    else row "State" "turned off"; fi
    printf '\n    %sAddresses%s\n' "$B" "$NC"
    show_urls
    printf '\n'
}

show_logs() {   # show_logs WHAT [N] [follow]
    ensure_config
    local w=$1 n=${2:-100} c
    case "$w" in mealie|tandoor) c=$(app_cfg "$w" CONTAINER) ;; importer) c=${CFG[IMPORTER_CONTAINER]} ;; mealie-db|tandoor-db) c=$(db_container "${w%-db}") ;; proxy) c=${CFG[PROXY_CONTAINER]} ;;
        *) die "Logs of what? mealie, tandoor, importer, mealie-db, tandoor-db or proxy." ;; esac
    if [[ "${3:-}" == follow ]]; then docker logs -f --tail "$n" "$c"; else docker logs --tail "$n" "$c" 2>&1; fi
}

# -----------------------------------------------------------------------------
# UPDATES  (safety copy first, automatic roll back when the new version does not come up)
# -----------------------------------------------------------------------------
latest_release() {   # newest release version of APP, from the redirect of /releases/latest
    local u; u=$(curl -fsSL -m 20 -o /dev/null -w '%{url_effective}' "$GITHUB_BASE/$(app_repo "$1")/releases/latest" 2>/dev/null) || return 1
    u=${u##*/tag/}; u=${u#v}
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

app_snapshot() {   # app_snapshot APP OUT  -- the app must be stopped, its database may run
    local t rc=0; t=$(mktemp -d "${CFG[BACKUP_DIR]}/.snap.XXXXXX")
    mkdir "$t/$1"
    if app_db "$1"; then db_dump "$1" "$t/$1/db.dump" || rc=1; fi
    (( rc )) || ( umask 077; tar -czf "$2" -C "${CFG[DATA_DIR]}" "$1/$(app_files "$1")" -C "$t" "$1" ) || rc=1
    rm -rf -- "$t"
    return "$rc"
}
app_rollback_data() {   # put a snapshot back; the database dump is loaded by db_load_pending
    local d; d="$(app_data "$1")/$(app_files "$1")"
    safe_path "$d" || die "Unsafe path $d"
    find "$d" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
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
    if [[ -n "$oldid" ]] && ! docker tag "$oldid" "mealie-tandoor/rollback-$a:previous" 2>/dev/null; then
        log_warn "The image the container runs is no longer stored on this host, so only its data can be rolled back."
        confirm "Update anyway?" y || return 0
        oldimg=""
    fi
    CFG[$(app_key "$a" VERSION)]=$want
    ( get_image "$a" force ) || { docker image rm "mealie-tandoor/rollback-$a:previous" >/dev/null 2>&1 || true; die "Nothing was changed: ${APP_TITLE[$a]} $cur keeps running."; }
    newid=$(image_id "$(image_ref "$a")")
    if [[ "$cur" == "$want" && "$newid" == "$oldid" ]]; then
        docker image rm "mealie-tandoor/rollback-$a:previous" >/dev/null 2>&1 || true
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
        admin_setup
        save_config
        docker image rm "mealie-tandoor/rollback-$a:previous" >/dev/null 2>&1 || true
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
    db_load_pending
    run_compose_logged up -d --remove-orphans
    docker image rm "mealie-tandoor/rollback-$a:previous" >/dev/null 2>&1 || true
    if wait_ready "$a"; then prune_old_images; die "Rolled back: ${APP_TITLE[$a]} runs its previous version with its previous data."; fi
    die "The roll back did not come up either. Your data is in $snap."
}

update_all() { local a rc=0; for a in $(enabled_apps); do ( update_app "$a" ) || rc=1; load_config; done; return "$rc"; }

# -----------------------------------------------------------------------------
# DOCKER-DASHBOARD (optional): custom-app entries, so each app gets a name, a card and the certificate
# -----------------------------------------------------------------------------
dd_conf_value() { [[ -f "$DD_CONF_FILE" ]] && sed -n "s/^$1=//p" "$DD_CONF_FILE" | head -n1 | tr -d "'\""; return 0; }
dd_stacks_dir() { local d; d=$(dd_conf_value STACKS_DIR); printf '%s' "${d:-/opt/stacks}"; }
dd_app_conf()   { printf '%s/custom/%s/app.conf' "$(dd_stacks_dir)" "${1/#importer/recipe-importer}"; }
dd_present()    { command -v docker-dashboard >/dev/null 2>&1 || [[ -f "$DD_CONF_FILE" ]]; }

dashboard_state() {
    local a n=""
    for a in $ALL_SERVICES; do [[ -f "$(dd_app_conf "$a")" ]] && n+="${n:+, }$a"; done
    if [[ -n "$n" ]]; then printf 'registered: %s' "$n"
    elif dd_present; then printf 'docker-dashboard found, not registered (DASHBOARD_LINK=%s)' "${CFG[DASHBOARD_LINK]}"
    else printf 'docker-dashboard not on this host'; fi
}

render_dd_conf() {
    # docker-dashboard brings its own HTTPS, so it talks to the app directly
    local a=$1 desc
    if [[ "$a" == mealie ]]; then desc="Recipes, meal plans and shopping lists"; else desc="Recipes, meal plans and shopping lists (Tandoor)"; fi
    [[ "$a" == importer ]] && desc="Import recipes from Instagram into Mealie and Tandoor"
    cat <<EOT
# Written by $SCRIPT_NAME v$SCRIPT_VERSION, which starts and updates the app itself (MANAGED='no').
# Remove the next line to keep your own edits: the installer then leaves this file alone.
# mealie-tandoor-managed
TITLE='$([[ "$a" == importer ]] && printf 'Recipe importer' || printf '%s' "${APP_TITLE[$a]}")'
ENABLED='yes'
KIND='app'
MANAGED='no'
PROJECT='$PROJECT_NAME'
CONTAINER=''
SUBDOMAIN='$(app_cfg "$a" SUBDOMAIN)'
SERVICE='$a'
PORT='${APP_PORT[$a]}'
TLS='no'
FLAGS='ws'
UPSTREAM_URL=''
HOST_HEADER='proxy'
FALLBACK_URL='$(own_scheme)://$(host_addr):$(app_cfg "$a" PORT)/'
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
    for a in $ALL_SERVICES; do
        f=$(dd_app_conf "$a")
        if [[ -f "$f" ]] && ! grep -qx '# mealie-tandoor-managed' "$f"; then log_ok "$f was edited by hand; left alone"; continue; fi
        if ! app_on "$a"; then [[ -f "$f" ]] && { run rm -f -- "$f"; run rmdir --ignore-fail-on-non-empty "$(dirname "$f")"; changed=1; }; continue; fi
        if [[ -f "$f" ]] && diff -q <(render_dd_conf "$a") "$f" >/dev/null 2>&1; then continue; fi
        render_dd_conf "$a" | write_file "$f" 644 root:root; changed=1
    done
    if (( changed )); then log_ok "Entries written. Activate them with: ${B}sudo docker-dashboard --apply${NC}"; else log_ok "Entries up to date"; fi
}

# -----------------------------------------------------------------------------
# SCHEDULE (cron): daily backup, nightly certificate pickup, hourly disk check for the warning in Tandoor and the importer
# -----------------------------------------------------------------------------
cron_apply() {
    local t=${CFG[BACKUP_SCHEDULE]} body=""
    if [[ "$t" != off ]]; then
        [[ "${CFG[BACKUP_FORMAT]}" == portable && -z "${CFG[BACKUP_PASSPHRASE_FILE]}" ]] \
            && log_warn "Daily portable backups need BACKUP_PASSPHRASE_FILE; without it they will fail."
        body+="$((10#${t##*:})) $((10#${t%%:*})) * * * root $MT_INSTALL_BIN --backup >/dev/null 2>&1"$'\n'
    fi
    [[ "${CFG[TLS_MODE]}" == files ]] && body+="41 4 * * * root $MT_INSTALL_BIN --cert-refresh >/dev/null 2>&1"$'\n'
    { app_on tandoor || app_on importer; } && body+="23 * * * * root $MT_INSTALL_BIN --disk-notice >/dev/null 2>&1"$'\n'
    if [[ -z "$body" ]]; then
        if [[ -f "$CRON_FILE" ]]; then run rm -f -- "$CRON_FILE"; log_ok "Scheduled jobs removed"; fi
        return 0
    fi
    printf '# Written by %s; results are in %s\nSHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n%s' \
        "$SCRIPT_NAME" "$MT_LOG_DIR" "$body" | write_file "$CRON_FILE" 644 root:root
    command -v cron >/dev/null 2>&1 || command -v crond >/dev/null 2>&1 || log_warn "No cron daemon found (apt install cron): scheduled jobs will not run."
    (( DRY_RUN )) || log_ok "Schedule: $CRON_FILE (backup: $t$([[ "${CFG[TLS_MODE]}" == files ]] && echo ', certificate pickup: 04:41'))"
}

# -----------------------------------------------------------------------------
# BACKUP / RESTORE
# -----------------------------------------------------------------------------
readonly PORTABLE_MAGIC="MT-BACKUP v1 portable"
readonly PORTABLE_ITER=600000
readonly PASSPHRASE_MIN=12

get_passphrase() {
    local __var=$1 mode=$2 __p="" __src="" __b=""
    if [[ -n "$PASSPHRASE_FILE_OPT" ]]; then __src=$PASSPHRASE_FILE_OPT
    elif [[ -n "${MT_BACKUP_PASSPHRASE:-}" ]]; then __p=$MT_BACKUP_PASSPHRASE
    elif [[ -n "${CFG[BACKUP_PASSPHRASE_FILE]:-}" && -f "${CFG[BACKUP_PASSPHRASE_FILE]}" ]]; then __src=${CFG[BACKUP_PASSPHRASE_FILE]}
    fi
    if [[ -n "$__src" ]]; then
        [[ -r "$__src" ]] || die "Cannot read passphrase file $__src"
        [[ "$(stat -c %a "$__src")" =~ ^[4-7]00$ ]] || log_warn "$__src is readable by others; chmod 600 it."
        IFS= read -r __p <"$__src" || true
    elif [[ -z "$__p" ]]; then
        is_tty || die "A portable backup needs a passphrase: --passphrase-file FILE, MT_BACKUP_PASSPHRASE, or BACKUP_PASSPHRASE_FILE."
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
    find "${CFG[BACKUP_DIR]}" -maxdepth 1 -type f \( -name 'mealie-tandoor-*.tar.gz' -o -name 'mealie-tandoor-*.mtbak' \) \
        -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2-
}
prune_backups() {
    local old
    while IFS= read -r old; do rm -f -- "$old"; log_info "Pruned $old"; done < <(list_backups | tail -n +$(( CFG[BACKUP_KEEP] + 1 )))
}

# need_space DEST SRC  -- room for an uncompressed copy of SRC?
need_space() {
    local need have
    need=$(du -sk --exclude='static' --exclude='db.pre-upgrade-*' "$2" 2>/dev/null | cut -f1)
    have=$(df -P -k "$(existing_dir "$1")" | awk 'NR==2{print $4}')
    (( have > ${need:-0} + 51200 )) && return 0
    log_error "Not enough free space in $1: needs about $(( ${need:-0} / 1024 + 50 )) MB, has $(( have / 1024 )) MB."
    return 1
}

# The apps pause while their files and databases are copied, so both belong to the same moment. PostgreSQL keeps running.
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
    out="${CFG[BACKUP_DIR]}/mealie-tandoor-$(date +%Y%m%d-%H%M%S)"
    if (( DRY_RUN )); then log_info "[dry-run] would pause the apps, write $out.*, and start them again"; return 0; fi
    load_secrets
    [[ "$fmt" == portable ]] && get_passphrase pp new          # ask before anything stops
    install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    need_space "${CFG[BACKUP_DIR]}" "${CFG[DATA_DIR]}" || die "No backup made."

    for x in $ALL_APPS; do
        if ! app_on "$x" && [[ -d "$(app_data "$x")" ]]; then log_warn "${APP_TITLE[$x]} is turned off, so its data is NOT in this backup. It stays in $(app_data "$x")."; fi
    done
    trap cleanup_tmp EXIT
    WORK_TMP=$(mktemp -d "${CFG[BACKUP_DIR]}/.stage.XXXXXX")
    mkdir -p "$WORK_TMP/b/data"
    stop_for_backup
    # the certificate copy is not needed: it is taken again from TLS_CERT_FILE
    ( cd "${CFG[DATA_DIR]}" && for x in $(app_on mealie && echo mealie/files) $(app_on tandoor && echo tandoor/media) proxy; do if [[ -d "$x" ]]; then printf '%s\n' "$x"; fi; done ) \
        | tar -C "${CFG[DATA_DIR]}" --exclude='proxy/tls' -cf - -T - | tar -C "$WORK_TMP/b/data" -xf -
    for x in $(enabled_apps); do
        if app_db "$x"; then mkdir -p "$WORK_TMP/b/data/$x"; db_dump "$x" "$WORK_TMP/b/data/$x/db.dump" || die "No backup made."; fi
    done
    resume_after_backup
    mkdir "$WORK_TMP/b/env"
    for x in $ALL_APPS; do if [[ -s "$(app_env_file "$x")" ]]; then cp "$(app_env_file "$x")" "$WORK_TMP/b/env/$x.env"; fi; done
    cp "$CONF_FILE" "$WORK_TMP/b/host.conf"
    if [[ "$fmt" == portable ]]; then
        ( umask 077; for x in "${!SECRETS[@]}"; do printf '%s=%s\n' "$x" "$(printf '%s' "${SECRETS[$x]}" | base64 -w0)"; done >"$WORK_TMP/b/secrets.env" )
    else
        if [[ -f "$SECRETS_FILE" ]]; then cp -p "$SECRETS_FILE" "$WORK_TMP/b/secrets.enc"; fi
        if [[ -f "$KEY_FILE" ]]; then cp -p "$KEY_FILE" "$WORK_TMP/b/secrets.key"; fi
    fi
    printf 'format=1\nkind=%s\ncreated=%s\nhost=%s\ninstaller=%s\nmealie=%s\ntandoor=%s\n' "$fmt" "$(date '+%F %T %z')" \
        "$(hostname -s)" "$SCRIPT_VERSION" "${CFG[MEALIE_VERSION]}" "${CFG[TANDOOR_VERSION]}" >"$WORK_TMP/b/manifest"
    ( cd "$WORK_TMP/b" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum >SHA256SUMS )
    if [[ "$fmt" == portable ]]; then
        out+=.mtbak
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
    # the importer's Clean up page changes nothing without a recent backup
    if app_on importer && [[ -d "$(importer_dir)" ]]; then date +%s | write_file "$(importer_dir)/backup.txt" 644 root:root; fi
}

do_restore() {
    local file=$1 pp kind line k keep fresh=0 st saved
    [[ -f "$file" ]] || die "No such file: $file"
    log_step "Restore from $file"
    ensure_config
    command -v openssl >/dev/null 2>&1 || die "openssl is needed (apt-get install openssl)."
    trap cleanup_tmp EXIT
    WORK_TMP=$(mktemp -d "$(existing_dir "$(dirname "${CFG[DATA_DIR]}")")/.mt-restore.XXXXXX"); chmod 700 "$WORK_TMP"; st=$WORK_TMP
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
    log_ok "Checked: made on $(sed -n 's/^host=//p' "$st/manifest") at $(sed -n 's/^created=//p' "$st/manifest") (Mealie $(sed -n 's/^mealie=//p' "$st/manifest"), Tandoor $(sed -n 's/^tandoor=//p' "$st/manifest"))"

    # Open the backup's secrets before touching anything. The mail password belongs to this host's settings.
    local mailpw=""
    if [[ -f "$CONF_FILE" && -f "$SECRETS_FILE" ]]; then load_secrets; mailpw=${SECRETS[SMTP_PASSWORD]:-}; fi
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
        if [[ ! "${CFG[BIND_ADDRESS]}" =~ ^(0\.0\.0\.0|::|127\.0\.0\.1|::1)$ ]] && ! ip -o addr show 2>/dev/null | has -wF -- "${CFG[BIND_ADDRESS]}"; then
            log_warn "BIND_ADDRESS ${CFG[BIND_ADDRESS]} is not on this host; using 0.0.0.0."; CFG[BIND_ADDRESS]=0.0.0.0
        fi
        if [[ "${CFG[TLS_MODE]}" == files && ! -r "${CFG[TLS_CERT_FILE]}" ]]; then
            log_warn "The certificate ${CFG[TLS_CERT_FILE]} is not on this host; HTTPS uses Caddy's own CA until you set it."; CFG[TLS_MODE]=internal
        fi
    else   # the databases belong to the versions they were made with
        local -A mine=(); for k in "${CONF_KEYS[@]}"; do mine[$k]=${CFG[$k]}; done
        load_config
        mine[MEALIE_VERSION]=${CFG[MEALIE_VERSION]}; mine[TANDOOR_VERSION]=${CFG[TANDOOR_VERSION]}; mine[MEALIE_DB]=${CFG[MEALIE_DB]}
        for k in "${CONF_KEYS[@]}"; do CFG[$k]=${mine[$k]}; done
    fi
    CONF_FILE=$saved; CONFIG_LOADED=1
    (( fresh )) || [[ -z "$mailpw" ]] || SECRETS[SMTP_PASSWORD]=$mailpw
    if [[ -n "${CFG[SMTP_USER]}" && -z "${SECRETS[SMTP_PASSWORD]:-}" ]]; then
        log_warn "No mail password for '${CFG[SMTP_USER]}' here: mail login is switched off until you set it again (menu 2 > 5)."; CFG[SMTP_USER]=""
    fi

    preflight; install_docker
    if [[ -f "$(compose_file)" ]]; then stack_stop || true; fi
    keep="${CFG[DATA_DIR]}.pre-restore-$(date +%Y%m%d-%H%M%S)"
    if [[ -d "${CFG[DATA_DIR]}" ]]; then mv "${CFG[DATA_DIR]}" "$keep"; log_info "Previous data moved to $keep"; fi
    install -d -m 0755 "$(dirname "${CFG[DATA_DIR]}")"
    install -d -m 0750 "${CFG[DATA_DIR]}"
    tar -C "$st/data" -cf - . | tar -C "${CFG[DATA_DIR]}" -xf - --no-same-owner
    install -d -m 0700 "$MT_CONF_DIR"
    for k in $ALL_APPS; do    # extra app options: this host's own win
        if [[ -f "$st/env/$k.env" && ! -s "$(app_env_file "$k")" ]]; then install -m 0600 -o root -g root "$st/env/$k.env" "$(app_env_file "$k")"; fi
    done
    rm -f -- "$MT_STATE_DIR/mealie_db" "$MT_STATE_DIR/disk_notice"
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
    log_info "Data (${CFG[DATA_DIR]}), settings and the vault are kept unless you also purge them. To drop only one app: --set MEALIE_ENABLED no, then --apply."
    confirm_typed UNINSTALL || { log_info "Cancelled."; return 0; }
    local a f r
    if docker_up; then
        if [[ -f "$(compose_file)" ]]; then stack_stop || true; fi
        while read -r r; do run docker image rm "$r" >/dev/null 2>&1 || log_info "Image kept (in use elsewhere, or already gone): $r"; done < <(current_refs)
    fi
    for a in $ALL_SERVICES; do
        f=$(dd_app_conf "$a")
        if [[ -f "$f" ]] && grep -qx '# mealie-tandoor-managed' "$f"; then run rm -f -- "$f"; run rmdir --ignore-fail-on-non-empty "$(dirname "$f")"; fi
    done

    run rm -f -- "$(importer_dir)/importer.py" "$(importer_dir)/notice.txt" "$(importer_dir)/backup.txt"
    [[ ! -d "$(importer_dir)" ]] || run rmdir --ignore-fail-on-non-empty "$(importer_dir)"
    run rm -f -- "$(compose_file)" "$(caddy_file)" "$(nginx_template)" "$CRON_FILE" "$MT_INSTALL_BIN" "$(images_file)"
    log_ok "Mealie and Tandoor removed"
    if confirm "Also delete all data, settings and the vault?" n || [[ "$PURGE_OPT" == 1 ]]; then
        log_warn "This is permanent. Backups in ${CFG[BACKUP_DIR]} are kept."
        CONFIRM_KEYWORD=$([[ "$PURGE_OPT" == 1 ]] && echo PURGE-DATA || true)
        if confirm_typed PURGE-DATA; then
            safe_path "${CFG[DATA_DIR]}" && run rm -rf -- "${CFG[DATA_DIR]}"
            while read -r r; do safe_path "$r" && run rm -rf -- "$r"; done < <(leftovers | grep -F '.pre-restore-' || true)
            run rm -f -- "$CONF_FILE" "$SECRETS_FILE" "$KEY_FILE" "$MT_CONF_DIR/initial-admin-password" "$(app_env_file mealie)" "$(app_env_file tandoor)"
            run rmdir --ignore-fail-on-non-empty "${CFG[INSTALL_DIR]}" "$MT_CONF_DIR" 2>/dev/null || true
            run rm -rf -- "$MT_STATE_DIR"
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
        validate_key "$k" "$v" && { CFG[$k]=$v; return 0; }
        log_warn "Invalid value for $k (${CONF_HELP[$k]})"
        if (( ASSUME_YES )) || ! is_tty; then die "Invalid value '$v' for $k"; fi
    done
}

ask_yesno() { if confirm "$2" "$([[ "${CFG[$1]}" == yes ]] && echo y || echo n)"; then CFG[$1]=yes; else CFG[$1]=no; fi; }

wizard_apps() {
    printf '\n  %sApps%s (run both to compare them; each imports the other'"'"'s recipes)\n' "$B" "$NC"
    ask_yesno MEALIE_ENABLED  "Install Mealie?"
    ask_yesno TANDOOR_ENABLED "Install Tandoor?"
    [[ -n "$(enabled_apps)" ]] || { log_warn "Pick at least one."; is_tty && wizard_apps; }
    ask_yesno IMPORTER_ENABLED "Add the recipe importer page (Instagram links and pasted captions, no AI)?"
    app_on mealie && ask_valid MEALIE_DB "Mealie database (sqlite|postgres)"
    return 0
}

wizard_network() {
    printf '\n  %sAddresses%s\n' "$B" "$NC"
    local a k p used=" "
    ask_valid BIND_ADDRESS "Publish on (0.0.0.0 = whole network, 127.0.0.1 = only this host's own proxy)"
    for a in $(enabled_services); do
        k=$(app_key "$a" PORT); p=${CFG[$k]}
        if ! port_free "$p" || [[ "$used" == *" $p "* ]]; then
            log_info "Port $p is taken by $(port_owner "$p" | grep . || echo 'another program'); suggesting the next free one."
            p=$((p + 1)); while ! port_free "$p" || [[ "$used" == *" $p "* ]]; do p=$((p + 1)); done; CFG[$k]=$p
        fi
        ask_valid "$k" "${APP_TITLE[$a]} port"
        used+="${CFG[$k]} "
    done
}

wizard_tls() {
    printf '\n  %sHTTPS%s (installing as an app on a phone and offline use need it)\n' "$B" "$NC"
    printf '   off       plain HTTP, or HTTPS comes from a reverse proxy you already run\n'
    printf '   files     your own certificate, e.g. a wildcard (picked up again every night after renewal)\n'
    printf '   internal  a certificate made here; browsers warn until you trust it\n'
    ask_valid TLS_MODE "HTTPS mode"
    if [[ "${CFG[TLS_MODE]}" == files ]]; then
        ask_valid TLS_CERT_FILE "Certificate with chain (PEM)"
        ask_valid TLS_KEY_FILE  "Private key (PEM)"
    fi
    printf '\n  %sNames%s: the exact address you type in the browser, e.g. https://mealie.example.com ("-" = use this host'"'"'s IP)\n' "$B" "$NC"
    local a k dom; dom=$(dd_conf_value DOMAIN)
    for a in $(enabled_services); do
        k=$(app_key "$a" URL)
        if [[ -z "${CFG[$k]}" && -n "$dom" && "${CFG[DASHBOARD_LINK]}" != no ]] && dd_present; then CFG[$k]="https://$(app_cfg "$a" SUBDOMAIN).$dom"; fi
        ask_valid "$k" "${APP_TITLE[$a]} address"
    done
    return 0
}

wizard_accounts() {
    printf '\n  %sFirst admin account%s (Mealie ships with a public default login, Tandoor lets the first visitor become admin)\n' "$B" "$NC"
    ask_yesno ADMIN_SETUP "Create your own admin account in new installs, with a generated password?"
    if [[ "${CFG[ADMIN_SETUP]}" == yes ]]; then
        ask_valid ADMIN_USER  "User name"
        ask_valid ADMIN_EMAIL "Email address"
    fi
    return 0
}
wizard_signup() {
    app_on mealie  && ask_yesno MEALIE_SIGNUP  "Let anyone who can open Mealie create an account?"
    app_on tandoor && ask_yesno TANDOOR_SIGNUP "Let anyone who can open Tandoor create an account?"
    return 0
}
wizard_mail() {
    printf '\n  %sMail%s (optional: invitations and password resets, same server for both apps; "-" = off)\n' "$B" "$NC"
    ask_valid SMTP_HOST "Mail server"
    [[ -n "${CFG[SMTP_HOST]}" ]] || return 0
    ask_valid SMTP_SECURITY "Security (starttls|ssl|none)"
    ask_valid SMTP_PORT "Port"
    while :; do
        ask_valid SMTP_FROM "Sender address"
        [[ -n "${CFG[SMTP_FROM]}" ]] && break
        log_warn "Mail needs a sender address."
        is_tty && (( ! ASSUME_YES )) || die "Set SMTP_FROM."
    done
    ask_valid SMTP_USER "Login name ('-' = none)"
    [[ -n "${CFG[SMTP_USER]}" ]] || return 0
    load_secrets
    if [[ -z "${SECRETS[SMTP_PASSWORD]:-}" ]] || confirm "Change the mail password?" n; then set_smtp_password; fi
}
wizard_versions() {
    printf '\n  %sVersions%s (an installed app is better updated with menu 4, which can roll back)\n' "$B" "$NC"
    local a
    for a in $(enabled_apps); do ask_valid "$(app_key "$a" VERSION)" "${APP_TITLE[$a]} version"; done
    app_on tandoor && ask_valid TANDOOR_WORKERS "Tandoor web processes (about 200 MB each)"
    return 0
}
edit_extra() {
    local f; f=$(app_env_file "$1")
    if [[ ! -f "$f" ]]; then
        local doc="https://docs.mealie.io/documentation/getting-started/installation/backend-config/"
        [[ "$1" == tandoor ]] && doc="https://docs.tandoor.dev/system/configuration/"
        printf '# Extra options for %s, one NAME=value per line. All of them: %s\n# Put values with a $ in single quotes. What the installer sets itself wins over this file.\n' "${APP_TITLE[$1]}" "$doc" \
            | write_file "$f" 600 root:root
    fi
    log_info "File: $f"
    if is_tty && (( ! DRY_RUN )); then open_editor "$f" || true; fi
    log_info "Apply (A, or --apply) puts it into effect."
}

open_editor() {
    local e=${EDITOR:-}; [[ -n "$e" ]] || e=$(command -v nano || command -v vi || true)
    [[ -n "$e" ]] || { log_warn "No text editor found (apt install nano)."; return 1; }
    "$e" "$1"
}

# -----------------------------------------------------------------------------
# IMPORT A RECIPE (terminal version of the importer page)
# -----------------------------------------------------------------------------
IMPORT_TOKENS="" IMPORT_NOTE=""
# importer_run ACTION TARGETS  -- text on stdin; the sign-in goes through stdin as well, never on a command line
importer_run() { { printf '@tokens\n%s\n%s\n' "$IMPORT_TOKENS" "$2"; cat; } | docker exec -i "${CFG[IMPORTER_CONTAINER]}" python3 /app/importer.py "$1"; }

# import_login TARGETS  -- once per run: Tandoor allows only a few sign-ins a minute
# Split ingredients, merge duplicates, fix units and names of recipes the apps already have: a backup here, the rest on the page
clean_recipes() {
    require_installed
    app_on importer || die "The importer is turned off (--set IMPORTER_ENABLED yes, then --apply)."
    docker_up && [[ "$(container_state "${CFG[IMPORTER_CONTAINER]}")" == running ]] || die "The importer is not running (menu 5 / --start)."
    log_step "Clean up recipes"
    log_info "First a backup, so you can go back. The apps are away for up to a minute."
    do_backup
    (( ! DRY_RUN )) || return 0
    # shellcheck disable=SC2046
    wait_ready $(enabled_apps) || log_warn "Wait until both apps answer before you start."
    log_ok "Now open $(app_url importer)/#cleanup, sign in and choose Start."
    log_info "To undo everything later: sudo mealie-tandoor --restore FILE, with the backup file named above."
}
import_login() {
    local user=${CFG[ADMIN_USER]} pw rc err="$WORK_TMP/login"
    load_secrets; pw=${SECRETS[ADMIN_PASSWORD]:-}
    while :; do
        if [[ -n "$pw" ]]; then
            rc=0; IMPORT_TOKENS=$(printf '%s\n%s\n%s\n' "$user" "$pw" "$1" | docker exec -i "${CFG[IMPORTER_CONTAINER]}" python3 /app/importer.py login 2>"$err") || rc=$?
            (( rc == 0 )) && return 0
            log_warn "$(cat "$err")"
            (( rc == 4 )) || die "Could not sign in."
        fi
        is_tty || die "The stored password of '$user' is no longer right. Set a new one with --password, or import in a terminal."
        ask user "Your user name in the app" "$user"
        read -rsp "  Password: " pw || true; echo
        [[ -n "$pw" ]] || { log_info "Cancelled."; return 1; }
    done
}

# import_one FILE TARGETS MODE  -- MODE: single (you check it), new (several links: shows each recipe before saving and
# skips apps that have it), replace (the same, but overwrites the recipe in apps that have it). -> 0 saved, 1 failed, 2 you have it already, 3 not saved by choice, 4 sign-in expired, 6 stop the list
import_one() {
    local t=$1 to=$2 mode=$3 rc=0 gaps="" save=save line name doc="$WORK_TMP/recipe.txt" err="$WORK_TMP/messages" act=read
    IMPORT_NOTE=""
    [[ "$mode" == new ]] && act=readnew
    [[ "$mode" == replace ]] && { act=readall; save=replace; }
    importer_run "$act" "$to" <"$t" >"$doc" 2>"$err" || rc=$?
    case $rc in
        0) ;;
        3) gaps=$(sed -n 's/^# !! //p' "$doc" | paste -sd' ' -) ;;
        4) return 4 ;;
        5) IMPORT_NOTE=$(cat "$doc"); return 2 ;;
        *) IMPORT_NOTE=$(cat "$err"); IMPORT_NOTE=${IMPORT_NOTE:-the importer stopped}; return 1 ;;
    esac
    if [[ "$mode" == single && -s "$err" ]]; then
        log_warn "$(cat "$err")"
        if (( IMPORT_REPLACE )); then save=replace
        elif is_tty && (( ! ASSUME_YES )); then
            line=""; while ! in_list "${line:-_}" replace copy; do read -rp "  Replace it (including any changes made to it), or save another copy? (replace|copy): " line || return 3; done
            [[ "$line" == copy ]] || save=replace
        else (( ASSUME_YES )) || { IMPORT_NOTE="Add --replace to overwrite it, or --yes to save another copy."; return 1; }; fi
    fi
    line=$(sed -n 's/^# save to: //p' "$doc"); [[ -z "$line" ]] || to=$line
    line=$(sed -n 's/^# lines not used: //p' "$doc")
    [[ -z "$line" || -n "$gaps" || "$mode" == single ]] || log_info "$line line(s) of the caption not used"
    if ! is_tty; then
        [[ -z "$gaps" ]] || { IMPORT_NOTE="The caption could not be split completely: $gaps Import it on the importer page or in a terminal, where you can correct it."; return 1; }
    elif [[ -n "$gaps" || ( "$mode" == single && $ASSUME_YES == 0 ) ]]; then
        [[ -z "$gaps" ]] || { log_warn "$gaps The caption is at the end of the file: move its lines to the right section."; pause; }
        open_editor "$doc" || { IMPORT_NOTE="no editor"; return 1; }
    fi
    while :; do
        name=$(sed -n 's/^Name: *//p' "$doc" | head -n1)
        if [[ "$mode" != single ]] && is_tty && (( ! ASSUME_YES )); then
            while :; do
                printf '\n'; sed '/^\[Not used\]$/,$d; /^#/d; /^[A-Z][a-z ]*: *$/d; s/^/    /' "$doc"
                [[ "$save" != replace ]] || log_warn "If you have this recipe, saving replaces it, including any changes made to it."
                read -rp "  s = save in ${to% }, e = edit, k = skip, q = stop here: " line || line=q
                case "${line,,}" in
                    s) break ;;
                    e) open_editor "$doc" || true ;;
                    k) IMPORT_NOTE="skipped by you"; return 3 ;;
                    q) return 6 ;;
                esac
            done
            name=$(sed -n 's/^Name: *//p' "$doc" | head -n1)
        elif is_tty && [[ "$mode" == single || -n "$gaps" ]]; then confirm "$([[ $save == replace ]] && echo Replace || echo Save) '$name' in ${to% }?" y || { IMPORT_NOTE="skipped by you"; return 3; }; fi
        (( DRY_RUN )) && { log_info "[dry-run] would save '$name'"; return 0; }
        rc=0; importer_run "$save" "$to" <"$doc" >"$WORK_TMP/saved" 2>"$err" || rc=$?
        while IFS= read -r line; do log_ok "$line"; done <"$WORK_TMP/saved"
        (( rc == 0 )) && { [[ ! -s "$err" ]] || log_warn "$(cat "$err")"; return 0; }
        (( rc == 4 )) && return 4
        IMPORT_NOTE=$(cat "$err")
        # one app has it now: only the other is left, and "new" finds that out by itself
        is_tty && [[ ! -s "$WORK_TMP/saved" ]] && (( ! ASSUME_YES )) || return 1
        log_warn "$IMPORT_NOTE"
        confirm "Correct the recipe and try again?" y || return 1
        open_editor "$doc" || return 1
    done
}

import_recipe() {   # import_recipe [LINKS|-]
    local in=${1:-} to=${IMPORT_TO:-} t rc link=""
    require_installed
    app_on importer || die "The importer is turned off (--set IMPORTER_ENABLED yes, then --apply)."
    docker_up && [[ "$(container_state "${CFG[IMPORTER_CONTAINER]}")" == running ]] || die "The importer is not running (menu 5 / --start)."
    log_step "Import recipes"
    trap cleanup_tmp EXIT
    WORK_TMP=$(mktemp -d); chmod 700 "$WORK_TMP"; t="$WORK_TMP/input"
    if [[ "$in" == - ]]; then
        cat >"$t"
        # the links came from a file: the review still needs the keyboard
        if (( ! ASSUME_YES )) && { : </dev/tty; } 2>/dev/null && [[ -t 1 ]]; then exec </dev/tty; fi
    elif [[ -n "$in" ]]; then printf '%s\n' "$in" >"$t"
    else
        is_tty || die "Give one or more links, or - to read links or a caption from stdin."
        read -rp "  Instagram links, with spaces between (Enter = paste links or a caption in the editor): " link || true
        if [[ -n "$link" ]]; then printf '%s\n' "$link" >"$t"; else : >"$t"; open_editor "$t" || return 1; fi
    fi
    [[ -n "$(tr -d '[:space:]' <"$t")" ]] || { log_info "Nothing to import."; return 0; }
    is_tty || (( ASSUME_YES || DRY_RUN )) || die "Recipes are shown for review before they are saved, and that needs a terminal. Add --yes to save without review."
    # split needs no sign-in, so a wrong list is noticed first
    local -a items=()
    { printf '\n\n\n'; cat "$t"; } | docker exec -i "${CFG[IMPORTER_CONTAINER]}" python3 /app/importer.py split >"$WORK_TMP/items" 2>"$WORK_TMP/messages" || die "$(cat "$WORK_TMP/messages")"
    mapfile -t items <"$WORK_TMP/items"

    if [[ -z "$to" ]]; then
        to=both
        if app_on mealie && app_on tandoor; then ask to "Save to (mealie|tandoor|both)" both; fi
    fi
    in_list "$to" mealie tandoor both || die "Choose mealie, tandoor or both."
    if [[ "$to" == both ]]; then to=$(enabled_apps); else app_on "$to" || die "${APP_TITLE[$to]} is turned off."; fi
    import_login "$to" || return 0
    if (( ${#items[@]} > 1 )); then import_many "$to"; return; fi

    while :; do
        rc=0; import_one "$t" "$to" single || rc=$?
        case $rc in
            0|3) (( rc == 0 )) || log_info "Not saved."; return 0 ;;
            4)   log_warn "The sign-in has expired."; import_login "$to" || return 1 ;;
            *)   log_warn "$IMPORT_NOTE"
                 is_tty && (( ! ASSUME_YES )) && [[ ! -s "$WORK_TMP/saved" && ! -s "$WORK_TMP/recipe.txt" ]] || die "Not everything was saved."
                 confirm "Paste the caption in the editor now?" y || return 1
                 printf '\n\n' >>"$t"; open_editor "$t" || return 1 ;;
        esac
    done
}

# import_many TARGETS  -- works through items[] one at a time; what fails is listed at the end, where it can be tried again
import_many() {
    local to=$1 n=${#items[@]} i rc mode ch saved=0 known=0 skipped=0 left=0 stopped=0 asked="" f="$WORK_TMP/item"
    local -a queue=() url=() why=() state=()
    for (( i = 0; i < n; i++ )); do url[i]=${items[i]#* }; queue+=("$i"); state[i]="wait"; printf '%s' "${items[i]%% *}" | base64 -d >"$f.$i"; done
    mode=skip; (( IMPORT_REPLACE )) && mode=replace
    if [[ "$mode" == skip ]] && is_tty && (( ! ASSUME_YES )); then
        while :; do ask mode "Recipes you already have: skip them, or replace them with what is read now (skip|replace)" skip; in_list "$mode" skip replace && break; done
    fi
    log_info "$n links. $( (( ASSUME_YES )) && echo "Saved without review (--yes)" || echo "Nothing is saved until you have checked it"); recipes you already have are $([[ $mode == replace ]] && echo replaced || echo skipped)."
    [[ "$mode" == replace ]] || mode=new
    while (( ${#queue[@]} )); do
        for i in "${queue[@]}"; do
            printf '\n  %s%s of %s%s  %s\n' "$B" "$((i + 1))" "$n" "$NC" "${url[i]}"
            [[ -z "$asked" ]] || while (( SECONDS - asked < ${IMPORT_DELAY:-3} )); do sleep 0.5; done
            asked=$SECONDS
            rc=0; import_one "$f.$i" "$to" "$mode" || rc=$?
            if (( rc == 4 )); then
                log_warn "The sign-in has expired."; import_login "$to" || die "Stopped. Run it again with the same links: saved ones are skipped."
                rc=0; import_one "$f.$i" "$to" "$mode" || rc=$?
            fi
            why[i]=$IMPORT_NOTE
            case $rc in
                0) state[i]=saved ;;
                2) state[i]=known; asked=""; log_info "Skipped, you already have it: $IMPORT_NOTE" ;;
                6) log_info "Stopped. To go on, run it again with $([[ $mode == replace ]] && echo "the links that are left." || echo "the same links: saved ones are skipped.")"; stopped=1; break ;;
                3) state[i]=skip; log_info "Skipped" ;;
                *) state[i]=failed; log_warn "Not saved: ${IMPORT_NOTE:-sign-in refused}" ;;
            esac
        done
        saved=0; known=0; skipped=0; left=0; queue=()
        for (( i = 0; i < n; i++ )); do case ${state[i]} in saved) saved=$((saved + 1)) ;; known) known=$((known + 1)) ;; skip) skipped=$((skipped + 1)) ;; *) left=$((left + 1)) ;; esac; done
        log_step "Result: $saved saved, $known already there, $skipped skipped, $left $( (( stopped )) && echo "not done" || echo "not saved")"
        (( left && ! stopped )) || break
        for (( i = 0; i < n; i++ )); do [[ "${state[i]}" != failed ]] || printf '    %s) %s\n       %s\n' "$((i + 1))" "${url[i]}" "${why[i]}"; done
        is_tty && (( ! ASSUME_YES )) || break
        printf '\n'
        for (( i = 0; i < n; i++ )); do
            [[ "${state[i]}" == failed ]] || continue
            read -rp "  Link $((i + 1)): r = try again, p = paste its caption, Enter = leave it: " ch || ch=""
            case "${ch,,}" in
                r) queue+=("$i") ;;
                p) printf '%s\n\n' "${url[i]}" >"$f.$i"; if open_editor "$f.$i"; then queue+=("$i"); fi ;;
            esac
        done
        asked=""
    done
    (( left == 0 || stopped )) || exit 1          # listed above already, so no error line on top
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
    local ch
    while :; do
        printf '\n  %sAddresses%s   host IP %s%s, Mealie port %s, Tandoor port %s\n\n' "$B" "$NC" "$(host_addr)" \
            "$([[ -z "${CFG[HOST_IP]}" ]] && echo ' (detected)')" "${CFG[MEALIE_PORT]}" "${CFG[TANDOOR_PORT]}"
        show_urls
        printf '\n   1) Use this host'"'"'s IP and port for both apps (automatic)\n'
        printf '   2) Use a name for Mealie, e.g. https://mealie.example.com\n'
        printf '   3) Use a name for Tandoor\n'
        printf '   4) Choose the host IP                    [%s]\n' "${CFG[HOST_IP]:-automatic}"
        printf '   5) Change ports\n'
        printf '   6) Accept a name Tandoor refused\n'
        printf '   7) More names for Tandoor                [%s]\n' "${CFG[TANDOOR_HOSTS]:-none}"
        printf '   A) Save and apply   0) Back (discard unsaved)\n'
        read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) CFG[MEALIE_URL]=""; CFG[TANDOOR_URL]="" ;;
            2) ask_valid MEALIE_URL "Mealie address ('-' = automatic)" ;;
            3) ask_valid TANDOOR_URL "Tandoor address ('-' = automatic)" ;;
            4) choose_host_ip ;;
            5) wizard_network ;;
            6) accept_refused ;;
            7) ask_valid TANDOOR_HOSTS "Names, comma separated ('-' = none)" ;;
            a) check_config_consistency && { save_config; menu_action stack_apply; return 0; } ;;
            0|"") CONFIG_LOADED=0; load_config; return 0 ;;
        esac
    done
}

# accept_refused  -- asks for each one: the log only shows what a browser claimed, so you confirm it is yours
accept_refused() {
    local r; local -a list
    docker_up || { log_warn "Docker is not running."; return 0; }
    mapfile -t list < <(tandoor_rejected)
    (( ${#list[@]} )) || { log_info "Tandoor has not refused any name since it last started."; return 0; }
    for r in "${list[@]}"; do
        confirm "Is '$r' your own name for Tandoor?" n && CFG[TANDOOR_HOSTS]+="${CFG[TANDOOR_HOSTS]:+,}$r"
    done
    return 0
}

addresses_cli() {
    log_step "Addresses"
    show_urls
    printf '\n'
    log_info "Automatic, IP and port:   --set TANDOOR_URL \"\"        (MEALIE_URL works the same way)"
    log_info "A name:                   --set TANDOOR_URL https://tandoor.example.com"
    log_info "More names for Tandoor:   --set TANDOOR_HOSTS a.lan,b.lan      then --apply"
}

wizard_paths() {
    printf '\n  %sPaths%s\n' "$B" "$NC"
    ask_valid INSTALL_DIR "Install folder"
    ask_valid DATA_DIR    "Data folder"
    ask_valid BACKUP_DIR  "Backup folder"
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
    wizard_accounts
    wizard_mail
    wizard_paths
    wizard_backup
    save_config
    stack_apply
    log_step "Done"
    show_urls
    [[ -f "$MT_CONF_DIR/initial-admin-password" ]] && log_info "Sign in as '${CFG[ADMIN_USER]}'. The password is in $MT_CONF_DIR/initial-admin-password (root only)."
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
        printf '   4) Accounts, sign-up  5) Mail server              6) Versions\n'
        printf '   7) Extra app options (SSO, LDAP, ...)             8) Backups\n'
        printf '   9) Paths              D) Addresses                E) Edit one setting   V) View all\n'
        printf '   A) Save and apply     W) Save only                0) Back (discard unsaved)\n'
        local ch k; read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) wizard_apps ;;
            2) wizard_network ;;
            3) wizard_tls ;;
            4) wizard_accounts; wizard_signup
               if [[ -f "$(compose_file)" ]] && confirm "Set a new password for '${CFG[ADMIN_USER]}' now?" n; then menu_action set_admin_password; SECRETS_LOADED=0; fi ;;
            5) wizard_mail ;;
            6) wizard_versions ;;
            7) ask k "Options of which app (mealie|tandoor)" mealie
               if valid_app "$k"; then edit_extra "$k"; else log_warn "Unknown app"; fi ;;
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
    printf '\n   1) Update everything   2) Mealie only   3) Tandoor only   4) Choose a version\n   5) HTTPS proxy image   6) PostgreSQL to a new major version       0) Back\n'
    local ch a v; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) menu_action update_all ;;
        2) menu_action update_app mealie ;;
        3) menu_action update_app tandoor ;;
        4) ask a "App (mealie|tandoor)" mealie; valid_app "$a" || { log_warn "Unknown app"; return 0; }
           ask v "Version" "$(app_cfg "$a" VERSION)"; menu_action update_app "$a" "$v" ;;
        5) ask_valid PROXY_IMAGE "Caddy image"; save_config; menu_action stack_apply ;;
        6) ask v "New PostgreSQL image" "${CFG[POSTGRES_IMAGE]}"; menu_action db_upgrade "$v" ;;
    esac
    return 0
}

menu_logs() {
    printf '\n   1) Mealie   2) Tandoor   3) Tandoor database   4) Proxy   5) Follow one (Ctrl-C stops)\n   6) Installer log of the previous run   7) Importer   0) Back\n'
    local ch w f; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) menu_action show_logs mealie 100 ;;
        2) menu_action show_logs tandoor 100 ;;
        3) menu_action show_logs tandoor-db 100 ;;
        4) menu_action show_logs proxy 100 ;;
        7) menu_action show_logs importer 100 ;;
        5) ask w "mealie, tandoor, importer, mealie-db, tandoor-db or proxy" mealie; menu_action show_logs "$w" 50 follow ;;
        6) f=$(find "$MT_LOG_DIR" -name 'installer-*.log' 2>/dev/null | sort -r | sed -n 2p)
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
        for a in $ALL_SERVICES; do
            if app_on "$a"; then st=$(container_state "$(app_cfg "$a" CONTAINER)"); else st="off"; fi
            line+="${line:+   }${APP_TITLE[$a]}: $st"
        done
        gate_on && line+="   Proxy: $(container_state "${CFG[PROXY_CONTAINER]}")"
    fi
    printf '\n  %s+--------------------------------------------------------------+%s\n' "$C" "$NC"
    printf '  %s|%s  %sMealie + Tandoor%s  v%-8s host: %-26s%s|%s\n' "$C" "$NC" "$B" "$NC" "$SCRIPT_VERSION" "$(hostname -s | cut -c1-25)" "$C" "$NC"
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
    printf '\n  %sThe daily backup has not run for 2 days or more.%s Check %s and that cron is running.\n' "$Y" "$NC" "$MT_LOG_DIR"
}

main_menu() {
    while :; do
        show_banner
        printf '\n  %sSetup%s\n' "$B" "$NC"
        printf '   1) Full install / reconfigure      2) Settings\n'
        printf '  %sOperate%s\n' "$B" "$NC"
        printf '   3) Apply (settings -> containers)  4) Updates...\n'
        printf '   5) Start   6) Stop   7) Restart    8) Status   9) Logs\n'
        printf '   A) Addresses (IP, port, names)     P) New admin password\n'
        printf '   I) Import recipes from Instagram   C) Clean up recipes\n'
        printf '  %sMaintenance%s\n' "$B" "$NC"
        printf '   B) Backup   R) Restore...   K) Disk use and cleanup   U) Uninstall...\n'
        printf '   F) Pull images again               T) Toggle dry-run   S) Self-test   0) Quit\n\n'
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
            p) menu_action set_admin_password ;;
            i) menu_action import_recipe ;;
            c) menu_action clean_recipes ;;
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
# RECIPE IMPORTER (the embedded app; written to <INSTALL_DIR>/importer/importer.py)
# -----------------------------------------------------------------------------
emit_importer() {
    cat <<'IMPORTER_PY'
#!/usr/bin/env python3
"""Recipe importer: turns an Instagram link or a pasted caption into a recipe in Mealie and/or Tandoor.

No AI: it reads the usual caption layouts, shows the result for correction, and only then saves.
Part of mealie-tandoor-installer. Author: netgeek1 & Claude (Anthropic). License: MIT.
Standard library only. People sign in with their own Mealie or Tandoor account; nothing is stored on disk.
"""
import base64
import hashlib
import html
import http.cookies
import http.server
import json
import os
import re
import secrets
import sys
import threading
import time
import types
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
import uuid

VERSION = os.environ.get("MT_VERSION", "dev")
APPS = {k: v for k, v in (("mealie", os.environ.get("MT_MEALIE_API", "")), ("tandoor", os.environ.get("MT_TANDOOR_API", ""))) if v}
PUBLIC = {"mealie": os.environ.get("MT_MEALIE_URL", ""), "tandoor": os.environ.get("MT_TANDOOR_URL", "")}
TITLE = {"mealie": "Mealie", "tandoor": "Tandoor"}
NOTICE = os.environ.get("MT_NOTICE", "/app/notice.txt")
TRUST_XFF = os.environ.get("MT_TRUST_XFF") == "1"
UA = "Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0"
MAX_BODY = 14 * 1024 * 1024
MAX_IMAGE = 8 * 1024 * 1024
MAX_TEXT = 60000
MAX_LINKS = 100
DELAY = float(os.environ.get("MT_DELAY", "3"))            # seconds between two links, so Instagram is not hammered


class Problem(Exception):
    """An error whose text is meant for the person using the page."""


# ---------------------------------------------------------------------------
# CAPTION PARSER
# ---------------------------------------------------------------------------
BULLET = re.compile(r"^\s*(?:(?:[*•▪▫◦●○▢☐☑✅✔🔸🔹▶►➡→·‣⁃]|[-–—](?=\s))\ufe0f?\s*)+")
KEYCAP = re.compile(r"^\s*([0-9])\ufe0f?\u20e3\s*")
NUMBER = re.compile(r"^\s*(?:step\s*(\d{1,2})\s*[.):\-–]?\s*|(\d{1,2})\s*[.)]\s*(?!\d))", re.I)
FRAC = "¼½¾⅓⅔⅕⅖⅗⅘⅙⅚⅛⅜⅝⅞"
QTY = re.compile(r"^(?:about |approx\.? |~ ?|c\.? ?)?(?:\d|[%s]|(?:an?|one|two|three|half an?|a few)\s+\w|(?:pinch|dash|handful|splash|drizzle|knob|juice|zest|salt|pepper|black pepper|sea salt|olive oil|cooking spray|oil spray)\b)" % FRAC, re.I)
COOK = re.compile(r"\b(add|bake|beat|blend|boil|bring|brush|chill|chop|coat|combine|cook|cover|crimp|cut|dice|dip|divide|drain|drizzle|flip|fold|freeze|fry|garnish|grate|grill|heat|knead|layer|let|marinate|mash|melt|mix|peel|place|pour|preheat|press|put|refrigerate|remove|rest|roast|roll|season|serve|shape|shred|simmer|slice|spoon|spread|sprinkle|steam|stir|toast|top|toss|transfer|whisk|wrap|air ?fry)\b", re.I)
SOCIAL = re.compile(r"(link in (?:my )?bio|follow (?:me|us|@|for)|\bcomment\b.{0,40}\b(?:below|and|for|to|recipe)\b|save (?:this|it|for later)|share (?:this|it|with)|tag (?:a|someone|your)|\bdm me\b|double tap|turn on notifications|full recipe (?:on|in|at)|what should i make)", re.I)
H_METHOD = re.compile(r"^(?:the )?(?:method|directions?|instructions?|steps?|how to(?: make(?: it| them| this)?)?|preparation|prep|procedure|to make|here'?s how|cooking)\b.{0,24}$", re.I)
H_INGR = re.compile(r"^(?:the |all )?(?:ingredients?|(?:what )?you(?:'|’)?(?: wi)?ll need|what you need|shopping list)\b.{0,40}$", re.I)
H_NUTR = re.compile(r"^(?:approx\.? |estimated |the )?(?:macros?|nutrition\w*|calories|per (?:serving|portion|slice|piece))\b.{0,40}$", re.I)
H_NOTE = re.compile(r"^(?:notes?|tips?|top tips?|pro tips?|storage|substitutions?|swaps?|optional)\b.{0,24}$", re.I)
INLINE = re.compile(r"^(ingredients?|method|directions?|instructions?|steps?|macros?|nutrition|notes?|tips?)\s*(?:\([^)]{0,40}\))?\s*:\s*(\S.*)$", re.I)
H_RECIPE = re.compile(r"^(?:the |full |my )*recipe\s*(?:\([^)]{0,40}\))?$", re.I)
H_VERDICT = re.compile(r"^(?:the |my |final |our |overall )*(?:verdict|thoughts|review|rating|score|taste test|conclusion)\b.{0,20}$", re.I)
CREDIT = re.compile(r"\b(?:credits?|inspired by|inspiration|adapted from|original recipe|recipe (?:by|from|via)|shout ?-?out|idea from)\b", re.I)
DOTS = "•▪▫◦●○▢☐☑✅✔🔸🔹▶►‣⁃"                                   # never part of a sentence, unlike * and -
DOT = re.compile("[%s]\ufe0f?" % DOTS)
NUTR_WORD = r"(?:k?cal(?:ories)?s?|protein|carb(?:ohydrate)?s?|fats?|fib(?:re|er))"


RATING = re.compile(r"(\b\d{1,2}(?:[.,]\d+)?\s*/\s*10\b(?!\s*(?:cup|tsp|tbsp|oz|lb|g|kg|ml|l)\b)|\b\d(?:\.\d)?\s*/\s*5 stars?\b|\b(?:not )?worth (?:the hype|it)\b|^(?:verdict|rating|score)\b)", re.I)
EPISODE = re.compile(r"\b(?:episode|ep\.?|day|part|week|no\.?|recipe)\s*#?\s*\d{1,4}\b(?:\s*(?:of|/)\s*\d+)?", re.I)
NOT_FOOD = re.compile(r"^(?:optional toppings?|full recipe|base recipe|my version|get creative!?|freeze|enjoy!?|verdict|other .{0,20}thoughts|eat them)$", re.I)
FACT = re.compile(r"^[~≈]?\s*(?:\d[\d.,]*\s*g?\s*(?:of )?%s|%s\s*(?:\([^)]*\))?\s*[:\-–—=]\s*[~≈]?\s*\d.*|makes (?:about )?\d.{0,60}|macros?\b.{0,40})$" % (NUTR_WORD, NUTR_WORD), re.I)


def pick_name(intro):
    """-> (name, rest of the introduction, series, is the name only that of a series?)
    'Hype or Hoax | Episode 296' names the series, so the dish is looked for on the lines after it."""
    lines, series = [], []
    for i, x in enumerate(intro):
        m = EPISODE.search(x)
        if m:
            after = x[m.end():].strip(" -–—|:.,")
            after = re.sub(r"^of\b[^:]*:\s*", "", after)                       # "Day 12 of quick dinners: beef tacos"
            series.append((x[:len(x) - len(after)] if after else x).strip(" -–—|:.,"))
            if not x[:m.start()].strip(" -–—|:.,(#") and lines and i == 1:      # the episode has a line of its own
                series.insert(0, lines.pop())
            if after:
                lines.append(after)
        else:
            lines.append(x)
    doubt = bool(series and not lines)
    if doubt:
        lines, series = [EPISODE.sub("", series[0]).strip(" -–—|:.,()#") or series[0]], series[1:] if len(series) > 1 else series
    if not lines:
        return "", "", series, False
    first = lines[0]
    m = re.match(r"^(.{4,90}?)(?:[.!?](?=\s|$)|\s[-–—|]\s|$)", first)
    name = m.group(1) if m else first[:90].rsplit(" ", 1)[0]
    rest = [first[len(m.group(0)) if m else 0:].strip(" -–—|")] + lines[1:]
    return name, " ".join(x for x in rest if x), series, doubt


def shorten(text, limit=200):
    """-> (the first sentences up to about the limit, the rest)"""
    if len(text) <= limit:
        return text, ""
    ends = [m.end() for m in re.finditer(r"[.!?](?=\s)", text) if m.end() <= limit]
    cut = ends[-1] if ends else text.rfind(" ", 0, limit)
    return text[:cut].strip() + ("" if ends else " ..."), text[cut:].strip()


def strip_wrapper(text):
    """Instagram's page preview wraps the caption: '4,987 likes, 560 comments - user on December 14, 2026: "..."'."""
    author = ""
    m = re.match(r'^\s*(?:[^\n"“]{0,120}? - )?([\w.]{1,40}) on [A-Z][a-z]+ \d{1,2}, \d{4}\s*: ["“]', text)
    if m:
        author = m.group(1)
    else:
        m = re.match(r'^\s*[^\n"“]{1,120} on Instagram\s*: ["“]', text)
    if m:
        text = re.sub(r'["”]\s*\.?\s*$', "", text[m.end():])
    return text, author


def tidy(text):
    text = html.unescape(text).replace("\r\n", "\n").replace("\r", "\n")
    text = re.sub("[\u200b-\u200f\u2028-\u202e\u2060\ufeff]", "", text).replace("\u00a0", " ")
    return re.sub(r"[ \t]+", " ", text).strip()


def plain(s):
    """A line without emoji and markdown decoration."""
    s = "".join(c for c in s if c in "°℃℉" or unicodedata.category(c) not in ("So", "Sk", "Cs", "Co", "Cn") and c not in "\ufe0f\u20e3\u200d")
    return re.sub(r"\s+", " ", s.replace("**", "").replace("__", "")).strip(" *_~|")


def unflatten(text):
    """Put the line breaks back into a caption that arrived as one long line."""
    if text.count("\n") >= 4 or len(text) < 120:
        return text
    text = re.sub(r"\b(MACROS|NUTRITION|METHOD|INGREDIENTS)(?=[A-Z][a-z])", r"\n\1\n", text)
    text = re.sub(r"(?:(?<=\s)|^)((?:[A-Z][A-Z&/'’ -]{2,32}|(?:Ingredients|Method|Directions|Instructions|Steps|Macros|Nutrition|Notes))(?: \([^)]{1,30}\))?:)\s*", r"\n\1\n", text)
    text = re.sub(r"\s+(?=[*•▪▫◦●▢☐✅🔸🔹►➡·‣]\ufe0f?\s)", "\n", text)
    if len(re.findall(r"\s[-–] (?=[\d%s])" % FRAC, text)) >= 3:
        text = re.sub(r"\s+(?=[-–] [\d%s])" % FRAC, "\n", text)
    pos, n = 0, 1
    while n < 60:                                        # only a real 1. 2. 3. sequence, so "bake at 180. 20 min" survives
        m = re.compile(r"(?:(?<=\s)|^)%d[.)]\s+(?=\S)" % n).search(text, pos)
        if not m or (n == 1 and not re.compile(r"\s2[.)]\s").search(text, m.end())):
            break
        text = text[:m.start()].rstrip(" ") + "\n" + text[m.start():]
        pos, n = m.end() + 1, n + 1
    return text


def info_only(t):
    """'330 kcal', 'Prep 10 min', 'Serves 2', 'High protein': facts about a dish, neither its name nor an ingredient"""
    t = re.sub(r"\d[\d.,]*\s*(?:g|grams?|kcal|cals?|min(?:ute)?s?|h(?:ou)?rs?)?\b", " ", t, flags=re.I)
    t = re.sub(NUTR_WORD + r"|\b(?:high|low|only|just|under|over|about|approx|per|serv(?:es|ings?|e)|portions?|bowl|makes|yields?|people|prep(?:aration)?|cook(?:ing)?|total|time|ready|done|in|of|and|with|each|for|a|an|macros?|g|diet|friendly)\b", " ", t, flags=re.I)
    return not re.search(r"\w", t)


def break_lines(text):
    """A bullet starts a new line, also when it is stuck to the text in front of it ('diced• 2 eggs'); so does the next number
    of a list ('soggy.2. Dice'). A bullet that only separates facts ('330 kcal • 50g protein') stays."""
    out = []
    text = re.sub(r"(?<=[a-z.!?)])(?=(?:Ingredients|Method|Directions|Instructions|How to make)\b[^\n.]{0,24}:)", "\n", text)
    for ln in text.split("\n"):
        parts = [x.strip() for x in DOT.split(ln)]
        rest = [x for x in parts[1:] if x]
        facts = [info_only(x) for x in parts if x]
        listed = not parts[0] or parts[0].endswith(":") or re.search(r"\S[%s]" % DOTS, ln) or any(not info_only(x) and (QTY.match(x) or COOK.match(x)) for x in rest)
        if rest and listed and sum(facts) * 2 < len(facts):
            out += ([parts[0]] if parts[0] else []) + ["\u2022 " + x for x in rest]
        else:
            out.append(ln)
    return re.sub(r"(?<=[a-z][.!)])[ ]*(?=(?:[2-9]|1\d)[.)] +[A-Z])", "\n", "\n".join(out))


def split_list(s):
    """Split 'a, b (c, d), e' at the commas outside brackets."""
    out, depth, cur = [], 0, ""
    for i, c in enumerate(s):
        depth += (c == "(") - (c == ")")
        if c in ",;" and depth <= 0 and not (c == "," and s[i - 1:i].isdigit() and s[i + 1:i + 2].isdigit()):
            out.append(cur)
            cur = ""
        else:
            cur += c
    return [x.strip(" .") for x in out + [cur] if x.strip(" .")]


def nutrition(text):
    label = re.findall(NUTR_WORD + r"\s*[:\-–—=]?\s*[~≈]?\s*\d", text, re.I)
    number = re.findall(r"\d\s*g?\s*(?:of )?" + NUTR_WORD, text, re.I)
    out = {}
    for key, word in (("calories", r"k?cal(?:ories)?s?"), ("protein", "protein"), ("carbs", r"carb(?:ohydrate)?s?"), ("fat", r"fats?"), ("fiber", r"fib(?:re|er)")):
        if len(label) >= len(number):
            m = re.search(r"\b" + word + r"\s*[:\-–—=]?\s*[~≈]?\s*(\d[\d,]*(?:\.\d+)?)", text, re.I)
        else:
            m = re.search(r"(\d[\d,]*(?:\.\d+)?)\s*g?\s*(?:of )?" + word + r"\b", text, re.I)
        if m:
            out[key] = m.group(1).replace(",", "")
    return out


def minutes(text, what):
    m = re.search(r"\b" + what + r"(?:ing)?(?: time)?\s*[:\-–]\s*(?:(\d+)\s*h(?:ou)?rs?)?\s*(?:(\d+)\s*m(?:in(?:ute)?s?)?)?", text, re.I)
    return int(m.group(1) or 0) * 60 + int(m.group(2) or 0) if m else 0


def parse_caption(text):
    """-> dict with name, description, servings, ingredients, steps (heading lines end with ':'), nutrition, tags, leftover"""
    text, author = strip_wrapper(tidy(text[:MAX_TEXT]))
    caption = text.strip()
    tags = list(dict.fromkeys(t.lower() for t in re.findall(r"(?<!\w)#(\w{2,40})", text)))
    text = re.sub(r"(?<!\w)#\w+", "", text)
    text = break_lines(unflatten(text))
    lines, gap, blank = [], [], False                                  # gap: was there an empty line in front?
    for ln in (x.strip() for x in text.split("\n")):
        if plain(ln) or KEYCAP.match(ln):
            lines.append(ln)
            gap.append(blank)
            blank = False
        else:
            blank = True

    def shape(ln):
        """-> (bulleted, numbered, text)"""
        m = KEYCAP.match(ln)
        if m:
            return False, True, plain(ln[m.end():])
        bul = BULLET.match(ln)
        if bul and ln.startswith("**"):
            bul = None
        body = ln[bul.end():] if bul else ln
        m = NUMBER.match(plain(body)) if not bul else None
        if m:
            return False, True, plain(body)[m.end():].strip()
        return bool(bul), False, plain(body)

    intro, ingr, steps, notes, left, nutr_text = [], [], [], [], [], ""
    extra, credit, numbered = [], [], 0                                # extra: talk around the recipe, left out on purpose
    mode = None
    for i, ln in enumerate(lines):
        bul, num, t = shape(ln)
        if not t:
            continue
        if not num and (RATING.match(t) or RATING.search(t) and len(t) <= 70 and not COOK.search(t)) and not H_VERDICT.match(t):
            extra.append(t)                                            # "Worth the hype (9.3/10)"
            continue
        if not num and CREDIT.search(t) and (re.search(r"@\w", t) or not bul and re.match(r"(?:recipe |full |all )?(?:credit|inspir|adapted|recipe by|recipe from)", t, re.I)):
            credit.append(re.split(r"\s[—–-]\s|(?<=[.!])\s", t)[0].rstrip(" .!") + ".")
            continue
        key = t.rstrip(":").strip()
        head = t.endswith(":") or (len(key) > 2 and key.upper() == key and key.lower() != key and not re.search(r"\d", key))
        nxt = next((shape(x) for x in lines[i + 1:] if shape(x)[2]), (False, False, ""))
        # --- headings
        if not num and len(key) <= 60:
            if H_INGR.match(key) and not QTY.match(key):
                m = INLINE.match(t)
                mode = "ingr"
                if m:
                    ingr += split_list(m.group(2))
                continue
            if H_RECIPE.match(key) and not bul and (nxt[0] or QTY.match(nxt[2])):
                mode = "ingr"
                continue
            if H_VERDICT.match(key) and not bul and (head or len(key) <= 24):
                mode = "extra"
                continue
            m = INLINE.match(t)
            if H_METHOD.match(key) and (head or len(key) <= 24) and not bul and not m:
                mode = "steps"
                continue
            if H_NUTR.match(key) and (head or len(re.sub(r"\([^)]*\)", "", key)) <= 24) and not re.search(r"\d", re.sub(r"\([^)]*\)", "", key)):
                mode = "nutr"
                continue
            if H_NOTE.match(key) and head:
                mode = "notes"
                continue
            if head and len(key) <= 40 and not bul:
                title = (key.capitalize() if key.upper() == key else key) + ":"
                if QTY.match(nxt[2]) and not nxt[1] or (nxt[0] and mode != "steps"):
                    mode = "ingr"
                    ingr.append(title)
                    continue
                if mode == "steps" or nxt[1]:
                    mode = "steps"
                    steps.append(title)
                    continue
        m = INLINE.match(t) if not (bul or num) else None
        if m:
            word, rest = m.group(1).lower(), m.group(2)
            if word.startswith("ingr"):
                mode = "ingr"
                ingr += split_list(rest)
                continue
            if word.startswith(("macro", "nutr")):
                mode, nutr_text = "nutr", nutr_text + " " + rest
                continue
            if word.startswith(("note", "tip")):
                notes.append(rest)
                continue
            mode = "steps"
            steps += [s.strip() for s in re.split(r"(?<=[.!])\s+(?=[A-Z])", rest) if s.strip()]
            continue
        # --- content
        if len(re.findall(r"\d[^\w]*\s*g?\s*(?:of )?" + NUTR_WORD + "|" + NUTR_WORD + r"\s*[:\-–=]?\s*\d", t, re.I)) >= 3:
            nutr_text += " " + t
            continue
        if mode == "extra":
            extra.append(t)
            continue
        soc = None if num else SOCIAL.search(t)
        if soc:
            if not (intro or ingr or steps) and len(t[:soc.start()].strip()) >= 8 and not t.lower().startswith("wait"):
                intro.append(t[:soc.start()].strip(" -–|,"))        # "Tuscan chicken - comment RECIPE for ..."
                t = t[soc.start():]
            extra.append(t)
            continue
        if mode == "nutr":
            if re.search(r"\d", t):
                nutr_text += " " + t
            else:
                left.append(t)
            continue
        if mode == "notes":
            notes.append(t)
            continue
        if mode == "ingr":
            if num and not (QTY.match(t) and len(t) <= 80):
                mode = "steps"
                steps.append(t)
            elif not bul and not QTY.match(t) and COOK.match(t) and len(t) > 45:
                mode = "steps"
                steps.append(t)
            elif not bul and len(t) > 160:
                left.append(t)
            else:
                ingr.append(t)
            continue
        if mode == "steps":
            numbered += num
            if numbered and not num and not bul:                       # after 1. 2. 3. a loose line is not a new step
                if not gap[i] and steps and not is_heading(steps[-1]):
                    steps[-1] += " " + t
                    continue
                if not COOK.search(t[:40]):
                    left.append(t)
                    continue
            steps.append(t)
            continue
        if num:
            mode = "ingr" if QTY.match(t) and len(t) <= 60 and not COOK.match(t) else "steps"
            (ingr if mode == "ingr" else steps).append(t)
            numbered += mode == "steps"
        elif QTY.match(t) and len(t) <= 100 and (bul or intro or ingr) and not COOK.search(t.split(",")[0][20:]):
            ingr.append(t)
        elif bul:
            (steps if (ingr and COOK.match(t)) or (len(t) > 90 and (COOK.match(t) or t.endswith("."))) else ingr).append(t)
        elif ingr and COOK.search(t):
            steps.append(t)
        elif ingr or steps:
            left.append(t)
        else:
            intro.append(t)

    if len(ingr) == 1 and len(split_list(ingr[0])) >= 3:             # everything on one line
        ingr = split_list(ingr[0])
    if len(steps) == 1 and len(ingr) > 1:
        steps = [x for x in re.split(r"(?<=[.!])\s+(?=[A-Z])", steps[0]) if x]
    intro = [x for x in intro if not re.match(r"^(?:serves|makes|servings?:?|yields?:?) ?:?\s*\d+(?:\s*[-–]\s*\d+)?(?: \w+)?\.?$", x, re.I)]
    lead = re.match(r"(?:[^.!?|]{3,60}(?:[.!?|]+\s*|$))+?", intro[0]) if intro else None
    if lead and info_only(lead.group(0)):                            # "330 calories. 50g protein. Quick and easy.": no dish is named
        name, desc, series, doubt = "", " ".join(intro), [], False
    else:
        name, desc, series, doubt = pick_name(intro)
    desc, more = shorten(desc)
    extra = series + ([more] if more else []) + extra
    desc = "\n".join(x for x in [desc] + credit if x)
    heads = [x for x in ingr if is_heading(x)]
    if (doubt or not name) and ingr and heads == ingr[:1] and len(plain(re.sub(r"\([^)]*\)", "", heads[0])).split()) >= 3 and not re.match(r"for ", heads[0], re.I):
        name, doubt = re.sub(r"\s*\([^)]*\)", "", ingr.pop(0)).strip(" :"), False          # the dish, written as the only heading
    # facts and headings that ended up between the ingredients or steps
    nutr_text += " " + " ".join(x for x in ingr + steps if FACT.match(x) and re.search(NUTR_WORD, x, re.I))
    out_of_place = [x for x in ingr + steps if FACT.match(x) or NOT_FOOD.match(x) or re.fullmatch(r"(?:[A-Z][a-z]+[A-Z]\w+\s*){2,}", x)]
    extra += out_of_place
    ingr, steps = [x for x in ingr if x not in out_of_place], [x for x in steps if x not in out_of_place]
    m = re.search(r"\b(?:serves|serving size|servings?|yields?|makes)\s*:?\s*(?:about )?(\d+(?:\s*[-–]\s*\d+)?)(?: ((?!servings?\b)[a-z]{3,15}))?", text, re.I)
    servings = ""
    if m:
        servings = m.group(1) + (" " + m.group(2) if m.group(2) and re.match("(?:yield|make)", m.group(0), re.I) else " servings")
    else:
        m = re.search(r"\b(\d+) (?:servings|portions)\b", text, re.I)
        servings = m.group(0) if m else ""
    if not servings:
        m = re.search(r"^\W*ingredients?\s*\(\s*(?:for |makes )?(\d{1,2}) (?!items?\b|ingredients?\b|cups?\b|min|g\b|ml\b|oz\b)([a-z]{3,15})\s*\)", text, re.I | re.M)
        servings = "%s %s" % m.groups() if m else ""                  # "Ingredients (1 bowl)"
    facts = nutrition(nutr_text.strip() or " ".join(x for x in re.split(r"[.!?|\n]", " ".join(intro)) if info_only(x)))
    prep, cook = minutes(text, "prep"), minutes(text, "cook")
    if not prep and not cook:
        m = re.search(r"\b(?:done|ready|made|on the table) in (?:just |only |under |about )?(\d{1,3}) ?min", text, re.I)
        prep = int(m.group(1)) if m else 0
    if notes:
        desc = (desc + "\n\n" if desc else "") + "Notes: " + " ".join(notes)
    return {"name": name.strip(" .,:;!"), "description": desc, "servings": servings, "ingredients": ingr, "steps": steps,
            "nutrition": facts, "prep": prep, "cook": cook,
            "doubts": ["The name looks like the title of a series, not of a dish."] if doubt else [],
            "tags": tags, "leftover": left, "extra": extra, "author": author, "caption": caption, "source": "", "image": ""}


def is_heading(line):
    return line.endswith(":") and len(line) <= 60


def problems(r):
    out = []
    if not (r.get("name") or "").strip():
        out.append("No name found.")
    if not any(not is_heading(x) for x in r.get("ingredients") or []):
        out.append("No ingredients found.")
    if not any(not is_heading(x) for x in r.get("steps") or []):
        out.append("No steps found.")
    return out


def to_check(r):
    """Reasons to show a recipe before it is saved: what is missing, and what is probably wrong"""
    return problems(r) + list(r.get("doubts") or [])


# ---------------------------------------------------------------------------
# HTTP CLIENT
# ---------------------------------------------------------------------------
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


INTERNET = urllib.request.build_opener(NoRedirect)                                       # honours a proxy in the environment
LOCAL = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect)


def call(opener, method, url, body=None, headers=None, timeout=30, limit=MAX_BODY):
    req = urllib.request.Request(url, data=body, method=method, headers=headers or {})
    try:
        with opener.open(req, timeout=timeout) as r:
            data = r.read(limit + 1)
            if len(data) > limit:
                raise Problem("The answer from %s is too large." % urllib.parse.urlsplit(url).hostname)
            return r.status, r.headers, data
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read(200000)
    except (urllib.error.URLError, OSError, ValueError) as e:
        raise Problem("Could not reach %s (%s)." % (urllib.parse.urlsplit(url).hostname, getattr(e, "reason", e)))


# ---------------------------------------------------------------------------
# INSTAGRAM  (only its own hosts are ever contacted, so the page cannot be used to reach anything else)
# ---------------------------------------------------------------------------
LINK = re.compile(r"https?://(?:www\.|m\.)?(?:instagram\.com|instagr\.am)/[^\s\"'<>]+", re.I)


def host_ok(url, *suffixes):
    u = urllib.parse.urlsplit(url)
    h = (u.hostname or "").lower()
    try:
        port = u.port
    except ValueError:
        return False
    return u.scheme == "https" and port in (None, 443) and not u.username and any(h == s or h.endswith("." + s) for s in suffixes)


def post_url(link):
    """The plain address of a post, without tracking parameters; None for a share link that has to be followed first"""
    path = urllib.parse.urlsplit(link).path
    m = re.search(r"/(reels?|p|tv)/([\w-]{5,40})", path)
    if m and "/share/" not in path:
        return "https://www.instagram.com/%s/%s/" % ("reel" if m.group(1).startswith("reel") else m.group(1), m.group(2))
    if re.match(r"/share/", path):
        return None
    raise Problem("That is not a link to an Instagram post or reel.")


def meta(page, prop):
    for tag in re.findall(r"<meta\b[^>]*>", page, re.I):
        attrs = {k.lower(): (a or b) for k, a, b in re.findall(r"([\w:-]+)\s*=\s*(?:\"([^\"]*)\"|'([^']*)')", tag)}
        if (attrs.get("property") or attrs.get("name") or "").lower() == prop:
            return html.unescape(attrs.get("content", ""))
    return ""


def fetch_post(link):
    """-> (post address, caption or '', photo address or '')"""
    url = post_url(link) or "https://www.instagram.com" + urllib.parse.urlsplit(link).path
    for _ in range(5):
        if not host_ok(url, "instagram.com", "instagr.am"):
            break
        code, headers, body = call(INTERNET, "GET", url, headers={"User-Agent": UA, "Accept": "text/html", "Accept-Language": "en"}, timeout=15)
        if code in (301, 302, 303, 307, 308) and headers.get("Location"):
            url = urllib.parse.urljoin(url, headers["Location"])
            if "/accounts/login" in url:
                break
            continue
        if code != 200:
            break
        page = body.decode("utf-8", "replace")
        caption = max(meta(page, "og:description"), meta(page, "og:title"), meta(page, "description"), key=len)
        found = meta(page, "og:url") or url
        try:
            clean = post_url(found) or post_url(url)
        except Problem:
            clean = None
        return clean or link, caption if "on Instagram" in caption or strip_wrapper(caption)[1] else "", meta(page, "og:image")
    try:
        return post_url(url) or link, "", ""
    except Problem:
        return post_url(link) or link, "", ""


def sniff(data):
    for magic, kind in ((b"\xff\xd8\xff", "jpeg"), (b"\x89PNG", "png"), (b"GIF8", "gif")):
        if data.startswith(magic):
            return kind
    return "webp" if data[:4] == b"RIFF" and data[8:12] == b"WEBP" else ""


def fetch_photo(url):
    if not url or not host_ok(url, "cdninstagram.com", "fbcdn.net"):
        return b""
    try:
        code, _, data = call(INTERNET, "GET", url, headers={"User-Agent": UA}, timeout=20, limit=MAX_IMAGE)
    except Problem:
        return b""
    return data if code == 200 and sniff(data) else b""


# ---------------------------------------------------------------------------
# MEALIE AND TANDOOR
# ---------------------------------------------------------------------------
class Expired(Problem):
    def __init__(self, app):
        super().__init__("Your %s sign-in has expired. Sign in again; your text stays here." % TITLE[app])
        self.app = app


class Busy(Problem):
    """The app refuses more requests for a while (Tandoor counts its "recipe from source" calls per hour)"""
    def __init__(self, app, seconds):
        wait = "%d minutes" % -(-seconds // 60) if seconds > 90 else "%d seconds" % seconds if seconds else "a while"
        super().__init__("%s allows no more imports for now. Try again in %s; nothing is lost." % (TITLE[app], wait))


def api(app, token, method, path, data=None, raw=None, ctype="application/json", ok=(200, 201, 204), timeout=60):
    headers = {"Accept": "application/json"}
    if token:
        headers["Authorization" if app == "mealie" else "X-Session-Token"] = "Bearer " + token if app == "mealie" else token
    body = raw if raw is not None else (json.dumps(data).encode() if data is not None else None)
    if body is not None:
        headers["Content-Type"] = ctype
    code, _, out = call(LOCAL, method, APPS[app] + path, body, headers, timeout)
    if code == 401 and token:
        raise Expired(app)
    if code == 429 and token:
        m = re.search(rb"(\d+) second", out or b"")
        raise Busy(app, int(m.group(1)) if m else 0)
    if ok and code not in ok:
        try:
            d = json.loads(out)
            d = d.get("detail", d) if isinstance(d, dict) else d
            text = d.get("message") or d.get("msg") or json.dumps(d) if isinstance(d, dict) else str(d)
        except ValueError:
            text = "error %d" % code
        if code == 403:
            text = "your account may not do this there"
        raise Problem("%s: %s" % (TITLE[app], text[:300]))
    try:
        return code, json.loads(out) if out else None
    except ValueError:
        return code, None


def sign_in(app, user, password):
    """-> token, or '' when the app does not accept them"""
    if app == "mealie":
        form = urllib.parse.urlencode({"username": user, "password": password, "remember_me": "true"}).encode()
        code, d = api(app, "", "POST", "/api/auth/token", raw=form, ctype="application/x-www-form-urlencoded", ok=None)
        if code == 423:
            raise Problem("Mealie has locked this account after too many wrong passwords.")
        return (d or {}).get("access_token", "") if code == 200 else ""
    code, d = api(app, "", "POST", "/_allauth/app/v1/auth/login",
                  {"email" if "@" in user else "username": user, "password": password}, ok=None)
    if code == 429:
        raise Problem("Tandoor is refusing sign-ins for a while after too many attempts.")
    if code == 401 and any(f.get("id") == "mfa_authenticate" for f in ((d or {}).get("data") or {}).get("flows", [])):
        raise Problem("This Tandoor account uses two-factor sign-in, which the importer does not support.")
    return ((d or {}).get("meta") or {}).get("session_token", "") if code == 200 else ""


def multipart(fields, name, data):
    b = "----mt" + secrets.token_hex(12)
    out = b""
    for k, v in fields.items():
        out += ('--%s\r\nContent-Disposition: form-data; name="%s"\r\n\r\n%s\r\n' % (b, k, v)).encode()
    kind = sniff(data)
    out += ('--%s\r\nContent-Disposition: form-data; name="%s"; filename="photo.%s"\r\nContent-Type: image/%s\r\n\r\n'
            % (b, name, "jpg" if kind == "jpeg" else kind, kind)).encode() + data + ("\r\n--%s--\r\n" % b).encode()
    return out, "multipart/form-data; boundary=" + b


def schema_org(r):
    n = r.get("nutrition") or {}
    d = {"@context": "https://schema.org", "@type": "Recipe", "name": r["name"], "description": r.get("description", ""),
         "recipeIngredient": [x for x in r["ingredients"] if not is_heading(x)],
         "recipeInstructions": [{"@type": "HowToStep", "text": x} for x in r["steps"] if not is_heading(x)]}
    if r.get("source"):
        d["url"] = r["source"]
    if r.get("servings"):
        d["recipeYield"] = r["servings"]
    if r.get("tags"):
        d["keywords"] = ", ".join(r["tags"])
    for key, field in (("prep", "prepTime"), ("cook", "cookTime")):
        if r.get(key):
            d[field] = "PT%dM" % r[key]
    if n:
        d["nutrition"] = {"@type": "NutritionInformation"}
        for key, field, unit in (("calories", "calories", "kcal"), ("protein", "proteinContent", "g"), ("carbs", "carbohydrateContent", "g"), ("fat", "fatContent", "g"), ("fiber", "fiberContent", "g")):
            if n.get(key):
                d["nutrition"][field] = "%s %s" % (n[key], unit)
    return d


def headings(lines):
    """{index among the real lines: heading in front of it}"""
    out, i, cur = {}, 0, ""
    for x in lines:
        if is_heading(x):
            cur = x[:-1].strip()
        else:
            if cur:
                out[i] = cur
            cur, i = "", i + 1
    return out


def mealie_replace(token, r, old):
    """Overwrite a recipe but keep what belongs to it: tags, categories, rating, last made, comments, meal plans.
    Mealie reads the new text into a temporary recipe first; the old one is only touched once that has worked. -> slug, warnings"""
    data = dict(schema_org(r), name="importer " + secrets.token_hex(6))
    _, tmp = api("mealie", token, "POST", "/api/recipes/create/html-or-json", {"data": json.dumps(data), "includeTags": False})
    path = "/api/recipes/" + urllib.parse.quote(tmp)
    try:
        _, new = api("mealie", token, "GET", path)
    finally:
        api("mealie", token, "DELETE", path, ok=None)
    keep = ("description", "recipeIngredient", "recipeInstructions", "nutrition", "recipeServings", "recipeYield", "recipeYieldQuantity",
            "prepTime", "performTime", "cookTime", "totalTime", "orgURL")
    patch = {k: new[k] for k in keep if k in new}
    for x in patch.get("recipeInstructions") or []:
        x.pop("id", None)
    for x in patch.get("recipeIngredient") or []:
        x.pop("referenceId", None)
    path = "/api/recipes/" + urllib.parse.quote(old["id"])
    if re.sub(r" \(\d+\)$", "", old["name"]) != r["name"]:       # "Soup (1)" is Mealie's own name for a second "Soup"
        try:
            _, d = api("mealie", token, "PATCH", path, dict(patch, name=r["name"]))
            return (d or {}).get("slug") or old["id"], []
        except Expired:
            raise
        except Problem as e:
            if "exist" not in str(e).lower():
                raise
            api("mealie", token, "PATCH", path, patch)
            return old["id"], ["it keeps the name '%s', because another recipe is called '%s'" % (old["name"], r["name"])]
    api("mealie", token, "PATCH", path, patch)
    return old["id"], []


def save_mealie(token, r, photo, old=None):
    warn = []
    if old:
        slug, warn = mealie_replace(token, r, old)
    else:
        _, slug = api("mealie", token, "POST", "/api/recipes/create/html-or-json", {"data": json.dumps(schema_org(r)), "includeTags": bool(r.get("tags"))})
    path = "/api/recipes/" + urllib.parse.quote(slug)
    hs = headings(r["steps"])
    _, d = api("mealie", token, "GET", path)
    d["recipeIngredient"] = mealie_rows(token, r["ingredients"])
    for i, t in hs.items():
        if i < len(d["recipeInstructions"]):
            d["recipeInstructions"][i]["title"] = t
    api("mealie", token, "PATCH", path, {k: d[k] for k in ("recipeIngredient", "recipeInstructions")})
    if photo:
        body, ctype = multipart({"extension": "jpg" if sniff(photo) == "jpeg" else sniff(photo)}, "image", photo)
        try:
            api("mealie", token, "PUT", path + "/image", raw=body, ctype=ctype)
        except Problem as e:
            warn.append("the photo was not saved (%s)" % e)
    _, me = api("mealie", token, "GET", "/api/users/self", ok=None)
    group = (me or {}).get("groupSlug") or "home"
    return "%s/g/%s/r/%s" % (PUBLIC["mealie"], group, slug), warn


UNITS = set("""g gr gram grams kg kilo kilos mg ml cl dl l liter liters litre litres cup cups c tbsp tbsps tbs tablespoon tablespoons tsp tsps
teaspoon teaspoons oz ounce ounces floz lb lbs pound pounds pint pints quart quarts gallon can cans tin tins jar jars bottle bottles carton cartons pack packs packet
packets package packages pkg bag bags box boxes tub tubs pot pots tube tubes sachet sachets container containers block blocks pinch pinches dash dashes handful handfuls
splash splashes drizzle drizzles squeeze drop drops knob knobs scoop scoops spoon spoons slice slices piece pieces clove cloves stick sticks stalk stalks sprig sprigs
bunch bunches head heads sheet sheets rasher rashers fillet fillets portion portions serving servings bowl bowls inch cm part parts wedge wedges cube cubes leaf leaves shot shots sprinkle sprinkles squirt squirts punnet punnets
ear ears ball balls strip strips loaf loaves x small medium large el tl prise dose dosen bund zehe zehen stück packung becher glas cucharada cucharadas cucharadita taza""".split())
COUNTED = re.compile(r"^(.+?) (sticks?|stalks?|cloves?|sprigs?|slices?|rashers?|fillets?)$", re.I)


def fix_tandoor(x):
    """Tandoor takes every word behind the amount as the unit ('2 celery stick' = 2 'celery' of 'stick') and can leave remarks in the food name"""
    food = x.get("food")
    if not isinstance(food, dict) or not food.get("name"):
        return
    unit = (x.get("unit") or {}).get("name", "") if isinstance(x.get("unit"), dict) else ""
    name, note = food["name"], []
    m = re.match(r"((?:juice|zest|zest and juice|juice and zest|rind) of)$", name, re.I)
    if m and unit:                                       # "Juice of 1 lime"
        name, x["unit"], unit = unit, None, ""
        note.append(m.group(1).lower())
    if unit and not any(u in UNITS for u in re.split(r"[/.\s]+", unit.lower()) if u):
        name, x["unit"], unit = unit + " " + name, None, ""
    m = re.match(r"^([^()]+?)\s*\(([^()]*)\)$", name)
    if m:
        name = m.group(1)
        note.append(m.group(2).strip())
    m = re.match(r"^\(([^()]*)\)\s*(\w.*)$", name)                      # "1 cup (240ml) stock"
    if m:
        name = m.group(2)
        note.append(m.group(1).strip())
    if ", " in name:
        name, _, more = name.partition(", ")
        note.insert(0, more)
    m = None if unit else COUNTED.match(name)
    if m and x.get("amount"):
        name, x["unit"] = m.group(1), {"name": m.group(2)}
    x["food"] = {"name": name[:128]}
    x["note"] = ", ".join(n for n in note + [(x.get("note") or "").strip()] if n)[:256]


def tandoor_rows(lines):
    """Lines as they stand in the editor -> ingredients for Tandoor"""
    out = []
    for ln in lines:
        x = {"food": None, "unit": None, "amount": 0, "note": "", "is_header": False, "no_amount": False, "original_text": ln[:512], "order": len(out)}
        if is_heading(ln):
            x.update(note=ln[:-1].strip()[:256], is_header=True, no_amount=True, original_text="")
        else:
            i = KITCHEN.read(ln)
            if not KITCHEN.clear(i):
                i = {"q": 0, "u": "", "f": ln, "n": ""}
            x.update(tandoor_row(i))
        out.append(x)
    return out


def tandoor_row(i):
    unit = {"name": i["u"]} if i["u"] and i["q"] else None
    if unit and KITCHEN.plurals.get(i["u"]):
        unit["plural_name"] = KITCHEN.plurals[i["u"]]
    food = {"name": i["f"][:128]}
    if KITCHEN.plural(i["f"]):
        food["plural_name"] = KITCHEN.plural(i["f"])
    return {"food": food, "unit": unit, "amount": round(i["q"], 3), "no_amount": not i["q"], "note": (i["n"] if unit or not i["u"] else " ".join([i["u"], i["n"]]).strip())[:256]}


def facts_line(desc, n):
    """Tandoor has no nutrition fields to fill in, so the facts are the last line of the description"""
    facts = ", ".join("%s %s" % (n[k], u) for k, u in (("calories", "kcal"), ("protein", "g protein"), ("carbs", "g carbs"), ("fat", "g fat"), ("fiber", "g fiber")) if n.get(k))
    return ((desc[:510 - len(facts) - 2].rstrip() + "\n" if desc else "") + facts if facts else desc)[:512]


def save_tandoor(token, r, photo, old=None):
    src = dict(schema_org(r), description="")            # Tandoor would copy a long description into the first step
    n = r.get("nutrition") or {}
    _, out = api("tandoor", token, "POST", "/api/recipe-from-source/", {"data": json.dumps(src)})
    d = (out or {}).get("recipe")
    if not d:
        raise Problem("Tandoor: %s" % ((out or {}).get("msg") or "it did not understand the recipe"))
    d["description"] = facts_line(r.get("description", ""), n)
    d["name"] = r["name"][:128]
    d["servings"], d["servings_text"] = d.get("servings") or 1, (d.get("servings_text") or "")[:32]
    for k in ("working_time", "waiting_time"):
        d[k] = d.get(k) or 0
    d["keywords"] = [{"name": t, "label": t} for t in r.get("tags") or []]
    d["source_url"] = r.get("source", "")
    hs = headings(r["steps"])
    for si, step in enumerate(d.get("steps", [])):
        if si in hs:
            step["name"] = hs[si][:128]
        step["ingredients"] = [] if si else tandoor_rows(r["ingredients"])
    if old:                                              # everything not mentioned here stays: keywords, rating, books, meal plans
        fields = ("name", "description", "steps", "servings", "servings_text", "working_time", "waiting_time", "source_url") + (("keywords",) if d["keywords"] else ())
        _, made = api("tandoor", token, "PATCH", "/api/recipe/%d/" % old["id"], {k: d[k] for k in fields})
    else:
        _, made = api("tandoor", token, "POST", "/api/recipe/", d)
    warn = []
    if photo:
        body, ctype = multipart({}, "image", photo)
        try:
            api("tandoor", token, "PUT", "/api/recipe/%d/image/" % made["id"], raw=body, ctype=ctype)
        except Problem as e:
            warn.append("the photo was not saved (%s)" % e)
    return "%s/recipe/%d" % (PUBLIC["tandoor"], made["id"]), warn


RECENT = {}                                              # (token, address) -> (time, answer): each question to Tandoor counts towards its limit


def tandoor_copies(token, url):
    now = time.time()
    for k in [k for k, v in list(RECENT.items()) if now - v[0] > 60]:
        RECENT.pop(k, None)
    if (token, url) not in RECENT:
        _, d = api("tandoor", token, "POST", "/api/recipe-from-source/", {"url": url, "data": json.dumps({"name": "x"})})
        RECENT[token, url] = now, (d or {}).get("duplicates") or []
    return RECENT[token, url][1]


def saved_copies(tokens, source):
    """Recipes that already have this source -> [{"app", "name", "id"}]. An Instagram post is known by its code: /p/CODE/, /reel/CODE/ and
    /someone/p/CODE/ are the same post."""
    out = []
    if not source:
        return out
    m = re.match(r"https?://(?:www\.)?instagram\.com/(?:[\w.]+/)?(?:reels?|p|tv)/([\w-]{5,40})", source, re.I)
    code = m.group(1) if m else ""
    same = lambda url: re.search(r"/(?:reels?|p|tv)/%s(?![\w-])" % re.escape(code), url or "")
    for app, token in tokens.items():
        try:
            if app == "mealie":
                rule = 'orgURL LIKE "%%/%s%%"' % code if code else 'orgURL = "%s"' % source.replace('"', "")
                q = urllib.parse.urlencode({"queryFilter": rule, "perPage": 50})
                _, d = api(app, token, "GET", "/api/recipes?" + q)
                found = [{"name": x["name"], "id": x["slug"]} for x in (d or {}).get("items", []) if not code or same(x.get("orgURL"))]
            else:
                found = []
                for url in dict.fromkeys([source] + ["https://www.instagram.com/%s/%s/" % (k, code) for k in ("p", "reel") if code]):
                    found += [x for x in tandoor_copies(token, url) if x["id"] not in [y["id"] for y in found]]
            out += [{"app": app, "name": x["name"], "id": x["id"]} for x in found]
        except (Expired, Busy):                          # not knowing is not the same as "you do not have it"
            raise
        except Problem:
            pass
    return out


def describe(copies):
    return ["%s (%s)" % (c["name"], TITLE[c["app"]]) for c in copies]


def split_input(text):
    """Text with several links -> one item per post, each with the caption pasted below it, if any"""
    text = (text or "").strip()
    cuts, end = [], 0
    for m in LINK.finditer(text):
        try:
            clean = post_url(m.group(0)) or m.group(0)
        except Problem:
            continue
        # A link inside a pasted caption belongs to that caption; one on its own line, or right after another link, starts a new post
        line = text[text.rfind("\n", 0, m.start()) + 1:m.start()]
        if not cuts or len(text[end:m.start()].strip()) < 80 or re.match(r"^[\s\d.)*•\-–]*$", line):
            cuts.append((m.start(), clean))
        end = m.end()
    items, seen = [], {}
    for i, (start, clean) in enumerate(cuts):
        part = text[start if i else 0:cuts[i + 1][0] if i + 1 < len(cuts) else len(text)].strip()
        key = clean.rstrip("/").rsplit("/", 1)[-1] if "/share/" not in clean else clean
        if key in seen:
            if len(part) > len(items[seen[key]]["text"]) + 80:
                items[seen[key]]["text"] = part
            continue
        seen[key] = len(items)
        items.append({"text": part, "source": clean})
    if len(items) > MAX_LINKS:
        raise Problem("That is %d links; at most %d at a time." % (len(items), MAX_LINKS))
    if len(items) == 1:
        items[0]["text"] = text
    return items or [{"text": text, "source": ""}]


def via_mealie(token, link):
    """Mealie fetches pages the way a browser does, which gets through where a plain request is turned away.
    It can only do that by creating a recipe, so that one is read and removed again. -> (caption, recipe or None, photo)"""
    _, slug = api("mealie", token, "POST", "/api/recipes/create/url", {"url": link, "includeTags": False}, timeout=120)
    path = "/api/recipes/" + urllib.parse.quote(slug)
    photo = b""
    try:
        _, d = api("mealie", token, "GET", path)
        if d.get("image"):
            code, _, data = call(LOCAL, "GET", APPS["mealie"] + "/api/media/recipes/%s/images/original.webp" % d["id"], timeout=20, limit=MAX_IMAGE)
            photo = data if code == 200 and sniff(data) else b""
    finally:
        api("mealie", token, "DELETE", path, ok=None)
    ingr = [x.get("display") or x.get("note") or "" for x in d.get("recipeIngredient") or []]
    steps = [x.get("text", "") for x in d.get("recipeInstructions") or []]
    caption = d.get("description") or ""
    if len(ingr) > 1 and steps:                          # an AI provider is set up in Mealie and has done the work already
        return caption, {"name": d.get("name", ""), "description": caption, "servings": str(d.get("recipeYield") or ""),
                         "ingredients": ingr, "steps": steps}, photo
    return caption, None, photo


def us_kitchen(r, us=True):
    """The ingredients written as amount, unit, food (note), and with us=True everything in cups, ounces and °F. Checks the servings against the calories."""
    out, unclear, total, known = [], [], 0, 0
    for ln in r["ingredients"]:
        if is_heading(ln):
            out.append(KITCHEN.words(ln) if us else ln)
            continue
        found = KITCHEN.rows(ln, us)
        if not found or not all(KITCHEN.clear(x) for x in found):
            out.append(KITCHEN.text(ln) if us else ln)
            unclear.append(ln)
            continue
        for x in found:
            total += x["kc"] or 0
            known += bool(x["kc"])
            line = KITCHEN.written(x)
            if line not in out:
                out.append(line)
    r["ingredients"] = out
    if unclear:
        r["doubts"].append("Not understood as amount, unit and food: %s." % "; ".join("'%s'" % x[:60] for x in unclear[:5]))
    if not us:
        return
    r["steps"] = [KITCHEN.text(x) for x in r["steps"]]
    r["description"] = "\n".join(KITCHEN.text(x) for x in r["description"].split("\n"))
    r["name"] = re.sub(r"\byoghurt", lambda m: "Yogurt" if m[0][0] == "Y" else "yogurt", r["name"], flags=re.I)
    try:
        stated = float(r["nutrition"].get("calories") or 0)
    except ValueError:
        stated = 0
    if stated < 20 or known < 3:
        return
    n = re.match(r"\d+", r["servings"])
    portions = total / stated
    if not n:
        guess = max(1, round(portions))
        r["servings"] = "%d servings" % guess if guess > 1 else "1 serving"
        if guess > 1:
            r["description"] = (r["description"] + "\n" if r["description"] else "") + "About %d servings, estimated from the calories." % guess
            r["doubts"].append("The caption does not say how many servings this makes. %d is an estimate from the calories." % guess)
    elif int(n[0]) > 1 and 0.6 < portions < 1.5:
        r["doubts"].append("%g calories look like those of the whole recipe, not of one of %s servings." % (stated, n[0]))
    elif not 0.5 < portions / int(n[0]) < 2:
        r["doubts"].append("Calories and servings do not fit together: %g calories, %s servings, but the ingredients add up to about %d calories." % (stated, n[0], round(total, -1)))


def read_input(text, tokens, us=True):
    """Whatever was pasted (a link, a caption, or both) -> recipe for the editor, photo bytes"""
    text = (text or "").strip()
    if not text:
        raise Problem("Paste a link or a caption first.")
    m = LINK.search(text)
    rest = (text[:m.start()] + text[m.end():]).strip() if m else text
    source, photo, note, ready, photo_url = "", b"", "", None, ""
    if m:
        try:
            source, caption, photo_url = fetch_post(m.group(0))
        except Problem as e:
            if not rest and not LINK.fullmatch(text):
                raise
            source, caption = "", ""
            note = str(e)
            source = post_url(m.group(0)) or m.group(0)
        photo = fetch_photo(photo_url)
        if len(rest) < 80 and not caption and tokens.get("mealie"):
            try:
                caption, ready, photo = via_mealie(tokens["mealie"], source)
            except Expired:
                raise
            except Problem:
                pass                                     # its answer is only "something went wrong"
        if len(rest) < 80:
            rest = caption
        if not rest and not ready:
            raise Problem("Instagram did not give out the caption for this link%s. Copy the caption from the post and paste it below the link." % (" (%s)" % note.rstrip(".") if note else ""))
    r = parse_caption(rest)
    if ready:
        r.update(ready, leftover=[], extra=[], doubts=[])
    us_kitchen(r, us)
    r["source"], r["image"] = source, photo_url if photo else ""
    if r["author"] and "@" + r["author"] not in r["description"]:
        r["description"] = (r["description"] + "\n" if r["description"] else "") + "By @%s on Instagram." % r["author"]
    return r, photo


def check_recipe(r):
    """What the page or the editor sent back, reduced to what is expected"""
    def text(k, n):
        return tidy(str(r.get(k) or ""))[:n]

    def rows(k):
        v = r.get(k) or []
        v = v.split("\n") if isinstance(v, str) else v
        return [x for x in (tidy(str(i)).replace("\n", " ") for i in v[:400]) if x]
    out = {"name": text("name", 250), "description": text("description", 5000), "servings": text("servings", 100), "source": text("source", 500),
           "ingredients": rows("ingredients"), "steps": rows("steps"), "tags": [t[:60] for t in rows("tags")][:30],
           "nutrition": {}, "prep": 0, "cook": 0}
    if out["source"] and not re.match(r"https?://\S+$", out["source"]):
        out["source"] = ""
    for k in ("calories", "protein", "carbs", "fat", "fiber"):
        m = re.search(r"\d+(?:\.\d+)?", str((r.get("nutrition") or {}).get(k) or "").replace(",", ""))
        if m:
            out["nutrition"][k] = m.group(0)
    for k in ("prep", "cook"):
        m = re.search(r"\d{1,4}", str(r.get(k) or ""))
        out[k] = int(m.group(0)) if m else 0
    bad = problems(out)
    if bad:
        raise Problem(" ".join(bad).replace("found", "entered"))
    return out


SAVE = {"mealie": save_mealie, "tandoor": save_tandoor}


def save_all(tokens, targets, r, photo, replace=False):
    """One app failing does not stop the other. replace: overwrite the recipe that has the same source. -> list of results"""
    out = []
    for app in targets:
        res = {"app": app, "title": TITLE[app]}
        try:
            if app not in tokens:
                raise Problem("Not signed in to %s." % TITLE[app])
            RECENT.clear()
            old = saved_copies({app: tokens[app]}, r["source"]) if replace else []
            res["url"], res["warnings"] = SAVE[app](tokens[app], r, photo, old[0] if old else None)
            res["replaced"] = bool(old)
            RECENT.clear()
            if len(old) > 1:
                res["warnings"].append("there are %d copies from this link; only '%s' was replaced" % (len(old), old[0]["name"]))
        except Expired as e:
            res.update(error=str(e), expired=True)
        except Problem as e:
            res["error"] = str(e)
        out.append(res)
    return out


# ---------------------------------------------------------------------------
# KITCHEN  (an ingredient line -> amount, unit, food and note; metric -> US measures; British -> US names)
# Rules only, no network. Kept in one function, so its many short names stay out of the rest of the program.
# ---------------------------------------------------------------------------
def make_kitchen():
    FR = {c: unicodedata.numeric(c) for c in '¼½¾⅐⅑⅒⅓⅔⅕⅖⅗⅘⅙⅚⅛⅜⅝⅞'}
    N = '(?:\\d+\\s+\\d+\\s*[/⁄]\\s*\\d+|\\d+\\s*[/⁄]\\s*\\d+|\\d*\\s?[%s]|\\d+(?:[.,]\\d+)?)' % ''.join(FR)
    UN = {
        'g': 'g gr gram grams grammes', 'kg': 'kg kilo kilos kilogram kilograms', 'ml': 'ml milliliter milliliters millilitre millilitres',
        'l': 'l litre litres liter liters', 'tsp': 'tsp tsps teaspoon teaspoons', 'tbsp': 'tbsp tbsps tbs tablespoon tablespoons', 'cup': 'cup cups',
        'oz': 'oz ounce ounces', 'lb': 'lb lbs pound pounds', 'tin': 'tin tins', 'can': 'can cans', 'jar': 'jar jars',
        'packet': 'packet packets pack packs sachet sachets pkt', 'scoop': 'scoop scoops', 'handful': 'handful handfuls', 'slice': 'slice slices',
        'sheet': 'sheet sheets', 'clove': 'clove cloves', 'stalk': 'stalk stalks stick sticks', 'sprig': 'sprig sprigs', 'pinch': 'pinch pinches',
        'dash': 'dash dashes', 'splash': 'splash splashes', 'squeeze': 'squeeze squeezes', 'drizzle': 'drizzle drizzles', 'head': 'head heads',
        'block': 'block blocks', 'container': 'container containers tub tubs', 'bag': 'bag bags', 'shot': 'shot shots', 'strip': 'strip strips',
        'piece': 'piece pieces', 'serving': 'serving servings', 'drop': 'drop drops', 'cube': 'cube cubes', 'fillet': 'fillet fillets',
        'bunch': 'bunch bunches', 'rasher': 'rasher rashers', 'spray': 'spray sprays', 'sprinkle': 'sprinkle sprinkles', 'squirt': 'squirt squirts',}
    UK = {w: k for k, v in UN.items() for w in v.split()}
    SIZE = '(?:extra[- ]large|large|medium(?:[- ]sized)?|small|big|heaped|heaping|level|generous|standard|tiny|good|thin|thick|whole)'
    VAGUE = re.compile('^(?:(?:just )?(?:an? )?(?:very |generous |small |light |tiny |big |large |healthy |good |quick |little |couple of |few )*(?:pinch|dash|splash|squeeze|drizzle|sprinkle|touch|handful|squirt|spray|sprays|bit|amount|drop|half a squeeze|few|spoonful|another sprinkle|plenty)\\b|to taste|as desired|as needed|to (?:top|garnish|serve|finish|season)|for (?:topping|serving|garnish|dusting)|optional|of (?:your )?cho|juice (?:of|from)|zest of|your|(?:a )?half|another|on top|plenty|some|enough)', re.I)

    def num(s):
        s = s.strip()
        m = re.match('(\\d+)\\s+(\\d+)\\s*[/⁄]\\s*(\\d+)$', s)
        if m:
            return int(m[1]) + int(m[2]) / int(m[3])
        m = re.match('(\\d+)\\s*[/⁄]\\s*(\\d+)$', s)
        if m:
            return int(m[1]) / int(m[2])
        if s[-1] in FR:
            return int(s[:-1].strip() or 0) + FR[s[-1]]
        return float(s.replace(',', '.'))

    def sing(w):
        X = {'leaves': 'leaf', 'potatoes': 'potato', 'tomatoes': 'tomato', 'cookies': 'cookie', 'berries': 'berry', 'halves': 'half', 'loaves': 'loaf'}
        if w in X:
            return X[w]
        if len(w) <= 3 or not w.endswith('s') or w.endswith(('ss', 'us', 'is')):
            return w
        if w.endswith('ies'):
            return w[:-3] + 'y'
        if w.endswith(('ches', 'shes', 'xes')):
            return w[:-2]
        return w[:-1]

    def words(s):
        return [sing(w) for w in re.findall('[a-z]+', unicodedata.normalize('NFKD', s.lower()))]

    def paren(s):
        """take out (...) incl. nested -> rest, [inside]"""
        out, ins, d, cur = ([], [], 0, '')
        for c in s:
            if c == '(':
                if d:
                    cur += c
                d += 1
            elif c == ')':
                if d:
                    d -= 1
                if d:
                    cur += c
                elif cur:
                    ins.append(cur.strip())
                    cur = ''
                    out.append(' ')
            elif d:
                cur += c
            else:
                out.append(c)
        if cur:
            ins.append(cur.strip())
        return (re.sub('\\s+([,;])', '\\1', ' '.join(''.join(out).split())), ins)
    AMT = re.compile('^(?:~|approx\\.?|about|around|roughly)?\\s*(%s)(?:\\s*(?:-|–|to)\\s*(%s))?\\s*(?:x\\s+(?=\\d))?' % (N, N), re.I)

    def lead(s):
        """leading amount and unit -> qty, hi, unit, sizes, rest | None"""
        m = AMT.match(s)
        if not m or re.match('\\s*%', s[m.end():]) or re.match('-(?:cal|ingredient|minute)', s[m.end():], re.I):
            return None
        q, hi, rest = (num(m[1]), num(m[2]) if m[2] else None, s[m.end():].strip())
        size = []
        while True:
            k = re.match(SIZE + '\\b[- ]*', rest, re.I)
            if not k or not rest[k.end():].strip():
                break
            w = rest[:k.end()].strip().lower()
            if w != 'whole':
                size.append(w)
            rest = rest[k.end():].strip()
        unit = ''
        k = re.match('([A-Za-z]+)\\.?(?=\\s|$|/|,)', rest)
        if k and k[1].lower() in UK and (not re.match('\\s*of\\s*$', rest[k.end():])):
            unit = UK[k[1].lower()]
            rest = rest[k.end():]
            k = re.match('/([A-Za-z]+)\\b', rest)
            if k and k[1].lower() in UK:
                rest = rest[k.end():]
            rest = re.sub('^\\s*of\\b\\s*', '', rest).strip()
            k = re.match(SIZE + '\\s+(?=\\w)', rest, re.I)
            while k:
                if k[0].strip().lower() != 'whole':
                    size.append(k[0].strip().lower())
                rest = rest[k.end():]
                k = re.match(SIZE + '\\s+(?=\\w)', rest, re.I)
        return (q, hi, unit, size, rest.strip())

    def split(line):
        src = ' '.join(line.replace('⁄', '/').split())
        opt = False
        src = re.sub('^(?:(\\d+)\\s*(?:x|×)\\s*)?(\\d+(?:\\.\\d+)?\\s?-?(?:g|ml|oz|ounce))\\s+(tin|can|jar|packet|pack|container|tub|block|bag)s?\\s+(?:of\\s+)?(?=\\w)([^(]+)', lambda k: '%s %s %s (%s) ' % (k[1] or 1, k[3], k[4].strip(), k[2]), src, flags=re.I).strip()
        m = re.match('optional\\s*[:\\-–—]?\\s*', src, re.I)
        if m and len(src) > m.end() + 2 and (not src.lower().startswith('optional (')):
            src = src[m.end():]
            opt = True
        src = re.sub('^((?:%s)\\s*(?:g|kg|ml|l|oz|lbs?|cups?|tbsp|tsp))\\s*/\\s*((?:%s)\\s*(?:g|kg|ml|l|fl oz|oz|lbs?|cups?|tbsp|tsp))\\s+([a-zA-Z][^(]*)' % (N, N), lambda k: '%s %s (%s) ' % (k[1], k[3].strip(), k[2]), src, flags=re.I).strip()
        s, ins = paren(src)
        notes = []
        m = re.match('^(.+?)\\s+(?:—|–|-)\\s+(.+)$', s) or re.match('^(.+?)\\s*(?:—)\\s*(.+)$', s)
        name = after = ''
        L = lead(s)
        if m and (not L):
            name, after = (m[1].strip(), m[2].strip(' .'))
            L = lead(after)
            if L:
                rest = L[4]
            else:
                v = re.match('^(?:(?:an? )?(?:small |tiny |light )?)(pinch|dash|splash|squeeze|drizzle|handful)$', after, re.I)
                return fin(0, None, '', [], name, [after] + ins, opt, src)
            q, hi, u, size = L[:4]
            if rest and set(words(rest)) <= set(words(name)):
                rest = ''
            return fin(q, hi, u, size, name, ([rest] if rest else []) + ins, opt, src)
        if L:
            q, hi, u, size, rest = L
            k = re.match('^(.+?)\\s+(?:—|–|-)\\s+(.+)$', rest)
            if k:
                rest = k[1]
                notes.append(k[2])
            return fin(q, hi, u, size, rest, notes + ins, opt, src)
        m = re.match('^(?:an?\\s+)?((?:small|big|large|generous|good|light|tiny)\\s+)?(pinch|dash|splash|squeeze|handful|drizzle|spray|sprinkle|knob)\\s+of\\s+(.+)$', s, re.I) or re.match('^()(pinch|dash)\\s+(.+)$', s, re.I)
        if m:
            return fin(0, None, '', [], m[3], [((m[1] or '') + m[2]).strip().lower()] + ins, opt, src)
        m = re.match('^(half|quarter)\\s+(?:an?\\s+|of\\s+an?\\s+)(.+)$', s, re.I)
        if m:
            return fin(0.5 if m[1].lower() == 'half' else 0.25, None, '', [], m[2], ins, opt, src)
        return fin(0, None, '', [], s, ins, opt, src)
    LOOSE = re.compile('^(?:an?\\s+)?((?:(?:very|tiny|small|little|light|big|large|generous|good|healthy|quick)\\s+)*)(pinch|dash|splash|squeeze|drizzle|handful|sprinkle|squirt)\\b(?! of\\b)[\\s/]*', re.I)

    def loose(x):
        """'salt (a small pinch)' has an amount as well: 1 pinch"""
        if x['q'] or x['u']:
            return x
        parts = re.split(',\\s*(?![^()]*\\))', x['n'])
        for k, p in enumerate(parts):
            m = LOOSE.match(p)
            if m and (not re.search('spray', x['f'])):
                left = ' '.join((t for t in ((m[1] or '').strip().lower(), p[m.end():].strip()) if t))
                parts[k:k + 1] = [left] if left else []
                x.update(q=1.0, u=m[2].lower(), n=', '.join(parts))
                break
        else:
            m = re.match('^(lemon|lime|orange) zest$', x['f'], re.I)
            z = re.match('^(?:zest )?(?:from|of) (%s)(?: an?)? (?:lemon|lime|orange)s?\\b,?\\s*' % N, x['n'], re.I)
            if m and z:
                x.update(q=num(z[1]), f=m[1].lower(), n=', '.join((t for t in ('zest of', x['n'][z.end():]) if t)))
        return x

    def fin(q, hi, u, size, food, notes, opt, src):
        food = food.strip(' ,;.:')
        pre = []
        m = re.match('^(juice(?: and zest)?|zest(?: and juice)?) of (?:%s |an? )?(.+)$' % N, food, re.I)
        if m:
            k = re.match('^juice[^\\d%s]*of (%s)' % (''.join(FR), N), food, re.I)
            if not q and k:
                q = num(k[1])
            pre.append(m[1].lower() + ' of')
            food = m[2]
        w = food.split()
        if q and len(w) > 1 and (not u):
            a = sing(w[0].lower())
            r = words(' '.join(w[1:]))
            if a in r and w[0][0].islower() and (w[1][0].isupper() or len(r) == 1):
                food = ' '.join(w[1:])
        if u and q and (len(w) > 1) and (UK.get(w[-1].lower()) == u):
            food = ' '.join(w[:-1])
        k = re.match(SIZE + '\\s+(?=\\w)', food, re.I)
        while k and k[0].strip().lower() not in ('whole',) and food[k.end():]:
            size = size + [k[0].strip().lower()] if k[0].strip().lower() not in size else size
            food = food[k.end():]
            k = re.match(SIZE + '\\s+(?=\\w)', food, re.I)
        m = re.match('^((?:raw |lean )?(?:boneless|skinless)(?:(?:\\s*,\\s*|\\s+(?:and |& )?)(?:boneless|skinless))*)\\s*,?\\s+(?=\\w)', food, re.I)
        if m:
            pre.append(re.sub('\\s*,\\s*', ' and ', m[1].lower()))
            food = food[m.end():]
        if ', ' in food:
            food, _, x = food.partition(', ')
            pre.append(x)
        m = re.match('^(.*\\w)\\s+(to taste|to garnish|to serve|to top|for serving|for topping|as needed|plus extra.*)$', food, re.I)
        if m:
            food = m[1]
            pre.append(m[2].lower())
        fw = set(words(food))
        n = []
        for x in size:
            n.append(x)
        if hi:
            n.append('%g-%g' % (q, hi))
        for x in pre + notes:
            x = re.sub('(?:^|(?<=, ))/ ?(?=\\S)', '', x.strip(' ,;.')).strip(' /')
            if not x:
                continue
            parts = [p.strip() for p in x.split(';')]
            for p in parts:
                p = re.sub('^(?:approx\\.?|about|~)\\s*', lambda k: '~' if re.match('\\s*\\d|\\s*[½¼¾⅓⅔]', p[k.end():]) else k[0], p, flags=re.I).replace('~ ', '~')
                if words(p) and set(words(p)) <= fw and (not re.search('\\d', p)):
                    continue
                if p.lower() in (y.lower() for y in n):
                    continue
                n.append(p)
        if opt and (not any(('optional' in x.lower() for x in n))):
            n.append('optional')
        return {'q': round(q or 0, 3), 'u': u, 'f': food.strip(' ,;'), 'n': ', '.join(n)}
    PREP = '(?:(?:finely|freshly|thinly|roughly|coarsely|pre-?|un)?-?\\s*(?:diced|grated|chopped|shredded|sliced|cooked|uncooked|mashed|melted|crumbled|crushed|minced|peeled|drained|roasted|toasted|scrambled|shaved|desiccated|boiled|baked|packed|raw|fresh|ripe|dry|dried|defrosted|unsweetened|warm|hot|boiling|softened|cold|soaked|pitted|deveined)|very|hard-boiled|finely|whole|natural|plain|pure|generous)'
    KEEP = ('hot sauce', 'dried mixed herbs', 'crushed tomatoes', 'chopped tomatoes', 'desiccated coconut', 'sun-dried', 'sundried', 'sun dried', 'ground', 'dry roasted', 'crushed red', 'whole wheat', 'fresh lemon', 'wholegrain', 'dried cranberries', 'raw honey', 'dried parsley', 'mixed dried')

    def lists(line):
        """'Salt, pepper & garlic — to taste' / 'Seasonings — Salt, pepper, paprika (to taste)' -> one line each"""
        s = ' '.join(line.split())
        e = re.match('^(.{1,20}?)\\s+(?:each)(?:\\s+of)?\\s*:?\\s+(.+)$', s, re.I)
        if e and re.match('^[\\d½¼¾⅓⅔⅛]|^(?:a )?(?:pinch|dash)\\b', e[1], re.I) and ('(' not in s):
            parts = [x for x in re.split('\\s*,\\s*(?:and |& )?|\\s+(?:&|\\+|and)\\s+', e[2]) if x]
            if len(parts) > 1:
                return ['%s %s' % (e[1], x) for x in parts]
        m = re.match('^(?:optional )?(?:seasonings?|spices|toppings?)(?:\\s*\\(.*?\\))?\\s*(?:—|–|-|:)\\s*(.+)$', s, re.I)
        body, tail = (s, '')
        if m:
            body = m[1]
        elif re.match('^\\d|^[½¼¾⅓⅔⅛]', s):
            return [line]
        p = re.search('\\(([^()]*)\\)\\s*$', body)
        par = ''
        if p:
            par = p[1]
            body = body[:p.start()].strip()
        k = re.match('^(.*?)\\s*(?:—|–| - |,|:)?\\s*\\b(to taste.*|optional.*|to season.*|for seasoning.*|to garnish|to serve)$', body, re.I)
        if k:
            body, tail = (k[1], k[2])
        body = re.sub('\\s*(?:—|–|:)\\s*$', '', body).strip(' ,')
        body = re.sub(',?\\s*\\betc\\.?$', '', body)
        parts = [x.strip() for x in re.split('\\s*,\\s*(?:and |& |plus )?|\\s+(?:&|\\+|and)\\s+', body) if x.strip()]
        spice = 'salt|pepper|paprika|garlic|oregano|cumin|herbs|thyme|chilli|chili|onion powder|cinnamon|seasoning|vanilla|sweetener|flakes'
        if len(parts) > 1 and all((re.search(spice, x, re.I) and len(x.split()) <= 4 for x in parts)):
            return [x + ' — ' + (', '.join((y for y in [tail, par] if y)) or 'to taste') for x in parts]
        if m and len(parts) == 1 and re.search(spice, parts[0], re.I):
            return [parts[0] + ' — ' + (', '.join((y for y in [tail, par] if y)) or 'to taste')]
        return [line]

    def food(s):
        """split() result -> preparation words moved from the food to the note"""
        f = s['f'].lower().replace('’', "'")
        pre = []
        f = f.replace('yoghurt', 'yogurt').replace('fibre', 'fiber')
        f = re.sub('^(?:optional|extra) (?=\\w)', '', f)
        while True:
            if any((f.startswith(k) for k in KEEP)):
                break
            m = re.match(PREP + '(?:,)?(?:\\s+and)?\\s+(?=\\w)', f)
            if not m:
                break
            pre.append(m[0].strip(' ,'))
            f = f[m.end():]
        return (f.strip(), pre)
    NAMES = {
        'celery stick': 'celery', 'celery sticks': 'celery', 'spg seasoning': 'SPG seasoning', 'unflavoured yogurt': 'yogurt', 'unflavored yogurt': 'yogurt',
        'chocolate': 'dark chocolate', 'vanilla or greek high-protein yogurt': 'high-protein greek yogurt', 'chicken thigh': 'chicken thighs',
        'honey or sugar free maple syrup': 'honey or maple syrup', 'maple syrup or honey': 'honey or maple syrup', 'butternut squash': 'butternut squash',
        'or soy yogurt': 'yogurt', 'frozen southern-style hash browns': 'southern-style frozen hash browns', 'stevia or sweetener': 'stevia',
        'granulated sugar or zero-cal sweetener': 'sugar', 'tangerine': 'tangerine', 'apples': 'apple', 'bananas': 'banana', 'egg': 'egg', 'eggs': 'egg',
        'cucumbers': 'cucumber', 'carrots': 'carrot', 'onions': 'onion', 'lemons': 'lemon', 'limes': 'lime', 'oranges': 'orange', 'tangerines': 'tangerine',
        'dates': 'dates', 'date': 'dates', 'potatoes': 'potato', 'sweet potatoes': 'sweet potato', 'pecans': 'pecans', 'pecan': 'pecans', 'tomatoes': 'tomato',
        'red onions': 'red onion', 'figs': 'figs', 'all purpose flour': 'all-purpose flour', 'plain flour': 'all-purpose flour', 'flour': 'all-purpose flour',
        'self raising flour': 'self-rising flour', 'self-raising flour': 'self-rising flour', 'courgette': 'zucchini', 'courgettes': 'zucchini',
        'aubergine': 'eggplant', 'eggplant/aubergine': 'eggplant', 'rocket': 'arugula', 'coriander': 'cilantro', 'prawns': 'shrimp', 'swede': 'rutabaga',
        'spring onion': 'green onion', 'spring onions': 'green onion', 'green onions': 'green onion', 'spring onions / green onions': 'green onion',
        'spring onions/green onions': 'green onion', 'capsicum': 'bell pepper', 'peppers': 'bell pepper', 'pepper/ capsicums': 'bell pepper',
        'mixed peppers': 'bell pepper', 'red pepper': 'red bell pepper', 'red peppers': 'red bell pepper', 'red bell peppers': 'red bell pepper',
        'green pepper': 'green bell pepper', 'pepper': 'black pepper', 'ground pepper': 'black pepper', 'cayenne': 'cayenne pepper',
        'ground cinnamon': 'cinnamon', 'ground cumin': 'cumin', 'ground ginger': 'ground ginger', 'turmeric powder': 'turmeric', 'paprika powder': 'paprika',
        'chilli powder': 'chili powder', 'chilli flakes': 'red pepper flakes', 'chili flakes': 'red pepper flakes', 'chilli': 'chili pepper',
        'chilli oil': 'chili oil', 'chili crisp oil': 'chili crisp', 'chilli flakes or cayenne': 'red pepper flakes or cayenne', 'chilli sauce': 'chili sauce',
        'garlic clove': 'garlic', 'garlic cloves': 'garlic', 'lazy garlic': 'minced garlic', 'easy garlic': 'minced garlic',
        'garlic granules': 'granulated garlic', 'corn kernels': 'corn', 'sweetcorn': 'corn', 'cornflour': 'cornstarch',
        'potato starch or cornflour / cornstarch': 'potato starch or cornstarch', 'icing sugar': 'powdered sugar', 'powdered gelatine': 'gelatin powder',
        'digestives or nice biscuits': 'digestive biscuits or graham crackers', 'mixed herbs': 'dried mixed herbs', 'mixed dried herbs': 'dried mixed herbs',
        'baby tomatoes': 'cherry tomatoes', 'cherry tomato': 'cherry tomatoes', 'sundried tomatoes': 'sun-dried tomatoes',
        'sun dried tomatoes': 'sun-dried tomatoes', 'chopped tomatoes': 'diced tomatoes',
        'italian crushed tomatoes with herbs': 'canned crushed tomatoes with herbs', 'passata': 'tomato passata', 'passata / tomato sauce': 'tomato passata',
        'tomato pasta sauce': 'marinara sauce', 'reduced salt tomato sauce': 'low-sodium tomato sauce', 'parm': 'parmesan', 'parmesan cheese': 'parmesan',
        'parmigiano reggiano': 'parmesan', 'mozzarella cheese': 'mozzarella', 'feta cheese': 'feta', 'feta/cheese': 'feta', 'cheddar cheese': 'cheddar',
        'sharp cheddar cheese': 'sharp cheddar', 'camembert': 'camembert', 'dill pickles': 'dill pickles', 'gherkins': 'pickles',
        'gherkins/pickles': 'pickles', 'pickle juice': 'pickle brine', 'vanilla': 'vanilla extract', 'vanilla essence': 'vanilla extract',
        'cocoa powder': 'unsweetened cocoa powder', 'baking cocoa': 'unsweetened cocoa powder', 'cocoa or cacao powder': 'unsweetened cocoa powder',
        'cacao powder': 'cacao powder', 'baking chocolate/cocoa': 'baking chocolate', 'milled chia seeds': 'chia seeds', 'ground flax': 'ground flaxseed',
        'flaxseed': 'ground flaxseed', 'porridge oats': 'rolled oats', 'oats': 'rolled oats', 'rolled or instant oats': 'rolled or instant oats',
        'choc chips': 'chocolate chips', 'choc baking chips': 'chocolate chips', 'sugar free choc chips': 'sugar-free chocolate chips',
        'sugar free chocolate chips': 'sugar-free chocolate chips', 'dark chocolate bits': 'dark chocolate chips',
        'semi sweet chocolate chips': 'semisweet chocolate chips', 'low sugar milk chocolate chips': 'low-sugar milk chocolate chips',
        'choc protein powder': 'chocolate protein powder', 'chocolate whey protein powder': 'chocolate protein powder',
        'vanilla whey protein powder': 'vanilla protein powder', 'whey protein': 'whey protein powder', 'or vanilla greek yogurt': 'greek yogurt',
        'pbfit powder': 'peanut butter powder', 'powdered peanut butter': 'peanut butter powder', 'smooth peanut butter': 'peanut butter',
        'creamy peanut butter': 'peanut butter', 'almonds': 'almonds', 'almond': 'almonds', 'tortilla wrap': 'tortilla', 'tortilla wraps': 'tortilla',
        'wrap': 'tortilla', 'wraps': 'tortilla', 'mini wrap': 'mini tortilla', 'low cal tortilla': 'low-calorie tortilla',
        'low-carb tortillas': 'low-carb tortilla', 'wrap/flatbread or pita': 'tortilla or flatbread', 'rice paper sheets': 'rice paper',
        'rice paper roll': 'rice paper', 'egg whites': 'egg whites', 'egg white': 'egg whites', 'liquid egg whites': 'liquid egg whites',
        'stevia sweetener': 'stevia', 'stevia drops': 'liquid stevia', 'monkfruit sweetener': 'monk fruit sweetener',
        'powdered monk fruit sweetener': 'powdered monk fruit sweetener', 'powdered monkfruit sweetener': 'powdered monk fruit sweetener',
        'powdered monk fruit blend': 'powdered monk fruit sweetener', 'monk fruit drops': 'liquid monk fruit sweetener', 'allulose sweetener': 'allulose',
        'granular sweetener': 'sweetener', 'zero cal sweetener': 'sweetener', '0-cal sweetener': 'sweetener', 'sweetener of choice': 'sweetener',
        'sweetener sprinkle': 'sweetener', 'liquid or powdered sweetener': 'sweetener', 'sugar free maple syrup': 'sugar-free maple syrup',
        'zero sugar maple syrup': 'sugar-free maple syrup', 'zero-calorie maple syrup': 'sugar-free maple syrup',
        'sugar free caramel topping': 'sugar-free caramel sauce', 'sugar-free caramel topping': 'sugar-free caramel sauce',
        'sugar free jelly powder': 'sugar-free Jell-O mix', 'sugar-free jelly/jello gelatin': 'sugar-free Jell-O mix', 'oil spray': 'cooking spray',
        'spray oil': 'cooking spray', '0-calorie cooking spray': 'cooking spray', 'zero-calorie cooking spray': 'cooking spray',
        'virgin olive oil': 'extra-virgin olive oil', 'oil': 'cooking oil', 'light mayonnaise': 'light mayo', 'low fat mayo': 'light mayo',
        'wholegrain mustard': 'whole-grain mustard', 'light soy sauce': 'soy sauce', 'veggie bouillon seasoning': 'vegetable bouillon powder',
        'stock': 'chicken or vegetable stock', 'broth': 'chicken or vegetable broth', 'bacon medallions': 'canadian bacon',
        'bacon medallions / canadian bacon': 'canadian bacon', 'bacon medallion': 'canadian bacon', 'ham/pepperoni': 'ham or pepperoni', 'lean ham': 'ham',
        'chicken breasts': 'chicken breast', 'skinless chicken breast': 'chicken breast', 'chicken': 'chicken breast', 'chicken chunks': 'chicken breast',
        'ground chicken breast': 'ground chicken', 'lean chicken breast mince / ground chicken': 'ground chicken', '5% beef mince': 'lean ground beef',
        '5% lean beef mince': 'lean ground beef', '5% lean cooked mince': 'lean ground beef',
        '95% lean ground beef mince / approx. 1.3 lb': 'lean ground beef', 'extra-lean ground beef': 'lean ground beef', 'lean ground turkey': 'ground turkey',
        'lamb or beef mince': 'ground lamb or beef', 'salmon fillet': 'salmon', 'salmon fillets': 'salmon', 'salmon filet': 'salmon',
        'prosciutto crudo': 'prosciutto', 'crab meat': 'crab meat', 'pepperoni slices': 'pepperoni', 'tuna': 'tuna', 'tuna in spring water': 'tuna',
        'tuna in spring water/own juice': 'tuna', 'tuna in springwater': 'tuna', 'tuna in water': 'tuna', 'risoni / orzo': 'orzo', 'orzo pasta': 'orzo',
        'macaroni pasta': 'macaroni', 'protein pasta elbows': 'protein elbow pasta', 'pasta of choice': 'pasta', 'bowtie pasta': 'bow-tie pasta',
        'potato gnocchi': 'gnocchi', 'sourdough bread': 'sourdough bread', 'chicken stock & gravy': 'chicken gravy',
        'berries + sugar free maple syrup': 'berries and sugar-free maple syrup', 'arboria rice': 'arborio rice', 'date': 'dates',
        'head of cabbage': 'cabbage', 'head of cauliflower': 'cauliflower', 'broccoli florets': 'broccoli', 'basil leaves': 'basil',
        'desiccated coconut': 'shredded coconut', 'coconut': 'shredded coconut', 'coconut shavings': 'shredded coconut', 'shelled walnuts': 'walnuts',
        'mini round potatoes': 'baby potatoes', 'runner beans': 'green beans', 'canned peaches or fresh peaches': 'canned peaches',
        'plum tomatoes': 'plum tomatoes', 'cherry or plum tomatoes': 'cherry tomatoes', 'plum or cherry tomatoes': 'cherry tomatoes',
        'biscoff biscuit': 'Biscoff cookie', 'biscoff spread': 'Biscoff spread', 'caster sugar': 'sugar', 'single cream': 'light cream',
        'light coconut milk': 'light coconut milk', 'lite coconut milk': 'light coconut milk', 'semi-skimmed milk': '2% milk', 'light milk': 'low-fat milk',
        'light skim milk': 'skim milk', 'milk of choice': 'milk', 'full-fat almond milk': 'almond milk', 'touch of salt': 'salt',
        'flaky salt': 'flaky sea salt', 'fleur de sel / fancy salt / rock salt lol': 'flaky sea salt', 'pink salt': 'salt', 'pink himalayan salt': 'salt',
        'coffee': 'coffee', 'coffee powder': 'instant coffee', 'instant espresso': 'instant espresso powder', 'seasoning of choice': 'seasoning of choice',
        'seasonings of choice': 'seasoning of choice', 'seasonings': 'seasoning of choice', "seasoning's of your choice": 'seasoning of choice',
        'any seasonings you want': 'seasoning of choice', 'spices': 'seasoning of choice', 'spices of choice': 'seasoning of choice',
        'topping of choice': 'topping of choice', 'toppings': 'topping of choice', 'fruit of choice': 'fruit of choice', 'berry of choice': 'berries',
        'fruit or berries of choice': 'fruit of choice', 'sauce': '', 'dash ground cinnamon': 'cinnamon', 'bbq seasoning packet': 'BBQ seasoning',
        'bbq seasoning': 'BBQ seasoning', 'bbq sauce': 'BBQ sauce', 'fajita seasoning packet': 'fajita seasoning',
        'peri-peri seasoning packet': 'peri-peri seasoning', 'taco recipe base seasoning': 'taco seasoning', 'ice': 'ice cubes',
        'squeeze of lemon': 'lemon juice', 'fresh lemon': 'lemon juice', 'tabasco': 'hot sauce', 'the special burger sauce': 'burger sauce',
        'butternut squash': 'butternut squash', 'canned pumpkin puree': 'pumpkin puree', 'canned pumpkin': 'pumpkin puree', 'pumpkin purée': 'pumpkin puree',
        'strawberries & mini dark chocolate chips': 'strawberries and mini dark chocolate chips', 'rapeseed oil': 'canola oil',
        'salad greens / lettuce': 'salad greens', 'black/white sesame seeds': 'sesame seeds', 'sesame seed': 'sesame seeds', 'cheese slice': 'cheese',
        'reduced fat american plastic cheese': 'reduced-fat american cheese', 'eat lean shredded cheese': 'low-fat shredded cheese',
        'light cheese': 'light shredded cheese', 'low fat grated cheese': 'low-fat shredded cheese', 'reduced-fat cheese': 'reduced-fat shredded cheese',
        'light shredded cheddar': 'light cheddar', 'reduced-fat sharp cheddar cheese': 'reduced-fat sharp cheddar',
        'reduced-fat extra mature / extra sharp cheddar': 'reduced-fat sharp cheddar', 'reduced-fat mozzarella cheese': 'light mozzarella',
        'low fat mozzarella': 'light mozzarella', 'low-moisture light mozzarella': 'light mozzarella', 'fat-free mozzarella': 'fat-free mozzarella',
        'dark chocolate / 70%+': 'dark chocolate', '70%+ dark chocolate': 'dark chocolate', 'milk/dark chocolate': 'dark or milk chocolate',
        'applesauce': 'unsweetened applesauce', 'green grapes': 'grapes', 'whole dry oats': 'rolled oats', 'honey or sweetener': 'honey',
        'white cheddar cheese': 'white cheddar', 'greek yogurt': 'greek yogurt', 'cocoa': 'unsweetened cocoa powder', 'juice': '', 'dairy milk': 'milk',
        'lettuce': 'lettuce', 'raw honey': 'honey', 'cooking oil': 'cooking oil', 'salted butter': 'salted butter', 'nori': 'nori',
        'frozen berries': 'frozen mixed berries', 'frozen summer berries': 'frozen mixed berries', 'mixed berries': 'mixed berries',
        'frozen bananas': 'frozen banana', 'avocado oil or cooking oil of choice': 'avocado oil', 'flavoring extract': 'flavoring extract', 'tomato': 'tomato',
        'broccoli': 'broccoli', 'reduced fat puff pastry': 'reduced-fat puff pastry', 'reduced fat green pesto': 'reduced-fat green pesto',}
    N0 = 'nonfat greek yogurt'

    def canon(f):
        n = ''
        f = f.strip()
        if f in NAMES:
            return (NAMES[f], n)
        if 'greek yogurt' in f:
            if re.search('high[- ]protein', f):
                return ('high-protein greek yogurt', '' if 'vanilla' not in f else 'plain or vanilla')
            if re.search('vanilla', f):
                return ('vanilla greek yogurt', '')
            if re.search('\\b0%|fat[- ]free|non-?fat', f):
                return (N0, '')
            if re.search('low[- ]fat|\\blight\\b', f):
                return ('low-fat greek yogurt', '')
            if '5%' in f:
                return ('full-fat greek yogurt', '5% fat')
            return ('greek yogurt', '')
        if 'cottage cheese' in f:
            if re.search('high[- ]protein', f):
                return ('high-protein cottage cheese', '')
            if re.search('\\b0%|fat[- ]free', f):
                return ('fat-free cottage cheese', '')
            if re.search('low[- ]fat|1%', f):
                return ('low-fat cottage cheese', '')
            return ('cottage cheese', '')
        if 'cream cheese' in f and f != 'cream cheese':
            return ('light cream cheese', '')
        if f in ('vanilla protein yogurt', 'protein yogurt'):
            return (f, '')
        return (f, n)
    D = [
        ('chickpeas', 165), ('almond flour', 100), ('almond meal', 100), ('oat flour', 100), ('flour', 125), ('protein powder', 0),
        ('peanut butter powder', 112), ('cocoa', 85), ('cacao', 85), ('yogurt', 240), ('cottage cheese', 225), ('cream cheese', 240), ('sour cream', 230),
        ('light cream', 240), ('honey', 340), ('syrup', 320), ('peanut butter', 256), ('tahini', 240), ('oats', 90), ('chia', 165), ('flaxseed', 110),
        ('powdered sugar', 120), ('powdered monk', 130), ('monk fruit', 200), ('allulose', 200), ('erythritol', 200), ('sweetener', 200), ('sugar', 200),
        ('cornstarch', 128), ('starch', 128), ('baking powder', 200), ('baking soda', 240), ('mayo', 235), ('mustard', 245), ('ketchup', 245),
        ('applesauce', 245), ('pumpkin puree', 245), ('pumpkin seeds', 130), ('chocolate chips', 170), ('sesame seeds', 145), ('walnut', 117), ('pecan', 110),
        ('almond milk', 240), ('almond', 140), ('hazelnut', 135), ('peanuts', 145), ('mixed nuts', 140), ('cranberries', 120), ('shredded coconut', 80),
        ('coconut milk', 240), ('coconut oil', 218), ('oil', 216), ('salted butter', 227), ('milk', 240), ('stock', 240), ('broth', 240), ('espresso', 240),
        ('coke', 240), ('bbq sauce', 270), ('pesto', 240), ('peri-peri sauce', 250), ('pizza sauce', 250), ('marinara', 250), ('passata', 245),
        ('tomato sauce', 245), ('tomato paste', 262), ('caramel', 300), ('jam', 320), ('spread', 256), ('nutritional yeast', 70), ('psyllium', 80),
        ('gelatin powder', 150), ('breadcrumbs', 60), ('soy sauce', 255), ('garlic paste', 240), ('minced garlic', 240), ('blueberr', 148), ('raspberr', 123),
        ('strawberr', 150), ('berries', 140), ('cherries', 150), ('spinach', 30), ('arugula', 20), ('peas', 140), ('corn', 160), ('rice paper', 0),
        ('egg whites', 243), ('sriracha', 250), ('burger sauce', 240), ('hot sauce', 240), ('worcestershire', 275), ('stevia', 200), ('balsamic', 300),
        ('edamame', 155), ('seasoning', 130), ('granola', 110), ('instant coffee', 48), ('jalape', 90), ('capers', 140), ('pickle', 150), ('salt', 280),
        ('cinnamon', 125), ('vanilla extract', 208), ('lemon juice', 240), ('lime juice', 240), ('vinegar', 240),]

    def dens(f):
        f = f.lower().replace('greek high', 'greek')
        if f in ('water', 'hot water'):
            return 240
        if f == 'butter':
            return 227
        if re.search('rice paper|jell-o|cake|butternut|watermelon|bread|peanut butter cup', f):
            return 0
        for k, d in D:
            if k in f:
                return d
        return 0

    def near(x, opts):
        return min(opts, key=lambda o: abs(o - x))
    CUPF = [0, 0.25, 1 / 3, 0.5, 2 / 3, 0.75, 1]

    def cups(c):
        """amount in cups -> (qty, unit)"""
        if c >= 0.23:
            w = int(c)
            q = w + near(c - w, CUPF)
            t = c * 16
            if c < 1 and abs(q - c) / c > 0.15:
                return (round(t * 2) / 2, 'tbsp')
            return (round(q, 3), 'cup')
        t = c * 16
        if t >= 0.9:
            return (max(1, round(t * 2) / 2), 'tbsp')
        s = t * 3
        return (near(s, [0.125, 0.25, 0.5, 0.75, 1, 1.5, 2, 2.5]), 'tsp')

    def ounces(g):
        """grams -> ounces or pounds"""
        oz = g / 28.35
        if oz >= 15.5:
            lb = oz / 16
            q = round(lb * 4) / 4
            if abs(q - lb) / lb <= 0.03:
                return (q, 'lb')
            if oz > 30:
                return (round(lb * 4) / 4, 'lb')
            return (float(round(oz)), 'oz')
        if oz >= 6:
            return (round(oz * 2) / 2, 'oz')
        if oz >= 1:
            return (near(oz, [i / 4 for i in range(4, 26)]), 'oz')
        return (round(near(oz, [0.125, 0.25, 1 / 3, 0.5, 2 / 3, 0.75, 1]), 3), 'oz')

    def tidyq(q, u):
        """an odd decimal from a caption -> something a measuring cup has"""
        if u == 'cup':
            w = int(q)
            return round(w + near(q - w, CUPF), 3) if q >= 0.23 else q
        if u == 'tbsp':
            return max(0.5, round(q * 2) / 2)
        if u == 'tsp':
            return near(q, [i / 8 for i in (1, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 28, 32, 36, 40)]) if q < 5 else round(q)
        if u == 'lb':
            a, b = ounces(q * 453.6)
            return (a, b)
        return q

    def to_us(q, u, food):
        """-> qty, unit, weight note"""
        d = dens(food)
        if u == 'kg':
            q, u = (q * 1000, 'g')
        if u == 'l':
            q, u = (q * 1000, 'ml')
        if u == 'ml':
            a, b = cups(q / 240)
            return (a, b, '')
        if u == 'g':
            if food == 'garlic':
                return (max(1, round(q / 4)), 'clove', '')
            if food == 'parmesan' and q < 28:
                return cups(q / 90) + ('',)
            if 'protein powder' in food and q <= 130:
                s = q / 30
                r = round(s * 2) / 2
                if r and abs(r - s) <= 0.1:
                    return (r, 'scoop', '%s oz' % ('%g' % ounces(q)[0]))
                return cups(q / 125) + ('%g oz' % ounces(q)[0] if q >= 28 else '',)
            if d:
                a, b = cups(q / d)
                w = ounces(q)
                return (a, b, '%g %s' % w if b == 'tbsp' and a >= 5 and ('milk' not in food) and ('water' not in food) or (b == 'cup' and d not in (240,)) or (b == 'cup' and 'yogurt' in food) or (b == 'cup' and 'cheese' in food) else '')
            return ounces(q) + ('',)
        return (q, u, '')
    FT = {
        74: 165, 150: 300, 157: 315, 160: 325, 165: 325, 170: 340, 175: 350, 180: 350, 185: 365, 190: 375, 195: 385, 200: 400, 205: 400, 210: 410, 218: 425,
        220: 425, 230: 450, 240: 475,}

    def f_of(c):
        return FT.get(c) or int(round((c * 9 / 5 + 32) / 5) * 5)
    FRS = {0.125: '⅛', 0.25: '¼', 1 / 3: '⅓', 0.333: '⅓', 0.5: '½', 2 / 3: '⅔', 0.667: '⅔', 0.75: '¾'}

    def show(q):
        w = int(q)
        r = q - w
        for k, v in FRS.items():
            if abs(r - k) < 0.02:
                return (str(w) if w else '') + v
        return '%g' % round(q, 2)

    def us_text(s, foods=()):
        """temperatures and amounts in running text"""
        s = s.replace('º', '°')
        s = re.sub('(\\d+)\\s*degrees celsius', '\\1°C', s, flags=re.I)
        s = re.sub('(\\d+)\\s*degrees fahrenheit', '\\1°F', s, flags=re.I)
        T = '\\d{2,3}(?:\\s*[–-]\\s*\\d{2,3})?\\s*°?\\s*'
        F = '(?:approx\\.?|~|about)?\\s*(' + T + 'F\\b(?:\\s*fan)?(?:\\s*/\\s*' + T + 'F\\b(?:\\s*conventional)?)?)\\s*'
        C = '(?:approx\\.?|~|about)?\\s*' + T + 'C\\b(?:\\s*fan(?:-forced)?)?(?:\\s*/\\s*' + T + 'C\\b)?\\s*'
        s = re.sub('(' + T + 'F\\b(?:\\s*fan)?)\\s*\\(\\s*' + C + '\\)', '\\1', s)
        s = re.sub('(' + T + 'F\\b(?:\\s*fan)?)\\s*/\\s*' + C.rstrip('\\s*') + '(?=\\W|$)', '\\1', s)
        s = re.sub(T + 'C\\b(?:\\s*fan(?:-forced)?)?\\s*\\(\\s*' + F + '\\)', '\\1', s)
        s = re.sub(T + 'C\\b(?:\\s*fan(?:-forced)?)?\\s*/\\s*' + F.rstrip('\\s*'), '\\1 ', s)

        def t(m):
            a = f_of(int(m[1]))
            b = f_of(int(m[2])) if m[2] else None
            return '%d%s°F' % (a, '–%d' % b if b else '')
        s = re.sub('(\\d{2,3})(?:\\s*[–-]\\s*(\\d{2,3}))?\\s*°\\s*C\\b', t, s)
        s = re.sub('(\\d{2,3})\\s*C\\b(?=[ ,./)]|$)', lambda m: '%d°F' % f_of(int(m[1])) if int(m[1]) >= 100 else m[0], s)
        s = re.sub('(\\d+)\\s*°?\\s*F\\b', '\\1°F', s)
        s = re.sub('\\s*\\(~?\\d+x\\d+\\s?cm\\)', '', s)
        M = '\\d+(?:[.,]\\d+)?(?:\\s*[–-]\\s*\\d+(?:[.,]\\d+)?)?\\s?(?:g|kg|ml|cl|l|litres?|liters?|cm|mm)\\b'
        I = '(?:approx\\.?|~|about)?\\s*(?:\\d+|[¼½¾⅓⅔⅛])[\\d.,/ ¼½¾⅓⅔⅛–-]*\\s?(?:fl\\.? oz|oz|lbs?|cups?|tbsp|tsp|tablespoons?|teaspoons?|inch(?:es)?|in)\\b[^()]*'
        s = re.sub('\\(\\s*~?\\s*%s\\s*\\)' % M, '', s) if re.search('(?:cups?|tbsp|oz|lbs?|tablespoons?|teaspoons?|inch|tin)\\s*\\(\\s*~?\\s*%s\\s*\\)' % M, s) else s

        def g(m):
            a = m[0]
            nums = [float(x.replace(',', '.')) for x in re.findall('\\d+(?:[.,]\\d+)?', a)]
            u = re.search('[a-zA-Z]+$', a)[0].lower()
            rest = m.string[m.end():m.end() + 45].lower()
            if u == 'g' and re.match('\\s*(?:of )?(?:protein|carb|fat\\b|fibre|fiber|sugar)', rest) and (not re.match('\\s*(?:of )?protein (?:powder|yog)', rest)):
                return a
            if u in ('cm', 'mm'):
                v = [n / (2.54 if u == 'cm' else 25.4) for n in nums]
                return '–'.join(('%s' % show(near(x, [i / 4 for i in range(1, 80)])) for x in v)) + ' in'
            if u.startswith('lit'):
                u = 'l'
            if u == 'l' and nums[0] >= 1:
                return '–'.join((show(round(n * 1.057 * 2) / 2) for n in nums)) + ' quart'
            r = [to_us(n, u, re.split(',|\\.| and | with |\\)', rest)[0]) for n in nums]
            if len(r) == 2 and r[0][1] != r[1][1]:
                return a
            un = r[0][1]
            many = max((x[0] for x in r)) > 1 and un in ('cup', 'scoop')
            return '–'.join((show(x[0]) for x in r)) + ' ' + un + ('s' if many else '')
        s = re.sub('%s\\s*\\(\\s*(%s)\\)' % (M, I), lambda m: re.sub('^\\s*(?:approx\\.?|~)\\s*', '', m[1]).strip(), s)
        s = re.sub(M, g, s)
        s = re.sub('\\b3\\.4 fl oz\\b', '6½ tbsp', s)
        s = re.sub('\\b(?:356|360)°F', '350°F', s)
        s = s.replace('392°F', '400°F').replace('320°F', '325°F')
        s = re.sub('([\\d⅓⅔½¼¾]+) cups?\\s*/\\s*24 ?oz', '\\1-cup (24 oz)', s)
        s = re.sub('\\b([\\d⅓⅔½¼¾]+) cups (container|bowl|meal prep|oven-safe|Pyrex)', '\\1-cup \\2', s).replace('bowl size: 3-cup (24 oz)', 'bowl size: 3 cups / 24 oz').replace('such as an 3', 'such as a 3')
        s = re.sub('(?<=[a-zF])\\((?=or\\b)', ' (', s)
        return re.sub('\\s+([,.;)])', '\\1', re.sub(' {2,}', ' ', s)).strip()
    KC = [
        ('nonfat greek', 57), ('low-fat greek', 75), ('high-protein greek', 65), ('vanilla greek', 80), ('greek yogurt', 75), ('protein yogurt', 60),
        ('yogurt', 65), ('fat-free cottage', 62), ('low-fat cottage', 75), ('cottage', 85), ('light cream cheese', 150), ('cream cheese', 300),
        ('boursin', 400), ('light mozz', 220), ('fat-free mozz', 150), ('mozzarella', 290), ('parmesan', 400), ('feta', 265), ('reduced-fat', 270),
        ('light cheddar', 290), ('light shredded', 280), ('low-fat shredded', 270), ('camembert', 300), ('cheddar', 405), ('cheese', 300),
        ('protein powder', 385), ('peanut butter powder', 400), ('peanut butter', 600), ('tahini', 600), ('cocoa', 300), ('cacao', 350),
        ('sugar-free maple', 40), ('maple', 262), ('honey', 304), ('sugar-free cara', 80), ('sugar-free choc', 420), ('chocolate', 560), ('almond milk', 15),
        ('coconut milk', 70), ('skim', 35), ('2% milk', 48), ('soy milk', 45), ('milk', 50), ('light cream', 200), ('sour cream', 190), ('oat flour', 380),
        ('almond flour', 600), ('almond meal', 600), ('flour', 350), ('starch', 350), ('breadcrumbs', 370), ('oats', 375), ('orzo', 355), ('pasta', 355),
        ('macaroni', 355), ('lasagna sh', 355), ('gnocchi', 165), ('rice cakes', 385), ('rice paper', 340), ('rice vinegar', 20), ('rice', 355),
        ('sourdough', 250), ('bread', 250), ('puff pastry', 330), ('tortilla', 290), ('ground chicken', 125), ('chicken breast', 115), ('chicken thigh', 125),
        ('rotisserie', 165), ('chicken sausage', 180), ('ground turkey', 130), ('turkey bacon', 150), ('turkey', 110), ('ground beef', 135), ('lamb', 200),
        ('canadian bacon', 130), ('ham', 110), ('prosciutto', 240), ('pepperoni', 300), ('chorizo', 330), ('salmon', 200), ('shrimp', 85), ('tuna', 105),
        ('imitation crab', 90), ('egg whites', 50), ('egg yolk', 320), ('egg', 143), ('sweet potato', 86), ('potato', 77), ('avocado oil', 884), ('oil', 884),
        ('butternut', 45), ('butter', 720), ('avocado', 160), ('banana', 89), ('apple cider', 0), ('unsweetened applesauce', 42), ('apple', 52),
        ('dates', 280), ('date', 280), ('strawberr', 33), ('raspberr', 52), ('blueberr', 57), ('berries', 50), ('cherries', 55), ('mango', 60),
        ('watermelon', 30), ('grapes', 69), ('orange', 47), ('fig', 74), ('peaches', 45), ('chia', 486), ('flax', 530), ('walnut', 654), ('pecan', 690),
        ('hazelnut', 628), ('almond', 580), ('peanuts', 567), ('mixed nuts', 600), ('pumpkin seeds', 560), ('sesame seeds', 570), ('pumpkin', 34),
        ('shredded coconut', 600), ('light mayo', 280), ('mayo', 680), ('pesto', 330), ('bbq sauce', 150), ('peri-peri sauce', 80), ('marinara', 50),
        ('pizza sauce', 50), ('tomato paste', 82), ('sun-dried', 200), ('chickpeas', 130), ('beans', 95), ('tofu', 85), ('edamame', 120), ('peas', 80),
        ('corn', 90), ('psyllium', 200), ('gelatin powder', 340), ('biscoff spread', 584), ('jam', 250), ('nutritional yeast', 350), ('seasoning', 250),
        ('spinach', 23), ('onion', 40), ('carrot', 41), ('pepper', 30), ('tomato', 20), ('broccoli', 34), ('cauliflower', 25), ('cucumber', 15),
        ('zucchini', 17), ('cabbage', 25), ('celery', 15), ('mushroom', 22), ('eggplant', 25), ('lettuce', 15), ('garlic', 140), ('sweetener', 0),
        ('stock', 3), ('broth', 5), ('bone broth', 15),]
    EACH = {
        'dates': 12, 'figs': 50, 'pecans': 1.5, 'mushrooms': 15, 'baby potatoes': 30, 'egg': 50, 'egg whites': 33, 'egg yolk': 18, 'banana': 110,
        'frozen banana': 110, 'apple': 150, 'onion': 150, 'red onion': 150, 'white onion': 150, 'yellow onion': 150, 'cucumber': 300, 'carrot': 60,
        'bell pepper': 120, 'red bell pepper': 120, 'green bell pepper': 120, 'avocado': 140, 'tortilla': 50, 'mini tortilla': 25, 'low-calorie tortilla': 40,
        'low-carb tortilla': 45, 'chicken breast': 175, 'lemon': 0, 'lime': 0, 'orange': 130, 'zucchini': 150, 'sweet potato': 200, 'potato': 170,
        'tomato': 100, 'canadian bacon': 25, 'chicken sausages': 65, 'rice paper': 10, 'tangerine': 75, 'shallot': 40, 'garlic': 4, 'green onion': 15,
        'eggplant': 400, 'rice cakes': 9, 'ladyfingers': 11, 'baby potatoes': 30, 'Biscoff cookie': 8, 'oreo thins': 7,}
    UG = {'tbsp': 15, 'tsp': 5, 'cup': 240, 'oz': 28.35, 'lb': 454, 'scoop': 30, 'clove': 4, 'slice': 25, 'sheet': 10, 'can': 400, 'tin': 400}

    def metric(notes):
        """notes -> (grams, ml, cup/tbsp text, imperial weight text, notes without any of them)"""
        g = ml = None
        vol = []
        wt = []
        keep = []
        for part in [x.strip() for x in re.split(',\\s*(?![^()]*\\))|;\\s*', notes) if x.strip()]:
            segs = [y.strip() for y in re.split('\\s+/\\s+|(?<=[a-z])/(?=~?\\d)', part)]
            left = []
            for y in segs:
                z = re.sub('^(?:~|approx\\.?|about|roughly|around|nearly|just under|slightly under)\\s*', '', y, flags=re.I).strip()
                m = re.match('^(%s)(?:\\s*(?:-|–|to)\\s*(%s))?\\s*(?:packed\\s+)?(g|kg|ml|mL|oz|fl oz|lbs?|scoops?|cups?|tbsps?|tsps?|teaspoons?|tablespoons?)\\b\\s*(.*)$' % (N, N), z.replace(',', '') if re.match('^\\d,\\d{3}', z) else z, re.I)
                if m:
                    q = num(m[1])
                    q = (q + num(m[2])) / 2 if m[2] and num(m[2]) > q else q
                    u = m[3].lower()
                    t = m[4].strip()
                    if u == 'g':
                        g = q
                        left += [t] if t and t not in ('each', 'total') else []
                        continue
                    if u == 'kg':
                        g = q * 1000
                        continue
                    if u == 'ml':
                        ml = q
                        left += [t] if t else []
                        continue
                    if u in ('oz', 'lb', 'lbs'):
                        wt.append((q, u.rstrip('s'), t))
                        left += [t] if t and t != 'total' else []
                        continue
                    if u in ('fl oz', 'scoop', 'scoops'):
                        continue
                    vol.append((q, {'cups': 'cup', 'tablespoon': 'tbsp', 'tablespoons': 'tbsp', 'tbsps': 'tbsp', 'teaspoon': 'tsp', 'teaspoons': 'tsp', 'tsps': 'tsp'}.get(u, u), t, z))
                    continue
                left.append(y)
            if left:
                keep.append(' / '.join(left))
        return (g, ml, vol, wt, keep)

    def usnote(s):
        s = us_text(s)
        s = re.sub('\\bfibre\\b', 'fiber', s)
        s = s.replace('yoghurt', 'yogurt').replace('favourite', 'favorite').replace('unflavoured', 'unflavored')
        return s

    def line(t, ctx):
        t = re.sub('(\\d),(\\d{3})(?=\\s?ml)', '\\1\\2', t, flags=re.I)
        t = re.sub('(\\d+(?:\\.\\d+)?)\\s?(g|ml|oz)\\s?[–-]\\s?(\\d+(?:\\.\\d+)?)\\s?\\2\\b', '\\1-\\3\\2', t)
        s = split(t)
        f0, pre = food(s)
        f, xn = canon(f0)
        if f is None or f == '':
            return None
        notes = s['n']
        if xn:
            notes = ', '.join((x for x in (xn, notes) if x))
        q, u = (s['q'], s['u'])
        if f0.startswith('celery stick'):
            u = 'stalk'
        if f == 'canadian bacon' and q and (not u):
            u = 'slice'
        if u == 'stalk' and 'butter' in f:
            q, u = (q / 2, 'cup')
        if u == 'serving' and 'protein powder' in f:
            u = 'scoop'
        if q and u == '' and re.match('^\\d+$', str(int(q))) and False:
            pass
        g, ml, vol, wt, keep = metric(notes)
        drop = {'sun-dried', 'dry', 'dried', 'plain', 'natural', 'pure', 'unsweetened', 'generous', 'uncooked', 'raw', 'fresh', 'canned', 'very', 'ripe'}
        P = []
        for p in pre:
            p = re.sub('\\bunsweetened\\b', '', p).strip(' ,')
            if not p or p in ('plain', 'natural', 'pure'):
                if 'unsweetened' in p or 'unsweetened' in pre:
                    pass
                continue
            if p == 'boiled' and f == 'egg':
                p = 'boiled'
            if p in f:
                continue
            P.append(p)
        if 'unsweetened' in pre and 'unsweetened' not in f and ('almond milk' in f or 'milk' in f):
            f = 'unsweetened ' + f
        if not q and (not u):
            if vol:
                v = vol.pop(0)
                r = re.match('^(%s)\\s*(?:-|–|to)\\s*(%s)' % (N, N), v[3])
                q, u = (num(r[1]) if r else v[0], v[1])
                if r:
                    keep.insert(0, '%s–%s' % (show(num(r[1])), show(num(r[2]))))
                if v[2] and (not set(words(v[2])) <= set(words(f))):
                    keep.append(v[2])
                q = tidyq(round(q, 3), u)
                wt = []
                if u in ('tbsp', 'tsp'):
                    g = None
            elif g or ml:
                q, u = (g, 'g') if g else (ml, 'ml')
            elif wt:
                q, u = (wt[0][0], wt[0][1])
                wt = []
        keep = P + [k for k in keep if k.lower() not in (x.lower() for x in P)]
        G = None
        if u == 'g':
            G = q
        elif u == 'kg':
            G = q * 1000
        elif u == 'ml':
            G = q * (1.35 if 'honey' in f else 1.3 if 'syrup' in f else 0.92 if 'oil' in f else 1)
        elif g and (not u or u in ('tin', 'can', 'cup', 'tbsp', 'tsp', 'packet', 'scoop', 'container', 'block', 'jar', 'head', 'serving')):
            G = g
        elif g and u in ('slice', 'sheet'):
            G = g
        elif u == 'cup':
            G = q * (dens(f) or 150)
        elif u in ('tbsp', 'tsp'):
            G = q * (dens(f) or 150) / (16 if u == 'tbsp' else 48)
        elif u in UG:
            G = q * UG[u] * (1.75 if u == 'can' and False else 1)
        elif q and (not u):
            G = q * EACH.get(f, 0) or None
        hi = re.search('\\b(\\d+(?:\\.\\d+)?)-(\\d+(?:\\.\\d+)?)\\b', ', '.join(keep))
        if u in ('g', 'kg', 'ml', 'l'):
            cap = [v for v in vol if v[1] in ('cup', 'tbsp', 'tsp')]
            if cap and u == 'g' and (q >= 20) and dens(f) and (not re.search('seasoning|caper', f)) and (not 0.72 < cap[0][0] * {'cup': 1, 'tbsp': 1 / 16, 'tsp': 1 / 48}[cap[0][1]] * dens(f) / q < 1.38) and (not cap[0][2]):
                vol = [v for v in vol if v is not cap[0]]
                cap = []
            w = [x for x in wt if x[1] in ('oz', 'lb')]
            d = dens(f)
            oq, ou = (q, u)
            if (u == 'ml' or d or (oq < 20 and cap and (cap[0][1] != 'cup'))) and cap and (oq < 20 or not cap[0][2].startswith(('dice', 'slice', 'chop', 'grat', 'shred', 'floret', 'pack', 'crumb'))):
                v = cap[0]
                q, u = (tidyq(round(v[0], 3), v[1]), v[1])
                vol = [x for x in vol if x is not v]
                if u == 'cup' and q > 0.2 and (ou == 'g'):
                    keep.append('%s %s' % ('%g' % ounces(oq)[0], ounces(oq)[1]))
            elif True:
                q, u, n = to_us(q, u, f)
                if n:
                    keep.append(n)
            if hi and hi[1] != hi[2]:
                a, b = (float(hi[1]), float(hi[2]))
                x, y = (to_us(a, ou, f), to_us(b, ou, f))
                if x[1] == y[1] and x[1] == u and (x[0] != y[0]):
                    keep = [k.replace(hi[0], '%s–%s' % (show(x[0]), show(y[0]))) for k in keep]
                else:
                    keep = [k for k in keep if k != hi[0]]
            for v in vol:
                if v[2]:
                    keep.append('about ' + v[3])
                elif u in ('oz', 'lb'):
                    keep.append('about ' + v[3])
        else:
            if hi:
                keep = [k.replace('-', '–') if re.fullmatch('[\\d.]+-[\\d.]+', k) else k for k in keep]
            if vol:
                for v in vol:
                    if v[1] != u:
                        keep.append('about ' + v[3])
            elif wt and u not in ('cup', 'tbsp', 'tsp', 'oz', 'lb'):
                keep.append('%s%g %s' % ('' if u in ('can', 'tin', 'jar', 'packet', 'container', 'bag', 'block') else 'about ', wt[0][0], wt[0][1]))
            elif g and (not wt):
                if u in ('tin', 'jar', 'packet', 'container', 'bag', 'block', 'head', 'can'):
                    a = ounces(g)
                    keep.append('%g %s' % a)
                elif not u and g >= 50 and (f not in ('egg',)):
                    a = ounces(g)
                    keep.append('about %g %s' % a)
                elif u == 'cup' and g >= 60:
                    a = ounces(g)
                    keep.append('%g %s' % a)
            elif wt and u == 'cup':
                a = ounces(g) if g else wt[0]
                keep.append('%g %s' % (a[0], a[1]))
        if u == 'tin':
            u = 'can'
        if not u and q:
            q = round(near(q, [w + p for w in range(int(q), int(q) + 2) for p in (0, 0.25, 1 / 3, 0.5, 2 / 3, 0.75) if w + p > 0]), 3) if q < 20 else round(q)
        if u == 'can':
            keep = [k for k in keep if k.lower() != 'canned']
        if f == 'rice paper' and (not u) and q:
            u = 'sheet'
        if f == 'garlic' and (not u) and q:
            u = 'clove'
        keep = [usnote(k) for k in keep]
        seen = []
        fw = set(words(f))
        for k in keep:
            k = k.strip(' ,;/')
            k = re.sub('^(?:used|adjusted|approx|total|dry weight|whole|of your choosing|raw equivalent|flesh|pinch of salt|total;?)$', '', k, flags=re.I)
            k = re.sub('^[.\\s–-]+(?=\\D)', '', k)
            if '@' in k:
                continue
            if any((a != k and re.search('\\b%s$' % re.escape(k), a) and re.match('about \\S', a) for a in keep)):
                continue
            if len(fw) > 1 and fw <= set(words(k)) and (not re.search('\\d|\\bor\\b', k)):
                k = re.sub('\\s+', ' ', re.sub(re.escape(f) + 's?', '', k, flags=re.I)).strip(' ,')
            me = re.fullmatch('(?:about|approx\\.?|~)?\\s*(%s)\\s*(cup|tbsp|tsp|oz|lb|can|clove)s?\\b\\s*(.*)' % N, k, re.I)
            if me and q and (me[2].lower() == u) and (abs(num(me[1]) - q) <= 0.07 * q):
                k = me[3].strip(' ,')
            if not k or k.lower() in (x.lower() for x in seen):
                continue
            w = set(words(k)) - {'or', 'and', 'of', 'the'}
            if w and w <= fw and (not re.search('\\d', k)):
                continue
            seen.append(k)
        n = ', '.join(seen)
        n = re.sub('\\s+', ' ', n)
        n = re.sub('(?<=, )To taste\\b', 'to taste', n)
        n = re.sub('(\\d) (?=[¼½¾⅓⅔⅛])', '\\1', n)
        n = re.sub('(?<=, )A(?= )', 'a', n)
        n = re.sub('\\b(\\d*\\.\\d+)(?=\\s?(?:cups?|oz|fl oz|tbsp|tsp|lbs?)\\b)', lambda m: show(near(float(m[1]), [w + p for w in range(int(float(m[1])), int(float(m[1])) + 2) for p in (0, 0.125, 0.25, 1 / 3, 0.5, 2 / 3, 0.75) if w + p > 0])), n)
        n = re.sub('\\b(\\d+ )?([1-3])\\s?[/⁄]\\s?([2348])(?=\\s?(?:cups?|oz|tbsp|tsp|lbs?|an?|medium|large|small)\\b)', lambda m: (m[1] or '').strip() + show(int(m[2]) / int(m[3])), n)
        if n[:1].isupper() and (not re.match("[A-Z]{2}|I\\b|I'|Granny|Frank|Philad|Loughn|PBfit|PBFit|Forno|Leggos|Biscoff", n)):
            n = n[0].lower() + n[1:]
        f = re.sub('\\bgreek\\b', 'Greek', f)
        f = re.sub('\\bdijon\\b', 'Dijon', f)
        f = re.sub('\\bitalian\\b', 'Italian', f)
        f = re.sub('\\bworcestershire\\b', 'Worcestershire', f)
        f = re.sub('\\bmsg\\b', 'MSG', f)
        f = re.sub("\\bnando's\\b", "Nando's", f)
        f = re.sub('\\boreo\\b', 'Oreo', f)
        f = re.sub('\\bcoke zero\\b', 'Coke Zero', f)
        f = re.sub('\\bboursin\\b', 'Boursin', f)
        f = re.sub('\\bamerican\\b', 'American', f)
        f = re.sub('\\bcanadian\\b', 'Canadian', f)
        f = re.sub('\\bcajun\\b', 'Cajun', f)
        f = re.sub('\\bkewpie\\b', 'Kewpie', f)
        k = next((v for a, v in KC if a in f.lower()), None)
        kc = G * k / 100 if G and k is not None else None if q and u not in ('tsp',) and (G is None) and (k is None) else 0
        x = loose({'q': q, 'u': u, 'f': f, 'n': n})
        q, u, f, n = (x['q'], x['u'], x['f'], x['n'])
        return {'q': round(q or 0, 3), 'u': u, 'f': f, 'n': n, 'o': t, 'kc': kc, 'G': G}
    NOTFOOD = re.compile('^(?:~?\\d+(?:\\.\\d+)?\\s*g?\\s*)?(?:calories|protein|carbs|fat|freeze|full recipe|get creative|chocolate shell|sauce)$', re.I)

    WORDS = [("yoghurt", "yogurt"), ("flavour", "flavor"), ("favourite", "favorite"), ("colour", "color"), ("centre", "center"), ("fibre", "fiber"), ("caramelis", "carameliz"),
             ("aluminium", "aluminum"), ("courgette", "zucchini"), ("prawn", "shrimp"), ("shrimps", "shrimp"), ("cornflour", "cornstarch"), ("coriander", "cilantro"), ("rocket", "arugula"),
             ("spring onion", "green onion"), ("tin foil", "foil"), ("jacket potato", "baked potato"), ("savoury", "savory"), ("mould", "mold"), ("chilli", "chili"), ("gelatine", "gelatin"),
             ("beef mince", "ground beef"), ("chicken mince", "ground chicken"), ("turkey mince", "ground turkey"), ("the mince", "the ground meat"), ("baking tin", "baking pan"),
             ("loaf tin", "loaf pan"), ("cake tin", "cake pan"), ("muffin tin", "muffin pan"), ("tomato tin", "tomato can"), ("the tin of", "the can of"), ("tin of", "can of"), ("sweetcorn", "corn"),
             ("baking paper", "parchment paper"), ("greaseproof paper", "parchment paper"), ("aubergine", "eggplant"), ("choc chips", "chocolate chips"), ("gherkin", "pickle"),
             ("bacon medallion", "Canadian bacon"), ("capsicum", "bell pepper"), ("icing sugar", "powdered sugar"), ("greek yogurt", "Greek yogurt")]
    WORDS = [(re.compile(r"\b" + re.escape(a) if a != "flavour" else a, re.I), b) for a, b in WORDS]
    PLURAL = {"can": "cans", "jar": "jars", "packet": "packets", "scoop": "scoops", "slice": "slices", "sheet": "sheets", "clove": "cloves", "stalk": "stalks", "head": "heads", "block": "blocks",
              "container": "containers", "bag": "bags", "strip": "strips", "piece": "pieces", "fillet": "fillets", "sprig": "sprigs", "handful": "handfuls", "cup": "cups", "bunch": "bunches",
              "pinch": "pinches", "dash": "dashes", "splash": "splashes", "squeeze": "squeezes", "drizzle": "drizzles", "sprinkle": "sprinkles", "shot": "shots"}

    def us_words(s):
        for a, b in WORDS:
            s = a.sub(lambda m: b[0].upper() + b[1:] if m[0][0].isupper() else b, s)
        return s

    def rows(text, us=True):
        """One line of a caption -> the ingredients in it ('Salt, pepper & garlic' are three)"""
        out = []
        for one in lists(" ".join(text.split())):
            if us:
                x = line(one, None)
                if not x:
                    continue
                x["n"] = us_words(x["n"]).replace("~", "about ")
            else:
                x = loose(split(one))
                f, pre = food(x)
                pre = [p for p in pre if p not in ("plain", "natural", "pure", "generous")]
                x = {"q": x["q"], "u": x["u"], "f": x["f"][-len(f):] if f else "", "n": ", ".join(t for t in pre + [x["n"]] if t).replace("~", "about "), "kc": None}
            out.append(x)
        return out

    def clear(x, text=""):
        """Is this really an ingredient? Anything else stays plain text"""
        return bool(x["f"]) and len(x["f"]) <= 60 and len(x["f"].split()) <= 7 and not re.search(r"[\d:;+(@]|\bmixed with\b|\bplus\b", re.sub(r"\d+\s?%", "", x["f"])) and x["q"] < 10000

    def written(x):
        """-> '¾ cup light cream cheese (7 oz)', which splits into the same parts again"""
        many = x["q"] > 1 and x["u"] in PLURAL
        food = plural_food(x["f"]) if x["q"] > 1 and not x["u"] and plural_food(x["f"]) else x["f"]
        return " ".join(t for t in (show(x["q"]) if x["q"] else "", PLURAL[x["u"]] if many else x["u"], food, "(%s)" % x["n"].replace("(", "[").replace(")", "]") if x["n"] else "") if t)

    def read(text):
        """The way back, for a line someone may have edited"""
        x = split(text)
        x["n"] = x["n"].replace("[", "(").replace("]", ")").replace("~", "about ")
        x["f"] = ONE.get(x["f"].lower(), x["f"]) if not x["u"] else x["f"]
        return x

    def plural_food(name):
        """'bell pepper' -> 'bell peppers', for things that are counted"""
        return (re.sub(r"(?<=[^aeiou])y$", "ie", name) + ("es" if re.search(r"(?:tomato|potato|mango)$", name) else "s")) if name in EACH and not name.endswith("s") and name != "garlic" else None

    ONE = {plural_food(n): n for n in EACH if plural_food(n)}
    return types.SimpleNamespace(rows=rows, clear=clear, written=written, read=read, text=lambda s: us_words(us_text(s)), words=us_words, plural=plural_food, plurals=PLURAL, units=frozenset(UN) | {"packet"})


KITCHEN = make_kitchen()


# ---------------------------------------------------------------------------
# INGREDIENTS AS AMOUNT, UNIT, FOOD AND NOTE  (split by KITCHEN; this links them to foods and units in Mealie)
# ---------------------------------------------------------------------------
SAME_WORD = {"cookies": "cookie", "brownies": "brownie", "smoothies": "smoothie", "pies": "pie", "leaves": "leaf", "halves": "half", "loaves": "loaf",
             "knives": "knife", "calves": "calf", "leaf": "leaf", "potatoes": "potato", "tomatoes": "tomato", "mangoes": "mango", "avocadoes": "avocado",
             "swiss": "swiss", "brussels": "brussels", "molasses": "molasses", "veggies": "veggie", "chillies": "chilli", "chilies": "chili"}
# canonical name: (plural, short form, show the short form, use fractions, other spellings)
STD_UNITS = {
    "gram": ("grams", "g", True, False, "gr gm gms grammes gramme"), "kilogram": ("kilograms", "kg", True, False, "kilo kilos kgs"),
    "milligram": ("milligrams", "mg", True, False, ""), "milliliter": ("milliliters", "ml", True, False, "millilitre millilitres mls"),
    "centiliter": ("centiliters", "cl", True, False, "centilitre centilitres"), "deciliter": ("deciliters", "dl", True, False, "decilitre decilitres"),
    "liter": ("liters", "l", True, False, "litre litres ltr"), "teaspoon": ("teaspoons", "tsp", True, True, "tsps teasp"),
    "tablespoon": ("tablespoons", "tbsp", True, True, "tbsps tbs tblsp tablesp"), "cup": ("cups", "", False, True, "c"),
    "ounce": ("ounces", "oz", True, True, "ozs"), "pound": ("pounds", "lb", True, True, "lbs"), "fluid ounce": ("fluid ounces", "fl oz", True, True, "floz"),
    "pint": ("pints", "", False, True, "pt"), "quart": ("quarts", "", False, True, "qt"), "gallon": ("gallons", "", False, True, "gal")}
UNIT_KEYS = {x: k for k, (pl, ab, _, _, more) in STD_UNITS.items() for x in [k, pl, ab] + more.split() if x}
FRACTION = {c: unicodedata.numeric(c) for c in "¼½¾⅐⅑⅒⅓⅔⅕⅖⅗⅘⅙⅚⅛⅜⅝⅞"}
ANY_NUMBER = re.compile(r"(\d+)\s+(\d+)\s*[/⁄]\s*(\d+)|(\d+)\s*[/⁄]\s*(\d+)|(\d+)?\s*([%s])|(\d+(?:[.,]\d+)?)" % "".join(FRACTION))
SMALL_WORDS = set("a an of the and or x plus with into to for each about approx".split())
BACKUP_NOTE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "backup.txt")
KNOWN = {}                                               # (token, kind) -> (time, {key: food or unit})


def singular(w):
    if w in SAME_WORD:
        return SAME_WORD[w]
    if len(w) <= 3 or not w.endswith("s") or w.endswith(("ss", "us", "is")):
        return w
    if w.endswith("ies"):
        return w[:-3] + "y"
    if w.endswith(("ches", "shes", "xes", "sses")):
        return w[:-2]
    return w[:-1]


def fold(s):
    return "".join(c for c in unicodedata.normalize("NFKD", s or "") if not unicodedata.combining(c)).lower()


def word_list(s):
    return [singular(w) for w in re.findall(r"[^\W\d_]+", fold(s))]


def food_key(name):
    return " ".join(singular(w) for w in re.findall(r"[^\W_]+%?", fold(name)))


def unit_key(name):
    k = " ".join(fold(name).replace(".", " ").split())
    return UNIT_KEYS.get(k) or UNIT_KEYS.get(singular(k)) or food_key(name)


def numbers(s):
    out = []
    for m in ANY_NUMBER.finditer(s or ""):
        w, n, d, n2, d2, w3, f, plainly = m.groups()
        if d and int(d):
            out.append(int(w) + int(n) / int(d))
        elif d2 and int(d2):
            out.append(int(n2) / int(d2))
        elif f:
            out.append(int(w3 or 0) + FRACTION[f])
        elif plainly:
            out.append(float(plainly.replace(",", ".")))
    return out


def amount(s):
    """What someone typed as an amount: 2, 0.5, 1/2, 1 1/2, ½ -> number; empty -> 0"""
    s = str(s or "").strip()
    n = numbers(s)
    if s and (len(n) != 1 or ANY_NUMBER.sub("", s).strip()):
        raise Problem("'%s' is not an amount. Use a number such as 2, 0.5 or 1 1/2." % s[:30])
    return round(n[0], 3) if n else 0


def is_plain(x):
    return not x.get("food") and not x.get("unit") and not x.get("referencedRecipe") and bool(line_text(x))


def line_text(x):
    return (x.get("note") or x.get("originalText") or x.get("display") or "").strip()


def mealie_known(token, kind):
    """{key: food or unit}, from names, plurals, short forms and aliases"""
    if (token, kind) not in KNOWN or time.time() - KNOWN[token, kind][0] > 30:
        _, d = api("mealie", token, "GET", "/api/%s?perPage=-1" % kind)
        index, key = {}, food_key if kind == "foods" else unit_key
        for x in (d or {}).get("items") or []:
            for n in [x["name"], x.get("pluralName"), x.get("abbreviation"), x.get("pluralAbbreviation")] + [a["name"] for a in x.get("aliases") or []]:
                if n:
                    k = key(n)
                    index[k] = best([index[k], x]) if k in index else x          # of "onion" and "Onions" the first
        for k in [k for k, v in list(KNOWN.items()) if time.time() - v[0] > 600]:
            KNOWN.pop(k, None)
        KNOWN[token, kind] = time.time(), index
    return KNOWN[token, kind][1]


def mealie_item(token, kind, name, exact=False):
    """The food or unit with this name; made when Mealie does not have it. exact: a food that is only written differently ('Onions') gets this name"""
    name = " ".join(name.split())[:128]
    index, key = mealie_known(token, kind), (food_key if kind == "foods" else unit_key)(name) or name.lower()
    if kind == "units":
        new = {"name": singular(name.lower()), "pluralName": KITCHEN.plurals.get(singular(name.lower()))}
        if key in STD_UNITS:
            pl, ab, short, frac, _ = STD_UNITS[key]
            new = {"name": key, "pluralName": pl, "abbreviation": ab, "useAbbreviation": short, "fraction": frac}
    else:
        new = {"name": name, "pluralName": KITCHEN.plural(name)}
    if key not in index:
        _, index[key] = api("mealie", token, "POST", "/api/" + kind, new)
    elif exact and ((index[key]["name"], index[key].get("pluralName")) != (name, new["pluralName"]) if kind == "foods" else new["pluralName"] and not index[key].get("pluralName") and (key not in STD_UNITS or index[key]["name"] == key)):
        try:
            _, index[key] = api("mealie", token, "PUT", "/api/%s/%s" % (kind, index[key]["id"]), dict(index[key], **(new if kind == "foods" else {"pluralName": new["pluralName"]})))
        except (Expired, Busy):
            raise
        except Problem:                                  # another food has exactly this name; merging duplicates is a step of its own
            pass
    return index[key]


def mealie_row(token, i, text, title="", exact=False):
    """{q, u, f, n} -> an ingredient of a Mealie recipe"""
    unit = mealie_item(token, "units", i["u"], exact) if i["u"] and i["q"] else None
    return {"quantity": i["q"], "unit": unit, "food": mealie_item(token, "foods", i["f"], exact), "note": i["n"] if unit or not i["u"] else " ".join([i["u"], i["n"]]).strip(),
            "title": title, "originalText": text, "display": "", "referenceId": str(uuid.uuid4())}


def mealie_rows(token, lines):
    """Lines as they stand in the editor -> ingredients for Mealie"""
    out, title = [], ""
    for ln in lines:
        if is_heading(ln):
            title = ln[:-1].strip()
            continue
        i = KITCHEN.read(ln)
        if KITCHEN.clear(i):
            out.append(mealie_row(token, i, ln, title))
        else:
            out.append({"quantity": 0, "unit": None, "food": None, "note": ln, "title": title, "originalText": ln, "display": "", "referenceId": str(uuid.uuid4())})
        title = ""
    return out


def split_lines(token, rows):
    """Split the plain lines of a Mealie ingredient list, in place -> (number done, [doubtful ones])"""
    done, doubt = 0, []
    for x in [x for x in rows if is_plain(x)]:
        text = line_text(x)
        found = KITCHEN.rows(text, us=False)
        if found and all(KITCHEN.clear(i) for i in found):
            new = [mealie_row(token, i, x.get("originalText") or text) for i in found]             # "salt + pepper" are two
            x.update({k: v for k, v in new[0].items() if k not in ("title", "referenceId")})
            at = next(k for k, y in enumerate(rows) if y is x) + 1
            rows[at:at] = new[1:]
            done += 1
        else:
            i = found[0] if len(found) == 1 else {"q": 0, "u": "", "f": text, "n": ""}
            doubt.append({"quantity": i["q"], "unit": i["u"], "food": i["f"], "note": i["n"], "ref": x["referenceId"], "text": text})
    return done, doubt


# ---------------------------------------------------------------------------
# CLEAN UP  (what is already in Mealie and Tandoor)
# ---------------------------------------------------------------------------
def backup_age():
    """Seconds since the installer's last backup, or None"""
    try:
        with open(BACKUP_NOTE, encoding="ascii") as f:
            return max(0, int(time.time() - int(f.read(20).strip())))
    except (OSError, ValueError):
        return None


def need_backup():
    age = backup_age()
    if age is None or age > 86400:
        raise Problem("There is no backup from the last 24 hours, so nothing was changed. On the host, run: sudo mealie-tandoor --clean-recipes")


def pages(token, path):
    """Every item of a Tandoor list"""
    out, n = [], 1
    while n < 500:
        _, d = api("tandoor", token, "GET", "%s%spage_size=100&page=%d" % (path, "&" if "?" in path else "?", n))
        out += (d or {}).get("results") or []
        if not (d or {}).get("next"):
            return out
        n += 1
    return out


def post_key(url):
    m = re.search(r"instagram\.com/(?:[\w.]+/)?(?:reels?|p|tv)/([\w-]{5,40})", url or "", re.I)
    return m.group(1) if m else (url or "").strip().rstrip("/")


def bad_name(n):
    return bool(info_only(n) or len(n) > 90 or re.match(r"\s*(?:[@#]|https?:|\d+ ?(?:k?cals?|calories)\b)", n, re.I) or "instagram" in n.lower()
                or re.search(r"\b(?:episode|ep\.?|part|day)\s*#?\s*\d+", n, re.I) or n.strip().lower() in ("recipe", "full recipe", "untitled", "new recipe"))


def clean_list(tokens):
    out = {"mealie": [], "tandoor": []}
    if "mealie" in tokens:
        _, d = api("mealie", tokens["mealie"], "GET", "/api/recipes?perPage=-1&orderBy=name&orderDirection=asc")
        out["mealie"] = [{"id": x["slug"], "name": x["name"]} for x in (d or {}).get("items") or []]
    if "tandoor" in tokens:
        out["tandoor"] = [{"id": x["id"], "name": x["name"]} for x in pages(tokens["tandoor"], "/api/recipe/")]
    return out


def mealie_path(slug):
    return "/api/recipes/" + urllib.parse.quote(str(slug), safe="")


def clean_split(token, slug):
    """Split one Mealie recipe: what is clear is saved, the rest is returned"""
    need_backup()
    code, d = api("mealie", token, "GET", mealie_path(slug), ok=(200, 404))
    if code == 404:
        return {"done": 0, "doubt": []}
    done, doubt = split_lines(token, d.get("recipeIngredient") or [])
    if done:
        api("mealie", token, "PATCH", mealie_path(slug), {"recipeIngredient": d["recipeIngredient"]})
    return {"done": done, "doubt": doubt}


def clean_lines(token, slug, lines):
    """Save the lines someone corrected"""
    need_backup()
    _, d = api("mealie", token, "GET", mealie_path(slug))
    rows, n = {x["referenceId"]: x for x in d.get("recipeIngredient") or []}, 0
    for l in lines[:200]:
        x = rows.get(l.get("ref"))
        if not x or not is_plain(x) or line_text(x) != l.get("text"):
            raise Problem("'%s' was changed in Mealie in the meantime. Check the recipes again." % str(l.get("text"))[:60])
        new = {"quantity": amount(l.get("quantity")), **{k: tidy(str(l.get(k) or "")).replace("\n", " ")[:n] for k, n in (("unit", 60), ("food", 128), ("note", 500))}}
        if not new["food"]:
            raise Problem("Enter a food for '%s', or choose Leave as text." % l["text"][:60])
        if new["unit"] and not new["quantity"]:
            raise Problem("'%s' has a unit but no amount." % l["text"][:60])
        i = {"q": new["quantity"], "u": new["unit"], "f": new["food"], "n": new["note"]}
        x.update({k: v for k, v in mealie_row(token, i, x.get("originalText") or l["text"]).items() if k not in ("title", "referenceId")})
        n += 1
    api("mealie", token, "PATCH", mealie_path(slug), {"recipeIngredient": d["recipeIngredient"]})
    return {"done": n}


def best(items, prefer=()):
    """Of names that mean the same, the one to keep: a standard one, singular, lower case, with its hyphen"""
    plain_name = lambda n: " ".join(fold(n).replace("-", " ").split())
    return min(items, key=lambda x: (x["name"] not in prefer, x["name"] not in STD_UNITS, food_key(x["name"]) != plain_name(x["name"]), sum(c.isupper() for c in x["name"]), -x["name"].count("-"), len(x["name"]), str(x["id"])))


def twins(items, key, prefer=()):
    """Foods or units with the same name but for case, accents, plural or short form"""
    groups = {}
    for x in items:
        k = key(x["name"])
        if k:
            groups.setdefault(k, []).append(x)
    out = []
    for g in groups.values():
        if len(g) > 1:
            to = best(g, prefer)
            out.append({"to": {"id": to["id"], "name": to["name"]}, "from": [{"id": x["id"], "name": x["name"]} for x in g if x is not to]})
    return sorted(out, key=lambda x: x["to"]["name"].lower())


def known_unit(name):
    return unit_key(name) in STD_UNITS or any(u in UNITS or singular(u) in UNITS for u in re.split(r"[/.\s]+", name.lower()) if u)


def tandoor_line(x):
    unit, food = (x.get("unit") or {}).get("name") or "", (x.get("food") or {}).get("name") or ""
    n = float(x.get("amount") or 0)
    return " ".join(t for t in ("%g" % round(n, 2) if n else "", "[%s]" % unit if unit else "", food, "(%s)" % x["note"] if x.get("note") else "") if t)


REMARK = re.compile(r", |\(|^(?:juice|zest|rind) of$", re.I)
OPEN = ("food", "unit", "note")


def remarks(token):
    """Ingredients in Tandoor with a remark in the name of the food ("apple, diced"), and a unit that is one or none"""
    out = []
    for f in pages(token, "/api/food/"):
        if REMARK.search(f["name"]):
            for x in pages(token, "/api/ingredient/?food=%d" % f["id"]):
                new = dict(x)
                if x.get("unit") and not known_unit(x["unit"]["name"]):
                    continue
                fix_tandoor(new)
                if tandoor_line(new) != tandoor_line(x):
                    out.append((x, new))
    return out


def drop_unused(token, kind, i):
    """Delete a Tandoor food or unit that nothing uses any more"""
    _, d = api("tandoor", token, "GET", "/api/ingredient/?%s=%d&page_size=1" % (kind, i))
    if (d or {}).get("results") != []:
        return 0
    for what in ("cascading", "nulling", "protecting"):
        code, d = api("tandoor", token, "GET", "/api/%s/%d/%s/?cache=false" % (kind, i, what), ok=None)
        if code != 200 or not isinstance(d, dict) or d.get("results") != []:
            return 0
    return int(api("tandoor", token, "DELETE", "/api/%s/%d/" % (kind, i), ok=None)[0] == 204)


def wrong_units(token):
    """Units in Tandoor that are not units ("celery"), with what their lines would become"""
    out = []
    for u in pages(token, "/api/unit/"):
        if known_unit(u["name"]):
            continue
        lines = pages(token, "/api/ingredient/?unit=%d" % u["id"])
        show = []
        for x in lines[:3]:
            new = dict(x)
            fix_tandoor(new)
            show.append({"old": tandoor_line(x), "new": tandoor_line(new)})
        out.append({"id": u["id"], "name": u["name"], "count": len(lines), "lines": show})
    more = remarks(token)
    if more:
        out.append({"id": "remarks", "name": "Remarks in food names, moved to the note", "count": len(more), "lines": [{"old": tandoor_line(a), "new": tandoor_line(b)} for a, b in more[:3]]})
    return out


def clean_units(token, ids):
    need_backup()
    done, gone = 0, 0
    if "remarks" in ids:
        foods = set()
        for x, new in remarks(token):
            foods.add(x["food"]["id"])
            api("tandoor", token, "PATCH", "/api/ingredient/%d/" % x["id"], {k: new[k] for k in OPEN})
            done += 1
        for f in foods:
            drop_unused(token, "food", f)
    for i in [i for i in ids if i != "remarks"][:500]:
        i = int(i)
        code, u = api("tandoor", token, "GET", "/api/unit/%d/" % i, ok=(200, 404))
        if code == 404 or known_unit(u["name"]):
            continue
        foods = set()
        for x in pages(token, "/api/ingredient/?unit=%d" % i):
            if x.get("food"):
                foods.add(x["food"]["id"])
            fix_tandoor(x)
            if not x.get("food"):                        # nothing but an amount and this word: it is the food
                x["food"], x["unit"] = {"name": u["name"]}, None
            api("tandoor", token, "PATCH", "/api/ingredient/%d/" % x["id"], {k: x[k] for k in OPEN})
            done += 1
        gone += drop_unused(token, "unit", i)
        for f in foods:
            drop_unused(token, "food", f)
    return {"done": done, "gone": gone}


def clean_merge(tokens, sets):
    """Merge foods or units; checked against a fresh list, so only real twins are merged"""
    need_backup()
    done, errors, now = 0, [], {}
    for s in sets[:2000]:
        app, kind, to = s.get("app"), s.get("kind"), str(s.get("to"))
        if app not in tokens or kind not in ("foods", "units"):
            continue
        if (app, kind) not in now:
            now[app, kind] = {str(x["to"]["id"]): x for x in find_twins(tokens[app], app, kind)}
        g = now[app, kind].get(to)
        for x in g["from"] if g else []:
            try:
                if app == "mealie":
                    word = kind[:-1].capitalize()
                    api(app, tokens[app], "PUT", "/api/%s/merge" % kind, {"from" + word: x["id"], "to" + word: to})
                else:
                    api(app, tokens[app], "PUT", "/api/%s/%d/merge/%d/" % (kind[:-1], int(x["id"]), int(to)), {})
                done += 1
            except (Expired, Busy):
                raise
            except Problem as e:
                errors.append("%s: %s" % (x["name"], e))
    KNOWN.clear()
    return {"done": done, "errors": errors[:20]}


def find_twins(token, app, kind):
    if app == "mealie":
        _, d = api(app, token, "GET", "/api/%s?perPage=-1" % kind)
        items = (d or {}).get("items") or []
    else:
        items = pages(token, "/api/%s/" % kind[:-1])
    return twins(items, food_key if kind == "foods" else unit_key, KITCHEN.units if app == "tandoor" and kind == "units" else ())


def all_recipes(tokens, seen=None):
    """[{app, id, name, source, url, date}]; Tandoor lists no source, so its recipes are opened one by one"""
    out = []
    if "mealie" in tokens:
        _, me = api("mealie", tokens["mealie"], "GET", "/api/users/self")
        _, d = api("mealie", tokens["mealie"], "GET", "/api/recipes?perPage=-1")
        out += [{"app": "mealie", "id": x["slug"], "uid": x["id"], "name": x["name"], "source": x.get("orgURL") or "", "date": (x.get("createdAt") or "")[:10],
                 "url": "%s/g/%s/r/%s" % (PUBLIC["mealie"], (me or {}).get("groupSlug") or "home", x["slug"])} for x in (d or {}).get("items") or []]
    if "tandoor" in tokens:
        for x in pages(tokens["tandoor"], "/api/recipe/"):
            if seen is None or x["id"] not in seen:
                code, d = api("tandoor", tokens["tandoor"], "GET", "/api/recipe/%d/" % x["id"], ok=(200, 403, 404))
                if code != 200:
                    continue
                if seen is not None:
                    seen[x["id"]] = d.get("source_url") or ""
                source = d.get("source_url") or ""
            else:
                source = seen[x["id"]]
            out.append({"app": "tandoor", "id": x["id"], "name": x["name"], "source": source, "date": (x.get("created_at") or "")[:10], "url": "%s/recipe/%d" % (PUBLIC["tandoor"], x["id"])})
    return out


def same_posts(recipes):
    groups = {}
    for r in recipes:
        if r["source"]:
            groups.setdefault((r["app"], post_key(r["source"])), []).append(r)
    return [sorted(g, key=lambda r: r["date"]) for g in groups.values() if len(g) > 1]


def clean_check(tokens, seen):
    """Everything besides the ingredients"""
    recipes = all_recipes(tokens, seen)
    names = {}
    for r in recipes:
        if bad_name(r["name"]):
            names.setdefault((post_key(r["source"]) or "%s %s" % (r["app"], r["id"])), []).append(r)
    return {"twins": [dict(g, app=a, kind=k) for a in tokens for k in ("units", "foods") for g in find_twins(tokens[a], a, k)],
            "units": wrong_units(tokens["tandoor"]) if "tandoor" in tokens else [],
            "names": [{"name": g[0]["name"], "source": g[0]["source"], "recipes": [{k: r[k] for k in ("app", "id", "url")} for r in g]} for g in names.values()],
            "copies": same_posts(recipes)}


def clean_names(tokens, items):
    need_backup()
    done, errors = 0, []
    for x in items[:500]:
        name = tidy(str(x.get("name") or "")).replace("\n", " ")[:128]
        if not name:
            continue
        for r in x.get("recipes") or []:
            try:
                if r.get("app") == "mealie" and "mealie" in tokens:
                    api("mealie", tokens["mealie"], "PATCH", mealie_path(r["id"]), {"name": name})
                elif r.get("app") == "tandoor" and "tandoor" in tokens:
                    api("tandoor", tokens["tandoor"], "PATCH", "/api/recipe/%d/" % int(r["id"]), {"name": name})
                else:
                    continue
                done += 1
            except (Expired, Busy):
                raise
            except Problem as e:
                errors.append("%s: %s" % (name, "another recipe already has this name" if "exist" in str(e).lower() else e))
    return {"done": done, "errors": errors[:20]}


def clean_copies(tokens, keep, seen):
    """Of recipes from the same post, delete all but the chosen one. The groups are looked up again, so nothing else can be deleted."""
    need_backup()
    done, errors = 0, []
    chosen = {(k.get("app"), str(k.get("id"))) for k in keep}
    for g in same_posts(all_recipes(tokens, seen)):
        if len([r for r in g if (r["app"], str(r["id"])) in chosen]) != 1:
            continue
        for r in g:
            if (r["app"], str(r["id"])) in chosen:
                continue
            try:
                api(r["app"], tokens[r["app"]], "DELETE", mealie_path(r["id"]) if r["app"] == "mealie" else "/api/recipe/%d/" % r["id"])
                done += 1
            except (Expired, Busy):
                raise
            except Problem as e:
                errors.append("%s: %s" % (r["name"], e))
    return {"done": done, "errors": errors[:20]}


# --- a file with recipes that were cleaned up elsewhere: {"format": "recipe-cleanup", "recipes": [...]}
def apply_plan(tokens, rows, seen):
    """Which recipes the file means. A recipe that is to be dropped is only deleted from an app that has the one to keep."""
    live, jobs, missing = all_recipes(tokens, seen), [], []
    uid = {r["uid"]: r for r in live if r["app"] == "mealie"}
    post = {}
    for r in sorted(live, key=lambda r: r["date"]):
        if r["source"]:
            post.setdefault((r["app"], post_key(r["source"])), []).append(r)
    info = {x["id"]: x for x in rows}

    def find(app, x):
        found = post.get((app, post_key(x["source"])), [])
        if app == "mealie":
            r = uid.get(x["id"])
            if r and post_key(r["source"]) == post_key(x["source"]):
                return [r]
            return [] if x.get("drop") or len(found) != 1 else found
        k = info.get(x.get("drop"))
        if k and post_key(k["source"]) == post_key(x["source"]):          # two recipes from one post: the first is the one to keep
            return found[1:]
        return found[:1] if not k else found
    for x in rows:
        k = info.get(x.get("drop"))
        for app in tokens:
            mine = find(app, x)
            stays = [r for r in find(app, k) if r not in mine] if k else []
            if not mine and not k:
                missing.append({"app": app, "name": x["name"]})
            for r in mine:
                jobs.append({"recipe": x["id"], "app": app, "id": r["id"], "name": r["name"], "url": r["url"], "do": "delete" if stays else "update", "keep": k["name"] if stays else ""})
    return {"jobs": sorted(jobs, key=lambda j: j["do"] != "delete"), "missing": missing}


def fingerprint(name, description, rows, steps):
    """To notice changes made since the export. Names of foods and units are left out, because merging duplicates changes them."""
    flat = lambda t: " ".join((t or "").split())
    return hashlib.sha256(json.dumps([flat(name), flat(description), [["%g" % round(q or 0, 2), flat(n)] for q, n in rows], [flat(t) for t in steps]], ensure_ascii=False).encode()).hexdigest()[:16]


def apply_job(tokens, job, x, force):
    need_backup()
    app, do = job["app"], job["do"]
    token = tokens[app]
    path = mealie_path(job["id"]) if app == "mealie" else "/api/recipe/%d/" % int(job["id"])
    code, d = api(app, token, "GET", path, ok=(200, 404))
    if code == 404:
        return {"gone": True}
    if post_key(d.get("orgURL") if app == "mealie" else d.get("source_url")) != post_key(x["source"]):
        raise Problem("This is not the recipe the file means, so it was left alone.")
    if do == "delete":
        api(app, token, "DELETE", path)
        return {"deleted": True}
    rows = [{"q": float(i.get("quantity") or 0), "u": str(i.get("unit") or "")[:60], "f": str(i.get("food") or "")[:128], "n": str(i.get("note") or "")[:500],
             "title": str(i.get("title") or "")[:200], "text": str(i.get("original") or "")[:500]} for i in x["ingredients"][:200]]
    steps = [{"title": str(t.get("title") or "")[:200], "text": str(t["text"])[:5000]} for t in x["steps"][:200]]
    n = {k: str(v) for k, v in (x.get("nutrition") or {}).items() if v}
    name, desc, servings = str(x["name"])[:128], str(x.get("description") or "")[:5000], max(0, float(x.get("servings") or 0))
    label, notes = str(x.get("yield") or "")[:32], [{"title": str(t.get("title") or "")[:200], "text": str(t["text"])[:5000]} for t in (x.get("notes") or [])[:20]]
    if app == "mealie":
        now = fingerprint(d["name"], d.get("description"), [(i.get("quantity"), i.get("note")) for i in d.get("recipeIngredient") or []], [t["text"] for t in d.get("recipeInstructions") or []])
        if now == fingerprint(name, desc, [(i["q"], i["n"]) for i in rows], [t["text"] for t in steps]):
            return {"same": True}
        before = x.get("before") or []               # as exported, or as an earlier cleanup file left it
        if now not in ([before] if isinstance(before, str) else before) and not force:
            return {"changed": True}
        old = links(d.get("recipeIngredient"))
        new = [mealie_row(token, i, i["text"], i["title"], exact=True) for i in rows]
        patch = {"name": name, "description": desc, "recipeIngredient": new, "recipeInstructions": [dict(t, summary="", ingredientReferences=[]) for t in steps], "recipeServings": servings,
                 "recipeYieldQuantity": servings if label else 0, "recipeYield": label,
                 "nutrition": dict(d.get("nutrition") or {}, **{{"calories": "calories", "protein": "proteinContent", "carbs": "carbohydrateContent", "fat": "fatContent", "fiber": "fiberContent"}[k]: v for k, v in n.items()})}
        if notes:
            patch["notes"] = notes
        if name == d["name"]:
            patch.pop("name")
        try:
            api(app, token, "PATCH", path, patch)
        except (Expired, Busy):
            raise
        except Problem as e:
            if "exist" in str(e).lower() and "name" in patch:
                return {"taken": name}
            raise
        return {"done": True, "old": sorted(old - links(new))}
    # Tandoor keeps steps and ingredients that are merely left out, and their foods with them. So the old ones are written over, and what is left is deleted.
    spare = [t["id"] for t in d.get("steps") or []]
    mine = [i["id"] for t in d.get("steps") or [] for i in t.get("ingredients") or []]
    old = links(i for t in d.get("steps") or [] for i in t.get("ingredients") or [])
    new = []
    for i in rows:
        base = {"food": None, "unit": None, "amount": 0, "note": "", "is_header": False, "no_amount": False, "original_text": i["text"]}
        if i["title"]:
            new.append(dict(base, note=i["title"][:256], is_header=True, no_amount=True, original_text=""))
        new.append(dict(base, **tandoor_row(i)))
    want = [(i["food"] or {}).get("name") for i in new]
    text = [{"title": "", "text": "\n\n".join("**%s**\n\n%s" % (t["title"], t["text"]) if t["title"] else t["text"] for t in notes)}] if notes and not steps else steps
    todo = [{"name": t["title"][:128], "instruction": t["text"], "ingredients": [] if k else new, "time": 0, "order": k, "show_as_header": False, "show_ingredients_table": True} for k, t in enumerate(text)]
    blank = {"food": None, "unit": None, "amount": 0, "note": "", "is_header": True, "no_amount": True, "original_text": ""}
    more_rows, more_steps = mine[len(new):], spare[len(todo):]
    new += [dict(blank) for _ in more_rows]
    for k, i in enumerate(new):
        i.update({"order": k}, **({"id": mine[k]} if k < len(mine) else {}))
    todo += [{"name": "", "instruction": "", "ingredients": [], "time": 0, "order": len(todo) + k} for k in range(len(more_steps))]
    for k, t in enumerate(todo[:len(spare)]):
        t["id"] = spare[k]
    _, d = api(app, token, "PATCH", path, {"name": name, "description": facts_line(desc, n), "servings": max(1, round(servings)), "servings_text": label, "steps": todo})
    for kind, ids in (("ingredient", more_rows), ("step", more_steps)):
        for i in ids:
            api(app, token, "DELETE", "/api/%s/%d/" % (kind, i))
    got = [i for t in d["steps"] for i in t["ingredients"]]
    for i, w in zip(sorted(got, key=lambda i: i["order"]), want):         # Tandoor finds "Chia seeds" for "chia seeds"
        if w and i["food"]["name"] != w and i["food"]["name"].lower() == w.lower():
            api(app, token, "PATCH", "/api/food/%d/" % i["food"]["id"], {"name": w, "plural_name": KITCHEN.plural(w)}, ok=None)
    return {"done": True, "old": sorted(old - links(got))}


def links(rows):
    """The foods and units some ingredients use: 'foods ID', 'units ID'"""
    return {"%s %s" % (kind, i[one]["id"]) for i in rows or [] for kind, one in (("foods", "food"), ("units", "unit")) if i.get(one)}


def clean_unused(tokens, app, items):
    """Foods and units the replaced ingredients used: delete those that no recipe and no shopping list uses any more"""
    need_backup()
    gone, token, listed = 0, tokens[app], set()
    if app == "mealie":
        _, d = api(app, token, "GET", "/api/households/shopping/items?perPage=-1")
        listed = {x.get(k) for x in (d or {}).get("items") or [] for k in ("foodId", "unitId")}
    for x in items[:50]:
        kind, i = str(x).split()
        if kind not in ("foods", "units"):
            continue
        if app == "tandoor":
            gone += drop_unused(token, kind[:-1], int(i))
            continue
        i = str(uuid.UUID(i))
        rule = urllib.parse.quote('recipeIngredient.%sId = "%s"' % (kind[:-1], i))
        _, d = api(app, token, "GET", "/api/recipes?perPage=1&queryFilter=" + rule)
        if i not in listed and (d or {}).get("total") == 0:
            gone += int(api(app, token, "DELETE", "/api/%s/%s" % (kind, i), ok=None)[0] == 200)
    KNOWN.clear()
    return {"gone": gone}


def clean(path, s, data):
    t, seen = s["tokens"], s.setdefault("sources", {})
    if path == "state":
        return {"backup": backup_age()}
    if path == "list":
        need_backup()
        seen.clear()
        return clean_list(t)
    if path == "check":
        return clean_check(t, seen)
    if path in ("split", "lines"):
        if "mealie" not in t:
            raise Problem("Sign in to Mealie first.")
        return clean_split(t["mealie"], data["slug"]) if path == "split" else clean_lines(t["mealie"], data["slug"], data["lines"])
    if path == "merge":
        return clean_merge(t, data["sets"])
    if path == "units" and "tandoor" in t:
        return clean_units(t["tandoor"], data["ids"])
    if path == "names":
        return clean_names(t, data["items"])
    if path == "copies":
        return clean_copies(t, data["keep"], seen)
    if path == "plan":
        need_backup()
        seen.clear()
        return apply_plan(t, data["recipes"][:5000], seen)
    if path == "apply":
        return apply_job(t, data["job"], data["recipe"], data.get("force") is True)
    if path == "unused" and data["app"] in t:
        return clean_unused(t, data["app"], data["ids"])
    raise Problem("Not found")


# ---------------------------------------------------------------------------
# TERMINAL MODE  (the installer's menu runs this inside the container)
# stdin: user, password, target apps (one per line), then the text. After "login", user is @tokens and password its answer.
# ---------------------------------------------------------------------------
def to_doc(r, photo_url):
    bad = to_check(r)
    n = r["nutrition"]
    out = ["# Check the recipe, correct what is wrong, save and close the editor. Lines starting with # are ignored.",
           "# One ingredient or step per line. A line ending with : is a heading, such as  Crust:"]
    out += ["# !! " + b for b in bad]
    out += ["Name: " + r["name"], "Servings: " + r["servings"], "Source: " + r["source"], "Photo: " + photo_url,
            "Prep minutes: %s" % (r["prep"] or ""), "Cook minutes: %s" % (r["cook"] or ""),
            "Calories: " + n.get("calories", ""), "Protein: " + n.get("protein", ""), "Carbs: " + n.get("carbs", ""), "Fat: " + n.get("fat", ""), "Fiber: " + n.get("fiber", ""), "Tags:"]
    if r["tags"]:
        out.append("# hashtags found: " + ", ".join(r["tags"]))
    out += ["", "[Description]", r["description"], "", "[Ingredients]"] + r["ingredients"] + ["", "[Steps]"] + r["steps"]
    if r["leftover"] or bad:
        out += ["", "[Not used]"] + (r["leftover"] if not bad else r["caption"].split("\n"))
    return "\n".join(out) + "\n"


def from_doc(text):
    r, sec, photo = {"nutrition": {}, "ingredients": [], "steps": [], "tags": []}, "", ""
    desc = []
    for ln in text.split("\n"):
        ln = ln.strip()
        if ln.startswith("#"):
            continue
        m = re.match(r"^\[(description|ingredients|steps|not used)\]$", ln, re.I)
        if m:
            sec = m.group(1).lower()
        elif sec == "":
            k, _, v = ln.partition(":")
            k, v = k.strip().lower(), v.strip()
            if k in ("name", "servings", "source"):
                r[k] = v
            elif k == "photo":
                photo = v
            elif k in ("prep minutes", "cook minutes"):
                r[k.split()[0]] = v
            elif k in ("calories", "protein", "carbs", "fat", "fiber"):
                r["nutrition"][k] = v
            elif k == "tags":
                r["tags"] = [t.strip(" #") for t in v.split(",") if t.strip(" #")]
        elif sec == "description":
            desc.append(ln)
        elif sec in ("ingredients", "steps") and ln:
            r[sec].append(ln)
    r["description"] = "\n".join(desc).strip()
    return r, photo


def terminal(action):
    user, password, targets = (sys.stdin.readline().rstrip("\n") for _ in range(3))
    text = sys.stdin.read()
    targets = [t for t in targets.split() if t in APPS]
    if action == "split":
        for x in split_input(text):
            print(base64.b64encode(x["text"].encode()).decode(), x["source"] or "-")
        return 0
    tokens = {}
    if user == "@tokens":
        tokens = json.loads(base64.b64decode(password))
        targets = [t for t in targets if t in tokens]
    for app in targets if user != "@tokens" else []:
        tok = sign_in(app, user, password)
        if tok:
            tokens[app] = tok
        else:
            print("%s did not accept that user name and password." % TITLE[app], file=sys.stderr)
            return 4
    if action == "login":
        print(base64.b64encode(json.dumps(tokens).encode()).decode())
        return 0
    if action in ("read", "readnew", "readall"):         # readnew: only for the target apps that do not have it yet; readall: do not mention them
        wanted = {t: tokens[t] for t in targets}
        m = LINK.search(text)
        if action == "readnew" and m:
            copies = saved_copies(wanted, post_url(m.group(0)))
            if {c["app"] for c in copies} >= set(wanted):
                print(", ".join(describe(copies)))
                return 5
        r, _ = read_input(text, tokens)
        copies = saved_copies(wanted, r["source"])
        have = {c["app"] for c in copies}
        if action == "readnew" and have >= set(wanted):
            print(", ".join(describe(copies)))
            return 5
        if action == "read":
            for d in describe(copies):
                print("Already saved: " + d, file=sys.stderr)
        elif action == "readnew":
            print("# save to: " + " ".join(t for t in targets if t not in have))
        if r["leftover"]:
            print("# lines not used: %d" % len(r["leftover"]))
        sys.stdout.write(to_doc(r, r["image"]))
        return 3 if to_check(r) else 0
    r, photo_url = from_doc(text)
    results = save_all(tokens, targets, check_recipe(r), fetch_photo(photo_url), replace=action == "replace")
    for x in results:
        if x.get("error"):
            print(x["error"], file=sys.stderr)
        else:
            print("%s in %s: %s" % ("Replaced" if x["replaced"] else "Saved", x["title"], x["url"]))
            for w in x["warnings"]:
                print("%s: %s" % (x["title"], w), file=sys.stderr)
    return 4 if any(x.get("expired") for x in results) else 1 if any(x.get("error") for x in results) else 0


# ---------------------------------------------------------------------------
# WEB SERVER
# ---------------------------------------------------------------------------
SESSIONS, FAILS, LOCK = {}, {}, threading.Lock()
SESSION_DAYS = 14


def throttle(ip, failed=False):
    now = time.time()
    with LOCK:
        for k in [k for k, v in FAILS.items() if v[-1] < now - 600]:
            del FAILS[k]
        if failed:
            FAILS.setdefault(ip, []).append(now)
        return len([t for t in FAILS.get(ip, []) if t > now - 600]) >= 10


class Handler(http.server.BaseHTTPRequestHandler):
    server_version, sys_version, protocol_version = "recipe-importer", "", "HTTP/1.1"
    timeout = 60

    def log_message(self, fmt, *args):
        print("%s %s" % (self.client_ip(), re.sub(r"\?\S*", "", fmt % args)), flush=True)

    def client_ip(self):
        xff = self.headers.get("X-Forwarded-For", "") if getattr(self, "headers", None) else ""
        return xff.split(",")[-1].strip() if TRUST_XFF and xff else self.client_address[0]

    def send(self, code, body, ctype="application/json", extra=()):
        if not isinstance(body, bytes):
            body = json.dumps(body).encode() if ctype == "application/json" else body.encode()
        self.send_response(code)
        for k, v in (("Content-Type", ctype + "; charset=utf-8"), ("Content-Length", str(len(body))), ("Cache-Control", "no-store"),
                     ("X-Content-Type-Options", "nosniff"), ("Referrer-Policy", "no-referrer"),
                     ("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; manifest-src 'self'; form-action 'none'; base-uri 'none'; frame-ancestors 'none'"), *extra):
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def session(self):
        c = http.cookies.SimpleCookie()
        try:
            c.load(self.headers.get("Cookie", ""))
        except http.cookies.CookieError:
            pass
        sid = c["mt_import"].value if "mt_import" in c else ""
        with LOCK:
            for k in [k for k, v in SESSIONS.items() if v["until"] < time.time()]:
                del SESSIONS[k]
            return sid, SESSIONS.get(sid)

    def state(self, s):
        try:
            with open(NOTICE, encoding="utf-8") as f:
                notice = f.read(1000).strip()
        except OSError:
            notice = ""
        return {"version": VERSION, "delay": DELAY, "user": s["user"] if s else "", "notice": notice if s else "",
                "apps": [{"id": a, "title": TITLE[a], "on": bool(s and a in s["tokens"])} for a in APPS]}

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        if path == "/api/state":
            self.send(200, self.state(self.session()[1]))
        elif path == "/health":
            self.send(200, {"ok": True})
        elif path in FILES:
            self.send(200, FILES[path][1], FILES[path][0])
        else:
            self.send(404, {"error": "Not found"})

    def do_POST(self):
        try:
            size = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            size = -1
        # The custom header cannot be sent from another website without permission, which is never given
        if size < 0 or size > MAX_BODY or self.headers.get("X-Requested-With") != "recipe-importer":
            self.close_connection = True
            return self.send(413 if size > MAX_BODY else 400, {"error": "Request refused."})
        try:
            data = json.loads(self.rfile.read(size) or b"{}")
            if not isinstance(data, dict):
                raise ValueError
        except ValueError:
            return self.send(400, {"error": "Request not understood."})
        sid, s = self.session()
        path = urllib.parse.urlsplit(self.path).path
        try:
            if path == "/api/login":
                return self.login(sid, s, data)
            if not s:
                return self.send(401, {"error": "Please sign in."})
            if path == "/api/logout":
                with LOCK:
                    SESSIONS.pop(sid, None)
                return self.send(200, self.state(None))
            if path == "/api/split":
                return self.send(200, {"items": split_input(str(data.get("text") or ""))})
            if path == "/api/read":
                text = str(data.get("text") or "")
                # one of several links: apps that have the recipe already are left out, before Instagram is asked
                wanted = {a: t for a, t in s["tokens"].items() if a in (data.get("batch") or [])}
                m = LINK.search(text)
                if data.get("batch") and not wanted:
                    raise Problem("Choose at least one app you are signed in to.")
                mode = data.get("mode") or "skip"
                if wanted and m and mode == "skip":
                    copies = saved_copies(wanted, post_url(m.group(0)))
                    if {c["app"] for c in copies} >= set(wanted):
                        return self.send(200, {"known": describe(copies)})
                r, photo = read_input(text, s["tokens"], data.get("units") != "caption")
                r["photo"] = "data:image/%s;base64,%s" % (sniff(photo), base64.b64encode(photo).decode()) if photo else ""
                copies = saved_copies(s["tokens"], r["source"])
                r["problems"], r["duplicates"] = to_check(r), describe(copies)
                r["targets"] = list(wanted)
                if wanted and mode == "skip":
                    r["targets"] = [a for a in wanted if a not in {c["app"] for c in copies}]
                    if not r["targets"]:
                        return self.send(200, {"known": describe([c for c in copies if c["app"] in wanted])})
                return self.send(200, r)
            if path.startswith("/api/clean/"):
                return self.send(200, clean(path[11:], s, data))
            if path == "/api/save":
                targets = [a for a in APPS if a in (data.get("targets") or [])]
                if not targets:
                    raise Problem("Choose at least one app to save to.")
                photo = b""
                if data.get("photo"):
                    m = re.match(r"data:image/[\w+.-]+;base64,(.+)$", str(data["photo"]), re.S)
                    try:
                        photo = base64.b64decode(m.group(1), validate=True) if m else b""
                    except ValueError:
                        photo = b""
                    if not sniff(photo) or len(photo) > MAX_IMAGE:
                        raise Problem("The photo must be a JPEG, PNG, GIF or WebP file of at most 8 MB.")
                results = save_all(s["tokens"], targets, check_recipe(data.get("recipe") or {}), photo, replace=data.get("replace") is True)
                for x in results:
                    if x.get("expired"):
                        s["tokens"].pop(x["app"], None)
                return self.send(200, {"results": results, "state": self.state(s)})
            return self.send(404, {"error": "Not found"})
        except Expired as e:
            if s:
                s["tokens"].pop(e.app, None)
            self.send(409, {"error": str(e), "state": self.state(s)})
        except Busy as e:
            self.send(429, {"error": str(e)})
        except Problem as e:
            self.send(422, {"error": str(e)})
        except (KeyError, TypeError, ValueError, AttributeError, IndexError) as e:
            print("unexpected: %s: %s" % (type(e).__name__, e), flush=True)
            self.send(500, {"error": "Something in the answer was not as expected. The importer's log has the details."})

    def login(self, sid, s, data):
        ip = self.client_ip()
        if throttle(ip):
            return self.send(429, {"error": "Too many attempts. Wait ten minutes."})
        user, password = str(data.get("user") or "").strip(), str(data.get("password") or "")
        want = [a for a in APPS if data.get("app") in (None, "", a)]
        if not user or not password:
            raise Problem("Enter your user name and password.")
        tokens, errors = {}, []
        for a in want:
            try:
                tok = sign_in(a, user, password)
                if tok:
                    tokens[a] = tok
            except Problem as e:
                errors.append(str(e))
        if not tokens:
            throttle(ip, failed=True)
            return self.send(403, {"error": " ".join(errors) or "%s did not accept that user name and password." % " and ".join(TITLE[a] for a in want)})
        with LOCK:
            old = SESSIONS.pop(sid, None) if s else None
            sid = secrets.token_urlsafe(32)
            s = SESSIONS[sid] = {"user": old["user"] if old else user, "tokens": {**(old["tokens"] if old else {}), **tokens}, "until": time.time() + SESSION_DAYS * 86400}
        secure = "; Secure" if self.headers.get("X-Forwarded-Proto", "").split(",")[0].strip() == "https" else ""
        self.send(200, self.state(s), extra=[("Set-Cookie", "mt_import=%s; Path=/; HttpOnly; SameSite=Lax; Max-Age=%d%s" % (sid, SESSION_DAYS * 86400, secure))])


PAGE = """<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Recipe importer</title><link rel="stylesheet" href="/app.css"><link rel="icon" href="/icon.svg"><link rel="manifest" href="/manifest.webmanifest">
<meta name="theme-color" content="#1f5c4d"></head><body>
<header><h1>Recipe importer</h1><nav id="who" hidden><span id="apps"></span><button id="logout" class="link" type="button">Sign out</button></nav></header>
<main>
<p id="notice" class="bar warn" role="status" hidden></p>
<p id="error" class="bar bad" role="alert" hidden></p>
<section id="login" hidden><h2 id="loginTitle">Sign in</h2><p id="loginHelp"></p>
<form id="loginForm"><label>User name or email<input id="user" autocomplete="username" autocapitalize="none" required></label>
<label>Password<input id="password" type="password" autocomplete="current-password" required></label>
<div class="row"><button>Sign in</button><button id="loginCancel" class="quiet" type="button" hidden>Cancel</button></div></form></section>
<section id="paste" hidden><h2>Instagram links or a caption</h2>
<form id="readForm"><textarea id="text" rows="5" aria-label="Instagram links or a caption" placeholder="https://www.instagram.com/reel/..."></textarea>
<div class="row"><button>Read recipe</button><span class="hint">Several links: one per line. If a link alone does not work, paste its caption below it.</span></div>
<label class="inline">Amounts <select id="units"><option value="us">US: cups, ounces, °F</option><option value="caption">As in the caption</option></select></label></form></section>
<section id="toClean" hidden><h2>Recipes you already have</h2><p class="hint">Split ingredients into amount, unit and food, and fix duplicates, wrong units and bad names.</p><div class="row"><button id="openClean" class="quiet" type="button">Clean up recipes</button></div></section>
<div id="clean" hidden>
<section><h2>Clean up recipes</h2><p id="backup" class="bar"></p>
<p id="cleanHelp" class="hint">Splits every Mealie ingredient that is still plain text. Clear lines are saved at once; you check the doubtful ones. After that it lists duplicates, wrong units and bad names, and changes those only when you say so.</p>
<progress id="cleanBar" value="0" max="1" aria-label="Recipes done" hidden></progress><p id="cleanStatus" role="status"></p>
<div class="row"><button id="cleanStart" type="button">Start</button><button id="cleanStop" class="quiet" type="button" hidden>Stop</button><button id="cleanEnd" class="quiet" type="button">Back to import</button></div></section>
<section id="fileBox"><h2>Apply a cleaned-up recipe file</h2><p class="hint">Changes the recipes named in the file in place: photos, tags, ratings and meal plans stay. You see what will happen before anything changes. Recipes you edited in Mealie since the export are left alone; in Tandoor, edits to these recipes are replaced.</p>
<div class="row"><label class="file">Choose file<input id="cleanFile" type="file" accept=".json,application/json"></label></div><div id="plan"></div></section>
<div id="parts"></div></div>
<section id="batch" hidden><h2 id="batchTitle" role="status"></h2><progress id="bar" value="0" max="1" aria-label="Links done"></progress>
<fieldset id="batchTargets"><legend>Save to</legend></fieldset><fieldset id="batchMode"><legend>Recipes I already have</legend><label><input type="radio" name="mode" value="skip" checked> Skip</label><label><input type="radio" name="mode" value="replace"> Replace</label></fieldset><p id="batchHelp" class="hint"></p>
<div class="row"><button id="start" type="button">Start</button><button id="retry" class="quiet" type="button" hidden>Retry failed links</button><button id="stop" class="quiet" type="button" hidden>Stop</button><button id="batchEnd" class="quiet" type="button">Start over</button></div>
<ol id="items"></ol></section>
<section id="done" hidden><h2>Result</h2><ul id="results"></ul><div class="row"><button id="again" type="button">Import another</button></div></section>
<form id="edit" hidden>
<h2 id="fixTitle" hidden></h2><p id="problems" class="bar warn" hidden></p><div id="dupBox" class="bar warn" hidden><p id="dups"></p><label><input type="radio" name="dup" value="replace"> Replace it, including any changes made to it</label><label><input type="radio" name="dup" value="copy"> Save another copy</label></div>
<div class="cols"><div>
<label>Name<input id="name" maxlength="250"></label>
<div class="grid"><label>Servings<input id="servings"></label><label>Prep, minutes<input id="prep" inputmode="numeric"></label><label>Cook, minutes<input id="cook" inputmode="numeric"></label></div>
<label>Ingredients <small>one per line; a line ending with : is a heading</small><textarea id="ingredients" rows="12"></textarea></label>
<label>Steps <small>one per line</small><textarea id="steps" rows="12"></textarea></label>
<label>Description<textarea id="description" rows="3"></textarea></label>
<div class="grid"><label>Calories<input id="calories" inputmode="decimal"></label><label>Protein, g<input id="protein" inputmode="decimal"></label><label>Carbs, g<input id="carbs" inputmode="decimal"></label><label>Fat, g<input id="fat" inputmode="decimal"></label><label>Fiber, g<input id="fiber" inputmode="decimal"></label></div>
<label>Tags <small>separated by commas</small><input id="tags"></label><button id="useTags" class="link" type="button" hidden></button>
<label>Source<input id="source"></label>
</div><aside>
<div id="photoBox"><img id="photo" alt="Recipe photo" hidden><div class="row"><label class="file">Choose photo<input id="file" type="file" accept="image/jpeg,image/png,image/webp,image/gif"></label><button id="noPhoto" class="link" type="button" hidden>Remove photo</button></div></div>
<h3>Not used</h3><p id="leftover" class="orig"></p>
<h3>Original caption</h3><p id="caption" class="orig"></p>
</aside></div>
<div class="save"><fieldset id="targets"><legend>Save to</legend></fieldset><button id="saveBtn">Save recipe</button><button id="cancel" class="quiet" type="button">Start over</button><button id="halt" class="link" type="button" hidden>Stop</button></div>
</form>
</main><footer id="foot"></footer><script src="/app.js"></script></body></html>"""

CSS = """:root{--bg:#f4f6f4;--card:#fff;--ink:#1c2522;--dim:#5b6863;--line:#cfd8d3;--main:#1f5c4d;--on:#fff;--warn:#fff1cc;--wi:#5c4300;--bad:#fbdedb;--bi:#7c1c13;--ok:#dcefe5;--oi:#17493a}
@media(prefers-color-scheme:dark){:root{--bg:#141a18;--card:#1d2523;--ink:#e6ece9;--dim:#9fada7;--line:#3a4642;--main:#7cc9b3;--on:#10201b;--warn:#4a3a0c;--wi:#ffe6a3;--bad:#51201b;--bi:#ffc9c3;--ok:#1f3f34;--oi:#bfe8d8}}
*{box-sizing:border-box}[hidden]{display:none!important}
body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.5 system-ui,sans-serif}
header{display:flex;flex-wrap:wrap;gap:.25rem 1rem;align-items:center;justify-content:space-between;padding:.75rem 1rem;background:var(--card);border-bottom:1px solid var(--line)}
h1{font-size:1.15rem;margin:0}h2{font-size:1.1rem;margin:0 0 .5rem}h3{font-size:.95rem;margin:1.25rem 0 .25rem}
#apps{display:flex;flex-wrap:wrap;gap:.25rem 1rem}nav{display:flex;flex-wrap:wrap;gap:.75rem;align-items:center;font-size:.9rem;color:var(--dim)}
main{max-width:70rem;margin:0 auto;padding:1rem}section{max-width:44rem;background:var(--card);border:1px solid var(--line);border-radius:8px;padding:1rem;margin-bottom:1rem}
label{display:block;margin:0 0 .85rem;font-weight:600;font-size:.92rem}small{font-weight:400;color:var(--dim)}
input,textarea{display:block;width:100%;margin-top:.25rem;padding:.55rem .65rem;font:inherit;font-weight:400;color:var(--ink);background:var(--card);border:1px solid var(--line);border-radius:6px}
textarea{resize:vertical;line-height:1.55}
:focus-visible{outline:2px solid var(--main);outline-offset:1px}
button,.file{font:inherit;font-weight:600;min-height:2.75rem;padding:.5rem 1rem;border-radius:6px;border:1px solid var(--main);background:var(--main);color:var(--on);cursor:pointer}
button:disabled{opacity:.6;cursor:wait}.quiet,.file{background:transparent;color:var(--main)}.link{background:none;border:0;color:var(--main);padding:.25rem;text-decoration:underline;font-weight:400}
.file{display:inline-flex;align-items:center;margin:0;position:relative}.file input{position:absolute;inset:0;opacity:0;cursor:pointer;margin:0}.file:focus-within{outline:2px solid var(--main);outline-offset:1px}
.row{display:flex;flex-wrap:wrap;gap:.5rem .75rem;align-items:center;margin-top:.6rem}.hint{color:var(--dim);font-size:.9rem}
.bar{padding:.65rem .85rem;border-radius:6px;margin:0 0 1rem}.warn{background:var(--warn);color:var(--wi)}.bad{background:var(--bad);color:var(--bi)}.good{background:var(--ok);color:var(--oi)}
.cols{display:grid;grid-template-columns:minmax(0,3fr) minmax(0,2fr);gap:1.5rem}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(7rem,1fr));gap:0 .75rem;align-items:end}
#photo{display:block;max-width:100%;max-height:20rem;border-radius:6px}.orig{white-space:pre-wrap;overflow-wrap:anywhere;font-size:.9rem;color:var(--dim);margin:0;user-select:text}
.save{position:sticky;bottom:0;display:flex;flex-wrap:wrap;gap:.5rem 1rem;align-items:center;background:var(--bg);border-top:1px solid var(--line);padding:.75rem 0}
fieldset{border:0;margin:0;padding:0;display:flex;flex-wrap:wrap;gap:0 1rem;align-items:center}legend{float:left;font-weight:600;margin-right:1rem}
fieldset label{display:flex;gap:.4rem;align-items:center;margin:0;min-height:2.75rem;font-weight:400}fieldset input{width:1.15rem;height:1.15rem;margin:0}
progress{display:block;width:100%;height:.6rem;accent-color:var(--main);margin:.25rem 0 .75rem}
#items{margin:1rem 0 0;padding:0;list-style:none}#items li{border-top:1px solid var(--line);padding:.6rem 0;overflow-wrap:anywhere}#items .st{display:block;font-size:.9rem;color:var(--dim)}#items li.bad{background:none}#items li.bad .st{color:var(--bi);background:var(--bad);border-radius:6px;padding:.3rem .55rem;margin-top:.25rem}#items .now{font-weight:600;color:var(--main)}#items button{min-height:2.5rem;font-size:.92rem}
#dups{margin:0 0 .35rem}#dupBox label{display:flex;gap:.5rem;align-items:center;margin:0;min-height:2.5rem;font-weight:400}#dupBox input{width:1.15rem;height:1.15rem;margin:0;flex:none}
#parts section{max-width:none}#parts ul{margin:.5rem 0;padding:0;list-style:none}#parts li{border-top:1px solid var(--line);padding:.6rem 0;overflow-wrap:anywhere}#parts .was{margin:0 0 .35rem;font-weight:600}#parts .sub{color:var(--dim);font-size:.9rem;font-weight:400}
.line{display:grid;grid-template-columns:6rem 8rem minmax(0,2fr) minmax(0,3fr) auto;gap:0 .6rem;align-items:end}.line label{margin:0;font-weight:400}.pick{display:flex;gap:.55rem;align-items:flex-start;margin:0;font-weight:400;min-height:2.25rem}.pick input{width:1.15rem;height:1.15rem;margin:.2rem 0 0;flex:none}.off{opacity:.55}
select{font:inherit;color:var(--ink);background:var(--card);border:1px solid var(--line);border-radius:6px;padding:.5rem .65rem;min-height:2.75rem}.inline{display:flex;flex-wrap:wrap;gap:.35rem .75rem;align-items:center;margin:.75rem 0 0}details{margin:.35rem 0 .75rem}summary{cursor:pointer;min-height:2rem;color:var(--main)}#plan ul{margin:.5rem 0;padding-left:1.25rem}#plan li{overflow-wrap:anywhere}
a{color:var(--main)}footer{text-align:center;color:var(--dim);font-size:.85rem;padding:1rem}
@media(max-width:48rem){.line{grid-template-columns:1fr 1fr}.line label:nth-child(n+3){grid-column:1/-1}.cols{grid-template-columns:minmax(0,1fr)}}"""

JS = r"""'use strict';
const $=id=>document.getElementById(id);let st={apps:[]},photo='',loginApp='',busy=false,batch=null,fixing=null,cleaning=false;
const show=(id,on)=>{$(id).hidden=!on};
function msg(id,t){$(id).textContent=t||'';show(id,!!t)}
async function post(path,data){let r;try{r=await fetch(path,{method:'POST',headers:{'Content-Type':'application/json','X-Requested-With':'recipe-importer'},body:JSON.stringify(data||{})})}
 catch(e){throw new Error('The importer does not answer. Check your connection and try again.')}
 let d={};try{d=await r.json()}catch(e){}
 if(d.state)state(d.state);if(r.status===401){st.user='';view()}
 if(!r.ok){const e=new Error(d.error||'Error '+r.status);e.signin=r.status===401||r.status===409;e.pause=r.status===429;throw e}return d}
async function work(btn,label,fn){if(busy)return;busy=true;const old=btn.textContent;btn.textContent=label;btn.disabled=true;msg('error','');
 try{await fn()}catch(e){msg('error',e.message);window.scrollTo(0,0)}finally{busy=false;btn.textContent=old;btn.disabled=false}}
function state(s){st=s;view()}
function view(){const on=!!st.user;show('who',on);show('login',!on||!!loginApp);show('paste',on&&!batch&&!cleaning);show('toClean',on&&!batch&&!cleaning);show('clean',on&&cleaning);show('batch',on&&!!batch);if(!on){show('done',false)}
 msg('notice',st.notice);$('foot').textContent='Recipe importer '+st.version;
 const names=st.apps.map(a=>a.title);const la=st.apps.find(a=>a.id===loginApp);
 $('loginTitle').textContent=la?'Sign in to '+la.title:'Sign in';
 $('loginHelp').textContent=la?'':'Use your '+names.join(' or ')+' account.';show('loginCancel',!!la);
 const box=$('apps');box.textContent='';st.apps.forEach(a=>{if(a.on){const s=document.createElement('span');s.textContent=a.title+' connected';box.append(s)}
  else{const b=document.createElement('button');b.type='button';b.className='link';b.textContent='Sign in to '+a.title;b.onclick=()=>{loginApp=a.id;view();$('user').focus()};box.append(b)}});
 ['targets','batchTargets'].forEach(id=>{const t=$(id),pref=prefs(),was=Object.fromEntries([...t.querySelectorAll('input[data-on]')].map(i=>[i.value,i.checked]));t.querySelectorAll('label').forEach(x=>x.remove());
 st.apps.forEach(a=>{const l=document.createElement('label'),i=document.createElement('input');i.type='checkbox';i.value=a.id;i.disabled=!a.on;if(a.on)i.dataset.on=1;i.checked=a.on&&(was[a.id]??pref[a.id]??true);l.append(i,a.title+(a.on?'':' (not signed in)'));t.append(l)})})}
function prefs(){try{return JSON.parse(localStorage.getItem('targets')||'{}')}catch(e){return{}}}
function keep(targets){try{localStorage.setItem('targets',JSON.stringify({...prefs(),...Object.fromEntries(st.apps.filter(a=>a.on).map(a=>[a.id,targets.includes(a.id)]))}))}catch(e){}}
const chosen=id=>[...$(id).querySelectorAll('input:checked')].map(i=>i.value);
$('loginForm').onsubmit=e=>{e.preventDefault();work(e.submitter||e.target.querySelector('button'),'Signing in...',async()=>{const s=await post('/api/login',{user:$('user').value,password:$('password').value,app:loginApp});$('password').value='';loginApp='';state(s);setTimeout(shared)})};
$('loginCancel').onclick=()=>{loginApp='';msg('error','');view()};
$('logout').onclick=()=>work($('logout'),'Signing out...',async()=>{state(await post('/api/logout'));reset()});
function tick(){const p=prefs();['targets','batchTargets'].forEach(id=>$(id).querySelectorAll('input[data-on]').forEach(i=>i.checked=p[i.value]??true))}
function reset(){batch=null;fixing=null;show('fixTitle',false);$('cancel').textContent='Start over';view();tick();show('edit',false);show('done',false);$('text').value='';msg('error','');setPhoto('')}
function setPhoto(p){photo=p;show('photo',!!p);show('noPhoto',!!p);if(p)$('photo').src=p;else $('photo').removeAttribute('src');$('file').value=''}
const F=['name','servings','description','source'];
$('readForm').onsubmit=e=>{e.preventDefault();work(e.submitter||e.target.querySelector('button'),'Reading...',async()=>{const text=$('text').value,s=await post('/api/split',{text});
 if(s.items.length>1){openBatch(s.items);return}
 fill(await post('/api/read',{text,units:units()}))})};
const units=()=>$('units').value;$('units').onchange=()=>{try{localStorage.setItem('units',units())}catch(e){}};try{$('units').value=localStorage.getItem('units')==='caption'?'caption':'us'}catch(e){}
function fill(r){F.forEach(k=>$(k).value=r[k]||'');['prep','cook'].forEach(k=>$(k).value=r[k]||'');['calories','protein','carbs','fat','fiber'].forEach(k=>$(k).value=(r.nutrition||{})[k]||'');
 $('ingredients').value=r.ingredients.join('\n');$('steps').value=r.steps.join('\n');$('tags').value='';
 const u=$('useTags');show('useTags',r.tags.length>0);u.textContent='Use the hashtags: '+r.tags.join(', ');u.onclick=()=>{$('tags').value=r.tags.join(', ');show('useTags',false)};
 $('leftover').textContent=[...r.leftover,...(r.extra.length?[(r.leftover.length?'\n':'')+'Left out on purpose:',...r.extra]:[])].join('\n')||'Everything was placed.';$('caption').textContent=r.caption;setPhoto(r.photo);
 msg('problems',r.problems.length?r.problems.join(' ')+' Correct it below; the original caption is beside or under the form.':'');
 $('dups').textContent='Already saved from this link: '+r.duplicates.join(', ');show('dupBox',r.duplicates.length>0);document.querySelectorAll('#dupBox label').forEach(l=>l.hidden=false);document.querySelectorAll('input[name=dup]').forEach(i=>i.checked=false);
 show('done',false);show('edit',true);$('edit').scrollIntoView({block:'start'})}
$('file').onchange=()=>{const f=$('file').files[0];if(!f)return;if(f.size>8*1024*1024){msg('error','The photo must be at most 8 MB.');return}const r=new FileReader();r.onload=()=>setPhoto(r.result);r.readAsDataURL(f)};
$('noPhoto').onclick=()=>setPhoto('');
$('cancel').onclick=()=>{if(fixing){fixing('skip');return}reset();window.scrollTo(0,0)};$('again').onclick=()=>{reset();$('text').focus()};
$('edit').onsubmit=e=>{e.preventDefault();const targets=chosen('targets'),dup=document.querySelector('input[name=dup]:checked');if(!fixing&&!$('dupBox').hidden&&!dup){msg('error','You already have this recipe. Choose Replace or Save another copy.');window.scrollTo(0,0);return}const replace=fixing?batch.mode==='replace':!!dup&&dup.value==='replace';
 work($('saveBtn'),'Saving...',async()=>{const v=k=>$(k).value;const recipe={nutrition:{}};[...F,'prep','cook','ingredients','steps'].forEach(k=>recipe[k]=v(k));['calories','protein','carbs','fat','fiber'].forEach(k=>recipe.nutrition[k]=v(k));recipe.tags=v('tags').split(',').map(s=>s.trim()).filter(Boolean);
 const d=await post('/api/save',{recipe,targets,photo,replace});
 if(fixing){const it=batch.now;note(it,d.results);d.results.forEach(x=>{if(!x.error){const i=$('targets').querySelector('input[value='+x.app+']');if(i)i.checked=false}});
  const bad=d.results.filter(x=>x.error);if(bad.some(x=>x.expired)){fixing('signin');return}if(bad.length)throw new Error(bad.map(x=>x.error).join(' '));fixing('saved');return}
 keep(targets);
 const ul=$('results');ul.textContent='';let bad=0;d.results.forEach(x=>{const li=document.createElement('li');if(x.error){bad++;li.textContent=x.error}else{const a=document.createElement('a');a.href=x.url;a.target='_blank';a.rel='noopener';a.textContent='Open in '+x.title;li.append(x.replaced?'Replaced. ':'Saved. ',a);x.warnings.forEach(w=>li.append(' Note: '+w+'.'))}ul.append(li);
  if(!x.error){const i=$('targets').querySelector('input[value='+x.app+']');if(i)i.checked=false}});
 show('done',true);if(!bad){show('edit',false)}window.scrollTo(0,0)})};
// ---- clean up: ingredients of all recipes first, then the lists that need a decision
let halt=false;const plural=(n,w)=>n+' '+w+(n===1?'':'s');
async function backupLine(){const b=(await post('/api/clean/state')).backup,p=$('backup'),ok=b!==null&&b<86400;p.className='bar '+(ok?'good':'warn');
 p.textContent=ok?'Last backup: '+(b<120?'just now':b<7200?Math.round(b/60)+' minutes ago':Math.round(b/3600)+' hours ago')+'. You can go back to it.':'Make a backup first. On the host, run: sudo mealie-tandoor --clean-recipes';$('cleanStart').disabled=!ok;return ok}
function openClean(){cleaning=true;show('edit',false);show('done',false);$('parts').textContent='';$('plan').textContent='';$('cleanStatus').textContent='';show('cleanBar',false);$('cleanStart').textContent='Start';view();window.scrollTo(0,0);backupLine().catch(e=>msg('error',e.message))}
$('openClean').onclick=openClean;$('cleanEnd').onclick=()=>{cleaning=false;msg('error','');history.replaceState(null,'','/');view();window.scrollTo(0,0)};$('cleanStop').onclick=()=>{halt=true};
document.addEventListener('visibilitychange',()=>{if(!document.hidden&&cleaning&&!busy&&st.user)backupLine().catch(()=>{})});
function part(title,help){const s=el('section');s.append(el('h2',title));if(help)s.append(el('p',help,'hint'));$('parts').append(s);return s}
function finish(s,btn,fn){const row=el('div','','row'),b=el('button',btn),n=el('span','','hint');b.type='button';n.setAttribute('role','status');row.append(b,n);s.append(row);
 b.onclick=()=>work(b,'Saving...',async()=>{const d=await fn(n);if(d){s.querySelectorAll('ul').forEach(x=>x.remove());b.remove();n.textContent=d.text;(d.errors||[]).forEach(e=>s.append(el('p',e,'bar bad')))}})}
$('cleanStart').onclick=()=>work($('cleanStart'),'Working...',async()=>{if(!await backupLine())return;halt=false;$('parts').textContent='';show('cleanStop',true);show('cleanEnd',false);show('cleanBar',true);const bar=$('cleanBar'),say=t=>$('cleanStatus').textContent=t;let done=0,at=0;const doubt=[],failed=[];
 try{say('Listing your recipes...');const all=await post('/api/clean/list'),M=all.mealie;bar.value=0;bar.max=M.length||1;
  for(const r of M){if(halt)break;say('Recipe '+(at+1)+' of '+M.length+': '+r.name);
   try{const d=await post('/api/clean/split',{slug:r.id});done+=d.done;if(d.doubt.length)doubt.push({r,lines:d.doubt})}catch(e){if(e.signin||e.pause)throw e;failed.push(r.name+': '+e.message)}bar.value=++at}
  const lines=doubt.reduce((n,x)=>n+x.lines.length,0);if(lines)doubtful(doubt,lines);if(failed.length){const s=part(plural(failed.length,'recipe')+' could not be read');const u=el('ul');failed.forEach(f=>u.append(el('li',f)));s.append(u)}
  const sum=(M.length?plural(done,'ingredient')+' split in '+plural(at,'recipe')+'; '+(lines?plural(lines,'line')+' to check below':'nothing to check')+'.':'');
  if(halt){say('Stopped after '+at+' of '+M.length+'. '+sum+' Start again to go on: finished lines are skipped.');return}
  say(sum+' Looking for duplicates, wrong units and bad names...');const c=await post('/api/clean/check');rest(c);
  say(sum+(c.twins.length+c.units.length+c.names.length+c.copies.length?'':' No duplicates, wrong units or bad names found.'))
 }catch(e){say('Stopped after '+at+' recipes. '+plural(done,'ingredient')+' split so far.');throw e}finally{show('cleanStop',false);show('cleanEnd',true);backupLine().catch(()=>{})}}).then(()=>{$('cleanStart').textContent='Check again'});
// ---- a file with cleaned-up recipes: plan first, then one recipe after the other
function details(parent,label,items){if(!items.length)return;const d=el('details'),u=el('ul');d.append(el('summary',label));items.forEach(t=>u.append(el('li',t)));d.append(u);parent.append(d)}
$('cleanFile').onchange=()=>{const f=$('cleanFile').files[0],box=$('plan');if(!f)return;work($('cleanStart'),'Working...',async()=>{box.textContent='';let F;try{F=JSON.parse(await f.text())}catch(e){F={}}$('cleanFile').value='';
 if(F.format!=='recipe-cleanup'||!Array.isArray(F.recipes))throw new Error('This is not a cleaned-up recipe file.');if(!await backupLine())throw new Error('Make a backup first. On the host, run: sudo mealie-tandoor --clean-recipes');
 const say=el('p','Looking up '+plural(F.recipes.length,'recipe')+'. This can take a minute.');say.setAttribute('role','status');box.append(say);
 let P;try{P=await post('/api/clean/plan',{recipes:F.recipes.map(r=>({id:r.id,source:r.source,name:r.name,drop:r.drop}))})}catch(e){say.remove();throw e}
 say.remove();const u=el('ul');st.apps.filter(a=>a.on).forEach(a=>{const n=d=>P.jobs.filter(j=>j.app===a.id&&j.do===d).length,m=P.missing.filter(x=>x.app===a.id).length;u.append(el('li',a.title+': '+n('update')+' to change, '+n('delete')+' to delete'+(m?', '+m+' not found':'')+'.'))});box.append(u);
 st.apps.filter(a=>!a.on).forEach(a=>box.append(el('p','Not signed in to '+a.title+', so nothing changes there. To include it, sign in at the top and choose the file again.','bar warn')));
 details(box,'Recipes to delete',P.jobs.filter(j=>j.do==='delete').map(j=>title(j.app)+': '+j.name+' (stays: '+j.keep+')'));details(box,'Not found',P.missing.map(x=>title(x.app)+': '+x.name));
 if(P.jobs.length)runner(box,F,P.jobs)})};
function runner(box,F,jobs){const by=Object.fromEntries(F.recipes.map(r=>[r.id,r])),bar=el('progress'),s=el('p'),row=el('div','','row'),D=jobs.filter(j=>j.do==='delete').length,go=el('button','Change '+plural(jobs.length-D,'recipe')+(D?' and delete '+D:'')),stop=el('button','Stop','quiet');go.type=stop.type='button';s.setAttribute('role','status');bar.setAttribute('aria-label','Recipes done');bar.hidden=stop.hidden=true;row.append(go,stop);box.append(bar,s,row);
 let left=jobs,quit=false,force=false;const n={done:0,deleted:0,same:0,gone:0},old={},changed=[],bad=[];stop.onclick=()=>{quit=true};
 go.onclick=()=>work(go,'Working...',async()=>{quit=false;stop.hidden=bar.hidden=false;$('cleanEnd').hidden=true;$('cleanFile').disabled=true;let lock=null;try{lock=await navigator.wakeLock.request('screen')}catch(e){}
  bar.max=left.length;let at=0;const taken=[];
  const one=async(j,last)=>{const d=await post('/api/clean/apply',{job:j,recipe:by[j.recipe],force});if(d.taken&&!last){taken.push(j);return}if(d.taken){bad.push(title(j.app)+': '+j.name+': another recipe is already called '+d.taken);return}if(d.changed){changed.push(j);return}
   Object.keys(n).forEach(k=>{if(d[k])n[k]++});(d.old||[]).forEach(f=>(old[j.app]=old[j.app]||new Set()).add(f))};
  const sum=()=>n.done+' changed, '+n.deleted+' deleted'+(n.same?', '+n.same+' were already done':'')+(n.gone?', '+n.gone+' no longer there':'')+'.';
  const all=async(L,last)=>{while(L.length&&!quit){const j=L[0];s.textContent='Recipe '+Math.min(at+1,bar.max)+' of '+bar.max+': '+j.name+' ('+title(j.app)+')';try{await one(j,last)}catch(e){if(e.signin||e.pause)throw e;bad.push(title(j.app)+': '+j.name+': '+e.message)}L.shift();bar.value=++at}};
  try{await all(left,false);if(!quit){at-=taken.length;await all(taken,true)}else left.push(...taken);
   if(quit){s.textContent='Stopped. '+sum()+' '+left.length+' left.';return}
   for(const [app,ids] of Object.entries(old)){const I=[...ids];let g=0;for(let i=0;i<I.length;i+=20){s.textContent='Removing foods and units nothing uses any more in '+title(app)+': '+i+' of '+I.length;g+=(await post('/api/clean/unused',{app,ids:I.slice(i,i+20)})).gone}n[app]=g;delete old[app]}
   s.textContent='Finished. '+sum()+Object.keys(n).filter(k=>k==='mealie'||k==='tandoor').map(k=>' '+n[k]+' unused foods and units removed from '+title(k)+'.').join('');details(box,plural(bad.length,'recipe')+' with a problem',bad);
   go.hidden=true;if(changed.length&&!force){const L=changed.splice(0),q=el('div','','bar warn');q.append(el('p',plural(L.length,'recipe')+' changed in Mealie since the export and left alone.'));details(q,'Show them',L.map(j=>j.name));const b=el('button','Apply to these as well, replacing the changes');b.type='button';b.onclick=()=>{q.remove();left=L;force=true;go.hidden=false;go.click()};q.append(b);box.append(q)}
  }catch(e){s.textContent='Stopped. '+sum()+' Choose Apply again to go on.';throw e}finally{stop.hidden=true;$('cleanEnd').hidden=false;$('cleanFile').disabled=false;if(lock)lock.release().catch(()=>{});backupLine().catch(()=>{})}}).then(()=>{if(left.length)go.textContent='Go on with '+plural(left.length,'recipe')})}
function field(row,name,value,label){const l=el('label',label),i=el('input');i.name=name;i.value=value||'';if(name==='quantity')i.inputMode='decimal';l.append(i);row.append(l);return i}
function doubtful(list,total){const s=part(plural(total,'ingredient line')+' to check','These stay plain text until you save them. Correct the fields, or choose Leave as text.'),ul=el('ul');s.append(ul);const rows=[];
 list.forEach(({r,lines})=>lines.forEach(l=>{const li=el('li'),was=el('p',l.text,'was');was.append(el('span',' '+r.name,'sub'));const g=el('div','','line'),f={quantity:field(g,'quantity',l.quantity||'','Amount'),unit:field(g,'unit',l.unit,'Unit'),food:field(g,'food',l.food,'Food'),note:field(g,'note',l.note,'Note')};
  const b=el('button','Leave as text','link');b.type='button';const o={li,r,l,f,off:false};b.onclick=()=>{o.off=!o.off;g.classList.toggle('off',o.off);Object.values(f).forEach(i=>i.disabled=o.off);b.textContent=o.off?'Split it':'Leave as text'};g.append(b);li.append(was,g);ul.append(li);rows.push(o)}));
 finish(s,'Save these lines',async n=>{let ok=0,bad=0;const by=new Map();rows.filter(o=>!o.off&&o.li.isConnected).forEach(o=>by.set(o.r.id,[...(by.get(o.r.id)||[]),o]));
  for(const [slug,L] of by){L.forEach(o=>o.li.querySelectorAll('.bar').forEach(x=>x.remove()));
   try{const d=await post('/api/clean/lines',{slug,lines:L.map(o=>({ref:o.l.ref,text:o.l.text,...Object.fromEntries(Object.entries(o.f).map(([k,i])=>[k,i.value]))}))});ok+=d.done;L.forEach(o=>o.li.remove())}
   catch(e){if(e.signin)throw e;bad+=L.length;L[0].li.append(el('p',e.message,'bar bad'))}}
  if(bad){n.textContent=ok+' saved, '+bad+' not: see the message at the line.';const x=s.querySelector('.bad');if(x)x.scrollIntoView({block:'center'});return}
  const left=rows.filter(o=>o.off).length;return{text:plural(ok,'line')+' saved'+(left?', '+left+' left as text':'')+'.'}})}
function pick(ul,label,sub,on){const li=el('li'),l=el('label','','pick'),i=el('input'),t=el('span',label);i.type='checkbox';i.checked=on;[].concat(sub||[]).forEach(x=>{t.append(el('br'),el('span',x,'sub'))});l.append(i,t);li.append(l);ul.append(li);return i}
function link(url,text){const a=el('a',text);a.href=url;a.target='_blank';a.rel='noopener';return a}
function rest(c){
 if(c.units.length){const s=part('Wrong units in Tandoor','Words that Tandoor took for a unit. Untick any that really is one.'),ul=el('ul');s.append(ul);
  const P=c.units.map(u=>[u,pick(ul,u.name+' ('+(u.count?plural(u.count,'ingredient'):'not used')+')',u.count?u.lines.map(l=>l.old+'  \u2192  '+l.new):'Will be removed',true)]);
  finish(s,'Fix the ticked units',async()=>{const d=await post('/api/clean/units',{ids:P.filter(p=>p[1].checked).map(p=>p[0].id)});return{text:plural(d.done,'ingredient')+' fixed, '+plural(d.gone,'unit')+' removed. Choose Check again to look for new duplicates.'}})}
 if(c.twins.length){const s=part('Duplicate foods and units','All recipes switch to the first name; the others are removed. Untick what should stay apart.'),ul=el('ul');s.append(ul);
  const P=c.twins.map(g=>[g,pick(ul,g.to.name+'  \u2190  '+g.from.map(x=>x.name).join(', '),title(g.app)+', '+(g.kind==='foods'?'food':'unit'),true)]);
  finish(s,'Merge the ticked ones',async()=>{const d=await post('/api/clean/merge',{sets:P.filter(p=>p[1].checked).map(([g])=>({app:g.app,kind:g.kind,to:g.to.id}))});return{text:d.done+' merged.',errors:d.errors}})}
 if(c.names.length){const s=part('Names to check','These do not look like the name of a dish. Leave a name as it is to keep it.'),ul=el('ul');s.append(ul);
  const P=c.names.map(g=>{const li=el('li'),l=el('label','Name'),i=el('input');i.value=g.name;i.maxLength=128;l.append(i);const p=el('p','','sub');g.recipes.forEach(r=>p.append(link(r.url,'Open in '+title(r.app)),' '));if(/^https?:/.test(g.source))p.append(link(g.source,'Original post'));li.append(l,p);ul.append(li);return[g,i]});
  finish(s,'Save the names',async()=>{const X=P.filter(([g,i])=>i.value.trim()&&i.value.trim()!==g.name);const d=await post('/api/clean/names',{items:X.map(([g,i])=>({name:i.value,recipes:g.recipes}))});return{text:plural(X.length,'name')+' changed.',errors:d.errors}})}
 if(c.copies.length){const s=part('Recipes saved twice','From the same post. Choose which one to keep; the others are deleted, also from meal plans. Groups without a choice stay as they are.'),ul=el('ul');s.append(ul);
  c.copies.forEach((g,k)=>{const li=el('li');li.append(el('p',title(g[0].app),'was'));g.forEach(r=>{const l=el('label','','pick'),i=el('input'),t=el('span','Keep '+r.name+' ');i.type='radio';i.name='copy'+k;i.value=JSON.stringify({app:r.app,id:r.id});t.append(el('span','added '+r.date+' ','sub'),link(r.url,'Open'));l.append(i,t);li.append(l)});ul.append(li)});
  finish(s,'Delete the others',async()=>{const keep=[...s.querySelectorAll('input:checked')].map(i=>JSON.parse(i.value));if(!keep.length)throw new Error('Choose which recipe to keep first.');const d=await post('/api/clean/copies',{keep});return{text:plural(d.done,'recipe')+' deleted.',errors:d.errors}})}}
// ---- several links: one after the other; every recipe is shown for review, nothing is saved before that
const sleep=ms=>new Promise(r=>setTimeout(r,ms)),title=id=>(st.apps.find(a=>a.id===id)||{}).title||id;
const STATUS={wait:'Waiting',read:'Reading...',fix:'Check it below, then save or skip it'};
function openBatch(items){document.querySelector('input[name=mode][value=skip]').checked=true;batch={items:items.map(x=>({text:x.text,url:x.source,name:'',status:'wait',msg:'',links:[],caption:''})),running:false,stop:false,now:null};show('done',false);show('edit',false);view();tick();draw();window.scrollTo(0,0)}
function note(it,results){results.forEach(x=>{if(!x.error){it.links.push(x);it.notes=(it.notes||[]).concat(x.warnings)}})}
function el(tag,text,cls){const e=document.createElement(tag);if(text)e.textContent=text;if(cls)e.className=cls;return e}
function draw(){if(!batch)return;const I=batch.items,n=s=>I.filter(i=>i.status===s).length,done=I.length-I.filter(i=>STATUS[i.status]).length,bad=n('error'),run=batch.running;
 $('batchTitle').textContent=run?'Reviewing '+Math.min(done+1,I.length)+' of '+I.length:done===I.length?'Finished: '+n('saved')+' of '+I.length+' saved'+(I.length>n('saved')?', '+(I.length-n('saved'))+' not':''):done?'Stopped after '+done+' of '+I.length:I.length+' links found';
 $('bar').max=I.length;$('bar').value=done;show('start',!run&&n('wait')>0);$('start').textContent=done?'Continue':'Start';show('retry',!run&&bad>1);show('stop',run);show('batchEnd',!run);$('batchTargets').disabled=$('batchMode').disabled=run;
 $('batchHelp').textContent=run?'Keep this page open until it is finished.':done===I.length?'':'Each recipe is shown for you to check. Nothing is saved until you choose Save recipe.';
 const ol=$('items');ol.textContent='';I.forEach((it,k)=>{const li=el('li','',it.status==='error'?'bad':'');const a=el('a',it.name||it.url.replace(/^https:\/\/www\./,''));a.href=it.url;a.target='_blank';a.rel='noopener noreferrer';li.append((k+1)+'. ',a);
  const s=el('span','','st'+(STATUS[it.status]&&it.status!=='wait'?' now':''));
  if(it.status==='saved'){s.append(it.links.length&&it.links.every(x=>x.replaced)?'Replaced. ':'Saved. ')}else s.append(STATUS[it.status]||it.msg,' ');
  it.links.forEach(x=>{const o=el('a','Open in '+x.title);o.href=x.url;o.target='_blank';o.rel='noopener';s.append(o,' ')});
  if(it.links.length&&(it.notes||[]).length)s.append('Note: '+it.notes.join('; ')+'.');li.append(s);
  if(!run&&['error','known','skip'].includes(it.status)){const row=el('div','','row'),b=(t,f)=>{const x=el('button',t,'quiet');x.type='button';x.onclick=f;row.append(x)};
   if(it.status==='known'){b('Replace it',()=>go([it],'replace'));b('Save another copy',()=>go([it],'copy'))}else b(it.status==='skip'?'Open again':'Try again',()=>go([it]));
   if(it.status==='error'){b('Paste caption',()=>{row.hidden=true;const t=el('textarea');t.rows=6;t.setAttribute('aria-label','Caption of link '+(k+1));const r2=el('div','','row'),ok=el('button','Read caption');ok.type='button';ok.onclick=()=>{if(!t.value.trim())return;it.caption=t.value;go([it])};r2.append(ok);li.append(t,r2);t.focus()})}
   li.append(row)}ol.append(li)})}
async function one(it,to,mode){it.status='read';it.msg='';if(mode!=='skip')it.links=[];batch.mode=mode;draw();
 const text=it.caption?it.url+'\n'+it.caption:it.text,r=await post('/api/read',{text,batch:to,mode,units:units()});
 if(r.known){it.status=it.links.length?'saved':'known';it.msg='Skipped, you already have it: '+r.known.join(', ')+'.';return false}
 const targets=r.targets;it.name=r.name;it.notes=[];
 it.status='fix';batch.now=it;draw();fill(r);document.querySelectorAll('#dupBox label').forEach(l=>l.hidden=true);if(mode==='replace'&&r.duplicates.length)$('dups').textContent+='. Saving replaces it, including any changes made to it.';$('targets').querySelectorAll('input[data-on]').forEach(i=>i.checked=targets.includes(i.value));
 $('fixTitle').textContent='Recipe '+(batch.items.indexOf(it)+1)+' of '+batch.items.length;show('fixTitle',true);$('cancel').textContent='Skip this one';show('halt',true);$('edit').scrollIntoView({block:'start'});
 const how=await new Promise(res=>{fixing=res});fixing=null;show('fixTitle',false);show('halt',false);$('cancel').textContent='Start over';
 if(how!=='signin'){show('edit',false);setPhoto('')}
 if(how==='saved'){it.name=$('name').value||it.name;it.status='saved'}else if(how==='skip'){it.status='skip';it.msg='Skipped by you.'}else if(how==='signin'){show('edit',false);const e=new Error('Your sign-in has expired.');e.signin=true;throw e}else it.status='wait';
 msg('error','');window.scrollTo(0,0);return true}
async function go(list,how){if(batch.running)return;const to=chosen('batchTargets');if(!to.length){msg('error','Choose at least one app to save to.');window.scrollTo(0,0);return}
 keep(to);msg('error','');const me=batch,mode=how||document.querySelector('input[name=mode]:checked').value;me.running=true;me.stop=false;let lock=null;try{lock=await navigator.wakeLock.request('screen')}catch(e){}
 let asked=0;list.forEach(i=>i.status='wait');
 for(const it of list){if(me.stop)break;if(asked){draw();while(Date.now()-asked<st.delay*1000&&!me.stop)await sleep(100);if(me.stop)break}
  const t0=Date.now();try{asked=await one(it,to,mode)?t0:0}catch(e){asked=t0;if(e.pause){it.status='wait';msg('error',e.message+' Then go on with the list below.');window.scrollTo(0,0);break}if(e.signin){it.status='wait';msg('error',e.message.replace(/ Sign in again.*/,'')+' Sign in again at the top, then choose Continue.');window.scrollTo(0,0);break}it.status='error';it.msg=e.message}
  draw()}
 me.running=false;me.now=null;if(lock)lock.release().catch(()=>{});draw()}
$('start').onclick=()=>go(batch.items.filter(i=>i.status==='wait'));$('retry').onclick=()=>go(batch.items.filter(i=>i.status==='error'));
$('stop').onclick=()=>{batch.stop=true;$('batchTitle').textContent='Stopping after this one...';if(fixing)fixing('stop')};$('halt').onclick=()=>$('stop').click();$('batchEnd').onclick=()=>{reset();$('text').focus()};
window.addEventListener('beforeunload',e=>{if(batch&&batch.running)e.preventDefault()});
window.addEventListener('hashchange',()=>{if(location.hash==='#cleanup'&&st.user&&!batch)openClean()});
function shared(){if(location.hash==='#cleanup'&&st.user){openClean();return}const q=new URLSearchParams(location.search);const t=[q.get('title'),q.get('text'),q.get('url')].filter(Boolean).join('\n');if(!t||!st.user)return;history.replaceState(null,'','/');$('text').value=t;$('readForm').requestSubmit()}
fetch('/api/state').then(r=>r.json()).then(s=>{state(s);shared()}).catch(()=>msg('error','The importer does not answer.'));
"""

ICON = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="14" fill="#1f5c4d"/><path d="M32 13v22m-9-8 9 9 9-9" fill="none" stroke="#fff" stroke-width="5" stroke-linecap="round" stroke-linejoin="round"/><path d="M13 39h38c0 8-6 13-13 13H26c-7 0-13-5-13-13z" fill="#fff"/></svg>"""

MANIFEST = json.dumps({"name": "Recipe importer", "short_name": "Importer", "start_url": "/", "display": "standalone", "background_color": "#f4f6f4", "theme_color": "#1f5c4d",
                       "icons": [{"src": "/icon.svg", "sizes": "any", "type": "image/svg+xml"}],
                       "share_target": {"action": "/", "method": "GET", "params": {"title": "title", "text": "text", "url": "url"}}})
FILES = {"/": ("text/html", PAGE), "/app.css": ("text/css", CSS), "/app.js": ("text/javascript", JS), "/icon.svg": ("image/svg+xml", ICON),
         "/manifest.webmanifest": ("application/manifest+json", MANIFEST)}


def main():
    if len(sys.argv) > 1:
        try:
            sys.exit(terminal(sys.argv[1]))
        except Expired as e:
            print(e, file=sys.stderr)
            sys.exit(4)
        except Problem as e:
            print(e, file=sys.stderr)
            sys.exit(1)
    http.server.ThreadingHTTPServer.daemon_threads = True
    srv = http.server.ThreadingHTTPServer(("0.0.0.0", int(os.environ.get("MT_PORT", "8000"))), Handler)
    print("recipe importer %s listening" % VERSION, flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
IMPORTER_PY
}

# -----------------------------------------------------------------------------
# SELF-TEST (no root, no Docker needed)
# -----------------------------------------------------------------------------
self_test() {
    log_step "Self-test ($SCRIPT_NAME v$SCRIPT_VERSION)"
    local pass=0 fail=0 t
    t=$(mktemp -d)
    # each test runs in a subshell: an 'exit' or a changed CFG value cannot leak into the next test
    st() { if ( set +e; set_default_config; CFG[HOST_IP]=10.9.9.9; MT_CONF_DIR=$t/none; IPV6_PROC=/; LOG_FILE=""; eval "$2" ) >/dev/null 2>&1; then printf '  %s[PASS]%s %s\n' "$G" "$NC" "$1"; pass=$((pass + 1)); else printf '  %s[FAIL]%s %s\n' "$R" "$NC" "$1"; fail=$((fail + 1)); fi; }

    st "bash syntax"                        'bash -n "$SCRIPT_PATH"'
    st "every setting has default + help"   'for k in "${CONF_KEYS[@]}"; do [[ -v "CFG[$k]" && -n "${CONF_HELP[$k]:-}" ]] || exit 1; done; [[ ${#CFG[@]} -eq ${#CONF_KEYS[@]} && ${#CONF_HELP[@]} -eq ${#CONF_KEYS[@]} ]]'
    st "defaults validate"                  'for k in "${CONF_KEYS[@]}"; do validate_key "$k" "${CFG[$k]}" || exit 1; done; check_config_consistency'
    st "conf quote round-trip"              "[[ \"\$(conf_unquote \"\$(conf_quote \"it's \\\$x\")\")\" == \"it's \\\$x\" ]]"
    st "app URL rules"                      'valid_app_url https://mealie.example.com && valid_app_url http://10.0.0.5:9925 && valid_app_url "http://[::1]:9925" && ! valid_app_url mealie.example.com && ! valid_app_url https://x.com/path && ! valid_app_url "https://x.com\""'
    st "CIDR rules"                         'valid_cidrs "" && valid_cidrs 10.0.0.1,192.168.0.0/24 && ! valid_cidrs 10.0.0.0/999 && ! valid_cidrs "10.0.0.1;x"'
    st "host list rules"                    'valid_hosts "" && valid_hosts a.lan,b && ! valid_hosts "a," && ! valid_hosts "*" && ! valid_hosts "a b"'
    st "version rules"                      'valid_version latest && valid_version 3.33.0 && ! valid_version "a/b" && ! valid_version "-x" && ! valid_version "1 2"'
    st "PostgreSQL image rules"             'valid_pgimage postgres:17 && valid_pgimage postgres:17.6-bookworm && ! valid_pgimage postgres:17-alpine && ! valid_pgimage postgres && ! valid_pgimage postgres:latest && [[ "$(pg_major reg.lan:5000/postgres:18.1)" == 18 ]]'
    st "Mealie's public default is refused" '! validate_key ADMIN_EMAIL ChangeMe@example.com && validate_key ADMIN_EMAIL me@example.com'
    st "safe_path refuses system paths"     '! safe_path / && ! safe_path /opt && ! safe_path /home/x && ! safe_path /opt/x/../etc && safe_path /opt/mealie-tandoor'
    st "host from URL"                      '[[ "$(url_host https://a.b:1/)" == a.b && "$(url_host "http://[::1]:3000")" == ::1 && "$(url_host http://h)" == h ]]'
    st "address follows port and HTTPS"     'CFG[BIND_ADDRESS]=10.1.1.1; CFG[MEALIE_PORT]=3005; [[ "$(app_url mealie)" == http://10.1.1.1:3005 ]] && CFG[TLS_MODE]=internal && [[ "$(app_url mealie)" == https://10.1.1.1:3005 ]]'
    st "own IP: missing port filled in"     'CFG[TANDOOR_URL]=http://10.9.9.9; [[ "$(app_url tandoor)" == http://10.9.9.9:9926 ]] && CFG[TANDOOR_PORT]=3111 && [[ "$(app_url tandoor)" == http://10.9.9.9:3111 ]]'
    st "other names keep their port"        'CFG[MEALIE_URL]=http://mealie.example.com; [[ "$(app_url mealie)" == http://mealie.example.com ]] && CFG[MEALIE_URL]=https://10.9.9.9 && [[ "$(app_url mealie)" == https://10.9.9.9 ]]'
    st "Tandoor accepts name, IP and extras" 'CFG[TANDOOR_URL]=https://t.example.com; CFG[TANDOOR_HOSTS]=nas.lan; a=",$(tandoor_allowed),"; for h in t.example.com 10.9.9.9 nas.lan localhost tandoor; do [[ "$a" == *",$h,"* ]] || exit 1; done; [[ "$a" != *"*"* ]]'
    st "Tandoor form origins"               'CFG[TANDOOR_URL]=https://t.example.com; CFG[TANDOOR_HOSTS]=nas.lan; o=",$(tandoor_origins),"; [[ "$o" == *,https://t.example.com,* && "$o" == *,http://10.9.9.9:9926,* && "$o" == *,https://nas.lan,* ]]'
    st "refused names are read from the log" 'docker() { echo "Invalid HTTP_HOST header: '"'10.9.9.9:9926'"'. You may"; echo "Invalid HTTP_HOST header: '"'Nas.lan:9926'"'. You may"; echo "Invalid HTTP_HOST header: '"'x\$(id)'"'."; }; [[ "$(tandoor_rejected)" == nas.lan ]]'
    st "same port twice is refused"         'CFG[MEALIE_PORT]=9926; ! check_config_consistency && CFG[MEALIE_PORT]=9927 && ! check_config_consistency && CFG[IMPORTER_ENABLED]=no && check_config_consistency'
    st "both apps off is refused"           'CFG[MEALIE_ENABLED]=no; CFG[TANDOOR_ENABLED]=no; ! check_config_consistency'
    st "container name clash is refused"    'CFG[MEALIE_CONTAINER]=tandoor-db; ! check_config_consistency'
    st "mail needs a sender"                'CFG[SMTP_HOST]=mail.lan; ! check_config_consistency && CFG[SMTP_FROM]=a@b.lan && check_config_consistency'
    st "image names"                        '[[ "$(image_ref mealie)" == ghcr.io/mealie-recipes/mealie:v3.33.0 && "$(image_ref tandoor)" == vabene1111/recipes:2.7.11 ]] && CFG[MEALIE_VERSION]=latest && [[ "$(image_ref mealie)" == *:latest ]]'
    st "version compare"                    'version_newer 2.7.11 2.7.9 && ! version_newer 2.7.9 2.7.11 && ! version_newer 3.33.0 3.33.0'
    st "compose: direct ports, no proxy"    'c=$(render_compose); grep -qF "0.0.0.0:9925:9000" <<<"$c" && grep -qF "0.0.0.0:9926:8080" <<<"$c" && ! grep -q "^  proxy:" <<<"$c"'
    st "compose: proxy owns the ports"      'CFG[TLS_MODE]=files; c=$(render_compose); grep -qF "0.0.0.0:9925:9001" <<<"$c" && grep -qF "0.0.0.0:9926:9002" <<<"$c" && ! grep -qF ":9925:9000" <<<"$c"'
    st "compose: one app only"              'CFG[TANDOOR_ENABLED]=no; c=$(render_compose); grep -q "^  mealie:" <<<"$c" && ! grep -qi "tandoor-db\|^  tandoor:\|postgres\|MT_TANDOOR_API" <<<"$c"'
    st "compose: Mealie on PostgreSQL"      'CFG[MEALIE_DB]=postgres; c=$(render_compose); grep -q "^  mealie-db:" <<<"$c" && grep -qF "POSTGRES_SERVER: \"mealie-db\"" <<<"$c"'
    st "compose: databases are not published" 'CFG[MEALIE_DB]=postgres; c=$(render_compose); [[ $(grep -c "ports:" <<<"$c") -eq 3 && $(grep -c "networks: \[data\]" <<<"$c") -eq 2 ]] && grep -q "internal: true" <<<"$c"'
    st "compose: no secrets inside"         'SECRETS_LOADED=1; for k in "${SECRET_KEYS[@]}"; do SECRETS[$k]=TOPSECRET; done; CFG[MEALIE_DB]=postgres; CFG[SMTP_HOST]=m.lan; CFG[SMTP_USER]=u; CFG[TLS_MODE]=internal; c=$(render_compose; render_caddyfile); ! grep -q TOPSECRET <<<"$c"'
    st "compose: hardened"                  'CFG[TLS_MODE]=files; c=$(render_compose); [[ $(grep -c "no-new-privileges" <<<"$c") -eq 5 && $(grep -c "cap_drop" <<<"$c") -eq 5 && $(grep -c "^    user: " <<<"$c") -eq 5 && $(grep -c "read_only: true" <<<"$c") -eq 4 ]]'
    st "compose: sign-up stays closed"      'c=$(render_compose); grep -qF "ALLOW_SIGNUP: \"false\"" <<<"$c" && grep -qF "ENABLE_SIGNUP: \"0\"" <<<"$c"'
    st "compose: mail in both dialects"     'CFG[SMTP_HOST]=m.lan; CFG[SMTP_FROM]=a@b.lan; CFG[SMTP_SECURITY]=ssl; c=$(render_compose); grep -qF "SMTP_AUTH_STRATEGY: \"SSL\"" <<<"$c" && grep -qF "EMAIL_USE_SSL: \"1\"" <<<"$c" && grep -qF "EMAIL_USE_TLS: \"0\"" <<<"$c" && ! grep -q "SMTP_USER\|EMAIL_HOST_USER" <<<"$c"'
    st "compose: IPv4-only host"            '! grep -q nginx.template <<<"$(render_compose)" && IPV6_PROC=/nonexistent && grep -qF "mealie-tandoor/tandoor-nginx.template:/opt/recipes/http.d/Recipes.conf.template:ro" <<<"$(render_compose)"'
    st "compose: extra options file"        "MT_CONF_DIR=$t; echo A=1 >$t/mealie.env; c=\$(render_compose); grep -qF '$t/mealie.env' <<<\"\$c\" && ! grep -qF tandoor.env <<<\"\$c\""
    st "proxy: your certificate"            'CFG[TLS_MODE]=files; c=$(render_caddyfile); [[ $(grep -c "tls /tls/cert.pem /tls/key.pem" <<<"$c") -eq 3 ]] && grep -q http_redirect <<<"$c"'
    st "proxy: internal CA names"           'CFG[TLS_MODE]=internal; CFG[MEALIE_URL]=https://mealie.lan; grep -q "^https://mealie.lan:9001, " <<<"$(render_caddyfile)"'
    st "database of another version stops"  "CFG[DATA_DIR]=$t/dd; mkdir -p $t/dd/tandoor/db; echo 16 >$t/dd/tandoor/db/PG_VERSION; MT_STATE_DIR=$t/ns; ! ( db_check ) && CFG[POSTGRES_IMAGE]=postgres:16 && ( db_check )"
    st "Mealie database switch asks first"  "CFG[DATA_DIR]=$t/de; mkdir -p $t/de/mealie/files $t/st; echo sqlite >$t/st/mealie_db; MT_STATE_DIR=$t/st; ASSUME_YES=1; ( db_check ) && CFG[MEALIE_DB]=postgres && ! ( db_check )"
    if command -v openssl >/dev/null 2>&1; then
        st "vault round-trip"               "KEY_FILE=$t/k; SECRETS_FILE=$t/s; printf 'ADMIN_PASSWORD=eA==\n' | secrets_encrypt_to openssl $t/s && [[ \"\$(secrets_decrypt)\" == 'ADMIN_PASSWORD=eA==' ]]"
        st "portable round-trip"            "printf hello | portable_encrypt 'passphrase-123' >$t/p && is_portable_backup $t/p && [[ \"\$(portable_decrypt $t/p passphrase-123)\" == hello ]]"
        st "portable: wrong passphrase"     "[[ \"\$(portable_decrypt $t/p wrong-passphrase 2>/dev/null | tr -d '\\0')\" != hello ]]"
        st "certificate must match key"     "cd $t; openssl req -x509 -newkey rsa:2048 -nodes -keyout a.key -out a.crt -days 30 -subj /CN=x -addext subjectAltName=DNS:*.example.com && openssl genrsa -out b.key 2048; CFG[TLS_CERT_FILE]=$t/a.crt; CFG[TLS_KEY_FILE]=$t/a.key; check_cert_pair && CFG[TLS_KEY_FILE]=$t/b.key && ! check_cert_pair"
    fi
    st "disk: 10% rule"                     '[[ -n "$(DISK_WARN_PCT=100 disk_low_list)" && -z "$(DISK_WARN_PCT=-1 disk_low_list)" ]]'
    st "cron: backup time and disk check"   "CRON_FILE=$t/cron; CFG[BACKUP_SCHEDULE]=03:07; write_file() { cat >\"\$1\"; }; cron_apply; grep -q '^7 3 \* \* \* root .* --backup' $t/cron && grep -q -- --disk-notice $t/cron && CFG[BACKUP_SCHEDULE]=off && CFG[TANDOOR_ENABLED]=no && CFG[IMPORTER_ENABLED]=no && cron_apply && [[ ! -e $t/cron ]]"
    st "dashboard entries"                  'grep -qx "PORT=.9000." <<<"$(render_dd_conf mealie)" && grep -qx "SERVICE=.tandoor." <<<"$(render_dd_conf tandoor)"'
    st "compose: importer"                  'c=$(render_compose); grep -qF "0.0.0.0:9927:8000" <<<"$c" && grep -qF "MT_MEALIE_API: \"http://mealie:9000\"" <<<"$c" && CFG[IMPORTER_ENABLED]=no && ! grep -qi importer <<<"$(render_compose)"'
    st "compose: importer change restarts it" 'a=$(render_compose | grep MT_APP_SUM); emit_importer() { echo other; }; b=$(render_compose | grep MT_APP_SUM); [[ -n "$a" && "$a" != "$b" ]]'
    if command -v python3 >/dev/null 2>&1; then
        emit_importer >"$t/importer.py"
        st "importer: reads a caption"      "cd $t && python3 -c 'import importer as m; r=m.parse_caption(\"Quick soup\\n\\nBase:\\n- 1 onion\\n- 2 cups stock\\n\\nMethod:\\n1. Fry the onion.\\n2. Simmer at 90°C.\"); assert r[\"name\"]==\"Quick soup\" and r[\"ingredients\"]==[\"Base:\",\"1 onion\",\"2 cups stock\"] and r[\"steps\"][1]==\"Simmer at 90°C.\"'"
        st "importer: rating, series, amounts" "cd $t && python3 -c 'import importer as m; r=m.parse_caption(\"Hype or Hoax | Episode 296\\n✅ Worth the Hype (9.31/10)\\n• Broth — 960ml / 4 cups\\n• Beans — 1 tin (16 oz)\\n1. Pour the broth.\\n2. Add the beans.\"); m.us_kitchen(r); assert r[\"ingredients\"]==[\"4 cups chicken or vegetable broth\",\"1 can Beans (16 oz)\".lower()] and len(r[\"steps\"])==2 and r[\"doubts\"]'"
        st "importer: macros, verdict, credit" "cd $t && python3 -c 'import importer as m; r=m.parse_caption(\"Bean Soup — So good.\\n\\nFull Recipe (Makes 5 Servings)\\n* Broth — 1 cup\\n\\nMethod:\\n1. Pour it.\\n2. Heat it.\\n\\nMacros & Fibre (Per Serving — 1 of 5)\\n* Calories: ~178 cals\\n* Fibre: ~7g\\n\\nVerdict\\n9/10 — Thick.\\n\\nFull credit to @someone for the idea — go.\"); assert r[\"steps\"]==[\"Pour it.\",\"Heat it.\"] and r[\"nutrition\"]=={\"calories\":\"178\",\"fiber\":\"7\"} and r[\"name\"]==\"Bean Soup\" and r[\"description\"].endswith(\"@someone for the idea.\") and not r[\"leftover\"]'"
        st "importer: bullets without spaces" "cd $t && python3 -c 'import importer as m; r=m.parse_caption(\"330 calories. 50g protein. Quick.\\n\\nIngredients (1 bowl):• 1 tin tuna, drained• 2 celery stick, diced\\nDressing:• 1 tbsp brine• Salt\\n\\nMethod:\\n1. Dice.\\n2. Mix.\"); assert r[\"name\"]==\"\" and r[\"servings\"]==\"1 bowl\" and r[\"ingredients\"]==[\"1 tin tuna, drained\",\"2 celery stick, diced\",\"Dressing:\",\"1 tbsp brine\",\"Salt\"] and len(r[\"steps\"])==2, r'"
        st "importer: amount, unit, food, note" "cd $t && python3 -c 'import importer as m; K=m.KITCHEN; w=lambda t: [K.written(x) for x in K.rows(t)]; assert w(\"200g light cream cheese\")==[\"¾ cup light cream cheese (7 oz)\"] and w(\"2 Courgettes, diced\")==[\"2 zucchinis (diced)\"] and len(w(\"Salt, pepper & garlic powder — to taste\"))==3 and not K.clear(K.rows(\"egg yolk + sesame seeds\")[0]) and K.read(\"1½ tsp cumin (ground)\")[\"q\"]==1.5'"
        st "importer: loose and measured amounts" "cd $t && python3 -c 'import importer as m; K=m.KITCHEN; w=lambda t: K.written(K.rows(t)[0]); assert w(\"Fresh spinach — A generous handful (approx. 30g / 1 cup)\")==\"1 cup spinach (fresh, a generous handful)\" and w(\"Salt — a small pinch\")==\"1 pinch salt (small)\" and w(\"60g chickpeas (approx. ¼ cup)\")==\"⅓ cup chickpeas (2 oz)\" and w(\"Syrup — a splash (approx. 30ml)\")==\"2 tbsp syrup (a splash)\"'"
        st "importer: metric to US in steps"  "cd $t && python3 -c 'import importer as m; T=m.KITCHEN.text; assert T(\"Bake at 180°C for 20 min\")==\"Bake at 350°F for 20 min\" and T(\"200°C / 400°F\")==\"400°F\" and T(\"Over 40g protein\")==\"Over 40g protein\"'"
        st "importer: names, keys, file check" "cd $t && python3 -c 'import importer as m; assert m.amount(\"1 1/2\")==1.5 and m.food_key(\"Onions\")==m.food_key(\"onion\") and m.unit_key(\"tbsp\")==\"tablespoon\" and m.bad_name(\"330 calories\") and not m.bad_name(\"Tuna salad\") and m.fingerprint(\"a  b\",\"\",[(0.333,\"x\")],[])==m.fingerprint(\"a b\",None,[(0.33,\"x\")],[])'"
        st "importer: several links"        "cd $t && python3 -c 'import importer as m; a,b=[\"https://www.instagram.com/reel/\"+x*6+\"/\" for x in \"AB\"]; f=lambda t:[i[\"source\"] for i in m.split_input(t)]; assert f(a+\"?x=1 \"+b+\"\\n\"+a)==[a,b] and f(a+\"\\n\"+\"word \"*40+b)==[a] and f(\"just text\")==[\"\"]'"
        st "importer: only Instagram hosts" "cd $t && python3 -c 'import importer as m; assert m.host_ok(\"https://www.instagram.com/reel/x\",\"instagram.com\") and not m.host_ok(\"https://instagram.com.evil.com/\",\"instagram.com\") and not m.host_ok(\"https://192.168.0.1/\",\"instagram.com\") and not m.LINK.search(\"http://127.0.0.1/reel/abcdef\")'"
    fi
    st "pipes survive a match on line one"  'set -o pipefail; for _ in 1 2 3 4 5; do seq 200000 | has -x 1 || exit 1; done'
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
$SCRIPT_NAME v$SCRIPT_VERSION -- Mealie and Tandoor on Docker: install and manage

Usage: sudo $(basename "$SCRIPT_PATH") [options] [action]

Actions (default: interactive menu)
  --install               Full install / reconfigure (wizard, vault, Docker, containers, admin accounts)
  --apply                 Put the saved settings into effect
  --refresh               Pull the current versions again (also PostgreSQL and the proxy), then apply
  --start | --stop | --restart
  --status                Settings, container state, addresses
  --addresses             Every address that works, and any name Tandoor refused
  --logs WHAT [N]         Last N log lines of mealie, tandoor, importer, mealie-db, tandoor-db or proxy (default 100)
  --import [LINK...|-]    Import from one or more Instagram links, or from links or a caption on stdin (-).
                          One link: you can correct the recipe before it is saved. Several: one after the other,
                          each recipe is shown before it is saved, and ones you have are skipped
  --clean-recipes         Make a backup, then open the way for the importer's Clean up page: split ingredients in
                          Mealie, merge duplicate foods and units, fix wrong units, bad names and double recipes,
                          or apply a file with cleaned-up recipes
  --check-updates         Compare with the newest releases
  --update [APP [VER]]    Update both apps or one, optionally to a given version. Makes a safety copy first and
                          rolls back by itself when the new version does not come up
  --db-upgrade IMAGE      Convert the databases to a newer PostgreSQL, e.g. postgres:18; goes back if that fails
  --show-config           Print all settings
  --set KEY VALUE         Change one setting (see --show-config), then --apply
  --extra APP             Edit extra app options such as single sign-on (<conf>/APP.env), then --apply
  --password              New password for ADMIN_USER in both apps (prompt, or one line on stdin)
  --smtp-password         Store the mail server password (prompt, or one line on stdin), then --apply
  --backup [--portable]   Back up data, settings and secrets. Portable: passphrase-encrypted, restores on any host
  --restore FILE          Restore a backup (keyword RESTORE); works on a host with nothing installed
  --cert-refresh          Pick up a renewed certificate (runs nightly with TLS_MODE=files)
  --disk                  Disk use       --cleanup   Disk use, then cleanup choices
  --disk-notice           Show or clear the low disk space warning in Tandoor and the importer (runs hourly)
  --prune-images          Remove superseded images this installer brought in
  --dashboard             Write the docker-dashboard entries
  --rekey                 Re-encrypt the vault with the configured SECRETS_BACKEND
  --uninstall [--purge]   Remove the apps (keyword UNINSTALL); --purge also deletes the data
  --self-test             Run the installer's tests (no root needed)
  --version | -h, --help

Options
  --dry-run               Show what would change; change nothing
  --to APP                With --import: mealie, tandoor or both (default: every app that is on)
  --replace               With --import: overwrite recipes you already have from the same link, including your changes
  --yes                   Accept defaults for all prompts; with --import: save without review
  --passphrase-file FILE  Portable backup passphrase (first line); or set MT_BACKUP_PASSPHRASE
  --confirm KEYWORD       Pre-answer a typed confirmation (UNINSTALL, RESTORE)

Unattended install
  sudo ./$(basename "$SCRIPT_PATH") --install --yes

Files
  $CONF_FILE   settings       $SECRETS_FILE   encrypted vault
  <DATA_DIR>/mealie, /tandoor    recipes and databases       $MT_LOG_DIR/   run logs (newest $LOG_KEEP)
EOT
}

check_root() {
    [[ $EUID -eq 0 ]] && return 0
    command -v sudo >/dev/null 2>&1 || die "Run as root (sudo not found)."
    exec sudo -E bash "$SCRIPT_PATH" "$@"
}

acquire_lock() {
    exec 9>"$MT_LOCK_FILE"
    # a scheduled run waits for an open menu instead of skipping the night's backup
    if ! is_tty; then flock -w 1800 9 && return 0; fi
    flock -n 9 || die "Another $SCRIPT_NAME run is in progress ($MT_LOCK_FILE)."
}

main() {
    local action="menu" arg1="" arg2="" set_k="" set_v=""; local -a orig=("$@")
    need() { [[ -n "${2:-}" ]] || die "$1 needs a value"; }
    while (( $# )); do
        case "$1" in
            --install|--apply|--refresh|--start|--stop|--restart|--status|--addresses|--show-config|--check-updates|--password|--smtp-password|--backup|--cert-refresh|--disk|--disk-notice|--cleanup|--prune-images|--dashboard|--rekey|--uninstall|--self-test)
                             action=${1#--} ;;
            --logs)          action=logs; need "$1" "${2:-}"; arg1=$2; shift; [[ "${2:-}" =~ ^[0-9]+$ ]] && { arg2=$2; shift; } ;;
            --update)        action=update
                             if [[ -n "${2:-}" && "$2" != --* ]]; then valid_app "$2" || die "Unknown app '$2' (mealie or tandoor)"; arg1=$2; shift
                                 if [[ -n "${2:-}" && "$2" != --* ]]; then arg2=${2#v}; shift; fi
                             fi ;;
            --db-upgrade)    action=db-upgrade; need "$1" "${2:-}"; arg1=$2; shift ;;
            --clean-recipes) action=clean-recipes ;;
            --import)        action=import; while [[ -n "${2:-}" && ( "$2" == - || "$2" != -* ) ]]; do arg1+="${arg1:+$'\n'}$2"; shift; done ;;
            --to)            need "$1" "${2:-}"; in_list "$2" mealie tandoor both || die "--to needs mealie, tandoor or both"; IMPORT_TO=$2; shift ;;
            --replace)       IMPORT_REPLACE=1 ;;
            --extra)         action=extra; need "$1" "${2:-}"; valid_app "$2" || die "Unknown app '$2' (mealie or tandoor)"; arg1=$2; shift ;;
            --set)           action="set"; (( $# >= 3 )) || die "--set needs KEY VALUE"; set_k=$2; set_v=$3; shift 2 ;;
            --restore)       action=restore; need "$1" "${2:-}"; arg1=$2; shift ;;
            --portable)      BACKUP_FORMAT_OPT=portable ;;
            --host-bound)    BACKUP_FORMAT_OPT=host ;;
            --purge)         PURGE_OPT=1 ;;
            --passphrase-file) need "$1" "${2:-}"; PASSPHRASE_FILE_OPT=$2; shift ;;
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
    # The hourly disk check gives way to anything else that runs, and keeps no log of its own
    if [[ "$action" == disk-notice ]] && ! is_tty; then
        exec 9>"$MT_LOCK_FILE"; flock -n 9 || exit 0
        load_config; disk_notice; exit 0
    fi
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
        db-upgrade)    db_upgrade "$arg1" ;;
        import)        import_recipe "$arg1" ;;
        clean-recipes) clean_recipes ;;
        extra)         edit_extra "$arg1" ;;
        set)           set_conf_value "$set_k" "$set_v"; save_config; log_info "Run --apply to put it into effect." ;;
        password)      set_admin_password ;;
        smtp-password) set_smtp_password; log_info "Run --apply to put it into effect." ;;
        backup)        do_backup ;;
        restore)       do_restore "$arg1" ;;
        cert-refresh)  cert_refresh ;;
        disk)          disk_report ;;
        disk-notice)   disk_notice ;;
        cleanup)       disk_cleanup_menu ;;
        prune-images)  prune_old_images ;;
        dashboard)     dashboard_register ;;
        rekey)         secrets_rekey ;;
        uninstall)     uninstall_stack ;;
    esac
    _log_file INFO "Finished action=$action"
}

main "$@"
