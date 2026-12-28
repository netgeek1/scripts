# Changelog

All notable changes, newest first. Two components are versioned separately:

- **installer**: `SCRIPT_VERSION` in `plex-listsync-installer.sh`
- **app**: `__version__` in `app/app.py`, which is also the image tag

Versions follow `MAJOR.MINOR.PATCH`.

## v1.41.2 — 2026-12-28 — watch-state sync: shows with nothing to mark

- **Skipped once settled**: a show whose watched-episode counts differ between servers, but whose episodes need no
  marks, is remembered with its counts. Syncs skip it until one of its counts changes. Before, those shows were
  re-read every sync (8 in your Preview). The log says "N skipped (checked before, nothing to mark, counts
  unchanged)".
- **Explained in Preview**: Preview still reads those shows and lists each one with its watched/episodes count per
  server and the reason. Usually a server doesn't have some watched episodes, e.g. "ZINTEL-NUC doesn't have 2
  watched episode(s): S03E09, S03E10", or a show is listed twice on a server. The panel lists them in a fold-out
  under the preview table.
- 1 new test (344 in all).

## v1.41.1 — 2026-12-28 — watch-state sync preview: per server, full list

- **Preview shows counts per server**. The Watch-state sync panel shows a table of the last preview: per server, the
  marks watched and unwatched, how many are movies and episodes, and how many come in the next sync. The live log
  starts with the same counts.
- **Full list**: **Download the full list (CSV)** has every mark a sync would make, sorted by server, then type,
  then title. Each row has the mark, movie or episode, title, year, the server(s) it was watched on, whether it's in
  the next sync, and its Plex/IMDb/TMDb/TVDB IDs, so you can spot-check matches.
  - The live log lists the first 40 marks per server, then "... and N more on <server>". The on-screen log keeps 400
    lines, so all 1,670 wouldn't fit.
- A preview still changes nothing: no marks, no snapshot. Its summary is kept to show in the panel.
- 1 new test (343 in all).

## v1.41.0 — 2026-12-28 — Watch-state sync

- **Watch-state sync**: your watched marks the same on every Plex server your account can reach, your own and
  servers shared with you. It's its own feature: a switch, an interval and a **Sync watch state** button on the
  Dashboard, separate from runs. It's off until you turn it on.
  - **Watched spreads** every way: watched on any server, marked watched on the others that have it, and on Plex
    online (an option). Online receives marks but can't be read: Plex can't list what's watched online.
  - **Unwatched spreads too**, from a snapshot of each server's watched titles at the last sync. If a title is newly
    watched elsewhere in the same window, the watch wins.
  - **Safety stop**: more than 25 unwatches in one sync (changeable; 0 = all) are held, not spread. The Dashboard
    shows them with **Approve** and **Discard**, and an alert goes out (new alert event). Discard means the next sync
    marks them watched again where they were lost.
  - **Limits**: at most 25 marks a sync (changeable); **Preview** shows what a sync would do and changes nothing.
  - **Matching**: by Plex ID, or IMDb, TMDb or TVDB ID for servers on older agents.
  - **Reads**: episodes are read only for shows whose watched count changed or differs between servers.
  - **Servers**: you can untick any to leave it alone. One that can't be reached is skipped that sync.
  - **Undo**: every sync's marks are in Plan & changes, and Undo reverses them.
  - **Who**: your account only.
- README 7.1 and QUICKSTART describe it. Its state is kept in `watch-sync.json` (in the backups).
- 9 new tests (342 in all) against three fake Plex servers, covering: old agents, the per-sync limit, unwatch,
  watch-wins, hold then discard or approve, episodes, Undo and the schedule.

## v1.40.9 — 2026-12-28 — one version

- **The installer and the app share one version number** from now on, starting here. Before, they had separate
  numbers (installer 1.40.8 carried app 1.40.7).
  - The build refuses to make an installer if the two differ.
  - The self-test checks that the app carried in the installer has the installer's version.
  - The status and build messages show the one number. This changelog uses one heading per version from here on.
- **Prime Video watch history removed.** Amazon sends its history page, which sits under account settings, to a
  sign-in with `max_auth_age=0`. That means a fresh password on every visit, even with a working saved session (the
  Prime watchlist still reads fine). plex-listsync never types passwords, so it can't be read unattended.
  - The Profiles option, its reader and the date reading built for it (1.40.6) are gone.
  - A profile saved with it ticked simply doesn't read it.
  - The `rounds` and `patience` reader settings stay for any page that loads slowly.
- Watched sources are now Plex, Trakt, Netflix viewing activity and the JustWatch / Reelgood Seen lists.
- 333 tests: the Prime history tests are gone, plus 1 that checks it stays gone.

## installer v1.40.8 / app v1.40.7 — 2026-12-28 — streaming history work closed

### App 1.40.7
- **"In progress" removed** (your decision: the services' watch history can't be read, so no more work on it). Runs no
  longer read the Continue Watching rows of HBO Max, Disney+, Hulu, Peacock, Apple TV+, Paramount+ and Prime Video,
  and the Watchlists page no longer marks titles "in progress". Their `progress` kinds are gone from Sessions → Debug.
  A leftover `in-progress.json` from 1.40.6 is ignored.
- **Prime Video watch history kept**, and pointed at the address you use:
  `primevideo.com/region/<your Prime region>/settings/watch-history?ref_=atv_set_watch-history`.
  - The page loads more as it scrolls, so the reader scrolls until nothing more loads.
  - It waits for 8 unchanged checks before deciding it has reached the end (3 on other pages), and gets up to 400
    rounds (Debug keeps its shorter run). These are two new reader settings, `patience` and `rounds`.
- Netflix viewing activity and the JustWatch / Reelgood Seen lists stay as they are.
- 337 tests: the 3 in-progress tests are gone, plus 1 for Prime's address and scrolling.

### Installer 1.40.8
- Carries app 1.40.7.

## installer v1.40.7 / app v1.40.6 — 2026-12-28 — Phase F: Prime history, in progress

### App 1.40.6
- **Prime Video watch history counts as watched**: Profiles → Also count as watched → *Prime Video watch history
  (movies)*, off by default.
  - Read with your Prime session from `primevideo.com/settings/watch-history`.
  - Each title's day comes from the date heading above it on the page (`DATES_JS`, `parse_date`), so the
    "watched after it was added" rule uses the real day. Without a day it counts from the first read, as for the
    other undated sources.
  - Episodes don't count (one doesn't finish a show), as with Netflix.
- **In progress**: HBO Max, Disney+, Hulu, Peacock, Apple TV+ and Paramount+ have no watch history, only a Continue
  Watching row of unfinished titles. HBO Max's help says so, and Hulu removed its history page.
  - Each full run reads those rows, and Prime Video's, with your Sessions (a new "in progress on the services"
    step).
  - The Watchlists page marks the titles "in progress: HBO Max" and so on.
  - They never take anything off a watchlist. A service that can't be read keeps its last read.
  - Each service has a `progress` kind in Sessions → Debug. Apple TV's is its watchlist row, which is the same
    Continue Watching row.
- The Watchlists page's watched-elsewhere chip names the actual source (Trakt, Netflix, Prime Video, JustWatch,
  Reelgood). It said "Netflix" for anything not Trakt.
- Younify checks: skipped (your choice).
- 7 new tests (339 in all), including a Prime-style history page in headless Chrome.

### Installer 1.40.7
- Carries app 1.40.6.

## installer v1.40.6 / app v1.40.5 — 2026-12-28 — only titles watched after they were added

### App 1.40.5
- **The watchlist clean-up only takes off titles watched after they were added**, for everyone. A film you saw years
  ago and put back on your watchlist to watch with family stays.
  - Dates come from Plex (last viewed, on your server or online) and Trakt (its watch dates).
  - **Undated sources** (Netflix viewing activity, JustWatch and Reelgood Seen lists, and Plex when it gives no date):
    each title gets the date of the first read that listed it as watched, kept per person in
    `watched-first-seen.json` (in the backups). What was already watched at a source's very first read never counts,
    so nothing you'd seen before is taken off. A title you add and then mark seen comes off at the next run.
  - An unknown add date keeps the title (when in doubt, nothing comes off).
  - The run log names the watched titles that stay: "N watched title(s) stay, watched before they were added".
  - Plex Lists' "- Removed" is unchanged: a watched title still moves there.
- Profiles help and README updated.
- 4 new tests (332 in all); the clean-up tests now carry real add and watch dates.

### Installer 1.40.6
- Carries app 1.40.5.

## installer v1.40.5 / app v1.40.4 — 2026-12-28 — Netflix Top 10 accents

### App 1.40.4
- **Netflix Top 10 titles with accents were garbled** ("The Murder of JonBenÃ©t Ramsey", from your Check public
  sources). Netflix sends its Top 10 files as UTF-8 without saying so, and they were read as Latin-1, so such titles
  didn't match on TMDb. They're read as UTF-8 now, in lists and in the check.
- **Check public sources keeps failed checks in its test case** (`failed`: which check, its error, how long it
  took). Before, the case had only the answers that worked: yours had no JustWatch new-arrival or leaving-soon
  answers and no way to see why.
- Your Check public sources is in `tests/cases` (Netflix's file re-read as UTF-8), so every test run replays
  Netflix's and JustWatch's real answers.
- 1 new test (328 in all).

### Installer 1.40.5
- Carries app 1.40.4.

## installer v1.40.4 / app v1.40.3 — 2026-12-27 — Check public sources fixed

### App 1.40.3
- **Check public sources crashed when it finished**: "jsonify() got multiple values for keyword argument 'ok'". Its
  own count of passing checks was called `ok`, clashing with the endpoint's. It's `passed` now, and the endpoint puts
  its own `ok` last, so a field can't clash again.
- **It no longer takes minutes**: the checks ran one after another, and every slow or failing JustWatch call waited
  for the full timeout. Now:
  - six checks run at once;
  - each request waits at most 20 seconds (the Netflix Top 10 file, several MB, up to 90);
  - the whole check stops after 150 seconds, and a source that hasn't answered by then says so.
- 2 new tests (327 in all): the endpoint answers, and one hung source doesn't hold up the rest.

### Installer 1.40.4
- Carries app 1.40.3.

## installer v1.40.3 / app v1.40.2 — 2026-12-27 — Reelgood reads every title

### App 1.40.2
- **Reelgood reads the whole list**, from your Debug and test case. The Debug read 34 of ~800 movies, each ending in
  "Poster".
  - Each Reelgood list page shows 35 titles with a **Load More** link, and the grid is virtual: only the rows on screen
    exist in the page. The reader now clicks Load More until it's gone.
  - It takes the titles from the answers the page gets from Reelgood's own API
    (`api.reelgood.com/v3.0/content/userlisting/...`), which give the exact title, year and movie/show. A small
    script in the page keeps them as they arrive (`CAPTURE_JS`; only matching answers, a few fields per title), so it
    doesn't matter that the grid drops rows.
  - The tiles are the fallback: the caption under each poster (`Tombstone (1993)`, with its year) rather than the
    poster's "Tombstone Poster" text, which now has " Poster" stripped.
  - Seen list: movies on `/userlist/seen`, shows on `/userlist/tracking?tab=shows_caughtup` (caught up: every aired
    episode seen, `unwatched_count` 0). *Also count as watched* reads both pages.
  - Sessions → Debug kinds: `watchlist`, `tracking`, `seen`, `caughtup`.
- **Test cases redact names as whole words.** A profile called "Dad" had turned "Bagdad Cafe" into "Bag[name] Cafe";
  meanwhile your surname in Reelgood's page header stayed in.
  - Names match whole words only.
  - The page header (`<header>`, `role=banner`) is left out of saved pages.
  - Cases also keep the page's API answers, so they replay the same way.
- Your Reelgood test case is in `tests/cases` (cleaned: header removed, Bagdad restored). There's a headless-Chrome
  test of a Reelgood-style page: 80 titles over Load More pages, read from the API answers, with one off the
  watchlist left out.
- 4 new tests (325 in all).

### Installer 1.40.3
- Carries app 1.40.2.

## installer v1.40.2 / app v1.40.1 — 2026-12-27 — Reelgood pages, recorder hides your IP

### App 1.40.1
- **Reelgood reads its real pages**, from your network recording. The 1.40.0 addresses (`/watchlist`,
  `/tracking/seen`) were guesses that don't exist.
  - Reelgood keeps one watchlist page per type: movies on `/userlist/want-to-see`, shows on `/userlist/tracking`.
    A Movies list reads the first and a TV list the second (adapter `url_by_media`).
  - Both pages load 35 more titles as they scroll, so the reader now scrolls to the end.
  - Sessions → Debug offers `watchlist` (movies) and `tracking` (shows).
  - The Seen list address (`/userlist/seen`) is still a guess: the recording didn't open it.
- **Network recorder: public IP addresses removed.** The recording kept your public IP in two places: Reelgood's
  `checkip` answer and the base64 analytics bodies (`data=...`), which the cleaner couldn't read.
  - Public IPv4 and IPv6 addresses are now replaced with `[ip]` everywhere, and so are values under keys such as `ip`
    or `user_ip`. LAN, link-local and loopback addresses stay.
  - Base64 form bodies are decoded and cleaned like JSON (tokens, IPs, emails), or dropped if they can't be decoded.
  - Test cases use the same cleaner, so they get this too.
- 3 new tests (322 in all).

### Installer 1.40.2
- Carries app 1.40.1.

## installer v1.40.1 / app v1.40.0 — 2026-12-27 — daily backup without cron

### Installer 1.40.1
- **Daily backup on hosts without cron**: `BACKUP_SCHEDULE` now sets up a systemd timer
  (`plex-listsync-backup.timer` + `.service`) when the host has no cron. Before, it wrote a cron entry that never
  ran. The timer runs the same `--scheduled-backup`, so the app still shows the last backup and alerts on a failed
  one. `Persistent=true` means a backup missed while the host was off runs at the next boot.
- **Better cron detection**: cron, crond, cronie or busybox crond on the PATH, in an sbin folder, or as a systemd unit.
  If cron is installed but not running, the warning says so.
- Only one scheduler at a time: if cron is installed later, the next `--apply` switches back to the cron entry and
  removes the timer. `BACKUP_SCHEDULE=off` and uninstall remove whichever is in place.
- 2 new self-tests (52 in all).

## installer v1.40.0 / app v1.40.0 — 2026-12-27 — Phase D: public sources, JustWatch and Reelgood watchlists

### App 1.40.0
- **JustWatch and Reelgood watchlists**: a new list source, *JustWatch or Reelgood watchlist / seen list*.
  - Your own **Watchlist** or **Seen list**, read in the built-in browser with that site's session: both sites are
    in Sessions → Add a service... (named, but never treated as a streaming provider).
  - Or a list's **share link**, read without a session. It must be an `https` address on the site itself. Share-link
    reads don't touch the site's session status.
  - Movie or show comes from each title's link (`/movie/`, `/tv-show/`, `/show/`); the list's region goes into
    JustWatch's addresses.
  - First versions from the sites' public link formats: Sessions → Debug (with a new **share link...** choice for
    share links) saves a test case to confirm or tune them.
- **Seen lists count as watched**: Profiles → Also count as watched → *JustWatch Seen list* / *Reelgood Seen list*
  (off by default). Movies and shows, matched by title and, where the site's link says it, by type. Plan names the
  site.
- **Dashboard → Check public sources**:
  - Reads Netflix's Top 10 (global movies and TV, your region's TV) and, for each of My services, JustWatch popular,
    new arrivals (3 days) and leaving soon (7 days).
  - Each check shows OK or the error, the count, a few titles and the site's own page.
  - The answers are saved as a `public` test case (the Netflix file trimmed to the latest week). `tests/test_cases.py`
    replays every public case through the current parsers.
- **FlixPatrol removed**: it blocks automated reads. Saved lists using it are converted on load to the service's Top
  10 (Netflix's own; others from JustWatch popularity). The log names each converted list. A service's Top 10 no
  longer falls back to FlixPatrol: when JustWatch fails, the error says so.
- The JustWatch and Netflix readers now keep their parsers separate from their requests (`parse_justwatch`,
  `streaming.parse_jw_day`, `streaming.jw_package`), so saved answers can be replayed. Reads work as before.
- 11 new tests (319 in all). A hand-built public case in Netflix's and JustWatch's answer formats is seeded until a
  real one arrives.

### Installer 1.40.0
- Carries app 1.40.0.

## installer v1.39.0 / app v1.39.0 — 2026-12-27 — test cases from real reads

### App 1.39.0
- **Sessions → Debug → Download test case**: the page as the reader saw it (cleaned: no scripts, styles or picture
  data, unused attributes removed), the reader's settings and what it found, as one file.
- **Dashboard → Save Plex answers as a test case**: what Plex last sent for Plex List screens and online watch state
  (online answers are now kept as Plex sent them, not just described).
- Cases are redacted before saving: tokens, cookies, keys, every secret in Settings, e-mail addresses, the service's
  profile name and the names in Profiles. The last 30 are kept in `cases/`.
- **Regression tests from them**: `app/tests/cases` holds the cases sent in; every test run replays each one through
  the current code (streaming pages through the same page reader in a headless browser; Plex answers through the
  same parsers) and fails if the result changes. The first case is Plex's real answer for Andor.
- The page reader's clean-up step is now its own function (`browser.finish`), and the Plex List page parser
  (`listout.ids_of_page`), so tests can call them; reads work as before.
- Roadmap: Phase E done; "Mark watched on every Plex server you can reach" added at the end, only if Plex's own
  sync isn't enough.
- 5 new tests (308 in all), including a live page saved as a case and replayed to the same titles.

### Installer 1.39.0
- Carries app 1.39.0.

## installer v1.38.0 / app v1.38.0 — 2026-12-27 — Search

### App 1.38.0
- **Search** tab, and a search box at the top of every page (Enter): any title by name (and year: `Dune 2021`,
  `Heat (1995)`), or by a TMDb, IMDb, TVDB, Trakt or Plex link or id; several on separate lines.
- **Where it is**, per result: your server (watched by you), watched on Plex online, each person's watchlist,
  title sets, Plex Lists and their "- Removed", Plex Lists for later, your services, "to remove on the service".
- **Actions** on ticked results, for a chosen person: Add to watchlist, Take off watchlist (backup first), Add to a
  title set, Add to a Plex List, Mark watched / unwatched (you; with apply now), and **Request in Seerr** (new:
  requests as the person's Seerr user, journaled, Undo deletes the requests). Links and the hover card as
  everywhere.
- Task list labels for Mark watched from Full lists and Search now say "Mark watched (you)" rather than
  "Watchlist: mark watched".
- 3 new tests (303 in all), which also caught title sets not being looked into; the page, top box and every action
  checked in a headless browser.

### Installer 1.38.0
- Carries app 1.38.0.

## installer v1.37.0 / app v1.37.0 — 2026-12-27 — mirror mode for watchlists

### App 1.37.0
- **mirror** (Lists → Edit → Outputs, with watchlist adds): a title this list put on a person's watchlist comes off
  once it's no longer on the list (it left Netflix My List, fell out of a Top 10). Never titles added by hand or by
  another list, and not while another list that adds to the same watchlist still has the title (that list's titles
  from this run, or its last read). A title that comes off is added again if it returns. Off by default.
- Safety: a backup of the watchlist first; Plan shows what would come off; one journal entry per list and person,
  and Undo puts titles back; nothing comes off when the list's read is empty or looks short (more than 20 titles
  and more than half of this list's watchlist titles gone at once; the run says so); at most **Watchlist mirror**
  titles per run (Kometa & schedule, default 25).
- Lists in curated watchlist mode already do this for their own titles; the option is dimmed there.
- Watchlist adds now record the list's id as well as its name, so renaming a list keeps its titles; older adds
  are matched by the list's name.
- Edit selected can turn mirror on or off for many lists at once.
- 10 new tests (299 in all); the editor setting and limit checked in a headless browser.

### Installer 1.37.0
- Carries app 1.37.0.

## installer v1.36.3 / app v1.36.3 — 2026-12-27 — a show marked watched online counts as watched

### App 1.36.3
- **Fixed:** a show marked watched on Plex online (not on your server) still read as unwatched. Plex online keeps
  it as the number of episodes watched alone, with no view count and no total (for Andor, marked watched:
  `<UserState type="show" viewedLeafCount="30">`, from the 1.36.2 log). A show now counts as watched online once
  that number reaches the episodes aired so far by TMDb, Specials left out; a new episode makes it unwatched again.
- TMDb's cached show details now include the number of aired episodes (read once more for shows cached before).
- Mark watched's "already watched" check and its read-back use the same rule, so the log says "Plex online
  confirms it" for shows too.
- 5 new tests built from that answer (290 in all).

### Installer 1.36.3
- Carries app 1.36.3.

## installer v1.36.2 / app v1.36.2 — 2026-12-27 — online watch state: both Plex services, and what Plex answered

### App 1.36.2
- Titles marked watched online still didn't move (shows, from Full lists). The read found no watch state and,
  as in 1.36.1, treated that as "not watched" without saying so. Now:
  - both Plex services that can hold it are asked: metadata.provider.plex.tv (userState) and, for the titles it
    has no state for, discover.provider.plex.tv (the details with includeUserState, as the watchlist read gets it);
  - a show counts as watched from a view count, the state "complete", or every episode watched
    (viewedLeafCount = leafCount);
  - **what Plex answered is shown**: Mark watched says, per title, "Plex online confirms it", or what each service
    sent back; Sync Plex Lists logs how many titles not on your server were read and how many are watched; the
    answers are kept in `online-state-sample.json` and included in the Debug report;
  - when no service gives a state and one of them fails, the run says Plex online couldn't be read (it used to
    count everything as unwatched).
- 4 new tests (285 in all).

### Installer 1.36.2
- Carries app 1.36.2.

## installer v1.36.1 / app v1.36.1 — 2026-12-27 — titles marked watched on Plex online are seen as watched

### App 1.36.1
- **Fixed:** titles marked watched on Plex online were never seen as watched, so they didn't move to "- Removed"
  (1.35.0) and Full lists' Watched column stayed blank (1.36.0). The marks themselves were made; reading them back
  asked the wrong Plex service (Discover's title details, which carry no watch state), and every title came back
  unwatched without an error. Online watch state is now read where Plex keeps it,
  `metadata.provider.plex.tv/.../userState` (what plexapi reads). A show marked watched online (state "complete")
  counts as watched.
- Several titles are asked per request; if Plex doesn't answer for some, they're asked one at a time.
- Mark watched / unwatched now reads each title back after marking it and says in the live log whether Plex online
  confirms it.
- The tests now stand in for that service as Plex answers (1 new test, 281 in all).

### Installer 1.36.1
- Carries app 1.36.1.

## installer v1.36.0 / app v1.36.0 — 2026-12-27 — Mark watched / unwatched in Full lists

### App 1.36.0
- **Full lists → Mark watched / Mark unwatched** for the ticked titles, for you (the owner): on Plex online and, for
  titles in your libraries, on your server. Titles not matched to Plex yet are found in Plex's catalogue first.
  Titles already in that state are left alone.
- **apply now** (ticked by default): the titles come off your watchlist straight away (when Take them off this
  watchlist is on for you) and move to or from "- Removed" on the Plex Lists they're on (Sync Plex Lists is queued
  for just those lists). Without it, both follow on the next run.
- One journal entry; Undo reverses the marks (Mark unwatched is undone by marking them watched again).
- **Watched column and filter** in Full lists: yours, from your server or Plex online; "?" for titles not matched
  to Plex yet. Read in batches and kept for 5 minutes; read again after you mark something.
- The library read keeps each movie's TMDb id (used by the Watched column).
- 6 new tests (280 in all); the column, filter and buttons checked in a headless browser.

### Installer 1.36.0
- Carries app 1.36.0.

## installer v1.35.0 / app v1.35.0 — 2026-12-27 — watched on Plex online moves a title to "- Removed"

### App 1.35.0
- **Plex Lists count titles marked watched on Plex online**, not only titles watched on your server: a title that
  isn't on your server moves to "- Removed" once you've marked it watched (plex-listsync's Mark watched, or Plex's own
  app or website), and back when you mark it unwatched. Only your own (the owner's) watching counts, as before.
- A show watched online counts as unwatched again once an episode airs after your last online view (TMDb's latest
  aired episode), the same rule as shows on your server.
- On your server, the server's watch state decides, as before.
- Online watch state is read in batches of 20 titles per Plex List (a 400-title list: about 20 requests). If Plex
  online can't be read, the run says so and only your server's watch state counts that run.
- Plan shows these moves too.
- 5 new tests (274 in all).

### Installer 1.35.0
- Carries app 1.35.0.

## installer v1.34.0 / app v1.34.0 — 2026-12-27 — choose what each "- Removed" list keeps

### App 1.34.0
- **"- Removed" keeps** (Lists → Edit → Outputs → Plex List): per list, **every title that left** (as before, the
  default), **titles that left in the last N days**, or **nothing** (no Removed list: a title that leaves the source
  or is watched just comes off the Plex List). Meant for lists that change daily, like a Top 10 or trending, whose
  Removed list would otherwise grow every day.
- A title past the limit comes off the Removed list but is still remembered: it moves back to the main list if it
  returns to the source (unwatched), and a watched one isn't added again.
- Switching an existing list to "nothing" or a number of days takes the older titles off its Removed list on the
  next run. It's in the journal, and Undo puts them back.
- The Plex Lists page shows the setting and how many older titles are remembered but off the list.
- A Plex List made from several lists (one per source) uses the first list's setting. Edit selected can set it for
  many lists at once.
- Roadmap: **Search** added (any title by name or id, where it already is, and every single-title action on the
  results).
- 4 new tests (269 in all); the editor setting checked in a headless browser.

### Installer 1.34.0
- Carries app 1.34.0.

## installer v1.33.0 / app v1.33.0 — 2026-12-26 — the watchlist's Move goes to any of your lists

### App 1.33.0
- **Watchlists → Move to...** (was "Move to Plex List...") now offers every list you can move to, not only this
  person's Plex Lists: any **title set**, **another person's Plex List for later**, and **another person's
  watchlist**, besides this person's Plex Lists (Watch later, their own lists, a new one, or a pasted link).
- **Move or Copy** in the same dialog. Move: a backup of the watchlist first, a title comes off only once it's on
  the other list (added or already there), and lists won't add it back. Copy: the watchlist keeps it.
- One journal entry covers both halves; Undo puts titles back on the watchlist and takes them off the other list.
- A title without a TMDb id can still go to a Plex List (by its Plex id), but not to a title set or another watchlist;
  the log says so and it stays on the watchlist.
- 12 new tests (265 in all); the dialog's four paths checked in a headless browser.

### Installer 1.33.0
- Carries app 1.33.0.

## installer v1.32.1 / app v1.32.1 — 2026-12-21 — the hover card's links can be clicked

### App 1.32.1
- **Fixed:** the hover card closed as soon as the pointer left the title, so its TMDb, IMDb and Trakt links couldn't
  be reached. The card was still set to let the pointer pass through it (from when it only showed details), so it
  never noticed the pointer arriving. It now stays open while the pointer is on it and closes when it leaves.
  Checked in a headless browser with real pointer moves from the title to a link.

### Installer 1.32.1
- Carries app 1.32.1.

## installer v1.32.0 / app v1.32.0 — 2026-12-21 — Move / Copy between your own lists; TMDb, IMDb and Trakt links

### App 1.32.0
- **Move to... / Copy to...** (Full lists, on a title set or a Plex List for later): send the ticked titles to
  another title set, any person's Plex List for later, or any person's watchlist. Move adds to the target first and
  takes a title off this list only once it's there (added, or already there), so a title Plex can't find stays put.
  Copy leaves the titles here too. One journal entry covers both halves ("Moved from title set 'A' to Plex List 'B'"),
  and Undo puts titles back on the first list and takes them off the second. Titles moved to a watchlist show
  "from <list>" under Added by.
- Title set changes are now recorded in the journal when they come from Move or Copy, with Undo.
- **Click a title to open its TMDb page** (new tab), wherever its TMDb id is known: Full lists, Watchlists, Plex
  Lists for later, title sets, search results (Add titles, Fix match), removed titles, To remove on the service, Plan
  and the change journal.
- **The hover card has TMDb, IMDb and Trakt links**, and stays open while the pointer is on it. IMDb ids come from
  TMDb's external ids (the card's TMDb details are read again once, then kept for a week as before).
- "Add to a Plex List" and Move/Copy to a Plex List share one code path (same matching and journal).
- 9 new tests (253 in all); Move/Copy, title clicks and card links checked in a headless browser.

### Installer 1.32.0
- Carries app 1.32.0.

## installer v1.31.1 / app v1.31.1 — 2026-12-21 — YouTube counts again in "is it on the service"

### App 1.31.1
- **Fixed: YouTube never showed as streaming.** Each service used only the first TMDb provider whose name matched,
  and for YouTube that was "YouTube", which TMDb lists only for rent or buy. YouTube's free-with-ads films are listed
  as "YouTube Free" and its Originals as "YouTube Premium", so My services, Full lists' "on my services", the
  "is it on the service" match check and YouTube's Top rated / Filtered / New lists found nothing.
- **Every TMDb provider of a service counts now**, not only the first. This also picks up "Netflix Standard with
  Ads", Peacock Premium Plus, Paramount+ Essential/Premium, Max Amazon Channel and Fandango at Home Free where your
  region has them. Discover lists ask TMDb for any of them (`with_watch_providers=a|b`).
- **Override TMDb** (Sessions → Services → Show service IDs) takes several IDs separated by commas; an existing
  single-number override keeps working.
- 1 new test (244 in all).

### Installer 1.31.1
- Carries app 1.31.1.

## installer v1.31.0 / app v1.31.0 — 2026-12-20 — watched on Trakt or Netflix counts for the watchlist cleanup

### App 1.31.0
- **Also count as watched** (Profiles → Watched titles), per person, besides Plex:
  - **Trakt history**, on once the person's Trakt is authorized (Younify fills it from Prime Video, Hulu, Disney+,
    Apple TV+ and the rest). A movie counts once Trakt has it as watched. A show counts once every episode aired so
    far is watched on Trakt (Trakt's show progress, Specials not counted), so a new episode makes it unwatched again
    by itself. Show progress is asked only for watchlist shows Trakt has plays for.
  - **Netflix viewing activity** (movies), off by default, read with your Netflix session (the Netflix profile the
    session is signed in to). Rows naming a season, part, chapter or episode are TV and don't count, because the
    page doesn't say how many episodes a show has. It lists anything played, even briefly, which is why it's off
    unless you turn it on. Matched by title, editions ignored ("The Irishman" = "Irishman (Director's Cut)").
- Plan now says where each title was watched: "would come off: Heat (Trakt), The Irishman (Netflix), Dune (Plex)";
  the run log gives the full reason ("every aired episode watched on Trakt (20/20), last on 2026-11-30").
- The **Watchlists** page marks these titles watched with a Trakt or Netflix chip (hover for why), from the last
  run's read, so opening the page never starts the browser.
- A source that can't be read (Trakt down, no Netflix session) is reported, and its last good read is used, or it
  isn't counted that run. Reads are kept in `watched-history.json`; Plan reuses one younger than 6 hours.
- 9 new tests (243 in all); profile options checked in a headless browser.

### Installer 1.31.0
- Carries app 1.31.0. No new settings.

## installer v1.30.1 / app v1.30.1 — 2026-12-17 — mail alerts work with logins that aren't addresses (Scaleway)

### App 1.30.1
- **Fixed:** with From empty, mail was sent from the login. Some providers' logins aren't mail addresses (Scaleway
  Transactional Email's is the Project ID), so the server refused the message. From now falls back to the login
  only when the login is an address; otherwise the settings check asks for a From address.
- **Clearer mail errors:** the test and alerts now say what the server refused and quote its reply, for example
  "the server refused the From address (it must be one you're allowed to send from): 553 ..." or "the server refused
  the login (check the user and password): 535 ...". TLS mismatches and timeouts name the likely cause.
- README: settings for Scaleway Transactional Email. 1 new test (234 in all).

### Installer 1.30.1
- Carries app 1.30.1.

## installer v1.30.0 / app v1.30.0 — 2026-12-17 — alerts by syslog and by mail (SMTP)

### App 1.30.0
- **Syslog** (Kometa & schedule → Alerts): send alerts to a syslog server over UDP, TCP or TLS (certificate check
  can be turned off), in RFC 5424 or RFC 3164 (BSD) format, with facility `user`, `daemon` or `local0`-`local7`.
  One line per message, tag `plex-listsync`; severity `err` for failed runs, sign-ins and backups, `warning` for
  short reads and held-back titles, `info` for the summary. TCP uses octet counting for RFC 5424 and newline framing
  for RFC 3164.
- **Mail (SMTP)**: STARTTLS, SSL/TLS or no encryption; with a login or without one (a relay that accepts mail from
  your LAN). Several To addresses; From defaults to the login. The password is stored encrypted and never sent back
  to the page.
- Apprise, syslog and mail can be used together; a message goes to all of them. One failing doesn't stop the
  others, and **Send a test message** shows each channel's result (for example "syslog: sent", "mail: bad login").
- The test now uses the whole Alerts section as it is on the page, so it can be tried before saving.
- Choosing a protocol or security setting moves the port to its standard one (514/6514, 25/587/465) unless you set
  your own.
- Settings checks: a channel that's on needs a server; mail needs a To address; addresses and ports are checked.
- 6 new tests against real local listeners (UDP and TCP syslog, SMTP with and without a login, a wrong password, one
  channel down); 233 in all. Checked in a headless browser.

### Installer 1.30.0
- Carries app 1.30.0. No new settings.

## installer v1.29.0 / app v1.29.0 — 2026-12-16 — running unattended: alerts, sign-in checks, daily summary, daily backups

### App 1.29.0
- **Alerts** (Kometa & schedule → Alerts): messages through Apprise (ntfy, Discord, Telegram, Pushover, Gotify,
  email and many more) when a scheduled run has errors, a list read comes back short (last good titles kept), titles
  are held back by the request-loop guard, a streaming sign-in stops working, or a scheduled backup fails. Each kind
  can be turned off. The same problem isn't sent twice within 24 hours. Manual runs don't send alerts (you're
  watching them). **Send a test message** tries the URLs in the box before you save them. The URLs are stored
  encrypted and never sent back to the page.
- **Daily sign-in check** (default 07:30): every added streaming service is read once (queued, shown in Tasks); one
  that stopped working, or whose sign-in expires within 3 days, sends an alert.
- **Daily summary** (default 08:00): runs and failures in the last day, journal changes, sign-ins that failed, the
  last backup, Plex List titles without a match, and titles waiting in "To remove on the service".
- **Last backup** is shown under Alerts, from the installer's daily backup.
- Apprise 2.4.0 added to the image. 6 new tests (227 in all); Alerts checked in a headless browser.

### Installer 1.29.0
- **`BACKUP_SCHEDULE`** (default `03:17`, or `off`): a daily backup from `/etc/cron.d/plex-listsync-backup`, in
  `BACKUP_FORMAT` (host, or portable with `BACKUP_PASSPHRASE_FILE`), pruned to `BACKUP_KEEP`. The result goes to
  the app (Last backup, and an alert when one fails). `--apply` warns when portable has no passphrase file, or when
  no cron daemon is installed. Uninstall removes the cron file.
- New `--scheduled-backup` action (what cron runs). 2 new self-tests (50 in all).
- Roadmap: "Remove titles from the streaming services themselves" dropped; the manual "To remove on the service"
  list stays.

## installer v1.28.0 / app v1.28.0 — 2026-12-16 — paste many, check, then add; Add titles on Watchlists

### App 1.28.0
- **Watchlists → Add titles...**: the same dialog as a Plex List for later's: search TMDb or paste many, tick, and add
  to the person's watchlist (or send the ticked ones to a Plex List or title set). Recorded and undoable.
- **Add many at once** in all three places (a Plex List for later, a title set, a watchlist): pasted titles or IDs
  are looked up and shown as ticked results with poster and year, in the pasted order. Untick any wrong match, then
  add. (A title set's paste used to add straight away.)
- New page test: every element the page's script looks up must exist in the page. It would have caught a renamed
  element during this change before it shipped.
- 2 new tests (221 in all); checked in a headless browser too.

## installer v1.27.0 / app v1.27.0 — 2026-12-16 — tick several search results; add them to a watchlist

### App 1.27.0
- **Multi-add in the searches** (a title set's **Edit titles...** and a Plex List for later's **Add titles...**):
  tick several results (or Tick all) and add them in one go: to this set / this Plex List, **to a person's
  watchlist** (pick the person), to another Plex List, or to a title set.
- **Add to a person's watchlist** from a search: recorded and undoable; Added by shows "added in plex-listsync", and
  a list run won't add them again.
- 1 new test (219 in all); checked in a headless browser too.

## installer v1.26.0 / app v1.26.0 — 2026-12-16 — add to your Plex Lists without a Lists entry

### App 1.26.0
- **Add to a Plex List...** (a copy, not a move) on **Watchlists**, **Full lists** (any list) and **Plex Lists for
  later**: the ticked titles go onto Watch later, any of the person's own Plex Lists, a new one, or a pasted link.
  The watchlist keeps them. A title that only has a TMDb id is found in Plex's catalogue first. Recorded and
  undoable; the list is offered as a list for later from then on.
- **Add titles...** on a Plex List for later's full list: search TMDb and **Add** straight onto the list.
- Move and Add share one dialog, so the list picker is the same everywhere.
- **Fixed:** Move back and Take off on Full lists (1.25.0) showed an error after starting the job (they worked).
  A page test now catches that pattern.
- Roadmap: removing titles from the streaming services themselves is on the open-problems list.
- 2 new tests (218 in all); checked in a headless browser too.

## installer v1.25.1 / app v1.25.1 — 2026-12-16 — fixes: Full lists HTTP 500; old images piled up

### Installer 1.25.1
- **Fixed: old plex-listsync images weren't removed.** Each build tags its images with the version
  (plex-listsync:1.24.1, plex-listsync-browser:1.24.1, about 1.7 GB a version), and the cleanup only removed untagged
  ones, so they piled up (10 versions, 13 GB on your host). After each build, and from the cleanup menu (K → 1) and
  `--prune-images`, every image this installer labelled is removed except the current version's and any image a
  container still uses. Other projects' images are never touched. 1 new self-test (48).
- Docker's build cache (about 15 GB reclaimable on your host) is shared by every project, so it's still your call:
  K → 2 removes what's older than 7 days.

### App 1.25.1
- **Fixed: HTTP 500 on Full lists** once a Plex List for later existed (1.25.0): the check for "is this a streaming
  My List" read the first list of every full list, and a list for later has none. It affected every full list, not
  only Watch later. 1 new check in the tests (216).

## installer v1.25.0 / app v1.25.0 — 2026-12-16 — Plex Lists for later in Full lists, Plex Lists and as a source

### App 1.25.0
- **Full lists:** every Plex List for later is a full list of its own ("… (for later, person)"), read from Plex as
  it is now, with the usual columns (in library, streaming on, on the watchlist, picked). Tools: **Move back to
  watchlist**, **Take off the list** (new: off the list without going back on the watchlist; recorded, undoable),
  Add to a title set, Add to watchlist.
- **A list source:** "A Plex List for later". A Movies list takes its movies and a TV list its shows, read from Plex
  on each run in the list's order, so a list for later can become a collection, playlist or Plex List like any other.
  A list that uses it shares its full list (with the same tools).
- **Plex Lists page:** a "Plex Lists for later" section with everyone's lists: titles (as last read), a link to Plex,
  what was moved there and back, Full list, Forget.
- 1 new test (216 in all); checked in a headless browser too.

## installer v1.24.1 / app v1.24.1 — 2026-12-16 — fix: only the first 15 titles of a Plex List were read

### App 1.24.1
- **Fixed: Plex Lists for later showed only 15 titles**, so only those could be moved back. Plex sends a list's
  later pages with the titles under "content" (your Diagnostics: "next page sample: top keys ['content',
  'pagination']"); plex-listsync looked for "list"/"items", saw an empty page and stopped. Every page is read now.
- The same reader checks the **order of your synced Plex Lists**, which said "not checked: Plex showed 15 of 440
  titles". Those are now read in full, so the next sync puts long lists such as Netflix (440) in the service's order
  the first time (moves go in batches, within Plex's rate limit; if Plex stops it, the rest follow next run), and
  puts back any title that was taken off a synced list by hand.
- 1 new test (215 in all); the test's stand-in for Plex now sends later pages the way Plex does. On 1.24.0 it reads
  15 of 40.

## installer v1.24.0 / app v1.24.0 — 2026-12-16 — request-loop guard

### App 1.24.0
- **Request-loop guard.** Overseerr/Jellyseerr can auto-request everything on a person's Plex watchlist, so each
  title plex-listsync adds there becomes a request and a download. plex-listsync now reads that from Seerr for each
  watchlist person: the auto-request permission (or admin, which implies it) **and** the person's own
  watchlistSyncMovies / watchlistSyncTv switch, per type.
- A run adds **at most 3 per type** to such a watchlist (Kometa & schedule → "Adds to a watchlist Seerr
  auto-requests"; 0 = none). The rest are held back and listed in the run. A profile's **Seerr auto-requests:
  Wanted** lifts the limit for that person. Normal and curated watchlists alike.
- The **list editor** warns under the watchlist people, **Profiles** show what Seerr does for each person, and
  **Plan** notes each auto-requesting watchlist. Without Seerr connected nothing changes.
- 3 new tests (214 in all).

## installer v1.23.0 / app v1.23.0 — 2026-12-16 — the Move picker shows your own Plex Lists

### App 1.23.0
- **Move to Plex List... lists the person's own Plex Lists.** They're read from their Plex profile's lists page
  (`/u/<user>/lists`), the same way plex-listsync already opens a list, so no capture was needed. Lists that
  plex-listsync keeps in step with a source are shown but can't be picked. Used-before lists, New and Paste a link
  are still there.
- If Plex's lists page has a layout plex-listsync doesn't read yet, the picker says so, and **Diagnostics** has a
  new section "Your own Plex Lists" with a cleaned sample of the page to fix it from.
- **Network recorder** keeps Plex's own page payloads for list pages and "Add to List" (cleaned of tokens, emails
  and cookies), so a capture can show them if they're ever needed.
- 1 new test (211 in all).

## installer v1.22.3 / app v1.22.3 — 2026-12-16 — special and extended editions go on Plex Lists

### App 1.22.3
- **Fixed: Aliens (Special Edition), Ghostbusters (2016) Extended Edition and Alien3 (Special Edition) didn't go on
  the Movies Anywhere Plex List.** They matched on TMDb, but Plex's catalogue was searched with the service's own
  name, and it has no entry for most editions. The search now tries the service's name first, then the name without
  the edition label ("Aliens"), and a "³" compares as "3" ("Alien³"). The year still has to agree.
- Titles Plex couldn't find before are searched again on the next run instead of waiting a week.
- 1 new test (210 in all).

## installer v1.22.2 / app v1.22.2 — 2026-12-16 — fix: Plex List changes were empty in the change journal

### App 1.22.2
- **Fixed: expanding a Plex List change in Plan & changes → Change journal showed nothing.** Plex List changes are
  kept as add/remove steps, which the page didn't know how to show. Each title now gets one line: `+ added`,
  `-> to '… - Removed'`, `<- back from '… - Removed'`, `-> straight to '… - Removed'` (watched), or taken off; and
  lists the run made. Works for entries already in the journal too.
- 1 new test (209 in all).

## installer v1.22.1 / app v1.22.1 — 2026-12-16 — fix: running one list emptied the other half of its Plex List

### App 1.22.1
- **Fixed: running or testing one list of a Movies + TV pair moved the other list's titles to "- Removed".**
  Running only Shudder - TV moved Red Snow and Unholy Night (Shudder - Movies) to Removed as "left Shudder - TV",
  and running Shudder - Movies did the same to the shows. The combined Plex List was built from only the lists in
  that run. Now every enabled list that shares the Plex List is included, and a list that wasn't run keeps its last
  good titles. Plan uses the same rule.
- Your Shudder titles move back by themselves on the next run that includes Shudder (they're "back on the source").
- 1 new test (208 in all); it fails on 1.22.0 exactly as your log did.

## installer v1.22.0 / app v1.22.0 — 2026-12-16 — Kometa 2.5.5, no more Kometa config warnings

### Installer 1.22.0
- **Kometa 2.5.5** is the pinned image (checked with `dev/kometa-compat/run.sh v2.5.5`). Its notes list no
  config changes; the one breaking change is that 32-bit ARM images are no longer made, so a 32-bit ARM host stays
  on 2.5.4. 2.5.5 also keeps a collection's titles when a builder fails to fetch.
- An install still on the earlier default (2.5.4) moves to 2.5.5 on the next apply. **KOMETA_FOLLOW_DEFAULT=no**
  keeps your pin; a pin you chose that was never a default is never moved. 3 new self-tests (47).

### App 1.22.0
- **Fixed: Kometa's "Path does not exist: /config/assets" warning**: the folder is made with the config.
- **The ~25 "settings sub-attribute ... not found using ... as default" warnings are gone**: Kometa's own defaults
  are written into the config, so nothing changes in what it does. The next Test rebuilds once (the config changed).
- Noted for later: special/extended editions (Aliens Special Edition, Ghostbusters 2016 Extended, Alien3 Special
  Edition) don't go on Plex Lists.
- 1 new test (207 in all).

## installer v1.21.2 / app v1.21.2 — 2026-12-15 — "Back to the Future II" matches "Part II"

### App 1.21.2
- **Fixed: Movies Anywhere's "Back to the Future II" and "III" weren't found.** TMDb names them "Back to the Future
  Part II" / "Part III"; matching now ignores "Part" before a closing sequel number ("Back to the Future" still
  doesn't match "Part II").
- Confirmed with your Debug read: 1.21.1's panel scrolling reads all 134 Movies Anywhere titles (30 before).
- 1 new test (206 in all).

## installer v1.21.1 / app v1.21.1 — 2026-12-15 — stable reads: no flipping matches, no short reads

### App 1.21.1
- **Fixed: The Day of the Jackal (2024) "left Peacock".** It was still on My Stuff. Most likely a read missed the
  tile's "1 Season" label; the name then matched the 1973 film (more TMDb votes, a Universal title likely on Peacock
  too), the series dropped out of Peacock - TV and was moved to "- Removed". Now a title read by name from a service
  **keeps the match it got the first time** (movie or show, and which one). The service's own label still wins, and
  a manual fix always wins (fixing a title also forgets its remembered match).
- **Short reads keep the last good titles.** A list of 20+ titles that suddenly reads as less than half is treated
  as a page that didn't finish loading: the run logs it, keeps the last good titles, and accepts the smaller list
  only when the next read agrees. Plex Lists already had a guard; this protects collections and watchlists too.
- **Movies Anywhere:** your Debug read got 30 of the 134 movies the page says you have. The reader now checks the
  page's own count ("134 Movies") and treats a read of under 90% as short, and it also scrolls a grid that scrolls
  inside its own panel instead of the page.
- 5 new tests (205 in all).

## installer v1.21.0 / app v1.21.0 — 2026-12-14 — shows still getting new seasons come back

### App 1.21.0
- **A watched show that gets a new episode counts as not watched again.** "New" means it aired anywhere: TMDb's
  latest aired episode is later than the one that was latest when the person finished the show (not only once the
  episodes are on your server). Kept per person; TMDb's answer is cached for 12 hours.
- **Plex Lists:** such a show moves back from "- Removed" to the main list (while the source still lists it).
- **Watchlists ("take watched titles off"):** a show taken off for being watched goes **back on** when a new episode
  airs. Recorded in Plan & changes as added by "new season" (undoable), and Plan shows what would go back on. Until
  the person watches it again it doesn't count as watched (also for shows not on your server). Shows taken off
  before this version aren't put back (the latest episode then wasn't recorded).
- **Watchlists page:** such a show shows "new: S28E1 aired …" in the Watched column.
- Watching the new episodes on your server makes it watched again from then on.
- 4 new tests (200 in all).

## installer v1.20.0 / app v1.20.0 — 2026-12-14 — title sets: pick titles with a search, one set for Movies and TV

### App 1.20.0
- **New source: Hand-picked titles (a title set).** A named set of movies and shows you pick with a TMDb search
  (posters, years, Movie/TV), each kept with its TMDb ID, so there's no guessing from names.
- **One set feeds a Movies list and a TV list.** Each takes its own type, they show as one full list, and one edit
  changes both. **Make the TV list** / **Make the Movies list** copies the list for the other type.
- **Title set editor** (Lists → source **Hand-picked titles** → **Edit titles...**): search and **Add**; ↑ ↓ to order;
  × to remove; **Add many at once** (titles or IDs, looked up for you); rename; delete (not while a list uses it).
  Changes are saved at once and Full lists show them straight away; collections and Plex Lists follow on the next run.
- **Convert to a title set...** on a typed fixed list: looks the titles up once, makes the set and switches every
  list with the same text (its Movies/TV pair) to it.
- **Full lists**, for a title set's list: **Add titles...** and **Remove from the list**. Fix isn't offered there
  (remove the wrong one and add the right one).
- **Add to a title set...** from **Watchlists**, **Full lists** (any list) and **Plex Lists for later**: copies the
  ticked titles into a set, or a new one.
- Title sets live in the app's state, not in settings, so Save on the Lists page can't overwrite an edit made
  elsewhere. Checked in a headless browser as well as by tests. 5 new tests (196 in all).

## installer v1.19.2 / app v1.19.2 — 2026-12-14 — fix: the web page stopped working in 1.19.1

### App 1.19.2
- **Fixed: no tab worked and the version didn't show in 1.19.1.** The new help text for the fixed list had quote
  marks inside a quoted string, a syntax error that stopped the page's whole script.
- New test: the page's script is parsed on every test run (it fails on 1.19.1's page), so this can't ship again.

## installer v1.19.1 / app v1.19.1 — 2026-12-14 — fixed lists take titles; no more blank rows

### App 1.19.1
- **Fixed: blank titles from a fixed ID list.** Titles found by IMDb/TVDb ID (or a bare TMDb number) kept their
  TMDb ID but not their name, so Full lists showed empty rows. They now get their name and year from TMDb.
- **Fixed: an ID of the other type** (The Boys in a Movies list) was reported as "not found on TMDb: (?)". It's
  now "is a TV show, skipped in this Movies list", like the other mixed lists.
- **"Fixed list of titles or IDs"** (was "Fixed list of TMDb / IMDb IDs"): one title per line, with an optional
  `(year)` and `[movie]` / `[tv]`, e.g. `Violent Night 2`, `The Matrix (1999)`, `Dune [movie]`. IDs still work,
  as before, on lines of their own: `tt…`, `603`, `tvdb:81189`, and now `movie:603` / `tv:1399` to say which type
  a TMDb number is. The same text works for a Movies list and a TV list: each keeps its own type; a name without
  `[movie]`/`[tv]` goes to whichever is the better-known title. `#` starts a comment line. A film whose name is
  only a number is written with its year: `2012 (2009)`.
- Change: a line mixing IDs and words is now one title; TVDb IDs only go to TV lists.
- Run or Test the lists again to refresh their saved titles. 4 new tests (190 in all).

## installer v1.19.0 / app v1.19.0 — 2026-12-14 — move watchlist titles to a Plex List for later

### App 1.19.0
- **Move to Plex List...** (Watchlists page). Tick titles and move them off the watchlist onto a Plex List, as
  that person (Plex Home users with their own account). Pick a list you've moved titles to before, make a new one
  (private by default), or paste the watch.plex.tv link of another of their Plex Lists. Each title goes onto the
  list first and only comes off the watchlist once it's there. A backup of the watchlist is made first; it's
  recorded in Plan & changes and Undo puts things back. Lists won't add a moved title back to the watchlist.
- **Plex Lists for later** (below the watchlist): Show what's on one (titles added to it in Plex too), tick, and
  **Move back to watchlist**: back on the watchlist first, then off the list; recorded and undoable. Open on Plex;
  Forget this list (the list stays on Plex).
- Lists that plex-listsync keeps in step with a source can't be used for moves: a sync would take the titles off.
- Why the "Server owner's Plex watchlist (Kometa)" source can't have a Plex List output is now explained in the
  README (Kometa reads that watchlist, plex-listsync never sees the titles, and it would copy, not move).
- Only lists you've used here, made here or pasted are offered: plex-listsync can't yet list every Plex List on an
  account (that call hasn't been seen in a capture yet).
- 5 new tests (186 in all).

## installer v1.18.1 / app v1.18.1 — 2026-12-14 — fewer amber "Added by" titles

### App 1.18.1
- **Added by matches a title by its TMDb id too.** plex-listsync remembered each add by the Plex id it added.
  Plex sometimes puts the title on the watchlist under another id (it merges duplicate entries), so the app's own
  add showed in amber as "not recorded; added during a run". Now a title whose TMDb id matches an add from a list
  (same movie/show kind) shows that list. Adds from now on also remember their TMDb id and title; older adds are
  matched through the change journal, which already had them.
- **Diagnostics lists the amber titles that are left** (from the last time each watchlist was opened on the
  Watchlists page): Plex ids, TMDb/IMDb ids, when Plex says they were added, online views, and anything
  plex-listsync recorded about the same title name under another id. Send me that section if any remain.
- Note: Plex itself doesn't add titles on its own; its support page says it only *asks* to add a show after you
  start it on another streaming service from a Plex details page. Saying yes there shows in amber if it happens
  during a run.
- 3 new tests (181 in all).

## installer v1.18.0 / app v1.18.0 — 2026-12-14 — Mark as Watched, as each person

### App 1.18.0
- **Mark watched is Plex's own Mark as Watched.** The same call as the button in Plex's watchlist menu (from your
  capture: `PUT luma.plex.tv/api/action/metadata/<id>/watched`; Mark as Unwatched is the `DELETE`). It now works on
  **any profile's** watchlist and acts **as that person**: Plex Home users through their own account (PIN if set).
- **And on your server too** when the title is in your libraries, with that person's own watch state (their server
  token, not the owner's). A show: every episode.
- **Undo** marks the titles unwatched again, online and on the server, as the same person. Marks made with 1.17.0
  still undo as before (the owner, server only).
- **Watched titles off the watchlist use each person's own server watch state.** Before, only the owner was read
  on the server and everyone else used Plex's online state. Now every profile is read as themselves on your server;
  a title not on your server counts once it's marked watched on Plex. If a person can't be read on your server,
  their watchlist is left alone that run (shown as an error) rather than guessed.
- The Watchlists page's Watched column is that person's own state too.
- 4 new tests (178 in all).

## installer v1.17.0 / app v1.17.0 — 2026-12-14 — watched titles

### App 1.17.0
- **Added by tells you more (roadmap).** "by hand" only meant "plex-listsync has no record of adding it". Now:
  the list that added it; *not by plex-listsync* (by hand, the Plex apps or another tool); or *not recorded; added
  during a plex-listsync run* when Plex's "added" time falls inside a run (shown in amber; that's the case to send
  me). Filters for each. Hover a date for the time.
- **Mark watched (roadmap).** Watchlists page, your own watchlist: marks the ticked titles watched on your server
  (a show: every episode). Recorded; Undo marks them unwatched again.
- **Watched titles off the watchlist (roadmap item 4, Plex part).** Per profile, off by default: "Take them off
  this watchlist on each run", at most N per run (25). Any title on the watchlist, not only ones a list added.
  Watched = your watch state on your server (a show once every episode outside Specials is watched); for others,
  Plex's online watch state. Plan shows what would come off; backup first; recorded and undoable; a list won't add
  a title back once it's been taken off. Full runs only (not Test, Plan of some lists or Sync Plex Lists).
- 6 new tests (174 in all).

## installer v1.16.1 / app v1.16.1 — 2026-12-14 — Add profile picks a Plex user

### App 1.16.1
- **Add profile picks a person already on your Plex server** (it never created anything on Plex, but took any
  name). The list offers your Plex Home and shared users who don't have a profile yet; each disappears once added,
  as on Add session. "Someone else" still lets you type a Plex user name. The profile's Plex user (and, for a Plex
  Home user, its Home user) are filled in.
- "Show Plex users" is gone; the picker replaces it.

## installer v1.16.0 / app v1.16.0 — 2026-12-13 — reordering

### App 1.16.0
- **Reorder Lists, Sessions, Plex Lists and profiles (roadmap):** drag a row by its ⋮⋮ handle, or use ▲ ▼. Press
  Save to keep it.
  - Lists: runs go through the lists in this order (as before, now you choose it).
  - Sessions: the page's order (`streaming.sessions`).
  - Plex Lists: the tab's order, and the order a run syncs them in (`plex_list_order`; ones not placed yet follow,
    by title).
  - Profiles: the Profiles page and the profile pickers.
- 2 new tests (168 in all).

## installer v1.15.0 / app v1.15.0 — 2026-12-13 — Sessions page

### App 1.15.0
- **Sessions shows only the services you've added (roadmap).** **Add session** offers the services not on the page
  (saying which have a saved session); **Remove** takes one off the page (its saved session stays until Forget, and
  lists that read it keep working). Until you first add or remove one, the page shows the services with a saved
  session or used by a list. Kept in settings (`streaming.sessions`, in the page's order).
- **Sessions: select and test (roadmap).** Tick boxes, **Select all shown**, **Clear selection** and **Test
  selected**: each ticked session is tested in turn and its result shows in its row (titles read and the first
  few, or the error). **Stop after this one** stops before the next.
- Plex List order for long lists confirmed on a real run (1.14.0).
- 2 new tests (166 in all).

## installer v1.14.1 / app v1.14.1 — 2026-12-13 — wrong matches stay out of "- Removed"

### App 1.14.1
- **Fix: a fixed wrong match went to "- Removed".** A wrong match was only recognised when the right title was
  newly added in the same run; when the right title was already on a list (or came back from "- Removed"), the wrong
  one looked like a title that left the service. Now a title is a wrong match, taken off without going to
  "- Removed", when the service still lists that title (matched to another TMDb title) or you fixed it, or left it
  out, by hand.
- **Wrong matches already in "- Removed"** (moved there by earlier runs) are taken out of it on the next run or Sync
  Plex Lists. Each is logged as "wrong match: not moved to Removed" and is in the change journal.
- 4 new tests (164 in all).

## installer v1.14.0 / app v1.14.0 — 2026-12-13 — Plex List order for long lists

### App 1.14.0
- **Plex Lists over 15 titles are put in the source's order (roadmap).** Plex shows a list 15 titles at a time; the
  reader now follows the page's `nextUrl` (Plex's "custom-list" fragment) to read the whole list, then reorders it
  as it already did for short lists. Before, lists like a 440-title Netflix My List showed "order: not checked".
  It stops at a page with nothing new, or one it has already read.
- Diagnostics shows a sample of the second page too, in case Plex answers in a shape this version doesn't expect.
- 2 new tests (160 in all).

## installer v1.13.0 / app v1.13.0 — 2026-12-13 — select, edit several, faster Test

### App 1.13.0
- **Lists: tick boxes** (first column; the header box selects or clears all), **Select all shown**, **Clear
  selection**, and for the ticked lists: **Turn on**, **Turn off**, **Edit selected**, **Test selected**, **Plan
  selected**, **Run selected**.
- **Edit selected:** the list editor for several lists at once, everything but name, type and source. Fields where
  the lists differ show *(mixed)*; only what you change is applied to every ticked list. Ticking or unticking one
  person under "shared with" or "watchlists" adds or removes just that person.
- **Faster Test.** A Test dialog with two options: **Use the saved titles** (no read of the source: seconds instead
  of minutes for streaming lists) and **Run Kometa even if the collection already matches**. Without the second,
  Kometa is skipped when the collection already holds exactly the list's titles in its order, nothing Kometa is told
  has changed since it last built it, and no missing titles would go to Radarr/Sonarr. Kometa's last build of each
  list is remembered after every successful Kometa run.
- **Plex Lists tab:** tick boxes, **Select all shown**, **Clear selection**, **Sync selected**.
- 9 new tests (158 in all).

## installer v1.12.0 / app v1.12.0 — 2026-12-13 — task queue with cancel

### App 1.12.0
- **Task queue (roadmap).** Run now, Run without Kometa, Plan, Test, Sync Plex Lists, Undo, watchlist removes and
  restores, adding picks and scheduled runs wait their turn, one at a time in the order asked, instead of failing
  with "a run is already in progress". Asking for something already waiting or running doesn't add it twice.
- **Dashboard → Tasks:** the running task and its step, what's waiting (1st, 2nd... in line), the last 5 finished
  (done, failed with the reason, cancelled). The header shows "Running: ..." while anything runs. Starting something
  while another task runs says "queued: 2nd in line".
- **Cancel:** removes a waiting task, or stops the running one at its next safe point: between lists, between Plex
  List changes (never halfway through one), between steps, between undo changes. What it already changed stays in the
  change journal and can be undone. Recent runs shows *cancelled*.
- Plan, Undo and watchlist jobs now follow their own task to the end, instead of the first moment nothing ran.
- Debug and Sessions → Test aren't queued (they run at once and wait for the built-in browser).
- 8 new tests (149 in all).

### Kometa runner
- **Cancel during Kometa** asks the runner to stop Kometa (`run.stop`; checked every 5 seconds; TERM, then KILL
  after 10 seconds). Takes effect once the kometa container restarts with this version (the update does that).

### Roadmap
- Added: Sessions tick boxes with **Test selected**; and, last, a final privacy scrub of everything before
  publishing.

## installer v1.11.1 / app v1.11.1 — 2026-12-13 — LICENSE

- LICENSE: the copyright line is "netgeek1 & Claude (Anthropic)", without the domain. No code changes.

## installer v1.11.0 / app v1.11.0 — 2026-12-13 — one read per page, fewer readers

### App 1.11.0
- **Each streaming page is read once per run (roadmap).** A service's Movies and TV lists read the same page and used
  to read it twice (Netflix My List about 3 minutes each time). During a run the first read is kept and reused; the
  run log says so. Debug and Sessions → Test always read fresh.
- **Removed: The Roku Channel, Fandango at Home and YouTube session readers, and Prime Video purchases** (not
  needed). Those services keep charts and the "is it on the service" check.
- Test data and docs no longer carry details from a real setup (a host name, a Plex user name, a list id, a profile
  name); the roadmap's list of wrong matches is generic.
- 2 new tests (141 in all).

## installer v1.10.0 / app v1.10.0 — 2026-12-13 — disk space

### Installer 1.10.0
- **Fix: updates filled the disk.** Each build left the previous app and browser images behind untagged (about 1 GB
  per update); your Docker host ran out of space and saving a list failed with HTTP 500. Every build now removes this
  app's old untagged images (only images labelled by this installer; never one a container uses).
- **Low disk space banner:** the menu shows a red **LOW DISK SPACE** line when the data folder's, install folder's or
  Docker's disk has 10% or less free (`DISK_WARN_PCT=n` to change).
- **Menu K / `--cleanup`: disk use & cleanup.** Free space, the data folder's biggest parts, plex-listsync images,
  Docker's totals; then cleanup, safest first, each asking first: old plex-listsync images, Docker build cache over
  7 days, unused Docker images, stopped containers (the last three affect every project on the host).
  `--disk` (report only) and `--prune-images`.
- **Builds stop below 3 GB free** on Docker's disk, instead of failing part-way.
- The browser's disk cache is capped at 256 MB.
- 2 new self-tests.

### App 1.10.0
- **Web UI banner** at the top of every tab when the app's disk has 10% or less free, with the cleanup command
  (`LS_DISK_WARN_PCT` to change). The Dashboard status includes free space.
- **A full disk is a plain message**, "The disk is full, so nothing could be saved..." (HTTP 507), not an HTTP 500.
- 2 new tests (139 in all).

## installer v1.9.7 / app v1.9.7 — 2026-12-13 — Peacock reads My Stuff

### App 1.9.7
- **Fix: Peacock found My Stuff but read 0 titles.** Your 1.9.6 Debug showed the tiles aren't links: each is a
  `div role="link"` whose poster's alt text is the title, plus a "Presented by ..." logo. The reader now reads those
  tiles, ignores the logos, and takes movie or show from the card text ("• 1 Season" is a show, "• 2024" a movie,
  with its year).
- 0 new tests; the Peacock test page now matches the real one (137 in all).

## installer v1.9.6 / app v1.9.6 — 2026-12-13 — Peacock: picker after My Stuff, offer page

### App 1.9.6
- **Fix: Peacock shows "Who's watching?" only after the My Stuff click** (your second 1.9.4 Debug: address
  `/watch/profiles?return=/watch/my-stuff`). The profile picker is now looked for after every click, not only when
  the page opens; after picking, the reader goes on to My Stuff.
- **Fix: Peacock's "Get 1 year of Premium" page** (`/upgrade-now`, your first 1.9.4 Debug): its DISMISS is a link,
  not a button, so it wasn't pressed. Links with exactly those words are pressed too, never one leading to a
  checkout, plan, subscribe, upgrade or offer page. After Dismiss the list page opens again; if the offer comes back
  every time, the reader stays where Dismiss went and clicks through to My Stuff.
- Debug's steps line shows "picked profile '...'".
- 1 new test (137 in all; with Chrome).

## installer v1.9.5 / app v1.9.5 — 2026-12-13 — Peacock profile picker

### App 1.9.5
- **Fix: Peacock read nothing.** Your screenshot showed it stops at "Who's watching?". Peacock now picks the profile
  named in its Sessions row (the "profile (if asked)" box), as Netflix does. Without one, the error lists the
  profiles shown.
- Profile names are now found on other services' pickers too, not only Netflix's. The reader waits a few seconds for
  a picker to appear.
- 1 new test (136 in all; with Chrome).

## installer v1.9.4 / app v1.9.4 — 2026-12-13 — Peacock: wait for the page, Debug shows the steps

### App 1.9.4
- **A page that's still loading isn't taken for an empty list.** Peacock's second Debug found a nearly blank page
  (title "Peacock", 4 images, no links outside the menu) and stopped after about 4 seconds. With nothing read yet, a
  reader now waits about 15 seconds before deciding the list is empty, and says which it was.
- **Debug shows what happened before reading:** prompts closed ("closed a prompt with 'dismiss'"), tabs or menu
  items clicked, the final address, the buttons on the page and the start of the page's text.

## installer v1.9.3 / app v1.9.3 — 2026-12-12 — Peacock, first fixes

### App 1.9.3
- **Peacock: "Upgrade your plan" is dismissed.** Readers can close a prompt that covers the page by pressing a
  button named exactly *Dismiss*, *Not now*, *Maybe later* or *No thanks* (never one that upgrades, buys or accepts).
  Peacock uses it.
- **Peacock read 0 titles** (your Debug: no `/watch/asset/` title links). It also reads poster text in the page body
  now. Untested on the real page.
- **Debug shows more when a page has no title links:** every link address, the poster text with what holds each
  poster (link, button, test id), and one poster tile's HTML. The cookie banner's links are left out.
- 1 new test (135 in all; with Chrome).

## installer v1.9.2 / app v1.9.2 — 2026-12-12 — Prime Video: every watchlist title

### App 1.9.2
- **Fix: Prime Video still missed titles** (117 read; The Boys among the missing). Your capture showed why: the page
  loads the watchlist 40 at a time and fills a tile only once it has been on screen. The reader jumped straight to the
  bottom, so tiles in between stayed empty. It now scrolls down a screen at a time and reads at every step. On a test
  page built the same way, the old reader found 130 of 190 titles and the new one all 190. This applies to every
  service read by scrolling (HBO Max too).
- Debug's Paging line shows the scroll steps.
- 1 new test (134 in all; it needs Chrome and is skipped without it).

## installer v1.9.1 / app v1.9.1 — 2026-12-12 — full Prime Video watchlist

### App 1.9.1
- **Fix: Prime Video read only part of the watchlist.** `primevideo.com/mystuff/watchlist` shows a partial list; the
  reader now opens `primevideo.com/region/na/mystuff/watchlist`, which has all of it (your find). The region part
  follows Sessions → Region: `na` for the Americas, `eu` for Europe, the Middle East and Africa, `fe` for Asia-Pacific.
  Purchases & Rentals starts from the same page.
- 1 new test (133 in all).

## installer v1.9.0 / app v1.9.0 — 2026-12-12 — manual matching

### App 1.9.0
- **Manual matching (roadmap item 1).** Full lists: every row has a **Fix** button. Search TMDb (poster, year,
  Movie/TV, votes, "on the service"), then **Use this**, or **Not a title: leave it out**. The fix belongs to the
  title as the service shows it and covers every list from that service; it wins over automatic matching on every run.
  A fix to the other type moves the title to the other list.
- **Matching** button: your fixes (with **Back to automatic**) and the titles the service listed that matched nothing
  on TMDb, so those can be fixed too (Apple TV+ "Bad Monkey, Yo").
- Fixes apply to the titles already read: Full lists change at once, collections and Plex Lists on the next run or
  **Sync Plex Lists**, without reading the service again. On a Plex List the wrong title is taken off without going
  to "- Removed".
- Each read keeps the service's own title for every match and the titles that matched nothing.
- 10 new tests (132 in all).

## installer v1.8.13 / app v1.8.13 — 2026-12-12 — sessions save themselves

### App 1.8.13
- **Sessions keep themselves fresh.** After a read finds titles, the session is saved again (cookies and local
  storage) when it has no local storage yet or is more than 12 hours old. Running Test on each service once is
  enough after updating; no new sign-in or Save session needed while the browser is signed in.
- **Fix: labels with edition or packaging text** weren't found on TMDb: "(English Version)" (Netflix
  *Baahubali: The Beginning*), ": The Complete First Season" (Prime purchases).
- ROADMAP: open problems rechecked against the 2026-12-12 run; Lists selection (turn on/off, run selected);
  watchlist "by hand" adds and Mark watched.
- 2 new tests (123 in all).

## installer v1.8.12 / app v1.8.12 — 2026-12-12 — sessions, Prime duplicates, watched shows

### App 1.8.12
- **Fix: Disney+ kept asking to sign in.** Disney+ keeps its sign-in in the page's local storage, not cookies.
  **Save session** now saves every service's local storage (encrypted) alongside the cookies. If a read lands on a
  sign-in page, or reads nothing, the whole saved session (cookies and storage) is put back and the page read once
  more. Sign in and press Save session once per service after updating.
- **Fix: Shudder's header logo** ("Shudder Logo Go to Home") was read as a title.
- **Fix: Prime titles on both lists.** A title on a page that doesn't say movie or show (Prime) was searched as both;
  when the film and the series were about as well known, the Movies list kept the film and the TV list the series
  (Class 1983 and 2016, Made in Heaven, Swarm). Both lists now reach the same answer: better match, then the one on
  the service, then the year, then votes.
- **Fix: watched shows counted as unwatched** when only Specials (season 0) were unwatched. This affects the
  Watchlists page's Watched column and Plex Lists' "watched in Plex" moves. The Watched column shows episodes
  watched/total for shows.
- Plex Lists: a source with no titles yet is named on the Plex Lists tab and in Diagnostics.
- "To remove on the service": **Select all shown** and **Clear selection** per service.
- 2 new tests (121 in all).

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

## v1.41.1 — 2026-12-28 — watch-state sync preview: per server, full list

- **Preview shows counts per server**. The Watch-state sync panel shows a table of the last preview: per server, the
  marks watched and unwatched, how many are movies and episodes, and how many come in the next sync. The live log
  starts with the same counts.
- **Full list**: **Download the full list (CSV)** has every mark a sync would make, sorted by server, then type,
  then title. Each row has the mark, movie or episode, title, year, the server(s) it was watched on, whether it's in
  the next sync, and its Plex/IMDb/TMDb/TVDB IDs, so you can spot-check matches.
  - The live log lists the first 40 marks per server, then "... and N more on <server>". The on-screen log keeps 400
    lines, so all 1,670 wouldn't fit.
- A preview still changes nothing: no marks, no snapshot. Its summary is kept to show in the panel.
- 1 new test (343 in all).

## v1.41.0 — 2026-12-28 — Watch-state sync

- **Watch-state sync**: your watched marks the same on every Plex server your account can reach, your own and
  servers shared with you. It's its own feature: a switch, an interval and a **Sync watch state** button on the
  Dashboard, separate from runs. It's off until you turn it on.
  - **Watched spreads** every way: watched on any server, marked watched on the others that have it, and on Plex
    online (an option). Online receives marks but can't be read: Plex can't list what's watched online.
  - **Unwatched spreads too**, from a snapshot of each server's watched titles at the last sync. If a title is newly
    watched elsewhere in the same window, the watch wins.
  - **Safety stop**: more than 25 unwatches in one sync (changeable; 0 = all) are held, not spread. The Dashboard
    shows them with **Approve** and **Discard**, and an alert goes out (new alert event). Discard means the next sync
    marks them watched again where they were lost.
  - **Limits**: at most 25 marks a sync (changeable); **Preview** shows what a sync would do and changes nothing.
  - **Matching**: by Plex ID, or IMDb, TMDb or TVDB ID for servers on older agents.
  - **Reads**: episodes are read only for shows whose watched count changed or differs between servers.
  - **Servers**: you can untick any to leave it alone. One that can't be reached is skipped that sync.
  - **Undo**: every sync's marks are in Plan & changes, and Undo reverses them.
  - **Who**: your account only.
- README 7.1 and QUICKSTART describe it. Its state is kept in `watch-sync.json` (in the backups).
- 9 new tests (342 in all) against three fake Plex servers, covering: old agents, the per-sync limit, unwatch,
  watch-wins, hold then discard or approve, episodes, Undo and the schedule.

## v1.40.9 — 2026-12-28 — one version

- **The installer and the app share one version number** from now on, starting here. Before, they had separate
  numbers (installer 1.40.8 carried app 1.40.7).
  - The build refuses to make an installer if the two differ.
  - The self-test checks that the app carried in the installer has the installer's version.
  - The status and build messages show the one number. This changelog uses one heading per version from here on.
- **Prime Video watch history removed.** Amazon sends its history page, which sits under account settings, to a
  sign-in with `max_auth_age=0`. That means a fresh password on every visit, even with a working saved session (the
  Prime watchlist still reads fine). plex-listsync never types passwords, so it can't be read unattended.
  - The Profiles option, its reader and the date reading built for it (1.40.6) are gone.
  - A profile saved with it ticked simply doesn't read it.
  - The `rounds` and `patience` reader settings stay for any page that loads slowly.
- Watched sources are now Plex, Trakt, Netflix viewing activity and the JustWatch / Reelgood Seen lists.
- 333 tests: the Prime history tests are gone, plus 1 that checks it stays gone.

## installer v1.40.8 / app v1.40.7 — 2026-12-28 — streaming history work closed

### App 1.40.7
- **"In progress" removed** (your decision: the services' watch history can't be read, so no more work on it). Runs no
  longer read the Continue Watching rows of HBO Max, Disney+, Hulu, Peacock, Apple TV+, Paramount+ and Prime Video,
  and the Watchlists page no longer marks titles "in progress". Their `progress` kinds are gone from Sessions → Debug.
  A leftover `in-progress.json` from 1.40.6 is ignored.
- **Prime Video watch history kept**, and pointed at the address you use:
  `primevideo.com/region/<your Prime region>/settings/watch-history?ref_=atv_set_watch-history`.
  - The page loads more as it scrolls, so the reader scrolls until nothing more loads.
  - It waits for 8 unchanged checks before deciding it has reached the end (3 on other pages), and gets up to 400
    rounds (Debug keeps its shorter run). These are two new reader settings, `patience` and `rounds`.
- Netflix viewing activity and the JustWatch / Reelgood Seen lists stay as they are.
- 337 tests: the 3 in-progress tests are gone, plus 1 for Prime's address and scrolling.

### Installer 1.40.8
- Carries app 1.40.7.

## installer v1.40.7 / app v1.40.6 — 2026-12-28 — Phase F: Prime history, in progress

### App 1.40.6
- **Prime Video watch history counts as watched**: Profiles → Also count as watched → *Prime Video watch history
  (movies)*, off by default.
  - Read with your Prime session from `primevideo.com/settings/watch-history`.
  - Each title's day comes from the date heading above it on the page (`DATES_JS`, `parse_date`), so the
    "watched after it was added" rule uses the real day. Without a day it counts from the first read, as for the
    other undated sources.
  - Episodes don't count (one doesn't finish a show), as with Netflix.
- **In progress**: HBO Max, Disney+, Hulu, Peacock, Apple TV+ and Paramount+ have no watch history, only a Continue
  Watching row of unfinished titles. HBO Max's help says so, and Hulu removed its history page.
  - Each full run reads those rows, and Prime Video's, with your Sessions (a new "in progress on the services"
    step).
  - The Watchlists page marks the titles "in progress: HBO Max" and so on.
  - They never take anything off a watchlist. A service that can't be read keeps its last read.
  - Each service has a `progress` kind in Sessions → Debug. Apple TV's is its watchlist row, which is the same
    Continue Watching row.
- The Watchlists page's watched-elsewhere chip names the actual source (Trakt, Netflix, Prime Video, JustWatch,
  Reelgood). It said "Netflix" for anything not Trakt.
- Younify checks: skipped (your choice).
- 7 new tests (339 in all), including a Prime-style history page in headless Chrome.

### Installer 1.40.7
- Carries app 1.40.6.

## installer v1.40.6 / app v1.40.5 — 2026-12-28 — only titles watched after they were added

### App 1.40.5
- **The watchlist clean-up only takes off titles watched after they were added**, for everyone. A film you saw years
  ago and put back on your watchlist to watch with family stays.
  - Dates come from Plex (last viewed, on your server or online) and Trakt (its watch dates).
  - **Undated sources** (Netflix viewing activity, JustWatch and Reelgood Seen lists, and Plex when it gives no date):
    each title gets the date of the first read that listed it as watched, kept per person in
    `watched-first-seen.json` (in the backups). What was already watched at a source's very first read never counts,
    so nothing you'd seen before is taken off. A title you add and then mark seen comes off at the next run.
  - An unknown add date keeps the title (when in doubt, nothing comes off).
  - The run log names the watched titles that stay: "N watched title(s) stay, watched before they were added".
  - Plex Lists' "- Removed" is unchanged: a watched title still moves there.
- Profiles help and README updated.
- 4 new tests (332 in all); the clean-up tests now carry real add and watch dates.

### Installer 1.40.6
- Carries app 1.40.5.

## installer v1.40.5 / app v1.40.4 — 2026-12-28 — Netflix Top 10 accents

### App 1.40.4
- **Netflix Top 10 titles with accents were garbled** ("The Murder of JonBenÃ©t Ramsey", from your Check public
  sources). Netflix sends its Top 10 files as UTF-8 without saying so, and they were read as Latin-1, so such titles
  didn't match on TMDb. They're read as UTF-8 now, in lists and in the check.
- **Check public sources keeps failed checks in its test case** (`failed`: which check, its error, how long it
  took). Before, the case had only the answers that worked: yours had no JustWatch new-arrival or leaving-soon
  answers and no way to see why.
- Your Check public sources is in `tests/cases` (Netflix's file re-read as UTF-8), so every test run replays
  Netflix's and JustWatch's real answers.
- 1 new test (328 in all).

### Installer 1.40.5
- Carries app 1.40.4.

## installer v1.40.4 / app v1.40.3 — 2026-12-27 — Check public sources fixed

### App 1.40.3
- **Check public sources crashed when it finished**: "jsonify() got multiple values for keyword argument 'ok'". Its
  own count of passing checks was called `ok`, clashing with the endpoint's. It's `passed` now, and the endpoint puts
  its own `ok` last, so a field can't clash again.
- **It no longer takes minutes**: the checks ran one after another, and every slow or failing JustWatch call waited
  for the full timeout. Now:
  - six checks run at once;
  - each request waits at most 20 seconds (the Netflix Top 10 file, several MB, up to 90);
  - the whole check stops after 150 seconds, and a source that hasn't answered by then says so.
- 2 new tests (327 in all): the endpoint answers, and one hung source doesn't hold up the rest.

### Installer 1.40.4
- Carries app 1.40.3.

## installer v1.40.3 / app v1.40.2 — 2026-12-27 — Reelgood reads every title

### App 1.40.2
- **Reelgood reads the whole list**, from your Debug and test case. The Debug read 34 of ~800 movies, each ending in
  "Poster".
  - Each Reelgood list page shows 35 titles with a **Load More** link, and the grid is virtual: only the rows on screen
    exist in the page. The reader now clicks Load More until it's gone.
  - It takes the titles from the answers the page gets from Reelgood's own API
    (`api.reelgood.com/v3.0/content/userlisting/...`), which give the exact title, year and movie/show. A small
    script in the page keeps them as they arrive (`CAPTURE_JS`; only matching answers, a few fields per title), so it
    doesn't matter that the grid drops rows.
  - The tiles are the fallback: the caption under each poster (`Tombstone (1993)`, with its year) rather than the
    poster's "Tombstone Poster" text, which now has " Poster" stripped.
  - Seen list: movies on `/userlist/seen`, shows on `/userlist/tracking?tab=shows_caughtup` (caught up: every aired
    episode seen, `unwatched_count` 0). *Also count as watched* reads both pages.
  - Sessions → Debug kinds: `watchlist`, `tracking`, `seen`, `caughtup`.
- **Test cases redact names as whole words.** A profile called "Dad" had turned "Bagdad Cafe" into "Bag[name] Cafe";
  meanwhile your surname in Reelgood's page header stayed in.
  - Names match whole words only.
  - The page header (`<header>`, `role=banner`) is left out of saved pages.
  - Cases also keep the page's API answers, so they replay the same way.
- Your Reelgood test case is in `tests/cases` (cleaned: header removed, Bagdad restored). There's a headless-Chrome
  test of a Reelgood-style page: 80 titles over Load More pages, read from the API answers, with one off the
  watchlist left out.
- 4 new tests (325 in all).

### Installer 1.40.3
- Carries app 1.40.2.

## installer v1.40.2 / app v1.40.1 — 2026-12-27 — Reelgood pages, recorder hides your IP

### App 1.40.1
- **Reelgood reads its real pages**, from your network recording. The 1.40.0 addresses (`/watchlist`,
  `/tracking/seen`) were guesses that don't exist.
  - Reelgood keeps one watchlist page per type: movies on `/userlist/want-to-see`, shows on `/userlist/tracking`.
    A Movies list reads the first and a TV list the second (adapter `url_by_media`).
  - Both pages load 35 more titles as they scroll, so the reader now scrolls to the end.
  - Sessions → Debug offers `watchlist` (movies) and `tracking` (shows).
  - The Seen list address (`/userlist/seen`) is still a guess: the recording didn't open it.
- **Network recorder: public IP addresses removed.** The recording kept your public IP in two places: Reelgood's
  `checkip` answer and the base64 analytics bodies (`data=...`), which the cleaner couldn't read.
  - Public IPv4 and IPv6 addresses are now replaced with `[ip]` everywhere, and so are values under keys such as `ip`
    or `user_ip`. LAN, link-local and loopback addresses stay.
  - Base64 form bodies are decoded and cleaned like JSON (tokens, IPs, emails), or dropped if they can't be decoded.
  - Test cases use the same cleaner, so they get this too.
- 3 new tests (322 in all).

### Installer 1.40.2
- Carries app 1.40.1.

## installer v1.40.1 / app v1.40.0 — 2026-12-27 — daily backup without cron

### Installer 1.40.1
- **Daily backup on hosts without cron**: `BACKUP_SCHEDULE` now sets up a systemd timer
  (`plex-listsync-backup.timer` + `.service`) when the host has no cron. Before, it wrote a cron entry that never
  ran. The timer runs the same `--scheduled-backup`, so the app still shows the last backup and alerts on a failed
  one. `Persistent=true` means a backup missed while the host was off runs at the next boot.
- **Better cron detection**: cron, crond, cronie or busybox crond on the PATH, in an sbin folder, or as a systemd unit.
  If cron is installed but not running, the warning says so.
- Only one scheduler at a time: if cron is installed later, the next `--apply` switches back to the cron entry and
  removes the timer. `BACKUP_SCHEDULE=off` and uninstall remove whichever is in place.
- 2 new self-tests (52 in all).

## installer v1.40.0 / app v1.40.0 — 2026-12-27 — Phase D: public sources, JustWatch and Reelgood watchlists

### App 1.40.0
- **JustWatch and Reelgood watchlists**: a new list source, *JustWatch or Reelgood watchlist / seen list*.
  - Your own **Watchlist** or **Seen list**, read in the built-in browser with that site's session: both sites are
    in Sessions → Add a service... (named, but never treated as a streaming provider).
  - Or a list's **share link**, read without a session. It must be an `https` address on the site itself. Share-link
    reads don't touch the site's session status.
  - Movie or show comes from each title's link (`/movie/`, `/tv-show/`, `/show/`); the list's region goes into
    JustWatch's addresses.
  - First versions from the sites' public link formats: Sessions → Debug (with a new **share link...** choice for
    share links) saves a test case to confirm or tune them.
- **Seen lists count as watched**: Profiles → Also count as watched → *JustWatch Seen list* / *Reelgood Seen list*
  (off by default). Movies and shows, matched by title and, where the site's link says it, by type. Plan names the
  site.
- **Dashboard → Check public sources**:
  - Reads Netflix's Top 10 (global movies and TV, your region's TV) and, for each of My services, JustWatch popular,
    new arrivals (3 days) and leaving soon (7 days).
  - Each check shows OK or the error, the count, a few titles and the site's own page.
  - The answers are saved as a `public` test case (the Netflix file trimmed to the latest week). `tests/test_cases.py`
    replays every public case through the current parsers.
- **FlixPatrol removed**: it blocks automated reads. Saved lists using it are converted on load to the service's Top
  10 (Netflix's own; others from JustWatch popularity). The log names each converted list. A service's Top 10 no
  longer falls back to FlixPatrol: when JustWatch fails, the error says so.
- The JustWatch and Netflix readers now keep their parsers separate from their requests (`parse_justwatch`,
  `streaming.parse_jw_day`, `streaming.jw_package`), so saved answers can be replayed. Reads work as before.
- 11 new tests (319 in all). A hand-built public case in Netflix's and JustWatch's answer formats is seeded until a
  real one arrives.

### Installer 1.40.0
- Carries app 1.40.0.

## installer v1.39.0 / app v1.39.0 — 2026-12-27 — test cases from real reads

### App 1.39.0
- **Sessions → Debug → Download test case**: the page as the reader saw it (cleaned: no scripts, styles or picture
  data, unused attributes removed), the reader's settings and what it found, as one file.
- **Dashboard → Save Plex answers as a test case**: what Plex last sent for Plex List screens and online watch state
  (online answers are now kept as Plex sent them, not just described).
- Cases are redacted before saving: tokens, cookies, keys, every secret in Settings, e-mail addresses, the service's
  profile name and the names in Profiles. The last 30 are kept in `cases/`.
- **Regression tests from them**: `app/tests/cases` holds the cases sent in; every test run replays each one through
  the current code (streaming pages through the same page reader in a headless browser; Plex answers through the
  same parsers) and fails if the result changes. The first case is Plex's real answer for Andor.
- The page reader's clean-up step is now its own function (`browser.finish`), and the Plex List page parser
  (`listout.ids_of_page`), so tests can call them; reads work as before.
- Roadmap: Phase E done; "Mark watched on every Plex server you can reach" added at the end, only if Plex's own
  sync isn't enough.
- 5 new tests (308 in all), including a live page saved as a case and replayed to the same titles.

### Installer 1.39.0
- Carries app 1.39.0.

## installer v1.38.0 / app v1.38.0 — 2026-12-27 — Search

### App 1.38.0
- **Search** tab, and a search box at the top of every page (Enter): any title by name (and year: `Dune 2021`,
  `Heat (1995)`), or by a TMDb, IMDb, TVDB, Trakt or Plex link or id; several on separate lines.
- **Where it is**, per result: your server (watched by you), watched on Plex online, each person's watchlist,
  title sets, Plex Lists and their "- Removed", Plex Lists for later, your services, "to remove on the service".
- **Actions** on ticked results, for a chosen person: Add to watchlist, Take off watchlist (backup first), Add to a
  title set, Add to a Plex List, Mark watched / unwatched (you; with apply now), and **Request in Seerr** (new:
  requests as the person's Seerr user, journaled, Undo deletes the requests). Links and the hover card as
  everywhere.
- Task list labels for Mark watched from Full lists and Search now say "Mark watched (you)" rather than
  "Watchlist: mark watched".
- 3 new tests (303 in all), which also caught title sets not being looked into; the page, top box and every action
  checked in a headless browser.

### Installer 1.38.0
- Carries app 1.38.0.

## installer v1.37.0 / app v1.37.0 — 2026-12-27 — mirror mode for watchlists

### App 1.37.0
- **mirror** (Lists → Edit → Outputs, with watchlist adds): a title this list put on a person's watchlist comes off
  once it's no longer on the list (it left Netflix My List, fell out of a Top 10). Never titles added by hand or by
  another list, and not while another list that adds to the same watchlist still has the title (that list's titles
  from this run, or its last read). A title that comes off is added again if it returns. Off by default.
- Safety: a backup of the watchlist first; Plan shows what would come off; one journal entry per list and person,
  and Undo puts titles back; nothing comes off when the list's read is empty or looks short (more than 20 titles
  and more than half of this list's watchlist titles gone at once; the run says so); at most **Watchlist mirror**
  titles per run (Kometa & schedule, default 25).
- Lists in curated watchlist mode already do this for their own titles; the option is dimmed there.
- Watchlist adds now record the list's id as well as its name, so renaming a list keeps its titles; older adds
  are matched by the list's name.
- Edit selected can turn mirror on or off for many lists at once.
- 10 new tests (299 in all); the editor setting and limit checked in a headless browser.

### Installer 1.37.0
- Carries app 1.37.0.

## installer v1.36.3 / app v1.36.3 — 2026-12-27 — a show marked watched online counts as watched

### App 1.36.3
- **Fixed:** a show marked watched on Plex online (not on your server) still read as unwatched. Plex online keeps
  it as the number of episodes watched alone, with no view count and no total (for Andor, marked watched:
  `<UserState type="show" viewedLeafCount="30">`, from the 1.36.2 log). A show now counts as watched online once
  that number reaches the episodes aired so far by TMDb, Specials left out; a new episode makes it unwatched again.
- TMDb's cached show details now include the number of aired episodes (read once more for shows cached before).
- Mark watched's "already watched" check and its read-back use the same rule, so the log says "Plex online
  confirms it" for shows too.
- 5 new tests built from that answer (290 in all).

### Installer 1.36.3
- Carries app 1.36.3.

## installer v1.36.2 / app v1.36.2 — 2026-12-27 — online watch state: both Plex services, and what Plex answered

### App 1.36.2
- Titles marked watched online still didn't move (shows, from Full lists). The read found no watch state and,
  as in 1.36.1, treated that as "not watched" without saying so. Now:
  - both Plex services that can hold it are asked: metadata.provider.plex.tv (userState) and, for the titles it
    has no state for, discover.provider.plex.tv (the details with includeUserState, as the watchlist read gets it);
  - a show counts as watched from a view count, the state "complete", or every episode watched
    (viewedLeafCount = leafCount);
  - **what Plex answered is shown**: Mark watched says, per title, "Plex online confirms it", or what each service
    sent back; Sync Plex Lists logs how many titles not on your server were read and how many are watched; the
    answers are kept in `online-state-sample.json` and included in the Debug report;
  - when no service gives a state and one of them fails, the run says Plex online couldn't be read (it used to
    count everything as unwatched).
- 4 new tests (285 in all).

### Installer 1.36.2
- Carries app 1.36.2.

## installer v1.36.1 / app v1.36.1 — 2026-12-27 — titles marked watched on Plex online are seen as watched

### App 1.36.1
- **Fixed:** titles marked watched on Plex online were never seen as watched, so they didn't move to "- Removed"
  (1.35.0) and Full lists' Watched column stayed blank (1.36.0). The marks themselves were made; reading them back
  asked the wrong Plex service (Discover's title details, which carry no watch state), and every title came back
  unwatched without an error. Online watch state is now read where Plex keeps it,
  `metadata.provider.plex.tv/.../userState` (what plexapi reads). A show marked watched online (state "complete")
  counts as watched.
- Several titles are asked per request; if Plex doesn't answer for some, they're asked one at a time.
- Mark watched / unwatched now reads each title back after marking it and says in the live log whether Plex online
  confirms it.
- The tests now stand in for that service as Plex answers (1 new test, 281 in all).

### Installer 1.36.1
- Carries app 1.36.1.

## installer v1.36.0 / app v1.36.0 — 2026-12-27 — Mark watched / unwatched in Full lists

### App 1.36.0
- **Full lists → Mark watched / Mark unwatched** for the ticked titles, for you (the owner): on Plex online and, for
  titles in your libraries, on your server. Titles not matched to Plex yet are found in Plex's catalogue first.
  Titles already in that state are left alone.
- **apply now** (ticked by default): the titles come off your watchlist straight away (when Take them off this
  watchlist is on for you) and move to or from "- Removed" on the Plex Lists they're on (Sync Plex Lists is queued
  for just those lists). Without it, both follow on the next run.
- One journal entry; Undo reverses the marks (Mark unwatched is undone by marking them watched again).
- **Watched column and filter** in Full lists: yours, from your server or Plex online; "?" for titles not matched
  to Plex yet. Read in batches and kept for 5 minutes; read again after you mark something.
- The library read keeps each movie's TMDb id (used by the Watched column).
- 6 new tests (280 in all); the column, filter and buttons checked in a headless browser.

### Installer 1.36.0
- Carries app 1.36.0.

## installer v1.35.0 / app v1.35.0 — 2026-12-27 — watched on Plex online moves a title to "- Removed"

### App 1.35.0
- **Plex Lists count titles marked watched on Plex online**, not only titles watched on your server: a title that
  isn't on your server moves to "- Removed" once you've marked it watched (plex-listsync's Mark watched, or Plex's own
  app or website), and back when you mark it unwatched. Only your own (the owner's) watching counts, as before.
- A show watched online counts as unwatched again once an episode airs after your last online view (TMDb's latest
  aired episode), the same rule as shows on your server.
- On your server, the server's watch state decides, as before.
- Online watch state is read in batches of 20 titles per Plex List (a 400-title list: about 20 requests). If Plex
  online can't be read, the run says so and only your server's watch state counts that run.
- Plan shows these moves too.
- 5 new tests (274 in all).

### Installer 1.35.0
- Carries app 1.35.0.

## installer v1.34.0 / app v1.34.0 — 2026-12-27 — choose what each "- Removed" list keeps

### App 1.34.0
- **"- Removed" keeps** (Lists → Edit → Outputs → Plex List): per list, **every title that left** (as before, the
  default), **titles that left in the last N days**, or **nothing** (no Removed list: a title that leaves the source
  or is watched just comes off the Plex List). Meant for lists that change daily, like a Top 10 or trending, whose
  Removed list would otherwise grow every day.
- A title past the limit comes off the Removed list but is still remembered: it moves back to the main list if it
  returns to the source (unwatched), and a watched one isn't added again.
- Switching an existing list to "nothing" or a number of days takes the older titles off its Removed list on the
  next run. It's in the journal, and Undo puts them back.
- The Plex Lists page shows the setting and how many older titles are remembered but off the list.
- A Plex List made from several lists (one per source) uses the first list's setting. Edit selected can set it for
  many lists at once.
- Roadmap: **Search** added (any title by name or id, where it already is, and every single-title action on the
  results).
- 4 new tests (269 in all); the editor setting checked in a headless browser.

### Installer 1.34.0
- Carries app 1.34.0.

## installer v1.33.0 / app v1.33.0 — 2026-12-26 — the watchlist's Move goes to any of your lists

### App 1.33.0
- **Watchlists → Move to...** (was "Move to Plex List...") now offers every list you can move to, not only this
  person's Plex Lists: any **title set**, **another person's Plex List for later**, and **another person's
  watchlist**, besides this person's Plex Lists (Watch later, their own lists, a new one, or a pasted link).
- **Move or Copy** in the same dialog. Move: a backup of the watchlist first, a title comes off only once it's on
  the other list (added or already there), and lists won't add it back. Copy: the watchlist keeps it.
- One journal entry covers both halves; Undo puts titles back on the watchlist and takes them off the other list.
- A title without a TMDb id can still go to a Plex List (by its Plex id), but not to a title set or another watchlist;
  the log says so and it stays on the watchlist.
- 12 new tests (265 in all); the dialog's four paths checked in a headless browser.

### Installer 1.33.0
- Carries app 1.33.0.

## installer v1.32.1 / app v1.32.1 — 2026-12-21 — the hover card's links can be clicked

### App 1.32.1
- **Fixed:** the hover card closed as soon as the pointer left the title, so its TMDb, IMDb and Trakt links couldn't
  be reached. The card was still set to let the pointer pass through it (from when it only showed details), so it
  never noticed the pointer arriving. It now stays open while the pointer is on it and closes when it leaves.
  Checked in a headless browser with real pointer moves from the title to a link.

### Installer 1.32.1
- Carries app 1.32.1.

## installer v1.32.0 / app v1.32.0 — 2026-12-21 — Move / Copy between your own lists; TMDb, IMDb and Trakt links

### App 1.32.0
- **Move to... / Copy to...** (Full lists, on a title set or a Plex List for later): send the ticked titles to
  another title set, any person's Plex List for later, or any person's watchlist. Move adds to the target first and
  takes a title off this list only once it's there (added, or already there), so a title Plex can't find stays put.
  Copy leaves the titles here too. One journal entry covers both halves ("Moved from title set 'A' to Plex List 'B'"),
  and Undo puts titles back on the first list and takes them off the second. Titles moved to a watchlist show
  "from <list>" under Added by.
- Title set changes are now recorded in the journal when they come from Move or Copy, with Undo.
- **Click a title to open its TMDb page** (new tab), wherever its TMDb id is known: Full lists, Watchlists, Plex
  Lists for later, title sets, search results (Add titles, Fix match), removed titles, To remove on the service, Plan
  and the change journal.
- **The hover card has TMDb, IMDb and Trakt links**, and stays open while the pointer is on it. IMDb ids come from
  TMDb's external ids (the card's TMDb details are read again once, then kept for a week as before).
- "Add to a Plex List" and Move/Copy to a Plex List share one code path (same matching and journal).
- 9 new tests (253 in all); Move/Copy, title clicks and card links checked in a headless browser.

### Installer 1.32.0
- Carries app 1.32.0.

## installer v1.31.1 / app v1.31.1 — 2026-12-21 — YouTube counts again in "is it on the service"

### App 1.31.1
- **Fixed: YouTube never showed as streaming.** Each service used only the first TMDb provider whose name matched,
  and for YouTube that was "YouTube", which TMDb lists only for rent or buy. YouTube's free-with-ads films are listed
  as "YouTube Free" and its Originals as "YouTube Premium", so My services, Full lists' "on my services", the
  "is it on the service" match check and YouTube's Top rated / Filtered / New lists found nothing.
- **Every TMDb provider of a service counts now**, not only the first. This also picks up "Netflix Standard with
  Ads", Peacock Premium Plus, Paramount+ Essential/Premium, Max Amazon Channel and Fandango at Home Free where your
  region has them. Discover lists ask TMDb for any of them (`with_watch_providers=a|b`).
- **Override TMDb** (Sessions → Services → Show service IDs) takes several IDs separated by commas; an existing
  single-number override keeps working.
- 1 new test (244 in all).

### Installer 1.31.1
- Carries app 1.31.1.

## installer v1.31.0 / app v1.31.0 — 2026-12-20 — watched on Trakt or Netflix counts for the watchlist cleanup

### App 1.31.0
- **Also count as watched** (Profiles → Watched titles), per person, besides Plex:
  - **Trakt history**, on once the person's Trakt is authorized (Younify fills it from Prime Video, Hulu, Disney+,
    Apple TV+ and the rest). A movie counts once Trakt has it as watched. A show counts once every episode aired so
    far is watched on Trakt (Trakt's show progress, Specials not counted), so a new episode makes it unwatched again
    by itself. Show progress is asked only for watchlist shows Trakt has plays for.
  - **Netflix viewing activity** (movies), off by default, read with your Netflix session (the Netflix profile the
    session is signed in to). Rows naming a season, part, chapter or episode are TV and don't count, because the
    page doesn't say how many episodes a show has. It lists anything played, even briefly, which is why it's off
    unless you turn it on. Matched by title, editions ignored ("The Irishman" = "Irishman (Director's Cut)").
- Plan now says where each title was watched: "would come off: Heat (Trakt), The Irishman (Netflix), Dune (Plex)";
  the run log gives the full reason ("every aired episode watched on Trakt (20/20), last on 2026-11-30").
- The **Watchlists** page marks these titles watched with a Trakt or Netflix chip (hover for why), from the last
  run's read, so opening the page never starts the browser.
- A source that can't be read (Trakt down, no Netflix session) is reported, and its last good read is used, or it
  isn't counted that run. Reads are kept in `watched-history.json`; Plan reuses one younger than 6 hours.
- 9 new tests (243 in all); profile options checked in a headless browser.

### Installer 1.31.0
- Carries app 1.31.0. No new settings.

## installer v1.30.1 / app v1.30.1 — 2026-12-17 — mail alerts work with logins that aren't addresses (Scaleway)

### App 1.30.1
- **Fixed:** with From empty, mail was sent from the login. Some providers' logins aren't mail addresses (Scaleway
  Transactional Email's is the Project ID), so the server refused the message. From now falls back to the login
  only when the login is an address; otherwise the settings check asks for a From address.
- **Clearer mail errors:** the test and alerts now say what the server refused and quote its reply, for example
  "the server refused the From address (it must be one you're allowed to send from): 553 ..." or "the server refused
  the login (check the user and password): 535 ...". TLS mismatches and timeouts name the likely cause.
- README: settings for Scaleway Transactional Email. 1 new test (234 in all).

### Installer 1.30.1
- Carries app 1.30.1.

## installer v1.30.0 / app v1.30.0 — 2026-12-17 — alerts by syslog and by mail (SMTP)

### App 1.30.0
- **Syslog** (Kometa & schedule → Alerts): send alerts to a syslog server over UDP, TCP or TLS (certificate check
  can be turned off), in RFC 5424 or RFC 3164 (BSD) format, with facility `user`, `daemon` or `local0`-`local7`.
  One line per message, tag `plex-listsync`; severity `err` for failed runs, sign-ins and backups, `warning` for
  short reads and held-back titles, `info` for the summary. TCP uses octet counting for RFC 5424 and newline framing
  for RFC 3164.
- **Mail (SMTP)**: STARTTLS, SSL/TLS or no encryption; with a login or without one (a relay that accepts mail from
  your LAN). Several To addresses; From defaults to the login. The password is stored encrypted and never sent back
  to the page.
- Apprise, syslog and mail can be used together; a message goes to all of them. One failing doesn't stop the
  others, and **Send a test message** shows each channel's result (for example "syslog: sent", "mail: bad login").
- The test now uses the whole Alerts section as it is on the page, so it can be tried before saving.
- Choosing a protocol or security setting moves the port to its standard one (514/6514, 25/587/465) unless you set
  your own.
- Settings checks: a channel that's on needs a server; mail needs a To address; addresses and ports are checked.
- 6 new tests against real local listeners (UDP and TCP syslog, SMTP with and without a login, a wrong password, one
  channel down); 233 in all. Checked in a headless browser.

### Installer 1.30.0
- Carries app 1.30.0. No new settings.

## installer v1.29.0 / app v1.29.0 — 2026-12-16 — running unattended: alerts, sign-in checks, daily summary, daily backups

### App 1.29.0
- **Alerts** (Kometa & schedule → Alerts): messages through Apprise (ntfy, Discord, Telegram, Pushover, Gotify,
  email and many more) when a scheduled run has errors, a list read comes back short (last good titles kept), titles
  are held back by the request-loop guard, a streaming sign-in stops working, or a scheduled backup fails. Each kind
  can be turned off. The same problem isn't sent twice within 24 hours. Manual runs don't send alerts (you're
  watching them). **Send a test message** tries the URLs in the box before you save them. The URLs are stored
  encrypted and never sent back to the page.
- **Daily sign-in check** (default 07:30): every added streaming service is read once (queued, shown in Tasks); one
  that stopped working, or whose sign-in expires within 3 days, sends an alert.
- **Daily summary** (default 08:00): runs and failures in the last day, journal changes, sign-ins that failed, the
  last backup, Plex List titles without a match, and titles waiting in "To remove on the service".
- **Last backup** is shown under Alerts, from the installer's daily backup.
- Apprise 2.4.0 added to the image. 6 new tests (227 in all); Alerts checked in a headless browser.

### Installer 1.29.0
- **`BACKUP_SCHEDULE`** (default `03:17`, or `off`): a daily backup from `/etc/cron.d/plex-listsync-backup`, in
  `BACKUP_FORMAT` (host, or portable with `BACKUP_PASSPHRASE_FILE`), pruned to `BACKUP_KEEP`. The result goes to
  the app (Last backup, and an alert when one fails). `--apply` warns when portable has no passphrase file, or when
  no cron daemon is installed. Uninstall removes the cron file.
- New `--scheduled-backup` action (what cron runs). 2 new self-tests (50 in all).
- Roadmap: "Remove titles from the streaming services themselves" dropped; the manual "To remove on the service"
  list stays.

## installer v1.28.0 / app v1.28.0 — 2026-12-16 — paste many, check, then add; Add titles on Watchlists

### App 1.28.0
- **Watchlists → Add titles...**: the same dialog as a Plex List for later's: search TMDb or paste many, tick, and add
  to the person's watchlist (or send the ticked ones to a Plex List or title set). Recorded and undoable.
- **Add many at once** in all three places (a Plex List for later, a title set, a watchlist): pasted titles or IDs
  are looked up and shown as ticked results with poster and year, in the pasted order. Untick any wrong match, then
  add. (A title set's paste used to add straight away.)
- New page test: every element the page's script looks up must exist in the page. It would have caught a renamed
  element during this change before it shipped.
- 2 new tests (221 in all); checked in a headless browser too.

## installer v1.27.0 / app v1.27.0 — 2026-12-16 — tick several search results; add them to a watchlist

### App 1.27.0
- **Multi-add in the searches** (a title set's **Edit titles...** and a Plex List for later's **Add titles...**):
  tick several results (or Tick all) and add them in one go: to this set / this Plex List, **to a person's
  watchlist** (pick the person), to another Plex List, or to a title set.
- **Add to a person's watchlist** from a search: recorded and undoable; Added by shows "added in plex-listsync", and
  a list run won't add them again.
- 1 new test (219 in all); checked in a headless browser too.

## installer v1.26.0 / app v1.26.0 — 2026-12-16 — add to your Plex Lists without a Lists entry

### App 1.26.0
- **Add to a Plex List...** (a copy, not a move) on **Watchlists**, **Full lists** (any list) and **Plex Lists for
  later**: the ticked titles go onto Watch later, any of the person's own Plex Lists, a new one, or a pasted link.
  The watchlist keeps them. A title that only has a TMDb id is found in Plex's catalogue first. Recorded and
  undoable; the list is offered as a list for later from then on.
- **Add titles...** on a Plex List for later's full list: search TMDb and **Add** straight onto the list.
- Move and Add share one dialog, so the list picker is the same everywhere.
- **Fixed:** Move back and Take off on Full lists (1.25.0) showed an error after starting the job (they worked).
  A page test now catches that pattern.
- Roadmap: removing titles from the streaming services themselves is on the open-problems list.
- 2 new tests (218 in all); checked in a headless browser too.

## installer v1.25.1 / app v1.25.1 — 2026-12-16 — fixes: Full lists HTTP 500; old images piled up

### Installer 1.25.1
- **Fixed: old plex-listsync images weren't removed.** Each build tags its images with the version
  (plex-listsync:1.24.1, plex-listsync-browser:1.24.1, about 1.7 GB a version), and the cleanup only removed untagged
  ones, so they piled up (10 versions, 13 GB on your host). After each build, and from the cleanup menu (K → 1) and
  `--prune-images`, every image this installer labelled is removed except the current version's and any image a
  container still uses. Other projects' images are never touched. 1 new self-test (48).
- Docker's build cache (about 15 GB reclaimable on your host) is shared by every project, so it's still your call:
  K → 2 removes what's older than 7 days.

### App 1.25.1
- **Fixed: HTTP 500 on Full lists** once a Plex List for later existed (1.25.0): the check for "is this a streaming
  My List" read the first list of every full list, and a list for later has none. It affected every full list, not
  only Watch later. 1 new check in the tests (216).

## installer v1.25.0 / app v1.25.0 — 2026-12-16 — Plex Lists for later in Full lists, Plex Lists and as a source

### App 1.25.0
- **Full lists:** every Plex List for later is a full list of its own ("… (for later, person)"), read from Plex as
  it is now, with the usual columns (in library, streaming on, on the watchlist, picked). Tools: **Move back to
  watchlist**, **Take off the list** (new: off the list without going back on the watchlist; recorded, undoable),
  Add to a title set, Add to watchlist.
- **A list source:** "A Plex List for later". A Movies list takes its movies and a TV list its shows, read from Plex
  on each run in the list's order, so a list for later can become a collection, playlist or Plex List like any other.
  A list that uses it shares its full list (with the same tools).
- **Plex Lists page:** a "Plex Lists for later" section with everyone's lists: titles (as last read), a link to Plex,
  what was moved there and back, Full list, Forget.
- 1 new test (216 in all); checked in a headless browser too.

## installer v1.24.1 / app v1.24.1 — 2026-12-16 — fix: only the first 15 titles of a Plex List were read

### App 1.24.1
- **Fixed: Plex Lists for later showed only 15 titles**, so only those could be moved back. Plex sends a list's
  later pages with the titles under "content" (your Diagnostics: "next page sample: top keys ['content',
  'pagination']"); plex-listsync looked for "list"/"items", saw an empty page and stopped. Every page is read now.
- The same reader checks the **order of your synced Plex Lists**, which said "not checked: Plex showed 15 of 440
  titles". Those are now read in full, so the next sync puts long lists such as Netflix (440) in the service's order
  the first time (moves go in batches, within Plex's rate limit; if Plex stops it, the rest follow next run), and
  puts back any title that was taken off a synced list by hand.
- 1 new test (215 in all); the test's stand-in for Plex now sends later pages the way Plex does. On 1.24.0 it reads
  15 of 40.

## installer v1.24.0 / app v1.24.0 — 2026-12-16 — request-loop guard

### App 1.24.0
- **Request-loop guard.** Overseerr/Jellyseerr can auto-request everything on a person's Plex watchlist, so each
  title plex-listsync adds there becomes a request and a download. plex-listsync now reads that from Seerr for each
  watchlist person: the auto-request permission (or admin, which implies it) **and** the person's own
  watchlistSyncMovies / watchlistSyncTv switch, per type.
- A run adds **at most 3 per type** to such a watchlist (Kometa & schedule → "Adds to a watchlist Seerr
  auto-requests"; 0 = none). The rest are held back and listed in the run. A profile's **Seerr auto-requests:
  Wanted** lifts the limit for that person. Normal and curated watchlists alike.
- The **list editor** warns under the watchlist people, **Profiles** show what Seerr does for each person, and
  **Plan** notes each auto-requesting watchlist. Without Seerr connected nothing changes.
- 3 new tests (214 in all).

## installer v1.23.0 / app v1.23.0 — 2026-12-16 — the Move picker shows your own Plex Lists

### App 1.23.0
- **Move to Plex List... lists the person's own Plex Lists.** They're read from their Plex profile's lists page
  (`/u/<user>/lists`), the same way plex-listsync already opens a list, so no capture was needed. Lists that
  plex-listsync keeps in step with a source are shown but can't be picked. Used-before lists, New and Paste a link
  are still there.
- If Plex's lists page has a layout plex-listsync doesn't read yet, the picker says so, and **Diagnostics** has a
  new section "Your own Plex Lists" with a cleaned sample of the page to fix it from.
- **Network recorder** keeps Plex's own page payloads for list pages and "Add to List" (cleaned of tokens, emails
  and cookies), so a capture can show them if they're ever needed.
- 1 new test (211 in all).

## installer v1.22.3 / app v1.22.3 — 2026-12-16 — special and extended editions go on Plex Lists

### App 1.22.3
- **Fixed: Aliens (Special Edition), Ghostbusters (2016) Extended Edition and Alien3 (Special Edition) didn't go on
  the Movies Anywhere Plex List.** They matched on TMDb, but Plex's catalogue was searched with the service's own
  name, and it has no entry for most editions. The search now tries the service's name first, then the name without
  the edition label ("Aliens"), and a "³" compares as "3" ("Alien³"). The year still has to agree.
- Titles Plex couldn't find before are searched again on the next run instead of waiting a week.
- 1 new test (210 in all).

## installer v1.22.2 / app v1.22.2 — 2026-12-16 — fix: Plex List changes were empty in the change journal

### App 1.22.2
- **Fixed: expanding a Plex List change in Plan & changes → Change journal showed nothing.** Plex List changes are
  kept as add/remove steps, which the page didn't know how to show. Each title now gets one line: `+ added`,
  `-> to '… - Removed'`, `<- back from '… - Removed'`, `-> straight to '… - Removed'` (watched), or taken off; and
  lists the run made. Works for entries already in the journal too.
- 1 new test (209 in all).

## installer v1.22.1 / app v1.22.1 — 2026-12-16 — fix: running one list emptied the other half of its Plex List

### App 1.22.1
- **Fixed: running or testing one list of a Movies + TV pair moved the other list's titles to "- Removed".**
  Running only Shudder - TV moved Red Snow and Unholy Night (Shudder - Movies) to Removed as "left Shudder - TV",
  and running Shudder - Movies did the same to the shows. The combined Plex List was built from only the lists in
  that run. Now every enabled list that shares the Plex List is included, and a list that wasn't run keeps its last
  good titles. Plan uses the same rule.
- Your Shudder titles move back by themselves on the next run that includes Shudder (they're "back on the source").
- 1 new test (208 in all); it fails on 1.22.0 exactly as your log did.

## installer v1.22.0 / app v1.22.0 — 2026-12-16 — Kometa 2.5.5, no more Kometa config warnings

### Installer 1.22.0
- **Kometa 2.5.5** is the pinned image (checked with `dev/kometa-compat/run.sh v2.5.5`). Its notes list no
  config changes; the one breaking change is that 32-bit ARM images are no longer made, so a 32-bit ARM host stays
  on 2.5.4. 2.5.5 also keeps a collection's titles when a builder fails to fetch.
- An install still on the earlier default (2.5.4) moves to 2.5.5 on the next apply. **KOMETA_FOLLOW_DEFAULT=no**
  keeps your pin; a pin you chose that was never a default is never moved. 3 new self-tests (47).

### App 1.22.0
- **Fixed: Kometa's "Path does not exist: /config/assets" warning**: the folder is made with the config.
- **The ~25 "settings sub-attribute ... not found using ... as default" warnings are gone**: Kometa's own defaults
  are written into the config, so nothing changes in what it does. The next Test rebuilds once (the config changed).
- Noted for later: special/extended editions (Aliens Special Edition, Ghostbusters 2016 Extended, Alien3 Special
  Edition) don't go on Plex Lists.
- 1 new test (207 in all).

## installer v1.21.2 / app v1.21.2 — 2026-12-15 — "Back to the Future II" matches "Part II"

### App 1.21.2
- **Fixed: Movies Anywhere's "Back to the Future II" and "III" weren't found.** TMDb names them "Back to the Future
  Part II" / "Part III"; matching now ignores "Part" before a closing sequel number ("Back to the Future" still
  doesn't match "Part II").
- Confirmed with your Debug read: 1.21.1's panel scrolling reads all 134 Movies Anywhere titles (30 before).
- 1 new test (206 in all).

## installer v1.21.1 / app v1.21.1 — 2026-12-15 — stable reads: no flipping matches, no short reads

### App 1.21.1
- **Fixed: The Day of the Jackal (2024) "left Peacock".** It was still on My Stuff. Most likely a read missed the
  tile's "1 Season" label; the name then matched the 1973 film (more TMDb votes, a Universal title likely on Peacock
  too), the series dropped out of Peacock - TV and was moved to "- Removed". Now a title read by name from a service
  **keeps the match it got the first time** (movie or show, and which one). The service's own label still wins, and
  a manual fix always wins (fixing a title also forgets its remembered match).
- **Short reads keep the last good titles.** A list of 20+ titles that suddenly reads as less than half is treated
  as a page that didn't finish loading: the run logs it, keeps the last good titles, and accepts the smaller list
  only when the next read agrees. Plex Lists already had a guard; this protects collections and watchlists too.
- **Movies Anywhere:** your Debug read got 30 of the 134 movies the page says you have. The reader now checks the
  page's own count ("134 Movies") and treats a read of under 90% as short, and it also scrolls a grid that scrolls
  inside its own panel instead of the page.
- 5 new tests (205 in all).

## installer v1.21.0 / app v1.21.0 — 2026-12-14 — shows still getting new seasons come back

### App 1.21.0
- **A watched show that gets a new episode counts as not watched again.** "New" means it aired anywhere: TMDb's
  latest aired episode is later than the one that was latest when the person finished the show (not only once the
  episodes are on your server). Kept per person; TMDb's answer is cached for 12 hours.
- **Plex Lists:** such a show moves back from "- Removed" to the main list (while the source still lists it).
- **Watchlists ("take watched titles off"):** a show taken off for being watched goes **back on** when a new episode
  airs. Recorded in Plan & changes as added by "new season" (undoable), and Plan shows what would go back on. Until
  the person watches it again it doesn't count as watched (also for shows not on your server). Shows taken off
  before this version aren't put back (the latest episode then wasn't recorded).
- **Watchlists page:** such a show shows "new: S28E1 aired …" in the Watched column.
- Watching the new episodes on your server makes it watched again from then on.
- 4 new tests (200 in all).

## installer v1.20.0 / app v1.20.0 — 2026-12-14 — title sets: pick titles with a search, one set for Movies and TV

### App 1.20.0
- **New source: Hand-picked titles (a title set).** A named set of movies and shows you pick with a TMDb search
  (posters, years, Movie/TV), each kept with its TMDb ID, so there's no guessing from names.
- **One set feeds a Movies list and a TV list.** Each takes its own type, they show as one full list, and one edit
  changes both. **Make the TV list** / **Make the Movies list** copies the list for the other type.
- **Title set editor** (Lists → source **Hand-picked titles** → **Edit titles...**): search and **Add**; ↑ ↓ to order;
  × to remove; **Add many at once** (titles or IDs, looked up for you); rename; delete (not while a list uses it).
  Changes are saved at once and Full lists show them straight away; collections and Plex Lists follow on the next run.
- **Convert to a title set...** on a typed fixed list: looks the titles up once, makes the set and switches every
  list with the same text (its Movies/TV pair) to it.
- **Full lists**, for a title set's list: **Add titles...** and **Remove from the list**. Fix isn't offered there
  (remove the wrong one and add the right one).
- **Add to a title set...** from **Watchlists**, **Full lists** (any list) and **Plex Lists for later**: copies the
  ticked titles into a set, or a new one.
- Title sets live in the app's state, not in settings, so Save on the Lists page can't overwrite an edit made
  elsewhere. Checked in a headless browser as well as by tests. 5 new tests (196 in all).

## installer v1.19.2 / app v1.19.2 — 2026-12-14 — fix: the web page stopped working in 1.19.1

### App 1.19.2
- **Fixed: no tab worked and the version didn't show in 1.19.1.** The new help text for the fixed list had quote
  marks inside a quoted string, a syntax error that stopped the page's whole script.
- New test: the page's script is parsed on every test run (it fails on 1.19.1's page), so this can't ship again.

## installer v1.19.1 / app v1.19.1 — 2026-12-14 — fixed lists take titles; no more blank rows

### App 1.19.1
- **Fixed: blank titles from a fixed ID list.** Titles found by IMDb/TVDb ID (or a bare TMDb number) kept their
  TMDb ID but not their name, so Full lists showed empty rows. They now get their name and year from TMDb.
- **Fixed: an ID of the other type** (The Boys in a Movies list) was reported as "not found on TMDb: (?)". It's
  now "is a TV show, skipped in this Movies list", like the other mixed lists.
- **"Fixed list of titles or IDs"** (was "Fixed list of TMDb / IMDb IDs"): one title per line, with an optional
  `(year)` and `[movie]` / `[tv]`, e.g. `Violent Night 2`, `The Matrix (1999)`, `Dune [movie]`. IDs still work,
  as before, on lines of their own: `tt…`, `603`, `tvdb:81189`, and now `movie:603` / `tv:1399` to say which type
  a TMDb number is. The same text works for a Movies list and a TV list: each keeps its own type; a name without
  `[movie]`/`[tv]` goes to whichever is the better-known title. `#` starts a comment line. A film whose name is
  only a number is written with its year: `2012 (2009)`.
- Change: a line mixing IDs and words is now one title; TVDb IDs only go to TV lists.
- Run or Test the lists again to refresh their saved titles. 4 new tests (190 in all).

## installer v1.19.0 / app v1.19.0 — 2026-12-14 — move watchlist titles to a Plex List for later

### App 1.19.0
- **Move to Plex List...** (Watchlists page). Tick titles and move them off the watchlist onto a Plex List, as
  that person (Plex Home users with their own account). Pick a list you've moved titles to before, make a new one
  (private by default), or paste the watch.plex.tv link of another of their Plex Lists. Each title goes onto the
  list first and only comes off the watchlist once it's there. A backup of the watchlist is made first; it's
  recorded in Plan & changes and Undo puts things back. Lists won't add a moved title back to the watchlist.
- **Plex Lists for later** (below the watchlist): Show what's on one (titles added to it in Plex too), tick, and
  **Move back to watchlist**: back on the watchlist first, then off the list; recorded and undoable. Open on Plex;
  Forget this list (the list stays on Plex).
- Lists that plex-listsync keeps in step with a source can't be used for moves: a sync would take the titles off.
- Why the "Server owner's Plex watchlist (Kometa)" source can't have a Plex List output is now explained in the
  README (Kometa reads that watchlist, plex-listsync never sees the titles, and it would copy, not move).
- Only lists you've used here, made here or pasted are offered: plex-listsync can't yet list every Plex List on an
  account (that call hasn't been seen in a capture yet).
- 5 new tests (186 in all).

## installer v1.18.1 / app v1.18.1 — 2026-12-14 — fewer amber "Added by" titles

### App 1.18.1
- **Added by matches a title by its TMDb id too.** plex-listsync remembered each add by the Plex id it added.
  Plex sometimes puts the title on the watchlist under another id (it merges duplicate entries), so the app's own
  add showed in amber as "not recorded; added during a run". Now a title whose TMDb id matches an add from a list
  (same movie/show kind) shows that list. Adds from now on also remember their TMDb id and title; older adds are
  matched through the change journal, which already had them.
- **Diagnostics lists the amber titles that are left** (from the last time each watchlist was opened on the
  Watchlists page): Plex ids, TMDb/IMDb ids, when Plex says they were added, online views, and anything
  plex-listsync recorded about the same title name under another id. Send me that section if any remain.
- Note: Plex itself doesn't add titles on its own; its support page says it only *asks* to add a show after you
  start it on another streaming service from a Plex details page. Saying yes there shows in amber if it happens
  during a run.
- 3 new tests (181 in all).

## installer v1.18.0 / app v1.18.0 — 2026-12-14 — Mark as Watched, as each person

### App 1.18.0
- **Mark watched is Plex's own Mark as Watched.** The same call as the button in Plex's watchlist menu (from your
  capture: `PUT luma.plex.tv/api/action/metadata/<id>/watched`; Mark as Unwatched is the `DELETE`). It now works on
  **any profile's** watchlist and acts **as that person**: Plex Home users through their own account (PIN if set).
- **And on your server too** when the title is in your libraries, with that person's own watch state (their server
  token, not the owner's). A show: every episode.
- **Undo** marks the titles unwatched again, online and on the server, as the same person. Marks made with 1.17.0
  still undo as before (the owner, server only).
- **Watched titles off the watchlist use each person's own server watch state.** Before, only the owner was read
  on the server and everyone else used Plex's online state. Now every profile is read as themselves on your server;
  a title not on your server counts once it's marked watched on Plex. If a person can't be read on your server,
  their watchlist is left alone that run (shown as an error) rather than guessed.
- The Watchlists page's Watched column is that person's own state too.
- 4 new tests (178 in all).

## installer v1.17.0 / app v1.17.0 — 2026-12-14 — watched titles

### App 1.17.0
- **Added by tells you more (roadmap).** "by hand" only meant "plex-listsync has no record of adding it". Now:
  the list that added it; *not by plex-listsync* (by hand, the Plex apps or another tool); or *not recorded; added
  during a plex-listsync run* when Plex's "added" time falls inside a run (shown in amber; that's the case to send
  me). Filters for each. Hover a date for the time.
- **Mark watched (roadmap).** Watchlists page, your own watchlist: marks the ticked titles watched on your server
  (a show: every episode). Recorded; Undo marks them unwatched again.
- **Watched titles off the watchlist (roadmap item 4, Plex part).** Per profile, off by default: "Take them off
  this watchlist on each run", at most N per run (25). Any title on the watchlist, not only ones a list added.
  Watched = your watch state on your server (a show once every episode outside Specials is watched); for others,
  Plex's online watch state. Plan shows what would come off; backup first; recorded and undoable; a list won't add
  a title back once it's been taken off. Full runs only (not Test, Plan of some lists or Sync Plex Lists).
- 6 new tests (174 in all).

## installer v1.16.1 / app v1.16.1 — 2026-12-14 — Add profile picks a Plex user

### App 1.16.1
- **Add profile picks a person already on your Plex server** (it never created anything on Plex, but took any
  name). The list offers your Plex Home and shared users who don't have a profile yet; each disappears once added,
  as on Add session. "Someone else" still lets you type a Plex user name. The profile's Plex user (and, for a Plex
  Home user, its Home user) are filled in.
- "Show Plex users" is gone; the picker replaces it.

## installer v1.16.0 / app v1.16.0 — 2026-12-13 — reordering

### App 1.16.0
- **Reorder Lists, Sessions, Plex Lists and profiles (roadmap):** drag a row by its ⋮⋮ handle, or use ▲ ▼. Press
  Save to keep it.
  - Lists: runs go through the lists in this order (as before, now you choose it).
  - Sessions: the page's order (`streaming.sessions`).
  - Plex Lists: the tab's order, and the order a run syncs them in (`plex_list_order`; ones not placed yet follow,
    by title).
  - Profiles: the Profiles page and the profile pickers.
- 2 new tests (168 in all).

## installer v1.15.0 / app v1.15.0 — 2026-12-13 — Sessions page

### App 1.15.0
- **Sessions shows only the services you've added (roadmap).** **Add session** offers the services not on the page
  (saying which have a saved session); **Remove** takes one off the page (its saved session stays until Forget, and
  lists that read it keep working). Until you first add or remove one, the page shows the services with a saved
  session or used by a list. Kept in settings (`streaming.sessions`, in the page's order).
- **Sessions: select and test (roadmap).** Tick boxes, **Select all shown**, **Clear selection** and **Test
  selected**: each ticked session is tested in turn and its result shows in its row (titles read and the first
  few, or the error). **Stop after this one** stops before the next.
- Plex List order for long lists confirmed on a real run (1.14.0).
- 2 new tests (166 in all).

## installer v1.14.1 / app v1.14.1 — 2026-12-13 — wrong matches stay out of "- Removed"

### App 1.14.1
- **Fix: a fixed wrong match went to "- Removed".** A wrong match was only recognised when the right title was
  newly added in the same run; when the right title was already on a list (or came back from "- Removed"), the wrong
  one looked like a title that left the service. Now a title is a wrong match, taken off without going to
  "- Removed", when the service still lists that title (matched to another TMDb title) or you fixed it, or left it
  out, by hand.
- **Wrong matches already in "- Removed"** (moved there by earlier runs) are taken out of it on the next run or Sync
  Plex Lists. Each is logged as "wrong match: not moved to Removed" and is in the change journal.
- 4 new tests (164 in all).

## installer v1.14.0 / app v1.14.0 — 2026-12-13 — Plex List order for long lists

### App 1.14.0
- **Plex Lists over 15 titles are put in the source's order (roadmap).** Plex shows a list 15 titles at a time; the
  reader now follows the page's `nextUrl` (Plex's "custom-list" fragment) to read the whole list, then reorders it
  as it already did for short lists. Before, lists like a 440-title Netflix My List showed "order: not checked".
  It stops at a page with nothing new, or one it has already read.
- Diagnostics shows a sample of the second page too, in case Plex answers in a shape this version doesn't expect.
- 2 new tests (160 in all).

## installer v1.13.0 / app v1.13.0 — 2026-12-13 — select, edit several, faster Test

### App 1.13.0
- **Lists: tick boxes** (first column; the header box selects or clears all), **Select all shown**, **Clear
  selection**, and for the ticked lists: **Turn on**, **Turn off**, **Edit selected**, **Test selected**, **Plan
  selected**, **Run selected**.
- **Edit selected:** the list editor for several lists at once, everything but name, type and source. Fields where
  the lists differ show *(mixed)*; only what you change is applied to every ticked list. Ticking or unticking one
  person under "shared with" or "watchlists" adds or removes just that person.
- **Faster Test.** A Test dialog with two options: **Use the saved titles** (no read of the source: seconds instead
  of minutes for streaming lists) and **Run Kometa even if the collection already matches**. Without the second,
  Kometa is skipped when the collection already holds exactly the list's titles in its order, nothing Kometa is told
  has changed since it last built it, and no missing titles would go to Radarr/Sonarr. Kometa's last build of each
  list is remembered after every successful Kometa run.
- **Plex Lists tab:** tick boxes, **Select all shown**, **Clear selection**, **Sync selected**.
- 9 new tests (158 in all).

## installer v1.12.0 / app v1.12.0 — 2026-12-13 — task queue with cancel

### App 1.12.0
- **Task queue (roadmap).** Run now, Run without Kometa, Plan, Test, Sync Plex Lists, Undo, watchlist removes and
  restores, adding picks and scheduled runs wait their turn, one at a time in the order asked, instead of failing
  with "a run is already in progress". Asking for something already waiting or running doesn't add it twice.
- **Dashboard → Tasks:** the running task and its step, what's waiting (1st, 2nd... in line), the last 5 finished
  (done, failed with the reason, cancelled). The header shows "Running: ..." while anything runs. Starting something
  while another task runs says "queued: 2nd in line".
- **Cancel:** removes a waiting task, or stops the running one at its next safe point: between lists, between Plex
  List changes (never halfway through one), between steps, between undo changes. What it already changed stays in the
  change journal and can be undone. Recent runs shows *cancelled*.
- Plan, Undo and watchlist jobs now follow their own task to the end, instead of the first moment nothing ran.
- Debug and Sessions → Test aren't queued (they run at once and wait for the built-in browser).
- 8 new tests (149 in all).

### Kometa runner
- **Cancel during Kometa** asks the runner to stop Kometa (`run.stop`; checked every 5 seconds; TERM, then KILL
  after 10 seconds). Takes effect once the kometa container restarts with this version (the update does that).

### Roadmap
- Added: Sessions tick boxes with **Test selected**; and, last, a final privacy scrub of everything before
  publishing.

## installer v1.11.1 / app v1.11.1 — 2026-12-13 — LICENSE

- LICENSE: the copyright line is "netgeek1 & Claude (Anthropic)", without the domain. No code changes.

## installer v1.11.0 / app v1.11.0 — 2026-12-13 — one read per page, fewer readers

### App 1.11.0
- **Each streaming page is read once per run (roadmap).** A service's Movies and TV lists read the same page and used
  to read it twice (Netflix My List about 3 minutes each time). During a run the first read is kept and reused; the
  run log says so. Debug and Sessions → Test always read fresh.
- **Removed: The Roku Channel, Fandango at Home and YouTube session readers, and Prime Video purchases** (not
  needed). Those services keep charts and the "is it on the service" check.
- Test data and docs no longer carry details from a real setup (a host name, a Plex user name, a list id, a profile
  name); the roadmap's list of wrong matches is generic.
- 2 new tests (141 in all).

## installer v1.10.0 / app v1.10.0 — 2026-12-13 — disk space

### Installer 1.10.0
- **Fix: updates filled the disk.** Each build left the previous app and browser images behind untagged (about 1 GB
  per update); your Docker host ran out of space and saving a list failed with HTTP 500. Every build now removes this
  app's old untagged images (only images labelled by this installer; never one a container uses).
- **Low disk space banner:** the menu shows a red **LOW DISK SPACE** line when the data folder's, install folder's or
  Docker's disk has 10% or less free (`DISK_WARN_PCT=n` to change).
- **Menu K / `--cleanup`: disk use & cleanup.** Free space, the data folder's biggest parts, plex-listsync images,
  Docker's totals; then cleanup, safest first, each asking first: old plex-listsync images, Docker build cache over
  7 days, unused Docker images, stopped containers (the last three affect every project on the host).
  `--disk` (report only) and `--prune-images`.
- **Builds stop below 3 GB free** on Docker's disk, instead of failing part-way.
- The browser's disk cache is capped at 256 MB.
- 2 new self-tests.

### App 1.10.0
- **Web UI banner** at the top of every tab when the app's disk has 10% or less free, with the cleanup command
  (`LS_DISK_WARN_PCT` to change). The Dashboard status includes free space.
- **A full disk is a plain message**, "The disk is full, so nothing could be saved..." (HTTP 507), not an HTTP 500.
- 2 new tests (139 in all).

## installer v1.9.7 / app v1.9.7 — 2026-12-13 — Peacock reads My Stuff

### App 1.9.7
- **Fix: Peacock found My Stuff but read 0 titles.** Your 1.9.6 Debug showed the tiles aren't links: each is a
  `div role="link"` whose poster's alt text is the title, plus a "Presented by ..." logo. The reader now reads those
  tiles, ignores the logos, and takes movie or show from the card text ("• 1 Season" is a show, "• 2024" a movie,
  with its year).
- 0 new tests; the Peacock test page now matches the real one (137 in all).

## installer v1.9.6 / app v1.9.6 — 2026-12-13 — Peacock: picker after My Stuff, offer page

### App 1.9.6
- **Fix: Peacock shows "Who's watching?" only after the My Stuff click** (your second 1.9.4 Debug: address
  `/watch/profiles?return=/watch/my-stuff`). The profile picker is now looked for after every click, not only when
  the page opens; after picking, the reader goes on to My Stuff.
- **Fix: Peacock's "Get 1 year of Premium" page** (`/upgrade-now`, your first 1.9.4 Debug): its DISMISS is a link,
  not a button, so it wasn't pressed. Links with exactly those words are pressed too, never one leading to a
  checkout, plan, subscribe, upgrade or offer page. After Dismiss the list page opens again; if the offer comes back
  every time, the reader stays where Dismiss went and clicks through to My Stuff.
- Debug's steps line shows "picked profile '...'".
- 1 new test (137 in all; with Chrome).

## installer v1.9.5 / app v1.9.5 — 2026-12-13 — Peacock profile picker

### App 1.9.5
- **Fix: Peacock read nothing.** Your screenshot showed it stops at "Who's watching?". Peacock now picks the profile
  named in its Sessions row (the "profile (if asked)" box), as Netflix does. Without one, the error lists the
  profiles shown.
- Profile names are now found on other services' pickers too, not only Netflix's. The reader waits a few seconds for
  a picker to appear.
- 1 new test (136 in all; with Chrome).

## installer v1.9.4 / app v1.9.4 — 2026-12-13 — Peacock: wait for the page, Debug shows the steps

### App 1.9.4
- **A page that's still loading isn't taken for an empty list.** Peacock's second Debug found a nearly blank page
  (title "Peacock", 4 images, no links outside the menu) and stopped after about 4 seconds. With nothing read yet, a
  reader now waits about 15 seconds before deciding the list is empty, and says which it was.
- **Debug shows what happened before reading:** prompts closed ("closed a prompt with 'dismiss'"), tabs or menu
  items clicked, the final address, the buttons on the page and the start of the page's text.

## installer v1.9.3 / app v1.9.3 — 2026-12-12 — Peacock, first fixes

### App 1.9.3
- **Peacock: "Upgrade your plan" is dismissed.** Readers can close a prompt that covers the page by pressing a
  button named exactly *Dismiss*, *Not now*, *Maybe later* or *No thanks* (never one that upgrades, buys or accepts).
  Peacock uses it.
- **Peacock read 0 titles** (your Debug: no `/watch/asset/` title links). It also reads poster text in the page body
  now. Untested on the real page.
- **Debug shows more when a page has no title links:** every link address, the poster text with what holds each
  poster (link, button, test id), and one poster tile's HTML. The cookie banner's links are left out.
- 1 new test (135 in all; with Chrome).

## installer v1.9.2 / app v1.9.2 — 2026-12-12 — Prime Video: every watchlist title

### App 1.9.2
- **Fix: Prime Video still missed titles** (117 read; The Boys among the missing). Your capture showed why: the page
  loads the watchlist 40 at a time and fills a tile only once it has been on screen. The reader jumped straight to the
  bottom, so tiles in between stayed empty. It now scrolls down a screen at a time and reads at every step. On a test
  page built the same way, the old reader found 130 of 190 titles and the new one all 190. This applies to every
  service read by scrolling (HBO Max too).
- Debug's Paging line shows the scroll steps.
- 1 new test (134 in all; it needs Chrome and is skipped without it).

## installer v1.9.1 / app v1.9.1 — 2026-12-12 — full Prime Video watchlist

### App 1.9.1
- **Fix: Prime Video read only part of the watchlist.** `primevideo.com/mystuff/watchlist` shows a partial list; the
  reader now opens `primevideo.com/region/na/mystuff/watchlist`, which has all of it (your find). The region part
  follows Sessions → Region: `na` for the Americas, `eu` for Europe, the Middle East and Africa, `fe` for Asia-Pacific.
  Purchases & Rentals starts from the same page.
- 1 new test (133 in all).

## installer v1.9.0 / app v1.9.0 — 2026-12-12 — manual matching

### App 1.9.0
- **Manual matching (roadmap item 1).** Full lists: every row has a **Fix** button. Search TMDb (poster, year,
  Movie/TV, votes, "on the service"), then **Use this**, or **Not a title: leave it out**. The fix belongs to the
  title as the service shows it and covers every list from that service; it wins over automatic matching on every run.
  A fix to the other type moves the title to the other list.
- **Matching** button: your fixes (with **Back to automatic**) and the titles the service listed that matched nothing
  on TMDb, so those can be fixed too (Apple TV+ "Bad Monkey, Yo").
- Fixes apply to the titles already read: Full lists change at once, collections and Plex Lists on the next run or
  **Sync Plex Lists**, without reading the service again. On a Plex List the wrong title is taken off without going
  to "- Removed".
- Each read keeps the service's own title for every match and the titles that matched nothing.
- 10 new tests (132 in all).

## installer v1.8.13 / app v1.8.13 — 2026-12-12 — sessions save themselves

### App 1.8.13
- **Sessions keep themselves fresh.** After a read finds titles, the session is saved again (cookies and local
  storage) when it has no local storage yet or is more than 12 hours old. Running Test on each service once is
  enough after updating; no new sign-in or Save session needed while the browser is signed in.
- **Fix: labels with edition or packaging text** weren't found on TMDb: "(English Version)" (Netflix
  *Baahubali: The Beginning*), ": The Complete First Season" (Prime purchases).
- ROADMAP: open problems rechecked against the 2026-12-12 run; Lists selection (turn on/off, run selected);
  watchlist "by hand" adds and Mark watched.
- 2 new tests (123 in all).

## installer v1.8.12 / app v1.8.12 — 2026-12-12 — sessions, Prime duplicates, watched shows

### App 1.8.12
- **Fix: Disney+ kept asking to sign in.** Disney+ keeps its sign-in in the page's local storage, not cookies.
  **Save session** now saves every service's local storage (encrypted) alongside the cookies. If a read lands on a
  sign-in page, or reads nothing, the whole saved session (cookies and storage) is put back and the page read once
  more. Sign in and press Save session once per service after updating.
- **Fix: Shudder's header logo** ("Shudder Logo Go to Home") was read as a title.
- **Fix: Prime titles on both lists.** A title on a page that doesn't say movie or show (Prime) was searched as both;
  when the film and the series were about as well known, the Movies list kept the film and the TV list the series
  (Class 1983 and 2016, Made in Heaven, Swarm). Both lists now reach the same answer: better match, then the one on
  the service, then the year, then votes.
- **Fix: watched shows counted as unwatched** when only Specials (season 0) were unwatched. This affects the
  Watchlists page's Watched column and Plex Lists' "watched in Plex" moves. The Watched column shows episodes
  watched/total for shows.
- Plex Lists: a source with no titles yet is named on the Plex Lists tab and in Diagnostics.
- "To remove on the service": **Select all shown** and **Clear selection** per service.
- 2 new tests (121 in all).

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
- 24 unit tests, all offline.
