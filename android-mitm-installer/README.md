# android-mitm

This tool runs an **Android emulator with the Google Play Store** in Docker on Ubuntu, so you can intercept app traffic.

- **Screen:** the device's screen and touch input in your browser (ws-scrcpy).
- **Dashboard:** a web page for controlling the emulator.
- **mitmproxy:** captures HTTP/HTTPS traffic in two ways:
  - **explicit proxy** mode
  - **WireGuard** mode, which captures all traffic, including apps that ignore the proxy setting

A single self-contained, menu-driven installer, `android-mitm-installer.sh`, installs and manages it all. It follows the same pattern as
`docker-base-install.sh` and switch-dashboard, and the app source is embedded in the script.

Author: netgeek1 & Claude (Anthropic) · License: MIT

## What you get

| Piece | What it is | Default access |
|---|---|---|
| **Emulator** | Android 11 (API 30), `google_apis_playstore` x86_64, KVM-accelerated, headless. Downloaded at build time straight from Google's SDK repository, checksum-verified | runs inside the `android` container |
| **Screen** | [ws-scrcpy](https://github.com/NetrisTV/ws-scrcpy) v0.8.1 for screen, touch and keyboard in the browser | `http://<host>:8000/` (login) |
| **Dashboard** | Status and one-click actions (see below) | `http://<host>:8090/` (login) |
| **mitmweb** | mitmproxy 12.2.3 web UI with two modes: `regular@8080` (explicit proxy) and `wireguard@51820` | `http://<host>:8081/` (mitmweb password) |
| **Caddy** | Front door: handles basic auth and serves the optional HTTPS subdomains with your wildcard cert | LAN ports + `https://android.<domain>`, `https://android-screen.<domain>`, `https://mitm.<domain>` |
| **ADB** | The emulator's adbd, published on the LAN | `adb connect <host>:5555` |

### Dashboard actions

- **Emulator:** start, stop, cold-boot restart, reboot Android, factory reset.
- **Baseline:** **Save clean baseline** and **Reset to baseline**, using a named emulator snapshot.
- **Root:** **Root with Magisk** runs [rootAVD](https://gitlab.com/newbit/rootAVD) and patches the persistent copy of the system image.
- **Install CA (system):** adds mitmproxy's CA to `/system/etc/security/cacerts`, so *all* apps trust it. As root, it overlays that
  folder with a tmpfs holding the stock CAs plus mitmproxy's. It takes effect at once (no reboot) and is checked before the action reports
  success. A Magisk boot script re-applies it after every boot, and the dashboard does too as a backstop. **Install CA (user)** is also available.
- **Explicit proxy:** on/off. This sets `10.0.2.2:8080` as Android's global HTTP proxy.
- **WireGuard:**
  - opens the WireGuard app's page in the Play Store
  - pushes a ready-made client config (Endpoint `10.0.2.2:51820`) to `Download/`
  - downloads `wg.conf`
- **Apps:**
  - install an APK by drag and drop
  - logcat download
  - screenshot
  - emulator log
- **Flows:**
  - lists the rolling `.mitm` capture files
  - downloads them, converts them to **HAR**, deletes them
  - starts a new file

## Why API 30 and Magisk

Google Play images are production builds, so `adb root` does not work on them. As a result, apps ignore a user-installed CA unless they opt in.

To get full HTTPS interception with the Play Store kept, the installer does three things:

1. It roots the image with **Magisk via rootAVD**. The patched ramdisk lives in a persistent copy of the system image under `DATA_DIR/system-images`.
2. It installs the mitmproxy CA as a **system** CA by mounting a tmpfs over `/system/etc/security/cacerts` as root. The certificate and
   script live in `/data/adb/ami-ca`, and `/data/adb/service.d/ami-ca.sh` re-applies them at boot.
3. It uses **API 30 (Android 11)**. That version still reads system CAs from `/system/etc/security/cacerts`. From Android 14 (API 34) on,
   CAs come from the Conscrypt APEX module, and this overlay is not enough.

Apps that use **certificate pinning** still refuse mitmproxy's certificate. That needs per-app work, for example Frida, which is out of scope here.

## How it fits together

```
 browser ──► Caddy ──► android container ──────────────────────────────┐
             (auth,    ├─ dashboard (python, :8090)                    │
              HTTPS)   ├─ ws-scrcpy (node, :8000) ──► adb ──► emulator │ shared network
                       ├─ emulator (qemu/KVM) ── 10.0.2.2:8080 / :51820 ─► mitmproxy container
                       └─ socat :5556 ──► adbd (ADB on the LAN)        │ (mitmweb :8081)
                                                                      ─┘
```

- **Network sharing.** mitmproxy shares the android container's network namespace. The emulator's `10.0.2.2` alias for the host loopback
  therefore reaches mitmproxy directly, for both explicit proxy and WireGuard.
- **Least privilege.** All containers run as the `androidmitm` service account (nologin, not in the docker group). They use `cap_drop: ALL` and
  `no-new-privileges`; mitmproxy and Caddy also run with a read-only root filesystem. The android container gets `/dev/kvm` (and
  `/dev/dri` for `GPU_MODE=host`) plus the matching group IDs.
- **Secrets.** The login and mitmweb passwords live in an **encrypted vault** (`systemd-creds`/TPM or OpenSSL). The installer injects them at
  start, and they are never written to the compose file. mitmweb reads its password from `config.yaml` in its private configuration
  folder, never from a command line.

## Requirements

- Ubuntu or Debian, **amd64**, bash 4.4 or later, root (the script re-runs itself with sudo).
- **Hardware virtualization**: `/dev/kvm`. Bare metal is best. On a Hyper-V VM, enable nested virtualization with
  `Set-VMProcessor -VMName <vm> -ExposeVirtualizationExtensions $true` while the VM is powered off.
- About **20 GB** of free disk space: the image is about 4 GB, the system image copy about 1.5 GB, plus the AVD and flows.
- RAM: `AVD_RAM_MB` (default 4 GB) plus about 2 GB.
- Docker is installed from download.docker.com if it is missing.

## Install

```sh
sudo ./android-mitm-installer.sh            # interactive menu; choose 1) Full install
# or unattended with defaults (pixel_4, 4 GB, 4 vCPU, LAN ports, login 'admin', generated passwords):
sudo ./android-mitm-installer.sh --install --yes
```

The first build downloads the emulator and the Google Play system image and builds ws-scrcpy. Expect 10–20 minutes.

On the first start, the system image is copied into `DATA_DIR`, which takes about a minute. The emulator then cold-boots, which takes 1–3 minutes.

Generated passwords are shown once and saved to `/etc/android-mitm/initial-passwords` (root-only). After that, run the tool as
**`sudo android-mitm`**.

Then follow **QUICKSTART.md** to go from a fresh device to full capture.

## HTTPS subdomains with your wildcard cert

```sh
sudo android-mitm --set DOMAIN domain.com
sudo android-mitm --set TLS_CERT_FILE /etc/ssl/wildcard/fullchain.pem
sudo android-mitm --set TLS_KEY_FILE  /etc/ssl/wildcard/privkey.pem
sudo android-mitm --apply
```

- **Default addresses:** `android.<domain>` (dashboard), `android-screen.<domain>` (screen) and `mitm.<domain>` (mitmweb). Change them with
  `SUB_DASHBOARD`, `SUB_SCREEN` and `SUB_MITMWEB`.
- **DNS:** point the names at the host, for example with Pi-hole local DNS records.
- **Certificate files:** if `TLS_CERT_FILE` is left empty, Caddy uses its own internal CA (browser warning).
- **Renewals:** when you renew the cert files, run `--restart` so Caddy reloads them.

## Settings

Every setting can be changed with `--show-config`, `--set KEY VALUE` (validated) and `--apply`, or through menu 2. The main ones:

| Key | Default | Notes |
|---|---|---|
| `AVD_DEVICE` | `pixel_4` | `pixel_4`, `pixel_5`, `pixel_6`, `pixel_tablet` |
| `AVD_RAM_MB` / `AVD_CORES` | `4096` / `4` | applied on the next emulator start |
| `AVD_DISK_MB` | `8192` | the data partition size takes effect on a factory reset |
| `GPU_MODE` | `swiftshader_indirect` | `host` passes `/dev/dri` (faster; needs a GPU and drivers; snapshots may not work) |
| `ANDROID_API` | `30` | 30–35; changing it rebuilds the image. 34+ makes the system-CA method unreliable |
| `PORT_DASHBOARD` / `PORT_SCREEN` / `PORT_MITMWEB` | `8090` / `8000` / `8081` | LAN ports (Caddy) |
| `DOMAIN`, `SUB_*`, `TLS_CERT_FILE`, `TLS_KEY_FILE` | empty | HTTPS subdomains |
| `ADB_EXPOSE` / `ADB_PORT` | `yes` / `5555` | `adb connect <host>:5555`; accept the debugging prompt on the screen |
| `PROXY_EXPOSE` / `PROXY_PORT` | `no` / `8080` | also offers mitmproxy to other LAN devices |
| `FLOW_KEEP` / `FLOW_ROTATE_MB` | `50` / `512` | a new flow file starts on each mitmproxy start, each day, or at this size |
| `AUTH_USER` | `admin` | basic auth on the dashboard and screen (empty = no login) |
| `MEM_LIMIT` | empty | memory cap for the android container, for example `8g` |
| `BASE_IMAGE`, `NODE_IMAGE`, `MITM_IMAGE`, `CADDY_IMAGE`, `WS_SCRCPY_REF` | pinned | pin by tag or `@sha256:` digest |

## Command line

```
--install | --apply | --rebuild | --start | --stop | --restart | --status | --logs [N] [android|mitmproxy|caddy]
--settings | --show-config | --set KEY VALUE | --password login|mitmweb
--emu start|stop|restart|reboot|wipe|snapshot_save|snapshot_load|proxy_on|proxy_off|ca_user|ca_system|root|wg_push|wg_store|flows_rotate
--export-ca [OUT] | --backup [--with-avd] | --restore FILE | --rekey | --uninstall
--self-test | --app-self-test | --build-standalone OUT | --dry-run | --yes | --source DIR | --confirm KEYWORD
```

## Backups

`--backup` saves the settings, the vault and the **mitmproxy CA and WireGuard keys** as a small, host-bound archive. Restoring it keeps
devices that already trust the CA working.

`--backup --with-avd` also includes the emulator: the rooted system image, the AVD and the Google sign-in. That backup is several GB, and the
installer offers to stop the stack first so the disk images are consistent.

Backups contain the CA private key, so keep them private.

## Files

| Path | Contents |
|---|---|
| `/etc/android-mitm/android-mitm.conf` | settings (0600) |
| `/etc/android-mitm/secrets.enc` | encrypted vault |
| `/opt/android-mitm/docker-compose.yml`, `caddy/Caddyfile` | generated |
| `/opt/android-mitm/src/` | build context (Dockerfile + app) |
| `DATA_DIR/home/.android/avd/` | the AVD, including snapshots |
| `DATA_DIR/system-images/` | persistent system image copy (patched by rootAVD) |
| `DATA_DIR/mitm/` | mitmproxy CA (`mitmproxy-ca*.pem`), `wireguard.conf`, `config.yaml` |
| `FLOWS_DIR/` | `flows-YYYYMMDD-HHMMSS.mitm` (+ `.har`) |
| `/var/log/android-mitm/installer-*.log` | installer run logs |

## Troubleshooting

- **The emulator stays "down":** check `KVM` in the dashboard and `sudo android-mitm --logs 200 android`. The emulator's own log is in
  the dashboard (Emulator log) and in menu 9 → 6.
- **mitmproxy is down after restarting only the android container:** mitmproxy shares its network namespace. Always restart the whole stack with
  `--restart`, never `docker restart` on one container.
- **Apps still fail TLS:** confirm Status shows *CA (system): active*. If it does, force-stop and reopen the app; if it still fails, the app
  probably pins its certificate.
- **Install CA (system) fails:** the action prints diagnostics (Magisk version, mounts, files). The usual cause is that Shell has no root:
  open Magisk → Superuser and allow Shell, then retry.
- **Build fails downloading the emulator or system image:** the image build fetches them from dl.google.com and verifies size and
  checksum. If the log says the download keeps arriving corrupted, something on the path is altering it. A firewall's antivirus, web filter
  or TLS inspection is the usual cause, so exempt dl.google.com. You can also point the build at a mirror with `--build-arg EMULATOR_URL=`
  or `SYSIMG_URL=`.
- **Explicit proxy and WireGuard together:** don't use both. Turn the proxy off while the WireGuard tunnel is on.
- **Root with Magisk** prints rootAVD's own output in Activity. After the automatic cold boot, open Magisk on the screen and accept
  *Additional setup* if it asks. Root actions from the dashboard prompt a **Superuser request** for *Shell*: tap Grant.
- **ws-scrcpy shows no device:** wait until the emulator status is *running*, then reload the page.

## Credits

- [mitmproxy](https://mitmproxy.org) (MIT)
- [ws-scrcpy](https://github.com/NetrisTV/ws-scrcpy) (MIT), [scrcpy](https://github.com/Genymobile/scrcpy) (Apache-2.0)
- [rootAVD](https://gitlab.com/newbit/rootAVD) (GPL-3.0-or-later) and [Magisk](https://github.com/topjohnwu/Magisk) (GPL-3.0); both are downloaded at build time, not bundled
- [Caddy](https://caddyserver.com) (Apache-2.0)
- the Android Emulator and system images (Android SDK License)
