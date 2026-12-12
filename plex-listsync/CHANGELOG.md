# Changelog

All notable changes, newest first. Two components are versioned separately:

- **installer**: `SCRIPT_VERSION` in `plex-listsync-installer.sh`
- **app**: `__version__` in `app/app.py`, which is also the image tag

Versions follow `MAJOR.MINOR.PATCH`.

## installer v1.8.11 / app v1.8.11 — 2026-12-12 — Tubi titles

### App 1.8.11
- **Fix: Tubi found 10 titles but matched none.** Labels read "Watch The Brood (1979) (Horror, Sci-Fi) Rated R"
  (your Debug). "Watch", the genre list, the rating and edition tags like "(Unrated Cut)" are removed and the year
  is kept for matching. Tubi's seven "Classic Doctor Who: The ... Doctor" series become one *Doctor Who*.
- Reader label patterns can rewrite as well as remove (`[pattern, replacement]`).
- ROADMAP: manual matching, a task queue with cancel, reordering, and a Sessions page like Lists (your list).
- 1 new test (119 in all).

## installer v1.8.10 / app v1.8.10 — 2026-12-12 — Shudder stays signed in

### App 1.8.10
- **Fix: Shudder asked to sign in again on every run.** watch.shudder.com keeps the sign-in in the page's
  localStorage, which Save session didn't copy (only cookies). Readers can now name origins whose localStorage is
  saved with the session (`storage`), encrypted like the cookies; before a read, keys the browser has lost are put
  back (a live sign-in is never overwritten). Shudder uses it.
- Sessions status shows how many storage entries were saved.
- 1 new test (118 in all).

## installer v1.8.9 / app v1.8.9 — 2026-12-12 — Shudder films

### App 1.8.9
- **Fix: Shudder read the shows but not Red Snow.** The film's tile doesn't link to any of the addresses the
  reader looked for. Shudder's My List page now reads every title tile on the page (the menus at the top are left
  out), and tells shows from films by the label: "Tales from the Crypt, 7 Seasons" is a show, a tile without a
  season count is a film. Season counts and running times are removed from the titles.
- **Debug** now lists the tiles' link addresses ("Tile link addresses") and samples a real title tile instead of a
  menu link, so a reader that skips titles shows why.
- Checked in Chrome against a page like yours (Tales from the Crypt and The Last Drive-In as shows, Red Snow as a
  film, Home/Movies/Series menu links ignored). 117 tests pass.

## installer v1.8.8 / app v1.8.8 — 2026-12-12 — Pluto TV watch list read

### App 1.8.8
- **Fix: Pluto TV found the "Watch List" row but read 0 titles.** Its tiles link to /us/shows/... and
  /us/movies/... (your Debug), not /on-demand/...; those addresses are now read, and give movie or show. The
  row's "Next slide" button is clicked while it's enabled, for longer watch lists.
- Checked in Chrome against a page built from your report: Star Trek: The Next Generation and The 100 (shows),
  Django Unchained and The Hangover (movies); the "Most Popular Movies" row is left out. 117 tests pass.

## installer v1.8.7 / app v1.8.7 — 2026-12-12 — Pluto, Shudder and Prime Video fixes

### App 1.8.7
- **Pluto TV:** the home-page row is headed "Watch List" (two words); that heading is now recognised. Title links
  under /on-demand/ are read.
- **Shudder:** the "Remove from Watchlist" button was read as a title. Watchlist buttons ("Add to / Remove from
  Watch List / Watchlist / My List") are now ignored everywhere.
- **Prime Video:** each tile is one season ("The Power Season 1", "Butterfly - Season 1", "Being Human (U.K.)
  Season 1") or carries a tag ("[OV]"), so 17 titles weren't found. Season/volume numbers, [OV]/[UHD]-style tags
  and "(U.K.)"/"(U.S.)" are removed, leaving the show's name.
- 2 new tests (117 in all).

## installer v1.8.6 / app v1.8.6 — 2026-12-12 — Shudder and Pluto TV addresses

### App 1.8.6
- **Shudder:** My List is read from watch.shudder.com/mylist (your note). Movie/show from the link address
  (/movie/, /series/, /show/, /season/).
- **Pluto TV:** the watchlist is read from the "Watchlist" row of pluto.tv/us/home (your note), found by its
  heading ("Watchlist", "My Watchlist" or "My List"), instead of clicking through On Demand.
- 1 new test (115 in all).

## installer v1.8.5 / app v1.8.5 — 2026-12-12 — Whole-title matches, Disney+ labels

### App 1.8.5
- **Fix: The Three Musketeers, Part 1: D'Artagnan still matched the 1911 film.** The 1.8.4 check only switched to
  a title TMDb lists on the service, and TMDb doesn't list either film on Hulu. Now, for titles read from a
  service, when the usual match's name covers only part of the title ("The Three Musketeers") and another TMDb
  title's name matches the whole of it, that one is used, even when TMDb doesn't say where it streams.
- **Fix: Disney+ watchlist titles not found.** The tile labels read "The Muppet Show Disney+ Original Select for
  details on this title." (your Debug); the "Select for details" text and brand tags (Disney+ Original, National
  Geographic, Hulu, Marvel, Pixar, Star Wars, FX, ...) are removed.
- 3 new tests (114 in all).

## installer v1.8.4 / app v1.8.4 — 2026-12-11 — Hulu and Disney+ fixes

### App 1.8.4
- **Disney+:** the watchlist is read from disneyplus.com/browse/watchlist (your report).
- **Hulu: "Cover art for ..." titles.** Poster text like "Cover art for Treadstone" now loses the prefix
  ("Cover art for", "Poster for", "Key art for", ...), so those 12 titles match.
- **Fix: The Three Musketeers, Part 1: D'Artagnan matched the 1911 film.** The "is it on the service" check also
  considers near-identical TMDb names (same words, give or take "Part 1"), used only when no exact name is on the
  service. It now finds *The Three Musketeers: D'Artagnan* (2023).
- **Fix: Full lists said titles on your Hulu watchlist weren't streaming on Hulu.** A title read from a service's
  own list (My List, library, its Top 10 / new / trending / leaving) is now always shown as on that service,
  whatever TMDb's "where to watch" says (TMDb often files Hulu titles under Disney+). Curated mode's "available
  to me now" counts them the same way.
- 4 new tests (111 in all).

## installer v1.8.3 / app v1.8.3 — 2026-12-11 — Apple TV titles

### App 1.8.3
- **Fix: Apple TV matched 1 of 30 titles.** The row is now read whole (30 titles over 10 pages), but each tile's
  text carried Apple's progress and badges ("Severance, Half Loop, S1, E2, 19 min left S1, E2 · 19m",
  "12 12 12 In Watchlist", "Swan Song, 1 hr 52 min left 1h 52m"), so TMDb found nothing. The episode title,
  season/episode, time left and badges are now removed, leaving the show or film title.
- Readers can list label patterns to remove (`strip`, regular expressions), applied to titles and to the
  movie/show hints.
- 1 new test (108 in all).

## installer v1.8.2 / app v1.8.2 — 2026-12-11 — Apple TV row, second try

### App 1.8.2
- **Fix: Apple TV read 0 titles.** The row's CSS match (`[class*=shelf]`) caught only the row's header, not its
  tiles (Debug 2026-12-11). The row is now found by its heading alone: the largest block around "Continue
  Watching on Apple TV" that holds no other row's heading. Paging uses the row's arrow button.
- A show you've started links to its episode (`/episode/`), which now counts as a show, not skipped.
- Generic readers read each title link once, taking its label, else its poster's text, else its title, else its
  text (`@best`), so a row whose tiles are labelled in different ways is read whole.
- 1 new test (107 in all); checked in Chrome against a page built from your report's HTML.

## installer v1.8.1 / app v1.8.1 — 2026-12-11 — Apple TV watchlist row

### App 1.8.1
- **Fix: Apple TV found no "Up Next" row.** Apple renamed it: the web page's first row, "Continue Watching on
  Apple TV", holds what you add with + (shown "In Watchlist") together with what you've started. The reader now
  looks for "Continue Watching" (or "Up Next" on older pages) and pages through the row with its > button. The
  web page shows only Apple TV titles, not other channels or store purchases.
- Row headings: a row's own "Previous Page" / "Next Page" controls no longer count as another row's heading.
- `scope_text` can be a list of headings.
- Generic readers (1.8.0 services) now use whichever reading of the title links finds the most titles, not the
  first that finds any (Apple labels only some tiles).
- Movie/show from link addresses is read from the whole page when the list is found by its heading.
- 1 new test (106 in all); checked in Chrome against a page built like your report.

## installer v1.8.0 / app v1.8.0 — 2026-12-11 — More streaming services

### App 1.8.0
- **New session readers (first versions)** for the services you chose:
  - My List / watchlist: **Prime Video**, **Disney+**, **Hulu**, **Peacock**, **Apple TV+** (the Up Next row),
    **Tubi** (Account > History & My List), **Pluto TV**, **The Roku Channel** (Save List), **Shudder**.
  - Purchases / library: **Prime Video** (Purchases & Rentals), **Fandango at Home**, **YouTube** (Your movies &
    TV).
  - Built from each service's help pages and the form of its title links; **not yet checked against your
    signed-in pages**. Each needs one Sessions > Debug to confirm or tune.
- Readers can click through to a list behind a tab or menu (`nav`); where the click is needed (`nav_required`:
  Prime purchases, Pluto, Roku, Fandango) and the tab isn't found, the read stops with a message rather than
  reading the wrong page.
- Movie or show from the title link's address where the service puts it there (Hulu, Disney+, Peacock, Apple TV+,
  Tubi, Pluto, Shudder, Fandango) (`link_types`); used like Netflix's and HBO Max's labels.
- Tabbed pages: tiles of hidden tabs are skipped (`visible_only`), so a watchlist read doesn't pick up purchases.
- 2 new tests (105 in all); the generic reader, tab clicks and hidden-tab skipping were run in Chrome against a
  test page.

## installer v1.7.5 / app v1.7.5 — 2026-12-11 — HBO Max My List reader

### App 1.7.5
- **Fix: HBO Max My List mixed in "Recommended For You".** The My List heading wasn't found, so the whole My Stuff
  page was read: your My List grid plus the 20-title recommendation rail under it. Now only the My List tab panel
  is read (from your Debug report of 2026-12-11), scrolling it to the end so lazily loaded rows are included. If
  the panel isn't there (HBO changes the page), the read fails and the last good list is kept, instead of
  falling back to the whole page.
- **HBO Max says movie or show**, from each tile's link (/movie/... or /show/...), and gives the movie's year;
  both are used for matching, like Netflix's labels.
- Labels also drop "S3 Coming Soon", "Series Finale", "Season Finale" and premiere badges.
- 1 new test (103 in all); the reader was run in Chrome against a page built like your Debug sample.

## installer v1.7.4 / app v1.7.4 — 2026-12-11 — Match the version that is on the service

### App 1.7.4
- **Fix: Netflix titles matched to the wrong film or series** (same name, other year or type). A title read from a
  service's own page is on that service, so when the usual match isn't streaming there (TMDb "where to watch",
  your region), every TMDb title of exactly that name, film or series and any year, is checked and the one on
  the service is used. Each correction is listed in the run log. Applies to Netflix, HBO Max, Paramount+ and the
  other session readers; titles that came with IDs (Younify/Trakt) aren't checked. Cached for a day.
- **Netflix movie release years** are read from the page data when present and used for matching. Series years
  aren't used (Netflix often shows the latest season's year).
- **Plex Lists:** a title replaced by a corrected match is taken off without going to "- Removed"; Plan shows it.
- **Debug** now lists the titles every selector found, not only the one used, and the number of movie release
  years read. This is to fix the HBO Max / Paramount+ reader, which takes the few labelled tiles when the posters'
  text has many more titles; the switch is built (adapter option `prefer_most`) but held until a Debug report shows
  whether those posters are only My List.
- 4 new tests (102 in all).

## installer v1.7.3 / app v1.7.3 — 2026-12-11 — Sync only the Plex Lists

### App 1.7.3
- **New: Sync Plex Lists** (Dashboard) and **Sync Plex Lists now** (Plex Lists tab): a run that only updates the
  Plex Lists and their "- Removed" lists, from the titles saved by the last read. No streaming service is opened,
  and Kometa, watchlists, Seerr and Radarr/Sonarr are skipped. **Read the services again first** reads My List
  before syncing. Journaled like any run (Undo works); the run history shows it as "plexlists".
- Command line: `python3 /app/app.py plexlists [--reread]`; route `POST /api/run/plex-lists`.
- 2 new tests (98 in all).

### Installer 1.7.3
- `--sync-plex-lists [--reread]` and menu **L) Sync Plex Lists**.

## installer v1.7.2 / app v1.7.2 — 2026-12-11 — Plex List stopped at 20 titles (rate limit)

### App 1.7.2
- **Fix: a Plex List stopped after 20 titles.** Plex's Lists service answered "Rate limit exceeded!" (HTTP 500)
  after 20 adds in about 3 seconds, and the run gave up on the list. Changes are now paced (about one a second).
  When Plex still refuses, plex-listsync waits (20 s, 45 s, 90 s, 180 s), halves its pace and retries; the slower
  pace is remembered. If Plex keeps refusing, the list stops cleanly with a warning and the next run continues where
  it stopped (titles already added are not added again).
- **Fix:** changes made before an error or the rate limit are now always written to the change journal, so Undo
  covers them. (In 1.7.1 the 20 titles added before the error were not journaled.)
- Undo of Plex List changes is paced the same way.
- 2 new tests (96 in all).

## installer v1.7.1 / app v1.7.1 — 2026-12-10 — "To remove on Netflix", Plex List run log

### App 1.7.1
- **New: To remove on the service** (top of the Plex Lists tab). Titles still on a streaming My List that you marked
  (**Full lists → Mark: remove on the service / Unmark**) or watched in Plex, with a link to the title on Netflix's
  search, **Copy titles** and **Done: hide ticked**. A title leaves by itself once My List is read without it.
  plex-listsync never changes the streaming account: Netflix's Terms of Use forbid automated access, so removing
  stays manual (your choice). Full lists shows a "to remove" chip on marked titles.
- **Run log for Plex Lists:** the step now always says what it did or why it was skipped (no list has Plex List
  on, lists switched off, Plex not configured), which lists it keeps and how it signs in. A failure reading the
  library or reaching Plex's Lists service is reported as a step error instead of aborting the whole run.
- **Fix:** a run no longer wipes picks or "to remove" marks made in the web UI while it was running.
- Routes `/api/service-removals`, `/mark`, `/done`; module `svcremove.py`. 2 new tests (94 in all); the new section
  was checked in Chrome.

## installer v1.7.0 / app v1.7.0 — 2026-12-10 — Plex List output (curated watchlist step 4)

### App 1.7.0
- **New output: Plex List** (Lists → Edit → Outputs). Keeps a Plex List on your Plex account in step with the
  source, signed in with the Plex token (your server can't make Lists; they live on plex.tv).
  - **Layout:** one list per source with Movies and TV together in the service's order (default), or one per
    plex-listsync list.
  - **Visibility** per list, Private by default; **name** per list (default: the source's name). Changes apply to
    both lists on the next run.
  - **"&lt;name&gt; - Removed":** a title that leaves the source or is watched in Plex (shows: every episode on the
    server) moves there; it moves back if it returns unwatched. Why and when are kept by plex-listsync.
  - Order follows the source when Plex shows the whole list; titles you add by hand stay, at the end.
  - **Short-read guard:** if more than a quarter of the list (and more than 10 titles) vanish at once, nothing is
    moved that run and the run is marked with a warning.
  - Only lists plex-listsync created are changed; a list deleted on watch.plex.tv is made again.
  - Plex matches are remembered; a title Plex can't find is searched again after a week.
- **New tab: Plex Lists**: links to both lists, counts, order status, unmatched titles, every Removed title with why
  and since when, and the move history.
- **Plan** shows lists to create, adds, moves to Removed (with the reason) and moves back. **Undo** reverses a run's
  adds and removals, deletes lists that run created, and restores the record.
- **Connections → Plex → Plex Lists sign in with:** the Plex token (default) or the built-in browser.
- Diagnostics: a Plex Lists section, including a redacted sample of a list's page (to add paging if Plex splits long
  lists).
- New run step 6 (Plex Lists); journal change kind `plexlist_changes`; route `/api/plex-lists`; module
  `listout.py`.
- 10 new tests (92 in all) against a stand-in for Plex's Lists service: the whole add / leave / watched / return
  cycle, Undo, rename, visibility, re-creating a deleted list, hand edits, partial pages, Plan, the short-read guard,
  and a full run. The new tab and list editor were checked in Chrome.

## installer v1.6.1 / app v1.6.1 — 2026-12-10 — Plex Lists access check

### App 1.6.1
- Your capture is decoded: watch.plex.tv creates and edits Plex Lists through its own relay to Plex's
  `luma.plex.tv` service. All calls (create, add, remove, reorder, rename, privacy, delete) are written up in
  ROADMAP.md (Plex Lists, item 1).
- **New: Connections → Plex → Check Plex Lists access.** Creates a private `pls-check-…` list, reads its id, adds
  and removes one title, and deletes it. Done twice: with the Plex token, and through the signed-in built-in
  browser. The result decides how step 4 (Plex List output) signs in. Nothing is left behind, even when a step
  fails.
- New module `plexlists.py` (the Lists calls step 4 will use) and route `/api/plexlists/probe`.
- 2 new tests (82 in all). The check was also run in real Chrome against a stand-in for Plex: browser way, token
  way, a refused token, clean-up, and no token or email in the report.

## installer v1.6.0 / app v1.6.0 — 2026-12-10 — network recorder

### App 1.6.0
- **New Network recorder** (Sessions tab, curated watchlist step 3): records the requests a site's own web page
  makes in the built-in browser, to work out undocumented APIs. First use: how watch.plex.tv creates and edits
  Plex Lists.
  - Covers every tab, including tabs opened after Start, and only the hosts entered (default `plex.tv`, subdomains
    included).
  - Keeps the method, URL, request body, status and API replies (JSON/XML). Page and script bodies are noted but not
    kept.
  - Removed before anything is kept: tokens and keys (in URLs, headers and JSON keys such as `authToken`), cookies,
    Authorization and other sign-in headers, PINs, and email addresses. Every value removed is also scrubbed from
    anywhere else in the capture.
  - Held in memory only, up to 2,000 requests. **Download capture** gives one JSON file.
- New routes: `/api/browser/record` (status), `/start`, `/stop`, `/capture`.
- 2 new tests (80 in all) for redaction and scrubbing.
- Checked in real Chrome against a page making Plex-like calls, through the web UI: Start, live request list, Stop,
  Download. No token or email in the file, the other host ignored, a tab opened after Start recorded.
  - That check caught a token embedded in a page's HTML, which led to keeping API replies only and scrubbing every
    copy of a removed value.

### Installer 1.6.0
- Carries app 1.6.0.

## installer v1.5.0 / app v1.5.0 — 2026-12-10 — curated watchlist mode

### App 1.5.0
- **New Watchlist mode in the list editor: "curated: keep it short"** (curated watchlist, step 2). On every run,
  per person, the watchlist keeps:
  - the person's **picks** from Full lists;
  - the **newest N** titles of the source (first in the service's order), by default only ones available to them
    now (in the Plex library or on My services);
  - anything they **added themselves**, which is never touched.
- **What else happens on each run:**
  - Titles this source put on the watchlist that aren't in that set are **taken off**, including titles that left
    the source. A backup of the watchlist is saved first, each removal is recorded in Plan & changes and can be
    undone, and the titles stay in Full lists.
  - A newest-N title the person took off by hand counts as dismissed: it isn't added back, and the next one moves
    up.
  - A source's Movies and TV lists are handled together: N counts across both, in the service's order.
- **Plan** shows, per person and source, what's kept (picks marked), what's added and what's taken off, with titles.
- **Safety for old data:** lists last read before 1.4.0 don't know the service's order. Curated mode waits for the
  next read, and Plan says so.
- New list settings: `watchlist_mode` (`all` | `curated`), `watchlist_newest` (0-500, default 10),
  `watchlist_available` (default on).
- 2 new tests (78 in all): the rules (picks, newest available, dismissed, hand-added untouched, left the source),
  and the run step end to end against the mock watchlist service. Checked in Chrome: editor fields, saving, and
  Plan's output.

### Installer 1.5.0
- Carries app 1.5.0.

## installer v1.4.1 / app v1.4.1 — 2026-12-10 — hover cards for titles

### App 1.4.1
- **Hover a title** on Full lists or Watchlists for a card with the poster, year, type, TMDb rating and votes,
  genres, runtime or seasons (and whether a show has ended), the summary, and where it streams (your services
  first).
  - Details come from TMDb via a new `/api/title/<movie|show>/<tmdb id>`, cached for a week.
  - The card shows after a short pause, so moving down the list doesn't look up every title.
  - Posters load from `image.tmdb.org` in your browser.
- 1 new test (76 in all). Checked in Chrome: the card shows by the pointer and goes when the pointer leaves.

### Installer 1.4.1
- Carries app 1.4.1.

## installer v1.4.0 / app v1.4.0 — 2026-12-10 — Full lists page

### App 1.4.0
- **New Full lists tab** (curated watchlist, step 1): a source's whole list, so the Plex watchlist only needs to hold
  what you want next.
  - A streaming My List's Movies and TV halves are merged again, in the service's own order. Each title now records
    its place on the service's page when it's read.
  - **My services:** pick the services you subscribe to. "Streaming on" comes from TMDb's where-to-watch data for
    your region (subscription, free or with ads), cached for a day.
  - Columns: order, title, type, in library, streaming on, on the watchlist, picked.
  - Filters include **available to me now** (in your library or on one of your services).
  - **Add to watchlist:** adds the ticked titles and remembers them as picks (for step 2's curated mode).
  - **Take off watchlist:** forgets the picks and removes the titles from the watchlist (backed up, undoable). They
    stay in the full list.
- New setting `streaming.my_services`.
- 4 new tests (75 in all): merging in service order, availability and watchlist matching, picks, and the add-picks
  job. Checked in Chrome: load, filter, add to watchlist, take off.

### Installer 1.4.0
- Carries app 1.4.0.

## installer v1.3.0 / app v1.3.0 — 2026-12-10 — Watchlists page

### App 1.3.0
- **New Watchlists tab** (roadmap: Watchlists item 5).
  - **Read:** pick a person (you or a Plex Home user) and load their whole Plex watchlist, paged. Each title shows
    Movie/TV, date added, **in your library**, **watched** and **added by**.
    - "In library" and "watched" are matched to your server by Plex's own ID (`plex://...`), from one library read.
    - "Added by" names the plex-listsync list that added the title, or "by hand".
  - **Filters**, combinable: type; in library; watched; added by plex-listsync (any list or one) or by hand; added
    more than N days ago; release years; title text.
  - **Paste a list** of titles or IDs to select them. It reports what matched, what's ambiguous and what's missing.
  - **Remove selected:**
    - The whole watchlist is backed up first, automatically.
    - More than 25 titles needs `REMOVE` typed.
    - Runs in the background with the live log.
    - Recorded in Plan & changes and undoable there.
    - Lists don't add removed titles back.
  - **Backups:** Back up now, the last 20 kept per person, View, Download (JSON). **Restore selected** or **Restore
    all missing** (more than 25 needs `RESTORE` typed), also recorded and undoable.
- **plex-listsync remembers which list added each watchlist title,** for "Added by". Adds made before 1.3.0 are
  taken from the change journal.
- **Change journal:** a new "titles removed from a watchlist" change. Its Undo puts the titles back.
- 5 new tests against a mock of Plex's watchlist service: paging, library/watched matching, paste matching,
  remove → backup → journal → undo, and restore. Checked in Chrome: load, filter, select, remove, view backup,
  restore.

### Installer 1.3.0
- Carries app 1.3.0. Watchlist backups live in the data folder and are included in `--backup`.

## installer v1.2.9 / app v1.2.9 — 2026-12-10 — Kometa builds the collections

### App 1.2.9
- **Every collection failed with "collection_order: custom can only be used with a single builder per
  collection".** Lists were written as `tmdb_movie: [id, id, ...]`, which Kometa splits into one builder per ID.
  Custom order, which keeps a list's order, allows only one builder.
  - Each list is now one Kometa `text` builder with `tmdb:<id>` entries, in list order.
  - `text` is one builder and is allowed with custom order. In a movie library the entries are read as movies, in
    a TV library as shows.
  - Checked with Kometa 2.5.4's own collection validation: the old definition gives your exact error, the new one
    passes as one `text` builder with custom order.
- **Kometa errors fail the run:** errors in Kometa's Error Summary, such as a collection that couldn't be built,
  now mark the Kometa step and the run as failed. Before, only critical errors did, so this run showed "OK".
- **New `dev/kometa-compat/run.sh [tag]`:** downloads a Kometa release and checks the generated config.yml (secrets)
  and collections with that release's own code. 3 checks pass on v2.5.4.

### Installer 1.2.9
- Carries app 1.2.9.

## installer v1.2.8 / app v1.2.8 — 2026-12-10 — Kometa gets the real keys

### App 1.2.8
- **Kometa always said "TMDb Error: Invalid API key", whatever key was pasted.** plex-listsync wrote its secrets
  into config.yml as `!env_var NAME`. Kometa 2.5.4 doesn't know that tag (it's Recyclarr's), so it loaded the
  variable's name (`LS_TMDB_APIKEY`) as the key. The Plex token, Radarr/Sonarr keys and MDBList key were affected
  the same way.
  - config.yml now uses Kometa's own syntax: `<<LS_TMDB_APIKEY>>`, filled in from the environment variable
    `KOMETA_LS_TMDB_APIKEY` that the runner sets only for the run.
  - Checked with Kometa 2.5.4's own config loader on the generated config.yml. 1.2.7's config gave Kometa the tag
    `!env_var 'LS_TMDB_APIKEY'` as the TMDb key. 1.2.8's gives it the real TMDb key and Plex token.
- README 4.1: removed the advice to take the Plex token from `Preferences.xml`, which Kometa's documentation warns
  against. The second method now reads `myPlexAccessToken` from app.plex.tv's local storage.
- Compiled `__pycache__` files are no longer tracked in the source repository; packages never included them.

### Installer 1.2.8
- Carries app 1.2.8.

## installer v1.2.7 / app v1.2.7 — 2026-12-10 — long page reads no longer time out

### App 1.2.7
- **"Error: Connection timed out" after about 60 seconds of reading.** The connection to the built-in browser
  gave up after 60 seconds without a message, whatever the read's own time limit was. Reading a long My List (about
  90 pages) takes longer than that.
  - Each browser call now waits for its own deadline: 9 minutes for a run, 4 for Debug.
  - Reproduced in Chrome through plex-listsync's own browser connection on the 450-title mock: 1.2.6 failed after
    60s with "Connection timed out"; 1.2.7 read all 450 in 94s.

### Installer 1.2.7
- Carries app 1.2.7.

## installer v1.2.6 / app v1.2.6 — 2026-12-10 — Netflix My List: page past "My Next Guest"

### App 1.2.6
- **Netflix My List stopped at about 229 of ~450 titles.** The reader found the row's next arrow with any label
  containing "next". The poster *My Next Guest Needs No Introduction With David Letterman* matched first, so the
  reader opened that show's details window. The window covered the row, further clicks did nothing, and the reader
  reported the end of the list.
  - Paging now clicks only real buttons (Netflix's `carousel-hawkins-right-button` / "See more titles"), never a
    title card.
  - A details window opened by mistake is closed, and paging carries on.
  - The stop message no longer claims the end of the list. It now reads "4 pages in a row added no new titles".
  - Netflix titles are read from the cards first (`a[data-uia='standard-card']`).
  - Reproduced in Chrome on a mock of the new My List row with that poster in it: 1.2.5 stopped at 236 titles,
    1.2.6 reads all 450.

### Installer 1.2.6
- Carries app 1.2.6.

## installer v1.2.5 / app v1.2.5 — 2026-12-10 — full Netflix My List, Plan & changes tab shows

### App 1.2.5
- **Netflix My List was cut short at about 210 titles.** Paging through the My List row with its next arrow
  counted against a 40-round safety cap, at about 5 titles per page.
  - Paging now continues until the row wraps back to titles already read. Limits: 600 pages and 9 minutes
    (4 for Debug).
  - Tested in Chrome on a 450-title mock row: all 450 read in 78 pages, about 1.5 minutes.
- **Why reading stopped** is now reported in the run log, Preview and Debug ("Paging: 78 pages; stopped because
  the row wrapped around ..."). Stopping at a limit gives a warning that the list may be incomplete, so a partial
  list no longer looks complete.
- **The Plan & changes tab was blank:** its section sat outside the page's main area (since 1.2.0). Checked in
  Chrome: the plan, the change journal and the Undo dialog all show.
- Copy in the Diagnostics dialog was checked in Chrome: the button changes to "Copied".

### Installer 1.2.5
- Carries app 1.2.5.

## installer v1.2.4 / app v1.2.4 — 2026-12-10 — movie/show matching, Kometa key check, Copy button

### App 1.2.4
- **Movies matched as TV shows (and the reverse) on My List / history pages:**
  - **Netflix's own labels:** whether a title is a movie or a show is read from Netflix's page data when it's
    there, and decides without guessing. Sessions → Debug shows how many titles were labelled.
  - **Fairer comparison when there's no label:** an exact title match now beats a partial or alternative-title
    match in either direction. Before, a partial match in the list's own type was enough.
    - This fixes *The Croods*, *Ultraman: Rising*, *Rurouni Kenshin: The Beginning* and *Dungeons & Dragons: Honor
      Among Thieves* (matched as the 1983 cartoon).
  - When both types match exactly, the one with more than twice the TMDb votes wins (*The Equalizer*, *Kate*).
- **Kometa key check:** before starting Kometa, the run asks TMDb whether the exact key Kometa will get works.
  - If not, Kometa isn't started, and the run says why, with the last 4 characters of the key.
  - Before, Kometa started and stopped at once with "Invalid API key".
- **Copy buttons** work in dialogs (Diagnostics, Kometa files). On plain http the old fallback copied nothing in a
  dialog. The button now says "Copied"; if copying fails, the text is selected for Ctrl+C.
- 7 new tests (66 in all).

### Installer 1.2.4
- Carries app 1.2.4.

## installer v1.2.3 / app v1.2.3 — 2026-12-09 — first real Kometa run fixes

### App 1.2.3
- **Kometa and the TMDb key:** Kometa accepts only TMDb's v3 API Key, so a pasted Read Access Token made it stop
  at startup with "Invalid API key". plex-listsync now gives Kometa the v3 key carried inside the token.
  - The TMDb Test says which kind of key was pasted and checks that Kometa's key works.
  - The derived key is masked in "View generated files" and in Diagnostics.
- **Kometa errors fail the run:** Kometa exits with code 0 even when a critical error stops it. plex-listsync now
  reads the Critical and Error summaries at the end of Kometa's log.
  - A critical error marks the Kometa step and the run as failed, with a hint (TMDb key, Plex sign-in, Plex
    unreachable).
  - Error-summary lines are shown in the run log.
- **The run log lists titles:**
  - Before Kometa runs: for each collection and playlist, how many of the list's titles you own, then every title
    that goes in.
  - After Kometa: the titles added and removed in each changed collection and playlist.
  - Each watchlist add, with the person it went to.
- **Per-run limits:** "Watchlist adds per run" is one total for the whole run; before, it counted per list and per
  person. `0` now means no limit for both watchlist adds and Seerr requests; before, `0` stopped all adds. Plan
  uses the same rules.
- **HBO Max:** a trailing "New" badge is cleaned off titles ("I Want Your Sex. New").
- 7 new tests (59 in all), including a Kometa log with a critical TMDb error.

### Installer 1.2.3
- Carries app 1.2.3.

## installer v1.2.2 / app v1.2.2 — 2026-12-09 — Plex over https by default

### App 1.2.2
- **Plex over https by default:** `192.168.0.10` becomes `https://192.168.0.10:32400`.
- **New "Check Plex's certificate" option** (Connections → Plex), off by default. Plex's certificate is issued
  for `*.plex.direct`, so it can't match an IP address; the connection is encrypted either way.
  - Kometa gets the same choice through its Plex-only `verify_ssl`.
  - The general Verify TLS setting now covers Radarr, Sonarr and other sites only.
- **Upgrade:** settings saved by an older version have an `http://` Plex URL switched to `https://` once. If Plex's
  Secure connections is Disabled, the connection test says to put `http://` back.
- The connection test also recognises a Plex that answers only over plain http (Secure connections Disabled).
- README: Collections and playlists explained in Plex terms (5.2); https and the certificate explained (4.1).
- 2 new tests (54 in all).

### Installer 1.2.2
- Carries app 1.2.2.

## installer v1.2.1 / app v1.2.1 — 2026-12-09 — Plex URL default port, clearer connection errors

### App 1.2.1
- **Plex URL:** `http://` and Plex's default port 32400 are added when left out, both in the web UI field and when
  settings are saved. So `192.168.0.10` becomes `http://192.168.0.10:32400`. Kometa's config uses the same address.
- **Plex connection errors explained:** when Plex can't be reached, the test probes the host and says what to change:
  - Plex answers only over https: Secure connections is Required, which is what makes plain http fail with
    "Connection reset by peer".
  - Plex's certificate doesn't match the IP: turn off Verify TLS.
  - Plex answers on port 32400 instead of the port given.
  - `localhost` points at the container itself.
  - Something answers on that port, but it isn't Plex.
  - Nothing answers at all.
- 4 new tests (52 in all).

### Installer 1.2.1
- Carries app 1.2.1. README 4.1 explains the default port and Secure connections.

## installer v1.2.0 / app v1.2.0 — 2026-12-09 — Plan, Test one list, change journal + Undo, Diagnostics

### App 1.2.0
- **Plan (dry run):** Dashboard, Lists (per list) and `--plan`.
  - Reads the lists and compares them with Plex, Radarr/Sonarr and the run memory.
  - Shows per list: collections to create, titles to add or remove, playlists, Radarr/Sonarr adds, Seerr requests
    and watchlist adds, each with its titles.
  - Warns when a collection of yours already has a list's name.
  - Changes nothing, not even the saved list results.
- **Test one list:** Lists → Test.
  - Runs one saved list, even when it's switched off.
  - Kometa runs with `--run-collections` / `--run-libraries`, so it builds only that list's collection (and
    Radarr/Sonarr adds). Its Seerr and watchlist outputs run too.
  - The names reach Kometa as single quoted arguments, from their own files.
- **Change journal:** new tab *Plan & changes* and `--journal`. Every run records what it changed:
  - Kometa's part: Plex collections (both libraries, built-ins included) and the owner's playlists are read before
    and after Kometa runs. Radarr/Sonarr titles that appear with your tag are recorded too.
  - plex-listsync's own part: Seerr requests (with request IDs) and watchlist adds.
- **Undo:**
  - Shows every step first and needs `UNDO` typed.
  - Reverses each change: deletes created collections and playlists, takes added titles out, puts removed ones
    back, removes Radarr/Sonarr adds (files kept; downloaded titles left alone), deletes Seerr requests, and takes
    titles off watchlists.
  - Skips what is no longer needed.
  - By default turns off the lists involved so the next run doesn't redo them.
  - Never deletes media files.
- **Diagnostics report:** Dashboard button and `app.py diag`. One text report with versions, connection tests,
  lists and their last results and warnings, sessions, recent runs, the change journal, Kometa's config and log tail
  and the last run log. Keys, tokens, PINs, token URL parameters and Plex RSS IDs are removed; cookies are never
  included.
- **HBO Max:**
  - Poster labels like "The Gilded Age. 1 of 20" and bare "Slide 4 of 9" are cleaned up.
  - My List is read from the "My List" section of My Stuff when it's there, otherwise from the whole page as before.
- Seerr requests now keep the request ID Seerr returns (for Undo).
- 12 new tests: a mock Plex/Radarr/Seerr and a fake Kometa runner cover snapshot → diff → undo round trips, Plan
  being read-only, Test limiting Kometa, and report redaction.

### Installer 1.2.0
- Main menu **P) Plan (dry run)**. Logs menu **7) Diagnostics report** and **8) Change journal**.
- `--plan`, `--journal`, `--diag [FILE]`. The report adds host, Docker, container and installer facts to the app's
  report, and is written root-only to `/var/log/plex-listsync/`.
- The Kometa runner passes `--run-collections` / `--run-libraries` for test runs.
- Self-test: 40 checks in a checkout, 42 in the standalone build.
- README: first-run steps now go Plan → Test → Undo if needed → Run now. There's a new *Plan & changes* section.

## installer v1.1.6 / app v1.1.5 — 2026-12-09 — full setup guide

### Docs
- **README.md rewritten as a full setup guide:**
  - Step-by-step first-time setup.
  - Where to get every key and token: Plex token (two ways), TMDb read token, Trakt API app and authorization,
    Overseerr/Jellyseerr/Seerr API key and user IDs, Radarr/Sonarr API key, root folder and quality profile,
    MDBList key, Plex watchlist RSS.
  - A table of every option on every web UI tab, with defaults, and every list source with its fields.
  - The installer menu, CLI and every settings key with its default.
- QUICKSTART.md points to the new README sections.

### Installer 1.1.6
- Carries the new docs. No code changes; app stays 1.1.5.

## installer v1.1.5 / app v1.1.5 — 2026-12-09 — first full-run fixes

### App 1.1.5
- **HBO Max labels:** poster labels carry hidden bidi characters plus "Row 1 of 4, Column 2 of 4", "Released in
  2021" and "Top Ten". These are now stripped, and the release year is used for matching.
- **Paramount+:** "Previous slide", "Next slide" and similar slider buttons are no longer read as titles.
- **Movies Anywhere and edition names:** edition tags are dropped before searching ("(Restored Version)",
  "(Unrated)", "(Special Edition)", "(Director's Cut)", "Extended Edition", ...). A year in the name is used
  ("Ghostbusters (2016) Extended Edition"). Studio and author prefixes are tried without ("Marvel Studios'",
  "Anne Rice's", "Genndy Tartakovsky's"). Both halves of "Title: Subtitle" are tried ("Half Bad: The Bastard Son
  & The Devil Himself").
- **Alternative titles:** when the closest TMDb result doesn't match by name, its alternative titles are checked
  (Harry Potter and the Sorcerer's Stone = Philosopher's Stone). Leading "The/A/An" is ignored ("Hudsucker
  Proxy").
- **Fixed:** in mixed lists, a film could be moved to the TV list because a series matched only part of its title
  ("Spider-Man: Homecoming" vs the "Spider-Man" series). The other type now has to match the full title and be
  more than twice as popular. A purchased-movie library (Movies Anywhere) is no longer treated as mixed.
- **Run log:**
  - Plex not configured: one clear line at the start, and the Kometa, Seerr and watchlist steps are skipped,
    instead of an error per list.
  - The Kometa step always says why it was skipped.
- **Copy** buttons on the live log, the Kometa log box and the Debug text (they also work over plain http on the
  LAN).

### Installer 1.1.5
- Version bump only (carries app 1.1.5).

## installer v1.1.4 / app v1.1.4 — 2026-12-09 — better TMDb matching

### App 1.1.4
- **TMDb matching is more forgiving.** Before searching, titles are cleaned: invisible characters (zero-width,
  direction marks), non-breaking spaces and curly quotes are removed or straightened. When a search finds no
  exact match, it retries:
  - without the year
  - with "&" written as "and"
  - without a subtitle after ":" or " - "
  Comparison also ignores accents and "&" vs "and".
- **Mixed pages (My List, history):** each title is checked as both a movie and a show. When both exist, the far
  more popular one on TMDb decides, so series no longer land in Movies collections as same-name films. The other
  type is reported as "skipped in this Movies/TV list" instead of "not found".
- **"Not found" now says why** for each title: TMDb returned nothing, or the closest result it did return.
- TMDb rate limiting is retried up to three times with back-off.
- "See previous titles" and similar slider buttons are no longer read as titles.

### Installer 1.1.4
- Version bump only (carries app 1.1.4).

## installer v1.1.3 / app v1.1.3 — 2026-12-08 — Netflix profiles and the 2025 row layout

### App 1.1.3
- **Fixed (regression of my design):** every read put the saved session snapshot back into the browser, which
  overwrote the live, newer session. On Netflix this dropped the chosen profile, so reads landed on "Who's
  watching?". The snapshot is now restored only when the browser has lost the session (after a restart with the
  in-memory profile) or on a cookies.txt import.
- **New:** a per-service **Profile** setting in Sessions. When a service asks who is watching, the reader picks
  that profile. With no profile set, the error lists the profiles shown. A profile with a PIN is never unlocked:
  the read stops and asks you to choose it yourself.
- **Fixed:** Netflix's 2025 "My Netflix" rows use posters without links or alt text. Within the My List row, the
  reader now also reads `aria-label`, `alt` and `title`, and skips control labels ("See more titles", "Previous",
  "Leaving Soon", ...).
- Debug lists the labels found in the section and shows a compact sample of its page code (long attribute values
  and icons removed).

### Installer 1.1.3
- Version bump only (carries app 1.1.3).

## installer v1.1.2 / app v1.1.2 — 2026-12-08 — Netflix My List, second fix

### App 1.1.2
- **Fixed:** Netflix My List reported "sections seen: none". Your Netflix page doesn't use the row markup v1.1.1
  looked for.
  - The reader now also finds a section **by its heading**: the largest block around a "My List" heading that
    holds no other section's heading.
  - Its "next" button is found by label (`aria-label` containing "next" or "more titles").
  - Titles are read from more sources: `/watch/` and `/title/` links, their `aria-label` and image `alt` text,
    and title-card and fallback text.
- When no section is found, the error gives the headings and title links on the page. Debug now reports, even when
  the read fails:
  - how the section was found
  - link and image counts
  - one sample title link and the start of the section (HTML)
  - the screenshot

### Installer 1.1.2
- Version bump only (carries app 1.1.2).

## installer v1.1.1 / app v1.1.1 — 2026-12-08 — Netflix My List fix

### App 1.1.1
- **Fixed:** Netflix My List found no titles. `/browse/my-list` now opens the "My Netflix" page (rows: My List,
  Watch It Again, Liked, ...), and the reader picked up the hover preview's "Play" button and stopped there.
  - The reader now reads **only the "My List" row**, pages through its slider until no new titles appear (Netflix
    sliders wrap around), and ignores hover previews.
  - It falls back to the old full-page gallery where Netflix still shows it.
- Adapters gained `scope`, `scope_text`, `scope_fallback` and `skip`. Every selector is now tried, and the first
  that yields real titles after cleanup wins, instead of the first that matched anything.
- When the section is missing, the error names the sections that were on the page (e.g. an empty My List).
- Debug now shows the sections seen, the selector used and the counts per selector.

### Installer 1.1.1
- Version bump only (carries app 1.1.1).

## installer v1.1.0 / app v1.1.0 — 2026-12-08 — streaming services

### App 1.1.0
- New **Streaming service** source for 15 services (Netflix, HBO Max, Paramount+, Tubi, Apple TV+, Peacock, Pluto
  TV, Hulu, Prime Video, Disney+, The Roku Channel, Fandango at Home, YouTube, Movies Anywhere, Shudder). List kinds:
  - **Catalog slices:** new arrivals, leaving soon, top rated, and a filtered slice (genre, years, rating). No
    full catalogs.
  - **Top 10 and trending.**
  - **Your account:** My List, history, purchased library.
- Each kind tries its methods in a fixed order: **public data**, then **your sessions**, then **Younify via
  Trakt**. Skipped methods are reported in the run log.
  - Public data: TMDb watch providers and discover, JustWatch (popular, trending, new titles, expiring), Netflix's
    official Top 10, FlixPatrol.
  - TMDb provider IDs and JustWatch codes are looked up per region, cached for a day, and can be overridden.
- Catalog kinds default to "collections only" (missing titles ignored); Seerr and Radarr/Sonarr remain options.
- New **Sessions** tab:
  - Opens the built-in browser through the app, saves each service's session (cookies encrypted with the app key)
    and restores it after a browser restart.
  - **Test** and **Debug** (address, raw and cleaned titles, screenshot).
  - **cookies.txt** upload.
  - Per-service ID overrides and a region setting.
  - JSON adapter overrides, to fix or add services without a release.
- Session adapters (experimental): Netflix My List and viewing history, HBO Max My Stuff, Paramount+ My List,
  Movies Anywhere library. They detect sign-in redirects ("sign in again"), scroll lazy-loaded grids, press "Show
  more", and drop UI labels and episode rows.
- The web UI login now covers every path except `/healthz`, including the noVNC proxy and its websocket.
- New dependencies: flask-sock, simple-websocket, websocket-client. Gunicorn threads raised to 16 for the browser
  websocket.
- 34 unit tests: streaming chain order, TMDb discover parameters, fallbacks, cookies.txt, title cleanup, adapter
  overrides, routes with the browser off.

### Installer 1.1.0
- Third container, **browser**: built locally from `browser/` (Debian bookworm-slim with Debian's chromium, Xvfb,
  x11vnc, noVNC/websockify, socat).
  - No published ports.
  - Non-root, read-only root, all capabilities dropped, `no-new-privileges`, memory limit, health check on DevTools.
- New keys:
  - `BROWSER_ENABLED` (yes)
  - `BROWSER_PROFILE` (memory: tmpfs; disk: `DATA_DIR/browser`)
  - `BROWSER_BASE_IMAGE`
  - `BROWSER_MEM_LIMIT` (1536m)
- The app gets `LS_BROWSER_CDP` and `LS_BROWSER_VNC_HOST` when the browser is on.
- Backups leave out the browser profile. Uninstall removes the browser image. Logs menu: 6) browser container.
  The wizard asks the browser questions.
- Self-test: 39 checks (browser service hardening, no ports, memory vs disk profile, browser off, browser build).

## installer v1.0.0 / app v1.0.0 — 2026-12-07 — first release

### Installer 1.0.0
- Self-contained, menu-driven installer on the standard pattern (docker-base-install.sh / switch-dashboard /
  gmail-filter-editor). The app source and the Kometa runner are embedded as a checksummed payload, and
  `--build-standalone` regenerates it from a checkout.
- Two containers in one compose project:
  - **app**: built locally; read-only root, all capabilities dropped, `no-new-privileges`, memory limit.
  - **kometa**: the official `kometateam/kometa` image, pinned to `v2.5.4` and overridable with `KOMETA_IMAGE`.
    Its entrypoint is replaced by `kometa/kometa-runner.sh` (mounted read-only), which runs Kometa once per request
    from the app and reports through a state file, a heartbeat (also its health check) and the last run's log.
- Both run as the `plexlistsync` system account (nologin, not in the docker group).
- The vault (`systemd-creds`/TPM or OpenSSL) holds the web UI password and a generated **app encryption key**.
  Both are injected at start and never written to the compose file.
- docker-dashboard integration: when it's installed, writes `/opt/stacks/custom/plex-listsync/app.conf`
  (`MANAGED='no'`, subdomain `lists`) and leaves the file alone once you edit it by hand. Removed on uninstall.
- New actions: `--sync` (one foreground run), `--kometa-log [N]`, `--dashboard`. The Logs menu covers the app, the
  last Kometa run and the runner.
- Backups (host-bound tar.gz or portable `.plsbak`) include the app key and skip Kometa's logs and any pending
  secrets file.
- Dry-run mode, typed confirmations, run logs (20 kept), lock file.
- Self-test: 34 checks (compose with both services, secrets never in compose, runner wiring, healthcheck escaping,
  pinned Kometa tag, dashboard entry).

### App 1.0.0
- Web UI (Dashboard, Lists, Profiles, Connections, Kometa & schedule) with basic auth.
- Sources plex-listsync resolves itself, all completed to TMDb IDs:
  - Plex watchlist RSS
  - Trakt list, chart, watchlist, recommendations (device-code authorization per profile, token refresh,
    paginated requests)
  - TMDb chart and list
  - Netflix official Top 10 (global or per country)
  - JustWatch popular/trending per service (unofficial API; retries without IDs if its schema changes)
  - FlixPatrol (experimental scrape)
  - fixed IDs
- Sources passed to Kometa: IMDb chart, list and award, Letterboxd, MDBList, the owner's Plex watchlist, custom
  builder YAML, and Kometa's built-in collections per library.
- Outputs per list: collection (order, Home / shared Home visibility, `plex-listsync` label), playlist shared with
  profiles or all users, Plex watchlist adds for the owner and Plex Home users, and missing titles to
  Radarr/Sonarr (through Kometa) or to Overseerr/Jellyseerr requests.
- Runs: resolve → write Kometa files → run Kometa → Seerr → watchlists. Each list and each step is isolated, and a
  failed list keeps its last good items. Runs use an in-process and on-disk lock, a history of 40 runs, and per-run
  caps for watchlist adds and Seerr requests.
- Scheduler: every N hours and/or at fixed times. A fixed time missed during a restart runs on start-up.
- Secrets (API keys, tokens, PINs) are encrypted at rest and masked in the browser. Kometa's `config.yml` uses
  `!env_var` references, with values handed over in a 0600 file that is deleted as soon as Kometa starts.
- List export/import (JSON, no secrets), preview of any list with "in library / missing" marks, connection tests.
- 24 unit tests, all offline.# Changelog

All notable changes, newest first. Two components are versioned separately:

- **installer**: `SCRIPT_VERSION` in `plex-listsync-installer.sh`
- **app**: `__version__` in `app/app.py`, which is also the image tag

Versions follow `MAJOR.MINOR.PATCH`.

## installer v1.8.10 / app v1.8.10 — 2026-12-12 — Shudder stays signed in

### App 1.8.10
- **Fix: Shudder asked to sign in again on every run.** watch.shudder.com keeps the sign-in in the page's
  localStorage, which Save session didn't copy (only cookies). Readers can now name origins whose localStorage is
  saved with the session (`storage`), encrypted like the cookies; before a read, keys the browser has lost are put
  back (a live sign-in is never overwritten). Shudder uses it.
- Sessions status shows how many storage entries were saved.
- 1 new test (118 in all).

## installer v1.8.9 / app v1.8.9 — 2026-12-12 — Shudder films

### App 1.8.9
- **Fix: Shudder read the shows but not Red Snow.** The film's tile doesn't link to any of the addresses the
  reader looked for. Shudder's My List page now reads every title tile on the page (the menus at the top are left
  out), and tells shows from films by the label: "Tales from the Crypt, 7 Seasons" is a show, a tile without a
  season count is a film. Season counts and running times are removed from the titles.
- **Debug** now lists the tiles' link addresses ("Tile link addresses") and samples a real title tile instead of a
  menu link, so a reader that skips titles shows why.
- Checked in Chrome against a page like yours (Tales from the Crypt and The Last Drive-In as shows, Red Snow as a
  film, Home/Movies/Series menu links ignored). 117 tests pass.

## installer v1.8.8 / app v1.8.8 — 2026-12-12 — Pluto TV watch list read

### App 1.8.8
- **Fix: Pluto TV found the "Watch List" row but read 0 titles.** Its tiles link to /us/shows/... and
  /us/movies/... (your Debug), not /on-demand/...; those addresses are now read, and give movie or show. The
  row's "Next slide" button is clicked while it's enabled, for longer watch lists.
- Checked in Chrome against a page built from your report: Star Trek: The Next Generation and The 100 (shows),
  Django Unchained and The Hangover (movies); the "Most Popular Movies" row is left out. 117 tests pass.

## installer v1.8.7 / app v1.8.7 — 2026-12-12 — Pluto, Shudder and Prime Video fixes

### App 1.8.7
- **Pluto TV:** the home-page row is headed "Watch List" (two words); that heading is now recognised. Title links
  under /on-demand/ are read.
- **Shudder:** the "Remove from Watchlist" button was read as a title. Watchlist buttons ("Add to / Remove from
  Watch List / Watchlist / My List") are now ignored everywhere.
- **Prime Video:** each tile is one season ("The Power Season 1", "Butterfly - Season 1", "Being Human (U.K.)
  Season 1") or carries a tag ("[OV]"), so 17 titles weren't found. Season/volume numbers, [OV]/[UHD]-style tags
  and "(U.K.)"/"(U.S.)" are removed, leaving the show's name.
- 2 new tests (117 in all).

## installer v1.8.6 / app v1.8.6 — 2026-12-12 — Shudder and Pluto TV addresses

### App 1.8.6
- **Shudder:** My List is read from watch.shudder.com/mylist (your note). Movie/show from the link address
  (/movie/, /series/, /show/, /season/).
- **Pluto TV:** the watchlist is read from the "Watchlist" row of pluto.tv/us/home (your note), found by its
  heading ("Watchlist", "My Watchlist" or "My List"), instead of clicking through On Demand.
- 1 new test (115 in all).

## installer v1.8.5 / app v1.8.5 — 2026-12-12 — Whole-title matches, Disney+ labels

### App 1.8.5
- **Fix: The Three Musketeers, Part 1: D'Artagnan still matched the 1911 film.** The 1.8.4 check only switched to
  a title TMDb lists on the service, and TMDb doesn't list either film on Hulu. Now, for titles read from a
  service, when the usual match's name covers only part of the title ("The Three Musketeers") and another TMDb
  title's name matches the whole of it, that one is used, even when TMDb doesn't say where it streams.
- **Fix: Disney+ watchlist titles not found.** The tile labels read "The Muppet Show Disney+ Original Select for
  details on this title." (your Debug); the "Select for details" text and brand tags (Disney+ Original, National
  Geographic, Hulu, Marvel, Pixar, Star Wars, FX, ...) are removed.
- 3 new tests (114 in all).

## installer v1.8.4 / app v1.8.4 — 2026-12-11 — Hulu and Disney+ fixes

### App 1.8.4
- **Disney+:** the watchlist is read from disneyplus.com/browse/watchlist (your report).
- **Hulu: "Cover art for ..." titles.** Poster text like "Cover art for Treadstone" now loses the prefix
  ("Cover art for", "Poster for", "Key art for", ...), so those 12 titles match.
- **Fix: The Three Musketeers, Part 1: D'Artagnan matched the 1911 film.** The "is it on the service" check also
  considers near-identical TMDb names (same words, give or take "Part 1"), used only when no exact name is on the
  service. It now finds *The Three Musketeers: D'Artagnan* (2023).
- **Fix: Full lists said titles on your Hulu watchlist weren't streaming on Hulu.** A title read from a service's
  own list (My List, library, its Top 10 / new / trending / leaving) is now always shown as on that service,
  whatever TMDb's "where to watch" says (TMDb often files Hulu titles under Disney+). Curated mode's "available
  to me now" counts them the same way.
- 4 new tests (111 in all).

## installer v1.8.3 / app v1.8.3 — 2026-12-11 — Apple TV titles

### App 1.8.3
- **Fix: Apple TV matched 1 of 30 titles.** The row is now read whole (30 titles over 10 pages), but each tile's
  text carried Apple's progress and badges ("Severance, Half Loop, S1, E2, 19 min left S1, E2 · 19m",
  "12 12 12 In Watchlist", "Swan Song, 1 hr 52 min left 1h 52m"), so TMDb found nothing. The episode title,
  season/episode, time left and badges are now removed, leaving the show or film title.
- Readers can list label patterns to remove (`strip`, regular expressions), applied to titles and to the
  movie/show hints.
- 1 new test (108 in all).

## installer v1.8.2 / app v1.8.2 — 2026-12-11 — Apple TV row, second try

### App 1.8.2
- **Fix: Apple TV read 0 titles.** The row's CSS match (`[class*=shelf]`) caught only the row's header, not its
  tiles (Debug 2026-12-11). The row is now found by its heading alone: the largest block around "Continue
  Watching on Apple TV" that holds no other row's heading. Paging uses the row's arrow button.
- A show you've started links to its episode (`/episode/`), which now counts as a show, not skipped.
- Generic readers read each title link once, taking its label, else its poster's text, else its title, else its
  text (`@best`), so a row whose tiles are labelled in different ways is read whole.
- 1 new test (107 in all); checked in Chrome against a page built from your report's HTML.

## installer v1.8.1 / app v1.8.1 — 2026-12-11 — Apple TV watchlist row

### App 1.8.1
- **Fix: Apple TV found no "Up Next" row.** Apple renamed it: the web page's first row, "Continue Watching on
  Apple TV", holds what you add with + (shown "In Watchlist") together with what you've started. The reader now
  looks for "Continue Watching" (or "Up Next" on older pages) and pages through the row with its > button. The
  web page shows only Apple TV titles, not other channels or store purchases.
- Row headings: a row's own "Previous Page" / "Next Page" controls no longer count as another row's heading.
- `scope_text` can be a list of headings.
- Generic readers (1.8.0 services) now use whichever reading of the title links finds the most titles, not the
  first that finds any (Apple labels only some tiles).
- Movie/show from link addresses is read from the whole page when the list is found by its heading.
- 1 new test (106 in all); checked in Chrome against a page built like your report.

## installer v1.8.0 / app v1.8.0 — 2026-12-11 — More streaming services

### App 1.8.0
- **New session readers (first versions)** for the services you chose:
  - My List / watchlist: **Prime Video**, **Disney+**, **Hulu**, **Peacock**, **Apple TV+** (the Up Next row),
    **Tubi** (Account > History & My List), **Pluto TV**, **The Roku Channel** (Save List), **Shudder**.
  - Purchases / library: **Prime Video** (Purchases & Rentals), **Fandango at Home**, **YouTube** (Your movies &
    TV).
  - Built from each service's help pages and the form of its title links; **not yet checked against your
    signed-in pages**. Each needs one Sessions > Debug to confirm or tune.
- Readers can click through to a list behind a tab or menu (`nav`); where the click is needed (`nav_required`:
  Prime purchases, Pluto, Roku, Fandango) and the tab isn't found, the read stops with a message rather than
  reading the wrong page.
- Movie or show from the title link's address where the service puts it there (Hulu, Disney+, Peacock, Apple TV+,
  Tubi, Pluto, Shudder, Fandango) (`link_types`); used like Netflix's and HBO Max's labels.
- Tabbed pages: tiles of hidden tabs are skipped (`visible_only`), so a watchlist read doesn't pick up purchases.
- 2 new tests (105 in all); the generic reader, tab clicks and hidden-tab skipping were run in Chrome against a
  test page.

## installer v1.7.5 / app v1.7.5 — 2026-12-11 — HBO Max My List reader

### App 1.7.5
- **Fix: HBO Max My List mixed in "Recommended For You".** The My List heading wasn't found, so the whole My Stuff
  page was read: your My List grid plus the 20-title recommendation rail under it. Now only the My List tab panel
  is read (from your Debug report of 2026-12-11), scrolling it to the end so lazily loaded rows are included. If
  the panel isn't there (HBO changes the page), the read fails and the last good list is kept, instead of
  falling back to the whole page.
- **HBO Max says movie or show**, from each tile's link (/movie/... or /show/...), and gives the movie's year;
  both are used for matching, like Netflix's labels.
- Labels also drop "S3 Coming Soon", "Series Finale", "Season Finale" and premiere badges.
- 1 new test (103 in all); the reader was run in Chrome against a page built like your Debug sample.

## installer v1.7.4 / app v1.7.4 — 2026-12-11 — Match the version that is on the service

### App 1.7.4
- **Fix: Netflix titles matched to the wrong film or series** (same name, other year or type). A title read from a
  service's own page is on that service, so when the usual match isn't streaming there (TMDb "where to watch",
  your region), every TMDb title of exactly that name, film or series and any year, is checked and the one on
  the service is used. Each correction is listed in the run log. Applies to Netflix, HBO Max, Paramount+ and the
  other session readers; titles that came with IDs (Younify/Trakt) aren't checked. Cached for a day.
- **Netflix movie release years** are read from the page data when present and used for matching. Series years
  aren't used (Netflix often shows the latest season's year).
- **Plex Lists:** a title replaced by a corrected match is taken off without going to "- Removed"; Plan shows it.
- **Debug** now lists the titles every selector found, not only the one used, and the number of movie release
  years read. This is to fix the HBO Max / Paramount+ reader, which takes the few labelled tiles when the posters'
  text has many more titles; the switch is built (adapter option `prefer_most`) but held until a Debug report shows
  whether those posters are only My List.
- 4 new tests (102 in all).

## installer v1.7.3 / app v1.7.3 — 2026-12-11 — Sync only the Plex Lists

### App 1.7.3
- **New: Sync Plex Lists** (Dashboard) and **Sync Plex Lists now** (Plex Lists tab): a run that only updates the
  Plex Lists and their "- Removed" lists, from the titles saved by the last read. No streaming service is opened,
  and Kometa, watchlists, Seerr and Radarr/Sonarr are skipped. **Read the services again first** reads My List
  before syncing. Journaled like any run (Undo works); the run history shows it as "plexlists".
- Command line: `python3 /app/app.py plexlists [--reread]`; route `POST /api/run/plex-lists`.
- 2 new tests (98 in all).

### Installer 1.7.3
- `--sync-plex-lists [--reread]` and menu **L) Sync Plex Lists**.

## installer v1.7.2 / app v1.7.2 — 2026-12-11 — Plex List stopped at 20 titles (rate limit)

### App 1.7.2
- **Fix: a Plex List stopped after 20 titles.** Plex's Lists service answered "Rate limit exceeded!" (HTTP 500)
  after 20 adds in about 3 seconds, and the run gave up on the list. Changes are now paced (about one a second).
  When Plex still refuses, plex-listsync waits (20 s, 45 s, 90 s, 180 s), halves its pace and retries; the slower
  pace is remembered. If Plex keeps refusing, the list stops cleanly with a warning and the next run continues where
  it stopped (titles already added are not added again).
- **Fix:** changes made before an error or the rate limit are now always written to the change journal, so Undo
  covers them. (In 1.7.1 the 20 titles added before the error were not journaled.)
- Undo of Plex List changes is paced the same way.
- 2 new tests (96 in all).

## installer v1.7.1 / app v1.7.1 — 2026-12-10 — "To remove on Netflix", Plex List run log

### App 1.7.1
- **New: To remove on the service** (top of the Plex Lists tab). Titles still on a streaming My List that you marked
  (**Full lists → Mark: remove on the service / Unmark**) or watched in Plex, with a link to the title on Netflix's
  search, **Copy titles** and **Done: hide ticked**. A title leaves by itself once My List is read without it.
  plex-listsync never changes the streaming account: Netflix's Terms of Use forbid automated access, so removing
  stays manual (your choice). Full lists shows a "to remove" chip on marked titles.
- **Run log for Plex Lists:** the step now always says what it did or why it was skipped (no list has Plex List
  on, lists switched off, Plex not configured), which lists it keeps and how it signs in. A failure reading the
  library or reaching Plex's Lists service is reported as a step error instead of aborting the whole run.
- **Fix:** a run no longer wipes picks or "to remove" marks made in the web UI while it was running.
- Routes `/api/service-removals`, `/mark`, `/done`; module `svcremove.py`. 2 new tests (94 in all); the new section
  was checked in Chrome.

## installer v1.7.0 / app v1.7.0 — 2026-12-10 — Plex List output (curated watchlist step 4)

### App 1.7.0
- **New output: Plex List** (Lists → Edit → Outputs). Keeps a Plex List on your Plex account in step with the
  source, signed in with the Plex token (your server can't make Lists; they live on plex.tv).
  - **Layout:** one list per source with Movies and TV together in the service's order (default), or one per
    plex-listsync list.
  - **Visibility** per list, Private by default; **name** per list (default: the source's name). Changes apply to
    both lists on the next run.
  - **"&lt;name&gt; - Removed":** a title that leaves the source or is watched in Plex (shows: every episode on the
    server) moves there; it moves back if it returns unwatched. Why and when are kept by plex-listsync.
  - Order follows the source when Plex shows the whole list; titles you add by hand stay, at the end.
  - **Short-read guard:** if more than a quarter of the list (and more than 10 titles) vanish at once, nothing is
    moved that run and the run is marked with a warning.
  - Only lists plex-listsync created are changed; a list deleted on watch.plex.tv is made again.
  - Plex matches are remembered; a title Plex can't find is searched again after a week.
- **New tab: Plex Lists**: links to both lists, counts, order status, unmatched titles, every Removed title with why
  and since when, and the move history.
- **Plan** shows lists to create, adds, moves to Removed (with the reason) and moves back. **Undo** reverses a run's
  adds and removals, deletes lists that run created, and restores the record.
- **Connections → Plex → Plex Lists sign in with:** the Plex token (default) or the built-in browser.
- Diagnostics: a Plex Lists section, including a redacted sample of a list's page (to add paging if Plex splits long
  lists).
- New run step 6 (Plex Lists); journal change kind `plexlist_changes`; route `/api/plex-lists`; module
  `listout.py`.
- 10 new tests (92 in all) against a stand-in for Plex's Lists service: the whole add / leave / watched / return
  cycle, Undo, rename, visibility, re-creating a deleted list, hand edits, partial pages, Plan, the short-read guard,
  and a full run. The new tab and list editor were checked in Chrome.

## installer v1.6.1 / app v1.6.1 — 2026-12-10 — Plex Lists access check

### App 1.6.1
- Your capture is decoded: watch.plex.tv creates and edits Plex Lists through its own relay to Plex's
  `luma.plex.tv` service. All calls (create, add, remove, reorder, rename, privacy, delete) are written up in
  ROADMAP.md (Plex Lists, item 1).
- **New: Connections → Plex → Check Plex Lists access.** Creates a private `pls-check-…` list, reads its id, adds
  and removes one title, and deletes it. Done twice: with the Plex token, and through the signed-in built-in
  browser. The result decides how step 4 (Plex List output) signs in. Nothing is left behind, even when a step
  fails.
- New module `plexlists.py` (the Lists calls step 4 will use) and route `/api/plexlists/probe`.
- 2 new tests (82 in all). The check was also run in real Chrome against a stand-in for Plex: browser way, token
  way, a refused token, clean-up, and no token or email in the report.

## installer v1.6.0 / app v1.6.0 — 2026-12-10 — network recorder

### App 1.6.0
- **New Network recorder** (Sessions tab, curated watchlist step 3): records the requests a site's own web page
  makes in the built-in browser, to work out undocumented APIs. First use: how watch.plex.tv creates and edits
  Plex Lists.
  - Covers every tab, including tabs opened after Start, and only the hosts entered (default `plex.tv`, subdomains
    included).
  - Keeps the method, URL, request body, status and API replies (JSON/XML). Page and script bodies are noted but not
    kept.
  - Removed before anything is kept: tokens and keys (in URLs, headers and JSON keys such as `authToken`), cookies,
    Authorization and other sign-in headers, PINs, and email addresses. Every value removed is also scrubbed from
    anywhere else in the capture.
  - Held in memory only, up to 2,000 requests. **Download capture** gives one JSON file.
- New routes: `/api/browser/record` (status), `/start`, `/stop`, `/capture`.
- 2 new tests (80 in all) for redaction and scrubbing.
- Checked in real Chrome against a page making Plex-like calls, through the web UI: Start, live request list, Stop,
  Download. No token or email in the file, the other host ignored, a tab opened after Start recorded.
  - That check caught a token embedded in a page's HTML, which led to keeping API replies only and scrubbing every
    copy of a removed value.

### Installer 1.6.0
- Carries app 1.6.0.

## installer v1.5.0 / app v1.5.0 — 2026-12-10 — curated watchlist mode

### App 1.5.0
- **New Watchlist mode in the list editor: "curated: keep it short"** (curated watchlist, step 2). On every run,
  per person, the watchlist keeps:
  - the person's **picks** from Full lists;
  - the **newest N** titles of the source (first in the service's order), by default only ones available to them
    now (in the Plex library or on My services);
  - anything they **added themselves**, which is never touched.
- **What else happens on each run:**
  - Titles this source put on the watchlist that aren't in that set are **taken off**, including titles that left
    the source. A backup of the watchlist is saved first, each removal is recorded in Plan & changes and can be
    undone, and the titles stay in Full lists.
  - A newest-N title the person took off by hand counts as dismissed: it isn't added back, and the next one moves
    up.
  - A source's Movies and TV lists are handled together: N counts across both, in the service's order.
- **Plan** shows, per person and source, what's kept (picks marked), what's added and what's taken off, with titles.
- **Safety for old data:** lists last read before 1.4.0 don't know the service's order. Curated mode waits for the
  next read, and Plan says so.
- New list settings: `watchlist_mode` (`all` | `curated`), `watchlist_newest` (0-500, default 10),
  `watchlist_available` (default on).
- 2 new tests (78 in all): the rules (picks, newest available, dismissed, hand-added untouched, left the source),
  and the run step end to end against the mock watchlist service. Checked in Chrome: editor fields, saving, and
  Plan's output.

### Installer 1.5.0
- Carries app 1.5.0.

## installer v1.4.1 / app v1.4.1 — 2026-12-10 — hover cards for titles

### App 1.4.1
- **Hover a title** on Full lists or Watchlists for a card with the poster, year, type, TMDb rating and votes,
  genres, runtime or seasons (and whether a show has ended), the summary, and where it streams (your services
  first).
  - Details come from TMDb via a new `/api/title/<movie|show>/<tmdb id>`, cached for a week.
  - The card shows after a short pause, so moving down the list doesn't look up every title.
  - Posters load from `image.tmdb.org` in your browser.
- 1 new test (76 in all). Checked in Chrome: the card shows by the pointer and goes when the pointer leaves.

### Installer 1.4.1
- Carries app 1.4.1.

## installer v1.4.0 / app v1.4.0 — 2026-12-10 — Full lists page

### App 1.4.0
- **New Full lists tab** (curated watchlist, step 1): a source's whole list, so the Plex watchlist only needs to hold
  what you want next.
  - A streaming My List's Movies and TV halves are merged again, in the service's own order. Each title now records
    its place on the service's page when it's read.
  - **My services:** pick the services you subscribe to. "Streaming on" comes from TMDb's where-to-watch data for
    your region (subscription, free or with ads), cached for a day.
  - Columns: order, title, type, in library, streaming on, on the watchlist, picked.
  - Filters include **available to me now** (in your library or on one of your services).
  - **Add to watchlist:** adds the ticked titles and remembers them as picks (for step 2's curated mode).
  - **Take off watchlist:** forgets the picks and removes the titles from the watchlist (backed up, undoable). They
    stay in the full list.
- New setting `streaming.my_services`.
- 4 new tests (75 in all): merging in service order, availability and watchlist matching, picks, and the add-picks
  job. Checked in Chrome: load, filter, add to watchlist, take off.

### Installer 1.4.0
- Carries app 1.4.0.

## installer v1.3.0 / app v1.3.0 — 2026-12-10 — Watchlists page

### App 1.3.0
- **New Watchlists tab** (roadmap: Watchlists item 5).
  - **Read:** pick a person (you or a Plex Home user) and load their whole Plex watchlist, paged. Each title shows
    Movie/TV, date added, **in your library**, **watched** and **added by**.
    - "In library" and "watched" are matched to your server by Plex's own ID (`plex://...`), from one library read.
    - "Added by" names the plex-listsync list that added the title, or "by hand".
  - **Filters**, combinable: type; in library; watched; added by plex-listsync (any list or one) or by hand; added
    more than N days ago; release years; title text.
  - **Paste a list** of titles or IDs to select them. It reports what matched, what's ambiguous and what's missing.
  - **Remove selected:**
    - The whole watchlist is backed up first, automatically.
    - More than 25 titles needs `REMOVE` typed.
    - Runs in the background with the live log.
    - Recorded in Plan & changes and undoable there.
    - Lists don't add removed titles back.
  - **Backups:** Back up now, the last 20 kept per person, View, Download (JSON). **Restore selected** or **Restore
    all missing** (more than 25 needs `RESTORE` typed), also recorded and undoable.
- **plex-listsync remembers which list added each watchlist title,** for "Added by". Adds made before 1.3.0 are
  taken from the change journal.
- **Change journal:** a new "titles removed from a watchlist" change. Its Undo puts the titles back.
- 5 new tests against a mock of Plex's watchlist service: paging, library/watched matching, paste matching,
  remove → backup → journal → undo, and restore. Checked in Chrome: load, filter, select, remove, view backup,
  restore.

### Installer 1.3.0
- Carries app 1.3.0. Watchlist backups live in the data folder and are included in `--backup`.

## installer v1.2.9 / app v1.2.9 — 2026-12-10 — Kometa builds the collections

### App 1.2.9
- **Every collection failed with "collection_order: custom can only be used with a single builder per
  collection".** Lists were written as `tmdb_movie: [id, id, ...]`, which Kometa splits into one builder per ID.
  Custom order, which keeps a list's order, allows only one builder.
  - Each list is now one Kometa `text` builder with `tmdb:<id>` entries, in list order.
  - `text` is one builder and is allowed with custom order. In a movie library the entries are read as movies, in
    a TV library as shows.
  - Checked with Kometa 2.5.4's own collection validation: the old definition gives your exact error, the new one
    passes as one `text` builder with custom order.
- **Kometa errors fail the run:** errors in Kometa's Error Summary, such as a collection that couldn't be built,
  now mark the Kometa step and the run as failed. Before, only critical errors did, so this run showed "OK".
- **New `dev/kometa-compat/run.sh [tag]`:** downloads a Kometa release and checks the generated config.yml (secrets)
  and collections with that release's own code. 3 checks pass on v2.5.4.

### Installer 1.2.9
- Carries app 1.2.9.

## installer v1.2.8 / app v1.2.8 — 2026-12-10 — Kometa gets the real keys

### App 1.2.8
- **Kometa always said "TMDb Error: Invalid API key", whatever key was pasted.** plex-listsync wrote its secrets
  into config.yml as `!env_var NAME`. Kometa 2.5.4 doesn't know that tag (it's Recyclarr's), so it loaded the
  variable's name (`LS_TMDB_APIKEY`) as the key. The Plex token, Radarr/Sonarr keys and MDBList key were affected
  the same way.
  - config.yml now uses Kometa's own syntax: `<<LS_TMDB_APIKEY>>`, filled in from the environment variable
    `KOMETA_LS_TMDB_APIKEY` that the runner sets only for the run.
  - Checked with Kometa 2.5.4's own config loader on the generated config.yml. 1.2.7's config gave Kometa the tag
    `!env_var 'LS_TMDB_APIKEY'` as the TMDb key. 1.2.8's gives it the real TMDb key and Plex token.
- README 4.1: removed the advice to take the Plex token from `Preferences.xml`, which Kometa's documentation warns
  against. The second method now reads `myPlexAccessToken` from app.plex.tv's local storage.
- Compiled `__pycache__` files are no longer tracked in the source repository; packages never included them.

### Installer 1.2.8
- Carries app 1.2.8.

## installer v1.2.7 / app v1.2.7 — 2026-12-10 — long page reads no longer time out

### App 1.2.7
- **"Error: Connection timed out" after about 60 seconds of reading.** The connection to the built-in browser
  gave up after 60 seconds without a message, whatever the read's own time limit was. Reading a long My List (about
  90 pages) takes longer than that.
  - Each browser call now waits for its own deadline: 9 minutes for a run, 4 for Debug.
  - Reproduced in Chrome through plex-listsync's own browser connection on the 450-title mock: 1.2.6 failed after
    60s with "Connection timed out"; 1.2.7 read all 450 in 94s.

### Installer 1.2.7
- Carries app 1.2.7.

## installer v1.2.6 / app v1.2.6 — 2026-12-10 — Netflix My List: page past "My Next Guest"

### App 1.2.6
- **Netflix My List stopped at about 229 of ~450 titles.** The reader found the row's next arrow with any label
  containing "next". The poster *My Next Guest Needs No Introduction With David Letterman* matched first, so the
  reader opened that show's details window. The window covered the row, further clicks did nothing, and the reader
  reported the end of the list.
  - Paging now clicks only real buttons (Netflix's `carousel-hawkins-right-button` / "See more titles"), never a
    title card.
  - A details window opened by mistake is closed, and paging carries on.
  - The stop message no longer claims the end of the list. It now reads "4 pages in a row added no new titles".
  - Netflix titles are read from the cards first (`a[data-uia='standard-card']`).
  - Reproduced in Chrome on a mock of the new My List row with that poster in it: 1.2.5 stopped at 236 titles,
    1.2.6 reads all 450.

### Installer 1.2.6
- Carries app 1.2.6.

## installer v1.2.5 / app v1.2.5 — 2026-12-10 — full Netflix My List, Plan & changes tab shows

### App 1.2.5
- **Netflix My List was cut short at about 210 titles.** Paging through the My List row with its next arrow
  counted against a 40-round safety cap, at about 5 titles per page.
  - Paging now continues until the row wraps back to titles already read. Limits: 600 pages and 9 minutes
    (4 for Debug).
  - Tested in Chrome on a 450-title mock row: all 450 read in 78 pages, about 1.5 minutes.
- **Why reading stopped** is now reported in the run log, Preview and Debug ("Paging: 78 pages; stopped because
  the row wrapped around ..."). Stopping at a limit gives a warning that the list may be incomplete, so a partial
  list no longer looks complete.
- **The Plan & changes tab was blank:** its section sat outside the page's main area (since 1.2.0). Checked in
  Chrome: the plan, the change journal and the Undo dialog all show.
- Copy in the Diagnostics dialog was checked in Chrome: the button changes to "Copied".

### Installer 1.2.5
- Carries app 1.2.5.

## installer v1.2.4 / app v1.2.4 — 2026-12-10 — movie/show matching, Kometa key check, Copy button

### App 1.2.4
- **Movies matched as TV shows (and the reverse) on My List / history pages:**
  - **Netflix's own labels:** whether a title is a movie or a show is read from Netflix's page data when it's
    there, and decides without guessing. Sessions → Debug shows how many titles were labelled.
  - **Fairer comparison when there's no label:** an exact title match now beats a partial or alternative-title
    match in either direction. Before, a partial match in the list's own type was enough.
    - This fixes *The Croods*, *Ultraman: Rising*, *Rurouni Kenshin: The Beginning* and *Dungeons & Dragons: Honor
      Among Thieves* (matched as the 1983 cartoon).
  - When both types match exactly, the one with more than twice the TMDb votes wins (*The Equalizer*, *Kate*).
- **Kometa key check:** before starting Kometa, the run asks TMDb whether the exact key Kometa will get works.
  - If not, Kometa isn't started, and the run says why, with the last 4 characters of the key.
  - Before, Kometa started and stopped at once with "Invalid API key".
- **Copy buttons** work in dialogs (Diagnostics, Kometa files). On plain http the old fallback copied nothing in a
  dialog. The button now says "Copied"; if copying fails, the text is selected for Ctrl+C.
- 7 new tests (66 in all).

### Installer 1.2.4
- Carries app 1.2.4.

## installer v1.2.3 / app v1.2.3 — 2026-12-09 — first real Kometa run fixes

### App 1.2.3
- **Kometa and the TMDb key:** Kometa accepts only TMDb's v3 API Key, so a pasted Read Access Token made it stop
  at startup with "Invalid API key". plex-listsync now gives Kometa the v3 key carried inside the token.
  - The TMDb Test says which kind of key was pasted and checks that Kometa's key works.
  - The derived key is masked in "View generated files" and in Diagnostics.
- **Kometa errors fail the run:** Kometa exits with code 0 even when a critical error stops it. plex-listsync now
  reads the Critical and Error summaries at the end of Kometa's log.
  - A critical error marks the Kometa step and the run as failed, with a hint (TMDb key, Plex sign-in, Plex
    unreachable).
  - Error-summary lines are shown in the run log.
- **The run log lists titles:**
  - Before Kometa runs: for each collection and playlist, how many of the list's titles you own, then every title
    that goes in.
  - After Kometa: the titles added and removed in each changed collection and playlist.
  - Each watchlist add, with the person it went to.
- **Per-run limits:** "Watchlist adds per run" is one total for the whole run; before, it counted per list and per
  person. `0` now means no limit for both watchlist adds and Seerr requests; before, `0` stopped all adds. Plan
  uses the same rules.
- **HBO Max:** a trailing "New" badge is cleaned off titles ("I Want Your Sex. New").
- 7 new tests (59 in all), including a Kometa log with a critical TMDb error.

### Installer 1.2.3
- Carries app 1.2.3.

## installer v1.2.2 / app v1.2.2 — 2026-12-09 — Plex over https by default

### App 1.2.2
- **Plex over https by default:** `192.168.0.10` becomes `https://192.168.0.10:32400`.
- **New "Check Plex's certificate" option** (Connections → Plex), off by default. Plex's certificate is issued
  for `*.plex.direct`, so it can't match an IP address; the connection is encrypted either way.
  - Kometa gets the same choice through its Plex-only `verify_ssl`.
  - The general Verify TLS setting now covers Radarr, Sonarr and other sites only.
- **Upgrade:** settings saved by an older version have an `http://` Plex URL switched to `https://` once. If Plex's
  Secure connections is Disabled, the connection test says to put `http://` back.
- The connection test also recognises a Plex that answers only over plain http (Secure connections Disabled).
- README: Collections and playlists explained in Plex terms (5.2); https and the certificate explained (4.1).
- 2 new tests (54 in all).

### Installer 1.2.2
- Carries app 1.2.2.

## installer v1.2.1 / app v1.2.1 — 2026-12-09 — Plex URL default port, clearer connection errors

### App 1.2.1
- **Plex URL:** `http://` and Plex's default port 32400 are added when left out, both in the web UI field and when
  settings are saved. So `192.168.0.10` becomes `http://192.168.0.10:32400`. Kometa's config uses the same address.
- **Plex connection errors explained:** when Plex can't be reached, the test probes the host and says what to change:
  - Plex answers only over https: Secure connections is Required, which is what makes plain http fail with
    "Connection reset by peer".
  - Plex's certificate doesn't match the IP: turn off Verify TLS.
  - Plex answers on port 32400 instead of the port given.
  - `localhost` points at the container itself.
  - Something answers on that port, but it isn't Plex.
  - Nothing answers at all.
- 4 new tests (52 in all).

### Installer 1.2.1
- Carries app 1.2.1. README 4.1 explains the default port and Secure connections.

## installer v1.2.0 / app v1.2.0 — 2026-12-09 — Plan, Test one list, change journal + Undo, Diagnostics

### App 1.2.0
- **Plan (dry run):** Dashboard, Lists (per list) and `--plan`.
  - Reads the lists and compares them with Plex, Radarr/Sonarr and the run memory.
  - Shows per list: collections to create, titles to add or remove, playlists, Radarr/Sonarr adds, Seerr requests
    and watchlist adds, each with its titles.
  - Warns when a collection of yours already has a list's name.
  - Changes nothing, not even the saved list results.
- **Test one list:** Lists → Test.
  - Runs one saved list, even when it's switched off.
  - Kometa runs with `--run-collections` / `--run-libraries`, so it builds only that list's collection (and
    Radarr/Sonarr adds). Its Seerr and watchlist outputs run too.
  - The names reach Kometa as single quoted arguments, from their own files.
- **Change journal:** new tab *Plan & changes* and `--journal`. Every run records what it changed:
  - Kometa's part: Plex collections (both libraries, built-ins included) and the owner's playlists are read before
    and after Kometa runs. Radarr/Sonarr titles that appear with your tag are recorded too.
  - plex-listsync's own part: Seerr requests (with request IDs) and watchlist adds.
- **Undo:**
  - Shows every step first and needs `UNDO` typed.
  - Reverses each change: deletes created collections and playlists, takes added titles out, puts removed ones
    back, removes Radarr/Sonarr adds (files kept; downloaded titles left alone), deletes Seerr requests, and takes
    titles off watchlists.
  - Skips what is no longer needed.
  - By default turns off the lists involved so the next run doesn't redo them.
  - Never deletes media files.
- **Diagnostics report:** Dashboard button and `app.py diag`. One text report with versions, connection tests,
  lists and their last results and warnings, sessions, recent runs, the change journal, Kometa's config and log tail
  and the last run log. Keys, tokens, PINs, token URL parameters and Plex RSS IDs are removed; cookies are never
  included.
- **HBO Max:**
  - Poster labels like "The Gilded Age. 1 of 20" and bare "Slide 4 of 9" are cleaned up.
  - My List is read from the "My List" section of My Stuff when it's there, otherwise from the whole page as before.
- Seerr requests now keep the request ID Seerr returns (for Undo).
- 12 new tests: a mock Plex/Radarr/Seerr and a fake Kometa runner cover snapshot → diff → undo round trips, Plan
  being read-only, Test limiting Kometa, and report redaction.

### Installer 1.2.0
- Main menu **P) Plan (dry run)**. Logs menu **7) Diagnostics report** and **8) Change journal**.
- `--plan`, `--journal`, `--diag [FILE]`. The report adds host, Docker, container and installer facts to the app's
  report, and is written root-only to `/var/log/plex-listsync/`.
- The Kometa runner passes `--run-collections` / `--run-libraries` for test runs.
- Self-test: 40 checks in a checkout, 42 in the standalone build.
- README: first-run steps now go Plan → Test → Undo if needed → Run now. There's a new *Plan & changes* section.

## installer v1.1.6 / app v1.1.5 — 2026-12-09 — full setup guide

### Docs
- **README.md rewritten as a full setup guide:**
  - Step-by-step first-time setup.
  - Where to get every key and token: Plex token (two ways), TMDb read token, Trakt API app and authorization,
    Overseerr/Jellyseerr/Seerr API key and user IDs, Radarr/Sonarr API key, root folder and quality profile,
    MDBList key, Plex watchlist RSS.
  - A table of every option on every web UI tab, with defaults, and every list source with its fields.
  - The installer menu, CLI and every settings key with its default.
- QUICKSTART.md points to the new README sections.

### Installer 1.1.6
- Carries the new docs. No code changes; app stays 1.1.5.

## installer v1.1.5 / app v1.1.5 — 2026-12-09 — first full-run fixes

### App 1.1.5
- **HBO Max labels:** poster labels carry hidden bidi characters plus "Row 1 of 4, Column 2 of 4", "Released in
  2021" and "Top Ten". These are now stripped, and the release year is used for matching.
- **Paramount+:** "Previous slide", "Next slide" and similar slider buttons are no longer read as titles.
- **Movies Anywhere and edition names:** edition tags are dropped before searching ("(Restored Version)",
  "(Unrated)", "(Special Edition)", "(Director's Cut)", "Extended Edition", ...). A year in the name is used
  ("Ghostbusters (2016) Extended Edition"). Studio and author prefixes are tried without ("Marvel Studios'",
  "Anne Rice's", "Genndy Tartakovsky's"). Both halves of "Title: Subtitle" are tried ("Half Bad: The Bastard Son
  & The Devil Himself").
- **Alternative titles:** when the closest TMDb result doesn't match by name, its alternative titles are checked
  (Harry Potter and the Sorcerer's Stone = Philosopher's Stone). Leading "The/A/An" is ignored ("Hudsucker
  Proxy").
- **Fixed:** in mixed lists, a film could be moved to the TV list because a series matched only part of its title
  ("Spider-Man: Homecoming" vs the "Spider-Man" series). The other type now has to match the full title and be
  more than twice as popular. A purchased-movie library (Movies Anywhere) is no longer treated as mixed.
- **Run log:**
  - Plex not configured: one clear line at the start, and the Kometa, Seerr and watchlist steps are skipped,
    instead of an error per list.
  - The Kometa step always says why it was skipped.
- **Copy** buttons on the live log, the Kometa log box and the Debug text (they also work over plain http on the
  LAN).

### Installer 1.1.5
- Version bump only (carries app 1.1.5).

## installer v1.1.4 / app v1.1.4 — 2026-12-09 — better TMDb matching

### App 1.1.4
- **TMDb matching is more forgiving.** Before searching, titles are cleaned: invisible characters (zero-width,
  direction marks), non-breaking spaces and curly quotes are removed or straightened. When a search finds no
  exact match, it retries:
  - without the year
  - with "&" written as "and"
  - without a subtitle after ":" or " - "
  Comparison also ignores accents and "&" vs "and".
- **Mixed pages (My List, history):** each title is checked as both a movie and a show. When both exist, the far
  more popular one on TMDb decides, so series no longer land in Movies collections as same-name films. The other
  type is reported as "skipped in this Movies/TV list" instead of "not found".
- **"Not found" now says why** for each title: TMDb returned nothing, or the closest result it did return.
- TMDb rate limiting is retried up to three times with back-off.
- "See previous titles" and similar slider buttons are no longer read as titles.

### Installer 1.1.4
- Version bump only (carries app 1.1.4).

## installer v1.1.3 / app v1.1.3 — 2026-12-08 — Netflix profiles and the 2025 row layout

### App 1.1.3
- **Fixed (regression of my design):** every read put the saved session snapshot back into the browser, which
  overwrote the live, newer session. On Netflix this dropped the chosen profile, so reads landed on "Who's
  watching?". The snapshot is now restored only when the browser has lost the session (after a restart with the
  in-memory profile) or on a cookies.txt import.
- **New:** a per-service **Profile** setting in Sessions. When a service asks who is watching, the reader picks
  that profile. With no profile set, the error lists the profiles shown. A profile with a PIN is never unlocked:
  the read stops and asks you to choose it yourself.
- **Fixed:** Netflix's 2025 "My Netflix" rows use posters without links or alt text. Within the My List row, the
  reader now also reads `aria-label`, `alt` and `title`, and skips control labels ("See more titles", "Previous",
  "Leaving Soon", ...).
- Debug lists the labels found in the section and shows a compact sample of its page code (long attribute values
  and icons removed).

### Installer 1.1.3
- Version bump only (carries app 1.1.3).

## installer v1.1.2 / app v1.1.2 — 2026-12-08 — Netflix My List, second fix

### App 1.1.2
- **Fixed:** Netflix My List reported "sections seen: none". Your Netflix page doesn't use the row markup v1.1.1
  looked for.
  - The reader now also finds a section **by its heading**: the largest block around a "My List" heading that
    holds no other section's heading.
  - Its "next" button is found by label (`aria-label` containing "next" or "more titles").
  - Titles are read from more sources: `/watch/` and `/title/` links, their `aria-label` and image `alt` text,
    and title-card and fallback text.
- When no section is found, the error gives the headings and title links on the page. Debug now reports, even when
  the read fails:
  - how the section was found
  - link and image counts
  - one sample title link and the start of the section (HTML)
  - the screenshot

### Installer 1.1.2
- Version bump only (carries app 1.1.2).

## installer v1.1.1 / app v1.1.1 — 2026-12-08 — Netflix My List fix

### App 1.1.1
- **Fixed:** Netflix My List found no titles. `/browse/my-list` now opens the "My Netflix" page (rows: My List,
  Watch It Again, Liked, ...), and the reader picked up the hover preview's "Play" button and stopped there.
  - The reader now reads **only the "My List" row**, pages through its slider until no new titles appear (Netflix
    sliders wrap around), and ignores hover previews.
  - It falls back to the old full-page gallery where Netflix still shows it.
- Adapters gained `scope`, `scope_text`, `scope_fallback` and `skip`. Every selector is now tried, and the first
  that yields real titles after cleanup wins, instead of the first that matched anything.
- When the section is missing, the error names the sections that were on the page (e.g. an empty My List).
- Debug now shows the sections seen, the selector used and the counts per selector.

### Installer 1.1.1
- Version bump only (carries app 1.1.1).

## installer v1.1.0 / app v1.1.0 — 2026-12-08 — streaming services

### App 1.1.0
- New **Streaming service** source for 15 services (Netflix, HBO Max, Paramount+, Tubi, Apple TV+, Peacock, Pluto
  TV, Hulu, Prime Video, Disney+, The Roku Channel, Fandango at Home, YouTube, Movies Anywhere, Shudder). List kinds:
  - **Catalog slices:** new arrivals, leaving soon, top rated, and a filtered slice (genre, years, rating). No
    full catalogs.
  - **Top 10 and trending.**
  - **Your account:** My List, history, purchased library.
- Each kind tries its methods in a fixed order: **public data**, then **your sessions**, then **Younify via
  Trakt**. Skipped methods are reported in the run log.
  - Public data: TMDb watch providers and discover, JustWatch (popular, trending, new titles, expiring), Netflix's
    official Top 10, FlixPatrol.
  - TMDb provider IDs and JustWatch codes are looked up per region, cached for a day, and can be overridden.
- Catalog kinds default to "collections only" (missing titles ignored); Seerr and Radarr/Sonarr remain options.
- New **Sessions** tab:
  - Opens the built-in browser through the app, saves each service's session (cookies encrypted with the app key)
    and restores it after a browser restart.
  - **Test** and **Debug** (address, raw and cleaned titles, screenshot).
  - **cookies.txt** upload.
  - Per-service ID overrides and a region setting.
  - JSON adapter overrides, to fix or add services without a release.
- Session adapters (experimental): Netflix My List and viewing history, HBO Max My Stuff, Paramount+ My List,
  Movies Anywhere library. They detect sign-in redirects ("sign in again"), scroll lazy-loaded grids, press "Show
  more", and drop UI labels and episode rows.
- The web UI login now covers every path except `/healthz`, including the noVNC proxy and its websocket.
- New dependencies: flask-sock, simple-websocket, websocket-client. Gunicorn threads raised to 16 for the browser
  websocket.
- 34 unit tests: streaming chain order, TMDb discover parameters, fallbacks, cookies.txt, title cleanup, adapter
  overrides, routes with the browser off.

### Installer 1.1.0
- Third container, **browser**: built locally from `browser/` (Debian bookworm-slim with Debian's chromium, Xvfb,
  x11vnc, noVNC/websockify, socat).
  - No published ports.
  - Non-root, read-only root, all capabilities dropped, `no-new-privileges`, memory limit, health check on DevTools.
- New keys:
  - `BROWSER_ENABLED` (yes)
  - `BROWSER_PROFILE` (memory: tmpfs; disk: `DATA_DIR/browser`)
  - `BROWSER_BASE_IMAGE`
  - `BROWSER_MEM_LIMIT` (1536m)
- The app gets `LS_BROWSER_CDP` and `LS_BROWSER_VNC_HOST` when the browser is on.
- Backups leave out the browser profile. Uninstall removes the browser image. Logs menu: 6) browser container.
  The wizard asks the browser questions.
- Self-test: 39 checks (browser service hardening, no ports, memory vs disk profile, browser off, browser build).

## installer v1.0.0 / app v1.0.0 — 2026-12-07 — first release

### Installer 1.0.0
- Self-contained, menu-driven installer on the standard pattern (docker-base-install.sh / switch-dashboard /
  gmail-filter-editor). The app source and the Kometa runner are embedded as a checksummed payload, and
  `--build-standalone` regenerates it from a checkout.
- Two containers in one compose project:
  - **app**: built locally; read-only root, all capabilities dropped, `no-new-privileges`, memory limit.
  - **kometa**: the official `kometateam/kometa` image, pinned to `v2.5.4` and overridable with `KOMETA_IMAGE`.
    Its entrypoint is replaced by `kometa/kometa-runner.sh` (mounted read-only), which runs Kometa once per request
    from the app and reports through a state file, a heartbeat (also its health check) and the last run's log.
- Both run as the `plexlistsync` system account (nologin, not in the docker group).
- The vault (`systemd-creds`/TPM or OpenSSL) holds the web UI password and a generated **app encryption key**.
  Both are injected at start and never written to the compose file.
- docker-dashboard integration: when it's installed, writes `/opt/stacks/custom/plex-listsync/app.conf`
  (`MANAGED='no'`, subdomain `lists`) and leaves the file alone once you edit it by hand. Removed on uninstall.
- New actions: `--sync` (one foreground run), `--kometa-log [N]`, `--dashboard`. The Logs menu covers the app, the
  last Kometa run and the runner.
- Backups (host-bound tar.gz or portable `.plsbak`) include the app key and skip Kometa's logs and any pending
  secrets file.
- Dry-run mode, typed confirmations, run logs (20 kept), lock file.
- Self-test: 34 checks (compose with both services, secrets never in compose, runner wiring, healthcheck escaping,
  pinned Kometa tag, dashboard entry).

### App 1.0.0
- Web UI (Dashboard, Lists, Profiles, Connections, Kometa & schedule) with basic auth.
- Sources plex-listsync resolves itself, all completed to TMDb IDs:
  - Plex watchlist RSS
  - Trakt list, chart, watchlist, recommendations (device-code authorization per profile, token refresh,
    paginated requests)
  - TMDb chart and list
  - Netflix official Top 10 (global or per country)
  - JustWatch popular/trending per service (unofficial API; retries without IDs if its schema changes)
  - FlixPatrol (experimental scrape)
  - fixed IDs
- Sources passed to Kometa: IMDb chart, list and award, Letterboxd, MDBList, the owner's Plex watchlist, custom
  builder YAML, and Kometa's built-in collections per library.
- Outputs per list: collection (order, Home / shared Home visibility, `plex-listsync` label), playlist shared with
  profiles or all users, Plex watchlist adds for the owner and Plex Home users, and missing titles to
  Radarr/Sonarr (through Kometa) or to Overseerr/Jellyseerr requests.
- Runs: resolve → write Kometa files → run Kometa → Seerr → watchlists. Each list and each step is isolated, and a
  failed list keeps its last good items. Runs use an in-process and on-disk lock, a history of 40 runs, and per-run
  caps for watchlist adds and Seerr requests.
- Scheduler: every N hours and/or at fixed times. A fixed time missed during a restart runs on start-up.
- Secrets (API keys, tokens, PINs) are encrypted at rest and masked in the browser. Kometa's `config.yml` uses
  `!env_var` references, with values handed over in a 0600 file that is deleted as soon as Kometa starts.
- List export/import (JSON, no secrets), preview of any list with "in library / missing" marks, connection tests.
- 24 unit tests, all offline.
