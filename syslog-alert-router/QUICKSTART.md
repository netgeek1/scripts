# syslog-alert-router — Quickstart (dedicated appliance)

For a clean Ubuntu 24.04 box that will do nothing but receive syslog and send
alerts (email **and** push/webhook). The script owns syslog-ng and Postfix on
this host.

## 1. Install

**Bare metal** (a dedicated Ubuntu 24.04 box):

```bash
chmod +x syslog-alert-router.sh
sudo ./syslog-alert-router.sh install
```

**Docker** (all-in-one container, host networking — the same script is its own installer):

```bash
chmod +x syslog-alert-router.sh
sudo ./syslog-alert-router.sh docker install        # builds the image + starts the container
sudo ./syslog-alert-router.sh docker relays         # relays/rules/cert/webui run inside the container
sudo ./syslog-alert-router.sh docker logs           # follow; 'status', 'upgrade', 'uninstall [--purge]' too
```

One file: the image is built from the very script you ran (`COPY` of itself), so the
container runs the identical app — nothing to keep in sync. Data persists in volumes
for `/etc/alerts`, `/var/lib/alerts`, `/var/log/alerts`, `/logs` and
`/var/backups/alerts`. The rest of this guide applies inside the container too — prefix
commands with `./syslog-alert-router.sh docker …` (or use `docker shell`). The first
build needs internet.

The bare-metal installer installs prerequisites (syslog-ng-core, python3-yaml, cron, openssl,
ca-certificates, postfix), writes a managed `/etc/syslog-ng/syslog-ng.conf` with
listeners on **UDP/TCP 514** and **TLS 6514** (self-signed cert auto-generated in
`/etc/alerts/tls`) plus local logging, archives everything received under
`/logs/$YEAR/$MONTH/$DAY/$HOST/$HOUR-syslog.log` (with daily symlinks +
compression + 90-day retention), brings up Postfix as an SMTP relay on **:25** for
RFC 1918 clients, deploys the pipeline, and starts syslog-ng.

```bash
./syslog-alert-router.sh status      # listeners, mailer, smarthost, web GUI, library version
```

## 2. Set the relay / smarthost (and optional push)

Outbound mail goes through the **first SMTP relay in the order**. Add it:

```bash
sudo ./syslog-alert-router.sh relays
#  a) add relay  -> smtp, host smtp.dreamhost.com, port 587, starttls, auth, user; set password
#  o) set order  -> put your SMTP relay FIRST (becomes the default + smarthost)
```

For **push/webhook** (ntfy, Discord, Slack, Teams, generic webhook), add an
`apprise` relay and list it alongside email on a rule or in the order:

```bash
#  a) add relay  -> transport apprise -> URL e.g.  ntfy://ntfy.certifiedgeeks.net/alerts
#  (web GUI: pick a service in the relay form's guided builder — Discord, Slack, Telegram, ntfy, Pushover, Teams, Google Chat, Signal, WhatsApp, Home Assistant, httpSMS, IFTTT, Jellyfin, Kodi, Mailgun, Mastodon, Notifiarr, SMTP2Go — and fill friendly values)
```

Test either path:

```bash
./syslog-alert-router.sh mailtest you@example.com            # email
./syslog-alert-router.sh mailtest --relay ntfy anything      # push via the 'ntfy' relay
```

## 3. Define alerts and recipients

```bash
sudo ./syslog-alert-router.sh rules      # add/edit alerts; recipients, relay(s), filters per rule
```

Per rule you set recipient group(s), a relay/failover chain (`relays: [email, ntfy]`
tries `email` first and only falls back to `ntfy` if it fails), and optional filters:
`host`/`host_exclude` and `program`/`program_exclude` (regex include/exclude on the
sending host/program). To deliver to several channels **at once**, make a relay group
and point the rule (or the default order) at it as `@name`:

```bash
# email AND discord, where email itself fails over primary -> backup
sudo ./syslog-alert-router.sh relays        # or the GUI Relays tab -> Relay groups
#   group-set --name ops-all --mode all --members "email-primary|email-backup, discord"
#   set-order "@ops-all"                     # make it the default for all rules
```

## 4. Point your gear at the box

- Syslog: UDP/TCP **514**, or TLS **6514** (trust `/etc/alerts/tls/cert.pem`, or
  install a CA-signed pair — see Certificates below).
- Email from LAN devices: SMTP **25** (RFC 1918 only) — relayed out via your smarthost.

```bash
tail -f /var/log/alerts/dispatcher.log
ls /logs/                                # date-hierarchy archive of everything received
```

## 5. Web GUI (optional)

Manage everything from a browser instead of the menu:

```bash
sudo ./syslog-alert-router.sh webui config     # set bind/port/auth/TLS, enable it
#   bind 0.0.0.0 to reach it from the LAN
#   auth: 'basic' prompts for a username/password (stored hashed, 0600)
#   TLS:  point at /etc/alerts/tls or your wildcard cert
sudo ./syslog-alert-router.sh webui password   # (re)set the login password
sudo ./syslog-alert-router.sh webui enable      # start + enable the service
```

Then open `http://<box>:8750/` (or `https://` if you enabled TLS). The GUI has
full parity with the text menu: Status/recent alerts, Rules, Recipients, Relays
(incl. apprise; each relay has a **test** button), Archive settings, a **Logs**
screen (browse received syslog by host/date, live tail, search, + the alert log),
a **Rule Test** screen (classify pasted or replayed lines against your rules),
Tools (dry-run, test email, validate, regen, sweep, install), and a
**Certificates** tab (view the TLS cert and install one via self-signed, pasted
PEM, import, fetch, push-receiver setup, or ACME). It runs as a systemd unit (`alert-webui.service`).

> It edits privileged config and can reload syslog-ng, so don't expose it
> unauthenticated on an untrusted network — use `basic` auth (and TLS) for anything
> beyond a trusted segment.

## 6. Certificates (TLS)

One keypair at `/etc/alerts/tls/{cert,key}.pem` serves **both** the 6514 syslog
listener and the web GUI HTTPS. A persisted **mode** (selfsigned/custom/fetch/push)
decides where it comes from; `ensure_cert` runs on install, a daily timer re-checks,
and a path unit redeploys on change. Manage it with `cert` (menu `c`) or the GUI.

```bash
sudo ./syslog-alert-router.sh cert status                              # mode + SAN/expiry/key-match
sudo ./syslog-alert-router.sh cert self-signed --cn syslog.lan --san "10.0.0.9"
sudo ./syslog-alert-router.sh cert import --cert c.pem --key k.pem --chain chain.pem   # custom
sudo ./syslog-alert-router.sh cert fetch-key                           # ed25519 pull key to authorize
sudo ./syslog-alert-router.sh cert mode fetch --source certsync@vault:/certs; cert fetch
sudo ./syslog-alert-router.sh cert acme --domain syslog.example.net --dns dns_cf       # acme.sh DNS-01
```

**Push** (a central cert manager deploys to this box, wire-compatible with the
docker-dashboard `--cert-receive` protocol). Set up the restricted receiver once with
the deployer's **public** key:

```bash
sudo ./syslog-alert-router.sh cert push-setup deployer_key.pub   # creates ddcertpush, mode=push
```

Then the manager pushes with no root, no scp, no remote command:

```bash
cat fullchain.pem privkey.pem | ssh -i KEY ddcertpush@syslogbox
# -> DD-CERT-RECEIVE OK changed sha256=... notafter=... live=yes
```

Prefer not to use files? Menu option `c` → `t` (and the GUI **Certificates** tab)
let you **paste** the cert/key PEM directly. On the CLI the paste is hidden and
auto-completing — both the cert chain and the **hidden** private key end 3 s after
you paste (or `END` / Ctrl-D; the key also stops as soon as its
`-----END …PRIVATE KEY-----` line appears), nothing to type after. A GUI cert change restarts the GUI, so the page
reconnects a few seconds after you apply it.

## Day-to-day

| Task | Command |
|---|---|
| Edit alerts/recipients/relays | `rules`, `relays` (or the web GUI) |
| Edit email templates | web GUI → Templates (text + HTML WYSIWYG, with preview) |
| Change listeners (ports/toggles) | edit `alerts.yaml` settings, then `install` |
| Configure archive/retention | menu option 9, or web GUI → Archive |
| Rebuild config + reload | `regen` |
| Test mail/push path | `mailtest [--relay NAME] addr` |
| Dry-run a log line | `test "<message>" [program]` |
| Batch-test rules (paste or replay archive); create a rule from a match | web GUI → Rule Test |
| Force escalation/digest pass | `sweep` |
| Manage the web GUI | `webui {enable\|disable\|password\|config\|status}` |
| Back up / restore config (optionally AES-256 encrypted) | `backup [--password]` / `restore <file> [--password]` (or web GUI → Tools: create/download/delete/import/restore) |
| Manage the TLS cert (6514 + web GUI) | `cert {status\|mode\|self-signed\|import\|fetch\|fetch-key\|push-setup\|acme}` (or menu `c`) |
| Receive a pushed cert from a central manager | `cert push-setup KEY.pub`, then deployer runs `cat fullchain.pem privkey.pem \| ssh ddcertpush@host` |
| State of everything | `status` |

## Notes

- Changing a **regex** or **listener** needs `regen`/`install`; recipients,
  severity, relay, template, match-mode, and rule order are picked up live by the
  dispatcher.
- Push/webhook needs the `apprise` library — the installer pulls it in
  automatically when an apprise relay is configured.
- Low on disk? At ≤10% free on any data filesystem you'll see a red LOW DISK banner in
  the menu and the web GUI. **Maintenance → s) Disk cleanup** (or the web GUI's
  **Tools → Disk space**) prunes old archived logs, trims old config backups, vacuums the
  database, and prunes old Docker images. Docker builds also auto-prune their own old
  images after each upgrade.
- Test before you rely on it: a relay **group** has a **test** button (GUI) / `t) test
  group` (CLI) that fires the whole plan; the **Rule Test** page's **Live mode** (or
  `alert-dispatcher.py --fire RULE --message "…" [--to you@example.com]`) sends a real
  alert for a matched rule, with an optional override recipient so you can send it to
  yourself.
- `uninstall` removes all traces by default (code, GUI service, cron, fragment,
  config, secrets, DB, logs), restores your pre-install `syslog-ng.conf`, and
  reverts Postfix. Your received-log archive and OS packages are kept unless you
  add `--purge-archive` / `--purge-packages` / `--all`. Use `-y` to run unattended.
