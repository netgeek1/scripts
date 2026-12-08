# android-mitm quick start

This guide goes from a fresh install to full HTTPS capture of Play Store apps. The steps are listed in the order that works.

## 1. Install

```sh
sudo ./android-mitm-installer.sh --install        # or the menu: sudo ./android-mitm-installer.sh → 1
```

Note the passwords it prints. They are also in `/etc/android-mitm/initial-passwords`, which only root can read.

Open the **Dashboard** at `http://<host>:8090/`. Wait until the header shows **emulator: running**. The first boot takes a few minutes.

## 2. Sign in to Google Play

1. Click **Screen** in the dashboard header to open ws-scrcpy.
2. Click the emulator to open its stream.
3. Open the Play Store and sign in.

Do this before rooting. Google sign-in on an emulator works best on an unmodified image.

## 3. Root with Magisk

1. Dashboard → **Interception → Root with Magisk**. Watch the progress under **Activity**.
2. rootAVD patches the system image, then the emulator shuts down and cold-boots by itself.
3. On the screen, open the **Magisk** app. If it asks for **Additional setup**, accept, and it reboots again.
4. Status shows **Root (Magisk): rooted**.

## 4. Trust the mitmproxy CA (system)

1. Dashboard → **Install CA (system)**.
2. A Magisk **Superuser request** for *Shell* appears on the screen. Tap **Grant** and choose **Forever**, so the CA can be re-applied
   after reboots without you.
3. No reboot is needed. Status shows **CA (system): active**. If an app was already open, force-stop and reopen it.

If the action fails, its output under **Activity** ends with diagnostics. Status shows *re-applying…* briefly after each boot while the
dashboard puts the CA back.

## 5. Choose how traffic reaches mitmproxy

**Option A: explicit proxy** (simplest)

- Dashboard → **Explicit proxy ON**. Android's global proxy becomes `10.0.2.2:8080`.
- Apps that ignore the system proxy (some games, Flutter apps, custom stacks) are **not** captured.

**Option B: WireGuard** (captures everything)

1. **WireGuard app (Play Store)** → install it on the screen.
2. **Push WireGuard config**. This puts `mitmproxy-wg.conf` in Download.
3. In the WireGuard app: **+ → Import from file or archive → Download → mitmproxy-wg.conf**, then switch the tunnel on and allow the VPN request.
4. Leave the explicit proxy **OFF** while the tunnel is on.

Open **mitmweb** from the dashboard header and sign in with the mitmweb password. Flows appear as you use apps.

## 6. Save a clean baseline

Once the device is signed in, rooted, trusts the CA and is set up the way you like:

- Dashboard → **Save clean baseline**.
- From then on, **Reset to baseline** returns the device to that state in seconds. Use it between test runs.

## Everyday use

| Task | Where |
|---|---|
| Install an APK | drag it onto the dashboard drop zone |
| Get logs | **Logcat (5000 lines)**, **Screenshot**, **Emulator log** |
| Captured traffic | mitmweb (live). **Captured flows** has the `.mitm` files; click **Make HAR** for browser tools |
| New capture file | **Start a new flow file**. This clears mitmweb's live list; the old file is kept |
| ADB from your PC | `adb connect <host>:5555`, then accept **Allow USB debugging** on the screen |
| CA for other devices | dashboard **CA .pem / .cer**, or `sudo android-mitm --export-ca` |

## Command-line equivalents

```sh
sudo android-mitm --emu root
sudo android-mitm --emu ca_system
sudo android-mitm --emu proxy_on          # or: --emu wg_store, --emu wg_push
sudo android-mitm --emu snapshot_save     # later: --emu snapshot_load
sudo android-mitm --status
```

## Changing the emulator

```sh
sudo android-mitm --set AVD_DEVICE pixel_6
sudo android-mitm --set AVD_RAM_MB 8192
sudo android-mitm --set AVD_CORES 6
sudo android-mitm --apply                 # the emulator cold-boots with the new settings
```

`AVD_DISK_MB` takes effect only after a **Factory reset**. A factory reset keeps root, because the patched ramdisk is in the system image copy.
It removes the Google sign-in, the apps and the CA setup. Repeat steps 2, 4 and 6 afterwards.
