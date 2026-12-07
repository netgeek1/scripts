# Changelog

All notable changes to audiobook-tagger. Format loosely follows
[Keep a Changelog](https://keepachangelog.com/); versioning is
[semantic](https://semver.org/).

---

## [2.3.0] - 2026-12-06

### Added
- **`serve --no-auth` / `ABT_WEB_AUTH=off`: the web UI without a login.**
  Until now `serve` refused to start without `ABT_WEB_PASSWORD` unless it
  listened on 127.0.0.1 only, so there was no way to run it open on a trusted
  network or behind a proxy that does its own login. Reproduced: with no
  password on 0.0.0.0 it logs "refusing to start an open web UI" and stops.
  - With either switch it starts on any address with no login, and logs a
    `NO LOGIN` warning saying what anyone who can reach it can do.
  - `ABT_WEB_AUTH=off` wins over `ABT_WEB_PASSWORD`, so the setting is never
    ambiguous.
  - The default is unchanged: no password and no switch still refuses.
  - With no login, `/login` redirects to the app and **Sign out** is hidden.
    The `X-ABT` header check on API writes stays on.
  - Tested by starting the server for real: refused by default; open with
    `--no-auth`, with `ABT_WEB_AUTH=off`, and with `ABT_WEB_AUTH=off` next to
    a password. A password alone still locks the API (401).

---

## [2.2.0] - 2026-12-06

### Added
- **`convert` offers to download ffmpeg when it is missing.** In 2.1.0 a
  missing ffmpeg only produced "needs ffmpeg ... install it" on each skipped
  file, and nothing helped you get it. Reproduced with ffmpeg off `PATH`: the
  `.mp4` with a video track was skipped, nothing more.
  - Now, when files need it (video track or non-AAC audio), an interactive run
    asks first. It shows the size, the source URL and where the copy goes.
  - It downloads the static build for this system from BtbN/FFmpeg-Builds:
    Windows x64 (`.zip`), Linux x64 or arm64 (`.tar.xz`).
  - The archive is checked against the SHA-256 in that release's
    `checksums.sha256` before anything is unpacked. Only the `ffmpeg` binary is
    extracted, into `tools/ffmpeg/` next to the script (or under
    `ABT_CONFIG_DIR`), and it has to run before it is used. Nothing is
    installed system-wide.
  - Answering no, `-y`, or an OS with no static build (macOS) downloads
    nothing. Those files are skipped and the right install command is printed.
    A dry run says the real run will offer it.
- **`get-ffmpeg`** command: the download alone. **`convert --get-ffmpeg`**
  downloads without asking.
- **Web UI:** when ffmpeg is missing, the folder's Convert controls show a note
  with a **Download ffmpeg** button, which runs `get-ffmpeg` as a job. It
  shows the install command instead where there is no static build.
  `/api/status` reports `ffmpeg`.
- `ffmpeg_binary` looks in the config key, then `PATH`, then the downloaded
  copy.
- Tested on Linux x64 against the real release: answer no (nothing saved),
  `-y` (nothing saved, command printed), a tampered checksum (refused, nothing
  saved), answer yes (downloaded, verified, saved, then used to remux), found
  again on the next run without `PATH`. The Windows archive was checked for
  its hash and the `bin/ffmpeg.exe` path inside; it was not run here.

---

## [2.1.0] - 2026-12-06

### Added
- **`convert`: .mp4 audiobooks to .m4b.** Plex decides by extension and
  treats any `.mp4` as a video, so `.mp4` audiobooks would not stay in an
  audiobook library. `.m4b` is the same container marked as an audiobook.
  Each `.mp4`'s track table is read in pure Python (`mp4_tracks`, no
  third-party code), and the least invasive fix is used:
  - **Audio only (AAC/ALAC):** renamed. Same bytes, tags, chapters, cover.
  - **With a video track:** remuxed by ffmpeg without it. Audio is copied, not
    re-encoded, and every MP4 tag is carried over. If the cover only existed
    as that video frame, the frame becomes the embedded cover.
  - **Other audio (AC-3, ...):** re-encoded to AAC at the source bitrate,
    clamped to 48k-128k, or at `convert_bitrate`.
  - **No audio:** left alone.
  - **Safety:** an existing `.m4b` is never overwritten. A converted file must
    have audio, no video and the same length (1% / 2 s) before it replaces the
    original; otherwise nothing is swapped and no `.part` file is left behind.
  - **Undo:** each conversion is recorded in the snapshot first. For a remux or
    re-encode, the original `.mp4` is moved into the snapshot's `originals/`
    folder (skipped when `backup_dir` lacks room), and `rollback` puts it back
    and removes the `.m4b`; renames are reversed. `--no-backup` deletes the
    original once verified instead.
  - Original timestamps go on the `.m4b`. Ctrl-C / web Cancel stops cleanly.
  - **Without ffmpeg** (`ffmpeg` config key, else `PATH`), renames still run
    and the rest are reported as skipped.
  - Menu action **16**; `organize --convert` converts first, in the same run
    and snapshot. In the web UI it is a guarded *Preview convert / Convert*
    pair on every folder and a checkbox on Organize; the folder browser marks
    `.mp4` files and counts them.
  - Tested against real files made with ffmpeg: audio-only, AAC + H.264, AC-3,
    video-only, an existing `.m4b`, a failing ffmpeg, no ffmpeg at all, then
    rollback (twice) and `--no-backup`.
- **Folder browser (web UI, Libraries page).** Drill down from a library root
  through Author / Series / Book, with breadcrumbs and the last folder
  remembered. Each folder shows its subfolders and its audio files with their
  current tags, length and size; a book folder also shows the book(s) a tag run
  would find there. Any folder can be scanned, verified, previewed, written,
  organized or renamed on its own; any folder, book or file can be inspected
  (the `inspect` dump); and any book can be looked up on Audible (search or
  ASIN) and written with the chosen ASIN directly, without waiting for the
  review queue. Paths outside the library roots are refused, including `..`.

### Fixed
- **Menu: Tag options -> 15 crashed** with `NameError: name 'g' is not
  defined` and never let you set the chapter-title template. A copy of the
  main menu's *Search* handler sat above the real item 15 in the Tag options
  menu, so it ran first, asked for a search term, then failed. Reproduced on
  2.0.0 (also present in 1.49.0); the stray block is gone and item 15 sets the
  template again.
- `no_backup` and `cover_mode` were missing from the menu's built-in defaults:
  they had ended up inside a trailing comment. Nothing failed, because the
  menu always loads them from the config first, but they are real entries
  again.

---

## [2.0.0] - 2026-12-06

### Added
- **Web UI: `serve`.** A single-user web front end over the same engine,
  standard library only (`http.server`, with the page, CSS and JavaScript
  embedded in the `.py`). mutagen is still the only hard dependency and the
  CLI, the text menu and Windows behaviour are unchanged. Pages: Libraries,
  Books, Review, Jobs (live log + Cancel), Organize / Rename, Rollback and
  Settings (every config key). Port `--port` / `ABT_PORT`, default 8585;
  password from `ABT_WEB_PASSWORD` (the server refuses to start without one
  unless it listens on 127.0.0.1 only). Jobs run one at a time, in-process, by
  calling `main()` with an argv, so a web run and a CLI run with the same flags
  do exactly the same thing.
- **Review queue.** Certain matches (>= 99.5, not tied, not a split sibling)
  are written. Every book the CLI would prompt for under `--ask-asin`
  (UNCERTAIN MATCH, MULTIPLE MATCHES, CONFIRM BOOK, NO MATCH) is held with its
  Audible candidates instead of being written; from the queue you pick a
  candidate, search with free text, paste an ASIN/URL, accept the best guess,
  or skip. Decided books are then written with the options of the run that
  queued them. The queue is a JSON file under `ABT_CONFIG_DIR/web/` and
  survives a restart. Checked against the offline harness: the queue holds
  exactly the five books the 1.49.1 CLI prompts for, with the same headers.
- **Dry-run guard in the web UI.** Write stays locked until a preview ran with
  the same library, options and settings (a hash of all three); any change
  locks it again. The same rule covers organize, rename and each rollback
  snapshot. This mirrors the menu's existing guard.
- **`ABT_CONFIG_DIR`.** When set, the config is read and written only there,
  and relative `log_dir` / `backup_dir` / `report_dir` resolve under it (the
  web queue and job history too). Before, they resolved against the working
  directory, so a container would scatter state wherever it was started.
  Reproduced: with the variable set, 1.49.1 still wrote the config next to the
  script and the logs into the working directory. Unset, nothing changes.
- **`organize` / `rename --on-conflict ask|clean|abort`.** Answers the
  "two items would land on one destination" question up front, so it can be
  decided without `input()`. Default `ask` keeps the old behaviour (and `-y`
  still aborts).
- **Creation-time note.** `CREATION_TIME_SUPPORTED` / `CREATION_TIME_NOTE`:
  NTFS creation time can only be restored on Windows (`SetFileTime`). On Linux,
  including writing to an SMB/CIFS share from the container, a rewritten file
  gets a new creation time; modified/access times are still restored. The web
  UI and README say so.

### Changed
- Engine hooks (no CLI-visible effect): `Options.chooser` replaces the
  interactive prompt when set and may return `"DEFER"` (book marked `review`,
  nothing written); `run_parallel` honours a `CANCEL` event exactly like
  Ctrl-C; `prompt_header()` is shared by the text prompt and the queue;
  `book_key()` identifies a book by its first file; `main()` can be limited
  to specific books and records its rows for the web UI. The run summary
  prints a `books review` line only when a chooser deferred something.
- The offline harness (fabricated MP3 frames, ffmpeg for M4B/FLAC/OGG, Audible
  stubbed through `http_json` / `http_bytes`) produces an identical prompt /
  match / status record for 1.49.1 and 2.0.0.
- **File name is now `audiobook-tagger.py`** (hyphen, like the repo and every
  other script), not `audiobook_tagger.py`. README examples follow.
  `build.sh` / `build.ps1` default to the new name and fall back to
  `audiobook_tagger.py` with a note to rename it, so local copies saved under
  the old name still build. The embedded copies are updated to match.
- **`build` tells the build script which file to bundle** (`SCRIPT=` for
  `build.sh`, `-Script` for `build.ps1`): its own path. Before, the scripts
  only guessed a default name, so `build` broke whenever the `.py` was saved
  under any other name, which was the case for the copy in the repo.

---

## [1.49.1] - 2026-12-06

### Fixed
- **The source was not pure ASCII any more, so an ANSI save broke it again.**
  `_demojibake` had the literal characters `Ã`/`Â` on three lines (its
  docstring, the detection regex and the "did it improve" count). Saving the
  file from an editor set to ANSI (cp1252) turned them into single bytes that
  are not valid UTF-8, and Python refused the whole file:
  `SyntaxError: (unicode error) 'utf-8' codec can't decode byte 0xc3` - the same
  class of failure 1.0.1 fixed. They are now written as `\u00c3` / `\u00c2`
  escapes. Reproduced first: 1.49.0 re-encoded as cp1252 fails `py_compile`,
  1.49.1 re-encoded the same way compiles. `_demojibake` returns identical
  results on the old and new code for every sample tried (mojibake, U+FFFD
  damage, clean accents, lone `Ã`, empty).

### Changed
- Author line is now "netgeek1 & Claude (Anthropic)" (docstring and LICENSE).
- The docstring and README format list now name MP4 alongside M4B/M4A
  (`.mp4` has been accepted since 1.40.0).
- README: the menu listing shows items **14** (Inspect), **15** (Search) and
  **B** (Build), and the command table documents `search`, `fields` and
  `build` with examples.
- `build.sh` / `build.ps1` ship alongside the script again; both were checked
  byte-identical to the base64 copies embedded in the `.py`.

---

## [1.49.0] - 2026-11-05

### Changed
- **`build` now recreates a missing build script instead of only falling back
  to PyInstaller.** Both build scripts are embedded in the single `.py` (base64,
  verified byte-identical to the standalone files), so a lone copy of the script
  can write out `build.sh` / `build.ps1` for the current OS and run it - the one
  file is fully self-sufficient for building its own executable. Direct
  PyInstaller invocation remains only as a last resort if the script cannot be
  written (e.g. a read-only directory).

---

## [1.48.0] - 2026-11-05

### Added
- **Build from the menu / CLI.** A new `build` command and menu entry
  (**B. Build .exe/binary**) produce the self-contained executable without
  leaving the tool. It runs the platform build script (`build.ps1` on Windows,
  `build.sh` elsewhere) when present, and falls back to invoking PyInstaller
  directly with the current interpreter otherwise. When already running as a
  frozen binary it says so instead of trying to rebuild. Verified end-to-end:
  the menu build produced a working binary, and the no-script fallback prints
  the exact `pip install pyinstaller` hint.

---

## [1.47.0] - 2026-11-05

### Added
- **Self-contained build support.** `build.ps1` (Windows) and `build.sh`
  (Linux/macOS) bundle the script plus mutagen and the optional libraries into a
  single `audiobook-tagger` executable via PyInstaller - no Python install
  needed to run the result. Build once, then copy the one file to any machine of
  the same OS/arch. (The Linux build was verified end-to-end: the frozen binary
  runs with no Python or mutagen on PATH and writes its config next to itself.)
- A frozen-aware `app_dir()` so a PyInstaller onefile exe writes its config and
  resolves sidecar paths next to the EXE (which persists) rather than the temp
  extraction dir (which is deleted on exit). No change to the plain-script
  behaviour.

---

## [1.46.0] - 2026-10-10

### Added
- **The match prompt now lists the file(s) being tagged.** For a single-file
  book it shows `file: <name>`; for a multi-file book it lists them. This makes
  split books in a shared folder distinguishable at the prompt - you can see
  whether this is "6 Fugitive Telemetry" or "7 System Collapse".

### Changed
- **Books that share a folder (split siblings) always prompt for confirmation**
  when `--ask-asin` is on, instead of auto-tagging on a certain match. Because
  they share a folder and often share or carry wrong tags, auto-tagging risked
  giving two different books the same match silently. The prompt header reads
  "CONFIRM BOOK" and names the file. Single-book folders are unaffected and
  still auto-tag on a certain match.

---

## [1.45.0] - 2026-10-10

### Fixed
- **A split book's search still used the shared album, so both halves matched
  the same title.** 1.44.0 made a split book take its title from the filename,
  but the filename ("Author - Series - 7 System Collapse") was not reduced to
  the book title, so the noisy query scored below the match floor, Audible
  returned nothing, and the book fell back to the shared album tag. A split
  book's title is now isolated from the text after the volume number
  ("System Collapse"), with author and series stripped, so each half resolves
  to its own book ("6 Fugitive Telemetry" -> #6, "7 System Collapse" -> #7)
  with distinct ASINs and series indices.

---

## [1.44.0] - 2026-10-10

### Fixed
- **Every book prompted even for a certain single match** when a stale
  `manual: true` sat in the saved config: config manual-mode overrode an
  explicit `--ask-asin` on the command line. An explicit `--ask-asin` now means
  "ask only when needed" and clears config manual-mode; only the `--manual`
  flag (or the menu's Tag MANUAL action) forces a prompt on every book.
- **Two books split out of one folder could not be told apart** when they
  shared an album tag ("6 Fugitive Telemetry" and "7 System Collapse" both
  tagged album "Fugitive Telemetry" both matched book #6). A book split from a
  shared folder now takes its search title from its own filename rather than
  the shared, unreliable album tag, so each resolves to the correct book.

---

## [1.43.0] - 2026-10-10

### Fixed
- **Tied top matches were decided by a silent coin-flip.** When two or more
  distinct Audible products scored within 0.5 of the top (e.g. a book and its
  "Dramatized Adaptation", both at 100), the first one was picked with no
  prompt - and after 1.42.0's certain-match auto-tagging, not even flagged. A
  real tie is now detected and always prompts ("MULTIPLE MATCHES"), with a note
  to watch for the dramatized vs regular edition, even when the score would
  otherwise auto-confirm. Running non-interactively records a review note
  instead of committing the pick silently.

---

## [1.42.0] - 2026-10-10

### Fixed
- **A confident match was labelled "UNCERTAIN MATCH" and prompted anyway.** With
  `ask_below=100`, a score that rounds to 100% but is fractionally under it
  (99.5-99.9, e.g. from multi-author or series scoring) tripped the
  below-threshold prompt. A score of 99.5 or higher is now treated as a certain
  match: it is auto-tagged without prompting under `ask_below=100`, and when a
  prompt does appear (e.g. `--manual`) a certain match reads "CONFIRM MATCH"
  rather than "UNCERTAIN MATCH". Genuinely uncertain scores (below 99.5) still
  prompt and now show one decimal so a near-miss is distinguishable from a
  perfect hit. `organize` uses the same 99.5 certainty threshold for holding
  back unmatched books.

---

## [1.41.0] - 2026-10-10

### Fixed
- **Two books in one folder stayed merged when they shared an album tag.** The
  album-tag grouping treated a shared album as proof of one book and never
  consulted the filenames - but a series name is routinely stamped into every
  file's album ("Murderbot Diaries, Book 6" on both "6 Fugitive Telemetry" and
  "7 System Collapse"). A shared or missing album now defers to the filename
  split: distinct volumes with distinct titles split into separate books, while
  chapters and parts stay grouped. Distinct album tags still split as before.

---

## [1.40.0] - 2026-10-10

### Fixed
- **`.mp4` audio files were not recognized at all.** `.mp4` is a standard
  audiobook container (MP4/M4A are the same format), but it was missing from the
  audio-extension set, so any book delivered as `.mp4` was invisible to the
  scanner. A library with three `.mp4` books in subfolders plus an eight-part
  `.mp4` book scanned as far fewer books than it had. `.mp4` is now read, tagged
  and written through the MP4 path like `.m4b`/`.m4a`.
- **Two single-file books in one folder were merged into one** when their names
  shared a prefix but carried distinct volume numbers AND distinct titles after
  the number ("... - 6 Fugitive Telemetry" / "... - 7 System Collapse"). Such
  files are now split into separate books; chapter files that merely count up
  ("Track 1", "1-8", "001") still stay grouped.

### Added
- A scan warning when a book folder also contains a format-only subfolder
  (`m4b/`, `mp3/`, …) that holds the same book in another format, so you can tag
  only one copy instead of both rather than having one silently dropped.

---

## [1.39.0] - 2026-09-17

### Fixed
- **The correct Audible book was found but scored too low to auto-match** when
  the album tag carried series/edition cruft ("Jatouche; Pyreans Series, Book
  03", "Libre: A Silver Ships Novel"). The whole string was both the search
  query and the text scored against the candidate, so the right book landed at
  ~50-82% and forced a manual confirm. Titles are now stripped of a trailing
  series/edition/volume suffix before scoring, so these match at 100%.
- The album tag is now used as an early search query (cleaned, then raw),
  ahead of the folder name - a book in a folder like "02 Libre" is searched as
  "Libre" from its tag instead of "02 Libre".

### Note
- Fixed a character-class bug where the dash list expanded into an unintended
  range; unrelated to output but it lived in the new title-suffix code.

---

## [1.38.0] - 2026-08-28

### Changed
- **The full plan is now shown before any `organize` or `rename` runs, not just
  on a dry run.** A real run lists every book/file and its destination (moves,
  conflicts, in-place, held) and then asks to proceed: `[y/N]` when there are no
  conflicts, or the clean/abort choice when there are. Previously a real run
  jumped straight to the conflict prompt showing only counts, so you could not
  review the moves before committing. Execution afterwards is quiet, since the
  plan was already displayed.

---

## [1.37.0] - 2026-08-28

### Changed
- **Dry run now previews the complete picture, not just conflicts.** Every book
  is listed with what would happen to it: `move` with its destination,
  `CONFLICT` with the shared destination (both colliding sources shown),
  `in place`, `held`, or `no dest`, followed by the reconciling accounting line.
  A dry run never prompts. `rename` previews the same way. The choose/abort
  prompt now appears only on a real run.

---

## [1.36.0] - 2026-08-28

### Changed
- `organize` now prints a reconciling breakdown so the numbers always add up
  to the scan count: "N scanned, X to move, Y in conflict, Z already in place,
  ..." Previously books that were already in the right place or held back for
  uncertain metadata silently dropped out, so "39 clean + 2 conflict" did not
  match "43 scanned". Every book is now accounted for in one of: to move,
  in conflict, already in place, held (uncertain metadata), or no destination.
- `rename` prints a matching accounting line at its conflict prompt.

---

## [1.35.0] - 2026-08-28

### Changed
- **`organize` and `rename` no longer abort the whole run on a collision.**
  They now separate the non-conflicting items from the conflicting ones, list
  the conflicts, and offer a choice: proceed with the clean ones only (leaving
  the conflicting items untouched), or abort and change nothing. A dry run
  previews the split without changing anything; a non-interactive run (`-y`)
  still takes the safe path and aborts.

---

## [1.34.0] - 2026-08-28

### Fixed
- **Parts of one book were split into separate books.** The per-book identity
  read the embedded TITLE when no ALBUM was present, but parts carry per-part
  titles ("Part 1", "Chapter 3"), so every part became its own book. Identity
  now uses the ALBUM tag only (a trailing "Part N"/"Book N" on the album is
  stripped so oddly-stamped albums still group). The filename fallback, used
  only when files carry no album, now keeps a shared-stem gapless number run
  (1,2,3) together as parts while still splitting genuine volume markers
  ("Book 1"/"Book 2", "Vol 1"/"Vol 2") and gapped/high runs (8,9,11).

### Known limitation
- For UNtagged files whose name literally contains the word "Book" immediately
  before a part number ("The Book 01", "The Book 02"), the filename heuristic
  cannot tell that "Book" is part of the title rather than a volume marker and
  will over-split. Tag the files first (the album tag resolves it), or put the
  parts in their own folder.

---

## [1.33.0] - 2026-08-28

### Fixed
- **Distinct books sharing a folder collapsed into one after `rename`.** Three
  separate books in one folder were tagged correctly (scan saw 3), but once
  `rename` replaced their filenames with bare titles the filename-based grouping
  could no longer tell them apart, so a later `organize` saw 1 book and moved
  all three into a single `Book NN` folder. Grouping now uses the embedded
  **album tag** as the authoritative per-book identity - files that share an
  album are one book's chapters, files with different albums are different
  books - and falls back to the filename heuristic only when albums are absent.

---

## [1.32.0] - 2026-08-12

### Fixed
- **`verify` marked fully-tagged books as `unknown`.** Any book with any issue
  was bucketed as unidentified. Status is now three-way: `ok`, `issues`
  (identified but something is missing), and `unknown` (could not identify the
  book at all - no title/author and no ASIN).
- **A single-file M4B with no embedded chapter markers was flagged "Missing
  Chapters" as an issue.** It plays fine and is fully tagged, so it is now a
  soft note ("no embedded chapter markers"), not a failure.
- **Chapter files named `NN - Title` were re-scanned as separate one-file
  books** (so one book appeared several times, each "Missing Chapters"). A
  leading track number with a shared title is now correctly regrouped as one
  book - this is exactly what the tool's own `rename` produces.

### Added
- `books issues` line in the run summary.

---

## [1.31.0] - 2026-08-12

### Added
- Audiobookshelf sidecar output via `--abs` (or menu **N → A**): writes
  `metadata.opf` (authors, narrators, series+index, ASIN/ISBN, description),
  `desc.txt`, `reader.txt` and `cover.jpg` next to each book. `metadata.json`
  is intentionally not written, since Audiobookshelf owns and regenerates it.

---

## [1.30.0] - 2026-07-21

### Fixed
- **Critical: `organize` tried to move the library root itself** when several
  loose single-file books shared it (`move C:\temp\books -> ...`), because it
  only knew how to move whole folders and those books had no folder of their
  own. It now moves such books file-by-file into new per-book folders and never
  moves a directory shared by more than one book.
- The organize base no longer climbs above the scan root (which once produced
  `C:\`). It roots at the configured library or the scan root; only a single
  dedicated book folder roots at its parent.

### Added
- `organize` lists books held back for uncertain metadata at the end of the run.
- Destination collision guard on `organize`, matching `rename`.
- `shutil`-based moves that create intermediate folders as needed.

---

## [1.29.0] - 2026-07-21

### Fixed
- **Critical: an author folder of loose single-file books was treated as one
  multi-file book**, so `rename` renumbered them together and mapped several
  distinct books onto the same filename (three books → `Book 1.m4b`), which on
  a real run would destroy files. A directory is now split into separate books
  when its files carry distinct whole-book volume numbers; chapters and parts
  of one book still stay grouped.

### Added
- **Collision guard** on `rename` and `organize`: every operation is planned
  first, and the whole run aborts (moving/renaming nothing) if two sources
  would land on the same target. Clashing names are reported.

---

## [1.28.0] - 2026-07-21

### Fixed
- `rename` skipped single-file books entirely (the `total < 2` guard), so a
  lone `Book.m4b` was never renamed. Single-file books now use
  `rename_template_single` (default `{title}`).
- `organize` built its `Author/Series/Book` tree under whatever path it was
  given, so pointing it at one book folder nested the destination inside the
  source (`Cannot move a directory into itself`). It now roots the tree at the
  configured library, or climbs to a safe base, and skips any move whose
  destination is inside its source.
- Series titles that reduce to a generic marketing subtitle
  (`He Who Fights with Monsters 9: A LitRPG Adventure`) no longer lose their
  real name — the `Series N` form is kept instead of `A LitRPG Adventure`.

### Added
- `rename_template_single` for single-file books.

---

## [1.27.0] - 2026-07-21

### Fixed
- `album_template` was rendered before the `--plex` field mapping, which then
  overwrote it. It is now applied last.
- Album-sort no longer doubles the series prefix when `album_template` already
  contains it (`Series 06 - Series 06 - Title`). The sort string is built from
  the title rather than the rendered album.

### Added
- `album_template` exposed in the config file and menu (**T → 16**).

---

## [1.26.0] - 2026-07-21

### Fixed
- **Album-sort was only correct for MP3.** MP4 wrote `soal` as the bare book
  title and Vorbis wrote no sort tag at all, so series did not group in Plex
  for M4B/M4A libraries. All three formats now share one builder producing
  `Series 06 - Title`, zero-padded, falling back to `Series - Title` when the
  volume has no number.

### Added
- `album_template` (default `{title}`) for putting the series in the visible
  album tag instead of relying on sort order.

---

## [1.25.0] - 2026-07-21

### Added
- `chapter_title_template` for the TITLE tag on multi-file books, which Plex
  displays as the chapter name — e.g. `Chapter {track}`,
  `{title} - Part {track2}`. Single-file books keep the book title. Warns if
  the template contains no `{track}`/`{track2}`, since every file would then
  be named identically.

---

## [1.24.0] - 2026-07-21

### Changed
- **Backups are now incremental.** Each entry is appended to `snapshot.jsonl`
  and fsync'd *before* its file is written, so a crash, kill or Ctrl-C still
  leaves a complete record of everything already changed. `snapshot.json` is
  still written at the end; rollback reads either. Truncated final lines are
  skipped with a warning.
- Ctrl-C stops cleanly, cancels pending work, finalises the snapshot and prints
  the exact rollback command.

### Added
- `rollback --list`, marking runs that did not finish as `INTERRUPTED`.
- `rollback` accepts a bare snapshot name as well as a path.

---

## [1.23.0] - 2026-07-21

### Added
- `fields` command listing every field name and the tag it writes per format.
- Warning when `--overwrite-fields` includes `author` but not `albumartist` —
  they are different tags (TPE1 vs TPE2), and rippers often park the narrator
  in Album Artist.
- Menu validates field names when entering an overwrite list.

---

## [1.22.0] - 2026-07-21

### Fixed
- **Audible search is keyword-first.** The `title` parameter matches a
  product's full title, and series entries are named
  `Warriors: Omen of the Stars #6: The Last Hope`, so `title=The Last Hope`
  returned nothing. Strategies now run keywords+author → keywords →
  title+author → title.
- Candidate titles are compared against their trailing segment too, so
  `The Last Hope` scores 100 against that full product name instead of 58 —
  previously the right book was fetched and then discarded.

### Added
- `strip_series_from_title` (default on) so the album tag reads `The Last Hope`
  rather than Audible's full product title.
- `search` command showing each strategy, the parameters sent, result counts
  and per-candidate scores against the acceptance floor. Menu option 15.

---

## [1.21.0] - 2026-07-21

### Added
- Warning when `--force` and `--overwrite-fields` are combined — force
  overwrites everything, making the field list meaningless.
- The echoed command line is shell-quoted so it can be pasted directly.

---

## [1.20.0] - 2026-07-21

### Fixed
- An album tag matching the parent folder is a series or box-set name, not a
  title (`Warriors 1: The Prophecies Begin`). The book's own folder name is
  used instead and the album becomes the series.
- Several search terms are tried before giving up, so a junk album tag no
  longer sinks an otherwise findable book.

### Added
- Typing free text at the ASIN prompt runs a fresh Audible search and redraws
  the candidate list.

---

## [1.19.0] - 2026-07-21

### Fixed
- Ripper placeholders (`Unknown Album`, `Unknown Artist`, `Track 3`,
  `<unknown>`, and Windows Media Player's `Unknown Album (4/6/2009 ...)`) are
  ignored rather than treated as titles and propagated into searches, folder
  names and filenames. Genuine titles like `Unknown Soldier` are kept.
- Shelf shorthand is stripped before searching (`SoS1 - The Shadow of
  Saganami` → `The Shadow of Saganami`).
- A bare Enter at the main menu redraws instead of quitting; only `Q`/`quit`/
  `exit` or EOF exits.

---

## [1.18.0] - 2026-07-21

### Added
- `preserve_mtime` (default on): each file's access and modified times are
  restored after a write, and on Windows the NTFS creation time too, via
  `SetFileTime`. `rollback` preserves them the same way. `--no-preserve-mtime`
  opts out.

---

## [1.17.0] - 2026-07-20

### Fixed
- **Multi-value ID3 frames were being concatenated.** ID3v2.3 separates several
  values with `/`, and `safe_name` deleted it as an illegal filename character,
  producing `Kristen WelchMeredith Mitchell`. Now `Kristen Welch, Meredith
  Mitchell`.
- `organize`/`rename` had their provider chain hardcoded to `existing, folder`,
  so they inherited junk tags instead of using the configured providers.
- Audible IDs are not always `B0xxxxxxxx`; ten-digit numeric IDs and pasted
  `audible.com/pd/...` URLs are now accepted.
- Cataloguing noise is stripped before searching (`Book 9 (Special) - Author -
  Title`, `Title (Series #1) by Author`).

### Added
- Series written to iTunes movement frames (`MVNM`/`MVIN`, `©mvn`/`©mvi`,
  `MOVEMENTNAME`/`MOVEMENT`) alongside `TXXX:SERIES`, controlled by
  `series_frames`.
- `organize_template`, `organize_template_no_series`, `rename_template`.
- Path diagnostics: close-name suggestions, case differences, stray whitespace,
  en/em dashes and curly quotes. The menu validates a library path on entry.
- `organize` refuses to move a book that matched below 100% with no ASIN.

---

## [1.16.0] - 2026-07-20

### Fixed
- A file carrying both `TDRC` and `TYER`/`TDAT` displayed as
  `2014\2014-06-17`. The year write now honours `--overwrite-fields year`, and
  normalising a date to its year no longer requires forcing at all.

### Added
- `verify` reports missing track totals (`n of 0`) as a note.

---

## [1.15.0] - 2026-07-20

### Added
- `comment_source`: `summary` (default), `series`, `both`, `none` — Audible has
  no comment field, so this decides what a comment should contain.
- **Menu settings persist.** Changes mark the session dirty, quitting offers to
  save, **C → 1** saves on demand. Saving re-renders the commented config with
  current values. Every menu toggle has a config key, so saved settings also
  apply to plain command-line runs.

---

## [1.14.0] - 2026-07-20

### Fixed
- `--overwrite-fields track` and `disc` were silently ignored; only
  `--force`/`--renumber` reached those writes.
- `--plex` unconditionally forced the flat genre, discarding `audible_genre`.

### Added
- Warnings when `provider_order` omits `existing` or `folder`.

---

## [1.13.0] - 2026-07-20

### Fixed
- **MP3 comments were never written.** `_write_id3` wrote a description frame
  but never `m.comment`; MP4 and Vorbis did. Now written as `COMM` with an
  empty description, which is what tag editors show as "Comment".

### Added
- `--overwrite-fields LIST` — overwrite named fields without `--force`.
- The `--plex` comment is deterministic instead of preferring an existing one.

---

## [1.12.0] - 2026-07-20

### Fixed
- Files sorted lexicographically, so `Part 10` landed between `Part 1` and
  `Part 2` and track numbers came out wrong. Now natural-sorted.
- Per-file titles were derived from filenames and collapsed inconsistently, so
  files in one book disagreed. Every file now carries the book title;
  `--chapter-titles` restores the old behaviour.
- Year is written as a single 4-digit value, clearing `TYER`/`TDAT`/`TDRL`/
  `TORY`/`TRDA` first.

### Added
- `inspect` command: raw tag frames plus the parsed interpretation.

---

## [1.11.0] - 2026-07-20

### Added
- Every command and flag reachable from the menu, across five settings screens
  (tag options, matching, providers, network/output, config).
- `-o/--option KEY=VALUE` to override any config key from the command line.
- Explicit `menu` subcommand.

---

## [1.10.0] - 2026-07-20

### Added
- `TXXX:AUTHOR_URL` built from Audible's author ASIN.
- Interactive menu, with a write guard requiring a dry run first.
- `--manual` (prompt on every book) and `-y/--yes` (never prompt).
- A commented config is written automatically when none is found.
- README.

### Fixed
- `--plex` album mapping is re-applied after a manual ASIN pick.

---

## [1.9.0] - 2026-07-20

### Added
- `-p/--providers` to override the provider order without a config file.
- `doctor` queries Audible per sampled book, not just once.

---

## [1.8.0] - 2026-07-20

### Fixed
- Title-only matches are held to a higher floor (`title_only_threshold`,
  default 90). `Foundation and Empire` scored 88 against `Foundation and Earth`
  once the author agreed — a wrong book, not a match.
- `--plex` no longer overrides `audible_genre`.

### Added
- TLS handling: certifi support, `ca_bundle`, `ssl_verify`, and targeted advice
  when a probe fails with `CERTIFICATE_VERIFY_FAILED`.
- Audible cover art requested at up to 2400px, upscaling the CDN filename.
- Default provider order puts `audible` first.

---

## [1.7.0] - 2026-07-20

### Added
- **Audible catalog provider** using the public, unauthenticated
  `/1.0/catalog/products` endpoint — no account or API key. Supplies narrator,
  publisher, summary, release date, series and index, ASIN, language and cover
  art. Region-selectable via `audible_region`.
- `doctor` probes Audible live and reports the result.

---

## [1.6.0] - 2026-07-20

### Added
- `--find-json` also scans the working directory, the script's folder, Desktop,
  and `\OpenAudible` on other fixed drives; `--scan PATH` adds more.
- Per-field counts in the scan output rather than present/absent.

---

## [1.5.0] - 2026-07-20

### Added
- `doctor --find-json`: searches the disk for library JSON files and reports
  which fields each one actually contains.

---

## [1.4.0] - 2026-07-20

### Fixed
- Cover art indexed recursively, since OpenAudible nests it under `art\`.
- Match hints have collection words trimmed (`Foundation Series` vs
  `Foundation`) before prefix stripping.

---

## [1.3.0] - 2026-07-20

### Fixed
- Path matching used `token_set_ratio`, which scored
  `...series 7 foundation and earth` against `...series 3 foundation` at 97 and
  matched the wrong volume. Now sequence-based with a 97 floor.
- Merged OpenAudible entries keyed on folder path rather than ASIN, which had
  split one book into two records.

### Added
- Multiple OpenAudible JSON sources merged, earlier files winning.
- Field-coverage table in `doctor`.

---

## [1.2.0] - 2026-07-20

### Fixed
- Series-prefixed titles (`Foundation 01 - Prelude to Foundation`) are stripped
  to the book title, with the number harvested as the series index.
- Track sequences validated per disc rather than across the whole book.

### Added
- `doctor` command.
- `--renumber` to rewrite track numbers 1..N without a full `--force`.

---

## [1.1.0] - 2026-07-19

### Fixed
- OpenAudible provider rewritten against the real schema — `narrated_by`, not
  `narratedBy`. HTML stripped from summaries, language normalised to ISO-639-2,
  cover lookup repaired.
- Books matched on their recorded folder path rather than fuzzy title guessing.
- A missing OpenAudible library is a visible warning listing every path tried.

### Added
- `openaudible_json`, `openaudible_genre`.

---

## [1.0.1] - 2026-07-19

### Fixed
- Source is pure ASCII with an encoding declaration. Literal en/em dashes in
  regexes became invalid bytes when the file was saved as ANSI on Windows,
  producing `SyntaxError: Non-UTF-8 code starting with '\x96'`.

---

## [1.0.0] - 2026-07-19

### Added
- Initial release. Scans a library, identifies books through a configurable
  provider chain, and writes Plex- and Audiobookshelf-friendly tags across MP3,
  M4B/M4A, FLAC and OGG.
- Providers: existing tags, OpenAudible, Open Library, Google Books,
  MusicBrainz, folder inference.
- Cover art download, resize and embed. Verification, duplicate detection, and
  HTML/CSV/JSON reports. Dry-run mode. Transaction-safe rollback. Parallel
  processing. YAML/JSON config and daily logs.
