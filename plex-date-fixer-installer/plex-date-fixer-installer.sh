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

readonly SCRIPT_VERSION="1.2.0"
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
__PDF_PAYLOAD__ app=1.2.0 sha256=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
t5A0orUwF40M4Ugbs0L9V9LmIluLY82P3S9R7pjLEQtkv7pK3FnJriRazY+dZNSsyRQB72NHmeGS
LfUfBx/FdCoP5c4u3mfLsRRho20DcrVYpIlns9aisBBroNHvv5vWAducBR2fvW8WLaBVN20Cp/Ql
Z9BQXqKwNVdnxiv72IFppGLQRI8ycwKIclZTeYDWC0n2YXlfT9X4Hx0X86WezdjjNe1aPJzVq7mY
6FI1cbOLFPw2cLhLhh1lShSjblJ5NrgZw9Y0Yrg6px0PrdrkrQG1Pa3Wh3ca2KgKSRSFgCcEbqE/
+OO169fIs1alCrdqXtxK3B1wrsEd9CgYh4iOLuAJPKQ5VKuBHFfpAcqtCC34pHi+Ur8MPfXGCpxI
xSKMaUnXBT9KnXOSh2HBQjwp1BOWLWWpohL3NuxwyeT0/Nl7sP/8BZaKhddmptc+RLY/GqqTEQ2j
i2u1FRx0DzkSmtshzEgnRNSqmHw6zwcH1rvMjhbQ887FPDtrN0cvmaCvltNrxw1bko5spK747RfD
IAHHHYaBe1EpGkpe1G6xdv4+SbKMg4eR0BDKPJMfBDFsblKQLOTEgJHEI54j6IejmVjMwIxmp157
T1Ei9Lbe7gRaO7MetXd74B/mplF/HcfCZ+FgoU33OgsgiDCE8qndoGf6/fdrEpb0fAUF4Fp1wL22
9Ws5Uao9c1MmKSWT6mkq2Qafn6XIXlTPNyhTblkkxW6XrjRMxIZjmOBQtJSuJdj+NDi1NAusDs7w
WH5dWVRFCpLJtz8Q7kP2iWmYdotfbIXMJN00RCH0ABCcmQgMh9AGoQW353ogkqtpkggIkgV7TepN
/VWB7/+E+m8oUXtx9WfW/1te/633qPvgUbX+3/rGg7/qv/07/qFWcY3KctFiOPx7maXboNSiziJa
eYriv6DVJv1cm/mIUPLIDUkmizveG5KR9v73qyQX/SV0K2vgnjorn1VNbgVTlUo7HpIamc9pZj7N
YvMpO5vnydh++42u73jDfLV1je2DZBKvrLzY2t86erGz6w2oS7oUPiQzuvq5vPfbFz8c4Wc/9Hxe
gh+svNjZ+8fRL1u7r4/ePt+nd05ITsrbjW+6LdFFr+sH0L/1usHK3vOX2z9t0ftY3fPdbdSB3t/6
/tW2t/OD9/rNvrf9z529/T3v/IPXPvf2t/+5773d3flpa/dX7x/bv4beB3mGlq/fvXpFtPaGTmTn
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
rRLT6caGGOmdD5PFn36Z6Kv9NKzaOELvomKmC71xiU9VLhVkvrCrhWKeAWadGFdGSaSXxSNrQer8
pZb8s/+92nm+/Xpv+08d4zb9X/dhr8L/P/r2wV/6v3/LP4RRakzlysrz9OJKuMz2MOCrwsZjrqy8
jWccBZay3QYeicdXHtHHKTNurCGjs0wX/ww8fM6uTKCA7Bx8DFIjTPyQBllhfzj4daUn+WVkqGaW
pcOES4OO0uEc8URitxCVEdRunr+nbyDzKw0yoptgRY3G5ifrswSfgFnCfI3rsW1+HieTREewzlPZ
CtwowapgniHd/KPkBH9jXtbF/HicZGch6Bt1TewqPczwkEHInMgafDDi8XhF6rMb3z8zO9VvpIDN
BBpBBhE7tJMQNCmvJMlWTuYzVdxguSQMpDziv+DPqgySXKkcm5lORwmrSfriGxAdw3Q+tBtL7Fgy
jFXFkmQyCdlV/Sk7AxtyHNvyeirV2OXMMDydmmmeEP0G+We1TGWZcH19ue3tvflh/5et3W1vZ897
u/vm550X2y88f2uPvvuh98vO/ss37/Y9arG79Xr/V+/ND97W61+9f+y8Jq5u+59vd7f39rw3uys7
P719tbNNz3ZeP3/17sXO6x+97+k9JOx/tUM4TJ3uv/EwoHa1s72Hzn7a3oWGY3/r+51XO/u/his/
7Oy/Rp8/vNn1try3W7v7O8/fvdra9d6+2337Zm+bhn9B3b7eef3DLo2y/dP26/0OjUrPvO2f6Yu3
9xJ1rGioFaQyerOL+XnP37z9dXfnx5f73ss3r15s08Pvt2lmW9+/2pahaFHPX23t/BR6L7Z+2vpx
m996Q73srqCZzM775eU2HmG8Lfr/5/s7b15jGc/fvN7fpa/Eg7/Z3bev/rKztx16W7s7ewAIiuGE
KwAnvfGGO6H3Xm9LLwC1V9oRaoLv7/a2bYfei+2tV9TXHl7GEk3jv27iv/799e+vf3/9++vfX//+
B/37fwFttPdVADACAA==
__PDF_PAYLOAD_END__
