# keep-to-wallabag

**Author:** netgeek1 & Claude (Anthropic)
**Version:** installer 1.0.0, app 1.0.0
**License:** MIT

Moves the links saved in **Google Keep** (from a Google Takeout export) into **wallabag**, and gets the pages that wallabag's own server can't fetch by loading them in a real browser.

You upload the Takeout zip in a web UI. Every link goes to wallabag through its API, and the app checks what wallabag actually saved. Pages that came back empty, blocked or broken are loaded in a built-in **Chromium**, and wallabag is sent the page as the browser sees it. That's the same thing the Wallabagger extension does with "Retrieve content from the browser", but automatic and for the whole list. Pages that need a sign-in or show a CAPTCHA go to a **Needs you** list: open them in the **Browser** view (noVNC, in the web UI), deal with them, and press **Save this page**.

One self-contained installer (`keep-to-wallabag-installer.sh`) on the standard menu pattern: the app source is embedded in the script. It runs on any Docker host (Ubuntu or Debian).

See [QUICKSTART.md](QUICKSTART.md) for the short version.

## How it works

```
Takeout zip --> parse Keep notes --> links (deduped, labels merged)
                                        |
                       wallabag server fetch  (POST /api/entries)
                                        |
                       check: HTTP status, "can't retrieve" text, length
                         |                                   |
                        OK                                failed
                                                             |
                                    built-in Chromium: load, render, scroll, read HTML
                                    |            |              |               |
                                  page        sign-in      CAPTCHA/check    404 / dead host
                                    |            |              |               |
                            send to wallabag   Needs you    Needs you     Internet Archive copy
                            (PATCH content)                                 or "Dead"
```

### What the browser does and doesn't do

- It is a normal, visible Chromium (not headless) on a virtual screen, with a persistent profile. Sign in to a site once in the Browser view and later pages from that site load signed in.
- It waits up to 15 s (configurable) for a "checking your browser" page that clears by itself.
- It **never types passwords or solves CAPTCHAs**. Pages that show a sign-in form or a real challenge are flagged as **Needs you**, and you handle them yourself in the Browser view.
- It removes scripts and the Wayback Machine toolbar from the HTML it sends. It also fills in lazy-loaded images and sets a `<base>` so wallabag resolves relative links.

### Keep to wallabag mapping

| Keep | wallabag |
|---|---|
| Labels | Tags (commas in a label become spaces) |
| Pinned (in any note with the link) | Starred |
| Archived (in every note with the link) | Archived (read) |
| Trashed | Skipped (Settings: "Also read notes in Keep's trash") |
| Every entry | Tag `keep-import` (configurable, can be empty) |
| Failed fetch | Tag `keep-import-failed`, removed again once the page is saved properly |
| Note without links | Not sent; download as Markdown (Dashboard) |

Links come from Keep's link previews (`annotations`) and from URLs in the note's text, checklist items and title. Tracking parameters (`utm_*`, `fbclid`, `gclid`, ...) and `#fragments` are removed. A link that appears in several notes (or several uploads) is imported once.

### Statuses

| Status | Meaning |
|---|---|
| New | Read from the export, not sent yet |
| Saved | In wallabag with real content (via server, browser, wayback or manual) |
| Failed | wallabag's server fetch failed; waiting for the browser pass |
| Needs you | Sign-in page, CAPTCHA/bot check, or the browser still got too little text |
| Dead | 404/410 or the host is gone, and no archived copy |
| Error | API or network error; **Retry errors** on the Dashboard |
| Already there | The URL was in wallabag before this import (left alone) |
| Skipped | You chose to leave it out |

## Requirements

- A Docker host on Ubuntu or Debian (amd64 or arm64), with root. Docker is installed when missing.
- About 2 GB of disk for the two images, and 1–2 GB of RAM for the browser while it runs.
- A wallabag v2 API client: in wallabag, go to **Developer > Create a new client**.
- Your Keep export from Google Takeout (selecting only Keep is enough). Several zips are fine.

## Install

```bash
chmod +x keep-to-wallabag-installer.sh
sudo ./keep-to-wallabag-installer.sh --install
```

The wizard asks for the bind address, port (default **8093**), web UI login and paths, then builds both images and starts them. A web UI password is generated if you don't set one; it's shown once and saved to `/etc/keep-to-wallabag/initial-web-password` (root-only). The installer copies itself to `/usr/local/sbin/keep-to-wallabag` for later use: `sudo keep-to-wallabag` opens the menu.

If docker-dashboard is installed, the installer can add a custom-app entry (name `keepimport` under your domain, with the wildcard certificate).

## Using it

1. **Settings:** wallabag URL, client ID, client secret, username, password. Then **Save**, then **Test connection**. Untick "Verify the TLS certificate" for a self-signed certificate.
2. **Dashboard > Add links:** drop the Takeout zip(s). Or paste URLs, one per line.
3. **Start import.** The server pass runs first, then the browser pass for the failures (unless you changed the mode). The Activity log and tiles update live. **Stop** halts after the current page.
4. **Needs you:** for each page, press **Work on it**. The page opens in the Browser view. Sign in or finish the check, wait for the article, then press **Save this page**. **Next one** moves on.
   After signing in to a site, use **Send "Needs you" back to the browser pass** on the Dashboard, then **Browser pass**: other pages from that site may now work by themselves.
5. **Recheck** re-reads every saved entry from wallabag and fixes statuses and the failure tag. That's useful after you've saved pages in wallabag some other way (for example with the extension).

### Settings reference

| Setting | Default | Meaning |
|---|---|---|
| Mode | server first, then browser | `browser_only`: every page through the browser (slower, fewest failures). `server_only`: no browser |
| Start the browser pass by itself | on | After the server pass |
| Internet Archive copy for dead pages | on | 404/410 and dead hosts: save the Wayback Machine copy (the entry keeps the original URL) |
| Minimum article text | 300 chars | Less counts as failed. Lower it if short pages (tweets, image posts) get flagged |
| Page settle time | 5 s | Extra time after "load" for pages that keep rendering |
| Delay, server / browser pass | 1.5 s / 3 s | Between pages. Keeps load on your wallabag and the sites reasonable |
| Page timeout | 45 s | |
| Wait for "checking your browser" | 15 s | How long a self-clearing check page gets before it's flagged |
| Tags | `keep-import`, `keep-import-failed` | |
| Keep labels become tags | on | |
| Archived notes are marked read | on | |
| Read notes in Keep's trash | off | |
| Keep the uploaded zip | off | The zip is deleted once it has been read |

## Installer menu and CLI

`sudo keep-to-wallabag` opens the menu. The main CLI actions are below; `--help` lists them all.

| Action | What it does |
|---|---|
| `--install` | Wizard, vault, Docker, service account, build, start |
| `--apply` | Re-render compose, build if needed, start |
| `--rebuild` | Rebuild both images without cache (re-pulls the base images) |
| `--start`, `--stop`, `--restart` | |
| `--status` | Settings, container health, URL, link counts |
| `--counts` | Link counts by status |
| `--logs [N]` | App container log |
| `--diag [FILE]` | Diagnostics report, secrets removed |
| `--set KEY VALUE`, `--show-config` | Container/host settings (port, bind, limits, profile...) |
| `--password` | Change the web UI password |
| `--backup [--portable]`, `--restore FILE` | Backups (portable ones are passphrase-encrypted and restore on any host) |
| `--disk`, `--cleanup`, `--prune-images` | Disk use and cleanup |
| `--uninstall` | Remove containers, images and build files (data kept unless purged) |
| `--self-test`, `--app-self-test` | Installer tests; the app's tests inside the built image |

### Container / host settings (`--show-config`)

The key ones: `BIND_ADDRESS` (0.0.0.0), `HOST_PORT` (8093), `AUTH_USER` (admin; empty = no login), `BROWSER_PROFILE` (`disk` keeps your site sign-ins across restarts; `memory` forgets them), `BROWSER_MEM_LIMIT` (2g), `MEM_LIMIT` (512m), `BASE_IMAGE` / `BROWSER_BASE_IMAGE` (pinned; can be pinned by digest), `DASHBOARD_LINK` / `DASHBOARD_SUBDOMAIN`, `BACKUP_SCHEDULE` (off, or a daily HH:MM).

## Security

- Two containers, both non-root, read-only root filesystem, all capabilities dropped, `no-new-privileges`.
- Only the web UI port is published. The browser's VNC, noVNC and DevTools ports are reachable only by the app on the compose network. The app proxies noVNC behind the web UI login.
- The wallabag client secret and password are encrypted at rest (Fernet). The key and the web UI password are kept in the installer's vault (systemd-creds/TPM when available, otherwise openssl) and injected at start; neither is written to the compose file.
- Chromium runs with `--no-sandbox` because the container provides no user namespaces; the hardened container is the sandbox. Anyone who can log in to the web UI can use that browser, and the sessions it holds, through the Browser view. Keep the login on.

## Disk space

The installer menu and the web UI both show a red **LOW DISK SPACE** banner when a filesystem they use has 10% or less free (`DISK_WARN_PCT` changes the threshold).
- **Web UI banner:** offers to delete this app's own files: uploaded Takeout zips, rotated logs and temporary upload files, plus a database compaction.
- **Installer K menu (or `--cleanup`):** removes old keep-to-wallabag images, old Docker build cache, unused images and stopped containers (each asks first).
- **After every build:** the installer removes its own superseded images.

## Files

| Path | Contents |
|---|---|
| `/etc/keep-to-wallabag/keep-to-wallabag.conf` | Container/host settings (0600) |
| `/etc/keep-to-wallabag/secrets.enc` | Vault: web UI password, app encryption key |
| `<DATA_DIR>/app/settings.json` | wallabag connection and fetch settings (secrets encrypted) |
| `<DATA_DIR>/app/k2w.db` | Links, notes without links, import history (SQLite) |
| `<DATA_DIR>/app/logs/app.log` | What the runs did (rotates at 2 MB) |
| `<DATA_DIR>/browser/` | Browser profile (site sign-ins) |
| `/var/log/keep-to-wallabag/installer-*.log` | Installer run logs |

`DATA_DIR` defaults to `/opt/keep-to-wallabag/data`. Backups leave out the browser profile and uploaded zips.

## Limitations

- Keep's original save dates can't be applied: wallabag's API doesn't let you set an entry's creation date.
- Text that sits in a note next to a link isn't sent to wallabag (it's still in your export).
- The "did it save" check is a heuristic: text length, HTTP status and wallabag's failure text. Adjust **Minimum article text** to suit.
- Some sites block automated browsers however they're driven. Those end up in **Needs you**, and the Browser view is a real browser you control, so you can save them there.
- If the page in the Browser view ends up at a different URL after you sign in, **Save this page** still updates the entry for the original Keep link.

## The plain script

`keep-to-wallabag.py` (the single-file CLI, v1.0.0) still works on its own for a server-fetch-only import plus a fix-up list to use with the browser extension. This Docker tool replaces it when you want the browser pass.
