# syslog-alert-router

A self-contained, **menu-driven** installer that turns a clean Ubuntu 24.04 box
into a dedicated **syslog-ng → email alert appliance** that is also an **outbound
SMTP relay** for your LAN. It receives syslog from your network gear, classifies
messages against rules you define in YAML, deduplicates them, and emails the
right people — with escalation, digests, and multiple SMTP relays with failover.
It also accepts SMTP on port 25 from RFC 1918 clients and relays their mail out
through your smarthost.

The whole thing is one shell script with the Python pipeline embedded inside it.
Run it with no arguments and you get a menu; everything is driven from there.

```
network gear ──(UDP/TCP 514, TLS 6514)──▶ syslog-ng ──▶ alert-dispatcher.py
local logs   ──(system, internal)────────▶              classify · dedup (SQLite)
                                                         render · route · send
LAN devices  ──(SMTP/25, RFC 1918 only)──▶ Postfix ─────┐  escalation · digests
                                                         ▼  (alert-sweeper, cron)
                                          default relay (first in relays.yaml)
                                                         │ failover order
                                                         ▼
                                              upstream smarthost (e.g. provider SMTP)
```

On a dedicated box the script **owns syslog-ng and Postfix**: it writes their
configs with its own listeners, so there is nothing pre-existing to attach to.

---

## Requirements

- Ubuntu 24.04 (syslog-ng 4.x). Other apt-based distros generally work.
- Root (the script elevates itself via `sudo` when needed).
- Prerequisites installed automatically on first run: `syslog-ng-core`,
  `python3`, `python3-yaml`, `cron`, `openssl`, `ca-certificates`, `postfix`.

---

## Quick start

```bash
chmod +x syslog-alert-router.sh
./syslog-alert-router.sh          # opens the menu
```

Pick **1) Install / update everything**, then work down the menu: add a relay
(option 3), define alerts and recipients (option 2), send a test (option 4).
See `QUICKSTART.md` for the same flow as copy-paste commands.

---

## The main menu

Running the script with no arguments prints current status, then this menu:

```
==== syslog-alert-router vX.Y.Z ====
  (current status: listeners, mailer, smarthost, web GUI, versions)

  Setup
   1) Install / update everything   2) Alert rules + recipients   3) Relays + credentials
   8) Mail relay (Postfix)          9) Log archive + retention
   c) Certificates (TLS)            w) Web GUI (configure/enable)
  Operate
   7) Regenerate config + reload    6) Validate configuration
   4) Send a test email             5) Dry-run a rule (sample line)   t) Run sweep now
  Docker
   d) Run in Docker (build + manage an all-in-one container)
  Maintenance
   b) Back up config   r) Restore config   s) Disk cleanup   u) Uninstall...   0) Quit

  Choice:
```

When any data filesystem (archive, database, logs, backups, config, or `/`) drops to
**10% free or less**, a red **LOW DISK** banner appears at the top of the menu (and across
the top of the web GUI). Threshold is tunable via `DISK_WARN_PCT` (installer) /
`ALERT_DISK_WARN_PCT` (web UI).

The menu is grouped (Setup / Operate / **Docker** / Maintenance). Every action runs
contained, so a blank entry at any prompt cancels back to the menu rather than
exiting the script. `t` and `10` both run the sweep.

**It adapts when containerized:** on a host where the syslog container exists, the
main menu becomes Docker-centric — a full-parity Docker menu (container lifecycle plus
every in-container app action: Rules, Relays, Certificates, Web GUI, Mail relay, Log
archive, Regenerate, Validate, Test email, Dry-run, Sweep, Backup, Restore, app logs)
— and the bare-metal Setup/Operate actions (which manage a *local* install) are hidden.
Each Docker-menu action runs inside the container via `docker exec`.

Every submenu is also reachable directly from the CLI with `menu <section>`
(`rules`, `relays`, `cert`, `webui`, `mta`, `archive`, `backup`, `restore`, `dryrun`,
`mailtest`, `docker`, `uninstall`) — e.g. `syslog-alert-router menu cert`. That's how
the Docker menu reaches them in the container (`docker menu cert`), and
`docker <app-cmd>` passthrough works for everything too.

| Option | What it does |
|---|---|
| **1) Install / update everything** | Installs prerequisites, deploys the code, writes the managed `syslog-ng.conf` (listeners + archive), generates the alert filter, generates a self-signed TLS cert if missing, installs/configures Postfix, installs the sweeper cron job, and restarts syslog-ng. Run this for a fresh install, after updating the script, or after changing listeners. It restarts syslog-ng so updated dispatcher code is loaded. |
| **2) Manage alert rules + recipients** | Opens the rule submenu: add/edit/delete/reorder alerts, set the match mode, and manage recipient groups (see below). |
| **3) Manage relays + credentials** | Opens the relay submenu: add/edit/delete/test SMTP (or sendmail) relays, set the failover order, and store passwords securely (see below). The first SMTP relay in the order is the default relay and the Postfix smarthost. |
| **4) Send a test email** | Sends a real test message to an address you enter, optionally through one named relay (it lists the available relays). Confirms the mail path end to end. |
| **5) Dry-run a rule** | Feeds a sample log line through classification and shows every rule it matches and the rendered email(s) — without sending or touching the dedup database. |
| **6) Validate configuration** | Parses `alerts.yaml` / `recipients.yaml` / `relays.yaml` and prints a summary (alert count, groups, relays). Non-zero exit on error. |
| **7) Regenerate filter + base config** | Rebuilds `syslog-ng.conf` and the alert fragment from `alerts.yaml`, then reloads syslog-ng (graceful, no restart). Use after editing listeners or regex by hand. |
| **8) Configure mail relay (Postfix/smarthost)** | (Re)configures Postfix from `settings` plus the default relay: listener on :25 for RFC 1918, smarthost = first SMTP relay, TLS and SASL credentials from that relay. |
| **9) Configure log archive + retention** | Interactive submenu to set the archive root, subpath, line template, perms, today/yesterday symlinks, gzip/delete retention, and headerless facility/priority. Applies via regen on exit. |
| **10) Run sweep now** | Runs the escalation/digest/prune pass immediately instead of waiting for the 5-minute cron. Sends any due escalations and digests. |
| **b) Backup config** | Writes a timestamped tarball of config, templates, secrets and TLS to `/var/backups/alerts` (mode 0600). See Config backup & restore. |
| **r) Restore config** | Restores config from a chosen backup tarball: validates it, snapshots the current config, swaps atomically, and regenerates. |
| **c) Certificates (TLS)** | Manage the TLS certificate shared by the **6514 syslog listener and the web GUI HTTPS**. Shows the current cert (subject/SAN/issuer/expiry/key-match) and offers four modes: regenerate **self-signed** (with custom CN + SAN list), **import** your own cert/key/chain files, **pull** a cert/key from a local path or a remote host (`scp`, optionally on a cron schedule), or issue/renew via **ACME** (`acme.sh` DNS-01). Reloads syslog-ng and the web GUI after any change. See Certificate management. |
| **w) Web GUI (configure/enable)** | Configure and enable the browser GUI: bind/port, auth (none/basic), TLS, password; starts the `alert-webui.service` systemd unit. See the Web GUI section. |
| **s) Disk cleanup** | Reclaim space: prune archived logs older than N days, trim to the newest N config backups, vacuum (compact) the alert database, and prune superseded Docker images. Each action confirms first and touches only the app's own directories. Also at `menu cleanup`, and in the web GUI under **Tools → Disk space**. |
| **u) Uninstall** | Removes all traces: code, web GUI service, cron, syslog-ng fragment + managed config (restores your pre-install `syslog-ng.conf`), reverts Postfix, and deletes config/secrets/DB/logs. The received-log archive and OS packages are kept unless you opt in (`--purge-archive` / `--purge-packages` / `--all`). Interactive prompts, or `-y` to run unattended. |
| **0) / q) Quit** | Exit the menu. |

### Submenu: Alert rules + recipients (option 2)

```
========== Alert Rules (match_mode: first) ==========
  DISK_FULL    sev=high     -> storage  relay=alerts_dreamhost  digest  stop  escalate->management@4h
  ...
------------------------------------------------
  a) add/edit alert   s) show alert details
  o) reorder rules    d) delete alert
  m) match mode (first/all)   g) recipient groups   q) done
```

The header shows the active **match mode**, and each rule line shows its
per-rule overrides (`relay=`, `digest`, `stop`, `escalate->`).

| Option | What it does |
|---|---|
| **a) add/edit alert** | Prompts for name, match regex, severity, recipient group(s), relay(s), template, digest, stop, and escalation. Multi-choice prompts list the valid options inline. Blank keeps the current value, so the same flow edits an existing rule. Warns if a regex matches every line. |
| **s) show alert details** | Prints one rule's full YAML definition (all fields). |
| **o) reorder rules** | Shows current order and accepts a new comma-separated order. Rule order is the evaluation order. Rules you omit keep their relative order at the end, so partial reordering works. |
| **d) delete alert** | Removes a rule by name. |
| **m) match mode (first/all)** | Switches the global matching mode: `first` = one rule per line (first match wins, in rule order); `all` = every matching rule fires. |
| **g) recipient groups** | Opens the group sub-submenu (below). |
| **q) done** | Leaves the submenu; if anything changed, regenerates the filter and reloads. |

Recipient-group sub-submenu (`g`):

```
  a) add/edit group   d) delete group   q) back
```

| Option | What it does |
|---|---|
| **a) add/edit group** | Creates or updates a group: a name and a comma-separated list of email addresses. |
| **d) delete group** | Removes a group by name. |
| **q) back** | Returns to the rule submenu. |

### Submenu: Relays + credentials (option 3)

```
================ Relay Manager ================
Failover order: local, default
  local          sendmail  /usr/sbin/sendmail
  default        smtp  smtp.dreamhost.com:587  starttls  auth=True  secret=/etc/alerts/secrets/default.pw
-----------------------------------------------
  a) add relay      e) edit relay
  o) set order      p) set password
  t) test relay     d) delete relay
  q) quit
```

| Option | What it does |
|---|---|
| **a) add relay** | Adds a relay: `smtp` (host, port, security none/starttls/tls, optional auth + user), `sendmail`, or `apprise` (push/webhook — ntfy, Discord, Slack, Teams, generic webhooks). For auth/tokens it prompts and stores the secret in a 0600 file. |
| **e) edit relay** | Shows the current definition and changes only the fields you supply (blank = keep) — so you can change a port or security mode without re-entering host, user, auth, or secret. |
| **o) set order** | Sets the default delivery order (comma-separated names; a `@group` token is allowed). This is the chain any rule uses when it sets no relay of its own. The first SMTP relay reached (resolving groups) is Postfix's smarthost. |
| **p) set password** | Stores/updates a relay's password in `/etc/alerts/secrets/<name>.pw` (mode 0600). |
| **t) test relay** | Sends a test message through one specific relay (via smtplib, directly — not through Postfix) and prints the result on screen. |
| **d) delete relay** | Removes a relay by name. |
| **q) quit** | Leaves the submenu; re-syncs Postfix's smarthost with the (possibly changed) default relay. |

#### Failover vs. fan-out: relay groups

A plain relay chain — a rule's `relays:` list or the global order — is a **failover**
chain: each relay is tried in turn and the **first success stops delivery**. Use this
when you want "primary SMTP, fall back to a backup."

To send one alert to **several relays at once** (e.g. email *and* a Discord push), define
a **relay group** and reference it as `@name`:

```
alert-relays.py group-set --name ops-all --mode all --members "email-primary|email-backup, discord"
alert-relays.py set-order "@ops-all"          # make it the default
alert-rules.py  alert-set --name disk --regex 'disk full' --relay '@ops-all'   # or per-rule
```

- **`mode: all`** — fan out: deliver to every member (slot) at once.
- **`mode: failover`** — try members in order, stop at the first success.
- A member written `a|b` is a **slot with its own failover chain** (try `a`, then `b`),
  so `--members "email-primary|email-backup, discord"` under `mode: all` means *"send to
  Discord **and** to email (primary, falling back to backup)."*
- A member written `@other` nests another group.

The same thing is available in the web GUI's **Relay groups** editor (Relays tab), and the
`rules`/dry-run views show the fully resolved plan, e.g.
`@ops-all{(email-primary → email-backup) + discord}` (`+` = at once, `→` = failover).

Each group has a **test** button (GUI) / **t) test group** (CLI relay-groups menu) that
sends a test message through the whole plan — a `mode: all` group fires every relay at
once, a `failover` group walks the chain — so you can confirm fan-out before relying on
it. (`mailtest --relay @name you@example.com` does the same from the shell.) To test a
*rule* end to end — recipients, template, and relay plan — use **Live mode** on the Rule
Test page, or `alert-dispatcher.py --fire RULE --message "…" [--to you@example.com]`.

### Mail relay configuration (option 8)

Configures Postfix as a smarthost: it listens on **SMTP/25**, accepts mail only
from **RFC 1918** clients, and relays through the default relay (the first SMTP
relay in `relays.yaml`), reusing that relay's host/port/TLS and its stored
credentials. It's never an open relay. Driven by `smtp_relay_enable` and
`relay_networks` in settings; leaving the relay manager also triggers this sync.

---

## Matching model

By default each log line fires **one** rule (`match_mode: first` — rules are
evaluated in file order; the first match wins). Set `match_mode: all` (option 2 →
`m`) to fire **every** matching rule, each with its own recipients, relay,
template, and its own dedup signature so no rule suppresses another. Add
**`stop: true`** to a rule (the add/edit prompt) so that, in `all` mode, matching
it halts evaluation of later rules — useful to let a specific rule pre-empt a
broad catch-all. `test` (option 5) shows the mode and every rule a line matches.

---

## Outbound SMTP relay (smarthost for the LAN)

Besides alerting, the box is a send-only mail relay for your internal network.
Point any LAN device's email (NAS, hypervisor, UPS, scripts) at this box's IP on
port 25; it relays out via the default relay. External clients are refused and
relaying is limited to `mynetworks` with `reject_unauth_destination`, so it is
never an open relay. Relay activity is logged to `/var/log/mail.log` (look for
`postfix/smtp` with `status=sent`).

---

## Configuration

Everything lives under `/etc/alerts/config/`. The dispatcher picks up edits to
recipients, severity, template, relay, order, and match mode **live** (within a
couple seconds); changing a `regex` or a listener also needs a regen/install.

### `alerts.yaml`

```yaml
settings:
  from: monitor@syslog.example.net
  dedup_window_sec: 1h
  digest_interval_sec: 1h
  active_grace_sec: 15m
  prune_after_sec: 7d
  match_mode: first        # first = one rule per line; all = every matching rule

  # syslog-ng listeners (re-run install after editing)
  listen_udp: 514          # 0 / false to disable
  listen_tcp: 514
  listen_tls: 6514         # uses /etc/alerts/tls/{cert,key}.pem
  listen_local: true       # collect this box's own logs

  # outbound SMTP relay (Postfix). Smarthost = first SMTP relay in relays.yaml.
  smtp_relay_enable: true  # false = sendmail only, no :25 listener
  relay_networks: '127.0.0.0/8,[::1]/128,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16'

alerts:
  DISK_FULL:
    regex: 'filesystem full|No space left on device'
    severity: high
    recipients: storage          # a group, or [group1, group2]
    relay: alerts_dreamhost       # or [primary, backup] for failover; omit = default order
    template: disk_full
    stop: true                    # (match_mode: all) don't let later rules also fire
    escalation_after: 4h
    escalation_group: management
```

Per-alert keys: `regex` (required), `program` / `program_exclude` (optional regex on `$PROGRAM` — only-fire-if / never-fire-if),
`host` / `host_exclude` (optional regex on the sending `$HOST` — only-fire-if / never-fire-if),
(in the GUI, recipients and template are dropdowns; templates are editable under the Templates tab)
`severity`, `recipients`, `relay`/`relays`, `template`, `subject`, `digest: true`,
`stop: true`, `dedup_window`, `dedup_key` (regex with a capture group to split
dedup, e.g. per source IP), `escalation_after` + `escalation_group`.

### `recipients.yaml`

```yaml
groups:
  ops:      [ops@example.com]
  storage:  [storage@example.com, oncall@example.com]
  security: [secteam@example.com]
```

### `relays.yaml`

Managed through the relay submenu (option 3). Holds relay definitions under
`relays.defs`, the default `relays.order`, and optional fan-out/failover
`relays.groups`; credentials are referenced by file (`secret_file`), never stored inline.

Each relay has a `transport`:

- **`smtp`** — host, port, `security` (none/starttls/tls), optional `auth` + `user` + secret.
- **`sendmail`** — pipe to a local MTA binary.
- **`apprise`** — push/webhook via [Apprise](https://github.com/caronc/apprise) URLs:
  ntfy, Discord, Slack, Teams, Pushover, Telegram, generic JSON/form webhooks, and
  more. Needs the `apprise` library — installed automatically when you add an apprise
  relay (GUI or at install), or on demand via `ensure-apprise` / the Relays tab's
  **Install Apprise library** button (`apt install python3-apprise` to do it by hand). The web GUI's
  relay form has a **guided builder** for many services — Discord, Slack,
  Telegram, ntfy, Pushover, Teams, Google Chat, Signal, WhatsApp, Home Assistant,
  httpSMS, IFTTT, Jellyfin, Kodi, Mailgun, Mastodon, Notifiarr, SMTP2Go, and
  generic webhooks — pick the service and
  paste friendly values (e.g. a Discord webhook URL) instead of hand-writing the
  Apprise URL. (A Discord webhook URL is not itself an Apprise URL — the builder
  converts it to `discord://ID/TOKEN`.)

Apprise relays keep tokens out of `relays.yaml` with a `{secret}` placeholder — the
token lives in the relay's 0600 secret file and is substituted at send time:

```yaml
relays:
  order: [dreamhost, ntfy]        # try email first, also push via ntfy
  defs:
    ntfy:
      transport: apprise
      urls: ['ntfys://{secret}@ntfy.certifiedgeeks.net/alerts']
      secret_file: /etc/alerts/secrets/ntfy.pw     # holds ':tk_xxxxx'
    chat:
      transport: apprise
      urls: ['discord://{secret}']                 # secret: 'webhook_id/webhook_token'
      secret_file: /etc/alerts/secrets/chat.pw
    hook:
      transport: apprise
      urls: ['json://automation.lan:8080/hooks/syslog']   # no secret needed
```

A plain relay list — `relays: [email, ntfy]` on a rule, or the global `order` — is a
**failover chain**: it tries each in turn and **stops at the first success** (so that
example sends via `email`, and only falls back to `ntfy` if `email` errors). To send the
same alert to several channels **at once**, use a relay **group** with `mode: all` and
reference it as `@name` (see *Failover vs. fan-out: relay groups* above):

```yaml
relays:
  order: ['@ops-all']             # the default: fan out to the group
  defs:
    dreamhost: { transport: smtp, host: smtp.dreamhost.com, port: 587, security: starttls }
    ntfy:      { transport: apprise, urls: ['ntfys://{secret}@ntfy.example/alerts'], secret_file: /etc/alerts/secrets/ntfy.pw }
  groups:
    ops-all:
      mode: all                   # deliver to every slot at once
      members:
        - [dreamhost]             # a slot; several names here = failover within the slot
        - ['@push']               # a slot nesting another group
```

Alert **severity** maps to the push priority/type: `critical` → failure,
`high`/`medium` → warning, else info. The router still owns all the
regex/host/program/dedup/digest/escalation logic — apprise is purely the delivery
leg.

> Mail-to-push bridges like Mailrise need no new code: define an `smtp` relay
> pointing at the Mailrise listener. Native apprise is preferred (fewer moving
> parts, structured metadata), but the bridge is there if you want it.

---

## Sending devices to the box

- **Syslog (plain):** UDP or TCP **514**
- **Syslog (encrypted):** TLS **6514** — senders that verify certificates must
  trust `/etc/alerts/tls/cert.pem`, or replace that pair with a CA-signed
  cert/key (key mode 0600) and re-run install.
- **Email:** SMTP **25** from any RFC 1918 address — relayed out via the
  smarthost.

Received syslog is archived under `/logs/$YEAR/$MONTH/$DAY/$HOST/$HOUR-syslog.log` by default.
The archive is configurable (`archive_root`, `archive_subpath`, `archive_template`,
perms, etc.) to reproduce a classic `YEAR/MONTH/DAY/HOST/HOUR` log-server layout, and
a generated `alert-logmaint.sh` cron handles `today`/`yesterday` symlinks plus gzip
(`archive_compress_after_days`, default 1) and retention (`archive_delete_after_days`,
default 90).

---

## Web GUI (optional)

A self-contained web interface (stdlib only, no framework) that manages
everything the text menu does: status + recent alerts, alert rules (full CRUD,
reorder, match-mode, host/program filters), recipient groups, **email templates** (edit the text + HTML bodies, with a WYSIWYG
editor for HTML and a preview), relays (incl. apprise, each with one-click **test** and **edit**, and a guided Apprise URL builder),
archive/retention settings,
a **Logs** screen (browse received syslog by host/date, live tail, search, plus
the alert log), a **Rule Test** screen (classify pasted or replayed log lines
against your rules, non-destructively, create a rule from any line, and — with the
opt-in **Live mode** checkbox — send a real alert for a chosen match through its relay
plan, with an optional override recipient so you can send the test to yourself),
tools (dry-run, test email via a relay dropdown, validate,
regenerate, sweep, install, and config backup/restore), and a **Certificates** tab
(view the current TLS cert and install a new one by self-signed regen, pasting
PEM, importing, fetching (pull), push-receiver setup, or ACME — see Certificate management).
It runs as a systemd unit (`alert-webui.service`)
and edits the same YAML through the same CLIs, so GUI and CLI stay in sync.

```bash
sudo ./syslog-alert-router.sh webui config     # interactive: bind/port/auth/TLS/enable
sudo ./syslog-alert-router.sh webui password   # set/reset the login password
sudo ./syslog-alert-router.sh webui enable|disable|status
```

Config lives in `/etc/alerts/config/webui.yaml`:

| Key | Meaning |
|---|---|
| `enabled` | start the service on install and now |
| `bind` / `port` | listen address (default `127.0.0.1:8750`; use `0.0.0.0` for LAN). When bound to `0.0.0.0`/`::`, `status` and the startup banners print a resolved host IP (the Docker host's IP in a host-network container) rather than `0.0.0.0`, noting the real bind. |
| `auth` | `none` or `basic` (HTTP Basic; password hashed with PBKDF2 in a 0600 file) |
| `tls` + `tls_cert`/`tls_key` | serve HTTPS (self-signed `/etc/alerts/tls` pair, or your wildcard cert) |

All three access modes are configurable: open on LAN, Basic auth over HTTP, or
Basic auth over HTTPS. Because the service runs as root (it edits `/etc/alerts`
and can reload syslog-ng), it defaults to `127.0.0.1` with no auth; **enable
`basic` + TLS before exposing it beyond a trusted segment.** POSTs require a
custom header (simple CSRF guard) and the API never runs a shell.

## Config backup & restore

Back up everything that defines the appliance's behavior — rules, recipient
groups, relays, templates, secrets and TLS — to a single timestamped tarball
(logs and the dedup DB are intentionally excluded). Restoring validates the
archive, snapshots the current config first, swaps it in atomically (with
rollback on failure), and regenerates.

```bash
sudo ./syslog-alert-router.sh backup                 # -> /var/backups/alerts/alerts-config-<ts>.tar.gz
sudo ./syslog-alert-router.sh backup --password      # AES-256 encrypted -> .tar.gz.enc
sudo ./syslog-alert-router.sh restore /var/backups/alerts/alerts-config-<ts>.tar.gz
sudo ./syslog-alert-router.sh restore /path/backup.tar.gz.enc --password
```

Menu options `b` (backup) and `r` (restore), and the web GUI's **Tools** tab
(create, list, download, **delete**, **import** a backup file, and restore) do the
same. Backups can be **password-encrypted** (AES-256); encrypted ones restore only
with the password. Backups are mode `0600` and
**contain secrets** (relay passwords, TLS key, web GUI password hash), so keep
them protected. They live in `/var/backups/alerts`, outside `/etc/alerts`, so a
plain `uninstall` leaves them in place for a later restore.

## Certificate management

The appliance uses **one TLS keypair** — `/etc/alerts/tls/{cert,key}.pem` — for
**both** the encrypted syslog listener on **6514** and the web GUI's **HTTPS**. A
persisted **mode** (in `/etc/alerts/config/cert.env`) decides where that keypair
comes from. `ensure_cert` reconciles it on install, a **daily systemd timer**
(`alert-cert-refresh.timer`) re-checks it, and a **path unit**
(`alert-cert-watch.path`) redeploys if the files change underneath. Every install
validates key↔cert and expiry, writes atomically (`cert.pem` `0644`, `key.pem`
`0600`), reloads syslog-ng, and restarts the web GUI out-of-band (so a GUI-driven
change finishes its response first). Manage it with `cert` (menu option `c`) or the
GUI's **Certificates** tab.

```bash
sudo ./syslog-alert-router.sh cert status      # mode + subject/SAN/expiry/key-match
```

The four modes:

- **selfsigned** (default) — regenerate the built-in pair, with a custom CN and SANs
  (IPs become `IP:`, names `DNS:`); auto-renews when it nears expiry or the names change:
  ```bash
  sudo ./syslog-alert-router.sh cert self-signed --cn syslog.example.net \
       --san "alerts.example.net,10.0.0.9" --days 3650
  ```
- **custom** — install your own files (leaf, key, optional chain → fullchain), or
  **paste** the PEM (menu option `t`, or the GUI textareas). On the CLI the paste is
  hidden and auto-completing: both the certificate chain and the **hidden** private
  key end **3 s after the paste** (or on `END` / Ctrl-D), and the key also breaks
  early as soon as its `-----END …PRIVATE KEY-----` line is seen — no terminator to type:
  ```bash
  sudo ./syslog-alert-router.sh cert import --cert server.pem --key server.key --chain chain.pem
  ```
- **fetch** (pull) — this box pulls the pair over `scp` using a dedicated ed25519
  key with a **pinned known-hosts** file; the daily timer keeps it fresh. Create the
  key, authorize its public half on the source, then set the source and fetch:
  ```bash
  sudo ./syslog-alert-router.sh cert fetch-key          # prints the public key to authorize
  sudo ./syslog-alert-router.sh cert mode fetch --source certsync@vault:/certs/syslog
  sudo ./syslog-alert-router.sh cert fetch              # pull + deploy now
  ```
- **push** — a central cert manager (your acme.sh / wildcard host) **pushes** the
  cert to this box. Wire-compatible with the docker-dashboard `--cert-receive`
  protocol, so the manager uses the invocation it already has. Set up a restricted
  receiver with the deployer's **public** key:
  ```bash
  sudo ./syslog-alert-router.sh cert push-setup /path/to/deployer_key.pub
  # (switches mode to push; add 'cert mode push --from 10.0.0.0/24' to lock the key to the deployer)
  ```
  That creates a key-only system user (`ddcertpush`) whose `authorized_keys` forces
  `sudo -n syslog-alert-router --cert-receive` (`restrict`, optional `from=`, plus a
  one-command sudoers rule). The deployer then streams the bundle — **no root, no
  scp, no remote command**:
  ```bash
  cat fullchain.pem privkey.pem | ssh -i KEY ddcertpush@syslogbox
  ```
  The receiver reads a bounded stdin (30 s / 64 KiB), validates key-match and expiry,
  deploys, reloads, and prints a machine-readable line the manager parses:
  ```
  DD-CERT-RECEIVE OK changed sha256=AA:..:FF notafter=... live=yes
  DD-CERT-RECEIVE FAIL <reason>
  ```
  Because the user, stdin format, and status line match docker-dashboard, adding this
  box to an existing `install_wildcard_cert_api.sh`-style manager is just one more
  target line reusing the same push key — no new manager code.
- **ACME** via [`acme.sh`](https://acme.sh) DNS-01 (no inbound port 80 — ideal for an
  appliance). Issues into the custom dir, sets mode `custom`, and renews via `cert refresh`:
  ```bash
  export CF_Token=...            # e.g. Cloudflare
  sudo ./syslog-alert-router.sh cert acme --domain syslog.example.net --dns dns_cf
  ```

The GUI's **Certificates** tab mirrors all of this: current status/mode, self-signed,
paste/import, fetch (set source + reveal the fetch key), and push-receiver setup
(paste the deployer's key; it shows the exact push command). A GUI-driven change
restarts the GUI, so the page reconnects after a few seconds.

> Senders that verify the 6514 certificate (and browsers hitting the GUI) must
> trust whatever is installed — distribute your CA or the self-signed `cert.pem`
> accordingly, or use an ACME/CA-signed cert so existing trust stores just work.

## Running in Docker

The **same** `syslog-alert-router.sh` is also its own Docker installer — one file,
no second script. `docker install` installs Docker the standard way (`docker-ce` +
`docker-compose-plugin`), writes a build context and a `docker-compose.yml` under
`/opt/syslog-alert-router`, and runs `docker compose up -d --build`. The image is an
**all-in-one** Ubuntu 24.04 (syslog-ng, Postfix, the Python pipeline and the web GUI,
supervised by `supervisord`) whose Dockerfile **`COPY`s this exact script in** and runs
it as the entrypoint. Compose uses **host networking** (`network_mode: host`), so
UDP/TCP **514**, TLS **6514** and SMTP **25** bind directly and every sender's real
source IP is preserved (your `host`/`program` rules keep working — bridged port
publishing would hide senders behind the Docker gateway).

```bash
sudo ./syslog-alert-router.sh docker install   # installs Docker if needed, builds the image, starts the container
sudo ./syslog-alert-router.sh docker relays    # relays/rules/cert/webui run the app's menus INSIDE the container
sudo ./syslog-alert-router.sh docker rules
sudo ./syslog-alert-router.sh docker cert
sudo ./syslog-alert-router.sh docker webui
```

Management verbs: `docker upgrade` (rebuild to the current version), `docker start` /
`stop` / `restart`, `docker logs` (follow), `docker shell`, `docker status`, and
`docker uninstall`. The interactive menu's **d) Run in Docker** opens the same actions.
After each successful build, superseded `syslog-alert-router` images (every tag but the
new version and `:latest`, plus dangling layers) are pruned automatically so repeated
upgrades don't accumulate old images; other repositories are never touched.

Because it uses `network_mode: host`, `docker ps` shows an **empty PORTS column** — that's
normal for host networking (the container shares the host's network stack, so there are no
port mappings to list); the listeners bind directly on the host (check with
`sudo ss -tulnp | grep -E ':(514|6514|25)\b'`). `docker status` also reports
`supervisorctl` process states and which ports are actually listening inside the container.

`docker uninstall` removes the container, the image (so every package baked into it is
gone) and the build dir; add `--purge` to also delete the data volumes. When ours was
the **only container on the host**, it also uninstalls Docker Engine itself (purges the
packages and cleans the apt repo/keyring); pass `--keep-docker` to keep Docker, and it
is always kept when other containers are present. The group that lets you run `docker`
without `sudo` is created and your user added to it on `docker install` if not already.

State persists in named volumes — `/etc/alerts` (config, secrets, TLS, templates),
`/var/lib/alerts` (dedup DB), `/var/log/alerts`, `/logs` (the received-syslog archive),
and `/var/backups/alerts`. To keep the archive on a specific host path instead of a
volume, set `ALERT_ARCHIVE_HOSTDIR=/path` before `docker install`.

**Nothing to keep in sync.** There's no separate Docker artifact and no embedded copy:
the image is built from the very file you ran (`COPY` of `$0`), so the container always
runs the exact same script as the host. `docker upgrade` just rebuilds from the current
file. Inside the image the script detects the container, skips host-only steps
(apt/cron/systemd), and runs syslog-ng + Postfix + the web GUI + a sweep/cert-refresh
scheduler under `supervisord` (replacing cron and the systemd cert timer/path unit).

**Certificates in the container:** all modes work. The **push** receiver's `ddcertpush`
user and forced command live inside the container; with host networking the SSH and
listener ports are the host's, so point your cert manager's push at the container host.

> The image build pulls Ubuntu packages, so the **first `docker install` needs
> internet** on the Docker host. After that the container runs offline.

## Command-line interface (for scripting)

The menu is the primary interface, but every action has a subcommand:

```
syslog-alert-router.sh [command] [options]

  (no args) | menu          Interactive menu (default)
  status                    Install / listener / mailer / relay status
  install                   Install everything; own syslog-ng + Postfix
  rules                     Alert-rule + recipient-group submenu
  relays                    Relay submenu
  mailtest [--relay NAME] ADDR   Send a test email (optionally via one relay)
  setup-mta                 (Re)configure Postfix from settings + the default relay
  regen                     Rebuild base config + filter, reload
  test "<msg>" [program]    Dry-run a rule (no send)
  check                     Validate the YAML config
  sweep                     Run escalation/digest/prune once
  webui {enable|disable|password|config|status}   Manage the web GUI service
  ensure-apprise            Install the Apprise library (for push/webhook relays)
  backup [outfile] [--password]   Back up config/templates/secrets/TLS; --password
                            encrypts with AES-256 (.tar.gz.enc)
  restore <file> [-y] [--password]   Restore from a .tar.gz or encrypted .tar.gz.enc
  cert status                            Show mode + the deployed cert (SAN/expiry/key-match)
  cert mode selfsigned|custom|fetch|push [opts]   Switch mode (persisted in cert.env)
  cert self-signed [--cn CN] [--san a,b] [--days N]    Regenerate a self-signed pair
  cert import --cert F --key F [--chain F]             Install your own cert/key(/chain) (custom)
  cert fetch                             Pull now from CERT_FETCH_SOURCE (fetch mode)
  cert fetch-key                         Create/show the ed25519 fetch key
  cert push-setup [PUBKEY|-]             Create the restricted push user (push mode)
  cert refresh                           Reconcile + reload (run by the timer/path unit)
  cert acme --domain D --dns PROVIDER [--acme-sh PATH]  Issue/renew via acme.sh DNS-01
  (push deployers stream a bundle to the forced command: cat fullchain.pem privkey.pem | ssh ddcertpush@host)
  uninstall [--keep-config|--purge-archive|--purge-packages|--all|-y]
                            Remove all traces (see the Uninstall row above)
  version | help
```

The submenu managers also have non-interactive subcommands, e.g.
`alert-rules.py order "A,B"`, `alert-rules.py match-mode all`,
`alert-relays.py edit --name default --port 465 --security tls`.

---

## File layout

| Path | Purpose |
|---|---|
| `/etc/syslog-ng/syslog-ng.conf` | Managed base config (listeners, archive, mail log) |
| `/etc/syslog-ng/conf.d/10-alert-router.conf` | Generated alert filter + dispatch |
| `/usr/local/lib/alerts/alertlib.py` | Shared library |
| `/usr/local/bin/alert-{dispatcher,sweeper,relays,rules}.py` | Pipeline + managers |
| `/etc/alerts/config/{alerts,recipients,relays}.yaml` | Configuration |
| `/etc/alerts/templates/*.{txt,html}` | Email templates |
| `/etc/alerts/secrets/<name>.pw` | Relay credentials (0600) |
| `/etc/alerts/tls/{cert,key}.pem` | TLS listener cert |
| `/etc/postfix/sasl_passwd` | Smarthost SASL credential (0600) |
| `/var/lib/alerts/alerts.db` | SQLite state (dedup, escalation, digest queue) |
| `/var/log/alerts/*.log` | Dispatcher / sweeper logs |
| `/var/log/mail.log` | Postfix relay activity (mail facility) |
| `/var/log/remote/<host>/<date>.log` | Received-log archive |
| `/etc/cron.d/alert-sweeper` | Sweeper schedule |

---

## Logs

- **Alert delivery (via SMTP relays):** `/var/log/alerts/dispatcher.log`.
- **Sweeper (escalation/digest):** `/var/log/alerts/sweeper.log`.
- **Mail relay (Postfix, port 25 / sendmail):** `/var/log/mail.log`.
- **Everything received over the network:** `/var/log/remote/<host>/<date>.log`.

---

## Security notes

- Passwords never live in YAML; they sit in 0600 files under
  `/etc/alerts/secrets/`. Postfix's smarthost password is written only to
  `/etc/postfix/sasl_passwd` (mode 0600).
- The SMTP relay accepts only RFC 1918 clients and refuses to relay to external
  destinations from anyone else — it is not an open relay.
- The TLS syslog listener uses `peer-verify(optional-untrusted)` so devices
  without client certs can connect over an encrypted channel; replace the
  self-signed cert for production trust.

---

## Troubleshooting

- `status` shows whether the library is current, which listeners are active,
  whether the base config is managed, the mailer, the SMTP relay, and the
  smarthost.
- If syslog-ng won't start after an install/regen, the script reports the failure
  and prints the recent journal. Inspect: `systemctl status syslog-ng` and
  `journalctl -xeu syslog-ng`.
- After editing dispatcher/library code, run **install** so syslog-ng restarts
  and loads it; `status` flags a stale library otherwise.

See `CHANGELOG.md` for version history.
