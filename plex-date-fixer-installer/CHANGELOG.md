# Changelog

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
