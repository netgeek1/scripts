# Changelog - ssh-user-toolkit.sh

All notable changes. Semantic versioning. Author: netgeek1 & Claude (Anthropic)

## [1.0.0] - 2026-12-19

Initial release. Merges `add-sudo-user.sh` (2025.10.28-002), `deploy-sshd-hardening.sh` (20251029-1317) and `password-generator.sh` into one menu and CLI tool.

### Added
- Interactive menu plus subcommands: `verify`, `deploy`, `add-user`, `grant`, `genpass`, `rollback`, `cleanup`.
- Auto-rollback timer after a deploy (`systemd-run`, with a `setsid` fallback); confirm with `KEEP`.
- Full-config snapshots (`sshd_config` + `sshd_config.d/`) with pruning; the `rollback` command.
- Lockout guard: refuses to deploy when no `sshusers` member has keys.
- Include-order and drop-in precedence warnings; `--debug` shows where each value is set.
- Version-aware crypto filtering via `ssh -Q`, including ML-KEM KEX on OpenSSH 9.9+.
- Socket-activation handling for Ubuntu 22.10+ and `/run/sshd` creation.
- `add-user`: `--github` key import, `--key-file`, non-interactive flags, generated password, sudo/wheel detection, useradd fallback.
- `genpass`: `-w/-d/-p/-n/-q` flags, wordlist validation, optional `WORDLIST_SHA256` pin.
- Disk-space banner (10% free or less) and the `cleanup` command.
- Real logging to `/var/log/ssh-user-toolkit.log` (the old script claimed to log but didn't).
- Environment validation for `SSH_PORT`, `ROLLBACK_SECONDS`, `SSH_GROUP`.

### Changed
- Drop-in renamed `99-hardening.conf` -> `00-hardening.conf` (first match wins); the legacy file is migrated and its AllowGroups merged.
- Deploy preserves the current SSH port(s) instead of forcing `Port 22`.
- `KbdInteractiveAuthentication no` added (or `ChallengeResponseAuthentication` on older OpenSSH).

### Fixed
- add-user overwrote an existing `authorized_keys` (`cat >`); keys are now validated, deduplicated and appended.
- `eval echo ~user` replaced with `getent passwd`; recursive home `chown` removed.
- Duplicate `usermod -aG sshusers` removed.
- Hardening verify kept only the last `AllowGroups`/`Port` value from `sshd -T` (one line per entry).
- `sshd -T` failures were silent (everything showed as "missing"); now a hard error.
- `((total++))` under `set -e` latent abort.
- Multiple `grep -q` pipes under `pipefail` (SIGPIPE race) rewritten.
- Hardcoded `systemctl reload ssh` failed on RHEL (`sshd` unit).
- `DebianBanner` broke `sshd -t` on non-Debian OpenSSH.
- genpass: `$RANDOM` modulo selection replaced with `/dev/urandom` rejection sampling.
- genpass: wordlist in world-writable `/tmp`, downloaded with `curl -s` (no `-f`) and never validated.
- genpass: `genpass 6 PCI` ignored the profile; lowercase profile names became the delimiter.
- genpass: a symbol could equal the delimiter; `bc` dependency removed.
- Script header issues: duplicate shebang, mismatched version strings, inconsistent author.
