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
2. **Task queue with cancel.** Runs, tests, plans, "Sync Plex Lists", Debug and undo go into one queue instead of
   "a run is already in progress". Shows what's running, what's waiting, progress; Cancel stops a waiting task or
   the running one at the next safe point (between titles / lists), with the change journal kept for what was done.
3. **Reordering.** Drag (or up/down) to order Lists, Sessions, Plex Lists and watchlist profiles; the order is used
   on every page and for the order runs process lists.
4. **Sessions page like Lists.** Only services you've added are shown; "Add session" offers the services not yet
   added (with the ones that have a reader marked), and a service can be removed.
5. **Select all shown / Clear selection** on Lists and Plex Lists (Full lists and Watchlists already have them;
   "To remove on the service" since 1.8.12). On Lists, the selection can be turned on or off, and Test / Run /
   Plan can run only the selected lists.
6. **Watchlist (with "remove watched from watchlists"):** watched shows newly appeared on the watchlist marked
   "by hand" in Added by, though you didn't add them: find what added them. Also **Mark watched** from the
   Watchlists page (marks the title watched on your server).

### Open problems from the first real runs (checked against the 2026-12-12 full run)
Still open:
- **Read each streaming page once per run.** The Movies and TV lists of one service each read the page; the
  2026-12-12 run took 40 minutes, Netflix My List alone about 3 minutes twice. Reuse the first read within a run.
- **Plex List order isn't checked** for lists over 15 titles (Netflix 440, Prime 118, Hulu 35, Apple TV+ 25): Plex
  shows 15 per page. Follow the page's next link (`pagination.nextUrl`), then put titles in the source's order.
- **Wrong matches still left** (fix them with Full lists → Fix since 1.9.0; better rules where a pattern shows):
  - Prime: Crank 2: High Voltage (1997, should be 2009), Vikings (1958 film, likely the 2013 series),
    Patriot (1998, likely the 2015 series), Kung Fu Killer (series instead of the 2008 film), The Host (2020).
  - Paramount+: Star Trek: The Original Series (Remastered) taken as a movie.
  - Netflix: Overlord, Supergirl, Resident Evil, Cowboy Bebop picked by "on the service"; check each.
- **Not found on TMDb:** Bad Monkey, Yo (Apple TV+ label clutter), Emma and Bruce Willis ... A Diane Sawyer Special
  (Hulu), Impact Winter (an Audible audio series: expected). Eagles vs. Cowboys (Tubi, a game: expected).
- **Shudder** read 0 titles in the full run (only its logo): retest with 1.8.12+; the session is now saved with
  local storage and put back when the page shows the site signed out.
- **Not yet tried on your account:** Peacock, Roku Channel, Fandango at Home, YouTube purchases, Prime purchases.
- **Kometa 2.5.5** is out (we pin 2.5.4). Check it with `dev/kometa-compat/run.sh v2.5.5`, then make it the default.
- **Kometa warning "Path does not exist: /config/assets"** (harmless): create the folder or leave the setting out.

Done since the first runs:
- ~~HBO Max reads a different number of titles each time~~ (1.7.5, confirmed).
- ~~Movie/show labels for more services~~: Netflix (1.2.4), HBO Max (1.7.5), Hulu/Disney+/Pluto/Tubi by address,
  Shudder by season count, Prime by the tie rule (1.8.12).
- ~~Disney+ sign-in lost~~ (1.8.12, confirmed). ~~Tubi labels~~ (1.8.11). ~~Pluto Watch List~~ (1.8.8).
- ~~Baahubali (English Version), "The Complete First Season" labels~~ (1.8.13).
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
1. **Request-loop guard.** Overseerr/Jellyseerr can auto-request everything on a user's Plex watchlist (a per-user
   permission). Then each title plex-listsync adds becomes a request and a download. Plan and the list editor should
   read that permission from Seerr for each watchlist person and warn. A run should also refuse more than N adds to
   an auto-requesting watchlist unless you confirm.
2. **Mirror mode.** Optional per list: remove a title from a watchlist when it drops off the source, but only titles
   plex-listsync itself added (it keeps a record of them), never ones a person added by hand. Today nothing is ever
   removed, so watchlists fill up with stale titles.
3. ~~**Cap fix.**~~ Done in 1.2.3: one total per run; 0 = no limit.
4. **Remove watched titles from watchlists.** On each run, check every title on each person's Plex watchlist and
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
Readers for Prime Video, Disney+, Hulu, Peacock, Apple TV+, Tubi, Pluto TV, Roku Channel, Shudder (watchlists) and
Prime Video, Fandango at Home, YouTube (purchases). Next: tune each from a Debug report on your account.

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
   - Titles otherwise stay in the Removed list.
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
- Check JustWatch new/leaving and popularity against real data; FlixPatrol fallback; Netflix Top 10.

### Phase E: running unattended
- Schedule on; docker-dashboard entry; backups (portable); regression tests built from Debug reports.

### Phase F: more streaming readers
- Session readers for more services (Hulu, Peacock, Prime Video, Disney+, Apple TV+, ...); Younify checks.

### Phase G: publish
- Publish to netgeek1/scripts, only with your OK.# plex-listsync roadmap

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
2. **Task queue with cancel.** Runs, tests, plans, "Sync Plex Lists", Debug and undo go into one queue instead of
   "a run is already in progress". Shows what's running, what's waiting, progress; Cancel stops a waiting task or
   the running one at the next safe point (between titles / lists), with the change journal kept for what was done.
3. **Reordering.** Drag (or up/down) to order Lists, Sessions, Plex Lists and watchlist profiles; the order is used
   on every page and for the order runs process lists.
4. **Sessions page like Lists.** Only services you've added are shown; "Add session" offers the services not yet
   added (with the ones that have a reader marked), and a service can be removed.
5. **Select all shown / Clear selection** on Lists and Plex Lists (Full lists and Watchlists already have them;
   "To remove on the service" since 1.8.12). On Lists, the selection can be turned on or off, and Test / Run /
   Plan can run only the selected lists.
6. **Watchlist (with "remove watched from watchlists"):** watched shows newly appeared on the watchlist marked
   "by hand" in Added by, though you didn't add them: find what added them. Also **Mark watched** from the
   Watchlists page (marks the title watched on your server).

### Open problems from the first real runs (checked against the 2026-12-12 full run)
Still open:
- **Read each streaming page once per run.** The Movies and TV lists of one service each read the page; the
  2026-12-12 run took 40 minutes, Netflix My List alone about 3 minutes twice. Reuse the first read within a run.
- **Plex List order isn't checked** for lists over 15 titles (Netflix 440, Prime 118, Hulu 35, Apple TV+ 25): Plex
  shows 15 per page. Follow the page's next link (`pagination.nextUrl`), then put titles in the source's order.
- **Wrong matches still left** (fix them with Full lists → Fix since 1.9.0; better rules where a pattern shows):
  - Prime: Crank 2: High Voltage (1997, should be 2009), Vikings (1958 film, likely the 2013 series),
    Patriot (1998, likely the 2015 series), Kung Fu Killer (series instead of the 2008 film), The Host (2020).
  - Paramount+: Star Trek: The Original Series (Remastered) taken as a movie.
  - Netflix: Overlord, Supergirl, Resident Evil, Cowboy Bebop picked by "on the service"; check each.
- **Not found on TMDb:** Bad Monkey, Yo (Apple TV+ label clutter), Emma and Bruce Willis ... A Diane Sawyer Special
  (Hulu), Impact Winter (an Audible audio series: expected). Eagles vs. Cowboys (Tubi, a game: expected).
- **Shudder** read 0 titles in the full run (only its logo): retest with 1.8.12+; the session is now saved with
  local storage and put back when the page shows the site signed out.
- **Not yet tried on your account:** Peacock, Roku Channel, Fandango at Home, YouTube purchases, Prime purchases.
- **Kometa 2.5.5** is out (we pin 2.5.4). Check it with `dev/kometa-compat/run.sh v2.5.5`, then make it the default.
- **Kometa warning "Path does not exist: /config/assets"** (harmless): create the folder or leave the setting out.

Done since the first runs:
- ~~HBO Max reads a different number of titles each time~~ (1.7.5, confirmed).
- ~~Movie/show labels for more services~~: Netflix (1.2.4), HBO Max (1.7.5), Hulu/Disney+/Pluto/Tubi by address,
  Shudder by season count, Prime by the tie rule (1.8.12).
- ~~Disney+ sign-in lost~~ (1.8.12, confirmed). ~~Tubi labels~~ (1.8.11). ~~Pluto Watch List~~ (1.8.8).
- ~~Baahubali (English Version), "The Complete First Season" labels~~ (1.8.13).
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
1. **Request-loop guard.** Overseerr/Jellyseerr can auto-request everything on a user's Plex watchlist (a per-user
   permission). Then each title plex-listsync adds becomes a request and a download. Plan and the list editor should
   read that permission from Seerr for each watchlist person and warn. A run should also refuse more than N adds to
   an auto-requesting watchlist unless you confirm.
2. **Mirror mode.** Optional per list: remove a title from a watchlist when it drops off the source, but only titles
   plex-listsync itself added (it keeps a record of them), never ones a person added by hand. Today nothing is ever
   removed, so watchlists fill up with stale titles.
3. ~~**Cap fix.**~~ Done in 1.2.3: one total per run; 0 = no limit.
4. **Remove watched titles from watchlists.** On each run, check every title on each person's Plex watchlist and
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
Readers for Prime Video, Disney+, Hulu, Peacock, Apple TV+, Tubi, Pluto TV, Roku Channel, Shudder (watchlists) and
Prime Video, Fandango at Home, YouTube (purchases). Next: tune each from a Debug report on your account.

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
   - Titles otherwise stay in the Removed list.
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
- Check JustWatch new/leaving and popularity against real data; FlixPatrol fallback; Netflix Top 10.

### Phase E: running unattended
- Schedule on; docker-dashboard entry; backups (portable); regression tests built from Debug reports.

### Phase F: more streaming readers
- Session readers for more services (Hulu, Peacock, Prime Video, Disney+, Apple TV+, ...); Younify checks.

### Phase G: publish
- Publish to netgeek1/scripts, only with your OK.
