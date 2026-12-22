# Sofa + MediaShelf installer

**Author:** netgeek1 & Claude (Anthropic)
**Version:** 1.1.0
**License:** MIT (this script)

One self-contained menu script that installs and manages two self-hosted media apps on any Docker host (Ubuntu or Debian, amd64 or arm64). Install either one or both.

| App | What it does | Upstream license |
|---|---|---|
| [Sofa](https://github.com/jakejarvis/sofa) | Tracks the movies and shows you watch, logs plays from Plex, Jellyfin or Emby, and feeds watchlists to Sonarr and Radarr | MIT |
| [MediaShelf](https://github.com/ghltshubh/mediashelf) | One shelf across your streaming services: what you can watch on what you already pay for | AGPL-3.0-or-later |

Neither app is bundled here. The script downloads them from their own projects.

See [QUICKSTART.md](QUICKSTART.md) for the short version.

## Requirements

- Ubuntu or Debian, root or sudo. Docker is installed if it is missing.
- A free TMDB account. You need the **API Read Access Token** (long, starts with `ey`) from <https://www.themoviedb.org/settings/api>, not the short API key. One token serves both apps.
- At least 4 GB free for Docker.

## Install

```bash
sudo ./sofa-mediashelf-installer.sh              # menu, then 1
```

Unattended, with every default accepted:

```bash
sudo ./sofa-mediashelf-installer.sh --install --yes --tmdb-token-file /root/tmdb.token
```

If port 3000 or 8000 is taken, the wizard says by what and suggests the next free one. Afterwards the script is available as `sudo sofa-mediashelf`.

## After installing

- **Sofa:** open it and create your account straight away. The first account becomes the admin, and sign-up then closes.
- **MediaShelf:** its own setup asks for your country and your streaming services. The TMDB key is already in place.
- **Spotify or Google in MediaShelf:** register `<MediaShelf address>/oauth2callback` with the provider. The script already sets the same address in MediaShelf.

## Security

- **MediaShelf has no login of its own**, and its author says not to expose it to the internet. The script puts a login in front of it by default (user `admin`, password generated). Turn it off with `--set MEDIASHELF_LOGIN_USER ""`.
- **Open without the login:** the health check, the app icons and manifest, and, while `MEDIASHELF_CLIPPER=yes`, the one call the MediaShelf clipper browser extension uses to send lists. The extension cannot send a login. While that is on, anyone on your network could change imported lists. Set it to `no` if you do not use the extension.
- **Sofa** has its own accounts and optional single sign-on (Settings > 6).
- The TMDB token, Sofa's session secret, the SSO client secret and the login password are kept in an encrypted vault. They are not written to the compose file or the logs. Like any container environment variable, they are visible to root and to members of the `docker` group through `docker inspect`.
- The containers run as an unprivileged account with a read-only filesystem and no extra privileges.

## Addresses and HTTPS

Sofa only accepts sign-ins at addresses it knows. At any other it shows just "Registration failed" or "Login failed". The script therefore registers these by itself:

- this host's IP addresses and short name, with Sofa's port. They are read again at every apply, so run `--apply` after the IP changes.
- the name in `SOFA_URL`, if you set one, such as `https://sofa.example.com`

`http://192.0.2.5` without a port becomes `http://192.0.2.5:3000` when that is this host's IP, and it follows later port changes.

**Menu A (Addresses)**, also under Settings > D, shows every address that works and any that Sofa refused. There you can:

1. use the host's IP and port for both apps
2. set a name for Sofa or MediaShelf
3. turn the extra IP and port sign-in on or off (`SOFA_LAN_ACCESS`)
4. choose which IP to use on a host with several (`HOST_IP`)
5. change ports
6. accept an address Sofa refused

`--addresses` prints the same list, and `--status` includes it.

Notes:

- With an `https://` name from your own reverse proxy and IP sign-in both on, Sofa's cookies are not marked HTTPS-only, because plain HTTP could not use them. Set `SOFA_LAN_ACCESS` to `no` if you only use the name.
- Switching that setting, or the main address, can sign you out once.
- With single sign-on, Sofa accepts only its main address.

| `TLS_MODE` | Use it when |
|---|---|
| `off` | Plain HTTP on the LAN, or your own reverse proxy provides HTTPS. Set the `https://` addresses as `SOFA_URL` and `MEDIASHELF_URL` |
| `files` | You have a certificate, for example a wildcard. It is checked, copied, and picked up again every night after renewal |
| `internal` | You want HTTPS without a certificate. Browsers warn until you trust the authority file the script shows |

If your reverse proxy is on another host, put its address in `TRUSTED_PROXIES`. Sofa then limits sign-in attempts per visitor and not per proxy.

HTTPS and the MediaShelf login come from a small bundled Caddy container. With neither in use, it is not started.

**docker-dashboard:** when it is installed on the same host, the script writes an entry for each app. Run `sudo docker-dashboard --apply` to activate them.

## Versions and updates

- **Sofa** follows `edge`, its author's own default. The newest release, 0.2.0, is from March 2026 and lacks later security updates to its dependencies. For a fixed release: `--update sofa 0.2.0`. Do that before you have data, because an older version may not read a newer database.
- **MediaShelf** is pinned to 0.1.14.

```bash
sudo sofa-mediashelf --check-updates
sudo sofa-mediashelf --update                    # both
sudo sofa-mediashelf --update mediashelf 0.1.14  # one app, one version
```

An update downloads the new image first, stops the app, copies its data, and starts the new version. If that does not answer, the previous image and data are put back. If the previous image is no longer on the host, the data is put back and the app is left stopped.

**Build from source:** set `SOFA_SOURCE` or `MEDIASHELF_SOURCE` to `build`. Allow about 4 GB of RAM for Sofa. `MEDIASHELF_YTDLP=yes` adds yt-dlp for YouTube search and always builds. Turn it on in MediaShelf too, under Settings > Plugins.

## Backups

```bash
sudo sofa-mediashelf --backup               # restores on this host
sudo sofa-mediashelf --backup --portable    # passphrase-encrypted, restores on any host
sudo sofa-mediashelf --restore FILE
```

- The apps pause for a few seconds while their databases are copied.
- A portable backup also restores onto a host with nothing installed.
- A restore keeps the data it replaces beside the data folder, as `data.pre-restore-<date>`.
- `BACKUP_SCHEDULE=03:07` runs a backup every day. The menu warns when none has been written for two days.
- Sofa's poster cache is left out unless `BACKUP_IMAGES=yes`.

## Disk space

The menu shows a red banner when a filesystem in use has 10% or less free (`DISK_WARN_PCT` changes that). Downloads and builds stop below 4 GB. Menu K, or `--cleanup`, shows what uses the space and offers cleanup choices. Images replaced by an update are removed automatically, and only ones this script brought in.

The warning is not shown inside Sofa or MediaShelf, because their web pages belong to their own projects.

## Commands

`--install` `--apply` `--refresh` `--start` `--stop` `--restart` `--status` `--addresses` `--logs APP [N]` `--check-updates` `--update [APP [VER]]` `--show-config` `--set KEY VALUE` `--tmdb-token` `--password` `--oidc-secret` `--backup` `--restore FILE` `--cert-refresh` `--disk` `--cleanup` `--prune-images` `--dashboard` `--rekey` `--uninstall [--purge]` `--self-test`

Options: `--dry-run` `--yes` `--portable` `--tmdb-token-file` `--passphrase-file` `--confirm KEYWORD`. Full text: `--help`.

## Files

| Path | Content |
|---|---|
| `/opt/sofa-mediashelf/docker-compose.yml`, `Caddyfile` | Generated; change settings through the script |
| `/opt/sofa-mediashelf/data/sofa`, `/mediashelf`, `/proxy` | Databases, poster cache, proxy data |
| `/etc/sofa-mediashelf/sofa-mediashelf.conf` | Settings |
| `/etc/sofa-mediashelf/secrets.enc` | Encrypted vault |
| `/var/backups/sofa-mediashelf/` | Backups and pre-update copies |
| `/var/log/sofa-mediashelf/` | Script logs (newest 20) |
| `/etc/cron.d/sofa-mediashelf` | Daily backup and certificate pickup, when used |

## Roadmap

1. Automatic updates on a schedule, with the same rollback.
2. Alerts (Apprise) when a backup, update or certificate pickup fails.
3. A small status page that carries the disk-space warning to the browser.
4. Checksum or digest pinning for the downloaded images.
