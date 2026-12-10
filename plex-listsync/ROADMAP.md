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

### Open problems from the first real runs
- **HBO Max My List reads a different number of titles each time:** 33 in a Plan, 15 in the Test a minute later.
  Likely lazy loading: rows lower on the page aren't loaded before reading. Needs a Debug of HBO Max My List with the
  page scrolled to the bottom, and a fix to scroll until the count stops growing.
- **Kometa 2.5.5** is out (we pin 2.5.4). Try it with `--set KOMETA_IMAGE kometateam/kometa:v2.5.5`, then make it
  the default.

### Phase B: first contact with Plex
- Connect Plex (https, certificate check off) and pass the Plex Test.
- Plan with every list on; read the result.
- **Collections only** at first: Test one list, check it in Plex, Undo if needed, then Run now.
- Watchlists and playlists stay off until items 1 and 2 under "Watchlists" are done.

### Watchlists (before turning any watchlist output on)
1. **Request-loop guard.** Overseerr/Jellyseerr can auto-request everything on a user's Plex watchlist (a per-user
   permission). Then each title plex-listsync adds becomes a request and a download. Plan and the list editor should
   read that permission from Seerr for each watchlist person and warn. A run should also refuse more than N adds to
   an auto-requesting watchlist unless you confirm.
2. **Mirror mode.** Optional per list: remove a title from a watchlist when it drops off the source, but only titles
   plex-listsync itself added (it keeps a record of them), never ones a person added by hand. Today nothing is ever
   removed, so watchlists fill up with stale titles.
3. ~~**Cap fix.**~~ Done in 1.2.3: one total per run; 0 = no limit.
4. **Clearer Outputs section** in the list editor: one line under each option saying what it does and when it runs
   (for example "on every run, adds this list's titles to these people's Plex watchlists"). The Plan link should
   show the titles.

### Collections and Home
5. **Home row control.** Choose the order of collections pinned to Home and cap how many are pinned, so Home doesn't
   sprawl. Includes Kometa's built-in collections.
6. **Kometa built-ins guard.** Plan shows roughly how many collections each built-in set will create before you
   tick it.

### Phase C: outputs end to end
- Playlists (shared with chosen people only), watchlists (after items 1–4), Seerr requests, Radarr/Sonarr adds:
  each tried with Plan → Test → Undo on one list.

### Phase D: public lists and JustWatch
- Check JustWatch new/leaving and popularity against real data; FlixPatrol fallback; Netflix Top 10.

### Phase E: running unattended
- Schedule on; docker-dashboard entry; backups (portable); regression tests built from Debug reports.

### Phase F: more streaming readers
- Session readers for more services (Hulu, Peacock, Prime Video, Disney+, Apple TV+, ...); Younify checks.

### Phase G: publish
- Publish to netgeek1/scripts, only with your OK.
