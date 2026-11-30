# mediastack-installer vs. upstream MediaStack

How a stack deployed by **mediastack-installer** differs from [geekau/mediastack](https://github.com/geekau/mediastack)
set up by hand. This page is for readers who know upstream: what stays the same, what the installer adds, and what
it changes, and why.

> Upstream reference: the pinned commit `8e908ae60bf4` (2026-04-24, `DEFAULT_UPSTREAM_REF` in the script). Upstream
> may have moved on; `--ref` / `UPSTREAM_REF` selects another commit.
> This is an independent project, not part of upstream MediaStack.

---

## In one paragraph

Upstream is a set of Compose files and helper scripts that you download, edit by hand and start with `restart.sh`.
The installer **deploys upstream's own `docker-compose.yaml` unmodified** (the variant you choose) and layers every
change on top in a **managed `docker-compose.override.yaml`**, which is regenerated on every Apply. It writes `.env`
and the config files for you, keeps secrets in an encrypted vault, and adds a menu, a CLI, a status board and
day-2 operations. Removing the override (or switching the installer off) leaves upstream's files as they are.

---

## How you run it

| | Upstream | mediastack-installer |
|---|---|---|
| Getting the files | Download `base-working-files` + one variant's `docker-compose.yaml` into one folder | Fetched from GitHub at a **pinned commit** (its checksum is recorded in the log); variant chosen in Settings (`UPSTREAM_VARIANT`, default `full-download-vpn`) |
| Configuring | Edit `.env`; replace `example.com` in five YAML files; set Headplane's cookie secret; set `FOLDER_FOR_YAMLS` in `restart.sh` | A wizard detects what it can (existing install, paths, timezone, domain, LAN, VPN settings) and asks for the rest; every value can be changed later in the menu or with `--set KEY VALUE` |
| Starting / updating | `./restart.sh` | **Apply** (menu 4/5, `--apply`), scoped to the `mediastack` project |
| What a restart does | `restart.sh` stops **every container on the host** and prunes volumes, networks and images | Apply only touches the `mediastack` project; nothing else on the host is stopped or pruned (upstream's `restart.sh` is never run) |
| Database steps | Run `secure_authentik_database.sh` and `create_guacamole_database.sh` by hand | The Guacamole database and schema are created by every Apply when Guacamole is on; the Authentik grants are offered during the install and available as a helper |
| Docker itself | You install it | Installed from Docker's repository when missing; Compose v2.24.4+ is required (`!override` / `!reset`) |
| Running as | The `docker` user / your `PUID` | A dedicated service account (created), its UID/GID as `PUID`/`PGID` |

## Configuration and secrets

| | Upstream | mediastack-installer |
|---|---|---|
| Settings | `.env` and YAML files edited by hand | `/etc/mediastack/mediastack.conf`, validated; `.env` and the config files are generated from it |
| Secrets | Plain text in `.env` and config files (e.g. a fixed sample CrowdSec bouncer key in `traefik-dynamic.yaml`) | Encrypted vault (`systemd-creds`, TPM2-bound when available, or OpenSSL). In the default `vault` mode they never sit in `.env`; they are passed to Compose at runtime, never logged and never put on a command line |
| Generated secrets | You pick them | Generated once and kept: PostgreSQL password, Authentik secret key, Headplane cookie secret, Homarr key, CrowdSec bouncer keys, Gluetun control key, Audiobookshelf OIDC secret |
| Placeholders | Upstream's sample values ship in the files | Sample values in an existing `.env` are recognised and not imported; generated or asked-for values replace them |

## Services

**Selection.** Upstream runs every service in the chosen variant. The installer has **presets**:

- **Core:** VPN and downloaders, the *ARR apps, dashboards, Tailscale, the player.
- **Full:** everything.
- **Custom:** your own pick.

Every service can be **on, disabled or removed** (Settings → Services), and dependencies are checked before anything
starts.

**Removed or parked by default:**

- **Readarr** is removed: the project was retired upstream.
- **Whisparr** is disabled in Full.
- **traefik-certs-dumper** only runs with Let's Encrypt.

**Added (not in upstream):**

| Service | What it is |
|---|---|
| **Audiobookshelf** | Audiobooks / podcasts / ebooks server, routed by Traefik, optional sign-in through Authentik (OpenID Connect) |
| **Status board** | A web page (`https://status.<domain>`, read-only on the LAN port) for Tailscale, Headscale, Gluetun, CrowdSec and DDNS, with actions: VPN server selection, port forwarding, bans, DDNS records |

**Changed (patched in the managed override):**

| Service | Change | Why |
|---|---|---|
| Homarr | Homarr 1.x (`homarr-labs` image) instead of the legacy image | The legacy image is no longer maintained |
| Tailscale | Can use the official Tailscale service (`TAILSCALE_CONTROL=tailscale`, default) or your Headscale; with Headscale it is joined automatically (user, pre-auth key, routes and exit node approved) | Upstream's container needs your own Headscale reachable from the Internet |
| Headscale | Config migrated for Headscale 0.29 (removed keys dropped) | 0.29 refuses to start on upstream's file |
| Authentik | A blueprint sets up domain-wide forward auth (provider, application, embedded outpost) and, with Audiobookshelf, an OpenID Connect provider | Upstream leaves this to manual setup |
| CrowdSec | Own generated bouncer key (registered in CrowdSec and written into Traefik's config); the status board has its own key; `crowdsecurity/linux` added to the collections | Upstream's sample key is refused by CrowdSec; without the linux collection no Traefik log line is parsed |
| Traefik | ACME removed when the certificate comes from elsewhere; a fixed address on the stack network; plugin download retried | Supports manual / pulled / pushed certificates; lets containers reach HTTPS hostnames internally without port forwarding |
| Gluetun | Server filters, custom WireGuard endpoint, port forwarding, a control-server key, server-list updates, port list adjusted for the VPN routing | See "VPN" below |
| qBittorrent | A start-up script keeps "bypass authentication on localhost" on, and Gluetun's forwarded port is set as its listening port | Port forwarding needs qBittorrent's API from Gluetun's hook |
| Chromium | Behind the VPN by default (`CHROMIUM_VIA_VPN`) | Upstream runs the browser on your home IP |
| DDNS-Updater | Records for any of its ~60 providers, built by the installer (menu or status board); secrets in the vault | Upstream ships a static config file |
| Homepage | Its config is generated: every enabled app, widgets with API keys, link checks | Upstream ships an empty Homepage |

## Access, hostnames and certificates

| | Upstream | mediastack-installer |
|---|---|---|
| Access mode | Built for Internet access through Traefik + Authentik + CrowdSec | **LAN-only** or **Internet-facing**; LAN mode leaves out Traefik, Authentik and CrowdSec |
| Certificate | Let's Encrypt via Cloudflare DNS | Let's Encrypt, **self-signed** (local CA), **your own** (paste or file, encrypted keys supported), **pulled** from another machine over SSH, or **pushed** to it (e.g. OPNsense acme.sh) |
| Hostnames | `<app>.<domain>` fixed in labels | Per-app hostnames and extra names (`SERVICE_HOSTNAMES`) and LAN ports (`SERVICE_PORTS`); path-based rules (Plex `/web/`, Headplane `/admin/`) are kept |
| Overview | Bookmarks files | URL view (menu L): every LAN URL, HTTPS hostname, "via VPN" and Authentik marks, and the DNS names to create |

## VPN (Gluetun)

| | Upstream | mediastack-installer |
|---|---|---|
| Which apps use the VPN | Fixed by the variant (full / mini / no download VPN) | Per app (main menu V, `VPN_ROUTING`): apps can be moved off the VPN or onto it. qBittorrent and SABnzbd always stay on it. Only Gluetun, its apps and the moved apps are recreated |
| WireGuard | Values typed into `.env` | `wg0.conf` imported (key, address, endpoint, preshared key); ProtonVPN configs recognised and offered as provider `protonvpn` |
| Server selection | Edit `.env` | Settings, or dropdowns on the status board built from Gluetun's server list (narrowing country → city → server, match count) |
| Server list | Gluetun's built-in list; `UPDATER_PERIOD` if you add it | Periodic updates. For ProtonVPN they run from the host on a timer, because Gluetun's updater is rate-limited by GitHub inside the tunnel. Each run uses the list Gluetun's author publishes; the Proton account sign-in (with its CAPTCHA) only runs from the menu |
| Port forwarding | Not configured | On/off in Settings or on the board; qBittorrent follows the forwarded port |
| Checks | `docker logs gluetun` | VPN check helper (health, errors, handshake), Gluetun log diagnosis on Apply, status board card |

## Dashboards and monitoring

- **Homepage:** generated (groups, icons, API widgets, link checks through Traefik).
- **Homarr and Heimdall:** synced with the enabled apps on every Apply. Your own tiles and apps are left alone.
- **Status board:**
  - Tailscale peers.
  - Headscale nodes and routes.
  - Gluetun state, public IP, forwarded port and server list.
  - Which apps use the VPN.
  - CrowdSec metrics, decisions and bans.
  - DDNS records with their live status.

## Day-2 operations (not in upstream)

- **Containers one at a time** (menu M): restart, stop, start, recreate, logs, from a numbered list.
- **Automatic updates** (menu A): daily or weekly Apply with pull, services that keep their image, old images
  removed.
- **Backup / restore** (menu B): host-bound or portable (secrets included, encrypted).
- **Status and logs:** menu 7 and 9; every run is logged under `/var/log/mediastack`.
- **Storage:** local, SMB/CIFS or NFS shares mounted and managed (fstab), with a share test.
- **Uninstall:** stack, files and Docker removable separately.
- **Self-test:** `--self-test`, 117 checks, no root, Docker or network needed.

## What stays the same

- **The containers and images** are upstream's, with upstream's volumes, environment and labels, except for the
  patches listed above.
- **The folder layout under `FOLDER_FOR_DATA` / `FOLDER_FOR_MEDIA`** follows upstream's `restart.sh`. The installer
  warns if upstream's layout changes.
- **Upstream's helper scripts are still there.** `restart.sh`, `secure_authentik_database.sh` and the others are
  deployed as wrappers that call the installer, so the familiar names keep working.

## Upstream problems the installer works around

- **`restart.sh` affects the whole host:** it stops every container and prunes every volume, network and image.
  Apply is scoped to the project.
- **Sample secrets ship in the files:** e.g. the CrowdSec bouncer key that CrowdSec refuses. They are replaced with
  generated ones.
- **Headscale won't start:** Headscale 0.29 refuses upstream's config. It is migrated.
- **Homarr's legacy image is unmaintained:** it is replaced with Homarr 1.x.
- **CrowdSec detects nothing:** with `/etc/crowdsec` mounted from the data folder, it parses no Traefik log line.
  The base collection is added.
- **Port forwarding needs qBittorrent's localhost bypass:** newer qBittorrent versions reset it. It is enforced at
  container start.
- **Upstream defines a port for Huntarr** (`WEBUI_PORT_HUNTARR`) but has no Huntarr service. It is harmless and left
  alone.
