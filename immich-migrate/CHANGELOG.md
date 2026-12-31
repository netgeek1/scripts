# Changelog: immich-migrate.sh

Author: netgeek1 & Claude (Anthropic). Format: [Keep a Changelog](https://keepachangelog.com), semantic versioning.

## [1.1.0] - 2026-12-31

### Added
- **Step 1, own folders** (menu 8/9, `own-upload`):
  - `immich-go upload from-folder` from one or more local folders or Windows/SMB shares
  - every source mounted read-only and write-tested
  - folder names as tags and/or albums (`NONE`/`FOLDER`/`PATH`), date from file name
  - every upload tagged `source/own` plus an immich-go session tag
  - dry run → summary (including skipped local duplicates) → confirmation → upload
- **Order guard:** the Takeout import refuses to start before an own-folder
  upload until you type `TAKEOUT` (non-interactive: `ASSUME_TAKEOUT_FIRST=yes`).
- **Step 3 report** (menu 14, `report [--all]`): read-only CSV of date / GPS /
  description that the Takeout JSON has but your file (checked with exiftool)
  and Immich don't. Actions: `FILL` / `GUESS` / `KEEP` / `SAME`.
- **Fill** (menu 15, `fill`):
  - writes only `FILL` rows (`GUESS` on opt-in); existing values never overwritten
  - preview and confirmation first
  - re-checks each value against the report before writing
  - undo CSV written before each change; one update per asset
- **Undo** (menu 16, `undo [csv]`) for dates and descriptions. GPS that was empty
  before is listed for manual removal, because the API can't clear it.
- **Guard around the Takeout import:** snapshot of the tags and albums of all
  own-folder assets, re-applied (and verified) when immich-go replaces a
  same-name file with a larger Takeout copy. The dry run lists those files first.
- **Album repair** for the immich-go 0.32.0 bug where one duplicate file makes
  Immich reject the folder's whole album (HTTP 400, empty asset ID).
- **Tag verification** after the own-folder upload: waits for Immich's queues,
  re-applies tags lost when metadata extraction replaces the asset's tags, and
  verifies.
- **Selftest** (menu 25, `selftest [vX.Y.Z]`): about 20 generated photos and a
  Takeout zip against a throwaway Immich on its own port and folders; 43 checks.
  Can test another Immich release before upgrading.
- **Disk-space banner** at ≤ 10 % free (`DISK_WARN_PCT`) with a cleanup menu
  (menu 24, `cleanup`). Superseded Immich images are removed after each deploy.
- **Database version check** on deploy: stops on a Postgres major mismatch and,
  only after you type `EMPTY`, moves the old database folder aside.
- Prerequisites: exiftool, python3, cifs-utils. Embedded stdlib-only Python
  helper (`lib/immich-migrate-helper.py`, written at run time).
- Author line and MIT license. README.md, QUICKSTART.md, CHANGELOG.md, LICENSE.

### Changed
- **Deploy uses the compose/env of the pinned release** (default **v3.4.3**,
  menu 7), not "latest". "Latest" is now Immich v4 with Postgres 19, which
  immich-go 0.32.0 doesn't support. A state file with a bare major (`v3`) is
  migrated to v3.4.3.
- Uploads refuse to run against an Immich major newer than v3
  (`ALLOW_UNSUPPORTED_IMMICH=yes` overrides).
- Deploy refuses to downgrade a running Immich and reports whether the running
  version matches the pin.
- The Takeout import waits until Immich has finished processing earlier uploads,
  because immich-go's name and date comparison depends on it.
- The menu is renumbered to show the migration order (own folders 8-9,
  Takeout 10-13, report/fill/undo 14-16; operations moved to 20-25).
- immich-go runs are summarised (counters, replaced files, errors) after each
  dry run and live run.

### Fixed
- `cmd | grep -q` under `pipefail` could report "not found" wrongly, because
  grep exits early (SIGPIPE). Affected `remote_exists`, the docker-group check,
  the Immich ping and the port check (present since 1.0.0).
- The helper now retries when the server drops a connection.

## [1.0.0] - 2026-10-07

### Added
- Initial release: prerequisites, Immich deploy, storage modes
  (local / local+backup / cloud-mount), OneDrive / DreamObjects / SFTP backends
  with optional crypt, Takeout fetch / verify / import with immich-go, nightly
  cloud backup timer, status, logs, uninstall.

---

## Roadmap / outstanding (after 1.1.0)

1. **Immich v4:** move the pin once immich-go publishes a release with v4
   support. Run `selftest v4.x.y` first. The v4.0.1 canary (2026-12-31) showed
   uploads working but tags unreliable.
2. **Drop the album-repair workaround** once an immich-go release includes the
   "don't send empty asset IDs" fix (merged upstream after 0.32.0, unreleased).
3. **Report on edited / recompressed copies:** list Review Duplicates groups
   where Immich's auto-select (largest file) would trash your named copy.
4. **SMB mounts** are untested against a real Windows share (the test host has no
   CIFS support). The read-only bind-mount path they use is tested.
5. **cloud-mount mode** was not retested in 1.1.0.
6. **Timezones:** filled dates are written in UTC (as Takeout stores them). Check
   a few in Immich after filling.
7. **Name choice for duplicates inside your own folders:** immich-go keeps
   whichever copy it reads first. Option to prefer non-"copy" names or a
   ban-file pattern.
8. **GPS undo:** Immich's API can't clear coordinates, so this stays a manual step.
9. **TrueNAS SCALE** support (the script uses apt and systemd).
10. **Disk banner in Immich's web UI:** not possible without changing upstream
    Immich; the banner is in the installer menu only.
