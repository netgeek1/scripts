# Changelog

All notable changes to sofa-mediashelf-installer are documented here.
Author: netgeek1 & Claude (Anthropic). Format follows Keep a Changelog; versions follow Semantic Versioning.

## [1.1.0] - 2026-12-22

### Fixed
- Sofa showed "Registration failed" when it was opened by IP while configured with a name, or when `SOFA_URL` lacked the port. The host's IP addresses and short name are now detected and accepted together with the port, next to the configured name.

### Added
- Menu A (Addresses), also under Settings > D, and `--addresses`: every address that works, automatic IP and port, names, host IP choice, ports, and accepting an address Sofa refused.
- Settings `SOFA_LAN_ACCESS` (default `yes`) and `HOST_IP` (default: detect).
- `--status` and the start summary list all working addresses and warn when Sofa refused one.

### Changed
- `SOFA_URL` and `MEDIASHELF_URL` with this host's own IP or name always use the published port.

## [1.0.0] - 2026-12-21

First release.

### Added
- Menu and command-line installer for Sofa and MediaShelf, one or both, on any Ubuntu or Debian Docker host.
- Published images by default (Sofa `edge`, MediaShelf `0.1.14`), or a local build from the GitHub source, with optional yt-dlp for MediaShelf.
- One TMDB token for both apps, checked with TMDB when it is entered.
- Login in front of MediaShelf, with an optional exception for the clipper browser extension.
- HTTPS with your own certificate (nightly pickup after renewal) or a local certificate authority, or plain HTTP behind your own proxy.
- Encrypted vault, unprivileged service account, read-only containers.
- Port conflict detection that names what holds the port and suggests a free one.
- Updates with a safety copy and automatic rollback of image and data.
- Host and portable (passphrase-encrypted) backups, daily schedule, stale-backup warning, restore onto an empty host.
- Low disk space banner at 10% free, disk report and cleanup, automatic removal of superseded images.
- docker-dashboard entries for both apps.
- Dry-run mode and 40 self-tests.
