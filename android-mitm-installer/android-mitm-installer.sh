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

readonly SCRIPT_VERSION="1.0.0"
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
__AMI_PAYLOAD__ app=1.0.0 sha256=07fa733c634def88638484c682c3d5d2e6e91a4c9c67b88e602a296f5b05ca85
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
__AMI_PAYLOAD_END__
