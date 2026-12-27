#!/usr/bin/env bash
# =============================================================================
#  plex-date-fixer-installer.sh
#  Installer and lifecycle manager for plex-date-fixer: a web UI that sets Plex's "Recently Added"
#  dates from release dates after a server rebuild, with preview, undo and a schedule (Docker)
#
#  Version   : SCRIPT_VERSION below is the authoritative version string
#  Changelog : CHANGELOG.md (per-version history)
#  Docs      : README.md
#  Author    : netgeek1 & Claude (Anthropic)
#
#  Usage     : sudo ./plex-date-fixer-installer.sh              interactive menu
#              sudo ./plex-date-fixer-installer.sh --install    full install / reconfigure
#              sudo ./plex-date-fixer-installer.sh --help       all CLI flags
#
#  Requires  : bash 4.4+, Ubuntu or Debian (amd64/arm64), root (re-execs via sudo)
#              Self-contained: the app source (Dockerfile + app/) is embedded at the end of
#              this file. Docker and other prerequisites are installed when missing.
#  License   : MIT
# =============================================================================
set -Eeuo pipefail
umask 022

readonly SCRIPT_VERSION="1.1.1"
readonly SCRIPT_NAME="plex-date-fixer-installer"
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"
readonly SCRIPT_DIR

# -----------------------------------------------------------------------------
# PATHS (overridable via environment for testing; normal use leaves these alone)
# -----------------------------------------------------------------------------
PDF_CONF_DIR="${PDF_CONF_DIR:-/etc/plex-date-fixer}"
PDF_STATE_DIR="${PDF_STATE_DIR:-/var/lib/plex-date-fixer-installer}"
PDF_LOG_DIR="${PDF_LOG_DIR:-/var/log/plex-date-fixer}"
PDF_INSTALL_BIN="${PDF_INSTALL_BIN:-/usr/local/sbin/plex-date-fixer}"
PDF_LOCK_FILE="${PDF_LOCK_FILE:-/run/plex-date-fixer-installer.lock}"

CONF_FILE="$PDF_CONF_DIR/plex-date-fixer.conf"
SECRETS_FILE="$PDF_CONF_DIR/secrets.enc"
KEY_FILE="$PDF_CONF_DIR/.secrets.key"
LOG_KEEP=20

readonly PROJECT_NAME="plex-date-fixer"
readonly CONTAINER_PORT=8080
readonly PAYLOAD_MARK="__PDF_PAYLOAD__"
readonly PAYLOAD_END="__PDF_PAYLOAD_END__"   # payload sits in a never-executed heredoc (shellcheck-clean)
# Pinned default. Override with --set BASE_IMAGE ...
readonly DEFAULT_BASE_IMAGE="python:3.13-slim-bookworm"

# -----------------------------------------------------------------------------
# CONFIG MODEL (host/container settings -> $CONF_FILE). Library rules, title history and
# undo data live in the data volume (plex-date-fixer.db).
# -----------------------------------------------------------------------------
CONF_KEYS=( INSTALL_DIR DATA_DIR BACKUP_DIR BACKUP_KEEP PLEX_URL PLEX_VERIFY_TLS BIND_ADDRESS HOST_PORT CONTAINER_NAME IMAGE_NAME
            BASE_IMAGE BUILD_NETWORK TIMEZONE AUTH_USER SERVICE_USER SERVICE_UID SERVICE_GID
            RESTART_POLICY MEM_LIMIT LOG_MAX_SIZE LOG_MAX_FILE SECRETS_BACKEND BACKUP_FORMAT BACKUP_PASSPHRASE_FILE )
declare -A CFG=()
declare -A CONF_HELP=(
    [INSTALL_DIR]="Build context + compose file location"
    [DATA_DIR]="Persistent data volume (plex-date-fixer.db); owned by the service account"
    [BACKUP_DIR]="Where --backup writes archives"
    [BACKUP_KEEP]="Backup archives to keep (oldest pruned)"
    [PLEX_URL]="Plex server address, e.g. 192.168.0.10 or http://plex.lan:32400 (https:// and :32400 are added when left out)"
    [PLEX_VERIFY_TLS]="yes | no: check Plex's certificate (it is issued for *.plex.direct, so no unless you use that address)"
    [BIND_ADDRESS]="Host address to publish on (0.0.0.0 = all, or one IP; 127.0.0.1 behind a reverse proxy)"
    [HOST_PORT]="Host TCP port for the web UI (HTTP)"
    [CONTAINER_NAME]="Docker container name"
    [IMAGE_NAME]="Local image name (tag = app version)"
    [BASE_IMAGE]="Python base image (pin by tag or @sha256 digest)"
    [BUILD_NETWORK]="docker build network: default or host (host helps behind a local proxy)"
    [TIMEZONE]="Container timezone (release dates are set to noon in it)"
    [AUTH_USER]="Basic-auth username for the web UI (empty = no login; password is kept in the vault)"
    [SERVICE_USER]="Service account the container runs as (nologin, not in docker group)"
    [SERVICE_UID]="Fixed UID for a new service account (empty = system-assigned)"
    [SERVICE_GID]="Fixed GID for a new service account (empty = system-assigned)"
    [RESTART_POLICY]="unless-stopped | always | on-failure | no"
    [MEM_LIMIT]="Container memory limit, e.g. 128m (empty = none)"
    [LOG_MAX_SIZE]="docker json-file log size before rotation, e.g. 10m"
    [LOG_MAX_FILE]="docker log files to keep"
    [SECRETS_BACKEND]="auto | systemd-creds | openssl (vault encryption for the Plex token, TMDB key and web UI password)"
    [BACKUP_FORMAT]="host (restores on this host) | portable (passphrase-encrypted, restores on any host)"
    [BACKUP_PASSPHRASE_FILE]="Root-only file holding the portable-backup passphrase, for unattended backups (empty = ask)"
)

# -----------------------------------------------------------------------------
# SECRETS MODEL (encrypted -> $SECRETS_FILE)
# -----------------------------------------------------------------------------
SECRET_KEYS=( AUTH_PASS PLEX_TOKEN TMDB_KEY )
declare -A SECRETS=()
SECRETS_LOADED=0
CONFIG_LOADED=0

# -----------------------------------------------------------------------------
# RUNTIME STATE
# -----------------------------------------------------------------------------
DRY_RUN=0
ASSUME_YES=0
CONFIRM_KEYWORD=""
WATCHED=""                  # --watched all|movies|tv: --preview / --fix handle watched titles only
COMPLETE_SHOWS=0            # --complete-shows: with --watched, TV only when the whole show is watched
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
cleanup_tmp() { (( ${FROZEN:-0} )) && thaw_app; [[ -n "$PAYLOAD_TMP" && -d "$PAYLOAD_TMP" ]] && rm -rf -- "$PAYLOAD_TMP"; return 0; }
trap cleanup_tmp EXIT

init_logging() {
    mkdir -p "$PDF_LOG_DIR"
    chmod 750 "$PDF_LOG_DIR"
    LOG_FILE="$PDF_LOG_DIR/installer-$(date +%F_%H-%M-%S).log"
    : >"$LOG_FILE"
    chmod 640 "$LOG_FILE"
    local old
    while IFS= read -r old; do rm -f -- "$old"; done < <(ls -1t "$PDF_LOG_DIR"/installer-*.log 2>/dev/null | tail -n +$((LOG_KEEP + 1)))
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
    tmp=$(mktemp "$(dirname "$path")/.pdf-tmp.XXXXXX")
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
valid_plexurl()  { [[ -z "$1" || "$1" =~ ^(https?://)?([A-Za-z0-9._-]+|\[[0-9A-Fa-f:]+\])(:[0-9]{1,5})?/?$ ]]; }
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
        BACKUP_KEEP|LOG_MAX_FILE) valid_uint "$v" ;;
        PLEX_URL)                        valid_plexurl "$v" ;;
        PLEX_VERIFY_TLS)                 in_list "$v" yes no ;;
        BIND_ADDRESS)                    valid_bind "$v" ;;
        HOST_PORT)                       valid_port "$v" ;;
        CONTAINER_NAME|IMAGE_NAME)       valid_name "$v" ;;
        BASE_IMAGE)                      valid_image "$v" ;;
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
        [INSTALL_DIR]="/opt/plex-date-fixer"
        [DATA_DIR]="/opt/plex-date-fixer/data"
        [BACKUP_DIR]="/var/backups/plex-date-fixer"
        [BACKUP_KEEP]="10"
        [PLEX_URL]=""
        [PLEX_VERIFY_TLS]="no"
        [BIND_ADDRESS]="0.0.0.0"
        [HOST_PORT]="8097"
        [CONTAINER_NAME]="plex-date-fixer"
        [IMAGE_NAME]="plex-date-fixer"
        [BASE_IMAGE]="$DEFAULT_BASE_IMAGE"
        [BUILD_NETWORK]="default"
        [TIMEZONE]="$(detect_timezone)"
        [AUTH_USER]="admin"
        [SERVICE_USER]="plexdates"
        [SERVICE_UID]=""
        [SERVICE_GID]=""
        [RESTART_POLICY]="unless-stopped"
        [MEM_LIMIT]="512m"
        [LOG_MAX_SIZE]="10m"
        [LOG_MAX_FILE]="3"
        [SECRETS_BACKEND]="auto"
        [BACKUP_FORMAT]="host"
        [BACKUP_PASSPHRASE_FILE]=""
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
        printf '# Edit with the menu (Settings) or: %s --set KEY VALUE\n' "$(basename "$PDF_INSTALL_BIN")"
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
# SECRETS VAULT (Plex token, TMDB key, web UI password)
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
        printf '# plex-date-fixer-secrets v1 backend=%s\n' "$backend"
        case "$backend" in
            systemd-creds) systemd-creds encrypt --name=plex-date-fixer-secrets - - ;;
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
    [[ "$hdr" == "# plex-date-fixer-secrets v1 backend="* ]] || return 1
    backend=${hdr##*backend=}
    case "$backend" in
        systemd-creds) tail -n +2 "$SECRETS_FILE" | systemd-creds decrypt --name=plex-date-fixer-secrets - - ;;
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

# secrets_init  -- a login user needs a password in the vault; generate one if missing
secrets_init() {
    load_secrets
    if [[ -z "${CFG[AUTH_USER]}" ]]; then
        log_warn "Web UI login is OFF (AUTH_USER empty). Anyone who can reach port ${CFG[HOST_PORT]} can change dates in your Plex server."
        return 0
    fi
    if [[ -z "${SECRETS[AUTH_PASS]:-}" ]]; then
        (( DRY_RUN )) && { log_info "[dry-run] would generate a web UI password for '${CFG[AUTH_USER]}'"; return 0; }
        local pw; pw=$(openssl rand -base64 18 | tr -d '\n/+=' | cut -c1-16)
        SECRETS[AUTH_PASS]=$pw
        save_secrets
        printf '%s\n' "$pw" | write_file "$PDF_CONF_DIR/initial-web-password" 600 root:root
        log_ok "Generated web UI password for '${CFG[AUTH_USER]}': ${B}${pw}${NC}"
        log_info "Also saved to $PDF_CONF_DIR/initial-web-password (root-only). Change it with menu 2 > 3 or --password, then delete that file."
    else
        log_ok "Web UI login '${CFG[AUTH_USER]}': password present in the vault ($(secrets_file_backend))"
    fi
}

# set_web_password  -- prompt (or stdin with --yes) for a new web UI password
set_web_password() {
    ensure_config
    [[ -n "${CFG[AUTH_USER]}" ]] || die "Set a login user first (menu 2 > 2, or --set AUTH_USER name)."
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
    run rm -f -- "$PDF_CONF_DIR/initial-web-password"
    log_ok "Web UI password updated (takes effect on restart)."
}

# plex_pin_token VAR  -- "plex.tv/link" sign-in: shows a code, waits until it is entered, returns the account token.
# No password is typed here, and two-factor sign-in works.
plex_pin_token() {
    local __var=$1 __cid __reply __id __code __tok="" __i   # __names: the caller's variable must not be shadowed
    __cid="plex-date-fixer-$(openssl rand -hex 8)"
    local -a h=(-H "Accept: application/json" -H "X-Plex-Product: Plex Date Fixer" -H "X-Plex-Client-Identifier: $__cid")
    __reply=$(curl -fsS --max-time 20 -X POST "${h[@]}" "https://plex.tv/api/v2/pins") || { log_error "Could not reach plex.tv."; return 1; }
    __id=$(json_field id <<<"$__reply"); __code=$(json_field code <<<"$__reply")
    [[ "$__id" =~ ^[0-9]+$ && -n "$__code" ]] || { log_error "plex.tv sent no code."; return 1; }
    printf '\n  On any device, signed in as the server OWNER, open %shttps://plex.tv/link%s and enter:  %s%s%s\n  Waiting (Ctrl-C to cancel)' "$B" "$NC" "$B" "$__code" "$NC"
    for (( __i = 0; __i < 150; __i++ )); do
        sleep 4; printf '.'
        __reply=$(curl -fsS --max-time 20 "${h[@]}" "https://plex.tv/api/v2/pins/$__id" 2>/dev/null) || continue
        __tok=$(json_field authToken <<<"$__reply")
        [[ -n "$__tok" && "$__tok" != null ]] && break
        __tok=""
    done
    printf '\n'
    [[ -n "$__tok" ]] || { log_error "The code was not entered in time."; return 1; }
    printf -v "$__var" '%s' "$__tok"
}
# json_field NAME  -- first simple "NAME": value in JSON on stdin
json_field() { tr -d '\n' | grep -oE "\"$1\"[[:space:]]*:[[:space:]]*(\"[^\"]*\"|[A-Za-z0-9.-]+)" | head -n1 | sed -E 's/^"[^"]*"[[:space:]]*:[[:space:]]*//; s/^"//; s/"$//'; }

valid_token() { [[ "$1" =~ ^[A-Za-z0-9._-]{8,1000}$ ]]; }

# store_secret KEY VALUE
store_secret() {
    valid_token "$2" || { log_error "That doesn't look like a token or key (letters, digits, . _ - only)."; return 1; }
    load_secrets
    SECRETS[$1]=$2
    (( DRY_RUN )) || install -d -m 0700 "$PDF_CONF_DIR"
    save_secrets
}

# set_plex_token  -- sign in with a code, or paste a token (stdin when piped)
set_plex_token() {
    local tok="" ch=1
    if ! is_tty; then IFS= read -r tok || true
    else
        printf '   1) Sign in with a code at plex.tv/link (recommended)   2) Paste a token\n'
        ask ch "Choice" "1"
        if [[ "$ch" == 2 ]]; then read -rsp "  Plex token (hidden): " tok || true; echo
        else plex_pin_token tok || return 1; fi
    fi
    store_secret PLEX_TOKEN "$tok"
}

set_tmdb_key() {
    local key=""
    if is_tty; then
        log_info "Free key: themoviedb.org > Settings > API. Either the API Key or the API Read Access Token works."
        read -rsp "  TMDB key (hidden, Enter = skip): " key || true; echo
        [[ -n "$key" ]] || return 0
    else IFS= read -r key || true; fi
    store_secret TMDB_KEY "$key"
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
                                          --shell /usr/sbin/nologin --comment "plex-date-fixer service account")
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
is_source_dir() { [[ -f "$1/Dockerfile" && -f "$1/app/app.py" && -f "$1/app/static/index.html" ]]; }

# Embedded source: the end of this file holds "__PDF_PAYLOAD__ app=X sha256=Y" followed by a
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
        is_source_dir "$SOURCE_OVERRIDE" || die "--source $SOURCE_OVERRIDE has no Dockerfile + app/app.py + app/static/index.html"
        SRC_DIR=$(readlink -f "$SOURCE_OVERRIDE"); SRC_KIND="--source"; return 0
    fi
    if is_source_dir "$SCRIPT_DIR"; then SRC_DIR=$SCRIPT_DIR; SRC_KIND="checkout"; return 0; fi
    if has_payload; then
        PAYLOAD_TMP=$(mktemp -d "${TMPDIR:-/tmp}/pdf-src.XXXXXX")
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
    run cp -f "$src/Dockerfile" "$dst/Dockerfile"
    [[ -f "$src/.dockerignore" ]] && run cp -f "$src/.dockerignore" "$dst/.dockerignore"
    local f; for f in README.md QUICKSTART.md CHANGELOG.md LICENSE; do [[ -f "$src/$f" ]] && run cp -f "$src/$f" "$dst/$f"; done
    log_ok "Copied app v$APP_VERSION from $src to $dst"
}

install_self() {
    [[ "$SCRIPT_PATH" == "$PDF_INSTALL_BIN" ]] && return 0
    run install -m 0755 "$SCRIPT_PATH" "$PDF_INSTALL_BIN"
    run cp -f "$SCRIPT_PATH" "${CFG[INSTALL_DIR]}/src/$(basename "$SCRIPT_PATH")"
    log_ok "Installer available as $PDF_INSTALL_BIN"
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

port_spec() {
    local b=${CFG[BIND_ADDRESS]}
    [[ "$b" == *:* ]] && b="[$b]"
    printf '%s:%s:%s' "$b" "${CFG[HOST_PORT]}" "$CONTAINER_PORT"
}

render_compose() {
    resolve_ids
    cat <<EOF
# Generated by $SCRIPT_NAME v$SCRIPT_VERSION -- do not edit; change settings with the installer.
# The Plex token, TMDB key and web UI password are injected by the installer at start time, never written here.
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
      - "/tmp:size=16m,mode=1777"
    cap_drop: ["ALL"]
    security_opt: ["no-new-privileges:true"]
    environment:
      TZ: "${CFG[TIMEZONE]}"
      PDF_PLEX_URL: "${CFG[PLEX_URL]}"
      PDF_PLEX_VERIFY_TLS: "${CFG[PLEX_VERIFY_TLS]}"
      PDF_DISK_WARN_PCT: "$DISK_WARN_PCT"
      PDF_AUTH_USER: "${CFG[AUTH_USER]}"
EOF
    # shellcheck disable=SC2016   # compose expands these, not this script
    printf '      PDF_PLEX_TOKEN: "${PDF_PLEX_TOKEN:-}"\n      PDF_TMDB_KEY: "${PDF_TMDB_KEY:-}"\n'
    if [[ -n "${CFG[AUTH_USER]}" ]]; then
        printf '      PDF_AUTH_PASS: "${PDF_AUTH_PASS:?start with %s (it injects the web UI password)}"\n' "$SCRIPT_NAME"
    fi
    cat <<EOF
    ports:
      - "$(port_spec)"
    volumes:
      - "${CFG[DATA_DIR]}:/data"
EOF
    [[ -n "${CFG[MEM_LIMIT]}" ]] && printf '    mem_limit: "%s"\n' "${CFG[MEM_LIMIT]}"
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

# compose_run ARGS...  -- docker compose for this project, web UI password injected via the environment
compose_run() {
    local f; f=$(compose_file)
    # dry-run first: in a dry-run install the compose file was only "written" (printed), so it doesn't exist yet
    if (( DRY_RUN )); then run docker compose -f "$f" -p "$PROJECT_NAME" "$@"; return 0; fi
    [[ -f "$f" ]] || die "No compose file yet ($f). Run --install or --apply first."
    local -a g=(-f "$f" -p "$PROJECT_NAME")
    (( COMPOSE_QUIET )) && g=(--progress quiet "${g[@]}")
    _log_file RUN "docker compose ${g[*]} $*"
    load_secrets
    [[ -z "${CFG[AUTH_USER]}" || -n "${SECRETS[AUTH_PASS]:-}" ]] || die "Web UI password missing from the vault (run --password or --install)."
    PDF_AUTH_PASS="${SECRETS[AUTH_PASS]:-}" PDF_PLEX_TOKEN="${SECRETS[PLEX_TOKEN]:-}" PDF_TMDB_KEY="${SECRETS[TMDB_KEY]:-}" \
        docker compose "${g[@]}" "$@"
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
    # The data dir must belong to the service account (e.g. after a UID change)
    if [[ -d "${CFG[DATA_DIR]}" ]] && [[ -n "$(find "${CFG[DATA_DIR]}" ! -uid "$PUID" -print -quit 2>/dev/null)" ]]; then
        run chown -R "$PUID:$PGID" "${CFG[DATA_DIR]}"
        log_info "Re-owned ${CFG[DATA_DIR]} to $PUID:$PGID"
    fi
    run install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    log_ok "Install ${CFG[INSTALL_DIR]}  data ${CFG[DATA_DIR]} (${PUID}:${PGID}, 0700)  backups ${CFG[BACKUP_DIR]}"
}

# build_cmd [nocache]  -- prints the docker build argv, one per line
build_cmd() {
    local -a a=(docker build -t "$(image_ref)"
                --build-arg "BASE_IMAGE=${CFG[BASE_IMAGE]}"
                --build-arg "APP_VERSION=$(current_app_version)"
                --label "com.netgeek1.plex-date-fixer.installer=$SCRIPT_VERSION")
    [[ "${CFG[BUILD_NETWORK]}" != default ]] && a+=(--network "${CFG[BUILD_NETWORK]}")
    [[ "${1:-}" == nocache ]] && a+=(--no-cache --pull)
    a+=("${CFG[INSTALL_DIR]}/src")
    printf '%s\n' "${a[@]}"
}

stack_build() {   # stack_build [nocache]
    log_step "Build image $(image_ref)"
    local -a cmd; mapfile -t cmd < <(build_cmd "${1:-}")
    (( DRY_RUN )) || disk_guard
    run_logged "${cmd[@]}"
    log_ok "Image $(image_ref) built (base ${CFG[BASE_IMAGE]})"
    prune_old_images
}

# prune_old_images -- removes this installer's images of other versions unless a container uses them, then its
# untagged leftovers. Images of other projects are never touched.
prune_old_images() {
    local keep_a used ref n=0 kept=0 out freed
    keep_a=$(image_ref)
    used=$(docker ps -a --format '{{.Image}}' 2>/dev/null | sort -u) || used=""
    while read -r ref; do
        [[ -z "$ref" || "$ref" == "$keep_a" ]] && continue
        if grep -qxF "$ref" <<<"$used"; then kept=$((kept + 1)); continue; fi
        if (( DRY_RUN )); then log_info "[dry-run] docker rmi $ref"; continue; fi
        if docker rmi "$ref" >/dev/null 2>&1; then n=$((n + 1)); else kept=$((kept + 1)); fi
    done < <(docker images --filter "label=com.netgeek1.plex-date-fixer.installer" \
                 --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | { grep -v ':<none>$' || true; } | sort -u)
    (( DRY_RUN )) && { log_info "[dry-run] docker image prune --filter dangling=true --filter label=com.netgeek1.plex-date-fixer.installer"; return 0; }
    out=$(docker image prune -f --filter dangling=true --filter label=com.netgeek1.plex-date-fixer.installer 2>&1) || {
        log_warn "Could not remove untagged plex-date-fixer images: $out"; }
    freed=$(sed -n 's/.*[Rr]eclaimed space: *//p' <<<"$out")
    log_ok "Old plex-date-fixer images removed: $n older version tag(s)${freed:+, untagged ones freed $freed}; kept the current ($(current_app_version))$( (( kept )) && printf ' and %s still in use' "$kept" || true)"
}

# disk_low_list -- one line per filesystem (data folder, install folder, Docker's root) with 10% or less free:
# "<mount> <avail> <size> <pct free>". DISK_WARN_PCT overrides 10.
DISK_WARN_PCT=${DISK_WARN_PCT:-10}
disk_paths() {
    local droot; droot=$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || true)
    printf '%s\n' "${CFG[DATA_DIR]}" "${CFG[INSTALL_DIR]}" "${droot:-/var/lib/docker}" /
}
disk_low_list() {
    local p
    for p in $(disk_paths); do
        while [[ ! -e "$p" && "$p" != / ]]; do p=$(dirname "$p"); done
        df -P -k "$p" 2>/dev/null | awk 'NR==2'
    done | awk -v w="$DISK_WARN_PCT" '!seen[$6]++ && $2 > 0 {
        free = $4 * 100 / $2
        if (free <= w) printf "%s %.1fG %.1fG %.0f\n", $6, $4/1048576, $2/1048576, free }'
}

# disk_banner -- red warning under the menu header when a filesystem is low
disk_banner() {
    local low; low=$(disk_low_list) || true
    [[ -z "$low" ]] && return 0
    printf '\n  %s!! LOW DISK SPACE !!%s\n' "$R" "$NC"
    while read -r mnt avail size pct; do
        printf '  %s%s: %s free of %s (%s%%)%s\n' "$R" "$mnt" "$avail" "$size" "$pct" "$NC"
    done <<<"$low"
    printf '  Saving settings, builds and updates fail on a full disk. Press %sK%s for disk use and cleanup.\n' "$B" "$NC"
}

# disk_guard -- before a build: warn on low space; refuse below 1 GB free on Docker's disk (a build needs about 500 MB)
disk_guard() {
    local low; low=$(disk_low_list) || true
    [[ -z "$low" ]] && return 0
    log_warn "Low disk space: $(tr '\n' ';' <<<"$low" | sed 's/;$//')  (mount avail size %free). Run --disk."
    local droot avail_k; droot=$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)
    avail_k=$(df -P -k "$droot" 2>/dev/null | awk 'NR==2{print $4}')
    if [[ -n "$avail_k" ]] && (( avail_k < 1048576 )); then
        die "Less than 1 GB free for Docker ($droot): a build would fail part-way. Free space first (menu K, or --disk / --prune-images)."
    fi
}

# disk_cleanup_menu -- what can be removed, safest first; each asks first
disk_cleanup_menu() {
    disk_report
    local f
    printf '  %sCleanup%s (each asks first)\n' "$B" "$NC"
    printf '   1) Old plex-date-fixer images        (safe: this app'"'"'s older versions no container uses)\n'
    printf '   2) Docker build cache over 7 days  (all projects: they rebuild a bit slower once)\n'
    printf '   3) Unused Docker images            (all projects: images no container uses; re-pulled when needed)\n'
    printf '   4) Stopped containers              (all projects)\n'
    printf '   0) Back\n'
    ask f "Choice" "1"
    case "$f" in
        1) prune_old_images ;;
        2) confirm "Remove Docker build cache older than 7 days (all projects)?" && run_logged docker builder prune -f --filter until=168h ;;
        3) confirm "Remove every Docker image no container uses (all projects)?" && run_logged docker image prune -a -f ;;
        4) confirm "Remove all stopped containers (all projects)?" && run_logged docker container prune -f ;;
        *) return 0 ;;
    esac
    printf '\n'; df -h "${CFG[DATA_DIR]}" 2>/dev/null | sed 's/^/    /'
}

# disk_report -- where the space goes: the data folder, its parts, plex-date-fixer images, Docker's totals
disk_report() {
    log_step "Disk use"
    local d="${CFG[DATA_DIR]}"
    printf '\n  %sFree space%s\n' "$B" "$NC"
    df -h "$d" "${CFG[INSTALL_DIR]}" "$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)" 2>/dev/null \
        | awk 'NR==1 || !seen[$1]++' | sed 's/^/    /' || true
    printf '\n  %sData folder %s%s\n' "$B" "$d" "$NC"
    { du -sh "$d"/* 2>/dev/null || true; } | sort -rh | sed -n '1,12s/^/    /p'
    printf '\n  %splex-date-fixer images (old untagged ones show as <none>)%s\n' "$B" "$NC"
    docker image ls --filter label=com.netgeek1.plex-date-fixer.installer \
        --format '    {{.Repository}}:{{.Tag}}  {{.Size}}  {{.CreatedSince}}' 2>/dev/null || true
    printf '\n  %sDocker totals%s\n' "$B" "$NC"
    docker system df 2>/dev/null | sed 's/^/    /' || true
    printf '\n  Remove old plex-date-fixer images: sudo %s --prune-images\n' "$(basename "$PDF_INSTALL_BIN")"
    printf '  Docker build cache (all projects): docker builder prune   (your call: it is shared)\n\n'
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
    if [[ "$mode" != nobuild ]] || ! docker image inspect "$(image_ref)" >/dev/null 2>&1; then
        stack_build "$([[ "$mode" == nocache ]] && echo nocache || true)"
    fi
    stack_up
    state_set last_apply "$(date '+%F %T') app v$(current_app_version)"
}

stack_stop() {
    log_step "Stop container"
    ensure_config
    [[ -f "$(compose_file)" ]] || { log_info "Not installed."; return 0; }
    run_compose_logged down
    log_ok "Stopped (data kept in ${CFG[DATA_DIR]})"
}

# Restart via compose so a changed password / login user is picked up (docker restart keeps the old env)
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
    [[ "$b" == 127.0.0.1 || "$b" == ::1 ]] && log_info "Bound to loopback: publish it through your reverse proxy (e.g. plexdates.<domain> with the wildcard cert)."
    return 0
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
    printf '    %-16s %s\n' "Data" "${CFG[DATA_DIR]}"
    printf '    %-16s %s\n' "Plex" "${CFG[PLEX_URL]:-not set}"
    printf '    %-16s %s\n' "Account" "${CFG[SERVICE_USER]} ($(id -u "${CFG[SERVICE_USER]}" 2>/dev/null || echo '?'):$(id -g "${CFG[SERVICE_USER]}" 2>/dev/null || echo '?'))"
    printf '    %-16s %s\n' "Vault" "$( [[ -f "$SECRETS_FILE" ]] && echo "$SECRETS_FILE ($(secrets_file_backend))" || echo "not created")"
    if docker_up; then
        printf '    %-16s %s / health %s\n' "Container" "$(container_state)" "$(container_health)"
        is_running && show_urls
    else
        printf '    %-16s %s\n' "Container" "docker not running"
    fi
    return 0
}

show_logs() {   # show_logs [N] [follow]
    ensure_config
    local n=${1:-100}
    if [[ "${2:-}" == follow ]]; then docker logs -f --tail "$n" "${CFG[CONTAINER_NAME]}"
    else docker logs --tail "$n" "${CFG[CONTAINER_NAME]}" 2>&1; fi
}

state_get() { cat "$PDF_STATE_DIR/$1" 2>/dev/null || true; }
state_set() { (( DRY_RUN )) && return 0; mkdir -p "$PDF_STATE_DIR"; printf '%s\n' "$2" >"$PDF_STATE_DIR/$1"; }

# -----------------------------------------------------------------------------
# DATES (preview / apply from this host, without the browser)
# -----------------------------------------------------------------------------
# api_call METHOD PATH [curl args...]  -- talk to the running app on its published port
api_call() {
    local m=$1 p=$2; shift 2
    local host=${CFG[BIND_ADDRESS]}
    [[ "$host" == 0.0.0.0 ]] && host=127.0.0.1
    [[ "$host" == "::" ]] && host="::1"
    [[ "$host" == *:* ]] && host="[$host]"
    is_running || die "Container is not running (menu 5 / --start)."
    local -a auth=()
    if [[ -n "${CFG[AUTH_USER]}" ]]; then
        load_secrets
        auth=(-K - -H "X-Plex-Date-Fixer: 1")   # credentials on stdin, never on the command line
        printf 'user = "%s:%s"\n' "${CFG[AUTH_USER]}" "${SECRETS[AUTH_PASS]//\"/\\\"}" \
            | curl -fsS -X "$m" "${auth[@]}" "$@" "http://${host}:${CFG[HOST_PORT]}${p}"
    else
        curl -fsS -X "$m" -H "X-Plex-Date-Fixer: 1" "$@" "http://${host}:${CFG[HOST_PORT]}${p}"
    fi
}

# wait_job  -- follow the running job, then print its result. Fails when the job failed.
wait_job() {
    local out last="" line
    while :; do
        out=$(api_call GET /api/summary.txt) || die "Lost contact with the app."
        [[ "$out" == state=running* ]] || break
        line=$(sed -n 2p <<<"$out")
        [[ "$line" != "$last" ]] && { is_tty && printf '\r\e[K    %s' "$line"; last=$line; }
        sleep 1
    done
    is_tty && printf '\r\e[K'
    tail -n +2 <<<"$out" | sed 's/^/    /'
    [[ "$out" != state=error* ]]
}

dates_preview() {
    ensure_config
    local body='{}'
    [[ -n "$WATCHED" ]] && body=$(printf '{"watched":{"what":"%s","complete":%s}}' "$WATCHED" "$( (( COMPLETE_SHOWS )) && echo true || echo false)")
    (( DRY_RUN )) && { run curl -X POST /api/preview -d "$body"; return 0; }
    log_step "Preview$([[ -n "$WATCHED" ]] && printf ' of watched titles only: %s' "$WATCHED" || true) (nothing in Plex changes)"
    api_call POST /api/preview -H 'Content-Type: application/json' -d "$body" >/dev/null || die "Could not start: something is already running (see the web UI)."
    wait_job || die "The preview failed."
    log_info "Title by title: the Dates tab in the web UI."
}

# dates_fix  -- preview, then apply after a yes (--yes applies without asking)
dates_fix() {
    dates_preview
    (( DRY_RUN )) && return 0
    if (( ! ASSUME_YES )); then confirm "Apply these changes to Plex? (can be undone in the web UI under History)" n || { log_info "Nothing changed."; return 0; }; fi
    log_step "Apply"
    api_call POST /api/apply >/dev/null || die "Could not apply: see the web UI."
    wait_job || die "The run failed. Dates set before that are listed under History."
    log_ok "Done"
}

# -----------------------------------------------------------------------------
# BACKUP / RESTORE
# -----------------------------------------------------------------------------
readonly PORTABLE_MAGIC="PDF-BACKUP v1 portable"
readonly PORTABLE_ITER=600000
readonly PASSPHRASE_MIN=12

# list_backups  -- newest first, both formats
list_backups() {
    [[ -d "${CFG[BACKUP_DIR]}" ]] || return 0
    find "${CFG[BACKUP_DIR]}" -maxdepth 1 -type f \( -name 'plex-date-fixer-*.tar.gz' -o -name 'plex-date-fixer-*.pdfbak' \) \
        -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2-
}

prune_backups() {
    local old
    while IFS= read -r old; do rm -f -- "$old"; log_info "Pruned $old"; done \
        < <(list_backups | tail -n +$(( CFG[BACKUP_KEEP] + 1 )))
}

# Pause the container while its database is copied, so the copy is of one moment.
FROZEN=0
freeze_app() { docker_up && is_running && docker pause "${CFG[CONTAINER_NAME]}" >/dev/null 2>&1 && FROZEN=1; return 0; }
thaw_app()   { (( FROZEN )) && docker unpause "${CFG[CONTAINER_NAME]}" >/dev/null 2>&1; FROZEN=0; return 0; }

do_backup() {
    ensure_config
    local fmt=${BACKUP_FORMAT_OPT:-${CFG[BACKUP_FORMAT]}}
    if [[ "$fmt" == portable ]]; then do_backup_portable; return; fi
    log_step "Backup (this host)"
    [[ -d "${CFG[DATA_DIR]}" ]] || die "Nothing to back up (${CFG[DATA_DIR]} missing)."
    local out; out="${CFG[BACKUP_DIR]}/plex-date-fixer-$(date +%Y%m%d-%H%M%S).tar.gz"
    run install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    local -a items=("${CFG[DATA_DIR]#/}" "${CONF_FILE#/}")
    [[ -f "$SECRETS_FILE" ]] && items+=("${SECRETS_FILE#/}")
    [[ -f "$KEY_FILE" ]] && items+=("${KEY_FILE#/}")
    if (( DRY_RUN )); then run tar -czf "$out" -C / "${items[@]}"; return 0; fi
    freeze_app
    ( umask 077; tar -czf "$out" -C / "${items[@]}" ) || { thaw_app; rm -f -- "$out"; die "Writing the backup failed."; }
    thaw_app
    chmod 600 "$out"
    log_ok "Backup written: $out ($(du -h "$out" | cut -f1))"
    log_warn "The archive holds your title history and the vault (Plex token) with its key: keep it private."
    [[ "$(secrets_file_backend)" == systemd-creds ]] && \
        log_warn "Vault backend is systemd-creds (host/TPM-bound): this backup restores on THIS host only. Use --backup --portable to restore elsewhere."
    prune_backups
}

# get_passphrase VAR new|existing
#   --passphrase-file, then $PDF_BACKUP_PASSPHRASE, then BACKUP_PASSPHRASE_FILE, then a prompt
get_passphrase() {
    local __var=$1 mode=$2 __p="" __src="" __b=""
    if [[ -n "$PASSPHRASE_FILE_OPT" ]]; then __src=$PASSPHRASE_FILE_OPT
    elif [[ -n "${PDF_BACKUP_PASSPHRASE:-}" ]]; then __p=$PDF_BACKUP_PASSPHRASE
    elif [[ -n "${CFG[BACKUP_PASSPHRASE_FILE]:-}" && -f "${CFG[BACKUP_PASSPHRASE_FILE]}" ]]; then __src=${CFG[BACKUP_PASSPHRASE_FILE]}
    fi
    if [[ -n "$__src" ]]; then
        [[ -r "$__src" ]] || die "Cannot read passphrase file $__src"
        [[ "$(stat -c %a "$__src")" =~ ^[4-7]00$ ]] || log_warn "$__src is readable by others; chmod 600 it."
        IFS= read -r __p <"$__src" || true
    elif [[ -z "$__p" ]]; then
        is_tty || die "A portable backup needs a passphrase: --passphrase-file FILE, PDF_BACKUP_PASSPHRASE, or BACKUP_PASSPHRASE_FILE."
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
    local out; out="${CFG[BACKUP_DIR]}/plex-date-fixer-$(date +%Y%m%d-%H%M%S).pdfbak"
    if (( DRY_RUN )); then log_info "[dry-run] would write the passphrase-encrypted archive $out"; return 0; fi
    local pp; get_passphrase pp new
    install -d -m 0700 -o root -g root "${CFG[BACKUP_DIR]}"
    local st k; st=$(mktemp -d "${CFG[BACKUP_DIR]}/.stage.XXXXXX")
    chmod 700 "$st"
    # shellcheck disable=SC2064
    trap "rm -rf -- '$st'; trap - RETURN" RETURN
    mkdir -p "$st/b/data"
    freeze_app
    tar -C "${CFG[DATA_DIR]}" -cf - . | tar -C "$st/b/data" -xf - || { thaw_app; die "Copying the data failed."; }
    thaw_app
    [[ -f "$CONF_FILE" ]] && cp "$CONF_FILE" "$st/b/host.conf"
    ( umask 077; : >"$st/b/secrets.env"
      for k in "${!SECRETS[@]}"; do printf '%s=%s\n' "$k" "$(printf '%s' "${SECRETS[$k]}" | base64 -w0)"; done >"$st/b/secrets.env"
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
    log_info "  sudo ./plex-date-fixer-installer.sh --restore $(basename "$out")"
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
    if grep -vqE "^(${CFG[DATA_DIR]#/}(/.*)?|${PDF_CONF_DIR#/}(/.*)?)$" <<<"$list"; then
        die "Archive contains paths outside ${CFG[DATA_DIR]} and $PDF_CONF_DIR; refusing."
    fi
    local vb; vb=$(tar -xzOf "$file" "${SECRETS_FILE#/}" 2>/dev/null | head -n1 | sed -n 's/.*backend=//p')
    [[ "$vb" == systemd-creds ]] && log_warn "This archive's vault is host/TPM-bound (systemd-creds): it restores only on the host that made it."
    log_warn "This replaces ${CFG[DATA_DIR]} (library rules, title history, undo data) and the installer vault/settings."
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
    st=$(mktemp -d "${TMPDIR:-/tmp}/pdf-restore.XXXXXX"); chmod 700 "$st"
    # shellcheck disable=SC2064
    trap "rm -rf -- '$st'; trap - RETURN" RETURN
    portable_decrypt "$file" "$pp" 2>/dev/null | tar -xzf - -C "$st" --no-same-owner 2>/dev/null \
        || die "Cannot decrypt $file: wrong passphrase, or the file is damaged."
    [[ -f "$st/manifest" && -f "$st/secrets.env" && -d "$st/data" && -f "$st/SHA256SUMS" ]] \
        || die "$file is not a complete plex-date-fixer backup."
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
        log_info "Keeping this host's container settings ($CONF_FILE); restoring the data, Plex token, TMDB key and web UI password."
    fi
    log_warn "This replaces ${CFG[DATA_DIR]} (library rules, title history, undo data) and the stored token, key and password."
    confirm_typed RESTORE || { log_info "Cancelled."; return 0; }
    (( DRY_RUN )) && { log_info "[dry-run] would stop, restore data + secrets, build and start"; return 0; }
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
    install -d -m 0700 "$PDF_CONF_DIR"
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
    log_warn "Removes the container, image, compose file and build context (${CFG[INSTALL_DIR]}/src)."
    log_info "Data (${CFG[DATA_DIR]}), settings and the vault are kept unless you also purge them."
    confirm_typed UNINSTALL || { log_info "Cancelled."; return 0; }
    if docker_up && [[ -f "$(compose_file)" ]]; then
        run_compose_logged down --rmi local || true
    fi
    docker_up && run docker image rm "$(image_ref)" >/dev/null 2>&1 || true
    safe_path "${CFG[INSTALL_DIR]}/src" && run rm -rf -- "${CFG[INSTALL_DIR]}/src"
    run rm -f -- "$(compose_file)"
    run rm -f -- "$PDF_INSTALL_BIN"
    log_ok "Plex Date Fixer removed."
    if confirm "Also purge data, settings and the vault (title history and undo data)?" n; then
        log_warn "Purging is permanent. Make a backup first if unsure (--backup)."
        if confirm_typed PURGE-DATA; then
            safe_path "${CFG[DATA_DIR]}" && run rm -rf -- "${CFG[DATA_DIR]}"
            run rm -f -- "$CONF_FILE" "$SECRETS_FILE" "$KEY_FILE" "$PDF_CONF_DIR/initial-web-password"
            run rmdir --ignore-fail-on-non-empty "${CFG[INSTALL_DIR]}" "$PDF_CONF_DIR" 2>/dev/null || true
            run rm -rf -- "$PDF_STATE_DIR"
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
    log_step "Install / reconfigure Plex Date Fixer"
    ensure_config
    [[ -f "$CONF_FILE" ]] && log_info "Existing settings found; press Enter to keep each value."
    wizard_plex
    wizard_network
    wizard_login
    wizard_paths
    save_config
    stack_apply build
    check_connection
    log_step "Done"
    show_urls
    log_info "Next: in the web UI, choose libraries, save, then Preview changes. Nothing in Plex changes until you apply."
    log_info "Manage it later with: sudo $(basename "$PDF_INSTALL_BIN")"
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

wizard_plex() {
    printf '\n  %sPlex and TMDB%s\n' "$B" "$NC"
    ask_valid PLEX_URL "Plex server address (IP or URL)"
    load_secrets
    if [[ -n "${SECRETS[PLEX_TOKEN]:-}" ]]; then log_ok "Plex token: in the vault (change it with --plex)"
    elif is_tty && (( ! ASSUME_YES )); then set_plex_token || log_warn "No Plex token yet. Add it later with --plex."
    else log_warn "No Plex token yet. Add it with --plex, then --restart."; fi
    if [[ -n "${SECRETS[TMDB_KEY]:-}" ]]; then log_ok "TMDB key: in the vault (change it with --tmdb)"
    elif is_tty && (( ! ASSUME_YES )); then set_tmdb_key || log_warn "No TMDB key yet. Add it later with --tmdb."
    else log_warn "No TMDB key: movies use Plex's release date until you add one with --tmdb."; fi
}

# check_connection  -- ask the running app whether it reaches Plex and TMDB
check_connection() {
    (( DRY_RUN )) && return 0
    local out e
    out=$(api_call GET /api/connection) || { log_warn "Could not ask the app about its connection; see the web UI."; return 0; }
    if [[ "$out" =~ \"plex\":[[:space:]]*\{[^}]*\"ok\":[[:space:]]*true ]]; then
        log_ok "Connected to Plex: $(json_field name <<<"$out")"
    else
        e=$(json_field error <<<"${out#*\"plex\"}"); log_error "Not connected to Plex: ${e:-unknown error}"
    fi
    if [[ "$out" =~ \"tmdb\":[[:space:]]*\{[^}]*\"ok\":[[:space:]]*true ]]; then log_ok "TMDB key works"
    else e=$(json_field error <<<"${out#*\"tmdb\"}"); log_warn "TMDB: ${e:-unknown error}"; fi
}

# connect_plex  -- address + token, then restart (menu P / --plex)
connect_plex() {
    ensure_config
    if is_tty; then ask_valid PLEX_URL "Plex server address (IP or URL)"; save_config; fi
    set_plex_token || return 1
    if [[ -f "$(compose_file)" ]]; then stack_apply nobuild; check_connection; fi
}
connect_tmdb() {
    ensure_config
    set_tmdb_key || return 1
    if [[ -f "$(compose_file)" ]]; then stack_apply nobuild; check_connection; fi
}

wizard_network() {
    printf '\n  %sNetwork%s\n' "$B" "$NC"
    ask_valid BIND_ADDRESS "Bind address (0.0.0.0 = all interfaces, 127.0.0.1 = reverse proxy only)"
    ask_valid HOST_PORT    "Host port"
    ask_valid TIMEZONE     "Timezone"
}

wizard_login() {
    printf '\n  %sWeb UI login%s (HTTP basic auth)\n' "$B" "$NC"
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
    [[ -z "$v" ]] && { log_warn "No login: anyone who can reach the port can change dates in your Plex server."; return 0; }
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
            (( DRY_RUN )) || { install -d -m 0700 "$PDF_CONF_DIR"; save_secrets; }
            run rm -f -- "$PDF_CONF_DIR/initial-web-password"
        else
            unset 'SECRETS[AUTH_PASS]'   # secrets_init generates and shows one
        fi
    fi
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
        printf '\n   1) Network (bind, port, timezone)   2) Paths   3) Container (image pin, limits, logs, backups)\n'
        printf '   4) Service account / vault          5) Edit one key\n'
        printf '   A) Save + apply   W) Save only   R) Re-encrypt vault   0) Back (discard unsaved)\n'
        local ch k v; read -rp "  Choice: " ch || return 0
        case "${ch,,}" in
            1) wizard_network ;;
            2) wizard_paths ;;
            3) wizard_container ;;
            4) wizard_account ;;
            5) read -rp "  Key: " k || true; [[ -n "$k" ]] && { ask v "$k" "${CFG[$k]:-}"; ( set_conf_value "$k" "$v" ) && CFG[$k]=$v; } ;;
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
        printf '   1) Container / host    (port, bind, paths, image pin, account, vault)\n'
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

menu_dates() {
    ensure_config
    printf '\n  %sDates%s\n   1) Preview (changes nothing)\n   2) Preview, then apply\n   3) Watched titles only: preview\n   4) Watched titles only: preview, then apply\n   0) Back\n' "$B" "$NC"
    local ch; read -rp "  Choice: " ch || return 0
    case "$ch" in 1) menu_action dates_preview ;; 2) menu_action dates_fix ;;
        3|4)
            ask WATCHED "Which: all, movies or tv" "all"
            if ! in_list "$WATCHED" all movies tv; then log_warn "Enter all, movies or tv."; WATCHED=""; return 0; fi
            COMPLETE_SHOWS=0
            [[ "$WATCHED" != movies ]] && confirm "TV: only shows watched to the end?" n && COMPLETE_SHOWS=1
            if [[ "$ch" == 3 ]]; then menu_action dates_preview; else menu_action dates_fix; fi
            WATCHED=""; COMPLETE_SHOWS=0 ;;
    esac
    return 0
}

menu_logs() {
    ensure_config
    printf '\n   1) Container log (last 100)   2) Follow container log (Ctrl-C to stop)\n'
    printf '   3) Installer run logs\n   0) Back\n'
    local ch; read -rp "  Choice: " ch || return 0
    case "$ch" in
        1) show_logs 100 | sed 's/^/  /' ;;
        2) show_logs 50 follow || true ;;
        3) ls -1t "$PDF_LOG_DIR"/installer-*.log 2>/dev/null | head -n 10 | sed 's/^/  /'
           local f; f=$(ls -1t "$PDF_LOG_DIR"/installer-*.log 2>/dev/null | sed -n 2p)
           [[ -n "$f" ]] && { printf '\n  %sPrevious run: %s%s\n' "$B" "$f" "$NC"; tail -n 40 "$f" | sed 's/^/  /'; } ;;
    esac
    return 0
}

menu_uninstall() {
    printf '\n   1) Uninstall Plex Date Fixer (keyword UNINSTALL; data kept unless purged)\n   0) Back\n'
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
    st "port 8097 valid / 70000 invalid"   'valid_port 8097 && ! valid_port 70000 && ! valid_port 0'
    st "bind 0.0.0.0 / ::1 valid"          'valid_bind 0.0.0.0 && valid_bind ::1 && ! valid_bind 999.1.1.1'
    st "login is on by default"            '[[ "${CFG[AUTH_USER]}" == admin ]]'
    st "web user rules"                    'valid_webuser "" && valid_webuser user@x.net && ! valid_webuser "a b" && ! valid_webuser "a:b"'
    st "safe_path refuses /, /opt, /home/x" '! safe_path / && ! safe_path /opt && ! safe_path /home/username && safe_path /opt/plex-date-fixer'
    st "safe_path refuses .."              '! safe_path /opt/x/../etc'
    st "abs path rejects spaces / \$"      '! valid_abs_path "/opt/a b" && ! valid_abs_path "/opt/\$x" && valid_abs_path /opt/x'
    st "image pin accepts digest"          "valid_image python:3.13-slim-bookworm && valid_image \"python:3.13@sha256:$(printf 'a%.0s' {1..64})\""
    # (render once into a variable: 'render | grep -q' trips pipefail when grep closes the pipe early)
    st "compose renders without login"     'CFG[AUTH_USER]=""; c=$(render_compose); grep -q "PDF_AUTH_USER: \"\"" <<<"$c" && ! grep -q PDF_AUTH_PASS <<<"$c"'
    st "compose requires injected password" 'CFG[AUTH_USER]=user; c=$(render_compose); grep -qF "PDF_AUTH_PASS: \"\${PDF_AUTH_PASS:?" <<<"$c"'
    st "compose hardened"                  'c=$(render_compose); grep -q "read_only: true" <<<"$c" && grep -q cap_drop <<<"$c" && grep -q no-new-privileges <<<"$c"'
    st "compose has no secrets"            'SECRETS[AUTH_PASS]=topsecret123; CFG[AUTH_USER]=user; c=$(render_compose); ! grep -q topsecret123 <<<"$c"'
    st "port spec brackets IPv6"           'CFG[BIND_ADDRESS]=::1; [[ "$(port_spec)" == "[::1]:8097:8080" ]]'
    st "openssl present"                   'command -v openssl'
    st "openssl vault round-trip"          "KEY_FILE=$t/k SECRETS_FILE=$t/s; printf 'AUTH_PASS=eA==\n' | secrets_encrypt_to openssl $t/s && [[ \"\$(secrets_decrypt)\" == 'AUTH_PASS=eA==' ]]"
    st "portable encrypt round-trip"       "printf 'hello' | portable_encrypt 'passphrase-123' >$t/p && is_portable_backup $t/p && [[ \"\$(portable_decrypt $t/p 'passphrase-123')\" == hello ]]"
    st "portable wrong passphrase fails"   "! portable_decrypt $t/p 'wrong-passphrase' 2>/dev/null | grep -q hello"
    st "build cmd pins base + label"       'c=$(build_cmd); grep -qx -- "BASE_IMAGE=${CFG[BASE_IMAGE]}" <<<"$c" && grep -q "com.netgeek1.plex-date-fixer.installer" <<<"$c"'
    st "build cmd nocache pulls"           'c=$(build_cmd nocache); grep -qx -- --no-cache <<<"$c" && grep -qx -- --pull <<<"$c"'
    st "vault keeps all three secrets"     '[[ "${SECRET_KEYS[*]}" == "AUTH_PASS PLEX_TOKEN TMDB_KEY" ]]'
    st "plex address rules"                'valid_plexurl 192.168.0.10 && valid_plexurl http://plex.lan:32400 && ! valid_plexurl "http://x/\$(id)" && ! valid_plexurl "a b"'
    st "json field parser"                 '[[ "$(json_field authToken <<<"{\"id\": 12,\"authToken\":null}")" == null && "$(json_field code <<<"{\"id\":12, \"code\": \"AB12\"}")" == AB12 && "$(json_field id <<<"{\"id\":12}")" == 12 ]]'
    st "plex.tv/link token reaches the vault" '( curl() { case "$*" in *POST*) echo "{\"id\":12,\"code\":\"AB12\",\"authToken\":null}";; *) echo "{\"id\":12,\"authToken\":\"abcDEF_-123\"}";; esac; }; sleep() { :; }; is_tty() { return 0; }; ask() { printf -v "$1" 1; }; store_secret() { [[ "$1 $2" == "PLEX_TOKEN abcDEF_-123" ]]; }; set_plex_token )'
    st "token never in compose file"       'SECRETS[PLEX_TOKEN]=toksecret1; c=$(render_compose); ! grep -q toksecret1 <<<"$c" && grep -qF "\${PDF_PLEX_TOKEN:-}" <<<"$c"'
    st "disk: low list parses df"          'f=$(DISK_WARN_PCT=100 disk_low_list); awk "NF==4" <<<"$f" | grep -q . && [[ -z "$(DISK_WARN_PCT=-1 disk_low_list)" ]]'
    st "old images: only this app's"       'f=$(declare -f prune_old_images); grep -q "label=com.netgeek1.plex-date-fixer.installer" <<<"$f" && declare -f stack_build | grep -q prune_old_images'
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
    docker run --rm --read-only --tmpfs /tmp --user 10001:10001 --entrypoint python3 -e PDF_DATA=/tmp \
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
    printf '  %s|%s  %sPlex Date Fixer%s  v%-8s host: %-21s%s|%s\n' "$C" "$NC" "$B" "$NC" "$SCRIPT_VERSION" "$(hostname -s | cut -c1-21)" "$C" "$NC"
    printf '  %s+------------------------------------------------------------+%s\n' "$C" "$NC"
    printf '  State: %b   Container: %s   Mode: %b\n' "$inst" "$ctr" "$mode"
    disk_banner
}

main_menu() {
    while :; do
        show_banner
        printf '\n  %sSetup%s\n' "$B" "$NC"
        printf '   1) Full install / reconfigure\n   2) Settings (login, password, container)\n'
        printf '   P) Plex address / sign-in   M) TMDB key\n'
        printf '  %sOperate%s\n' "$B" "$NC"
        printf '   3) Apply             (re-render, build if needed, start)\n'
        printf '   4) Rebuild image     (no cache, re-pull base, start)\n'
        printf '   5) Start   6) Stop   7) Restart\n'
        printf '   8) Status            9) Logs\n'
        printf '   D) Dates             (preview / apply from this host; undo is in the web UI)\n'
        printf '  %sMaintenance%s\n' "$B" "$NC"
        printf '   B) Backup   R) Restore...   K) Disk use / cleanup   U) Uninstall...\n'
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
            d) menu_dates ;;
            p) menu_action connect_plex ;;
            m) menu_action connect_tmdb ;;
            k) menu_action disk_cleanup_menu ;;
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
$SCRIPT_NAME v$SCRIPT_VERSION -- Plex "Recently Added" date fixer: installer and lifecycle manager

Usage: sudo $(basename "$SCRIPT_PATH") [options] [action]

Actions (default: interactive menu)
  --install              Full install / reconfigure (wizard, vault, Docker, account, build, start)
  --apply                Re-render compose, build the image if missing/changed, start
  --rebuild              Rebuild the image without cache (re-pulls the base image), start
  --start | --stop | --restart
  --status               Settings, container health, URL
  --logs [N]             Last N container log lines (default 100)
  --settings             Settings menu (login, password, container)
  --show-config          Print container/host settings
  --set KEY VALUE        Change one container/host setting (see --show-config), then --apply
  --password             Set the web UI password (prompt; reads one line from stdin when piped), then --restart
  --plex                 Set the Plex address and sign in (or pipe a token on stdin), restart
  --tmdb                 Set the TMDB key (prompt, or one line on stdin), restart
  --preview              Show how many dates would change (changes nothing)
  --fix                  Preview, ask, then apply (--yes applies without asking)
  --watched WHAT         With --preview or --fix: only watched titles. WHAT is all, movies or tv
  --complete-shows       With --watched: TV only when every episode in Plex is watched (specials don't count)
  --disk                 Disk use: free space, data folder, this app's images, Docker totals
  --cleanup              Disk use, then cleanup choices (each asks first). The menu and the web UI warn when a disk
                         has 10% or less free (DISK_WARN_PCT=n changes that)
  --prune-images         Remove this app's older images (also done after every build)
  --backup [--portable]  Archive data + settings + vault to BACKUP_DIR. --portable: encrypted with a passphrase and
                         restorable on any host (BACKUP_FORMAT=portable makes that the default)
  --restore FILE         Restore an archive (keyword RESTORE). Portable backups (.pdfbak) also restore onto a
                         machine with nothing installed: prerequisites, Docker, build and start included
  --passphrase-file FILE Portable backup passphrase (first line), for scripts; or set PDF_BACKUP_PASSPHRASE
  --rekey                Re-encrypt the vault with the configured SECRETS_BACKEND
  --uninstall            Remove container/image/build files (keyword UNINSTALL; data kept unless purged)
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
  sudo $(basename "$PDF_INSTALL_BIN") --set BIND_ADDRESS 127.0.0.1 && sudo $(basename "$PDF_INSTALL_BIN") --apply
  sudo $(basename "$PDF_INSTALL_BIN") --fix
  sudo $(basename "$PDF_INSTALL_BIN") --fix --watched tv --complete-shows
  echo 'N3w-Passw0rd' | sudo $(basename "$PDF_INSTALL_BIN") --password && sudo $(basename "$PDF_INSTALL_BIN") --restart

Files
  $CONF_FILE    container/host settings (0600)
  $SECRETS_FILE             encrypted vault (Plex token, TMDB key, web UI password)
  <DATA_DIR>/plex-date-fixer.db                   library rules, title history, undo data
  $PDF_LOG_DIR/installer-*.log    run logs (newest $LOG_KEEP kept)
EOF
}

check_root() {
    [[ $EUID -eq 0 ]] && return 0
    command -v sudo >/dev/null 2>&1 || die "Run as root (sudo not found)."
    exec sudo -E bash "$SCRIPT_PATH" "$@"
}

acquire_lock() {
    exec 9>"$PDF_LOCK_FILE"
    flock -n 9 || die "Another $SCRIPT_NAME run is in progress ($PDF_LOCK_FILE)."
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
            --plex)          action=plex ;;
            --tmdb)          action=tmdb ;;
            --preview)       action=preview ;;
            --fix)           action=fix ;;
            --watched)       WATCHED=${2:-}; in_list "$WATCHED" all movies tv || die "--watched needs all, movies or tv"; shift ;;
            --complete-shows) COMPLETE_SHOWS=1 ;;
            --disk)          action=disk ;;
            --cleanup)       action=cleanup ;;
            --prune-images)  action=pruneimages ;;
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

    if [[ -n "$WATCHED" ]] && ! in_list "$action" preview fix; then die "--watched goes with --preview or --fix."; fi
    if (( COMPLETE_SHOWS )) && [[ -z "$WATCHED" ]]; then die "--complete-shows goes with --watched tv or all."; fi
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
        plex)        connect_plex ;;
        tmdb)        connect_tmdb ;;
        preview)     require_installed; dates_preview ;;
        fix)         require_installed; dates_fix ;;
        disk)        disk_report ;;
        cleanup)     disk_cleanup_menu ;;
        pruneimages) prune_old_images ;;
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
: <<'__PDF_PAYLOAD_END__'
__PDF_PAYLOAD__ app=1.1.0 sha256=f23756446a297b9eea05938b379676a675ad94d7c478db4d3c346e4549f7c39c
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
__PDF_PAYLOAD_END__
