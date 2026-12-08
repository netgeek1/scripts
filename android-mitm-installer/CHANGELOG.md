# Changelog

All notable changes, newest first. There are two components, versioned separately:

- **installer**: `SCRIPT_VERSION` in `android-mitm-installer.sh`
- **app**: `__version__` in `app/app.py`, which is also the image tag

Versions follow `MAJOR.MINOR.PATCH`.

## installer v1.0.1 / app v1.1.0 — 2026-12-08

### Fixed
- **Image build failed** at the SDK step with `Error on ZipFile unknown archive`. sdkmanager is gone: a new build-time helper,
  `app/tools/sdk-fetch.py`, downloads the emulator and the Google Play system image straight from Google's SDK repository.
  - It picks the newest stable archive and retries failed downloads.
  - It checks the size and checksum and tests the zip before unpacking.
  - When a download keeps arriving corrupted, it says so and names the usual cause (firewall antivirus/web filter/TLS inspection).
  - New build args `EMULATOR_URL` and `SYSIMG_URL` point the build at a mirror.
  - Java is no longer needed in the build.
- **Install CA (system) reported success, but the CA never became active.** The Magisk-module method did not apply on the rootAVD
  emulator, and the action did not check the result. It now:
  - mounts a tmpfs over `/system/etc/security/cacerts` as root (`su -mm`, global mount namespace) with the stock CAs plus mitmproxy's;
  - takes effect immediately, with no reboot;
  - verifies the certificate is visible before reporting success, and prints diagnostics when it is not;
  - registers a Magisk `service.d` boot script to re-apply it, and the dashboard re-applies it after each boot as a backstop;
  - marks the old `mitmproxy_ca` module for removal.

### Changed
- The dashboard shows *CA (system)* as **active**, **re-applying…** or **no**.
- Installer self-test: 45 checks (adds the embedded SDK fetcher). App unit tests: 20 (adds SDK manifest parsing and the device CA scripts).
- README and QUICKSTART updated for the new CA method and the build-download troubleshooting.

## installer v1.0.0 / app v1.0.0 — 2026-12-08 — first release

### Installer 1.0.0

**Standard pattern**
- Self-contained, menu-driven installer on the standard pattern (docker-base-install.sh / switch-dashboard).
- The app source is embedded as a checksummed payload. `--build-standalone` regenerates it from a source folder.

**Preflight**
- Checks for Ubuntu/Debian, amd64 and bash 4.4+.
- Checks **KVM**: loads `kvm_intel`/`kvm_amd`. If KVM is still missing, it stops and names the fix (BIOS VT-x/AMD-V, or Hyper-V nested virtualization).
- Warns about tight RAM and disk space.
- Installs missing prerequisites, and Docker CE with the compose and buildx plugins.

**Stack (three containers)**
- **android**: the emulator, ws-scrcpy, the dashboard and the ADB LAN forwarder. It gets `/dev/kvm` and the kvm group ID, plus `/dev/dri` and the
  render group IDs for `GPU_MODE=host`.
- **mitmproxy**: shares the android container's network namespace, so the emulator reaches it at 10.0.2.2.
- **caddy**: basic auth on the dashboard and screen, plain LAN ports, and optional HTTPS subdomains. It uses your wildcard cert files, or
  Caddy's internal CA when none are set.
- Every container runs as the `androidmitm` service account with `cap_drop: ALL` and `no-new-privileges`. mitmproxy and Caddy also have a
  read-only root filesystem.

**Settings**
- About 50 validated settings, including the emulator's device profile, RAM, vCPUs, disk, GPU mode and API level.
- Cross-checks between settings: duplicate ports, LAN ports colliding with 80/443, and half-set TLS pairs.

**Secrets**
- An encrypted vault (`systemd-creds`/TPM or OpenSSL) holds the login password and the mitmweb password.
- The login password is bcrypt-hashed for Caddy through the pinned Caddy image, with the password passed on stdin.
- The mitmweb password is injected at start and never written to the compose file.

**Commands**
- `--emu ACTION` runs the dashboard's actions from the shell: root, system/user CA, proxy, WireGuard, baseline save/load, factory reset (keyword WIPE).
- `--export-ca` copies out the CA certificate.
- `--backup [--with-avd]` and `--restore` handle host-bound archives: settings, vault and the mitmproxy CA, plus the whole emulator with `--with-avd`.
- Dry-run mode, typed confirmations, run logs (20 kept) and a lock file.
- Self-test with 44 checks, which also runs the app's unit tests from the embedded payload. `--app-self-test` runs them inside the built image.

### App 1.0.0

**Image**
- Ubuntu 24.04 base.
- Android emulator plus the **Google Play API 30 x86_64** system image.
- Pinned platform-tools r35.0.2.
- ws-scrcpy v0.8.1, built in a Node stage.
- rootAVD, downloaded at build time.

**Supervisor (`start.sh`)**
- Starts the dashboard first, so the health check passes while the system image is seeded.
- Keeps a persistent system image copy, so rootAVD's patched ramdisk survives image rebuilds.
- Writes the AVD config directly (no Java at runtime) and rewrites it from the environment on every start.
- Runs an emulator loop that responds to `hold` and `wipe` control flags.
- Shuts down gracefully on `docker stop`.

**Dashboard (Python standard library only)**
- Status: KVM, emulator, Android version, Magisk, system CA, proxy, WireGuard app, mitmproxy, screen, baseline.
- Actions run as background jobs, with live output under Activity.
- Root with Magisk (rootAVD).
- Install CA (system): a minimal Magisk module with `chcon` on the certificate, followed by a reboot.
- Install CA (user).
- Explicit proxy on/off (`10.0.2.2:8080`).
- WireGuard: Play Store link, plus a client config pushed to the device with Endpoint `10.0.2.2:51820`. The server's public key is derived
  with a built-in X25519 implementation that passes the RFC 7748 test vectors.
- Baseline snapshot save/load, factory reset, start/stop/restart/reboot.
- APK drag-and-drop install, logcat and screenshot downloads.
- Flow file list, download, HAR conversion, delete and rotate.
- POST and DELETE requests require an `X-Requested-With` header (CSRF guard behind basic auth).

**mitmproxy wrapper (`mitm-run.sh`)**
- Runs mitmweb in `regular@8080` plus `wireguard@51820` mode.
- The web password goes into `config.yaml` (0600), not onto a command line.
- Starts a new flow file on each start, each day, at `FLOW_ROTATE_MB`, or on request.
- Prunes to `FLOW_KEEP` files.
- A HAR conversion worker processes the files the dashboard queues.

**Tests**
- 12 unit tests: X25519 (RFC 7748), the WireGuard client config, AVD config merging and clamping, and flow-name validation.
