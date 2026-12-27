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

readonly SCRIPT_VERSION="1.0.0"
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
    (( DRY_RUN )) && { run curl -X POST /api/preview; return 0; }
    log_step "Preview (nothing in Plex changes)"
    api_call POST /api/preview -H 'Content-Type: application/json' -d '{}' >/dev/null || die "Could not start: something is already running (see the web UI)."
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
    printf '\n  %sDates%s\n   1) Preview (changes nothing)\n   2) Preview, then apply\n   0) Back\n' "$B" "$NC"
    local ch; read -rp "  Choice: " ch || return 0
    case "$ch" in 1) menu_action dates_preview ;; 2) menu_action dates_fix ;; esac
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
__PDF_PAYLOAD__ app=1.0.0 sha256=02183a4f053b79f38708f9f2b34bce91395cf26588a8b515b55984e233e70f29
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
__PDF_PAYLOAD_END__
