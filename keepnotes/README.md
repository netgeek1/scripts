# keepnotes

**Author:** netgeek1 & Claude (Anthropic)
**Version:** installer 1.0.1, app 1.0.1
**License:** MIT

A self-hosted **Google Keep**: notes and checklists, colours, labels, pin, archive and trash, images, reminders, and sharing between users. It looks and works like Keep in the browser and installs as an app on desktop and phone.

It also does something Keep doesn't: every link in a note gets a **preview card**, and keepnotes saves a **readable copy of the page** (text and images, stored locally) with a built-in browser. The content survives when the site changes or disappears.

It imports your **Google Takeout** export: notes, lists, colours, pins, archive, labels, images and links.

One self-contained installer (`keepnotes-installer.sh`) on the standard menu pattern, with the app source embedded in the script. It runs on any Docker host (Ubuntu or Debian, amd64 or arm64).

See [QUICKSTART.md](QUICKSTART.md) for the short version.

## Features

### Notes (like Keep)
- Text notes and checklists. In checklists: Enter adds an item, Backspace on an empty item removes it, Tab indents, items drag to reorder, pasted lines become items, and checked items collapse under "N checked items". Show or hide checkboxes converts a note between text and list.
- Keep's 12 note colours, in light and dark themes.
- Pin, archive (pinning an archived note unarchives it), and trash with undo. Trash empties itself after 7 days (configurable).
- Labels: create, rename and delete under Edit labels; add them from a note's menu with search-and-create.
- Images in notes, with a full-size viewer.
- Reminders at a date and time, with quick picks (later today, tomorrow, next week) and repeats (daily, weekly, monthly, yearly).
- Search across title, text, list items, labels and link titles. Filters: lists, images, URLs, reminders, colour. Optionally also searches the text of saved pages.
- Grid (masonry) or list view, drag to reorder in Notes and label views, keyboard shortcuts (`c` note, `l` list, `/` search, Esc close).
- Make a copy, copy text, autosave while typing, "Edited ..." time.
- Installable app (PWA): opens offline from the cached shell and shows your last-synced notes.

### Users and sharing
- Accounts with session sign-in. An admin adds users, resets passwords and grants admin.
- Share a note with other users. Everyone on a note can edit it; pin, archive, labels and reminders stay per person, like in Keep. The owner deletes a shared note, and a collaborator can remove themselves.
- Changes from other people and devices appear within a few seconds.

### Links: preview cards and saved copies
- Every `http(s)` link in a note's text, title or list items gets a preview card: title, description, site and image, stored locally.
- With saved copies on (the default), a real Chromium in the second container loads the page. It waits for it to render and scrolls so lazy content loads, then Mozilla Readability extracts the article. keepnotes stores it with its images as a clean reader page. Open it with the article icon on the card. Saved pages never run scripts; they are served sandboxed.
- **Sign-in pages and CAPTCHAs** go to **Saved pages > Needs attention** (admins). Press *Work on it*: the page opens in the **Browser** view (noVNC, in the web UI). Sign in or finish the check yourself, then press *Save this page*. Sign-ins stay in the browser profile, so later pages from that site work automatically. **keepnotes never types passwords or solves checks.**
- **Dead pages** (404/410, gone hosts): the Internet Archive copy is saved instead, when there is one.

### Reminders
Each user picks their channels in **Settings > Reminder notifications**:

| Channel | Setup |
|---|---|
| **Push** | Press *Enable on this device* in each browser or phone. Needs HTTPS. On iPhone, add keepnotes to the Home Screen first (iOS 16.4+) |
| **ntfy** | A topic URL (e.g. `https://ntfy.sh/your-secret-topic` or your own server), with an optional access token |
| **Gotify** | Server URL and an application token |
| **Email** | The user's email address; an admin sets up the SMTP server under **Admin** |

Each channel has a *Send test* button. Repeating reminders move to their next date after they fire; one-off reminders show as sent.

### Google Takeout import
**Settings > Import from Google Keep:** upload the Takeout zip (select only Keep at takeout.google.com). Several zips at once are fine.

- **Imported:** title, text, checklists with ticks, colour, pinned, archived, labels (including `Labels.txt`), created and edited times, images, link previews.
- **Collaborators:** Keep's collaborators are matched to keepnotes users by email address.
- **Trashed notes:** skipped unless you tick the option; then they land in Trash.
- **Re-importing** the same export skips notes already imported.
- **Not imported:** audio recordings and drawings aren't supported yet (see roadmap).

**Export:** *Download my notes* gives one zip with JSON (Keep-like, re-importable), Markdown and images.

## Requirements

- A Docker host on Ubuntu or Debian (amd64/arm64) with root. Docker is installed when missing.
- About 2 GB of disk for the two images, plus your notes, images and saved pages. 1–2 GB of RAM for the browser container while it saves pages.
- **HTTPS for web push** (browsers only allow push on secure origins). The usual way is docker-dashboard or another reverse proxy with your wildcard certificate. Everything else works over plain HTTP on your LAN.

## Install

```bash
chmod +x keepnotes-installer.sh
sudo ./keepnotes-installer.sh --install
```

The wizard asks for the bind address, port (default **8095**), the first admin's username (default `admin`) and paths. It then builds both images and starts them. A password is generated for the admin if you don't set one: it's shown once and saved to `/etc/keepnotes/initial-web-password` (root-only). The installer copies itself to `/usr/local/sbin/keepnotes`, so `sudo keepnotes` opens the menu later.

If docker-dashboard is installed, the installer can add a custom-app entry (`notes.<your domain>`, with the wildcard certificate and websockets). Then set `COOKIE_SECURE yes` (`sudo keepnotes --set COOKIE_SECURE yes && sudo keepnotes --apply`), and set **Admin > Public address** to the HTTPS URL so notification links point there.

## Installer menu and CLI

`sudo keepnotes` opens the menu. The main CLI actions are below; `--help` lists them all.

| Action | What it does |
|---|---|
| `--install` | Wizard, vault, Docker, service account, build, start |
| `--apply` / `--rebuild` | Re-render and start; `--rebuild` rebuilds both images without cache |
| `--start`, `--stop`, `--restart`, `--status` | |
| `--counts` | Users, notes, images, reminders, saved pages |
| `--password` | Set the first admin's password, in the vault and in the running app |
| `--logs [N]`, `--diag [FILE]` | Logs; diagnostics report with secrets removed |
| `--set KEY VALUE`, `--show-config` | Container/host settings |
| `--backup [--portable]`, `--restore FILE` | Backups (portable ones are passphrase-encrypted and restore on any host) |
| `--disk`, `--cleanup`, `--prune-images` | Disk use and cleanup |
| `--uninstall` | Remove containers, images and build files (data kept unless purged) |
| `--self-test`, `--app-self-test` | Installer tests; the app's tests inside the built image |

Key settings (`--show-config`):
- `BIND_ADDRESS` (0.0.0.0) and `HOST_PORT` (8095).
- `AUTH_USER`: the first admin, created on first start.
- `COOKIE_SECURE`: yes when you reach keepnotes only over HTTPS.
- `BROWSER_PROFILE`: `disk` keeps site sign-ins across restarts.
- Memory limits: `BROWSER_MEM_LIMIT` (2g) and `MEM_LIMIT` (512m).
- Base images, pinned and overridable by digest.
- `DASHBOARD_LINK` / `DASHBOARD_SUBDOMAIN` (notes) for the docker-dashboard entry.
- `BACKUP_SCHEDULE`: off, or a daily HH:MM.

## Admin page (web UI)

- **Users:** add users, reset passwords, grant or revoke admin, delete a user (and the notes they own).
- **Saved pages:** turn saved copies on or off, the Internet Archive fallback, minimum article text, delays, timeouts, image limits.
- **General:** trash retention, the public address used in notification links, the push contact (VAPID subject).
- **Email (SMTP):** server, port, STARTTLS/SSL/none, login, sender, and a test button.
- **Disk:** free space and cleanup. **Activity log.**

The **Saved pages** and **Browser** views are admin-only, because the browser and the sessions signed in there are shared by everyone.

## Security

- Two containers, both non-root, with a read-only root filesystem, all capabilities dropped and `no-new-privileges`.
- Only the web UI port is published. VNC, noVNC and DevTools are reachable only by the app on the compose network; the app proxies noVNC to admins.
- Passwords are hashed with scrypt. Sessions are signed cookies (HttpOnly, SameSite=Lax, Secure with `COOKIE_SECURE yes`), and changing a password signs out other sessions. Every state-changing request needs a custom header (CSRF guard). Repeated failed sign-ins are throttled.
- These secrets are encrypted at rest with Fernet: SMTP password, ntfy/Gotify tokens, the web push private key. The key and the first admin password live in the installer's vault (systemd-creds/TPM when available, otherwise openssl) and are injected at start; neither is written to the compose file.
- Saved page copies have no scripts and are served with a sandboxing Content-Security-Policy. Uploaded SVG images are sandboxed too.
- Chromium runs with `--no-sandbox` because the container provides no user namespaces; the hardened container is the sandbox.

## Disk space

The installer menu and the web UI (for admins) both show a red **LOW DISK SPACE** banner when 10% or less is free (`DISK_WARN_PCT` changes the threshold).
- **Web UI banner:** offers to remove this app's leftovers: images and saved pages of deleted notes, leftover upload files, rotated logs, everyone's trash, and a database compaction.
- **Installer K menu (or `--cleanup`):** removes old keepnotes images, Docker build cache, unused images and stopped containers (each asks first).
- **After every build:** the installer removes its own superseded images.

## Files

| Path | Contents |
|---|---|
| `/etc/keepnotes/keepnotes.conf` | Container/host settings (0600) |
| `/etc/keepnotes/secrets.enc` | Vault: first admin password, app key |
| `<DATA_DIR>/app/keepnotes.db` | Users, notes, labels, reminders, link previews (SQLite) |
| `<DATA_DIR>/app/files/` | Note images |
| `<DATA_DIR>/app/copies/l<id>/` | Saved page copies and their images |
| `<DATA_DIR>/app/logs/app.log` | Activity log (rotates at 2 MB) |
| `<DATA_DIR>/browser/` | Browser profile (site sign-ins) |

`DATA_DIR` defaults to `/opt/keepnotes/data`. Backups include notes, images and saved pages, and leave out the browser profile and Takeout zips still being read.

## Limitations

- Editing the same note at the same moment on two devices: the last save wins for that note's text (checklist ticks included). Changes from others appear within a few seconds.
- Web push needs HTTPS, and on iOS keepnotes must be added to the Home Screen.
- Some sites block automated browsers however they are driven. Those pages end up in Needs attention, where you save them by hand in the Browser view.
- Drawings, voice notes and image text recognition (Keep's "Grab image text") are not in v1.

## Credits

- Article extraction: [Mozilla Readability](https://github.com/mozilla/readability) 0.6.0 (Apache License 2.0), included under `app/vendor/` with its license.
- Icons: Material Icons (Apache License 2.0).
