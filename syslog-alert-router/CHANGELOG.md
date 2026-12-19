# Changelog

All notable changes to `syslog-alert-router.sh` are documented here.
The format is based on [Keep a Changelog](https://keepachangelog.com/),
and this project adheres to [Semantic Versioning](https://semver.org/).

## [3.30.1] - 2026-12-19
### Fixed
- **Web GUI crash-looped (FATAL) when `bind` was an address it couldn't bind** — an
  unresolvable hostname, an IP not present on the box, or a value with stray whitespace —
  dying with `socket.gaierror: [Errno -2] Name or service not known` on every supervised
  restart. `serve()` now normalizes the bind value (trims whitespace; blank/`*`/`any` =
  all interfaces) and, if the bind still fails, **falls back to `0.0.0.0` and logs the
  offending value** instead of exiting. A supervised service no longer dies over a bad
  `bind`; fix the value in `webui.yaml` to silence the warning.

## [3.30.0] - 2026-12-19
### Added
- **Low-disk-space guard (installer + web UI).** Both surfaces now check the data
  filesystems (archive, DB, logs, backups, config, `/`, deduped by device) and warn when
  any is at or below 10% free (`DISK_WARN_PCT`/`ALERT_DISK_WARN_PCT` to tune). The
  installer menu shows a red banner at the top; the web UI shows a red banner across the
  top and a per-filesystem usage table under **Tools → Disk space**.
- **Cleanup options.** A new **Maintenance → s) Disk cleanup** menu (and `menu cleanup`,
  reachable in Docker via the container submenu's **k**) and matching web UI buttons:
  prune archived logs older than N days, trim to the newest N config backups, vacuum the
  alert database, and (CLI/host only) prune old Docker images. All destructive actions
  confirm first and operate only within the app's own directories.
- **Docker builds prune their own superseded images.** After a successful
  `docker install|upgrade` build, images of the `syslog-alert-router` repo other than the
  just-built version and `:latest` are removed (plus dangling layers), so repeated
  upgrades no longer pile up old images. Other repositories are never touched.

## [3.29.1] - 2026-12-19
### Changed
- **Web GUI URL now shows a reachable host IP instead of `0.0.0.0`.** When the GUI binds a
  wildcard (`0.0.0.0`/`::`) — the normal "reachable from the LAN" setting — `status` and the
  startup banners printed `http://0.0.0.0:8750`, which isn't clickable. They now resolve and
  show the host's own IP (e.g. `http://192.168.0.x:8750`) and note the actual bind, e.g.
  `(bind 0.0.0.0)`. The socket still listens on every interface — only the displayed URL
  changed. In a host-network container the resolved address is the Docker host's IP. A
  concrete bind address is shown unchanged.

## [3.29.0] - 2026-12-04
### Added
- **Test a relay group.** Relay groups now have a **test** button (web GUI Relays tab)
  and a **t) test group** option in the CLI relay-groups menu. It sends a test message
  through the group's real delivery plan, so a fan-out (`all`) group lights up every
  relay at once and a `failover` group walks the chain. (`mailtest --relay @name` on the
  CLI does the same; the smarthost/test path now resolves `@group` tokens.)
- **Live rule testing on the Rule Test page.** A **Live mode** checkbox (with a warning)
  adds a **send live** link to every matched line. Clicking it asks for confirmation and
  then delivers a *real* alert for that rule through its recipients and relay plan
  (fan-out groups included); dedup and digest are bypassed. An optional **override
  recipient** field lets you send the test to yourself instead of the rule's real groups.
  The page stays non-destructive until you opt in.
- **CLI:** `alert-dispatcher.py --fire RULE --host H --program P --message M [--to ADDR]`
  delivers one real alert for a rule (what the GUI's live send calls).

## [3.28.0] - 2026-12-04
### Added
- **Relay groups: send one alert to several relays at once (fan-out), not just
  failover.** A group (`relays.groups` in `relays.yaml`) has a mode and a set of slots:
  - `mode: all` — fan out: deliver to **every** slot at once (e.g. email *and* Discord).
  - `mode: failover` — try slots in order, stop at the first success (the old behavior).
  Each slot can itself be a short failover chain, so you can express "Discord **and**
  (primary-SMTP, falling back to backup-SMTP)" as one group. Groups can reference other
  groups. Reference a group from a rule's relay(s) or from the default order with the
  token `@groupname`.
- **Web GUI relay-group editor** (Relays tab): name, mode, and a list of slot rows (each
  a Ctrl/Cmd-click relay picker — multiple relays in a row = a failover chain within that
  slot). Groups appear as `@name` options in the rule **Relay(s)** picker and the
  **Default failover order**, and the dry-run/Rule-test shows the fully resolved plan,
  e.g. `@ops-all{(email-primary → email-backup) + discord}`.
- **CLI:** `alert-relays.py group-list | group-set --name N --mode all|failover --members "a|b, c, @g" | group-del N`; `relays`/`check` now list and validate groups (undefined-member and reference-cycle warnings), and `set-order` accepts `@group` tokens.
### Changed
- The delivery engine is now a recursive plan executor. The top-level relay list (a
  rule's `relays` or the global `order`) remains a **failover** chain for backward
  compatibility — fan-out is opt-in via an `all` group. Cycles and runaway nesting are
  guarded; the Postfix smarthost picker resolves `@group` tokens to the first SMTP relay.

## [3.27.0] - 2026-12-03
### Changed
- **Web GUI rule editor: Relay(s) is now a multi-select with a real failover chain.**
  The free-text relay box is replaced by a Ctrl/Cmd-click list of your defined relays;
  the click order becomes the per-rule failover order, and selecting none means "use the
  default chain". Severity is now a dropdown (critical/high/medium/low/info) since the
  engine assigns exactly one severity per rule.
- **Evaluation order and the default Failover order are now click-to-order multi-selects.**
  Evaluation order: Ctrl/Cmd-click rules in the order they should run (any not picked stay
  at the end). The Relays tab's order control is relabeled **Default failover order** and
  made explicit: it's the chain any rule uses when it sets no relay of its own — click
  relays in priority order (first = tried first). This is the way to make the default a
  multiple-relay chain.
### Fixed
- **Clearing a rule's relay override from the GUI now actually clears it.** The web backend
  skipped empty values, so blanking the relay field left the old override in place; the
  rule's relay is now always sent (empty = clear → fall back to the default chain).

## [3.26.5] - 2026-12-03
### Fixed
- **postfix crash-looped in the container (`exit status 1` → BACKOFF) because two
  masters fought over the queue and `:25`.** `configure_postfix` ended by running
  `service postfix restart` (no systemd in the image, so it took the SysV path), which
  launched a *daemonized* postfix master during `cmd_install`. supervisord then started
  its own `postfix start-fg`, which found postfix "already running" and exited 1 — on a
  permanent restart loop. (The unsupervised daemon was the one actually bound to `:25`,
  which is why `status` showed `:25` listening while supervisord reported BACKOFF.) In
  the container, `configure_postfix` now never starts postfix itself — supervisord owns
  the process — and only issues `postfix reload` when it's already running (e.g. a live
  relay change from the GUI). The systemd/SysV restart path is unchanged on bare metal.

## [3.26.4] - 2026-12-03
### Fixed
- **postfix crash-looped in the container: `fatal: open /etc/postfix/main.cf: No such
  file or directory`.** The image installs postfix with "No configuration" (no
  `main.cf`/`master.cf`), and `configure_postfix` ran `postconf -e` against a file that
  didn't exist. `configure_postfix` now seeds `main.cf`/`master.cf` from the Debian
  defaults when absent before editing them.
- **The container only deployed config on the "first run", but its root filesystem is
  ephemeral.** The first-run marker lived in the `/etc/alerts` *volume*, so after any
  rebuild/recreate the marker said "already initialized" and `/etc/postfix`,
  `/etc/syslog-ng` and the Python modules (all on the ephemeral layer) were never
  recreated. The entrypoint now (re)deploys everything on **every** boot (idempotent in
  a container), and the readiness probe waits for syslog-ng to reach RUNNING under
  supervisord instead of a marker file.
- **Web GUI never got supervised even when enabled.** `_webui_enabled` checked a
  top-level `enabled` key, but the setting is nested under `webui:` — so it always read
  false and `alert-webui` was never added to supervisord. It now reads the key the same
  way `status` does.

## [3.26.3] - 2026-12-02
### Fixed
- **Enabling the web GUI inside a running container didn't start it.** supervisord's
  program list was fixed at container boot from `webui.yaml`, so enabling the GUI later
  updated the config but never added the `alert-webui` program. `webui_apply` now, in a
  container, regenerates the supervisord config and runs `supervisorctl reread/update`
  so the GUI is added and started (or removed and stopped) immediately — no restart
  needed. (A `docker upgrade`/restart also picks it up from the persisted config.)
- **Hardened postfix startup under supervisord** (it could get stuck STARTING): the
  program now fixes queue permissions and clears a stale `master.pid` before
  `exec postfix start-fg`, with a longer `startsecs`.

## [3.26.2] - 2026-12-02
### Added
- **`docker status` now self-diagnoses the services.** Alongside the app status it
  shows `supervisorctl status` (syslog-ng / postfix / scheduler / web GUI) and which of
  the expected ports (514/6514/25/465/587/8750) are actually listening inside the
  container — so you can confirm the listeners without guessing. (With `network_mode:
  host`, `docker ps` shows an empty PORTS column by design; the listeners bind directly
  on the host.)

## [3.26.1] - 2026-12-02
### Fixed
- **`docker install` skipped the real install when a stray/non-working `docker` binary
  was on PATH**, then died with "Docker daemon not reachable." It now decides based on
  whether Docker actually *works* (`docker info`), not merely whether a binary exists:
  if Docker isn't working it tries to start an already-installed daemon, and if that
  fails it runs the full `docker-ce` install (removing conflicting `docker.io`/`runc`/
  `containerd` packages per Docker's guidance), starts the daemon, and waits for it —
  only failing if the daemon genuinely won't come up, with the diagnostic commands to
  run. The Compose plugin and docker-group steps then proceed as before.

## [3.26.0] - 2026-12-02
### Changed
- **Docker is now its own top-level menu section, and the menu adapts when
  containerized.** On a host where the syslog container exists, the main menu becomes
  Docker-centric (the bare-metal Setup/Operate actions, which manage a *local* install,
  are hidden); otherwise a **Docker** section sits alongside Setup/Operate/Maintenance.
- **The Docker submenu now has full app parity.** Besides container lifecycle
  (rebuild/start/stop/restart/logs/shell/status/uninstall) it exposes every in-container
  app action — Rules, Relays, Certificates, Web GUI, Mail relay, Log archive, Regenerate,
  Validate, Test email, Dry-run, Sweep, Backup, Restore, and the app (dispatcher) log —
  each run inside the container via `docker exec`.

### Added
- **`menu <section>` opens any submenu directly from the CLI**
  (`rules|relays|cert|webui|mta|archive|backup|restore|dryrun|mailtest|docker|uninstall`),
  so every menu is scriptable and reachable in the container as
  `syslog-alert-router menu <section>`. The Docker submenu uses this (e.g.
  `docker menu cert`), and `docker <app-cmd>` passthrough still works for everything.

## [3.25.2] - 2026-12-02
### Changed
- **`docker uninstall` now removes Docker Engine too when the syslog container was the
  only container on the host** (`docker ps -aq` empty after teardown): it purges
  `docker-ce`/`docker.io`/`containerd.io`/the compose plugin and cleans the apt repo +
  keyring. If other containers exist it leaves Docker in place; pass `--keep-docker` to
  always keep it. `/var/lib/docker` is left for you to delete manually.
- **The docker group is ensured on every `docker install`** — the group is created if
  missing and the invoking (sudo) user is added only if not already a member.

## [3.25.1] - 2026-12-02
### Fixed
- **`docker install` failed with "docker compose plugin not available" when Docker
  was already present from `docker.io`** (no Compose plugin). It now installs the
  plugin (`docker-compose-v2`, falling back to `docker-compose-plugin`) when `docker
  compose` is missing, instead of only installing it on a fresh `docker-ce` install.
- **`docker uninstall` now removes the image and build dir too**, so every package
  baked into the image is actually gone (previously only the container was removed and
  the image lingered). `--purge` additionally deletes the data volumes. The Docker
  Engine itself is left installed (other containers may use it); the command prints the
  exact `apt-get purge` line to remove it if you want.

## [3.25.0] - 2026-12-02
### Changed
- **`docker` now follows the standard Compose convention.** It installs Docker the
  standard way (`docker-ce` + `docker-compose-plugin`, adds the invoking user to the
  `docker` group) and generates a `docker-compose.yml` under `/opt/syslog-alert-router`
  (`network_mode: host`, named volumes, `restart: unless-stopped`, `init: true`,
  `pull_policy: never`, json-file log limits), driving everything through
  `docker compose up -d --build` / `compose start|stop|restart|logs|ps|down`.

### Fixed
- **Apprise now installs via `pip` in the image** (`python3-apprise` isn't in the
  noble archive, so the build logged `Unable to locate package`). `python3-pip` is
  removed again after, keeping the image lean.
- **`docker install` no longer shows a premature status.** It waits for the
  container's first-run init (code + config + cert) to finish before printing status,
  instead of racing it (which showed `dispatcher: MISSING`, `tls cert: none`).
- **Dropped `cron` (and its `systemd` pull-in) and the `tini` package from the image.**
  The in-container scheduler replaces cron, Compose's `init: true` reaps zombies, and
  `ensure_cert_units` is skipped in the container — no more `tmpfiles`/`invoke-rc.d`
  build warnings, smaller image.

## [3.24.0] - 2026-12-02
### Changed
- **Docker is now a subcommand of the one script — no separate installer.** Replaced
  `syslog-alert-router-docker.sh` with a `docker` command group in
  `syslog-alert-router.sh` itself (`docker install|upgrade|start|stop|restart|logs|`
  `shell|status|uninstall [--purge]`, plus `docker <app-cmd>` passthrough, and a
  **d) Run in Docker** menu entry). The image's Dockerfile `COPY`s **this exact
  script** in (a copy of `$0`), so the container runs the identical file as the host —
  there is no second artifact and no embedded copy to drift. `build.sh` now emits just
  the one script. This is the structural answer to "how do two scripts stay in sync?":
  there is only one.

## [3.23.0] - 2026-12-02
### Added
- **Docker support** (superseded by 3.24.0's single-script `docker` subcommand). Built an **all-in-one image** (Ubuntu 24.04
  with syslog-ng + Postfix + the Python pipeline + web GUI) that runs the **exact same
  `syslog-alert-router.sh`** under `supervisord`, on **host networking** so senders'
  real source IPs are preserved (host/program rules keep working). Persistent named
  volumes for `/etc/alerts`, `/var/lib/alerts`, `/var/log/alerts`, `/logs`, and
  `/var/backups/alerts` (bind `/logs` with `ALERT_ARCHIVE_HOSTDIR`). The installer has
  a menu plus CLI verbs (`install`, `upgrade`, `start/stop/restart`, `logs`, `shell`,
  `status`, `uninstall [--purge]`) and passes `relays`/`rules`/`cert`/`webui`/`backup`
  straight through to the app inside the container.
- **`build.sh` now emits both artifacts and keeps them in sync.** It re-embeds the
  freshly built monolith (base64) and its `VERSION` into the Docker installer on every
  build, so the container can never drift from the bare-metal script.
- **Container mode in the app** (`container` entrypoint + `container-cron`): the same
  script detects the container, skips host-only steps (apt, cron, systemd), generates a
  `supervisord` config for syslog-ng/Postfix/scheduler/web-GUI, and runs the sweep + cert
  refresh on an internal timer (replacing cron and the systemd cert timer/path unit).

## [3.22.1] - 2026-12-02
### Fixed
- **CLI private-key paste could hang.** The key reader had no idle timeout and only
  ended when it recognized the `-----END …PRIVATE KEY-----` line, so a terminal that
  decorates the paste (e.g. bracketed-paste escape bytes on that line) left it waiting
  for Ctrl-D. The key now uses the same **3 s idle-timeout** reader as the certificate
  (with the END-line early break kept as an optimization), so it always finishes a few
  seconds after the paste.

## [3.22.0] - 2026-12-02
### Changed
- **CLI certificate paste is now hidden and auto-completing** (menu option `t`),
  matching the mediastack-installer style. The certificate chain is read whole and
  ends 3 s after the paste burst (or on `END` / Ctrl-D); the **private key is read
  with echo off and terminates automatically at its `-----END …PRIVATE KEY-----`
  line** — no `.` terminator to type, and the key never appears on screen. Pasted
  chains with multiple blocks and blank lines are handled, and a final line without a
  trailing newline is still captured (non-canonical `stty` read).

## [3.21.0] - 2026-12-02
### Changed
- **Reorganized the interactive menu** into grouped sections (**Setup / Operate /
  Maintenance**) with compact multi-option lines and a `Choice:` prompt, matching the
  docker-dashboard layout. All keys are unchanged (sweep is now also reachable as `t`).
- **A blank entry (or any validation error) at a menu prompt can no longer exit the
  script.** Each menu action runs in a subshell, so a cancel/`die` returns to the menu
  instead of dropping to the shell.

### Fixed
- `cert push-setup` with an empty/invalid key now **cancels cleanly** (warns and
  returns) instead of aborting, and only switches to `push` mode on success — so
  cancelling the receiver setup no longer leaves the mode changed. It also accepts
  `--from CIDR` / `--user NAME` directly.

## [3.20.0] - 2026-12-02
### Changed
- **Reworked certificate management into a persisted CERT_MODE model**
  (`selfsigned` | `custom` | `fetch` | `push`), driven by `ensure_cert`/`cert_refresh`
  on install, a **daily systemd timer**, and a **path unit** that redeploys when the
  files change. State lives in `/etc/alerts/config/cert.env`. `cert self-signed`,
  `cert import`, and `cert acme` now set the matching mode; ACME installs into the
  custom dir and renews via `cert refresh`.
- **Replaced the simple push inbox (3.19.0) with a wire-compatible push receiver.**
  The old root-only drop-dir + `cert deploy` is gone; pushes now use the hardened
  `--cert-receive` protocol below (no root needed by the deployer).
- **Replaced `cert pull` with a hardened `fetch` mode** — dedicated ed25519 key
  (`cert fetch-key`) + pinned known-hosts, `scp` from `CERT_FETCH_SOURCE` into
  `certs-fetched`, auto-refreshed by the timer. (`cert pull` is removed.)

### Added
- **Wire-compatible certificate PUSH** (`cert push-setup`, `--cert-receive`),
  interoperable with the docker-dashboard / `install_wildcard_cert_api.sh` deploy
  pattern: a central manager pushes with the **same invocation it already uses** —
  `cat fullchain.pem privkey.pem | ssh -i KEY ddcertpush@host` — against a restricted
  system user whose key forces `sudo -n <bin> --cert-receive` (with `restrict`,
  optional `from=`, and a one-command sudoers rule). The receiver reads a bounded
  stdin (30 s timeout, 64 KiB cap), splits the PEM bundle, validates key-match and
  expiry, stores atomically, reloads, and prints the machine-readable status line
  `DD-CERT-RECEIVE OK changed|unchanged sha256=… notafter=… live=yes|no` /
  `DD-CERT-RECEIVE FAIL <reason>`. So this box is just one more `install_docker_cert`
  target line in the manager — no new manager code.
- **`cert mode`, `cert fetch`, `cert fetch-key`, `cert push-setup`, `cert refresh`**
  CLI subcommands; the web GUI's **Certificates** tab gains mode display, a Fetch
  card (set source + fetch-key reveal), and a Push-receiver card (paste the
  deployer's key to set it up; shows the exact push command).
- `openssh-client` added to install prerequisites (for `ssh`/`scp`/`ssh-keygen`).

## [3.19.0] - 2026-12-02
### Added
- **Certificate PUSH deploy** (`cert deploy` / menu option `d` / web GUI button) —
  this appliance can now be a deploy *target* for a central cert manager (e.g. an
  acme.sh/wildcard host), matching that deployment pattern. The manager scp's a new
  cert/key into the root-only inbox (`/etc/alerts/tls/incoming/`) and runs
  `syslog-alert-router cert deploy` over SSH; the hook installs it (same validation
  as import), reloads syslog-ng + the web GUI, and clears the inbox. Accepts
  `cert.pem`+`key.pem` or `fullchain.pem`+`privkey.pem` (plus optional `chain.pem`),
  or explicit `--cert/--key/--chain`/`--inbox`. The inbox is created on install;
  `cert status` and the GUI show when a cert is staged, and the GUI prints the exact
  scp/ssh push commands for this host.

## [3.18.0] - 2026-12-02
### Added
- **Certificates tab in the web GUI** — full parity with the `cert` CLI: shows the
  current cert (status/SAN/expiry/key-match) and installs a new one by self-signed
  regeneration, **pasting** a cert/key/chain as PEM text, import, pull (path/host,
  with optional cron), or ACME issuance. New `/api/cert` (status) and
  `/api/cert/{self-signed,import,pull,acme}` endpoints shell the same subcommands,
  writing any pasted PEM to `0600` temp files with client- and server-side PEM
  validation.
- **Paste cert/key as text** — the CLI menu gains option `t` (paste each PEM block,
  end with a line containing only `.`), and the GUI uses textareas, so you no
  longer need the cert/key files on the box first. Menu option `i` (import from
  files) now guards against blank paths.

### Changed
- `cert_reload` restarts the web GUI **out-of-band** (via `systemd-run`) so a
  cert change initiated from the GUI isn't killed mid-response; the page shows
  "reconnecting…" and auto-reloads a few seconds later.

## [3.17.0] - 2026-12-02
### Added
- **Certificate management** (`cert` command / menu option `c`) for the single TLS
  keypair shared by the **6514 syslog listener and the web GUI HTTPS**
  (`/etc/alerts/tls/{cert,key}.pem`). Four modes:
  - `cert status` — subject, SAN, issuer, expiry (with a soon-to-expire warning),
    self-signed vs CA-signed, and a key↔cert match check.
  - `cert self-signed [--cn] [--san a,b] [--days]` — regenerate the built-in pair
    with a custom CN and SANs (IPs auto-detected as `IP:`, names as `DNS:`).
  - `cert import --cert --key [--chain]` — install your own files; validates the
    key matches the cert and appends the chain into a fullchain.
  - `cert pull --cert SRC --key SRC [--chain SRC] [--cron "SCHED"]` — fetch from a
    local path or `user@host:path` (`scp`), optionally on a cron schedule.
  - `cert acme --domain --dns PROVIDER [--acme-sh]` — issue/renew via `acme.sh`
    DNS-01; registers a `cert reload-hook` so renewals reload both services.
  Every install is atomic (cert `0644`, key `0600`) and reloads syslog-ng +
  restarts the web GUI.

### Changed
- CLI main menu now accepts **`0`** (as well as `q`) to quit.
- The web GUI relay form's guided-Apprise **service dropdown is alphabetized**.

## [3.16.0] - 2026-12-02
### Added
- **12 more services in the guided Apprise URL builder**: Google Chat, Signal
  (signal-cli REST), WhatsApp, Home Assistant, httpSMS, IFTTT, Jellyfin,
  Kodi/XBMC, Mailgun, Mastodon, Notifiarr, and SMTP2Go — each with friendly fields
  and the sensitive token stored via `{secret}`. The generated URLs were verified
  against the Apprise library's own schema, and TLS variants (signals/hassios/
  jellyfins/kodis/mastodons) are selectable where applicable.

## [3.15.0] - 2026-12-02
### Added
- **WYSIWYG editor for HTML templates** (Templates tab). HTML templates now have a
  **Visual / HTML source** toggle: the visual mode is a built-in, dependency-free
  rich-text editor (bold/italic/underline, H1/H2/paragraph, bullet & numbered
  lists, links, a basic table, clear-formatting) with an **Insert {{…}}**
  placeholder dropdown. Switching modes keeps the two views in sync; text (`.txt`)
  templates stay a plain editor with the same placeholder insert. Works fully
  offline — no external editor library.

## [3.14.2] - 2026-12-02
### Fixed
- **Apprise auto-install now reports WHY it failed** instead of a bare warning. It
  tries apt (with an `apt-get update` retry), installs `python3-pip` if pip is
  missing, then pip-installs — and on failure prints the actual apt/pip output
  plus concrete fixes (no internet egress, `universe` disabled, offline `.deb`
  install, or use an internal ntfy/webhook relay). Also fixed a `set -e` issue
  where a failed apt call could abort the installer mid-step.

## [3.14.1] - 2026-12-01
### Fixed
- **Apprise relays added after install failed with "apprise not installed".** The
  library was only pulled in at install time. Now adding or editing an apprise
  relay in the web GUI installs the Apprise library automatically (apt, then pip
  fallback), there is a manual **Install Apprise library** button on the Relays
  tab, and a new `ensure-apprise` CLI command. If auto-install can't run, the
  relay still saves and the UI says how to install it.

## [3.14.0] - 2026-12-01
### Added
- **Web GUI: edit relays.** Each relay row now has an **edit** button that loads
  the relay into the form (name fixed; leave the password/token blank to keep the
  stored one), for both SMTP and apprise relays. (The CLI `relays` submenu already
  had `e`.)

### Fixed
- **Relay test/send failures now show the real reason**, not just the exception
  type — e.g. `HighTimes: apprise delivery rejected by the target — check the
  webhook/token is valid and that this host can reach the service over the
  network`, instead of `HighTimes:RuntimeError`. URLs stay redacted.

## [3.13.1] - 2026-12-01
### Fixed
- **Relay add: "invalid relay name" when using the Apprise builder.** The relay
  **Name** is a short label, separate from the URL. The builder now auto-fills the
  Name with the service (e.g. `discord`) when it's blank, the Name field is
  labeled "short label, not the URL" with a placeholder, and the form rejects a
  URL-shaped name client-side with a clear message instead of a cryptic server
  error.

## [3.13.0] - 2026-12-01
### Added
- **Guided Apprise URL builder** in the relay form (web GUI). Pick a service —
  Discord, Slack, Telegram, ntfy, Pushover, Microsoft Teams, or a generic
  JSON/form webhook — enter the friendly values (e.g. paste a Discord webhook
  URL), and it generates the correct Apprise URL and stores the secret via
  `{secret}`. Offline, no external dependencies. Raw-URL entry is still available.

### Fixed
- Clarified that a Discord webhook URL (`https://discord.com/api/webhooks/ID/TOKEN`)
  is **not** an Apprise URL; the builder converts it to `discord://ID/TOKEN`
  automatically, avoiding the confusing "invalid name" path.

## [3.12.0] - 2026-12-01
### Added
- **Web GUI: Templates tab** to edit email templates. Each template has a
  plain-text (`.txt`) and optional HTML (`.html`) body; list/create/edit/delete,
  a placeholder reference (`{{host}}`, `{{message}}`, `{{severity}}`, …), and a
  sample **Preview** (HTML rendered in a sandboxed iframe). The `generic` fallback
  can't be deleted; names and paths are sandboxed to the template dir.

### Changed
- **Add/edit Rule form: Recipient group(s) and Template are now dropdowns.**
  Recipients is a multi-select of defined groups (supports targeting several
  groups); Template is a dropdown of existing templates plus "(default / generic)".

## [3.11.0] - 2026-12-01
### Added
- **Backups: optional password encryption, delete, and import.**
  - `backup --password` encrypts the tarball with AES-256 (OpenSSL, PBKDF2) to a
    `.tar.gz.enc`; the plaintext is shredded. `restore` auto-detects `.enc` and
    asks for the password (`--password` / prompt). Passwords are passed via
    stdin/env, never on the command line; a wrong password fails before any change.
  - Web GUI (Tools): a password field on **Create backup**; per-backup **delete**
    and **download**; encrypted backups show a 🔒 and prompt for the password on
    restore; and an **Import** control to upload a `.tar.gz`/`.tar.gz.enc` from your
    browser into the backup store. Import is capped at 50 MB and refuses to
    overwrite an existing name; delete/restore/download names are sandboxed.

## [3.10.0] - 2026-12-01
### Added
- **Config backup & restore.** Back up rules, recipients, relays, templates,
  secrets and TLS (not logs or the dedup DB) to a timestamped `.tar.gz`, and
  restore from one.
  - CLI: `backup [outfile]` and `restore <file> [-y]`. Default backup location is
    `/var/backups/alerts` (mode 0600; contains secrets). Restore validates the
    tarball, snapshots the current config first, then swaps atomically with
    rollback and regenerates.
  - Menu: `b) Backup config` and `r) Restore config`.
  - Web GUI (Tools tab): create a backup, list existing backups, download one, or
    restore one (with a pre-restore snapshot taken automatically). Download/restore
    names are sandboxed to the backup dir.
  - Backups live outside `/etc/alerts`, so they survive `uninstall` (the summary
    notes where they are).

## [3.9.1] - 2026-12-01
### Added
- **Rule Test → "+ rule"**: each tested line now has a button that jumps to the
  rule editor pre-filled from that line — the message is regex-escaped into a
  literal starting point (generalize as needed) and the program is carried over.
  Handy for turning an un-matched log line straight into a new alert rule.

## [3.9.0] - 2026-12-01
### Added
- **Rule Test** screen in the web GUI (and `alert-dispatcher.py --classify`): run
  your rules against **pasted sample lines** or by **replaying a file from the
  received-log archive**, and see which rule(s) each line matches under the current
  `match_mode`, honoring host/program include+exclude filters. Non-destructive — no
  email is sent and dedup state is untouched. Results show per line the matched
  rule(s) with severity and recipients (and stop/digest flags); archive replay
  parses host + message from the `slogtime=...` archive format.

## [3.8.4] - 2026-12-01
### Changed
- **Web GUI Tools tab: the "Send test email" relay field is now a dropdown** of
  the configured relays (in failover order, each labeled with its transport), plus
  a "(default chain)" option, instead of a free-text box.

## [3.8.3] - 2026-12-01
### Fixed
- **Logs tab: host/date/file dropdowns could stay empty while live tail worked.**
  - The archive-index GET endpoints weren't wrapped in error handling, so an
    exception in `scan_index` returned a bare 500 and the dropdown-populate threw
    silently. All `/api/logs/*` GETs now return JSON on error (and log to the
    service journal), and the Logs tab shows the real reason instead of failing
    quietly, with a **↻ Reload index** button.
  - `scan_index` now reports `root`, `subpath`, file count, and — when nothing
    matches — a sample of unmatched paths, so a layout/`archive_subpath` mismatch
    is self-explaining.
  - The archive walk now prunes symlinked directories (`today`/`yesterday`) so
    they're never followed or double-counted.
  - The GUI page and API responses are now served `Cache-Control: no-store`, so a
    stale cached page can't persist an old/empty Logs view.

## [3.8.2] - 2026-12-01
### Fixed
- **Uninstall left syslog-ng still "managed" and did not purge packages.**
  - syslog-ng restore picked the *newest* `.bak.*`, but every install backs up the
    live config first, so newer backups are our own managed copies — uninstall was
    reinstating a managed config (listeners still active). It now restores the
    *oldest backup without our marker* (the genuine pre-install original), or
    removes the managed config if there is no pristine one.
  - Package purge ran as a single `apt-get purge a b c`; one unknown name (e.g.
    `python3-apprise` when apprise was pip-installed) aborted the whole command,
    leaving postfix and syslog-ng installed. It now purges each package
    individually, only if `dpkg` shows it installed, pip-uninstalls apprise when
    present, and warns if anything is still installed afterward.

## [3.8.1] - 2026-12-01
### Changed
- **`uninstall` now removes all traces by default.** Previously it kept config,
  secrets, DB, logs, and the managed `syslog-ng.conf`. It now removes the code,
  web GUI service, cron jobs, syslog-ng fragment, config (`/etc/alerts`), secrets,
  TLS, state DB, and logs; **restores** your pre-install `syslog-ng.conf` from the
  newest backup (or removes the managed one if none exists); and **reverts the
  Postfix parameters** this tool set, removing `sasl_passwd`.
  - Two irreversible/shared things are opt-in, not done by default: the
    **received-log archive** (`--purge-archive`, with a typed `DELETE` confirm) and
    **OS packages** (`--purge-packages`). `--all` does both; `--keep-config` keeps
    `/etc/alerts`; `-y/--yes` runs unattended. The interactive menu asks for each.
  - `rm -rf` is guarded against `/`, system directories, and shallow paths; the
    summary prints exactly what was kept and how to remove it.

## [3.8.0] - 2026-12-01
### Added
- **Web GUI: Logs screen** to view the syslog the appliance has **received**,
  plus the alert/sweeper logs.
  - **Browse by host / date / hour** — the archive index is built by parsing the
    configured `archive_subpath`, so it adapts to any layout and reads both plain
    and gzipped (`.log.gz`) hourly files.
  - **Live tail** of the newest received file (or the dispatcher/sweeper log),
    polling every few seconds.
  - **Search / filter** recent received logs by substring or `/regex/`, optionally
    scoped to one host.
  - Read-only and bounded (capped index, tail-only reads); paths are sandboxed to
    the archive root (no traversal), and nothing shells out.

## [3.7.2] - 2026-12-01
### Added
- **Web GUI: per-relay Test button.** Each relay row now has a `test` button
  that sends a test through that specific relay. For `apprise` relays it fires a
  test push/webhook immediately; for `smtp`/`sendmail` it prompts for a
  destination address. The result (delivered / failure detail) is shown as a
  toast. Previously relay testing was only reachable from the Tools tab.

## [3.7.1] - 2026-12-01
### Fixed
- **Web GUI: adding relays (and saving rules/groups/tools forms) did nothing.**
  Form `<input>` ids are hyphenated (`rl-name`), but the JS read them as
  underscore globals (`rl_name`), which don't exist — so every submit handler
  threw a ReferenceError and failed silently. Replaced id-named-global access
  with explicit `getElementById` helpers across all forms, added
  required-field guards and visible error toasts, and stopped chaining a regen
  after a failed save. Verified by executing the handlers against a stubbed DOM
  and by a live add through the HTTP API.

## [3.7.0] - 2026-11-30
### Added
- **Web GUI** (`alert-webui.py`, embedded in the script) with **full parity**
  with the text menu: status + recent alerts, alert rules (CRUD, reorder,
  match-mode, host/program filters), recipient groups, relays (incl. apprise),
  archive/retention settings, and tools (dry-run, test email, validate, regen,
  sweep, install). Stdlib only; edits the same YAML through the same CLIs.
  - Runs as a systemd unit (`alert-webui.service`). Manage with
    `syslog-alert-router.sh webui {enable|disable|password|config|status}` or
    menu option `w`. Config in `/etc/alerts/config/webui.yaml`.
  - **All three access modes**: LAN-open, HTTP Basic auth, or Basic auth over
    TLS (self-signed or wildcard cert). Passwords hashed with PBKDF2 in a 0600
    file; refuses to start with `auth: basic` and no password. POSTs require a
    CSRF header; the API never invokes a shell.
  - Install now also copies the CLI to `/usr/local/sbin/syslog-alert-router` so
    the GUI/service can run privileged actions (regen/install).

## [3.6.0] - 2026-11-30
### Added
- **`apprise` relay transport** — alerts can now be delivered as push/webhook
  notifications (ntfy, Discord, Slack, Teams, Pushover, Telegram, generic
  JSON/form webhooks) in addition to SMTP and sendmail, all from the one syslog
  endpoint. The router keeps all classification/dedup/digest/escalation logic;
  apprise is just another delivery leg in the failover chain.
  - Relay fields: `transport: apprise` + `urls: [...]`. Tokens stay out of
    `relays.yaml` via a `{secret}` placeholder substituted from the relay's 0600
    secret file.
  - Alert severity maps to notify type (critical→failure, high/medium→warning,
    else info).
  - Relay manager: `alert-relays.py add/edit --transport apprise --urls "..."`,
    shown in `list`; interactive add-relay menu prompts for URLs and token.
  - Installer pulls in the `apprise` library (apt, pip fallback) automatically
    when an apprise relay is configured; email-only installs stay lean.
- Mail-to-push bridges (e.g. Mailrise) need no new code: point an `smtp` relay at
  the bridge's listener.

## [3.5.1] - 2026-06-27
### Added
- **`program_exclude`** per-rule key (regex on `$PROGRAM`) to mirror `host_exclude`:
  the rule fires unless the program matches. Completes the include/exclude pair for
  both program and host. `program` (include) is now also promptable in the rule
  editor and both show in the rule list (`prog=~...` / `prog!=...`).

## [3.5.0] - 2026-06-27
### Added
- **Per-rule host filtering.** Two optional alert keys, both regex matched against
  the sending host (`$HOST`): `host` (only fire when the host matches) and
  `host_exclude` (never fire when it matches). Prompted in the rule editor, settable
  via `alert-rules.py alert-set --host/--host-exclude`, shown in the rule list as
  `host=~...` / `host!=...`, and testable with `--host` in the dry-run. Use it to,
  e.g., alert on login/logout from every host except one.

## [3.4.1] - 2026-06-27
### Changed
- **Archive defaults now reproduce the operator's existing log server exactly**,
  rather than an approximation: root `/logs`, message-time path
  `$YEAR/$MONTH/$DAY/$HOST/$HOUR-syslog.log`, `slogtime=$ISODATE host=$HOST
  $MESSAGE` template, `perm 0644`, `dir-perm 0775`, `owner/group root`,
  `log-fifo-size 10`, gzip after 1 day, delete after 90, symlinks on. The
  generated `d_net_archive` now matches the prior hand-written `remote.conf`
  (aside from syslog-ng 4.x dash-form option names).

## [3.4.0] - 2026-06-27
### Changed
- **Archive defaults are now a full log-server scheme.** When the `archive_*`
  keys are absent, the box writes
  `<root>/$R_YEAR/$R_MONTH/$R_DAY/$HOST/$R_HOUR-syslog.log` with a
  `slogtime=$ISODATE host=$HOST $MESSAGE` line format, perm 0644 / dir 0755,
  today/yesterday symlinks on, gzip after 7 days, and delete after 90 — instead
  of the previous bare flat file. Set `archive_template: default` for syslog-ng's
  native format.

### Added
- **Menu option 9, "Configure log archive + retention"** — interactively set the
  root, subpath, line template, perms, symlinks, gzip/delete retention, and
  headerless facility/priority; applies via regen on exit. (Run sweep moved to 10.)
- Generic `alert-rules.py setting KEY [VALUE]` to read/write any `settings` key.

## [3.3.0] - 2026-06-27
### Added
- **Configurable received-log archive**, so the box can reproduce a classic
  log-server layout. New `settings`: `archive_root`, `archive_subpath` (e.g.
  `$YEAR/$MONTH/$DAY/$HOST/$HOUR-syslog.log`), `archive_template` (e.g.
  `slogtime=$ISODATE host=$HOST $MESSAGE\n`), `archive_perm`, `archive_dir_perm`,
  `archive_owner`, `archive_group`, `archive_fifo_size`, and `archive_enable`.
- **Log maintenance** (`/usr/local/bin/alert-logmaint.sh` + `cron.d`), the
  equivalent of typical loglinks/logclean scripts: daily `today`/`yesterday`
  symlinks with a "DAY COMPLETE" banner appended to the previous day's files
  (`archive_symlinks`), gzip of `*.log` older than `archive_compress_after_days`
  (default 7), and removal of `*.log.gz` older than `archive_delete_after_days`
  (default 90).
- **Headerless-message tagging** via `headerless_facility` / `headerless_priority`
  applied to the network listeners (e.g. `syslog` / `emerg`).

### Notes
- Defaults keep the prior behavior (`/var/log/remote/<host>/<date>.log`, no
  symlinks); set the `archive_*` keys to match an existing scheme.

## [3.2.2] - 2026-06-27
### Added
- **Change `match_mode` from the menu.** The rule submenu now shows the active
  mode in its header (`Alert Rules (match_mode: first)`) and has an `m)` option to
  switch first/all; also `alert-rules.py match-mode [first|all]`. Other settings
  in `alerts.yaml` are preserved.
- The per-rule override (`stop`) was already shown in the rule list and in
  `s) show alert details`; the header now makes the global mode visible too.

## [3.2.1] - 2026-06-27
### Added
- **Reorder alert rules** from the rule submenu (`o`) and via
  `alert-rules.py order "NAME1,NAME2,..."`, mirroring relay ordering. Rule order
  is the evaluation order, so this controls which rule wins in `match_mode: first`
  and where a `stop` rule short-circuits in `match_mode: all`. Listed rules move
  to the front in the given order; omitted rules keep their relative order at the
  end, so partial reordering works without retyping everything.

## [3.2.0] - 2026-06-27
### Added
- **Multiple-match support.** A single log line can now fire more than one rule.
  New `settings.match_mode`:
  - `first` (default, unchanged): stop at the first matching rule, in file order.
  - `all`: fire every matching rule, each with its own recipients/relay/template
    and its own dedup signature (so no rule suppresses another).
- Per-alert **`stop: true`** flag (editable via the rule menu and
  `alert-rules.py --stop`): in `all` mode, matching this rule halts evaluation of
  later rules — firewall-style, e.g. to keep a broad catch-all from also firing.
- `test` (dry-run) now reports the match mode and shows **every** matched rule,
  not just the first.

## [3.1.3] - 2026-06-27
### Added
- Multi-choice prompts now **list the valid options inline**. When adding or
  editing an alert, the recipient-group, relay, template, and escalation-group
  prompts show what's defined (e.g. `available groups: ops, storage, security`);
  the mailtest relay prompt lists relays too. (Relay/group/alert name pickers
  already showed their lists.)

## [3.1.2] - 2026-06-27
### Added
- Dedicated **`/var/log/mail.log`** for Postfix relay activity (the managed
  syslog-ng config routes the `mail` facility there), so testing/auditing the
  SMTP relay no longer means grepping `/var/log/syslog`. Shown in `status`.

## [3.1.1] - 2026-06-27
### Added
- **Edit relay** in the relay manager (menu `e`, and `alert-relays.py edit`).
  Changes only the fields you supply and keeps the rest — so you can change a
  port or security mode without re-entering the host, user, auth, or secret.
  Previously the only way to change a relay was to re-add it under the same name
  (which required re-specifying every field).

## [3.1.0] - 2026-06-27
### Added
- **Outbound SMTP relay (smarthost).** The box now runs Postfix listening on
  **SMTP/25**, accepts mail only from **RFC 1918** clients (`mynetworks`, a
  `permit_mynetworks, reject` client restriction, and `reject_unauth_destination`
  so it is never an open relay), and forwards everything through the **default
  relay** — the first SMTP relay in the `relays.yaml` failover order. Point any
  LAN device's email at this box and it relays out via that relay.
- Postfix's smarthost (`relayhost`, TLS level, and SASL credentials) is derived
  from that relay, reusing its host/port/security and its 0600 secret (written to
  `/etc/postfix/sasl_passwd`, mode 0600). Editing relays in the relay manager
  re-syncs Postfix automatically on exit.
- `settings.smtp_relay_enable` (default true; false = sendmail only, no :25
  listener) and `settings.relay_networks` (default the RFC 1918 ranges).
- `status` now shows the SMTP relay listener and the active smarthost.

### Changed
- **Mailer is now Postfix, not msmtp.** msmtp cannot listen, which the relay role
  requires. Postfix provides `/usr/sbin/sendmail` for the box as before.
- `setup-mta` (re)configures Postfix from settings + the default relay; the
  `smarthost*` settings keys are removed (the smarthost lives in `relays.yaml`).

## [3.0.0] - 2026-06-27
Major refactor for a **dedicated log/alert appliance** (Ubuntu 24.04 /
syslog-ng 4.x). The script now owns syslog-ng instead of attaching to an
existing install, which removes the entire class of integration bugs hit in the
2.x line.

### Added
- The installer writes a **managed `syslog-ng.conf`** with its own listeners:
  `s_net` (UDP+TCP 514), `s_net_tls` (TLS 6514), and `s_local` (system+internal).
  `@version` is set from the installed syslog-ng so there is no "config too old"
  compatibility mode.
- **TLS listener** on 6514 with an auto-generated self-signed cert in
  `/etc/alerts/tls` (`peer-verify(optional-untrusted)`; drop in a CA-signed pair
  to replace). openssl added to prerequisites.
- **Per-host network archive** at `/var/log/remote/<host>/<date>.log`.
- **Listener + smarthost settings** in `alerts.yaml` (`listen_udp/tcp/tls`,
  `listen_local`, `smarthost*`) — still one source of truth.
- `msmtp` installed and configured as the system mailer (`/usr/sbin/sendmail`),
  with authenticated-smarthost support via a 0600 secret and `passwordeval`.
- The generated alert fragment references only sources defined in the base
  config, so a missing-source startup crash is structurally impossible.

### Changed
- Alert filter + dispatch path live in `conf.d/10-alert-router.conf` (was
  `alert-dispatch.conf`). `regen` rebuilds base config + fragment, then reloads.
- `status` reports listeners, base-config ownership, TLS cert, and mailer.
- `setup-mta` is msmtp-only and prompts for the smarthost password when needed.

### Removed
- Source auto-detection (`resolve_syslog_source`) and the `syslog_source`
  setting — the appliance defines its own sources.
- `disable-legacy` and the legacy `d_sendpage` handling.
- MTA-reuse heuristics and the Postfix path (msmtp only).

## [2.5.2] - 2026-06-26
### Fixed
- **Fragment hardcoded `source(net)`.** The generated log path referenced a
  source named `net`, which does not exist in most configs. syslog-ng failed to
  start with `Error resolving reference; content='source', name='net'` and
  systemd looped on it. `syslog-ng -s` (syntax check) does not resolve
  references, so it falsely reported the config valid. The generator now
  **auto-detects the network-receiving source** in your syslog-ng config,
  verifies the chosen source actually exists, and **refuses to write the
  fragment or touch syslog-ng** if it cannot resolve one — so a bad reference can
  no longer take the daemon down.

### Added
- `settings.syslog_source` in `alerts.yaml` to pin the source name explicitly
  (used when auto-detect finds zero or multiple network sources).
- `status` now shows the resolved `log source: source(NAME)` (or UNRESOLVED).
- Rule editor warns when a regex matches an empty string (e.g. a stray leading/
  trailing `|`), which would otherwise make an alert match every log line.

## [2.5.1] - 2026-06-26
### Fixed
- **Wrong control binary name.** Used `syslog-ngctl` instead of the real
  `syslog-ng-ctl` (with the dash), so the graceful reload path was never taken
  and it always fell back to systemctl.
- **False success reporting.** `regen` printed "syslog-ng reloaded" even when the
  reload/restart failed. `regen` and `install` now check the result, report the
  real outcome, and print the recent `journalctl -xeu syslog-ng` tail on failure.
- **Dangerous fallback removed.** Reload no longer escalates to a full restart on
  failure (which could take down a working daemon). Reload failures are reported;
  `install` still does an explicit, verified restart because dispatcher code
  changes require it.

## [2.5.0] - 2026-06-26
### Added
- **Alert-rule management in the menu** (and an `alert-rules.py` CLI). New
  "Manage alert rules + recipients" menu option and `rules` subcommand to
  add/edit/delete alerts and recipient groups without hand-editing YAML.
- Per-alert routing is now fully editable from the menu: each alert sets its own
  recipient group(s) **and** its own relay (single relay or a comma-separated
  failover chain), independent of other alerts and of the global relay `order`.
- Recipient-group management (add/edit/delete groups and their email lists).

### Changed
- Editing alert rules from the menu regenerates the syslog-ng filter and reloads
  automatically on exit when something changed.

## [2.4.3] - 2026-06-26
### Added
- Library version stamp (`alertlib.__version__`). `status` now reports the
  deployed library version and flags it as STALE when it does not match the
  script version, with a prompt to run `install`. This surfaces the common
  situation where the script was updated but the library on disk
  (`/usr/local/lib/alerts/alertlib.py`) was never redeployed — rebooting or
  editing relays does not update it; only `install` does.

## [2.4.2] - 2026-06-26
### Fixed
- `install` now **restarts** syslog-ng instead of only reloading it. syslog-ng
  keeps `program()` destination children running across a reload, so an updated
  dispatcher kept executing the old code in memory — which made the v2.4.1
  `From:`-header fix appear not to take effect for alerts routed through the
  long-lived dispatcher (the `From:` header still showed the global address
  while `X-Envelope-From` already used the relay's identity). Filter-only changes
  (`regen`) still use a lightweight reload.

## [2.4.1] - 2026-06-26
### Fixed
- An invalid relay name (e.g. a hostname typed into the name field) no longer
  crashes the script. The menu validates the name, shows a clear message, and
  stays open; all menu actions are now errexit-immune.
- The relay's envelope `from` is now applied to the visible `From:` header as
  well as the SMTP envelope. The message is built per relay, so a relay's
  identity is used for both header and envelope (and `sendmail` transport now
  passes `-f` for the envelope sender). Previously the `From:` header always
  showed the global address regardless of the relay's `from`.

## [2.4.0] - 2026-06-26
### Added
- **Menu-driven interface.** Running the script with no arguments now launches
  an interactive top-level menu covering install/update, relay management, test
  mail, rule dry-run, config validation, filter regeneration, MTA setup, manual
  sweep, legacy disable, and uninstall.
- `menu` and `status` subcommands. `status` reports dispatcher/sweeper presence,
  syslog-ng, generated filter, sweeper cron, local MTA, and configured relays.
- This CHANGELOG.

### Changed
- A bare invocation now opens the menu instead of running `install`. All
  non-interactive subcommands are unchanged and remain available for scripting.

## [2.3.0] - 2026-06-26
### Added
- **Auto-sudo.** Subcommands that need root re-exec the script under `sudo`
  automatically (preserving arguments, with a re-exec guard). `help`, `version`,
  `test`, and `check` run without elevation.
- **Automatic prerequisite installation** on first install: `syslog-ng`,
  `python3`, `python3-yaml`, `cron`, and `ca-certificates`, via `apt`/`dnf`/`yum`.
  Only missing packages are installed; the package manager is not invoked when
  everything is already present.

### Changed
- `preflight` installs missing prerequisites instead of aborting.

### Notes
- A mail transport is intentionally **not** auto-installed: delivery topology
  (direct vs. relay, which smarthost) cannot be guessed safely. Use the relay
  menu or `setup-mta`.

## [2.2.0] - 2026-06-25
### Added
- **Multiple mail relays** with an ordered failover chain. Sending moved into the
  dispatcher via stdlib `smtplib`; the local sendmail binary is now just one
  relay transport (the default `local` relay).
- **Per-alert relay override** via `relay:` / `relays:` in `alerts.yaml`.
- **Secured credentials.** Per-relay passwords live in `0600` files under a
  `0700` `secrets/` directory (or are fetched via a `secret_cmd`, e.g. `gpg`).
  `relays.yaml` stores only references, never passwords.
- Interactive relay manager and `alert-relays.py` CLI (list/add/del/set-order/
  check); `relays.yaml` bootstrap; `mailtest [--relay NAME]`.
- Per-relay TLS mode (`none`/`starttls`/`tls`), optional `tls_verify: false`,
  envelope `from`, and `timeout`.

### Security
- Passwords are never written to config or logs and never passed on the command
  line. Group/other-readable secret files trigger a warning.

## [2.1.0] - 2026-06-24
### Added
- MTA detection and reuse; the installer keeps an existing `/usr/sbin/sendmail`.
- Optional `setup-mta` to install a send-only MTA (msmtp relay, or postfix as a
  satellite/Internet Site).
- `mailtest ADDR` to verify the mail path end to end.

### Changed
- Filesystem layout follows the FHS: state in `/var/lib/alerts`, logs in
  `/var/log/alerts`, config under `/etc/alerts`.

## [2.0.0] - 2026-06-23
### Added
- Rewrite as a **YAML-driven framework**: `alerts.yaml`, `recipients.yaml`, and
  text + HTML templates with a generic fallback.
- **Persistent SQLite deduplication** that survives dispatcher restarts; alert
  severity; recipient groups.
- **Escalation** and **digest** handling via a cron-driven sweeper
  (`alert-sweeper.py`).
- Hardening: header/HTML injection escaping, per-line crash isolation, config
  hot-reload, validate-before-reload of the syslog-ng fragment, rotating logs,
  bounded SQLite growth (pruning).
- Coarse syslog-ng filter generated from `alerts.yaml` (single source of truth).

### Changed
- Replaced the INI rules table with YAML; split into a long-lived dispatcher
  plus a time-driven sweeper.

## [1.0.0] - 2026-06-23
### Added
- Initial installer. INI rules table (`rules.ini`), a single dispatcher fed by a
  syslog-ng `program()` destination, coarse filter generated from the rules,
  config hot-reload, in-memory deduplication and per-recipient token-bucket rate
  limiting, plus `regen`, `test`, `disable-legacy`, and `uninstall`.
