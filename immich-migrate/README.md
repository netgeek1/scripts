# immich-migrate.sh

Self-contained, menu-driven installer and migration tool for moving a photo
library to a self-hosted [Immich](https://immich.app): your own renamed and
sorted folders first, then Google Photos (via Google Takeout), with a cloud
backup of the library.

- **Author:** netgeek1 & Claude (Anthropic)
- **License:** MIT (see `LICENSE`)
- **Version:** 1.1.0 (see `CHANGELOG.md`)
- Built on `docker-base-install.sh` (netgeek1/scripts). Auto-elevates and
  installs everything it needs on any Ubuntu/Debian Docker host.

---

## What it does

| Area | What you get |
|---|---|
| Install | Docker Engine + compose plugin, rclone, immich-go, exiftool, python3, cifs-utils, jq, unzip, fuse3 |
| Deploy | Immich from the `docker-compose.yml` / `example.env` of **one pinned release** (default **v3.4.3**). Postgres always on local disk. Removes its own superseded images after each deploy. |
| Storage | `local`, `local+backup` (recommended: nightly rclone sync), `cloud-mount` (experimental) |
| Cloud | OneDrive, DreamHost DreamObjects (S3), any SFTP host; optional rclone crypt |
| Step 1 | **Your own folders** with `immich-go upload from-folder`: read-only mounts (local or Windows/SMB share), folder names as tags and/or albums, dry run → summary → confirmation → upload |
| Step 2 | **Google Takeout**: fetch (e.g. from OneDrive), verify archives, import with `immich-go upload from-google-photos` |
| Step 3 | **Report** (read-only CSV) of date / GPS / description that the Takeout JSON has but your file and Immich don't; **fill** only those empty fields (preview → confirmation → undo file) |
| Safety | Order warning, album repair, tag verification, tag/album guard around the Takeout import, database version check (details below) |
| Selftest | ~20 generated photos against a **throwaway** Immich on its own port and folders; PASS/FAIL per check |
| Disk | Banner in the menu when any filesystem it uses is at **≤ 10 % free**, with cleanup options |

## Why the order matters (own folders before Takeout)

When a file is byte-for-byte identical to one already in Immich, Immich skips it
and **keeps the first upload's file name**. Upload your renamed copies first and
they keep your names. Google's copy then adds its albums to them. The menu shows
the steps in order. If you start the Takeout import before any own-folder upload
has been recorded, it stops and asks you to type `TAKEOUT`.

## Immich version pin (important)

The latest immich-go release (0.32.0, June 2026) supports Immich v2/v3. Immich
v4.0 (December 2026) changed the API, and immich-go has no v4 release yet. The
script therefore:

- deploys exactly **v3.4.3** by default (menu 7 changes the pin);
- refuses immich-go uploads against an Immich major newer than v3
  (override: `ALLOW_UNSUPPORTED_IMMICH=yes`, at your own risk);
- can test any release first, using a throwaway Immich: `selftest v4.0.1`.

A selftest against v4.0.1 (Dec 31, 2026) showed that **uploads work, but tags
come through unreliably.** The `source/own` and session tags went missing, and
step 3 depends on them. Stay on v3.4.3 for the migration. Upgrade once immich-go
publishes v4 support and `selftest <v4 release>` passes.

## Menu

```
Setup         1 prerequisites  2 storage mode  3 cloud backend  4 deploy
              5 rclone config  6 API key       7 Immich version pin
Migration     8  own folders: sources and options
(in order)    9  upload own folders (dry run -> summary -> confirm)
              10 Takeout source  11 fetch  12 verify  13 import
              14 report (read-only CSV)  15 fill empty fields  16 undo
Operations    20 cloud backup  21 status  22 logs  23 start/stop
              24 disk cleanup  25 selftest  99 uninstall
```

Subcommands (cron/scripting): `install deploy own-upload fetch verify import
report [--all] fill [csv] undo [csv] backup cleanup selftest [vX.Y.Z] status
version help`.

## Step 1: your own folders

- **Sources:** any number of local folders (a USB drive, an NFS mount...) or
  Windows/SMB shares (`//PC-NAME/Pictures`, or `//PC/Users/<you>/Pictures`).
  SMB credentials are stored in `/opt/immich/smb/*.cred` (chmod 600).
- **Read-only, guaranteed:** every source is mounted read-only (SMB `ro` plus a
  read-only bind mount) and a write test must fail before anything runs. The
  selftest checks the sha256 of every source file before and after.
- **Options:**
  - folder names as tags (`Pets/Dogs/Rex.jpg` → tag `Pictures/Pets/Dogs`)
  - folder names as albums: `NONE`, `FOLDER` (last folder name) or `PATH` (full path)
  - guess the date from the file name when the file has none
- Every upload also gets the tag **`source/own`** (used by step 3 and the guard)
  and an immich-go session tag.
- **Dry run first:** the summary shows the counts, plus the files that will be
  skipped because the same bytes exist under another name in your folders.
  immich-go keeps whichever copy it reads first, so rename or remove the copy
  you don't want before uploading if the name matters.

### Windows share checklist

1. Share the photo folder (Read permission is enough).
2. Use a Windows account with a password. For a Microsoft account, use its
   e-mail address and password.
3. Allow File and Printer Sharing (SMB, TCP 445) from the Immich host in Windows
   Firewall.
4. SMB 3.0 is the default (menu 8 → 7 changes it).

## Step 2: Google Takeout

There's no API for Google Photos exports any more (Google's March 2025 Library
API change), so you start the Takeout yourself at takeout.google.com:

- Google Photos only
- "Add to OneDrive" (or e-mail link)
- Export once
- `.zip`, 50 GB parts

Menu 11 pulls the parts from OneDrive with rclone and checks free space. Menu 12
tests every zip and checks for missing parts and mixed exports. Menu 13 runs a
dry run, then the import.

The dry run lists files with the **same name and date as one of your files but
larger**. immich-go uploads Google's copy and permanently deletes yours (the
name is the same, so it is kept). The script records the tags and albums of all
your own-folder files before the import and re-applies them to Google's copy
afterwards (the "guard"). Other changes you made in Immich to those files
(favourite, edited date) aren't carried over.

## Step 3: exact duplicates that miss date / GPS / description

For a Takeout file that is an exact copy of one of yours, immich-go adds
Google's albums and tags but **not** Google's date, GPS or description. That
matters for files without that data inside them (scans, edited exports, messenger
copies).

**Report (menu 14, read-only)** writes `/opt/immich/reports/metadata-report-*.csv`
with one row per asset and field:

| action | meaning |
|---|---|
| `FILL` | empty: no value in the file and none in Immich (for dates: Immich shows the file's modification time). Menu 15 can fill it. |
| `GUESS` | no date in the file, but Immich's date came from the file name or was set by hand. Only filled when you opt in. |
| `KEEP` | an existing value (in the file or in Immich). **Never changed.** |
| `SAME` | Immich already has the Takeout value |

How the report decides:

- It matches Takeout JSON to media for all three Takeout naming styles: `x.jpg.json`,
  `x.jpg.supplemental-metadata.json`, and the truncated forms.
- It finds your asset by SHA-1 checksum.
- It reads the file with exiftool to tell a real embedded value from a fallback.

`--all` checks every exact duplicate, not just `source/own` uploads.

**Fill (menu 15):**

1. Shows the planned changes and asks for confirmation.
2. Re-checks each value against the report and skips anything that changed since.
3. Writes the undo CSV before each change.
4. Sends one update per asset.

**Undo (menu 16)** restores dates and descriptions. Immich's API can't clear GPS,
so GPS that was empty before is listed for manual removal in Immich.

Takeout dates are UTC timestamps and are written as UTC.

## Built-in workarounds (found while testing v1.1.0 against a real Immich v3.4.3)

| Problem | What the script does |
|---|---|
| immich-go 0.32.0 sends an empty asset ID for a duplicate file, so Immich rejects that folder's **whole album** (HTTP 400). Fixed in immich-go's source, not yet released. | After the upload, re-creates the failed albums from the immich-go log (`albums-repair`). |
| Immich's metadata extraction **replaces** an asset's tags with the tags it reads from the file/sidecar. A tag set right after upload can be lost (seen: 1 of 12). | Waits until Immich's job queues are idle, compares every tag immich-go logged with the server, re-applies missing ones in one call, and verifies (up to 4 tries). The Takeout import also waits for earlier uploads to finish processing first. |
| Same-name larger Takeout file replaces yours and its tags/albums go with it | Guard: snapshot before the import, re-apply afterwards, verified |
| An earlier deploy pulled Immich v4 (Postgres 19); v3.4.3 uses Postgres 14 | Deploy stops and explains. Only after you type `EMPTY` (no photos yet) does it move the database folder aside, renamed and not deleted. |
| Downgrading a running Immich | Deploy refuses when the running major is newer than the pin |

## Selftest (menu 25, `selftest [vX.Y.Z]`)

The selftest starts a throwaway Immich (pinned release, no ML container) on
`127.0.0.1:22830` with its data in `/opt/immich-selftest`. It doesn't touch your
real Immich, state file or sources. It generates 13 own files and a Takeout zip
(12 media files, 16 JSON sidecars, 3 albums) and checks:

- the order warning, the read-only mount, and that source files are unchanged
- that the dry run uploads nothing
- the upload count, files 4 levels deep, the video, and a local duplicate
- folder tags, `source/own` on every asset, and the folder album (repaired if needed)
- that an **exact duplicate with a different name keeps your name** and gets
  Google's album
- that a **recompressed copy** is stored separately
- a Takeout file with no JSON
- the **no-date / no-GPS / description gaps** (catch confirmed, reported, filled)
- that an existing different date is kept, and that undo works
- the same-name larger file: listed in the dry run, guard restores tags and album
- the disk banner

On success the stack and data are removed. On failure they're kept for
inspection. Results are saved in `/opt/immich/logs/selftest-*.txt`.

## Disk space

- The menu shows a banner when the install folder, database, library, staging
  folder or `/var/lib/docker` is at **≤ 10 % free** (`DISK_WARN_PCT` to change).
- **Menu 24 cleanup options:**
  - delete the Takeout archives (type `DELETE`) or the extracted folder
  - prune old logs and `.bak` files
  - remove superseded Immich images, or dangling images
  - remove selftest leftovers
  - list the largest folders
- Long steps (upload, import, backup) warn when space is low.
- The banner is not shown in Immich's own web UI, which is upstream code. Immich
  shows storage use under Administration → Server Stats.

## Layout (default `IMMICH_DIR=/opt/immich`)

```
immich-migrate.conf   state (chmod 600)       docker-compose.yml  pinned release file
.env                  filled-in example.env   postgres/           database (local)
library/              media (local modes)     rclone/rclone.conf  remotes - BACK UP
smb/                  SMB credentials (600)   takeout/            Takeout staging
reports/              report, undo, guard     lib/                embedded helper
logs/                 immich-go, backup, selftest logs
```

Script log: `/var/log/immich-migrate.log`.

## Environment overrides

`IMMICH_DIR`, `DISK_WARN_PCT`, `SELFTEST_DIR`, `SELFTEST_PORT`,
`SELFTEST_KEEP=yes`, `ALLOW_UNSUPPORTED_IMMICH=yes`, `ASSUME_YES=1`
(non-interactive "yes"), `ASSUME_TAKEOUT_FIRST=yes`.

## Roadmap / outstanding

See the end of `CHANGELOG.md`.
