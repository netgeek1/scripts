# docker-dashboard

An all-in-one, menu-driven installer for a self-hosted Docker host. It runs your apps behind one HTTPS reverse proxy
with a landing page, keeps them updated, and moves them from an old host to a new one.

| App | What you get |
|---|---|
| **Pi-hole** | DNS filtering. It also answers the proxy's own names locally |
| **Portainer CE** | Container management |
| **Internet monitoring** | Grafana, Prometheus, speedtest, ping (blackbox) and node exporters — the [geerlingguy/internet-pi](https://github.com/geerlingguy/internet-pi) stack |
| **Guacamole** | Clientless remote desktop with PostgreSQL. Schema upgrades are applied for you |
| **MeshCentral** | Remote device management |
| **Greenbone / OpenVAS** *(optional, off)* | Vulnerability scanning, using Greenbone's own compose file |
| **FileBot** *(optional, off)* | Media renamer, using the official [rednoah/filebot](https://github.com/filebot/filebot-docker) image: the FileBot desktop in your browser, behind a login. Media can be on SMB shares |
| **netboot.xyz** *(optional, off)* | PXE network boot menus, using the official `ghcr.io/netbootxyz/netbootxyz` image, with a web UI (optionally behind a login). Its ISOs and assets can be on SMB shares |
| **Audiobooks** *(optional, off)* | [audiobook-tagger](../audiobook-tagger/)'s web UI: tag an audiobook library from Audible, review uncertain matches, organize, roll back. The image is built on this host from a pinned commit. Libraries can be on SMB shares |

Every app gets its own name, such as `https://grafana.example.net`, with one certificate (a wildcard or
self-signed). Its original port can stay published as a fallback.

The landing page shows a live up/down dot for each app, your own extra links, and an optional `/files/` share for
scripts you `curl` onto other machines.

**Dashboard mode** (`DASH_MODE`; the install asks, or use Settings → Page):

| Mode | nginx on 80/443 | App names (`https://grafana.<domain>`) | Landing page |
|---|---|---|---|
| `full` *(default)* | yes | yes | yes |
| `proxy` | yes | yes | no; unknown names and the bare IP get a 404 |
| `none` | no | no | no; apps only on their direct ports |

With `none`:
- Pi-hole's records for the app names are removed.
- The status checks use the direct links.
- External sites are skipped.
- Apply warns about any app that has no direct port. Guacamole has `GUACAMOLE_HTTP_PORT` for this.

> Version: see `SCRIPT_VERSION` in the script. History: [CHANGELOG.md](CHANGELOG.md). New here? [QUICKSTART.md](QUICKSTART.md).

---

## Contents

- [Requirements](#requirements)
- [Quick start (new host)](#quick-start-new-host)
- [Migrating from an existing host](#migrating-from-an-existing-host)
- [Names, DNS and certificates](#names-dns-and-certificates)
- [Changing the host's IP address](#changing-the-hosts-ip-address)
- [Menu and CLI](#menu-and-cli)
- [Apps](#apps)
- [Custom apps](#custom-apps)
- [Status dots](#status-dots)
- [Host health](#host-health)
- [Updating containers](#updating-containers)
- [Secrets](#secrets)
- [Settings reference](#settings-reference)
- [Files and paths](#files-and-paths)
- [Uninstall](#uninstall)
- [Testing](#testing)

---

## Requirements

| | |
|---|---|
| OS | Debian 12/13 or Ubuntu 22.04/24.04 (amd64 / arm64) with systemd |
| Access | root. The script re-runs itself through `sudo` |
| Docker | Installed for you if missing (Docker CE + compose plugin from download.docker.com) |
| Network | The image registries (docker.io, ghcr.io, and registry.community.greenbone.net for GVM), plus github.com for first-run defaults. Audiobooks also needs raw.githubusercontent.com and pypi.org (its image is built here) |
| Ports | 80/443 for the proxy, 53 for Pi-hole, and each app's fallback port if you keep it |
| Terminal | UTF-8, for Docker's in-place progress bars (PuTTY: **Window → Translation → Remote character set: UTF-8**). The script checks the terminal; if it isn't UTF-8, Docker progress is shown as plain lines instead of a mess of `â£¿` characters. `DD_TERM_PROBE=0` skips the check, e.g. when driving the menu from a script |

The install prepares the host before writing anything:

- **Base packages:** installs any that are missing.
- **Checks:** disk, RAM, NTP, a DHCP-leased address on the DNS server, host DNS, and Docker Hub reachability.
- **Port 53:** if `systemd-resolved` holds it and Pi-hole is enabled, it turns off only resolved's stub listener,
  after asking first. The host keeps resolving through the upstream servers resolved already uses. The change is
  rolled back if host DNS stops working, and undone on uninstall.

## Quick start (new host)

```bash
chmod +x docker-dashboard.sh
sudo ./docker-dashboard.sh          # menu -> 1) Full install
```

The install runs in this order:

1. It installs Docker.
2. It walks through the settings: domain, apps, certificate, file share, updates and paths. Each prompt shows the
   current value, so Enter accepts it.
3. It prepares the host: base packages, the checks above, and freeing port 53 for Pi-hole. Then it checks every
   port the apps need.
4. It brings everything up.
5. It prints the DNS records to create.

Afterwards the tool is installed as `sudo docker-dashboard`.

First-run defaults for a fresh install:

| App | Default |
|---|---|
| Pi-hole, Grafana, Guacamole DB | Passwords are generated and stored in the vault (see **Secrets**) |
| Guacamole | Starts with `guacadmin` / `guacadmin`. Change it at first login |
| Internet monitoring | Upstream's dashboards and blackbox config. Ping targets are in `/opt/stacks/monitoring/prometheus/pinghosts.yaml` |
| MeshCentral | A `config.json` is written so agents connect to `meshcentral.<domain>:<MeshCentral port>`. Create your admin account first, then set `NewAccounts` to `false` |

## Migrating from an existing host

Export runs on the **old** host and needs only `bash`, `docker`, `tar` and `openssl`. It works on old Docker 20.10
hosts with `docker-compose` v1. Import runs on the **new** host as part of the install.

```bash
# old host -- stops each app briefly for a consistent copy, then starts it again
sudo ./docker-dashboard.sh --export                 # asks for a passphrase; writes ~/docker-dashboard-export-<host>-<date>.tar.gz.enc

# new host
sudo ./docker-dashboard.sh --install --import docker-dashboard-export-<host>-<date>.tar.gz.enc
```

The export recognises apps by image, not by name or path. It reads each app's settings from the running container.

| App | What is carried over |
|---|---|
| Pi-hole | `/etc/pihole` (gravity, settings, local DNS records, query log), web password, `FTLCONF_*` settings, ports |
| Portainer | `/data` (users, endpoints, stacks), ports |
| Internet monitoring | Prometheus config and **history**, Grafana database and provisioning, blackbox config, the exact image tags you run, retention, plugins, admin password, ports |
| Guacamole | The database via `pg_dump`, which restores into a current PostgreSQL in one transaction. The 1.6 schema upgrade is applied automatically. A stock schema already on the new host, with no connections or extra users, is replaced; real data is never overwritten. Also drive/recording folders and the old HTTPS port |
| MeshCentral | `meshcentral-data` (config, **server certificates** — your agents keep connecting), `-files`, `-backups`, `-web`. This works even when the data was never in a volume and lived inside the container |
| File share | `~/web-site-content` of the user running the export |

The bundle is AES-256 encrypted with your passphrase, because it contains the apps' passwords.

**Export options:**

- `--no-metrics` leaves out Prometheus history, which can be gigabytes.
- `--leave-stopped` keeps the old apps down after the export. Use it for the final cutover, so nothing changes after
  the snapshot.
- `--passphrase-file FILE` lets the export run without prompting.

**Not migrated:** containers the export doesn't recognise are listed in the bundle's notes, and the import shows them.

**Import behaviour:**

- Import refuses to write over existing app data unless you type `OVERWRITE` (or pass `--confirm OVERWRITE`). It
  then stops those apps first.
- The port check runs before any data is written.

### Cutover keeping the same IP

1. Build the new host on a temporary IP. In **Settings → Page** set the host address to the **final** IP, so links,
   DNS records and the certificate point there.
2. On the old host, run `sudo ./docker-dashboard.sh --export --leave-stopped`.
3. Copy the bundle to the new host, then run `--install --import`.
4. Shut the old host down, move the new one to the final IP, and run `sudo docker-dashboard --apply`.

Pi-hole is down from step 2 until step 4. Give clients a secondary DNS server for that window.

## Names, DNS and certificates

With a domain set, each app endpoint gets `https://<name>.<domain>`, and the landing page lives at
`https://dashboard.<domain>`. The names are configurable per app. Without a domain, links use `IP:port`.

**DNS:**

- `sudo docker-dashboard --dns-records` (menu D) lists every name with ready-to-paste `Add-DnsServerResourceRecordA`
  lines for Windows DNS.
- If Pi-hole is enabled, it answers these names itself. The script writes `etc-pihole/hosts/docker-dashboard.list`
  and leaves your own local DNS records alone.
- If clients resolve the domain through another server, such as Active Directory, add the records there as well.

**Certificates** (Settings → Certificate):

| Mode | Behaviour |
|---|---|
| `selfsigned` | Generated for the host IP, `*.<domain>` and `<domain>`. Browsers warn once |
| `custom` | Your full-chain PEM + key on this host. A systemd path unit redeploys them whenever the files change |
| `fetch` | Copied over `scp` every day from another machine, such as **OPNsense running acme.sh**, then deployed if changed |
| `push` | Another machine pushes it over SSH when it renews, such as the OPNsense `install_wildcard_cert_api.sh` deployer. Deployed at once, and the push gets a pass/fail answer |

Every mode is checked before it is used. The key must match, the certificate must not be expired, and every name the
proxy serves is checked against it (a warning names any that aren't covered). A bad certificate is refused and the
running one stays in place. nginx reloads without dropping connections.

**Fetch mode setup:**

1. Choose `fetch` and enter `user@host:/folder` plus the two file names, for example `fullchain.pem` and
   `privkey.pem`.
2. Let it create a key, or run `sudo docker-dashboard --cert-fetch-key`. Add the printed public key to that user on
   the source machine. On OPNsense, that is **System → Access → Users → Authorized keys**; the user needs a login
   shell and read access to the files.
3. If the source needs a non-standard SSH port, add a `Host` entry for it to root's `~/.ssh/config`.

If a fetch fails, the last good certificate keeps being served, and the timer run exits non-zero so the failure shows
in the journal.

**Push mode setup:**

1. On the pushing machine, create a key pair. On OPNsense:
   `ssh-keygen -t ed25519 -N '' -f /root/ssl_certs/docker_push_ed25519`
2. Here, choose `push` (Settings → Certificate) and let it set up the receiver, or run
   `sudo docker-dashboard --cert-push-setup /path/to/docker_push_ed25519.pub` (or paste the key when asked).
   This creates:
   - a system user, `ddcertpush` by default (`CERT_PUSH_USER`), with no password and no shell access
   - its `authorized_keys` line, which pins the key to one command:
     `restrict,from="<CERT_PUSH_FROM>",command="sudo -n /usr/local/sbin/docker-dashboard --cert-receive"`
   - `/etc/sudoers.d/docker-dashboard-certpush`, which allows that user that one command and nothing else
3. Set `CERT_PUSH_FROM` to the pushing machine's IP so the key works only from there.
4. Push: `cat fullchain.pem privkey.pem | ssh -i docker_push_ed25519 ddcertpush@<this host>`

The receiver reads at most 64 KB within 30 seconds. It expects the certificate chain followed by exactly one private
key, and runs the same checks as the other modes before anything is replaced. It waits up to 5 minutes for a menu or
apply run to finish, reloads nginx, and waits until the proxy really serves the new certificate. Its last output line
is meant for scripts:

```
DD-CERT-RECEIVE OK changed|unchanged sha256=<fingerprint> notafter=<date> live=yes|no
DD-CERT-RECEIVE FAIL <reason>
```

The exit code is 0 for OK and non-zero otherwise. Until the first push arrives, the proxy serves a temporary
self-signed certificate. The pushed pair is kept in `/etc/docker-dashboard/certs-pushed/`.

## Changing the host's IP address

```bash
sudo docker-dashboard --change-ip 192.168.0.200     # add --dry-run first to see what it would change
```

Or in the menu: **P**. It shows the current address and asks for the new one.

This changes everything docker-dashboard controls, then runs apply:

- `HOST_ADDR`, which every name points at
- the Pi-hole records for the dashboard's names
- the page's links
- the self-signed certificate, if you use one
- any custom links and custom app direct links (`FALLBACK_URL`, `UPSTREAM_URL`) that contain the old address,
  matched as whole addresses only, so `.19` never matches inside `.190`

It does **not** change the machine's own network settings. It ends with a checklist:

1. **Change the machine's address.** On Debian, edit `/etc/network/interfaces` (or set a DHCP reservation for its
   MAC address), then reboot from the console or Hyper-V, not over SSH. You can do this before or after
   `--change-ip`.
2. **Point DNS clients at the new address.** If clients use Pi-hole, change the DNS server your DHCP hands out, and
   any static clients.
3. **Update other DNS servers.** If another server, such as Active Directory, also holds the names, update its
   records. `--dns-records` prints the commands.
4. **Update anything that connects by IP:** firewall rules or aliases, and the OPNsense cert deployer
   (`DOCKER_IP`, plus `ssh-keyscan` the new address into its `known_hosts`).

It also lists app files under `/opt/stacks` that still mention the old address, such as a Prometheus target. It
doesn't edit those.

Wildcard certificates (`custom`, `fetch`, `push`) don't contain the IP, so they need nothing.

## Menu and CLI

| Menu | CLI | What it does |
|---|---|---|
| 1 | `--install [--import FILE]` | Docker, settings, ports, (import), apps, proxy, page |
| 2 / 3 | `--settings` / `--apps` | Settings menu / turn apps on or off and edit their images, names and ports |
| 4 | `--services`, `--add-service`, `--remove-service`, `--detect` | Custom links on the page |
| K | `--secrets`, `--show-secret NAME`, `--set-secret NAME` | View or change stored passwords (see **Secrets**) |
| Apps → N | `--netboot-shares`, `--netboot-add-share 'assets=//server/share'` | netboot.xyz assets folders and SMB shares |
| Apps → F | `--filebot-shares`, `--filebot-add-share 'AS=//server/share'` | FileBot's SMB shares and folders, SMB login, test mount |
| Apps → B | `--audiobooks-shares`, `--audiobooks-add-share 'library=//server/share'` | Audiobooks libraries: SMB shares and folders, SMB login, test mount |
| Apps → C → W | `--add-site 'N\|URL\|T\|D'` | Put a web UI on another machine behind the proxy (see **Sites on other machines**) |
| R | `--urls` (or `--ports`) | Every address (proxy name and direct link, login noted) and every published port, including netboot.xyz's TFTP and assets ports, each marked listening / not listening |
| P | `--change-ip NEW_IP` | Point names, links and Pi-hole records at a new host address, then apply |
| C | `--cert-refresh`, `--cert-fetch-key`, `--cert-push-setup`, `--cert-receive` | Certificate actions |
| 5 | `--apply` | Converge everything: compose files, proxy config, page, DNS file, timers |
| 6 | `--update-all` | Update every running container on the host |
| 7 | `--check-updates` | Pull newer images and report which containers are behind; changes nothing |
| 8 / 9 | `--status` / `--health` | Overview / check every link now |
| D | `--dns-records` | DNS names to create |
| E / I | `--export` / `--import FILE` | Migration |
| X / U | `--stop` / `--uninstall` | Stop all (data kept) / remove (typed `UNINSTALL`) |
| T / S | `--dry-run` / `--self-test` | Show what would change / built-in tests |

More actions:

- `--host` (menu H) shows host health and refreshes the page's Host panel.
- `--custom-apps` (or Apps → C) manages your own apps.
- `--gvm-password` sets the Greenbone admin password from the vault once its first start has finished.

## Apps

Each app is its own compose project, `dd-<app>`, in `/opt/stacks/<app>/`. Its data sits next to its compose file in
plain folders, so one copy of `/opt/stacks` backs up everything.

- **Compose files are generated:** on every apply, from your settings. Change settings, not the files.
- **Passwords:** they never touch disk in plain text. They are passed to `docker compose` from the vault at run time.
- **Turning an app off:** it stops and its containers are removed, but its data stays. Turn it on again and it comes
  back as it was.
- **Ports:** every app's direct port is a setting. Blank means proxy only.

**Pi-hole specifics** (each one can be overridden by setting the same `FTLCONF_*` key in `PIHOLE_EXTRA_ENV`):

- **Hostname:** the container's hostname is its proxy name, e.g. `pihole.domain.com` (or `pihole` without a
  domain), instead of a container ID.
- **Its own name and `pi.hole` resolve to this host.** Pi-hole answers its hostname and `pi.hole` with the address of
  the interface a query arrived on. Inside Docker that is the container's internal IP, which clients can't use. So
  `FTLCONF_dns_reply_host_force4`/`_IPv4` pin those answers to the host address, where the proxy is.
  `--change-ip` updates it.
- **Extra dnsmasq options:** `PIHOLE_DNSMASQ_LINES` (Apps → Pi-hole) is passed as `FTLCONF_misc_dnsmasq_lines`. It
  defaults to `dns-forward-max=5096;min-cache-ttl=300`, which avoids "Maximum number of concurrent DNS queries
  reached (max: 150)". Pi-hole v6 doesn't read `/etc/dnsmasq.d` unless `misc.etc_dnsmasq_d` is on; this is its
  native replacement.
  - Because it comes from the environment, the setting is read-only in Pi-hole's web UI. Change it here.
  - A flood of those warnings can also mean a DNS loop or an upstream that doesn't answer. Raising the limit hides
    that, so check the upstreams if the warnings persist.

### FileBot

Turn it on in **Apps → T** (or answer yes during install). It then asks for the variant, the login, and its media
folders.

**Mounting SMB shares** (e.g. your NAS): **Apps → F**, or `sudo docker-dashboard --filebot-shares`:

```
  FileBot folders  (inside FileBot -> source)
   1) /volume1       <- //192.168.0.20/Media   (SMB)
   SMB login: user (domain HOME), version 3.0, password stored

   S) Add an SMB share   H) Add a folder on this host   R) Remove one   L) SMB login
   T) Test the SMB shares   E) Edit as text   0) Done
```

**S** asks for these, in order:

1. The server. It is checked for SMB on port 445 straight away.
2. The share name. Spaces are fine.
3. An optional sub-folder.
4. Where FileBot sees it. The first share becomes `/volume1`, the official images' media folder.
5. The first time, the SMB login: user (blank = guest), domain and password. The password goes into the vault.

It then offers a read-only test mount. **L** changes the login, **T** tests every share, and **E** edits the list as
text. Apply (or the menu's apply prompt) starts FileBot with the shares.

Without the menu: `sudo docker-dashboard --filebot-add-share 'volume1=//192.168.0.20/Media'`, then
`--set-secret FILEBOT_SMB_PASSWORD` and `--apply`.

**Variant** (`FILEBOT_VARIANT`). The image follows the variant; `FILEBOT_IMAGE` is only for pinning a tag.

| Variant | Image | What you get | Login |
|---|---|---|---|
| `xpra` *(default)* | `rednoah/filebot:xpra` (official) | The FileBot desktop app in the browser | Password only |
| `node` | `rednoah/filebot:node` (official) | FileBot's web UI for `amc` runs, at `/filebot/` (the root redirects there) | `FILEBOT_WEB_USER` + password |
| `jlesage` | `jlesage/filebot` (community) | The desktop app in the browser, with a login page | `FILEBOT_WEB_USER` + password |

- **Address:** `https://filebot.<domain>`. The password is generated into the vault
  (`--show-secret FILEBOT_WEB_PASSWORD`). For `xpra`, a password you set yourself can't contain `,`, `$` or `"`.
- **No login:** set `FILEBOT_NO_PASSWORD=yes` (Apps → FileBot asks), or `--set-secret FILEBOT_WEB_PASSWORD` with `-`,
  then apply. Each image gets its own documented way to turn the login off: `xpra` gets `XPRA_AUTH=none`, `node`
  leaves out its opt-in `FILEBOT_NODE_AUTH`, and `jlesage` gets `WEB_AUTHENTICATION=0`. Anyone who can reach FileBot
  can then rename and move your files, so only do this on a network you trust. Setting a password turns the login
  back on.
- **License:** official images read `/opt/stacks/filebot/data/filebot/license.txt`. Copy your `.psm` there, owned
  by `FILEBOT_UID`, or use the license button in the GUI. For `jlesage`, put the `.psm` in
  `/opt/stacks/filebot/config/`.
- **Folders as text:** `FILEBOT_MOUNTS` is a list of `NAME=SOURCE` pairs separated by `;`. `NAME` is `volume1` (the
  official images' media folder), `storage`, `watch`, `output` or an absolute path in the container. `SOURCE` is
  one of:
  - `//server/share[/sub]`: an SMB share
  - `/host/path`: a folder on the host
  - `./folder`: a folder inside `/opt/stacks/filebot`

  The default is `volume1=./media`. FileBot can only MOVE or HARDLINK within one mount, so keep input and output
  folders under one share:

  ```
  FILEBOT_MOUNTS='volume1=//192.168.0.20/media'
  ```

- **Runs as** `FILEBOT_UID`/`FILEBOT_GID` (default 1000): `PUID`/`PGID` for the official images.
- **No domain or no proxy:** FileBot gets a direct port of its own (`xpra` 5454, `node` 5452, `jlesage` 5800),
  unless `FILEBOT_WEB_PORT` is set.

**SMB shares** are mounted by Docker itself, as `cifs` volumes of the FileBot project, so nothing is added to
`/etc/fstab`.

- **Login:** `FILEBOT_SMB_USER` (blank = guest) with `FILEBOT_SMB_DOMAIN`. The password is stored in the vault
  (`--set-secret FILEBOT_SMB_PASSWORD`; the Apps menu asks for it). Commas in it are escaped for you.
- **Mount options:** `FILEBOT_SMB_VERS` (default `3.0`) and `FILEBOT_SMB_OPTS` (e.g. `noserverino`). Files belong
  to `FILEBOT_UID`/`FILEBOT_GID` (default 1000), the same IDs FileBot runs as.
- **Before starting, apply checks each share:** the name resolves, port 445 answers, and a read-only test mount
  with the same options works. Anything wrong is reported with the reason, and FileBot is not started.
- **Changed settings or password:** FileBot is stopped and its share mounts are recreated. Only the mount
  definitions are dropped, never data on the server.
- **NAS not up yet at boot:** Docker doesn't retry a container whose share failed to mount. The health run
  (every 2 minutes) starts FileBot again in exactly that case. A FileBot you stopped yourself stays stopped.
- `cifs-utils` is installed the first time a share is used.

### netboot.xyz

Turn it on in **Apps → T**. It then asks for the settings below and for its assets.

| Setting | Default | What it does |
|---|---|---|
| `NETBOOT_ACCESS` | `proxy-auth` | Web UI: `proxy-auth` = `https://netboot.<domain>` behind a login (user `NETBOOT_WEB_USER`, password in the vault as `NETBOOT_WEB_PASSWORD`); `proxy` = the same without a login; `direct` = `http://<host>:3000` only (3001 when MeshCentral already uses 3000). Without the proxy (`DASH_MODE=none`) or without a domain (no proxy name) it is always `direct` |
| `NETBOOT_WEB_PORT` | empty | Extra direct web UI port. It has no login of its own |
| `NETBOOT_TFTP_PORT` | `69` | TFTP for PXE clients, which only ever ask port 69. Runs with `--tftp-single-port`, so nothing else needs publishing |
| `NETBOOT_ASSETS_PORT` | `8080` | The HTTP server for local assets (ISOs, kernels) |
| `NETBOOT_MENU_VERSION` | empty | Pin a menu version; empty = latest |

**Assets on SMB:** **Apps → N** (or `--netboot-shares`; `--netboot-add-share 'assets=//server/share'` without the
menu) works exactly like FileBot's shares, with its own SMB login (`NETBOOT_SMB_*`, password `NETBOOT_SMB_PASSWORD`).
The first share becomes `/assets`. Further shares mount under it, e.g. `/assets/share2`. Menus and settings stay
local in `/opt/stacks/netboot/config`.

**Point DHCP at it.** The summary prints these too:
- next-server / TFTP server: this host
- boot file: `netboot.xyz.kpxe` (BIOS) or `netboot.xyz.efi` (UEFI)

In OPNsense that's **Services → ISC DHCPv4 → [LAN] → Network booting**. To serve local ISOs, set `live_endpoint` to
`http://<host>:8080` in the web UI.

### Audiobooks

The web UI of [audiobook-tagger](../audiobook-tagger/) (`audiobook-tagger.py serve`): scan a library, preview, write
tags from Audible, work through a **review queue** of books it isn't sure about, organize/rename, and roll back any
run. Its Libraries page is a folder browser: drill down Author / Series / Book, see each file's current tags, and run,
inspect or look up any folder or book on its own. Turn it on in **Apps → T**; it asks for the settings below and for its libraries.

- **Address:** `https://audiobooks.<domain>`. One password, generated into the vault on the first apply
  (`--show-secret AUDIOBOOKS_WEB_PASSWORD`). `AUDIOBOOKS_NO_PASSWORD=yes` (or `--set-secret AUDIOBOOKS_WEB_PASSWORD`
  with `-`) turns the login off: the container gets `ABT_WEB_AUTH=off`. That needs audiobook-tagger 2.3.0 or later;
  with an older pinned source, apply stops and says so. Without a domain or without the proxy it gets the direct port
  `8585` (or `AUDIOBOOKS_WEB_PORT`).
- **Libraries:** **Apps → B** (or `--audiobooks-shares`; `--audiobooks-add-share 'library=//server/share'` without
  the menu) works exactly like FileBot's shares, with its own SMB login (`AUDIOBOOKS_SMB_*`, password
  `AUDIOBOOKS_SMB_PASSWORD`). The first share is `/library`; more go to `/library2`, `/library3`, ... Each one is a
  separate library in the web UI (passed as `ABT_LIBRARY_ROOTS`). Shares are managed here, not in the web UI. The
  default is `library=./library`, a folder in `/opt/stacks/audiobooks`.
- **State:** settings, backups (what rollback restores from), logs, reports and the review queue all live in
  `/opt/stacks/audiobooks/config` (`ABT_CONFIG_DIR=/config`). Export/import carries that folder.
- **Runs as** `AUDIOBOOKS_UID`/`AUDIOBOOKS_GID` (default 1000), the same IDs the SMB mounts give their files. No root,
  no `SYS_ADMIN`: Docker mounts the shares, the container never mounts anything.
- **Creation times:** tag writes keep each file's modified and access times, but a file's *creation* time can only
  be restored on Windows. From this Linux container, a rewritten file on an SMB share gets a new creation time. The
  web UI says so too.

**The image is built here.** There is no published image: apply downloads `audiobook-tagger.py` from
`netgeek1/scripts` at a pinned commit and builds `python:3.12-slim` + ffmpeg, mutagen, certifi, rapidfuzz, PyYAML
and Pillow around it. ffmpeg is there for audiobook-tagger 2.1.0's **convert** (`.mp4` audiobooks to `.m4b`, since
Plex treats `.mp4` as video). The image tag is a hash of the Dockerfile and the script, so:

- a new pin (`AUDIOBOOKS_REF`) or a changed local copy builds a new image on the next apply, and the old one is
  removed;
- an unchanged one is reused;
- `--update-all` rebuilds it with a fresh `python:3.12-slim`, and picks up a changed pin.

| Setting | Default | What it does |
|---|---|---|
| `AUDIOBOOKS_REF` | empty | Commit (or tag) of `netgeek1/scripts` to build from; empty = the one built into the script (`AUDIOBOOKS_REF_DEFAULT`, currently audiobook-tagger 2.1.0) |
| `AUDIOBOOKS_SOURCE` | empty | Build from a local `audiobook-tagger.py` instead (absolute path). It must be 2.0.0 or later (it needs `serve`) |
| `AUDIOBOOKS_SUBDOMAIN` | `audiobooks` | Proxy name |
| `AUDIOBOOKS_WEB_PORT` | empty | Direct port on the host. Needed without a proxy name; then it defaults to `8585` |
| `AUDIOBOOKS_NO_PASSWORD` | `no` | `yes` = web UI without a login (audiobook-tagger 2.3.0+) |
| `AUDIOBOOKS_MOUNTS` | `library=./library` | Libraries: `NAME=SOURCE;...` like `FILEBOT_MOUNTS` (`library` or an absolute path such as `/library2`) |
| `AUDIOBOOKS_UID`, `AUDIOBOOKS_GID` | `1000`, `1000` | Runs as, and owns files on SMB mounts as |
| `AUDIOBOOKS_EXTRA_ENV` | empty | Extra settings `K=V;K=V`, e.g. `ABT_HOST=0.0.0.0` |

**One app can't hold up the rest.** Each app is started on its own. If one fails, such as FileBot with its NAS
down, apply reports it and carries on with the other apps, custom apps and the proxy. It ends with a list of what
didn't start, and exits non-zero.

## Custom apps

Any app with a compose file can join the proxy: its own name, the wildcard certificate, a card with a status dot,
the DNS list, the port check, update-all and export/import. Your compose file is never changed. After each start,
the script attaches the app's container to the proxy network under the alias `dd-c-<name>`.

**Adding one from the menu:** **Apps → C → N**. Give it a short name, then either point at an existing compose file
(its `.env` is copied too) or let the script write a basic one from an image and port. Answer a few questions, then
apply.

**A project folder that's already there:** if a folder in `/opt/stacks/custom/` already has its own
`docker-compose.yml`, for example one another installer put there, it shows as "not set up yet". Choose
**Apps → C → F** to give it an `app.conf`. Apps with a `build:` section are built on the first apply, and
update-all rebuilds them.

**Any container that's already running:** **Apps → C → D** lists every running container docker-dashboard doesn't
run or proxy yet, wherever its files are (compose or `docker run`). The menu shows them as "running, not added".
Pick one and it is set up as *started by its own script*. Its `custom/<name>/` folder holds only the `app.conf`,
and the app's own files stay where they are.

**An app another script already runs:** if setup finds the app running from that folder under its own compose
project, for example one started by its own installer, choose *its own script keeps starting and updating it*
(`MANAGED='no'`). docker-dashboard then only adds the name, card, DNS entry and health checks, attaching to the
running container. It never starts, stops, pulls or rebuilds it. Update-all leaves it to its installer; add a
delegate if you want update-all to run that installer.

**Adding one by hand:** create `/opt/stacks/custom/<name>/compose.yaml` (or `docker-compose.yml`) and an `app.conf`, then run
`sudo docker-dashboard --apply`:

```
TITLE='HP Switches'
SUBDOMAIN='switches'                       # -> https://switches.<domain>
SERVICE='web'                              # compose service the proxy talks to
PORT='8443'                                # its container port
TLS='yes'                                  # that port speaks HTTPS itself
FLAGS='ws'                                 # ws (websockets), stream (no buffering), big (large uploads)
FALLBACK_URL='https://192.168.0.190:8444/' # shown under the card (optional)
MANAGED='yes'                              # 'no' = started/updated by its own script; only proxied and checked
PROJECT=''                                 # its compose project (empty = dd-c-<folder>)
CONTAINER=''                               # or: a single docker-run container by name
DESCRIPTION='Port status and admin up/down'
ENABLED='yes'
```

**How it behaves:**

- **Host networking:** apps using `network_mode: host` can't join a network. Set
  `UPSTREAM_URL='http://<host-ip>:<port>'` instead of `SERVICE`/`PORT`.
- **Checks at apply:** names must be unique, and the service must exist in the compose file.
- **One broken app doesn't block the rest:** a custom app with a problem is reported and skipped.
- **Recreated outside the script:** if the container is recreated another way (for example with
  `docker compose up` by hand), the next health run re-attaches it, within the health interval.
- **Disable or remove:** `ENABLED='no'` stops the app and keeps its folder. **Remove** in the menu offers three
  levels: *unregister only* (containers and folder untouched), *stop + unregister* (folder and data kept), or
  *delete everything* (after you type `DELETE-APP`).

### Sites on other machines

A web UI on another machine can sit behind the proxy too. Examples are a router or firewall, a NAS, switches, or a
printer. It gets its own name such as `https://nas.<domain>`, the wildcard certificate, a card with a status dot,
and an entry in the DNS list.

```bash
sudo docker-dashboard --add-site 'nas|https://192.168.0.20:443/|TrueNAS|Storage'   # name | address | title | description
```

Or use the menu: **Apps → C → W**. Either way, it first checks that this host can reach the address. The proxy runs
here, so if this host can't reach it, neither can the proxy. The CLI applies straight away; in the menu, apply
with **A**.

Its `app.conf` looks like this:

```
KIND='site'
UPSTREAM_URL='https://192.168.0.20/'   # scheme://host[:port]/, no path; a self-signed certificate is fine
HOST_HEADER='proxy'                     # or 'upstream' (see below)
SUBDOMAIN='nas'
FALLBACK_URL='https://192.168.0.20/'    # direct link under the card
```

**How a site behaves:**

- **Nothing runs here.** There's no container to start, stop or update; update-all and the update check skip it.
  Remove deletes only the `app.conf`, and the machine itself is untouched.
- **Redirects:** when the device redirects to its own address (`https://192.168.0.20/login`), the proxy rewrites
  that back to the proxy name.
- **Status dot:** the check goes through the proxy. A 502 from the proxy, meaning the device didn't answer, shows
  as down.

**When the device rejects the name.** Some devices refuse requests addressed to a name they don't know. OPNsense
reports a "DNS rebind attack", and some NAS or switch UIs say "invalid host". You can fix this on either side:

- **On the device (preferred):** add the proxy name to the device's allowed host names. In OPNsense that's
  **System → Settings → Administration → Alternate Hostnames**.
- **Here:** set `HOST_HEADER='upstream'`. The proxy then sends the device its own address as Host. Most UIs
  accept that, but some also check the browser's `Referer`/`Origin` on logins and form saves, and those still
  carry the proxy name. If saves fail, use the device-side setting.

A plain link (**Links**) only adds a card that opens the device directly. A site goes through the proxy: you get
the certificate and name, and the status dot reflects what the proxy can reach.

## Status dots

Every 2 minutes (`HEALTH_INTERVAL`), a timer requests each link from this host and writes the result to the page.

- **Any HTTP answer counts as up**, including 401, 403 and 500. No answer within 3 s to connect, or 6 s in total,
  counts as down. Certificate errors are ignored.
- **The proxy's own names** are requested through the local proxy. A 502/503/504 from it means the app behind it is
  down.
- **Custom links and external sites by name** are looked up in **Pi-hole first**, then this host's DNS if Pi-hole
  has no answer (`HEALTH_DNS='pihole'`, the default). Records you add to Pi-hole's local DNS for your clients
  therefore count here too, even when the host itself uses another DNS server. Set `HEALTH_DNS='host'` (Settings →
  Health) to use only the host's DNS. Lookups use `dig` (package `bind9-dnsutils`, installed with the base
  packages); without it, or with Pi-hole stopped, the host's DNS is used.
- `sudo docker-dashboard --health` (menu 9) checks everything now and shows the result for each link.

## Host health

The health check (every 2 minutes) also collects host health for the **Host** panel at the top of the page. Each
value shows OK, HIGH or CRITICAL against thresholds you set in **Settings → Health**.

| Tile | Shows |
|---|---|
| CPU | Busy % and 5-min load per core (default: high at 1.0, critical at 2.0) |
| Memory / Swap | Use % and amounts (memory default: high at 85%, critical at 95%) |
| Disk (each filesystem) | Use % and amounts (default: high at 80%, critical at 90%). Includes NFS/SMB mounts |
| Containers | Running / total. Lists unhealthy, restarting, and exited-with-error containers |
| Uptime | Uptime and OS |

`sudo docker-dashboard --host` (menu H) prints the same in the terminal. For history and graphs, Grafana's
*Node Exporter Full* dashboard (ID 1860) uses the node-exporter that the monitoring app already runs.

## Updating containers

`sudo docker-dashboard --update-all` (menu 6) runs in three passes:

1. **Managed apps and the dashboard:** `pull` + `up` with secrets from the vault. Guacamole's schema is checked
   before it starts. Audiobooks, which is built here, is rebuilt with a fresh base image instead of pulled.
2. **Other compose projects:** `pull` + `up` from their own folder. Projects that need an installer's secrets are
   skipped with a hint, or handed to that installer as a **delegate**, e.g.
   `mediastack=/usr/local/sbin/mediastack-installer --apply --yes`. MediaStack is detected automatically.
3. **`docker run` containers:** recreated with their original settings by one run of the maintained Watchtower fork
   (`nickfedor/watchtower`). `--rm` containers are never touched.

Pinned tags stay pinned: an update moves within the tag you chose. You can exclude apps, containers or projects. A
daily or weekly timer is optional.

**Check for updates** (`--check-updates`, menu 7) pulls each running container's image and compares it with what the
container runs. It compares contents (layers and image config), not just image IDs. With the containerd image store,
an image re-published upstream can get a new ID while the image for your platform is identical. That is not an
update, and Docker Compose rightly leaves the container alone.

A custom app started by its own script that shows **newer local image** was rebuilt on this host after its container
was started. Restart it with its own script. (For local builds the running image often can't be looked up by its
recorded ID, so the check compares the build time with the container's start instead.)

## Secrets

Secrets are stored in `/etc/docker-dashboard/secrets.enc`, encrypted with **systemd-creds** (bound to the TPM2 when
present) or with openssl and a root-only key file. This is the same scheme as `mediastack-installer`.

| Secret | Used for | Changing it later |
|---|---|---|
| `PIHOLE_PASSWORD` | Pi-hole web login | Applies on the next apply. If an imported Pi-hole had no password in its environment, none is set, and the one in its `pihole.toml` stays. Use `-` for no password at all |
| `GRAFANA_ADMIN_PASSWORD` | Grafana's first start only | Change it in the Grafana UI |
| `GUAC_DB_PASSWORD` | Guacamole's PostgreSQL user | The Secrets menu changes it in PostgreSQL too |
| `GVM_ADMIN_PASSWORD` | Greenbone admin, via `--gvm-password` | Run `--gvm-password` again |
| `FILEBOT_WEB_PASSWORD` | FileBot web login | Applies on the next apply |
| `NETBOOT_WEB_PASSWORD` | netboot.xyz web login at the proxy (`proxy-auth`) | Applies on the next apply |
| `NETBOOT_SMB_PASSWORD` | netboot.xyz's SMB shares (entered, never generated) | Applies on the next apply; the share mounts are recreated |
| `AUDIOBOOKS_WEB_PASSWORD` | Audiobooks web login | Applies on the next apply |
| `AUDIOBOOKS_SMB_PASSWORD` | Audiobooks' SMB shares (entered, never generated) | Applies on the next apply; the share mounts are recreated |
| `FILEBOT_SMB_PASSWORD` | FileBot's SMB shares (entered, never generated) | Applies on the next apply; the share mounts are recreated |

**Viewing a password:**

```bash
sudo docker-dashboard --show-secret PIHOLE_PASSWORD     # or GRAFANA_ADMIN_PASSWORD, GUAC_DB_PASSWORD, GVM_ADMIN_PASSWORD
```

Or use the menu: **K → R** and type the name. The Secrets screen shows each one's state:

- `set`: the vault holds it, and the app uses it.
- `none (login without a password)`: Pi-hole only; its web login asks for no password.
- `not managed`: Pi-hole only. After a migration where the old container had no password in its environment,
  Pi-hole keeps the one in its own `pihole.toml`. Set one here to take it over, or reset it with
  `docker exec -it pihole pihole setpassword`.

**Changing a password:**

```bash
sudo docker-dashboard --set-secret PIHOLE_PASSWORD      # prompts; empty = generate a new one
echo 'new-value' | sudo docker-dashboard --set-secret PIHOLE_PASSWORD
sudo docker-dashboard --apply                           # Pi-hole and Guacamole pick it up on apply
```

Or use the menu: **K → C**. It offers to apply right away.

**No password (Pi-hole, FileBot, Audiobooks):** for `PIHOLE_PASSWORD`, `FILEBOT_WEB_PASSWORD` or
`AUDIOBOOKS_WEB_PASSWORD`, enter `-` as the new value (menu or `--set-secret`), then apply. This sets
`PIHOLE_NO_PASSWORD`, `FILEBOT_NO_PASSWORD` or `AUDIOBOOKS_NO_PASSWORD` to `yes`, the stored password is dropped, and
none is generated while it stays that way. Setting any value turns the login back on. For Pi-hole: This sets
`PIHOLE_NO_PASSWORD=yes`, and the container gets `FTLCONF_webserver_api_password: ''`, which is Pi-hole's documented
way to turn the login off. To turn it back on, set any value. An empty password set inside the container with
`pihole setpassword` does not survive a container restart; this setting does.

Since FTL v6.8, a Pi-hole without a password refuses cross-site browser requests and any `Host` name it doesn't
recognise. It answers with a 403 "Oops! Access denied" page. Through the proxy the Host is `pihole.<domain>`, so
no-password mode also sets `FTLCONF_webserver_domain` to that name, unless `PIHOLE_EXTRA_ENV` already sets it. The
direct port, by IP, may still be refused; use the proxy name.

The same check refuses page loads marked `Sec-Fetch-Site: same-site`. Browsers send that when you click the Pi-hole
card on the dashboard, because both names are under the same domain. The proxy passes plain page loads (`GET`/`HEAD`)
from sibling names to Pi-hole as `same-origin`. Every other request, including all `POST`s and anything from another
site, reaches Pi-hole unchanged, so its protection still applies.

Pi-hole added that check because, with no password, any web page opened on your network can reach Pi-hole's API
through your browser. A password is the safer choice.

The admin login of Grafana, and later Guacamole and MeshCentral accounts, are stored in each app's own database. You
change those in the app itself.

## Settings reference

All settings live in `/etc/docker-dashboard/dashboard.conf` (0600). Use the menus, or edit the file and then run
`--apply`. In menus, `-` clears an optional value.

**General:**

| Key | Default | Meaning |
|---|---|---|
| `DOMAIN` | detected | Names become `<sub>.<domain>`; empty = port links |
| `DASH_SUBDOMAIN` | `dashboard` | Landing page name |
| `HOST_ADDR` | `auto` | IP the names point at. Set the final IP before a cutover |
| `HTTP_PORT` / `HTTPS_PORT` | `80` / `443` | Proxy ports |
| `TIMEZONE` | host's | `TZ` for the apps |
| `STACKS_DIR` / `DEPLOY_DIR` | `/opt/stacks` / `/opt/docker-dashboard` | App folders / proxy + page |
| `CERT_MODE` | `selfsigned` | `selfsigned`, `custom`, `fetch` or `push` |
| `CERT_FILE`, `CERT_KEY_FILE` | — | `custom` mode |
| `CERT_FETCH_SOURCE`, `CERT_FETCH_CERT`, `CERT_FETCH_KEY` | — | `fetch` mode |
| `CERT_PUSH_USER` | `ddcertpush` | `push` mode: the local user the pushing machine logs in as |
| `CERT_PUSH_FROM` | — | `push` mode: IPs/CIDRs the push key is accepted from (sshd `from=`); empty = any |
| `FILES_DIR`, `FILES_HTTP` | —, `yes` | `/files/` share, plus plain-HTTP downloads |
| `HEALTH_CHECK`, `HEALTH_INTERVAL` | `yes`, `2` | Status dots |
| `HEALTH_DNS` | `pihole` | Name lookups for status dots: `pihole` (Pi-hole first, then the host's DNS) or `host` |
| `HOST_PANEL` | `yes` | Host panel on the page |
| `HOST_DISK_WARN`, `HOST_DISK_CRIT` | `80`, `90` | Disk thresholds (%) |
| `HOST_MEM_WARN`, `HOST_MEM_CRIT` | `85`, `95` | Memory thresholds (%) |
| `HOST_LOAD_WARN`, `HOST_LOAD_CRIT` | `1.0`, `2.0` | Load-per-core thresholds |
| `UPDATE_SCHEDULE`, `UPDATE_DAY`, `UPDATE_TIME` | `off`, `Sun`, `04:00` | Scheduled updates |
| `UPDATE_PRUNE` | `yes` | Prune dangling images after updates |
| `UPDATE_EXCLUDE` | — | Apps, containers or projects never updated |
| `UPDATE_DELEGATE` | — | `project=command;...` |

**Per app:**

| Keys | Meaning |
|---|---|
| `APP_<NAME>` | `yes` / `no` |
| `<APP>_IMAGE` | Image and tag |
| `<APP>_SUBDOMAIN` | Name on the proxy |
| `<APP>_*_PORT` | Direct ports. Blank = not published |
| `PIHOLE_EXTRA_ENV`, `GRAFANA_EXTRA_ENV` | Extra settings as `K=V;K=V` |
| `PIHOLE_NO_PASSWORD` | `yes` = Pi-hole web login without a password. Default `no` |
| `FILEBOT_NO_PASSWORD` | `yes` = FileBot web UI without a login. Default `no` |
| `FILEBOT_VARIANT`, `FILEBOT_IMAGE` | `xpra`, empty. Variant `xpra`/`node`/`jlesage`; the image only to pin a tag |
| `DASH_MODE` | `full`. `full`, `proxy` (no landing page) or `none` (no nginx) |
| `GUACAMOLE_HTTP_PORT` | empty. Direct HTTP port for Guacamole, e.g. without the proxy |
| `APP_NETBOOT`, `NETBOOT_*` | See **netboot.xyz** |
| `APP_AUDIOBOOKS`, `AUDIOBOOKS_*` | See **Audiobooks** |
| `FILEBOT_MOUNTS` | `volume1=./media`. FileBot folders: `NAME=SOURCE;...` (see **FileBot**) |
| `FILEBOT_SMB_USER`, `FILEBOT_SMB_DOMAIN`, `FILEBOT_SMB_VERS`, `FILEBOT_SMB_OPTS` | SMB login and mount options (password: vault `FILEBOT_SMB_PASSWORD`) |
| `FILEBOT_WEB_USER`, `FILEBOT_UID`, `FILEBOT_GID`, `FILEBOT_EXTRA_ENV` | `admin`, `1000`, `1000`, empty. The web user isn't used by `xpra` |
| `PIHOLE_DNSMASQ_LINES` | dnsmasq options, `;`-separated. Default `dns-forward-max=5096;min-cache-ttl=300`; `-` for none |
| `PROMETHEUS_RETENTION`, `GRAFANA_PLUGINS` | Monitoring options |
| `GUAC_POSTGRES_IMAGE` | Default `postgres:17`. Keep the major version once data exists |

## Files and paths

| Path | What |
|---|---|
| `/etc/docker-dashboard/dashboard.conf` | Settings (0600) |
| `/etc/docker-dashboard/secrets.enc` | Encrypted secrets |
| `/etc/docker-dashboard/services.conf` | Custom links |
| `/etc/docker-dashboard/certfetch_ed25519` | Fetch-mode SSH key |
| `/etc/docker-dashboard/certs-pushed/` | Push mode: the last pushed certificate and key |
| `/etc/sudoers.d/docker-dashboard-certpush` | Push mode: allows only `docker-dashboard --cert-receive` |
| `/opt/stacks/<app>/` | `compose.yaml` + the app's data |
| `/opt/stacks/guacamole/.restore/` | Imported database dump (kept after restore) |
| `/opt/docker-dashboard/` | Proxy compose, `nginx/`, `html/` (page, `services.json`, `status.json`), `certs/` |
| `/var/log/docker-dashboard/run-*.log` | One log per run (newest 30 kept) |
| `/etc/systemd/system/docker-dashboard-*` | Health, update and certificate timers/watchers |
| `/usr/local/sbin/docker-dashboard` | Installed copy |

## Uninstall

`sudo docker-dashboard --uninstall` (menu U) requires you to type `UNINSTALL`. It removes:

- the dashboard and every managed app container
- the proxy network
- the timers
- `/opt/docker-dashboard`

It then asks two questions. Deleting app data needs a second typed `DELETE-DATA`; removing settings and the vault is
a yes/no. Both default to keeping, so `--apply` brings everything back. Other containers and Docker itself are
never touched.

## Testing

```bash
./docker-dashboard.sh --self-test      # 145 checks, no root or Docker needed
```

The self-test covers the compose file and nginx config of every app (YAML-validated), the page JSON, endpoint
parsing, port-conflict parsing, certificate SANs, the vault round-trip, manifest safety, delegates and exclusions.

v2.0.0 was also run end to end on a real Docker daemon. The test environment used PostgreSQL holding a real
Guacamole 1.5 schema, and stand-in containers for the other apps at their real ports, mounts and image names. It
covered:

- export from a replica of an old Debian 11 layout, including MeshCentral data inside a container
- wipe, then import
- every name served through the proxy with the wildcard certificate, including websocket upgrade
- the Guacamole data restored onto the new PostgreSQL, with the 1.6 schema upgrade applied, including over a stale
  `init/initdb.sql` or a stock schema left by an earlier attempt
- ownership kept for Grafana (472) and Prometheus (65534)
- the Pi-hole local DNS file written, with existing records untouched
- idempotent re-apply, with no containers recreated
- update-all recreating only the changed image
- app off/on, certificate renewal, a mismatched key refused, a fetch over scp, a fetch failure fallback, a push over a forced-command SSH key (renewal, unchanged, garbage, wrong key, shell and scp attempts refused, wrong source IP refused, lock wait)
- port-conflict and overwrite guards, the menus, uninstall, and a fresh install without a bundle
- the Greenbone override validated against Greenbone's real `compose.yaml`
