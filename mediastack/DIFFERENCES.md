# About mediastack-installer

**mediastack-installer is one all-in-one script.** You download a single file, run it, and it installs, configures
and runs a complete [MediaStack](https://github.com/geekau/mediastack) on an Ubuntu or Debian server. Everything after
that, including settings, updates, VPN choices, certificates, DDNS, backups and troubleshooting, is done from its menu
(`sudo mediastack-installer`) or its command line. There are no files to edit by hand.

This page explains what the script does and, at the end, how the result differs from upstream MediaStack.

> This is an independent project, not part of upstream MediaStack.

---

## What the script contains

Besides the installer and menu, the script carries everything it deploys:

- **The status board:** its web app and page.
- **The DDNS tool:** it builds DDNS-Updater's settings for any of its providers.
- **Config generators:** for Homepage, Authentik, Traefik, Headscale, Gluetun hooks and the managed Compose override.
- **A self-test** (`--self-test`, 117 checks).

The only thing it fetches is upstream's Compose definition, at a fixed, tested version. Its own changes go into a
separate override file that it regenerates on every Apply.

## What it does for you

1. **Installs:**
   - Installs Docker if needed and creates a service account.
   - Detects what it can (an existing install, paths, timezone, domain, network, VPN settings) and asks for the rest.
2. **Builds the stack you choose:**
   - A preset (Core, Full or Custom) for LAN-only or Internet access.
   - Your media server (Jellyfin, Plex or both).
   - Storage: local, SMB or NFS.
3. **Secures it:**
   - **Secrets:** kept in an encrypted vault, never in plain files, logs or command lines.
   - **HTTPS:** a Let's Encrypt, self-signed or your own certificate, or one pulled from or pushed by another machine.
   - **Access control:** Authentik sign-in and CrowdSec protection, set up automatically.
4. **Connects it:**
   - **Gluetun VPN** with server selection and port forwarding.
   - **Per-app VPN choice.**
   - **Tailscale or Headscale** for remote access.
   - **Dynamic DNS** for any DDNS-Updater provider.
5. **Runs it:**
   - **Apply:** brings the stack in line with the settings.
   - **Targeted changes:** VPN choices and DDNS records recreate only the affected containers.
   - **Day-to-day tools:** automatic updates, per-container control, status, logs, backups, uninstall.

## The menu at a glance

| Menu | What it's for |
|---|---|
| 1 / 2 / 3 | Full install, Settings, Secrets |
| 4 / 5 | Apply with or without pulling new images |
| 6 / R / M | Stop, restart all, or one container at a time |
| V | Which apps use the VPN |
| A | Automatic updates |
| 7 / 9 / L | Status, logs, URLs and DNS names |
| 8 | Helpers (database setup, API keys, VPN and Traefik checks, server-list update, Audiobookshelf sign-in) |
| K | Certificate |
| B / C / U | Backup and restore, show settings, uninstall |

## The status board

`https://status.<domain>` (read-only on the LAN port) shows the live state of the stack and lets you act on it:

- **Tailscale:** peers.
- **Headscale:** nodes and routes.
- **Gluetun:**
  - VPN state, public IP and forwarded port.
  - Server list, and server selection from dropdowns.
  - Port forwarding on/off.
  - Which apps use the VPN.
- **CrowdSec:** detections, blocklists, ban and unban.
- **DDNS:** records with each one's live status; add, edit, clone and remove them, then apply.

---

## Compared to upstream MediaStack

The containers, images and folder layout are upstream's. What the script adds or changes:

**Added services**
- **Audiobookshelf:** with optional sign-in through Authentik.
- **The status board.**

**Service selection**
- Presets, with every service on, disabled or removed.
- Dependencies checked before start.
- Readarr removed (retired upstream).

**Changed services**
- **Homarr:** upgraded to 1.x.
- **Tailscale:** can use the official service or Headscale, and joins it automatically.
- **Headscale:** config migrated for 0.29.
- **Authentik:** forward auth configured automatically.
- **CrowdSec:** working bouncer keys and log parsing.
- **Traefik:** any certificate source, and internal routing without port forwarding.
- **qBittorrent:** follows the VPN's forwarded port.
- **Chromium:** behind the VPN.
- **Homepage, Homarr and Heimdall:** filled in and kept in sync.

**VPN**
- Choose per app instead of per variant.
- WireGuard config import.
- Server lists kept current (ProtonVPN from the host).
- Port forwarding.

**Configuration**
- One validated settings file and an encrypted vault, instead of hand-edited `.env` and YAML files.
- Per-app hostnames and LAN ports.

**Operations**
- Apply only touches the MediaStack project, never other containers on the host.
- Automatic updates, backups, managed shares, health checks, diagnostics and a self-test.
