# Changelog

All notable changes to keep-to-wallabag (Docker edition: installer + app) are documented here.
Author: netgeek1 & Claude (Anthropic). Format follows Keep a Changelog; versions follow Semantic Versioning.

## [1.0.0] - 2026-12-21

### Added
- `keep-to-wallabag-installer.sh`: self-contained menu installer (app source embedded) on the standard pattern: wizard, encrypted vault, non-root service account, hardened compose, backups (host and portable), docker-dashboard entry, self-test, standalone build. Host-agnostic.
- App container (Flask): web UI with Dashboard, Links, Needs you, Browser and Settings. Upload Google Takeout zips (several at once) or paste URLs.
- Takeout parser: Keep link previews and URLs in text, checklists and titles. Tracking parameters stripped, deduped across notes and uploads, labels merged. Pinned becomes starred, archived becomes read, trashed is skipped. Notes without links are kept and download as a Markdown zip.
- Import pipeline with three modes (server then browser, browser only, server only). Saved entries are checked by HTTP status, wallabag's "can't retrieve" text and minimum text length. `keep-import-failed` tag added on failure and removed once fixed. Existing wallabag entries are left alone.
- Browser container: Chromium (not headless) on Xvfb with noVNC (proxied behind the web UI login) and a persistent profile. The app drives it over DevTools: load, wait for self-clearing check pages, scroll for lazy content, send the rendered HTML to wallabag (PATCH on the existing entry). Sign-in pages and CAPTCHAs are flagged, never worked around.
- Internet Archive fallback for 404/410 pages and dead hosts.
- Needs you workflow: open a page in the visible work tab, sign in or finish the check yourself, then Save this page. The entry for the original Keep URL is updated.
- Recheck pass that re-reads entries from wallabag and fixes statuses and tags.
- Low-disk-space banner at 10% free or less, in the installer menu and the web UI, with cleanup options (uploaded zips, rotated logs, temporary files, database compaction; images and build cache from the installer). Superseded images are removed after every build.
- CSV export of all links or problem links; diagnostics report with secrets removed.
