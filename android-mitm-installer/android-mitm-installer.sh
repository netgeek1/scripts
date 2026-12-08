#!/usr/bin/env bash
# =============================================================================
#  android-mitm-installer.sh
#  Installer and lifecycle manager for android-mitm: an Android emulator (Google Play
#  image, API 30) in Docker with a browser screen (ws-scrcpy), a control dashboard,
#  and mitmproxy (explicit proxy + WireGuard modes) for traffic interception
#
#  Version   : SCRIPT_VERSION below is the authoritative version string
#  Changelog : CHANGELOG.md (per-version history)
#  Docs      : README.md, QUICKSTART.md
#  Author    : netgeek1 & Claude (Anthropic)
#
#  Usage     : sudo ./android-mitm-installer.sh              interactive menu
#              sudo ./android-mitm-installer.sh --install    full install / reconfigure
#              sudo ./android-mitm-installer.sh --help       all CLI flags
#
#  Requires  : bash 4.4+, Ubuntu or Debian (amd64), root (re-execs via sudo),
#              hardware virtualization with /dev/kvm (bare metal, or a VM with nested virt)
#              Self-contained: the app source (Dockerfile + app/) is embedded at the end of
#              this file. Docker and other prerequisites are installed when missing.
#  License   : MIT
# =============================================================================
set -Eeuo pipefail
umask 022

readonly SCRIPT_VERSION="1.0.1"
readonly SCRIPT_NAME="android-mitm-installer"
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"
readonly SCRIPT_DIR

# -----------------------------------------------------------------------------
# PATHS (overridable via environment for testing; normal use leaves these alone)
# -----------------------------------------------------------------------------
AM_CONF_DIR="${AM_CONF_DIR:-/etc/android-mitm}"
AM_STATE_DIR="${AM_STATE_DIR:-/var/lib/android-mitm-installer}"
AM_LOG_DIR="${AM_LOG_DIR:-/var/log/android-mitm}"
AM_INSTALL_BIN="${AM_INSTALL_BIN:-/usr/local/sbin/android-mitm}"
AM_LOCK_FILE="${AM_LOCK_FILE:-/run/android-mitm-installer.lock}"

CONF_FILE="$AM_CONF_DIR/android-mitm.conf"
SECRETS_FILE="$AM_CONF_DIR/secrets.enc"
KEY_FILE="$AM_CONF_DIR/.secrets.key"
LOG_KEEP=20

readonly PROJECT_NAME="android-mitm"
readonly PAYLOAD_MARK="__AMI_PAYLOAD__"
readonly PAYLOAD_END="__AMI_PAYLOAD_END__"   # payload sits in a never-executed heredoc (shellcheck-clean)
# Ports inside the android container (fixed; the host side is configurable)
readonly C_DASH=8090 C_SCREEN=8000 C_MITMWEB=8081 C_PROXY=8080 C_WG=51820 C_ADB=5556
# Pinned defaults. Override with --set KEY VALUE
readonly DEFAULT_BASE_IMAGE="ubuntu:24.04"
readonly DEFAULT_NODE_IMAGE="node:18-bookworm"
readonly DEFAULT_MITM_IMAGE="mitmproxy/mitmproxy:12.2.3"
readonly DEFAULT_CADDY_IMAGE="caddy:2.11.9-alpine"
readonly DEFAULT_WS_SCRCPY_REF="v0.8.1"
readonly AVD_DEVICES=(pixel_4 pixel_5 pixel_6 pixel_tablet)
readonly GPU_MODES=(swiftshader_indirect host guest)

# -----------------------------------------------------------------------------
# CONFIG MODEL (host/container settings -> $CONF_FILE)
# -----------------------------------------------------------------------------
CONF_KEYS=( INSTALL_DIR DATA_DIR FLOWS_DIR BACKUP_DIR BACKUP_KEEP
            BIND_ADDRESS PORT_DASHBOARD PORT_SCREEN PORT_MITMWEB
            DOMAIN SUB_DASHBOARD SUB_SCREEN SUB_MITMWEB HTTP_PORT HTTPS_PORT TLS_CERT_FILE TLS_KEY_FILE
            ADB_EXPOSE ADB_PORT PROXY_EXPOSE PROXY_PORT
            AVD_DEVICE AVD_RAM_MB AVD_CORES AVD_DISK_MB GPU_MODE ANDROID_API
            FLOW_KEEP FLOW_ROTATE_MB
            CONTAINER_PREFIX IMAGE_NAME BASE_IMAGE NODE_IMAGE MITM_IMAGE CADDY_IMAGE WS_SCRCPY_REF BUILD_NETWORK
            TIMEZONE AUTH_USER SERVICE_USER SERVICE_UID SERVICE_GID
            RESTART_POLICY MEM_LIMIT LOG_MAX_SIZE LOG_MAX_FILE SECRETS_BACKEND )
declare -A CFG=()
declare -A CONF_HELP=(
    [INSTALL_DIR]="Build context, compose file and Caddy config location"
    [DATA_DIR]="Persistent data: AVD, system image copy, mitmproxy CA/WireGuard keys (owned by the service account)"
    [FLOWS_DIR]="Captured mitmproxy flow files (.mitm / .har)"
    [BACKUP_DIR]="Where --backup writes archives"
    [BACKUP_KEEP]="Backup archives to keep (oldest pruned)"
    [BIND_ADDRESS]="Host address for all published ports (0.0.0.0 = all, or one IP)"
    [PORT_DASHBOARD]="LAN port: control dashboard (HTTP, login)"
    [PORT_SCREEN]="LAN port: ws-scrcpy screen + touch (HTTP, login)"
    [PORT_MITMWEB]="LAN port: mitmweb (HTTP, mitmweb password)"
    [DOMAIN]="Domain for HTTPS subdomains, e.g. domain.com (empty = LAN ports only)"
    [SUB_DASHBOARD]="Subdomain for the dashboard (e.g. android -> android.<DOMAIN>)"
    [SUB_SCREEN]="Subdomain for the screen view"
    [SUB_MITMWEB]="Subdomain for mitmweb"
    [HTTP_PORT]="Host port for HTTP->HTTPS redirects (subdomains only)"
    [HTTPS_PORT]="Host port for HTTPS (subdomains only)"
    [TLS_CERT_FILE]="Wildcard certificate / full chain PEM on this host (empty = Caddy internal CA)"
    [TLS_KEY_FILE]="Private key PEM for TLS_CERT_FILE"
    [ADB_EXPOSE]="yes | no: publish the emulator's ADB on the LAN (adb connect <host>:ADB_PORT)"
    [ADB_PORT]="Host TCP port for ADB"
    [PROXY_EXPOSE]="yes | no: also publish mitmproxy's explicit proxy port for other LAN devices"
    [PROXY_PORT]="Host TCP port for the explicit proxy (when PROXY_EXPOSE=yes)"
    [AVD_DEVICE]="Device profile: pixel_4 | pixel_5 | pixel_6 | pixel_tablet"
    [AVD_RAM_MB]="Emulator RAM in MB (1536-32768)"
    [AVD_CORES]="Emulator vCPUs (1-32)"
    [AVD_DISK_MB]="Emulator /data partition in MB (2048-262144; grows only on factory reset)"
    [GPU_MODE]="swiftshader_indirect (software) | host (passes /dev/dri) | guest"
    [ANDROID_API]="Android API level of the Google Play image (30 = Android 11, recommended for system CA)"
    [FLOW_KEEP]="Flow files to keep (oldest pruned)"
    [FLOW_ROTATE_MB]="Start a new flow file when the current one reaches this size (MB)"
    [CONTAINER_PREFIX]="Container name prefix (<prefix>-android, -mitmproxy, -caddy)"
    [IMAGE_NAME]="Local image name for the android container (tag = app version)"
    [BASE_IMAGE]="Ubuntu base image (pin by tag or @sha256 digest)"
    [NODE_IMAGE]="Node image used to build ws-scrcpy"
    [MITM_IMAGE]="mitmproxy image (pin)"
    [CADDY_IMAGE]="Caddy image (pin)"
    [WS_SCRCPY_REF]="ws-scrcpy git tag to build"
    [BUILD_NETWORK]="docker build network: default or host (host helps behind a local proxy)"
    [TIMEZONE]="Container timezone"
    [AUTH_USER]="Basic-auth login for dashboard + screen (empty = no login; password kept in the vault)"
    [SERVICE_USER]="Service account the containers run as (nologin, not in docker group)"
    [SERVICE_UID]="Fixed UID for a new service account (empty = system-assigned)"
    [SERVICE_GID]="Fixed GID for a new service account (empty = system-assigned)"
    [RESTART_POLICY]="unless-stopped | always | on-failure | no"
    [MEM_LIMIT]="Memory limit for the android container, e.g. 8g (empty = none)"
    [LOG_MAX_SIZE]="docker json-file log size before rotation, e.g. 10m"
    [LOG_MAX_FILE]="docker log files to keep"
    [SECRETS_BACKEND]="auto | systemd-creds | openssl (vault encryption)"
)

# -----------------------------------------------------------------------------
# SECRETS MODEL (encrypted -> $SECRETS_FILE)
# -----------------------------------------------------------------------------
SECRET_KEYS=( AUTH_PASS MITM_WEB_PASS )
declare -A SECRETS=()
SECRETS_LOADED=0
CONFIG_LOADED=0

# -----------------------------------------------------------------------------
# RUNTIME STATE
# -----------------------------------------------------------------------------
DRY_RUN=0
ASSUME_YES=0
CONFIRM_KEYWORD=""
WITH_AVD=0
SOURCE_OVERRIDE=""
SRC_DIR="" SRC_KIND="" PAYLOAD_TMP=""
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
    mkdir -p "$AM_LOG_DIR"
    chmod 750 "$AM_LOG_DIR"
    LOG_FILE="$AM_LOG_DIR/installer-$(date +%F_%H-%M-%S).log"
    : >"$LOG_FILE"
    chmod 640 "$LOG_FILE"
    local old
    while IFS= read -r old; do rm -f -- "$old"; done < <(ls -1t "$AM_LOG_DIR"/installer-*.log 2>/dev/null | tail -n +$((LOG_KEEP + 1)))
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
    tmp=$(mktemp "$(dirname "$path")/.am-tmp.XXXXXX")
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

gen_password() { openssl rand -base64 18 | tr -d '\n/+=' | cut -c1-16; }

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
valid_range()    { [[ "$1" =~ ^[0-9]{1,6}$ ]] && (( 10#$1 >= $2 && 10#$1 <= $3 )); }
valid_size()     { [[ "$1" =~ ^[0-9]{1,6}[kmg]$ ]]; }
valid_memlimit() { [[ -z "$1" ]] || valid_size "$1"; }
valid_image()    { [[ "$1" =~ ^[a-z0-9][a-z0-9._/:-]*(@sha256:[0-9a-f]{64})?$ && "$1" != *'$'* ]]; }
valid_tz()       { [[ "$1" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+){0,2}$ ]]; }
valid_domain()   { [[ -z "$1" ]] || [[ "$1" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]; }
valid_label()    { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; }
valid_yesno()    { in_list "$1" yes no; }
valid_gitref()   { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]{0,99}$ ]]; }
valid_opt_file() { [[ -z "$1" ]] || valid_abs_path "$1"; }

# validate_key KEY VALUE -> 0 if valid
validate_key() {
    local k=$1 v=$2
    case "$k" in
        INSTALL_DIR|DATA_DIR|FLOWS_DIR|BACKUP_DIR) valid_abs_path "$v" && safe_path "$v" ;;
        BACKUP_KEEP|LOG_MAX_FILE)          valid_uint "$v" ;;
        FLOW_KEEP)                         valid_range "$v" 1 10000 ;;
        FLOW_ROTATE_MB)                    valid_range "$v" 16 65536 ;;
        BIND_ADDRESS)                      valid_bind "$v" ;;
        PORT_DASHBOARD|PORT_SCREEN|PORT_MITMWEB|HTTP_PORT|HTTPS_PORT|ADB_PORT|PROXY_PORT) valid_port "$v" ;;
        DOMAIN)                            valid_domain "$v" ;;
        SUB_DASHBOARD|SUB_SCREEN|SUB_MITMWEB) valid_label "$v" ;;
        TLS_CERT_FILE|TLS_KEY_FILE)        valid_opt_file "$v" ;;
        ADB_EXPOSE|PROXY_EXPOSE)           valid_yesno "$v" ;;
        AVD_DEVICE)                        in_list "$v" "${AVD_DEVICES[@]}" ;;
        AVD_RAM_MB)                        valid_range "$v" 1536 32768 ;;
        AVD_CORES)                         valid_range "$v" 1 32 ;;
        AVD_DISK_MB)                       valid_range "$v" 2048 262144 ;;
        GPU_MODE)                          in_list "$v" "${GPU_MODES[@]}" ;;
        ANDROID_API)                       valid_range "$v" 30 35 ;;
        CONTAINER_PREFIX|IMAGE_NAME)       valid_name "$v" ;;
        BASE_IMAGE|NODE_IMAGE|MITM_IMAGE|CADDY_IMAGE) valid_image "$v" ;;
        WS_SCRCPY_REF)                     valid_gitref "$v" ;;
        BUILD_NETWORK)                     in_list "$v" default host ;;
        TIMEZONE)                          valid_tz "$v" ;;
        AUTH_USER)                         valid_webuser "$v" ;;
        SERVICE_USER)                      valid_user "$v" ;;
        SERVICE_UID|SERVICE_GID)           valid_id "$v" ;;
        RESTART_POLICY)                    in_list "$v" unless-stopped always on-failure no ;;
        MEM_LIMIT)                         valid_memlimit "$v" ;;
        LOG_MAX_SIZE)                      valid_size "$v" ;;
        SECRETS_BACKEND)                   in_list "$v" auto systemd-creds openssl ;;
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

# gids of the device nodes the android container needs (kvm, and /dev/dri for GPU_MODE=host)
device_gids() {
    local -a gids=() f g
    [[ -e /dev/kvm ]] && gids+=("$(stat -c %g /dev/kvm)")
    if [[ "${CFG[GPU_MODE]}" == host ]]; then
        for f in /dev/dri/renderD* /dev/dri/card*; do [[ -e "$f" ]] && gids+=("$(stat -c %g "$f")"); done
    fi
    for g in "${gids[@]}"; do [[ "$g" != 0 ]] && printf '%s\n' "$g"; done | sort -un
}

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
        [INSTALL_DIR]="/opt/android-mitm"
        [DATA_DIR]="/opt/android-mitm/data"
        [FLOWS_DIR]="/opt/android-mitm/flows"
        [BACKUP_DIR]="/var/backups/android-mitm"
        [BACKUP_KEEP]="5"
        [BIND_ADDRESS]="0.0.0.0"
        [PORT_DASHBOARD]="8090"
        [PORT_SCREEN]="8000"
        [PORT_MITMWEB]="8081"
        [DOMAIN]=""
        [SUB_DASHBOARD]="android"
        [SUB_SCREEN]="android-screen"
        [SUB_MITMWEB]="mitm"
        [HTTP_PORT]="80"
        [HTTPS_PORT]="443"
        [TLS_CERT_FILE]=""
        [TLS_KEY_FILE]=""
        [ADB_EXPOSE]="yes"
        [ADB_PORT]="5555"
        [PROXY_EXPOSE]="no"
        [PROXY_PORT]="8080"
        [AVD_DEVICE]="pixel_4"
        [AVD_RAM_MB]="4096"
        [AVD_CORES]="4"
        [AVD_DISK_MB]="8192"
        [GPU_MODE]="swiftshader_indirect"
        [ANDROID_API]="30"
        [FLOW_KEEP]="50"
        [FLOW_ROTATE_MB]="512"
        [CONTAINER_PREFIX]="android-mitm"
        [IMAGE_NAME]="android-mitm"
        [BASE_IMAGE]="$DEFAULT_BASE_IMAGE"
        [NODE_IMAGE]="$DEFAULT_NODE_IMAGE"
        [MITM_IMAGE]="$DEFAULT_MITM_IMAGE"
        [CADDY_IMAGE]="$DEFAULT_CADDY_IMAGE"
        [WS_SCRCPY_REF]="$DEFAULT_WS_SCRCPY_REF"
        [BUILD_NETWORK]="default"
        [TIMEZONE]="$(detect_timezone)"
        [AUTH_USER]="admin"
        [SERVICE_USER]="androidmitm"
        [SERVICE_UID]=""
        [SERVICE_GID]=""
        [RESTART_POLICY]="unless-stopped"
        [MEM_LIMIT]=""
        [LOG_MAX_SIZE]="10m"
        [LOG_MAX_FILE]="3"
        [SECRETS_BACKEND]="auto"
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
        printf '# Edit with the menu (Settings) or: %s --set KEY VALUE\n' "$(basename "$AM_INSTALL_BIN")"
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

# check_config_consistency -- cross-key rules (returns 1 and logs on the first problem)
check_config_consistency() {
    local -a ports=("${CFG[PORT_DASHBOARD]}" "${CFG[PORT_SCREEN]}" "${CFG[PORT_MITMWEB]}")
    [[ "${CFG[ADB_EXPOSE]}" == yes ]] && ports+=("${CFG[ADB_PORT]}")
    [[ "${CFG[PROXY_EXPOSE]}" == yes ]] && ports+=("${CFG[PROXY_PORT]}")
    [[ -n "${CFG[DOMAIN]}" ]] && ports+=("${CFG[HTTP_PORT]}" "${CFG[HTTPS_PORT]}")
    local dup; dup=$(printf '%s\n' "${ports[@]}" | sort | uniq -d | head -n1)
    [[ -z "$dup" ]] || { log_error "Port $dup is used twice in the settings."; return 1; }
    if [[ -n "${CFG[DOMAIN]}" ]]; then
        local p; for p in "${CFG[PORT_DASHBOARD]}" "${CFG[PORT_SCREEN]}" "${CFG[PORT_MITMWEB]}"; do
            in_list "$p" 80 443 && { log_error "LAN port $p collides with Caddy's HTTP/HTTPS listener."; return 1; }
        done
        local s; s=$(printf '%s\n' "${CFG[SUB_DASHBOARD]}" "${CFG[SUB_SCREEN]}" "${CFG[SUB_MITMWEB]}" | sort | uniq -d | head -n1)
        [[ -z "$s" ]] || { log_error "Subdomain '$s' is used twice."; return 1; }
    fi
    if [[ -n "${CFG[TLS_CERT_FILE]}" || -n "${CFG[TLS_KEY_FILE]}" ]]; then
        [[ -n "${CFG[TLS_CERT_FILE]}" && -n "${CFG[TLS_KEY_FILE]}" ]] || { log_error "Set both TLS_CERT_FILE and TLS_KEY_FILE (or neither)."; return 1; }
    fi
    return 0
}

show_config() {
    ensure_config
    local k
    printf '\n  %sContainer / host settings%s (%s)\n' "$B" "$NC" "$CONF_FILE"
    for k in "${CONF_KEYS[@]}"; do
        printf '    %-18s %-30s %s%s%s\n' "$k" "${CFG[$k]:-(empty)}" "$D" "${CONF_HELP[$k]}" "$NC"
    done
}

# -----------------------------------------------------------------------------
# SECRETS VAULT (dashboard login password, mitmweb password)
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
        printf '# android-mitm-secrets v1 backend=%s\n' "$backend"
        case "$backend" in
            systemd-creds) systemd-creds encrypt --name=android-mitm-secrets - - ;;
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
    [[ "$hdr" == "# android-mitm-secrets v1 backend="* ]] || return 1
    backend=${hdr##*backend=}
    case "$backend" in
        systemd-creds) tail -n +2 "$SECRETS_FILE" | systemd-creds decrypt --name=android-mitm-secrets - - ;;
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

# secrets_init  -- generate any missing password (login + mitmweb) and show it once
secrets_init() {
    load_secrets
    local pw note="$AM_CONF_DIR/initial-passwords" text=""
    if (( DRY_RUN )); then log_info "[dry-run] would generate missing passwords"; return 0; fi
    if [[ -n "${CFG[AUTH_USER]}" && -z "${SECRETS[AUTH_PASS]:-}" ]]; then
        pw=$(gen_password); SECRETS[AUTH_PASS]=$pw
        log_ok "Generated dashboard/screen password for '${CFG[AUTH_USER]}': ${B}${pw}${NC}"
        text+="dashboard+screen login: ${CFG[AUTH_USER]} / $pw"$'\n'
    fi
    if [[ -z "${SECRETS[MITM_WEB_PASS]:-}" ]]; then
        pw=$(gen_password); SECRETS[MITM_WEB_PASS]=$pw
        log_ok "Generated mitmweb password: ${B}${pw}${NC}"
        text+="mitmweb password: $pw"$'\n'
    fi
    if [[ -n "$text" ]]; then
        save_secrets
        ( umask 077; printf '%s' "$text" >>"$note" )
        log_info "Also saved to $note (root-only). Change them with Settings (menu 2), then delete that file."
    fi
    [[ -n "${CFG[AUTH_USER]}" ]] || log_warn "Dashboard/screen login is OFF (AUTH_USER empty): anyone who reaches the ports controls the emulator."
    return 0
}

# set_password KEY LABEL  -- prompt (or one stdin line when piped) for a new password
set_password() {
    local key=$1 label=$2 pw=""
    ensure_config
    load_secrets
    if is_tty && (( ! ASSUME_YES )); then
        while [[ ${#pw} -lt 8 ]]; do
            ask_secret pw "New $label password (8+ chars, Enter = generate one)"
            [[ -z "$pw" ]] && break
            [[ ${#pw} -lt 8 ]] && log_warn "Too short."
        done
    elif ! is_tty; then
        IFS= read -r pw || true
    fi
    if [[ -z "$pw" ]]; then pw=$(gen_password); log_ok "Generated $label password: ${B}${pw}${NC}"; fi
    SECRETS[$key]=$pw
    save_secrets
    run rm -f -- "$AM_CONF_DIR/initial-passwords"
    log_ok "$label password updated (takes effect on --apply / restart)."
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

# check_kvm -- the emulator needs hardware virtualization through /dev/kvm
check_kvm() {
    if [[ ! -e /dev/kvm ]]; then
        if grep -Eqw 'vmx|svm' /proc/cpuinfo 2>/dev/null; then
            log_info "/dev/kvm missing; loading the KVM kernel module"
            if grep -qw vmx /proc/cpuinfo; then run modprobe kvm_intel || true; else run modprobe kvm_amd || true; fi
            (( DRY_RUN )) || sleep 1
        fi
    fi
    if [[ ! -e /dev/kvm ]]; then
        (( DRY_RUN )) && { log_warn "/dev/kvm not present (dry-run continues)."; return 0; }
        if grep -Eqw 'vmx|svm' /proc/cpuinfo 2>/dev/null; then
            die "/dev/kvm is missing although the CPU supports virtualization. Check that VT-x/AMD-V is enabled in the BIOS and the kvm module loads (dmesg | grep -i kvm)."
        fi
        die "No hardware virtualization (no vmx/svm CPU flag, no /dev/kvm). Enable VT-x/AMD-V in the BIOS, or on a Hyper-V VM: Set-VMProcessor -VMName <vm> -ExposeVirtualizationExtensions \$true (VM powered off)."
    fi
    [[ -c /dev/kvm ]] || die "/dev/kvm is not a character device."
    log_ok "KVM: /dev/kvm present ($(stat -c '%A %U:%G' /dev/kvm))"
}

preflight() {
    log_step "Preflight checks"
    ensure_config
    (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )) || die "bash 4.4+ required."
    detect_os
    local arch; arch=$(dpkg --print-architecture)
    [[ "$arch" == amd64 ]] || die "Unsupported architecture: $arch (the x86_64 Google Play system image needs amd64)."
    log_ok "OS: $OS_ID $OS_CODENAME ($arch)"
    check_config_consistency || die "Fix the settings first (menu 2, or --set)."
    ensure_prereqs
    check_kvm
    local mem_mb; mem_mb=$(awk '/MemTotal/ {print int($2 / 1024)}' /proc/meminfo)
    (( mem_mb >= CFG[AVD_RAM_MB] + 2048 )) || log_warn "Host RAM ${mem_mb} MB is tight for AVD_RAM_MB=${CFG[AVD_RAM_MB]} (+ about 2 GB overhead)."
    local parent free_gb; parent=${CFG[DATA_DIR]}; while [[ ! -d "$parent" ]]; do parent=$(dirname "$parent"); done
    free_gb=$(df -Pk "$parent" | awk 'NR==2 {print int($4 / 1048576)}')
    (( free_gb >= 20 )) || log_warn "Only ${free_gb} GB free under $parent: image build + system image + AVD need about 20 GB."
    init_source
    log_ok "Source: $SRC_KIND ($SRC_DIR, app v$(app_version_of "$SRC_DIR"))"
}

# tool -> Debian/Ubuntu package that provides it
declare -A PREREQ_PKG=(
    [curl]=curl [tar]=tar [gzip]=gzip [openssl]=openssl [ip]=iproute2 [awk]=gawk [sed]=sed
    [base64]=coreutils [sha256sum]=coreutils [flock]=util-linux [find]=findutils [getent]=libc-bin
    [useradd]=passwd [groupadd]=passwd [dpkg]=dpkg [modprobe]=kmod [df]=coreutils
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
        log_ok "Prerequisites present (curl, openssl, iproute2, gawk, coreutils, util-linux, kmod, ...)"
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
                                          --shell /usr/sbin/nologin --comment "android-mitm service account")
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
is_source_dir() { [[ -f "$1/Dockerfile" && -f "$1/app/app.py" && -f "$1/app/static/index.html" && -f "$1/app/bin/start.sh" ]]; }

# Embedded source: the end of this file holds "__AMI_PAYLOAD__ app=X sha256=Y" followed by a
# base64 tar.gz of Dockerfile + app/ (+ docs). --build-standalone regenerates it.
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
        is_source_dir "$SOURCE_OVERRIDE" || die "--source $SOURCE_OVERRIDE has no Dockerfile + app/app.py + app/static/index.html + app/bin/start.sh"
        SRC_DIR=$(readlink -f "$SOURCE_OVERRIDE"); SRC_KIND="--source"; return 0
    fi
    if is_source_dir "$SCRIPT_DIR"; then SRC_DIR=$SCRIPT_DIR; SRC_KIND="checkout"; return 0; fi
    if has_payload; then
        PAYLOAD_TMP=$(mktemp -d "${TMPDIR:-/tmp}/ami-src.XXXXXX")
        extract_payload "$PAYLOAD_TMP" || die "Could not unpack the embedded source from $SCRIPT_PATH."
        SRC_DIR=$PAYLOAD_TMP; SRC_KIND="embedded"; return 0
    fi
    if is_source_dir "${CFG[INSTALL_DIR]}/src"; then SRC_DIR="${CFG[INSTALL_DIR]}/src"; SRC_KIND="installed"; return 0; fi
    die "No app source: this copy of the installer has no embedded source and no Dockerfile + app/ next to it. Use the release installer or pass --source DIR."
}

# build_standalone OUT  -- write a self-contained installer (this script + embedded source)
build_standalone() {
    local out=$1 tmp sum ver
    init_source
    ver=$(app_version_of "$SRC_DIR")
    tmp=$(mktemp -d)
    local -a items=(Dockerfile app) f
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
    run chmod -R a+rX "$dst/app"
    run cp -f "$src/Dockerfile" "$dst/Dockerfile"
    [[ -f "$src/.dockerignore" ]] && run cp -f "$src/.dockerignore" "$dst/.dockerignore"
    local f; for f in README.md QUICKSTART.md CHANGELOG.md LICENSE; do [[ -f "$src/$f" ]] && run cp -f "$src/$f" "$dst/$f"; done
    log_ok "Copied app v$APP_VERSION from $src to $dst"
}

install_self() {
    [[ "$SCRIPT_PATH" == "$AM_INSTALL_BIN" ]] && return 0
    run install -m 0755 "$SCRIPT_PATH" "$AM_INSTALL_BIN"
    run cp -f "$SCRIPT_PATH" "${CFG[INSTALL_DIR]}/src/$(basename "$SCRIPT_PATH")"
    log_ok "Installer available as $AM_INSTALL_BIN"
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
# NAMES / URLS
# -----------------------------------------------------------------------------
compose_file()   { printf '%s/docker-compose.yml' "${CFG[INSTALL_DIR]}"; }
caddy_file()     { printf '%s/caddy/Caddyfile' "${CFG[INSTALL_DIR]}"; }
image_ref()      { printf '%s:%s' "${CFG[IMAGE_NAME]}" "$(current_app_version)"; }
c_android()      { printf '%s-android' "${CFG[CONTAINER_PREFIX]}"; }
c_mitm()         { printf '%s-mitmproxy' "${CFG[CONTAINER_PREFIX]}"; }
c_caddy()        { printf '%s-caddy' "${CFG[CONTAINER_PREFIX]}"; }
fqdn()           { printf '%s.%s' "$1" "${CFG[DOMAIN]}"; }
https_suffix()   { [[ "${CFG[HTTPS_PORT]}" == 443 ]] || printf ':%s' "${CFG[HTTPS_PORT]}"; }
sub_url()        { printf 'https://%s%s/' "$(fqdn "$1")" "$(https_suffix)"; }

bind_spec() {   # bind_spec HOSTPORT CONTAINERPORT [proto]
    local b=${CFG[BIND_ADDRESS]}
    [[ "$b" == *:* ]] && b="[$b]"
    printf '%s:%s:%s%s' "$b" "$1" "$2" "${3:+/$3}"
}

lan_host() {
    local ip b=${CFG[BIND_ADDRESS]}
    if [[ "$b" == 0.0.0.0 || "$b" == "::" ]]; then ip=$(detect_ip); ip=${ip:-localhost}; else ip=$b; fi
    [[ "$ip" == *:* ]] && ip="[$ip]"
    printf '%s' "$ip"
}

# -----------------------------------------------------------------------------
# CADDY (front door: basic auth on dashboard + screen, HTTPS subdomains)
# -----------------------------------------------------------------------------
# render_caddyfile HASH  -- HASH = bcrypt of AUTH_PASS (empty when AUTH_USER is empty)
render_caddyfile() {
    local hash=$1 login=""
    [[ -n "${CFG[AUTH_USER]}" && -n "$hash" ]] && login="	import login"
    cat <<EOF
# Generated by $SCRIPT_NAME v$SCRIPT_VERSION -- do not edit; change settings with the installer.
{
	admin off
	persist_config off
}
EOF
    if [[ -n "$login" ]]; then
        cat <<EOF

(login) {
	basic_auth {
		${CFG[AUTH_USER]} $hash
	}
}
EOF
    fi
    local tls_line="	tls internal"
    [[ -n "${CFG[TLS_CERT_FILE]}" ]] && tls_line="	tls /certs/cert.pem /certs/key.pem"
    if [[ -n "${CFG[DOMAIN]}" ]]; then
        cat <<EOF

https://$(fqdn "${CFG[SUB_DASHBOARD]}") {
$tls_line
$login
	reverse_proxy android:$C_DASH
}

https://$(fqdn "${CFG[SUB_SCREEN]}") {
$tls_line
$login
	reverse_proxy android:$C_SCREEN
}

https://$(fqdn "${CFG[SUB_MITMWEB]}") {
$tls_line
	reverse_proxy android:$C_MITMWEB
}
EOF
    fi
    cat <<EOF

http://:${CFG[PORT_DASHBOARD]} {
$login
	reverse_proxy android:$C_DASH
}

http://:${CFG[PORT_SCREEN]} {
$login
	reverse_proxy android:$C_SCREEN
}

http://:${CFG[PORT_MITMWEB]} {
	reverse_proxy android:$C_MITMWEB
}
EOF
}

# caddy_hash  -- bcrypt the login password with the pinned Caddy image (password on stdin, never argv)
caddy_hash() {
    load_secrets
    local h
    h=$(printf '%s\n' "${SECRETS[AUTH_PASS]}" | docker run --rm -i --network none "${CFG[CADDY_IMAGE]}" caddy hash-password 2>/dev/null | tail -n1) || true
    [[ "$h" == \$2* ]] || die "Could not hash the login password with ${CFG[CADDY_IMAGE]} (docker pull ${CFG[CADDY_IMAGE]}?)"
    printf '%s' "$h"
}

write_caddyfile() {
    local hash=""
    if [[ -n "${CFG[AUTH_USER]}" ]]; then
        if (( DRY_RUN )); then hash='$2a$14$dry-run'; else run_logged docker pull -q "${CFG[CADDY_IMAGE]}" >/dev/null; hash=$(caddy_hash); fi
    fi
    run install -d -m 0755 -o root -g root "${CFG[INSTALL_DIR]}/caddy"
    run install -d -m 0700 -o root -g root "${CFG[INSTALL_DIR]}/caddy/data" "${CFG[INSTALL_DIR]}/caddy/config"
    render_caddyfile "$hash" | write_file "$(caddy_file)" 600 root:root
    log_ok "Caddy config: $(caddy_file)"
}

# -----------------------------------------------------------------------------
# COMPOSE
# -----------------------------------------------------------------------------
render_compose() {
    resolve_ids
    local -a gids=(); mapfile -t gids < <(device_gids)
    local screen_url="" mitm_url="" adb_lan=""
    if [[ -n "${CFG[DOMAIN]}" ]]; then screen_url=$(sub_url "${CFG[SUB_SCREEN]}"); mitm_url=$(sub_url "${CFG[SUB_MITMWEB]}"); fi
    [[ "${CFG[ADB_EXPOSE]}" == yes ]] && adb_lan="$(lan_host):${CFG[ADB_PORT]}"
    cat <<EOF
# Generated by $SCRIPT_NAME v$SCRIPT_VERSION -- do not edit; change settings with the installer.
# Passwords are injected by the installer at start time and never written here.
name: $PROJECT_NAME

services:
  android:
    image: "$(image_ref)"
    pull_policy: never          # built locally by the installer (--apply / --rebuild)
    container_name: "$(c_android)"
    hostname: android
    user: "$PUID:$PGID"
EOF
    if (( ${#gids[@]} )); then
        printf '    group_add: [%s]\n' "$(printf '"%s",' "${gids[@]}" | sed 's/,$//')"
    fi
    printf '    devices:\n      - "/dev/kvm:/dev/kvm"\n'
    [[ "${CFG[GPU_MODE]}" == host ]] && printf '      - "/dev/dri:/dev/dri"\n'
    cat <<EOF
    restart: "${CFG[RESTART_POLICY]}"
    init: true
    stop_grace_period: 60s
    shm_size: "512m"
    cap_drop: ["ALL"]
    security_opt: ["no-new-privileges:true"]
    environment:
      TZ: "${CFG[TIMEZONE]}"
      AVD_DEVICE: "${CFG[AVD_DEVICE]}"
      AVD_RAM_MB: "${CFG[AVD_RAM_MB]}"
      AVD_CORES: "${CFG[AVD_CORES]}"
      AVD_DISK_MB: "${CFG[AVD_DISK_MB]}"
      GPU_MODE: "${CFG[GPU_MODE]}"
      ADB_EXPOSE: "${CFG[ADB_EXPOSE]}"
      ADB_LAN: "$adb_lan"
      PROXY_PORT: "$C_PROXY"
      WG_PORT: "$C_WG"
      SCREEN_URL: "$screen_url"
      MITMWEB_URL: "$mitm_url"
      SCREEN_PUBLIC_PORT: "${CFG[PORT_SCREEN]}"
      MITMWEB_PUBLIC_PORT: "${CFG[PORT_MITMWEB]}"
      AMI_MITM_CONF: "/mitm"
      AMI_FLOWS: "/flows"
EOF
    local -a ports=()
    [[ "${CFG[ADB_EXPOSE]}" == yes ]] && ports+=("$(bind_spec "${CFG[ADB_PORT]}" "$C_ADB")")
    [[ "${CFG[PROXY_EXPOSE]}" == yes ]] && ports+=("$(bind_spec "${CFG[PROXY_PORT]}" "$C_PROXY")")
    if (( ${#ports[@]} )); then
        printf '    ports:\n'; printf '      - "%s"\n' "${ports[@]}"
    fi
    cat <<EOF
    volumes:
      - "${CFG[DATA_DIR]}:/data"
      - "${CFG[DATA_DIR]}/mitm:/mitm:ro"
      - "${CFG[FLOWS_DIR]}:/flows"
EOF
    [[ -n "${CFG[MEM_LIMIT]}" ]] && printf '    mem_limit: "%s"\n' "${CFG[MEM_LIMIT]}"
    render_logging
    cat <<EOF

  mitmproxy:
    image: "${CFG[MITM_IMAGE]}"
    container_name: "$(c_mitm)"
    network_mode: "service:android"   # the emulator reaches it at 10.0.2.2
    depends_on: ["android"]
    user: "$PUID:$PGID"
    entrypoint: ["/bin/sh", "/opt/run/mitm-run.sh"]
    restart: "${CFG[RESTART_POLICY]}"
    init: true
    read_only: true
    tmpfs:
      - "/tmp:size=256m,mode=1777"
    cap_drop: ["ALL"]
    security_opt: ["no-new-privileges:true"]
    environment:
      TZ: "${CFG[TIMEZONE]}"
      PROXY_PORT: "$C_PROXY"
      WG_PORT: "$C_WG"
      MITMWEB_PORT: "$C_MITMWEB"
      FLOW_KEEP: "${CFG[FLOW_KEEP]}"
      FLOW_ROTATE_MB: "${CFG[FLOW_ROTATE_MB]}"
      MITM_WEB_PASS: "\${AMI_MITM_PASS:?start with $SCRIPT_NAME (it injects the mitmweb password)}"
    volumes:
      - "${CFG[DATA_DIR]}/mitm:/conf"
      - "${CFG[FLOWS_DIR]}:/flows"
      - "${CFG[INSTALL_DIR]}/src/app/bin/mitm-run.sh:/opt/run/mitm-run.sh:ro"
EOF
    render_logging
    cat <<EOF

  caddy:
    image: "${CFG[CADDY_IMAGE]}"
    container_name: "$(c_caddy)"
    depends_on: ["android"]
    restart: "${CFG[RESTART_POLICY]}"
    read_only: true
    tmpfs:
      - "/tmp:size=16m,mode=1777"
    cap_drop: ["ALL"]
    cap_add: ["NET_BIND_SERVICE"]
    security_opt: ["no-new-privileges:true"]
    environment:
      TZ: "${CFG[TIMEZONE]}"
    ports:
      - "$(bind_spec "${CFG[PORT_DASHBOARD]}" "${CFG[PORT_DASHBOARD]}")"
      - "$(bind_spec "${CFG[PORT_SCREEN]}" "${CFG[PORT_SCREEN]}")"
      - "$(bind_spec "${CFG[PORT_MITMWEB]}" "${CFG[PORT_MITMWEB]}")"
EOF
    if [[ -n "${CFG[DOMAIN]}" ]]; then
        printf '      - "%s"\n' "$(bind_spec "${CFG[HTTP_PORT]}" 80)" "$(bind_spec "${CFG[HTTPS_PORT]}" 443)"
    fi
    cat <<EOF
    volumes:
      - "$(caddy_file):/etc/caddy/Caddyfile:ro"
      - "${CFG[INSTALL_DIR]}/caddy/data:/data"
      - "${CFG[INSTALL_DIR]}/caddy/config:/config"
EOF
    if [[ -n "${CFG[TLS_CERT_FILE]}" ]]; then
        printf '      - "%s:/certs/cert.pem:ro"\n      - "%s:/certs/key.pem:ro"\n' "${CFG[TLS_CERT_FILE]}" "${CFG[TLS_KEY_FILE]}"
    fi
    render_logging
}

render_logging() {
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

# compose_run ARGS...  -- docker compose for this project, mitmweb password injected via the environment
compose_run() {
    local f; f=$(compose_file)
    if (( DRY_RUN )); then run docker compose -f "$f" -p "$PROJECT_NAME" "$@"; return 0; fi
    [[ -f "$f" ]] || die "No compose file yet ($f). Run --install or --apply first."
    _log_file RUN "docker compose -f $f -p $PROJECT_NAME $*"
    load_secrets
    [[ -n "${SECRETS[MITM_WEB_PASS]:-}" ]] || die "mitmweb password missing from the vault (run --install or --password mitmweb)."
    AMI_MITM_PASS="${SECRETS[MITM_WEB_PASS]}" docker compose -f "$f" -p "$PROJECT_NAME" "$@"
}

run_compose_logged() {
    if (( DRY_RUN )); then compose_run "$@"; return 0; fi
    if [[ -n "$LOG_FILE" ]]; then compose_run "$@" 2>&1 | tee -a "$LOG_FILE"; else compose_run "$@"; fi
}

container_state() {   # container_state NAME
    local v; v=$(docker inspect -f '{{.State.Status}}' "$1" 2>/dev/null | tr -d '[:space:]') || v=""
    printf '%s' "${v:-absent}"
}
container_health() {
    local v; v=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}}' "$1" 2>/dev/null | tr -d '[:space:]') || v=""
    printf '%s' "${v:-absent}"
}
is_running() { [[ "$(container_state "$(c_android)")" == running ]]; }

wait_healthy() {
    (( DRY_RUN )) && return 0
    local i h c; c=$(c_android)
    for (( i = 0; i < 60; i++ )); do
        h=$(container_health "$c")
        case "$h" in
            healthy)   log_ok "android container healthy (the emulator keeps booting in the background)"; return 0 ;;
            unhealthy) break ;;
        esac
        [[ "$(container_state "$c")" =~ ^(exited|dead|absent)$ ]] && break
        sleep 2
    done
    log_error "android container did not become healthy (state $(container_state "$c"), health $(container_health "$c")). Last log lines:"
    docker logs --tail 30 "$c" 2>&1 | sed 's/^/    /' >&2 || true
    return 1
}

# -----------------------------------------------------------------------------
# STACK
# -----------------------------------------------------------------------------
ensure_dirs() {
    log_step "Folders"
    resolve_ids
    run install -d -m 0755 -o root -g root "${CFG[INSTALL_DIR]}"
    run install -d -m 0700 -o "$PUID" -g "$PGID" "${CFG[DATA_DIR]}" "${CFG[DATA_DIR]}/mitm"
    run install -d -m 0750 -o "$PUID" -g "$PGID" "${CFG[FLOWS_DIR]}"
    local d
    for d in "${CFG[DATA_DIR]}" "${CFG[FLOWS_DIR]}"; do
        if [[ -d "$d" ]] && [[ -n "$(find "$d" ! -uid "$PUID" -print -quit 2>/dev/null)" ]]; then
            run chown -R "$PUID:$PGID" "$d"
            log_info "Re-owned $d to $PUID:$PGID"
        fi
    done
    run install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    log_ok "Install ${CFG[INSTALL_DIR]}  data ${CFG[DATA_DIR]}  flows ${CFG[FLOWS_DIR]} (${PUID}:${PGID})"
}

# build_cmd [nocache]  -- prints the docker build argv, one per line
build_cmd() {
    local -a a=(docker build -t "$(image_ref)"
                --build-arg "BASE_IMAGE=${CFG[BASE_IMAGE]}"
                --build-arg "NODE_IMAGE=${CFG[NODE_IMAGE]}"
                --build-arg "WS_SCRCPY_REF=${CFG[WS_SCRCPY_REF]}"
                --build-arg "ANDROID_API=${CFG[ANDROID_API]}"
                --build-arg "APP_VERSION=$(current_app_version)"
                --label "net.certifiedgeeks.android-mitm.installer=$SCRIPT_VERSION"
                --label "net.certifiedgeeks.android-mitm.api=${CFG[ANDROID_API]}")
    [[ "${CFG[BUILD_NETWORK]}" != default ]] && a+=(--network "${CFG[BUILD_NETWORK]}")
    [[ "${1:-}" == nocache ]] && a+=(--no-cache --pull)
    a+=("${CFG[INSTALL_DIR]}/src")
    printf '%s\n' "${a[@]}"
}

# The built image bakes in ANDROID_API; a different API needs a rebuild even with the same app version
image_matches_config() {
    local api; api=$(docker image inspect -f '{{ index .Config.Labels "net.certifiedgeeks.android-mitm.api" }}' "$(image_ref)" 2>/dev/null) || return 1
    [[ "$api" == "${CFG[ANDROID_API]}" ]]
}

stack_build() {   # stack_build [nocache]
    log_step "Build image $(image_ref)"
    log_info "First build downloads the Android emulator + Google Play system image and builds ws-scrcpy (several GB, 10-20 min)."
    local -a cmd; mapfile -t cmd < <(build_cmd "${1:-}")
    run_logged "${cmd[@]}"
    log_ok "Image $(image_ref) built (base ${CFG[BASE_IMAGE]}, API ${CFG[ANDROID_API]})"
    run_logged docker pull -q "${CFG[MITM_IMAGE]}" >/dev/null
    log_ok "Pulled ${CFG[MITM_IMAGE]}"
}

stack_up() {
    log_step "Start containers"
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
    write_caddyfile
    write_compose
    install_self
    if [[ "$mode" == nocache ]] || ! docker image inspect "$(image_ref)" >/dev/null 2>&1 || ! image_matches_config; then
        stack_build "$([[ "$mode" == nocache ]] && echo nocache || true)"
    elif [[ "$mode" == build ]]; then
        log_ok "Image $(image_ref) present (use Rebuild to force)"
    fi
    run_compose_logged up -d --no-build --remove-orphans --force-recreate
    wait_healthy
    show_urls
    state_set last_apply "$(date '+%F %T') app v$(current_app_version)"
}

stack_stop() {
    log_step "Stop containers"
    ensure_config
    [[ -f "$(compose_file)" ]] || { log_info "Not installed."; return 0; }
    run_compose_logged down
    log_ok "Stopped (AVD, CA and flows kept in ${CFG[DATA_DIR]} / ${CFG[FLOWS_DIR]})"
}

# Recreate all three: mitmproxy shares the android container's network namespace
stack_restart() {
    log_step "Restart containers"
    ensure_config
    write_caddyfile
    write_compose
    run_compose_logged up -d --no-build --force-recreate --remove-orphans
    wait_healthy
    show_urls
}

show_urls() {
    ensure_config
    local ip; ip=$(lan_host)
    load_secrets
    log_info "Dashboard : ${B}http://${ip}:${CFG[PORT_DASHBOARD]}/${NC}$([[ -n "${CFG[AUTH_USER]}" ]] && printf '  (login: %s)' "${CFG[AUTH_USER]}")"
    log_info "Screen    : ${B}http://${ip}:${CFG[PORT_SCREEN]}/${NC}"
    log_info "mitmweb   : ${B}http://${ip}:${CFG[PORT_MITMWEB]}/${NC}  (mitmweb password)"
    if [[ -n "${CFG[DOMAIN]}" ]]; then
        log_info "HTTPS     : $(sub_url "${CFG[SUB_DASHBOARD]}")  $(sub_url "${CFG[SUB_SCREEN]}")  $(sub_url "${CFG[SUB_MITMWEB]}")"
        [[ -z "${CFG[TLS_CERT_FILE]}" ]] && log_info "            (Caddy internal CA: browsers warn until you use your wildcard cert, TLS_CERT_FILE/TLS_KEY_FILE)"
    fi
    [[ "${CFG[ADB_EXPOSE]}" == yes ]] && log_info "ADB       : adb connect ${ip}:${CFG[ADB_PORT]}   (accept the 'Allow USB debugging' prompt in the screen view)"
    [[ "${CFG[PROXY_EXPOSE]}" == yes ]] && log_info "Proxy     : ${ip}:${CFG[PROXY_PORT]} for other LAN devices"
    return 0
}

show_status() {
    log_step "Status"
    ensure_config
    local cfg_state="not installed"
    [[ -f "$(compose_file)" ]] && cfg_state="installed"
    printf '    %-16s %s\n' "Installer" "v$SCRIPT_VERSION ($SCRIPT_PATH)"
    printf '    %-16s %s\n' "State" "$cfg_state  (last apply: $(state_get last_apply || true))"
    printf '    %-16s %s\n' "Image" "$(image_ref)  API ${CFG[ANDROID_API]}  base ${CFG[BASE_IMAGE]}"
    printf '    %-16s %s\n' "AVD" "${CFG[AVD_DEVICE]}, ${CFG[AVD_RAM_MB]} MB, ${CFG[AVD_CORES]} cores, gpu ${CFG[GPU_MODE]}"
    printf '    %-16s %s\n' "Login" "$([[ -n "${CFG[AUTH_USER]}" ]] && echo "${CFG[AUTH_USER]} (basic auth on dashboard + screen)" || echo "OFF")"
    printf '    %-16s %s\n' "KVM" "$([[ -e /dev/kvm ]] && stat -c '%A %U:%G' /dev/kvm || echo missing)"
    printf '    %-16s %s\n' "Vault" "$( [[ -f "$SECRETS_FILE" ]] && echo "$SECRETS_FILE ($(secrets_file_backend))" || echo "not created")"
    if docker_up; then
        local c
        for c in "$(c_android)" "$(c_mitm)" "$(c_caddy)"; do
            printf '    %-16s %s / health %s\n' "${c#"${CFG[CONTAINER_PREFIX]}"-}" "$(container_state "$c")" "$(container_health "$c")"
        done
        if is_running; then
            local s; s=$(docker exec "$(c_android)" python3 /app/app.py --status 2>/dev/null || true)
            if [[ -n "$s" ]]; then
                printf '    %-16s %s\n' "Emulator" "$(sed -n 's/.*"emulator": "\([a-z]*\)".*/\1/p' <<<"$s" | head -n1)"
                printf '    %-16s %s\n' "Android" "$(sed -n 's/.*"android": "\([^"]*\)".*/\1/p' <<<"$s" | head -n1)"
                printf '    %-16s %s\n' "Magisk" "$(grep -q '"magisk": "/' <<<"$s" && echo rooted || echo 'not rooted / not booted')"
                printf '    %-16s %s\n' "CA (system)" "$(grep -q '"ca_system": true' <<<"$s" && echo yes || echo no)"
                printf '    %-16s %s\n' "Proxy" "$(sed -n 's/.*"http_proxy": "\([^"]*\)".*/\1/p' <<<"$s" | head -n1)"
            fi
            show_urls
        fi
    else
        printf '    %-16s %s\n' "Containers" "docker not running"
    fi
    return 0
}

show_logs() {   # show_logs [N] [follow] [service]
    ensure_config
    local n=${1:-100} svc=${3:-}
    local -a args=(logs --tail "$n"); [[ "${2:-}" == follow ]] && args+=(-f)
    [[ -n "$svc" ]] && args+=("$svc")
    compose_run "${args[@]}" 2>&1
}

state_get() { cat "$AM_STATE_DIR/$1" 2>/dev/null || true; }
state_set() { (( DRY_RUN )) && return 0; mkdir -p "$AM_STATE_DIR"; printf '%s\n' "$2" >"$AM_STATE_DIR/$1"; }

# -----------------------------------------------------------------------------
# EMULATOR ACTIONS (run inside the android container; same actions as the dashboard)
# -----------------------------------------------------------------------------
readonly EMU_ACTIONS=(start stop restart reboot wipe snapshot_save snapshot_load proxy_on proxy_off ca_user ca_system root wg_push wg_store flows_rotate)

emu_action() {   # emu_action NAME
    local act=$1
    ensure_config
    in_list "$act" "${EMU_ACTIONS[@]}" || die "Unknown emulator action '$act'. Valid: ${EMU_ACTIONS[*]}"
    if [[ "$act" == wipe ]]; then
        log_warn "Factory reset wipes all apps, accounts and data on the emulator."
        confirm_typed WIPE || { log_info "Cancelled."; return 0; }
    fi
    (( DRY_RUN )) && { run docker exec "$(c_android)" python3 /app/app.py --action "$act"; return 0; }
    is_running || die "The android container is not running (menu 5 / --start)."
    log_step "Emulator: $act"
    docker exec "$(c_android)" python3 /app/app.py --action "$act" 2>&1 | sed 's/^/    /'
    return "${PIPESTATUS[0]}"
}

# export_ca OUT  -- copy mitmproxy's CA certificate (public part only) out of the data dir
export_ca() {
    ensure_config
    local out=${1:-./mitmproxy-ca-cert.pem} src="${CFG[DATA_DIR]}/mitm/mitmproxy-ca-cert.pem"
    [[ -f "$src" ]] || die "No CA yet ($src): start the stack once so mitmproxy generates it."
    run cp -f "$src" "$out"
    [[ -n "${SUDO_UID:-}" ]] && run chown "${SUDO_UID}:${SUDO_GID:-$SUDO_UID}" "$out" 2>/dev/null || true
    log_ok "Wrote $out ($(openssl x509 -in "$src" -noout -subject 2>/dev/null | sed 's/^subject=//'))"
}

# -----------------------------------------------------------------------------
# BACKUP / RESTORE (host-bound tar.gz: settings + vault + mitmproxy CA/WireGuard keys;
# --with-avd adds the emulator (AVD, rooted system image) -- several GB)
# -----------------------------------------------------------------------------
list_backups() {
    [[ -d "${CFG[BACKUP_DIR]}" ]] || return 0
    find "${CFG[BACKUP_DIR]}" -maxdepth 1 -type f -name 'android-mitm-*.tar.gz' -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2-
}

prune_backups() {
    local old
    while IFS= read -r old; do rm -f -- "$old"; log_info "Pruned $old"; done \
        < <(list_backups | tail -n +$(( CFG[BACKUP_KEEP] + 1 )))
}

do_backup() {
    ensure_config
    log_step "Backup ($( ((WITH_AVD)) && echo 'settings + CA + emulator' || echo 'settings + CA'))"
    [[ -d "${CFG[DATA_DIR]}" ]] || die "Nothing to back up (${CFG[DATA_DIR]} missing)."
    local out; out="${CFG[BACKUP_DIR]}/android-mitm-$(date +%Y%m%d-%H%M%S)$( ((WITH_AVD)) && echo -full).tar.gz"
    run install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    local -a items=("${CONF_FILE#/}" "${CFG[DATA_DIR]#/}/mitm")
    [[ -f "$SECRETS_FILE" ]] && items+=("${SECRETS_FILE#/}")
    [[ -f "$KEY_FILE" ]] && items+=("${KEY_FILE#/}")
    if (( WITH_AVD )); then
        items=("${CONF_FILE#/}" "${CFG[DATA_DIR]#/}")
        [[ -f "$SECRETS_FILE" ]] && items+=("${SECRETS_FILE#/}")
        [[ -f "$KEY_FILE" ]] && items+=("${KEY_FILE#/}")
        if is_running; then
            log_warn "The emulator is running: its disk images change while being copied. Stop first for a consistent copy."
            confirm "Stop the containers for the backup and start them again afterwards?" y && { stack_stop; RESTART_AFTER=1; }
        fi
    fi
    if (( DRY_RUN )); then run tar -czf "$out" -C / "${items[@]}"; return 0; fi
    ( umask 077; tar -czf "$out" -C / --exclude="${CFG[DATA_DIR]#/}/tmp" --exclude="${CFG[DATA_DIR]#/}/uploads" "${items[@]}" )
    chmod 600 "$out"
    log_ok "Backup written: $out ($(du -h "$out" | cut -f1))"
    log_warn "The archive holds the mitmproxy CA private key and the vault with its key: keep it private."
    [[ "$(secrets_file_backend)" == systemd-creds ]] && \
        log_warn "Vault backend is systemd-creds (host/TPM-bound): the vault in this backup restores on THIS host only."
    prune_backups
    if (( ${RESTART_AFTER:-0} )); then stack_up; fi
}
RESTART_AFTER=0

do_restore() {
    local file=$1
    [[ -f "$file" ]] || die "No such file: $file"
    log_step "Restore from $file"
    ensure_config
    local list; list=$(tar -tzf "$file") || die "Not a readable tar.gz: $file"
    grep -qE "^${CFG[DATA_DIR]#/}/" <<<"$list" || die "Archive has nothing under ${CFG[DATA_DIR]} (different DATA_DIR?)."
    if grep -vqE "^(${CFG[DATA_DIR]#/}(/.*)?|${AM_CONF_DIR#/}(/.*)?)$" <<<"$list"; then
        die "Archive contains paths outside ${CFG[DATA_DIR]} and $AM_CONF_DIR; refusing."
    fi
    local full=0; grep -qE "^${CFG[DATA_DIR]#/}/home/" <<<"$list" && full=1
    log_warn "This replaces the settings, vault and mitmproxy CA$( ((full)) && echo ', and the whole emulator (AVD, system image)')."
    log_warn "Devices that trusted the current CA will need the restored one installed instead."
    confirm_typed RESTORE || { log_info "Cancelled."; return 0; }
    (( DRY_RUN )) && { log_info "[dry-run] would stop, extract, restart"; return 0; }
    stack_stop || true
    local keep; keep="${CFG[DATA_DIR]}.pre-restore-$(date +%Y%m%d-%H%M%S)"
    if (( full )); then
        [[ -d "${CFG[DATA_DIR]}" ]] && mv "${CFG[DATA_DIR]}" "$keep" && log_info "Previous data moved to $keep"
    else
        mkdir -p "$keep"; [[ -d "${CFG[DATA_DIR]}/mitm" ]] && mv "${CFG[DATA_DIR]}/mitm" "$keep/mitm" && log_info "Previous CA moved to $keep/mitm"
    fi
    tar -xzf "$file" -C / --no-same-owner --no-overwrite-dir
    CONFIG_LOADED=0; SECRETS_LOADED=0
    load_config
    load_secrets
    ensure_service_account
    ensure_dirs
    write_caddyfile
    write_compose
    stack_up
}

# -----------------------------------------------------------------------------
# UNINSTALL
# -----------------------------------------------------------------------------
uninstall_stack() {
    log_step "Uninstall"
    ensure_config
    log_warn "Removes the containers, the android-mitm image, compose/Caddy files and build context (${CFG[INSTALL_DIR]}/src)."
    log_info "Data (${CFG[DATA_DIR]}: AVD, CA), flows, settings and the vault are kept unless you also purge them."
    confirm_typed UNINSTALL || { log_info "Cancelled."; return 0; }
    if docker_up && [[ -f "$(compose_file)" ]]; then
        run_compose_logged down --remove-orphans || true
    fi
    docker_up && run docker image rm "$(image_ref)" >/dev/null 2>&1 || true
    safe_path "${CFG[INSTALL_DIR]}/src" && run rm -rf -- "${CFG[INSTALL_DIR]}/src"
    safe_path "${CFG[INSTALL_DIR]}/caddy" && run rm -rf -- "${CFG[INSTALL_DIR]}/caddy"
    run rm -f -- "$(compose_file)"
    run rm -f -- "$AM_INSTALL_BIN"
    log_ok "android-mitm removed."
    if confirm "Also purge the emulator data, CA, flows, settings and the vault?" n; then
        log_warn "Purging is permanent (rooted AVD, Google sign-in, CA key, captured flows). Make a backup first if unsure."
        if confirm_typed PURGE-DATA; then
            safe_path "${CFG[DATA_DIR]}" && run rm -rf -- "${CFG[DATA_DIR]}"
            safe_path "${CFG[FLOWS_DIR]}" && run rm -rf -- "${CFG[FLOWS_DIR]}"
            run rm -f -- "$CONF_FILE" "$SECRETS_FILE" "$KEY_FILE" "$AM_CONF_DIR/initial-passwords"
            run rmdir --ignore-fail-on-non-empty "${CFG[INSTALL_DIR]}" "$AM_CONF_DIR" 2>/dev/null || true
            run rm -rf -- "$AM_STATE_DIR"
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
    log_step "Install / reconfigure android-mitm"
    ensure_config
    [[ -f "$CONF_FILE" ]] && log_info "Existing settings found; press Enter to keep each value."
    wizard_network
    wizard_https
    wizard_avd
    wizard_login
    wizard_paths
    check_config_consistency || die "Settings are inconsistent; run the install again."
    save_config
    stack_apply build
    log_step "Done"
    show_urls
    log_info "Next (see QUICKSTART.md): open the Screen, sign in to Google Play, then in the Dashboard:"
    log_info "  Root with Magisk -> Magisk 'Additional setup' -> Install CA (system) -> Explicit proxy ON (or WireGuard)"
    log_info "  -> Save clean baseline."
    log_info "Manage it later with: sudo $(basename "$AM_INSTALL_BIN")"
}

ask_valid() {   # ask_valid KEY "Prompt"
    local k=$1 p=$2 v
    while :; do
        ask v "$p" "${CFG[$k]}"
        [[ "$k" == DOMAIN || "$k" == TLS_CERT_FILE || "$k" == TLS_KEY_FILE || "$k" == MEM_LIMIT ]] && [[ "$v" == "-" ]] && v=""
        validate_key "$k" "$v" && { CFG[$k]=$v; return 0; }
        log_warn "Invalid value for $k (${CONF_HELP[$k]})"
        if (( ASSUME_YES )) || ! is_tty; then die "Invalid value '$v' for $k"; fi
    done
}

wizard_network() {
    printf '\n  %sLAN access%s (plain HTTP ports, fronted by Caddy)\n' "$B" "$NC"
    ask_valid BIND_ADDRESS   "Bind address (0.0.0.0 = all interfaces)"
    ask_valid PORT_DASHBOARD "Dashboard port"
    ask_valid PORT_SCREEN    "Screen (ws-scrcpy) port"
    ask_valid PORT_MITMWEB   "mitmweb port"
    ask_valid ADB_EXPOSE     "Publish ADB on the LAN (yes|no)"
    [[ "${CFG[ADB_EXPOSE]}" == yes ]] && ask_valid ADB_PORT "ADB port"
    ask_valid PROXY_EXPOSE   "Also publish the explicit proxy for other LAN devices (yes|no)"
    [[ "${CFG[PROXY_EXPOSE]}" == yes ]] && ask_valid PROXY_PORT "Proxy port"
    ask_valid TIMEZONE       "Timezone"
}

wizard_https() {
    printf '\n  %sHTTPS subdomains%s (wildcard cert; '-' = none, LAN ports only)\n' "$B" "$NC"
    ask_valid DOMAIN "Domain (e.g. domain.com)"
    [[ -n "${CFG[DOMAIN]}" ]] || return 0
    ask_valid SUB_DASHBOARD "Dashboard subdomain"
    ask_valid SUB_SCREEN    "Screen subdomain"
    ask_valid SUB_MITMWEB   "mitmweb subdomain"
    ask_valid HTTPS_PORT    "HTTPS port"
    ask_valid HTTP_PORT     "HTTP port (redirects to HTTPS)"
    printf '  Wildcard certificate files on this host (e.g. pushed by your acme.sh / docker-dashboard cert push).\n'
    ask_valid TLS_CERT_FILE "Certificate / full chain PEM ('-' = Caddy internal CA)"
    if [[ -n "${CFG[TLS_CERT_FILE]}" ]]; then
        ask_valid TLS_KEY_FILE "Private key PEM"
        [[ -f "${CFG[TLS_CERT_FILE]}" && -f "${CFG[TLS_KEY_FILE]}" ]] || log_warn "Certificate or key file not found yet; Caddy will fail to start until they exist."
    else
        CFG[TLS_KEY_FILE]=""
    fi
}

wizard_avd() {
    printf '\n  %sEmulator%s (devices: %s; GPU: %s)\n' "$B" "$NC" "${AVD_DEVICES[*]}" "${GPU_MODES[*]}"
    ask_valid AVD_DEVICE  "Device profile"
    ask_valid AVD_RAM_MB  "RAM (MB)"
    ask_valid AVD_CORES   "vCPUs"
    ask_valid AVD_DISK_MB "Data partition (MB)"
    ask_valid GPU_MODE    "GPU mode"
    if [[ "${CFG[GPU_MODE]}" == host && ! -d /dev/dri ]]; then
        log_warn "GPU_MODE=host but /dev/dri is missing on this host; using swiftshader_indirect."
        CFG[GPU_MODE]=swiftshader_indirect
    fi
}

wizard_login() {
    printf '\n  %sLogin%s (HTTP basic auth on dashboard + screen; mitmweb has its own password)\n' "$B" "$NC"
    local def=${CFG[AUTH_USER]} v
    while :; do
        ask v "Login username ('-' = no login)" "${def:--}"
        [[ "$v" == "-" ]] && v=""
        valid_webuser "$v" && break
        log_warn "Letters, digits and _ . @ - only (max 64)."
        (( ASSUME_YES )) || ! is_tty && die "Invalid AUTH_USER '$v'"
    done
    CFG[AUTH_USER]=$v
    [[ -z "$v" ]] && { log_warn "No login: anyone who can reach the ports controls the emulator."; return 0; }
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
            (( DRY_RUN )) || { install -d -m 0700 "$AM_CONF_DIR"; save_secrets; }
        else
            unset 'SECRETS[AUTH_PASS]'   # secrets_init generates and shows one
        fi
    fi
}

wizard_paths() {
    printf '\n  %sPaths%s\n' "$B" "$NC"
    ask_valid INSTALL_DIR "Install directory"
    ask_valid DATA_DIR    "Data directory (AVD + CA)"
    ask_valid FLOWS_DIR   "Flow files directory"
    ask_valid BACKUP_DIR  "Backup directory"
}

wizard_capture() {
    printf '\n  %sCapture%s\n' "$B" "$NC"
    ask_valid FLOW_KEEP      "Flow files to keep"
    ask_valid FLOW_ROTATE_MB "Rotate flow file at (MB)"
}

wizard_container() {
    printf '\n  %sContainers%s\n' "$B" "$NC"
    ask_valid CONTAINER_PREFIX "Container name prefix"
    ask_valid IMAGE_NAME       "Image name"
    ask_valid ANDROID_API      "Android API level (30 recommended)"
    ask_valid BASE_IMAGE       "Ubuntu base image (pin)"
    ask_valid NODE_IMAGE       "Node build image (pin)"
    ask_valid MITM_IMAGE       "mitmproxy image (pin)"
    ask_valid CADDY_IMAGE      "Caddy image (pin)"
    ask_valid WS_SCRCPY_REF    "ws-scrcpy git tag"
    ask_valid BUILD_NETWORK    "Build network (default|host)"
    ask_valid RESTART_POLICY   "Restart policy"
    ask_valid MEM_LIMIT        "Memory limit for the android container (e.g. 8g, '-' = none)"
    ask_valid LOG_MAX_SIZE     "Docker log max size"
    ask_valid LOG_MAX_FILE     "Docker log files kept"
    ask_valid BACKUP_KEEP      "Backup archives to keep"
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
        printf '\n   1) LAN ports / ADB / proxy   2) HTTPS subdomains   3) Emulator (device, RAM, CPU, GPU)\n'
        printf '   4) Capture (flow files)      5) Paths              6) Containers (images, API, limits)\n'
        printf '   7) Service account / vault   8) Edit one key\n'
        printf '   A) Save + apply   W) Save only   R) Re-encrypt vault   0) Back (discard unsaved)\n'
        local ch k v; read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) wizard_network ;;
            2) wizard_https ;;
            3) wizard_avd ;;
            4) wizard_capture ;;
            5) wizard_paths ;;
            6) wizard_container ;;
            7) wizard_account ;;
            8) read -rp "  Key: " k || true; [[ -n "$k" ]] && { ask v "$k" "${CFG[$k]:-}"; ( set_conf_value "$k" "$v" ) && CFG[$k]=$v; } ;;
            w) check_config_consistency && save_config ;;
            a) check_config_consistency && { save_config; menu_action stack_apply build; return 0; } ;;
            r) save_config; menu_action secrets_rekey ;;
            0|"") CONFIG_LOADED=0; load_config; return 0 ;;
        esac
    done
}

menu_settings() {
    while :; do
        printf '\n  %sSettings%s\n' "$B" "$NC"
        printf '   1) Host / containers / emulator  (ports, HTTPS, device, paths, images, account, vault)\n'
        printf '   2) Login user                    (on/off, then apply)\n'
        printf '   3) Dashboard + screen password   (change or generate, then restart)\n'
        printf '   4) mitmweb password              (change or generate, then restart)\n'
        printf '   V) View settings       0) Back\n'
        local ch; read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) menu_host_settings ;;
            2) wizard_login; save_config; [[ -f "$(compose_file)" ]] && menu_action stack_apply nobuild ;;
            3) [[ -n "${CFG[AUTH_USER]}" ]] || { log_warn "Login is off; set a user first (2)."; continue; }
               menu_action set_password AUTH_PASS "dashboard/screen"; [[ -f "$(compose_file)" ]] && menu_action stack_restart ;;
            4) menu_action set_password MITM_WEB_PASS mitmweb; [[ -f "$(compose_file)" ]] && menu_action stack_restart ;;
            v) show_config ;;
            0|"") return 0 ;;
        esac
    done
}

menu_emulator() {
    ensure_config
    while :; do
        printf '\n  %sEmulator%s (same actions as the dashboard)\n' "$B" "$NC"
        printf '   1) Start            2) Stop             3) Restart (cold boot)   4) Reboot Android\n'
        printf '   5) Root with Magisk (rootAVD)           6) Install CA (system)   7) Install CA (user)\n'
        printf '   8) Explicit proxy ON                    9) Explicit proxy OFF\n'
        printf '   W) Push WireGuard config                P) WireGuard app in Play Store\n'
        printf '   S) Save clean baseline                  L) Reset to baseline\n'
        printf '   F) New flow file    X) Factory reset... C) Export CA cert to this host   0) Back\n'
        local ch f; read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) menu_action emu_action start ;;
            2) menu_action emu_action stop ;;
            3) menu_action emu_action restart ;;
            4) menu_action emu_action reboot ;;
            5) menu_action emu_action root ;;
            6) menu_action emu_action ca_system ;;
            7) menu_action emu_action ca_user ;;
            8) menu_action emu_action proxy_on ;;
            9) menu_action emu_action proxy_off ;;
            w) menu_action emu_action wg_push ;;
            p) menu_action emu_action wg_store ;;
            s) menu_action emu_action snapshot_save ;;
            l) menu_action emu_action snapshot_load ;;
            f) menu_action emu_action flows_rotate ;;
            x) menu_action emu_action wipe ;;
            c) ask f "Output file" "./mitmproxy-ca-cert.pem"; menu_action export_ca "$f" ;;
            0|"") return 0 ;;
            *) continue ;;
        esac
    done
}

menu_logs() {
    ensure_config
    printf '\n   1) All containers (last 100)   2) Follow all (Ctrl-C to stop)\n'
    printf '   3) android   4) mitmproxy   5) caddy   6) Emulator log (inside the container)\n'
    printf '   7) Installer run logs   0) Back\n'
    local ch; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) show_logs 100 | sed 's/^/  /' ;;
        2) show_logs 50 follow || true ;;
        3) show_logs 200 "" android | sed 's/^/  /' ;;
        4) show_logs 200 "" mitmproxy | sed 's/^/  /' ;;
        5) show_logs 200 "" caddy | sed 's/^/  /' ;;
        6) docker exec "$(c_android)" tail -n 80 /data/logs/emulator.log 2>&1 | sed 's/^/  /' || true ;;
        7) ls -1t "$AM_LOG_DIR"/installer-*.log 2>/dev/null | head -n 10 | sed 's/^/  /'
           local f; f=$(ls -1t "$AM_LOG_DIR"/installer-*.log 2>/dev/null | sed -n 2p)
           [[ -n "$f" ]] && { printf '\n  %sPrevious run: %s%s\n' "$B" "$f" "$NC"; tail -n 40 "$f" | sed 's/^/  /'; } ;;
    esac
    return 0
}

menu_backup() {
    printf '\n   1) Settings + vault + mitmproxy CA (small)\n   2) Full: also the emulator (AVD, rooted system image; several GB)\n   0) Back\n'
    local ch; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) WITH_AVD=0; menu_action do_backup ;;
        2) WITH_AVD=1; menu_action do_backup; WITH_AVD=0 ;;
    esac
    return 0
}

menu_uninstall() {
    printf '\n   1) Uninstall android-mitm (keyword UNINSTALL; data kept unless purged)\n   0) Back\n'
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

    st "bash syntax"                        'bash -n "$SCRIPT_PATH"'
    st "version is semver"                  '[[ "$SCRIPT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]'
    st "conf quote round-trip"              "[[ \"\$(conf_unquote \"\$(conf_quote \"it's \\\$x\")\")\" == \"it's \\\$x\" ]]"
    st "every CONF_KEY has a default"       'for k in "${CONF_KEYS[@]}"; do [[ -v "CFG[$k]" ]] || exit 1; done'
    st "every CONF_KEY has help text"       'for k in "${CONF_KEYS[@]}"; do [[ -n "${CONF_HELP[$k]:-}" ]] || exit 1; done'
    st "defaults all validate"              'for k in "${CONF_KEYS[@]}"; do validate_key "$k" "${CFG[$k]}" || { echo "$k"; exit 1; }; done'
    st "defaults are consistent"            'check_config_consistency'
    st "duplicate port rejected"            'CFG[PORT_SCREEN]=${CFG[PORT_DASHBOARD]}; ! check_config_consistency'
    st "LAN port 443 rejected with domain"  'CFG[DOMAIN]=example.com; CFG[PORT_SCREEN]=443; ! check_config_consistency'
    st "half TLS pair rejected"             'CFG[TLS_CERT_FILE]=/etc/ssl/a.pem; ! check_config_consistency'
    st "RAM range"                          'validate_key AVD_RAM_MB 4096 && ! validate_key AVD_RAM_MB 512 && ! validate_key AVD_RAM_MB 99999'
    st "device list"                        'validate_key AVD_DEVICE pixel_6 && ! validate_key AVD_DEVICE nexus_5'
    st "gpu modes"                          'validate_key GPU_MODE host && ! validate_key GPU_MODE angle'
    st "API range 30-35"                    'validate_key ANDROID_API 30 && ! validate_key ANDROID_API 29 && ! validate_key ANDROID_API 36'
    st "domain / label rules"               'valid_domain "" && valid_domain domain.com && ! valid_domain "bad_domain" && valid_label android-screen && ! valid_label -x'
    st "port 8090 valid / 70000 invalid"    'valid_port 8090 && ! valid_port 70000 && ! valid_port 0'
    st "bind 0.0.0.0 / ::1 valid"           'valid_bind 0.0.0.0 && valid_bind ::1 && ! valid_bind 999.1.1.1'
    st "web user rules"                     'valid_webuser "" && valid_webuser user@x.net && ! valid_webuser "a b" && ! valid_webuser "a:b"'
    st "safe_path refuses /, /opt, /home/x" '! safe_path / && ! safe_path /opt && ! safe_path /home/username && safe_path /opt/android-mitm'
    st "abs path rejects spaces / \$"       '! valid_abs_path "/opt/a b" && ! valid_abs_path "/opt/\$x" && valid_abs_path /opt/x'
    st "image pin accepts digest"           "valid_image mitmproxy/mitmproxy:12.2.3 && valid_image \"ubuntu:24.04@sha256:$(printf 'a%.0s' {1..64})\""
    # (render once into a variable: 'render | grep -q' trips pipefail when grep closes the pipe early)
    st "compose: kvm device + 3 services"   'c=$(render_compose); grep -q "/dev/kvm:/dev/kvm" <<<"$c" && grep -q "^  mitmproxy:" <<<"$c" && grep -q "^  caddy:" <<<"$c"'
    st "compose: mitmproxy shares netns"    'c=$(render_compose); grep -q "network_mode: \"service:android\"" <<<"$c"'
    st "compose: password injected only"    'SECRETS[MITM_WEB_PASS]=topsecret123; c=$(render_compose); ! grep -q topsecret123 <<<"$c" && grep -qF "\${AMI_MITM_PASS:?" <<<"$c"'
    st "compose: hardened"                  'c=$(render_compose); [[ $(grep -c "no-new-privileges" <<<"$c") -eq 3 ]] && [[ $(grep -c "cap_drop" <<<"$c") -eq 3 ]]'
    st "compose: ADB published when yes"    'CFG[ADB_EXPOSE]=yes; c=$(render_compose); grep -q ":5555:5556\"" <<<"$c"'
    st "compose: no ADB when no"            'CFG[ADB_EXPOSE]=no; CFG[PROXY_EXPOSE]=no; c=$(render_compose); ! grep -q ":5556\"" <<<"$c"'
    st "compose: https ports with domain"   'CFG[DOMAIN]=example.com; c=$(render_compose); grep -q ":443:443\"" <<<"$c" && grep -q "SCREEN_URL: \"https://android-screen.example.com/\"" <<<"$c"'
    st "compose: /dev/dri for GPU host"     'CFG[GPU_MODE]=host; c=$(render_compose); grep -q "/dev/dri:/dev/dri" <<<"$c"'
    st "compose: cert mounts"               'CFG[DOMAIN]=example.com; CFG[TLS_CERT_FILE]=/etc/ssl/c.pem; CFG[TLS_KEY_FILE]=/etc/ssl/k.pem; c=$(render_compose); grep -q "/etc/ssl/k.pem:/certs/key.pem:ro" <<<"$c"'
    st "port spec brackets IPv6"            'CFG[BIND_ADDRESS]=::1; [[ "$(bind_spec 8090 8090)" == "[::1]:8090:8090" ]]'
    st "caddy: login on dash + screen only" 'c=$(render_caddyfile "\$2a\$14\$abc"); [[ $(grep -c "import login" <<<"$c") -eq 2 ]] && grep -q "admin \$2a\$14\$abc" <<<"$c"'
    st "caddy: no login when user empty"    'CFG[AUTH_USER]=""; c=$(render_caddyfile ""); ! grep -q "basic_auth" <<<"$c" && ! grep -q "import login" <<<"$c"'
    st "caddy: subdomains + internal tls"   'CFG[DOMAIN]=example.com; c=$(render_caddyfile x); grep -q "https://mitm.example.com" <<<"$c" && grep -q "tls internal" <<<"$c"'
    st "caddy: wildcard cert files"         'CFG[DOMAIN]=example.com; CFG[TLS_CERT_FILE]=/a; CFG[TLS_KEY_FILE]=/b; c=$(render_caddyfile x); grep -q "tls /certs/cert.pem /certs/key.pem" <<<"$c"'
    st "caddy: mitmweb never behind basic auth" 'CFG[DOMAIN]=example.com; c=$(render_caddyfile x); ! awk "/https:\\/\\/mitm\\./,/^}/" <<<"$c" | grep -q "import login"'
    st "openssl present"                    'command -v openssl'
    st "openssl vault round-trip"           "KEY_FILE=$t/k SECRETS_FILE=$t/s; printf 'AUTH_PASS=eA==\n' | secrets_encrypt_to openssl $t/s && [[ \"\$(secrets_decrypt)\" == 'AUTH_PASS=eA==' ]]"
    st "build cmd pins base + api label"    'c=$(build_cmd); grep -qx -- "BASE_IMAGE=${CFG[BASE_IMAGE]}" <<<"$c" && grep -qx -- "ANDROID_API=30" <<<"$c" && grep -q "android-mitm.api=30" <<<"$c"'
    st "build cmd nocache pulls"            'c=$(build_cmd nocache); grep -qx -- --no-cache <<<"$c" && grep -qx -- --pull <<<"$c"'
    st "emulator actions known"             'in_list ca_system "${EMU_ACTIONS[@]}" && ! in_list rm "${EMU_ACTIONS[@]}"'
    if has_payload; then
        st "embedded payload checksum"      "extract_payload $t/src"
        st "embedded app version = header"  "[[ \"\$(app_version_of $t/src)\" == \"\$(payload_field app)\" ]]"
        st "embedded SDK fetcher present"   "[[ -f $t/src/app/tools/sdk-fetch.py ]]"
        st "embedded app unit tests"        "command -v python3 && cd $t/src && python3 -m unittest discover -s app/tests"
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
    docker run --rm --entrypoint python3 -e AMI_DATA=/tmp/t -e HOME=/tmp/t/home -w /app \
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
    elif docker_up; then ctr="$(container_state "$(c_android)") / $(container_health "$(c_android)")"; fi
    (( DRY_RUN )) && mode="${Y}DRY-RUN${NC}" || mode="${G}LIVE${NC}"
    printf '\n  %s+------------------------------------------------------------+%s\n' "$C" "$NC"
    printf '  %s|%s  %sAndroid MITM Lab%s  v%-8s host: %-24s%s|%s\n' "$C" "$NC" "$B" "$NC" "$SCRIPT_VERSION" "$(hostname -s | cut -c1-24)" "$C" "$NC"
    printf '  %s+------------------------------------------------------------+%s\n' "$C" "$NC"
    printf '  State: %b   Android container: %s   Mode: %b\n' "$inst" "$ctr" "$mode"
}

main_menu() {
    while :; do
        show_banner
        printf '\n  %sSetup%s\n' "$B" "$NC"
        printf '   1) Full install / reconfigure\n   2) Settings (ports, HTTPS, emulator, passwords)\n'
        printf '  %sOperate%s\n' "$B" "$NC"
        printf '   3) Apply             (re-render, build if needed, start)\n'
        printf '   4) Rebuild image     (no cache, re-pull bases, start)\n'
        printf '   5) Start   6) Stop   7) Restart\n'
        printf '   8) Status            9) Logs\n'
        printf '   E) Emulator actions  (root, CA, proxy, WireGuard, baseline, reset)\n'
        printf '  %sMaintenance%s\n' "$B" "$NC"
        printf '   B) Backup...   R) Restore...   U) Uninstall...\n'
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
            e) menu_emulator; continue ;;
            b) menu_backup ;;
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
$SCRIPT_NAME v$SCRIPT_VERSION -- Android emulator (Google Play) + ws-scrcpy + dashboard + mitmproxy in Docker

Usage: sudo $(basename "$SCRIPT_PATH") [options] [action]

Actions (default: interactive menu)
  --install              Full install / reconfigure (wizard, vault, Docker, account, build, start)
  --apply                Re-render compose/Caddy, build the image if missing/changed, start
  --rebuild              Rebuild the image without cache (re-pulls the base images), start
  --start | --stop | --restart
  --status               Settings, container health, emulator state, URLs
  --logs [N] [SERVICE]   Last N log lines (default 100) of all containers or one (android|mitmproxy|caddy)
  --settings             Settings menu
  --show-config          Print container/host settings
  --set KEY VALUE        Change one setting (see --show-config), then --apply
  --password login|mitmweb  Set a password (prompt; reads one line from stdin when piped), then --restart
  --emu ACTION           Emulator action: ${EMU_ACTIONS[*]}
                         (wipe needs --confirm WIPE when non-interactive)
  --export-ca [OUT]      Copy mitmproxy's CA certificate to OUT (default ./mitmproxy-ca-cert.pem)
  --backup [--with-avd]  Archive settings + vault + mitmproxy CA to BACKUP_DIR; --with-avd adds the emulator
  --restore FILE         Restore an archive (keyword RESTORE)
  --rekey                Re-encrypt the vault with the configured SECRETS_BACKEND
  --uninstall            Remove containers/image/build files (keyword UNINSTALL; data kept unless purged)
  --self-test            Run installer tests (no root needed)
  --build-standalone OUT Write a self-contained installer (this script + app source) to OUT
  --app-self-test        Run the dashboard's unit tests inside the built image
  --version | -h, --help

Options
  --dry-run              Show what would change; change nothing
  --yes                  Accept defaults for all prompts (non-interactive)
  --source DIR           Source checkout to build from (default: next to this script)
  --confirm KEYWORD      Pre-answer a typed confirmation (UNINSTALL, PURGE-DATA, RESTORE, WIPE)

Examples
  sudo $(basename "$AM_INSTALL_BIN") --set DOMAIN domain.com && sudo $(basename "$AM_INSTALL_BIN") --apply
  sudo $(basename "$AM_INSTALL_BIN") --emu root          # then Magisk 'Additional setup' on the screen
  sudo $(basename "$AM_INSTALL_BIN") --emu ca_system && sudo $(basename "$AM_INSTALL_BIN") --emu proxy_on
  echo 'N3w-Passw0rd' | sudo $(basename "$AM_INSTALL_BIN") --password mitmweb && sudo $(basename "$AM_INSTALL_BIN") --restart

Files
  $CONF_FILE      settings (0600)
  $SECRETS_FILE           encrypted vault (login + mitmweb passwords)
  <INSTALL_DIR>/docker-compose.yml, caddy/Caddyfile  generated
  <DATA_DIR>/home/.android/avd/  AVD   <DATA_DIR>/system-images/  (rooted) system image copy
  <DATA_DIR>/mitm/               mitmproxy CA + WireGuard keys     <FLOWS_DIR>/  captured flows
  $AM_LOG_DIR/installer-*.log    run logs (newest $LOG_KEEP kept)
EOF
}

check_root() {
    [[ $EUID -eq 0 ]] && return 0
    command -v sudo >/dev/null 2>&1 || die "Run as root (sudo not found)."
    exec sudo -E bash "$SCRIPT_PATH" "$@"
}

acquire_lock() {
    exec 9>"$AM_LOCK_FILE"
    flock -n 9 || die "Another $SCRIPT_NAME run is in progress ($AM_LOCK_FILE)."
}

main() {
    local action="menu" arg1="" arg2=""; local -a set_kv=() orig=("$@")
    while (( $# )); do
        case "$1" in
            --install)       action=install ;;
            --apply)         action=apply ;;
            --rebuild)       action=rebuild ;;
            --start)         action=start ;;
            --stop)          action=stop ;;
            --restart)       action=restart ;;
            --status)        action=status ;;
            --logs)          action=logs
                             [[ "${2:-}" =~ ^[0-9]+$ ]] && { arg1=$2; shift; }
                             [[ "${2:-}" =~ ^(android|mitmproxy|caddy)$ ]] && { arg2=$2; shift; } ;;
            --settings)      action=settings ;;
            --show-config)   action=showconfig ;;
            --set)           action="set"; (( $# >= 3 )) || die "--set needs KEY VALUE"; set_kv=("$2" "$3"); shift 2 ;;
            --password)      action=password; arg1=${2:-}; in_list "$arg1" login mitmweb || die "--password needs login or mitmweb"; shift ;;
            --emu)           action=emu; arg1=${2:-}; [[ -n "$arg1" ]] || die "--emu needs ACTION"; shift ;;
            --export-ca)     action=exportca; [[ -n "${2:-}" && "${2:-}" != --* ]] && { arg1=$2; shift; } ;;
            --backup)        action=backup ;;
            --with-avd)      WITH_AVD=1 ;;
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
        set_default_config; CONFIG_LOADED=1; SECRETS_LOADED=1
        if self_test; then exit 0; else exit 1; fi
    fi
    if [[ "$action" == standalone ]]; then
        set_default_config; CONFIG_LOADED=1
        build_standalone "$arg1"; exit 0
    fi
    # Resolve host file paths before sudo/cd can change what a relative path means
    [[ "$action" == exportca && -n "$arg1" ]] && arg1=$(readlink -m -- "$arg1")
    [[ "$action" == restore && -n "$arg1" ]] && arg1=$(readlink -f -- "$arg1")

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
        logs)        show_logs "${arg1:-100}" "" "$arg2" ;;
        settings)    is_tty || die "Settings menu needs a terminal."; menu_settings ;;
        showconfig)  show_config ;;
        set)         set_conf_value "${set_kv[0]}" "${set_kv[1]}"
                     check_config_consistency || die "Not saved."
                     save_config
                     log_info "Run --apply to put it into effect." ;;
        password)    if [[ "$arg1" == login ]]; then
                         [[ -n "${CFG[AUTH_USER]}" ]] || die "Login is off (AUTH_USER empty); --set AUTH_USER name first."
                         set_password AUTH_PASS "dashboard/screen"
                     else
                         set_password MITM_WEB_PASS mitmweb
                     fi
                     log_info "Run --restart to put it into effect." ;;
        emu)         require_installed; emu_action "$arg1" ;;
        exportca)    export_ca "$arg1" ;;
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
: <<'__AMI_PAYLOAD_END__'
__AMI_PAYLOAD__ app=1.1.0 sha256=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
__AMI_PAYLOAD_END__
