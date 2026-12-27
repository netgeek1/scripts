# plex-date-fixer

Sets Plex's added dates from release dates, so a rebuilt server doesn't show your whole library as Recently Added.

Authors: netgeek1 & Claude (Anthropic) | License: MIT | New here? Start with QUICKSTART.md.

- **Movies** get their digital or disc release date (from TMDB), or the release date Plex has when neither is known.
- **TV episodes** get their air date. Seasons and shows follow their earliest episode, as Plex itself does.
- **Titles added after the rebuild** keep their real added date, with two optional rules (below).
- **Nothing changes until you apply.** Every change can be previewed, and every run can be undone.

It runs on any Debian or Ubuntu Docker host that can reach Plex. It doesn't need access to your media files or to
Plex's database: it uses the same edit request as Plex's own API clients, while Plex keeps running.

## Install

```sh
sudo ./plex-date-fixer-installer.sh
```

Choose **1** (or run it with `--install`). The installer is self-contained: the app is inside the script, and Docker is
installed if it's missing. You need:

| What | Notes |
|---|---|
| Plex address | An IP is enough: `https://` and port 32400 are added. If Plex has secure connections disabled, use `http://192.168.0.10:32400` |
| Plex sign-in | A code you enter at plex.tv/link, signed in as the **server owner**. You can paste a token instead |
| TMDB key | Free: themoviedb.org > Settings > API. Optional, but without it movies use Plex's date, usually the cinema date |

The token, key and web password are stored encrypted on the host. They are passed to the container as environment
variables, so anyone who can run `docker inspect` on the host can read them.

## Using it

1. **Libraries**: switch on the libraries to fix, and save.
2. **Dates > Preview changes**: shows the start of Recently Added now and after, and every date that would change.
3. **Apply**: changes one title and reads it back first, then does the rest and checks every title in Plex.
4. When the last files are in, set **Rebuild finished** for each library and save.

You can preview and apply as often as you like while the rebuild is still going.

### Rules

| Title | Added date |
|---|---|
| Added during the rebuild (between *started*, if set, and *finished*, if set) | Release date |
| Added later | Real added date |
| Added later, watched, and *Use the release date once watched* is on | Release date. Goes back if you mark it unwatched |
| Seen before, came back with a newer date, and *Keep the earlier date for replaced or upgraded files* is on | Its earlier date |
| Marked *Leave alone* in a preview | Never changed |

- **While *finished* is empty, every title counts as part of the rebuild**, including something you add today.
- "Watched" means watched by the server owner's account.
- A season gets its release date from the *watched* rule only once all its episodes in Plex are watched.
- "Seen before" works from the first preview or scheduled run on. The tool can't know about titles from before that.
- Titles that Plex couldn't match are recognized by file path, so a renamed file counts as new.

### Watched titles only

A separate action on the **Dates** tab, for clearing out what you've already seen. It moves watched titles to their release
date and changes nothing else.

- Choose movies, TV shows or both. It covers every Plex library of that kind, including ones that aren't switched on under
  Libraries, and ignores the rebuild dates.
- For TV, each watched episode moves on its own. Tick *Only shows watched to the end* to move a show only when every
  episode in Plex is watched (specials don't have to be). A season or show follows once all its episodes are on their release date.
- Preview, Apply, Undo and *Leave alone* work as usual.
- Titles moved this way stay on their release date, even if you mark them unwatched later or the library rules would
  give them another date. Undo that run to put them back.

This is a one-off action. To have titles move by themselves as you watch them, switch on *Use the release date once
watched* under Libraries, and the schedule.

### Leaving titles alone

Under **Show changes**, tick the titles that should keep the date they have, then press **Leave ... alone**. Ticks are kept
from page to page; the box in the header ticks the page, and *Select all* takes everything that matches the search. The
preview updates by itself, so you can go straight on to Apply.

The **Left alone** tab lists every title you've marked. Tick titles there and press **Include ... again** to undo it. Marking a
show covers all its seasons and episodes. Titles stay marked for every later run, scheduled ones too. A title that
already moved keeps its new date: use Undo to put that back.

### How a movie's date is chosen

1. The earliest digital or disc release in your country (Options, default US).
2. The earliest one in any other country.
3. The release date Plex has, then TMDB's, then 1 January of the year.

A digital or disc release more than 730 days after the cinema date is ignored as a re-issue (Options). Future dates are
never used. If a TMDB lookup fails, that movie is left for the next run instead of getting a second-best date. If TMDB is down, the run stops and changes nothing. Once a
release date is set it stays, even if TMDB changes later; tick *Look up all release dates again* to refresh.

Episodes without an air date borrow it from the nearest earlier episode in the season, then from the show.

Plex counts time from 1970, so anything released earlier shows as January 1970, still in the right order.

### Schedule

Off by default (Options). Scheduled runs apply changes without a preview, and only in libraries whose rebuild is marked
finished. The *watched* and *replaced* rules need either the schedule or a run by hand.

### Undo

**History** lists every run. **Undo** puts back the dates that run replaced and switches the schedule off, so it doesn't
redo them. Titles whose date changed again since are left alone. Each run downloads as CSV.

## Command line

After install the tool is `plex-date-fixer`. With no option it opens the menu.

| Option | What it does |
|---|---|
| `--install`, `--apply`, `--rebuild` | Set up / re-apply settings / rebuild the image |
| `--start`, `--stop`, `--restart`, `--status`, `--logs [N]` | Run it |
| `--plex`, `--tmdb` | Change the Plex sign-in or the TMDB key |
| `--preview`, `--fix` | Preview; preview and apply. `--fix --yes` doesn't ask |
| `--preview --watched WHAT`, `--fix --watched WHAT` | Watched titles only: `all`, `movies` or `tv`. Add `--complete-shows` for shows watched to the end |
| `--show-config`, `--set KEY VALUE` | Settings, then `--apply` |
| `--password` | Change the web password, then `--restart` |
| `--backup [--portable]`, `--restore FILE` | Portable backups are passphrase-encrypted and restore on any host |
| `--disk`, `--cleanup`, `--prune-images` | Disk use and cleanup |
| `--uninstall` | Remove it. Dates already set in Plex stay, so undo first if you want them back |
| `--dry-run`, `--self-test`, `--help` | |

## Disk space

The menu and the web page show a red banner when a disk has 10% or less free. `--cleanup` offers this app's old images,
Docker's build cache, unused images and stopped containers, asking before each. Options in the web page can remove old
history and saved TMDB answers. Each build removes this app's older images.

## Files

| Path | What |
|---|---|
| `/etc/plex-date-fixer/` | Settings and the encrypted vault |
| `/opt/plex-date-fixer/data/plex-date-fixer.db` | Library rules, title history, undo data |
| `/var/backups/plex-date-fixer/` | Backups |
| `/var/log/plex-date-fixer/` | Installer logs |

## If something goes wrong

| Message | Do this |
|---|---|
| Could not reach Plex | Check the address. Try `http://` if secure connections are disabled in Plex |
| Could not reach TMDB | Nothing was changed. Try later, and check the host can reach `api.themoviedb.org` |
| That doesn't look like a token or key, after entering a plex.tv/link code | A bug in 1.0.0 and 1.1.0. Run the 1.1.1 script with `--plex` |
| Plex refused the token | `sudo plex-date-fixer --plex`, signing in as the server owner |
| Plex accepted a test change but still reports the old date | Nothing else was changed. Check the token is the owner's; otherwise this Plex version ignores the edit |
| Recently Added looks the same after applying | Reload the Plex app: it keeps the row for a while |

## Roadmap

- Leave titles alone by Plex label or collection
- Count a title as watched when a Plex Home user has watched it
- Music libraries
- Card and HTTPS address in docker-dashboard
- Notification when a scheduled run fails
