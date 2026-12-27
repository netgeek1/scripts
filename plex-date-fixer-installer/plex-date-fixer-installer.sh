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

readonly SCRIPT_VERSION="1.1.0"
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
    local __var=$1 cid reply id code tok="" i
    cid="plex-date-fixer-$(openssl rand -hex 8)"
    local -a h=(-H "Accept: application/json" -H "X-Plex-Product: Plex Date Fixer" -H "X-Plex-Client-Identifier: $cid")
    reply=$(curl -fsS --max-time 20 -X POST "${h[@]}" "https://plex.tv/api/v2/pins") || { log_error "Could not reach plex.tv."; return 1; }
    id=$(json_field id <<<"$reply"); code=$(json_field code <<<"$reply")
    [[ "$id" =~ ^[0-9]+$ && -n "$code" ]] || { log_error "plex.tv sent no code."; return 1; }
    printf '\n  On any device, signed in as the server OWNER, open %shttps://plex.tv/link%s and enter:  %s%s%s\n  Waiting (Ctrl-C to cancel)' "$B" "$NC" "$B" "$code" "$NC"
    for (( i = 0; i < 150; i++ )); do
        sleep 4; printf '.'
        reply=$(curl -fsS --max-time 20 "${h[@]}" "https://plex.tv/api/v2/pins/$id" 2>/dev/null) || continue
        tok=$(json_field authToken <<<"$reply")
        [[ -n "$tok" && "$tok" != null ]] && break
        tok=""
    done
    printf '\n'
    [[ -n "$tok" ]] || { log_error "The code was not entered in time."; return 1; }
    printf -v "$__var" '%s' "$tok"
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

# connect_plex  -- address + token, then restart (menu P / --plex)
connect_plex() {
    ensure_config
    if is_tty; then ask_valid PLEX_URL "Plex server address (IP or URL)"; save_config; fi
    set_plex_token || return 1
    if docker_up && [[ -f "$(compose_file)" && "$(container_state)" != absent ]]; then stack_restart; fi
}
connect_tmdb() {
    ensure_config
    set_tmdb_key || return 1
    if docker_up && [[ -f "$(compose_file)" && "$(container_state)" != absent ]]; then stack_restart; fi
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
__PDF_PAYLOAD__ app=1.1.0 sha256=f65327a4c21876b275b03f0e54729817832dc557949faca4702bb6f63636516b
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
__PDF_PAYLOAD_END__
