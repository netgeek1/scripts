# Mealie + Tandoor installer

**Author:** netgeek1 & Claude (Anthropic)
**Version:** 1.0.0
**License:** MIT (this script)

One self-contained menu script that installs and manages two self-hosted recipe managers on any Docker host (Ubuntu or Debian, amd64 or arm64). Install either one or both.

| App | Good at | Needs | Upstream license |
|---|---|---|---|
| [Mealie](https://github.com/mealie-recipes/mealie) | Simple, quick to learn, households | About 300 MB RAM, SQLite or PostgreSQL | AGPL-3.0 |
| [Tandoor](https://github.com/TandoorRecipes/recipes) | Many options: units, properties, automation, spaces | About 1 GB RAM, PostgreSQL (included) | AGPL-3.0 with Commons Clause |

Both handle recipes, meal plans and shopping lists. You can run both to compare them: each has an importer for the other's exports.

Neither app is bundled here. The script downloads the published images from their own projects.

See [QUICKSTART.md](QUICKSTART.md) for the short version.

## Requirements

- Ubuntu or Debian, root or sudo. Docker is installed if it is missing.
- At least 4 GB free for Docker, and about 2 GB of RAM for both apps.

## Install

```bash
sudo ./mealie-tandoor-installer.sh                     # menu, then 1
sudo ./mealie-tandoor-installer.sh --install --yes     # unattended, all defaults
```

Default ports are 9925 (Mealie) and 9926 (Tandoor). If one is taken, the wizard says by what and suggests the next free one. Afterwards the script is available as `sudo mealie-tandoor`.

## Accounts

Mealie starts with a public default login, and Tandoor makes the first visitor the admin. The script closes both straight after the first start: it creates the account `ADMIN_USER` (default `admin`) in each app with a generated password, shows the password once, and keeps it in `/etc/mealie-tandoor/initial-admin-password` (root only). Delete that file once you have stored the password.

- **New password, or locked out:** menu P, or `--password`. It sets the password of `ADMIN_USER` in both apps.
- **Do it yourself:** `ADMIN_SETUP=no`. The script then warns until each app is claimed.
- **Sign-up** is closed in both apps. Invite people from inside the app, or open it with `MEALIE_SIGNUP` or `TANDOOR_SIGNUP`.
- On first sign-in Tandoor shows its own short setup (space name, theme, units).

## Security

- The containers run as an unprivileged account without any extra privileges. All have a read-only filesystem except Tandoor, which writes its web server configuration at each start.
- The databases are on an internal network that only their own app can reach, and publish no port.
- Secrets are kept in an encrypted vault, not in the compose file or the logs. Like any container environment variable, they are visible to root and to members of the `docker` group through `docker inspect`.

## Addresses and HTTPS

Tandoor answers only at names it knows and shows "Bad Request (400)" at any other. The script registers this host's IP addresses and short name, `TANDOOR_URL`, and any names in `TANDOOR_HOSTS`. Run `--apply` after the host's IP changes. Mealie accepts any name; `MEALIE_URL` is used for links in invitations and mail.

**Menu A (Addresses)** shows every address that works and any name Tandoor refused, and lets you accept it.

| `TLS_MODE` | Use it when |
|---|---|
| `off` | Plain HTTP on the LAN, or your own reverse proxy provides HTTPS. Set the `https://` addresses as `MEALIE_URL` and `TANDOOR_URL` |
| `files` | You have a certificate, for example a wildcard. It is checked, copied, and picked up again every night after renewal |
| `internal` | You want HTTPS without a certificate. Browsers warn until you trust the authority file the script shows |

HTTPS comes from a small Caddy container, which is only started when it is used. If your own reverse proxy is on another host, put its address in `TRUSTED_PROXIES`.

**docker-dashboard:** when it is installed on the same host, the script writes an entry for each app. Run `sudo docker-dashboard --apply` to activate them.

**Hosts without IPv6:** Tandoor's web server does not start there by itself. The script detects this and removes the one line that causes it.

## Databases

- **Tandoor** has its own PostgreSQL container, `tandoor-db`.
- **Mealie** uses SQLite, which its authors recommend for up to 20 users. `MEALIE_DB=postgres` gives it its own PostgreSQL. Use that if the data folder is on network storage.
- **Switching Mealie later** starts it with an empty database. Create a backup in Mealie first (Settings > Admin Settings > Backups) and restore it there afterwards. The script asks before it switches.
- **New PostgreSQL major version:** `sudo mealie-tandoor --db-upgrade postgres:18`. It converts the databases and goes back by itself if that fails. The old files are kept until you remove them with menu K.
- `-alpine` PostgreSQL images are refused, because they cannot create a database as an unprivileged account.

## Mail

One mail server serves both apps, for invitations and password resets: menu 2 > 5, or `SMTP_HOST`, `SMTP_PORT`, `SMTP_SECURITY`, `SMTP_FROM`, `SMTP_USER` and `--smtp-password`.

## Extra app options

Anything else the apps support, such as single sign-on, LDAP or AI, goes in `/etc/mealie-tandoor/mealie.env` or `tandoor.env` (menu 2 > 7, or `--extra APP`). These files are readable by root only and are included in backups. What the script sets itself wins over them.

- [Mealie options](https://docs.mealie.io/documentation/getting-started/installation/backend-config/)
- [Tandoor options](https://docs.tandoor.dev/system/configuration/)

## Updates

```bash
sudo mealie-tandoor --check-updates
sudo mealie-tandoor --update                    # both
sudo mealie-tandoor --update tandoor 2.7.11     # one app, one version
```

Versions are pinned, so nothing updates by itself. An update downloads the new image, stops the app, copies its files and database, and starts the new version. If that does not answer, the previous image, files and database are put back. Read the release notes first; Tandoor has no supported way to downgrade.

## Backups

```bash
sudo mealie-tandoor --backup               # restores on this host
sudo mealie-tandoor --backup --portable    # passphrase-encrypted, restores on any host
sudo mealie-tandoor --restore FILE
```

- The apps stop while the copy is made, so files and databases belong to the same moment. Mealie is back within seconds; Tandoor takes about half a minute to start again.
- PostgreSQL databases are saved as dumps, so they also load in a newer PostgreSQL version.
- A portable backup also restores onto a host with nothing installed.
- A restore keeps the data it replaces beside the data folder, as `data.pre-restore-<date>`.
- `BACKUP_SCHEDULE=03:07` runs a backup every day. The menu warns when none has been written for two days.
- An app that is turned off is not in the backup. The script says so.

## Disk space

When a filesystem in use has 10% or less free (`DISK_WARN_PCT` changes that), the menu shows a red banner and Tandoor shows a bar at the top of every page. An hourly job updates the one in Tandoor, and it never replaces a space message you wrote yourself. Mealie has no place for such a notice.

Downloads stop below 4 GB. Menu K, or `--cleanup`, shows what uses the space and offers cleanup choices. Images replaced by an update are removed automatically, only ones this script brought in, and never one that carries a tag of yours.

## Commands

`--install` `--apply` `--refresh` `--start` `--stop` `--restart` `--status` `--addresses` `--logs WHAT [N]` `--check-updates` `--update [APP [VER]]` `--db-upgrade IMAGE` `--show-config` `--set KEY VALUE` `--extra APP` `--password` `--smtp-password` `--backup` `--restore FILE` `--cert-refresh` `--disk` `--disk-notice` `--cleanup` `--prune-images` `--dashboard` `--rekey` `--uninstall [--purge]` `--self-test`

Options: `--dry-run` `--yes` `--portable` `--passphrase-file` `--confirm KEYWORD`. Full text: `--help`.

## Files

| Path | Content |
|---|---|
| `/opt/mealie-tandoor/docker-compose.yml`, `Caddyfile` | Generated; change settings through the script |
| `/opt/mealie-tandoor/data/mealie/files`, `/mealie/db` | Mealie's files (with its SQLite database), and its PostgreSQL if used |
| `/opt/mealie-tandoor/data/tandoor/media`, `/tandoor/db` | Tandoor's images and files, and its PostgreSQL |
| `/etc/mealie-tandoor/mealie-tandoor.conf` | Settings |
| `/etc/mealie-tandoor/mealie.env`, `tandoor.env` | Your extra app options, when used |
| `/etc/mealie-tandoor/secrets.enc` | Encrypted vault |
| `/var/backups/mealie-tandoor/` | Backups and pre-update copies |
| `/var/log/mealie-tandoor/` | Script logs (newest 20) |
| `/etc/cron.d/mealie-tandoor` | Daily backup, certificate pickup, hourly disk check |

## Roadmap

1. Automatic updates on a schedule, with the same rollback.
2. Alerts (Apprise) when a backup, update or certificate pickup fails.
3. Menu wizard for single sign-on in both apps (possible now through the extra options files).
4. A disk-space warning people see in Mealie as well.
5. Local build from the GitHub source as an alternative to the published images.
6. Checksum or digest pinning for the downloaded images.
