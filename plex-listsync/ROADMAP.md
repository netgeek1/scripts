# plex-listsync roadmap

Authors: netgeek1 & Claude (Anthropic)

## Done

| Version | What |
|---|---|
| 1.0–1.1.6 | App, Kometa, installer; streaming services (public data, sessions via the built-in browser, Younify via Trakt); Netflix / HBO Max / Paramount+ / Movies Anywhere readers; TMDb matching fixes; full setup guide |
| 1.2.0 (Phase A) | Plan (dry run), Test one list, change journal + Undo, Diagnostics report, HBO Max label fixes |
| 1.2.1–1.2.2 | Plex URL defaults to `https://…:32400`; separate "Check Plex's certificate"; connection errors explained |
| 1.2.3 | Kometa gets the v3 TMDb key from a Read Access Token; Kometa's own errors fail the run; run log lists titles; per-run caps (0 = no limit) |

## Next

### Asked for 2026-12-12
1. ~~**Manual matching.**~~ Done in 1.9.0 (Full lists → Fix, Matching). Fix a wrong match by hand: on Full lists / Plan / the run log, pick the right TMDb title
   (search box with posters and years, movie or show). The choice is kept per service title and wins over automatic
   matching on every later run; a "reset" puts automatic matching back. The Plex List and collection follow.
2. ~~**Task queue with cancel.**~~ Done in 1.12.0: runs, tests, plans, Sync Plex Lists, undo and watchlist jobs
   queue (Dashboard → Tasks); Cancel removes a waiting task or stops the running one at its next safe point.
   Debug and Sessions → Test stay immediate (they wait for the browser, not the queue).
3. ~~**Reordering.**~~ Done in 1.16.0 (drag ⋮⋮ or ▲ ▼). Drag (or up/down) to order Lists, Sessions, Plex Lists and watchlist profiles; the order is used
   on every page and for the order runs process lists.
4. ~~**Sessions page like Lists.**~~ Done in 1.15.0 (Add session, Remove). Only services you've added are shown; "Add session" offers the services not yet
   added (with the ones that have a reader marked), and a service can be removed.
5. ~~**Select all shown / Clear selection**~~ Done in 1.13.0. on Lists and Plex Lists (Full lists and Watchlists already have them;
   "To remove on the service" since 1.8.12). On Lists, the selection can be turned on or off, and Test / Run /
   Plan can run only the selected lists.
6. ~~**Watchlist (with "remove watched from watchlists"):**~~ Done in 1.17.0 for Plex's own watch state: Added by
   tells "not by plex-listsync" from "added during a plex-listsync run, not recorded"; **Mark watched**; and taking
   watched titles off a watchlist on each run (per person). 1.18.0: Mark watched is Plex's own online Mark as
   Watched, for any profile as that person, plus the server when the title is in your libraries; the run cleanup
   uses each person's own server watch state. 1.21.0: shows still getting new seasons come back (watchlist and
   Plex List) when a new episode airs anywhere. Streaming history and Trakt as watched sources: done in 1.31.0 (item 4 below).
   Was: watched shows newly appeared on the watchlist marked
   "by hand" in Added by, though you didn't add them: find what added them. Also **Mark watched** from the
   Watchlists page (marks the title watched on your server).

### Asked for 2026-12-13
7. ~~**Sessions: select and test.**~~ Done in 1.15.0 (Test selected). A tick box per session, Select all / Clear, and **Test selected**, which tests
   each ticked session in turn (queued) and shows each result.
8. ~~**Edit several lists at once.**~~ Done in 1.13.0 (Lists → Edit selected). Tick lists, **Edit selected**: change everything except the source (outputs,
   limits, collection settings, missing titles, watchlist profiles, Plex List options, on/off) for all of them in
   one go; fields that differ between them show "(mixed)" and are left alone unless changed.
9. ~~**Faster Test.**~~ Done in 1.13.0 (Test options). Skip Kometa when the collection in Plex already holds exactly the list's titles in the list's
   order and nothing else would change (no missing titles going to Radarr/Sonarr), with a **Run Kometa anyway**
   option; and **Test with the saved titles** (no streaming read), as Sync Plex Lists does.
10. ~~**Search.**~~ Done in 1.38.0 (Search tab, and the box at the top of every page). One search box (a page of its own, and on top of every page) for any title: by name, year,
   or a TMDb, IMDb, TVDB or Plex link or id. It looks in TMDb, Plex's catalogue and your server, and shows where each
   result already is (your server, every person's watchlist, title sets, Plex Lists, Plex Lists for later, your
   services, "To remove on the service"). Every result has all the actions a single title has anywhere else: add to
   or take off a watchlist (any person), Move / Copy between your own lists, add to a title set or Plex List, Mark
   watched, request in Seerr, Fix match, the TMDb / IMDb / Trakt links and the hover card. Several results can be
   ticked and acted on together.
11. **Last before publishing: scrub everything.** A final privacy pass over the code, docs, test data and the built
   script (host names, user names, profile names, list ids, addresses, titles from your lists), as the last item.

### Open problems from the first real runs (checked against the 2026-12-12 full run)

Still open:
- ~~**Read each streaming page once per run.**~~ Done in 1.11.0: the Movies and TV lists of one service share one
  read per run.
- ~~**Plex List order** for lists over 15 titles~~: follows `pagination.nextUrl` (1.14.0, confirmed).
- **Wrong matches** are fixed by hand (Full lists → Fix, since 1.9.0). Better rules where a pattern shows: a film
  matched for a series of the same name (or the reverse) on pages without a movie/show marker; "(Remastered)"-style
  suffixes; Apple TV+ label clutter; specials, games and audio series TMDb doesn't list (expected).
- ~~**Shudder**~~ session kept with local storage (1.8.12, confirmed).
- ~~**Peacock**~~: offer page, profile picker (1.9.6) and My Stuff tiles (1.9.7): 14 of 14 titles, all typed (confirmed).
- ~~Prime Video full watchlist~~ (1.9.1-1.9.2, confirmed). ~~Manual matching~~ (1.9.0, confirmed).
- ~~Roku Channel, Fandango at Home, YouTube purchases, Prime purchases~~: readers removed (1.10.1, not needed).
- ~~**Kometa 2.5.5**~~ checked with `dev/kometa-compat/run.sh v2.5.5` and made the default (1.22.0).
- ~~**Kometa warning "Path does not exist: /config/assets"**~~: the folder is made (1.22.0), and the ~25 "settings
  sub-attribute not found" warnings are gone (Kometa's defaults written out).
- ~~**Special/extended editions don't go on Plex Lists**~~ (2026-12-16, Movies Anywhere): the Plex catalogue was
  searched with the service's name ("Aliens (Special Edition)"); it now also tries the name without the edition
  label, and "Alien³" compares as "Alien3" (1.22.3).

Done since the first runs:
- ~~HBO Max reads a different number of titles each time~~ (1.7.5, confirmed).
- ~~Movie/show labels for more services~~: Netflix (1.2.4), HBO Max (1.7.5), Hulu/Disney+/Pluto/Tubi by address,
  Shudder by season count, Prime by the tie rule (1.8.12).
- ~~Disney+ sign-in lost~~ (1.8.12, confirmed). ~~Tubi labels~~ (1.8.11). ~~Pluto Watch List~~ (1.8.8).
- ~~"(English Version)", "The Complete First Season" labels~~ (1.8.13).
- ~~Test against real Kometa~~ (1.2.9).

### Phase B: first contact with Plex
- Connect Plex (https, certificate check off) and pass the Plex Test.
- Plan with every list on; read the result.
- **Collections only** at first: Test one list, check it in Plex, Undo if needed, then Run now.
- Watchlists and playlists stay off until items 1 and 2 under "Watchlists" are done.

### Curated watchlist: keep the full list, watch a short one (agreed 2026-12-10)
The full list (for example 400+ titles of Netflix My List) lives in plex-listsync and in a Plex List; the Plex
watchlist holds only what you want next.
1. ~~**Full-list page**~~ Done in 1.4.0: browse a source's whole list in the service's order, see what's in your
   library or streaming on your services, and pick titles for the watchlist.
2. ~~**Curated watchlist mode per list**~~ Done in 1.5.0. The watchlist keeps
   - your picks,
   - the newest N titles added to the source, but only ones available to you now (in your library or on your
     services), and
   - anything you added yourself in Plex (never touched).

   Everything else plex-listsync put there is taken off; it stays in the full list. Plan shows it first; Undo works.
3. **Find how Plex's website creates Lists.** Done: recorder (1.6.0) and your capture of `pls-test` (2026-12-10).
   Every call is mapped (see "Plex Lists" item 1). One check is left before building: **Connections → Plex → Check
   Plex Lists access** (1.6.1) shows whether the Plex token works for Lists or only the signed-in browser does.
4. **Plex List output:** done in 1.7.0 (a mirror of the source plus "- Removed"; see "Plex Lists" below). Signs in
   with the Plex token, which your check (2026-12-10) showed works; your server can't make Lists.

### Watchlists (before turning any watchlist output on)
1. ~~**Request-loop guard.**~~ Done in 1.24.0. Overseerr/Jellyseerr can auto-request everything on a user's Plex watchlist (a per-user
   permission). Then each title plex-listsync adds becomes a request and a download. Plan and the list editor should
   read that permission from Seerr for each watchlist person and warn. A run should also refuse more than N adds to
   an auto-requesting watchlist unless you confirm.
2. ~~**Mirror mode.**~~ Done in 1.37.0 (Lists → Edit → Outputs → mirror). Optional per list: remove a title from a watchlist when it drops off the source, but only titles
   plex-listsync itself added (it keeps a record of them), never ones a person added by hand. Today nothing is ever
   removed, so watchlists fill up with stale titles.
3. ~~**Cap fix.**~~ Done in 1.2.3: one total per run; 0 = no limit.
4. ~~**Remove watched titles from watchlists.**~~ Plex in 1.17.0/1.18.0; Trakt history and Netflix viewing activity in
   1.31.0 (other services' own history readers come with Phase F). On each run, check every title on each person's Plex watchlist and
   take it off once that person has watched it. This covers titles added by hand, not only ones plex-listsync added.
   - **Where "watched" comes from** (any one is enough):
     - Plex: the person's own watched mark on your server. Home users are read as themselves.
     - Streaming history through saved sessions: Netflix viewing activity now; HBO Max, Paramount+, Movies Anywhere
       and others as history readers are added for them (Phase F).
     - Every other provider through Trakt history (Younify; needs Trakt VIP): Prime Video, Hulu, Apple TV+, Disney+,
       Peacock and whatever Younify connects.
   - **TV shows:** off the watchlist once every episode aired so far is watched. Plex and Trakt know episodes;
     streaming history usually doesn't, so for shows it only counts where episode detail exists. A new season can
     put a show back on the watchlist if a list still has it.
   - **Movies:** off once watched anywhere above.
   - **Safety:** shown in Plan first ("would remove ... watched in Plex on 2026-12-01"), recorded in the change
     journal, undoable, with a per-run limit and a per-person on/off switch.
   - Works with mirror mode (item 2): a title plex-listsync removed because it was watched isn't added back by the
     same list.
5. ~~**Bulk watchlist cleanup, with backup and restore.**~~ Done in 1.3.0 (the "streaming on a chosen service"
   filter is still to do). A new **Watchlists** page.
   - **Pick whose watchlist:** you, or any Plex Home user. It lists the whole watchlist (poster, title, year, movie or
     TV, date added, owned or not, watched or not, where it's streaming, and which list added it, if any).
   - **Filters, combinable:**
     - already in my library;
     - added by plex-listsync (any list, or one chosen list) or added by hand;
     - watched (Plex, streaming history or Trakt, as in item 4);
     - age and type: added more than N days ago, movies or TV, release year range, streaming on a chosen service.
   - **Select:** tick titles one by one, or **Select all shown** after filtering, then **Remove selected**.
   - **Paste a list:** paste titles (with or without a year) or IDs (`tmdb:603`, `tt0133093`), one per line. It
     shows what matched, what didn't and what was ambiguous before anything is removed.
   - **Safety:**
     - Every removal shows a preview count first and needs a confirmation for large batches.
     - Removals are recorded in the change journal and can be undone like a run.
     - The plex-listsync memory is updated, so lists don't re-add removed titles unless you ask.
   - **Backup and restore:**
     - **Back up** saves a person's whole watchlist (titles, IDs, dates added) to a file, automatically before every
       bulk removal, and on demand.
     - Backups are listed per person and can be downloaded.
     - **Restore** puts a backup's titles back: all, or only the ones you tick. It shows what's already there.
     - Backups are included in the installer's `--backup`.
6. **Clearer Outputs section** in the list editor: one line under each option saying what it does and when it runs
   (for example "on every run, adds this list's titles to these people's Plex watchlists"). The Plan link should
   show the titles.

### More streaming services — first versions in 1.8.0
Readers for Prime Video, Disney+, Hulu, Peacock, Apple TV+, Tubi, Pluto TV and Shudder (watchlists), tuned from
Debug reports. Roku Channel, Fandango at Home, YouTube and Prime purchases were removed in 1.10.1.

### Streaming My List removals — decided 2026-12-10
No automation: Netflix's Terms of Use (1.8) forbid automated access. Built in 1.7.1 as a manual "To remove on the
service" list (marked in Full lists, or watched in Plex). Possible later: an Undo-style "put back" list is not needed,
since nothing on the service is changed.

### Plex Lists (new output) — built in 1.7.0
Items 2-6 below are in 1.7.0. Still open: per-title notes can't live on Plex, so they stay on the Plex Lists tab;
the order is checked only when Plex shows a whole list on one page (the Diagnostics report includes a sample of the
list page, to add paging if a long list needs it).
Plex Lists (March 2026) hold movies, shows and episodes together, are tied to your Plex account rather than the
server, and have their own visibility. A new output, next to collections, playlists and watchlists.
1. **The API (found 2026-12-10, from the capture).** Plex hasn't documented it. watch.plex.tv passes every call to
   Plex's `luma.plex.tv` service through its own relay (`/api/luma`), signed in with the site's cookies:
   - create `POST /api/action/lists` (title, description, privacy, ranked); the reply gives only the list's page
     (`/u/<user>/lists/<slug>`), and the list's id is read from that page;
   - add / remove a title `PUT` / `DELETE /api/action/lists/<id>/items/<Plex id>`, where the Plex id is the same id
     the watchlist uses, so the existing title matching carries over;
   - reorder and bulk remove `POST .../edit-items`; rename, privacy, ranked `POST .../<id>`; delete `DELETE`.
   - Unknown: whether the Plex token alone is accepted. If it is, Lists run like the watchlist. If not, they run
     through the built-in browser, which then must stay signed in to watch.plex.tv.
   - Risk: undocumented, so Plex can change it. Each run checks the calls first and stops with a clear message
     rather than half-updating a list.
2. **Visibility:** each list starts **Private**. It can be set per list to any of Plex's levels: Private, Friends
   only, Friends of friends, Anyone signed in, Public.
3. **Movies and TV, both options:**
   - **Combined:** one Plex List per source, for example "Netflix My List", with movies and shows together in the
     service's order.
   - **Separate:** one per plex-listsync list ("... - Movies", "... - TV").
   - Chosen per list.
4. **Mirror, with a "Removed" list.** Each run makes the Plex List match its source: new titles are added, in the
   source's order. A title doesn't just disappear. It moves to a companion list named "<list name> - Removed" when:
   - it is no longer on the source (for example, gone from Netflix My List or from Netflix itself), or
   - it has been watched in Plex (movies: watched; shows: every aired episode watched, as in Watchlists item 4).
5. **The Removed list over time:**
   - **Move back if it returns:** a title that reappears on the source goes back to the main list, unless it was
     watched.
   - **Note why and when:** Plex Lists hold no per-title notes, so plex-listsync keeps a log per title ("left
     Netflix My List on 2026-12-09", "watched in Plex on 2026-12-10"). It shows on a Lists page and in Plan.
   - Titles otherwise stay in the Removed list, unless the list keeps fewer: since 1.34.0 each list chooses what
     "- Removed" keeps (every title, the last N days, or none). A title past that comes off the Removed list but is
     still remembered, so it comes back if it returns and a watched one isn't added again.
6. **Safety:** Plan shows every add, move and move-back first. Changes go in the change journal and can be undone.
   Only lists plex-listsync created are touched, never lists you made by hand.

### Collections and Home
7. **Home row control.** Choose the order of collections pinned to Home and cap how many are pinned, so Home doesn't
   sprawl. Includes Kometa's built-in collections.
8. **Kometa built-ins guard.** Plan shows roughly how many collections each built-in set will create before you
   tick it.

### Phase C: outputs end to end
- Playlists (shared with chosen people only), watchlists (after items 1–6), Seerr requests, Radarr/Sonarr adds:
  each tried with Plan → Test → Undo on one list.

### Phase D: public lists and JustWatch
- ~~Check JustWatch new/leaving and popularity against real data; Netflix Top 10~~ (1.40.0: Dashboard → Check public
  sources, saved as `public` test cases and replayed by the tests). ~~FlixPatrol fallback~~ dropped in 1.40.0 (it
  blocks automated reads); its lists become the service's Top 10.
- ~~JustWatch and Reelgood watchlists (session and share links), Seen lists as a watched source~~ (1.40.0).
- To confirm with your data: one **Check public sources** download, and a Sessions → Debug test case for the JustWatch
  and Reelgood Watchlist and Seen list pages (their addresses are first versions).

### Phase E: running unattended
- ~~Alerts (Apprise), daily sign-in check, daily summary, daily backups with their result in the app~~ (1.29.0).
- ~~Alerts by syslog (UDP/TCP/TLS) and SMTP (with or without a login)~~ (1.30.0).
- ~~Schedule; docker-dashboard entry~~ (done earlier).
- ~~Regression tests built from Debug reports~~ (1.39.0: Download test case / Save Plex answers; tests/cases replayed on
  every test run).

### Phase F: more streaming readers
- ~~History readers~~ (1.40.6): only Prime Video has a real watch history; it's a watched source (movies, with the
  day). HBO Max, Disney+, Hulu, Peacock, Apple TV+ and Paramount+ have only Continue Watching (unfinished titles).
- Closed 2026-12-28 (your decision): no more streaming watch-history work. The "in progress" reads of Continue
  Watching rows were removed in 1.40.7; Prime's history, Netflix viewing activity and the Seen lists stay.
  Younify checks: skipped.
- Prime Video's watch history: removed in 1.40.9. Amazon wants a fresh password on every visit to it
  (`max_auth_age=0`, account settings), which a saved session can't give and plex-listsync never types.

### Phase G: publish
- Publish to netgeek1/scripts, only with your OK.

### Later, only if needed
- ~~**Mark watched on every Plex server you can reach.**~~ Built in 1.41.0 as **Watch-state sync** (Dashboard), since
  Plex's own sync is off (it also emptied your watchlist). Originally: Plex's own Sync My Watch State and Ratings (Settings →
  Account) already keeps watch state the same on every server you have access to (Plex Media Server 1.27.2 or
  later, libraries on the Plex Movie / Plex TV Series agents; it syncs at server start and every 30 minutes). If a
  server doesn't pick it up (an old agent, a server that isn't yours), plex-listsync could mark titles watched there
  itself: each server your account can reach, found by Plex id, as you.

### Asked for 2026-12-27
- ~~Watchlist clean-up only takes off titles watched after they were added~~ (1.40.5; undated sources count from the
  first read that lists them).

### Asked for 2026-12-28
- ~~Remove JustWatch leaving soon; leaving soon from Letterboxd~~ (1.41.5: Netflix's own Leaving Soon by session;
  Letterboxd note/year filters and ready-made leaving lists; old lists converted or turned off).
- ~~Confirm a Netflix Leaving soon list reads titles~~ (confirmed working).
- ~~Watch-sync Preview with the 1.41.3 matching~~ (confirmed working).
- ~~Movies + TV lists, combinable~~ (1.42.0: linked pair, one or two playlists per list, Pair button for existing
  pairs).
- ~~A Movies + TV list with one playlist builds one playlist in Plex~~ (confirmed working).
- ~~Merging lists: combined source, sort options, pair any two lists, fold into a title set, several accounts per
  site~~ (1.43.0).
- ~~A second account on one site~~ (confirmed working).
- ~~Sort not applied~~ (1.43.1: the merged titles are sorted) and ~~sortable columns on every table~~ (1.43.1).
- **To confirm:** Sort shows on the titles page and the Plex List order (Run now: the log says "order: N move(s)"),
  for a Plex sort (Unwatched first), a TMDb sort (TMDb rating) and Title.

### Last on the list (moved here 2026-12-28)
- ~~JustWatch new arrivals refused (HTTP 422)~~ (1.41.4's query shapes: confirmed working).
