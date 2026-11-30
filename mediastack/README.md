# mediastack-installer

A menu-driven installer and lifecycle manager for [MediaStack](https://github.com/geekau/mediastack), the Docker
Compose stack built around Gluetun VPN, the *ARR apps, Plex/Jellyfin, Authentik, Traefik, Guacamole and Headscale.
It also adds optional services that upstream doesn't ship, such as [Audiobookshelf](https://www.audiobookshelf.org/).

It **detects** sensible defaults and asks for the rest. From there it:

- installs Docker and creates a dedicated service account
- lets you pick a **service preset** (Core, Full or Custom) and choose **LAN-only or Internet-facing** access
- serves HTTPS with a **Let's Encrypt, self-signed or your own (manual)** certificate, or one **pulled from** or
  **pushed by** another machine (e.g. OPNsense acme.sh)
- mounts your media (and optionally app data) from **local disk, SMB/CIFS (Windows/NTFS, Samba, NAS) or NFS**
- deploys a **pinned** upstream release and keeps secrets **encrypted at rest**
- brings the stack up and runs the post-install database steps

After installation it handles day-2 operations:

- settings (menu or `--set`), apply/update, restart and stop
- status and logs
- secrets, including re-keying the vault
- backup/restore (host-bound or portable)
- uninstall

> Version: see `SCRIPT_VERSION` in the script. History: [CHANGELOG.md](CHANGELOG.md).
> What this all-in-one script does, and how it differs from upstream: [DIFFERENCES.md](DIFFERENCES.md).
> This is an independent helper, not part of the upstream MediaStack project.

---

## Contents

- [Requirements](#requirements)
- [Quick start](#quick-start)
- [What it detects](#what-it-detects)
- [Menu and CLI](#menu-and-cli)
- [Settings reference](#settings-reference)
- [Access mode and certificates](#access-mode-and-certificates)
- [URLs, ports and DNS](#urls-ports-and-dns)
- [VPN (Gluetun)](#vpn-gluetun)
- [Service presets](#service-presets)
- [Storage: local, SMB, NFS, external](#storage-local-smb-nfs-external)
- [Services: on / disabled / removed](#services-on--disabled--removed)
- [Add-ons and patched services](#add-ons-and-patched-services)
- [Dynamic DNS (DDNS-Updater)](#dynamic-dns-ddns-updater)
- [Secrets](#secrets)
- [Backup and restore](#backup-and-restore)
- [Service account](#service-account)
- [Upstream pinning and upgrades](#upstream-pinning-and-upgrades)
- [Upgrading from v1.x](#upgrading-from-v1x)
- [Post-install helpers](#post-install-helpers)
- [Uninstall](#uninstall)
- [Files and paths](#files-and-paths)
- [Notes and limitations](#notes-and-limitations)
- [Testing](#testing)

---

## Requirements

| | |
|---|---|
| OS | Ubuntu or Debian (amd64 / arm64) with systemd |
| Access | root. The script re-runs itself through `sudo` |
| Docker | Installed from Docker's apt repository when missing. Compose **v2.24.4+** is required (for the `!override` tag) |
| Network | `download.docker.com`, `github.com`, and the image registries (ghcr.io, lscr.io, docker.io) |
| Disk | ≥ 20 GiB free for images and app data, plus your media |
| Optional | TPM2 + systemd ≥ 250 for hardware-bound secret encryption |
| For shares | `cifs-utils` (SMB) or `nfs-common` (NFS), installed automatically when needed |

## Quick start

```bash
curl -fsSLO https://raw.githubusercontent.com/netgeek1/scripts/main/mediastack/mediastack-installer.sh
chmod +x mediastack-installer.sh
sudo ./mediastack-installer.sh          # menu -> 1) Full install
```

The first run detects what it can, then walks through each settings section:

1. paths
2. access mode and certificate
3. domain/network
4. media storage and app-data storage
5. service account
6. service preset, player and Tailscale control server
7. VPN/email
8. upstream, secrets and backups

Each prompt shows the detected or current value, so you can press Enter to accept it. The installer then asks only
for the secrets your selection actually uses. For example, there is no Cloudflare token prompt unless Traefik runs
with Let's Encrypt. You can skip any of them and set them later in the **Secrets** menu.

Afterwards the installer is also available as `sudo mediastack-installer`.

Unattended runs (e.g. from config management) work too:

```bash
sudo ./mediastack-installer.sh --install --yes      # uses /etc/mediastack/mediastack.conf + detection
```

---

## What it detects

| Setting | Source |
|---|---|
| Existing install | Running `mediastack` containers (their compose working dir), then `/docker`, `/mediastack/compose`, `/mediastack/appdata`, `/mediastack`, `/opt/mediastack`, `/srv/mediastack` |
| Paths, timezone, VPN provider/type/regions, Cloudflare, SMTP | The existing install's `.env`. Upstream placeholder values are ignored |
| Domain | `CLOUDFLARE_DNS_ZONE` from an existing `.env`, else the host's DNS domain (`hostname -d`) |
| Service account | The existing `PUID` mapped to its user name. The legacy `docker` user is not reused |
| Host IP / LAN subnet | The default-route interface (`auto`, re-detected on every apply) |
| Timezone | `timedatectl` / `/etc/localtime` |
| Storage | A path that is already a mountpoint (not managed by the installer) is proposed as `external` |
| Secrets | Real values in an existing `.env` are imported into the vault, including `POSTGRESQL_PASSWORD`, so existing databases keep working |

You can re-run detection any time with **Settings → D**.

---

## Menu and CLI

```
 Setup        1) Full install / reconfigure   2) Settings   3) Secrets
 Operate      4) Apply + pull updates          5) Apply without pulling
              6) Stop stack                    R) Restart containers (all)
              M) Containers (one at a time)    A) Automatic updates
              7) Status                        8) Post-install helpers   9) Logs
              K) Certificate (refresh, show, fetch key, push receiver)
              L) URLs, ports and DNS names
 Maintenance  B) Backup / restore   C) Show settings   U) Uninstall...
              T) Toggle dry-run     S) Self-test       0) Quit
```

**Settings** edits one section at a time. Each line shows the current value:

```
   1) Paths              media=/mediastack/media data=/mediastack/appdata
   2) Access / certs     internet, certificate=letsencrypt
   3) Domain / network   media.example.org  ip=auto subnet=auto
   4) Media storage      smb //fileserver/Media
   5) App-data storage   local
   6) Service account    mediastack
   7) Services           preset=core player=jellyfin tailscale=tailscale
   8) VPN / email        openvpn / mullvad
   9) Upstream / secrets / backups  8e908ae60bf4 full-download-vpn mode=vault
   E) Dynamic DNS        records (2 record(s))
   U) Hostnames / ports  2 change(s) from the defaults
   D) Re-run detection   T) Test share mount   V) View all
   W) Save   A) Save + apply   0) Back
```

| CLI flag | Action |
|---|---|
| `--install` | Full install / reconfigure |
| `--settings` | Settings menu |
| `--auto-update` | Update container images now, as the automatic-update timer does (see [Automatic updates](#automatic-updates)) |
| `--container ACTION [SERVICE]` | `restart`, `stop`, `start`, `recreate`, `logs` or `follow` one container; without SERVICE, pick from the list (see [Containers one at a time](#containers-one-at-a-time)) |
| `--apply` / `--start` | Converge and start, with / without pulling images |
| `--stop` | `docker compose down` (data kept) |
| `--restart` | Restart the containers (no converge) |
| `--urls` | LAN URLs, HTTPS hostnames, other published ports and the DNS records to create (see [URLs, ports and DNS](#urls-ports-and-dns)) |
| `--status` | Configuration, access/certificate and expiry, storage mounts, dependency problems, containers, PostgreSQL readiness |
| `--logs [N] [SERVICE]` | Last N container log lines (default 100), all services or one |
| `--show-config` | Print every setting with its meaning |
| `--set KEY VALUE` | Change one setting, validated. Presets are re-applied when needed. Follow with `--apply` |
| `--backup [--portable]` | Back up settings, vault, compose folder and app data (see [Backup and restore](#backup-and-restore)) |
| `--restore FILE` | Restore a backup (keyword `RESTORE`) |
| `--passphrase-file FILE` | Portable-backup passphrase (first line). `MS_BACKUP_PASSPHRASE` also works |
| `--rekey` | Re-encrypt the vault with the configured `SECRETS_BACKEND` |
| `--cert-refresh` | Fetch or re-read the certificate, install it, reload Traefik if it changed (used by the timer/watcher) |
| `--cert-show` | The deployed certificate, its source, and what Traefik actually serves |
| `--cert-fetch-key` | Create / show the SSH key used to pull the certificate (`fetch` mode) |
| `--cert-push-setup [FILE\|-]` | Set up the push receiver: user, forced-command key, sudoers rule. Public key from a file, stdin or a prompt |
| `--cert-receive` | The push receiver itself (run by the forced SSH command; reads chain + key on stdin) |
| `--test-storage MEDIA\|DATA` | Trial-mount the share; test write and hardlinks as the service account |
| `--helper NAME` | `authentik-db`, `guacamole`, `akadmin`, `apikeys`, `vpn-servers`, `vpn-check` or `traefik-check` |
| `--secrets` | Secrets menu |
| `--uninstall` | Remove stack, compose and app-data folders, and managed mounts (keyword `UNINSTALL`) |
| `--purge-docker` | Remove Docker Engine host-wide (keyword `PURGE-DOCKER`) |
| `--compose ARGS…` | `docker compose` for the project with secrets injected, e.g. `--compose logs -f gluetun` |
| `--self-test` | Built-in tests (no root needed) |
| `--dry-run` / `--yes` / `--ref REF` / `--confirm KEYWORD` | Modifiers |

The compose folder also gets wrappers, so the upstream workflow keeps working:
`./restart.sh` (apply), `./stop.sh`, `./create_guacamole_database.sh`, `./secure_authentik_database.sh`,
`./get-apikeys.sh`.

---

### Containers one at a time

**M) Containers** (or `--container ACTION [SERVICE]`) lists every enabled or disabled service in alphabetical order,
numbered, with its live state (`healthy`, `running`, `unhealthy`, `starting`, `restarting`, `stopped`, `not created`,
`disabled`), how long it has been up or stopped, and "via VPN" for the apps in Gluetun's network. Pick one by
number or name, then **Restart**, **Stop**, **Start**, **Recreate**, **Logs** (last N lines) or **Follow logs**
(Ctrl-C returns to the menu).

**Gluetun** is handled with the apps in its network: they share its network, so they lose it whenever Gluetun's
container goes away. The menu names them and asks first, then:
- restart / recreate: Gluetun first, then (once it is healthy) the apps
- stop: the apps first, then Gluetun
- start: Gluetun, then the apps once it is healthy

The same numbered list with states is used wherever the menus ask for a service: Logs → Container logs,
Settings → U (hostnames and ports), Settings → 7 (services, with each container's state next to its setting).

## URLs, ports and DNS

### Changing hostnames and LAN ports

**Settings → U) Hostnames / ports** lists the enabled services in alphabetical order, numbered, with their
hostnames and LAN port. Pick one by number or name to change it:

```
     #  Service              Hostnames (.example.org)                     LAN port
     1  audiobookshelf       audiobookshelf                               13378
    ...
    18  sonarr               tv,sonarr *                                  18989 *
   (* = changed from the default)
```

- **Hostnames:** one or more subdomains, comma-separated. The first is the main one, used in links and on the
  dashboards. Every name keeps working. Names are single labels (`tv`, not `tv.media`), so the `*.<domain>`
  wildcard certificate and the wildcard DNS record cover them. Path rules stay (Plex `/web/`, Headplane `/admin/`).
  A name already used by another service is refused. `-` goes back to the default.
- **LAN port:** sets the service's `WEBUI_PORT_*` in `.env`. A port already used by another `.env` port is refused.
  `-` goes back to upstream's default.
- Stored as `SERVICE_HOSTNAMES` (`sonarr=tv,sonarr plex=watch`) and `SERVICE_PORTS` (`sonarr=18989`); Save + apply
  to use them. Apply writes the router rules into the managed override, and everything that names a service
  follows: Homepage, Homarr, Heimdall, the status board link, the URL view, Authentik's own address (`auth`),
  Headscale's `server_url` and SABnzbd's allowed hostnames.
- Renaming `headscale` changes its `server_url`: devices already joined must log in again.

### The URL view

Menu **L** or `--urls` lists what the running configuration actually publishes, for enabled services only. It is
read from `docker compose config`, not from a fixed list, and also prints at the end of a full install:

```
  SERVICE          LAN                            HTTPS (via Traefik)
  jellyfin         http://192.168.1.20:8096       https://jellyfin.example.org   (via VPN, Authentik login)
  plex             http://192.168.1.20:32400/web  https://plex.example.org   (via VPN, Authentik login)
  ...
  Other published ports (host 192.168.1.20)
  gluetun          8888/tcp HTTP proxy, 8388/tcp Shadowsocks, 6881/tcp qbit-port, ...
  ...
  DNS
  14 HTTPS hostname(s) under example.org. One wildcard record covers them all:
    LAN DNS (Pi-hole, router, OPNsense Unbound host override):  *.example.org  A  192.168.1.20
    Public DNS (e.g. Cloudflare):  *.example.org  A  <your public IP>, and forward TCP 443 (HTTPS) to 192.168.1.20
```

- **LAN:** the app's own port (`WEBUI_PORT_*` in `.env`). It works without DNS and without Traefik.
- **HTTPS:** the hostnames from Traefik's router rules, with the web UI's path where upstream's router only matches
  that path: Plex `https://plex.<domain>/web/`, Traefik `https://traefik.<domain>/dashboard/`, Headplane
  `https://headplane.<domain>/admin/`. The bare hostname answers 404 for these three. "via VPN" means the app runs inside Gluetun's network, so
  its port is published on the `gluetun` container. "Authentik login" means Traefik asks for an Authentik sign-in
  first.
- **Other published ports:** everything else on the host, each named from the `.env` variable that sets it.
  Ports Gluetun publishes for apps you have turned off still appear here, because upstream publishes them on
  Gluetun itself.

## Settings reference

Settings are stored in `/etc/mediastack/mediastack.conf` (0600, non-secret values only). Edit them from the menu,
or by hand followed by **Apply**.

| Key | Default | Notes |
|---|---|---|
| `FOLDER_FOR_MEDIA` | `/mediastack/media` | Library + downloads. This is the share mountpoint when remote |
| `FOLDER_FOR_DATA` | `/mediastack/appdata` | App configs + databases |
| `FOLDER_FOR_YAML` | `/mediastack/compose` | Compose file, `.env`, templates (always local) |
| `ACCESS_MODE` | asked | `internet` or `lan` (see [Access mode](#access-mode-and-certificates)) |
| `CERT_MODE` | `letsencrypt` (internet) / `selfsigned` (lan) | `letsencrypt`, `selfsigned`, `manual`, `fetch` or `push` |
| `CERT_FETCH_SOURCE` / `CERT_FETCH_CERT` / `CERT_FETCH_KEY` | blank / `fullchain.pem` / `privkey.pem` | `fetch` mode: `user@host:/folder` and the two file names in it |
| `CERT_PUSH_USER` / `CERT_PUSH_FROM` | `mscertpush` / blank | `push` mode: the local user the pushing machine logs in as, and the IPs/CIDRs it may push from (blank = any) |
| `TLS_CERT_FILE` / `TLS_KEY_FILE` | blank | Manual mode: PEM full chain + key (encrypted is fine), or the pasted copies in `/etc/mediastack/tls/`; re-read on every apply |
| `DOMAIN` | *detected / required* (`mediastack.lan` in LAN mode) | `auth.<domain>`, `sonarr.<domain>`, … |
| `CLOUDFLARE_DNS_ZONE` / `CLOUDFLARE_EMAIL` | `= DOMAIN` / blank | Traefik DNS-01 (Let's Encrypt only) |
| `LOCAL_DOCKER_IP` / `LOCAL_SUBNET` | `auto` | Or a fixed IPv4 / CIDR |
| `SERVICE_HOSTNAMES` / `SERVICE_PORTS` | blank | Per-service subdomains and LAN ports (see [Changing hostnames and LAN ports](#changing-hostnames-and-lan-ports)) |
| `TIMEZONE` | detected | |
| `MEDIA_STORAGE` | `local` | `local`, `smb`, `nfs` or `external` |
| `MEDIA_REMOTE` | | `//server/share` or `server:/export` |
| `MEDIA_SMB_DOMAIN` / `MEDIA_SMB_VERSION` | blank / `auto` | `auto` lets the kernel negotiate; or `3.1.1`, `3.0`, `2.1`, … |
| `MEDIA_NFS_VERSION` | `auto` | Or `4.2`, `4.1`, `4`, `3` |
| `MEDIA_MOUNT_OPTS` | blank | Extra comma-separated mount options |
| `MEDIA_MOUNT_REQUIRED` | `yes` | Docker waits for the mount at boot |
| `DATA_STORAGE` | `local` | `local`, `nfs` or `external` (SMB not supported for app data; see below) |
| `DATA_REMOTE` / `DATA_NFS_VERSION` / `DATA_MOUNT_OPTS` / `DATA_MOUNT_REQUIRED` | | As above |
| `SERVICE_USER` / `SERVICE_UID` / `SERVICE_GID` | `mediastack` / auto / auto | Becomes `PUID`/`PGID` |
| `ADMIN_DOCKER_GROUP` | `no` | `yes` adds your sudo user to `docker` (root-equivalent) |
| `SERVICE_PRESET` | `core` | `core`, `full` or `custom` (see [Service presets](#service-presets)) |
| `PLAYER` | `jellyfin` | `jellyfin`, `plex` or `both` (Core preset) |
| `TAILSCALE_CONTROL` | `tailscale` | `tailscale` (official service) or `headscale` (self-hosted, upstream's setup) |
| `DISABLED_SERVICES` | from preset | Never started; folders kept. Editing it switches the preset to `custom` |
| `REMOVED_SERVICES` | `readarr` | Never started; no app-data folder (also applies to add-ons) |
| `VPN_TYPE` / `VPN_SERVICE_PROVIDER` | `openvpn` / *required* | Gluetun provider name (see [VPN](#vpn-gluetun)) |
| `SERVER_COUNTRIES` / `SERVER_CITIES` / `SERVER_HOSTNAMES` / `SERVER_REGIONS` | blank | Gluetun server filters, comma-separated |
| `VPN_SERVERS_UPDATE_PERIOD` | `480h` | How often Gluetun refreshes its server list (`off` = never) |
| `VPN_UPDATER_PROTON_EMAIL` | blank | ProtonVPN: account email for server-list updates (password in the vault) |
| `VPN_CUSTOM_OVPN_FILE` | blank | `custom` + OpenVPN: your `.ovpn` (path or pasted copy in `/etc/mediastack/vpn/`) |
| `WIREGUARD_ADDRESSES` | blank | WireGuard address(es), imported from a `wg0.conf` |
| `VPN_ENDPOINT_IP` / `VPN_ENDPOINT_PORT` / `WIREGUARD_PUBLIC_KEY` | blank | `custom` + WireGuard only (blanked for listed providers) |
| `EMAIL_SERVER_HOST` / `_PORT` / `EMAIL_ADDRESS` / `EMAIL_SENDER` | blank / `587` | Authentik email |
| `UPSTREAM_REPO` / `UPSTREAM_REF` / `UPSTREAM_VARIANT` | `geekau/mediastack` / pinned SHA / `full-download-vpn` | |
| `SECRETS_MODE` / `SECRETS_BACKEND` | `vault` / `auto` | See [Secrets](#secrets) |
| `CHOWN_MEDIA_RECURSIVE` | `no` | Re-own the whole library on every apply |
| `EXTRA_PACKAGES` | blank | apt packages to add |
| `BACKUP_DIR` / `BACKUP_KEEP` | `/var/backups/mediastack` / `5` | Where backups go, and how many are kept |
| `BACKUP_FORMAT` | `host` | `host` or `portable` (default for `--backup`) |
| `BACKUP_PASSPHRASE_FILE` | blank | File whose first line is the portable-backup passphrase (for scheduled backups) |
| `BACKUP_STOP_STACK` | `yes` | Stop containers while archiving so databases are consistent |

`--show-config` prints every key with its current value and meaning. `--set KEY VALUE` changes one key with the same
validation the menu uses.

Other `.env` values (ports, Docker subnet, Authentik version, …) are upstream's. Edit `.env` directly. The installer
rewrites only the keys it manages, and it appends keys that newer upstream releases introduce.

---

## Access mode and certificates

| | `internet` | `lan` |
|---|---|---|
| Reached as | `https://<app>.<domain>` through Traefik, plus each app's own port | `http://<host-ip>:<port>` for each app |
| Core preset adds | Traefik, Authentik + worker, CrowdSec, PostgreSQL, Valkey, traefik-certs-dumper | none of these (enable any of them in Custom) |
| Needs | DNS for `*.<domain>` pointing at you, port 443 forwarded | nothing outside your LAN |
| Default certificate | `letsencrypt` | `selfsigned` |

The certificate source applies whenever Traefik runs, in either mode:

- **`letsencrypt`** is upstream's behaviour: a wildcard for `<domain>` and `*.<domain>` via Cloudflare DNS-01. It
  needs `CLOUDFLARE_DNS_API_TOKEN`. DNS-01 also works for a LAN-only host if the domain is on Cloudflare.
- **`selfsigned`**: the installer creates a local CA in `/etc/mediastack/tls/` (EC P-384, 10 years) and issues a
  leaf for `<domain>`, `*.<domain>` and the host IP (EC P-256, 397 days).
  - The leaf is renewed automatically 30 days before expiry, or when the domain or IP changes.
  - **Import `ca.crt` once on each device** and every app hostname is trusted.
  - Point `*.<domain>` at the host in your local DNS (for example Pi-hole or your router).
- **`manual`**: your own certificate chain (server certificate + intermediates, **in any order**) and private key.
  For each one, the wizard (Settings → Access/certs) asks for a **file path**, or you can type **`paste`** and paste
  the PEM text.
  - The chain is listed as `subject <- issued by`, with a warning when only the server certificate is present.
  - The leaf is found by its key and installed first, followed by its issuers.
  - **Paths** suit files a renewal job such as acme.sh keeps replacing: every apply re-reads them.
  - **Pasted** PEMs are stored in `/etc/mediastack/tls/manual-cert.pem` (0644) and `manual-key.pem` (0600). The
    chain paste reads every certificate, including blank lines between them. It ends 3 seconds after the paste,
    at a line `END`, or at Ctrl-D. The key paste is hidden and ends at its `-----END … PRIVATE KEY-----` line.
    Windows line endings are fine.
  - **Encrypted keys** (PKCS#8 `ENCRYPTED PRIVATE KEY`, or traditional `Proc-Type: 4,ENCRYPTED`) are detected and
    the wizard asks for the passphrase. It verifies the passphrase (3 tries) and stores it in the vault as
    `TLS_KEY_PASSPHRASE`. Traefik cannot read an encrypted key, so every apply decrypts it into Traefik's copy
    (`traefik/certs/key.pem`, root-only 0600). A renewal job can keep writing encrypted keys with the same passphrase
    without any prompt. If the passphrase changes, set it again in Settings → Access/certs or the Secrets menu.
  - Each apply checks that the key matches, the certificate hasn't expired (warns inside 14 days) and it covers
    `*.<domain>`, then installs it.
  - When the certificate comes from **file paths**, a systemd path unit (`mediastack-cert.path`) watches the two
    files. When a renewal job replaces them, it installs them and reloads Traefik. No Apply is needed.
- **`fetch`** (pull): the pair is copied over scp from another machine (for example the OPNsense acme.sh folder).
  This happens on every apply and daily via `mediastack-cert.timer` (around 05:23, randomised by up to 30 minutes).
  Details below.
- **`push`**: another machine pushes the pair over SSH when it renews, for example the OPNsense
  `install_wildcard_cert_api.sh` deployer. The new certificate is live within seconds, and the pusher gets a
  pass/fail answer. Details below.

All file-based modes (`manual`, `fetch`, `push`) go through the same checks before anything is replaced: the
chain is ordered leaf first, the key must match, and the certificate must not be expired. After installing,
the installer makes sure Traefik **really serves** the new certificate. It connects to `127.0.0.1` with the name
`mediastack-probe.<domain>`. Traefik uses strict SNI, and a wildcard certificate covers `*.<domain>` but often not
the bare domain. It first lets Traefik reload on its own, and restarts the `traefik` container only if Traefik
answers with a different certificate. No TLS answer at all is reported as `unknown`, without a restart.

### Pull mode (`fetch`)

1. Settings → Access / certs, or Certificate menu (**K**) → 5: choose `fetch` and set the source, e.g.
   `certsync@192.168.1.1:/var/etc/acme-client/certs/<id>`, plus the two file names (`fullchain.pem`, `privkey.pem`).
2. Let it create the fetch key (`/etc/mediastack/certfetch_ed25519`), or run `--cert-fetch-key`. Then add the
   printed public key to that account on the source (OPNsense: System → Access → Users → Authorized keys).
3. Apply. Use **K → 1** or `--cert-refresh` to fetch right away.

If a fetch fails, Traefik keeps serving the last good certificate, and the timer run exits non-zero so the failure
shows in the journal (`journalctl -u mediastack-cert`). Until the first successful fetch, Traefik serves a
temporary self-signed certificate. The key must be unencrypted (use `manual` for encrypted keys).

### Push mode (`push`)

1. On the pushing machine, create a key pair. On OPNsense:
   `ssh-keygen -t ed25519 -N '' -f /root/ssl_certs/mediastack_push_ed25519`
2. Here, choose `push` (Settings → Access / certs, or **K** → 5) and let it set up the receiver. You can also use
   **K → 4**, or run `sudo mediastack-installer --cert-push-setup /path/to/mediastack_push_ed25519.pub`. This
   creates:
   - a system user, `mscertpush` by default (`CERT_PUSH_USER`), with no password and no shell access
   - its `authorized_keys` line, which pins the key to one command:
     `restrict,from="<CERT_PUSH_FROM>",command="sudo -n /usr/local/sbin/mediastack-installer --cert-receive"`
   - `/etc/sudoers.d/mediastack-certpush`, which allows that user that one command and nothing else (checked with
     `visudo`)
3. Set `CERT_PUSH_FROM` to the pushing machine's IP so the key works only from there.
4. Push: `cat fullchain.pem privkey.pem | ssh -i mediastack_push_ed25519 mscertpush@<this host>`

The receiver works like docker-dashboard's, with the same status line, so the same deployer can push to both:

- **Input:** the certificate chain (any order) followed by exactly one **unencrypted** private key, on stdin. At
  most 64 KB, read within 30 seconds. scp, sftp, shells and remote commands don't work for this user. A remote
  command is ignored.
- **Lock:** if a menu or apply run holds the lock, the push waits up to 5 minutes.
- **Output:** the last stdout line is machine-readable; diagnostics go to stderr. Exit code 0 means OK.
  ```
  DD-CERT-RECEIVE OK changed|unchanged sha256=<fingerprint> notafter=<date> live=yes|no|unknown|n/a
  DD-CERT-RECEIVE FAIL <reason>
  ```
  The `sha256=` value is the leaf's fingerprint, in the format `openssl x509 -fingerprint -sha256` prints after the
  `=`.
- **TLS checks from the pushing side need a hostname.** Traefik uses strict SNI, so a probe of `https://<IP>`
  (SNI = IP) gets no certificate. Probe `<anything>.<domain>` instead.

Until the first push, Traefik serves a temporary self-signed certificate. The pushed pair is kept in
`/etc/mediastack/certs-pushed/`. Uninstall removes the push user, its sudoers rule and the certificate units.

In `selfsigned`, `manual`, `fetch` and `push` modes the installer rewires Traefik's config:

- It removes the ACME resolver and points the TLS store, which upstream keeps `sniStrict`, at
  `/etc/traefik/certs/cert.pem`.
- It parks `traefik-certs-dumper` automatically. That container only reads Let's Encrypt's `acme.json`, and it shows
  as `auto-off` in the services list.

---

## VPN (Gluetun)

In the Core and Full presets, the download apps run **behind Gluetun**. If Gluetun cannot connect it stays
unhealthy, and Docker skips every app that waits for it. The installer therefore checks the VPN settings before
starting anything:

- **Provider:** `VPN_SERVICE_PROVIDER` must be one of Gluetun's names, which the wizard lists (for example
  `mullvad`, `nordvpn`, `protonvpn`, `private internet access`, `surfshark`). There is no default.
- **OpenVPN with a listed provider:** set `VPN_USERNAME` and `VPN_PASSWORD`. Most providers issue separate
  OpenVPN/service credentials (for example NordVPN "service credentials"), not your account login.
- **OpenVPN with `custom`:** give your `.ovpn` as a path or by pasting it. It is stored in `/etc/mediastack/vpn/`,
  copied to Gluetun as `/gluetun/custom.ovpn`, and `OPENVPN_CUSTOM_CONFIG` is set for you. Credentials are asked
  for only if the file uses `auth-user-pass`.
- **WireGuard:** give your provider's `wg0.conf` as a path or by pasting it.
  - The private key goes into the vault, and `Address` goes into `WIREGUARD_ADDRESSES`. A `PresharedKey` is
    optional: it is stored only if your file has one, and you are never asked for it.
  - Docker gives Gluetun no IPv6 by default, so an IPv6 entry in `Address` (newer ProtonVPN configs have one) is
    left out of what Gluetun gets.
  - For `custom`, the server's `Endpoint` (resolved to an IP) and `PublicKey` are also taken. Gluetun gets the
    endpoint as `WIREGUARD_ENDPOINT_IP`/`_PORT` through the managed override: upstream passes the deprecated
    `VPN_ENDPOINT_*` names, which are left blank. `custom` has no server list, so the server filters are not
    asked for and are left out of `.env`. Any filter would stop Gluetun with "the country specified is not valid".
  - For **listed providers** (ProtonVPN, Mullvad, …) the `Endpoint` and `PublicKey` are **not** used. Gluetun
    picks a server from its own list, and the provider's key works with any of its servers. A fixed
    `VPN_ENDPOINT_IP`/`_PORT` makes Gluetun look for exactly that server in its list ("target IP address not
    found"), so Apply blanks these for every provider except `custom`, including values left from an earlier
    setup.
- **Host:** `/dev/net/tun` must exist.

If something is missing, Apply stops and says what. Interactively you can choose to start anyway. If containers
still fail to start, for example because the VPN rejected the login, the installer:

- lists the containers that are not running
- shows Gluetun's last error lines
- names the likely cause: wrong credentials, a fixed endpoint, a server filter matching nothing, an unknown
  provider, a custom config problem, a rejected WireGuard key or address, a missing TUN device, an unreachable
  server, or a tunnel that is up but passes no traffic (key not accepted, or an outdated server list)

Only Gluetun's own `ERROR`/`WARN` lines are used for this, and each line is judged on its own.

**One Docker network per subnet.** Before starting, Apply checks that only one Docker network uses the stack's
subnet (`DOCKER_SUBNET`, `172.28.10.0/24` upstream). A second one, for example a duplicate `mediastack` network
left by an earlier run, gets its own host route for the same subnet. Replies to the containers then go to the
wrong bridge: outgoing traffic works, but Gluetun's WireGuard handshake answers are lost. If the duplicates belong
to MediaStack or are unused, Apply stops the stack, removes them and lets Compose recreate the network. A network
from something else that is in use stops Apply, with the choice of removing it or moving MediaStack to another
subnet. The same goes for host interfaces. A bridge left behind by a Docker network that no longer exists
(`br-<12 hex>`, no ports, often shown as `linkdown`) still has a route for the subnet. Linux keeps using a linkdown
route, so Apply deletes such a bridge. Any other interface on that subnet stops Apply.

With WireGuard, the diagnosis (and Post-install helpers → 6, `--helper vpn-check`) also reads WireGuard's own state
inside Gluetun: the interface public key, the peer, the bytes sent and received, and whether a handshake happened.
This needs `wireguard-tools` on the host. WireGuard itself never reports errors, so this tells apart three cases:

- a wrong stored key: the public key differs from the one your working config shows
- packets that get no answer: no handshake
- a working tunnel with a problem above it, such as DNS: a handshake and bytes received Normal WireGuard log lines no longer produce a "WireGuard
settings problem" hint.

Read the full log with `--logs 200 gluetun`. To run without a VPN, pick the `no-download-vpn` variant.

### Server filters

`SERVER_COUNTRIES`, `SERVER_CITIES`, `SERVER_HOSTNAMES` and `SERVER_REGIONS` are optional, comma-separated, and set
in the wizard. Blank means any server of the provider. Some providers have no regions in Gluetun (ProtonVPN, for
example), and any value then stops Gluetun with "the region specified is not valid": use countries instead.
Values that are clearly not names are rejected, for example a line from a pasted `wg0.conf`. Filters set by hand in
`.env` before v2.5.0 are taken over into the config.

### Server list updates

Gluetun picks servers from a list built into its image, which goes out of date. It can then find no server or
connect to one that no longer accepts your key. Two ways to keep the list fresh
([Gluetun wiki](https://github.com/qdm12/gluetun-wiki/blob/main/setup/servers.md)):

- **Built in:** every Gluetun image carries a server list; it is what Gluetun uses until one of the updates below
  runs. The status board's Server list card shows its date and how it is kept current. Gluetun keeps the data in
  `<data>/gluetun/servers/` (older versions: `<data>/gluetun/servers.json`).
- **Automatic** (`VPN_SERVERS_UPDATE_PERIOD`, default `480h` = 20 days; the wiki asks for at least `360h`; `off` to
  disable). Gluetun refreshes the list for your provider through the tunnel and keeps it in `<data>/gluetun/`. It
  is set as `UPDATER_PERIOD` in the managed override. **ProtonVPN is the exception**: see below.
- **Now:** Post-install helpers → 5 or `--helper vpn-servers`. This runs Gluetun's updater once and restarts Gluetun.
  It is the fix when the list is so old that no tunnel comes up. It runs **outside** the VPN, so your public IP is
  visible to the provider's API and the DNS-over-HTTPS resolver.

**ProtonVPN** only serves its server list to a logged-in account. The wizard asks for the Proton account email
(`VPN_UPDATER_PROTON_EMAIL`) and password (vault: `UPDATER_PROTONVPN_PASSWORD`), and a free account is enough for
the free servers. Without them, automatic updates are off for ProtonVPN and "update now" asks for them. The
credentials reach the updater as environment variables. They are never on this host's `docker` command line, but
inside the one-off update container Gluetun's updater takes them as arguments for the few seconds it runs.

**ProtonVPN updates run from the host, not inside Gluetun.** Before it signs in, Gluetun's ProtonVPN updater asks
GitHub's API (without a token) for the latest Proton app version. Inside the tunnel that request comes from the VPN's
shared exit IP, where GitHub's limit of 60 requests an hour is always used up. The update then fails every time
("API rate limit exceeded for <VPN IP>", shown by Gluetun as `updater crashed`), and Gluetun has no setting to avoid
it. So for ProtonVPN:

- Gluetun gets no `UPDATER_PERIOD`, and no Proton credentials in its environment.
- The `mediastack-vpn-servers.timer` runs `--helper vpn-servers` every `VPN_SERVERS_UPDATE_PERIOD` (first run an hour
  after boot), from the host's own IP.
- Gluetun and the apps behind it are recreated only when the list actually changed.
- **Unattended runs (the timer, the board's button) use the published list only**: the list Gluetun's author
  publishes ([qdm12/gluetun-servers](https://github.com/qdm12/gluetun-servers), what Gluetun images are built with).
  It needs no account and can't hit a CAPTCHA, and it is installed when it is newer than yours. It is updated every
  few months.
- **For Proton's newest list, run 8 → 5 in the installer menu.** After the published list it asks whether to sign
  in to Proton too. Proton sometimes asks for human verification (a CAPTCHA). Gluetun then shows a link and retries
  after only 20 seconds, so have a browser ready: the menu waits for Enter before it starts, shows the updater's output
  live, and prints the link prominently. After one solved CAPTCHA, Proton usually lets the host sign in without one
  for a while.
- The board's **Update server list now** sends the same job to the host. Its Server list card shows "Updated by the
  installer every 480h" and the last result (for example the provider's error when it failed). The result is kept in
  `<data>/gluetun/mediastack-servers-update.status`.

### Custom WireGuard vs. a listed provider

Provider `custom` connects to the one server in your `wg0.conf`, so it has no server list, no filters and no list
updates. Many providers that hand out `wg0.conf` files are also in Gluetun's list. With ProtonVPN, the private key
works for every Proton server. When you import a ProtonVPN `wg0.conf` (recognised by its `10.2.0.2` address) and
keep `custom`, Settings → VPN offers to switch to `protonvpn`: the key and address are kept, and Gluetun then
picks the server from your filters. Staying on `custom` still works; the status board lets you change the server
endpoint (IP, port, public key) from another config of the same provider.

### Which apps use the VPN

**Where to see it:** the status board's Gluetun tab, section "Which apps use the VPN". It lists every enabled app with
its network (VPN through Gluetun, or direct) and the IP websites see: Gluetun's public IP for apps behind it, your home
IP for the others (the board looks its own up every 10 minutes, since it is one of them). Direct apps say why they
stay off the VPN. The list comes from the installer's settings and is refreshed by every Apply. In the installer, the
URL view (main menu **L**) marks the same apps "via VPN".

The download apps, the *ARR apps, Jellyfin, Plex, Seerr, FlareSolverr, FileBot and Tdarr run inside Gluetun's
network (upstream's design): their internet traffic leaves through the VPN, and their ports are published on the
`gluetun` container ("via VPN" in the URL view).

**Chromium** is a browser, but upstream runs it on its own network, so websites see your home IP. By default the
installer moves it behind Gluetun (`CHROMIUM_VIA_VPN=yes`): Gluetun's network, its port published on Gluetun, same LAN
port and hostname. It then stops whenever the VPN is down.

**Choosing per app (main menu → V "VPN apps", or `VPN_ROUTING`).** Every app upstream runs behind
Gluetun can be switched to direct, and Chromium and Audiobookshelf can be switched onto the VPN. The setting lists only
the apps that differ from upstream, e.g. `VPN_ROUTING="plex=direct jellyfin=direct audiobookshelf=vpn"`.

- **Off the VPN:** the app gets its own network and its ports back from Gluetun (Plex also takes its extra network
  ports), and it no longer waits for or restarts with Gluetun. Its traffic uses your home IP.
- **Onto the VPN:** the app moves into Gluetun's network; its LAN port and hostname stay the same (published on
  Gluetun), and it stops whenever the VPN is down.
- **Always on the VPN:** qBittorrent and SABnzbd (never offered). Tdarr's node always follows Tdarr; off the VPN it
  finds its server at `tdarr` instead of localhost.
- **Addresses between apps:** apps inside Gluetun share `localhost`. After moving an app off, apps still behind the VPN
  that used `localhost:<port>` for it need `http://<app>:<port>` (e.g. Seerr → `http://jellyfin:8096`), and the moved
  app reaches the ones behind the VPN at `http://gluetun:<port>`. Homepage, Homarr, Heimdall, the status board and the
  URL view follow the change by themselves.
- **Applying:** after a change, menu V offers to apply it at once. Only Gluetun, the apps in its network and the moved
  apps are recreated (`up -d --no-deps --force-recreate`). Apps sharing Gluetun's network are tied to the Gluetun
  container, so they restart with it. Nothing is pulled, and Traefik, Authentik, the databases and the rest keep
  running. A full Apply applies the setting too, and its summary shows the moves ("VPN: on audiobookshelf; off
  jellyfin").

The rest stay outside the VPN on purpose: they either must use your real connection (DDNS-Updater reports your
public IP; Traefik, Authentik, CrowdSec, Tailscale and Headscale are reached from outside or by your devices), only
talk to other containers (PostgreSQL, Valkey, Unpackerr, guacd), or are dashboards and admin tools on your LAN.

### Port forwarding

| Key | Default | Notes |
|---|---|---|
| `VPN_PORT_FORWARDING` | `off` | `on` asks the VPN server for a forwarded port (Gluetun's native support: `protonvpn`, `private internet access`, `perfect privacy`, `privatevpn`; and `custom` WireGuard) |
| `VPN_PORT_FORWARDING_PROVIDER` | blank | `custom` only: whose port forwarding the server uses, e.g. `protonvpn` |
| `VPN_PF_QBITTORRENT` | `yes` | Set qBittorrent's listening port to the forwarded port |

- **ProtonVPN:** the WireGuard config must be generated with **NAT-PMP (Port Forwarding)** on, and the server must
  be a P2P one. With provider `protonvpn` the installer also sets `PORT_FORWARD_ONLY=on`, so Gluetun only picks P2P
  servers.
- **qBittorrent:** Gluetun runs `<data>/gluetun/mediastack-pf-qbittorrent.sh` (written by Apply) whenever the
  forwarded port changes, which sets qBittorrent's listening port through its Web API on `127.0.0.1`. qBittorrent
  shares Gluetun's network, so Apply turns on qBittorrent's "Bypass authentication for clients on localhost"
  (`LocalHostAuth=false` in `[WebUI]`; older versions: `WebUI\LocalHostAuth=false` in `[Preferences]`), and a start-up script (`<data>/qbittorrent-init/`, run by the LinuxServer image
  before qBittorrent starts) keeps it on. Other apps that share Gluetun's network can then reach qBittorrent's Web
  UI without a login; from the LAN or through Traefik it still asks for the password. Apply also re-sends the
  current port, and the board has "Set qBittorrent's port now".
- The forwarded port shows on the status board's Gluetun tab, with whether qBittorrent took it, and in
  `docker logs gluetun`. The hook returns to Gluetun at once and works in the background (Gluetun can't report the
  port while its hook runs); its last result is in `<data>/gluetun/mediastack-pf-qbittorrent.status`.

---

## Service presets

| Preset | Services on |
|---|---|
| **core** (default) | Gluetun, qBittorrent, SABnzbd, Prowlarr, FlareSolverr, Unpackerr, Sonarr, Radarr, Lidarr, Bazarr, Seerr, Homepage, Homarr, Heimdall, **Tailscale**, Audiobookshelf, the status board + your **player** (Jellyfin, Plex or both). In `internet` mode, also Traefik, Authentik, CrowdSec, PostgreSQL, Valkey and traefik-certs-dumper. With `TAILSCALE_CONTROL=headscale`, also Headscale and Headplane. With `DDNS_PROVIDER` set, also DDNS-Updater |
| **full** | Every upstream service except Whisparr (disabled), plus add-ons |
| **custom** | Whatever you choose in the numbered list (a new install starts from Core) |

Readarr is always removed: the project was retired upstream. Everything that is off stays one keypress away in
**Settings → Services**. A Core or Full install is brought in step with the preset of the installed version on every
Apply (new add-ons, DDNS on/off); a custom selection is never changed.

Before anything starts, the installer checks the dependencies of every enabled service:

- upstream's `depends_on` and `network_mode: service:…` links
- Traefik's need for CrowdSec and Authentik (its middlewares)
- Tailscale's need for Headscale when it is the control server

If something is missing it names the pair (for example `qbittorrent needs gluetun`) instead of letting Compose fail
later.

**Tailscale control server.** Upstream's Tailscale container logs in to *your own* Headscale at
`https://headscale.<domain>`, which needs Traefik and a public domain.

- **`TAILSCALE_CONTROL=tailscale`** (default for new installs) uses the official service instead, so it also works
  LAN-only.
  - Create a reusable auth key in the Tailscale admin console.
  - Approve the advertised subnet routes and exit node there.
- **`headscale`** keeps upstream's setup and enables Headscale and Headplane. With the Tailscale container on,
  Apply joins it to Headscale by itself:
  - creates the Headscale user `exit-node` and a reusable pre-auth key (365 days) and stores it as `TAILSCALE_AUTHKEY`
    (a Tailscale.com key can't log in to Headscale)
  - points the container at `https://headscale.<domain>` through Traefik, with that name mapped to Traefik's fixed
    address on the stack network (`extra_hosts`), so it doesn't depend on DNS or port forwarding. HTTPS is needed:
    after any failed attempt, current Tailscale versions retry the control server on port 443 only ("TLS forced: no
    port 80 dialed"), which plain `http://headscale:8080` can't answer. With a self-signed certificate the container
    also trusts the local CA. Without Traefik it falls back to `http://headscale:8080`.
  - sets aside the container's saved login when its login URL changes (`<data>/tailscale/tailscaled.state.bak-<time>`)
    and removes the container's old nodes from Headscale, so the fresh login is the only `exit-node`
  - turns on IP forwarding inside the container (`sysctls`), which the advertised subnets and exit node need
  - approves its advertised subnets and exit node in Headscale. Apply updates upstream's Headscale config for
  Headscale 0.29+ (removed `randomize_client_port`, moved `ephemeral_node_inactivity_timeout`). Headplane needs
  Headscale running: its health check is Headscale's, and Traefik doesn't route to an unhealthy container.
  Headplane is at `https://headplane.<domain>/admin/`. Sign in with the Headscale API key that Apply creates on the
  first start (valid 365 days, kept in the vault as `HEADSCALE_API_KEY` and shown once on the terminal). Show it again
  or create a new one with **Post-install helpers → 9** (`--helper headscale-key`).
  Headscale itself has **no web page**: `https://headscale.<domain>` is its API for Tailscale clients and Headplane,
  and its root page is blank by design. Dashboards show it without a link.
- **Switching back** to `tailscale` needs a Tailscale.com auth key again (Secrets) and a fresh login (move
  `<data>/tailscale/tailscaled.state` aside).
- **Running both:** the Tailscale container and Headscale are different things, so both can run. The Tailscale
  container is a node (subnet router and exit node) and Headscale is a control server. With
  `TAILSCALE_CONTROL=headscale` the container joins your Headscale tailnet. With `tailscale` it joins Tailscale's
  tailnet, while Headscale can still serve a separate tailnet for other devices. Create the key with
  `docker exec headscale headscale preauthkeys create --user <user> --reusable` once Headscale runs.

---

## Storage: local, SMB, NFS, external

Upstream MediaStack documents `FOLDER_FOR_MEDIA` and `FOLDER_FOR_DATA` on "Linux, Windows, macOS, Synology or NFS"
filesystems. The installer supports these storage types:

| Type | Use for | Media | App data |
|---|---|:-:|:-:|
| `local` | Disks on this host | ✓ | ✓ (recommended) |
| `smb` | SMB/CIFS: Windows file servers (NTFS), Samba, macOS sharing, Synology / TrueNAS / QNAP SMB | ✓ | — |
| `nfs` | NFS v3/v4.x: Linux, TrueNAS, Synology, QNAP, Unraid | ✓ | ✓ |
| `external` | A mount you manage yourself (fstab, autofs, systemd units). The installer only checks it is mounted | ✓ | ✓ |

### How managed shares work (`smb` / `nfs`)

On every apply the installer:

1. Installs `cifs-utils` or `nfs-common` if missing.
2. Writes **one fstab entry** tagged `# mediastack-installer:MEDIA` (or `:DATA`), with `_netdev,nofail` so the share
   mounts at boot and a missing share never blocks boot. A backup of the original is kept in
   `/etc/fstab.mediastack.bak`.
3. For SMB, writes a credentials file `/etc/mediastack/media.smbcred` (0600 root) from the encrypted vault. The
   kernel's `mount.cifs` can only read credentials from a plaintext file, so this file must exist.
4. Mounts SMB shares with `uid/gid` = the service account and `0775` modes, so every container sees files it owns.
   With NFS, ownership comes from the server.
5. Adds a systemd drop-in, `docker.service.d/mediastack-mounts.conf`, with `RequiresMountsFor=`. Docker therefore
   starts only after the share is mounted. Set `*_MOUNT_REQUIRED=no` to disable this.
6. Marks the **empty local mountpoint immutable** (`chattr +i`). If the share ever fails to mount, downloads cannot
   silently fill your local disk.
7. Verifies the mount and **tests a write as the service account** before starting anything.

Changing the share, its options, or its type remounts it, stopping the stack first if needed. Switching back to
`local` unmounts the share and removes the fstab entry and credentials.

**Safety:** if the local folder already contains files, the installer refuses to mount over them (they would be
hidden) and prints the exact `rsync` steps to move them onto the share first. A folder that holds only the
installer's own empty skeleton is cleaned up automatically.

### Windows / NTFS shares

- Use `smb` with `//server/share`. You can also type `\\server\share`; it is converted.
- Give the account **Modify** rights in both the share permissions and the NTFS ACLs.
- `MEDIA_SMB_VERSION=auto` works with Windows 8/Server 2012 and later. Pin `3.1.1` if you want to enforce it.
- **Hardlinks work on NTFS over SMB.** Keep downloads (`torrents/`, `usenet/`) and the library (`media/`) on the
  same share, as the default layout does, so the *ARR apps can hardlink instead of copying.
- Run **Settings → T) Test** first. It mounts the share temporarily and reports whether the service account can
  write and hardlink there.

### NFS shares

- Use `server:/export/path`. IPv6 is also accepted as `[fd00::5]:/export`.
- With `root_squash` (the usual default), root on this host cannot chown. The export must let the service account's
  UID/GID write, either through matching ownership on the server or a fixed `SERVICE_UID`/`SERVICE_GID` set before
  the first install. The installer falls back to creating folders as the service account when root is refused.

### Why app data can't be on SMB

PostgreSQL requires its data directory to be `0700`/`0750` and owned by its user. Traefik refuses an `acme.json`
looser than `0600`. CIFS fakes ownership and modes for the whole mount, so both fail, and SQLite locking over SMB
is unreliable. NFS works. Local disk is best.

---

## Services: on / disabled / removed

**Settings → 7** (Custom preset) lists every service in the selected compose variant. You cycle a service through three states by
entering its number:

| State | Effect |
|---|---|
| `on` | Runs normally |
| `disabled` | Never started (Compose `disabled` profile); its folders are still created |
| `removed` | Never started; no app-data folder is created; skipped by the API-key helper |

Defaults:

- **Readarr is `removed`.** The project was retired upstream.
- **Whisparr is `disabled`.**

The upstream compose file is never edited. Exclusions live in a managed `docker-compose.override.yaml`. If you
already keep your own override file, the installer leaves it alone and tells you exclusions are not applied.

Add-ons are marked `+` in the list and use the same three states.

The dependency check warns as you toggle, and **refuses to apply** while an enabled service needs a disabled one.
Unpackerr and some dashboards still reference removed apps and will log harmless connection errors.

---

## Add-ons and patched services

Everything the installer adds or changes lives in the managed `docker-compose.override.yaml`. The upstream compose
file stays untouched.

### Homarr 1.x (homarr-labs)

Upstream still ships the legacy `ghcr.io/ajnart/homarr` (0.x) image. The installer replaces it with
**`ghcr.io/homarr-labs/homarr:latest`**:

- **Image and port:** the homarr-labs image, on the same `WEBUI_PORT_HOMARR` → 7575.
- **Mounts:** only `/appdata` (`<FOLDER_FOR_DATA>/homarr/appdata`) and a **read-only** Docker socket. `volumes: !override`
  drops the old 0.x mounts.
- **Encryption key:** a `SECRET_ENCRYPTION_KEY` (64 hex characters) is generated once into the vault and injected at
  runtime.
- **Not migrated:** existing 0.x boards in `homarr/configs` are left untouched. Recreate them in 1.x, or follow
  Homarr's migration guide.

Homarr is on in the Core and Full presets. Its apps are filled by Apply (see [Homarr and Heimdall](#homarr-and-heimdall)).

### Homarr and Heimdall

Apply fills both dashboards with the same apps as Homepage: every enabled service with a web page, grouped (Media,
Downloads, Library, Access & security, Tools), linked to `https://<app>.<domain>` with Traefik or `http://<ip>:<port>`
without. Both are changed from a throwaway `python:3.13-alpine` container, so the host needs no Python, SQLite or curl.

- **Heimdall:** tiles are written into its database (`<data>/heimdall/www/app.sqlite`) on the home dashboard,
  pinned, coloured by group. The service description is the tile's tooltip. Managed tiles are tracked in a
  `mediastack_managed` table in the same database (Heimdall ignores it); they are updated
  on every Apply and removed when the service is turned off. Your own tiles are never touched. On a first install
  the tiles appear once Heimdall has created its database (Apply waits up to a minute, otherwise the next Apply).
- **Homarr:** the API needs a key, which only exists after Homarr's first-start setup:
  1. Open Homarr, create the admin user (onboarding).
  2. **Management → Tools → API**: create an API key.
  3. **Post-install helpers → 8** (`--helper homarr-key`): stores the key in the vault (`HOMARR_API_KEY`) and adds
     the apps.

  Apps go into Homarr's **app library** with a status ping on the LAN address; their descriptions start with
  `[MediaStack]`, which marks them as managed. Placing them on a board is up to you (Homarr boards are free-form
  layouts). Apps you created yourself are never changed.

### Status board (Tailscale, Headscale, Gluetun, CrowdSec, DDNS)

An add-on included in the Core preset: one page with up to five tabs (Tailscale and Headscale each appear when
that service is on), at **`https://status.<domain>`** (Authentik
sign-in) or **`http://<host-ip>:13380`** (read-only). Its Python source is embedded in the installer and written to
`<data>/statusboard/app` on every apply. It runs in a stock `python:3.13-alpine` container (read-only filesystem,
no capabilities, **no Docker socket**) and uses each tool's own API:

| Tab | Shows | Can do | Through |
|---|---|---|---|
| **Tailscale** | state, tailnet, this node, advertised routes/exit node, home relay; every peer with online state, IP, OS, direct/relay connection, traffic, last seen | ping a peer; a link to **Tailscale's own web interface** (`http://<tailscale-ip>:5252`, enabled by Apply) for exit node, routes and SSH changes | LocalAPI over the `tailscaled` socket (shared `<data>/tailscale/run`, read-only mount) |
| **Headscale** | health, nodes (online, user, IPs, approved routes and routes **waiting for approval**, last seen, key expiry, tags), users | read-only; a link to **Headplane** for users, routes, nodes and keys | Headscale's REST API with the board's own API key (`STATUSBOARD_HEADSCALE_KEY`, created by Apply, separate from the Headplane sign-in key so either can be revoked alone) |
| **Gluetun VPN** | VPN state, provider/type, public IP and location, forwarded port, when the server list was last updated (and how many servers) | restart / stop / start the VPN, update the server list now; **change the server selection** from dropdowns built from Gluetun's server list (countries, regions, cities, hostnames, with server counts; "N servers match" as you choose), or for provider `custom` WireGuard the **server endpoint** (IP, port, public key); **port forwarding on/off**; recreate Gluetun | control server with a generated API key (`HTTP_CONTROL_SERVER_AUTH_DEFAULT_ROLE`) |
| **DDNS** | provider, records, last update and current IP per record (from DDNS-Updater's `updates.json`), a link to its page | **add, edit and remove records** for any provider (a form built from the provider's documented settings; secrets are write-only), refresh the provider list | DDNS-Updater's data folder, read-only |
| **CrowdSec** | metrics (alerts, log lines read and parsed, bouncer requests); active decisions counted by origin: your detections (`crowdsec`), manual bans (`cscli`), the community blocklist (`CAPI`) and subscribed lists, your own listed in full, the community ones folded away; an "Is an IP blocked?" lookup; recent alerts | ban an IP or range (duration, reason), unban | LAPI: the Traefik bouncer key for decisions, a `statusboard` machine login (registered by Apply) for alerts/ban/unban; metrics on :6060 |

**Changes need the HTTPS address.** Actions are accepted only when the request comes through Traefik with an
Authentik user (`X-authentik-username`). The LAN port is read-only, and every change is logged with the user name.

**Server selection and DDNS record changes** recreate a container, which only the host can do. The board writes a validated request
file into `<data>/statusboard/requests`. The `mediastack-requests.path` systemd unit then runs
`mediastack-installer --process-requests`, which:

- accepts only whitelisted actions and validated values
- sets the filters or records, runs Apply and writes the result back. The board's "Recent change requests" table shows it.

These runs are logged as `request-*.log` in `/var/log/mediastack/`.

### Apps that check their hostname

**SABnzbd** refuses requests for hostnames it doesn't know ("Access denied - Hostname verification failed"). With
Traefik enabled, Apply adds `sabnzbd.<domain>` to `host_whitelist` in `<data>/sabnzbd/sabnzbd.ini`. SABnzbd rewrites
that file when it stops, so Apply stops it, edits the file and starts it again. This happens only when the entry
is missing; on a first install, Apply waits up to a minute for SABnzbd to create the file.

### Homepage dashboard

Apply generates Homepage's `services.yaml` and `docker.yaml` (in `<data>/homepage/`) from the services that are
enabled:

- **Groups:** Media, Downloads, Library, Access & security, Tools, Infrastructure (status only), plus Other for
  anything new.
- **Each app:** icon, description, and a link: the HTTPS hostname when Traefik is on, otherwise
  `http://<host-ip>:<port>`. Each app also shows a live **container status** read from Docker.
- **Widgets:** Sonarr, Radarr, Lidarr (and Readarr) get API widgets (queue, wanted, …) once their keys are in the
  vault. Post-install helpers → 4 reads and stores them; then Apply. The keys reach Homepage as `HOMEPAGE_VAR_*`
  variables, never in the file.
- **Who owns the files:** a file with the marker line `# managed-by: mediastack-installer …` is rewritten on every
  apply. Homepage's own first-start samples are replaced, and kept once as `*.orig`. Delete the marker line to edit
  a file yourself; the installer then leaves it alone.
- **Access by IP:** `HOMEPAGE_ALLOWED_HOSTS` also accepts `<host-ip>:<port>` and `localhost:<port>`, so
  `http://<host-ip>:<port>` works as well as `https://homepage.<domain>`.


**Link checks (`HOMEPAGE_LINK_CHECKS=yes`, default).** Every tile with a link gets Homepage's `siteMonitor`: a
status dot with the response time, on top of the container state Homepage already shows from Docker. Homepage
calls the tile's own link, so a missing Traefik route or wrong path (a 404 or other error above 403) shows as down,
while Authentik's sign-in redirect counts as up. To make the check take the same route as a browser, whatever
your server's DNS knows and whatever host port Traefik uses, the installer:
- gives Traefik a fixed address on the stack network, the last one in `DOCKER_SUBNET` (`172.28.10.254` by default)
- maps every app hostname to it in Homepage's container (`extra_hosts`)

Homarr already checks each app (its status dot pings the app's LAN address); Heimdall has no link checks.

### Authentik sign-in (forward auth)

With Traefik and Authentik enabled, every app hostname goes through Authentik's sign-in. The installer sets this up
with no clicks in the admin console:

- **Blueprint** `<data>/authentik/blueprints/mediastack-forward-auth.yaml`, mounted read-only into Authentik's server
  and worker as `/blueprints/mediastack`. It is rewritten on every apply, and Authentik applies it when it changes.
  It creates or updates:
  - the proxy provider **Provider for Authentik**: *Forward auth (domain level)*, external host
    `https://auth.<domain>`, cookie domain `<domain>`, default authorization/authentication/invalidation flows
  - the application **Authentik** (slug `authentik`) using it
  - the **authentik Embedded Outpost**: serves that provider, with `authentik_host: https://auth.<domain>/`. Without
    it, the outpost sends browsers to `http://0.0.0.0:9000/...`.
  These names match upstream's manual steps, so objects you created by hand are updated in place, not duplicated.
  Changes you make to these three objects in the admin console are overwritten when the blueprint is re-applied;
  use other names for your own objects.
- **First admin password:** `AUTHENTIK_BOOTSTRAP_PASSWORD` is generated into the vault and passed to Authentik.
  Authentik uses it only when it creates `akadmin` on a new database. Reveal it with Secrets → 4. On an Authentik
  that is already set up, set the password with Post-install helpers → 3.

Sign in once at any app hostname, and the cookie covers all of `*.<domain>`.

### CrowdSec bouncer (Traefik plugin)

Every HTTPS router upstream uses the `traefik-bouncer@file` middleware, which is the CrowdSec bouncer
**plugin**. Two things make it work without manual steps:

- **Own LAPI key.** Upstream ships a sample `crowdsecLapiKey` that no CrowdSec knows; with it the bouncer refuses
  requests. The installer generates `CROWDSEC_BOUNCER_KEY` (vault) and writes it into Traefik's `dynamic.yaml` on
  every apply. CrowdSec registers it at start (`BOUNCER_KEY_traefik`). The status board reads decisions with its own
  key (`STATUSBOARD_CROWDSEC_KEY`, shown as `statusboard` in `cscli bouncers list`).
- **Parsers.** `<data>/crowdsec` is mounted over CrowdSec's `/etc/crowdsec`, so only the collections in `COLLECTIONS`
  are installed: `crowdsecurity/linux` (the base parsers: without it no log line passes the first stage and nothing is
  detected), `crowdsecurity/traefik` and `crowdsecurity/http-cve`. After each Apply the installer runs the latest
  Traefik log line through `cscli explain` and warns if it is not parsed; the board's CrowdSec tab shows the same
  warning when lines are read but none parsed.
- **Plugin download retry.** Traefik downloads the plugin from plugins.traefik.io when it starts. If that fails
  (no internet yet, a timeout, an integrity-check error), plugins stay off. The middleware then doesn't exist and
  every hostname answers **404** ("middleware traefik-bouncer@file does not exist"). After starting, Apply checks
  Traefik's API, restarts Traefik once if the plugin is missing, and shows Traefik's plugin messages if the retry
  fails too.

Enrolling in the CrowdSec console (`cscli console enroll …`) is optional and stays a manual step.

**Is it working?**

| Check | Healthy |
|---|---|
| `sudo docker exec crowdsec cscli metrics show acquisition` | "Lines parsed" grows with "Lines read" |
| `sudo docker exec crowdsec cscli bouncers list` | `traefik@<Traefik's IP>` with a recent "Last API pull" once internet visitors arrived (LAN clients are trusted and never checked) |
| `sudo docker exec crowdsec cscli alerts list` | your own detections over time |
| Ban a phone's mobile-data IP for 5 minutes (board or `cscli decisions add --ip … --duration 5m`) | that phone gets **403** on your HTTPS addresses |

### Tailscale

With `TAILSCALE_CONTROL=tailscale`, only `TS_EXTRA_ARGS` is overridden: the same exit node and routes, without
`--login-server`.

### Audiobookshelf (add-on)

**Audiobookshelf** is on in Core and Full:

| | |
|---|---|
| Image | `ghcr.io/advplyr/audiobookshelf:latest` (official) |
| Runs as | `user: PUID:PGID`, the service account. ABS does not support PUID/PGID environment variables |
| Web UI | `http://<host>:13378` (`WEBUI_PORT_AUDIOBOOKSHELF` in `.env`, added once and then yours to change) and `https://audiobookshelf.<domain>` via Traefik |
| Network | `mediastack` bridge, not behind Gluetun (it serves media and needs no VPN); main menu V can move it behind Gluetun |
| `/config`, `/metadata` | `<FOLDER_FOR_DATA>/audiobookshelf/{config,metadata}`. `/config` is SQLite and ABS warns against network storage, so the installer warns if app data isn't local |
| `/audiobooks` | `<FOLDER_FOR_MEDIA>/media/audio`, upstream's audiobook folder, so downloads land where ABS reads them |
| `/podcasts` | `<FOLDER_FOR_MEDIA>/media/podcasts` (created) |
| `/books` | `<FOLDER_FOR_MEDIA>/media/books` (ebooks) |

In ABS, create libraries pointing at `/audiobooks`, `/podcasts` and/or `/books`.

The Traefik route deliberately has **no Authentik forward-auth**. ABS has its own login, and its mobile apps call
the API directly, which forward-auth would break. It keeps upstream's security headers and CrowdSec bouncer.

**Sign in with Authentik (OpenID Connect).** Instead of forward-auth, ABS signs in through Authentik itself, which its
web page and mobile apps both support:

- **Authentik side, every Apply:** a blueprint (`<data>/authentik/blueprints/mediastack-audiobookshelf.yaml`) creates
  the OAuth2 provider and the "Audiobookshelf" application.
  - The client secret (`ABS_OIDC_CLIENT_SECRET`, generated) stays in the vault; Authentik reads it from its containers'
    environment (`!Env`), so it is not in the file.
  - Callbacks are allowed for `https://audiobookshelf.<domain>` and the LAN address, plus the ABS app (`audiobookshelf://oauth`).
- **ABS side, once:** Post-install helpers → **A**. Paste an ABS admin API key (ABS: Settings → API Keys); it goes to the
  vault (`ABS_API_KEY`). The installer sets ABS's authentication settings through its API (the key and the settings
  travel in a curl config held in memory, never on a command line). Every later Apply checks them and corrects them if
  they changed.
- **Result:** ABS's login page shows **Login with Authentik**. An Authentik user signs in as the ABS user with the same
  username. No accounts are created automatically, so add the user in ABS first. The local login stays available as a
  fallback.
- **Reaching Authentik:** ABS calls Authentik server to server. Its container (or Gluetun's, when ABS is behind the
  VPN) maps `auth.<domain>` to Traefik's address on the stack network, so no port forwarding is needed. Authentik's
  certificate must be trusted: a real certificate, as with Let's Encrypt or your own.

---

## Dynamic DNS (DDNS-Updater)

DDNS-Updater keeps public DNS records pointed at your current public IP. **Its own web page is status-only**: it has
no editor, its records come from a JSON config. The installer builds that config for **any provider DDNS-Updater
supports**. Records are set in **Settings → E) Dynamic DNS** or on the status board's DDNS tab, which goes through
the same validation.

| Key | Default | Notes |
|---|---|---|
| `DDNS_PROVIDER` | `none` | `none` (DDNS-Updater off in the presets), `records` (records edited by the installer) or `custom` |
| `DDNS_CONFIG_FILE` | blank | `custom`: your own `config.json`, copied to `<data>/ddns-updater/` |

### Records mode

- **Provider list.** The installer downloads DDNS-Updater's provider documentation from GitHub (the latest
  release, or `main` if that fails) and builds a catalogue of every provider with its settings: required and optional
  fields, alternatives (for example "token, or email + key"), types and help text. The catalogue lives in
  `/var/lib/mediastack-installer/ddns-catalog.json`.
  - It is downloaded on first use.
  - Apply re-downloads it once it is a week old.
  - **P** in the menu, or **Refresh provider list** on the board, downloads it now.
  - If a download fails, the stored list is kept.
- **Sample configs.** The download also keeps each provider's example config from its docs page. Picking a
  provider shows it, so you see the exact settings that provider takes before you fill anything in.
- **Records.** **A** adds a record: pick the provider from the numbered list, look at its example, then choose:
  - **F) Form** (default): one prompt per field, required ones first, Enter skips an optional one.
  - **J) Edit as JSON**: the record opens in your editor (`$EDITOR`, else nano or vi). A new record starts from the
    provider's example; an existing one shows its values with secrets as `"<stored>"`. Replace a secret to change it,
    leave `"<stored>"` to keep it, delete a field to remove it. The file is held in `/dev/shm` (memory, mode 600) while
    open and removed afterwards. A whole `config.json` with one record in `settings` is accepted too.
  - **C** clones a record: a new record of the same provider, prefilled with the original's values. Its secrets are
    copied inside the vault (Enter / `"<stored>"` keeps the copy). Change the domain or host: a second record with the
    same provider and domain is refused.
  - **E** edits a record (form or JSON), **R** removes one.
  - **Changes are saved, then applied together.** Saving a record (menu or board) does not touch DDNS-Updater. The menu
    and the board show "N change(s) not applied yet". Applying recreates only DDNS-Updater, once, with every change:
    in the menu, the question when you leave the records screen; on the board, the **Apply changes** button. A full
    Apply also applies them. A changed token counts as a change to its record.
  - **L** shows DDNS-Updater's log (last 60 lines). A failed update shows the provider's answer there.
  - The list shows each record's **DDNS-Updater status**, read from its own page: Success, Up to date, or Failure with
    the reason (for example `Failure (HTTP status 403: Authentication error), 2m ago`).
  - Every record is checked against the provider's rules before it is saved. A missing token, a non-number TTL,
    invalid JSON or a secret still set to the docs' example value is refused with the reason.
- **Secrets.** Tokens, passwords, keys and secrets go into the encrypted vault as `DDNS_<ID>_<FIELD>`, never into
  `ddns-records.json` or the board. When editing, leave a secret blank to keep the stored one. In the managed
  override's `CONFIG`, secrets are `${MS_DDNS_…}` references that Compose fills in at start, so they are not written to
  a file. Removing a record removes its secrets.
- **Board.** The DDNS tab shows the records and the status DDNS-Updater reports for each. Over HTTPS, signed in, it
  can add, edit, **clone** and remove records, with a **Form / Edit as JSON** switch and the provider's example. Each
  record shows DDNS-Updater's live status (failures in red, with the reason); the board reads it from DDNS-Updater's
  page over the stack network (`DDNS_INTERNAL_URL`). In the form,
  secret fields are password inputs; in JSON, secrets show as `"<stored>"`. Stored secrets are never sent back to the
  browser. Changes go through the request queue (see the status board section), and the request log
  never records field values.
- **Older configs.** A `DDNS_PROVIDER=cloudflare` setup (`DDNS_RECORDS`, `DDNS_CF_ZONE_ID`, `DDNS_TTL`,
  `DDNS_PROXIED`, `DDNS_IP_VERSION`) is converted to records on the next Apply or the next visit to Settings → E. The
  Cloudflare token is copied to each record's own vault key. `CLOUDFLARE_DNS_API_TOKEN` stays in the vault for
  Let's Encrypt.

Status shows any problem, for example a required field that is missing.

**Why did an update fail?** DDNS-Updater keeps no log file and has no API. Its reason is in two places, both reachable
from the installer and the board:

| Where | What it shows |
|---|---|
| Status board → DDNS, or Settings → E (status column) | DDNS-Updater's own "Update Status" per record, e.g. `Failure (bad token), 3m ago` |
| Settings → E → **L**, Containers → ddns-updater → logs, or `sudo docker logs --tail 60 ddns-updater` | the full log: config errors at start (a record it rejects), each provider's answer |
| DDNS-Updater's own page (link on the board) | the same status table |

If the status says DDNS-Updater's page is not answering, it is stopped or restarting (usually a record it rejects at
start); the log has the reason.

Board requests are written into `<data>/statusboard/requests`. The board runs as root with every capability dropped,
so that folder must be owned by root; Apply resets its owner (a recursive `chown` of the data folder used to block
every board change with "Permission denied").

## Secrets

Secrets live encrypted in `/etc/mediastack/secrets.enc`. They are never logged and never placed on a command line.

- **Prompted:** VPN credentials, Cloudflare token, Tailscale key, SMTP password, Plex claim, and the WireGuard keys
  when `VPN_TYPE=wireguard`.
- **Collected from Settings:** OpenVPN username/password, WireGuard private/preshared keys (from `wg0.conf`),
  the SMB username and password for the media share, and the passphrase of an encrypted manual TLS key
  (`TLS_KEY_PASSPHRASE`).
- **Generated once and reused:** the PostgreSQL password, Authentik secret key, headplane cookie secret and Homarr's
  `SECRET_ENCRYPTION_KEY`.
- **Asked for only when used:** for example, the Cloudflare token only when Traefik runs with Let's Encrypt, and `PLEX_CLAIM` only when Plex is on.
- **Collected by a helper:** *ARR API tokens, Homarr's API key (`HOMARR_API_KEY`; stays in the vault, not in `.env`).
- **Per DDNS record:** `DDNS_<ID>_<FIELD>` (Settings → E or the status board).

| Backend | When | Protection |
|---|---|---|
| `systemd-creds` | `auto` on systemd ≥ 250 | Bound to TPM2 (if present) and the host key |
| `openssl` | Fallback | AES-256-CBC, PBKDF2 250k rounds, root-only key file |

| Mode | Behaviour |
|---|---|
| `vault` (default) | Secrets stay out of `.env` and are injected into the `docker compose` process at runtime. Plain `docker compose` in the folder fails validation, so use the wrappers or `--compose` |
| `env` | Secrets are written to `.env` (0600 root) for compatibility with plain `docker compose` and the upstream scripts |

> **Back up your secrets.** A TPM-bound vault cannot be read after an OS reinstall. A **portable backup**
> (`--backup --portable`) carries them safely. **Secrets → Export / Import** still works for plaintext key=value
> backups. After changing `SECRETS_BACKEND`, run `--rekey`.

The vault protects secrets at rest and in stray copies. It does not protect against root on a running host, since
`docker inspect` shows container environments.

---

## Backup and restore

| | `host` (default) | `portable` |
|---|---|---|
| Command | `--backup` | `--backup --portable` (or `BACKUP_FORMAT=portable`) |
| File | `mediastack-YYYYMMDD-HHMMSS.tar.gz` (0600) | `mediastack-YYYYMMDD-HHMMSS.msbak` (0600) |
| Contains | `/etc/mediastack` (settings, vault **and its key**, TLS CA, SMB credentials), compose folder, app data | settings, **decrypted** secrets, TLS CA, compose folder and app data, all inside one archive encrypted with your passphrase (AES-256-CBC, PBKDF2-SHA256 × 600,000) |
| Restores on | this host (a `systemd-creds`/TPM vault cannot leave it) | **any** host |

- **Media is never included.** Plex and Jellyfin caches and transcodes are skipped.
- With `BACKUP_STOP_STACK=yes`, containers are stopped while archiving, so PostgreSQL and the SQLite databases are
  consistent. They start again afterwards, even on failure.
- The newest `BACKUP_KEEP` backups are kept.

**Restore** with `--restore FILE` (or **Backup / restore → 4**, keyword `RESTORE`). `FILE` may be a path, a name in
`BACKUP_DIR`, or a file next to the installer. Restore:

1. stops the stack
2. moves the current folders aside as `*.pre-restore-<timestamp>` (mountpoints are restored over in place)
3. extracts the archive
4. re-creates the service account if needed, and applies

A **portable** restore onto a **fresh host** adopts the backup's settings and resets the host-specific ones:

- the UID/GID become auto, `SECRETS_BACKEND` becomes auto, and a foreign fixed IP becomes auto
- the vault is re-encrypted with this host's backend
- Docker is installed if missing

A wrong passphrase or a damaged file is detected before anything changes. Archives that contain `..` paths, or paths
outside the MediaStack folders, are refused.

For scheduled portable backups, use `BACKUP_PASSPHRASE_FILE` (0600) or `--passphrase-file`.

---

## Service account

The default is a dedicated **`mediastack` system account**:

- nologin shell and no home directory
- **not** a member of the `docker` group, which is root-equivalent

LinuxServer/hotio images drop to `PUID`/`PGID` internally, so the containers don't need Docker access. You
administer the stack with `sudo`.

- **Local storage:** the account owns app data (`chown -R`) and the media structure, with setgid `2775` directories.
- **SMB:** ownership comes from the mount options (`uid=`/`gid=`), so any UID works.
- **NFS:** set `SERVICE_UID`/`SERVICE_GID` to match the export's owner before the first install.
- **Migrating from a `docker` user:** app data is re-owned automatically. For local media, you get a one-time offer
  to re-own it.

PostgreSQL's folder is excluded from the `2775` pass. Seerr's folder is owned by UID 1000, as upstream requires.

---

## Automatic updates

**A) Automatic updates** in the main menu sets a schedule: `off` (default), `daily` or `weekly`, at a time you
choose (default Sunday 04:17; containers with a new image restart, so pick a quiet hour). A systemd timer
(`mediastack-update.timer`, a few minutes of random delay, catches up after the host was off) then runs
`mediastack-installer --auto-update`, which is **Apply with pull**:

- new images are pulled and only the containers whose image changed are recreated
- the managed override, patches and add-ons stay applied, and Gluetun's apps are recreated with it (an external
  updater such as Watchtower would recreate containers outside these rules)
- **Services not to update** (`AUTO_UPDATE_EXCLUDE`, picked from the numbered list) are not pulled and keep their
  current image. Services that share an image (Authentik and its worker) are updated together.
- **Old images** are removed afterwards (`docker image prune`, unused images only; `AUTO_UPDATE_PRUNE=no` keeps them)
- an update waits for an open menu session or a running Apply, and is skipped (and recorded as skipped) after 30 min

The menu and the status screen show the schedule, the next run, and the last result (when, ok / failed / skipped,
which images were updated). Each run has its own log, `update-*.log` in `/var/log/mediastack/`, also opened from the
menu. **Update now** in the same menu runs one at once.

## Upstream pinning and upgrades

- `UPSTREAM_REF` defaults to a tested commit SHA. Each SHA is downloaded once and cached. If the tarball download
  is blocked, the installer falls back to `git clone`.
- **To upgrade,** set a new SHA (Settings → 9, or `--ref <sha>`), then run **Apply + pull**:
  - Upstream working files are refreshed.
  - Previous versions are saved in `<compose>/.backup/<timestamp>/`. Re-apply any hand edits from there.
  - `.env` is preserved, and new upstream keys are appended.
- A branch or tag name works too, but it is re-downloaded on every run and you get a warning.
- If upstream's folder layout changes, you get a warning that the installer needs updating.

## Upgrading from v1.x

Run v2.0.0 once with **Apply** (or `--install`, answering *no* to "review every section"). An existing
`/etc/mediastack/mediastack.conf` keeps its behaviour, because settings it doesn't contain get their old values:

- `ACCESS_MODE=internet` and `CERT_MODE=letsencrypt`
- `SERVICE_PRESET=custom`, so your disabled/removed lists are untouched
- `TAILSCALE_CONTROL=headscale` (upstream's login server) and `PLAYER=both`

**What does change: Homarr moves to homarr-labs (1.x)** if you run it. Its new data lives in `homarr/appdata`, and
0.x boards are not migrated. To keep the legacy image instead, set Homarr to `removed` and run your own override.

Make a backup first: `--backup`.

## Post-install helpers

These are native versions of upstream's scripts. Unlike upstream's versions, they **never print the database
password**.

| Helper | Does |
|---|---|
| Secure Authentik DB | Waits for PostgreSQL and applies upstream's grants |
| Guacamole DB | Apply does this by itself whenever Guacamole is on: creates the database if missing, loads the schema if its tables are missing, grants access and restarts Guacamole. The first login is `guacadmin`/`guacadmin`, so change it |
| Reset akadmin | Runs `ak changepassword akadmin` once Authentik is healthy |
| *ARR API keys | Reads each app's key and optionally stores the keys in the vault for unpackerr/homepage |
| VPN check | Settings problems, Gluetun's health, its recent errors with hints, and (WireGuard) the handshake state read inside Gluetun's network namespace (`--helper vpn-check`) |
| Traefik check | Routers Traefik could not build (and why), whether its config files (`@file` middlewares, certificate) loaded, the certificate it serves, and recent errors (`--helper traefik-check`) |
| Homarr: API key | Stores the API key you created in Homarr in the vault and adds the apps (`--helper homarr-key`) |
| Headscale: API key | Shows the stored Headscale API key for Headplane sign-in and the keys Headscale knows, and can create a new one (`--helper headscale-key`) |
| Update VPN server list | Runs Gluetun's server-list updater once and restarts Gluetun (`--helper vpn-servers`; see [Server list updates](#server-list-updates)) |

## Uninstall

- **Stack only** (`UNINSTALL`):
  - Runs `compose down --volumes --rmi all` for this project only.
  - Deletes the compose and app-data folders. Only their contents are deleted when a folder is a mountpoint.
  - Unmounts the managed shares and removes their fstab entries, credentials and the Docker drop-in.
  - Then asks separately about the media library (`DELETE-MEDIA`; on a share this deletes files **on the share**),
    the service account, and the config/vault.
  - Removes the certificate timer/watcher and, if it was set up, the push user and its sudoers rule.
- **Docker Engine purge** (`PURGE-DOCKER`) is a separate menu item. It lists non-MediaStack containers before
  removing anything.
- `rm -rf` is guarded against `/`, system directories and `/home/<user>`.

## Files and paths

```
/etc/mediastack/mediastack.conf          settings (0600)
/etc/mediastack/secrets.enc              encrypted vault
/etc/mediastack/.secrets.key             openssl backend key (0400)
/etc/mediastack/media.smbcred            SMB credentials for mount.cifs (0600, regenerated from vault)
/etc/mediastack/tls/ca.{crt,key}         local CA for CERT_MODE=selfsigned (import ca.crt on devices)
/etc/mediastack/tls/manual-{cert,key}.pem  pasted manual certificate / key (key 0600, kept as pasted)
/etc/mediastack/vpn/custom.ovpn          custom OpenVPN config (0600; copied to <data>/gluetun/custom.ovpn)
/etc/mediastack/certfetch_ed25519        fetch mode: SSH key used to pull the certificate (+ certfetch_known_hosts)
/etc/mediastack/certs-fetched/           fetch mode: last fetched fullchain.pem / privkey.pem
/etc/mediastack/certs-pushed/            push mode: last pushed fullchain.pem / privkey.pem
/etc/sudoers.d/mediastack-certpush       push mode: allows only 'mediastack-installer --cert-receive'
/etc/systemd/system/mediastack-cert.*    certificate refresh: .timer (fetch, daily) or .path (manual file paths)
<FOLDER_FOR_DATA>/traefik/certs/         certificate Traefik serves in selfsigned/manual/fetch/push mode
/var/backups/mediastack/                 backups (BACKUP_DIR)
/etc/fstab                               '# mediastack-installer:MEDIA|DATA' entries
/etc/systemd/system/docker.service.d/mediastack-mounts.conf
/var/lib/mediastack-installer/           upstream cache, deployed ref/domain/IP state
/var/log/mediastack/installer-*.log      run logs (newest 20 kept). Image pulls and container starts are logged
                                         line by line, without the per-layer byte counters. The console shows a
                                         single updating status line instead, plus any errors.
/var/log/mediastack/cert-*.log           certificate refresh/push runs (own rotation, newest 20 kept)
/usr/local/sbin/mediastack-installer     installed copy (updated whenever a newer copy is run)
<FOLDER_FOR_YAML>/                       docker-compose.yaml, docker-compose.override.yaml, .env,
                                         templates, wrappers, *.upstream originals, .backup/
```

## Notes and limitations

- The installer does **not** run upstream `restart.sh`. That script stops every container on the host and prunes
  all volumes, networks and images. The installer's apply is scoped to the `mediastack` project.
- A `PLEX_CLAIM` token expires about 4 minutes after you request it, and Plex only uses it on first start.
- Upstream's `.env` defines `WEBUI_PORT_HUNTARR`, but upstream has no Huntarr service. It is harmless.
- Upstream hard-codes a sample CrowdSec bouncer key (`crowdsecLapiKey`) in `traefik-dynamic.yaml`; the installer
  replaces it with a generated key on every Apply (see [CrowdSec bouncer](#crowdsec-bouncer-traefik-plugin)).

## Testing

```bash
./mediastack-installer.sh --self-test     # 118 checks, no root/Docker/network needed
```

The self-test covers:

- `.env` parsing and editing, and config quoting
- CIDR maths and the delete-path guard
- folder layout drift, override rendering (including add-ons in each state) and the service-state cycle
- SMB/NFS remote validation and normalisation
- fstab line rendering and fstab edit/remove
- config migration (v1.0 names and v1.x → v2 defaults) and an encrypted vault round-trip
- presets for both access modes and both Tailscale control servers, the dependency check, and the Homarr/Tailscale
  patches
- automatic parking of traefik-certs-dumper
- Traefik ACME removal and the file certificate
- the local CA and leaf (SANs, chain, renewal triggers) and the manual cert/key match check
- encrypted keys (PKCS#8 and traditional; with no, a wrong, and the right passphrase) and the paste readers
  (chains, CRLF, the blank line in traditional keys)
- multi-certificate chains pasted with blank lines and reordered leaf → intermediate → root
- `wg0.conf` import (with and without a PresharedKey), VPN settings problems, and Gluetun log diagnosis
- portable-backup encryption and `--set` validation

Development testing ran these scenarios against the real upstream compose file, validated with `docker compose config`:

- LAN Core, Internet Core and Full installs, all with no dependency errors
- the resolved Homarr (`!override`) and Tailscale (env merge) services
- self-signed, manual and Let's Encrypt certificates
- re-apply idempotency and `--set` / `--restart` / `--logs`
- host backup/restore, and portable backup/restore onto a fresh host
- the v1.2.0 → v2.0.0 config upgrade and the interactive wizard
- storage transitions (local ↔ SMB ↔ NFS ↔ external)

Mounts and containers were simulated, so test a real share with **Settings → T** before the first apply.
