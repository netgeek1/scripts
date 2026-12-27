# Changelog

## installer v1.2.0 / app v1.2.0 - 2026-12-27

- **Leave alone works on many titles at once**: tick titles across pages, a whole page, or everything matching a search.
- **The preview stays open** and updates in place. Before, one click discarded it and asked for a new one.
- **New Left alone tab**: every title marked, in all libraries, with search and *Include again*.
- Leaving an episode alone now also shows right away how its season and show are dated.

## installer v1.1.1 / app v1.1.0 - 2026-12-27

- **Fixed: signing in with a plex.tv/link code always failed** with "That doesn't look like a token or key". The code was
  accepted, but the installer lost the token, so the web page stayed disconnected. Affected 1.0.0 and 1.1.0.
- After an install, `--plex` or `--tmdb`, the installer now says whether Plex and TMDB really connect, and why not.
- `--plex` and `--tmdb` also update an older install, so one command is enough.

## installer v1.1.0 / app v1.1.0 - 2026-12-26

- **Watched titles only**: a separate action that moves watched movies, TV shows or both to their release date and changes
  nothing else, in any library. Option for only shows watched to the end. On the Dates tab, in menu D, and as
  `--watched all|movies|tv` and `--complete-shows` with `--preview` or `--fix`.
- Titles moved this way stay put when the library rules run later. Undo puts them back.
- An existing 1.0.0 install is upgraded in place: settings, history and undo are kept.

## installer v1.0.0 / app v1.0.0 - 2026-12-26

First version.

- Movies get their digital or disc release date from TMDB, episodes their air date; seasons and shows follow.
- Rebuild window per library; titles added later keep their real added date.
- Optional rules per library: release date once watched, earlier date for replaced or upgraded files.
- Preview with Recently Added before and after, per-title *Leave alone*, CSV download.
- Apply tests one title first and checks every title afterwards. Every run can be undone.
- Optional schedule.
- Self-contained Docker menu installer: plex.tv/link sign-in, encrypted vault, portable backups, low disk space banner
  and cleanup, removal of its own superseded images.
