# docker-dashboard — Quick start

The short path from a bare Debian/Ubuntu host to apps behind HTTPS. Everything here is in more detail in
[README.md](README.md); the history is in [CHANGELOG.md](CHANGELOG.md).

## 1. Install

```bash
chmod +x docker-dashboard.sh
sudo ./docker-dashboard.sh          # menu -> 1) Full install
```

The install:

1. installs Docker;
2. asks for your settings (Enter keeps the value shown):
   - domain, e.g. `domain.com`
   - host address
   - which apps to run
   - certificate (self-signed, your own file such as a wildcard, fetched, or pushed)
   - updates and paths
3. checks the host and the ports;
4. starts everything;
5. prints the DNS records to create.

Afterwards it is installed as `sudo docker-dashboard`; run that for the menu.

**No domain?** Leave it empty. Apps are then reached on their direct ports (`http://<host>:<port>/`), and `--urls`
lists them.

## 2. DNS

Create the records the install printed (or `sudo docker-dashboard --dns-records`). They are all A records for the
host address:

- `dashboard.domain.com`
- one name per app, e.g. `grafana.domain.com`

If Pi-hole runs here, it already answers these names locally.

## 3. Everyday commands

| What | Command |
|---|---|
| Menu | `sudo docker-dashboard` |
| Apply after changing settings | `sudo docker-dashboard --apply` |
| Every address and port | `sudo docker-dashboard --urls` |
| Update every container | `sudo docker-dashboard --update-all` |
| A stored password | `sudo docker-dashboard --show-secret NAME` |
| Status / health | `sudo docker-dashboard --status` / `--health` |
| Built-in tests | `./docker-dashboard.sh --self-test` |

## 4. Turning on an optional app

Optional apps are off by default: FileBot, netboot.xyz, Audiobooks and Greenbone. To turn one on:

1. Open **Apps (3) → T** and pick the app. It asks for its settings.
2. Choose **A** to save and apply.

Apps that work on files can use folders on this host or SMB shares on a NAS. Their share menus are:

- **F** for FileBot
- **N** for netboot.xyz
- **B** for Audiobooks

### Audiobooks in five steps

1. **Pin the source.** The image is built on this host from `audiobook-tagger.py` in `netgeek1/scripts`. The script
   ships pinned to a known-good commit (`AUDIOBOOKS_REF_DEFAULT`), so usually there is nothing to do. To run a newer
   audiobook-tagger, set in **Apps → Audiobooks**:
   - `AUDIOBOOKS_REF`: a commit that has `audiobook-tagger/audiobook-tagger.py` 2.0.0 or later, or
   - `AUDIOBOOKS_SOURCE`: the path of a local copy.
2. **Turn it on:** **Apps → T → Audiobooks**. Keep the name `audiobooks`. Leave the port empty when you have a
   domain; without one it uses `8585`.
3. **Add the library:** **Apps → B → S**.
   - Enter the NAS address and the share (e.g. `//192.168.0.20/Audiobooks`).
   - Keep the name `library`.
   - Enter the SMB user and password. The password goes into the vault.
   - Let it test-mount.
   - More shares become `/library2`, `/library3`, ...
4. **Apply:** **A**. It downloads the script, builds the image, mounts the shares and starts it.
5. **Sign in:** open `https://audiobooks.domain.com`. The password is shown by
   `sudo docker-dashboard --show-secret AUDIOBOOKS_WEB_PASSWORD`. On a network you trust you can drop the login:
   answer **yes** to "Web login WITHOUT a password" in Apps → Audiobooks (FileBot asks the same). For Audiobooks
   that needs audiobook-tagger 2.3.0 or later.

Then, in the web UI:

1. **Libraries.** Click down to the folder you want to work on (a whole library, an author, or one book); it
   lists the files with their current tags. **Preview tag** writes nothing and shows what would happen.
2. **Write tags.** It unlocks only after a preview with the same options and settings.
   - Certain matches are written.
   - Everything else goes to **Review**.
3. **Review.** For each book, pick the right Audible edition, search, paste an ASIN, or skip it. Then choose
   **Write N decided book(s)**.
4. **One book by hand:** open its folder, **Find on Audible**, pick the right edition, **Write this**.
5. **`.mp4` files:** Plex treats them as video. On their folder (or the whole library), **Preview convert**, then
   **Convert** turns them into `.m4b` (needs audiobook-tagger 2.1.0 or later).
6. **Rollback.** Undoes any run, conversions included.

Settings, backups and the review queue are kept in `/opt/stacks/audiobooks/config`. They survive restarts,
updates, and an export/import to a new host.

## 5. Moving to a new host

```bash
# old host
sudo ./docker-dashboard.sh --export
# new host (copy the bundle over first)
sudo ./docker-dashboard.sh --install --import docker-dashboard-export-<host>-<date>.tar.gz.enc
```

The bundle is encrypted with a passphrase you choose. It holds settings, secrets and app data, including
Audiobooks' `config` folder. SMB shares are not copied; they are simply mounted again on the new host.
