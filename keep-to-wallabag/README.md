# keep-to-wallabag

**Author:** netgeek1 & Claude (Anthropic)
**Version:** 1.0.1
**License:** MIT

A single Python script that takes the links saved in **Google Keep** (from a Google Takeout export), imports them into a **wallabag v2** server through its API, detects the pages wallabag could not fetch, and builds a fix-up page so you can re-save those with the **Wallabagger** browser extension.

Standard library only. Python 3.8+. Runs on Windows (`py keep-to-wallabag.py ...`) and Linux.

See [QUICKSTART.md](QUICKSTART.md) for the short version.

## How it works

1. **Parse** the Takeout export (zip files or an extracted folder). Each Keep note's `.json` is read. Links come from the note's link previews (`annotations`) and from URLs in the note's text, checklist items and title.
2. **Clean and dedupe.** Tracking parameters (`utm_*`, `fbclid`, `gclid`, ...) and `#fragments` are removed. `www.` and trailing slashes are ignored when deduping. A link that appears in several notes is imported once, with all those notes' labels merged.
3. **Map Keep to wallabag:**

   | Keep | wallabag |
   |---|---|
   | Labels | Tags (commas in a label become spaces) |
   | Pinned (in any source note) | Starred |
   | Archived (in every source note) | Archived (read) |
   | Trashed | Skipped (use `--include-trashed` to import them) |
   | Every entry | Tag `keep-import` (change with `--tag`) |

4. **Import** each link with `POST /api/entries`, one at a time with a delay (default 1.5 s). URLs already in wallabag are skipped and recorded as `exists`.
5. **Assess** what wallabag fetched. The content decides: an entry counts as failed when it is wallabag's "can't retrieve contents" placeholder, or has fewer than 300 characters of text (`--min-chars`). Some sites send an error status (often 403) along with the complete page; wallabag saves those fine, so an error status alone doesn't fail an entry (it is shown alongside the other reasons when the content is also bad). `--strict-status` restores the old rule. Failed entries get the tag `keep-import-failed` (change with `--fail-tag`).
6. **Fix up** in the browser using `fixup.html`, then run `check`. `check` re-reads every entry, removes the failure tag from entries that now have real content, and adds it to any that look broken.

Notes with no links (text notes, checklists) are exported as Markdown files to `text-notes/`, since wallabag needs a URL for every entry. Turn that off with `--no-text-notes`.

## Requirements

- Python 3.8 or newer.
- A wallabag API client: in wallabag, go to **Developer > Create a new client**. Note the client ID and secret.
- Your Keep export from Google Takeout (select only Keep). Keep the zip files as they are or extract them.
- For the fix-up step: the Wallabagger extension (Chrome or Firefox) with **"Retrieve content from the browser"** turned on (for all sites, or for the sites in your fix-up list).

## Settings

Connection settings are taken in this order: command-line options, environment variables, the config file, then an interactive prompt.

| Setting | Option | Environment variable | Config key |
|---|---|---|---|
| wallabag URL | `--url` | `WALLABAG_URL` | `url` |
| Client ID | `--client-id` | `WALLABAG_CLIENT_ID` | `client_id` |
| Client secret | `--client-secret` | `WALLABAG_CLIENT_SECRET` | `client_secret` |
| Username | `--username` | `WALLABAG_USERNAME` | `username` |
| Password | (prompt only) | `WALLABAG_PASSWORD` | `password` |
| Skip TLS verification | `--insecure` | | `insecure = yes` |

`keep-to-wallabag.py init-config` writes a template `keep-to-wallabag.ini` (mode 600 on Linux). Leaving the password empty so you're prompted is the safer choice.

## Commands

All commands take `--workdir` (default `keep-to-wallabag-data`), `--config` (default `keep-to-wallabag.ini`), `-v/--verbose` and `--no-disk-check`.

### `init-config`
Writes the template config file. `--force` overwrites an existing one.

### `scan <inputs...>`
Parses the export and reports counts. Makes no API calls. Writes `links.csv` (what would be imported, with tags and flags) and exports text-only notes. Run this first to sanity-check the export.

### `import <inputs...>`
Imports links into wallabag.

| Option | Meaning |
|---|---|
| `--dry-run` | Show what would be sent; change nothing |
| `--limit N` | Import only N new links (test runs) |
| `--delay S` | Seconds between entries (default 1.5) |
| `--timeout S` | Per-request timeout (default 120; wallabag fetches the page during the request) |
| `--min-chars N` | Less text than this counts as failed (default 300) |
| `--tag NAME` | Tag added to every entry (default `keep-import`; `--tag ""` for none) |
| `--fail-tag NAME` | Tag for failed fetches (default `keep-import-failed`) |
| `--strict-status` | Count an HTTP error status (e.g. 403) as failed even when the content looks complete (the 1.0.0 behaviour) |
| `--no-labels` | Don't turn Keep labels into tags |
| `--no-archive` | Don't mark entries from archived notes as read |
| `--include-trashed` | Also import notes from Keep's trash |
| `--no-text-notes` | Don't export notes without links |
| `--retry-errors` | Retry links that errored (network/API) on an earlier run |
| `--skip-exists-check` | Don't ask wallabag whether the URL is already saved |

Progress is saved after every link. If the run is interrupted (Ctrl+C, network drop), run the same command again; it continues where it stopped.

### `check`
Re-reads imported entries from wallabag and updates their status and failure tag. Run it after fixing pages with the extension. After upgrading from 1.0.0, run `check --failed-only` once: entries flagged only because of a 403 with complete content are marked OK and lose the failure tag. `--failed-only` checks only entries currently marked failed (faster). `--all` also includes entries that existed before the import.

### `fixup`
Rewrites `fixup.html` and `failed.csv` from the local state file without contacting wallabag.

## Output files (in the work directory)

| File | Contents |
|---|---|
| `state.json` | One record per unique link: URL, wallabag entry ID, status (`ok`, `failed`, `exists`, `error`, `missing`), reasons. This is what makes runs resumable. |
| `state.json.bak-*` | Backup taken before each `import`/`check` (last 5 kept) |
| `fixup.html` | The list of failed pages, with Wayback Machine links, links to the wallabag entries, tick boxes and an "Open next unticked" button |
| `failed.csv` | The same list as CSV |
| `links.csv` | Written by `scan` |
| `text-notes/*.md` | Notes without links |
| `keep-to-wallabag.log` | Detailed log (rotates at 2 MB, 3 kept) |

## Fixing failed pages

1. In Wallabagger's settings, turn on **Retrieve content from the browser** (fetch locally by default, or list the failing sites).
2. Open `fixup.html` in that browser. Use **Open next unticked**, or click each link.
3. Sign in if the site needs it, let the page load completely, then click the Wallabagger icon. Saving the same URL updates the existing entry with the content your browser has.
4. For dead pages, use the **Wayback** link and save the archived copy. That creates a new entry under the archive.org URL; delete the original failed entry in wallabag if you don't want it.
5. Run `keep-to-wallabag.py check --failed-only`. Entries that now have content lose the `keep-import-failed` tag. Anything left is still in `fixup.html`, and in wallabag under that tag.

If a site redirects to a different URL when you open it, the extension may create a new entry instead of updating the old one. The old one stays tagged `keep-import-failed`; delete it in wallabag.

## Disk space check

Every command checks free space on the work directory's drive first. At 10% free or less it shows a warning banner and, when run interactively, offers to delete the files this tool created (rotated logs, state backups, exported text notes) before continuing. Skip with `--no-disk-check`.

## Limitations

- Keep's original save dates can't be applied: wallabag's API doesn't allow setting an entry's creation date.
- Text that sits in a note next to a link isn't imported into wallabag (it isn't lost: it's still in your export).
- The failure check is a heuristic. Very short pages (a tweet, an image) can be flagged even when the save worked; raise or lower `--min-chars` to suit.
- wallabag itself fetches each page during import, so a large import puts load on your server and on the sites. Keep the delay unless your instance is idle and fast.
