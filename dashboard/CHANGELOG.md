# Changelog

All notable changes to **docker-dashboard.sh**. Newest first.
`SCRIPT_VERSION` in the script is the authoritative version string. Versions follow `MAJOR.MINOR.PATCH`.

## v3.4.0 — 2026-12-06 — FileBot and Audiobooks without a login

### Added
- **`FILEBOT_NO_PASSWORD` and `AUDIOBOOKS_NO_PASSWORD`** (`yes`/`no`, default `no`). This is the same switch Pi-hole
  already had (`PIHOLE_NO_PASSWORD`). Apps → FileBot / Audiobooks asks "Web login WITHOUT a password", and warns
  that anyone who can reach the app can change your files.
  - **FileBot** gets each image's documented way to turn its login off: `xpra` gets `XPRA_AUTH=none`, `node`
    leaves out its opt-in `FILEBOT_NODE_AUTH`, and `jlesage` gets `WEB_AUTHENTICATION=0` with no user or password.
    `FILEBOT_EXTRA_ENV` can't switch it back on behind your back.
  - **Audiobooks** gets `ABT_WEB_AUTH=off` instead of `ABT_WEB_PASSWORD`. That needs audiobook-tagger 2.3.0, so
    apply checks the downloaded source's version. With an older pin it stops and says to pin a newer commit or set
    a password, rather than starting a container that would refuse to run.

### Changed
- **One no-password mechanism for every login that allows it** (`NOPASS_KEY`), instead of Pi-hole-only checks.
  - While a login is off, its password is not generated and the Secrets menu shows "none".
  - `--set-secret <NAME>` with `-` turns it off for `PIHOLE_PASSWORD`, `FILEBOT_WEB_PASSWORD` and
    `AUDIOBOOKS_WEB_PASSWORD`. Setting any value turns it back on.
  - Pi-hole behaves exactly as before.
- Self-test: 145 checks (6 new). They cover each FileBot variant, the Audiobooks compose, the 2.3.0 version gate
  (including 2.10.1 sorting above 2.3.0), and the vault and `--set-secret` handling. Each was mutation-checked.
  Both no-login compose files pass `docker compose config`.

## v3.3.2 — 2026-12-06 — Audiobooks pinned to audiobook-tagger 2.1.0

### Changed
- **`AUDIOBOOKS_REF_DEFAULT` is now `2e3f4a7`, audiobook-tagger 2.1.0** (was `1f90ff7`, 2.0.0). v3.3.1 put ffmpeg in
  the image, but the pinned 2.0.0 had no `convert`, so the container could not turn `.mp4` audiobooks into `.m4b`
  unless you set `AUDIOBOOKS_REF` yourself.
  - The pin was checked by downloading that commit and running it through apply's source check.
  - The next apply rebuilds the image once, because the script changed.
- Self-test: 139 checks.

## v3.3.1 — 2026-12-06 — Audiobooks: pinned, ffmpeg in the image

### Changed
- **Audiobooks is pinned.** `AUDIOBOOKS_REF_DEFAULT` was empty in v3.3.0, so apply stopped and asked for a pin.
  It is now `1f90ff7`, the commit that pushed audiobook-tagger 2.0.0, so the app works with no extra setting.
  Checked by downloading that commit and running it through the same source check apply uses.
  `AUDIOBOOKS_REF` still overrides it, e.g. with the commit that brings 2.1.0.
- **ffmpeg in the Audiobooks image.** audiobook-tagger 2.1.0 adds `convert`, which turns `.mp4` audiobooks into
  `.m4b`, because Plex treats any `.mp4` as video. Audio-only files are just renamed, but files with a video track
  or non-AAC audio need ffmpeg.
  - The Dockerfile installs it from Debian (`apt-get install --no-install-recommends ffmpeg`).
  - The image tag hashes the Dockerfile, so the next apply rebuilds the image once.
- 2.1.0 also brings a folder browser in the web UI: drill down Author / Series / Book, see each file's tags, and
  run, inspect or look up any folder or book. The docs describe it.
- Self-test: 139 checks. The source test now checks that the built-in pin is a full commit hash and is used when
  `AUDIOBOOKS_REF` is empty, and the Dockerfile test checks for ffmpeg.

## v3.3.0 — 2026-12-06 — Audiobooks app; one share table for every file app

### Added
- **Audiobooks** (*optional, off*): the web UI of audiobook-tagger 2.0.0 (`audiobook-tagger.py serve`) as a managed
  app, next to FileBot. It covers the review queue, jobs with cancel, organize/rename, rollback and settings.
  - **Address:** proxy name `audiobooks` (`https://audiobooks.<domain>`). It gets direct port `8585`
    (`AUDIOBOOKS_WEB_PORT`) when there's no proxy name, the same fallback FileBot got in v3.2.0.
  - **Login:** one password, `AUDIOBOOKS_WEB_PASSWORD`, generated into the vault and passed to the container as
    `ABT_WEB_PASSWORD`.
  - **Libraries:** they use the FileBot/netboot share framework (Apps → **B**, `--audiobooks-shares`,
    `--audiobooks-add-share`).
    - The first share mounts at `/library`, more at `/library2`, `/library3`, ...
    - Host folders work too.
    - The mounted paths are handed over as `ABT_LIBRARY_ROOTS`, so each one is a library in the web UI. Shares
      are still managed here.
    - SMB login is `AUDIOBOOKS_SMB_*`, password `AUDIOBOOKS_SMB_PASSWORD`. As with the other apps, Docker mounts
      the shares as cifs volumes: the container gets no `SYS_ADMIN` and mounts nothing itself.
  - **Runs as** `AUDIOBOOKS_UID`/`AUDIOBOOKS_GID`. Settings, backups, logs, reports and the review queue live in
    `./config` (`ABT_CONFIG_DIR=/config`).
- **Image built on this host:**
  - **Source:** `audiobook-tagger.py` from `netgeek1/scripts` at a pinned commit (`AUDIOBOOKS_REF_DEFAULT`, like
    `INTERNET_PI_REF`), with `AUDIOBOOKS_REF` to change the pin and `AUDIOBOOKS_SOURCE` to build from a local copy.
  - **Check:** the file is only used if it is a Python script with `__version__` and `do_serve` (2.0.0+).
  - **Dockerfile:** `python:3.12-slim` + mutagen, certifi, rapidfuzz, PyYAML, Pillow; `CMD serve`; a `/healthz`
    health check.
  - **Tag:** a hash of the Dockerfile and the script. A new pin or a changed local copy therefore builds a new
    image on apply (and the old tag is removed), and an unchanged one is reused.
  - **`--update-all`** re-fetches when the pin changed and rebuilds with `build --pull` for a fresh base image.
  - **No pin yet:** apply stops with a clear message instead of guessing.
- **Export/import** carry Audiobooks: its settings, both secrets and `./config`. Host folders it uses are noted,
  not copied.
- **QUICKSTART.md:** a short first-install walkthrough.
- Self-test: 139 checks (11 new).
  - Mounts parsing, numbered extra libraries, cifs options, compose with an SMB share plus a local folder, YAML
    validity.
  - The no-domain direct port, the nginx upstream, comma escaping of the SMB password.
  - The pinned/local source handling, re-download on a new pin, and refusing a pre-2.0 script.
  - The new tests were mutation-checked: breaking the code they cover makes them fail.

### Changed
- **The share code has one table instead of per-app `case` statements.** `share_names`, `share_first`,
  `share_placeholder`, `share_title`, the "where it's mounted" hint, the base for numbered extra shares, the
  container that `share_recover` restarts, the SMB-password comma escaping and the apply-time
  `share_refresh_volumes` now read `SHARE_APPS` / `SHARE_*`. Adding Audiobooks was one row. Behaviour for FileBot
  and netboot.xyz is unchanged: all 128 existing self-tests pass on the table before Audiobooks was added.
- `pull` during apply and update-all passes `--ignore-buildable`, so a locally built image is never looked up on a
  registry. The other apps have nothing buildable, so nothing changes for them.
- Header author line: "netgeek1 & Claude (Anthropic)".

## v3.2.0 — 2026-11-10 — Pi-hole back to HTTP; netboot.xyz/FileBot reachable without a domain

### Removed
- **Pi-hole direct HTTPS** (v3.0.0–v3.1.0). It didn't work reliably, so Pi-hole's direct port is plain HTTP again
  (`PIHOLE_WEB_PORT`, 8081). The proxy name (`https://pihole.<domain>`) is unaffected.
  - `PIHOLE_HTTPS_PORT` is ignored, the 443 mapping and TLS settings are gone from Pi-hole's compose file, and
    the certificate copy `etc-pihole/dd-tls.pem` is deleted on the next apply.
  - Certificate refresh and push no longer restart Pi-hole.

### Fixed
- **netboot.xyz had no card and no web UI on a host without a domain.** With `NETBOOT_ACCESS=proxy-auth` (the
  default) it was only reachable by its proxy name, and without a domain there is none. Now it falls back to
  `direct` (`http://<host>:3000`) whenever there's no proxy name or no proxy.
- **FileBot**, for the same reason, gets its variant's own port as a direct port when there's no proxy name and
  `FILEBOT_WEB_PORT` is empty.
- Self-test: 128 checks.

## v3.1.0 — 2026-11-10 — URL and port overview; Pi-hole HTTPS checked

### Added
- **`--urls`** (or `--ports`; menu **R**): for the proxy, every app, custom app and link, it shows the proxy name
  (with "login" where nginx asks for one), the direct link, and every published host port with its purpose. That
  includes netboot.xyz's TFTP (69/udp), assets and web UI ports. Each port is marked listening or not listening on
  this host.

### Fixed
- Pi-hole direct HTTPS could be reported as set up while it didn't work.
  - Apply now checks that the HTTPS port serves this host's certificate. It reports OK, nothing answering, or a
    different certificate (Pi-hole's own), each with the command to look further.
  - The owner of the certificate file is asked from the container (`id pihole`), falling back to `pihole.toml`'s
    owner, then 1000:1000. The first start waits up to 60 s for Pi-hole's config before fixing the owner.
- Self-test: 129 checks.

## v3.0.0 — 2026-11-10 — Dashboard modes, Pi-hole direct HTTPS, netboot.xyz

### Added
- **`DASH_MODE`**, asked at install (Settings → Page):
  - `full`: proxy and landing page, as before.
  - `proxy`: app names behind nginx, no landing page; unknown names and the bare IP get a 404.
  - `none`: no nginx at all. The proxy container is removed and 80/443 are free. Apps are on their direct ports,
    the status checks use the direct links, and Pi-hole's app-name records are emptied. Apply warns about apps
    without a direct port.
- **Pi-hole direct HTTPS** on `PIHOLE_HTTPS_PORT` (default 8444). FTL serves it with this host's certificate,
  written as key + chain to `etc-pihole/dd-tls.pem`. After the first start the file is given FTL's owner, and
  Pi-hole restarts once. Certificate renewals (refresh or push) restart Pi-hole to load the new one. The direct
  link on the page prefers HTTPS. Export carries over an old host's 443 mapping.
- **netboot.xyz** (official `ghcr.io/netbootxyz/netbootxyz`; the linuxserver.io image has been deprecated since May
  2025):
  - TFTP on 69/udp with `--tftp-single-port`, an assets web server (8080), and the web UI on 3000.
  - **Web UI access** (`NETBOOT_ACCESS`): `proxy-auth` (default, nginx basic auth with a vault password), `proxy`,
    or `direct`. Without the proxy it is always `direct`, on 3000, or 3001 when MeshCentral uses 3000.
  - **Assets on SMB**, the same way as FileBot: Apps → N, `--netboot-shares`, `--netboot-add-share`, with its own
    login.
  - The DHCP settings to use (next-server and boot files, plus the OPNsense path) are printed on first setup and
    in the summary.
- `GUACAMOLE_HTTP_PORT`: an optional direct port for Guacamole, e.g. for `DASH_MODE=none`.

### Changed
- The FileBot share code is now generic (`share_*` functions with a per-app prefix). FileBot and netboot.xyz each
  have their own mounts, SMB login, test mount, volume refresh and boot recovery.
- The install summary lists each app's address: the proxy name and the direct link.
- Major version: `DASH_MODE` changes which containers and ports exist. Existing installs keep `full`.
- Self-test: 128 checks.

## v2.12.0 — 2026-11-08 — Mount SMB shares for FileBot from the menu

### Added
- **Apps → F** (also `--filebot-shares`): FileBot's folders and SMB shares, managed from a menu.
  - **Add an SMB share:** asks for the server (checked on port 445 straight away), the share (spaces are fine), an
    optional sub-folder, and where FileBot sees it (`/volume1` first), then offers a read-only test mount.
  - Add a host folder, remove an entry, set the SMB login (user / domain / password into the vault / version /
    options), test all shares, or edit the list as text.
- `--filebot-add-share 'volume1=//server/share[/sub]'` adds a share without the menu.
- **Turning FileBot on** (Apps → T, or during install) goes straight into its setup, including the shares. They were
  previously hidden behind "review per-app settings" and a raw `NAME=SOURCE` text prompt.
- Share and folder names may contain spaces (`//nas/My Media`). Container paths still can't, and commas and quotes
  are refused.
- `DD_TERM_PROBE=0` skips the terminal UTF-8 check, which reads the terminal's reply and could eat scripted input.
- Self-test: 118 checks.

## v2.11.1 — 2026-11-08 — Progress bars in non-UTF-8 terminals

### Fixed
- Image pulls scrolled again, showing `â £¿` instead of spinners and bars, for example on the 1.1 GB FileBot image.
  - **Cause:** the terminal wasn't decoding UTF-8. Compose draws its progress with braille characters and pads each
    line to the full terminal width. Shown as 2-3 characters each, every line wrapped, so the in-place redraw
    landed one line lower each time.
  - **Fix:** at the start of an interactive run, the script asks the terminal where the cursor ends up after one
    3-byte character. If the terminal isn't UTF-8, Docker Compose runs with `--progress plain` and the script says
    how to fix the terminal (PuTTY: Window → Translation → UTF-8). UTF-8 terminals keep the in-place progress.
- All compose calls go through one wrapper (`dcompose`).
- Self-test: 114 checks.

## v2.11.0 — 2026-11-08 — FileBot uses the official image

### Changed
- FileBot now defaults to the **official `rednoah/filebot:xpra`** image: the FileBot desktop in the browser,
  protected by an xpra password from the vault. `FILEBOT_VARIANT` picks the image:
  - `xpra` (default)
  - `node`: the official amc web UI. Basic auth; the root redirects to `/filebot/`.
  - `jlesage`: the previous community image, unchanged.
- The image follows the variant. `FILEBOT_IMAGE` now only pins a tag; an empty value or another variant's default
  means "this variant's default".
- **Official images:** data is in `/opt/stacks/filebot/data` (license: `data/filebot/license.txt`). Media goes to
  `/volume1`, which `FILEBOT_MOUNTS` now accepts as `volume1=...`; the new default is `volume1=./media`. The images
  run as `PUID`/`PGID`.
- **v2.10.0 defaults migrate automatically** when the variant isn't `jlesage`: `storage=./storage` and the
  jlesage-only extra env.
- SMB shares, the pre-start checks, boot recovery, and one app not blocking the others all work the same for every
  variant.
- Self-test: 113 checks.

## v2.10.0 — 2026-11-08 — FileBot with SMB shares; one app can't block the rest

### Added
- **FileBot** (`jlesage/filebot`, optional, off by default) at `https://filebot.<domain>`.
  - **Login:** a web login with a vault-generated password. HTTPS inside the container, so the login works without
    "allow insecure"; the proxy talks TLS to it, and VNC is off.
  - **Folders** (`FILEBOT_MOUNTS`): SMB shares (`//server/share[/sub]`), host folders, or folders in the app's
    directory.
  - **SMB shares** are Docker `cifs` volumes. The password comes from the vault, with commas escaped. The server
    name is resolved to an address for the kernel client. Version and extra options are settings.
  - **Before starting**, apply checks each share: the name resolves, port 445 answers, and a read-only test mount
    with the same options works. Failures name the share and the reason.
  - **Changed SMB settings or password** stop FileBot and recreate only its share mounts. Docker keeps a volume's
    options from when it was created.
  - **Boot recovery:** when the NAS wasn't up at boot (Docker doesn't retry a failed mount), the health run starts
    FileBot again. It doesn't when FileBot was stopped on purpose.
  - The FileBot license (`.psm`) goes in `/opt/stacks/filebot/config/`.

### Changed
- **One app failing no longer stops apply.** Each built-in app now starts on its own, like custom apps already
  did. A failure is reported and the remaining apps, custom apps and the proxy still start. Apply ends with a list
  of what didn't start and exits non-zero. `--change-ip` and the install summary still run.
- Self-test: 109 checks.

## v2.9.0 — 2026-11-07 — Status dots look names up in Pi-hole

### Changed
- Status checks for custom links and external sites now resolve names via **Pi-hole first**, then the host's DNS.
  Names that exist only in Pi-hole's local DNS, which the clients use but the host doesn't, used to show red.
  `HEALTH_DNS='host'` (Settings → Health) restores host-only lookups.
- `bind9-dnsutils` (`dig`) joins the base packages. Without it, or with Pi-hole stopped, the host's DNS is used.
- README: a new **Status dots** section explains how links are checked.
- Self-test: 102 checks.

## v2.8.0 — 2026-11-07 — Pi-hole hostname and dnsmasq options

### Added
- **Pi-hole's hostname is its proxy name** (`pihole.<domain>`, or `pihole` without a domain), instead of the
  container ID.
- **Pi-hole answers its own name and `pi.hole` with the host address**, via `FTLCONF_dns_reply_host_force4`/`_IPv4`.
  Pi-hole answers those names with the interface a query arrived on. Inside Docker that is the container's internal
  IP, so making the hostname the proxy name would otherwise send clients to an address they can't reach.
  `--change-ip` keeps it current.
- **`PIHOLE_DNSMASQ_LINES`** (Apps → Pi-hole), passed as `FTLCONF_misc_dnsmasq_lines`. It defaults to
  `dns-forward-max=5096;min-cache-ttl=300`, which avoids "Maximum number of concurrent DNS queries reached
  (max: 150)". Existing installs get it on the next apply.
- Any of these can be overridden by setting the same `FTLCONF_*` key in `PIHOLE_EXTRA_ENV`.
- Self-test: 98 checks.

## v2.7.0 — 2026-11-01 — Sites on other machines

### Added
- **External sites** (`KIND='site'` in `app.conf`). A web UI on another machine, such as a firewall, NAS, switch or
  printer, gets its own name under the domain, the wildcard certificate, a card with a status dot, and an entry in
  the Pi-hole/DNS list.
  - Add one from the menu (**Apps → C → W**) or with `--add-site 'name|https://host[:port]/|Title|Description'`,
    which applies straight away. Both first check that this host can reach the address.
  - Absolute redirects from the device to its own address are rewritten back to the proxy name.
  - `HOST_HEADER='upstream'` sends the device its own host/IP for UIs that reject unknown names. The README covers
    the device-side alternative, e.g. OPNsense Alternate Hostnames.
  - Nothing runs here. Update-all and the update check skip sites, and Remove deletes only the `app.conf`.
- Self-test: 94 checks.

## v2.6.6 — 2026-11-01 — Locally built images in the update check

### Fixed
- A custom app built on this host (e.g. `switch-dashboard:3.0.0`) showed `UPDATE AVAILABLE (newer local image)`
  while it was running that very build.
  - **Cause:** with the containerd store, the container records a digest of a local build that `docker image
    inspect` doesn't answer to, so there was nothing to compare and the check assumed a change.
  - **Fix:** in that case the check compares times. If the tag's image was built after the container was created,
    it reports an update; if it was built before, the container is running it.
- Self-test: 90 checks.

## v2.6.5 — 2026-11-01 — False "UPDATE AVAILABLE" with the containerd image store

### Fixed
- "Check for updates" kept reporting `UPDATE AVAILABLE` for some containers, such as `nginx:stable-alpine` and
  `postgres:17`, even right after update-all. Docker Compose correctly left them running.
  - **Cause:** with the containerd image store (the Docker 29 default), an image can be known by several IDs. A tag
    whose index was re-pushed upstream gets a new ID, even when the image for your platform is byte-for-byte the
    same. Seen on Engine 29.9.2 / Compose v5.6.1: the IDs differed, but the layers were identical.
  - **Fix:** when the IDs differ, the check now compares what actually runs (layers + image config). It reports an
    update only when those differ, or when the old image can no longer be inspected.
- Self-test: 88 checks.

## v2.6.4 — 2026-11-01 — Update hint

### Fixed
- After it finds newer images, "Check for updates" now points to menu 6 (Update ALL containers). It used to say
  menu 5, which is Apply.

## v2.6.3 — 2026-11-01 — Change IP from the menu

### Added
- Main menu **P**: change the host IP address. This is the same as `--change-ip`. The menu shows where the names
  point now and the machine's current address.
- Settings → Page points to **P** when you're moving the host, since editing `HOST_ADDR` there doesn't rewrite saved
  links.

## v2.6.2 — 2026-10-31 — Pi-hole card click without a password

### Fixed
- With no password, clicking the Pi-hole card gave 403 "Oops! Access denied", while typing the address worked.
  - **Cause:** a click from `dashboard.<domain>` arrives marked `Sec-Fetch-Site: same-site`, and a passwordless
    Pi-hole (FTL v6.8+) refuses that.
  - **Fix:** the Pi-hole proxy now passes `GET`/`HEAD` page loads marked `same-site` as `same-origin`. `POST`s,
    cross-site requests and everything else reach Pi-hole unchanged. Verified with a header-echo upstream.
- Self-test: 84 checks.

## v2.6.1 — 2026-10-30 — Pi-hole without a password behind the proxy

### Fixed
- With no password, Pi-hole answered `https://pihole.<domain>/` with 403 "Oops! Access denied". Since FTL v6.8, a
  passwordless Pi-hole refuses Host names it doesn't recognise, and the proxy's name isn't one of them.
  No-password mode now also sets `FTLCONF_webserver_domain` to the proxy name, unless `PIHOLE_EXTRA_ENV` sets it.
- README: what that check is for, and that a password remains the safer choice.
- Self-test: 83 checks.

## v2.6.0 — 2026-10-30 — Change the IP, view passwords, Pi-hole without a password

### Added
- **`--change-ip NEW_IP`**: points every name, the page's links, the Pi-hole records and the self-signed certificate
  at a new host address, then applies.
  - It also rewrites the old address in custom links and in custom apps' `FALLBACK_URL`/`UPSTREAM_URL`, matching
    whole addresses only.
  - It ends with a checklist of what it can't change: the machine's network settings, DHCP DNS option, other DNS
    servers, firewall rules, and the OPNsense deployer.
  - It lists app files that still mention the old address, without editing them.
- **`--show-secret NAME`** prints one stored password. **`--set-secret NAME`** changes one: prompted, or the first
  line of stdin; empty generates a new one.
- **Pi-hole with no web password**:
  - Enter `-` for `PIHOLE_PASSWORD` (menu K → C, or `--set-secret`), or set `PIHOLE_NO_PASSWORD=yes` in Apps →
    Pi-hole.
  - The container gets `FTLCONF_webserver_api_password: ''`, Pi-hole's documented "no password" value, so it
    survives restarts.
- The Secrets screen shows `none` and `not managed` (Pi-hole's own `pihole.toml` password) states, and offers to
  apply after a Pi-hole or Guacamole change.
- README: how to view and change passwords, and how to change the host's IP address.
- Self-test: 82 checks.

## v2.5.1 — 2026-10-28 — Guacamole import restore

### Fixed
- An import could fail with `pg_restore: type "guacamole_connection_group_type" already exists`, or worse, skip the
  imported database without failing and start Guacamole with the stock schema. There were two causes:
  - An `init/initdb.sql`, left by an earlier fresh install or attempt, was still in the folder. PostgreSQL runs it
    on first start, so the stock schema was created alongside the restore.
  - The readiness check asked over the socket. While the postgres entrypoint runs the init scripts, its temporary
    server answers only there, so the restore started in the middle of that run.
- With a dump pending and no database yet, `init/initdb.sql` is now set aside (to `.restore/initdb.sql.not-used`).
- Readiness is now checked over TCP, which only the real server answers.
- If the database holds only a stock or half-restored schema (no connections, no connection groups, no users other
  than `guacadmin`), it is cleared before the restore. A database with real data is still never overwritten.
- `pg_restore` runs in a single transaction, so a failure leaves an empty database and the next run can simply retry.

## v2.5.0 — 2026-10-28 — Certificate push mode

### Added
- **`CERT_MODE=push`**: another machine pushes the certificate over SSH when it renews, such as the OPNsense
  `install_wildcard_cert_api.sh` deployer. Unlike `fetch`, the new certificate is live within seconds, and the
  pushing side gets a pass/fail answer.
  - `--cert-receive` reads the chain and key (PEM) on stdin, validates them like every other mode, stores them in
    `/etc/docker-dashboard/certs-pushed/`, reloads nginx and waits until the proxy serves the new certificate.
    The last line is machine-readable: `DD-CERT-RECEIVE OK changed|unchanged sha256=… notafter=… live=yes|no`, or
    `DD-CERT-RECEIVE FAIL <reason>`.
  - The read is capped (64 KB, 30 s), so a stalled or wrong client can't hold the lock. A push waits up to 5 minutes
    for a running menu or apply instead of failing.
  - `--cert-push-setup [PUBKEY_FILE|-]` (Certificate menu → 4) creates the push user (`CERT_PUSH_USER`, default
    `ddcertpush`), an `authorized_keys` line restricted to that one command (`restrict`, optional `from=` from
    `CERT_PUSH_FROM`), and a sudoers rule for that exact command, checked with `visudo`.
  - Until the first push, the proxy serves a temporary self-signed certificate.
- Self-test: 79 checks.

### Fixed
- A new certificate could stay unserved after `--apply`. Apply skipped the nginx reload whenever it rewrote the
  compose file, on the assumption that compose would recreate the container. A rewrite that compose sees as no
  change leaves the old container running with the old certificate. Apply now compares the container ID before and
  after, and reloads whenever it's the same container.
- `--cert-refresh` trusted its own record of the last reload. It now asks the proxy which certificate it is serving,
  so a missed reload is repaired by the next refresh.

### Notes
- The push user's password field is `*`, not `!`. With `UsePAM no`, sshd refuses key logins to `!` (locked) accounts.

## v2.4.1 — 2026-10-26 — Speedtest health check

### Fixed
- The speedtest exporter showed `unhealthy` while working. Its image checks `http://localhost:9798/`, but the
  exporter listens on IPv4 only, so the check fails wherever `localhost` resolves to `::1` first. The monitoring app
  now probes `http://127.0.0.1:9798/`; a stopped or broken exporter still fails the check.
- Self-test: 73 checks.

## v2.4.0 — 2026-10-26 — Add any running container

### Added
- **Add a container that's already running** (Apps → C → D): lists every running container that docker-dashboard
  doesn't run or proxy yet, from any folder, compose or `docker run`. The menu shows them as "running, not added".
  - The chosen one is set up as started by its own script. Its folder under `custom/` holds only an `app.conf`, and
    its files stay where they are.
  - The container port and HTTPS are pre-filled from the container.
- `CONTAINER` in `app.conf` lets you proxy a single `docker run` container instead of a compose project.
- Self-test: 72 checks.

### Fixed
- Update-all warned about a custom app started by its own script a second time, in the compose-project pass.
  `producer | grep -q` reports failure under `pipefail` when grep exits early, so the membership checks now
  capture the list first.
- Update-all no longer passes a registered `docker run` custom app to Watchtower; its own script updates it.
- Records with empty fields (docker-run containers have no compose labels) use the 0x1f separator, so `read`
  doesn't shift fields.

## v2.3.0 — 2026-10-26 — Apps started by their own script

### Added
- **Custom apps started by their own script** (`MANAGED='no'`): docker-dashboard adds the proxy name, card, DNS
  entry and health checks, and attaches to the running container.
  - It never starts, stops, pulls or rebuilds the app; its own installer keeps doing that.
  - Update-all reports it once and skips it. A delegate can run its installer instead.
  - Remove only takes it off the proxy.
- **Set up a folder** (F) detects an app already running from that folder under its own compose project and offers
  this mode (recommended), or handing it over to docker-dashboard under the same project, so no second copy starts.
- `PROJECT` in `app.conf` uses an existing compose project name instead of `dd-c-<name>`.
- Self-test: 70 checks.

### Fixed
- Setting up a folder whose compose file needs variables or secrets supplied by its installer exited the script.
  The setup now finds the services from the running containers, and `docker compose config` errors are shown with
  a hint instead.
- Errors inside the Custom apps menu return to the menu instead of ending the script.

## v2.2.2 — 2026-10-26 — Remove options for custom apps

### Changed
- **Remove** (Apps → C → R) now offers three levels:
  - *unregister only*: off the proxy, page and DNS list; containers keep running and the folder is untouched
  - *stop + unregister*: containers removed, folder and data kept
  - *delete everything*: still needs `DELETE-APP`
- An unregistered folder shows as "not set up yet" and can be set up again with F.

## v2.2.1 — 2026-10-26 — Custom app fixes

### Fixed
- A custom app whose `docker compose up` failed was reported as `[ OK ] ... is up`. Errors weren't being caught in
  that step. Each step is now checked, the proxied service must actually be running, and failures are reported
  while the other apps still start.
- Custom apps accept `docker-compose.yml`, `docker-compose.yaml` and `compose.yml`, as well as `compose.yaml`.

### Added
- **Set up a folder already in custom/** (Apps → C → F): for project folders another installer put there, built
  from source or not. The menu lists such folders as "not set up yet".
- Custom apps with a `build:` section are built on first apply. Update-all rebuilds them against a fresh base image,
  and falls back to the local base if it can't be pulled.
- "Make one from an image" warns when the image isn't on the host and points source-built apps to the folder setup.
- Self-test: 67 checks.

## v2.2.0 — 2026-10-26 — Custom apps and host health

### Added
- **Custom apps** live in `/opt/stacks/custom/<name>/` (`compose.yaml` + `app.conf`). Each one gets:
  - its own proxy name and the certificate
  - a card with a status dot, a place in the DNS list and the port check
  - update-all and export/import
- Custom apps are added from **Apps → C** (from an existing compose file or from an image) or by hand. Your compose
  file is never modified: the container is attached to the proxy network after each start, and re-attached by the
  health run if it was recreated elsewhere.
- `UPSTREAM_URL` covers host-networking apps. Names must be unique, and one broken custom app is skipped without
  blocking the rest.
- **Host panel** on the page: CPU (busy %, load per core), memory, swap, each filesystem, uptime, and containers
  (listing unhealthy, restarting and failed ones).
  - Values show OK / HIGH / CRITICAL against thresholds you set.
  - The data is collected by the existing health timer and needs no agent.
- `--host` (menu H) prints the same in the terminal. `--custom-apps` opens the custom apps menu.
- Self-test: 65 checks.

## v2.1.1 — 2026-10-26 — Progress output

### Fixed
- Image pulls and apt output scrolled line by line instead of updating in place. Commands now write straight to the
  terminal when there is one. The run log records each command and its exit code, and timer runs, which have no
  terminal, still log the full output.

## v2.1.0 — 2026-10-26 — Host preparation

### Added
- **Host preparation** runs during install, after the settings and before anything is written:
  - It installs the base packages (`ca-certificates curl gnupg openssl iproute2 ...`) as `docker-base-install.sh`
    does.
  - It checks disk space (30 GiB with Greenbone), RAM for Greenbone, NTP sync, a DHCP-leased address on a DNS
    server, host DNS, and Docker Hub reachability.
- **Port 53 freed automatically** when Pi-hole is on and systemd-resolved's stub listener holds it.
  - Only the stub listener is turned off. `/etc/resolv.conf` is pointed at resolved's upstream list, so the host
    keeps resolving.
  - If host DNS breaks, the change is rolled back.
  - The original is recorded and restored on uninstall.
  - This also runs on `--apply`.
- Self-test: 52 checks (stub freed/restored, rollback on DNS failure).

### Changed
- The install checks ports before any import data is written, and checks them once per run.

## v2.0.0 — 2026-10-26 — All-in-one installer, reverse proxy, migration

### Added
- **App catalog**, each app as its own compose project (`dd-<app>`) under `/opt/stacks/<app>`, with data alongside:
  - Pi-hole
  - Portainer CE
  - internet monitoring (Grafana, Prometheus, node, blackbox and speedtest exporters)
  - Guacamole on PostgreSQL 17
  - MeshCentral
  - Greenbone/OpenVAS (optional, off by default; uses Greenbone's own compose file plus an override)
- **Reverse proxy:** each app endpoint gets `https://<name>.<domain>`.
  - Upstreams resolve per request through Docker DNS, so a stopped app returns 502 without breaking nginx.
  - Websockets, TLS upstreams, unbuffered streaming and large uploads are handled per app.
  - Pi-hole `/` redirects to `/admin/`.
  - Guacamole's legacy `:8443` keeps working.
  - Direct ports stay published as fallbacks and can be blanked per app.
- **Certificates:**
  - Modes: `selfsigned` (adds `*.<domain>`), `custom` (watched by a systemd path unit), and `fetch` (daily `scp`
    from another host, e.g. OPNsense acme.sh, with its own SSH key).
  - Key match, expiry and name coverage are checked before deploying, and a bad certificate is refused.
- **DNS:**
  - `--dns-records` lists every name, with Windows DNS PowerShell lines.
  - Pi-hole answers the names itself through `etc-pihole/hosts/docker-dashboard.list`, without touching your
    records.
- **Migration:**
  - `--export` runs on the old host using only `docker`/`tar`/`openssl`, so it works with Docker 20.10 and
    `docker-compose` v1. It recognises apps by image and reads their real settings.
  - Data is captured consistently: apps are stopped briefly and restarted, Guacamole is captured with `pg_dump`, and
    MeshCentral data is copied out even from inside a container. The result is one AES-256 bundle.
  - `--import` (with `--install`) restores data with numeric ownership, restores the Guacamole database, and applies
    the Guacamole 1.6 schema upgrade.
  - Options: `--no-metrics`, `--leave-stopped`, `--passphrase-file`. Import has an `OVERWRITE` gate that stops the
    apps first.
- **Encrypted vault** for app passwords (systemd-creds/TPM2 or openssl, same scheme as mediastack-installer).
  Passwords are passed to compose at run time and never written to compose files. The Secrets menu changes the
  Guacamole DB password in PostgreSQL as well.
- Update-all updates managed apps and the dashboard first, with secrets. Other projects and `docker run` containers
  are handled as before.
- Apps menu (on/off, images, names, ports), Secrets menu, Certificate menu, `--gvm-password`, `--cert-refresh`,
  `--cert-fetch-key`.
- The page shows each app's direct-port fallback under its link.
- Port check covers every app port (TCP and UDP 53) and explains systemd-resolved on Ubuntu.
- Self-test: 50 checks.

### Changed
- The page groups app links under **Apps**. Custom links keep their own groups (default group: `Links`).
- Uninstall also removes managed app containers and the proxy network. App data is kept unless `DELETE-DATA` is
  typed.
- Health checks reach the app names through the local proxy, so they work before DNS records exist.

### Fixed
- Endpoint records use `|`, not tabs. `read` collapses repeated tabs, which shifted empty fields.

### Companion: docker-inventory.sh v1.0.1
- Compose v1 records config files relative to the project folder. Those files are now found and included.

## v1.0.0 — 2026-10-25 — Initial release

### Added
- **Landing page** on the host's ports 80/443, served by an nginx container (`docker-dashboard`):
  - HTTP redirects to HTTPS, keeping the path; a non-443 HTTPS port is kept in the redirect.
  - Links are grouped and filterable, in light and dark themes, and work at phone width.
  - The page loads nothing from the internet. Its content comes from `services.json`, so editing the services list
    never touches the page or nginx.
- **Services list** in `/etc/docker-dashboard/services.conf` (`group | name | url | description`), managed from the
  Services menu (add, edit, remove, move, detect) or the CLI (`--add-service`, `--remove-service`,
  `--list-services`). Changes publish to the running page immediately.
- **Detection** of web endpoints published by running containers:
  - Each published TCP port is probed for HTTPS, then HTTP.
  - Common images get friendly names, and Pi-hole gets its `/admin/` path.
  - `--rm` containers and the dashboard's own ports are skipped.
  - Host-network containers are listed for manual entry.
- **Health checks** run host-side from a systemd timer every N minutes and write `status.json`, so the page's status
  dots work for `http://` services too. A browser on an HTTPS page cannot probe those (mixed content).
- **TLS**: a self-signed certificate (IP + hostname SANs, plus extra names) that is regenerated when names change or
  expiry is under 30 days. Alternatively, a custom certificate (e.g. an acme.sh wildcard), checked for key match and
  expiry.
- **File share** (optional): a read-only folder at `/files/`.
  - The page lists the files with copy-ready `curl` commands.
  - Downloads also work over plain HTTP for targets without TLS.
  - Dotfiles are never served.
- **Update all containers** (`--update-all`, menu 5):
  - Compose projects are pulled and brought up from their own folder and compose files. One unpullable (local or
    private) image does not block the rest of its project.
  - A project whose `docker compose config` fails is skipped with guidance. This is usually because an installer
    supplies its variables or secrets.
  - **Delegates** (`project=command`) hand a project to its own installer. `mediastack-installer` is detected
    automatically.
  - Standalone `docker run` containers are recreated with their original settings by a one-shot run of the
    maintained Watchtower fork (`nickfedor/watchtower`). If the pull fails, a local copy is used.
  - `--rm` containers (such as the temporary `web` file server) are never touched. An exclusion list applies too.
  - Dangling images are pruned, and the run ends with a summary of which containers actually changed.
  - The exit status is non-zero when anything failed, for the timer.
- `--check-updates` (menu 6): pulls newer images and reports which containers are behind, without restarting
  anything.
- **Scheduled updates** (off, daily or weekly at a set time) as a systemd timer, with `Persistent=true` so a missed
  run happens at next boot.
- **Port check** before every apply: names the container or process holding 80/443, with the exact fix (the
  compose file to edit, or `docker run -p`, or Pi-hole's `FTLCONF_webserver_port` for host networking).
- Safety:
  - `nginx -t` validates in a throwaway container before the running dashboard is touched.
  - Writes are atomic and only happen when content changed. nginx is reloaded and systemd `daemon-reload` runs only
    when needed.
  - Dry-run mode is available everywhere.
  - Uninstall requires typing `UNINSTALL`, and the shared files folder is never deleted.
- Docker Engine install based on `docker-base-install.sh` (Ubuntu/Debian, conflicting distro packages handled),
  with an optional add of the invoking user to the `docker` group.
- Menu and CLI equivalents, per-run logs in `/var/log/docker-dashboard` (newest 30 kept), and a self-test with
  38 checks.
