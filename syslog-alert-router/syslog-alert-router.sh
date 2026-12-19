#!/usr/bin/env bash
#
# syslog-alert-router.sh  (v3 -- dedicated appliance)
#
# Turns a clean Ubuntu 24.04 box into a syslog-ng -> YAML-driven alert appliance.
# The script OWNS syslog-ng: it writes the base config (its own listeners) and an
# alert pipeline, so there is no existing config to detect or attach to.
#
#   network gear --(udp/tcp 514, tls 6514)--> syslog-ng
#   local logs   --(system/internal)--------> syslog-ng
#        -> alert-dispatcher.py   classify, dedup (SQLite), template, route, send
#        -> alert-sweeper.py      escalation + digests + prune  (cron, time-driven)
#        -> Postfix smarthost (LAN SMTP relay) and/or SMTP relays in relays.yaml
#
# Single source of truth: /etc/alerts/config/alerts.yaml
#   * Editing recipients/severity/template/relay = picked up live by the dispatcher.
#   * Adding/removing a 'regex' (or changing listeners) = 'regen' (or 'install').
#
# Layout:
#   /etc/syslog-ng/syslog-ng.conf               managed base (listeners, archive)
#   /etc/syslog-ng/conf.d/10-alert-router.conf  generated alert filter + dispatch
#   /usr/local/lib/alerts/alertlib.py           shared library
#   /usr/local/bin/alert-{dispatcher,sweeper,relays,rules}.py
#   /etc/alerts/config/{alerts,recipients,relays}.yaml
#   /etc/alerts/templates/*.{txt,html}
#   /etc/alerts/secrets/<name>.pw (0600)        relay credentials
#   /etc/alerts/tls/{cert,key}.pem              TLS listener cert (self-signed by default)
#   /var/lib/alerts/alerts.db                   SQLite state
#   /var/log/alerts/*.log                       dispatcher / sweeper logs
#   /var/log/remote/<host>/<date>.log           received-log archive
#   /etc/cron.d/alert-sweeper
#
set -euo pipefail
VERSION="3.30.1"

ORIG_ARGV=("$@")
SELF="$(readlink -f "$0" 2>/dev/null || echo "$0")"

LIBDIR="${LIBDIR:-/usr/local/lib/alerts}"
ALERTLIB="$LIBDIR/alertlib.py"
DISPATCH="${DISPATCH:-/usr/local/bin/alert-dispatcher.py}"
SWEEPER="${SWEEPER:-/usr/local/bin/alert-sweeper.py}"
ALERTRELAYS="${ALERTRELAYS:-/usr/local/bin/alert-relays.py}"
ALERTRULES="${ALERTRULES:-/usr/local/bin/alert-rules.py}"
CFGDIR="${CFGDIR:-/etc/alerts/config}"
ALERTS="$CFGDIR/alerts.yaml"
RECIP="$CFGDIR/recipients.yaml"
RELAYS_YAML="$CFGDIR/relays.yaml"
SECRETS="${SECRETS:-/etc/alerts/secrets}"
TPLDIR="${TPLDIR:-/etc/alerts/templates}"
DBDIR="${DBDIR:-/var/lib/alerts}"
LOGDIR="${LOGDIR:-/var/log/alerts}"
SYSLOGNG_CONF="${SYSLOGNG_CONF:-/etc/syslog-ng/syslog-ng.conf}"
CONFD="${CONFD:-/etc/syslog-ng/conf.d}"
FRAGMENT="${FRAGMENT:-$CONFD/10-alert-router.conf}"
TLSDIR="${TLSDIR:-/etc/alerts/tls}"
# Certificate subsystem (CERT_MODE: selfsigned|custom|fetch|push).
PUSH_DIR="${PUSH_DIR:-$TLSDIR/certs-pushed}"      # push mode: cert_receive stores here
FETCH_DIR="${FETCH_DIR:-$TLSDIR/certs-fetched}"   # fetch mode: scp pulls here
CUSTOM_DIR="${CUSTOM_DIR:-$TLSDIR/certs-custom}"  # custom/import + acme land here
CERT_STATE="${CERT_STATE:-$CFGDIR/cert.env}"      # persisted mode + settings
FETCH_KEY="${FETCH_KEY:-$SECRETS/certfetch_ed25519}"
FETCH_KNOWN_HOSTS="${FETCH_KNOWN_HOSTS:-$SECRETS/certfetch_known_hosts}"
PUSH_MAX_BYTES="${PUSH_MAX_BYTES:-65536}"
ARCHIVE_DIR="${ARCHIVE_DIR:-/logs}"
CRON="${CRON:-/etc/cron.d/alert-sweeper}"
WEBUI="${WEBUI:-/usr/local/bin/alert-webui.py}"
WEBUI_YAML="$CFGDIR/webui.yaml"
WEBUI_UNIT="${WEBUI_UNIT:-/etc/systemd/system/alert-webui.service}"
WEBUI_PASS="$SECRETS/webui.pass"
MAIN_SBIN="${MAIN_SBIN:-/usr/local/sbin/syslog-alert-router}"
LOGMAINT="${LOGMAINT:-/usr/local/bin/alert-logmaint.sh}"
LOGMAINT_CRON="${LOGMAINT_CRON:-/etc/cron.d/alert-logmaint}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/alerts}"
SUPERVISORD_CONF="${SUPERVISORD_CONF:-/etc/supervisor/conf.d/alert-router.conf}"
CONTAINER_INTERVAL="${CONTAINER_INTERVAL:-300}"   # seconds between in-container sweep/cert passes
# Host-side Docker manager (`docker` subcommand). The image COPYs THIS script in.
DOCKER_IMAGE="${ALERT_IMAGE:-syslog-alert-router}"
DOCKER_CTR="${ALERT_CONTAINER_NAME:-syslog-alert-router}"
MAILLOG="${MAILLOG:-/var/log/mail.log}"
INSTALL_DEPS="${INSTALL_DEPS:-0}"
RELAY="${RELAY:-}"            # relay NAME for 'mailtest --relay NAME'
MTA_MISSING=0

_ts() { date '+%Y-%m-%d %H:%M:%S'; }
info() { printf '[%s] [INFO ] %s\n' "$(_ts)" "$*"; }
warn() { printf '[%s] [WARN ] %s\n' "$(_ts)" "$*" >&2; }
err()  { printf '[%s] [ERROR] %s\n' "$(_ts)" "$*" >&2; }
die()  { err "$*"; exit 1; }

need_root() { [ "$(id -u)" -eq 0 ] || die "Must run as root."; }

# True when running inside a container (set by the image, or detected). Lets the
# same script skip host-only steps (apt, cron, systemd) and run under supervisord.
in_container() { [ "${ALERT_CONTAINER:-0}" = 1 ] || [ -f /.dockerenv ] || grep -qaE 'docker|containerd|kubepods' /proc/1/cgroup 2>/dev/null; }

# Re-exec the script under sudo for subcommands that need root. Commands that
# only read world-readable config (help/version/test/check) are left alone.
auto_sudo() {
  case "${1:-}" in
    help|-h|--help|version|--version|test|check) return 0 ;;
  esac
  [ "$(id -u)" -eq 0 ] && return 0
  [ -z "${ALERT_REEXEC:-}" ] || die "Still not root after sudo; aborting."
  command -v sudo >/dev/null 2>&1 || die "Root required and 'sudo' not found. Re-run as root."
  info "Not running as root; elevating with sudo..."
  exec sudo env ALERT_REEXEC=1 bash "$SELF" ${ORIG_ARGV[@]+"${ORIG_ARGV[@]}"}
}

backup() {
  local f="$1"
  if [ -e "$f" ]; then
    local b="${f}.bak.$(date '+%Y%m%d%H%M%S')"
    cp -a -- "$f" "$b"; info "Backed up $f -> $b"
  fi
}

atomic_write() {  # atomic_write <dest> <mode>  (content on stdin) -- always overwrites
  local dest="$1" mode="$2" tmp
  mkdir -p "$(dirname "$dest")"
  tmp="$(mktemp "${dest}.tmp.XXXXXX")"
  cat > "$tmp"; chmod "$mode" "$tmp"; mv -f -- "$tmp" "$dest"
}

write_if_missing() {  # write_if_missing <dest> <mode>  (content on stdin) -- never clobbers
  local dest="$1" mode="$2" tmp
  tmp="$(mktemp)"; cat > "$tmp"; chmod "$mode" "$tmp"
  if [ -e "$dest" ]; then info "Preserving existing $dest"; rm -f "$tmp"
  else mkdir -p "$(dirname "$dest")"; mv -- "$tmp" "$dest"; info "Created $dest"; fi
}

validate_syslogng() { syslog-ng -s 2>/dev/null || syslog-ng --syntax-only; }

# Read a single value from settings: in alerts.yaml (empty if unset/missing).
_settings_get() {  # _settings_get KEY
  [ -f "$ALERTS" ] || { echo ""; return 0; }
  ALERTS="$ALERTS" KEY="$1" python3 - <<'PY' 2>/dev/null || echo ""
import os
try:
    import yaml
    d = yaml.safe_load(open(os.environ["ALERTS"], encoding="utf-8")) or {}
    v = (d.get("settings") or {}).get(os.environ["KEY"])
    print("" if v is None else v)
except Exception:
    print("")
PY
}

# Installed syslog-ng major.minor, so the generated @version matches and we don't
# trip the "configuration file format is too old" compatibility mode.
syslogng_version() {
  syslog-ng --version 2>/dev/null \
    | sed -n 's/.*syslog-ng \([0-9]\{1,\}\.[0-9]\{1,\}\).*/\1/p' | head -n1
}

# =============================================================================
# Certificate management.  One keypair ($TLSDIR/{cert,key}.pem) secures BOTH the
# syslog TLS listener (6514) and the web GUI HTTPS.  A persisted CERT_MODE
# (selfsigned|custom|fetch|push) drives ensure_cert/cert_refresh, run on install,
# by a daily timer, and by a path unit that watches the deployed files.
#
# PUSH is wire-compatible with the docker-dashboard --cert-receive protocol, so a
# central cert manager pushes with the same invocation it already uses:
#   cat fullchain.pem privkey.pem | ssh -i KEY ddcertpush@host
# The push user's key forces "sudo -n <bin> --cert-receive"; the receiver prints
#   DD-CERT-RECEIVE OK changed|unchanged sha256=<FP> notafter=<DATE> live=yes|no
#   DD-CERT-RECEIVE FAIL <reason>
# =============================================================================

# ---- persisted state ---------------------------------------------------------
cert_state_load() {
  CERT_MODE=selfsigned; CERT_CN=""; CERT_SANS=""; CERT_DAYS=3650; CERT_LAST_SANS=""
  CERT_FETCH_SOURCE=""; CERT_FETCH_CERT="fullchain.pem"; CERT_FETCH_KEY="privkey.pem"
  CERT_PUSH_USER="ddcertpush"; CERT_PUSH_FROM=""
  if [ -f "$CERT_STATE" ]; then . "$CERT_STATE"; fi
  return 0
}
_cq() { printf "%s" "$1" | sed "s/'/'\\\\''/g"; }   # single-quote-escape for the state file
cert_state_save() {
  mkdir -p "$CFGDIR"
  atomic_write "$CERT_STATE" 0600 <<EOF
# syslog-alert-router certificate state -- edit with: $MAIN_SBIN cert mode ...
CERT_MODE='$(_cq "$CERT_MODE")'
CERT_CN='$(_cq "$CERT_CN")'
CERT_SANS='$(_cq "$CERT_SANS")'
CERT_DAYS='$(_cq "$CERT_DAYS")'
CERT_LAST_SANS='$(_cq "$CERT_LAST_SANS")'
CERT_FETCH_SOURCE='$(_cq "$CERT_FETCH_SOURCE")'
CERT_FETCH_CERT='$(_cq "$CERT_FETCH_CERT")'
CERT_FETCH_KEY='$(_cq "$CERT_FETCH_KEY")'
CERT_PUSH_USER='$(_cq "$CERT_PUSH_USER")'
CERT_PUSH_FROM='$(_cq "$CERT_PUSH_FROM")'
EOF
}
cert_state_init() { [ -f "$CERT_STATE" ] || { cert_state_load; cert_state_save; }; }

# ---- services / liveness -----------------------------------------------------
cert_reload() {
  info "Reloading services to pick up the certificate..."
  reload_syslogng || warn "syslog-ng reload failed; check: journalctl -xeu syslog-ng"
  if in_container; then
    # supervisord manages the GUI; restart it out of band so a GUI-initiated cert
    # change finishes its HTTP response first.
    command -v supervisorctl >/dev/null 2>&1 && { ( sleep 2; supervisorctl restart alert-webui >/dev/null 2>&1 ) & } || true
  elif command -v systemctl >/dev/null 2>&1; then
    # Restart the web GUI OUT OF BAND: a cert change triggered from the GUI runs
    # inside the alert-webui cgroup, so an immediate restart would kill the
    # request before its HTTP response flushes.  systemd-run defers it.
    if command -v systemd-run >/dev/null 2>&1; then
      systemd-run --on-active=2 --collect systemctl restart alert-webui >/dev/null 2>&1 \
        || systemctl restart alert-webui >/dev/null 2>&1 || true
    else
      systemctl restart alert-webui >/dev/null 2>&1 || true
    fi
  fi
}

cert_tls_port() {   # the syslog TLS listener port (0/empty if disabled)
  local p; p="$(awk -F: '/^[[:space:]]*listen_tls:/{gsub(/[^0-9]/,"",$2); print $2; exit}' "$CFGDIR/alerts.yaml" 2>/dev/null)"
  [ -n "$p" ] && { echo "$p"; return; }; echo 6514
}
cert_fp() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//'; }
live_cert_fp() {   # cert the 6514 TLS listener is actually serving right now
  local port; port="$(cert_tls_port)"; [ "$port" = 0 ] && return 0
  echo | timeout 5 openssl s_client -connect "127.0.0.1:$port" 2>/dev/null \
    | openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//'
}

# ---- validation --------------------------------------------------------------
cert_key_matches() {   # 0 if key matches cert (compares public keys)
  command -v openssl >/dev/null 2>&1 || return 0
  local cm km
  cm="$(openssl x509 -noout -pubkey -in "$1" 2>/dev/null | openssl md5 2>/dev/null)"
  km="$(openssl pkey -pubout -in "$2" 2>/dev/null | openssl md5 2>/dev/null)"
  [ -n "$cm" ] && [ "$cm" = "$km" ]
}
cert_names_needed() {   # hostnames the cert should cover (for coverage warnings)
  cert_state_load
  { [ -n "$CERT_CN" ] && echo "$CERT_CN"
    hostname -s 2>/dev/null; hostname -f 2>/dev/null
    printf '%s\n' "$CERT_SANS" | tr ',' '\n'; } | awk 'NF'
}
cert_check() {   # cert_check CRT KEY -> 0 ok (hard: match+expiry; soft: name coverage)
  local crt="$1" key="$2" n
  cert_key_matches "$crt" "$key" || { err "certificate and key do not match"; return 1; }
  openssl x509 -in "$crt" -noout -checkend 0 >/dev/null 2>&1 || { err "certificate has expired"; return 1; }
  openssl x509 -in "$crt" -noout -checkend 1209600 >/dev/null 2>&1 || warn "certificate expires within 14 days"
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    openssl x509 -in "$crt" -noout -checkhost "$n" 2>/dev/null | grep -q 'does match' \
      || warn "certificate does not cover $n"
  done < <(cert_names_needed)
  return 0
}
cert_sans() {   # cert_sans CN EXTRA -> subjectAltName value (dedup, DNS:/IP:)
  local cn="$1" extra="$2" item seen="" out="" oifs="$IFS"
  set -- "$cn" "$(hostname -s 2>/dev/null)" "$(hostname -f 2>/dev/null)"
  local base="$* "; IFS=','; for item in $extra; do base="$base$item "; done; IFS="$oifs"
  for item in $base; do
    item="$(printf '%s' "$item" | tr -d '[:space:]')"; [ -z "$item" ] && continue
    case ",$seen," in *",$item,"*) continue;; esac; seen="$seen,$item"
    if printf '%s' "$item" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then out="$out,IP:$item"; else out="$out,DNS:$item"; fi
  done
  printf '%s' "${out#,}"
}

# ---- deploy / ensure ---------------------------------------------------------
cert_deploy_files() {   # src_cert src_key -> install into $TLSDIR only if changed; sets CERT_CHANGED
  CERT_CHANGED=0
  mkdir -p "$TLSDIR"; chmod 0700 "$TLSDIR" 2>/dev/null || true
  if ! cmp -s "$1" "$TLSDIR/cert.pem" 2>/dev/null || ! cmp -s "$2" "$TLSDIR/key.pem" 2>/dev/null; then
    install -m 0644 "$1" "$TLSDIR/cert.pem.new"; install -m 0600 "$2" "$TLSDIR/key.pem.new"
    mv -f "$TLSDIR/cert.pem.new" "$TLSDIR/cert.pem"; mv -f "$TLSDIR/key.pem.new" "$TLSDIR/key.pem"
    CERT_CHANGED=1
  fi
}
cert_make_selfsigned() {   # regenerate a self-signed pair only when needed
  command -v openssl >/dev/null 2>&1 || { warn "openssl missing; cannot self-sign"; return 1; }
  cert_state_load
  local cn="$CERT_CN"; [ -n "$cn" ] || cn="$(hostname -f 2>/dev/null || hostname || echo syslog)"
  local sans; sans="$(cert_sans "$cn" "$CERT_SANS")"
  local need=0
  [ -s "$TLSDIR/cert.pem" ] && [ -s "$TLSDIR/key.pem" ] || need=1
  [ "$CERT_LAST_SANS" = "$sans" ] || need=1
  openssl x509 -in "$TLSDIR/cert.pem" -noout -checkend $((30*86400)) >/dev/null 2>&1 || need=1
  [ "$need" = 1 ] || { CERT_CHANGED=0; return 0; }
  info "Generating self-signed cert (CN=$cn, SAN=$sans, ${CERT_DAYS:-3650}d)"
  local tc tk; tc="$(mktemp)"; tk="$(mktemp)"
  if openssl req -x509 -newkey rsa:2048 -nodes -days "${CERT_DAYS:-3650}" -keyout "$tk" -out "$tc" \
       -subj "/CN=$cn" -addext "subjectAltName=$sans" >/dev/null 2>&1; then
    cert_deploy_files "$tc" "$tk"; rm -f "$tc" "$tk"
    CERT_LAST_SANS="$sans"; cert_state_save
  else rm -f "$tc" "$tk"; warn "self-signed generation failed"; return 1; fi
}
ensure_cert() {   # deploy the cert for the current mode; sets CERT_CHANGED
  cert_state_init; cert_state_load
  mkdir -p "$PUSH_DIR" "$FETCH_DIR" "$CUSTOM_DIR"; chmod 700 "$PUSH_DIR" "$FETCH_DIR" "$CUSTOM_DIR" 2>/dev/null || true
  local src_c="" src_k=""
  case "$CERT_MODE" in
    custom)
      src_c="$CUSTOM_DIR/fullchain.pem"; src_k="$CUSTOM_DIR/privkey.pem"
      [ -s "$src_c" ] && [ -s "$src_k" ] || { warn "custom mode but no cert in $CUSTOM_DIR (use cert import); falling back to self-signed"; cert_make_selfsigned; return $?; } ;;
    fetch)
      cert_fetch || warn "fetch failed; using the last fetched copy if present"
      src_c="$FETCH_DIR/fullchain.pem"; src_k="$FETCH_DIR/privkey.pem"
      [ -s "$src_c" ] && [ -s "$src_k" ] || { warn "no fetched cert yet; falling back to self-signed"; cert_make_selfsigned; return $?; } ;;
    push)
      src_c="$PUSH_DIR/fullchain.pem"; src_k="$PUSH_DIR/privkey.pem"
      [ -s "$src_c" ] && [ -s "$src_k" ] || { warn "push mode but nothing pushed yet; serving a temporary self-signed cert until the first push"; cert_make_selfsigned; return $?; } ;;
    selfsigned|*) cert_make_selfsigned; return $?;;
  esac
  cert_check "$src_c" "$src_k" || { err "refusing to deploy this certificate"; return 1; }
  cert_deploy_files "$src_c" "$src_k"
}
cert_refresh() {   # timer / path-unit entry point: reconcile, reload only on change
  need_root
  ensure_cert || { warn "certificate refresh had problems"; return 1; }
  [ "${CERT_CHANGED:-0}" = 1 ] && cert_reload || info "certificate already current"
  return 0
}

# ---- fetch (pull) ------------------------------------------------------------
cert_fetch() {   # scp the pair from CERT_FETCH_SOURCE into $FETCH_DIR
  cert_state_load
  local src="${CERT_FETCH_SOURCE%/}" t
  [ -n "$src" ] || { warn "CERT_FETCH_SOURCE not set (cert mode fetch --source user@host:/path)"; return 1; }
  [ -f "$FETCH_KEY" ] || { warn "no fetch key yet; run: $MAIN_SBIN cert fetch-key"; return 1; }
  t="$(mktemp -d)"
  if ! scp -q -i "$FETCH_KEY" -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new \
          -o UserKnownHostsFile="$FETCH_KNOWN_HOSTS" "$src/$CERT_FETCH_CERT" "$src/$CERT_FETCH_KEY" "$t/" 2>"$t/err"; then
    warn "fetch from $src failed: $(tr '\n' ' ' < "$t/err")"; rm -rf "$t"; return 1
  fi
  mkdir -p "$FETCH_DIR"; chmod 700 "$FETCH_DIR"
  install -m 644 "$t/$CERT_FETCH_CERT" "$FETCH_DIR/fullchain.pem"
  install -m 600 "$t/$CERT_FETCH_KEY"  "$FETCH_DIR/privkey.pem"
  rm -rf "$t"; info "Certificate fetched from $src"
}
cert_fetch_key() {   # create the ed25519 fetch key and print the public half
  need_root
  if [ ! -f "$FETCH_KEY" ]; then
    mkdir -p "$SECRETS"; chmod 700 "$SECRETS"
    ssh-keygen -q -t ed25519 -N "" -C "syslog-alert-router@$(hostname -s 2>/dev/null || echo host)" -f "$FETCH_KEY" || die "ssh-keygen failed"
    info "Created $FETCH_KEY"
  fi
  echo "Public key -- authorize it for the account in CERT_FETCH_SOURCE:"
  printf '\n    %s\n\n' "$(cat "$FETCH_KEY.pub" 2>/dev/null)"
}

# ---- push receiver (wire-compatible with docker-dashboard --cert-receive) -----
pem_split() {   # pem_split IN CRT_OUT KEY_OUT -> certificate(s) in order + exactly one key
  awk -v c="$2" -v k="$3" '
    /^-----BEGIN CERTIFICATE-----/            { o = c; nc++ }
    /^-----BEGIN ([A-Z]+ )?PRIVATE KEY-----/  { o = k; nk++ }
    o != ""                                   { print > o }
    /^-----END /                              { o = "" }
    END { exit (nc >= 1 && nk == 1) ? 0 : 1 }' "$1"
}
cert_receive_fail() { printf 'DD-CERT-RECEIVE FAIL %s\n' "$*"; logger -t syslog-alert-router "cert-receive: $*" 2>/dev/null || true; exit 1; }
cert_receive() {   # forced-command handler: reads a PEM bundle on stdin
  cert_state_load
  [ "$CERT_MODE" = push ] || cert_receive_fail "CERT_MODE is $CERT_MODE, not push"
  command -v openssl >/dev/null 2>&1 || cert_receive_fail "openssl missing on receiver"
  local t n before after state=unchanged
  t="$(mktemp -d)"; chmod 700 "$t"; trap "rm -rf '$t'" EXIT
  timeout 30 head -c $((PUSH_MAX_BYTES + 1)) > "$t/in" || [ $? != 124 ] || cert_receive_fail "timed out waiting for input"
  n=$(wc -c < "$t/in")
  [ "$n" -gt 0 ] || cert_receive_fail "nothing received on stdin"
  [ "$n" -le "$PUSH_MAX_BYTES" ] || cert_receive_fail "input larger than $PUSH_MAX_BYTES bytes"
  pem_split "$t/in" "$t/crt" "$t/key" || cert_receive_fail "expected certificate(s) followed by exactly one private key (PEM)"
  openssl x509 -in "$t/crt" -noout 2>/dev/null || cert_receive_fail "certificate does not parse"
  cert_check "$t/crt" "$t/key" >&2 || cert_receive_fail "certificate rejected (key mismatch or expired)"
  mkdir -p "$PUSH_DIR"; chmod 700 "$PUSH_DIR"
  if ! cmp -s "$t/crt" "$PUSH_DIR/fullchain.pem" 2>/dev/null || ! cmp -s "$t/key" "$PUSH_DIR/privkey.pem" 2>/dev/null; then
    install -m 600 "$t/key" "$PUSH_DIR/privkey.pem.new"; install -m 644 "$t/crt" "$PUSH_DIR/fullchain.pem.new"
    mv -f "$PUSH_DIR/privkey.pem.new" "$PUSH_DIR/privkey.pem"; mv -f "$PUSH_DIR/fullchain.pem.new" "$PUSH_DIR/fullchain.pem"
    echo "stored the pushed certificate in $PUSH_DIR" >&2
  fi
  before=$(cert_fp "$TLSDIR/cert.pem")
  ensure_cert >&2
  after=$(cert_fp "$TLSDIR/cert.pem")
  if [ "$before" != "$after" ] || [ "${CERT_CHANGED:-0}" = 1 ]; then cert_reload >&2; state=changed; fi
  local fp live=no i=1 port; fp=$(cert_fp "$TLSDIR/cert.pem"); port="$(cert_tls_port)"
  [ "$port" = 0 ] && { i=99; live=n/a; }
  while [ "$i" -le 10 ]; do [ "$(live_cert_fp)" = "$fp" ] && { live=yes; break; }; sleep 1; i=$((i+1)); done
  [ "$live" = no ] && echo "note: the 6514 TLS listener is not serving the new cert yet" >&2
  printf 'DD-CERT-RECEIVE OK %s sha256=%s notafter=%s live=%s\n' "$state" "$fp" \
    "$(openssl x509 -in "$TLSDIR/cert.pem" -noout -enddate 2>/dev/null | sed 's/^notAfter=//; s/ /_/g')" "$live"
  logger -t syslog-alert-router "cert-receive: $state $fp" 2>/dev/null || true
}
push_authorized_line() {   # push_authorized_line PUBKEY [FROM]
  local opts="restrict"; [ -n "${2:-}" ] && opts="$opts,from=\"$2\""
  printf '%s,command="sudo -n %s --cert-receive" %s\n' "$opts" "$MAIN_SBIN" "$1"
}
push_sudoers_line() { printf '%s ALL=(root) NOPASSWD: %s --cert-receive\n' "$1" "$MAIN_SBIN"; }
cert_push_setup() {   # cert_push_setup [PUBKEY_FILE|-] [--from CIDR] [--user NAME]
  need_root; cert_state_load
  local u="$CERT_PUSH_USER" from="$CERT_PUSH_FROM" src="" key home sud tmp
  while [ $# -gt 0 ]; do case "$1" in
    --from) from="$2"; shift;; --user) u="$2"; shift;;
    --*) warn "unknown option: $1";; *) [ -z "$src" ] && src="$1";; esac; shift; done
  info "Certificate push receiver (user $u)"
  if [ -n "$src" ] && [ "$src" != - ]; then key="$(grep -m1 -E '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-[a-z0-9-]+) ' "$src" 2>/dev/null || true)"
  elif [ "$src" = - ]; then key="$(grep -m1 -E '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-[a-z0-9-]+) ' || true)"
  else printf 'Paste the deployer PUBLIC key (blank to cancel)> '; read -r key || true; fi
  key="$(printf '%s' "${key:-}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  # A blank or invalid key cancels cleanly -- it must never abort the script/menu.
  if [ -z "$key" ]; then warn "no key entered; push setup cancelled."; return 1; fi
  if ! ssh-keygen -l -f /dev/stdin <<<"$key" >/dev/null 2>&1; then warn "that is not an SSH public key; cancelled."; return 1; fi
  command -v sudo >/dev/null 2>&1 || { info "installing sudo"; apt-get install -y -qq sudo >/dev/null 2>&1 || { warn "could not install sudo; cancelled."; return 1; }; }
  if ! id "$u" >/dev/null 2>&1; then
    useradd --system --create-home --shell /bin/sh --comment "syslog-alert-router certificate push" "$u" || { warn "useradd failed; cancelled."; return 1; }
    info "created system user $u (no password; key login only)"
  fi
  [ "$(getent shadow "$u" 2>/dev/null | cut -d: -f2)" = "*" ] || usermod -p '*' "$u"
  home="$(getent passwd "$u" | cut -d: -f6)"; [ -n "$home" ] || home="/home/$u"
  install -d -m 700 -o "$u" -g "$u" "$home/.ssh"
  push_authorized_line "$key" "$from" > "$home/.ssh/authorized_keys"
  chmod 600 "$home/.ssh/authorized_keys"; chown "$u:$u" "$home/.ssh/authorized_keys"
  sud="/etc/sudoers.d/syslog-alert-router-certpush"
  tmp="$(mktemp)"; push_sudoers_line "$u" > "$tmp"
  visudo -cf "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; warn "visudo rejected the sudoers rule; cancelled."; return 1; }
  install -m 440 -o root -g root "$tmp" "$sud"; rm -f "$tmp"; info "wrote $sud"
  # Switch to push mode now that a receiver exists (only on success, never on cancel).
  CERT_MODE=push; CERT_PUSH_USER="$u"; CERT_PUSH_FROM="$from"; cert_state_save
  [ -x "$MAIN_SBIN" ] || warn "$MAIN_SBIN is missing; run install so the forced command exists"
  local h; h="$(hostname -f 2>/dev/null || hostname || echo this-host)"
  info "Push mode enabled. Deployer side: user=$u host=$h, key=the private half of the key above."
  info "Test:  cat fullchain.pem privkey.pem | ssh -i KEY $u@$h"
  [ -n "$from" ] || info "Tip: add --from CIDR to lock the key to the deployer's address."
  ensure_cert && { [ "${CERT_CHANGED:-0}" = 1 ] && cert_reload || true; } || true
  return 0
}

# ---- custom / import / acme --------------------------------------------------
cert_import() {   # install your own files -> custom mode
  need_root; cert_state_load
  local cert="" key="" chain=""
  while [ $# -gt 0 ]; do case "$1" in
    --cert) cert="$2"; shift;; --key) key="$2"; shift;; --chain) chain="$2"; shift;;
    *) warn "unknown option: $1";; esac; shift; done
  [ -s "$cert" ] && [ -s "$key" ] || die "need --cert FILE and --key FILE"
  command -v openssl >/dev/null 2>&1 && { openssl x509 -in "$cert" -noout >/dev/null 2>&1 || die "not a valid certificate: $cert"; }
  cert_key_matches "$cert" "$key" || die "key does not match the certificate"
  mkdir -p "$CUSTOM_DIR"; chmod 700 "$CUSTOM_DIR"
  local full; full="$(mktemp)"; cat "$cert" > "$full"
  [ -n "$chain" ] && [ -s "$chain" ] && cat "$chain" >> "$full"
  install -m 644 "$full" "$CUSTOM_DIR/fullchain.pem"; install -m 600 "$key" "$CUSTOM_DIR/privkey.pem"; rm -f "$full"
  CERT_MODE=custom; cert_state_save
  info "Certificate imported (mode=custom)."
  ensure_cert && { [ "${CERT_CHANGED:-0}" = 1 ] && cert_reload || info "certificate already current"; }
}
cert_self_signed() {   # (re)generate a self-signed pair -> selfsigned mode
  need_root; cert_state_load
  local cn="" san="" days=""
  while [ $# -gt 0 ]; do case "$1" in
    --cn) cn="$2"; shift;; --san) san="$2"; shift;; --days) days="$2"; shift;;
    *) warn "unknown option: $1";; esac; shift; done
  CERT_MODE=selfsigned
  [ -n "$cn" ] && CERT_CN="$cn"; [ -n "$san" ] && CERT_SANS="$san"; [ -n "$days" ] && CERT_DAYS="$days"
  CERT_LAST_SANS=""   # force regeneration
  cert_state_save
  ensure_cert && { [ "${CERT_CHANGED:-0}" = 1 ] && cert_reload; }
  info "Self-signed certificate active."
}
cert_acme() {   # issue/renew via acme.sh DNS-01 into custom mode
  need_root; cert_state_load
  local domain="" dns="" acmesh=""
  while [ $# -gt 0 ]; do case "$1" in
    --domain) domain="$2"; shift;; --dns) dns="$2"; shift;; --acme-sh) acmesh="$2"; shift;;
    *) warn "unknown option: $1";; esac; shift; done
  [ -n "$domain" ] || die "need --domain DOMAIN"
  [ -n "$acmesh" ] || acmesh="$(command -v acme.sh 2>/dev/null || echo "$HOME/.acme.sh/acme.sh")"
  [ -x "$acmesh" ] || [ -f "$acmesh" ] || die "acme.sh not found; install it (curl https://get.acme.sh | sh) or pass --acme-sh PATH"
  [ -n "$dns" ] || die "need --dns PROVIDER (e.g. dns_cf); set its API env vars first"
  mkdir -p "$CUSTOM_DIR"; chmod 700 "$CUSTOM_DIR"
  info "Issuing certificate for $domain via acme.sh DNS-01 ($dns)..."
  sh "$acmesh" --issue --dns "$dns" -d "$domain" || die "acme.sh issue failed (check the DNS API env vars for $dns)"
  sh "$acmesh" --install-cert -d "$domain" \
     --key-file "$CUSTOM_DIR/privkey.pem" --fullchain-file "$CUSTOM_DIR/fullchain.pem" \
     --reloadcmd "$MAIN_SBIN cert refresh" || die "acme.sh install-cert failed"
  CERT_MODE=custom; cert_state_save
  info "ACME certificate installed (mode=custom); acme.sh will auto-renew and run 'cert refresh'."
  ensure_cert && { [ "${CERT_CHANGED:-0}" = 1 ] && cert_reload; }
}

# ---- mode switch -------------------------------------------------------------
cert_mode() {
  need_root; cert_state_load
  local m="${1:-}"; [ $# -gt 0 ] && shift || true
  case "$m" in
    selfsigned|custom|fetch|push) CERT_MODE="$m";;
    "") echo "current mode: $CERT_MODE"; return 0;;
    *) die "mode must be one of: selfsigned custom fetch push";;
  esac
  while [ $# -gt 0 ]; do case "$1" in
    --cn) CERT_CN="$2"; shift;; --san) CERT_SANS="$2"; shift;; --days) CERT_DAYS="$2"; shift;;
    --source) CERT_FETCH_SOURCE="$2"; shift;; --fetch-cert) CERT_FETCH_CERT="$2"; shift;; --fetch-key-name) CERT_FETCH_KEY="$2"; shift;;
    --user) CERT_PUSH_USER="$2"; shift;; --from) CERT_PUSH_FROM="$2"; shift;;
    *) warn "unknown option: $1";; esac; shift; done
  cert_state_save
  info "CERT_MODE set to $CERT_MODE"
  ensure_cert && { [ "${CERT_CHANGED:-0}" = 1 ] && cert_reload || info "certificate already current"; }
  ensure_cert_units
}

# ---- status ------------------------------------------------------------------
cert_status() {
  cert_state_load
  echo "mode: $CERT_MODE"
  case "$CERT_MODE" in
    fetch) echo "  fetch source: ${CERT_FETCH_SOURCE:-<unset>} (${CERT_FETCH_CERT}, ${CERT_FETCH_KEY})"
           [ -f "$FETCH_KEY" ] && echo "  fetch key: $FETCH_KEY.pub present" || echo "  fetch key: not created (cert fetch-key)";;
    push)  echo "  push user: $CERT_PUSH_USER${CERT_PUSH_FROM:+ (from $CERT_PUSH_FROM)}"
           id "$CERT_PUSH_USER" >/dev/null 2>&1 && echo "  push receiver: configured" || echo "  push receiver: not set up (cert push-setup)"
           { [ -s "$PUSH_DIR/fullchain.pem" ] && echo "  pushed cert: present in $PUSH_DIR"; } || true;;
  esac
  local c="$TLSDIR/cert.pem"
  [ -s "$c" ] || { echo "deployed: none at $c"; return 0; }
  command -v openssl >/dev/null 2>&1 || { echo "deployed: $c (openssl unavailable)"; return 0; }
  echo "deployed: $c"
  openssl x509 -in "$c" -noout -subject -issuer -dates 2>/dev/null | sed 's/^/  /'
  openssl x509 -in "$c" -noout -ext subjectAltName 2>/dev/null | grep -v 'X509v3' | sed 's/^ */  SAN: /'
  local s i; s="$(openssl x509 -in "$c" -noout -subject 2>/dev/null)"; i="$(openssl x509 -in "$c" -noout -issuer 2>/dev/null)"
  [ "${s#subject*=}" = "${i#issuer*=}" ] && echo "  type: self-signed" || echo "  type: CA-signed"
  local end es now days; end="$(openssl x509 -in "$c" -noout -enddate 2>/dev/null | cut -d= -f2)"
  es="$(date -d "$end" +%s 2>/dev/null || echo "")"; now="$(date +%s)"
  [ -n "$es" ] && { days=$(( (es-now)/86400 )); echo "  expires in: $days day(s)"; [ "$days" -lt 14 ] && warn "certificate expires soon."; }
  cert_key_matches "$c" "$TLSDIR/key.pem" && echo "  key matches cert: yes" || warn "key does NOT match the certificate"
}

# ---- systemd units -----------------------------------------------------------
ensure_cert_units() {
  in_container && return 0   # the in-container scheduler refreshes the cert, not systemd
  command -v systemctl >/dev/null 2>&1 || return 0
  atomic_write /etc/systemd/system/alert-cert-refresh.service 0644 <<EOF
[Unit]
Description=syslog-alert-router: refresh the TLS certificate
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$MAIN_SBIN cert refresh
EOF
  atomic_write /etc/systemd/system/alert-cert-refresh.timer 0644 <<EOF
[Unit]
Description=syslog-alert-router: refresh the TLS certificate daily
[Timer]
OnCalendar=*-*-* 04:27:00
RandomizedDelaySec=30min
Persistent=true
[Install]
WantedBy=timers.target
EOF
  atomic_write /etc/systemd/system/alert-cert-watch.service 0644 <<EOF
[Unit]
Description=syslog-alert-router: apply an externally-changed TLS cert
[Service]
Type=oneshot
ExecStart=$MAIN_SBIN cert reload-hook
EOF
  atomic_write /etc/systemd/system/alert-cert-watch.path 0644 <<EOF
[Unit]
Description=syslog-alert-router: watch the deployed TLS cert for changes
[Path]
PathChanged=$TLSDIR/cert.pem
PathChanged=$TLSDIR/key.pem
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable --now alert-cert-refresh.timer >/dev/null 2>&1 || true
  systemctl enable --now alert-cert-watch.path >/dev/null 2>&1 || true
}

# Entry used on install/regen: initialise state, dirs, units, and deploy a cert.
ensure_tls_cert() {
  cert_state_init
  mkdir -p "$PUSH_DIR" "$FETCH_DIR" "$CUSTOM_DIR"; chmod 700 "$PUSH_DIR" "$FETCH_DIR" "$CUSTOM_DIR" 2>/dev/null || true
  if ! command -v openssl >/dev/null 2>&1; then
    warn "openssl missing; TLS listener will not start until $TLSDIR/{cert,key}.pem exist."; return 1
  fi
  ensure_cert
  ensure_cert_units
  return 0
}

# Read pasted PEM from stdin until a line containing only a single dot.
# Paste a block from the terminal, ending on: a line "END", Ctrl-D (EOF), a line
# matching STOP_REGEX, or -- the reliable fallback -- 3s of silence once input has
# started (a terminal paste lands as one burst). CR stripped; echo off when hidden.
# _read_paste OUT [hidden] [stop_regex]
_read_paste() {
  local out=$1 hid=${2:-0} stop=${3:-} line n=0 rc stty_save=""
  local -a ro
  : >"$out"
  # Non-canonical: a final line without a newline is still delivered (not left in
  # the tty buffer to become the next prompt's answer).
  if [ -t 0 ]; then stty_save=$(stty -g 2>/dev/null || true); stty -icanon -echoctl min 1 time 0 2>/dev/null || true; fi
  while :; do
    # First read waits indefinitely for the paste to start; later reads time out
    # after 3s of silence, so input ALWAYS ends even if no terminator is seen.
    ro=(-r); [ "$hid" = 1 ] && ro+=(-s); [ "$n" -gt 0 ] && ro+=(-t 3)
    line=""; rc=0
    IFS= read "${ro[@]}" line || rc=$?
    line=${line%$'\r'}
    if [ "$rc" != 0 ]; then
      if [ -n "$line" ] && [ "$line" != END ] && [ "$line" != end ]; then printf '%s\n' "$line" >>"$out"; [ -t 0 ] && echo; fi
      break
    fi
    if [ "$line" = END ] || [ "$line" = end ]; then break; fi
    printf '%s\n' "$line" >>"$out"; n=$((n + 1))
    if [ -n "$stop" ] && printf '%s' "$line" | grep -qE -- "$stop"; then break; fi
  done
  [ -n "$stty_save" ] && stty "$stty_save" 2>/dev/null || true
  [ "$hid" = 1 ] && echo
  local body; body=$(cat "$out")            # trim trailing blank lines
  if [ -n "$body" ]; then printf '%s\n' "$body" >"$out"; else : >"$out"; fi
  return 0
}

# _read_pem KIND OUT -- cert: the whole chain (visible). key: ONE private key, HIDDEN.
# Both end 3s after the paste; the key also breaks early on its -----END ...KEY----- line.
_read_pem() {
  local kind=$1 out=$2 ends
  if [ "$kind" = cert ]; then
    info "Paste the certificate chain (leaf + any intermediates). Ends 3s after the paste,"
    info "or type END / press Ctrl-D:"
    _read_paste "$out" 0
    ends=$(grep -c -- '-----END CERTIFICATE-----' "$out" 2>/dev/null || true)
    [ "${ends:-0}" -gt 0 ] || { err "no -----BEGIN/END CERTIFICATE----- block found in the pasted text"; return 1; }
    info "Read ${ends} certificate(s)."
    return 0
  fi
  info "Paste the PRIVATE KEY (input is hidden; ends 3s after the paste, or END / Ctrl-D):"
  _read_paste "$out" 1 '-----END .*PRIVATE KEY-----[[:space:]]*$'
  grep -qE -- '-----BEGIN .*PRIVATE KEY-----' "$out" || { err "no private key block found in the pasted text"; return 1; }
  info "Read the private key."
  return 0
}

cmd_cert() {
  local sub="${1:-status}"; [ $# -gt 0 ] && shift || true
  case "$sub" in
    status)       cert_status;;
    mode)         cert_mode "$@";;
    self-signed)  cert_self_signed "$@";;
    import)       cert_import "$@";;
    fetch)        need_root; ensure_cert_units; cert_state_load; [ "$CERT_MODE" = fetch ] || warn "CERT_MODE is $CERT_MODE; run 'cert mode fetch --source ...' first"; cert_fetch && cert_refresh;;
    fetch-key)    cert_fetch_key;;
    push-setup)   cert_push_setup "$@";;
    receive)      cert_receive;;
    refresh)      cert_refresh;;
    reload-hook)  need_root; cert_reload;;
    acme)         cert_acme "$@";;
    *) echo "usage: $0 cert {status|mode|self-signed|import|fetch|fetch-key|push-setup|refresh|acme} [options]";;
  esac
}

_menu_cert() {
  need_root; cert_state_load
  cert_status; echo
  echo "  mode is '$CERT_MODE'. choose an action:"
  echo "  m) change mode (selfsigned/custom/fetch/push)"
  echo "  s) regenerate self-signed    i) import cert/key FILES"
  echo "  t) paste cert/key TEXT       f) configure+run fetch (pull)"
  echo "  k) create/show fetch key     p) set up push receiver (SSH)"
  echo "  a) issue via ACME (acme.sh)  q) back"
  printf 'choose> '; read -r c
  case "$c" in
    m|M) local nm; printf 'mode [selfsigned/custom/fetch/push]> '; read -r nm; [ -n "$nm" ] && cert_mode "$nm";;
    s|S) local cn san; printf 'CN [blank=hostname]> '; read -r cn
         printf 'extra SAN entries (comma; DNS or IP)> '; read -r san
         cert_self_signed ${cn:+--cn "$cn"} ${san:+--san "$san"};;
    i|I) local cf kf ch; printf 'cert file> '; read -r cf; printf 'key file> '; read -r kf
         printf 'chain file (optional)> '; read -r ch
         [ -n "$cf" ] && [ -n "$kf" ] || { warn "cert file and key file are both required (use 't' to paste)"; return 0; }
         cert_import --cert "$cf" --key "$kf" ${ch:+--chain "$ch"};;
    t|T) local tc tk; tc="$(mktemp)"; tk="$(mktemp)"
         if _read_pem cert "$tc" && _read_pem key "$tk"; then cert_import --cert "$tc" --key "$tk"
         else warn "paste incomplete; cancelled."; fi
         rm -f "$tc" "$tk";;
    f|F) local src fc fk; printf 'fetch source (user@host:/path; blank to cancel)> '; read -r src
         [ -n "$src" ] || { warn "no source; cancelled."; return 0; }
         printf 'cert filename [fullchain.pem]> '; read -r fc; printf 'key filename [privkey.pem]> '; read -r fk
         cert_mode fetch --source "$src" ${fc:+--fetch-cert "$fc"} ${fk:+--fetch-key-name "$fk"}; cert_fetch && cert_refresh;;
    k|K) cert_fetch_key;;
    p|P) local frm; printf 'lock to deployer address/CIDR (optional)> '; read -r frm
         cert_push_setup ${frm:+--from "$frm"};;
    a|A) local d dns; printf 'domain (blank to cancel)> '; read -r d
         [ -n "$d" ] || { warn "no domain; cancelled."; return 0; }
         printf 'acme.sh DNS provider (e.g. dns_cf)> '; read -r dns
         [ -n "$dns" ] || { warn "no DNS provider; cancelled."; return 0; }
         cert_acme --domain "$d" --dns "$dns";;
    *) :;;
  esac
}

# Write the managed base syslog-ng.conf: our own listeners (s_net udp/tcp,
# s_net_tls 6514, s_local), local file logging, and a per-host network archive.
# Listener ports/toggles come from alerts.yaml settings (defaults below), so the
# whole thing stays driven by one file. The alert filter + dispatch path live in
# the generated conf.d fragment, included at the end -- not here.
write_base_syslogng() {
  local ver; ver="$(syslogng_version)"; [ -n "$ver" ] || ver="4.0"
  info "Writing managed $SYSLOGNG_CONF (@version $ver: listeners + archive)"
  backup "$SYSLOGNG_CONF"
  local tmp; tmp="$(mktemp "${SYSLOGNG_CONF}.tmp.XXXXXX")"
  ALERTS="$ALERTS" VER="$ver" TLSDIR="$TLSDIR" ARCHIVE_DIR="$ARCHIVE_DIR" CONFD="$CONFD" \
  python3 - > "$tmp" <<'PYBASE'
import os
ver = os.environ["VER"]; tlsdir = os.environ["TLSDIR"]
arch = os.environ["ARCHIVE_DIR"]; confd = os.environ["CONFD"]
alerts = os.environ.get("ALERTS", "")
s = {}
try:
    import yaml
    if alerts and os.path.exists(alerts):
        s = (yaml.safe_load(open(alerts, encoding="utf-8")) or {}).get("settings") or {}
except Exception:
    s = {}


def asbool(v, d):
    if v is None:
        return d
    return str(v).strip().lower() in ("1", "true", "yes", "on")


def asint(v, d):
    try:
        return int(v)
    except Exception:
        return d


udp = asint(s.get("listen_udp"), 514)
tcp = asint(s.get("listen_tcp"), 514)
tls = asint(s.get("listen_tls"), 6514)
local = asbool(s.get("listen_local"), True)
hl_fac = s.get("headerless_facility")     # e.g. syslog -> tag messages with no PRI/header
hl_pri = s.get("headerless_priority")     # e.g. emerg
hldef = ""
if hl_fac:
    hldef += " default-facility(%s)" % hl_fac
if hl_pri:
    hldef += " default-priority(%s)" % hl_pri
o = []
o.append("@version: %s" % ver)
o.append('@include "scl.conf"')
o.append("")
o.append("# Managed by syslog-alert-router.sh -- dedicated log/alert appliance.")
o.append("# Listener ports come from settings: in %s (re-run 'install' after changing)." % alerts)
o.append("# The alert filter + dispatch path are generated into conf.d/ (see 'regen').")
o.append("")
o.append("options {")
o.append("    chain-hostnames(off); keep-hostname(yes); use-dns(no); use-fqdn(no);")
o.append("    flush-lines(0); log-fifo-size(10000); stats(freq(0)); create-dirs(yes);")
o.append("};")
o.append("")
if local:
    o.append("source s_local { system(); internal(); };")
nets = []
if udp:
    nets.append('    network(transport("udp") port(%d)%s);' % (udp, hldef))
if tcp:
    nets.append('    network(transport("tcp") port(%d)%s);' % (tcp, hldef))
if nets:
    o.append("source s_net {")
    o.extend(nets)
    o.append("};")
if tls:
    o.append("source s_net_tls {")
    o.append('    network(transport("tls") port(%d)' % tls)
    o.append('        tls( key-file("%s/key.pem") cert-file("%s/cert.pem")' % (tlsdir, tlsdir))
    o.append("             peer-verify(optional-untrusted) ) );")
    o.append("};")
o.append("")
o.append("# Keep the box's own logs.")
o.append('destination d_local { file("/var/log/syslog"); };')
if local:
    o.append("log { source(s_local); destination(d_local); };")
o.append("")
o.append("# Mail relay (Postfix) activity in its own log for easy testing/auditing.")
o.append("filter f_mail { facility(mail); };")
o.append('destination d_mail { file("/var/log/mail.log"); };')
if local:
    o.append("log { source(s_local); filter(f_mail); destination(d_mail); };")
o.append("")
if asbool(s.get("archive_enable"), True):
    a_root = (s.get("archive_root") or arch).rstrip("/")
    a_sub = s.get("archive_subpath") or "$YEAR/$MONTH/$DAY/$HOST/$HOUR-syslog.log"
    a_tpl = s.get("archive_template")
    if a_tpl is None:
        a_tpl = "slogtime=$ISODATE host=$HOST $MESSAGE\\n"   # default line format
    elif a_tpl in ("", "default", "raw"):
        a_tpl = None                                          # syslog-ng native format
    a_perm = s.get("archive_perm");  a_perm = "0644" if a_perm is None else a_perm
    a_dperm = s.get("archive_dir_perm"); a_dperm = "0775" if a_dperm is None else a_dperm
    a_owner = s.get("archive_owner"); a_owner = "root" if a_owner is None else a_owner
    a_group = s.get("archive_group"); a_group = "root" if a_group is None else a_group
    a_fifo = s.get("archive_fifo_size"); a_fifo = "10" if a_fifo is None else a_fifo
    opts = ['    create-dirs(yes)']
    if a_tpl:
        opts.append('    template("%s") template-escape(no)' % a_tpl)
    if a_perm:
        opts.append('    perm(%s)' % a_perm)
    if a_dperm:
        opts.append('    dir-perm(%s)' % a_dperm)
    if a_owner:
        opts.append('    owner("%s")' % a_owner)
    if a_group:
        opts.append('    group("%s")' % a_group)
    if a_fifo:
        opts.append('    log-fifo-size(%s)' % a_fifo)
    opts.append('    flush-lines(0)')
    o.append("# Archive everything received over the network.")
    o.append("destination d_net_archive {")
    o.append('    file("%s/%s"' % (a_root, a_sub))
    o.append("\n".join(opts) + " );")
    o.append("};")
    netsrcs = []
    if nets:
        netsrcs.append("source(s_net);")
    if tls:
        netsrcs.append("source(s_net_tls);")
    if netsrcs:
        o.append("log { %s destination(d_net_archive); };" % " ".join(netsrcs))
    o.append("")
o.append('@include "%s/*.conf"' % confd)
o.append("")
print("\n".join(o))
PYBASE
  chmod 0644 "$tmp"; mv -f -- "$tmp" "$SYSLOGNG_CONF"
}

# Generate /usr/local/bin/alert-logmaint.sh + cron: the loglinks (today/yesterday
# symlinks + day-complete banner) and logclean (gzip + retention) behavior,
# parameterized from settings. Values are baked in at generation time, so re-run
# install/regen after changing archive_* settings.
write_logmaint() {
  local root comp del syms
  root="$(_settings_get archive_root)"; root="${root:-$ARCHIVE_DIR}"; root="${root%/}"
  comp="$(_settings_get archive_compress_after_days)"; comp="${comp:-1}"
  del="$(_settings_get archive_delete_after_days)";   del="${del:-90}"
  syms="$(_settings_get archive_symlinks)"
  case "$syms" in ""|1|true|True|yes|Yes|on|On) syms=true;; *) syms=false;; esac
  info "Writing log-maintenance script + cron (compress >${comp}d, delete >${del}d, symlinks=$syms)"
  {
    echo '#!/bin/sh'
    echo '# Generated by syslog-alert-router.sh -- do not edit (regenerate via install/regen).'
    echo "ROOT=\"$root\""
    echo "COMPRESS_AFTER=$comp"
    echo "DELETE_AFTER=$del"
    echo "SYMLINKS=$syms"
    cat <<'LOGMAINT_BODY'
case "$1" in
  links)
    [ "$SYMLINKS" = true ] || exit 0
    Y=$(date +%Y); M=$(date +%m); D=$(date +%d)
    rm -f "$ROOT/yesterday"
    [ -e "$ROOT/today" ] && mv "$ROOT/today" "$ROOT/yesterday"
    ln -sfn "$ROOT/$Y/$M/$D" "$ROOT/today"
    if [ -d "$ROOT/yesterday" ]; then
      find -L "$ROOT/yesterday" -type f -name '*.log' 2>/dev/null | while IFS= read -r f; do
        { echo "*******************************************************************"
          echo "*** DAY COMPLETE -- CHECK FOR NEW LOG FILES in $ROOT/$Y/$M/$D ***"
          echo "*******************************************************************"
        } >> "$f"
      done
    fi
    ;;
  clean)
    find "$ROOT" -type f -name '*.log'    -mtime +$COMPRESS_AFTER -exec gzip {} \; 2>/dev/null
    find "$ROOT" -type f -name '*.log.gz' -mtime +$DELETE_AFTER   -exec rm -f {} \; 2>/dev/null
    ;;
  *) echo "usage: $0 {links|clean}" >&2; exit 2;;
esac
LOGMAINT_BODY
  } | atomic_write "$LOGMAINT" 0755
  atomic_write "$LOGMAINT_CRON" 0644 <<CRON
# Generated by syslog-alert-router.sh
SHELL=/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
5  0 * * * root $LOGMAINT links
30 0 * * * root $LOGMAINT clean
CRON
}

_syslogng_journal() {
  command -v journalctl >/dev/null 2>&1 || return 0
  err "Recent syslog-ng log:"
  journalctl -xeu syslog-ng.service --no-pager -n 20 2>/dev/null | sed 's/^/    /' || true
}

# Graceful config reload (for filter-only changes). Returns non-zero on failure
# and does NOT escalate to a restart, so a working daemon is never taken down.
reload_syslogng() {
  if command -v syslog-ng-ctl >/dev/null 2>&1; then
    info "Reloading syslog-ng (syslog-ng-ctl reload)"
    if syslog-ng-ctl reload; then return 0; fi
    warn "syslog-ng-ctl reload failed."
  fi
  if command -v systemctl >/dev/null 2>&1; then
    info "Reloading syslog-ng (systemctl reload)"
    if systemctl reload syslog-ng; then return 0; fi
    err "syslog-ng reload FAILED. The previous config is likely still running."
    _syslogng_journal
    return 1
  fi
  warn "No reload mechanism found; reload syslog-ng manually."
  return 1
}

# Full restart (needed after dispatcher code changes, since syslog-ng keeps
# program() children across a reload). Verifies the service comes back.
restart_syslogng() {
  if command -v systemctl >/dev/null 2>&1; then
    info "Restarting syslog-ng (loads updated dispatcher code)"
    if systemctl restart syslog-ng && systemctl is-active --quiet syslog-ng; then
      return 0
    fi
    err "syslog-ng FAILED to restart and may be down."
    _syslogng_journal
    return 1
  elif command -v syslog-ng-ctl >/dev/null 2>&1; then
    info "Reloading syslog-ng and respawning dispatcher"
    syslog-ng-ctl reload && pkill -f "$DISPATCH" 2>/dev/null || true
    return 0
  fi
  warn "Restart syslog-ng manually so the dispatcher loads the new code."
  return 1
}

ensure_secrets_dir() {
  mkdir -p "$SECRETS"; chmod 0700 "$SECRETS"
  command -v chown >/dev/null 2>&1 && chown root:root "$SECRETS" 2>/dev/null || true
}

# Prompt twice (silently) and write a 0600 secret. Prints the file path on stdout;
# all prompts go to stderr so the path is the only thing captured.
write_secret() {
  local name="$1" p1 p2 path="$SECRETS/$1.pw"
  ensure_secrets_dir
  printf 'password> ' >&2; read -rs p1; printf '\n' >&2
  printf 'confirm > ' >&2; read -rs p2; printf '\n' >&2
  [ -n "$p1" ] || { echo "empty password" >&2; return 1; }
  [ "$p1" = "$p2" ] || { echo "passwords do not match" >&2; return 1; }
  ( umask 077; printf '%s' "$p1" > "$path" ); chmod 0600 "$path"
  echo "$path"
}

# =============================================================================
# write code (always overwrite, with backup)
# =============================================================================
write_code() {
  info "Installing code: alertlib + dispatcher + sweeper"
  backup "$ALERTLIB"
  atomic_write "$ALERTLIB" 0644 <<'__ALERTLIB_PY__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
alertlib.py -- shared helpers for the syslog alert framework.

Used by alert-dispatcher.py (event-driven, fed by syslog-ng) and
alert-sweeper.py (time-driven, run from cron for escalation + digests).

Dependencies: PyYAML (python3-yaml). Everything else is stdlib.
"""
import os
import re
import ssl
import time
import html
import sqlite3
import logging
import smtplib
import subprocess
from logging.handlers import RotatingFileHandler
from email.message import EmailMessage

try:
    import yaml
except ImportError:  # surfaced with a clear message by callers
    yaml = None

__version__ = "3.30.1"

CONFIG_DIR = os.environ.get("ALERT_CONFIG_DIR", "/etc/alerts/config")
TEMPLATE_DIR = os.environ.get("ALERT_TEMPLATE_DIR", "/etc/alerts/templates")
DB_PATH = os.environ.get("ALERT_DB", "/var/lib/alerts/alerts.db")
ALERTS_YAML = os.path.join(CONFIG_DIR, "alerts.yaml")
RECIPIENTS_YAML = os.path.join(CONFIG_DIR, "recipients.yaml")
RELAYS_YAML = os.path.join(CONFIG_DIR, "relays.yaml")
SECRETS_DIR = os.environ.get("ALERT_SECRETS_DIR", "/etc/alerts/secrets")

h = html.escape  # short alias for code-built HTML

DEFAULT_SETTINGS = {
    "from": "monitor@syslog.certifiedgeeks.net",
    "sendmail": "/usr/sbin/sendmail",
    "dedup_window_sec": 3600,     # suppress identical signature within this window
    "digest_interval_sec": 3600,  # how often the sweeper flushes the digest queue
    "active_grace_sec": 900,      # gap after which a recurrence is a NEW episode
    "prune_after_sec": 604800,    # drop dedup rows untouched for this long (7d)
    "subject_max": 200,
    "body_max": 16000,
    "send_timeout": 20,
    "match_mode": "first",        # "first" = one rule per line; "all" = every match
}

DURATION_KEYS = ("dedup_window_sec", "digest_interval_sec", "active_grace_sec",
                 "prune_after_sec", "send_timeout")


def parse_duration(v):
    """Accept int seconds or strings like '30m', '4h', '7d', '90s'."""
    if isinstance(v, (int, float)):
        return int(v)
    s = str(v).strip().lower()
    m = re.match(r"^(\d+)\s*([smhd]?)$", s)
    if not m:
        raise ValueError("bad duration: %r" % v)
    return int(m.group(1)) * {"s": 1, "m": 60, "h": 3600, "d": 86400}[m.group(2) or "s"]


def hdr_safe(s, maxlen=998):
    """Strip CR/LF (header-injection guard) and clamp length."""
    return re.sub(r"[\r\n]+", " ", str(s)).strip()[:maxlen]


_VAR = re.compile(r"\{\{\s*(\w+)\s*\}\}")


def render(tpl, ctx, escape=False):
    """Minimal {{ var }} substitution. HTML values auto-escaped when escape=True."""
    def repl(m):
        val = str(ctx.get(m.group(1), ""))
        return html.escape(val) if escape else val
    return _VAR.sub(repl, tpl)


def load_template(base, ext):
    """Return template text for <base>.<ext>, falling back to generic.<ext>."""
    for cand in (base, "generic"):
        p = os.path.join(TEMPLATE_DIR, "%s.%s" % (cand, ext))
        if os.path.isfile(p):
            with open(p, encoding="utf-8") as f:
                return f.read()
    return None


class Alert:
    __slots__ = ("name", "rx", "program", "program_exclude", "host_rx", "host_exclude",
                 "template", "recipients", "severity",
                 "subject", "dedup_window", "digest", "stop", "escalation_after",
                 "escalation_group", "dedup_key", "relay_chain")

    def __init__(self, name, a, settings):
        self.name = name
        self.rx = re.compile(a["regex"], re.IGNORECASE)
        self.program = re.compile(a["program"], re.IGNORECASE) if a.get("program") else None
        self.program_exclude = re.compile(a["program_exclude"], re.IGNORECASE) if a.get("program_exclude") else None
        self.host_rx = re.compile(a["host"], re.IGNORECASE) if a.get("host") else None
        self.host_exclude = re.compile(a["host_exclude"], re.IGNORECASE) if a.get("host_exclude") else None
        tpl = str(a.get("template", name.lower()))
        if tpl.endswith((".txt", ".html")):
            tpl = tpl.rsplit(".", 1)[0]
        self.template = tpl
        self.recipients = a.get("recipients", [])
        self.severity = str(a.get("severity", "info"))
        self.subject = a.get("subject", "[{{severity}}] {{alert}} on {{host}}")
        self.dedup_window = parse_duration(a["dedup_window"]) if "dedup_window" in a \
            else settings["dedup_window_sec"]
        self.digest = bool(a.get("digest", False))
        self.stop = bool(a.get("stop", False))
        self.escalation_after = parse_duration(a["escalation_after"]) if a.get("escalation_after") else None
        self.escalation_group = a.get("escalation_group")
        self.dedup_key = re.compile(a["dedup_key"]) if a.get("dedup_key") else None
        # optional per-alert relay override: 'relay: name' or 'relays: [a, b]'
        if a.get("relays"):
            self.relay_chain = list(a["relays"])
        elif a.get("relay"):
            self.relay_chain = [a["relay"]]
        else:
            self.relay_chain = None

    def signature(self, host, message):
        key = "%s:%s" % (self.name, host)
        if self.dedup_key:
            m = self.dedup_key.search(message)
            if m:
                key += ":" + (m.group(1) if m.groups() else m.group(0))
        return key


def load_config():
    """Parse YAML config -> (settings, [Alert], groups). Raises on error."""
    if yaml is None:
        raise RuntimeError("PyYAML not installed (apt install python3-yaml)")
    with open(ALERTS_YAML, encoding="utf-8") as f:
        doc = yaml.safe_load(f) or {}
    settings = dict(DEFAULT_SETTINGS)
    settings.update(doc.get("settings") or {})
    for k in DURATION_KEYS:
        settings[k] = parse_duration(settings[k])
    settings["subject_max"] = int(settings["subject_max"])
    settings["body_max"] = int(settings["body_max"])

    alerts = []
    for name, a in (doc.get("alerts") or {}).items():
        if not isinstance(a, dict) or "regex" not in a:
            raise ValueError("alert %r missing 'regex'" % name)
        try:
            alerts.append(Alert(name, a, settings))
        except re.error as e:
            raise ValueError("alert %r bad regex: %s" % (name, e))
    if not alerts:
        raise ValueError("no alerts defined")

    with open(RECIPIENTS_YAML, encoding="utf-8") as f:
        rdoc = yaml.safe_load(f) or {}
    groups = rdoc.get("groups") or {}
    return settings, alerts, groups


def resolve_recipients(spec, groups):
    """Resolve a group name or list of group names to a deduped email list."""
    names = [spec] if isinstance(spec, str) else list(spec or [])
    seen, out = set(), []
    for n in names:
        for e in (groups.get(n) or []):
            if e not in seen:
                seen.add(e)
                out.append(e)
    return out


ARCHIVE_ROOT_DEFAULT = os.environ.get("ALERT_ARCHIVE_DIR", "/logs")
LOG_DIR = os.environ.get("ALERT_LOG_DIR", "/var/log/alerts")
BACKUP_DIR = os.environ.get("ALERT_BACKUP_DIR", "/var/backups/alerts")


def disk_status(paths=None, warn_pct=10):
    """Usage of the app's data filesystems, deduped by device.

    Returns {"warn_pct", "low", "worst", "filesystems":[...]} where each entry is
    {"path","total","used","free","pct_free","pct_used"} with sizes in bytes.
    "low" is true when any watched filesystem has <= warn_pct percent free.
    """
    if paths is None:
        arch = ARCHIVE_ROOT_DEFAULT
        try:
            arch = (load_config()[0].get("archive_root") or arch)
        except Exception:
            pass
        paths = [arch, os.path.dirname(DB_PATH) or "/", LOG_DIR,
                 BACKUP_DIR, CONFIG_DIR, "/"]
    seen, fslist = set(), []
    for p in paths:
        try:
            st = os.statvfs(p)
            devid = os.stat(p).st_dev
        except OSError:
            continue
        if devid in seen:
            continue
        seen.add(devid)
        total = st.f_blocks * st.f_frsize
        if total <= 0:
            continue
        free = st.f_bavail * st.f_frsize
        pct_free = round(free * 100.0 / total, 1)
        fslist.append({"path": p, "total": total, "used": total - free,
                       "free": free, "pct_free": pct_free,
                       "pct_used": round(100.0 - pct_free, 1)})
    worst = min(fslist, key=lambda f: f["pct_free"]) if fslist else None
    return {"warn_pct": warn_pct, "low": bool(worst and worst["pct_free"] <= warn_pct),
            "worst": worst, "filesystems": fslist}


def db_connect(path=DB_PATH):
    d = os.path.dirname(path)
    if d:
        os.makedirs(d, exist_ok=True)
    con = sqlite3.connect(path, timeout=10)
    con.row_factory = sqlite3.Row
    con.execute("PRAGMA journal_mode=WAL")
    con.execute("PRAGMA busy_timeout=5000")
    con.executescript("""
    CREATE TABLE IF NOT EXISTS dedup (
        signature  TEXT PRIMARY KEY,
        alert      TEXT NOT NULL,
        host       TEXT NOT NULL,
        first_seen INTEGER NOT NULL,
        last_seen  INTEGER NOT NULL,
        last_sent  INTEGER,
        count      INTEGER NOT NULL DEFAULT 0,
        escalated  INTEGER NOT NULL DEFAULT 0,
        sample_msg TEXT,
        level      TEXT
    );
    CREATE TABLE IF NOT EXISTS digest_queue (
        id      INTEGER PRIMARY KEY AUTOINCREMENT,
        grp     TEXT NOT NULL,
        alert   TEXT NOT NULL,
        host    TEXT NOT NULL,
        ts      INTEGER NOT NULL,
        message TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT);
    """)
    con.commit()
    return con


def setup_logging(path, level="INFO"):
    log = logging.getLogger(path)
    if log.handlers:
        return log
    log.setLevel(getattr(logging, str(level).upper(), logging.INFO))
    try:
        d = os.path.dirname(path)
        if d:
            os.makedirs(d, exist_ok=True)
        handler = RotatingFileHandler(path, maxBytes=1_048_576, backupCount=5)
    except Exception:
        handler = logging.StreamHandler()
    handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(message)s"))
    log.addHandler(handler)
    return log


def load_relays():
    """Return (order:list, defs:dict). Empty -> caller falls back to local sendmail."""
    if not os.path.exists(RELAYS_YAML):
        return [], {}
    if yaml is None:
        raise RuntimeError("PyYAML not installed (apt install python3-yaml)")
    doc = yaml.safe_load(open(RELAYS_YAML, encoding="utf-8")) or {}
    r = doc.get("relays") or {}
    return list(r.get("order") or []), dict(r.get("defs") or {})


def load_relay_groups():
    """Return relay groups: {name: {'mode': 'all'|'failover', 'members': [...]}}.

    A member is a relay name, another '@group' reference, or a list of relay
    names forming a nested failover slot. Empty dict if none are defined.
    """
    if not os.path.exists(RELAYS_YAML):
        return {}
    if yaml is None:
        raise RuntimeError("PyYAML not installed (apt install python3-yaml)")
    doc = yaml.safe_load(open(RELAYS_YAML, encoding="utf-8")) or {}
    return dict((doc.get("relays") or {}).get("groups") or {})


def _read_secret(relay, log=None):
    """Fetch a relay password without ever logging it. secret_cmd > secret_file."""
    cmd = relay.get("secret_cmd")
    if cmd:
        out = subprocess.run(cmd, shell=True, capture_output=True, timeout=10)
        if out.returncode != 0:
            raise RuntimeError("secret_cmd exited %s" % out.returncode)
        return out.stdout.decode("utf-8", "replace").strip("\r\n")
    sf = relay.get("secret_file")
    if sf:
        st = os.stat(sf)
        if (st.st_mode & 0o077) and log:
            log.warning("secret_file %s is group/other-readable; chmod 600 it", sf)
        with open(sf, encoding="utf-8") as f:
            return f.read().strip("\r\n")
    raise RuntimeError("auth enabled but no secret_file/secret_cmd configured")


def build_message(settings, to_list, subject, text_body, html_body=None, from_addr=None):
    msg = EmailMessage()
    msg["From"] = hdr_safe(from_addr or settings["from"], 256)
    msg["To"] = ", ".join(hdr_safe(t, 256) for t in to_list)
    msg["Subject"] = hdr_safe(subject, settings["subject_max"])
    msg.set_content(text_body[: settings["body_max"]])
    if html_body:
        msg.add_alternative(html_body[: settings["body_max"]], subtype="html")
    return msg


def _send_smtp(relay, settings, msg, to_list, log):
    host = relay["host"]
    port = int(relay.get("port", 25))
    sec = str(relay.get("security", "none")).lower()
    timeout = float(relay.get("timeout", settings["send_timeout"]))
    env_from = relay.get("from") or settings["from"]
    ctx = ssl.create_default_context()
    if relay.get("tls_verify", True) is False:
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
    if sec == "tls":
        server = smtplib.SMTP_SSL(host, port, timeout=timeout, context=ctx)
    else:
        server = smtplib.SMTP(host, port, timeout=timeout)
    try:
        server.ehlo()
        if sec == "starttls":
            server.starttls(context=ctx)
            server.ehlo()
        if relay.get("auth"):
            server.login(relay["user"], _read_secret(relay, log))
        server.send_message(msg, from_addr=env_from, to_addrs=list(to_list))
    finally:
        try:
            server.quit()
        except Exception:
            server.close()


def _send_sendmail(relay, settings, msg, to_list, log):
    sm = relay.get("sendmail", settings["sendmail"])
    frm = relay.get("from") or settings["from"]
    subprocess.run([sm, "-t", "-oi", "-f", frm], input=msg.as_bytes(),
                   timeout=settings["send_timeout"], check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)


# Apprise notify-type by alert severity (anything else -> INFO).
_APPRISE_TYPE = {"critical": "failure", "high": "warning",
                 "medium": "warning", "warning": "warning"}


def _redact_url(u):
    """Scheme + host only, so a token in a URL never reaches the log."""
    try:
        scheme, rest = u.split("://", 1)
        host = rest.split("@")[-1].split("/")[0] or "?"
        return "%s://%s%s/..." % (scheme, "...@" if "@" in rest else "", host)
    except Exception:
        return "(apprise url)"


def _send_apprise(relay, settings, subject, text_body, severity, log):
    """Deliver via Apprise: ntfy, Discord, Slack, Teams, Pushover, Telegram,
    generic JSON/form webhooks -- any Apprise URL scheme. Credentials stay out of
    relays.yaml: put {secret} in the URL and the token in the relay's secret file."""
    try:
        import apprise
    except ImportError:
        raise RuntimeError("apprise not installed "
                           "(apt install python3-apprise, or pip install apprise)")
    urls = relay.get("urls")
    if isinstance(urls, str):
        urls = [urls]
    if not urls and relay.get("url"):
        urls = [relay["url"]]
    if not urls:
        raise RuntimeError("apprise relay has no 'urls'")
    secret = _read_secret(relay, log) if any("{secret}" in u for u in urls) else None
    ap = apprise.Apprise()
    for u in urls:
        full = u.replace("{secret}", secret) if (secret and "{secret}" in u) else u
        if not ap.add(full):
            raise RuntimeError("apprise rejected url %s" % _redact_url(u))
    ntype = _APPRISE_TYPE.get(str(severity or "").lower(), "info")
    ok = ap.notify(title=subject, body=text_body, notify_type=ntype,
                   body_format="text")
    if not ok:
        raise RuntimeError("apprise delivery rejected by the target — check the "
                           "webhook/token is valid and that this host can reach the "
                           "service over the network")


def _send_one(name, relays, settings, subject, text_body, html_body, to_clean,
              severity, log):
    """Deliver to a single named relay. Returns (ok, detail)."""
    r = relays.get(name)
    if not r:
        return False, "%s:undefined" % name
    tx = str(r.get("transport", "smtp")).lower()
    try:
        if tx == "apprise":
            # Push/webhook target: no email envelope, no recipient list.
            _send_apprise(r, settings, subject, text_body, severity, log)
            return True, name
        # Build per relay so the relay's 'from' drives both the From: header
        # and the envelope sender (relays may use different identities).
        from_addr = r.get("from") or settings["from"]
        msg = build_message(settings, to_clean, subject, text_body, html_body, from_addr)
        if tx == "sendmail":
            _send_sendmail(r, settings, msg, to_clean, log)
        else:
            _send_smtp(r, settings, msg, to_clean, log)
        return True, name
    except Exception as e:
        em = str(e) or type(e).__name__
        if log:
            log.warning("relay %s failed: %s", name, e)  # never includes the secret
        return False, "%s: %s" % (name, em[:200])


def _run_plan(tokens, mode, relays, relay_groups, leaf, _seen=None, _depth=0):
    """Execute a delivery plan recursively.

    tokens      -- list of relay names, '@group' references, or nested lists
                   (a nested list is an implicit failover slot).
    mode        -- 'failover' (try in order, stop at the first success) or
                   'all' (fan out to every token; success if >=1 delivers).
    leaf(name)  -- callable that actually sends to one relay -> (ok, detail).

    Returns (ok, detail_string). Cycles and runaway nesting are guarded.
    """
    if _seen is None:
        _seen = set()
    if _depth > 12:
        return False, "relay nesting too deep"
    any_ok = False
    details = []
    for tok in tokens:
        if isinstance(tok, (list, tuple)):
            ok, d = _run_plan(list(tok), "failover", relays, relay_groups,
                              leaf, _seen, _depth + 1)
        elif isinstance(tok, str) and tok.startswith("@"):
            gname = tok[1:]
            g = relay_groups.get(gname)
            if gname in _seen:
                ok, d = False, "%s:cycle" % tok
            elif not isinstance(g, dict):
                ok, d = False, "%s:undefined-group" % tok
            else:
                gmode = "failover" if str(g.get("mode", "all")).lower() == "failover" else "all"
                ok, d = _run_plan(list(g.get("members") or []), gmode, relays,
                                  relay_groups, leaf, _seen | {gname}, _depth + 1)
                d = "@%s(%s)[%s]" % (gname, gmode, d)
        else:
            ok, d = leaf(str(tok))
        details.append(d)
        if ok:
            any_ok = True
            if mode == "failover":
                return True, d
    if mode == "failover":
        return False, "failover exhausted: " + "; ".join(details)
    return any_ok, "all: " + "; ".join(details)


def send_mail(settings, to_list, subject, text_body, html_body=None,
              relays=None, order=None, chain=None, log=None, severity="info",
              relay_groups=None):
    """Deliver an alert along a relay plan.

    The top-level token list (chain > order) is a FAILOVER chain for backward
    compatibility: tokens are tried in order and the first success stops it. A
    token may be an '@group' reference; a group with mode 'all' fans the alert
    out to every member at once (nested failover slots allowed), while mode
    'failover' tries its members in order. With no relays at all, fall back to
    the local sendmail binary so the no-relay case keeps working.
    """
    to_clean = [t for t in to_list if t]
    if not to_clean:
        return False, "no recipients"
    relays = dict(relays or {})
    relay_groups = dict(relay_groups or {})
    tokens = list(chain) if chain else list(order or [])
    if not tokens:
        tokens = ["__local__"]
        relays["__local__"] = {"transport": "sendmail", "sendmail": settings["sendmail"]}

    def leaf(name):
        return _send_one(name, relays, settings, subject, text_body, html_body,
                         to_clean, severity, log)

    return _run_plan(tokens, "failover", relays, relay_groups, leaf)


def describe_plan(tokens, relay_groups=None, _seen=None, _depth=0):
    """Human-readable expansion of a relay plan, for dry-run/diagnostics."""
    relay_groups = dict(relay_groups or {})
    if _seen is None:
        _seen = set()
    if _depth > 12:
        return "…"
    parts = []
    for tok in (tokens or []):
        if isinstance(tok, (list, tuple)):
            parts.append("(" + " → ".join(str(x) for x in tok) + ")")
        elif isinstance(tok, str) and tok.startswith("@"):
            gname = tok[1:]
            g = relay_groups.get(gname)
            if gname in _seen or not isinstance(g, dict):
                parts.append(tok)
            else:
                gmode = "all" if str(g.get("mode", "all")).lower() != "failover" else "failover"
                sep = " + " if gmode == "all" else " → "
                segs = []
                for m in (g.get("members") or []):
                    if isinstance(m, (list, tuple)):
                        segs.append("(" + " → ".join(str(x) for x in m) + ")")
                    else:
                        segs.append(str(m))
                parts.append("@%s{%s}" % (gname, sep.join(segs)))
        else:
            parts.append(str(tok))
    return " → ".join(parts) if parts else "(local sendmail)"
__ALERTLIB_PY__
  backup "$DISPATCH"
  atomic_write "$DISPATCH" 0755 <<'__DISPATCHER_PY__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
alert-dispatcher.py -- syslog-ng-fed alert classifier and notifier.

syslog-ng runs this as a program() destination and feeds one candidate
event per line, formatted as:   $ISODATE|$HOST|$PROGRAM|$MESSAGE
(split on the first 3 pipes; the message keeps any internal pipes).

Each line is classified against alerts.yaml; the first matching alert
decides template + recipient group. SQLite provides persistent dedup
(survives restarts) and tracks active episodes for the sweeper to
escalate. Digest-flagged alerts are queued, not emailed immediately.

Modes:
    (no args)        daemon: read stdin forever
    --check          validate config, print a summary, exit !=0 on error
    --test "MSG"     dry-run: show classification + rendered email (no send,
        [--host H]   no DB write)
        [--program P]
"""
import os
import sys
import time
import json
import argparse

sys.path.insert(0, os.environ.get("ALERT_LIB_DIR", "/usr/local/lib/alerts"))
import alertlib as A  # noqa: E402

LOG_FILE = os.environ.get("ALERT_DISPATCH_LOG", "/var/log/alerts/dispatcher.log")


def matches(alerts, host, program, message, mode="first"):
    """Return the alerts this line matches. In 'first' mode, at most one (the
    earliest in alerts.yaml order). In 'all' mode, every match in order, but an
    alert with stop:true halts evaluation after it (firewall-style)."""
    out = []
    for al in alerts:
        if al.program and not al.program.search(program or ""):
            continue
        if al.program_exclude and al.program_exclude.search(program or ""):
            continue
        if al.host_rx and not al.host_rx.search(host or ""):
            continue
        if al.host_exclude and al.host_exclude.search(host or ""):
            continue
        if al.rx.search(message):
            out.append(al)
            if mode == "first" or getattr(al, "stop", False):
                break
    return out


def build_ctx(al, t, host, program, message, count):
    return {
        "alert": al.name, "host": host, "time": t, "program": program,
        "message": message, "severity": al.severity, "level": al.severity,
        "count": str(count),
    }


def render_bodies(al, ctx, suppressed):
    text_tpl = A.load_template(al.template, "txt") \
        or "Alert: {{alert}}\nHost: {{host}}\nTime: {{time}}\n\n{{message}}\n"
    text = A.render(text_tpl, ctx, escape=False)
    if suppressed > 0:
        text = "[%d repeat(s) suppressed since last alert]\n\n%s" % (suppressed, text)
    html_tpl = A.load_template(al.template, "html")
    html_body = None
    if html_tpl:
        html_body = A.render(html_tpl, ctx, escape=True)
        if suppressed > 0:
            html_body = "<p><em>%d repeat(s) suppressed since last alert</em></p>\n%s" \
                % (suppressed, html_body)
    return text, html_body


def deliver(settings, groups, al, ctx, suppressed, log, relays, order, rgroups=None):
    subject = A.render(al.subject, ctx, escape=False)
    text, html_body = render_bodies(al, ctx, suppressed)
    to = A.resolve_recipients(al.recipients, groups)
    ok, used = A.send_mail(settings, to, subject, text, html_body,
                           relays=relays, order=order, chain=al.relay_chain, log=log,
                           severity=al.severity, relay_groups=rgroups)
    if ok:
        log.info("sent [%s] via %s -> %s : %s", al.name, used, ",".join(to), ctx["message"][:160])
    else:
        log.error("send failed [%s] -> %s : %s", al.name, ",".join(to), used)
    return ok


def process_one(con, settings, groups, al, log, t, host, program, message, relays, order, rgroups=None):
    now = int(time.time())
    sig = al.signature(host, message)
    cur = con.cursor()
    row = cur.execute("SELECT * FROM dedup WHERE signature=?", (sig,)).fetchone()

    if row is None:
        cur.execute(
            "INSERT INTO dedup(signature,alert,host,first_seen,last_seen,"
            "last_sent,count,escalated,sample_msg,level) "
            "VALUES(?,?,?,?,?,?,?,?,?,?)",
            (sig, al.name, host, now, now, None, 1, 0, message, al.severity))
        last_sent, count = None, 1
    elif (now - row["last_seen"]) > settings["active_grace_sec"]:
        # quiet for a while -> treat as a brand new episode
        cur.execute(
            "UPDATE dedup SET first_seen=?, last_seen=?, last_sent=NULL, count=1, "
            "escalated=0, sample_msg=? WHERE signature=?", (now, now, message, sig))
        last_sent, count = None, 1
    else:
        cur.execute(
            "UPDATE dedup SET last_seen=?, count=count+1, sample_msg=? WHERE signature=?",
            (now, message, sig))
        last_sent, count = row["last_sent"], row["count"] + 1

    # digest-flagged alerts never email immediately; they queue for the sweeper
    if al.digest:
        grp = al.recipients if isinstance(al.recipients, str) \
            else (al.recipients[0] if al.recipients else "")
        cur.execute("INSERT INTO digest_queue(grp,alert,host,ts,message) VALUES(?,?,?,?,?)",
                    (grp, al.name, host, now, message))
        con.commit()
        log.debug("queued digest [%s] %s", al.name, host)
        return

    # dedup suppression window
    if last_sent is not None and (now - last_sent) < al.dedup_window:
        con.commit()
        log.debug("suppressed [%s] %s", al.name, sig)
        return

    suppressed = count - 1  # occurrences accumulated since the last email
    ctx = build_ctx(al, t, host, program, message, count)
    deliver(settings, groups, al, ctx, suppressed, log, relays, order, rgroups)
    cur.execute("UPDATE dedup SET last_sent=?, count=0 WHERE signature=?", (now, sig))
    con.commit()


def handle(con, settings, groups, alerts, log, t, host, program, message, relays, order, rgroups=None):
    mode = str(settings.get("match_mode", "first")).lower()
    for al in matches(alerts, host, program, message, mode):
        process_one(con, settings, groups, al, log, t, host, program, message, relays, order, rgroups)


def parse_line(raw):
    parts = raw.rstrip("\n").split("|", 3)
    while len(parts) < 4:
        parts.append("")
    return parts[0], parts[1], parts[2], parts[3]


def daemon(log):
    settings, alerts, groups = A.load_config()
    order, relays = A.load_relays()
    rgroups = A.load_relay_groups()
    con = A.db_connect()
    log.info("dispatcher start: %d alerts, %d relay(s), %d group(s) [%s]",
             len(alerts), len(relays), len(rgroups), ",".join(order) or "local-sendmail")
    cfgs = (A.ALERTS_YAML, A.RECIPIENTS_YAML, A.RELAYS_YAML)
    mtime = max((os.path.getmtime(p) for p in cfgs if os.path.exists(p)), default=0.0)
    last_stat = 0.0
    for raw in iter(sys.stdin.readline, ""):
        try:
            now = time.time()
            if now - last_stat > 2.0:
                last_stat = now
                m = max((os.path.getmtime(p) for p in cfgs if os.path.exists(p)), default=0.0)
                if m != mtime:
                    mtime = m
                    try:
                        settings, alerts, groups = A.load_config()
                        order, relays = A.load_relays()
                        rgroups = A.load_relay_groups()
                        log.info("reloaded config: %d alerts, %d relay(s), %d group(s)",
                                 len(alerts), len(relays), len(rgroups))
                    except Exception as e:
                        log.error("config reload failed, keeping previous: %s", e)
            if not raw.strip():
                continue
            t, host, program, message = parse_line(raw)
            handle(con, settings, groups, alerts, log, t, host, program, message, relays, order, rgroups)
        except Exception:
            log.exception("error processing line")
    log.info("stdin closed; exiting")


def main(argv=None):
    ap = argparse.ArgumentParser(description="syslog alert dispatcher")
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--test", metavar="MSG")
    ap.add_argument("--host", default="test-host")
    ap.add_argument("--program", default="test")
    ap.add_argument("--classify", action="store_true",
                    help="read JSON [{host,program,message},...] from stdin; "
                         "print matches as JSON (no send, no dedup)")
    ap.add_argument("--fire", metavar="RULE",
                    help="actually deliver one alert for RULE through its real relay "
                         "plan (bypasses dedup and digest). LIVE SEND.")
    ap.add_argument("--message", default="", help="message body for --fire")
    ap.add_argument("--to", default="",
                    help="override recipient(s) for --fire (comma-separated); "
                         "default = the rule's own recipient group(s)")
    args = ap.parse_args(argv)

    if args.fire:
        settings, alerts, groups = A.load_config()
        order, relays = A.load_relays()
        rgroups = A.load_relay_groups()
        amap = {a.name: a for a in alerts}
        al = amap.get(args.fire)
        if not al:
            print(json.dumps({"ok": False, "err": "no such rule: %s" % args.fire}))
            return 2
        ctx = build_ctx(al, time.strftime("%Y-%m-%dT%H:%M:%S"),
                        args.host, args.program, args.message, 1)
        subject = A.render(al.subject, ctx, escape=False)
        text, html_body = render_bodies(al, ctx, 0)
        if args.to.strip():
            to = [t.strip() for t in args.to.split(",") if t.strip()]
        else:
            to = A.resolve_recipients(al.recipients, groups)
        if not to:
            print(json.dumps({"ok": False, "err": "rule has no recipients; set --to"}))
            return 2
        ok, used = A.send_mail(settings, to, subject, text, html_body,
                               relays=relays, order=order, chain=al.relay_chain,
                               log=None, severity=al.severity, relay_groups=rgroups)
        print(json.dumps({"ok": bool(ok), "rule": al.name, "to": to,
                          "plan": A.describe_plan(al.relay_chain or order, rgroups),
                          "detail": used}))
        return 0 if ok else 1

    if args.classify:
        settings, alerts, groups = A.load_config()
        order, relays = A.load_relays()
        rgroups = A.load_relay_groups()
        mode = str(settings.get("match_mode", "first")).lower()
        try:
            items = json.loads(sys.stdin.read() or "[]")
        except Exception as e:
            print(json.dumps({"ok": False, "err": "bad json: %s" % e}))
            return 2
        results = []
        for it in items:
            host = str(it.get("host", "") or "")
            prog = str(it.get("program", "") or "")
            msg = str(it.get("message", "") or "")
            rules = []
            for al in matches(alerts, host, prog, msg, mode):
                ctx = build_ctx(al, time.strftime("%Y-%m-%dT%H:%M:%S"), host, prog, msg, 1)
                rules.append({
                    "name": al.name, "severity": al.severity,
                    "recipients": A.resolve_recipients(al.recipients, groups),
                    "relay": A.describe_plan(al.relay_chain or order, rgroups),
                    "digest": bool(al.digest), "stop": bool(al.stop),
                    "subject": A.render(al.subject, ctx, escape=False),
                })
            results.append({"host": host, "program": prog, "message": msg, "matches": rules})
        print(json.dumps({"ok": True, "mode": mode, "results": results}))
        return 0

    if args.check:
        try:
            settings, alerts, groups = A.load_config()
            order, relays = A.load_relays()
        except Exception as e:
            print("INVALID: %s" % e, file=sys.stderr)
            return 2
        print("OK: %d alert(s), %d recipient group(s), %d relay(s)"
              % (len(alerts), len(groups), len(relays)))
        if relays:
            print("  relay order: %s" % (", ".join(order) or "(none set)"))
            for n, r in relays.items():
                t = str(r.get("transport", "smtp"))
                if t == "sendmail":
                    print("    %-12s sendmail %s" % (n, r.get("sendmail", "(default)")))
                else:
                    print("    %-12s smtp %s:%s %s auth=%s"
                          % (n, r.get("host"), r.get("port", 25),
                             r.get("security", "none"), bool(r.get("auth"))))
        else:
            print("  (no relays.yaml -> local sendmail fallback)")
        for al in alerts:
            extra = []
            if al.digest:
                extra.append("digest")
            if al.relay_chain:
                extra.append("relay=%s" % ">".join(al.relay_chain))
            if al.escalation_after:
                extra.append("escalate->%s@%ss" % (al.escalation_group, al.escalation_after))
            print("  %-16s sev=%-8s -> %s  tpl=%s %s"
                  % (al.name, al.severity, al.recipients, al.template, " ".join(extra)))
        return 0

    if args.test is not None:
        settings, alerts, groups = A.load_config()
        order, relays = A.load_relays()
        rgroups = A.load_relay_groups()
        mode = str(settings.get("match_mode", "first")).lower()
        ms = matches(alerts, args.host, args.program, args.test, mode)
        if not ms:
            print("NO MATCH (event would be ignored)")
            return 3
        print("match_mode=%s -> %d rule(s) matched%s\n"
              % (mode, len(ms), "" if mode == "all" or len(ms) == 1
                 else " (only the first fires; set match_mode: all for more)"))
        for al in ms:
            ctx = build_ctx(al, time.strftime("%Y-%m-%dT%H:%M:%S"),
                            args.host, args.program, args.test, 1)
            subject = A.hdr_safe(A.render(al.subject, ctx), settings["subject_max"])
            text, html_body = render_bodies(al, ctx, 0)
            to = A.resolve_recipients(al.recipients, groups)
            plan = A.describe_plan(al.relay_chain or order, rgroups)
            print("MATCH alert : %s (severity=%s, digest=%s%s)"
                  % (al.name, al.severity, al.digest, ", stop" if al.stop else ""))
            print("To          : %s" % ", ".join(to))
            print("Relay plan  : %s" % plan)
            print("Subject     : %s" % subject)
            print("--- text ---\n%s------------" % text)
            if html_body:
                print("(HTML alternative: %d bytes)" % len(html_body))
            print()
        return 0

    log = A.setup_logging(LOG_FILE, os.environ.get("ALERT_LOG_LEVEL", "INFO"))
    try:
        daemon(log)
    except Exception:
        log.exception("fatal")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
__DISPATCHER_PY__
  backup "$SWEEPER"
  atomic_write "$SWEEPER" 0755 <<'__SWEEPER_PY__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
alert-sweeper.py -- time-driven companion to the dispatcher.

Run from cron (default every 5 min). Reads the same SQLite state and:
  * Escalation: an alert whose episode has been active longer than its
    'escalation_after' and is still firing gets sent once to its
    'escalation_group'.
  * Digests: digest-queued events are flushed as one summary per recipient
    group, no more often than 'digest_interval_sec'.
  * Pruning: dedup rows untouched for 'prune_after_sec' are dropped.

The dispatcher cannot do these itself: it only wakes when a log line
arrives, and these are time-based actions.
"""
import os
import sys
import time

sys.path.insert(0, os.environ.get("ALERT_LIB_DIR", "/usr/local/lib/alerts"))
import alertlib as A  # noqa: E402

LOG_FILE = os.environ.get("ALERT_SWEEP_LOG", "/var/log/alerts/sweeper.log")


def do_escalations(con, settings, groups, amap, log, now, relays, order, rgroups=None):
    cur = con.cursor()
    for r in cur.execute("SELECT * FROM dedup WHERE escalated=0").fetchall():
        al = amap.get(r["alert"])
        if not al or not al.escalation_after or not al.escalation_group:
            continue
        active = (now - r["last_seen"]) <= settings["active_grace_sec"]
        old_enough = (now - r["first_seen"]) >= al.escalation_after
        if not (active and old_enough):
            continue
        mins = (now - r["first_seen"]) // 60
        ctx = {"alert": al.name, "host": r["host"], "severity": al.severity,
               "level": al.severity, "program": "", "count": str(r["count"]),
               "minutes": str(mins),
               "time": time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime(now)),
               "message": r["sample_msg"] or ""}
        subject = "[ESCALATION] %s on %s unresolved %d min" % (al.name, r["host"], mins)
        base_txt = A.load_template(al.template, "txt") or "{{message}}\n"
        text = ("ESCALATION: %s on %s has been active for %d minutes "
                "(%d occurrences).\n\n%s"
                % (al.name, r["host"], mins, r["count"], A.render(base_txt, ctx)))
        html_body = None
        base_html = A.load_template(al.template, "html")
        if base_html:
            html_body = ("<p style='color:#b00'><strong>ESCALATION</strong>: %s on %s "
                         "active for %d min (%d occurrences).</p>\n%s"
                         % (A.h(al.name), A.h(r["host"]), mins, r["count"],
                            A.render(base_html, ctx, escape=True)))
        to = A.resolve_recipients(al.escalation_group, groups)
        ok, used = A.send_mail(settings, to, subject, text, html_body,
                               relays=relays, order=order, chain=al.relay_chain, log=log,
                               relay_groups=rgroups)
        if ok:
            cur.execute("UPDATE dedup SET escalated=1 WHERE signature=?", (r["signature"],))
            log.info("escalated [%s] %s via %s -> %s", al.name, r["host"], used, ",".join(to))
        else:
            log.error("escalation send failed [%s] %s: %s", al.name, r["host"], used)
    con.commit()


def build_digest(grp, items, now):
    by_alert = {}
    for it in items:
        by_alert.setdefault(it["alert"], []).append(it)
    when = time.strftime("%Y-%m-%d %H:%M", time.localtime(now))
    tlines = ["Alert digest for group '%s' at %s" % (grp, when),
              "%d event(s) since the last digest.\n" % len(items)]
    hparts = ["<html><body style='font-family:sans-serif'>",
              "<h2>Alert digest: %s</h2>" % A.h(grp),
              "<p>%d event(s) since the last digest.</p>" % len(items)]
    for alert, lst in sorted(by_alert.items()):
        tlines.append("%s (%d):" % (alert, len(lst)))
        hparts.append("<h3>%s <small>(%d)</small></h3><ul>" % (A.h(alert), len(lst)))
        for it in lst:
            ts = time.strftime("%H:%M:%S", time.localtime(it["ts"]))
            tlines.append("  %s  %s  %s" % (ts, it["host"], it["message"]))
            hparts.append("<li><code>%s</code> <b>%s</b> &mdash; %s</li>"
                          % (ts, A.h(it["host"]), A.h(it["message"])))
        tlines.append("")
        hparts.append("</ul>")
    hparts.append("</body></html>")
    return "\n".join(tlines) + "\n", "\n".join(hparts)


def flush_digest(con, settings, groups, log, now, relays, order, rgroups=None):
    cur = con.cursor()
    row = cur.execute("SELECT v FROM meta WHERE k='last_digest'").fetchone()
    last_ts = int(row["v"]) if row else 0
    if now - last_ts < settings["digest_interval_sec"]:
        return
    items = cur.execute("SELECT * FROM digest_queue ORDER BY grp, alert, ts").fetchall()
    if items:
        by_grp = {}
        for it in items:
            by_grp.setdefault(it["grp"], []).append(it)
        for grp, lst in by_grp.items():
            text, html_body = build_digest(grp, lst, now)
            subject = "[DIGEST] %s: %d event(s)" % (grp, len(lst))
            to = A.resolve_recipients(grp, groups)
            ok, used = A.send_mail(settings, to, subject, text, html_body,
                                   relays=relays, order=order, log=log,
                                   relay_groups=rgroups)
            if ok:
                log.info("digest grp=%s items=%d via %s -> %s", grp, len(lst), used, ",".join(to))
            else:
                log.error("digest send failed grp=%s: %s", grp, used)
        cur.execute("DELETE FROM digest_queue")
    cur.execute("INSERT OR REPLACE INTO meta(k,v) VALUES('last_digest',?)", (str(now),))
    con.commit()


def prune(con, settings, log, now):
    cur = con.cursor()
    cur.execute("DELETE FROM dedup WHERE last_seen < ?", (now - settings["prune_after_sec"],))
    if cur.rowcount:
        log.info("pruned %d stale dedup row(s)", cur.rowcount)
    con.commit()


def main(argv=None):
    log = A.setup_logging(LOG_FILE)
    try:
        settings, alerts, groups = A.load_config()
    except Exception:
        log.exception("config load failed")
        return 2
    con = A.db_connect()
    now = int(time.time())
    amap = {a.name: a for a in alerts}
    order, relays = A.load_relays()
    rgroups = A.load_relay_groups()
    try:
        do_escalations(con, settings, groups, amap, log, now, relays, order, rgroups)
        flush_digest(con, settings, groups, log, now, relays, order, rgroups)
        prune(con, settings, log, now)
    finally:
        con.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
__SWEEPER_PY__
  backup "$ALERTRELAYS"
  atomic_write "$ALERTRELAYS" 0755 <<'__RELAYS_PY__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
alert-relays.py -- manage the relay definitions in relays.yaml.

This tool NEVER handles passwords. It only records relay definitions and a
reference (secret_file / secret_cmd) to where the secret lives. The menu in
syslog-alert-router.sh writes the actual 0600 secret file.

Subcommands:
    list
    show NAME
    add  --name N --transport smtp --host H [--port P] [--security none|starttls|tls]
         [--from ADDR] [--auth --user U --secret-file PATH | --secret-cmd CMD]
         [--tls-no-verify]
    add  --name N --transport sendmail [--sendmail PATH]
    add  --name N --transport apprise --urls "ntfy://host/topic,discord://id/token"
         [--secret-file PATH | --secret-cmd CMD]   (token for {secret} in a URL)
    del  NAME
    set-order N1,N2,...
    check
    group-list
    group-set --name N --mode all|failover --members "r1|r2, r3, @other"
    group-del NAME

Relay groups let a rule (or the default order) fan out to several relays at
once (mode 'all') or try them in order (mode 'failover'). A member may be a
single relay, a nested failover slot written 'a|b', or a reference to another
group written '@name'. Reference a group from a rule/default as the token
'@groupname'.
"""
import os
import re
import sys
import argparse

sys.path.insert(0, os.environ.get("ALERT_LIB_DIR", "/usr/local/lib/alerts"))
import alertlib as A  # noqa: E402
import yaml  # noqa: E402

NAME_RE = re.compile(r"^[A-Za-z0-9_-]+$")


def _load():
    if os.path.exists(A.RELAYS_YAML):
        doc = yaml.safe_load(open(A.RELAYS_YAML, encoding="utf-8")) or {}
    else:
        doc = {}
    doc.setdefault("relays", {})
    doc["relays"].setdefault("order", [])
    doc["relays"].setdefault("defs", {})
    return doc


def _save(doc):
    os.makedirs(os.path.dirname(A.RELAYS_YAML), exist_ok=True)
    tmp = A.RELAYS_YAML + ".tmp.%d" % os.getpid()
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("# Managed by alert-relays.py / syslog-alert-router.sh.\n")
        f.write("# Contains NO secrets -- only references (secret_file/secret_cmd).\n")
        yaml.safe_dump(doc, f, default_flow_style=False, sort_keys=False)
    os.chmod(tmp, 0o644)
    os.replace(tmp, A.RELAYS_YAML)


def cmd_list(a):
    doc = _load()
    order = doc["relays"]["order"]
    defs = doc["relays"]["defs"]
    print("Failover order: %s" % (", ".join(order) if order else "(none set)"))
    if not defs:
        print("  (no relays defined)")
    for n, r in defs.items():
        t = str(r.get("transport", "smtp"))
        if t == "sendmail":
            print("  %-14s sendmail  %s" % (n, r.get("sendmail", "(system default)")))
        elif t == "apprise":
            urls = r.get("urls") or ([r["url"]] if r.get("url") else [])
            schemes = ", ".join(u.split("://", 1)[0] for u in urls) or "(none)"
            sec = "  secret=" + (r.get("secret_file") or r.get("secret_cmd")) \
                if (r.get("secret_file") or r.get("secret_cmd")) else ""
            print("  %-14s apprise   %d target(s) [%s]%s" % (n, len(urls), schemes, sec))
        else:
            print("  %-14s smtp  %s:%s  %s  auth=%s%s"
                  % (n, r.get("host"), r.get("port", 25), r.get("security", "none"),
                     bool(r.get("auth")),
                     "  secret=" + (r.get("secret_file") or r.get("secret_cmd") or "?")
                     if r.get("auth") else ""))
    groups = doc["relays"].get("groups") or {}
    if groups:
        print("Relay groups:")
        for n, g in groups.items():
            print("  %-14s mode=%-8s %s" % (n, g.get("mode", "all"), _fmt_members(g.get("members"))))
    return 0


def cmd_show(a):
    doc = _load()
    r = doc["relays"]["defs"].get(a.name)
    if not r:
        print("no such relay: %s" % a.name, file=sys.stderr)
        return 1
    yaml.safe_dump({a.name: r}, sys.stdout, default_flow_style=False, sort_keys=False)
    return 0


def cmd_add(a):
    if not NAME_RE.match(a.name):
        print("invalid name (use letters/digits/_/-)", file=sys.stderr)
        return 2
    doc = _load()
    rel = {"transport": a.transport}
    if a.transport == "apprise":
        urls = [u.strip() for u in (a.urls or "").split(",") if u.strip()]
        if not urls:
            print("--urls required for apprise (comma-separated Apprise URLs)", file=sys.stderr)
            return 2
        rel["urls"] = urls
        if a.secret_cmd:
            rel["secret_cmd"] = a.secret_cmd
        elif a.secret_file:
            rel["secret_file"] = a.secret_file
    elif a.transport == "sendmail":
        if a.sendmail:
            rel["sendmail"] = a.sendmail
    else:
        if not a.host:
            print("--host required for smtp", file=sys.stderr)
            return 2
        rel["host"] = a.host
        rel["port"] = int(a.port)
        rel["security"] = a.security
        if a.from_addr:
            rel["from"] = a.from_addr
        if a.tls_no_verify:
            rel["tls_verify"] = False
        if a.auth:
            rel["auth"] = True
            if not a.user:
                print("--user required with --auth", file=sys.stderr)
                return 2
            rel["user"] = a.user
            if a.secret_cmd:
                rel["secret_cmd"] = a.secret_cmd
            elif a.secret_file:
                rel["secret_file"] = a.secret_file
            else:
                print("--auth needs --secret-file or --secret-cmd", file=sys.stderr)
                return 2
    doc["relays"]["defs"][a.name] = rel
    if a.name not in doc["relays"]["order"]:
        doc["relays"]["order"].append(a.name)
    _save(doc)
    print("saved relay %s" % a.name)
    return 0


def cmd_edit(a):
    """Merge-update an existing relay: only provided fields change; rest kept."""
    doc = _load()
    rel = doc["relays"]["defs"].get(a.name)
    if rel is None:
        print("no such relay: %s (use 'add' to create it)" % a.name, file=sys.stderr)
        return 1
    rel = dict(rel)
    if a.transport:
        rel["transport"] = a.transport
    if a.host is not None:
        rel["host"] = a.host
    if a.port is not None:
        rel["port"] = int(a.port)
    if a.security is not None:
        rel["security"] = a.security
    if a.from_addr is not None:
        rel.pop("from", None) if a.from_addr == "" else rel.__setitem__("from", a.from_addr)
    if a.sendmail is not None:
        rel["sendmail"] = a.sendmail
    if a.urls is not None:
        rel["urls"] = [u.strip() for u in a.urls.split(",") if u.strip()]
    if a.user is not None:
        rel["user"] = a.user
    if a.secret_file is not None:
        rel["secret_file"] = a.secret_file; rel.pop("secret_cmd", None)
    if a.secret_cmd is not None:
        rel["secret_cmd"] = a.secret_cmd; rel.pop("secret_file", None)
    if a.tls_verify == "on":
        rel.pop("tls_verify", None)
    elif a.tls_verify == "off":
        rel["tls_verify"] = False
    if a.auth == "on":
        rel["auth"] = True
        if not rel.get("user"):
            print("auth on but no user set; pass --user", file=sys.stderr)
            return 2
        if not (rel.get("secret_file") or rel.get("secret_cmd")):
            print("auth on but no secret_file/secret_cmd (set a password first)", file=sys.stderr)
            return 2
    elif a.auth == "off":
        rel["auth"] = False
    if str(rel.get("transport", "smtp")) == "smtp" and not rel.get("host"):
        print("smtp relay needs a host", file=sys.stderr)
        return 2
    if str(rel.get("transport")) == "apprise" and not rel.get("urls"):
        print("apprise relay needs --urls", file=sys.stderr)
        return 2
    doc["relays"]["defs"][a.name] = rel
    _save(doc)
    print("updated relay %s" % a.name)
    return 0


def cmd_del(a):
    doc = _load()
    if a.name in doc["relays"]["defs"]:
        del doc["relays"]["defs"][a.name]
    doc["relays"]["order"] = [n for n in doc["relays"]["order"] if n != a.name]
    _save(doc)
    print("removed relay %s" % a.name)
    return 0


def cmd_set_order(a):
    doc = _load()
    names = [s.strip() for s in a.order.split(",") if s.strip()]
    groups = doc["relays"].get("groups") or {}
    unknown = []
    for n in names:
        if n.startswith("@"):
            if n[1:] not in groups:
                unknown.append(n)
        elif n not in doc["relays"]["defs"]:
            unknown.append(n)
    if unknown:
        print("unknown relay(s)/group(s): %s" % ", ".join(unknown), file=sys.stderr)
        return 2
    doc["relays"]["order"] = names
    _save(doc)
    print("order: %s" % ", ".join(names))
    return 0


# --------------------------------------------------------------------------- #
# relay groups: fan-out ('all') and/or failover sets, referenced as @name
# --------------------------------------------------------------------------- #
def _parse_members(spec):
    """'a|b, c, @grp' -> [['a','b'], 'c', '@grp'] (a single-item slot collapses)."""
    members = []
    for part in (spec or "").split(","):
        part = part.strip()
        if not part:
            continue
        if "|" in part:
            chain = [p.strip() for p in part.split("|") if p.strip()]
            if chain:
                members.append(chain if len(chain) > 1 else chain[0])
        else:
            members.append(part)
    return members


def cmd_group_set(a):
    if not NAME_RE.match(a.name):
        print("invalid group name (use letters/digits/_/-)", file=sys.stderr)
        return 2
    doc = _load()
    defs = doc["relays"]["defs"]
    members = _parse_members(a.members)
    if not members:
        print("--members required (comma list; a|b = failover slot; @name = nested group)",
              file=sys.stderr)
        return 2
    bad = []
    for m in members:
        for n in (m if isinstance(m, list) else [m]):
            if n.startswith("@"):
                if n[1:] == a.name:
                    print("a group cannot reference itself", file=sys.stderr)
                    return 2
                if not NAME_RE.match(n[1:]):
                    bad.append(n)
            elif n not in defs:
                bad.append(n)
    if bad:
        print("unknown relay(s): %s (define the relay first)" % ", ".join(bad), file=sys.stderr)
        return 2
    mode = "failover" if a.mode == "failover" else "all"
    doc["relays"].setdefault("groups", {})[a.name] = {"mode": mode, "members": members}
    _save(doc)
    print("saved group %s (mode=%s, %d member(s))" % (a.name, mode, len(members)))
    return 0


def cmd_group_del(a):
    doc = _load()
    groups = doc["relays"].setdefault("groups", {})
    if a.name in groups:
        del groups[a.name]
    _save(doc)
    print("removed group %s" % a.name)
    return 0


def _fmt_members(members):
    out = []
    for m in (members or []):
        out.append("(" + "|".join(m) + ")" if isinstance(m, list) else str(m))
    return ", ".join(out)


def cmd_group_list(a):
    doc = _load()
    groups = doc["relays"].get("groups") or {}
    if not groups:
        print("(no relay groups defined)")
        return 0
    for n, g in groups.items():
        print("  %-14s mode=%-8s %s" % (n, g.get("mode", "all"), _fmt_members(g.get("members"))))
    return 0


def cmd_check(a):
    try:
        order, defs = A.load_relays()
        groups = A.load_relay_groups()
    except Exception as e:
        print("INVALID: %s" % e, file=sys.stderr)
        return 2
    for n in order:
        if n.startswith("@"):
            if n[1:] not in groups:
                print("WARN: order references undefined group %r" % n, file=sys.stderr)
        elif n not in defs:
            print("WARN: order references undefined relay %r" % n, file=sys.stderr)

    def _cycle(name, stack):
        if name in stack:
            return True
        g = groups.get(name)
        if not isinstance(g, dict):
            return False
        for m in (g.get("members") or []):
            for r in (m if isinstance(m, list) else [m]):
                if isinstance(r, str) and r.startswith("@") and _cycle(r[1:], stack | {name}):
                    return True
        return False

    for gname, g in groups.items():
        for m in (g.get("members") or []):
            for r in (m if isinstance(m, list) else [m]):
                if isinstance(r, str) and r.startswith("@"):
                    if r[1:] not in groups:
                        print("WARN: group %r references undefined group %r" % (gname, r),
                              file=sys.stderr)
                elif r not in defs:
                    print("WARN: group %r references undefined relay %r" % (gname, r),
                          file=sys.stderr)
        if _cycle(gname, set()):
            print("WARN: group %r has a reference cycle" % gname, file=sys.stderr)
    tail = (", %d group(s)" % len(groups)) if groups else ""
    print("OK: %d relay(s), order=%s%s" % (len(defs), ",".join(order) or "(none)", tail))
    return 0


def main(argv=None):
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("list")
    sp = sub.add_parser("show"); sp.add_argument("name")
    sp = sub.add_parser("add")
    sp.add_argument("--name", required=True)
    sp.add_argument("--transport", choices=["smtp", "sendmail", "apprise"], default="smtp")
    sp.add_argument("--host"); sp.add_argument("--port", default="25")
    sp.add_argument("--security", choices=["none", "starttls", "tls"], default="none")
    sp.add_argument("--from", dest="from_addr")
    sp.add_argument("--auth", action="store_true")
    sp.add_argument("--user")
    sp.add_argument("--secret-file", dest="secret_file")
    sp.add_argument("--secret-cmd", dest="secret_cmd")
    sp.add_argument("--tls-no-verify", dest="tls_no_verify", action="store_true")
    sp.add_argument("--sendmail")
    sp.add_argument("--urls", help="apprise: comma-separated Apprise URL(s)")
    sp = sub.add_parser("edit")
    sp.add_argument("--name", required=True)
    sp.add_argument("--transport", choices=["smtp", "sendmail", "apprise"])
    sp.add_argument("--host"); sp.add_argument("--port")
    sp.add_argument("--security", choices=["none", "starttls", "tls"])
    sp.add_argument("--from", dest="from_addr")
    sp.add_argument("--auth", choices=["on", "off"])
    sp.add_argument("--user")
    sp.add_argument("--secret-file", dest="secret_file")
    sp.add_argument("--secret-cmd", dest="secret_cmd")
    sp.add_argument("--tls-verify", choices=["on", "off"])
    sp.add_argument("--sendmail")
    sp.add_argument("--urls", help="apprise: comma-separated Apprise URL(s)")
    sp = sub.add_parser("del"); sp.add_argument("name")
    sp = sub.add_parser("set-order"); sp.add_argument("order")
    sub.add_parser("check")
    sub.add_parser("group-list")
    sp = sub.add_parser("group-set")
    sp.add_argument("--name", required=True)
    sp.add_argument("--mode", choices=["all", "failover"], default="all")
    sp.add_argument("--members", required=True,
                    help="comma list of relays; 'a|b' = failover slot; '@name' = nested group")
    sp = sub.add_parser("group-del"); sp.add_argument("name")
    a = p.parse_args(argv)
    return {
        "list": cmd_list, "show": cmd_show, "add": cmd_add, "edit": cmd_edit,
        "del": cmd_del, "set-order": cmd_set_order, "check": cmd_check,
        "group-list": cmd_group_list, "group-set": cmd_group_set,
        "group-del": cmd_group_del,
    }[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
__RELAYS_PY__
  backup "$ALERTRULES"
  atomic_write "$ALERTRULES" 0755 <<'__RULES_PY__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
alert-rules.py -- manage alert rules (alerts.yaml) and recipient groups
(recipients.yaml). Driven by the menu in syslog-alert-router.sh, but also
usable directly.

Per-alert routing: each alert names its own recipient group(s) and its own
relay (or relay failover chain). Run 'regen' after adding/removing an alert or
changing a regex (the coarse syslog-ng filter is generated from the regexes).

Subcommands:
    alerts                         list alerts
    alert-show NAME
    alert-set --name N [--regex R] [--severity S] [--recipients g1,g2]
              [--relay r1,r2] [--template T] [--program P] [--dedup-window D]
              [--digest true|false] [--escalation-after D --escalation-group G]
        (empty --relay clears the override; empty --escalation-after clears it)
    alert-del NAME
    groups                         list recipient groups
    group-set --name N --emails a@x,b@y
    group-del NAME
"""
import os
import re
import sys
import argparse

sys.path.insert(0, os.environ.get("ALERT_LIB_DIR", "/usr/local/lib/alerts"))
import alertlib as A  # noqa: E402
import yaml  # noqa: E402

NAME_RE = re.compile(r"^[A-Za-z0-9_.-]+$")
ALERTS_HEADER = ("# Managed by alert-rules.py / syslog-alert-router.sh.\n"
                 "# Run 'regen' after adding/removing an alert or changing a regex.\n")
RECIP_HEADER = "# Managed by alert-rules.py / syslog-alert-router.sh.\n"


def _load(path):
    if os.path.exists(path):
        return yaml.safe_load(open(path, encoding="utf-8")) or {}
    return {}


def _save(path, doc, header):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = "%s.tmp.%d" % (path, os.getpid())
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(header)
        yaml.safe_dump(doc, f, default_flow_style=False, sort_keys=False)
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


def _alerts_doc():
    d = _load(A.ALERTS_YAML)
    d.setdefault("settings", {})
    d.setdefault("alerts", {})
    return d


def _recip_doc():
    d = _load(A.RECIPIENTS_YAML)
    d.setdefault("groups", {})
    return d


def cmd_alerts(a):
    al = _alerts_doc()["alerts"]
    if not al:
        print("  (no alerts defined)")
    for name, x in al.items():
        relay = x.get("relay") or (",".join(x["relays"]) if x.get("relays") else "(default order)")
        extra = " digest" if x.get("digest") else ""
        if x.get("stop"):
            extra += " stop"
        if x.get("program"):
            extra += " prog=~%s" % x.get("program")
        if x.get("program_exclude"):
            extra += " prog!=%s" % x.get("program_exclude")
        if x.get("host"):
            extra += " host=~%s" % x.get("host")
        if x.get("host_exclude"):
            extra += " host!=%s" % x.get("host_exclude")
        if x.get("escalation_after"):
            extra += " escalate->%s@%s" % (x.get("escalation_group"), x.get("escalation_after"))
        print("  %-16s sev=%-8s -> %s  relay=%s%s"
              % (name, x.get("severity", "info"), x.get("recipients"), relay, extra))
        print("      regex: %s" % x.get("regex"))
    return 0


def cmd_alert_show(a):
    x = _alerts_doc()["alerts"].get(a.name)
    if not x:
        print("no such alert: %s" % a.name, file=sys.stderr)
        return 1
    yaml.safe_dump({a.name: x}, sys.stdout, default_flow_style=False, sort_keys=False)
    return 0


def cmd_alert_set(a):
    if not NAME_RE.match(a.name):
        print("invalid name: use letters/digits/_/./-", file=sys.stderr)
        return 2
    d = _alerts_doc()
    x = dict(d["alerts"].get(a.name, {}))
    if a.regex is not None:
        x["regex"] = a.regex
    if "regex" not in x:
        print("new alert needs --regex", file=sys.stderr)
        return 2
    try:
        re.compile(x["regex"])
    except re.error as e:
        print("bad regex: %s" % e, file=sys.stderr)
        return 2
    if re.search(x["regex"], "") is not None:
        print("WARNING: this regex matches an EMPTY string (often a stray leading/"
              "trailing '|' or '||'), so the alert will match EVERY log line.",
              file=sys.stderr)
    if a.severity:
        x["severity"] = a.severity
    if a.recipients:
        parts = [p.strip() for p in a.recipients.split(",") if p.strip()]
        x["recipients"] = parts[0] if len(parts) == 1 else parts
    if a.template:
        x["template"] = a.template
    if a.program is not None:
        x.pop("program", None)
        if a.program:
            x["program"] = a.program
    for fld, val in (("host", a.host), ("host_exclude", a.host_exclude),
                     ("program_exclude", a.program_exclude)):
        if val is not None:
            x.pop(fld, None)
            if val:
                try:
                    re.compile(val)
                except re.error as e:
                    print("bad %s regex: %s" % (fld, e), file=sys.stderr)
                    return 2
                x[fld] = val
    if a.relay is not None:
        x.pop("relay", None)
        x.pop("relays", None)
        parts = [p.strip() for p in a.relay.split(",") if p.strip()]
        if len(parts) == 1:
            x["relay"] = parts[0]
        elif parts:
            x["relays"] = parts
    if a.dedup_window:
        x["dedup_window"] = a.dedup_window
    if a.digest is not None:
        x.pop("digest", None)
        if a.digest == "true":
            x["digest"] = True
    if a.stop is not None:
        x.pop("stop", None)
        if a.stop == "true":
            x["stop"] = True
    if a.escalation_after is not None:
        x.pop("escalation_after", None)
        x.pop("escalation_group", None)
        if a.escalation_after:
            x["escalation_after"] = a.escalation_after
            if a.escalation_group:
                x["escalation_group"] = a.escalation_group
    d["alerts"][a.name] = x
    _save(A.ALERTS_YAML, d, ALERTS_HEADER)
    print("saved alert %s" % a.name)
    return 0


def cmd_alert_del(a):
    d = _alerts_doc()
    if a.name in d["alerts"]:
        del d["alerts"][a.name]
        _save(A.ALERTS_YAML, d, ALERTS_HEADER)
        print("removed alert %s" % a.name)
        return 0
    print("no such alert: %s" % a.name, file=sys.stderr)
    return 1


def cmd_alert_order(a):
    """Reorder alert rules (evaluation order). Listed names move to the front in
    the given order; any unlisted rules keep their relative order at the end."""
    d = _alerts_doc()
    al = d["alerts"]
    names = [s.strip() for s in a.order.split(",") if s.strip()]
    unknown = [n for n in names if n not in al]
    if unknown:
        print("unknown alert(s): %s" % ", ".join(unknown), file=sys.stderr)
        return 2
    new_order = names + [n for n in al if n not in names]
    d["alerts"] = {n: al[n] for n in new_order}
    _save(A.ALERTS_YAML, d, ALERTS_HEADER)
    print("rule order: %s" % ", ".join(new_order))
    return 0


def cmd_setting(a):
    """Get (no value) or set a single key under settings: in alerts.yaml."""
    d = _alerts_doc()
    if a.value is None:
        v = d["settings"].get(a.key)
        print("" if v is None else v)
        return 0
    d["settings"][a.key] = a.value
    _save(A.ALERTS_YAML, d, ALERTS_HEADER)
    print("%s = %s" % (a.key, a.value))
    return 0


def cmd_match_mode(a):
    """Show (no arg) or set the global match_mode in alerts.yaml settings."""
    d = _alerts_doc()
    if not a.value:
        print(d["settings"].get("match_mode", "first"))
        return 0
    if a.value not in ("first", "all"):
        print("match_mode must be 'first' or 'all'", file=sys.stderr)
        return 2
    d["settings"]["match_mode"] = a.value
    _save(A.ALERTS_YAML, d, ALERTS_HEADER)
    print("match_mode = %s" % a.value)
    return 0


def cmd_groups(a):
    g = _recip_doc()["groups"]
    if not g:
        print("  (no groups defined)")
    for name, emails in g.items():
        print("  %-14s %s" % (name, ", ".join(emails or [])))
    return 0


def cmd_group_set(a):
    if not NAME_RE.match(a.name):
        print("invalid name", file=sys.stderr)
        return 2
    emails = [e.strip() for e in a.emails.split(",") if e.strip()]
    if not emails:
        print("no emails given", file=sys.stderr)
        return 2
    d = _recip_doc()
    d["groups"][a.name] = emails
    _save(A.RECIPIENTS_YAML, d, RECIP_HEADER)
    print("saved group %s (%d recipient(s))" % (a.name, len(emails)))
    return 0


def cmd_group_del(a):
    d = _recip_doc()
    if a.name in d["groups"]:
        del d["groups"][a.name]
        _save(A.RECIPIENTS_YAML, d, RECIP_HEADER)
        print("removed group %s" % a.name)
        return 0
    print("no such group: %s" % a.name, file=sys.stderr)
    return 1


def main(argv=None):
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("alerts")
    s = sub.add_parser("alert-show"); s.add_argument("name")
    s = sub.add_parser("alert-set")
    s.add_argument("--name", required=True)
    s.add_argument("--regex")
    s.add_argument("--severity", choices=["critical", "high", "medium", "low", "info"])
    s.add_argument("--recipients")
    s.add_argument("--relay")
    s.add_argument("--template")
    s.add_argument("--program")
    s.add_argument("--program-exclude")
    s.add_argument("--host")
    s.add_argument("--host-exclude")
    s.add_argument("--dedup-window", dest="dedup_window")
    s.add_argument("--digest", choices=["true", "false"])
    s.add_argument("--stop", choices=["true", "false"])
    s.add_argument("--escalation-after", dest="escalation_after")
    s.add_argument("--escalation-group", dest="escalation_group")
    s = sub.add_parser("alert-del"); s.add_argument("name")
    s = sub.add_parser("order"); s.add_argument("order")
    s = sub.add_parser("match-mode"); s.add_argument("value", nargs="?")
    s = sub.add_parser("setting"); s.add_argument("key"); s.add_argument("value", nargs="?")
    sub.add_parser("groups")
    s = sub.add_parser("group-set"); s.add_argument("--name", required=True); s.add_argument("--emails", required=True)
    s = sub.add_parser("group-del"); s.add_argument("name")
    a = p.parse_args(argv)
    return {
        "alerts": cmd_alerts, "alert-show": cmd_alert_show, "alert-set": cmd_alert_set,
        "alert-del": cmd_alert_del, "order": cmd_alert_order, "match-mode": cmd_match_mode,
        "setting": cmd_setting,
        "groups": cmd_groups, "group-set": cmd_group_set, "group-del": cmd_group_del,
    }[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
__RULES_PY__
  backup "$WEBUI"
  atomic_write "$WEBUI" 0755 <<'__WEBUI_PY__'
#!/usr/bin/env python3
"""alert-webui.py -- self-contained web GUI for syslog-alert-router.

Stdlib only. Serves a small single-page UI + JSON API on a configurable
bind/port, with optional HTTP Basic auth and optional TLS. Config edits go
through the same alert-rules.py / alert-relays.py CLIs the text menu uses, so
validation stays in one place; privileged actions (regen/install/sweep/...)
shell the main script. Runs as root via the alert-webui.service systemd unit.

Modes:
    alert-webui.py                 serve (default)
    alert-webui.py --check         validate webui.yaml and exit
    alert-webui.py --set-password  read one line from stdin, store its hash
    alert-webui.py --hash-password read one line from stdin, print the hash
"""
import base64
import gzip
import hashlib
import hmac
import json
import os
import re
import secrets
import socket
import ssl
import subprocess
import sys
import tempfile
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

try:
    import yaml
except ImportError:
    yaml = None

__version__ = "3.30.1"

CONFIG_DIR = os.environ.get("ALERT_CONFIG_DIR", "/etc/alerts/config")
SECRETS_DIR = os.environ.get("ALERT_SECRETS_DIR", "/etc/alerts/secrets")
LOG_DIR = os.environ.get("ALERT_LOG_DIR", "/var/log/alerts")
BIN_DIR = os.environ.get("ALERT_BIN_DIR", "/usr/local/bin")
TEMPLATE_DIR = os.environ.get("ALERT_TEMPLATE_DIR", "/etc/alerts/templates")
BACKUP_DIR = os.environ.get("ALERT_BACKUP_DIR", "/var/backups/alerts")
MAINSCRIPT = os.environ.get("ALERT_MAIN", "/usr/local/sbin/syslog-alert-router")
TLS_DIR = os.environ.get("ALERT_TLS_DIR", "/etc/alerts/tls")
CERT_STATE = os.environ.get("ALERT_CERT_STATE", os.path.join(CONFIG_DIR, "cert.env"))
FETCH_KEY = os.environ.get("ALERT_FETCH_KEY", os.path.join(SECRETS_DIR, "certfetch_ed25519"))

WEBUI_YAML = os.path.join(CONFIG_DIR, "webui.yaml")
ALERTS_YAML = os.path.join(CONFIG_DIR, "alerts.yaml")
RECIPIENTS_YAML = os.path.join(CONFIG_DIR, "recipients.yaml")
RELAYS_YAML = os.path.join(CONFIG_DIR, "relays.yaml")
PASS_FILE = os.path.join(SECRETS_DIR, "webui.pass")
ALERTRULES = os.path.join(BIN_DIR, "alert-rules.py")
ALERTRELAYS = os.path.join(BIN_DIR, "alert-relays.py")
DISPATCH = os.path.join(BIN_DIR, "alert-dispatcher.py")
SWEEPER = os.path.join(BIN_DIR, "alert-sweeper.py")

DEFAULTS = {
    "enabled": False, "bind": "127.0.0.1", "port": 8750,
    "auth": "none", "user": "admin", "tls": False,
    "tls_cert": "/etc/alerts/tls/cert.pem", "tls_key": "/etc/alerts/tls/key.pem",
}


# --------------------------------------------------------------------------- #
# config + password
# --------------------------------------------------------------------------- #
def load_webui_cfg():
    cfg = dict(DEFAULTS)
    try:
        with open(WEBUI_YAML, encoding="utf-8") as f:
            doc = yaml.safe_load(f) or {}
        cfg.update(doc.get("webui") or {})
    except FileNotFoundError:
        pass
    cfg["port"] = int(cfg["port"])
    cfg["tls"] = bool(cfg["tls"])
    cfg["auth"] = str(cfg["auth"]).lower()
    return cfg


def hash_password(pw, iterations=200000):
    salt = secrets.token_bytes(16)
    dk = hashlib.pbkdf2_hmac("sha256", pw.encode("utf-8"), salt, iterations)
    return "pbkdf2_sha256$%d$%s$%s" % (iterations, salt.hex(), dk.hex())


def verify_password(pw, stored):
    try:
        algo, iters, salt_hex, hash_hex = stored.strip().split("$")
        if algo != "pbkdf2_sha256":
            return False
        dk = hashlib.pbkdf2_hmac("sha256", pw.encode("utf-8"),
                                 bytes.fromhex(salt_hex), int(iters))
        return hmac.compare_digest(dk.hex(), hash_hex)
    except Exception:
        return False


def read_pass_hash():
    try:
        with open(PASS_FILE, encoding="utf-8") as f:
            return f.read().strip()
    except FileNotFoundError:
        return ""


def write_pass_hash(pw):
    os.makedirs(SECRETS_DIR, exist_ok=True)
    tmp = PASS_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(hash_password(pw) + "\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, PASS_FILE)


# --------------------------------------------------------------------------- #
# data reads + command runner
# --------------------------------------------------------------------------- #
def _load_yaml(path, default):
    try:
        with open(path, encoding="utf-8") as f:
            return yaml.safe_load(f) or default
    except FileNotFoundError:
        return default


def read_config():
    alerts = _load_yaml(ALERTS_YAML, {})
    recips = _load_yaml(RECIPIENTS_YAML, {})
    relays = _load_yaml(RELAYS_YAML, {})
    return {
        "settings": alerts.get("settings") or {},
        "alerts": alerts.get("alerts") or {},
        "groups": recips.get("groups") or {},
        "relays": (relays.get("relays") or {"order": [], "defs": {}}),
    }


# --------------------------------------------------------------------------- #
# received-log archive browsing (read-only, bounded, no shell)
# --------------------------------------------------------------------------- #
_TOKENMAP = {
    "$YEAR": ("year", r"\d{4}"), "$R_YEAR": ("year", r"\d{4}"),
    "$MONTH": ("month", r"\d{2}"), "$R_MONTH": ("month", r"\d{2}"),
    "$DAY": ("day", r"\d{2}"), "$R_DAY": ("day", r"\d{2}"),
    "$HOUR": ("hour", r"\d{2}"), "$R_HOUR": ("hour", r"\d{2}"),
    "$HOST": ("host", r"[^/]+"),
}
_TOKEN_RE = re.compile(r"(\$R_YEAR|\$R_MONTH|\$R_DAY|\$R_HOUR|\$YEAR|\$MONTH|\$DAY|\$HOUR|\$HOST)")

MAX_INDEX_FILES = 8000
VIEW_MAX_BYTES = 512 * 1024
VIEW_MAX_LINES = 3000


def archive_root():
    r = read_config()["settings"].get("archive_root") or "/logs"
    return os.path.realpath(str(r).rstrip("/") or "/")


def archive_subpath():
    return read_config()["settings"].get("archive_subpath") \
        or "$YEAR/$MONTH/$DAY/$HOST/$HOUR-syslog.log"


def _subpath_regex(subpath):
    """Turn an archive_subpath template into a regex with named groups so a
    discovered file path yields host/year/month/day/hour whatever the layout."""
    out, seen = [], set()
    for part in _TOKEN_RE.split(subpath):
        if part in _TOKENMAP:
            grp, pat = _TOKENMAP[part]
            if grp in seen:
                out.append("(?:%s)" % pat)            # avoid duplicate group name
            else:
                seen.add(grp)
                out.append("(?P<%s>%s)" % (grp, pat))
        else:
            out.append(re.escape(part))
    return re.compile("^" + "".join(out) + r"(?P<gz>\.gz)?$")


def _safe_archive_path(rel):
    """Resolve a client-supplied relative path safely under archive_root."""
    root = archive_root()
    cand = os.path.realpath(os.path.join(root, rel.lstrip("/")))
    if cand != root and not cand.startswith(root + os.sep):
        return None
    return cand if os.path.isfile(cand) else None


def _iter_archive(root, unmatched=None):
    """Yield (relpath, match) for files under root matching the subpath. Prunes
    symlinked dirs (e.g. today/yesterday) so nothing is walked twice. If a list
    `unmatched` is passed, a few non-matching relpaths are collected for display."""
    rx = _subpath_regex(archive_subpath())
    n = 0
    for dirpath, dirs, files in os.walk(root):
        # don't descend symlinked directories (today/yesterday/lastmonth, etc.)
        dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(dirpath, d))]
        dirs.sort(reverse=True)                       # newest date dirs first-ish
        for fn in files:
            full = os.path.join(dirpath, fn)
            if os.path.islink(full):
                continue
            rel = os.path.relpath(full, root)
            m = rx.match(rel)
            if not m:
                if unmatched is not None and len(unmatched) < 5:
                    unmatched.append(rel)
                continue
            yield rel, m
            n += 1
            if n >= MAX_INDEX_FILES:
                return


def scan_index():
    root = archive_root()
    subpath = archive_subpath()
    if not os.path.isdir(root):
        return {"root": root, "subpath": subpath, "ok": False,
                "err": "archive root %s not found" % root, "tree": {}}
    tree = {}
    count = 0
    unmatched = []
    for rel, m in _iter_archive(root, unmatched):
        g = m.groupdict()
        host = g.get("host") or "(unknown)"
        date = "-".join(x for x in (g.get("year"), g.get("month"), g.get("day")) if x) or "(nodate)"
        label = (g.get("hour") + ":00") if g.get("hour") else os.path.basename(rel)
        try:
            sz = os.path.getsize(os.path.join(root, rel))
        except OSError:
            sz = 0
        tree.setdefault(host, {}).setdefault(date, []).append(
            {"label": label, "path": rel, "size": sz, "gz": bool(g.get("gz"))})
        count += 1
    for host in tree:
        for date in tree[host]:
            tree[host][date].sort(key=lambda e: e["label"])
    out = {"root": root, "subpath": subpath, "ok": True, "files": count,
           "truncated": count >= MAX_INDEX_FILES, "tree": tree}
    if count == 0:
        out["err"] = ("no files under %s matched the archive layout '%s'" % (root, subpath))
        out["unmatched_sample"] = unmatched
    return out


def read_archive_file(rel, n=VIEW_MAX_LINES):
    path = _safe_archive_path(rel)
    if not path:
        return {"ok": False, "err": "not found or outside archive"}
    try:
        if path.endswith(".gz"):
            with gzip.open(path, "rb") as f:
                data = f.read(VIEW_MAX_BYTES * 8)
        else:
            with open(path, "rb") as f:
                try:
                    f.seek(-VIEW_MAX_BYTES, os.SEEK_END)
                except OSError:
                    f.seek(0)
                data = f.read()
        lines = data.decode("utf-8", "replace").splitlines()[-n:]
        return {"ok": True, "path": rel, "lines": lines}
    except Exception as e:
        return {"ok": False, "err": "%s: %s" % (type(e).__name__, e)}


def newest_received(n=120):
    root = archive_root()
    if not os.path.isdir(root):
        return {"ok": False, "err": "archive root not found", "lines": []}
    best, best_m = None, -1
    for rel, _m in _iter_archive(root):
        full = os.path.join(root, rel)
        try:
            mt = os.path.getmtime(full)
        except OSError:
            continue
        if mt > best_m:
            best_m, best = mt, rel
    if not best:
        return {"ok": True, "path": None, "lines": []}
    r = read_archive_file(best, n)
    r["path"] = best
    return r


def search_archive(q, host=None, days=14, limit=500, max_files=600):
    root = archive_root()
    if not q or not os.path.isdir(root):
        return {"ok": False, "err": "empty query or no archive", "hits": []}
    try:
        rx = re.compile(q, re.IGNORECASE)
    except re.error:
        rx = None
    ql = q.lower()
    files = []
    for rel, m in _iter_archive(root):
        g = m.groupdict()
        if host and g.get("host") != host:
            continue
        files.append((os.path.getmtime(os.path.join(root, rel)) if os.path.exists(os.path.join(root, rel)) else 0,
                      rel, g))
    files.sort(reverse=True)
    files = files[:max_files]
    hits = []
    for _mt, rel, g in files:
        r = read_archive_file(rel, VIEW_MAX_LINES)
        if not r.get("ok"):
            continue
        for ln in r["lines"]:
            ok = rx.search(ln) if rx else (ql in ln.lower())
            if ok:
                hits.append({"host": g.get("host"), "path": rel, "line": ln})
                if len(hits) >= limit:
                    return {"ok": True, "hits": hits, "truncated": True}
    return {"ok": True, "hits": hits, "truncated": False}


def run(cmd, timeout=120, stdin=None):
    """Run a command (list form, never shell). Returns {ok, rc, out, err}."""
    try:
        p = subprocess.run(cmd, capture_output=True, timeout=timeout,
                           input=(stdin.encode() if stdin else None))
        return {"ok": p.returncode == 0, "rc": p.returncode,
                "out": p.stdout.decode("utf-8", "replace"),
                "err": p.stderr.decode("utf-8", "replace")}
    except FileNotFoundError as e:
        return {"ok": False, "rc": 127, "out": "", "err": str(e)}
    except subprocess.TimeoutExpired:
        return {"ok": False, "rc": 124, "out": "", "err": "timed out"}


def tail(path, n=60):
    try:
        with open(path, "rb") as f:
            data = f.read()
        return data.decode("utf-8", "replace").splitlines()[-n:]
    except FileNotFoundError:
        return []


# --------------------------------------------------------------------------- #
# API actions (each returns a dict; values come from request JSON `d`)
# --------------------------------------------------------------------------- #
_NAME = re.compile(r"^[A-Za-z0-9_.-]+$")


def _flag(args, name, val):
    if val is not None and val != "":
        args += [name, str(val)]
    return args


def act_rule_set(d):
    name = d.get("name", "")
    if not _NAME.match(name):
        return {"ok": False, "err": "invalid rule name"}
    a = [sys.executable, ALERTRULES, "alert-set", "--name", name]
    for key, flag in (("regex", "--regex"), ("severity", "--severity"),
                      ("recipients", "--recipients"), ("template", "--template"),
                      ("program", "--program"), ("program_exclude", "--program-exclude"),
                      ("host", "--host"), ("host_exclude", "--host-exclude"),
                      ("dedup_window", "--dedup-window"),
                      ("escalation_after", "--escalation-after"),
                      ("escalation_group", "--escalation-group")):
        if key in d:
            a = _flag(a, flag, d[key])
    # Relay is special: always pass --relay when present (even empty) so that
    # clearing the selection in the UI clears the rule's relay override and the
    # rule falls back to the default failover chain. _flag would drop an empty
    # value and the override would silently persist.
    if "relay" in d:
        a += ["--relay", str(d.get("relay") or "")]
    for key, flag in (("digest", "--digest"), ("stop", "--stop")):
        if key in d:
            a += [flag, "true" if d[key] else "false"]
    return run(a)


def act_rule_del(d):
    return run([sys.executable, ALERTRULES, "alert-del", d.get("name", "")])


def act_rule_order(d):
    return run([sys.executable, ALERTRULES, "order", d.get("order", "")])


def act_match_mode(d):
    return run([sys.executable, ALERTRULES, "match-mode", d.get("value", "")])


def act_setting(d):
    return run([sys.executable, ALERTRULES, "setting",
                d.get("key", ""), d.get("value", "")])


def act_group_set(d):
    return run([sys.executable, ALERTRULES, "group-set",
                "--name", d.get("name", ""), "--emails", d.get("emails", "")])


def act_group_del(d):
    return run([sys.executable, ALERTRULES, "group-del", d.get("name", "")])


def act_relay_add(d):
    a = [sys.executable, ALERTRELAYS, "add", "--name", d.get("name", ""),
         "--transport", d.get("transport", "smtp")]
    for key, flag in (("host", "--host"), ("port", "--port"),
                      ("security", "--security"), ("from", "--from"),
                      ("user", "--user"), ("urls", "--urls"),
                      ("sendmail", "--sendmail"), ("secret_file", "--secret-file")):
        if d.get(key):
            a = _flag(a, flag, d[key])
    if d.get("auth"):
        a.append("--auth")
    if d.get("tls_no_verify"):
        a.append("--tls-no-verify")
    r = run(a)
    if r.get("ok"):
        note = _ensure_apprise_if_needed(d)
        if note:
            r = dict(r); r["note"] = note
    return r


def act_relay_edit(d):
    a = [sys.executable, ALERTRELAYS, "edit", "--name", d.get("name", "")]
    for key, flag in (("transport", "--transport"), ("host", "--host"),
                      ("port", "--port"), ("security", "--security"),
                      ("from", "--from"), ("user", "--user"), ("urls", "--urls"),
                      ("auth", "--auth"), ("tls_verify", "--tls-verify"),
                      ("secret_file", "--secret-file")):
        if key in d:
            a = _flag(a, flag, d[key])
    r = run(a)
    if r.get("ok"):
        note = _ensure_apprise_if_needed(d)
        if note:
            r = dict(r); r["note"] = note
    return r


def act_relay_del(d):
    return run([sys.executable, ALERTRELAYS, "del", d.get("name", "")])


def act_relay_order(d):
    return run([sys.executable, ALERTRELAYS, "set-order", d.get("order", "")])


def act_relay_group_set(d):
    name = d.get("name", "")
    if not _NAME.match(name):
        return {"ok": False, "err": "invalid group name"}
    mode = "failover" if str(d.get("mode", "all")).lower() == "failover" else "all"
    members = str(d.get("members", "")).strip()
    if not members:
        return {"ok": False, "err": "a group needs at least one relay"}
    return run([sys.executable, ALERTRELAYS, "group-set", "--name", name,
                "--mode", mode, "--members", members])


def act_relay_group_del(d):
    return run([sys.executable, ALERTRELAYS, "group-del", d.get("name", "")])


def act_relay_password(d):
    """Write a 0600 secret file for a relay (SMTP password or apprise token)."""
    name = d.get("name", "")
    if not _NAME.match(name):
        return {"ok": False, "err": "invalid relay name"}
    secret = d.get("secret", "")
    if not secret:
        return {"ok": False, "err": "empty secret"}
    os.makedirs(SECRETS_DIR, exist_ok=True)
    path = os.path.join(SECRETS_DIR, name + ".pw")
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(secret)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
    return {"ok": True, "out": "secret written", "path": path}


# Privileged actions shell the main script (list form). Allow-listed only.
_MAIN_ACTIONS = {
    "regen": ["regen"], "validate": ["check"], "sweep": ["sweep"],
    "install": ["install"], "setup-mta": ["setup-mta"],
    "ensure-apprise": ["ensure-apprise"],
}


def _ensure_apprise_if_needed(d):
    """After adding/editing an apprise relay, make sure the apprise lib is present.
    Best-effort: returns a note if it could not be installed."""
    is_apprise = str(d.get("transport", "")).lower() == "apprise" or d.get("urls")
    if not is_apprise or not os.path.exists(MAINSCRIPT):
        return None
    try:
        import apprise  # noqa: F401
        return None
    except ImportError:
        pass
    r = run([MAINSCRIPT, "ensure-apprise"], timeout=180)
    try:
        import apprise  # noqa: F401
        return None
    except ImportError:
        return "relay saved, but the Apprise library could not be installed " \
               "automatically — run: apt install python3-apprise  (%s)" \
               % (r.get("err") or r.get("out") or "").strip()[:160]


def act_main(d):
    cmd = d.get("cmd", "")
    if cmd not in _MAIN_ACTIONS:
        return {"ok": False, "err": "unknown action"}
    if not os.path.exists(MAINSCRIPT):
        return {"ok": False, "err": "main script not found at %s (run install once)" % MAINSCRIPT}
    return run([MAINSCRIPT] + _MAIN_ACTIONS[cmd], timeout=300)


# --------------------------------------------------------------------------- #
# Certificate management (shells the main script's `cert` subcommands).
# One keypair (/etc/alerts/tls/{cert,key}.pem) serves the 6514 syslog listener
# AND this web GUI's HTTPS. A cert change reloads syslog-ng and restarts this
# service out-of-band (systemd-run), so the HTTP response flushes first.
# --------------------------------------------------------------------------- #
_PEM_CERT = re.compile(r"-----BEGIN CERTIFICATE-----")
_PEM_KEY = re.compile(r"-----BEGIN (?:RSA |EC |ENCRYPTED )?PRIVATE KEY-----")


def _main_cert(args, timeout=240):
    if not os.path.exists(MAINSCRIPT):
        return {"ok": False, "err": "main script not found at %s (run install once)" % MAINSCRIPT}
    r = run([MAINSCRIPT, "cert"] + list(args), timeout=timeout)
    r["out"] = (r.get("out", "") + r.get("err", "")).strip()
    return r


def _write_tmp_pem(text):
    fd, path = tempfile.mkstemp(prefix="alert-cert-", suffix=".pem")
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(text if text.endswith("\n") else text + "\n")
    except Exception:
        try:
            os.remove(path)
        except OSError:
            pass
        raise
    return path


def _read_cert_state():
    st = {}
    try:
        with open(CERT_STATE) as f:
            for line in f:
                line = line.strip()
                if line.startswith("#") or "=" not in line:
                    continue
                k, _, v = line.partition("=")
                st[k.strip()] = v.strip().strip("'")
    except OSError:
        pass
    return st


def act_cert_status(d):
    r = _main_cert(["status"], timeout=30)
    st = _read_cert_state()
    r["mode"] = st.get("CERT_MODE", "selfsigned")
    r["push_user"] = st.get("CERT_PUSH_USER", "ddcertpush")
    r["push_from"] = st.get("CERT_PUSH_FROM", "")
    r["fetch_source"] = st.get("CERT_FETCH_SOURCE", "")
    try:
        import socket
        r["host"] = socket.getfqdn() or socket.gethostname()
    except Exception:
        r["host"] = "this-host"
    try:
        if os.path.exists(FETCH_KEY + ".pub"):
            r["fetch_pub"] = open(FETCH_KEY + ".pub").read().strip()
    except OSError:
        pass
    return r


def act_cert_mode(d):
    mode = (d.get("mode") or "").strip()
    a = ["mode"] + ([mode] if mode else [])
    for key, flag in (("cn", "--cn"), ("san", "--san"), ("days", "--days"),
                      ("source", "--source"), ("fetch_cert", "--fetch-cert"),
                      ("fetch_key", "--fetch-key-name"), ("user", "--user"), ("from", "--from")):
        v = str(d.get(key, "")).strip()
        if v:
            a += [flag, v]
    return _main_cert(a)


def act_cert_fetch(d):
    src = (d.get("source") or "").strip()
    if src:
        a = ["mode", "fetch", "--source", src]
        for key, flag in (("fetch_cert", "--fetch-cert"), ("fetch_key", "--fetch-key-name")):
            v = str(d.get(key, "")).strip()
            if v:
                a += [flag, v]
        r = _main_cert(a)
        if r.get("ok") is False:
            return r
    return _main_cert(["fetch"], timeout=60)


def act_cert_fetch_key(d):
    return _main_cert(["fetch-key"], timeout=30)


def act_cert_push_setup(d):
    pub = (d.get("pubkey") or "").strip()
    if not pub.startswith(("ssh-ed25519", "ssh-rsa", "ecdsa-")):
        return {"ok": False, "err": "paste the deployer's SSH public key (ssh-ed25519 AAAA... )"}
    frm = (d.get("from") or "").strip()
    fd, p = tempfile.mkstemp(prefix="alert-pushkey-", suffix=".pub")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(pub + "\n")
        return _main_cert(["push-setup", p] + (["--from", frm] if frm else []), timeout=60)
    finally:
        try:
            os.remove(p)
        except OSError:
            pass


def act_cert_selfsigned(d):
    a = ["self-signed"]
    if str(d.get("cn", "")).strip():
        a += ["--cn", str(d["cn"]).strip()]
    if str(d.get("san", "")).strip():
        a += ["--san", str(d["san"]).strip()]
    if str(d.get("days", "")).strip():
        a += ["--days", str(d["days"]).strip()]
    return _main_cert(a)


def act_cert_import(d):
    cert = (d.get("cert") or "").strip()
    key = (d.get("key") or "").strip()
    chain = (d.get("chain") or "").strip()
    if not _PEM_CERT.search(cert):
        return {"ok": False, "err": "certificate must be PEM text (-----BEGIN CERTIFICATE-----)"}
    if not _PEM_KEY.search(key):
        return {"ok": False, "err": "private key must be PEM text (-----BEGIN PRIVATE KEY-----)"}
    paths = []
    try:
        cp = _write_tmp_pem(cert); paths.append(cp)
        kp = _write_tmp_pem(key); paths.append(kp)
        a = ["import", "--cert", cp, "--key", kp]
        if chain:
            chp = _write_tmp_pem(chain); paths.append(chp)
            a += ["--chain", chp]
        return _main_cert(a)
    finally:
        for p in paths:
            try:
                os.remove(p)
            except OSError:
                pass


def act_cert_acme(d):
    domain = (d.get("domain") or "").strip()
    dns = (d.get("dns") or "").strip()
    if not domain or not dns:
        return {"ok": False, "err": "need a domain and an acme.sh DNS provider (e.g. dns_cf)"}
    a = ["acme", "--domain", domain, "--dns", dns]
    if str(d.get("acme_sh", "")).strip():
        a += ["--acme-sh", str(d["acme_sh"]).strip()]
    return _main_cert(a, timeout=300)


def act_test(d):
    a = [sys.executable, DISPATCH, "--test", d.get("message", "")]
    a = _flag(a, "--host", d.get("host") or "test-host")
    a = _flag(a, "--program", d.get("program") or "test")
    return run(a)


def act_mailtest(d):
    if not os.path.exists(MAINSCRIPT):
        return {"ok": False, "err": "main script not found (run install once)"}
    a = [MAINSCRIPT, "mailtest"]
    if d.get("relay"):
        a += ["--relay", d["relay"]]
    a.append(d.get("to", ""))
    return run(a, timeout=90)


def act_rule_fire(d):
    """LIVE: deliver one real alert for a rule through its relay plan (bypasses
    dedup/digest). Used by the Rule Test page's live-send buttons."""
    name = d.get("name", "")
    if not _NAME.match(name):
        return {"ok": False, "err": "invalid rule name"}
    a = [sys.executable, DISPATCH, "--fire", name,
         "--host", d.get("host") or "test-host",
         "--program", d.get("program") or "test",
         "--message", d.get("message", "")]
    if str(d.get("to", "")).strip():
        a += ["--to", d["to"]]
    r = run(a, timeout=90)
    try:
        info = json.loads((r.get("out") or "").strip() or "{}")
        if isinstance(info, dict):
            info.setdefault("ok", r.get("ok", False))
            if not info.get("ok") and not info.get("err") and r.get("err"):
                info["err"] = r["err"].strip()
            return info
    except Exception:
        pass
    return r


_ARCHIVE_LINE = re.compile(r"^slogtime=\S+\s+host=(\S+)\s+(.*)$")


def act_ruletest(d):
    """Run rules against pasted lines or a replayed archive file, non-destructively
    (uses alert-dispatcher.py --classify: no email, no dedup state)."""
    cap = 500
    items = []
    if d.get("mode") == "archive":
        r = read_archive_file(d.get("path", ""), 2000)
        if not r.get("ok"):
            return {"ok": False, "err": r.get("err", "archive read failed")}
        host0 = d.get("host", "") or ""
        for ln in r["lines"][-cap:]:
            if not ln.strip():
                continue
            m = _ARCHIVE_LINE.match(ln)
            if m:
                items.append({"host": m.group(1), "program": "", "message": m.group(2)})
            else:
                items.append({"host": host0, "program": "", "message": ln})
    else:
        host0 = d.get("host", "") or "test-host"
        prog0 = d.get("program", "") or ""
        for ln in (d.get("text", "") or "").splitlines():
            if not ln.strip():
                continue
            items.append({"host": host0, "program": prog0, "message": ln})
            if len(items) >= cap:
                break
    if not items:
        return {"ok": True, "mode": "", "results": [], "note": "no input lines"}
    res = run([sys.executable, DISPATCH, "--classify"], stdin=json.dumps(items))
    if not res["ok"]:
        return {"ok": False, "err": res.get("err") or res.get("out") or "classify failed"}
    try:
        out = json.loads(res["out"])
        out["count"] = len(items)
        return out
    except Exception as e:
        return {"ok": False, "err": "bad classify output: %s" % e}


_BACKUP_NAME = re.compile(r"^[A-Za-z0-9._-]+\.tar\.gz(\.enc)?$")


DB_DIR = os.environ.get("ALERT_DB_DIR", "/var/lib/alerts")
DISK_WARN_PCT = int(os.environ.get("ALERT_DISK_WARN_PCT", "10"))


def disk_status(warn_pct=DISK_WARN_PCT):
    """Usage of the app's data filesystems (deduped by device). Sizes in bytes.
    low == any watched filesystem at or below warn_pct percent free."""
    paths = [archive_root(), DB_DIR, LOG_DIR, BACKUP_DIR, CONFIG_DIR, "/"]
    seen, fslist = set(), []
    for p in paths:
        try:
            st = os.statvfs(p)
            devid = os.stat(p).st_dev
        except OSError:
            continue
        if devid in seen:
            continue
        seen.add(devid)
        total = st.f_blocks * st.f_frsize
        if total <= 0:
            continue
        free = st.f_bavail * st.f_frsize
        pct_free = round(free * 100.0 / total, 1)
        fslist.append({"path": p, "total": total, "used": total - free, "free": free,
                       "pct_free": pct_free, "pct_used": round(100.0 - pct_free, 1)})
    worst = min(fslist, key=lambda f: f["pct_free"]) if fslist else None
    return {"warn_pct": warn_pct, "low": bool(worst and worst["pct_free"] <= warn_pct),
            "worst": worst, "filesystems": fslist}


def _prune_dir_by_age(root, days):
    """Delete files older than `days` under root, then drop emptied subdirs."""
    import time as _t
    cut = _t.time() - int(days) * 86400
    removed, freed = 0, 0
    for dp, _dns, fns in os.walk(root):
        for fn in fns:
            fp = os.path.join(dp, fn)
            try:
                stt = os.stat(fp)
                if stt.st_mtime < cut:
                    os.remove(fp); removed += 1; freed += stt.st_size
            except OSError:
                pass
    for dp, _dns, _fns in os.walk(root, topdown=False):
        if os.path.realpath(dp) != os.path.realpath(root):
            try:
                os.rmdir(dp)
            except OSError:
                pass
    return removed, freed


def act_disk_cleanup(d):
    """Reclaim space. what: archive (prune by age) | backups (keep newest N) |
    vacuum (compact the alert DB via the main script)."""
    what = d.get("what")
    if what == "archive":
        try:
            days = max(1, int(d.get("days") or 30))
        except (TypeError, ValueError):
            return {"ok": False, "err": "days must be a number"}
        root = archive_root()
        if not os.path.isdir(root):
            return {"ok": False, "err": "no archive directory at %s" % root}
        removed, freed = _prune_dir_by_age(root, days)
        return {"ok": True, "removed": removed, "freed": freed,
                "msg": "removed %d file(s) older than %d day(s)" % (removed, days)}
    if what == "backups":
        try:
            keep = max(0, int(d.get("keep") or 5))
        except (TypeError, ValueError):
            return {"ok": False, "err": "keep must be a number"}
        bks = list_backups()  # newest first
        victims = bks[keep:]
        removed = 0
        for b in victims:
            p = _backup_path(b["name"])
            if p:
                try:
                    os.remove(p); removed += 1
                except OSError:
                    pass
        return {"ok": True, "removed": removed,
                "msg": "removed %d old backup(s), kept %d" % (removed, min(keep, len(bks)))}
    if what == "vacuum":
        import sqlite3
        db = os.path.join(DB_DIR, "alerts.db")
        if not os.path.isfile(db):
            return {"ok": False, "err": "no database at %s" % db}
        try:
            c = sqlite3.connect(db, timeout=15)
            c.execute("VACUUM")
            c.close()
        except Exception as e:
            return {"ok": False, "err": str(e)}
        return {"ok": True, "msg": "database vacuumed"}
    return {"ok": False, "err": "unknown cleanup action"}


def list_backups():
    out = []
    try:
        for fn in os.listdir(BACKUP_DIR):
            if not _BACKUP_NAME.match(fn):
                continue
            p = os.path.join(BACKUP_DIR, fn)
            try:
                st = os.stat(p)
            except OSError:
                continue
            out.append({"name": fn, "size": st.st_size, "mtime": int(st.st_mtime),
                        "enc": fn.endswith(".enc")})
    except FileNotFoundError:
        pass
    out.sort(key=lambda e: e["mtime"], reverse=True)
    return out


def _backup_path(name):
    """Resolve a client-supplied backup name safely to a file in BACKUP_DIR."""
    if not _BACKUP_NAME.match(name or ""):
        return None
    p = os.path.realpath(os.path.join(BACKUP_DIR, name))
    root = os.path.realpath(BACKUP_DIR)
    if p != root and not p.startswith(root + os.sep):
        return None
    return p if os.path.isfile(p) else None


def act_backup(d):
    if not os.path.exists(MAINSCRIPT):
        return {"ok": False, "err": "main script not found (run install once)"}
    pw = d.get("password") or ""
    cmd = [MAINSCRIPT, "backup"]
    stdin = None
    if pw:
        cmd.append("--password-stdin")
        stdin = pw + "\n"
    r = run(cmd, timeout=90, stdin=stdin)
    if not r["ok"]:
        return {"ok": False, "err": r.get("err") or r.get("out") or "backup failed"}
    name = ""
    for line in (r.get("out", "")).splitlines():
        if "backup written:" in line.lower():
            name = os.path.basename(line.split(":", 1)[1].strip())
    return {"ok": True, "name": name, "encrypted": bool(pw)}


def act_restore(d):
    if not os.path.exists(MAINSCRIPT):
        return {"ok": False, "err": "main script not found (run install once)"}
    p = _backup_path(d.get("name", ""))
    if not p:
        return {"ok": False, "err": "backup not found"}
    cmd = [MAINSCRIPT, "restore", p, "-y"]
    stdin = None
    if p.endswith(".enc"):
        pw = d.get("password") or ""
        if not pw:
            return {"ok": False, "err": "this backup is encrypted; a password is required"}
        cmd.append("--password-stdin")
        stdin = pw + "\n"
    r = run(cmd, timeout=180, stdin=stdin)
    return {"ok": r["ok"], "out": r.get("out", ""), "err": r.get("err", "")}


def act_backup_delete(d):
    p = _backup_path(d.get("name", ""))
    if not p:
        return {"ok": False, "err": "backup not found"}
    try:
        os.remove(p)
        return {"ok": True, "out": "deleted %s" % os.path.basename(p)}
    except OSError as e:
        return {"ok": False, "err": str(e)}


# --------------------------------------------------------------------------- #
# email templates (<base>.txt / <base>.html in TEMPLATE_DIR)
# --------------------------------------------------------------------------- #
_TPL_NAME = re.compile(r"^[A-Za-z0-9._-]+$")
TPL_VARS = ["alert", "host", "time", "program", "message", "severity", "level", "count"]


def list_templates():
    bases = {}
    try:
        for fn in os.listdir(TEMPLATE_DIR):
            for ext in ("txt", "html"):
                if fn.endswith("." + ext):
                    base = fn[: -(len(ext) + 1)]
                    if _TPL_NAME.match(base):
                        bases.setdefault(base, {"name": base, "txt": False, "html": False})
                        bases[base][ext] = True
    except FileNotFoundError:
        pass
    return sorted(bases.values(), key=lambda e: e["name"])


def _tpl_path(name, ext):
    if not _TPL_NAME.match(name or "") or ext not in ("txt", "html"):
        return None
    p = os.path.realpath(os.path.join(TEMPLATE_DIR, "%s.%s" % (name, ext)))
    root = os.path.realpath(TEMPLATE_DIR)
    if p != root and not p.startswith(root + os.sep):
        return None
    return p


def read_template(name, ext):
    p = _tpl_path(name, ext)
    if not p:
        return {"ok": False, "err": "bad template name/format"}
    try:
        with open(p, encoding="utf-8") as f:
            return {"ok": True, "name": name, "ext": ext, "content": f.read()}
    except FileNotFoundError:
        return {"ok": True, "name": name, "ext": ext, "content": ""}
    except OSError as e:
        return {"ok": False, "err": str(e)}


def act_template_save(d):
    name, ext = d.get("name", ""), d.get("ext", "")
    p = _tpl_path(name, ext)
    if not p:
        return {"ok": False, "err": "name must be letters/digits/._- and format txt or html"}
    os.makedirs(TEMPLATE_DIR, exist_ok=True)
    tmp = p + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(d.get("content", ""))
        os.chmod(tmp, 0o644)
        os.replace(tmp, p)
    except OSError as e:
        return {"ok": False, "err": str(e)}
    return {"ok": True, "name": name, "ext": ext}


def act_template_delete(d):
    name = d.get("name", "")
    if not _TPL_NAME.match(name or ""):
        return {"ok": False, "err": "bad template name"}
    if name == "generic":
        return {"ok": False, "err": "the 'generic' fallback template cannot be deleted"}
    removed = []
    for ext in ("txt", "html"):
        p = _tpl_path(name, ext)
        if p and os.path.exists(p):
            try:
                os.remove(p)
                removed.append("%s.%s" % (name, ext))
            except OSError as e:
                return {"ok": False, "err": str(e)}
    return {"ok": True, "removed": removed}


API_POST = {
    "rule/set": act_rule_set, "rule/del": act_rule_del, "rule/order": act_rule_order,
    "backup": act_backup, "restore": act_restore, "backup/delete": act_backup_delete,
    "template/save": act_template_save, "template/delete": act_template_delete,
    "rule/match-mode": act_match_mode, "setting": act_setting,
    "group/set": act_group_set, "group/del": act_group_del,
    "relay/add": act_relay_add, "relay/edit": act_relay_edit,
    "relay/del": act_relay_del, "relay/order": act_relay_order,
    "relay/group-set": act_relay_group_set, "relay/group-del": act_relay_group_del,
    "relay/password": act_relay_password, "ruletest": act_ruletest,
    "action": act_main, "test": act_test, "mailtest": act_mailtest,
    "rule/fire": act_rule_fire, "disk/cleanup": act_disk_cleanup,
    "cert/self-signed": act_cert_selfsigned, "cert/import": act_cert_import,
    "cert/acme": act_cert_acme, "cert/mode": act_cert_mode,
    "cert/fetch": act_cert_fetch, "cert/fetch-key": act_cert_fetch_key,
    "cert/push-setup": act_cert_push_setup,
}


# --------------------------------------------------------------------------- #
# HTTP handler
# --------------------------------------------------------------------------- #
class Handler(BaseHTTPRequestHandler):
    server_version = "alert-webui/" + __version__
    cfg = {}

    def log_message(self, *a):
        pass  # keep stdout clean; systemd journal captures prints we choose

    def _json(self, obj, code=200):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _auth_ok(self):
        if self.cfg.get("auth") != "basic":
            return True
        hdr = self.headers.get("Authorization", "")
        if not hdr.startswith("Basic "):
            return False
        try:
            user, _, pw = base64.b64decode(hdr[6:]).decode("utf-8").partition(":")
        except Exception:
            return False
        if not hmac.compare_digest(user, str(self.cfg.get("user", "admin"))):
            return False
        return verify_password(pw, read_pass_hash())

    def _need_auth(self):
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="syslog-alert-router"')
        self.end_headers()

    def do_GET(self):
        if not self._auth_ok():
            return self._need_auth()
        path = self.path.split("?", 1)[0]
        if path == "/" or path == "/index.html":
            body = HTML.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store, must-revalidate")
            self.end_headers()
            self.wfile.write(body)
            return
        if path == "/api/config":
            return self._json(read_config())
        if path == "/api/disk":
            try:
                return self._json(disk_status())
            except Exception as e:
                return self._json({"ok": False, "err": str(e)}, 500)
        if path == "/api/status":
            st = run([MAINSCRIPT, "status"], timeout=30) if os.path.exists(MAINSCRIPT) \
                else {"out": "(main script not installed yet)", "err": ""}
            return self._json({
                "version": __version__,
                "status": (st.get("out", "") + st.get("err", "")),
                "recent": tail(os.path.join(LOG_DIR, "dispatcher.log"), 80),
            })
        q = parse_qs(urlparse(self.path).query)
        q1 = lambda k, d="": (q.get(k, [d])[0])
        if path == "/api/templates":
            return self._json({"ok": True, "templates": list_templates(), "vars": TPL_VARS})
        if path == "/api/template":
            return self._json(read_template(q1("name"), q1("ext", "txt")))
        if path == "/api/cert":
            return self._json(act_cert_status({}))
        if path == "/api/backups":
            return self._json({"ok": True, "backups": list_backups(), "dir": BACKUP_DIR})
        if path == "/api/backup/get":
            p = _backup_path(q1("name"))
            if not p:
                return self._json({"ok": False, "err": "not found"}, 404)
            try:
                with open(p, "rb") as f:
                    data = f.read()
            except OSError as e:
                return self._json({"ok": False, "err": str(e)}, 500)
            self.send_response(200)
            self.send_header("Content-Type", "application/gzip")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Content-Disposition",
                             'attachment; filename="%s"' % os.path.basename(p))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)
            return
        if path.startswith("/api/logs/"):
            try:
                if path == "/api/logs/index":
                    return self._json(scan_index())
                if path == "/api/logs/view":
                    return self._json(read_archive_file(q1("path"), int(q1("n", "2000") or 2000)))
                if path == "/api/logs/tail":
                    src = q1("source", "received")
                    if src == "alert":
                        return self._json({"ok": True, "path": "dispatcher.log",
                                           "lines": tail(os.path.join(LOG_DIR, "dispatcher.log"),
                                                         int(q1("n", "150") or 150))})
                    if src == "sweeper":
                        return self._json({"ok": True, "path": "sweeper.log",
                                           "lines": tail(os.path.join(LOG_DIR, "sweeper.log"),
                                                         int(q1("n", "150") or 150))})
                    return self._json(newest_received(int(q1("n", "150") or 150)))
                if path == "/api/logs/search":
                    return self._json(search_archive(q1("q"), host=(q1("host") or None),
                                                     limit=int(q1("limit", "500") or 500)))
            except Exception as e:
                sys.stderr.write("logs endpoint error on %s: %s: %s\n"
                                 % (path, type(e).__name__, e))
                sys.stderr.flush()
                return self._json({"ok": False, "err": "%s: %s" % (type(e).__name__, e)}, 200)
        return self._json({"ok": False, "err": "not found"}, 404)

    def do_POST(self):
        if not self._auth_ok():
            return self._need_auth()
        # CSRF/clickjacking guard: require our custom header + JSON content type.
        if self.headers.get("X-Alert-UI") != "1":
            return self._json({"ok": False, "err": "missing X-Alert-UI header"}, 400)
        path = self.path.split("?", 1)[0]
        if not path.startswith("/api/"):
            return self._json({"ok": False, "err": "not found"}, 404)
        if path == "/api/backup/import":
            return self._import_backup()
        key = path[len("/api/"):]
        fn = API_POST.get(key)
        if not fn:
            return self._json({"ok": False, "err": "unknown endpoint"}, 404)
        try:
            n = int(self.headers.get("Content-Length", 0))
            d = json.loads(self.rfile.read(n) or b"{}")
        except Exception as e:
            return self._json({"ok": False, "err": "bad json: %s" % e}, 400)
        try:
            return self._json(fn(d))
        except Exception as e:
            return self._json({"ok": False, "err": "%s: %s" % (type(e).__name__, e)}, 500)

    def _import_backup(self):
        """Upload a backup tarball (raw body) into BACKUP_DIR. Filename from ?name=."""
        q = parse_qs(urlparse(self.path).query)
        name = os.path.basename((q.get("name", [""])[0]))
        if not _BACKUP_NAME.match(name):
            return self._json({"ok": False, "err": "name must be *.tar.gz or *.tar.gz.enc"}, 400)
        try:
            n = int(self.headers.get("Content-Length", 0))
        except ValueError:
            n = 0
        if n <= 0 or n > 50 * 1024 * 1024:
            return self._json({"ok": False, "err": "empty or too large (max 50MB)"}, 400)
        os.makedirs(BACKUP_DIR, exist_ok=True)
        dest = os.path.join(BACKUP_DIR, name)
        if os.path.exists(dest):
            return self._json({"ok": False, "err": "a backup with that name already exists"}, 409)
        data = self.rfile.read(n)
        tmp = dest + ".part"
        try:
            with open(tmp, "wb") as f:
                f.write(data)
            os.chmod(tmp, 0o600)
            os.replace(tmp, dest)
        except OSError as e:
            try:
                os.remove(tmp)
            except OSError:
                pass
            return self._json({"ok": False, "err": str(e)}, 500)
        return self._json({"ok": True, "name": name})


def _display_host(bind):
    """A concrete, reachable address to print when bind is a wildcard.

    The server still listens on every interface; this only makes the logged URL
    clickable. In a host-network container it resolves to the host's own IP.
    """
    if bind and bind not in ("0.0.0.0", "*", "::", "::0", "[::]", "0.0.0.0/0"):
        return bind
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.connect(("1.1.1.1", 80))   # no packets sent; picks the source IP
            ip = s.getsockname()[0]
        finally:
            s.close()
        if ip:
            return ip
    except Exception:
        pass
    try:
        return socket.gethostbyname(socket.gethostname()) or bind
    except Exception:
        return bind


def _normalize_bind(b):
    """Tidy the configured bind address. Blank / wildcard spellings mean
    'all interfaces'. Whitespace is stripped (a stray space is a classic cause
    of gaierror on bind)."""
    b = (b or "").strip()
    if b.lower() in ("", "*", "any", "all", "0.0.0.0/0"):
        return "0.0.0.0"
    return b


def serve():
    if yaml is None:
        sys.exit("python3-yaml required")
    cfg = load_webui_cfg()
    cfg["bind"] = _normalize_bind(cfg.get("bind"))
    Handler.cfg = cfg
    if cfg["auth"] == "basic" and not read_pass_hash():
        print("WARNING: auth=basic but no password set; refusing to start. "
              "Run: alert-webui.py --set-password", file=sys.stderr)
        sys.exit(2)
    # A bad 'bind' (an unresolvable hostname, an address not on this box, a
    # stray space) must never crash-loop a supervised service: fall back to all
    # interfaces and say why, rather than exiting non-zero over and over.
    try:
        httpd = ThreadingHTTPServer((cfg["bind"], cfg["port"]), Handler)
    except OSError as e:
        if cfg["bind"] != "0.0.0.0":
            print("alert-webui: cannot bind to %r (%s); falling back to 0.0.0.0 "
                  "(all interfaces). Fix 'bind' in webui.yaml to silence this."
                  % (cfg["bind"], e), file=sys.stderr, flush=True)
            cfg["bind"] = "0.0.0.0"
            Handler.cfg = cfg
            httpd = ThreadingHTTPServer((cfg["bind"], cfg["port"]), Handler)
        else:
            raise
    scheme = "http"
    if cfg["tls"]:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(cfg["tls_cert"], cfg["tls_key"])
        httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
        scheme = "https"
    disp = _display_host(cfg["bind"])
    note = "" if disp == cfg["bind"] else " (bind %s)" % cfg["bind"]
    print("alert-webui %s serving on %s://%s:%d%s (auth=%s, tls=%s)"
          % (__version__, scheme, disp, cfg["port"], note, cfg["auth"], cfg["tls"]),
          flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass


def main(argv):
    if "--check" in argv:
        cfg = load_webui_cfg()
        print("webui config OK: bind=%s port=%d auth=%s tls=%s"
              % (cfg["bind"], cfg["port"], cfg["auth"], cfg["tls"]))
        return 0
    if "--hash-password" in argv:
        pw = sys.stdin.readline().rstrip("\n")
        if not pw:
            print("empty password", file=sys.stderr); return 2
        print(hash_password(pw))
        return 0
    if "--set-password" in argv:
        pw = sys.stdin.readline().rstrip("\n")
        if not pw:
            print("empty password", file=sys.stderr); return 2
        write_pass_hash(pw)
        print("password hash written to %s" % PASS_FILE)
        return 0
    serve()
    return 0


HTML = r"""<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>syslog-alert-router</title>
<style>
:root{--bg:#0f1419;--panel:#1a2029;--line:#2b3440;--fg:#e6edf3;--mut:#8b98a5;
--acc:#4493f8;--ok:#3fb950;--warn:#d29922;--err:#f85149}
@media(prefers-color-scheme:light){:root{--bg:#f6f8fa;--panel:#fff;--line:#d0d7de;
--fg:#1f2328;--mut:#636c76;--acc:#0969da}}
*{box-sizing:border-box}body{margin:0;font:14px/1.5 system-ui,sans-serif;
background:var(--bg);color:var(--fg)}
header{display:flex;align-items:center;gap:12px;padding:10px 16px;
border-bottom:1px solid var(--line);background:var(--panel);position:sticky;top:0}
header h1{font-size:15px;margin:0;font-weight:600}
header .v{color:var(--mut);font-size:12px}
nav{display:flex;flex-wrap:wrap;gap:4px;padding:8px 12px;border-bottom:1px solid var(--line)}
nav button{background:none;border:1px solid transparent;color:var(--mut);
padding:6px 12px;border-radius:6px;cursor:pointer;font-size:13px}
nav button.on{background:var(--panel);color:var(--fg);border-color:var(--line)}
main{padding:16px;max-width:1000px;margin:0 auto}
section{display:none}section.on{display:block}
h2{font-size:15px;margin:4px 0 12px}
table{width:100%;border-collapse:collapse;margin:8px 0;font-size:13px}
th,td{text-align:left;padding:6px 8px;border-bottom:1px solid var(--line);vertical-align:top}
th{color:var(--mut);font-weight:600}
.card{background:var(--panel);border:1px solid var(--line);border-radius:8px;padding:14px;margin:10px 0}
label{display:block;color:var(--mut);font-size:12px;margin:8px 0 2px}
input,select,textarea{width:100%;background:var(--bg);color:var(--fg);
border:1px solid var(--line);border-radius:6px;padding:6px 8px;font:inherit}
textarea{min-height:52px;font-family:ui-monospace,monospace}
button.act{background:var(--acc);color:#fff;border:none;border-radius:6px;
padding:7px 14px;cursor:pointer;font-size:13px}
button.sec{background:none;border:1px solid var(--line);color:var(--fg);
border-radius:6px;padding:6px 12px;cursor:pointer;font-size:12px}
button.danger{color:var(--err);border-color:var(--err)}
pre{background:var(--bg);border:1px solid var(--line);border-radius:6px;padding:10px;
overflow:auto;font-size:12px;max-height:340px;white-space:pre-wrap}
.row{display:grid;grid-template-columns:1fr 1fr;gap:10px}
.mut{color:var(--mut)}.pill{font-size:11px;padding:1px 6px;border:1px solid var(--line);border-radius:10px}
#toast{position:fixed;bottom:16px;left:50%;transform:translateX(-50%);
background:var(--panel);border:1px solid var(--line);border-radius:8px;padding:10px 16px;
display:none;max-width:90%;box-shadow:0 4px 16px rgba(0,0,0,.3)}
#toast.err{border-color:var(--err)}#toast.ok{border-color:var(--ok)}
</style></head><body>
<header><h1>syslog-alert-router</h1><span class="v" id="ver"></span>
<span style="flex:1"></span><button class="sec" onclick="loadAll()">Refresh</button></header>
<nav id="nav"></nav>
<div id="diskbanner" style="display:none"></div>
<main>
 <section id="s-status" class="on"><h2>Status</h2>
   <div class="card"><pre id="status">loading...</pre></div>
   <h2>Recent alerts</h2><div class="card"><pre id="recent"></pre></div></section>
 <section id="s-rules"><h2>Alert rules <span class="mut" id="mm"></span></h2>
   <div id="rules"></div>
   <div class="card"><b>Add / edit rule</b><div id="ruleform"></div></div></section>
 <section id="s-recipients"><h2>Recipient groups</h2><div id="groups"></div>
   <div class="card"><b>Add / edit group</b>
     <label>Name</label><input id="g-name">
     <label>Emails (comma-separated)</label><input id="g-emails">
     <button class="act" onclick="groupSet()">Save group</button></div></section>
 <section id="s-templates"><h2>Email templates</h2>
   <p class="mut" style="font-size:12px;margin:0 0 8px">Each template has a plain-text
     (<code>.txt</code>) and an optional HTML (<code>.html</code>) body. Rules pick a template
     by name; <code>generic</code> is the fallback. Placeholders: <span id="tpl-vars"></span></p>
   <div style="display:flex;gap:16px;flex-wrap:wrap">
     <div style="min-width:180px"><div id="tpl-list"></div>
       <div class="card" style="margin-top:8px"><b>New template</b>
         <label>Name</label><input id="tpl-new-name" placeholder="e.g. ssh_alert">
         <button class="sec" style="margin-top:6px" onclick="tplNew()">Create</button></div></div>
     <div style="flex:1;min-width:320px">
       <div class="card">
         <div style="display:flex;gap:8px;align-items:center">
           <b id="tpl-editing">(select a template)</b><span style="flex:1"></span>
           <span id="tpl-mode-wrap" style="display:none">
             <select id="tpl-mode" onchange="tplModeChange()"><option value="visual">Visual</option><option value="source">HTML source</option></select></span>
           <select id="tpl-fmt" onchange="tplFmtChange()"><option value="txt">text (.txt)</option><option value="html">HTML (.html)</option></select>
         </div>
         <div id="tpl-toolbar" style="display:none;gap:3px;flex-wrap:wrap;margin-top:8px;align-items:center">
           <button type=button class=sec onmousedown="event.preventDefault()" onclick="exec('bold')"><b>B</b></button>
           <button type=button class=sec onmousedown="event.preventDefault()" onclick="exec('italic')"><i>I</i></button>
           <button type=button class=sec onmousedown="event.preventDefault()" onclick="exec('underline')" style="text-decoration:underline">U</button>
           <button type=button class=sec onmousedown="event.preventDefault()" onclick="exec('formatBlock','H1')">H1</button>
           <button type=button class=sec onmousedown="event.preventDefault()" onclick="exec('formatBlock','H2')">H2</button>
           <button type=button class=sec onmousedown="event.preventDefault()" onclick="exec('formatBlock','P')">¶</button>
           <button type=button class=sec onmousedown="event.preventDefault()" onclick="exec('insertUnorderedList')">• List</button>
           <button type=button class=sec onmousedown="event.preventDefault()" onclick="exec('insertOrderedList')">1. List</button>
           <button type=button class=sec onmousedown="event.preventDefault()" onclick="tplLink()">Link</button>
           <button type=button class=sec onmousedown="event.preventDefault()" onclick="tplInsertTable()">Table</button>
           <button type=button class=sec onmousedown="event.preventDefault()" onclick="exec('removeFormat')">Clear</button>
           <select id="tpl-insvar" onmousedown="event.stopPropagation()" onchange="tplInsertVar(this.value);this.value=''"><option value="">Insert {{…}}</option></select>
         </div>
         <div id="tpl-wysiwyg" contenteditable="true" style="display:none;min-height:220px;margin-top:8px;padding:10px;border:1px solid var(--line);border-radius:6px;background:#fff;color:#111;overflow:auto"></div>
         <textarea id="tpl-body" style="min-height:220px;margin-top:8px" placeholder="Template body with {{host}} {{message}} ..."></textarea>
         <div style="display:flex;gap:8px;margin-top:8px;flex-wrap:wrap">
           <button class="act" onclick="tplSave()">Save</button>
           <button class="sec" onclick="tplPreview()">Preview (sample)</button>
           <button class="sec danger" onclick="tplDelete()">Delete template</button>
         </div>
       </div>
       <div class="card"><b>Preview</b><div id="tpl-preview"><span class=mut>(click Preview)</span></div></div>
     </div>
   </div></section>
 <section id="s-relays"><h2>Relays</h2><div id="relays"></div>
   <div class="card"><b>Add relay</b><div id="relayform"></div></div>
   <div class="card"><b>Relay groups — send to several relays at once</b>
     <p class=mut style="font-size:12px;margin:4px 0 8px">A group delivers to a set of relays in one of two ways: <b>all</b> fans the alert out to every slot at once (e.g. email <i>and</i> Discord); <b>failover</b> tries slots in order and stops at the first success. A slot can itself hold several relays for a failover chain within it. Reference a group from a rule or the default order as <code>@name</code>.</p>
     <div id="relaygroups"></div></div></section>
 <section id="s-archive"><h2>Archive &amp; settings</h2><div id="archive"></div></section>
 <section id="s-logs"><h2>Received logs</h2>
   <div class="card">
     <div style="display:flex;flex-wrap:wrap;gap:8px;align-items:end">
       <div><label>Source</label><select id="lg-src" onchange="logSrcChange()">
         <option value="received">Received syslog (archive)</option>
         <option value="alert">Alert log (dispatcher)</option>
         <option value="sweeper">Sweeper log</option></select></div>
       <div id="lg-hostwrap"><label>Host</label><select id="lg-host" onchange="logHostChange()"></select></div>
       <div id="lg-datewrap"><label>Date</label><select id="lg-date" onchange="logDateChange()"></select></div>
       <div id="lg-filewrap"><label>File</label><select id="lg-file"></select></div>
       <button class="act" onclick="logView()">View</button>
       <label style="display:flex;align-items:center;gap:4px;margin:0">
         <input type="checkbox" id="lg-live" style="width:auto" onchange="logLiveToggle()"> live tail</label>
     </div>
     <div style="display:flex;gap:8px;margin-top:8px">
       <input id="lg-q" placeholder="search text or /regex/ across recent received logs"
         onkeydown="if(event.key=='Enter')logSearch()" style="flex:1">
       <button class="sec" onclick="logSearch()">Search</button>
       <button class="sec" onclick="logInit()">↻ Reload index</button></div>
     <p class="mut" id="lg-info" style="font-size:12px;margin:6px 0 0"></p>
   </div>
   <div class="card"><pre id="lg-out">(choose a source and View, or search)</pre></div></section>
 <section id="s-ruletest"><h2>Rule test <span class="mut" id="rt-mm"></span></h2>
   <p class="mut" style="font-size:12px;margin:0 0 8px">Run your rules against sample
     or recorded log lines. By default this is non-destructive — no email is sent and dedup
     state is untouched. Turn on <b>Live mode</b> below to send a real alert for a chosen match.</p>
   <div class="card">
     <label>Source</label>
     <select id="rt-src" onchange="rtSrcChange()">
       <option value="paste">Paste sample lines</option>
       <option value="archive">Replay from received-log archive</option></select>
     <div id="rt-paste">
       <div class="row"><div><label>Host (applied to all lines)</label><input id="rt-host" value="test-host"></div>
       <div><label>Program (optional)</label><input id="rt-prog"></div></div>
       <label>Log lines (one per line)</label>
       <textarea id="rt-text" style="min-height:120px" placeholder="kernel: Out of memory: Killed process 1&#10;sshd: session opened for user root"></textarea>
     </div>
     <div id="rt-archive" style="display:none">
       <div class="row"><div><label>Host</label><select id="rt-ahost" onchange="rtAHostChange()"></select></div>
       <div><label>File</label><select id="rt-afile"></select></div></div>
       <p class="mut" style="font-size:12px;margin:4px 0">Replays up to 500 lines from the chosen file through the rule engine.</p>
     </div>
     <label style="display:flex;align-items:center;gap:6px;margin-top:10px">
       <input type="checkbox" id="rt-live" style="width:auto" onchange="gE('rt-liveopts').style.display=this.checked?'block':'none';if(RTRESULTS.length)renderRuleTest(RTRESULTS)">
       <b style="color:#c0392b">Live mode</b> — allow actually sending matched lines</label>
     <div id="rt-liveopts" style="display:none;margin-top:4px">
       <p class="mut" style="color:#c0392b;font-size:12px;margin:4px 0">⚠ Each matched line gets a <b>Send live</b> link that delivers a <b>real</b> alert through that rule's recipients and relay plan (fan-out groups included). Dedup and digest are bypassed, and you confirm each send.</p>
       <label>Override recipient(s) — optional, comma-separated (blank = the rule's own group(s))</label>
       <input id="rt-to" placeholder="you@example.com — send the test to yourself instead of real recipients">
     </div>
     <button class="act" style="margin-top:8px" onclick="rtRun()">Test rules</button>
   </div>
   <div id="rt-results"></div></section>
 <section id="s-tools"><h2>Tools</h2>
   <div class="card"><b>Disk space</b>
     <div id="disk-usage" class="mut" style="font-size:12px;margin:6px 0">loading…</div>
     <div class="row">
       <div><label>Prune archived logs older than (days)</label>
         <div style="display:flex;gap:6px"><input id="dc-days" value="30" style="max-width:90px">
         <button class="sec" onclick="diskCleanup('archive')">Prune</button></div></div>
       <div><label>Keep newest config backups</label>
         <div style="display:flex;gap:6px"><input id="dc-keep" value="5" style="max-width:90px">
         <button class="sec" onclick="diskCleanup('backups')">Trim</button></div></div>
     </div>
     <button class="sec" style="margin-top:6px" onclick="diskCleanup('vacuum')">Vacuum alert database</button>
   </div>
   <div class="card"><b>Dry-run a rule</b>
     <div class="row"><div><label>Host</label><input id="t-host" value="test-host"></div>
     <div><label>Program</label><input id="t-prog" value="test"></div></div>
     <label>Message</label><input id="t-msg" placeholder="kernel: Out of memory...">
     <button class="act" onclick="doTest()">Dry-run</button></div>
   <div class="card"><b>Send test email</b>
     <div class="row"><div><label>To</label><input id="mt-to"></div>
     <div><label>Relay</label><select id="mt-relay"><option value="">(default chain)</option></select></div></div>
     <button class="act" onclick="doMailtest()">Send test</button></div>
   <div class="card"><b>Actions</b><div style="display:flex;gap:8px;flex-wrap:wrap;margin-top:8px">
     <button class="sec" onclick="action('validate')">Validate</button>
     <button class="sec" onclick="action('regen')">Regenerate + reload</button>
     <button class="sec" onclick="action('sweep')">Run sweep now</button>
     <button class="sec" onclick="action('setup-mta')">Configure mail relay</button>
     <button class="sec danger" onclick="if(confirm('Run full install/reinstall?'))action('install')">Install / update</button>
   </div></div>
   <div class="card"><b>Config backup &amp; restore</b>
     <p class="mut" style="font-size:12px;margin:4px 0">Backs up rules, recipients, relays,
       templates, secrets and TLS (not logs or the dedup DB). Backups contain secrets — encrypt
       them or keep them safe.</p>
     <div style="display:flex;gap:8px;flex-wrap:wrap;align-items:end">
       <div><label>Password (optional — AES-256 encrypt)</label><input id="bk-pw" type="password" placeholder="leave blank for none"></div>
       <button class="act" onclick="doBackup()">Create backup now</button>
     </div>
     <div style="display:flex;gap:8px;flex-wrap:wrap;align-items:end;margin-top:8px">
       <div><label>Import a backup file (.tar.gz or .tar.gz.enc)</label><input id="bk-file" type="file" accept=".gz,.enc"></div>
       <button class="sec" onclick="doImport()">Import</button>
     </div>
     <div id="backups" style="margin-top:8px"></div></div>
   <div class="card"><b>Output</b><pre id="out">(actions print here)</pre></div></section>
 <section id="s-cert"><h2>Certificates (TLS)</h2>
   <p class="mut" style="font-size:12px;margin:4px 0">One keypair
     (<code>/etc/alerts/tls/{cert,key}.pem</code>) secures <b>both</b> the syslog TLS
     listener on <b>6514</b> and this web GUI's HTTPS. Installing a new certificate
     reloads syslog-ng and restarts this GUI — <b>the page will reconnect in a few
     seconds</b> after you apply a change.</p>
   <div class="card"><b>Current certificate</b>
     <button class="sec" style="float:right" onclick="renderCert()">Refresh</button>
     <pre id="cert-status">(loading…)</pre></div>
   <div class="card"><b>Regenerate self-signed</b>
     <div class="row"><div><label>Common name (CN)</label><input id="cs-cn" placeholder="blank = hostname -f"></div>
       <div><label>Days valid</label><input id="cs-days" value="3650"></div></div>
     <label>Extra SANs (comma-separated; IPs become IP:, names become DNS:)</label>
     <input id="cs-san" placeholder="syslog.example.net, 10.0.0.9">
     <button class="act" onclick="certSelfSigned()">Generate &amp; install</button></div>
   <div class="card"><b>Paste / import a certificate</b>
     <label>Certificate PEM (paste the leaf; append intermediates for a fullchain)</label>
     <textarea id="ci-cert" rows="5" placeholder="-----BEGIN CERTIFICATE-----" style="width:100%;font-family:monospace;font-size:12px"></textarea>
     <label>Private key PEM</label>
     <textarea id="ci-key" rows="5" placeholder="-----BEGIN PRIVATE KEY-----" style="width:100%;font-family:monospace;font-size:12px"></textarea>
     <label>Intermediate chain PEM (optional — only if not already in the certificate box)</label>
     <textarea id="ci-chain" rows="3" placeholder="(optional)" style="width:100%;font-family:monospace;font-size:12px"></textarea>
     <button class="act" onclick="certImport()">Validate &amp; install</button></div>
   <div class="card"><b>Fetch (pull) from a host</b>
     <p class="mut" style="font-size:12px;margin:4px 0">This box pulls the pair over scp
       using a dedicated ed25519 key with a pinned known-hosts file. First create the key
       and authorize its public half on the source account; a daily timer re-fetches.</p>
     <label>Source (<code>user@host:/path/to/dir</code> holding the cert &amp; key)</label>
     <input id="cf-source" placeholder="certsync@vault:/certs/syslog">
     <div class="row"><div><label>Cert filename</label><input id="cf-cert" placeholder="fullchain.pem"></div>
       <div><label>Key filename</label><input id="cf-key" placeholder="privkey.pem"></div></div>
     <button class="act" onclick="certFetch()">Set source, fetch &amp; install</button>
     <button class="sec" onclick="certFetchKey()">Create / show fetch key</button>
     <pre id="cert-fetchpub" style="font-size:12px;display:none"></pre></div>
   <div class="card"><b>Push receiver (from a central cert manager)</b>
     <p class="mut" style="font-size:12px;margin:4px 0">Wire-compatible with the
       <code>--cert-receive</code> push protocol: your manager streams the cert+key over SSH to a
       restricted user; no root, no scp. Paste the <b>deployer's public key</b> to set it up
       (switches the mode to <code>push</code>):</p>
     <label>Deployer SSH public key</label>
     <input id="cps-pub" placeholder="ssh-ed25519 AAAA... deployer">
     <label>Lock to deployer address/CIDR (optional)</label>
     <input id="cps-from" placeholder="10.0.0.5 or 10.0.0.0/24">
     <button class="act" onclick="certPushSetup()">Set up push receiver</button>
     <p class="mut" style="font-size:12px;margin:6px 0 0">The manager then pushes with:</p>
     <pre id="cert-pushcmd" style="font-size:12px">(set up the receiver to see the exact command)</pre></div>
   <div class="card"><b>Issue via ACME (acme.sh, DNS-01)</b>
     <p class="mut" style="font-size:12px;margin:4px 0">Requires acme.sh installed and the DNS
       provider's API env vars set for the service. acme.sh registers its own auto-renewal.</p>
     <div class="row"><div><label>Domain</label><input id="ca-domain" placeholder="syslog.example.net"></div>
       <div><label>DNS provider</label><input id="ca-dns" placeholder="dns_cf (Cloudflare), dns_route53, …"></div></div>
     <button class="act" onclick="certAcme()">Issue &amp; install</button></div>
   <div class="card"><b>Output</b><pre id="cert-out">(certificate actions print here)</pre></div></section>
</main>
<div id="toast"></div>
<script>
const TABS=[["status","Status"],["rules","Rules"],["recipients","Recipients"],
["templates","Templates"],["relays","Relays"],["archive","Archive"],["logs","Logs"],
["ruletest","Rule Test"],["tools","Tools"],["cert","Certificates"]];
let CFG={}, LOGIDX=null, LIVETIMER=null, RTRESULTS=[], TEMPLATES=[], TPLVARS=[], RL_EDITING="";
let RG_EDIT="", RG_SEQ=0;
const $=s=>document.querySelector(s), esc=s=>(s==null?"":String(s))
 .replace(/[&<>"]/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;"}[c]));
// Explicit element access (hyphenated ids are NOT valid JS identifiers / globals).
const gE=id=>document.getElementById(id);
const gV=id=>{const e=gE(id);return e?e.value:"";};
const gC=id=>{const e=gE(id);return e?e.checked:false;};
const sV=(id,v)=>{const e=gE(id);if(e)e.value=(v==null?"":v);};
const sC=(id,v)=>{const e=gE(id);if(e)e.checked=!!v;};
function toast(m,ok){const t=$("#toast");t.textContent=m;t.className=ok?"ok":"err";
 t.style.display="block";setTimeout(()=>t.style.display="none",ok?2500:6000);}
function nav(){$("#nav").innerHTML=TABS.map(([id,l],i)=>
 `<button class="${i==0?'on':''}" data-t="${id}" onclick="show('${id}')">${l}</button>`).join("");}
function show(id){document.querySelectorAll("section").forEach(s=>s.classList.remove("on"));
 document.querySelectorAll("nav button").forEach(b=>b.classList.toggle("on",b.dataset.t==id));
 $("#s-"+id).classList.add("on");
 if(id!="logs")logLiveStop();
 if(id=="logs"&&(!LOGIDX||LOGIDX.ok===false||(LOGIDX.files|0)===0))logInit();
 if(id=="cert")renderCert();}
async function api(path,body){const r=await fetch("/api/"+path,{method:body?"POST":"GET",
 headers:body?{"Content-Type":"application/json","X-Alert-UI":"1"}:{},
 body:body?JSON.stringify(body):undefined});
 if(!r.ok&&r.status==401){toast("auth required");throw 0;}return r.json();}
async function act(path,body){const r=await api(path,body||{});
 if(r.ok===false){toast(r.err||"failed");} else {toast("done",true);}
 if(r.out||r.err)$("#out").textContent=((r.out||"")+(r.err||"")).trim()||"(ok)";
 return r;}
async function loadAll(){
 const st=await api("status");$("#ver").textContent="v"+st.version;
 $("#status").textContent=st.status||"";$("#recent").textContent=(st.recent||[]).join("\n")||"(none)";
 CFG=await api("config");
 try{const t=await api('templates');TEMPLATES=(t&&t.templates)||[];TPLVARS=(t&&t.vars)||[];}catch(e){TEMPLATES=[];}
 renderRules();renderGroups();renderRelays();renderRelayGroups();renderArchive();renderRuleForm();renderRelayForm();renderToolsRelays();renderBackups();renderTemplates();loadDisk();}
function fmtBytes(n){if(n==null)return'?';const u=['B','KB','MB','GB','TB'];let i=0,v=n;while(v>=1024&&i<u.length-1){v/=1024;i++;}return v.toFixed(v<10&&i>0?1:0)+u[i];}
async function loadDisk(){let d;try{d=await api('disk');}catch(e){return;}
 const bn=gE('diskbanner');
 if(bn){if(d.low&&d.worst){const w=d.worst;
    bn.style.display='block';bn.style.cssText='display:block;background:#c0392b;color:#fff;padding:8px 14px;font-size:13px';
    bn.innerHTML='⚠ <b>Low disk space:</b> '+w.pct_free+'% free ('+fmtBytes(w.free)+' of '+fmtBytes(w.total)+') on <b>'+esc(w.path)+'</b>. '
      +'Use <b>Tools → Disk space</b> to reclaim space.';}
   else{bn.style.display='none';bn.innerHTML='';}}
 const el=gE('disk-usage');if(el){const fs=(d.filesystems)||[];
   el.innerHTML=fs.length?('<table><tr><th>Path</th><th>Used</th><th>Free</th><th>Size</th></tr>'
     +fs.map(f=>{const warn=f.pct_free<=d.warn_pct;return '<tr><td>'+esc(f.path)+'</td>'
       +'<td'+(warn?' style="color:#c0392b;font-weight:600"':'')+'>'+f.pct_used+'%</td>'
       +'<td>'+fmtBytes(f.free)+'</td><td>'+fmtBytes(f.total)+'</td></tr>';}).join('')+'</table>')
     :'(disk info unavailable)';}}
async function diskCleanup(what){let body={what:what},msg;
 if(what==='archive'){const days=gV('dc-days')||'30';body.days=days;
   msg='Delete archived log files older than '+days+' day(s)? This cannot be undone.';}
 else if(what==='backups'){const keep=gV('dc-keep')||'5';body.keep=keep;
   msg='Delete all but the newest '+keep+' config backup(s)?';}
 else if(what==='vacuum'){msg='Vacuum (compact) the alert database now?';}
 if(!confirm(msg))return;
 toast('working…',true);
 const r=await act('disk/cleanup',body);
 if(r&&r.ok!==false){toast(r.msg||'done',true);loadDisk();if(what==='backups')renderBackups();}
 else toast('cleanup failed: '+((r&&r.err)||'error'),false);}
async function renderBackups(){const el=gE('backups');if(!el)return;
 let r;try{r=await api('backups');}catch(e){el.textContent="(backup list unavailable)";return;}
 const b=(r&&r.backups)||[];
 if(!b.length){el.innerHTML='<span class=mut>No backups yet in '+esc((r&&r.dir)||'')+'.</span>';return;}
 let h='<table><tr><th>Backup</th><th>Size</th><th>When</th><th></th></tr>';
 b.forEach(x=>{const kb=(x.size/1024).toFixed(0);const dt=new Date(x.mtime*1000).toLocaleString();
  const lock=x.enc?' 🔒':'';
  h+=`<tr><td style="font-family:monospace;font-size:12px">${esc(x.name)}${lock}</td><td>${kb}k</td><td>${esc(dt)}</td>`
   +`<td><a class=sec style="text-decoration:none;padding:4px 10px;border:1px solid var(--line);border-radius:6px" href="/api/backup/get?name=${encodeURIComponent(x.name)}">download</a> `
   +`<button class="sec" onclick='doRestore(${JSON.stringify(x.name)},${x.enc?'true':'false'})'>restore</button> `
   +`<button class="sec danger" onclick='doDelete(${JSON.stringify(x.name)})'>delete</button></td></tr>`;});
 el.innerHTML=h+'</table>';}
async function doBackup(){const pw=gV('bk-pw');
 const r=await act('backup',pw?{password:pw}:{});
 if(r&&r.name)toast('backup created: '+r.name+(pw?' (encrypted)':''),true);
 sV('bk-pw','');renderBackups();}
async function doRestore(name,enc){
 if(!confirm('Restore config from '+name+'? This replaces the current config and regenerates. A pre-restore snapshot is saved automatically.'))return;
 const body={name};
 if(enc){const pw=prompt('This backup is encrypted. Enter its password:');if(!pw)return;body.password=pw;}
 const r=await act('restore',body);if(r&&r.ok!==false){toast('restored '+name,true);loadAll();}}
async function doDelete(name){if(!confirm('Delete backup '+name+'? This cannot be undone.'))return;
 const r=await act('backup/delete',{name});if(r&&r.ok!==false){toast('deleted '+name,true);renderBackups();}}
async function doImport(){const inp=gE('bk-file');const f=inp&&inp.files&&inp.files[0];
 if(!f){toast('choose a file to import');return;}
 if(f.size>50*1024*1024){toast('file too large (max 50MB)');return;}
 const buf=await f.arrayBuffer();
 const name=f.name.replace(/[^A-Za-z0-9._-]/g,'_');
 const r=await fetch('/api/backup/import?name='+encodeURIComponent(name),
   {method:'POST',headers:{'X-Alert-UI':'1','Content-Type':'application/octet-stream'},body:buf});
 let j={};try{j=await r.json();}catch(e){}
 if(j.ok){toast('imported '+j.name,true);inp.value='';renderBackups();}
 else toast(j.err||'import failed ('+r.status+')');}
async function renderCert(){const el=gE('cert-status');if(!el)return;el.textContent='(loading…)';
 try{const r=await api('cert');el.textContent=((r.out||'')+(r.err||'')).trim()||'(no certificate info)';
  const user=r.push_user||'ddcertpush';const host=r.host||location.hostname||'this-host';const pc=gE('cert-pushcmd');
  if(pc)pc.textContent='cat fullchain.pem privkey.pem | ssh -i KEY '+user+'@'+host;
  const fp=gE('cert-fetchpub');
  if(fp){if(r.fetch_pub){fp.style.display='block';fp.textContent='fetch key public half (authorize on the source account):\n'+r.fetch_pub;}else{fp.style.display='none';}}}
 catch(e){el.textContent='(status unavailable)';}}
async function certAct(path,body,label){const o=gE('cert-out');if(o)o.textContent='working… '+(label||'');
 let r;try{r=await api(path,body);}
 catch(e){if(o)o.textContent='request dropped (the GUI may be restarting to apply the new certificate) — reloading…';setTimeout(()=>location.reload(),4500);return;}
 const txt=((r.out||'')+(r.err||'')).trim();if(o)o.textContent=txt||(r.ok===false?(r.err||'failed'):'(ok)');
 if(r.ok===false){toast(r.err||'failed');return r;}
 toast('certificate updated — GUI reconnecting…',true);
 setTimeout(()=>location.reload(),4500);return r;}
function certSelfSigned(){certAct('cert/self-signed',{cn:gV('cs-cn'),san:gV('cs-san'),days:gV('cs-days')},'generating self-signed…');}
function certImport(){const cert=gV('ci-cert'),key=gV('ci-key');
 if(!/BEGIN CERTIFICATE/.test(cert)){toast('paste a certificate PEM');return;}
 if(!/BEGIN (RSA |EC |ENCRYPTED )?PRIVATE KEY/.test(key)){toast('paste a private key PEM');return;}
 certAct('cert/import',{cert,key,chain:gV('ci-chain')},'importing…');}
function certFetch(){const source=gV('cf-source');
 if(!source){toast('a fetch source (user@host:/path) is required');return;}
 certAct('cert/fetch',{source,fetch_cert:gV('cf-cert'),fetch_key:gV('cf-key')},'fetching…');}
async function certFetchKey(){const o=gE('cert-out');if(o)o.textContent='creating/reading fetch key…';
 let r;try{r=await api('cert/fetch-key',{});}catch(e){if(o)o.textContent='request failed';return;}
 if(o)o.textContent=((r.out||'')+(r.err||'')).trim()||'(no output)';
 if(r.ok===false){toast(r.err||'failed');return;}
 renderCert();}
function certPushSetup(){const pubkey=gV('cps-pub');
 if(!/^(ssh-ed25519|ssh-rsa|ecdsa-)/.test(pubkey)){toast('paste the deployer SSH public key');return;}
 certAct('cert/push-setup',{pubkey,from:gV('cps-from')},'setting up push receiver…');}
function certAcme(){const domain=gV('ca-domain'),dns=gV('ca-dns');
 if(!domain||!dns){toast('domain and DNS provider are required');return;}
 certAct('cert/acme',{domain,dns},'issuing via ACME (this can take a minute)…');}
function renderToolsRelays(){const sel=gE('mt-relay');if(!sel)return;
 const cur=sel.value;
 sel.innerHTML='<option value="">(default chain)</option>'+relayOpts();
 const have=[...sel.options].some(o=>o.value===cur);
 if(cur&&have)sel.value=cur;}
function renderRules(){const a=CFG.alerts||{},mm=(CFG.settings||{}).match_mode||"first";
 $("#mm").textContent="(match_mode: "+mm+")  ";
 let h=`<table><tr><th>Order</th><th>Name</th><th>sev</th><th>→ recipients</th><th>relay</th><th>flags</th><th></th></tr>`;
 Object.keys(a).forEach((n,i)=>{const x=a[n]||{};let f=[];
  if(x.digest)f.push("digest");if(x.stop)f.push("stop");
  if(x.program)f.push("prog=~"+x.program);if(x.program_exclude)f.push("prog!="+x.program_exclude);
  if(x.host)f.push("host=~"+x.host);if(x.host_exclude)f.push("host!="+x.host_exclude);
  if(x.escalation_after)f.push("esc→"+(x.escalation_group||"")+"@"+x.escalation_after);
  const rel=x.relay||(x.relays?x.relays.join(","):"(default)");
  h+=`<tr><td>${i+1}</td><td><b>${esc(n)}</b><br><span class=mut style="font-family:monospace;font-size:11px">${esc(x.regex)}</span></td>
  <td>${esc(x.severity||"info")}</td><td>${esc(x.recipients)}</td><td>${esc(rel)}</td>
  <td>${f.map(z=>`<span class=pill>${esc(z)}</span>`).join(" ")}</td>
  <td><button class=sec onclick='editRule(${JSON.stringify(n)})'>edit</button>
  <button class="sec danger" onclick='delRule(${JSON.stringify(n)})'>del</button></td></tr>`;});
 h+="</table>";
 h+=`<div style="margin:8px 0"><label>Match mode</label>
  <select id=mmsel onchange="act('rule/match-mode',{value:this.value}).then(loadAll)">
  <option ${mm=='first'?'selected':''}>first</option><option ${mm=='all'?'selected':''}>all</option></select>
  <label>Evaluation order — Ctrl/Cmd-click rules in the order they should run (any not picked stay at the end)</label>
  <select id=ord multiple class=omulti size=4>${Object.keys(a).map(n=>`<option value="${esc(n)}">${esc(n)}</option>`).join('')}</select>
  <button class=sec onclick="act('rule/order',{order:getOrderedMulti('ord')}).then(loadAll)">Reorder</button></div>`;
 $("#rules").innerHTML=h;}
function setMulti(id,values){const el=gE(id);if(!el)return;
 const set=new Set([].concat(values==null?[]:values).map(String));
 [...el.options].forEach(o=>{o.selected=set.has(o.value);});}
function getMulti(id){const el=gE(id);if(!el)return "";
 return [...el.selectedOptions].map(o=>o.value).join(",");}
/* Ordered multi-select: like a plain multi-select but remembers the order in
   which options were Ctrl/Cmd-clicked, so it works for relay failover chains
   and for evaluation/failover ordering. Any <select multiple class=omulti>
   is tracked automatically via the delegated change listener below. */
document.addEventListener("change",function(e){const el=e.target;
 if(el&&el.tagName==="SELECT"&&el.multiple&&el.classList.contains("omulti")){
  const sel=new Set([...el.selectedOptions].map(o=>o.value));
  el._order=(el._order||[]).filter(v=>sel.has(v));
  [...el.selectedOptions].forEach(o=>{if(!el._order.includes(o.value))el._order.push(o.value);});}},true);
function getOrderedMulti(id){const el=gE(id);if(!el)return "";
 const sel=new Set([...el.selectedOptions].map(o=>o.value));
 let ord=(el._order||[]).filter(v=>sel.has(v));
 [...el.selectedOptions].forEach(o=>{if(!ord.includes(o.value))ord.push(o.value);});
 return ord.join(",");}
function setOrderedMulti(id,vals){const el=gE(id);if(!el)return;
 const arr=[].concat(vals==null?[]:vals).map(String);
 const have=new Set([...el.options].map(o=>o.value));
 const ordered=arr.filter(v=>have.has(v));const set=new Set(ordered);
 [...el.options].forEach(o=>{o.selected=set.has(o.value);});
 el._order=ordered.slice();}
/* <option> list of defined relays (in failover order) plus any relay groups,
   so a rule or the default chain can target a single relay OR a @group. */
function relayOpts(){const r=CFG.relays||{order:[],defs:{}};const defs=r.defs||{},grps=r.groups||{};
 const ord=(r.order||[]).filter(n=>!String(n).startsWith('@'));
 const names=ord.concat(Object.keys(defs).filter(n=>!ord.includes(n)));
 let h=names.map(n=>`<option value="${esc(n)}">${esc(n)} (${esc((defs[n]||{}).transport||'smtp')})</option>`).join("");
 const gnames=Object.keys(grps);
 if(gnames.length)h+='<optgroup label="groups (fan-out / failover)">'
   +gnames.map(n=>`<option value="@${esc(n)}">@${esc(n)} (${esc((grps[n]||{}).mode||'all')})</option>`).join("")+'</optgroup>';
 return h||'<option disabled>(no relays defined yet)</option>';}
/* Options for a group's slot picker: relays + other groups (never the group
   being edited, to keep it from referencing itself). */
function relayGroupOpts(){const r=CFG.relays||{order:[],defs:{}};const defs=r.defs||{},grps=r.groups||{};
 let h=Object.keys(defs).map(n=>`<option value="${esc(n)}">${esc(n)} (${esc((defs[n]||{}).transport||'smtp')})</option>`).join("");
 const gnames=Object.keys(grps).filter(n=>n!==RG_EDIT);
 if(gnames.length)h+='<optgroup label="nested groups">'
   +gnames.map(n=>`<option value="@${esc(n)}">@${esc(n)}</option>`).join("")+'</optgroup>';
 return h||'<option disabled>(no relays defined yet)</option>';}
function renderRuleForm(){
 const groups=Object.keys(CFG.groups||{});
 const relays=Object.keys((CFG.relays||{}).defs||{}).join(", ");
 const gopts=groups.map(g=>`<option value="${esc(g)}">${esc(g)}</option>`).join("")||'<option disabled>(no groups yet)</option>';
 const topts='<option value="">(default / generic)</option>'
   +TEMPLATES.map(t=>`<option value="${esc(t.name)}">${esc(t.name)}</option>`).join("");
 $("#ruleform").innerHTML=`
  <div class=row><div><label>Name</label><input id=r-name></div>
   <div><label>Severity</label><select id=r-sev>
     <option value="">(default: info)</option><option>critical</option><option>high</option>
     <option>medium</option><option>low</option><option>info</option></select></div></div>
  <label>Match regex</label><input id=r-regex>
  <div class=row>
   <div><label>Recipient group(s) — Ctrl/Cmd-click for multiple</label>
     <select id=r-rcp multiple size=3>${gopts}</select></div>
   <div><label>Relay(s) — Ctrl/Cmd-click; order = failover; none selected = default chain</label>
     <select id=r-relay multiple class=omulti size=4>${relayOpts()}</select></div></div>
  <div class=row><div><label>Program =~ (regex, blank=any)</label><input id=r-prog></div>
   <div><label>Program != (regex)</label><input id=r-progx></div></div>
  <div class=row><div><label>Host =~ (regex)</label><input id=r-host></div>
   <div><label>Host != (regex)</label><input id=r-hostx></div></div>
  <div class=row>
   <div><label>Template</label><select id=r-tpl>${topts}</select></div>
   <div><label>Escalate after (e.g. 4h) → group</label>
    <div style="display:flex;gap:6px"><input id=r-esc placeholder=4h><input id=r-escg placeholder=group></div></div></div>
  <label><input type=checkbox id=r-digest style=width:auto> digest only &nbsp;
   <input type=checkbox id=r-stop style=width:auto> stop after match (match_mode: all)</label>
  <button class=act style=margin-top:8px onclick=ruleSave()>Save rule</button>`;}
function editRule(n){const x=(CFG.alerts||{})[n]||{};show('rules');
 sV('r-name',n);sV('r-regex',x.regex);sV('r-sev',x.severity);
 setMulti('r-rcp',x.recipients);setOrderedMulti('r-relay',x.relays||(x.relay?[x.relay]:[]));
 sV('r-prog',x.program);sV('r-progx',x.program_exclude);
 sV('r-host',x.host);sV('r-hostx',x.host_exclude);sV('r-tpl',x.template||'');
 sV('r-esc',x.escalation_after);sV('r-escg',x.escalation_group);
 sC('r-digest',x.digest);sC('r-stop',x.stop);
 window.scrollTo(0,document.body.scrollHeight);}
async function ruleSave(){if(!gV('r-name')){toast("name required");return;}
 const d={name:gV('r-name'),regex:gV('r-regex'),severity:gV('r-sev'),
 recipients:getMulti('r-rcp'),relay:getOrderedMulti('r-relay'),program:gV('r-prog'),program_exclude:gV('r-progx'),
 host:gV('r-host'),host_exclude:gV('r-hostx'),template:gV('r-tpl'),
 escalation_after:gV('r-esc'),escalation_group:gV('r-escg'),
 digest:gC('r-digest'),stop:gC('r-stop')};
 const r=await act('rule/set',d);if(r.ok===false)return;
 await act('action',{cmd:'regen'});loadAll();}
async function delRule(n){if(!confirm("Delete rule "+n+"?"))return;
 await act('rule/del',{name:n});await act('action',{cmd:'regen'});loadAll();}
function renderGroups(){const g=CFG.groups||{};let h="<table><tr><th>Group</th><th>Emails</th><th></th></tr>";
 Object.keys(g).forEach(n=>{h+=`<tr><td><b>${esc(n)}</b></td><td>${esc([].concat(g[n]).join(", "))}</td>
  <td><button class=sec onclick='editGroup(${JSON.stringify(n)})'>edit</button>
  <button class="sec danger" onclick='delGroup(${JSON.stringify(n)})'>del</button></td></tr>`;});
 $("#groups").innerHTML=h+"</table>";}
function editGroup(n){show('recipients');sV('g-name',n);sV('g-emails',[].concat((CFG.groups||{})[n]).join(", "));}
async function groupSet(){if(!gV('g-name')){toast("name required");return;}
 const r=await act('group/set',{name:gV('g-name'),emails:gV('g-emails')});if(r.ok!==false)loadAll();}
async function delGroup(n){if(!confirm("Delete group "+n+"?"))return;await act('group/del',{name:n});loadAll();}
function renderRelays(){const r=CFG.relays||{order:[],defs:{}};let h=`<p class=mut>Failover order: ${esc((r.order||[]).join(" → "))||"(none)"}</p>
 <table><tr><th>Name</th><th>transport</th><th>target</th><th></th></tr>`;
 Object.keys(r.defs||{}).forEach(n=>{const x=r.defs[n]||{},t=x.transport||"smtp";let tgt="";
  if(t=="sendmail")tgt=x.sendmail||"(system)";
  else if(t=="apprise")tgt=((x.urls||[]).map(u=>u.split("://")[0]).join(", "))+" ("+((x.urls||[]).length)+")";
  else tgt=`${esc(x.host)}:${esc(x.port||25)} ${esc(x.security||"none")}${x.auth?" auth":""}`;
  h+=`<tr><td><b>${esc(n)}</b></td><td>${esc(t)}</td><td>${esc(tgt)}</td>
   <td><button class=sec onclick='testRelay(${JSON.stringify(n)})'>test</button>
   <button class=sec onclick='editRelay(${JSON.stringify(n)})'>edit</button>
   <button class=sec onclick='relayPass(${JSON.stringify(n)})'>secret</button>
   <button class="sec danger" onclick='delRelay(${JSON.stringify(n)})'>del</button></td></tr>`;});
 h+="</table><label>Default failover order — the chain any rule uses when it sets no relay of its own. Ctrl/Cmd-click relays in priority order (first = tried first).</label>"
  +"<select id=rord multiple class=omulti size=4>"+relayOpts()+"</select>"
  +"<button class=sec onclick=\"act('relay/order',{order:getOrderedMulti('rord')}).then(loadAll)\">Set default order</button>";
 const hasApprise=Object.values(r.defs||{}).some(x=>(x.transport||'')==='apprise');
 if(hasApprise)h+="<p class=mut style='font-size:12px;margin-top:8px'>Push/webhook (apprise) relays need the Apprise library on this box. "
  +"<button class=sec onclick=\"installApprise()\">Install Apprise library</button></p>";
 $("#relays").innerHTML=h;setOrderedMulti('rord',r.order||[]);}
function fmtMembers(ms){return (ms||[]).map(m=>Array.isArray(m)?'('+m.join(' → ')+')':m).join(', ')||'(empty)';}
function renderRelayGroups(){const grps=((CFG.relays||{}).groups)||{};const keys=Object.keys(grps);
 let h='<table><tr><th>Group</th><th>mode</th><th>delivers to</th><th></th></tr>';
 if(!keys.length)h+='<tr><td colspan=4 class=mut>No groups yet — build one below to send an alert to several relays at once.</td></tr>';
 keys.forEach(n=>{const g=grps[n]||{};h+=`<tr><td><b>@${esc(n)}</b></td><td>${esc(g.mode||'all')}</td>
   <td class=mut>${esc(fmtMembers(g.members))}</td>
   <td><button class=sec onclick='rgTest(${JSON.stringify(n)})'>test</button>
   <button class=sec onclick='rgEdit(${JSON.stringify(n)})'>edit</button>
   <button class="sec danger" onclick='rgDel(${JSON.stringify(n)})'>del</button></td></tr>`;});
 h+='</table>';
 h+=`<div class=row style=margin-top:8px>
   <div><label>Group name</label><input id=rg-name placeholder="e.g. ops-all"></div>
   <div><label>Mode</label><select id=rg-mode>
     <option value=all>all — send to every slot at once (fan-out)</option>
     <option value=failover>failover — try slots in order, stop at first success</option>
   </select></div></div>
   <label>Slots — each slot is one delivery. Ctrl/Cmd-click several relays in a slot to make that slot a failover chain.</label>
   <div id=rg-slots></div>
   <div style="display:flex;gap:8px;margin-top:6px;flex-wrap:wrap">
     <button class=sec onclick="rgAddSlot()">+ Add relay slot</button>
     <button class=act onclick="rgSave()">Save group</button>
     <button class=sec id=rg-cancel style=display:none onclick="rgReset()">Cancel edit</button></div>`;
 $("#relaygroups").innerHTML=h;RG_EDIT="";}
function rgAddSlot(values){const id='rg-slot-'+(++RG_SEQ);
 const wrap=document.createElement('div');wrap.className='rg-slotrow';
 wrap.style.cssText='display:flex;gap:6px;align-items:flex-start;margin:4px 0';
 wrap.innerHTML='<select id='+id+' class="omulti rg-slot" multiple size=3 style=flex:1>'+relayGroupOpts()+'</select>'
  +'<button class=sec onclick="this.parentNode.remove()" title="remove this slot">✕</button>';
 gE('rg-slots').appendChild(wrap);setOrderedMulti(id,values||[]);return id;}
function rgReset(){RG_EDIT="";renderRelayGroups();}
function rgEdit(n){const g=((CFG.relays||{}).groups||{})[n];if(!g)return;show('relays');
 RG_EDIT=n;gE('rg-slots').innerHTML='';
 sV('rg-name',n);sV('rg-mode',g.mode||'all');
 const ms=g.members||[];if(ms.length)ms.forEach(m=>rgAddSlot(Array.isArray(m)?m:[m]));else rgAddSlot();
 gE('rg-cancel').style.display='';window.scrollTo(0,document.body.scrollHeight);}
async function rgSave(){const name=gV('rg-name');if(!name){toast('group name required');return;}
 const slots=[...document.querySelectorAll('#rg-slots .rg-slot')];
 const members=slots.map(s=>getOrderedMulti(s.id)).filter(v=>v);
 if(!members.length){toast('add at least one relay slot');return;}
 const spec=members.map(v=>v.split(',').join('|')).join(',');
 const r=await act('relay/group-set',{name,mode:gV('rg-mode'),members:spec});
 if(r.ok!==false){await act('action',{cmd:'regen'});loadAll();}}
async function rgDel(n){if(!confirm('Delete group @'+n+'?'))return;
 await act('relay/group-del',{name:n});await act('action',{cmd:'regen'});loadAll();}
async function rgTest(n){const to=prompt('Send a test through group @'+n+' to which email address?\\n(SMTP legs use it; apprise/push legs ignore it)','alert-test@local');
 if(to===null)return;
 toast('testing @'+n+'… (fan-out groups hit every relay)',true);
 const r=await api('mailtest',{to:to||'alert-test@local',relay:'@'+n});
 const msg=((r.out||'')+(r.err||'')).trim()||(r.ok?'sent':'failed');
 toast(msg,r.ok);}
function renderRelayForm(){RL_EDITING="";$("#relayform").innerHTML=`
  <div class=row><div><label>Name (short label, not the URL)</label><input id=rl-name placeholder="e.g. discord-alerts"></div>
   <div><label>Transport</label><select id=rl-tr onchange=relayFields()>
    <option>smtp</option><option>sendmail</option><option>apprise</option></select></div></div>
  <div id=rl-fields></div>
  <div style="display:flex;gap:8px;align-items:center;margin-top:8px">
    <button class=act id=rl-submit onclick=relaySubmit()>Add relay</button>
    <button class=sec id=rl-cancel style=display:none onclick=relayCancelEdit()>Cancel edit</button>
    <span class=mut id=rl-editmsg></span></div>`;
 relayFields();}
function relayFields(){const t=gV('rl-tr');let h="";
 if(t=="smtp")h=`<div class=row><div><label>Host</label><input id=rl-host></div>
   <div><label>Port</label><input id=rl-port value=587></div></div>
   <div class=row><div><label>Security</label><select id=rl-sec><option>starttls</option><option>tls</option><option>none</option></select></div>
   <div><label>From (blank=global)</label><input id=rl-from></div></div>
   <label><input type=checkbox id=rl-auth style=width:auto onchange="gE('rl-userwrap').style.display=this.checked?'block':'none'"> requires auth</label>
   <div id=rl-userwrap style=display:none><label>User</label><input id=rl-user>
    <label>Password (stored 0600)</label><input id=rl-pass type=password></div>`;
 else if(t=="sendmail")h=`<label>sendmail path (blank=system default)</label><input id=rl-sm>`;
 else h=`<label>Build from service (recommended)</label>
   <select id=rl-svc onchange=apBuildFields()>
     <option value="">— enter a raw Apprise URL below —</option>
     <option value=discord>Discord</option>
     <option value=webhook>Generic webhook (JSON/form)</option>
     <option value=gchat>Google Chat</option>
     <option value=hassio>Home Assistant</option>
     <option value=httpsms>httpSMS</option>
     <option value=ifttt>IFTTT</option>
     <option value=jellyfin>Jellyfin</option>
     <option value=kodi>Kodi / XBMC</option>
     <option value=mailgun>Mailgun</option>
     <option value=mastodon>Mastodon</option>
     <option value=msteams>Microsoft Teams</option>
     <option value=notifiarr>Notifiarr</option>
     <option value=ntfy>ntfy</option>
     <option value=pushover>Pushover</option>
     <option value=signal>Signal (signal-cli REST API)</option>
     <option value=slack>Slack</option>
     <option value=smtp2go>SMTP2Go</option>
     <option value=telegram>Telegram</option>
     <option value=whatsapp>WhatsApp</option>
   </select>
   <div id=rl-svcfields></div>
   <label style=margin-top:8px>Apprise URL(s), comma-separated</label>
   <textarea id=rl-urls placeholder="ntfy://host/topic, discord://{secret}"></textarea>
   <label>Token for {secret} (optional, stored 0600)</label><input id=rl-pass type=password>
   <p class=mut style=font-size:11px>A Discord webhook URL (https://discord.com/api/webhooks/ID/TOKEN) is NOT an Apprise URL — use the builder above, which converts it to discord://ID/TOKEN.</p>`;
 gE('rl-fields').innerHTML=h;}
// Guided Apprise URL builder for common services (offline; no external deps).
function apBuildFields(){const s=gV('rl-svc');let h="";
 const I=(id,lbl,ph)=>`<div><label>${lbl}</label><input id=${id} placeholder="${ph||''}"></div>`;
 const P=(id,lbl,ph)=>`<label>${lbl}</label><input id=${id} type=password placeholder="${ph||''}">`;
 const P2=(id,lbl)=>`<div><label>${lbl}</label><input id=${id} type=password></div>`;
 const CB=(id,lbl,ck)=>`<label><input type=checkbox id=${id} style=width:auto ${ck?'checked':''}> ${lbl}</label>`;
 if(s=='discord')h=I('ap-d','Discord webhook URL (or ID/TOKEN)','https://discord.com/api/webhooks/123.../abc...');
 else if(s=='slack')h=I('ap-s','Slack incoming webhook URL','https://hooks.slack.com/services/T.../B.../xxx')+I('ap-s-ch','Channel (optional)','#alerts');
 else if(s=='telegram')h=`<div class=row>${I('ap-t-bot','Bot token','123456:ABC-DEF...')}${I('ap-t-chat','Chat ID','123456789')}</div>`;
 else if(s=='ntfy')h=`<div class=row>${I('ap-n-host','Server host','ntfy.example.net')}${I('ap-n-topic','Topic','alerts')}</div>`
   +`<label><input type=checkbox id=ap-n-tls style=width:auto checked> use TLS (ntfys)</label>`+I('ap-n-tok','Access token (optional)','tk_xxxxx');
 else if(s=='pushover')h=`<div class=row>${I('ap-p-user','User key','u...')}${I('ap-p-tok','App/API token','a...')}</div>`;
 else if(s=='msteams')h=I('ap-m','Teams incoming webhook URL','https://....webhook.office.com/webhookb2/...');
 else if(s=='webhook')h=`<label>Method</label><select id=ap-w-m><option>json</option><option>form</option></select>`
   +`<label><input type=checkbox id=ap-w-tls style=width:auto> HTTPS</label>`
   +`<div class=row>${I('ap-w-host','Host[:port]','automation.lan:8080')}${I('ap-w-path','Path','/hooks/syslog')}</div>`;
 else if(s=='gchat')h=I('ap-gc','Google Chat webhook URL','https://chat.googleapis.com/v1/spaces/SPACE/messages?key=KEY&token=TOKEN');
 else if(s=='signal')h=`<div class=row>${I('ap-sg-host','signal-cli REST host','signal.lan')}${I('ap-sg-port','Port (optional)','8080')}</div>`
   +`<div class=row>${I('ap-sg-from','From number','+15551230000')}${I('ap-sg-to','To number(s), comma','+15559990000')}</div>`
   +CB('ap-sg-tls','use TLS (signals)',false);
 else if(s=='whatsapp')h=P('ap-wa-tok','Access token (Meta)','EAAG...')
   +`<div class=row>${I('ap-wa-from','From phone ID','1234567890')}${I('ap-wa-to','To number(s), comma','+15559990000')}</div>`;
 else if(s=='hassio')h=`<div class=row>${I('ap-ha-host','Home Assistant host','ha.lan')}${I('ap-ha-port','Port (optional)','8123')}</div>`
   +P('ap-ha-tok','Long-lived access token','eyJ...')+CB('ap-ha-tls','use TLS (hassios)',false);
 else if(s=='httpsms')h=P('ap-hs-key','API key','...')
   +`<div class=row>${I('ap-hs-from','From phone','+15551230000')}${I('ap-hs-to','To number(s), comma (optional)','+15559990000')}</div>`;
 else if(s=='ifttt')h=P('ap-if-key','Webhooks key (Maker)','d...')+I('ap-if-ev','Event name(s), comma','syslog_alert');
 else if(s=='jellyfin')h=`<div class=row>${I('ap-jf-host','Host','jellyfin.lan')}${I('ap-jf-port','Port (optional)','8096')}</div>`
   +`<div class=row>${I('ap-jf-user','User (optional)','admin')}${P2('ap-jf-pass','Password (optional)')}</div>`+CB('ap-jf-tls','use TLS (jellyfins)',false);
 else if(s=='kodi')h=`<div class=row>${I('ap-kd-host','Host','kodi.lan')}${I('ap-kd-port','Port (optional)','8080')}</div>`
   +`<div class=row>${I('ap-kd-user','User (optional)','kodi')}${P2('ap-kd-pass','Password (optional)')}</div>`+CB('ap-kd-tls','use TLS (kodis)',false);
 else if(s=='mailgun')h=`<div class=row>${I('ap-mg-user','From user','alerts')}${I('ap-mg-dom','Domain','mg.example.com')}</div>`
   +P('ap-mg-key','API key','key-...')+I('ap-mg-to','To address(es), comma','ops@example.com');
 else if(s=='mastodon')h=`<div class=row>${I('ap-ma-host','Instance host','mastodon.social')}${I('ap-ma-to','DM to @user(s) (optional)','@someone')}</div>`
   +P('ap-ma-tok','Access token','...')+CB('ap-ma-tls','use TLS (mastodons)',true);
 else if(s=='notifiarr')h=P('ap-nf-key','API key','...')+I('ap-nf-ch','Channel / target ID','123456789');
 else if(s=='smtp2go')h=`<div class=row>${I('ap-s2-user','From user','alerts')}${I('ap-s2-dom','Domain','example.com')}</div>`
   +P('ap-s2-key','API key','api-...')+I('ap-s2-to','To address(es), comma','ops@example.com');
 if(h)h+=`<button class=sec style=margin-top:6px onclick=apBuild()>Build URL →</button>`;
 gE('rl-svcfields').innerHTML=h;}
function apBuild(){const s=gV('rl-svc');let url="",secret="";
 const fail=m=>{toast(m);throw 0;};
 const enc=encodeURIComponent;
 try{
  if(s=='discord'){const v=gV('ap-d').trim();let m=v.match(/webhooks\/(\d+)\/([A-Za-z0-9_-]+)/);
    let id,tok;if(m){id=m[1];tok=m[2];}else{const p=v.split('/').filter(Boolean);if(p.length==2){id=p[0];tok=p[1];}}
    if(!id||!tok)fail('Paste the full Discord webhook URL');url='discord://{secret}';secret=id+'/'+tok;}
  else if(s=='slack'){const v=gV('ap-s').trim();const m=v.match(/services\/([^/]+)\/([^/]+)\/([^/?]+)/);
    if(!m)fail('Paste the Slack incoming-webhook URL');const ch=gV('ap-s-ch').trim().replace(/^#/,'');
    url='slack://{secret}'+(ch?'/#'+ch:'/');secret=m[1]+'/'+m[2]+'/'+m[3];}
  else if(s=='telegram'){const b=gV('ap-t-bot').trim(),c=gV('ap-t-chat').trim();
    if(!b||!c)fail('Bot token and chat ID required');url='tgram://{secret}/'+encodeURIComponent(c);secret=b;}
  else if(s=='ntfy'){const host=gV('ap-n-host').trim(),topic=gV('ap-n-topic').trim(),tok=gV('ap-n-tok').trim();
    if(!host||!topic)fail('Host and topic required');const sch=gC('ap-n-tls')?'ntfys':'ntfy';
    if(tok){url=sch+'://{secret}@'+host+'/'+topic;secret=tok;}else{url=sch+'://'+host+'/'+topic;}}
  else if(s=='pushover'){const u=gV('ap-p-user').trim(),t=gV('ap-p-tok').trim();
    if(!u||!t)fail('User key and app token required');url='pover://'+encodeURIComponent(u)+'@{secret}';secret=t;}
  else if(s=='msteams'){const v=gV('ap-m').trim();
    if(!/^https?:\/\//.test(v))fail('Paste the Teams webhook URL');
    url='msteams://'+v.replace(/^https?:\/\//,'')+'/';}
  else if(s=='webhook'){const host=gV('ap-w-host').trim(),path=gV('ap-w-path').trim();
    if(!host)fail('Host required');let sch=gV('ap-w-m');if(gC('ap-w-tls'))sch+='s';
    url=sch+'://'+host+(path.startsWith('/')?path:'/'+path);}
  else if(s=='gchat'){const v=gV('ap-gc').trim();
    const m=v.match(/spaces\/([^/]+)\/messages/),k=v.match(/[?&]key=([^&]+)/),t=v.match(/[?&]token=([^&\s]+)/);
    if(!m||!k||!t)fail('Paste the full Google Chat webhook URL (with key and token)');
    url='gchat://{secret}';secret=m[1]+'/'+decodeURIComponent(k[1])+'/'+decodeURIComponent(t[1]);}
  else if(s=='signal'){const host=gV('ap-sg-host').trim(),port=gV('ap-sg-port').trim(),
      from=gV('ap-sg-from').trim(),to=gV('ap-sg-to').trim();
    if(!host||!from)fail('Host and from number required');const sch=gC('ap-sg-tls')?'signals':'signal';
    url=sch+'://'+host+(port?':'+port:'')+'/'+enc(from)+(to?'/'+to.split(',').map(x=>enc(x.trim())).join('/'):'');}
  else if(s=='whatsapp'){const tok=gV('ap-wa-tok').trim(),from=gV('ap-wa-from').trim(),to=gV('ap-wa-to').trim();
    if(!tok||!from||!to)fail('Token, from phone ID and recipient required');
    url='whatsapp://{secret}@'+enc(from)+'/'+to.split(',').map(x=>enc(x.trim())).join('/');secret=tok;}
  else if(s=='hassio'){const host=gV('ap-ha-host').trim(),port=gV('ap-ha-port').trim(),tok=gV('ap-ha-tok').trim();
    if(!host||!tok)fail('Host and access token required');const sch=gC('ap-ha-tls')?'hassios':'hassio';
    url=sch+'://'+host+(port?':'+port:'')+'/{secret}';secret=tok;}
  else if(s=='httpsms'){const key=gV('ap-hs-key').trim(),from=gV('ap-hs-from').trim(),to=gV('ap-hs-to').trim();
    if(!key||!from)fail('API key and from phone required');
    url='httpsms://{secret}@'+enc(from)+(to?'/'+to.split(',').map(x=>enc(x.trim())).join('/'):'');secret=key;}
  else if(s=='ifttt'){const key=gV('ap-if-key').trim(),ev=gV('ap-if-ev').trim();
    if(!key||!ev)fail('Webhooks key and event required');
    url='ifttt://{secret}/'+ev.split(',').map(x=>enc(x.trim())).join('/');secret=key;}
  else if(s=='jellyfin'||s=='kodi'){const pre=s=='jellyfin'?'ap-jf':'ap-kd';
    const host=gV(pre+'-host').trim(),port=gV(pre+'-port').trim(),user=gV(pre+'-user').trim(),pass=gV(pre+'-pass');
    if(!host)fail('Host required');const base=s=='jellyfin'?(gC('ap-jf-tls')?'jellyfins':'jellyfin'):(gC('ap-kd-tls')?'kodis':'kodi');
    const hp=host+(port?':'+port:'');
    if(user&&pass){url=base+'://'+enc(user)+':{secret}@'+hp;secret=pass;}
    else{url=base+'://'+hp;}}
  else if(s=='mailgun'||s=='smtp2go'){const pre=s=='mailgun'?'ap-mg':'ap-s2';
    const user=gV(pre+'-user').trim(),dom=gV(pre+'-dom').trim(),key=gV(pre+'-key').trim(),to=gV(pre+'-to').trim();
    if(!user||!dom||!key)fail('From user, domain and API key required');
    url=s+'://'+enc(user)+'@'+dom+'/{secret}'+(to?'/'+to.split(',').map(x=>enc(x.trim())).join('/'):'/');secret=key;}
  else if(s=='mastodon'){const host=gV('ap-ma-host').trim(),tok=gV('ap-ma-tok').trim(),to=gV('ap-ma-to').trim();
    if(!host||!tok)fail('Instance host and access token required');const sch=gC('ap-ma-tls')?'mastodons':'mastodon';
    url=sch+'://{secret}@'+host+(to?'/'+to.split(',').map(x=>enc(x.trim())).join('/'):'');secret=tok;}
  else if(s=='notifiarr'){const key=gV('ap-nf-key').trim(),ch=gV('ap-nf-ch').trim();
    if(!key||!ch)fail('API key and channel/target required');
    url='notifiarr://{secret}/'+ch.split(',').map(x=>enc(x.trim().replace(/^#/,''))).join('/');secret=key;}
  else{toast('pick a service');return;}
 }catch(e){return;}
 sV('rl-urls',url);sV('rl-pass',secret);
 if(!gV('rl-name'))sV('rl-name',s);   // suggest a name so the label field isn't left blank
 toast(secret?'Built '+url+' — name set to "'+gV('rl-name')+'"; adjust if you like, then Add relay':'Built '+url,true);}
async function relayAdd(){const t=gV('rl-tr'),name=gV('rl-name');
 if(!name){toast("relay name required (a short label, not the URL)");return;}
 if(!/^[A-Za-z0-9_-]+$/.test(name)){
   toast("Relay name must be a short label — letters, digits, _ or - only (not the webhook URL). The URL goes in the Apprise URL field.");return;}
 const d={name,transport:t};
 if(t=="smtp"){
   if(!gV('rl-host')){toast("host required");return;}
   d.host=gV('rl-host');d.port=gV('rl-port');d.security=gV('rl-sec');d.from=gV('rl-from');
   if(gC('rl-auth')){d.auth=true;d.user=gV('rl-user');
    if(gV('rl-pass')){const p=await act('relay/password',{name,secret:gV('rl-pass')});
      if(p.ok===false)return;d.secret_file=p.path;}}}
 else if(t=="sendmail"){if(gV('rl-sm'))d.sendmail=gV('rl-sm');}
 else {if(!gV('rl-urls')){toast("at least one URL required");return;}
   d.urls=gV('rl-urls');
   if(gV('rl-pass')){const p=await act('relay/password',{name,secret:gV('rl-pass')});
     if(p.ok===false)return;d.secret_file=p.path;}}
 const r=await act('relay/add',d);if(r.ok!==false){if(r.note)toast(r.note);loadAll();}}
async function testRelay(n){const defs=(CFG.relays||{}).defs||{};
 const t=(defs[n]||{}).transport||"smtp";let to="alert-test@local";
 if(t!="apprise"){to=prompt('Send a test through relay "'+n+'" to which email address?');
   if(!to)return;}
 toast("testing "+n+"...",true);
 const r=await api("mailtest",{to:to,relay:n});
 const msg=((r.out||"")+(r.err||"")).trim()||(r.ok?"sent":"failed");
 $("#out").textContent=msg;toast(msg,r.ok);}
async function installApprise(){toast('installing Apprise…',true);
 const r=await act('action',{cmd:'ensure-apprise'});
 if(r&&r.ok!==false)toast('Apprise installed — test your relay now',true);}
function relaySubmit(){return RL_EDITING?relayEditSave():relayAdd();}
function editRelay(name){const d=((CFG.relays||{}).defs||{})[name];if(!d)return;
 show('relays');RL_EDITING=name;
 const t=d.transport||'smtp';sV('rl-tr',t);relayFields();
 sV('rl-name',name);const nm=gE('rl-name');if(nm)nm.readOnly=true;
 if(t=='smtp'){sV('rl-host',d.host);sV('rl-port',d.port||'587');sV('rl-sec',d.security||'none');sV('rl-from',d.from||'');
   if(d.auth){sC('rl-auth',true);const w=gE('rl-userwrap');if(w)w.style.display='block';sV('rl-user',d.user||'');}}
 else if(t=='sendmail'){sV('rl-sm',d.sendmail||'');}
 else {sV('rl-urls',[].concat(d.urls||[]).join(', '));}
 const b=gE('rl-submit');if(b)b.textContent='Save changes';
 const c=gE('rl-cancel');if(c)c.style.display='';
 const m=gE('rl-editmsg');if(m)m.textContent='editing "'+name+'" (name fixed; leave password blank to keep it)';
 window.scrollTo(0,document.body.scrollHeight);}
function relayCancelEdit(){RL_EDITING='';renderRelayForm();}
async function relayEditSave(){const t=gV('rl-tr'),name=RL_EDITING;if(!name)return;
 const d={name};
 if(t=='smtp'){d.host=gV('rl-host');d.port=gV('rl-port');d.security=gV('rl-sec');d.from=gV('rl-from');
   d.auth=gC('rl-auth')?'on':'off';if(gC('rl-auth'))d.user=gV('rl-user');
   if(gV('rl-pass')){const p=await act('relay/password',{name,secret:gV('rl-pass')});if(p.ok===false)return;d.secret_file=p.path;}}
 else if(t=='sendmail'){d.sendmail=gV('rl-sm');}
 else {if(!gV('rl-urls')){toast('at least one URL required');return;}d.urls=gV('rl-urls');
   if(gV('rl-pass')){const p=await act('relay/password',{name,secret:gV('rl-pass')});if(p.ok===false)return;d.secret_file=p.path;}}
 const r=await act('relay/edit',d);if(r.ok!==false){if(r.note)toast(r.note);else toast('saved '+name,true);RL_EDITING='';loadAll();}}
async function relayPass(n){const s=prompt("New secret/token for relay "+n+" (stored 0600):");
 if(s)await act('relay/password',{name:n,secret:s});}
async function delRelay(n){if(!confirm("Delete relay "+n+"?"))return;await act('relay/del',{name:n});loadAll();}
function renderArchive(){const s=CFG.settings||{};
 const keys=[["archive_root","/logs"],["archive_subpath","$YEAR/$MONTH/$DAY/$HOST/$HOUR-syslog.log"],
  ["archive_template","slogtime=$ISODATE host=$HOST $MESSAGE\\n"],["archive_perm","0644"],
  ["archive_dir_perm","0775"],["archive_symlinks","true"],["archive_compress_after_days","1"],
  ["archive_delete_after_days","90"],["headerless_facility",""],["headerless_priority",""],
  ["match_mode","first"]];
 let h="<table><tr><th>Setting</th><th>Value (blank = default)</th><th></th></tr>";
 keys.forEach(([k,def])=>{const v=s[k]==null?"":s[k];
  h+=`<tr><td>${esc(k)}</td><td><input id="set-${k}" value="${esc(v)}" placeholder="${esc(def)}"></td>
   <td><button class=sec onclick="saveSetting('${k}')">save</button></td></tr>`;});
 $("#archive").innerHTML=h+"</table><button class=sec onclick=\"act('action',{cmd:'regen'})\">Apply (regen + reload)</button>";}
async function saveSetting(k){await act('setting',{key:k,value:document.getElementById('set-'+k).value});loadAll();}
async function doTest(){await act('test',{host:gV('t-host'),program:gV('t-prog'),message:gV('t-msg')});}
async function doMailtest(){if(!gV('mt-to')){toast("recipient required");return;}
 await act('mailtest',{to:gV('mt-to'),relay:gV('mt-relay')});}
async function action(c){await act('action',{cmd:c});if(c!='install')loadAll();}
// ---- Logs tab ----
function logSrcChange(){const archive=gV('lg-src')=='received';
 ['lg-hostwrap','lg-datewrap','lg-filewrap'].forEach(w=>{const e=gE(w);if(e)e.style.display=archive?'':'none';});
 logLiveStop();sC('lg-live',false);}
async function logInit(){gE('lg-out').textContent="loading archive index...";
 gE('lg-info').textContent="scanning archive...";
 try{LOGIDX=await api('logs/index');}
 catch(e){LOGIDX=null;gE('lg-info').textContent="index request failed: "+e;
  gE('lg-out').textContent="The archive index request failed. Check the service log: journalctl -u alert-webui";return;}
 const sel=gE('lg-host');if(!sel)return;
 if(!LOGIDX||LOGIDX.ok===false){
  const msg=(LOGIDX&&LOGIDX.err)||"archive unavailable";
  gE('lg-info').textContent=msg;
  gE('lg-out').textContent=msg+(LOGIDX&&LOGIDX.unmatched_sample&&LOGIDX.unmatched_sample.length?
    "\n\nExample files that did not match:\n  "+LOGIDX.unmatched_sample.join("\n  ")+
    "\n\nCheck Archive → archive_subpath matches your layout.":"");
  sel.innerHTML="<option>(none)</option>";return;}
 const hosts=Object.keys(LOGIDX.tree).sort();
 sel.innerHTML=hosts.map(h=>`<option>${esc(h)}</option>`).join("")||"<option>(none)</option>";
 if(hosts.length)sel.value=hosts[0];
 gE('lg-info').textContent=`${hosts.length} host(s), ${LOGIDX.files} file(s) under ${esc(LOGIDX.root)}`
  +(LOGIDX.truncated?" (index truncated at "+LOGIDX.files+")":"");
 logHostChange();
 gE('lg-out').textContent=hosts.length?"(choose host/date then View, or search)":"(no received logs indexed yet)";}
function logHostChange(){const h=gV('lg-host'),dsel=gE('lg-date');if(!LOGIDX||!dsel)return;
 const dates=Object.keys((LOGIDX.tree[h]||{})).sort().reverse();
 dsel.innerHTML=dates.map(d=>`<option>${esc(d)}</option>`).join("")||"<option>(none)</option>";
 if(dates.length)dsel.value=dates[0];
 logDateChange();}
function logDateChange(){const h=gV('lg-host'),d=gV('lg-date'),fsel=gE('lg-file');if(!LOGIDX||!fsel)return;
 const files=((LOGIDX.tree[h]||{})[d]||[]);
 fsel.innerHTML=files.map(f=>`<option value="${esc(f.path)}">${esc(f.label)}${f.gz?" (gz)":""} · ${(f.size/1024).toFixed(0)}k</option>`).join("")||"<option value=''>(none)</option>";
 if(files.length)fsel.value=files[files.length-1].path;}
async function logView(){logLiveStop();sC('lg-live',false);
 const src=gV('lg-src');const out=gE('lg-out');out.textContent="loading...";
 let r;
 if(src!='received'){r=await api('logs/tail?source='+src+'&n=400');}
 else{const p=gV('lg-file');if(!p){out.textContent="(no file selected)";return;}
   r=await api('logs/view?path='+encodeURIComponent(p)+'&n=3000');}
 if(r.ok===false){out.textContent=r.err||"failed";return;}
 out.textContent=(r.lines||[]).join("\n")||"(empty)";out.scrollTop=out.scrollHeight;}
async function logSearch(){logLiveStop();sC('lg-live',false);
 const q=gV('lg-q');if(!q){toast("enter a search term");return;}
 const host=gV('lg-src')=='received'?gV('lg-host'):'';
 const out=gE('lg-out');out.textContent="searching...";
 const r=await api('logs/search?q='+encodeURIComponent(q)+(host?'&host='+encodeURIComponent(host):''));
 if(r.ok===false){out.textContent=r.err||"failed";return;}
 out.textContent=(r.hits||[]).map(h=>`[${esc(h.host||'?')}] ${esc(h.line)}`).join("\n")
  ||"(no matches in recent received logs)";
 gE('lg-info').textContent=`${(r.hits||[]).length} match(es)`+(r.truncated?" (capped)":"");}
function logLiveToggle(){gC('lg-live')?logLiveStart():logLiveStop();}
function logLiveStart(){logLiveStop();const src=gV('lg-src');
 const pull=async()=>{const r=await api('logs/tail?source='+src+'&n=200');
   if(r&&r.ok!==false){const o=gE('lg-out');o.textContent=(r.lines||[]).join("\n")||"(waiting for data)";o.scrollTop=o.scrollHeight;}};
 pull();LIVETIMER=setInterval(pull,3000);}
function logLiveStop(){if(LIVETIMER){clearInterval(LIVETIMER);LIVETIMER=null;}}
// ---- Templates tab ----
let TPLCUR="";
function renderTemplates(){const el=gE('tpl-list');if(!el)return;
 const vv=gE('tpl-vars');if(vv)vv.innerHTML=(TPLVARS||[]).map(v=>`<code>{{${esc(v)}}}</code>`).join(" ");
 const ins=gE('tpl-insvar');if(ins)ins.innerHTML='<option value="">Insert {{…}}</option>'
   +(TPLVARS||[]).map(v=>`<option value="${esc(v)}">{{${esc(v)}}}</option>`).join("");
 let h='<div class=card><b>Templates</b><table style="margin-top:4px">';
 TEMPLATES.forEach(t=>{h+=`<tr><td><button class=sec style="width:100%;text-align:left" onclick='tplEdit(${JSON.stringify(t.name)})'>${esc(t.name)}</button></td>`
  +`<td class=mut style="font-size:11px">${t.txt?'txt':''}${t.txt&&t.html?' + ':''}${t.html?'html':''}</td></tr>`;});
 if(!TEMPLATES.length)h+='<tr><td class=mut>(none)</td></tr>';
 el.innerHTML=h+'</table></div>';}
function tplEditorView(){const html=gV('tpl-fmt')==='html';const vis=html&&gV('tpl-mode')==='visual';
 const mw=gE('tpl-mode-wrap');if(mw)mw.style.display=html?'':'none';
 const tb=gE('tpl-toolbar');if(tb)tb.style.display=vis?'flex':'none';
 const w=gE('tpl-wysiwyg');if(w)w.style.display=vis?'block':'none';
 const ta=gE('tpl-body');if(ta)ta.style.display=vis?'none':'block';}
function tplCurrentContent(){  // content from the active editor (syncs visual→source)
 if(gV('tpl-fmt')==='html'&&gV('tpl-mode')==='visual'){const c=gE('tpl-wysiwyg').innerHTML;sV('tpl-body',c);return c;}
 return gV('tpl-body');}
function exec(cmd,val){const w=gE('tpl-wysiwyg');if(w)w.focus();try{document.execCommand(cmd,false,val||null);}catch(e){}}
function tplLink(){const u=prompt('Link URL:','https://');if(u)exec('createLink',u);}
function tplInsertTable(){const w=gE('tpl-wysiwyg');if(w)w.focus();
 const t='<table border="1" cellpadding="6" style="border-collapse:collapse"><tr><th>Field</th><th>Value</th></tr>'
  +'<tr><td>Host</td><td>{{host}}</td></tr><tr><td>Message</td><td>{{message}}</td></tr></table>';
 try{document.execCommand('insertHTML',false,t);}catch(e){}}
function tplInsertVar(v){if(!v)return;const txt='{{'+v+'}}';
 if(gV('tpl-fmt')==='html'&&gV('tpl-mode')==='visual'){const w=gE('tpl-wysiwyg');w.focus();
   try{document.execCommand('insertText',false,txt);}catch(e){document.execCommand('insertHTML',false,txt);}}
 else{const ta=gE('tpl-body');const s=ta.selectionStart||0,e=ta.selectionEnd||0;
   ta.value=ta.value.slice(0,s)+txt+ta.value.slice(e);ta.selectionStart=ta.selectionEnd=s+txt.length;ta.focus();}}
function tplModeChange(){const vis=gV('tpl-mode')==='visual';
 if(vis){gE('tpl-wysiwyg').innerHTML=gV('tpl-body');}      // source -> visual
 else{sV('tpl-body',gE('tpl-wysiwyg').innerHTML);}           // visual -> source
 tplEditorView();}
function tplFmtChange(){if(gV('tpl-fmt')==='html')sV('tpl-mode','visual');tplEditorView();tplLoad();}
function tplEdit(name){TPLCUR=name;gE('tpl-editing').textContent=name;
 const t=TEMPLATES.find(x=>x.name===name);
 sV('tpl-fmt',(t&&!t.txt&&t.html)?'html':'txt');sV('tpl-mode','visual');tplEditorView();tplLoad();}
async function tplLoad(){if(!TPLCUR){return;}
 const fmt=gV('tpl-fmt');const r=await api('template?name='+encodeURIComponent(TPLCUR)+'&ext='+fmt);
 const content=(r&&r.ok!==false)?(r.content||''):'';
 sV('tpl-body',content);
 if(fmt==='html'&&gV('tpl-mode')==='visual'){const w=gE('tpl-wysiwyg');if(w)w.innerHTML=content;}
 tplEditorView();gE('tpl-preview').innerHTML='<span class=mut>(click Preview)</span>';}
async function tplSave(){if(!TPLCUR){toast('select or create a template first');return;}
 const content=tplCurrentContent();
 const r=await act('template/save',{name:TPLCUR,ext:gV('tpl-fmt'),content});
 if(r.ok!==false){toast('saved '+TPLCUR+'.'+gV('tpl-fmt'),true);const t=await api('templates');TEMPLATES=(t&&t.templates)||[];renderTemplates();renderRuleForm();}}
async function tplDelete(){if(!TPLCUR)return;if(!confirm('Delete template "'+TPLCUR+'" (both .txt and .html)?'))return;
 const r=await act('template/delete',{name:TPLCUR});
 if(r.ok!==false){toast('deleted '+TPLCUR,true);TPLCUR='';gE('tpl-editing').textContent='(select a template)';
  sV('tpl-body','');const w=gE('tpl-wysiwyg');if(w)w.innerHTML='';
  const t=await api('templates');TEMPLATES=(t&&t.templates)||[];renderTemplates();renderRuleForm();}}
function tplNew(){const n=(gV('tpl-new-name')||'').trim();
 if(!/^[A-Za-z0-9._-]+$/.test(n)){toast('name: letters, digits, . _ - only');return;}
 TPLCUR=n;gE('tpl-editing').textContent=n;sV('tpl-fmt','txt');sV('tpl-mode','visual');
 sV('tpl-body','');const w=gE('tpl-wysiwyg');if(w)w.innerHTML='';tplEditorView();sV('tpl-new-name','');
 gE('tpl-preview').innerHTML='<span class=mut>(edit, then Save to create)</span>';show('templates');}
function tplPreview(){const sample={alert:'DISK_FULL',host:'fw01',time:new Date().toISOString().slice(0,19),
 program:'kernel',message:'filesystem full on /var',severity:'high',level:'high',count:'1'};
 let body=tplCurrentContent().replace(/\{\{\s*(\w+)\s*\}\}/g,(m,k)=>sample[k]!=null?sample[k]:'');
 const el=gE('tpl-preview');
 if(gV('tpl-fmt')==='html'){const f=document.createElement('iframe');
   f.setAttribute('sandbox','');f.style.cssText='width:100%;min-height:160px;border:1px solid var(--line);border-radius:6px;background:#fff';
   el.innerHTML='';el.appendChild(f);f.srcdoc=body;}
 else{el.innerHTML='<pre style="margin:0">'+esc(body)+'</pre>';}}
// ---- Rule Test tab ----
function rtSrcChange(){const arch=gV('rt-src')=='archive';
 gE('rt-paste').style.display=arch?'none':'';
 gE('rt-archive').style.display=arch?'':'none';
 if(arch)rtArchiveInit();}
async function rtArchiveInit(){if(!LOGIDX||LOGIDX.ok===false||(LOGIDX.files|0)===0){
   try{LOGIDX=await api('logs/index');}catch(e){}}
 const sel=gE('rt-ahost');if(!sel)return;
 const hosts=LOGIDX&&LOGIDX.tree?Object.keys(LOGIDX.tree).sort():[];
 sel.innerHTML=hosts.map(h=>`<option>${esc(h)}</option>`).join("")||"<option value=''>(no archive indexed)</option>";
 if(hosts.length)sel.value=hosts[0];
 rtAHostChange();}
function rtAHostChange(){const h=gV('rt-ahost'),fsel=gE('rt-afile');if(!fsel)return;
 let files=[];const tree=(LOGIDX&&LOGIDX.tree)||{};
 Object.keys(tree[h]||{}).sort().reverse().forEach(dt=>{(tree[h][dt]||[]).forEach(f=>files.push({label:dt+" "+f.label,path:f.path}));});
 fsel.innerHTML=files.map(f=>`<option value="${esc(f.path)}">${esc(f.label)}</option>`).join("")||"<option value=''>(none)</option>";
 if(files.length)fsel.value=files[0].path;}
async function rtRun(){const src=gV('rt-src');let body;
 if(src=='archive'){const p=gV('rt-afile');if(!p){toast("no archive file selected");return;}
   body={mode:'archive',path:p,host:gV('rt-ahost')};}
 else{const t=gV('rt-text');if(!t.trim()){toast("paste at least one line");return;}
   body={mode:'paste',host:gV('rt-host'),program:gV('rt-prog'),text:t};}
 gE('rt-results').innerHTML='<div class=card>testing...</div>';
 const r=await api('ruletest',body);
 if(r.ok===false){gE('rt-results').innerHTML='<div class=card>'+esc(r.err||'failed')+'</div>';return;}
 gE('rt-mm').textContent='(match_mode: '+esc(r.mode||'?')+')';
 RTRESULTS=(r.results||[]);renderRuleTest(RTRESULTS);}
function renderRuleTest(rows){const live=gC('rt-live');
 let h=`<p class=mut style="font-size:12px">${rows.length} line(s) tested, `
  +`${rows.filter(x=>x.matches.length).length} matched. Use <b>+ rule</b> to create a rule from a line`
  +(live?`, or <b style="color:#c0392b">send live</b> on a match to deliver it for real`:'')+`.</p>`
  +`<table><tr><th>Line</th><th>Host</th><th>Matches</th><th></th></tr>`;
 rows.forEach((x,i)=>{
  const mz=x.matches.length?x.matches.map((m,j)=>
    `<span class=pill>${esc(m.name)} <span class=mut>${esc(m.severity)}→${esc([].concat(m.recipients).join(","))}</span>${m.stop?" ·stop":""}${m.digest?" ·digest":""}`
    +(live?` <a href="#" onclick="rtFire(${i},${j});return false" style="color:#c0392b;font-weight:600">send live</a>`:"")
    +`</span>`).join(" ")
    :'<span class=mut>— no match</span>';
  h+=`<tr><td style="font-family:monospace;font-size:12px">${esc((x.message||"").slice(0,160))}</td>`
   +`<td>${esc(x.host||"")}</td><td>${mz}</td>`
   +`<td><button class=sec onclick="rtMakeRule(${i})">+ rule</button></td></tr>`;});
 h+="</table>";
 gE('rt-results').innerHTML='<div class=card>'+h+'</div>';}
async function rtFire(i,j){const x=RTRESULTS[i];if(!x)return;const m=(x.matches||[])[j];if(!m)return;
 const to=gV('rt-to').trim();
 const who=to?('OVERRIDE → '+to):("the rule's recipients: "+([].concat(m.recipients).join(', ')||'(none set!)'));
 if(!confirm("LIVE SEND — this delivers a REAL alert.\n\nRule: "+m.name+"\nLine: "+((x.message||'').slice(0,200))
   +"\nTo: "+who+"\n\nIt goes through the rule's relay plan (fan-out groups hit every relay); dedup/digest are bypassed. Continue?"))return;
 toast('sending '+m.name+'…',true);
 const r=await act('rule/fire',{name:m.name,host:x.host||'',program:x.program||'',message:x.message||'',to:to});
 if(r&&r.ok!==false)toast('sent '+m.name+(r.detail?(' — '+r.detail):''),true);
 else toast('send failed: '+((r&&(r.err||r.detail))||'error'),false);}
// Pre-fill the rule editor from a tested line (user edits the regex to generalize).
function rtMakeRule(i){const x=RTRESULTS[i];if(!x)return;
 // regex-escape the message so it's a valid literal starting point to generalize
 const rx=(x.message||"").slice(0,200).replace(/[.*+?^${}()|[\]\\]/g,'\\$&');
 show('rules');
 sV('r-name','');sV('r-regex',rx);sV('r-sev','');setMulti('r-rcp',[]);sV('r-relay','');
 sV('r-prog',x.program||'');sV('r-progx','');sV('r-host','');sV('r-hostx','');
 sV('r-tpl','');sV('r-esc','');sV('r-escg','');sC('r-digest',false);sC('r-stop',false);
 toast('pre-filled a rule from this line — set a name + recipients, generalize the regex, then Save',true);
 const f=gE('r-name');if(f)f.focus();
 window.scrollTo(0,document.body.scrollHeight);}
nav();loadAll();
</script></body></html>
"""

if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
__WEBUI_PY__
  # Canonical path so the web GUI + systemd unit can call us for regen/install.
  install -m 0755 "$SELF" "$MAIN_SBIN" 2>/dev/null \
    && info "Installed CLI at $MAIN_SBIN" \
    || warn "Could not copy self to $MAIN_SBIN; web GUI system actions may be limited."
}

# =============================================================================
# bootstrap config + templates (never clobber existing files)
# =============================================================================
bootstrap_config() {
  info "Bootstrapping config + templates (preserving any existing)"
  write_if_missing "$ALERTS" 0644 <<'__ALERTS_YAML__'
# ============================================================================
#  alerts.yaml -- single source of truth for classification + routing.
#  Add/remove an alert here; if you change a 'regex' run:
#      syslog-alert-router.sh regen
#  Editing recipients/subject/template/severity is picked up live.
#
#  Per-alert keys:
#    regex            (required) Python regex, case-insensitive
#    program          optional regex gated against $PROGRAM
#    severity         critical|high|medium|low|info
#    recipients       group name (from recipients.yaml) or list of groups
#    template         base name in templates/ (loads <name>.txt + <name>.html,
#                     falls back to generic.*). Default: alert name lowercased.
#    subject          {{ var }} template; vars: alert host time program severity count
#    dedup_window     suppress identical signature within this (default 1h)
#    dedup_key        optional regex w/ capture group to split dedup (e.g. per IP)
#    digest: true     queue instead of emailing; sweeper sends a summary
#    escalation_after + escalation_group: notify another group if still active
# ============================================================================

settings:
  from: monitor@syslog.certifiedgeeks.net
  sendmail: /usr/sbin/sendmail
  dedup_window_sec: 1h
  digest_interval_sec: 1h
  active_grace_sec: 15m
  prune_after_sec: 7d

  # How many rules a single log line may fire:
  #   first = stop at the first matching rule (rules are tried in file order)
  #   all   = fire every matching rule (a rule with 'stop: true' halts the rest)
  match_mode: first

  # --- syslog-ng listeners (this box owns them; re-run 'install' after edits) ---
  listen_udp: 514          # 0/false to disable
  listen_tcp: 514          # 0/false to disable
  listen_tls: 6514         # 0/false to disable (uses /etc/alerts/tls/{cert,key}.pem)
  listen_local: true       # collect this box's own system + internal logs

  # --- outbound mail relay (Postfix smarthost) ---
  # The box listens on SMTP/25 and relays mail from RFC 1918 clients out through
  # the DEFAULT relay = the first SMTP relay in relays.yaml 'order' (manage via
  # the relay menu). No smarthost host/creds here -- they live in relays.yaml.
  smtp_relay_enable: true   # false = sendmail only, no inbound :25 listener
  relay_networks: '127.0.0.0/8,[::1]/128,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16'

  # --- received-log archive (the box's log-server role) ---
  # Defaults (when a key is omitted) reproduce the standard log-server scheme:
  #   /logs/$YEAR/$MONTH/$DAY/$HOST/$HOUR-syslog.log
  #   line format "slogtime=$ISODATE host=$HOST $MESSAGE", perm 0644 / dir 0775,
  #   log_fifo_size 10, today/yesterday symlinks on, gzip after 1 day, delete 90.
  # Configure interactively from the menu (9) or set keys here.
  archive_enable: true
  archive_root: /logs
  archive_subpath: '$YEAR/$MONTH/$DAY/$HOST/$HOUR-syslog.log'
  archive_template: 'slogtime=$ISODATE host=$HOST $MESSAGE\n'   # 'default' = native format
  archive_perm: '0644'
  archive_dir_perm: '0775'
  archive_owner: 'root'
  archive_group: 'root'
  archive_fifo_size: '10'
  archive_compress_after_days: 1   # gzip *.log older than this (cron, daily)
  archive_delete_after_days: 90    # rm *.log.gz older than this
  archive_symlinks: true           # maintain <root>/today and <root>/yesterday

  # Tag messages that arrive without a valid syslog header (blank = leave as-is):
  headerless_facility: ''          # e.g. syslog
  headerless_priority: ''          # e.g. emerg

alerts:

  DISK_FULL:
    regex: 'filesystem full|No space left on device'
    severity: high
    recipients: storage
    template: disk_full
    subject: '[{{severity}}] DISK on {{host}}'
    dedup_window: 1h
    escalation_after: 4h
    escalation_group: management

  OOM:
    regex: 'oom-killer|Out of memory|memory used is over high threshold'
    severity: high
    recipients: ops
    dedup_window: 30m

  SSH_BRUTEFORCE:
    regex: 'Failed password|authentication failure|AAA user authentication'
    severity: high
    recipients: security
    template: ssh_bruteforce
    dedup_key: 'from\s+(\d+\.\d+\.\d+\.\d+)'
    dedup_window: 15m

  BACKUP_FAILED:
    regex: 'backup failed|backup error'
    severity: medium
    recipients: backup
    template: backup_failed
    escalation_after: 12h
    escalation_group: management

  INTERFACE_DOWN:
    regex: 'interface .* (down|link down)|link state changed to down'
    severity: low
    recipients: network
    digest: true

  DFS_RADAR:
    regex: 'radar was detected'
    severity: low
    recipients: network
    digest: true

  REBOOT:
    regex: 'Systool Rebooting|Kernel panic'
    severity: critical
    recipients: ops
    escalation_after: 30m
    escalation_group: management
__ALERTS_YAML__
  write_if_missing "$RECIP" 0644 <<'__RECIPIENTS_YAML__'
# Recipient groups. Reference these by name in alerts.yaml.
groups:
  ops:
    - ops@certifiedgeeks.net
  storage:
    - storage@certifiedgeeks.net
  security:
    - security@certifiedgeeks.net
  backup:
    - backup@certifiedgeeks.net
  network:
    - netops@certifiedgeeks.net
  management:
    - matt@certifiedgeeks.net
__RECIPIENTS_YAML__
  write_if_missing "$RELAYS_YAML" 0644 <<'__RELAYS_YAML__'
# ============================================================================
#  relays.yaml -- mail relays and failover order. Managed via:
#      syslog-alert-router.sh relays        (interactive menu)
#  or  alert-relays.py {list,add,del,set-order}
#
#  CONTAINS NO SECRETS. Authenticated relays reference a 0600 secret file
#  (or a secret_cmd). The dispatcher tries relays in 'order' until one accepts;
#  an alert may override with its own 'relay:'/'relays:' in alerts.yaml.
#
#  transport: smtp     host/port/security(none|starttls|tls)/from/auth/user/
#                      secret_file or secret_cmd / tls_verify
#  transport: sendmail pipes to a local MTA binary (default /usr/sbin/sendmail)
# ============================================================================
relays:
  order:
    - local
  defs:
    local:
      transport: sendmail
      sendmail: /usr/sbin/sendmail
__RELAYS_YAML__
  write_if_missing "$WEBUI_YAML" 0644 <<'__WEBUI_YAML__'
# webui.yaml -- web GUI service. Manage via: syslog-alert-router.sh webui ...
# auth: none | basic (basic needs a password: 'webui password'). tls: true needs
# tls_cert/tls_key (the self-signed /etc/alerts/tls pair, or your wildcard cert).
webui:
  enabled: false
  bind: 127.0.0.1        # 0.0.0.0 to reach it from the LAN
  port: 8750
  auth: none             # none | basic
  user: admin
  tls: false
  tls_cert: /etc/alerts/tls/cert.pem
  tls_key: /etc/alerts/tls/key.pem
__WEBUI_YAML__
  write_if_missing "$TPLDIR/backup_failed.txt" 0644 <<'__TPL_BACKUP_FAILED_TXT__'
BACKUP FAILURE on {{host}}

Time:    {{time}}
Details: {{message}}
__TPL_BACKUP_FAILED_TXT__
  write_if_missing "$TPLDIR/disk_full.html" 0644 <<'__TPL_DISK_FULL_HTML__'
<html><body style="font-family:sans-serif">
  <h2 style="color:#b00">Disk Space Alert</h2>
  <p>A filesystem on <b>{{host}}</b> is critically full.</p>
  <table cellpadding="4"><tr><td><b>Time</b></td><td>{{time}}</td></tr>
  <tr><td><b>Details</b></td><td>{{message}}</td></tr></table>
</body></html>
__TPL_DISK_FULL_HTML__
  write_if_missing "$TPLDIR/disk_full.txt" 0644 <<'__TPL_DISK_FULL_TXT__'
DISK SPACE ALERT on {{host}}

A filesystem is critically full. Investigate before services fail.

Time:    {{time}}
Details: {{message}}
__TPL_DISK_FULL_TXT__
  write_if_missing "$TPLDIR/generic.html" 0644 <<'__TPL_GENERIC_HTML__'
<html><body style="font-family:sans-serif;color:#222">
  <h2 style="margin-bottom:4px">{{alert}} <small style="color:#888">({{severity}})</small></h2>
  <table cellpadding="4" style="border-collapse:collapse">
    <tr><td><b>Host</b></td><td>{{host}}</td></tr>
    <tr><td><b>Program</b></td><td>{{program}}</td></tr>
    <tr><td><b>Time</b></td><td>{{time}}</td></tr>
  </table>
  <pre style="background:#f4f4f4;border:1px solid #ddd;padding:8px">{{message}}</pre>
</body></html>
__TPL_GENERIC_HTML__
  write_if_missing "$TPLDIR/generic.txt" 0644 <<'__TPL_GENERIC_TXT__'
Alert:    {{alert}}
Severity: {{severity}}
Host:     {{host}}
Program:  {{program}}
Time:     {{time}}

{{message}}
__TPL_GENERIC_TXT__
  write_if_missing "$TPLDIR/ssh_bruteforce.html" 0644 <<'__TPL_SSH_BRUTEFORCE_HTML__'
<html><body style="font-family:sans-serif">
  <h2 style="color:#b00">Authentication Brute Force</h2>
  <p>Repeated auth failures on <b>{{host}}</b>.</p>
  <pre style="background:#fff3f3;border:1px solid #f0c0c0;padding:8px">{{message}}</pre>
  <p style="color:#888">{{time}} &middot; {{program}}</p>
</body></html>
__TPL_SSH_BRUTEFORCE_HTML__
  write_if_missing "$TPLDIR/ssh_bruteforce.txt" 0644 <<'__TPL_SSH_BRUTEFORCE_TXT__'
SSH / AUTH BRUTE FORCE on {{host}}

Repeated authentication failures detected.

Time:    {{time}}
Program: {{program}}
Details: {{message}}
__TPL_SSH_BRUTEFORCE_TXT__
}

# =============================================================================
# prerequisites
# =============================================================================
PKG_MGR=""
detect_pkg() {
  if command -v apt-get >/dev/null 2>&1; then PKG_MGR=apt
  elif command -v dnf >/dev/null 2>&1; then PKG_MGR=dnf
  elif command -v yum >/dev/null 2>&1; then PKG_MGR=yum
  else PKG_MGR=""; fi
}

map_pkg() {  # logical name -> distro package name
  case "$PKG_MGR:$1" in
    apt:syslog-ng) echo "syslog-ng-core";;
    apt:yaml)      echo "python3-yaml";;
    apt:cron)      echo "cron";;
    dnf:yaml|yum:yaml) echo "python3-pyyaml";;
    dnf:cron|yum:cron) echo "cronie";;
    *:python3)     echo "python3";;
    *:ca-certs)    echo "ca-certificates";;
    apt:openssh)   echo "openssh-client";;
    dnf:openssh|yum:openssh) echo "openssh-clients";;
    *:openssh)     echo "openssh-client";;
    *)             echo "$1";;
  esac
}

pkg_install() {
  if in_container; then info "(container) skipping package install -- image provides: $*"; return 0; fi
  case "$PKG_MGR" in
    apt) DEBIAN_FRONTEND=noninteractive apt-get update -qq \
         && DEBIAN_FRONTEND=noninteractive apt-get install -y "$@";;
    dnf) dnf install -y "$@";;
    yum) yum install -y "$@";;
    *)   return 1;;
  esac
}

install_prereqs() {
  detect_pkg
  local want=()
  command -v syslog-ng >/dev/null 2>&1            || want+=("syslog-ng")
  command -v python3   >/dev/null 2>&1            || want+=("python3")
  python3 -c 'import yaml' >/dev/null 2>&1        || want+=("yaml")
  command -v crontab   >/dev/null 2>&1            || want+=("cron")
  command -v openssl   >/dev/null 2>&1            || want+=("openssl")
  command -v ssh-keygen >/dev/null 2>&1           || want+=("openssh")
  [ -f /etc/ssl/certs/ca-certificates.crt ]      || want+=("ca-certs")
  if [ ${#want[@]} -eq 0 ]; then
    info "All prerequisites present."
    return 0
  fi
  [ -n "$PKG_MGR" ] || die "Missing prerequisites (${want[*]}) and no apt/dnf/yum found. Install them manually."
  local pkgs=() w
  for w in "${want[@]}"; do pkgs+=("$(map_pkg "$w")"); done
  printf '%s\n' "${want[@]}" | grep -q '^syslog-ng$' && \
    warn "Installing syslog-ng. If this host currently runs rsyslog, verify which daemon owns /dev/log afterward."
  info "Installing prerequisites: ${pkgs[*]}"
  pkg_install "${pkgs[@]}" || die "Prerequisite install failed (see apt/dnf output above)."
  command -v systemctl >/dev/null 2>&1 && systemctl enable --now cron >/dev/null 2>&1 || true
  python3 -c 'import yaml' >/dev/null 2>&1 || die "python3-yaml still missing after install."
  # Apprise is only needed for push/webhook relays; pull it in if one is configured.
  if [ -f "$RELAYS_YAML" ] && grep -Eq 'transport:[[:space:]]*apprise' "$RELAYS_YAML" 2>/dev/null; then
    ensure_apprise || true
  fi
}

# Install the Apprise library (for ntfy/Discord/Slack/Teams/webhook relays).
# Non-fatal: email-only installs never need it. apt first, then pip fallback.
ensure_apprise() {
  python3 -c 'import apprise' >/dev/null 2>&1 && return 0
  info "Installing Apprise (push/webhook notification library)..."
  detect_pkg
  local out="" o2=""
  if [ "$PKG_MGR" = apt ]; then
    out="$(DEBIAN_FRONTEND=noninteractive apt-get install -y python3-apprise 2>&1)" || true
    python3 -c 'import apprise' >/dev/null 2>&1 && return 0
    # cache may be stale -> update then retry
    o2="$(DEBIAN_FRONTEND=noninteractive apt-get update 2>&1; DEBIAN_FRONTEND=noninteractive apt-get install -y python3-apprise 2>&1)" || true
    out="$out
$o2"
    python3 -c 'import apprise' >/dev/null 2>&1 && return 0
  fi
  # pip fallback -- install pip itself if it is missing
  if ! python3 -m pip --version >/dev/null 2>&1; then
    info "pip is not present; attempting to install python3-pip..."
    [ "$PKG_MGR" = apt ] && DEBIAN_FRONTEND=noninteractive apt-get install -y python3-pip >/dev/null 2>&1 || true
  fi
  if python3 -m pip --version >/dev/null 2>&1; then
    o2="$(python3 -m pip install --break-system-packages apprise 2>&1)" || true
    out="$out
$o2"
    python3 -c 'import apprise' >/dev/null 2>&1 && return 0
  else
    out="$out
pip is not available (python3-pip could not be installed)"
  fi
  warn "Could not install Apprise automatically. Last output:"
  printf '%s\n' "$out" | grep -viE '^[[:space:]]*$' | tail -6 | sed 's/^/    /' || true
  warn "Common causes: this box has no outbound internet (apt/PyPI unreachable), or"
  warn "the 'universe' apt component is disabled. Fixes:"
  warn "  - online:  sudo apt-get update && sudo apt-get install -y python3-apprise"
  warn "  - offline: copy the python3-apprise .deb (and deps) from an online box and dpkg -i"
  warn "  - or avoid external services: use an internal ntfy/webhook relay on your LAN."
  warn "Note: even with Apprise installed, delivery to an external service (e.g. Discord)"
  warn "still needs this box to reach that service over the network."
  return 1
}

# =============================================================================
# preflight
# =============================================================================
preflight() {
  need_root
  install_prereqs
  python3 - <<'PY' || die "Python 3.6+ required."
import sys; sys.exit(0 if sys.version_info[:2] >= (3,6) else 1)
PY
  command -v syslog-ng >/dev/null 2>&1 || die "syslog-ng missing after prerequisite install."
  mkdir -p "$CONFD"
}

# =============================================================================
# mail transport: Postfix as an outbound smarthost.
#   * listens on SMTP/25, relays only for RFC 1918 clients (mynetworks),
#   * forwards everything through the DEFAULT relay (first SMTP relay in the
#     relays.yaml failover order), reusing its host/port/security/credentials,
#   * provides /usr/sbin/sendmail for the box itself.
# =============================================================================
RELAY_NETWORKS_DEFAULT="127.0.0.0/8,[::1]/128,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"

detect_sendmail() { [ -x /usr/sbin/sendmail ] || command -v sendmail >/dev/null 2>&1; }

get_from() {
  local f; f="$(_settings_get from)"
  [ -n "$f" ] && { echo "$f"; return 0; }
  echo "monitor@$(hostname -f 2>/dev/null || hostname)"
}

# Emit "host<TAB>port<TAB>security<TAB>auth(0|1)<TAB>user" for the default relay
# (first smtp relay in the failover order). If $1 is given and auth is on, also
# writes that path as a Postfix sasl_passwd map (0600) using the relay's secret.
postfix_smarthost() {  # [sasl_passwd_path]
  SASL="${1:-}" ALERT_LIB_DIR="$LIBDIR" ALERT_CONFIG_DIR="$CFGDIR" python3 - <<'PY'
import os, sys, logging
sys.path.insert(0, os.environ["ALERT_LIB_DIR"])
import alertlib as A
sasl = os.environ.get("SASL", "")
try:
    order, relays = A.load_relays()
    groups = A.load_relay_groups() if hasattr(A, "load_relay_groups") else {}
except Exception:
    sys.exit(0)
def _flatten(tokens, seen=None, depth=0):
    seen = seen or set(); out = []
    if depth > 12:
        return out
    for tok in (tokens or []):
        if isinstance(tok, (list, tuple)):
            out.extend(_flatten(list(tok), seen, depth + 1))
        elif isinstance(tok, str) and tok.startswith("@"):
            g = tok[1:]
            gd = groups.get(g)
            if g not in seen and isinstance(gd, dict):
                out.extend(_flatten(gd.get("members") or [], seen | {g}, depth + 1))
        else:
            out.append(tok)
    return out
chosen = None
for name in (_flatten(order) or list(relays)):
    r = relays.get(name) or {}
    if str(r.get("transport", "smtp")).lower() == "smtp" and r.get("host"):
        chosen = r; break
if not chosen:
    sys.exit(0)
host = chosen["host"]; port = int(chosen.get("port", 587))
sec = str(chosen.get("security", "starttls")).lower()
auth = 1 if chosen.get("auth") else 0
user = chosen.get("user", "") if auth else ""
if auth and sasl:
    try:
        pw = A._read_secret(chosen, logging.getLogger("postfix"))
    except Exception as e:
        sys.stderr.write("could not read relay secret: %s\n" % e); pw = None
    if pw:
        with open(sasl, "w") as f:
            f.write("[%s]:%s %s:%s\n" % (host, port, user, pw))
        os.chmod(sasl, 0o600)
print("%s\t%s\t%s\t%s\t%s" % (host, port, sec, auth, user))
PY
}

install_postfix_pkg() {
  if command -v postfix >/dev/null 2>&1 && detect_sendmail; then return 0; fi
  detect_pkg
  [ "$PKG_MGR" = apt ] || die "Need apt to install postfix. Install 'postfix' manually."
  local mailname; mailname="$(hostname -f 2>/dev/null || hostname)"
  echo "postfix postfix/main_mailer_type select Local only" | debconf-set-selections 2>/dev/null || true
  echo "postfix postfix/mailname string $mailname"          | debconf-set-selections 2>/dev/null || true
  info "Installing postfix (noninteractive)..."
  DEBIAN_FRONTEND=noninteractive pkg_install postfix || die "postfix install failed (see apt output)."
  detect_sendmail || die "postfix did not provide /usr/sbin/sendmail."
}

# Configure Postfix as a relay/smarthost driven by the default relay + settings.
configure_postfix() {
  command -v postconf >/dev/null 2>&1 || { warn "postfix not installed; skipping mail config."; return 1; }
  # Seed base config if absent (the container image installs postfix with "No
  # configuration", so /etc/postfix/{main,master}.cf don't exist until we create them;
  # postconf -e below needs main.cf to exist).
  mkdir -p /etc/postfix
  [ -f /etc/postfix/main.cf ] || cp /usr/share/postfix/main.cf.debian /etc/postfix/main.cf 2>/dev/null || postconf -d >/etc/postfix/main.cf 2>/dev/null || true
  [ -f /etc/postfix/master.cf ] || cp /usr/share/postfix/master.cf.dist /etc/postfix/master.cf 2>/dev/null || true
  local mailname nets enable
  mailname="$(hostname -f 2>/dev/null || hostname)"
  nets="$(_settings_get relay_networks)"; nets="${nets:-$RELAY_NETWORKS_DEFAULT}"
  enable="$(_settings_get smtp_relay_enable)"
  postconf -e "myhostname = $mailname"
  postconf -e "myorigin = \$myhostname"
  postconf -e "mydestination = localhost"
  postconf -e "inet_protocols = ipv4"
  postconf -e "mynetworks = ${nets//,/ }"
  postconf -e "message_size_limit = 20480000"
  postconf -e "smtpd_relay_restrictions = permit_mynetworks, reject_unauth_destination"
  postconf -e "smtpd_recipient_restrictions = permit_mynetworks, reject_unauth_destination"
  case "$enable" in
    0|false|False|no|No|off|Off)
      postconf -e "inet_interfaces = loopback-only"
      info "SMTP relay listener DISABLED (sendmail only; set smtp_relay_enable: true to enable).";;
    *)
      postconf -e "inet_interfaces = all"
      postconf -e "smtpd_client_restrictions = permit_mynetworks, reject"
      info "SMTP relay listening on :25 for: ${nets//,/ }";;
  esac
  local relayinfo host port sec auth user
  relayinfo="$(postfix_smarthost /etc/postfix/sasl_passwd)" || true
  if [ -z "$relayinfo" ]; then
    MTA_MISSING=1
    postconf -e "relayhost ="
    postconf -e "smtp_sasl_auth_enable = no"
    warn "No SMTP relay defined yet: Postfix will accept LAN mail but cannot relay it out."
    warn "Add an SMTP relay in the relay manager (option 3) and put it first in the order."
  else
    IFS=$'\t' read -r host port sec auth user <<<"$relayinfo"
    postconf -e "relayhost = [$host]:$port"
    postconf -e "smtp_tls_CAfile = /etc/ssl/certs/ca-certificates.crt"
    case "$sec" in
      tls)      postconf -e "smtp_tls_security_level = encrypt"; postconf -e "smtp_tls_wrappermode = yes";;
      starttls) postconf -e "smtp_tls_security_level = encrypt"; postconf -e "smtp_tls_wrappermode = no";;
      *)        postconf -e "smtp_tls_security_level = may";     postconf -e "smtp_tls_wrappermode = no";;
    esac
    if [ "$auth" = "1" ]; then
      postconf -e "smtp_sasl_auth_enable = yes"
      postconf -e "smtp_sasl_password_maps = hash:/etc/postfix/sasl_passwd"
      postconf -e "smtp_sasl_security_options = noanonymous"
      [ -f /etc/postfix/sasl_passwd ] && { chmod 0600 /etc/postfix/sasl_passwd; postmap /etc/postfix/sasl_passwd; }
    else
      postconf -e "smtp_sasl_auth_enable = no"
    fi
    info "Postfix smarthost -> [$host]:$port (tls $sec${user:+, auth $user})."
  fi
  if in_container; then
    # supervisord owns the postfix process in the container. Never start a
    # second, daemonized master here: it would grab the queue/pid and :25, and
    # supervisord's own "postfix start-fg" would then die with "already running"
    # (exit 1) in a permanent crash loop. Only reload if it's already supervised
    # (e.g. a live relay change from the GUI); otherwise leave it for supervisord.
    if postfix status >/dev/null 2>&1; then
      postfix reload >/dev/null 2>&1 || true
    fi
  elif command -v systemctl >/dev/null 2>&1; then
    systemctl enable postfix >/dev/null 2>&1 || true
    systemctl restart postfix || warn "postfix restart failed; check: journalctl -xeu postfix"
  else
    service postfix restart 2>/dev/null || warn "Could not restart postfix."
  fi
}

ensure_mta() { install_postfix_pkg; configure_postfix; }

# =============================================================================
# generate the syslog-ng coarse filter from alerts.yaml
# =============================================================================
generate_fragment() {
  info "Generating alert filter + dispatch path -> $FRAGMENT"
  local tmp; tmp="$(mktemp "${FRAGMENT}.tmp.XXXXXX")"
  DISPATCH="$DISPATCH" ALERTS="$ALERTS" python3 - <<'PYGEN' > "$tmp"
import os, sys, yaml
doc = yaml.safe_load(open(os.environ["ALERTS"], encoding="utf-8")) or {}
pats = [a["regex"] for a in (doc.get("alerts") or {}).values()
        if isinstance(a, dict) and a.get("regex")]
if not pats:
    sys.stderr.write("no regex patterns in alerts.yaml\n"); sys.exit(1)
s = doc.get("settings") or {}


def asbool(v, d):
    return d if v is None else str(v).strip().lower() in ("1", "true", "yes", "on")


def asint(v, d):
    try:
        return int(v)
    except Exception:
        return d


srcs = []
if asint(s.get("listen_udp"), 514) or asint(s.get("listen_tcp"), 514):
    srcs.append("source(s_net);")
if asint(s.get("listen_tls"), 6514):
    srcs.append("source(s_net_tls);")
if asbool(s.get("listen_local"), True):
    srcs.append("source(s_local);")
if not srcs:
    srcs = ["source(s_net);"]
disp = os.environ["DISPATCH"]


def esc(p):
    return p.replace("\\", "\\\\").replace('"', '\\"')


terms = ['    message("%s" type(pcre) flags(ignore-case))' % esc(p) for p in pats]
print("# AUTO-GENERATED by syslog-alert-router.sh -- do not edit by hand.")
print("# Source of truth: %s   Regenerate: syslog-alert-router.sh regen" % os.environ["ALERTS"])
print("# Sources s_net / s_net_tls / s_local are defined in syslog-ng.conf.")
print()
print("filter f_alert_coarse {")
print(" or\n".join(terms) + ";")
print("};")
print()
print("destination d_alert_dispatch {")
print('    program("%s"' % disp)
print('        template("$ISODATE|$HOST|$PROGRAM|$MESSAGE\\n"));')
print("};")
print()
print("log { %s filter(f_alert_coarse); destination(d_alert_dispatch); };" % " ".join(srcs))
PYGEN
  backup "$FRAGMENT"; chmod 0644 "$tmp"; mv -f -- "$tmp" "$FRAGMENT"
  info "Validating syslog-ng configuration..."
  if ! validate_syslogng; then
    err "syslog-ng config validation FAILED."
    if ls "${FRAGMENT}.bak."* >/dev/null 2>&1; then
      cp -a -- "$(ls -1t "${FRAGMENT}.bak."* | head -n1)" "$FRAGMENT"; warn "Restored previous fragment."
    else rm -f -- "$FRAGMENT"; warn "Removed bad fragment."; fi
    die "Fix alerts.yaml and re-run. Running syslog-ng was NOT touched."
  fi
  info "Config valid."
}

install_cron() {
  if in_container; then info "(container) sweeper runs via the container scheduler, not cron"; return 0; fi
  info "Installing sweeper cron -> $CRON"
  atomic_write "$CRON" 0644 <<EOF
# alert-sweeper: escalations, digests, pruning. Managed by syslog-alert-router.sh
# Time-driven work the stdin dispatcher can't do on its own.
*/5 * * * * root $SWEEPER >/dev/null 2>&1
EOF
}

# =============================================================================
# subcommands
# =============================================================================
# =============================================================================
# web GUI service
# =============================================================================
webui_get() {  # read one webui.yaml key
  python3 - "$1" <<PY 2>/dev/null
import yaml,sys
try: d=yaml.safe_load(open("$WEBUI_YAML")) or {}
except Exception: d={}
print((d.get("webui") or {}).get(sys.argv[1],""))
PY
}

# A human-usable address for the GUI URL. When bind is a wildcard (0.0.0.0 / ::),
# the socket still listens on ALL interfaces -- this only picks a concrete IP to
# print so the URL is clickable. In a host-network container this resolves to the
# host's own IP. Falls back to the configured value if nothing can be resolved.
_webui_display_host() {
  local b; b="$(webui_get bind)"
  case "$b" in
    ""|0.0.0.0|"*"|::|"[::]"|::0|0.0.0.0/0)
      local ip
      ip="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1)"
      [ -n "$ip" ] || ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
      [ -n "$ip" ] || ip="$b"
      printf '%s' "$ip" ;;
    *) printf '%s' "$b" ;;
  esac
}

webui_put() {  # set one webui.yaml key (coerces true/false/int)
  python3 - "$1" "$2" <<PY
import yaml,sys
p="$WEBUI_YAML"
try: d=yaml.safe_load(open(p)) or {}
except Exception: d={}
w=d.setdefault("webui",{}); k,v=sys.argv[1],sys.argv[2]
if v in ("true","false"): v=(v=="true")
elif v.isdigit(): v=int(v)
w[k]=v
yaml.safe_dump(d, open(p,"w"), default_flow_style=False, sort_keys=False)
PY
}

write_webui_service() {
  atomic_write "$WEBUI_UNIT" 0644 <<EOF
[Unit]
Description=syslog-alert-router web GUI
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/env python3 $WEBUI
Restart=on-failure
RestartSec=3
NoNewPrivileges=yes
ProtectHome=yes

[Install]
WantedBy=multi-user.target
EOF
  command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload >/dev/null 2>&1 || true
}

# Enable/start or stop the service to match webui.enabled; refuse basic w/o password.
webui_apply() {
  local en auth; en="$(webui_get enabled)"; auth="$(webui_get auth)"
  case "$en" in 1|true|True|yes|on) en=1;; *) en=0;; esac
  if [ "$en" != 1 ]; then
    if in_container; then _container_supervisor_sync   # regenerate without alert-webui -> supervisord stops it
    else command -v systemctl >/dev/null 2>&1 && systemctl disable --now alert-webui >/dev/null 2>&1 || true; fi
    return 0
  fi
  if [ "$auth" = basic ] && [ ! -s "$WEBUI_PASS" ]; then
    warn "Web GUI auth=basic but no password set. Run: $0 webui password"; return 1
  fi
  write_webui_service
  if in_container; then
    _container_supervisor_sync   # add + start alert-webui under supervisord now
    local sch2; [ "$(webui_get tls)" = "True" ] && sch2=https || sch2=http
    info "Web GUI supervised; running at $sch2://$(_webui_display_host):$(webui_get port)/"
    return 0
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable alert-webui >/dev/null 2>&1 || true
    if systemctl restart alert-webui >/dev/null 2>&1; then
      local sch; [ "$(webui_get tls)" = "True" ] && sch=https || sch=http
      info "Web GUI running at $sch://$(_webui_display_host):$(webui_get port)/"
    else
      err "Web GUI failed to start; see: journalctl -xeu alert-webui"; return 1
    fi
  fi
}

_menu_webui() {
  local b p a u t cert key en
  echo "Current web GUI config:"; python3 "$WEBUI" --check 2>/dev/null || echo "  (not readable yet)"
  printf 'bind address [blank=keep; 0.0.0.0 = reachable from LAN]> '; read -r b; [ -n "$b" ] && webui_put bind "$b"
  printf 'port [blank=keep]> '; read -r p; [ -n "$p" ] && webui_put port "$p"
  printf 'auth [none/basic, blank=keep]> '; read -r a; [ -n "$a" ] && webui_put auth "$a"
  if [ "$a" = basic ] || { [ -z "$a" ] && [ "$(webui_get auth)" = basic ]; }; then
    printf 'username [blank=keep]> '; read -r u; [ -n "$u" ] && webui_put user "$u"
    [ -s "$WEBUI_PASS" ] || { echo "No password set yet:"; cmd_webui password; }
  fi
  printf 'enable TLS? [y/n, blank=keep]> '; read -r t
  case "$t" in
    y|Y) webui_put tls true
         printf 'cert path [blank=keep]> '; read -r cert; [ -n "$cert" ] && webui_put tls_cert "$cert"
         printf 'key path  [blank=keep]> '; read -r key;  [ -n "$key" ]  && webui_put tls_key "$key";;
    n|N) webui_put tls false;;
  esac
  printf 'enable + (re)start the web GUI now? [y/n]> '; read -r en
  case "$en" in y|Y) webui_put enabled true;; n|N) webui_put enabled false;; esac
  webui_apply || true
}

cmd_webui() {
  need_root
  local sub="${1:-status}"
  case "$sub" in
    enable)   webui_put enabled true; webui_apply;;
    disable)  webui_put enabled false; webui_apply; info "Web GUI disabled.";;
    password) printf 'Web GUI password (input hidden): '; stty -echo 2>/dev/null
              read -r pw; stty echo 2>/dev/null; echo
              [ -n "$pw" ] || { echo "empty; not set"; return 1; }
              printf '%s\n' "$pw" | python3 "$WEBUI" --set-password; webui_apply || true;;
    config)   _menu_webui;;
    status)   systemctl status alert-webui --no-pager 2>/dev/null || echo "(service not installed)";;
    *) echo "usage: $0 webui {enable|disable|password|config|status}";;
  esac
}

cmd_install() {
  preflight
  mkdir -p "$LIBDIR" "$CFGDIR" "$TPLDIR" "$DBDIR" "$LOGDIR" "$ARCHIVE_DIR"
  chmod 0755 "$DBDIR" "$LOGDIR"
  ensure_secrets_dir
  write_code
  bootstrap_config
  ensure_tls_cert || true
  ensure_mta
  info "Validating config..."
  python3 "$DISPATCH" --check || die "Config failed validation; aborting before touching syslog-ng."
  write_base_syslogng
  write_logmaint
  generate_fragment
  install_cron
  webui_apply || true
  if in_container; then
    info "Configuration ready (v$VERSION); supervisord will start the services."
    return 0
  fi
  if restart_syslogng; then
    info "Install complete (v$VERSION)."
  else
    err "Install wrote all files, but syslog-ng failed to start — see the log above."
    err "Recover with: systemctl status syslog-ng ; journalctl -xeu syslog-ng"
    return 1
  fi
  if [ "$MTA_MISSING" = "1" ]; then
    cat <<EOF

*** OUTBOUND MAIL NOT YET CONFIGURED ***
Postfix is installed and listening on :25 for RFC 1918 clients, but no SMTP
relay is defined yet, so it can't forward mail out (and alerts via the 'local'
relay won't deliver). Add your smarthost as the FIRST relay:

  $0 relays      # add an SMTP relay (host/port/STARTTLS/auth), set it first in the order

The first SMTP relay in the order becomes both the alert default and the Postfix
smarthost. Re-run is automatic when you leave the relay manager.
EOF
  fi
  cat <<EOF

Listening:
  syslog : UDP/TCP 514 and TLS 6514 (self-signed cert in $TLSDIR), plus local logs.
  mail   : SMTP 25 for RFC 1918 clients -> relayed via the default relay.
Point your FortiGate / pfSense / Ubiquiti syslog AND their email at this box's IP.

Next steps:
  1. Relay/smarthost:   $0 relays    (first SMTP relay = default + Postfix smarthost)
  2. Recipients/rules:  $0 rules
  3. Confirm mail path: $0 mailtest you@certifiedgeeks.net
  4. Dry-run a rule:    $0 test "kernel: Out of memory: Killed process 1 (mysqld)"
  5. Watch it work:     tail -f $LOGDIR/dispatcher.log   (and $ARCHIVE_DIR/<host>/…)
EOF
}

cmd_setup_mta() {
  need_root
  install_postfix_pkg
  configure_postfix
  detect_sendmail && info "Mailer ready: Postfix (/usr/sbin/sendmail)." || warn "sendmail still missing."
}

cmd_mailtest() {
  local to="${1:-}"
  [ -n "$to" ] || die "Usage: $0 mailtest [--relay NAME] you@example.com"
  ALERT_LIB_DIR="$LIBDIR" ALERT_CONFIG_DIR="$CFGDIR" ALERT_TEMPLATE_DIR="$TPLDIR" \
  ALERT_SECRETS_DIR="$SECRETS" RELAY_NAME="$RELAY" \
    python3 - "$to" <<'PY'
import os, sys
sys.path.insert(0, os.environ.get("ALERT_LIB_DIR", "/usr/local/lib/alerts"))
import alertlib as A
settings, _, _ = A.load_config()
order, relays = A.load_relays()
rgroups = A.load_relay_groups() if hasattr(A, "load_relay_groups") else {}
name = os.environ.get("RELAY_NAME") or ""
chain = [name] if name else None
label = name or "default chain"
ok, used = A.send_mail(settings, [sys.argv[1]],
                       "[TEST] syslog-alert-router mail path",
                       "If you can read this, the alert mail path works (relay: %s).\n" % label,
                       "<p>If you can read this, the alert mail path works.</p>",
                       relays=relays, order=order, chain=chain, log=None,
                       relay_groups=rgroups)
print("OK: delivered via %s" % used if ok else "FAIL: %s" % used)
sys.exit(0 if ok else 1)
PY
}

# ---- interactive relay manager ---------------------------------------------
_menu_edit_relay() {
  local name host port sec frm au user args
  printf 'relay name to edit> '; read -r name
  [ -n "$name" ] || { echo "cancelled"; return 0; }
  python3 "$ALERTRELAYS" show "$name" >/dev/null 2>&1 || { echo "no such relay: $name"; return 0; }
  echo "Current definition:"; python3 "$ALERTRELAYS" show "$name" | sed 's/^/  /'
  echo "New values (blank = keep current):"
  printf 'host> '; read -r host
  printf 'port> '; read -r port
  printf 'security [none/starttls/tls]> '; read -r sec
  printf 'envelope from ("-" to clear)> '; read -r frm
  printf 'requires auth? [on/off, blank = keep]> '; read -r au
  printf 'username (for auth)> '; read -r user
  args=(edit --name "$name")
  [ -n "$host" ] && args+=(--host "$host")
  [ -n "$port" ] && args+=(--port "$port")
  [ -n "$sec" ]  && args+=(--security "$sec")
  if [ -n "$frm" ]; then [ "$frm" = "-" ] && args+=(--from "") || args+=(--from "$frm"); fi
  [ -n "$user" ] && args+=(--user "$user")
  case "$au" in
    on|On|y|Y|yes)
      if [ ! -s "$SECRETS/$name.pw" ]; then
        echo "Auth needs a password (none stored yet):"
        local sf; sf="$(write_secret "$name")" || { echo "password not set; aborting edit"; return 0; }
        args+=(--secret-file "$sf")
      fi
      args+=(--auth on);;
    off|Off|n|N|no) args+=(--auth off);;
  esac
  python3 "$ALERTRELAYS" "${args[@]}"
}

_menu_add_relay() {
  local name tr host port sec frm ver au user noverify authargs sfile smp urls sfa
  printf 'relay name (short label, e.g. dreamhost)> '; read -r name
  [ -n "$name" ] || { echo "cancelled"; return 0; }
  case "$name" in
    *[!A-Za-z0-9_-]*) echo "invalid name: use only letters, digits, _ or - (not a hostname)"; return 0;;
  esac
  printf 'transport [smtp/sendmail/apprise] (smtp)> '; read -r tr; tr="${tr:-smtp}"
  if [ "$tr" = "sendmail" ]; then
    printf 'sendmail path (blank = system default)> '; read -r smp
    python3 "$ALERTRELAYS" add --name "$name" --transport sendmail ${smp:+--sendmail "$smp"}
    return
  fi
  if [ "$tr" = "apprise" ]; then
    echo "Apprise URL(s) — a token goes in a secret file via the {secret} placeholder:"
    echo "  ntfy (self-hosted):  ntfy://ntfy.certifiedgeeks.net/alerts"
    echo "  ntfy + token:        ntfys://{secret}@ntfy.certifiedgeeks.net/alerts   (secret = ':tk_xxx')"
    echo "  discord:             discord://{secret}       (secret = 'webhook_id/webhook_token')"
    echo "  slack:               slack://{secret}         (secret = 'TokenA/TokenB/TokenC')"
    echo "  teams:               msteams://{secret}"
    echo "  generic webhook:     json://host/path   or   form://host/path"
    printf 'URL(s), comma-separated> '; read -r urls
    [ -n "$urls" ] || { echo "at least one URL required"; return; }
    sfa=""
    case "$urls" in
      *'{secret}'*)
        echo "A URL uses {secret}; store the token now (input hidden)."
        sfa="$(write_secret "$name")" || { echo "secret not set; relay not added"; return; };;
    esac
    ensure_apprise || true
    python3 "$ALERTRELAYS" add --name "$name" --transport apprise --urls "$urls" ${sfa:+--secret-file "$sfa"}
    return
  fi
  printf 'host> '; read -r host; [ -n "$host" ] || { echo "host required"; return; }
  printf 'port (25)> '; read -r port; port="${port:-25}"
  printf 'security [none/starttls/tls] (starttls)> '; read -r sec; sec="${sec:-starttls}"
  printf 'envelope from (blank = use global)> '; read -r frm
  printf 'verify TLS certificate? [Y/n]> '; read -r ver
  noverify=""; case "$ver" in n|N) noverify="--tls-no-verify";; esac
  authargs=""
  printf 'requires authentication? [Y/n]> '; read -r au
  case "$au" in
    n|N) : ;;
    *) printf 'username> '; read -r user
       [ -n "$user" ] || { echo "username required for auth"; return; }
       sfile="$(write_secret "$name")" || { echo "password not set; relay not added"; return; }
       authargs="--auth --user $user --secret-file $sfile";;
  esac
  python3 "$ALERTRELAYS" add --name "$name" --transport smtp --host "$host" \
    --port "$port" --security "$sec" ${frm:+--from "$frm"} $noverify $authargs
}

_menu_set_password() {
  local name; printf 'relay name> '; read -r name
  [ -n "$name" ] || { echo "name required"; return; }
  local p; p="$(write_secret "$name")" && info "Secret written to $p (referenced as secret_file)."
}

_menu_set_order() {
  python3 "$ALERTRELAYS" list
  printf 'new order (comma-separated names)> '; read -r ord
  [ -n "$ord" ] && python3 "$ALERTRELAYS" set-order "$ord"
}

_menu_del_relay() {
  local name rm; printf 'relay name to delete> '; read -r name
  [ -n "$name" ] || return
  python3 "$ALERTRELAYS" del "$name"
  if [ -f "$SECRETS/$name.pw" ]; then
    printf 'also delete its secret file %s? [y/N]> ' "$SECRETS/$name.pw"; read -r rm
    case "$rm" in y|Y) rm -f "$SECRETS/$name.pw"; info "secret removed";; esac
  fi
}

_menu_test_relay() {
  local name addr; printf 'relay name (blank = default chain)> '; read -r name
  printf 'send test to> '; read -r addr; [ -n "$addr" ] || return
  RELAY="$name" cmd_mailtest "$addr"
}

cmd_relays() {
  need_root
  [ -x "$ALERTRELAYS" ] || die "Relay manager not installed; run '$0 install' first."
  ensure_secrets_dir
  while true; do
    echo; echo "================ Relay Manager ================"
    python3 "$ALERTRELAYS" list
    echo "-----------------------------------------------"
    echo "  a) add relay      e) edit relay"
    echo "  o) set order      p) set password"
    echo "  t) test relay     d) delete relay"
    echo "  g) relay groups (fan-out / failover)"
    echo "  q) quit"
    printf 'choose> '; read -r choice
    case "$choice" in
      a|A) _menu_add_relay || true;;
      e|E) _menu_edit_relay || true;;
      o|O) _menu_set_order || true;;
      p|P) _menu_set_password || true;;
      d|D) _menu_del_relay || true;;
      t|T) _menu_test_relay || true;;
      g|G) _menu_relay_groups || true;;
      q|Q|"") break;;
      *) echo "unknown option";;
    esac
  done
  python3 "$ALERTRELAYS" check || warn "relays.yaml has issues; review above."
  if command -v postconf >/dev/null 2>&1; then
    info "Re-syncing Postfix smarthost with the default (first) relay..."
    configure_postfix || true
  fi
  info "Done. The dispatcher picks up relay changes within ~2s (no reload needed)."
}

# ---- relay groups (send to several relays at once, or failover) ------------
_menu_relay_groups() {
  while true; do
    echo; echo "---------------- Relay Groups -----------------"
    python3 "$ALERTRELAYS" group-list
    echo "-----------------------------------------------"
    echo "  a) add / edit group    t) test group    d) delete group    q) back"
    printf 'choose> '; read -r gc
    case "$gc" in
      a|A) _menu_group_set || true;;
      t|T) _menu_group_test || true;;
      d|D) _menu_group_del || true;;
      q|Q|"") break;;
      *) echo "unknown option";;
    esac
  done
  return 0
}

_menu_group_set() {
  local name mode members
  printf 'group name (e.g. ops-all)> '; read -r name
  [ -n "$name" ] || { echo "cancelled"; return 0; }
  case "$name" in *[!A-Za-z0-9_-]*) echo "invalid name: letters/digits/_/- only"; return 0;; esac
  printf 'mode [all=send to every slot at once | failover=stop at first success] (blank=all)> '; read -r mode
  case "$mode" in failover) mode=failover;; *) mode=all;; esac
  _hint "available relays" "$(_relays_csv)"
  echo "    members: comma-separated slots; 'a|b' = failover within a slot; '@name' = nest a group"
  echo "    e.g.  email-primary|email-backup, discord"
  printf 'members> '; read -r members
  [ -n "$members" ] || { echo "cancelled (no members)"; return 0; }
  if python3 "$ALERTRELAYS" group-set --name "$name" --mode "$mode" --members "$members"; then
    info "Saved group @$name."
  else
    warn "Group not saved (see error above)."
  fi
  return 0
}

_menu_group_test() {
  local name addr
  printf 'group to test (name, no @)> '; read -r name
  [ -n "$name" ] || { echo "cancelled"; return 0; }
  printf 'send test to which email address? (apprise/push legs ignore it) [alert-test@local]> '; read -r addr
  [ -n "$addr" ] || addr="alert-test@local"
  info "Testing @$name (fan-out groups hit every relay)..."
  RELAY="@$name" cmd_mailtest "$addr" || warn "group test reported a failure"
  return 0
}

_menu_group_del() {
  local name
  _hint "groups" "$(RELAYS_YAML="$RELAYS_YAML" python3 - <<'PY' 2>/dev/null
import os, yaml
p = os.environ["RELAYS_YAML"]
d = yaml.safe_load(open(p, encoding="utf-8")) if os.path.exists(p) else {}
print(", ".join(((d or {}).get("relays") or {}).get("groups", {}).keys()))
PY
)"
  printf 'group to delete> '; read -r name
  [ -n "$name" ] || { echo "cancelled"; return 0; }
  python3 "$ALERTRELAYS" group-del "$name" || warn "delete failed"
  return 0
}

# ---- interactive alert-rule manager ----------------------------------------
# --- compact option listers, shown inline before multi-choice prompts ---------
_groups_csv() {
  RECIP="$RECIP" python3 - <<'PY' 2>/dev/null
import os, yaml
p = os.environ["RECIP"]
d = yaml.safe_load(open(p, encoding="utf-8")) if os.path.exists(p) else {}
print(", ".join(((d or {}).get("groups") or {}).keys()))
PY
}
_relays_csv() {
  RELAYS_YAML="$RELAYS_YAML" python3 - <<'PY' 2>/dev/null
import os, yaml
p = os.environ["RELAYS_YAML"]
d = yaml.safe_load(open(p, encoding="utf-8")) if os.path.exists(p) else {}
r = (d or {}).get("relays") or {}
order = r.get("order") or []
defs = list((r.get("defs") or {}).keys())
print(", ".join(order + [n for n in defs if n not in order]))
PY
}
_templates_csv() {
  [ -d "$TPLDIR" ] || return 0
  ls "$TPLDIR" 2>/dev/null | sed -E 's/\.(txt|html)$//' | sort -u | paste -sd, - | sed 's/,/, /g'
}
_hint() {  # _hint "label" "csv"
  if [ -n "${2:-}" ]; then echo "    $1: $2"; else echo "    ($1: none defined yet)"; fi
}

_menu_alert_add() {
  local name regex sev rcp relay tpl dig stp esc escg args hostinc hostexc proginc progexc
  printf 'alert name (e.g. DISK_FULL)> '; read -r name
  [ -n "$name" ] || { echo "cancelled"; return 0; }
  case "$name" in *[!A-Za-z0-9_.-]*) echo "invalid name: letters/digits/_/./- only"; return 0;; esac
  printf 'match regex (blank = keep if editing)> '; read -r regex
  printf 'severity [critical/high/medium/low/info] (blank = keep)> '; read -r sev
  _hint "available groups" "$(_groups_csv)"
  printf 'recipient group(s), comma-separated (blank = keep)> '; read -r rcp
  _hint "available relays" "$(_relays_csv)"
  printf 'relay(s), comma-separated; failover order (blank = keep, "default" = use global order)> '; read -r relay
  _hint "available templates" "$(_templates_csv)"
  printf 'template base name (blank = keep)> '; read -r tpl
  printf 'digest only? [y/n, blank = keep]> '; read -r dig
  printf 'stop after this rule fires (only matters in match_mode: all)? [y/n, blank = keep]> '; read -r stp
  printf 'only alert for program (regex on $PROGRAM; blank = keep, "none" = clear)> '; read -r proginc
  printf 'exclude program (regex on $PROGRAM; blank = keep, "none" = clear)> '; read -r progexc
  printf 'only alert when sending host matches (regex; blank = keep, "none" = clear)> '; read -r hostinc
  printf 'exclude sending hosts matching (regex; blank = keep, "none" = clear)> '; read -r hostexc
  printf 'escalate after, e.g. 4h (blank = keep, "none" = clear)> '; read -r esc
  args=(alert-set --name "$name")
  [ -n "$regex" ] && args+=(--regex "$regex")
  [ -n "$sev" ]   && args+=(--severity "$sev")
  [ -n "$rcp" ]   && args+=(--recipients "$rcp")
  if [ -n "$relay" ]; then
    [ "$relay" = "default" ] && args+=(--relay "") || args+=(--relay "$relay")
  fi
  [ -n "$tpl" ] && args+=(--template "$tpl")
  case "$dig" in y|Y) args+=(--digest true);; n|N) args+=(--digest false);; esac
  case "$stp" in y|Y) args+=(--stop true);; n|N) args+=(--stop false);; esac
  if [ -n "$proginc" ]; then [ "$proginc" = none ] && args+=(--program "") || args+=(--program "$proginc"); fi
  if [ -n "$progexc" ]; then [ "$progexc" = none ] && args+=(--program-exclude "") || args+=(--program-exclude "$progexc"); fi
  if [ -n "$hostinc" ]; then [ "$hostinc" = none ] && args+=(--host "") || args+=(--host "$hostinc"); fi
  if [ -n "$hostexc" ]; then [ "$hostexc" = none ] && args+=(--host-exclude "") || args+=(--host-exclude "$hostexc"); fi
  if [ -n "$esc" ]; then
    if [ "$esc" = "none" ]; then args+=(--escalation-after "")
    else args+=(--escalation-after "$esc")
         _hint "available groups" "$(_groups_csv)"
         printf 'escalation group> '; read -r escg
         [ -n "$escg" ] && args+=(--escalation-group "$escg"); fi
  fi
  python3 "$ALERTRULES" "${args[@]}"
}

_arch_show() {  # key default-label
  local v; v="$(python3 "$ALERTRULES" setting "$1" 2>/dev/null)"
  if [ -n "$v" ]; then printf '%s' "$v"; else printf '%s [default]' "$2"; fi
}

_menu_archive() {
  local changed=0 v
  while :; do
    echo
    echo "============== Log Archive + Retention =============="
    printf '  root:          %s\n' "$(_arch_show archive_root /logs)"
    printf '  subpath:       %s\n' "$(_arch_show archive_subpath '$YEAR/$MONTH/$DAY/$HOST/$HOUR-syslog.log')"
    printf '  template:      %s\n' "$(_arch_show archive_template 'slogtime=$ISODATE host=$HOST $MESSAGE\n')"
    printf '  perm / dir:    %s / %s\n' "$(_arch_show archive_perm 0644)" "$(_arch_show archive_dir_perm 0775)"
    printf '  symlinks:      %s\n' "$(_arch_show archive_symlinks true)"
    printf '  gzip > days:   %s     delete > days: %s\n' "$(_arch_show archive_compress_after_days 1)" "$(_arch_show archive_delete_after_days 90)"
    printf '  headerless:    facility=%s priority=%s\n' "$(_arch_show headerless_facility '(none)')" "$(_arch_show headerless_priority '(none)')"
    echo "-----------------------------------------------------"
    echo "  r) root        p) subpath      t) template"
    echo "  m) perms       y) symlinks     c) retention"
    echo "  h) headerless  q) done (apply + regen)"
    printf 'choose> '; read -r k
    case "$k" in
      r) printf 'archive root> '; read -r v; [ -n "$v" ] && { python3 "$ALERTRULES" setting archive_root "$v" && changed=1; };;
      p) printf 'subpath (under root)> '; read -r v; [ -n "$v" ] && { python3 "$ALERTRULES" setting archive_subpath "$v" && changed=1; };;
      t) echo "syslog-ng template; macros like \$ISODATE \$HOST \$MESSAGE. Type 'default' for native format."
         printf 'template> '; read -r v; [ -n "$v" ] && { python3 "$ALERTRULES" setting archive_template "$v" && changed=1; };;
      m) printf 'file perm [e.g. 0644]> '; read -r v; [ -n "$v" ] && { python3 "$ALERTRULES" setting archive_perm "$v" && changed=1; }
         printf 'dir perm  [e.g. 0755]> '; read -r v; [ -n "$v" ] && { python3 "$ALERTRULES" setting archive_dir_perm "$v" && changed=1; };;
      y) printf 'maintain today/yesterday symlinks? [y/n]> '; read -r v
         case "$v" in y|Y) python3 "$ALERTRULES" setting archive_symlinks true && changed=1;;
                      n|N) python3 "$ALERTRULES" setting archive_symlinks false && changed=1;; esac;;
      c) printf 'gzip *.log older than N days> '; read -r v; [ -n "$v" ] && { python3 "$ALERTRULES" setting archive_compress_after_days "$v" && changed=1; }
         printf 'delete *.log.gz older than N days> '; read -r v; [ -n "$v" ] && { python3 "$ALERTRULES" setting archive_delete_after_days "$v" && changed=1; };;
      h) printf 'headerless facility [blank = none, e.g. syslog]> '; read -r v; python3 "$ALERTRULES" setting headerless_facility "$v" && changed=1
         printf 'headerless priority [blank = none, e.g. emerg]> '; read -r v; python3 "$ALERTRULES" setting headerless_priority "$v" && changed=1;;
      q|Q|"") break;;
      *) echo "unknown option";;
    esac
  done
  if [ "$changed" = 1 ]; then
    echo "Applying: regenerating base config + maintenance and reloading..."
    cmd_regen || true
  fi
  _pause
}

_menu_match_mode() {
  local cur mm
  cur="$(python3 "$ALERTRULES" match-mode 2>/dev/null)"
  echo "Current match_mode: ${cur:-first}"
  echo "  first = one rule per line (first match wins, in rule order)"
  echo "  all   = every matching rule fires (add 'stop' to a rule to halt the rest)"
  printf 'set [first/all, blank = keep]> '; read -r mm
  [ -n "$mm" ] && python3 "$ALERTRULES" match-mode "$mm"
}

_menu_reorder_rules() {
  local ord
  echo "Current evaluation order:"
  python3 "$ALERTRULES" alerts | grep -vE '^      regex:' | sed 's/^/  /'
  echo "Enter the new order. Rules you omit keep their relative order at the end."
  printf 'new order (comma-separated alert names)> '; read -r ord
  [ -n "$ord" ] && python3 "$ALERTRULES" order "$ord"
}

_menu_groups() {
  local c n em
  while true; do
    echo; echo "--- Recipient Groups ---"
    python3 "$ALERTRULES" groups
    echo "  a) add/edit group   d) delete group   q) back"
    printf 'choose> '; read -r c
    case "$c" in
      a|A) printf 'group name> '; read -r n; [ -n "$n" ] || continue
           printf 'emails, comma-separated> '; read -r em
           [ -n "$em" ] && { python3 "$ALERTRULES" group-set --name "$n" --emails "$em" || true; };;
      d|D) printf 'group name to delete> '; read -r n
           [ -n "$n" ] && { python3 "$ALERTRULES" group-del "$n" || true; };;
      q|Q|"") break;;
      *) echo "unknown option";;
    esac
  done
}

cmd_rules() {
  need_root
  [ -x "$ALERTRULES" ] || die "Not installed; run 'install' first."
  local c changed=0
  while true; do
    local mm; mm="$(python3 "$ALERTRULES" match-mode 2>/dev/null)"
    echo; echo "========== Alert Rules (match_mode: ${mm:-first}) =========="
    python3 "$ALERTRULES" alerts
    echo "------------------------------------------------"
    echo "  a) add/edit alert   s) show alert details"
    echo "  o) reorder rules    d) delete alert"
    echo "  m) match mode (first/all)   g) recipient groups   q) done"
    printf 'choose> '; read -r c
    case "$c" in
      a|A) _menu_alert_add && changed=1 || changed=1;;
      s|S) printf 'alert name> '; read -r n; [ -n "${n:-}" ] && { python3 "$ALERTRULES" alert-show "$n" || true; };;
      o|O) _menu_reorder_rules && changed=1 || changed=1;;
      m|M) _menu_match_mode && changed=1 || changed=1;;
      d|D) printf 'alert name to delete> '; read -r n
           [ -n "${n:-}" ] && { python3 "$ALERTRULES" alert-del "$n" && changed=1 || true; };;
      g|G) _menu_groups || true;;
      q|Q|"") break;;
      *) echo "unknown option";;
    esac
  done
  if [ "$changed" = "1" ]; then
    info "Applying rule changes (regenerating filter)..."
    cmd_regen || warn "regen failed; review config with: $0 check"
  else
    info "No rule changes."
  fi
}

# ---- status + top-level menu -----------------------------------------------
_yn() { if eval "$1" >/dev/null 2>&1; then echo yes; else echo no; fi; }

cmd_status() {
  echo "syslog-alert-router v$VERSION"
  printf '  dispatcher : %s\n' "$([ -f "$DISPATCH" ] && echo installed || echo MISSING)"
  printf '  sweeper    : %s\n' "$([ -f "$SWEEPER" ] && echo installed || echo MISSING)"
  local libver
  libver="$(python3 -c "import sys;sys.path.insert(0,'$LIBDIR');import alertlib;print(getattr(alertlib,'__version__','old'))" 2>/dev/null || echo 'missing')"
  if [ "$libver" = "$VERSION" ]; then
    printf '  library    : %s (current)\n' "$libver"
  else
    printf '  library    : %s  <-- STALE: run install to deploy %s\n' "$libver" "$VERSION"
  fi
  printf '  syslog-ng  : %s%s\n' "$(_yn 'command -v syslog-ng')" \
    "$(command -v syslog-ng >/dev/null 2>&1 && printf ' (v%s)' "$(syslogng_version)")"
  printf '  base config: %s\n' "$([ -f "$SYSLOGNG_CONF" ] && grep -q 'syslog-alert-router' "$SYSLOGNG_CONF" 2>/dev/null && echo managed || echo 'not managed (run install)')"
  local lu lt ls ll
  lu="$(_settings_get listen_udp)"; lt="$(_settings_get listen_tcp)"
  ls="$(_settings_get listen_tls)"; ll="$(_settings_get listen_local)"
  printf '  listeners  : udp=%s tcp=%s tls=%s local=%s\n' \
    "${lu:-514}" "${lt:-514}" "${ls:-6514}" "${ll:-true}"
  printf '  tls cert   : %s\n' "$([ -s "$TLSDIR/cert.pem" ] && echo present || echo none)"
  printf '  filter     : %s\n' "$([ -f "$FRAGMENT" ] && echo present || echo none)"
  printf '  sweeper cron: %s\n' "$([ -f "$CRON" ] && echo present || echo none)"
  if [ -f "$WEBUI_YAML" ]; then
    local we; we="$(webui_get enabled)"
    case "$we" in 1|true|True|yes|on)
      local wsch; [ "$(webui_get tls)" = "True" ] && wsch=https || wsch=http
      local whost wbind whint; whost="$(_webui_display_host)"; wbind="$(webui_get bind)"
      [ "$whost" != "$wbind" ] && whint=" (bind $wbind)" || whint=""
      printf '  web GUI    : enabled %s://%s:%s%s (auth=%s)\n' \
        "$wsch" "$whost" "$(webui_get port)" "$whint" "$(webui_get auth)";;
      *) printf '  web GUI    : disabled\n';;
    esac
  fi
  printf '  mailer     : %s\n' "$(detect_sendmail && echo 'postfix (/usr/sbin/sendmail)' || echo none)"
  if command -v postconf >/dev/null 2>&1; then
    local ii rh
    ii="$(postconf -h inet_interfaces 2>/dev/null)"
    rh="$(postconf -h relayhost 2>/dev/null)"
    if [ "$ii" = "all" ]; then
      printf '  smtp relay : listening :25 for %s\n' "$(postconf -h mynetworks 2>/dev/null)"
    else
      printf '  smtp relay : disabled (sendmail only)\n'
    fi
    printf '  smarthost  : %s\n' "${rh:-none (set a relay first in the order)}"
    printf '  mail log   : /var/log/mail.log\n'
  fi
  if [ -f "$RELAYS_YAML" ] && [ -x "$ALERTRELAYS" ]; then
    echo "  relays:"
    ALERT_LIB_DIR="$LIBDIR" ALERT_CONFIG_DIR="$CFGDIR" python3 "$ALERTRELAYS" list 2>/dev/null | sed 's/^/    /'
  else
    echo "  relays     : (not installed)"
  fi
}

_pause() { printf '\nPress Enter to continue... '; read -r _ || true; }

_menu_mailtest() {
  local addr name
  printf 'send test email to> '; read -r addr; [ -n "$addr" ] || { echo "cancelled"; return; }
  _hint "available relays" "$(_relays_csv)"
  printf 'via relay name (blank = default failover chain)> '; read -r name
  RELAY="$name" cmd_mailtest "$addr"
}

_menu_dryrun() {
  local msg prog
  printf 'sample log message> '; read -r msg; [ -n "$msg" ] || { echo "cancelled"; return; }
  printf 'program field (blank = test)> '; read -r prog
  cmd_test "$msg" "${prog:-test}"
}

_menu_setup_mta() {
  echo "Configuring Postfix from settings + the default (first) relay..."
  cmd_setup_mta
}

_menu_uninstall() {
  local yn arch pkgs keep args
  echo "Uninstall removes all traces of this tool (code, web GUI, cron, syslog-ng"
  echo "fragment + managed config, Postfix settings, config, secrets, DB, logs)."
  printf 'Proceed with full uninstall? [y/N]> '; read -r yn
  case "$yn" in y|Y) :;; *) echo "cancelled"; return 0;; esac
  args=()
  printf 'Keep your config + secrets (%s) for a future reinstall? [y/N]> ' "$CFGDIR"; read -r keep
  case "$keep" in y|Y) args+=(--keep-config);; esac
  printf 'Also DELETE the received-log archive (all stored syslog)? [y/N]> '; read -r arch
  case "$arch" in y|Y) args+=(--purge-archive);; esac
  printf 'Also remove installed packages (syslog-ng, postfix, python3-apprise)? [y/N]> '; read -r pkgs
  case "$pkgs" in y|Y) args+=(--purge-packages);; esac
  cmd_uninstall "${args[@]}"; _pause
}

# ========================= container mode (all-in-one image) =================
# The SAME script is the app in the container; supervisord runs the daemons and a
# periodic loop replaces cron + the cert systemd timer/path unit.
_webui_enabled() {
  # Use webui_get so this matches exactly how `status` reads webui.enabled (nested
  # under the top-level 'webui:' key, which the old top-level check missed).
  case "$(webui_get enabled 2>/dev/null)" in 1|true|True|yes|on) return 0;; *) return 1;; esac
}

write_supervisord_conf() {
  mkdir -p /etc/supervisor/conf.d /var/log/supervisor
  atomic_write "$SUPERVISORD_CONF" 0644 <<EOF
# Generated by syslog-alert-router.sh -- all-in-one container supervision.
[program:syslog-ng]
command=/usr/sbin/syslog-ng -F --no-caps -f /etc/syslog-ng/syslog-ng.conf
autorestart=true
startretries=10
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0
priority=10

[program:postfix]
command=/bin/sh -c "postfix set-permissions >/dev/null 2>&1; rm -f /var/spool/postfix/pid/master.pid; exec /usr/sbin/postfix start-fg"
autorestart=true
startsecs=3
startretries=10
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0
priority=20

[program:alert-scheduler]
command=$MAIN_SBIN container-cron
autorestart=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0
priority=30
EOF
  if _webui_enabled; then
    cat >> "$SUPERVISORD_CONF" <<EOF

[program:alert-webui]
command=/usr/bin/env python3 $WEBUI
autorestart=true
startretries=10
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0
priority=40
EOF
    info "web GUI enabled -> supervised as alert-webui"
  fi
}

# Re-generate the supervisord config and make supervisord pick up added/removed
# programs (e.g. the web GUI after it's enabled/disabled while the container runs).
_container_supervisor_sync() {
  write_supervisord_conf
  if command -v supervisorctl >/dev/null 2>&1; then
    supervisorctl reread >/dev/null 2>&1 || true
    supervisorctl update >/dev/null 2>&1 || true
  fi
}

# Periodic work inside the container (what cron + the cert timer do on a host).
cmd_container_cron() {
  export ALERT_CONTAINER=1
  info "container scheduler: sweep + cert refresh every ${CONTAINER_INTERVAL}s"
  while :; do
    sleep "$CONTAINER_INTERVAL" || true
    cmd_sweep   >/dev/null 2>&1 || true
    cert_refresh >/dev/null 2>&1 || true
  done
}

# Container entrypoint (PID 1 via tini): initialise on first run, then exec supervisord.
cmd_container() {
  export ALERT_CONTAINER=1
  umask 022
  mkdir -p "$CFGDIR" "$LIBDIR" "$TPLDIR" "$DBDIR" "$LOGDIR" "$ARCHIVE_DIR" 2>/dev/null || true
  # The container root filesystem is EPHEMERAL -- only /etc/alerts, the DB, logs,
  # archive and backups are volumes. So (re)deploy the code and regenerate the
  # ephemeral config (/etc/syslog-ng, /etc/postfix, the embedded Python modules) on
  # EVERY boot, not just the first. cmd_install is idempotent in a container (apt,
  # cron and systemd steps are skipped), and bootstrap_config only seeds missing files.
  info "Deploying appliance (code, config, certificate, mail setup)..."
  cmd_install -y || warn "initialization reported issues (continuing to start services)"
  command -v newaliases >/dev/null 2>&1 && newaliases >/dev/null 2>&1 || true
  postfix set-permissions >/dev/null 2>&1 || true
  write_supervisord_conf
  info "Starting syslog-ng + Postfix + scheduler$(_webui_enabled && echo ' + web GUI') under supervisord"
  exec supervisord -n
}

# ---- host-side Docker manager (standard: docker-ce + compose plugin) --------
# One file: `docker install` builds an all-in-one image whose Dockerfile COPYs THIS
# script in and runs it (the `container` entrypoint) under supervisord on the host
# network, orchestrated by a generated docker-compose.yml. Because the image is built
# from the very file you ran, there is no second artifact to keep in sync.
DOCKER_DIR="${ALERT_BUILD_DIR:-/opt/syslog-alert-router}"
DOCKER_PROJECT="${ALERT_PROJECT:-syslog-alert-router}"
COMPOSE_FILE="$DOCKER_DIR/docker-compose.yml"

_docker_up() { command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; }
_compose() { docker compose -f "$COMPOSE_FILE" -p "$DOCKER_PROJECT" "$@"; }
_docker_need() { [ -f "$COMPOSE_FILE" ] || die "not installed yet -- run: $0 docker install"; }
_docker_running() { [ "$(docker inspect -f '{{.State.Running}}' "$DOCKER_CTR" 2>/dev/null)" = true ]; }

_docker_start_daemon() {
  command -v systemctl >/dev/null 2>&1 && systemctl enable --now docker >/dev/null 2>&1 || true
  command -v service >/dev/null 2>&1 && service docker start >/dev/null 2>&1 || true
  local i=0; while [ "$i" -lt 10 ] && ! docker info >/dev/null 2>&1; do sleep 1; i=$((i + 1)); done
  docker info >/dev/null 2>&1
}

_docker_install_ce() {
  info "Installing Docker Engine (docker-ce) from the official repository..."
  # Remove any conflicting/partial packages first (Docker's own guidance).
  apt-get remove -y docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc >/dev/null 2>&1 || true
  apt-get update
  apt-get install -y ca-certificates curl gnupg lsb-release openssl
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" >/etc/apt/sources.list.d/docker.list
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  info "Docker Engine installed."
}

# Ensure Docker actually WORKS (daemon reachable) -- not merely that a `docker`
# binary is on PATH. Installs docker-ce if needed, starts the daemon, ensures the
# compose plugin, and adds the invoking user to the docker group.
docker_install_engine() {
  if docker info >/dev/null 2>&1; then
    info "Docker present and running: $(docker --version 2>/dev/null | sed 's/Docker version //')"
  else
    need_root
    # A docker binary may exist but the daemon be stopped -- try starting it first.
    if command -v dockerd >/dev/null 2>&1 || command -v docker >/dev/null 2>&1; then
      info "A docker binary is present but not responding; trying to start the daemon..."
      _docker_start_daemon || true
    fi
    # Still not working -> run the real install, then start it.
    if ! docker info >/dev/null 2>&1; then
      _docker_install_ce
      _docker_start_daemon || true
    fi
    docker info >/dev/null 2>&1 || die "Docker was installed but the daemon won't start. Check: systemctl status docker ; journalctl -xeu docker"
    info "Docker ready: $(docker --version 2>/dev/null | sed 's/Docker version //')"
  fi
  # Compose plugin -- may be missing (e.g. Docker came from docker.io).
  if ! docker compose version >/dev/null 2>&1; then
    need_root
    info "Installing the Docker Compose plugin..."
    apt-get update || true
    apt-get install -y docker-compose-plugin >/dev/null 2>&1 \
      || apt-get install -y docker-compose-v2 >/dev/null 2>&1 \
      || die "could not install a 'docker compose' plugin; install one and re-run."
    docker compose version >/dev/null 2>&1 || die "docker compose still not available after install."
    info "Compose plugin installed: $(docker compose version 2>/dev/null | head -1)"
  fi
  # docker group for the invoking user (create the group + add them if not already in it)
  getent group docker >/dev/null 2>&1 || groupadd docker 2>/dev/null || true
  local ru="${SUDO_USER:-}"
  if [ -n "$ru" ] && [ "$ru" != root ] && id "$ru" >/dev/null 2>&1; then
    if id -nG "$ru" 2>/dev/null | tr ' ' '\n' | grep -qx docker; then
      info "$ru is already in the docker group."
    else
      usermod -aG docker "$ru" 2>/dev/null && warn "added $ru to the docker group (log out/in to use docker without sudo)"
    fi
  fi
  docker info >/dev/null 2>&1 || die "Docker daemon still not reachable. Start it with: sudo systemctl start docker  (or 'sudo service docker start'), then re-run."
}

docker_uninstall_engine() {
  need_root
  info "Removing Docker Engine (this was the only container on the host)..."
  command -v systemctl >/dev/null 2>&1 && { systemctl disable --now docker.socket docker containerd >/dev/null 2>&1 || true; }
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get purge -y \
      docker-ce docker-ce-cli docker-buildx-plugin docker-compose-plugin containerd.io \
      docker.io docker-compose-v2 docker-doc podman-docker >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get autoremove -y --purge >/dev/null 2>&1 || true
    rm -f /etc/apt/sources.list.d/docker.list /etc/apt/keyrings/docker.gpg 2>/dev/null || true
  fi
  info "Docker Engine removed. Its data dir /var/lib/docker is left in place; delete it manually if you want it gone."
}

docker_write_context() {
  [ -f "$SELF" ] || die "cannot locate this script on disk to build from ($SELF)"
  mkdir -p "$DOCKER_DIR"
  cp -f "$SELF" "$DOCKER_DIR/syslog-alert-router"; chmod 0755 "$DOCKER_DIR/syslog-alert-router"
  atomic_write "$DOCKER_DIR/Dockerfile" 0644 <<'DOCKERFILE'
FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive ALERT_CONTAINER=1
# Postfix must not prompt; the app configures main.cf at first run. No cron/systemd:
# the in-container scheduler replaces cron and supervisord is the init.
RUN echo "postfix postfix/main_mailer_type select No configuration" | debconf-set-selections \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      syslog-ng-core python3 python3-yaml python3-pip openssl openssh-client sudo \
      postfix supervisor ca-certificates tzdata procps iproute2 \
 && pip3 install --no-cache-dir --break-system-packages apprise || true \
 && apt-get purge -y python3-pip >/dev/null 2>&1 || true \
 && apt-get autoremove -y >/dev/null 2>&1 || true \
 && rm -rf /var/lib/apt/lists/*
COPY syslog-alert-router /usr/local/sbin/syslog-alert-router
RUN chmod 0755 /usr/local/sbin/syslog-alert-router && mkdir -p /var/lib/syslog-ng /var/spool/postfix
ENTRYPOINT ["/usr/local/sbin/syslog-alert-router","container"]
DOCKERFILE

  local tz="Etc/UTC"; [ -f /etc/timezone ] && tz="$(cat /etc/timezone 2>/dev/null || echo Etc/UTC)"
  local archive_line archive_vol=""
  if [ -n "${ALERT_ARCHIVE_HOSTDIR:-}" ]; then
    mkdir -p "$ALERT_ARCHIVE_HOSTDIR"
    archive_line="      - \"$ALERT_ARCHIVE_HOSTDIR:/logs\""
  else
    archive_line="      - \"alertrtr_archive:/logs\""
    archive_vol=$'  alertrtr_archive: {}\n'
  fi
  atomic_write "$COMPOSE_FILE" 0644 <<EOF
# Generated by syslog-alert-router.sh -- do not edit; change via '$0 docker ...'.
name: $DOCKER_PROJECT
services:
  syslog-alert-router:
    build: .
    image: "$DOCKER_IMAGE:$VERSION"
    pull_policy: never            # built locally from this script
    container_name: "$DOCKER_CTR"
    network_mode: host            # 514/udp+tcp, 6514, 25 bind directly; real sender IPs
    restart: unless-stopped
    init: true                    # reaps zombies (docker-init); supervisord supervises
    cap_add: ["NET_BIND_SERVICE"]
    environment:
      ALERT_CONTAINER: "1"
      TZ: "$tz"
    volumes:
      - "alertrtr_etc:/etc/alerts"
      - "alertrtr_db:/var/lib/alerts"
      - "alertrtr_log:/var/log/alerts"
      - "alertrtr_backup:/var/backups/alerts"
$archive_line
    logging:
      driver: json-file
      options: { max-size: "10m", max-file: "5" }
volumes:
  alertrtr_etc: {}
  alertrtr_db: {}
  alertrtr_log: {}
  alertrtr_backup: {}
$archive_vol
EOF
  info "Wrote $DOCKER_DIR/{Dockerfile,syslog-alert-router,docker-compose.yml}"
}

# Wait for the first-run init (code+config+cert) to finish before reporting status.
docker_wait_ready() {
  local i=0
  printf '  waiting for the stack to come up'
  while [ "$i" -lt 60 ]; do
    # Ready = supervisord is up and syslog-ng has reached RUNNING (deploy done, listener bound).
    docker exec "$DOCKER_CTR" supervisorctl status syslog-ng 2>/dev/null | grep -q RUNNING && { echo " ok"; return 0; }
    _docker_running || { echo; warn "container exited during startup -- see: $0 docker logs"; return 1; }
    printf '.'; sleep 2; i=$((i + 1))
  done
  echo; warn "not fully up after 2 min -- check: $0 docker status / $0 docker logs"; return 1
}

# After a build, drop superseded images of our own repo so they don't pile up:
# remove dangling layers, then every $DOCKER_IMAGE:<tag> except the tag we keep
# (the just-built $VERSION) and :latest. Never touches other repos' images.
_docker_prune_images() {
  command -v docker >/dev/null 2>&1 || return 0
  local keep="${1:-$VERSION}" ref id removed=0
  docker image prune -f >/dev/null 2>&1 || true
  while read -r ref id; do
    [ -n "$ref" ] || continue
    case "$ref" in
      "$DOCKER_IMAGE:$keep"|"$DOCKER_IMAGE:latest") continue;;
    esac
    if docker rmi "$ref" >/dev/null 2>&1; then removed=$((removed + 1)); fi
  done < <(docker images --format '{{.Repository}}:{{.Tag}} {{.ID}}' "$DOCKER_IMAGE" 2>/dev/null)
  [ "$removed" -gt 0 ] && info "Pruned $removed superseded $DOCKER_IMAGE image(s)."
  return 0
}

cmd_docker() {
  in_container && die "you're inside the container already; 'docker' is a host-side command."
  local sub="${1:-}"; [ $# -gt 0 ] && shift || true
  case "$sub" in
    install|upgrade|update)
      docker_install_engine
      docker_write_context
      info "Building + starting (docker compose up -d --build; first build needs internet)"
      _compose up -d --build || die "docker compose up failed"
      _docker_prune_images "$VERSION"   # drop images from previous builds
      docker_wait_ready || true
      echo; _docker_running && docker exec "$DOCKER_CTR" syslog-alert-router status 2>/dev/null || true
      cat <<EOF

Next (these open the app's own menus INSIDE the container):
  $0 docker relays | rules | cert | webui
Point your gear at this host: syslog UDP/TCP 514, TLS 6514; mail -> :25.
EOF
      ;;
    start)   _docker_need; _compose start || _compose up -d; info "started";;
    stop)    _docker_need; _compose stop; info "stopped";;
    restart) _docker_need; _compose restart; info "restarted";;
    logs)    _docker_need; _compose logs -f --tail 200;;
    ps)      _docker_need; _compose ps;;
    shell|sh|bash) _docker_need; docker exec -it "$DOCKER_CTR" bash;;
    applogs) _docker_need; _docker_running || die "container not running"; docker exec -it "$DOCKER_CTR" tail -n 200 -f /var/log/alerts/dispatcher.log;;
    status)
      if [ -f "$COMPOSE_FILE" ]; then
        _compose ps 2>/dev/null || true
        if _docker_running; then
          docker exec "$DOCKER_CTR" syslog-alert-router status || true
          echo "  -- supervised processes --"
          docker exec "$DOCKER_CTR" supervisorctl status 2>/dev/null | sed 's/^/  /' || true
          echo "  -- listeners (host network; no PORTS shown in 'docker ps' is normal) --"
          docker exec "$DOCKER_CTR" sh -c "ss -tulnH 2>/dev/null | awk '{print \$5}' | grep -oE '[0-9]+\$' | sort -un | awk '/^(514|6514|25|465|587|8750)\$/{print \"  listening on \"\$1}'" 2>/dev/null || true
        fi
      else info "not installed (run: $0 docker install)"; fi;;
    uninstall)
      _docker_need
      local purge="" keepdocker=""
      for a in "$@"; do case "$a" in --purge) purge=1;; --keep-docker) keepdocker=1;; esac; done
      # down removes the container (+ -v the named volumes); then remove the image so
      # every package baked into it is gone, and the generated build dir.
      if [ -n "$purge" ]; then _compose down -v --rmi all || true
      else _compose down --rmi all || true; fi
      docker rmi -f "$DOCKER_IMAGE:$VERSION" "$DOCKER_IMAGE:latest" >/dev/null 2>&1 || true
      rm -rf "$DOCKER_DIR" 2>/dev/null || true
      if [ -n "$purge" ]; then info "removed container, image, build dir AND data volumes"
      else info "removed container, image and build dir; data volumes kept (use --purge to delete them)"; fi
      # If ours was the ONLY container on the host, uninstall Docker Engine too.
      local others; others=$(docker ps -aq 2>/dev/null | wc -l | tr -d ' ')
      if [ -n "$keepdocker" ]; then
        info "Docker Engine left installed (--keep-docker)."
      elif [ "${others:-0}" = 0 ]; then
        docker_uninstall_engine
      else
        info "Docker Engine left installed -- $others other container(s) present on this host."
      fi;;
    ""|help|-h|--help)
      cat <<EOF
usage: $0 docker {install|upgrade|start|stop|restart|logs|ps|shell|status|uninstall [--purge]}
       $0 docker <app-cmd> [args]   run an app command inside the container (relays, rules, cert, webui, ...)
EOF
      ;;
    *)  # pass any other verb straight through to the app inside the container
      _docker_need; _docker_running || die "container '$DOCKER_CTR' is not running (start it first)."
      docker exec -it "$DOCKER_CTR" syslog-alert-router "$sub" "$@";;
  esac
}

_docker_has_ctr() { command -v docker >/dev/null 2>&1 && docker inspect "$DOCKER_CTR" >/dev/null 2>&1; }

# Full-parity Docker submenu: container lifecycle + EVERY app menu, each run inside
# the container via `docker exec` (and each also reachable on the CLI as
# `$0 docker <cmd>`). Shown as the primary menu when a container exists on the host.
_menu_docker() {
  if in_container; then warn "already inside the container."; return 0; fi
  local B NC; if [ -t 1 ]; then B=$'\033[1m'; NC=$'\033[0m'; else B=""; NC=""; fi
  if ! _docker_has_ctr; then
    printf '  %sDocker%s -- no container yet\n' "$B" "$NC"
    echo "   i) install / build + run      q) back"
    printf '  choose> '; read -r c
    case "$c" in i|I|1) cmd_docker install;; *) :;; esac
    return 0
  fi
  cmd_docker status 2>/dev/null || true
  printf '\n  %sContainer%s\n' "$B" "$NC"
  echo "   i) rebuild/upgrade   s) start   p) stop   e) restart"
  echo "   l) logs (follow)     h) shell   v) status   x) uninstall"
  printf '  %sConfigure (runs inside the container)%s\n' "$B" "$NC"
  echo "   1) Rules + recipients   2) Relays + credentials   3) Certificates   4) Web GUI"
  echo "   5) Mail relay (Postfix) 6) Log archive + retention"
  printf '  %sOperate (inside the container)%s\n' "$B" "$NC"
  echo "   7) Regenerate+reload    8) Validate   9) Test email   t) Dry-run a rule   z) Run sweep now"
  printf '  %sData (inside the container)%s\n' "$B" "$NC"
  echo "   b) Backup   r) Restore   g) App logs (dispatcher)   k) Disk cleanup   0) back"
  printf '  choose> '; read -r c
  case "$c" in
    i|I) cmd_docker upgrade;;        s|S) cmd_docker start;;  p|P) cmd_docker stop;;
    e|E) cmd_docker restart;;        l|L) cmd_docker logs;;   h|H) cmd_docker shell;;
    v|V) cmd_docker status;;         x|X) cmd_docker uninstall;;
    1) cmd_docker menu rules;;       2) cmd_docker menu relays;;
    3) cmd_docker menu cert;;        4) cmd_docker menu webui;;
    5) cmd_docker menu mta;;         6) cmd_docker menu archive;;
    7) cmd_docker regen;;            8) cmd_docker check;;
    9) cmd_docker menu mailtest;;    t|T) cmd_docker menu dryrun;;  z|Z) cmd_docker sweep;;
    b|B) cmd_docker menu backup;;    r|R) cmd_docker menu restore;;
    g|G) cmd_docker applogs;;        k|K) cmd_docker menu cleanup;;
    0|q|Q) return 10;;               # leave this menu (quit when it is the primary menu)
    *) :;;
  esac
  return 0
}

# ---------------------------------------------------------------------------
# Disk-space guard: warn when a data filesystem has <= DISK_WARN_PCT free, with
# cleanup options. Shown in the installer menu and (via the API) the web UI.
# ---------------------------------------------------------------------------
DISK_WARN_PCT="${DISK_WARN_PCT:-10}"

_disk_paths() {   # the data filesystems worth watching (that exist)
  local p
  for p in "$ARCHIVE_DIR" "$DBDIR" "$LOGDIR" "$BACKUP_DIR" "$CFGDIR" /; do
    [ -e "$p" ] && printf '%s\n' "$p"
  done
}

# Fullest watched filesystem as: "USEDPCT AVAIL SIZE MOUNT" (human sizes).
_disk_worst() {
  { local p
    while read -r p; do
      df -P -h -- "$p" 2>/dev/null | awk 'NR==2{u=$5; gsub("%","",u); print u, $4, $2, $6}'
    done < <(_disk_paths)
  } | sort -k1,1 -rn | head -n1
}

# Return 0 (true) when any watched filesystem is at/below the free-space floor.
disk_low() {
  local line used; line="$(_disk_worst)"; [ -n "$line" ] || return 1
  used="${line%% *}"; case "$used" in ''|*[!0-9]*) return 1;; esac
  [ "$((100 - used))" -le "$DISK_WARN_PCT" ]
}

disk_banner() {   # red one-liner at the top of the menu when space is low
  disk_low || return 0
  local line used rest avail size mnt free
  line="$(_disk_worst)"; used="${line%% *}"; rest="${line#* }"
  avail="${rest%% *}"; rest="${rest#* }"; size="${rest%% *}"; mnt="${rest#* }"
  free=$((100 - used))
  [ -t 1 ] && printf '\033[1;31m'
  printf '  !! LOW DISK: %s%% free (%s of %s) on %s -- use Maintenance > s) Disk cleanup' \
    "$free" "$avail" "$size" "$mnt"
  [ -t 1 ] && printf '\033[0m'
  printf '\n'
}

_disk_report() {   # per-filesystem usage table for the cleanup screen
  local p seen=""
  while read -r p; do
    local dev; dev="$(df -P -- "$p" 2>/dev/null | awk 'NR==2{print $1}')"
    case " $seen " in *" $dev "*) continue;; esac; seen="$seen $dev"
    df -P -h -- "$p" 2>/dev/null | awk -v P="$p" \
      'NR==2{printf "  %-20s %4s used  %5s free of %-5s (%s)\n", P, $5, $4, $2, $6}'
  done < <(_disk_paths)
}

_cleanup_archive() {
  local root days n a
  root="$(_settings_get archive_root 2>/dev/null)"; root="${root:-$ARCHIVE_DIR}"; root="${root%/}"
  [ -d "$root" ] || { echo "no archive directory ($root)"; return 0; }
  printf 'delete archived logs older than how many days? [30]> '; read -r days
  [ -n "$days" ] || days=30
  case "$days" in *[!0-9]*) echo "not a number -- cancelled"; return 0;; esac
  n="$(find "$root" -type f -mtime +"$days" 2>/dev/null | wc -l | tr -d ' ')"
  echo "$n file(s) older than $days day(s) under $root"
  [ "${n:-0}" -gt 0 ] || return 0
  printf 'delete them? [y/N]> '; read -r a
  case "$a" in
    y|Y) find "$root" -type f -mtime +"$days" -delete 2>/dev/null || true
         find "$root" -mindepth 1 -type d -empty -delete 2>/dev/null || true
         echo "done";;
    *) echo "skipped";;
  esac
}

_cleanup_backups() {
  local keep old a
  [ -d "$BACKUP_DIR" ] || { echo "no backup directory ($BACKUP_DIR)"; return 0; }
  printf 'keep how many newest config backups? [5]> '; read -r keep
  [ -n "$keep" ] || keep=5
  case "$keep" in *[!0-9]*) echo "not a number -- cancelled"; return 0;; esac
  old="$(ls -1t "$BACKUP_DIR"/alerts-config-*.tar.gz 2>/dev/null | tail -n +"$((keep + 1))")"
  [ -n "$old" ] || { echo "nothing to remove (<= $keep backups present)"; return 0; }
  echo "would remove:"; echo "$old" | sed 's/^/    /'
  printf 'delete the above? [y/N]> '; read -r a
  case "$a" in y|Y) printf '%s\n' "$old" | xargs -r rm -f; echo "done";; *) echo "skipped";; esac
}

_cleanup_vacuum() {
  local db="$DBDIR/alerts.db"
  [ -f "$db" ] || { echo "no database at $db"; return 0; }
  echo "vacuuming $db ..."
  python3 - "$db" <<'PY' || echo "vacuum failed"
import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute("VACUUM"); c.close(); print("ok")
PY
}

_menu_cleanup() {
  while true; do
    echo; echo "---------------- Disk Cleanup -----------------"
    _disk_report
    echo "-----------------------------------------------"
    echo "  1) Prune old archived logs      2) Trim old config backups"
    echo "  3) Vacuum the alert database    4) Prune old Docker images"
    echo "  q) back"
    printf 'choose> '; read -r cc
    case "$cc" in
      1) _cleanup_archive || true;;
      2) _cleanup_backups || true;;
      3) _cleanup_vacuum || true;;
      4) if command -v docker >/dev/null 2>&1; then _docker_prune_images || true
         else echo "docker not installed on this host"; fi;;
      q|Q|"") break;;
      *) echo "unknown option";;
    esac
  done
  return 0
}

cmd_menu() {
  # Direct submenu open -- every menu is reachable from the CLI (and thus via
  # `docker exec ... syslog-alert-router menu <section>` from the host).
  case "${1:-}" in
    rules)            cmd_rules; return 0;;
    relays)           cmd_relays; return 0;;
    cert|certs)       _menu_cert; return 0;;
    webui)            _menu_webui; return 0;;
    mta|setup-mta)    _menu_setup_mta; return 0;;
    archive)          _menu_archive; return 0;;
    backup)           _menu_backup; return 0;;
    restore)          _menu_restore; return 0;;
    cleanup)          _menu_cleanup; return 0;;
    dryrun)           _menu_dryrun; return 0;;
    mailtest)         _menu_mailtest; return 0;;
    docker)           _menu_docker; return 0;;
    uninstall)        _menu_uninstall; return 0;;
    "")               : ;;   # fall through to the interactive main menu
    *)                echo "unknown menu section: $1"; return 1;;
  esac

  local B NC c
  if [ -t 1 ]; then B=$'\033[1m'; NC=$'\033[0m'; else B=""; NC=""; fi
  while true; do
    echo
    printf '%s==== syslog-alert-router v%s ====%s\n' "$B" "$VERSION" "$NC"
    cmd_status
    disk_banner
    if ! in_container && _docker_has_ctr; then
      # Containerized: Docker is primary; bare-metal install actions don't apply.
      printf '\n  %sThis host runs the appliance in Docker -- managing the container.%s\n' "$B" "$NC"
      local rc=0; ( _menu_docker ) || rc=$?   # subshell contains any die from an action
      [ "$rc" = 10 ] && { echo "Bye."; break; }
      continue
    fi
    printf '\n  %sSetup%s\n' "$B" "$NC"
    printf '   1) Install / update everything   2) Alert rules + recipients   3) Relays + credentials\n'
    printf '   8) Mail relay (Postfix)          9) Log archive + retention\n'
    printf '   c) Certificates (TLS)            w) Web GUI (configure/enable)\n'
    printf '  %sOperate%s\n' "$B" "$NC"
    printf '   7) Regenerate config + reload    6) Validate configuration\n'
    printf '   4) Send a test email             5) Dry-run a rule (sample line)   t) Run sweep now\n'
    printf '  %sDocker%s\n' "$B" "$NC"
    printf '   d) Run in Docker (build + manage an all-in-one container)\n'
    printf '  %sMaintenance%s\n' "$B" "$NC"
    printf '   b) Back up config   r) Restore config   s) Disk cleanup   u) Uninstall...   0) Quit\n\n'
    printf '  Choice: '; read -r c || break
    case "$c" in
      0|q|Q|"") echo "Bye."; break;;
      # Each action runs in a subshell so a validation error (e.g. a blank at a
      # prompt calling die) can never abort the menu or the script.
      *) ( _menu_dispatch "$c" ) || true;;
    esac
  done
}

_menu_dispatch() {
  case "$1" in
    1) cmd_install || true; _pause;;
    2) cmd_rules || true;;
    3) cmd_relays || true;;
    4) _menu_mailtest || true; _pause;;
    5) _menu_dryrun || true; _pause;;
    6) cmd_check || true; _pause;;
    7) cmd_regen || true; _pause;;
    8) _menu_setup_mta || true; _pause;;
    9) _menu_archive || true;;
    10|t|T) cmd_sweep || true; _pause;;
    b|B) _menu_backup || true; _pause;;
    r|R) _menu_restore || true; _pause;;
    s|S) _menu_cleanup || true;;
    d|D) _menu_docker || true; _pause;;
    c|C) _menu_cert || true; _pause;;
    w|W) cmd_webui config || true; _pause;;
    u|U) _menu_uninstall || true;;
    *) echo "unknown option: $1"; sleep 1;;
  esac
}

cmd_regen() {
  preflight
  [ -e "$ALERTS" ] || die "No $ALERTS (run 'install' first)."
  python3 "$DISPATCH" --check || die "Config invalid; not regenerating."
  ensure_tls_cert || true
  write_base_syslogng
  write_logmaint
  generate_fragment
  if reload_syslogng; then
    info "Base config + filter regenerated and syslog-ng reloaded."
  else
    err "Config was regenerated and validated, but syslog-ng did NOT reload."
    err "Check: systemctl status syslog-ng ; journalctl -xeu syslog-ng"
    return 1
  fi
}

# =============================================================================
# config backup / restore  (config, templates, secrets, TLS -- NOT logs/DB)
# =============================================================================
# Create a tarball of the /etc/alerts tree. Echoes the path on stdout.
make_backup() {
  need_root
  local etc parent base ts out
  etc="$(dirname "$CFGDIR")"                 # /etc/alerts
  parent="$(dirname "$etc")"; base="$(basename "$etc")"
  [ -d "$etc" ] || die "no config directory at $etc (run install first)"
  ts="$(date +%Y%m%d-%H%M%S)"
  out="${1:-$BACKUP_DIR/alerts-config-$ts.tar.gz}"
  mkdir -p "$(dirname "$out")"
  chmod 0700 "$BACKUP_DIR" 2>/dev/null || true
  # Exclude any backups dir that happens to live under /etc/alerts.
  tar czf "$out" -C "$parent" --exclude="$base/backups" "$base" 2>/dev/null \
    || die "backup failed writing $out"
  chmod 0600 "$out"
  printf '%s\n' "$out"
}

# openssl AES-256 (PBKDF2). Password passed via env, never on the command line.
_encrypt_file() {  # $1 plaintext  $2 out.enc  $3 password
  command -v openssl >/dev/null 2>&1 || die "openssl required for password-protected backups"
  BKPW="$3" openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt \
    -pass env:BKPW -in "$1" -out "$2" 2>/dev/null || die "encryption failed"
}
_decrypt_file() {  # $1 enc  $2 out  $3 password
  command -v openssl >/dev/null 2>&1 || die "openssl required to decrypt backups"
  BKPW="$3" openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 \
    -pass env:BKPW -in "$1" -out "$2" 2>/dev/null \
    || die "decryption failed (wrong password or corrupt file)"
}

cmd_backup() {
  local out="" pw="" getpw=""
  while [ $# -gt 0 ]; do case "$1" in
    --password)       getpw=prompt;;
    --password-stdin) getpw=stdin;;
    -*) warn "unknown backup option: $1";;
    *)  [ -z "$out" ] && out="$1" || warn "extra arg ignored: $1";;
  esac; shift; done
  case "$getpw" in
    prompt) printf 'Backup password (hidden): '; stty -echo 2>/dev/null; read -r pw; stty echo 2>/dev/null; echo;;
    stdin)  IFS= read -r pw;;
  esac
  local plain; plain="$(make_backup "$out")" || return 1
  if [ -n "$pw" ]; then
    local enc="$plain.enc"
    _encrypt_file "$plain" "$enc" "$pw" || { rm -f "$plain"; return 1; }
    shred -u "$plain" 2>/dev/null || rm -f "$plain"
    chmod 0600 "$enc"
    info "Encrypted config backup written: $enc"
    warn "AES-256 password-protected. Store the password safely — without it the backup is unrecoverable."
  else
    info "Config backup written: $plain"
    echo "Contents:"; tar tzf "$plain" 2>/dev/null | sed 's/^/  /' | head -40
    local n; n="$(tar tzf "$plain" 2>/dev/null | wc -l)"
    [ "$n" -gt 40 ] && echo "  ... ($n entries total)"
    warn "Contains secrets (relay passwords, TLS key, web GUI hash). Mode 0600. Use --password to encrypt."
  fi
}

cmd_restore() {
  need_root
  local src="" assume_yes=0 pw="" getpw=""
  while [ $# -gt 0 ]; do case "$1" in
    -y|--yes)         assume_yes=1;;
    --password)       getpw=prompt;;
    --password-stdin) getpw=stdin;;
    -*) warn "unknown restore option: $1";;
    *)  [ -z "$src" ] && src="$1";;
  esac; shift; done
  [ -n "$src" ] || die "Usage: $0 restore <backup.tar.gz[.enc]> [-y] [--password]"
  [ -f "$src" ] || die "backup not found: $src"
  local etc parent base ts work="$src" dec=""
  etc="$(dirname "$CFGDIR")"; parent="$(dirname "$etc")"; base="$(basename "$etc")"
  # Decrypt first if this is an encrypted backup.
  case "$src" in
    *.enc)
      case "$getpw" in
        stdin)  IFS= read -r pw;;
        *)      printf 'Backup password (hidden): '; stty -echo 2>/dev/null; read -r pw; stty echo 2>/dev/null; echo;;
      esac
      [ -n "$pw" ] || die "password required for encrypted backup"
      dec="$(mktemp --suffix=.tar.gz)"
      _decrypt_file "$src" "$dec" "$pw" || { rm -f "$dec"; return 1; }
      work="$dec";;
  esac
  # Sanity: must contain the config at the expected path.
  if ! tar tzf "$work" 2>/dev/null | grep -qx "$base/config/alerts.yaml"; then
    [ -n "$dec" ] && rm -f "$dec"
    die "does not look like a config backup (missing $base/config/alerts.yaml)"
  fi
  if [ "$assume_yes" != 1 ]; then
    printf 'Restore config from %s, replacing %s? [y/N]> ' "$src" "$etc"; read -r yn
    case "$yn" in y|Y) :;; *) echo "cancelled"; [ -n "$dec" ] && rm -f "$dec"; return 0;; esac
  fi
  # Snapshot current config first (best effort).
  local snap; snap="$(make_backup "$BACKUP_DIR/pre-restore-$(date +%Y%m%d-%H%M%S).tar.gz" 2>/dev/null || true)"
  [ -n "$snap" ] && info "Saved current config to $snap"
  # Extract to a temp dir, drop the decrypted copy, then atomically swap with rollback.
  ts="$(date +%Y%m%d-%H%M%S)"
  local tmp; tmp="$(mktemp -d)"
  if ! tar xzf "$work" -C "$tmp" 2>/dev/null; then rm -rf "$tmp"; [ -n "$dec" ] && rm -f "$dec"; die "extract failed"; fi
  [ -n "$dec" ] && { shred -u "$dec" 2>/dev/null || rm -f "$dec"; }
  [ -f "$tmp/$base/config/alerts.yaml" ] || { rm -rf "$tmp"; die "backup missing config after extract"; }
  if [ -e "$etc" ]; then mv "$etc" "$etc.old.$ts" || { rm -rf "$tmp"; die "could not move current config aside"; }; fi
  if mv "$tmp/$base" "$etc"; then
    rm -rf "$etc.old.$ts" "$tmp"
  else
    [ -e "$etc.old.$ts" ] && mv "$etc.old.$ts" "$etc"
    rm -rf "$tmp"; die "restore swap failed; original config kept"
  fi
  chmod 0700 "$SECRETS" 2>/dev/null || true
  chmod 0600 "$SECRETS"/* 2>/dev/null || true
  chmod 0600 "$TLSDIR/key.pem" 2>/dev/null || true
  info "Config restored from $src. Regenerating + reloading..."
  cmd_regen || warn "regen/reload reported a problem; check the config."
  webui_apply 2>/dev/null || true
  info "Restore complete."
}

_menu_backup() {
  local p
  printf 'Password-protect this backup? [y/N]> '; read -r p
  case "$p" in y|Y) cmd_backup --password;; *) cmd_backup;; esac
}

_menu_restore() {
  need_root
  echo "Backups in $BACKUP_DIR:"
  ls -1t "$BACKUP_DIR"/*.tar.gz 2>/dev/null | sed 's/^/  /' || true
  ls -1 "$BACKUP_DIR"/*.tar.gz >/dev/null 2>&1 || echo "  (none yet)"
  printf 'backup file to restore (full path; blank = cancel)> '; read -r f
  [ -n "$f" ] && cmd_restore "$f"
}

cmd_test() {
  local msg="${1:-}"; local prog="${2:-test}"
  [ -n "$msg" ] || die "Usage: $0 test \"<log message>\" [program]"
  python3 "$DISPATCH" --test "$msg" --program "$prog"
}

cmd_check() { python3 "$DISPATCH" --check; }
cmd_sweep() { need_root; python3 "$SWEEPER"; info "Sweep complete (see $LOGDIR/sweeper.log)."; }

# Refuse rm -rf on obviously dangerous roots (/, system dirs, empty). A second
# arg "shallow-ok" permits a single-component path (e.g. an archive at /logs),
# used only for the explicitly-confirmed archive purge; the hard list still wins.
_safe_rmtree() {
  local p; p="$(readlink -f -- "$1" 2>/dev/null || echo "$1")"
  case "$p" in
    ""|"/"|"/etc"|"/var"|"/usr"|"/home"|"/root"|"/boot"|"/bin"|"/sbin"|"/lib"|"/lib64"|"/opt"|"/tmp"|"/dev"|"/proc"|"/sys"|"/run"|"/var/log"|"/var/lib"|"/usr/local"|"/usr/local/bin"|"/usr/local/lib"|"/usr/local/sbin")
      warn "Refusing to delete unsafe path: $p"; return 1;;
  esac
  if [ "${2:-}" != "shallow-ok" ]; then
    local depth; depth="$(printf '%s' "$p" | awk -F/ '{print NF-1}')"
    [ "${depth:-0}" -ge 2 ] 2>/dev/null || { warn "Refusing shallow path: $p"; return 1; }
  fi
  rm -rf -- "$p"
}

# Revert the Postfix parameters this tool set, back to Postfix defaults.
postfix_revert() {
  command -v postconf >/dev/null 2>&1 || return 0
  info "Reverting Postfix parameters this tool set..."
  local keys="relayhost smtp_sasl_auth_enable smtp_sasl_password_maps smtp_sasl_security_options \
smtp_tls_security_level smtp_tls_wrappermode smtp_tls_CAfile smtpd_relay_restrictions \
smtpd_recipient_restrictions smtpd_client_restrictions mynetworks inet_interfaces myhostname \
myorigin mydestination inet_protocols message_size_limit"
  postconf -X $keys >/dev/null 2>&1 || true
  rm -f -- /etc/postfix/sasl_passwd /etc/postfix/sasl_passwd.db /etc/postfix/sasl_passwd.lmdb
  command -v systemctl >/dev/null 2>&1 && systemctl reload postfix >/dev/null 2>&1 || true
}

# Remove *.bak.TIMESTAMP files this tool created next to managed files.
_rm_backups() {
  local f
  for f in "$SYSLOGNG_CONF" "$FRAGMENT" "$ALERTLIB" "$DISPATCH" "$SWEEPER" "$ALERTRELAYS" \
           "$ALERTRULES" "$WEBUI" "$MAIN_SBIN" "$LOGMAINT"; do
    rm -f -- "$f".bak.* 2>/dev/null || true
  done
}

cmd_uninstall() {
  need_root
  local keep_config=0 purge_archive=0 purge_packages=0 assume_yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --keep-config)    keep_config=1;;
      --purge-archive)  purge_archive=1;;
      --purge-packages) purge_packages=1;;
      --all)            purge_archive=1; purge_packages=1;;
      -y|--yes)         assume_yes=1;;
      *) warn "unknown uninstall option: $1";;
    esac; shift
  done

  local aroot; aroot="$(_settings_get archive_root 2>/dev/null)"; aroot="${aroot:-$ARCHIVE_DIR}"

  echo "This will remove syslog-alert-router from this box:"
  echo "  - code, web GUI service, cron jobs, syslog-ng fragment + managed config"
  echo "  - Postfix settings this tool applied (reverted to defaults)"
  [ "$keep_config" = 1 ] && echo "  - KEEPING config/secrets ($CFGDIR)" \
                         || echo "  - config, secrets, templates, TLS ($CFGDIR), state ($DBDIR), logs ($LOGDIR)"
  [ "$purge_archive" = 1 ] && echo "  - *** DELETING the received-log archive at $aroot (IRREVERSIBLE) ***" \
                           || echo "  - keeping the received-log archive at $aroot"
  [ "$purge_packages" = 1 ] && echo "  - *** purging packages (syslog-ng, postfix, python3-apprise, ...) ***" \
                            || echo "  - keeping installed OS packages (syslog-ng, postfix, ...)"
  if [ "$assume_yes" != 1 ]; then
    printf 'Proceed? [y/N]> '; read -r yn; case "$yn" in y|Y) :;; *) echo "cancelled"; return 0;; esac
    if [ "$purge_archive" = 1 ]; then
      printf 'Really DELETE all received logs under %s? type the word DELETE> ' "$aroot"; read -r c
      [ "$c" = DELETE ] || { echo "archive deletion not confirmed; keeping it."; purge_archive=0; }
    fi
  fi

  # 1) services
  if command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now alert-webui >/dev/null 2>&1 || true
  fi

  # 2) code, GUI unit, cron, fragment, logmaint, sbin
  rm -f -- "$FRAGMENT" "$CRON" "$DISPATCH" "$SWEEPER" "$ALERTRELAYS" "$ALERTRULES" "$ALERTLIB" \
    "$WEBUI" "$WEBUI_UNIT" "$MAIN_SBIN" "$LOGMAINT" "$LOGMAINT_CRON" \
    ;
  rmdir --ignore-fail-on-non-empty "$LIBDIR" 2>/dev/null || true
  command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload >/dev/null 2>&1 || true

  # 3) syslog-ng: restore the OLDEST backup that is NOT one of our managed configs
  #    (that's the genuine pre-install original). Every install backs up the live
  #    config first, so newer backups are our own managed copies -- never restore
  #    those. If no pristine original exists, remove our managed config entirely.
  local restored=0 b orig=""
  for b in $(ls -1tr "${SYSLOGNG_CONF}".bak.* 2>/dev/null); do
    if ! grep -q 'Managed by syslog-alert-router' "$b" 2>/dev/null; then orig="$b"; break; fi
  done
  if [ -n "$orig" ]; then
    cp -a -- "$orig" "$SYSLOGNG_CONF"; restored=1
    info "Restored original $SYSLOGNG_CONF from $orig"
  else
    rm -f -- "$SYSLOGNG_CONF"
    warn "No pristine pre-install $SYSLOGNG_CONF backup found; removed our managed copy."
  fi
  if command -v systemctl >/dev/null 2>&1 && [ "$purge_packages" != 1 ]; then
    if [ "$restored" = 1 ]; then systemctl restart syslog-ng >/dev/null 2>&1 \
        || warn "syslog-ng restart failed; check: journalctl -xeu syslog-ng"
    else systemctl stop syslog-ng >/dev/null 2>&1 || true; fi
  fi

  # 4) Postfix revert
  postfix_revert

  # 5) config / state / logs
  rm -f -- "$MAILLOG"
  if [ "$keep_config" = 1 ]; then
    info "Keeping $CFGDIR (config + secrets) as requested."
  else
    _safe_rmtree "$CFGDIR" || true          # alerts.yaml/recipients/relays/webui + templates under here
    _safe_rmtree "$SECRETS" || true
    _safe_rmtree "$TPLDIR"  || true
    _safe_rmtree "$TLSDIR"  || true
    # parent /etc/alerts if now empty
    rmdir --ignore-fail-on-non-empty /etc/alerts 2>/dev/null || true
  fi
  _safe_rmtree "$DBDIR" || true
  _safe_rmtree "$LOGDIR" || true

  # 6) our backup files
  _rm_backups

  # 7) optional: received-log archive
  if [ "$purge_archive" = 1 ]; then
    info "Deleting received-log archive at $aroot ..."
    _safe_rmtree "$aroot" shallow-ok && info "Archive deleted." || warn "Archive not deleted (guard)."
  fi

  # 8) optional: packages. Purge each INDIVIDUALLY and only if actually installed,
  #    so one unknown/absent name can't abort the whole removal (the old bug).
  if [ "$purge_packages" = 1 ]; then
    command -v systemctl >/dev/null 2>&1 && systemctl stop syslog-ng postfix >/dev/null 2>&1 || true
    if command -v apt-get >/dev/null 2>&1; then
      local p
      for p in syslog-ng syslog-ng-core postfix python3-apprise; do
        if dpkg -l "$p" 2>/dev/null | grep -q '^ii'; then
          if DEBIAN_FRONTEND=noninteractive apt-get purge -y "$p" >/dev/null 2>&1; then
            info "purged $p"
          else
            warn "apt purge failed for $p"
          fi
        fi
      done
      DEBIAN_FRONTEND=noninteractive apt-get autoremove -y >/dev/null 2>&1 || true
    else
      warn "No apt-get; remove packages manually."
    fi
    # Apprise is often pip-installed (apt may lack it) -- remove that copy too.
    if python3 -c 'import apprise' >/dev/null 2>&1; then
      python3 -m pip uninstall -y apprise >/dev/null 2>&1 \
        && info "pip-uninstalled apprise" \
        || warn "apprise still importable; remove with: pip uninstall apprise"
    fi
    # Report anything still present so the result is honest.
    for p in syslog-ng-core postfix; do
      dpkg -l "$p" 2>/dev/null | grep -q '^ii' && warn "$p is STILL installed (purge did not complete)"
    done
  fi

  echo
  info "Uninstall complete."
  [ "$keep_config" = 1 ] && echo "  kept: $CFGDIR (config/secrets)"
  [ "$purge_archive" != 1 ] && echo "  kept: received-log archive at $aroot  (remove with: rm -rf $aroot)"
  [ "$purge_packages" != 1 ] && echo "  kept: OS packages  (remove with: apt-get purge syslog-ng-core postfix python3-apprise)"
  [ -d "$BACKUP_DIR" ] && ls -1 "$BACKUP_DIR"/*.tar.gz >/dev/null 2>&1 && \
    echo "  kept: config backups at $BACKUP_DIR  (remove with: rm -rf $BACKUP_DIR)"
  if [ "$purge_packages" = 1 ]; then
    echo "  syslog-ng/postfix: package removal attempted (see any warnings above)"
  elif [ "$restored" = 1 ]; then
    echo "  syslog-ng: restored your pre-install config"
  else
    echo "  syslog-ng: stopped (our managed config removed)"
  fi
}

usage() {
  cat <<EOF
syslog-alert-router.sh v$VERSION  (dedicated log/alert appliance)

Run with no arguments for an interactive menu. Root-requiring actions elevate
via sudo automatically; prerequisites (syslog-ng-core, python3, python3-yaml,
cron, openssl, ca-certificates, postfix) are installed on first install.

This script OWNS syslog-ng and Postfix on this box. syslog-ng listens on UDP/TCP
514, TLS 6514, and local; Postfix listens on SMTP 25 and relays mail from RFC
1918 clients out through the default relay (the first SMTP relay in relays.yaml).

  (no args) | menu          Interactive menu (default)
  status                    Show install / listener / mailer / relay status
  install                   Install everything; own syslog-ng + Postfix
  rules                     Submenu: add/edit alert rules + recipient groups
  relays                    Submenu: add/edit/test SMTP relays + secured creds
                            (first relay in the order = default + Postfix smarthost)
  mailtest [--relay NAME] ADDR    Send a test email (optionally via one relay)
  setup-mta                 (Re)configure Postfix from settings + the default relay
  regen                     Rebuild base config + filter from alerts.yaml; reload
  test "<msg>" [program]    Dry-run classification + rendered email (no send)
  check                     Validate the YAML config
  sweep                     Run the escalation/digest/prune sweep once now
  webui {enable|disable|password|config|status}   Manage the web GUI service
  backup [outfile] [--password]   Back up config/templates/secrets/TLS to a tarball
                            (default under $BACKUP_DIR); --password = AES-256 encrypt
  restore <file> [-y] [--password]   Restore config from a backup (.tar.gz or
                            encrypted .tar.gz.enc); regenerates afterwards
  cert {status|mode|self-signed|import|fetch|fetch-key|push-setup|refresh|acme}
                            Manage the TLS cert for the 6514 listener AND web GUI.
                            A persisted CERT_MODE drives it (self-signed by default):
                              status                           mode + subject/SAN/expiry/key-match
                              mode selfsigned|custom|fetch|push [opts]   switch mode
                              self-signed [--cn CN] [--san a,b] [--days N]
                              import --cert F --key F [--chain F]         your own files (custom)
                              fetch                            pull now from CERT_FETCH_SOURCE
                              fetch-key                        make/show the ed25519 fetch key
                              push-setup [PUBKEY|-]            create the restricted push user
                              refresh                          reconcile + reload (timer/path unit)
                              acme --domain D --dns PROVIDER [--acme-sh PATH]
                                                               issue/renew via acme.sh DNS-01
                            PUSH (wire-compatible with docker-dashboard): a manager runs
                              cat fullchain.pem privkey.pem | ssh -i KEY ddcertpush@host
  uninstall [opts]          Remove all traces: code, GUI service, cron, syslog-ng
                            fragment + managed config, Postfix settings, config,
                            secrets, DB, logs. Options:
                              --keep-config     keep $CFGDIR (config + secrets)
                              --purge-archive   also delete the received-log archive
                              --purge-packages  also apt purge syslog-ng/postfix/apprise
                              --all             archive + packages too
                              -y, --yes         don't prompt (scripted)
  version | help

Listeners + relay posture are set under settings: in $ALERTS
  (listen_udp/tcp/tls, listen_local, smtp_relay_enable, relay_networks).
Credentials live in $SECRETS/<name>.pw (0600); YAML holds only references.
EOF
}

main() {
  local cmd="${1:-menu}"; shift || true
  auto_sudo "$cmd"
  local positional=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --install-deps) INSTALL_DEPS=1;;
      --relay)        RELAY="${2:-}"; shift;;
      --relay=*)      RELAY="${1#*=}";;
      *)              positional+=("$1");;
    esac
    shift
  done
  set -- ${positional[@]+"${positional[@]}"}
  case "$cmd" in
    menu)                  cmd_menu "$@";;
    status)                cmd_status "$@";;
    rules|alerts)          cmd_rules "$@";;
    install)               cmd_install "$@";;
    relays)                cmd_relays "$@";;
    mailtest)              cmd_mailtest "$@";;
    setup-mta)             cmd_setup_mta "$@";;
    regen|regen-filter)    cmd_regen "$@";;
    test)                  cmd_test "$@";;
    check)                 cmd_check "$@";;
    sweep)                 cmd_sweep "$@";;
    webui)                 cmd_webui "$@";;
    backup)                cmd_backup "$@";;
    restore)               cmd_restore "$@";;
    cert|certs|tls)        cmd_cert "$@";;
    docker)                cmd_docker "$@";;      # host-side: build/run the all-in-one container
    container)             cmd_container;;        # image entrypoint (PID 1)
    container-cron)        cmd_container_cron;;   # in-container scheduler loop
    --cert-receive)        cert_receive;;   # forced-command entry for pushed certs
    ensure-apprise)        need_root; ensure_apprise && info "Apprise is installed." || die "Apprise install failed; try: apt install python3-apprise";;
    uninstall)             cmd_uninstall "$@";;
    version|--version)     echo "$VERSION";;
    help|-h|--help)        usage;;
    *) usage; die "Unknown command: $cmd";;
  esac
}

main "$@"
