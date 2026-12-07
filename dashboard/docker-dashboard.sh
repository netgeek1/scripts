#!/usr/bin/env bash
# =============================================================================
#  docker-dashboard.sh
#  All-in-one installer for a Docker host: apps (Pi-hole, Portainer, Grafana
#  internet monitoring, Guacamole, MeshCentral, optional Greenbone, FileBot,
#  netboot.xyz and Audiobooks), an HTTPS
#  reverse proxy + landing page on 80/443, update-all, and host-to-host migration
#
#  Version   : SCRIPT_VERSION below is the authoritative version string
#  Changelog : CHANGELOG.md (per-version history)
#  Docs      : README.md, QUICKSTART.md
#  Author    : netgeek1 & Claude (Anthropic)
#
#  Usage     : sudo ./docker-dashboard.sh                     interactive menu
#              sudo ./docker-dashboard.sh --install           full install / reconfigure
#              sudo ./docker-dashboard.sh --export            on the OLD host: bundle apps + data
#              sudo ./docker-dashboard.sh --install --import FILE   new host from a bundle
#              sudo ./docker-dashboard.sh --update-all        update every container on the host
#              sudo ./docker-dashboard.sh --help              all CLI flags
#
#  Requires  : bash 4.4+, Ubuntu or Debian (amd64/arm64), systemd, root (re-execs via sudo)
#              --export only needs bash, docker, tar and openssl (works on old Docker 20.10 hosts)
#  License   : see LICENSE in the repository
# =============================================================================
set -Eeuo pipefail
umask 022

readonly SCRIPT_VERSION="3.4.0"
readonly SCRIPT_NAME="docker-dashboard"
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH

# -----------------------------------------------------------------------------
# PATHS (overridable via environment for testing; normal use leaves these alone)
# -----------------------------------------------------------------------------
DD_CONF_DIR="${DD_CONF_DIR:-/etc/docker-dashboard}"
DD_STATE_DIR="${DD_STATE_DIR:-/var/lib/docker-dashboard}"
DD_LOG_DIR="${DD_LOG_DIR:-/var/log/docker-dashboard}"
DD_INSTALL_BIN="${DD_INSTALL_BIN:-/usr/local/sbin/docker-dashboard}"
DD_LOCK_FILE="${DD_LOCK_FILE:-/run/docker-dashboard.lock}"
DD_HEALTH_LOCK="${DD_HEALTH_LOCK:-/run/docker-dashboard-health.lock}"
DD_UNIT_DIR="${DD_UNIT_DIR:-/etc/systemd/system}"
DD_SUDOERS_DIR="${DD_SUDOERS_DIR:-/etc/sudoers.d}"
DD_RESOLV_CONF="${DD_RESOLV_CONF:-/etc/resolv.conf}"
DD_RESOLVED_DIR="${DD_RESOLVED_DIR:-/etc/systemd/resolved.conf.d}"
DD_RESOLVED_UPSTREAM="${DD_RESOLVED_UPSTREAM:-/run/systemd/resolve/resolv.conf}"

CONF_FILE="$DD_CONF_DIR/dashboard.conf"
SERVICES_FILE="$DD_CONF_DIR/services.conf"
SECRETS_FILE="$DD_CONF_DIR/secrets.enc"
KEY_FILE="$DD_CONF_DIR/.secrets.key"
FETCH_KEY="$DD_CONF_DIR/certfetch_ed25519"
FETCH_KNOWN_HOSTS="$DD_CONF_DIR/certfetch_known_hosts"
PUSH_DIR="$DD_CONF_DIR/certs-pushed"
PUSH_MAX_BYTES=65536
LOG_KEEP=30

readonly PROJECT_NAME="docker-dashboard"
readonly CONTAINER_NAME="docker-dashboard"
readonly WATCHTOWER_NAME="docker-dashboard-watchtower"
readonly PROXY_NET="dd-proxy"
readonly APP_PREFIX="dd-"
readonly UNIT_HEALTH="docker-dashboard-health"
readonly UNIT_UPDATE="docker-dashboard-update"
readonly UNIT_CERT="docker-dashboard-cert"
readonly FILES_MOUNT="/srv/files"
readonly EXPORT_FORMAT="docker-dashboard-export v1"

# Fresh (non-imported) monitoring configs come from geerlingguy/internet-pi at this commit.
readonly INTERNET_PI_REF="8bf88e99e6a855ce5a8e3294fc6aeb63cebe1bd6"
# The Audiobooks app builds its image from audiobook-tagger.py in netgeek1/scripts at this commit (AUDIOBOOKS_REF
# overrides it; AUDIOBOOKS_SOURCE builds from a local copy instead). Must be a commit with 2.0.0 or later.
readonly AUDIOBOOKS_REF_DEFAULT="2e3f4a7565512cf724653e127ec1d6a66b34d707"   # audiobook-tagger 2.1.0
readonly AUDIOBOOKS_REPO="netgeek1/scripts"
readonly AUDIOBOOKS_SRC_PATH="audiobook-tagger/audiobook-tagger.py"
readonly GVM_COMPOSE_DEFAULT="https://greenbone.github.io/docs/latest/_static/compose.yaml"

# -----------------------------------------------------------------------------
# APP CATALOG
# -----------------------------------------------------------------------------
APPS=( pihole portainer monitoring guacamole meshcentral gvm filebot netboot audiobooks )
declare -A APP_TITLE=( [pihole]="Pi-hole" [portainer]="Portainer" [monitoring]="Internet monitoring (Grafana + Prometheus)"
                       [guacamole]="Guacamole" [meshcentral]="MeshCentral" [gvm]="Greenbone / OpenVAS (GVM)" [filebot]="FileBot" [netboot]="netboot.xyz (PXE boot)"
                       [audiobooks]="Audiobooks (audiobook-tagger web UI)" )
# Secrets each app needs (generated if not imported or entered)
declare -A APP_SECRETS=( [pihole]="PIHOLE_PASSWORD" [portainer]="" [monitoring]="GRAFANA_ADMIN_PASSWORD"
                         [guacamole]="GUAC_DB_PASSWORD" [meshcentral]="" [gvm]="GVM_ADMIN_PASSWORD" [filebot]="FILEBOT_WEB_PASSWORD" [netboot]="NETBOOT_WEB_PASSWORD"
                         [audiobooks]="AUDIOBOOKS_WEB_PASSWORD" )
SECRET_KEYS=( PIHOLE_PASSWORD GRAFANA_ADMIN_PASSWORD GUAC_DB_PASSWORD GVM_ADMIN_PASSWORD FILEBOT_WEB_PASSWORD FILEBOT_SMB_PASSWORD NETBOOT_WEB_PASSWORD NETBOOT_SMB_PASSWORD
             AUDIOBOOKS_WEB_PASSWORD AUDIOBOOKS_SMB_PASSWORD )

# -----------------------------------------------------------------------------
# CONFIG MODEL (-> $CONF_FILE)
# -----------------------------------------------------------------------------
CONF_KEYS=( DASH_MODE DASH_TITLE DOMAIN DASH_SUBDOMAIN HOST_ADDR EXTRA_NAMES HTTP_PORT HTTPS_PORT TIMEZONE
            DEPLOY_DIR STACKS_DIR NGINX_IMAGE
            CERT_MODE CERT_FILE CERT_KEY_FILE CERT_DAYS CERT_FETCH_SOURCE CERT_FETCH_CERT CERT_FETCH_KEY
            CERT_PUSH_USER CERT_PUSH_FROM
            FILES_DIR FILES_HTTP HEALTH_CHECK HEALTH_INTERVAL HEALTH_DNS
            HOST_PANEL HOST_DISK_WARN HOST_DISK_CRIT HOST_MEM_WARN HOST_MEM_CRIT HOST_LOAD_WARN HOST_LOAD_CRIT
            UPDATE_SCHEDULE UPDATE_DAY UPDATE_TIME UPDATE_PRUNE UPDATE_EXCLUDE UPDATE_DELEGATE WATCHTOWER_IMAGE
            SECRETS_BACKEND
            APP_PIHOLE PIHOLE_IMAGE PIHOLE_SUBDOMAIN PIHOLE_WEB_PORT PIHOLE_DNS_PORT PIHOLE_LOCAL_DNS PIHOLE_EXTRA_ENV PIHOLE_NO_PASSWORD PIHOLE_DNSMASQ_LINES
            APP_PORTAINER PORTAINER_IMAGE PORTAINER_SUBDOMAIN PORTAINER_HTTPS_PORT PORTAINER_EDGE_PORT
            APP_MONITORING GRAFANA_IMAGE PROMETHEUS_IMAGE NODEEXP_IMAGE BLACKBOX_IMAGE SPEEDTEST_IMAGE
            GRAFANA_SUBDOMAIN PROMETHEUS_SUBDOMAIN GRAFANA_PORT PROMETHEUS_PORT NODEEXP_PORT BLACKBOX_PORT SPEEDTEST_PORT
            PROMETHEUS_RETENTION GRAFANA_PLUGINS GRAFANA_EXTRA_ENV
            APP_GUACAMOLE GUACAMOLE_IMAGE GUACD_IMAGE GUAC_POSTGRES_IMAGE GUACAMOLE_SUBDOMAIN GUACAMOLE_TLS_PORT GUACAMOLE_HTTP_PORT
            GUAC_DB_NAME GUAC_DB_USER
            APP_MESHCENTRAL MESHCENTRAL_IMAGE MESHCENTRAL_SUBDOMAIN MESHCENTRAL_PORT
            APP_GVM GVM_SUBDOMAIN GVM_COMPOSE_URL
            APP_FILEBOT FILEBOT_VARIANT FILEBOT_IMAGE FILEBOT_SUBDOMAIN FILEBOT_WEB_PORT FILEBOT_WEB_USER FILEBOT_NO_PASSWORD FILEBOT_UID FILEBOT_GID
            FILEBOT_MOUNTS FILEBOT_SMB_USER FILEBOT_SMB_DOMAIN FILEBOT_SMB_VERS FILEBOT_SMB_OPTS FILEBOT_EXTRA_ENV
            APP_NETBOOT NETBOOT_IMAGE NETBOOT_SUBDOMAIN NETBOOT_ACCESS NETBOOT_WEB_PORT NETBOOT_WEB_USER NETBOOT_ASSETS_PORT
            NETBOOT_TFTP_PORT NETBOOT_MENU_VERSION NETBOOT_UID NETBOOT_GID
            NETBOOT_MOUNTS NETBOOT_SMB_USER NETBOOT_SMB_DOMAIN NETBOOT_SMB_VERS NETBOOT_SMB_OPTS NETBOOT_EXTRA_ENV
            APP_AUDIOBOOKS AUDIOBOOKS_SUBDOMAIN AUDIOBOOKS_WEB_PORT AUDIOBOOKS_NO_PASSWORD AUDIOBOOKS_UID AUDIOBOOKS_GID AUDIOBOOKS_REF AUDIOBOOKS_SOURCE
            AUDIOBOOKS_MOUNTS AUDIOBOOKS_SMB_USER AUDIOBOOKS_SMB_DOMAIN AUDIOBOOKS_SMB_VERS AUDIOBOOKS_SMB_OPTS AUDIOBOOKS_EXTRA_ENV )
declare -A CFG=()
declare -A SECRETS=()
SECRETS_LOADED=0

# Services list (-> $SERVICES_FILE, one "group|name|url|description" per line) -- custom links
SVC_GROUP=() SVC_NAME=() SVC_URL=() SVC_DESC=()

# -----------------------------------------------------------------------------
# RUNTIME STATE
# -----------------------------------------------------------------------------
DRY_RUN=0
ASSUME_YES=0
CONFIRM_KEYWORD=""
PASSPHRASE_FILE=""
IMPORT_FILE=""
EXPORT_NO_METRICS=0
EXPORT_LEAVE_STOPPED=0
LOG_FILE=""
REAL_USER="${SUDO_USER:-root}"
CONFIG_LOADED=0
DET_IP="" DET_IFACE=""
US=$'\x1f'   # field separator for records with empty fields (read collapses repeated tabs)
UPDATE_FAILS=0
CERT_FETCH_FAILED=0
DEPLOY_DIR="" STACKS_DIR=""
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

# init_logging ACTION -- one log file per run, newest $LOG_KEEP kept
init_logging() {
    mkdir -p "$DD_LOG_DIR"
    chmod 750 "$DD_LOG_DIR"
    LOG_FILE="$DD_LOG_DIR/run-${1}-$(date +%F_%H-%M-%S).log"
    : >"$LOG_FILE"
    chmod 640 "$LOG_FILE"
    local old
    while IFS= read -r old; do rm -f -- "$old"; done < <(ls -1t "$DD_LOG_DIR"/run-*.log 2>/dev/null | tail -n +$((LOG_KEEP + 1)))
}

# -----------------------------------------------------------------------------
# GENERIC HELPERS
# -----------------------------------------------------------------------------
is_tty() { [[ -t 0 ]]; }

# run CMD...  -- execute (or print in dry-run)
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
# On a terminal the command writes straight to it, so docker/apt keep their in-place progress bars
# (a pipe makes them print one line per update); the log gets the command and its exit code.
# Without a terminal (timers) the full output is teed into the log.
# ---- Terminal check: Compose draws its progress with Unicode (braille spinners and bars) and redraws it in place,
# padded to the full terminal width. A terminal that doesn't decode UTF-8 shows each of those characters as 2-3
# (e.g. "â£¿"), so every line wraps, the redraw lands one line lower each time, and the progress scrolls.
TERM_UTF8=""
term_utf8_ok() {   # asks the terminal: print one 3-byte character at column 1, then read back the cursor column
    if [[ -z "$TERM_UTF8" ]]; then
        TERM_UTF8=yes
        # DD_TERM_PROBE=0 skips it (the probe reads the reply from the terminal, so scripted/piped input could be eaten)
        if [[ "${DD_TERM_PROBE:-1}" != 0 && -t 0 && -t 1 && "${TERM:-dumb}" != dumb ]]; then
            local _e _r col=""
            printf '\r\xe2\xa3\xbf\e[6n' >/dev/tty          # (not read -p: its prompt goes to stderr)
            IFS='[;' read -rs -d R -t 1 _e _r col </dev/tty 2>/dev/null || true
            printf '\r   \r' >/dev/tty
            [[ "$col" =~ ^[0-9]+$ ]] && (( col > 2 )) && TERM_UTF8=no
        fi
    fi
    [[ "$TERM_UTF8" == yes ]]
}
DC_PROGRESS=""   # --progress for docker compose; "plain" when the terminal can't draw Compose's progress
compose_progress_setup() {
    term_utf8_ok && return 0
    DC_PROGRESS=plain
    log_warn "This terminal doesn't decode UTF-8, so Docker's progress bars can't redraw in place; using plain progress."
    log_info "Fix it in the terminal: PuTTY: Window -> Translation -> Remote character set: UTF-8 (then reconnect)."
    log_info "Windows Terminal / modern ssh: UTF-8 already; check the session's encoding setting if it still happens."
}
dcompose() { docker compose ${DC_PROGRESS:+--progress "$DC_PROGRESS"} "$@"; }

run_logged() {
    if (( DRY_RUN )); then run "$@"; return 0; fi
    _log_file RUN "$*"
    local rc=0
    if [[ -t 1 || -z "$LOG_FILE" ]]; then
        "$@" || rc=$?
        _log_file RC "$rc (output shown on the terminal)"
    else
        "$@" 2>&1 | tee -a "$LOG_FILE"
        rc=${PIPESTATUS[0]}
    fi
    return "$rc"
}

# write_file PATH MODE OWNER:GROUP  (content on stdin), atomic. Returns 0; sets WROTE=1 if content changed.
WROTE=0
write_file() {
    local path=$1 mode=$2 owner=$3 tmp
    tmp=$(mktemp)
    cat >"$tmp"
    if [[ -f "$path" ]] && cmp -s "$tmp" "$path"; then
        rm -f "$tmp"
        return 0
    fi
    WROTE=1
    if (( DRY_RUN )); then
        rm -f "$tmp"
        printf '  %s[dry-run]%s write %s (mode %s, %s)\n' "$D" "$NC" "$path" "$mode" "$owner"
        _log_file DRYRUN "write $path"
        return 0
    fi
    mkdir -p "$(dirname "$path")"
    local final; final=$(mktemp "$(dirname "$path")/.dd-tmp.XXXXXX")
    cat "$tmp" >"$final"; rm -f "$tmp"
    chmod "$mode" "$final"
    chown "$owner" "$final" 2>/dev/null || true
    mv -f "$final" "$path"
    _log_file WRITE "$path"
}

# ask VAR "Prompt" "default"
ask() {
    local __var=$1 __prompt=$2 __def=${3-} __in=""
    if (( ASSUME_YES )) || ! is_tty; then printf -v "$__var" '%s' "$__def"; return 0; fi
    read -rp "  ${__prompt} [${__def}]: " __in || true
    printf -v "$__var" '%s' "${__in:-$__def}"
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

trim() { local s=$1; s=${s#"${s%%[![:space:]]*}"}; s=${s%"${s##*[![:space:]]}"}; printf '%s' "$s"; }

in_list() { local n=$1; shift; local x; for x in "$@"; do [[ "$x" == "$n" ]] && return 0; done; return 1; }
list_words() { local -a a; read -ra a <<<"${1//,/ }"; (( ${#a[@]} )) && printf '%s\n' "${a[@]}"; return 0; }

# safe_path PATH -- refuse to rm -rf system or top-level paths
safe_path() {
    local p=${1%/}
    [[ -n "$p" && "$p" == /* && "$p" != *..* ]] || return 1
    case "$p" in
        /|/bin|/boot|/dev|/etc|/home|/lib|/lib32|/lib64|/media|/mnt|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/usr/local|/var|/var/lib|/var/log)
            return 1 ;;
    esac
    [[ "$p" == /home/* && "$p" != /home/*/* ]] && return 1
    return 0
}

valid_abs_path() { [[ "$1" == /* && "$1" != *..* && "$1" =~ ^[A-Za-z0-9._/+@-]+$ ]]; }
valid_ipv4()     { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1; local IFS=. o; for o in $1; do (( o <= 255 )) || return 1; done; }
valid_hostname() { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]; }
valid_url()      { [[ "$1" =~ ^https?://[^[:space:]\|\"\<\>\`]+$ ]]; }
valid_field()    { [[ "$1" != *"|"* && ! "$1" =~ [[:cntrl:]] && ${#1} -le 200 ]]; }
valid_port()     { [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( $1 >= 1 && $1 <= 65535 )); }

have_docker() { command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; }
docker_up()   { have_docker && docker info >/dev/null 2>&1; }

detect_network() {
    local r
    r=$(ip -4 route get 1.1.1.1 2>/dev/null | head -n1) || true
    DET_IFACE=$(sed -n 's/.* dev \([^ ]*\).*/\1/p' <<<"$r")
    DET_IP=$(sed -n 's/.* src \([0-9.]*\).*/\1/p' <<<"$r")
    [[ -n "$DET_IP" ]] || DET_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
    return 0
}
eff_host() { if [[ "${CFG[HOST_ADDR]}" == auto ]]; then printf '%s' "${DET_IP:-127.0.0.1}"; else printf '%s' "${CFG[HOST_ADDR]}"; fi; }

# json_str STRING -> JSON string literal (fields are validated free of control chars)
json_str() {
    local s=$1
    s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\t'/\\t}; s=${s//$'\n'/\\n}; s=${s//$'\r'/\\r}
    s=${s//</\\u003c}; s=${s//>/\\u003e}
    printf '"%s"' "$s"
}

state_get() { cat "$DD_STATE_DIR/$1" 2>/dev/null || true; }
state_set() { (( DRY_RUN )) && return 0; mkdir -p "$DD_STATE_DIR"; printf '%s\n' "$2" >"$DD_STATE_DIR/$1"; }

# -----------------------------------------------------------------------------
# CONFIG FILE
# -----------------------------------------------------------------------------
conf_quote()   { local v=$1; printf "'%s'" "${v//"'"/"'\\''"}"; }
conf_unquote() {
    local v=$1
    if [[ ${#v} -ge 2 && "$v" == \'*\' ]]; then
        v=${v:1:${#v}-2}; v=${v//"'\\''"/"'"}
    elif [[ ${#v} -ge 2 && "$v" == \"*\" ]]; then
        v=${v:1:${#v}-2}
    fi
    printf '%s' "$v"
}

detect_timezone() {
    local tz=""
    tz=$(timedatectl show -p Timezone --value 2>/dev/null || true)
    [[ -z "$tz" && -L /etc/localtime ]] && tz=$(readlink /etc/localtime | sed 's#.*/zoneinfo/##')
    printf '%s' "${tz:-Etc/UTC}"
}

detect_domain() {
    local d
    d=$(hostname -d 2>/dev/null || true)
    [[ -z "$d" ]] && d=$(awk '/^(search|domain)[[:space:]]/ {print $2; exit}' /etc/resolv.conf 2>/dev/null || true)
    [[ "$d" == *.* ]] && printf '%s' "$d"
    return 0
}

set_default_config() {
    CFG=(
        [DASH_MODE]="full"
        [DASH_TITLE]="Docker Host"
        [DOMAIN]=""
        [DASH_SUBDOMAIN]="dashboard"
        [HOST_ADDR]="auto"
        [EXTRA_NAMES]=""
        [HTTP_PORT]="80"
        [HTTPS_PORT]="443"
        [TIMEZONE]="$(detect_timezone)"
        [DEPLOY_DIR]="/opt/docker-dashboard"
        [STACKS_DIR]="/opt/stacks"
        [NGINX_IMAGE]="nginx:stable-alpine"
        [CERT_MODE]="selfsigned"
        [CERT_FILE]=""
        [CERT_KEY_FILE]=""
        [CERT_DAYS]="3650"
        [CERT_FETCH_SOURCE]=""
        [CERT_FETCH_CERT]="fullchain.pem"
        [CERT_FETCH_KEY]="privkey.pem"
        [CERT_PUSH_USER]="ddcertpush"
        [CERT_PUSH_FROM]=""
        [FILES_DIR]=""
        [FILES_HTTP]="yes"
        [HEALTH_CHECK]="yes"
        [HEALTH_INTERVAL]="2"
        [HEALTH_DNS]="pihole"
        [HOST_PANEL]="yes"
        [HOST_DISK_WARN]="80"
        [HOST_DISK_CRIT]="90"
        [HOST_MEM_WARN]="85"
        [HOST_MEM_CRIT]="95"
        [HOST_LOAD_WARN]="1.0"
        [HOST_LOAD_CRIT]="2.0"
        [UPDATE_SCHEDULE]="off"
        [UPDATE_DAY]="Sun"
        [UPDATE_TIME]="04:00"
        [UPDATE_PRUNE]="yes"
        [UPDATE_EXCLUDE]=""
        [UPDATE_DELEGATE]=""
        [WATCHTOWER_IMAGE]="nickfedor/watchtower:latest"
        [SECRETS_BACKEND]="auto"
        [APP_PIHOLE]="no"
        [PIHOLE_IMAGE]="pihole/pihole:latest"
        [PIHOLE_SUBDOMAIN]="pihole"
        [PIHOLE_WEB_PORT]="8081"
        [PIHOLE_DNS_PORT]="53"
        [PIHOLE_LOCAL_DNS]="yes"
        [PIHOLE_NO_PASSWORD]="no"
        [PIHOLE_DNSMASQ_LINES]="dns-forward-max=5096;min-cache-ttl=300"
        [PIHOLE_EXTRA_ENV]="FTLCONF_dns_listeningMode=all"
        [APP_PORTAINER]="no"
        [PORTAINER_IMAGE]="portainer/portainer-ce:lts"
        [PORTAINER_SUBDOMAIN]="portainer"
        [PORTAINER_HTTPS_PORT]="9443"
        [PORTAINER_EDGE_PORT]="8000"
        [APP_MONITORING]="no"
        [GRAFANA_IMAGE]="grafana/grafana:latest"
        [PROMETHEUS_IMAGE]="prom/prometheus:latest"
        [NODEEXP_IMAGE]="prom/node-exporter:latest"
        [BLACKBOX_IMAGE]="prom/blackbox-exporter:latest"
        [SPEEDTEST_IMAGE]="miguelndecarvalho/speedtest-exporter:latest"
        [GRAFANA_SUBDOMAIN]="grafana"
        [PROMETHEUS_SUBDOMAIN]="prometheus"
        [GRAFANA_PORT]="3030"
        [PROMETHEUS_PORT]="9090"
        [NODEEXP_PORT]="9100"
        [BLACKBOX_PORT]="9115"
        [SPEEDTEST_PORT]="9798"
        [PROMETHEUS_RETENTION]="90d"
        [GRAFANA_PLUGINS]="flant-statusmap-panel,ae3e-plotly-panel"
        [GRAFANA_EXTRA_ENV]=""
        [APP_GUACAMOLE]="no"
        [GUACAMOLE_IMAGE]="guacamole/guacamole:1.6.0"
        [GUACD_IMAGE]="guacamole/guacd:1.6.0"
        [GUAC_POSTGRES_IMAGE]="postgres:17"
        [GUACAMOLE_SUBDOMAIN]="guacamole"
        [GUACAMOLE_TLS_PORT]="8443"
        [GUACAMOLE_HTTP_PORT]=""
        [GUAC_DB_NAME]="guacamole_db"
        [GUAC_DB_USER]="guacamole_user"
        [APP_MESHCENTRAL]="no"
        [MESHCENTRAL_IMAGE]="ghcr.io/ylianst/meshcentral:latest"
        [MESHCENTRAL_SUBDOMAIN]="meshcentral"
        [MESHCENTRAL_PORT]="3000"
        [APP_GVM]="no"
        [GVM_SUBDOMAIN]="gvm"
        [GVM_COMPOSE_URL]="$GVM_COMPOSE_DEFAULT"
        [APP_FILEBOT]="no"
        [FILEBOT_VARIANT]="xpra"
        [FILEBOT_IMAGE]=""
        [FILEBOT_SUBDOMAIN]="filebot"
        [FILEBOT_WEB_PORT]=""
        [FILEBOT_WEB_USER]="admin"
        [FILEBOT_NO_PASSWORD]="no"
        [FILEBOT_UID]="1000"
        [FILEBOT_GID]="1000"
        [FILEBOT_MOUNTS]="volume1=./media"
        [FILEBOT_SMB_USER]=""
        [FILEBOT_SMB_DOMAIN]=""
        [FILEBOT_SMB_VERS]="3.0"
        [FILEBOT_SMB_OPTS]=""
        [FILEBOT_EXTRA_ENV]=""
        [APP_NETBOOT]="no"
        [NETBOOT_IMAGE]="ghcr.io/netbootxyz/netbootxyz:latest"
        [NETBOOT_SUBDOMAIN]="netboot"
        [NETBOOT_ACCESS]="proxy-auth"
        [NETBOOT_WEB_PORT]=""
        [NETBOOT_WEB_USER]="admin"
        [NETBOOT_ASSETS_PORT]="8080"
        [NETBOOT_TFTP_PORT]="69"
        [NETBOOT_MENU_VERSION]=""
        [NETBOOT_UID]="1000"
        [NETBOOT_GID]="1000"
        [NETBOOT_MOUNTS]="assets=./assets"
        [NETBOOT_SMB_USER]=""
        [NETBOOT_SMB_DOMAIN]=""
        [NETBOOT_SMB_VERS]="3.0"
        [NETBOOT_SMB_OPTS]=""
        [NETBOOT_EXTRA_ENV]=""
        [APP_AUDIOBOOKS]="no"
        [AUDIOBOOKS_SUBDOMAIN]="audiobooks"
        [AUDIOBOOKS_WEB_PORT]=""
        [AUDIOBOOKS_NO_PASSWORD]="no"
        [AUDIOBOOKS_UID]="1000"
        [AUDIOBOOKS_GID]="1000"
        [AUDIOBOOKS_REF]=""
        [AUDIOBOOKS_SOURCE]=""
        [AUDIOBOOKS_MOUNTS]="library=./library"
        [AUDIOBOOKS_SMB_USER]=""
        [AUDIOBOOKS_SMB_DOMAIN]=""
        [AUDIOBOOKS_SMB_VERS]="3.0"
        [AUDIOBOOKS_SMB_OPTS]=""
        [AUDIOBOOKS_EXTRA_ENV]=""
    )
}

apply_cfg_line() {   # apply_cfg_line "KEY='value'" -> sets CFG if KEY is known
    [[ "$1" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || return 0
    in_list "${BASH_REMATCH[1]}" "${CONF_KEYS[@]}" || return 0
    CFG[${BASH_REMATCH[1]}]=$(conf_unquote "${BASH_REMATCH[2]}")
}

load_config() {
    set_default_config
    if [[ -f "$CONF_FILE" ]]; then
        local line
        while IFS= read -r line || [[ -n "$line" ]]; do apply_cfg_line "$line"; done <"$CONF_FILE"
    fi
    DEPLOY_DIR=${CFG[DEPLOY_DIR]%/}
    STACKS_DIR=${CFG[STACKS_DIR]%/}
    # v2.10.0 saved jlesage-only defaults; with an official variant they mean "default"
    if [[ "$(filebot_variant)" != jlesage ]]; then
        [[ "${CFG[FILEBOT_EXTRA_ENV]}" == "KEEP_APP_RUNNING=1;AMC_ENABLED=0" ]] && CFG[FILEBOT_EXTRA_ENV]=""
        [[ "${CFG[FILEBOT_MOUNTS]}" == "storage=./storage" ]] && CFG[FILEBOT_MOUNTS]="volume1=./media"
    fi
    CONFIG_LOADED=1
    return 0
}

ensure_config() { (( CONFIG_LOADED )) || load_config; }

save_config() {
    local k
    mkdir -p "$DD_CONF_DIR"; chmod 700 "$DD_CONF_DIR"
    {
        printf '# %s configuration -- written by %s v%s on %s\n' "$PROJECT_NAME" "$SCRIPT_NAME" "$SCRIPT_VERSION" "$(date '+%F %T')"
        printf '# Non-secret settings only (secrets: %s). Edit with the menu, or by hand then --apply.\n' "$SECRETS_FILE"
        for k in "${CONF_KEYS[@]}"; do printf '%s=%s\n' "$k" "$(conf_quote "${CFG[$k]:-}")"; done
    } | write_file "$CONF_FILE" 600 root:root
    DEPLOY_DIR=${CFG[DEPLOY_DIR]%/}
    STACKS_DIR=${CFG[STACKS_DIR]%/}
    (( DRY_RUN )) || log_ok "Configuration saved: $CONF_FILE"
}

require_config() {
    [[ -f "$CONF_FILE" ]] || (( DRY_RUN )) || die "No configuration found ($CONF_FILE). Run the full install (menu 1 / --install) first."
    ensure_config
}

app_on()        { [[ "${CFG[APP_${1^^}]:-no}" == yes ]]; }
enabled_apps()  { local a; for a in "${APPS[@]}"; do app_on "$a" && printf '%s\n' "$a"; done; return 0; }
app_dir()       { printf '%s/%s' "$STACKS_DIR" "$1"; }
app_project()   { printf '%s%s' "$APP_PREFIX" "$1"; }

# fqdn SUBDOMAIN -> sub.domain (or "" without a domain)
fqdn() { [[ -n "${CFG[DOMAIN]}" && -n "$1" ]] && printf '%s.%s' "$1" "${CFG[DOMAIN]}"; return 0; }

# -----------------------------------------------------------------------------
# SECRETS (encrypted at rest; systemd-creds w/ TPM2 when available, else openssl)
# Same scheme as mediastack-installer.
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
    mkdir -p "$(dirname "$KEY_FILE")"
    ( umask 077; openssl rand -base64 48 | tr -d '\n' >"$KEY_FILE" )
    chmod 400 "$KEY_FILE"
    log_info "Created local secrets key $KEY_FILE (root-only)."
}

secrets_encrypt_to() {   # secrets_encrypt_to BACKEND OUTFILE  (payload on stdin)
    local backend=$1 out=$2 tmp
    mkdir -p "$(dirname "$out")"; chmod 700 "$(dirname "$out")"
    tmp=$(mktemp "$(dirname "$out")/.secrets.XXXXXX")
    {
        printf '# docker-dashboard-secrets v1 backend=%s\n' "$backend"
        case "$backend" in
            systemd-creds) systemd-creds encrypt --name=docker-dashboard-secrets - - ;;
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
    [[ "$hdr" == "# docker-dashboard-secrets v1 backend="* ]] || return 1
    backend=${hdr##*backend=}
    case "$backend" in
        systemd-creds) tail -n +2 "$SECRETS_FILE" | systemd-creds decrypt --name=docker-dashboard-secrets - - ;;
        openssl)       tail -n +2 "$SECRETS_FILE" | openssl enc -d -aes-256-cbc -pbkdf2 -iter 250000 -a -pass "file:$KEY_FILE" ;;
        *)             return 1 ;;
    esac
}

secrets_file_backend() { head -n1 "$SECRETS_FILE" 2>/dev/null | sed -n 's/.*backend=//p'; }

load_secrets() {
    (( SECRETS_LOADED )) && return 0
    SECRETS=()
    if [[ -f "$SECRETS_FILE" ]]; then
        local payload line
        payload=$(secrets_decrypt) || die "Cannot decrypt $SECRETS_FILE (backend: $(secrets_file_backend)). Was the host key / TPM changed?"
        while IFS= read -r line; do
            [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
            SECRETS[${BASH_REMATCH[1]}]=$(printf '%s' "${BASH_REMATCH[2]}" | base64 -d)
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

secret_is_set() { [[ -n "${SECRETS[$1]:-}" ]]; }
# Logins that may be turned off on purpose: secret -> the yes/no setting that does it
declare -A NOPASS_KEY=( [PIHOLE_PASSWORD]=PIHOLE_NO_PASSWORD [FILEBOT_WEB_PASSWORD]=FILEBOT_NO_PASSWORD
                        [AUDIOBOOKS_WEB_PASSWORD]=AUDIOBOOKS_NO_PASSWORD )
nopass() { local k=${NOPASS_KEY[$1]:-}; [[ -n "$k" && "${CFG[$k]:-no}" == yes ]]; }   # nopass SECRET
gen_password()  { openssl rand -base64 24 | tr -d '/+=\n' | cut -c1-24; }

# ensure_app_secrets -- generate whatever an enabled app needs and isn't set yet
ensure_app_secrets() {
    load_secrets
    local a k changed=0
    for a in $(enabled_apps); do
        for k in ${APP_SECRETS[$a]}; do
            secret_is_set "$k" && continue
            # an existing Pi-hole keeps the password in its pihole.toml
            [[ "$k" == PIHOLE_PASSWORD && -f "$(app_dir pihole)/etc-pihole/pihole.toml" ]] && continue
            nopass "$k" && continue                     # that login is turned off
            SECRETS[$k]=$(gen_password); changed=1
            log_ok "Generated $k (view it in the Secrets menu: K)"
        done
    done
    (( changed )) && save_secrets
    return 0
}
# Delegates: "project=command;project2=command" -- projects updated by their own installer
delegate_for() {   # delegate_for PROJECT -> command or empty
    local entry IFS=';'
    for entry in ${CFG[UPDATE_DELEGATE]:-}; do
        entry="${entry#"${entry%%[![:space:]]*}"}"
        [[ "${entry%%=*}" == "$1" && "$entry" == *=* ]] && { printf '%s' "${entry#*=}"; return 0; }
    done
    return 0
}

is_excluded() {   # is_excluded NAME [PROJECT]
    local w
    while IFS= read -r w; do
        [[ -n "$w" ]] || continue
        [[ "$w" == "$1" || ( -n "${2:-}" && "$w" == "$2" ) ]] && return 0
    done < <(list_words "${CFG[UPDATE_EXCLUDE]:-}")
    return 1
}

# -----------------------------------------------------------------------------
# SERVICES LIST
# -----------------------------------------------------------------------------
load_services() {
    SVC_GROUP=() SVC_NAME=() SVC_URL=() SVC_DESC=()
    [[ -f "$SERVICES_FILE" ]] || return 0
    local line g n u d
    while IFS= read -r line || [[ -n "$line" ]]; do
        line=${line%$'\r'}
        [[ -z "${line//[[:space:]]/}" || "$line" =~ ^[[:space:]]*# ]] && continue
        IFS='|' read -r g n u d <<<"$line"
        g=$(trim "${g:-}"); n=$(trim "${n:-}"); u=$(trim "${u:-}"); d=$(trim "${d:-}")
        if [[ -z "$n" ]] || ! valid_url "$u"; then
            log_warn "Skipping invalid line in $SERVICES_FILE: $line"
            continue
        fi
        SVC_GROUP+=("${g:-Services}"); SVC_NAME+=("$n"); SVC_URL+=("$u"); SVC_DESC+=("$d")
    done <"$SERVICES_FILE"
    return 0
}

save_services() {
    local i
    {
        printf '# %s services -- one per line: group | name | url | description\n' "$PROJECT_NAME"
        printf '# Order here is the order on the page. Lines starting with # are ignored.\n'
        for i in "${!SVC_NAME[@]}"; do
            printf '%s | %s | %s | %s\n' "${SVC_GROUP[$i]}" "${SVC_NAME[$i]}" "${SVC_URL[$i]}" "${SVC_DESC[$i]}"
        done
    } | write_file "$SERVICES_FILE" 644 root:root
}

svc_index_by_url() { local i; for i in "${!SVC_URL[@]}"; do [[ "${SVC_URL[$i]}" == "$1" ]] && { echo "$i"; return 0; }; done; return 1; }

svc_add() {   # svc_add GROUP NAME URL DESC
    valid_field "$1" && valid_field "$2" && [[ -n "$2" ]] && valid_url "$3" && valid_field "$4" \
        || { log_error "Invalid service: name required, no '|' in fields, URL must be http(s)://"; return 1; }
    SVC_GROUP+=("${1:-Services}"); SVC_NAME+=("$2"); SVC_URL+=("$3"); SVC_DESC+=("$4")
}

svc_remove() {   # svc_remove INDEX
    local i=$1
    SVC_GROUP=("${SVC_GROUP[@]:0:$i}" "${SVC_GROUP[@]:$((i+1))}")
    SVC_NAME=("${SVC_NAME[@]:0:$i}" "${SVC_NAME[@]:$((i+1))}")
    SVC_URL=("${SVC_URL[@]:0:$i}" "${SVC_URL[@]:$((i+1))}")
    SVC_DESC=("${SVC_DESC[@]:0:$i}" "${SVC_DESC[@]:$((i+1))}")
}

svc_move() {   # svc_move FROM TO (0-based)
    local f=$1 t=$2 g n u d
    g=${SVC_GROUP[$f]}; n=${SVC_NAME[$f]}; u=${SVC_URL[$f]}; d=${SVC_DESC[$f]}
    svc_remove "$f"
    SVC_GROUP=("${SVC_GROUP[@]:0:$t}" "$g" "${SVC_GROUP[@]:$t}")
    SVC_NAME=("${SVC_NAME[@]:0:$t}" "$n" "${SVC_NAME[@]:$t}")
    SVC_URL=("${SVC_URL[@]:0:$t}" "$u" "${SVC_URL[@]:$t}")
    SVC_DESC=("${SVC_DESC[@]:0:$t}" "$d" "${SVC_DESC[@]:$t}")
}

# pretty_name IMAGE CONTAINER -> display name for a detected service
pretty_name() {
    local img=${1,,} c=$2
    case "$img" in
        *grafana*)      echo "Grafana" ;;
        *portainer*)    echo "Portainer" ;;
        *meshcentral*)  echo "MeshCentral" ;;
        *pihole*)       echo "Pi-hole" ;;
        *guacamole*)    echo "Guacamole" ;;
        *prometheus*)   echo "Prometheus" ;;
        *uptime-kuma*)  echo "Uptime Kuma" ;;
        *homeassistant*|*home-assistant*) echo "Home Assistant" ;;
        *netbox*)       echo "NetBox" ;;
        *gvm*|*greenbone*|*openvas*) echo "Greenbone (GVM)" ;;
        *)              c=${c#/}; echo "${c^}" ;;
    esac
}
path_hint() { case "${1,,}" in *pihole*) echo "/admin/" ;; *) echo "/" ;; esac; }

# probe_scheme HOST PORT -> https|http|"" (empty = nothing answering HTTP)
probe_scheme() {
    local code
    code=$(curl -sk --noproxy '*' -o /dev/null -m 4 --connect-timeout 2 -w '%{http_code}' "https://$1:$2/" 2>/dev/null || true)
    [[ "$code" != 000 && -n "$code" ]] && { echo https; return 0; }
    code=$(curl -s --noproxy '*' -o /dev/null -m 4 --connect-timeout 2 -w '%{http_code}' "http://$1:$2/" 2>/dev/null || true)
    [[ "$code" != 000 && -n "$code" ]] && { echo http; return 0; }
    return 0
}

# published_tcp_ports CONTAINER -> unique host TCP ports, one per line
published_tcp_ports() {
    docker inspect -f '{{range $p, $c := .NetworkSettings.Ports}}{{if $c}}{{range $c}}{{$p}}={{.HostPort}} {{end}}{{end}}{{end}}' "$1" 2>/dev/null \
        | tr ' ' '\n' | sed -n 's#^[0-9]*/tcp=\([0-9][0-9]*\)$#\1#p' | sort -un
}

detect_services() {
    log_step "Detect services from running containers"
    docker_up || { log_warn "Docker is not running; nothing to detect."; return 0; }
    local host c img port scheme url name added=0 found=0
    host=$(eff_host)
    while IFS=$'\t' read -r c img; do
        [[ -n "$c" && "$c" != "$CONTAINER_NAME" && "$c" != "$WATCHTOWER_NAME" ]] || continue
        if is_own_project "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$c" 2>/dev/null)"; then
            continue
        fi
        if [[ "$(docker inspect -f '{{.HostConfig.AutoRemove}}' "$c" 2>/dev/null)" == true ]]; then
            log_info "${D}$c -- temporary (--rm) container, skipped${NC}"; continue
        fi
        while IFS= read -r port; do
            [[ -n "$port" ]] || continue
            if in_list "$port" "${CFG[HTTP_PORT]}" "${CFG[HTTPS_PORT]}"; then
                log_warn "$c:$port -- uses a dashboard port; move it, then detect again"; continue
            fi
            scheme=$(probe_scheme "$host" "$port")
            [[ -n "$scheme" ]] || { log_info "${D}$c:$port -- no HTTP response, skipped${NC}"; continue; }
            found=$((found + 1))
            url="$scheme://$host:$port$(path_hint "$img")"
            if svc_index_by_url "$url" >/dev/null; then log_info "${D}$url already listed${NC}"; continue; fi
            name=$(pretty_name "$img" "$c")
            if confirm "Add ${B}$name${NC}  $url  ($c, $img)?" y; then
                svc_add "Links" "$name" "$url" "${img%%@*}" && added=$((added + 1))
            fi
        done < <(published_tcp_ports "$c")
    done < <(docker ps --format '{{.Names}}\t{{.Image}}' | LC_ALL=C sort)
    log_ok "Found $found web endpoint(s), added $added"
    local hostnet; hostnet=$(docker ps -q | xargs -r docker inspect -f '{{.Name}} {{.HostConfig.NetworkMode}}' 2>/dev/null | awk '$2 == "host" {sub("^/", "", $1); print $1}' | xargs)
    [[ -n "$hostnet" ]] && log_info "Host-network containers have no published ports; add them by hand: $hostnet"
    (( added )) && save_services
    return 0
}

# -----------------------------------------------------------------------------
# PREFLIGHT / DOCKER ENGINE (docker-base-install.sh, hardened)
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
    detect_os
    local arch; arch=$(dpkg --print-architecture)
    [[ "$arch" == amd64 || "$arch" == arm64 ]] || die "Unsupported architecture: $arch"
    log_ok "OS: $OS_ID $OS_CODENAME ($arch)"
    local -a need=() c
    for c in curl openssl ip ss awk sed flock cmp; do command -v "$c" >/dev/null 2>&1 || need+=("$c"); done
    if (( ${#need[@]} )); then
        log_warn "Missing tools: ${need[*]} -- installing base packages"
        run_logged apt-get update
        run_logged apt-get install -y ca-certificates curl openssl iproute2 gawk sed util-linux diffutils
    fi
    command -v systemctl >/dev/null 2>&1 || die "systemd is required."
    log_ok "Base tools present"
}

install_docker() {
    log_step "Docker Engine"
    if have_docker; then
        log_ok "Docker present: $(docker --version | sed 's/Docker version //') / compose $(docker compose version --short 2>/dev/null)"
    else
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
        run_logged apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
        run systemctl enable --now docker
        log_ok "Docker CE installed"
    fi
    (( DRY_RUN )) || docker_up || die "Docker daemon is not running (systemctl status docker)."
}

ensure_docker_group() {
    [[ "$REAL_USER" != root ]] || return 0
    getent group docker >/dev/null || run groupadd docker
    if id -nG "$REAL_USER" 2>/dev/null | tr ' ' '\n' | grep -qx docker; then
        log_ok "User '$REAL_USER' is in the docker group"
        return 0
    fi
    log_info "Members of the docker group can run docker without sudo (root-equivalent access)."
    if confirm "Add '$REAL_USER' to the docker group?" y; then
        run usermod -aG docker "$REAL_USER"
        log_warn "Log out and back in for the group change to apply to '$REAL_USER'."
    fi
    return 0
}


# -----------------------------------------------------------------------------
# APPS: endpoints, compose renderers, first-run configs
# -----------------------------------------------------------------------------
# yaml_str VALUE -> double-quoted YAML scalar, '$' escaped for compose interpolation
yaml_str() {
    local s=$1
    s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//\$/\$\$}
    printf '"%s"' "$s"
}

# kv_pairs "K=V;K2=V2" -> "K<TAB>V" lines (validated keys only)
kv_pairs() {
    local e IFS=';'
    for e in ${1:-}; do
        e=$(trim "$e")
        [[ "$e" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] && printf '%s\t%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    done
    return 0
}

# app_endpoints APP -> "key|title|subdomain|upstream|flags|fallback|description"
#   ("|", not a tab: read collapses repeated tabs, which would shift empty fields)
#   flags: ws (websockets), tls (https upstream), stream (no buffering), big (large uploads), admin (/ -> /admin/)
app_endpoints() {
    local ip; ip=$(eff_host)
    local p
    case "$1" in
        pihole)
            local fb=""
            [[ -n "${CFG[PIHOLE_WEB_PORT]}" ]] && fb="http://$ip:${CFG[PIHOLE_WEB_PORT]}/admin/"
            printf 'pihole|Pi-hole|%s|http://pihole:80|ws,admin|%s|DNS filtering\n' "${CFG[PIHOLE_SUBDOMAIN]}" "$fb" ;;
        portainer)
            p=${CFG[PORTAINER_HTTPS_PORT]}
            printf 'portainer|Portainer|%s|https://portainer:9443|ws,tls,big|%s|Container management\n' "${CFG[PORTAINER_SUBDOMAIN]}" "${p:+https://$ip:$p/}" ;;
        monitoring)
            p=${CFG[GRAFANA_PORT]}
            printf 'grafana|Grafana|%s|http://grafana:3000|ws|%s|Internet monitoring dashboards\n' "${CFG[GRAFANA_SUBDOMAIN]}" "${p:+http://$ip:$p/}"
            p=${CFG[PROMETHEUS_PORT]}
            printf 'prometheus|Prometheus|%s|http://prometheus:9090||%s|Metrics (speedtest, ping, node)\n' "${CFG[PROMETHEUS_SUBDOMAIN]}" "${p:+http://$ip:$p/}" ;;
        guacamole)
            local gfb=""
            p=${CFG[GUACAMOLE_TLS_PORT]}; proxy_on && [[ -n "$p" ]] && gfb="https://$ip:$p/"   # served by the proxy
            [[ -z "$gfb" && -n "${CFG[GUACAMOLE_HTTP_PORT]}" ]] && gfb="http://$ip:${CFG[GUACAMOLE_HTTP_PORT]}/"
            printf 'guacamole|Guacamole|%s|http://guacamole:8080|ws,stream|%s|Clientless remote desktop gateway\n' "${CFG[GUACAMOLE_SUBDOMAIN]}" "$gfb" ;;
        meshcentral)
            p=${CFG[MESHCENTRAL_PORT]}
            printf 'meshcentral|MeshCentral|%s|https://meshcentral:443|ws,tls,big,stream|%s|Remote device management\n' "${CFG[MESHCENTRAL_SUBDOMAIN]}" "${p:+https://$ip:$p/}" ;;
        gvm)
            printf 'gvm|Greenbone|%s|https://gvm-web:443|tls,big||Vulnerability scanning\n' "${CFG[GVM_SUBDOMAIN]}" ;;
        filebot)
            p=$(filebot_web_port)
            case "$(filebot_variant)" in
                node)    printf 'filebot|FileBot|%s|http://filebot:5452|ws,fbnode|%s|Rename and organize media (amc web UI)\n' "${CFG[FILEBOT_SUBDOMAIN]}" "${p:+http://$ip:$p/filebot/}" ;;
                jlesage) printf 'filebot|FileBot|%s|https://filebot:5800|ws,tls,stream|%s|Rename and organize media\n' "${CFG[FILEBOT_SUBDOMAIN]}" "${p:+https://$ip:$p/}" ;;
                *)       printf 'filebot|FileBot|%s|http://filebot:5454|ws,stream|%s|Rename and organize media\n' "${CFG[FILEBOT_SUBDOMAIN]}" "${p:+http://$ip:$p/}" ;;
            esac ;;
        netboot)
            p=$(netboot_web_port)
            local sub=${CFG[NETBOOT_SUBDOMAIN]} fl=ws
            [[ "$(netboot_access)" == direct ]] && sub=""
            [[ "$(netboot_access)" == proxy-auth ]] && fl+=",auth"
            printf 'netboot|netboot.xyz|%s|http://netboot:3000|%s|%s|PXE boot menus and ISOs\n' "$sub" "$fl" "${p:+http://$ip:$p/}" ;;
        audiobooks)
            p=$(audiobooks_web_port)
            printf 'audiobooks|Audiobooks|%s|http://audiobooks:%s||%s|Tag, review and organize audiobooks\n' \
                "${CFG[AUDIOBOOKS_SUBDOMAIN]}" "$AUDIOBOOKS_PORT" "${p:+http://$ip:$p/}" ;;
    esac
}

all_endpoints() {
    local a
    for a in $(enabled_apps); do app_endpoints "$a"; done
    [[ -n "$STACKS_DIR" ]] && for a in $(enabled_customs); do custom_endpoint "$a"; done
    return 0
}

# Host ports an app publishes (or that the dashboard publishes for it): "port/proto<TAB>label"
app_host_ports() {
    local p
    case "$1" in
        pihole)      printf '%s/tcp\tPi-hole DNS\n%s/udp\tPi-hole DNS\n' "${CFG[PIHOLE_DNS_PORT]}" "${CFG[PIHOLE_DNS_PORT]}"
                     [[ -n "${CFG[PIHOLE_WEB_PORT]}" ]] && printf '%s/tcp\tPi-hole web\n' "${CFG[PIHOLE_WEB_PORT]}" ;;
        portainer)   for p in PORTAINER_HTTPS_PORT PORTAINER_EDGE_PORT; do [[ -n "${CFG[$p]}" ]] && printf '%s/tcp\tPortainer\n' "${CFG[$p]}"; done ;;
        monitoring)  for p in GRAFANA_PORT PROMETHEUS_PORT NODEEXP_PORT BLACKBOX_PORT SPEEDTEST_PORT; do
                         [[ -n "${CFG[$p]}" ]] && printf '%s/tcp\t%s\n' "${CFG[$p]}" "${p%_PORT}"
                     done ;;
        guacamole)   proxy_on && [[ -n "${CFG[GUACAMOLE_TLS_PORT]}" ]] && printf '%s/tcp\tGuacamole (via dashboard)\n' "${CFG[GUACAMOLE_TLS_PORT]}"
                     [[ -n "${CFG[GUACAMOLE_HTTP_PORT]}" ]] && printf '%s/tcp\tGuacamole (direct HTTP)\n' "${CFG[GUACAMOLE_HTTP_PORT]}" ;;
        meshcentral) [[ -n "${CFG[MESHCENTRAL_PORT]}" ]] && printf '%s/tcp\tMeshCentral (agents)\n' "${CFG[MESHCENTRAL_PORT]}" ;;
        filebot)     p=$(filebot_web_port); [[ -n "$p" ]] && printf '%s/tcp\tFileBot web\n' "$p" ;;
        netboot)     printf '%s/udp\tnetboot.xyz TFTP\n' "${CFG[NETBOOT_TFTP_PORT]:-69}"
                     [[ -n "${CFG[NETBOOT_ASSETS_PORT]}" ]] && printf '%s/tcp\tnetboot.xyz assets\n' "${CFG[NETBOOT_ASSETS_PORT]}"
                     p=$(netboot_web_port); [[ -n "$p" ]] && printf '%s/tcp\tnetboot.xyz web UI\n' "$p" ;;
        audiobooks)  p=$(audiobooks_web_port); [[ -n "$p" ]] && printf '%s/tcp\tAudiobooks web\n' "$p" ;;
    esac
    return 0
}

render_proxy_net() {   # service-level network block: render_proxy_net ALIAS
    printf '    networks:\n      default: {}\n      %s:\n        aliases: ["%s"]\n' "$PROXY_NET" "$1"
}
render_net_footer() { printf 'networks:\n  %s:\n    external: true\n' "$PROXY_NET"; }
render_port() { [[ -n "$1" ]] && printf '      - "%s:%s"\n' "$1" "$2"; return 0; }
render_labels() { printf '    labels:\n      dev.docker-dashboard.app: "%s"\n' "$1"; }
render_header() { printf '# Managed by %s v%s -- regenerated on every apply; change settings instead.\nname: %s\nservices:\n' "$SCRIPT_NAME" "$SCRIPT_VERSION" "$(app_project "$1")"; }

# DASH_MODE: full = proxy + landing page | proxy = app names behind nginx, no page | none = no nginx (direct ports)
dash_mode() { local m=${CFG[DASH_MODE]:-full}; [[ "$m" =~ ^(full|proxy|none)$ ]] || m=full; printf '%s' "$m"; }
proxy_on()  { [[ "$(dash_mode)" != none ]]; }
page_on()   { [[ "$(dash_mode)" == full ]]; }

pihole_extra_has() { kv_pairs "${CFG[PIHOLE_EXTRA_ENV]}" | cut -f1 | grep -qx "$1"; }   # set by hand in PIHOLE_EXTRA_ENV

render_app_pihole() {
    render_header pihole
    printf '  pihole:\n    image: %s\n    container_name: pihole\n    restart: unless-stopped\n' "$(yaml_str "${CFG[PIHOLE_IMAGE]}")"
    # its own name instead of the container ID (shown in the web UI and logs)
    local hn; hn=$(fqdn "${CFG[PIHOLE_SUBDOMAIN]}"); hn=${hn:-pihole}
    printf '    hostname: %s\n' "$(yaml_str "$hn")"
    printf '    ports:\n'
    printf '      - "%s:53/tcp"\n      - "%s:53/udp"\n' "${CFG[PIHOLE_DNS_PORT]}" "${CFG[PIHOLE_DNS_PORT]}"
    [[ -n "${CFG[PIHOLE_WEB_PORT]}" ]] && printf '      - "%s:80/tcp"\n' "${CFG[PIHOLE_WEB_PORT]}"
    printf '    environment:\n      TZ: %s\n' "$(yaml_str "${CFG[TIMEZONE]}")"
    # only when we manage the password: an imported Pi-hole without one keeps its pihole.toml password
    if [[ "${CFG[PIHOLE_NO_PASSWORD]}" == yes ]]; then
        printf "      FTLCONF_webserver_api_password: ''\n"        # explicitly no password (Pi-hole docs)
        # Without a password, FTL (v6.8+) refuses requests whose Host it doesn't recognise (403 "Access denied").
        # Through the proxy the Host is our name for it, so tell Pi-hole that is its web domain.
        local wd; wd=$(fqdn "${CFG[PIHOLE_SUBDOMAIN]}")
        if [[ -n "$wd" ]] && ! pihole_extra_has FTLCONF_webserver_domain; then
            printf '      FTLCONF_webserver_domain: %s\n' "$(yaml_str "$wd")"
        fi
    elif secret_is_set PIHOLE_PASSWORD; then
        printf '      FTLCONF_webserver_api_password: "${PIHOLE_PASSWORD:?err}"\n'
    fi
    # Pi-hole answers its own hostname (and pi.hole) with the address of the interface the query came in on --
    # inside Docker that is the container's bridge IP, useless to clients. Pin it to this host, where the proxy is.
    pihole_extra_has FTLCONF_dns_reply_host_force4 || printf '      FTLCONF_dns_reply_host_force4: "true"\n'
    pihole_extra_has FTLCONF_dns_reply_host_IPv4   || printf '      FTLCONF_dns_reply_host_IPv4: %s\n' "$(yaml_str "$(eff_host)")"
    # extra dnsmasq options, e.g. dns-forward-max (default 150: "Maximum number of concurrent DNS queries reached")
    if [[ -n "${CFG[PIHOLE_DNSMASQ_LINES]}" ]] && ! pihole_extra_has FTLCONF_misc_dnsmasq_lines; then
        printf '      FTLCONF_misc_dnsmasq_lines: %s\n' "$(yaml_str "${CFG[PIHOLE_DNSMASQ_LINES]}")"
    fi
    local k v
    while IFS=$'\t' read -r k v; do
        [[ "$k" == TZ || "$k" == FTLCONF_webserver_api_password ]] && continue
        printf '      %s: %s\n' "$k" "$(yaml_str "$v")"
    done < <(kv_pairs "${CFG[PIHOLE_EXTRA_ENV]}")
    printf '    volumes:\n      - "./etc-pihole:/etc/pihole"\n'
    printf '    cap_add: ["NET_ADMIN"]\n'
    render_labels pihole
    render_proxy_net pihole
    render_net_footer
}

render_app_portainer() {
    render_header portainer
    printf '  portainer:\n    image: %s\n    container_name: portainer\n    restart: unless-stopped\n' "$(yaml_str "${CFG[PORTAINER_IMAGE]}")"
    if [[ -n "${CFG[PORTAINER_HTTPS_PORT]}${CFG[PORTAINER_EDGE_PORT]}" ]]; then
        printf '    ports:\n'
        render_port "${CFG[PORTAINER_HTTPS_PORT]}" 9443
        render_port "${CFG[PORTAINER_EDGE_PORT]}" 8000
    fi
    printf '    volumes:\n      - "/var/run/docker.sock:/var/run/docker.sock"\n      - "./data:/data"\n'
    render_labels portainer
    render_proxy_net portainer
    render_net_footer
}

render_app_monitoring() {
    local k v d
    render_header monitoring
    # grafana
    printf '  grafana:\n    image: %s\n    container_name: grafana\n    restart: unless-stopped\n    user: "472"\n' "$(yaml_str "${CFG[GRAFANA_IMAGE]}")"
    [[ -n "${CFG[GRAFANA_PORT]}" ]] && { printf '    ports:\n'; render_port "${CFG[GRAFANA_PORT]}" 3000; }
    printf '    environment:\n      GF_SECURITY_ADMIN_PASSWORD: "${GRAFANA_ADMIN_PASSWORD:?err}"\n      GF_USERS_ALLOW_SIGN_UP: "false"\n'
    [[ -n "${CFG[GRAFANA_PLUGINS]}" ]] && printf '      GF_INSTALL_PLUGINS: %s\n' "$(yaml_str "${CFG[GRAFANA_PLUGINS]}")"
    d=$(fqdn "${CFG[GRAFANA_SUBDOMAIN]}")
    [[ -n "$d" ]] && printf '      GF_SERVER_ROOT_URL: %s\n' "$(yaml_str "https://$d$(https_port_suffix)/")"
    while IFS=$'\t' read -r k v; do printf '      %s: %s\n' "$k" "$(yaml_str "$v")"; done < <(kv_pairs "${CFG[GRAFANA_EXTRA_ENV]}")
    printf '    volumes:\n      - "./grafana/provisioning:/etc/grafana/provisioning"\n      - "./data/grafana:/var/lib/grafana"\n'
    render_labels monitoring
    render_proxy_net grafana
    # prometheus
    printf '  prometheus:\n    image: %s\n    container_name: prometheus\n    restart: unless-stopped\n    user: "65534:65534"\n' "$(yaml_str "${CFG[PROMETHEUS_IMAGE]}")"
    [[ -n "${CFG[PROMETHEUS_PORT]}" ]] && { printf '    ports:\n'; render_port "${CFG[PROMETHEUS_PORT]}" 9090; }
    printf '    command:\n'
    printf '      - "--config.file=/etc/prometheus/prometheus.yml"\n      - "--storage.tsdb.path=/prometheus"\n'
    printf '      - "--storage.tsdb.retention.time=%s"\n' "${CFG[PROMETHEUS_RETENTION]}"
    printf '    volumes:\n      - "./prometheus:/etc/prometheus"\n      - "./data/prometheus:/prometheus"\n'
    render_labels monitoring
    render_proxy_net prometheus
    # node exporter
    printf '  nodeexp:\n    image: %s\n    container_name: nodeexp\n    restart: unless-stopped\n    privileged: true\n' "$(yaml_str "${CFG[NODEEXP_IMAGE]}")"
    [[ -n "${CFG[NODEEXP_PORT]}" ]] && { printf '    ports:\n'; render_port "${CFG[NODEEXP_PORT]}" 9100; }
    printf '    command:\n      - "--path.procfs=/host/proc"\n      - "--path.sysfs=/host/sys"\n      - "--path.rootfs=/rootfs"\n'
    printf '      - "--collector.filesystem.mount-points-exclude=^/(sys|proc|dev|host|etc|rootfs/var/lib/docker/containers|rootfs/var/lib/docker/overlay2|rootfs/run/docker/netns)($$|/)"\n'
    printf '    volumes:\n      - "/proc:/host/proc:ro"\n      - "/sys:/host/sys:ro"\n      - "/:/rootfs:ro"\n'
    render_labels monitoring
    # blackbox ("ping" is the name prometheus.yml uses)
    printf '  ping:\n    image: %s\n    container_name: ping\n    restart: unless-stopped\n' "$(yaml_str "${CFG[BLACKBOX_IMAGE]}")"
    [[ -n "${CFG[BLACKBOX_PORT]}" ]] && { printf '    ports:\n'; render_port "${CFG[BLACKBOX_PORT]}" 9115; }
    printf '    command:\n      - "--config.file=/config/blackbox.yml"\n    volumes:\n      - "./blackbox/config:/config"\n'
    render_labels monitoring
    # speedtest
    printf '  speedtest:\n    image: %s\n    container_name: speedtest\n    restart: unless-stopped\n' "$(yaml_str "${CFG[SPEEDTEST_IMAGE]}")"
    [[ -n "${CFG[SPEEDTEST_PORT]}" ]] && { printf '    ports:\n'; render_port "${CFG[SPEEDTEST_PORT]}" 9798; }
    # the image checks http://localhost:9798/, but the exporter listens on IPv4 only; where localhost resolves
    # to ::1 that check always fails. Probe the address it really listens on (a dead exporter still fails).
    printf '    healthcheck:\n      test: ["CMD-SHELL", "wget -q --spider http://127.0.0.1:9798/ || exit 1"]\n'
    printf '      interval: 60s\n      timeout: 10s\n      retries: 3\n      start_period: 30s\n'
    render_labels monitoring
    render_net_footer
}

render_app_guacamole() {
    render_header guacamole
    printf '  postgres:\n    image: %s\n    container_name: guacamole-postgres\n    restart: unless-stopped\n' "$(yaml_str "${CFG[GUAC_POSTGRES_IMAGE]}")"
    printf '    environment:\n      POSTGRES_DB: %s\n      POSTGRES_USER: %s\n      POSTGRES_PASSWORD: "${GUAC_DB_PASSWORD:?err}"\n' \
        "$(yaml_str "${CFG[GUAC_DB_NAME]}")" "$(yaml_str "${CFG[GUAC_DB_USER]}")"
    printf '    volumes:\n      - "./init:/docker-entrypoint-initdb.d:ro"\n      - "./data/postgres:/var/lib/postgresql/data"\n'
    printf '    healthcheck:\n      test: ["CMD-SHELL", "pg_isready -U \\"$$POSTGRES_USER\\" -d \\"$$POSTGRES_DB\\""]\n      interval: 10s\n      timeout: 5s\n      retries: 12\n'
    render_labels guacamole
    printf '  guacd:\n    image: %s\n    container_name: guacd\n    restart: unless-stopped\n' "$(yaml_str "${CFG[GUACD_IMAGE]}")"
    printf '    volumes:\n      - "./drive:/drive"\n      - "./record:/record"\n'
    render_labels guacamole
    printf '  guacamole:\n    image: %s\n    container_name: guacamole\n    restart: unless-stopped\n' "$(yaml_str "${CFG[GUACAMOLE_IMAGE]}")"
    [[ -n "${CFG[GUACAMOLE_HTTP_PORT]}" ]] && { printf '    ports:\n'; render_port "${CFG[GUACAMOLE_HTTP_PORT]}" 8080; }
    printf '    depends_on:\n      postgres:\n        condition: service_healthy\n      guacd:\n        condition: service_started\n'
    printf '    environment:\n      GUACD_HOSTNAME: "guacd"\n      POSTGRESQL_HOSTNAME: "postgres"\n'
    printf '      POSTGRESQL_DATABASE: %s\n      POSTGRESQL_USERNAME: %s\n      POSTGRESQL_PASSWORD: "${GUAC_DB_PASSWORD:?err}"\n' \
        "$(yaml_str "${CFG[GUAC_DB_NAME]}")" "$(yaml_str "${CFG[GUAC_DB_USER]}")"
    printf '      REMOTE_IP_VALVE_ENABLED: "true"\n      WEBAPP_CONTEXT: "ROOT"\n'
    render_labels guacamole
    render_proxy_net guacamole
    render_net_footer
}

render_app_meshcentral() {
    render_header meshcentral
    printf '  meshcentral:\n    image: %s\n    container_name: meshcentral\n    restart: unless-stopped\n' "$(yaml_str "${CFG[MESHCENTRAL_IMAGE]}")"
    [[ -n "${CFG[MESHCENTRAL_PORT]}" ]] && { printf '    ports:\n'; render_port "${CFG[MESHCENTRAL_PORT]}" 443; }
    printf '    environment:\n      DYNAMIC_CONFIG: "false"\n      TZ: %s\n' "$(yaml_str "${CFG[TIMEZONE]}")"
    printf '    volumes:\n'
    printf '      - "./data:/opt/meshcentral/meshcentral-data"\n      - "./files:/opt/meshcentral/meshcentral-files"\n'
    printf '      - "./backups:/opt/meshcentral/meshcentral-backups"\n      - "./web:/opt/meshcentral/meshcentral-web"\n'
    render_labels meshcentral
    render_proxy_net meshcentral
    render_net_footer
}

# ---- FileBot: jlesage/filebot (web GUI on 5800), media on SMB shares or local folders --------------------
# Variants: xpra = official rednoah/filebot:xpra (FileBot desktop in the browser) -- the default
#           node = official rednoah/filebot:node (web UI for amc runs)   jlesage = jlesage/filebot (community)
filebot_variant() { local v=${CFG[FILEBOT_VARIANT]:-xpra}; [[ "$v" =~ ^(xpra|node|jlesage)$ ]] || v=xpra; printf '%s' "$v"; }
filebot_default_image() { case "$1" in node) echo "rednoah/filebot:node" ;; jlesage) echo "jlesage/filebot:latest" ;; *) echo "rednoah/filebot:xpra" ;; esac; }
filebot_image() {   # FILEBOT_IMAGE overrides (e.g. a pinned tag); empty or another variant's default = this variant's default
    local i=${CFG[FILEBOT_IMAGE]:-} v; v=$(filebot_variant)
    case "$i" in ""|rednoah/filebot:xpra|rednoah/filebot:node|jlesage/filebot:latest) filebot_default_image "$v" ;; *) printf '%s\n' "$i" ;; esac
}
filebot_port() { case "$(filebot_variant)" in node) echo 5452 ;; jlesage) echo 5800 ;; *) echo 5454 ;; esac; }
proxy_name_ok() { proxy_on && [[ -n "$(fqdn "$1")" ]]; }   # proxy_name_ok SUBDOMAIN -> reachable by name
filebot_web_port() {   # FILEBOT_WEB_PORT, or the variant's own port when there is no proxy name to reach it by
    local p=${CFG[FILEBOT_WEB_PORT]:-}
    [[ -z "$p" ]] && ! proxy_name_ok "${CFG[FILEBOT_SUBDOMAIN]}" && p=$(filebot_port)
    printf '%s' "$p"
}
filebot_datadir() { [[ "$(filebot_variant)" == jlesage ]] && echo config || echo data; }

# -----------------------------------------------------------------------------
# SHARES: folders and SMB shares for apps that work on files (FileBot, netboot.xyz)
# <APP>_MOUNTS: "NAME=SOURCE;..."  NAME = a short name the app knows (see share_names) | /absolute/container/path
#               SOURCE = //server/share[/sub] (SMB, mounted by Docker's cifs volume driver) | /host/path | ./in-app-folder
# Each app has its own SMB login: <APP>_SMB_USER/_DOMAIN/_VERS/_OPTS, password <APP>_SMB_PASSWORD in the vault.
# -----------------------------------------------------------------------------
# One row per app that works on files. Adding an app here (plus its <APP>_MOUNTS/_SMB_*/_UID/_GID keys) is all the
# share code needs: NAMES = short names it knows (the first is where the first share goes), PLACEHOLDER = the default
# local folder, NEXT = base for numbered extra shares (<NEXT>2, <NEXT>3, ...), CONTAINER = for share_recover.
SHARE_APPS=( filebot netboot audiobooks )
declare -A SHARE_NAMES=( [filebot]="volume1 storage watch output" [netboot]="assets" [audiobooks]="library" )
declare -A SHARE_PLACEHOLDER=( [filebot]=./media [netboot]=./assets [audiobooks]=./library )
declare -A SHARE_TITLE=( [filebot]=FileBot [netboot]=netboot.xyz [audiobooks]=Audiobooks )
declare -A SHARE_NEXT=( [filebot]=/volume [netboot]=/assets/share [audiobooks]=/library )
declare -A SHARE_CONTAINER=( [filebot]=filebot [netboot]=netbootxyz [audiobooks]=audiobooks )
declare -A SHARE_HINT=(
    [filebot]="Where FileBot sees it: volume1 is the official images' media folder; or e.g. /volume2, /media/tv."
    [netboot]="Where netboot.xyz sees it: assets is what it serves to clients (ISOs, boot files); or e.g. /assets/isos."
    [audiobooks]="Where Audiobooks sees it: library is the first library; /library2, /library3 ... are more (each one is a library in the web UI)." )
share_app()   { [[ -n "${SHARE_TITLE[$1]:-}" ]]; }
share_pfx()   { printf '%s' "${1^^}"; }                                  # filebot -> FILEBOT
share_names() { printf '%s\n' "${SHARE_NAMES[$1]:-}"; }
share_first() { local n; read -r n _ <<<"${SHARE_NAMES[$1]:-}"; printf '%s\n' "$n"; }   # where the first share goes
share_placeholder() { printf '%s\n' "${SHARE_PLACEHOLDER[$1]:-}"; }   # the default local folder
share_title() { printf '%s\n' "${SHARE_TITLE[$1]:-}"; }

share_name_path() {   # share_name_path APP NAME -> container path
    local n; for n in $(share_names "$1"); do [[ "$2" == "$n" ]] && { echo "/$n"; return 0; }; done
    echo "$2"
}
# share_mounts APP -> "container_path<TAB>kind(smb|bind)<TAB>source<TAB>volume_name" per entry
share_mounts() {
    local app=$1 e name src cpath vol P; P=$(share_pfx "$app")
    local IFS=';'
    for e in ${CFG[${P}_MOUNTS]:-}; do
        e=$(trim "$e"); [[ -n "$e" ]] || continue
        name=$(trim "${e%%=*}"); src=$(trim "${e#*=}")
        cpath=$(IFS=' '; share_name_path "$app" "$name")
        [[ "$cpath" == /* ]] || return 1
        vol="smb_$(tr -c 'a-z0-9\n' '_' <<<"${cpath#/}" | sed 's/_*$//')"
        if [[ "$src" == //* ]]; then printf '%s\tsmb\t%s\t%s\n' "$cpath" "$src" "$vol"
        elif [[ "$src" == /* || "$src" == ./* ]]; then printf '%s\tbind\t%s\t\n' "$cpath" "$src"
        else return 1; fi
    done
    return 0
}
v_shares() {   # v_shares APP VALUE
    local app=$1 P out rc=0 saved; P=$(share_pfx "$app")
    saved=${CFG[${P}_MOUNTS]:-}
    CFG[${P}_MOUNTS]=$2
    out=$(share_mounts "$app") || rc=1
    CFG[${P}_MOUNTS]=$saved
    (( rc == 0 )) || return 1
    # each container path once; SMB sources look like //server/share[/sub]; container paths without spaces;
    # sources may contain spaces ("//nas/My Media") but no quotes or commas
    [[ -z "$(cut -f1 <<<"$out" | sort | uniq -d)" ]] || return 1
    [[ "$2" != *[\"\',]* ]] || return 1
    ! cut -f1 <<<"$out" | grep -q '[[:space:]]' || return 1
    ! grep -P '\tsmb\t' <<<"$out" | cut -f3 | grep -vqE '^//[A-Za-z0-9._-]+/[^/]+(/.*)?$'
}
v_fbmounts() { v_shares filebot "$1"; }
v_nbmounts() { v_shares netboot "$1"; }
share_has_smb() { share_mounts "$1" 2>/dev/null | cut -f2 | grep -qx smb; }
smb_server() { local x=${1#//}; printf '%s' "${x%%/*}"; }      # //nas/media/tv -> nas
resolve_ipv4() {   # resolve_ipv4 NAME -> IPv4 (the kernel cifs client needs an address)
    valid_ipv4 "$1" && { printf '%s' "$1"; return 0; }
    getent ahostsv4 "$1" 2>/dev/null | awk 'NR == 1 { print $1 }'
}
# share_cifs_opts APP SOURCE -> mount options for Docker's cifs volume (password is a compose variable)
share_cifs_opts() {
    local P ip o; P=$(share_pfx "$1")
    ip=$(resolve_ipv4 "$(smb_server "$2")"); ip=${ip:-$(smb_server "$2")}
    o="addr=$ip"
    if [[ -n "${CFG[${P}_SMB_USER]:-}" ]]; then
        o+=",username=${CFG[${P}_SMB_USER]},password=\${${P}_SMB_PASSWORD}"
        [[ -n "${CFG[${P}_SMB_DOMAIN]:-}" ]] && o+=",domain=${CFG[${P}_SMB_DOMAIN]}"
    else
        o+=",guest"
    fi
    [[ -n "${CFG[${P}_SMB_VERS]:-}" ]] && o+=",vers=${CFG[${P}_SMB_VERS]}"
    o+=",uid=${CFG[${P}_UID]:-1000},gid=${CFG[${P}_GID]:-1000},file_mode=0664,dir_mode=0775,iocharset=utf8"
    [[ -n "${CFG[${P}_SMB_OPTS]:-}" ]] && o+=",${CFG[${P}_SMB_OPTS]}"
    printf '%s' "$o"
}
render_share_volumes() {   # service-level volume lines for APP's mounts
    local cpath kind src vol
    while IFS=$'\t' read -r cpath kind src vol; do
        [[ -n "$cpath" ]] || continue
        if [[ "$kind" == smb ]]; then printf '      - "%s:%s"\n' "$vol" "$cpath"
        else printf '      - "%s:%s"\n' "$src" "$cpath"; fi
    done < <(share_mounts "$1")
}
render_share_volume_defs() {   # top-level "volumes:" with one cifs volume per SMB share
    local app=$1 P cpath kind src vol o; P=$(share_pfx "$app")
    share_has_smb "$app" || return 0
    printf 'volumes:\n'
    while IFS=$'\t' read -r cpath kind src vol; do
        [[ "$kind" == smb ]] || continue
        printf '  %s:\n    driver: local\n    driver_opts:\n      type: cifs\n' "$vol"
        # yaml_str escapes "$" so values are never interpolated; the password variable is the one exception
        o=$(yaml_str "$(share_cifs_opts "$app" "$src")"); o=${o//"\$\${${P}_SMB_PASSWORD}"/"\${${P}_SMB_PASSWORD}"}
        printf '      device: %s\n      o: %s\n' "$(yaml_str "$src")" "$o"
    done < <(share_mounts "$app")
}

# The SMB volumes must match the current settings and password. Docker keeps a volume's mount options from
# creation, so when they change: stop the app and drop its SMB volumes (only the mount definitions -- the data
# lives on the server). Compose recreates them on the next up.
share_fingerprint() {
    local P; P=$(share_pfx "$1")
    { printf '%s\n' "${SECRETS[${P}_SMB_PASSWORD]:-}"; render_share_volume_defs "$1"; } | sha256sum | cut -c1-16
}
share_refresh_volumes() {
    local app=$1 fp vol proj; proj=$(app_project "$app")
    fp=$(share_fingerprint "$app")
    [[ "$(state_get "${app}_smb")" == "$fp" ]] && return 0
    if docker volume ls -q --filter "label=com.docker.compose.project=$proj" 2>/dev/null | grep -q .; then
        log_info "SMB settings changed: recreating $(share_title "$app")'s share mounts"
        run_logged compose_app "$app" down || true
        for vol in $(docker volume ls -q --filter "label=com.docker.compose.project=$proj" 2>/dev/null); do
            [[ "$vol" == "${proj}"_smb_* ]] && run docker volume rm "$vol" >/dev/null
        done
    fi
    state_set "${app}_smb" "$fp"
}

# share_smb_check APP [CONTAINER_PATH] -- before starting: every share reachable and the login accepted
share_smb_check() {
    local app=$1 only=${2:-} P T cpath kind src vol srv ip t err rc=0
    P=$(share_pfx "$app"); T=$(share_title "$app")
    share_has_smb "$app" || return 0
    if [[ -n "${CFG[${P}_SMB_USER]:-}" ]] && ! secret_is_set "${P}_SMB_PASSWORD"; then
        log_error "$T: no SMB password stored. Set it: sudo docker-dashboard --set-secret ${P}_SMB_PASSWORD"; return 1
    fi
    command -v mount.cifs >/dev/null 2>&1 || { log_info "Installing cifs-utils (SMB mounts)"; run_logged apt-get install -y cifs-utils || true; }
    while IFS=$'\t' read -r cpath kind src vol; do
        [[ "$kind" == smb ]] || continue
        [[ -z "$only" || "$only" == "$cpath" ]] || continue
        srv=$(smb_server "$src"); ip=$(resolve_ipv4 "$srv")
        if [[ -z "$ip" ]]; then log_error "$T: can't resolve SMB server '$srv' from this host."; rc=1; continue; fi
        if ! timeout 4 bash -c "exec 3<>/dev/tcp/$ip/445" 2>/dev/null; then
            log_error "$T: SMB server $srv ($ip) does not answer on port 445."; rc=1; continue
        fi
        (( DRY_RUN )) && continue
        command -v mount.cifs >/dev/null 2>&1 || continue
        t=$(mktemp -d)
        # test mount with the same options; PASSWD keeps the password off the command line
        if err=$(PASSWD="${SECRETS[${P}_SMB_PASSWORD]:-}" mount -t cifs "$src" "$t" \
                 -o "$(share_cifs_opts "$app" "$src" | sed -E 's/,password=[^,]*//; s/^addr=[^,]*,?/ip='"$ip"',/'),ro" 2>&1); then
            umount "$t" 2>/dev/null || umount -l "$t" 2>/dev/null || true
            log_ok "SMB $src -> $cpath"
        else
            log_error "$T: mounting $src failed: ${err:-unknown error} (see: dmesg | grep -i cifs)"
            rc=1
        fi
        rmdir "$t" 2>/dev/null || true
    done < <(share_mounts "$app")
    return $rc
}
share_prepare_local() {   # create ./folders inside the app dir, owned by the app's user
    local app=$1 d P cpath kind src vol; d=$(app_dir "$app"); P=$(share_pfx "$app")
    while IFS=$'\t' read -r cpath kind src vol; do
        [[ "$kind" == bind && "$src" == ./* ]] || continue
        run mkdir -p "$d/${src#./}"
        (( DRY_RUN )) || chown "${CFG[${P}_UID]:-1000}:${CFG[${P}_GID]:-1000}" "$d/${src#./}" 2>/dev/null || true
    done < <(share_mounts "$app")
}

# ---- guided editing of <APP>_MOUNTS (Apps -> F / N / B, --<app>-shares) ---------------------------------------
share_mount_set() {   # share_mount_set APP NAME SOURCE -- add, or replace the entry for the same container path
    local app=$1 name=$2 src=$3 P e out="" target; P=$(share_pfx "$app")
    target=$(share_name_path "$app" "$name")
    local IFS=';'
    for e in ${CFG[${P}_MOUNTS]:-}; do
        e=$(trim "$e"); [[ -n "$e" ]] || continue
        [[ "$(IFS=' '; share_name_path "$app" "$(trim "${e%%=*}")")" == "$target" ]] && continue
        out+="${out:+;}$e"
    done
    CFG[${P}_MOUNTS]="${out:+$out;}$name=$src"
}
share_mount_del() {   # share_mount_del APP INDEX (1-based)
    local P i=0 e out=""; P=$(share_pfx "$1")
    local IFS=';'
    for e in ${CFG[${P}_MOUNTS]:-}; do
        e=$(trim "$e"); [[ -n "$e" ]] || continue
        i=$((i + 1)); (( i == $2 )) && continue
        out+="${out:+;}$e"
    done
    CFG[${P}_MOUNTS]=$out
}
share_next_free() {   # the first share's name if unused (or still on the default local folder), else a numbered one
    local app=$1 first used n=2 base; first=$(share_first "$app")
    used=$(share_mounts "$app" 2>/dev/null | cut -f1)
    grep -qx "/$first" <<<"$used" || { echo "$first"; return; }
    share_mounts "$app" 2>/dev/null | grep -qx "/$first"$'\tbind\t'"$(share_placeholder "$app")"$'\t' && { echo "$first"; return; }
    base=${SHARE_NEXT[$app]:-"/$first/share"}
    while grep -qx "$base$n" <<<"$used"; do n=$((n + 1)); done
    echo "$base$n"
}
share_show() {
    local app=$1 P i=0 cpath kind src vol; P=$(share_pfx "$app")
    printf '\n  %s%s folders%s  (inside %s -> source)\n' "$B" "$(share_title "$app")" "$NC" "$(share_title "$app")"
    while IFS=$'\t' read -r cpath kind src vol; do
        [[ -n "$cpath" ]] || continue
        i=$((i + 1))
        printf '   %d) %-16s <- %s%s\n' "$i" "$cpath" "$src" "$( [[ "$kind" == smb ]] && echo "   (SMB)" || echo "   (folder on this host)")"
    done < <(share_mounts "$app" 2>/dev/null)
    (( i )) || printf '   none\n'
    if share_has_smb "$app"; then
        printf '   SMB login: %s%s, version %s%s\n' "${CFG[${P}_SMB_USER]:-guest}" \
            "${CFG[${P}_SMB_DOMAIN]:+ (domain ${CFG[${P}_SMB_DOMAIN]})}" "${CFG[${P}_SMB_VERS]:-auto}" \
            "$( [[ -n "${CFG[${P}_SMB_USER]:-}" ]] && { secret_is_set "${P}_SMB_PASSWORD" && echo ", password stored" || echo ", ${Y}no password stored${NC}"; })"
    fi
}
share_smb_login() {   # ask for the app's SMB account (shared by all its shares)
    local app=$1 P pw=""; P=$(share_pfx "$app")
    ask_valid "${P}_SMB_USER" "SMB user (- for guest access)" v_smbuser
    if [[ -n "${CFG[${P}_SMB_USER]}" ]]; then
        ask_valid "${P}_SMB_DOMAIN" "Domain / workgroup (- for none)" v_smbuser
        load_secrets
        if ! secret_is_set "${P}_SMB_PASSWORD" || confirm "Change the stored SMB password?" n; then
            read -rsp "  SMB password for ${CFG[${P}_SMB_USER]}: " pw || true; echo
            if [[ -n "$pw" ]]; then SECRETS[${P}_SMB_PASSWORD]=$pw; save_secrets
            else log_warn "No password entered; set it later: sudo docker-dashboard --set-secret ${P}_SMB_PASSWORD"; fi
        fi
    fi
    ask_valid "${P}_SMB_VERS" "SMB protocol version (3.1.1, 3.0, 2.1; - for automatic)" v_smbvers
    ask_valid "${P}_SMB_OPTS" "Extra mount options, comma-separated, e.g. noserverino (- for none)" v_smbopts
}
share_add_smb() {
    local app=$1 P srv share sub as src ip saved; P=$(share_pfx "$app")
    read -rp "  SMB server (name or IP, e.g. 192.168.0.20 or nas.lan): " srv || return 0
    srv=$(trim "${srv#//}"); srv=${srv%%/*}
    valid_ipv4 "$srv" || valid_hostname "$srv" || { log_warn "Not a host name or IP: $srv"; return 0; }
    ip=$(resolve_ipv4 "$srv")
    if [[ -z "$ip" ]]; then log_warn "This host can't resolve '$srv' (use its IP, or add it to DNS)."
    elif timeout 4 bash -c "exec 3<>/dev/tcp/$ip/445" 2>/dev/null; then log_ok "$srv ($ip) answers on SMB port 445"
    else log_warn "$srv ($ip) does not answer on port 445 (firewall, or SMB off?)."; fi
    read -rp "  Share name (e.g. media): " share || return 0
    share=$(trim "$share"); share=${share#/}; share=${share%/}
    [[ "$share" =~ ^[^/\\,\;\"\']+$ ]] || { log_warn "Invalid share name (no / \\ , ; or quotes)"; return 0; }
    read -rp "  Sub-folder inside the share (blank for the whole share): " sub || return 0
    sub=$(trim "$sub"); sub=${sub#/}; sub=${sub%/}
    [[ -z "$sub" || "$sub" =~ ^[^\\,\;\"\']+$ ]] || { log_warn "Invalid sub-folder (no \\ , ; or quotes)"; return 0; }
    src="//$srv/$share${sub:+/$sub}"
    as=$(share_next_free "$app")
    [[ -n "${SHARE_HINT[$app]:-}" ]] && log_info "${SHARE_HINT[$app]}"
    ask as "Mount inside $(share_title "$app") as" "$as"
    [[ " $(share_names "$app") " == *" $as "* || "$as" =~ ^/[A-Za-z0-9._/-]+$ ]] \
        || { log_warn "Use $(share_names "$app" | sed 's/ /, /g') or an absolute path"; return 0; }
    saved=${CFG[${P}_MOUNTS]}
    share_mount_set "$app" "$as" "$src"
    v_shares "$app" "${CFG[${P}_MOUNTS]}" || { CFG[${P}_MOUNTS]=$saved; log_warn "That share can't be used: $src"; return 0; }
    log_ok "Added $src -> $(share_name_path "$app" "$as")"
    if [[ -z "${CFG[${P}_SMB_USER]:-}" ]]; then
        log_info "Now the SMB login (one login for all of $(share_title "$app")'s shares; L changes it later):"
        share_smb_login "$app"
    fi
    if confirm "Test-mount it now (read-only)?" y; then
        share_smb_check "$app" "$(share_name_path "$app" "$as")" || log_warn "Fix the login (L) or the share, then test again (T)."
    fi
}
share_add_local() {
    local app=$1 P path as saved; P=$(share_pfx "$app")
    read -rp "  Folder on this host (absolute path, or ./name inside $(app_dir "$app")): " path || return 0
    path=$(trim "$path")
    [[ "$path" == /* || "$path" == ./* ]] || { log_warn "Use /absolute/path or ./name"; return 0; }
    [[ "$path" == ./* || -d "$path" ]] || log_warn "$path does not exist yet; it is created on apply."
    as=$(share_next_free "$app"); ask as "Mount inside $(share_title "$app") as" "$as"
    saved=${CFG[${P}_MOUNTS]}
    share_mount_set "$app" "$as" "$path"
    v_shares "$app" "${CFG[${P}_MOUNTS]}" || { CFG[${P}_MOUNTS]=$saved; log_warn "Not valid: $as=$path"; return 0; }
    log_ok "Added $path -> $(share_name_path "$app" "$as")"
}
shares_menu() {   # shares_menu APP -- edits CFG[] (the caller saves); returns when done
    local app=$1 P ch i; P=$(share_pfx "$app")
    while :; do
        share_show "$app"
        printf '\n   S) Add an SMB share   H) Add a folder on this host   R) Remove one   L) SMB login\n'
        printf '   T) Test the SMB shares   E) Edit as text   0) Done\n'
        read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            s) share_add_smb "$app" ;;
            h) share_add_local "$app" ;;
            r) read -rp "  Number: " i || continue
               [[ "$i" =~ ^[0-9]+$ ]] && (( i >= 1 )) || { log_warn "No such entry"; continue; }
               share_mount_del "$app" "$i" ;;
            l) share_smb_login "$app" ;;
            t) if share_has_smb "$app"; then share_smb_check "$app" && log_ok "All SMB shares mount"; else log_info "No SMB shares yet."; fi ;;
            e) log_info "NAME=SOURCE;...  NAME: $(share_names "$app" | sed 's/ /, /g') or /path; SOURCE: //server/share[/sub], /host/path or ./folder"
               ask_valid "${P}_MOUNTS" "Folders" "v_shares_$app" ;;
            0|q|"") return 0 ;;
            *) printf '  %sInvalid choice%s\n' "$R" "$NC" ;;
        esac
    done
}
v_shares_filebot() { v_shares filebot "$1"; }
v_shares_netboot() { v_shares netboot "$1"; }
v_shares_audiobooks() { v_shares audiobooks "$1"; }
shares_cli() {   # --filebot-shares / --netboot-shares / --audiobooks-shares: the menu, saved at the end, then optionally applied
    local app=$1
    require_config; is_tty || die "This needs a terminal (or use --$app-add-share)."
    load_secrets
    shares_menu "$app"
    save_config
    app_on "$app" || { log_warn "$(share_title "$app") is off: turn it on in Apps (T) to use these folders."; return 0; }
    confirm "Apply now (restarts $(share_title "$app") with these folders)?" y && stack_apply
    return 0
}
add_share_cli() {   # --<app>-add-share 'AS=//server/share[/sub]'
    local app=$1 as=${2%%=*} src=${2#*=} P; P=$(share_pfx "$1")
    require_config
    [[ "$2" == *=//* ]] || die "Usage: --$app-add-share '$(share_first "$app")=//server/share[/sub]'  (login: --set-secret ${P}_SMB_PASSWORD; user in Apps)"
    share_mount_set "$app" "$as" "$src"
    v_shares "$app" "${CFG[${P}_MOUNTS]}" || die "Not a valid share: $2"
    save_config
    log_ok "$(share_title "$app") share $src -> $(share_name_path "$app" "$as") saved. Apply to use it (--apply)."
}
# FileBot names kept for the menu and the self-test
filebot_mounts()   { share_mounts filebot; }
filebot_has_smb()  { share_has_smb filebot; }
filebot_cifs_opts() { share_cifs_opts filebot "$1"; }
fb_mount_set()  { share_mount_set filebot "$@"; }
fb_mount_del()  { share_mount_del filebot "$@"; }
fb_next_free()  { share_next_free filebot; }
filebot_add_share_cli() { add_share_cli filebot "$1"; }

# Docker doesn't retry a container whose volume failed to mount (e.g. the NAS was still booting). The health run
# starts such an app again in exactly that case -- never after a deliberate stop (no mount error recorded then).
share_recover() {   # share_recover APP CONTAINER
    app_on "$1" || return 0
    local st err
    st=$(docker inspect -f '{{.State.Status}}' "$2" 2>/dev/null) || return 0
    [[ "$st" == running || "$st" == restarting ]] && return 0
    err=$(docker inspect -f '{{.State.Error}}' "$2" 2>/dev/null)
    [[ "${err,,}" == *mount* || "${err,,}" == *cifs* ]] || return 0
    if docker start "$2" >/dev/null 2>&1; then _log_file INFO "health: started $2 after an earlier mount failure"
    else _log_file WARN "health: $2 still can't mount its shares: $err"; fi
}

render_app_filebot() {
    render_header filebot
    local hn cpath kind src vol k v
    hn=$(fqdn "${CFG[FILEBOT_SUBDOMAIN]}"); hn=${hn:-filebot}
    local variant; variant=$(filebot_variant)
    printf '  filebot:\n    image: %s\n    container_name: filebot\n    restart: unless-stopped\n' "$(yaml_str "$(filebot_image)")"
    printf '    hostname: %s\n' "$(yaml_str "$hn")"
    local wp; wp=$(filebot_web_port)
    [[ -n "$wp" ]] && { printf '    ports:\n'; render_port "$wp" "$(filebot_port)"; }
    printf '    environment:\n      TZ: %s\n' "$(yaml_str "${CFG[TIMEZONE]}")"
    case "$variant" in
        jlesage)
            printf '      USER_ID: "%s"\n      GROUP_ID: "%s"\n' "${CFG[FILEBOT_UID]}" "${CFG[FILEBOT_GID]}"
            # HTTPS inside the container lets the login page work without "allow insecure"; the proxy talks TLS to it
            if nopass FILEBOT_WEB_PASSWORD; then printf '      SECURE_CONNECTION: "1"\n      WEB_AUTHENTICATION: "0"\n'
            else
                printf '      SECURE_CONNECTION: "1"\n      WEB_AUTHENTICATION: "1"\n'
                printf '      WEB_AUTHENTICATION_USERNAME: %s\n' "$(yaml_str "${CFG[FILEBOT_WEB_USER]}")"
                printf '      WEB_AUTHENTICATION_PASSWORD: "${FILEBOT_WEB_PASSWORD:?err}"\n'
            fi
            printf '      VNC_LISTENING_PORT: "-1"\n      KEEP_APP_RUNNING: "1"\n      AMC_ENABLED: "0"\n' ;;
        node)
            printf '      PUID: "%s"\n      PGID: "%s"\n' "${CFG[FILEBOT_UID]}" "${CFG[FILEBOT_GID]}"
            if nopass FILEBOT_WEB_PASSWORD; then :     # the image's login is opt-in (FILEBOT_NODE_AUTH=BASIC): leave it out
            else
                printf '      FILEBOT_NODE_AUTH: "BASIC"\n'
                printf '      FILEBOT_NODE_AUTH_USER: %s\n' "$(yaml_str "${CFG[FILEBOT_WEB_USER]}")"
                printf '      FILEBOT_NODE_AUTH_PASS: "${FILEBOT_WEB_PASSWORD:?err}"\n'
            fi ;;
        *)
            printf '      PUID: "%s"\n      PGID: "%s"\n' "${CFG[FILEBOT_UID]}" "${CFG[FILEBOT_GID]}"
            # xpra: XPRA_AUTH=none is the image's documented "no login" (e.g. behind a proxy)
            if nopass FILEBOT_WEB_PASSWORD; then printf '      XPRA_AUTH: "none"\n'
            else printf '      XPRA_AUTH: "password:value=${FILEBOT_WEB_PASSWORD:?err}"\n'; fi ;;
    esac
    while IFS=$'\t' read -r k v; do
        [[ "$k" =~ ^(TZ|USER_ID|GROUP_ID|PUID|PGID|WEB_AUTHENTICATION|WEB_AUTHENTICATION_PASSWORD|FILEBOT_NODE_AUTH|FILEBOT_NODE_AUTH_PASS|XPRA_AUTH)$ ]] && continue
        printf '      %s: %s\n' "$k" "$(yaml_str "$v")"
    done < <(kv_pairs "${CFG[FILEBOT_EXTRA_ENV]}")
    if [[ "$variant" == jlesage ]]; then printf '    volumes:\n      - "./config:/config"\n'
    else printf '    volumes:\n      - "./data:/data"\n'; fi
    render_share_volumes filebot
    render_labels filebot
    render_proxy_net filebot
    render_share_volume_defs filebot
    render_net_footer
}

# ---- netboot.xyz: official ghcr.io/netbootxyz/netbootxyz -- TFTP (PXE), asset web server, web UI on 3000 ------
# NETBOOT_ACCESS: proxy-auth (https://netboot.<domain> behind a login) | proxy (no login) | direct (http://IP:port)
netboot_access() {
    local a=${CFG[NETBOOT_ACCESS]:-proxy-auth}
    [[ "$a" =~ ^(proxy-auth|proxy|direct)$ ]] || a=proxy-auth
    # no proxy on this host, or no domain (so no proxy name): the web UI can only be direct
    [[ "$(dash_mode)" == none || -z "$(fqdn "${CFG[NETBOOT_SUBDOMAIN]}")" ]] && a=direct
    printf '%s' "$a"
}
netboot_web_port() {   # direct web UI port ("" = none); direct access always has one
    local p=${CFG[NETBOOT_WEB_PORT]:-}
    if [[ -z "$p" && "$(netboot_access)" == direct ]]; then
        p=3000   # MeshCentral's agent port defaults to 3000 too
        app_on meshcentral && [[ "${CFG[MESHCENTRAL_PORT]}" == 3000 ]] && p=3001
    fi
    printf '%s' "$p"
}
NETBOOT_HTPASSWD="netboot.htpasswd"   # in $DEPLOY_DIR/nginx (mounted at /etc/nginx/conf.d)
render_app_netboot() {
    render_header netboot
    local hn k v p
    hn=$(fqdn "${CFG[NETBOOT_SUBDOMAIN]}"); hn=${hn:-netbootxyz}
    printf '  netbootxyz:\n    image: %s\n    container_name: netbootxyz\n    restart: unless-stopped\n' "$(yaml_str "${CFG[NETBOOT_IMAGE]}")"
    printf '    hostname: %s\n' "$(yaml_str "$hn")"
    printf '    ports:\n'
    render_port "${CFG[NETBOOT_TFTP_PORT]:-69}" "69/udp"
    render_port "${CFG[NETBOOT_ASSETS_PORT]}" 80
    p=$(netboot_web_port); render_port "$p" 3000
    printf '    environment:\n      TZ: %s\n' "$(yaml_str "${CFG[TIMEZONE]}")"
    printf '      PUID: "%s"\n      PGID: "%s"\n' "${CFG[NETBOOT_UID]}" "${CFG[NETBOOT_GID]}"
    # all TFTP traffic on port 69: no ephemeral data ports to publish through Docker's NAT
    printf '      TFTPD_OPTS: "--tftp-single-port"\n'
    [[ -n "${CFG[NETBOOT_MENU_VERSION]}" ]] && printf '      MENU_VERSION: %s\n' "$(yaml_str "${CFG[NETBOOT_MENU_VERSION]}")"
    while IFS=$'\t' read -r k v; do
        [[ "$k" =~ ^(TZ|PUID|PGID|TFTPD_OPTS)$ ]] && continue
        printf '      %s: %s\n' "$k" "$(yaml_str "$v")"
    done < <(kv_pairs "${CFG[NETBOOT_EXTRA_ENV]}")
    printf '    volumes:\n      - "./config:/config"\n'
    render_share_volumes netboot
    render_labels netboot
    render_proxy_net netboot
    render_share_volume_defs netboot
    render_net_footer
}
netboot_htpasswd_line() {   # "user:$apr1$..." for nginx basic auth (password from the vault)
    printf '%s:%s\n' "${CFG[NETBOOT_WEB_USER]:-admin}" "$(openssl passwd -apr1 -stdin <<<"${SECRETS[NETBOOT_WEB_PASSWORD]:-}")"
}
netboot_htpasswd_write() {   # only rewritten when user or password change (the hash has a random salt)
    local f="$DEPLOY_DIR/nginx/$NETBOOT_HTPASSWD" fp
    if ! { app_on netboot && [[ "$(netboot_access)" == proxy-auth ]]; }; then [[ -f "$f" ]] && run rm -f "$f"; return 0; fi
    secret_is_set NETBOOT_WEB_PASSWORD || return 0
    fp=$(printf '%s\n%s' "${CFG[NETBOOT_WEB_USER]}" "${SECRETS[NETBOOT_WEB_PASSWORD]}" | sha256sum | cut -c1-16)
    [[ -s "$f" && "$(state_get netboot_htpasswd)" == "$fp" ]] && return 0
    netboot_htpasswd_line | write_file "$f" 644 root:root
    (( DRY_RUN )) || state_set netboot_htpasswd "$fp"
}
netboot_dhcp_help() {
    local ip; ip=$(eff_host)
    log_info "netboot.xyz: point your DHCP server's network boot at this host:"
    log_info "  next-server / TFTP server: $ip   boot file: BIOS netboot.xyz.kpxe, UEFI netboot.xyz.efi (ARM64: netboot.xyz-arm64.efi)"
    log_info "  OPNsense: Services -> ISC DHCPv4 -> [LAN] -> Network booting (or Kea / Dnsmasq: the same two values)."
    [[ -n "${CFG[NETBOOT_ASSETS_PORT]}" ]] && log_info "  Local assets: in the web UI, set live_endpoint to http://$ip:${CFG[NETBOOT_ASSETS_PORT]} (Menus -> boot.cfg)."
}

# ---- Audiobooks: audiobook-tagger's web UI ('serve'), image built here from audiobook-tagger.py -------------------
# Source: netgeek1/scripts at AUDIOBOOKS_REF (default AUDIOBOOKS_REF_DEFAULT), or a local file (AUDIOBOOKS_SOURCE).
# The image tag is a hash of the Dockerfile + script, so a new ref or a changed local copy builds a new image on apply.
readonly AUDIOBOOKS_PORT=8585
readonly AUDIOBOOKS_IMAGE_REPO="dd-audiobooks"
audiobooks_ref() { printf '%s' "${CFG[AUDIOBOOKS_REF]:-$AUDIOBOOKS_REF_DEFAULT}"; }
audiobooks_url() { printf '%s' "${DD_AUDIOBOOKS_URL:-https://raw.githubusercontent.com/$AUDIOBOOKS_REPO/$1/$AUDIOBOOKS_SRC_PATH}"; }
audiobooks_web_port() {   # AUDIOBOOKS_WEB_PORT, or 8585 when there is no proxy name to reach it by
    local p=${CFG[AUDIOBOOKS_WEB_PORT]:-}
    [[ -z "$p" ]] && ! proxy_name_ok "${CFG[AUDIOBOOKS_SUBDOMAIN]}" && p=$AUDIOBOOKS_PORT
    printf '%s' "$p"
}
audiobooks_roots() {   # container paths of the mounted folders, ':'-separated -> the web UI's libraries
    share_mounts audiobooks 2>/dev/null | cut -f1 | paste -sd: -
}
audiobooks_dockerfile() {
    cat <<'DOCKERFILE'
# Managed by docker-dashboard -- regenerated on every apply.
FROM python:3.12-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 ABT_CONFIG_DIR=/config ABT_PORT=8585 HOME=/config
# ffmpeg: 'convert' (2.1.0+) remuxes .mp4 audiobooks that carry a video track into .m4b
RUN apt-get update && apt-get install -y --no-install-recommends ffmpeg && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir mutagen certifi rapidfuzz PyYAML Pillow
COPY audiobook-tagger.py /app/audiobook-tagger.py
RUN python -m py_compile /app/audiobook-tagger.py
EXPOSE 8585
HEALTHCHECK --interval=60s --timeout=5s --start-period=20s \
    CMD python -c "import urllib.request,sys; urllib.request.urlopen('http://127.0.0.1:8585/healthz', timeout=4)" || exit 1
ENTRYPOINT ["python", "/app/audiobook-tagger.py"]
CMD ["serve"]
DOCKERFILE
}
audiobooks_check_source() {   # audiobooks_check_source FILE -- a Python audiobook-tagger.py that has 'serve'
    local f=$1 v
    [[ "$(head -c 2 "$f" 2>/dev/null)" == "#!" ]] && grep -q '^__version__ = ' "$f" && grep -q '^def do_serve' "$f" || {
        log_error "Audiobooks: $f is not an audiobook-tagger.py with the web UI (2.0.0 or later)."; return 1; }
    v=$(sed -n 's/^__version__ = "\(.*\)"/\1/p' "$f" | head -1)
    printf '%s' "$v"
}
audiobooks_fetch() {   # audiobooks_fetch BUILD_DIR -- put audiobook-tagger.py there (only when the source changed)
    local d=$1 src=${CFG[AUDIOBOOKS_SOURCE]:-} ref t v
    if [[ -n "$src" ]]; then
        [[ -f "$src" ]] || { log_error "Audiobooks: AUDIOBOOKS_SOURCE $src does not exist."; return 1; }
        v=$(audiobooks_check_source "$src") || return 1
        run install -m 644 "$src" "$d/audiobook-tagger.py"
        (( DRY_RUN )) || printf 'local:%s\n' "$src" >"$d/.source"
        log_ok "Audiobooks: audiobook-tagger.py $v from $src"
        return 0
    fi
    ref=$(audiobooks_ref)
    if [[ -z "$ref" ]]; then
        log_error "Audiobooks: no source pinned. Set AUDIOBOOKS_REF (a commit of $AUDIOBOOKS_REPO with audiobook-tagger.py"
        log_error "  2.0.0+) or AUDIOBOOKS_SOURCE (a local audiobook-tagger.py) in Apps -> Audiobooks."
        return 1
    fi
    [[ -s "$d/audiobook-tagger.py" && "$(cat "$d/.source" 2>/dev/null)" == "ref:$ref" ]] && return 0
    if (( DRY_RUN )); then run curl -fsSL "$(audiobooks_url "$ref")"; return 0; fi
    log_info "Downloading audiobook-tagger.py ($AUDIOBOOKS_REPO @ ${ref:0:7})"
    t=$(mktemp)
    if ! curl -fsSL --retry 2 -o "$t" "$(audiobooks_url "$ref")"; then
        rm -f "$t"; log_error "Audiobooks: could not download $(audiobooks_url "$ref") (github.com reachable? ref pushed?)"; return 1
    fi
    v=$(audiobooks_check_source "$t") || { rm -f "$t"; return 1; }
    install -m 644 "$t" "$d/audiobook-tagger.py"; rm -f "$t"
    printf 'ref:%s\n' "$ref" >"$d/.source"
    log_ok "Audiobooks: audiobook-tagger.py $v @ ${ref:0:7}"
}
audiobooks_auth_check() {   # no login needs a script that can run without one (2.3.0+)
    local f=$1 v
    nopass AUDIOBOOKS_WEB_PASSWORD || return 0
    [[ -f "$f" ]] || return 0                   # dry run: nothing downloaded to check
    v=$(sed -n 's/^__version__ = "\(.*\)"/\1/p' "$f" | head -1)
    if [[ "$(printf '%s\n' 2.3.0 "$v" | sort -V | head -1)" != 2.3.0 ]]; then
        log_error "Audiobooks: AUDIOBOOKS_NO_PASSWORD=yes needs audiobook-tagger 2.3.0 or later; this source is $v."
        log_error "  Pin a newer commit (AUDIOBOOKS_REF), or set a password: --set-secret AUDIOBOOKS_WEB_PASSWORD"
        return 1
    fi
}
audiobooks_image() {   # dd-audiobooks:<hash of Dockerfile + script>
    local f; f="$(app_dir audiobooks)/build/audiobook-tagger.py"
    if [[ -s "$f" ]]; then printf '%s:%s' "$AUDIOBOOKS_IMAGE_REPO" "$({ audiobooks_dockerfile; cat "$f"; } | sha256sum | cut -c1-12)"
    else printf '%s:latest' "$AUDIOBOOKS_IMAGE_REPO"; fi
}
audiobooks_prune_images() {   # drop images of earlier builds (other tags of dd-audiobooks)
    local keep tag; keep=$(audiobooks_image); keep=${keep#*:}
    for tag in $(docker images "$AUDIOBOOKS_IMAGE_REPO" --format '{{.Tag}}' 2>/dev/null); do
        [[ "$tag" == "$keep" ]] || docker rmi "$AUDIOBOOKS_IMAGE_REPO:$tag" >/dev/null 2>&1 || true
    done
    return 0
}
render_app_audiobooks() {
    render_header audiobooks
    local hn k v wp roots
    hn=$(fqdn "${CFG[AUDIOBOOKS_SUBDOMAIN]}"); hn=${hn:-audiobooks}
    printf '  audiobooks:\n    build: ./build\n    image: %s\n    container_name: audiobooks\n    restart: unless-stopped\n' \
        "$(yaml_str "$(audiobooks_image)")"
    printf '    hostname: %s\n' "$(yaml_str "$hn")"
    # runs as the library owner: no root, no SYS_ADMIN -- Docker mounts the SMB shares, not the container
    printf '    user: "%s:%s"\n' "${CFG[AUDIOBOOKS_UID]}" "${CFG[AUDIOBOOKS_GID]}"
    wp=$(audiobooks_web_port)
    [[ -n "$wp" ]] && { printf '    ports:\n'; render_port "$wp" "$AUDIOBOOKS_PORT"; }
    printf '    environment:\n      TZ: %s\n' "$(yaml_str "${CFG[TIMEZONE]}")"
    printf '      ABT_CONFIG_DIR: "/config"\n      ABT_PORT: "%s"\n' "$AUDIOBOOKS_PORT"
    if nopass AUDIOBOOKS_WEB_PASSWORD; then printf '      ABT_WEB_AUTH: "off"\n'      # needs audiobook-tagger 2.3.0+
    else printf '      ABT_WEB_PASSWORD: "${AUDIOBOOKS_WEB_PASSWORD:?err}"\n'; fi
    roots=$(audiobooks_roots || true); [[ -n "$roots" ]] && printf '      ABT_LIBRARY_ROOTS: %s\n' "$(yaml_str "$roots")"
    while IFS=$'\t' read -r k v; do
        [[ "$k" =~ ^(TZ|ABT_CONFIG_DIR|ABT_PORT|ABT_WEB_PASSWORD|ABT_WEB_AUTH|ABT_LIBRARY_ROOTS)$ ]] && continue
        printf '      %s: %s\n' "$k" "$(yaml_str "$v")"
    done < <(kv_pairs "${CFG[AUDIOBOOKS_EXTRA_ENV]}")
    printf '    volumes:\n      - "./config:/config"\n'
    render_share_volumes audiobooks
    render_labels audiobooks
    render_proxy_net audiobooks
    render_share_volume_defs audiobooks
    render_net_footer
}

# GVM uses Greenbone's own compose.yaml; this override only re-wires its nginx
render_app_gvm_override() {
    printf '# Managed by %s v%s -- applied on top of Greenbone'"'"'s compose.yaml\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf 'services:\n  nginx:\n    ports: !reset []\n'
    printf '    labels:\n      dev.docker-dashboard.app: "gvm"\n'
    render_proxy_net gvm-web
    render_net_footer
}

# compose_app APP ARGS...  -- project-scoped; secrets exported only into this subshell
compose_app() {
    local app=$1; shift
    (
        cd "$(app_dir "$app")" || exit 1
        local k
        for k in "${SECRET_KEYS[@]}"; do export "$k=${SECRETS[$k]:-}"; done
        # cifs mount options are comma-separated; a comma inside the password is written as ",,"
        local a v
        for a in "${SHARE_APPS[@]}"; do k="$(share_pfx "$a")_SMB_PASSWORD"; v=${!k:-}; export "$k=${v//,/,,}"; done
        if [[ "$app" == gvm ]]; then
            dcompose -p "$(app_project gvm)" -f compose.yaml -f compose.override.yaml "$@"
        else
            dcompose -p "$(app_project "$app")" -f compose.yaml "$@"
        fi
    )
}

https_port_suffix() { [[ "${CFG[HTTPS_PORT]}" == 443 ]] || printf ':%s' "${CFG[HTTPS_PORT]}"; }

# ---- first-run configs (never overwrite existing / imported files) ----------
write_default_prometheus_yml() {
    cat <<'YML'
---
global:
  scrape_interval: 15s
  evaluation_interval: 15s
  scrape_timeout: 10s
  external_labels:
    monitor: 'Alertmanager'

rule_files:
  - 'alert.rules'

scrape_configs:
  - job_name: 'prometheus'
    scrape_interval: 5s
    static_configs:
      - targets: ['localhost:9090']

  - job_name: 'speedtest'
    metrics_path: /metrics
    scrape_interval: 60m
    scrape_timeout: 60s  # running speedtest needs time to complete
    static_configs:
      - targets: ['speedtest:9798']

  - job_name: 'ping'
    metrics_path: /probe
    scrape_interval: 5s
    params:
      module: [http_2xx]  # Look for a HTTP 200 response.
    file_sd_configs:
      - files:
          - pinghosts.yaml
    relabel_configs:
      - source_labels: [__address__]
        regex: '(.*);(.*)'  # first is the url, thus unique for instance
        target_label: instance
        replacement: $1
      - source_labels: [__address__]
        regex: '(.*);(.*)'  # second is humanname to use in charts
        target_label: humanname
        replacement: $2
      - source_labels: [instance]
        target_label: __param_target
      - target_label: __address__
        replacement: ping:9115  # The blackbox exporter's real hostname:port.

  - job_name: 'nodeexp'
    static_configs:
      - targets: ['nodeexp:9100']
YML
}

fetch_internet_pi() {   # fetch_internet_pi DEST -> internet-monitoring/ from upstream at the pinned commit
    local dest=$1 t
    t=$(mktemp -d)
    log_info "Downloading internet-monitoring defaults (geerlingguy/internet-pi @ ${INTERNET_PI_REF:0:7})"
    if ! curl -fsSL --retry 2 -o "$t/ip.tgz" "${DD_INTERNET_PI_URL:-https://codeload.github.com/geerlingguy/internet-pi/tar.gz/$INTERNET_PI_REF}"; then
        rm -rf "$t"; return 1
    fi
    tar -xzf "$t/ip.tgz" -C "$t" || { rm -rf "$t"; return 1; }
    cp -a "$t"/internet-pi-*/internet-monitoring/. "$dest/"
    rm -rf "$t"
}

app_prepare() {   # app_prepare APP -- folders, ownership, first-run config
    local app=$1 d
    d=$(app_dir "$app")
    run mkdir -p "$d"
    case "$app" in
        pihole)
            run mkdir -p "$d/etc-pihole"
            # v3.0-3.1 tried Pi-hole's own HTTPS; that is gone again, so drop its certificate copy
            [[ -f "$d/etc-pihole/dd-tls.pem" ]] && run rm -f "$d/etc-pihole/dd-tls.pem" ;;
        portainer)
            run mkdir -p "$d/data" ;;
        monitoring)
            if [[ ! -f "$d/prometheus/prometheus.yml" ]]; then
                if (( DRY_RUN )); then run fetch_internet_pi "$d"
                else
                    fetch_internet_pi "$d" || die "Could not download internet-monitoring defaults (github.com reachable?)."
                    rm -f "$d/README.md" "$d/docker-compose.yml"
                    write_default_prometheus_yml >"$d/prometheus/prometheus.yml"
                    printf -- '- targets:\n    - http://www.google.com/;google.com\n    - https://github.com/;github.com\n    - https://www.apple.com/;apple.com\n' >"$d/prometheus/pinghosts.yaml"
                    log_ok "Monitoring defaults written (edit $d/prometheus/pinghosts.yaml for ping targets)"
                fi
            fi
            run mkdir -p "$d/data/grafana" "$d/data/prometheus" "$d/blackbox/config" "$d/grafana/provisioning"
            if (( ! DRY_RUN )); then
                [[ "$(stat -c %u "$d/data/grafana")" == 472 ]] || chown -R 472:472 "$d/data/grafana"
                [[ "$(stat -c %u "$d/data/prometheus")" == 65534 ]] || chown -R 65534:65534 "$d/data/prometheus"
            fi ;;
        guacamole)
            run mkdir -p "$d/init" "$d/data/postgres" "$d/drive" "$d/record" "$d/.restore"
            if [[ ! -f "$d/data/postgres/PG_VERSION" && ! -f "$d/init/initdb.sql" && ! -f "$d/.restore/guacamole.dump" ]]; then
                if (( DRY_RUN )); then run docker run --rm "${CFG[GUACAMOLE_IMAGE]}" /opt/guacamole/bin/initdb.sh --postgresql
                else
                    docker run --rm "${CFG[GUACAMOLE_IMAGE]}" /opt/guacamole/bin/initdb.sh --postgresql >"$d/init/initdb.sql.tmp" \
                        && [[ -s "$d/init/initdb.sql.tmp" ]] && mv "$d/init/initdb.sql.tmp" "$d/init/initdb.sql" \
                        || { rm -f "$d/init/initdb.sql.tmp"; die "Could not generate the Guacamole database schema."; }
                    log_ok "Guacamole schema prepared (first login: guacadmin / guacadmin -- change it)"
                fi
            fi ;;
        meshcentral)
            run mkdir -p "$d/data" "$d/files" "$d/backups" "$d/web"
            if [[ ! -f "$d/data/config.json" ]] && (( ! DRY_RUN )); then
                local host; host=$(fqdn "${CFG[MESHCENTRAL_SUBDOMAIN]}"); host=${host:-$(eff_host)}
                cat >"$d/data/config.json" <<JSON
{
  "settings": {
    "cert": "$host",
    "port": 443,
    "aliasPort": ${CFG[MESHCENTRAL_PORT]:-443},
    "redirPort": 0,
    "selfUpdate": false,
    "WebRTC": false
  },
  "domains": {
    "": {
      "title": "MeshCentral",
      "NewAccounts": true
    }
  }
}
JSON
                log_ok "MeshCentral config.json written (agents connect to $host:${CFG[MESHCENTRAL_PORT]:-443}). Create your admin account first, then set NewAccounts to false."
            fi ;;
        filebot)
            share_mounts filebot >/dev/null || die "FILEBOT_MOUNTS is not valid: ${CFG[FILEBOT_MOUNTS]} (Apps -> FileBot)"
            local dd; dd=$(filebot_datadir)
            run mkdir -p "$d/$dd"
            share_prepare_local filebot
            (( DRY_RUN )) || chown -R "${CFG[FILEBOT_UID]}:${CFG[FILEBOT_GID]}" "$d/$dd" 2>/dev/null || true
            share_smb_check filebot || return 1
            if [[ "$dd" == config ]]; then
                ls "$d"/config/*.psm >/dev/null 2>&1 || log_info "FileBot license: put your .psm file in $d/config/, then restart FileBot."
            elif [[ ! -s "$d/data/filebot/license.txt" ]]; then
                log_info "FileBot license: copy your .psm to $d/data/filebot/license.txt (owner ${CFG[FILEBOT_UID]}), or use the GUI's license button."
            fi ;;
        netboot)
            share_mounts netboot >/dev/null || die "NETBOOT_MOUNTS is not valid: ${CFG[NETBOOT_MOUNTS]} (Apps -> netboot.xyz)"
            run mkdir -p "$d/config"
            (( DRY_RUN )) || chown "${CFG[NETBOOT_UID]}:${CFG[NETBOOT_GID]}" "$d/config" 2>/dev/null || true
            share_prepare_local netboot
            share_smb_check netboot || return 1
            [[ "${CFG[NETBOOT_TFTP_PORT]:-69}" == 69 ]] || log_warn "netboot.xyz: TFTP on port ${CFG[NETBOOT_TFTP_PORT]}; PXE clients only ask port 69."
            if [[ "$(netboot_access)" == proxy-auth && -n "${CFG[NETBOOT_WEB_PORT]}" ]]; then
                log_warn "netboot.xyz: the direct web port ${CFG[NETBOOT_WEB_PORT]} has no login; only the proxy name is protected."
            fi
            [[ -f "$d/config/menus/boot.cfg" ]] || netboot_dhcp_help ;;
        audiobooks)
            share_mounts audiobooks >/dev/null || die "AUDIOBOOKS_MOUNTS is not valid: ${CFG[AUDIOBOOKS_MOUNTS]} (Apps -> Audiobooks)"
            run mkdir -p "$d/config" "$d/build"
            (( DRY_RUN )) || chown -R "${CFG[AUDIOBOOKS_UID]}:${CFG[AUDIOBOOKS_GID]}" "$d/config" 2>/dev/null || true
            share_prepare_local audiobooks
            share_smb_check audiobooks || return 1
            audiobooks_fetch "$d/build" || return 1
            audiobooks_auth_check "$d/build/audiobook-tagger.py" || return 1
            audiobooks_dockerfile | write_file "$d/build/Dockerfile" 644 root:root ;;
        gvm)
            if [[ ! -f "$d/compose.yaml" ]]; then
                if (( DRY_RUN )); then run curl -fsSL "${CFG[GVM_COMPOSE_URL]}"
                else
                    curl -fsSL --retry 2 -o "$d/compose.yaml.tmp" "${CFG[GVM_COMPOSE_URL]}" && mv "$d/compose.yaml.tmp" "$d/compose.yaml" \
                        || { rm -f "$d/compose.yaml.tmp"; die "Could not download Greenbone compose file from ${CFG[GVM_COMPOSE_URL]}"; }
                    log_ok "Greenbone compose.yaml downloaded"
                fi
            fi ;;
    esac
    return 0
}

write_app_compose() {   # write_app_compose APP
    local app=$1 d; d=$(app_dir "$app")
    case "$app" in
        gvm) write_file "$d/compose.override.yaml" 644 root:root < <(render_app_gvm_override) ;;
        *)   write_file "$d/compose.yaml" 644 root:root < <("render_app_$app") ;;
    esac
}

ensure_proxy_net() {
    docker network inspect "$PROXY_NET" >/dev/null 2>&1 && return 0
    run docker network create "$PROXY_NET" >/dev/null
    log_ok "Created docker network $PROXY_NET"
}

# ---- Guacamole: restore an imported dump, apply schema upgrades --------------
guac_psql() { docker exec -i guacamole-postgres psql -v ON_ERROR_STOP=1 -U "${CFG[GUAC_DB_USER]}" -d "${CFG[GUAC_DB_NAME]}" "$@"; }

wait_guac_db() {
    # Ask over TCP, not the socket: on first start the postgres entrypoint runs a temporary socket-only server
    # while it executes docker-entrypoint-initdb.d, and a socket check reports "ready" in the middle of that.
    local i
    for (( i = 0; i < 90; i++ )); do
        docker exec guacamole-postgres pg_isready -q -h 127.0.0.1 -U "${CFG[GUAC_DB_USER]}" -d "${CFG[GUAC_DB_NAME]}" >/dev/null 2>&1 && return 0
        sleep 2
    done
    return 1
}

# guac_db_pristine -> true when the database holds nothing worth keeping: no connections, no connection groups,
# and no users other than the stock guacadmin (what a fresh schema or a half-finished restore leaves)
guac_db_pristine() {
    local tbl where c total=0
    for tbl in guacamole_connection guacamole_connection_group "guacamole_entity|type = 'USER' AND name <> 'guacadmin'"; do
        where=""; [[ "$tbl" == *"|"* ]] && { where=" WHERE ${tbl#*|}"; tbl=${tbl%%|*}; }
        c=$(guac_psql -tAc "SELECT to_regclass('public.$tbl') IS NOT NULL" </dev/null 2>/dev/null || echo error)
        [[ "$c" == f ]] && continue                     # table not there (empty or half-restored database)
        c=$(guac_psql -tAc "SELECT count(*) FROM $tbl$where" </dev/null 2>/dev/null || echo error)
        [[ "$c" =~ ^[0-9]+$ ]] || return 1              # can't tell: treat as data worth keeping
        total=$((total + c))
    done
    (( total == 0 ))
}

guac_db_reset() {   # drop everything in the guacamole database (schema public), keeping the database and role
    guac_psql -q </dev/null -c "SET client_min_messages = warning; DROP SCHEMA public CASCADE; CREATE SCHEMA public AUTHORIZATION \"${CFG[GUAC_DB_USER]}\";" >/dev/null
}

# image_version_ge IMAGE MAJOR.MINOR -> true if the tag is >= or not a version (latest, stable...)
image_version_ge() {
    local tag=${1##*:} want=$2
    [[ "$1" == *:* ]] || tag=latest
    [[ "$tag" =~ ^([0-9]+)\.([0-9]+) ]] || return 0
    local a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]}
    local wa=${want%%.*} wb=${want#*.}
    (( a > wa || (a == wa && b >= wb) ))
}

guac_db_prepare() {   # run before the rest of the guacamole project starts
    local d dump n
    d=$(app_dir guacamole); dump="$d/.restore/guacamole.dump"
    (( DRY_RUN )) && { [[ -f "$dump" ]] && run pg_restore "$dump"; return 0; }
    # A pending dump replaces the stock schema: an initdb.sql (generated earlier, or carried over from the old host)
    # would otherwise be run by postgres on first start and collide with the restore.
    if [[ -f "$dump" && ! -f "$d/data/postgres/PG_VERSION" && -f "$d/init/initdb.sql" ]]; then
        mv -f "$d/init/initdb.sql" "$d/.restore/initdb.sql.not-used"
        log_info "Set aside init/initdb.sql: the imported database replaces it"
    fi
    compose_app guacamole up -d postgres >/dev/null 2>&1 || compose_app guacamole up -d postgres
    wait_guac_db || die "Guacamole PostgreSQL did not become ready (docker logs guacamole-postgres)."
    n=$(guac_psql -tAc "SELECT count(*) FROM information_schema.tables WHERE table_name = 'guacamole_user'" </dev/null 2>/dev/null || echo 0)
    if [[ -f "$dump" ]]; then
        local restore=1
        if ! guac_db_pristine; then
            log_warn "Guacamole database already has connections or users; imported dump NOT restored (kept at $dump)."
            restore=0
        elif guac_psql -tAc "SELECT count(*) FROM pg_type t JOIN pg_namespace s ON s.oid = t.typnamespace WHERE s.nspname = 'public' AND t.typname LIKE 'guacamole_%'" </dev/null 2>/dev/null | grep -qv '^0$'; then
            log_info "Clearing the stock/partial Guacamole schema (no connections or users in it) before the restore"
            guac_db_reset || die "Could not clear the Guacamole database before the restore."
        fi
        if (( restore )); then
            log_info "Restoring imported Guacamole database ($(du -h "$dump" | cut -f1))"
            # one transaction: a failure leaves the database empty, so the next run can simply try again
            docker exec -i guacamole-postgres pg_restore -U "${CFG[GUAC_DB_USER]}" -d "${CFG[GUAC_DB_NAME]}" \
                --no-owner --role="${CFG[GUAC_DB_USER]}" --exit-on-error --single-transaction <"$dump" \
                || die "pg_restore failed; the dump is kept at $dump"
            mv "$dump" "$d/.restore/restored-$(date +%F_%H%M%S).dump"
            log_ok "Guacamole database restored"
            n=1
        fi
    fi
    if [[ "$n" != 0 ]] && image_version_ge "${CFG[GUACAMOLE_IMAGE]}" 1.6; then
        local has
        has=$(guac_psql -tAc "SELECT count(*) FROM pg_enum e JOIN pg_type t ON t.oid = e.enumtypid WHERE t.typname = 'guacamole_system_permission_type' AND e.enumlabel = 'AUDIT'" </dev/null 2>/dev/null || echo error)
        if [[ "$has" == 0 ]]; then
            log_info "Upgrading Guacamole schema for 1.6 (upgrade-pre-1.6.0.sql)"
            guac_psql -c "ALTER TYPE guacamole_system_permission_type ADD VALUE 'AUDIT' BEFORE 'ADMINISTER';" </dev/null >/dev/null \
                || die "Guacamole schema upgrade failed."
            log_ok "Guacamole schema upgraded"
        fi
    fi
    return 0
}

# ---- Pi-hole local DNS for our names ----------------------------------------
render_dns_hosts() {   # "IP name" lines for the dashboard and every endpoint with a subdomain
    local ip key title sub _rest name
    ip=$(eff_host)
    [[ -n "${CFG[DOMAIN]}" ]] || return 0
    name=$(fqdn "${CFG[DASH_SUBDOMAIN]}"); [[ -n "$name" ]] && printf '%s %s\n' "$ip" "$name"
    while IFS='|' read -r key title sub _rest; do
        name=$(fqdn "$sub"); [[ -n "$name" ]] && printf '%s %s\n' "$ip" "$name"
    done < <(all_endpoints)
    return 0
}

write_pihole_dns() {
    app_on pihole && [[ "${CFG[PIHOLE_LOCAL_DNS]}" == yes && -n "${CFG[DOMAIN]}" ]] || return 0
    local f; f="$(app_dir pihole)/etc-pihole/hosts/docker-dashboard.list"
    run mkdir -p "$(dirname "$f")"
    { printf '# Managed by %s -- names served by the dashboard proxy\n' "$SCRIPT_NAME"; proxy_on && render_dns_hosts; } | write_file "$f" 644 root:root
    return 0
}

dns_records() {
    ensure_config; detect_network
    [[ -n "${CFG[DOMAIN]}" ]] || { log_warn "No domain set (Settings -> Page); links use ports instead."; return 0; }
    log_step "DNS records for the dashboard proxy (all point at $(eff_host))"
    render_dns_hosts | awk '{printf "  %-40s A  %s\n", $2, $1}'
    if app_on pihole && [[ "${CFG[PIHOLE_LOCAL_DNS]}" == yes ]]; then
        log_info "Pi-hole answers these itself (etc-pihole/hosts/docker-dashboard.list)."
    fi
    log_info "If clients use another DNS server for ${CFG[DOMAIN]}, add them there. Windows DNS (PowerShell on the DNS server):"
    render_dns_hosts | while read -r ip name; do
        printf '    Add-DnsServerResourceRecordA -ZoneName "%s" -Name "%s" -IPv4Address "%s"\n' "${CFG[DOMAIN]}" "${name%."${CFG[DOMAIN]}"}" "$ip"
    done
    return 0
}

# ---- Changing the host's IP address -----------------------------------------
# ip_replace OLD NEW  (stdin -> stdout): whole addresses only, so .19 never matches inside .190
ip_replace() {
    local o=${1//./\\.}
    sed -E "s/(^|[^0-9.])$o([^0-9.]|$)/\1$2\2/g; s/(^|[^0-9.])$o([^0-9.]|$)/\1$2\2/g"
}

change_host_ip() {   # --change-ip NEW_IP
    require_config; detect_network
    local new=$1 old f n=0
    valid_ipv4 "$new" || die "Usage: --change-ip NEW_IP (an IPv4 address)."
    old=$(eff_host)
    log_step "Change the host address: $old -> $new"
    if [[ "$old" == "$new" ]]; then log_info "The names already point at $new."; return 0; fi
    log_info "This points every name, link and the Pi-hole records at $new, then applies."
    log_info "It does NOT change the network settings of this machine (see the checklist at the end)."
    confirm "Continue?" y || return 0
    # links that were written with the old address (custom links, custom apps' direct links/upstreams)
    local -a files=("$SERVICES_FILE")
    for f in $(custom_names); do files+=("$(custom_dir "$f")/app.conf"); done
    for f in "${files[@]}"; do
        [[ -f "$f" ]] && grep -q -- "$old" "$f" || continue
        WROTE=0   # not in a pipeline: write_file must run in this shell to report WROTE
        write_file "$f" "$(stat -c %a "$f")" "$(stat -c %U:%G "$f")" < <(ip_replace "$old" "$new" <"$f")
        (( WROTE )) && { log_ok "Updated $f"; n=$((n + 1)); }
        WROTE=0
    done
    (( n )) || log_info "No saved links contained $old."
    CFG[HOST_ADDR]=$new; save_config
    local apply_rc=0; stack_apply || apply_rc=1
    # files we don't own: report, never edit
    local -a others=()
    while IFS= read -r f; do others+=("$f"); done < <(
        find "$STACKS_DIR" -maxdepth 4 \( -name data -o -name .restore -o -name custom \) -prune -o \
             -type f -size -1M \( -name '*.y*ml' -o -name '*.json' -o -name '*.conf' -o -name '*.toml' -o -name '*.env' -o -name '.env' \) \
             -print0 2>/dev/null | xargs -0 -r grep -lsF -- "$old" 2>/dev/null || true)
    log_step "Checklist for the move to $new"
    if [[ "$DET_IP" != "$new" ]]; then
        log_info "1. Change this machine's address ($DET_IFACE is $DET_IP now). Debian: /etc/network/interfaces"
        log_info "   (address $new/...), then reboot from the console, or set a DHCP reservation for its MAC."
    else
        log_info "1. This machine already has $new."
    fi
    log_info "2. Clients using Pi-hole: change the DNS server handed out by DHCP (and any static clients) to $new."
    log_info "3. DNS records elsewhere (e.g. Active Directory): see --dns-records for the new A records."
    log_info "4. Anything that connects here by IP: firewall rules/aliases, the OPNsense cert deployer (DOCKER_IP, known_hosts)."
    if (( ${#others[@]} )); then
        log_warn "These app files still mention $old (check them; not changed automatically):"
        printf '    %s\n' "${others[@]}"
    fi
    return $apply_rc
}

# -----------------------------------------------------------------------------
# CUSTOM APPS: $STACKS_DIR/custom/<name>/{compose.yaml|docker-compose.yml} + app.conf
# Your compose file is never modified: after each start the script attaches the app's
# container to the proxy network under the alias dd-c-<name>.
# -----------------------------------------------------------------------------
CUSTOM_KEYS=( TITLE ENABLED KIND MANAGED PROJECT CONTAINER SUBDOMAIN SERVICE PORT TLS FLAGS UPSTREAM_URL HOST_HEADER FALLBACK_URL DESCRIPTION )
declare -A CA=()

custom_root()     { printf '%s/custom' "$STACKS_DIR"; }
custom_dir()      { printf '%s/custom/%s' "$STACKS_DIR" "$1"; }
# custom_conf_get NAME KEY -- one value from app.conf without touching CA[]
custom_conf_get() {
    local f; f="$(custom_dir "$1")/app.conf"
    [[ -f "$f" ]] || return 0
    conf_unquote "$(sed -n "s/^$2=//p" "$f" | head -n1)"
}
custom_project()  { local p; p=$(custom_conf_get "$1" PROJECT); printf '%s' "${p:-${APP_PREFIX}c-$1}"; }
custom_managed()  { [[ "$(custom_conf_get "$1" MANAGED)" != no ]]; }
custom_is_site()  { [[ "$(custom_conf_get "$1" KIND)" == site ]]; }   # another machine, proxied by URL; no container here
ca_is_site()      { [[ "${CA[KIND]:-app}" == site ]]; }
ca_project()      { printf '%s' "${CA[PROJECT]:-${APP_PREFIX}c-$1}"; }   # same, from CA[] (also before app.conf is saved)
# compose projects of managed custom apps (handled by the custom-app pass of update-all)
custom_managed_projects()  { local n; for n in $(custom_names); do custom_managed "$n" && custom_project "$n" && echo; done; return 0; }
custom_external_projects() { local n; for n in $(custom_names); do custom_managed "$n" || { custom_project "$n"; echo; }; done; return 0; }
custom_alias()    { printf '%sc-%s' "$APP_PREFIX" "$1"; }
valid_app_name()  { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]]; }

custom_names() {   # every folder with an app.conf
    local d
    [[ -d "$(custom_root)" ]] || return 0
    for d in "$(custom_root)"/*/; do
        [[ -f "${d}app.conf" ]] || continue
        d=${d%/}; d=${d##*/}
        valid_app_name "$d" && printf '%s\n' "$d"
    done
    return 0
}

custom_defaults() {
    CA=( [TITLE]="$1" [ENABLED]="yes" [KIND]="app" [MANAGED]="yes" [PROJECT]="" [CONTAINER]="" [SUBDOMAIN]="$1" [SERVICE]="" [PORT]="" [TLS]="no" [FLAGS]="ws"
         [UPSTREAM_URL]="" [HOST_HEADER]="proxy" [FALLBACK_URL]="" [DESCRIPTION]="" )
}

custom_load() {   # custom_load NAME -> CA[]
    local f line
    custom_defaults "$1"
    f="$(custom_dir "$1")/app.conf"
    [[ -f "$f" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
        in_list "${BASH_REMATCH[1]}" "${CUSTOM_KEYS[@]}" || continue
        CA[${BASH_REMATCH[1]}]=$(conf_unquote "${BASH_REMATCH[2]}")
    done <"$f"
    return 0
}

custom_save() {   # custom_save NAME  (from CA[])
    local k d; d=$(custom_dir "$1")
    run mkdir -p "$d"
    {
        printf '# %s custom app -- edit here or in the Apps menu, then: sudo docker-dashboard --apply\n' "$SCRIPT_NAME"
        printf '# SERVICE/PORT: compose service and container port the proxy talks to (PORT speaks https: TLS=yes)\n'
        printf '# UPSTREAM_URL: instead of SERVICE/PORT, e.g. for network_mode: host apps (http://192.168.0.190:8080)\n'
        printf '# FLAGS: any of ws (websockets), stream (no buffering), big (large uploads)\n'
        printf '# MANAGED=no: started/updated by its own script; docker-dashboard only proxies and checks it\n'
        printf '# KIND=site: a web UI on another machine (UPSTREAM_URL); HOST_HEADER=upstream sends its own name/IP as Host\n'
        printf '# PROJECT: its compose project name (empty = %sc-<folder>); CONTAINER: a plain docker-run container instead\n' "$APP_PREFIX"
        for k in "${CUSTOM_KEYS[@]}"; do printf '%s=%s\n' "$k" "$(conf_quote "${CA[$k]:-}")"; done
    } | write_file "$d/app.conf" 644 root:root
}

# custom_compose_file NAME -> the app's compose file (the usual names, in compose's own order of preference)
custom_compose_file() {
    local f
    for f in compose.yaml compose.yml docker-compose.yaml docker-compose.yml; do
        [[ -f "$(custom_dir "$1")/$f" ]] && { printf '%s' "$f"; return 0; }
    done
    return 1
}
custom_on() {
    custom_load "$1" && [[ "${CA[ENABLED]}" == yes ]] || return 1
    [[ "${CA[MANAGED]}" == no ]] || custom_compose_file "$1" >/dev/null
}

# folders under custom/ that have a compose file but no app.conf yet (e.g. put there by another installer)
custom_unconfigured() {
    local d n
    [[ -d "$(custom_root)" ]] || return 0
    for d in "$(custom_root)"/*/; do
        d=${d%/}; n=${d##*/}
        [[ -f "$d/app.conf" ]] && continue
        valid_app_name "$n" && custom_compose_file "$n" >/dev/null && printf '%s\n' "$n"
    done
    return 0
}
enabled_customs() { local n; for n in $(custom_names); do custom_on "$n" && printf '%s\n' "$n"; done; return 0; }

custom_upstream() {   # from CA[] of NAME
    if [[ -n "${CA[UPSTREAM_URL]}" ]]; then printf '%s' "${CA[UPSTREAM_URL]%/}"
    else printf '%s://%s:%s' "$( [[ "${CA[TLS]}" == yes ]] && echo https || echo http)" "$(custom_alias "$1")" "${CA[PORT]}"; fi
}

custom_endpoint() {   # custom_endpoint NAME -> endpoint record (same shape as app_endpoints)
    custom_load "$1" || return 0
    local flags=${CA[FLAGS]//[[:space:]]/}
    [[ "${CA[TLS]}" == yes || "${CA[UPSTREAM_URL]}" == https://* ]] && flags+="${flags:+,}tls"
    if ca_is_site; then
        flags+="${flags:+,}site"
        [[ "${CA[HOST_HEADER]}" == upstream ]] && flags+=",uphost"
    fi
    printf 'c-%s|%s|%s|%s|%s|%s|%s\n' "$1" "${CA[TITLE]}" "${CA[SUBDOMAIN]}" "$(custom_upstream "$1")" \
        "$flags" "${CA[FALLBACK_URL]}" "${CA[DESCRIPTION]}"
}

# every subdomain in use, except the one for EXCLUDE (an app key or c-<name>)
used_subdomains() {
    local key title sub _r a n
    for a in $(enabled_apps); do
        while IFS='|' read -r key title sub _r; do [[ "$key" == "${1:-}" ]] || printf '%s\n' "$sub"; done < <(app_endpoints "$a")
    done
    for n in $(custom_names); do
        [[ "c-$n" == "${1:-}" ]] && continue
        custom_load "$n" && printf '%s\n' "${CA[SUBDOMAIN]}"
    done
    printf '%s\n' "${CFG[DASH_SUBDOMAIN]}"
}

custom_compose() {   # custom_compose NAME ARGS...  (runs in the app folder so its .env is used)
    local n=$1; shift
    local f; f=$(custom_compose_file "$n") || { log_error "$n: no compose file in $(custom_dir "$n")"; return 1; }
    ( cd "$(custom_dir "$n")" && dcompose -p "$(custom_project "$n")" -f "$f" "$@" )
}

# published host ports from 'docker compose config --format json' -> "port/proto<TAB>label"
compose_json_ports() {   # stdin: compose config JSON; $1 label
    { grep -o '{[^{}]*"published":"[0-9]*"[^{}]*}' || true; } | while IFS= read -r o; do
        local p proto
        p=$(sed -n 's/.*"published":"\([0-9]*\)".*/\1/p' <<<"$o")
        proto=$(sed -n 's/.*"protocol":"\([a-z]*\)".*/\1/p' <<<"$o")
        printf '%s/%s\t%s\n' "$p" "${proto:-tcp}" "$1"
    done
}

custom_host_ports() {   # only apps this script starts; an external app's ports are its own business
    local n
    docker_up || return 0
    for n in $(enabled_customs); do
        custom_managed "$n" || continue
        custom_load "$n"
        custom_compose "$n" config --format json 2>/dev/null | tr -d '\n ' | compose_json_ports "${CA[TITLE]} (custom)"
    done
    return 0
}

# ---- --urls: every address and port, proxied and direct ---------------------------------------------------
port_listening() {   # port_listening PORT PROTO -> true when something listens on this host
    local p=$1 proto=${2:-tcp} out
    if [[ "$proto" == udp ]]; then out=$(ss -Hlun "sport = :$p" 2>/dev/null || true)
    else out=$(ss -Hltn "sport = :$p" 2>/dev/null || true); fi
    [[ -n "$out" ]]
}
urls_port_line() {   # urls_port_line "port/proto" LABEL
    local pp=$1 label=$2 st
    if port_listening "${pp%/*}" "${pp#*/}"; then st="${G}listening${NC}"; else st="${Y}not listening${NC}"; fi
    printf '      %-12s %-30s %b\n' "$pp" "$label" "$st"
}
show_urls() {
    ensure_config; detect_network; load_services
    local a key title sub up flags fb desc h pp label shown
    log_step "URLs and ports (mode ${CFG[DASH_MODE]:-full}, host $(eff_host))"
    if proxy_on; then
        printf '  %sProxy%s (nginx, %s)\n' "$B" "$NC" "$CONTAINER_NAME"
        page_on && printf '      %-8s %s\n' page "$(dashboard_url)"
        urls_port_line "${CFG[HTTP_PORT]}/tcp" "HTTP (redirects to HTTPS)"
        urls_port_line "${CFG[HTTPS_PORT]}/tcp" "HTTPS (all app names)"
        if app_on guacamole && [[ -n "${CFG[GUACAMOLE_TLS_PORT]}" ]]; then urls_port_line "${CFG[GUACAMOLE_TLS_PORT]}/tcp" "Guacamole legacy HTTPS"; fi
    else
        printf '  %sProxy%s: off (DASH_MODE=none)\n' "$B" "$NC"
    fi
    for a in $(enabled_apps); do
        printf '\n  %s%s%s\n' "$B" "${APP_TITLE[$a]}" "$NC"
        while IFS='|' read -r key title sub up flags fb desc; do
            h=$(fqdn "$sub")
            if proxy_on && [[ -n "$h" ]]; then
                printf '      %-8s %s%s\n' proxy "$(endpoint_url "$sub" "")" "$( [[ "$flags" == *auth* ]] && echo "   (login)")"
            fi
            [[ -n "$fb" ]] && printf '      %-8s %s\n' direct "$fb"
            if [[ -z "$fb" ]] && { [[ -z "$h" ]] || ! proxy_on; }; then
                printf '      %-8s %b\n' "" "${Y}not reachable: no direct port and no proxy name${NC}"
            fi
        done < <(app_endpoints "$a")
        while IFS=$'\t' read -r pp label; do
            [[ -n "$pp" ]] && urls_port_line "$pp" "$label"
        done < <(app_host_ports "$a")
    done
    shown=0
    for a in $(enabled_customs); do
        (( shown )) || printf '\n  %sCustom apps and sites%s\n' "$B" "$NC"
        shown=1
        while IFS='|' read -r key title sub up flags fb desc; do
            printf '      %-22s %s%s\n' "$title" "$(proxy_on && [[ -n "$(fqdn "$sub")" ]] && endpoint_url "$sub" "")" "${fb:+   direct: $fb}"
        done < <(custom_endpoint "$a")
    done
    while IFS=$'\t' read -r pp label; do [[ -n "$pp" ]] && urls_port_line "$pp" "$label"; done < <(custom_host_ports)
    if (( ${#SVC_NAME[@]} )); then
        printf '\n  %sLinks%s (custom, on the page)\n' "$B" "$NC"
        local i; for i in "${!SVC_NAME[@]}"; do printf '      %-22s %s\n' "${SVC_NAME[$i]}" "${SVC_URL[$i]}"; done
    fi
    return 0
}

custom_validate() {   # custom_validate NAME -> 0 ok, messages on failure
    local n=$1 d sub bad=0 svcs
    d=$(custom_dir "$n")
    custom_load "$n"
    if ca_is_site; then
        site_url_ok "${CA[UPSTREAM_URL]}" || { log_error "$n: UPSTREAM_URL must be http(s)://host[:port]/ (no path), e.g. https://192.168.0.253/"; bad=1; }
        [[ "${CA[HOST_HEADER]:-proxy}" =~ ^(proxy|upstream)$ ]] || { log_error "$n: HOST_HEADER must be proxy or upstream."; bad=1; }
    elif [[ "${CA[MANAGED]}" != no ]]; then
        custom_compose_file "$n" >/dev/null || { log_error "$n: no compose file (compose.yaml or docker-compose.yml) in $d."; return 1; }
    fi
    v_sub "${CA[SUBDOMAIN]}" || { log_error "$n: SUBDOMAIN '${CA[SUBDOMAIN]}' is not a valid name."; bad=1; }
    while IFS= read -r sub; do
        [[ "$sub" == "${CA[SUBDOMAIN]}" ]] && { log_error "$n: name '${CA[SUBDOMAIN]}' is already used by another app."; bad=1; break; }
    done < <(used_subdomains "c-$n")
    if [[ -n "${CA[UPSTREAM_URL]}" ]]; then
        valid_url "${CA[UPSTREAM_URL]}" || { log_error "$n: UPSTREAM_URL is not an http(s) URL."; bad=1; }
    else
        valid_port "${CA[PORT]}" || { log_error "$n: PORT '${CA[PORT]}' is not a port number."; bad=1; }
        if docker_up && [[ "${CA[MANAGED]}" == no ]]; then
            [[ -n "$(custom_service_ids "$n")" ]] || { log_error "$n: no container for service '${CA[SERVICE]}' in project $(ca_project "$n")."; bad=1; }
        elif docker_up; then
            local err
            if ! svcs=$(custom_compose "$n" config --services 2>"$d/.config-error"); then
                err=$(head -n3 "$d/.config-error" 2>/dev/null | tr '\n' ' ')
                log_error "$n: 'docker compose config' fails in $d: $err"
                log_info "  If its own script supplies variables or secrets, set it up as started by its own script (MANAGED='no')."
                rm -f "$d/.config-error"; return 1
            fi
            rm -f "$d/.config-error"
            in_list "${CA[SERVICE]}" $svcs || { log_error "$n: SERVICE '${CA[SERVICE]}' is not in $(custom_compose_file "$n") (services: $(xargs <<<"$svcs"))."; bad=1; }
        fi
    fi
    valid_field "${CA[TITLE]}" && valid_field "${CA[DESCRIPTION]}" || { log_error "$n: TITLE/DESCRIPTION may not contain '|'."; bad=1; }
    return $bad
}

custom_attach() {   # put the service's container(s) on the proxy network (idempotent)
    local n=$1 id nets
    custom_load "$n"
    [[ -z "${CA[UPSTREAM_URL]}" ]] || return 0
    for id in $(custom_service_ids "$n"); do
        nets=$(docker inspect -f '{{.HostConfig.NetworkMode}} {{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$id" 2>/dev/null)
        [[ " $nets " == *" $PROXY_NET "* ]] && continue
        if [[ "$nets" == host* ]]; then
            log_warn "$n: '${CA[SERVICE]}' uses host networking; set UPSTREAM_URL=http://$(eff_host):<port> in its app.conf."
            continue
        fi
        run docker network connect --alias "$(custom_alias "$n")" "$PROXY_NET" "$id" >/dev/null \
            && _log_file INFO "attached $id ($n) to $PROXY_NET"
    done
    return 0
}

custom_up() {   # custom_up NAME [pull]
    local n=$1 mode=${2:-nopull}
    custom_load "$n"
    if ca_is_site; then
        log_step "${CA[TITLE]} (external site: ${CA[UPSTREAM_URL]})"
        proxy_on || { log_warn "Skipped: external sites go through the proxy, which is off (DASH_MODE=none)."; return 0; }
        custom_validate "$n" || { log_error "Fix $(custom_dir "$n")/app.conf, then apply again."; return 1; }
        log_ok "${CA[TITLE]} is proxied as $(fqdn "${CA[SUBDOMAIN]}")"
        return 0
    fi
    log_step "${CA[TITLE]} (custom$( [[ "${CA[MANAGED]}" == no ]] && echo ", started by its own script"): $(custom_dir "$n"))"
    custom_validate "$n" || { log_error "Fix $(custom_dir "$n")/app.conf, then apply again."; return 1; }
    if [[ "${CA[MANAGED]}" == no ]]; then   # never start, stop or pull someone else's app
        (( DRY_RUN )) && { run docker network connect "$PROXY_NET" "<${CA[SERVICE]}>"; return 0; }
        custom_running "$n" || return 1
        custom_attach "$n"
        log_ok "${CA[TITLE]} is proxied"
        return 0
    fi
    if (( DRY_RUN )); then
        [[ "$mode" == pull ]] && run custom_compose "$n" pull
        run custom_compose "$n" up -d --remove-orphans
        return 0
    fi
    # errexit is off in here (called as `( custom_up ) || ...`), so every step is checked explicitly
    if [[ "$mode" == pull ]]; then run_logged custom_compose "$n" pull --ignore-buildable --ignore-pull-failures || true; fi
    # compose builds images that have a build: section and are not built yet
    run_logged custom_compose "$n" up -d --remove-orphans || { log_error "$n: docker compose up failed."; return 1; }
    custom_running "$n" || return 1
    custom_attach "$n"
    log_ok "${CA[TITLE]} is up"
}

custom_service_ids() {   # custom_service_ids NAME [running]  (CA[] loaded)
    local -a filt=( --filter "label=com.docker.compose.project=$(ca_project "$1")" --filter "label=com.docker.compose.service=${CA[SERVICE]}" )
    [[ -n "${CA[CONTAINER]}" ]] && filt=( --filter "name=^${CA[CONTAINER]}\$" )
    [[ "${2:-}" == running ]] && filt+=( --filter status=running )
    docker ps -aq "${filt[@]}" 2>/dev/null
}

custom_running() {   # the proxied service must actually be running
    local n=$1
    [[ -n "${CA[UPSTREAM_URL]}" ]] && return 0
    if [[ -z "$(custom_service_ids "$n" running)" ]]; then
        if [[ "${CA[MANAGED]}" == no ]]; then
            log_error "$n: '${CA[SERVICE]}' of project $(ca_project "$n") is not running. Start it with its own script."
        else
            log_error "$n: service '${CA[SERVICE]}' is not running. See: sudo docker compose -p $(custom_project "$n") logs ${CA[SERVICE]} (in $(custom_dir "$n"))"
        fi
        return 1
    fi
}

custom_buildable() { custom_compose "$1" config --format json 2>/dev/null | tr -d '\n ' | grep -q '"build":{'; }

custom_down() {   # custom_down NAME [REASON]
    local n=$1
    custom_ids_all "$n" | grep -q . || return 0
    custom_load "$n"
    if [[ "${CA[MANAGED]}" == no ]]; then
        log_info "${CA[TITLE]}: started by its own script -- taken off the proxy, left running"
        custom_detach "$n"
        return 0
    fi
    log_info "Stopping ${CA[TITLE]} (${2:-disabled; data kept in $(custom_dir "$n")})"
    run_logged custom_compose "$n" down --remove-orphans || true
}

# custom_services NAME -> service names, from its running containers (external) or its compose file
custom_services() {
    local n=$1 p
    if [[ "${CA[MANAGED]}" == no ]]; then
        p=$(ca_project "$n")
        docker ps -a --filter "label=com.docker.compose.project=$p" --format '{{.Label "com.docker.compose.service"}}' 2>/dev/null | sort -u | xargs
    else
        { custom_compose "$n" config --services 2>/dev/null || true; } | xargs
    fi
}

# the compose project already running from a folder, if any (started by another script)
running_project_in() {
    docker ps -a --filter "label=com.docker.compose.project.working_dir=$1" --format '{{.Label "com.docker.compose.project"}}' 2>/dev/null | sort -u | head -n1
}

# ---- Apps menu: add / edit / toggle / remove ---------------------------------
custom_prompt() {   # custom_prompt NAME -- edit CA[] interactively
    local n=$1 v svcs
    ask v "Title on the page" "${CA[TITLE]}"; CA[TITLE]=$v
    ask v "Name (-> $(fqdn "${CA[SUBDOMAIN]}"))" "${CA[SUBDOMAIN]}"; CA[SUBDOMAIN]=$v
    svcs=$(custom_services "$n")
    [[ -z "${CA[SERVICE]}" && -n "$svcs" && "$svcs" != *" "* ]] && CA[SERVICE]=$svcs
    log_info "Services: ${svcs:-unknown}"
    if [[ -n "${CA[CONTAINER]}" ]]; then log_info "Container: ${CA[CONTAINER]}"
    else ask v "Service the proxy talks to" "${CA[SERVICE]}"; CA[SERVICE]=$v; fi
    ask v "Its container port" "${CA[PORT]}"; CA[PORT]=$v
    ask v "Does that port speak HTTPS itself? (yes/no)" "${CA[TLS]}"; CA[TLS]=$v
    ask v "Flags: ws,stream,big (- for none)" "${CA[FLAGS]}"; [[ "$v" == - ]] && v=""; CA[FLAGS]=$v
    ask v "Direct link shown under the card, e.g. https://$(eff_host):8444/ (- for none)" "${CA[FALLBACK_URL]}"; [[ "$v" == - ]] && v=""; CA[FALLBACK_URL]=$v
    ask v "Description (- for none)" "${CA[DESCRIPTION]}"; [[ "$v" == - ]] && v=""; CA[DESCRIPTION]=$v
}

custom_add() {
    local n src v d img cport hport
    read -rp "  Short name (a-z, 0-9, -; folder and project name): " n || return 0
    valid_app_name "$n" || { log_warn "Invalid name"; return 0; }
    d=$(custom_dir "$n")
    [[ -e "$d" ]] && { log_warn "$d already exists; use Edit."; return 0; }
    printf '   1) Use an existing compose file (copied here)\n   2) Make one from an image\n'
    read -rp "  Choice: " src || return 0
    run mkdir -p "$d"
    case "$src" in
        1) read -rp "  Path to the compose file: " v || return 0
           [[ -f "$v" ]] || { log_warn "Not found: $v"; rmdir "$d" 2>/dev/null; return 0; }
           run cp "$v" "$d/compose.yaml"
           [[ -f "$(dirname "$v")/.env" ]] && run cp "$(dirname "$v")/.env" "$d/.env" && run chmod 600 "$d/.env"
           log_info "Copied. Relative paths in it (./data ...) now resolve inside $d -- copy those folders there too." ;;
        2) ask img "Image" ""
           [[ "$img" =~ ^[a-z0-9][a-z0-9._/:@-]*$ ]] || { log_warn "Invalid image"; rmdir "$d" 2>/dev/null; return 0; }
           if ! docker image inspect "$img" >/dev/null 2>&1; then
               log_warn "Image '$img' is not on this host; apply will try to pull it from a registry."
               [[ "$img" != */* ]] && log_warn "If it is built from source, use 'Set up a folder' with its project folder instead."
               confirm "Continue with this image?" n || { rmdir "$d" 2>/dev/null; return 0; }
           fi
           ask cport "Container port of its web UI" ""
           valid_port "$cport" || { log_warn "Invalid port"; rmdir "$d" 2>/dev/null; return 0; }
           ask hport "Also publish on host port (- for proxy only)" "-"; [[ "$hport" == - ]] && hport=""
           {
               printf '# Created by %s -- yours to edit (volumes, environment, ...)\n' "$SCRIPT_NAME"
               printf 'services:\n  %s:\n    image: %s\n    container_name: %s\n    restart: unless-stopped\n' "$n" "$(yaml_str "$img")" "$n"
               [[ -n "$hport" ]] && printf '    ports:\n      - "%s:%s"\n' "$hport" "$cport"
               printf '    volumes:\n      - "./data:/data"\n'
           } | write_file "$d/compose.yaml" 644 root:root
           run mkdir -p "$d/data"
           custom_defaults "$n"; CA[SERVICE]=$n; CA[PORT]=$cport
           [[ -n "$hport" ]] && CA[FALLBACK_URL]="http://$(eff_host):$hport/" ;;
        *) rmdir "$d" 2>/dev/null; return 0 ;;
    esac
    [[ "$src" == 1 ]] && custom_defaults "$n"
    custom_prompt "$n"
    custom_save "$n"
    custom_validate "$n" && log_ok "Custom app '$n' saved. Apply (A) to start it." || log_warn "Saved, but fix the problems above before applying."
}

custom_ids_all() {   # every container of the app (compose project, or its one named container)
    local c; c=$(custom_conf_get "$1" CONTAINER)
    if [[ -n "$c" ]]; then docker ps -aq --filter "name=^${c}\$" 2>/dev/null
    else docker ps -aq --filter "label=com.docker.compose.project=$(custom_project "$1")" 2>/dev/null; fi
}

custom_detach() {   # take the app's containers off the proxy network
    local n=$1 id
    for id in $(custom_ids_all "$n"); do
        docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$id" 2>/dev/null | grep -qw "$PROXY_NET" \
            && run docker network disconnect "$PROXY_NET" "$id" >/dev/null 2>&1
    done
    return 0
}

custom_remove() {   # three levels: unregister / stop + unregister / delete everything
    local n=$1 d ch
    d=$(custom_dir "$n"); custom_load "$n"
    if ca_is_site; then
        confirm "Remove the external site '${CA[TITLE]}' (${CA[UPSTREAM_URL]}) from the proxy and page?" n || { log_info "Cancelled"; return 0; }
        safe_path "$d" && run rm -rf -- "$d"
        log_ok "Removed $n (the machine itself is untouched). Apply (A) to update the proxy, page and DNS list."
        return 0
    fi
    printf '\n  Remove %s (%s):\n' "${CA[TITLE]}" "$d"
    printf '   1) Unregister only    -- off the proxy, page and DNS list; containers keep running, folder untouched\n'
    if [[ "${CA[MANAGED]}" == no ]]; then printf '   2) (same as 1 -- this app is started by its own script, so it is never stopped from here)\n'
    else printf '   2) Stop + unregister  -- containers stopped and removed; folder and data kept\n'; fi
    printf '   3) Delete everything  -- containers stopped, folder deleted with its data\n'
    printf '   0) Cancel\n'
    read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) local proj; proj=$(custom_project "$n"); [[ -n "${CA[CONTAINER]}" ]] && proj="container ${CA[CONTAINER]}"
           custom_detach "$n"
           run rm -f "$d/app.conf"
           log_ok "Unregistered $n. Its containers still run (project $proj); docker-dashboard no longer proxies or updates them."
           log_info "Set it up again any time with F (it is listed under 'not set up yet')." ;;
        2) custom_down "$n" "unregistering"
           run rm -f "$d/app.conf"
           log_ok "Stopped and unregistered $n; $d is kept (set up again with F)." ;;
        3) confirm "Stop '$n' and delete $d with all its data?" n && confirm_typed DELETE-APP || { log_info "Cancelled"; return 0; }
           custom_down "$n" "removing"
           safe_path "$d" && run rm -rf -- "$d"
           log_ok "Removed $n and its folder" ;;
        *) log_info "Cancelled" ;;
    esac
    [[ "$ch" =~ ^[123]$ ]] && log_info "Apply (A) to update the proxy, page and DNS list."
    return 0
}

# custom_candidates -> running containers not run or proxied by docker-dashboard, fields separated by $US:
#   container image project service workdir ports   (project/service/workdir empty for docker run;
#   $US, not a tab: read collapses repeated tabs and would shift the empty fields)
custom_candidates() {
    docker_up || return 0
    local known_p known_c n
    known_p=" $( { custom_managed_projects; custom_external_projects; } | xargs) "
    known_c=" $(for n in $(custom_names); do custom_conf_get "$n" CONTAINER; echo; done | xargs) "
    local fmt
    fmt=$(printf "%s$US" '{{.Names}}' '{{.Image}}' '{{.Label "com.docker.compose.project"}}' '{{.Label "com.docker.compose.service"}}' \
        '{{.Label "com.docker.compose.project.working_dir"}}')'{{.Ports}}'
    docker ps --format "$fmt" 2>/dev/null \
    | while IFS=$US read -r c img proj svc wd ports; do
        [[ "$c" == "$CONTAINER_NAME" || "$c" == "$WATCHTOWER_NAME" ]] && continue
        [[ -n "$proj" ]] && { is_own_project "$proj" && continue; [[ "$known_p" == *" $proj "* ]] && continue; }
        [[ "$known_c" == *" $c "* ]] && continue
        printf "%s$US%s$US%s$US%s$US%s$US%s\n" "$c" "$img" "$proj" "$svc" "$wd" "$ports"
    done
}

# first container port of a container: published ones first, then exposed ones
container_port_guess() {
    local p
    p=$(docker inspect -f '{{range $k, $v := .NetworkSettings.Ports}}{{if $v}}{{$k}} {{end}}{{end}}' "$1" 2>/dev/null | tr ' ' '\n' | sed -n 's#/tcp$##p' | sort -n | head -n1)
    [[ -n "$p" ]] || p=$(docker inspect -f '{{range $k, $v := .Config.ExposedPorts}}{{$k}} {{end}}' "$1" 2>/dev/null | tr ' ' '\n' | sed -n 's#/tcp$##p' | sort -n | head -n1)
    printf '%s' "$p"
}

custom_add_running() {   # register a running container (any folder, compose or docker run) -- started by its own script
    local -a rows; local i c img proj svc wd ports n d
    mapfile -t rows < <(custom_candidates)
    (( ${#rows[@]} )) || { log_info "Every running container is already run or proxied by docker-dashboard."; return 0; }
    printf '\n  Running containers docker-dashboard does not know yet:\n'
    for i in "${!rows[@]}"; do
        IFS=$US read -r c img proj svc wd ports <<<"${rows[$i]}"
        printf '   %d) %-24s %-32s %s\n' "$((i + 1))" "$c" "${img:0:32}" "${proj:+compose: $proj ($wd)}${proj:-docker run}"
    done
    read -rp "  Number: " i || return 0
    [[ "$i" =~ ^[0-9]+$ ]] && (( i >= 1 && i <= ${#rows[@]} )) || { log_warn "No such container"; return 0; }
    IFS=$US read -r c img proj svc wd ports <<<"${rows[$((i - 1))]}"
    n=$(tr '[:upper:]_. ' '[:lower:]---' <<<"${proj:-$c}" | sed 's/[^a-z0-9-]//g; s/^-*//; s/-*$//' | cut -c1-32)
    ask n "Short name for it (folder custom/<name> holds only its app.conf)" "$n"
    valid_app_name "$n" || { log_warn "Invalid name"; return 0; }
    d=$(custom_dir "$n")
    [[ -e "$d/app.conf" ]] && { log_warn "$n is already set up; use Edit."; return 0; }
    custom_defaults "$n"
    CA[MANAGED]=no
    if [[ -n "$proj" ]]; then CA[PROJECT]=$proj; CA[SERVICE]=$svc
    else CA[CONTAINER]=$c; CA[SERVICE]=$c; fi
    CA[PORT]=$(container_port_guess "$c")
    [[ "${CA[PORT]}" =~ ^(443|8443|9443)$ ]] && CA[TLS]=yes
    log_info "Its own script keeps starting and updating it; docker-dashboard adds the name, card, DNS entry and checks."
    [[ -n "$wd" ]] && log_info "Its files stay in $wd."
    custom_prompt "$n"
    run mkdir -p "$d"
    custom_save "$n"
    custom_validate "$n" && log_ok "Custom app '$n' saved. Apply (A) to put it behind the proxy." \
        || log_warn "Saved, but fix the problems above before applying."
}

custom_edit() {
    custom_load "$1"
    if ca_is_site; then site_prompt "$1"; else custom_prompt "$1"; fi
    custom_save "$1"; custom_validate "$1" || true
}

# ---- External sites: a web UI on another machine behind the proxy (name, wildcard cert, card, status dot) ----
site_prompt() {   # site_prompt NAME -- edit CA[] for an external site
    local v
    ask v "Title on the page" "${CA[TITLE]}"; CA[TITLE]=$v
    ask v "Name (-> $(fqdn "${CA[SUBDOMAIN]}"))" "${CA[SUBDOMAIN]}"; CA[SUBDOMAIN]=$v
    ask v "Its address, e.g. https://192.168.0.253/ or http://nas.lan:5000/" "${CA[UPSTREAM_URL]}"; CA[UPSTREAM_URL]=${v%/}/
    log_info "Host header: 'proxy' sends $(fqdn "${CA[SUBDOMAIN]}"); 'upstream' sends $(url_hostport "${CA[UPSTREAM_URL]}")."
    log_info "Use 'upstream' if the device rejects unknown names (e.g. 'DNS rebind' or 'invalid host' errors)."
    ask v "Host header (proxy/upstream)" "${CA[HOST_HEADER]:-proxy}"; CA[HOST_HEADER]=$v
    ask v "Flags: ws,stream,big (- for none)" "${CA[FLAGS]}"; [[ "$v" == - ]] && v=""; CA[FLAGS]=$v
    ask v "Direct link shown under the card (- for none)" "${CA[FALLBACK_URL]:-${CA[UPSTREAM_URL]}}"; [[ "$v" == - ]] && v=""; CA[FALLBACK_URL]=$v
    ask v "Description (- for none)" "${CA[DESCRIPTION]}"; [[ "$v" == - ]] && v=""; CA[DESCRIPTION]=$v
}

site_defaults() {   # site_defaults NAME URL [TITLE]
    custom_defaults "$1"
    CA[KIND]=site; CA[MANAGED]=no; CA[UPSTREAM_URL]=${2%/}/; CA[TITLE]=${3:-$1}; CA[FALLBACK_URL]=${2%/}/
}

custom_add_site() {   # menu: add an external site
    local n url
    read -rp "  Short name (a-z, 0-9, -; also the default subdomain): " n || return 0
    valid_app_name "$n" || { log_warn "Invalid name"; return 0; }
    [[ -e "$(custom_dir "$n")" ]] && { log_warn "$(custom_dir "$n") already exists; use Edit."; return 0; }
    read -rp "  Its address (e.g. https://192.168.0.253/): " url || return 0
    site_url_ok "$url" || { log_warn "Use http(s)://host[:port]/ without a path."; return 0; }
    site_defaults "$n" "$url"
    site_check_reach "$url"
    site_prompt "$n"
    run mkdir -p "$(custom_dir "$n")"
    custom_save "$n"
    custom_validate "$n" && log_ok "Site '$n' saved. Apply (A) to put it behind the proxy as $(fqdn "${CA[SUBDOMAIN]}")." \
        || log_warn "Saved, but fix the problems above before applying."
}

site_check_reach() {   # warn early if this host can't reach it (the proxy reaches it from here too)
    local code
    code=$(curl -sk --noproxy '*' -o /dev/null -m 6 --connect-timeout 3 -w '%{http_code}' "$1" 2>/dev/null || true)
    if [[ "$code" =~ ^[1-5][0-9][0-9]$ && "$code" != 000 ]]; then log_ok "Reachable from this host (HTTP $code)"
    else log_warn "This host gets no answer from $1 -- the proxy won't either (firewall, VLAN or wrong port?)."; fi
}

site_add_cli() {   # --add-site 'name|url|title|description'
    require_config
    local n u t d
    IFS='|' read -r n u t d <<<"$1"
    n=$(trim "$n"); u=$(trim "$u"); t=$(trim "$t"); d=$(trim "$d")
    valid_app_name "$n" && site_url_ok "$u" || die "Usage: --add-site 'name|https://host[:port]/|Title|Description'"
    [[ -e "$(custom_dir "$n")" ]] && die "$(custom_dir "$n") already exists."
    [[ -n "$(fqdn "$n")" ]] || die "Set a domain first (Settings -> Page): sites are served as <name>.<domain>."
    site_defaults "$n" "$u" "${t:-$n}"; CA[DESCRIPTION]=$d
    site_check_reach "$u"
    run mkdir -p "$(custom_dir "$n")"
    custom_save "$n"
    custom_validate "$n" || { safe_path "$(custom_dir "$n")" && run rm -rf -- "$(custom_dir "$n")"; die "Not added."; }
    log_ok "Added site '$n' -> $u"
    stack_apply
}

custom_adopt() {   # give a folder that already has a compose file (and maybe a build) its app.conf
    local -a cand; local i n
    mapfile -t cand < <(custom_unconfigured)
    (( ${#cand[@]} )) || { log_info "No folders without app.conf in $(custom_root)."; return 0; }
    for i in "${!cand[@]}"; do printf '   %d) %s  (%s)\n' "$((i + 1))" "${cand[$i]}" "$(custom_compose_file "${cand[$i]}")"; done
    read -rp "  Number: " i || return 0
    [[ "$i" =~ ^[0-9]+$ ]] && (( i >= 1 && i <= ${#cand[@]} )) || { log_warn "No such folder"; return 0; }
    n=${cand[$((i - 1))]}
    custom_defaults "$n"
    local proj ch
    proj=$(running_project_in "$(custom_dir "$n")")
    if [[ -n "$proj" ]]; then
        log_info "$n is already running as compose project '$proj' (started outside docker-dashboard)."
        printf '   1) Its own script keeps starting and updating it -- docker-dashboard adds the name, card and checks (recommended)\n'
        printf '   2) docker-dashboard starts and updates it from now on (its compose file must work on its own)\n'
        read -rp "  Choice [1]: " ch || return 0
        CA[PROJECT]=$proj
        [[ "${ch:-1}" == 2 ]] || CA[MANAGED]=no
    fi
    if [[ "${CA[MANAGED]}" != no ]] && custom_buildable "$n"; then
        log_info "$n builds its image from source; the first apply builds it, update-all rebuilds it."
    fi
    custom_prompt "$n"
    custom_save "$n"
    custom_validate "$n" && log_ok "Custom app '$n' saved. Apply (A) to $( [[ "${CA[MANAGED]}" == no ]] && echo "put it behind the proxy" || echo "start it")." \
        || log_warn "Saved, but fix the problems above before applying."
}

menu_custom() {
    ensure_config
    local n ch i
    local -a names
    while :; do
        mapfile -t names < <(custom_names)
        printf '\n  %sCustom apps%s  (%s)\n' "$B" "$NC" "$(custom_root)"
        (( ${#names[@]} )) || printf '   none yet\n'
        local pending running
        pending=$(custom_unconfigured | xargs)
        [[ -n "$pending" ]] && printf '   %snot set up yet:%s %s  (F to set up)\n' "$Y" "$NC" "$pending"
        running=$(custom_candidates | cut -d"$US" -f1 | xargs)
        [[ -n "$running" ]] && printf '   %srunning, not added:%s %s  (D to add)\n' "$Y" "$NC" "$running"
        for i in "${!names[@]}"; do
            n=${names[$i]}; custom_load "$n"
            printf '   %d) %-22s %-34s %b%s\n' "$((i + 1))" "${CA[TITLE]}" "$(fqdn "${CA[SUBDOMAIN]}")" \
                "$( [[ "${CA[ENABLED]}" == yes ]] && echo "${G}on${NC}" || echo "${D}off${NC}")" \
                "$(if ca_is_site; then echo "  (site: ${CA[UPSTREAM_URL]})"; elif [[ "${CA[MANAGED]}" == no ]]; then echo "  (started by its own script)"; fi)"
        done
        printf '\n   N) New   F) Set up a folder already in custom/   D) Add a container that is already running (any folder)\n'
        printf '   W) Add a web site on another machine (e.g. a router, NAS or switch UI)\n'
        printf '   E) Edit   T) Toggle on/off   R) Remove   A) Apply   0) Back\n'
        read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            n) menu_action custom_add ;;
            d) menu_action custom_add_running ;;
            w) menu_action custom_add_site ;;
            f) menu_action custom_adopt ;;
            e|t|r)
                read -rp "  Number: " i || continue
                [[ "$i" =~ ^[0-9]+$ ]] && (( i >= 1 && i <= ${#names[@]} )) || { log_warn "No such app"; continue; }
                n=${names[$((i - 1))]}; custom_load "$n"
                case "${ch,,}" in
                    e) menu_action custom_edit "$n" ;;
                    t) [[ "${CA[ENABLED]}" == yes ]] && CA[ENABLED]=no || CA[ENABLED]=yes
                       custom_save "$n"; log_info "${CA[TITLE]}: ${CA[ENABLED]} (takes effect on apply)" ;;
                    r) menu_action custom_remove "$n" ;;
                esac ;;
            a) menu_action stack_apply ;;
            0|q) return 0 ;;
            *) printf '  %sInvalid choice%s\n' "$R" "$NC" ;;
        esac
    done
}

# -----------------------------------------------------------------------------
# DASHBOARD RENDERERS (stdout; no side effects -- covered by the self-test)
# -----------------------------------------------------------------------------
dash_host() { fqdn "${CFG[DASH_SUBDOMAIN]}"; }
dashboard_url() {
    local h; h=$(dash_host); h=${h:-$(eff_host)}
    printf 'https://%s%s/' "$h" "$(https_port_suffix)"
}
endpoint_url() {   # endpoint_url SUBDOMAIN FALLBACK -> the link to show
    local h; h=$(fqdn "$1")
    if [[ -n "$h" ]]; then printf 'https://%s%s/' "$h" "$(https_port_suffix)"; else printf '%s' "$2"; fi
}

render_compose() {
    printf '# Managed by %s v%s -- regenerated on every apply; change settings instead.\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf 'name: %s\nservices:\n  dashboard:\n' "$PROJECT_NAME"
    printf '    image: %s\n    container_name: %s\n    restart: unless-stopped\n' "$(yaml_str "${CFG[NGINX_IMAGE]}")" "$CONTAINER_NAME"
    printf '    ports:\n      - "%s:80"\n      - "%s:443"\n' "${CFG[HTTP_PORT]}" "${CFG[HTTPS_PORT]}"
    if app_on guacamole && [[ -n "${CFG[GUACAMOLE_TLS_PORT]}" ]]; then
        printf '      - "%s:%s"\n' "${CFG[GUACAMOLE_TLS_PORT]}" "${CFG[GUACAMOLE_TLS_PORT]}"
    fi
    printf '    volumes:\n      - "./html:/usr/share/nginx/html:ro"\n      - "./nginx:/etc/nginx/conf.d:ro"\n      - "./certs:/etc/nginx/certs:ro"\n'
    [[ -n "${CFG[FILES_DIR]}" ]] && printf '      - "%s:%s:ro"\n' "${CFG[FILES_DIR]%/}" "$FILES_MOUNT"
    printf '    labels:\n      dev.docker-dashboard.managed: "true"\n'
    printf '    networks: ["%s"]\n' "$PROXY_NET"
    printf 'networks:\n  %s:\n    external: true\n' "$PROXY_NET"
}

render_files_locations() {
    printf '    location /files/ {\n        alias %s/;\n        autoindex on;\n        default_type application/octet-stream;\n    }\n' "$FILES_MOUNT"
}

render_tls_common() {
    printf '    ssl_certificate     /etc/nginx/certs/dashboard.crt;\n'
    printf '    ssl_certificate_key /etc/nginx/certs/dashboard.key;\n'
    printf '    ssl_protocols       TLSv1.2 TLSv1.3;\n'
    printf '    server_tokens off;\n'
}

# render_proxy_location UPSTREAM FLAGS
render_proxy_location() {
    local up=$1 flags=",$2,"
    [[ "$flags" == *,admin,* ]] && printf '    location = / { return 302 /admin/; }\n'
    [[ "$flags" == *,fbnode,* ]] && printf '    location = / { return 302 /filebot/; }\n'
    printf '    location / {\n'
    printf '        set $upstream %s;\n' "$up"
    printf '        proxy_pass $upstream;\n'
    printf '        proxy_http_version 1.1;\n'
    if [[ "$flags" == *,uphost,* ]]; then
        printf '        proxy_set_header Host %s;\n' "$(url_hostport "$up")"   # the device checks its own name/IP
    else
        printf '        proxy_set_header Host $host;\n'
    fi
    printf '        proxy_set_header X-Real-IP $remote_addr;\n'
    printf '        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;\n'
    printf '        proxy_set_header X-Forwarded-Proto https;\n'
    printf '        proxy_set_header X-Forwarded-Host $host;\n'
    [[ "$flags" == *,admin,* ]] && printf '        proxy_set_header Sec-Fetch-Site $dd_fetch_site;\n'
    [[ "$flags" == *,auth,* ]] && printf '        auth_basic "netboot.xyz";\n        auth_basic_user_file /etc/nginx/conf.d/%s;\n' "$NETBOOT_HTPASSWD"
    if [[ "$flags" == *,ws,* ]]; then
        printf '        proxy_set_header Upgrade $http_upgrade;\n'
        printf '        proxy_set_header Connection $connection_upgrade;\n'
        printf '        proxy_read_timeout 1h;\n        proxy_send_timeout 1h;\n'
    fi
    [[ "$flags" == *,tls,* ]]    && printf '        proxy_ssl_verify off;\n        proxy_ssl_server_name on;\n'
    [[ "$flags" == *,stream,* ]] && printf '        proxy_buffering off;\n        proxy_request_buffering off;\n'
    [[ "$flags" == *,big,* ]]    && printf '        client_max_body_size 0;\n'
    if [[ "$flags" == *,site,* ]]; then
        # a variable proxy_pass disables "proxy_redirect default": map the device's own absolute redirects back here
        local hp; hp=$(url_hostport "$up")
        printf '        proxy_redirect http://%s/ /;\n        proxy_redirect https://%s/ /;\n' "$hp" "$hp"
    fi
    printf '    }\n'
}

url_hostport() { local u=${1#*://}; printf '%s' "${u%%/*}"; }   # https://h:8443/x -> h:8443
site_url_ok()  { [[ "$1" =~ ^https?://[A-Za-z0-9._-]+(:[0-9]{1,5})?/?$ ]]; }

render_nginx() {
    local redirect="https://\$host" key title sub up flags fb desc host
    [[ "${CFG[HTTPS_PORT]}" == 443 ]] || redirect+=":${CFG[HTTPS_PORT]}"
    printf '# Managed by %s v%s -- regenerated on every apply.\n\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf '# Docker DNS: upstreams resolve per request, so a stopped app gives 502 instead of breaking nginx\n'
    printf 'resolver 127.0.0.11 valid=10s ipv6=off;\n'
    printf 'map $http_upgrade $connection_upgrade { default upgrade; "" close; }\n'
    # Pi-hole without a password refuses navigations marked "same-site", e.g. a click on its card here.
    # Plain page loads (GET/HEAD) from our sibling names are passed on as same-origin; anything else is untouched.
    printf 'map "$request_method:$http_sec_fetch_site" $dd_fetch_site { "~^(GET|HEAD):same-site$" same-origin; default $http_sec_fetch_site; }\n\n'
    printf 'server {\n    listen 80 default_server;\n    server_name _;\n    server_tokens off;\n'
    printf '    location ~ /\\. { return 404; }\n'
    if [[ -n "${CFG[FILES_DIR]}" && "${CFG[FILES_HTTP]}" == yes ]]; then
        printf '    # Plain-HTTP file downloads for clients that cannot do TLS\n'
        render_files_locations
    fi
    printf '    location / { return 301 %s$request_uri; }\n}\n\n' "$redirect"
    if ! page_on; then   # proxy only: unknown names and the bare IP get nothing (file share kept if set)
        printf 'server {\n    listen 443 ssl default_server;\n    server_name _;\n'
        render_tls_common
        printf '    location ~ /\\. { return 404; }\n'
        [[ -n "${CFG[FILES_DIR]}" ]] && render_files_locations
        printf '    location / { return 404; }\n}\n'
    else
    # landing page: dashboard name, bare IP and anything unmatched
    printf 'server {\n    listen 443 ssl default_server;\n    server_name _;\n'
    render_tls_common
    printf '    root  /usr/share/nginx/html;\n    index index.html;\n'
    printf '    add_header X-Content-Type-Options nosniff always;\n    add_header Referrer-Policy same-origin always;\n    add_header X-Frame-Options DENY always;\n'
    printf '    location ~ /\\. { return 404; }\n'
    printf '    location ~ \\.json$ {\n        add_header Cache-Control "no-store" always;\n        add_header X-Content-Type-Options nosniff always;\n    }\n'
    if [[ -n "${CFG[FILES_DIR]}" ]]; then
        render_files_locations
        printf '    location /files-index/ {\n        alias %s/;\n        autoindex on;\n        autoindex_format json;\n        add_header Cache-Control "no-store" always;\n    }\n' "$FILES_MOUNT"
    fi
    printf '    location / { try_files $uri $uri/ =404; }\n}\n'
    fi
    # one server per app endpoint
    while IFS='|' read -r key title sub up flags fb desc; do
        host=$(fqdn "$sub"); [[ -n "$host" ]] || continue
        printf '\n# %s\nserver {\n    listen 443 ssl;\n    server_name %s;\n' "$title" "$host"
        render_tls_common
        render_proxy_location "$up" "$flags"
        printf '}\n'
    done < <(all_endpoints)
    # Guacamole's old https://host:8443/ keeps working
    if app_on guacamole && [[ -n "${CFG[GUACAMOLE_TLS_PORT]}" ]]; then
        printf '\n# Guacamole on its legacy port\nserver {\n    listen %s ssl;\n    server_name _;\n' "${CFG[GUACAMOLE_TLS_PORT]}"
        render_tls_common
        render_proxy_location "http://guacamole:8080" "ws,stream"
        printf '}\n'
    fi
}

render_services_json() {
    local i g first=1 gfirst key title sub up flags fb desc url
    local -a groups=()
    for i in "${!SVC_NAME[@]}"; do in_list "${SVC_GROUP[$i]}" ${groups[@]+"${groups[@]}"} || groups+=("${SVC_GROUP[$i]}"); done
    printf '{\n  "title": %s,\n  "version": %s,\n  "generated": %s,\n' \
        "$(json_str "${CFG[DASH_TITLE]}")" "$(json_str "$SCRIPT_VERSION")" "$(json_str "$(date -Iseconds)")"
    printf '  "host": %s,\n  "httpPort": %s,\n  "httpsPort": %s,\n' "$(json_str "$(eff_host)")" "${CFG[HTTP_PORT]}" "${CFG[HTTPS_PORT]}"
    printf '  "files": %s,\n  "filesHttp": %s,\n  "health": %s,\n' \
        "$( [[ -n "${CFG[FILES_DIR]}" ]] && echo true || echo false)" \
        "$( [[ -n "${CFG[FILES_DIR]}" && "${CFG[FILES_HTTP]}" == yes ]] && echo true || echo false)" \
        "$( [[ "${CFG[HEALTH_CHECK]}" == yes ]] && echo true || echo false)"
    printf '  "groups": ['
    local apps_out=""
    while IFS='|' read -r key title sub up flags fb desc; do
        url=$(endpoint_url "$sub" "$fb"); [[ -n "$url" ]] || continue
        [[ -n "$apps_out" ]] && apps_out+=','
        apps_out+=$(printf '\n      {"name": %s, "url": %s, "alt": %s, "desc": %s}' \
            "$(json_str "$title")" "$(json_str "$url")" "$(json_str "$( [[ "$fb" != "$url" ]] && printf '%s' "$fb")")" "$(json_str "$desc")")
    done < <(all_endpoints)
    if [[ -n "$apps_out" ]]; then
        printf '\n    {"name": "Apps", "items": [%s\n    ]}' "$apps_out"
        first=0
    fi
    for g in ${groups[@]+"${groups[@]}"}; do
        (( first )) || printf ','
        first=0; gfirst=1
        printf '\n    {"name": %s, "items": [' "$(json_str "$g")"
        for i in "${!SVC_NAME[@]}"; do
            [[ "${SVC_GROUP[$i]}" == "$g" ]] || continue
            (( gfirst )) || printf ','
            gfirst=0
            printf '\n      {"name": %s, "url": %s, "alt": "", "desc": %s}' \
                "$(json_str "${SVC_NAME[$i]}")" "$(json_str "${SVC_URL[$i]}")" "$(json_str "${SVC_DESC[$i]}")"
        done
        printf '\n    ]}'
    done
    printf '\n  ]\n}\n'
}

# every URL the health check probes: "url<TAB>resolve-host" (resolve-host = via the local proxy)
health_targets() {
    local key title sub up flags fb desc url h i
    while IFS='|' read -r key title sub up flags fb desc; do
        if proxy_on; then url=$(endpoint_url "$sub" "$fb"); h=$(fqdn "$sub")
        else url=$fb; h=""; fi       # no proxy: the apps' direct links
        [[ -n "$url" ]] || continue
        printf '%s\t%s\n' "$url" "$h"
    done < <(all_endpoints)
    for i in "${!SVC_URL[@]}"; do printf '%s\t\n' "${SVC_URL[$i]}"; done
}
render_status_json() {
    local url code secs first=1 state ms
    printf '{\n  "generated": %s,\n  "results": {' "$(json_str "$(date -Iseconds)")"
    while IFS=$'\t' read -r url code secs; do
        [[ -n "$url" ]] || continue
        [[ "$code" =~ ^[0-9]{3}$ ]] || code=000
        if [[ "$code" == 000 ]]; then state=down; else state=up; fi
        ms=$(awk -v s="${secs:-0}" 'BEGIN { printf "%d", s * 1000 }')
        (( first )) || printf ','
        first=0
        printf '\n    %s: {"state": "%s", "code": %d, "ms": %d}' "$(json_str "$url")" "$state" "$((10#$code))" "$ms"
    done
    printf '\n  }\n}\n'
}

render_index() {
    cat <<'HTML'
<!doctype html>
<!-- Managed by docker-dashboard -- regenerated on every apply. Content comes from services.json. -->
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Docker Host</title>
<style>
  :root {
    --bg:#f4f5f7; --card:#fff; --text:#1d2330; --muted:#5f6b7a; --border:#dfe3e8;
    --accent:#1f6feb; --ok:#2da44e; --bad:#cf222e; --unk:#9aa4b2; --code:#eef1f4; --warn:#bf8700; --track:#e6e9ee;
  }
  @media (prefers-color-scheme: dark) {
    :root {
      --bg:#0f1218; --card:#171b23; --text:#e6e9ef; --muted:#8b95a5; --border:#262c37;
      --accent:#58a6ff; --ok:#3fb950; --bad:#f85149; --unk:#5b6575; --code:#11151c; --warn:#d29922; --track:#262c37;
    }
  }
  * { box-sizing: border-box; }
  body { margin:0; background:var(--bg); color:var(--text);
         font:15px/1.5 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif; }
  .wrap { max-width:1040px; margin:0 auto; padding:0 16px; }
  header { padding:28px 0 4px; display:flex; flex-wrap:wrap; gap:12px; align-items:flex-end; justify-content:space-between; }
  h1 { margin:0; font-size:22px; }
  .sub { color:var(--muted); font-size:13px; }
  input[type=search] { background:var(--card); color:var(--text); border:1px solid var(--border);
         border-radius:8px; padding:7px 10px; font:inherit; width:220px; max-width:100%; }
  h2 { font-size:12px; text-transform:uppercase; letter-spacing:.07em; color:var(--muted); margin:26px 0 10px; }
  .grid { display:grid; gap:12px; grid-template-columns:repeat(auto-fill,minmax(230px,1fr)); }
  a.card { display:block; text-decoration:none; color:inherit; background:var(--card);
           border:1px solid var(--border); border-radius:10px; padding:13px 15px;
           transition:border-color .15s, transform .15s; }
  a.card:hover, a.card:focus-visible { border-color:var(--accent); transform:translateY(-1px); outline:none; }
  .name { font-weight:600; display:flex; align-items:center; gap:8px; }
  .dot { width:9px; height:9px; border-radius:50%; background:var(--unk); flex:none; }
  .dot.up { background:var(--ok); } .dot.down { background:var(--bad); }
  .url { color:var(--muted); font-size:12px; font-family:ui-monospace,SFMono-Regular,Consolas,monospace; word-break:break-all; }
  .desc { font-size:13px; margin-top:4px; }
  table { width:100%; border-collapse:collapse; background:var(--card); border:1px solid var(--border); border-radius:10px; overflow:hidden; }
  td, th { text-align:left; padding:8px 12px; border-top:1px solid var(--border); font-size:13px; vertical-align:top; }
  th { border-top:0; color:var(--muted); font-weight:600; }
  code { font-family:ui-monospace,SFMono-Regular,Consolas,monospace; font-size:12px; background:var(--code);
         padding:2px 6px; border-radius:5px; word-break:break-all; }
  button { font:inherit; font-size:12px; color:var(--accent); background:none; border:1px solid var(--border);
           border-radius:6px; padding:2px 8px; cursor:pointer; margin-left:6px; }
  .empty { color:var(--muted); font-size:13px; }
  footer { color:var(--muted); font-size:12px; text-align:center; padding:28px 16px; }
  .tablewrap { overflow-x:auto; }
  .tiles { display:grid; gap:12px; grid-template-columns:repeat(auto-fill,minmax(180px,1fr)); }
  .tile { background:var(--card); border:1px solid var(--border); border-left:4px solid var(--ok); border-radius:10px; padding:11px 14px; }
  .tile.warn { border-left-color:var(--warn); } .tile.crit { border-left-color:var(--bad); }
  .t-head { display:flex; justify-content:space-between; align-items:baseline; gap:8px; font-size:12px; color:var(--muted); }
  .badge { font-size:11px; font-weight:600; letter-spacing:.04em; color:var(--ok); }
  .warn .badge { color:var(--warn); } .crit .badge { color:var(--bad); }
  .t-val { font-size:20px; font-weight:600; margin-top:2px; }
  .t-sub { font-size:12px; color:var(--muted); margin-top:2px; overflow-wrap:anywhere; }
  .bar { height:6px; background:var(--track); border-radius:3px; margin-top:8px; overflow:hidden; }
  .bar i { display:block; height:100%; background:var(--ok); }
  .warn .bar i { background:var(--warn); } .crit .bar i { background:var(--bad); }
  td a { color:var(--accent); }
  td.size { white-space:nowrap; }
</style>
</head>
<body>
<div class="wrap">
  <header>
    <div>
      <h1 id="title">Docker Host</h1>
      <div class="sub" id="sub">Loading…</div>
    </div>
    <input type="search" id="filter" placeholder="Filter services" aria-label="Filter services">
  </header>
  <main id="main"></main>
</div>
<footer id="foot"></footer>
<script>
"use strict";
const $ = (s) => document.querySelector(s);
const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; };
let CONFIG = null;

function ago(iso) {
  const s = Math.max(0, Math.round((Date.now() - new Date(iso).getTime()) / 1000));
  if (s < 90) return s + "s ago";
  if (s < 5400) return Math.round(s / 60) + " min ago";
  return Math.round(s / 3600) + " h ago";
}

function render(cfg) {
  CONFIG = cfg;
  document.title = cfg.title;
  $("#title").textContent = cfg.title;
  $("#sub").textContent = cfg.host + (cfg.health ? " · checking status…" : "");
  const main = $("#main");
  main.replaceChildren();
  const hs = el("section"); hs.id = "host"; hs.hidden = true; main.append(hs);
  if (!cfg.groups.length) main.append(el("p", "empty", "Nothing here yet. Turn apps on in the docker-dashboard menu (3) or add links (4)."));
  for (const g of cfg.groups) {
    const sec = el("section"); sec.dataset.group = "1";
    sec.append(el("h2", null, g.name));
    const grid = el("div", "grid");
    for (const s of g.items) {
      const a = el("a", "card"); a.href = s.url; a.target = "_blank"; a.rel = "noopener";
      a.dataset.url = s.url; a.dataset.search = (s.name + " " + s.url + " " + s.desc).toLowerCase();
      const n = el("div", "name"); const d = el("span", "dot"); d.title = "status unknown";
      n.append(d, document.createTextNode(s.name));
      a.append(n, el("div", "url", s.url));
      if (s.desc) a.append(el("div", "desc", s.desc));
      if (s.alt) a.append(el("div", "url", "direct: " + s.alt));
      grid.append(a);
    }
    sec.append(grid); main.append(sec);
  }
  if (cfg.files) {
    const sec = el("section", null); sec.id = "files";
    sec.append(el("h2", null, "Files"));
    sec.append(el("p", "empty", "Loading file list…"));
    main.append(sec);
    loadFiles();
  }
  $("#foot").textContent = "docker-dashboard v" + cfg.version + " · page generated " + new Date(cfg.generated).toLocaleString();
  applyFilter();
}

function applyFilter() {
  const q = $("#filter").value.trim().toLowerCase();
  document.querySelectorAll("a.card").forEach(a => { a.style.display = !q || a.dataset.search.includes(q) ? "" : "none"; });
  document.querySelectorAll("section[data-group]").forEach(s => {
    s.style.display = [...s.querySelectorAll("a.card")].some(a => a.style.display !== "none") ? "" : "none";
  });
}

async function loadStatus() {
  if (!CONFIG || !CONFIG.health) return;
  try {
    const r = await fetch("status.json", { cache: "no-store" });
    if (!r.ok) throw new Error(r.status);
    const st = await r.json();
    let up = 0, down = 0;
    document.querySelectorAll("a.card").forEach(a => {
      const res = st.results[a.dataset.url]; const d = a.querySelector(".dot");
      d.className = "dot"; d.title = "status unknown";
      if (!res) return;
      d.classList.add(res.state);
      d.title = res.state === "up" ? "up · HTTP " + res.code + " · " + res.ms + " ms" : "not responding";
      res.state === "up" ? up++ : down++;
    });
    $("#sub").textContent = CONFIG.host + " · " + up + " up, " + down + " down · checked " + ago(st.generated);
  } catch (e) {
    $("#sub").textContent = CONFIG.host + " · status not available yet";
  }
}

const WORD = { ok: "OK", warn: "HIGH", crit: "CRITICAL" };
function fmtKb(k) { return k >= 1073741824 ? (k / 1073741824).toFixed(1) + " TB" : k >= 1048576 ? (k / 1048576).toFixed(1) + " GB" : Math.round(k / 1024) + " MB"; }
function fmtUp(s) { const d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60); return (d ? d + "d " : "") + h + "h " + m + "m"; }
function tile(label, level, value, sub, pct) {
  const t = el("div", "tile " + (level || "ok"));
  const head = el("div", "t-head"); head.append(el("span", null, label), el("span", "badge", WORD[level] || ""));
  t.append(head, el("div", "t-val", value));
  if (sub) t.append(el("div", "t-sub", sub));
  if (pct != null) { const b = el("div", "bar"), i = el("i"); i.style.width = Math.min(100, Math.max(0, pct)) + "%"; b.append(i); t.append(b); }
  return t;
}
async function loadHost() {
  const sec = $("#host");
  if (!sec) return;
  try {
    const r = await fetch("host.json", { cache: "no-store" });
    if (!r.ok) throw new Error(r.status);
    const h = await r.json();
    const grid = el("div", "tiles");
    grid.append(tile("CPU", h.cpu.level, h.cpu.busy + "%", "load " + h.cpu.load[1] + " \u00b7 " + h.cpu.cores + " cores", h.cpu.busy));
    grid.append(tile("Memory", h.memory.level, h.memory.pct + "%", fmtKb(h.memory.usedKb) + " of " + fmtKb(h.memory.totalKb), h.memory.pct));
    if (h.swap.totalKb > 0) grid.append(tile("Swap", h.swap.level, h.swap.pct + "%", fmtKb(h.swap.usedKb) + " of " + fmtKb(h.swap.totalKb), h.swap.pct));
    for (const d of h.disks) grid.append(tile("Disk " + d.mount, d.level, d.pct + "%", fmtKb(d.usedKb) + " of " + fmtKb(d.sizeKb), d.pct));
    const ct = tile("Containers", h.containers.level, h.containers.running + " / " + h.containers.total,
                    h.containers.problems.length ? h.containers.problems.join(" \u00b7 ") : "all running or cleanly stopped", null);
    grid.append(ct);
    grid.append(tile("Uptime", "ok", fmtUp(h.uptime), h.os, null));
    const head = el("h2", null, "Host \u00b7 " + h.hostname + " \u00b7 checked " + ago(h.generated));
    sec.replaceChildren(head, grid);
    sec.hidden = false;
  } catch (e) { sec.hidden = true; }
}

function copyBtn(text) {
  const b = el("button", null, "Copy");
  b.type = "button";
  b.addEventListener("click", async () => {
    try { await navigator.clipboard.writeText(text); b.textContent = "Copied"; }
    catch (e) { b.textContent = "Select & copy"; }
    setTimeout(() => (b.textContent = "Copy"), 1500);
  });
  return b;
}

function fmtSize(n) { return n < 1024 ? n + " B" : n < 1048576 ? (n / 1024).toFixed(1) + " KB" : (n / 1048576).toFixed(1) + " MB"; }

async function loadFiles() {
  const sec = $("#files");
  try {
    const r = await fetch("files-index/", { cache: "no-store" });
    if (!r.ok) throw new Error(r.status);
    const list = (await r.json()).filter(f => f.type === "file");
    sec.querySelector("p").remove();
    if (!list.length) { sec.append(el("p", "empty", "The file share is empty.")); return; }
    const host = location.hostname;
    const httpBase = "http://" + host + (CONFIG.httpPort === 80 ? "" : ":" + CONFIG.httpPort) + "/files/";
    const httpsBase = location.origin + "/files/";
    const wrap = el("div", "tablewrap"); const t = el("table");
    const hr = el("tr"); ["File", "Size", "Download on the target"].forEach(h => hr.append(el("th", null, h)));
    t.append(hr);
    for (const f of list) {
      const tr = el("tr");
      const a = el("a", null, f.name); a.href = "files/" + encodeURIComponent(f.name);
      const td1 = el("td"); td1.append(a);
      const td3 = el("td");
      const cmds = ["curl -fkLO " + httpsBase + encodeURIComponent(f.name)];
      if (CONFIG.filesHttp) cmds.push("curl -fLO " + httpBase + encodeURIComponent(f.name));
      cmds.forEach((c, i) => { const line = el("div"); if (i) line.style.marginTop = "4px"; line.append(el("code", null, c), copyBtn(c)); td3.append(line); });
      tr.append(td1, el("td", "size", fmtSize(f.size || 0)), td3);
      t.append(tr);
    }
    wrap.append(t); sec.append(wrap);
  } catch (e) {
    sec.querySelector("p").textContent = "File list not available.";
  }
}

$("#filter").addEventListener("input", applyFilter);
fetch("services.json", { cache: "no-store" })
  .then(r => { if (!r.ok) throw new Error(r.status); return r.json(); })
  .then(cfg => { render(cfg); loadStatus(); loadHost(); setInterval(() => { loadStatus(); loadHost(); }, 60000); })
  .catch(() => { $("#sub").textContent = "services.json could not be loaded -- run docker-dashboard --apply"; });
</script>
</body>
</html>
HTML
}

# systemd OnCalendar for the update timer
render_oncalendar() {   # render_oncalendar SCHEDULE DAY HH:MM
    case "$1" in
        daily)  printf '*-*-* %s:00' "$3" ;;
        weekly) printf '%s *-*-* %s:00' "$2" "$3" ;;
        *)      return 1 ;;
    esac
}


# -----------------------------------------------------------------------------
# HOST PREPARATION (after the settings are known, before anything is deployed)
# -----------------------------------------------------------------------------
readonly BASE_PACKAGES="ca-certificates curl gnupg openssl iproute2 gawk sed util-linux diffutils tar gzip openssh-client bind9-dnsutils"

ensure_base_packages() {
    local -a missing=() p
    for p in $BASE_PACKAGES; do dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p"); done
    if (( ${#missing[@]} )); then
        log_info "Installing base packages: ${missing[*]}"
        run_logged apt-get update
        run_logged apt-get install -y "${missing[@]}"
    fi
    log_ok "Base packages present"
}

resolved_stub_active() { ss -Hlnp "sport = :53" 2>/dev/null | grep -q '"systemd-resolve"'; }
resolved_dropin() { printf '%s/docker-dashboard-no-stub.conf' "$DD_RESOLVED_DIR"; }
host_dns_ok() { getent hosts download.docker.com >/dev/null 2>&1 || getent hosts github.com >/dev/null 2>&1; }

# free_resolved_stub -- Pi-hole needs :53. Turn off only resolved's stub listener; the host keeps
# resolving through the upstream servers resolved already uses. Rolled back if host DNS breaks.
free_resolved_stub() {
    log_info "systemd-resolved's stub listener (127.0.0.53) holds port 53, which Pi-hole needs."
    log_info "Fix: switch off only the stub listener and point $DD_RESOLV_CONF at resolved's upstream DNS list."
    confirm "Apply that now?" y || return 1
    if (( DRY_RUN )); then
        run write "$(resolved_dropin)"; run ln -sf "$DD_RESOLVED_UPSTREAM" "$DD_RESOLV_CONF"; run systemctl restart systemd-resolved
        return 0
    fi
    local orig=""
    [[ -L "$DD_RESOLV_CONF" ]] && orig=$(readlink "$DD_RESOLV_CONF")
    mkdir -p "$DD_STATE_DIR"
    if [[ ! -f "$DD_STATE_DIR/resolv.conf.orig" ]]; then
        if [[ -n "$orig" ]]; then printf 'link %s\n' "$orig" >"$DD_STATE_DIR/resolv.conf.orig"
        else { printf 'file\n'; cat "$DD_RESOLV_CONF" 2>/dev/null; } >"$DD_STATE_DIR/resolv.conf.orig"; fi
    fi
    mkdir -p "$DD_RESOLVED_DIR"
    printf '# Managed by %s: Pi-hole serves DNS on port 53\n[Resolve]\nDNSStubListener=no\n' "$SCRIPT_NAME" \
        | write_file "$(resolved_dropin)" 644 root:root
    # only repoint resolv.conf when it is the stub (127.0.0.53); a hand-written one is left alone
    if [[ "$orig" == *stub-resolv.conf ]] || grep -q '^nameserver 127\.0\.0\.53' "$DD_RESOLV_CONF" 2>/dev/null; then
        if [[ -s "$DD_RESOLVED_UPSTREAM" ]]; then ln -sf "$DD_RESOLVED_UPSTREAM" "$DD_RESOLV_CONF"
        else log_warn "$DD_RESOLVED_UPSTREAM is missing; $DD_RESOLV_CONF left as it was."; fi
    fi
    systemctl restart systemd-resolved
    sleep 2
    if ! host_dns_ok; then
        log_error "Host DNS stopped working after the change -- rolling back."
        restore_resolved_stub quiet
        die "systemd-resolved has no upstream DNS of its own. Give the host a DNS server (other than this Pi-hole) in its network config, then run this again."
    fi
    resolved_stub_active && die "systemd-resolved still holds port 53 (check $DD_RESOLVED_DIR)."
    log_ok "Port 53 freed; host DNS still works (nameservers: $(awk '/^nameserver/ {printf "%s ", $2}' "$DD_RESOLV_CONF" 2>/dev/null))"
}

restore_resolved_stub() {   # undo free_resolved_stub (uninstall, or rollback)
    [[ -f "$(resolved_dropin)" ]] || return 0
    [[ "${1:-}" == quiet ]] || confirm "Turn systemd-resolved's stub listener back on (Pi-hole no longer needs port 53)?" y || return 0
    run rm -f "$(resolved_dropin)"
    local how=""
    [[ -f "$DD_STATE_DIR/resolv.conf.orig" ]] && how=$(head -n1 "$DD_STATE_DIR/resolv.conf.orig")
    case "$how" in
        link\ *) run ln -sf "${how#link }" "$DD_RESOLV_CONF" ;;
        file)    (( DRY_RUN )) || tail -n +2 "$DD_STATE_DIR/resolv.conf.orig" >"$DD_RESOLV_CONF" ;;
    esac
    run rm -f "$DD_STATE_DIR/resolv.conf.orig"
    run systemctl restart systemd-resolved
    log_ok "systemd-resolved stub listener restored"
}

# host_checks -- things that would bite later; warnings only
host_checks() {
    local parent avail_g need_g=10 mem_g code
    parent=$STACKS_DIR; while [[ ! -d "$parent" ]]; do parent=$(dirname "$parent"); done
    app_on gvm && need_g=30
    avail_g=$(df -Pk "$parent" | awk 'NR==2 {print int($4/1024/1024)}')
    if (( avail_g < need_g )); then log_warn "Only ${avail_g} GiB free under $parent (want ${need_g}+ for images and data)."
    else log_ok "Disk: ${avail_g} GiB free under $parent"; fi
    mem_g=$(awk '/^MemTotal:/ {print int($2/1024/1024 + 0.5)}' /proc/meminfo)
    if app_on gvm && (( mem_g < 8 )); then log_warn "Greenbone wants 8 GB RAM; this host has ${mem_g} GB."
    else log_ok "Memory: ${mem_g} GB"; fi
    if [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == yes ]]; then log_ok "Clock is NTP-synchronised"
    else log_warn "Clock is not NTP-synchronised (certificate checks and Prometheus need correct time): timedatectl set-ntp true"; fi
    if [[ -n "$DET_IFACE" ]] && ip -4 -o addr show dev "$DET_IFACE" 2>/dev/null | grep -q ' dynamic '; then
        app_on pihole && log_warn "$DET_IP on $DET_IFACE is a DHCP lease. A DNS server should have a static IP or a DHCP reservation."
    fi
    if [[ "${CFG[HOST_ADDR]}" != auto && "${CFG[HOST_ADDR]}" != "$DET_IP" ]]; then
        log_info "Names will point at ${CFG[HOST_ADDR]}; this host is $DET_IP right now (fine when it moves there at cutover)."
    fi
    if host_dns_ok; then log_ok "Host DNS resolves"; else log_warn "This host cannot resolve names; image pulls will fail."; fi
    code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' https://registry-1.docker.io/v2/ 2>/dev/null || true)
    if [[ "$code" == 401 || "$code" == 200 ]]; then log_ok "Docker Hub reachable"
    else log_warn "Docker Hub not reachable (HTTP ${code:-000}); image pulls will fail."; fi
    return 0
}

host_prepare() {
    log_step "Host preparation"
    detect_network
    ensure_base_packages
    host_checks
}

# -----------------------------------------------------------------------------
# PORTS
# -----------------------------------------------------------------------------
is_own_project() {
    [[ "$1" == "$PROJECT_NAME" || "$1" == "$APP_PREFIX"* ]] && return 0
    # list captured first: `producer | grep -q` fails under pipefail when grep exits early (SIGPIPE)
    [[ -n "$STACKS_DIR" && -n "$1" ]] || return 1
    local l; l=$(custom_managed_projects)
    [[ $'\n'"$l"$'\n' == *$'\n'"$1"$'\n'* ]]
}

# docker_ps_port_users PORT PROTO  (stdin: "name<TAB>ports<TAB>project") -> foreign container names
docker_ps_port_users() {
    awk -F'\t' -v p="$1" -v proto="${2:-tcp}" -v pre="$APP_PREFIX" -v self="$PROJECT_NAME" '
        $3 == self || index($3, pre) == 1 { next }
        { n = split($2, a, /, /); for (i = 1; i <= n; i++) if (a[i] ~ (":" p "->") && a[i] ~ ("/" proto "$")) { print $1; break } }'
}

# check_port PORT PROTO LABEL -- die with guidance if something else holds it
check_port() {
    local port=$1 proto=$2 label=$3 users procs c img proj files dir sockflag=t
    [[ "$proto" == udp ]] && sockflag=u
    users=$( { docker ps --format '{{.Names}}\t{{.Ports}}\t{{.Label "com.docker.compose.project"}}' 2>/dev/null || true; } \
             | docker_ps_port_users "$port" "$proto" | sort -u | xargs)
    procs=$(ss -Hl${sockflag}np "sport = :$port" 2>/dev/null | grep -v '"docker-proxy"' | sed -n 's/.*users:(("\([^"]*\)".*/\1/p' | sort -u | xargs || true)
    [[ -z "$users" && -z "$procs" ]] && { log_ok "Port $port/$proto ($label) is free"; return 0; }
    log_error "Port $port/$proto ($label) is in use by: ${users:+container(s) $users }${procs:+process(es) $procs}"
    for c in $users; do
        img=$(docker inspect -f '{{.Config.Image}}' "$c" 2>/dev/null || true)
        proj=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$c" 2>/dev/null || true)
        files=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "$c" 2>/dev/null || true)
        dir=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$c" 2>/dev/null || true)
        if [[ -n "$proj" ]]; then
            log_info "  '$c' is compose-managed: edit ${files//,/ } (in $dir) and change \"$port:...\" to a free host port."
        else
            log_info "  '$c' was started with docker run: re-create it with a different -p host port."
        fi
        [[ "${img,,}" == *pihole* ]] && log_info "  If this is the Pi-hole you are replacing, stop it first: docker stop $c"
    done
    if [[ " $procs " == *" systemd-resolve "* ]]; then
        log_info "  systemd-resolved's stub listener holds :53. Answer yes when asked, or free it by hand:"
        log_info "    mkdir -p /etc/systemd/resolved.conf.d && printf '[Resolve]\\nDNSStubListener=no\\n' > /etc/systemd/resolved.conf.d/no-stub.conf"
        log_info "    ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf && systemctl restart systemd-resolved"
    fi
    return 1
}

PORTS_CHECKED=0
ports_wanted() {   # every host port this configuration publishes: "port/proto<TAB>label"
    local a
    proxy_on && printf '%s/tcp\tdashboard HTTP\n%s/tcp\tdashboard HTTPS\n' "${CFG[HTTP_PORT]}" "${CFG[HTTPS_PORT]}"
    for a in $(enabled_apps); do app_host_ports "$a"; done
    custom_host_ports
}

check_ports() {
    (( PORTS_CHECKED )) && return 0
    log_step "Port check"
    local rc=0 a pp label
    if app_on pihole && [[ "${CFG[PIHOLE_DNS_PORT]}" == 53 ]] && resolved_stub_active; then
        free_resolved_stub || true
    fi
    ! proxy_on || [[ "${CFG[HTTP_PORT]}" != "${CFG[HTTPS_PORT]}" ]] || die "HTTP and HTTPS ports must differ."
    local -A seen=()
    while IFS=$'\t' read -r pp label; do
        [[ -n "$pp" ]] || continue
        if [[ -n "${seen[$pp]:-}" ]]; then log_error "Port $pp is assigned twice (${seen[$pp]} and $label)"; rc=1; continue; fi
        seen[$pp]=$label
        check_port "${pp%/*}" "${pp#*/}" "$label" || rc=1
    done < <(ports_wanted)
    (( rc == 0 )) || die "Free the port(s) above, or change them in Settings / Apps, then run this again."
    PORTS_CHECKED=1
}

# -----------------------------------------------------------------------------
# CERTIFICATE (selfsigned | custom files | fetch over scp, e.g. from OPNsense acme.sh)
# -----------------------------------------------------------------------------
cert_sans() {   # cert_sans HOST EXTRA_NAMES -> subjectAltName value
    local -a out=(); local n h=$1
    local -A seen=()
    local -a names=( "$h" )
    [[ -n "${CFG[DOMAIN]:-}" ]] && names+=( "*.${CFG[DOMAIN]}" "${CFG[DOMAIN]}" )
    local -a more=()
    read -ra more <<<"$(hostname -s 2>/dev/null) $(hostname -f 2>/dev/null) ${2//,/ }"
    names+=( ${more[@]+"${more[@]}"} )
    for n in "${names[@]}"; do
        [[ -n "$n" && -z "${seen[$n]:-}" ]] || continue
        seen[$n]=1
        if valid_ipv4 "$n"; then out+=("IP:$n"); elif valid_hostname "${n#\*.}"; then out+=("DNS:$n"); fi
    done
    local IFS=,; printf '%s' "${out[*]}"
}

cert_names_needed() {   # hostnames the certificate should cover
    local key title sub _r
    dash_host; echo
    while IFS='|' read -r key title sub _r; do fqdn "$sub"; echo; done < <(all_endpoints)
}

# cert_check CRT KEY -> 0 ok; prints problems
cert_check() {
    local crt=$1 key=$2 a b n bad=0
    a=$(openssl x509 -in "$crt" -noout -pubkey 2>/dev/null | sha256sum)
    b=$(openssl pkey -in "$key" -pubout 2>/dev/null | sha256sum)
    [[ -n "$a" && "$a" == "$b" ]] || { log_error "Certificate and key do not match ($crt / $key)."; return 1; }
    openssl x509 -in "$crt" -noout -checkend 0 >/dev/null 2>&1 || { log_error "Certificate has expired."; return 1; }
    openssl x509 -in "$crt" -noout -checkend 1209600 >/dev/null 2>&1 || log_warn "Certificate expires within 14 days."
    while IFS= read -r n; do
        [[ -n "$n" ]] || continue
        openssl x509 -in "$crt" -noout -checkhost "$n" 2>/dev/null | grep -q 'does match' || { log_warn "Certificate does not cover $n"; bad=1; }
    done < <(cert_names_needed)
    (( bad )) && log_warn "Browsers will warn for the names above."
    return 0
}

cert_fetch() {   # scp the cert pair from CERT_FETCH_SOURCE into $DD_CONF_DIR/certs-fetched
    local src=${CFG[CERT_FETCH_SOURCE]%/} dst="$DD_CONF_DIR/certs-fetched" t
    [[ -n "$src" ]] || die "CERT_FETCH_SOURCE is not set (Settings -> Certificate)."
    [[ -f "$FETCH_KEY" ]] || die "No fetch key yet: run Certificate menu -> create fetch key (or --cert-fetch-key)."
    (( DRY_RUN )) && { run scp "$src/${CFG[CERT_FETCH_CERT]}" "$src/${CFG[CERT_FETCH_KEY]}" "$dst/"; return 0; }
    t=$(mktemp -d)
    if ! scp -q -i "$FETCH_KEY" -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new \
            -o UserKnownHostsFile="$FETCH_KNOWN_HOSTS" "$src/${CFG[CERT_FETCH_CERT]}" "$src/${CFG[CERT_FETCH_KEY]}" "$t/" 2>"$t/err"; then
        log_error "Fetching the certificate from $src failed: $(tr '\n' ' ' <"$t/err")"
        rm -rf "$t"; return 1
    fi
    mkdir -p "$dst"; chmod 700 "$dst"
    install -m 644 "$t/${CFG[CERT_FETCH_CERT]}" "$dst/fullchain.pem"
    install -m 600 "$t/${CFG[CERT_FETCH_KEY]}" "$dst/privkey.pem"
    rm -rf "$t"
    log_ok "Certificate fetched from $src"
}

cert_fetch_key() {
    if [[ ! -f "$FETCH_KEY" ]]; then
        mkdir -p "$DD_CONF_DIR"
        run ssh-keygen -q -t ed25519 -N "" -C "docker-dashboard@$(hostname -s)" -f "$FETCH_KEY"
        log_ok "Created $FETCH_KEY"
    fi
    log_info "Public key -- add it to the account named in CERT_FETCH_SOURCE (OPNsense: System -> Access -> Users -> Authorized keys):"
    printf '\n    %s\n\n' "$(cat "$FETCH_KEY.pub" 2>/dev/null)"
}

# -----------------------------------------------------------------------------
# CERTIFICATE PUSH (CERT_MODE=push): another host (e.g. the OPNsense deployer) pushes the pair
#   cat fullchain.pem privkey.pem | ssh ddcertpush@host
# The push user's key is forced to "sudo -n docker-dashboard --cert-receive" (no shell, no forwarding),
# and sudoers allows only that exact command. The last stdout line is machine-readable:
#   DD-CERT-RECEIVE OK changed|unchanged sha256=<FP> notafter=<DATE>
#   DD-CERT-RECEIVE FAIL <reason>
# -----------------------------------------------------------------------------
pem_split() {   # pem_split IN CRT_OUT KEY_OUT -> certificates (in order) and the one private key
    awk -v c="$2" -v k="$3" '
        /^-----BEGIN CERTIFICATE-----/            { o = c; nc++ }
        /^-----BEGIN ([A-Z]+ )?PRIVATE KEY-----/  { o = k; nk++ }
        o != ""                                   { print > o }
        /^-----END /                              { o = "" }
        END { exit (nc >= 1 && nk == 1) ? 0 : 1 }' "$1"
}

live_cert_fp() {   # what the proxy serves on this host right now
    local sni; sni=$(dash_host 2>/dev/null || true)
    echo | timeout 5 openssl s_client -connect "127.0.0.1:${CFG[HTTPS_PORT]:-443}" ${sni:+-servername "$sni"} 2>/dev/null \
        | openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//'
}
cert_fp() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//'; }
cert_not_live() {   # 0 when the proxy answers with a different certificate than the deployed file
    local live; live=$(live_cert_fp)
    [[ -n "$live" && "$live" != "$(cert_fp "$DEPLOY_DIR/certs/dashboard.crt")" ]]
}

cert_receive_fail() { printf 'DD-CERT-RECEIVE FAIL %s\n' "$*"; _log_file ERROR "cert-receive: $*"; exit 1; }

cert_receive() {
    require_config
    [[ "${CFG[CERT_MODE]}" == push ]] || cert_receive_fail "CERT_MODE is ${CFG[CERT_MODE]}, not push"
    (( DRY_RUN )) && { log_info "Dry run: would validate stdin and install it into $PUSH_DIR"; return 0; }
    local t n before after state=unchanged
    t=$(mktemp -d); chmod 700 "$t"
    # shellcheck disable=SC2064
    trap "rm -rf '$t'" EXIT
    # bounded read: a stalled or wrong client (e.g. scp/sftp) must not hold the lock
    timeout 30 head -c $((PUSH_MAX_BYTES + 1)) >"$t/in" || [[ $? != 124 ]] || cert_receive_fail "timed out waiting for input"
    n=$(wc -c <"$t/in")
    (( n > 0 )) || cert_receive_fail "nothing received on stdin"
    (( n <= PUSH_MAX_BYTES )) || cert_receive_fail "input larger than $PUSH_MAX_BYTES bytes"
    pem_split "$t/in" "$t/crt" "$t/key" || cert_receive_fail "expected certificate(s) followed by exactly one private key (PEM)"
    openssl x509 -in "$t/crt" -noout 2>/dev/null || cert_receive_fail "certificate does not parse"
    cert_check "$t/crt" "$t/key" >&2 || cert_receive_fail "certificate rejected (key mismatch or expired)"
    mkdir -p "$PUSH_DIR"; chmod 700 "$PUSH_DIR"
    if ! cmp -s "$t/crt" "$PUSH_DIR/fullchain.pem" || ! cmp -s "$t/key" "$PUSH_DIR/privkey.pem"; then
        install -m 600 -o root -g root "$t/key" "$PUSH_DIR/privkey.pem.new"
        install -m 644 -o root -g root "$t/crt" "$PUSH_DIR/fullchain.pem.new"
        mv -f "$PUSH_DIR/privkey.pem.new" "$PUSH_DIR/privkey.pem"
        mv -f "$PUSH_DIR/fullchain.pem.new" "$PUSH_DIR/fullchain.pem"
        log_ok "Stored the pushed certificate in $PUSH_DIR" >&2
    fi
    before=$(sha256sum "$DEPLOY_DIR/certs/dashboard.crt" 2>/dev/null | cut -c1-16)
    ensure_cert >&2
    after=$(sha256sum "$DEPLOY_DIR/certs/dashboard.crt" 2>/dev/null | cut -c1-16)
    if [[ "$before" != "$after" ]] || cert_not_live; then
        dashboard_reload >&2; state=changed
    fi
    # nginx reloads asynchronously: wait until the proxy really serves it, so the caller's TLS check passes
    local fp live=no i=1
    fp=$(cert_fp "$DEPLOY_DIR/certs/dashboard.crt")
    proxy_on || { i=99; live=n/a; }    # no nginx on this host: nothing to wait for
    for (( ; i <= 10; i++ )); do
        [[ "$(live_cert_fp)" == "$fp" ]] && { live=yes; break; }
        sleep 1
    done
    [[ "$live" != no ]] || log_warn "nginx is not serving the new certificate yet (is $CONTAINER_NAME running?)" >&2
    printf 'DD-CERT-RECEIVE OK %s sha256=%s notafter=%s live=%s\n' "$state" "$fp" \
        "$(openssl x509 -in "$DEPLOY_DIR/certs/dashboard.crt" -noout -enddate 2>/dev/null | sed 's/^notAfter=//; s/ /_/g')" "$live"
    _log_file INFO "cert-receive: $state $(cert_fp "$DEPLOY_DIR/certs/dashboard.crt")"
}

push_authorized_line() {   # push_authorized_line PUBKEY_LINE [FROM]
    local opts="restrict"
    [[ -n "${2:-}" ]] && opts+=",from=\"$2\""
    printf '%s,command="sudo -n %s --cert-receive" %s\n' "$opts" "$DD_INSTALL_BIN" "$1"
}
push_sudoers_line() { printf '%s ALL=(root) NOPASSWD: %s --cert-receive\n' "$1" "$DD_INSTALL_BIN"; }

cert_push_setup() {   # cert_push_setup [PUBKEY_FILE|-]  -- create the push user, forced command and sudoers rule
    require_config
    local u=${CFG[CERT_PUSH_USER]} from=${CFG[CERT_PUSH_FROM]} src=${1:-} key home sud
    log_step "Certificate push receiver (user $u)"
    if [[ -n "$src" && "$src" != - ]]; then key=$(grep -m1 -E '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-[a-z0-9-]+) ' "$src" 2>/dev/null || true)
    elif [[ "$src" == - ]] || ! is_tty; then key=$(grep -m1 -E '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-[a-z0-9-]+) ' || true)
    else
        log_info "Paste the deployer's PUBLIC key (one line: ssh-ed25519 AAAA... comment)."
        log_info "On OPNsense, create it with: ssh-keygen -t ed25519 -N '' -f /root/ssl_certs/docker_push_ed25519"
        read -rp "  Public key: " key || true
    fi
    key=$(trim "${key:-}")
    [[ -n "$key" ]] && ssh-keygen -l -f /dev/stdin <<<"$key" >/dev/null 2>&1 || die "That is not an SSH public key."
    command -v sudo >/dev/null 2>&1 || { log_info "Installing sudo"; run apt-get install -y -qq sudo; }
    if ! id "$u" >/dev/null 2>&1; then
        run useradd --system --create-home --shell /bin/sh --comment "docker-dashboard certificate push" "$u"
        log_ok "Created system user $u (no password; key login only)"
    fi
    # "!" (locked) makes sshd refuse even key logins when UsePAM is off; "*" = no password, keys still work
    [[ "$(getent shadow "$u" 2>/dev/null | cut -d: -f2)" == "*" ]] || run usermod -p '*' "$u"
    home=$(getent passwd "$u" | cut -d: -f6); [[ -n "$home" ]] || home="/home/$u"
    run install -d -m 700 -o "$u" -g "$u" "$home/.ssh"
    push_authorized_line "$key" "$from" | write_file "$home/.ssh/authorized_keys" 600 "$u:$u"
    sud="$DD_SUDOERS_DIR/docker-dashboard-certpush"
    if (( DRY_RUN )); then run write "$sud"
    else
        local tmp; tmp=$(mktemp)
        push_sudoers_line "$u" >"$tmp"
        visudo -cf "$tmp" >/dev/null || { rm -f "$tmp"; die "visudo rejected the sudoers rule."; }
        mkdir -p "$DD_SUDOERS_DIR"; install -m 440 -o root -g root "$tmp" "$sud"; rm -f "$tmp"
        log_ok "Wrote $sud"
    fi
    [[ -x "$DD_INSTALL_BIN" ]] || log_warn "$DD_INSTALL_BIN is missing: run --install or --apply once so the forced command exists."
    if [[ "${CFG[CERT_MODE]}" != push ]]; then
        log_warn "CERT_MODE is ${CFG[CERT_MODE]}: pushes are refused until it is 'push' (Settings -> Certificate)."
    fi
    log_info "Deployer side: DOCKER_SSH_USER=$u, DOCKER_IP=$(eff_host), key = the private half of the key above."
    log_info "Test from the deployer:  cat fullchain.pem privkey.pem | ssh -i KEY $u@$(eff_host)"
    [[ -n "$from" ]] || log_info "Tip: set CERT_PUSH_FROM to the deployer's IP so the key only works from there."
}

ensure_cert() {
    log_step "TLS certificate (${CFG[CERT_MODE]})"
    local dir="$DEPLOY_DIR/certs" crt key src_c src_k
    crt="$dir/dashboard.crt"; key="$dir/dashboard.key"
    local mode=${CFG[CERT_MODE]}
    if [[ "$mode" == push && ! ( -s "$PUSH_DIR/fullchain.pem" && -s "$PUSH_DIR/privkey.pem" ) ]]; then
        log_warn "No certificate pushed yet: serving a temporary self-signed one until the first push (--cert-receive)."
        mode=selfsigned
    fi
    case "$mode" in
        custom|fetch|push)
            if [[ "$mode" == push ]]; then
                src_c="$PUSH_DIR/fullchain.pem"; src_k="$PUSH_DIR/privkey.pem"
            elif [[ "$mode" == fetch ]]; then
                if ! cert_fetch; then
                    CERT_FETCH_FAILED=1
                    [[ -s "$DD_CONF_DIR/certs-fetched/fullchain.pem" ]] || die "No certificate available yet."
                    log_warn "Using the last fetched certificate."
                fi
                src_c="$DD_CONF_DIR/certs-fetched/fullchain.pem"; src_k="$DD_CONF_DIR/certs-fetched/privkey.pem"
            else
                src_c=${CFG[CERT_FILE]}; src_k=${CFG[CERT_KEY_FILE]}
            fi
            (( DRY_RUN )) && [[ ! -r "$src_c" ]] && { run install "$src_c" "$crt"; return 0; }
            [[ -r "$src_c" && -r "$src_k" ]] || die "Certificate/key not readable: $src_c / $src_k"
            cert_check "$src_c" "$src_k" || die "Refusing to deploy this certificate."
            write_file "$crt" 644 root:root <"$src_c"
            write_file "$key" 600 root:root <"$src_k"
            log_ok "Using $(openssl x509 -in "$src_c" -noout -subject 2>/dev/null | sed 's/^subject=//'), $(openssl x509 -in "$src_c" -noout -enddate 2>/dev/null | sed 's/notAfter=/expires /')"
            return 0 ;;
    esac
    local sans reason=""
    sans=$(cert_sans "$(eff_host)" "${CFG[EXTRA_NAMES]}")
    if [[ ! -s "$crt" || ! -s "$key" ]]; then reason="none present"
    elif [[ "$(state_get cert_sans)" != "$sans" ]]; then reason="names changed"
    elif ! openssl x509 -in "$crt" -noout -checkend 2592000 >/dev/null 2>&1; then reason="expires within 30 days"
    fi
    if [[ -z "$reason" ]]; then
        log_ok "Self-signed cert current ($(openssl x509 -in "$crt" -noout -enddate | sed 's/notAfter=/expires /'))"
        return 0
    fi
    log_info "Generating self-signed cert ($reason): $sans, ${CFG[CERT_DAYS]} days"
    if (( DRY_RUN )); then run openssl req -x509 ...; return 0; fi
    local t; t=$(mktemp -d)
    openssl req -x509 -nodes -newkey rsa:2048 -sha256 -days "${CFG[CERT_DAYS]}" \
        -subj "/CN=$(dash_host || true)" -addext "subjectAltName=$sans" \
        -addext "basicConstraints=critical,CA:FALSE" -addext "extendedKeyUsage=serverAuth" \
        -keyout "$t/k" -out "$t/c" >/dev/null 2>&1 \
        || openssl req -x509 -nodes -newkey rsa:2048 -sha256 -days "${CFG[CERT_DAYS]}" -subj "/CN=$(eff_host)" \
              -addext "subjectAltName=$sans" -keyout "$t/k" -out "$t/c" >/dev/null 2>&1 \
        || { rm -rf "$t"; die "openssl failed to create the certificate."; }
    mkdir -p "$dir"
    write_file "$crt" 644 root:root <"$t/c"
    write_file "$key" 600 root:root <"$t/k"
    rm -rf "$t"
    state_set cert_sans "$sans"
    log_ok "Certificate written: $crt"
}

# cert_refresh -- timer/path-unit entry point: fetch or re-read, deploy only if it changed
cert_refresh() {
    require_config
    [[ "${CFG[CERT_MODE]}" == selfsigned ]] && { ensure_cert; dashboard_reload; return 0; }
    local before after
    before=$(sha256sum "$DEPLOY_DIR/certs/dashboard.crt" 2>/dev/null | cut -c1-16)
    ensure_cert
    after=$(sha256sum "$DEPLOY_DIR/certs/dashboard.crt" 2>/dev/null | cut -c1-16)
    if [[ "$before" != "$after" ]] || cert_not_live; then dashboard_reload; log_ok "New certificate is live"
    else log_info "Certificate unchanged"; fi
    (( CERT_FETCH_FAILED == 0 ))   # non-zero for the timer's journal when the fetch itself failed
}

dashboard_reload() {
    (( DRY_RUN )) && { run docker exec "$CONTAINER_NAME" nginx -s reload; return 0; }
    docker ps -q --filter "name=^${CONTAINER_NAME}$" | grep -q . || return 0
    if docker exec "$CONTAINER_NAME" nginx -t >/dev/null 2>&1 && docker exec "$CONTAINER_NAME" nginx -s reload >/dev/null 2>&1; then
        log_ok "nginx reloaded"
    else
        log_warn "nginx reload failed: docker exec $CONTAINER_NAME nginx -t"
    fi
    state_set cert_applied "$(sha256sum "$DEPLOY_DIR/certs/dashboard.crt" 2>/dev/null | cut -c1-16)"
}

# -----------------------------------------------------------------------------
# DEPLOY
# -----------------------------------------------------------------------------
write_services_json() {   # only replace it when something other than the timestamp changed
    local f="$DEPLOY_DIR/html/services.json" new
    new=$(render_services_json)
    if [[ -f "$f" ]] && cmp -s <(grep -v '"generated":' "$f") <(grep -v '"generated":' <<<"$new"); then return 0; fi
    write_file "$f" 644 root:root <<<"$new"
}

compose_dd() { ( cd "$DEPLOY_DIR" && dcompose -p "$PROJECT_NAME" "$@" ); }

publish_services() {   # services.json only (fast path for link edits)
    [[ -d "$DEPLOY_DIR/html" ]] || return 0
    load_services
    write_services_json
    log_ok "Published the page ($(all_endpoints | wc -l) app link(s), ${#SVC_NAME[@]} custom)"
    [[ "${CFG[HEALTH_CHECK]}" == yes ]] && health_check quiet
    return 0
}

nginx_test() {
    (( DRY_RUN )) && { run docker run --rm "${CFG[NGINX_IMAGE]}" nginx -t; return 0; }
    local -a vols=( -v "$DEPLOY_DIR/nginx:/etc/nginx/conf.d:ro" -v "$DEPLOY_DIR/certs:/etc/nginx/certs:ro" )
    [[ -n "${CFG[FILES_DIR]}" ]] && vols+=( -v "${CFG[FILES_DIR]%/}:$FILES_MOUNT:ro" )
    local out
    if ! out=$(docker run --rm --network "$PROXY_NET" "${vols[@]}" "${CFG[NGINX_IMAGE]}" nginx -t 2>&1); then
        printf '%s\n' "$out" | sed 's/^/    /' >&2
        return 1
    fi
    _log_file INFO "nginx -t: $(tr '\n' ' ' <<<"$out")"
}

ensure_image() {   # pull only when the image is not present locally
    docker image inspect "$1" >/dev/null 2>&1 || run_logged docker pull "$1"
}

app_up() {   # app_up APP [pull] -- runs as "( app_up ) || ..." (errexit is off there), so every step is checked
    local app=$1 mode=${2:-nopull}
    log_step "${APP_TITLE[$app]}"
    app_prepare "$app" || return 1
    write_app_compose "$app" || return 1
    if (( DRY_RUN )); then
        run compose_app "$app" config --quiet
        [[ "$mode" == pull ]] && run compose_app "$app" pull
        [[ "$app" == guacamole ]] && guac_db_prepare
        run compose_app "$app" up -d --remove-orphans
        return 0
    fi
    compose_app "$app" config --quiet || { log_error "docker compose config failed for $(app_dir "$app")"; return 1; }
    if [[ "$mode" == pull ]]; then run_logged compose_app "$app" pull --ignore-buildable --ignore-pull-failures || true; fi
    if [[ "$app" == guacamole ]]; then guac_db_prepare || return 1; fi
    share_app "$app" && share_refresh_volumes "$app"
    # a new image tag (new ref or changed local copy) is built by 'up'; an unchanged one is reused
    run_logged compose_app "$app" up -d --remove-orphans || { log_error "${APP_TITLE[$app]} did not start (see above)."; return 1; }
    [[ "$app" == audiobooks ]] && audiobooks_prune_images
    log_ok "${APP_TITLE[$app]} is up"
}

app_down() {   # app_down APP [REASON] -- stop and remove containers; data kept
    local app=$1 why=${2:-"disabled; data kept in $(app_dir "$1")"}
    [[ -f "$(app_dir "$app")/compose.yaml" ]] || return 0
    docker ps -aq --filter "label=com.docker.compose.project=$(app_project "$app")" | grep -q . || return 0
    log_info "Stopping ${APP_TITLE[$app]} ($why)"
    run_logged compose_app "$app" down --remove-orphans || true
}

dashboard_up() {
    if ! proxy_on; then
        log_step "Proxy and dashboard: off (DASH_MODE=none; apps on their direct ports)"
        if (( ! DRY_RUN )) && docker ps -aq --filter "name=^${CONTAINER_NAME}$" 2>/dev/null | grep -q .; then
            run_logged compose_dd down --remove-orphans || docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
            log_ok "Stopped the proxy ($CONTAINER_NAME); ports ${CFG[HTTP_PORT]}/${CFG[HTTPS_PORT]} are free"
        fi
        return 0
    fi
    log_step "$(page_on && echo Dashboard || echo "Proxy (no landing page)") ($DEPLOY_DIR)"
    run mkdir -p "$DEPLOY_DIR/html" "$DEPLOY_DIR/nginx" "$DEPLOY_DIR/certs"
    netboot_htpasswd_write
    local conf_changed=0 id_before id_after
    id_before=$(docker ps -q --no-trunc --filter "name=^${CONTAINER_NAME}$" 2>/dev/null || true)
    write_file "$DEPLOY_DIR/docker-compose.yml" 644 root:root < <(render_compose)
    WROTE=0; write_file "$DEPLOY_DIR/nginx/default.conf" 644 root:root < <(render_nginx); conf_changed=$WROTE
    write_file "$DEPLOY_DIR/html/index.html" 644 root:root < <(render_index)
    write_services_json
    log_ok "Compose, nginx config, page and links written"
    if (( DRY_RUN )); then run compose_dd config --quiet; run compose_dd up -d; return 0; fi
    compose_dd config --quiet || die "docker compose config failed for $DEPLOY_DIR/docker-compose.yml"
    ensure_image "${CFG[NGINX_IMAGE]}"
    nginx_test || die "nginx -t failed; the running dashboard was left as it was."
    log_ok "nginx configuration valid"
    run_logged compose_dd up -d
    # a new container already has everything; the same one still running needs a reload for new config/cert.
    # Compare container IDs: a rewritten compose file does not always make compose recreate the container.
    id_after=$(docker ps -q --no-trunc --filter "name=^${CONTAINER_NAME}$" 2>/dev/null || true)
    if [[ -n "$id_before" && "$id_before" == "$id_after" ]] && \
       { (( conf_changed )) || [[ "$(state_get cert_applied)" != "$(sha256sum "$DEPLOY_DIR/certs/dashboard.crt" | cut -c1-16)" ]]; }; then
        dashboard_reload
    fi
    state_set cert_applied "$(sha256sum "$DEPLOY_DIR/certs/dashboard.crt" | cut -c1-16)"
}

stack_apply() {   # stack_apply [pull] -- converge everything: apps, proxy, page, timers
    local mode=${1:-nopull} a
    require_config
    detect_network
    (( DRY_RUN )) || docker_up || die "Docker is not running/installed. Run the full install first."
    load_services
    load_secrets
    ensure_app_secrets
    if [[ -n "${CFG[FILES_DIR]}" && ! -d "${CFG[FILES_DIR]}" ]]; then
        log_warn "File share folder ${CFG[FILES_DIR]} does not exist; creating it."
        run mkdir -p "${CFG[FILES_DIR]}"
    fi
    check_ports
    ensure_proxy_net
    ensure_cert
    for a in "${APPS[@]}"; do app_on "$a" || app_down "$a"; done
    write_pihole_dns
    if ! proxy_on; then
        local key title sub up flags fb desc
        while IFS='|' read -r key title sub up flags fb desc; do
            [[ -n "$fb" ]] || log_warn "$title has no direct port, so without the proxy it can't be reached. Set one in Apps -> Edit."
        done < <(all_endpoints)
    fi
    local -a failed=()
    for a in $(enabled_apps); do ( app_up "$a" "$mode" ) || { log_error "${APP_TITLE[$a]} was not started; the other apps carry on."; failed+=("${APP_TITLE[$a]}"); }; done
    for a in $(custom_names); do custom_on "$a" || custom_down "$a"; done
    for a in $(enabled_customs); do ( custom_up "$a" "$mode" ) || { log_error "Custom app '$a' was not started (see above)."; failed+=("$a"); }; done
    dashboard_up
    (( DRY_RUN )) && return 0
    state_set deployed "$(date -Iseconds)"
    ensure_units
    [[ "${CFG[HEALTH_CHECK]}" == yes ]] && health_check quiet
    log_ok "Dashboard: $(dashboard_url)"
    if (( ${#failed[@]} )); then
        log_warn "Not started: ${failed[*]}. Everything else is up; fix the problem above and apply again."
        return 1
    fi
    return 0
}

stack_stop() {   # stop_all: dashboard + apps (data kept)
    require_config; load_secrets
    log_step "Stopping dashboard and apps (containers removed; data kept)"
    local a
    for a in "${APPS[@]}"; do app_down "$a" "stop; data kept"; done
    [[ -f "$DEPLOY_DIR/docker-compose.yml" ]] && run_logged compose_dd down
    log_ok "Stopped"
}

# -----------------------------------------------------------------------------
# HEALTH CHECKS (host-side, so http:// services are checked even from the https page)
# -----------------------------------------------------------------------------
# probe_url URL [VIA_PROXY_HOST] -> "code<TAB>seconds"; own names are sent to the local proxy
probe_url() {
    local out port h ip
    local -a extra=()
    if [[ -n "${2:-}" ]]; then
        port=${CFG[HTTPS_PORT]:-443}
        extra=( --resolve "$2:$port:127.0.0.1" )
    elif [[ -n "$HC_DNS" ]] && read -r h port < <(url_host_port "$1") && ! valid_ipv4 "$h"; then
        # Pi-hole first (it knows the local records the clients use), this host's DNS if it has no answer
        ip=$(pihole_lookup "$h")
        [[ -n "$ip" ]] && extra=( --resolve "$h:$port:$ip" )
    fi
    out=$(curl -sk --noproxy '*' "${extra[@]}" -o /dev/null -m 6 --connect-timeout 3 -w '%{http_code}\t%{time_total}' "$1" 2>/dev/null || true)
    [[ "$out" =~ ^[0-9]{3}$'\t'[0-9.]+$ ]] || out=$'000\t0'
    # 502/503/504 from our own proxy means the app behind it is down
    [[ -n "${2:-}" && "$out" =~ ^50[234] ]] && out=$'000\t0'
    printf '%s' "$out"
}

# url_host_port URL -> "host port" (default port from the scheme; IPv6 literals are left to curl)
url_host_port() {
    local u=$1 scheme hp h p
    [[ "$u" =~ ^(https?)://([^/?#]+) ]] || return 1
    scheme=${BASH_REMATCH[1]}; hp=${BASH_REMATCH[2]}; hp=${hp##*@}
    [[ "$hp" == \[* ]] && return 1
    h=${hp%%:*}; p=${hp#"$h"}; p=${p#:}
    [[ -n "$p" ]] || { [[ "$scheme" == https ]] && p=443 || p=80; }
    printf '%s %s\n' "$h" "$p"
}

# pihole_lookup NAME -> first IPv4 Pi-hole returns (follows CNAMEs), or nothing
pihole_lookup() {
    dig +short +time=2 +tries=1 -p "${HC_DNS#*:}" "@${HC_DNS%%:*}" A "$1" 2>/dev/null \
        | grep -Em1 '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || true
}

HC_DNS=""   # "addr:port" of the Pi-hole used for lookups during a health run
health_dns_setup() {
    HC_DNS=""
    [[ "${CFG[HEALTH_DNS]:-pihole}" == pihole ]] && app_on pihole || return 0
    command -v dig >/dev/null 2>&1 || { _log_file WARN "health: dig not found (package bind9-dnsutils); using this host's DNS"; return 0; }
    docker ps -q --filter name='^pihole$' --filter status=running 2>/dev/null | grep -q . || return 0
    HC_DNS="127.0.0.1:${CFG[PIHOLE_DNS_PORT]:-53}"
}

health_check() {   # health_check [quiet]
    ensure_config
    detect_network
    load_services
    local quiet=${1:-} t i url via n
    local -a urls=() vias=()
    health_dns_setup
    # custom apps recreated outside this script lose their proxy network: re-attach before probing
    if (( ! DRY_RUN )) && docker_up; then for n in $(enabled_customs); do custom_attach "$n"; done; for n in "${SHARE_APPS[@]}"; do share_recover "$n" "${SHARE_CONTAINER[$n]}"; done; fi
    while IFS=$'\t' read -r url via; do
        [[ -n "$url" ]] || continue
        in_list "$url" ${urls[@]+"${urls[@]}"} && continue
        urls+=("$url"); vias+=("$via")
    done < <(health_targets)
    (( ${#urls[@]} )) || { [[ -n "$quiet" ]] || log_info "No links to check."; host_health "$quiet"; return 0; }
    t=$(mktemp -d)
    for i in "${!urls[@]}"; do
        ( printf '%s\t%s\n' "${urls[$i]}" "$(probe_url "${urls[$i]}" "${vias[$i]}")" >"$t/$i" ) &
    done
    wait
    local results; results=$(cat "$t"/* 2>/dev/null)
    rm -rf "$t"
    if [[ -z "$quiet" ]]; then
        log_step "Service health"
        local code secs
        while IFS=$'\t' read -r url code secs; do
            if [[ "$code" != 000 ]]; then log_ok "$(printf '%-48s HTTP %s  %4d ms' "$url" "$code" "$(awk -v s="$secs" 'BEGIN{printf "%d", s*1000}')")"
            else log_warn "$(printf '%-48s not responding' "$url")"; fi
        done <<<"$results"
    fi
    if page_on && [[ -d "$DEPLOY_DIR/html" ]] && (( ! DRY_RUN )); then
        render_status_json <<<"$results" | write_file "$DEPLOY_DIR/html/status.json" 644 root:root
    fi
    host_health "$quiet"
    return 0
}

host_health() {   # host_health [quiet] -- page panel + (optionally) terminal report
    [[ "${CFG[HOST_PANEL]}" == yes ]] || { [[ -n "${1:-}" ]] || { host_collect; host_report; }; return 0; }
    host_collect
    [[ -n "${1:-}" ]] || host_report
    if page_on && [[ -d "$DEPLOY_DIR/html" ]] && (( ! DRY_RUN )); then
        render_host_json | write_file "$DEPLOY_DIR/html/host.json" 644 root:root
    fi
    return 0
}
# -----------------------------------------------------------------------------
# HOST HEALTH (CPU, memory, swap, disks, uptime, containers)
# One collector feeds both html/host.json (the page's Host panel) and the terminal report.
# Run by the health timer, so the page needs no agent or extra container.
# -----------------------------------------------------------------------------
level_for() {   # level_for VALUE WARN CRIT -> ok|warn|crit (decimals allowed)
    awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (v + 0 >= c + 0) ? "crit" : (v + 0 >= w + 0) ? "warn" : "ok" }'
}
level_worst() { case " $* " in *" crit "*) echo crit ;; *" warn "*) echo warn ;; *) echo ok ;; esac; }

# /proc/stat "cpu" line -> "total idle" (idle includes iowait)
cpu_sample() { awk '/^cpu / { t = 0; for (i = 2; i <= 9; i++) t += $i; print t, $5 + $6 }' "${1:-/proc/stat}"; }
cpu_pct() {   # cpu_pct "total idle" "total idle" -> busy %
    awk -v a="$1" -v b="$2" 'BEGIN { split(a, x, " "); split(b, y, " "); dt = y[1] - x[1]; di = y[2] - x[2]
                                     printf "%.0f", (dt > 0) ? 100 * (dt - di) / dt : 0 }'
}

# host_disks -> "mount<TAB>fstype<TAB>size_kb<TAB>used_kb<TAB>pct" for real filesystems, one per device
host_disks() {
    df -P -T -k -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs -x ramfs -x nsfs -x fuse.lxcfs 2>/dev/null \
        | awk 'NR > 1 && $1 !~ /^(none|udev|shm|overlay)$/ && $7 !~ /^\/(run|snap|var\/lib\/docker|proc|sys|dev)(\/|$)/ && !seen[$1]++ {
                 gsub("%", "", $6); printf "%s\t%s\t%s\t%s\t%s\n", $7, $2, $3, $4, $6 }'
}

H_CORES=1 H_CPU=0 H_LOAD1=0 H_LOAD5=0 H_LOAD15=0 H_LOADPC=0 H_CPU_LVL=ok
H_MEM_T=0 H_MEM_U=0 H_MEM_P=0 H_MEM_LVL=ok H_SW_T=0 H_SW_U=0 H_SW_P=0 H_SW_LVL=ok
H_UP=0 H_RUN=0 H_TOT=0 H_CT_LVL=ok H_DISKS="" H_DISK_LVL=ok
H_PROBLEMS=()

host_collect() {
    local a b mt ma st sf m fs size used pct
    read -r H_LOAD1 H_LOAD5 H_LOAD15 _ </proc/loadavg
    H_CORES=$(nproc 2>/dev/null || echo 1)
    a=$(cpu_sample); sleep 1; b=$(cpu_sample)
    H_CPU=$(cpu_pct "$a" "$b")
    H_LOADPC=$(awk -v l="$H_LOAD5" -v c="$H_CORES" 'BEGIN { printf "%.2f", l / c }')
    H_CPU_LVL=$(level_worst "$(level_for "$H_LOADPC" "${CFG[HOST_LOAD_WARN]}" "${CFG[HOST_LOAD_CRIT]}")" \
                            "$( [[ "$(level_for "$H_CPU" 95 999)" == crit ]] && echo warn)")
    mt=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo); ma=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
    st=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo); sf=$(awk '/^SwapFree:/ {print $2}' /proc/meminfo)
    H_MEM_T=${mt:-0}; H_MEM_U=$(( ${mt:-0} - ${ma:-0} ))
    H_MEM_P=$(awk -v t="$H_MEM_T" -v u="$H_MEM_U" 'BEGIN { printf "%.0f", (t > 0) ? 100 * u / t : 0 }')
    H_MEM_LVL=$(level_for "$H_MEM_P" "${CFG[HOST_MEM_WARN]}" "${CFG[HOST_MEM_CRIT]}")
    H_SW_T=${st:-0}; H_SW_U=$(( ${st:-0} - ${sf:-0} ))
    H_SW_P=$(awk -v t="$H_SW_T" -v u="$H_SW_U" 'BEGIN { printf "%.0f", (t > 0) ? 100 * u / t : 0 }')
    H_SW_LVL=$(level_for "$H_SW_P" 50 80)
    H_UP=$(awk '{printf "%d", $1}' /proc/uptime)
    H_DISKS=$(host_disks)
    local -a lv=()
    while IFS=$'\t' read -r m fs size used pct; do
        [[ -n "$m" ]] && lv+=("$(level_for "$pct" "${CFG[HOST_DISK_WARN]}" "${CFG[HOST_DISK_CRIT]}")")
    done <<<"$H_DISKS"
    H_DISK_LVL=$(level_worst ${lv[@]+"${lv[@]}"})
    local name state status
    H_RUN=0 H_TOT=0 H_PROBLEMS=()
    while IFS=$'\t' read -r name state status; do
        [[ -n "$name" ]] || continue
        H_TOT=$((H_TOT + 1))
        [[ "$state" == running ]] && H_RUN=$((H_RUN + 1))
        if [[ "$status" == *"(unhealthy)"* ]]; then H_PROBLEMS+=("$name: unhealthy")
        elif [[ "$state" == restarting ]]; then H_PROBLEMS+=("$name: restarting")
        elif [[ "$state" == exited && "$status" != "Exited (0)"* ]]; then H_PROBLEMS+=("$name: ${status%% ago*} ago")
        fi
    done < <(docker ps -a --format '{{.Names}}\t{{.State}}\t{{.Status}}' 2>/dev/null)
    (( ${#H_PROBLEMS[@]} )) && H_CT_LVL=warn || H_CT_LVL=ok
    return 0
}

render_host_json() {   # from H_* (host_collect first)
    local first=1 m fs size used pct p
    printf '{\n  "generated": %s,\n  "hostname": %s,\n  "os": %s,\n  "kernel": %s,\n  "uptime": %s,\n' \
        "$(json_str "$(date -Iseconds)")" "$(json_str "$(hostname -f 2>/dev/null || hostname)")" \
        "$(json_str "$( . /etc/os-release 2>/dev/null; printf '%s' "${PRETTY_NAME:-Linux}")")" "$(json_str "$(uname -r)")" "$H_UP"
    printf '  "cpu": {"cores": %s, "busy": %s, "load": [%s, %s, %s], "loadPerCore": %s, "level": "%s"},\n' \
        "$H_CORES" "$H_CPU" "$H_LOAD1" "$H_LOAD5" "$H_LOAD15" "$H_LOADPC" "$H_CPU_LVL"
    printf '  "memory": {"totalKb": %s, "usedKb": %s, "pct": %s, "level": "%s"},\n' "$H_MEM_T" "$H_MEM_U" "$H_MEM_P" "$H_MEM_LVL"
    printf '  "swap": {"totalKb": %s, "usedKb": %s, "pct": %s, "level": "%s"},\n' "$H_SW_T" "$H_SW_U" "$H_SW_P" "$H_SW_LVL"
    printf '  "disks": ['
    while IFS=$'\t' read -r m fs size used pct; do
        [[ -n "$m" ]] || continue
        (( first )) || printf ','
        first=0
        printf '\n    {"mount": %s, "fs": %s, "sizeKb": %s, "usedKb": %s, "pct": %s, "level": "%s"}' \
            "$(json_str "$m")" "$(json_str "$fs")" "$size" "$used" "$pct" "$(level_for "$pct" "${CFG[HOST_DISK_WARN]}" "${CFG[HOST_DISK_CRIT]}")"
    done <<<"$H_DISKS"
    printf '\n  ],\n  "containers": {"running": %s, "total": %s, "level": "%s", "problems": [' "$H_RUN" "$H_TOT" "$H_CT_LVL"
    first=1
    for p in ${H_PROBLEMS[@]+"${H_PROBLEMS[@]}"}; do (( first )) || printf ', '; first=0; printf '%s' "$(json_str "$p")"; done
    printf ']},\n  "level": "%s"\n}\n' "$(level_worst "$H_CPU_LVL" "$H_MEM_LVL" "$H_DISK_LVL" "$H_CT_LVL")"
}

fmt_kb() { awk -v k="$1" 'BEGIN { if (k >= 1073741824) printf "%.1f TB", k/1073741824; else if (k >= 1048576) printf "%.1f GB", k/1048576; else printf "%.0f MB", k/1024 }'; }
level_word() { case "$1" in ok) printf '%sOK      %s' "$G" "$NC" ;; warn) printf '%sHIGH    %s' "$Y" "$NC" ;; *) printf '%sCRITICAL%s' "$R" "$NC" ;; esac; }

host_report() {   # terminal version (menu 9, --host); assumes host_collect ran
    local m fs size used pct
    log_step "Host health ($(hostname -s))"
    printf '  %-11s %b  %s%% busy, load %s (%s per core, %s cores)\n' CPU "$(level_word "$H_CPU_LVL")" "$H_CPU" "$H_LOAD5" "$H_LOADPC" "$H_CORES"
    printf '  %-11s %b  %s%% (%s of %s)\n' Memory "$(level_word "$H_MEM_LVL")" "$H_MEM_P" "$(fmt_kb "$H_MEM_U")" "$(fmt_kb "$H_MEM_T")"
    if (( H_SW_T > 0 )); then printf '  %-11s %b  %s%% (%s of %s)\n' Swap "$(level_word "$H_SW_LVL")" "$H_SW_P" "$(fmt_kb "$H_SW_U")" "$(fmt_kb "$H_SW_T")"
    else printf '  %-11s %s\n' Swap "none"; fi
    while IFS=$'\t' read -r m fs size used pct; do
        [[ -n "$m" ]] || continue
        printf '  %-11s %b  %s%% (%s of %s) %s\n' Disk "$(level_word "$(level_for "$pct" "${CFG[HOST_DISK_WARN]}" "${CFG[HOST_DISK_CRIT]}")")" \
            "$pct" "$(fmt_kb "$used")" "$(fmt_kb "$size")" "$m"
    done <<<"$H_DISKS"
    printf '  %-11s %s\n' Uptime "$(awk -v s="$H_UP" 'BEGIN { printf "%dd %dh %dm", s/86400, (s%86400)/3600, (s%3600)/60 }')"
    printf '  %-11s %b  %s of %s running\n' Containers "$(level_word "$H_CT_LVL")" "$H_RUN" "$H_TOT"
    local p; for p in ${H_PROBLEMS[@]+"${H_PROBLEMS[@]}"}; do printf '  %-11s           %s\n' "" "$p"; done
    return 0
}

# -----------------------------------------------------------------------------
# UPDATES
# -----------------------------------------------------------------------------
# running_containers -> name, image, imageid, project, autoremove, workdir, configfiles separated by $US
# (defined near the top: 0x1f is not IFS whitespace, so empty fields are kept by `read`).
running_containers() {
    local fmt
    fmt=$(printf "%s$US" '{{.Name}}' '{{.Config.Image}}' '{{.Image}}' '{{index .Config.Labels "com.docker.compose.project"}}' \
        '{{.HostConfig.AutoRemove}}' '{{index .Config.Labels "com.docker.compose.project.working_dir"}}')
    fmt+='{{index .Config.Labels "com.docker.compose.project.config_files"}}'
    docker ps -q | xargs -r docker inspect -f "$fmt" | sed 's#^/##; s#<no value>##g'
}

# image_content IMAGE -> fingerprint of what actually runs: layers + config. With the containerd image store the same
# image can be known by several IDs (index digest, platform manifest digest), and a re-pushed index with identical
# content gets a new ID, so comparing IDs alone reports updates that change nothing.
image_content() { docker image inspect -f '{{json .RootFS.Layers}}{{json .Config}}' "$1" 2>/dev/null | sha256sum | cut -c1-32; }

# image_differs CONTAINER_IMAGE_ID TAG [CONTAINER] -> true only when the tag's image really differs from the one running
image_differs() {
    local id=$1 tag=$2 ctr=${3:-} newid a b empty tc ic
    newid=$(docker image inspect -f '{{.Id}}' "$tag" 2>/dev/null || true)
    [[ -n "$newid" && "$newid" != "$id" ]] || return 1
    empty=$(printf '' | sha256sum | cut -c1-32)
    a=$(image_content "$id"); b=$(image_content "$tag")
    if [[ -n "$a" && "$a" != "$empty" ]]; then [[ "$a" != "$b" ]]; return; fi
    # The running image can't be looked up by the ID the container recorded. With the containerd store that is
    # normal for local builds (the container keeps a digest the image list doesn't answer to), so fall back to time:
    # a tag image built after the container was created is newer; one built before it is what the container runs.
    [[ -n "$ctr" ]] || return 0
    tc=$(date -d "$(docker inspect -f '{{.Created}}' "$ctr" 2>/dev/null)" +%s 2>/dev/null || echo 0)
    ic=$(date -d "$(docker image inspect -f '{{.Created}}' "$tag" 2>/dev/null)" +%s 2>/dev/null || echo 0)
    (( tc == 0 || ic == 0 )) && return 0
    (( ic > tc ))
}

snapshot_images() { running_containers | awk -F"$US" '{print $1 "\t" $3}' | LC_ALL=C sort; }

check_updates() {
    require_config
    docker_up || die "Docker is not running."
    log_step "Check for image updates$( ((DRY_RUN)) && echo ' (dry-run: local images only, no pull)')"
    local name img id proj autorm n=0 avail=0
    local -A pulled=()
    printf '  %-28s %-44s %s\n' CONTAINER IMAGE STATUS
    while IFS=$US read -r name img id proj autorm _ _; do
        [[ -n "$name" ]] || continue
        n=$((n + 1))
        if [[ "$autorm" == true ]]; then printf '  %-28s %-44s %s\n' "$name" "${img:0:44}" "${D}skipped (--rm)${NC}"; continue; fi
        if is_excluded "$name" "$proj"; then printf '  %-28s %-44s %s\n' "$name" "${img:0:44}" "${D}excluded${NC}"; continue; fi
        if [[ "$img" == *@sha256:* ]]; then printf '  %-28s %-44s %s\n' "$name" "${img:0:44}" "${D}pinned by digest${NC}"; continue; fi
        if (( ! DRY_RUN )) && [[ -z "${pulled[$img]:-}" ]]; then
            if docker pull -q "$img" >/dev/null 2>&1; then pulled[$img]=ok; else pulled[$img]=fail; fi
        fi
        if image_differs "$id" "$img" "$name"; then
            printf '  %-28s %-44s %s\n' "$name" "${img:0:44}" "${Y}UPDATE AVAILABLE${NC}$( [[ "${pulled[$img]:-}" == fail ]] && echo ' (newer local image)')"
            avail=$((avail + 1))
        elif [[ "${pulled[$img]:-}" == fail ]]; then
            printf '  %-28s %-44s %s\n' "$name" "${img:0:44}" "${Y}pull failed (local build or private registry?)${NC}"
        else
            printf '  %-28s %-44s %s\n' "$name" "${img:0:44}" "${G}current${NC}"
        fi
    done < <(running_containers | sort)
    echo
    log_info "$n running container(s), $avail with a newer image$( ((DRY_RUN)) && echo ' already pulled')."
    (( avail )) && log_info "Install them with menu 6 (Update ALL containers) or --update-all; the images are already downloaded."
    return 0
}

update_all() {
    require_config
    (( DRY_RUN )) || docker_up || die "Docker is not running."
    log_step "Update all containers$( ((DRY_RUN)) && echo ' (dry-run)')"
    local before after name img id proj autorm dir files cmd fails=0 done_projects=" "
    local -a standalone=() fargs=()
    before=$(snapshot_images)

    # 0. Apps this script manages (secrets come from the vault) and the dashboard itself
    local a
    load_secrets
    for a in $(enabled_apps); do
        if is_excluded "$a" "$(app_project "$a")"; then log_info "App '$a': excluded"; continue; fi
        log_info "App '$a' ($(app_dir "$a"))"
        if [[ "$a" == audiobooks ]]; then
            # built here: pick up a changed AUDIOBOOKS_REF / AUDIOBOOKS_SOURCE, and a newer python base image
            if ! { app_prepare audiobooks && write_app_compose audiobooks && run_logged compose_app audiobooks build --pull; }; then
                log_error "App '$a' build failed"; fails=$((fails + 1)); continue
            fi
        fi
        if run_logged compose_app "$a" pull --ignore-buildable --ignore-pull-failures \
           && { [[ "$a" != guacamole ]] || guac_db_prepare; } \
           && run_logged compose_app "$a" up -d --remove-orphans; then
            [[ "$a" == audiobooks ]] && audiobooks_prune_images
            log_ok "App '$a' up to date"
        else
            log_error "App '$a' update failed"; fails=$((fails + 1))
        fi
    done
    for a in $(enabled_customs); do
        if is_excluded "$a" "$(custom_project "$a")"; then log_info "Custom app '$a': excluded"; continue; fi
        custom_is_site "$a" && continue   # another machine: nothing to update here
        if ! custom_managed "$a"; then log_info "Custom app '$a': updated by its own script (add a delegate to run it from here)"; continue; fi
        log_info "Custom app '$a' ($(custom_dir "$a"))"
        if custom_buildable "$a"; then
            # --pull refreshes the base image; a local-only or private base can't be pulled, so build with what's here
            if ! run_logged custom_compose "$a" build --pull; then
                log_warn "Custom app '$a': could not pull its base image; building with the local one."
                run_logged custom_compose "$a" build || { log_error "Custom app '$a' build failed"; fails=$((fails + 1)); continue; }
            fi
        fi
        if run_logged custom_compose "$a" pull --ignore-buildable --ignore-pull-failures && run_logged custom_compose "$a" up -d --remove-orphans; then
            custom_attach "$a"; log_ok "Custom app '$a' up to date"
        else
            log_error "Custom app '$a' update failed"; fails=$((fails + 1))
        fi
    done
    if [[ -f "$DEPLOY_DIR/docker-compose.yml" ]] && ! is_excluded "$CONTAINER_NAME" "$PROJECT_NAME"; then
        if run_logged compose_dd pull --ignore-pull-failures && run_logged compose_dd up -d; then log_ok "Dashboard up to date"
        else log_error "Dashboard update failed"; fails=$((fails + 1)); fi
    fi

    local ext_projects ext_containers n
    ext_projects=$(custom_external_projects)
    ext_containers=" $(for n in $(custom_names); do custom_conf_get "$n" CONTAINER; echo; done | xargs) "

    # 1. Other compose projects -- pull + up from their own folder (or their installer)
    while IFS=$US read -r name img id proj autorm dir files; do
        [[ -n "$proj" ]] || continue
        [[ "$done_projects" == *" $proj "* ]] && continue
        done_projects+="$proj "
        is_own_project "$proj" && continue
        [[ $'\n'"$ext_projects"$'\n' == *$'\n'"$proj"$'\n'* ]] && continue   # reported in the custom-app pass
        if is_excluded "$name" "$proj"; then log_info "Project '$proj': excluded"; continue; fi
        cmd=$(delegate_for "$proj")
        if [[ -n "$cmd" ]]; then
            log_info "Project '$proj': delegated -> $cmd"
            run_logged bash -c "$cmd" || { log_error "Delegate for '$proj' failed"; fails=$((fails + 1)); }
            continue
        fi
        if [[ ! -d "$dir" ]]; then log_warn "Project '$proj': working dir '$dir' not found -- skipped"; fails=$((fails + 1)); continue; fi
        fargs=()
        local f IFS_old=$IFS; IFS=','
        for f in $files; do [[ -f "$f" ]] && fargs+=( -f "$f" ); done
        IFS=$IFS_old
        if (( ${#fargs[@]} == 0 )); then log_warn "Project '$proj': compose file(s) '$files' not found -- skipped"; fails=$((fails + 1)); continue; fi
        if ! ( cd "$dir" && docker compose -p "$proj" "${fargs[@]}" config --quiet ) >/dev/null 2>&1; then
            log_warn "Project '$proj': 'docker compose config' fails from $dir (variables/secrets supplied by an installer?)."
            log_warn "  Skipped. Add a delegate in Settings -> Updates, e.g. $proj=/path/to/installer --apply --yes"
            fails=$((fails + 1)); continue
        fi
        log_info "Project '$proj' ($dir)"
        # --ignore-pull-failures: one private/local image must not block the rest of the project
        if run_logged compose_in "$dir" -p "$proj" "${fargs[@]}" pull --ignore-buildable --ignore-pull-failures \
           && run_logged compose_in "$dir" -p "$proj" "${fargs[@]}" up -d; then
            log_ok "Project '$proj' up to date"
        else
            log_error "Project '$proj' update failed"; fails=$((fails + 1))
        fi
    done < <(running_containers | LC_ALL=C sort -t"$US" -k4,4)

    # 2. Standalone (docker run) containers -- one-shot Watchtower recreates them with their original settings
    while IFS=$US read -r name img id proj autorm _ _; do
        [[ -n "$name" && -z "$proj" ]] || continue
        [[ "$autorm" == true ]] && { log_info "${D}$name: --rm container, skipped${NC}"; continue; }
        [[ "$name" == "$WATCHTOWER_NAME" ]] && continue
        [[ "$ext_containers" == *" $name "* ]] && continue   # a custom app started by its own script
        is_excluded "$name" && { log_info "$name: excluded"; continue; }
        standalone+=("$name")
    done < <(running_containers)
    if (( ${#standalone[@]} )); then
        log_info "Standalone: ${standalone[*]}"
        if (( ! DRY_RUN )) && ! docker pull -q "${CFG[WATCHTOWER_IMAGE]}" >/dev/null 2>&1; then
            docker image inspect "${CFG[WATCHTOWER_IMAGE]}" >/dev/null 2>&1 \
                || die "Cannot pull ${CFG[WATCHTOWER_IMAGE]} and no local copy exists."
            log_warn "Could not pull ${CFG[WATCHTOWER_IMAGE]}; using the local copy."
        fi
        if run_logged docker run --rm --name "$WATCHTOWER_NAME" \
                -v /var/run/docker.sock:/var/run/docker.sock \
                "${CFG[WATCHTOWER_IMAGE]}" --run-once --cleanup "${standalone[@]}"; then
            log_ok "Standalone containers checked"
        else
            log_error "Watchtower run failed"; fails=$((fails + 1))
        fi
    else
        log_info "No standalone containers to update"
    fi

    # 3. Cleanup + report
    if [[ "${CFG[UPDATE_PRUNE]}" == yes ]]; then run_logged docker image prune -f >/dev/null || true; fi
    (( DRY_RUN )) && return 0
    after=$(snapshot_images)
    local changed; changed=$(LC_ALL=C join -t$'\t' <(printf '%s\n' "$before") <(printf '%s\n' "$after") | awk -F'\t' '$2 != $3 {print $1}' | xargs)
    local gone; gone=$(LC_ALL=C comm -23 <(cut -f1 <<<"$before") <(cut -f1 <<<"$after") | xargs)
    log_step "Update summary"
    log_info "Updated: ${changed:-none}"
    [[ -n "$gone" ]] && log_warn "No longer running after update: $gone"
    state_set last_update "$(date -Iseconds) updated=[${changed:-none}] failures=$fails"
    UPDATE_FAILS=$fails
    if (( fails )); then log_warn "$fails item(s) failed or were skipped -- see $LOG_FILE"; else log_ok "All done"; fi
    return 0
}

compose_in() { local d=$1; shift; ( cd "$d" && dcompose "$@" ); }

# -----------------------------------------------------------------------------
# SYSTEMD UNITS (health + scheduled updates) and installed copy
# -----------------------------------------------------------------------------
install_self() {
    [[ "$SCRIPT_PATH" == "$DD_INSTALL_BIN" ]] && return 0
    if [[ -f "$DD_INSTALL_BIN" ]] && cmp -s "$SCRIPT_PATH" "$DD_INSTALL_BIN"; then return 0; fi
    run install -m 0755 "$SCRIPT_PATH" "$DD_INSTALL_BIN"
    log_ok "Installed as $DD_INSTALL_BIN"
}

unit_set_path() {   # unit_set_path NAME ENABLE(yes/no) SERVICE_CONTENT PATH_CONTENT
    local name=$1 on=$2 changed=0
    if [[ "$on" == yes ]]; then
        WROTE=0; write_file "$DD_UNIT_DIR/$name.service" 644 root:root <<<"$3"; (( WROTE )) && changed=1
        WROTE=0; write_file "$DD_UNIT_DIR/$name.path" 644 root:root <<<"$4";    (( WROTE )) && changed=1
        if (( changed )); then
            run systemctl daemon-reload
            run systemctl enable "$name.path"
            run systemctl restart "$name.path"
        elif ! systemctl is-active --quiet "$name.path" 2>/dev/null; then
            run systemctl enable --now "$name.path"
        fi
        log_ok "Watcher $name enabled"
    elif [[ -f "$DD_UNIT_DIR/$name.path" ]]; then
        run systemctl disable --now "$name.path" || true
        run rm -f "$DD_UNIT_DIR/$name.service" "$DD_UNIT_DIR/$name.path"
        run systemctl daemon-reload
        log_ok "Watcher $name removed"
    fi
    return 0
}

unit_set() {   # unit_set NAME ENABLE(yes/no) SERVICE_CONTENT TIMER_CONTENT
    local name=$1 on=$2 changed=0
    if [[ "$on" == yes ]]; then
        WROTE=0; write_file "$DD_UNIT_DIR/$name.service" 644 root:root <<<"$3"; (( WROTE )) && changed=1
        WROTE=0; write_file "$DD_UNIT_DIR/$name.timer" 644 root:root <<<"$4";   (( WROTE )) && changed=1
        if (( changed )); then
            run systemctl daemon-reload
            run systemctl enable "$name.timer"
            run systemctl restart "$name.timer"
        elif ! systemctl is-active --quiet "$name.timer" 2>/dev/null; then
            run systemctl enable --now "$name.timer"
        fi
        log_ok "Timer $name enabled"
    elif [[ -f "$DD_UNIT_DIR/$name.timer" ]]; then
        run systemctl disable --now "$name.timer" || true
        run rm -f "$DD_UNIT_DIR/$name.service" "$DD_UNIT_DIR/$name.timer"
        run systemctl daemon-reload
        log_ok "Timer $name removed"
    fi
    return 0
}

ensure_units() {
    log_step "Scheduled jobs"
    install_self
    local health_on=no
    [[ "${CFG[HEALTH_CHECK]}" == yes || "${CFG[HOST_PANEL]}" == yes ]] && health_on=yes
    unit_set "$UNIT_HEALTH" "$health_on" \
"[Unit]
Description=docker-dashboard service health check
After=docker.service

[Service]
Type=oneshot
ExecStart=$DD_INSTALL_BIN --health --quiet
Nice=10" \
"[Unit]
Description=docker-dashboard health check every ${CFG[HEALTH_INTERVAL]} min

[Timer]
OnBootSec=1min
OnUnitActiveSec=${CFG[HEALTH_INTERVAL]}min
AccuracySec=15s

[Install]
WantedBy=timers.target"
    local on=no cal=""
    if [[ "${CFG[UPDATE_SCHEDULE]}" != off ]]; then
        on=yes; cal=$(render_oncalendar "${CFG[UPDATE_SCHEDULE]}" "${CFG[UPDATE_DAY]}" "${CFG[UPDATE_TIME]}")
    fi
    unit_set "$UNIT_UPDATE" "$on" \
"[Unit]
Description=docker-dashboard: update all containers
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$DD_INSTALL_BIN --update-all --yes
TimeoutStartSec=2h" \
"[Unit]
Description=docker-dashboard scheduled container updates (${CFG[UPDATE_SCHEDULE]})

[Timer]
OnCalendar=$cal
Persistent=true
RandomizedDelaySec=5min

[Install]
WantedBy=timers.target"
    local cert_svc="[Unit]
Description=docker-dashboard: refresh the TLS certificate
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$DD_INSTALL_BIN --cert-refresh --yes"
    local cert_timer="[Unit]
Description=docker-dashboard: fetch the TLS certificate daily

[Timer]
OnCalendar=*-*-* 05:17:00
RandomizedDelaySec=30min
Persistent=true

[Install]
WantedBy=timers.target"
    local cert_path="[Unit]
Description=docker-dashboard: deploy the TLS certificate when it changes

[Path]
PathChanged=${CFG[CERT_FILE]}
PathChanged=${CFG[CERT_KEY_FILE]}

[Install]
WantedBy=multi-user.target"
    # remove the variant not in use first: both share $UNIT_CERT.service
    case "${CFG[CERT_MODE]}" in
        fetch)  unit_set_path "$UNIT_CERT" no "" ""; unit_set "$UNIT_CERT" yes "$cert_svc" "$cert_timer" ;;
        custom) unit_set "$UNIT_CERT" no "" "";      unit_set_path "$UNIT_CERT" yes "$cert_svc" "$cert_path" ;;
        *)      unit_set "$UNIT_CERT" no "" "";      unit_set_path "$UNIT_CERT" no "" "" ;;
    esac
}


# -----------------------------------------------------------------------------
# MIGRATION: --export on the old host, --import on the new one
# Export needs only bash, docker, tar, gzip and openssl (no compose v2, no config).
# -----------------------------------------------------------------------------
c_inspect()  { docker inspect -f "$2" "$1" 2>/dev/null | sed 's/<no value>//g'; }
c_env()      { c_inspect "$1" '{{range .Config.Env}}{{println .}}{{end}}' | sed -n "s/^$2=//p" | head -n1; }
c_env_all()  { c_inspect "$1" '{{range .Config.Env}}{{println .}}{{end}}'; }
c_cmd()      { c_inspect "$1" '{{range .Config.Cmd}}{{println .}}{{end}}'; }
c_image()    { c_inspect "$1" '{{.Config.Image}}'; }
c_project()  { c_inspect "$1" '{{index .Config.Labels "com.docker.compose.project"}}'; }
c_running()  { [[ "$(c_inspect "$1" '{{.State.Running}}')" == true ]]; }
c_hostport() {   # c_hostport C 80/tcp -> host port
    c_inspect "$1" '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{$p}}={{.HostPort}}{{println}}{{end}}{{end}}' \
        | sed -n "s#^$2=##p" | head -n1
}
c_mount_src() {  # c_mount_src C DEST -> host path behind that mount (bind source or volume data dir)
    c_inspect "$1" '{{range .Mounts}}{{.Destination}}={{.Source}}{{println}}{{end}}' | sed -n "s#^$2=##p" | head -n1
}
image_repo() {   # lowercase repository without registry/tag/digest
    local r=${1,,}; r=${r%%@*}
    [[ "${r##*/}" == *:* ]] && r=${r%:*}
    r=${r#docker.io/}; r=${r#library/}
    printf '%s' "$r"
}

EX_DIR="" EX_STOPPED=()
ex_set()    { printf '%s=%s\n' "$1" "$(conf_quote "$2")" >>"$EX_DIR/manifest.conf"; }
ex_secret() { [[ -n "$2" ]] && printf '%s=%s\n' "$1" "$(printf '%s' "$2" | base64 -w0)" >>"$EX_DIR/secrets.env"; return 0; }
ex_note()   { printf '%s\n' "$*" >>"$EX_DIR/notes.txt"; log_info "$*"; }

ex_stop() {   # stop a running container once, remember it for the restart
    local c=$1
    c_running "$c" || return 0
    in_list "$c" ${EX_STOPPED[@]+"${EX_STOPPED[@]}"} && return 0
    docker stop -t 30 "$c" >/dev/null && EX_STOPPED+=("$c") && log_info "Stopped $c for a consistent copy"
}

# ex_tar SRC_DIR NAME TARGET_REL  -- archive a host folder; TARGET_REL is where import puts it (under STACKS_DIR)
ex_tar() {
    local src=$1 name=$2 rel=$3
    [[ -n "$src" && -d "$src" ]] || { log_warn "Not found, skipped: $src ($name)"; return 0; }
    mkdir -p "$EX_DIR/data/$(dirname "$name")"
    tar --numeric-owner -C "$src" -czf "$EX_DIR/data/$name.tar.gz" . || die "tar of $src failed"
    printf '%s\t%s\n' "$name.tar.gz" "$rel" >>"$EX_DIR/data/index.tsv"
    log_ok "$(printf '%-34s %8s  <- %s' "$name" "$(du -h "$EX_DIR/data/$name.tar.gz" | cut -f1)" "$src")"
}

ex_ports() {   # ex_ports C KEY CONTAINER_PORT/PROTO [KEY PORT ...] -- only keys whose port is published
    local c=$1; shift
    while (( $# >= 2 )); do ex_set "$1" "$(c_hostport "$c" "$2")"; shift 2; done
}

export_pihole() {
    local c=$1 v pw k envs=""
    log_step "Pi-hole ($c)"
    ex_set APP_PIHOLE yes
    ex_set PIHOLE_IMAGE "$(c_image "$c")"
    ex_set PIHOLE_WEB_PORT "$(c_hostport "$c" 80/tcp)"
    v=$(c_hostport "$c" 53/udp); [[ -n "$v" ]] || v=$(c_hostport "$c" 53/tcp)
    ex_set PIHOLE_DNS_PORT "${v:-53}"
    pw=$(c_env "$c" FTLCONF_webserver_api_password); [[ -n "$pw" ]] || pw=$(c_env "$c" WEBPASSWORD)
    ex_secret PIHOLE_PASSWORD "$pw"
    [[ -n "$pw" ]] || ex_note "Pi-hole: no web password in the environment; the one stored in pihole.toml stays in effect."
    while IFS= read -r v; do
        k=${v%%=*}
        [[ "$k" == FTLCONF_* && "$k" != FTLCONF_webserver_api_password ]] || continue
        if [[ "$v" == *";"* ]]; then ex_note "Pi-hole: $k contains ';' and was not carried over -- set it again after import."; continue; fi
        envs+="${envs:+;}$v"
    done < <(c_env_all "$c")
    ex_set PIHOLE_EXTRA_ENV "$envs"
    [[ -n "$(c_env "$c" WEBPASSWORD)" ]] && ex_note "Pi-hole: v5-style variables found; Pi-hole v6 migrates them on first start."
    [[ -n "$(c_mount_src "$c" /etc/dnsmasq.d)" ]] && ex_note "Pi-hole: /etc/dnsmasq.d was mounted (v5). It is not carried over; v6 keeps its settings in pihole.toml."
    ex_stop "$c"
    ex_tar "$(c_mount_src "$c" /etc/pihole)" pihole/etc-pihole pihole/etc-pihole
}

export_portainer() {
    local c=$1
    log_step "Portainer ($c)"
    ex_set APP_PORTAINER yes
    ex_set PORTAINER_IMAGE "$(c_image "$c")"
    ex_ports "$c" PORTAINER_HTTPS_PORT 9443/tcp PORTAINER_EDGE_PORT 8000/tcp
    ex_stop "$c"
    ex_tar "$(c_mount_src "$c" /data)" portainer/data portainer/data
}

export_monitoring() {   # export_monitoring GRAFANA PROMETHEUS NODEEXP BLACKBOX SPEEDTEST (any may be empty)
    local g=$1 p=$2 n=$3 b=$4 s=$5 v k envs=""
    log_step "Internet monitoring (${g:-no grafana} / ${p:-no prometheus})"
    ex_set APP_MONITORING yes
    if [[ -n "$g" ]]; then
        ex_set GRAFANA_IMAGE "$(c_image "$g")"; ex_ports "$g" GRAFANA_PORT 3000/tcp
        ex_secret GRAFANA_ADMIN_PASSWORD "$(c_env "$g" GF_SECURITY_ADMIN_PASSWORD)"
        v=$(c_env "$g" GF_INSTALL_PLUGINS); [[ -n "$v" ]] || v=$(c_env "$g" GF_PLUGINS_PREINSTALL)
        ex_set GRAFANA_PLUGINS "$v"
        while IFS= read -r v; do
            k=${v%%=*}
            [[ "$k" == GF_* ]] || continue
            case "$k" in GF_SECURITY_ADMIN_PASSWORD|GF_PATHS_*|GF_USERS_ALLOW_SIGN_UP|GF_INSTALL_PLUGINS|GF_PLUGINS_PREINSTALL|GF_SERVER_ROOT_URL) continue ;; esac
            [[ "$v" == *";"* ]] && { ex_note "Grafana: $k contains ';' and was not carried over."; continue; }
            envs+="${envs:+;}$v"
        done < <(c_env_all "$g")
        ex_set GRAFANA_EXTRA_ENV "$envs"
    fi
    if [[ -n "$p" ]]; then
        ex_set PROMETHEUS_IMAGE "$(c_image "$p")"; ex_ports "$p" PROMETHEUS_PORT 9090/tcp
        v=$(c_cmd "$p" | sed -n 's/^--storage\.tsdb\.retention\(\.time\)\{0,1\}=//p' | head -n1)
        [[ -n "$v" ]] && ex_set PROMETHEUS_RETENTION "$v"
    fi
    [[ -n "$n" ]] && { ex_set NODEEXP_IMAGE "$(c_image "$n")";   ex_ports "$n" NODEEXP_PORT 9100/tcp; }
    [[ -n "$b" ]] && { ex_set BLACKBOX_IMAGE "$(c_image "$b")";  ex_ports "$b" BLACKBOX_PORT 9115/tcp; }
    [[ -n "$s" ]] && { ex_set SPEEDTEST_IMAGE "$(c_image "$s")"; ex_ports "$s" SPEEDTEST_PORT 9798/tcp; }
    [[ -n "$p" ]] && ex_tar "$(c_mount_src "$p" /etc/prometheus)" monitoring/prometheus-config monitoring/prometheus
    [[ -n "$g" ]] && ex_tar "$(c_mount_src "$g" /etc/grafana/provisioning)" monitoring/grafana-provisioning monitoring/grafana/provisioning
    [[ -n "$b" ]] && ex_tar "$(c_mount_src "$b" /config)" monitoring/blackbox-config monitoring/blackbox/config
    if [[ -n "$g" ]]; then ex_stop "$g"; ex_tar "$(c_mount_src "$g" /var/lib/grafana)" monitoring/grafana-data monitoring/data/grafana; fi
    if [[ -n "$p" ]]; then
        if (( EXPORT_NO_METRICS )); then ex_note "Prometheus history skipped (--no-metrics)."
        else ex_stop "$p"; ex_tar "$(c_mount_src "$p" /prometheus)" monitoring/prometheus-data monitoring/data/prometheus; fi
    fi
}

export_guacamole() {   # export_guacamole GUACAMOLE GUACD POSTGRES [TLS_PORT]
    local g=$1 d=$2 pg=$3 tlsport=${4:-} db user pw started=0
    log_step "Guacamole ($g, db: ${pg:-none})"
    db=$(c_env "$g" POSTGRESQL_DATABASE);  [[ -n "$db" ]]   || db=$(c_env "$g" POSTGRES_DATABASE)
    user=$(c_env "$g" POSTGRESQL_USERNAME); [[ -n "$user" ]] || user=$(c_env "$g" POSTGRESQL_USER); [[ -n "$user" ]] || user=$(c_env "$g" POSTGRES_USER)
    pw=$(c_env "$g" POSTGRESQL_PASSWORD);  [[ -n "$pw" ]]   || pw=$(c_env "$g" POSTGRES_PASSWORD)
    [[ -n "$pg" && -n "$db" && -n "$user" ]] || { ex_note "Guacamole: no PostgreSQL database found; not exported (MySQL setups are not supported)."; return 0; }
    ex_set APP_GUACAMOLE yes
    ex_set GUAC_DB_NAME "$db"; ex_set GUAC_DB_USER "$user"
    ex_secret GUAC_DB_PASSWORD "$pw"
    [[ -n "$tlsport" ]] && ex_set GUACAMOLE_TLS_PORT "$tlsport"
    if ! c_running "$pg"; then docker start "$pg" >/dev/null; started=1; sleep 5; fi
    mkdir -p "$EX_DIR/data/guacamole"
    log_info "Dumping database $db (pg_dump -Fc)"
    docker exec "$pg" pg_dump -U "$user" -d "$db" -Fc >"$EX_DIR/data/guacamole/guacamole.dump" \
        || die "pg_dump of the Guacamole database failed."
    docker exec -i "$pg" pg_restore -l <"$EX_DIR/data/guacamole/guacamole.dump" >/dev/null \
        || die "The Guacamole dump is not readable by pg_restore."
    printf 'guacamole/guacamole.dump\tguacamole/.restore/guacamole.dump\n' >>"$EX_DIR/data/index.tsv"
    log_ok "$(printf '%-34s %8s' guacamole/guacamole.dump "$(du -h "$EX_DIR/data/guacamole/guacamole.dump" | cut -f1)")"
    (( started )) && docker stop "$pg" >/dev/null
    if [[ -n "$d" ]]; then
        ex_tar "$(c_mount_src "$d" /drive)" guacamole/drive guacamole/drive
        ex_tar "$(c_mount_src "$d" /record)" guacamole/record guacamole/record
    fi
}

export_meshcentral() {
    local c=$1 base part src got=0 t
    log_step "MeshCentral ($c)"
    ex_set APP_MESHCENTRAL yes
    ex_set MESHCENTRAL_PORT "$(c_hostport "$c" 443/tcp)"
    ex_stop "$c"
    t=$(mktemp -d "$EX_DIR/.mesh.XXXXXX")
    for part in data files backups web; do
        src=""
        for base in /opt/meshcentral /meshcentral; do
            src=$(c_mount_src "$c" "$base/meshcentral-$part")
            if [[ -n "$src" ]]; then ex_tar "$src" "meshcentral/meshcentral-$part" "meshcentral/$part"; got=1; continue 2; fi
        done
        # not a mount: the data lives inside the container -- copy it out
        for base in /opt/meshcentral /meshcentral; do
            if docker cp "$c:$base/meshcentral-$part" "$t/" >/dev/null 2>&1; then
                if [[ "$part" == data ]] && grep -Eq '"(mongoDb|mongodb|postgres|mariaDB|mySQL)"[[:space:]]*:' "$t/meshcentral-data/config.json" 2>/dev/null; then
                    ex_note "MeshCentral: config.json uses an external database; only the files are migrated -- move that database yourself."
                fi
                ex_tar "$t/meshcentral-$part" "meshcentral/meshcentral-$part" "meshcentral/$part"; got=1
                [[ "$part" == data ]] && ex_note "MeshCentral: data was inside the container ($base/meshcentral-$part), now kept in a folder."
                break
            fi
        done
    done
    rm -rf "$t"
    (( got )) || ex_note "MeshCentral: no meshcentral-data found in $c -- not exported."
    return 0
}

export_audiobooks() {   # our own app: its settings come from this host's config, its state is ./config
    local c=$1 k d
    log_step "Audiobooks ($c)"
    [[ -f "$CONF_FILE" ]] && load_config
    ex_set APP_AUDIOBOOKS yes
    for k in "${CONF_KEYS[@]}"; do [[ "$k" == AUDIOBOOKS_* ]] && ex_set "$k" "${CFG[$k]:-}"; done
    load_secrets
    ex_secret AUDIOBOOKS_WEB_PASSWORD "${SECRETS[AUDIOBOOKS_WEB_PASSWORD]:-}"
    ex_secret AUDIOBOOKS_SMB_PASSWORD "${SECRETS[AUDIOBOOKS_SMB_PASSWORD]:-}"
    ex_stop "$c"
    d=$(c_mount_src "$c" /config); d=${d:-$(app_dir audiobooks)/config}
    ex_tar "$d" audiobooks/config audiobooks/config
    if share_mounts audiobooks 2>/dev/null | grep -qP '\tbind\t'; then
        ex_note "Audiobooks: host folders in AUDIOBOOKS_MOUNTS are not copied (only ./config: settings, backups, review queue) -- make them exist on the new host."
    fi
    [[ -n "${CFG[AUDIOBOOKS_SOURCE]:-}" ]] && ex_note "Audiobooks: builds from the local file ${CFG[AUDIOBOOKS_SOURCE]} -- copy it to the new host too (or clear AUDIOBOOKS_SOURCE)."
    return 0
}

export_bundle() {
    [[ $EUID -eq 0 ]] || die "Export needs root."
    command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 || die "Docker is not running here."
    local outdir host ts work c img repo proj out pass_file="" p1 p2
    outdir=$(getent passwd "$REAL_USER" | cut -d: -f6); outdir=${EXPORT_DIR:-${outdir:-/root}}
    host=$(hostname -s); ts=$(date +%F_%H%M)
    work=$(mktemp -d "$outdir/.dd-export.XXXXXX")
    EX_DIR="$work/export"; mkdir -p "$EX_DIR/data"
    ( umask 077; : >"$EX_DIR/secrets.env" )
    : >"$EX_DIR/data/index.tsv"
    log_step "Export from $host ($SCRIPT_NAME v$SCRIPT_VERSION)"
    printf '# %s\nFORMAT=%s\nSOURCE_HOST=%s\nSOURCE_DATE=%s\n' "$EXPORT_FORMAT" "$(conf_quote "$EXPORT_FORMAT")" \
        "$(conf_quote "$host")" "$(conf_quote "$(date -Iseconds)")" >"$EX_DIR/manifest.conf"

    # passphrase first, so nothing is stopped if the user backs out
    if [[ -n "$PASSPHRASE_FILE" ]]; then
        [[ -s "$PASSPHRASE_FILE" ]] || die "Passphrase file $PASSPHRASE_FILE is empty or missing."
        pass_file=$PASSPHRASE_FILE
    elif is_tty; then
        log_info "The bundle holds your app passwords, so it is encrypted. Choose a passphrase (you need it for --import)."
        while :; do
            read -rsp "  Passphrase: " p1 || true; echo
            read -rsp "  Again: " p2 || true; echo
            [[ -n "$p1" && "$p1" == "$p2" ]] && break
            log_warn "Empty or not matching, try again."
        done
        pass_file="$work/.pass"; ( umask 077; printf '%s\n' "$p1" >"$pass_file" ); p1=""; p2=""
    else
        die "Non-interactive export needs --passphrase-file FILE."
    fi

    local pihole="" portainer="" grafana="" prom="" nodeexp="" blackbox="" speedtest="" guac="" guacd="" mesh="" guacproj="" pg="" tlsport="" abt=""
    local -a pgs=() unknown=() nginx_c=()
    while IFS= read -r c; do
        [[ -n "$c" ]] || continue
        img=$(c_image "$c"); repo=$(image_repo "$img"); proj=$(c_project "$c")
        [[ "$proj" == "$PROJECT_NAME" ]] && continue
        [[ "$(c_inspect "$c" '{{.HostConfig.AutoRemove}}')" == true ]] && continue   # temporary (--rm) containers
        case "$repo" in
            */pihole|pihole)                           [[ -z "$pihole" ]] && pihole=$c || unknown+=("$c (second Pi-hole)") ;;
            portainer/portainer-ce|portainer/portainer-ee|portainer/portainer) [[ -z "$portainer" ]] && portainer=$c ;;
            grafana/grafana*)                          [[ -z "$grafana" ]] && grafana=$c ;;
            prom/prometheus|*/prometheus/prometheus)  [[ -z "$prom" ]] && prom=$c ;;
            *node-exporter*)                           [[ -z "$nodeexp" ]] && nodeexp=$c ;;
            *blackbox-exporter*)                       [[ -z "$blackbox" ]] && blackbox=$c ;;
            *speedtest-exporter*)                      [[ -z "$speedtest" ]] && speedtest=$c ;;
            guacamole/guacamole)                       guac=$c; guacproj=$proj ;;
            guacamole/guacd)                           guacd=$c ;;
            postgres|*/postgres)                       pgs+=("$c") ;;
            nginx|*/nginx)                             nginx_c+=("$c") ;;
            *meshcentral*)                             mesh=$c ;;
            "$AUDIOBOOKS_IMAGE_REPO")                   abt=$c ;;
            *)  if c_cmd "$c" | grep -qx meshcentral; then mesh=$c; else unknown+=("$c ($img)"); fi ;;
        esac
    done < <(docker ps -a --format '{{.Names}}')

    if [[ -n "$guac" ]]; then
        for c in ${pgs[@]+"${pgs[@]}"}; do [[ -n "$guacproj" && "$(c_project "$c")" == "$guacproj" ]] && { pg=$c; break; }; done
        [[ -z "$pg" && ${#pgs[@]} -eq 1 ]] && pg=${pgs[0]}
        for c in ${nginx_c[@]+"${nginx_c[@]}"}; do
            [[ -n "$guacproj" && "$(c_project "$c")" == "$guacproj" ]] && tlsport=$(c_hostport "$c" 443/tcp)
        done
    fi
    for c in ${pgs[@]+"${pgs[@]}"}; do [[ "$c" == "$pg" ]] || unknown+=("$c (postgres, not Guacamole's)"); done
    for c in ${nginx_c[@]+"${nginx_c[@]}"}; do [[ -n "$guacproj" && "$(c_project "$c")" == "$guacproj" ]] || unknown+=("$c (nginx)"); done

    [[ -n "$pihole" ]]    && export_pihole "$pihole"
    [[ -n "$portainer" ]] && export_portainer "$portainer"
    [[ -n "$grafana$prom" ]] && export_monitoring "$grafana" "$prom" "$nodeexp" "$blackbox" "$speedtest"
    [[ -n "$guac" ]]      && export_guacamole "$guac" "$guacd" "$pg" "$tlsport"
    [[ -n "$mesh" ]]      && export_meshcentral "$mesh"
    [[ -n "$abt" ]]       && export_audiobooks "$abt"

    if [[ -f "$CONF_FILE" ]]; then
        load_config
        local n cid
        for n in $(custom_names); do
            log_step "Custom app $n"
            for cid in $(docker ps -q --filter "label=com.docker.compose.project=$(custom_project "$n")"); do ex_stop "$(c_inspect "$cid" '{{.Name}}' | sed 's#^/##')"; done
            ex_tar "$(custom_dir "$n")" "custom/$n" "custom/$n"
        done
    fi

    local files_src; files_src="$(getent passwd "$REAL_USER" | cut -d: -f6)/web-site-content"
    if [[ -d "$files_src" ]]; then
        log_step "File share ($files_src)"
        ex_tar "$files_src" files/web-site-content files
        ex_set FILES_DIR "@STACKS@/files"
    fi

    local rc=0
    if (( ! EXPORT_LEAVE_STOPPED )) && (( ${#EX_STOPPED[@]} )); then
        log_step "Restarting stopped containers"
        for c in "${EX_STOPPED[@]}"; do docker start "$c" >/dev/null && log_ok "Started $c" || { log_warn "Could not start $c"; rc=1; }; done
    elif (( ${#EX_STOPPED[@]} )); then
        log_warn "Left stopped (--leave-stopped): ${EX_STOPPED[*]}"
    fi
    (( ${#unknown[@]} )) && ex_note "Not migrated (unknown to this installer): ${unknown[*]}"

    log_step "Writing bundle"
    out="$outdir/docker-dashboard-export-$host-$ts.tar.gz.enc"
    rm -rf "$EX_DIR"/.mesh.*
    tar -C "$work" --exclude .pass -cz export \
        | openssl enc -aes-256-cbc -pbkdf2 -iter 250000 -salt -pass "file:$pass_file" >"$out" \
        || { rm -f "$out"; die "Writing the encrypted bundle failed."; }
    chmod 600 "$out"; chown "$REAL_USER:" "$out" 2>/dev/null || true
    rm -rf "$work"
    log_ok "Bundle: $out ($(du -h "$out" | cut -f1), encrypted)"
    log_info "Changes made on this host after now are not in the bundle -- export again right before the cutover."
    log_info "Copy it to the new host, then: sudo ./docker-dashboard.sh --install --import $(basename "$out")"
    return $rc
}

# ---- import ---------------------------------------------------------------
IMPORT_STAGE="" IMPORT_FILES_DEFAULT=""

import_stage() {   # decrypt + unpack + apply manifest and secrets (no data written yet)
    local f=$1 pass_file="" p
    [[ -r "$f" ]] || die "Cannot read $f"
    IMPORT_STAGE="$DD_STATE_DIR/import"
    rm -rf "$IMPORT_STAGE"; mkdir -p "$IMPORT_STAGE"; chmod 700 "$IMPORT_STAGE"
    log_step "Import: unpack $(basename "$f") ($(du -h "$f" | cut -f1))"
    if [[ "$(head -c 8 "$f")" == "Salted__" ]]; then
        if [[ -n "$PASSPHRASE_FILE" ]]; then pass_file=$PASSPHRASE_FILE
        else
            is_tty || die "Encrypted bundle: pass --passphrase-file FILE."
            read -rsp "  Bundle passphrase: " p || true; echo
            pass_file="$IMPORT_STAGE/.pass"; ( umask 077; printf '%s\n' "$p" >"$pass_file" ); p=""
        fi
        openssl enc -d -aes-256-cbc -pbkdf2 -iter 250000 -pass "file:$pass_file" <"$f" | tar -xz -C "$IMPORT_STAGE" \
            || { rm -rf "$IMPORT_STAGE"; die "Could not decrypt/unpack the bundle (wrong passphrase?)."; }
        rm -f "$IMPORT_STAGE/.pass"
    else
        tar -xzf "$f" -C "$IMPORT_STAGE" || die "Could not unpack $f"
    fi
    local ex="$IMPORT_STAGE/export" line k
    [[ -f "$ex/manifest.conf" ]] && grep -q "^FORMAT='$EXPORT_FORMAT'" "$ex/manifest.conf" || die "Not a $SCRIPT_NAME export bundle."
    log_info "From $(sed -n "s/^SOURCE_HOST=//p" "$ex/manifest.conf" | tr -d "'") on $(sed -n "s/^SOURCE_DATE=//p" "$ex/manifest.conf" | tr -d "'")"
    while IFS= read -r line; do apply_cfg_line "$line"; done <"$ex/manifest.conf"
    if [[ "${CFG[FILES_DIR]}" == "@STACKS@/files" ]]; then
        CFG[FILES_DIR]="${CFG[STACKS_DIR]%/}/files"; IMPORT_FILES_DEFAULT=${CFG[FILES_DIR]}
    fi
    load_secrets
    while IFS= read -r line; do
        [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
        k=${BASH_REMATCH[1]}; in_list "$k" "${SECRET_KEYS[@]}" || continue
        SECRETS[$k]=$(printf '%s' "${BASH_REMATCH[2]}" | base64 -d)
    done <"$ex/secrets.env"
    log_ok "Apps in bundle: $(enabled_apps | xargs)"
    [[ -s "$ex/notes.txt" ]] && { log_info "Notes from the export:"; sed 's/^/    /' "$ex/notes.txt"; }
    return 0
}

import_data() {   # write the staged data into STACKS_DIR (after settings are final)
    local ex="$IMPORT_STAGE/export" tarf rel target
    [[ -n "$IMPORT_STAGE" && -f "$ex/data/index.tsv" ]] || return 0
    log_step "Import: restore data into $STACKS_DIR"
    save_secrets
    # the shared files were restored under the apps folder; follow it if the wizard moved that folder
    [[ -n "$IMPORT_FILES_DEFAULT" && "${CFG[FILES_DIR]}" == "$IMPORT_FILES_DEFAULT" ]] && CFG[FILES_DIR]="$STACKS_DIR/files"
    save_config
    # one decision for all existing data: overwrite means stopping the apps first
    local -a busy=()
    while IFS=$'\t' read -r tarf rel; do
        [[ -n "$tarf" ]] || continue
        [[ "$tarf" == *.dump ]] && rel="guacamole/data/postgres"   # the dump replaces the whole database
        [[ -d "$STACKS_DIR/$rel" && -n "$(ls -A "$STACKS_DIR/$rel" 2>/dev/null)" ]] && busy+=("$STACKS_DIR/$rel")
    done <"$ex/data/index.tsv"
    if (( ${#busy[@]} )); then
        log_warn "These folders already hold data and would be replaced by the bundle:"
        printf '      %s\n' "${busy[@]}" >&2
        confirm_typed OVERWRITE || die "Import stopped; nothing was changed. Type OVERWRITE (or --confirm OVERWRITE) to replace them."
        load_secrets
        local a; for a in "${APPS[@]}"; do app_down "$a" "its data is being replaced"; done
        in_list "$STACKS_DIR/guacamole/data/postgres" "${busy[@]}" && run rm -rf -- "$STACKS_DIR/guacamole/data/postgres"
    fi
    while IFS=$'\t' read -r tarf rel; do
        [[ -n "$tarf" ]] || continue
        target="$STACKS_DIR/$rel"
        if [[ "$tarf" == *.dump ]]; then
            run mkdir -p "$(dirname "$target")"
            run cp "$ex/data/$tarf" "$target"
            log_ok "$(printf '%-34s -> %s' "$tarf" "$target")"
            continue
        fi
        [[ -d "$target" && -n "$(ls -A "$target" 2>/dev/null)" ]] && run rm -rf -- "$target"
        run mkdir -p "$target"
        run tar --numeric-owner -xzf "$ex/data/$tarf" -C "$target"
        log_ok "$(printf '%-34s -> %s' "${tarf%.tar.gz}" "$target")"
    done <"$ex/data/index.tsv"
    (( DRY_RUN )) || rm -rf "$IMPORT_STAGE"
    state_set imported "$(date -Iseconds)"
    return 0
}
# -----------------------------------------------------------------------------
# SERVICES MENU
# -----------------------------------------------------------------------------
list_services() {
    if (( ${#SVC_NAME[@]} == 0 )); then log_info "No services yet (D detects them from running containers)."; return 0; fi
    local i
    for i in "${!SVC_NAME[@]}"; do
        printf '  %2d) %s[%s]%s %-18s %s\n' "$((i + 1))" "$D" "${SVC_GROUP[$i]}" "$NC" "${SVC_NAME[$i]}" "${SVC_URL[$i]}"
    done
}

pick_service() {   # pick_service VAR -> 0-based index
    local __v=$1 n
    read -rp "  Number: " n || return 1
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#SVC_NAME[@]} )) || { log_warn "No such entry"; return 1; }
    printf -v "$__v" '%s' "$((n - 1))"
}

service_prompt() {   # service_prompt GROUP NAME URL DESC -> sets P_G P_N P_U P_D
    local g n u d
    while :; do ask g "Group" "${1:-Services}"; valid_field "$g" && [[ -n "$g" ]] && break; log_warn "No '|' allowed"; done
    while :; do ask n "Name" "${2:-}"; valid_field "$n" && [[ -n "$n" ]] && break; log_warn "Name required, no '|'"; done
    while :; do ask u "URL (http:// or https://)" "${3:-}"; valid_url "$u" && break; log_warn "Must start with http:// or https:// and contain no spaces"; done
    while :; do ask d "Description (- for none)" "${4:-}"; [[ "$d" == - ]] && d=""; valid_field "$d" && break; log_warn "No '|' allowed"; done
    P_G=$g P_N=$n P_U=$u P_D=$d
}

menu_services() {
    ensure_config; detect_network; load_services
    local dirty=0 i j
    while :; do
        printf '\n  %sCustom links%s  (%s)\n' "$B" "$NC" "$SERVICES_FILE"
        list_services
        printf '\n   A) Add   E) Edit   R) Remove   M) Move   D) Detect from containers   H) Health now   0) Back\n'
        local ch; read -rp "  Choice: " ch || break
        case "${ch,,}" in
            a) service_prompt "Links" "" "" ""; svc_add "$P_G" "$P_N" "$P_U" "$P_D" && dirty=1 ;;
            e) pick_service i || continue
               service_prompt "${SVC_GROUP[$i]}" "${SVC_NAME[$i]}" "${SVC_URL[$i]}" "${SVC_DESC[$i]}"
               SVC_GROUP[i]=$P_G; SVC_NAME[i]=$P_N; SVC_URL[i]=$P_U; SVC_DESC[i]=$P_D; dirty=1 ;;
            r) pick_service i || continue
               confirm "Remove '${SVC_NAME[$i]}'?" n && { svc_remove "$i"; dirty=1; } ;;
            m) pick_service i || continue
               read -rp "  Move to position: " j || continue
               [[ "$j" =~ ^[0-9]+$ ]] && (( j >= 1 && j <= ${#SVC_NAME[@]} )) || { log_warn "No such position"; continue; }
               svc_move "$i" "$((j - 1))"; dirty=1 ;;
            d) save_services; menu_action detect_services; load_services; dirty=1 ;;
            h) (( dirty )) && { save_services; dirty=0; publish_services; }; menu_action health_check ;;
            0|q) break ;;
            *) printf '  %sInvalid choice%s\n' "$R" "$NC" ;;
        esac
        if (( dirty )); then save_services; dirty=0; publish_services; fi
    done
    return 0
}


# -----------------------------------------------------------------------------
# STATUS
# -----------------------------------------------------------------------------
show_status() {
    ensure_config; detect_network; load_services
    log_step "docker-dashboard status"
    printf '  %-20s %s\n' "Script" "v$SCRIPT_VERSION ($SCRIPT_PATH)"
    printf '  %-20s %s\n' "Config" "$( [[ -f "$CONF_FILE" ]] && echo "$CONF_FILE" || echo 'not configured')"
    printf '  %-20s %s\n' "Dashboard" "$(dashboard_url)  (http :${CFG[HTTP_PORT]} redirects)"
    printf '  %-20s %s\n' "Host address" "$(eff_host)  (detected ${DET_IP:-?} on ${DET_IFACE:-?})"
    printf '  %-20s %s\n' "Domain" "${CFG[DOMAIN]:-none (links use ports)}"
    printf '  %-20s %s\n' "Folders" "apps=$STACKS_DIR  dashboard=$DEPLOY_DIR"
    printf '  %-20s %s\n' "Secrets" "$( [[ -f "$SECRETS_FILE" ]] && echo "$SECRETS_FILE ($(secrets_file_backend))" || echo none)"
    if [[ -s "$DEPLOY_DIR/certs/dashboard.crt" ]]; then
        printf '  %-20s %s, %s\n' "Certificate" "${CFG[CERT_MODE]}" "$(openssl x509 -in "$DEPLOY_DIR/certs/dashboard.crt" -noout -enddate 2>/dev/null | sed 's/notAfter=/expires /')"
    fi
    printf '  %-20s %s\n' "File share" "$( [[ -n "${CFG[FILES_DIR]}" ]] && echo "${CFG[FILES_DIR]} -> /files/ (http: ${CFG[FILES_HTTP]})" || echo off)"
    printf '  %-20s %s\n' "Custom links" "${#SVC_NAME[@]}  ($SERVICES_FILE)"
    if [[ "${CFG[UPDATE_SCHEDULE]}" == off ]]; then printf '  %-20s %s\n' "Scheduled updates" "off"
    else printf '  %-20s %s\n' "Scheduled updates" "${CFG[UPDATE_SCHEDULE]} $( [[ "${CFG[UPDATE_SCHEDULE]}" == weekly ]] && echo "${CFG[UPDATE_DAY]} ")${CFG[UPDATE_TIME]}"; fi
    printf '  %-20s %s\n' "Last update run" "$(state_get last_update | sed 's/^$/never/')"
    printf '\n  %sApps%s\n' "$B" "$NC"
    local a st n
    for a in "${APPS[@]}"; do
        if app_on "$a"; then
            if docker_up; then
                n=$(docker ps -q --filter "label=com.docker.compose.project=$(app_project "$a")" | wc -l)
                st="${G}on${NC}, $n running"
            else st="${G}on${NC}"; fi
        else st="${D}off${NC}"; fi
        printf '  %-44s %b\n' "${APP_TITLE[$a]}" "$st"
    done
    for a in $(custom_names); do
        custom_load "$a"
        if [[ "${CA[ENABLED]}" == yes ]]; then
            if docker_up; then n=$(custom_ids_all "$a" | xargs -r docker inspect -f '{{.State.Running}}' 2>/dev/null | grep -c true); st="${G}on${NC}, $n running"
            else st="${G}on${NC}"; fi
        else st="${D}off${NC}"; fi
        printf '  %-44s %b\n' "${CA[TITLE]} (custom)" "$st"
    done
    if command -v systemctl >/dev/null 2>&1; then
        local tl; tl=$(systemctl list-timers "$UNIT_HEALTH.timer" "$UNIT_UPDATE.timer" "$UNIT_CERT.timer" --no-legend 2>/dev/null | awk '{print "    " $0}')
        [[ -n "$tl" ]] && printf '\n  Timers:\n%s\n' "$tl"
    fi
    if ! docker_up; then log_warn "Docker is not installed or not running."; return 0; fi
    echo
    docker ps -a --filter "label=com.docker.compose.project" --format '{{.Label "com.docker.compose.project"}}\t{{.Names}}\t{{.State}}\t{{.Status}}' \
        | awk -F'\t' -v pre="$APP_PREFIX" -v self="$PROJECT_NAME" '$1 == self || index($1, pre) == 1' | sort \
        | awk -F'\t' 'BEGIN {printf "  %-16s %-22s %-9s %s\n", "PROJECT", "CONTAINER", "STATE", "STATUS"} {printf "  %-16s %-22s %-9s %s\n", $1, $2, $3, $4}'
    if [[ -f "$DEPLOY_DIR/html/status.json" ]]; then
        local up down
        up=$(grep -c '"state": "up"' "$DEPLOY_DIR/html/status.json" || true)
        down=$(grep -c '"state": "down"' "$DEPLOY_DIR/html/status.json" || true)
        echo; printf '  Link health: %s up, %s down (menu 9 / --health for detail)\n' "$up" "$down"
    fi
    return 0
}

# -----------------------------------------------------------------------------
# SETTINGS
# -----------------------------------------------------------------------------
ask_valid() {   # ask_valid KEY "Prompt" VALIDATOR -- '-' clears optional values
    local key=$1 prompt=$2 v=$3 val
    while :; do
        ask val "$prompt" "${CFG[$key]}"
        [[ "$val" == "-" ]] && val=""
        if "$v" "$val"; then CFG[$key]=$val; return 0; fi
        log_warn "Invalid value '$val'"
        { (( ASSUME_YES )) || ! is_tty; } && die "Invalid value for $key: '$val'"
    done
}
v_any()       { valid_field "$1"; }
v_title()     { [[ -n "$1" ]] && valid_field "$1"; }
v_host()      { [[ "$1" == auto ]] || valid_ipv4 "$1" || valid_hostname "$1"; }
v_names()     { local n; for n in ${1//,/ }; do valid_ipv4 "$n" || valid_hostname "${n#\*.}" || return 1; done; }
v_domain_opt(){ [[ -z "$1" ]] || { valid_hostname "$1" && [[ "$1" == *.* ]]; }; }
v_sub()       { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; }
v_port()      { valid_port "$1"; }
v_port_opt()  { [[ -z "$1" ]] || valid_port "$1"; }
v_path()      { valid_abs_path "$1"; }
v_path_opt()  { [[ -z "$1" ]] || valid_abs_path "$1"; }
v_file_opt()  { [[ -z "$1" ]] || [[ "$1" == /* && -r "$1" ]]; }
v_image()     { [[ "$1" =~ ^[a-z0-9][a-z0-9._/:@-]*$ ]]; }
v_certmode()  { [[ "$1" =~ ^(selfsigned|custom|fetch|push)$ ]]; }
v_user()      { [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,30}$ ]]; }
v_from_opt()  { [[ -z "$1" || "$1" =~ ^[0-9A-Fa-f.:/,*?]+$ ]]; }
v_days()      { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 30 && $1 <= 3650 )); }
v_yesno()     { [[ "$1" =~ ^(yes|no)$ ]]; }
v_minutes()   { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 60 )); }
v_sched()     { [[ "$1" =~ ^(off|daily|weekly)$ ]]; }
v_day()       { [[ "$1" =~ ^(Mon|Tue|Wed|Thu|Fri|Sat|Sun)$ ]]; }
v_time()      { [[ "$1" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; }
v_words()     { [[ -z "$1" || "$1" =~ ^[A-Za-z0-9_.,\ -]+$ ]]; }
v_delegate()  { local e IFS=';'; for e in $1; do e="${e#"${e%%[![:space:]]*}"}"; [[ -z "$e" || "$e" =~ ^[a-z0-9][a-z0-9_-]*=/.+ ]] || return 1; done; }
v_tz()        { [[ "$1" =~ ^[A-Za-z_]+(/[A-Za-z0-9_+-]+)*$ ]]; }
v_retention() { [[ "$1" =~ ^[0-9]+[smhdwy]$ ]]; }
v_kv()        { local e IFS=';'; for e in $1; do e=$(trim "$e"); [[ -z "$e" || "$e" =~ ^[A-Za-z_][A-Za-z0-9_]*=[^\'[:cntrl:]]*$ ]] || return 1; done; }
v_fetchsrc()  { [[ -z "$1" || "$1" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.:_-]+:/[^[:space:]\']*$ ]]; }
v_fname()     { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }
v_url()       { valid_url "$1"; }
v_dnsmasq()   { [[ -z "$1" || "$1" =~ ^[A-Za-z0-9][A-Za-z0-9=,./:#_-]*(\;[A-Za-z0-9][A-Za-z0-9=,./:#_-]*)*$ ]]; }
v_healthdns() { [[ "$1" =~ ^(pihole|host)$ ]]; }
v_dashmode()  { [[ "$1" =~ ^(full|proxy|none)$ ]]; }
v_nbaccess()  { [[ "$1" =~ ^(proxy-auth|proxy|direct)$ ]]; }
v_fbvariant() { [[ "$1" =~ ^(xpra|node|jlesage)$ ]]; }
v_image_opt() { [[ -z "$1" ]] || v_image "$1"; }
v_num()       { [[ "$1" =~ ^[0-9]{1,6}$ ]]; }
v_gitref()    { [[ -z "$1" || "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]{0,99}$ ]]; }
v_abs_file_opt() { [[ -z "$1" || ( "$1" == /* && "$1" != *[[:space:]\'\"]* ) ]]; }
v_smbuser()   { [[ -z "$1" || "$1" =~ ^[A-Za-z0-9._@\ -]+$ && "$1" != *,* ]]; }
v_smbvers()   { [[ -z "$1" || "$1" =~ ^(1\.0|2\.0|2\.1|3|3\.0|3\.02|3\.1\.1|default)$ ]]; }
v_smbopts()   { [[ -z "$1" || "$1" =~ ^[A-Za-z0-9_]+(=[A-Za-z0-9._/:-]+)?(,[A-Za-z0-9_]+(=[A-Za-z0-9._/:-]+)?)*$ ]] && [[ ! "$1" =~ (^|,)(pass|password|username|user)= ]]; }
v_pct()       { [[ "$1" =~ ^[0-9]{1,3}$ ]] && (( $1 >= 1 && $1 <= 100 )); }
v_load()      { [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]; }
section() { printf '\n  %s%s%s\n' "$B" "$1" "$NC"; }

cfg_page() {
    section "Page, domain and host"
    log_info "full = HTTPS proxy with app names + landing page | proxy = app names, no landing page | none = no nginx, apps on direct ports"
    ask_valid DASH_MODE "Dashboard mode (full/proxy/none)" v_dashmode
    ask_valid DASH_TITLE "Page title" v_title
    [[ -z "${CFG[DOMAIN]}" ]] && CFG[DOMAIN]=$(detect_domain)
    ask_valid DOMAIN "Domain for app names, e.g. example.net -> grafana.example.net (- for none: links use ports)" v_domain_opt
    [[ -n "${CFG[DOMAIN]}" ]] && ask_valid DASH_SUBDOMAIN "Dashboard name (-> $(fqdn "${CFG[DASH_SUBDOMAIN]}"))" v_sub
    detect_network
    log_info "Moving this host to a new IP? Use P in the main menu instead: it also rewrites saved links."
    ask_valid HOST_ADDR "Address the names point at (auto = $DET_IP; set the FINAL IP if this host will move)" v_host
    ask_valid TIMEZONE "Time zone for the apps" v_tz
}
cfg_ports() {
    section "Dashboard ports"
    ask_valid HTTP_PORT  "HTTP port (redirects to HTTPS)" v_port
    ask_valid HTTPS_PORT "HTTPS port" v_port
    [[ "${CFG[HTTP_PORT]}" != "${CFG[HTTPS_PORT]}" ]] || { log_warn "Ports must differ"; cfg_ports; }
}
cfg_cert() {
    section "Certificate"
    log_info "selfsigned = generated here | custom = files on this host | fetch = copy over scp daily (e.g. from OPNsense acme.sh)"
    log_info "push = another host pushes it over SSH when it renews (e.g. the OPNsense install_wildcard_cert_api.sh deployer)"
    ask_valid CERT_MODE "Mode" v_certmode
    case "${CFG[CERT_MODE]}" in
        custom)
            ask_valid CERT_FILE "Certificate file (full chain PEM)" v_file_opt
            ask_valid CERT_KEY_FILE "Private key file (PEM)" v_file_opt
            [[ -n "${CFG[CERT_FILE]}" && -n "${CFG[CERT_KEY_FILE]}" ]] || { log_warn "Both files are required"; cfg_cert; } ;;
        fetch)
            ask_valid CERT_FETCH_SOURCE "Source user@host:/folder (e.g. certsync@192.168.0.253:/path/to/certs)" v_fetchsrc
            ask_valid CERT_FETCH_CERT "Certificate file name in that folder" v_fname
            ask_valid CERT_FETCH_KEY "Key file name in that folder" v_fname
            [[ -n "${CFG[CERT_FETCH_SOURCE]}" ]] || { log_warn "A source is required"; cfg_cert; return 0; }
            [[ -f "$FETCH_KEY" ]] || { confirm "Create the SSH key used for fetching now?" y && cert_fetch_key; } ;;
        push)
            ask_valid CERT_PUSH_USER "Local user the deployer logs in as" v_user
            ask_valid CERT_PUSH_FROM "Only accept pushes from (IP/CIDR list, - for any)" v_from_opt
            confirm "Set up the push user and its key now?" y && { save_config; cert_push_setup; }
            ask_valid EXTRA_NAMES "Extra names for the temporary self-signed cert (- to clear)" v_names ;;
        *)  ask_valid CERT_DAYS "Self-signed validity in days (30-3650)" v_days
            ask_valid EXTRA_NAMES "Extra names for the certificate (- to clear)" v_names ;;
    esac
    return 0
}
cfg_files() {
    section "File share (/files/ on the page, e.g. scripts to curl onto other machines)"
    ask_valid FILES_DIR "Folder to share read-only (- to turn off)" v_path_opt
    [[ -n "${CFG[FILES_DIR]}" ]] && ask_valid FILES_HTTP "Also allow plain-HTTP downloads on :${CFG[HTTP_PORT]}/files/ (yes/no)" v_yesno
    return 0
}
cfg_health() {
    section "Health checks (status dots on the page)"
    ask_valid HEALTH_CHECK "Check links from this host (yes/no)" v_yesno
    [[ "${CFG[HEALTH_CHECK]}" == yes ]] && ask_valid HEALTH_INTERVAL "Interval in minutes (1-60)" v_minutes
    [[ "${CFG[HEALTH_CHECK]}" == yes ]] && ask_valid HEALTH_DNS "Look names up via Pi-hole first, then this host's DNS (pihole), or this host's DNS only (host)" v_healthdns
    ask_valid HOST_PANEL "Show host health (CPU, memory, disks, containers) on the page (yes/no)" v_yesno
    if [[ "${CFG[HOST_PANEL]}" == yes ]]; then
        ask_valid HOST_DISK_WARN "Disk use warning at %" v_pct
        ask_valid HOST_DISK_CRIT "Disk use critical at %" v_pct
        ask_valid HOST_MEM_WARN "Memory use warning at %" v_pct
        ask_valid HOST_MEM_CRIT "Memory use critical at %" v_pct
        ask_valid HOST_LOAD_WARN "5-min load per CPU core, warning at" v_load
        ask_valid HOST_LOAD_CRIT "5-min load per CPU core, critical at" v_load
    fi
    return 0
}
cfg_updates() {
    section "Container updates"
    ask_valid UPDATE_SCHEDULE "Automatic schedule: off | daily | weekly" v_sched
    if [[ "${CFG[UPDATE_SCHEDULE]}" != off ]]; then
        [[ "${CFG[UPDATE_SCHEDULE]}" == weekly ]] && ask_valid UPDATE_DAY "Day (Mon..Sun)" v_day
        ask_valid UPDATE_TIME "Time (HH:MM, 24h, local)" v_time
    fi
    ask_valid UPDATE_PRUNE "Remove dangling images afterwards (yes/no)" v_yesno
    ask_valid UPDATE_EXCLUDE "Never update these apps/containers/projects (space-separated, - to clear)" v_words
    ask_valid UPDATE_DELEGATE "Projects updated by their own installer: project=command;... (- to clear)" v_delegate
    ask_valid WATCHTOWER_IMAGE "Watchtower image (for docker-run containers)" v_image
}
cfg_paths() {
    section "Paths and image"
    ask_valid STACKS_DIR "Apps folder (one subfolder per app, data included)" v_path
    ask_valid DEPLOY_DIR "Dashboard folder" v_path
    ask_valid NGINX_IMAGE "nginx image" v_image
    DEPLOY_DIR=${CFG[DEPLOY_DIR]%/}; STACKS_DIR=${CFG[STACKS_DIR]%/}
}

cfg_app() {   # per-app settings
    local a=$1
    section "${APP_TITLE[$a]}"
    case "$a" in
        pihole)
            ask_valid PIHOLE_IMAGE "Image" v_image
            ask_valid PIHOLE_SUBDOMAIN "Name (-> $(fqdn "${CFG[PIHOLE_SUBDOMAIN]}"))" v_sub
            ask_valid PIHOLE_DNS_PORT "DNS port on the host" v_port
            ask_valid PIHOLE_WEB_PORT "Direct web port on the host (- for proxy only)" v_port_opt
            ask_valid PIHOLE_LOCAL_DNS "Answer the dashboard's names itself (yes/no)" v_yesno
            ask_valid PIHOLE_NO_PASSWORD "Web login WITHOUT a password (yes/no)" v_yesno
            ask_valid PIHOLE_DNSMASQ_LINES "Extra dnsmasq lines, a;b (- for none)" v_dnsmasq
            ask_valid PIHOLE_EXTRA_ENV "Extra FTLCONF_* settings, K=V;K=V (- to clear)" v_kv ;;
        portainer)
            ask_valid PORTAINER_IMAGE "Image" v_image
            ask_valid PORTAINER_SUBDOMAIN "Name (-> $(fqdn "${CFG[PORTAINER_SUBDOMAIN]}"))" v_sub
            ask_valid PORTAINER_HTTPS_PORT "Direct HTTPS port (- for proxy only)" v_port_opt
            ask_valid PORTAINER_EDGE_PORT "Edge agent port (- for none)" v_port_opt ;;
        monitoring)
            ask_valid GRAFANA_IMAGE "Grafana image" v_image
            ask_valid PROMETHEUS_IMAGE "Prometheus image" v_image
            ask_valid GRAFANA_SUBDOMAIN "Grafana name (-> $(fqdn "${CFG[GRAFANA_SUBDOMAIN]}"))" v_sub
            ask_valid PROMETHEUS_SUBDOMAIN "Prometheus name (-> $(fqdn "${CFG[PROMETHEUS_SUBDOMAIN]}"))" v_sub
            ask_valid GRAFANA_PORT "Direct Grafana port (- for proxy only)" v_port_opt
            ask_valid PROMETHEUS_PORT "Direct Prometheus port (- for proxy only)" v_port_opt
            ask_valid NODEEXP_PORT "Node exporter port (- for none)" v_port_opt
            ask_valid BLACKBOX_PORT "Blackbox exporter port (- for none)" v_port_opt
            ask_valid SPEEDTEST_PORT "Speedtest exporter port (- for none)" v_port_opt
            ask_valid PROMETHEUS_RETENTION "Metrics retention (e.g. 90d)" v_retention
            ask_valid GRAFANA_PLUGINS "Grafana plugins, comma-separated (- for none)" v_any
            ask_valid GRAFANA_EXTRA_ENV "Extra GF_* settings, K=V;K=V (- to clear)" v_kv ;;
        guacamole)
            ask_valid GUACAMOLE_IMAGE "Guacamole image" v_image
            ask_valid GUACD_IMAGE "guacd image" v_image
            ask_valid GUAC_POSTGRES_IMAGE "PostgreSQL image (keep the major version once data exists)" v_image
            ask_valid GUACAMOLE_SUBDOMAIN "Name (-> $(fqdn "${CFG[GUACAMOLE_SUBDOMAIN]}"))" v_sub
            ask_valid GUACAMOLE_TLS_PORT "Extra HTTPS port served by the dashboard (- for none)" v_port_opt
            ask_valid GUACAMOLE_HTTP_PORT "Direct HTTP port from the container, e.g. without the proxy (- for none)" v_port_opt ;;
        meshcentral)
            ask_valid MESHCENTRAL_IMAGE "Image" v_image
            ask_valid MESHCENTRAL_SUBDOMAIN "Name (-> $(fqdn "${CFG[MESHCENTRAL_SUBDOMAIN]}"))" v_sub
            ask_valid MESHCENTRAL_PORT "Direct HTTPS port, used by agents (- for none)" v_port_opt ;;
        filebot)
            log_info "xpra = official FileBot desktop in the browser (default) | node = official amc web UI | jlesage = community image"
            ask_valid FILEBOT_VARIANT "Variant (xpra/node/jlesage)" v_fbvariant
            log_info "Image: $(filebot_image) (enter one only to pin a tag; - for the variant's default)"
            ask_valid FILEBOT_IMAGE "Image" v_image_opt
            ask_valid FILEBOT_SUBDOMAIN "Name (-> $(fqdn "${CFG[FILEBOT_SUBDOMAIN]}"))" v_sub
            ask_valid FILEBOT_WEB_PORT "Direct port on the host (- for proxy only)" v_port_opt
            ask_valid FILEBOT_NO_PASSWORD "Web login WITHOUT a password (yes/no) - only on a network you trust" v_yesno
            if [[ "${CFG[FILEBOT_NO_PASSWORD]}" != yes ]]; then
                [[ "$(filebot_variant)" == xpra ]] && log_info "Login: password only (vault FILEBOT_WEB_PASSWORD)." \
                    || ask_valid FILEBOT_WEB_USER "Web login user" v_user
            else log_warn "FileBot: no login - anyone who can reach it can rename and move your files."; fi
            ask_valid FILEBOT_UID "Run as user ID (file owner on local folders and SMB mounts)" v_num
            ask_valid FILEBOT_GID "Run as group ID" v_num
            ask_valid FILEBOT_EXTRA_ENV "Extra settings, K=V;K=V (- to clear)" v_kv
            if is_tty && (( ! ASSUME_YES )); then
                load_secrets
                log_info "Media folders: SMB shares (e.g. on your NAS) or folders on this host. Keep input and output under one"
                log_info "mount: FileBot can only MOVE/HARDLINK within it."
                shares_menu filebot
            fi ;;
        netboot)
            log_info "netboot.xyz (official image): PXE boot menus over TFTP, plus a web UI to manage menus and local ISOs."
            ask_valid NETBOOT_IMAGE "Image" v_image
            log_info "Web UI: proxy-auth = https://$(fqdn "${CFG[NETBOOT_SUBDOMAIN]}" || true) with a login | proxy = same, no login | direct = http://$(eff_host):<port> only"
            ask_valid NETBOOT_ACCESS "Web UI access (proxy-auth/proxy/direct)" v_nbaccess
            [[ "${CFG[NETBOOT_ACCESS]}" != direct ]] && ask_valid NETBOOT_SUBDOMAIN "Name (-> $(fqdn "${CFG[NETBOOT_SUBDOMAIN]}"))" v_sub
            [[ "${CFG[NETBOOT_ACCESS]}" == direct ]] && log_info "Direct access without a port set uses $(netboot_web_port)."
            [[ "${CFG[NETBOOT_ACCESS]}" == proxy-auth ]] && ask_valid NETBOOT_WEB_USER "Web login user (password: vault NETBOOT_WEB_PASSWORD)" v_user
            ask_valid NETBOOT_WEB_PORT "Direct web UI port, no login (- for none; direct access picks 3000/3001 if empty)" v_port_opt
            ask_valid NETBOOT_ASSETS_PORT "Assets web server port, for local ISOs (- for none)" v_port_opt
            ask_valid NETBOOT_TFTP_PORT "TFTP port (PXE needs 69)" v_port
            ask_valid NETBOOT_MENU_VERSION "Menu version (- for the latest)" v_words
            ask_valid NETBOOT_UID "Run as user ID (file owner on local folders and SMB mounts)" v_num
            ask_valid NETBOOT_GID "Run as group ID" v_num
            ask_valid NETBOOT_EXTRA_ENV "Extra settings, K=V;K=V (- to clear)" v_kv
            if is_tty && (( ! ASSUME_YES )); then
                load_secrets
                log_info "Assets (ISOs, boot images): a folder here or an SMB share on another server. Menus stay in $(app_dir netboot)/config."
                shares_menu netboot
            fi ;;
        audiobooks)
            log_info "Audiobooks: audiobook-tagger's web UI (review queue, jobs, rollback). The image is built on this host."
            log_info "Source: $AUDIOBOOKS_REPO @ $(audiobooks_ref || true) ${CFG[AUDIOBOOKS_SOURCE]:+(overridden by the local file ${CFG[AUDIOBOOKS_SOURCE]})}"
            ask_valid AUDIOBOOKS_REF "Pinned commit of $AUDIOBOOKS_REPO (- for the built-in ${AUDIOBOOKS_REF_DEFAULT:0:7})" v_gitref
            ask_valid AUDIOBOOKS_SOURCE "Build from a local audiobook-tagger.py instead (absolute path; - for none)" v_abs_file_opt
            ask_valid AUDIOBOOKS_SUBDOMAIN "Name (-> $(fqdn "${CFG[AUDIOBOOKS_SUBDOMAIN]}"))" v_sub
            ask_valid AUDIOBOOKS_WEB_PORT "Direct port on the host (- for proxy only; needed without a domain, else $AUDIOBOOKS_PORT)" v_port_opt
            ask_valid AUDIOBOOKS_NO_PASSWORD "Web login WITHOUT a password (yes/no) - only on a network you trust" v_yesno
            if [[ "${CFG[AUDIOBOOKS_NO_PASSWORD]}" != yes ]]; then
                log_info "Login: password only (vault AUDIOBOOKS_WEB_PASSWORD, generated on first apply)."
            else log_warn "Audiobooks: no login - anyone who can reach it can tag, convert, organize and roll back (needs audiobook-tagger 2.3.0+)."; fi
            ask_valid AUDIOBOOKS_UID "Run as user ID (file owner on local folders and SMB mounts)" v_num
            ask_valid AUDIOBOOKS_GID "Run as group ID" v_num
            ask_valid AUDIOBOOKS_EXTRA_ENV "Extra settings, K=V;K=V (- to clear)" v_kv
            if is_tty && (( ! ASSUME_YES )); then
                load_secrets
                log_info "Libraries: SMB shares (e.g. on your NAS) or folders on this host. Each one is a library in the web UI."
                log_info "Settings, backups (for rollback), logs and the review queue stay in $(app_dir audiobooks)/config."
                shares_menu audiobooks
            fi ;;
        gvm)
            log_info "Greenbone needs ~8 GB RAM and a long first feed sync. It uses Greenbone's own compose file."
            ask_valid GVM_SUBDOMAIN "Name (-> $(fqdn "${CFG[GVM_SUBDOMAIN]}"))" v_sub
            ask_valid GVM_COMPOSE_URL "compose.yaml URL" v_url ;;
    esac
}

config_summary() {
    local k
    section "Current settings"
    for k in "${CONF_KEYS[@]}"; do printf '  %-22s %s\n' "$k" "${CFG[$k]:-${D}(empty)${NC}}"; done
}

detect_defaults() {
    [[ -f "$CONF_FILE" ]] && return 0
    if [[ -z "${CFG[UPDATE_DELEGATE]}" && -x /usr/local/sbin/mediastack-installer ]]; then
        CFG[UPDATE_DELEGATE]="mediastack=/usr/local/sbin/mediastack-installer --apply --yes"
        log_info "Found mediastack-installer: MediaStack updates will be delegated to it."
    fi
    return 0
}

cfg_apps_toggle() {
    section "Apps"
    local a ans
    for a in "${APPS[@]}"; do
        ans=${CFG[APP_${a^^}]}
        ask ans "Install ${APP_TITLE[$a]}? (yes/no)" "$ans"
        [[ "$ans" =~ ^(yes|no)$ ]] || ans=no
        CFG[APP_${a^^}]=$ans
    done
}

config_wizard() {
    log_step "Settings"
    ensure_config
    detect_defaults
    cfg_page; cfg_apps_toggle
    if is_tty && (( ! ASSUME_YES )) && confirm "Review per-app settings (images, names, ports)?" n; then
        local a; for a in $(enabled_apps); do cfg_app "$a"; done
    elif is_tty && (( ! ASSUME_YES )); then
        app_on filebot && cfg_app filebot   # their folders / SMB shares need answers either way
        app_on netboot && cfg_app netboot
        app_on audiobooks && cfg_app audiobooks
    fi
    cfg_ports; cfg_cert; cfg_files; cfg_health; cfg_updates; cfg_paths
    config_summary
    confirm "Save these settings?" y || die "Cancelled; nothing saved."
    save_config
}

menu_settings() {
    ensure_config
    while :; do
        printf '\n  %sSettings%s  (%s)\n' "$B" "$NC" "$CONF_FILE"
        printf '   1) Page, domain, host   2) Dashboard ports   3) Certificate\n'
        printf '   4) File share   5) Health checks   6) Container updates   7) Paths and image\n'
        printf '   V) View   S) Save   A) Save + apply   0) Back (unsaved changes are discarded)\n'
        local ch; read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) cfg_page ;; 2) cfg_ports ;; 3) cfg_cert ;; 4) cfg_files ;;
            5) cfg_health ;; 6) cfg_updates ;; 7) cfg_paths ;;
            v) config_summary ;;
            s) save_config ;;
            a) save_config; menu_action stack_apply ;;
            0|q) load_config; return 0 ;;
            *) printf '  %sInvalid choice%s\n' "$R" "$NC" ;;
        esac
    done
}

menu_apps() {
    ensure_config
    local i a ch
    while :; do
        printf '\n  %sApps%s\n' "$B" "$NC"
        for i in "${!APPS[@]}"; do
            a=${APPS[$i]}
            printf '   %d) %-44s %b\n' "$((i + 1))" "${APP_TITLE[$a]}" "$(app_on "$a" && echo "${G}on${NC}" || echo "${D}off${NC}")"
        done
        printf '   C) Custom apps (%s)\n' "$(custom_names | wc -l)"
        app_on filebot && printf '   F) FileBot folders and SMB shares (%s)\n' "$(filebot_mounts 2>/dev/null | wc -l)"
        app_on netboot && printf '   N) netboot.xyz assets and SMB shares (%s)\n' "$(share_mounts netboot 2>/dev/null | wc -l)"
        app_on audiobooks && printf '   B) Audiobooks libraries and SMB shares (%s)\n' "$(share_mounts audiobooks 2>/dev/null | wc -l)"
        printf '\n   T) Toggle on/off   E) Edit settings   S) Save   A) Save + apply   0) Back (unsaved changes are discarded)\n'
        read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            c) menu_custom ;;
            f) app_on filebot || { log_warn "Turn FileBot on first (T)."; continue; }
               load_secrets; shares_menu filebot; log_info "Save (S) or Save + apply (A) to use them." ;;
            n) app_on netboot || { log_warn "Turn netboot.xyz on first (T)."; continue; }
               load_secrets; shares_menu netboot; log_info "Save (S) or Save + apply (A) to use them." ;;
            b) app_on audiobooks || { log_warn "Turn Audiobooks on first (T)."; continue; }
               load_secrets; shares_menu audiobooks; log_info "Save (S) or Save + apply (A) to use them." ;;
            t|e) read -rp "  App number: " i || continue
                 [[ "$i" =~ ^[0-9]+$ ]] && (( i >= 1 && i <= ${#APPS[@]} )) || { log_warn "No such app"; continue; }
                 a=${APPS[$((i - 1))]}
                 if [[ "${ch,,}" == t ]]; then
                     if app_on "$a"; then CFG[APP_${a^^}]=no; log_info "${APP_TITLE[$a]}: off (containers stop on apply; data is kept)"
                     else CFG[APP_${a^^}]=yes; log_info "${APP_TITLE[$a]}: on"
                          [[ "$a" == filebot ]] && confirm "Set up FileBot now (variant, login, SMB shares)?" y && cfg_app filebot
                          [[ "$a" == netboot ]] && confirm "Set up netboot.xyz now (access, ports, assets / SMB shares)?" y && cfg_app netboot
                          [[ "$a" == audiobooks ]] && confirm "Set up Audiobooks now (source, port, libraries / SMB shares)?" y && cfg_app audiobooks; fi
                 else cfg_app "$a"; fi ;;
            s) save_config ;;
            a) save_config; menu_action stack_apply ;;
            0|q) load_config; return 0 ;;
            *) printf '  %sInvalid choice%s\n' "$R" "$NC" ;;
        esac
    done
}

secret_state() {   # what the Secrets menu shows for NAME
    if nopass "$1"; then printf 'none (login without a password)'
    elif secret_is_set "$1"; then printf 'set'
    elif [[ "$1" == PIHOLE_PASSWORD && -f "$(app_dir pihole)/etc-pihole/pihole.toml" ]]; then printf "%snot managed (Pi-hole's own pihole.toml password)%s" "$D" "$NC"
    else printf '%snot set%s' "$D" "$NC"; fi
}

# secret_change NAME VALUE -- VALUE "" = generate; "-" = no password at all (only for the logins in NOPASS_KEY)
secret_change() {
    local k=$1 v=$2
    in_list "$k" "${SECRET_KEYS[@]}" || die "Unknown secret '$k' (one of: ${SECRET_KEYS[*]})."
    load_secrets
    if [[ "$v" == - && -n "${NOPASS_KEY[$k]:-}" ]]; then
        CFG[${NOPASS_KEY[$k]}]=yes; save_config
        unset "SECRETS[$k]"; save_secrets
        log_ok "$k: no password - that login is off (takes effect on apply)"
        return 0
    fi
    [[ "$v" == - ]] && die "'-' (no password) is only allowed for: ${!NOPASS_KEY[*]}."
    [[ "$k" == *_SMB_PASSWORD && -z "$v" ]] && die "Enter the SMB share's password (it can't be generated)."
    [[ "$k" == FILEBOT_WEB_PASSWORD && "$v" == *[,\$\"]* ]] && die "FILEBOT_WEB_PASSWORD may not contain , \$ or \" (xpra's login option syntax)."
    v=${v:-$(gen_password)}
    if [[ "$k" == GUAC_DB_PASSWORD ]] && docker ps -q --filter name='^guacamole-postgres$' | grep -q .; then
        printf 'ALTER USER "%s" WITH PASSWORD :%s;\n' "${CFG[GUAC_DB_USER]}" "'pw'" | guac_psql -v pw="$v" >/dev/null \
            || die "Could not change the password in PostgreSQL; vault not changed."
        log_ok "PostgreSQL user password changed (apply restarts Guacamole with it)"
    fi
    if nopass "$k"; then CFG[${NOPASS_KEY[$k]}]=no; save_config; fi      # a password turns the login back on
    SECRETS[$k]=$v; save_secrets
    case "$k" in
        PIHOLE_PASSWORD|GUAC_DB_PASSWORD) log_info "Takes effect on the next apply (menu 5, or --apply)." ;;
        GRAFANA_ADMIN_PASSWORD) log_info "Grafana only reads this on its first start; change an existing login in the Grafana UI." ;;
        GVM_ADMIN_PASSWORD) log_info "Run --gvm-password to set it in Greenbone." ;;
        FILEBOT_WEB_PASSWORD|FILEBOT_SMB_PASSWORD|NETBOOT_WEB_PASSWORD|NETBOOT_SMB_PASSWORD|AUDIOBOOKS_WEB_PASSWORD|AUDIOBOOKS_SMB_PASSWORD)
            log_info "Takes effect on the next apply (menu 5, or --apply)." ;;
    esac
}

show_secret() {   # --show-secret NAME
    local k=$1
    in_list "$k" "${SECRET_KEYS[@]}" || die "Unknown secret '$k' (one of: ${SECRET_KEYS[*]})."
    load_secrets
    if nopass "$k"; then echo "(none: that login is turned off)"; return 0; fi
    if secret_is_set "$k"; then printf '%s\n' "${SECRETS[$k]}"; return 0; fi
    if [[ "$k" == PIHOLE_PASSWORD ]]; then
        log_info "Not managed here: Pi-hole uses the password in its own pihole.toml (carried over from the old host)."
        log_info "Reset it with:  docker exec -it pihole pihole setpassword   or set one here: --set-secret PIHOLE_PASSWORD"
    else
        log_info "$k is not set."
    fi
    return 1
}

menu_secrets() {
    ensure_config; load_secrets
    local k ch v
    while :; do
        printf '\n  %sSecrets%s  (%s)\n' "$B" "$NC" "$SECRETS_FILE"
        for k in "${SECRET_KEYS[@]}"; do printf '   %-24s %b\n' "$k" "$(secret_state "$k")"; done
        printf '\n   R) Reveal one   C) Change one   0) Back\n'
        read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            r) read -rp "  Name: " k || continue; in_list "$k" "${SECRET_KEYS[@]}" || { log_warn "Unknown"; continue; }
               ( show_secret "$k" ) | sed 's/^/  /' || true ;;
            c) read -rp "  Name: " k || continue; in_list "$k" "${SECRET_KEYS[@]}" || { log_warn "Unknown"; continue; }
               [[ -n "${NOPASS_KEY[$k]:-}" ]] && log_info "Enter - for NO password (that login turned off)."
               read -rsp "  New value (empty = generate): " v || true; echo
               menu_action secret_change "$k" "$v"
               load_config; SECRETS_LOADED=0; load_secrets     # it ran in a subshell: pick up what it saved
               if [[ "$k" =~ ^(PIHOLE_PASSWORD|GUAC_DB_PASSWORD|FILEBOT_WEB_PASSWORD|FILEBOT_SMB_PASSWORD|NETBOOT_WEB_PASSWORD|NETBOOT_SMB_PASSWORD|AUDIOBOOKS_WEB_PASSWORD|AUDIOBOOKS_SMB_PASSWORD)$ ]] && confirm "Apply now so it takes effect?" y; then
                   menu_action stack_apply
               fi ;;
            0|q) return 0 ;;
        esac
    done
}

menu_cert() {
    ensure_config
    printf '\n  %sCertificate%s (%s)\n   1) Refresh now (fetch/re-read, reload if changed)\n   2) Create / show fetch SSH key\n   3) Show certificate\n   4) Set up push receiver (user, key, sudoers)\n   0) Back\n' "$B" "$NC" "${CFG[CERT_MODE]}"
    local ch; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) menu_action cert_refresh ;;
        2) menu_action cert_fetch_key ;;
        4) menu_action cert_push_setup ;;
        3) openssl x509 -in "$DEPLOY_DIR/certs/dashboard.crt" -noout -subject -issuer -enddate -ext subjectAltName 2>&1 | sed 's/^/  /' ;;
    esac
}

# -----------------------------------------------------------------------------
# FULL INSTALL
# -----------------------------------------------------------------------------
full_install() {
    log_step "Full install / reconfigure ($SCRIPT_NAME v$SCRIPT_VERSION)"
    load_config
    preflight
    install_docker
    ensure_docker_group
    [[ -n "$IMPORT_FILE" ]] && import_stage "$IMPORT_FILE"
    config_wizard
    host_prepare
    check_ports            # before any data is written, so a conflict leaves nothing half-done
    [[ -n "$IMPORT_FILE" ]] && import_data
    local apply_rc=0; stack_apply pull || apply_rc=1
    print_summary
    return $apply_rc
}

print_summary() {
    log_step "Done"
    case "$(dash_mode)" in
        full)  log_info "Dashboard:        $(dashboard_url)" ;;
        proxy) log_info "Proxy:            app names under ${CFG[DOMAIN]:-(no domain)}, no landing page" ;;
        none)  log_info "No proxy:         apps on their direct ports" ;;
    esac
    local key title sub up flags fb desc
    while IFS='|' read -r key title sub up flags fb desc; do
        if proxy_on && [[ -n "$(fqdn "$sub")" ]]; then log_info "$(printf '  %-16s %s%s' "$title" "$(endpoint_url "$sub" "")" "${fb:+   (direct: $fb)}")"
        elif [[ -n "$fb" ]]; then log_info "$(printf '  %-16s %s' "$title" "$fb")"; fi
    done < <(all_endpoints)
    app_on netboot && netboot_dhcp_help
    log_info "Manage:           sudo docker-dashboard        (menu)"
    log_info "Update all:       sudo docker-dashboard --update-all"
    [[ "${CFG[CERT_MODE]}" == selfsigned ]] && log_info "Browsers will warn once about the self-signed certificate."
    proxy_on && dns_records
    app_on gvm && log_info "Greenbone: the first feed sync takes a long time. Then set its admin password: sudo docker-dashboard --gvm-password"
    return 0
}

host_now() { ensure_config; host_health ""; }   # report + refresh the page data

gvm_password() {
    require_config; load_secrets
    app_on gvm || die "Greenbone is not enabled."
    log_step "Set the Greenbone admin password (from the vault)"
    compose_app gvm exec -T -u gvmd gvmd gvmd --user=admin --new-password="${SECRETS[GVM_ADMIN_PASSWORD]}" \
        || die "gvmd is not ready yet (first start can take a while); try again later."
    log_ok "Greenbone login: admin / (Secrets menu -> GVM_ADMIN_PASSWORD)"
}

# -----------------------------------------------------------------------------
# UNINSTALL
# -----------------------------------------------------------------------------
uninstall_dashboard() {
    require_config; load_secrets
    log_step "Uninstall docker-dashboard"
    safe_path "$DEPLOY_DIR" || die "Refusing: unsafe dashboard path '$DEPLOY_DIR' in config."
    printf '  This will:\n'
    printf '   - stop and remove the dashboard and every app container this script manages\n'
    printf '   - remove the health/update/certificate timers and delete %s\n' "$DEPLOY_DIR"
    printf '  App data in %s is kept unless you ask below. Other containers are not touched.\n\n' "$STACKS_DIR"
    confirm_typed UNINSTALL || { log_info "Cancelled"; return 0; }
    local a
    for a in "${APPS[@]}"; do app_down "$a" "uninstall"; done
    for a in $(custom_names); do custom_down "$a" "uninstall"; done
    if docker_up && [[ -f "$DEPLOY_DIR/docker-compose.yml" ]]; then run_logged compose_dd down || log_warn "compose down reported errors"; fi
    docker network inspect "$PROXY_NET" >/dev/null 2>&1 && run docker network rm "$PROXY_NET" >/dev/null 2>&1 || true
    CFG[HEALTH_CHECK]=no; CFG[UPDATE_SCHEDULE]=off
    unit_set "$UNIT_HEALTH" no "" ""; unit_set "$UNIT_UPDATE" no "" ""; unit_set "$UNIT_CERT" no "" ""; unit_set_path "$UNIT_CERT" no "" ""
    run rm -rf -- "$DEPLOY_DIR"
    log_ok "Dashboard and app containers removed"
    restore_resolved_stub
    if [[ -d "$STACKS_DIR" ]] && is_tty && confirm "Also DELETE all app data in $STACKS_DIR (Pi-hole, Grafana, Guacamole DB, ...)?" n; then
        safe_path "$STACKS_DIR" || die "Refusing: unsafe apps path '$STACKS_DIR'."
        if confirm_typed DELETE-DATA; then run rm -rf -- "$STACKS_DIR"; log_ok "App data deleted"; else log_info "App data kept"; fi
    else
        log_info "App data kept in $STACKS_DIR"
    fi
    if confirm "Remove settings, encrypted secrets and state ($DD_CONF_DIR, $DD_STATE_DIR)? Keep them to reinstall as-is." n; then
        run rm -rf -- "$DD_CONF_DIR" "$DD_STATE_DIR"
        [[ "$SCRIPT_PATH" != "$DD_INSTALL_BIN" ]] && run rm -f "$DD_INSTALL_BIN"
        log_ok "Settings, secrets and state removed"
    else
        run rm -f "$DD_STATE_DIR/deployed" "$DD_STATE_DIR/cert_applied"
        log_info "Settings kept in $DD_CONF_DIR (reinstall with menu 5 / --apply)"
    fi
    return 0
}

# -----------------------------------------------------------------------------
# LOGS
# -----------------------------------------------------------------------------
menu_logs() {
    printf '\n  %sLogs%s\n  1) List run logs\n  2) Latest update log\n  3) Previous run log\n  4) One container (last 200 lines)\n  5) Timer journal\n  0) Back\n' "$B" "$NC"
    local ch f c; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) ls -1t "$DD_LOG_DIR"/run-*.log 2>/dev/null | head -n "$LOG_KEEP" | sed 's/^/  /' ;;
        2) f=$(ls -1t "$DD_LOG_DIR"/run-update-*.log 2>/dev/null | head -n1)
           if [[ -n "$f" ]]; then ${PAGER:-less} "$f"; else log_info "No update runs logged yet."; fi ;;
        3) f=$(ls -1t "$DD_LOG_DIR"/run-*.log 2>/dev/null | sed -n 2p); [[ -n "$f" ]] && ${PAGER:-less} "$f" ;;
        4) ask c "Container name" "$CONTAINER_NAME"; docker logs --tail 200 "$c" 2>&1 | ${PAGER:-less} ;;
        5) journalctl -u "$UNIT_UPDATE.service" -u "$UNIT_HEALTH.service" -u "$UNIT_CERT.service" -n 200 --no-pager 2>/dev/null | ${PAGER:-less} ;;
    esac
    return 0
}

# -----------------------------------------------------------------------------
# SELF-TEST (no root, no network, no Docker needed)
# -----------------------------------------------------------------------------
self_test() {
    log_step "Self-test ($SCRIPT_NAME v$SCRIPT_VERSION)"
    local pass=0 fail=0 t
    t=$(mktemp -d)
    st() { if eval "$2" >/dev/null 2>&1; then printf '  %s[PASS]%s %s\n' "$G" "$NC" "$1"; pass=$((pass + 1)); else printf '  %s[FAIL]%s %s\n' "$R" "$NC" "$1"; fail=$((fail + 1)); fi; }
    local have_py=0 have_yaml=0
    command -v python3 >/dev/null 2>&1 && have_py=1
    (( have_py )) && python3 -c "import yaml" 2>/dev/null && have_yaml=1
    # a fully populated config for the renderers
    allcfg() { set_default_config; CFG[DOMAIN]=example.net; CFG[HOST_ADDR]=192.168.0.190; DET_IP=10.9.9.9
               local a; for a in "${APPS[@]}"; do CFG[APP_${a^^}]=yes; done; CFG[APP_GVM]=no; CFG[APP_FILEBOT]=no; CFG[APP_NETBOOT]=no; CFG[APP_AUDIOBOOKS]=no; SVC_GROUP=(); SVC_NAME=(); SVC_URL=(); SVC_DESC=()
               SECRETS=([PIHOLE_PASSWORD]=x [GRAFANA_ADMIN_PASSWORD]=y [GUAC_DB_PASSWORD]=z); }

    st "bash syntax"                        'bash -n "$SCRIPT_PATH"'
    st "version is semver"                  '[[ "$SCRIPT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]'
    st "conf quote round-trip"              "[[ \"\$(conf_unquote \"\$(conf_quote \"it's \\\$x\")\")\" == \"it's \\\$x\" ]]"
    st "json_str escapes"                   '[[ "$(json_str "a\"b\\c<d>")" == "\"a\\\"b\\\\c\\u003cd\\u003e\"" ]]'
    st "yaml_str escapes \$ for compose"    '[[ "$(yaml_str "p\$w\"d")" == "\"p\$\$w\\\"d\"" ]]'
    st "kv_pairs parsing"                   '[[ "$(kv_pairs "A=1; B_2=x=y ;bad key=3" | tr "\t\n" ":|")" == "A:1|B_2:x=y|" ]]'
    st "url / field / port validators"      'valid_url "https://h.lan/#/" && ! valid_url ftp://x && valid_field "a b" && ! valid_field "a|b" && valid_port 53 && ! valid_port 0'
    st "ipv4/hostname/domain validators"    'valid_ipv4 192.168.0.190 && ! valid_ipv4 300.1.1.1 && v_domain_opt domain.com && ! v_domain_opt localhost && v_sub grafana && ! v_sub Graf_ana'
    st "fetch source validator"             'v_fetchsrc "root@192.168.0.1:/var/etc/acme/x" && v_fetchsrc "" && ! v_fetchsrc "host:/x" && ! v_fetchsrc "u@h:rel"'
    st "kv validator"                       'v_kv "FTLCONF_dns_listeningMode=all;FTLCONF_x=1" && v_kv "" && ! v_kv "1A=x" && ! v_kv "A=it'"'"'s"'
    st "safe_path guards"                   '! safe_path / && ! safe_path /opt && ! safe_path /home/u && safe_path /opt/stacks'
    printf '# c\nServices | Grafana | http://h:3030/ | Dashboards\n\nTools|Portainer|https://h:9443/|\nbad line\n' >"$t/s.conf"
    st "custom links file parse"            '( SERVICES_FILE="$t/s.conf"; load_services 2>/dev/null; [[ ${#SVC_NAME[@]} == 2 && "${SVC_GROUP[1]}" == Tools ]] )'
    st "app endpoints use subdomains"       '( allcfg; [[ "$(all_endpoints | cut -d"|" -f1 | xargs)" == "pihole portainer grafana prometheus guacamole meshcentral" ]] )'
    st "empty endpoint fields stay in place" '( allcfg; IFS="|" read -r k t s u f fb d < <(app_endpoints monitoring | sed -n 2p); [[ "$k" == prometheus && -z "$f" && "$fb" == http://192.168.0.190:9090/ && "$d" == Metrics* ]] )'
    st "endpoint url: domain vs fallback"   '( allcfg; [[ "$(endpoint_url grafana http://x:3030/)" == https://grafana.example.net/ ]] && CFG[DOMAIN]="" && [[ "$(endpoint_url grafana http://x:3030/)" == http://x:3030/ ]] )'
    st "https port kept in links"           '( allcfg; CFG[HTTPS_PORT]=8444; [[ "$(dashboard_url)" == https://dashboard.example.net:8444/ ]] )'
    st "nginx: one server per endpoint"     '( allcfg; c=$(render_nginx); [[ $(grep -c "server_name .*\.example\.net;" <<<"$c") == 6 ]] )'
    st "updates: same content, new ID = current" '( docker() { case "$*" in *"{{.Id}} t") echo sha256:new ;; *"RootFS"*" sha256:old") echo L1 ;; *"RootFS"*" t") echo L1 ;; esac; }; ! image_differs sha256:old t )'
    st "updates: new content = update"      '( docker() { case "$*" in *"{{.Id}} t") echo sha256:new ;; *"RootFS"*" sha256:old") echo L1 ;; *"RootFS"*" t") echo L2 ;; esac; }; image_differs sha256:old t )'
    st "updates: old image gone = update"   '( docker() { case "$*" in *"{{.Id}} t") echo sha256:new ;; *"RootFS"*" t") echo L2 ;; *) return 1 ;; esac; }; image_differs sha256:old t )'
    st "updates: old gone, tag older = current" '( docker() { case "$*" in *"{{.Id}} t") echo sha256:new ;; *"{{.Created}} c") echo 2026-10-30T03:18:06Z ;; *"{{.Created}} t") echo 2026-10-30T03:17:57Z ;; *) return 1 ;; esac; }; ! image_differs sha256:old t c )'
    st "updates: old gone, tag newer = update"  '( docker() { case "$*" in *"{{.Id}} t") echo sha256:new ;; *"{{.Created}} c") echo 2026-10-30T03:18:06Z ;; *"{{.Created}} t") echo 2026-11-01T10:00:00Z ;; *) return 1 ;; esac; }; image_differs sha256:old t c )'
    st "updates: same ID = current"         '( docker() { case "$*" in *"{{.Id}} t") echo sha256:old ;; esac; }; ! image_differs sha256:old t )'
    st "site: url check"                    'site_url_ok https://192.168.0.253/ && site_url_ok http://nas.lan:5000 && ! site_url_ok https://h/admin && ! site_url_ok ftp://h/ && [[ $(url_hostport https://h.lan:8443/) == h.lan:8443 ]]'
    st "site: nginx block"                  '( allcfg; STACKS_DIR="$t/stacks1"; site_defaults fw https://192.168.0.253/ Firewall; mkdir -p "$(custom_dir fw)"; custom_save fw; c=$(render_nginx | sed -n "/server_name fw.example.net/,/^}/p"); [[ "$c" == *"set \$upstream https://192.168.0.253;"* && "$c" == *"proxy_redirect https://192.168.0.253/ /;"* && "$c" == *"proxy_ssl_verify off"* && "$c" == *"proxy_set_header Host \$host;"* ]] )'
    st "site: upstream host header"         '( allcfg; STACKS_DIR="$t/stacks2"; site_defaults nas http://nas.lan:5000/; CA[HOST_HEADER]=upstream; mkdir -p "$(custom_dir nas)"; custom_save nas; c=$(render_nginx | sed -n "/server_name nas.example.net/,/^}/p"); [[ "$c" == *"proxy_set_header Host nas.lan:5000;"* && "$c" != *"proxy_set_header Host \$host;"* ]] )'
    st "site: validates without docker"     '( allcfg; STACKS_DIR="$t/stacks3"; docker_up() { false; }; site_defaults fw2 https://10.0.0.1/; mkdir -p "$(custom_dir fw2)"; custom_save fw2; custom_validate fw2 && custom_on fw2 && CA[UPSTREAM_URL]=https://10.0.0.1/x && custom_save fw2 && ! custom_validate fw2 )'
    st "health: url host/port parsing"      '[[ "$(url_host_port https://nas.lan/x)" == "nas.lan 443" && "$(url_host_port http://h:8080/)" == "h 8080" && "$(url_host_port http://u:p@h/)" == "h 80" && "$(url_host_port http://10.0.0.1:81)" == "10.0.0.1 81" ]] && ! url_host_port ftp://h/'
    st "health: names via Pi-hole first"    '( HC_DNS=127.0.0.1:53; dig() { printf "alias.lan.\n10.9.8.7\n"; }; curl() { printf "%s\n" "$@" >"$t/curlargs"; printf "200\t0.01"; }; probe_url http://nas.lan:5000/ >/dev/null; grep -qx "nas.lan:5000:10.9.8.7" "$t/curlargs" )'
    st "health: host DNS when Pi-hole has none" '( HC_DNS=127.0.0.1:53; dig() { :; }; curl() { printf "%s\n" "$@" >"$t/curlargs2"; printf "200\t0.01"; }; probe_url http://nas.lan/ >/dev/null; ! grep -q -- --resolve "$t/curlargs2" )'
    st "health: IPs not looked up"          '( HC_DNS=127.0.0.1:53; dig() { echo 1.2.3.4; }; curl() { printf "%s\n" "$@" >"$t/curlargs3"; printf "200\t0.01"; }; probe_url http://10.0.0.5/ >/dev/null; ! grep -q -- --resolve "$t/curlargs3" )'
    st "filebot: mounts parsed"             '( set_default_config; CFG[FILEBOT_MOUNTS]="storage=//nas.lan/media; output=/srv/sorted;/media/tv=//10.0.0.5/tv/shows"; m=$(filebot_mounts); [[ "$m" == "/storage	smb	//nas.lan/media	smb_storage"*"/output	bind	/srv/sorted	"*"/media/tv	smb	//10.0.0.5/tv/shows	smb_media_tv" ]] )'
    st "filebot: bad mounts refused"        'set_default_config; ! v_fbmounts "music=//nas/m" && ! v_fbmounts "storage=nas/m" && ! v_fbmounts "storage=//nas" && ! v_fbmounts "storage=/a;storage=/b" && v_fbmounts "storage=./storage" && v_fbmounts "watch=//10.0.0.5/in;output=//10.0.0.5/out"'
    st "filebot: cifs options"              '( set_default_config; CFG[FILEBOT_SMB_USER]=user; CFG[FILEBOT_SMB_DOMAIN]=HOME; o=$(filebot_cifs_opts //10.0.0.5/media); [[ "$o" == "addr=10.0.0.5,username=user,password=\${FILEBOT_SMB_PASSWORD},domain=HOME,vers=3.0,uid=1000,gid=1000,file_mode=0664,dir_mode=0775,iocharset=utf8" ]] && CFG[FILEBOT_SMB_USER]="" && [[ "$(filebot_cifs_opts //10.0.0.5/m)" == addr=10.0.0.5,guest,* ]] )'
    st "filebot: compose (SMB + local)"     '( allcfg; CFG[APP_FILEBOT]=yes; CFG[FILEBOT_VARIANT]=jlesage; CFG[FILEBOT_SMB_USER]=user; CFG[FILEBOT_MOUNTS]="storage=//10.0.0.5/media;output=./out"; CFG[FILEBOT_WEB_PORT]=5800; c=$(render_app_filebot); [[ "$c" == *"- \"smb_storage:/storage\""* && "$c" == *"- \"./out:/output\""* && "$c" == *"type: cifs"* && "$c" == *",password=\${FILEBOT_SMB_PASSWORD},"* && "$c" != *"\$\${FILEBOT_SMB"* && "$c" == *"device: \"//10.0.0.5/media\""* && "$c" == *"WEB_AUTHENTICATION_PASSWORD: \"\${FILEBOT_WEB_PASSWORD:?err}\""* && "$c" == *"\"5800:5800\""* && "$c" == *"hostname: \"filebot.example.net\""* ]] )'
    st "filebot: jlesage proxied over TLS"  '( allcfg; CFG[APP_FILEBOT]=yes; CFG[FILEBOT_VARIANT]=jlesage; c=$(render_nginx | sed -n "/server_name filebot.example.net/,/^}/p"); [[ "$c" == *"set \$upstream https://filebot:5800;"* && "$c" == *"proxy_ssl_verify off"* && "$c" == *"Upgrade"* ]] )'
    st "filebot: xpra is the default"       '( allcfg; CFG[APP_FILEBOT]=yes; CFG[FILEBOT_MOUNTS]="volume1=//10.0.0.5/media"; CFG[FILEBOT_SMB_USER]=u; c=$(render_app_filebot); [[ "$c" == *"image: \"rednoah/filebot:xpra\""* && "$c" == *"XPRA_AUTH: \"password:value=\${FILEBOT_WEB_PASSWORD:?err}\""* && "$c" == *"PUID: \"1000\""* && "$c" == *"- \"./data:/data\""* && "$c" == *"- \"smb_volume1:/volume1\""* ]] && n=$(render_nginx | sed -n "/server_name filebot.example.net/,/^}/p") && [[ "$n" == *"set \$upstream http://filebot:5454;"* && "$n" != *proxy_ssl_verify* ]] )'
    st "filebot: node variant"              '( allcfg; CFG[APP_FILEBOT]=yes; CFG[FILEBOT_VARIANT]=node; CFG[FILEBOT_WEB_PORT]=5452; c=$(render_app_filebot); [[ "$c" == *"rednoah/filebot:node"* && "$c" == *"FILEBOT_NODE_AUTH_PASS: \"\${FILEBOT_WEB_PASSWORD:?err}\""* && "$c" == *"\"5452:5452\""* ]] && n=$(render_nginx | sed -n "/server_name filebot.example.net/,/^}/p") && [[ "$n" == *"return 302 /filebot/"* ]] )'
    st "filebot: image follows variant"     '( set_default_config; [[ $(filebot_image) == rednoah/filebot:xpra ]] && CFG[FILEBOT_IMAGE]=jlesage/filebot:latest && [[ $(filebot_image) == rednoah/filebot:xpra ]] && CFG[FILEBOT_IMAGE]=rednoah/filebot:5.1 && [[ $(filebot_image) == rednoah/filebot:5.1 ]] )'
    st "filebot: v2.10 defaults migrate"    '( d=$(mktemp -d); CONF_FILE="$d/c"; printf "%s\n" "FILEBOT_MOUNTS='"'"'storage=./storage'"'"'" "FILEBOT_EXTRA_ENV='"'"'KEEP_APP_RUNNING=1;AMC_ENABLED=0'"'"'" >"$CONF_FILE"; load_config; [[ "${CFG[FILEBOT_MOUNTS]}" == volume1=./media && -z "${CFG[FILEBOT_EXTRA_ENV]}" ]] )'
    st "filebot: share names with spaces"   '( set_default_config; v_fbmounts "volume1=//nas/My Media/TV Shows" && CFG[FILEBOT_MOUNTS]="volume1=//nas/My Media" && [[ "$(filebot_mounts | cut -f3)" == "//nas/My Media" ]] && ! v_fbmounts "/my dir=//nas/m" && ! v_fbmounts "volume1=//nas/a,b" )'
    st "filebot: default ./media gives way" '( set_default_config; [[ $(fb_next_free) == volume1 ]] && fb_mount_set volume1 //nas/m && [[ "${CFG[FILEBOT_MOUNTS]}" == "volume1=//nas/m" && $(fb_next_free) == /volume2 ]] )'
    st "filebot: share list editing"        '( set_default_config; fb_mount_set volume1 //nas/media; [[ "${CFG[FILEBOT_MOUNTS]}" == "volume1=//nas/media" ]] && [[ $(fb_next_free) == /volume2 ]] && fb_mount_set /volume2 /srv/x && fb_mount_set volume1 //nas/tv && [[ "${CFG[FILEBOT_MOUNTS]}" == "/volume2=/srv/x;volume1=//nas/tv" ]] && fb_mount_del 1 && [[ "${CFG[FILEBOT_MOUNTS]}" == "volume1=//nas/tv" ]] )'
    st "filebot: add-share CLI"             '( set_default_config; CONF_FILE="$t/fbconf"; DRY_RUN=0; save_config() { :; }; require_config() { :; }; filebot_add_share_cli "volume1=//10.0.0.5/media/tv" >/dev/null && [[ "${CFG[FILEBOT_MOUNTS]}" == "volume1=//10.0.0.5/media/tv" ]] && ! ( filebot_add_share_cli "volume1=nas/x" ) 2>/dev/null )'
    st "filebot: smb comma escaping"        '( SECRETS=([FILEBOT_SMB_PASSWORD]="a,b,,c" [NETBOOT_SMB_PASSWORD]="x,y"); app_dir() { echo "$t"; }; docker() { printf "%s" "$FILEBOT_SMB_PASSWORD"; }; [[ "$(compose_app filebot x)" == "a,,b,,,,c" ]] )'
    st "filebot: smb validators"            'v_smbvers 3.1.1 && v_smbvers "" && ! v_smbvers 4 && v_smbopts "noserverino,cache=none" && ! v_smbopts "password=x" && ! v_smbopts "a b" && v_smbuser "DOMAIN user" && ! v_smbuser "a,b"'
    st "compose progress flag"              '( docker() { printf "%s " "$@"; }; DC_PROGRESS=""; [[ "$(dcompose pull)" == "compose pull " ]] && DC_PROGRESS=plain && [[ "$(dcompose pull)" == "compose --progress plain pull " ]] )'
    st "mode proxy: no landing page"        '( allcfg; CFG[DASH_MODE]=proxy; c=$(render_nginx); d=$(sed -n "/listen 443 ssl default_server/,/^}/p" <<<"$c"); [[ "$d" == *"return 404"* && "$d" != *"index index.html"* && "$c" == *"server_name grafana.example.net;"* ]] )'
    st "mode none: direct links, no ports"  '( allcfg; CFG[DASH_MODE]=none; [[ "$(health_targets | head -1)" == "http://192.168.0.190:8081/admin/	" ]] && STACKS_DIR="$t/none"; [[ "$(ports_wanted)" != *"dashboard HTTP"* ]] && CFG[DASH_MODE]=full && [[ "$(ports_wanted)" == *"dashboard HTTPS"* ]] )'
    st "netboot: compose"                   '( allcfg; CFG[APP_NETBOOT]=yes; CFG[NETBOOT_SMB_USER]=user; CFG[NETBOOT_MOUNTS]="assets=//10.0.0.5/isos"; c=$(render_app_netboot); [[ "$c" == *"image: \"ghcr.io/netbootxyz/netbootxyz:latest\""* && "$c" == *"\"69:69/udp\""* && "$c" == *"\"8080:80\""* && "$c" != *":3000\""* && "$c" == *"TFTPD_OPTS: \"--tftp-single-port\""* && "$c" == *"- \"smb_assets:/assets\""* && "$c" == *"password=\${NETBOOT_SMB_PASSWORD},"* && "$c" == *"- \"./config:/config\""* ]] )'
    st "netboot: proxy login"               '( allcfg; CFG[APP_NETBOOT]=yes; n=$(render_nginx | sed -n "/server_name netboot.example.net/,/^}/p"); [[ "$n" == *"auth_basic_user_file /etc/nginx/conf.d/netboot.htpasswd;"* && "$n" == *"set \$upstream http://netboot:3000;"* ]] && CFG[NETBOOT_ACCESS]=proxy && [[ "$(render_nginx | sed -n "/server_name netboot.example.net/,/^}/p")" != *auth_basic* ]] )'
    st "netboot: direct access"             '( allcfg; CFG[APP_NETBOOT]=yes; CFG[NETBOOT_ACCESS]=direct; [[ "$(render_app_netboot)" == *"\"3001:3000\""* && "$(render_nginx)" != *netboot.example.net* && "$(app_endpoints netboot | cut -d"|" -f6)" == http://192.168.0.190:3001/ ]] && CFG[NETBOOT_ACCESS]=proxy-auth && CFG[DASH_MODE]=none && [[ $(netboot_access) == direct ]] )'
    st "netboot: direct port avoids MeshCentral" '( allcfg; CFG[APP_NETBOOT]=yes; CFG[NETBOOT_ACCESS]=direct; [[ $(netboot_web_port) == 3001 ]] && CFG[APP_MESHCENTRAL]=no && [[ $(netboot_web_port) == 3000 ]] )'
    st "no domain: netboot/FileBot direct"  '( allcfg; CFG[DOMAIN]=""; CFG[APP_NETBOOT]=yes; CFG[APP_FILEBOT]=yes; CFG[APP_MESHCENTRAL]=no; [[ $(netboot_access) == direct && "$(app_endpoints netboot | cut -d"|" -f6)" == http://192.168.0.190:3000/ && "$(app_endpoints filebot | cut -d"|" -f6)" == http://192.168.0.190:5454/ && "$(render_app_filebot)" == *"\"5454:5454\""* ]] && CFG[DOMAIN]=example.net && [[ -z "$(filebot_web_port)" && $(netboot_access) == proxy-auth ]] )'
    st "netboot: htpasswd line"             '( allcfg; SECRETS[NETBOOT_WEB_PASSWORD]=s3cret; l=$(netboot_htpasswd_line); [[ "$l" == "admin:\$apr1\$"* ]] )'
    st "netboot: shares like FileBot"       '( set_default_config; [[ $(share_next_free netboot) == assets ]] && share_mount_set netboot assets "//nas/ISO Store" && [[ "${CFG[NETBOOT_MOUNTS]}" == "assets=//nas/ISO Store" && $(share_next_free netboot) == /assets/share2 ]] && v_nbmounts "assets=//nas/isos;/assets/win=//nas2/w" && ! v_nbmounts "volume1=//nas/x" )'
    st "shares: table complete per app"     '( for a in "${SHARE_APPS[@]}"; do [[ -n "$(share_first "$a")" && -n "$(share_placeholder "$a")" && -n "$(share_title "$a")" && -n "${SHARE_NEXT[$a]}" && -n "${SHARE_CONTAINER[$a]}" ]] && in_list "$a" "${APPS[@]}" && in_list "$(share_pfx "$a")_SMB_PASSWORD" "${SECRET_KEYS[@]}" && in_list "$(share_pfx "$a")_MOUNTS" "${CONF_KEYS[@]}" || exit 1; done )'
    st "audiobooks: mounts parsed"          '( set_default_config; [[ "$(share_mounts audiobooks)" == "/library	bind	./library	" ]] && CFG[AUDIOBOOKS_MOUNTS]="library=//nas.lan/Audio Books;/library2=/srv/audio"; m=$(share_mounts audiobooks); [[ "$m" == "/library	smb	//nas.lan/Audio Books	smb_library"*"/library2	bind	/srv/audio	" ]] && ! v_shares audiobooks "music=//nas/m" && ! v_shares audiobooks "library=nas/m" && [[ $(share_next_free audiobooks) == /library3 ]] )'
    st "audiobooks: default folder gives way" '( set_default_config; [[ $(share_next_free audiobooks) == library ]] && share_mount_set audiobooks library //nas/books && [[ "${CFG[AUDIOBOOKS_MOUNTS]}" == "library=//nas/books" && $(share_next_free audiobooks) == /library2 ]] )'
    st "audiobooks: cifs options"           '( set_default_config; CFG[AUDIOBOOKS_SMB_USER]=user; CFG[AUDIOBOOKS_UID]=1026; CFG[AUDIOBOOKS_GID]=100; o=$(share_cifs_opts audiobooks //10.0.0.5/books); [[ "$o" == "addr=10.0.0.5,username=user,password=\${AUDIOBOOKS_SMB_PASSWORD},vers=3.0,uid=1026,gid=100,file_mode=0664,dir_mode=0775,iocharset=utf8" ]] && CFG[AUDIOBOOKS_SMB_USER]="" && [[ "$(share_cifs_opts audiobooks //10.0.0.5/b)" == addr=10.0.0.5,guest,* ]] )'
    st "audiobooks: compose (SMB + local)"  '( allcfg; STACKS_DIR="$t/ab1"; CFG[APP_AUDIOBOOKS]=yes; CFG[AUDIOBOOKS_SMB_USER]=user; CFG[AUDIOBOOKS_MOUNTS]="library=//10.0.0.5/books;/library2=./more"; c=$(render_app_audiobooks); [[ "$c" == *"build: ./build"* && "$c" == *"image: \"dd-audiobooks:latest\""* && "$c" == *"user: \"1000:1000\""* && "$c" == *"ABT_WEB_PASSWORD: \"\${AUDIOBOOKS_WEB_PASSWORD:?err}\""* && "$c" == *"ABT_LIBRARY_ROOTS: \"/library:/library2\""* && "$c" == *"ABT_CONFIG_DIR: \"/config\""* && "$c" == *"- \"./config:/config\""* && "$c" == *"- \"smb_library:/library\""* && "$c" == *"- \"./more:/library2\""* && "$c" == *"type: cifs"* && "$c" == *",password=\${AUDIOBOOKS_SMB_PASSWORD},"* && "$c" != *"\$\${AUDIOBOOKS"* && "$c" == *"device: \"//10.0.0.5/books\""* && "$c" != *SYS_ADMIN* && "$c" != *privileged* && "$c" != *"ports:"* && "$c" == *"hostname: \"audiobooks.example.net\""* ]] )'
    st "audiobooks: no domain -> direct 8585" '( allcfg; CFG[DOMAIN]=""; CFG[APP_AUDIOBOOKS]=yes; CFG[APP_MESHCENTRAL]=no; [[ $(audiobooks_web_port) == 8585 && "$(app_endpoints audiobooks | cut -d"|" -f6)" == http://192.168.0.190:8585/ && "$(render_app_audiobooks)" == *"\"8585:8585\""* && "$(app_host_ports audiobooks)" == "8585/tcp	Audiobooks web" ]] && CFG[DOMAIN]=example.net && [[ -z "$(audiobooks_web_port)" ]] && CFG[AUDIOBOOKS_WEB_PORT]=9585 && [[ "$(render_app_audiobooks)" == *"\"9585:8585\""* ]] )'
    st "audiobooks: nginx upstream"         '( allcfg; CFG[APP_AUDIOBOOKS]=yes; c=$(render_nginx | sed -n "/server_name audiobooks.example.net/,/^}/p"); [[ "$c" == *"set \$upstream http://audiobooks:8585;"* && "$c" == *"X-Forwarded-Proto https"* ]] )'
    st "audiobooks: smb comma escaping"     '( SECRETS=([AUDIOBOOKS_SMB_PASSWORD]="p,q"); app_dir() { echo "$t"; }; docker() { printf "%s" "$AUDIOBOOKS_SMB_PASSWORD"; }; [[ "$(compose_app audiobooks x)" == "p,,q" ]] )'
    printf '#!/usr/bin/env python3\n__version__ = "2.0.0"\ndef do_serve(a, c):\n    pass\n' >"$t/abt.py"; printf '#!/bin/sh\necho hi\n' >"$t/notabt.py"; printf '#!/usr/bin/env python3\n__version__ = "1.49.1"\n' >"$t/old.py"
    st "audiobooks: pinned source + local file" '( set_default_config; DRY_RUN=0; STACKS_DIR="$t/ab2"; d="$t/ab2/audiobooks/build"; mkdir -p "$d"; [[ $(audiobooks_ref) == "$AUDIOBOOKS_REF_DEFAULT" && "$AUDIOBOOKS_REF_DEFAULT" =~ ^[0-9a-f]{40}$ ]] && ! DD_AUDIOBOOKS_URL="file://$t/missing" audiobooks_fetch "$d" 2>/dev/null && CFG[AUDIOBOOKS_REF]=abc1234 && DD_AUDIOBOOKS_URL="file://$t/abt.py" audiobooks_fetch "$d" && [[ "$(cat "$d/.source")" == ref:abc1234 ]] && i1=$(audiobooks_image) && [[ "$i1" == dd-audiobooks:????????????  ]] && DD_AUDIOBOOKS_URL="file://$t/missing" audiobooks_fetch "$d" && echo "# changed" >>"$t/abt.py" && CFG[AUDIOBOOKS_SOURCE]="$t/abt.py" && audiobooks_fetch "$d" && [[ "$(audiobooks_image)" != "$i1" ]] && CFG[AUDIOBOOKS_SOURCE]="$t/notabt.py" && ! audiobooks_fetch "$d" 2>/dev/null && CFG[AUDIOBOOKS_SOURCE]="$t/old.py" && ! audiobooks_fetch "$d" 2>/dev/null )'
    st "audiobooks: new ref downloads again" '( set_default_config; DRY_RUN=0; d="$t/ab3"; mkdir -p "$d"; CFG[AUDIOBOOKS_REF]=aaa1111; DD_AUDIOBOOKS_URL="file://$t/abt.py" audiobooks_fetch "$d" && CFG[AUDIOBOOKS_REF]=bbb2222 && ! DD_AUDIOBOOKS_URL="file://$t/notabt.py" audiobooks_fetch "$d" 2>/dev/null && [[ "$(cat "$d/.source")" == ref:aaa1111 ]] )'
    st "audiobooks: dockerfile"             '( d=$(audiobooks_dockerfile); [[ "$d" == *"FROM python:3.12-slim"* && "$d" == *"apt-get install -y --no-install-recommends ffmpeg"* && "$d" == *"pip install --no-cache-dir mutagen certifi rapidfuzz PyYAML Pillow"* && "$d" == *"ABT_CONFIG_DIR=/config"* && "$d" == *"CMD [\"serve\"]"* ]] )'
    st "no password: filebot xpra"          '( allcfg; CFG[APP_FILEBOT]=yes; CFG[FILEBOT_MOUNTS]="volume1=./m"; CFG[FILEBOT_NO_PASSWORD]=yes; c=$(render_app_filebot); [[ "$c" == *"XPRA_AUTH: \"none\""* && "$c" != *FILEBOT_WEB_PASSWORD* ]] )'
    st "no password: filebot node + jlesage" '( allcfg; CFG[APP_FILEBOT]=yes; CFG[FILEBOT_MOUNTS]="volume1=./m"; CFG[FILEBOT_NO_PASSWORD]=yes; CFG[FILEBOT_VARIANT]=node; c=$(render_app_filebot); [[ "$c" != *FILEBOT_NODE_AUTH* && "$c" != *FILEBOT_WEB_PASSWORD* ]] && CFG[FILEBOT_VARIANT]=jlesage && c=$(render_app_filebot) && [[ "$c" == *"WEB_AUTHENTICATION: \"0\""* && "$c" != *WEB_AUTHENTICATION_PASSWORD* && "$c" != *FILEBOT_WEB_PASSWORD* ]] && CFG[FILEBOT_EXTRA_ENV]="WEB_AUTHENTICATION=1" && [[ "$(render_app_filebot)" != *"WEB_AUTHENTICATION: \"1\""* ]] )'
    st "no password: filebot default keeps login" '( allcfg; CFG[APP_FILEBOT]=yes; CFG[FILEBOT_MOUNTS]="volume1=./m"; [[ "$(render_app_filebot)" == *"XPRA_AUTH: \"password:value=\${FILEBOT_WEB_PASSWORD:?err}\""* ]] )'
    st "no password: audiobooks"            '( allcfg; STACKS_DIR="$t/ab4"; CFG[APP_AUDIOBOOKS]=yes; CFG[AUDIOBOOKS_NO_PASSWORD]=yes; c=$(render_app_audiobooks); [[ "$c" == *"ABT_WEB_AUTH: \"off\""* && "$c" != *AUDIOBOOKS_WEB_PASSWORD* ]] && CFG[AUDIOBOOKS_NO_PASSWORD]=no && [[ "$(render_app_audiobooks)" == *"ABT_WEB_PASSWORD: \"\${AUDIOBOOKS_WEB_PASSWORD:?err}\""* ]] )'
    st "no password: audiobooks needs 2.3.0" '( set_default_config; CFG[AUDIOBOOKS_NO_PASSWORD]=yes; printf "__version__ = \"2.2.0\"\n" >"$t/v22.py"; printf "__version__ = \"2.3.0\"\n" >"$t/v23.py"; printf "__version__ = \"2.10.1\"\n" >"$t/v210.py"; ! audiobooks_auth_check "$t/v22.py" 2>/dev/null && audiobooks_auth_check "$t/v23.py" && audiobooks_auth_check "$t/v210.py" && CFG[AUDIOBOOKS_NO_PASSWORD]=no && audiobooks_auth_check "$t/v22.py" )'
    st "no password: vault + secret handling" '( set_default_config; CONF_FILE="$t/np.conf"; save_config() { :; }; save_secrets() { :; }; load_secrets() { :; }; SECRETS=(); CFG[AUDIOBOOKS_NO_PASSWORD]=yes; CFG[APP_AUDIOBOOKS]=yes; CFG[APP_FILEBOT]=yes; CFG[FILEBOT_NO_PASSWORD]=yes; ensure_app_secrets >/dev/null; [[ -z "${SECRETS[AUDIOBOOKS_WEB_PASSWORD]:-}" && -z "${SECRETS[FILEBOT_WEB_PASSWORD]:-}" && "$(secret_state FILEBOT_WEB_PASSWORD)" == none* ]] && CFG[FILEBOT_NO_PASSWORD]=no && secret_change FILEBOT_WEB_PASSWORD - >/dev/null && [[ "${CFG[FILEBOT_NO_PASSWORD]}" == yes ]] && secret_change AUDIOBOOKS_WEB_PASSWORD abc >/dev/null && [[ "${CFG[AUDIOBOOKS_NO_PASSWORD]}" == no && "${SECRETS[AUDIOBOOKS_WEB_PASSWORD]}" == abc ]] && ! ( secret_change GRAFANA_ADMIN_PASSWORD - ) 2>/dev/null )'
    st "urls: every app, proxy + direct"   '( allcfg; CONFIG_LOADED=1; detect_network() { :; }; load_services() { :; }; CFG[APP_NETBOOT]=yes; STACKS_DIR="$t/u"; ss() { :; }; o=$(show_urls 2>&1); [[ "$o" == *"https://netboot.example.net/   (login)"* && "$o" == *"69/udp"*"netboot.xyz TFTP"* && "$o" == *"8080/tcp"*"netboot.xyz assets"* && "$o" == *"direct   http://192.168.0.190:8081/admin/"* ]] )'
    st "nginx: pihole card clicks pass"     '( allcfg; c=$(render_nginx); p=$(sed -n "/server_name pihole/,/^}/p" <<<"$c"); g=$(sed -n "/server_name grafana/,/^}/p" <<<"$c"); [[ "$c" == *"map \"\$request_method:\$http_sec_fetch_site\" \$dd_fetch_site"* && "$p" == *"Sec-Fetch-Site \$dd_fetch_site"* && "$g" != *Sec-Fetch-Site* ]] )'
    st "nginx: pihole / -> /admin/"         '( allcfg; c=$(render_nginx | sed -n "/server_name pihole/,/^}/p"); [[ "$c" == *"location = / { return 302 /admin/; }"* ]] )'
    st "nginx: tls upstream + websockets"   '( allcfg; c=$(render_nginx | sed -n "/server_name portainer/,/^}/p"); [[ "$c" == *"proxy_ssl_verify off"* && "$c" == *"Connection \$connection_upgrade"* && "$c" == *"client_max_body_size 0"* ]] )'
    st "nginx: guacamole legacy port"       '( allcfg; c=$(render_nginx); [[ "$c" == *"listen 8443 ssl;"* ]] && CFG[GUACAMOLE_TLS_PORT]=""; c=$(render_nginx); [[ "$c" != *"listen 8443"* ]] )'
    st "nginx: resolver for docker DNS"     '( allcfg; c=$(render_nginx); [[ "$c" == *"resolver 127.0.0.11"* ]] )'
    st "nginx: braces balanced"             '( allcfg; CFG[FILES_DIR]=/x; c=$(render_nginx); [[ $(tr -cd "{" <<<"$c" | wc -c) == $(tr -cd "}" <<<"$c" | wc -c) ]] )'
    st "nginx: no domain -> no app servers" '( allcfg; CFG[DOMAIN]=""; [[ $(render_nginx | grep -c "server_name .*\.") == 0 ]] )'
    st "nginx: files on https + http"       '( allcfg; CFG[FILES_DIR]=/srv/web; c=$(render_nginx); [[ $(grep -c "location /files/ {" <<<"$c") == 2 ]] )'
    st "dashboard compose maps 8443"        '( allcfg; c=$(render_compose); [[ "$c" == *"\"8443:8443\""* && "$c" == *"external: true"* ]] && CFG[APP_GUACAMOLE]=no && [[ "$(render_compose)" != *8443* ]] )'
    st "pihole: hostname + host IP reply"   '( allcfg; o=$(render_app_pihole); [[ "$o" == *"hostname: \"pihole.example.net\""* && "$o" == *"FTLCONF_dns_reply_host_force4: \"true\""* && "$o" == *"FTLCONF_dns_reply_host_IPv4: \"192.168.0.190\""* ]] && CFG[DOMAIN]="" && [[ "$(render_app_pihole)" == *"hostname: \"pihole\""* ]] )'
    st "pihole: dnsmasq lines default"      '( allcfg; o=$(render_app_pihole); [[ "$o" == *"FTLCONF_misc_dnsmasq_lines: \"dns-forward-max=5096;min-cache-ttl=300\""* ]] && CFG[PIHOLE_DNSMASQ_LINES]="" && [[ "$(render_app_pihole)" != *dnsmasq_lines* ]] )'
    st "pihole: hand-set env wins"          '( allcfg; CFG[PIHOLE_EXTRA_ENV]="FTLCONF_dns_reply_host_IPv4=10.1.1.1;FTLCONF_misc_dnsmasq_lines=x"; o=$(render_app_pihole); [[ $(grep -c dns_reply_host_IPv4 <<<"$o") == 1 && $(grep -c dnsmasq_lines <<<"$o") == 1 && "$o" == *10.1.1.1* ]] )'
    st "pihole: dnsmasq lines validator"    'v_dnsmasq "dns-forward-max=5096;min-cache-ttl=300" && v_dnsmasq "" && ! v_dnsmasq "a;;b" && ! v_dnsmasq "x\"y"'
    st "pihole: explicit no password"       '( allcfg; CFG[PIHOLE_NO_PASSWORD]=yes; o=$(render_app_pihole); [[ "$o" == *"FTLCONF_webserver_api_password: '"''"'"* && "$o" != *PIHOLE_PASSWORD* ]] )'
    st "pihole: no password sets web domain" '( allcfg; CFG[PIHOLE_NO_PASSWORD]=yes; o=$(render_app_pihole); [[ "$o" == *"FTLCONF_webserver_domain: \"pihole.example.net\""* ]] && CFG[PIHOLE_EXTRA_ENV]="FTLCONF_webserver_domain=x.lan" && o=$(render_app_pihole) && [[ $(grep -c webserver_domain <<<"$o") == 1 && "$o" == *x.lan* ]] && CFG[PIHOLE_NO_PASSWORD]=no && [[ "$(CFG[PIHOLE_EXTRA_ENV]=; render_app_pihole)" != *webserver_domain* ]] )'
    st "change-ip: whole addresses only"    '[[ "$(printf "%s\n" "a|b|http://10.0.0.19:8080/|x 10.0.0.190 10.0.0.19" | ip_replace 10.0.0.19 10.0.0.5)" == "a|b|http://10.0.0.5:8080/|x 10.0.0.190 10.0.0.5" ]]'
    st "change-ip: adjacent matches"        '[[ "$(echo "10.1.1.1,10.1.1.1" | ip_replace 10.1.1.1 10.2.2.2)" == "10.2.2.2,10.2.2.2" ]]'
    st "pihole: password only if managed"   '( allcfg; [[ "$(render_app_pihole)" == *PIHOLE_PASSWORD* ]] && unset "SECRETS[PIHOLE_PASSWORD]" && [[ "$(render_app_pihole)" != *PIHOLE_PASSWORD* ]] )'
    st "pihole: extra env + no web port"    '( allcfg; CFG[PIHOLE_WEB_PORT]=""; c=$(render_app_pihole); [[ "$c" == *"FTLCONF_dns_listeningMode: \"all\""* && "$c" != *":80/tcp"* && "$c" == *"\"53:53/udp\""* ]] )'
    st "monitoring: blank port unpublished" '( allcfg; CFG[NODEEXP_PORT]=""; c=$(render_app_monitoring); [[ "$c" != *"9100\""* && "$c" == *"\"3030:3000\""* && "$c" == *"GF_SERVER_ROOT_URL: \"https://grafana.example.net/\""* ]] )'
    st "speedtest health check uses IPv4"   '( allcfg; c=$(render_app_monitoring | sed -n "/^  speedtest:/,/^  [a-z]*:$/p"); [[ "$c" == *"http://127.0.0.1:9798/"* && "$c" != *localhost* ]] )'
    st "guacamole: 1.6 env + secret ref"    '( allcfg; c=$(render_app_guacamole); [[ "$c" == *POSTGRESQL_USERNAME* && "$c" == *"\${GUAC_DB_PASSWORD:?err}"* && "$c" == *"WEBAPP_CONTEXT: \"ROOT\""* ]] )'
    st "meshcentral: agents port -> 443"    '( allcfg; [[ "$(render_app_meshcentral)" == *"\"3000:443\""* ]] )'
    st "gvm override drops host ports"      '( allcfg; c=$(render_app_gvm_override); [[ "$c" == *"ports: !reset []"* && "$c" == *gvm-web* ]] )'
    if (( have_yaml )); then
        st "all app compose files are YAML" '( allcfg; CFG[APP_FILEBOT]=yes; CFG[FILEBOT_SMB_USER]=u; CFG[FILEBOT_MOUNTS]="volume1=//10.0.0.5/m;output=./o"; CFG[APP_NETBOOT]=yes; CFG[NETBOOT_SMB_USER]=u; CFG[NETBOOT_MOUNTS]="assets=//10.0.0.5/isos"; CFG[APP_AUDIOBOOKS]=yes; CFG[AUDIOBOOKS_SMB_USER]=u; CFG[AUDIOBOOKS_MOUNTS]="library=//10.0.0.5/b;/library2=./x"; for a in pihole portainer monitoring guacamole meshcentral filebot netboot audiobooks; do "render_app_$a" | python3 -c "import yaml,sys; d=yaml.safe_load(sys.stdin); assert d[\"networks\"][\"dd-proxy\"][\"external\"]" || exit 1; done; render_compose | python3 -c "import yaml,sys; yaml.safe_load(sys.stdin)" )'
    fi
    if (( have_py )); then
        st "services.json valid, apps first" '( allcfg; SVC_GROUP=(Links); SVC_NAME=("A\"b"); SVC_URL=(http://x/); SVC_DESC=(d); render_services_json | python3 -c "import json,sys; d=json.load(sys.stdin); g=d[\"groups\"]; assert g[0][\"name\"]==\"Apps\" and len(g[0][\"items\"])==6 and g[0][\"items\"][2][\"alt\"]==\"http://192.168.0.190:3030/\" and g[1][\"items\"][0][\"name\"]==\"A\\\"b\"" )'
        st "services.json valid when empty"  '( set_default_config; DET_IP=1.2.3.4; SVC_NAME=(); SVC_GROUP=(); SVC_URL=(); SVC_DESC=(); render_services_json | python3 -c "import json,sys; assert json.load(sys.stdin)[\"groups\"]==[]" )'
        st "status.json is valid JSON"       'printf "http://a/\t200\t0.012\nhttps://b/\t000\t0\n" | render_status_json | python3 -c "import json,sys; r=json.load(sys.stdin)[\"results\"]; assert r[\"http://a/\"][\"ms\"]==12 and r[\"https://b/\"][\"state\"]==\"down\""'
    fi
    st "health targets go via local proxy"  '( allcfg; [[ "$(health_targets | head -1)" == "https://pihole.example.net/	pihole.example.net" ]] )'
    st "dns hosts list"                     '( allcfg; l=$(render_dns_hosts); [[ $(wc -l <<<"$l") == 7 && "$l" == "192.168.0.190 dashboard.example.net"* ]] )'
    st "host ports per app"                 '( allcfg; [[ "$(app_host_ports pihole | cut -f1 | xargs)" == "53/tcp 53/udp 8081/tcp" && "$(app_host_ports guacamole | cut -f1)" == 8443/tcp ]] )'
    st "port parser skips own projects"     '[[ "$(printf "pihole\t0.0.0.0:53->53/udp, 0.0.0.0:80->80/tcp\tpi-hole\npihole2\t0.0.0.0:53->53/udp\tdd-pihole\ndocker-dashboard\t0.0.0.0:80->80/tcp\tdocker-dashboard\n" | docker_ps_port_users 53 udp | xargs)" == pihole ]]'
    st "port parser respects protocol"      '[[ -z "$(printf "x\t0.0.0.0:53->53/udp\tp\n" | docker_ps_port_users 53 tcp)" ]]'
    if command -v openssl >/dev/null 2>&1; then
        openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:P-256 -days 2 -subj /CN=t.example.net \
            -keyout "$t/pk" -out "$t/pc" >/dev/null 2>&1
        cat "$t/pc" "$t/pc" "$t/pk" >"$t/bundle"; cat "$t/pc" "$t/pk" "$t/pk" >"$t/twokeys"
        st "push: split chain + key"            'pem_split "$t/bundle" "$t/sc" "$t/sk" && [[ $(grep -c "BEGIN CERT" "$t/sc") == 2 ]] && grep -q "PRIVATE KEY" "$t/sk" && ! grep -q "PRIVATE" "$t/sc"'
        st "push: rejects two keys / no key"    '! pem_split "$t/twokeys" "$t/x1" "$t/x2" && ! pem_split "$t/pc" "$t/x3" "$t/x4"'
        st "push: split pair passes cert_check" 'set_default_config; pem_split "$t/bundle" "$t/sc2" "$t/sk2" && cert_check "$t/sc2" "$t/sk2"'
    fi
    st "push: forced-command key line"      '[[ "$(push_authorized_line "ssh-ed25519 AAAA c" 192.168.0.1)" == "restrict,from=\"192.168.0.1\",command=\"sudo -n $DD_INSTALL_BIN --cert-receive\" ssh-ed25519 AAAA c" ]]'
    if command -v visudo >/dev/null 2>&1; then
        st "push: sudoers rule passes visudo"   'push_sudoers_line ddcertpush >"$t/sud" && visudo -cf "$t/sud"'
    fi
    st "push: mode and user validators"     'v_certmode push && v_user ddcertpush && ! v_user "a b" && v_from_opt "" && v_from_opt 192.168.0.1/32 && ! v_from_opt "x;y"'
    st "cert SANs include wildcard"         '( set_default_config; CFG[DOMAIN]=example.net; s=$(cert_sans 192.168.0.190 "docker01.lan"); [[ "$s" == "IP:192.168.0.190,DNS:*.example.net,DNS:example.net,"* && "$s" == *"DNS:docker01.lan" ]] )'
    st "image version compare"              'image_version_ge guacamole/guacamole:1.6.0 1.6 && image_version_ge x/y:latest 1.6 && image_version_ge x/y 1.6 && ! image_version_ge g/g:1.5.5 1.6 && image_version_ge g/g:2.0 1.6'
    st "image_repo normalises names"        '[[ "$(image_repo docker.io/library/Postgres:13.4)" == postgres && "$(image_repo pihole/pihole@sha256:ab)" == pihole/pihole && "$(image_repo reg:5000/a/b:1)" == reg:5000/a/b ]]'
    st "OnCalendar daily/weekly"            '[[ "$(render_oncalendar daily Sun 04:00)" == "*-*-* 04:00:00" && "$(render_oncalendar weekly Sat 23:15)" == "Sat *-*-* 23:15:00" ]]'
    st "delegate lookup"                    '( CFG[UPDATE_DELEGATE]="mediastack=/usr/local/sbin/mediastack-installer --apply --yes; foo=/bin/true"; [[ "$(delegate_for foo)" == /bin/true && -z "$(delegate_for bar)" ]] )'
    st "exclusion by name or project"       '( CFG[UPDATE_EXCLUDE]="pihole, mediastack"; is_excluded pihole && is_excluded radarr mediastack && ! is_excluded grafana other )'
    st "write_file flags changes only"      '( DRY_RUN=0; WROTE=0; write_file "$t/w" 644 "$(id -u):$(id -g)" <<<a; w1=$WROTE; WROTE=0; write_file "$t/w" 644 "$(id -u):$(id -g)" <<<a; w2=$WROTE; [[ $w1 == 1 && $w2 == 0 ]] )'
    st "secrets round-trip (openssl)"       '( DD_CONF_DIR="$t/conf"; SECRETS_FILE="$t/conf/s.enc"; KEY_FILE="$t/conf/.k"; CFG[SECRETS_BACKEND]=openssl; DRY_RUN=0; LOG_FILE=""
                                               SECRETS=([GUAC_DB_PASSWORD]="p@ss'"'"'w\"rd \$x"); save_secrets && SECRETS=() && SECRETS_LOADED=0 && load_secrets &&
                                               [[ "${SECRETS[GUAC_DB_PASSWORD]}" == "p@ss'"'"'w\"rd \$x" ]] && ! grep -q "p@ss" "$SECRETS_FILE" )'
    st "manifest lines only set known keys" '( set_default_config; apply_cfg_line "APP_PIHOLE='"'"'yes'"'"'"; apply_cfg_line "EVIL='"'"'x'"'"'"; [[ "${CFG[APP_PIHOLE]}" == yes && -z "${CFG[EVIL]:-}" ]] )'
    st "resolved stub freed and restored"   '( DRY_RUN=0; ASSUME_YES=1; LOG_FILE=""; DD_STATE_DIR="$t/state"; DD_RESOLVED_DIR="$t/rd"; DD_RESOLV_CONF="$t/resolv.conf"; DD_RESOLVED_UPSTREAM="$t/run/upstream"
                                               mkdir -p "$t/run"; printf "nameserver 127.0.0.53\n" >"$t/run/stub"; printf "nameserver 192.168.0.243\n" >"$DD_RESOLVED_UPSTREAM"; ln -s "$t/run/stub" "$DD_RESOLV_CONF"
                                               systemctl() { :; }; sleep() { :; }; host_dns_ok() { :; }; resolved_stub_active() { false; }
                                               free_resolved_stub && grep -qx "DNSStubListener=no" "$t/rd/docker-dashboard-no-stub.conf" && [[ "$(readlink "$DD_RESOLV_CONF")" == "$DD_RESOLVED_UPSTREAM" ]] &&
                                               restore_resolved_stub quiet && [[ ! -f "$t/rd/docker-dashboard-no-stub.conf" && "$(readlink "$DD_RESOLV_CONF")" == "$t/run/stub" ]] )'
    st "resolved stub rolled back on DNS failure" '( DRY_RUN=0; ASSUME_YES=1; LOG_FILE=""; DD_STATE_DIR="$t/s2"; DD_RESOLVED_DIR="$t/rd2"; DD_RESOLV_CONF="$t/resolv2.conf"
                                               ln -s "$t/run/stub" "$DD_RESOLV_CONF"; systemctl() { :; }; sleep() { :; }; host_dns_ok() { false; }
                                               ! ( free_resolved_stub ) && [[ ! -f "$t/rd2/docker-dashboard-no-stub.conf" && "$(readlink "$DD_RESOLV_CONF")" == "$t/run/stub" ]] )'
    st "custom app conf round-trip"         '( DRY_RUN=0; STACKS_DIR="$t/stacks"; custom_defaults hp; CA[TITLE]="HP Switches"; CA[SERVICE]=web; CA[PORT]=8443; CA[TLS]=yes; CA[SUBDOMAIN]=switches
                                               custom_save hp && touch "$t/stacks/custom/hp/compose.yaml" && CA=() && custom_load hp && [[ "${CA[TITLE]}" == "HP Switches" && "${CA[PORT]}" == 8443 ]] && [[ "$(enabled_customs)" == hp ]] )'
    st "custom app endpoint record"         '( allcfg; STACKS_DIR="$t/stacks"; IFS="|" read -r k ti su up fl fb de < <(custom_endpoint hp); [[ "$k" == c-hp && "$su" == switches && "$up" == https://dd-c-hp:8443 && "$fl" == ws,tls ]] )'
    st "custom app proxied, linked, in DNS" '( allcfg; STACKS_DIR="$t/stacks"; c=$(render_nginx); [[ "$c" == *"server_name switches.example.net;"* && "$c" == *"set \$upstream https://dd-c-hp:8443;"* ]] && [[ "$(render_dns_hosts)" == *switches.example.net* ]] && [[ "$(render_services_json)" == *"HP Switches"* ]] )'
    st "custom app off -> not proxied"      '( allcfg; STACKS_DIR="$t/stacks"; DRY_RUN=0; custom_load hp; CA[ENABLED]=no; custom_save hp; [[ "$(render_nginx)" != *switches* ]] )'
    st "custom app name clash rejected"     '( allcfg; STACKS_DIR="$t/stacks"; DRY_RUN=0; docker_up() { false; }; custom_load hp; CA[ENABLED]=yes; CA[SUBDOMAIN]=grafana; custom_save hp; ! custom_validate hp )'
    st "custom app needs service + port"    '( allcfg; STACKS_DIR="$t/stacks"; DRY_RUN=0; docker_up() { false; }; custom_load hp; CA[SUBDOMAIN]=switches; CA[PORT]=x; custom_save hp; ! custom_validate hp; CA[PORT]=8443; CA[UPSTREAM_URL]=""; custom_save hp; custom_validate hp )'
    st "custom: docker-compose.yml accepted" '( STACKS_DIR="$t/s3"; mkdir -p "$t/s3/custom/hp1810-dashboard"; touch "$t/s3/custom/hp1810-dashboard/docker-compose.yml"; [[ "$(custom_compose_file hp1810-dashboard)" == docker-compose.yml ]] && touch "$t/s3/custom/hp1810-dashboard/compose.yaml" && [[ "$(custom_compose_file hp1810-dashboard)" == compose.yaml ]] )'
    st "custom: folders without app.conf"   '( STACKS_DIR="$t/s4"; mkdir -p "$t/s4/custom/"{a,b,c}; touch "$t/s4/custom/a/docker-compose.yml" "$t/s4/custom/b/compose.yaml" "$t/s4/custom/b/app.conf"; [[ "$(custom_unconfigured | xargs)" == a && "$(custom_names | xargs)" == b ]] )'
    st "custom: external app project"       '( STACKS_DIR="$t/s5"; mkdir -p "$t/s5/custom/hp"; printf "MANAGED='"'"'no'"'"'\nPROJECT='"'"'hp1810-dashboard'"'"'\n" >"$t/s5/custom/hp/app.conf"; touch "$t/s5/custom/hp/docker-compose.yml"
                                               [[ "$(custom_project hp)" == hp1810-dashboard ]] && ! custom_managed hp && [[ "$(custom_external_projects)" == hp1810-dashboard ]] && ! is_own_project hp1810-dashboard && [[ -z "$(custom_managed_projects)" ]] )'
    st "external project check (pipefail)"   '( set -o pipefail; STACKS_DIR="$t/s7"; for i in 1 2 3; do mkdir -p "$t/s7/custom/a$i"; printf "MANAGED='"'"'no'"'"'\nPROJECT='"'"'p$i'"'"'\n" >"$t/s7/custom/a$i/app.conf"; done
                                               mkdir -p "$t/s7/custom/m"; printf "PROJECT='"'"'mp'"'"'\n" >"$t/s7/custom/m/app.conf"; touch "$t/s7/custom/m/compose.yaml"
                                               is_own_project mp && ! is_own_project p1 && e=$(custom_external_projects) && [[ $'"'"'\n'"'"'"$e"$'"'"'\n'"'"' == *$'"'"'\n'"'"'p1$'"'"'\n'"'"'* ]] )'
    st "custom: adopted managed project"    '( STACKS_DIR="$t/s6"; mkdir -p "$t/s6/custom/hp"; printf "PROJECT='"'"'hp1810-dashboard'"'"'\n" >"$t/s6/custom/hp/app.conf"; touch "$t/s6/custom/hp/compose.yaml"
                                               custom_managed hp && is_own_project hp1810-dashboard && is_own_project dd-c-x && ! is_own_project other )'
    st "custom: project before app.conf"    '( custom_defaults hp; [[ "$(ca_project hp)" == dd-c-hp ]] && CA[PROJECT]=mine && [[ "$(ca_project hp)" == mine ]] )'
    st "candidates keep empty fields"       '( r=$(printf "netbox-lite${US}img${US}${US}${US}${US}0.0.0.0:8001->8000/tcp"); IFS=$US read -r c img proj svc wd ports <<<"$r"; [[ "$c" == netbox-lite && -z "$proj" && -z "$svc" && -z "$wd" && "$ports" == "0.0.0.0:8001->8000/tcp" ]] )'
    st "custom app names validated"         'valid_app_name hp-1810 && ! valid_app_name HP && ! valid_app_name -x && ! valid_app_name "a b"'
    st "compose json: no ports is fine"     '[[ -z "$(printf %s "{\"services\":{\"w\":{}}}" | compose_json_ports X)" ]]'
    st "compose json ports parsed"          '[[ "$(printf %s "{\"services\":{\"w\":{\"ports\":[{\"mode\":\"ingress\",\"target\":443,\"published\":\"8444\",\"protocol\":\"tcp\"},{\"target\":53,\"published\":\"5353\",\"protocol\":\"udp\"}]}}}" | compose_json_ports X | cut -f1 | xargs)" == "8444/tcp 5353/udp" ]]'
    st "levels: thresholds and worst-of"    '[[ $(level_for 79 80 90) == ok && $(level_for 80 80 90) == warn && $(level_for 95 80 90) == crit && $(level_for 90 80 90) == crit && $(level_for 1.5 1.0 2.0) == warn && $(level_worst ok warn ok) == warn && $(level_worst ok crit warn) == crit && $(level_worst) == ok ]]'
    st "cpu % from /proc/stat samples"      '[[ "$(cpu_pct "1000 800" "1100 850")" == 50 && "$(cpu_pct "5 5" "5 5")" == 0 ]]'
    if (( have_py )); then
        st "host.json is valid JSON"        '( set_default_config; H_CORES=4; H_CPU=12; H_LOAD1=0.5; H_LOAD5=0.4; H_LOAD15=0.3; H_LOADPC=0.10; H_CPU_LVL=ok; H_MEM_T=8000000; H_MEM_U=6900000; H_MEM_P=86; H_MEM_LVL=warn
                                               H_SW_T=0; H_SW_U=0; H_SW_P=0; H_SW_LVL=ok; H_UP=93784; H_RUN=11; H_TOT=12; H_CT_LVL=warn; H_PROBLEMS=("pihole: unhealthy"); H_DISKS=$(printf "/	ext4	100	91	91
/data	xfs	200	20	10
"); H_DISK_LVL=crit
                                               render_host_json | python3 -c "import json,sys; d=json.load(sys.stdin); assert d[\"level\"]==\"crit\" and d[\"disks\"][0][\"level\"]==\"crit\" and d[\"memory\"][\"level\"]==\"warn\" and d[\"containers\"][\"problems\"]==[\"pihole: unhealthy\"]" )'
    fi
    st "page loads the host panel"          'render_index | grep -q "fetch(\"host.json\""'
    st "index.html loads nothing external"  '! render_index | grep -Eq "(src|href)=\"(https?:)?//"'
    rm -rf "$t"
    printf '\n  Result: %s%d passed%s, %s%d failed%s\n' "$G" "$pass" "$NC" "$( ((fail)) && echo "$R" || echo "$G")" "$fail" "$NC"
    _log_file SELFTEST "pass=$pass fail=$fail"
    [[ $fail -eq 0 ]]
}

# -----------------------------------------------------------------------------
# MENUS
# -----------------------------------------------------------------------------
menu_action() {   # run in a subshell so a failure returns to the menu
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
    local cfg_state dash="docker not running" mode n=0
    [[ -f "$CONF_FILE" ]] && cfg_state="${G}configured${NC}" || cfg_state="${Y}not configured${NC}"
    if docker_up; then
        if ! proxy_on; then dash="${D}off (no proxy)${NC}"
        elif docker ps -q --filter "name=^${CONTAINER_NAME}$" | grep -q .; then dash="${G}running${NC}$(page_on || echo ' (proxy only)')"; else dash="${Y}not running${NC}"; fi
        n=$(docker ps -q | wc -l)
    fi
    (( DRY_RUN )) && mode="${Y}DRY-RUN${NC}" || mode="${G}LIVE${NC}"
    printf '\n  %s+------------------------------------------------------------+%s\n' "$C" "$NC"
    printf '  %s|%s  %sDocker Dashboard%s v%-8s    host: %-20s%s|%s\n' "$C" "$NC" "$B" "$NC" "$SCRIPT_VERSION" "$(hostname -s | cut -c1-20)" "$C" "$NC"
    printf '  %s+------------------------------------------------------------+%s\n' "$C" "$NC"
    printf '  Config: %b   Dashboard: %b   Containers: %s   Apps: %s   Mode: %b\n' "$cfg_state" "$dash" "$n" "$(enabled_apps | wc -l)" "$mode"
}

main_menu() {
    while :; do
        show_banner
        printf '\n  %sSetup%s\n' "$B" "$NC"
        printf '   1) Full install / reconfigure   2) Settings   3) Apps   4) Links (custom)   K) Secrets   C) Certificate\n'
        printf '   P) Change the host IP address  (names, links, Pi-hole records; then apply)\n'
        printf '  %sOperate%s\n' "$B" "$NC"
        printf '   5) Apply everything             (render, validate, start)\n'
        printf '   6) Update ALL containers        (apps, compose projects, docker-run containers)\n'
        printf '   7) Check for updates            (pull images, report, change nothing)\n'
        printf '   8) Status   9) Health check (links + host)   H) Host health   D) DNS records   L) Logs\n'
        printf '   R) URLs and ports            (proxied and direct, with what is listening)\n'
        printf '  %sMigrate%s\n' "$B" "$NC"
        printf '   E) Export this host to a bundle   I) Import a bundle\n'
        printf '  %sMaintenance%s\n' "$B" "$NC"
        printf '   X) Stop all   U) Uninstall...   T) Toggle dry-run   S) Self-test   0) Quit\n\n'
        local ch; read -rp "  Choice: " ch || exit 0
        case "${ch,,}" in
            1) menu_action full_install ;;
            2) menu_settings; continue ;;
            3) menu_apps; continue ;;
            4) menu_services; continue ;;
            k) menu_secrets; continue ;;
            c) menu_cert ;;
            p) local ip; detect_network; ensure_config
               log_info "Names currently point at $(eff_host); this machine has ${DET_IP:-?} on ${DET_IFACE:-?}."
               read -rp "  New IP address (empty = cancel): " ip || continue
               [[ -n "$ip" ]] || continue
               menu_action change_host_ip "$ip"
               load_config ;;   # it ran in a subshell: pick up the saved HOST_ADDR
            5) menu_action stack_apply ;;
            6) menu_action update_all ;;
            7) menu_action check_updates ;;
            8) menu_action show_status ;;
            9) menu_action health_check ;;
            h) menu_action host_now ;;
            d) menu_action dns_records ;;
            r) menu_action show_urls ;;
            l) menu_logs ;;
            e) menu_action export_bundle ;;
            i) local f; read -rp "  Bundle file: " f || continue
               IMPORT_FILE=$f; menu_action full_install; IMPORT_FILE="" ;;
            x) menu_action stack_stop ;;
            u) menu_action uninstall_dashboard ;;
            t) DRY_RUN=$(( 1 - DRY_RUN )); log_info "Dry-run is now $( ((DRY_RUN)) && echo ON || echo OFF)"; continue ;;
            s) menu_action self_test ;;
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
$SCRIPT_NAME v$SCRIPT_VERSION -- all-in-one Docker host installer, HTTPS dashboard and update-all manager

Usage: sudo $(basename "$SCRIPT_PATH") [options] [action]

Actions (default: interactive menu)
  --install [--import FILE]  Full install / reconfigure: Docker, settings, apps, proxy, page (optionally from a bundle)
  --apply                    Converge everything: app compose files, proxy config, page, timers; start/reload
  --stop                     Stop the dashboard and all managed apps (data kept)
  --update-all               Update every running container (managed apps, compose projects, docker-run containers)
  --check-updates            Pull newer images and report which containers are behind; change nothing
  --export                   On the OLD host: bundle app settings, secrets and data (encrypted)
  --health [--quiet]         Check every link now and refresh the page's status dots
  --status                   Show configuration, apps, timers and last update
  --dns-records              Print the DNS names the proxy serves (and Windows DNS commands)
  --host                     Host health now: CPU, memory, swap, disks, uptime, containers
  --custom-apps              Custom apps menu (your own compose apps behind the proxy)
  --cert-refresh             Fetch / re-read the certificate and reload nginx if it changed
  --cert-fetch-key           Create (or show) the SSH key used by certificate fetch mode
  --filebot-shares           FileBot: add/remove SMB shares and host folders, set the SMB login, test-mount
  --filebot-add-share 'AS=//server/share[/sub]'   Add one SMB share without the menu (AS: volume1, /volume2, ...)
  --netboot-shares           netboot.xyz: assets folders and SMB shares, SMB login, test-mount
  --netboot-add-share 'assets=//server/share[/sub]'   Add one netboot.xyz SMB share without the menu
  --audiobooks-shares        Audiobooks: library folders and SMB shares, SMB login, test-mount
  --audiobooks-add-share 'library=//server/share[/sub]'   Add one Audiobooks SMB share without the menu (/library2, ...)
  --add-site 'N|URL|T|D'     Put a web UI on another machine behind the proxy: name | https://host[:port]/ | title | description
  --urls (or --ports)        Every address (proxy name and direct link) and every published port, with what is listening
  --change-ip NEW_IP         Point every name, link and Pi-hole record at a new host address, then apply
  --show-secret NAME         Print one stored password (e.g. PIHOLE_PASSWORD)
  --set-secret NAME          Change one (prompted, or first line of stdin; empty = generate; - = no password
                             for PIHOLE_PASSWORD, FILEBOT_WEB_PASSWORD or AUDIOBOOKS_WEB_PASSWORD)
  --cert-receive             Push mode: read cert chain + key (PEM) on stdin, validate, deploy (forced SSH command)
  --cert-push-setup [FILE|-] Push mode: create the push user, its forced-command key and the sudoers rule
  --gvm-password             Set the Greenbone admin password from the vault
  --settings | --apps | --services | --secrets   Menus
  --list-services            Print the custom links
  --add-service 'G|N|URL|D'  Add a custom link: group | name | url | description
  --remove-service NAME      Remove custom link(s) with this name
  --detect                   Offer web ports of other running containers as custom links
  --uninstall                Remove dashboard, managed app containers and timers (keyword UNINSTALL)
  --self-test                Run built-in tests (no root needed)
  --version | -h, --help

Options
  --dry-run                  Show what would change; change nothing
  --yes                      Accept defaults for all prompts (non-interactive)
  --confirm KEYWORD          Pre-answer a typed confirmation (UNINSTALL, OVERWRITE, DELETE-DATA)
  --passphrase-file FILE     Bundle passphrase for --export / --import (first line)
  --no-metrics               --export: leave out Prometheus history (can be large)
  --leave-stopped            --export: do not restart the containers it stopped (for the final cutover)

Files
  $CONF_FILE       settings (0600)
  $SECRETS_FILE          encrypted secrets
  $SERVICES_FILE       custom links (group | name | url | description)
  /opt/stacks/<app>/                         app compose file + data (default STACKS_DIR)
  $DD_LOG_DIR/run-*.log   run logs (newest $LOG_KEEP kept)
EOF
}

check_root() {
    [[ $EUID -eq 0 ]] && return 0
    command -v sudo >/dev/null 2>&1 || die "Run as root (sudo not found)."
    exec sudo -E bash "$SCRIPT_PATH" "$@"
}

acquire_lock() {   # acquire_lock FILE
    exec 9>"$1"
    flock -n 9 || die "Another $SCRIPT_NAME run is in progress ($1)."
}

main() {
    local action="menu" arg="" quiet=""; local -a orig=("$@")
    while (( $# )); do
        case "$1" in
            --install)         action=install ;;
            --import)          IMPORT_FILE=$(readlink -f "${2:-}"); [[ "$action" == menu ]] && action=install; shift ;;
            --apply)           action=apply ;;
            --stop)            action=stop ;;
            --update-all)      action=update ;;
            --check-updates)   action=check ;;
            --export)          action="export" ;;
            --health)          action=health ;;
            --quiet)           quiet=quiet ;;
            --status)          action=status ;;
            --dns-records)     action=dns ;;
            --host)            action=host ;;
            --custom-apps)     action=customs ;;
            --cert-refresh)    action=certrefresh ;;
            --cert-fetch-key)  action=certkey ;;
            --cert-receive)    action=certreceive ;;
            --change-ip)       action=changeip; arg=${2:-}; shift ;;
            --urls|--ports)    action=urls ;;
            --add-site)        action=addsite; arg=${2:-}; shift ;;
            --filebot-shares)  action=fbshares ;;
            --filebot-add-share) action=fbaddshare; arg=${2:-}; shift ;;
            --netboot-shares)  action=nbshares ;;
            --netboot-add-share) action=nbaddshare; arg=${2:-}; shift ;;
            --audiobooks-shares)  action=abshares ;;
            --audiobooks-add-share) action=abaddshare; arg=${2:-}; shift ;;
            --show-secret)     action=showsecret; arg=${2:-}; shift ;;
            --set-secret)      action=setsecret; arg=${2:-}; shift ;;
            --cert-push-setup) action=certpush; [[ -n "${2:-}" && "${2:-}" != --* ]] && { arg=$2; shift; } ;;
            --gvm-password)    action=gvmpw ;;
            --settings)        action=settings ;;
            --apps)            action=apps ;;
            --services)        action=services ;;
            --secrets)         action=secrets ;;
            --list-services)   action=listsvc ;;
            --add-service)     action=addsvc; arg=${2:-}; shift ;;
            --remove-service)  action=rmsvc; arg=${2:-}; shift ;;
            --detect)          action=detect ;;
            --uninstall)       action=uninstall ;;
            --self-test)       action=selftest ;;
            --dry-run)         DRY_RUN=1 ;;
            --yes|-y)          ASSUME_YES=1 ;;
            --confirm)         CONFIRM_KEYWORD=${2:-}; shift ;;
            --passphrase-file) PASSPHRASE_FILE=$(readlink -f "${2:-}"); shift ;;
            --no-metrics)      EXPORT_NO_METRICS=1 ;;
            --leave-stopped)   EXPORT_LEAVE_STOPPED=1 ;;
            --version)         echo "$SCRIPT_NAME $SCRIPT_VERSION"; exit 0 ;;
            -h|--help)         usage; exit 0 ;;
            *)                 usage >&2; die "Unknown option: $1" ;;
        esac
        shift
    done

    if [[ "$action" == selftest ]]; then
        set_default_config
        if self_test; then exit 0; else exit 1; fi
    fi

    check_root "${orig[@]}"
    compose_progress_setup

    if [[ "$action" == health ]]; then   # timer: own lock, no run log
        acquire_lock "$DD_HEALTH_LOCK"
        health_check "$quiet"
        exit 0
    fi

    init_logging "$action"
    if [[ "$action" == certreceive ]]; then   # a push waits for a menu/apply run instead of failing
        exec 9>"$DD_LOCK_FILE"; flock -w 300 9 || cert_receive_fail "busy: another run held the lock for 5 minutes"
    else
        acquire_lock "$DD_LOCK_FILE"
    fi
    _log_file INFO "================================================"
    _log_file INFO "$SCRIPT_NAME v$SCRIPT_VERSION started action=$action dry_run=$DRY_RUN"
    _log_file INFO "User: $(id -un) (real: $REAL_USER)  PID: $$"
    _log_file INFO "================================================"

    case "$action" in
        menu)        is_tty || die "No terminal; use a CLI action (see --help)."; main_menu ;;
        install)     full_install || exit 1 ;;
        apply)       stack_apply || exit 1 ;;
        stop)        stack_stop ;;
        update)      update_all; _log_file INFO "Finished action=update failures=$UPDATE_FAILS"; (( UPDATE_FAILS == 0 )) || exit 1 ;;
        check)       check_updates ;;
        export)      export_bundle ;;
        status)      show_status ;;
        dns)         dns_records ;;
        host)        host_now ;;
        customs)     is_tty || die "Custom apps menu needs a terminal."; menu_custom ;;
        certrefresh) cert_refresh ;;
        certkey)     ensure_config; cert_fetch_key ;;
        certreceive) cert_receive ;;
        changeip)    change_host_ip "$arg" ;;
        urls)        show_urls ;;
        addsite)     site_add_cli "$arg" ;;
        fbshares)    shares_cli filebot ;;
        fbaddshare)  filebot_add_share_cli "$arg" ;;
        nbshares)    shares_cli netboot ;;
        nbaddshare)  add_share_cli netboot "$arg" ;;
        abshares)    shares_cli audiobooks ;;
        abaddshare)  add_share_cli audiobooks "$arg" ;;
        showsecret)  ensure_config; show_secret "$arg" ;;
        setsecret)
            ensure_config
            local v=""
            if is_tty; then
                [[ "$arg" == PIHOLE_PASSWORD ]] && log_info "Enter - for NO password."
                read -rsp "  New value for $arg (empty = generate): " v || true; echo
            else IFS= read -r v || true; fi
            secret_change "$arg" "$v" ;;
        certpush)    cert_push_setup "$arg" ;;
        gvmpw)       gvm_password ;;
        settings)    is_tty || die "Settings menu needs a terminal."; menu_settings ;;
        apps)        is_tty || die "Apps menu needs a terminal."; menu_apps ;;
        services)    is_tty || die "Links menu needs a terminal."; menu_services ;;
        secrets)     is_tty || die "Secrets menu needs a terminal."; menu_secrets ;;
        listsvc)     ensure_config; load_services; list_services ;;
        addsvc)
            ensure_config; load_services
            local g n u d; IFS='|' read -r g n u d <<<"$arg"
            g=$(trim "$g"); n=$(trim "$n"); u=$(trim "$u"); d=$(trim "$d")
            svc_index_by_url "$u" >/dev/null && die "A link to $u is already listed."
            svc_add "${g:-Links}" "$n" "$u" "$d" || die "Usage: --add-service 'Group|Name|https://host:port/|Description'"
            save_services; log_ok "Added '$n'"; publish_services ;;
        rmsvc)
            ensure_config; load_services
            local i found=0
            for (( i = ${#SVC_NAME[@]} - 1; i >= 0; i-- )); do
                [[ "${SVC_NAME[$i]}" == "$arg" ]] && { svc_remove "$i"; found=$((found + 1)); }
            done
            (( found )) || die "No custom link named '$arg'."
            save_services; log_ok "Removed $found link(s) named '$arg'"; publish_services ;;
        detect)      ensure_config; detect_network; load_services; detect_services; publish_services ;;
        uninstall)   uninstall_dashboard ;;
    esac
    _log_file INFO "Finished action=$action"
}

main "$@"
