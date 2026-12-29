# Changelog

All notable changes to keepnotes (installer + app) are documented here.
Author: netgeek1 & Claude (Anthropic). Format follows Keep a Changelog; versions follow Semantic Versioning.

## [1.0.1] - 2026-12-21

### Fixed
- The app image failed to build: pywebpush 2.5.0 needs cryptography 47 or newer, but cryptography was pinned to 46.0.3 (pip: "ResolutionImpossible"). `app/requirements.txt` now pins the complete resolved set (direct and transitive, cryptography 51.0.1), checked on CPython 3.13 for amd64 and arm64.

### Added
- Installer self-test: fails if any app requirement is not pinned to an exact version.

## [1.0.0] - 2026-12-21

First release. keepnotes replaces the keep-to-wallabag tool: instead of sending Keep's links to wallabag, it is a self-hosted Keep with saved copies of the linked pages built in.

### Added
- `keepnotes-installer.sh`: self-contained menu installer with the app embedded, on the standard pattern. Includes:
  - wizard, encrypted vault, non-root service account and hardened two-container compose;
  - backups (host and portable), docker-dashboard entry, self-test and standalone build;
  - host-agnostic: runs on any Docker host.
- The first admin account comes from the installer (`AUTH_USER`); `--password` sets it in the vault and in the running app. `COOKIE_SECURE` setting for HTTPS-only setups.
- Notes:
  - text notes and checklists (Enter, Backspace, Tab indent, drag reorder, paste as items, collapsible checked items, text/list conversion);
  - 12 Keep colours, light and dark themes;
  - pin, archive, and trash with undo and auto-empty after 7 days;
  - labels, images, make a copy;
  - search with filters (lists, images, URLs, reminders, colour, saved-page text);
  - grid/list views, drag-to-reorder, keyboard shortcuts.
- Users and sharing: session sign-in with scrypt-hashed passwords, CSRF header, sign-in throttling; admin user management; collaborators with per-user pin, archive, labels and reminders; change feed so edits from others appear within seconds.
- Links: preview cards (title, description, image stored locally) for every URL in a note. Saved readable copies are made in a built-in Chromium with Mozilla Readability 0.6.0, with images downloaded locally and served without scripts, sandboxed. A "Needs attention" list plus Browser view (noVNC) handles sign-in pages and CAPTCHAs by hand, and the Internet Archive covers dead pages.
- Reminders with repeats (daily, weekly, monthly, yearly), sent by web push (VAPID, service worker), ntfy, Gotify and SMTP email, with test buttons for each channel.
- Google Takeout import: text, lists with ticks, colours, pins, archive, labels, `Labels.txt`, timestamps, images (handles Takeout's .jpg/.jpeg name mismatches), link previews, collaborators matched by email, optional trashed notes. Re-import is safe.
- Export of a user's notes as JSON (re-importable) + Markdown + images.
- Installable PWA with an offline app shell and a local snapshot of the last-synced notes.
- Low-disk-space banner at 10% free or less, in the installer menu and the web UI (admins), with cleanup options. Superseded images are removed after every build.
