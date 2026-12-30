# Changelog

All notable changes to keep-to-wallabag are documented here.
Author: netgeek1 & Claude (Anthropic). Format follows Keep a Changelog; versions follow Semantic Versioning.

## [1.0.1] - 2026-12-21

### Fixed
- Pages that saved correctly were reported as failed with "HTTP 403". Some sites answer with an error status and still send the complete page, which wallabag saves fine. The content now decides (wallabag's "can't retrieve" text, or too little text); an error status alone no longer fails an entry. Run `check --failed-only` once to clear entries flagged by 1.0.0.

### Added
- `--strict-status` for `import` and `check`: count an HTTP error status as failed even when the content looks complete (the 1.0.0 rule).

## [1.0.0] - 2026-12-20

### Added
- Parse Google Takeout Keep exports from zip files or folders (multiple Takeout zips supported).
- Extract links from Keep link previews and from note text, checklist items and titles; strip tracking parameters; dedupe across notes.
- Map Keep labels to tags, pinned to starred, archived to read; skip trashed notes unless `--include-trashed`.
- `import` through the wallabag v2 API with OAuth password grant, token refresh, retries, exists check, rate limiting, `--limit` and `--dry-run`.
- Resumable state file with automatic backups (last 5 kept).
- Failed-fetch detection (HTTP status, wallabag placeholder text, minimum text length) with a `keep-import-failed` tag.
- `check` command that re-reads entries and adds or removes the failure tag.
- `fixup.html` fix-up page (Wayback links, entry links, tick boxes, "Open next unticked") and `failed.csv`.
- Export of notes without links to Markdown files.
- Low-disk-space banner at 10% free or less, with cleanup options for the tool's own files.
- Config from CLI options, environment variables, an ini file, or prompts.
