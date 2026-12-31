#!/bin/bash
# ====================================================
#
# Immich + Google Photos migration | Auto-Elevating | Modular | Menu-driven
# Built on docker-base-install.sh (netgeek1/scripts)
#
# Author:  netgeek1 & Claude (Anthropic)
# License: MIT (see LICENSE)
# Version: 1.1.0
#
# What it does:
#   - Installs prerequisites: Docker Engine + compose plugin, rclone, fuse3,
#     immich-go, jq, unzip, exiftool, python3, cifs-utils
#   - Deploys Immich from the compose/.env of ONE pinned release
#     (default v3.4.3 - see "Immich version" below), Postgres always local
#   - Storage modes for the library: local, local+backup (RECOMMENDED),
#     cloud-mount (EXPERIMENTAL); cloud remotes OneDrive, DreamObjects, SFTP,
#     optional rclone crypt
#   - Migration, in this order:
#       1. Your own folders (renamed / sorted) with immich-go from-folder.
#          Sources are mounted READ-ONLY (local bind or SMB share), dry run
#          first, summary, confirmation, then the real upload.
#       2. Google Takeout: fetch (e.g. from OneDrive), verify, import.
#          Exact duplicates of your files keep YOUR file name because Immich
#          keeps the first upload.
#       3. Report the date / GPS / description the Takeout JSON has but your
#          file and Immich do not, and optionally fill ONLY those empty
#          fields (preview, confirmation, undo file). Existing values are
#          never overwritten.
#   - Selftest: ~20 generated photos against a throwaway Immich on its own
#     port and folders (never your real one), PASS/FAIL per check
#   - Disk-space banner (<= 10% free) with cleanup options; removes its own
#     superseded Immich images after each deploy
#
# Immich version:
#   immich-go 0.32.0 (latest release) supports Immich v2/v3. Immich v4.0
#   (Dec 2026) changed the API and immich-go has no v4 release yet, so the
#   default pin is v3.4.3 and uploads refuse to run against a newer major
#   unless ALLOW_UNSUPPORTED_IMMICH=yes.
#
# Usage:
#   sudo ./immich-migrate.sh                 # interactive menu
#   sudo ./immich-migrate.sh install         # prerequisites only
#   sudo ./immich-migrate.sh deploy          # (re)deploy / update Immich
#   sudo ./immich-migrate.sh own-upload      # step 1 (dry run, confirm, upload)
#   sudo ./immich-migrate.sh fetch           # step 2: copy Takeout to staging
#   sudo ./immich-migrate.sh verify          # step 2: test Takeout archives
#   sudo ./immich-migrate.sh import          # step 2: immich-go Takeout import
#   sudo ./immich-migrate.sh report          # step 3: read-only CSV report
#   sudo ./immich-migrate.sh fill            # step 3: fill empty fields (asks)
#   sudo ./immich-migrate.sh undo [file]     # step 3: revert a fill
#   sudo ./immich-migrate.sh backup          # cloud sync (timer-friendly)
#   sudo ./immich-migrate.sh cleanup         # disk cleanup menu
#   sudo ./immich-migrate.sh selftest        # throwaway-Immich test
#   sudo ./immich-migrate.sh status | version | help
#
# Layout (default IMMICH_DIR=/opt/immich):
#   immich-migrate.conf     script state (chmod 600)
#   docker-compose.yml      official file of the pinned release (unchanged)
#   docker-compose.override.yml   generated for cloud-mount mode only
#   .env                    official example.env with values filled in
#   postgres/               database (always local)
#   library/                media (local modes)
#   local/                  thumbs, encoded-video, backups (cloud-mount mode)
#   rclone/rclone.conf      rclone remotes (chmod 600) - BACK THIS UP
#   rclone-cache/           VFS cache (cloud-mount mode)
#   smb/                    SMB credential files (chmod 600)
#   takeout/                Takeout staging area
#   reports/                step 3 report and undo CSVs
#   lib/                    embedded Python helper (written at run time)
#   logs/                   immich-go, rclone and backup run logs
#
# Changelog: see CHANGELOG.md (1.1.0 own folders, metadata report/fill,
#            selftest, disk banner, version-pinned deploy; 1.0.0 initial)
# ====================================================

SCRIPT_VERSION="1.1.0"
set -o pipefail

# -------------------------------
# Function: Auto-Elevate
# -------------------------------
auto_elevate() {
  if [[ $EUID -ne 0 ]]; then
    echo "[*] Elevation required. Re-running as root..."
    exec sudo bash "$0" "$@"
    exit 0
  fi
}

auto_elevate "$@"

REAL_USER="${SUDO_USER:-root}"

# ------------------------------------------------------------
# Paths / defaults
# ------------------------------------------------------------
IMMICH_DIR="${IMMICH_DIR:-/opt/immich}"
STATE_FILE="${IMMICH_DIR}/immich-migrate.conf"
LOGFILE="${LOGFILE:-/var/log/immich-migrate.log}"
INSTALLED_SCRIPT="/usr/local/sbin/immich-migrate.sh"
HELPER="${IMMICH_DIR}/lib/immich-migrate-helper.py"
MOUNT_UNIT="immich-rclone-mount.service"
BACKUP_UNIT="immich-cloud-backup"
DEFAULT_IMMICH_PIN="v3.4.3"
IMMICH_RELEASE_BASE="https://github.com/immich-app/immich/releases/download"
IMMICHGO_BASE="https://github.com/simulot/immich-go/releases/latest/download"
IMMICHGO_MAX_MAJOR=3          # highest Immich major the current immich-go release supports
DREAMOBJECTS_ENDPOINT_DEFAULT="s3.us-east-005.dream.io"
DISK_WARN_PCT="${DISK_WARN_PCT:-10}"
SRC_MOUNT_BASE="/run/immich-migrate/src"
OWN_TAG="source/own"
SELFTEST_DIR="${SELFTEST_DIR:-/opt/immich-selftest}"
SELFTEST_PORT="${SELFTEST_PORT:-22830}"
SELFTEST_PROJECT="immich-selftest"

# Settings persisted in STATE_FILE (defaults here)
STORAGE_MODE="local+backup"
UPLOAD_LOCATION="${IMMICH_DIR}/library"
CLOUD_MOUNTPOINT="/mnt/immich-cloud"
DB_DATA_LOCATION="${IMMICH_DIR}/postgres"
LOCAL_DERIVED_DIR="${IMMICH_DIR}/local"
VFS_CACHE_DIR="${IMMICH_DIR}/rclone-cache"
VFS_CACHE_MAX="50G"
IMMICH_VERSION_PIN="$DEFAULT_IMMICH_PIN"
IMMICH_PORT="2283"
IMMICH_URL="http://localhost:2283"
IMMICH_API_KEY=""
DB_PASSWORD=""
TZ_NAME=""
BACKEND_TYPE=""            # onedrive | dreamobjects | sftp
BACKEND_REMOTE=""          # rclone remote name
BACKEND_PATH="Immich"      # folder (OneDrive/SFTP) or bucket/prefix (S3)
USE_CRYPT="no"
CRYPT_REMOTE=""
TAKEOUT_REMOTE=""          # rclone remote that received the Takeout export
TAKEOUT_PATH="Apps/Google Download Your Data"
STAGING_DIR="${IMMICH_DIR}/takeout"
BACKUP_TIME="02:30"
IMPORT_INCLUDE_UNMATCHED="no"
IMPORT_INCLUDE_TRASHED="no"
IMPORT_CONCURRENCY=""
OWN_SOURCES=""             # "|"-separated: /local/path or smb://host/share[/sub/path]
OWN_FOLDER_AS_TAGS="yes"
OWN_FOLDER_AS_ALBUM="NONE" # NONE | FOLDER | PATH
OWN_DATE_FROM_NAME="yes"
OWN_UPLOADED_AT=""         # set after a successful live own-folder upload
TAKEOUT_ORDER_ACK="no"     # "yes" once you confirmed Takeout-before-own on purpose
SMB_VERS="3.0"

export RCLONE_CONFIG="${IMMICH_DIR}/rclone/rclone.conf"

# ------------------------------------------------------------
# Helpers
# ------------------------------------------------------------
_ts()  { date '+%Y-%m-%d %H:%M:%S'; }
_tolog(){ mkdir -p "$(dirname "$LOGFILE")"; echo "$(_ts) $*" >> "$LOGFILE"; }
log()  { echo "[INFO] $*"; _tolog "[INFO] $*"; }
warn() { echo "[WARN] $*" >&2; _tolog "[WARN] $*"; }
err()  { echo "[ERROR] $*" >&2; _tolog "[ERROR] $*"; }
pause(){ [[ -t 0 ]] && read -rp "Press ENTER to continue..."; }

ask() {   # ask VAR "Prompt" "default"
  local __var="$1" __prompt="$2" __def="$3" __ans
  read -rp "${__prompt} [${__def}]: " __ans
  printf -v "$__var" '%s' "${__ans:-$__def}"
}

ask_secret() {   # ask_secret VAR "Prompt"
  local __var="$1" __prompt="$2" __ans
  read -rsp "${__prompt}: " __ans; echo
  printf -v "$__var" '%s' "$__ans"
}

confirm() {   # confirm "Question" [default y|n]   (ASSUME_YES=1 answers yes)
  local def="${2:-n}" ans hint="[y/N]"
  [[ "${ASSUME_YES:-0}" == "1" ]] && return 0
  [[ -t 0 ]] || { [[ "$def" == "y" ]]; return; }
  [[ "$def" == "y" ]] && hint="[Y/n]"
  read -rp "$1 $hint: " ans
  ans="${ans:-$def}"
  [[ "$ans" =~ ^[Yy] ]]
}

human() { numfmt --to=iec --suffix=B "${1:-0}" 2>/dev/null || echo "${1:-0} bytes"; }

# ------------------------------------------------------------
# State
# ------------------------------------------------------------
STATE_KEYS=(STORAGE_MODE UPLOAD_LOCATION CLOUD_MOUNTPOINT DB_DATA_LOCATION
  LOCAL_DERIVED_DIR VFS_CACHE_DIR VFS_CACHE_MAX IMMICH_VERSION_PIN IMMICH_PORT
  IMMICH_URL IMMICH_API_KEY DB_PASSWORD TZ_NAME BACKEND_TYPE BACKEND_REMOTE
  BACKEND_PATH USE_CRYPT CRYPT_REMOTE TAKEOUT_REMOTE TAKEOUT_PATH STAGING_DIR
  BACKUP_TIME IMPORT_INCLUDE_UNMATCHED IMPORT_INCLUDE_TRASHED IMPORT_CONCURRENCY
  OWN_SOURCES OWN_FOLDER_AS_TAGS OWN_FOLDER_AS_ALBUM OWN_DATE_FROM_NAME
  OWN_UPLOADED_AT TAKEOUT_ORDER_ACK SMB_VERS)

load_state() {
  # shellcheck disable=SC1090
  [[ -f "$STATE_FILE" ]] && source "$STATE_FILE"
  [[ -z "$TZ_NAME" ]] && TZ_NAME="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
  [[ -z "$TZ_NAME" ]] && TZ_NAME="America/New_York"
  [[ -z "$DB_PASSWORD" ]] && DB_PASSWORD="$(openssl rand -hex 24 2>/dev/null || head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  # v1.0.0 stored a bare major ("v3"), which is not a downloadable release
  if [[ "$IMMICH_VERSION_PIN" =~ ^v[0-9]+$ ]]; then
    _tolog "[INFO] state: pin '$IMMICH_VERSION_PIN' -> $DEFAULT_IMMICH_PIN (exact release needed)"
    IMMICH_VERSION_PIN="$DEFAULT_IMMICH_PIN"
  fi
  return 0
}

save_state() {
  [[ "${NO_SAVE_STATE:-0}" == "1" ]] && return 0
  mkdir -p "$IMMICH_DIR"
  local k tmp
  tmp="$(mktemp "${STATE_FILE}.XXXX")"
  {
    echo "# immich-migrate.sh v${SCRIPT_VERSION} state - $(_ts)"
    for k in "${STATE_KEYS[@]}"; do
      printf '%s=%q\n' "$k" "${!k}"
    done
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$STATE_FILE"
}

# Effective cloud root: crypt remote if enabled, otherwise remote:path
cloud_root() {
  if [[ "$USE_CRYPT" == "yes" && -n "$CRYPT_REMOTE" ]]; then
    echo "${CRYPT_REMOTE}:"
  elif [[ -n "$BACKEND_REMOTE" ]]; then
    echo "${BACKEND_REMOTE}:${BACKEND_PATH}"
  fi
}

# Join cloud root and a sub path without producing "remote::x" or "remote:a//b"
cloud_sub() {
  local root; root="$(cloud_root)"
  case "$root" in
    *:) echo "${root}$1" ;;
    *)  echo "${root}/$1" ;;
  esac
}

media_root() {
  if [[ "$STORAGE_MODE" == "cloud-mount" ]]; then echo "$CLOUD_MOUNTPOINT"; else echo "$UPLOAD_LOCATION"; fi
}

# ------------------------------------------------------------
# Disk space banner + cleanup (standard: warn at <= DISK_WARN_PCT % free)
# ------------------------------------------------------------
disk_check() {   # prints one line per filesystem at/below the threshold; rc 1 if any
  local p seen="" line dev pct avail size mnt bad=0
  for p in "$IMMICH_DIR" "$DB_DATA_LOCATION" "$(media_root)" "$STAGING_DIR" /var/lib/docker; do
    while [[ -n "$p" && ! -e "$p" ]]; do p="$(dirname "$p")"; done
    [[ -z "$p" ]] && continue
    line="$(df -P -B1 "$p" 2>/dev/null | awk 'NR==2{print $1, $2, $4, $6}')" || continue
    read -r dev size avail mnt <<< "$line"
    [[ -z "$size" || "$size" == "0" ]] && continue
    [[ " $seen " == *" $dev "* ]] && continue
    seen+=" $dev"
    pct=$(( avail * 100 / size ))
    if (( pct <= DISK_WARN_PCT )); then
      echo "$mnt: ${pct}% free ($(human "$avail") of $(human "$size"))"
      bad=1
    fi
  done
  return $bad
}

disk_banner() {
  local out
  out="$(disk_check)" && return 0
  echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
  echo "!!  LOW DISK SPACE (<= ${DISK_WARN_PCT}% free) - choose 24 (Disk cleanup)"
  while IFS= read -r l; do echo "!!    $l"; done <<< "$out"
  echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
}

dir_size() { du -sb "$1" 2>/dev/null | awk '{print $1}'; }

images_keep_list() {   # images referenced by the current main compose project
  [[ -f "$IMMICH_DIR/docker-compose.yml" ]] && compose config --images 2>/dev/null
}

remove_superseded_images() {   # remove unused immich-app / valkey images (ours only)
  command -v docker >/dev/null 2>&1 || return 0
  local in_use keep id ref removed=0
  in_use="$(docker ps -aq | xargs -r docker inspect -f '{{.Image}}' 2>/dev/null | sort -u)"
  keep="$(images_keep_list)"
  while read -r id ref; do
    [[ -z "$id" ]] && continue
    grep -qx "$id" <<< "$in_use" && continue
    if [[ -n "$keep" ]] && grep -qxF "$ref" <<< "$keep"; then continue; fi
    if docker rmi "$id" >/dev/null 2>&1; then
      log "Removed superseded image $ref"; removed=$((removed + 1))
    fi
  done < <(docker images --no-trunc --format '{{.ID}} {{.Repository}}:{{.Tag}}' \
             | grep -E ' (ghcr\.io/immich-app/|(docker\.io/)?valkey/valkey)')
  log "Superseded image cleanup: $removed removed."
}

menu_cleanup() {
  while true; do
    echo
    echo "--- Disk cleanup ---"
    disk_check >/dev/null && echo "  (no filesystem is at or below ${DISK_WARN_PCT}% free)" || disk_check | sed 's/^/  LOW: /'
    local tz tx lg st
    tz="$(find "$STAGING_DIR" -maxdepth 1 -type f \( -name 'takeout-*.zip' -o -name 'takeout-*.tgz' \) -printf '%s\n' 2>/dev/null | awk '{s+=$1} END{print s+0}')"
    tx="$(dir_size "$STAGING_DIR/extracted")"; lg="$(dir_size "$IMMICH_DIR/logs")"; st="$(dir_size "$SELFTEST_DIR")"
    cat <<EOF
  1) Delete Takeout archives in staging      ($(human "${tz:-0}"))  - only after a verified import
  2) Delete extracted Takeout folder         ($(human "${tx:-0}"))
  3) Prune logs > 30 days and *.bak files    (logs now $(human "${lg:-0}"))
  4) Remove superseded Immich images
  5) Remove dangling Docker images (docker image prune)
  6) Remove selftest leftovers               ($(human "${st:-0}"))
  7) Show the largest folders under $IMMICH_DIR
  0) Back
EOF
    local c x; read -rp "Choice: " c
    case "$c" in
      1) warn "Delete these only when Immich shows the imported counts you expect."
         read -rp "Type DELETE to remove the Takeout archives in $STAGING_DIR: " x
         [[ "$x" == "DELETE" ]] && find "$STAGING_DIR" -maxdepth 1 -type f \( -name 'takeout-*.zip' -o -name 'takeout-*.tgz' \) -delete && log "Takeout archives deleted." ;;
      2) confirm "Delete $STAGING_DIR/extracted?" n && rm -rf "$STAGING_DIR/extracted" && log "Extracted Takeout deleted." ;;
      3) find "$IMMICH_DIR/logs" -type f -mtime +30 -delete 2>/dev/null
         find "$IMMICH_DIR" -maxdepth 1 -name '*.bak' -mtime +7 -delete 2>/dev/null
         log "Old logs and .bak files pruned." ;;
      4) remove_superseded_images ;;
      5) docker image prune -f ;;
      6) selftest_teardown force ;;
      7) du -xh --max-depth=1 "$IMMICH_DIR" 2>/dev/null | sort -h | tail -15 ;;
      0|"") return 0 ;;
    esac
  done
}

# ------------------------------------------------------------
# Docker install & prerequisites (Ubuntu/Debian)
# ------------------------------------------------------------
os_id() { . /etc/os-release 2>/dev/null; echo "${ID:-ubuntu}"; }

install_docker() {
  command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1 && return
  local distro; distro="$(os_id)"
  [[ "$distro" != "ubuntu" && "$distro" != "debian" ]] && { err "Unsupported distro '$distro' (Ubuntu/Debian only)."; return 1; }
  log "Docker not found; installing prerequisites + Docker Engine ($distro)..."

  apt-get update
  apt-get install -y ca-certificates curl gnupg lsb-release openssl

  mkdir -p /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/${distro}/gpg" | gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg

  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/${distro} $(lsb_release -cs) stable" > /etc/apt/sources.list.d/docker.list

  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin

  systemctl enable docker
  systemctl start docker

  log "Docker installed."
}

ensure_docker_group() {
  getent group docker >/dev/null || groupadd docker
  if [[ "$REAL_USER" != "root" ]] && ! grep -qw docker <<< "$(id -nG "$REAL_USER")"; then
    log "Adding user '$REAL_USER' to docker group"
    usermod -aG docker "$REAL_USER"
    # Base script exits here; this script runs as root, so it carries on.
    warn "You may need to log out/in for group changes to apply in existing sessions."
  fi
}

apt_ensure() {   # apt_ensure pkg...  (installs only the missing ones)
  local missing=() p
  for p in "$@"; do dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p"); done
  ((${#missing[@]})) || return 0
  log "Installing packages: ${missing[*]}"
  { apt-get update && apt-get install -y "${missing[@]}"; } || { err "apt-get install failed"; return 1; }
}

install_base_packages() {
  apt_ensure ca-certificates curl gnupg lsb-release openssl jq unzip tar fuse3 coreutils \
             libimage-exiftool-perl python3 cifs-utils || return 1
  # rclone mount --allow-other needs this so the Docker daemon can read the mount
  if [[ -f /etc/fuse.conf ]] && ! grep -qE '^\s*user_allow_other' /etc/fuse.conf; then
    echo "user_allow_other" >> /etc/fuse.conf
    log "Enabled user_allow_other in /etc/fuse.conf"
  fi
}

install_rclone() {
  if command -v rclone >/dev/null 2>&1; then
    log "rclone present: $(rclone version 2>/dev/null | head -1). Checking for update..."
    rclone selfupdate --stable >/dev/null 2>&1 && log "rclone is current: $(rclone version | head -1)" \
      || warn "rclone selfupdate failed (apt-installed copies cannot self-update; that is OK if version >= 1.65)."
    return 0
  fi
  log "Installing rclone (official installer)..."
  curl -fsSL https://rclone.org/install.sh | bash || { err "rclone install failed"; return 1; }
  log "Installed $(rclone version | head -1)"
}

install_immich_go() {
  local arch asset tmpd
  case "$(uname -m)" in
    x86_64|amd64) arch="x86_64" ;;
    aarch64|arm64) arch="arm64" ;;
    *) err "Unsupported CPU architecture $(uname -m) for immich-go"; return 1 ;;
  esac
  asset="immich-go_Linux_${arch}.tar.gz"
  tmpd="$(mktemp -d)"
  log "Downloading latest immich-go ($asset)..."
  if ! curl -fsSL -o "$tmpd/$asset" "$IMMICHGO_BASE/$asset"; then
    err "immich-go download failed"; rm -rf "$tmpd"; return 1
  fi
  if curl -fsSL -o "$tmpd/checksums.txt" "$IMMICHGO_BASE/checksums.txt"; then
    ( cd "$tmpd" && grep " ${asset}\$" checksums.txt | sha256sum -c --quiet - ) \
      || { err "immich-go checksum mismatch - not installing"; rm -rf "$tmpd"; return 1; }
  else
    warn "Could not fetch immich-go checksums.txt; skipping checksum verification."
  fi
  tar -xzf "$tmpd/$asset" -C "$tmpd" immich-go && install -m 0755 "$tmpd/immich-go" /usr/local/bin/immich-go
  rm -rf "$tmpd"
  log "immich-go installed: $(/usr/local/bin/immich-go --version 2>/dev/null | head -1)"
}

install_self() {
  local src; src="$(readlink -f "$0")"
  if [[ "$src" != "$INSTALLED_SCRIPT" ]]; then
    install -m 0750 "$src" "$INSTALLED_SCRIPT" && log "Script installed to $INSTALLED_SCRIPT"
  fi
}

install_prereqs() {
  log "=== Installing prerequisites ==="
  install_base_packages || return 1
  install_docker || return 1
  ensure_docker_group
  install_rclone || return 1
  install_immich_go || return 1
  install_self
  mkdir -p "$IMMICH_DIR"/{logs,rclone,reports} "$STAGING_DIR"
  touch "$RCLONE_CONFIG"; chmod 600 "$RCLONE_CONFIG"
  write_helper
  log "Prerequisites done."
}

need() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || { err "'$c' is not installed - run menu option 1 (Install prerequisites) first."; return 1; }
  done
}

# ------------------------------------------------------------
# rclone remotes
# ------------------------------------------------------------
remote_exists() { grep -qx "$1:" <<< "$(rclone listremotes 2>/dev/null)"; }

configure_onedrive_remote() {   # configure_onedrive_remote NAME
  local name="$1"
  cat <<EOF

OneDrive needs a browser sign-in. rclone's own wizard handles it:
  - When asked "Use web browser to automatically authenticate?" answer:
      y  if this machine has a desktop browser
      n  on a headless server; rclone prints a command like
           rclone authorize "onedrive"
         Run that on any PC with a browser and rclone installed
         (Windows: rclone.exe from rclone.org), sign in, then paste the
         token JSON back here.
  - Choose "OneDrive Personal or Business" and pick your drive.
  - Name the remote exactly: ${name}

The wizard is about to start ('n' for new remote, then type the name).
EOF
  pause
  rclone config
  remote_exists "$name" || { err "Remote '$name' was not created."; return 1; }
  log "OneDrive remote '$name' configured."
}

configure_dreamobjects_remote() {   # NAME
  local name="$1" endpoint akey skey
  echo
  echo "DreamObjects keys: DreamHost panel -> Cloud Services -> DreamObjects -> Access Keys."
  ask endpoint "DreamObjects S3 endpoint" "$DREAMOBJECTS_ENDPOINT_DEFAULT"
  ask akey "Access key ID" ""
  ask_secret skey "Secret access key"
  [[ -z "$akey" || -z "$skey" ]] && { err "Keys are required."; return 1; }
  rclone config create "$name" s3 provider=DreamHost endpoint="$endpoint" \
    access_key_id="$akey" secret_access_key="$skey" acl=private \
    --non-interactive --obscure >/dev/null || { err "rclone config create failed"; return 1; }
  log "DreamObjects remote '$name' configured (endpoint $endpoint)."
}

configure_sftp_remote() {   # NAME
  local name="$1" host user port keyfile
  echo
  echo "SFTP is for hosts where bulk storage is allowed (e.g. a DreamHost VPS)."
  echo "DreamHost SHARED hosting forbids using the account as a backup/archive store."
  ask host "SFTP host" ""
  ask user "SFTP user" ""
  ask port "SSH port" "22"
  ask keyfile "Private key file (blank = use password)" "/root/.ssh/id_ed25519"
  if [[ -n "$keyfile" && -f "$keyfile" ]]; then
    rclone config create "$name" sftp host="$host" user="$user" port="$port" key_file="$keyfile" \
      --non-interactive >/dev/null || { err "rclone config create failed"; return 1; }
  else
    local pass; ask_secret pass "SFTP password"
    rclone config create "$name" sftp host="$host" user="$user" port="$port" pass="$pass" \
      --non-interactive --obscure >/dev/null || { err "rclone config create failed"; return 1; }
  fi
  log "SFTP remote '$name' configured ($user@$host:$port)."
}

configure_crypt_remote() {
  local p1 p2 s1 s2
  CRYPT_REMOTE="${BACKEND_REMOTE}-crypt"
  cat <<EOF

rclone crypt encrypts file contents AND names before they reach the cloud.
!!! If you lose these two passwords the cloud copy is UNRECOVERABLE. !!!
Store them in your password manager now. rclone.conf (which holds them,
obscured) lives at: $RCLONE_CONFIG
EOF
  ask_secret p1 "Crypt password"
  ask_secret p2 "Repeat crypt password"
  [[ -z "$p1" || "$p1" != "$p2" ]] && { err "Passwords empty or do not match."; return 1; }
  ask_secret s1 "Salt password (password2, different from the first)"
  ask_secret s2 "Repeat salt password"
  [[ -z "$s1" || "$s1" != "$s2" ]] && { err "Salt passwords empty or do not match."; return 1; }
  rclone config create "$CRYPT_REMOTE" crypt remote="${BACKEND_REMOTE}:${BACKEND_PATH}" \
    filename_encryption=standard directory_name_encryption=true \
    password="$p1" password2="$s1" --non-interactive --obscure >/dev/null \
    || { err "crypt remote creation failed"; return 1; }
  USE_CRYPT="yes"
  log "Crypt remote '$CRYPT_REMOTE' wraps ${BACKEND_REMOTE}:${BACKEND_PATH}"
}

menu_configure_backend() {
  need rclone || return 1
  mkdir -p "$(dirname "$RCLONE_CONFIG")"; touch "$RCLONE_CONFIG"; chmod 600 "$RCLONE_CONFIG"
  cat <<EOF

--- Cloud backend ---
  1) Microsoft OneDrive
  2) DreamHost DreamObjects (S3)
  3) SFTP host (DreamHost VPS or other)
  4) None (local only)
EOF
  local c name
  read -rp "Choice [1]: " c; c="${c:-1}"
  case "$c" in
    1) BACKEND_TYPE="onedrive";     name="immich-onedrive" ;;
    2) BACKEND_TYPE="dreamobjects"; name="immich-dreamobjects" ;;
    3) BACKEND_TYPE="sftp";         name="immich-sftp" ;;
    4) BACKEND_TYPE=""; BACKEND_REMOTE=""; USE_CRYPT="no"; CRYPT_REMOTE=""
       [[ "$STORAGE_MODE" != "local" ]] && { STORAGE_MODE="local"; warn "Storage mode set to 'local'."; }
       save_state; return 0 ;;
    *) err "Invalid choice"; return 1 ;;
  esac
  ask name "rclone remote name" "$name"
  BACKEND_REMOTE="$name"

  if remote_exists "$name" && ! confirm "Remote '$name' already exists. Reconfigure it?" n; then
    log "Keeping existing remote '$name'."
  else
    remote_exists "$name" && rclone config delete "$name"
    case "$BACKEND_TYPE" in
      onedrive)     configure_onedrive_remote "$name" || return 1 ;;
      dreamobjects) configure_dreamobjects_remote "$name" || return 1 ;;
      sftp)         configure_sftp_remote "$name" || return 1 ;;
    esac
  fi

  if [[ "$BACKEND_TYPE" == "dreamobjects" ]]; then
    ask BACKEND_PATH "Bucket[/prefix] (bucket names: lowercase, globally unique)" "${BACKEND_PATH,,}"
    BACKEND_PATH="${BACKEND_PATH,,}"
    rclone mkdir "${BACKEND_REMOTE}:${BACKEND_PATH%%/*}" 2>/dev/null || true
  else
    ask BACKEND_PATH "Folder on the remote" "$BACKEND_PATH"
  fi

  log "Testing remote ${BACKEND_REMOTE}:${BACKEND_PATH} ..."
  if ! rclone mkdir "${BACKEND_REMOTE}:${BACKEND_PATH}" || ! rclone lsd "${BACKEND_REMOTE}:${BACKEND_PATH}" >/dev/null; then
    err "Cannot reach ${BACKEND_REMOTE}:${BACKEND_PATH}"; return 1
  fi
  rclone about "${BACKEND_REMOTE}:" 2>/dev/null | sed 's/^/    /'

  if confirm "Encrypt everything stored on this remote with rclone crypt?" n; then
    remote_exists "${BACKEND_REMOTE}-crypt" && rclone config delete "${BACKEND_REMOTE}-crypt"
    configure_crypt_remote || return 1
  else
    USE_CRYPT="no"; CRYPT_REMOTE=""
  fi

  # Default the Takeout source to the OneDrive remote when that's the backend
  if [[ "$BACKEND_TYPE" == "onedrive" && -z "$TAKEOUT_REMOTE" ]]; then
    TAKEOUT_REMOTE="$BACKEND_REMOTE"
  fi
  save_state
  log "Backend saved: $BACKEND_TYPE -> $(cloud_root)"
}

menu_storage_mode() {
  cat <<EOF

--- Where Immich keeps the photo/video library ---
  1) local          Local disk only, no cloud copy
  2) local+backup   Local disk + nightly encrypted-optional rclone sync to the
                    cloud backend  (RECOMMENDED)
  3) cloud-mount    Library lives on the cloud via an rclone FUSE mount.
                    Thumbnails, transcodes and DB dumps stay local.
                    EXPERIMENTAL: slow timelines on cold cache, needs a large
                    local VFS cache, OneDrive throttling during big imports.
The Postgres database is ALWAYS local (Immich does not support it on network
or cloud storage).
Current: $STORAGE_MODE
EOF
  local c
  read -rp "Choice: " c
  case "$c" in
    1) STORAGE_MODE="local" ;;
    2) STORAGE_MODE="local+backup" ;;
    3) STORAGE_MODE="cloud-mount" ;;
    *) err "Invalid choice"; return 1 ;;
  esac
  if [[ "$STORAGE_MODE" == "cloud-mount" ]]; then
    ask CLOUD_MOUNTPOINT "Mount point for the cloud library" "$CLOUD_MOUNTPOINT"
    ask LOCAL_DERIVED_DIR "Local dir for thumbs/encoded-video/backups" "$LOCAL_DERIVED_DIR"
    ask VFS_CACHE_DIR "Local VFS cache dir" "$VFS_CACHE_DIR"
    ask VFS_CACHE_MAX "VFS cache size limit (soft)" "$VFS_CACHE_MAX"
  else
    ask UPLOAD_LOCATION "Local library path (UPLOAD_LOCATION)" "$UPLOAD_LOCATION"
  fi
  ask DB_DATA_LOCATION "Database path (local SSD)" "$DB_DATA_LOCATION"
  if [[ "$STORAGE_MODE" != "local" && -z "$BACKEND_REMOTE" ]]; then
    warn "This mode needs a cloud backend - configure it next (menu option 3)."
  fi
  save_state
  log "Storage mode: $STORAGE_MODE"
}

# ------------------------------------------------------------
# rclone mount (cloud-mount mode)
# ------------------------------------------------------------
write_mount_unit() {
  local target rclone_bin poll=""
  target="$(cloud_sub media)"
  rclone_bin="$(command -v rclone)"
  [[ "$BACKEND_TYPE" == "onedrive" ]] && poll="--poll-interval 1m"
  mkdir -p "$CLOUD_MOUNTPOINT" "$VFS_CACHE_DIR"
  rclone mkdir "$target" || { err "Cannot create $target"; return 1; }
  cat > "/etc/systemd/system/${MOUNT_UNIT}" <<EOF
# Generated by immich-migrate.sh v${SCRIPT_VERSION}
[Unit]
Description=rclone mount of ${target} for Immich
Wants=network-online.target
After=network-online.target

[Service]
Type=notify
Environment=RCLONE_CONFIG=${RCLONE_CONFIG}
ExecStartPre=/bin/mkdir -p ${CLOUD_MOUNTPOINT} ${VFS_CACHE_DIR}
ExecStart=${rclone_bin} mount ${target} ${CLOUD_MOUNTPOINT} \\
  --allow-other --umask 002 \\
  --vfs-cache-mode full --cache-dir ${VFS_CACHE_DIR} \\
  --vfs-cache-max-size ${VFS_CACHE_MAX} --vfs-cache-max-age 8760h \\
  --dir-cache-time 72h ${poll} \\
  --log-file ${IMMICH_DIR}/logs/rclone-mount.log --log-level INFO
# Immich refuses to start against an empty folder (missing .immich markers),
# so bounce it once the real mount is live (no-op if the stack is down).
ExecStartPost=-/usr/bin/docker restart immich_server
ExecStop=/bin/fusermount3 -uz ${CLOUD_MOUNTPOINT}
Restart=on-failure
RestartSec=15

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$MOUNT_UNIT" >/dev/null 2>&1
  systemctl restart "$MOUNT_UNIT" || { err "Mount failed - see ${IMMICH_DIR}/logs/rclone-mount.log"; return 1; }
  sleep 2
  mountpoint -q "$CLOUD_MOUNTPOINT" || { err "$CLOUD_MOUNTPOINT is not mounted"; return 1; }
  log "Cloud library mounted at $CLOUD_MOUNTPOINT"
}

remove_mount_unit() {
  if [[ -f "/etc/systemd/system/${MOUNT_UNIT}" ]]; then
    systemctl disable --now "$MOUNT_UNIT" >/dev/null 2>&1
    rm -f "/etc/systemd/system/${MOUNT_UNIT}"
    systemctl daemon-reload
    log "Removed $MOUNT_UNIT"
  fi
}

# ------------------------------------------------------------
# Immich deployment (pinned release)
# ------------------------------------------------------------
release_url() { echo "${IMMICH_RELEASE_BASE}/${IMMICH_VERSION_PIN}/$1"; }

set_env_kv() {   # set_env_kv FILE KEY VALUE  (replaces commented or active line)
  local f="$1" k="$2" v="$3"
  if grep -qE "^[#[:space:]]*${k}=" "$f"; then
    sed -i -E "s|^[#[:space:]]*${k}=.*|${k}=${v}|" "$f"
  else
    echo "${k}=${v}" >> "$f"
  fi
}

write_override() {
  local f="${IMMICH_DIR}/docker-compose.override.yml"
  if [[ "$STORAGE_MODE" == "cloud-mount" ]]; then
    mkdir -p "$LOCAL_DERIVED_DIR"/{thumbs,encoded-video,backups}
    cat > "$f" <<EOF
# Generated by immich-migrate.sh v${SCRIPT_VERSION} (cloud-mount mode)
# Originals live on the rclone mount (UPLOAD_LOCATION -> /data); derived
# files and DB dumps stay on local disk for speed and safety.
services:
  immich-server:
    volumes:
      - ${LOCAL_DERIVED_DIR}/thumbs:/data/thumbs
      - ${LOCAL_DERIVED_DIR}/encoded-video:/data/encoded-video
      - ${LOCAL_DERIVED_DIR}/backups:/data/backups
EOF
  else
    rm -f "$f"
  fi
}

compose() { docker compose --project-directory "$IMMICH_DIR" "$@"; }

wait_for_url() {   # wait_for_url URL [seconds]
  local url="$1" secs="${2:-300}" _
  for _ in $(seq 1 $((secs / 5))); do
    grep -q pong <<< "$(curl -fs "${url}/api/server/ping" 2>/dev/null)" && return 0
    sleep 5
  done
  return 1
}

wait_for_immich() {
  log "Waiting for Immich to answer on ${IMMICH_URL} ..."
  if wait_for_url "$IMMICH_URL" 300; then log "Immich is up."; return 0; fi
  err "Immich did not respond within 5 minutes - check: docker logs immich_server"
  return 1
}

server_version() {   # server_version [URL] -> "3.4.3" (empty if unreachable)
  curl -fs "${1:-$IMMICH_URL}/api/server/version" 2>/dev/null | jq -r '"\(.major).\(.minor).\(.patch)"' 2>/dev/null
}

guard_immich_go() {   # refuse immich-go uploads against an unsupported Immich major
  local v major
  v="$(server_version "${1:-$IMMICH_URL}")"
  [[ -z "$v" ]] && { err "Immich is not reachable at ${1:-$IMMICH_URL}"; return 1; }
  major="${v%%.*}"
  if (( major > IMMICHGO_MAX_MAJOR )); then
    if [[ "${ALLOW_UNSUPPORTED_IMMICH:-no}" == "yes" ]]; then
      warn "Immich $v with immich-go $(immich-go --version 2>/dev/null | awk '{print $NF}'): unsupported, continuing because ALLOW_UNSUPPORTED_IMMICH=yes"
      return 0
    fi
    err "Immich server is v$v; the installed immich-go supports up to v${IMMICHGO_MAX_MAJOR}.x."
    err "Use the pin $DEFAULT_IMMICH_PIN (menu 7), wait for an immich-go release with v${major} support,"
    err "or run with ALLOW_UNSUPPORTED_IMMICH=yes at your own risk."
    return 1
  fi
  return 0
}

menu_version_pin() {
  cat <<EOF

--- Immich version pin ---
  Current pin: ${IMMICH_VERSION_PIN}   Running: $(server_version || echo "not reachable")
  The deploy downloads docker-compose.yml + example.env of exactly this release.
  Default ${DEFAULT_IMMICH_PIN}: newest release the current immich-go (0.32.0) supports.
  Immich v4.x is NOT supported by immich-go yet; uploads will refuse to run.
  Downgrading a deployed server is NOT supported by Immich (database migrations).
EOF
  local p; ask p "New pin (exact release, e.g. v3.4.3)" "$IMMICH_VERSION_PIN"
  [[ "$p" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { err "Use an exact release tag like v3.4.3"; return 1; }
  IMMICH_VERSION_PIN="$p"; save_state
  log "Pin set to $p - run Deploy (menu 4) to apply."
}

db_version_check() {   # db_version_check NEW_COMPOSE - Postgres major of the data dir vs the image
  local want have aside
  want="$(grep -oE 'immich-app/postgres:[0-9]+' "$1" | head -1 | grep -oE '[0-9]+$')"
  [[ -f "$DB_DATA_LOCATION/PG_VERSION" && -n "$want" ]] || return 0
  have="$(tr -d ' \n' < "$DB_DATA_LOCATION/PG_VERSION")"
  [[ "$have" == "$want" ]] && return 0
  cat >&2 <<EOF

!!!  DATABASE VERSION MISMATCH  !!!
$DB_DATA_LOCATION holds a PostgreSQL $have database, but Immich ${IMMICH_VERSION_PIN}
uses PostgreSQL $want. This happens when an earlier deploy pulled a newer Immich
(e.g. v4 with PostgreSQL 19). PostgreSQL cannot open it, and Immich cannot be
downgraded onto it.
  - If this Immich holds NO photos yet: the old database can be moved aside
    (renamed, not deleted) and a fresh one created.
  - If it already holds photos: do not continue - set the pin back to the
    version that created it (menu 7).
EOF
  [[ -t 0 ]] || { err "Not interactive - stopping."; return 1; }
  local x; read -rp "Type EMPTY to confirm Immich holds no photos and move the database aside: " x
  [[ "$x" == "EMPTY" ]] || { log "Deploy stopped - nothing changed."; return 1; }
  [[ -f "$IMMICH_DIR/docker-compose.yml" ]] && compose down
  aside="${DB_DATA_LOCATION%/}.pg${have}-$(date +%Y%m%d-%H%M%S)"
  mv "$DB_DATA_LOCATION" "$aside" || { err "Could not move $DB_DATA_LOCATION"; return 1; }
  mkdir -p "$DB_DATA_LOCATION"
  log "Old PostgreSQL $have database moved to $aside (delete it once the new deploy works)."
}

deploy_immich() {
  need docker rclone jq || return 1
  log "=== Deploying Immich (${IMMICH_VERSION_PIN}, mode ${STORAGE_MODE}) ==="
  mkdir -p "$IMMICH_DIR" "$DB_DATA_LOCATION"
  if [[ "$STORAGE_MODE" != "local" && -z "$(cloud_root)" ]]; then
    err "Storage mode '$STORAGE_MODE' needs a cloud backend. Configure it first."; return 1
  fi
  local running; running="$(server_version)"
  if [[ -n "$running" ]]; then
    local rmaj="${running%%.*}" pmaj="${IMMICH_VERSION_PIN#v}"; pmaj="${pmaj%%.*}"
    if (( rmaj > pmaj )); then
      err "Running Immich is v$running, pin is ${IMMICH_VERSION_PIN}: downgrades are not supported. Change the pin (menu 7)."
      return 1
    fi
  fi

  local tmpd; tmpd="$(mktemp -d)"
  curl -fsSL -o "$tmpd/docker-compose.yml" "$(release_url docker-compose.yml)" && curl -fsSL -o "$tmpd/example.env" "$(release_url example.env)" \
    || { err "Could not download compose/env for Immich ${IMMICH_VERSION_PIN}"; rm -rf "$tmpd"; return 1; }

  if [[ -f "$IMMICH_DIR/docker-compose.yml" ]] && ! cmp -s "$tmpd/docker-compose.yml" "$IMMICH_DIR/docker-compose.yml"; then
    cp -a "$IMMICH_DIR/docker-compose.yml" "$IMMICH_DIR/docker-compose.yml.$(date +%Y%m%d%H%M%S).bak"
    log "docker-compose.yml changed; previous copy backed up."
  fi
  db_version_check "$tmpd/docker-compose.yml" || { rm -rf "$tmpd"; return 1; }
  install -m 0644 "$tmpd/docker-compose.yml" "$IMMICH_DIR/docker-compose.yml"
  [[ -f "$IMMICH_DIR/.env" ]] && cp -a "$IMMICH_DIR/.env" "$IMMICH_DIR/.env.bak"
  install -m 0600 "$tmpd/example.env" "$IMMICH_DIR/.env"
  rm -rf "$tmpd"

  if [[ "$STORAGE_MODE" == "cloud-mount" ]]; then
    write_mount_unit || return 1
  else
    remove_mount_unit
    mkdir -p "$UPLOAD_LOCATION"
  fi

  local env="$IMMICH_DIR/.env"
  set_env_kv "$env" UPLOAD_LOCATION "$(media_root)"
  set_env_kv "$env" DB_DATA_LOCATION "$DB_DATA_LOCATION"
  set_env_kv "$env" TZ "$TZ_NAME"
  set_env_kv "$env" IMMICH_VERSION "$IMMICH_VERSION_PIN"
  set_env_kv "$env" DB_PASSWORD "$DB_PASSWORD"
  if [[ "$IMMICH_PORT" != "2283" ]]; then
    sed -i -E "s|'2283:2283'|'${IMMICH_PORT}:2283'|" "$IMMICH_DIR/docker-compose.yml"
  fi
  write_override

  compose config -q || { err "docker compose config failed - see above"; return 1; }
  compose pull || { err "Image pull failed"; return 1; }
  compose up -d --remove-orphans || { err "compose up failed"; return 1; }
  save_state
  wait_for_immich || return 1
  running="$(server_version)"
  if [[ "v$running" != "$IMMICH_VERSION_PIN" ]]; then
    warn "Immich reports v$running but the pin is ${IMMICH_VERSION_PIN}."
  else
    log "Immich v$running running (matches pin)."
  fi
  remove_superseded_images

  cat <<EOF

Immich is running: ${IMMICH_URL/localhost/$(hostname -I | awk '{print $1}')}
Next steps:
  1. Open it in a browser and create the admin account.
  2. Account settings -> API Keys -> New API Key. For immich-go give it
     ALL permissions (or at least: asset.*, album.create/read,
     albumAsset.create, server.about, stack.create, tag.*, user.read,
     job.create, job.read). Then use menu option 6 to store it.
  3. Migration order: own folders (8, 9) BEFORE Takeout (10-13).
EOF
  [[ "$STORAGE_MODE" == "local+backup" ]] && echo "  4. Install the nightly cloud backup timer (menu option 20)."
}

# ------------------------------------------------------------
# API key
# ------------------------------------------------------------
check_api_key() {
  [[ -z "$IMMICH_API_KEY" ]] && return 1
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' -H "x-api-key: ${IMMICH_API_KEY}" "${IMMICH_URL}/api/users/me")"
  [[ "$code" == "200" ]]
}

menu_api_key() {
  ask IMMICH_URL "Immich URL as seen from this host" "$IMMICH_URL"
  local key; ask_secret key "Paste Immich API key (blank = keep current)"
  [[ -n "$key" ]] && IMMICH_API_KEY="$key"
  if check_api_key; then
    log "API key accepted by ${IMMICH_URL}."
    save_state
  else
    err "API key rejected (or Immich not reachable at ${IMMICH_URL})."
    return 1
  fi
}

# ------------------------------------------------------------
# Embedded Python helper (report / fill / undo / selftest)
# ------------------------------------------------------------
write_helper() {
  mkdir -p "$(dirname "$HELPER")"
  cat > "$HELPER" <<'PYEOF'
#!/usr/bin/env python3
# immich-migrate helper - embedded in immich-migrate.sh, written out at run time.
# Author: netgeek1 & Claude (Anthropic)   License: MIT
#
# Standard library only (gen-testset also needs python3-pil and exiftool).
#
#   report       Read-only. Finds exact duplicates of your own-folder uploads in a
#                Google Takeout and lists date / GPS / description that the Takeout
#                JSON has but the file and Immich do not. Writes a CSV.
#   fill         From a report CSV: shows the plan; with --apply writes ONLY the
#                FILL rows (fields that are empty / a fallback), never existing
#                values, and records an undo CSV first.
#   undo         Reverts a fill run from its undo CSV (date and description; GPS
#                cannot be cleared through the Immich API - see README).
#   summarize    Prints the counters from an immich-go log file.
#   jobs-wait / bootstrap / gen-testset / check   used by the selftest.

import argparse
import base64
import csv
import datetime as dt
import hashlib
import http.client
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import zipfile

MEDIA_EXT = {
    ".jpg", ".jpeg", ".png", ".heic", ".heif", ".gif", ".webp", ".tif", ".tiff",
    ".bmp", ".dng", ".cr2", ".cr3", ".nef", ".nrw", ".arw", ".orf", ".rw2", ".raf",
    ".avif", ".jxl", ".mp4", ".mov", ".m4v", ".3gp", ".avi", ".mkv", ".webm",
    ".mts", ".m2ts", ".mpg", ".mpeg", ".wmv",
}
SKIP_JSON = {"metadata.json", "print-subscriptions.json", "shared_album_comments.json",
             "user-generated-memory-titles.json"}
# Takeout cuts ".supplemental-metadata" at any length to keep names short
_SUPPL = "supplemental-metadata"
SUPPL_RE = re.compile(
    r"^(?P<base>.*?)(?:\.(?:" + "|".join(re.escape(_SUPPL[:n]) for n in range(len(_SUPPL), 0, -1)) + r"))?"
    r"(?P<dup>\(\d+\))?\.json$", re.IGNORECASE)

DATE_TOLERANCE_S = 60      # Immich date this close to the JSON date counts as "same"
FALLBACK_TOLERANCE_S = 2   # Immich date this close to the file time counts as a fallback


def log(msg):
    print(msg, file=sys.stderr, flush=True)


# --------------------------------------------------------------------------- API
class Api:
    def __init__(self, server, key=None, token=None):
        self.base = server.rstrip("/") + "/api"
        self.key = key
        self.token = token

    def call(self, method, path, body=None, ok=(200, 201, 204)):
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(self.base + path, data=data, method=method)
        req.add_header("Accept", "application/json")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        if self.key:
            req.add_header("x-api-key", self.key)
        if self.token:
            req.add_header("Authorization", "Bearer " + self.token)
        for attempt in range(4):
            try:
                with urllib.request.urlopen(req, timeout=120) as r:
                    raw = r.read()
                    return json.loads(raw) if raw else None
            except urllib.error.HTTPError as e:
                detail = e.read().decode(errors="replace")[:400]
                if e.code in (429, 502, 503, 504) and attempt < 3:
                    time.sleep(2 * (attempt + 1))
                    continue
                raise RuntimeError(f"{method} {path} -> HTTP {e.code}: {detail}") from None
            except (urllib.error.URLError, http.client.HTTPException, ConnectionError, TimeoutError) as e:
                if attempt < 3:
                    time.sleep(2 * (attempt + 1))
                    continue
                raise RuntimeError(f"{method} {path} -> {getattr(e, 'reason', e)}") from None

    def tag_id(self, value):
        for t in self.call("GET", "/tags") or []:
            if t.get("value") == value or t.get("name") == value:
                return t["id"]
        return None

    def search(self, **filters):
        page, out = 1, []
        while True:
            body = dict(filters, page=page, size=1000, withExif=True)
            res = self.call("POST", "/search/metadata", body)
            assets = (res or {}).get("assets", {})
            out.extend(assets.get("items", []))
            nxt = assets.get("nextPage")
            if not nxt:
                return out
            page = int(nxt)

    def asset(self, aid):
        return self.call("GET", f"/assets/{aid}")

    def bulk_check(self, items):
        """items: list of (client_id, b64sha1) -> {client_id: asset_id or None}"""
        out = {}
        for i in range(0, len(items), 500):
            chunk = items[i:i + 500]
            res = self.call("POST", "/assets/bulk-upload-check",
                            {"assets": [{"id": c, "checksum": s} for c, s in chunk]})
            for r in (res or {}).get("results", []):
                out[r["id"]] = r.get("assetId") if r.get("action") == "reject" else None
        return out


# --------------------------------------------------------------------- utilities
def parse_iso(s):
    if not s:
        return None
    s = s.replace("Z", "+00:00")
    try:
        d = dt.datetime.fromisoformat(s)
    except ValueError:
        return None
    if d.tzinfo is None:
        d = d.replace(tzinfo=dt.timezone.utc)
    return d


def iso_utc(d):
    return d.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")


def b64sha1_bytes(data):
    return base64.b64encode(hashlib.sha1(data).digest()).decode()


def is_media(name):
    return os.path.splitext(name)[1].lower() in MEDIA_EXT


# ------------------------------------------------------------- Takeout reading
class TakeoutEntry:
    def __init__(self, source, inner, reader):
        self.source = source   # zip path or directory root
        self.inner = inner     # path inside the archive / relative to root
        self._reader = reader

    def read(self):
        return self._reader()

    @property
    def dir(self):
        return os.path.dirname(self.inner)

    @property
    def name(self):
        return os.path.basename(self.inner)


def iter_takeout(paths):
    """Yield TakeoutEntry for every file under Takeout/Google Photos (or Google Fotos etc.)."""
    for p in paths:
        if os.path.isdir(p):
            for root, _dirs, files in os.walk(p):
                for f in files:
                    full = os.path.join(root, f)
                    rel = os.path.relpath(full, p)
                    yield TakeoutEntry(p, rel, (lambda fp=full: open(fp, "rb").read()))
        elif zipfile.is_zipfile(p):
            z = zipfile.ZipFile(p)
            for info in z.infolist():
                if info.is_dir():
                    continue
                yield TakeoutEntry(p, info.filename, (lambda zz=z, n=info.filename: zz.read(n)))
        else:
            log(f"skip (not a folder or zip): {p}")


def media_candidates_for_json(json_name, title):
    """Possible media file names for a Takeout JSON sidecar."""
    names = []
    m = SUPPL_RE.match(json_name)
    if m:
        base, dup = m.group("base"), m.group("dup") or ""
        if dup:
            stem, ext = os.path.splitext(base)
            names.append(stem + dup + ext)
        names.append(base)
    if title:
        names.append(title)
    return [n for n in names if n]


def collect_takeout(paths):
    """Returns list of dicts: {entry, json, sha} with one item per unique media checksum."""
    by_dir_media, jsons = {}, []
    album_entries = 0
    for e in iter_takeout(paths):
        low = e.name.lower()
        if low.endswith(".json"):
            if low in SKIP_JSON:
                continue
            jsons.append(e)
        elif is_media(e.name):
            by_dir_media.setdefault((e.source, e.dir), {})[e.name] = e
            album_entries += 1
    matched, unmatched_json = {}, 0
    for j in jsons:
        try:
            meta = json.loads(j.read().decode("utf-8", errors="replace"))
        except ValueError:
            continue
        if not isinstance(meta, dict) or not ("photoTakenTime" in meta or "geoData" in meta):
            continue
        media = by_dir_media.get((j.source, j.dir), {})
        hit = None
        for cand in media_candidates_for_json(j.name, meta.get("title", "")):
            if cand in media:
                hit = media[cand]
                break
        if hit is None:   # truncated names: unique prefix match in the same folder
            m = SUPPL_RE.match(j.name)
            base = m.group("base") if m else ""
            if len(base) >= 8:
                pref = [n for n in media if n.startswith(os.path.splitext(base)[0])]
                if len(pref) == 1:
                    hit = media[pref[0]]
        if hit is None:
            unmatched_json += 1
            continue
        matched[(hit.source, hit.inner)] = (hit, meta)
    uniq = {}
    for hit, meta in matched.values():
        sha = b64sha1_bytes(hit.read())
        if sha not in uniq:
            uniq[sha] = {"entry": hit, "json": meta, "sha": sha}
    log(f"takeout: {album_entries} media entries, {len(jsons)} JSON sidecars, "
        f"{len(matched)} matched, {unmatched_json} unmatched JSON, {len(uniq)} unique media")
    return list(uniq.values())


def json_values(meta):
    out = {"date": None, "lat": None, "lon": None, "description": ""}
    ts = (meta.get("photoTakenTime") or {}).get("timestamp")
    if ts and str(ts).isdigit() and int(ts) > 0:
        out["date"] = dt.datetime.fromtimestamp(int(ts), tz=dt.timezone.utc)
    for key in ("geoData", "geoDataExif"):
        g = meta.get(key) or {}
        lat, lon = g.get("latitude") or 0, g.get("longitude") or 0
        if lat or lon:
            out["lat"], out["lon"] = float(lat), float(lon)
            break
    out["description"] = (meta.get("description") or "").strip()
    return out


# ------------------------------------------------------------------- exiftool
def exif_inside(files):
    """{path: {'date': bool, 'gps': bool, 'description': bool}} from the file bytes."""
    out = {}
    if not files:
        return out
    if not shutil.which("exiftool"):
        raise RuntimeError("exiftool is not installed (apt-get install libimage-exiftool-perl)")
    for i in range(0, len(files), 200):
        chunk = files[i:i + 200]
        cmd = ["exiftool", "-j", "-n", "-q", "-q", "-api", "QuickTimeUTC",
               "-DateTimeOriginal", "-CreateDate", "-MediaCreateDate", "-GPSLatitude",
               "-GPSLongitude", "-ImageDescription", "-Description", "-Caption-Abstract"] + chunk
        res = subprocess.run(cmd, capture_output=True, text=True)
        try:
            rows = json.loads(res.stdout or "[]")
        except ValueError:
            rows = []
        for r in rows:
            def has_date(v):
                return bool(v) and not str(v).startswith("0000")
            out[r.get("SourceFile")] = {
                "date": any(has_date(r.get(k)) for k in ("DateTimeOriginal", "CreateDate", "MediaCreateDate")),
                "gps": r.get("GPSLatitude") not in (None, "", 0) or r.get("GPSLongitude") not in (None, "", 0),
                "description": any(str(r.get(k) or "").strip() for k in ("ImageDescription", "Description", "Caption-Abstract")),
            }
    return out


# --------------------------------------------------------------------- report
REPORT_FIELDS = ["asset_id", "immich_name", "takeout_file", "field", "action", "reason",
                 "in_file", "immich_value", "takeout_value", "file_time"]


def cmd_report(a):
    api = Api(a.server, a.key)
    items = collect_takeout(a.paths)
    if not items:
        log("no Takeout media with JSON sidecars found")
        return 2
    found = api.bulk_check([(str(i), it["sha"]) for i, it in enumerate(items)])
    dups = [(items[int(cid)], aid) for cid, aid in found.items() if aid]
    log(f"exact duplicates already in Immich: {len(dups)} of {len(items)}")

    pool = None
    if not a.all:
        tid = api.tag_id(a.tag)
        if not tid:
            log(f"tag '{a.tag}' not found in Immich - nothing was uploaded by the own-folder step "
                f"(or use --all to check every exact duplicate)")
            return 3
        pool = {x["id"]: x for x in api.search(tagIds=[tid])}
        dups = [(it, aid) for it, aid in dups if aid in pool]
        log(f"of those, from your own folders (tag {a.tag}): {len(dups)}")

    tmp = tempfile.mkdtemp(prefix="imm-report-")
    rows = []
    try:
        paths = {}
        for n, (it, aid) in enumerate(dups):
            ext = os.path.splitext(it["entry"].name)[1]
            fp = os.path.join(tmp, f"{n}{ext}")
            with open(fp, "wb") as f:
                f.write(it["entry"].read())
            paths[fp] = (it, aid)
        inside = exif_inside(list(paths))
        for fp, (it, aid) in paths.items():
            asset = pool.get(aid) if pool else None
            if not asset or "exifInfo" not in asset:
                asset = api.asset(aid)
            ex = asset.get("exifInfo") or {}
            jv = json_values(it["json"])
            fin = inside.get(fp, {"date": False, "gps": False, "description": False})
            tfile = f"{os.path.basename(it['entry'].source)}:{it['entry'].inner}"
            base = {"asset_id": aid, "immich_name": asset.get("originalFileName", ""),
                    "takeout_file": tfile, "file_time": asset.get("fileModifiedAt", "")}
            # date
            if jv["date"]:
                im = parse_iso(ex.get("dateTimeOriginal")) or parse_iso(asset.get("fileCreatedAt"))
                ft = parse_iso(asset.get("fileModifiedAt"))
                r = dict(base, field="date", in_file="yes" if fin["date"] else "no",
                         immich_value=iso_utc(im) if im else "", takeout_value=iso_utc(jv["date"]))
                if fin["date"]:
                    r.update(action="KEEP", reason="date is inside the file")
                elif im and abs((im - jv["date"]).total_seconds()) <= DATE_TOLERANCE_S:
                    r.update(action="SAME", reason="Immich already has the Takeout date")
                elif im and ft and abs((im - ft).total_seconds()) <= FALLBACK_TOLERANCE_S:
                    r.update(action="FILL", reason="no date in file; Immich shows the file time")
                else:
                    r.update(action="GUESS", reason="no date in file; Immich date came from the "
                             "file name or was set by hand - filled only with --include-guessed")
                rows.append(r)
            # gps
            if jv["lat"] is not None:
                ilat, ilon = ex.get("latitude"), ex.get("longitude")
                r = dict(base, field="gps", in_file="yes" if fin["gps"] else "no",
                         immich_value="" if ilat is None else f"{ilat},{ilon}",
                         takeout_value=f"{jv['lat']},{jv['lon']}")
                if fin["gps"]:
                    r.update(action="KEEP", reason="GPS is inside the file")
                elif ilat is not None:
                    same = abs(ilat - jv["lat"]) < 1e-4 and abs((ilon or 0) - jv["lon"]) < 1e-4
                    r.update(action="SAME" if same else "KEEP",
                             reason="Immich already has this GPS" if same else "Immich has a different GPS value")
                else:
                    r.update(action="FILL", reason="no GPS in file or Immich")
                rows.append(r)
            # description
            if jv["description"]:
                idesc = (ex.get("description") or "").strip()
                r = dict(base, field="description", in_file="yes" if fin["description"] else "no",
                         immich_value=idesc, takeout_value=jv["description"])
                if idesc == jv["description"]:
                    r.update(action="SAME", reason="Immich already has this description")
                elif idesc:
                    r.update(action="KEEP", reason="Immich has a different description")
                else:
                    r.update(action="FILL", reason="no description in Immich")
                rows.append(r)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    with open(a.out, "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=REPORT_FIELDS)
        w.writeheader()
        w.writerows(rows)
    counts = {}
    for r in rows:
        counts[(r["field"], r["action"])] = counts.get((r["field"], r["action"]), 0) + 1
    print(f"Report: {a.out}")
    print(f"  own-folder files that are exact copies of Takeout items: {len(dups)}")
    for fld in ("date", "gps", "description"):
        parts = [f"{act} {counts[(fld, act)]}" for act in ("FILL", "GUESS", "KEEP", "SAME") if (fld, act) in counts]
        if parts:
            print(f"  {fld:<12} " + ", ".join(parts))
    print("  FILL = empty, can be filled   GUESS = fallback from name/hand, opt-in   "
          "KEEP = existing value, never changed   SAME = nothing to do")
    return 0


# ----------------------------------------------------------------------- fill
UNDO_FIELDS = ["time", "asset_id", "immich_name", "field", "old_value", "new_value"]


def read_rows(path):
    with open(path, newline="", encoding="utf-8") as f:
        return list(csv.DictReader(f))


def current_value(asset, field):
    ex = asset.get("exifInfo") or {}
    if field == "date":
        d = parse_iso(ex.get("dateTimeOriginal")) or parse_iso(asset.get("fileCreatedAt"))
        return iso_utc(d) if d else ""
    if field == "gps":
        return "" if ex.get("latitude") is None else f"{ex.get('latitude')},{ex.get('longitude')}"
    return (ex.get("description") or "").strip()


def cmd_fill(a):
    fields = set(a.fields.split(","))
    wanted = {"FILL"} | ({"GUESS"} if a.include_guessed else set())
    rows = [r for r in read_rows(a.report) if r["action"] in wanted and r["field"] in fields]
    if not rows:
        print("Nothing to fill (no FILL rows for the chosen fields).")
        return 0
    if not a.apply:
        print(f"{'file in Immich':<34} {'field':<12} {'now':<26} -> new")
        for r in rows:
            print(f"{r['immich_name'][:33]:<34} {r['field']:<12} {(r['immich_value'] or '(empty)')[:25]:<26} -> {r['takeout_value']}")
        print(f"{len(rows)} change(s) on {len({r['asset_id'] for r in rows})} asset(s).")
        return 0
    api = Api(a.server, a.key)
    done = skipped = 0
    new_file = not os.path.exists(a.undo)
    by_asset = {}
    for r in rows:
        by_asset.setdefault(r["asset_id"], []).append(r)
    wait_jobs(api, 600)          # metadata jobs still running could overwrite what we write
    with open(a.undo, "a", newline="", encoding="utf-8") as uf:
        w = csv.DictWriter(uf, fieldnames=UNDO_FIELDS)
        if new_file:
            w.writeheader()
        for aid, arows in by_asset.items():
            asset = api.asset(aid)
            body, undo_rows = {}, []
            for r in arows:
                now = current_value(asset, r["field"])
                if now != r["immich_value"]:
                    log(f"skip {r['immich_name']} {r['field']}: changed since the report ({now!r})")
                    skipped += 1
                    continue
                if r["field"] == "date":
                    body["dateTimeOriginal"] = r["takeout_value"]
                elif r["field"] == "gps":
                    lat, lon = r["takeout_value"].split(",")
                    body.update(latitude=float(lat), longitude=float(lon))
                else:
                    body["description"] = r["takeout_value"]
                undo_rows.append({"time": iso_utc(dt.datetime.now(dt.timezone.utc)), "asset_id": aid,
                                  "immich_name": r["immich_name"], "field": r["field"],
                                  "old_value": now, "new_value": r["takeout_value"]})
            if not body:
                continue
            w.writerows(undo_rows)   # undo is written BEFORE the change
            uf.flush()
            api.call("PUT", f"/assets/{aid}", body)   # one update per asset
            done += len(undo_rows)
    print(f"Filled {done}, skipped {skipped}. Undo file: {a.undo}")
    return 0


def cmd_undo(a):
    api = Api(a.server, a.key)
    rows = read_rows(a.undo)
    done = manual = 0
    bodies = {}
    for r in reversed(rows):
        b = bodies.setdefault(r["asset_id"], {})
        if r["field"] == "date" and r["old_value"]:
            b["dateTimeOriginal"] = r["old_value"]
            done += 1
        elif r["field"] == "description":
            b["description"] = r["old_value"]
            done += 1
        elif r["field"] == "gps" and r["old_value"]:
            lat, lon = r["old_value"].split(",")
            b.update(latitude=float(lat), longitude=float(lon))
            done += 1
        else:
            manual += 1
            print(f"  manual: {r['immich_name']} - GPS was empty before; remove it in Immich "
                  f"(Info panel -> location) if you want it gone")
    wait_jobs(api, 600)
    for aid, b in bodies.items():
        if b:
            api.call("PUT", f"/assets/{aid}", b)
    print(f"Reverted {done} change(s); {manual} need a manual step.")
    return 0


# ------------------------------------------------------------------- summarize
SUMMARY_KEYS = ["discovered image", "discovered video", "discovered sidecar", "discovered metadata",
                "discovered unsupported file", "discovered banned file", "uploaded successfully",
                "server asset upgraded", "metadata updated", "server has duplicate",
                "discarded local duplicate", "discarded server better", "discarded filtered",
                "discarded unsupported", "discarded banned", "upload failed", "server error",
                "file access error", "incomplete processing", "missing metadata", "added to album",
                "tagged", "stacked"]


def cmd_summarize(a):
    text = open(a.log, encoding="utf-8", errors="replace").read()
    counts = {}
    for key in SUMMARY_KEYS:
        # report lines look like "uploaded successfully          :      12  (1.2 MB)"
        m = re.findall(r"^\S*.*?\b" + re.escape(key) + r"\s*:\s*([0-9]+)", text, re.MULTILINE)
        if m:
            counts[key] = int(m[-1])
    if not counts:
        print("(no counters found in the log)")
        return 1
    for k in SUMMARY_KEYS:
        if counts.get(k):
            print(f"  {k:<28} {counts[k]:>7}")
    errlines = [ln for ln in text.splitlines() if re.match(r"^\S+ \S+ ERR ", ln)]

    def files(pattern):
        return sorted(set(re.findall(r"^\S+ \S+ \w+ " + pattern + r" file=(.+?)(?: reason=.*)?$", text, re.MULTILINE)))
    ups = files("server asset upgraded")
    if ups:
        print(f"  Same name + date as one of your files but LARGER - immich-go replaces yours ({len(ups)}):")
        for f in ups[:a.max]:
            print(f"      {f}")
    dups = files("discarded local duplicate")
    if dups and a.show_local_dups:
        print(f"  Skipped because the same bytes appear under another name in the input ({len(dups)}):")
        for f in dups[:a.max]:
            print(f"      {f}")
        if len(dups) > a.max:
            print(f"      ... {len(dups) - a.max} more in the log")
    if errlines:
        print(f"  ERRORS in the log ({len(errlines)}):")
        for ln in errlines[:a.max]:
            print(f"      {ln[20:180]}")
    if a.json:
        print(json.dumps(counts))
    errs = sum(counts.get(k, 0) for k in ("upload failed", "server error", "file access error", "incomplete processing"))
    if errs or any("failed to create album" not in ln for ln in errlines):
        return 4
    return 3 if errlines else 0     # 3 = only album errors (repairable)


# ------------------------------------------------------ album repair (0.32.0 bug)
def cmd_albums_repair(a):
    """immich-go 0.32.0 sends an empty asset id for a local duplicate, so Immich rejects
    the whole album (400 invalid uuid). Re-create those albums from the log."""
    api = Api(a.server, a.key)
    roots = dict(r.split("=", 1) for r in a.root)
    text = open(a.log, encoding="utf-8", errors="replace").read()
    failed = set(re.findall(r"failed to create album.*?\n?\s*album=([^\n]+)", text, re.DOTALL))
    failed |= set(re.findall(r"ERR failed to create album[^\n]*\balbum=([^\n]+)", text))
    failed = {f.strip() for f in failed}
    if not failed:
        print("  albums: nothing to repair")
        return 0
    members = {}
    for root, rel, album in re.findall(r" added to album file=([^:]+):(.+?) album=(.+)$", text, re.MULTILINE):
        album = album.strip()
        if album in failed:
            members.setdefault(album, []).append((root, rel))
    existing = {al["albumName"]: al["id"] for al in api.call("GET", "/albums") or []}
    for album, files in sorted(members.items()):
        items, seen = [], set()
        for root, rel in files:
            path = os.path.join(roots.get(root, ""), rel)
            if not os.path.isfile(path):
                log(f"  albums: cannot read {root}:{rel}")
                continue
            h = hashlib.sha1()
            with open(path, "rb") as f:
                for chunk in iter(lambda: f.read(1 << 20), b""):
                    h.update(chunk)
            items.append((str(len(items)), base64.b64encode(h.digest()).decode()))
        ids = []
        for aid in api.bulk_check(items).values():
            if aid and aid not in seen:
                seen.add(aid)
                ids.append(aid)
        if not ids:
            continue
        if album in existing:
            api.call("PUT", f"/albums/{existing[album]}/assets", {"ids": ids})
            print(f"  albums: added {len(ids)} asset(s) to existing album '{album}'")
        else:
            api.call("POST", "/albums", {"albumName": album, "assetIds": ids})
            print(f"  albums: re-created album '{album}' with {len(ids)} asset(s)")
    return 0


# ------------------------------------------- tags-verify (metadata-extraction race)
def cmd_tags_verify(a):
    """immich-go tags each file right after upload, but Immich's metadata extraction then
    REPLACES the asset's tags with the ones it reads from the file/sidecar, so a tag can be
    lost. Re-apply every tag immich-go logged ('tagged file=ROOT:rel tag=X') once the
    queues are idle, and verify."""
    api = Api(a.server, a.key)
    roots = dict(r.split("=", 1) for r in a.root)
    text = open(a.log, encoding="utf-8", errors="replace").read()
    want = {}
    for root, rel, tag in re.findall(r" tagged file=([^:]+):(.+?) tag=(.+)$", text, re.MULTILINE):
        if root in roots:
            want.setdefault((root, rel), set()).add(tag.strip())
    if not want:
        print("  tags: nothing to verify")
        return 0
    wait_jobs(api, 900)
    items, keys = [], []
    for (root, rel) in want:
        path = os.path.join(roots[root], rel)
        if not os.path.isfile(path):
            continue
        h_ = hashlib.sha1()
        with open(path, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h_.update(chunk)
        items.append((str(len(keys)), base64.b64encode(h_.digest()).decode()))
        keys.append((root, rel))
    found = api.bulk_check(items)
    tag_ids = {t.get("value"): t["id"] for t in api.call("GET", "/tags") or []}
    fixed = bad = checked = 0
    for cid, aid in found.items():
        if not aid:
            continue
        need = {tag_ids[t] for t in want[keys[int(cid)]] if t in tag_ids}
        checked += 1
        for attempt in range(4):
            have = {t["id"] for t in (api.asset(aid).get("tags") or [])}
            missing = need - have
            if not missing:
                break
            api.call("PUT", "/tags/assets", {"tagIds": sorted(missing), "assetIds": [aid]})
            wait_jobs(api, 300)
            time.sleep(2 * attempt)
        if missing:
            bad += 1
            print(f"  tags: {keys[int(cid)][1]}: still missing after 4 tries")
        elif attempt:
            fixed += 1
    print(f"  tags: {checked} asset(s) checked, {fixed} had lost a tag and were re-tagged, {bad} unresolved")
    return 1 if bad else 0


# ------------------------------------- tags/albums guard around the Takeout import
def cmd_guard_snapshot(a):
    """Before the Takeout import: remember tags + albums of every own-folder asset, so
    they can be re-applied when immich-go replaces a same-name file with a larger copy
    (immich-go deletes the old asset for good, its tags and albums go with it)."""
    api = Api(a.server, a.key)
    tid = api.tag_id(a.tag)
    if not tid:
        json.dump({"assets": {}}, open(a.out, "w"))
        print("  guard: no own-folder uploads tagged yet - nothing to protect")
        return 0
    own = {x["id"]: x for x in api.search(tagIds=[tid])}
    snap = {aid: {"name": x["originalFileName"],
                  "date": (x.get("exifInfo") or {}).get("dateTimeOriginal") or x.get("fileCreatedAt"),
                  "tags": [], "albums": []} for aid, x in own.items()}
    all_tags = api.call("GET", "/tags") or []
    parent = {t["id"]: t.get("parentId") for t in all_tags}
    for t in all_tags:
        for x in api.search(tagIds=[t["id"]]):   # also returns assets of child tags
            if x["id"] in snap:
                snap[x["id"]]["tags"].append(t["id"])
    for s_ in snap.values():                     # keep the leaves: drop ancestors of other matches
        have = set(s_["tags"])
        anc = set()
        for tid_ in have:
            p_ = parent.get(tid_)
            while p_:
                anc.add(p_)
                p_ = parent.get(p_)
        s_["tags"] = [t_ for t_ in s_["tags"] if t_ not in anc]
    for al in api.call("GET", "/albums") or []:
        for x in api.search(albumIds=[al["id"]]):
            if x["id"] in snap:
                snap[x["id"]]["albums"].append(al["id"])
    json.dump({"time": iso_utc(dt.datetime.now(dt.timezone.utc)), "assets": snap}, open(a.out, "w"))
    print(f"  guard: remembered tags/albums of {len(snap)} own-folder asset(s)")
    return 0


def cmd_guard_restore(a):
    api = Api(a.server, a.key)
    snap = json.load(open(a.snapshot)).get("assets", {})
    restored = missing = 0
    todo = []
    for old_id, s in snap.items():
        try:
            cur = api.asset(old_id)
            if cur and not cur.get("isTrashed"):
                continue
        except RuntimeError as e:
            if "HTTP 400" not in str(e) and "HTTP 404" not in str(e):
                raise
        want = parse_iso(s["date"])
        cands = [x for x in api.search(originalFileName=s["name"]) if x["id"] not in snap
                 and x["originalFileName"] == s["name"] and not x.get("isTrashed")]
        cands = [x for x in cands if want is None or abs(((parse_iso((x.get("exifInfo") or {}).get("dateTimeOriginal"))
                 or parse_iso(x.get("fileCreatedAt")) or want) - want).total_seconds()) <= 5]
        if len(cands) != 1:
            missing += 1
            print(f"  guard: {s['name']} was replaced but no unique successor found ({len(cands)} candidates)")
            continue
        todo.append((s, cands[0]["id"]))
    # Immich's metadata extraction REPLACES an asset's tags with the ones in the file /
    # sidecar (MetadataService.applyTagList), so tag changes can be lost while a fresh
    # upload is still being processed: let the queues settle, tag in one call, verify.
    wait_jobs(api, 600)
    bad = 0
    for s, new_id in todo:
        for al in s["albums"]:
            api.call("PUT", f"/albums/{al}/assets", {"ids": [new_id]})
        ok = not s["tags"]
        for attempt in range(4):
            if ok:
                break
            api.call("PUT", "/tags/assets", {"tagIds": s["tags"], "assetIds": [new_id]})
            wait_jobs(api, 300)
            have = {t["id"] for t in (api.asset(new_id).get("tags") or [])}
            ok = set(s["tags"]) <= have
            if not ok:
                time.sleep(3 * (attempt + 1))
        if ok:
            restored += 1
            print(f"  guard: {s['name']}: re-applied {len(s['tags'])} tag(s) and {len(s['albums'])} album(s) to the Takeout copy")
        else:
            bad += 1
            print(f"  guard: {s['name']}: tags could not be verified after 4 tries - check it in Immich")
    print(f"  guard: {restored} replaced own file(s) restored, {missing + bad} need a manual look")
    return 1 if missing or bad else 0


# ------------------------------------------------------------------ selftest
def cmd_jobs_wait(a):
    return wait_jobs(Api(a.server, a.key), a.timeout)


def wait_jobs(api, timeout=300):
    """Wait until Immich's non-ML job queues are idle (metadata extraction, sidecars...)."""
    deadline = time.time() + timeout
    time.sleep(3)
    quiet = 0
    while time.time() < deadline:
        jobs = api.call("GET", "/jobs") or {}
        busy = 0
        for name, j in jobs.items():
            if name in ("smartSearch", "faceDetection", "facialRecognition", "duplicateDetection", "ocr"):
                continue   # ML jobs: the selftest runs without the ML container
            c = j.get("jobCounts", {})
            busy += c.get("active", 0) + c.get("waiting", 0) + c.get("delayed", 0)
        quiet = quiet + 1 if busy == 0 else 0
        if quiet >= 3:
            return 0
        time.sleep(2)
    log("timeout waiting for Immich jobs")
    return 1


def cmd_bootstrap(a):
    api = Api(a.server)
    for _ in range(90):
        try:
            if (api.call("GET", "/server/ping") or {}).get("res") == "pong":
                break
        except RuntimeError:
            pass
        time.sleep(2)
    try:
        api.call("POST", "/auth/admin-sign-up", {"email": a.email, "password": a.password, "name": "Selftest"})
    except RuntimeError as e:
        log(f"admin sign-up: {e}")
    tok = api.call("POST", "/auth/login", {"email": a.email, "password": a.password})["accessToken"]
    key = Api(a.server, token=tok).call("POST", "/api-keys", {"name": "immich-migrate selftest", "permissions": ["all"]})
    if a.save:
        with open(a.save, "w") as f:
            f.write(f"email={a.email}\npassword={a.password}\napi_key={key['secret']}\n")
        os.chmod(a.save, 0o600)
    print(key["secret"])
    return 0


def _img(path, color, label, quality=92, size=(640, 480)):
    from PIL import Image, ImageDraw
    im = Image.new("RGB", size, color)
    d = ImageDraw.Draw(im)
    for i in range(0, size[0], 16):   # texture so recompression changes bytes
        d.line([(i, 0), (size[0] - i, size[1])], fill=((i * 7) % 255, (i * 3) % 255, (i * 5) % 255))
    d.rectangle([20, 20, 400, 70], fill=(255, 255, 255))
    d.text((30, 35), label, fill=(0, 0, 0))
    os.makedirs(os.path.dirname(path), exist_ok=True)
    im.save(path, "JPEG", quality=quality)


def _exif(path, date=None, gps=None):
    args = ["exiftool", "-q", "-overwrite_original", "-all="]
    if date:
        args += [f"-DateTimeOriginal={date}", f"-CreateDate={date}"]
    if gps:
        lat, lon = gps
        args += [f"-GPSLatitude={abs(lat)}", f"-GPSLatitudeRef={'N' if lat >= 0 else 'S'}",
                 f"-GPSLongitude={abs(lon)}", f"-GPSLongitudeRef={'E' if lon >= 0 else 'W'}"]
    subprocess.run(args + [path], check=True)


def _ts(s):
    return str(int(dt.datetime.strptime(s, "%Y-%m-%d %H:%M:%S").replace(tzinfo=dt.timezone.utc).timestamp()))


def _gjson(title, taken=None, gps=None, desc=""):
    return json.dumps({
        "title": title, "description": desc,
        "photoTakenTime": {"timestamp": _ts(taken) if taken else "0"},
        "creationTime": {"timestamp": _ts("2022-01-01 00:00:00")},
        "geoData": {"latitude": gps[0] if gps else 0.0, "longitude": gps[1] if gps else 0.0, "altitude": 0.0},
        "geoDataExif": {"latitude": 0.0, "longitude": 0.0, "altitude": 0.0},
    })


def cmd_gen_testset(a):
    out = os.path.abspath(a.out)
    own = os.path.join(out, "Pictures")
    tk = os.path.join(out, "tk")          # files destined for the Takeout zip
    if os.path.exists(out):
        shutil.rmtree(out)
    os.makedirs(own)
    os.makedirs(tk)
    P = lambda *p: os.path.join(own, *p)  # noqa: E731
    # ---- own folders (renamed / sorted) ----
    _img(P("Family", "Birthdays", "2019", "Grandma 90th cake.jpg"), (200, 80, 80), "cake")
    _exif(P("Family", "Birthdays", "2019", "Grandma 90th cake.jpg"), "2019:06:15 14:00:00", (40.1, -75.1))
    _img(P("Family", "Birthdays", "2019", "Grandma 90th candles.jpg"), (200, 120, 60), "candles")
    _exif(P("Family", "Birthdays", "2019", "Grandma 90th candles.jpg"))            # no date, no GPS
    _img(P("Pets", "Dogs", "Rex", "Rex at beach.jpg"), (60, 120, 200), "beach")
    _exif(P("Pets", "Dogs", "Rex", "Rex at beach.jpg"), "2020:08:01 11:00:00")
    os.makedirs(P("Pets", "Favourites"), exist_ok=True)
    shutil.copy2(P("Pets", "Dogs", "Rex", "Rex at beach.jpg"), P("Pets", "Favourites", "Rex at beach copy.jpg"))
    _img(P("Pets", "Dogs", "Rex", "IMG_0004.jpg"), (90, 160, 90), "rex4", quality=60)
    _exif(P("Pets", "Dogs", "Rex", "IMG_0004.jpg"), "2020:08:02 09:00:00")
    _img(P("Pets", "Dogs", "Rex", "Rex sleeping.jpg"), (120, 90, 160), "sleeping")
    _exif(P("Pets", "Dogs", "Rex", "Rex sleeping.jpg"), "2020:08:03 22:00:00")      # date, no GPS
    _img(P("Pets", "Cats", "Tom.jpg"), (160, 160, 60), "tom")
    _exif(P("Pets", "Cats", "Tom.jpg"), "2021:02:02 10:00:00")
    _img(P("Trips", "Italy", "Rome", "Colosseum.jpg"), (180, 150, 110), "colosseum")
    _exif(P("Trips", "Italy", "Rome", "Colosseum.jpg"), "2018:05:10 10:00:00", (41.89, 12.49))
    _img(P("Trips", "Italy", "Rome", "Trevi.jpg"), (110, 150, 180), "trevi")
    _exif(P("Trips", "Italy", "Rome", "Trevi.jpg"), "2018:05:11 10:00:00")
    _img(P("Trips", "Italy", "Rome", "Day 1", "Forum.jpg"), (150, 110, 90), "forum")
    _exif(P("Trips", "Italy", "Rome", "Day 1", "Forum.jpg"), "2018:05:10 15:00:00")
    _img(P("Trips", "Italy", "Rome", "Day 1", "Palatine.jpg"), (90, 110, 150), "palatine")
    _exif(P("Trips", "Italy", "Rome", "Day 1", "Palatine.jpg"))                     # own-only, no date
    _img(P("Trips", "Italy", "Florence", "Duomo.jpg"), (200, 200, 200), "duomo")
    _exif(P("Trips", "Italy", "Florence", "Duomo.jpg"), "2018:05:14 12:00:00")
    os.makedirs(P("Videos"), exist_ok=True)
    with open(P("Videos", "Fireworks clip.mp4"), "wb") as f:
        f.write(base64.b64decode(a.video_b64 or os.environ.get("SELFTEST_MP4_B64", "")))
    mtime = dt.datetime(2024, 3, 1, 12, 0, tzinfo=dt.timezone.utc).timestamp()
    for root, _d, files in os.walk(own):
        for fn in files:
            os.utime(os.path.join(root, fn), (mtime, mtime))

    # ---- takeout ----
    T = lambda *p: os.path.join(tk, "Takeout", "Google Photos", *p)  # noqa: E731
    y19, y20, y18, y21 = T("Photos from 2019"), T("Photos from 2020"), T("Photos from 2018"), T("Photos from 2021")
    for d in (y19, y20, y18, y21, T("Grandma 90"), T("Italy 2018"), T("Summer 2021")):
        os.makedirs(d, exist_ok=True)
    cp = shutil.copy2
    cp(P("Family", "Birthdays", "2019", "Grandma 90th cake.jpg"), os.path.join(y19, "IMG_0001.jpg"))
    open(os.path.join(y19, "IMG_0001.jpg.json"), "w").write(_gjson("IMG_0001.jpg", "2019-06-15 14:00:00", (40.1, -75.1)))
    cp(P("Family", "Birthdays", "2019", "Grandma 90th candles.jpg"), os.path.join(y19, "IMG_0002.jpg"))
    open(os.path.join(y19, "IMG_0002.jpg.supplemental-metadata.json"), "w").write(
        _gjson("IMG_0002.jpg", "2019-06-15 14:05:00", (40.2, -75.2), "Candles!"))
    for name in ("IMG_0001.jpg", "IMG_0002.jpg"):     # album copy of the same files
        cp(os.path.join(y19, name), T("Grandma 90", name))
    cp(os.path.join(y19, "IMG_0001.jpg.json"), T("Grandma 90", "IMG_0001.jpg.json"))
    cp(os.path.join(y19, "IMG_0002.jpg.supplemental-metadata.json"), T("Grandma 90", "IMG_0002.jpg.supplemental-metadata.json"))
    open(T("Grandma 90", "metadata.json"), "w").write(json.dumps({"title": "Grandma 90"}))
    # recompressed copy of "Rex at beach"
    from PIL import Image
    Image.open(P("Pets", "Dogs", "Rex", "Rex at beach.jpg")).save(os.path.join(y20, "IMG_0003.jpg"), "JPEG", quality=40)
    _exif(os.path.join(y20, "IMG_0003.jpg"), "2020:08:01 11:00:00")
    open(os.path.join(y20, "IMG_0003.jpg.supplemental-metad.json"), "w").write(_gjson("IMG_0003.jpg", "2020-08-01 11:00:00"))
    # same name + same date as an own file, but larger (better quality)
    _img(os.path.join(y20, "IMG_0004.jpg"), (90, 160, 90), "rex4", quality=97)
    _exif(os.path.join(y20, "IMG_0004.jpg"), "2020:08:02 09:00:00")
    open(os.path.join(y20, "IMG_0004.jpg.supplemental-metadata.json"), "w").write(_gjson("IMG_0004.jpg", "2020-08-02 09:00:00"))
    cp(P("Pets", "Dogs", "Rex", "Rex sleeping.jpg"), os.path.join(y20, "IMG_0005.jpg"))
    open(os.path.join(y20, "IMG_0005.jpg.supplemental-metadata.json"), "w").write(
        _gjson("IMG_0005.jpg", "2020-08-03 22:00:00", (41.0, -74.0)))
    cp(P("Trips", "Italy", "Rome", "Colosseum.jpg"), os.path.join(y18, "IMG_0010.jpg"))
    open(os.path.join(y18, "IMG_0010.jpg.supplemental-metadata.json"), "w").write(
        _gjson("IMG_0010.jpg", "2018-05-10 10:00:00", (41.89, 12.49), "Rome 2018"))
    cp(os.path.join(y18, "IMG_0010.jpg"), T("Italy 2018", "IMG_0010.jpg"))
    cp(os.path.join(y18, "IMG_0010.jpg.supplemental-metadata.json"), T("Italy 2018", "IMG_0010.jpg.supplemental-metadata.json"))
    open(T("Italy 2018", "metadata.json"), "w").write(json.dumps({"title": "Italy 2018"}))
    cp(P("Trips", "Italy", "Rome", "Trevi.jpg"), os.path.join(y18, "IMG_0011.jpg"))
    open(os.path.join(y18, "IMG_0011.jpg.supplemental-metadata.json"), "w").write(
        _gjson("IMG_0011.jpg", "2018-05-12 09:00:00"))     # differs from the file's own date -> KEEP
    for n, day in ((20, "2021-07-01 10:00:00"), (21, "2021-07-02 10:00:00"), (22, "2021-07-03 10:00:00"), (23, "2021-07-04 10:00:00")):
        f = os.path.join(y21, f"IMG_00{n}.jpg")
        _img(f, (n * 9 % 255, 100, 150), f"takeout only {n}")
        _exif(f)
        open(f + ".supplemental-metadata.json", "w").write(_gjson(f"IMG_00{n}.jpg", day, (37.0 + n / 100, -122.0)))
    for n in (20, 21):
        cp(os.path.join(y21, f"IMG_00{n}.jpg"), T("Summer 2021", f"IMG_00{n}.jpg"))
        cp(os.path.join(y21, f"IMG_00{n}.jpg.supplemental-metadata.json"), T("Summer 2021", f"IMG_00{n}.jpg.supplemental-metadata.json"))
    open(T("Summer 2021", "metadata.json"), "w").write(json.dumps({"title": "Summer 2021"}))
    _img(os.path.join(y21, "IMG_0024.jpg"), (10, 10, 10), "no json")
    _exif(os.path.join(y21, "IMG_0024.jpg"))
    zpath = os.path.join(out, "takeout-20261231T120000Z-001.zip")
    with zipfile.ZipFile(zpath, "w", zipfile.ZIP_DEFLATED) as z:
        for root, _d, files in os.walk(tk):
            for fn in sorted(files):
                full = os.path.join(root, fn)
                z.write(full, os.path.relpath(full, tk))
    shutil.rmtree(tk)
    n_own = sum(len(f) for _r, _d, f in os.walk(own))
    print(f"testset: {n_own} own files in {own}, Takeout zip {zpath}")
    return 0


class Checker:
    def __init__(self):
        self.fails = 0
        self.lines = []

    def ok(self, cond, label, detail=""):
        tag = "PASS" if cond else "FAIL"
        if not cond:
            self.fails += 1
        line = f"  [{tag}] {label}" + (f"  ({detail})" if detail else "")
        self.lines.append(line)
        print(line, flush=True)

    def info(self, label):
        line = f"  [INFO] {label}"
        self.lines.append(line)
        print(line, flush=True)


def _all_assets(api):
    return api.search()


def _by_name(assets):
    out = {}
    for x in assets:
        out.setdefault(x["originalFileName"], []).append(x)
    return out


def _tags(api, aid):
    return [t.get("value") or t.get("name") for t in (api.asset(aid).get("tags") or [])]


def _albums_of(api, aid):
    return [al["albumName"] for al in (api.call("GET", f"/albums?assetId={aid}") or [])]


def cmd_check(a):
    api = Api(a.server, a.key)
    c = Checker()
    assets = _all_assets(api)
    names = _by_name(assets)
    ph = a.phase
    if ph == "own-dry":
        c.ok(len(assets) == 0, "dry run uploaded nothing", f"{len(assets)} assets on server")
    elif ph == "own":
        c.ok(len(assets) == 12, "own folders: 12 unique files uploaded (13 files, 1 local duplicate)", f"{len(assets)} assets")
        c.ok("Forum.jpg" in names and "Palatine.jpg" in names, "files 4 levels deep uploaded (Rome/Day 1)")
        c.ok("Fireworks clip.mp4" in names, "video uploaded")
        tid = api.tag_id("source/own")
        tagged = len(api.search(tagIds=[tid])) if tid else 0
        c.ok(tagged == len(assets), "every own upload carries source/own (after tag verify)", f"{tagged} of {len(assets)}")
        c.ok("Rex at beach copy.jpg" not in names or "Rex at beach.jpg" not in names,
             "byte-identical copy inside own folders stored once")
        if "Rex sleeping.jpg" in names:
            tg = _tags(api, names["Rex sleeping.jpg"][0]["id"])
            c.ok("source/own" in tg, "own uploads carry the source/own tag", ", ".join(tg))
            c.ok(any("Rex" in t for t in tg), "folder-as-tags tag present", ", ".join(tg))
            al = _albums_of(api, names["Rex sleeping.jpg"][0]["id"])
            c.ok("Rex" in al, "folder-as-album album 'Rex' present (repaired if immich-go failed it)", ", ".join(al))
    elif ph == "takeout":
        c.ok(len(assets) == 17, "after Takeout: 17 assets (12 own + 5 new; exact copies not re-uploaded)",
             f"{len(assets)} assets: " + ", ".join(sorted(names)))
        c.ok("Grandma 90th cake.jpg" in names and "IMG_0001.jpg" not in names,
             "exact duplicate keeps YOUR file name (Grandma 90th cake.jpg, not IMG_0001.jpg)")
        if "Grandma 90th cake.jpg" in names:
            al = _albums_of(api, names["Grandma 90th cake.jpg"][0]["id"])
            c.ok("Grandma 90" in al, "Takeout album added to your renamed copy", ", ".join(al))
        c.ok(("Rex at beach.jpg" in names or "Rex at beach copy.jpg" in names) and "IMG_0003.jpg" in names,
             "recompressed copy is NOT an exact duplicate: both stored (Review Duplicates territory)")
        c.ok("IMG_0024.jpg" not in names, "Takeout file without JSON skipped (include-unmatched off)")
        if "Grandma 90th candles.jpg" in names:
            ex = api.asset(names["Grandma 90th candles.jpg"][0]["id"]).get("exifInfo") or {}
            d = parse_iso(ex.get("dateTimeOriginal"))
            c.ok(not d or d.year != 2019, "catch confirmed: Takeout date NOT applied to your no-date file",
                 f"Immich date {ex.get('dateTimeOriginal')}, lat {ex.get('latitude')}")
        if "IMG_0004.jpg" in names:
            x = names["IMG_0004.jpg"]
            tg = _tags(api, x[0]["id"])
            c.info(f"same-name larger Takeout copy (IMG_0004.jpg): {len(x)} asset(s); tags now: "
                   f"{', '.join(tg) or 'none'}; albums: {', '.join(_albums_of(api, x[0]['id'])) or 'none'}")
            al4 = _albums_of(api, x[0]["id"])
            c.ok("source/own" in tg and any("Rex" in t for t in tg) and "Rex" in al4,
                 "guard: your tags + album re-applied after immich-go replaced a same-name file",
                 f"tags {', '.join(tg)}; albums {', '.join(al4)}")
    elif ph == "report":
        rows = read_rows(a.report)
        get = lambda n, f: [r for r in rows if r["immich_name"] == n and r["field"] == f]  # noqa: E731
        c.ok(any(r["action"] == "FILL" for r in get("Grandma 90th candles.jpg", "date")), "report: no-date file -> date FILL")
        c.ok(any(r["action"] == "FILL" for r in get("Grandma 90th candles.jpg", "gps")), "report: no-GPS file -> GPS FILL")
        c.ok(any(r["action"] == "FILL" for r in get("Grandma 90th candles.jpg", "description")), "report: description FILL")
        c.ok(any(r["action"] == "FILL" for r in get("Rex sleeping.jpg", "gps")), "report: GPS-only gap found")
        c.ok(any(r["action"] == "KEEP" for r in get("Rex sleeping.jpg", "date")), "report: date inside file -> KEEP")
        c.ok(any(r["action"] == "KEEP" for r in get("Trevi.jpg", "date")), "report: different date inside file -> KEEP (never overwritten)")
        c.ok(any(r["action"] == "FILL" for r in get("Colosseum.jpg", "description")), "report: description-only gap found")
        c.ok(not get("Tom.jpg", "date"), "report: own-only files are not listed")
    elif ph == "fill":
        ex = api.asset(names["Grandma 90th candles.jpg"][0]["id"]).get("exifInfo") or {}
        d = parse_iso(ex.get("dateTimeOriginal"))
        c.ok(d is not None and iso_utc(d) == "2019-06-15T14:05:00.000Z", "fill: date written", ex.get("dateTimeOriginal"))
        c.ok(ex.get("latitude") is not None and abs(ex["latitude"] - 40.2) < 1e-3, "fill: GPS written", f"{ex.get('latitude')},{ex.get('longitude')}")
        c.ok((ex.get("description") or "") == "Candles!", "fill: description written", ex.get("description"))
        ex2 = api.asset(names["Trevi.jpg"][0]["id"]).get("exifInfo") or {}
        d2 = parse_iso(ex2.get("dateTimeOriginal"))
        c.ok(d2 is not None and d2.day == 11, "fill: existing date left alone (Trevi.jpg)", ex2.get("dateTimeOriginal"))
        ex3 = api.asset(names["Rex sleeping.jpg"][0]["id"]).get("exifInfo") or {}
        c.ok(ex3.get("latitude") is not None, "fill: GPS-only gap filled (Rex sleeping.jpg)")
    elif ph == "undo":
        ex = api.asset(names["Grandma 90th candles.jpg"][0]["id"]).get("exifInfo") or {}
        d = parse_iso(ex.get("dateTimeOriginal"))
        c.ok(d is not None and d.year != 2019, "undo: date restored", ex.get("dateTimeOriginal"))
        c.ok((ex.get("description") or "") == "", "undo: description restored", repr(ex.get("description")))
    if a.results:
        with open(a.results, "a", encoding="utf-8") as f:
            f.write(f"--- {ph}\n" + "\n".join(c.lines) + "\n")
    return 1 if c.fails else 0


# ----------------------------------------------------------------------- main
def main():
    p = argparse.ArgumentParser(prog="immich-migrate-helper")
    sub = p.add_subparsers(dest="cmd", required=True)

    def srv(sp, key=True):
        sp.add_argument("--server", required=True)
        if key:
            sp.add_argument("--key", default=os.environ.get("IMMICH_API_KEY", ""))

    r = sub.add_parser("report"); srv(r)
    r.add_argument("--out", required=True)
    r.add_argument("--tag", default="source/own")
    r.add_argument("--all", action="store_true", help="check every exact duplicate, not only tagged own uploads")
    r.add_argument("paths", nargs="+")
    f = sub.add_parser("fill"); srv(f)
    f.add_argument("--report", required=True)
    f.add_argument("--undo", required=True)
    f.add_argument("--fields", default="date,gps,description")
    f.add_argument("--include-guessed", action="store_true")
    f.add_argument("--apply", action="store_true")
    u = sub.add_parser("undo"); srv(u)
    u.add_argument("--undo", required=True)
    s = sub.add_parser("summarize")
    s.add_argument("log")
    s.add_argument("--json", action="store_true")
    s.add_argument("--max", type=int, default=15)
    s.add_argument("--show-local-dups", action="store_true")
    ar = sub.add_parser("albums-repair"); srv(ar)
    ar.add_argument("--log", required=True)
    ar.add_argument("--root", action="append", default=[], help="NAME=PATH as immich-go names the source")
    tv = sub.add_parser("tags-verify"); srv(tv)
    tv.add_argument("--log", required=True)
    tv.add_argument("--root", action="append", default=[])
    gs = sub.add_parser("guard-snapshot"); srv(gs)
    gs.add_argument("--out", required=True)
    gs.add_argument("--tag", default="source/own")
    gr = sub.add_parser("guard-restore"); srv(gr)
    gr.add_argument("--snapshot", required=True)
    j = sub.add_parser("jobs-wait"); srv(j)
    j.add_argument("--timeout", type=int, default=300)
    b = sub.add_parser("bootstrap"); srv(b, key=False)
    b.add_argument("--email", required=True)
    b.add_argument("--password", required=True)
    b.add_argument("--save", default="")
    g = sub.add_parser("gen-testset")
    g.add_argument("out")
    g.add_argument("--video-b64", default="")
    c = sub.add_parser("check"); srv(c)
    c.add_argument("--phase", required=True)
    c.add_argument("--report", default="")
    c.add_argument("--results", default="")
    a = p.parse_args()
    fn = {"report": cmd_report, "fill": cmd_fill, "undo": cmd_undo, "summarize": cmd_summarize,
          "jobs-wait": cmd_jobs_wait, "bootstrap": cmd_bootstrap, "gen-testset": cmd_gen_testset,
          "check": cmd_check, "albums-repair": cmd_albums_repair,
          "guard-snapshot": cmd_guard_snapshot, "tags-verify": cmd_tags_verify, "guard-restore": cmd_guard_restore}[a.cmd]
    try:
        return fn(a)
    except RuntimeError as e:
        log(f"ERROR: {e}")
        return 5


if __name__ == "__main__":
    sys.exit(main())
PYEOF
  chmod 0750 "$HELPER"
}

helper() { write_helper && python3 -I "$HELPER" "$@"; }

ig_summary() {   # ig_summary LOGFILE [--show-local-dups]  -> counters; rc 4 on errors
  helper summarize "$@"
}

repair_albums() {   # immich-go 0.32.0: one duplicate file makes Immich reject the whole album
  grep -q "failed to create album" "$LAST_IG_LOG" 2>/dev/null || return 0
  warn "immich-go could not create some folder albums (0.32.0 bug: a duplicate file in the folder) - repairing..."
  local r args=()
  for r in "${SRC_ROOTS[@]}"; do args+=(--root "$(basename "$r")=$r"); done
  helper albums-repair --server "$IMMICH_URL" --key "$IMMICH_API_KEY" --log "$LAST_IG_LOG" "${args[@]}"
}

verify_tags() {   # re-apply tags lost to Immich's metadata extraction race
  local r args=()
  for r in "${SRC_ROOTS[@]}"; do args+=(--root "$(basename "$r")=$r"); done
  log "Waiting for Immich to finish processing, then checking every tag immich-go set..."
  helper tags-verify --server "$IMMICH_URL" --key "$IMMICH_API_KEY" --log "$LAST_IG_LOG" "${args[@]}"
}

wait_immich_jobs() {
  helper jobs-wait --server "$IMMICH_URL" --key "$IMMICH_API_KEY" --timeout "${1:-1800}" \
    || warn "Immich is still processing after ${1:-1800}s - continuing."
}

GUARD_FILE=""
guard_snapshot() {   # remember own tags/albums before Takeout can replace same-name files
  mkdir -p "$REPORT_DIR"
  GUARD_FILE="$REPORT_DIR/guard-$(date +%Y%m%d-%H%M%S).json"
  helper guard-snapshot --server "$IMMICH_URL" --key "$IMMICH_API_KEY" --tag "$OWN_TAG" --out "$GUARD_FILE"
}

guard_restore() {
  [[ -f "$GUARD_FILE" ]] || return 0
  helper guard-restore --server "$IMMICH_URL" --key "$IMMICH_API_KEY" --snapshot "$GUARD_FILE"
}

# ------------------------------------------------------------
# Step 1: own folders (read-only sources, immich-go from-folder)
# ------------------------------------------------------------
MOUNTED_SRC=()      # mount points created by mount_sources (unmounted by umount_sources)
SRC_ROOTS=()        # read-only paths handed to immich-go

own_sources_list() { tr '|' '\n' <<< "$OWN_SOURCES" | sed '/^$/d'; }

smb_parts() {   # smb_parts smb://host/share/sub -> "host share sub"
  local rest="${1#smb://}" host share sub
  host="${rest%%/*}"; rest="${rest#*/}"
  share="${rest%%/*}"; sub=""
  [[ "$rest" == */* ]] && sub="${rest#*/}"
  echo "$host" "$share" "$sub"
}

smb_cred_file() { echo "$IMMICH_DIR/smb/${1}_${2}.cred"; }

mount_sources() {   # mounts every source read-only; fills SRC_ROOTS
  SRC_ROOTS=(); MOUNTED_SRC=()
  local item n=0 host share sub cred mp base root
  mkdir -p "$SRC_MOUNT_BASE"
  while IFS= read -r item; do
    n=$((n + 1))
    if [[ "$item" == smb://* ]]; then
      read -r host share sub <<< "$(smb_parts "$item")"
      cred="$(smb_cred_file "$host" "$share")"
      [[ -f "$cred" ]] || { err "No credentials for //$host/$share - re-add it in menu 8."; umount_sources; return 1; }
      mp="$SRC_MOUNT_BASE/smb-$n"
      mkdir -p "$mp"
      if ! mount -t cifs "//$host/$share" "$mp" \
           -o "ro,credentials=$cred,vers=$SMB_VERS,iocharset=utf8,noperm,uid=0,gid=0,file_mode=0444,dir_mode=0555"; then
        err "SMB mount of //$host/$share failed (check host, share, credentials, SMB version $SMB_VERS)."
        umount_sources; return 1
      fi
      MOUNTED_SRC+=("$mp")
      root="$mp${sub:+/$sub}"
      [[ -d "$root" ]] || { err "Folder '$sub' not found on //$host/$share"; umount_sources; return 1; }
      # bind once more so the folder name immich-go sees is the source folder's own name
      base="$(basename "${sub:-$share}")"
    else
      [[ -d "$item" ]] || { err "Source folder not found: $item"; umount_sources; return 1; }
      root="$item"; base="$(basename "$item")"
    fi
    mp="$SRC_MOUNT_BASE/$n/$base"
    mkdir -p "$mp"
    if ! mount --bind "$root" "$mp" || ! mount -o remount,bind,ro "$mp"; then
      err "Read-only bind mount of $root failed."; umount "$mp" 2>/dev/null; umount_sources; return 1
    fi
    MOUNTED_SRC+=("$mp")
    if touch "$mp/.immich-migrate-write-test" 2>/dev/null; then
      rm -f "$mp/.immich-migrate-write-test"
      err "$mp is writable - refusing to continue."; umount_sources; return 1
    fi
    SRC_ROOTS+=("$mp")
    log "Source (read-only): $item -> $mp"
  done < <(own_sources_list)
  ((${#SRC_ROOTS[@]})) || { err "No own-folder sources configured (menu 8)."; return 1; }
}

umount_sources() {
  local i
  for (( i=${#MOUNTED_SRC[@]}-1; i>=0; i-- )); do
    umount "${MOUNTED_SRC[$i]}" 2>/dev/null || umount -l "${MOUNTED_SRC[$i]}" 2>/dev/null
  done
  MOUNTED_SRC=()
  find "$SRC_MOUNT_BASE" -mindepth 1 -depth -type d -empty -delete 2>/dev/null
  return 0
}

menu_own_sources() {
  while true; do
    echo
    echo "--- Step 1: your own folders (uploaded BEFORE Takeout) ---"
    local i=0 s
    while IFS= read -r s; do i=$((i + 1)); echo "  [$i] $s"; done < <(own_sources_list)
    (( i == 0 )) && echo "  (no sources yet)"
    cat <<EOF
  Options: folder-as-tags=${OWN_FOLDER_AS_TAGS}  folder-as-album=${OWN_FOLDER_AS_ALBUM}  date-from-name=${OWN_DATE_FROM_NAME}  smb=${SMB_VERS}
  1) Add a local folder (on this machine, e.g. a USB drive or NFS mount)
  2) Add a Windows/SMB share (e.g. //PC-NAME/Pictures or //PC/Users/Matt/Pictures)
  3) Remove a source
  4) Folder names as tags  (Pets/Dogs/Rex.jpg -> tag "Pets/Dogs")
  5) Folder names as albums (NONE / FOLDER = last folder name / PATH = full path)
  6) Guess the date from the file name when the file has none
  7) SMB protocol version
  0) Back
Every source is mounted READ-ONLY for the upload; nothing in it is changed.
EOF
    local c p host share sub user pass dom cred n
    read -rp "Choice: " c
    case "$c" in
      1) ask p "Local folder path" ""
         p="${p%/}"; [[ -d "$p" ]] || { err "Not a folder: $p"; continue; }
         OWN_SOURCES="${OWN_SOURCES:+$OWN_SOURCES|}$(readlink -f "$p")"; save_state ;;
      2) ask p "Share path (//host/share[/sub/folder])" ""
         p="${p//\\//}"; p="${p#//}"; p="${p%/}"
         [[ "$p" == */* ]] || { err "Use //host/share[/folder]"; continue; }
         read -r host share sub <<< "$(smb_parts "smb://$p")"
         ask user "Windows user name" "$REAL_USER"
         ask_secret pass "Password for $user"
         ask dom "Domain / workgroup (blank if none)" ""
         mkdir -p "$IMMICH_DIR/smb"; chmod 700 "$IMMICH_DIR/smb"
         cred="$(smb_cred_file "$host" "$share")"
         ( umask 077; { echo "username=$user"; echo "password=$pass"; [[ -n "$dom" ]] && echo "domain=$dom"; } > "$cred" )
         OWN_SOURCES="${OWN_SOURCES:+$OWN_SOURCES|}smb://$p"; save_state
         log "Added smb://$p (credentials in $cred)"
         if confirm "Test the read-only mount now?" y; then
           local _keep="$OWN_SOURCES"; OWN_SOURCES="smb://$p"
           if mount_sources; then
             log "Mounted OK: $(find "${SRC_ROOTS[0]}" -type f 2>/dev/null | head -2000 | wc -l) file(s) seen (first 2000 counted)."
           fi
           umount_sources; OWN_SOURCES="$_keep"
         fi ;;
      3) ask n "Number to remove" ""
         [[ "$n" =~ ^[0-9]+$ ]] || continue
         OWN_SOURCES="$(own_sources_list | sed "${n}d" | paste -sd'|')"; save_state ;;
      4) confirm "Use folder names as tags?" "${OWN_FOLDER_AS_TAGS:0:1}" && OWN_FOLDER_AS_TAGS=yes || OWN_FOLDER_AS_TAGS=no; save_state ;;
      5) ask p "NONE / FOLDER / PATH" "$OWN_FOLDER_AS_ALBUM"; p="${p^^}"
         [[ "$p" =~ ^(NONE|FOLDER|PATH)$ ]] && { OWN_FOLDER_AS_ALBUM="$p"; save_state; } || err "Invalid value" ;;
      6) confirm "Guess dates from file names?" "${OWN_DATE_FROM_NAME:0:1}" && OWN_DATE_FROM_NAME=yes || OWN_DATE_FROM_NAME=no; save_state ;;
      7) ask SMB_VERS "SMB version (3.1.1 / 3.0 / 2.1)" "$SMB_VERS"; save_state ;;
      0|"") return 0 ;;
    esac
  done
}

own_upload_run() {   # own_upload_run dry|live ROOT...   (sets LAST_IG_LOG)
  local mode="$1"; shift
  local args=(upload from-folder --server="$IMMICH_URL" --api-key="$IMMICH_API_KEY"
              --recursive --on-errors=continue --tag="$OWN_TAG" --session-tag
              --folder-as-album="$OWN_FOLDER_AS_ALBUM")
  [[ "$OWN_FOLDER_AS_TAGS" == "yes" ]] && args+=(--folder-as-tags)
  [[ "$OWN_DATE_FROM_NAME" == "yes" ]] && args+=(--date-from-name=true) || args+=(--date-from-name=false)
  [[ -n "$IMPORT_CONCURRENCY" ]] && args+=(--concurrent-tasks="$IMPORT_CONCURRENCY")
  [[ "$mode" == "dry" ]] && args+=(--dry-run)
  [[ -t 1 && "${NO_UI:-0}" != "1" ]] || args+=(--no-ui)
  mkdir -p "$IMMICH_DIR/logs"
  LAST_IG_LOG="$IMMICH_DIR/logs/immich-go-own-$( [[ $mode == dry ]] && echo dryrun- )$(date +%Y%m%d-%H%M%S).log"
  args+=(--log-file="$LAST_IG_LOG")
  log "immich-go from-folder ($( [[ $mode == dry ]] && echo DRY RUN || echo LIVE UPLOAD )); log: $LAST_IG_LOG"
  immich-go "${args[@]}" "$@" > >(tee -a "$LAST_IG_LOG.console" >/dev/null) 2>&1
}

own_upload() {
  need immich-go python3 jq || return 1
  check_api_key || { err "No valid Immich API key stored - menu option 6."; return 1; }
  guard_immich_go || return 1
  [[ -n "$OWN_SOURCES" ]] || { err "No own-folder sources yet - menu option 8."; return 1; }
  disk_check >/dev/null || warn "Low disk space: $(disk_check | tr '\n' ' ')"
  mount_sources || return 1
  trap umount_sources RETURN
  cat <<EOF

Uploading from (read-only): ${SRC_ROOTS[*]}
  tags: ${OWN_TAG}$( [[ $OWN_FOLDER_AS_TAGS == yes ]] && echo " + folder names" ) + session tag
  albums: ${OWN_FOLDER_AS_ALBUM}   date from name: ${OWN_DATE_FROM_NAME}
Step 1 of 2: dry run (nothing is uploaded)...
EOF
  own_upload_run dry "${SRC_ROOTS[@]}"; local rc=$?
  echo; echo "Dry-run summary:"; ig_summary "$LAST_IG_LOG" --show-local-dups
  if grep -q "discarded local duplicate" "$LAST_IG_LOG"; then
    echo "  Note: for files that exist twice in your folders under different names,"
    echo "  immich-go keeps whichever it reads first. Rename or remove the copy you"
    echo "  do not want on the source side before uploading if the name matters."
  fi
  ((rc != 0)) && { err "immich-go dry run exited with $rc - see $LAST_IG_LOG"; return $rc; }
  echo
  confirm "Upload for real now?" n || { log "Real upload not started."; return 0; }
  own_upload_run live "${SRC_ROOTS[@]}"; rc=$?
  echo; echo "Upload summary:"; ig_summary "$LAST_IG_LOG"; local src=$?
  if ((rc != 0)); then err "immich-go exited with $rc - see $LAST_IG_LOG (safe to re-run; duplicates are skipped)"; return $rc; fi
  repair_albums
  verify_tags || warn "Some tags could not be verified - see above."
  ((src == 4)) && warn "Some files failed - see $LAST_IG_LOG. Re-running uploads only what is missing."
  OWN_UPLOADED_AT="$(_ts)"; save_state
  log "Own-folder upload finished. Next: Takeout (menu 10-13)."
}

# ------------------------------------------------------------
# Step 2: Google Takeout
# ------------------------------------------------------------
menu_takeout_source() {
  need rclone || return 1
  cat <<EOF

Google Takeout cannot be triggered by a script (no API since Google's
March 2025 Photos API lockdown). Create it yourself at takeout.google.com:
  - Deselect all -> select only "Google Photos"
  - Destination: "Add to OneDrive"  (lets this script pull it automatically)
                 or "Send download link via email" (download yourself and
                 copy the files into: ${STAGING_DIR})
  - Frequency: Export once.  File type: .zip.  Size: 50 GB.
Google delivers the parts into OneDrive under:
  ${TAKEOUT_PATH}

Remotes available: $(rclone listremotes 2>/dev/null | tr '\n' ' ')
EOF
  ask TAKEOUT_REMOTE "rclone remote holding the Takeout (blank = local staging only)" "${TAKEOUT_REMOTE:-$BACKEND_REMOTE}"
  if [[ -n "$TAKEOUT_REMOTE" ]]; then
    if ! remote_exists "$TAKEOUT_REMOTE"; then
      if confirm "Remote '$TAKEOUT_REMOTE' does not exist. Create it as a OneDrive remote now?" y; then
        configure_onedrive_remote "$TAKEOUT_REMOTE" || return 1
      else
        return 1
      fi
    fi
    ask TAKEOUT_PATH "Folder holding the takeout-*.zip parts" "$TAKEOUT_PATH"
  fi
  ask STAGING_DIR "Local staging folder" "$STAGING_DIR"
  mkdir -p "$STAGING_DIR"
  save_state
  [[ -n "$TAKEOUT_REMOTE" ]] && rclone lsl "${TAKEOUT_REMOTE}:${TAKEOUT_PATH}" --include "takeout-*" 2>/dev/null | sed 's/^/    /'
}

fetch_takeout() {
  need rclone jq || return 1
  [[ -z "$TAKEOUT_REMOTE" ]] && { err "No Takeout remote set (menu option 10), or copy files to $STAGING_DIR manually."; return 1; }
  local src="${TAKEOUT_REMOTE}:${TAKEOUT_PATH}" need_bytes avail logf
  mkdir -p "$STAGING_DIR" "$IMMICH_DIR/logs"
  log "Sizing $src ..."
  need_bytes="$(rclone size "$src" --include "takeout-*" --json 2>/dev/null | jq -r '.bytes // 0')"
  [[ -z "$need_bytes" || "$need_bytes" == "0" ]] && { err "No takeout-* files found in $src"; return 1; }
  avail="$(df -B1 --output=avail "$STAGING_DIR" | tail -1 | tr -d ' ')"
  log "Takeout size $(human "$need_bytes"); free in $STAGING_DIR: $(human "$avail")"
  if (( avail < need_bytes + 5*1024*1024*1024 )); then
    err "Not enough free space in $STAGING_DIR (need archive size + 5 GiB headroom)."
    warn "Note: in local modes Immich will ALSO need about this much space for the imported library."
    return 1
  fi
  logf="$IMMICH_DIR/logs/takeout-fetch-$(date +%Y%m%d-%H%M%S).log"
  log "Copying Takeout to $STAGING_DIR (log: $logf). Safe to re-run; finished files are skipped."
  rclone copy "$src" "$STAGING_DIR" --include "takeout-*" \
    --transfers 4 --checkers 8 --progress --stats-one-line \
    --log-file "$logf" --log-level INFO \
    || { err "rclone copy reported errors - re-run to resume, see $logf"; return 1; }
  log "Takeout copy complete."
}

list_takeout_archives() {
  find "$STAGING_DIR" -maxdepth 1 -type f \( -name 'takeout-*.zip' -o -name 'takeout-*.tgz' \) | sort
}

verify_takeout() {
  need unzip || return 1
  local files f bad=0 tgz=0
  mapfile -t files < <(list_takeout_archives)
  ((${#files[@]})) || { err "No takeout-*.zip / .tgz in $STAGING_DIR"; return 1; }
  log "Found ${#files[@]} archive part(s) in $STAGING_DIR"

  # Gap check per export: takeout-<stamp>-NNN.zip (newer exports may add -N- before NNN)
  local prefixes p nums expected n
  prefixes="$(printf '%s\n' "${files[@]##*/}" | sed -E 's/-[0-9]+\.(zip|tgz)$//' | sort -u)"
  if (( $(echo "$prefixes" | wc -l) > 1 )); then
    warn "Archives from MORE THAN ONE export are present - immich-go must get exactly one export:"
    echo "$prefixes" | sed 's/^/    /'
    bad=1
  fi
  while read -r p; do
    [[ -z "$p" ]] && continue
    nums="$(printf '%s\n' "${files[@]##*/}" | grep -F "$p-" | sed -E 's/.*-([0-9]+)\.(zip|tgz)$/\1/' | sed 's/^0*//' | sort -n)"
    n="$(echo "$nums" | tail -1)"
    expected="$(seq 1 "$n")"
    if [[ "$nums" != "$expected" ]]; then
      warn "Export $p is missing part(s): $(grep -vxFf <(echo "$nums") <<< "$expected" | tr '\n' ' ')"
      bad=1
    fi
  done <<< "$prefixes"

  for f in "${files[@]}"; do
    case "$f" in
      *.zip)
        printf '  testing %-60s ' "${f##*/}"
        if unzip -tqq "$f" >/dev/null 2>&1; then echo OK; else echo CORRUPT; bad=1; _tolog "[ERROR] corrupt: $f"; fi ;;
      *.tgz)
        tgz=1
        printf '  testing %-60s ' "${f##*/}"
        if tar -tzf "$f" >/dev/null 2>&1; then echo OK; else echo CORRUPT; bad=1; fi ;;
    esac
  done
  ((tgz)) && warn ".tgz parts must be extracted before import - the import step offers to do that."
  if ((bad)); then err "Takeout verification found problems (see above)."; return 1; fi
  log "Takeout archives verified."
}

extract_tgz_parts() {
  local dest="$STAGING_DIR/extracted" f
  mkdir -p "$dest"
  for f in "$STAGING_DIR"/takeout-*.tgz; do
    [[ -f "$f" ]] || continue
    log "Extracting ${f##*/} ..."
    tar -xzf "$f" -C "$dest" || { err "Extract failed: $f"; return 1; }
  done
  echo "$dest"
}

TAKEOUT_SRC=()
takeout_sources() {   # fills TAKEOUT_SRC (zips, or the extracted folder for .tgz)
  local zips tgzs
  TAKEOUT_SRC=()
  mapfile -t zips < <(find "$STAGING_DIR" -maxdepth 1 -type f -name 'takeout-*.zip' | sort)
  mapfile -t tgzs < <(find "$STAGING_DIR" -maxdepth 1 -type f -name 'takeout-*.tgz' | sort)
  if ((${#zips[@]})); then
    TAKEOUT_SRC=("${zips[@]}")
  elif ((${#tgzs[@]})); then
    if [[ -d "$STAGING_DIR/extracted/Takeout" ]] || confirm "Extract ${#tgzs[@]} .tgz part(s) into $STAGING_DIR/extracted first?" y; then
      [[ -d "$STAGING_DIR/extracted/Takeout" ]] || extract_tgz_parts >/dev/null || return 1
      TAKEOUT_SRC=("$STAGING_DIR/extracted")
    else
      return 1
    fi
  else
    err "No Takeout archives in $STAGING_DIR"; return 1
  fi
}

own_upload_done() {   # state, or the source/own tag already on the server
  [[ -n "$OWN_UPLOADED_AT" ]] && return 0
  curl -fs -H "x-api-key: ${IMMICH_API_KEY}" "${IMMICH_URL}/api/tags" 2>/dev/null \
    | jq -e --arg t "$OWN_TAG" 'any(.[]; .value == $t)' >/dev/null 2>&1
}

takeout_order_check() {
  own_upload_done && return 0
  [[ "$TAKEOUT_ORDER_ACK" == "yes" ]] && return 0
  cat >&2 <<EOF

!!!  ORDER WARNING  !!!
No own-folder upload has been recorded (menu 9). Immich keeps the FIRST
upload's file name for byte-identical files, so if Takeout goes in first,
your renamed copies of those photos are skipped as duplicates and keep
Google's names (IMG_1234.jpg) instead of yours.
If you have no own folders, or want this order on purpose, type TAKEOUT.
EOF
  [[ "${ASSUME_TAKEOUT_FIRST:-no}" == "yes" ]] && { TAKEOUT_ORDER_ACK="yes"; save_state; return 0; }
  [[ -t 0 ]] || { err "Not interactive: refusing Takeout before own folders (set ASSUME_TAKEOUT_FIRST=yes)."; return 1; }
  local x; read -rp "Type TAKEOUT to continue anyway: " x
  [[ "$x" == "TAKEOUT" ]] || { log "Takeout import not started - do menu 8/9 first."; return 1; }
  TAKEOUT_ORDER_ACK="yes"; save_state
}

takeout_import_run() {   # takeout_import_run dry|live SRC...   (sets LAST_IG_LOG)
  local mode="$1"; shift
  local args=(upload from-google-photos
        --server="$IMMICH_URL" --api-key="$IMMICH_API_KEY"
        --sync-albums --on-errors=continue)
  [[ "$IMPORT_INCLUDE_UNMATCHED" == "yes" ]] && args+=(--include-unmatched)
  [[ "$IMPORT_INCLUDE_TRASHED" == "yes" ]] && args+=(--include-trashed)
  [[ -n "$IMPORT_CONCURRENCY" ]] && args+=(--concurrent-tasks="$IMPORT_CONCURRENCY")
  [[ "$mode" == "dry" ]] && args+=(--dry-run)
  [[ -t 1 && "${NO_UI:-0}" != "1" ]] || args+=(--no-ui)
  mkdir -p "$IMMICH_DIR/logs"
  LAST_IG_LOG="$IMMICH_DIR/logs/immich-go-$( [[ $mode == dry ]] && echo dryrun- )$(date +%Y%m%d-%H%M%S).log"
  args+=(--log-file="$LAST_IG_LOG")
  log "immich-go from-google-photos ($( [[ $mode == dry ]] && echo DRY RUN || echo LIVE IMPORT )) on $# source(s); log: $LAST_IG_LOG"
  immich-go "${args[@]}" "$@" > >(tee -a "$LAST_IG_LOG.console" >/dev/null) 2>&1
}

import_takeout() {
  need immich-go jq python3 || return 1
  check_api_key || { err "No valid Immich API key stored - menu option 6."; return 1; }
  guard_immich_go || return 1
  takeout_order_check || return 1
  takeout_sources || return 1
  disk_check >/dev/null || warn "Low disk space: $(disk_check | tr '\n' ' ')"
  # immich-go compares names + capture dates with what is already on the server, so
  # Immich must have finished reading the own-folder files first
  log "Waiting until Immich has finished processing earlier uploads..."
  wait_immich_jobs

  if [[ -t 0 ]]; then
    confirm "Import photos that have no JSON sidecar (--include-unmatched)?" "${IMPORT_INCLUDE_UNMATCHED:0:1}" \
      && IMPORT_INCLUDE_UNMATCHED="yes" || IMPORT_INCLUDE_UNMATCHED="no"
    confirm "Import items that were in the Google Photos trash?" "${IMPORT_INCLUDE_TRASHED:0:1}" \
      && IMPORT_INCLUDE_TRASHED="yes" || IMPORT_INCLUDE_TRASHED="no"
    ask IMPORT_CONCURRENCY "Concurrent uploads (blank = CPU cores)" "$IMPORT_CONCURRENCY"
    save_state
  fi

  if [[ "$STORAGE_MODE" == "cloud-mount" ]]; then
    warn "cloud-mount mode: uploads land in the VFS cache ($VFS_CACHE_DIR) first and drain to the cloud"
    warn "in the background. Make sure that disk has room for the whole library or the import will stall."
  fi

  local rc
  if confirm "Dry run first (recommended - nothing is uploaded)?" y; then
    takeout_import_run dry "${TAKEOUT_SRC[@]}"; rc=$?
    echo; echo "Dry-run summary:"; ig_summary "$LAST_IG_LOG"
    ((rc != 0)) && { err "immich-go dry run exited with $rc - see $LAST_IG_LOG"; return $rc; }
    if grep -q " server asset upgraded file=" "$LAST_IG_LOG"; then
      echo
      echo "  The files listed under LARGER have the same name and date as one of your"
      echo "  own files. immich-go will upload Google's bigger copy and delete yours"
      echo "  (same name, so the name is kept). Your tags and albums on those files are"
      echo "  recorded now and re-applied to Google's copy right after the import."
      echo "  Anything else you changed on them inside Immich (favourite, edited date)"
      echo "  is not carried over."
    fi
    confirm "Dry run done. Run the LIVE import now?" n || return 0
  fi
  guard_snapshot || { err "Could not record your tags/albums - import not started."; return 1; }
  takeout_import_run live "${TAKEOUT_SRC[@]}"; rc=$?
  echo; echo "Import summary:"; ig_summary "$LAST_IG_LOG"
  guard_restore
  ((rc != 0)) && { err "immich-go exited with $rc - see $LAST_IG_LOG (safe to re-run; duplicates are skipped)"; return $rc; }
  log "Import finished. Next: step 3 report (menu 14) for exact duplicates of your files."
}

# ------------------------------------------------------------
# Step 3: report + fill empty fields (+ undo)
# ------------------------------------------------------------
REPORT_DIR="$IMMICH_DIR/reports"
latest_report() { ls -t "$REPORT_DIR"/metadata-report-*.csv 2>/dev/null | head -1; }
latest_undo()   { ls -t "$REPORT_DIR"/fill-undo-*.csv 2>/dev/null | head -1; }

run_report() {   # run_report [--all]
  need python3 exiftool || return 1
  check_api_key || { err "No valid Immich API key stored - menu option 6."; return 1; }
  takeout_sources || return 1
  mkdir -p "$REPORT_DIR"
  local out; out="$REPORT_DIR/metadata-report-$(date +%Y%m%d-%H%M%S).csv"
  log "Reading Takeout JSON and comparing with Immich (read-only)..."
  IMMICH_API_KEY="$IMMICH_API_KEY" helper report --server "$IMMICH_URL" --out "$out" --tag "$OWN_TAG" "$@" "${TAKEOUT_SRC[@]}" || return 1
  LAST_REPORT="$out"
}

run_fill() {   # run_fill [REPORT] - preview, confirm, apply; undo CSV written first
  need python3 || return 1
  check_api_key || { err "No valid Immich API key stored - menu option 6."; return 1; }
  local rep="${1:-$(latest_report)}" fields="date,gps,description" guessed=() undo
  [[ -f "$rep" ]] || { err "No report yet - run the report (menu 14) first."; return 1; }
  if [[ -t 0 ]]; then
    ask fields "Fields to fill (date,gps,description)" "$fields"
    confirm "Also fill GUESS rows (date came from the file name / was set by hand)?" n && guessed=(--include-guessed)
  fi
  echo; echo "Planned changes from $(basename "$rep") (only empty or fallback values):"
  IMMICH_API_KEY="$IMMICH_API_KEY" helper fill --server "$IMMICH_URL" --report "$rep" --undo /dev/null \
    --fields "$fields" "${guessed[@]}" || return 1
  echo
  confirm "Write these values to Immich now? (an undo file is kept)" n || { log "Fill not applied."; return 0; }
  undo="$REPORT_DIR/fill-undo-$(date +%Y%m%d-%H%M%S).csv"
  IMMICH_API_KEY="$IMMICH_API_KEY" helper fill --server "$IMMICH_URL" --report "$rep" --undo "$undo" \
    --fields "$fields" "${guessed[@]}" --apply || return 1
  log "Fill applied. Undo with: $(basename "$0") undo $undo"
}

run_undo() {
  need python3 || return 1
  check_api_key || { err "No valid Immich API key stored - menu option 6."; return 1; }
  local u="${1:-$(latest_undo)}"
  [[ -f "$u" ]] || { err "No undo file found in $REPORT_DIR"; return 1; }
  echo "Undo file: $u ($(($(wc -l < "$u") - 1)) change(s))"
  confirm "Revert these changes in Immich?" n || return 0
  IMMICH_API_KEY="$IMMICH_API_KEY" helper undo --server "$IMMICH_URL" --undo "$u"
}

menu_report() {
  cat <<EOF

--- Step 3: report (read-only) ---
Lists your own-folder files (tag ${OWN_TAG}) that are exact copies of
Takeout items, and the date / GPS / description that the Takeout JSON has
but the file and Immich do not. Nothing in Immich is changed.
  1) Your own-folder uploads only (recommended)
  2) Every exact duplicate in Immich
EOF
  local c; read -rp "Choice [1]: " c
  case "${c:-1}" in
    1) run_report ;;
    2) run_report --all ;;
  esac
  [[ -n "${LAST_REPORT:-}" ]] && log "CSV: $LAST_REPORT  (open in a spreadsheet; FILL rows are what menu 15 would write)"
}

# ------------------------------------------------------------
# Selftest: throwaway Immich on its own port + folders
# ------------------------------------------------------------
SELFTEST_MP4_B64="AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAOMbW9vdgAAAGxtdmhkAAAAAN0HfXDdB31wAAAD6AAAA+gAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAArZ0cmFrAAAAXHRraGQAAAAD3Qd9cN0HfXAAAAABAAAAAAAAA+gAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAEAAAABAAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAIAAABAAAAAAIubWRpYQAAACBtZGhkAAAAAN0HfXDdB31wAAAoAAAAKABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAAB2W1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAZlzdGJsAAAAwXN0c2QAAAAAAAAAAQAAALFhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAEAAQABIAAAASAAAAAAAAAABFUxhdmM2MC4zMS4xMDIgbGlieDI2NAAAAAAAAAAAAAAAGP//AAAAN2F2Y0MBZAAK/+EAGmdkAAqscgREJsBEAAADAAQAAAMAUDxIlhGAAQAGaOhDssiw/fj4AAAAABBwYXNwAAAAAQAAAAEAAAAUYnRydAAAAAAAABqQAAAakAAAABhzdHRzAAAAAAAAAAEAAAAKAAAEAAAAABRzdHNzAAAAAAAAAAEAAAABAAAAOGN0dHMAAAAAAAAABQAAAAEAAAgAAAAAAQAAKAAAAAABAAAQAAAAAAMAAAAAAAAABAAABAAAAAAcc3RzYwAAAAAAAAABAAAAAQAAAAoAAAABAAAAPHN0c3oAAAAAAAAAAAAAAAoAAALmAAAADAAAAAwAAAAMAAAADAAAAAwAAAAMAAAADAAAAAwAAAAMAAAAFHN0Y28AAAAAAAAAAQAAA7wAAABidWR0YQAAAFptZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAAC1pbHN0AAAAJal0b28AAAAdZGF0YQAAAAEAAAAATGF2ZjYwLjE2LjEwMQAAAAhmcmVlAAADWm1kYXQAAAK9BgX//7ncRem95tlIt5Ys2CDZI+7veDI2NCAtIGNvcmUgMTY0IHIzMTA4IDMxZTE5ZjkgLSBILjI2NC9NUEVHLTQgQVZDIGNvZGVjIC0gQ29weWxlZnQgMjAwMy0yMDIzIC0gaHR0cDovL3d3dy52aWRlb2xhbi5vcmcveDI2NC5odG1sIC0gb3B0aW9uczogY2FiYWM9MSByZWY9MTYgZGVibG9jaz0xOjA6MCBhbmFseXNlPTB4MzoweDEzMyBtZT11bWggc3VibWU9MTAgcHN5PTEgcHN5X3JkPTEuMDA6MC4wMCBtaXhlZF9yZWY9MSBtZV9yYW5nZT0yNCBjaHJvbWFfbWU9MSB0cmVsbGlzPTIgOHg4ZGN0PTEgY3FtPTAgZGVhZHpvbmU9MjEsMTEgZmFzdF9wc2tpcD0xIGNocm9tYV9xcF9vZmZzZXQ9LTIgdGhyZWFkcz0yIGxvb2thaGVhZF90aHJlYWRzPTEgc2xpY2VkX3RocmVhZHM9MCBucj0wIGRlY2ltYXRlPTEgaW50ZXJsYWNlZD0wIGJsdXJheV9jb21wYXQ9MCBzdGl0Y2hhYmxlPTEgY29uc3RyYWluZWRfaW50cmE9MCBiZnJhbWVzPTggYl9weXJhbWlkPTIgYl9hZGFwdD0yIGJfYmlhcz0wIGRpcmVjdD0zIHdlaWdodGI9MSBvcGVuX2dvcD0wIHdlaWdodHA9MiBrZXlpbnQ9MjUwIGtleWludF9taW49MTAgc2NlbmVjdXQ9NDAgaW50cmFfcmVmcmVzaD0wIHJjX2xvb2thaGVhZD02MCByYz1jcmYgbWJ0cmVlPTEgY3JmPTQwLjAgcWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3JhdGlvPTEuNDAgYXE9MToxLjAwAIAAAAAhZYiBAB///iRHwKMoaXaGyocYHVdHJHqNQqpppNfzIpmBAAAACEGaCS2K/wLGAAAACEGeEIcS/zghAAAACAGeGCaK/0ZAAAAACAGeGEaK/0ZBAAAACAGeGGaK/0ZBAAAACAGeGK1K/0ZBAAAACAGeGM1K/0ZBAAAACAGeGO1K/0ZAAAAACAGeGQ1K/0ZA"
ST_RESULTS=""

st_line() {   # st_line PASS|FAIL|INFO "label"
  echo "  [$1] $2" | tee -a "$ST_RESULTS"
}

st_compose() { docker compose -p "$SELFTEST_PROJECT" --project-directory "$SELFTEST_DIR/stack" "$@"; }

selftest_teardown() {   # selftest_teardown [force]
  if [[ -d "$SELFTEST_DIR/stack" ]]; then
    st_compose down -v --remove-orphans >/dev/null 2>&1
  fi
  if [[ "$1" == "force" || "${SELFTEST_KEEP:-no}" != "yes" ]]; then
    rm -rf "$SELFTEST_DIR"
    log "Selftest stack and data removed ($SELFTEST_DIR)."
  fi
}

selftest() {   # selftest [vX.Y.Z]  - default: the pin; another release = try it before upgrading
  local IMMICH_VERSION_PIN="${1:-$IMMICH_VERSION_PIN}"
  [[ "$IMMICH_VERSION_PIN" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { err "Use an exact release, e.g. v3.4.3"; return 1; }
  need docker immich-go python3 exiftool jq || return 1
  python3 -c 'import PIL' 2>/dev/null || apt_ensure python3-pil || return 1
  if grep -qE "[:.]${SELFTEST_PORT}\$" <<< "$(ss -ltn 2>/dev/null | awk '{print $4}')"; then
    err "Port $SELFTEST_PORT is in use - set SELFTEST_PORT=..."; return 1
  fi
  [[ -e "$SELFTEST_DIR" ]] && selftest_teardown force
  mkdir -p "$SELFTEST_DIR/stack" "$SELFTEST_DIR/logs"
  ST_RESULTS="$SELFTEST_DIR/results.txt"; : > "$ST_RESULTS"
  log "=== Selftest: throwaway Immich ${IMMICH_VERSION_PIN} on port ${SELFTEST_PORT}, data in ${SELFTEST_DIR} ==="
  log "Your real Immich, state file and sources are not touched."

  curl -fsSL -o "$SELFTEST_DIR/stack/docker-compose.yml" "$(release_url docker-compose.yml)" \
    && curl -fsSL -o "$SELFTEST_DIR/stack/.env" "$(release_url example.env)" \
    || { err "Could not download Immich ${IMMICH_VERSION_PIN} compose files"; return 1; }
  sed -i -E "s/container_name: immich_/container_name: ${SELFTEST_PROJECT//-/_}_/; s|'2283:2283'|'127.0.0.1:${SELFTEST_PORT}:2283'|" \
    "$SELFTEST_DIR/stack/docker-compose.yml"
  set_env_kv "$SELFTEST_DIR/stack/.env" UPLOAD_LOCATION "$SELFTEST_DIR/library"
  set_env_kv "$SELFTEST_DIR/stack/.env" DB_DATA_LOCATION "$SELFTEST_DIR/postgres"
  set_env_kv "$SELFTEST_DIR/stack/.env" IMMICH_VERSION "$IMMICH_VERSION_PIN"
  set_env_kv "$SELFTEST_DIR/stack/.env" DB_PASSWORD "$(openssl rand -hex 16)"
  set_env_kv "$SELFTEST_DIR/stack/.env" TZ "UTC"
  cat > "$SELFTEST_DIR/stack/docker-compose.override.yml" <<'EOF'
# selftest: no machine-learning container (not needed for these checks)
services:
  immich-machine-learning:
    profiles: ["ml"]
EOF
  log "Starting the throwaway stack (first run downloads the images)..."
  st_compose up -d >/dev/null 2>&1 || { st_compose up -d; err "Selftest stack failed to start"; return 1; }

  # everything below runs in a subshell with its own URL/key/state
  (
    set +e
    NO_SAVE_STATE=1; NO_UI=1; ASSUME_YES=1
    IMMICH_URL="http://127.0.0.1:${SELFTEST_PORT}"
    IMMICH_DIR="$SELFTEST_DIR/work"; HELPER="$IMMICH_DIR/lib/immich-migrate-helper.py"
    REPORT_DIR="$SELFTEST_DIR/reports"; LOGFILE="$SELFTEST_DIR/logs/script.log"
    OWN_UPLOADED_AT=""; TAKEOUT_ORDER_ACK="no"; IMPORT_INCLUDE_UNMATCHED="no"; IMPORT_INCLUDE_TRASHED="no"
    OWN_FOLDER_AS_TAGS="yes"; OWN_FOLDER_AS_ALBUM="FOLDER"; OWN_DATE_FROM_NAME="yes"; IMPORT_CONCURRENCY=""
    mkdir -p "$IMMICH_DIR/logs" "$REPORT_DIR"
    wait_for_url "$IMMICH_URL" 300 || { err "throwaway Immich did not start"; exit 1; }
    st_line INFO "Immich $(server_version) up, immich-go $(immich-go --version | awk '{print $NF}')"
    IMMICH_API_KEY="$(helper bootstrap --server "$IMMICH_URL" --email selftest@example.invalid --password "$(openssl rand -hex 12)" --save "$SELFTEST_DIR/credentials")"
    check_api_key || { err "selftest API key not accepted"; exit 1; }

    data="$SELFTEST_DIR/data"
    helper gen-testset "$data" --video-b64 "$SELFTEST_MP4_B64" || exit 1
    STAGING_DIR="$data"
    OWN_SOURCES="$data/Pictures"
    before="$(cd "$data/Pictures" && find . -type f -print0 | sort -z | xargs -0 sha256sum)"
    chk() { helper check --server "$IMMICH_URL" --key "$IMMICH_API_KEY" --results "$ST_RESULTS" --phase "$@" >/dev/null; }
    jobs() { helper jobs-wait --server "$IMMICH_URL" --key "$IMMICH_API_KEY" --timeout 300; }

    if takeout_order_check 2>/dev/null </dev/null; then st_line FAIL "order warning: Takeout allowed before own folders"
    else st_line PASS "order warning blocks Takeout before own folders (non-interactive)"; fi

    mount_sources || { st_line FAIL "read-only mount of the source"; exit 1; }
    if touch "${SRC_ROOTS[0]}/x" 2>/dev/null; then st_line FAIL "source mount is read-only"; else st_line PASS "source mount is read-only (write refused)"; fi
    own_upload_run dry "${SRC_ROOTS[@]}"; jobs; chk own-dry
    st_line INFO "dry-run summary: $(ig_summary "$LAST_IG_LOG" | tr -s ' ' | tr '\n' ';')"
    own_upload_run live "${SRC_ROOTS[@]}"; rc=$?; jobs
    st_line INFO "upload summary: $(ig_summary "$LAST_IG_LOG" | tr -s ' ' | tr '\n' ';')"
    if grep -q "failed to create album" "$LAST_IG_LOG"; then
      st_line INFO "immich-go 0.32.0 failed to create an album (duplicate file in folder) - repairing"
      repair_albums >> "$SELFTEST_DIR/logs/repair.log" 2>&1 && st_line PASS "album repair ran" || st_line FAIL "album repair"
    fi
    verify_tags >> "$SELFTEST_DIR/logs/tags.log" 2>&1 && st_line PASS "tag verify: every tag immich-go set is on the asset ($(tail -1 "$SELFTEST_DIR/logs/tags.log" | sed 's/^ *tags: //'))" \
      || st_line FAIL "tag verify: $(tail -1 "$SELFTEST_DIR/logs/tags.log")"
    [[ $rc -eq 0 ]] && st_line PASS "own-folder upload exit code 0" || st_line FAIL "own-folder upload exit code $rc"
    umount_sources
    chk own
    after="$(cd "$data/Pictures" && find . -type f -print0 | sort -z | xargs -0 sha256sum)"
    [[ "$before" == "$after" ]] && st_line PASS "source files unchanged (sha256 of all $(wc -l <<< "$before") files)" || st_line FAIL "source files changed"
    OWN_UPLOADED_AT="$(_ts)"
    takeout_order_check </dev/null && st_line PASS "order check passes after own upload" || st_line FAIL "order check after own upload"

    takeout_sources || exit 1
    takeout_import_run dry "${TAKEOUT_SRC[@]}"; jobs
    st_line INFO "takeout dry-run summary: $(ig_summary "$LAST_IG_LOG" | tr -s ' ' | tr '\n' ';')"
    grep -q " server asset upgraded file=" "$LAST_IG_LOG" && st_line PASS "dry run names the same-name larger file in advance" \
      || st_line FAIL "dry run did not show the same-name upgrade"
    guard_snapshot >> "$SELFTEST_DIR/logs/guard.log" 2>&1 || st_line FAIL "guard snapshot"
    takeout_import_run live "${TAKEOUT_SRC[@]}"; rc=$?; jobs
    guard_restore >> "$SELFTEST_DIR/logs/guard.log" 2>&1 && st_line PASS "guard restore ran" || st_line FAIL "guard restore"
    jobs
    st_line INFO "takeout summary: $(ig_summary "$LAST_IG_LOG" | tr -s ' ' | tr '\n' ';')"
    [[ $rc -eq 0 ]] && st_line PASS "Takeout import exit code 0" || st_line FAIL "Takeout import exit code $rc"
    chk takeout

    run_report >/dev/null 2>"$SELFTEST_DIR/logs/report.err"; cp -f "$LAST_REPORT" "$SELFTEST_DIR/report.csv" 2>/dev/null
    [[ -f "$LAST_REPORT" ]] && st_line PASS "report written ($(($(wc -l < "$LAST_REPORT") - 1)) rows)" || st_line FAIL "report not written"
    chk report --report "$LAST_REPORT"
    undo="$REPORT_DIR/fill-undo-selftest.csv"
    helper fill --server "$IMMICH_URL" --key "$IMMICH_API_KEY" --report "$LAST_REPORT" --undo "$undo" --apply >/dev/null
    jobs; chk fill
    helper undo --server "$IMMICH_URL" --key "$IMMICH_API_KEY" --undo "$undo" >/dev/null
    jobs; chk undo

    old_pct="$DISK_WARN_PCT"; DISK_WARN_PCT=100
    disk_check >/dev/null && st_line FAIL "disk banner triggers at threshold" || st_line PASS "disk banner triggers at threshold (simulated 100%)"
    DISK_WARN_PCT="$old_pct"
    exit 0
  )
  local fails passes
  fails="$(grep -c '\[FAIL\]' "$ST_RESULTS")"; passes="$(grep -c '\[PASS\]' "$ST_RESULTS")"
  echo
  echo "=== Selftest result: ${passes} passed, ${fails} failed ==="
  mkdir -p "$IMMICH_DIR/logs"; cp -f "$ST_RESULTS" "$IMMICH_DIR/logs/selftest-$(date +%Y%m%d-%H%M%S).txt" 2>/dev/null
  if (( fails > 0 )); then
    SELFTEST_KEEP=yes selftest_teardown
    warn "Failures: stack stopped, data kept in $SELFTEST_DIR for inspection (cleanup: menu 24 -> 6)."
    return 1
  fi
  selftest_teardown
  return 0
}

# ------------------------------------------------------------
# Cloud backup (local+backup mode, and DB dumps in cloud-mount mode)
# ------------------------------------------------------------
run_backup() {
  need rclone || return 1
  [[ -z "$(cloud_root)" ]] && { err "No cloud backend configured."; return 1; }
  local stamp logf rc=0
  stamp="$(date +%Y%m%d-%H%M%S)"
  logf="$IMMICH_DIR/logs/backup-${stamp}.log"
  mkdir -p "$IMMICH_DIR/logs"
  disk_check >/dev/null || warn "Low disk space: $(disk_check | tr '\n' ' ')"

  if [[ "$STORAGE_MODE" == "local+backup" || "$STORAGE_MODE" == "local" ]]; then
    log "Syncing originals + DB dumps: $UPLOAD_LOCATION -> $(cloud_sub media) (log $logf)"
    # Thumbs and encoded-video are regenerated by Immich; skip them.
    rclone sync "$UPLOAD_LOCATION" "$(cloud_sub media)" \
      --exclude "/thumbs/**" --exclude "/encoded-video/**" \
      --backup-dir "$(cloud_sub "deleted/${stamp}")" \
      --transfers 4 --checkers 8 --fast-list \
      --log-file "$logf" --log-level INFO --stats 1m || rc=$?
  else
    log "cloud-mount mode: syncing local DB dumps -> $(cloud_sub db-backups)"
    rclone sync "$LOCAL_DERIVED_DIR/backups" "$(cloud_sub db-backups)" \
      --backup-dir "$(cloud_sub "deleted/db-${stamp}")" \
      --log-file "$logf" --log-level INFO || rc=$?
  fi
  if ((rc)); then err "Backup finished with errors (rc=$rc) - $logf"; return $rc; fi
  date '+%Y-%m-%d %H:%M:%S' > "$IMMICH_DIR/.last-backup"
  find "$IMMICH_DIR/logs" -name 'backup-*.log' -mtime +30 -delete 2>/dev/null
  log "Backup OK."
}

install_backup_timer() {
  install_self
  cat > "/etc/systemd/system/${BACKUP_UNIT}.service" <<EOF
[Unit]
Description=Immich cloud backup (immich-migrate.sh)
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${INSTALLED_SCRIPT} backup
Nice=10
IOSchedulingClass=idle
EOF
  cat > "/etc/systemd/system/${BACKUP_UNIT}.timer" <<EOF
[Unit]
Description=Nightly Immich cloud backup

[Timer]
OnCalendar=*-*-* ${BACKUP_TIME}:00
RandomizedDelaySec=10m
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now "${BACKUP_UNIT}.timer" >/dev/null 2>&1 && log "Backup timer enabled (${BACKUP_TIME} nightly)."
}

menu_backup() {
  cat <<EOF

--- Cloud backup ---
  1) Run backup now
  2) Install / update nightly timer (current time ${BACKUP_TIME})
  3) Remove timer
  4) List what is in the cloud
  0) Back
EOF
  local c; read -rp "Choice: " c
  case "$c" in
    1) run_backup ;;
    2) ask BACKUP_TIME "Time of day (HH:MM, 24h)" "$BACKUP_TIME"
       [[ "$BACKUP_TIME" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { err "Bad time"; return 1; }
       save_state; install_backup_timer ;;
    3) systemctl disable --now "${BACKUP_UNIT}.timer" >/dev/null 2>&1
       rm -f /etc/systemd/system/"${BACKUP_UNIT}".{service,timer}; systemctl daemon-reload; log "Backup timer removed." ;;
    4) rclone size "$(cloud_sub media)" 2>/dev/null; rclone lsd "$(cloud_root)" 2>/dev/null ;;
    0) ;;
  esac
}

# ------------------------------------------------------------
# Status / logs / lifecycle
# ------------------------------------------------------------
show_status() {
  echo
  echo "=== immich-migrate.sh v${SCRIPT_VERSION} ==="
  disk_banner
  printf '  %-22s %s\n' "Immich pin / running:" "${IMMICH_VERSION_PIN} / $(server_version || true)"
  printf '  %-22s %s\n' "Storage mode:" "$STORAGE_MODE"
  printf '  %-22s %s\n' "Media path:" "$(media_root)"
  printf '  %-22s %s\n' "Database path:" "$DB_DATA_LOCATION"
  printf '  %-22s %s\n' "Cloud root:" "$(cloud_root || true)"
  printf '  %-22s %s\n' "Encryption:" "$USE_CRYPT"
  printf '  %-22s %s\n' "Own sources:" "$(own_sources_list | wc -l) ($(own_sources_list | paste -sd' ' | cut -c1-60))"
  printf '  %-22s %s\n' "Own upload done:" "${OWN_UPLOADED_AT:-no}"
  printf '  %-22s %s\n' "Takeout source:" "${TAKEOUT_REMOTE:+${TAKEOUT_REMOTE}:${TAKEOUT_PATH}}"
  printf '  %-22s %s\n' "Staging:" "$STAGING_DIR ($(list_takeout_archives | wc -l) part(s))"
  printf '  %-22s %s\n' "Latest report:" "$(basename "$(latest_report)" 2>/dev/null)"
  printf '  %-22s %s\n' "Immich URL:" "$IMMICH_URL"
  printf '  %-22s %s\n' "API key:" "$( [[ -n $IMMICH_API_KEY ]] && { check_api_key && echo valid || echo INVALID; } || echo 'not set')"
  printf '  %-22s %s\n' "Last backup:" "$(cat "$IMMICH_DIR/.last-backup" 2>/dev/null || echo never)"
  printf '  %-22s %s\n' "Tools:" "docker $(docker --version 2>/dev/null | awk '{print $3}' | tr -d ,) | rclone $(rclone version 2>/dev/null | head -1 | awk '{print $2}') | immich-go $(immich-go --version 2>/dev/null | head -1 | awk '{print $NF}')"
  if [[ "$STORAGE_MODE" == "cloud-mount" ]]; then
    printf '  %-22s %s\n' "Cloud mount:" "$(mountpoint -q "$CLOUD_MOUNTPOINT" && echo mounted || echo NOT MOUNTED)"
    printf '  %-22s %s\n' "VFS cache use:" "$(du -sh "$VFS_CACHE_DIR" 2>/dev/null | awk '{print $1}')"
  fi
  echo
  [[ -f "$IMMICH_DIR/docker-compose.yml" ]] && compose ps 2>/dev/null
  echo
  df -h "$DB_DATA_LOCATION" "$(media_root)" "$STAGING_DIR" 2>/dev/null | awk 'NR==1 || !seen[$1]++'
}

menu_logs() {
  cat <<EOF

--- Logs ---
  1) This script ($LOGFILE)
  2) Immich containers (docker compose logs)
  3) Latest immich-go run
  4) Latest backup run
  5) rclone mount log
  6) Latest selftest result
  0) Back
EOF
  local c f; read -rp "Choice: " c
  case "$c" in
    1) less +G "$LOGFILE" ;;
    2) compose logs --tail=200 | less +G ;;
    3) f="$(ls -t "$IMMICH_DIR"/logs/immich-go-*.log 2>/dev/null | head -1)"; [[ -n "$f" ]] && less +G "$f" || warn "none yet" ;;
    4) f="$(ls -t "$IMMICH_DIR"/logs/backup-*.log 2>/dev/null | head -1)"; [[ -n "$f" ]] && less +G "$f" || warn "none yet" ;;
    5) less +G "$IMMICH_DIR/logs/rclone-mount.log" ;;
    6) f="$(ls -t "$IMMICH_DIR"/logs/selftest-*.txt 2>/dev/null | head -1)"; [[ -n "$f" ]] && less "$f" || warn "none yet" ;;
  esac
}

menu_lifecycle() {
  cat <<EOF

--- Start / stop ---
  1) Start   2) Stop   3) Restart   4) Pull images of the pin + recreate
  0) Back
EOF
  local c; read -rp "Choice: " c
  case "$c" in
    1) compose up -d && wait_for_immich ;;
    2) compose down ;;
    3) compose restart && wait_for_immich ;;
    4) deploy_immich ;;
  esac
}

uninstall() {
  warn "This stops Immich and removes the systemd units this script created."
  confirm "Continue?" n || return 0
  [[ -f "$IMMICH_DIR/docker-compose.yml" ]] && compose down
  remove_mount_unit
  systemctl disable --now "${BACKUP_UNIT}.timer" >/dev/null 2>&1
  rm -f /etc/systemd/system/"${BACKUP_UNIT}".{service,timer}
  systemctl daemon-reload
  echo
  echo "Data left in place: $IMMICH_DIR (database, library, rclone.conf, takeout staging)."
  echo "Cloud copies and your own source folders are NOT touched."
  local x; read -rp "Type DELETE to also erase $IMMICH_DIR and the local library: " x
  if [[ "$x" == "DELETE" ]]; then
    [[ "$STORAGE_MODE" != "cloud-mount" ]] && rm -rf "$UPLOAD_LOCATION"
    rm -rf "$IMMICH_DIR"
    log "Local Immich data deleted."
  fi
  log "Uninstall complete."
}

# ------------------------------------------------------------
# Menu
# ------------------------------------------------------------
step_mark() {   # step_mark done|todo
  [[ "$1" == "done" ]] && echo "[x]" || echo "[ ]"
}

main_menu() {
  while true; do
    clear
    local s1 s2
    s1="$(step_mark "$( [[ -n $OWN_UPLOADED_AT ]] && echo "done")")"
    s2="$(step_mark "$( ls "$IMMICH_DIR"/logs/immich-go-2*.log >/dev/null 2>&1 && echo "done")")"
    cat <<EOF
====================================================
 Immich + Google Photos migration  v${SCRIPT_VERSION}
 Immich ${IMMICH_VERSION_PIN}   mode: ${STORAGE_MODE}   cloud: $(cloud_root || true)
====================================================
EOF
    disk_banner
    cat <<EOF
  Setup
   1) Install / update prerequisites (Docker, rclone, immich-go, exiftool)
   2) Choose storage mode (local / local+backup / cloud-mount)
   3) Configure cloud backend (OneDrive / DreamObjects / SFTP)
   4) Deploy / update Immich (${IMMICH_VERSION_PIN})
   5) Rclone config (advanced)
   6) Set Immich API key
   7) Immich version pin
  Migration - in this order
   ${s1} Step 1: your own folders FIRST (keeps your file names)
   8) Own folders: sources and options
   9) Upload own folders (dry run -> summary -> confirm)
   ${s2} Step 2: Google Takeout
  10) Takeout source (where Google delivered the export)
  11) Fetch Takeout archives to staging
  12) Verify Takeout archives
  13) Import Takeout into Immich (dry run, then live)
       Step 3: gaps on exact duplicates of your files
  14) Report missing date / GPS / description (read-only CSV)
  15) Fill empty fields from the report (preview -> confirm, undo kept)
  16) Undo the last fill
  Operations
  20) Cloud backup (run now / nightly timer)
  21) Status
  22) Logs
  23) Start / stop / restart
  24) Disk cleanup
  25) Selftest (throwaway Immich, ~20 photos)
  99) Uninstall
   0) Exit
EOF
    local c; read -rp "Choice: " c
    case "$c" in
      1)  install_prereqs ;;
      2)  menu_storage_mode ;;
      3)  menu_configure_backend ;;
      4)  deploy_immich ;;
      5)  need rclone && rclone config ;;
      6)  menu_api_key ;;
      7)  menu_version_pin ;;
      8)  menu_own_sources; continue ;;
      9)  own_upload ;;
      10) menu_takeout_source ;;
      11) fetch_takeout ;;
      12) verify_takeout ;;
      13) import_takeout ;;
      14) menu_report ;;
      15) run_fill ;;
      16) run_undo ;;
      20) menu_backup ;;
      21) show_status ;;
      22) menu_logs; continue ;;
      23) menu_lifecycle ;;
      24) menu_cleanup; continue ;;
      25) local v; ask v "Immich release to test (Enter = the pin)" "$IMMICH_VERSION_PIN"; selftest "$v" ;;
      99) uninstall ;;
      0|q|Q) exit 0 ;;
      *)  warn "Invalid choice" ;;
    esac
    pause
  done
}

# ------------------------------------------------------------
# Entry
# ------------------------------------------------------------
load_state
_tolog "[INFO] ---- immich-migrate.sh v${SCRIPT_VERSION} start: ${*:-menu} (user ${REAL_USER}) ----"

case "${1:-menu}" in
  menu)       main_menu ;;
  install)    install_prereqs ;;
  deploy)     deploy_immich ;;
  own-upload) own_upload ;;
  fetch)      fetch_takeout ;;
  verify)     verify_takeout ;;
  import)     import_takeout ;;
  report)     shift; run_report "$@" && log "CSV: $LAST_REPORT" ;;
  fill)       run_fill "$2" ;;
  undo)       run_undo "$2" ;;
  backup)     run_backup ;;
  cleanup)    menu_cleanup ;;
  selftest)   selftest "$2" ;;
  status)     show_status ;;
  version)    echo "immich-migrate.sh v${SCRIPT_VERSION} (Immich pin ${IMMICH_VERSION_PIN})" ;;
  help|-h|--help) sed -n '2,55p' "$0" ;;
  *) err "Unknown command: $1"; exit 1 ;;
esac
