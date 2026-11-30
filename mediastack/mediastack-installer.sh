#!/usr/bin/env bash
# =============================================================================
#  mediastack-installer.sh
#  Installer and lifecycle manager for MediaStack (github.com/geekau/mediastack)
#
#  Version   : SCRIPT_VERSION below is the authoritative version string
#  Changelog : CHANGELOG.md (per-version history)
#  Docs      : README.md
#  Author    : netgeek1 & Claude (Anthropic)
#
#  Usage     : sudo ./mediastack-installer.sh              interactive menu
#              sudo ./mediastack-installer.sh --install    full install / reconfigure
#              sudo ./mediastack-installer.sh --help       all CLI flags
#
#  Requires  : bash 4.4+, Ubuntu or Debian (amd64/arm64), root (re-execs via sudo),
#              Docker Compose v2.24.4+ (installed/updated from Docker's repository when missing)
#              MediaStack itself is upstream's compose project; nothing else is embedded here.
#  License   : MIT
# =============================================================================
set -Eeuo pipefail
umask 022

readonly SCRIPT_VERSION="3.21.0"
readonly SCRIPT_NAME="mediastack-installer"
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"
readonly SCRIPT_DIR

# -----------------------------------------------------------------------------
# PATHS (overridable via environment for testing; normal use leaves these alone)
# -----------------------------------------------------------------------------
MS_CONF_DIR="${MS_CONF_DIR:-/etc/mediastack}"
MS_STATE_DIR="${MS_STATE_DIR:-/var/lib/mediastack-installer}"
MS_LOG_DIR="${MS_LOG_DIR:-/var/log/mediastack}"
MS_INSTALL_BIN="${MS_INSTALL_BIN:-/usr/local/sbin/mediastack-installer}"
MS_LOCK_FILE="${MS_LOCK_FILE:-/run/mediastack-installer.lock}"
MS_FSTAB="${MS_FSTAB:-/etc/fstab}"
MS_DROPIN_DIR="${MS_DROPIN_DIR:-/etc/systemd/system/docker.service.d}"

CONF_FILE="$MS_CONF_DIR/mediastack.conf"
SECRETS_FILE="$MS_CONF_DIR/secrets.enc"
KEY_FILE="$MS_CONF_DIR/.secrets.key"
LOG_KEEP=20

readonly PROJECT_NAME="mediastack"
readonly DEFAULT_UPSTREAM_REPO="geekau/mediastack"
# Known-good upstream commit (2026-04-24). Override with --ref or UPSTREAM_REF in the config.
readonly DEFAULT_UPSTREAM_REF="8e908ae60bf4eeb304453b6b260af0f107406a8f"
readonly PG_CONTAINER="postgresql"
readonly AUTHENTIK_CONTAINER="authentik"

# Folder layout. Mirrors upstream restart.sh at the pinned commit. The *_BRACE
# strings are the exact upstream text and are used only for drift detection.
readonly DATA_BRACE='{authentik/{certs,media,templates},bazarr,chromium,crowdsec/data,ddns-updater,filebot,gluetun,grafana,headplane/data,headscale/data,heimdall,homarr/{configs,data,icons},homepage,huntarr,jellyfin,lidarr,logs/{unpackerr,traefik},mylar,plex,portainer,postgresql,prometheus,prowlarr,qbittorrent,radarr,readarr,sabnzbd,seerr,sonarr,tailscale,tdarr/{server,configs,logs},tdarr-node,traefik/letsencrypt,traefik-certs-dumper,unpackerr,valkey,whisparr}'
DATA_SUBDIRS=( authentik/{certs,media,templates} bazarr chromium crowdsec/data ddns-updater filebot
               gluetun grafana headplane/data headscale/data heimdall homarr/{configs,data,icons} homepage
               huntarr jellyfin lidarr logs/{unpackerr,traefik} mylar plex portainer postgresql prometheus
               prowlarr qbittorrent radarr readarr sabnzbd seerr sonarr tailscale tdarr/{server,configs,logs}
               tdarr-node traefik/letsencrypt traefik-certs-dumper unpackerr valkey whisparr )
MEDIA_SUBDIRS=( media/{anime,audio,books,comics,movies,music,photos,tv,xxx}
                usenet/{anime,audio,books,comics,complete,console,incomplete,movies,music,prowlarr,software,tv,xxx}
                torrents/{anime,audio,books,comics,complete,console,incomplete,movies,music,prowlarr,software,tv,xxx}
                watch filebot/{input,output} )

# Folders for installer-patched upstream services (not in upstream restart.sh)
EXTRA_DATA_SUBDIRS=( homarr/appdata authentik/blueprints tailscale/run )

# App config files upstream restart.sh copies from the YAML folder into app data
# (source in FOLDER_FOR_YAML : destination relative to FOLDER_FOR_DATA).
APP_CONFIG_MAP=( "headplane-config.yaml:headplane/config.yaml"
                 "headscale-config.yaml:headscale/config.yaml"
                 "traefik-static.yaml:traefik/traefik.yaml"
                 "traefik-dynamic.yaml:traefik/dynamic.yaml"
                 "traefik-internal.yaml:traefik/internal.yaml"
                 "crowdsec-acquis.yaml:crowdsec/acquis.yaml" )
# Files that carry example.com and get the configured domain substituted.
DOMAIN_FILES=( headscale-config.yaml headplane-config.yaml traefik-dynamic.yaml
               traefik-internal.yaml traefik-static.yaml )
# Upstream helper scripts: kept as *.upstream; replaced by wrappers that call this installer.
UPSTREAM_SCRIPTS=( restart.sh create_guacamole_database.sh secure_authentik_database.sh get-apikeys.sh )

# Add-on services: not part of upstream MediaStack; defined by this installer in the managed
# docker-compose.override.yaml and toggled like any other service (on/disabled/removed).
ADDON_SERVICES=( audiobookshelf statusboard )
declare -A ADDON_DATA_DIRS=( [audiobookshelf]="audiobookshelf/config audiobookshelf/metadata"
                             [statusboard]="statusboard/app statusboard/requests" )
declare -A ADDON_MEDIA_DIRS=( [audiobookshelf]="media/audio media/podcasts media/books" )
declare -A ADDON_ENV_DEFAULTS=( [audiobookshelf]="WEBUI_PORT_AUDIOBOOKSHELF=13378" [statusboard]="WEBUI_PORT_STATUSBOARD=13380" )

# -----------------------------------------------------------------------------
# CONFIG MODEL (non-secret settings -> $CONF_FILE)
# -----------------------------------------------------------------------------
CONF_KEYS=( FOLDER_FOR_MEDIA FOLDER_FOR_DATA FOLDER_FOR_YAML DOMAIN CLOUDFLARE_DNS_ZONE CLOUDFLARE_EMAIL
            TIMEZONE LOCAL_SUBNET LOCAL_DOCKER_IP SERVICE_USER SERVICE_UID SERVICE_GID ADMIN_DOCKER_GROUP
            VPN_TYPE VPN_SERVICE_PROVIDER SERVER_REGIONS EMAIL_SERVER_HOST EMAIL_SERVER_PORT EMAIL_ADDRESS
            EMAIL_SENDER DISABLED_SERVICES REMOVED_SERVICES UPSTREAM_REPO UPSTREAM_REF UPSTREAM_VARIANT
            EXTRA_PACKAGES CHOWN_MEDIA_RECURSIVE SECRETS_MODE SECRETS_BACKEND
            MEDIA_STORAGE MEDIA_REMOTE MEDIA_SMB_DOMAIN MEDIA_SMB_VERSION MEDIA_NFS_VERSION MEDIA_MOUNT_OPTS
            MEDIA_MOUNT_REQUIRED DATA_STORAGE DATA_REMOTE DATA_NFS_VERSION DATA_MOUNT_OPTS DATA_MOUNT_REQUIRED
            ACCESS_MODE CERT_MODE TLS_CERT_FILE TLS_KEY_FILE SERVICE_PRESET PLAYER TAILSCALE_CONTROL
            BACKUP_DIR BACKUP_KEEP BACKUP_FORMAT BACKUP_PASSPHRASE_FILE BACKUP_STOP_STACK
            VPN_CUSTOM_OVPN_FILE VPN_ENDPOINT_IP VPN_ENDPOINT_PORT WIREGUARD_PUBLIC_KEY WIREGUARD_ADDRESSES
            CERT_FETCH_SOURCE CERT_FETCH_CERT CERT_FETCH_KEY CERT_PUSH_USER CERT_PUSH_FROM
            SERVER_COUNTRIES SERVER_CITIES SERVER_HOSTNAMES VPN_SERVERS_UPDATE_PERIOD VPN_UPDATER_PROTON_EMAIL
            DDNS_PROVIDER DDNS_RECORDS DDNS_CF_ZONE_ID DDNS_TTL DDNS_PROXIED DDNS_IP_VERSION DDNS_CONFIG_FILE
            SERVICE_HOSTNAMES SERVICE_PORTS VPN_PORT_FORWARDING VPN_PORT_FORWARDING_PROVIDER VPN_PF_QBITTORRENT
            CHROMIUM_VIA_VPN HOMEPAGE_LINK_CHECKS AUTO_UPDATE AUTO_UPDATE_TIME AUTO_UPDATE_DAY
            AUTO_UPDATE_EXCLUDE AUTO_UPDATE_PRUNE VPN_ROUTING )
# Settings that did not exist before v2.0.0: an existing config without them keeps its old behaviour
declare -A CONF_LEGACY=( [ACCESS_MODE]=internet [CERT_MODE]=letsencrypt [SERVICE_PRESET]=custom
                         [TAILSCALE_CONTROL]=headscale [PLAYER]=both )
declare -A CFG=()

# .env keys driven from CFG on every apply
ENV_MANAGED=( FOLDER_FOR_MEDIA FOLDER_FOR_DATA TIMEZONE LOCAL_SUBNET LOCAL_DOCKER_IP VPN_TYPE
              VPN_SERVICE_PROVIDER SERVER_REGIONS SERVER_COUNTRIES SERVER_CITIES SERVER_HOSTNAMES CLOUDFLARE_EMAIL CLOUDFLARE_DNS_ZONE EMAIL_SERVER_HOST
              EMAIL_SERVER_PORT EMAIL_ADDRESS EMAIL_SENDER )

# -----------------------------------------------------------------------------
# SECRETS MODEL (encrypted -> $SECRETS_FILE)
# -----------------------------------------------------------------------------
SECRET_KEYS=( VPN_USERNAME VPN_PASSWORD PLEX_CLAIM CLOUDFLARE_DNS_API_TOKEN EMAIL_PASSWORD TAILSCALE_AUTHKEY
              WIREGUARD_PRIVATE_KEY WIREGUARD_PRESHARED_KEY POSTGRESQL_PASSWORD AUTHENTIK_SECRET_KEY
              HEADPLANE_COOKIE_SECRET SONARR_API_TOKEN RADARR_API_TOKEN LIDARR_API_TOKEN READARR_API_TOKEN
              WHISPARR_API_TOKEN MYLAR_API_TOKEN MEDIA_SMB_USERNAME MEDIA_SMB_PASSWORD SECRET_ENCRYPTION_KEY
              TLS_KEY_PASSPHRASE UPDATER_PROTONVPN_PASSWORD CROWDSEC_BOUNCER_KEY AUTHENTIK_BOOTSTRAP_PASSWORD
              STATUSBOARD_GLUETUN_KEY CROWDSEC_STATUSBOARD_PASSWORD HOMARR_API_KEY HEADSCALE_API_KEY
              STATUSBOARD_HEADSCALE_KEY STATUSBOARD_CROWDSEC_KEY ABS_OIDC_CLIENT_SECRET ABS_API_KEY )
# Vault entries that are not .env variables
SECRET_NON_ENV=( HEADPLANE_COOKIE_SECRET MEDIA_SMB_USERNAME MEDIA_SMB_PASSWORD TLS_KEY_PASSPHRASE HOMARR_API_KEY HEADSCALE_API_KEY ABS_API_KEY )
SECRET_PROMPTED=( VPN_USERNAME VPN_PASSWORD CLOUDFLARE_DNS_API_TOKEN TAILSCALE_AUTHKEY EMAIL_PASSWORD PLEX_CLAIM )
SECRET_WIREGUARD=( WIREGUARD_PRIVATE_KEY )   # WIREGUARD_PRESHARED_KEY is optional: taken from wg0.conf only
SECRET_REQUIRED=( VPN_USERNAME VPN_PASSWORD CLOUDFLARE_DNS_API_TOKEN TAILSCALE_AUTHKEY )   # compose :?err
SECRET_GENERATED=( POSTGRESQL_PASSWORD AUTHENTIK_SECRET_KEY HEADPLANE_COOKIE_SECRET SECRET_ENCRYPTION_KEY CROWDSEC_BOUNCER_KEY
                   AUTHENTIK_BOOTSTRAP_PASSWORD STATUSBOARD_GLUETUN_KEY CROWDSEC_STATUSBOARD_PASSWORD STATUSBOARD_CROWDSEC_KEY
                   ABS_OIDC_CLIENT_SECRET )
readonly SECRET_UNSET="not-set"
declare -A SECRETS=()
SECRETS_LOADED=0
CONFIG_LOADED=0
LEGACY_ENV=""

# -----------------------------------------------------------------------------
# RUNTIME STATE
# -----------------------------------------------------------------------------
DRY_RUN=0
ASSUME_YES=0
CONFIRM_KEYWORD=""
REF_OVERRIDE=""
LOG_FILE=""
REAL_USER="${SUDO_USER:-root}"
UPSTREAM_DIR=""
PUID="" PGID=""
FOLDER_FOR_MEDIA="" FOLDER_FOR_DATA="" FOLDER_FOR_YAML=""
DET_IP="" DET_SUBNET="" DET_IFACE=""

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

init_logging() {   # init_logging [PREFIX]  -- cert timer/push runs use their own prefix so they never rotate out install logs
    local pre=${1:-installer} old
    mkdir -p "$MS_LOG_DIR"
    chmod 750 "$MS_LOG_DIR"
    LOG_FILE="$MS_LOG_DIR/$pre-$(date +%F_%H-%M-%S).log"
    : >"$LOG_FILE"
    chmod 640 "$LOG_FILE"
    # Rotation: keep the newest $LOG_KEEP run logs of this kind
    while IFS= read -r old; do rm -f -- "$old"; done < <(ls -1t "$MS_LOG_DIR/$pre"-*.log 2>/dev/null | tail -n +$((LOG_KEEP + 1)))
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
    tmp=$(mktemp "$(dirname "$path")/.ms-tmp.XXXXXX")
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
    [[ -n "$p" && "$p" == /* && "$p" != *..* ]] || return 1
    case "$p" in
        /|/bin|/boot|/dev|/etc|/home|/lib|/lib32|/lib64|/media|/mnt|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/usr/local|/var|/var/lib|/var/log)
            return 1 ;;
    esac
    [[ "$p" == /home/* && "$p" != /home/*/* ]] && return 1
    return 0
}

valid_abs_path() { [[ "$1" == /* && "$1" != *..* && "$1" != *" "* ]]; }
valid_domain()   { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]; }
valid_ipv4()     { [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
                   local o; for o in "${BASH_REMATCH[@]:1}"; do (( 10#$o <= 255 )) || return 1; done; }
valid_cidr()     { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]]; }
sed_escape()     { printf '%s' "$1" | sed -e 's/[.[\*^$/&]/\\&/g'; }
gen_hex()        { openssl rand -hex "$1"; }

ip_to_int() { local IFS=. a b c d; read -r a b c d <<<"$1"; echo $(( (a << 24) | (b << 16) | (c << 8) | d )); }
int_to_ip() { local n=$1; echo "$(( (n >> 24) & 255 )).$(( (n >> 16) & 255 )).$(( (n >> 8) & 255 )).$(( n & 255 ))"; }
cidr_network() {
    local ip=${1%/*} pre=${1#*/} mask
    mask=$(( pre == 0 ? 0 : (0xFFFFFFFF << (32 - pre)) & 0xFFFFFFFF ))
    echo "$(int_to_ip $(( $(ip_to_int "$ip") & mask )))/$pre"
}

detect_network() {
    local r cidr
    r=$(ip -4 route get 1.1.1.1 2>/dev/null | head -n1) || true
    DET_IFACE=$(sed -n 's/.* dev \([^ ]*\).*/\1/p' <<<"$r")
    DET_IP=$(sed -n 's/.* src \([0-9.]*\).*/\1/p' <<<"$r")
    DET_SUBNET=""
    if [[ -n "$DET_IFACE" && -n "$DET_IP" ]]; then
        cidr=$(ip -4 -o addr show dev "$DET_IFACE" 2>/dev/null \
               | awk -v ip="$DET_IP" '{split($4, a, "/"); if (a[1] == ip) {print $4; exit}}')
        [[ -n "$cidr" ]] && DET_SUBNET=$(cidr_network "$cidr")
    fi
    return 0
}

detect_timezone() {
    local tz=""
    tz=$(timedatectl show -p Timezone --value 2>/dev/null || true)
    [[ -z "$tz" && -L /etc/localtime ]] && tz=$(readlink /etc/localtime | sed 's#.*/zoneinfo/##')
    printf '%s' "${tz:-America/New_York}"
}

have_docker() { command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; }
docker_up()   { have_docker && docker info >/dev/null 2>&1; }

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

set_default_config() {
    CFG=(
        [FOLDER_FOR_MEDIA]="/mediastack/media"
        [FOLDER_FOR_DATA]="/mediastack/appdata"
        [FOLDER_FOR_YAML]="/mediastack/compose"
        [DOMAIN]=""
        [CLOUDFLARE_DNS_ZONE]=""
        [CLOUDFLARE_EMAIL]=""
        [TIMEZONE]="$(detect_timezone)"
        [LOCAL_SUBNET]="auto"
        [LOCAL_DOCKER_IP]="auto"
        [SERVICE_USER]="mediastack"
        [SERVICE_UID]=""
        [SERVICE_GID]=""
        [ADMIN_DOCKER_GROUP]="no"
        [VPN_TYPE]="openvpn"
        [VPN_SERVICE_PROVIDER]=""
        [SERVER_REGIONS]=""
        [EMAIL_SERVER_HOST]=""
        [EMAIL_SERVER_PORT]="587"
        [EMAIL_ADDRESS]=""
        [EMAIL_SENDER]=""
        [DISABLED_SERVICES]="whisparr"
        [REMOVED_SERVICES]="readarr"
        [UPSTREAM_REPO]="$DEFAULT_UPSTREAM_REPO"
        [UPSTREAM_REF]="$DEFAULT_UPSTREAM_REF"
        [UPSTREAM_VARIANT]="full-download-vpn"
        [EXTRA_PACKAGES]=""
        [CHOWN_MEDIA_RECURSIVE]="no"
        [SECRETS_MODE]="vault"
        [SECRETS_BACKEND]="auto"
        [MEDIA_STORAGE]="local"
        [MEDIA_REMOTE]=""
        [MEDIA_SMB_DOMAIN]=""
        [MEDIA_SMB_VERSION]="auto"
        [MEDIA_NFS_VERSION]="auto"
        [MEDIA_MOUNT_OPTS]=""
        [MEDIA_MOUNT_REQUIRED]="yes"
        [DATA_STORAGE]="local"
        [DATA_REMOTE]=""
        [DATA_NFS_VERSION]="auto"
        [DATA_MOUNT_OPTS]=""
        [DATA_MOUNT_REQUIRED]="yes"
        [ACCESS_MODE]="internet"
        [CERT_MODE]="letsencrypt"
        [TLS_CERT_FILE]=""
        [TLS_KEY_FILE]=""
        [SERVICE_PRESET]="core"
        [PLAYER]="jellyfin"
        [TAILSCALE_CONTROL]="tailscale"
        [BACKUP_DIR]="/var/backups/mediastack"
        [BACKUP_KEEP]="5"
        [BACKUP_FORMAT]="host"
        [BACKUP_PASSPHRASE_FILE]=""
        [BACKUP_STOP_STACK]="yes"
        [VPN_CUSTOM_OVPN_FILE]=""
        [VPN_ENDPOINT_IP]=""
        [VPN_ENDPOINT_PORT]=""
        [WIREGUARD_PUBLIC_KEY]=""
        [WIREGUARD_ADDRESSES]=""
        [CERT_FETCH_SOURCE]=""
        [CERT_FETCH_CERT]="fullchain.pem"
        [CERT_FETCH_KEY]="privkey.pem"
        [CERT_PUSH_USER]="mscertpush"
        [CERT_PUSH_FROM]=""
        [SERVER_COUNTRIES]=""
        [SERVER_CITIES]=""
        [SERVER_HOSTNAMES]=""
        [VPN_SERVERS_UPDATE_PERIOD]="480h"
        [VPN_UPDATER_PROTON_EMAIL]=""
        [DDNS_PROVIDER]="none"
        [DDNS_RECORDS]=""
        [DDNS_CF_ZONE_ID]=""
        [DDNS_TTL]="1"
        [DDNS_PROXIED]="no"
        [DDNS_IP_VERSION]="ipv4"
        [DDNS_CONFIG_FILE]=""
        [SERVICE_HOSTNAMES]=""
        [SERVICE_PORTS]=""
        [VPN_PORT_FORWARDING]="off"
        [VPN_PORT_FORWARDING_PROVIDER]=""
        [VPN_PF_QBITTORRENT]="yes"
        [CHROMIUM_VIA_VPN]="yes"
        [VPN_ROUTING]=""
        [HOMEPAGE_LINK_CHECKS]="yes"
        [AUTO_UPDATE]="off"
        [AUTO_UPDATE_TIME]="04:17"
        [AUTO_UPDATE_DAY]="Sun"
        [AUTO_UPDATE_EXCLUDE]=""
        [AUTO_UPDATE_PRUNE]="yes"
    )
}

load_config() {
    set_default_config
    if [[ -f "$CONF_FILE" ]]; then
        local line k v legacy_excl="" have_disabled=0
        local -A seen=()
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
            k=${BASH_REMATCH[1]}; v=${BASH_REMATCH[2]}
            seen[$k]=1
            [[ "$k" == EXCLUDE_SERVICES ]] && legacy_excl=$(conf_unquote "$v")   # v1.0.0 name
            [[ "$k" == DISABLED_SERVICES ]] && have_disabled=1
            in_list "$k" "${CONF_KEYS[@]}" || continue
            CFG[$k]=$(conf_unquote "$v")
        done <"$CONF_FILE"
        if (( ! have_disabled )) && [[ -n "$legacy_excl" ]]; then
            CFG[DISABLED_SERVICES]=$( { list_words "$legacy_excl" | grep -vxF -f <(list_words "${CFG[REMOVED_SERVICES]}") || true; } | xargs)
        fi
        for k in "${!CONF_LEGACY[@]}"; do [[ -n "${seen[$k]:-}" ]] || CFG[$k]=${CONF_LEGACY[$k]}; done
        # server filters were hand-edited in .env before v2.5.0: keep them when the config predates the keys
        for k in SERVER_COUNTRIES SERVER_CITIES SERVER_HOSTNAMES; do
            [[ -n "${seen[$k]:-}" ]] && continue
            v=$(env_get "${CFG[FOLDER_FOR_YAML]%/}/.env" "$k" 2>/dev/null || true)
            [[ "$v" =~ ^[^=#/]*$ ]] && CFG[$k]=$v
        done
    fi
    [[ -n "$REF_OVERRIDE" ]] && CFG[UPSTREAM_REF]=$REF_OVERRIDE
    [[ -z "${CFG[CLOUDFLARE_DNS_ZONE]}" ]] && CFG[CLOUDFLARE_DNS_ZONE]=${CFG[DOMAIN]}
    CONFIG_LOADED=1
    return 0
}

ensure_config() { (( CONFIG_LOADED )) || load_config; }

save_config() {
    local k
    if (( DRY_RUN )); then log_info "[dry-run] would save $CONF_FILE"; return 0; fi
    mkdir -p "$MS_CONF_DIR"; chmod 700 "$MS_CONF_DIR"
    {
        printf '# %s configuration -- written by %s v%s on %s\n' "$PROJECT_NAME" "$SCRIPT_NAME" "$SCRIPT_VERSION" "$(date '+%F %T')"
        printf '# Non-secret settings only. Secrets live encrypted in %s.\n' "$SECRETS_FILE"
        for k in "${CONF_KEYS[@]}"; do printf '%s=%s\n' "$k" "$(conf_quote "${CFG[$k]:-}")"; done
    } | write_file "$CONF_FILE" 600 root:root
    log_ok "Configuration saved: $CONF_FILE"
}

# resolve_runtime -- derive working globals from CFG
resolve_runtime() {
    FOLDER_FOR_MEDIA=${CFG[FOLDER_FOR_MEDIA]%/}
    FOLDER_FOR_DATA=${CFG[FOLDER_FOR_DATA]%/}
    FOLDER_FOR_YAML=${CFG[FOLDER_FOR_YAML]%/}
    if id "${CFG[SERVICE_USER]}" >/dev/null 2>&1; then
        PUID=$(id -u "${CFG[SERVICE_USER]}"); PGID=$(id -g "${CFG[SERVICE_USER]}")
    else
        PUID="${CFG[SERVICE_UID]:-?}"; PGID="${CFG[SERVICE_GID]:-?}"
    fi
    detect_network
}

eff_local_ip()     { [[ "${CFG[LOCAL_DOCKER_IP]}" == auto ]] && printf '%s' "$DET_IP"     || printf '%s' "${CFG[LOCAL_DOCKER_IP]}"; }
eff_local_subnet() { [[ "${CFG[LOCAL_SUBNET]}" == auto ]]    && printf '%s' "$DET_SUBNET" || printf '%s' "${CFG[LOCAL_SUBNET]}"; }

require_config() {
    if [[ ! -f "$CONF_FILE" ]] && ! (( DRY_RUN && CONFIG_LOADED )); then
        die "No configuration found ($CONF_FILE). Run the full install (menu 1 / --install) first."
    fi
    ensure_config
}

# -----------------------------------------------------------------------------
# SECRETS (encrypted at rest; systemd-creds w/ TPM2 when available, else openssl)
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
        printf '# mediastack-secrets v1 backend=%s\n' "$backend"
        case "$backend" in
            systemd-creds) systemd-creds encrypt --name=mediastack-secrets - - ;;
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
    [[ "$hdr" == "# mediastack-secrets v1 backend="* ]] || return 1
    backend=${hdr##*backend=}
    case "$backend" in
        systemd-creds) tail -n +2 "$SECRETS_FILE" | systemd-creds decrypt --name=mediastack-secrets - - ;;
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

secret_is_set() { local v=${SECRETS[$1]:-}; [[ -n "$v" && "$v" != "$SECRET_UNSET" ]]; }

# secret_needed KEY -- does the current selection of services actually use this secret?
secret_needed() {
    case "$1" in
        VPN_USERNAME|VPN_PASSWORD) svc_enabled gluetun && [[ "${CFG[VPN_TYPE]}" == openvpn ]] \
                                   && { [[ "${CFG[VPN_SERVICE_PROVIDER]}" != custom ]] || grep -qE '^[[:space:]]*auth-user-pass' "${CFG[VPN_CUSTOM_OVPN_FILE]:-/dev/null}" 2>/dev/null; } ;;
        WIREGUARD_PRIVATE_KEY) svc_enabled gluetun && [[ "${CFG[VPN_TYPE]}" == wireguard ]] ;;
        WIREGUARD_PRESHARED_KEY) return 1 ;;   # optional; most providers do not use one
        UPDATER_PROTONVPN_PASSWORD) svc_enabled gluetun && [[ "${CFG[VPN_SERVICE_PROVIDER]}" == protonvpn && -n "${CFG[VPN_UPDATER_PROTON_EMAIL]}" ]] ;;
        CLOUDFLARE_DNS_API_TOKEN) svc_enabled traefik && [[ "${CFG[CERT_MODE]}" == letsencrypt ]] ;;
        TAILSCALE_AUTHKEY) svc_enabled tailscale ;;
        PLEX_CLAIM) svc_enabled plex ;;
        EMAIL_PASSWORD) svc_enabled authentik && [[ -n "${CFG[EMAIL_SERVER_HOST]}" ]] ;;
        *) return 0 ;;
    esac
}

# looks_placeholder KEY VALUE  -- true for upstream sample values
looks_placeholder() {
    local k=$1 v=$2 up=""
    [[ -z "$v" ]] && return 0
    [[ -n "$UPSTREAM_DIR" && -f "$UPSTREAM_DIR/base-working-files/.env" ]] \
        && up=$(env_get "$UPSTREAM_DIR/base-working-files/.env" "$k" || true)
    [[ -n "$up" && "$v" == "$up" ]] && return 0
    [[ "$v" == "$SECRET_UNSET" || "$v" == *1234567890abcdef* || "$v" == *01234567890abcdef* || "$v" == \<*\> \
       || "$v" == "email-password-here" ]] && return 0
    return 1
}

# secrets_import_env FILE -- pull real (non-placeholder) secret values from an existing .env
secrets_import_env() {
    local f=$1 k v n=0
    [[ -f "$f" ]] || return 0
    for k in "${SECRET_KEYS[@]}"; do
        secret_is_set "$k" && continue
        v=$(env_get "$f" "$k" || true)
        if [[ -n "$v" ]] && ! looks_placeholder "$k" "$v"; then
            SECRETS[$k]=$v; n=$((n + 1)); log_info "Imported $k from existing $(basename "$f")"
        fi
    done
    (( n > 0 )) && log_ok "Imported $n secret(s) from $f"
    return 0
}

# secrets_init -- import, generate, and prompt for anything missing; then save
# ensure_generated_secrets -- secrets added by newer versions (e.g. CROWDSEC_BOUNCER_KEY) are generated on apply,
# so an existing install does not need a full reinstall. PostgreSQL is left to secrets_init (it may need the old one).
ensure_generated_secrets() {
    local k changed=0
    for k in "${SECRET_GENERATED[@]}"; do
        [[ "$k" == POSTGRESQL_PASSWORD ]] && continue
        secret_is_set "$k" && continue
        case "$k" in
            AUTHENTIK_SECRET_KEY)    SECRETS[$k]=$(gen_hex 48) ;;
            HEADPLANE_COOKIE_SECRET) SECRETS[$k]=$(gen_hex 16) ;;
            AUTHENTIK_BOOTSTRAP_PASSWORD) SECRETS[$k]=$(gen_hex 12) ;;
            *)                       SECRETS[$k]=$(gen_hex 32) ;;
        esac
        log_ok "Generated $k (new in this version; stored once)"; changed=1
    done
    (( changed )) && save_secrets
    return 0
}

secrets_init() {
    load_secrets
    local k v changed=0
    if [[ -n "$FOLDER_FOR_YAML" && -f "$FOLDER_FOR_YAML/.env" ]]; then
        local before=${#SECRETS[@]}
        secrets_import_env "$FOLDER_FOR_YAML/.env"
        (( ${#SECRETS[@]} != before )) && changed=1
    fi
    if [[ -n "$LEGACY_ENV" && -f "$LEGACY_ENV" && "$LEGACY_ENV" != "$FOLDER_FOR_YAML/.env" ]]; then
        local before2=${#SECRETS[@]}
        secrets_import_env "$LEGACY_ENV"
        (( ${#SECRETS[@]} != before2 )) && changed=1
    fi
    if ! secret_is_set POSTGRESQL_PASSWORD && [[ -f "$FOLDER_FOR_DATA/postgresql/PG_VERSION" ]]; then
        log_warn "An initialised PostgreSQL exists in $FOLDER_FOR_DATA/postgresql but no password was found to import."
        log_warn "A new password will NOT match it. Enter the existing one now (Enter = generate new anyway)."
        ask_secret v "Existing POSTGRESQL_PASSWORD"
        [[ -n "$v" ]] && { SECRETS[POSTGRESQL_PASSWORD]=$v; changed=1; }
    fi
    for k in "${SECRET_GENERATED[@]}"; do
        if ! secret_is_set "$k"; then
            case "$k" in
                POSTGRESQL_PASSWORD)     SECRETS[$k]=$(gen_hex 24) ;;
                AUTHENTIK_SECRET_KEY)    SECRETS[$k]=$(gen_hex 48) ;;
                HEADPLANE_COOKIE_SECRET) SECRETS[$k]=$(gen_hex 16) ;;
                SECRET_ENCRYPTION_KEY)   SECRETS[$k]=$(gen_hex 32) ;;   # Homarr 1.x: 64 hex chars
                CROWDSEC_BOUNCER_KEY)    SECRETS[$k]=$(gen_hex 32) ;;   # Traefik bouncer <-> CrowdSec LAPI
                STATUSBOARD_CROWDSEC_KEY) SECRETS[$k]=$(gen_hex 32) ;;  # the board reads decisions with its own key
                ABS_OIDC_CLIENT_SECRET)  SECRETS[$k]=$(gen_hex 32) ;;   # Audiobookshelf <-> Authentik (OpenID Connect)
                AUTHENTIK_BOOTSTRAP_PASSWORD) SECRETS[$k]=$(gen_hex 12) ;;   # akadmin, only when Authentik is first set up
            esac
            log_ok "Generated $k (stored once; reused on every run)"; changed=1
        fi
    done
    local -a prompt_keys=("${SECRET_PROMPTED[@]}")
    [[ "${CFG[VPN_TYPE]}" == wireguard ]] && prompt_keys+=("${SECRET_WIREGUARD[@]}")
    for k in "${prompt_keys[@]}"; do
        secret_is_set "$k" && continue
        secret_needed "$k" || continue
        [[ "$k" == PLEX_CLAIM ]] && log_info "PLEX_CLAIM: get one at https://plex.tv/claim (valid ~4 minutes, first Plex start only)."
        if [[ "$k" == TAILSCALE_AUTHKEY ]]; then
            if [[ "${CFG[TAILSCALE_CONTROL]}" == headscale ]]; then
                log_info "TAILSCALE_AUTHKEY: after Headscale runs, create one with: docker exec headscale headscale preauthkeys create --user <user> --reusable"
            else
                log_info "TAILSCALE_AUTHKEY: create a reusable key at https://login.tailscale.com/admin/settings/keys"
            fi
        fi
        ask_secret v "$k (Enter to skip)"
        if [[ -n "$v" ]]; then SECRETS[$k]=$v; changed=1; fi
    done
    for k in "${SECRET_REQUIRED[@]}"; do
        if ! secret_is_set "$k"; then
            [[ "${SECRETS[$k]:-}" == "$SECRET_UNSET" ]] || changed=1
            SECRETS[$k]=$SECRET_UNSET
            if secret_needed "$k"; then
                log_warn "$k is not set (placeholder '$SECRET_UNSET' used so compose validates). Set it via the Secrets menu."
            fi
        fi
    done
    (( changed )) && save_secrets
    [[ -f "$SECRETS_FILE" ]] || save_secrets
    return 0
}

# -----------------------------------------------------------------------------
# .ENV FILE HELPERS
# -----------------------------------------------------------------------------
env_parse_value() {
    local v=${1%$'\r'}
    if [[ "$v" == \'* ]]; then
        v=${v#\'}; v=${v%%\'*}
    elif [[ "$v" == \"* ]]; then
        v=${v#\"}; v=${v%%\"*}
    else
        v=${v%%[[:space:]]#*}
        v="${v%"${v##*[![:space:]]}"}"
    fi
    printf '%s' "$v"
}

env_get() {   # env_get FILE KEY
    local line
    line=$(grep -m1 -E "^${2}=" "$1" 2>/dev/null) || return 1
    env_parse_value "${line#*=}"
}

env_format_value() {
    local v=$1 re='^[A-Za-z0-9_./:@,+=%-]*$'
    if [[ "$v" =~ $re ]]; then printf '%s' "$v"
    elif [[ "$v" != *"'"* ]]; then printf "'%s'" "$v"
    else return 1
    fi
}

# env_set FILE KEY VALUE  -- replace first KEY= line (dropping duplicates), move any
# inline comment to its own line above, or append if missing.
env_set() {
    local file=$1 key=$2 val=$3 fmt tmp
    fmt=$(env_format_value "$val") || { log_error "Value for $key contains a single quote; not supported in .env (use SECRETS_MODE=vault)."; return 1; }
    if (( DRY_RUN )); then _log_file DRYRUN "env_set $key in $file"; return 0; fi
    tmp=$(mktemp "${file}.XXXXXX")
    MS_K="$key" MS_NV="$key=$fmt" awk '
        BEGIN { k = ENVIRON["MS_K"]; nv = ENVIRON["MS_NV"]; done = 0 }
        index($0, k "=") == 1 {
            if (!done) {
                line = $0; sub(/\r$/, "", line)
                rest = substr(line, length(k) + 2); c = ""
                if (rest !~ /^["\047]/) { i = match(rest, /[ \t]+#/); if (i > 0) c = substr(rest, i) }
                if (c != "") { sub(/^[ \t]+/, "", c); print c }
                print nv; done = 1
            }
            next
        }
        { print }
        END { if (!done) print nv }' "$file" >"$tmp"
    chmod --reference="$file" "$tmp"; chown --reference="$file" "$tmp"
    mv -f "$tmp" "$file"
}

env_keys() { sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$1"; }

# -----------------------------------------------------------------------------
# UPSTREAM (pinned, cached, overridable)
# -----------------------------------------------------------------------------
is_full_sha() { [[ "$1" =~ ^[0-9a-f]{40}$ ]]; }

fetch_upstream() {
    local ref=${CFG[UPSTREAM_REF]} repo=${CFG[UPSTREAM_REPO]} variant=${CFG[UPSTREAM_VARIANT]} tmp sum
    if [[ -n "$UPSTREAM_DIR" && -f "$UPSTREAM_DIR/$variant/docker-compose.yaml" ]]; then return 0; fi
    UPSTREAM_DIR="$MS_STATE_DIR/upstream/$ref"
    if is_full_sha "$ref" && [[ -f "$UPSTREAM_DIR/.complete" ]]; then
        log_ok "Upstream $repo@${ref:0:12} (cached)"; return 0
    fi
    is_full_sha "$ref" || log_warn "UPSTREAM_REF '$ref' is not a pinned commit SHA; content can change between runs."
    log_info "Downloading $repo@$ref ..."
    tmp=$(mktemp -d)
    if curl -fsSL --retry 3 --connect-timeout 15 -o "$tmp/src.tgz" "https://github.com/$repo/archive/$ref.tar.gz"; then
        sum="sha256 $(sha256sum "$tmp/src.tgz" | awk '{print substr($1, 1, 16)}')..."
        mkdir -p "$tmp/x"
        tar -xzf "$tmp/src.tgz" -C "$tmp/x" --strip-components=1 --no-same-owner --no-same-permissions
    elif command -v git >/dev/null 2>&1; then
        log_warn "Tarball download failed; falling back to git clone"
        git -c advice.detachedHead=false clone --quiet --filter=blob:none --no-checkout \
            "https://github.com/$repo.git" "$tmp/x" \
            && git -C "$tmp/x" -c advice.detachedHead=false checkout --quiet "$ref" \
            || { rm -rf "$tmp"; die "git clone/checkout of $repo@$ref failed"; }
        sum="git $(git -C "$tmp/x" rev-parse HEAD | cut -c1-12)"
        rm -rf "$tmp/x/.git"
    else
        rm -rf "$tmp"; die "Download failed: https://github.com/$repo/archive/$ref.tar.gz (and git not installed)"
    fi
    [[ -f "$tmp/x/$variant/docker-compose.yaml" && -f "$tmp/x/base-working-files/.env" ]] \
        || { rm -rf "$tmp"; die "Upstream $ref has no $variant/docker-compose.yaml or base-working-files/.env"; }
    if (( DRY_RUN )); then
        UPSTREAM_DIR="$tmp/x"; log_info "[dry-run] upstream staged in $UPSTREAM_DIR (not cached)"
    else
        mkdir -p "$MS_STATE_DIR/upstream"; chmod 750 "$MS_STATE_DIR"
        rm -rf "$UPSTREAM_DIR"; mv "$tmp/x" "$UPSTREAM_DIR"; rm -rf "$tmp"
        printf '%s\n' "$sum" >"$UPSTREAM_DIR/.complete"
    fi
    log_ok "Upstream $repo@${ref:0:12} fetched ($sum)"
    check_upstream_drift
}

# Warn when upstream restart.sh's folder layout no longer matches what this script creates.
check_upstream_drift() {
    local rs="$UPSTREAM_DIR/base-working-files/restart.sh" line
    [[ -f "$rs" ]] || { log_warn "Upstream restart.sh missing; folder-layout drift check skipped."; return 0; }
    line=$(grep -m1 -o 'mkdir -p \$FOLDER_FOR_DATA/{.*}' "$rs" | sed 's/^mkdir -p \$FOLDER_FOR_DATA\///') || true
    if [[ "$line" != "$DATA_BRACE" ]]; then
        log_warn "Upstream data-folder layout differs from this installer's list. Review DATA_SUBDIRS:"
        log_warn "  upstream: ${line:-<not found>}"
    fi
    return 0
}

state_get() { cat "$MS_STATE_DIR/$1" 2>/dev/null || true; }
state_set() { (( DRY_RUN )) && return 0; mkdir -p "$MS_STATE_DIR"; printf '%s\n' "$2" >"$MS_STATE_DIR/$1"; }

# -----------------------------------------------------------------------------
# PREFLIGHT / DOCKER ENGINE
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
    [[ -f "$CONF_FILE" ]] && chmod 600 "$CONF_FILE"
    detect_os
    local arch; arch=$(dpkg --print-architecture)
    [[ "$arch" == amd64 || "$arch" == arm64 ]] || die "Unsupported architecture: $arch"
    log_ok "OS: $OS_ID $OS_CODENAME ($arch)"
    local -a need=() c
    for c in curl tar openssl ip awk sed base64 flock sha256sum; do command -v "$c" >/dev/null 2>&1 || need+=("$c"); done
    if (( ${#need[@]} )); then
        log_warn "Missing tools: ${need[*]} -- installing base packages"
        run_logged apt-get update
        run_logged apt-get install -y ca-certificates curl tar openssl iproute2 gawk sed coreutils util-linux
    fi
    local avail parent=${CFG[FOLDER_FOR_DATA]}
    while [[ ! -d "$parent" ]]; do parent=$(dirname "$parent"); done
    avail=$(df -Pk "$parent" | awk 'NR==2 {print int($4/1024/1024)}')
    (( avail >= 20 )) || log_warn "Only ${avail} GiB free under $parent; images alone need ~15 GiB."
    log_ok "Free space under $parent: ${avail} GiB"
    if ! have_docker; then
        log_info "Docker is not installed yet; it is installed (with Compose v2.24.4+) after the settings."
    elif compose_version_ok; then
        log_ok "Docker Compose $(compose_version)"
    else
        log_warn "Docker Compose $(compose_version) is older than v2.24.4 (needed for '!override'); it is updated with Docker below."
    fi
}

compose_version() {   # empty when Docker/Compose is not installed yet (never fails)
    have_docker || return 0
    local v; v=$(docker compose version --short 2>/dev/null) || v=""
    printf '%s' "${v#v}"
}
compose_version_ok() {   # true when Compose understands the !override YAML tag (v2.24.4+)
    local v; v=$(compose_version)
    [[ -n "$v" ]] || return 1
    [[ "$(printf '%s\n%s\n' 2.24.4 "$v" | sort -V | head -n1)" == 2.24.4 ]]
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
    if [[ -n "${CFG[EXTRA_PACKAGES]// /}" ]]; then
        local -a extra; read -ra extra <<<"${CFG[EXTRA_PACKAGES]}"
        local -a missing=() p
        for p in "${extra[@]}"; do dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p"); done
        (( ${#missing[@]} )) && run_logged apt-get install -y "${missing[@]}"
        log_ok "Extra packages present: ${extra[*]}"
    fi
    (( DRY_RUN )) || docker_up || die "Docker daemon is not running (systemctl status docker)."
    if ! (( DRY_RUN )) && ! compose_version_ok; then
        log_warn "Docker Compose $(compose_version) is too old for this installer; updating docker-compose-plugin"
        run_logged apt-get install -y --only-upgrade docker-compose-plugin || true
        compose_version_ok || die "Docker Compose v2.24.4+ is required (have $(compose_version)). Install it from Docker's repository."
    fi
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
                                          --shell /usr/sbin/nologin --comment "MediaStack service account")
        [[ -n "$gid" ]] && gargs+=(--gid "$gid")
        [[ -n "$uid" ]] && uargs+=(--uid "$uid")
        getent group "$u" >/dev/null || run groupadd "${gargs[@]}" "$u"
        run useradd "${uargs[@]}" --gid "$u" "$u"
        log_ok "Created system account '$u' (nologin, no home, not in docker group)"
    fi
    if has_line docker "$(id -nG "$u" 2>/dev/null | tr " " "\n")"; then
        log_warn "'$u' is in the docker group (root-equivalent). It does not need to be; consider: gpasswd -d $u docker"
    fi
    if [[ "${CFG[ADMIN_DOCKER_GROUP]}" == yes && "$REAL_USER" != root ]]; then
        if has_line docker "$(id -nG "$REAL_USER" 2>/dev/null | tr " " "\n")"; then
            log_ok "Admin '$REAL_USER' already in docker group"
        else
            run usermod -aG docker "$REAL_USER"
            log_warn "Added '$REAL_USER' to the docker group (root-equivalent). Takes effect at next login."
        fi
    fi
    resolve_runtime
}

# -----------------------------------------------------------------------------
# DEPLOY FILES INTO FOLDER_FOR_YAML
# -----------------------------------------------------------------------------
backup_file() {   # backup_file FILE BACKUPDIR
    [[ -f "$1" ]] || return 0
    run mkdir -p "$2"
    run cp -a "$1" "$2/"
}

replace_in_files() {   # replace_in_files OLD NEW FILE...  (literal, idempotent)
    local raw=$1 to=$2 old new f n=0; old=$(sed_escape "$1"); new=$(sed_escape "$2"); shift 2
    [[ -n "$raw" && "$raw" != "$to" ]] || return 0
    for f in "$@"; do
        [[ -f "$f" ]] || continue
        if grep -qF -- "$raw" "$f" 2>/dev/null; then run sed -i "s/${old}/${new}/g" "$f"; n=$((n + 1)); fi
    done
    (( n )) && _log_file INFO "replaced '$raw' in $n file(s)"
    return 0
}

deploy_files() {
    log_step "Deploying MediaStack files to $FOLDER_FOR_YAML"
    local ref=${CFG[UPSTREAM_REF]} prev upgrade=0 bdir name src dest f
    local domain=${CFG[DOMAIN]} prev_domain
    prev=$(state_get deployed_ref)
    prev_domain=$(state_get deployed_domain)
    [[ -n "$prev" && "$prev" != "$ref" ]] && upgrade=1
    bdir="$FOLDER_FOR_YAML/.backup/$(date +%F_%H-%M-%S)"
    run mkdir -p "$FOLDER_FOR_YAML"
    run chmod 750 "$FOLDER_FOR_YAML"
    (( upgrade )) && log_info "Upstream ref changed ${prev:0:12} -> ${ref:0:12}: refreshing upstream files (backups in $bdir)"

    local -a fresh=()
    # docker-compose.yaml always tracks the pinned ref (local changes belong in an override)
    src="$UPSTREAM_DIR/${CFG[UPSTREAM_VARIANT]}/docker-compose.yaml"; dest="$FOLDER_FOR_YAML/docker-compose.yaml"
    if [[ ! -f "$dest" ]] || ! cmp -s "$src" "$dest"; then
        backup_file "$dest" "$bdir"
        run install -m 640 -o root -g root "$src" "$dest"
        log_ok "docker-compose.yaml (${CFG[UPSTREAM_VARIANT]} @ ${ref:0:12})"
    fi
    for src in "$UPSTREAM_DIR"/base-working-files/*; do
        [[ -f "$src" ]] || continue
        name=$(basename "$src")
        [[ "$name" == README.md ]] && continue
        if in_list "$name" "${UPSTREAM_SCRIPTS[@]}"; then
            dest="$FOLDER_FOR_YAML/$name.upstream"
            run install -m 644 -o root -g root "$src" "$dest"
            continue
        fi
        dest="$FOLDER_FOR_YAML/$name"
        if [[ ! -f "$dest" ]] || (( upgrade )); then
            if [[ -f "$dest" ]] && ! cmp -s "$src" "$dest"; then backup_file "$dest" "$bdir"; fi
            run install -m 640 -o root -g root "$src" "$dest"
            fresh+=("$dest")
        fi
    done
    (( ${#fresh[@]} )) && log_ok "Copied ${#fresh[@]} upstream working file(s)"

    # Placeholder substitution (idempotent, every deploy). Domain/IP changes rewrite old -> new.
    local -a dfiles=() hfiles=()
    local ip prev_ip; ip=$(eff_local_ip); prev_ip=$(state_get deployed_ip)
    for f in "${DOMAIN_FILES[@]}"; do dfiles+=("$FOLDER_FOR_YAML/$f"); done
    for f in "$FOLDER_FOR_YAML"/*.html; do [[ -f "$f" ]] && hfiles+=("$f"); done
    if [[ -n "$prev_domain" && "$prev_domain" != "$domain" ]]; then
        log_info "Domain changed $prev_domain -> $domain: updating config files"
        replace_in_files "$prev_domain" "$domain" "${dfiles[@]}" "${hfiles[@]}"
    fi
    replace_in_files "example.com" "$domain" "${dfiles[@]}"
    replace_in_files "YOUR_DOMAIN_NAME" "$domain" "${hfiles[@]}"
    if [[ -n "$ip" ]]; then
        [[ -n "$prev_ip" && "$prev_ip" != "$ip" ]] && replace_in_files "$prev_ip" "$ip" "${hfiles[@]}"
        replace_in_files "localhost" "$ip" "${hfiles[@]}"
        replace_in_files "127.0.0.1" "$ip" "${hfiles[@]}"
    fi
    log_ok "Domain '$domain' and host IP '${ip:-?}' applied to config/bookmark files"
    # headplane cookie_secret (32 chars) from the vault
    if [[ -f "$FOLDER_FOR_YAML/headplane-config.yaml" ]] && secret_is_set HEADPLANE_COOKIE_SECRET; then
        set_headplane_cookie "$FOLDER_FOR_YAML/headplane-config.yaml"
    fi
    # Keep upstream scripts usable for env-mode users: patch their hard-coded folders.
    local -a up_scripts=("$FOLDER_FOR_YAML/restart.sh.upstream" "$FOLDER_FOR_YAML/get-apikeys.sh.upstream")
    for f in "${up_scripts[@]}"; do
        [[ -f "$f" ]] || continue
        run sed -i -E \
            -e "s#^(export )?FOLDER_FOR_YAMLS=[^ ]*#\1FOLDER_FOR_YAMLS=${FOLDER_FOR_YAML}#" \
            -e "s#^(export )?FOLDER_FOR_MEDIA=[^ ]*#\1FOLDER_FOR_MEDIA=${FOLDER_FOR_MEDIA}#" \
            -e "s#^(export )?FOLDER_FOR_DATA=[^ ]*#\1FOLDER_FOR_DATA=${FOLDER_FOR_DATA}#" \
            -e "s#^(export )?PUID=[0-9]+#\1PUID=${PUID}#" -e "s#^(export )?PGID=[0-9]+#\1PGID=${PGID}#" "$f"
    done
    write_wrappers
    state_set deployed_ref "$ref"
    state_set deployed_domain "$domain"
    state_set deployed_ip "$ip"
}

# set_headplane_cookie FILE -- secret passed via environment, never argv or log
set_headplane_cookie() {
    local f=$1 tmp
    if (( DRY_RUN )); then log_info "[dry-run] would set headplane cookie_secret from vault"; return 0; fi
    tmp=$(mktemp "${f}.XXXXXX")
    MS_V="${SECRETS[HEADPLANE_COOKIE_SECRET]}" awk '
        /^[ \t]*cookie_secret:/ { match($0, /^[ \t]*/); print substr($0, 1, RLENGTH) "cookie_secret: \"" ENVIRON["MS_V"] "\""; next }
        { print }' "$f" >"$tmp"
    if cmp -s "$tmp" "$f"; then rm -f "$tmp"; return 0; fi
    chmod --reference="$f" "$tmp"; chown --reference="$f" "$tmp"; mv -f "$tmp" "$f"
    log_ok "headplane cookie_secret set from vault"
}

write_wrappers() {
    local name action
    for name in restart.sh stop.sh create_guacamole_database.sh secure_authentik_database.sh get-apikeys.sh; do
        case "$name" in
            restart.sh)                   action="--apply" ;;
            stop.sh)                      action="--stop" ;;
            create_guacamole_database.sh) action="--helper guacamole" ;;
            secure_authentik_database.sh) action="--helper authentik-db" ;;
            get-apikeys.sh)               action="--helper apikeys" ;;
        esac
        cat <<EOF | write_file "$FOLDER_FOR_YAML/$name" 750 root:root
#!/usr/bin/env bash
# Generated by $SCRIPT_NAME v$SCRIPT_VERSION -- regenerated on every install/apply.
# Upstream original (if any) is kept alongside as $name.upstream.
if [[ \$EUID -eq 0 ]]; then exec "$MS_INSTALL_BIN" $action "\$@"; fi
exec sudo "$MS_INSTALL_BIN" $action "\$@"
EOF
    done
    log_ok "Wrappers written: restart.sh stop.sh create_guacamole_database.sh secure_authentik_database.sh get-apikeys.sh"
}

install_self() {
    [[ "$SCRIPT_PATH" == "$MS_INSTALL_BIN" ]] && return 0
    [[ -f "$MS_INSTALL_BIN" ]] && cmp -s "$SCRIPT_PATH" "$MS_INSTALL_BIN" && return 0
    run install -D -m 750 -o root -g root "$SCRIPT_PATH" "$MS_INSTALL_BIN"
    log_ok "Installer copied to $MS_INSTALL_BIN"
}

# installed_version -> SCRIPT_VERSION of the installed copy (blank when none)
installed_version() { sed -n 's/^readonly SCRIPT_VERSION="\([0-9.]*\)".*/\1/p' "$MS_INSTALL_BIN" 2>/dev/null | head -n1; }

# self_update_installed -- running a newer copy from elsewhere: refresh the installed one, so
# 'sudo mediastack-installer', the certificate timer/watcher and the push receiver use the same version
self_update_installed() {
    local iv
    [[ "$SCRIPT_PATH" == "$MS_INSTALL_BIN" || ! -f "$MS_INSTALL_BIN" ]] && return 0
    iv=$(installed_version)
    [[ -n "$iv" && "$iv" != "$SCRIPT_VERSION" ]] || return 0
    if [[ "$(printf '%s\n%s\n' "$iv" "$SCRIPT_VERSION" | sort -V | tail -n1)" == "$SCRIPT_VERSION" ]]; then
        run install -m 750 -o root -g root "$SCRIPT_PATH" "$MS_INSTALL_BIN"
        log_ok "Updated $MS_INSTALL_BIN: v$iv -> v$SCRIPT_VERSION"
    else
        log_warn "$MS_INSTALL_BIN is newer (v$iv) than this copy (v$SCRIPT_VERSION); left alone."
    fi
}

# -----------------------------------------------------------------------------
# .ENV RENDERING
# -----------------------------------------------------------------------------
readonly VAULT_NOTE="# NOTE (mediastack-installer): SECRETS_MODE=vault -- secret values are stored encrypted in /etc/mediastack/secrets.enc and injected at runtime. Blank secret values below are intentional; use the installer (or ./restart.sh wrapper) rather than plain 'docker compose'."

render_env() {
    log_step "Rendering .env"
    local envf="$FOLDER_FOR_YAML/.env" upenv="$UPSTREAM_DIR/base-working-files/.env" k v n=0
    if [[ ! -f "$envf" ]]; then
        if (( DRY_RUN )); then log_info "[dry-run] would create $envf from upstream and set managed keys"; return 0; fi
        install -m 600 -o root -g root "$upenv" "$envf"
        log_ok "Created .env from upstream template"
    fi
    (( DRY_RUN )) || sed -i 's/\r$//' "$envf"
    # Merge keys introduced upstream since this .env was created
    local -a have; mapfile -t have < <(env_keys "$envf")
    while IFS= read -r k; do
        in_list "$k" "${have[@]}" && continue
        v=$(env_get "$upenv" "$k" || true)
        if (( DRY_RUN )); then log_info "[dry-run] would add new upstream key $k"; continue; fi
        printf '\n# added from upstream %s by %s\n' "${CFG[UPSTREAM_REF]:0:12}" "$SCRIPT_NAME" >>"$envf"
        env_set "$envf" "$k" "$v"; n=$((n + 1))
    done < <(env_keys "$upenv")
    (( n )) && log_ok "Added $n new key(s) from upstream"

    for k in "${ENV_MANAGED[@]}"; do
        case "$k" in
            LOCAL_SUBNET)    v=$(eff_local_subnet) ;;
            LOCAL_DOCKER_IP) v=$(eff_local_ip) ;;
            SERVER_*)        v=${CFG[$k]}
                             # 'custom' has no server list: any filter makes Gluetun refuse to start
                             [[ "${CFG[VPN_SERVICE_PROVIDER]}" == custom ]] && v="" ;;
            *)               v=${CFG[$k]} ;;
        esac
        env_set "$envf" "$k" "$v"
    done
    env_set "$envf" PUID "$PUID"
    env_set "$envf" PGID "$PGID"
    (( DRY_RUN )) || render_port_overrides "$envf"
    # status board: DDNS view (MS_ prefix: not upstream keys)
    env_set "$envf" MS_DDNS_PROVIDER "${CFG[DDNS_PROVIDER]:-none}"
    env_set "$envf" MS_DDNS_RECORDS "${CFG[DDNS_RECORDS]}"
    env_set "$envf" MS_DDNS_URL "$(ddns_ui_url)"
    # status board: which tabs (Tailscale node / Headscale server) and Headplane's address
    env_set "$envf" MS_TS_ENABLED "$(svc_enabled tailscale && echo yes || echo no)"
    env_set "$envf" MS_HS_ENABLED "$(svc_enabled headscale && echo yes || echo no)"
    env_set "$envf" MS_HEADPLANE_URL "$(svc_enabled headplane && headplane_url || true)"
    # status board: VPN endpoint (custom) and port forwarding
    env_set "$envf" MS_VPN_ENDPOINT_IP "${CFG[VPN_ENDPOINT_IP]:-}"
    env_set "$envf" MS_VPN_ENDPOINT_PORT "${CFG[VPN_ENDPOINT_PORT]:-}"
    env_set "$envf" MS_WIREGUARD_PUBLIC_KEY "${CFG[WIREGUARD_PUBLIC_KEY]:-}"
    env_set "$envf" MS_VPN_PORT_FORWARDING "$(vpn_pf_on && echo on || echo off)"
    env_set "$envf" MS_VPN_PORT_FORWARDING_PROVIDER "${CFG[VPN_PORT_FORWARDING_PROVIDER]:-}"
    env_set "$envf" MS_VPN_PF_CAPABLE "$(vpn_pf_capable && echo yes || echo no)"
    if [[ "${CFG[VPN_SERVICE_PROVIDER]}" == protonvpn && "${CFG[VPN_SERVERS_UPDATE_PERIOD]:-off}" != off && -z "$(vpn_update_period)" ]]; then
        env_set "$envf" MS_VPN_UPDATER proton-account
    else
        env_set "$envf" MS_VPN_UPDATER "$(vpn_update_period || true)"
    fi
    env_set "$envf" MS_VPN_UPDATER_MODE "$(vpn_updates_on_host && echo host || echo gluetun)"
    vpn_normalize
    # Endpoint: only provider 'custom' takes it (for listed providers it pins a server that is often not in
    # Gluetun's list: "target IP address not found"). Upstream passes the deprecated VPN_ENDPOINT_IP/PORT names,
    # so they stay blank here and the override sets WIREGUARD_ENDPOINT_IP/PORT instead.
    env_set "$envf" VPN_ENDPOINT_IP ""
    env_set "$envf" VPN_ENDPOINT_PORT ""
    env_set "$envf" WIREGUARD_PUBLIC_KEY "$(vpn_wg_pubkey_env)"     # a listed provider brings each server's own key
    v=$(wg_addresses_usable "${CFG[WIREGUARD_ADDRESSES]:-}")
    [[ -n "$v" ]] && env_set "$envf" WIREGUARD_ADDRESSES "$v"
    if [[ "${CFG[VPN_SERVICE_PROVIDER]}" == custom && "${CFG[VPN_TYPE]}" == openvpn ]]; then
        env_set "$envf" OPENVPN_CUSTOM_CONFIG "$GLUETUN_OVPN_PATH"
    else
        env_set "$envf" OPENVPN_CUSTOM_CONFIG ""
    fi
    local a kv
    while IFS= read -r a; do
        [[ -n "$a" ]] || continue
        for kv in ${ADDON_ENV_DEFAULTS[$a]:-}; do
            if ! grep -q "^${kv%%=*}=" "$envf" 2>/dev/null; then
                if (( DRY_RUN )); then log_info "[dry-run] would add ${kv} for add-on $a"; continue; fi
                printf '\n# added for add-on %s by %s\n' "$a" "$SCRIPT_NAME" >>"$envf"
                env_set "$envf" "${kv%%=*}" "${kv#*=}"
                log_ok "Added ${kv} to .env for $a"
            fi
        done
    done < <(active_addons)

    if [[ "${CFG[SECRETS_MODE]}" == vault ]]; then
        for k in "${SECRET_KEYS[@]}"; do
            in_list "$k" "${SECRET_NON_ENV[@]}" && continue
            env_set "$envf" "$k" ""
        done
        if ! (( DRY_RUN )) && ! grep -qF "$VAULT_NOTE" "$envf"; then
            local tmp; tmp=$(mktemp "${envf}.XXXXXX")
            { printf '%s\n' "$VAULT_NOTE"; cat "$envf"; } >"$tmp"; chmod 600 "$tmp"; mv -f "$tmp" "$envf"
        fi
        log_ok ".env written (vault mode: secrets blank, injected at runtime)"
    else
        for k in "${SECRET_KEYS[@]}"; do
            in_list "$k" "${SECRET_NON_ENV[@]}" && continue
            env_set "$envf" "$k" "${SECRETS[$k]:-}"
        done
        if ! (( DRY_RUN )); then
            local tmp; tmp=$(mktemp "${envf}.XXXXXX")
            grep -vF "$VAULT_NOTE" "$envf" >"$tmp" || true; chmod 600 "$tmp"; mv -f "$tmp" "$envf"
        fi
        log_warn ".env written (env mode: secrets in plaintext, file mode 600 root)"
    fi
    run chown root:root "$envf"
    run chmod 600 "$envf"
}

# -----------------------------------------------------------------------------
# SERVICE EXCLUSION (compose profile override; upstream compose stays untouched)
# -----------------------------------------------------------------------------
readonly OVERRIDE_MARKER="# managed-by: mediastack-installer"

list_words() { local -a a; read -ra a <<<"${1//,/ }"; (( ${#a[@]} )) && printf '%s\n' "${a[@]}"; return 0; }
disabled_services() { list_words "${CFG[DISABLED_SERVICES]:-}"; }
removed_services()  { list_words "${CFG[REMOVED_SERVICES]:-}"; }
# NB: "producer | grep -q" can die of SIGPIPE under pipefail; match against captured output instead
has_line() { grep -qx -- "$1" <<<"$2"; }
is_removed()  { has_line "$1" "$(removed_services)"; }

svc_state() {   # stored state: on | disabled | removed
    if has_line "$1" "$(removed_services)"; then echo removed
    elif has_line "$1" "$(disabled_services)"; then echo disabled
    else echo on; fi
}

set_svc_state() {   # set_svc_state NAME on|disabled|removed
    local n=$1 st=$2 d r
    d=$( { disabled_services | grep -vx -- "$n" || true; } | xargs)
    r=$( { removed_services  | grep -vx -- "$n" || true; } | xargs)
    case "$st" in disabled) d="$d $n" ;; removed) r="$r $n" ;; esac
    CFG[DISABLED_SERVICES]=$(xargs <<<"$d")
    CFG[REMOVED_SERVICES]=$(xargs <<<"$r")
}

compose_services_list() {   # FILE -> service names under services:
    awk '/^services:/ {s = 1; next}
         /^[^[:space:]#]/ {s = 0}
         s && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ {sub(/^  /, ""); sub(/:.*/, ""); print}' "$1"
}

# forced_off -- services parked automatically because of other settings (never stored)
forced_off() {
    [[ "${CFG[CERT_MODE]:-letsencrypt}" != letsencrypt ]] && printf '%s\n' traefik-certs-dumper   # only reads acme.json
    return 0
}
excluded_services() { { disabled_services; removed_services; forced_off; } | awk 'NF && !seen[$0]++'; }
eff_state() {   # effective state after forced exclusions
    local st; st=$(svc_state "$1")
    if [[ "$st" == on ]] && has_line "$1" "$(forced_off)"; then echo disabled; else echo "$st"; fi
}
all_services() {   # upstream services of the selected variant + add-ons
    local f; f=$(compose_for_listing)
    [[ -n "$f" ]] && compose_services_list "$f"
    printf '%s\n' "${ADDON_SERVICES[@]}"
}
svc_exists()  { has_line "$1" "$(all_services)"; }
svc_enabled() { svc_exists "$1" && [[ "$(eff_state "$1")" == on ]]; }

# -----------------------------------------------------------------------------
# SERVICE PRESETS (chosen in the wizard; 'custom' keeps the lists as they are)
# -----------------------------------------------------------------------------
readonly PRESET_CORE_COMMON="gluetun qbittorrent sabnzbd prowlarr flaresolverr unpackerr sonarr radarr lidarr bazarr seerr homepage homarr heimdall tailscale audiobookshelf statusboard"
readonly PRESET_CORE_INTERNET="traefik traefik-certs-dumper crowdsec authentik authentic-worker postgresql valkey"
readonly PRESET_ALWAYS_REMOVED="readarr"       # retired upstream
readonly PRESET_FULL_DISABLED="whisparr"

preset_core_on() {   # services ON in the Core preset for the current settings
    local -a on extra
    read -ra on <<<"$PRESET_CORE_COMMON"
    if [[ "${CFG[ACCESS_MODE]}" == internet ]]; then read -ra extra <<<"$PRESET_CORE_INTERNET"; on+=("${extra[@]}"); fi
    case "${CFG[PLAYER]}" in jellyfin) on+=(jellyfin) ;; plex) on+=(plex) ;; *) on+=(jellyfin plex) ;; esac
    [[ "${CFG[TAILSCALE_CONTROL]}" == headscale ]] && on+=(headscale headplane)
    [[ "${CFG[DDNS_PROVIDER]:-none}" != none ]] && on+=(ddns-updater)
    printf '%s\n' "${on[@]}"
}

# sync_preset -- keep a Core/Full install in step with the preset of this version (new add-ons, DDNS on/off, ...)
sync_preset() {
    [[ "${CFG[SERVICE_PRESET]:-custom}" == custom ]] && return 0
    local d0=${CFG[DISABLED_SERVICES]} r0=${CFG[REMOVED_SERVICES]}
    apply_preset
    if [[ "${CFG[DISABLED_SERVICES]}" != "$d0" || "${CFG[REMOVED_SERVICES]}" != "$r0" ]]; then
        log_ok "Preset '${CFG[SERVICE_PRESET]}' updated: disabled now ${CFG[DISABLED_SERVICES]:-none}"
        save_config
    fi
    return 0
}

# apply_preset -- rewrite DISABLED_SERVICES / REMOVED_SERVICES from SERVICE_PRESET
apply_preset() {
    local p=${CFG[SERVICE_PRESET]:-custom} s d="" r=""
    [[ "$p" == custom ]] && return 0
    local -a all on=()
    mapfile -t all < <(all_services)
    (( ${#all[@]} > ${#ADDON_SERVICES[@]} )) || die "Service list unavailable (upstream not downloaded); cannot apply preset '$p'."
    r=$PRESET_ALWAYS_REMOVED
    case "$p" in
        full) d=$PRESET_FULL_DISABLED ;;
        core)
            mapfile -t on < <(preset_core_on)
            for s in "${all[@]}"; do
                in_list "$s" "${on[@]}" && continue
                in_list "$s" $PRESET_ALWAYS_REMOVED && continue
                d+=" $s"
            done ;;
    esac
    CFG[DISABLED_SERVICES]=$(xargs <<<"$d")
    CFG[REMOVED_SERVICES]=$(xargs <<<"$r")
    return 0
}

# -----------------------------------------------------------------------------
# DEPENDENCIES (compose depends_on + network_mode, plus links compose cannot see)
# -----------------------------------------------------------------------------
compose_deps() {   # FILE -> "service dependency" pairs
    awk '
        /^services:/ {s = 1; next}
        /^[^[:space:]#]/ {s = 0; next}
        !s {next}
        /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ {svc = $1; sub(/:$/, "", svc); dep = 0; next}
        /^    [A-Za-z_]+:/ {dep = ($1 == "depends_on:")}
        /^    network_mode:/ {if (match($0, /service:[A-Za-z0-9_.-]+/)) print svc, substr($0, RSTART + 8, RLENGTH - 8); next}
        dep && /^      [A-Za-z0-9_.-]+:[[:space:]]*$/ {d = $1; sub(/:$/, "", d); print svc, d; next}
        dep && /^      - [A-Za-z0-9_.-]+/ {print svc, $2; next}
    ' "$1"
}

soft_deps() {
    printf '%s\n' "traefik crowdsec" "traefik authentik"   # traefik-bouncer + authentik-forwardauth middlewares
    printf '%s\n' "headplane headscale"   # Headplane's health check is Headscale's; unhealthy = no Traefik route (404)
    [[ "${CFG[TAILSCALE_CONTROL]}" == headscale ]] && printf '%s\n' "tailscale headscale"
    return 0
}

# check_dependencies -> "A needs B" for each enabled service whose dependency is not enabled
check_dependencies() {
    local f s a b
    local -A en=() ex=()
    f=$(compose_for_listing)
    while IFS= read -r s; do
        [[ -n "$s" ]] || continue
        ex[$s]=1
        [[ "$(eff_state "$s")" == on ]] && en[$s]=1
    done < <(all_services)
    { [[ -n "$f" ]] && compose_deps "$f"; soft_deps; } | while read -r a b; do
        if [[ -n "${en[$a]:-}" && -n "${ex[$b]:-}" && -z "${en[$b]:-}" ]]; then printf '%s needs %s\n' "$a" "$b"; fi
    done | sort -u
    return 0
}

report_dependencies() {   # report_dependencies warn|die
    local deps l; deps=$(check_dependencies)
    [[ -z "$deps" ]] && return 0
    while IFS= read -r l; do log_warn "Dependency: $l"; done <<<"$deps"
    [[ "$1" == die ]] && die "Enable the missing services (Settings -> Services) or disable the ones that need them."
    return 0
}

# -----------------------------------------------------------------------------
# OVERRIDE FILE: add-ons, patches to upstream services, exclusions
# -----------------------------------------------------------------------------
render_addon() {   # render_addon NAME -> service body (4-space indented, no key line)
    case "$1" in
        statusboard)
            cat <<'EOF'
    # Status board: Tailscale, Gluetun and CrowdSec in one page (app source written by the installer)
    image: python:3.13-alpine
    container_name: statusboard
    restart: unless-stopped
    networks:
      - mediastack
    command: ["python", "-u", "-B", "/app/app.py"]
    read_only: true
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
    ports:
      - ${WEBUI_PORT_STATUSBOARD:?err}:8080       # LAN: read-only; changes only via https://status.<domain>
    volumes:
      - ${FOLDER_FOR_DATA:?err}/statusboard/app:/app:ro
      - ${FOLDER_FOR_DATA:?err}/statusboard/requests:/requests
      - ${FOLDER_FOR_DATA:?err}/tailscale/run:/var/run/tailscale:ro
      - ${FOLDER_FOR_DATA:?err}/ddns-updater:/ddns:ro
      - ${FOLDER_FOR_DATA:?err}/gluetun:/gluetun:ro             # server-list date, port-hook result
    environment:
      - TZ=${TIMEZONE:?err}
      - DOMAIN=${CLOUDFLARE_DNS_ZONE:?err}
      - DDNS_PROVIDER=${MS_DDNS_PROVIDER:-none}
      - DDNS_RECORDS=${MS_DDNS_RECORDS:-}
      - DDNS_URL=${MS_DDNS_URL:-}
      - DDNS_INTERNAL_URL=http://ddns-updater:${WEBUI_PORT_DDNS_UPDATER:-8000}   # its page: live status per record
      - TS_SOCKET=/var/run/tailscale/tailscaled.sock
      - GLUETUN_URL=http://gluetun:${GLUETUN_CONTROL_PORT:?err}
      - GLUETUN_API_KEY=${STATUSBOARD_GLUETUN_KEY:?err}
      - CROWDSEC_LAPI=http://crowdsec:8080
      - CROWDSEC_METRICS=http://crowdsec:6060/metrics
      - CROWDSEC_BOUNCER_KEY=${STATUSBOARD_CROWDSEC_KEY:?err}   # its own key: shows as "statusboard" in cscli bouncers list
      - CROWDSEC_MACHINE_ID=statusboard
      - CROWDSEC_MACHINE_PASSWORD=${CROWDSEC_STATUSBOARD_PASSWORD:?err}
      - VPN_SERVICE_PROVIDER=${VPN_SERVICE_PROVIDER}
      - VPN_TYPE=${VPN_TYPE}
      - SERVER_COUNTRIES=${SERVER_COUNTRIES}
      - SERVER_CITIES=${SERVER_CITIES}
      - SERVER_HOSTNAMES=${SERVER_HOSTNAMES}
      - SERVER_REGIONS=${SERVER_REGIONS}
      - VPN_ENDPOINT_IP=${MS_VPN_ENDPOINT_IP:-}
      - VPN_ENDPOINT_PORT=${MS_VPN_ENDPOINT_PORT:-}
      - WIREGUARD_PUBLIC_KEY=${MS_WIREGUARD_PUBLIC_KEY:-}
      - VPN_PORT_FORWARDING=${MS_VPN_PORT_FORWARDING:-off}
      - VPN_PORT_FORWARDING_PROVIDER=${MS_VPN_PORT_FORWARDING_PROVIDER:-}
      - VPN_PF_CAPABLE=${MS_VPN_PF_CAPABLE:-no}
      - VPN_UPDATER=${MS_VPN_UPDATER:-off}
      - VPN_UPDATER_MODE=${MS_VPN_UPDATER_MODE:-gluetun}
      - TS_ENABLED=${MS_TS_ENABLED:-yes}
      - HS_ENABLED=${MS_HS_ENABLED:-no}
      - HEADSCALE_URL=http://headscale:8080
      - HEADSCALE_API_KEY=${STATUSBOARD_HEADSCALE_KEY:-}
      - HEADPLANE_URL=${MS_HEADPLANE_URL:-}
      - TRUSTED_PROXY_HOST=traefik
    healthcheck:
      test: ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/api/health', timeout=3)"]
      interval: 30s
      timeout: 5s
      retries: 3
    labels:
      - traefik.enable=true
      - traefik.http.routers.statusboard.service=statusboard
      - traefik.http.routers.statusboard.rule=Host(`status.${CLOUDFLARE_DNS_ZONE:?err}`)
      - traefik.http.routers.statusboard.entrypoints=secureweb
      - traefik.http.routers.statusboard.middlewares=authentik-forwardauth@file,security-headers@file,traefik-bouncer@file
      - traefik.http.services.statusboard.loadbalancer.server.scheme=http
      - traefik.http.services.statusboard.loadbalancer.server.port=8080
EOF
            ;;
        audiobookshelf)
            cat <<'EOF'
    image: ghcr.io/advplyr/audiobookshelf:latest
    container_name: audiobookshelf
    restart: unless-stopped
    networks:
      - mediastack
    user: ${PUID:?err}:${PGID:?err}           # ABS has no PUID/PGID env; run as the service account
    ports:
      - ${WEBUI_PORT_AUDIOBOOKSHELF:?err}:80
    volumes:
      - ${FOLDER_FOR_DATA:?err}/audiobookshelf/config:/config       # SQLite: keep on local disk
      - ${FOLDER_FOR_DATA:?err}/audiobookshelf/metadata:/metadata
      - ${FOLDER_FOR_MEDIA:?err}/media/audio:/audiobooks
      - ${FOLDER_FOR_MEDIA:?err}/media/podcasts:/podcasts
      - ${FOLDER_FOR_MEDIA:?err}/media/books:/books
    environment:
      - TZ=${TIMEZONE:?err}
    labels:
      - traefik.enable=true
    # ROUTERS (no Authentik forward-auth: ABS has its own login and its mobile apps use the API)
      - traefik.http.routers.audiobookshelf.service=audiobookshelf
      - traefik.http.routers.audiobookshelf.rule=Host(`audiobookshelf.${CLOUDFLARE_DNS_ZONE:?err}`)
      - traefik.http.routers.audiobookshelf.entrypoints=secureweb
      - traefik.http.routers.audiobookshelf.middlewares=security-headers@file,traefik-bouncer@file
    # SERVICES
      - traefik.http.services.audiobookshelf.loadbalancer.server.scheme=http
      - traefik.http.services.audiobookshelf.loadbalancer.server.port=80
EOF
            ;;
    esac
}

# vpn_on_block APP -> service body that puts APP inside Gluetun's network (its ports move to gluetun)
vpn_on_block() {
    printf '    # %s behind Gluetun (VPN_ROUTING): its traffic leaves through the VPN; its port is published on gluetun\n' "$1"
    printf '    network_mode: "service:gluetun"\n    networks: !reset []\n    ports: !reset []\n'
    printf '    depends_on:\n      gluetun:\n        condition: service_healthy\n        restart: true\n'
}
# vpn_off_block APP -> service body that takes APP out of Gluetun's network (own network and ports, no wait on Gluetun)
vpn_off_block() {
    local a=$1 l lines=""
    while IFS= read -r l; do
        [[ -n "$l" ]] || continue
        [[ "$(gluetun_port_owner "$l")" == "$a" ]] && lines+="${l%%[[:space:]]#*}"$'\n'
    done < <(awk -v s="  gluetun:" '$0 == s {f = 1; next} f && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ {exit}
                f && /^    [a-z_]+:/ {p = ($1 == "ports:"); next} f && p && /^      - / {print}' "$(vpn_compose)")
    printf '    # %s off the VPN (VPN_ROUTING): its own network and ports; it no longer waits for Gluetun\n' "$a"
    printf '    network_mode: !reset null\n    networks:\n      - mediastack\n'
    [[ -n "$lines" ]] && printf '    ports:\n%s' "$(printf '%s' "$lines" | sed -E 's/[[:space:]]+$//')" && printf '\n'
    # Tdarr's node finds its server at localhost inside Gluetun; off it, the two are separate containers
    [[ "$a" == tdarr-node ]] && printf '    environment:\n      - serverIP=tdarr\n'
    printf '    depends_on: !reset {}\n'
}

render_patch() {   # render_patch NAME -> body that changes an upstream service
    case "$1" in
        homarr)
            cat <<'EOF'
    # Homarr 1.x (homarr-labs) replaces the legacy ghcr.io/ajnart/homarr image used upstream
    image: ghcr.io/homarr-labs/homarr:latest
    volumes: !override
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - ${FOLDER_FOR_DATA:?err}/homarr/appdata:/appdata
    environment: !override
      - PUID=${PUID:?err}
      - PGID=${PGID:?err}
      - TZ=${TIMEZONE:?err}
      - SECRET_ENCRYPTION_KEY=${SECRET_ENCRYPTION_KEY:?err}
EOF
            ;;
        homepage)
            cat <<'EOF'
    # Homepage: reachable by IP:port too, and API keys for the widgets (from the vault; blank when not stored)
    environment:
      - HOMEPAGE_ALLOWED_HOSTS=homepage,homepage.${CLOUDFLARE_DNS_ZONE:?err},${CLOUDFLARE_DNS_ZONE:?err},localhost,localhost:${WEBUI_PORT_HOMEPAGE:?err},${LOCAL_DOCKER_IP:?err},${LOCAL_DOCKER_IP:?err}:${WEBUI_PORT_HOMEPAGE:?err}
      - HOMEPAGE_VAR_SONARR_API_TOKEN=${SONARR_API_TOKEN:-}
      - HOMEPAGE_VAR_RADARR_API_TOKEN=${RADARR_API_TOKEN:-}
      - HOMEPAGE_VAR_LIDARR_API_TOKEN=${LIDARR_API_TOKEN:-}
      - HOMEPAGE_VAR_READARR_API_TOKEN=${READARR_API_TOKEN:-}
EOF
            local tip l; tip=$(traefik_fixed_ip || true)
            if [[ -n "$tip" ]]; then
                printf '    # link checks: app hostnames go to Traefik on the stack network (same route as a browser)\n    extra_hosts:\n'
                for l in $(link_check_hostnames); do printf '      - "%s.${CLOUDFLARE_DNS_ZONE:?err}:%s"\n' "$l" "$tip"; done
            fi
            ;;
        traefik)
            printf '    # fixed address on the stack network: Homepage'"'"'s link checks reach Traefik here\n'
            printf '    networks:\n      mediastack:\n        ipv4_address: %s\n' "$(traefik_fixed_ip)"
            ;;
        ddns-updater)
            printf '    # DDNS-Updater: records from the installer (Settings -> E / status board); secrets filled in from the vault\n'
            printf '    environment:\n'
            if [[ "${CFG[DDNS_PROVIDER]}" == records && -n "$DDNS_CONFIG_RENDERED" ]]; then
                printf "      - 'CONFIG=%s'\n" "$(ddns_config_yaml_value)"
            else
                printf '      - CONFIG=\n'      # custom: <data>/ddns-updater/config.json; none / no records: nothing
            fi
            ;;
        authentik|authentic-worker)
            cat <<'EOF'
    # Authentik: first-start admin password (akadmin) and the installer's blueprints (forward auth for the domain;
    # Audiobookshelf sign-in, whose client secret the blueprint reads from MS_ABS_OIDC_CLIENT_SECRET)
    environment:
      - AUTHENTIK_BOOTSTRAP_PASSWORD=${AUTHENTIK_BOOTSTRAP_PASSWORD:?err}
EOF
            abs_oidc_on && printf '      - MS_ABS_OIDC_CLIENT_SECRET=${ABS_OIDC_CLIENT_SECRET:?err}\n'
            printf '    volumes:\n      - ${FOLDER_FOR_DATA:?err}/authentik/blueprints:/blueprints/mediastack:ro\n'
            ;;
        crowdsec)
            cat <<'EOF'
    # CrowdSec: register the Traefik bouncer's and the status board's keys; install the detection collections.
    # crowdsecurity/linux is the image's default, but <data>/crowdsec is mounted over /etc/crowdsec, so only what is
    # listed here gets installed: without it no log line passes the first parser stage (s00-raw).
    environment:
      - BOUNCER_KEY_traefik=${CROWDSEC_BOUNCER_KEY:?err}
      - BOUNCER_KEY_statusboard=${STATUSBOARD_CROWDSEC_KEY:?err}
      - COLLECTIONS=crowdsecurity/linux crowdsecurity/traefik crowdsecurity/http-cve
EOF
            ;;
        gluetun)
            printf '    # Gluetun: server-list updates / custom WireGuard endpoint / port forwarding / status board key\n    environment:\n'
            [[ -n "$(vpn_gluetun_update_period)" ]] && printf '      - UPDATER_PERIOD=%s\n' "$(vpn_gluetun_update_period)"
            if vpn_custom_wg_endpoint; then
                printf '      - WIREGUARD_ENDPOINT_IP=%s\n      - WIREGUARD_ENDPOINT_PORT=%s\n' "${CFG[VPN_ENDPOINT_IP]}" "${CFG[VPN_ENDPOINT_PORT]}"
            fi
            # (ProtonVPN account credentials are no longer given to Gluetun: the host-side update uses them per run)
            if vpn_pf_on; then
                printf '      - VPN_PORT_FORWARDING=on\n'
                [[ "${CFG[VPN_SERVICE_PROVIDER]}" == custom ]] && printf "      - 'VPN_PORT_FORWARDING_PROVIDER=%s'\n" "${CFG[VPN_PORT_FORWARDING_PROVIDER]}"
                [[ "${CFG[VPN_SERVICE_PROVIDER]}" == protonvpn ]] && printf '      - PORT_FORWARD_ONLY=on\n'
                if vpn_pf_qbt; then
                    printf '      - VPN_PORT_FORWARDING_UP_COMMAND=/bin/sh /gluetun/%s up {{PORT}} {{VPN_INTERFACE}} ${WEBUI_PORT_QBITTORRENT:?err}\n' "$PF_SCRIPT"
                    printf '      - VPN_PORT_FORWARDING_DOWN_COMMAND=/bin/sh /gluetun/%s down - - ${WEBUI_PORT_QBITTORRENT:?err}\n' "$PF_SCRIPT"
                fi
            fi
            if svc_enabled statusboard; then   # control-server API key for the status board (all routes)
                printf "      - 'HTTP_CONTROL_SERVER_AUTH_DEFAULT_ROLE={\"auth\":\"apikey\",\"apikey\":\"\${STATUSBOARD_GLUETUN_KEY:?err}\"}'\n"
            fi
            # after the environment list: ports of apps moved onto / off the VPN (VPN_ROUTING, CHROMIUM_VIA_VPN)
            local gp; gp=$(gluetun_ports_block); [[ -n "$gp" ]] && printf '%s\n' "$gp"
            ;;
        qbittorrent)
            printf '    # qBittorrent: start-up script keeping localhost login bypass on (Gluetun port hook)\n'
            printf '    volumes:\n      - ${FOLDER_FOR_DATA:?err}/%s:/custom-cont-init.d:ro\n' "$QBT_INIT_DIR_NAME"
            ;;
        chromium)
            vpn_on_block chromium
            ;;
        tailscale)
            printf '    # Tailscale: control server (TAILSCALE_CONTROL; Headscale through Traefik on the stack network) / LocalAPI socket\n'
            printf '    # for the status board / IP forwarding for the advertised subnets and exit node\n'
            local hsurl="" hstip="" tsca=0
            if [[ "${CFG[TAILSCALE_CONTROL]}" != tailscale ]]; then
                hsurl=$(headscale_login_url)
                [[ "$hsurl" == https://* ]] && hstip=$(traefik_fixed_ip 2>/dev/null || true)
                [[ -n "$hstip" && "${CFG[CERT_MODE]:-letsencrypt}" == selfsigned ]] && tsca=1
            fi
            printf '    environment:\n'
            if [[ "${CFG[TAILSCALE_CONTROL]}" == tailscale ]]; then
                printf '      - TS_EXTRA_ARGS=--hostname=exit-node --advertise-exit-node --advertise-routes=${LOCAL_SUBNET:?err},${DOCKER_SUBNET:?err}\n'
            else
                printf '      - TS_EXTRA_ARGS=--hostname=exit-node --advertise-exit-node --advertise-routes=${LOCAL_SUBNET:?err},${DOCKER_SUBNET:?err} --login-server=%s\n' "$hsurl"
            fi
            (( tsca )) && printf '      - SSL_CERT_DIR=/etc/ssl/certs:/mediastack-ca\n'   # trust the local CA too
            svc_enabled statusboard && printf '      - TS_SOCKET=/var/run/tailscale/tailscaled.sock\n'
            if svc_enabled statusboard || (( tsca )); then
                printf '    volumes:\n'
                svc_enabled statusboard && printf '      - ${FOLDER_FOR_DATA:?err}/tailscale/run:/var/run/tailscale\n'
                (( tsca )) && printf '      - %s/ca.crt:/mediastack-ca/ca.crt:ro\n' "$(tls_dir)"
            fi
            [[ -n "$hstip" ]] && printf '    extra_hosts:\n      - "%s:%s"\n' "${hsurl#https://}" "$hstip"
            printf '    sysctls:\n      - net.ipv4.ip_forward=1\n'
            if [[ -e /proc/sys/net/ipv6/conf/all/forwarding ]]; then printf '      - net.ipv6.conf.all.forwarding=1\n'; fi   # not on IPv6-less kernels
            ;;
    esac
}

is_addon() { in_list "$1" "${ADDON_SERVICES[@]}"; }
active_addons() {   # add-ons not 'removed'
    local a; for a in "${ADDON_SERVICES[@]}"; do is_removed "$a" || printf '%s\n' "$a"; done
    return 0
}
active_patches() {   # upstream services this installer modifies
    local compose=$1
    [[ -f "$compose" ]] || return 0
    VPN_COMPOSE=$compose
    if grep -qE '^  homarr:[[:space:]]*$' "$compose" && ! is_removed homarr; then echo homarr; fi
    local a
    for a in homepage authentik authentic-worker ddns-updater; do
        if grep -qE "^  ${a}:[[:space:]]*\$" "$compose" && ! is_removed "$a"; then echo "$a"; fi
    done
    if grep -qE '^  crowdsec:[[:space:]]*$' "$compose" && ! is_removed crowdsec; then echo crowdsec; fi
    if grep -qE '^  gluetun:[[:space:]]*$' "$compose" && ! is_removed gluetun \
        && { [[ -n "$(vpn_update_period)" ]] || vpn_custom_wg_endpoint || vpn_pf_on || svc_enabled statusboard \
             || [[ -n "$(vpn_moved_on)$(vpn_moved_off)" ]]; }; then echo gluetun; fi
    if grep -qE '^  chromium:[[:space:]]*$' "$compose" && grep -qE '^  gluetun:[[:space:]]*$' "$compose" && chromium_via_vpn; then echo chromium; fi
    if grep -qE '^  qbittorrent:[[:space:]]*$' "$compose" && vpn_pf_qbt; then echo qbittorrent; fi
    if grep -qE '^  traefik:[[:space:]]*$' "$compose" && [[ -n "$(traefik_fixed_ip || true)" ]]; then echo traefik; fi
    if grep -qE '^  tailscale:[[:space:]]*$' "$compose" && ! is_removed tailscale; then echo tailscale; fi
    return 0
}

render_override() {   # render_override COMPOSEFILE -> stdout
    local compose=$1 s
    VPN_COMPOSE=$compose
    local -a order=()
    local -A blk=()
    printf '%s\n' "$OVERRIDE_MARKER"
    printf '# Regenerated on every install/apply -- do not edit (a file without the marker line is left alone).\n'
    printf '# - add-on services defined by the installer (not part of upstream MediaStack)\n'
    printf '# - patches to upstream services (Homarr 1.x image, Tailscale control server, Gluetun server updates)\n'
    printf "# - disabled / removed services parked in the 'disabled' profile\n"
    while IFS= read -r s; do
        [[ -n "$s" ]] || continue
        order+=("$s"); blk[$s]="$(render_addon "$s")"$'\n'
    done < <(active_addons)
    while IFS= read -r s; do
        [[ -n "$s" ]] || continue
        order+=("$s"); blk[$s]="$(render_patch "$s")"$'\n'
    done < <(active_patches "$compose")
    # per-app VPN routing: add-ons moved onto the VPN (network and ports replaced); upstream apps moved off it
    local a
    for a in $(vpn_moved_on); do
        is_addon "$a" && [[ -n "${blk[$a]+x}" ]] || continue
        blk[$a]=$(awk '/^    networks:[[:space:]]*$/ || /^    ports:[[:space:]]*$/ {skip = 1; next}
                       skip && /^      - / {next} {skip = 0; print}' <<<"${blk[$a]}")$'\n'"$(vpn_on_block "$a")"$'\n'
    done
    for a in $(vpn_moved_off); do
        [[ -n "${blk[$a]+x}" ]] || { order+=("$a"); blk[$a]=""; }
        blk[$a]+="$(vpn_off_block "$a")"$'\n'
    done
    # Audiobookshelf's sign-in calls Authentik server to server: its name -> Traefik's fixed address (no port forward
    # needed). Behind the VPN it shares Gluetun's network, so the mapping goes on gluetun.
    local tip; tip=$(traefik_fixed_ip 2>/dev/null || true)
    if [[ -n "$tip" ]] && abs_oidc_on; then
        a=audiobookshelf; [[ "$(vpn_route audiobookshelf)" == vpn ]] && svc_enabled gluetun && a=gluetun
        if [[ -n "${blk[$a]+x}" ]]; then
            blk[$a]+="    extra_hosts:"$'\n'"      - \"$(svc_labels authentik | head -n 1).\${CLOUDFLARE_DNS_ZONE:?err}:$tip\""$'\n'
        fi
    fi
    # hostnames (SERVICE_HOSTNAMES): replace the router rule of add-ons in place, add a label line to upstream services
    local e rule line excl; excl=" $(excluded_services | xargs) "
    for e in ${CFG[SERVICE_HOSTNAMES]:-}; do
        s=${e%%=*}
        [[ "$excl" == *" $s "* ]] && continue
        if is_addon "$s"; then
            [[ -n "${blk[$s]+x}" ]] || continue
            rule=$(sed -nE "s/^[[:space:]]*- '?traefik\.http\.routers\.$s\.rule=(.*[^'[:space:]])'?[[:space:]]*\$/\1/p" <<<"${blk[$s]}" | head -n1)
            [[ -n "$rule" ]] || continue
            line=$(hostname_label_line "$s" "$rule")
            blk[$s]=$(awk -v r="traefik.http.routers.$s.rule=" -v nl="$line" 'index($0, r) {print nl; next} {print}' <<<"${blk[$s]}")$'\n'
        else
            rule=$(router_rule "$compose" "$s")
            [[ -n "$rule" ]] || { printf '# %s: no Traefik router in docker-compose.yaml; SERVICE_HOSTNAMES ignored\n' "$s"; continue; }
            line=$(hostname_label_line "$s" "$rule")
            if [[ -z "${blk[$s]+x}" ]]; then order+=("$s"); blk[$s]=""; fi
            if [[ "${blk[$s]}" == *$'\n    labels:\n'* || "${blk[$s]}" == "    labels:"$'\n'* ]]; then
                blk[$s]=$(awk -v nl="$line" '{print} /^    labels:[[:space:]]*$/ && !d {print nl; d = 1}' <<<"${blk[$s]}")$'\n'
            else
                blk[$s]+="    labels:"$'\n'"$line"$'\n'
            fi
        fi
    done
    while IFS= read -r s; do
        [[ -n "$s" ]] || continue
        if is_addon "$s"; then is_removed "$s" && continue
        elif [[ -f "$compose" ]] && ! grep -qE "^  ${s}:[[:space:]]*$" "$compose"; then
            printf '# %s: not found in docker-compose.yaml, ignored\n' "$s"; continue
        fi
        [[ -n "${blk[$s]+x}" ]] || order+=("$s")
        blk[$s]+="    profiles: [\"disabled\"]"$'\n'
    done < <(excluded_services)
    if (( ${#order[@]} == 0 )); then printf 'services: {}\n'; return 0; fi
    printf 'services:\n'
    for s in "${order[@]}"; do printf '  %s:\n%s' "$s" "${blk[$s]}"; done
    return 0
}

write_override() {
    local f="$FOLDER_FOR_YAML/docker-compose.override.yaml" compose="$FOLDER_FOR_YAML/docker-compose.yaml" body
    if [[ -f "$f" ]] && ! grep -qF "$OVERRIDE_MARKER" "$f"; then
        log_warn "$f exists and is not managed by this installer; leaving it alone (add-ons, patches and exclusions NOT applied)."
        return 0
    fi
    body=$(render_override "$compose")
    if [[ "$body" == *$'\nservices: {}' ]]; then
        [[ -f "$f" ]] && run rm -f "$f"
        log_ok "All upstream services enabled; no add-ons or patches"
        return 0
    fi
    printf '%s\n' "$body" | write_file "$f" 640 root:root
    log_ok "Add-ons: $(active_addons | xargs) | patches: $(active_patches "$compose" | xargs) | disabled: $( { disabled_services; forced_off; } | awk 'NF && !seen[$0]++' | xargs) | removed: ${CFG[REMOVED_SERVICES]:-none}$(VPN_COMPOSE=$compose; o=$(vpn_moved_off | xargs); n=$(vpn_moved_on | xargs); [[ -n "$o$n" ]] && printf ' | VPN: %s%s' "${n:+on $n}" "${o:+${n:+; }off $o}")"
    local s
    while IFS= read -r s; do
        [[ -n "$s" && -d "$FOLDER_FOR_DATA/$s" ]] && log_info "Removed service '$s' still has data in $FOLDER_FOR_DATA/$s (left in place; delete it if unwanted)"
    done < <(removed_services)
    return 0
}

# -----------------------------------------------------------------------------
# STORAGE: local | smb (CIFS: Windows/NTFS, Samba, macOS, NAS) | nfs | external
#   MEDIA may use any type. DATA may use local, nfs or external (no SMB: PostgreSQL
#   and Traefik need POSIX ownership/modes that CIFS cannot provide).
#   Managed mounts are fstab entries tagged with a marker line, so they mount at boot.
# -----------------------------------------------------------------------------
target_path()  { if [[ $1 == MEDIA ]]; then printf '%s' "$FOLDER_FOR_MEDIA"; else printf '%s' "$FOLDER_FOR_DATA"; fi; }
storage_type() { printf '%s' "${CFG[${1}_STORAGE]:-local}"; }
is_remote()    { [[ "$(storage_type "$1")" =~ ^(smb|nfs)$ ]]; }
fs_type()      { case "$(storage_type "$1")" in smb) echo cifs ;; nfs) echo nfs ;; *) echo none ;; esac; }
fstab_marker() { printf '# mediastack-installer:%s' "$1"; }
CRED_OVERRIDE=""
cred_file()    { if [[ -n "$CRED_OVERRIDE" ]]; then printf '%s' "$CRED_OVERRIDE"; else printf '%s/%s.smbcred' "$MS_CONF_DIR" "${1,,}"; fi; }
is_mounted()   { mountpoint -q "$1" 2>/dev/null; }
mounted_source() { findmnt -n -o SOURCE --mountpoint "$1" 2>/dev/null | head -n1; }
svc_run()      { setpriv --reuid="$PUID" --regid="$PGID" --clear-groups "$@"; }

normalize_remote() {   # normalize_remote TYPE VALUE
    local v=$2
    v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
    case "$1" in
        smb) v=${v//\\//}; [[ "$v" == //* ]] || v="//${v#/}" ;;
    esac
    [[ "$v" == */?* ]] && v=${v%/}
    printf '%s' "$v"
}
valid_remote() {   # valid_remote TYPE VALUE
    case "$1" in
        smb) [[ "$2" =~ ^//[^/[:space:]]+/[^/].*$ ]] ;;
        nfs) [[ "$2" =~ ^(\[[0-9A-Fa-f:]+\]|[A-Za-z0-9._-]+):/.*$ ]] ;;
        *)   return 1 ;;
    esac
}
fstab_escape() { local s=$1; s=${s//\\/\\134}; s=${s// /\\040}; s=${s//$'\t'/\\011}; printf '%s' "$s"; }

# mount_opts TARGET [fstab|test]
mount_opts() {
    local t=$1 mode=${2:-fstab} v x
    local -a o=()
    case "$(storage_type "$t")" in
        smb)
            if [[ -n "${SECRETS[${t}_SMB_USERNAME]:-}" ]]; then o+=("credentials=$(cred_file "$t")"); else o+=(guest); fi
            o+=("uid=$PUID" "gid=$PGID" file_mode=0775 dir_mode=0775 iocharset=utf8)
            v=${CFG[${t}_SMB_VERSION]:-auto}; [[ "$v" != auto ]] && o+=("vers=$v")
            ;;
        nfs)
            v=${CFG[${t}_NFS_VERSION]:-auto}; [[ "$v" != auto ]] && o+=("vers=$v")
            o+=(hard)
            ;;
    esac
    [[ "$mode" == fstab ]] && o+=(_netdev nofail x-systemd.mount-timeout=30)
    x=${CFG[${t}_MOUNT_OPTS]:-}; [[ -n "$x" ]] && o+=("$x")
    local IFS=,; printf '%s' "${o[*]}"
}

render_fstab_line() {
    printf '%s %s %s %s 0 0' "$(fstab_escape "${CFG[${1}_REMOTE]}")" "$(fstab_escape "$(target_path "$1")")" \
        "$(fs_type "$1")" "$(mount_opts "$1" fstab)"
}

fstab_current()    { awk -v m="$(fstab_marker "$1")" 'f {print; exit} $0 == m {f = 1}' "$MS_FSTAB" 2>/dev/null; }
fstab_mountpoint() { fstab_current "$1" | awk '{print $2}'; }

fstab_set() {   # fstab_set TARGET LINE|""   ("" removes the managed entry)
    local t=$1 line=$2 m tmp
    m=$(fstab_marker "$t")
    if [[ -n "$line" && "$(fstab_current "$t")" == "$line" ]]; then return 0; fi
    if [[ -z "$line" ]] && ! grep -qxF "$m" "$MS_FSTAB" 2>/dev/null; then return 0; fi
    local what=removed; [[ -n "$line" ]] && what=written
    if (( DRY_RUN )); then log_info "[dry-run] $t entry would be $what in $MS_FSTAB"; return 0; fi
    [[ -f "$MS_FSTAB.mediastack.bak" ]] || cp -a "$MS_FSTAB" "$MS_FSTAB.mediastack.bak"
    tmp=$(mktemp "$MS_FSTAB.XXXXXX")
    awk -v m="$m" '$0 == m {skip = 1; next} skip {skip = 0; next} {print}' "$MS_FSTAB" >"$tmp"
    [[ -n "$line" ]] && printf '%s\n%s\n' "$m" "$line" >>"$tmp"
    chmod 644 "$tmp"; mv -f "$tmp" "$MS_FSTAB"
    log_ok "$MS_FSTAB: $t entry $what (backup: $MS_FSTAB.mediastack.bak)"
}

storage_desc() {   # one-line summary for menus/status
    local t=$1 ty; ty=$(storage_type "$t")
    case "$ty" in
        smb|nfs) printf '%s %s' "$ty" "${CFG[${t}_REMOTE]:-<no share set>}" ;;
        *)       printf '%s' "$ty" ;;
    esac
}

ensure_storage_packages() {
    case "$1" in
        smb) command -v mount.cifs >/dev/null 2>&1 || run_logged apt-get install -y cifs-utils ;;
        nfs) command -v mount.nfs  >/dev/null 2>&1 || run_logged apt-get install -y nfs-common ;;
    esac
    return 0
}

write_smb_creds() {
    local t=$1 f; f=$(cred_file "$t")
    if [[ -z "${SECRETS[${t}_SMB_USERNAME]:-}" ]]; then [[ -f "$f" ]] && run rm -f "$f"; return 0; fi
    mkdir -p "$(dirname "$f")"
    {
        printf 'username=%s\npassword=%s\n' "${SECRETS[${t}_SMB_USERNAME]}" "${SECRETS[${t}_SMB_PASSWORD]:-}"
        [[ -n "${CFG[${t}_SMB_DOMAIN]:-}" ]] && printf 'domain=%s\n' "${CFG[${t}_SMB_DOMAIN]}"
        true
    } | write_file "$f" 600 root:root
}

stack_down_if_running() {
    docker_up || return 0
    if [[ -n "$(docker ps -q --filter "label=com.docker.compose.project=$PROJECT_NAME")" ]]; then
        log_info "Stopping the stack so the mount can change"
        run_logged compose_run down --remove-orphans
    fi
}

svc_write_test() {
    svc_run sh -c 'f="$1/.mediastack-write-test.$$"; : >"$f" && rm -f "$f"' _ "$1" 2>/dev/null
}

# storage_release TARGET -- unmount and forget a managed mount
storage_release() {
    local t=$1 mp; mp=$(fstab_mountpoint "$t")
    [[ -n "$mp" ]] || return 0
    if is_mounted "$mp"; then
        stack_down_if_running
        run umount "$mp" || log_warn "umount $mp failed (in use?)"
    fi
    fstab_set "$t" ""
    run chattr -i "$mp" 2>/dev/null || true
    [[ -f "$(cred_file "$t")" ]] && run rm -f "$(cred_file "$t")"
    run systemctl daemon-reload 2>/dev/null || true
    log_ok "$t: managed mount on $mp released"
}

storage_apply_one() {
    local t=$1 path ty line cur old_mp
    path=$(target_path "$t"); ty=$(storage_type "$t")
    case "$ty" in
        local)
            [[ -n "$(fstab_current "$t")" ]] && { log_info "$t storage set to local"; storage_release "$t"; }
            log_ok "$t: local folder $path"
            return 0 ;;
        external)
            [[ -n "$(fstab_current "$t")" ]] && storage_release "$t"
            if ! is_mounted "$path"; then
                (( DRY_RUN )) && { log_warn "[dry-run] $path is not a mountpoint"; return 0; }
                die "$t storage is 'external' but $path is not mounted. Mount it (fstab/autofs/systemd) first."
            fi
            log_ok "$t: external mount at $path ($(mounted_source "$path"))"
            return 0 ;;
        smb|nfs) ;;
        *) die "Unknown ${t}_STORAGE '$ty' (local|smb|nfs|external)" ;;
    esac
    [[ "$t" == DATA && "$ty" == smb ]] && die "SMB is not supported for app data (PostgreSQL/Traefik need POSIX permissions). Use local, nfs or external."
    [[ -n "${CFG[${t}_REMOTE]:-}" ]] || die "${t}_REMOTE is not set (Settings -> storage)."
    ensure_storage_packages "$ty"
    if [[ "$ty" == smb ]]; then write_smb_creds "$t"
    elif [[ -f "$(cred_file "$t")" ]]; then run rm -f "$(cred_file "$t")"; fi
    line=$(render_fstab_line "$t"); cur=$(fstab_current "$t"); old_mp=$(fstab_mountpoint "$t")
    if [[ -n "$cur" && "$cur" != "$line" && -n "$old_mp" ]] && is_mounted "$old_mp"; then
        log_info "$t mount definition changed; remounting"
        stack_down_if_running
        run umount "$old_mp" || die "Cannot unmount $old_mp (in use?)"
        [[ "$old_mp" != "$path" ]] && { run chattr -i "$old_mp" 2>/dev/null || true; }
    fi
    local need_mount=0
    if ! is_mounted "$path"; then
        need_mount=1
        # Guard BEFORE touching fstab: never hide real local files under the share.
        if [[ -d "$path" ]] && [[ -n "$(find "$path" -mindepth 1 -not -type d -print -quit 2>/dev/null)" ]]; then
            log_warn "$path contains files; mounting the share over it would hide them."
            if ! confirm "Mount over the existing local contents anyway (they stay on local disk, hidden)?" n; then
                log_info "To move them onto the share first:"
                log_info "  sudo $MS_INSTALL_BIN --stop"
                log_info "  sudo mkdir -p /mnt/ms-migrate && sudo mount -t $(fs_type "$t") -o <options> '${CFG[${t}_REMOTE]}' /mnt/ms-migrate"
                log_info "  sudo rsync -rltH --info=progress2 '$path/' /mnt/ms-migrate/   (add -og for NFS/no_root_squash)"
                log_info "  sudo umount /mnt/ms-migrate && sudo mv '$path' '$path.local-backup'"
                log_info "  sudo $MS_INSTALL_BIN --apply"
                die "Local files present in $path; fstab not changed."
            fi
        elif [[ -d "$path" ]] && [[ -n "$(ls -A "$path" 2>/dev/null)" ]]; then
            log_info "$path holds only empty folders (local skeleton); removing them before mounting"
            run find "$path" -mindepth 1 -depth -type d -empty -delete
        fi
    fi
    fstab_set "$t" "$line"
    run systemctl daemon-reload 2>/dev/null || true
    if (( need_mount )); then
        run mkdir -p "$path"
        # Empty + immutable mountpoint: if the share is ever missing, apps cannot fill the local disk.
        [[ -z "$(ls -A "$path" 2>/dev/null)" ]] && { run chattr +i "$path" 2>/dev/null || true; }
        run mount "$path" || die "Mounting the $t share failed. Use Settings -> T) Test to diagnose (dmesg shows the kernel reason)."
    fi
    (( DRY_RUN )) && return 0
    is_mounted "$path" || die "$path is not a mountpoint after mount."
    svc_write_test "$path" || die "Service account $PUID:$PGID cannot write to $path. Check share permissions/export options."
    log_ok "$t: $ty ${CFG[${t}_REMOTE]} on $path (writable as $PUID:$PGID)"
}

write_docker_dropin() {
    local f="$MS_DROPIN_DIR/mediastack-mounts.conf" t p
    local -a req=()
    for t in MEDIA DATA; do
        p=$(target_path "$t")
        [[ "$(storage_type "$t")" != local && "${CFG[${t}_MOUNT_REQUIRED]:-yes}" == yes ]] && req+=("$p")
    done
    if (( ${#req[@]} == 0 )); then
        if [[ -f "$f" ]]; then run rm -f "$f"; run systemctl daemon-reload 2>/dev/null || true; fi
        return 0
    fi
    local want; want=$(printf '[Unit]\n# Generated by %s: Docker waits for MediaStack storage at boot.\nRequiresMountsFor=%s\n' "$SCRIPT_NAME" "${req[*]}")
    [[ -f "$f" && "$(cat "$f")" == "$want" ]] && return 0
    run mkdir -p "$MS_DROPIN_DIR"
    printf '%s\n' "$want" | write_file "$f" 644 root:root
    run systemctl daemon-reload 2>/dev/null || true
    log_ok "Docker now waits for: ${req[*]}"
}

ensure_storage() {
    log_step "Storage"
    local t
    for t in MEDIA DATA; do storage_apply_one "$t"; done
    write_docker_dropin
}

# storage_test TARGET -- trial mount in /run, write + hardlink test as the service account
storage_test() {
    local t=$1 ty tmp cred="" opts rc=0
    ensure_config; resolve_runtime; load_secrets
    ty=$(storage_type "$t")
    log_step "Storage test: $t ($ty)"
    case "$ty" in
        local)    log_info "Local folder $(target_path "$t"); nothing to mount."; return 0 ;;
        external) if is_mounted "$(target_path "$t")"; then log_ok "Mounted from $(mounted_source "$(target_path "$t")")"
                  else log_warn "$(target_path "$t") is not mounted"; fi; return 0 ;;
    esac
    [[ "$PUID" =~ ^[0-9]+$ ]] || { log_warn "Service account not created yet; testing as root"; PUID=0; PGID=0; }
    ensure_storage_packages "$ty"
    tmp=$(mktemp -d /run/mediastack-test.XXXXXX)
    if [[ "$ty" == smb && -n "${SECRETS[${t}_SMB_USERNAME]:-}" ]]; then
        cred=$(mktemp /run/mediastack-cred.XXXXXX); chmod 600 "$cred"
        CRED_OVERRIDE=$cred write_smb_creds_to "$t" "$cred"
    fi
    opts=$(CRED_OVERRIDE=$cred mount_opts "$t" test)
    log_info "mount -t $(fs_type "$t") -o $opts ${CFG[${t}_REMOTE]} <tmp>"
    if mount -t "$(fs_type "$t")" -o "$opts" "${CFG[${t}_REMOTE]}" "$tmp"; then
        log_ok "Mounted"
        if svc_run sh -c 'cd "$1" && : >.ms-test-a && ln .ms-test-a .ms-test-b && [ "$(stat -c %h .ms-test-a)" -ge 2 ]; r=$?; rm -f .ms-test-a .ms-test-b; exit $r' _ "$tmp" 2>/dev/null; then
            log_ok "Write + hardlink as $PUID:$PGID: OK (*ARR hardlinks will work)"
        elif svc_write_test "$tmp"; then
            log_warn "Write OK but hardlinks NOT supported: *ARR apps will copy instead of hardlinking"
        else
            log_error "Service account $PUID:$PGID cannot write to the share"; rc=1
        fi
        df -h "$tmp" | sed 's/^/  /'
        umount "$tmp" || true
    else
        log_error "Mount failed. Check server/share name, credentials, protocol version (dmesg | tail)."; rc=1
    fi
    rmdir "$tmp" 2>/dev/null || true
    [[ -n "$cred" ]] && rm -f "$cred"
    return $rc
}
write_smb_creds_to() {   # TARGET FILE (no logging, used by the test)
    {
        printf 'username=%s\npassword=%s\n' "${SECRETS[${1}_SMB_USERNAME]}" "${SECRETS[${1}_SMB_PASSWORD]:-}"
        [[ -n "${CFG[${1}_SMB_DOMAIN]:-}" ]] && printf 'domain=%s\n' "${CFG[${1}_SMB_DOMAIN]}"
        true
    } >"$2"
}

# wipe_path PATH -- delete a folder; if it is a mountpoint, delete only its contents
wipe_path() {
    local p=$1
    safe_path "$p" || die "Refusing to delete unsafe path '$p'"
    [[ -e "$p" ]] || return 0
    if is_mounted "$p"; then run find "$p" -mindepth 1 -delete
    else run chattr -i "$p" 2>/dev/null || true; run rm -rf -- "$p"; fi
}

# -----------------------------------------------------------------------------
# FOLDERS / PERMISSIONS / APP CONFIG FILES (storage-aware)
# -----------------------------------------------------------------------------
make_dirs() {   # make_dirs TARGET DIR...
    local t=$1; shift
    if run mkdir -p "$@" 2>/dev/null; then return 0; fi
    [[ "$(storage_type "$t")" == local ]] && die "Cannot create folders under $(target_path "$t")"
    log_info "mkdir as root refused on $(storage_type "$t") storage (root_squash?); retrying as $PUID:$PGID"
    run svc_run mkdir -p "$@"
}

ensure_folders() {
    log_step "Folders and permissions"
    [[ "$PUID" =~ ^[0-9]+$ ]] || { (( DRY_RUN )) && { log_info "[dry-run] service account not created yet; skipping folders"; return 0; }; die "Service account UID unknown"; }
    local d top dty mty
    dty=$(storage_type DATA); mty=$(storage_type MEDIA)
    local -a ddirs=() mdirs=() rem=()
    mapfile -t rem < <(removed_services)
    for d in "${DATA_SUBDIRS[@]}"; do
        top=${d%%/*}
        (( ${#rem[@]} )) && in_list "$top" "${rem[@]}" && continue
        ddirs+=("$FOLDER_FOR_DATA/$d")
    done
    for d in "${EXTRA_DATA_SUBDIRS[@]}"; do
        top=${d%%/*}
        (( ${#rem[@]} )) && in_list "$top" "${rem[@]}" && continue
        ddirs+=("$FOLDER_FOR_DATA/$d")
    done
    for d in "${MEDIA_SUBDIRS[@]}"; do mdirs+=("$FOLDER_FOR_MEDIA/$d"); done
    local a
    while IFS= read -r a; do
        [[ -n "$a" ]] || continue
        for d in ${ADDON_DATA_DIRS[$a]:-};  do ddirs+=("$FOLDER_FOR_DATA/$d"); done
        for d in ${ADDON_MEDIA_DIRS[$a]:-}; do in_list "$FOLDER_FOR_MEDIA/$d" "${mdirs[@]}" || mdirs+=("$FOLDER_FOR_MEDIA/$d"); done
    done < <(active_addons)
    local -a mtop=("$FOLDER_FOR_MEDIA"/{media,usenet,torrents,filebot})
    make_dirs DATA "$FOLDER_FOR_DATA" "${ddirs[@]}"
    make_dirs MEDIA "$FOLDER_FOR_MEDIA" "${mdirs[@]}"

    # --- App data
    if [[ "$dty" == local ]]; then
        run chown -R "$PUID:$PGID" "$FOLDER_FOR_DATA"
        run find "$FOLDER_FOR_DATA" -maxdepth 2 -path "$FOLDER_FOR_DATA/postgresql" -prune -o -type d -exec chmod 2775 {} +
    else
        run chown -R "$PUID:$PGID" "$FOLDER_FOR_DATA" 2>/dev/null \
            || log_warn "Could not chown app data on $dty storage (root_squash?). The export must map writes to $PUID:$PGID."
        run find "$FOLDER_FOR_DATA" -maxdepth 2 -path "$FOLDER_FOR_DATA/postgresql" -prune -o -type d -user "$PUID" -exec chmod 2775 {} + 2>/dev/null || true
    fi
    if [[ -d "$FOLDER_FOR_DATA/seerr" ]] || (( DRY_RUN )); then
        # seerr runs as internal UID 1000 and ignores PUID/PGID (upstream note)
        run chown -R 1000:1000 "$FOLDER_FOR_DATA/seerr" 2>/dev/null \
            || log_warn "seerr needs $FOLDER_FOR_DATA/seerr owned by UID 1000; set that on the storage server."
    fi
    if [[ "$FOLDER_FOR_YAML" == "$FOLDER_FOR_DATA" || "$FOLDER_FOR_YAML" == "$FOLDER_FOR_DATA"/* ]]; then
        log_warn "Compose folder is inside app data (legacy layout); keeping its files root-owned. A separate folder is recommended."
        run find "$FOLDER_FOR_YAML" -maxdepth 1 -type f -exec chown root:root {} + 2>/dev/null || true
        run chmod 600 "$FOLDER_FOR_YAML/.env"
    fi

    # --- Media
    case "$mty" in
        smb)
            log_ok "Media on SMB: owner/modes come from the mount (uid=$PUID gid=$PGID 0775)" ;;
        local)
            local cur; cur=$(stat -c %u "$FOLDER_FOR_MEDIA" 2>/dev/null || echo "$PUID")
            if [[ "${CFG[CHOWN_MEDIA_RECURSIVE]}" == yes ]]; then
                run chown -R "$PUID:$PGID" "$FOLDER_FOR_MEDIA"
            elif [[ "$cur" != "$PUID" ]] && confirm "Media folder is owned by uid $cur, not $PUID. Re-own the whole library now (can take a while)?" n; then
                run chown -R "$PUID:$PGID" "$FOLDER_FOR_MEDIA"
            else
                run chown "$PUID:$PGID" "$FOLDER_FOR_MEDIA" "${mdirs[@]}" "${mtop[@]}"
            fi
            run chmod 2775 "$FOLDER_FOR_MEDIA" "${mdirs[@]}" "${mtop[@]}" ;;
        *)
            if [[ "${CFG[CHOWN_MEDIA_RECURSIVE]}" == yes ]]; then
                run chown -R "$PUID:$PGID" "$FOLDER_FOR_MEDIA" 2>/dev/null || log_warn "Recursive chown refused by $mty storage"
            else
                run chown "$PUID:$PGID" "$FOLDER_FOR_MEDIA" "${mdirs[@]}" "${mtop[@]}" 2>/dev/null \
                    || log_warn "chown refused by $mty storage (root_squash?); folders must be writable by $PUID:$PGID"
            fi
            run chmod 2775 "$FOLDER_FOR_MEDIA" "${mdirs[@]}" "${mtop[@]}" 2>/dev/null || true ;;
    esac
    if [[ "$dty" != local ]] && has_line audiobookshelf "$(active_addons)"; then
        log_warn "Audiobookshelf keeps a SQLite DB in $FOLDER_FOR_DATA/audiobookshelf/config; its docs warn against network storage."
    fi
    log_ok "Data: $FOLDER_FOR_DATA ($dty)  Media: $FOLDER_FOR_MEDIA ($mty)  owner $PUID:$PGID"
}

# put_file SRC DST MODE -- as root, or (on squashed NFS) streamed in as the service account
put_file() {
    local src=$1 dst=$2 mode=$3
    run install -m "$mode" -o "$PUID" -g "$PGID" "$src" "$dst" 2>/dev/null && return 0
    (( DRY_RUN )) && return 0
    svc_run sh -c 'cat >"$1" && chmod "$2" "$1"' _ "$dst" "$mode" <"$src"
}

# render_authentik_blueprint -> Authentik blueprint: one domain-level forward-auth proxy provider for
# https://auth.<zone> (cookie domain <zone>), the "Authentik" application, and the embedded outpost serving it with
# the right authentik_host (otherwise it redirects browsers to http://0.0.0.0:9000).
render_authentik_blueprint() {
    local z authhost; z=$(tls_zone); authhost=$(svc_host authentik)
    cat <<EOF
# Managed by $SCRIPT_NAME -- rewritten on every apply; Authentik re-applies it when it changes.
version: 1
metadata:
  name: MediaStack forward auth
  labels:
    blueprints.goauthentik.io/description: "Domain-level forward auth for *.${z} through Traefik"
entries:
  - model: authentik_providers_proxy.proxyprovider
    id: mediastack-provider
    identifiers:
      name: Provider for Authentik
    attrs:
      mode: forward_domain
      external_host: https://${authhost}
      cookie_domain: ${z}
      authorization_flow: !Find [authentik_flows.flow, [slug, default-provider-authorization-explicit-consent]]
      authentication_flow: !Find [authentik_flows.flow, [slug, default-authentication-flow]]
      invalidation_flow: !Find [authentik_flows.flow, [slug, default-provider-invalidation-flow]]
  - model: authentik_core.application
    identifiers:
      slug: authentik
    attrs:
      name: Authentik
      provider: !KeyOf mediastack-provider
      meta_launch_url: https://${authhost}
      open_in_new_tab: false
  - model: authentik_outposts.outpost
    identifiers:
      managed: goauthentik.io/outposts/embedded
    attrs:
      providers:
        - !KeyOf mediastack-provider
      config:
        authentik_host: https://${authhost}/
        authentik_host_insecure: false
        authentik_host_browser: ""
EOF
}

# -----------------------------------------------------------------------------
# AUDIOBOOKSHELF SIGN-IN THROUGH AUTHENTIK (OpenID Connect)
#   Authentik side: a blueprint with an OAuth2 provider + application (client secret from the vault, via !Env).
#   Audiobookshelf side: its auth settings, set through its API with an admin API key (ABS_API_KEY, helper 8 -> A).
# -----------------------------------------------------------------------------
readonly ABS_OIDC_CLIENT_ID="mediastack-audiobookshelf"
abs_oidc_on() { svc_enabled audiobookshelf && svc_enabled authentik && svc_enabled traefik; }
abs_lan_url() { printf 'http://%s:%s' "$(eff_local_ip)" "$(env_get "$FOLDER_FOR_YAML/.env" WEBUI_PORT_AUDIOBOOKSHELF 2>/dev/null || echo 13378)"; }
render_abs_blueprint() {
    local a h; a=$(svc_host authentik); h=$(svc_host audiobookshelf)
    cat <<EOF
# Managed by $SCRIPT_NAME -- rewritten on every apply; Authentik re-applies it when it changes.
version: 1
metadata:
  name: MediaStack Audiobookshelf sign-in
  labels:
    blueprints.goauthentik.io/description: "OpenID Connect for Audiobookshelf (https://${h})"
entries:
  - model: authentik_providers_oauth2.oauth2provider
    id: abs-provider
    identifiers:
      name: Provider for Audiobookshelf
    attrs:
      client_type: confidential
      client_id: ${ABS_OIDC_CLIENT_ID}
      client_secret: !Env MS_ABS_OIDC_CLIENT_SECRET
      authorization_flow: !Find [authentik_flows.flow, [slug, default-provider-authorization-implicit-consent]]
      invalidation_flow: !Find [authentik_flows.flow, [slug, default-provider-invalidation-flow]]
      signing_key: !Find [authentik_crypto.certificatekeypair, [name, authentik Self-signed Certificate]]
      sub_mode: hashed_user_id
      include_claims_in_id_token: true
      property_mappings:
        - !Find [authentik_providers_oauth2.scopemapping, [managed, goauthentik.io/providers/oauth2/scope-openid]]
        - !Find [authentik_providers_oauth2.scopemapping, [managed, goauthentik.io/providers/oauth2/scope-email]]
        - !Find [authentik_providers_oauth2.scopemapping, [managed, goauthentik.io/providers/oauth2/scope-profile]]
      redirect_uris:
$(local x u; for x in $(svc_hosts audiobookshelf | sed 's|^|https://|') "$(abs_lan_url)"; do
    for u in callback mobile-redirect; do printf '        - matching_mode: strict\n          url: %s/auth/openid/%s\n' "$x" "$u"; done
  done)
  - model: authentik_core.application
    identifiers:
      slug: audiobookshelf
    attrs:
      name: Audiobookshelf
      provider: !KeyOf abs-provider
      meta_launch_url: https://${h}
      open_in_new_tab: true
EOF
}
# abs_auth_settings_json -> the auth settings Audiobookshelf gets (contains the client secret: never logged)
abs_auth_settings_json() {
    local a; a="https://$(svc_host authentik)/application/o"
    printf '{"authActiveAuthMethods":["local","openid"],"authOpenIDIssuerURL":%s,"authOpenIDAuthorizationURL":%s,' \
        "$(json_str "$a/audiobookshelf/")" "$(json_str "$a/authorize/")"
    printf '"authOpenIDTokenURL":%s,"authOpenIDUserInfoURL":%s,"authOpenIDJwksURL":%s,"authOpenIDLogoutURL":%s,' \
        "$(json_str "$a/token/")" "$(json_str "$a/userinfo/")" "$(json_str "$a/audiobookshelf/jwks/")" "$(json_str "$a/audiobookshelf/end-session/")"
    printf '"authOpenIDClientID":%s,"authOpenIDClientSecret":%s,"authOpenIDTokenSigningAlgorithm":"RS256",' \
        "$(json_str "$ABS_OIDC_CLIENT_ID")" "$(json_str "${SECRETS[ABS_OIDC_CLIENT_SECRET]:-}")"
    printf '"authOpenIDButtonText":"Login with Authentik","authOpenIDMatchExistingBy":"username","authOpenIDAutoRegister":false,'
    # no sub-folder: ABS's default is undefined, which it writes into the callback as ".../undefined/auth/openid/callback"
    printf '"authOpenIDMobileRedirectURIs":["audiobookshelf://oauth"],"authOpenIDSubfolderForRedirectURLs":""}'
}
# abs_settings_match CURRENT WANT -> rc 0 when every "key":value of WANT appears in CURRENT (compact JSON both)
abs_settings_match() {
    local cur=$1 rest=${2#\{} f
    rest=${rest%\}}
    # split WANT at the commas between members (values contain no "," except inside the methods / URIs arrays)
    rest=$(sed -E 's/,"(auth[A-Za-z]+)":/\n"\1":/g' <<<"$rest")
    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        if [[ "$f" == '"authActiveAuthMethods":'* ]]; then
            [[ "$cur" == *'"authActiveAuthMethods":["local","openid"]'* || "$cur" == *'"authActiveAuthMethods":["openid","local"]'* ]] || return 1
        else
            [[ "$cur" == *"$f"* ]] || return 1
        fi
    done <<<"$rest"
    return 0
}
# abs_api METHOD PATH [BODYFILE] -> response body; the API key and body never reach a command line (curl config in RAM)
abs_api() {
    local m=$1 path=$2 body=${3:-} cf dir=/dev/shm out rc=0
    [[ -d "$dir" && -w "$dir" ]] || dir=${TMPDIR:-/tmp}
    cf=$(umask 077; mktemp -p "$dir" abs-XXXXXX.curl)
    { printf 'url = "%s/api/%s"\nrequest = "%s"\nheader = "Authorization: Bearer %s"\n' "http://127.0.0.1:$(env_get "$FOLDER_FOR_YAML/.env" WEBUI_PORT_AUDIOBOOKSHELF 2>/dev/null || echo 13378)" "$path" "$m" "${SECRETS[ABS_API_KEY]}"
      [[ -n "$body" ]] && printf 'header = "Content-Type: application/json"\ndata-binary = "@%s"\n' "$body"; } >"$cf"
    out=$(curl -sS --max-time 15 -w '\n%{http_code}' -K "$cf" 2>&1) || rc=$?
    rm -f "$cf"
    printf '%s' "$out"
    return "$rc"
}
# abs_oidc_sync -- give Audiobookshelf the Authentik sign-in settings (needs ABS_API_KEY); quiet when already set
abs_oidc_sync() {
    abs_oidc_on || return 0
    (( DRY_RUN )) && return 0
    secret_is_set ABS_API_KEY || { log_info "Audiobookshelf sign-in through Authentik: store its API key once (Post-install helpers -> A)."; return 0; }
    local cur code want body f
    cur=$(abs_api GET auth-settings) || { log_warn "Audiobookshelf did not answer (sign-in settings not checked)."; return 0; }
    code=${cur##*$'\n'}; cur=${cur%$'\n'*}
    if [[ "$code" == 401 || "$code" == 403 ]]; then log_warn "Audiobookshelf refused the stored API key (HTTP $code): store a new one (Post-install helpers -> A)."; return 0; fi
    [[ "$code" == 200 ]] || { log_warn "Audiobookshelf auth settings: HTTP $code"; return 0; }
    want=$(abs_auth_settings_json)
    # already set? every managed field of "want" (compact JSON) must appear as is in the current settings
    if abs_settings_match "$cur" "$want"; then log_ok "Audiobookshelf signs in through Authentik"; return 0; fi
    f=$(umask 077; mktemp -p "$( [[ -d /dev/shm && -w /dev/shm ]] && echo /dev/shm || echo "${TMPDIR:-/tmp}")" abs-XXXXXX.json)
    printf '%s' "$want" >"$f"
    body=$(abs_api PATCH auth-settings "$f") || true
    rm -f "$f"
    code=${body##*$'\n'}
    if [[ "$code" == 200 ]]; then log_ok "Audiobookshelf: sign-in through Authentik set up (\"Login with Authentik\"; existing users matched by username)"
    else log_warn "Audiobookshelf did not accept the sign-in settings (HTTP $code)"; fi
}
helper_abs_oidc() {
    require_config; resolve_runtime; load_secrets
    abs_oidc_on || die "Needs Audiobookshelf, Authentik and Traefik on."
    is_tty || die "This helper is interactive."
    log_info "In Audiobookshelf (https://$(svc_host audiobookshelf)): Settings -> API Keys -> add a key for an admin user"
    log_info "(older versions: Settings -> Users -> your admin user -> API token), then paste it here."
    local k; ask_secret k "Audiobookshelf API key"
    [[ -n "$k" ]] || die "No key entered."
    SECRETS[ABS_API_KEY]=$k; save_secrets
    abs_oidc_sync
    log_info "Sign in at https://$(svc_host audiobookshelf) with \"Login with Authentik\". An Authentik user signs in as the"
    log_info "Audiobookshelf user with the same username; the local login stays available as a fallback."
}

write_authentik_blueprint() {
    local d="$FOLDER_FOR_DATA/authentik/blueprints"
    { svc_enabled authentik && svc_enabled traefik; } || return 0
    [[ -d "$d" ]] || run install -d -m 755 -o "$PUID" -g "$PGID" "$d"
    (( DRY_RUN )) && { log_info "[dry-run] would write $d/mediastack-forward-auth.yaml"; return 0; }
    local tmp; tmp=$(mktemp)
    render_authentik_blueprint >"$tmp"
    if ! cmp -s "$tmp" "$d/mediastack-forward-auth.yaml"; then
        put_file "$tmp" "$d/mediastack-forward-auth.yaml" 644
        log_ok "Authentik blueprint written: forward auth for *.$(tls_zone) via https://$(svc_host authentik)"
    fi
    if abs_oidc_on; then
        render_abs_blueprint >"$tmp"
        if ! cmp -s "$tmp" "$d/mediastack-audiobookshelf.yaml"; then
            put_file "$tmp" "$d/mediastack-audiobookshelf.yaml" 644
            log_ok "Authentik blueprint written: Audiobookshelf sign-in (OpenID Connect)"
        fi
    elif [[ -f "$d/mediastack-audiobookshelf.yaml" ]]; then
        run rm -f "$d/mediastack-audiobookshelf.yaml"
    fi
    rm -f "$tmp"
}

# headscale_migrate_config FILE -- upstream's file predates Headscale 0.29, which refuses to start on removed keys:
#   randomize_client_port              removed (0.29): now a policy-file setting; upstream sets the default (false)
#   ephemeral_node_inactivity_timeout  removed (0.29/0.30): now node.ephemeral.inactivity_timeout
headscale_migrate_config() {
    local f=$1 tmp rcp eph
    [[ -f "$f" ]] && ! (( DRY_RUN )) || return 0
    rcp=$(sed -nE 's/^randomize_client_port:[[:space:]]*([A-Za-z]+).*/\1/p' "$f")
    eph=$(sed -nE 's/^ephemeral_node_inactivity_timeout:[[:space:]]*([^[:space:]#]+).*/\1/p' "$f")
    [[ -n "$rcp$eph" ]] || return 0
    tmp=$(mktemp)
    awk -v eph="$eph" '
        /^randomize_client_port:/ || /^ephemeral_node_inactivity_timeout:/ {next}
        /^node:[[:space:]]*$/ {hasnode = 1}
        {print}
        END {if (eph != "" && !hasnode) printf "\nnode:\n  ephemeral:\n    inactivity_timeout: %s\n", eph}
    ' "$f" >"$tmp" && cat "$tmp" >"$f"
    rm -f "$tmp"
    log_ok "Headscale config updated for Headscale 0.29+ (removed: ${rcp:+randomize_client_port }${eph:+ephemeral_node_inactivity_timeout -> node.ephemeral.inactivity_timeout})"
    [[ "$rcp" == true ]] && log_warn "Headscale: randomize_client_port was true; set \"randomizeClientPort\": true in your Headscale policy instead."
    return 0
}

# headscale_set_public_url FILE -- Headscale's server_url / Headplane's headscale.public_url follow SERVICE_HOSTNAMES
headscale_set_public_url() {
    [[ -f "$1" ]] && ! (( DRY_RUN )) || return 0
    local u; u="https://$(svc_host headscale)"
    sed -i -E "s|^(server_url:[[:space:]]*).*|\1$u|; s|^([[:space:]]+public_url:[[:space:]]*).*|\1\"$u\"|" "$1"
}

copy_app_configs() {
    local m src dst
    for m in "${APP_CONFIG_MAP[@]}"; do
        src="$FOLDER_FOR_YAML/${m%%:*}"; dst="$FOLDER_FOR_DATA/${m#*:}"
        [[ -f "$src" ]] || { log_warn "Missing $src"; continue; }
        [[ -d "$(dirname "$dst")" ]] || continue     # folder skipped (service removed)
        [[ "${m%%:*}" == headscale-config.yaml ]] && headscale_migrate_config "$src"
        [[ "${m%%:*}" == head*-config.yaml ]] && headscale_set_public_url "$src"
        put_file "$src" "$dst" 664
    done
    local acme="$FOLDER_FOR_DATA/traefik/letsencrypt/acme.json"
    if [[ -d "$(dirname "$acme")" ]]; then
        if [[ ! -f "$acme" ]]; then
            run touch "$acme" 2>/dev/null || { (( DRY_RUN )) || svc_run touch "$acme"; }
        fi
        run chown "$PUID:$PGID" "$acme" 2>/dev/null || true
        run chmod 600 "$acme" 2>/dev/null || { (( DRY_RUN )) || svc_run chmod 600 "$acme"; }
    fi
    if [[ "${CFG[VPN_SERVICE_PROVIDER]}" == custom && "${CFG[VPN_TYPE]}" == openvpn && -f "${CFG[VPN_CUSTOM_OVPN_FILE]}" \
          && -d "$FOLDER_FOR_DATA/gluetun" ]]; then
        put_file "${CFG[VPN_CUSTOM_OVPN_FILE]}" "$FOLDER_FOR_DATA/gluetun/${GLUETUN_OVPN_PATH#/gluetun/}" 600
        log_ok "Custom OpenVPN config placed for Gluetun ($GLUETUN_OVPN_PATH)"
    fi
    # The Traefik CrowdSec bouncer: upstream ships a sample LAPI key that no CrowdSec knows (every request would be
    # refused once the plugin runs). Use this install's own key; CrowdSec registers it via BOUNCER_KEY_traefik.
    local dyn="$FOLDER_FOR_DATA/traefik/dynamic.yaml"
    if [[ -f "$dyn" ]] && secret_is_set CROWDSEC_BOUNCER_KEY && ! (( DRY_RUN )); then
        sed -i -E "s|^([[:space:]]*crowdsecLapiKey:).*|\1 ${SECRETS[CROWDSEC_BOUNCER_KEY]}|" "$dyn"
    fi
    write_authentik_blueprint
    log_ok "App config files placed (traefik, headscale, headplane, crowdsec); acme.json 600"
}

# -----------------------------------------------------------------------------
# TLS CERTIFICATES FOR TRAEFIK
#   letsencrypt : upstream behaviour (ACME DNS-01 via Cloudflare)
#   selfsigned  : local CA in $MS_CONF_DIR/tls signs a wildcard leaf (renewed automatically)
#   manual      : your cert + key files, validated and re-copied on every apply
# -----------------------------------------------------------------------------
tls_dir()          { printf '%s/tls' "$MS_CONF_DIR"; }
traefik_cert_dir() { printf '%s/traefik/certs' "$FOLDER_FOR_DATA"; }
tls_zone()         { printf '%s' "${CFG[CLOUDFLARE_DNS_ZONE]:-${CFG[DOMAIN]}}"; }

tls_sans() {   # SAN list for the self-signed leaf
    local z ip; z=$(tls_zone); ip=$(eff_local_ip)
    printf 'DNS:%s,DNS:*.%s' "$z" "$z"
    valid_ipv4 "$ip" && printf ',IP:%s' "$ip"
    return 0
}

ensure_local_ca() {
    local d; d=$(tls_dir)
    [[ -s "$d/ca.key" && -s "$d/ca.crt" ]] && return 0
    if (( DRY_RUN )); then log_info "[dry-run] would create a local CA in $d"; return 0; fi
    mkdir -p "$d"; chmod 700 "$d"
    ( umask 077
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes -sha384 -days 3650 \
          -keyout "$d/ca.key" -out "$d/ca.crt" \
          -subj "/CN=MediaStack Local CA ($(hostname -s 2>/dev/null || echo host))/O=mediastack-installer" \
          -addext "basicConstraints=critical,CA:TRUE,pathlen:0" -addext "keyUsage=critical,keyCertSign,cRLSign" ) >/dev/null 2>&1 \
        || die "Creating the local CA failed (openssl)."
    chmod 600 "$d/ca.key"; chmod 644 "$d/ca.crt"
    log_ok "Local CA created: $d/ca.crt -- import it on your devices to trust the self-signed certificates"
}

issue_leaf() {   # issue_leaf OUTDIR -> OUTDIR/cert.pem (leaf + CA) and key.pem
    local out=$1 d tmp; d=$(tls_dir)
    tmp=$(mktemp -d)
    if ! ( umask 077
           openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$tmp/key.pem" \
               -out "$tmp/req.csr" -subj "/CN=$(tls_zone)" &&
           printf 'subjectAltName=%s\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\n' \
               "$(tls_sans)" >"$tmp/ext" &&
           openssl x509 -req -in "$tmp/req.csr" -CA "$d/ca.crt" -CAkey "$d/ca.key" -set_serial "0x$(openssl rand -hex 15)" \
               -days 397 -sha256 -extfile "$tmp/ext" -out "$tmp/leaf.pem" ) >/dev/null 2>&1; then
        rm -rf "$tmp"; die "Issuing the self-signed certificate failed (openssl)."
    fi
    cat "$tmp/leaf.pem" "$d/ca.crt" >"$out/cert.pem"; chmod 644 "$out/cert.pem"
    install -m 600 "$tmp/key.pem" "$out/key.pem"
    rm -rf "$tmp"
}

leaf_needs_reissue() {   # leaf_needs_reissue CERT -> 0 when missing, expiring, re-scoped or not from our CA
    local c=$1
    [[ -s "$c" && -s "$(dirname "$c")/key.pem" ]] || return 0
    openssl x509 -in "$c" -noout -checkend 2592000 >/dev/null 2>&1 || return 0
    [[ "$(state_get tls_sans)" == "$(tls_sans)" ]] || return 0
    openssl verify -CAfile "$(tls_dir)/ca.crt" "$c" >/dev/null 2>&1 || return 0
    return 1
}

key_is_encrypted() {   # PKCS#8 "ENCRYPTED PRIVATE KEY" or traditional "Proc-Type: 4,ENCRYPTED"
    grep -qE -- '-----BEGIN ENCRYPTED PRIVATE KEY-----|^Proc-Type: *4,ENCRYPTED' "$1" 2>/dev/null
}

# tls_key_plain KEYFILE [PASSPHRASE] -> unencrypted PEM key on stdout (passphrase via fd, never argv)
tls_key_plain() {
    local k=$1 pass=${2-${SECRETS[TLS_KEY_PASSPHRASE]:-}}
    if key_is_encrypted "$k"; then
        [[ -n "$pass" ]] || return 2
        openssl pkey -in "$k" -passin fd:3 3<<<"$pass" 2>/dev/null
    else
        openssl pkey -in "$k" 2>/dev/null
    fi
}

tls_validate_pair() {   # tls_validate_pair CERT KEY -> 0 if usable (warnings for minor issues)
    local c=$1 k=$2 kp d ord rc=0 leaf z san i=0 f n first
    [[ -r "$c" && -r "$k" ]] || { log_error "Cannot read $c / $k"; return 1; }
    kp=$(tls_key_plain "$k" | openssl pkey -pubout 2>/dev/null) || kp=""
    if [[ -z "$kp" ]]; then
        if key_is_encrypted "$k"; then
            log_error "$k is encrypted and the stored passphrase is missing or wrong (Settings -> Access/certs, or Secrets -> TLS_KEY_PASSPHRASE)"
        else
            log_error "$k is not a readable PEM private key"
        fi
        return 1
    fi
    d=$(mktemp -d)
    ord=$(tls_chain_order "$c" "$kp" "$d") || rc=$?
    n=$(grep -c -- '-----END CERTIFICATE-----' "$c" 2>/dev/null || true)
    if (( rc == 2 )); then rm -rf "$d"; log_error "$c contains no PEM certificate"; return 1; fi
    if (( rc == 1 )); then rm -rf "$d"; log_error "The private key matches none of the $n certificate(s) in $c"; return 1; fi
    leaf=$(head -n1 <<<"$ord"); first="$d/cert-001.pem"
    log_info "Certificate chain ($n):"
    while IFS= read -r f; do
        i=$((i + 1))
        log_info "  $i) $(cert_field subject "$f")   <- issued by $(cert_field issuer "$f")"
    done <<<"$ord"
    [[ "$leaf" == "$first" ]] || log_warn "The server certificate was not first; it is put first when installed."
    if (( n == 1 )) && [[ "$(cert_field subject "$leaf")" != "$(cert_field issuer "$leaf")" ]]; then
        log_warn "Only the server certificate is present; add the intermediate certificate(s) or some clients will reject it."
    fi
    if ! openssl x509 -in "$leaf" -noout -checkend 0 >/dev/null 2>&1; then rm -rf "$d"; log_error "The certificate has expired"; return 1; fi
    openssl x509 -in "$leaf" -noout -checkend 1209600 >/dev/null 2>&1 || log_warn "The certificate expires within 14 days"
    z=$(tls_zone)
    san=$(openssl x509 -in "$leaf" -noout -ext subjectAltName 2>/dev/null || true)
    if [[ -n "$z" && "$san" != *"DNS:*.$z"* ]]; then
        log_warn "The certificate has no DNS:*.$z entry; app hostnames such as sonarr.$z will not match it."
    fi
    rm -rf "$d"
    return 0
}

# -----------------------------------------------------------------------------
# VPN (Gluetun): settings checks, custom configs, start diagnostics
# -----------------------------------------------------------------------------
GLUETUN_PROVIDERS=( airvpn cyberghost expressvpn fastestvpn giganews hidemyass ipvanish ivpn mullvad nordvpn
                    "perfect privacy" privado "private internet access" privatevpn protonvpn purevpn slickvpn
                    surfshark torguard vpnsecure "vpn unlimited" vyprvpn wevpn windscribe custom )
vpn_dir() { printf '%s/vpn' "$MS_CONF_DIR"; }
readonly GLUETUN_OVPN_PATH="/gluetun/custom.ovpn"

# vpn_problems -> one line per reason Gluetun cannot connect with the current settings
# -----------------------------------------------------------------------------
# VPN PORT FORWARDING (Gluetun native: protonvpn, private internet access, perfect privacy, privatevpn;
#   provider 'custom' + WireGuard names the provider in VPN_PORT_FORWARDING_PROVIDER). With qBittorrent behind
#   Gluetun, Gluetun's up/down hook sets qBittorrent's listening port to the forwarded port.
# -----------------------------------------------------------------------------
readonly PF_PROVIDERS="protonvpn|private internet access|perfect privacy|privatevpn"
readonly PF_SCRIPT=mediastack-pf-qbittorrent.sh
v_onoff()    { [[ "$1" =~ ^(on|off)$ ]]; }
v_pfprov()   { [[ -z "$1" || "$1" =~ ^($PF_PROVIDERS)$ ]]; }
v_wgpub()    { [[ "$1" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$ ]]; }
vpn_pf_capable() {   # the current provider can forward a port (natively or via VPN_PORT_FORWARDING_PROVIDER)
    local p=${CFG[VPN_SERVICE_PROVIDER]:-}
    [[ "$p" =~ ^($PF_PROVIDERS)$ ]] || [[ "$p" == custom && "${CFG[VPN_TYPE]:-}" == wireguard ]]
}
vpn_pf_on() {
    [[ "${CFG[VPN_PORT_FORWARDING]:-off}" == on ]] && vpn_pf_capable || return 1
    [[ "${CFG[VPN_SERVICE_PROVIDER]}" != custom || -n "${CFG[VPN_PORT_FORWARDING_PROVIDER]:-}" ]]
}
vpn_pf_qbt() { vpn_pf_on && svc_enabled qbittorrent && [[ "${CFG[VPN_PF_QBITTORRENT]:-yes}" == yes ]]; }

# -----------------------------------------------------------------------------
# PER-APP VPN ROUTING (VPN_ROUTING="app=vpn|direct ...": only apps that differ from upstream's layout need listing)
#   off the VPN : an app upstream runs inside Gluetun's network gets its own network and ports back
#   onto the VPN: a direct app (Chromium, Audiobookshelf) moves inside Gluetun's network; its ports go to gluetun
# -----------------------------------------------------------------------------
VPN_NEVER_MOVE=( gluetun qbittorrent sabnzbd tdarr-node )   # download clients always use the VPN; tdarr-node follows tdarr
VPN_ON_CANDIDATES=( chromium audiobookshelf )               # direct apps that may move behind the VPN
VPN_COMPOSE=""                                              # set by render_override; else the deployed compose file
vpn_compose() { printf '%s' "${VPN_COMPOSE:-${FOLDER_FOR_YAML:-}/docker-compose.yaml}"; }
# vpn_upstream_mode APP -> vpn | direct: where upstream's compose file puts the app (add-ons: direct)
vpn_upstream_mode() {
    awk -v s="  $1:" '$0 == s {f = 1; next} f && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ {exit}
        f && /^    network_mode:/ && /service:gluetun|container:gluetun/ {v = 1; exit} END {print (v ? "vpn" : "direct")}' "$(vpn_compose)" 2>/dev/null || echo direct
}
# vpn_route APP -> vpn | direct: the effective choice
vpn_route() {
    local a=$1 v=""
    [[ "$a" == tdarr-node ]] && { vpn_route tdarr; return 0; }
    if ! in_list "$a" "${VPN_NEVER_MOVE[@]}"; then
        v=$(map_get "${CFG[VPN_ROUTING]:-}" "$a" || true)
        if [[ -z "$v" && "$a" == chromium ]]; then [[ "${CFG[CHROMIUM_VIA_VPN]:-yes}" == yes ]] && v=vpn || v=direct; fi
        if [[ "$v" == vpn && "$(vpn_upstream_mode "$a")" == direct ]] && ! in_list "$a" "${VPN_ON_CANDIDATES[@]}"; then v=""; fi
    fi
    [[ "$v" == vpn || "$v" == direct ]] || v=$(vpn_upstream_mode "$a")
    printf '%s' "$v"
}
# vpn_moved_off / vpn_moved_on -> enabled apps whose route differs from upstream (one per line)
vpn_moved_off() {
    svc_enabled gluetun || return 0
    local a
    for a in $(awk '/^  [A-Za-z0-9_.-]+:[[:space:]]*$/ {s = $1; sub(/:$/, "", s)} /^    network_mode:/ && /service:gluetun|container:gluetun/ {print s}' "$(vpn_compose)" 2>/dev/null); do
        svc_enabled "$a" && [[ "$(vpn_route "$a")" == direct ]] && echo "$a"
    done
    return 0
}
vpn_moved_on() {
    svc_enabled gluetun || return 0
    local a
    for a in "${VPN_ON_CANDIDATES[@]}"; do
        if is_addon "$a" || grep -qE "^  ${a}:[[:space:]]*\$" "$(vpn_compose)" 2>/dev/null; then
            svc_enabled "$a" && [[ "$(vpn_upstream_mode "$a")" == direct && "$(vpn_route "$a")" == vpn ]] && echo "$a"
        fi
    done
    return 0
}
# gluetun_port_owner LINE -> the app a port line of gluetun's ports belongs to
gluetun_port_owner() {
    local l=$1 v
    v=$(grep -oE '\$\{[A-Z0-9_]+' <<<"$l" | head -n 1 | tr -d '${' || true)
    case "$v" in
        WEBUI_PORT_*)       v=${v#WEBUI_PORT_}; printf '%s' "${v,,}" | tr '_' '-' ;;
        QBIT_PORT)          printf qbittorrent ;;
        FLARESOLVERR_PORT)  printf flaresolverr ;;
        TDARR_SERVER_PORT)  printf tdarr ;;
        "")                 if [[ "$l" == *[Pp]lex* ]]; then printf plex; else printf gluetun; fi ;;
        *)                  printf gluetun ;;
    esac
}
# svc_port_lines APP -> its published port lines ("      - a:b"), from the add-on or upstream's compose file
svc_port_lines() {
    if is_addon "$1"; then
        render_addon "$1" | awk '/^    [a-z_]+:/ {p = ($1 == "ports:"); next} p && /^      - / {sub(/[[:space:]]+#.*$/, ""); print}'
    else
        service_ports "$(vpn_compose)" "$1"
    fi
}
# gluetun_ports_block -> the ports section for the gluetun patch (blank when nothing moved)
gluetun_ports_block() {
    local off on a l lines="" moved
    off=" $(vpn_moved_off | xargs) "; on=$(vpn_moved_on)
    if [[ "$off" != "  " ]]; then
        while IFS= read -r l; do
            [[ -n "$l" ]] || continue
            [[ "$off" == *" $(gluetun_port_owner "$l") "* ]] && continue
            lines+="${l%%[[:space:]]#*}"$'\n'
        done < <(awk -v s="  gluetun:" '$0 == s {f = 1; next} f && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ {exit}
                    f && /^    [a-z_]+:/ {p = ($1 == "ports:"); next} f && p && /^      - / {print}' "$(vpn_compose)")
    fi
    for a in $on; do moved=$(svc_port_lines "$a"); [[ -n "$moved" ]] && lines+="$moved"$'\n'; done
    [[ -n "$lines" ]] || { [[ "$off" != "  " ]] && printf '    ports: !override []\n'; return 0; }
    if [[ "$off" != "  " ]]; then printf '    ports: !override   # upstream list without the apps moved off the VPN (VPN_ROUTING)\n'
    else printf '    ports:\n'; fi
    printf '%s' "$lines" | sed -E 's/[[:space:]]+$//'
}

# cfg_vpn_apps -- Settings -> VPN: which apps go out through the VPN (switch by number)
cfg_vpn_apps() {
    [[ -n "${FOLDER_FOR_YAML:-}" ]] || resolve_runtime
    VPN_COMPOSE=""
    if [[ ! -f "$(vpn_compose)" ]]; then log_info "Which apps use the VPN can be chosen after the first Apply."; return 0; fi
    local -a apps=() ; local a i ch r d new
    for a in $(awk '/^  [A-Za-z0-9_.-]+:[[:space:]]*$/ {s = $1; sub(/:$/, "", s)} /^    network_mode:/ && /service:gluetun|container:gluetun/ {print s}' "$(vpn_compose)") "${VPN_ON_CANDIDATES[@]}"; do
        in_list "$a" "${VPN_NEVER_MOVE[@]}" "${apps[@]}" && continue
        svc_enabled "$a" || continue
        is_addon "$a" || grep -qE "^  ${a}:[[:space:]]*\$" "$(vpn_compose)" || continue
        apps+=("$a")
    done
    (( ${#apps[@]} )) || return 0
    while :; do
        printf '\n  %sWhich apps use the VPN%s (upstream'"'"'s layout unless switched; qBittorrent and SABnzbd always use it)\n' "$B" "$NC"
        for i in "${!apps[@]}"; do
            a=${apps[$i]}; r=$(vpn_route "$a"); d=$(vpn_upstream_mode "$a")
            printf '   %2d) %-18s %s%-6s%s %s\n' $((i + 1)) "$(homepage_title "$a")" "$([[ $r == vpn ]] && printf '%s' "$G" || printf '%s' "$Y")" \
                "$([[ $r == vpn ]] && echo VPN || echo direct)" "$NC" "$([[ "$r" != "$d" ]] && echo "(changed; upstream: $d)")"
        done
        read -rp "  Number to switch (Enter = done): " ch || ch=""
        [[ -n "$ch" ]] || break
        [[ "$ch" =~ ^[0-9]+$ ]] && (( ch >= 1 && ch <= ${#apps[@]} )) || { log_warn "No app $ch"; continue; }
        a=${apps[$((ch - 1))]}; r=$(vpn_route "$a"); d=$(vpn_upstream_mode "$a")
        new=$([[ "$r" == vpn ]] && echo direct || echo vpn)
        if [[ "$new" == "$d" ]]; then CFG[VPN_ROUTING]=$(map_set "${CFG[VPN_ROUTING]:-}" "$a" "")
        else CFG[VPN_ROUTING]=$(map_set "${CFG[VPN_ROUTING]:-}" "$a" "$new"); fi
        [[ "$a" == chromium ]] && CFG[CHROMIUM_VIA_VPN]=$([[ "$new" == vpn ]] && echo yes || echo no)
        if [[ "$new" == direct && "$d" == vpn ]]; then
            log_info "$(homepage_title "$a") leaves the VPN: its traffic uses your home IP, and it no longer restarts with Gluetun."
            log_info "Apps still behind the VPN that reach it at localhost must now use http://$a:<port> (e.g. Seerr -> http://jellyfin:8096);"
            log_info "and it reaches apps behind the VPN at http://gluetun:<port>."
        elif [[ "$new" == vpn && "$d" == direct ]]; then
            log_info "$(homepage_title "$a") goes through the VPN: same LAN port and hostname (published on gluetun); it stops when the VPN is down."
        fi
    done
}

# vpn_apps_apply -- put VPN_ROUTING into effect without a full Apply: rewrite the managed override, then recreate only
#   Gluetun, the apps in its network (they are tied to the Gluetun container) and the apps that moved out of it
vpn_apps_apply() {
    require_config; resolve_runtime; load_secrets
    local before after a mv_on mv_off
    local -a targets=()
    VPN_COMPOSE=""
    (( DRY_RUN )) || docker_up || die "Docker is not running."
    vpn_net_members() { compose_run config 2>/dev/null | awk '/^  [A-Za-z0-9_.-]+:[[:space:]]*$/ {s = $1; sub(/:$/, "", s)} /^    network_mode: service:gluetun/ {print s}' || true; }
    before=$(vpn_net_members)
    write_override
    compose_run config --quiet || die "docker compose config failed (run Apply to see why)."
    after=$(vpn_net_members)
    # Gluetun + everything in its network now, as deployed before, or as running (an app moved off needs its own network
    # back) + the moved apps themselves
    local running="" c
    for c in $(docker ps --filter "label=com.docker.compose.project=$PROJECT_NAME" --format '{{.Names}}' 2>/dev/null || true); do
        [[ "$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$c" 2>/dev/null || true)" == container:* ]] && running+=" $c"
    done
    local svcs; svcs=$(compose_run config --services 2>/dev/null || true)
    for a in gluetun $after $before $running $(vpn_moved_off) $(vpn_moved_on); do
        grep -qx "$a" <<<"$svcs" || continue
        in_list "$a" "${targets[@]}" || targets+=("$a")
    done
    log_step "Applying the VPN choice: recreating ${#targets[@]} container(s): ${targets[*]} (nothing else is touched)"
    if (( DRY_RUN )); then run compose_run up -d --no-deps --force-recreate "${targets[@]}"; return 0; fi
    compose_stream up -d --no-deps --force-recreate "${targets[@]}" || die "Recreating failed (see above); a full Apply (menu 5) repairs it."
    write_board_network
    write_homepage_config 2>/dev/null || true
    mv_on=$(vpn_moved_on | xargs); mv_off=$(vpn_moved_off | xargs)
    if [[ -n "$mv_on$mv_off" ]]; then log_ok "VPN: ${mv_on:+on $mv_on}${mv_on:+${mv_off:+; }}${mv_off:+off $mv_off}"
    else log_ok "VPN: upstream's layout"; fi
}

# menu_vpn_apps -- main menu V
menu_vpn_apps() {
    menu_prep || return 0
    svc_enabled gluetun || { log_warn "Gluetun (the VPN) is not on in this setup."; return 0; }
    local was=${CFG[VPN_ROUTING]:-} wasc=${CFG[CHROMIUM_VIA_VPN]:-yes}
    cfg_vpn_apps
    if [[ "${CFG[VPN_ROUTING]:-}" == "$was" && "${CFG[CHROMIUM_VIA_VPN]:-yes}" == "$wasc" ]]; then log_info "No change."; return 0; fi
    save_config
    if confirm "Apply now? (recreates only Gluetun, the apps in its network and the moved apps)" y; then
        menu_action vpn_apps_apply
    else
        log_info "Saved; it takes effect with the next Apply (or here, later)."
    fi
}

# chromium_via_vpn -- upstream gives the browser its own network (it browses from your home IP); this moves it
# behind Gluetun like the download apps: Gluetun's network, its port published on Gluetun
chromium_via_vpn() {
    local m; m=$(vpn_moved_on)            # (not "| grep -q": grep stops early, the writer gets SIGPIPE under pipefail)
    grep -qx chromium <<<"$m"
}
# service_ports COMPOSE SVC -> the service's "ports:" list entries in upstream's file (as written)
service_ports() {
    awk -v s="$2" '
        $0 ~ "^  " s ":[[:space:]]*$" {f = 1; next}
        f && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ {exit}
        f && /^    [a-z_]+:/ {p = ($1 == "ports:"); next}
        f && p && /^      - / {sub(/[[:space:]]+#.*$/, ""); print}' "$1"
}

# looks_like_proton -- a wg0.conf from ProtonVPN: Address 10.2.0.2/32 (their fixed client address)
looks_like_proton() { [[ "${CFG[VPN_TYPE]:-}" == wireguard && "${CFG[WIREGUARD_ADDRESSES]:-}" == 10.2.0.2/32* ]]; }

render_pf_script() {
    cat <<'SH'
#!/bin/sh
# Managed by mediastack-installer -- Gluetun runs it when the forwarded port changes:
#   up PORT INTERFACE QBT_PORT | down - - QBT_PORT
# Gluetun waits for this hook while holding its port-forwarding lock (its control server can't report the port
# meanwhile), so the hook starts the work in the background and returns at once. The outcome goes to
# /gluetun/mediastack-pf-qbittorrent.status (shown on the status board).
# qBittorrent shares Gluetun's network: its Web API is on 127.0.0.1 (no login from localhost; set by the installer).
st=${MS_PF_STATUS:-/gluetun/mediastack-pf-qbittorrent.status}
case "$1" in up|down) ;; *) exit 2 ;; esac
if [ "$5" != bg ]; then
    nohup /bin/sh "$0" "$1" "$2" "$3" "$4" bg >/dev/null 2>&1 &
    echo "qBittorrent: setting the listening port ($1 $2) in the background; result in $st"
    exit 0
fi
if [ "$1" = up ]; then data="json={\"listen_port\":$2,\"current_network_interface\":\"$3\",\"random_port\":false,\"upnp\":false}"
else data='json={"listen_port":0,"current_network_interface":"lo"}'; fi
report() { printf 'time=%s\naction=%s\nport=%s\nresult=%s\ndetail=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "$3" "$4" >"$st.tmp" && mv -f "$st.tmp" "$st"; }
report "$1" "$2" pending "waiting for qBittorrent on 127.0.0.1:$4"
i=0; why=""
while [ "$i" -lt 30 ]; do
    if out=$(wget -S -O /dev/null -T 10 --post-data "$data" "http://127.0.0.1:$4/api/v2/app/setPreferences" 2>&1); then
        report "$1" "$2" ok "qBittorrent listening port set"; exit 0
    fi
    # the server's status line (e.g. "HTTP/1.1 403 Forbidden"), else wget's own error (e.g. "Connection refused")
    why=$(echo "$out" | grep -o 'HTTP/[0-9.]* [0-9][0-9][0-9].*' | tail -n 1)
    [ -n "$why" ] || why=$(echo "$out" | grep -iE 'refused|failed|timed out|error' | tail -n 1)
    case "$why" in *403*) why="$why (qBittorrent wants a login from localhost: 'Bypass authentication for clients on localhost' is off)" ;; esac
    i=$((i + 1))
    report "$1" "$2" pending "attempt $i/30: ${why:-no answer}"
    sleep 10
done
report "$1" "$2" failed "qBittorrent Web API on 127.0.0.1:$4: $(echo "$why" | cut -c1-200)"
exit 1
SH
}

write_pf_script() {
    local d="$FOLDER_FOR_DATA/gluetun" f tmp
    [[ -d "$d" ]] && ! (( DRY_RUN )) || return 0
    f="$d/$PF_SCRIPT"
    if vpn_pf_qbt; then
        tmp=$(mktemp); render_pf_script >"$tmp"
        cmp -s "$tmp" "$f" || put_file "$tmp" "$f" 755
        rm -f "$tmp"
    else
        rm -f "$f"
    fi
    return 0
}

# ensure_qbt_localhost -- qBittorrent: no login for 127.0.0.1 (Gluetun's port hook). It rewrites its config when it
# stops, so the edit is made while it is stopped.
ensure_qbt_localhost() {
    vpn_pf_qbt && ! (( DRY_RUN )) || return 0
    local f="$FOLDER_FOR_DATA/qbittorrent/qBittorrent/qBittorrent.conf" i tmp
    for (( i = 0; i < 12; i++ )); do [[ -s "$f" ]] && break; sleep 5; done
    [[ -s "$f" ]] || { log_warn "qBittorrent has not created $f yet; run Apply again so it takes the forwarded port."; return 0; }
    if awk '/^\[/ {s = $0} s == "[WebUI]" && /^LocalHostAuth=false/ {a = 1} s == "[Preferences]" && /^WebUI\\LocalHostAuth=false/ {b = 1} END {exit !(a && b)}' "$f"; then
        return 0
    fi
    docker stop qbittorrent >/dev/null 2>&1 || true
    tmp=$(mktemp); render_qbt_init | sed "s|^f=/config/qBittorrent/qBittorrent.conf|f='$f'|" >"$tmp"
    sh "$tmp" >/dev/null; rm -f "$tmp"
    docker start qbittorrent >/dev/null 2>&1 || true
    log_ok "qBittorrent: localhost login bypass on (Gluetun sets its listening port to the forwarded port)"
}

# qBittorrent start-up script (LinuxServer images run /custom-cont-init.d/* as root before the app starts): keeps
# "no login from localhost" on, whatever reset it, so Gluetun's port hook can always reach the Web API.
readonly QBT_INIT_DIR_NAME=qbittorrent-init
render_qbt_init() {
    cat <<'SH'
#!/bin/sh
# Managed by mediastack-installer -- runs before qBittorrent starts (LinuxServer custom-cont-init.d).
# Gluetun's port-forwarding hook sets qBittorrent's listening port through the Web API on 127.0.0.1; that needs
# "Bypass authentication for clients on localhost". Logins from anywhere else are unchanged.
#   newer qBittorrent: [WebUI] LocalHostAuth=false     older: [Preferences] WebUI\LocalHostAuth=false (both are set)
f=/config/qBittorrent/qBittorrent.conf
[ -f "$f" ] || exit 0
set_key() {   # set_key SECTION KEY VALUE -- set KEY in [SECTION], adding the key or the section when missing
    MS_SEC="[$1]" MS_KEY="$2" MS_VAL="$3" awk 'BEGIN { sec = ENVIRON["MS_SEC"]; key = ENVIRON["MS_KEY"]; val = ENVIRON["MS_VAL"] }
       
        function emit() { if (insec && !done) { print key "=" val; done = 1 } }
        /^\[/ { emit(); insec = ($0 == sec); seen = seen || insec }
        insec && index($0, key "=") == 1 { if (!done) print key "=" val; done = 1; next }
        { print }
        END { emit(); if (!seen) { print ""; print sec; print key "=" val } }' "$f" >"$f.ms" && cat "$f.ms" >"$f" && rm -f "$f.ms"
}
set_key WebUI LocalHostAuth false
set_key Preferences 'WebUI\LocalHostAuth' false
echo "[mediastack] qBittorrent: localhost login bypass on (for Gluetun's port hook)"
SH
}

write_qbt_init() {
    local d="$FOLDER_FOR_DATA/$QBT_INIT_DIR_NAME" f tmp
    (( DRY_RUN )) && return 0
    if ! vpn_pf_qbt; then [[ -d "$d" ]] && rm -rf "$d"; return 0; fi
    install -d -m 755 -o root -g root "$d"
    f="$d/10-mediastack-localhost-auth"
    tmp=$(mktemp); render_qbt_init >"$tmp"
    cmp -s "$tmp" "$f" || install -m 755 -o root -g root "$tmp" "$f"
    rm -f "$tmp"
    # LinuxServer images skip start-up scripts that are not root-owned; the data folder's recursive chown runs before
    chown -R root:root "$d"; chmod 755 "$d" "$f"
}

# pf_qbt_resync -- hand Gluetun's current forwarded port to qBittorrent now (the hook only runs when the port changes)
pf_qbt_resync() {
    vpn_pf_qbt && ! (( DRY_RUN )) || return 1
    local port ifc qp
    port=$(docker exec gluetun cat /tmp/gluetun/forwarded_port 2>/dev/null | head -n1 | tr -dc '0-9')
    [[ -n "$port" ]] || { log_info "qBittorrent port: Gluetun has no forwarded port yet; its hook sets it when one arrives."; return 1; }
    ifc=$(docker exec gluetun sh -c 'for i in tun0 wg0; do [ -e /sys/class/net/$i ] && echo $i && break; done' 2>/dev/null)
    qp=$(env_get "$FOLDER_FOR_YAML/.env" WEBUI_PORT_QBITTORRENT 2>/dev/null || true)
    [[ "$qp" =~ ^[0-9]+$ ]] || return 1
    docker exec gluetun /bin/sh "/gluetun/$PF_SCRIPT" up "$port" "${ifc:-wg0}" "$qp" >/dev/null 2>&1 || return 1
    log_ok "qBittorrent: listening port $port being set (result on the status board / status screen)"
}

cfg_vpn_pf() {
    vpn_pf_capable || { CFG[VPN_PORT_FORWARDING]=off; return 0; }
    log_info "Port forwarding: the VPN server forwards one public port to you (better torrent connectivity)."
    [[ "${CFG[VPN_SERVICE_PROVIDER]}" == protonvpn || "${CFG[VPN_PORT_FORWARDING_PROVIDER]:-}" == protonvpn ]] && \
        log_info "ProtonVPN: needs a P2P server and a WireGuard config made with 'NAT-PMP (Port Forwarding)' on."
    ask_valid "CFG[VPN_PORT_FORWARDING]" "VPN port forwarding (on/off)" "${CFG[VPN_PORT_FORWARDING]:-off}" v_onoff "on or off"
    [[ "${CFG[VPN_PORT_FORWARDING]}" == on ]] || return 0
    if [[ "${CFG[VPN_SERVICE_PROVIDER]}" == custom ]]; then
        local d=${CFG[VPN_PORT_FORWARDING_PROVIDER]:-}; [[ -n "$d" ]] || { looks_like_proton && d=protonvpn; }
        ask_valid "CFG[VPN_PORT_FORWARDING_PROVIDER]" "Whose port forwarding does your server use (${PF_PROVIDERS//|/, })" "$d" v_pfprov "one of: ${PF_PROVIDERS//|/, }"
    fi
    if svc_enabled qbittorrent; then
        ask_valid "CFG[VPN_PF_QBITTORRENT]" "Set qBittorrent's listening port to the forwarded port automatically (yes/no)" "${CFG[VPN_PF_QBITTORRENT]:-yes}" v_yesno "yes or no"
    fi
}

# vpn_offer_provider_switch -- custom WireGuard from a provider Gluetun lists: offer the listed provider (same key)
vpn_offer_provider_switch() {
    [[ "${CFG[VPN_SERVICE_PROVIDER]}" == custom && "${CFG[VPN_TYPE]}" == wireguard ]] && looks_like_proton || return 0
    log_info "This WireGuard config is from ProtonVPN. With provider 'protonvpn' the same private key works for every"
    log_info "Proton server: you can pick servers by country/city, use P2P/port-forwarding servers and update the list."
    is_tty && ! (( ASSUME_YES )) || return 0
    confirm "Switch the provider from custom to protonvpn?" y || return 0
    CFG[VPN_SERVICE_PROVIDER]=protonvpn
    CFG[VPN_PORT_FORWARDING_PROVIDER]=""
    log_ok "Provider: protonvpn (private key and address kept; Gluetun now picks the server. Your wg0.conf server stays"
    log_ok "stored: choosing provider custom again connects to it without a new import)"
}

# vpn_pf_status_line -- status screen: the forwarded port Gluetun holds now, and whether qBittorrent took it
vpn_pf_status_line() {
    vpn_pf_on || return 0
    local port qs f="$FOLDER_FOR_DATA/gluetun/mediastack-pf-qbittorrent.status"
    port=$(docker exec gluetun cat /tmp/gluetun/forwarded_port 2>/dev/null | head -n1 | tr -dc '0-9,')
    if [[ -f "$f" ]] && vpn_pf_qbt; then
        case "$(sed -n 's/^result=//p' "$f")" in
            ok)      qs="qBittorrent uses port $(sed -n 's/^port=//p' "$f")" ;;
            pending) qs="qBittorrent: being set" ;;
            *)       qs="qBittorrent not set: $(sed -n 's/^detail=//p' "$f" | cut -c1-90)" ;;
        esac
    fi
    printf '  %-22s %s\n' "Forwarded port" "${port:-none yet (Gluetun is connecting, or the server has no port forwarding)}${qs:+  ($qs)}"
}

vpn_problems() {
    svc_enabled gluetun || return 0
    local p=${CFG[VPN_SERVICE_PROVIDER]:-} f=${CFG[VPN_CUSTOM_OVPN_FILE]:-}
    [[ -n "$p" ]] || echo "VPN_SERVICE_PROVIDER is not set"
    local fk
    for fk in SERVER_REGIONS SERVER_COUNTRIES SERVER_CITIES SERVER_HOSTNAMES; do
        validate_key "$fk" "${CFG[$fk]:-}" || echo "$fk '${CFG[$fk]}' is not a list of names (clear it in Settings -> VPN)"
    done
    if [[ "${CFG[VPN_PORT_FORWARDING]:-off}" == on ]]; then
        vpn_pf_capable || echo "VPN_PORT_FORWARDING=on, but provider '$p' has no port forwarding in Gluetun"
        [[ "$p" != custom || -n "${CFG[VPN_PORT_FORWARDING_PROVIDER]:-}" ]] || echo "VPN_PORT_FORWARDING=on with provider custom needs VPN_PORT_FORWARDING_PROVIDER"
    fi
    if [[ "$p" == protonvpn && -n "${CFG[VPN_UPDATER_PROTON_EMAIL]:-}" ]] && ! secret_is_set UPDATER_PROTONVPN_PASSWORD; then
        echo "VPN_UPDATER_PROTON_EMAIL is set but UPDATER_PROTONVPN_PASSWORD is not (Settings -> VPN or the Secrets menu)"
    fi
    if [[ "${CFG[VPN_TYPE]}" == wireguard ]]; then
        secret_is_set WIREGUARD_PRIVATE_KEY || echo "WIREGUARD_PRIVATE_KEY is not set (import your provider's wg0.conf)"
        [[ -n "${CFG[WIREGUARD_ADDRESSES]:-}" ]] || echo "WIREGUARD_ADDRESSES is not set (the Address line of your wg0.conf)"
        if [[ "$p" == custom ]] && [[ -z "${CFG[VPN_ENDPOINT_IP]:-}" || -z "${CFG[VPN_ENDPOINT_PORT]:-}" || -z "${CFG[WIREGUARD_PUBLIC_KEY]:-}" ]]; then
            echo "provider 'custom' + WireGuard needs the server endpoint and public key (import your wg0.conf)"
        fi
    elif [[ "$p" == custom ]]; then
        if [[ -z "$f" || ! -f "$f" ]]; then
            echo "provider 'custom' + OpenVPN needs your .ovpn file"
        elif grep -qE '^[[:space:]]*auth-user-pass' "$f" && ! { secret_is_set VPN_USERNAME && secret_is_set VPN_PASSWORD; }; then
            echo "the .ovpn uses auth-user-pass but VPN_USERNAME / VPN_PASSWORD are not set"
        fi
    elif [[ -n "$p" ]] && ! { secret_is_set VPN_USERNAME && secret_is_set VPN_PASSWORD; }; then
        echo "VPN_USERNAME / VPN_PASSWORD are not set (most providers use separate OpenVPN/service credentials, not your account login)"
    fi
    [[ -e /dev/net/tun ]] || echo "/dev/net/tun is missing on this host (load the tun module: modprobe tun)"
    return 0
}

vpn_dependents() {   # enabled services that run behind / depend on gluetun
    local f a b; f=$(compose_for_listing)
    [[ -n "$f" ]] || return 0
    compose_deps "$f" | while read -r a b; do
        if [[ "$b" == gluetun && "$(eff_state "$a")" == on ]]; then echo "$a"; fi
    done | sort -u
}

vpn_preflight() {
    local probs l n
    probs=$(vpn_problems)
    [[ -z "$probs" ]] && return 0
    n=$(vpn_dependents | wc -l)
    log_warn "Gluetun (the VPN that $n app(s) run behind) cannot connect with the current settings:"
    while IFS= read -r l; do log_warn "  - $l"; done <<<"$probs"
    log_info "Fix: Settings -> 8) VPN / email (and the Secrets menu). Without a VPN at all, choose the"
    log_info "no-download-vpn variant (Settings -> 9) or set the apps that need Gluetun to disabled."
    if is_tty && ! (( ASSUME_YES )) && confirm "Start anyway (Gluetun stays unhealthy and those apps are skipped)?" n; then return 0; fi
    die "Not started: VPN settings incomplete."
}

# vpn_log_hints TEXT -> likely causes for a Gluetun log excerpt
vpn_log_hints() {   # vpn_log_hints "LOG LINES" -> one hint per recognised cause (each line judged on its own)
    local line
    while IFS= read -r line; do [[ -n "$line" ]] && vpn_line_hints "$line"; done <<<"$1" | awk '!seen[$0]++'
    return 0
}
vpn_line_hints() {
    local l=${1,,}
    [[ "$l" =~ auth_failed|auth.*fail|authentication\ fail|wrong\ (username|password) ]] && \
        echo "The VPN rejected the username/password. Many providers use separate OpenVPN/service credentials (e.g. NordVPN 'service credentials', Surfshark 'manual setup'); set them in the Secrets menu."
    if [[ "$l" =~ endpoint\ ip\ is\ not\ set ]] && [[ "${CFG[VPN_SERVICE_PROVIDER]:-}" == custom ]]; then
        echo "Provider 'custom' + WireGuard needs your server's endpoint and public key: import your wg0.conf (Settings -> 8), or switch to your provider's name (e.g. protonvpn) to let Gluetun pick servers."
    elif [[ "$l" =~ target\ ip\ address\ not\ found|endpoint\ ip\ is\ not\ set ]]; then
        echo "A fixed server endpoint (VPN_ENDPOINT_IP/PORT) only works with provider 'custom'. For a listed provider it must be blank (Apply blanks it now); choose servers with SERVER_COUNTRIES/CITIES/HOSTNAMES."
    elif [[ "$l" =~ provider\ custom.*(country|region|city|hostname).*not\ valid ]]; then
        echo "Provider 'custom' has no server list, so server filters (countries/cities/hostnames/regions) must be blank. Apply now leaves them out for 'custom'."
    elif [[ "$l" =~ server\ selection|no\ server|server.*not\ found|no\ .*server.*match|(region|country|city|hostname).*not\ valid ]]; then
        echo "No server matches the server filter. Clear or correct the filters (Settings -> VPN), or update Gluetun's server list (Post-install helpers -> 5)."
        [[ "$l" =~ region.*no\ possible\ value ]] && echo "This provider has no regions in Gluetun: leave SERVER_REGIONS blank and use SERVER_COUNTRIES."
    elif [[ "$l" =~ provider.*(not\ valid|invalid|unknown)|vpn_service_provider ]]; then
        echo "VPN_SERVICE_PROVIDER is not a Gluetun provider name (see the list in Settings -> VPN)."
    fi
    [[ "$l" =~ custom.*config|openvpn_custom_config|\.ovpn ]] && \
        echo "The custom OpenVPN config could not be used; check the .ovpn (Settings -> VPN)."
    [[ "$l" =~ wireguard.*(private\ key|public\ key|address|preshared)|(private|public)\ key.*(not\ valid|invalid|malformed)|interface\ address ]] && \
        echo "Gluetun rejected a WireGuard value (key or address): re-import the provider's wg0.conf (Settings -> VPN)."
    [[ "$l" =~ /dev/net/tun|tun\ device ]] && \
        echo "The TUN device is unavailable: run 'modprobe tun' on the host (and add 'tun' to /etc/modules)."
    [[ "$l" =~ tls\ key\ negotiation|tls\ handshake|connection\ timed\ out|no\ route\ to\ host|network\ is\ unreachable ]] && \
        echo "The VPN server could not be reached: the firewall may block outbound UDP/TCP to it; try another server/protocol."
    if [[ "$l" =~ healthcheck|unhealthy|handshake ]] && [[ ! "$l" =~ auth_failed|server\ selection|not\ valid|invalid ]]; then
        if [[ "${CFG[VPN_SERVICE_PROVIDER]:-}" == custom ]]; then
            echo "The tunnel is set up but passes no traffic (with WireGuard: the handshake never completes). Usual causes: a firewall or Docker NAT problem for UDP from containers, a wrong server key/endpoint, or a revoked key."
        else
            echo "The tunnel is set up but passes no traffic (with WireGuard: the handshake never completes). Usual causes: the servers Gluetun picks do not accept the key (ProtonVPN free plan: only free servers do, so set FREE_ONLY=on in .env), a firewall blocking outbound UDP to port 51820, a revoked key, or an outdated server list (Post-install helpers -> 5)."
        fi
    fi
    return 0
}

# vpn_normalize -- the server endpoint and public key from a wg0.conf only apply to provider 'custom'. They stay
# stored for every provider, so switching back to custom works without importing the wg0.conf again; Apply passes
# them to Gluetun only for custom (vpn_custom_wg_endpoint, render_env).
vpn_normalize() { return 0; }
vpn_wg_pubkey_env() { [[ "${CFG[VPN_SERVICE_PROVIDER]:-}" == custom ]] && printf '%s' "${CFG[WIREGUARD_PUBLIC_KEY]:-}"; return 0; }
# wg_addresses_usable LIST -> the IPv4 entries (all entries when there is no IPv4 one)
wg_addresses_usable() {
    local a out="" x
    for x in ${1//,/ }; do [[ "$x" == *:* ]] || out+="${out:+,}$x"; done
    [[ -n "$out" ]] && a=$out || a=$1
    printf '%s' "$a"
}
vpn_custom_wg_endpoint() {
    [[ "${CFG[VPN_SERVICE_PROVIDER]:-}" == custom && "${CFG[VPN_TYPE]:-}" == wireguard && -n "${CFG[VPN_ENDPOINT_IP]:-}" ]]
}
# vpn_update_period -> how often the server list is refreshed (blank: off / impossible)
vpn_update_period() {
    local p=${CFG[VPN_SERVERS_UPDATE_PERIOD]:-off}
    [[ "$p" == off || "${CFG[VPN_SERVICE_PROVIDER]:-}" == custom || -z "${CFG[VPN_SERVICE_PROVIDER]:-}" ]] && return 0
    # ProtonVPN only serves its server list to logged-in accounts
    [[ "${CFG[VPN_SERVICE_PROVIDER]}" == protonvpn && -z "${CFG[VPN_UPDATER_PROTON_EMAIL]}" ]] && return 0
    printf '%s' "$p"
}
# vpn_updates_on_host -> rc 0 when the installer updates the list from the host instead of Gluetun's own updater.
#   ProtonVPN: Gluetun's updater first asks GitHub's API (unauthenticated) for Proton's app version, from the VPN's
#   shared exit IP, where GitHub's 60-requests-an-hour limit is always used up ("API rate limit exceeded"), so it
#   never succeeds inside the tunnel. The host's own IP is not shared.
vpn_updates_on_host() { [[ "${CFG[VPN_SERVICE_PROVIDER]:-}" == protonvpn && -n "$(vpn_update_period)" ]]; }
# vpn_gluetun_update_period -> UPDATER_PERIOD for Gluetun itself (blank when off or done by the host)
vpn_gluetun_update_period() { vpn_updates_on_host || vpn_update_period; }
gluetun_image() {
    local img=""
    [[ -f "$FOLDER_FOR_YAML/docker-compose.yaml" ]] && \
        img=$(awk '/^  gluetun:[[:space:]]*$/ {f = 1; next} f && /^  [a-z]/ {exit} f && $1 == "image:" {print $2; exit}' "$FOLDER_FOR_YAML/docker-compose.yaml")
    printf '%s' "${img:-qmcgaw/gluetun:latest}"
}

# traefik_api PATH -> JSON from Traefik's API (port 8080 inside the container; wget is in the image)
#   blank when the API is not answering yet (callers wait/retry on blank; never an error of its own)
traefik_api() { docker exec traefik wget -qO- -T 5 "http://127.0.0.1:8080$1" 2>/dev/null || true; }

# traefik_router_errors JSON -> "router: error" lines for routers Traefik could not build
traefik_router_errors() {
    sed 's/},{/}\n{/g' <<<"$1" | awk '
        /"error":\[/ {
            n = $0; sub(/.*"name":"/, "", n); sub(/".*/, "", n)
            e = $0; sub(/.*"error":\[/, "", e); sub(/\].*/, "", e); gsub(/\\"/, "\x27", e); gsub(/"/, "", e)
            print n ": " e
        }'
}

# ini_whitelist_add FILE HOST -> 0 when HOST was added to [misc] host_whitelist (1: already there or no such key)
ini_whitelist_add() {
    local f=$1 h=$2 tmp
    tmp=$(mktemp)
    awk -v h="$h" '
        /^\[/ { sec = $0 }
        sec == "[misc]" && /^host_whitelist[[:space:]]*=/ && !done {
            v = $0; sub(/^host_whitelist[[:space:]]*=[[:space:]]*/, "", v); sub(/[[:space:],]+$/, "", v)
            n = split(v, a, /[[:space:]]*,[[:space:]]*/)
            for (i = 1; i <= n; i++) if (tolower(a[i]) == tolower(h)) { print; done = 1; next }
            print "host_whitelist = " (v != "" ? v ", " : "") h; done = 1; added = 1; next
        }
        { print }
        END { exit added ? 0 : 1 }' "$f" >"$tmp" || { rm -f "$tmp"; return 1; }
    cat "$tmp" >"$f"; rm -f "$tmp"      # cat keeps the file's owner and mode
    return 0
}

# ensure_app_hostnames -- apps that check the Host header must know their Traefik hostname.
#   SABnzbd: "Access denied - Hostname verification failed" until sabnzbd.<domain> is in host_whitelist.
#   It rewrites sabnzbd.ini when it stops, so the edit is made while it is stopped.
ensure_app_hostnames() {
    (( DRY_RUN )) && return 0
    svc_enabled traefik && svc_enabled sabnzbd || return 0
    local ini="$FOLDER_FOR_DATA/sabnzbd/sabnzbd.ini" h i stopped=0
    for (( i = 0; i < 12; i++ )); do [[ -s "$ini" ]] && break; sleep 5; done     # first start creates it
    [[ -s "$ini" ]] || { log_warn "SABnzbd has not created $ini yet; run Apply again later to allow $(svc_host sabnzbd)."; return 0; }
    for h in $(svc_hosts sabnzbd); do
        grep -qiE "^host_whitelist[[:space:]]*=.*(^|[ ,=])${h//./\.}([ ,]|$)" "$ini" && continue
        (( stopped )) || { docker stop sabnzbd >/dev/null 2>&1 || true; stopped=1; }
        if ini_whitelist_add "$ini" "$h"; then log_ok "SABnzbd: allowed hostname $h (host_whitelist)"
        else log_warn "SABnzbd: no host_whitelist key in $ini; add $h there (Config -> Special -> host_whitelist)."; fi
    done
    (( stopped )) && { docker start sabnzbd >/dev/null 2>&1 || true; }
    return 0
}

# traefik_ensure_middlewares -- Traefik downloads the CrowdSec bouncer plugin when it starts. If that download fails
# (no internet yet, a timeout, an integrity-check error) plugins stay off for the container's lifetime, the
# traefik-bouncer@file middleware does not exist and every router that uses it answers 404. Retry once.
traefik_ensure_middlewares() {
    svc_enabled traefik && docker ps -q --filter 'name=^traefik$' 2>/dev/null | grep -q . || return 0
    (( DRY_RUN )) && return 0
    local errs i
    for (( i = 0; i < 12; i++ )); do      # the API needs a few seconds after a (re)start (Apply may recreate Traefik)
        errs=$(traefik_router_errors "$(traefik_api /api/http/routers)")
        [[ -n "$(traefik_api /api/http/routers)" ]] && break
        sleep 5
    done
    [[ "$errs" == *"traefik-bouncer@file"*"does not exist"* ]] || { [[ -z "$errs" ]] || log_warn "Traefik routers in error: run Post-install helpers -> 7 (Traefik check)"; return 0; }
    log_warn "Traefik's CrowdSec plugin is not loaded (Traefik fetches it from plugins.traefik.io at start), so every router"
    log_warn "using traefik-bouncer@file answers 404. Restarting Traefik once to retry the download..."
    docker restart traefik </dev/null >/dev/null 2>&1 3>&- 9>&- || true
    for (( i = 0; i < 12; i++ )); do
        sleep 5
        errs=$(traefik_router_errors "$(traefik_api /api/http/routers)")
        [[ -n "$(traefik_api /api/http/routers)" && "$errs" != *"traefik-bouncer@file"* ]] && { log_ok "CrowdSec plugin loaded; routers enabled"; return 0; }
    done
    log_warn "The plugin still did not load. Traefik's plugin messages:"
    docker logs --tail 300 traefik 2>&1 | grep -iE 'plugin' | awk '!seen[$0]++' | tail -n 6 | sed 's/^/    /'
    log_warn "Without it the HTTPS hostnames stay at 404. Check that containers reach the internet (Post-install helpers -> 6)."
    return 0
}

# traefik_check -- why HTTPS hostnames fail: router errors, file-provider state, served certificate, log errors
traefik_check() {
    require_config; resolve_runtime
    svc_enabled traefik || { log_info "Traefik is not enabled."; return 0; }
    docker ps -q --filter 'name=^traefik$' | grep -q . || die "The traefik container is not running."
    log_step "Traefik check"
    local rj mj errs n lg
    rj=$(traefik_api /api/http/routers) || rj=""
    if [[ -z "$rj" ]]; then
        log_warn "Traefik's API did not answer (http://127.0.0.1:8080 inside the container)."
    else
        n=$({ grep -o '"name":"' <<<"$rj" || true; } | wc -l)
        errs=$(traefik_router_errors "$rj")
        if [[ -n "$errs" ]]; then
            log_warn "$(grep -c . <<<"$errs") of $n router(s) are in error (these hostnames answer 404):"
            printf '%s\n' "$errs" | sed 's/^/    /' | head -n 20
        else
            log_ok "All $n router(s) are enabled"
        fi
        mj=$(traefik_api /api/http/middlewares) || mj=""
        if [[ "$mj" != *'@file"'* ]]; then
            log_warn "No middlewares from Traefik's config files (@file) are loaded: the file provider failed, so the routers"
            log_warn "that use authentik-forwardauth@file / security-headers@file / traefik-bouncer@file cannot start, and"
            log_warn "the certificate in dynamic.yaml is not used either (Traefik serves its own default certificate)."
        fi
    fi
    log_info "Certificate served for $(tls_probe_name): $(echo | timeout 5 openssl s_client -connect "127.0.0.1:$(tls_https_port)" -servername "$(tls_probe_name)" 2>/dev/null | openssl x509 -noout -subject -issuer 2>/dev/null | tr '\n' ' ')"
    lg=$(docker logs --tail 400 traefik 2>&1 | grep -iE '(^| )(ERR|ERROR|FTL)( |$)|level=(error|fatal)|plugin' | sed -E 's/^[^ ]+ //' | awk '!seen[$0]++' | tail -n 12 || true)
    if [[ -n "$lg" ]]; then log_info "Recent Traefik errors:"; printf '%s\n' "$lg" | sed 's/^/    /'; fi
    return 0
}

# vpn_check -- on-demand VPN diagnosis (settings, Gluetun health, log errors with hints, WireGuard state)
vpn_check() {
    require_config; resolve_runtime; load_secrets
    log_step "VPN check (${CFG[VPN_SERVICE_PROVIDER]:-?} / ${CFG[VPN_TYPE]})"
    local probs l st lg ex
    probs=$(vpn_problems)
    if [[ -n "$probs" ]]; then while IFS= read -r l; do log_warn "Settings: $l"; done <<<"$probs"; else log_ok "Settings complete"; fi
    docker_up || die "Docker is not running."
    st=$(docker inspect -f '{{.State.Status}}{{if .State.Health}} / {{.State.Health.Status}}{{end}}' gluetun 2>/dev/null || echo "not created")
    log_info "Gluetun: $st"
    lg=$(docker logs --tail 300 gluetun 2>&1 || true)
    ex=$(grep -E '(^|[[:space:]])(ERROR|WARN|FATAL)[[:space:]]' <<<"$lg" | tail -n 12 || true)
    [[ -n "$ex" ]] && { log_info "Recent errors/warnings:"; printf '%s\n' "$ex" | sed 's/^/    /'; }
    while IFS= read -r l; do [[ -n "$l" ]] && log_warn "$l"; done <<<"$(vpn_log_hints "${ex:-$(tail -n 20 <<<"$lg")}")"
    vpn_wg_probe
    [[ "$st" == *healthy* && "$st" != *unhealthy* ]] && log_ok "Gluetun is healthy"
    return 0
}

# vpn_fetch_published_list PROVIDER -- install the list Gluetun's author publishes (github.com/qdm12/gluetun-servers,
#   what Gluetun images are built with; no account needed) when it is newer than the one in <data>/gluetun.
#   rc 0 = installed; VPN_PUB_INFO says what happened.
VPN_PUB_INFO=""
vpn_fetch_published_list() {
    local p=$1 d="$FOLDER_FOR_DATA/gluetun/servers" tmp ts cur
    VPN_PUB_INFO=""
    [[ "$p" =~ ^[a-z0-9.-]+$ ]] || return 1
    tmp=$(mktemp)
    if ! curl -fsSL --max-time 60 "https://raw.githubusercontent.com/qdm12/gluetun-servers/main/pkg/servers/$p.json" -o "$tmp" 2>/dev/null; then
        rm -f "$tmp"; VPN_PUB_INFO="the published list could not be downloaded"; return 1
    fi
    ts=$(head -c 300 "$tmp" | grep -oE '"timestamp": *[0-9]+' | grep -oE '[0-9]+$' || true)
    if [[ -z "$ts" ]] || ! grep -q '"servers"' "$tmp"; then rm -f "$tmp"; VPN_PUB_INFO="the published list was not readable"; return 1; fi
    cur=$(head -c 300 "$d/$p.json" 2>/dev/null | grep -oE '"timestamp": *[0-9]+' | grep -oE '[0-9]+$' || true)
    if [[ -n "$cur" ]] && (( cur >= ts )); then
        rm -f "$tmp"; VPN_PUB_INFO="the published list ($(date -u -d "@$ts" +%F)) is not newer than this one"; return 1
    fi
    if [[ -f "$d/manifest.json" ]]; then
        grep -q "\"$p\"" "$d/manifest.json" || { rm -f "$tmp"; VPN_PUB_INFO="Gluetun's manifest has no $p entry"; return 1; }
    elif [[ -f "$FOLDER_FOR_DATA/gluetun/servers.json" ]]; then
        rm -f "$tmp"; VPN_PUB_INFO="this Gluetun keeps the older servers.json layout"; return 1
    else
        install -d "$d"; printf '{\n  "%s": {\n    "filepath": "/gluetun/servers/%s.json"\n  }\n}\n' "$p" "$p" >"$d/manifest.json"
    fi
    install -m 644 "$tmp" "$d/$p.json"; rm -f "$tmp"
    VPN_PUB_INFO="installed the published list from $(date -u -d "@$ts" +%F)"
    return 0
}

# vpn_update_servers -- refresh Gluetun's server list now (CLI updater, outside the tunnel), restart Gluetun
vpn_update_servers() {
    require_config; resolve_runtime; load_secrets
    local p=${CFG[VPN_SERVICE_PROVIDER]} img e="" pw=""
    [[ -n "$p" && "$p" != custom ]] || die "Server-list updates apply to listed providers, not '${p:-<unset>}'."
    docker_up || die "Docker is not running."
    img=$(gluetun_image)
    if [[ "$p" == protonvpn ]]; then
        e=${CFG[VPN_UPDATER_PROTON_EMAIL]}; pw=${SECRETS[UPDATER_PROTONVPN_PASSWORD]:-}
        if [[ -z "$e" || -z "$pw" ]] && is_tty; then
            log_info "ProtonVPN serves its server list only to a logged-in account (a free account is enough for free servers)."
            ask e "Proton account email" "$e"; ask_secret pw "Proton account password"
            [[ -n "$e" && -n "$pw" ]] || log_warn "Without both, only the published list (no account) is checked."
        fi
    fi
    local st="$FOLDER_FOR_DATA/gluetun/mediastack-servers-update.status" before after
    vpn_update_status() {   # result detail -- read by the status board (Gluetun's folder is mounted there)
        (( DRY_RUN )) && return 0
        install -d "$FOLDER_FOR_DATA/gluetun"
        printf 'time=%s\nresult=%s\ndetail=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "${2//$'\n'/ }" >"$st.tmp" && mv -f "$st.tmp" "$st"
    }
    log_step "Updating Gluetun's $p server list"
    log_warn "This runs outside the VPN: your public IP is visible to the provider's API and the DNS-over-HTTPS resolver."
    if (( DRY_RUN )); then run docker run --rm -v "$FOLDER_FOR_DATA/gluetun:/gluetun" "$img" update -providers "$p"; return 0; fi
    install -d "$FOLDER_FOR_DATA/gluetun"
    vpn_update_status running "updating the $p server list"
    before=$(find "$FOLDER_FOR_DATA/gluetun" -maxdepth 2 -name '*.json' -print0 2>/dev/null | sort -z | xargs -0r sed -E 's/"timestamp": ?[0-9]+//g' | md5sum)
    # 1) the published list (no account): never older than what Gluetun's images ship
    local pub=""
    if vpn_fetch_published_list "$p"; then log_ok "Server list: $VPN_PUB_INFO (github.com/qdm12/gluetun-servers)"; pub=$VPN_PUB_INFO
    else log_info "Server list: $VPN_PUB_INFO"; fi
    # 2) the provider's own API, through Gluetun's updater. ProtonVPN: needs the account, and Proton may ask for a
    #    CAPTCHA that Gluetun gives 20 seconds to solve, so it is only asked from the menu, with someone there.
    local out="" rc=0 tmpo line url why="" result=ok ask_api=1
    if [[ "$p" == protonvpn ]]; then
        if [[ -z "$e" || -z "$pw" ]]; then
            ask_api=0; out="(no Proton account set: Proton's API not asked)"
        elif ! is_tty; then
            ask_api=0; out="(unattended: the published list only; Proton sign-in runs from the installer menu, 8 -> 5)"
        elif confirm "Also sign in to Proton for its newest list? (Proton may ask for a CAPTCHA)" y; then
            log_info "Have a browser ready. If a CAPTCHA link appears, open it right away: Gluetun retries after 20 seconds."
            read -rp "  Press Enter to start..." _ || true
        else
            ask_api=0; out="(Proton sign-in skipped)"
        fi
    fi
    if (( ! ask_api )); then
        rc=0
    else
        tmpo=$(mktemp); local live=0
        if is_tty; then live=1; fi                         # (inside the loop stdin is the pipe)
        # credentials travel as environment variables, never on this host's docker command line. The output is shown
        # live in a terminal: Proton may ask for a CAPTCHA, and Gluetun waits only 20 seconds for it to be solved.
        { PE=$e PP=$pw docker run --rm -e PE -e PP -e PROV="$p" -v "$FOLDER_FOR_DATA/gluetun:/gluetun" \
            --entrypoint /bin/sh "$img" -c 'set -- update -providers "$PROV"
                [ -n "$PE" ] && set -- "$@" -proton-email "$PE" -proton-password "$PP"
                exec /gluetun-entrypoint "$@"' 2>&1 && echo "MS_RC=0" || echo "MS_RC=$?"; } | while IFS= read -r line; do
            printf '%s\n' "$line" >>"$tmpo"
            [[ "$line" == MS_RC=* ]] && continue
            if [[ "$line" == *"human verification"* ]]; then
                url=$(sed -nE 's/.*complete it: (https?:[^ ]+[^. ]).*/\1/p' <<<"$line")
                printf '\n  %s>>> Proton asks for a CAPTCHA. Open this link NOW and solve it; Gluetun retries in 20 seconds:%s\n\n      %s\n\n' \
                    "$Y" "$NC" "${url:-(see the line above)}"
            elif (( live )); then
                printf '    %s\n' "$line"
            fi
        done
        out=$(cat "$tmpo"); rm -f "$tmpo"
        rc=$(sed -n 's/^MS_RC=//p' <<<"$out" | tail -n 1); rc=${rc:-1}
        out=$(grep -v '^MS_RC=' <<<"$out" || true)
    fi
    printf '%s\n' "$out" >>"${LOG_FILE:-/dev/null}"
    if (( rc )); then
        if grep -qiE 'captcha|human verification|code 12087|code 9001' <<<"$out"; then
            why="Proton asked for a CAPTCHA (human verification) and it was not solved within Gluetun's 20 seconds. Try again (8 -> 5) with a browser ready; afterwards Proton usually lets this host sign in without one."
        else
            why=$(grep -E 'ERROR|error' <<<"$out" | tail -n 1 | sed -E 's/^[0-9TZ:.-]+ //' | cut -c1-240)
            why=${why:-the updater exited with code $rc}
        fi
        is_tty || printf '%s\n' "$out" | tail -n 8 | sed 's/^/    /'
        log_warn "Provider update failed: $why"
        result=failed
    fi
    after=$(find "$FOLDER_FOR_DATA/gluetun" -maxdepth 2 -name '*.json' -print0 2>/dev/null | sort -z | xargs -0r sed -E 's/"timestamp": ?[0-9]+//g' | md5sum)
    if [[ "$result" == ok ]] && (( ! ask_api )); then
        vpn_update_status ok "${pub:-$VPN_PUB_INFO} (published list; no Proton sign-in)"
    elif [[ "$result" == ok ]]; then
        log_ok "Server list updated in $FOLDER_FOR_DATA/gluetun (servers/ or servers.json, depending on the Gluetun version)"
        vpn_update_status ok "$(grep -oE '[0-9]+ servers' <<<"$out" | tail -n 1 || true)${pub:+; $pub}"
    elif [[ -n "$pub" ]]; then
        vpn_update_status partial "$why Meanwhile: $pub."
    else
        vpn_update_status failed "$why"
    fi
    if [[ "$before" == "$after" ]]; then
        log_info "The list did not change; Gluetun keeps running."
    elif docker ps -q --filter 'name=^gluetun$' | grep -q .; then
        # Gluetun reads the list at start; recreating it (and the apps that share its network) keeps them connected
        if { compose_run up -d --force-recreate gluetun && compose_run up -d; } >>"${LOG_FILE:-/dev/null}" 2>&1; then
            log_ok "Gluetun restarted with the new list (and the apps behind it)"
        else
            log_warn "Gluetun could not be restarted; it uses the new list from its next start."
        fi
    fi
    return 0    # the outcome (ok / partial / failed, with the reason) is in the status file and was printed above
}

# vpn_server_units -- ProtonVPN: a timer runs the host-side server-list update every VPN_SERVERS_UPDATE_PERIOD
readonly UNIT_VPNSRV="mediastack-vpn-servers"
vpn_server_units() {
    local ud=${MS_UNIT_DIR:-/etc/systemd/system} svc timer chg=0 per
    command -v systemctl >/dev/null 2>&1 || return 0
    if ! vpn_updates_on_host || ! svc_enabled gluetun; then
        if [[ -f "$ud/$UNIT_VPNSRV.timer" ]]; then
            run systemctl disable --now "$UNIT_VPNSRV.timer" 2>/dev/null || true
            run rm -f "$ud/$UNIT_VPNSRV.timer" "$ud/$UNIT_VPNSRV.service"
            run systemctl daemon-reload 2>/dev/null || true
            log_ok "VPN server-list timer removed ($UNIT_VPNSRV.timer)"
        fi
        return 0
    fi
    per=$(vpn_update_period)
    svc="[Unit]
Description=mediastack-installer: update Gluetun's ${CFG[VPN_SERVICE_PROVIDER]} server list (outside the VPN)
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$MS_INSTALL_BIN --helper vpn-servers --yes
TimeoutStartSec=30min"
    timer="[Unit]
Description=mediastack-installer: Gluetun server list every $per

[Timer]
OnBootSec=1h
OnUnitActiveSec=$per
RandomizedDelaySec=15min

[Install]
WantedBy=timers.target"
    if [[ "$(cat "$ud/$UNIT_VPNSRV.service" 2>/dev/null)" != "$svc" ]]; then printf '%s\n' "$svc" | write_file "$ud/$UNIT_VPNSRV.service" 644 root:root; chg=1; fi
    if [[ "$(cat "$ud/$UNIT_VPNSRV.timer" 2>/dev/null)" != "$timer" ]]; then printf '%s\n' "$timer" | write_file "$ud/$UNIT_VPNSRV.timer" 644 root:root; chg=1; fi
    if (( chg )); then
        run systemctl daemon-reload
        run systemctl enable "$UNIT_VPNSRV.timer"
        run systemctl restart "$UNIT_VPNSRV.timer"
        log_ok "VPN server list: updated from this host every $per ($UNIT_VPNSRV.timer; Gluetun's own updater is rate-limited by GitHub inside the VPN)"
    elif ! systemctl is-active --quiet "$UNIT_VPNSRV.timer" 2>/dev/null; then
        run systemctl enable --now "$UNIT_VPNSRV.timer"
    fi
    return 0
}

# wg_dump_eval DUMP -> "PUBKEY ENDPOINT HANDSHAKE RX TX PEERKEY LISTENPORT" from 'wg show all dump' (first interface + first peer)
wg_dump_eval() {
    awk -F'\t' 'NF == 5 && !ifc {ifc = $1; pub = $3; lp = $4; next}
                 NF >= 9 && $1 == ifc && !done {print pub, $4, $6, $7, $8, $2, lp; done = 1}' <<<"$1"
}

# docker_egress_test [NETWORK] -> ok | fail | unknown : can a throwaway container on NETWORK reach the internet?
docker_egress_test() {
    local out net=${1:-bridge}
    out=$(timeout 30 docker run --rm --network "$net" --entrypoint /bin/sh "$(gluetun_image)" -c \
          'command -v nslookup >/dev/null || { echo unknown; exit 0; }; nslookup github.com 1.1.1.1 >/dev/null 2>&1 && echo ok || echo fail' 2>/dev/null | tail -n1)
    printf '%s' "${out:-unknown}"
}

# vpn_wg_probe -- read WireGuard's own state inside Gluetun's network namespace (handshake, bytes)
vpn_wg_probe() {
    [[ "${CFG[VPN_TYPE]}" == wireguard ]] || return 0
    local pid dump r pub ep hs rx tx peer lport i eg
    if ! command -v wg >/dev/null 2>&1; then
        log_info "Install wireguard-tools on the host (apt-get install wireguard-tools) to see Gluetun's WireGuard handshake state here."
        return 0
    fi
    pid=$(docker inspect -f '{{.State.Pid}}' gluetun 2>/dev/null || echo 0)
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || { log_info "Gluetun is not running, so its WireGuard state cannot be read."; return 0; }
    log_info "Watching Gluetun's WireGuard interface for up to 15 s..."
    for (( i = 0; i < 8; i++ )); do
        dump=$(nsenter -t "$pid" -n wg show all dump 2>/dev/null || true)
        r=$(wg_dump_eval "$dump")
        read -r pub ep hs rx tx peer lport <<<"$r"
        [[ -n "$hs" && "$hs" != 0 ]] && break
        sleep 2
    done
    if [[ -z "$r" ]]; then log_info "No WireGuard interface found in Gluetun (it may be between restarts)."; return 0; fi
    log_info "Gluetun WireGuard: interface public key $pub, server $ep (server key $peer), source port ${lport:-?}, sent ${tx:-0} B, received ${rx:-0} B, handshake $([[ "$hs" != 0 ]] && date -d "@$hs" '+%T' || echo never)"
    if [[ "$hs" == 0 ]]; then
        log_warn "No WireGuard handshake from inside Gluetun (sent handshake requests, no answer)."
        log_warn "  1) Interface public key: compare with the 'public key' 'wg show' printed for a working config;"
        log_warn "     different -> re-import the working wg0.conf (Settings -> VPN, answer y to replace)."
        log_warn "  2) Server key: must equal [Peer] PublicKey in that wg0.conf."
        local snet sbr eg2 nroutes sub
        sub=$(stack_subnet)
        nroutes=$(ip -4 route show 2>/dev/null | grep -c "^${sub%/*}/" || true)
        if [[ -n "$sub" ]] && (( nroutes > 1 )); then
            log_warn "  3) The host has $nroutes routes for the stack's subnet $sub (two Docker networks share it):"
            ip -4 route show 2>/dev/null | grep "^${sub%/*}/" | sed 's/^/       /'
            log_warn "     The server's answers are routed to the wrong bridge (a 'linkdown' route still counts). Run Apply: it removes"
            log_warn "     the duplicate network or orphaned bridge."
            return 0
        fi
        snet=$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' gluetun 2>/dev/null | awk '{print $1}')
        log_info "Testing whether containers can reach the internet (DNS to 1.1.1.1 from throwaway containers)..."
        eg=$(docker_egress_test bridge)
        eg2=unknown
        [[ -n "$snet" && "$snet" != bridge ]] && eg2=$(docker_egress_test "$snet")
        if [[ "$eg" == ok && "$eg2" == fail ]]; then
            sbr="br-$(docker network inspect -f '{{.Id}}' "$snet" 2>/dev/null | cut -c1-12)"
            log_warn "  3) Containers on Docker's default bridge (docker0) reach the internet, but containers on the stack's network"
            log_warn "     '$snet' (host interface $sbr) do not: replies come back to the host and are not forwarded to $sbr."
            log_warn "     This is a HOST FIREWALL rule that allows docker0 only. Allow forwarding for Docker's bridges, e.g. in nftables:"
            log_warn "       iifname \"br-*\" accept; oifname \"br-*\" ct state established,related accept"
            log_warn "     Find it with: sudo nft list ruleset | grep -nE 'hook forward|policy|docker0|br-'"
            return 0
        fi
        [[ "$eg2" == fail ]] && eg=fail
        case "$eg" in
            fail) log_warn "  3) Containers on Docker's bridge cannot reach the internet: Docker forwarding/NAT on this host is broken, not the VPN."
                  log_warn "     Check: sysctl net.ipv4.ip_forward (must be 1); sudo iptables -t nat -S | grep MASQUERADE (Docker's NAT rule);"
                  log_warn "     a host nftables/firewall forward chain dropping docker0 traffic; then: sudo systemctl restart docker" ;;
            ok)   log_warn "  3) Other containers (also on the stack's network) reach the internet, so Docker NAT works. Watch where the handshake goes:"
                  if [[ -n "$lport" && "$lport" == "${ep##*:}" ]]; then
                      log_warn "     Gluetun sends FROM UDP port $lport (the same as the server port). If your router/firewall forwards inbound"
                      log_warn "     UDP $lport (e.g. its own WireGuard server or a port forward), or rewrites the source port, the server's answer"
                      log_warn "     never reaches Gluetun. A host test with wg-quick uses a random source port, which is why it works."
                  fi
                  log_warn "     sudo tcpdump -ni any udp and host ${ep%:*}   (requests should leave on the veth/br- AND your LAN interface, and the"
                  log_warn "     answers (92 bytes) should come back the same way; answers that arrive on the LAN interface but never appear on the"
                  log_warn "     br-/veth interface are dropped by this host's firewall/conntrack)"
                  log_warn "     Leaves the LAN interface without answers -> a firewall between this host and the internet treats NATed container"
                  log_warn "     UDP differently from the host's own (e.g. per-port rules, or a policy only allowing the host's WireGuard port)." ;;
            *)    log_info "  3) Could not test container egress here; run: docker run --rm alpine nslookup github.com 1.1.1.1" ;;
        esac
    elif [[ "${rx:-0}" -gt 0 ]]; then
        log_warn "WireGuard is connected (handshake and data), so the failure is above it: Gluetun's DNS (DNS over TLS, port 853) or its health-check targets. Read: sudo $MS_INSTALL_BIN --logs 200 gluetun"
    fi
}

diagnose_start_failure() {
    log_step "Why containers did not start"
    local bad lg ex hints
    bad=$(docker ps -a --filter "label=com.docker.compose.project=$PROJECT_NAME" --format '{{.Names}}\t{{.Status}}' 2>/dev/null \
          | awk -F'\t' '$2 !~ /^Up/ || $2 ~ /unhealthy/' || true)
    [[ -n "$bad" ]] && printf '%s\n' "$bad" | sed 's/^/    /' | head -n 20
    if [[ -n "$(docker ps -aq --filter name='^gluetun$' 2>/dev/null)" ]] && \
       [[ "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' gluetun 2>/dev/null)" != healthy ]]; then
        lg=$(docker logs --tail 200 gluetun 2>&1 || true)
        # Gluetun's own level field only: words like "failure"/"Authentication" also occur in its settings dump
        ex=$(grep -E '(^|[[:space:]])(ERROR|WARN|FATAL)[[:space:]]' <<<"$lg" | tail -n 12 || true)
        if [[ -n "$ex" ]]; then
            log_info "Gluetun log (last errors/warnings):"
            printf '%s\n' "$ex" | sed 's/^/    /'
        fi
        hints=$(vpn_log_hints "${ex:-$(tail -n 20 <<<"$lg")}")
        vpn_wg_probe
        if [[ -n "$hints" ]]; then
            while IFS= read -r ex; do log_warn "$ex"; done <<<"$hints"
        else
            log_info "No known cause matched; read the full log: sudo $MS_INSTALL_BIN --logs 200 gluetun"
        fi
    fi
    return 0
}

# wg_import FILE -- take PrivateKey/Address (+ PublicKey/Endpoint/PresharedKey) from a wg0.conf
wg_import() {
    local f=$1 pk addr pub psk ep host port ip
    pk=$(wg_value Interface PrivateKey "$f"); addr=$(wg_value Interface Address "$f")
    pub=$(wg_value Peer PublicKey "$f"); psk=$(wg_value Peer PresharedKey "$f"); ep=$(wg_value Peer Endpoint "$f")
    [[ -n "$pk" && -n "$addr" ]] || { log_error "No [Interface] PrivateKey/Address found; is this a WireGuard config?"; return 1; }
    SECRETS[WIREGUARD_PRIVATE_KEY]=$pk; SECRETS_DIRTY=1
    SECRETS[WIREGUARD_PRESHARED_KEY]=$psk   # blank when the new config has none (clears an old one)
    addr=${addr// /}
    if [[ "$(wg_addresses_usable "$addr")" != "$addr" ]]; then
        log_info "Address $addr: Docker gives Gluetun no IPv6 by default, so only $(wg_addresses_usable "$addr") is used."
    fi
    CFG[WIREGUARD_ADDRESSES]=$addr
    if [[ "${CFG[VPN_SERVICE_PROVIDER]}" == custom ]]; then
        [[ -n "$pub" && -n "$ep" ]] || { log_error "A custom WireGuard server needs [Peer] PublicKey and Endpoint"; return 1; }
        host=${ep%:*}; port=${ep##*:}; host=${host#[}; host=${host%]}
        if valid_ipv4 "$host"; then ip=$host
        else ip=$(getent ahostsv4 "$host" 2>/dev/null | awk 'NR==1 {print $1}' || true)
             [[ -n "$ip" ]] || { log_error "Cannot resolve the endpoint host '$host'"; return 1; }
             log_warn "Endpoint $host resolved to $ip; Gluetun needs an IP, so update it if the server's address changes."
        fi
        CFG[VPN_ENDPOINT_IP]=$ip; CFG[VPN_ENDPOINT_PORT]=$port; CFG[WIREGUARD_PUBLIC_KEY]=$pub
    else
        vpn_normalize
        [[ -n "$ep" ]] && log_info "Endpoint ${ep} is not used: Gluetun picks a ${CFG[VPN_SERVICE_PROVIDER]} server from its list (filters: countries/cities/hostnames)."
    fi
    log_ok "WireGuard settings imported (private key$( [[ -n "$psk" ]] && printf ' + preshared key') stored in the vault)"
}
wg_value() {   # wg_value SECTION KEY FILE
    awk -v s="[$1]" -v k="$2" '
        { line = $0; sub(/[#;].*/, "", line); gsub(/^[ \t]+|[ \t]+$/, "", line) }
        line ~ /^\[.*\]$/ { cur = line; next }
        cur == s && index(line, "=") { key = substr(line, 1, index(line, "=") - 1); gsub(/[ \t]/, "", key)
            if (tolower(key) == tolower(k)) { v = substr(line, index(line, "=") + 1); gsub(/^[ \t]+|[ \t]+$/, "", v); print v; exit } }' "$3"
}

# pick_conf KIND CFGKEY STOREFILE -- path, or 'paste' (KIND: ovpn | wg)
pick_conf() {
    local kind=$1 key=$2 store=$3 v tmp label
    label=$([[ $kind == ovpn ]] && echo "OpenVPN config (.ovpn)" || echo "WireGuard config (wg0.conf)")
    while :; do
        ask v "$label: file path, or 'paste' to paste it" "${CFG[$key]:-paste}"
        tmp=$(mktemp); chmod 600 "$tmp"
        if [[ "${v,,}" == paste ]]; then
            if (( ASSUME_YES )) || ! is_tty; then rm -f "$tmp"; die "Pasting needs a terminal; give a file path instead."; fi
            log_info "Paste the $label. Input ends 3 seconds after the paste, or type END / press Ctrl-D:"
            read_paste "$tmp" 1
        elif v_file "$v"; then
            cat "$v" >"$tmp"
        else
            log_warn "Not an existing file (absolute path): '$v'"; rm -f "$tmp"; continue
        fi
        if [[ "$kind" == ovpn ]] && ! grep -qE '^[[:space:]]*remote[[:space:]]' "$tmp"; then
            log_error "No 'remote' line found; that is not an OpenVPN client config."; rm -f "$tmp"; continue
        fi
        if [[ "$kind" == wg ]]; then
            if wg_import "$tmp"; then rm -f "$tmp"; return 0; fi
            rm -f "$tmp"; continue
        fi
        if (( DRY_RUN )); then CFG[$key]=$tmp; log_info "[dry-run] would store it as $store"; return 0; fi
        mkdir -p "$(dirname "$store")"; chmod 700 "$(dirname "$store")"
        install -m 600 "$tmp" "$store"; rm -f "$tmp"
        CFG[$key]=$store
        log_ok "Stored in $store (copied to Gluetun as $GLUETUN_OVPN_PATH on apply)"
        return 0
    done
}

cfg_vpn() {
    section "VPN (Gluetun)"
    local v u
    log_info "Gluetun provider names: ${GLUETUN_PROVIDERS[*]}"
    ask_valid "CFG[VPN_TYPE]" "VPN type (openvpn/wireguard)" "${CFG[VPN_TYPE]}" v_vpn "openvpn or wireguard"
    while :; do
        ask v "VPN provider" "${CFG[VPN_SERVICE_PROVIDER]}"
        v=${v,,}
        if [[ -z "$v" ]]; then
            { (( ASSUME_YES )) || ! is_tty; } && die "VPN_SERVICE_PROVIDER is not set. Set it in $CONF_FILE or run interactively."
            log_warn "A provider is required (or 'custom' with your own config)"; continue
        fi
        in_list "$v" "${GLUETUN_PROVIDERS[@]}" || log_warn "'$v' is not in the provider list above; Gluetun will refuse it unless it is newer than this list."
        CFG[VPN_SERVICE_PROVIDER]=$v; break
    done
    [[ -f "$SECRETS_FILE" ]] && load_secrets || SECRETS_LOADED=1
    if [[ "${CFG[VPN_TYPE]}" == wireguard ]]; then
        log_info "WireGuard: download a wg0.conf for this host from your provider; the installer takes the"
        log_info "private key (vault), address$( [[ $v == custom ]] && printf ', server endpoint and public key') from it."
        if secret_is_set WIREGUARD_PRIVATE_KEY && [[ -n "${CFG[WIREGUARD_ADDRESSES]}" ]] && ! confirm "Replace the stored WireGuard settings?" n; then :
        elif is_tty && ! (( ASSUME_YES )); then
            pick_conf wg VPN_WG_IMPORT_UNUSED "" || true
        fi
    elif [[ "$v" == custom ]]; then
        log_info "Custom OpenVPN: give your provider's .ovpn client config (inline certificates are fine)."
        if is_tty && ! (( ASSUME_YES )); then pick_conf ovpn VPN_CUSTOM_OVPN_FILE "$(vpn_dir)/custom.ovpn"
        else ask_valid "CFG[VPN_CUSTOM_OVPN_FILE]" "OpenVPN config file" "${CFG[VPN_CUSTOM_OVPN_FILE]}" v_file "an existing file"; fi
    fi
    if [[ "${CFG[VPN_TYPE]}" == openvpn ]] && is_tty && ! (( ASSUME_YES )); then
        if [[ "$v" != custom ]] || grep -qE '^[[:space:]]*auth-user-pass' "${CFG[VPN_CUSTOM_OVPN_FILE]:-/dev/null}" 2>/dev/null; then
            log_info "OpenVPN credentials: most providers issue separate OpenVPN/service credentials (not your account login)."
            ask u "OpenVPN username" "$( secret_is_set VPN_USERNAME && printf '%s' "${SECRETS[VPN_USERNAME]}")"
            if [[ -n "$u" && "$u" != "${SECRETS[VPN_USERNAME]:-}" ]]; then SECRETS[VPN_USERNAME]=$u; SECRETS_DIRTY=1; fi
            secret_is_set VPN_PASSWORD && log_info "A password is stored; press Enter to keep it."
            ask_secret u "OpenVPN password"
            if [[ -n "$u" ]]; then SECRETS[VPN_PASSWORD]=$u; SECRETS_DIRTY=1; fi
        fi
    fi
    vpn_normalize
    vpn_offer_provider_switch; v=${CFG[VPN_SERVICE_PROVIDER]}
    local k lbl
    [[ "$v" == custom ]] && log_info "Provider 'custom' connects to the server in your config, so server filters are not used."
    [[ "$v" == custom ]] || log_info "Server filters (all optional, comma-separated; blank = any server of the provider):"
    for k in SERVER_COUNTRIES SERVER_CITIES SERVER_HOSTNAMES SERVER_REGIONS; do
        [[ "$v" == custom ]] && break
        case "$k" in
            SERVER_COUNTRIES) lbl="Countries (e.g. Switzerland,Netherlands)" ;;
            SERVER_CITIES)    lbl="Cities (e.g. Zurich)" ;;
            SERVER_HOSTNAMES) lbl="Server hostnames (e.g. ch-01.protonvpn.net)" ;;
            SERVER_REGIONS)   lbl="Regions (not every provider has regions; ProtonVPN has none)" ;;
        esac
        if ! validate_key "$k" "${CFG[$k]}"; then
            log_warn "Stored $k '${CFG[$k]}' is not a list of names (pasted text?); cleared."; CFG[$k]=""
        fi
        while :; do
            ask "CFG[$k]" "$lbl" "${CFG[$k]}"
            validate_key "$k" "${CFG[$k]}" && break
            log_warn "That is not a list of names."; CFG[$k]=""
        done
    done
    if [[ "$v" != custom ]]; then
        log_info "Gluetun ships a server list that ages; it can refresh it itself (through the VPN) every N hours."
        ask_valid "CFG[VPN_SERVERS_UPDATE_PERIOD]" "Update the server list every (e.g. 480h, min 360h; off)" "${CFG[VPN_SERVERS_UPDATE_PERIOD]}" v_period "off or hours such as 480h"
        if [[ "$v" == protonvpn && "${CFG[VPN_SERVERS_UPDATE_PERIOD]}" != off ]]; then
            log_info "ProtonVPN serves its server list only to a logged-in account (stored: email in the config, password in the vault)."
            ask_valid "CFG[VPN_UPDATER_PROTON_EMAIL]" "Proton account email (blank = no automatic updates)" "${CFG[VPN_UPDATER_PROTON_EMAIL]}" v_email_opt "an email address or blank"
            if [[ -n "${CFG[VPN_UPDATER_PROTON_EMAIL]}" ]]; then
                secret_is_set UPDATER_PROTONVPN_PASSWORD && log_info "A password is stored; press Enter to keep it."
                ask_secret u "Proton account password"
                if [[ -n "$u" ]]; then SECRETS[UPDATER_PROTONVPN_PASSWORD]=$u; SECRETS_DIRTY=1; fi
            fi
        fi
    fi
    cfg_vpn_pf
    svc_enabled gluetun && log_info "Which apps use the VPN: main menu -> V."
    local probs l; probs=$(vpn_problems)
    if [[ -n "$probs" ]]; then while IFS= read -r l; do log_warn "VPN: $l"; done <<<"$probs"; else log_ok "VPN settings complete"; fi
}


# traefik_static_no_acme FILE -- drop the ACME resolver and the entrypoint's certResolver/domains
traefik_static_no_acme() {
    yaml_edit "$1" '
        function ind(s) { match(s, /[^ ]/); return RSTART - 1 }
        skip >= 0 { if ($0 ~ /^[[:space:]]*(#.*)?$/) next; if (ind($0) > skip) next; skip = -1 }
        /^[[:space:]]*certResolver:[[:space:]]*letsencrypt/ {next}
        /^[[:space:]]*domains:[[:space:]]*$/ {skip = ind($0); next}
        /^certificatesResolvers:/ {skip = 0; next}
        {print}'
}

# traefik_dynamic_file_cert FILE -- serve /etc/traefik/certs/{cert,key}.pem (works with sniStrict)
traefik_dynamic_file_cert() {
    yaml_edit "$1" '
        function ind(s) { match(s, /[^ ]/); return RSTART - 1 }
        skip >= 0 { if ($0 ~ /^[[:space:]]*(#.*)?$/) next; if (ind($0) > skip) next; skip = -1 }
        /^tls:[[:space:]]*$/ {
            print
            print "  certificates:"
            print "    - certFile: /etc/traefik/certs/cert.pem"
            print "      keyFile: /etc/traefik/certs/key.pem"
            next
        }
        /^[[:space:]]*defaultGeneratedCert:[[:space:]]*$/ {
            i = ind($0); p = sprintf("%" i "s", "")
            print p "defaultCertificate:"
            print p "  certFile: /etc/traefik/certs/cert.pem"
            print p "  keyFile: /etc/traefik/certs/key.pem"
            skip = i; next
        }
        {print}'
}

yaml_edit() {   # yaml_edit FILE AWKPROGRAM  (in place, keeps mode/owner)
    local f=$1 tmp
    tmp=$(mktemp "$f.XXXXXX")
    awk -v skip=-1 "$2" "$f" >"$tmp" || { rm -f "$tmp"; die "Editing $f failed"; }
    chmod --reference="$f" "$tmp"; chown --reference="$f" "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$f"
}

tls_install_selfsigned() {   # tls_install_selfsigned OUTDIR -- local CA + leaf, reissued when needed
    local out=$1
    ensure_local_ca
    if (( DRY_RUN )); then log_info "[dry-run] would issue/refresh the self-signed certificate in $out"; return 0; fi
    install -d -m 2775 "$out"
    if leaf_needs_reissue "$out/cert.pem"; then
        issue_leaf "$out"; state_set tls_sans "$(tls_sans)"
        log_ok "Self-signed certificate issued for $(tls_sans) (397 days; renewed automatically 30 days before expiry)"
    else
        log_ok "Self-signed certificate current ($(openssl x509 -in "$out/cert.pem" -noout -enddate | cut -d= -f2))"
    fi
}

tls_install_pair() {   # tls_install_pair CERT KEY OUTDIR -- validate, then install chain (leaf first) + plain key
    local c=$1 k=$2 out=$3
    tls_validate_pair "$c" "$k" || die "The certificate ($c) failed validation."
    if (( DRY_RUN )); then log_info "[dry-run] would install $c into $out"; return 0; fi
    install -d -m 2775 "$out"
    tls_write_chain "$c" "$k" "$out/cert.pem.new" || { rm -f "$out/cert.pem.new"; die "Writing the certificate chain failed."; }
    chmod 644 "$out/cert.pem.new"
    ( umask 077; tls_key_plain "$k" >"$out/key.pem.new" ) || { rm -f "$out/key.pem.new" "$out/cert.pem.new"; die "Decrypting $k failed."; }
    chmod 600 "$out/key.pem.new"
    mv -f "$out/key.pem.new" "$out/key.pem"; mv -f "$out/cert.pem.new" "$out/cert.pem"
    key_is_encrypted "$k" && log_ok "Encrypted key decrypted with the vault passphrase (Traefik's copy is root-only, 0600)"
    log_ok "Certificate installed: $(cert_field subject "$out/cert.pem"), expires $(openssl x509 -in "$out/cert.pem" -noout -enddate | cut -d= -f2)"
}

# ensure_tls -- run after copy_app_configs (which re-copies the upstream Traefik templates)
ensure_tls() {
    svc_enabled traefik || return 0
    local mode=${CFG[CERT_MODE]:-letsencrypt} out
    out=$(traefik_cert_dir)
    log_step "TLS certificate ($mode)"
    case "$mode" in
        letsencrypt)
            log_ok "Let's Encrypt wildcard for $(tls_zone) via Cloudflare DNS-01 (issued by Traefik)"
            return 0 ;;
        selfsigned) tls_install_selfsigned "$out" ;;
        manual)
            [[ -n "${CFG[TLS_CERT_FILE]}" && -n "${CFG[TLS_KEY_FILE]}" ]] \
                || die "CERT_MODE=manual needs TLS_CERT_FILE and TLS_KEY_FILE (Settings -> Access and certificates)."
            tls_install_pair "${CFG[TLS_CERT_FILE]}" "${CFG[TLS_KEY_FILE]}" "$out" ;;
        fetch|push)
            if [[ "$mode" == fetch ]] && ! cert_fetch; then
                CERT_FETCH_FAILED=1
                [[ -n "$(cert_source_pair)" ]] && log_warn "Using the last fetched certificate."
            fi
            local pair c k; pair=$(cert_source_pair)
            if [[ -z "$pair" ]]; then
                log_warn "No $([[ "$mode" == push ]] && echo pushed || echo fetched) certificate yet: Traefik serves a temporary self-signed one until it arrives."
                tls_install_selfsigned "$out"
            else
                read -r c k <<<"$pair"
                tls_install_pair "$c" "$k" "$out"
            fi ;;
    esac
    local st="$FOLDER_FOR_DATA/traefik/traefik.yaml" dy="$FOLDER_FOR_DATA/traefik/dynamic.yaml"
    if [[ -f "$st" && -f "$dy" ]]; then
        traefik_static_no_acme "$st"
        traefik_dynamic_file_cert "$dy"
        log_ok "Traefik serves /etc/traefik/certs/cert.pem (ACME resolver removed from its config)"
    else
        log_warn "Traefik config files missing in $FOLDER_FOR_DATA/traefik; certificate not wired"
    fi
}

# -----------------------------------------------------------------------------
# CERTIFICATE PULL (CERT_MODE=fetch) and PUSH (CERT_MODE=push) -- same model as docker-dashboard
#   fetch: scp the pair from CERT_FETCH_SOURCE (e.g. OPNsense acme.sh) daily, via a systemd timer
#   push : another host streams "chain + key" on stdin to a forced SSH command:
#            cat fullchain.pem privkey.pem | ssh mscertpush@host
#          The push user's key may only run "sudo -n mediastack-installer --cert-receive", and sudoers
#          allows only that exact command. The last stdout line is machine-readable and uses the same
#          protocol as docker-dashboard, so the same deployer can push to both:
#            DD-CERT-RECEIVE OK changed|unchanged sha256=<FP> notafter=<DATE> live=yes|no|n/a
#            DD-CERT-RECEIVE FAIL <reason>
# -----------------------------------------------------------------------------
cert_fetch_dir()   { printf '%s/certs-fetched' "$MS_CONF_DIR"; }
cert_push_dir()    { printf '%s/certs-pushed' "$MS_CONF_DIR"; }
cert_fetch_keyf()  { printf '%s/certfetch_ed25519' "$MS_CONF_DIR"; }
cert_fetch_hosts() { printf '%s/certfetch_known_hosts' "$MS_CONF_DIR"; }
readonly PUSH_MAX_BYTES=65536
readonly UNIT_CERT="mediastack-cert"
readonly CERT_RECEIVE_TAG="DD-CERT-RECEIVE"
CERT_FETCH_FAILED=0

# cert_source_pair -> "CERT KEY" for the file-based modes (blank when none is available yet)
cert_source_pair() {
    local d
    case "${CFG[CERT_MODE]}" in
        manual) printf '%s %s' "${CFG[TLS_CERT_FILE]}" "${CFG[TLS_KEY_FILE]}" ;;
        fetch)  d=$(cert_fetch_dir); [[ -s "$d/fullchain.pem" && -s "$d/privkey.pem" ]] && printf '%s %s' "$d/fullchain.pem" "$d/privkey.pem" ;;
        push)   d=$(cert_push_dir);  [[ -s "$d/fullchain.pem" && -s "$d/privkey.pem" ]] && printf '%s %s' "$d/fullchain.pem" "$d/privkey.pem" ;;
    esac
    return 0
}

cert_fetch() {   # scp the pair from CERT_FETCH_SOURCE into $(cert_fetch_dir)
    local src=${CFG[CERT_FETCH_SOURCE]%/} dst t k
    dst=$(cert_fetch_dir); k=$(cert_fetch_keyf)
    [[ -n "$src" ]] || { log_error "CERT_FETCH_SOURCE is not set (Settings -> Access / certs)."; return 1; }
    [[ -f "$k" ]] || { log_error "No fetch key yet: Certificate menu -> create fetch key (or --cert-fetch-key)."; return 1; }
    if (( DRY_RUN )); then run scp "$src/${CFG[CERT_FETCH_CERT]}" "$src/${CFG[CERT_FETCH_KEY]}" "$dst/"; return 0; fi
    t=$(mktemp -d)
    if ! scp -q -i "$k" -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new \
            -o UserKnownHostsFile="$(cert_fetch_hosts)" "$src/${CFG[CERT_FETCH_CERT]}" "$src/${CFG[CERT_FETCH_KEY]}" "$t/" 2>"$t/err"; then
        log_error "Fetching the certificate from $src failed: $(tr '\n' ' ' <"$t/err")"
        rm -rf "$t"; return 1
    fi
    if key_is_encrypted "$t/${CFG[CERT_FETCH_KEY]}"; then
        rm -rf "$t"; log_error "The fetched private key is encrypted; fetch/push need an unencrypted key (use manual mode for encrypted keys)."; return 1
    fi
    install -d -m 700 "$dst"
    if cmp -s "$t/${CFG[CERT_FETCH_CERT]}" "$dst/fullchain.pem" && cmp -s "$t/${CFG[CERT_FETCH_KEY]}" "$dst/privkey.pem"; then
        rm -rf "$t"; log_ok "Fetched from $src (unchanged)"; return 0
    fi
    install -m 600 "$t/${CFG[CERT_FETCH_KEY]}" "$dst/privkey.pem.new"
    install -m 644 "$t/${CFG[CERT_FETCH_CERT]}" "$dst/fullchain.pem.new"
    mv -f "$dst/privkey.pem.new" "$dst/privkey.pem"; mv -f "$dst/fullchain.pem.new" "$dst/fullchain.pem"
    rm -rf "$t"
    log_ok "Certificate fetched from $src"
}

cert_fetch_key() {
    local k; k=$(cert_fetch_keyf)
    if [[ ! -f "$k" ]]; then
        install -d -m 700 "$MS_CONF_DIR"
        run ssh-keygen -q -t ed25519 -N "" -C "mediastack@$(hostname -s)" -f "$k"
        log_ok "Created $k"
    fi
    log_info "Public key -- add it to the account named in CERT_FETCH_SOURCE (OPNsense: System -> Access -> Users -> Authorized keys):"
    printf '\n    %s\n\n' "$(cat "$k.pub" 2>/dev/null)"
}

pem_split() {   # pem_split IN CRT_OUT KEY_OUT -> certificates (in order) and the one private key
    awk -v c="$2" -v k="$3" '
        /^-----BEGIN CERTIFICATE-----/                       { o = c; nc++ }
        /^-----BEGIN ([A-Z]+ )?(ENCRYPTED )?PRIVATE KEY-----/ { o = k; nk++ }
        o != ""                                              { print > o }
        /^-----END /                                         { o = "" }
        END { exit (nc >= 1 && nk == 1) ? 0 : 1 }' "$1"
}

tls_fp() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//'; }
tls_https_port() {
    local p=""
    [[ -n "$FOLDER_FOR_YAML" && -f "$FOLDER_FOR_YAML/.env" ]] && p=$(env_get "$FOLDER_FOR_YAML/.env" REVERSE_PROXY_PORT_HTTPS || true)
    [[ "$p" =~ ^[0-9]+$ ]] || p=443
    printf '%s' "$p"
}
# tls_probe_name -> SNI for local checks. Traefik uses strict SNI, so the name must be covered by the certificate:
# a host under the zone matches a wildcard (*.zone); the bare zone is often NOT in a wildcard certificate.
tls_probe_name() { printf 'mediastack-probe.%s' "$(tls_zone)"; }
tls_live_fp() {   # what Traefik serves right now
    echo | timeout 5 openssl s_client -connect "127.0.0.1:$(tls_https_port)" -servername "$(tls_probe_name)" 2>/dev/null \
        | openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//'
}
traefik_running() { have_docker && docker ps -q --filter 'name=^traefik$' 2>/dev/null | grep -q .; }

# tls_ensure_live -- make Traefik serve cert.pem: it reloads on a dynamic-config change; if it still
# serves something else, restart it. Prints yes | no | n/a (Traefik not running).
tls_ensure_live() {
    local want i
    { [[ "${CFG[CERT_MODE]}" != letsencrypt ]] && svc_enabled traefik && traefik_running; } || { echo n/a; return 0; }
    (( DRY_RUN )) && { echo n/a; return 0; }
    local live
    want=$(tls_fp "$(traefik_cert_dir)/cert.pem")
    [[ -n "$want" ]] || { echo no; return 0; }
    live=$(tls_live_fp)
    [[ "$live" == "$want" ]] && { echo yes; return 0; }
    log_info "Checking that Traefik serves the current certificate (up to ~45 s)..." >&2
    touch "$FOLDER_FOR_DATA/traefik/dynamic.yaml" 2>/dev/null || true     # file provider watch -> reload
    for (( i = 0; i < 10; i++ )); do
        sleep 1; live=$(tls_live_fp); [[ "$live" == "$want" ]] && { echo yes; return 0; }
    done
    if [[ -z "$live" ]]; then
        # no TLS answer at all: restarting would not help and only interrupts the apps
        log_warn "No TLS answer from Traefik on 127.0.0.1:$(tls_https_port) for $(tls_probe_name); not restarting it." >&2
        log_warn "Check: sudo $MS_INSTALL_BIN --logs 50 traefik" >&2
        echo unknown; return 0
    fi
    log_info "Traefik still serves another certificate; restarting it" >&2
    docker restart traefik </dev/null >/dev/null 2>&1 3>&- 9>&- || true   # no inherited fds (ssh channel, lock)
    for (( i = 0; i < 30; i++ )); do sleep 1; [[ "$(tls_live_fp)" == "$want" ]] && { echo yes; return 0; }; done
    echo no
}

cert_receive_fail() { printf '%s FAIL %s\n' "$CERT_RECEIVE_TAG" "$*" >&3; _log_file ERROR "cert-receive: $*"; exit 1; }

cert_receive() {
    exec 3>&1 1>&2          # only the status line goes to stdout; diagnostics go to stderr
    [[ -f "$CONF_FILE" ]] || cert_receive_fail "not installed (no $CONF_FILE)"
    ensure_config; resolve_runtime
    [[ "${CFG[CERT_MODE]}" == push ]] || cert_receive_fail "CERT_MODE is ${CFG[CERT_MODE]}, not push"
    svc_enabled traefik || cert_receive_fail "Traefik is not enabled on this host (nothing serves the certificate)"
    (( DRY_RUN )) && { log_info "Dry run: would validate stdin and install it into $(cert_push_dir)"; return 0; }
    local t n before after state=unchanged d live notafter
    d=$(cert_push_dir)
    t=$(mktemp -d); chmod 700 "$t"
    # shellcheck disable=SC2064
    trap "rm -rf '$t'" EXIT
    # bounded read: a stalled or wrong client (scp/sftp) must not hold the lock
    timeout 30 head -c $((PUSH_MAX_BYTES + 1)) >"$t/in" || [[ $? != 124 ]] || cert_receive_fail "timed out waiting for input"
    n=$(wc -c <"$t/in")
    (( n > 0 )) || cert_receive_fail "nothing received on stdin"
    (( n <= PUSH_MAX_BYTES )) || cert_receive_fail "input larger than $PUSH_MAX_BYTES bytes"
    sed -i 's/\r$//' "$t/in"
    pem_split "$t/in" "$t/crt" "$t/key" || cert_receive_fail "expected certificate(s) followed by exactly one private key (PEM)"
    key_is_encrypted "$t/key" && cert_receive_fail "the private key is encrypted (push an unencrypted key)"
    openssl x509 -in "$t/crt" -noout 2>/dev/null || cert_receive_fail "certificate does not parse"
    tls_validate_pair "$t/crt" "$t/key" || cert_receive_fail "certificate rejected (key mismatch, no matching certificate or expired)"
    install -d -m 700 "$d"
    if ! cmp -s "$t/crt" "$d/fullchain.pem" || ! cmp -s "$t/key" "$d/privkey.pem"; then
        install -m 600 -o root -g root "$t/key" "$d/privkey.pem.new"
        install -m 644 -o root -g root "$t/crt" "$d/fullchain.pem.new"
        mv -f "$d/privkey.pem.new" "$d/privkey.pem"; mv -f "$d/fullchain.pem.new" "$d/fullchain.pem"
        log_ok "Stored the pushed certificate in $d"
    fi
    before=$(tls_fp "$(traefik_cert_dir)/cert.pem")
    ( ensure_tls ) || cert_receive_fail "installing the certificate for Traefik failed"
    after=$(tls_fp "$(traefik_cert_dir)/cert.pem")
    [[ "$before" != "$after" ]] && state=changed
    live=$(tls_ensure_live)
    [[ "$live" =~ ^(yes|n/a)$ ]] || log_warn "Could not confirm that Traefik serves the new certificate (live: $live)"
    notafter=$(openssl x509 -in "$(traefik_cert_dir)/cert.pem" -noout -enddate 2>/dev/null | sed 's/^notAfter=//; s/ /_/g')
    printf '%s OK %s sha256=%s notafter=%s live=%s\n' "$CERT_RECEIVE_TAG" "$state" "$after" "$notafter" "$live" >&3
    _log_file INFO "cert-receive: $state $after live=$live"
}

push_authorized_line() {   # push_authorized_line PUBKEY_LINE [FROM]
    local opts="restrict"
    [[ -n "${2:-}" ]] && opts+=",from=\"$2\""
    printf '%s,command="sudo -n %s --cert-receive" %s\n' "$opts" "$MS_INSTALL_BIN" "$1"
}
push_sudoers_line() { printf '%s ALL=(root) NOPASSWD: %s --cert-receive\n' "$1" "$MS_INSTALL_BIN"; }
push_sudoers_file() { printf '%s/mediastack-certpush' "${MS_SUDOERS_DIR:-/etc/sudoers.d}"; }

cert_push_setup() {   # cert_push_setup [PUBKEY_FILE|-]  -- create the push user, forced command and sudoers rule
    require_config; resolve_runtime
    local u=${CFG[CERT_PUSH_USER]} from=${CFG[CERT_PUSH_FROM]} src=${1:-} key="" home sud tmp au
    log_step "Certificate push receiver (user $u)"
    if [[ -n "$src" && "$src" != - ]]; then key=$(grep -m1 -E '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-[a-z0-9-]+) ' "$src" 2>/dev/null || true)
    elif [[ "$src" == - ]] || ! is_tty; then key=$(grep -m1 -E '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-[a-z0-9-]+) ' || true)
    else
        log_info "Paste the pushing machine's PUBLIC key (one line: ssh-ed25519 AAAA... comment)."
        log_info "On OPNsense, create it with: ssh-keygen -t ed25519 -N '' -f /root/ssl_certs/mediastack_push_ed25519"
        read -rp "  Public key: " key || true
    fi
    key=$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//' <<<"$key")
    [[ -n "$key" ]] && ssh-keygen -l -f /dev/stdin <<<"$key" >/dev/null 2>&1 || die "That is not an SSH public key."
    command -v sshd >/dev/null 2>&1 || [[ -x /usr/sbin/sshd ]] || log_warn "openssh-server is not installed: install it (apt-get install openssh-server) or pushes cannot arrive."
    command -v sudo >/dev/null 2>&1 || { log_info "Installing sudo"; run apt-get install -y -qq sudo; }
    [[ -x "$MS_INSTALL_BIN" ]] || install_self
    if ! id "$u" >/dev/null 2>&1; then
        run useradd --system --create-home --shell /bin/sh --comment "mediastack certificate push" "$u"
        log_ok "Created system user $u (no password; key login only)"
    fi
    # "!" (locked) makes sshd refuse even key logins when UsePAM is off; "*" = no password, keys still work
    [[ "$(getent shadow "$u" 2>/dev/null | cut -d: -f2)" == "*" ]] || run usermod -p '*' "$u"
    home=$(getent passwd "$u" | cut -d: -f6); [[ -n "$home" ]] || home="/home/$u"
    run install -d -m 700 -o "$u" -g "$u" "$home/.ssh"
    push_authorized_line "$key" "$from" | write_file "$home/.ssh/authorized_keys" 600 "$u:$u"
    sud=$(push_sudoers_file)
    if (( DRY_RUN )); then run write "$sud"
    else
        tmp=$(mktemp)
        push_sudoers_line "$u" >"$tmp"
        visudo -cf "$tmp" >/dev/null || { rm -f "$tmp"; die "visudo rejected the sudoers rule."; }
        install -d -m 750 "$(dirname "$sud")"; install -m 440 -o root -g root "$tmp" "$sud"; rm -f "$tmp"
        log_ok "Wrote $sud"
    fi
    au=$(sshd -T 2>/dev/null | awk 'tolower($1) == "allowusers" {$1 = ""; print}' || true)
    if [[ -n "${au// }" && " $au " != *" $u "* ]]; then
        log_warn "sshd has AllowUsers ($au): add $u there or the push is refused."
    fi
    [[ "${CFG[CERT_MODE]}" == push ]] || log_warn "CERT_MODE is ${CFG[CERT_MODE]}: pushes are refused until it is 'push' (Settings -> Access / certs)."
    log_info "Pushing side: user $u, host $(eff_local_ip), key = the private half of the key above."
    log_info "Test it from there:  cat fullchain.pem privkey.pem | ssh -i KEY $u@$(eff_local_ip)"
    log_info "Its TLS check must use a hostname under $(tls_zone) (Traefik uses strict SNI, so a probe by IP fails)."
    [[ -n "$from" ]] || log_info "Tip: set CERT_PUSH_FROM to the pushing machine's IP so the key only works from there."
}

cert_push_remove() {   # undo cert_push_setup (uninstall)
    local u=${CFG[CERT_PUSH_USER]:-mscertpush} sud
    sud=$(push_sudoers_file)
    [[ -f "$sud" ]] && run rm -f "$sud"
    if id "$u" >/dev/null 2>&1 && [[ "$(getent passwd "$u" | cut -d: -f5)" == "mediastack certificate push" ]]; then
        run userdel -r "$u" 2>/dev/null || true
        log_ok "Removed certificate push user $u"
    fi
    return 0
}

# cert_refresh -- timer/path-unit/menu entry point: fetch or re-read, install, reload Traefik if it changed
cert_refresh() {
    require_config; resolve_runtime
    [[ "${CFG[CERT_MODE]}" == manual ]] && load_secrets
    svc_enabled traefik || { log_info "Traefik is not enabled: nothing serves a certificate."; return 0; }
    [[ "${CFG[CERT_MODE]}" == letsencrypt ]] && { log_info "Let's Encrypt certificates are renewed by Traefik itself."; return 0; }
    local before after live
    before=$(tls_fp "$(traefik_cert_dir)/cert.pem")
    ensure_tls
    after=$(tls_fp "$(traefik_cert_dir)/cert.pem")
    live=$(tls_ensure_live)
    if [[ "$before" != "$after" ]]; then log_ok "New certificate installed (live: $live)"
    else log_info "Certificate unchanged (live: $live)"; fi
    [[ "$live" =~ ^(yes|n/a)$ ]] || log_warn "Could not confirm that Traefik serves $(traefik_cert_dir)/cert.pem (live: $live)"
    if (( CERT_FETCH_FAILED )); then   # non-zero for the timer's journal when the fetch itself failed
        log_error "The fetch failed; Traefik keeps serving the previous certificate."
        return 1
    fi
    return 0
}

cert_show() {
    require_config; resolve_runtime
    local f; f="$(traefik_cert_dir)/cert.pem"
    printf '  Mode: %s\n' "${CFG[CERT_MODE]}"
    case "${CFG[CERT_MODE]}" in
        fetch) printf '  Source: %s (%s, %s); last fetched copy: %s\n' "${CFG[CERT_FETCH_SOURCE]:-<unset>}" "${CFG[CERT_FETCH_CERT]}" "${CFG[CERT_FETCH_KEY]}" \
                      "$(date -r "$(cert_fetch_dir)/fullchain.pem" '+%F %T' 2>/dev/null || echo never)" ;;
        push)  printf '  Push user: %s (from: %s); last push stored: %s\n' "${CFG[CERT_PUSH_USER]}" "${CFG[CERT_PUSH_FROM]:-any}" \
                      "$(date -r "$(cert_push_dir)/fullchain.pem" '+%F %T' 2>/dev/null || echo 'never (temporary self-signed in use)')" ;;
    esac
    if [[ -f "$f" ]]; then
        openssl x509 -in "$f" -noout -subject -issuer -enddate -ext subjectAltName 2>&1 | sed 's/^/  /'
        printf '  sha256 %s\n  Served now: %s  (127.0.0.1:%s, SNI %s)\n' "$(tls_fp "$f")" "$(tls_live_fp || true)" "$(tls_https_port)" "$(tls_probe_name)"
    else
        log_info "No file-based certificate deployed (${CFG[CERT_MODE]})."
    fi
}

# cert_units -- systemd units: fetch = daily timer; manual = path watcher on the two files
cert_units() {
    local ud=${MS_UNIT_DIR:-/etc/systemd/system} want="" svc timer pathu
    svc="[Unit]
Description=mediastack-installer: refresh the Traefik TLS certificate
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$MS_INSTALL_BIN --cert-refresh --yes"
    timer="[Unit]
Description=mediastack-installer: fetch the TLS certificate daily

[Timer]
OnCalendar=*-*-* 05:23:00
RandomizedDelaySec=30min
Persistent=true

[Install]
WantedBy=timers.target"
    pathu="[Unit]
Description=mediastack-installer: deploy the TLS certificate when its files change

[Path]
PathChanged=${CFG[TLS_CERT_FILE]}
PathChanged=${CFG[TLS_KEY_FILE]}

[Install]
WantedBy=multi-user.target"
    if svc_enabled traefik; then
        case "${CFG[CERT_MODE]}" in
            fetch)  want=timer ;;
            manual) [[ -n "${CFG[TLS_CERT_FILE]}" && -n "${CFG[TLS_KEY_FILE]}" ]] && want=path ;;
        esac
    fi
    command -v systemctl >/dev/null 2>&1 || return 0
    local kind other changed
    for kind in timer path; do
        [[ "$kind" == "$want" ]] && continue
        if [[ -f "$ud/$UNIT_CERT.$kind" ]]; then
            run systemctl disable --now "$UNIT_CERT.$kind" 2>/dev/null || true
            run rm -f "$ud/$UNIT_CERT.$kind"
            [[ -z "$want" ]] && run rm -f "$ud/$UNIT_CERT.service"
            run systemctl daemon-reload 2>/dev/null || true
            log_ok "Removed $UNIT_CERT.$kind"
        fi
    done
    [[ -n "$want" ]] || return 0
    [[ "$want" == timer ]] && other=$timer || other=$pathu
    changed=0
    if [[ "$(cat "$ud/$UNIT_CERT.service" 2>/dev/null)" != "$svc" ]]; then printf '%s\n' "$svc" | write_file "$ud/$UNIT_CERT.service" 644 root:root; changed=1; fi
    if [[ "$(cat "$ud/$UNIT_CERT.$want" 2>/dev/null)" != "$other" ]]; then printf '%s\n' "$other" | write_file "$ud/$UNIT_CERT.$want" 644 root:root; changed=1; fi
    if (( changed )); then
        run systemctl daemon-reload
        run systemctl enable "$UNIT_CERT.$want"
        run systemctl restart "$UNIT_CERT.$want"
    elif ! systemctl is-active --quiet "$UNIT_CERT.$want" 2>/dev/null; then
        run systemctl enable --now "$UNIT_CERT.$want"
    fi
    [[ "$want" == timer ]] && log_ok "Daily certificate fetch: $UNIT_CERT.timer" || log_ok "Certificate file watcher: $UNIT_CERT.path"
    return 0
}

cfg_cert_transfer() {   # fetch / push details (Settings -> Access / certs)
    local c k
    case "${CFG[CERT_MODE]}" in
        fetch)
            section "Certificate fetch (pull)"
            log_info "The pair is copied daily over scp (and on every apply) from another machine, e.g. OPNsense acme.sh."
            ask_valid "CFG[CERT_FETCH_SOURCE]" "Source user@host:/folder (e.g. certsync@192.168.1.1:/var/etc/acme-client/certs/ID)" "${CFG[CERT_FETCH_SOURCE]}" v_fetchsrc "user@host:/absolute/folder"
            ask_valid "CFG[CERT_FETCH_CERT]" "Certificate (full chain) file name in that folder" "${CFG[CERT_FETCH_CERT]}" v_fname "a file name"
            ask_valid "CFG[CERT_FETCH_KEY]" "Private key file name in that folder" "${CFG[CERT_FETCH_KEY]}" v_fname "a file name"
            if [[ ! -f "$(cert_fetch_keyf)" ]] && confirm "Create the SSH key used for fetching now?" y; then cert_fetch_key; fi
            if [[ -f "$(cert_fetch_keyf)" ]] && is_tty && confirm "Try fetching now?" y; then
                cert_fetch && { read -r c k <<<"$(cert_source_pair)"; tls_validate_pair "$c" "$k" && log_ok "Fetched certificate is valid"; } || true
            fi ;;
        push)
            section "Certificate push"
            log_info "Another machine (e.g. the OPNsense certificate deployer) pushes chain + key over SSH when it renews."
            log_info "Until the first push, Traefik serves a temporary self-signed certificate."
            ask_valid "CFG[CERT_PUSH_USER]" "Local user the pushing machine logs in as" "${CFG[CERT_PUSH_USER]}" v_user "a user name"
            ask_valid "CFG[CERT_PUSH_FROM]" "Only accept pushes from (IP/CIDR list, blank = any)" "${CFG[CERT_PUSH_FROM]}" v_from_opt "IPs/CIDRs separated by commas"
            if [[ -f "$CONF_FILE" ]] && confirm "Set up the push user and its key now?" y; then save_config; cert_push_setup; fi
            [[ -f "$CONF_FILE" ]] || log_info "After the install, run Certificate menu -> set up push receiver (or --cert-push-setup)." ;;
    esac
    return 0
}

menu_cert() {
    while :; do
        load_config
        printf '\n  %sCertificate%s (%s)\n' "$B" "$NC" "${CFG[CERT_MODE]}"
        printf '   1) Refresh now          (fetch / re-read, reload Traefik if it changed)\n'
        printf '   2) Show certificate     (what is deployed and what is served)\n'
        printf '   3) Create / show fetch SSH key (pull mode)\n'
        printf '   4) Set up push receiver (user, key, sudoers)\n'
        printf '   5) Change mode / source (Settings -> Access / certs)\n'
        printf '   0) Back\n'
        local ch; read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) menu_action cert_refresh ;;
            2) menu_action cert_show ;;
            3) menu_action cert_fetch_key ;;
            4) menu_action cert_push_setup ;;
            5) cfg_access; cfg_manual_cert; cfg_cert_transfer
               [[ "${CFG[CERT_MODE]}" == letsencrypt ]] || CFG[CLOUDFLARE_DNS_ZONE]=${CFG[DOMAIN]}
               [[ "${CFG[SERVICE_PRESET]}" == custom ]] || apply_preset
               save_config
               confirm "Apply now so it takes effect?" y && menu_action stack_apply nopull ;;
            0|q) return 0 ;;
            *) continue ;;
        esac
        pause
    done
}

# -----------------------------------------------------------------------------
# COMPOSE
# -----------------------------------------------------------------------------
# compose_run ARGS...  -- project-scoped; vault secrets exported only into this subshell
compose_run() {
    (
        cd "$FOLDER_FOR_YAML" || exit 1
        local k
        for k in "${SECRET_KEYS[@]}"; do
            in_list "$k" "${SECRET_NON_ENV[@]}" && continue
            if [[ "${CFG[SECRETS_MODE]}" == vault ]]; then export "$k=${SECRETS[$k]:-}"; fi
        done
        ddns_export_secrets
        docker compose -p "$PROJECT_NAME" "$@"
    )
}

# image_id IMAGE -> local image ID (blank when not present)
image_id() { docker image inspect -f '{{.Id}}' "$1" 2>/dev/null || true; }

# compose_stream ARGS... -- docker compose with line-based progress. The log gets every line except
# the per-layer byte counters (Downloading 12.3MB / Extracting 4B); the console gets one updating
# status line (one line per image when not a terminal) plus anything that is not progress.
STREAM_AWK='
function clr() { if (st) { printf "\r\033[K"; st = 0 } }
function status(msg) { if (tty) { printf "\r\033[K  %s", substr(msg, 1, 100); st = 1; fflush() } }
function nm(s) { sub(/^[^A-Za-z0-9]*/, "", s); sub(/^Container +/, "", s); sub(/ +[A-Z][a-z]+( [a-z]+)?[ \t]*$/, "", s); return s }
{
    sub(/\r$/, ""); line = $0; show = line; sub(/^[ \t]+/, "", show)
    layer = (line ~ /^[ \t]*[0-9a-f]{12} /)
    if (layer && line ~ /(Downloading|Extracting|Waiting|Verifying Checksum|Pulling fs layer)/) next
    if (lf != "") { print line >> lf; fflush(lf) }
    if (layer || line ~ /^[ \t]*$/) next
    if (line ~ /[Ee]rror|failed|unhealthy|denied|not found|manifest unknown/) { clr(); print "  " show; fflush(); next }
    if (line ~ / Pulling[ \t]*$/) { status(sprintf("Pulling images: %d done, now %s", pulled, nm(line))); next }
    if (line ~ / Pulled[ \t]*$/) {
        pulled++
        if (tty) status(sprintf("Pulling images: %d done (%s)", pulled, nm(line)))
        else { print "  pulled: " nm(line); fflush() }
        next
    }
    if (line ~ /^[ \t]*Container /) {
        if (line ~ / (Started|Running|Healthy)[ \t]*$/) started[nm(line)] = 1
        status("Starting containers: " nm(line) " " $NF); next
    }
    if (line ~ /^[ \t]*(Network|Volume) /) next
    clr(); print "  " show; fflush()
}
END {
    clr()
    if (pulled) printf "  Pulled %d image(s)\n", pulled
    n = 0; for (k in started) n++
    if (n) printf "  %d container(s) started or running\n", n
}'
compose_stream() {
    if (( DRY_RUN )); then run compose_run "$@"; return 0; fi
    _log_file RUN "docker compose $*"
    local tty=0
    [[ -t 1 ]] && tty=1
    if compose_run --progress plain "$@" 2>&1 | awk -v lf="${LOG_FILE:-}" -v tty="$tty" "$STREAM_AWK"; then
        return 0
    else
        return "${PIPESTATUS[0]}"
    fi
}

# compose_pull -- pull with compact progress (see compose_stream) and report which images changed
#   PULL_EXCLUDE "svc ..." -- services not pulled (they keep their current image); PULL_REPORT FILE -- changed images
PULL_EXCLUDE="" PULL_REPORT=""
compose_pull() {
    local img a rc=0 s
    local -a imgs changed=() svcs=()
    local -A before=()
    mapfile -t imgs < <(compose_run config --images 2>/dev/null | sort -u)
    for img in "${imgs[@]}"; do [[ -n "$img" ]] && before[$img]=$(image_id "$img"); done
    if [[ -n "$PULL_EXCLUDE" ]]; then
        while IFS= read -r s; do [[ -n "$s" && " $PULL_EXCLUDE " != *" $s "* ]] && svcs+=("$s"); done < <(compose_run config --services 2>/dev/null)
        log_info "Pulling images for ${#svcs[@]} service(s); not updated: $PULL_EXCLUDE"
    else
        log_info "Pulling ${#imgs[@]} image(s); the first install can take several minutes..."
    fi
    # registries rate-limit bursts ("error from registry: retry-after ..., allowed: N/minute"): at most 4 pulls at a
    # time, and on a failure two more passes one image at a time (images already pulled are only checked again)
    local try=1 lim=4
    while :; do
        rc=0
        COMPOSE_PARALLEL_LIMIT=$lim compose_stream pull "${svcs[@]}" || rc=$?
        (( rc == 0 || try >= 3 )) && break
        log_warn "Some images did not download (the registry was busy or limited the rate); trying again in $((try * 15)) s, one image at a time..."
        sleep $((try * 15)); try=$((try + 1)); lim=1
    done
    (( rc == 0 )) || return "$rc"
    (( try > 1 )) && log_ok "All images downloaded on pass $try"
    for img in "${imgs[@]}"; do
        [[ -n "$img" ]] || continue
        a=$(image_id "$img")
        [[ -n "$a" && "$a" != "${before[$img]:-}" ]] && changed+=("$img")
    done
    [[ -n "$PULL_REPORT" ]] && printf '%s\n' "${changed[@]}" >"$PULL_REPORT"
    if (( ${#changed[@]} )); then
        log_ok "${#changed[@]} image(s) new or updated:"
        for img in "${changed[@]}"; do log_info "  $img"; done
    else
        log_ok "All ${#imgs[@]} image(s) already up to date"
    fi
}

# cidr_overlap A/n B/m -> 0 when the two IPv4 networks overlap
ip4_int() { local a b c d; IFS=. read -r a b c d <<<"$1"; printf '%s' $(( (a << 24) | (b << 16) | (c << 8) | d )); }
cidr_overlap() {
    [[ "$1" == */* && "$2" == */* ]] || return 1
    valid_ipv4 "${1%/*}" && valid_ipv4 "${2%/*}" || return 1
    local n=${1#*/} m=${2#*/} p mask
    p=$(( n < m ? n : m ))
    mask=$(( p == 0 ? 0 : (0xFFFFFFFF << (32 - p)) & 0xFFFFFFFF ))
    (( ($(ip4_int "${1%/*}") & mask) == ($(ip4_int "${2%/*}") & mask) ))
}

# stack_subnet -> DOCKER_SUBNET from the stack's .env
stack_subnet() { env_get "$FOLDER_FOR_YAML/.env" DOCKER_SUBNET 2>/dev/null || true; }

# network_conflicts -> "id|name|project|containers" for every Docker network overlapping the stack's subnet
network_conflicts() {
    local sub id line name proj subs cn x
    sub=$(stack_subnet); [[ -n "$sub" ]] || return 0
    while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        line=$(docker network inspect -f '{{.Name}}|{{index .Labels "com.docker.compose.project"}}|{{range .IPAM.Config}}{{.Subnet}} {{end}}|{{len .Containers}}' "$id" 2>/dev/null) || continue
        IFS='|' read -r name proj subs cn <<<"$line"
        for x in $subs; do
            if cidr_overlap "$x" "$sub"; then printf '%s|%s|%s|%s\n' "${id:0:12}" "$name" "$proj" "$cn"; break; fi
        done
    done < <(docker network ls -q --filter driver=bridge 2>/dev/null)
    return 0
}

# docker_bridge_ifaces -> host interface names of all Docker bridge networks (br-<id12> or a custom bridge.name)
docker_bridge_ifaces() {
    local id nm
    while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        nm=$(docker network inspect -f '{{index .Options "com.docker.network.bridge.name"}}' "$id" 2>/dev/null || true)
        if [[ -n "$nm" ]]; then echo "$nm"; else echo "br-${id:0:12}"; fi
    done < <(docker network ls -q --no-trunc --filter driver=bridge 2>/dev/null)
    return 0
}

# subnet_foreign_ifaces -> "IFACE CIDR" for host interfaces holding an address in the stack's subnet that are not
# Docker bridges (e.g. a bridge left behind by a removed Docker network: its route still captures the replies)
subnet_foreign_ifaces() {
    local sub dev cidr; local -a known
    sub=$(stack_subnet); [[ -n "$sub" ]] || return 0
    mapfile -t known < <(docker_bridge_ifaces)
    while read -r dev cidr; do
        [[ -n "$dev" ]] || continue
        cidr_overlap "$cidr" "$sub" || continue
        in_list "$dev" "${known[@]}" || printf '%s %s\n' "$dev" "$cidr"
    done < <(ip -4 -o addr show 2>/dev/null | awk '{print $2, $4}')
    return 0
}

# ensure_no_foreign_subnet_iface -- remove orphaned Docker bridges (br-<12 hex>, no ports) on the stack's subnet;
# anything else using that subnet is a real conflict
ensure_no_foreign_subnet_iface() {
    local dev cidr bad=""
    while read -r dev cidr; do
        [[ -n "$dev" ]] || continue
        if [[ "$dev" =~ ^br-[0-9a-f]{12}$ && -d "/sys/class/net/$dev/bridge" ]] && [[ -z "$(ls -A "/sys/class/net/$dev/brif" 2>/dev/null)" ]]; then
            log_warn "Host interface $dev ($cidr) is a bridge left by a Docker network that no longer exists; its route for the"
            log_warn "stack's subnet sends replies (e.g. Gluetun's WireGuard handshake answers) into it. Removing it."
            if run ip link delete "$dev"; then log_ok "Removed orphaned bridge $dev"; else bad+=" $dev"; fi
        else
            bad+=" $dev($cidr)"
        fi
    done < <(subnet_foreign_ifaces)
    [[ -z "$bad" ]] || die "Host interface(s)${bad} use the stack's subnet $(stack_subnet). Move them, or give MediaStack another DOCKER_SUBNET/DOCKER_GATEWAY in $FOLDER_FOR_YAML/.env."
    return 0
}

# ensure_stack_network -- exactly one Docker network may use the stack's subnet. A second one (left by an
# earlier run, a different project name or a duplicate "mediastack" network) gets its own host route for the
# same subnet, and replies to the containers (e.g. Gluetun's WireGuard handshake) are routed into it and lost.
ensure_stack_network() {
    local -a nets=() keep=(); local n id name proj cn foreign=""
    ensure_no_foreign_subnet_iface
    mapfile -t nets < <(network_conflicts)
    (( ${#nets[@]} > 1 )) || return 0
    log_warn "${#nets[@]} Docker networks use the stack's subnet $(stack_subnet); traffic back to the containers goes to the wrong one:"
    for n in "${nets[@]}"; do
        IFS='|' read -r id name proj cn <<<"$n"
        log_warn "  $name ($id, project ${proj:-none}, $cn container(s)) -> host interface br-$id"
        if [[ "$name" != "$PROJECT_NAME" && "$proj" != "$PROJECT_NAME" && "$cn" != 0 ]]; then foreign+=" $name"; fi
    done
    [[ -z "$foreign" ]] || die "Network(s)${foreign} belong to something else and are in use. Remove them, or give MediaStack another DOCKER_SUBNET/DOCKER_GATEWAY in $FOLDER_FOR_YAML/.env, then Apply again."
    log_info "Recreating the stack's network: stopping MediaStack's containers and removing the duplicate network(s)..."
    run_logged compose_run down --remove-orphans || true
    for n in "${nets[@]}"; do
        IFS='|' read -r id name proj cn <<<"$n"
        if run docker network rm "$id" >/dev/null 2>&1; then log_ok "Removed network $name ($id)"
        else keep+=("$name ($id)"); fi
    done
    (( ${#keep[@]} == 0 )) || die "Could not remove: ${keep[*]} (still in use?). Check: docker network inspect <id>"
    return 0
}

stop_excluded_containers() {
    local s cid
    while IFS= read -r s; do
        [[ -n "$s" ]] || continue
        cid=$(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT_NAME" \
                            --filter "label=com.docker.compose.service=$s" 2>/dev/null || true)
        if [[ -n "$cid" ]]; then run docker rm -f $cid >/dev/null; log_info "Removed container for excluded service '$s'"; fi
    done < <(excluded_services)
}

verify_services() {   # verify_services TIMEOUT_SECONDS -- wait (visibly) until every enabled service runs
    local timeout=${1:-240} waited=0 s st msg tty=0 settled
    local -a svcs bad
    local -A state
    [[ -t 1 ]] && tty=1
    mapfile -t svcs < <(compose_run config --services 2>/dev/null)
    log_info "Waiting up to ${timeout}s for ${#svcs[@]} services to be running..."
    while :; do
        bad=(); state=(); settled=1
        while IFS=$'\t' read -r s st; do [[ -n "$s" ]] && state[$s]=$st; done \
            < <(compose_run ps -a --format '{{.Service}}\t{{.State}}' 2>/dev/null)
        for s in "${svcs[@]}"; do
            st=${state[$s]:-missing}
            [[ "$st" == running ]] && continue
            bad+=("$s:$st")
            [[ "$st" =~ ^(exited|dead|created)$ ]] || settled=0   # restarting/starting may still come up
        done
        (( tty )) && printf '\r\033[K'
        (( ${#bad[@]} == 0 )) && { log_ok "All ${#svcs[@]} services running"; return 0; }
        # containers that exited or were never started will not change by waiting
        (( settled && waited >= 30 )) && break
        (( waited >= timeout )) && break
        msg="$(( ${#svcs[@]} - ${#bad[@]} ))/${#svcs[@]} running after ${waited}s; waiting for: ${bad[*]}"
        if (( tty )); then printf '  %s' "${msg:0:$(( ${COLUMNS:-120} - 4 ))}"
        elif (( waited % 30 == 0 )); then log_info "$msg"; fi
        sleep 5; waited=$((waited + 5))
    done
    log_warn "${#bad[@]} of ${#svcs[@]} services not running after ${waited}s: ${bad[*]}"
    log_warn "Check: sudo $MS_INSTALL_BIN --logs 100 <service>"
    return 1
}

# stack_apply pull|nopull  -- converge files, .env, folders, then bring the stack up
stack_apply() {
    local mode=${1:-pull}
    require_config; resolve_runtime; load_secrets
    [[ -f "$SECRETS_FILE" ]] && ensure_generated_secrets
    (( DRY_RUN )) || docker_up || die "Docker is not running/installed. Run the full install first."
    ensure_service_account
    fetch_upstream
    sync_preset
    deploy_files
    render_env
    ddns_migrate_legacy
    ddns_render
    write_override
    ensure_storage
    ensure_folders
    copy_app_configs
    ensure_tls
    write_homepage_config
    write_statusboard_app
    write_board_network
    write_ddns_custom_config
    ddns_publish_board
    write_pf_script
    write_qbt_init
    cert_units
    update_units
    vpn_server_units
    requests_units
    report_dependencies die
    log_step "Starting MediaStack ($mode)"
    if (( DRY_RUN )); then
        run compose_run config --quiet
        [[ "$mode" == pull ]] && run compose_run pull --quiet
        run compose_run up -d --remove-orphans --quiet-pull
        return 0
    fi
    vpn_preflight
    compose_run config --quiet || die "docker compose config failed (missing variables or invalid YAML)."
    log_ok "Compose configuration valid"
    ensure_stack_network
    stop_excluded_containers
    if [[ "$mode" == pull ]]; then
        compose_pull || die "Pulling images failed (network or registry problem); nothing was changed."
    fi
    if ! compose_stream up -d --remove-orphans; then
        diagnose_start_failure
        die "Some containers could not start (causes above). Fix them, then run Apply again."
    fi
    [[ "${CFG[DDNS_PROVIDER]:-none}" == records ]] && svc_enabled ddns-updater && ddns_mark_applied
    verify_services 240 || true
    traefik_ensure_middlewares
    ensure_app_hostnames
    ensure_qbt_localhost
    pf_qbt_resync || true
    guacamole_ensure_db
    statusboard_wire
    sync_heimdall
    sync_homarr
    abs_oidc_sync
    headscale_ensure_api_key
    statusboard_headscale_key
    headscale_join_tailscale
    log_info "URLs, ports and DNS names: menu L, or sudo $MS_INSTALL_BIN --urls"
    if [[ "${CFG[CERT_MODE]}" != letsencrypt ]] && svc_enabled traefik && [[ ! "$(tls_ensure_live)" =~ ^(yes|n/a)$ ]]; then
        log_warn "Traefik is not serving $(traefik_cert_dir)/cert.pem yet; check: sudo $MS_INSTALL_BIN --cert-show"
    fi
}

stack_stop() {
    require_config; resolve_runtime; load_secrets
    log_step "Stopping MediaStack (containers removed; data kept)"
    run_logged compose_run down --remove-orphans
    log_ok "Stack stopped"
}

# -----------------------------------------------------------------------------
# STATUS
# -----------------------------------------------------------------------------
show_status() {
    ensure_config; resolve_runtime
    # the checks below look at secrets: load the vault when it opens (status must never stop on a vault problem)
    if [[ -f "$SECRETS_FILE" ]] && ! (( SECRETS_LOADED )) && secrets_decrypt >/dev/null 2>&1; then load_secrets; fi
    log_step "MediaStack status"
    printf '  %-22s %s\n' "Installer" "v$SCRIPT_VERSION ($SCRIPT_PATH)"
    printf '  %-22s %s\n' "Config" "$( [[ -f "$CONF_FILE" ]] && echo "$CONF_FILE" || echo 'not configured')"
    printf '  %-22s %s\n' "Upstream (config)" "${CFG[UPSTREAM_REPO]}@${CFG[UPSTREAM_REF]:0:12} (${CFG[UPSTREAM_VARIANT]})"
    printf '  %-22s %s\n' "Upstream (deployed)" "$(state_get deployed_ref | cut -c1-12)"
    printf '  %-22s %s\n' "Secrets" "mode=${CFG[SECRETS_MODE]} backend=$( [[ -f "$SECRETS_FILE" ]] && secrets_file_backend || echo none)"
    printf '  %-22s %s\n' "Service account" "${CFG[SERVICE_USER]} ($PUID:$PGID)"
    printf '  %-22s %s\n' "Host IP / subnet" "$(eff_local_ip) / $(eff_local_subnet)  (iface ${DET_IFACE:-?})"
    printf '  %-22s %s\n' "Folders" "yaml=$FOLDER_FOR_YAML data=$FOLDER_FOR_DATA media=$FOLDER_FOR_MEDIA"
    printf '  %-22s %s\n' "Access / certificate" "${CFG[ACCESS_MODE]} / ${CFG[CERT_MODE]}$( [[ "${CFG[CERT_MODE]}" == selfsigned ]] && printf ' (CA: %s/ca.crt)' "$(tls_dir)")"
    printf '  %-22s %s\n' "Services" "preset=${CFG[SERVICE_PRESET]} player=${CFG[PLAYER]} tailscale=${CFG[TAILSCALE_CONTROL]}"
    printf '  %-22s %s\n' "" "disabled: ${CFG[DISABLED_SERVICES]:-none}  removed: ${CFG[REMOVED_SERVICES]:-none}  auto-off: $(forced_off | xargs)"
    if [[ "${CFG[CERT_MODE]}" != letsencrypt && -f "$(traefik_cert_dir)/cert.pem" ]]; then
        printf '  %-22s %s\n' "Certificate expires" "$(openssl x509 -in "$(traefik_cert_dir)/cert.pem" -noout -enddate 2>/dev/null | cut -d= -f2)"
    fi
    case "${CFG[CERT_MODE]}" in
        fetch) printf '  %-22s %s\n' "Certificate fetch" "${CFG[CERT_FETCH_SOURCE]:-<unset>}; last copy $(date -r "$(cert_fetch_dir)/fullchain.pem" '+%F %T' 2>/dev/null || echo never)" ;;
        push)  printf '  %-22s %s\n' "Certificate push" "user ${CFG[CERT_PUSH_USER]} from ${CFG[CERT_PUSH_FROM]:-any}; last push $(date -r "$(cert_push_dir)/fullchain.pem" '+%F %T' 2>/dev/null || echo 'never (temporary self-signed)')" ;;
    esac
    report_dependencies warn
    if svc_enabled ddns-updater; then
        printf '  %-22s %s\n' "Dynamic DNS" "${CFG[DDNS_PROVIDER]}: ${CFG[DDNS_RECORDS]:-${CFG[DDNS_CONFIG_FILE]:-<none>}}"
        local dl; while IFS= read -r dl; do [[ -n "$dl" ]] && log_warn "DDNS: $dl"; done <<<"$(ddns_problems)"
    fi
    if svc_enabled gluetun; then
        printf '  %-22s %s\n' "VPN" "${CFG[VPN_SERVICE_PROVIDER]:-<not set>} / ${CFG[VPN_TYPE]}"
        vpn_pf_status_line
        local vl; while IFS= read -r vl; do [[ -n "$vl" ]] && log_warn "VPN: $vl"; done <<<"$(vpn_problems)"
    fi
    printf '  %-22s %s\n' "Automatic updates" "$(auto_update_desc); last: $(auto_update_last_line)"
    local t p
    for t in MEDIA DATA; do
        p=$(target_path "$t")
        printf '  %-22s %s' "Storage ($t)" "$(storage_desc "$t")"
        if [[ "$(storage_type "$t")" != local ]]; then
            if is_mounted "$p"; then printf '  %s[mounted]%s %s' "$G" "$NC" "$(df -h --output=used,size "$p" 2>/dev/null | awk 'NR==2 {print $1 " used of " $2}')"
            else printf '  %s[NOT MOUNTED]%s' "$R" "$NC"; fi
        fi
        echo
    done
    if ! docker_up; then log_warn "Docker is not installed or not running."; return 0; fi
    echo
    docker ps -a --filter "label=com.docker.compose.project=$PROJECT_NAME" \
        --format 'table {{.Names}}\t{{.State}}\t{{.Status}}\t{{.Image}}' | sed 's/^/  /'
    local running total
    running=$(docker ps -q --filter "label=com.docker.compose.project=$PROJECT_NAME" | wc -l)
    total=$(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT_NAME" | wc -l)
    echo
    printf '  Containers running: %s/%s\n' "$running" "$total"
    if [[ -n "$(docker ps -q --filter "name=^${PG_CONTAINER}$")" ]]; then
        if docker exec "$PG_CONTAINER" pg_isready -q >/dev/null 2>&1; then log_ok "PostgreSQL accepting connections"
        else log_warn "PostgreSQL container up but not ready"; fi
    else
        log_info "PostgreSQL container not running"
    fi
    return 0
}

# -----------------------------------------------------------------------------
# POST-INSTALL HELPERS (native equivalents of the upstream scripts; no secrets echoed)
# -----------------------------------------------------------------------------
helper_prereq() {
    require_config; resolve_runtime; load_secrets
    docker_up || die "Docker is not running."
    [[ -f "$FOLDER_FOR_YAML/.env" ]] || die "$FOLDER_FOR_YAML/.env not found; run install first."
    PG_USER=$(env_get "$FOLDER_FOR_YAML/.env" POSTGRESQL_USERNAME || true)
    AUTH_DB=$(env_get "$FOLDER_FOR_YAML/.env" AUTHENTIK_DATABASE || true)
    GUAC_DB=$(env_get "$FOLDER_FOR_YAML/.env" GUACAMOLE_DATABASE || true)
    [[ -n "$PG_USER" && -n "$AUTH_DB" && -n "$GUAC_DB" ]] || die "POSTGRESQL_USERNAME / AUTHENTIK_DATABASE / GUACAMOLE_DATABASE missing in .env"
}
PG_USER="" AUTH_DB="" GUAC_DB=""

wait_postgres() {
    local t=${1:-180} w=0
    log_info "Waiting for PostgreSQL (up to ${t}s)..."
    until docker exec "$PG_CONTAINER" pg_isready -q -U "$PG_USER" >/dev/null 2>&1; do
        (( w >= t )) && { log_error "PostgreSQL not ready after ${t}s"; return 1; }
        sleep 3; w=$((w + 3))
    done
    log_ok "PostgreSQL ready"
}

pg_sql() {    # pg_sql DB   (SQL on stdin)
    PGPASSWORD="${SECRETS[POSTGRESQL_PASSWORD]}" docker exec -i -e PGPASSWORD "$PG_CONTAINER" \
        psql -v ON_ERROR_STOP=1 -q -U "$PG_USER" -d "$1"
}
pg_query() {  # pg_query DB SQL
    PGPASSWORD="${SECRETS[POSTGRESQL_PASSWORD]}" docker exec -e PGPASSWORD "$PG_CONTAINER" \
        psql -tAq -U "$PG_USER" -d "$1" -c "$2"
}

grant_sql() {  # grant_sql DB -> stdout
    cat <<EOF
GRANT CONNECT ON DATABASE "$1" TO "$PG_USER";
GRANT USAGE ON SCHEMA public TO "$PG_USER";
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO "$PG_USER";
GRANT SELECT, USAGE ON ALL SEQUENCES IN SCHEMA public TO "$PG_USER";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO "$PG_USER";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO "$PG_USER";
EOF
}

helper_authentik_db() {
    helper_prereq
    log_step "Secure Authentik database ($AUTH_DB)"
    wait_postgres || return 1
    [[ "$(pg_query postgres "SELECT 1 FROM pg_database WHERE datname='$AUTH_DB'")" == 1 ]] \
        || die "Database '$AUTH_DB' not found (PostgreSQL creates it on first start)."
    if (( DRY_RUN )); then log_info "[dry-run] would apply grants on $AUTH_DB"; return 0; fi
    grant_sql "$AUTH_DB" | pg_sql "$AUTH_DB"
    log_ok "Permissions applied on '$AUTH_DB'"
}

# pg_names_from_env -- PG_USER / AUTH_DB / GUAC_DB from .env (rc 1 when missing)
pg_names_from_env() {
    PG_USER=$(env_get "$FOLDER_FOR_YAML/.env" POSTGRESQL_USERNAME 2>/dev/null || true)
    AUTH_DB=$(env_get "$FOLDER_FOR_YAML/.env" AUTHENTIK_DATABASE 2>/dev/null || true)
    GUAC_DB=$(env_get "$FOLDER_FOR_YAML/.env" GUACAMOLE_DATABASE 2>/dev/null || true)
    [[ -n "$PG_USER" && -n "$GUAC_DB" ]]
}

# guacamole_ensure_db -- Guacamole needs its own database with its schema loaded ("An error has occurred" otherwise).
#   Creates the database and/or loads the schema when missing, then restarts Guacamole. Safe to run on every apply.
guacamole_ensure_db() {
    svc_enabled guacamole && svc_enabled postgresql || return 0
    (( DRY_RUN )) && { log_info "[dry-run] would check the Guacamole database"; return 0; }
    pg_names_from_env || { log_warn "Guacamole: POSTGRESQL_USERNAME / GUACAMOLE_DATABASE missing in .env"; return 0; }
    wait_postgres 120 >/dev/null || { log_warn "Guacamole: PostgreSQL not ready; database not checked (run Apply again)."; return 0; }
    local chg=0 schema=0 img
    if [[ "$(pg_query postgres "SELECT 1 FROM pg_database WHERE datname='$GUAC_DB'" 2>/dev/null)" != 1 ]]; then
        printf 'CREATE DATABASE "%s";\n' "$GUAC_DB" | pg_sql postgres || { log_warn "Guacamole: could not create database '$GUAC_DB'."; return 0; }
        log_ok "Guacamole database '$GUAC_DB' created"
        chg=1
    fi
    if [[ "$(pg_query "$GUAC_DB" "SELECT to_regclass('public.guacamole_user') IS NOT NULL" 2>/dev/null)" != t ]]; then
        img=$(compose_run config --images 2>/dev/null | grep -m1 -E '(^|/)guacamole/guacamole(:|$)' || true)
        [[ -n "$img" ]] || img=$(docker inspect -f '{{.Config.Image}}' guacamole 2>/dev/null || echo guacamole/guacamole)
        if ! docker run --rm "$img" /opt/guacamole/bin/initdb.sh --postgresql | pg_sql "$GUAC_DB"; then
            log_warn "Guacamole: loading the schema into '$GUAC_DB' failed (see $LOG_FILE)."; return 0
        fi
        log_ok "Guacamole schema loaded into '$GUAC_DB'"
        chg=1; schema=1
    fi
    (( chg )) || return 0
    grant_sql "$GUAC_DB" | pg_sql "$GUAC_DB" >/dev/null 2>&1 || true
    docker restart guacamole >/dev/null 2>&1 || true
    (( schema )) && log_warn "Guacamole's first login is guacadmin / guacadmin -- sign in and change it now."
    return 0
}

helper_guacamole_db() {
    helper_prereq
    log_step "Guacamole database ($GUAC_DB)"
    svc_enabled guacamole || die "Guacamole is not enabled (Settings -> Services)."
    local before; before=$(pg_query "$GUAC_DB" "SELECT to_regclass('public.guacamole_user') IS NOT NULL" 2>/dev/null || true)
    guacamole_ensure_db
    [[ "$before" == t ]] && log_ok "Database '$GUAC_DB' and its schema are already in place; nothing to do"
    return 0
}

helper_akadmin() {
    helper_prereq
    log_step "Reset Authentik 'akadmin' password"
    is_tty || die "This helper is interactive (needs a terminal)."
    local w=0
    until [[ "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$AUTHENTIK_CONTAINER" 2>/dev/null)" =~ ^(healthy|running)$ ]]; do
        (( w >= 240 )) && die "Authentik container not healthy after 240s"
        sleep 5; w=$((w + 5))
    done
    if (( DRY_RUN )); then log_info "[dry-run] would run: docker exec -it $AUTHENTIK_CONTAINER ak changepassword akadmin"; return 0; fi
    docker exec -it "$AUTHENTIK_CONTAINER" ak changepassword akadmin
    log_ok "akadmin password changed. Log in at https://$(svc_host authentik) or http://$(eff_local_ip):$(env_get "$FOLDER_FOR_YAML/.env" WEBUI_PORT_AUTHENTIK || echo 6080)"
}

helper_apikeys() {
    helper_prereq
    log_step "*ARR API keys"
    local d=$FOLDER_FOR_DATA name file key tok
    local -a rows=( "Bazarr:bazarr/config/config.yaml:"
                    "Lidarr:lidarr/config.xml:LIDARR_API_TOKEN"
                    "Mylar:mylar/mylar/config.ini:MYLAR_API_TOKEN"
                    "Prowlarr:prowlarr/config.xml:"
                    "Radarr:radarr/config.xml:RADARR_API_TOKEN"
                    "Readarr:readarr/config.xml:READARR_API_TOKEN"
                    "Sonarr:sonarr/config.xml:SONARR_API_TOKEN"
                    "Whisparr:whisparr/config.xml:WHISPARR_API_TOKEN" )
    local -A found=()
    local r
    for r in "${rows[@]}"; do
        IFS=: read -r name file tok <<<"$r"
        is_removed "${name,,}" && continue
        key=""
        if [[ -f "$d/$file" ]]; then
            case "$file" in
                *.xml)  key=$(sed -n 's:.*<ApiKey>\(.*\)</ApiKey>.*:\1:p' "$d/$file" | head -n1) ;;
                *.yaml) key=$(awk '/^auth:/ {a=1; next} a && /^[^ ]/ {a=0} a && /apikey:/ {print $2; exit}' "$d/$file" | tr -d "'\"") ;;
                *.ini)  key=$(sed -n 's/^api_key[[:space:]]*=[[:space:]]*//p' "$d/$file" | head -n1) ;;
            esac
        fi
        printf '  %-9s %s\n' "$name" "${key:-<not found: $d/$file>}"
        [[ -n "$key" && -n "$tok" ]] && found[$tok]=$key
    done
    (( ${#found[@]} )) || return 0
    if confirm "Store the found keys in the vault (used by unpackerr/homepage via .env tokens)?" y; then
        for tok in "${!found[@]}"; do SECRETS[$tok]=${found[$tok]}; done
        save_secrets
        log_info "Run Apply (menu 4/5) to push the tokens into the containers."
    fi
}

offer_post_install() {
    is_tty || { log_info "Post-install helpers: run '$MS_INSTALL_BIN' and use menu 8."; return 0; }
    log_step "Post-install helpers"
    if svc_enabled authentik; then
        confirm "Secure the Authentik database now?" y && { helper_authentik_db || log_warn "Authentik DB helper failed"; }
    fi
    if svc_enabled guacamole; then
        confirm "Create the Guacamole database now?" y && { helper_guacamole_db || log_warn "Guacamole DB helper failed"; }
    fi
    if svc_enabled authentik; then
        confirm "Set the Authentik 'akadmin' password now?" y && { helper_akadmin || log_warn "akadmin reset failed"; }
    fi
    return 0
}

# -----------------------------------------------------------------------------
# DETECTION
# -----------------------------------------------------------------------------
detect_existing_install() {
    local d wd
    if docker_up; then
        wd=$(docker ps -a --filter "label=com.docker.compose.project=$PROJECT_NAME" \
             --format '{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null | head -n1 || true)
        if [[ -n "$wd" && -f "$wd/.env" ]]; then printf '%s' "$wd"; return 0; fi
    fi
    for d in "${CFG[FOLDER_FOR_YAML]}" /docker /mediastack/compose /mediastack/appdata /mediastack /opt/mediastack /srv/mediastack; do
        if [[ -f "$d/docker-compose.yaml" && -f "$d/.env" ]] && grep -q "^COMPOSE_PROJECT_NAME=$PROJECT_NAME" "$d/.env"; then
            printf '%s' "$d"; return 0
        fi
    done
    return 0
}

detect_domain() {
    local d; d=$(hostname -d 2>/dev/null || true)
    case "$d" in ""|localdomain|local|lan|home|internal|home.arpa) return 0 ;; esac
    valid_domain "$d" && printf '%s' "$d"
    return 0
}

# detect_storage TARGET -- an existing, foreign mount at the target path becomes 'external'
detect_storage() {
    local t=$1 p; p=${CFG[FOLDER_FOR_$t]}
    [[ -n "$(fstab_current "$t")" ]] && return 0
    if is_mounted "$p"; then
        CFG[${t}_STORAGE]=external
        log_ok "$p is already mounted ($(findmnt -n -o FSTYPE --mountpoint "$p" 2>/dev/null) from $(mounted_source "$p")) -> storage 'external'"
    fi
    return 0
}

detect_defaults() {
    log_step "Detecting defaults"
    detect_network
    log_ok "Network: ${DET_IP:-?} on ${DET_IFACE:-?}, subnet ${DET_SUBNET:-?}"
    log_ok "Timezone: ${CFG[TIMEZONE]}"
    local found k v u
    found=$(detect_existing_install)
    if [[ -n "$found" ]]; then
        log_ok "Existing MediaStack install in $found (its .env provides defaults)"
        CFG[FOLDER_FOR_YAML]=$found
        LEGACY_ENV="$found/.env"
        for k in FOLDER_FOR_MEDIA FOLDER_FOR_DATA TIMEZONE VPN_TYPE VPN_SERVICE_PROVIDER SERVER_REGIONS \
                 CLOUDFLARE_EMAIL CLOUDFLARE_DNS_ZONE EMAIL_SERVER_HOST EMAIL_SERVER_PORT EMAIL_ADDRESS EMAIL_SENDER \
                 VPN_ENDPOINT_IP VPN_ENDPOINT_PORT WIREGUARD_PUBLIC_KEY WIREGUARD_ADDRESSES \
                 SERVER_COUNTRIES SERVER_CITIES SERVER_HOSTNAMES; do
            v=$(env_get "$LEGACY_ENV" "$k" || true)
            [[ -z "$v" ]] && continue
            looks_placeholder "$k" "$v" && continue
            [[ "$v" == /your-* || "$v" == *example.com || "$v" == "VPN provider name" ]] && continue
            CFG[$k]=$v
        done
        [[ -n "${CFG[CLOUDFLARE_DNS_ZONE]}" ]] && CFG[DOMAIN]=${CFG[CLOUDFLARE_DNS_ZONE]}
        v=$(env_get "$LEGACY_ENV" PUID || true)
        u=""
        [[ "$v" =~ ^[0-9]+$ && "$v" != 0 ]] && u=$(getent passwd "$v" | cut -d: -f1 || true)
        if [[ "$u" == docker ]]; then
            log_info "Existing install runs as user 'docker' (uid $v). Keeping the dedicated '${CFG[SERVICE_USER]}' default; data is re-owned on apply."
        elif [[ -n "$u" ]]; then
            CFG[SERVICE_USER]=$u; log_ok "Service account from existing PUID $v: $u"
        fi
    else
        log_info "No existing MediaStack install found"
    fi
    if [[ -z "${CFG[DOMAIN]}" ]]; then
        v=$(detect_domain)
        if [[ -n "$v" ]]; then CFG[DOMAIN]=$v; log_ok "Domain from host name: $v"; fi
    fi
    [[ -z "${CFG[CLOUDFLARE_DNS_ZONE]}" ]] && CFG[CLOUDFLARE_DNS_ZONE]=${CFG[DOMAIN]}
    detect_storage MEDIA
    detect_storage DATA
    return 0
}

# -----------------------------------------------------------------------------
# SETTINGS SECTIONS (shared by the first-run wizard and the Settings menu)
# -----------------------------------------------------------------------------
SECRETS_DIRTY=0

# ask_valid VAR "Prompt" DEFAULT VALIDATOR "hint"
ask_valid() {
    local __var=$1 __p=$2 __d=$3 __fn=$4 __hint=$5 __v=""
    while :; do
        ask __v "$__p" "$__d"
        if "$__fn" "$__v"; then printf -v "$__var" '%s' "$__v"; return 0; fi
        if (( ASSUME_YES )) || ! is_tty; then die "$__p: '$__v' is not valid ($__hint). Set it in $CONF_FILE or run interactively."; fi
        log_warn "Expected: $__hint"
    done
}
v_any()      { return 0; }
v_path()     { valid_abs_path "$1"; }
v_domain()   { valid_domain "$1"; }
v_ip_auto()  { [[ "$1" == auto ]] || valid_ipv4 "$1"; }
v_cidr_auto(){ [[ "$1" == auto ]] || valid_cidr "$1"; }
v_yesno()    { [[ "$1" =~ ^(yes|no)$ ]]; }
v_num()      { [[ "$1" =~ ^[0-9]+$ ]]; }
v_num_opt()  { [[ -z "$1" || "$1" =~ ^[0-9]+$ ]]; }
v_user()     { [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; }
v_vpn()      { [[ "$1" =~ ^(openvpn|wireguard)$ ]]; }
v_mode()     { [[ "$1" =~ ^(vault|env)$ ]]; }
v_backend()  { [[ "$1" =~ ^(auto|systemd-creds|openssl)$ ]]; }
v_variant()  { [[ "$1" =~ ^(full-download-vpn|mini-download-vpn|no-download-vpn)$ ]]; }
v_mtype()    { [[ "$1" =~ ^(local|smb|nfs|external)$ ]]; }
v_dtype()    { [[ "$1" =~ ^(local|nfs|external)$ ]]; }
v_smbver()   { [[ "$1" =~ ^(auto|1\.0|2\.0|2\.1|3|3\.0|3\.02|3\.1\.1)$ ]]; }
v_nfsver()   { [[ "$1" =~ ^(auto|3|4|4\.0|4\.1|4\.2)$ ]]; }
v_smb_remote() { valid_remote smb "$(normalize_remote smb "$1")"; }
v_nfs_remote() { valid_remote nfs "$(normalize_remote nfs "$1")"; }
v_access()   { [[ "$1" =~ ^(internet|lan)$ ]]; }
v_cert()     { [[ "$1" =~ ^(letsencrypt|selfsigned|manual|fetch|push)$ ]]; }
v_fetchsrc() { [[ -z "$1" || "$1" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.:_-]+:/[^[:space:]\']*$ ]]; }
v_fname()    { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }
v_ddns_records() {   # comma-separated DNS names, each a domain or *.domain
    local x; [[ -z "$1" ]] && return 0
    for x in ${1//,/ }; do valid_domain "${x#\*.}" || return 1; done
    return 0
}
v_period()   { [[ "$1" == off || "$1" =~ ^[0-9]+h$ ]]; }
v_email_opt(){ [[ -z "$1" || "$1" =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]]; }
v_from_opt() { [[ -z "$1" || "$1" =~ ^[0-9A-Fa-f.:/,*?]+$ ]]; }
v_preset()   { [[ "$1" =~ ^(core|full|custom)$ ]]; }
v_player()   { [[ "$1" =~ ^(jellyfin|plex|both)$ ]]; }
v_tscontrol(){ [[ "$1" =~ ^(tailscale|headscale)$ ]]; }
v_bformat()  { [[ "$1" =~ ^(host|portable)$ ]]; }
v_file()     { valid_abs_path "$1" && [[ -f "$1" ]]; }
section() { printf '\n  %s%s%s\n' "$B" "$1" "$NC"; }

cfg_paths() {
    section "Paths"
    while :; do
        ask_valid "CFG[FOLDER_FOR_MEDIA]" "Media folder (library + downloads; share mountpoint if remote)" "${CFG[FOLDER_FOR_MEDIA]}" v_path "absolute path without spaces"
        ask_valid "CFG[FOLDER_FOR_DATA]"  "App data folder (configs + databases)" "${CFG[FOLDER_FOR_DATA]}" v_path "absolute path without spaces"
        ask_valid "CFG[FOLDER_FOR_YAML]"  "Compose/.env folder" "${CFG[FOLDER_FOR_YAML]}" v_path "absolute path without spaces"
        local k; for k in FOLDER_FOR_MEDIA FOLDER_FOR_DATA FOLDER_FOR_YAML; do CFG[$k]=${CFG[$k]%/}; done
        if [[ "${CFG[FOLDER_FOR_DATA]}" == "${CFG[FOLDER_FOR_MEDIA]}" || "${CFG[FOLDER_FOR_DATA]}" == "${CFG[FOLDER_FOR_MEDIA]}"/* \
              || "${CFG[FOLDER_FOR_MEDIA]}" == "${CFG[FOLDER_FOR_DATA]}"/* ]]; then
            (( ASSUME_YES )) || ! is_tty && die "Media and app-data folders must be separate (neither inside the other)."
            log_warn "Media and app-data folders must be separate (neither inside the other)."; continue
        fi
        break
    done
}

cfg_access() {
    section "Access and certificates"
    log_info "internet = public domain via Traefik + Authentik SSO + CrowdSec (forward port 443 to this host)"
    log_info "lan      = LAN only: apps on their own ports; Traefik/Authentik/CrowdSec off in the Core preset"
    local old=${CFG[ACCESS_MODE]}
    ask_valid "CFG[ACCESS_MODE]" "Access mode (internet/lan)" "${CFG[ACCESS_MODE]}" v_access "internet or lan"
    if [[ "${CFG[ACCESS_MODE]}" != "$old" && "${CFG[ACCESS_MODE]}" == lan && "${CFG[CERT_MODE]}" == letsencrypt ]]; then
        CFG[CERT_MODE]=selfsigned
    fi
    log_info "Traefik certificate (used whenever Traefik runs):"
    log_info "  letsencrypt = trusted wildcard via Cloudflare DNS-01 (Cloudflare-hosted domain + API token)"
    log_info "  selfsigned  = local CA created on this host; import its ca.crt on your devices once"
    log_info "  manual      = your own certificate + key files (paths or pasted); re-copied on every apply"
    log_info "  fetch       = pulled over scp daily from another machine (e.g. OPNsense acme.sh)"
    log_info "  push        = another machine pushes it over SSH when it renews (e.g. the OPNsense deployer)"
    ask_valid "CFG[CERT_MODE]" "Certificate source (letsencrypt/selfsigned/manual/fetch/push)" "${CFG[CERT_MODE]}" v_cert "letsencrypt, selfsigned, manual, fetch or push"
}

# read_paste OUT [hidden] -- pasted text until a line "END", Ctrl-D, or 3 s without input once
# something has arrived (a terminal paste arrives in one burst, so multi-block chains and config
# files with blank lines are read whole). CR line endings are stripped.
read_paste() {
    local out=$1 hid=${2:-0} line n=0 rc stty_save=""
    local -a ro
    : >"$out"
    # Non-canonical mode: a paste whose last line has no newline is still delivered (in canonical
    # mode it would sit in the tty buffer and be fed to the NEXT prompt as its answer).
    if [[ -t 0 ]]; then stty_save=$(stty -g 2>/dev/null || true); stty -icanon -echoctl min 1 time 0 2>/dev/null || true; fi
    while :; do
        ro=(-r); (( hid )) && ro+=(-s); (( n )) && ro+=(-t 3)
        line=""; rc=0
        IFS= read "${ro[@]}" line || rc=$?
        line=${line%$'\r'}
        if (( rc )); then
            if [[ -n "$line" && "$line" != END && "$line" != end ]]; then   # unterminated last line
                printf '%s\n' "$line" >>"$out"; [[ -t 0 ]] && echo
            fi
            break
        fi
        [[ "$line" == END || "$line" == end ]] && break
        printf '%s\n' "$line" >>"$out"; n=$((n + 1))
    done
    if [[ -n "$stty_save" ]]; then stty "$stty_save" 2>/dev/null || true; fi
    (( hid )) && echo
    local body; body=$(cat "$out")            # drop trailing blank lines
    if [[ -n "$body" ]]; then printf '%s\n' "$body" >"$out"; else : >"$out"; fi
    return 0
}

# read_pem KIND OUT -- KIND=cert: the whole chain (any number of certificates, blank lines allowed);
#                      KIND=key : one private key, hidden, ends at its -----END ... KEY----- line
read_pem() {
    local kind=$1 out=$2 line n=0 ends
    if [[ "$kind" == cert ]]; then
        log_info "Paste the certificate chain (server certificate + intermediates, any order). Input ends"
        log_info "3 seconds after the paste, or type END / press Ctrl-D:"
        read_paste "$out"
        ends=$(grep -c -- '-----END CERTIFICATE-----' "$out" || true)
        (( ends > 0 )) || { log_error "No -----BEGIN/END CERTIFICATE----- block found in the pasted text"; return 1; }
        log_ok "Read $ends certificate(s)"
        return 0
    fi
    : >"$out"
    log_info "Paste the private key (input is hidden; it ends automatically at its -----END ...----- line):"
    while :; do
        IFS= read -rs line || break
        line=${line%$'\r'}
        [[ "$line" == END || "$line" == end ]] && break
        if [[ -z "$line" ]]; then
            # traditional encrypted keys need the blank line after their DEK-Info header
            if [[ -s "$out" ]]; then printf '\n' >>"$out"; fi
            continue
        fi
        printf '%s\n' "$line" >>"$out"; n=$((n + 1))
        [[ "$line" =~ ^-----END\ .*PRIVATE\ KEY-----$ ]] && break
    done
    echo
    grep -qE -- '-----BEGIN .*PRIVATE KEY-----' "$out" || { log_error "No private key block found in the pasted text"; return 1; }
    log_ok "Read the private key ($n lines)$(key_is_encrypted "$out" && printf ' -- encrypted')"
}

cert_field() { openssl x509 -in "$2" -noout -"$1" -nameopt RFC2253 2>/dev/null | sed 's/^[a-z]* *= *//'; }

# tls_chain_order CERTFILE KEYPUB DIR -> ordered cert files (leaf first, then each issuer)
#   rc 2: no certificate in the file; rc 1: none of the certificates matches the key
tls_chain_order() {
    local c=$1 kp=$2 d=$3 f leaf="" cur iss nxt n
    n=$(awk -v d="$d" '/-----BEGIN CERTIFICATE-----/ {n++; f = sprintf("%s/cert-%03d.pem", d, n)}
                       f {print > f}
                       /-----END CERTIFICATE-----/ {close(f); f = ""}
                       END {print n + 0}' "$c")
    (( n > 0 )) || return 2
    local -a all order rest
    all=("$d"/cert-*.pem)
    for f in "${all[@]}"; do
        if [[ "$(openssl x509 -in "$f" -noout -pubkey 2>/dev/null)" == "$kp" ]]; then leaf=$f; break; fi
    done
    [[ -n "$leaf" ]] || return 1
    order=("$leaf"); rest=()
    for f in "${all[@]}"; do [[ "$f" == "$leaf" ]] || rest+=("$f"); done
    cur=$leaf
    while (( ${#rest[@]} )); do
        iss=$(cert_field issuer "$cur")
        [[ "$iss" == "$(cert_field subject "$cur")" ]] && break        # self-signed: end of chain
        nxt=""
        for f in "${rest[@]}"; do [[ "$(cert_field subject "$f")" == "$iss" ]] && { nxt=$f; break; }; done
        [[ -n "$nxt" ]] || break
        order+=("$nxt")
        local -a keep=(); for f in "${rest[@]}"; do [[ "$f" == "$nxt" ]] || keep+=("$f"); done; rest=("${keep[@]}")
        cur=$nxt
    done
    printf '%s\n' "${order[@]}" "${rest[@]}"
}

# tls_write_chain CERT KEY OUT -- write the chain leaf-first (as Traefik expects)
tls_write_chain() {
    local d kp rc=0 ord
    d=$(mktemp -d)
    kp=$(tls_key_plain "$2" | openssl pkey -pubout 2>/dev/null) || kp=""
    ord=$(tls_chain_order "$1" "$kp" "$d") || rc=$?
    if (( rc == 0 )); then
        # shellcheck disable=SC2046
        cat $(printf '%s\n' "$ord") >"$3"
    fi
    rm -rf "$d"
    return $rc
}


# pick_pem KIND CFGKEY STOREFILE -- ask for a path, or 'paste' to paste the PEM (stored in STOREFILE)
pick_pem() {
    local kind=$1 key=$2 store=$3 v label tmp
    label=$([[ $kind == cert ]] && echo "Certificate (full chain)" || echo "Private key")
    while :; do
        ask v "$label: file path, or 'paste' to paste it" "${CFG[$key]:-paste}"
        if [[ "${v,,}" == paste ]]; then
            if (( ASSUME_YES )) || ! is_tty; then die "Pasting needs a terminal; set $key to a file path instead."; fi
            tmp=$(mktemp); chmod 600 "$tmp"
            if read_pem "$kind" "$tmp"; then
                if (( DRY_RUN )); then CFG[$key]=$tmp; log_info "[dry-run] would store it as $store"; return 0; fi
                mkdir -p "$(dirname "$store")"; chmod 700 "$(dirname "$store")"
                install -m "$([[ $kind == key ]] && echo 600 || echo 644)" "$tmp" "$store"; rm -f "$tmp"
                CFG[$key]=$store
                log_ok "Stored in $store"
                return 0
            fi
            rm -f "$tmp"; continue
        fi
        if v_file "$v"; then CFG[$key]=$v; return 0; fi
        log_warn "Not an existing file (absolute path): '$v'"
    done
}

# ask_key_passphrase KEYFILE -- encrypted keys: verify/ask the passphrase and keep it in the vault
ask_key_passphrase() {
    local k=$1 p tries=0
    if ! key_is_encrypted "$k"; then
        if secret_is_set TLS_KEY_PASSPHRASE; then SECRETS[TLS_KEY_PASSPHRASE]=""; SECRETS_DIRTY=1; fi
        return 0
    fi
    if secret_is_set TLS_KEY_PASSPHRASE && tls_key_plain "$k" >/dev/null; then
        log_ok "The key is encrypted; the stored passphrase opens it"; return 0
    fi
    log_info "The key is encrypted. Its passphrase is stored in the vault so every apply can decrypt it for Traefik."
    while (( tries < 3 )); do
        ask_secret p "Key passphrase"
        [[ -n "$p" ]] || break
        if tls_key_plain "$k" "$p" >/dev/null; then
            SECRETS[TLS_KEY_PASSPHRASE]=$p; SECRETS_DIRTY=1; log_ok "Passphrase OK"; return 0
        fi
        log_warn "That passphrase does not open the key."; tries=$((tries + 1))
    done
    log_warn "No working passphrase stored; apply will refuse until one is set."
    return 1
}

cfg_manual_cert() {
    [[ "${CFG[CERT_MODE]}" == manual ]] || return 0
    section "Manual certificate"
    log_info "Certificate chain (server certificate + intermediates, any order) covering $(tls_zone) and *.$(tls_zone),"
    log_info "plus its PEM private key"
    log_info "(encrypted keys are fine: you are asked for the passphrase). Give file paths -- e.g. where your"
    log_info "renewal job writes them, re-copied on every apply -- or paste the PEM text (stored in $(tls_dir))."
    [[ -f "$SECRETS_FILE" ]] && load_secrets || SECRETS_LOADED=1
    while :; do
        if (( ASSUME_YES )) || ! is_tty; then
            ask_valid "CFG[TLS_CERT_FILE]" "Certificate file" "${CFG[TLS_CERT_FILE]}" v_file "an existing file"
            ask_valid "CFG[TLS_KEY_FILE]"  "Private key file" "${CFG[TLS_KEY_FILE]}" v_file "an existing file"
        else
            pick_pem cert TLS_CERT_FILE "$(tls_dir)/manual-cert.pem"
            pick_pem key  TLS_KEY_FILE  "$(tls_dir)/manual-key.pem"
            ask_key_passphrase "${CFG[TLS_KEY_FILE]}" || true
        fi
        tls_validate_pair "${CFG[TLS_CERT_FILE]}" "${CFG[TLS_KEY_FILE]}" && { log_ok "Certificate and key match"; break; }
        { (( ASSUME_YES )) || ! is_tty; } && die "The manual certificate failed validation."
        confirm "Keep these anyway (apply will refuse until they validate)?" n && break
    done
}

cfg_network() {
    section "Domain and network"
    detect_network
    local old=${CFG[DOMAIN]}
    if [[ "${CFG[ACCESS_MODE]}" == lan ]]; then
        [[ -n "${CFG[DOMAIN]}" ]] || CFG[DOMAIN]=mediastack.lan
        ask_valid "CFG[DOMAIN]" "Domain for app hostnames (local DNS, e.g. home.lan; used when Traefik runs)" "${CFG[DOMAIN]}" v_domain "a domain such as home.lan"
    else
        ask_valid "CFG[DOMAIN]" "Public domain for app hostnames (auth.<domain>, ...)" "${CFG[DOMAIN]}" v_domain "a domain such as example.org"
    fi
    if [[ "${CFG[CERT_MODE]}" == letsencrypt ]]; then
        [[ -z "${CFG[CLOUDFLARE_DNS_ZONE]}" || "${CFG[CLOUDFLARE_DNS_ZONE]}" == "$old" ]] && CFG[CLOUDFLARE_DNS_ZONE]=${CFG[DOMAIN]}
        ask_valid "CFG[CLOUDFLARE_DNS_ZONE]" "Cloudflare DNS zone" "${CFG[CLOUDFLARE_DNS_ZONE]}" v_domain "a domain"
        ask "CFG[CLOUDFLARE_EMAIL]" "Cloudflare account email" "${CFG[CLOUDFLARE_EMAIL]}"
    else
        CFG[CLOUDFLARE_DNS_ZONE]=${CFG[DOMAIN]}   # hostname base for the Traefik labels
    fi
    log_info "Detected: ${DET_IP:-?} on ${DET_IFACE:-?}, subnet ${DET_SUBNET:-?}  ('auto' re-detects on every apply)"
    ask_valid "CFG[LOCAL_DOCKER_IP]" "Host LAN IP (auto or IPv4)" "${CFG[LOCAL_DOCKER_IP]}" v_ip_auto "auto or a.b.c.d"
    ask_valid "CFG[LOCAL_SUBNET]" "LAN subnet (auto or CIDR)" "${CFG[LOCAL_SUBNET]}" v_cidr_auto "auto or a.b.c.d/nn"
    ask "CFG[TIMEZONE]" "Timezone" "${CFG[TIMEZONE]}"
    [[ -f "/usr/share/zoneinfo/${CFG[TIMEZONE]}" ]] || log_warn "'${CFG[TIMEZONE]}' not found in /usr/share/zoneinfo"
}

cfg_storage() {
    local t=$1 p v ty
    p=${CFG[FOLDER_FOR_$t]}
    if [[ "$t" == MEDIA ]]; then
        section "Media storage  ($p)"
        log_info "local    = folder on this host's disks"
        log_info "smb      = SMB/CIFS share: Windows (NTFS), Samba, macOS, Synology/TrueNAS/QNAP SMB"
        log_info "nfs      = NFS export: Linux, TrueNAS, Synology, QNAP, Unraid"
        log_info "external = you already mount $p yourself (fstab, autofs, systemd); verified on apply"
        ask_valid "CFG[MEDIA_STORAGE]" "Media storage type (local/smb/nfs/external)" "${CFG[MEDIA_STORAGE]}" v_mtype "local, smb, nfs or external"
    else
        section "App-data storage  ($p)"
        log_info "Local disk is strongly recommended: PostgreSQL and the *ARR SQLite databases need reliable"
        log_info "locking. SMB is not offered (no POSIX ownership/modes; PostgreSQL and Traefik refuse to run)."
        ask_valid "CFG[DATA_STORAGE]" "App-data storage type (local/nfs/external)" "${CFG[DATA_STORAGE]}" v_dtype "local, nfs or external"
    fi
    ty=${CFG[${t}_STORAGE]}
    if [[ "$ty" == local ]] && is_mounted "$p" && [[ -z "$(fstab_current "$t")" ]]; then
        log_warn "$p is currently a mountpoint ($(mounted_source "$p")); 'external' is probably what you want."
    fi
    case "$ty" in
        smb)
            ask_valid v "SMB share (//server/share or \\\\server\\share)" "${CFG[${t}_REMOTE]}" v_smb_remote "//server/share"
            CFG[${t}_REMOTE]=$(normalize_remote smb "$v")
            load_secrets
            ask v "SMB username (blank = guest access)" "${SECRETS[${t}_SMB_USERNAME]:-}"
            if [[ "$v" != "${SECRETS[${t}_SMB_USERNAME]:-}" ]]; then SECRETS[${t}_SMB_USERNAME]=$v; SECRETS_DIRTY=1; fi
            if [[ -n "$v" ]]; then
                secret_is_set "${t}_SMB_PASSWORD" && log_info "A password is stored; press Enter to keep it."
                ask_secret v "SMB password"
                if [[ -n "$v" ]]; then SECRETS[${t}_SMB_PASSWORD]=$v; SECRETS_DIRTY=1; fi
                ask "CFG[${t}_SMB_DOMAIN]" "SMB domain / workgroup (blank = none)" "${CFG[${t}_SMB_DOMAIN]}"
            fi
            ask_valid "CFG[${t}_SMB_VERSION]" "SMB protocol (auto, 3.1.1, 3.0, 2.1, 2.0, 1.0)" "${CFG[${t}_SMB_VERSION]}" v_smbver "auto or a version"
            log_info "Windows/NTFS: share permissions must allow the account to modify; hardlinks work on NTFS."
            ;;
        nfs)
            ask_valid v "NFS export (server:/path)" "${CFG[${t}_REMOTE]}" v_nfs_remote "server:/export/path"
            CFG[${t}_REMOTE]=$(normalize_remote nfs "$v")
            ask_valid "CFG[${t}_NFS_VERSION]" "NFS version (auto, 4.2, 4.1, 4, 3)" "${CFG[${t}_NFS_VERSION]}" v_nfsver "auto or a version"
            log_info "With root_squash, the export must let UID/GID $(id -u "${CFG[SERVICE_USER]}" 2>/dev/null || echo "<service>") write (or set a fixed UID in Service account)."
            ;;
        external)
            is_mounted "$p" && log_ok "$p is mounted from $(mounted_source "$p")" \
                            || log_warn "$p is not mounted right now; apply will refuse until it is."
            ;;
    esac
    if [[ "$ty" =~ ^(smb|nfs)$ ]]; then
        ask "CFG[${t}_MOUNT_OPTS]" "Extra mount options (comma list, blank = none)" "${CFG[${t}_MOUNT_OPTS]}"
    fi
    if [[ "$ty" != local ]]; then
        ask_valid "CFG[${t}_MOUNT_REQUIRED]" "Make Docker wait for this mount at boot (yes/no)" "${CFG[${t}_MOUNT_REQUIRED]}" v_yesno "yes or no"
        log_info "Tip: Settings -> T) Test mounts the share temporarily and checks write + hardlink support."
    fi
}

cfg_account() {
    section "Service account"
    log_info "Containers run as this account (PUID/PGID). Best practice: a dedicated nologin system"
    log_info "account that is NOT in the docker group (docker group = root-equivalent)."
    ask_valid "CFG[SERVICE_USER]" "Service account name" "${CFG[SERVICE_USER]}" v_user "lowercase account name"
    if id "${CFG[SERVICE_USER]}" >/dev/null 2>&1; then
        log_ok "'${CFG[SERVICE_USER]}' exists (uid $(id -u "${CFG[SERVICE_USER]}"), gid $(id -g "${CFG[SERVICE_USER]}"))"
    else
        log_info "Fixed IDs matter for NFS: match the export's owner. SMB maps ownership itself. Blank = auto."
        ask_valid "CFG[SERVICE_UID]" "UID (blank = auto)" "${CFG[SERVICE_UID]}" v_num_opt "number or blank"
        ask_valid "CFG[SERVICE_GID]" "GID (blank = auto)" "${CFG[SERVICE_GID]}" v_num_opt "number or blank"
    fi
    ask_valid "CFG[ADMIN_DOCKER_GROUP]" "Add admin '$REAL_USER' to the docker group (yes/no)" "${CFG[ADMIN_DOCKER_GROUP]}" v_yesno "yes or no"
}

compose_for_listing() {
    local f="${CFG[FOLDER_FOR_YAML]}/docker-compose.yaml"
    if [[ -f "$f" ]]; then printf '%s' "$f"; return 0; fi
    f="$MS_STATE_DIR/upstream/${CFG[UPSTREAM_REF]}/${CFG[UPSTREAM_VARIANT]}/docker-compose.yaml"
    if [[ ! -f "$f" ]] && ! (( DRY_RUN )); then ( fetch_upstream >/dev/null 2>&1 ) || true; fi
    [[ -f "$f" ]] && printf '%s' "$f"
    return 0
}

cfg_services() {
    section "Services"
    log_info "core   = Gluetun VPN, qBittorrent, SABnzbd, Prowlarr, FlareSolverr, Unpackerr, Sonarr, Radarr,"
    log_info "         Lidarr, Bazarr, Seerr, Homepage, Tailscale, Audiobookshelf + your player"
    log_info "         (+ Traefik, Authentik, CrowdSec, PostgreSQL, Valkey when access mode is internet)"
    log_info "full   = every upstream service (Whisparr disabled) + add-ons"
    log_info "custom = choose service by service (starts from Core on a new install)"
    log_info "Readarr is always removed (retired upstream)."
    local oldp=${CFG[SERVICE_PRESET]}
    ask_valid "CFG[SERVICE_PRESET]" "Service preset (core/full/custom)" "${CFG[SERVICE_PRESET]}" v_preset "core, full or custom"
    ask_valid "CFG[PLAYER]" "Media player (jellyfin/plex/both)" "${CFG[PLAYER]}" v_player "jellyfin, plex or both"
    log_info "Tailscale control server:"
    log_info "  tailscale = official service; works LAN-only (auth key from https://login.tailscale.com/admin/settings/keys)"
    log_info "  headscale = self-hosted Headscale at https://headscale.<domain> (also enables Headscale + Headplane)"
    ask_valid "CFG[TAILSCALE_CONTROL]" "Tailscale control server (tailscale/headscale)" "${CFG[TAILSCALE_CONTROL]}" v_tscontrol "tailscale or headscale"
    if [[ "${CFG[TAILSCALE_CONTROL]}" == headscale && "${CFG[ACCESS_MODE]}" == lan ]]; then
        log_warn "Headscale must be reachable over HTTPS by your devices; in 'lan' mode that only works inside your LAN."
    fi
    if [[ "${CFG[SERVICE_PRESET]}" == custom && "$oldp" != custom && ! -f "$CONF_FILE" ]]; then
        CFG[SERVICE_PRESET]=core; apply_preset; CFG[SERVICE_PRESET]=custom
        log_info "Starting from the Core selection."
    fi
    apply_preset
    if [[ "${CFG[SERVICE_PRESET]}" == custom ]]; then
        if (( ASSUME_YES )) || ! is_tty; then
            ask "CFG[DISABLED_SERVICES]" "Disabled services (space separated)" "${CFG[DISABLED_SERVICES]}"
            ask "CFG[REMOVED_SERVICES]"  "Removed services (space separated)"  "${CFG[REMOVED_SERVICES]}"
        else
            services_toggle_ui
        fi
    fi
    local on s; on=$(all_services | while read -r s; do if [[ "$(eff_state "$s")" == on ]]; then echo "$s"; fi; done | xargs)
    log_ok "Services on ($(wc -w <<<"$on")): $on"
    report_dependencies warn
}

services_toggle_ui() {
    log_info "on = runs | disabled = never started, folders kept | removed = never started, no app-data folder"
    local -a svcs; mapfile -t svcs < <(all_services | sort -u)
    local in n i s line lab cst
    docker_up 2>/dev/null && ct_refresh
    while :; do
        printf '\n   %3s  %-22s %-10s %s\n' "#" "Service" "Setting" "Container now"
        for i in "${!svcs[@]}"; do
            s=${svcs[$i]}
            case "$(eff_state "$s")" in
                on)       line="${G}on${NC}        " ;;
                disabled) line="${Y}disabled${NC}  "; [[ "$(svc_state "$s")" == on ]] && line="${Y}auto-off${NC}  " ;;
                *)        line="${R}removed${NC}   " ;;
            esac
            cst=${CT_STATE[$s]:-}
            if [[ -n "$cst" ]]; then lab=$(ct_label "$s"); cst=${lab%%|*}; [[ "$cst" == disabled || "$cst" == removed ]] && cst=${CT_STATE[$s]}
            else cst="not created"; fi
            if is_addon "$s"; then s+="+"; fi
            printf '   %3d  %-22s %s %s%s%s\n' "$((i + 1))" "$s" "$line" "$(ct_colour "$cst")" "$cst" "$NC"
        done
        printf '   (+ = add-on provided by this installer; auto-off = parked by another setting)\n'
        read -rp "  Numbers to cycle on -> disabled -> removed (e.g. '12 31'), Enter when done: " in || true
        [[ -z "$in" ]] && break
        for n in $in; do
            if ! [[ "$n" =~ ^[0-9]+$ ]] || (( n < 1 || n > ${#svcs[@]} )); then log_warn "Ignoring '$n'"; continue; fi
            s=${svcs[$((n - 1))]}
            case "$(svc_state "$s")" in
                on)       set_svc_state "$s" disabled ;;
                disabled) set_svc_state "$s" removed ;;
                removed)  set_svc_state "$s" on ;;
            esac
        done
        CFG[SERVICE_PRESET]=custom
        report_dependencies warn
    done
}

cfg_vpn_email() {
    section "VPN and email"
    if svc_enabled gluetun; then cfg_vpn; elif svc_exists gluetun; then log_info "Gluetun is off: VPN settings skipped."; fi
    if svc_enabled authentik; then
        ask "CFG[EMAIL_SERVER_HOST]" "SMTP host for Authentik (blank = none)" "${CFG[EMAIL_SERVER_HOST]}"
        if [[ -n "${CFG[EMAIL_SERVER_HOST]}" ]]; then
            ask_valid "CFG[EMAIL_SERVER_PORT]" "SMTP port" "${CFG[EMAIL_SERVER_PORT]}" v_num "a port number"
            ask "CFG[EMAIL_ADDRESS]" "SMTP username/address" "${CFG[EMAIL_ADDRESS]}"
            ask "CFG[EMAIL_SENDER]" "Email sender address" "${CFG[EMAIL_SENDER]}"
        fi
    else
        log_info "Authentik is off: SMTP settings skipped."
    fi
}

cfg_stack() {
    section "Upstream, secrets and backups"
    ask "CFG[UPSTREAM_REF]" "Upstream ref (commit SHA recommended)" "${CFG[UPSTREAM_REF]}"
    ask_valid "CFG[UPSTREAM_VARIANT]" "Compose variant (full-download-vpn/mini-download-vpn/no-download-vpn)" "${CFG[UPSTREAM_VARIANT]}" v_variant "one of the three variants"
    ask_valid "CFG[SECRETS_MODE]" "Secrets mode (vault = encrypted, injected at runtime; env = plaintext .env)" "${CFG[SECRETS_MODE]}" v_mode "vault or env"
    ask_valid "CFG[SECRETS_BACKEND]" "Secrets backend (auto/systemd-creds/openssl)" "${CFG[SECRETS_BACKEND]}" v_backend "auto, systemd-creds or openssl"
    ask_valid "CFG[CHOWN_MEDIA_RECURSIVE]" "Re-own the whole media library on every apply (yes/no)" "${CFG[CHOWN_MEDIA_RECURSIVE]}" v_yesno "yes or no"
    ask "CFG[EXTRA_PACKAGES]" "Extra apt packages to install (blank = none)" "${CFG[EXTRA_PACKAGES]}"
    ask_valid "CFG[BACKUP_DIR]" "Backup folder" "${CFG[BACKUP_DIR]}" v_path "absolute path without spaces"
    ask_valid "CFG[BACKUP_KEEP]" "Backups to keep" "${CFG[BACKUP_KEEP]}" v_num "a number"
    ask_valid "CFG[BACKUP_FORMAT]" "Default backup format (host = this host only; portable = passphrase-encrypted)" "${CFG[BACKUP_FORMAT]}" v_bformat "host or portable"
    ask_valid "CFG[BACKUP_STOP_STACK]" "Stop containers during backups for consistent databases (yes/no)" "${CFG[BACKUP_STOP_STACK]}" v_yesno "yes or no"
}

config_summary() {
    section "Configuration"
    local k
    for k in "${CONF_KEYS[@]}"; do printf '    %-24s %s\n' "$k" "${CFG[$k]}"; done
    if [[ "${CFG[MEDIA_STORAGE]}" == smb ]]; then
        printf '    %-24s %s\n' "MEDIA SMB credentials" "$( [[ -n "${SECRETS[MEDIA_SMB_USERNAME]:-}" ]] && echo "user ${SECRETS[MEDIA_SMB_USERNAME]} (password in vault)" || echo guest)"
    fi
}

settings_save() {
    save_config
    if (( SECRETS_DIRTY )); then save_secrets; SECRETS_DIRTY=0; fi
}

# config_wizard -- first run: detect, then walk every section
config_wizard() {
    load_config
    [[ -f "$CONF_FILE" ]] || detect_defaults
    [[ -f "$SECRETS_FILE" ]] && load_secrets || SECRETS_LOADED=1
    cfg_paths; cfg_access; cfg_network; cfg_manual_cert; cfg_cert_transfer; cfg_storage MEDIA; cfg_storage DATA
    cfg_account; cfg_services; cfg_vpn_email; cfg_stack
    config_summary
    confirm "Save this configuration?" y || die "Cancelled; nothing saved."
    settings_save
    resolve_runtime
}

menu_settings() {
    load_config
    local dirty=0 ch w
    if [[ ! -f "$CONF_FILE" ]]; then detect_defaults; dirty=1; fi
    [[ -f "$SECRETS_FILE" ]] && load_secrets || SECRETS_LOADED=1
    while :; do
        printf '\n  %sSettings%s %s\n' "$B" "$NC" "$( ((dirty)) && printf '%s(unsaved changes)%s' "$Y" "$NC")"
        printf '   1) Paths              media=%s data=%s\n' "${CFG[FOLDER_FOR_MEDIA]}" "${CFG[FOLDER_FOR_DATA]}"
        printf '   2) Access / certs     %s, certificate=%s\n' "${CFG[ACCESS_MODE]}" "${CFG[CERT_MODE]}"
        printf '   3) Domain / network   %s  ip=%s subnet=%s\n' "${CFG[DOMAIN]:-<unset>}" "${CFG[LOCAL_DOCKER_IP]}" "${CFG[LOCAL_SUBNET]}"
        printf '   4) Media storage      %s\n' "$(storage_desc MEDIA)"
        printf '   5) App-data storage   %s\n' "$(storage_desc DATA)"
        printf '   6) Service account    %s\n' "${CFG[SERVICE_USER]}"
        printf '   7) Services           preset=%s player=%s tailscale=%s\n' "${CFG[SERVICE_PRESET]}" "${CFG[PLAYER]}" "${CFG[TAILSCALE_CONTROL]}"
        printf '   8) VPN / email        %s / %s\n' "${CFG[VPN_TYPE]}" "${CFG[VPN_SERVICE_PROVIDER]}"
        printf '   9) Upstream / secrets / backups  %s %s mode=%s\n' "${CFG[UPSTREAM_REF]:0:12}" "${CFG[UPSTREAM_VARIANT]}" "${CFG[SECRETS_MODE]}"
        printf '   E) Dynamic DNS        %s%s\n' "${CFG[DDNS_PROVIDER]}" "$(if [[ "${CFG[DDNS_PROVIDER]}" == records ]]; then printf ' (%s record(s))' "$(ddns_record_count)"
             elif [[ -n "${CFG[DDNS_RECORDS]}" && "${CFG[DDNS_PROVIDER]}" == cloudflare ]]; then printf ' (%s)' "${CFG[DDNS_RECORDS]}"; fi)"
        printf '   U) Hostnames / ports  %s\n' "$(n=$(( $(wc -w <<<"${CFG[SERVICE_HOSTNAMES]:-}") + $(wc -w <<<"${CFG[SERVICE_PORTS]:-}") )); (( n )) && echo "$n change(s) from the defaults" || echo "defaults")"
        printf '   D) Re-run detection   T) Test share mount   V) View all\n'
        printf '   W) Save   A) Save + apply   0) Back\n'
        read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) cfg_paths; dirty=1 ;;
            2) cfg_access; cfg_manual_cert; cfg_cert_transfer; [[ "${CFG[CERT_MODE]}" == letsencrypt ]] || CFG[CLOUDFLARE_DNS_ZONE]=${CFG[DOMAIN]}
               [[ "${CFG[SERVICE_PRESET]}" == custom ]] || apply_preset; dirty=1 ;;
            3) cfg_network; dirty=1 ;;
            4) cfg_storage MEDIA; dirty=1 ;;
            5) cfg_storage DATA; dirty=1 ;;
            6) cfg_account; dirty=1 ;;
            7) cfg_services; dirty=1 ;;
            8) cfg_vpn_email; dirty=1 ;;
            9) cfg_stack; dirty=1 ;;
            e) cfg_ddns; [[ "${CFG[SERVICE_PRESET]}" == custom ]] || apply_preset; dirty=1 ;;
            u) w="${CFG[SERVICE_HOSTNAMES]:-}|${CFG[SERVICE_PORTS]:-}"; cfg_urls
               [[ "$w" == "${CFG[SERVICE_HOSTNAMES]:-}|${CFG[SERVICE_PORTS]:-}" ]] || dirty=1 ;;
            d) detect_defaults; dirty=1 ;;
            t) ask w "Test which share (MEDIA/DATA)" MEDIA; w=${w^^}
               [[ "$w" =~ ^(MEDIA|DATA)$ ]] && menu_action storage_test "$w" ;;
            v) config_summary ;;
            w) settings_save; dirty=0 ;;
            a) settings_save; dirty=0; menu_action stack_apply nopull ;;
            0|q) if (( dirty )) && confirm "Save changes before leaving?" y; then settings_save; fi; return 0 ;;
            *) printf '  %sInvalid choice%s\n' "$R" "$NC" ;;
        esac
    done
}

# -----------------------------------------------------------------------------
# FULL INSTALL
# -----------------------------------------------------------------------------
full_install() {
    preflight
    if [[ -f "$CONF_FILE" ]] && { (( ASSUME_YES )) || ! is_tty || ! confirm "Existing configuration found. Review/edit every section?" n; }; then
        load_config; resolve_runtime; log_ok "Using $CONF_FILE"
    else
        config_wizard
    fi
    [[ -n "${CFG[DOMAIN]}" ]] || die "DOMAIN is not set. Run interactively or set DOMAIN in $CONF_FILE."
    (( DRY_RUN )) || { mkdir -p "$MS_CONF_DIR"; chmod 700 "$MS_CONF_DIR"; }
    fetch_upstream
    log_step "Secrets"
    secrets_init
    install_docker
    ensure_service_account
    install_self
    stack_apply pull
    (( DRY_RUN )) || offer_post_install
    print_summary
}

# -----------------------------------------------------------------------------
# STATUS BOARD (add-on): Tailscale / Gluetun / CrowdSec in one page
#   The app is a single-file Python (standard library) web server; its source lives here and is written to
#   <data>/statusboard/app on every apply. It talks to each tool's own API (no Docker socket):
#     Tailscale LocalAPI over the shared tailscaled socket, Gluetun's control server (API key), CrowdSec LAPI
#     (bouncer key + a 'statusboard' machine login) and metrics.
#   Changes that need a container recreated arrive as request files in <data>/statusboard/requests; the
#   mediastack-requests.path unit runs '--process-requests' (validated, whitelisted) on the host.
# -----------------------------------------------------------------------------
render_statusboard_app() {
    cat <<'STATUSBOARD_APP_PY'
"""MediaStack status board -- Tailscale, Gluetun, CrowdSec and DDNS-Updater in one page.

Python standard library only (no pip). Data comes from each tool's own API:
  Tailscale : LocalAPI over the tailscaled unix socket (shared volume)
  Gluetun   : control server, X-API-Key
  CrowdSec  : LAPI (bouncer key for decisions, machine login for alerts/ban/unban) + Prometheus metrics
Changes that need a container recreated (Gluetun server filters) are written as request files that the
installer's systemd watcher validates and applies on the host.
Generated by mediastack-installer; do not edit (rewritten on every apply).
"""
import base64, http.client
import ipaddress
import json
import os
import re
import secrets
import socket
import threading
import time
import urllib.error
import urllib.request
from html.parser import HTMLParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

E = os.environ.get
TS_SOCKET = E("TS_SOCKET", "/var/run/tailscale/tailscaled.sock")
TS_WEB_PORT = E("TS_WEB_PORT", "5252")
GLUETUN_URL = E("GLUETUN_URL", "http://gluetun:8320").rstrip("/")
GLUETUN_KEY = E("GLUETUN_API_KEY", "")
CS_LAPI = E("CROWDSEC_LAPI", "http://crowdsec:8080").rstrip("/")
CS_BOUNCER_KEY = E("CROWDSEC_BOUNCER_KEY", "")
CS_MACHINE = E("CROWDSEC_MACHINE_ID", "statusboard")
CS_PASSWORD = E("CROWDSEC_MACHINE_PASSWORD", "")
CS_METRICS = E("CROWDSEC_METRICS", "http://crowdsec:6060/metrics")
REQ_DIR = E("REQUESTS_DIR", "/requests")
TRUSTED_PROXY = E("TRUSTED_PROXY_HOST", "traefik")
LAN_ACTIONS = E("ALLOW_LAN_ACTIONS", "no") == "yes"
APP_DIR = os.path.dirname(os.path.abspath(__file__))
FILTER_KEYS = ("SERVER_COUNTRIES", "SERVER_CITIES", "SERVER_HOSTNAMES", "SERVER_REGIONS")
ENDPOINT_KEYS = ("VPN_ENDPOINT_IP", "VPN_ENDPOINT_PORT", "WIREGUARD_PUBLIC_KEY")
CONFIG = {k: E(k, "") for k in ("VPN_SERVICE_PROVIDER", "VPN_TYPE", "DOMAIN", "VPN_PORT_FORWARDING",
                                "VPN_PORT_FORWARDING_PROVIDER", "VPN_PF_CAPABLE", "VPN_UPDATER", "VPN_UPDATER_MODE") + FILTER_KEYS + ENDPOINT_KEYS}
GLUETUN_DIR = E("GLUETUN_DIR", "/gluetun")
HEADSCALE_URL = E("HEADSCALE_URL", "http://headscale:8080").rstrip("/")
HEADSCALE_KEY = E("HEADSCALE_API_KEY", "")
FEATURES = {"tailscale": E("TS_ENABLED", "yes") == "yes", "headscale": E("HS_ENABLED", "no") == "yes",
            "headplane_url": E("HEADPLANE_URL", "")}
DDNS_DIR = E("DDNS_DIR", "/ddns")
DDNS = {k: E(k, "") for k in ("DDNS_PROVIDER", "DDNS_RECORDS", "DDNS_URL", "DOMAIN")}
REQUEST_KEYS = {"vpn_filters": FILTER_KEYS, "gluetun_recreate": (), "ddns_entry": ("REQ",), "ddns_catalog": (),
                "vpn_endpoint": ENDPOINT_KEYS, "vpn_portforward": ("VPN_PORT_FORWARDING",), "pf_resync": (),
                "vpn_update_servers": (), "ddns_apply": ()}
# values that need more than VALUE_OK allows (a WireGuard key has / + =); the installer validates every value again
KEY_RE = {"VPN_ENDPOINT_IP": re.compile(r"^((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)$"),
          "VPN_ENDPOINT_PORT": re.compile(r"^([1-9]\d{0,3}|[1-5]\d{4}|6[0-4]\d{3}|65[0-4]\d{2}|655[0-2]\d|6553[0-5])$"),
          "WIREGUARD_PUBLIC_KEY": re.compile(r"^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$"),
          "VPN_PORT_FORWARDING": re.compile(r"^(on|off)$"), "REQ": re.compile(r"^[A-Za-z0-9+/=]{4,3900}$")}
TIMEOUT = 6


class APIError(Exception):
    pass


# ---------------------------------------------------------------- Tailscale (LocalAPI over a unix socket)
class _UnixConn(http.client.HTTPConnection):
    def __init__(self, path, timeout=TIMEOUT):
        super().__init__("local-tailscaled.sock", timeout=timeout)
        self._path = path

    def connect(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._path)
        self.sock = s


def ts_call(method, path, timeout=TIMEOUT):
    if not os.path.exists(TS_SOCKET):
        raise APIError("tailscaled socket not found (%s): is the tailscale container running?" % TS_SOCKET)
    c = _UnixConn(TS_SOCKET, timeout)
    try:
        c.request(method, "/localapi/v0/" + path, headers={"Host": "local-tailscaled.sock", "Sec-Tailscale": "localapi"})
        r = c.getresponse()
        body = r.read().decode("utf-8", "replace")
        if r.status >= 300:
            raise APIError("tailscale %s: HTTP %s %s" % (path, r.status, body.strip()[:200]))
        return json.loads(body) if body.strip() else {}
    except OSError as e:
        raise APIError("tailscale: %s" % e)
    finally:
        c.close()


def _ts_node(n):
    return {
        "host": n.get("HostName", ""), "dns": (n.get("DNSName") or "").rstrip("."),
        "ips": n.get("TailscaleIPs") or [], "os": n.get("OS", ""), "online": bool(n.get("Online")),
        "exit_node": bool(n.get("ExitNode")), "exit_option": bool(n.get("ExitNodeOption")),
        "relay": n.get("Relay", ""), "addr": n.get("CurAddr", ""), "rx": n.get("RxBytes", 0), "tx": n.get("TxBytes", 0),
        "last_seen": n.get("LastSeen", ""), "routes": n.get("PrimaryRoutes") or [],
    }


def tailscale_status():
    st = ts_call("GET", "status")
    prefs = {}
    try:
        prefs = ts_call("GET", "prefs")
    except APIError:
        pass
    self_ = _ts_node(st.get("Self") or {})
    peers = sorted((_ts_node(p) for p in (st.get("Peer") or {}).values()), key=lambda p: (not p["online"], p["host"].lower()))
    ip4 = next((i for i in self_["ips"] if ":" not in i), "")
    return {
        "backend": st.get("BackendState", ""), "tailnet": (st.get("CurrentTailnet") or {}).get("Name", ""),
        "version": st.get("Version", ""), "self": self_, "peers": peers,
        "advertise_routes": prefs.get("AdvertiseRoutes") or [], "exit_node_id": prefs.get("ExitNodeID", ""),
        "web_client": bool(prefs.get("RunWebClient")),
        "web_url": "http://%s:%s/" % (ip4, TS_WEB_PORT) if ip4 else "",
        "health": st.get("Health") or [],
    }


def tailscale_ping(ip):
    ipaddress.ip_address(ip)          # validates
    return ts_call("POST", "ping?ip=%s&type=disco" % ip, timeout=15)


# ---------------------------------------------------------------- HTTP helpers (Gluetun, CrowdSec)
def http_json(method, url, headers=None, body=None, timeout=TIMEOUT):
    data = json.dumps(body).encode() if body is not None else None
    h = {"Accept": "application/json"}
    if data is not None:
        h["Content-Type"] = "application/json"
    h.update(headers or {})
    req = urllib.request.Request(url, data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        raise APIError("%s %s: HTTP %s %s" % (method, url.split("?")[0], e.code, e.read().decode("utf-8", "replace").strip()[:200]))
    except (urllib.error.URLError, OSError) as e:
        raise APIError("%s %s: %s" % (method, url.split("?")[0], getattr(e, "reason", e)))
    if not raw.strip():
        return None
    try:
        return json.loads(raw)
    except ValueError:
        return raw


# ---------------------------------------------------------------- Gluetun
def gl(method, path, body=None, timeout=TIMEOUT):
    return http_json(method, GLUETUN_URL + path, {"X-API-Key": GLUETUN_KEY}, body, timeout)


def _servers_entry(provider):
    """PROVIDER's entry in Gluetun's server list: servers/manifest.json (current Gluetun, one file per provider) or the
    older single servers.json. Raises FileNotFoundError / OSError / ValueError."""
    for name in ("servers/manifest.json", "servers.json"):
        try:
            with open(os.path.join(GLUETUN_DIR, name)) as f:
                entry = (json.load(f) or {}).get(provider.lower()) or {}
            break
        except FileNotFoundError:
            continue
    else:
        raise FileNotFoundError
    fp = entry.get("filepath")
    if fp:
        rel = os.path.relpath(os.path.normpath(fp), "/gluetun")
        if rel.startswith(".."):
            raise ValueError("unexpected server file location")
        with open(os.path.join(GLUETUN_DIR, rel)) as f:
            entry = json.load(f) or {}
    return entry


SAFE_NAME = re.compile(r"^[^=\[\]#/'\n\r\x00,]{1,100}$")   # what the installer accepts in a filter list


def gluetun_servers():
    """The servers Gluetun can pick from (this provider, this VPN type; port-forwarding servers only when port
    forwarding is on and the list says which ones can), compact: [country, region, city, hostname, pf]."""
    prov, vt = CONFIG.get("VPN_SERVICE_PROVIDER", ""), CONFIG.get("VPN_TYPE", "")
    if not prov or prov == "custom":
        raise APIError("provider %s has no server list" % (prov or "?"))
    try:
        entry = _servers_entry(prov)
    except FileNotFoundError:
        raise APIError("Gluetun has not written its server list yet")
    except (OSError, ValueError) as e:
        raise APIError("server list: %s" % str(e)[:120])
    srv = [x for x in entry.get("servers") or [] if not vt or not x.get("vpn") or x.get("vpn") == vt]
    pf_only = CONFIG.get("VPN_PORT_FORWARDING") == "on" and any("port_forward" in x for x in srv)
    if pf_only:
        srv = [x for x in srv if x.get("port_forward")]
    rows, seen = [], set()
    for x in srv:
        r = [str(x.get(k) or "") for k in ("country", "region", "city", "hostname")]
        r = [v if SAFE_NAME.match(v) else "" for v in r]
        r.append(1 if x.get("port_forward") else 0)
        t = tuple(r)
        if t not in seen:
            seen.add(t)
            rows.append(r)
    return {"provider": prov, "vpn_type": vt, "pf_only": pf_only, "servers": rows}


def servers_info(provider):
    """Date and size of the server list Gluetun uses for PROVIDER."""
    if not provider or provider == "custom":
        return {}
    try:
        entry = _servers_entry(provider)
        ts = int(entry.get("timestamp") or 0)
        return {"timestamp": ts, "count": len(entry.get("servers") or [])} if ts else {"error": "no timestamp yet"}
    except FileNotFoundError:
        return {"error": "Gluetun has not written its server list yet"}
    except (OSError, ValueError) as e:
        return {"error": str(e)[:120]}


_direct_ip = {"ip": "", "at": 0.0, "error": ""}


def direct_public_ip():
    """The public IP of an app that does not use the VPN: this board is one, so it asks once every 10 minutes."""
    if time.time() - _direct_ip["at"] < 600:
        return _direct_ip
    _direct_ip["at"] = time.time()
    for url in ("https://ipinfo.io/ip", "https://api.ipify.org"):
        try:
            with urllib.request.urlopen(url, timeout=5) as r:
                ip = r.read(64).decode().strip()
            ipaddress.ip_address(ip)
            _direct_ip.update(ip=ip, error="")
            return _direct_ip
        except Exception as e:                 # noqa: BLE001 -- show why, keep the page working
            _direct_ip["error"] = str(e)[:120]
    return _direct_ip


def network_apps():
    """Which app goes out through Gluetun and which directly (written by the installer on every Apply)."""
    n = _app_json("network.json", {"apps": []})
    d = direct_public_ip()
    n["direct_ip"], n["direct_ip_error"] = d["ip"], d["error"]
    return n


def host_update_status():
    """Last server-list update made by the installer on the host (ProtonVPN), from Gluetun's folder."""
    out = {}
    try:
        with open(os.path.join(GLUETUN_DIR, "mediastack-servers-update.status")) as f:
            for line in f:
                k, _, v = line.rstrip("\n").partition("=")
                if k in ("time", "result", "detail"):
                    out[k] = v[:240]
    except OSError:
        pass
    return out


def pf_qbt_status():
    """Outcome of the installer's port hook (qBittorrent listening port), written by the hook in Gluetun's folder."""
    out = {}
    try:
        with open(os.path.join(GLUETUN_DIR, "mediastack-pf-qbittorrent.status")) as f:
            for line in f:
                k, _, v = line.rstrip("\n").partition("=")
                if k in ("time", "action", "port", "result", "detail"):
                    out[k] = v[:240]
    except OSError:
        pass
    return out


def gluetun_status():
    out = {"config": CONFIG, "servers": servers_info(CONFIG.get("VPN_SERVICE_PROVIDER", "")), "qbt": pf_qbt_status(),
           "host_update": host_update_status(), "network": network_apps()}
    for key, path in (("vpn", "/v1/vpn/status"), ("public_ip", "/v1/publicip/ip"), ("port_forward", "/v1/portforward"),
                      ("updater", "/v1/updater/status"), ("dns", "/v1/dns/status")):
        try:
            out[key] = gl("GET", path)
        except APIError as e:
            out[key] = {"error": str(e)}
    return out


# ---------------------------------------------------------------- Headscale (read-only; changes are made in Headplane)
def hs(path):
    if not HEADSCALE_KEY:
        raise APIError("no Headscale API key for the status board yet (Apply creates one once Headscale runs)")
    return http_json("GET", HEADSCALE_URL + path, {"Authorization": "Bearer " + HEADSCALE_KEY})


def headscale_status():
    out = {"headplane_url": FEATURES["headplane_url"]}
    try:
        out["health"] = hs("/api/v1/health") or {}
    except APIError as e:
        out["health"] = {"error": str(e)}
    try:
        users = {str(u.get("id")): u for u in (hs("/api/v1/user") or {}).get("users", [])}
        out["users"] = [{"id": u.get("id"), "name": u.get("name"), "display": u.get("displayName", ""),
                         "email": u.get("email", ""), "created": u.get("createdAt", "")} for u in users.values()]
    except APIError as e:
        out["users_error"] = str(e)
    try:
        nodes = (hs("/api/v1/node") or {}).get("nodes", [])
        out["nodes"] = [{
            "id": n.get("id"), "name": n.get("givenName") or n.get("name"), "host": n.get("name"),
            "user": (n.get("user") or {}).get("name", ""), "ips": n.get("ipAddresses") or [],
            "online": bool(n.get("online")), "last_seen": n.get("lastSeen", ""), "expiry": n.get("expiry", ""),
            "created": n.get("createdAt", ""), "approved": n.get("approvedRoutes") or [],
            "available": n.get("availableRoutes") or [], "tags": n.get("tags") or [],
            "method": (n.get("registerMethod") or "").replace("REGISTER_METHOD_", "").lower()} for n in nodes]
    except APIError as e:
        out["nodes_error"] = str(e)
    return out


def gluetun_action(action):
    if action in ("stop", "start"):
        return gl("PUT", "/v1/vpn/status", {"status": "stopped" if action == "stop" else "running"}, 30)
    if action == "restart":
        gl("PUT", "/v1/vpn/status", {"status": "stopped"}, 30)
        time.sleep(2)
        return gl("PUT", "/v1/vpn/status", {"status": "running"}, 30)
    if action == "update_servers":
        if CONFIG.get("VPN_UPDATER_MODE") == "host":     # ProtonVPN: the installer updates from the host (see there)
            return write_request("vpn_update_servers", {})
        return gl("PUT", "/v1/updater/status", {"status": "running"}, 30)
    raise APIError("unknown action")


# ---------------------------------------------------------------- CrowdSec
_jwt = {"token": "", "until": 0.0}
_jwt_lock = threading.Lock()


def cs_token():
    with _jwt_lock:
        if _jwt["token"] and time.time() < _jwt["until"]:
            return _jwt["token"]
        if not CS_PASSWORD:
            raise APIError("no CrowdSec machine password configured")
        r = http_json("POST", CS_LAPI + "/v1/watchers/login",
                      body={"machine_id": CS_MACHINE, "password": CS_PASSWORD, "scenarios": []})
        tok = (r or {}).get("token", "")
        if not tok:
            raise APIError("CrowdSec login returned no token")
        _jwt.update(token=tok, until=time.time() + 600)
        return tok


def cs_machine(method, path, body=None):
    try:
        return http_json(method, CS_LAPI + path, {"Authorization": "Bearer " + cs_token()}, body)
    except APIError as e:
        if "HTTP 401" in str(e):              # token expired early: log in again once
            _jwt["token"] = ""
            return http_json(method, CS_LAPI + path, {"Authorization": "Bearer " + cs_token()}, body)
        raise


METRIC_NAMES = {
    # cs_active_decisions is left out: it counts per scenario/origin label and disagrees with the decision list below
    "cs_alerts": "Alerts (since start)",
    "cs_lapi_bouncer_requests_total": "Bouncer requests to LAPI",
    "cs_filesource_hits_total": "Log lines read",
    "cs_parser_hits_ok_total": "Lines parsed OK",
    "cs_parser_hits_ko_total": "Lines not parsed",
    "cs_bucket_overflowed_total": "Scenario overflows",
    "cs_buckets": "Active buckets",
}


def cs_metrics():
    try:
        with urllib.request.urlopen(CS_METRICS, timeout=TIMEOUT) as r:
            text = r.read().decode("utf-8", "replace")
    except (urllib.error.URLError, OSError) as e:
        return {"error": "metrics: %s" % getattr(e, "reason", e)}
    sums = {}
    for line in text.splitlines():
        if not line or line[0] == "#":
            continue
        m = re.match(r"^([a-zA-Z_:][a-zA-Z0-9_:]*)(\{[^}]*\})?\s+([-0-9.eE+]+)", line)
        if m and m.group(1) in METRIC_NAMES:
            sums[m.group(1)] = sums.get(m.group(1), 0.0) + float(m.group(3))
    return {METRIC_NAMES[k]: int(v) for k, v in sums.items()}


BULK_ORIGINS = ("CAPI", "lists")      # community blocklist / subscribed lists: thousands of IPs that never visited


def _decision(x):
    return {"id": x.get("id"), "type": x.get("type"), "scope": x.get("scope"), "value": x.get("value"),
            "duration": x.get("duration"), "origin": x.get("origin"), "scenario": x.get("scenario")}


def crowdsec_decisions_search(ip):
    """Every active decision that covers IP (single address or one inside a banned range)."""
    ipaddress.ip_address(ip)                                   # ValueError -> 400
    d = http_json("GET", CS_LAPI + "/v1/decisions?ip=" + ip, {"X-Api-Key": CS_BOUNCER_KEY})
    return [_decision(x) for x in (d or [])]


def crowdsec_status():
    out = {}
    try:
        d = http_json("GET", CS_LAPI + "/v1/decisions", {"X-Api-Key": CS_BOUNCER_KEY}, timeout=20) or []
        counts, own, bulk = {}, [], []
        for x in d:
            o = x.get("origin") or "?"
            counts[o] = counts.get(o, 0) + 1
            (bulk if o in BULK_ORIGINS else own).append(x)
        out["decision_counts"] = counts
        out["decision_total"] = len(d)
        out["decisions"] = [_decision(x) for x in own[:1000]]          # your detections + manual bans: all
        out["decisions_bulk_sample"] = [_decision(x) for x in bulk[:100]]
    except APIError as e:
        out["decisions_error"] = str(e)
    try:
        a = cs_machine("GET", "/v1/alerts?limit=50") or []
        out["alerts"] = [{"id": x.get("id"), "scenario": x.get("scenario"), "source": (x.get("source") or {}).get("value", ""),
                          "country": (x.get("source") or {}).get("cn", ""), "events": x.get("events_count"),
                          "decisions": len(x.get("decisions") or []), "created": x.get("created_at", "")}
                         for x in a]
    except APIError as e:
        out["alerts_error"] = str(e)
    out["metrics"] = cs_metrics()
    return out


def crowdsec_ban(ip, duration, reason):
    net = ipaddress.ip_network(ip, strict=False)
    scope, value = ("Ip", str(net.network_address)) if net.num_addresses == 1 else ("Range", str(net))
    m = re.match(r"^([0-9]+)([smhd])$", duration)
    if not m:
        raise APIError("duration must look like 4h, 30m, 7d")
    if m.group(2) == "d":                       # LAPI durations are Go durations: no days
        duration = "%dh" % (int(m.group(1)) * 24)
    reason = re.sub(r"[^\w .,:/()-]", "", reason or "manual ban from status board")[:120] or "manual ban"
    now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    alert = [{
        "scenario": reason, "scenario_hash": "", "scenario_version": "", "message": reason,
        "events_count": 1, "start_at": now, "stop_at": now, "capacity": 0, "leakspeed": "0", "simulated": False,
        "events": [], "remediation": True,
        "source": {"scope": scope, "value": value, **({"ip": value} if scope == "Ip" else {"range": value})},
        "decisions": [{"duration": duration, "type": "ban", "scope": scope, "value": value,
                       "origin": "cscli", "scenario": reason}],
    }]
    return cs_machine("POST", "/v1/alerts", alert)


def crowdsec_unban(ip):
    net = ipaddress.ip_network(ip, strict=False)
    q = "ip=%s" % net.network_address if net.num_addresses == 1 else "range=%s" % net
    return cs_machine("DELETE", "/v1/decisions?" + q)


# ---------------------------------------------------------------- DDNS-Updater (reads its updates.json)
def _app_json(name, default):
    try:
        with open(os.path.join(APP_DIR, name)) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def page_version():
    """The board version on disk (the installer writes it into index.html): a page showing another one is out of date."""
    try:
        with open(os.path.join(APP_DIR, "index.html"), encoding="utf-8") as f:
            m = re.search(r'const PAGE_VERSION = "([0-9.]+)"', f.read(20000))
        return m.group(1) if m else ""
    except OSError:
        return ""


class _DDRows(HTMLParser):
    """DDNS-Updater's own page: one <tr> per record, cells marked data-label (Domain, Update Status, ...)."""
    def __init__(self):
        super().__init__()
        self.rows, self.row, self.label, self.text = [], None, None, []

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag == "tr":
            self.row = {}
        elif tag == "td" and self.row is not None:
            self.label, self.text = a.get("data-label", ""), []

    def handle_endtag(self, tag):
        if tag == "td" and self.row is not None and self.label:
            self.row[self.label] = re.sub(r"\s+", " ", "".join(self.text)).strip()
            self.label = None
        elif tag == "tr" and self.row:
            self.rows.append(self.row)
            self.row = None

    def handle_data(self, data):
        if self.label:
            self.text.append(data)


DDNS_INTERNAL_URL = E("DDNS_INTERNAL_URL", "")


def ddns_live():
    """What DDNS-Updater shows on its page per record: Success / Failure (the reason) / Up to date, and when."""
    if not DDNS_INTERNAL_URL or DDNS.get("DDNS_PROVIDER") in ("", "none"):
        return None
    try:
        with urllib.request.urlopen(DDNS_INTERNAL_URL.rstrip("/") + "/", timeout=4) as r:
            page = r.read(2_000_000).decode("utf-8", "replace")
    except Exception as e:                       # stopped, starting, or crash-looping on a bad config
        return {"error": "DDNS-Updater's page is not answering (%s). It may be stopped or restarting; its log has the reason." % e}
    p = _DDRows()
    p.feed(page)
    rows = []
    for r in p.rows:
        st = r.get("Update Status", "")
        rows.append({"domain": r.get("Domain", ""), "owner": r.get("Owner", ""), "provider": r.get("Provider", ""),
                     "ip_version": r.get("IP Version", ""), "status": st, "current_ip": r.get("Current IP", ""),
                     "state": "bad" if re.match(r"(Failure|Public IP unknown)", st) else
                              "ok" if re.match(r"(Success|Up to date)", st) else "busy"})
    return {"rows": rows}


def ddns_status():
    """Records (from the installer, no secrets), the provider catalogue (from DDNS-Updater's docs), what
    DDNS-Updater last did (updates.json) and its live status per record (its own page)."""
    cat = _app_json("ddns-catalog.json", {"providers": {}})
    out = {"config": DDNS, "records": [], "entries": _app_json("ddns-records.json", []),
           "catalog": {"version": cat.get("version", ""), "providers": cat.get("providers", {})},
           "live": ddns_live(), "state": _app_json("ddns-state.json", {"pending": 0})}
    path = os.path.join(DDNS_DIR, "updates.json")
    try:
        with open(path) as f:
            data = json.load(f)
    except FileNotFoundError:
        out["note"] = "no updates.json yet (DDNS-Updater writes it after its first update)"
        return out
    except (OSError, ValueError) as e:
        raise APIError("updates.json: %s" % e)
    for r in (data.get("records") or []):
        dom, host = r.get("domain", ""), r.get("host", "")
        name = dom if host in ("", "@") else ("%s.%s" % (host, dom) if host != "*" else "*." + dom)
        ips = sorted(r.get("ips") or [], key=lambda x: x.get("time", ""), reverse=True)
        out["records"].append({"name": name, "ip": ips[0].get("ip", "") if ips else "",
                               "since": ips[0].get("time", "") if ips else "",
                               "history": [{"ip": x.get("ip", ""), "time": x.get("time", "")} for x in ips[:10]]})
    return out


def ddns_entry_request(body):
    """add / edit / remove one DDNS record; checked again (against the catalogue) by the installer on the host."""
    op, eid, prov = str(body.get("op", "")), str(body.get("id", "")), str(body.get("provider", ""))
    if op not in ("add", "edit", "remove") or (op != "add" and not re.fullmatch(r"e[0-9a-f]{1,12}", eid)):
        raise APIError("invalid record request")
    req = {"op": op, "id": eid}
    src = str(body.get("copy_from", "") or "")
    if src:                                      # clone: blank / "<stored>" secrets are copied from this record
        if op != "add" or not re.fullmatch(r"e[0-9a-f]{1,12}", src):
            raise APIError("invalid clone request")
        req["copy_from"] = src
    if op != "remove" and "json" in body:          # the record as JSON (edited in the browser)
        txt = body.get("json")
        if not isinstance(txt, str) or not 2 <= len(txt) <= 2800:
            raise APIError("the JSON is empty or longer than 2800 characters")
        try:
            obj = json.loads(txt)
        except ValueError as e:
            raise APIError("not valid JSON: %s" % e)
        if not isinstance(obj, dict):
            raise APIError('the JSON must be one object: {"provider": ..., "domain": ..., ...}')
        req["json"] = txt                           # checked against the catalogue by the installer
    elif op != "remove":
        if not re.fullmatch(r"[a-z0-9.-]{1,40}", prov):
            raise APIError("invalid provider")
        fields = body.get("fields") or {}
        if not isinstance(fields, dict) or len(fields) > 40:
            raise APIError("invalid fields")
        clean = {}
        for k, v in fields.items():
            if not re.fullmatch(r"[a-zA-Z0-9_]{1,40}", str(k)) or not isinstance(v, (str, int, float, bool)):
                raise APIError("invalid field %r" % k)
            v = str(v).strip()
            if len(v) > 500 or "\n" in v or "\r" in v:
                raise APIError("value for %s is too long or has a line break" % k)
            clean[k] = v
        req.update(provider=prov, fields=clean)
    return write_request("ddns_entry", {"REQ": base64.b64encode(json.dumps(req).encode()).decode()})


# ---------------------------------------------------------------- requests to the installer (host side)
REQ_ID = re.compile(r"^req-[0-9a-z-]{1,40}$")
VALUE_OK = re.compile(r"^[^=\[\]#/\n\r\x00]{0,200}$")
FILTER_OK = re.compile(r"^[^=\[\]#/\n\r\x00]{0,1500}$")     # server filters: several hostnames add up


def write_request(action, fields):
    if action not in REQUEST_KEYS:
        raise APIError("unknown request")
    lines = ["ACTION=" + action]
    for k, v in fields.items():
        if k not in REQUEST_KEYS[action]:
            raise APIError("invalid value for %s" % k)
        if k in KEY_RE:
            if not KEY_RE[k].match(v or ""):
                raise APIError("invalid value for %s" % k)
            lines.append("%s=%s" % (k, v))
            continue
        if not (FILTER_OK if k in FILTER_KEYS else VALUE_OK).match(v or ""):
            raise APIError("invalid value for %s" % k)
        lines.append("%s=%s" % (k, ",".join(x.strip() for x in (v or "").split(",") if x.strip())))
    rid = "req-%s-%s" % (time.strftime("%Y%m%d%H%M%S"), secrets.token_hex(3))
    tmp = os.path.join(REQ_DIR, rid + ".tmp")
    with open(tmp, "w") as f:
        f.write("\n".join(lines) + "\n")
    os.rename(tmp, os.path.join(REQ_DIR, rid + ".req"))
    return {"id": rid}


def list_requests():
    out = []
    try:
        names = sorted(os.listdir(REQ_DIR), reverse=True)
    except OSError as e:
        return {"error": str(e)}
    for n in names:
        rid, ext = os.path.splitext(n)
        if not REQ_ID.match(rid) or ext not in (".req", ".run", ".res"):
            continue
        item = {"id": rid, "state": {".req": "queued", ".run": "running", ".res": "done"}[ext]}
        if ext == ".res":
            try:
                with open(os.path.join(REQ_DIR, n)) as f:
                    for line in f:
                        k, _, v = line.rstrip("\n").partition("=")
                        if k in ("STATUS", "MESSAGE", "ACTION", "FINISHED"):
                            item[k.lower()] = v
            except OSError:
                pass
        out.append(item)
    return out[:20]


# ---------------------------------------------------------------- web server
def _proxy_ips():
    try:
        return {ai[4][0] for ai in socket.getaddrinfo(TRUSTED_PROXY, None)}
    except OSError:
        return set()


class Handler(BaseHTTPRequestHandler):
    server_version = "mediastack-status"
    sys_version = ""

    def log_message(self, fmt, *args):
        if not self.path.startswith("/api/health"):
            print("%s %s" % (self.address_string(), fmt % args), flush=True)

    def _user(self):
        return self.headers.get("X-authentik-username", "")

    def _can_act(self):
        """Changes only through Traefik + Authentik (the direct LAN port is read-only unless ALLOW_LAN_ACTIONS=yes)."""
        if LAN_ACTIONS:
            return True
        return bool(self._user()) and self.client_address[0] in _proxy_ips()

    def _send(self, code, obj, ctype="application/json"):
        data = obj if isinstance(obj, bytes) else json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "SAMEORIGIN")
        self.end_headers()
        self.wfile.write(data)

    def _guard(self, fn):
        try:
            self._send(200, {"ok": True, "data": fn()})
        except (APIError, ValueError) as e:
            self._send(200, {"ok": False, "error": str(e)})
        except Exception as e:     # noqa: BLE001 -- never take the page down
            self._send(500, {"ok": False, "error": "internal error: %s" % e})

    def do_GET(self):
        p = self.path.split("?")[0]
        if p in ("/", "/index.html"):
            with open(os.path.join(APP_DIR, "index.html"), "rb") as f:
                return self._send(200, f.read(), "text/html; charset=utf-8")
        routes = {
            "/api/health": lambda: "ok",
            "/api/whoami": lambda: {"user": self._user(), "can_act": self._can_act(), "features": FEATURES,
                                    "version": page_version()},
            "/api/headscale": headscale_status,
            "/api/tailscale": tailscale_status,
            "/api/gluetun": gluetun_status,
            "/api/gluetun/servers": gluetun_servers,
            "/api/crowdsec": crowdsec_status,
            "/api/crowdsec/search": lambda: crowdsec_decisions_search(
                (self.path.split("?", 1) + [""])[1].partition("ip=")[2].split("&")[0][:64]),
            "/api/ddns": ddns_status,
            "/api/requests": list_requests,
        }
        if p in routes:
            return self._guard(routes[p])
        self._send(404, {"ok": False, "error": "not found"})

    def do_POST(self):
        p = self.path.split("?")[0]
        if self.headers.get("X-Statusboard") != "1":        # blocks cross-site form posts
            return self._send(403, {"ok": False, "error": "missing X-Statusboard header"})
        if not self._can_act():
            return self._send(403, {"ok": False, "error": "changes are only allowed through https://status.<domain> after Authentik sign-in"})
        try:
            n = min(int(self.headers.get("Content-Length") or 0), 8192)
            body = json.loads(self.rfile.read(n) or b"{}")
            if not isinstance(body, dict):
                raise ValueError("JSON object expected")
        except ValueError as e:
            return self._send(400, {"ok": False, "error": "bad JSON: %s" % e})
        s = lambda k: str(body.get(k, "")).strip()   # noqa: E731
        routes = {
            "/api/tailscale/ping": lambda: tailscale_ping(s("ip")),
            "/api/gluetun/action": lambda: gluetun_action(s("action")),
            "/api/gluetun/request": lambda: write_request(s("action") or "vpn_filters",
                                                          {k: s(k) for k in REQUEST_KEYS.get(s("action") or "vpn_filters", ())
                                                           if k in body}),
            "/api/ddns/entry": lambda: ddns_entry_request(body),
            "/api/ddns/catalog": lambda: write_request("ddns_catalog", {}),
            "/api/ddns/apply": lambda: write_request("ddns_apply", {}),
            "/api/crowdsec/ban": lambda: crowdsec_ban(s("ip"), s("duration") or "4h", s("reason")),
            "/api/crowdsec/unban": lambda: crowdsec_unban(s("ip")),
        }
        if p in routes:
            shown = body
            if p == "/api/ddns/entry":           # field values may be tokens/passwords: never logged
                shown = {k: v for k, v in body.items() if k in ("op", "id", "provider", "copy_from")}
                if isinstance(body.get("fields"), dict):
                    shown["fields"] = sorted(body["fields"].keys())
                if "json" in body:                   # the record as JSON: only its field names
                    try:
                        shown["json_fields"] = sorted(json.loads(body["json"]).keys())
                    except (ValueError, TypeError, AttributeError):
                        shown["json_fields"] = "?"
            print("ACTION %s by %s: %s" % (p, self._user() or "-", json.dumps(shown)[:200]), flush=True)
            return self._guard(routes[p])
        self._send(404, {"ok": False, "error": "not found"})


if __name__ == "__main__":
    port = int(E("PORT", "8080"))
    print("mediastack status board on :%d (LAN actions: %s)" % (port, "on" if LAN_ACTIONS else "off"), flush=True)
    ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()
STATUSBOARD_APP_PY
}

render_statusboard_html() {
    cat <<'STATUSBOARD_INDEX_HTML'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>MediaStack Status</title>
<style>
:root { --bg:#f6f7f9; --card:#fff; --fg:#1d2330; --mut:#667085; --line:#e3e6eb; --acc:#2f6fed; --ok:#16a34a; --bad:#dc2626; --warn:#d97706; }
@media (prefers-color-scheme: dark) { :root { --bg:#0f1218; --card:#171b23; --fg:#e6e9ef; --mut:#98a2b3; --line:#2a303b; --acc:#6b9bff; --ok:#22c55e; --bad:#f87171; --warn:#fbbf24; } }
* { box-sizing:border-box } body { margin:0; font:14px/1.45 system-ui,-apple-system,Segoe UI,Roboto,sans-serif; background:var(--bg); color:var(--fg) }
header { display:flex; align-items:center; gap:16px; padding:14px 20px; border-bottom:1px solid var(--line); background:var(--card); position:sticky; top:0; z-index:2 }
h1 { font-size:16px; margin:0 } nav { display:flex; gap:4px } nav button { border:0; background:none; color:var(--mut); padding:7px 12px; border-radius:6px; cursor:pointer; font:inherit }
nav button.on { background:var(--bg); color:var(--fg); font-weight:600 } .sp { flex:1 } #who { color:var(--mut); font-size:12px }
main { padding:18px 20px; max-width:1200px; margin:0 auto } section { display:none } section.on { display:block }
.grid { display:grid; grid-template-columns:repeat(auto-fit,minmax(220px,1fr)); gap:12px; margin-bottom:16px }
.card { background:var(--card); border:1px solid var(--line); border-radius:10px; padding:14px 16px }
.k { color:var(--mut); font-size:12px; text-transform:uppercase; letter-spacing:.03em } .v { font-size:18px; font-weight:600; margin-top:4px; word-break:break-all }
h2 { font-size:14px; margin:20px 0 8px } table { width:100%; border-collapse:collapse; background:var(--card); border:1px solid var(--line); border-radius:10px; overflow:hidden }
th,td { text-align:left; padding:8px 10px; border-bottom:1px solid var(--line); vertical-align:top } th { color:var(--mut); font-weight:500; font-size:12px } tr:last-child td { border-bottom:0 }
span.ok { color:var(--ok) }
.dot { display:inline-block; width:16px; height:16px; border-radius:50%; margin-right:8px; vertical-align:-3px; background:var(--mut) } .dot.ok { background:var(--ok) } .dot.bad { background:var(--bad) }
.chip { display:inline-block; font-size:13px; padding:2px 8px; border:1px solid var(--line); border-radius:12px; margin:0 4px 4px 0 } .chip a { color:var(--mut); text-decoration:none; margin-left:4px }
.err { color:var(--bad) } .mut { color:var(--mut) } .tag { font-size:11px; padding:1px 6px; border:1px solid var(--line); border-radius:9px; margin-left:4px; color:var(--mut) }
button.act { border:1px solid var(--line); background:var(--card); color:var(--fg); border-radius:6px; padding:5px 10px; cursor:pointer; font:inherit }
button.act:hover { border-color:var(--acc) } button.act.danger:hover { border-color:var(--bad); color:var(--bad) } button:disabled { opacity:.45; cursor:not-allowed }
input { background:var(--bg); color:var(--fg); border:1px solid var(--line); border-radius:6px; padding:6px 8px; font:inherit; min-width:0 }
.row { display:flex; flex-wrap:wrap; gap:8px; align-items:center; margin:8px 0 } a { color:var(--acc) } code { font-size:12px }
details { margin:10px 0 } details > summary { cursor:pointer; font-weight:600; padding:6px 0 } details > .mut { margin:4px 0 8px }
#toast { position:fixed; right:16px; bottom:16px; max-width:440px; background:var(--card); border:1px solid var(--line); border-left:4px solid var(--acc); border-radius:10px; padding:10px 14px; display:none; box-shadow:0 6px 24px rgba(0,0,0,.18); z-index:10 }
#toast.ok { border-left-color:var(--ok) } #toast.bad { border-left-color:var(--bad) } #toast .t { font-weight:600; margin-bottom:2px }
.spin { display:inline-block; width:.9em; height:.9em; border:2px solid var(--line); border-top-color:var(--acc); border-radius:50%; animation:spin .8s linear infinite; vertical-align:-2px; margin-right:6px }
@keyframes spin { to { transform:rotate(360deg) } }
@media (prefers-reduced-motion: reduce) { .spin { animation:none; border-top-color:var(--acc) } }
@media (max-width:640px) { header { flex-wrap:wrap } td,th { padding:6px } }
</style>
</head>
<body>
<header>
  <h1>MediaStack Status</h1>
  <nav><button data-t="ts" class="on">Tailscale</button><button data-t="hs" hidden>Headscale</button><button data-t="gl">Gluetun VPN</button><button data-t="cs">CrowdSec</button><button data-t="dd">DDNS</button></nav>
  <span class="sp"></span><span id="who"></span>
</header>
<main>
  <section id="ts" class="on"></section>
  <section id="hs"></section>
  <section id="gl"></section>
  <section id="cs"></section>
  <section id="dd"></section>
</main>
<div id="toast" role="status" aria-live="polite"></div>
<script>
"use strict";
const $ = s => document.querySelector(s);
const esc = v => String(v ?? "").replace(/[&<>"']/g, c => ({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
const bytes = n => { n = +n || 0; const u = ["B","KB","MB","GB","TB"]; let i = 0; while (n >= 1024 && i < 4) { n /= 1024; i++; } return n.toFixed(i ? 1 : 0) + " " + u[i]; };
const ago = t => { if (!t || t.startsWith("0001")) return ""; const s = (Date.now() - Date.parse(t)) / 1000; if (isNaN(s)) return t;
  return s < 90 ? "just now" : s < 5400 ? Math.round(s/60) + " min ago" : s < 129600 ? Math.round(s/3600) + " h ago" : Math.round(s/86400) + " d ago"; };
const dot = ok => `<span class="dot ${ok === true ? "ok" : ok === false ? "bad" : ""}"></span>`;
let CAN = false, TAB = "ts";
// toast(msg, bad) -- short result; status(title, detail, state) -- state: "busy" (stays, spinner) | "ok" | "bad"
function toast(msg, bad) { status(bad ? "Failed" : "Done", msg, bad ? "bad" : "ok"); }
function status(title, detail, state) {
  const t = $("#toast"); clearTimeout(t._h);
  t.className = state === "busy" ? "" : state;
  t.innerHTML = `<div class="t">${state === "busy" ? '<span class="spin"></span>' : ""}${esc(title)}</div>${detail ? `<div class="mut">${esc(detail)}</div>` : ""}`;
  t.style.display = "block";
  if (state !== "busy") t._h = setTimeout(() => t.style.display = "none", state === "bad" ? 12000 : 7000);
}
const PAGE_VERSION = "__MS_VERSION__";
let lastBtn = null;
document.addEventListener("click", e => { const b = e.target.closest && e.target.closest("button.act"); if (b) lastBtn = b; }, true);
const REQ_STATE = {queued: "Queued: waiting for the installer on the host", running: "The installer is applying it (Gluetun restarts; up to a few minutes)"};
async function followRequest(id, what) {
  const until = Date.now() + 10 * 60 * 1000;
  while (Date.now() < until) {
    await new Promise(r => setTimeout(r, 3000));
    const j = await get("/api/requests").catch(() => null);
    const r = j && j.ok && Array.isArray(j.data) ? j.data.find(x => x.id === id) : null;
    loadReqs();
    if (!r) continue;
    if (r.state === "done") {
      status(r.status === "ok" ? what + ": done" : what + ": failed", r.message || r.status, r.status === "ok" ? "ok" : "bad");
      const cur = document.querySelector("nav button.on"); if (cur) setTimeout(() => cur.click(), 1500);
      return;
    }
    status(what, REQ_STATE[r.state] || r.state, "busy");
  }
  status(what + ": still pending", "No result after 10 minutes. Check sudo journalctl -u mediastack-requests on the host.", "bad");
}
async function get(p) { const r = await fetch(p, {cache: "no-store"}); return r.json(); }
async function post(p, body, confirmText) {
  const b = lastBtn; lastBtn = null;
  if (confirmText && !confirm(confirmText)) return null;
  const what = b ? b.textContent.trim() : "Action", label = b ? b.innerHTML : "";
  if (b) { b.disabled = true; b.innerHTML = '<span class="spin"></span>Working…'; }
  const isReq = /\/(request|entry|catalog|apply)$/.test(p);      // handed to the installer on the host
  status(what, isReq ? "Sending the change request…" : "Working…", "busy");
  let j;
  try {
    const r = await fetch(p, {method: "POST", headers: {"Content-Type": "application/json", "X-Statusboard": "1"}, body: JSON.stringify(body || {})});
    j = await r.json().catch(() => ({ok: false, error: "HTTP " + r.status}));
  } catch (e) { j = {ok: false, error: "no answer from the status board (" + e.message + ")"}; }
  if (b) { b.disabled = false; b.innerHTML = label; }
  if (!j.ok) status(what + ": failed", j.error, "bad");
  else if (j.data && /^req-/.test(j.data.id || "")) { status(what, REQ_STATE.queued, "busy"); followRequest(j.data.id, what); }
  else if (!p.endsWith("/tailscale/ping")) status(what + ": done", typeof j.data === "string" ? j.data : "", "ok");
  return j;
}
const btn = (label, attrs, danger) => `<button class="act${danger ? " danger" : ""}" ${CAN ? "" : 'disabled title="Changes need https://status.&lt;domain&gt; with Authentik sign-in"'} ${attrs}>${esc(label)}</button>`;
const card = (k, v, sub) => `<div class="card"><div class="k">${esc(k)}</div><div class="v">${v}</div>${sub ? `<div class="mut">${sub}</div>` : ""}</div>`;
const fail = e => `<div class="card err">${esc(e)}</div>`;

async function loadTS() {
  const j = await get("/api/tailscale"); const el = $("#ts");
  if (!j.ok) { el.innerHTML = fail(j.error); return; }
  const d = j.data, s = d.self, ex = d.peers.find(p => p.exit_node);
  el.innerHTML = `<div class="grid">
    ${card("State", dot(d.backend === "Running") + esc(d.backend), esc(d.tailnet))}
    ${card("This node", esc(s.host), esc(s.ips.join("  ")))}
    ${card("Using exit node", ex ? esc(ex.host) : "none")}
    ${card("Advertises", esc(d.advertise_routes.join(", ") || "nothing"), s.exit_option || d.advertise_routes.some(r => r === "0.0.0.0/0") ? "exit node offered" : "")}
    ${card("Home relay (DERP)", esc(s.relay || "?"), esc(d.version))}
  </div>
  <div class="row"><span class="mut">Change exit node, routes or SSH in Tailscale's own web interface:</span>
    ${d.web_url ? `<a href="${esc(d.web_url)}" target="_blank" rel="noopener">${esc(d.web_url)}</a> <span class="mut">(reachable from your tailnet)</span>` : '<span class="mut">not available</span>'}</div>
  ${d.health.length ? `<h2>Health warnings</h2><div class="card">${d.health.map(esc).join("<br>")}</div>` : ""}
  <h2>Peers (${d.peers.length}, ${d.peers.filter(p => p.online).length} online)</h2>
  <table><tr><th>Device</th><th>Tailscale IP</th><th>OS</th><th>Connection</th><th>Traffic</th><th>Last seen</th><th></th></tr>
  ${d.peers.map(p => `<tr><td>${dot(p.online)}${esc(p.host)}${p.exit_node ? '<span class="tag">exit node in use</span>' : p.exit_option ? '<span class="tag">exit node</span>' : ""}
      ${p.routes.length ? `<div class="mut">routes: ${esc(p.routes.join(", "))}</div>` : ""}<div class="mut">${esc(p.dns)}</div></td>
    <td><code>${esc(p.ips[0] || "")}</code></td><td>${esc(p.os)}</td>
    <td>${p.addr ? "direct <code>" + esc(p.addr) + "</code>" : p.relay ? "relay " + esc(p.relay) : '<span class="mut">idle</span>'}</td>
    <td class="mut">↓${bytes(p.rx)} ↑${bytes(p.tx)}</td><td class="mut">${p.online ? "online" : esc(ago(p.last_seen))}</td>
    <td>${p.ips[0] ? btn("Ping", `data-ping="${esc(p.ips[0])}"`) : ""}</td></tr>`).join("")}</table>`;
  el.querySelectorAll("[data-ping]").forEach(b => b.onclick = async () => {
    b.disabled = true; b.textContent = "…";
    const r = await post("/api/tailscale/ping", {ip: b.dataset.ping}); b.disabled = false; b.textContent = "Ping";
    if (r && r.ok) { const x = r.data || {}; toast(x.Err ? x.Err : `${b.dataset.ping}: ${(x.LatencySeconds * 1000).toFixed(1)} ms ${x.Endpoint ? "direct " + x.Endpoint : "via DERP " + (x.DERPRegionCode || "")}`, !!x.Err); }
  });
}

// Headscale: read-only overview; users, nodes, routes and keys are managed in Headplane
const until = t => { if (!t || t.startsWith("0001-")) return "never"; const ms = Date.parse(t) - Date.now(); return ms < 0 ? "expired " + ago(t) : "in " + ago(new Date(Date.now() - ms).toISOString()).replace(/ ago$/, ""); };
async function loadHS() {
  const j = await get("/api/headscale"); const el = $("#hs");
  if (!j.ok) { el.innerHTML = fail(j.error); return; }
  const d = j.data, h = d.health || {}, nodes = d.nodes || [], users = d.users || [];
  const pending = n => n.available.filter(r => !n.approved.includes(r));
  const waiting = nodes.filter(n => pending(n).length);
  el.innerHTML = `<div class="grid">
    ${card("Headscale", dot(h.error ? false : h.databaseConnectivity !== false) + (h.error ? "unreachable" : "running"), h.error ? '<span class="err">' + esc(h.error) + "</span>" : "database " + (h.databaseConnectivity === false ? "not connected" : "connected"))}
    ${card("Nodes", esc(nodes.filter(n => n.online).length + " / " + nodes.length), "online / registered")}
    ${card("Users", esc(users.length), esc(users.map(u => u.name).join(", ")))}
    ${card("Routes waiting for approval", esc(waiting.reduce((a, n) => a + pending(n).length, 0)), waiting.length ? esc(waiting.map(n => n.name).join(", ")) : "none")}
  </div>
  <div class="row"><span class="mut">Add users, approve routes, expire or remove nodes and create keys in Headplane:</span>
    ${d.headplane_url ? `<a href="${esc(d.headplane_url)}" target="_blank" rel="noopener">${esc(d.headplane_url)}</a>` : '<span class="mut">Headplane is not enabled</span>'}</div>
  <h2>Nodes (${nodes.length}, ${nodes.filter(n => n.online).length} online)</h2>
  ${d.nodes_error ? fail(d.nodes_error) : nodes.length ? `<table><tr><th>Node</th><th>User</th><th>IP</th><th>Routes</th><th>Last seen</th><th>Key expires</th></tr>
  ${nodes.map(n => `<tr><td>${dot(n.online)}${esc(n.name)}${n.name !== n.host ? ` <span class="mut">(${esc(n.host)})</span>` : ""}${n.tags.map(t => ' <span class="tag">' + esc(t) + "</span>").join("")}</td>
    <td>${esc(n.user)}</td><td><code>${esc(n.ips[0] || "")}</code>${n.ips[1] ? '<div class="mut">' + esc(n.ips[1]) + "</div>" : ""}</td>
    <td>${n.approved.length ? esc(n.approved.join(", ")) : '<span class="mut">none</span>'}${pending(n).length ? '<div class="err">waiting: ' + esc(pending(n).join(", ")) + "</div>" : ""}</td>
    <td class="mut">${n.online ? "online" : esc(ago(n.last_seen) || "never")}</td><td class="mut">${esc(until(n.expiry))}</td></tr>`).join("")}</table>` : '<div class="card mut">No nodes yet.</div>'}
  <h2>Users (${users.length})</h2>
  ${d.users_error ? fail(d.users_error) : users.length ? `<table><tr><th>Name</th><th>Display name</th><th>Email</th><th>Nodes</th><th>Created</th></tr>
  ${users.map(u => `<tr><td>${esc(u.name)}</td><td>${esc(u.display)}</td><td>${esc(u.email)}</td><td>${esc(nodes.filter(n => n.user === u.name).length)}</td><td class="mut">${esc(ago(u.created))}</td></tr>`).join("")}</table>` : '<div class="card mut">No users.</div>'}`;
}

// server selection: dropdowns built from Gluetun's own server list (fetched once); GLSEL holds the choice while editing
let GLSEL = null, GLEDIT = false, SRV = null;
const FK = ["SERVER_COUNTRIES", "SERVER_REGIONS", "SERVER_CITIES", "SERVER_HOSTNAMES"];
const FCOL = {SERVER_COUNTRIES: 0, SERVER_REGIONS: 1, SERVER_CITIES: 2, SERVER_HOSTNAMES: 3};
const FNAME = {SERVER_COUNTRIES: "countries", SERVER_REGIONS: "regions", SERVER_CITIES: "cities", SERVER_HOSTNAMES: "servers (hostnames)"};
const splitList = v => (v || "").split(",").map(x => x.trim()).filter(Boolean);
function renderSel(c) {
  const box = $("#glsel"); if (!box) return;
  if (!GLSEL) GLSEL = Object.fromEntries(FK.map(k => [k, splitList(c[k])]));
  if (!SRV) {
    box.innerHTML = '<div class="mut">Loading the server list…</div>';
    get("/api/gluetun/servers").then(j => {
      SRV = j.ok ? j.data : {error: j.error || "unavailable"};
      if (!j.ok) setTimeout(() => { if (SRV && SRV.error) { SRV = null; if (!GLEDIT) loadGL(); } }, 15000);   // try again
      renderSel(c); });
    return;
  }
  const lc = x => String(x).toLowerCase();
  if (SRV.error) {                                   // no list to build dropdowns from: plain text fields
    box.innerHTML = `<div class="err">Server list not available for the dropdowns (${esc(SRV.error)}); retrying in a moment. Meanwhile type the names, comma-separated.</div>` + FK.map(k => `<div class="row"><label style="width:150px">${esc(FNAME[k])}</label>
      <input data-fk="${k}" value="${esc(GLSEL[k].join(", "))}" placeholder="any" style="flex:1"></div>`).join("");
    box.querySelectorAll("[data-fk]").forEach(i => i.oninput = () => { GLEDIT = true; GLSEL[i.dataset.fk] = splitList(i.value); });
    return;
  }
  // a list is narrowed only by the choices above it (country → region → city → server), never by those below
  const match = (r, upto) => FK.every((k, i) => (upto !== undefined && i >= FK.indexOf(upto)) || !GLSEL[k].length || GLSEL[k].some(v => lc(v) === lc(r[FCOL[k]])));
  const hits = SRV.servers.filter(r => match(r));      // what Gluetun will choose from: every filter applies
  box.innerHTML = FK.map(k => {
    const n = {}; SRV.servers.filter(r => match(r, k)).forEach(r => { const v = r[FCOL[k]]; if (v) n[v] = (n[v] || 0) + 1; });
    const opts = Object.keys(n).filter(v => !GLSEL[k].some(x => lc(x) === lc(v))).sort((a, b) => a.localeCompare(b));
    if (!opts.length && !GLSEL[k].length) return "";            // this provider's list has no such field
    return `<div class="row" style="align-items:flex-start"><label style="width:150px">${esc(FNAME[k])}</label><div style="flex:1">
      ${GLSEL[k].map(v => { const z = !hits.some(r => lc(r[FCOL[k]]) === lc(v)); return `<span class="chip${z ? " err" : ""}" title="${z ? "No server matches this together with the other choices" : ""}">${esc(v)}${z ? " (0 match)" : ""}<a href="#" data-rm="${k}" data-v="${esc(v)}" title="remove">×</a></span>`; }).join("") || '<span class="mut">any</span>'}
      <div>${opts.length ? `<select data-add="${k}" style="max-width:100%"><option value="">Add ${esc(FNAME[k].replace(/ \(.*/, ""))}…</option>${opts.map(v => `<option value="${esc(v)}">${esc(v)} (${n[v]})</option>`).join("")}</select>`
        : `<span class="mut">no other ${esc(FNAME[k].replace(/ \(.*/, ""))}${FK.indexOf(k) ? " for the choices above" : ""}</span>`}</div></div></div>`;
  }).join("") + `<div class="${hits.length ? "mut" : "err"}">${hits.length} of ${SRV.servers.length} ${esc(SRV.vpn_type || "")} servers match${SRV.pf_only ? " (port forwarding on: only servers that support it)" : ""}${hits.length ? "" : ": Gluetun could not connect. Remove a choice."}</div>`;
  box.querySelectorAll("[data-add]").forEach(s => {
    s.onfocus = () => { GLEDIT = true; };
    s.onchange = () => { if (s.value) { GLSEL[s.dataset.add].push(s.value); GLEDIT = true; renderSel(c); } };
  });
  box.querySelectorAll("[data-rm]").forEach(a => a.onclick = e => { e.preventDefault(); GLEDIT = true;
    GLSEL[a.dataset.rm] = GLSEL[a.dataset.rm].filter(v => v !== a.dataset.v); renderSel(c); });
}
// which apps use the VPN: from the installer's compose settings; the IPs are Gluetun's and this board's own
function netTable(n, vpnIP) {
  const apps = (n && n.apps) || [];
  if (!apps.length) return `<h2>Which apps use the VPN</h2><div class="card mut">Not known yet: run Apply in the installer once.</div>`;
  const order = {vpn: 0, direct: 1, host: 2}, label = {vpn: "VPN (through Gluetun)", direct: "direct", host: "direct (host network)"};
  const rows = apps.slice().sort((a, b) => (order[a.via] - order[b.via]) || a.title.localeCompare(b.title));
  const seen = a => a.via === "vpn" ? (vpnIP || "the VPN's IP") : (n.direct_ip || (n.direct_ip_error ? "your home IP (lookup failed)" : "your home IP"));
  const nv = apps.filter(a => a.via === "vpn").length;
  return `<h2>Which apps use the VPN</h2>
  <div class="mut">${nv} of ${apps.length} apps go out through the VPN. Apps behind Gluetun share its connection, so websites see the VPN's IP; the others see your home IP.</div>
  <table><tr><th>App</th><th>Network</th><th>Seen on the internet as</th><th></th></tr>
  ${rows.map(a => `<tr><td>${esc(a.title)}</td><td>${dot(a.via === "vpn" ? true : null)}${esc(label[a.via] || a.via)}</td><td><code>${esc(seen(a))}</code></td><td class="mut">${esc(a.via === "vpn" ? "" : a.why)}</td></tr>`).join("")}</table>
  <div class="mut">From the installer's settings at the last Apply${n.written ? " (" + esc(n.written) + ")" : ""}. Change which apps use the VPN in the installer.</div>`;
}
async function loadGL() {
  if (GLEDIT) return;                    // choosing servers: the 10 s refresh leaves the tab alone
  const j = await get("/api/gluetun"); const el = $("#gl");
  if (GLEDIT) return;                    // editing started while this refresh was on its way
  if (!j.ok) { el.innerHTML = fail(j.error); return; }
  const d = j.data, c = d.config, ip = d.public_ip || {}, vpn = d.vpn || {}, pf = d.port_forward || {}, up = d.updater || {};
  const running = vpn.status === "running";
  el.innerHTML = `<div class="grid">
    ${card("VPN", dot(vpn.error ? null : running) + esc(vpn.error ? "unreachable" : vpn.status), vpn.error ? '<span class="err">' + esc(vpn.error) + "</span>" : esc(c.VPN_SERVICE_PROVIDER + " / " + c.VPN_TYPE))}
    ${card("Public IP", esc(ip.public_ip || "—"), esc([ip.city, ip.region, ip.country].filter(Boolean).join(", ")) + (ip.organization ? "<br>" + esc(ip.organization) : ""))}
    ${card("Forwarded port", esc(pf.port || (pf.ports && pf.ports[0]) || "none"), (pf.error ? '<span class="mut">' + esc(pf.error) + "</span>" : "") +
        (d.qbt && d.qbt.result ? (pf.error ? "<br>" : "") + dot(d.qbt.result === "ok" ? true : d.qbt.result === "pending" ? null : false) +
          esc("qBittorrent " + (d.qbt.result === "ok" ? "uses port " + d.qbt.port : d.qbt.result === "pending" ? "being set to " + d.qbt.port : "not set: " + (d.qbt.detail || ""))) +
          '<div class="mut">' + esc(d.qbt.time ? new Date(d.qbt.time).toLocaleString() : "") + "</div>" +
          (d.qbt.result !== "ok" && d.qbt.result !== "pending" ? '<div style="margin-top:6px">' + btn("Set qBittorrent's port now", 'id="pfresync"') + "</div>" : "") : ""))}
    ${card("Server list", c.VPN_SERVICE_PROVIDER === "custom" ? "—" : (d.servers && d.servers.timestamp ? esc(new Date(d.servers.timestamp * 1000).toLocaleString()) : "—"),
        c.VPN_SERVICE_PROVIDER === "custom" ? '<span class="mut">provider custom has no server list</span>' :
        (d.servers && d.servers.timestamp ? esc(d.servers.count + " servers") : '<span class="mut">' + esc((d.servers && d.servers.error) || "unknown") + "</span>") +
        '<div class="mut">' + esc(c.VPN_UPDATER === "proton-account" ? "Updates need a Proton account (a free one is enough for free servers): Settings → 8 in the installer"
          : c.VPN_UPDATER && c.VPN_UPDATER !== "off" && c.VPN_UPDATER_MODE === "host" ? "Updated by the installer every " + c.VPN_UPDATER + " from Gluetun's published list (no Proton sign-in; for Proton's newest list run 8 → 5 in the installer)"
          : c.VPN_UPDATER && c.VPN_UPDATER !== "off" ? "Updated by Gluetun every " + c.VPN_UPDATER + (up.status === "crashed" ? "" : up.status ? " · updater " + up.status : "")
          : "Automatic updates off (Settings → 8); the list is the one built into Gluetun") + "</div>" +
        (c.VPN_UPDATER_MODE === "host" && d.host_update && d.host_update.result ? '<div class="' + (/failed|partial/.test(d.host_update.result) ? "err" : "mut") + '">Last update ' +
          esc({ok: "succeeded", partial: "partly done", running: "running"}[d.host_update.result] || d.host_update.result) + (d.host_update.time ? " " + esc(ago(d.host_update.time)) : "") +
          (d.host_update.detail ? ": " + esc(d.host_update.detail) : "") + "</div>" : "") +
        (c.VPN_UPDATER_MODE !== "host" && up.status === "crashed" ? '<div class="err">The last server-list update failed. The list above is still used; Gluetun\'s log has the reason (installer: M → gluetun → logs).</div>' : ""))}
  </div>
  <div class="row">${btn("Restart VPN", 'data-a="restart"')} ${btn("Stop VPN", 'data-a="stop"', true)} ${btn("Start VPN", 'data-a="start"')} ${c.VPN_SERVICE_PROVIDER === "custom" || c.VPN_UPDATER === "proton-account" ? "" : btn("Update server list now", 'data-a="update_servers"')}</div>
  <h2>Server selection</h2>
  <div class="card"><div class="mut">Changing these recreates Gluetun (the download apps restart with it). The installer validates and applies the change on the host.</div>
  ${c.VPN_SERVICE_PROVIDER === "custom" ? `
    <div class="mut">Provider custom connects to one server. To move to another server of the same provider, copy its Endpoint and PublicKey from that server's WireGuard config.${c.VPN_TYPE === "wireguard" ? "" : " (OpenVPN: change the .ovpn file in the installer.)"}</div>
    ${c.VPN_TYPE === "wireguard" ? [["VPN_ENDPOINT_IP","server IP","203.0.113.10"],["VPN_ENDPOINT_PORT","port","51820"],["WIREGUARD_PUBLIC_KEY","server public key","44 characters ending in ="]].map(([k,l,ph]) => `<div class="row"><label style="width:150px">${l}</label>
      <input id="e_${k}" value="${esc(c[k])}" placeholder="${ph}" style="flex:1"></div>`).join("") + `<div class="row">${btn("Apply server", 'id="applye"')} ${btn("Recreate Gluetun", 'id="recreate"', true)}</div>` : `<div class="row">${btn("Recreate Gluetun", 'id="recreate"', true)}</div>`}` : `
    <div id="glsel"></div>
    <div class="row">${btn("Apply server selection", 'id="applyf"')} <button class="act" id="resetf">Reset</button> ${btn("Recreate Gluetun", 'id="recreate"', true)}</div>`}</div>
  ${c.VPN_PF_CAPABLE === "yes" ? `<h2>Port forwarding</h2>
  <div class="card"><div class="row">${dot(c.VPN_PORT_FORWARDING === "on")} ${c.VPN_PORT_FORWARDING === "on" ? "on" : "off"}${c.VPN_PORT_FORWARDING_PROVIDER ? ' <span class="mut">(' + esc(c.VPN_PORT_FORWARDING_PROVIDER) + ")</span>" : ""}
    ${btn(c.VPN_PORT_FORWARDING === "on" ? "Turn off" : "Turn on", 'id="pftoggle"')}</div>
    <div class="mut">${c.VPN_SERVICE_PROVIDER === "protonvpn" || c.VPN_PORT_FORWARDING_PROVIDER === "protonvpn" ? "ProtonVPN: needs a P2P server and a WireGuard config made with NAT-PMP (Port Forwarding) on. " : ""}With qBittorrent behind Gluetun, its listening port follows the forwarded port.${c.VPN_SERVICE_PROVIDER === "custom" && !c.VPN_PORT_FORWARDING_PROVIDER ? " Provider custom: set whose port forwarding to use in the installer (Settings → 8) first." : ""}</div></div>` : ""}
  ${netTable(d.network, ip.public_ip)}
  <h2>Recent change requests</h2><div class="reqs mut">…</div>`;
  el.querySelectorAll("[data-a]").forEach(b => b.onclick = () => post("/api/gluetun/action", {action: b.dataset.a},
      b.dataset.a === "stop" ? "Stop the VPN? The download apps lose their connection until it is started again." : null).then(() => setTimeout(loadGL, 2500)));
  renderSel(c);
  const af = $("#applyf"); if (af) af.onclick = () => { const body = {action: "vpn_filters"};
    FK.forEach(k => body[k] = (GLSEL ? GLSEL[k] : splitList(c[k])).join(","));
    post("/api/gluetun/request", body, "Apply the new server selection? Gluetun and the apps behind it restart.")
      .then(r => { if (r && r.ok) { GLEDIT = false; GLSEL = null; } loadReqs(); }); };
  const rf = $("#resetf"); if (rf) rf.onclick = () => { GLEDIT = false; GLSEL = null; loadGL(); };
  const ae = $("#applye"); if (ae) ae.onclick = () => { const body = {action: "vpn_endpoint"};
    ["VPN_ENDPOINT_IP","VPN_ENDPOINT_PORT","WIREGUARD_PUBLIC_KEY"].forEach(k => body[k] = $("#e_" + k).value.trim());
    post("/api/gluetun/request", body, "Connect to this server? Gluetun and the apps behind it restart.").then(loadReqs); };
  const pt = $("#pftoggle"); if (pt) pt.onclick = () => post("/api/gluetun/request", {action: "vpn_portforward", VPN_PORT_FORWARDING: c.VPN_PORT_FORWARDING === "on" ? "off" : "on"},
    "Turn port forwarding " + (c.VPN_PORT_FORWARDING === "on" ? "off" : "on") + "? Gluetun and the apps behind it restart.").then(loadReqs);
  const pr = $("#pfresync"); if (pr) pr.onclick = () => post("/api/gluetun/request", {action: "pf_resync"}).then(loadReqs);
  $("#recreate").onclick = () => post("/api/gluetun/request", {action: "gluetun_recreate"}, "Recreate Gluetun and the apps behind it?").then(loadReqs);
  loadReqs();
}
async function loadReqs() {
  const el = document.querySelector("section.on .reqs"); if (!el) return;
  const j = await get("/api/requests");
  if (!j.ok || !Array.isArray(j.data)) { el.innerHTML = fail(j.error || "unavailable"); return; }
  el.innerHTML = j.data.length ? `<table><tr><th>Request</th><th>State</th><th>Result</th></tr>${j.data.map(r => `<tr><td><code>${esc(r.id)}</code></td>
    <td>${esc(r.state)}</td><td>${r.status ? dot(r.status === "ok") + esc(r.message || r.status) : ""}<div class="mut">${esc(r.finished || "")}</div></td></tr>`).join("")}</table>` : "none yet";
}

const ORIGIN = {crowdsec: ["Your detections", "caught on this server by a CrowdSec scenario"], cscli: ["Manual bans", "banned by hand (board or cscli)"],
  CAPI: ["Community blocklist", "reported by other CrowdSec users"], lists: ["Subscribed lists", "blocklists from the CrowdSec console"],
  console: ["Console", "added in the CrowdSec console"], appsec: ["AppSec", "blocked by the web application firewall"]};
// Go duration (e.g. 167h59m3.5s) -> "6d 23h"
function dur(g) {
  const m = /^(-)?(?:(\d+)h)?(?:(\d+)m)?(?:([\d.]+)s)?/.exec(g || ""); if (!m || m[1]) return g || "";
  const t = (+m[2] || 0) * 3600 + (+m[3] || 0) * 60 + Math.floor(+m[4] || 0), d = Math.floor(t / 86400), h = Math.floor(t % 86400 / 3600), mi = Math.floor(t % 3600 / 60);
  return d ? d + "d " + h + "h" : h ? h + "h " + mi + "m" : mi ? mi + "m" : t + "s";
}
const decTable = rows => `<table><tr><th>IP / range</th><th>Type</th><th>Origin</th><th>Why (scenario)</th><th>Expires in</th><th></th></tr>
  ${rows.map(x => `<tr><td><code>${esc(x.value)}</code> <span class="mut">${esc(x.scope)}</span></td><td>${esc(x.type)}</td><td>${esc(ORIGIN[x.origin] ? ORIGIN[x.origin][0] : x.origin)}</td>
  <td>${esc(x.scenario)}</td><td class="mut" title="${esc(x.duration)}">${esc(dur(x.duration))}</td><td>${btn("Unban", `data-unban="${esc(x.value)}"`)}</td></tr>`).join("")}</table>`;
async function loadCS() {
  const j = await get("/api/crowdsec"); const el = $("#cs");
  if (!j.ok) { el.innerHTML = fail(j.error); return; }
  const d = j.data, m = d.metrics || {};
  const noParse = !m.error && (m["Log lines read"] || 0) > 0 && !(m["Lines parsed OK"] || 0);
  el.innerHTML = `<div class="grid">${m.error ? fail(m.error) : Object.entries(m).map(([k, v]) => card(k, esc(v.toLocaleString()))).join("") || card("Metrics", "none yet")}</div>
  ${noParse ? `<div class="card" style="border-left:4px solid var(--bad)"><b class="err">CrowdSec reads Traefik's log but parses none of it</b>, so it detects nothing on this server (the community blocklist still works). Run Apply in the installer: it installs the missing parsers and checks a log line.</div>` : ""}
  <h2>Ban an IP or range</h2>
  <div class="row"><input id="bip" placeholder="203.0.113.7 or 203.0.113.0/24" style="width:240px"><input id="bdur" value="4h" style="width:70px" title="e.g. 30m, 4h, 7d">
    <input id="breason" placeholder="reason" style="flex:1;min-width:140px">${btn("Ban", 'id="ban"', true)}</div>
  <h2>Active decisions (${esc((d.decision_total || 0).toLocaleString())})</h2>
  ${d.decisions_error ? fail(d.decisions_error) : `
  <div class="mut">IPs and ranges the Traefik bouncer currently refuses (HTTP 403 on every site). Each row is one block.</div>
  <div class="grid">${Object.entries(d.decision_counts || {}).sort((a, b) => b[1] - a[1]).map(([o, n]) => card(ORIGIN[o] ? ORIGIN[o][0] : o, esc(n.toLocaleString()), ORIGIN[o] ? esc(ORIGIN[o][1]) : "origin " + esc(o))).join("") || card("Blocks", "0", "nothing blocked right now")}</div>
  <div class="row"><input id="csq" placeholder="Is an IP blocked? e.g. 198.51.100.4" style="width:280px">${'<button class="act" id="csfind">Look up</button>'}<span id="csres" class="mut"></span></div>
  <h2>Your detections and manual bans (${esc((d.decisions || []).length)})</h2>
  ${(d.decisions || []).length ? decTable(d.decisions) : '<div class="card mut">None: no address has triggered a scenario on your server, and nothing was banned by hand.</div>'}
  ${(d.decisions_bulk_sample || []).length ? `<details><summary>Community and list blocks: ${esc(((d.decision_counts || {}).CAPI || 0) + ((d.decision_counts || {}).lists || 0))} (first ${d.decisions_bulk_sample.length} shown)</summary>
    <div class="mut">Addresses other CrowdSec users reported, downloaded automatically. Most never contacted your server; unbanning one only lasts until the next download.</div>
    ${decTable(d.decisions_bulk_sample)}</details>` : ""}`}
  <h2>Recent alerts</h2>
  ${d.alerts_error ? fail(d.alerts_error) : (d.alerts || []).length ? `<table><tr><th>When</th><th>Scenario</th><th>Source</th><th>Events</th><th>Decisions</th></tr>
    ${d.alerts.map(a => `<tr><td class="mut">${esc(ago(a.created) || a.created)}</td><td>${esc(a.scenario)}</td><td><code>${esc(a.source)}</code> ${esc(a.country)}</td>
    <td>${esc(a.events)}</td><td>${esc(a.decisions)}</td></tr>`).join("")}</table>` : '<div class="card mut">No alerts.</div>'}`;
  const fq = $("#csfind"); if (fq) fq.onclick = async () => {
    const ip = $("#csq").value.trim(), r = $("#csres"); if (!ip) return; r.textContent = " looking up…";
    const j = await get("/api/crowdsec/search?ip=" + encodeURIComponent(ip));
    r.innerHTML = !j.ok ? ' <span class="err">' + esc(j.error) + "</span>" : !j.data.length ? " " + dot(true) + esc(ip + " is not blocked")
      : " " + dot(false) + esc(ip + " is blocked: ") + j.data.map(x => esc((ORIGIN[x.origin] ? ORIGIN[x.origin][0] : x.origin) + " · " + x.scenario + " · " + dur(x.duration) + " left" + (x.value !== ip ? " (range " + x.value + ")" : ""))).join("; ");
  };
  const b = $("#ban"); if (b) b.onclick = () => post("/api/crowdsec/ban", {ip: $("#bip").value, duration: $("#bdur").value, reason: $("#breason").value},
      "Ban " + $("#bip").value + " for " + $("#bdur").value + "?").then(loadCS);
  el.querySelectorAll("[data-unban]").forEach(x => x.onclick = () => post("/api/crowdsec/unban", {ip: x.dataset.unban}, "Unban " + x.dataset.unban + "?").then(loadCS));
}

// DDNS: records for any provider DDNS-Updater supports; the form is built from the provider catalogue
let DDFORM = null;                    // {op, id, provider} while the add/edit form is open (auto-refresh leaves it alone)
async function loadDD() {
  if (DDFORM) return;
  const j = await get("/api/ddns"); const el = $("#dd");
  if (!j.ok) { el.innerHTML = fail(j.error); return; }
  const d = j.data, c = d.config, cat = d.catalog || {providers: {}}, ents = d.entries || [];
  const provs = Object.keys(cat.providers).sort();
  const status = Object.fromEntries((d.records || []).map(r => [r.name, r]));
  const live = d.live, liveRows = (live && live.rows) || [];
  const liveFor = e => { const f = e.fields || {}, dom = (f.domain || "").toLowerCase();
    const m = liveRows.filter(r => r.domain.toLowerCase() === dom || (f.host && r.domain.toLowerCase() === (f.host + "." + dom)));
    return m.find(r => r.provider.toLowerCase().replace(/[^a-z0-9]/g, "").includes(e.provider.replace(/[^a-z0-9]/g, ""))) || m[0]; };
  const liveIP = ((d.live && d.live.rows) || []).map(r => r.current_ip).find(x => x && x !== "N/A");
  const now = (d.records || [])[0] || (liveIP ? {ip: liveIP} : {});
  el.innerHTML = `<div class="grid">${card("Mode", esc(c.DDNS_PROVIDER || "none"), c.DDNS_PROVIDER === "records" ? "records edited here or in the installer" : c.DDNS_PROVIDER === "custom" ? "your own config.json" : "DDNS-Updater off")}
    ${card("Records", esc(ents.length))}
    ${card("Current public IP", esc(now.ip || "—"), now.ip ? esc(ago(now.since)) : esc(d.note || ""))}
    ${card("Provider list", esc(provs.length + " providers"), esc("DDNS-Updater " + (cat.version || "?")))}</div>
  ${c.DDNS_URL ? `<div class="row"><span class="mut">DDNS-Updater's own status page:</span> <a href="${esc(c.DDNS_URL)}" target="_blank" rel="noopener">${esc(c.DDNS_URL)}</a></div>` : ""}
  <h2>Records</h2>
  ${c.DDNS_PROVIDER !== "records" ? `<div class="card mut">${c.DDNS_PROVIDER === "custom" ? "Records come from your own config.json." : "DDNS is off."} To edit records here, choose <b>records</b> in the installer: Settings → E.</div>` : `
  ${live && live.error ? `<div class="card"><span class="err">${esc(live.error)}</span></div>` : ""}
  ${(d.state || {}).pending ? `<div class="card" style="border-left:4px solid var(--warn, #d97706)"><div class="row" style="margin:0"><b>${esc(d.state.pending)} change(s) not applied yet.</b>
    <span class="mut">DDNS-Updater still runs with the records it had${d.state.applied_at ? " at " + esc(d.state.applied_at) : ""}.</span>
    ${btn("Apply changes", 'id="ddapply"')}</div><div class="mut">Applying recreates only DDNS-Updater; nothing else restarts.</div></div>` : ""}
  <table><tr><th>Provider</th><th>Domain</th><th>IP version</th><th>DDNS-Updater status</th><th>Current IP</th><th>Changed</th><th></th></tr>
  ${ents.map(e => { const f = e.fields || {}, r = status[f.domain] || {}, t = (cat.providers[e.provider] || {}).title || e.provider, L = liveFor(e);
    return `<tr><td>${esc(t)}</td><td><code>${esc(f.domain || f.host || "—")}</code></td><td class="mut">${esc(f.ip_version || "default")}</td>
    <td>${L ? `<span class="${L.state === "bad" ? "err" : L.state === "ok" ? "ok" : "mut"}">${esc(L.status)}</span>` : '<span class="mut">not on DDNS-Updater\'s page (yet)</span>'}</td>
    <td>${esc(r.ip || (L && L.current_ip !== "N/A" && L.current_ip) || "not updated yet")}</td><td class="mut">${esc(ago(r.since))}</td>
    <td>${btn("Edit", `data-ed="${esc(e.id)}"`)} ${btn("Clone", `data-cl="${esc(e.id)}"`)} ${btn("Remove", `data-rm="${esc(e.id)}"`, true)}</td></tr>`; }).join("") || '<tr><td colspan="7" class="mut">No records yet.</td></tr>'}</table>
  <div class="mut">Status is what DDNS-Updater shows on its own page; a failure shows its reason. More detail: its log, in the installer (Settings → E → L, or Containers → ddns-updater → logs).</div>
  <div class="row"><select id="ddprov" style="min-width:220px"><option value="">Add a record for…</option>${provs.map(n => `<option value="${esc(n)}">${esc(cat.providers[n].title || n)}</option>`).join("")}</select>
    ${btn("Add record", 'id="ddadd"')} ${btn("Refresh provider list", 'id="ddcat"')}</div>
  <div id="ddform"></div>
  <div class="mut">Save as many changes as you like, then press <b>Apply changes</b>: the installer recreates only DDNS-Updater, once. Tokens and passwords go into the installer's vault.</div>`}
  <h2>Recent change requests</h2><div class="reqs mut">…</div>`;
  const STORED = "<stored>";
  const typed = (f, v) => f && f.type === "int" && /^-?\d+$/.test(v) ? Number(v) : f && f.type === "bool" && /^(true|false)$/.test(v) ? v === "true" : v;
  const asJSON = (P, prov, ent) => {          // a new record: the docs example; an existing one: its values
    if (!ent) {
      if (P.sample) return JSON.stringify(Object.assign({provider: prov}, P.sample), null, 2);
      const o = {provider: prov}; P.fields.filter(f => f.required || f.group).forEach(f => o[f.name] = f.type === "bool" ? false : f.type === "int" ? 0 : "");
      return JSON.stringify(o, null, 2);
    }
    const o = {provider: prov}, fd = Object.fromEntries(P.fields.map(f => [f.name, f])), v = Object.assign({}, ent.fields || {});
    (ent.secret_fields || []).forEach(k => v[k] = STORED);
    P.fields.map(f => f.name).concat(Object.keys(v).filter(k => !fd[k])).forEach(k => { if (k in v && v[k] !== "") o[k] = v[k] === STORED ? STORED : typed(fd[k], v[k]); });
    return JSON.stringify(o, null, 2);
  };
  const open = (op, prov, ent, mode, clone) => {
    const P = cat.providers[prov]; if (!P) { toast("Unknown provider " + prov, true); return; }
    DDFORM = {op, provider: prov, id: ent && !clone ? ent.id : "", mode: mode || "form", copy_from: clone ? ent.id : ""};
    const extra = clone ? {copy_from: ent.id} : {};
    const heading = clone ? "Clone of " + ((ent.fields || {}).domain || "record") + " (" + (P.title || prov) + ")" : (op === "add" ? "New " : "Edit ") + (P.title || prov) + " record";
    const sampleBox = P.sample ? `<details class="mut" style="margin:6px 0"><summary>Example from DDNS-Updater's docs</summary><pre style="white-space:pre-wrap">${esc(JSON.stringify(Object.assign({provider: prov}, P.sample), null, 2))}</pre></details>` : "";
    const modeRow = `<div class="row">${btn("Form", 'id="ddmf"' )} ${btn("Edit as JSON", 'id="ddmj"')}<span class="mut">now: ${DDFORM.mode === "json" ? "JSON" : "form"}</span></div>`;
    if (DDFORM.mode === "json") {
      $("#ddform").innerHTML = `<div class="card"><b>${esc(heading)} (JSON)</b>${modeRow}${sampleBox}
        <div class="mut">One record. Secrets: type the value; <code>${esc(STORED)}</code> keeps the one in the vault${clone ? " (copied from the original)" : ""}. A field you delete is removed from the record.${clone ? " Change the domain (or another field) so it differs from the original." : ""}</div>
        <textarea id="ddjson" spellcheck="false" style="width:100%;min-height:220px;font-family:monospace">${esc(asJSON(P, prov, ent))}</textarea>
        <div class="row">${btn(op === "add" ? "Add record" : "Save changes", 'id="ddsave"')} <button class="act" id="ddcancel">Cancel</button></div></div>`;
      $("#ddmf").onclick = () => open(op, prov, ent, "form", clone); $("#ddmj").onclick = () => {};
      $("#ddcancel").onclick = () => { DDFORM = null; loadDD(); };
      $("#ddsave").onclick = () => {
        const txt = $("#ddjson").value; let o;
        try { o = JSON.parse(txt); } catch (e) { toast("Not valid JSON: " + e.message, true); return; }
        if (!o || typeof o !== "object" || Array.isArray(o)) { toast("The JSON must be one object", true); return; }
        if (o.provider !== prov) { toast('"provider" must stay "' + prov + '" (add a new record for another provider)', true); return; }
        post("/api/ddns/entry", Object.assign({op, id: DDFORM.id, json: txt}, extra), (op === "add" ? "Add" : "Save") + " this " + (P.title || prov) + " record? It is used once you press Apply changes.")
          .then(r => { if (r && r.ok) { DDFORM = null; loadDD(); } });
      };
      $("#ddform").scrollIntoView({behavior: "smooth", block: "start"});
      return;
    }
    const cur = ent ? ent.fields || {} : {}, have = new Set(ent ? ent.secret_fields || [] : []);
    const groups = [...new Set(P.fields.filter(f => f.group).map(f => f.group))];
    const inp = f => {
      const id = "ddf_" + f.name, v = cur[f.name] ?? "";
      if (f.secret) return `<input id="${id}" type="password" autocomplete="new-password" placeholder="${have.has(f.name) ? (clone ? "copied from the original: leave blank to keep" : "stored: leave blank to keep") : f.required ? "required" : "optional"}" style="flex:1">`;
      if (f.type === "bool") return `<select id="${id}"><option value="">default</option><option value="true" ${v === "true" ? "selected" : ""}>true</option><option value="false" ${v === "false" ? "selected" : ""}>false</option></select>`;
      if (f.name === "ip_version") return `<select id="${id}">${["", "ipv4", "ipv6", "ipv4 or ipv6"].map(o => `<option value="${o}" ${v === o ? "selected" : ""}>${o || "default"}</option>`).join("")}</select>`;
      return `<input id="${id}" value="${esc(v)}" placeholder="${esc(f.example ? "e.g. " + f.example : f.required ? "required" : "optional")}" style="flex:1" ${f.type === "int" ? 'inputmode="numeric"' : ""}>`;
    };
    $("#ddform").innerHTML = `<div class="card"><b>${esc(heading)}</b>${modeRow}${sampleBox}
      ${groups.length ? `<div class="mut">Fill in one of: ${groups.map(g => esc(P.fields.filter(f => f.group === g).map(f => f.name).join(" + "))).join(" <b>or</b> ")}</div>` : ""}
      ${P.fields.map(f => `<div class="row" style="align-items:flex-start"><label style="width:170px">${esc(f.name)}${f.required ? ' <span class="err">*</span>' : ""}${f.secret ? ' <span class="tag">secret</span>' : ""}</label>
        <div style="flex:1"><div class="row" style="margin:0">${inp(f)}</div>${f.desc ? `<div class="mut">${esc(f.desc)}</div>` : ""}</div></div>`).join("")}
      <div class="row">${btn(op === "add" ? "Add record" : "Save changes", 'id="ddsave"')} <button class="act" id="ddcancel">Cancel</button></div></div>`;
    $("#ddmj").onclick = () => open(op, prov, ent, "json", clone); $("#ddmf").onclick = () => {};
    $("#ddcancel").onclick = () => { DDFORM = null; loadDD(); };
    $("#ddsave").onclick = () => {
      const fields = {};
      P.fields.forEach(f => { const x = $("#ddf_" + f.name); if (!x) return; const v = x.value.trim(); if (v !== "" || (!f.secret && op === "edit")) fields[f.name] = v; });
      const miss = P.fields.filter(f => f.required && !f.secret && !fields[f.name]).map(f => f.name)
        .concat(P.fields.filter(f => f.required && f.secret && !fields[f.name] && !have.has(f.name)).map(f => f.name));
      if (miss.length) { toast("Required: " + miss.join(", "), true); return; }
      post("/api/ddns/entry", Object.assign({op, id: DDFORM.id, provider: prov, fields}, extra), (op === "add" ? "Add" : "Save") + " this " + (P.title || prov) + " record? It is used once you press Apply changes.")
        .then(r => { if (r && r.ok) { DDFORM = null; loadDD(); } });
    };
    $("#ddform").scrollIntoView({behavior: "smooth", block: "start"});
  };
  const add = $("#ddadd"); if (add) add.onclick = () => { const p = $("#ddprov").value; if (p) open("add", p); else toast("Choose a provider first", true); };
  const ap = $("#ddapply"); if (ap) ap.onclick = () => post("/api/ddns/apply", {}, "Apply the DDNS changes? DDNS-Updater is recreated with the new records.").then(() => setTimeout(loadDD, 1500));
  const cr = $("#ddcat"); if (cr) cr.onclick = () => post("/api/ddns/catalog", {}, "Download DDNS-Updater's provider list again?").then(loadReqs);
  el.querySelectorAll("[data-ed]").forEach(b => b.onclick = () => { const e = ents.find(x => x.id === b.dataset.ed); if (e) open("edit", e.provider, e); });
  el.querySelectorAll("[data-cl]").forEach(b => b.onclick = () => { const e = ents.find(x => x.id === b.dataset.cl); if (e) open("add", e.provider, e, "form", true); });
  el.querySelectorAll("[data-rm]").forEach(b => b.onclick = () => post("/api/ddns/entry", {op: "remove", id: b.dataset.rm}, "Remove this record? DDNS-Updater stops updating it once you press Apply changes.").then(loadReqs));
  loadReqs();
}

const loaders = {ts: loadTS, hs: loadHS, gl: loadGL, cs: loadCS, dd: loadDD};
function show(t) { TAB = t; document.querySelectorAll("nav button").forEach(b => b.classList.toggle("on", b.dataset.t === t));
  document.querySelectorAll("section").forEach(s => s.classList.toggle("on", s.id === t)); try { localStorage.setItem("tab", t); } catch (e) {} refresh(); }
async function refresh() { const el = $("#" + TAB); if (!el.innerHTML) el.innerHTML = '<div class="mut">Loading…</div>';
  if (document.activeElement && document.activeElement.tagName === "INPUT") return;      // don't wipe a form being typed in
  try { await loaders[TAB](); } catch (e) { el.innerHTML = fail(e); } }
document.querySelectorAll("nav button").forEach(b => b.onclick = () => show(b.dataset.t));
get("/api/whoami").then(j => { CAN = !!(j.ok && j.data.can_act); const u = j.ok ? j.data.user : "";
  $("#who").textContent = (u ? u + (CAN ? "" : " (read-only)") : CAN ? "changes enabled on the LAN port" : "read-only: open https://status.<domain> to make changes") + " · v" + PAGE_VERSION;
  // tabs for what is installed: Tailscale (the node container), Headscale (the control server), or both
  const f = (j.ok && j.data.features) || {tailscale: true};
  const tabOn = {ts: f.tailscale !== false, hs: !!f.headscale};
  document.querySelectorAll("nav button").forEach(b => { if (b.dataset.t in tabOn) b.hidden = !tabOn[b.dataset.t]; });
  const avail = [...document.querySelectorAll("nav button")].filter(b => !b.hidden).map(b => b.dataset.t);
  let t = avail[0]; try { const saved = localStorage.getItem("tab"); if (avail.includes(saved)) t = saved; } catch (e) {} show(t); });
setInterval(refresh, 10000);
// the installer rewrote the board while this page was open: its code here is old until it is reloaded
setInterval(() => get("/api/whoami").then(j => {
  if (j.ok && j.data.version && j.data.version !== PAGE_VERSION && !$("#newver")) {
    const d = document.createElement("div"); d.id = "newver"; d.className = "card";
    d.style.cssText = "margin:12px auto;max-width:1160px;border-left:4px solid var(--warn)";
    d.innerHTML = 'The status board was updated to v' + esc(j.data.version) + ' (this page is v' + esc(PAGE_VERSION) + '). <button class="act" onclick="location.reload()">Reload</button>';
    document.querySelector("main").prepend(d);
  } }), 60000);
</script>
</body>
</html>
STATUSBOARD_INDEX_HTML
}

write_statusboard_app() {
    svc_enabled statusboard || return 0
    local d="$FOLDER_FOR_DATA/statusboard/app" tmp chg=0 f
    [[ -d "$d" ]] || return 0
    (( DRY_RUN )) && { log_info "[dry-run] would write the status board app to $d"; return 0; }
    for f in app.py index.html; do
        tmp=$(mktemp)
        if [[ $f == app.py ]]; then render_statusboard_app >"$tmp"; else render_statusboard_html | sed "s/__MS_VERSION__/$SCRIPT_VERSION/" >"$tmp"; fi
        if ! cmp -s "$tmp" "$d/$f"; then install -m 644 -o root -g root "$tmp" "$d/$f"; chg=1; fi
        rm -f "$tmp"
    done
    # the board runs as root with every capability dropped (no CAP_DAC_OVERRIDE): it can write only into a root-owned
    # folder. A folder owned by the service account (e.g. after a recursive chown of the data folder) blocks every request.
    install -d -m 700 -o root -g root "$FOLDER_FOR_DATA/statusboard/requests" 2>/dev/null || true
    run chown root:root "$FOLDER_FOR_DATA/statusboard/requests" 2>/dev/null || true
    run chmod 700 "$FOLDER_FOR_DATA/statusboard/requests" 2>/dev/null || true
    if (( chg )); then
        log_ok "Status board app written ($d)"
        docker ps -q --filter 'name=^statusboard$' 2>/dev/null | grep -q . && docker restart statusboard >/dev/null 2>&1 || true
    fi
    return 0
}

# crowdsec_tidy_check -- after start: drop the "traefik@<ip>" bouncer rows that older status boards created by reading
#   decisions with Traefik's key (the board has its own key now), and check that a Traefik log line gets parsed
crowdsec_tidy_check() {
    local tip n=0 b out
    tip=$(traefik_fixed_ip 2>/dev/null || true)
    while IFS= read -r b; do
        [[ "$b" == "traefik@$tip" ]] && continue
        docker exec crowdsec cscli bouncers delete "$b" >/dev/null 2>&1 && n=$((n + 1))
    done < <(docker exec crowdsec cscli bouncers list -o json 2>/dev/null | grep -oE '"name": *"traefik@[0-9a-f.:]+"' | sed -E 's/.*"(traefik@[^"]+)"/\1/' || true)
    (( n )) && log_ok "CrowdSec: removed $n stale bouncer entries (old status board containers using Traefik's key)"
    out=$(docker exec crowdsec sh -c 'f=/logs/traefik/access.log; [ -s "$f" ] || exit 3
          tail -n 1 "$f" >/tmp/.ms-line; cscli explain -f /tmp/.ms-line --type traefik 2>&1; rm -f /tmp/.ms-line' 2>/dev/null) || true
    if [[ -z "$out" ]]; then
        log_info "CrowdSec: no Traefik log line to check yet"
    elif grep -q 'parser failure' <<<"$out"; then
        log_warn "CrowdSec cannot parse Traefik's log lines, so it detects nothing on this server (the community blocklist still works)."
        log_warn "  Check: sudo docker exec crowdsec cscli explain --log \"\$(sudo tail -n 1 $FOLDER_FOR_DATA/logs/traefik/access.log)\" --type traefik"
    else
        log_ok "CrowdSec parses Traefik's log (checked with the latest line)"
    fi
}

# statusboard_wire -- after start: CrowdSec machine login for the board, Tailscale's own web interface
statusboard_wire() {
    svc_enabled statusboard || return 0
    (( DRY_RUN )) && return 0
    if svc_enabled crowdsec && docker ps -q --filter 'name=^crowdsec$' | grep -q . && secret_is_set CROWDSEC_STATUSBOARD_PASSWORD; then
        # password via the environment of docker exec, not this host's command line; credentials file thrown away
        if SBPW=${SECRETS[CROWDSEC_STATUSBOARD_PASSWORD]} docker exec -e SBPW crowdsec sh -c \
              'cscli machines add statusboard --password "$SBPW" --force -f /tmp/.sb-creds.yaml >/dev/null 2>&1; rc=$?; rm -f /tmp/.sb-creds.yaml; exit $rc'; then
            log_ok "CrowdSec: status board machine login registered"
        else
            log_warn "CrowdSec: could not register the status board login (is CrowdSec healthy?); the CrowdSec tab shows no alerts until the next Apply."
        fi
    fi
    if svc_enabled crowdsec && docker ps -q --filter 'name=^crowdsec$' | grep -q .; then crowdsec_tidy_check; fi
    if svc_enabled tailscale && docker ps -q --filter 'name=^tailscale$' | grep -q .; then
        if docker exec tailscale tailscale set --webclient >/dev/null 2>&1; then
            log_ok "Tailscale: device web interface enabled (port 5252 on the tailnet)"
        else
            log_info "Tailscale web interface not enabled yet (Tailscale not logged in?); Apply again later."
        fi
    fi
    log_info "Status board: https://$(svc_host statusboard) (changes) or http://$(eff_local_ip):$(env_get "$FOLDER_FOR_YAML/.env" WEBUI_PORT_STATUSBOARD 2>/dev/null || echo 13380) (read-only)"
    return 0
}

# requests_units -- path unit that runs --process-requests when the board drops a request file
requests_units() {
    local ud=${MS_UNIT_DIR:-/etc/systemd/system} name="mediastack-requests" dir="$FOLDER_FOR_DATA/statusboard/requests" svc pathu chg=0
    command -v systemctl >/dev/null 2>&1 || return 0
    if ! svc_enabled statusboard; then
        if [[ -f "$ud/$name.path" ]]; then
            run systemctl disable --now "$name.path" 2>/dev/null || true
            run rm -f "$ud/$name.path" "$ud/$name.service"; run systemctl daemon-reload 2>/dev/null || true
            log_ok "Removed $name.path"
        fi
        return 0
    fi
    svc="[Unit]
Description=mediastack-installer: apply change requests from the status board

[Service]
Type=oneshot
ExecStart=$MS_INSTALL_BIN --process-requests --yes"
    pathu="[Unit]
Description=mediastack-installer: watch for status board change requests

[Path]
PathExistsGlob=$dir/*.req

[Install]
WantedBy=multi-user.target"
    if [[ "$(cat "$ud/$name.service" 2>/dev/null)" != "$svc" ]]; then printf '%s\n' "$svc" | write_file "$ud/$name.service" 644 root:root; chg=1; fi
    if [[ "$(cat "$ud/$name.path" 2>/dev/null)" != "$pathu" ]]; then printf '%s\n' "$pathu" | write_file "$ud/$name.path" 644 root:root; chg=1; fi
    if (( chg )); then
        run systemctl daemon-reload; run systemctl enable "$name.path"; run systemctl restart "$name.path"
        log_ok "Change-request watcher: $name.path"
    elif ! systemctl is-active --quiet "$name.path" 2>/dev/null; then
        run systemctl enable --now "$name.path"
    fi
    return 0
}

# req_result FILE STATUS MESSAGE ACTION
req_result() {
    local msg=${3//$'\n'/ }; msg=${msg//[^[:print:]]/}
    printf 'ACTION=%s\nSTATUS=%s\nMESSAGE=%s\nFINISHED=%s\n' "$4" "$2" "${msg:0:300}" "$(date '+%F %T')" >"$1"
}

# process_requests -- apply status board change requests (strictly validated; whitelisted actions only)
process_requests() {
    require_config; resolve_runtime; load_secrets
    local dir="$FOLDER_FOR_DATA/statusboard/requests" f id base line k v action rc msg
    [[ -d "$dir" ]] || return 0
    local -A kv
    for f in "$dir"/*.req; do      # every *.req: the path unit fires while any exists, so none may be left behind
        [[ -f "$f" || -L "$f" ]] || continue
        [[ -L "$f" ]] && { rm -f "$f"; continue; }
        base=$(basename "$f" .req); id=$base
        if [[ ! "$id" =~ ^req-[0-9a-z-]{1,40}$ ]] || (( $(stat -c %s "$f") > 4096 )); then rm -f "$f"; continue; fi
        mv -f "$f" "$dir/$id.run"
        kv=(); action=""
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" =~ ^([A-Z_]{1,40})=(.{0,4000})$ ]] || continue
            kv[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
        done <"$dir/$id.run"
        action=${kv[ACTION]:-}
        _log_file INFO "request $id: action=$action"
        rc=0
        case "$action" in
            vpn_filters)
                if [[ "${CFG[VPN_SERVICE_PROVIDER]}" == custom ]]; then
                    req_result "$dir/$id.res" error "Provider 'custom' has no server filters." "$action"; rm -f "$dir/$id.run"; continue
                fi
                for k in SERVER_COUNTRIES SERVER_CITIES SERVER_HOSTNAMES SERVER_REGIONS; do
                    [[ -n "${kv[$k]+x}" ]] || continue
                    v=${kv[$k]}
                    if ! validate_key "$k" "$v"; then
                        req_result "$dir/$id.res" error "$k '$v' is not a list of names." "$action"; rm -f "$dir/$id.run"; continue 2
                    fi
                    CFG[$k]=$v
                done
                save_config
                ( stack_apply nopull ) >>"$LOG_FILE" 2>&1 || rc=$?
                if (( rc == 0 )); then req_result "$dir/$id.res" ok "Server selection applied (countries: ${CFG[SERVER_COUNTRIES]:-any}); Gluetun recreated." "$action"
                else req_result "$dir/$id.res" error "Apply failed (rc=$rc); see $LOG_FILE on the host." "$action"; fi ;;
            ddns_entry)
                # one record added / edited / removed on the board: REQ = base64 JSON {op, id, provider, fields}
                if [[ "${CFG[DDNS_PROVIDER]}" != records ]]; then
                    req_result "$dir/$id.res" error "DDNS records are edited here only with DDNS_PROVIDER=records (Settings -> E)." "$action"; rm -f "$dir/$id.run"; continue
                fi
                v=$(printf '%s' "${kv[REQ]:-}" | base64 -d 2>/dev/null || true)
                if [[ "$v" != \{* ]] || ! ddns_apply_request "$v"; then
                    req_result "$dir/$id.res" error "Not saved: ${DDNS_MSG:-not a valid request}" "$action"; rm -f "$dir/$id.run"; continue
                fi
                msg=saved; [[ "$v" =~ \"op\"[[:space:]]*:[[:space:]]*\"remove\" ]] && msg=removed
                ddns_publish_board
                req_result "$dir/$id.res" ok "DDNS record $msg. Not in use yet: Apply changes when you are done ($(ddns_pending_count) waiting)." "$action" ;;
            ddns_apply)
                if ddns_apply >>"$LOG_FILE" 2>&1; then req_result "$dir/$id.res" ok "DDNS-Updater recreated with $(ddns_record_count) record(s); nothing else restarted." "$action"
                else req_result "$dir/$id.res" error "DDNS-Updater was not updated: ${DDNS_MSG:-see $LOG_FILE on the host}." "$action"; fi ;;
            ddns_catalog)
                if ddns_catalog_refresh quiet >>"$LOG_FILE" 2>&1; then req_result "$dir/$id.res" ok "Provider list updated: $(ddns_catalog_info)." "$action"
                else req_result "$dir/$id.res" error "Could not download the provider list (no internet, or GitHub's API limit)." "$action"; fi ;;
            vpn_endpoint)
                if [[ "${CFG[VPN_SERVICE_PROVIDER]}" != custom || "${CFG[VPN_TYPE]}" != wireguard ]]; then
                    req_result "$dir/$id.res" error "The server endpoint is set only for provider custom with WireGuard." "$action"; rm -f "$dir/$id.run"; continue
                fi
                if ! valid_ipv4 "${kv[VPN_ENDPOINT_IP]:-}" || ! v_port "${kv[VPN_ENDPOINT_PORT]:-}" || ! v_wgpub "${kv[WIREGUARD_PUBLIC_KEY]:-}"; then
                    req_result "$dir/$id.res" error "Need a server IPv4 address, a port (1-65535) and a WireGuard public key." "$action"; rm -f "$dir/$id.run"; continue
                fi
                CFG[VPN_ENDPOINT_IP]=${kv[VPN_ENDPOINT_IP]}; CFG[VPN_ENDPOINT_PORT]=${kv[VPN_ENDPOINT_PORT]}
                CFG[WIREGUARD_PUBLIC_KEY]=${kv[WIREGUARD_PUBLIC_KEY]}
                save_config
                ( stack_apply nopull ) >>"$LOG_FILE" 2>&1 || rc=$?
                if (( rc == 0 )); then req_result "$dir/$id.res" ok "Server ${CFG[VPN_ENDPOINT_IP]}:${CFG[VPN_ENDPOINT_PORT]} applied; Gluetun recreated." "$action"
                else req_result "$dir/$id.res" error "Apply failed (rc=$rc); see $LOG_FILE on the host." "$action"; fi ;;
            vpn_portforward)
                v=${kv[VPN_PORT_FORWARDING]:-}
                if ! v_onoff "$v" || ! vpn_pf_capable; then
                    req_result "$dir/$id.res" error "Port forwarding is not available for provider ${CFG[VPN_SERVICE_PROVIDER]}." "$action"; rm -f "$dir/$id.run"; continue
                fi
                if [[ "$v" == on && "${CFG[VPN_SERVICE_PROVIDER]}" == custom && -z "${CFG[VPN_PORT_FORWARDING_PROVIDER]:-}" ]]; then
                    req_result "$dir/$id.res" error "Provider custom: set whose port forwarding to use in the installer (Settings -> 8) first." "$action"; rm -f "$dir/$id.run"; continue
                fi
                CFG[VPN_PORT_FORWARDING]=$v; save_config
                ( stack_apply nopull ) >>"$LOG_FILE" 2>&1 || rc=$?
                if (( rc == 0 )); then req_result "$dir/$id.res" ok "Port forwarding $v; Gluetun recreated." "$action"
                else req_result "$dir/$id.res" error "Apply failed (rc=$rc); see $LOG_FILE on the host." "$action"; fi ;;
            pf_resync)
                if pf_qbt_resync >>"$LOG_FILE" 2>&1; then req_result "$dir/$id.res" ok "qBittorrent is being set to Gluetun's forwarded port; the card shows the result." "$action"
                else req_result "$dir/$id.res" error "Nothing to send: port forwarding or the qBittorrent hook is off, or Gluetun has no port yet." "$action"; fi ;;
            vpn_update_servers)
                ( vpn_update_servers ) >>"$LOG_FILE" 2>&1 || rc=$?
                k=$(sed -n 's/^result=//p' "$FOLDER_FOR_DATA/gluetun/mediastack-servers-update.status" 2>/dev/null || true)
                v=$(sed -n 's/^detail=//p' "$FOLDER_FOR_DATA/gluetun/mediastack-servers-update.status" 2>/dev/null || true)
                if (( rc == 0 )) && [[ "$k" == ok ]]; then req_result "$dir/$id.res" ok "Server list updated: $v" "$action"
                elif (( rc == 0 )) && [[ "$k" == partial ]]; then req_result "$dir/$id.res" error "Partly done: $v" "$action"
                else req_result "$dir/$id.res" error "Server-list update failed: ${v:-see $LOG_FILE on the host}" "$action"; fi ;;
            gluetun_recreate)
                { compose_run up -d --force-recreate gluetun && compose_run up -d --remove-orphans; } >>"$LOG_FILE" 2>&1 || rc=$?
                if (( rc == 0 )); then req_result "$dir/$id.res" ok "Gluetun and the apps behind it were recreated." "$action"
                else req_result "$dir/$id.res" error "Recreate failed (rc=$rc); see $LOG_FILE on the host." "$action"; fi ;;
            *)  req_result "$dir/$id.res" error "Unknown request." "$action" ;;
        esac
        rm -f "$dir/$id.run"
    done
    # keep the newest 20 results
    ls -1t "$dir"/req-*.res 2>/dev/null | tail -n +21 | while IFS= read -r f; do rm -f -- "$f"; done
    return 0
}

# -----------------------------------------------------------------------------
# DDNS-UPDATER (qmcgaw/ddns-updater)
#   records: any provider DDNS-Updater supports. The provider catalogue (fields, required, descriptions) is built from
#            DDNS-Updater's own docs, downloaded for the version in use; records in $MS_CONF_DIR/ddns-records.json
#            (no secrets), secrets in the vault as DDNS_<ID>_<FIELD>. Apply renders DDNS-Updater's CONFIG with the
#            secrets as ${MS_DDNS_<ID>_<FIELD>} references that compose fills in from the vault.
#   custom : your own config.json copied to <data>/ddns-updater/config.json
#   (cloudflare: the older single-provider mode; converted to records on the next Apply or Settings -> E)
# -----------------------------------------------------------------------------
DDNS_RECORDS_FILE="$MS_CONF_DIR/ddns-records.json"
ddns_catalog_file() { printf '%s/ddns-catalog.json' "$MS_STATE_DIR"; }
DDNS_CONFIG_RENDERED=""

# json_str VALUE -> a JSON string literal (no control characters expected)
json_str() { local v=$1; v=${v//\\/\\\\}; v=${v//\"/\\\"}; v=${v//$'\t'/\\t}; printf '"%s"' "$v"; }

# ddns_tool CMD [ARGS] -- the embedded Python tool: host python3 when present, else a throwaway python container
ddns_tool() {
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))' 2>/dev/null; then
        python3 -c "$DDNS_TOOL_PY" "$@"
    else
        docker_up || { echo "Docker is not running (needed to run the DDNS tool)" >&2; return 1; }
        py_oneoff -- "$DDNS_TOOL_PY" "$@"
    fi
}

ddns_records_json() { [[ -s "$DDNS_RECORDS_FILE" ]] && cat "$DDNS_RECORDS_FILE" || echo "[]"; }
ddns_record_count() { ddns_records_json | { grep -o '"provider"' || true; } | wc -l; }
ddns_save_records() {   # ddns_save_records JSON
    (( DRY_RUN )) && return 0
    install -d -m 700 "$MS_CONF_DIR"
    printf '%s\n' "$1" >"$DDNS_RECORDS_FILE.tmp" && chmod 600 "$DDNS_RECORDS_FILE.tmp" && mv -f "$DDNS_RECORDS_FILE.tmp" "$DDNS_RECORDS_FILE"
    ddns_publish_board
}
# the board reads the catalogue and the records (no secrets) from its app folder
ddns_publish_board() {
    local d="$FOLDER_FOR_DATA/statusboard/app" n
    [[ -n "${FOLDER_FOR_DATA:-}" && -d "$d" ]] && ! (( DRY_RUN )) || return 0
    [[ -s "$(ddns_catalog_file)" ]] && install -m 644 "$(ddns_catalog_file)" "$d/ddns-catalog.json"
    ddns_records_json >"$d/ddns-records.json"; chmod 644 "$d/ddns-records.json"
    n=$(ddns_pending_count)
    printf '{"pending": %s, "applied_at": %s}\n' "$n" "$(json_str "$( [[ -f "$(ddns_applied_file)" ]] && date -r "$(ddns_applied_file)" '+%F %T' 2>/dev/null || true)")" >"$d/ddns-state.json"
    chmod 644 "$d/ddns-state.json"
}
# what DDNS-Updater runs with: a copy of the records (and the secret names' fingerprint) at the last apply
ddns_applied_file() { printf '%s/ddns-applied.json' "$MS_STATE_DIR"; }
ddns_fingerprint() {   # line 1: the records; line 2: {"<id>": hash of that record's secret values} (a new token is a change)
    local id k h m=""
    while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        h=""; for k in $(printf '%s\n' "${!SECRETS[@]}" | { grep -E "^DDNS_${id^^}_" || true; } | sort); do h+="$k=${SECRETS[$k]}"$'\n'; done
        m+="${m:+,}\"$id\":\"$(printf '%s' "$h" | sha256sum | cut -c1-16)\""
    done < <(ddns_tool_input | ddns_tool table | cut -d$'\x1f' -f1)
    printf '%s\n{%s}\n' "$(ddns_records_json)" "$m"
}
ddns_mark_applied() {
    (( DRY_RUN )) && return 0
    install -d -m 755 "$MS_STATE_DIR"
    local f; f=$(ddns_applied_file)
    ddns_fingerprint >"$f.tmp" && chmod 600 "$f.tmp" && mv -f "$f.tmp" "$f"
    ddns_publish_board
}
# ddns_pending_count -> how many records differ from what DDNS-Updater runs with (0 when nothing is waiting)
ddns_pending_count() {
    [[ "${CFG[DDNS_PROVIDER]:-none}" == records ]] || { echo 0; return 0; }
    # never applied with this version: every record counts as waiting (Apply is harmless)
    [[ -f "$(ddns_applied_file)" ]] || { ddns_record_count; return 0; }
    local f; f=$(ddns_fingerprint)
    printf '{"entries":%s,"secrets":%s,"old":%s,"old_secrets":%s}' "$(head -n 1 <<<"$f")" "$(sed -n 2p <<<"$f")" \
        "$(head -n 1 "$(ddns_applied_file)")" "$(sed -n 2p "$(ddns_applied_file)" | grep . || echo '{}')" | ddns_tool diff 2>/dev/null || echo 1
}

# ddns_apply -- DDNS records changed: rewrite DDNS-Updater's CONFIG in the managed override and recreate only that
#   container (no full Apply: nothing else is pulled, restarted or re-synced). rc 1 with the reason in DDNS_MSG.
ddns_apply() {
    DDNS_MSG=""
    require_config; resolve_runtime; load_secrets
    if [[ "${CFG[DDNS_PROVIDER]}" != records ]] || ! svc_enabled ddns-updater; then
        DDNS_MSG="DDNS-Updater is not on in this setup; run Save + apply"; return 1
    fi
    (( DRY_RUN )) && { log_info "[dry-run] would update DDNS-Updater's records and recreate it"; return 0; }
    docker_up || { DDNS_MSG="Docker is not running"; return 1; }
    ddns_render
    [[ -n "$DDNS_CONFIG_RENDERED" ]] || log_warn "DDNS: no records to send; DDNS-Updater starts with none."
    write_override
    ddns_publish_board
    compose_run config --quiet >/dev/null 2>&1 || { DDNS_MSG="docker compose config failed (run Apply for details)"; return 1; }
    if ! compose_run up -d --no-deps ddns-updater >>"${LOG_FILE:-/dev/null}" 2>&1; then
        DDNS_MSG="DDNS-Updater could not be started (Settings -> E -> L shows its log)"; return 1
    fi
    ddns_mark_applied
    log_ok "DDNS-Updater updated with $(ddns_record_count) record(s); no other container was touched"
}

# ddns_catalog_refresh [quiet] -- download DDNS-Updater's provider docs and build the catalogue
ddns_catalog_refresh() {
    local out tmp n
    (( DRY_RUN )) && return 0
    [[ "${1:-}" == quiet ]] || log_info "Downloading DDNS-Updater's provider list and settings (github.com/qdm12/ddns-updater docs)..."
    tmp=$(mktemp)
    if ! ddns_tool catalog latest >"$tmp" 2>/dev/null || ! grep -q '"providers"' "$tmp"; then
        rm -f "$tmp"; log_warn "DDNS: could not download the provider list (no internet, or GitHub's API limit); the stored one is kept."
        return 1
    fi
    install -d -m 755 "$MS_STATE_DIR"; mv -f "$tmp" "$(ddns_catalog_file)"; chmod 644 "$(ddns_catalog_file)"
    n=$({ grep -o '"title"' "$(ddns_catalog_file)" || true; } | wc -l)
    out=$(sed -n 's/^{"version": *"\([^"]*\)".*/\1/p' "$(ddns_catalog_file)")
    log_ok "DDNS: provider list updated ($n providers, DDNS-Updater ${out:-?})"
    ddns_publish_board
}
DDNS_CATALOG_SCHEMA=2   # = CATALOG_SCHEMA in the tool
ddns_catalog_ensure() {   # missing, or made by an older parser: download again
    grep -q "\"schema\": ${DDNS_CATALOG_SCHEMA}[,}]" "$(ddns_catalog_file)" 2>/dev/null || ddns_catalog_refresh
}
ddns_catalog_info() {
    local f; f=$(ddns_catalog_file)
    [[ -s "$f" ]] || { echo "not downloaded yet"; return 0; }
    printf '%s providers, DDNS-Updater %s, downloaded %s' "$({ grep -o '"title"' "$f" || true; } | wc -l)" \
        "$(sed -n 's/^{"version": *"\([^"]*\)".*/\1/p' "$f")" "$(date -r "$f" '+%F' 2>/dev/null)"
}
ddns_tool_input() { printf '{"catalog":%s,"entries":%s%s}' "$(cat "$(ddns_catalog_file)" 2>/dev/null || echo '{"providers":{}}')" "$(ddns_records_json)" "${1:+,\"request\":$1}"; }

# ddns_apply_request JSON -- add/edit/remove one record through the tool; stores records + secrets; rc 1 on error
#   with the reason in DDNS_MSG. Call it directly, never inside $(...): the vault changes must reach this shell.
DDNS_MSG=""
ddns_apply_request() {
    local out first line k v rc=0
    DDNS_MSG=""
    out=$(ddns_tool_input "$1" | ddns_tool request 2>&1) || rc=$?
    first=${out%%$'\n'*}
    if (( rc )) || [[ "$first" == ERROR* || "$first" != \[* ]]; then DDNS_MSG=${first#ERROR$'\t'}; return 1; fi
    while IFS=$'\t' read -r line k v; do
        case "$line" in
            SECRET) SECRETS[$k]=$(printf '%s' "$v" | base64 -d) ;;
            DROP)   for v in "${!SECRETS[@]}"; do if [[ "$v" == DDNS_"${k^^}"_* ]]; then unset "SECRETS[$v]"; fi; done ;;
            UNSET)  [[ "$k" =~ ^DDNS_E[0-9A-F]+_[A-Z0-9_]+$ ]] && unset "SECRETS[$k]" ;;
            COPY)   [[ "$k" =~ ^DDNS_E[0-9A-F]+_[A-Z0-9_]+$ && "$v" =~ ^DDNS_E[0-9A-F]+_[A-Z0-9_]+$ && -n "${SECRETS[$v]:-}" ]] && SECRETS[$k]=${SECRETS[$v]} ;;
        esac
    done < <(tail -n +2 <<<"$out")
    save_secrets >/dev/null
    ddns_save_records "$first"
}

# older Cloudflare-only settings -> records (one per name); the token is copied into each record's vault entry
ddns_migrate_legacy() {
    [[ "${CFG[DDNS_PROVIDER]:-none}" == cloudflare ]] || return 0
    local x id ents="" prox=false n=0
    [[ "${CFG[DDNS_PROXIED]:-no}" == yes ]] && prox=true
    for x in ${CFG[DDNS_RECORDS]//,/ }; do
        id="e$(head -c 3 /dev/urandom | od -An -tx1 | tr -d ' \n')"
        ents+="${ents:+,}{\"id\":\"$id\",\"provider\":\"cloudflare\",\"fields\":{\"zone_identifier\":$(json_str "${CFG[DDNS_CF_ZONE_ID]:-}"),\"domain\":$(json_str "$x"),\"ttl\":$(json_str "${CFG[DDNS_TTL]:-1}"),\"proxied\":\"$prox\",\"ip_version\":$(json_str "${CFG[DDNS_IP_VERSION]:-ipv4}")},\"secret_fields\":[\"token\"]}"
        secret_is_set CLOUDFLARE_DNS_API_TOKEN && SECRETS["DDNS_${id^^}_TOKEN"]=${SECRETS[CLOUDFLARE_DNS_API_TOKEN]}
        n=$((n + 1))
    done
    (( DRY_RUN )) && return 0
    save_secrets >/dev/null
    ddns_save_records "[$ents]"
    CFG[DDNS_PROVIDER]=records; save_config
    log_ok "DDNS: $n Cloudflare record(s) moved to the record editor (Settings -> E)"
}

# ddns_render -- DDNS-Updater's CONFIG for the managed override (DDNS_CONFIG_RENDERED; blank when there is nothing)
ddns_render() {
    DDNS_CONFIG_RENDERED=""
    [[ "${CFG[DDNS_PROVIDER]:-none}" == records ]] && svc_enabled ddns-updater || return 0
    (( $(ddns_record_count) > 0 )) || return 0
    ddns_catalog_ensure || true
    # keep the provider list current: Apply re-downloads it once it is a week old (a failed download keeps the old one)
    [[ -n "$(find "$(ddns_catalog_file)" -mtime +6 2>/dev/null)" ]] && { ddns_catalog_refresh quiet || true; }
    DDNS_CONFIG_RENDERED=$(ddns_tool_input | ddns_tool render 2>/dev/null) || DDNS_CONFIG_RENDERED=""
    [[ "$DDNS_CONFIG_RENDERED" == '{"settings":'* ]] || { log_warn "DDNS: could not build DDNS-Updater's settings (see Settings -> E)."; DDNS_CONFIG_RENDERED=""; }
}
# for the YAML line: compose interpolates $, so non-secret $ become $$; the secret references stay ${...}
ddns_config_yaml_value() {
    local v=${DDNS_CONFIG_RENDERED//\'/\'\'}
    v=${v//\$/\$\$}; v=${v//\$\$\{MS_DDNS_/\$\{MS_DDNS_}
    printf '%s' "$v"
}
# compose fills the secrets in: exported JSON-escaped (they land inside the CONFIG JSON string)
ddns_export_secrets() {
    local k v
    for k in "${!SECRETS[@]}"; do
        [[ "$k" =~ ^DDNS_E[0-9A-F]+_[A-Z0-9_]+$ ]] || continue
        v=${SECRETS[$k]}; v=${v//\\/\\\\}; v=${v//\"/\\\"}
        export "MS_$k=$v"
    done
}

ddns_ui_url() {
    svc_enabled ddns-updater 2>/dev/null || return 0
    if svc_enabled traefik 2>/dev/null; then printf 'https://%s' "$(svc_host ddns-updater)"
    else printf 'http://%s:%s' "$(eff_local_ip)" "$(env_get "$FOLDER_FOR_YAML/.env" WEBUI_PORT_DDNS_UPDATER 2>/dev/null || echo 8310)"; fi
}
write_ddns_custom_config() {
    [[ "${CFG[DDNS_PROVIDER]}" == custom ]] && svc_enabled ddns-updater || return 0
    local f=${CFG[DDNS_CONFIG_FILE]} d="$FOLDER_FOR_DATA/ddns-updater"
    [[ -f "$f" ]] || { log_warn "DDNS: DDNS_CONFIG_FILE '$f' not found; DDNS-Updater has no records."; return 0; }
    [[ -d "$d" ]] || return 0
    put_file "$f" "$d/config.json" 600
    log_ok "DDNS: your config.json placed for DDNS-Updater"
}
ddns_problems() {
    svc_enabled ddns-updater || return 0
    case "${CFG[DDNS_PROVIDER]}" in
        records)
            (( $(ddns_record_count) > 0 )) || { echo "no records yet (Settings -> E, or the status board's DDNS tab)"; return 0; }
            [[ -s "$(ddns_catalog_file)" ]] || { echo "provider list not downloaded yet (Settings -> E -> P)"; return 0; }
            ddns_tool_input | ddns_tool check 2>/dev/null || true ;;
        custom) [[ -f "${CFG[DDNS_CONFIG_FILE]}" ]] || echo "DDNS_CONFIG_FILE is not set or missing" ;;
    esac
    return 0
}

# ---- Settings -> E: the record editor
# ddns_providers -> "name<TAB>title" for every provider in the catalogue
ddns_providers() { ddns_tool_input | ddns_tool list 2>/dev/null; }

ddns_pick_provider() {   # ddns_pick_provider VAR
    local __v=$1 i=0 n t pick; local -a names=()
    while IFS=$'\x1f' read -r n t; do [[ -n "$n" ]] && names+=("$n"); done < <(ddns_providers)
    (( ${#names[@]} )) || { log_warn "The provider list is empty: refresh it (P)."; return 1; }
    echo
    for i in "${!names[@]}"; do printf '  %3d) %-16s' $((i + 1)) "${names[$i]}"; (( (i + 1) % 5 == 0 )) && echo; done; echo
    while :; do
        read -rp "  Provider (number or name, Enter = back): " pick || pick=""
        [[ -n "$pick" ]] || return 1
        if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#names[@]} )); then printf -v "$__v" '%s' "${names[$((pick - 1))]}"; return 0; fi
        for n in "${names[@]}"; do [[ "$n" == "$pick" ]] && { printf -v "$__v" '%s' "$n"; return 0; }; done
        log_warn "No provider '$pick'."
    done
}

# ddns_edit_record PROVIDER [ID] -- prompts every field (from the catalogue) and applies the change
ddns_edit_record() {   # ddns_edit_record PROVIDER [ID] [CLONE_FROM_ID]
    local prov=$1 id=${2:-} src=${3:-} name req group secret type ex desc cur v fields="" msg op=add xreq=""
    [[ -n "$id" ]] && op=edit
    [[ -n "$src" ]] && { op=add; id=""; xreq=",\"copy_from\":$(json_str "$src")"; }
    while IFS=$'\x1f' read -r -u 3 name req group secret type ex desc cur; do
        [[ -n "$name" ]] || continue
        local tag="optional"; [[ "$req" == 1 ]] && tag="required"; [[ -n "$group" ]] && tag="one of: ${group#alt:}"
        printf '\n  %s%s%s (%s%s)\n' "$B" "$name" "$NC" "$tag" "$([[ "$secret" == 1 ]] && echo ", secret, stored in the vault")"
        [[ -n "$desc" ]] && printf '  %s\n' "$desc" | fold -s -w 110 | sed '2,$s/^/  /'
        if [[ "$secret" == 1 ]]; then
            if [[ "$cur" == SET && -n "$src" ]]; then log_info "Copied from the original record; press Enter to keep it."
            elif [[ "$cur" == SET ]]; then log_info "A value is stored; press Enter to keep it."; fi
            ask_secret v "$name"
        else
            [[ "$name" == ip_version ]] && log_info "ipv4, ipv6 or 'ipv4 or ipv6'"
            [[ "$type" == bool ]] && log_info "true or false"
            ask v "$name${ex:+ (e.g. $ex)}" "$cur"
        fi
        [[ "$secret" == 1 && -z "$v" ]] && continue
        fields+="${fields:+,}$(json_str "$name"):$(json_str "$v")"
    done 3< <(ddns_tool_input | ddns_tool fields "$prov" "${src:-$id}")
    if ddns_apply_request "{\"op\":\"$op\",\"id\":$(json_str "$id"),\"provider\":$(json_str "$prov"),\"fields\":{$fields}$xreq}"; then
        log_ok "DDNS record saved ($prov)"
    else
        log_warn "Not saved: $DDNS_MSG"
    fi
}

# ddns_edit_json PROVIDER [ID] -- the record as JSON in an editor (the provider's sample for a new one); secrets
#   show as "<stored>" (keep). The file lives in /dev/shm (RAM, mode 600) while open and is removed afterwards.
ddns_edit_json() {   # ddns_edit_json PROVIDER [ID] [CLONE_FROM_ID]
    local prov=$1 id=${2:-} src=${3:-} f dir=/dev/shm ed op=add xreq=""
    [[ -n "$id" ]] && op=edit
    [[ -n "$src" ]] && { op=add; id=""; xreq=",\"copy_from\":$(json_str "$src")"; }
    [[ -d "$dir" && -w "$dir" ]] || dir=${TMPDIR:-/tmp}
    f=$(umask 077; mktemp -p "$dir" ddns-XXXXXX.json)
    if ! ddns_tool_input | ddns_tool sample "$prov" "${src:-$id}" >"$f" 2>/dev/null; then
        rm -f "$f"; log_warn "No sample for $prov (refresh the provider list: P)"; return 1
    fi
    ed=${VISUAL:-${EDITOR:-}}
    if [[ -z "$ed" ]]; then for ed in nano vim vi; do command -v "$ed" >/dev/null && break; done; fi
    [[ -n "$src" ]] && log_info "This is a copy of the record: change the domain (or host). \"<stored>\" secrets are copied from the original."
    log_info "Edit the record, save and close the editor. Secrets: replace the value; \"<stored>\" keeps the stored one;"
    log_info "a field you delete is removed from the record."
    while :; do
        # shellcheck disable=SC2086  # EDITOR may carry options (e.g. "code --wait")
        $ed "$f" </dev/tty >/dev/tty 2>&1 || true
        if ddns_apply_request "{\"op\":\"$op\",\"id\":$(json_str "$id"),\"json_b64\":\"$(base64 -w0 <"$f")\"$xreq}"; then
            log_ok "DDNS record saved ($prov)"; break
        fi
        log_warn "Not saved: $DDNS_MSG"
        confirm "Edit it again?" y || break
    done
    shred -u "$f" 2>/dev/null || rm -f "$f"
    return 0
}

# ddns_edit_choose PROVIDER [ID] -- show the provider's sample config, then edit with the form or as JSON
ddns_edit_choose() {   # ddns_edit_choose PROVIDER [ID] [CLONE_FROM_ID]
    local prov=$1 id=${2:-} src=${3:-} how
    if [[ -z "$src" ]]; then
        printf '\n  %s example (from DDNS-Updater'"'"'s docs):\n' "$prov"
        ddns_tool_input | ddns_tool sample "$prov" 2>/dev/null | sed 's/^/    /' || true
    else
        log_info "Clone: the new record starts as a copy (secrets included); change the domain or host."
    fi
    read -rp "  F) Fill in a form (one field at a time)   J) Edit as JSON   Enter = form: " how || how=""
    case "${how,,}" in
        j) ddns_edit_json "$prov" "$id" "$src" ;;
        *) ddns_edit_record "$prov" "$id" "$src" ;;
    esac
}

# ddns_live -- DDNS-Updater's own page (published port on this host), one line per record: domain US status US state
ddns_live() {
    local port; port=$(env_get "$FOLDER_FOR_YAML/.env" WEBUI_PORT_DDNS_UPDATER 2>/dev/null) || port=""
    [[ "$port" =~ ^[0-9]+$ ]] || return 0
    docker ps -q --filter 'name=^ddns-updater$' --filter status=running 2>/dev/null | grep -q . || return 0
    ddns_tool live "http://127.0.0.1:$port" 2>/dev/null | grep -v '^ERROR' || true
}
ddns_list_records() {   # numbered table with DDNS-Updater's live status
    local i=0 id prov dom ipv st live="" c
    [[ -n "${FOLDER_FOR_YAML:-}" ]] && live=$(ddns_live)
    printf '\n   %3s  %-14s %-34s %-12s %s\n' "#" "Provider" "Domain" "IP version" "DDNS-Updater status"
    while IFS=$'\x1f' read -r id prov dom ipv _; do
        [[ -n "$id" ]] || continue
        i=$((i + 1))
        st=$(awk -F'\037' -v d="${dom,,}" 'tolower($1) == d {print $2 "\037" $3; exit}' <<<"$live")
        c=""; case "${st##*$'\x1f'}" in bad) c=$R ;; ok) c=$G ;; esac
        st=${st%$'\x1f'*}; [[ -n "$live" ]] || st="(DDNS-Updater not running)"
        printf '   %3d  %-14s %-34s %-12s %s%s%s\n' "$i" "$prov" "$dom" "${ipv:-default}" "$c" "${st:-not on its page yet}" "$NC"
    done < <(ddns_tool_input | ddns_tool table)
    (( i )) || printf '   (no records yet)\n'
}
ddns_show_log() {
    if ! docker ps -aq --filter 'name=^ddns-updater$' 2>/dev/null | grep -q .; then log_warn "There is no ddns-updater container (Save + apply first)."; return 0; fi
    log_info "DDNS-Updater's log (last 60 lines; a failed update shows the provider's answer here):"
    docker logs --tail 60 --timestamps ddns-updater 2>&1 | sed 's/^/    /' || true
}
ddns_record_id() { ddns_tool_input | ddns_tool table | sed -n "${1}p" | cut -d$'\x1f' -f1; }

cfg_ddns() {
    section "Dynamic DNS (DDNS-Updater)"
    log_info "DDNS-Updater keeps public DNS records pointing at your current public IP, for any of the providers it"
    log_info "supports. Its own page is status-only: records are set here or on the status board's DDNS tab."
    [[ "${CFG[DDNS_PROVIDER]}" == cloudflare ]] && { [[ -f "$SECRETS_FILE" ]] && load_secrets || SECRETS_LOADED=1; ddns_migrate_legacy; }
    local m=${CFG[DDNS_PROVIDER]:-none}; [[ "$m" == cloudflare ]] && m=records
    ask_valid "CFG[DDNS_PROVIDER]" "DDNS (none / records = edit records here / custom = your own config.json)" "$m" v_ddnsprov "none, records or custom"
    case "${CFG[DDNS_PROVIDER]}" in
        records)
            [[ -f "$SECRETS_FILE" ]] && load_secrets || SECRETS_LOADED=1
            [[ -n "${FOLDER_FOR_DATA:-}" ]] || resolve_runtime
            ddns_catalog_ensure || true
            local ch n id prov pend
            while :; do
                printf '\n  Provider list: %s\n' "$(ddns_catalog_info)"
                ddns_list_records
                pend=$(ddns_pending_count)
                (( pend )) && printf '   %s%s change(s) not applied yet%s (DDNS-Updater still runs with the previous records)\n' "$Y" "$pend" "$NC"
                printf '\n   A) Add a record   C) Clone   E) Edit   R) Remove   L) DDNS-Updater log   P) Refresh the provider list   Enter = done\n'
                read -rp "  Choice: " ch || ch=""
                case "${ch,,}" in
                    a) ddns_pick_provider prov && ddns_edit_choose "$prov" ;;
                    c) read -rp "  Record number to clone: " n || n=""; id=$([[ "$n" =~ ^[0-9]+$ ]] && ddns_record_id "$n")
                       [[ -n "$id" ]] && ddns_edit_choose "$(ddns_tool_input | ddns_tool table | sed -n "${n}p" | cut -d$'\x1f' -f2)" "" "$id" || log_warn "No record $n" ;;
                    l) ddns_show_log ;;
                    e) read -rp "  Record number: " n || n=""; id=$([[ "$n" =~ ^[0-9]+$ ]] && ddns_record_id "$n")
                       [[ -n "$id" ]] && ddns_edit_choose "$(ddns_tool_input | ddns_tool table | sed -n "${n}p" | cut -d$'\x1f' -f2)" "$id" || log_warn "No record $n" ;;
                    r) read -rp "  Record number: " n || n=""; id=$([[ "$n" =~ ^[0-9]+$ ]] && ddns_record_id "$n")
                       if [[ -n "$id" ]] && confirm "Remove record $n?" n; then
                           if ddns_apply_request "{\"op\":\"remove\",\"id\":$(json_str "$id")}"; then log_ok "Record removed"
                           else log_warn "Not removed: $DDNS_MSG"; fi
                       fi ;;
                    p) ddns_catalog_refresh || true ;;
                    "") break ;;
                esac
            done
            if (( $(ddns_pending_count) )) && docker ps -aq --filter 'name=^ddns-updater$' 2>/dev/null | grep -q . \
                && confirm "Apply the $(ddns_pending_count) DDNS change(s) now (recreates only DDNS-Updater)?" y; then
                save_config
                if ddns_apply; then :; else log_warn "Not applied: $DDNS_MSG"; fi
            fi ;;
        custom)
            ask_valid "CFG[DDNS_CONFIG_FILE]" "Your ddns-updater config.json (path)" "${CFG[DDNS_CONFIG_FILE]}" v_file "an existing file" ;;
    esac
    local l; while IFS= read -r l; do [[ -n "$l" ]] && log_warn "DDNS: $l"; done <<<"$(ddns_problems)"
    if [[ "${CFG[SERVICE_PRESET]}" == custom && "${CFG[DDNS_PROVIDER]}" != none && "$(svc_state ddns-updater)" != on ]]; then
        log_info "Turn on ddns-updater in Settings -> Services (custom preset)."
    fi
    return 0
}
v_ddnsprov() { [[ "$1" =~ ^(none|records|custom|cloudflare)$ ]]; }
v_zoneid()   { [[ "$1" =~ ^[0-9a-f]{32}$ ]]; }
v_ipver()    { [[ "$1" =~ ^(ipv4|ipv6|ipv4\ or\ ipv6)$ ]]; }

# the DDNS tool (Python, stdlib only): see ddns_tool
DDNS_TOOL_PY=$(cat <<'PYDDNS'
"""mediastack-installer DDNS tool (runs in python:3.13-alpine; stdlib only).
  catalog VERSION [DOCS_DIR]  -> provider catalogue JSON from DDNS-Updater's docs (downloaded, or read from DOCS_DIR)
  render                      stdin {"catalog","entries"} -> CONFIG JSON for DDNS-Updater (secrets as ${MS_DDNS_..})
  check                       stdin {"catalog","entries"} -> one problem per line
  request                     stdin {"catalog","entries","request"} -> line 1: entries JSON; then SECRET<TAB>key<TAB>b64,
                              DROP<TAB>id (all secrets of a removed record), UNSET<TAB>key (one secret no longer used),
                              COPY<TAB>newkey<TAB>srckey (clone: the vault copies a secret).
                              request: {op, id, provider, fields} (form) or {op, id, json | json_b64} (one record as JSON);
                              add + copy_from=ID clones: a blank / "<stored>" secret is copied from that record
  live URL                    DDNS-Updater's page -> domain<US>status<US>state(ok|bad|busy) per record
  sample PROV [ID]            stdin {"catalog","entries"} -> the record as editable JSON (a new one: the provider's example
                              from its docs page; an existing one: its values, secrets shown as "<stored>")
  list | table | fields PROV [ID]   stdin {"catalog","entries"} -> lines for the installer menu, fields split by \x1f
"""
import base64, json, os, re, secrets, sys, urllib.request
from html.parser import HTMLParser

REPO = "qdm12/ddns-updater"
SECRET_RE = re.compile(r"(token|password|passwd|secret|credential|(^|_)key$|^key$|apikey|api_key|_key_|^private)", re.I)
SKIP = {"provider"}

def get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "mediastack-installer", "Accept": "application/vnd.github+json"})
    with urllib.request.urlopen(req, timeout=30) as r:
        return r.read().decode("utf-8", "replace")

def clean(text, field=""):
    text = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", text)          # [label](url) -> label
    text = re.sub(r"\s+", " ", text.replace("`", "")).strip()
    text = re.sub(r'^-\s*', "", text)
    if field:                                                      # '"ttl" is the TTL ...' -> 'the TTL ...'
        text = re.sub(r'^"%s"\s*(is\s+|:\s*)?' % re.escape(field), "", text)
    if len(text) > 400:
        text = text[:400].rsplit(" ", 1)[0] + " …"
    return text[:1].upper() + text[1:] if text else text

def section(md, title):
    m = re.search(r"^###\s+" + title + r"[^\n]*\n(.*?)(?=^##|\Z)", md, re.S | re.M | re.I)
    return m.group(1) if m else ""

def parse_doc(name, md):
    title = (re.search(r"^#\s+(.+)$", md, re.M) or [None, name])[1].strip()
    example = {}
    m = re.search(r"```json\s*\n(.*?)```", md, re.S)
    if m:
        try:
            s = json.loads(m.group(1)).get("settings") or []
            example = s[0] if s else {}
        except ValueError:
            pass
    fields, order = {}, []
    def add(f, **kw):
        if f in SKIP:
            return
        if f not in fields:
            fields[f] = {"name": f, "required": False, "group": "", "desc": "", "example": example.get(f, "")}
            order.append(f)
        for k, v in kw.items():
            if v or k == "required":
                fields[f][k] = v if k != "required" else (fields[f]["required"] or v)
    # compulsory: a top-level bullet naming fields = required; nested bullets under "one of" = alternatives
    comp = section(md, "Compulsory parameters")
    optional_names = set(re.findall(r'`"([a-zA-Z0-9_]+)"`', "\n".join(
        l for l in section(md, "Optional parameters").splitlines() if l.strip().startswith("-"))))
    group = None
    for line in comp.splitlines():
        if not line.strip().startswith("-"):
            continue
        nested = line.startswith(("  ", "\t"))
        names = re.findall(r'`"([a-zA-Z0-9_]+)"`', line)
        if not nested:
            group = "one_of" if re.search(r"one of the following|either", line, re.I) and not names else None
            # a setting only mentioned in another's text (opendns: domain "... unless the optional "hostname" is set")
            # is not required: it is defined under Optional parameters, or called optional right here
            names = [f for k, f in enumerate(names)
                     if k == 0 or not (f in optional_names or re.search(r'optional\s+`"%s"`' % f, line, re.I))]
            for f in names:
                # "compulsory" but documented with a default (e.g. opendns hostname "defaults to the value of domain"): optional
                add(f, required=(group is None and not re.search(r"\bdefaults? to\b", line, re.I)), desc=clean(line, f if len(names) == 1 else ""))
        elif group:
            gid = "alt%d" % (len([1 for x in fields.values() if x.get("group")]) + 1)
            for f in names:
                add(f, group=gid if len(names) == 1 else "alt:" + "+".join(names), desc=clean(line))
    for line in section(md, "Optional parameters").splitlines():
        if not line.strip().startswith("-") or line.startswith(("  ", "\t")):
            continue
        names = re.findall(r'`"([a-zA-Z0-9_]+)"`', line)
        for f in names:
            add(f, desc=clean(line, f if len(names) == 1 else ""))
    for f in example:                                       # example-only fields: optional
        add(f)
    out = []
    for f in order:
        x = fields[f]
        ex = x["example"]
        d = x["desc"].lower()
        x["type"] = ("bool" if isinstance(ex, bool) or re.search(r"(set to|be|either) true\b|true or false", d)
                     else "int" if isinstance(ex, int) or f == "ttl" or "integer" in d else "text")
        x["secret"] = bool(SECRET_RE.search(f)) and x["type"] == "text"
        if x["secret"]:
            x["example"] = ""
        else:
            x["example"] = "" if ex is None else str(ex).lower() if isinstance(ex, bool) else str(ex)
        if f == "ip_version" and not x["desc"]:
            x["desc"] = "ipv4, ipv6 or ipv4 or ipv6"
        out.append(x)
    sample = {"provider": name}
    sample.update({k: v for k, v in example.items() if k != "provider" and not isinstance(v, (dict, list))})
    return {"title": title, "fields": out, "sample": sample if len(sample) > 1 else None}

def catalog(version, docs_dir=None):
    if docs_dir:
        names = sorted(n[:-3] for n in os.listdir(docs_dir) if n.endswith(".md"))
        read = lambda n: open(os.path.join(docs_dir, n + ".md"), encoding="utf-8").read()
        ref = version
    else:
        ref = version
        if version in ("", "latest"):
            try:
                ref = json.loads(get("https://api.github.com/repos/%s/releases/latest" % REPO))["tag_name"]
            except Exception:
                ref = "master"
        # the README links every provider page (raw.githubusercontent.com: no API rate limit); the API listing is the
        # fallback when the README can't be read
        try:
            names = sorted(set(re.findall(r"docs/([a-z0-9.]+)\.md", get("https://raw.githubusercontent.com/%s/%s/README.md" % (REPO, ref)))))
        except Exception:
            names = []
        if not names:
            listing = json.loads(get("https://api.github.com/repos/%s/contents/docs?ref=%s" % (REPO, ref)))
            names = sorted(x["name"][:-3] for x in listing if x["name"].endswith(".md"))
        read = lambda n: get("https://raw.githubusercontent.com/%s/%s/docs/%s.md" % (REPO, ref, n))
    provs, failed = {}, []
    for n in names:
        if n in ("example", "custom"):          # template, and the generic HTTP provider (handled as any other below)
            if n == "example":
                continue
        try:
            provs[n] = parse_doc(n, read(n))
        except Exception as e:                   # one unreadable page must not lose the rest
            failed.append("%s: %s" % (n, e))
    return {"version": ref, "schema": CATALOG_SCHEMA, "providers": provs, "failed": failed}

def secret_key(eid, field):
    return "DDNS_%s_%s" % (eid.upper(), re.sub(r"[^A-Za-z0-9]", "_", field).upper())

def typed(f, v):
    if f.get("type") == "int":
        return int(v)
    if f.get("type") == "bool":
        return str(v).lower() in ("true", "yes", "1", "on")
    return v

def render(cat, entries):
    out = []
    for e in entries:
        p = cat["providers"].get(e["provider"], {"fields": []})
        fdef = {f["name"]: f for f in p["fields"]}
        s = {"provider": e["provider"]}
        for k, v in (e.get("fields") or {}).items():
            if v == "" or k in SKIP:
                continue
            try:
                s[k] = typed(fdef.get(k, {}), v)
            except ValueError:
                s[k] = v
        for k in e.get("secret_fields") or []:
            s[k] = "${MS_%s:?err}" % secret_key(e["id"], k)
        out.append(s)
    return {"settings": out}

def check(cat, entries):
    probs = []
    for e in entries:
        label = "%s %s" % (e.get("provider"), (e.get("fields") or {}).get("domain", ""))
        p = cat["providers"].get(e.get("provider"))
        if not p:
            probs.append("%s: provider not in the catalogue (refresh the provider list)" % label)
            continue
        have = set(k for k, v in (e.get("fields") or {}).items() if v != "") | set(e.get("secret_fields") or [])
        groups = {}
        for f in p["fields"]:
            if f["required"] and f["name"] not in have:
                probs.append("%s: %s is required" % (label, f["name"]))
            if f.get("group"):
                groups.setdefault(f["group"], []).append(f["name"])
        if groups and not any(all(n in have for n in names) for names in groups.values()):
            probs.append("%s: needs one of: %s" % (label, " | ".join("+".join(v) for v in groups.values())))
        for f in p["fields"]:
            v = (e.get("fields") or {}).get(f["name"], "")
            if v != "" and f.get("type") == "int" and not re.fullmatch(r"-?\d+", str(v)):
                probs.append("%s: %s must be a number" % (label, f["name"]))
    return probs

US = "\x1f"                                            # field separator for the menu (bash read keeps empty fields)
FIELD_RE = re.compile(r"^[a-zA-Z0-9_]{1,40}$")
STORED = "<stored>"                                    # JSON editing: "keep the secret in the vault"
CATALOG_SCHEMA = 2                                     # bump when parsing changes: the installer re-downloads

def sample(cat, entries, prov, eid=""):
    """The record as an editable JSON object (provider first)."""
    p = cat["providers"].get(prov)
    if not p:
        raise ValueError("unknown provider %r" % prov)
    fdef = {f["name"]: f for f in p["fields"]}
    obj = {"provider": prov}
    if eid:
        e = next((x for x in entries if x["id"] == eid), None)
        if not e:
            raise ValueError("no record %r" % eid)
        vals = dict(e.get("fields") or {})
        for k in e.get("secret_fields") or []:
            vals[k] = STORED
        order = [f["name"] for f in p["fields"]] + [k for k in vals if k not in fdef]
        for k in order:
            if k in vals and vals[k] != "":
                try:
                    obj[k] = vals[k] if vals[k] == STORED else typed(fdef.get(k, {}), vals[k])
                except ValueError:
                    obj[k] = vals[k]
        return obj
    if p.get("sample"):
        obj.update({k: v for k, v in p["sample"].items() if k != "provider"})
        return obj
    for f in p["fields"]:                              # no example on the docs page: the required fields, empty
        if f["required"] or f.get("group"):
            obj[f["name"]] = False if f["type"] == "bool" else 0 if f["type"] == "int" else ""
    return obj

def json_to_request(cat, entries, req):
    """{op, id, json} -> the provider and a full field set; returns (prov, fields, secrets_kept)."""
    txt = req.get("json")
    if txt is None and req.get("json_b64"):
        txt = base64.b64decode(req["json_b64"]).decode("utf-8", "replace")
    if not isinstance(txt, str) or len(txt) > 8000:
        raise ValueError("no JSON given, or it is too long")
    try:
        obj = json.loads(txt)
    except ValueError as e:
        raise ValueError("not valid JSON (%s)" % e)
    if isinstance(obj, dict) and isinstance(obj.get("settings"), list):    # a whole config.json with one record
        if len(obj["settings"]) != 1:
            raise ValueError("give one record, not %d (add the others one at a time)" % len(obj["settings"]))
        obj = obj["settings"][0]
    if not isinstance(obj, dict):
        raise ValueError("the JSON must be one object: {\"provider\": ..., \"domain\": ..., ...}")
    prov = str(obj.get("provider", ""))
    if prov not in cat["providers"]:
        raise ValueError("unknown provider %r" % prov)
    P = cat["providers"][prov]
    fdef = {f["name"]: f for f in P["fields"]}
    ex = P.get("sample") or {}
    fields, keep = {}, []
    for k, v in obj.items():
        if k in SKIP:
            continue
        if not FIELD_RE.match(k):
            raise ValueError("invalid field name %r" % k)
        if isinstance(v, (dict, list)):
            raise ValueError("%s: only plain values (text, number, true/false) are supported" % k)
        if v is None:
            continue
        secret = fdef[k]["secret"] if k in fdef else bool(SECRET_RE.search(k)) and isinstance(v, str)
        if secret:
            if v == STORED:
                keep.append(k)
                continue
            if v != "" and ex.get(k) == v:
                raise ValueError("%s is still the example value from the docs; enter your own" % k)
        fields[k] = str(v).lower() if isinstance(v, bool) else str(v) if k in fdef or secret else v
    return prov, fields, keep

IDENT = ("domain", "host", "hostname", "owner")       # what makes two records of one provider the same record

def apply_request(cat, entries, req):
    """add | edit | remove one entry; secrets returned separately (never kept in the entries).
    Returns (entries, new_secrets, dropped_ids, unset_keys, copies[(newkey, srckey)])."""
    act, eid = req.get("op"), req.get("id") or ""
    new_secrets, unset, copies = {}, [], []
    if act == "remove":
        if not any(e["id"] == eid for e in entries):
            raise ValueError("no record %r" % eid)
        return [e for e in entries if e["id"] != eid], new_secrets, [eid], unset, copies   # DROP <id>: its vault entries go
    as_json = "json" in req or "json_b64" in req
    keep = []
    if as_json:
        prov, given, keep = json_to_request(cat, entries, req)
    else:
        prov, given = req.get("provider", ""), (req.get("fields") or {})
    src = None
    if req.get("copy_from"):
        src = next((e for e in entries if e["id"] == req["copy_from"]), None)
        if act != "add" or not src:
            raise ValueError("nothing to clone: no record %r" % req["copy_from"])
        if src["provider"] != prov:
            raise ValueError("a clone keeps the provider (%s)" % src["provider"])
    if prov not in cat["providers"]:
        raise ValueError("unknown provider %r" % prov)
    fdef = {f["name"]: f for f in cat["providers"][prov]["fields"]}
    if act == "add":
        eid = "e" + secrets.token_hex(3)
        entry = {"id": eid, "provider": prov, "fields": {}, "secret_fields": []}
        entries = entries + [entry]
    elif act == "edit":
        match = [e for e in entries if e["id"] == eid]
        if not match:
            raise ValueError("no record %r" % eid)
        entry = match[0]
        if entry["provider"] != prov:
            raise ValueError("the provider of a record can't change; remove it and add a new one")
    else:
        raise ValueError("unknown operation %r" % act)
    if src:                            # clone: secrets left as "<stored>" (JSON) or blank (form) come from the original
        if as_json:
            blank = [k for k in src.get("secret_fields") or [] if k in keep]
        else:
            blank = [k for k in src.get("secret_fields") or [] if str(given.get(k, "")).strip() == ""]
        for k in blank:
            copies.append((secret_key(entry["id"], k), secret_key(src["id"], k)))
            entry["secret_fields"].append(k)        # (JSON: they stay in keep, so they are not unset below)
    if as_json:                        # the JSON is the whole record: what it leaves out is gone
        for k in keep:
            if k not in entry["secret_fields"]:
                raise ValueError("%s: nothing is stored yet; enter the value instead of %s" % (k, STORED))
        given_secret = {k for k, v in given.items() if (fdef[k]["secret"] if k in fdef else bool(SECRET_RE.search(k)) and isinstance(v, str))}
        for k in entry["secret_fields"]:
            if k not in keep and k not in given_secret:
                unset.append(secret_key(entry["id"], k))
        entry["secret_fields"] = [k for k in entry["secret_fields"] if k in keep]
        entry["fields"] = {}
        for k in given_secret:            # unknown secret-looking names are handled like known secrets
            fdef.setdefault(k, {"name": k, "secret": True, "type": "text"})
    for k, v in given.items():
        if not FIELD_RE.match(k) or k in SKIP:
            raise ValueError("unknown field %r for %s" % (k, prov))
        if k not in fdef:
            if not as_json:
                raise ValueError("unknown field %r for %s" % (k, prov))
            if isinstance(v, str) and (len(v) > 500 or "\n" in v):
                raise ValueError("value for %s is too long or has a line break" % k)
            entry["fields"][k] = v.strip() if isinstance(v, str) else v       # not in the docs: kept as typed
            continue
        v = str(v).strip()
        if len(v) > 500 or "\n" in v:
            raise ValueError("value for %s is too long or has a line break" % k)
        if fdef[k]["secret"]:
            if v:                                          # blank = keep the stored secret
                new_secrets[secret_key(entry["id"], k)] = v
                if k not in entry["secret_fields"]:
                    entry["secret_fields"].append(k)
        else:
            entry["fields"][k] = v
    probs = check(cat, [entry])
    if probs:
        raise ValueError("; ".join(probs))
    ident = lambda e: (e["provider"],) + tuple(str((e.get("fields") or {}).get(k, "")).lower() for k in IDENT)
    if any(o is not entry and ident(o) == ident(entry) for o in entries):
        raise ValueError("a %s record for %s already exists; change the domain (or host) first"
                         % (prov, (entry.get("fields") or {}).get("domain", "?")))
    return entries, new_secrets, [], unset, copies

class DDRows(HTMLParser):
    """DDNS-Updater's own page: one <tr> per record, cells marked data-label (Domain, Update Status, ...)."""
    def __init__(self):
        super().__init__()
        self.rows, self.row, self.label, self.text = [], None, None, []
    def handle_starttag(self, tag, attrs):
        if tag == "tr":
            self.row = {}
        elif tag == "td" and self.row is not None:
            self.label, self.text = dict(attrs).get("data-label", ""), []
    def handle_endtag(self, tag):
        if tag == "td" and self.row is not None and self.label:
            self.row[self.label] = re.sub(r"\s+", " ", "".join(self.text)).strip()
            self.label = None
        elif tag == "tr" and self.row:
            self.rows.append(self.row)
            self.row = None
    def handle_data(self, data):
        if self.label:
            self.text.append(data)

def live(url):
    if not url.endswith(".html"):                      # (a saved page: the self-test)
        url = url.rstrip("/") + "/"
    with urllib.request.urlopen(url, timeout=4) as r:
        page = r.read(2000000).decode("utf-8", "replace")
    p = DDRows()
    p.feed(page)
    for r in p.rows:
        st = r.get("Update Status", "")
        state = "bad" if re.match(r"(Failure|Public IP unknown)", st) else "ok" if re.match(r"(Success|Up to date)", st) else "busy"
        print(US.join([r.get("Domain", ""), st, state, r.get("Provider", "")]))

def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "live":
        try:
            live(sys.argv[2])
        except Exception as e:
            print("ERROR\t%s" % e)
            sys.exit(3)
        return
    if cmd == "catalog":
        print(json.dumps(catalog(sys.argv[2] if len(sys.argv) > 2 else "latest", sys.argv[3] if len(sys.argv) > 3 else None)))
        return
    doc = json.load(sys.stdin)
    cat, entries = doc.get("catalog") or {"providers": {}}, doc.get("entries") or []
    if cmd == "render":
        print(json.dumps(render(cat, entries), separators=(",", ":")))
    elif cmd == "check":
        for p in check(cat, entries):
            print(p)
    elif cmd == "list":                                  # name<TAB>title
        for n, v in sorted(cat["providers"].items()):
            print(US.join([n, v.get("title", n)]))
    elif cmd == "table":                                 # id provider domain ip_version secrets(set/missing)
        for e in entries:
            f = e.get("fields") or {}
            print(US.join([e["id"], e["provider"], f.get("domain", ""), f.get("ip_version", ""),
                             ",".join(e.get("secret_fields") or []) or "-"]))
    elif cmd == "fields":                                # name req group secret type example desc current
        prov, eid = sys.argv[2], (sys.argv[3] if len(sys.argv) > 3 else "")
        e = next((x for x in entries if x["id"] == eid), {"fields": {}, "secret_fields": []})
        for f in cat["providers"].get(prov, {}).get("fields", []):
            cur = "SET" if f["secret"] and f["name"] in (e.get("secret_fields") or []) else ("" if f["secret"] else (e.get("fields") or {}).get(f["name"], ""))
            print(US.join([f["name"], "1" if f["required"] else "0", f.get("group") or "", "1" if f["secret"] else "0",
                             f["type"], f.get("example", ""), f.get("desc", "").replace("\t", " "), cur]))
    elif cmd == "request":
        try:
            ents, sec, dropped, unset, copies = apply_request(cat, entries, doc.get("request") or {})
        except (ValueError, KeyError, TypeError) as e:
            print("ERROR\t%s" % str(e).replace("\n", " "))
            sys.exit(3)
        print(json.dumps(ents))
        for k, v in sec.items():
            print("SECRET\t%s\t%s" % (k, base64.b64encode(v.encode()).decode()))
        for rid in dropped:
            print("DROP\t%s\t-" % rid)
        for k in unset:
            print("UNSET\t%s\t-" % k)
        for new, old in copies:
            print("COPY\t%s\t%s" % (new, old))
    elif cmd == "diff":                                  # records changed since the last apply (a changed secret: 1)
        new = {e["id"]: e for e in entries}
        old = {e["id"]: e for e in (doc.get("old") or [])}
        ns, os_ = doc.get("secrets") or {}, doc.get("old_secrets") or {}
        changed = set(new) ^ set(old)
        changed |= {k for k in set(new) & set(old) if new[k] != old[k] or ns.get(k) != os_.get(k)}
        print(len(changed))
    elif cmd == "sample":
        try:
            print(json.dumps(sample(cat, entries, sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else ""), indent=2))
        except ValueError as e:
            print(e, file=sys.stderr)
            sys.exit(3)
    else:
        sys.exit("usage: catalog VERSION [DOCS_DIR] | render | check | request | sample PROV [ID] | live URL")

if __name__ == "__main__":
    main()
PYDDNS
)

# -----------------------------------------------------------------------------
# DASHBOARDS: Homarr (apps via its API) and Heimdall (tiles in its database), same list as Homepage
#   Both run in a throwaway python container (no python, sqlite or curl needed on the host).
# -----------------------------------------------------------------------------
declare -A DASH_COLOUR=( ["Media"]="#b7791f" ["Downloads"]="#2f6fed" ["Library"]="#15803d" ["Access & security"]="#b91c1c"
                         ["Tools"]="#6d28d9" ["Other"]="#475569" )

# dash_entries -> "group|title|href|description|icon-slug|lan-url" for every enabled service with a web UI
dash_entries() {
    local yaml facts envf="$FOLDER_FOR_YAML/.env" ip g grp s nm hosts href lan port icon
    local -A F_NM=() F_HOSTS=()
    yaml=$(compose_run config 2>/dev/null) || return 0
    facts=$(compose_service_facts "$yaml"); ip=$(eff_local_ip)
    while IFS='|' read -r s nm hosts _ _; do [[ -n "$s" ]] && { F_NM[$s]=$nm; F_HOSTS[$s]=$hosts; }; done <<<"$facts"
    for g in "${HOMEPAGE_GROUPS[@]}"; do
        grp=${g%%|*}; [[ "$grp" == Infrastructure ]] && continue
        for s in ${g#*|}; do
            [[ -n "${F_NM[$s]+x}" ]] && ! no_webui "$s" || continue
            port=$(env_get "$envf" "WEBUI_PORT_$(tr 'a-z-' 'A-Z_' <<<"$s")" 2>/dev/null || true)
            lan=""; [[ "$port" =~ ^[0-9]+$ ]] && lan="http://$ip:$port$(web_path "$s")"
            href=$lan
            if svc_enabled traefik && [[ -n "${F_HOSTS[$s]}" ]]; then href=$(https_urls "$s" "${F_HOSTS[$s]%% *}"); fi
            [[ -n "$href" ]] || continue
            icon=${HOMEPAGE_ICON[$s]:-$s.png}; icon=${icon%.png}; [[ "$icon" == mdi-* ]] && icon=docker
            printf '%s|%s|%s|%s|%s|%s\n' "$grp" "$(homepage_title "$s")" "$href" "${HOMEPAGE_DESC[$s]:-$s}" "$icon" "$lan"
        done
    done
}

# write_board_network -- for the status board: which enabled app goes out through Gluetun (the VPN) and which directly
#   <data>/statusboard/app/network.json: {"apps": [{"name", "title", "via": vpn|direct|host, "why"}]}
declare -A VPN_DIRECT_WHY=(
    [ddns-updater]="must see your real home IP to update DNS"
    [traefik]="serves your own HTTPS access" [authentik]="sign-in for your own access" [authentic-worker]="sign-in for your own access"
    [crowdsec]="watches your own access" [tailscale]="your own remote access" [headscale]="your own remote access"
    [headplane]="your own remote access" [gluetun]="is the VPN"
    [statusboard]="this page" [homepage]="dashboard" [homarr]="dashboard" [heimdall]="dashboard"
    [postgresql]="database (no internet use)" [valkey]="cache (no internet use)" [traefik-certs-dumper]="local helper"
    [portainer]="container management" [grafana]="monitoring" [prometheus]="monitoring" [guacamole]="remote desktop gateway"
    [guacd]="remote desktop gateway" [unpackerr]="unpacks downloads locally (no internet use)"
    [audiobookshelf]="upstream runs it outside Gluetun (no VPN)"
)
write_board_network() {
    svc_enabled statusboard || return 0
    local d="$FOLDER_FOR_DATA/statusboard/app" yaml s nm via out=""
    [[ -d "$d" ]] && ! (( DRY_RUN )) || return 0
    yaml=$(compose_run config 2>/dev/null) || return 0
    while IFS='|' read -r s nm _ _ _; do
        [[ -n "$s" ]] && svc_enabled "$s" || continue
        case "$nm" in
            service:gluetun|container:gluetun) via=vpn ;;
            host) via=host ;;
            *) via=direct ;;
        esac
        out+="${out:+,}{\"name\":$(json_str "$s"),\"title\":$(json_str "$(homepage_title "$s")"),\"via\":\"$via\",\"why\":$(json_str "${VPN_DIRECT_WHY[$s]:-}")}"
    done < <(compose_service_facts "$yaml")
    printf '{"apps": [%s], "written": %s}\n' "$out" "$(json_str "$(date '+%F %T')")" >"$d/network.json.tmp" \
        && chmod 644 "$d/network.json.tmp" && mv -f "$d/network.json.tmp" "$d/network.json"
}

# py_oneoff [docker run args...] -- SCRIPT : run SCRIPT in python:3.13-alpine on the stack network, stdin passed in
py_oneoff() {
    local -a args=()
    while [[ $# -gt 0 && "$1" != -- ]]; do args+=("$1"); shift; done
    shift
    docker run --rm -i --network "$PROJECT_NAME" "${args[@]}" python:3.13-alpine python -c "$1" "${@:2}"
}

HEIMDALL_PY='
import sqlite3, sys, time
# description = Heimdall'"'"'s per-app JSON config (must stay NULL for plain links); appdescription = tooltip text.
# Managed tiles are tracked in our own table; Heimdall never reads it.
OLD_MARK = "Managed by mediastack-installer"   # v3.1.0 put this in appdescription and text in description
rows = [l.rstrip("\n").split("|") for l in sys.stdin if l.strip()]
con = sqlite3.connect("/config/www/app.sqlite", timeout=30); cur = con.cursor()
cols = {r[1] for r in cur.execute("PRAGMA table_info(items)")}
need = {"title", "url", "pinned", "order", "type", "user_id", "appdescription", "colour", "description", "deleted_at"}
if not need <= cols:
    print("Heimdall database has an unexpected layout; not changed"); sys.exit(3)
if not cur.execute("select count(*) from items where id = 0").fetchone()[0]:
    print("Heimdall has not finished its first start (no dashboard tag yet)"); sys.exit(4)
cur.execute("create table if not exists mediastack_managed (item_id integer primary key)")
now = time.strftime("%Y-%m-%d %H:%M:%S")
repaired = 0
for (i,) in cur.execute("select id from items where appdescription = ?", (OLD_MARK,)).fetchall():
    cur.execute("insert or ignore into mediastack_managed (item_id) values (?)", (i,))
    cur.execute("update items set appdescription = description, description = null where id = ?", (i,)); repaired += 1
mine = {t: i for i, t in cur.execute("select i.id, i.title from items i join mediastack_managed m on m.item_id = i.id"
                                     " where i.deleted_at is null")}
keep, added = set(), 0
for n, r in enumerate(rows):
    group, title, href, desc, icon, lan, colour = (r + [""] * 7)[:7]
    if title in mine:
        cur.execute("update items set url = ?, appdescription = ?, description = null, colour = ?, \"order\" = ?, pinned = 1,"
                    " updated_at = ? where id = ?", (href, desc, colour, n, now, mine[title]))
    else:
        cur.execute("insert into items (title, colour, url, appdescription, pinned, \"order\", type, user_id,"
                    " created_at, updated_at) values (?, ?, ?, ?, 1, ?, 0, 0, ?, ?)", (title, colour, href, desc, n, now, now))
        iid = cur.lastrowid
        cur.execute("insert or ignore into item_tag (item_id, tag_id, created_at, updated_at) values (?, 0, ?, ?)", (iid, now, now))
        cur.execute("insert into mediastack_managed (item_id) values (?)", (iid,))
        added += 1
    keep.add(title)
gone = [i for t, i in mine.items() if t not in keep]
for i in gone:
    cur.execute("update items set deleted_at = ? where id = ?", (now, i))
con.commit()
print("Heimdall: %d tiles (%d new, %d removed%s); your own tiles untouched"
      % (len(rows), added, len(gone), ", %d repaired" % repaired if repaired else ""))
'

HOMARR_PY='
import json, os, sys, urllib.error, urllib.request
BASE, KEY, MARK = "http://homarr:7575", os.environ["HK"], "[MediaStack] "
HDR = {"ApiKey": KEY, "Content-Type": "application/json", "Accept": "application/json"}
def call(method, path, body=None):
    req = urllib.request.Request(BASE + path, data=None if body is None else json.dumps(body).encode(), method=method, headers=HDR)
    with urllib.request.urlopen(req, timeout=20) as r:
        t = r.read().decode()
    return json.loads(t) if t.strip() else None
def why(e):
    try:
        d = json.loads(e.read().decode())
        fe = ((d.get("data") or {}).get("zodError") or {}).get("fieldErrors") or {}
        return "HTTP %s %s" % (e.code, "; ".join("%s: %s" % (k, ", ".join(v)) for k, v in fe.items()) or d.get("message", ""))
    except Exception:
        return "HTTP %s" % e.code
try:
    apps = call("GET", "/api/apps") or []
except urllib.error.HTTPError as e:
    print("Homarr API: %s (check the API key)" % why(e)); sys.exit(5)
except Exception as e:
    print("Homarr API not reachable: %s" % e); sys.exit(6)
if isinstance(apps, dict):
    apps = apps.get("items") or apps.get("apps") or apps.get("data") or []
mine = {a.get("name"): a for a in apps if (a.get("description") or "").startswith(MARK)}
taken = {a.get("name") for a in apps}
rows = [l.rstrip("\n").split("|") for l in sys.stdin if l.strip()]
added = updated = removed = 0; failed = []
for r in rows:
    group, title, href, desc, icon, lan = (r + [""] * 6)[:6]
    # every field is required by Homarr (pingUrl: an http(s) URL or ""; "" = ping the href)
    body = {"name": title[:64], "description": (MARK + desc)[:512], "href": href,
            "iconUrl": "https://cdn.jsdelivr.net/gh/homarr-labs/dashboard-icons/png/%s.png" % icon,
            "pingUrl": lan if lan.startswith(("http://", "https://")) else ""}
    try:
        if title in mine:
            call("PATCH", "/api/apps/" + str(mine[title]["id"]), dict(body, id=str(mine[title]["id"]))); updated += 1
        elif title not in taken:
            call("POST", "/api/apps", body); added += 1
    except urllib.error.HTTPError as e:
        failed.append("%s (%s)" % (title, why(e)))
    except Exception as e:
        failed.append("%s (%s)" % (title, e))
wanted = {(r + ["", ""])[1] for r in rows}
for name, a in mine.items():
    if name not in wanted:
        try:
            call("DELETE", "/api/apps/" + str(a["id"])); removed += 1
        except Exception as e:
            failed.append("%s (remove: %s)" % (name, e))
print("Homarr: %d apps added, %d updated, %d removed (your own apps untouched)" % (added, updated, removed))
if failed:
    print("Homarr: not synced: " + "; ".join(failed)); sys.exit(7)
'

sync_heimdall() {
    svc_enabled heimdall || return 0
    (( DRY_RUN )) && return 0
    local db="$FOLDER_FOR_DATA/heimdall/www/app.sqlite" i out entries g rest
    for (( i = 0; i < 12; i++ )); do [[ -s "$db" ]] && break; sleep 5; done   # first start creates it
    [[ -s "$db" ]] || { log_info "Heimdall: database not created yet; its tiles are added on the next Apply."; return 0; }
    entries=$(dash_entries | while IFS='|' read -r g rest; do printf '%s|%s|%s\n' "$g" "$rest" "${DASH_COLOUR[$g]:-#475569}"; done)
    [[ -n "$entries" ]] || return 0
    # runs as the service account: SQLite's journal files must stay writable for Heimdall
    if out=$(py_oneoff --user "$PUID:$PGID" -v "$FOLDER_FOR_DATA/heimdall:/config" -- "$HEIMDALL_PY" <<<"$entries" 2>&1); then
        log_ok "$out"
    else
        log_warn "Heimdall not updated: ${out##*$'\n'}"
    fi
}

sync_homarr() {
    svc_enabled homarr || return 0
    (( DRY_RUN )) && return 0
    if ! secret_is_set HOMARR_API_KEY; then
        log_info "Homarr: to fill it with your apps, finish its first-start setup, create an API key there (Management ->"
        log_info "Tools -> API), then run Post-install helpers -> 8 (or set HOMARR_API_KEY in Secrets) and Apply."
        return 0
    fi
    local out
    if out=$(HK=${SECRETS[HOMARR_API_KEY]} py_oneoff -e HK -- "$HOMARR_PY" <<<"$(dash_entries)" 2>&1); then log_ok "$out"
    else
        [[ "$out" == *$'\n'* ]] && log_info "${out%$'\n'*}"
        log_warn "${out##*$'\n'}"
    fi
}

# -----------------------------------------------------------------------------
# HEADSCALE API KEY (Headplane sign-in). Headscale shows a key only when it is created, so it is kept in the vault.
# -----------------------------------------------------------------------------
HEADSCALE_KEY_EXPIRY=365d

# headscale_wait SECONDS -- until Headscale answers its CLI
headscale_wait() {
    local i
    for (( i = 0; i < $1; i += 3 )); do
        docker exec headscale headscale apikeys list >/dev/null 2>&1 && return 0
        sleep 3
    done
    return 1
}

# headscale_new_api_key [VAULT_KEY] -- creates a Headscale API key and stores it in the vault under VAULT_KEY
#   (default HEADSCALE_API_KEY, the Headplane sign-in key); prints nothing; rc 1 if Headscale can't
headscale_new_api_key() {
    local vk=${1:-HEADSCALE_API_KEY} out k
    out=$(docker exec headscale headscale apikeys create --expiration "$HEADSCALE_KEY_EXPIRY" 2>/dev/null) || return 1
    k=$(printf '%s\n' "$out" | awk 'NF {l = $NF} END {print l}')
    [[ "$k" =~ ^[A-Za-z0-9._-]{20,}$ ]] || return 1
    SECRETS[$vk]=$k; save_secrets
    _log_file INFO "Headscale API key created for $vk (expires in $HEADSCALE_KEY_EXPIRY); stored in the vault"
}

# statusboard_headscale_key -- the board's own read key (separate from the Headplane sign-in key, so either can be
# revoked alone); the board is recreated once so it gets the key
statusboard_headscale_key() {
    svc_enabled headscale && svc_enabled statusboard || return 0
    (( DRY_RUN )) && return 0
    secret_is_set STATUSBOARD_HEADSCALE_KEY && return 0
    headscale_wait 60 || { log_info "Status board: Headscale tab gets its key on the next Apply (Headscale not answering yet)."; return 0; }
    headscale_new_api_key STATUSBOARD_HEADSCALE_KEY || { log_warn "Status board: Headscale did not create a key for the Headscale tab."; return 0; }
    compose_run up -d --no-deps statusboard >>"$LOG_FILE" 2>&1 || true
    log_ok "Status board: Headscale tab connected (own API key, valid $HEADSCALE_KEY_EXPIRY)"
}

headplane_url() {
    if svc_enabled traefik; then printf 'https://%s/admin/' "$(svc_host headplane)"
    else printf 'http://%s:%s/admin/' "$(eff_local_ip)" "$(env_get "$FOLDER_FOR_YAML/.env" WEBUI_PORT_HEADPLANE 2>/dev/null)"; fi
}

headscale_show_api_key() {   # terminal only; never written to a log
    printf '\n  %sHeadscale API key%s (sign in to Headplane at %s):\n\n    %s\n\n' "$B" "$NC" "$(headplane_url)" \
        "${SECRETS[HEADSCALE_API_KEY]}"
    _log_file AUDIT "Headscale API key shown on screen"
}

# Apply: a first key for a new Headscale, shown once on the terminal (later: Post-install helpers -> 9)
headscale_ensure_api_key() {
    svc_enabled headscale || return 0
    (( DRY_RUN )) && return 0
    secret_is_set HEADSCALE_API_KEY && return 0
    if ! headscale_wait 60; then
        log_warn "Headscale is not answering yet; create the Headplane API key later: Post-install helpers -> 9"
        return 0
    fi
    if ! headscale_new_api_key; then
        log_warn "Headscale did not create an API key; try Post-install helpers -> 9"
        return 0
    fi
    log_ok "Headscale API key created for Headplane (stored in the vault; valid $HEADSCALE_KEY_EXPIRY)"
    if is_tty && [[ -t 1 ]]; then headscale_show_api_key
    else log_info "Show it with Post-install helpers -> 9 (sudo $MS_INSTALL_BIN --helper headscale-key)"; fi
}

# Post-install helper: show the stored key, or create a new one
helper_headscale_key() {
    require_config; resolve_runtime; load_secrets
    svc_enabled headscale || die "Headscale is not enabled (Settings -> Services)."
    is_tty || die "This helper is interactive (it shows the key on the screen)."
    headscale_wait 30 || die "Headscale is not answering (sudo docker logs --tail 30 headscale)."
    if secret_is_set HEADSCALE_API_KEY; then
        headscale_show_api_key
        log_info "Keys Headscale knows (prefix, expiry):"
        docker exec headscale headscale apikeys list 2>/dev/null | sed 's/^/    /' || true
        confirm "Create a new key? (the one above stays valid until it expires or you expire it)" n || return 0
    fi
    headscale_new_api_key || die "Headscale did not create an API key (sudo docker logs --tail 30 headscale)."
    log_ok "New Headscale API key stored in the vault (valid $HEADSCALE_KEY_EXPIRY)"
    headscale_show_api_key
    log_info "Expire an old key: sudo docker exec headscale headscale apikeys expire --prefix <prefix>"
}

# -----------------------------------------------------------------------------
# HEADSCALE <- TAILSCALE CONTAINER (TAILSCALE_CONTROL=headscale)
#   key    : a reusable pre-auth key for user HEADSCALE_TS_USER (a Tailscale.com key can't log in to Headscale)
#   state  : the container's saved login is tied to one control server; it is set aside when that changes
#   routes : the advertised subnets + exit node are approved in Headscale
# -----------------------------------------------------------------------------
HEADSCALE_TS_USER=exit-node
HEADSCALE_INTERNAL_URL=http://headscale:8080
# headscale_login_url -> the URL the Tailscale container logs in to Headscale with. Through Traefik over HTTPS
#   (https://headscale.<zone>, the name mapped to Traefik's fixed address, no DNS needed) whenever Traefik runs:
#   Tailscale 1.10x clients dial the control server over HTTPS (port 443) after any recent failed dial, which a
#   plain-HTTP http://headscale:8080 can't answer ("TLS forced: no port 80 dialed"). Without Traefik: the stack network.
headscale_login_url() {
    if [[ -n "$(traefik_fixed_ip 2>/dev/null || true)" ]] && svc_enabled headscale; then printf 'https://%s' "$(svc_host headscale)"
    else printf '%s' "$HEADSCALE_INTERNAL_URL"; fi
}

hs() { docker exec headscale headscale "$@"; }

# json_ids_by_field JSON FIELD VALUE -> "id" of every top-level object whose FIELD is VALUE, one per line
#   (Headscale's -o json: an array of objects, "id" first, ids as strings; nested objects never start a line)
json_ids_by_field() {
    tr -d '\n' <<<"$1" | sed -E 's/^[[:space:]]*\[//; s/\}[[:space:]]*,[[:space:]]*\{[[:space:]]*"id"/}\n{"id"/g' \
        | { grep -E "\"$2\":[[:space:]]*\"$3\"" || true; } | sed -nE 's/^[[:space:]]*\{[[:space:]]*"id":[[:space:]]*"?([0-9]+)"?.*/\1/p'
    return 0      # no match is an empty answer, not an error (set -e / pipefail would abort the caller)
}
# json_object_by_id JSON ID -> that top-level object on one line (empty when there is none)
json_object_by_id() {
    tr -d '\n' <<<"$1" | sed -E 's/^[[:space:]]*\[//; s/\}[[:space:]]*,[[:space:]]*\{[[:space:]]*"id"/}\n{"id"/g' \
        | { grep -E "^[[:space:]]*\\{[[:space:]]*\"id\":[[:space:]]*\"?$2\"?[,[:space:]]" || true; } | head -n1
    return 0
}
# json_list_has OBJECT FIELD ITEM... -> rc 0 when the array FIELD of OBJECT holds every ITEM
json_list_has() {
    local list item; list=$(grep -oE "\"$2\":[[:space:]]*\[[^]]*\]" <<<"$1" | head -n1) || true
    shift 2
    for item in "$@"; do [[ "$list" == *"\"$item\""* ]] || return 1; done
    return 0
}
json_id_by_field() { json_ids_by_field "$@" | head -n1; }

headscale_ts_user_id() {
    local id
    id=$(json_id_by_field "$(hs users list -o json 2>/dev/null)" name "$HEADSCALE_TS_USER")
    if [[ -z "$id" ]]; then
        hs users create "$HEADSCALE_TS_USER" >/dev/null 2>&1 || return 1
        id=$(json_id_by_field "$(hs users list -o json 2>/dev/null)" name "$HEADSCALE_TS_USER")
    fi
    [[ "$id" =~ ^[0-9]+$ ]] && printf '%s' "$id"
}

headscale_join_tailscale() {
    [[ "${CFG[TAILSCALE_CONTROL]}" == headscale ]] && svc_enabled headscale && svc_enabled tailscale || return 0
    (( DRY_RUN )) && return 0
    local uid out k marker="$FOLDER_FOR_DATA/tailscale/.control-server" tsstate="$FOLDER_FOR_DATA/tailscale/tailscaled.state"
    local recreate=0 i nid url; url=$(headscale_login_url)
    headscale_wait 60 || { log_warn "Headscale is not answering; the Tailscale container can't join it yet (run Apply again)."; return 0; }
    if [[ "${SECRETS[TAILSCALE_AUTHKEY]:-}" != hskey-auth-* ]]; then
        uid=$(headscale_ts_user_id) || { log_warn "Headscale: could not create user '$HEADSCALE_TS_USER'."; return 0; }
        out=$(hs preauthkeys create --user "$uid" --reusable --expiration 365d 2>/dev/null) || {
            log_warn "Headscale did not create a pre-auth key for the Tailscale container."; return 0; }
        k=$(printf '%s\n' "$out" | awk 'NF {l = $NF} END {print l}')
        [[ "$k" == hskey-auth-* ]] || { log_warn "Headscale returned an unexpected pre-auth key; not stored."; return 0; }
        SECRETS[TAILSCALE_AUTHKEY]=$k; save_secrets
        [[ "${CFG[SECRETS_MODE]}" == vault ]] || env_set "$FOLDER_FOR_YAML/.env" TAILSCALE_AUTHKEY "$k"
        log_ok "Headscale pre-auth key for the Tailscale container stored (user $HEADSCALE_TS_USER, reusable, 365 days)"
        recreate=1
    fi
    if [[ "$(cat "$marker" 2>/dev/null)" != "$url" ]]; then
        # a saved login is tied to one login URL (tailscale up refuses another without a re-auth): set it aside and
        # remove this user's old nodes from Headscale, so the fresh login is the only exit-node
        if [[ -s "$tsstate" ]]; then
            compose_run stop tailscale >/dev/null 2>&1 || true
            mv -f "$tsstate" "$tsstate.bak-$(date +%Y%m%d%H%M%S)"
            log_ok "Tailscale container: previous login set aside; it logs in to Headscale at $url"
        fi
        for nid in $(json_ids_by_field "$(hs nodes list -o json 2>/dev/null || true)" name "$HEADSCALE_TS_USER"); do
            hs nodes delete --identifier "$nid" --force >/dev/null 2>&1 && log_ok "Headscale: old node $nid of the Tailscale container removed"
        done
        printf '%s\n' "$url" >"$marker"
        recreate=1
    fi
    if (( recreate )); then
        compose_run up -d --force-recreate tailscale >>"$LOG_FILE" 2>&1 || { log_warn "Could not recreate the Tailscale container."; return 0; }
    fi
    # approve the advertised routes + exit node (idempotent). The node is found by name (newest wins); Headscale
    # 0.29's JSON has no "online" field, and approval works offline. Wait only while the node is not registered yet
    # (a just-recreated container with a fresh login can take minutes): up to 240 s, like the health wait.
    nid=""
    for (( i = 0; i < 240; i += 5 )); do
        out=$(hs nodes list -o json 2>/dev/null) || out=""
        nid=$(json_ids_by_field "$out" name exit-node | tail -n1)
        [[ -n "$nid" ]] && break
        (( i == 30 )) && log_info "Waiting for the Tailscale container to register with Headscale (up to 240 s)..."
        sleep 5
    done
    if [[ -z "$nid" ]]; then
        log_warn "The Tailscale container has not registered with Headscale yet (sudo docker logs --tail 30 tailscale)."
        return 0
    fi
    local routes; routes="$(eff_local_subnet),$(env_get "$FOLDER_FOR_YAML/.env" DOCKER_SUBNET),0.0.0.0/0,::/0"
    local -a rl; IFS=, read -ra rl <<<"$routes"
    if json_list_has "$(json_object_by_id "$out" "$nid")" approved_routes "${rl[@]}"; then
        log_ok "Tailscale container is node $nid in Headscale; routes and exit node already approved"
        return 0
    fi
    if hs nodes approve-routes --identifier "$nid" --routes "$routes" >/dev/null 2>&1; then
        log_ok "Tailscale container is node $nid in Headscale; routes and exit node approved ($routes)"
    else
        log_warn "Headscale: approve the routes of node $nid in Headplane (Machines -> exit-node)."
    fi
}

helper_homarr_key() {
    require_config; resolve_runtime; load_secrets
    is_tty || die "This helper is interactive."
    log_info "In Homarr (https://$(svc_host homarr)): Management -> Tools -> API -> create an API key, then paste it here."
    local k; ask_secret k "Homarr API key"
    [[ -n "$k" ]] || die "No key entered."
    SECRETS[HOMARR_API_KEY]=$k; save_secrets
    sync_homarr
}

# -----------------------------------------------------------------------------
# SERVICE HOSTNAMES AND LAN PORTS
#   SERVICE_HOSTNAMES  "svc=name1,name2 ..." -- subdomains under the zone; the first is the main one (links,
#                      dashboards). Rewrites the service's Traefik router Host(...) in the managed override and
#                      keeps the rest of the rule (plex /web/, headplane /admin/, traefik /api|/dashboard).
#   SERVICE_PORTS      "svc=port ..." -- the host port in .env (WEBUI_PORT_<SVC>); removed = upstream default.
#   Single labels only, so the *.zone wildcard certificate covers every name.
# -----------------------------------------------------------------------------
readonly CF_ZONE_REF='${CLOUDFLARE_DNS_ZONE:?err}'
svc_default_label() { case "$1" in authentik) echo auth ;; statusboard) echo status ;; *) echo "$1" ;; esac; }
map_get() {   # map_get "k=v k2=v2" KEY -> value (rc 1 when absent)
    local e; for e in $1; do [[ "${e%%=*}" == "$2" ]] && { printf '%s' "${e#*=}"; return 0; }; done; return 1
}
map_set() {   # map_set "k=v ..." KEY VALUE -> map with KEY set (blank VALUE removes it), sorted by key
    local e; local -a kept=(); for e in $1; do [[ "${e%%=*}" == "$2" ]] || kept+=("$e"); done
    [[ -n "$3" ]] && kept+=("$2=$3")
    (( ${#kept[@]} )) && printf '%s\n' "${kept[@]}" | sort | xargs
    return 0
}
svc_labels() { local v; v=$(map_get "${CFG[SERVICE_HOSTNAMES]:-}" "$1") || v=$(svc_default_label "$1"); printf '%s\n' ${v//,/ }; }
svc_host()   { printf '%s.%s' "$(svc_labels "$1" | head -n1)" "$(tls_zone)"; }
svc_hosts()  { local l; for l in $(svc_labels "$1"); do printf '%s.%s\n' "$l" "$(tls_zone)"; done; }

v_label()      { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; }
v_labels()     { local l n=0; local -A seen=(); for l in ${1//,/ }; do v_label "$l" && [[ -z "${seen[$l]:-}" ]] || return 1; seen[$l]=1; n=$((n + 1)); done; (( n > 0 )) && [[ "$1" != *,,* && "$1" != ,* && "$1" != *, ]]; }
v_port()       { [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
v_hostmap() {
    local e l; local -A used=()
    for e in $1; do
        [[ "$e" =~ ^[a-z0-9-]+=[a-z0-9,-]+$ ]] && v_labels "${e#*=}" || return 1
        for l in $(tr ',' ' ' <<<"${e#*=}"); do [[ -z "${used[$l]:-}" ]] || return 1; used[$l]=1; done
    done
    return 0
}
v_portmap() { local e; for e in $1; do [[ "$e" =~ ^[a-z0-9-]+=[0-9]+$ ]] && v_port "${e#*=}" || return 1; done; return 0; }
upstream_env_file() { printf '%s/base-working-files/.env' "${UPSTREAM_DIR:-$MS_STATE_DIR/upstream/${CFG[UPSTREAM_REF]}}"; }
svc_port_key() { printf 'WEBUI_PORT_%s' "$(tr 'a-z-' 'A-Z_' <<<"$1")"; }

# router_rule COMPOSE SVC -> the rule of router SVC in upstream's file (blank when it has none)
router_rule() { [[ -f "$1" ]] && sed -nE "s/^[[:space:]]*- traefik\.http\.routers\.$2\.rule=(.*[^[:space:]])[[:space:]]*\$/\1/p" "$1" | head -n1; }
# hostname_rule SVC RULE -> RULE with its leading Host(`...`) replaced by the service's names
hostname_rule() {
    local rule=$2 hosts="" l n=0 rest
    for l in $(svc_labels "$1"); do hosts+="${hosts:+ || }Host(\`$l.$CF_ZONE_REF\`)"; n=$((n + 1)); done
    rest=$(sed -E 's/^Host\(`[^`]*`\)//' <<<"$rule")
    if (( n > 1 )) && [[ -n "$rest" ]]; then printf '(%s)%s' "$hosts" "$rest"; else printf '%s%s' "$hosts" "$rest"; fi
}
# hostname_label_line SVC RULE -> the override label line
hostname_label_line() { printf "      - 'traefik.http.routers.%s.rule=%s'\n" "$1" "$(hostname_rule "$1" "$2")"; }

# render_port_overrides ENVFILE -- WEBUI_PORT_* from SERVICE_PORTS; ports no longer overridden go back to upstream's
render_port_overrides() {
    local envf=$1 upenv prev e s k v
    upenv=$(upstream_env_file)
    prev=$(env_get "$envf" MS_PORT_OVERRIDES 2>/dev/null || true)
    for e in $prev; do
        s=${e%%=*}; map_get "${CFG[SERVICE_PORTS]:-}" "$s" >/dev/null && continue
        k=$(svc_port_key "$s"); v=$(env_get "$upenv" "$k" 2>/dev/null || true)
        [[ -n "$v" ]] && env_set "$envf" "$k" "$v" && log_info "LAN port of $s back to upstream's $v"
    done
    for e in ${CFG[SERVICE_PORTS]:-}; do
        k=$(svc_port_key "${e%%=*}")
        if env_get "$envf" "$k" >/dev/null 2>&1; then env_set "$envf" "$k" "${e#*=}"
        else log_warn "SERVICE_PORTS: ${e%%=*} has no $k in .env; ignored"; fi
    done
    env_set "$envf" MS_PORT_OVERRIDES "${CFG[SERVICE_PORTS]:-}"
}

# url_services -> "svc|hasrouter|portkey-present" for every enabled service with a hostname or a LAN port, sorted
url_services() {
    local compose="$FOLDER_FOR_YAML/docker-compose.yaml" envf="$FOLDER_FOR_YAML/.env" s r p
    while IFS= read -r s; do
        [[ -n "$s" ]] && svc_enabled "$s" || continue
        r=0; p=0
        if is_addon "$s"; then render_addon "$s" | grep -q "traefik.http.routers.$s.rule=" && r=1
        else [[ -n "$(router_rule "$compose" "$s")" ]] && r=1; fi
        env_get "$envf" "$(svc_port_key "$s")" >/dev/null 2>&1 && p=1
        (( r || p )) && printf '%s|%s|%s\n' "$s" "$r" "$p"
    done < <(all_services) | sort
}

hostname_problems() {   # names used by two services
    local -A owner=(); local row s r l
    while IFS='|' read -r s r _; do
        (( r )) || continue
        for l in $(svc_labels "$s"); do
            if [[ -n "${owner[$l]:-}" ]]; then printf '%s.%s is used by %s and %s\n' "$l" "$(tls_zone)" "${owner[$l]}" "$s"
            else owner[$l]=$s; fi
        done
    done < <(url_services)
    return 0
}

port_in_use_by() {   # port_in_use_by PORT [EXCEPT_KEY] -> the other .env key holding PORT
    local envf="$FOLDER_FOR_YAML/.env" k
    for k in $(env_keys "$envf"); do
        [[ "$k" == *PORT* && "$k" != "${2:-}" ]] || continue
        [[ "$(env_get "$envf" "$k" 2>/dev/null)" == "$1" ]] && { printf '%s' "$k"; return 0; }
    done
    return 1
}

cfg_urls() {
    section "Hostnames and LAN ports"
    resolve_runtime      # the Settings menu works on CFG; the folder globals are only set when an action runs
    [[ -f "$FOLDER_FOR_YAML/.env" ]] || { log_warn "Install first: the service list comes from the installed stack."; return 0; }
    local envf="$FOLDER_FOR_YAML/.env" z i row s r p pick v k other def
    z=$(tls_zone)
    log_info "Hostnames are subdomains of $z (the first one is used in links); ports are the LAN port on $(eff_local_ip)."
    while :; do
        local -a rows=(); mapfile -t rows < <(url_services)
        ct_refresh
        printf '\n   %3s  %-20s %-12s %-40s %s\n' "#" "Service" "State" "Hostnames (.$z)" "LAN port"
        for i in "${!rows[@]}"; do
            IFS='|' read -r s r p <<<"${rows[$i]}"
            local cl; cl=$(ct_label "$s"); cl=${cl%%|*}
            printf '   %3d  %-20s %s%-12s%s %-40s %s\n' $((i + 1)) "$s" "$(ct_colour "$cl")" "$cl" "$NC" \
                "$( (( r )) && svc_labels "$s" | paste -sd, - || echo -)$(map_get "${CFG[SERVICE_HOSTNAMES]:-}" "$s" >/dev/null && echo ' *')" \
                "$( (( p )) && env_get "$envf" "$(svc_port_key "$s")" 2>/dev/null || echo -)$(map_get "${CFG[SERVICE_PORTS]:-}" "$s" >/dev/null && echo ' *')"
        done
        printf '   (* = changed from the default)\n'
        ask pick "Service to change (number or name, Enter = done)" ""
        [[ -n "$pick" ]] || break
        s=""
        if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#rows[@]} )); then s=${rows[$((pick - 1))]%%|*}
        else for row in "${rows[@]}"; do [[ "${row%%|*}" == "$pick" ]] && s=$pick; done; fi
        [[ -n "$s" ]] || { log_warn "No service '$pick' in the list."; continue; }
        IFS='|' read -r _ r p <<<"$(printf '%s\n' "${rows[@]}" | grep "^$s|")"
        if (( r )); then
            def=$(svc_default_label "$s")
            while :; do
                ask v "Hostnames for $s, comma-separated (first = main; '-' = default '$def')" "$(svc_labels "$s" | paste -sd, -)"
                [[ "$v" == - || "$v" == "$def" ]] && { CFG[SERVICE_HOSTNAMES]=$(map_set "${CFG[SERVICE_HOSTNAMES]:-}" "$s" ""); break; }
                v_labels "$v" || { log_warn "Use names like tv or tv,sonarr (lowercase letters, digits, '-'; no dots)."; continue; }
                local old=${CFG[SERVICE_HOSTNAMES]:-}
                CFG[SERVICE_HOSTNAMES]=$(map_set "$old" "$s" "$v")
                if [[ -n "$(hostname_problems)" ]]; then log_warn "$(hostname_problems | head -n1)"; CFG[SERVICE_HOSTNAMES]=$old; continue; fi
                break
            done
            [[ "$s" == headscale ]] && log_warn "Changing Headscale's name changes its server_url; devices already joined must log in again."
        fi
        if (( p )); then
            k=$(svc_port_key "$s"); def=$(env_get "$(upstream_env_file)" "$k" 2>/dev/null || true)
            while :; do
                ask v "LAN port for $s ('-' = default ${def:-upstream})" "$(env_get "$envf" "$k" 2>/dev/null)"
                [[ "$v" == - || ( -n "$def" && "$v" == "$def" ) ]] && { CFG[SERVICE_PORTS]=$(map_set "${CFG[SERVICE_PORTS]:-}" "$s" ""); break; }
                v_port "$v" || { log_warn "A port is 1-65535."; continue; }
                if other=$(port_in_use_by "$v" "$k"); then log_warn "Port $v is already $other."; continue; fi
                CFG[SERVICE_PORTS]=$(map_set "${CFG[SERVICE_PORTS]:-}" "$s" "$v")
                break
            done
        fi
        log_ok "$s: $( (( r )) && svc_labels "$s" | paste -sd, - | sed "s/,/.$z, /g; s/\$/.$z/")$( (( p )) && printf ' port %s' "$(map_get "${CFG[SERVICE_PORTS]:-}" "$s" || env_get "$envf" "$k")") (Save + apply to use it)"
    done
    return 0
}

# -----------------------------------------------------------------------------
# URLS / PORTS / DNS -- read from the effective compose configuration (enabled services only)
# -----------------------------------------------------------------------------
# compose_service_facts YAML -> one line per service:
#   NAME|NETWORK_MODE|HOSTS(space-separated)|SSO(0/1)|PORTS(space-separated published/protocol)
compose_service_facts() {
    awk '
        function flushport() { if (pub != "") ports = ports (ports ? " " : "") pub "/" (proto ? proto : "tcp"); pub = ""; proto = "" }
        function flush() {
            flushport()
            if (svc != "") print svc "|" nm "|" hosts "|" sso "|" ports
            svc = ""; nm = ""; hosts = ""; sso = 0; ports = ""; sec = ""
        }
        /^services:[[:space:]]*$/ { insv = 1; next }
        insv && /^[^ ]/           { flush(); insv = 0; next }
        !insv                     { next }
        /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { flush(); svc = $1; sub(/:$/, "", svc); next }
        /^    [a-z_]+:/ {
            flushport(); sec = $1; sub(/:$/, "", sec)
            if (sec == "network_mode") { nm = $2; gsub(/"/, "", nm) }
            next
        }
        sec == "labels" && /^      traefik\.http\.routers\.[^.]+\.rule:/ {
            line = $0
            while (match(line, /Host\(`[^`]+`\)/)) {
                h = substr(line, RSTART + 6, RLENGTH - 8)
                if (index(" " hosts " ", " " h " ") == 0) hosts = hosts (hosts ? " " : "") h
                line = substr(line, RSTART + RLENGTH)
            }
            next
        }
        sec == "labels" && /^      traefik\.http\.routers\.[^.]+\.middlewares:/ && /authentik/ { sso = 1; next }
        sec == "ports" && /^      - /                 { flushport() }
        sec == "ports" && /^ +(- )?published:/        { v = $NF; gsub(/"/, "", v); pub = v; next }
        sec == "ports" && /^ +(- )?protocol:/         { proto = $NF; next }
        END { flush() }' <<<"$1"
}

# web_path SERVICE -> path of the web UI, for the LAN URL and the HTTPS hostname. Upstream's Traefik routers for
# these only match that path (plex: PathPrefix /web/; traefik: /api and /dashboard; headplane: /admin/), so the bare
# hostname is a 404.
# no_webui SERVICE -- runs a web server but has no page for people (Headscale's / is deliberately blank: API + clients)
no_webui() { [[ "$1" == headscale ]]; }
web_path() { case "$1" in plex) printf '/web/' ;; traefik) printf '/dashboard/' ;; headplane) printf '/admin/' ;; esac; }
# https_urls SERVICE "HOST..." -> "https://HOST/path ..." for each hostname
https_urls() { local h out=""; for h in $2; do out+="${out:+ }https://$h$(web_path "$1")"; done; printf '%s' "$out"; }

show_urls() {
    require_config; resolve_runtime; load_secrets
    local envf="$FOLDER_FOR_YAML/.env" ip yaml line name nm hosts sso ports var port url note z
    local -a rows=() other=() allhosts=()
    local -A claimed=()
    ip=$(eff_local_ip); z=$(tls_zone)
    [[ -f "$envf" ]] || die "No $envf yet: run Apply first."
    yaml=$(compose_run config 2>/dev/null) || die "docker compose config failed; run Apply to see why."
    log_step "URLs and ports (enabled services; host $ip)"
    while IFS='|' read -r name nm hosts sso ports; do
        [[ -n "$name" ]] || continue
        var="WEBUI_PORT_$(tr 'a-z-' 'A-Z_' <<<"$name")"
        port=$(env_get "$envf" "$var" 2>/dev/null || true)
        note=""
        [[ "$nm" == service:gluetun ]] && note="via VPN"
        (( sso )) && note+="${note:+, }Authentik login"
        no_webui "$name" && note+="${note:+, }no web page (API for clients/Headplane)"
        if [[ "$port" =~ ^[0-9]+$ ]]; then
            claimed[$port]=1
            url="http://$ip:$port$(web_path "$name")"
            rows+=("$name|$url|$(https_urls "$name" "$hosts")|$note")
        elif [[ -n "$hosts" ]]; then
            rows+=("$name|-|$(https_urls "$name" "$hosts")|$note")
        fi
        if [[ -n "$hosts" ]]; then local -a hl; read -ra hl <<<"$hosts"; allhosts+=("${hl[@]}"); fi
        [[ -n "$ports" ]] && other+=("$name|$ports")
    done < <(compose_service_facts "$yaml")
    if (( ${#rows[@]} )); then
        printf '\n  %s%-16s %-30s %s%s\n' "$B" "SERVICE" "LAN" "HTTPS (via Traefik)" "$NC"
        printf '%s\n' "${rows[@]}" | sort | while IFS='|' read -r name url hosts note; do
            printf '  %-16s %-30s %s%s\n' "$name" "$url" "${hosts:--}" "${note:+   ($note)}"
        done
    fi
    # published ports that are not a web UI above (VPN proxy, torrent port, Plex discovery, databases, ...)
    local p rest k v
    local -a extra=()
    local -A plabel=( [8888]="HTTP proxy" [8388]="Shadowsocks" [32410]="Plex discovery" [32412]="Plex discovery"
                      [32413]="Plex discovery" [32414]="Plex discovery" [32469]="Plex DLNA" [8324]="Plex companion"
                      [80]="HTTP->HTTPS" [443]="HTTPS" )
    while IFS='=' read -r k v; do      # name every port the .env defines (e.g. QBIT_PORT, WEBUI_PORT_HUNTARR)
        [[ "$v" =~ ^[0-9]+$ ]] || continue
        k=${k#WEBUI_PORT_}; k=${k,,}; k=${k//_/-}
        plabel[$v]=$k
    done < <(grep -E '^[A-Z0-9_]*PORT[A-Z0-9_]*=' "$envf" 2>/dev/null || true)
    for line in "${other[@]}"; do
        name=${line%%|*}; rest=""
        for p in ${line#*|}; do
            [[ -n "${claimed[${p%/*}]:-}" ]] && continue
            rest+="${rest:+, }$p${plabel[${p%/*}]:+ ${plabel[${p%/*}]}}"
        done
        [[ -n "$rest" ]] && extra+=("$name|$rest")
    done
    if (( ${#extra[@]} )); then
        printf '\n  %sOther published ports%s (host %s)\n' "$B" "$NC" "$ip"
        printf '%s\n' "${extra[@]}" | sort | while IFS='|' read -r name rest; do
            printf '  %-16s %s\n' "$name" "$rest" | fold -s -w 96 | sed '2,$s/^/                   /'
        done
    fi
    printf '\n  %sDNS%s\n' "$B" "$NC"
    if svc_enabled traefik && (( ${#allhosts[@]} )); then
        printf '  %d HTTPS hostname(s) under %s. One wildcard record covers them all:\n' "$(printf '%s\n' "${allhosts[@]}" | sort -u | grep -c .)" "$z"
        printf '    LAN DNS (Pi-hole, router, OPNsense Unbound host override):  *.%s  A  %s\n' "$z" "$ip"
        if [[ "${CFG[ACCESS_MODE]}" == internet ]]; then
            printf '    Public DNS (e.g. Cloudflare):  *.%s  A  <your public IP>, and forward TCP %s (HTTPS) to %s\n' \
                "$z" "$(env_get "$envf" REVERSE_PROXY_PORT_HTTPS 2>/dev/null || echo 443)" "$ip"
        fi
        printf '  Hostnames: %s\n' "$(printf '%s\n' "${allhosts[@]}" | sort -u | sed "s/\.$z\$//" | xargs)" | fold -s -w 110 | sed '2,$s/^/             /'
    else
        printf '  Traefik is not enabled: use the LAN URLs above (no DNS records needed).\n'
    fi
    return 0
}

# -----------------------------------------------------------------------------
# HOMEPAGE: services.yaml / docker.yaml generated from the enabled services
#   Files carrying HOMEPAGE_MARKER are rewritten on every apply; Homepage's own first-start samples are replaced
#   (kept once as *.orig); any other file is yours and left alone.
# -----------------------------------------------------------------------------
readonly HOMEPAGE_MARKER="# managed-by: mediastack-installer (delete this line to manage this file yourself)"
HOMEPAGE_GROUPS=( "Media|jellyfin plex audiobookshelf seerr tdarr"
                  "Downloads|qbittorrent sabnzbd"
                  "Library|sonarr radarr lidarr readarr whisparr mylar bazarr prowlarr filebot"
                  "Access & security|statusboard authentik traefik crowdsec headscale headplane tailscale gluetun"
                  "Tools|portainer grafana prometheus guacamole homarr heimdall chromium ddns-updater"
                  "Infrastructure|flaresolverr unpackerr postgresql valkey guacd authentic-worker tdarr-node" )
declare -A HOMEPAGE_DESC=( [statusboard]="Tailscale, VPN and CrowdSec status" [jellyfin]="Media server" [plex]="Media server" [audiobookshelf]="Audiobooks and podcasts"
    [seerr]="Requests" [tdarr]="Transcoding" [qbittorrent]="Torrent client (via VPN)" [sabnzbd]="Usenet client (via VPN)"
    [sonarr]="TV shows" [radarr]="Movies" [lidarr]="Music" [readarr]="Books" [whisparr]="Adult" [mylar]="Comics"
    [bazarr]="Subtitles" [prowlarr]="Indexers" [filebot]="File renaming" [authentik]="Single sign-on"
    [traefik]="Reverse proxy" [crowdsec]="Intrusion prevention" [headscale]="Tailnet control server (no web page; manage it in Headplane)"
    [headplane]="Headscale admin" [tailscale]="Tailnet exit node" [gluetun]="VPN for the download apps"
    [portainer]="Docker admin" [grafana]="Dashboards" [prometheus]="Metrics" [guacamole]="Remote desktop gateway"
    [homarr]="Dashboard" [heimdall]="Dashboard" [chromium]="Browser in a container" [ddns-updater]="Dynamic DNS"
    [flaresolverr]="Cloudflare solver for Prowlarr" [unpackerr]="Archive extraction" [postgresql]="Database"
    [valkey]="Cache" [guacd]="Guacamole daemon" [authentic-worker]="Authentik worker" [tdarr-node]="Transcode node" )
declare -A HOMEPAGE_ICON=( [statusboard]="mdi-monitor-dashboard" [seerr]="jellyseerr.png" [headplane]="headscale.png" [postgresql]="postgres.png"
    [valkey]="redis.png" [authentic-worker]="authentik.png" [tdarr-node]="tdarr.png" [guacd]="guacamole.png"
    [ddns-updater]="ddns-updater.png" )
# API widgets: service -> "widget type|internal port|vault token"
declare -A HOMEPAGE_WIDGET=( [sonarr]="sonarr|8989|SONARR_API_TOKEN" [radarr]="radarr|7878|RADARR_API_TOKEN"
    [lidarr]="lidarr|8686|LIDARR_API_TOKEN" [readarr]="readarr|8787|READARR_API_TOKEN" )

homepage_container() { case "$1" in authentic-worker) echo authentik-worker ;; *) echo "$1" ;; esac; }   # upstream container_name
homepage_title() { local s=$1; case "$s" in statusboard) echo "Status board" ;; qbittorrent) echo qBittorrent ;; sabnzbd) echo SABnzbd ;; ddns-updater) echo "DDNS Updater" ;;
    authentic-worker) echo "Authentik worker" ;; tdarr-node) echo "Tdarr node" ;; postgresql) echo PostgreSQL ;;
    crowdsec) echo CrowdSec ;; *) echo "${s^}" ;; esac; }

# LINK CHECKS (Homepage siteMonitor): each tile checks its own link. HTTPS links go to Traefik's fixed address on the
# stack network (the last one in DOCKER_SUBNET) through extra_hosts, so the check takes the browser's route (Traefik
# router, path, certificate, Authentik redirect) whatever the host's DNS knows, and whatever host port Traefik has.
link_checks_on() { svc_enabled homepage && [[ "${CFG[HOMEPAGE_LINK_CHECKS]:-yes}" == yes ]]; }
# cidr_last_host CIDR -> the highest usable IPv4 address (172.28.10.0/24 -> 172.28.10.254)
cidr_last_host() {
    local ip=${1%/*} bits=${1#*/} a b c d n
    [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] && (( bits <= 30 )) || return 1
    IFS=. read -r a b c d <<<"$ip"
    n=$(( (a << 24 | b << 16 | c << 8 | d) | ((1 << (32 - bits)) - 1) ))
    n=$(( n - 1 ))
    printf '%d.%d.%d.%d' $(( n >> 24 & 255 )) $(( n >> 16 & 255 )) $(( n >> 8 & 255 )) $(( n & 255 ))
}
traefik_fixed_ip() {   # needed by link checks, Audiobookshelf sign-in and Tailscale -> Headscale
    { link_checks_on || abs_oidc_on || { [[ "${CFG[TAILSCALE_CONTROL]:-}" == headscale ]] && svc_enabled headscale && svc_enabled tailscale; }; } \
        && svc_enabled traefik && cidr_last_host "$(env_get "$FOLDER_FOR_YAML/.env" DOCKER_SUBNET 2>/dev/null)"; }
# link_check_hostnames -> every HTTPS hostname label of the enabled services (and Authentik's, for its redirect)
link_check_hostnames() {
    local s r
    while IFS='|' read -r s r _; do (( r )) && svc_labels "$s"; done < <(url_services) | sort -u
}

# render_homepage_services FACTS -> services.yaml content
render_homepage_services() {
    local facts=$1 envf="$FOLDER_FOR_YAML/.env" ip g grp members s line nm hosts href port w wt wp wk host
    local -A F_NM=() F_HOSTS=() seen=()
    ip=$(eff_local_ip)
    while IFS='|' read -r s nm hosts _ _; do [[ -n "$s" ]] && { F_NM[$s]=$nm; F_HOSTS[$s]=$hosts; }; done <<<"$facts"
    printf '%s\n# Generated from the enabled services on every apply.\n' "$HOMEPAGE_MARKER"
    local -a groups=("${HOMEPAGE_GROUPS[@]}") other=()
    for s in "${!F_NM[@]}"; do
        local found=0
        for g in "${HOMEPAGE_GROUPS[@]}"; do in_list "$s" ${g#*|} && { found=1; break; }; done
        (( found )) || [[ "$s" == homepage || "$s" == traefik-certs-dumper ]] || other+=("$s")
    done
    (( ${#other[@]} )) && groups+=("Other|$(printf '%s\n' "${other[@]}" | sort | xargs)")
    for g in "${groups[@]}"; do
        grp=${g%%|*}; members=""
        for s in ${g#*|}; do [[ -n "${F_NM[$s]+x}" ]] && members+=" $s"; done
        [[ -n "$members" ]] || continue
        printf -- '- %s:\n' "$grp"
        for s in $members; do
            [[ -n "${seen[$s]:-}" ]] && continue; seen[$s]=1
            href=""
            if no_webui "$s"; then :
            elif svc_enabled traefik && [[ -n "${F_HOSTS[$s]}" ]]; then href=$(https_urls "$s" "${F_HOSTS[$s]%% *}")
            else
                port=$(env_get "$envf" "WEBUI_PORT_$(tr 'a-z-' 'A-Z_' <<<"$s")" 2>/dev/null || true)
                [[ "$port" =~ ^[0-9]+$ ]] && href="http://$ip:$port$(web_path "$s")"
            fi
            printf '    - %s:\n' "$(homepage_title "$s")"
            printf '        icon: %s\n' "${HOMEPAGE_ICON[$s]:-$s.png}"
            [[ -n "$href" ]] && printf '        href: %s\n' "$href"
            # link check: the tile's own link (HTTPS through Traefik, or the LAN address)
            [[ -n "$href" ]] && link_checks_on && printf '        siteMonitor: %s\n' "$href"
            printf '        description: %s\n' "${HOMEPAGE_DESC[$s]:-$s}"
            printf '        server: local\n        container: %s\n' "$(homepage_container "$s")"
            w=${HOMEPAGE_WIDGET[$s]:-}
            if [[ -n "$w" ]] && secret_is_set "${w##*|}"; then
                IFS='|' read -r wt wp wk <<<"$w"
                host=$s; [[ "${F_NM[$s]}" == service:gluetun ]] && host=gluetun
                printf '        widget:\n          type: %s\n          url: http://%s:%s\n          key: "{{HOMEPAGE_VAR_%s}}"\n' "$wt" "$host" "$wp" "$wk"
            fi
        done
    done
}

render_homepage_docker() { printf '%s\nlocal:\n  socket: /var/run/docker.sock\n' "$HOMEPAGE_MARKER"; }

# homepage_put NAME CONTENT -- write unless the file is the user's own
homepage_put() {
    local f="$FOLDER_FOR_DATA/homepage/$1" content=$2 tmp
    if [[ -f "$f" ]] && ! grep -qF "$HOMEPAGE_MARKER" "$f"; then
        # Homepage's first-start samples: "My First Group" services, comment-only docker.yaml
        if grep -q "My First Group" "$f" 2>/dev/null || ! grep -qvE '^[[:space:]]*(#.*)?$|^---' "$f" 2>/dev/null; then
            [[ -f "$f.orig" ]] || run cp -p "$f" "$f.orig"
        else
            log_info "Homepage $1 is your own (no marker line); left alone."
            return 0
        fi
    fi
    tmp=$(mktemp); printf '%s\n' "$content" >"$tmp"
    if ! cmp -s "$tmp" "$f"; then put_file "$tmp" "$f" 644; HOMEPAGE_CHANGED=1; fi
    rm -f "$tmp"
}

write_homepage_config() {
    svc_enabled homepage || return 0
    [[ -d "$FOLDER_FOR_DATA/homepage" ]] || return 0
    (( DRY_RUN )) && { log_info "[dry-run] would write Homepage services.yaml/docker.yaml"; return 0; }
    local yaml facts n
    yaml=$(compose_run config 2>/dev/null) || { log_warn "Homepage: compose config failed; services.yaml not updated"; return 0; }
    facts=$(compose_service_facts "$yaml")
    HOMEPAGE_CHANGED=0
    homepage_put services.yaml "$(render_homepage_services "$facts")"
    homepage_put docker.yaml "$(render_homepage_docker)"
    n=$(grep -c '^    - ' "$FOLDER_FOR_DATA/homepage/services.yaml" 2>/dev/null || echo 0)
    (( HOMEPAGE_CHANGED )) && log_ok "Homepage: $n services listed (status from Docker; API widgets where the vault has the key)"
    return 0
}
HOMEPAGE_CHANGED=0

print_summary() {
    local ip z; ip=$(eff_local_ip); z=$(tls_zone)
    log_step "Done"
    [[ -f "$FOLDER_FOR_YAML/.env" ]] || return 0
    ( show_urls ) || true
    if svc_enabled traefik && [[ "${CFG[CERT_MODE]}" == selfsigned ]]; then
        printf '\n  Self-signed: import %s/ca.crt on your devices (and point *.%s at %s in your DNS).\n' "$(tls_dir)" "$z" "$ip"
    fi
    if svc_enabled authentik && svc_enabled traefik; then
        printf '\n  Authentik: sign in at https://auth.%s as akadmin. A new Authentik gets the password stored as\n' "$z"
        printf '  AUTHENTIK_BOOTSTRAP_PASSWORD (Secrets -> 4 to reveal); for an existing one use Post-install helpers -> 3.\n'
    fi
    if svc_enabled tailscale && [[ "${CFG[TAILSCALE_CONTROL]}" == tailscale ]]; then
        printf '  Tailscale: approve the advertised routes / exit node for "exit-node" in the Tailscale admin console.\n'
    fi
    printf '\n  Manage later with: sudo %s   (log: %s)\n' "$MS_INSTALL_BIN" "${LOG_FILE:-n/a}"
}

# -----------------------------------------------------------------------------
# SECRETS MENU
# -----------------------------------------------------------------------------
secrets_status() {
    local k st
    printf '\n  Store: %s  backend: %s  mode: %s\n\n' "$SECRETS_FILE" "$(secrets_file_backend)" "${CFG[SECRETS_MODE]}"
    for k in "${SECRET_KEYS[@]}"; do
        if secret_is_set "$k"; then st="${G}set${NC}"
        elif [[ "${SECRETS[$k]:-}" == "$SECRET_UNSET" ]]; then st="${Y}placeholder${NC}"
        else st="${D}empty${NC}"; fi
        in_list "$k" "${SECRET_GENERATED[@]}" && st+=" ${D}(generated)${NC}"
        printf '  %-26s %s\n' "$k" "$st"
    done
}

secret_change() {
    local k v
    ask k "Secret name" ""
    in_list "$k" "${SECRET_KEYS[@]}" || { log_warn "Unknown key '$k'"; return 0; }
    if [[ "$k" == POSTGRESQL_PASSWORD ]]; then
        helper_prereq
        [[ -f "$FOLDER_FOR_DATA/postgresql/PG_VERSION" ]] && [[ -z "$(docker ps -q --filter "name=^${PG_CONTAINER}$")" ]] \
            && die "PostgreSQL is initialised but not running; start the stack first so the role password can be changed in-database."
    fi
    if in_list "$k" "${SECRET_GENERATED[@]}" && confirm "Generate a new random value for $k?" y; then
        case "$k" in POSTGRESQL_PASSWORD) v=$(gen_hex 24) ;; AUTHENTIK_SECRET_KEY) v=$(gen_hex 48) ;; *) v=$(gen_hex 16) ;; esac
    else
        ask_secret v "New value for $k (Enter cancels)"
        [[ -n "$v" ]] || { log_info "Unchanged"; return 0; }
    fi
    if [[ "$k" == POSTGRESQL_PASSWORD && -f "$FOLDER_FOR_DATA/postgresql/PG_VERSION" ]]; then
        printf "ALTER ROLE \"%s\" WITH PASSWORD '%s';\n" "$PG_USER" "${v//\'/\'\'}" | pg_sql postgres \
            || die "ALTER ROLE failed; password unchanged."
        log_ok "Database role password changed"
    fi
    SECRETS[$k]=$v
    save_secrets
    [[ "$k" == AUTHENTIK_SECRET_KEY ]] && log_warn "Changing AUTHENTIK_SECRET_KEY logs out all Authentik sessions."
    log_info "Run Apply (menu 5) so containers pick up the new value."
}

secret_reveal() {
    local k; ask k "Secret name to reveal" ""
    in_list "$k" "${SECRET_KEYS[@]}" || { log_warn "Unknown key"; return 0; }
    confirm_typed REVEAL || { log_info "Cancelled"; return 0; }
    printf '  %s=%s\n' "$k" "${SECRETS[$k]:-}"
    _log_file AUDIT "secret revealed on screen: $k"
}

secret_export() {
    log_warn "This prints ALL secrets in plaintext (KEY=VALUE) for an offline backup."
    confirm_typed EXPORT || { log_info "Cancelled"; return 0; }
    local k; for k in "${SECRET_KEYS[@]}"; do printf '%s=%s\n' "$k" "${SECRETS[$k]:-}"; done
    _log_file AUDIT "all secrets exported to screen"
}

secret_import_file() {
    local f k v n=0 line
    ask f "Path to KEY=VALUE file" ""
    [[ -f "$f" ]] || { log_warn "Not found: $f"; return 0; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
        k=${BASH_REMATCH[1]}; v=${BASH_REMATCH[2]}
        in_list "$k" "${SECRET_KEYS[@]}" || continue
        SECRETS[$k]=$v; n=$((n + 1))
    done <"$f"
    save_secrets
    log_ok "Imported $n secret(s). Delete the plaintext file: shred -u $f"
}

secrets_init_menu() { resolve_runtime; secrets_init; }

menu_secrets() {
    require_config; load_secrets
    while :; do
        printf '\n  %sSecrets%s\n' "$B" "$NC"
        printf '  1) Status (names only)\n  2) Set / change a secret\n  3) Prompt for missing secrets\n'
        printf '  4) Reveal one secret\n  5) Export all (plaintext backup)\n  6) Import from KEY=VALUE file\n'
        printf '  7) Re-encrypt with current backend (%s)\n  0) Back\n' "$(secrets_backend_resolve)"
        local ch; read -rp "  Choice: " ch || return 0
        case "$ch" in
            1) secrets_status ;;
            2) menu_action secret_change; SECRETS_LOADED=0; load_secrets ;;
            3) menu_action secrets_init_menu; SECRETS_LOADED=0; load_secrets ;;
            4) secret_reveal ;;
            5) secret_export ;;
            6) secret_import_file ;;
            7) menu_action save_secrets ;;
            0) return 0 ;;
            *) printf '  %sInvalid choice%s\n' "$R" "$NC" ;;
        esac
    done
}

# -----------------------------------------------------------------------------
# UNINSTALL / ENGINE PURGE
# -----------------------------------------------------------------------------
uninstall_stack() {
    require_config; resolve_runtime; load_secrets
    log_step "Uninstall MediaStack (stack only)"
    local p
    stack_down_if_running
    for p in "$FOLDER_FOR_YAML" "$FOLDER_FOR_DATA" "$FOLDER_FOR_MEDIA"; do
        safe_path "$p" || die "Refusing: unsafe path '$p' in config."
    done
    printf '  This will:\n'
    printf '   - docker compose down: remove %s containers, networks, named volumes, images\n' "$PROJECT_NAME"
    printf '   - delete compose folder  %s\n' "$FOLDER_FOR_YAML"
    printf '   - delete app data folder %s  (all app settings and databases; storage: %s)\n' "$FOLDER_FOR_DATA" "$(storage_desc DATA)"
    printf '   - unmount and remove the fstab entries of installer-managed shares\n'
    printf '  It will NOT touch the media library, Docker Engine, or other containers unless asked below.\n\n'
    confirm_typed UNINSTALL || { log_info "Cancelled"; return 0; }
    if docker_up && [[ -f "$FOLDER_FOR_YAML/docker-compose.yaml" ]]; then
        run_logged compose_run down --volumes --remove-orphans --rmi all || log_warn "compose down reported errors"
    elif docker_up; then
        local ids; ids=$(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT_NAME")
        [[ -n "$ids" ]] && run docker rm -f $ids
    fi
    wipe_path "$FOLDER_FOR_YAML"
    wipe_path "$FOLDER_FOR_DATA"
    log_ok "Stack, compose folder and app data removed"

    printf '\n  Media library: %s (%s)\n' "$FOLDER_FOR_MEDIA" "$(storage_desc MEDIA)"
    is_remote MEDIA && log_warn "Deleting the media library here deletes the files ON THE SHARE."
    if [[ -d "$FOLDER_FOR_MEDIA" ]] && is_tty && confirm "Delete the media library too?" n; then
        if confirm_typed DELETE-MEDIA; then wipe_path "$FOLDER_FOR_MEDIA"; log_ok "Media library deleted"
        else log_info "Media kept"; fi
    else
        log_info "Media kept"
    fi
    storage_release MEDIA
    storage_release DATA
    if [[ -f "$MS_DROPIN_DIR/mediastack-mounts.conf" ]]; then
        run rm -f "$MS_DROPIN_DIR/mediastack-mounts.conf"; run systemctl daemon-reload 2>/dev/null || true
    fi
    CFG[CERT_MODE]=letsencrypt; cert_units     # removes the certificate timer/watcher
    set_svc_state statusboard removed 2>/dev/null || true; requests_units
    cert_push_remove
    if id "${CFG[SERVICE_USER]}" >/dev/null 2>&1 && confirm "Remove service account '${CFG[SERVICE_USER]}'?" n; then
        run userdel "${CFG[SERVICE_USER]}" || true
        getent group "${CFG[SERVICE_USER]}" >/dev/null && run groupdel "${CFG[SERVICE_USER]}" || true
    fi
    if confirm "Remove installer config + encrypted secrets ($MS_CONF_DIR) and state? (keep them to reinstall with the same passwords)" n; then
        run rm -rf -- "$MS_CONF_DIR" "$MS_STATE_DIR"
        [[ "$SCRIPT_PATH" != "$MS_INSTALL_BIN" ]] && run rm -f "$MS_INSTALL_BIN"
        log_ok "Installer config, secrets and state removed"
    else
        run rm -f "$MS_STATE_DIR/deployed_ref" "$MS_STATE_DIR/deployed_domain"
        log_info "Config and secrets kept in $MS_CONF_DIR"
    fi
    log_ok "Uninstall complete"
}

purge_docker_engine() {
    log_step "Purge Docker Engine (host-wide)"
    if docker_up; then
        local others
        others=$(docker ps -a --format '{{.Names}}\t{{.Label "com.docker.compose.project"}}' | awk -F'\t' -v p="$PROJECT_NAME" '$2 != p {print $1}')
        if [[ -n "$others" ]]; then
            log_warn "These NON-MediaStack containers will also be destroyed:"
            printf '%s\n' "$others" | sed 's/^/      /'
        fi
        printf '  Images: %s   Volumes: %s\n' "$(docker images -q | wc -l)" "$(docker volume ls -q | wc -l)"
    fi
    printf '  This removes Docker CE packages, /var/lib/docker, /var/lib/containerd and the Docker apt repo.\n'
    printf '  ALL containers, images and volumes on this host are destroyed. Bind-mounted folders are not.\n\n'
    confirm_typed PURGE-DOCKER || { log_info "Cancelled"; return 0; }
    if docker_up; then
        local ids; ids=$(docker ps -aq)
        [[ -n "$ids" ]] && run docker rm -f $ids
    fi
    run systemctl stop docker docker.socket containerd 2>/dev/null || true
    run_logged apt-get purge -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras || true
    run_logged apt-get autoremove -y || true
    run rm -rf /var/lib/docker /var/lib/containerd
    run rm -f /etc/apt/sources.list.d/docker.list /etc/apt/sources.list.d/docker.sources /etc/apt/keyrings/docker.asc
    log_ok "Docker Engine purged"
}

menu_uninstall() {
    printf '\n  %sUninstall%s\n  1) MediaStack stack only (keeps Docker Engine)\n  2) Docker Engine purge (host-wide, separate confirmation)\n  0) Back\n' "$B" "$NC"
    local ch; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) menu_action uninstall_stack ;;
        2) menu_action purge_docker_engine ;;
    esac
}

# -----------------------------------------------------------------------------
# CONTAINERS: one at a time (restart / stop / start / recreate / logs) and the shared service picker
# -----------------------------------------------------------------------------
declare -A CT_STATE=() CT_STATUS=()
# ct_refresh -- container state (running/exited/...) and Docker's status text ("Up 2 hours (healthy)") by name
ct_refresh() {
    CT_STATE=(); CT_STATUS=()
    local n st tx
    while IFS=$'\t' read -r n st tx; do [[ -n "$n" ]] && { CT_STATE[$n]=$st; CT_STATUS[$n]=$tx; }; done \
        < <(docker ps -a --format '{{.Names}}\t{{.State}}\t{{.Status}}' 2>/dev/null || true)
}
# ct_label SVC -> "state|uptime" (state: healthy, running, unhealthy, starting, restarting, stopped, created,
#   not created, disabled, removed)
ct_label() {
    local s=$1 st tx up=""
    case "$(eff_state "$s" 2>/dev/null)" in disabled) echo "disabled|"; return ;; removed) echo "removed|"; return ;; esac
    st=${CT_STATE[$s]:-}; tx=${CT_STATUS[$s]:-}
    [[ -n "$st" ]] || { echo "not created|"; return; }
    case "$st" in
        running)
            case "$tx" in *"(healthy)"*) st=healthy ;; *"(unhealthy)"*) st=unhealthy ;; *"(health: starting)"*) st=starting ;; esac
            up=$(sed -E 's/^Up //; s/ \(.*\)$//' <<<"$tx") ;;
        exited|dead) st=stopped; up=$(sed -nE 's/^Exited \([0-9]+\) (.*)$/\1/p' <<<"$tx") ;;
    esac
    echo "$st|$up"
}
ct_colour() {
    case "$1" in healthy|running) printf '%s' "$G" ;; unhealthy|stopped|restarting) printf '%s' "$R" ;;
        starting|created|"not created") printf '%s' "$Y" ;; *) printf '%s' "$D" ;; esac
}
# ct_dependents SVC -> enabled services that run inside SVC's network (network_mode: service:SVC, upstream or override)
ct_dependents() {
    local f s
    for f in "$FOLDER_FOR_YAML/docker-compose.yaml" "$FOLDER_FOR_YAML/docker-compose.override.yaml"; do
        [[ -f "$f" ]] || continue
        awk -v t="$1" '
            /^services:/ {in_s = 1; next}
            in_s && /^[^ #]/ {in_s = 0}
            in_s && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ {s = $1; sub(/:$/, "", s)}
            in_s && /^    network_mode:/ {v = $0; gsub(/["'\'' ]/, "", v); if (v == "network_mode:service:" t) print s}' "$f"
    done | sort -u | while read -r s; do if [[ -n "$s" ]] && svc_enabled "$s"; then echo "$s"; fi; done
    return 0
}

# pick_service VAR PROMPT [all|enabled] -- alphabetical numbered list with live state; number or name; blank = none
#   all = enabled + disabled services (removed ones have no container); enabled = running set only
pick_service() {
    local __ps_var=$1 __ps_prompt=$2 __ps_which=${3:-enabled} __ps_s __ps_i __ps_lab __ps_st __ps_up __ps_note __ps_pick
    local -a __ps_svcs=()
    local -A __ps_vpn=()
    ct_refresh
    while IFS= read -r __ps_s; do
        [[ -n "$__ps_s" ]] || continue
        case "$(eff_state "$__ps_s" 2>/dev/null)" in on) ;; disabled) [[ "$__ps_which" == all ]] || continue ;; *) continue ;; esac
        __ps_svcs+=("$__ps_s")
    done < <(all_services | sort -u)
    while IFS= read -r __ps_s; do [[ -n "$__ps_s" ]] && __ps_vpn[$__ps_s]=1; done < <(ct_dependents gluetun 2>/dev/null)
    printf '\n   %3s  %-22s %-12s %-16s %s\n' "#" "Service" "State" "Up / stopped" ""
    for __ps_i in "${!__ps_svcs[@]}"; do
        __ps_s=${__ps_svcs[$__ps_i]}; __ps_lab=$(ct_label "$__ps_s"); __ps_st=${__ps_lab%%|*}; __ps_up=${__ps_lab#*|}
        __ps_note=""; [[ -n "${__ps_vpn[$__ps_s]:-}" ]] && __ps_note="via VPN"
        [[ "$__ps_s" == gluetun ]] && __ps_note="VPN for ${#__ps_vpn[@]} app(s)"
        printf '   %3d  %-22s %s%-12s%s %-16s %s\n' $((__ps_i + 1)) "$__ps_s" "$(ct_colour "$__ps_st")" "$__ps_st" "$NC" "${__ps_up:0:16}" "$__ps_note"
    done
    while :; do
        read -rp "  $__ps_prompt (number or name, Enter = back): " __ps_pick || __ps_pick=""
        __ps_pick=${__ps_pick// /}
        [[ -z "$__ps_pick" ]] && { printf -v "$__ps_var" '%s' ""; return 1; }
        if [[ "$__ps_pick" =~ ^[0-9]+$ ]] && (( __ps_pick >= 1 && __ps_pick <= ${#__ps_svcs[@]} )); then
            printf -v "$__ps_var" '%s' "${__ps_svcs[$((__ps_pick - 1))]}"; return 0
        fi
        for __ps_s in "${__ps_svcs[@]}"; do [[ "$__ps_s" == "$__ps_pick" ]] && { printf -v "$__ps_var" '%s' "$__ps_s"; return 0; }; done
        log_warn "No '$__ps_pick' in the list."
    done
}

# ct_action ACTION SVC -- restart | stop | start | recreate | logs [N] | follow
ct_action() {
    local a=$1 s=$2 n=${3:-100} deps st i
    require_config; resolve_runtime; load_secrets
    docker_up || die "Docker is not running."
    svc_exists "$s" || die "Unknown service '$s'."
    case "$a" in
        logs)   docker logs --tail "$n" --timestamps "$s" 2>&1 | sed 's/^/  /'; return 0 ;;
        follow) log_info "Following $s's log; Ctrl-C returns to the menu."
                trap ':' INT; docker logs -f --tail 50 "$s" 2>&1 || true; trap - INT; return 0 ;;
    esac
    [[ "$(eff_state "$s")" == on ]] || die "$s is $(eff_state "$s") (Settings -> 7 to turn it on, then Apply)."
    deps=$(ct_dependents "$s" | xargs)
    if [[ -n "$deps" && "$a" != start ]]; then
        log_warn "$(wc -w <<<"$deps") app(s) run inside $s's network and lose it during this: $deps"
        is_tty && ! (( ASSUME_YES )) && { confirm "$(tr '[:lower:]' '[:upper:]' <<<"${a:0:1}")${a:1} $s and those apps?" y || { log_info "Cancelled"; return 0; }; }
    fi
    case "$a" in
        restart)
            log_step "Restarting $s${deps:+ and the apps in its network}"
            run_logged compose_run restart "$s"
            # apps sharing its network keep a dead network namespace: restart them once it is back
            if [[ -n "$deps" ]]; then ct_wait_up "$s" 120; run_logged compose_run restart $deps; fi ;;
        stop)
            log_step "Stopping $s${deps:+ and the apps in its network}"
            [[ -n "$deps" ]] && run_logged compose_run stop $deps
            run_logged compose_run stop "$s" ;;
        start)
            log_step "Starting $s"
            run_logged compose_run up -d --no-deps "$s"
            if [[ -n "$deps" ]]; then ct_wait_up "$s" 120; log_info "Starting the apps in its network: $deps"; run_logged compose_run up -d --no-deps $deps; fi ;;
        recreate)
            log_step "Recreating $s${deps:+ and the apps in its network}"
            run_logged compose_run up -d --no-deps --force-recreate "$s"
            if [[ -n "$deps" ]]; then ct_wait_up "$s" 120; run_logged compose_run up -d --no-deps --force-recreate $deps; fi ;;
        *) die "Unknown action '$a' (restart|stop|start|recreate|logs|follow)" ;;
    esac
    ct_refresh
    for i in $s $deps; do st=$(ct_label "$i"); log_info "$(printf '%-20s %s' "$i" "${st%%|*}")"; done
}

# ct_wait_up SVC SECONDS -- until running (and healthy when it has a health check)
ct_wait_up() {
    local i st
    for (( i = 0; i < $2; i += 3 )); do
        st=$(docker inspect -f '{{.State.Status}}{{if .State.Health}}/{{.State.Health.Status}}{{end}}' "$1" 2>/dev/null || true)
        [[ "$st" == running || "$st" == running/healthy ]] && return 0
        sleep 3
    done
    log_warn "$1 is not up after $2 s ($st); continuing."
}

# menu_prep -- the menus run in the main shell, where the stack's folders are only set once an action ran
menu_prep() {
    [[ -f "$CONF_FILE" ]] || { log_warn "Not installed yet (no $CONF_FILE): run the full install first."; return 1; }
    load_config; resolve_runtime
    docker_up || { log_warn "Docker is not running."; return 1; }
}

menu_containers() {
    local s ch n
    menu_prep || return 0
    while :; do
        printf '\n  %sContainers%s (one at a time; R in the main menu restarts all)\n' "$B" "$NC"
        pick_service s "Container" all || return 0
        printf '\n  %s%s%s: 1) Restart  2) Stop  3) Start  4) Recreate  5) Logs  6) Follow logs  0) Back\n' "$B" "$s" "$NC"
        read -rp "  Choice: " ch || return 0
        case "$ch" in
            1) menu_action ct_action restart "$s" ;;
            2) menu_action ct_action stop "$s" ;;
            3) menu_action ct_action start "$s" ;;
            4) menu_action ct_action recreate "$s" ;;
            5) read -rp "  Lines [100]: " n || n=""; [[ "$n" =~ ^[0-9]+$ ]] || n=100; menu_action ct_action logs "$s" "$n" ;;
            6) menu_action ct_action follow "$s" ;;
        esac
    done
}

# -----------------------------------------------------------------------------
# AUTOMATIC UPDATES: a systemd timer runs Apply with pull (new images, containers recreated only where the image
# changed, the managed override and Gluetun's app order kept), then removes unused old images.
# -----------------------------------------------------------------------------
readonly UNIT_UPDATE="mediastack-update"
auto_update_state() { printf '%s/auto-update.last' "$MS_STATE_DIR"; }
v_autoupd() { [[ "$1" =~ ^(off|daily|weekly)$ ]]; }
v_hhmm()    { [[ "$1" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; }
v_dow()     { [[ "$1" =~ ^(Mon|Tue|Wed|Thu|Fri|Sat|Sun)$ ]]; }
v_svclist() { [[ -z "$1" || "$1" =~ ^[a-z0-9-]+([[:space:]]+[a-z0-9-]+)*$ ]]; }

auto_update_calendar() {
    case "${CFG[AUTO_UPDATE]:-off}" in
        daily)  printf '*-*-* %s:00' "${CFG[AUTO_UPDATE_TIME]:-04:17}" ;;
        weekly) printf '%s *-*-* %s:00' "${CFG[AUTO_UPDATE_DAY]:-Sun}" "${CFG[AUTO_UPDATE_TIME]:-04:17}" ;;
    esac
}
auto_update_desc() {
    case "${CFG[AUTO_UPDATE]:-off}" in
        off)    echo "off" ;;
        daily)  echo "daily at ${CFG[AUTO_UPDATE_TIME]:-04:17}" ;;
        weekly) echo "weekly, ${CFG[AUTO_UPDATE_DAY]:-Sun} at ${CFG[AUTO_UPDATE_TIME]:-04:17}" ;;
    esac
}

update_units() {
    local ud=${MS_UNIT_DIR:-/etc/systemd/system} svc timer cal chg=0
    command -v systemctl >/dev/null 2>&1 || return 0
    cal=$(auto_update_calendar)
    if [[ -z "$cal" ]]; then
        if [[ -f "$ud/$UNIT_UPDATE.timer" ]]; then
            run systemctl disable --now "$UNIT_UPDATE.timer" 2>/dev/null || true
            run rm -f "$ud/$UNIT_UPDATE.timer" "$ud/$UNIT_UPDATE.service"
            run systemctl daemon-reload 2>/dev/null || true
            log_ok "Automatic updates off ($UNIT_UPDATE.timer removed)"
        fi
        return 0
    fi
    svc="[Unit]
Description=mediastack-installer: update container images (Apply with pull)
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$MS_INSTALL_BIN --auto-update --yes
TimeoutStartSec=3h"
    timer="[Unit]
Description=mediastack-installer: automatic container updates ($(auto_update_desc))

[Timer]
OnCalendar=$cal
RandomizedDelaySec=10min
Persistent=true

[Install]
WantedBy=timers.target"
    if [[ "$(cat "$ud/$UNIT_UPDATE.service" 2>/dev/null)" != "$svc" ]]; then printf '%s\n' "$svc" | write_file "$ud/$UNIT_UPDATE.service" 644 root:root; chg=1; fi
    if [[ "$(cat "$ud/$UNIT_UPDATE.timer" 2>/dev/null)" != "$timer" ]]; then printf '%s\n' "$timer" | write_file "$ud/$UNIT_UPDATE.timer" 644 root:root; chg=1; fi
    if (( chg )); then
        run systemctl daemon-reload
        run systemctl enable "$UNIT_UPDATE.timer"
        run systemctl restart "$UNIT_UPDATE.timer"
        log_ok "Automatic updates: $(auto_update_desc) ($UNIT_UPDATE.timer)"
    elif ! systemctl is-active --quiet "$UNIT_UPDATE.timer" 2>/dev/null; then
        run systemctl enable --now "$UNIT_UPDATE.timer"
    fi
    return 0
}

# auto_update_next -> when the timer fires next (blank when off / unknown)
auto_update_next() {
    command -v systemctl >/dev/null 2>&1 || return 0
    systemctl show "$UNIT_UPDATE.timer" -p NextElapseUSecRealtime --value 2>/dev/null | grep -v '^n/a$' || true
}

auto_update_write_state() {   # result changed-images detail
    local f; f=$(auto_update_state)
    (( DRY_RUN )) && return 0
    install -d -m 755 "$(dirname "$f")"
    printf 'time=%s\nresult=%s\nupdated=%s\ndetail=%s\nlog=%s\n' "$(date '+%F %T')" "$1" "$2" "$3" "${LOG_FILE:-}" >"$f"
}

# auto_update -- the timer's job (also "Run an update now")
auto_update() {
    require_config; resolve_runtime; load_secrets
    local rc=0 t0 n=0 reclaimed=""
    t0=$(date +%s)
    log_step "Automatic update ($(auto_update_desc))"
    [[ -n "${CFG[AUTO_UPDATE_EXCLUDE]:-}" ]] && log_info "Not updated (excluded): ${CFG[AUTO_UPDATE_EXCLUDE]}"
    PULL_EXCLUDE=${CFG[AUTO_UPDATE_EXCLUDE]:-}; PULL_REPORT=$(mktemp)
    ( stack_apply pull ) || rc=$?
    local upd; upd=$(xargs <"$PULL_REPORT" 2>/dev/null || true); n=$(wc -w <<<"$upd")
    rm -f "$PULL_REPORT"; PULL_EXCLUDE=""; PULL_REPORT=""
    if (( rc != 0 )); then
        auto_update_write_state failed "$upd" "Apply ended with rc=$rc after $(( $(date +%s) - t0 ))s"
        log_error "Automatic update failed (rc=$rc); see $LOG_FILE"
        return "$rc"
    fi
    if [[ "${CFG[AUTO_UPDATE_PRUNE]:-yes}" == yes ]] && ! (( DRY_RUN )); then
        reclaimed=$(docker image prune -f 2>/dev/null | sed -n 's/^Total reclaimed space: //p')
        [[ -n "$reclaimed" ]] && log_ok "Old images removed ($reclaimed freed)"
    fi
    auto_update_write_state ok "$upd" "${n:-0} image(s) updated in $(( $(date +%s) - t0 ))s${reclaimed:+; $reclaimed freed}"
    log_ok "Automatic update done: ${n:-0} image(s) updated"
}

auto_update_last_line() {
    local f; f=$(auto_update_state)
    [[ -f "$f" ]] || { echo "never run"; return 0; }
    printf '%s %s: %s' "$(sed -n 's/^time=//p' "$f")" "$(sed -n 's/^result=//p' "$f")" "$(sed -n 's/^detail=//p' "$f")"
}

menu_auto_update() {
    menu_prep || return 0
    local ch v s ex
    while :; do
        printf '\n  %sAutomatic updates%s\n' "$B" "$NC"
        printf '   Schedule      %s\n' "$(auto_update_desc)"
        [[ "${CFG[AUTO_UPDATE]:-off}" != off ]] && printf '   Next run      %s\n' "$(auto_update_next || true)"
        printf '   Last run      %s\n' "$(auto_update_last_line)"
        [[ -f "$(auto_update_state)" ]] && [[ -n "$(sed -n 's/^updated=//p' "$(auto_update_state)")" ]] && \
            printf '                 updated: %s\n' "$(sed -n 's/^updated=//p' "$(auto_update_state)")" | fold -s -w 110 | sed '2,$s/^/                 /'
        printf '   Not updated   %s\n' "${CFG[AUTO_UPDATE_EXCLUDE]:-none}"
        printf '   Old images    %s\n' "$([[ "${CFG[AUTO_UPDATE_PRUNE]:-yes}" == yes ]] && echo "removed after each update" || echo kept)"
        printf '\n   1) Schedule   2) Services not to update   3) Remove old images on/off\n'
        printf '   4) Update now   5) Last update log   0) Back\n'
        read -rp "  Choice: " ch || return 0
        case "$ch" in
            1) ask_valid "CFG[AUTO_UPDATE]" "Automatic updates (off/daily/weekly)" "${CFG[AUTO_UPDATE]:-off}" v_autoupd "off, daily or weekly"
               if [[ "${CFG[AUTO_UPDATE]}" != off ]]; then
                   [[ "${CFG[AUTO_UPDATE]}" == weekly ]] && ask_valid "CFG[AUTO_UPDATE_DAY]" "Day (Mon..Sun)" "${CFG[AUTO_UPDATE_DAY]:-Sun}" v_dow "Mon, Tue, Wed, Thu, Fri, Sat or Sun"
                   ask_valid "CFG[AUTO_UPDATE_TIME]" "Time (HH:MM, 24 h; containers restart, so pick a quiet hour)" "${CFG[AUTO_UPDATE_TIME]:-04:17}" v_hhmm "HH:MM"
               fi
               save_config; menu_action update_units ;;
            2) log_info "Pick a service to add it to, or take it off, the list of services that keep their current image."
               while pick_service s "Service to toggle" enabled; do
                   ex=" ${CFG[AUTO_UPDATE_EXCLUDE]:-} "
                   if [[ "$ex" == *" $s "* ]]; then ex=${ex/ $s / }; log_ok "$s: updated again"; else ex+="$s "; log_ok "$s: not updated"; fi
                   CFG[AUTO_UPDATE_EXCLUDE]=$(xargs -n1 <<<"$ex" | sort -u | xargs)
                   printf '   Not updated: %s\n' "${CFG[AUTO_UPDATE_EXCLUDE]:-none}"
               done
               save_config ;;
            3) [[ "${CFG[AUTO_UPDATE_PRUNE]:-yes}" == yes ]] && CFG[AUTO_UPDATE_PRUNE]=no || CFG[AUTO_UPDATE_PRUNE]=yes; save_config ;;
            4) confirm "Update now? Containers with a new image restart (a few minutes)." y && menu_action auto_update ;;
            5) v=$(sed -n 's/^log=//p' "$(auto_update_state)" 2>/dev/null); [[ -f "$v" ]] && ${PAGER:-less} "$v" || log_info "No update log yet." ;;
            0|q) return 0 ;;
        esac
    done
}

# -----------------------------------------------------------------------------
# LOGS MENU
# -----------------------------------------------------------------------------
menu_logs() {
    printf '\n  %sLogs%s\n  1) List installer run logs\n  2) View previous run installer log\n  3) Container logs\n  0) Back\n' "$B" "$NC"
    local ch s n; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) ls -1t "$MS_LOG_DIR"/installer-*.log 2>/dev/null | head -n "$LOG_KEEP" | sed 's/^/  /' ;;
        2) local f; f=$(ls -1t "$MS_LOG_DIR"/installer-*.log 2>/dev/null | sed -n 2p); [[ -n "$f" ]] && ${PAGER:-less} "$f" ;;
        3) menu_prep || return 0
           pick_service s "Container whose log to show" all || return 0
           ask n "Lines" "100"; [[ "$n" =~ ^[0-9]+$ ]] || n=100
           menu_action show_logs "$n" "$s" ;;
    esac
}

# -----------------------------------------------------------------------------
# SETTINGS FROM THE CLI (--show-config, --set KEY VALUE)
# -----------------------------------------------------------------------------
declare -A CONF_HELP=(
    [FOLDER_FOR_MEDIA]="media library + downloads (share mountpoint when remote)"
    [FOLDER_FOR_DATA]="app configs + databases"
    [FOLDER_FOR_YAML]="compose file, .env, templates, wrappers (local)"
    [DOMAIN]="domain for app hostnames"
    [CLOUDFLARE_DNS_ZONE]="hostname base in Traefik labels; Cloudflare zone for letsencrypt"
    [CLOUDFLARE_EMAIL]="Cloudflare account email (letsencrypt)"
    [TIMEZONE]="IANA timezone"
    [LOCAL_SUBNET]="auto | LAN CIDR"
    [LOCAL_DOCKER_IP]="auto | host LAN IPv4"
    [SERVICE_USER]="service account (PUID/PGID)"
    [SERVICE_UID]="blank = auto (set for NFS)"
    [SERVICE_GID]="blank = auto (set for NFS)"
    [ADMIN_DOCKER_GROUP]="yes | no: add sudo user to docker group"
    [VPN_TYPE]="openvpn | wireguard"
    [VPN_SERVICE_PROVIDER]="Gluetun provider name"
    [SERVER_REGIONS]="Gluetun server regions (blank = default)"
    [EMAIL_SERVER_HOST]="SMTP host for Authentik (blank = none)"
    [EMAIL_SERVER_PORT]="SMTP port"
    [EMAIL_ADDRESS]="SMTP username/address"
    [EMAIL_SENDER]="email sender"
    [DISABLED_SERVICES]="never started, folders kept (setting it makes the preset custom)"
    [REMOVED_SERVICES]="never started, no app-data folder (setting it makes the preset custom)"
    [UPSTREAM_REPO]="owner/repo of MediaStack"
    [UPSTREAM_REF]="pinned commit SHA (or tag/branch)"
    [UPSTREAM_VARIANT]="full-download-vpn | mini-download-vpn | no-download-vpn"
    [EXTRA_PACKAGES]="extra apt packages"
    [CHOWN_MEDIA_RECURSIVE]="yes | no: re-own whole library on every apply"
    [SECRETS_MODE]="vault | env"
    [SECRETS_BACKEND]="auto | systemd-creds | openssl (then --rekey)"
    [MEDIA_STORAGE]="local | smb | nfs | external"
    [MEDIA_REMOTE]="//server/share or server:/export"
    [MEDIA_SMB_DOMAIN]="SMB domain/workgroup"
    [MEDIA_SMB_VERSION]="auto | 3.1.1 | 3.0 | 2.1 | 2.0 | 1.0"
    [MEDIA_NFS_VERSION]="auto | 4.2 | 4.1 | 4 | 3"
    [MEDIA_MOUNT_OPTS]="extra mount options"
    [MEDIA_MOUNT_REQUIRED]="yes | no: Docker waits for the mount at boot"
    [DATA_STORAGE]="local | nfs | external"
    [DATA_REMOTE]="server:/export"
    [DATA_NFS_VERSION]="auto | 4.2 | 4.1 | 4 | 3"
    [DATA_MOUNT_OPTS]="extra mount options"
    [DATA_MOUNT_REQUIRED]="yes | no: Docker waits for the mount at boot"
    [ACCESS_MODE]="internet | lan"
    [CERT_MODE]="letsencrypt | selfsigned | manual | fetch (pull over scp daily) | push (received over SSH)"
    [SERVER_COUNTRIES]="Gluetun server filter: countries, comma-separated (blank = any)"
    [SERVER_CITIES]="Gluetun server filter: cities, comma-separated (blank = any)"
    [SERVER_HOSTNAMES]="Gluetun server filter: server hostnames, comma-separated (blank = any)"
    [VPN_SERVERS_UPDATE_PERIOD]="Gluetun updates its VPN server list this often, e.g. 480h (min 360h); off = never"
    [VPN_UPDATER_PROTON_EMAIL]="protonvpn: Proton account email for server-list updates (password in the vault)"
    [DDNS_PROVIDER]="none | records (any provider, edited in Settings -> E or on the status board) | custom (your own config.json)"
    [DDNS_RECORDS]="cloudflare: comma-separated names to keep updated, e.g. example.org,*.example.org"
    [DDNS_CF_ZONE_ID]="cloudflare: Zone ID (domain overview page in the Cloudflare dashboard)"
    [DDNS_TTL]="cloudflare: record TTL in seconds (1 = automatic)"
    [DDNS_PROXIED]="cloudflare: yes | no -- route the records through Cloudflare's proxy"
    [DDNS_IP_VERSION]="ipv4 | ipv6 | ipv4 or ipv6"
    [DDNS_CONFIG_FILE]="custom: path of your ddns-updater config.json (any provider it supports)"
    [SERVICE_HOSTNAMES]="svc=name1,name2 ... -- subdomains per service (first = main), e.g. sonarr=tv,sonarr plex=watch"
    [SERVICE_PORTS]="svc=port ... -- LAN port per service (WEBUI_PORT_*), e.g. plex=32401"
    [VPN_PORT_FORWARDING]="on | off -- VPN server port forwarding (protonvpn, private internet access, perfect privacy, privatevpn; custom WireGuard)"
    [VPN_PORT_FORWARDING_PROVIDER]="custom provider only: whose port forwarding the server uses (protonvpn, ...)"
    [VPN_PF_QBITTORRENT]="yes | no -- set qBittorrent's listening port to the forwarded port"
    [CHROMIUM_VIA_VPN]="yes | no -- run the Chromium browser behind Gluetun (its traffic leaves through the VPN)"
    [VPN_ROUTING]="app=vpn|direct ... -- apps that differ from upstream: off the VPN (e.g. plex=direct) or onto it (audiobookshelf=vpn); qBittorrent/SABnzbd always use it"
    [HOMEPAGE_LINK_CHECKS]="yes | no -- Homepage checks every tile's link (status dot + response time)"
    [AUTO_UPDATE]="off | daily | weekly -- update container images on a schedule (Apply with pull)"
    [AUTO_UPDATE_TIME]="HH:MM (24 h) for automatic updates; containers with a new image restart"
    [AUTO_UPDATE_DAY]="Mon..Sun -- the day for weekly automatic updates"
    [AUTO_UPDATE_EXCLUDE]="services that keep their current image during automatic updates (space separated)"
    [AUTO_UPDATE_PRUNE]="yes | no -- remove unused old images after each automatic update"
    [CERT_FETCH_SOURCE]="fetch mode: user@host:/folder holding the certificate files"
    [CERT_FETCH_CERT]="fetch mode: full-chain certificate file name in that folder"
    [CERT_FETCH_KEY]="fetch mode: private key file name in that folder"
    [CERT_PUSH_USER]="push mode: local user the pushing machine logs in as"
    [CERT_PUSH_FROM]="push mode: IPs/CIDRs the push key is accepted from (blank = any)"
    [TLS_CERT_FILE]="manual mode: PEM full-chain certificate path"
    [TLS_KEY_FILE]="manual mode: PEM private key path"
    [SERVICE_PRESET]="core | full | custom"
    [PLAYER]="jellyfin | plex | both (Core preset)"
    [TAILSCALE_CONTROL]="tailscale (official) | headscale (self-hosted)"
    [BACKUP_DIR]="where backups are written"
    [BACKUP_KEEP]="number of backups kept"
    [BACKUP_FORMAT]="host | portable (passphrase-encrypted)"
    [BACKUP_PASSPHRASE_FILE]="file whose first line is the portable-backup passphrase"
    [BACKUP_STOP_STACK]="yes | no: stop containers while backing up"
    [VPN_CUSTOM_OVPN_FILE]="provider custom + OpenVPN: your .ovpn (copied to Gluetun)"
    [VPN_ENDPOINT_IP]="provider custom + WireGuard: server IP"
    [VPN_ENDPOINT_PORT]="provider custom + WireGuard: server port"
    [WIREGUARD_PUBLIC_KEY]="provider custom + WireGuard: server public key"
    [WIREGUARD_ADDRESSES]="WireGuard: interface address(es) from wg0.conf"
)

validate_key() {   # validate_key KEY VALUE
    local k=$1 v=$2
    [[ "$v" != *$'\n'* && "$v" != *"'"* ]] || return 1
    case "$k" in
        FOLDER_FOR_MEDIA|FOLDER_FOR_DATA|FOLDER_FOR_YAML|BACKUP_DIR) v_path "$v" ;;
        DOMAIN|CLOUDFLARE_DNS_ZONE) v_domain "$v" ;;
        TIMEZONE) [[ "$v" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+){0,2}$ ]] ;;
        LOCAL_SUBNET) v_cidr_auto "$v" ;;
        LOCAL_DOCKER_IP) v_ip_auto "$v" ;;
        SERVICE_USER) v_user "$v" ;;
        SERVICE_UID|SERVICE_GID) v_num_opt "$v" ;;
        ADMIN_DOCKER_GROUP|CHOWN_MEDIA_RECURSIVE|MEDIA_MOUNT_REQUIRED|DATA_MOUNT_REQUIRED|BACKUP_STOP_STACK) v_yesno "$v" ;;
        VPN_TYPE) v_vpn "$v" ;;
        EMAIL_SERVER_PORT|BACKUP_KEEP) v_num "$v" ;;
        UPSTREAM_REPO) [[ "$v" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ;;
        UPSTREAM_REF) [[ "$v" =~ ^[A-Za-z0-9._/-]+$ ]] ;;
        UPSTREAM_VARIANT) v_variant "$v" ;;
        SECRETS_MODE) v_mode "$v" ;;
        SECRETS_BACKEND) v_backend "$v" ;;
        MEDIA_STORAGE) v_mtype "$v" ;;
        DATA_STORAGE) v_dtype "$v" ;;
        MEDIA_REMOTE) [[ -z "$v" ]] || v_smb_remote "$v" || v_nfs_remote "$v" ;;
        DATA_REMOTE) [[ -z "$v" ]] || v_nfs_remote "$v" ;;
        MEDIA_SMB_VERSION) v_smbver "$v" ;;
        MEDIA_NFS_VERSION|DATA_NFS_VERSION) v_nfsver "$v" ;;
        ACCESS_MODE) v_access "$v" ;;
        CERT_MODE) v_cert "$v" ;;
        CERT_FETCH_SOURCE) v_fetchsrc "$v" ;;
        CERT_FETCH_CERT|CERT_FETCH_KEY) v_fname "$v" ;;
        CERT_PUSH_USER) v_user "$v" ;;
        CERT_PUSH_FROM) v_from_opt "$v" ;;
        TLS_CERT_FILE|TLS_KEY_FILE|BACKUP_PASSPHRASE_FILE) [[ -z "$v" ]] || v_path "$v" ;;
        SERVICE_PRESET) v_preset "$v" ;;
        PLAYER) v_player "$v" ;;
        TAILSCALE_CONTROL) v_tscontrol "$v" ;;
        BACKUP_FORMAT) v_bformat "$v" ;;
        VPN_CUSTOM_OVPN_FILE) [[ -z "$v" ]] || v_path "$v" ;;
        VPN_ENDPOINT_IP) [[ -z "$v" ]] || valid_ipv4 "$v" ;;
        VPN_ENDPOINT_PORT) [[ -z "$v" ]] || v_num "$v" ;;
        WIREGUARD_PUBLIC_KEY) [[ -z "$v" || "$v" =~ ^[A-Za-z0-9+/]{42,43}=?$ ]] ;;
        WIREGUARD_ADDRESSES) return 0 ;;
        VPN_SERVICE_PROVIDER) [[ -n "$v" ]] ;;
        SERVER_REGIONS|SERVER_COUNTRIES|SERVER_CITIES|SERVER_HOSTNAMES) [[ "$v" != *[=\[\]#/]* ]] ;;
        VPN_SERVERS_UPDATE_PERIOD) [[ "$v" == off || "$v" =~ ^[0-9]+h$ ]] ;;
        DDNS_PROVIDER) v_ddnsprov "$v" ;;
        DDNS_RECORDS) v_ddns_records "$v" ;;
        DDNS_CF_ZONE_ID) [[ -z "$v" || "$v" =~ ^[0-9a-f]{32}$ ]] ;;
        DDNS_TTL) [[ "$v" =~ ^[0-9]+$ ]] ;;
        DDNS_PROXIED) v_yesno "$v" ;;
        DDNS_IP_VERSION) [[ "$v" =~ ^(ipv4|ipv6|ipv4\ or\ ipv6)$ ]] ;;
        SERVICE_HOSTNAMES) [[ -z "$v" ]] || v_hostmap "$v" ;;
        VPN_ROUTING) [[ -z "$v" || "$v" =~ ^[a-z0-9-]+=(vpn|direct)([[:space:]]+[a-z0-9-]+=(vpn|direct))*$ ]] ;;
        SERVICE_PORTS)     [[ -z "$v" ]] || v_portmap "$v" ;;
        VPN_PORT_FORWARDING) v_onoff "$v" ;;
        VPN_PORT_FORWARDING_PROVIDER) v_pfprov "$v" ;;
        VPN_PF_QBITTORRENT) v_yesno "$v" ;;
        CHROMIUM_VIA_VPN|HOMEPAGE_LINK_CHECKS|AUTO_UPDATE_PRUNE) v_yesno "$v" ;;
        AUTO_UPDATE) v_autoupd "$v" ;;
        AUTO_UPDATE_TIME) v_hhmm "$v" ;;
        AUTO_UPDATE_DAY) v_dow "$v" ;;
        AUTO_UPDATE_EXCLUDE) v_svclist "$v" ;;
        DDNS_CONFIG_FILE) [[ -z "$v" ]] || v_path "$v" ;;
        VPN_UPDATER_PROTON_EMAIL) [[ -z "$v" || "$v" =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]] ;;
        CLOUDFLARE_EMAIL|EMAIL_SERVER_HOST|EMAIL_ADDRESS|EMAIL_SENDER| \
        DISABLED_SERVICES|REMOVED_SERVICES|EXTRA_PACKAGES|MEDIA_SMB_DOMAIN|MEDIA_MOUNT_OPTS|DATA_MOUNT_OPTS) return 0 ;;
        *) return 1 ;;
    esac
}

show_config() {
    ensure_config
    local k
    printf '\n  %sSettings%s (%s)\n' "$B" "$NC" "$CONF_FILE"
    for k in "${CONF_KEYS[@]}"; do
        printf '    %-24s %-34s %s%s%s\n' "$k" "${CFG[$k]:-(empty)}" "$D" "${CONF_HELP[$k]:-}" "$NC"
    done
    printf '\n  Secrets are not shown; see the Secrets menu (--secrets).\n'
}

cli_set() {   # cli_set KEY VALUE
    local k=$1 v=$2
    require_config
    in_list "$k" "${CONF_KEYS[@]}" || die "Unknown setting '$k'. See --show-config for valid keys."
    case "$k" in
        MEDIA_REMOTE) [[ "$v" == *:/* ]] && v=$(normalize_remote nfs "$v") || { [[ -n "$v" ]] && v=$(normalize_remote smb "$v"); } ;;
        DATA_REMOTE)  [[ -n "$v" ]] && v=$(normalize_remote nfs "$v") ;;
        FOLDER_FOR_*) v=${v%/} ;;
    esac
    validate_key "$k" "$v" || die "Invalid value for $k: '$v' (${CONF_HELP[$k]:-})"
    CFG[$k]=$v
    case "$k" in
        DISABLED_SERVICES|REMOVED_SERVICES)
            [[ "${CFG[SERVICE_PRESET]}" == custom ]] || { CFG[SERVICE_PRESET]=custom; log_info "SERVICE_PRESET is now custom"; } ;;
        SERVICE_PRESET|PLAYER|ACCESS_MODE|TAILSCALE_CONTROL)
            if [[ "${CFG[SERVICE_PRESET]}" != custom ]]; then apply_preset; log_info "Preset '${CFG[SERVICE_PRESET]}' re-applied"; fi ;;
        DOMAIN|CERT_MODE)
            [[ "${CFG[CERT_MODE]}" == letsencrypt ]] || CFG[CLOUDFLARE_DNS_ZONE]=${CFG[DOMAIN]} ;;
    esac
    [[ "$k" == CERT_MODE && "$v" == manual && ( -z "${CFG[TLS_CERT_FILE]}" || -z "${CFG[TLS_KEY_FILE]}" ) ]] \
        && log_warn "Also set TLS_CERT_FILE and TLS_KEY_FILE before applying."
    [[ "$k" == CERT_MODE && "$v" == fetch && -z "${CFG[CERT_FETCH_SOURCE]}" ]] \
        && log_warn "Also set CERT_FETCH_SOURCE, and create the fetch key (--cert-fetch-key), before applying."
    [[ "$k" == CERT_MODE && "$v" == push ]] && log_info "Set up the receiver with --cert-push-setup PUBKEY_FILE."
    save_config
    log_ok "$k=$v saved. Run --apply (or --start) to put it into effect."
    report_dependencies warn
}

# -----------------------------------------------------------------------------
# RESTART / LOGS
# -----------------------------------------------------------------------------
stack_restart() {
    require_config; resolve_runtime; load_secrets
    log_step "Restarting MediaStack containers"
    run_logged compose_run restart
    log_ok "Containers restarted (no converge; use --apply after changing settings)"
}

show_logs() {   # show_logs [N] [SERVICE]
    local n=${1:-100} svc=${2:-}
    require_config; resolve_runtime; load_secrets
    if [[ -n "$svc" ]]; then compose_run logs --no-color --tail "$n" "$svc"
    else compose_run logs --no-color --tail "$n"; fi
}

# -----------------------------------------------------------------------------
# BACKUP / RESTORE
#   host     : tar.gz of settings + vault + key, compose folder and app data (this host)
#   portable : the same, with the vault decrypted inside an archive encrypted with a
#              passphrase (AES-256-CBC, PBKDF2-SHA256) so it restores on any host
#   Media is never included. Containers are stopped while archiving (BACKUP_STOP_STACK).
# -----------------------------------------------------------------------------
readonly PORTABLE_MAGIC="MEDIASTACK-BACKUP v1 portable"
readonly PORTABLE_ITER=600000
readonly PASSPHRASE_MIN=12
readonly BACKUP_META="_mediastack_meta"
BACKUP_FORMAT_OPT=""
PASSPHRASE_FILE_OPT=""
STACK_PAUSED=0
BACKUP_EXCLUDES=( --exclude='*/Plex Media Server/Cache' --exclude='*/Plex Media Server/Crash Reports'
                  --exclude='*/jellyfin/cache' --exclude='*/jellyfin/transcodes' --exclude='*/tdarr_transcode_cache'
                  --exclude='*/filebot/.cache' --exclude='*/chromium/.cache'
                  --warning=no-file-ignored )   # sockets (desktop apps' IPC): not backed up, recreated on start

backup_items() {   # paths relative to / (compose folder skipped when inside app data)
    [[ -d "$MS_CONF_DIR" ]] && printf '%s\n' "${MS_CONF_DIR#/}"
    if [[ -d "$FOLDER_FOR_YAML" && "$FOLDER_FOR_YAML" != "$FOLDER_FOR_DATA" && "$FOLDER_FOR_YAML" != "$FOLDER_FOR_DATA"/* ]]; then
        printf '%s\n' "${FOLDER_FOR_YAML#/}"
    fi
    [[ -d "$FOLDER_FOR_DATA" ]] && printf '%s\n' "${FOLDER_FOR_DATA#/}"
    return 0
}

list_backups() {
    [[ -d "${CFG[BACKUP_DIR]}" ]] || return 0
    find "${CFG[BACKUP_DIR]}" -maxdepth 1 -type f \( -name 'mediastack-*.tar.gz' -o -name 'mediastack-*.msbak' \) \
        -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2-
}

prune_backups() {
    local old
    while IFS= read -r old; do rm -f -- "$old"; log_info "Pruned $old"; done \
        < <(list_backups | tail -n +$(( CFG[BACKUP_KEEP] + 1 )))
}

backup_pause() {
    STACK_PAUSED=0
    [[ "${CFG[BACKUP_STOP_STACK]}" == yes ]] && docker_up || return 0
    [[ -n "$(docker ps -q --filter "label=com.docker.compose.project=$PROJECT_NAME")" ]] || return 0
    log_info "Stopping containers for a consistent backup"
    compose_run stop >/dev/null 2>&1 && STACK_PAUSED=1
    return 0
}
backup_resume() {
    if (( STACK_PAUSED )); then
        compose_run start >/dev/null 2>&1 && log_ok "Containers started again" || log_warn "Restarting containers failed; run --start"
        STACK_PAUSED=0
    fi
    return 0
}

do_backup() {
    require_config; resolve_runtime; load_secrets
    local fmt=${BACKUP_FORMAT_OPT:-${CFG[BACKUP_FORMAT]}}
    if [[ "$fmt" == portable ]]; then do_backup_portable; return; fi
    log_step "Backup (this host)"
    local out rc=0; out="${CFG[BACKUP_DIR]}/mediastack-$(date +%Y%m%d-%H%M%S).tar.gz"
    local -a items; mapfile -t items < <(backup_items)
    (( ${#items[@]} )) || die "Nothing to back up."
    if (( DRY_RUN )); then run tar -czf "$out" --numeric-owner -C / "${items[@]}"; return 0; fi
    install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    backup_pause
    ( umask 077; tar -czf "$out.part" --numeric-owner "${BACKUP_EXCLUDES[@]}" -C / "${items[@]}" ) || rc=$?
    backup_resume
    (( rc <= 1 )) || { rm -f -- "$out.part"; die "tar failed (rc=$rc)"; }
    (( rc == 1 )) && log_warn "Some files changed while being archived (tar rc=1)."
    mv -f -- "$out.part" "$out"; chmod 600 "$out"
    log_ok "Backup written: $out ($(du -h "$out" | cut -f1))"
    log_warn "It holds your settings, the vault AND its key, and all app data: keep it private."
    [[ "$(secrets_file_backend)" == systemd-creds ]] && \
        log_warn "Vault backend is systemd-creds (host/TPM-bound): this backup restores on THIS host only. Use --backup --portable for another host."
    prune_backups
}

# get_passphrase VAR new|existing  -- --passphrase-file, $MS_BACKUP_PASSPHRASE, BACKUP_PASSPHRASE_FILE, prompt
get_passphrase() {
    local __var=$1 mode=$2 __p="" __src="" __b=""
    if [[ -n "$PASSPHRASE_FILE_OPT" ]]; then __src=$PASSPHRASE_FILE_OPT
    elif [[ -n "${MS_BACKUP_PASSPHRASE:-}" ]]; then __p=$MS_BACKUP_PASSPHRASE
    elif [[ -n "${CFG[BACKUP_PASSPHRASE_FILE]:-}" && -f "${CFG[BACKUP_PASSPHRASE_FILE]}" ]]; then __src=${CFG[BACKUP_PASSPHRASE_FILE]}
    fi
    if [[ -n "$__src" ]]; then
        [[ -r "$__src" ]] || die "Cannot read passphrase file $__src"
        [[ "$(stat -c %a "$__src")" =~ ^[4-7]00$ ]] || log_warn "$__src is readable by others; chmod 600 it."
        IFS= read -r __p <"$__src" || true
    elif [[ -z "$__p" ]]; then
        is_tty || die "A portable backup needs a passphrase: --passphrase-file FILE, MS_BACKUP_PASSPHRASE, or BACKUP_PASSPHRASE_FILE."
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

portable_encrypt() {   # portable_encrypt PASS < plaintext > file
    printf '%s kdf=pbkdf2-sha256 iter=%s cipher=aes-256-cbc\n' "$PORTABLE_MAGIC" "$PORTABLE_ITER"
    openssl enc -aes-256-cbc -pbkdf2 -iter "$PORTABLE_ITER" -md sha256 -salt -pass fd:3 3<<<"$1"
}
is_portable_backup() { [[ "$(head -c ${#PORTABLE_MAGIC} "$1" 2>/dev/null)" == "$PORTABLE_MAGIC" ]]; }
portable_decrypt() {   # portable_decrypt FILE PASS > plaintext
    local hdr iter
    hdr=$(head -n1 "$1")
    [[ "$hdr" == "$PORTABLE_MAGIC "* ]] || return 1
    iter=$(sed -n 's/.* iter=\([0-9]*\).*/\1/p' <<<"$hdr")
    [[ "$iter" =~ ^[0-9]+$ ]] || return 1
    tail -c +$(( ${#hdr} + 2 )) "$1" | openssl enc -d -aes-256-cbc -pbkdf2 -iter "$iter" -md sha256 -pass fd:3 3<<<"$2"
}

do_backup_portable() {
    log_step "Backup (portable)"
    local out pp st k; out="${CFG[BACKUP_DIR]}/mediastack-$(date +%Y%m%d-%H%M%S).msbak"
    local -a items=()
    [[ -d "$FOLDER_FOR_YAML" && "$FOLDER_FOR_YAML" != "$FOLDER_FOR_DATA" && "$FOLDER_FOR_YAML" != "$FOLDER_FOR_DATA"/* ]] && items+=("${FOLDER_FOR_YAML#/}")
    [[ -d "$FOLDER_FOR_DATA" ]] && items+=("${FOLDER_FOR_DATA#/}")
    if (( DRY_RUN )); then log_info "[dry-run] would write the passphrase-encrypted archive $out (${items[*]})"; return 0; fi
    get_passphrase pp new
    install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    st=$(mktemp -d "${CFG[BACKUP_DIR]}/.stage.XXXXXX"); chmod 700 "$st"
    # shellcheck disable=SC2064
    trap "rm -rf -- '$st'; trap - RETURN" RETURN
    mkdir -p "$st/$BACKUP_META"
    cp "$CONF_FILE" "$st/$BACKUP_META/host.conf"
    ( umask 077
      for k in "${!SECRETS[@]}"; do printf '%s=%s\n' "$k" "$(printf '%s' "${SECRETS[$k]}" | base64 -w0)"; done >"$st/$BACKUP_META/secrets.env" )
    [[ -d "$(tls_dir)" ]] && cp -a "$(tls_dir)" "$st/$BACKUP_META/tls"
    printf 'format=1\ncreated=%s\nhost=%s\ninstaller=%s\nupstream_ref=%s\ndata_dir=%s\nyaml_dir=%s\nmedia_dir=%s\n' \
        "$(date '+%F %T %z')" "$(hostname -s 2>/dev/null || hostname)" "$SCRIPT_VERSION" "${CFG[UPSTREAM_REF]}" \
        "$FOLDER_FOR_DATA" "$FOLDER_FOR_YAML" "$FOLDER_FOR_MEDIA" >"$st/$BACKUP_META/manifest"
    ( cd "$st/$BACKUP_META" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum >SHA256SUMS )
    backup_pause
    local rc=0
    ( umask 077; tar -czf - --numeric-owner "${BACKUP_EXCLUDES[@]}" -C "$st" "$BACKUP_META" -C / "${items[@]}" \
          | portable_encrypt "$pp" >"$out.part" ) || rc=$?
    backup_resume
    (( rc == 0 )) || { rm -f -- "$out.part"; die "Creating the portable backup failed (rc=$rc)."; }
    mv -f -- "$out.part" "$out"; chmod 600 "$out"
    log_ok "Portable backup written: $out ($(du -h "$out" | cut -f1))"
    log_info "Encrypted with your passphrase (AES-256, PBKDF2-SHA256 x$PORTABLE_ITER). Restore on any host with:"
    log_info "  sudo ./mediastack-installer.sh --restore $(basename "$out")"
    log_warn "Without the passphrase this backup cannot be restored. Store the passphrase separately."
    prune_backups
}

archive_conf_value() {   # archive_conf_value CONFTEXT KEY
    local line
    line=$(grep -m1 -E "^$2=" <<<"$1") || return 0
    conf_unquote "${line#*=}"
}

move_aside() {   # move_aside PATH STAMP -- keep the current copy (contents kept in place for mountpoints)
    local p=$1 ts=$2
    [[ -e "$p" ]] || return 0
    if is_mounted "$p"; then log_warn "$p is a mountpoint; restoring over its current contents"; return 0; fi
    mv -- "$p" "$p.pre-restore-$ts"
    log_info "Previous $p kept as $p.pre-restore-$ts"
}

do_restore() {
    local file=$1
    ensure_config
    local cand
    for cand in "$file" "${CFG[BACKUP_DIR]:-/var/backups/mediastack}/$file" "$SCRIPT_DIR/$file"; do
        if [[ -f "$cand" ]]; then file=$cand; break; fi
    done
    [[ -f "$file" ]] || die "No such file: $file (looked here, in BACKUP_DIR and next to the installer)"
    if is_portable_backup "$file"; then do_restore_portable "$file"; return; fi
    log_step "Restore from $file"
    ensure_config
    local list aconf adata ayaml rel bad ts host_new=0
    [[ -f "$CONF_FILE" ]] || host_new=1
    list=$(tar -tzf "$file") || die "Not a readable tar.gz: $file"
    aconf=$(tar -xzOf "$file" "${CONF_FILE#/}" 2>/dev/null) || die "$file has no ${CONF_FILE#/}: not a mediastack-installer host backup."
    adata=$(archive_conf_value "$aconf" FOLDER_FOR_DATA); ayaml=$(archive_conf_value "$aconf" FOLDER_FOR_YAML)
    [[ -n "$adata" && -n "$ayaml" ]] || die "The archive's settings lack FOLDER_FOR_DATA/FOLDER_FOR_YAML."
    safe_path "$adata" && safe_path "$ayaml" || die "The archive points at unsafe folders ($adata, $ayaml)."
    if grep -qE '(^|/)\.\.(/|$)' <<<"$list"; then die "The archive contains '..' paths; refusing."; fi
    bad=$(grep -vE "^(${MS_CONF_DIR#/}|${adata#/}|${ayaml#/})(/|$)" <<<"$list" | head -n3 || true)
    [[ -z "$bad" ]] || die "The archive contains paths outside the MediaStack folders (e.g. $bad); refusing."
    local vb; vb=$(tar -xzOf "$file" "${SECRETS_FILE#/}" 2>/dev/null | head -n1 | sed -n 's/.*backend=//p')
    [[ "$vb" == systemd-creds ]] && log_warn "This archive's vault is host/TPM-bound (systemd-creds): it restores only on the host that made it."
    log_warn "This replaces $MS_CONF_DIR, $ayaml and $adata with the archive's copies (current ones are kept as *.pre-restore-*)."
    confirm_typed RESTORE || { log_info "Cancelled."; return 0; }
    if (( DRY_RUN )); then log_info "[dry-run] would stop the stack, move the folders aside, extract and apply"; return 0; fi
    if [[ -f "$CONF_FILE" ]]; then ( resolve_runtime; load_secrets; stack_down_if_running ) || true; fi
    ts=$(date +%Y%m%d-%H%M%S)
    for rel in "$MS_CONF_DIR" "$ayaml" "$adata"; do move_aside "$rel" "$ts"; done
    tar -xzf "$file" -C / --numeric-owner
    log_ok "Archive extracted"
    restore_finish "$host_new"
}

# restore_host_settings STAGE -- fresh host: adopt the backup's settings minus host-specific ones
restore_host_settings() {
    local st=$1 saved=$CONF_FILE
    [[ -f "$st/host.conf" ]] || return 0
    CONF_FILE="$st/host.conf"; CONFIG_LOADED=0; load_config; CONF_FILE=$saved
    CFG[SERVICE_UID]=""; CFG[SERVICE_GID]=""; CFG[SECRETS_BACKEND]=auto
    if [[ "${CFG[LOCAL_DOCKER_IP]}" != auto ]] && ! grep -qw -- "${CFG[LOCAL_DOCKER_IP]}" <<<"$(ip -o addr show 2>/dev/null)"; then
        log_warn "LOCAL_DOCKER_IP ${CFG[LOCAL_DOCKER_IP]} is not on this host; using auto."; CFG[LOCAL_DOCKER_IP]=auto; CFG[LOCAL_SUBNET]=auto
    fi
    if [[ "${CFG[CERT_MODE]}" == manual && ! -f "${CFG[TLS_CERT_FILE]}" ]]; then
        log_warn "Manual certificate ${CFG[TLS_CERT_FILE]} is not on this host; copy it there before applying."
    fi
    CONFIG_LOADED=1
}

do_restore_portable() {
    local file=$1 pp st0 st line k is_new=0 ts b_data b_yaml
    log_step "Restore portable backup $file"
    ensure_config
    get_passphrase pp existing
    st0=$(mktemp -d); chmod 700 "$st0"
    # shellcheck disable=SC2064
    trap "rm -rf -- '$st0'; trap - RETURN" RETURN
    portable_decrypt "$file" "$pp" 2>/dev/null | tar -xzf - -C "$st0" --no-same-owner "$BACKUP_META" 2>/dev/null \
        || die "Cannot decrypt $file: wrong passphrase, or the file is damaged."
    local m="$st0/$BACKUP_META"
    [[ -f "$m/manifest" && -f "$m/secrets.env" && -f "$m/SHA256SUMS" ]] || die "$file is not a complete mediastack-installer backup."
    ( cd "$m" && sha256sum --quiet -c SHA256SUMS ) >/dev/null 2>&1 || die "Checksum mismatch: the backup is damaged."
    b_data=$(sed -n 's/^data_dir=//p' "$m/manifest"); b_yaml=$(sed -n 's/^yaml_dir=//p' "$m/manifest")
    log_ok "Passphrase OK: made on $(sed -n 's/^host=//p' "$m/manifest") at $(sed -n 's/^created=//p' "$m/manifest") (installer v$(sed -n 's/^installer=//p' "$m/manifest"))"
    [[ -f "$CONF_FILE" ]] || is_new=1
    if (( is_new )); then log_info "No install on this host: adopting the backup's settings (host-specific values reset)."
    else log_info "Keeping this host's settings and folders ($CONF_FILE); restoring app data, compose folder, secrets and TLS CA."; fi
    log_warn "This replaces the app data and compose folders (current ones kept as *.pre-restore-*) and the vault contents."
    confirm_typed RESTORE || { log_info "Cancelled."; return 0; }
    if (( DRY_RUN )); then log_info "[dry-run] would stop, restore data + secrets, and apply"; return 0; fi
    if (( is_new )); then restore_host_settings "$m"; else ( resolve_runtime; load_secrets; stack_down_if_running ) || true; fi
    resolve_runtime
    mkdir -p "$(dirname "$FOLDER_FOR_DATA")"
    st=$(mktemp -d "$(dirname "$FOLDER_FOR_DATA")/.ms-restore.XXXXXX"); chmod 700 "$st"
    portable_decrypt "$file" "$pp" 2>/dev/null | tar -xzf - -C "$st" --numeric-owner \
        || { rm -rf -- "$st"; die "Extracting $file failed."; }
    ts=$(date +%Y%m%d-%H%M%S)
    restore_tree "$st/${b_data#/}" "$FOLDER_FOR_DATA" "$ts"
    if [[ "$b_yaml" != "$b_data" && "$b_yaml" != "$b_data"/* ]]; then restore_tree "$st/${b_yaml#/}" "$FOLDER_FOR_YAML" "$ts"; fi
    rm -rf -- "$st"
    mkdir -p "$MS_CONF_DIR"; chmod 700 "$MS_CONF_DIR"
    if [[ -d "$m/tls" ]]; then rm -rf -- "$(tls_dir)"; cp -a "$m/tls" "$(tls_dir)"; chmod 700 "$(tls_dir)"; fi
    SECRETS=()
    while IFS= read -r line; do
        [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
        k=${BASH_REMATCH[1]}
        in_list "$k" "${SECRET_KEYS[@]}" && SECRETS[$k]=$(printf '%s' "${BASH_REMATCH[2]}" | base64 -d)
    done <"$m/secrets.env"
    SECRETS_LOADED=1
    save_secrets
    (( is_new )) && save_config
    restore_finish "$is_new"
}

restore_tree() {   # restore_tree SRC DST STAMP
    local src=$1 dst=$2 ts=$3
    [[ -d "$src" ]] || { log_warn "Backup has no $(basename "$dst") folder; skipped"; return 0; }
    if is_mounted "$dst"; then
        log_warn "$dst is a mountpoint; copying the backup over its contents"
        cp -a "$src/." "$dst/"
    else
        move_aside "$dst" "$ts"
        mkdir -p "$(dirname "$dst")"; mv -- "$src" "$dst"
    fi
    log_ok "Restored $dst"
}

restore_finish() {   # restore_finish FRESH
    CONFIG_LOADED=0; SECRETS_LOADED=0
    load_config; resolve_runtime; load_secrets
    if (( $1 )); then preflight; install_docker; fi
    ensure_service_account
    install_self
    stack_apply nopull
    log_ok "Restore complete"
}

secrets_rekey() {
    require_config; load_secrets
    [[ -f "$SECRETS_FILE" ]] || die "No vault to re-encrypt yet."
    log_step "Re-encrypting the vault (backend: $(secrets_backend_resolve))"
    save_secrets
}

menu_backup() {
    ensure_config
    printf '\n  %sBackup / restore%s  (folder: %s, keep %s)\n' "$B" "$NC" "${CFG[BACKUP_DIR]}" "${CFG[BACKUP_KEEP]}"
    printf '  1) Back up now (this host)\n  2) Portable backup (passphrase-encrypted)\n  3) List backups\n  4) Restore...\n  0) Back\n'
    local ch f n; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) BACKUP_FORMAT_OPT=host;     menu_action do_backup; BACKUP_FORMAT_OPT="" ;;
        2) BACKUP_FORMAT_OPT=portable; menu_action do_backup; BACKUP_FORMAT_OPT="" ;;
        3) list_backups | nl -w3 -s') ' | sed 's/^/  /' ;;
        4) local -a bl; mapfile -t bl < <(list_backups)
           (( ${#bl[@]} )) && printf '%s\n' "${bl[@]}" | nl -w3 -s') ' | sed 's/^/  /'
           ask f "Number or path of the backup to restore" ""
           if [[ "$f" =~ ^[0-9]+$ ]] && (( f >= 1 && f <= ${#bl[@]} )); then n=$((f - 1)); f=${bl[$n]}; fi
           [[ -n "$f" ]] && menu_action do_restore "$f" ;;
    esac
}

# -----------------------------------------------------------------------------
# SELF-TEST (no root, no network, no Docker needed)
# -----------------------------------------------------------------------------
# Headscale 0.29.8 "nodes list -o json" layout (keys trimmed; no "online" field): an old node 1, the current node 3
st_hs_nodes_fixture() {
    cat <<'HSJSON'
[
        {
                "id": 1,
                "ip_addresses": [ "100.64.0.2" ],
                "name": "exit-node",
                "user": { "id": 1, "name": "exit-node", "created_at": { "seconds": 1795624455, "nanos": 1 } },
                "last_seen": { "seconds": 1795600000, "nanos": 1 },
                "given_name": "exit-node-old",
                "approved_routes": [],
                "available_routes": [ "0.0.0.0/0", "::/0" ]
        },
        {
                "id": 3,
                "ip_addresses": [
                        "100.64.0.1",
                        "fd7a:115c:a1e0::1"
                ],
                "name": "exit-node",
                "user": {
                        "id": 1,
                        "name": "exit-node",
                        "created_at": {
                                "seconds": 1795624455,
                                "nanos": 713389631
                        }
                },
                "pre_auth_key": {
                        "user": { "id": 1, "name": "exit-node" },
                        "id": 1,
                        "reusable": true
                },
                "register_method": 1,
                "given_name": "exit-node",
                "approved_routes": [
                        "0.0.0.0/0",
                        "172.28.10.0/24",
                        "192.168.11.0/24",
                        "::/0"
                ],
                "available_routes": [
                        "0.0.0.0/0",
                        "172.28.10.0/24",
                        "192.168.11.0/24",
                        "::/0"
                ]
        }
]
HSJSON
}

self_test() {
    log_step "Self-test ($SCRIPT_NAME v$SCRIPT_VERSION)"
    local pass=0 fail=0 t
    t=$(mktemp -d)
    st() { if eval "$2" >/dev/null 2>&1; then printf '  %s[PASS]%s %s\n' "$G" "$NC" "$1"; pass=$((pass + 1)); else printf '  %s[FAIL]%s %s\n' "$R" "$NC" "$1"; fail=$((fail + 1)); fi; }

    st "bash syntax"                       'bash -n "$SCRIPT_PATH"'
    st "version is semver"                 '[[ "$SCRIPT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]'
    st "env parse: inline comment"         '[[ "$(env_parse_value "192.168.1.0/24             # subnet")" == "192.168.1.0/24" ]]'
    st "env parse: single-quoted"          "[[ \"\$(env_parse_value \"'a # b'\")\" == 'a # b' ]]"
    st "env parse: double-quoted"          '[[ "$(env_parse_value "\"q v\"")" == "q v" ]]'
    st "env parse: CRLF"                   '[[ "$(env_parse_value $'"'"'abc\r'"'"')" == abc ]]'
    printf 'A=1\nLOCAL_SUBNET=10.0.0.0/8     # your LAN\nB=2\nB=3\n' >"$t/.env"
    st "env_set moves inline comment"      'env_set "$t/.env" LOCAL_SUBNET 192.168.56.0/24 && grep -qx "# your LAN" "$t/.env" && grep -qx "LOCAL_SUBNET=192.168.56.0/24" "$t/.env"'
    st "env_set de-duplicates"             'env_set "$t/.env" B 9 && [[ $(grep -c "^B=" "$t/.env") == 1 && "$(env_get "$t/.env" B)" == 9 ]]'
    st "env_set appends new key"           'env_set "$t/.env" NEWKEY x && [[ "$(env_get "$t/.env" NEWKEY)" == x ]]'
    st "env_set quotes special value"      'env_set "$t/.env" P "a b\$c#d" && [[ "$(env_get "$t/.env" P)" == "a b\$c#d" ]]'
    st "env_set rejects single quote"      "! env_set \"\$t/.env\" Q \"it's\""
    st "conf quote round-trip"             "[[ \"\$(conf_unquote \"\$(conf_quote \"it's \\\$x\")\")\" == \"it's \\\$x\" ]]"
    st "cidr /24"                          '[[ "$(cidr_network 192.168.56.23/24)" == 192.168.56.0/24 ]]'
    st "cidr /20"                          '[[ "$(cidr_network 172.16.5.4/20)" == 172.16.0.0/20 ]]'
    st "cidr /8"                           '[[ "$(cidr_network 10.1.2.3/8)" == 10.0.0.0/8 ]]'
    st "safe_path rejects / /usr /home/x"  '! safe_path / && ! safe_path /usr && ! safe_path /home/alice && ! safe_path "" && ! safe_path rel/dir'
    st "safe_path accepts /mediastack/media" 'safe_path /mediastack/media && safe_path /home/alice/mediastack'
    st "data layout matches brace string"  '[[ "$(eval "printf \"%s \" $DATA_BRACE" | xargs)" == "$(printf "%s " "${DATA_SUBDIRS[@]}" | xargs)" ]]'
    st "domain/ip validators"              'valid_domain media.example.org && ! valid_domain "bad domain" && valid_ipv4 10.0.0.1 && valid_cidr 10.0.0.0/8 && ! valid_cidr 10.0.0.0/33'
    printf 'networks:\n  mediastack:\n    name: mediastack\n\nservices:\n\n####\n  whisparr:\n    image: x\n  radarr:\n    image: y\n' >"$t/compose.yaml"
    st "override renders profile"          'CFG[DISABLED_SERVICES]="whisparr,bogus"; CFG[REMOVED_SERVICES]="radarr whisparr"; out=$(render_override "$t/compose.yaml"); [[ "$out" == *"  whisparr:"* && "$out" == *"  radarr:"* && $(grep -c "  whisparr:" <<<"$out") == 1 && "$out" == *"bogus: not found"* ]]'
    st "add-on rendered when on"            'CFG[DISABLED_SERVICES]=""; CFG[REMOVED_SERVICES]=""; out=$(render_override "$t/compose.yaml"); [[ "$out" == *"  audiobookshelf:"* && "$out" == *"user: \${PUID:?err}"* && "$out" != *disabled\"* ]]'
    st "add-on disabled -> profile"         'CFG[DISABLED_SERVICES]="audiobookshelf"; CFG[REMOVED_SERVICES]=""; out=$(render_override "$t/compose.yaml"); [[ "$out" == *"  audiobookshelf:"* && "$out" == *"profiles: [\"disabled\"]"* ]]'
    st "add-on removed -> absent"           'CFG[DISABLED_SERVICES]=""; CFG[REMOVED_SERVICES]="audiobookshelf statusboard"; out=$(render_override "$t/compose.yaml"); [[ "$out" != *audiobookshelf* && "$out" == *"services: {}"* ]]'
    st "compose service list (skips networks)" '[[ "$(compose_services_list "$t/compose.yaml" | xargs)" == "whisparr radarr" ]]'
    st "service state cycle"               'CFG[DISABLED_SERVICES]="whisparr"; CFG[REMOVED_SERVICES]="readarr"; set_svc_state whisparr removed; set_svc_state readarr on; set_svc_state sonarr disabled; [[ "${CFG[DISABLED_SERVICES]}" == sonarr && "${CFG[REMOVED_SERVICES]}" == whisparr && $(svc_state readarr) == on ]]'
    st "smb remote normalisation"          '[[ "$(normalize_remote smb "\\\\winsrv\\Media Share\\")" == "//winsrv/Media Share" ]] && valid_remote smb "//nas/media" && ! valid_remote smb "nas" && ! valid_remote smb "//nas/"'
    st "nfs remote validation"             'valid_remote nfs "truenas.lan:/mnt/tank/media" && valid_remote nfs "[fd00::5]:/media" && ! valid_remote nfs "/mnt/x"'
    st "fstab line: smb creds + escapes"   'PUID=990 PGID=990; CFG[MEDIA_STORAGE]=smb; CFG[MEDIA_REMOTE]="//winsrv/Media Share"; CFG[MEDIA_SMB_VERSION]=3.1.1; CFG[MEDIA_MOUNT_OPTS]=""; SECRETS[MEDIA_SMB_USERNAME]=svc; FOLDER_FOR_MEDIA=/srv/media; l=$(render_fstab_line MEDIA); [[ "$l" == "//winsrv/Media\\040Share /srv/media cifs credentials=$MS_CONF_DIR/media.smbcred,uid=990,gid=990,file_mode=0775,dir_mode=0775,iocharset=utf8,vers=3.1.1,_netdev,nofail,x-systemd.mount-timeout=30 0 0" ]]'
    st "fstab line: smb guest"             'PUID=1 PGID=1; CFG[MEDIA_STORAGE]=smb; CFG[MEDIA_REMOTE]=//nas/m; CFG[MEDIA_SMB_VERSION]=auto; SECRETS[MEDIA_SMB_USERNAME]=""; [[ "$(mount_opts MEDIA test)" == "guest,uid=1,gid=1,file_mode=0775,dir_mode=0775,iocharset=utf8" ]]'
    st "fstab line: nfs"                   'CFG[DATA_STORAGE]=nfs; CFG[DATA_REMOTE]=nas:/export/data; CFG[DATA_NFS_VERSION]=4.2; CFG[DATA_MOUNT_OPTS]=noatime; FOLDER_FOR_DATA=/srv/appdata; [[ "$(render_fstab_line DATA)" == "nas:/export/data /srv/appdata nfs vers=4.2,hard,_netdev,nofail,x-systemd.mount-timeout=30,noatime 0 0" ]]'
    printf '# static\nUUID=x / ext4 defaults 0 1\n' >"$t/fstab"
    st "fstab set/replace/remove"          '( MS_FSTAB="$t/fstab"; DRY_RUN=0; fstab_set MEDIA "a b cifs o 0 0" && fstab_set MEDIA "c d cifs o 0 0" && [[ "$(fstab_current MEDIA)" == "c d cifs o 0 0" && $(grep -c mediastack-installer:MEDIA "$MS_FSTAB") == 1 && "$(fstab_mountpoint MEDIA)" == d ]] && fstab_set MEDIA "" && [[ -z "$(fstab_current MEDIA)" && $(wc -l <"$MS_FSTAB") == 2 ]] && [[ -f "$MS_FSTAB.mediastack.bak" ]] )'
    st "config migration EXCLUDE->DISABLED" '( MS_CONF_DIR="$t/c"; CONF_FILE="$t/c/m.conf"; mkdir -p "$t/c"; printf "%s\n" "EXCLUDE_SERVICES='"'"'whisparr readarr'"'"'" >"$CONF_FILE"; REF_OVERRIDE=""; load_config; [[ "${CFG[DISABLED_SERVICES]}" == whisparr && "${CFG[REMOVED_SERVICES]}" == readarr ]] )'
    # ---- v2: presets, dependencies, patches, TLS, backups (fixture compose mirrors upstream structure)
    mkdir -p "$t/y" "$t/st" "$t/conf2" "$t/data/traefik"
    cat >"$t/y/docker-compose.yaml" <<'FIX'
networks:
  mediastack:
    name: mediastack
services:
  gluetun:
    image: g
  qbittorrent:
    network_mode: "service:gluetun"
  sonarr:
    network_mode: service:gluetun
  jellyfin:
    depends_on:
      gluetun:
        condition: service_healthy
        restart: true
  plex:
    network_mode: "service:gluetun"
  traefik:
    image: t
  traefik-certs-dumper:
    image: d
  crowdsec:
    image: c
  authentik:
    depends_on:
      postgresql:
        condition: service_healthy
      valkey:
        condition: service_healthy
  postgresql:
    image: p
  valkey:
    image: v
  homarr:
    image: ghcr.io/ajnart/homarr:latest
  heimdall:
    image: hd
  ddns-updater:
    image: dd
  tailscale:
    image: ts
  headscale:
    image: hs
  headplane:
    depends_on:
      - headscale
  readarr:
    image: r
  whisparr:
    image: w
FIX
    cat >"$t/data/traefik/traefik.yaml" <<'FIX'
entryPoints:
  secureweb:
    address: :443
    http:
      tls:
        options: default
        certResolver: letsencrypt
        domains:
          - main: example.org
            sans:
              - "*.example.org"
  metrics:
    address: :8082
providers:
  file:
    directory: /etc/traefik
certificatesResolvers:
  letsencrypt:
    acme:
      storage: /letsencrypt/acme.json
      dnsChallenge:
        provider: cloudflare
experimental:
  plugins: {}
FIX
    cat >"$t/data/traefik/dynamic.yaml" <<'FIX'
tls:
  stores:
    default:
      defaultGeneratedCert:
        resolver: letsencrypt
        domain:
          main: example.org
          sans:
            - "*.example.org"
  options:
    default:
      sniStrict: true
http:
  middlewares: {}
FIX
    st_prep() { CFG[FOLDER_FOR_YAML]="$t/y"; CFG[ACCESS_MODE]=$1; CFG[PLAYER]=$2; CFG[TAILSCALE_CONTROL]=$3
                CFG[SERVICE_PRESET]=$4; CFG[CERT_MODE]=${5:-letsencrypt}; apply_preset; }
    st_on()  { local s; for s in "$@"; do [[ "$(eff_state "$s")" == on ]] || return 1; done; }
    st_off() { local s; for s in "$@"; do [[ "$(eff_state "$s")" != on ]] || return 1; done; }
    st "preset core/internet"              '( st_prep internet jellyfin tailscale core; st_on gluetun qbittorrent sonarr jellyfin traefik traefik-certs-dumper crowdsec authentik postgresql valkey tailscale audiobookshelf homarr heimdall statusboard && st_off plex headscale headplane whisparr ddns-updater && [[ $(svc_state readarr) == removed && -z "$(check_dependencies)" ]] )'
    st "preset core/lan"                   '( st_prep lan plex tailscale core selfsigned; st_on plex gluetun tailscale && st_off jellyfin traefik crowdsec authentik postgresql valkey && [[ -z "$(check_dependencies)" ]] )'
    st "preset core + headscale"           '( st_prep internet both headscale core; st_on headscale headplane jellyfin plex && [[ -z "$(check_dependencies)" ]] )'
    st "preset full"                       '( st_prep internet jellyfin tailscale full; st_on homarr headscale plex traefik && [[ $(svc_state whisparr) == disabled && $(svc_state readarr) == removed ]] )'
    st "compose_deps (map, list, network_mode)" '( d=$(compose_deps "$t/y/docker-compose.yaml"); grep -qx "jellyfin gluetun" <<<"$d" && grep -qx "headplane headscale" <<<"$d" && grep -qx "sonarr gluetun" <<<"$d" && grep -qx "authentik valkey" <<<"$d" )'
    st "dependency problems detected"      '( st_prep internet jellyfin tailscale core; CFG[SERVICE_PRESET]=custom; set_svc_state gluetun disabled; set_svc_state crowdsec disabled; set_svc_state postgresql removed; d=$(check_dependencies); grep -qx "jellyfin needs gluetun" <<<"$d" && grep -qx "traefik needs crowdsec" <<<"$d" && grep -qx "authentik needs postgresql" <<<"$d" )'
    st "homarr patch: homarr-labs + !override" '( st_prep internet jellyfin tailscale full; o=$(render_override "$t/y/docker-compose.yaml"); [[ "$o" == *"image: ghcr.io/homarr-labs/homarr:latest"* && "$o" == *"volumes: !override"* && "$o" == *"SECRET_ENCRYPTION_KEY=\${SECRET_ENCRYPTION_KEY:?err}"* ]] )'
    st "disabled + patched -> one block"   '( st_prep internet jellyfin tailscale core; CFG[SERVICE_PRESET]=custom; set_svc_state homarr disabled; o=$(render_override "$t/y/docker-compose.yaml"); [[ $(grep -c "^  homarr:" <<<"$o") == 1 ]] && [[ "$(awk "/^  homarr:/{f=1;next} /^  [a-z]/{f=0} f" <<<"$o")" == *profiles* ]] )'
    st "tailscale patch follows control"   '( st_prep internet jellyfin tailscale core; o=$(render_override "$t/y/docker-compose.yaml"); [[ "$o" == *"TS_EXTRA_ARGS=--hostname=exit-node --advertise-exit-node"* && "$o" != *login-server* ]] && st_prep internet jellyfin headscale core && o=$(render_override "$t/y/docker-compose.yaml") && [[ "$o" == *"--login-server=http://headscale:8080"* ]] )'
    st "certs-dumper auto-off unless LE"   '( st_prep internet jellyfin tailscale core selfsigned; [[ $(svc_state traefik-certs-dumper) == on && $(eff_state traefik-certs-dumper) == disabled ]] && o=$(render_override "$t/y/docker-compose.yaml") && [[ "$(awk "/^  traefik-certs-dumper:/{f=1;next} /^  [a-z]/{f=0} f" <<<"$o")" == *profiles* ]] )'
    st "secrets needed follow services"    '( st_prep lan jellyfin tailscale core selfsigned; ! secret_needed CLOUDFLARE_DNS_API_TOKEN && secret_needed TAILSCALE_AUTHKEY && secret_needed VPN_PASSWORD && ! secret_needed PLEX_CLAIM && st_prep internet plex tailscale core letsencrypt && secret_needed CLOUDFLARE_DNS_API_TOKEN && secret_needed PLEX_CLAIM )'
    st "traefik static: ACME removed"      '( DRY_RUN=0; traefik_static_no_acme "$t/data/traefik/traefik.yaml"; f="$t/data/traefik/traefik.yaml"; ! grep -q "certResolver\|certificatesResolvers\|domains:\|acme" "$f" && grep -q "^experimental:" "$f" && grep -q "options: default" "$f" && grep -q "^  metrics:" "$f" )'
    st "traefik dynamic: file certificate" '( DRY_RUN=0; traefik_dynamic_file_cert "$t/data/traefik/dynamic.yaml"; f="$t/data/traefik/dynamic.yaml"; ! grep -q "defaultGeneratedCert\|resolver:" "$f" && grep -q "^      defaultCertificate:" "$f" && grep -q "^  certificates:" "$f" && grep -q "sniStrict: true" "$f" && [[ $(grep -c "certFile: /etc/traefik/certs/cert.pem" "$f") == 2 ]] )'
    st "self-signed CA + leaf (SANs, chain)" '( MS_CONF_DIR="$t/conf2"; MS_STATE_DIR="$t/st"; DRY_RUN=0; LOG_FILE=""; CFG[DOMAIN]=media.example.org; CFG[CLOUDFLARE_DNS_ZONE]=media.example.org; CFG[LOCAL_DOCKER_IP]=10.0.0.5; mkdir -p "$t/leaf"
        ensure_local_ca && issue_leaf "$t/leaf" && state_set tls_sans "$(tls_sans)" &&
        openssl verify -CAfile "$t/conf2/tls/ca.crt" "$t/leaf/cert.pem" &&
        s=$(openssl x509 -in "$t/leaf/cert.pem" -noout -ext subjectAltName) && [[ "$s" == *"*.media.example.org"* && "$s" == *"10.0.0.5"* ]] &&
        ! leaf_needs_reissue "$t/leaf/cert.pem" && CFG[LOCAL_DOCKER_IP]=10.0.0.6 && leaf_needs_reissue "$t/leaf/cert.pem" &&
        [[ $(stat -c %a "$t/leaf/key.pem") == 600 && $(stat -c %a "$t/conf2/tls/ca.key") == 600 ]] )'
    st "manual cert: pair check"            '( MS_CONF_DIR="$t/conf2"; CFG[CLOUDFLARE_DNS_ZONE]=media.example.org; tls_validate_pair "$t/leaf/cert.pem" "$t/leaf/key.pem" && openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$t/other.key" 2>/dev/null && ! tls_validate_pair "$t/leaf/cert.pem" "$t/other.key" && ! tls_validate_pair "$t/leaf/key.pem" "$t/leaf/key.pem" )'
    st "encrypted key: detect, decrypt, validate" '( MS_CONF_DIR="$t/conf2"; CFG[CLOUDFLARE_DNS_ZONE]=media.example.org
        openssl pkey -in "$t/leaf/key.pem" -aes256 -passout pass:s3cret-pass -out "$t/enc8.pem" 2>/dev/null &&
        openssl ec -in "$t/leaf/key.pem" -aes256 -passout pass:s3cret-pass -out "$t/encl.pem" 2>/dev/null && grep -q "^Proc-Type: 4,ENCRYPTED" "$t/encl.pem" &&
        key_is_encrypted "$t/enc8.pem" && key_is_encrypted "$t/encl.pem" && ! key_is_encrypted "$t/leaf/key.pem" &&
        SECRETS[TLS_KEY_PASSPHRASE]="" && ! tls_validate_pair "$t/leaf/cert.pem" "$t/enc8.pem" &&
        SECRETS[TLS_KEY_PASSPHRASE]="wrong" && ! tls_validate_pair "$t/leaf/cert.pem" "$t/enc8.pem" &&
        SECRETS[TLS_KEY_PASSPHRASE]="s3cret-pass" && tls_validate_pair "$t/leaf/cert.pem" "$t/enc8.pem" && tls_validate_pair "$t/leaf/cert.pem" "$t/encl.pem" &&
        k=$(tls_key_plain "$t/encl.pem") && [[ "$k" == *"BEGIN PRIVATE KEY"* && "$k" != *ENCRYPTED* ]] )'
    st "paste: chain + key readers (CRLF, traditional)" '( { cat "$t/leaf/cert.pem"; echo; echo END; echo "ignored"; } | read_pem cert "$t/p.crt" && cmp -s "$t/p.crt" "$t/leaf/cert.pem" &&
        { cat "$t/enc8.pem"; echo "after"; } | read_pem key "$t/p.key" && cmp -s "$t/p.key" "$t/enc8.pem" &&
        { sed "s/\$/\r/" "$t/encl.pem"; echo "after"; } | read_pem key "$t/p2.key" && cmp -s "$t/p2.key" "$t/encl.pem" &&
        SECRETS[TLS_KEY_PASSPHRASE]=s3cret-pass && tls_validate_pair "$t/leaf/cert.pem" "$t/p2.key" &&
        ! echo "garbage" | read_pem cert "$t/g.crt" )'
    st "chain paste: 3 certs, blank lines, END" '( printf "%s\n\n\n" "$(sed -n "/BEGIN/,/END/p" "$t/leaf/cert.pem" | head -n 999)" >"$t/two.txt"; { cat "$t/two.txt"; cat "$t/conf2/tls/ca.crt"; echo; echo END; echo after; } | read_pem cert "$t/p3.crt" && [[ $(grep -c "END CERTIFICATE" "$t/p3.crt") == 3 ]] && ! grep -q after "$t/p3.crt" )'
    st "chain order: leaf first, issuer next" '( MS_CONF_DIR="$t/conf2"; d=$(mktemp -d)
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$d/root.key" -out "$d/root.pem" -subj /CN=TestRoot -days 5 2>/dev/null &&
        openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$d/int.key" -out "$d/int.csr" -subj /CN=TestInt 2>/dev/null &&
        printf "basicConstraints=critical,CA:TRUE\n" >"$d/ca.ext" && openssl x509 -req -in "$d/int.csr" -CA "$d/root.pem" -CAkey "$d/root.key" -set_serial 2 -days 5 -extfile "$d/ca.ext" -out "$d/int.pem" 2>/dev/null &&
        openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$d/leaf.key" -out "$d/leaf.csr" -subj /CN=media.example.org 2>/dev/null &&
        printf "subjectAltName=DNS:media.example.org,DNS:*.media.example.org\n" >"$d/l.ext" && openssl x509 -req -in "$d/leaf.csr" -CA "$d/int.pem" -CAkey "$d/int.key" -set_serial 3 -days 5 -extfile "$d/l.ext" -out "$d/leaf.pem" 2>/dev/null &&
        { cat "$d/root.pem"; echo; cat "$d/leaf.pem"; echo; cat "$d/int.pem"; } >"$d/mixed.pem" &&
        CFG[CLOUDFLARE_DNS_ZONE]=media.example.org && SECRETS[TLS_KEY_PASSPHRASE]="" && tls_validate_pair "$d/mixed.pem" "$d/leaf.key" &&
        tls_write_chain "$d/mixed.pem" "$d/leaf.key" "$d/out.pem" && sed -n "/BEGIN/,/END/p" "$d/out.pem" | awk "/BEGIN/{n++} n==1" >"$d/first.pem" &&
        [[ "$(openssl x509 -in "$d/first.pem" -noout -subject)" == *media.example.org* ]] &&
        [[ "$(openssl crl2pkcs7 -nocrl -certfile "$d/out.pem" | openssl pkcs7 -print_certs -noout | grep -c "^subject")" == 3 ]] &&
        [[ "$(openssl crl2pkcs7 -nocrl -certfile "$d/out.pem" | openssl pkcs7 -print_certs -noout | sed -n "s/^subject=//p" | tr -d " " | xargs)" == "CN=media.example.org CN=TestInt CN=TestRoot" ]] &&
        ! tls_validate_pair "$d/mixed.pem" "$d/root.key.missing" ; rc=$?; rm -rf "$d"; exit $rc )'
    st "wg0.conf import (custom)"         '( printf "[Interface]\nPrivateKey = aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa=\nAddress = 10.64.1.2/32\nDNS = 10.64.0.1\n\n[Peer]\nPublicKey = bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb=\nPresharedKey = ccc=\nAllowedIPs = 0.0.0.0/0\nEndpoint = 198.51.100.7:51820 # srv\n" >"$t/wg0.conf"; CFG[VPN_SERVICE_PROVIDER]=custom; wg_import "$t/wg0.conf" && [[ "${SECRETS[WIREGUARD_PRIVATE_KEY]}" == aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa= && "${CFG[WIREGUARD_ADDRESSES]}" == 10.64.1.2/32 && "${CFG[VPN_ENDPOINT_IP]}" == 198.51.100.7 && "${CFG[VPN_ENDPOINT_PORT]}" == 51820 && "${CFG[WIREGUARD_PUBLIC_KEY]}" == bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb= && "${SECRETS[WIREGUARD_PRESHARED_KEY]}" == ccc= ]] && validate_key WIREGUARD_PUBLIC_KEY "${CFG[WIREGUARD_PUBLIC_KEY]}" )'
    st "wg0.conf without PresharedKey"    '( st_prep lan jellyfin tailscale core selfsigned; CFG[VPN_TYPE]=wireguard; CFG[VPN_SERVICE_PROVIDER]=mullvad; SECRETS[WIREGUARD_PRESHARED_KEY]=old=; printf "[Interface]\nPrivateKey = aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa=\nAddress = 10.64.1.2/32\n\n[Peer]\nPublicKey = bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb=\nEndpoint = 198.51.100.7:51820\n" >"$t/wg1.conf"; wg_import "$t/wg1.conf" >/dev/null && [[ -z "${SECRETS[WIREGUARD_PRESHARED_KEY]}" ]] && secret_needed WIREGUARD_PRIVATE_KEY && ! secret_needed WIREGUARD_PRESHARED_KEY && ! in_list WIREGUARD_PRESHARED_KEY "${SECRET_WIREGUARD[@]}" && [[ -z "$(vpn_problems)" || "$(vpn_problems)" != *PRESHARED* ]] )'
    st "Gluetun hint: invalid region"     '( h=$(vpn_log_hints "ERROR VPN settings: provider settings: server selection: for VPN service provider protonvpn: the region specified is not valid: one or more values is set but there is no possible value available"); [[ "$h" == *SERVER_REGIONS* && "$h" == *"no regions"* && "$h" != *"not a Gluetun provider"* ]] && h=$(vpn_log_hints "ERROR VPN_SERVICE_PROVIDER: provider foo is not valid") && [[ "$h" == *"not a Gluetun provider"* ]] )'
    st "SERVER_REGIONS rejects pasted text" '( validate_key SERVER_REGIONS "" && validate_key SERVER_REGIONS "US East,Netherlands" && ! validate_key SERVER_REGIONS "PersistentKeepalive = 25" && ! validate_key SERVER_REGIONS "[Peer]" && st_prep lan jellyfin tailscale core selfsigned && CFG[SERVER_REGIONS]="PersistentKeepalive = 25" && [[ "$(vpn_problems)" == *SERVER_REGIONS* ]] )'
    st "compose output: log vs console"   '( f="$t/stream.log"; : >"$f"; c=$(printf " sonarr Pulling\n a1289cb1b2e1 Downloading 138.4MB\n 7970ef2aa55e Extracting 7B\n a1289cb1b2e1 Pull complete\n sonarr Pulled\n Container sonarr Started\nError response from daemon: boom\n" | awk -v lf="$f" -v tty=0 "$STREAM_AWK"); [[ "$c" == *"pulled: sonarr"* && "$c" == *"Error response from daemon: boom"* && "$c" == *"Pulled 1 image(s)"* && "$c" != *Downloading* && "$c" != *Extracting* ]] && ! grep -q "Downloading\|Extracting" "$f" && grep -q "Pull complete" "$f" && grep -q "sonarr Pulled" "$f" && grep -q "Container sonarr Started" "$f" )'
    st "cert fetch/push settings validate" '( validate_key CERT_MODE fetch && validate_key CERT_MODE push && ! validate_key CERT_MODE pull && validate_key CERT_FETCH_SOURCE "certsync@192.168.1.1:/var/etc/acme" && ! validate_key CERT_FETCH_SOURCE "192.168.1.1:/x" && ! validate_key CERT_FETCH_SOURCE "u@h:rel" && validate_key CERT_FETCH_CERT fullchain.pem && ! validate_key CERT_FETCH_KEY "a/b" && validate_key CERT_PUSH_FROM "192.168.1.1,10.0.0.0/8" && validate_key CERT_PUSH_FROM "" && ! validate_key CERT_PUSH_FROM "1.2.3.4 && id" && validate_key CERT_PUSH_USER mscertpush )'
    st "push input split (chain + one key)" '( d="$t/ps"; mkdir -p "$d"; cat "$t/leaf/cert.pem" "$t/leaf/key.pem" >"$d/in" && pem_split "$d/in" "$d/c" "$d/k" && cmp -s "$d/c" "$t/leaf/cert.pem" && cmp -s "$d/k" "$t/leaf/key.pem" && ! pem_split "$t/leaf/cert.pem" "$d/c2" "$d/k2" && cat "$d/in" "$t/leaf/key.pem" >"$d/in2" && ! pem_split "$d/in2" "$d/c3" "$d/k3" && ! { echo hello >"$d/g"; pem_split "$d/g" "$d/c4" "$d/k4"; } )'
    st "push key forced to --cert-receive" '( l=$(push_authorized_line "ssh-ed25519 AAAAkey c" "192.168.1.1"); [[ "$l" == "restrict,from=\"192.168.1.1\",command=\"sudo -n $MS_INSTALL_BIN --cert-receive\" ssh-ed25519 AAAAkey c" ]] && l=$(push_authorized_line "ssh-ed25519 AAAAkey c") && [[ "$l" == restrict,command=* ]] && [[ "$(push_sudoers_line mscertpush)" == "mscertpush ALL=(root) NOPASSWD: $MS_INSTALL_BIN --cert-receive" ]] && { ! command -v visudo >/dev/null || { push_sudoers_line mscertpush >"$t/sud" && visudo -cf "$t/sud" >/dev/null; }; } )'
    st "fetched/pushed pair lookup"        '( MS_CONF_DIR="$t/cp"; mkdir -p "$t/cp/certs-pushed" "$t/cp/certs-fetched"; CFG[CERT_MODE]=push; [[ -z "$(cert_source_pair)" ]] && cp "$t/leaf/cert.pem" "$t/cp/certs-pushed/fullchain.pem" && cp "$t/leaf/key.pem" "$t/cp/certs-pushed/privkey.pem" && [[ "$(cert_source_pair)" == "$t/cp/certs-pushed/fullchain.pem $t/cp/certs-pushed/privkey.pem" ]] && CFG[CERT_MODE]=fetch && [[ -z "$(cert_source_pair)" ]] )'
    st "VPN problems detected"             '( st_prep lan jellyfin tailscale core selfsigned; CFG[VPN_TYPE]=openvpn; CFG[VPN_SERVICE_PROVIDER]=custom; CFG[VPN_CUSTOM_OVPN_FILE]=""; p=$(vpn_problems); [[ "$p" == *".ovpn"* ]] &&
        CFG[VPN_SERVICE_PROVIDER]=nordvpn && SECRETS[VPN_USERNAME]=""; p=$(vpn_problems); [[ "$p" == *"VPN_USERNAME"* ]] &&
        SECRETS[VPN_USERNAME]=u && SECRETS[VPN_PASSWORD]=p && p=$(vpn_problems) && [[ "$p" != *VPN_USERNAME* ]] &&
        CFG[VPN_TYPE]=wireguard && CFG[VPN_SERVICE_PROVIDER]=mullvad && SECRETS[WIREGUARD_PRIVATE_KEY]="" && p=$(vpn_problems) && [[ "$p" == *WIREGUARD_PRIVATE_KEY* && "$p" == *WIREGUARD_ADDRESSES* ]] &&
        CFG[VPN_SERVICE_PROVIDER]="" && p=$(vpn_problems) && [[ "$p" == *"VPN_SERVICE_PROVIDER is not set"* ]] )'
    st "Gluetun log hints"                 '( h=$(vpn_log_hints "2026 ERROR [openvpn] AUTH: Received control message: AUTH_FAILED"); [[ "$h" == *username/password* ]] && h=$(vpn_log_hints "ERROR no server found: for VPN openvpn; protocol udp; region Narnia"); [[ "$h" == *"server filter"* ]] && [[ -z "$(vpn_log_hints "INFO all good")" ]] )'
    st "Gluetun hints: WireGuard + endpoint" '( [[ -z "$(vpn_log_hints "2026-11-24T03:01:02Z INFO [wireguard] Using available kernelspace implementation")" ]] && h=$(vpn_log_hints "ERROR [vpn] finding a VPN server: target IP address not found") && [[ "$h" == *"only works with provider '"'"'custom'"'"'"* && "$h" != *"server filter"* ]] && h=$(vpn_log_hints "INFO [healthcheck] program has been unhealthy for 21s: restarting VPN") && [[ "$h" == *"passes no traffic"* ]] && h=$(vpn_log_hints "ERROR VPN settings: wireguard settings: private key is not valid") && [[ "$h" == *"re-import"* ]] )'
    st "Gluetun hints: settings dump is not an error" '( lg="    |   └── Restart VPN on healthcheck failure: yes
    |   └── Authentication file path: /gluetun/auth/config.toml
2026-11-24T03:45:25Z WARN [dns] downloading block lists failed, skipping: lookup raw.githubusercontent.com on 127.0.0.1:53: i/o timeout
2026-11-24T03:48:54Z WARN [vpn] restarting VPN because it failed to pass the healthcheck: startup check: all check tries failed: dialing: dial tcp4: lookup github.com: i/o timeout"; ex=$(grep -E "(^|[[:space:]])(ERROR|WARN|FATAL)[[:space:]]" <<<"$lg"); [[ "$ex" != *Authentication* ]] && h=$(vpn_log_hints "$lg") && [[ "$h" != *username/password* && "$h" == *"passes no traffic"* && "$h" == *FREE_ONLY* && $(grep -c . <<<"$h") == 1 ]] )'
    st "custom WireGuard: new names, no filters" '( st_prep internet jellyfin tailscale core; CFG[VPN_SERVICE_PROVIDER]=custom; CFG[VPN_TYPE]=wireguard; CFG[VPN_ENDPOINT_IP]=37.120.137.194; CFG[VPN_ENDPOINT_PORT]=51820; CFG[VPN_SERVERS_UPDATE_PERIOD]=480h; o=$(render_override "$t/y/docker-compose.yaml"); [[ "$o" == *"WIREGUARD_ENDPOINT_IP=37.120.137.194"* && "$o" == *"WIREGUARD_ENDPOINT_PORT=51820"* && "$o" != *UPDATER_PERIOD* ]] && h=$(vpn_log_hints "ERROR VPN settings: provider settings: server selection: for VPN service provider custom: the country specified is not valid: one or more values is set but there is no possible value available") && [[ "$h" == *"must be blank"* && $(grep -c . <<<"$h") == 1 ]] && CFG[VPN_SERVICE_PROVIDER]=mullvad && vpn_normalize && o=$(render_override "$t/y/docker-compose.yaml") && [[ "$o" != *WIREGUARD_ENDPOINT* && "$o" == *UPDATER_PERIOD=480h* ]] )'
    st "WireGuard dump parsing"           '( d=$(printf "tun0\tPRIV\tPUBX=\t51820\toff\ntun0\tPEERPUB=\t(none)\t37.120.137.194:51820\t0.0.0.0/0\t0\t0\t1480\toff\n"); [[ "$(wg_dump_eval "$d")" == "PUBX= 37.120.137.194:51820 0 0 1480 PEERPUB= 51820" ]] && d=$(printf "tun0\tPRIV\tPUBX=\t51820\toff\ntun0\tPEERPUB=\t(none)\t1.2.3.4:51820\t0.0.0.0/0\t1764000000\t9000\t3000\toff\n") && [[ "$(wg_dump_eval "$d")" == "PUBX= 1.2.3.4:51820 1764000000 9000 3000 PEERPUB= 51820" ]] )'
    st "installed copy updated only upward" '( MS_INSTALL_BIN="$t/inst"; printf "readonly SCRIPT_VERSION=\"2.5.2\"\n" >"$t/inst"; [[ "$(installed_version)" == 2.5.2 ]] && [[ "$(printf "%s\n%s\n" 2.5.2 2.5.10 | sort -V | tail -n1)" == 2.5.10 ]] && printf "readonly SCRIPT_VERSION=\"9.0.0\"\n" >"$t/inst" && [[ "$(installed_version)" == 9.0.0 ]] )'
    st "subnet overlap check"             '( cidr_overlap 172.28.10.0/24 172.28.10.0/24 && cidr_overlap 172.28.0.0/16 172.28.10.0/24 && ! cidr_overlap 172.28.11.0/24 172.28.10.0/24 && ! cidr_overlap 172.17.0.0/16 172.28.10.0/24 && cidr_overlap 0.0.0.0/0 10.1.2.0/24 && ! cidr_overlap fd00::/64 172.28.10.0/24 )'
    st "orphaned bridge on stack subnet"  '( FOLDER_FOR_YAML="$t/fy"; mkdir -p "$t/fy"; echo DOCKER_SUBNET=172.28.10.0/24 >"$t/fy/.env"; docker() { case "$1 $2" in "network ls") echo 91b65f27405bfffffff;; "network inspect") echo "";; esac; }; ip() { echo "1: lo    inet 127.0.0.1/8 scope host lo"; echo "5: br-cef1f9fa439b    inet 172.28.10.1/24 brd 172.28.10.255 scope global br-cef1f9fa439b"; echo "6: br-91b65f27405b    inet 172.28.10.1/24 scope global br-91b65f27405b"; echo "2: eno1    inet 192.168.11.75/24 scope global eno1"; }; [[ "$(subnet_foreign_ifaces)" == "br-cef1f9fa439b 172.28.10.1/24" ]] )'
    st "TLS probe name is under the zone"  '( CFG[CLOUDFLARE_DNS_ZONE]=certifiedgeeks.net; [[ "$(tls_probe_name)" == mediastack-probe.certifiedgeeks.net ]] )'
    st "URL view: compose facts"           '( y="name: mediastack
services:
  gluetun:
    image: qmcgaw/gluetun
    ports:
      - mode: ingress
        target: 8888
        published: \"8888\"
        protocol: tcp
      - mode: ingress
        target: 8388
        published: \"8388\"
        protocol: udp
  sonarr:
    labels:
      traefik.http.routers.sonarr.middlewares: authentik-forwardauth@file,security-headers@file
      traefik.http.routers.sonarr.rule: Host(\`sonarr.example.org\`) || Host(\`tv.example.org\`)
    network_mode: service:gluetun
    volumes:
      - type: bind
        target: /config
networks:
  mediastack:
    name: mediastack"; f=$(compose_service_facts "$y"); [[ "$f" == "gluetun|||0|8888/tcp 8388/udp
sonarr|service:gluetun|sonarr.example.org tv.example.org|1|" ]] )'
    st "Traefik router errors parsed"      '( j="[{\"entryPoints\":[\"secureweb\"],\"service\":\"sonarr\",\"rule\":\"Host(\`sonarr.x\`)\",\"error\":[\"middleware \\\"traefik-bouncer@file\\\" does not exist\"],\"status\":\"disabled\",\"name\":\"sonarr@docker\"},{\"service\":\"api@internal\",\"status\":\"enabled\",\"name\":\"traefik@docker\"}]"; e=$(traefik_router_errors "$j"); [[ "$e" == "sonarr@docker: middleware '"'"'traefik-bouncer@file'"'"' does not exist" ]] )'
    st "CrowdSec bouncer key wiring"      '( st_prep internet jellyfin tailscale core; o=$(render_override "$t/y/docker-compose.yaml"); [[ "$o" == *"BOUNCER_KEY_traefik=\${CROWDSEC_BOUNCER_KEY:?err}"* && "$o" == *"BOUNCER_KEY_statusboard=\${STATUSBOARD_CROWDSEC_KEY:?err}"* && "$o" == *"COLLECTIONS=crowdsecurity/linux crowdsecurity/traefik"* && "$o" == *"CROWDSEC_BOUNCER_KEY=\${STATUSBOARD_CROWDSEC_KEY:?err}"* ]] && in_list STATUSBOARD_CROWDSEC_KEY "${SECRET_GENERATED[@]}" && in_list CROWDSEC_BOUNCER_KEY "${SECRET_GENERATED[@]}" && f="$t/dyn.yaml" && printf "x:\n          crowdsecLapiKey: 8andilX0JKYIu8z+R4imPkIgG+TMdCttAuMaHrsV7ZU\n          crowdsecLapiHost: crowdsec:8080\n" >"$f" && sed -i -E "s|^([[:space:]]*crowdsecLapiKey:).*|\\1 abc123|" "$f" && grep -qx "          crowdsecLapiKey: abc123" "$f" && grep -q "crowdsecLapiHost: crowdsec:8080" "$f" )'
    st "Authentik blueprint + patch"       '( st_prep internet jellyfin tailscale core; CFG[CLOUDFLARE_DNS_ZONE]=certifiedgeeks.net; b=$(render_authentik_blueprint); [[ "$b" == *"mode: forward_domain"* && "$b" == *"cookie_domain: certifiedgeeks.net"* && "$b" == *"external_host: https://auth.certifiedgeeks.net"* && "$b" == *"authentik_host: https://auth.certifiedgeeks.net/"* && "$b" == *"managed: goauthentik.io/outposts/embedded"* ]] && o=$(render_override "$t/y/docker-compose.yaml") && [[ $(grep -c "/blueprints/mediastack:ro" <<<"$o") -ge 1 && "$o" == *"AUTHENTIK_BOOTSTRAP_PASSWORD=\${AUTHENTIK_BOOTSTRAP_PASSWORD:?err}"* ]] )'
    st "Homepage services from compose"   '( st_prep internet jellyfin tailscale core; FOLDER_FOR_YAML="$t/hp"; mkdir -p "$t/hp"; printf "WEBUI_PORT_SONARR=8989\nWEBUI_PORT_JELLYFIN=8096\n" >"$t/hp/.env"; CFG[LOCAL_DOCKER_IP]=10.0.0.5; SECRETS[SONARR_API_TOKEN]=abc; f=$(printf "%s\n" "sonarr|service:gluetun|sonarr.x.org|1|" "jellyfin|service:gluetun|jellyfin.x.org|1|" "postgresql|||0|5432/tcp" "zeta|||0|"); y=$(render_homepage_services "$f"); [[ "$y" == *"- Media:"*"- Jellyfin:"*"href: https://jellyfin.x.org"* && "$y" == *"- Sonarr:"*"url: http://gluetun:8989"*"{{HOMEPAGE_VAR_SONARR_API_TOKEN}}"* && "$y" == *"- Infrastructure:"*"- PostgreSQL:"*"icon: postgres.png"* && "$y" == *"- Other:"*"- Zeta:"* && "$y" != *"PostgreSQL:"*"href:"*"- Other"* ]] && svc_enabled traefik )'
    st "SABnzbd host_whitelist edit"       '( f="$t/sab.ini"; printf "[misc]\nhost_whitelist = 9f2c1a, \nport = 8080\n[servers]\nhost_whitelist = x\n" >"$f"; ini_whitelist_add "$f" sabnzbd.example.org && grep -qx "host_whitelist = 9f2c1a, sabnzbd.example.org" "$f" && grep -qx "host_whitelist = x" "$f" && ! ini_whitelist_add "$f" SABnzbd.example.org && printf "[misc]\nhost_whitelist = \n" >"$f" && ini_whitelist_add "$f" a.b && grep -qx "host_whitelist = a.b" "$f" )'
    st "Headscale API key: create + parse" '( docker() { [[ "$*" == *"apikeys create --expiration 365d"* ]] && printf "hskey-api-AbCd1234-0123456789abcdefghijKLMN\n"; }; save_secrets() { :; }; unset "SECRETS[HEADSCALE_API_KEY]"; headscale_new_api_key && [[ "${SECRETS[HEADSCALE_API_KEY]}" == hskey-api-AbCd1234-0123456789abcdefghijKLMN ]] && docker() { printf "Error: no\n"; return 1; } && ! headscale_new_api_key )'
    st "Headscale: no web page links"      '( no_webui headscale && ! no_webui headplane && f="headscale|service:x|headscale.x.org||" && o=$(F() { render_homepage_services "$f"; }; F) && awk "/- Headscale:/{f=1;next} /^    - /{f=0} f" <<<"$o" | grep -q "description:" && ! awk "/- Headscale:/{f=1;next} /^    - /{f=0} f" <<<"$o" | grep -q "href:" )'
    st "Tailscale -> Headscale over HTTPS"    '( st_prep internet jellyfin headscale core; svc_enabled() { [[ "$1" != statusboard ]]; }; FOLDER_FOR_YAML=$t/th; mkdir -p $t/th; printf "DOCKER_SUBNET=172.28.10.0/24\n" >$t/th/.env; CFG[DOMAIN]=x.org; CFG[CLOUDFLARE_DNS_ZONE]=x.org; CFG[TAILSCALE_CONTROL]=headscale; CFG[CERT_MODE]=selfsigned; [[ "$(headscale_login_url)" == https://headscale.x.org ]] && y=$(render_patch tailscale) && [[ "$y" == *"--login-server=https://headscale.x.org"* && "$y" == *"- \"headscale.x.org:172.28.10.254\""* && "$y" == *"net.ipv4.ip_forward=1"* && "$y" == *"SSL_CERT_DIR=/etc/ssl/certs:/mediastack-ca"* && "$y" == *"/ca.crt:/mediastack-ca/ca.crt:ro"* ]] && CFG[CERT_MODE]=letsencrypt && y=$(render_patch tailscale) && [[ "$y" != *SSL_CERT_DIR* ]] && svc_enabled() { [[ "$1" != traefik && "$1" != statusboard ]]; } && [[ "$(headscale_login_url)" == http://headscale:8080 ]] && y=$(render_patch tailscale) && [[ "$y" == *"--login-server=http://headscale:8080"* && "$y" != *extra_hosts* ]] )'
    st "Headscale join: key, state, routes" '( st_prep internet jellyfin headscale core; FOLDER_FOR_DATA=$t/hj; FOLDER_FOR_YAML=$t/hj; mkdir -p $t/hj/tailscale; printf "DOCKER_SUBNET=172.28.10.0/24\n" >$t/hj/.env; echo old >$t/hj/tailscale/tailscaled.state; CFG[LOCAL_SUBNET]=192.168.11.0/24; LOG_FILE=/dev/null; SECRETS[TAILSCALE_AUTHKEY]=tskey-auth-old; save_secrets() { :; }; sleep() { :; }; compose_run() { echo "compose $*" >>$t/hj/calls; }; docker() { shift 3; case "$*" in "apikeys list") ;; "users list -o json") [[ -f $t/hj/u ]] && printf "[\n  {\n    \"id\": \"4\",\n    \"name\": \"exit-node\"\n  }\n]\n" || echo "[]" ;; "users create exit-node") touch $t/hj/u ;; "preauthkeys create --user 4 --reusable --expiration 365d") echo hskey-auth-Ab12-xyzxyzxyzxyzxyz ;; "nodes list -o json") echo "[{\"id\":\"9\",\"name\":\"exit-node\",\"online\":true}]" ;; nodes\ approve-routes*|nodes\ delete*) echo "$*" >>$t/hj/calls ;; *) return 1 ;; esac; }; headscale_join_tailscale >/dev/null; [[ "${SECRETS[TAILSCALE_AUTHKEY]}" == hskey-auth-Ab12-xyzxyzxyzxyzxyz && ! -e $t/hj/tailscale/tailscaled.state && $(ls $t/hj/tailscale/tailscaled.state.bak-* | wc -l) == 1 && "$(cat $t/hj/tailscale/.control-server)" == "$(headscale_login_url)" ]] && grep -q "nodes delete --identifier 9 --force" $t/hj/calls && grep -q "compose up -d --force-recreate tailscale" $t/hj/calls && grep -q "approve-routes --identifier 9 --routes 192.168.11.0/24,172.28.10.0/24,0.0.0.0/0,::/0" $t/hj/calls && : >$t/hj/calls && headscale_join_tailscale >/dev/null && ! grep -q force-recreate $t/hj/calls )'
    st "Guacamole DB: create + schema once" '( st_prep internet jellyfin tailscale full; FOLDER_FOR_YAML=$t/gq; mkdir -p $t/gq; printf "POSTGRESQL_USERNAME=pg\nAUTHENTIK_DATABASE=ak\nGUACAMOLE_DATABASE=guac\n" >$t/gq/.env; : >$t/gq/calls; wait_postgres() { :; }; compose_run() { echo guacamole/guacamole:1.6.0; }; pg_query() { case "$2" in *pg_database*) [[ -f $t/gq/db ]] && echo 1 ;; *to_regclass*) [[ -f $t/gq/schema ]] && echo t || echo f ;; esac; }; pg_sql() { local q; q=$(cat); case "$q" in *"CREATE DATABASE \"guac\""*) touch $t/gq/db ;; *guacamole_user*) touch $t/gq/schema ;; esac; echo "sql $1" >>$t/gq/calls; }; docker() { case "$1" in run) echo "CREATE TABLE guacamole_user (x int);"; echo "run $*" >>$t/gq/calls ;; restart) echo "restart $2" >>$t/gq/calls ;; esac; }; svc_enabled() { [[ "$1" == guacamole || "$1" == postgresql ]]; }; guacamole_ensure_db >/dev/null 2>&1; [[ -f $t/gq/db && -f $t/gq/schema ]] && grep -q "run run --rm guacamole/guacamole:1.6.0 /opt/guacamole/bin/initdb.sh --postgresql" $t/gq/calls && grep -q "restart guacamole" $t/gq/calls && : >$t/gq/calls && guacamole_ensure_db >/dev/null 2>&1 && [[ ! -s $t/gq/calls ]] && rm $t/gq/schema && guacamole_ensure_db >/dev/null 2>&1 && grep -q initdb $t/gq/calls && ! grep -q "CREATE" $t/gq/calls )'
    st "headscale 0.29 nodes JSON"          '( set -eo pipefail; j=$(st_hs_nodes_fixture); n=$(json_ids_by_field "$j" name exit-node | tail -n1); [[ "$n" == 3 ]]; o=$(json_object_by_id "$j" 3); json_list_has "$o" approved_routes 192.168.11.0/24 172.28.10.0/24 0.0.0.0/0 ::/0; ! json_list_has "$(json_object_by_id "$j" 1)" approved_routes 0.0.0.0/0; [[ -z "$(json_ids_by_field "$j" name nobody)" && -z "$(json_id_by_field "[]" name nobody)" && -z "$(json_object_by_id "$j" 9)" ]] )'
    st "hostnames: rules keep paths"        '( CFG[SERVICE_HOSTNAMES]="plex=watch,plex sonarr=tv"; [[ "$(hostname_rule plex "Host(\`plex.\${CLOUDFLARE_DNS_ZONE:?err}\`) && PathPrefix(\`/web/\`)")" == "(Host(\`watch.\${CLOUDFLARE_DNS_ZONE:?err}\`) || Host(\`plex.\${CLOUDFLARE_DNS_ZONE:?err}\`)) && PathPrefix(\`/web/\`)" && "$(hostname_rule sonarr "Host(\`sonarr.\${CLOUDFLARE_DNS_ZONE:?err}\`)")" == "Host(\`tv.\${CLOUDFLARE_DNS_ZONE:?err}\`)" && "$(svc_labels radarr)" == radarr && "$(svc_labels authentik)" == auth ]] && v_hostmap "a=x,y b=z" && ! v_hostmap "a=x b=x" && ! v_hostmap "a=x.y" && ! v_labels "tv," && v_portmap "plex=32401" && ! v_portmap "plex=70000" && [[ "$(map_set "b=2 a=1" c 3)" == "a=1 b=2 c=3" && "$(map_set "a=1 b=2" a "")" == "b=2" ]] )'
    mkdir -p "$t/hz"; cat >"$t/hz/docker-compose.yaml" <<'FIX'
services:
  sonarr:
    image: s
    labels:
      - traefik.enable=true
      - traefik.http.routers.sonarr.rule=Host(`sonarr.${CLOUDFLARE_DNS_ZONE:?err}`)
  plex:
    image: p
    labels:
      - traefik.http.routers.plex.rule=Host(`plex.${CLOUDFLARE_DNS_ZONE:?err}`) && PathPrefix(`/web/`)
  homarr:
    image: ghcr.io/ajnart/homarr:latest
    labels:
      - traefik.http.routers.homarr.rule=Host(`homarr.${CLOUDFLARE_DNS_ZONE:?err}`)
  qbittorrent:
    image: q
FIX
    st "hostnames: override merge"          '( st_prep internet both tailscale core; CFG[SERVICE_HOSTNAMES]="sonarr=tv,sonarr homarr=home statusboard=board qbittorrent=qb plex=watch"; o=$(render_override "$t/hz/docker-compose.yaml"); [[ $(grep -c "^  sonarr:" <<<"$o") == 1 && $(grep -c "^  homarr:" <<<"$o") == 1 ]] && grep -qF "routers.sonarr.rule=Host(\`tv.\${CLOUDFLARE_DNS_ZONE:?err}\`) || Host(\`sonarr.\${CLOUDFLARE_DNS_ZONE:?err}\`)" <<<"$o" && grep -qF "routers.plex.rule=Host(\`watch.\${CLOUDFLARE_DNS_ZONE:?err}\`) && PathPrefix(\`/web/\`)" <<<"$o" && grep -qF "routers.homarr.rule=Host(\`home." <<<"$o" && grep -qF "routers.statusboard.rule=Host(\`board." <<<"$o" && ! grep -qF "Host(\`status." <<<"$o" && grep -q "qbittorrent: no Traefik router" <<<"$o" && [[ $(awk "/^  homarr:/{f=1;next} /^  [a-z]/{f=0} f && /^    labels:/" <<<"$o" | wc -l) == 1 ]] )'
    st "hostnames menu: fresh menu session" '( st_prep internet both tailscale core; CFG[FOLDER_FOR_YAML]=$t/hz; FOLDER_FOR_YAML=""; printf "WEBUI_PORT_SONARR=8989\n" >$t/hz/.env; detect_network() { :; }; ask() { printf -v "$1" "%s" ""; }; o=$(cfg_urls 2>&1); [[ "$o" == *"Hostnames (."* && "$o" == *" sonarr "* && "$o" == *8989* && "$o" != *"Install first"* ]] )'
    st "port forwarding: gluetun patch"     '( st_prep internet jellyfin tailscale core; CFG[VPN_TYPE]=wireguard; CFG[VPN_SERVICE_PROVIDER]=protonvpn; CFG[VPN_PORT_FORWARDING]=on; o=$(render_override "$t/y/docker-compose.yaml"); [[ "$o" == *"VPN_PORT_FORWARDING=on"* && "$o" == *"PORT_FORWARD_ONLY=on"* && "$o" == *"VPN_PORT_FORWARDING_UP_COMMAND=/bin/sh /gluetun/mediastack-pf-qbittorrent.sh up {{PORT}} {{VPN_INTERFACE}} \${WEBUI_PORT_QBITTORRENT:?err}"* && "$o" != *"VPN_PORT_FORWARDING_PROVIDER=protonvpn"* ]] && CFG[VPN_SERVICE_PROVIDER]=custom && CFG[VPN_ENDPOINT_IP]=203.0.113.9 && CFG[VPN_PORT_FORWARDING_PROVIDER]=protonvpn && o=$(render_override "$t/y/docker-compose.yaml") && [[ "$o" == *"VPN_PORT_FORWARDING_PROVIDER=protonvpn"* && "$o" != *PORT_FORWARD_ONLY* ]] && CFG[VPN_PF_QBITTORRENT]=no && o=$(render_override "$t/y/docker-compose.yaml") && [[ "$o" != *UP_COMMAND* ]] && CFG[VPN_PORT_FORWARDING]=off && o=$(render_override "$t/y/docker-compose.yaml") && [[ "$o" != *"- VPN_PORT_FORWARDING=on"* && "$o" != *UP_COMMAND* ]] && CFG[VPN_SERVICE_PROVIDER]=mullvad && CFG[VPN_PORT_FORWARDING]=on && ! vpn_pf_on )'
    st "port forwarding: hook + qbt conf"   '( mkdir -p $t/pf/bin; printf "#!/bin/sh\nfor a; do case \"\$a\" in json=*) printf \"%%s\\\\n\" \"\$a\" >>$t/pf/data;; http*) printf \"%%s\\\\n\" \"\$a\" >>$t/pf/url;; esac; done\nexit 0\n" >$t/pf/bin/wget; chmod +x $t/pf/bin/wget; render_pf_script >$t/pf/s.sh; sh -n $t/pf/s.sh && PATH=$t/pf/bin:$PATH MS_PF_STATUS=$t/pf/st sh $t/pf/s.sh up 45123 wg0 8200 bg >/dev/null && grep -q "^result=ok" $t/pf/st && grep -q "^port=45123" $t/pf/st && grep -qx "json={\"listen_port\":45123,\"current_network_interface\":\"wg0\",\"random_port\":false,\"upnp\":false}" $t/pf/data && grep -qx "http://127.0.0.1:8200/api/v2/app/setPreferences" $t/pf/url && st_prep internet jellyfin tailscale core && CFG[VPN_TYPE]=wireguard && CFG[VPN_SERVICE_PROVIDER]=protonvpn && CFG[VPN_PORT_FORWARDING]=on && FOLDER_FOR_DATA=$t/pf && mkdir -p $t/pf/qbittorrent/qBittorrent && printf "[BitTorrent]\nSession\\\\Port=1\n\n[Preferences]\nWebUI\\\\Port=8200\nWebUI\\\\LocalHostAuth=true\n" >$t/pf/qbittorrent/qBittorrent/qBittorrent.conf && docker() { :; } && sleep() { :; } && ensure_qbt_localhost >/dev/null && [[ $(grep -c "^WebUI\\\\LocalHostAuth=" $t/pf/qbittorrent/qBittorrent/qBittorrent.conf) == 1 ]] && grep -q "^WebUI\\\\LocalHostAuth=false" $t/pf/qbittorrent/qBittorrent/qBittorrent.conf && grep -q "^Session\\\\Port=1" $t/pf/qbittorrent/qBittorrent/qBittorrent.conf && CFG[WIREGUARD_ADDRESSES]=10.2.0.2/32 && looks_like_proton && CFG[WIREGUARD_ADDRESSES]=10.64.1.2/32 && ! looks_like_proton && v_wgpub "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=" && ! v_wgpub "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgy=" )'
    st "custom ProtonVPN -> protonvpn offer" '( st_prep internet jellyfin tailscale core; CFG[VPN_TYPE]=wireguard; CFG[VPN_SERVICE_PROVIDER]=custom; CFG[WIREGUARD_ADDRESSES]=10.2.0.2/32; CFG[VPN_ENDPOINT_IP]=203.0.113.9; CFG[VPN_ENDPOINT_PORT]=51820; CFG[WIREGUARD_PUBLIC_KEY]=bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=; is_tty() { return 0; }; ASSUME_YES=0; confirm() { return 0; }; vpn_offer_provider_switch >/dev/null; [[ "${CFG[VPN_SERVICE_PROVIDER]}" == protonvpn && "${CFG[VPN_ENDPOINT_IP]}" == 203.0.113.9 && "${CFG[WIREGUARD_ADDRESSES]}" == 10.2.0.2/32 ]] && ! vpn_custom_wg_endpoint && [[ -z "$(vpn_wg_pubkey_env)" ]] && o=$(render_override "$t/y/docker-compose.yaml") && [[ "$o" != *WIREGUARD_ENDPOINT_IP* ]] && CFG[VPN_SERVICE_PROVIDER]=custom && vpn_custom_wg_endpoint && [[ "$(vpn_wg_pubkey_env)" == bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo= ]] && o=$(render_override "$t/y/docker-compose.yaml") && [[ "$o" == *"WIREGUARD_ENDPOINT_IP=203.0.113.9"* ]] && CFG[VPN_SERVICE_PROVIDER]=custom && CFG[WIREGUARD_ADDRESSES]=10.64.0.2/32 && vpn_offer_provider_switch >/dev/null && [[ "${CFG[VPN_SERVICE_PROVIDER]}" == custom ]] )'
    mkdir -p "$t/cv"; cat >"$t/cv/docker-compose.yaml" <<'FIX'
services:
  gluetun:
    image: g
  chromium:
    image: c
    ports:
      - ${WEBUI_PORT_CHROMIUM:?err}:${WEBUI_PORT_CHROMIUM:?err}   # browser
    networks:
      - mediastack
FIX
    st "Chromium through the VPN"           '( st_prep internet jellyfin tailscale full; CFG[FOLDER_FOR_YAML]=$t/cv; FOLDER_FOR_YAML=$t/cv; o=$(render_override "$t/cv/docker-compose.yaml"); c=$(awk "/^  chromium:/{f=1;next} /^  [a-z]/{f=0} f" <<<"$o"); g=$(awk "/^  gluetun:/{f=1;next} /^  [a-z]/{f=0} f" <<<"$o"); [[ "$c" == *"network_mode: \"service:gluetun\""* && "$c" == *"networks: !reset []"* && "$c" == *"ports: !reset []"* ]] && [[ "$(tail -n 1 <<<"$g")" == "      - \${WEBUI_PORT_CHROMIUM:?err}:\${WEBUI_PORT_CHROMIUM:?err}" && "$(tail -n 2 <<<"$g" | head -n 1)" == "    ports:" ]] && CFG[CHROMIUM_VIA_VPN]=no && o=$(render_override "$t/cv/docker-compose.yaml") && [[ "$o" != *"  chromium:"* && "$o" != *WEBUI_PORT_CHROMIUM* ]] )'
    st "qBittorrent start-up script"        '( mkdir -p $t/qi/config/qBittorrent; render_qbt_init | sed "s|/config/|$t/qi/config/|" >$t/qi/s.sh; f=$t/qi/config/qBittorrent/qBittorrent.conf; ok=1; for c in "[Preferences]\nWebUI\\\\LocalHostAuth=true\nWebUI\\\\Port=8200\n" "[BitTorrent]\nx=1\n[Preferences]\nGeneral\\\\Locale=en\n" "[BitTorrent]\nx=1\n" "[WebUI]\nLocalHostAuth=true\nPort=8200\n[Preferences]\nGeneral\\\\Locale=en\n"; do printf "$c" >$f; sh $t/qi/s.sh >/dev/null; sh $t/qi/s.sh >/dev/null; awk "/^\\[/{s=\$0} s==\"[WebUI]\" && \$0==\"LocalHostAuth=false\"{a++} s==\"[Preferences]\" && index(\$0,\"WebUI\")==1 && substr(\$0,7)==\"LocalHostAuth=false\"{b++} /LocalHostAuth=true/{bad=1} END{exit !(a==1&&b==1&&!bad)}" $f || { ok=0; cat $f >&2; }; grep -q "Port=8200\|Locale=en\|x=1" $f || ok=0; done; (( ok )) && st_prep internet jellyfin tailscale core && CFG[VPN_TYPE]=wireguard && CFG[VPN_SERVICE_PROVIDER]=protonvpn && CFG[VPN_PORT_FORWARDING]=on && o=$(render_override "$t/y/docker-compose.yaml") && [[ "$o" == *"/qbittorrent-init:/custom-cont-init.d:ro"* ]] && CFG[VPN_PF_QBITTORRENT]=no && o=$(render_override "$t/y/docker-compose.yaml") && [[ "$o" != *custom-cont-init* ]] )'
    mkdir -p "$t/ct"; cat >"$t/ct/docker-compose.yaml" <<'FIX'
services:
  gluetun:
    image: g
  sonarr:
    image: s
    network_mode: "service:gluetun"
  qbittorrent:
    image: q
    network_mode: service:gluetun
  chromium:
    image: c
  homepage:
    image: h
FIX
    printf 'services:\n  chromium:\n    network_mode: "service:gluetun"\n' >"$t/ct/docker-compose.override.yaml"
    st "containers: dependents + states"   '( st_prep internet jellyfin tailscale full; CFG[FOLDER_FOR_YAML]=$t/ct; FOLDER_FOR_YAML=$t/ct; d=$(ct_dependents gluetun | xargs); [[ "$d" == "chromium qbittorrent sonarr" && -z "$(ct_dependents sonarr)" ]] && CT_STATE=([gluetun]=running [sonarr]=running [homepage]=exited [qbittorrent]=running) && CT_STATUS=([gluetun]="Up 2 hours (healthy)" [sonarr]="Up 5 minutes" [homepage]="Exited (0) 3 hours ago" [qbittorrent]="Up 10 seconds (health: starting)") && [[ "$(ct_label gluetun)" == "healthy|2 hours" && "$(ct_label sonarr)" == "running|5 minutes" && "$(ct_label homepage)" == "stopped|3 hours ago" && "$(ct_label qbittorrent)" == "starting|10 seconds" && "$(ct_label chromium)" == "not created|" ]] )'
    st "containers: gluetun order + picker" '( st_prep internet jellyfin tailscale full; CFG[FOLDER_FOR_YAML]=$t/ct; FOLDER_FOR_YAML=$t/ct; require_config() { :; }; resolve_runtime() { :; }; load_secrets() { :; }; docker_up() { return 0; }; svc_exists() { return 0; }; is_tty() { return 1; }; ct_wait_up() { echo "wait $1" >>$t/ct/calls; }; ct_refresh() { :; }; run_logged() { shift; echo "compose $*" >>$t/ct/calls; }; : >$t/ct/calls; ct_action stop gluetun >/dev/null 2>&1; [[ "$(cat $t/ct/calls)" == "compose stop chromium qbittorrent sonarr"$'"'"'\n'"'"'"compose stop gluetun" ]] && : >$t/ct/calls && ct_action start gluetun >/dev/null 2>&1 && [[ "$(head -n 1 $t/ct/calls)" == "compose up -d --no-deps gluetun" && "$(sed -n 2p $t/ct/calls)" == "wait gluetun" && "$(sed -n 3p $t/ct/calls)" == "compose up -d --no-deps chromium qbittorrent sonarr" ]] && : >$t/ct/calls && ct_action restart sonarr >/dev/null 2>&1 && [[ "$(cat $t/ct/calls)" == "compose restart sonarr" ]] && docker() { :; } && x=$(pick_service p "Pick" all <<<"2" >/dev/null; echo "$p") && pick_service p "Pick" all <<<"sonarr" >/dev/null && [[ "$p" == sonarr ]] && s="" && pick_service s "Pick" all <<<"sonarr" >/dev/null && [[ "$s" == sonarr ]] && pick_service p "Pick" all <<<"2" >/dev/null && [[ -n "$p" ]] && ! pick_service p "Pick" all <<<"" >/dev/null )'
    st "Homepage link checks"               '( [[ "$(cidr_last_host 172.28.10.0/24)" == 172.28.10.254 && "$(cidr_last_host 10.0.0.0/16)" == 10.0.255.254 ]] && ! cidr_last_host bad && st_prep internet jellyfin tailscale core && CFG[FOLDER_FOR_YAML]=$t/hz && FOLDER_FOR_YAML=$t/hz && printf "DOCKER_SUBNET=172.28.10.0/24\nWEBUI_PORT_SONARR=8989\n" >$t/hz/.env && printf "  traefik:\n    image: t\n  homepage:\n    image: h\n" >>$t/hz/docker-compose.yaml && traefik_fixed_ip >/dev/null && o=$(render_override "$t/hz/docker-compose.yaml") && tr=$(awk "/^  traefik:/{f=1;next} /^  [a-z]/{f=0} f" <<<"$o") && hp=$(awk "/^  homepage:/{f=1;next} /^  [a-z]/{f=0} f" <<<"$o") && [[ "$tr" == *"ipv4_address: 172.28.10.254"* && "$hp" == *"extra_hosts:"* && "$hp" == *"- \"sonarr.\${CLOUDFLARE_DNS_ZONE:?err}:172.28.10.254\""* ]] && f=$(printf "sonarr|service:gluetun|sonarr.x.org||\n") && svc_enabled() { [[ "$1" != plex ]]; } && y=$(render_homepage_services "$f") && [[ "$y" == *"siteMonitor: https://sonarr.x.org"* ]] && CFG[HOMEPAGE_LINK_CHECKS]=no && y=$(render_homepage_services "$f") && [[ "$y" != *siteMonitor* ]] )'
    st "automatic updates: timer"           '( CFG[AUTO_UPDATE]=weekly; CFG[AUTO_UPDATE_DAY]=Wed; CFG[AUTO_UPDATE_TIME]=03:41; [[ "$(auto_update_calendar)" == "Wed *-*-* 03:41:00" ]] && CFG[AUTO_UPDATE]=daily && [[ "$(auto_update_calendar)" == "*-*-* 03:41:00" ]] && v_hhmm 23:59 && ! v_hhmm 24:00 && v_dow Sun && ! v_dow Sunday && v_svclist "plex jellyfin" && ! v_svclist "plex;rm" && mkdir -p $t/un && MS_UNIT_DIR=$t/un && systemctl() { echo "systemctl $*" >>$t/un/calls; }; run() { "$@"; }; write_file() { cat >"$1"; }; update_units >/dev/null && grep -qx "OnCalendar=\*-\*-\* 03:41:00" $t/un/mediastack-update.timer && grep -qx "Persistent=true" $t/un/mediastack-update.timer && grep -q "^ExecStart=.* --auto-update --yes$" $t/un/mediastack-update.service && grep -q "enable mediastack-update.timer" $t/un/calls && CFG[AUTO_UPDATE]=off && update_units >/dev/null && [[ ! -e $t/un/mediastack-update.timer && ! -e $t/un/mediastack-update.service ]] )'
    st "automatic updates: exclusions"      '( compose_run() { case "$*" in "config --images") printf "img/a:1\nimg/b:1\nimg/c:1\n" ;; "config --services") printf "a\nb\nc\n" ;; esac; }; compose_stream() { echo "$*" >$t/pull.args; }; declare -A IMGID=([img/a:1]=x1 [img/b:1]=y1 [img/c:1]=z1); image_id() { echo "${IMGID[$1]}"; }; compose_stream() { echo "$*" >$t/pull.args; IMGID[img/a:1]=x2; }; PULL_EXCLUDE="b"; PULL_REPORT=$t/pull.rep; compose_pull >/dev/null && [[ "$(cat $t/pull.args)" == "pull a c" && "$(cat $t/pull.rep)" == "img/a:1" ]] && PULL_EXCLUDE="" && compose_pull >/dev/null && [[ "$(cat $t/pull.args)" == "pull" ]] )'
    st "Headscale 0.29 config migration"   '( f=$t/hs.yaml; printf "server_url: x\nephemeral_node_inactivity_timeout: 45m\nlog:\n  level: info\nrandomize_client_port: false\n" >"$f"; headscale_migrate_config "$f"; headscale_migrate_config "$f"; ! grep -qE "^(randomize_client_port|ephemeral_node_inactivity_timeout):" "$f" && [[ $(grep -c "^node:" "$f") == 1 ]] && grep -qx "    inactivity_timeout: 45m" "$f" && grep -qx "  level: info" "$f" )'
    st "web UI paths (Plex, Traefik, Headplane)" '( [[ "$(https_urls plex plex.x.org)" == https://plex.x.org/web/ && "$(https_urls traefik "traefik.x.org")" == https://traefik.x.org/dashboard/ && "$(https_urls headplane hp.x.org)" == https://hp.x.org/admin/ && "$(https_urls sonarr "sonarr.x.org tv.x.org")" == "https://sonarr.x.org https://tv.x.org" ]] )'
    st "status board wiring"               '( st_prep internet jellyfin tailscale core; o=$(render_override "$t/y/docker-compose.yaml"); [[ "$o" == *"  statusboard:"*"image: python:3.13-alpine"*"Host(\`status.\${CLOUDFLARE_DNS_ZONE:?err}\`)"* && "$o" == *"HTTP_CONTROL_SERVER_AUTH_DEFAULT_ROLE={\"auth\":\"apikey\",\"apikey\":\"\${STATUSBOARD_GLUETUN_KEY:?err}\"}"* ]] && in_list statusboard ${PRESET_CORE_COMMON} && [[ "$(render_statusboard_app | head -1)" == *"MediaStack status board"* ]] && render_statusboard_html | grep -q "</html>" )'
    mkdir -p "$t/dd/docs"
    cat >"$t/dd/docs/duckdns.md" <<'FIX'
# DuckDNS
## Configuration
### Example
```json
{"settings": [{"provider": "duckdns", "domain": "sub.duckdns.org", "token": "token", "ip_version": "ipv4"}]}
```
### Compulsory parameters
- `"domain"` is the domain to update
- `"token"`
### Optional parameters
- `"ip_version"` can be `ipv4` (A records), or `ipv6`
FIX
    cat >"$t/dd/docs/opendns.md" <<'FIX'
# OpenDNS
### Example
```json
{"settings": [{"provider": "opendns", "domain": "example.com", "username": "username", "password": "password"}]}
```
### Compulsory parameters
- `"domain"` is the domain name of the record. It is used as the name of the network unless the optional `"hostname"` parameter is set.
- `"username"`
- `"password"`
### Optional parameters
- `"hostname"` is the name of the network to update. It defaults to the value of `"domain"`.
- `"ip_version"` can be `ipv4` or `ipv6`
FIX
    cat >"$t/dd/docs/cloudflare.md" <<'FIX'
# Cloudflare
### Example
```json
{"settings": [{"provider": "cloudflare", "zone_identifier": "some id", "domain": "domain.com", "ttl": 600, "token": "yourtoken"}]}
```
### Compulsory parameters
- `"zone_identifier"` is the Zone ID
- `"domain"` is the domain to update
- `"ttl"` integer value for record TTL in seconds
- One of the following:
  - Email `"email"` and Global API Key `"key"`
  - API Token `"token"`
### Optional parameters
- `"proxied"` can be set to `true` to use the proxy services of Cloudflare
FIX
    st "DDNS records (any provider)"       '( command -v python3 >/dev/null || exit 0; st_prep internet jellyfin tailscale core; MS_CONF_DIR=$t/dd; MS_STATE_DIR=$t/dd; DDNS_RECORDS_FILE=$t/dd/ddns-records.json; FOLDER_FOR_DATA=$t/dd/none; save_secrets() { :; }; save_config() { :; }; ddns_tool catalog test $t/dd/docs >$t/dd/ddns-catalog.json && grep -q "\"duckdns\"" $t/dd/ddns-catalog.json && CFG[DDNS_PROVIDER]=cloudflare && CFG[DDNS_RECORDS]="example.org,*.example.org" && CFG[DDNS_CF_ZONE_ID]=0123456789abcdef0123456789abcdef && SECRETS[CLOUDFLARE_DNS_API_TOKEN]="cf\"tok" && ddns_migrate_legacy >/dev/null && [[ "${CFG[DDNS_PROVIDER]}" == records && $(ddns_record_count) == 2 ]] && [[ -z "$(ddns_tool_input | ddns_tool check)" ]] && ddns_apply_request "{\"op\":\"add\",\"provider\":\"duckdns\",\"fields\":{\"domain\":\"a\$b.duckdns.org\",\"token\":\"dk1\"}}" && [[ $(ddns_record_count) == 3 ]] && [[ "$(printf "%s\n" "${!SECRETS[@]}" | grep -c "^DDNS_E.*_TOKEN$")" == 3 ]] && ! ddns_apply_request "{\"op\":\"add\",\"provider\":\"duckdns\",\"fields\":{\"domain\":\"x.duckdns.org\"}}" >/dev/null && svc_enabled() { [[ "$1" == ddns-updater || "$1" == traefik ]]; } && ddns_render && [[ "$DDNS_CONFIG_RENDERED" == *"\"proxied\":false"* && "$DDNS_CONFIG_RENDERED" == *"\"ttl\":1"* ]] && y=$(ddns_config_yaml_value) && [[ "$y" == *"a\$\$b.duckdns.org"* && "$y" == *"\${MS_DDNS_E"*"_TOKEN:?err}"* && "$y" != *"\$\${MS_DDNS"* ]] && ( ddns_export_secrets; env | grep -q "^MS_DDNS_E[0-9A-F]*_TOKEN=cf\\\\\"tok$" ) && id=$(ddns_record_id 3) && ddns_apply_request "{\"op\":\"remove\",\"id\":\"$id\"}" && [[ $(ddns_record_count) == 2 ]] && [[ -z "$(printf "%s\n" "${!SECRETS[@]}" | grep "^DDNS_${id^^}_")" ]] )'
    st "DDNS JSON editing + board editor"  '( command -v python3 >/dev/null || exit 0; st_prep internet jellyfin tailscale core; MS_CONF_DIR=$t/dj; MS_STATE_DIR=$t/dj; mkdir -p $t/dj; DDNS_RECORDS_FILE=$t/dj/ddns-records.json; FOLDER_FOR_DATA=$t/dj/none; save_secrets() { :; }; save_config() { :; }; ddns_tool catalog test $t/dd/docs >$t/dj/ddns-catalog.json && [[ "$(ddns_tool_input | ddns_tool sample cloudflare)" == *"\"token\": \"yourtoken\""* ]] && b() { printf "%s" "$1" | base64 -w0; } && ! ddns_apply_request "{\"op\":\"add\",\"id\":\"\",\"json_b64\":\"$(b "{\"provider\":\"cloudflare\",\"zone_identifier\":\"z\",\"domain\":\"j.example.org\",\"ttl\":1,\"token\":\"yourtoken\"}")\"}" && ddns_apply_request "{\"op\":\"add\",\"id\":\"\",\"json_b64\":\"$(b "{\"provider\":\"cloudflare\",\"zone_identifier\":\"z\",\"domain\":\"j.example.org\",\"ttl\":1,\"token\":\"t\$1\",\"email\":\"a@b.c\",\"key\":\"k1\"}")\"}" && id=$(ddns_record_id 1) && [[ "${SECRETS[DDNS_${id^^}_TOKEN]}" == "t\$1" && "${SECRETS[DDNS_${id^^}_KEY]}" == k1 ]] && [[ "$(ddns_tool_input | ddns_tool sample cloudflare "$id")" == *"\"token\": \"<stored>\""* ]] && ddns_apply_request "{\"op\":\"edit\",\"id\":\"$id\",\"json_b64\":\"$(b "{\"provider\":\"cloudflare\",\"zone_identifier\":\"z\",\"domain\":\"k.example.org\",\"ttl\":1,\"token\":\"<stored>\"}")\"}" && [[ "${SECRETS[DDNS_${id^^}_TOKEN]}" == "t\$1" && -z "${SECRETS[DDNS_${id^^}_KEY]:-}" ]] && grep -q "k.example.org" $t/dj/ddns-records.json && ! grep -q "t\\\$1" $t/dj/ddns-records.json && render_statusboard_app | grep -q "/api/ddns/entry" && render_statusboard_html | grep -q "ddmj" )'
    st "DDNS form prompts read the keyboard" '( command -v python3 >/dev/null || exit 0; st_prep internet jellyfin tailscale core; MS_CONF_DIR=$t/df; MS_STATE_DIR=$t/df; mkdir -p $t/df; DDNS_RECORDS_FILE=$t/df/ddns-records.json; FOLDER_FOR_DATA=$t/df/none; save_secrets() { :; }; save_config() { :; }; is_tty() { true; }; ASSUME_YES=0; ddns_tool catalog test $t/dd/docs >$t/df/ddns-catalog.json && grep -q "\"schema\": $DDNS_CATALOG_SCHEMA," $t/df/ddns-catalog.json && [[ "$(ddns_tool_input | ddns_tool fields opendns | awk -F"\037" "{printf \"%s=%s \", \$1, \$2}")" == "domain=1 username=1 password=1 hostname=0 ip_version=0 " ]] && ddns_edit_record opendns >/dev/null 2>&1 < <(printf "h.example.com\nmatt\np\$w\np\$w\n\n\n") && id=$(ddns_record_id 1) && grep -q "\"domain\": \"h.example.com\", \"username\": \"matt\"" $t/df/ddns-records.json && [[ "${SECRETS[DDNS_${id^^}_PASSWORD]}" == "p\$w" ]] )'
    st "DDNS clone + live status"          '( command -v python3 >/dev/null || exit 0; st_prep internet jellyfin tailscale core; MS_CONF_DIR=$t/dc; MS_STATE_DIR=$t/dc; mkdir -p $t/dc; DDNS_RECORDS_FILE=$t/dc/ddns-records.json; FOLDER_FOR_DATA=$t/dc/none; save_secrets() { :; }; save_config() { :; }; ddns_tool catalog test $t/dd/docs >$t/dc/ddns-catalog.json && ddns_apply_request "{\"op\":\"add\",\"provider\":\"duckdns\",\"fields\":{\"domain\":\"a.duckdns.org\",\"token\":\"t\$1\"}}" && a=$(ddns_record_id 1) && ddns_apply_request "{\"op\":\"add\",\"copy_from\":\"$a\",\"provider\":\"duckdns\",\"fields\":{\"domain\":\"b.duckdns.org\"}}" && b=$(ddns_record_id 2) && [[ "$b" != "$a" && "${SECRETS[DDNS_${b^^}_TOKEN]}" == "t\$1" ]] && ! ddns_apply_request "{\"op\":\"add\",\"copy_from\":\"$a\",\"provider\":\"duckdns\",\"fields\":{\"domain\":\"A.duckdns.org\"}}" && [[ "$DDNS_MSG" == *"already exists"* ]] && ddns_apply_request "{\"op\":\"remove\",\"id\":\"$a\"}" && [[ "${SECRETS[DDNS_${b^^}_TOKEN]}" == "t\$1" && -z "${SECRETS[DDNS_${a^^}_TOKEN]:-}" ]] && mkdir -p $t/dc/www && printf "%s\n" "<table><tr><th>Domain</th></tr><tr><td data-label=\"Domain\"><a href=\"http://b.duckdns.org\">b.duckdns.org</a></td><td data-label=\"Owner\">@</td><td data-label=\"Provider\"><a href=\"https://www.duckdns.org/\">DuckDNS</a></td><td data-label=\"IP Version\">ipv4</td><td data-label=\"Update Status\"><span class=\"error\">Failure</span> (bad token), 3m0s ago</td><td data-label=\"Current IP\">N/A</td></tr></table>" >$t/dc/www/index.html && l=$(ddns_tool live "file://$t/dc/www/index.html") && [[ "$l" == "b.duckdns.org"$'"'"'\x1f'"'"'"Failure (bad token), 3m0s ago"$'"'"'\x1f'"'"'"bad"$'"'"'\x1f'"'"'"DuckDNS" ]] && render_statusboard_app | grep -q "DDNS_INTERNAL_URL" && render_statusboard_html | grep -q "data-cl" && render_statusboard_html | grep -q "data-add=" && render_statusboard_html | grep -q "const PAGE_VERSION = \"__MS_VERSION__\"" && render_statusboard_app | grep -q "/api/gluetun/servers" )'
    st "DDNS change recreates only DDNS-Updater" '( command -v python3 >/dev/null || exit 0; st_prep internet jellyfin tailscale core; MS_CONF_DIR=$t/da; MS_STATE_DIR=$t/da; mkdir -p $t/da; DDNS_RECORDS_FILE=$t/da/ddns-records.json; FOLDER_FOR_DATA=$t/da/none; save_secrets() { :; }; save_config() { :; }; require_config() { :; }; resolve_runtime() { :; }; load_secrets() { :; }; docker_up() { :; }; write_override() { echo override >>$t/da/calls; }; compose_run() { echo "compose $*" >>$t/da/calls; }; svc_enabled() { [[ "$1" == ddns-updater ]]; }; CFG[DDNS_PROVIDER]=records; ddns_tool catalog test $t/dd/docs >$t/da/ddns-catalog.json && ddns_apply_request "{\"op\":\"add\",\"provider\":\"duckdns\",\"fields\":{\"domain\":\"a.duckdns.org\",\"token\":\"t1\"}}" && ddns_apply >/dev/null && [[ "$(grep -c "^compose up" $t/da/calls)" == 1 ]] && grep -qx "compose up -d --no-deps ddns-updater" $t/da/calls && grep -qx override $t/da/calls && ! grep -qE "compose (pull|restart|stop|down)" $t/da/calls && [[ "$DDNS_CONFIG_RENDERED" == *a.duckdns.org* ]] && [[ $(ddns_pending_count) == 0 ]] && ddns_apply_request "{\"op\":\"add\",\"provider\":\"duckdns\",\"fields\":{\"domain\":\"b.duckdns.org\",\"token\":\"t2\"}}" && ddns_apply_request "{\"op\":\"add\",\"provider\":\"duckdns\",\"fields\":{\"domain\":\"c.duckdns.org\",\"token\":\"t3\"}}" && [[ $(ddns_pending_count) == 2 && "$(grep -c "^compose up" $t/da/calls)" == 1 ]] && id=$(ddns_record_id 1) && SECRETS[DDNS_${id^^}_TOKEN]=changed && [[ $(ddns_pending_count) == 3 ]] && ddns_apply >/dev/null && [[ $(ddns_pending_count) == 0 && "$(grep -c "^compose up" $t/da/calls)" == 2 ]] )'
    mkdir -p "$t/vr"; cat >"$t/vr/docker-compose.yaml" <<'FIX'
services:
  gluetun:
    image: g
    ports:
      - 8888:8888/tcp                         # Gluetun Local Network HTTP proxy
      - ${WEBUI_PORT_SONARR:?err}:8989        # WebUI Portal: Sonarr
      - ${WEBUI_PORT_JELLYFIN:?err}:8096      # WebUI Portal: Jellyfin
      - ${WEBUI_PORT_QBITTORRENT:?err}:${WEBUI_PORT_QBITTORRENT:?err}   # WebUI Portal: qBittorrent
      - ${QBIT_PORT:?err}:6881                # Transmission Torrent Port
      - ${TDARR_SERVER_PORT:?err}:${TDARR_SERVER_PORT:?err}   # Tdarr: Server Port
      - ${WEBUI_PORT_PLEX:?err}:32400         # WebUI Portal: Plex
      - 32410:32410/udp                         # Plex Network Port
  sonarr:
    network_mode: "service:gluetun"
  jellyfin:
    network_mode: "service:gluetun"
  plex:
    network_mode: "service:gluetun"
  qbittorrent:
    network_mode: "service:gluetun"
  tdarr:
    network_mode: "service:gluetun"
  tdarr-node:
    network_mode: "service:gluetun"
  chromium:
    networks:
      - mediastack
    ports:
      - ${WEBUI_PORT_CHROMIUM:?err}:${WEBUI_PORT_CHROMIUM:?err}
  homepage:
    image: h
FIX
    st "Audiobookshelf sign-in via Authentik" '( st_prep internet jellyfin tailscale core; CFG[CLOUDFLARE_DNS_ZONE]=example.org; svc_enabled() { [[ $1 =~ ^(audiobookshelf|authentik|traefik)$ ]]; }; SECRETS[ABS_OIDC_CLIENT_SECRET]=s3cr; b=$(render_abs_blueprint); [[ "$b" == *"client_secret: !Env MS_ABS_OIDC_CLIENT_SECRET"* && "$b" == *"url: https://audiobookshelf.example.org/auth/openid/callback"* && "$b" == *"scope-openid"* && "$b" != *s3cr* ]] && w=$(abs_auth_settings_json) && CFG[SERVICE_HOSTNAMES]="audiobookshelf=abs,audiobookshelf" && b=$(render_abs_blueprint) && [[ "$b" == *"url: https://abs.example.org/auth/openid/callback"* && "$b" == *"url: https://audiobookshelf.example.org/auth/openid/mobile-redirect"* ]] && [[ "$w" == *"\"authOpenIDSubfolderForRedirectURLs\":\"\""* && "$w" == *"\"authOpenIDIssuerURL\":\"https://auth.example.org/application/o/audiobookshelf/\""* && "$w" == *"\"authOpenIDClientSecret\":\"s3cr\""* && "$w" == *"\"authOpenIDAutoRegister\":false"* ]] && c="{\"authOpenIDGroupClaim\":null,${w#\{}" && abs_settings_match "$c" "$w" && ! abs_settings_match "${c/s3cr/x}" "$w" && ! abs_settings_match "${c/\"openid\"/\"x\"}" "$w" && in_list ABS_OIDC_CLIENT_SECRET "${SECRET_GENERATED[@]}" && in_list ABS_API_KEY "${SECRET_NON_ENV[@]}" && o=$(render_patch authentik) && [[ "$o" == *"- MS_ABS_OIDC_CLIENT_SECRET=\${ABS_OIDC_CLIENT_SECRET:?err}"*"volumes:"* ]] )'
    st "VPN choice recreates only what it must" '( require_config() { :; }; resolve_runtime() { :; }; load_secrets() { :; }; docker_up() { :; }; write_board_network() { :; }; write_homepage_config() { :; }; vpn_moved_on() { :; }; vpn_moved_off() { echo plex; }; DRY_RUN=0; n=0; write_override() { n=1; }; compose_run() { case "$*" in "config --services") printf "gluetun\nsonarr\nplex\ntraefik\nauthentik\n" ;; "config --quiet") ;; config) if (( n )); then printf "services:\n  gluetun:\n    image: g\n  sonarr:\n    network_mode: service:gluetun\n  plex:\n    image: p\n"; else printf "services:\n  sonarr:\n    network_mode: service:gluetun\n  plex:\n    network_mode: service:gluetun\n"; fi ;; esac; }; docker() { :; }; compose_stream() { echo "$*" >$t/vpnup; }; vpn_apps_apply >/dev/null && [[ "$(cat $t/vpnup)" == "up -d --no-deps --force-recreate gluetun sonarr plex" ]] && m=$(declare -f main_menu) && [[ "$m" == *menu_vpn_apps* ]] )'
    st "per-app VPN routing"               '( st_prep internet both tailscale core; svc_enabled() { true; }; f=$t/vr/docker-compose.yaml; VPN_COMPOSE=$f; CFG[VPN_ROUTING]="plex=direct tdarr=direct qbittorrent=direct homepage=vpn audiobookshelf=vpn"; CFG[CHROMIUM_VIA_VPN]=no; o=$(render_override "$f"); b() { awk -v s="  $1:" "\$0==s{f=1;next} /^  [a-z]/{f=0} f" <<<"$o"; }; g=$(b gluetun); [[ "$(vpn_moved_off | xargs)" == "plex tdarr tdarr-node" && "$(vpn_moved_on | xargs)" == "audiobookshelf" ]] && [[ "$g" == *"ports: !override"* && "$g" == *":8989"* && "$g" == *":8096"* && "$g" != *":32400"* && "$g" != *"32410"* && "$g" != *TDARR_SERVER_PORT* && "$g" == *"QBIT_PORT"* && "$g" == *"WEBUI_PORT_AUDIOBOOKSHELF:?err}:80"* && "$g" != *WEBUI_PORT_CHROMIUM* ]] && [[ "$(b plex)" == *"network_mode: !reset null"*"- mediastack"*":32400"*"32410:32410/udp"*"depends_on: !reset {}"* && "$(b tdarr-node)" == *"serverIP=tdarr"* && "$(b audiobookshelf)" == *"network_mode: \"service:gluetun\""* && "$(b audiobookshelf)" != *"WEBUI_PORT_AUDIOBOOKSHELF"* ]] && [[ -z "$(b qbittorrent)" && -z "$(b homepage | grep network_mode)" ]] && [[ "$(gluetun_port_owner "      - 32410:32410/udp   # Plex Network Port")" == plex && "$(gluetun_port_owner "      - \${QBIT_PORT:?err}:6881")" == qbittorrent ]] && CFG[VPN_ROUTING]=""; CFG[CHROMIUM_VIA_VPN]=yes; o=$(render_override "$f") && [[ "$(vpn_moved_on | xargs)" == "chromium" && -z "$(vpn_moved_off)" ]] && g=$(b gluetun) && [[ "$g" == *"    ports:"* && "$g" != *"!override"* && "$g" == *WEBUI_PORT_CHROMIUM* ]] && validate_key VPN_ROUTING "plex=direct abs=vpn" && ! validate_key VPN_ROUTING "plex=off" )'
    st "board: which apps use the VPN"     '( FOLDER_FOR_DATA=$t/nw; mkdir -p $t/nw/statusboard/app; svc_enabled() { true; }; compose_run() { printf "services:\n  sonarr:\n    network_mode: service:gluetun\n  ddns-updater:\n    networks:\n      mediastack: null\n  tailscale:\n    network_mode: host\nnetworks: {}\n"; }; write_board_network && f=$t/nw/statusboard/app/network.json && grep -q "\"name\":\"sonarr\",\"title\":\"Sonarr\",\"via\":\"vpn\"" $f && grep -q "\"name\":\"ddns-updater\",[^}]*\"via\":\"direct\",\"why\":\"must see your real home IP" $f && grep -q "\"name\":\"tailscale\",[^}]*\"via\":\"host\"" $f && render_statusboard_html | grep -q "function netTable" )'
    st "VPN published server list fallback" '( FOLDER_FOR_DATA=$t/vp; mkdir -p $t/vp/gluetun/servers; printf "{\"protonvpn\":{\"filepath\":\"/gluetun/servers/protonvpn.json\"}}" >$t/vp/gluetun/servers/manifest.json; printf "{\n  \"version\": 4,\n  \"timestamp\": 1790000000,\n  \"servers\": []}" >$t/vp/gluetun/servers/protonvpn.json; TS=1793528514; curl() { local o; while (( $# )); do [[ $1 == -o ]] && o=$2; shift; done; printf "{\n  \"version\": 4,\n  \"timestamp\": $TS,\n  \"servers\": []}" >"$o"; }; vpn_fetch_published_list protonvpn && grep -q "\"timestamp\": 1793528514" $t/vp/gluetun/servers/protonvpn.json && [[ "$VPN_PUB_INFO" == *2026-11-01* ]] && TS=1793000000 && ! vpn_fetch_published_list protonvpn && [[ "$VPN_PUB_INFO" == *"not newer"* ]] && grep -q 1793528514 $t/vp/gluetun/servers/protonvpn.json && ! vpn_fetch_published_list "../etc" )'
    st "DDNS state: no error-trap noise"    '( command -v python3 >/dev/null || exit 0; mkdir -p $t/dn/none/statusboard/app && o=$(bash -c '"'"'source <(sed "\$d" "$1"); t=$2; trap - ERR; set +e; MS_CONF_DIR=$t/dn; MS_STATE_DIR=$t/dn; DDNS_RECORDS_FILE=$t/dn/ddns-records.json; FOLDER_FOR_DATA=$t/dn/none; set_default_config 2>/dev/null; CFG[DDNS_PROVIDER]=records; save_secrets() { :; }; ddns_tool catalog test $t/dd/docs >$t/dn/ddns-catalog.json; ddns_save_records "[{\"id\":\"e1\",\"provider\":\"duckdns\",\"fields\":{\"domain\":\"a.duckdns.org\"},\"secret_fields\":[]}]"; set -E; trap "echo TRAPPED >&2" ERR; ddns_publish_board; ddns_fingerprint >/dev/null; ddns_pending_count >/dev/null; ddns_save_records "[]"; ddns_record_count >/dev/null; ddns_publish_board'"'"' _ "$SCRIPT_PATH" "$t" 2>&1) && [[ "$o" != *TRAPPED* ]] && grep -q "\"pending\": " $t/dn/none/statusboard/app/ddns-state.json )'
    st "WireGuard addresses + endpoint reset" '( [[ "$(wg_addresses_usable "10.2.0.2/32,2a07:b944::2:2/128")" == 10.2.0.2/32 && "$(wg_addresses_usable "10.64.1.2/32")" == 10.64.1.2/32 && "$(wg_addresses_usable "fd00::2/128")" == fd00::2/128 ]] && CFG[VPN_SERVICE_PROVIDER]=protonvpn CFG[VPN_ENDPOINT_IP]=1.2.3.4 CFG[VPN_ENDPOINT_PORT]=51820 CFG[WIREGUARD_PUBLIC_KEY]=x && vpn_normalize && [[ "${CFG[VPN_ENDPOINT_IP]}" == 1.2.3.4 && -z "$(vpn_wg_pubkey_env)" ]] && CFG[VPN_SERVICE_PROVIDER]=custom && [[ "$(vpn_wg_pubkey_env)" == x ]] && CFG[VPN_SERVICE_PROVIDER]=custom && CFG[VPN_TYPE]=wireguard && h=$(vpn_line_hints "ERROR VPN settings: provider settings: server selection: Wireguard server selection settings: endpoint IP is not set") && [[ "$h" == *"import your wg0.conf"* ]] && CFG[VPN_SERVICE_PROVIDER]=mullvad && h=$(vpn_line_hints "ERROR ... endpoint IP is not set") && [[ "$h" == *"must be blank"* ]] )'
    st "Gluetun server-list updater patch"  '( st_prep internet jellyfin tailscale core; CFG[VPN_SERVICE_PROVIDER]=mullvad; CFG[VPN_SERVERS_UPDATE_PERIOD]=480h; o=$(render_override "$t/y/docker-compose.yaml"); [[ "$o" == *"UPDATER_PERIOD=480h"* && "$o" != *PROTONVPN* ]] && CFG[VPN_SERVICE_PROVIDER]=protonvpn && o=$(render_override "$t/y/docker-compose.yaml") && [[ "$o" != *UPDATER_PERIOD* ]] && CFG[VPN_UPDATER_PROTON_EMAIL]=me@example.org && o=$(render_override "$t/y/docker-compose.yaml") && [[ "$o" != *UPDATER_PROTONVPN* && "$o" != *UPDATER_PERIOD* ]] && vpn_updates_on_host && mkdir -p $t/vs && MS_UNIT_DIR=$t/vs && systemctl() { :; }; run() { "$@"; }; write_file() { cat >"$1"; }; svc_enabled() { true; }; vpn_server_units >/dev/null && grep -qx "OnUnitActiveSec=480h" $t/vs/mediastack-vpn-servers.timer && grep -q -- "--helper vpn-servers --yes$" $t/vs/mediastack-vpn-servers.service && CFG[VPN_SERVERS_UPDATE_PERIOD]=off && o=$(render_override "$t/y/docker-compose.yaml") && [[ "$o" != *UPDATER_PERIOD* && "$o" != *UPDATER_PROTONVPN* ]] && validate_key VPN_SERVERS_UPDATE_PERIOD 480h && ! validate_key VPN_SERVERS_UPDATE_PERIOD 15d && validate_key SERVER_COUNTRIES "Switzerland,Netherlands" && ! validate_key SERVER_CITIES "a=b" )'
    st "portable backup crypto round-trip"  '( printf "secret data\n" | portable_encrypt "correct horse battery" >"$t/b.msbak" && is_portable_backup "$t/b.msbak" && [[ "$(portable_decrypt "$t/b.msbak" "correct horse battery")" == "secret data" ]] && ! portable_decrypt "$t/b.msbak" "wrong passphrase!!" >/dev/null 2>&1 && ! grep -q "secret data" "$t/b.msbak" )'
    st "--set validation"                   'validate_key CERT_MODE selfsigned && ! validate_key CERT_MODE self && validate_key ACCESS_MODE lan && ! validate_key DATA_STORAGE smb && validate_key MEDIA_REMOTE "//nas/media" && validate_key BACKUP_KEEP 7 && ! validate_key BACKUP_KEEP x && ! validate_key NOPE 1 && ! validate_key DOMAIN "a b"'
    st "v1.x config keeps old behaviour"    '( MS_CONF_DIR="$t/c3"; CONF_FILE="$t/c3/m.conf"; mkdir -p "$t/c3"; printf "%s\n" "DOMAIN='"'"'x.org'"'"'" >"$CONF_FILE"; REF_OVERRIDE=""; load_config; [[ ${CFG[ACCESS_MODE]} == internet && ${CFG[CERT_MODE]} == letsencrypt && ${CFG[SERVICE_PRESET]} == custom && ${CFG[TAILSCALE_CONTROL]} == headscale ]] )'
    st "compose version check without Docker" '( PATH=/nonexistent; e=$(compose_version 2>&1); [[ -z "$e" ]] && ! compose_version_ok 2>/dev/null )'
    st "new install defaults"               '( CONF_FILE="$t/none.conf"; REF_OVERRIDE=""; load_config; [[ ${CFG[SERVICE_PRESET]} == core && ${CFG[TAILSCALE_CONTROL]} == tailscale && ${CFG[BACKUP_FORMAT]} == host ]] )'
    st "placeholder detection"             'looks_placeholder X "1234567890abcdef1234" && looks_placeholder X "<user>" && ! looks_placeholder X "Sup3rS3cret"'
    st "secrets round-trip (openssl)"      '(
        MS_CONF_DIR="$t/conf"; SECRETS_FILE="$t/conf/secrets.enc"; KEY_FILE="$t/conf/.k"; CFG[SECRETS_BACKEND]=openssl
        DRY_RUN=0; LOG_FILE=""
        SECRETS=([VPN_PASSWORD]="p@ss'"'"'w\"rd \$x\\y" [PLEX_CLAIM]="claim-abc")
        save_secrets && SECRETS=() && SECRETS_LOADED=0 && load_secrets &&
        [[ "${SECRETS[VPN_PASSWORD]}" == "p@ss'"'"'w\"rd \$x\\y" && "${SECRETS[PLEX_CLAIM]}" == claim-abc ]] &&
        ! grep -q claim-abc "$SECRETS_FILE" && [[ $(stat -c %a "$SECRETS_FILE") == 600 ]] )'
    if [[ "$(secrets_backend_resolve)" == systemd-creds && $EUID -eq 0 ]]; then
        st "systemd-creds encrypt/decrypt"  '[[ "$(printf hello | systemd-creds encrypt --name=mediastack-selftest - - | systemd-creds decrypt --name=mediastack-selftest - -)" == hello ]]'
    fi
    rm -rf "$t"
    printf '\n  Result: %s%d passed%s, %s%d failed%s\n' "$G" "$pass" "$NC" "$( ((fail)) && echo "$R" || echo "$G")" "$fail" "$NC"
    _log_file SELFTEST "pass=$pass fail=$fail"
    [[ $fail -eq 0 ]]
}

# -----------------------------------------------------------------------------
# MENUS
# -----------------------------------------------------------------------------
# menu_action FN ARGS...  -- run in a subshell so a failure returns to the menu
menu_action() {
    local rc
    set +e
    ( set -e; "$@" )
    rc=$?
    set -e
    (( rc == 0 )) || log_warn "Action '$1' ended with rc=$rc (see $LOG_FILE)"
    return 0
}

menu_helpers() {
    printf '\n  %sPost-install helpers%s\n' "$B" "$NC"
    printf '  1) Secure Authentik database (grants)\n  2) Guacamole database + schema (Apply also does this)\n'
    printf '  3) Reset Authentik akadmin password\n  4) Show *ARR API keys (optionally store in vault)\n'
    printf '  5) Update Gluetun VPN server list now\n  6) VPN check (Gluetun health, errors, WireGuard handshake)\n'
    printf '  7) Traefik check (router errors, config files, served certificate)\n'
    printf '  8) Homarr: store API key and add the apps\n  9) Headscale: show / create the API key (Headplane sign-in)\n'
    printf '  A) Audiobookshelf: sign in with Authentik (store its API key)\n  0) Back\n'
    local ch; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) menu_action helper_authentik_db ;;
        2) menu_action helper_guacamole_db ;;
        3) menu_action helper_akadmin ;;
        4) menu_action helper_apikeys ;;
        5) menu_action vpn_update_servers ;;
        6) menu_action vpn_check ;;
        7) menu_action traefik_check ;;
        8) menu_action helper_homarr_key ;;
        9) menu_action helper_headscale_key ;;
        a|A) menu_action helper_abs_oidc ;;
    esac
}

show_banner() {
    load_config
    local cfg_state stack="docker not running" mode
    [[ -f "$CONF_FILE" ]] && cfg_state="${G}configured${NC}" || cfg_state="${Y}not configured${NC}"
    if docker_up; then
        stack="$(docker ps -q --filter "label=com.docker.compose.project=$PROJECT_NAME" | wc -l) running"
    fi
    (( DRY_RUN )) && mode="${Y}DRY-RUN${NC}" || mode="${G}LIVE${NC}"
    printf '\n  %s+------------------------------------------------------------+%s\n' "$C" "$NC"
    printf '  %s|%s  %sMediaStack Installer%s v%-8s  host: %-20s%s|%s\n' "$C" "$NC" "$B" "$NC" "$SCRIPT_VERSION" "$(hostname -s | cut -c1-20)" "$C" "$NC"
    printf '  %s+------------------------------------------------------------+%s\n' "$C" "$NC"
    printf '  Config: %b   Containers: %s   Mode: %b\n' "$cfg_state" "$stack" "$mode"
}

main_menu() {
    while :; do
        show_banner
        printf '\n  %sSetup%s\n' "$B" "$NC"
        printf '   1) Full install / reconfigure\n   2) Settings (paths, storage, services, ...)\n   3) Secrets\n'
        printf '  %sOperate%s\n' "$B" "$NC"
        printf '   4) Apply + pull updates   (converge, pull images, up)\n'
        printf '   5) Apply without pulling  (converge, up)\n'
        printf '   6) Stop stack             (containers down, data kept)\n'
        printf '   R) Restart containers     (all; no converge)\n'
        printf '   M) Containers             (one at a time: restart, stop, start, recreate, logs)\n'
        printf '   V) VPN apps               (which apps use the VPN)\n'
        printf '   A) Automatic updates      (%s)\n' "$(auto_update_desc)"
        printf '   7) Status\n   8) Post-install helpers\n   9) Logs\n   K) Certificate          (refresh, show, fetch key, push receiver)\n'
        printf '   L) URLs, ports and DNS names\n'
        printf '  %sMaintenance%s\n' "$B" "$NC"
        printf '   B) Backup / restore\n   C) Show settings (all keys)\n   U) Uninstall...\n   T) Toggle dry-run\n   S) Self-test\n   0) Quit\n\n'
        local ch; read -rp "  Choice: " ch || exit 0
        case "${ch,,}" in
            1) menu_action full_install ;;
            2) menu_settings ;;
            3) menu_secrets ;;
            4) menu_action stack_apply pull ;;
            5) menu_action stack_apply nopull ;;
            6) menu_action stack_stop ;;
            7) menu_action show_status ;;
            8) menu_helpers ;;
            9) menu_logs ;;
            k) menu_cert ;;
            l) menu_action show_urls ;;
            r) menu_action stack_restart ;;
            m) menu_containers ;;
            v) menu_vpn_apps ;;
            a) menu_auto_update ;;
            b) menu_backup ;;
            c) menu_action show_config ;;
            u) menu_uninstall ;;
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
$SCRIPT_NAME v$SCRIPT_VERSION -- MediaStack installer and lifecycle manager

Usage: sudo $(basename "$SCRIPT_PATH") [options] [action]

Actions (default: interactive menu)
  --install              Full install / reconfigure (wizard, secrets, Docker, account, apply)
  --apply                Converge files/.env/folders, pull images, start stack
  --start                Converge and start without pulling images
  --stop                 Stop stack (docker compose down; data kept)
  --restart              Restart the containers (no converge)
  --status               Show configuration, storage, certificate and container status
  --urls                 LAN URLs, HTTPS hostnames, published ports and the DNS records to create
  --logs [N] [SERVICE]   Last N container log lines (default 100), all services or one
  --show-config          Print every setting with its meaning
  --set KEY VALUE        Change one setting (validated; presets re-applied), then --apply
  --backup [--portable]  Back up settings, vault, compose folder and app data to BACKUP_DIR
                         (--portable: passphrase-encrypted, restores on any host)
  --restore FILE         Restore a backup (keyword RESTORE)
  --passphrase-file FILE Portable backup passphrase (first line), or set MS_BACKUP_PASSPHRASE
  --rekey                Re-encrypt the vault with the configured SECRETS_BACKEND
  --cert-refresh         Fetch / re-read the certificate, install it, reload Traefik if it changed
  --cert-show            Show the deployed certificate and what Traefik serves
  --cert-fetch-key       Create / show the SSH key used to fetch the certificate (CERT_MODE=fetch)
  --cert-push-setup [F|-] Set up the push receiver (user, forced-command key, sudoers); public key
                         from file F, stdin (-) or a prompt (CERT_MODE=push)
  --cert-receive         Push receiver: read chain + key on stdin (run by the forced SSH command)
  --process-requests     Apply status board change requests (run by the mediastack-requests.path unit)
  --auto-update          Update container images now, as the automatic-update timer does (Apply with pull,
                         AUTO_UPDATE_EXCLUDE kept, old images removed)
  --container ACTION [SERVICE]
                         restart | stop | start | recreate | logs | follow one container (and, for Gluetun,
                         the apps in its network); without SERVICE a numbered list to pick from
  --helper NAME          authentik-db | guacamole | akadmin | apikeys | vpn-servers | vpn-check | traefik-check
                         | homarr-key | headscale-key
  --settings             Settings menu (paths, network, storage, services, ...)
  --test-storage T       Trial-mount MEDIA or DATA share; check write + hardlinks
  --secrets              Secrets menu
  --uninstall            Remove MediaStack stack + compose/app-data folders (keyword UNINSTALL)
  --purge-docker         Remove Docker Engine host-wide (keyword PURGE-DOCKER)
  --compose ARGS...      Run 'docker compose' for the project with secrets injected
  --self-test            Run built-in tests (no root needed)
  --version | -h, --help

Options
  --dry-run              Show what would change; change nothing
  --yes                  Accept defaults for all prompts (non-interactive)
  --ref REF              Use this upstream commit/tag/branch for this run (saved on --install)
  --confirm KEYWORD      Pre-answer a typed confirmation (UNINSTALL, PURGE-DOCKER, RESTORE, DELETE-MEDIA)

Files
  $CONF_FILE    settings (0600)
  $SECRETS_FILE       encrypted secrets
  $MS_LOG_DIR/installer-*.log   run logs (newest $LOG_KEEP kept)
EOF
}

check_root() {
    [[ $EUID -eq 0 ]] && return 0
    command -v sudo >/dev/null 2>&1 || die "Run as root (sudo not found)."
    exec sudo -E bash "$SCRIPT_PATH" "$@"
}

acquire_lock() {
    exec 9>"$MS_LOCK_FILE"
    flock -n 9 || die "Another $SCRIPT_NAME run is in progress ($MS_LOCK_FILE)."
}

main() {
    local action="menu" helper="" arg1="" arg2="" ; local -a compose_args=() orig=("$@") set_kv=()
    while (( $# )); do
        case "$1" in
            --install)      action=install ;;
            --apply)        action=apply ;;
            --start)        action=start ;;
            --stop)         action=stop ;;
            --restart)      action=restart ;;
            --logs)         action=logs
                            if [[ "${2:-}" =~ ^[0-9]+$ ]]; then arg1=$2; shift; fi
                            if [[ -n "${2:-}" && "${2:-}" != -* ]]; then arg2=$2; shift; fi ;;
            --show-config)  action=showconfig ;;
            --set)          action="set"; (( $# >= 3 )) || die "--set needs KEY VALUE"; set_kv=("$2" "$3"); shift 2 ;;
            --backup)       action=backup ;;
            --portable)     BACKUP_FORMAT_OPT=portable ;;
            --restore)      action=restore; arg1=${2:-}; [[ -n "$arg1" ]] || die "--restore needs FILE"; shift ;;
            --passphrase-file) PASSPHRASE_FILE_OPT=${2:-}; [[ -n "$PASSPHRASE_FILE_OPT" ]] || die "--passphrase-file needs FILE"; shift ;;
            --rekey)        action=rekey ;;
            --cert-refresh) action=certrefresh ;;
            --cert-show)    action=certshow ;;
            --cert-fetch-key) action=certkey ;;
            --cert-push-setup) action=certpush
                            if [[ -n "${2:-}" && ( "${2:-}" == - || "${2:-}" != -* ) ]]; then arg1=$2; shift; fi ;;
            --cert-receive) action=certreceive ;;
            --process-requests) action=processrequests ;;
            --status)       action=status ;;
            --urls)         action=urls ;;
            --helper)       action=helper; helper=${2:-}; shift ;;
            --auto-update)  action=autoupdate ;;
            --container)    action=container; helper=${2:-}; arg1=${3:-}; shift 2 || true ;;
            --secrets)      action=secrets ;;
            --settings)     action=settings ;;
            --test-storage) action=teststorage; helper=${2:-MEDIA}; shift ;;
            --uninstall)    action=uninstall ;;
            --purge-docker) action=purge ;;
            --compose)      action=compose; shift; compose_args=("$@"); break ;;
            --self-test)    action=selftest ;;
            --dry-run)      DRY_RUN=1 ;;
            --yes|-y)       ASSUME_YES=1 ;;
            --ref)          REF_OVERRIDE=${2:-}; shift ;;
            --confirm)      CONFIRM_KEYWORD=${2:-}; shift ;;
            --version)      echo "$SCRIPT_NAME $SCRIPT_VERSION"; exit 0 ;;
            -h|--help)      usage; exit 0 ;;
            *)              usage >&2; die "Unknown option: $1" ;;
        esac
        shift
    done

    if [[ "$action" == selftest ]]; then
        set_default_config
        if self_test; then exit 0; else exit 1; fi
    fi

    check_root "${orig[@]}"
    case "$action" in certrefresh|certreceive) init_logging cert ;; processrequests) init_logging request ;; autoupdate) init_logging update ;; *) init_logging ;; esac
    if [[ "$action" == processrequests ]]; then   # a board request waits for a running menu/apply
        exec 9>"$MS_LOCK_FILE"; flock -w 900 9 || die "Busy: another run held the lock for 15 minutes."
    elif [[ "$action" == autoupdate ]]; then      # waits for a menu session / apply; skipped (and recorded) after 30 min
        exec 9>"$MS_LOCK_FILE"
        if ! flock -w 1800 9; then
            load_config; auto_update_write_state skipped "" "another installer run (an open menu?) held the lock for 30 minutes"
            die "Busy: another run held the lock for 30 minutes; automatic update skipped."
        fi
    elif [[ "$action" == certreceive ]]; then   # a push waits for a menu/apply run instead of failing
        exec 9>"$MS_LOCK_FILE"
        flock -w 300 9 || { printf '%s FAIL busy: another run held the lock for 5 minutes\n' "$CERT_RECEIVE_TAG"; exit 1; }
    else
        acquire_lock
    fi
    _log_file INFO "================================================"
    _log_file INFO "$SCRIPT_NAME v$SCRIPT_VERSION started action=$action dry_run=$DRY_RUN"
    [[ "$action" == certreceive ]] || self_update_installed
    _log_file INFO "User: $(id -un) (real: $REAL_USER)  PID: $$"
    _log_file INFO "================================================"

    case "$action" in
        menu)      is_tty || die "No terminal; use a CLI action (see --help)."; main_menu ;;
        install)   full_install ;;
        apply)     stack_apply pull ;;
        start)     stack_apply nopull ;;
        stop)      stack_stop ;;
        restart)   stack_restart ;;
        logs)      show_logs "${arg1:-100}" "$arg2" ;;
        showconfig) show_config ;;
        set)       cli_set "${set_kv[0]}" "${set_kv[1]}" ;;
        backup)    do_backup ;;
        restore)   do_restore "$arg1" ;;
        rekey)     secrets_rekey ;;
        certrefresh) cert_refresh || exit 1 ;;
        certshow)  cert_show ;;
        certkey)   ensure_config; cert_fetch_key ;;
        certpush)  cert_push_setup "$arg1" ;;
        certreceive) cert_receive ;;
        processrequests) process_requests ;;
        autoupdate) auto_update ;;
        status)    show_status ;;
        urls)      show_urls ;;
        secrets)   menu_secrets ;;
        settings)  is_tty || die "Settings menu needs a terminal."; menu_settings ;;
        teststorage) storage_test "${helper^^}" ;;
        container) [[ -n "$helper" ]] || die "Usage: --container restart|stop|start|recreate|logs|follow SERVICE"
                   if [[ -z "$arg1" ]]; then is_tty || die "Name the service: --container $helper SERVICE"
                       menu_prep || exit 1; pick_service arg1 "Container to $helper" all || exit 0; fi
                   ct_action "$helper" "$arg1" ;;
        uninstall) uninstall_stack ;;
        purge)     purge_docker_engine ;;
        compose)   require_config; resolve_runtime; load_secrets; compose_run "${compose_args[@]}" ;;
        helper)
            case "$helper" in
                authentik-db) helper_authentik_db ;;
                guacamole)    helper_guacamole_db ;;
                akadmin)      helper_akadmin ;;
                apikeys)      helper_apikeys ;;
                vpn-servers)  vpn_update_servers ;;
                vpn-check)    vpn_check ;;
                traefik-check) traefik_check ;;
                homarr-key)   helper_homarr_key ;;
                headscale-key) helper_headscale_key ;;
                abs-oidc)     helper_abs_oidc ;;
                *)            die "Unknown helper '$helper' (authentik-db|guacamole|akadmin|apikeys|vpn-servers|vpn-check|traefik-check|homarr-key|headscale-key)" ;;
            esac ;;
    esac
    _log_file INFO "Finished action=$action"
}

main "$@"
