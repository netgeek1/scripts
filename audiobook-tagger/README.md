# audiobook-tagger

Scan, identify, tag, verify and report on an audiobook library, writing
Plex- and Audiobookshelf-friendly tags across MP3, M4B/M4A/MP4, FLAC and OGG.

Metadata comes from Audible's public catalog by default — no account, no API
key. Every write is snapshotted first, so any run can be undone.

Use it from the command line, the text menu, or (new in 2.0.0) a small web UI
with a review queue — `audiobook-tagger.py serve`. See [Web UI](#web-ui-serve).

---

## Running without a Python install (single .exe)

The tool is one Python file whose only hard dependency is **mutagen**. To run it
on a machine with no Python, bundle it into a single executable with the
included `build.ps1` (uses PyInstaller):

```powershell
powershell -ExecutionPolicy Bypass -File .\build.ps1      # Windows
```

```bash
./build.sh                                                # Linux / macOS
```

You can also build straight from the tool - run `audiobook-tagger build`, or
pick **B. Build .exe/binary** in the menu; it runs the right script for your OS.
Both build scripts are embedded in the single `.py`, so even a lone copy of the
script can recreate `build.sh` / `build.ps1` and build itself with no other
files present.

The Windows script creates `dist\audiobook-tagger.exe`; the Linux/macOS script
creates `dist/audiobook-tagger`. Either way it is one - copy that one file anywhere and run
it exactly like the script (`audiobook-tagger menu`, `... tag /audiobooks`,
etc.). Python is needed only to *build* the binary, not to run it. The build
must run on the OS/arch you want the binary for (a Windows exe is built on
Windows, a Linux binary on Linux).

When frozen this way, the config `audiobook-tagger.yaml` is written next to the
exe. Note that mutagen is GPL-2.0-or-later, so a bundled binary is, as a whole,
GPL - fine for personal use; see LICENSE if you redistribute it.

## Install

```
py -m pip install mutagen certifi rapidfuzz PyYAML Pillow
```

Only `mutagen` is strictly required. The rest are strongly recommended:

| Package | Without it |
|---|---|
| `mutagen` | nothing works — hard requirement |
| `certifi` | `CERTIFICATE_VERIFY_FAILED` on Windows when reaching Audible |
| `rapidfuzz` | matching falls back to `difflib`, noticeably worse |
| `PyYAML` | config must be JSON instead of YAML |
| `Pillow` | covers are embedded at whatever size they arrive |

Python 3.8+. Use `py` rather than `python` on Windows — the launcher works
regardless of PATH.

---

## Quick start

Run it with no arguments for the menu (or `py audiobook-tagger.py menu`):

```
py audiobook-tagger.py
```

```
==========================================================================
  audiobook-tagger
==========================================================================
  library   : C:\Users\Administrator\OpenAudible\books
  providers : audible, openaudible, existing, folder
  tag flags : --plex --ask-asin --report html,csv,json
  dry run   : NOT yet run

  ACTIONS
   1. Doctor        - config, providers, TLS, per-book matching (no writes)
   2. Tag DRY RUN   - show exactly what would change
   3. Tag WRITE     - apply tags
   4. Tag MANUAL    - prompt on every book, then write
   5. Verify        - report gaps in current tags
   6. Report        - inventory, no lookups
   7. Match         - show matches only, never writes
   8. Cover         - fetch and embed covers only
   9. Normalize     - rewrite existing tags consistently, no lookups
  10. Organize      - move folders into Author/Series/Book NN - Title
  11. Rename        - rename track files consistently
  12. Rollback      - restore tags from a snapshot
  13. Find library JSON files on disk
  14. Inspect  - dump raw tag frames for a file or folder
  15. Search   - query Audible directly and see what comes back
  16. Convert  - .mp4 to .m4b (Plex treats .mp4 as video)

  SETTINGS
   L. Library path        T. Tag options        M. Matching and prompts
   P. Providers           N. Network and output C. Config file
   B. Build .exe/binary   Q. Quit
```

Every command and every flag is reachable from here — nothing is
command-line only. The settings screens cover:

- **T — Tag options**: Plex mapping, `--force`, `--renumber`, `--only-missing`,
  cover-file writing, snapshots on/off, cover mode (auto/replace/keep/remove),
  genre, cover size, Audible genre.
- **M — Matching and prompts**: `--ask-asin`, `--manual`, `--yes`, and the
  `ask_below` / `match_threshold` / `title_only_threshold` values.
- **P — Providers**: add, remove, reorder, or apply a preset.
- **N — Network and output**: network on/off, debug dumping, verbosity,
  workers, Audible region, report formats.
- **C — Config file**: choose one, clear the override, write a fresh default,
  or print the current settings as config keys to paste in.
- **B — Build .exe/binary**: the same as the `build` command (see
  [Running without a Python install](#running-without-a-python-install-single-exe)).

Actions **14** and **15** are the `inspect` and `search` commands: dump the raw
tag frames of a file or folder, and show what each Audible search strategy
returns for a title. **16** is `convert` (see
[.mp4 audiobooks and Plex](#mp4-audiobooks-and-plex)); it offers a dry run first.

Each action prints the exact command line it is about to run, so the menu
doubles as a way to learn the CLI.

Option 3 refuses to write until a dry run has been done with the same
settings, unless you type `WRITE` to override.

The recommended first sequence is **1 → 2 → 3**: confirm the providers are
reachable, read the dry-run report, then commit.

---

## Command line

```
py audiobook-tagger.py [global options] <command> [library] [command options]
```

| Command | Does |
|---|---|
| `doctor` | Diagnose config, providers, TLS and per-book matching. Writes nothing. |
| `tag` | Identify and write tags. The main command. |
| `verify` | Check the library as it stands, report gaps. |
| `report` | Inventory without any lookups. |
| `cover` | Fetch and embed covers only. |
| `match` | Show what would be matched; forced dry run. |
| `normalize` | Rewrite existing tags consistently, no lookups. |
| `organize` | Move folders into `Author/Series/Book NN - Title`. |
| `rename` | Rename track files consistently. |
| `convert` | Turn `.mp4` audiobooks into `.m4b` so Plex treats them as audio. See [.mp4 audiobooks and Plex](#mp4-audiobooks-and-plex). |
| `get-ffmpeg` | Download a static ffmpeg (checked against its SHA-256) into the tool's own folder, for `convert`. |
| `rollback` | Restore tags from a backup snapshot. |
| `menu` | Interactive menu; also the default with no arguments. |
| `inspect` | Dump every raw tag frame in a file or folder, plus how the tool reads them. |
| `search` | Query Audible directly and show what each search strategy returns. Writes nothing. |
| `fields` | List the field names (for `--overwrite-fields`) and the tags each one writes. |
| `build` | Bundle the tool into one self-contained executable (needs Python + PyInstaller to build). |
| `serve` | Run the web UI: libraries, review queue, jobs, organize/rename, rollback, settings. See [Web UI](#web-ui-serve). |

Global options: `-c CONFIG`, `-v`, `-q`, `-j WORKERS`, `-p/--providers LIST`,
`-y/--yes`, `--no-network`, `--debug-data`, and `-o/--option KEY=VALUE` to
override any config key without editing the file:

```
py audiobook-tagger.py -o ask_below=95 -o audible_region=uk tag D:\Audiobooks
```

`tag` options: `--plex`, `--force`, `--renumber`, `--only-missing`,
`--ask-asin`, `--manual`, `--dry-run`, `--replace-cover`, `--keep-cover`,
`--remove-cover`, `--write-cover-file`, `--no-backup`, `--report FORMATS`.

`search` options: `TITLE` (required), `--author NAME`, `--raw` (dump the first
raw result). `inspect` options: `TARGET`, `--limit N`, `--parsed-only`.

```
py audiobook-tagger.py search "Project Hail Mary" --author "Andy Weir"
py audiobook-tagger.py fields
py audiobook-tagger.py build
```

Typical run:

```
py audiobook-tagger.py -c config.yaml tag --plex --force --renumber --dry-run
py audiobook-tagger.py -c config.yaml tag --plex --force --renumber
```

### Series sorting in Plex

The album tag stays the book title. The **album-sort** tag carries the series:

```
album (TALB / ©alb / ALBUM)          The Last Hope
sort  (TSOA / soal / ALBUMSORT)      Omen of the Stars 06 - The Last Hope
```

Set the Plex library to **Album sorting: By Name** and the series groups in
reading order under the author, while each book keeps its own cover, summary
and progress. Zero-padding means book 10 does not sort before book 2; a series
without a number gets `Series - Title`.

If you would rather see the series in the album tag itself:

```yaml
album_template: "{series} {index2} - {title}"     # default is "{title}"
```

Fields: `{title}` `{series}` `{index}` `{index2}` `{author}` `{year}`
`{narrator}`. Books with no series fall back to the title alone.

### Chapter names (multi-file books)

Plex shows the TITLE tag as the chapter name. By default every file in a book
carries the book title, so a 30-file book shows 30 identically named tracks.
`chapter_title_template` fixes that without depending on filenames:

```yaml
chapter_title_template: "Chapter {track}"        # Chapter 1, Chapter 2, ...
# or "{title} - Part {track2}"                   # Six of Crows - Part 01
# or "{title} ({track}/{total})"                 # Six of Crows (1/5)
```

Fields: `{track}` `{track2}` `{total}` `{title}` `{series}` `{index}`
`{index2}` `{author}` `{narrator}` `{year}`. Single-file books (a chaptered
M4B) always keep the book title — the template only applies where a book is
split across files. A template without `{track}` or `{track2}` warns, since
every file would end up identically named.

Menu **T → 15**. The TITLE tag counts as the `title` field, so an existing
title needs `--overwrite-fields title` (or `--force`) to be replaced.

`--chapter-titles` is the older behaviour: derive each file's title from its
filename. Only useful after `rename` has normalised them.

### Overwriting selectively

By default nothing already populated is touched, which is safe but leaves
inconsistent tags in place. `--force` overwrites everything.
`--overwrite-fields` sits between the two.

**They are alternatives, not partners.** `--force` overwrites every field, so
combining it with `--overwrite-fields` makes the list meaningless — the run
warns when both are set. In the menu that means turning **T → 2** (force) off
before **T → 11** (field list) does anything.

```
py audiobook-tagger.py tag D:\Audiobooks --plex --overwrite-fields title,comment
```

Run `py audiobook-tagger.py fields` for the full field-to-tag mapping. Two
that catch people out:

- **`author` is the Artist tag (TPE1); `albumartist` is Album Artist (TPE2).**
  They are separate tags with separate field names. `--plex` sets both to the
  author, but listing only `author` leaves the Album Artist tag alone — which
  matters, since rippers often park the narrator there. List both.
- **`track` is driven by `--renumber`**, not by a provider, and `--renumber`
  rewrites track numbers 1..N in file order regardless of the overwrite
  settings. Leave it off to keep existing track numbers.

`track` and `disc` work here too; `--renumber` is the shorthand for rewriting
track numbers 1..N in file order.

### Series

Series is written to two places, because readers disagree on where to look:

| | Series name | Number |
|---|---|---|
| ID3 (MP3) | `MVNM` + `TXXX:SERIES` | `MVIN` + `TXXX:SERIES-PART` |
| MP4 (M4B/M4A) | `©mvn` + `SERIES` freeform | `©mvi` + `SERIES-PART` freeform |
| Vorbis | `MOVEMENTNAME` + `SERIES` | `MOVEMENT` + `SERIES-PART` |

**Use the movement frames** (`MVNM`/`MVIN`, `©mvn`/`©mvi`) if you have to pick
one. They are the iTunes "Album Movement" fields, they are what Audiobookshelf
and most audiobook players read, and unlike `TXXX` they survive editors that
drop unknown user frames. `TXXX:SERIES` is written alongside for tools that
expect it. Control this with `series_frames: txxx | movement | both`
(default `both`). The sort field `TSOA` still gets `Series NN - Title` so a
series sorts in reading order in Plex.

### Organize and rename

Both use the resolved metadata — the same provider chain as `tag`, not the raw
folder names — and both are template-driven:

```yaml
organize_template: "{author}/{series}/Book {index2} - {title}"
organize_template_no_series: "{author}/{title}"
rename_template: "{track2} - {title}"
```

Available fields: `{author}` `{title}` `{series}` `{index}` `{index2}`
`{narrator}` `{year}` `{asin}` `{track}` `{track2}` `{total}`. `index2` and
`track2` are zero-padded. Empty fields collapse rather than leaving stray
separators.

`organize` refuses to move a book that matched below 100% and has no ASIN —
moving folders on a guess is not recoverable the way a tag write is. Tag first,
then organize.

**Point `organize` at the library root.** It builds
`Author/Series/Book NN - Title` under that root.

- A book that has its **own dedicated folder** is moved as a folder.
- Books that live **loose in a shared folder** (several single-file books in
  one directory) have their files moved into new per-book folders — the shared
  directory itself is never moved. This is what stops a stray
  `move C:\temp\books -> ...` that would drag the whole library.
- Pointed at a single dedicated book folder, the tree roots at that folder's
  parent so it does not nest inside itself.
- Books that matched below 100% with no ASIN are held back and listed at the
  end, so you can tag them first and organize again.

`rename` handles single-file books too, using `rename_template_single`
(default `{title}`, no track number). A file already named correctly is left
alone.

**Multiple books in one folder are detected and kept separate.** Grouping uses
the embedded **album tag** as the per-book identity: files that share an album
are one book's chapters; files with different albums are separate books. This
holds even after `rename` reduces filenames to bare titles. When files carry no
album tag, a filename heuristic is used instead (distinct volume numbers split;
Chapter/Part/CD wording or a shared title with a running number stays grouped).

**Collision handling.** `rename` and `organize` plan every operation first and
detect when two sources would land on the same target (which would destroy
data). When that happens they separate the clean items from the conflicting
ones, list the conflicts, and let you choose:

- **[c] proceed with the clean ones** — moves/renames everything that has no
  conflict and leaves the conflicting items exactly where they are.
- **[a] abort** — changes nothing.

Every real run shows the complete plan first — each book/file with its
destination, plus any conflicts, in-place, and held items — then asks to
proceed (`[y/N]` with no conflicts, or the clean/abort choice with conflicts).
A dry run shows the same plan and changes nothing. A non-interactive run (`-y`)
proceeds without confirming when there are no conflicts, and aborts when there
are. `--on-conflict clean` or `--on-conflict abort` answers the conflict
question up front (the web UI uses this after showing you the preview):

```
py audiobook-tagger.py -y organize D:\Audiobooks --on-conflict clean
```

`organize --convert` first converts any `.mp4` audiobooks to `.m4b` (see
below), in the same run and the same snapshot, then plans the moves.
 Conflicts usually mean two books were grouped together or resolved to
the same title — give each its own subfolder, or tag them so their albums
differ.

### .mp4 audiobooks and Plex

Plex decides by extension: a `.mp4` is a video, even when it holds nothing but
an audiobook, so it won't stay in an audiobook library. `.m4b` is the same MP4
container marked as an audiobook. `convert` fixes that:

```
py audiobook-tagger.py convert D:\Audiobooks -n     # the plan, nothing changed
py audiobook-tagger.py convert D:\Audiobooks
```

It reads each `.mp4`'s own track table (pure Python, no ffmpeg needed for this)
and does the least that works:

| The `.mp4` has | What happens | Needs |
|---|---|---|
| Only AAC (or ALAC) audio | Renamed to `.m4b`. The bytes, tags, chapters and cover don't change | nothing |
| A video track too (often the cover stored as video) | Remuxed without it: the audio is copied, not re-encoded. Tags are carried over, and if the cover only existed as that video frame it becomes the embedded cover | ffmpeg |
| Other audio (AC-3, MP3-in-MP4, ...) | Re-encoded to AAC at the source bitrate (48k-128k; `convert_bitrate` to fix it) | ffmpeg |
| No audio at all | Left alone - it really is a video | |

Rules it keeps:

- **Never overwrites.** If `Book.m4b` already exists, `Book.mp4` is skipped.
- **Verified before swapping in.** A remuxed or re-encoded file must have audio,
  no video, and the same length (within 1%, or 2 seconds) before it replaces
  the original. Otherwise the original stays and the run reports the failure.
- **Undoable.** Every conversion is recorded in the snapshot before it
  happens. A rename is undone by renaming back. For a remux or re-encode, the
  original `.mp4` is moved into the snapshot folder (`originals/`), and
  `rollback` puts it back and removes the `.m4b`. That copy takes space in
  `backup_dir`, so a conversion is skipped if there isn't room. `--no-backup`
  deletes the original once the `.m4b` is verified instead (no undo).
- **Timestamps** of the original are put on the `.m4b` (`preserve_mtime`).
- **ffmpeg** is looked for in this order: the `ffmpeg` config key, `PATH`,
  then the copy `get-ffmpeg` saved. Audio-only files never need it.
- **ffmpeg missing?** `convert` offers to download it:

  ```
  ffmpeg is needed for 3 file(s) (video track or non-AAC audio).
  Download a static build (about 100 MB) from https://github.com/BtbN/FFmpeg-Builds/...
  into C:\audiobook-tagger\tools\ffmpeg? It is checked against the release's SHA-256,
  and nothing is installed system-wide.
  Download ffmpeg? [y/N]
  ```

  - It downloads the static GPL build for your system (Windows x64, Linux
    x64 or Linux arm64) from [BtbN/FFmpeg-Builds](https://github.com/BtbN/FFmpeg-Builds),
    the builds ffmpeg.org links to. The archive must match the SHA-256 in that
    release's `checksums.sha256`, and the binary must run, before it is used.
    Only `ffmpeg` itself is unpacked, into `tools/ffmpeg/` next to the script
    (or under `ABT_CONFIG_DIR`).
  - Answer **n**, or run with `-y`, and nothing is downloaded: those files are
    skipped and the install command is printed (`winget install Gyan.FFmpeg`,
    `sudo apt install ffmpeg`, `brew install ffmpeg`). macOS has no static
    build here, so it always prints the `brew` command.
  - `convert --get-ffmpeg` downloads without asking; `get-ffmpeg` does only the
    download.
  - In the web UI, a missing ffmpeg shows a note on the folder's Convert
    controls, with a **Download ffmpeg** button. The Docker image already
    includes ffmpeg.

In the menu it is action **16**; in the web UI, **Convert .mp4 -> .m4b** on any
folder in Libraries, or the *Convert .mp4 to .m4b first* box on Organize. The
browser marks `.mp4` files and says how many a folder holds.

### Placeholder tags

Ripper placeholders are ignored rather than treated as real metadata:
`Unknown Album`, `Unknown Artist`, `Untitled`, `Track 3`, `<unknown>`, and
Windows Media Player's dated form `Unknown Album (4/6/2009 11:31:23 AM)`.
Without this they propagate into search queries, folder names and filenames.
Genuine titles that merely start with the word are unaffected —
`Unknown Soldier` is kept.

Shelf shorthand at the front of a title is also stripped before searching, so
`SoS1 - The Shadow of Saganami` is looked up as `The Shadow of Saganami`.

### File timestamps

Writing a tag rewrites the file, which normally resets its modified date and
loses the library's chronology. `preserve_mtime` (on by default) captures each
file's access and modified times before the write and restores them after. On
Windows the NTFS creation time is restored too, via `SetFileTime`.

**Creation time cannot be kept on Linux, including SMB/CIFS shares.** Setting a
file's creation time needs `SetFileTime`, which exists only on Windows. When the
tool runs on Linux (for example in the Docker container, writing to a Windows
share over SMB), a rewritten file gets a new creation time from the server;
modified and access times are still restored. The web UI says so on the
Libraries, Rollback and Settings pages.

Turn it off with `--no-preserve-mtime`, or menu **T → 13**, if you would rather
see which files a run actually touched.

`rollback` preserves timestamps the same way, so undoing a run does not stamp
every file with the current time either.

### Comments

Audible has no comment field, so `comment_source` decides what a comment
should contain:

| Value | Comment becomes |
|---|---|
| `summary` *(default)* | the book description from Audible |
| `series` | `Series, Book N` (or just the series when there's no number) |
| `both` | series line, blank line, then the description |
| `none` | comments are left alone entirely |

**`provider_order` needs `existing` and `folder`.** Dropping them is a common
mistake: with only `audible` in the chain, any field Audible does not supply
(comments, for instance — Audible has no comment field) is empty, and empty
fields are never written, so the old value stays on disk. The tool warns when
either is missing. A good default is `[audible, existing, folder]`.

`--force` is needed to correct tags that are already populated but wrong
(a series-prefixed album, for instance). Without it, nothing populated is
touched.

---

## Web UI (serve)

```
ABT_WEB_PASSWORD='choose-one' py audiobook-tagger.py serve --library D:\Audiobooks
```

Then open `http://host:8585/`. Standard library only (`http.server`); the page,
styles and script are inside the `.py`, so there is still one file to ship and
mutagen is still the only hard dependency. The CLI and menu are unchanged.

| Option / variable | Meaning |
|---|---|
| `--port` / `ABT_PORT` | Listen port, default **8585**. |
| `--host` / `ABT_HOST` | Listen address, default `0.0.0.0`. |
| `ABT_WEB_PASSWORD` | Single-user password. Required unless `--host 127.0.0.1` or the login is turned off. |
| `--no-auth` / `ABT_WEB_AUTH=off` | No login at all, on any address. For a network you trust, or behind a proxy that does its own login. It logs a `NO LOGIN` warning at start and overrides `ABT_WEB_PASSWORD`. |
| `--library PATH` (repeatable) / `ABT_LIBRARY_ROOTS` | Library roots offered in the UI (`:`-separated on Linux). Falls back to `library` in the config, then `/library`. |
| `ABT_CONFIG_DIR` | Where config, logs, backups, reports and the review queue live. |

Pages:

- **Libraries** — a folder browser. Click down from a library through
  Author / Series / Book with clickable breadcrumbs; it reopens where you last
  were. Each folder lists its subfolders (with a filter when there are many)
  and its audio files with their current title, album, author, series, ASIN,
  length and size (tags are read only for the folder you open, the first 300
  files). In a book folder it also lists the book(s) a tag run would see there,
  marking any already waiting in Review. From any folder you can:
  - **Scan**, **Verify**, **Preview tag** or **Write tags** on just that folder
    (the preview lock applies per folder), and Organize / Rename it;
  - **Inspect** the folder, a book or one file: the same raw tag dump as the
    `inspect` command (up to 50 files);
  - **Find on Audible** for a book: search with its title/author or paste an
    ASIN or audible.com URL, then **Write this**. Only that book is written
    (other books sharing the folder are left alone), with your tag options,
    and it leaves the review queue if it was in it.
- **Books** — the results of any finished run, filterable by status and text.
- **Review** — the review queue (below).
- **Jobs** — every run with its live log. **Cancel** stops after the current
  book exactly like Ctrl-C: the snapshot is flushed, so the run can be rolled
  back.
- **Organize / Rename** — for the folder you are on in Libraries. Preview
  shows the full plan; write with *abort on any conflict* or *clean ones only*.
- **Rollback** — the snapshot list; preview, then restore.
- **Settings** — every config key, saved to the same file the CLI reads.

**Review queue.** A Write run writes every *certain* match (100%, not tied, not
one of several books sharing a folder) and defers every book the CLI would have
prompted for with `--ask-asin` — UNCERTAIN MATCH, MULTIPLE MATCHES, CONFIRM
BOOK and NO MATCH — with its Audible candidates. For each one you can pick a
candidate, search Audible with your own text, paste an ASIN or audible.com URL,
accept the best guess, or skip it (nothing is written). **Write N decided
book(s)** then tags just those books, with the options of the run that queued
them. The queue is a JSON file under `ABT_CONFIG_DIR/web/`, so it survives a
restart. *Send every book to review* is the web equivalent of `--manual`.

**Dry-run guard.** Write buttons stay locked until a preview ran with the same
library, the same options and the same settings. Changing any of them (including
anything on the Settings page) locks Write again. Rollback works the same way per
snapshot.

**Security.** One password, compared in constant time; a failed login waits a
second. The session cookie is `HttpOnly` and `SameSite=Strict` (and `Secure`
behind an HTTPS proxy that sends `X-Forwarded-Proto`), and every API write must
carry an `X-ABT` header a cross-site form cannot set. Library paths sent by the
browser must be inside a configured root, and only whitelisted options ever reach
the command line. Put it behind your reverse proxy for TLS.

Without a password and without `--no-auth`, `serve` refuses to listen on
anything but 127.0.0.1, so an open web UI is always a choice you made. With no
login the **Sign out** button is hidden and `/login` goes straight to the app.
The `X-ABT` header check on API writes stays on either way.

**Docker.** docker-dashboard's *Audiobooks* app builds an image from this file
(python:3.12-slim + ffmpeg, mutagen, certifi, rapidfuzz, PyYAML, Pillow), runs `serve`
as your UID/GID with `ABT_CONFIG_DIR=/config`, and mounts your shares under
`/library`.

---

## Configuration

If no config file is found, one is written next to the script as
`audiobook-tagger.yaml`, fully commented, with any discoverable OpenAudible
paths pre-filled. Edit `library` and re-run.

Discovery order: `-c` if given, then `audiobook-tagger.{yaml,yml,json}` in the
working directory, then the same names next to the script.

**`ABT_CONFIG_DIR`.** When this environment variable is set, the config is read
from and written to that folder only, and the relative `log_dir`, `backup_dir`
and `report_dir` (plus the web UI's queue and job history, under `web/`) live
there too. The Docker image sets `ABT_CONFIG_DIR=/config`, so one mounted folder
holds all state. Absolute paths in the config are left as they are.

The menu persists its settings. Changing anything marks the session dirty,
quitting offers to save, and **C → 1** saves on demand. Saving re-renders the
commented file with your values, so the explanatory comments survive.
Everything the menu toggles has a config key, so the settings you save become
the defaults for plain command-line runs too.

Keys that matter most:

```yaml
library: "C:/Users/Administrator/OpenAudible/books"
provider_order: [audible, openaudible, existing, folder]
audible_region: us
genre: "Audiobook"
match_threshold: 82
title_only_threshold: 90
ask_below: 100
ffmpeg: ""              # path to ffmpeg for 'convert'; empty = PATH, then tools/ffmpeg
convert_bitrate: ""     # AAC bitrate when 'convert' re-encodes; empty = match the source
```

**`provider_order` is precedence.** The first provider to supply a field wins;
later ones only fill gaps. Put the source you trust most first. `folder`
(inference from the directory layout) should stay last.

Available providers: `audible`, `openaudible`, `existing`, `openlibrary`,
`google`, `musicbrainz`, `folder`.

Override without editing the file:

```
py audiobook-tagger.py -p audible,existing,folder tag D:\Audiobooks
```

---

## What gets written

Plex reads the standard frames; the `TXXX` frames are what Audiobookshelf and
similar servers pick up.

| Field | ID3 | MP4 | Vorbis |
|---|---|---|---|
| Book title | `TALB` | `©alb` | `ALBUM` |
| Author | `TPE1` / `TPE2` | `©ART` / `aART` | `ARTIST` / `ALBUMARTIST` |
| Narrator | `TCOM` | `©wrt` | `COMPOSER` + `NARRATOR` |
| Track | `TRCK` as `n/total` | `trkn` | `TRACKNUMBER` + `TRACKTOTAL` |
| Publisher | `TPUB` | `©pub` | `PUBLISHER` |
| Year | `TDRC` | `©day` | `DATE` |
| Language | `TLAN` (ISO-639-2) | freeform | `LANGUAGE` |
| Description | `COMM:description` | `desc` / `ldes` | `DESCRIPTION` |
| Series / index | `TXXX:SERIES` / `SERIES-PART` | freeform | `SERIES` / `SERIES-PART` |
| ASIN | `TXXX:ASIN` | freeform | `ASIN` |
| Book page | `TXXX:AUDIBLE_URL` | freeform | `AUDIBLE_URL` |
| Author page | `TXXX:AUTHOR_URL` | freeform | `AUTHOR_URL` |
| Sort fields | `TSOA` / `TSO2` / `TSOP` | `soal` / `soaa` | — |

`TSOA` is built as `Series NN - Title` so a series sorts in reading order in
Plex while the album keeps its real title.

---

## Matching

1. **ASIN** — from an existing tag, or found in a folder name or filename
   (`Foundation [B005T6ZETM]`). Exact, always preferred.
2. **Folder path** — OpenAudible records each book's path; an exact match beats
   any fuzzy guess.
3. **Title + author** — scored, and held to the higher `title_only_threshold`,
   because title-only matching is the weakest evidence available.

Scoring blends token-set with sequence similarity. Pure token-set rates
"Foundation and Earth" against "Foundation" at 100, which silently tags the
wrong book; the blend scores it 78.

**Search is keyword-first.** Audible's `title` parameter matches the full
product title, and series entries are named
`Warriors: Omen of the Stars #6: The Last Hope` — so `title=The Last Hope`
returns nothing, exactly as it would on the website. Queries are tried as
`keywords+author`, `keywords`, `title+author`, `title`, stopping at the first
that returns results.

Candidate titles are also compared against their trailing segment, so
`The Last Hope` scores 100 against that full product name instead of 58. The
series prefix is then stripped from the title that gets written
(`strip_series_from_title`, on by default), so the album tag reads
`The Last Hope` while the series fields carry `Omen of the Stars #6`.

Use the `search` command to see exactly what Audible returns for a phrase:

```
py audiobook-tagger.py search "The Last Hope" --author "Erin Hunter"
```

It prints each strategy, the parameters sent, how many results came back, and
each candidate's score against the acceptance floor. Menu option 15.

Several search terms are tried before a book is given up on. An album tag that
matches the parent folder is a series or box-set name, not a title
("Warriors 1: The Prophecies Begin"), so the book's own folder name is used
instead and the album becomes the series. If the first query returns nothing,
the folder-derived title is tried next.

When a book matches below `ask_below` and `--ask-asin` is set, you get scored
candidates and a prompt:

```
  UNCERTAIN MATCH  (no match)
  folder : ...\Foundation Series\2 - Forward
  best   : 'Forward' by 'Isaac Asimov'

  Audible candidates:
    1. [ 76.5] Forward the Foundation | Isaac Asimov | Larry McKeever | 2011-10-19 | Foundation #2 | B005WWT30E

  Enter a number, paste an ASIN (B0XXXXXXXX), 's' to skip this book,
  or press Enter to accept the best match as-is.
```

Typing anything that is not a number, ASIN, ID or URL runs a fresh Audible
search for that text and redraws the candidate list, so a book the automatic
queries could not find can be located by hand without leaving the run.

`--manual` prompts on every book regardless of score. `--yes` never prompts —
use it for scheduled tasks so they cannot hang waiting for input.

Prompting forces single-threaded operation so the output stays readable.

---

## Undo

Every file touched is snapshotted **before** it is written, cover art
included. Each entry is appended to `snapshot.jsonl` and flushed to disk
immediately, so a crash, a kill, or Ctrl-C still leaves a complete record of
everything already changed. `snapshot.json` is written at the end as a
convenience; rollback reads whichever exists.

```
py audiobook-tagger.py rollback --list       # what is available
py audiobook-tagger.py rollback              # most recent snapshot
py audiobook-tagger.py rollback 20260720-180720
py audiobook-tagger.py rollback -n           # preview
```

`--list` marks any snapshot whose run did not finish:

```
  snapshots under C:\audiobook-tagger\backups
    20260721-191702      4 file(s)  INTERRUPTED - partial run
```

Ctrl-C during a run stops cleanly rather than aborting mid-file, and prints the
rollback command for that run.

Rollback restores the fields this tool manages. It does not restore foreign
frames it never read. It also undoes `convert`: renamed files get their `.mp4`
name back, and remuxed or re-encoded ones get their original `.mp4` back from
the snapshot.

Backup directories are relative to the working directory by default — set
`backup_dir` to an absolute path if you run from more than one place, or
rollback won't find the snapshot.

---

## Reports

Written to `reports/` as HTML, CSV and JSON. Columns worth watching:

- **providers** — which sources actually contributed. If `audible` is absent,
  it isn't being consulted.
- **score** — match confidence. Anything under 100 deserves a look.
- **issues** — real problems (missing author, cover, publisher…).
- **notes** — informational only, e.g. unusual track numbering. No provider
  supplies track numbers, so this never counts as a failure.

---

## Troubleshooting

**`CERTIFICATE_VERIFY_FAILED` / `unable to get local issuer certificate`**
Python has no usable CA bundle. `py -m pip install certifi` fixes most cases.
Behind a TLS-inspecting proxy or AV, export its root to PEM and set
`ca_bundle: "C:/path/root.pem"`. Last resort: `ssl_verify: false`.

**`SyntaxError: Non-UTF-8 code starting with '\x96'`**
The file was saved as ANSI. The source is pure ASCII as shipped — re-download
rather than re-saving from an editor set to ANSI.

**`'python' is not recognized`**
Use `py`.

**A provider contributes nothing**
Run `doctor`. It shows which config was loaded, every path checked for
OpenAudible's JSON, per-field coverage of what that JSON can supply, a live
Audible probe, and per-book match results for both providers.

**Wrong metadata got written**
`rollback`, then raise `title_only_threshold`, or re-run with `--ask-asin`.

**M4A/M4B tracks show as a bare number, not `n/total`**
That is a storage difference, not a bug. ID3 keeps `TRCK` as one string
(`"1/30"`); MP4 keeps `trkn` as a pair, and most tag editors show only the
first half in a Track column. Run `inspect` to see the real pair, e.g.
`trkn [(1, 2)]`. If the total is genuinely `0`, `verify` reports
`track total missing (n of 0)` and `--renumber` fixes it.

**Tags don't look right**
`py audiobook-tagger.py inspect "D:\Audiobooks\Author\Book"` prints every raw
frame in every file plus the parsed interpretation, so you can see exactly what
is on disk rather than trusting a tag editor's column layout.

**Everything, in detail**
`--debug-data` logs every provider response and dumps the raw JSON under
`logs/payloads/<date>/`, numbered in call order, alongside the parsed result
for each book.

---

## Notes and limits

- Audible's catalog endpoint is public but undocumented. Field names can
  change and heavy use may be rate-limited; every call fails soft and the
  chain continues to the next provider.
- Roughly two HTTP calls per book (search plus cover) at about one per
  second. Once ASINs are written, later runs match by ASIN directly — faster
  and exact.
- OpenAudible's internal `books.json` is often far sparser than its
  File → Export dump. `doctor --find-json` finds every library JSON on disk
  and reports which fields each one actually carries.
- `--dry-run` changes nothing and still produces a full report.

---

## Version history

See [CHANGELOG.md](CHANGELOG.md).

## Plex and Audiobookshelf

**Plex** reads embedded tags, so a normal `--plex` tag run needs nothing extra.
It treats `.mp4` files as video, though: run `convert` first (see
[.mp4 audiobooks and Plex](#mp4-audiobooks-and-plex)).
Set the library to **Album sorting: By Name** for series grouping, and
`--write-cover-file` if you want a `cover.jpg` in each folder as well as the
embedded art.

**Audiobookshelf** trusts sidecar files above embedded tags, so `--abs` also
writes, next to each book:

- `metadata.opf` — title, authors (`opf:role="aut"`), narrators
  (`opf:role="nrt"`), publisher, date, language, description, ASIN, ISBN,
  genre, and Calibre-style `series` / `series_index`. Set the OPF above Folder
  Structure in the ABS library's metadata precedence so folder names can't
  override it.
- `desc.txt` — the description.
- `reader.txt` — the narrator.
- `cover.jpg`.

`metadata.json` is deliberately **not** written: Audiobookshelf owns that file
and regenerates it, so producing your own would fight the app. After moving or
tagging files, trigger a library scan in ABS so it reconciles paths.

Toggle the sidecars in the menu at **N → A**, or per run with `--abs`.

## License

MIT — see [LICENSE](LICENSE).

Dependencies are installed separately via pip and keep their own licenses;
note that mutagen is GPL-2.0-or-later, which matters only if you redistribute
this as a bundled binary rather than as a script. Metadata retrieved from
Audible, Open Library, Google Books, MusicBrainz and Cover Art Archive belongs
to those services. Not affiliated with Audible, Amazon, Plex, Audiobookshelf
or OpenAudible.
