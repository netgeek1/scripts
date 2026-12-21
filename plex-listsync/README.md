# plex-listsync

Builds **Plex collections, playlists and watchlists from list websites and streaming services**, and can send
titles you don't own to **Radarr/Sonarr** or **Overseerr / Jellyseerr / Seerr**.

- **Kometa** does the collections, playlists and Radarr/Sonarr adds.
- The **plex-listsync app** adds what Kometa lacks:
  - more list sources: Trakt, streaming Top 10s, Plex watchlist RSS
  - streaming-service lists: catalog slices, plus your own My List, history and purchased library, read through a
    built-in browser you sign in to yourself
  - Plex watchlist adds and Seerr requests
  - per-person profiles, a schedule and a web UI
- safety tools: **Plan** (a dry run that shows what a run would change), **Test one list**, a **change journal**
  with **Undo**, and a **Diagnostics report**

It runs as three hardened Docker containers (app, Kometa, browser), installed and managed by one self-contained,
menu-driven installer: `plex-listsync-installer.sh`.

Author: netgeek1 & Claude (Anthropic) · License: MIT

```
 list sites ──► plex-listsync app ──► Kometa files (config.yml, collections, playlists) ──► Kometa ──► Plex
 (Trakt, TMDb,   │  resolves lists to TMDb IDs            runner in the kometa container   │  collections
  Netflix Top10, │                                                                           │  playlists
  JustWatch,     ├──► Plex watchlists (owner + Plex Home users)                              └► Radarr / Sonarr
  streaming      └──► Overseerr / Jellyseerr / Seerr requests for titles not in the library
  sessions, ...)
```

## Contents

1. [Requirements](#1-requirements)
2. [Install](#2-install)
3. [First-time setup, step by step](#3-first-time-setup-step-by-step)
4. [Getting each key and token](#4-getting-each-key-and-token)
5. [Web UI reference: every tab and option](#5-web-ui-reference-every-tab-and-option)
6. [List sources reference](#6-list-sources-reference)
7. [How a run works](#7-how-a-run-works)
8. [Installer reference: menu, CLI, settings](#8-installer-reference-menu-cli-settings)
9. [Security](#9-security)
10. [Files and backups](#10-files-and-backups)
11. [Known limits and risks](#11-known-limits-and-risks)
12. [Troubleshooting](#12-troubleshooting)

---

## 1. Requirements

| What | Needed for | Notes |
|---|---|---|
| Ubuntu or Debian host, amd64 or arm64, root/sudo | everything | Docker is installed for you if it's missing |
| About 3 GB RAM free | everything | Caps: app 384 MB, Kometa 2 GB, browser 1.5 GB |
| Plex Media Server + its token | everything except reading lists | The host must reach Plex over the network |
| TMDb account (free) | everything | All titles are matched on TMDb |
| Trakt account + a Trakt API app (free) | Trakt lists, Younify | Trakt VIP for Younify's streaming sync |
| Overseerr / Jellyseerr / Seerr | "request missing titles" | Optional |
| Radarr / Sonarr | "send missing titles to Radarr/Sonarr" | Optional |
| MDBList account (free) | MDBList list sources | Optional |
| Plex Pass | Plex watchlist RSS source | Optional |

## 2. Install

```sh
sudo ./plex-listsync-installer.sh              # interactive menu; choose 1) Full install
# or unattended, with defaults (port 8087, login 'admin' with a generated password):
sudo ./plex-listsync-installer.sh --install --yes
```

The installer does the following, in order:

1. Checks the OS and architecture and installs missing prerequisites. If Docker is missing, it installs Docker CE
   with the compose and buildx plugins from download.docker.com.
2. Creates the **`plexlistsync`** system account: nologin, no home folder, not in the docker group. All three
   containers run as this account.
3. Generates an **app encryption key** and the **web UI password**, and keeps both in an encrypted vault. The vault
   uses `systemd-creds` (bound to the TPM where there is one) or OpenSSL with a root-only key. Both values are
   injected when the containers start and are never written to the compose file. The app encrypts every API key,
   token, PIN and saved session with that key.
4. Copies the embedded source to `/opt/plex-listsync/src`. It builds the app and browser images, pulls the pinned
   Kometa image (`kometateam/kometa:v2.5.5`; 2.5.4 on 32-bit ARM, which 2.5.5 no longer supports), starts the containers and waits for the health checks.
5. If **docker-dashboard** is on the host, writes a custom-app entry for it (see below).
6. Installs itself as **`/usr/local/sbin/plex-listsync`**. From then on, run `sudo plex-listsync`.

The **web UI password** is printed at the end and also saved to `/etc/plex-listsync/initial-web-password`
(readable by root only). Delete that file once you've saved the password somewhere safe. Open
`http://<host>:8087/` and log in as `admin`.

**Updating:** run the new installer file with `sudo ./plex-listsync-installer.sh --apply`. Your data and
settings are kept.

### docker-dashboard

When docker-dashboard is installed (`DASHBOARD_LINK=auto`), the installer writes
`/opt/stacks/custom/plex-listsync/app.conf` with `MANAGED='no'`. Run `sudo docker-dashboard --apply` afterwards.

- docker-dashboard then adds the name (`https://lists.<domain>`), a card, the DNS entry, the wildcard certificate
  and health checks.
- It never starts, stops or rebuilds plex-listsync: this installer keeps doing that.
- If you edit the entry with docker-dashboard's own menu, this installer leaves it alone from then on.
- `DASHBOARD_LINK=no` turns this off, and `DASHBOARD_SUBDOMAIN` changes the name.

To reach the web UI only through the proxy, run `sudo plex-listsync --set BIND_ADDRESS 127.0.0.1`, then
`sudo plex-listsync --apply`. Keep the login on even behind the proxy: the app can act with your Plex token and
your streaming sessions.

---

## 3. First-time setup, step by step

Follow these in order. Every key and token below has its own how-to in [section 4](#4-getting-each-key-and-token).

> **The Save button.** Changes in the web UI are only kept when you press **Save** at the top right. "Unsaved
> changes" shows in orange until you do. The **Test** buttons use the saved settings, so save first.

**Step 1: Connections → Plex**
1. Enter the **URL** of your Plex server as this host reaches it, for example `http://192.168.0.10:32400`.
2. Enter the **Token**. See [4.1](#41-plex-url-and-token).
3. Enter the **Movie library** and **TV library** names exactly as they appear in Plex's sidebar.
4. Press **Save**, then **Test**. The test lists your libraries; check that both names match.

**Step 2: Connections → TMDb.** This is required: every title is matched on TMDb.
1. Paste the **API Read Access Token** (or the v3 API key). See [4.2](#42-tmdb-api-read-access-token).
2. Set **Language** (`en`) and **Region** (`US`).
3. Press **Save**, then **Test**.

**Step 3: optional connections.** Fill in only what you'll use, then press **Save** and **Test** each one.

| Connection | Needed for | How-to |
|---|---|---|
| Trakt | Trakt lists, Younify | [4.3](#43-trakt-api-app-client-id-and-secret) |
| Overseerr / Jellyseerr / Seerr | "request missing titles" | [4.4](#44-overseerr--jellyseerr--seerr-api-key) |
| Radarr / Sonarr | "send missing titles to Radarr/Sonarr" | [4.5](#45-radarr-and-sonarr-api-key-root-folder-quality-profile) |
| MDBList | MDBList list sources | [4.6](#46-mdblist-api-key) |

**Step 4: Profiles.** The server owner profile always exists.
- To use your Trakt data, press **Authorize Trakt** on your profile. See [4.3](#43-trakt-api-app-client-id-and-secret).
- For each Plex Home member, pick them next to **Add profile**, press it, and fill in the rest ([5.3](#53-profiles)).
- Press **Save**.

**Step 5: Sessions (streaming accounts)**
1. Press **Open browser**. A Chromium window opens in a new browser tab.
2. Go to the service (for example netflix.com) and **sign in yourself**, including 2FA.
3. Come back to Sessions and press **Save session** on that service's row.
4. If the service asks "Who's watching?", type your profile name in that service's **Profile** box and press
   **Save** at the top.
5. Press **Test**. It should report a number of titles. If it finds none, press **Debug**
   ([5.4](#54-sessions)).

**Step 6: Lists.** Press **Add list** for each list. Each list is either **Movies** or **TV shows**, because it
becomes a collection in one Plex library. For pages that mix both (My List, history), make two lists: one Movies,
one TV. Press **Preview** before **OK** to check the matched titles. Press **Save** when done.

**Step 7: Kometa & schedule.** Set when runs happen, and tick any built-in Kometa collections you want, such as
Oscars or Emmys.

**Step 8: First run, safely**
1. Read the safety notes in [7](#7-how-a-run-works).
2. Back up Plex's database first. Plex backs it up itself every few days (**Settings → Scheduled Tasks → Back up
   database every three days**); for a fresh copy, stop Plex and copy its `Plug-in Support/Databases` folder.
3. Press **Plan (dry run)** on the Dashboard. When it finishes, open **Plan & changes**: it lists, per list, every
   collection that would be created, every title that would be added or removed, and every Radarr/Sonarr add,
   Seerr request and watchlist add. Nothing is changed.
4. On **Lists**, press **Test** on one list. Kometa builds only that list's collection; its other outputs run too.
5. Check the collection in Plex. Not what you wanted? **Plan & changes → Undo...** on that run puts things back.
6. When happy, turn on the other lists and press **Run now**. Every run's changes are recorded and can be undone.

If anything goes wrong, press **Diagnostics report** on the Dashboard and send me the text.

---

## 4. Getting each key and token

### 4.1 Plex URL and token

**URL.** Use the address of the Plex server as this Docker host reaches it, for example `192.168.0.10`.
`https://` and Plex's default port **32400** are added when you leave them out, so that becomes
`https://192.168.0.10:32400`. Type a port only if you changed Plex's. If Plex runs in Docker on the same host, use
the host's LAN IP, not `localhost` (inside the container, `localhost` is the container itself).

**https and Plex's certificate.** plex-listsync talks to Plex over https by default.
- Plex's certificate is issued for `*.plex.direct`, not for your IP address, so it can't be checked when you
  connect by IP. **Check Plex's certificate** (under the URL) is therefore **off** by default.
- The connection is still encrypted; it just doesn't prove the server is your Plex, which on your own LAN is the
  usual trade-off.
- Turn the check on only with Plex's own `https://<ip-with-dashes>.<id>.plex.direct:32400` address. That address
  needs a DNS server that answers plex.direct names with private IPs: DNS-rebind protection, as on OPNsense, blocks
  it unless plex.direct is exempted.
- Type `http://` only if Plex's **Settings → Network → Secure connections** is **Disabled**. With **Required**,
  Plex drops plain http ("Connection reset by peer"). **Preferred** accepts both.

When the Test can't connect, it tries the host over http and https and on port 32400, and says which of these
applies.

**Token.** You need the **X-Plex-Token** of the server owner's account. Use one of these methods:

- **Method A (Plex's documented way)**
  1. Sign in to Plex Web App (`https://app.plex.tv`) as the server owner.
  2. Open any movie or episode in one of your libraries.
  3. Click the **⋯** (More) button, then **Get Info**.
  4. In the window that opens, click **View XML**. A new browser tab opens with the item's XML.
  5. Look at that tab's address bar. The URL ends in `X-Plex-Token=xxxxxxxxxxxxxxxxxxxx`. Copy the value after
     `X-Plex-Token=`.
- **Method B (if the token isn't in the URL; some Plex Web versions don't show it)**
  1. Signed in to `https://app.plex.tv` as the server owner, press **F12** to open the browser's developer tools.
  2. Go to **Application** (Chrome/Edge) or **Storage** (Firefox), then **Local Storage → https://app.plex.tv**.
  3. Copy the value of **myPlexAccessToken**.

Don't use the `PlexOnlineToken` from the server's `Preferences.xml`: Kometa's documentation warns against it.

Treat the token like a password: it gives full access to your Plex account. Paste it into **Connections → Plex →
Token**, then press **Save** and **Test**.

### 4.2 TMDb API Read Access Token

1. Create a free account at `https://www.themoviedb.org` (**Join TMDB**) and confirm your email address.
2. Log in, click your **avatar** (top right), then **Settings**.
3. In the left sidebar, click **API**. You can also go straight to `https://www.themoviedb.org/settings/api`.
4. If you don't have a key yet, request one. Choose personal / developer use, fill in the short form (a short
   description such as "personal Plex list sync" is enough), and accept the terms. Use a desktop browser: TMDb's
   form isn't made for phones.
5. On the API page, copy the **API Read Access Token**: the long value that starts with `eyJ`.
6. Paste it into **Connections → TMDb → API key or read token**, then press **Save** and **Test**.

The shorter **API Key** (32 characters) on the same page works too.

- plex-listsync accepts either one. Kometa accepts only the v3 API Key, but the Read Access Token contains it, so
  plex-listsync gives Kometa the key inside the token.
- The **Test** button says which kind you pasted and whether Kometa's key works.
- If the Test says there's no key for Kometa, paste the 32-character API Key instead.

### 4.3 Trakt API app (Client ID and Secret)

**Create the app (once):**
1. Log in at `https://trakt.tv`.
2. Go to `https://trakt.tv/oauth/applications` (**avatar → Settings → Your API Apps**), and click **New
   Application**.
3. **Name:** anything, for example `plex-listsync`. **Description:** optional.
4. **Redirect URI:** exactly `urn:ietf:wg:oauth:2.0:oob`. Leave the other fields empty.
5. Click **Save App**. Copy the **Client ID** and **Client Secret**.
6. Paste them into **Connections → Trakt**, then press **Save** and **Test**.

**Authorize a person (per profile):**
1. Go to **Profiles** and press **Authorize Trakt** on the profile.
2. Open the link shown (`https://trakt.tv/activate`) and enter the code shown. Approve.
3. The profile shows "authorized: <your Trakt username>" within a few seconds. Tokens refresh by themselves.

For public watchlists only, you can type a Trakt **public username** on the profile instead of authorizing.

**Younify (streaming history → Trakt):** this needs **Trakt VIP**. In the Trakt app, open **Settings →
Streaming Scrobbler** (Younify) and connect your services there. Trakt then holds your history and watchlist from
those services. plex-listsync reads them through your authorized Trakt profile.

### 4.4 Overseerr / Jellyseerr / Seerr API key

Seerr is the successor that merged Overseerr and Jellyseerr. All three use the same API, so pick any **Kind** in
the Connections tab.

1. Log in to Overseerr/Jellyseerr/Seerr as an administrator.
2. Go to **Settings → General**.
3. Copy the **API Key** (click the copy icon next to it).
4. In **Connections → Overseerr / Jellyseerr**, enter the **URL** (for example `http://192.168.0.10:5055`) and
   paste the **API key**. Press **Save** and **Test**.

**Seerr user ID (optional, per profile).** Requests are made as the API key's owner unless a profile has a Seerr
user ID. To find one, go to **Users** in Seerr and open the user; the number in the address bar
(`/users/5`) is the ID.

### 4.5 Radarr and Sonarr (API key, root folder, quality profile)

These are only used when a list sends missing titles to Radarr/Sonarr. Kometa adds them.

| Field | Where to find it in Radarr / Sonarr |
|---|---|
| **URL** | The address you open Radarr/Sonarr at, for example `http://192.168.0.10:7878` (Radarr) or `:8989` (Sonarr). Include the URL base if you set one, for example `/radarr` |
| **API key** | **Settings → General → Security → API Key** |
| **Root folder** | **Settings → Media Management → Root Folders**. Copy the path exactly as Radarr/Sonarr shows it, for example `/data/media/movies` |
| **Quality profile** | **Settings → Profiles**. Use the profile's exact name, for example `HD-1080p` |
| **Tag** | Any word. Titles added through plex-listsync get this tag (default `plex-listsync`), so you can find or remove them later |

### 4.6 MDBList API key

1. Log in at `https://mdblist.com`. You can sign in with Trakt.
2. Go to `https://mdblist.com/preferences/`, scroll down and expand **API Access**.
3. Copy the key into **Connections → MDBList → API key**, then press **Save**.

### 4.7 Plex watchlist RSS feed (Plex Pass)

1. In Plex Web, open **Settings** (wrench icon), then choose **Watchlist** in the left-hand list.
2. Generate the RSS feed for **your Watchlist**, or for your **friends' Watchlist**.
3. Copy the `https://rss.plex.tv/...` URL into a list with the **Plex watchlist RSS feed** source.

Plex Home members need their own Plex Pass for their own feed. There are reports of the feed returning at most
the latest 25 items. For your own full watchlist, the **Server owner's Plex watchlist** source (read by Kometa)
has no such limit.

---

## 5. Web UI reference: every tab and option

The top bar has the tabs, **Unsaved changes** (when you have edits), **Save**, and the app version.

### 5.1 Dashboard

| Item | What it does |
|---|---|
| **Run now** | One full run of every enabled list with the saved settings ([7](#7-how-a-run-works)) |
| **Run without Kometa** | Reads and resolves every list, writes Kometa's files, and does the Seerr and watchlist steps, but doesn't run Kometa. Use it to check lists without touching Plex collections |
| **Plan (dry run)** | Reads every enabled list and compares it with Plex, Radarr/Sonarr and the run memory. Shows what a run would change in **Plan & changes**. Changes nothing, not even the saved list results |
| **Diagnostics report** | One text report: versions, connection tests, every list with its last result and warnings, sessions, the last 10 runs, the change journal, Kometa's config and log tail, and the last run log. Keys, tokens, PINs, token URL parameters and Plex RSS IDs are removed; cookies are never included. **Copy** or **Download**. Read it before you share it: list names, titles, Plex user names and LAN addresses stay in |
| **Sync** card | Idle, or the step that's running |
| **Next scheduled run** | When the schedule fires next, or "schedule off" |
| **Kometa** card | The state of the Kometa runner: not running, running, last run OK, or the last exit code |
| **Lists** | How many lists are enabled, out of the total |
| **Remembered** | How many watchlist adds and Seerr requests plex-listsync remembers, so it doesn't repeat them |
| **Tasks** | Everything that works in the background (Run now, Run without Kometa, Plan, Test, Sync Plex Lists, Undo, watchlist removes and restores, adding picks, scheduled runs) waits its turn here, one at a time in the order asked, instead of failing with "a run is in progress". Shows the running task and its step, what's waiting (1st, 2nd... in line) and the last 5 finished (done, failed with the reason, cancelled). Asking for something already waiting or running doesn't add it twice. The header shows "Running: ..." while anything runs |
| **Cancel** (on a task) | A waiting task is removed. The running one stops at its next safe point: between lists, between Plex List changes, between steps, between undo changes; during Kometa, Kometa is asked to stop (it checks every 5 seconds). What it already changed stays and is in the change journal (**Plan & changes**), where it can be undone. Recent runs shows it as *cancelled*. Debug and Sessions → Test aren't queued: they run at once and wait for the built-in browser if a run is using it |
| **Recent runs** | The last 15 runs: start time, trigger (manual, schedule, cli, plan, test), result (OK, errors, cancelled), a summary per step, and how many changes were recorded |
| **Live log** + **Copy** | The current or last run's log, updated every 5 seconds. **Copy** puts it on the clipboard |

### 5.2 Lists

| Item | What it does |
|---|---|
| **Add list** | Opens the list editor (below) |
| **Export lists** | Downloads every list definition as JSON, without secrets |
| **Import lists** | Adds lists from an export. Lists whose name and type already exist are skipped |
| **Tick box** (first column), **Select all shown**, **Clear selection** | Select lists for the actions below; the header box selects or clears all |
| **Order** (⋮⋮ ▲ ▼) | Drag a list by its ⋮⋮ handle, or use the arrows. Runs go through the lists in this order. The same handles order Sessions, profiles and Plex Lists (the Plex Lists tab's order is also the order a run syncs them in). Press **Save** afterwards |
| **Turn on / Turn off** | Switches the ticked lists on or off. Press **Save** afterwards |
| **Edit selected** | The list editor for all ticked lists at once (two or more). Everything but name, type and source can be changed. A field where the lists differ shows *(mixed)* (empty box, half-ticked box, "(mixed)" choice). **Only what you change is applied**, to every ticked list; everything else stays as each list has it. For "shared with" and "watchlists" boxes, ticking or unticking one person adds or removes just that person on every list. Press **Save** afterwards |
| **Test selected** | One queued Test per ticked list (Dashboard → Tasks), with the Test options below |
| **Plan selected / Run selected** | Plan (dry run) or a run of just the ticked lists |
| **On** checkbox | Enables or disables the list without deleting it. Press **Save** afterwards |
| **Last result** | Item count and time of the last read, or "failed" (hover to see why) |
| **Edit / Copy** | Edit the list, or duplicate it (for example to make the TV twin of a Movies list) |
| **Test** | Runs this one saved list now, even if it's switched off: reads it, then Kometa builds **only its collection** (and its Radarr/Sonarr adds). Its Seerr and watchlist outputs run too; its playlist doesn't (use Run now). It changes Plex, and the changes are recorded for Undo. Needs a collection or Radarr/Sonarr output, and a name without `\|`. Options: **Use the saved titles** (don't read the source again: seconds instead of minutes for streaming lists) and **Run Kometa even if the collection already matches**. Without the second, Kometa is **skipped** when the collection in Plex already holds exactly the list's titles in its order, nothing Kometa is told has changed since it last built it (name, summary, visibility, sort, order...), and no missing titles would go to Radarr/Sonarr; the run log says why. Tick it after changing the collection by hand in Plex |
| **Plan** | Plan (dry run) for this one list |

**List editor: List section**

| Field | Meaning |
|---|---|
| **Name** | Becomes the collection and playlist name in Plex (plus the optional prefix from Kometa settings). It must be unique per type |
| **Type** | **Movies** or **TV shows**: which Plex library the collection goes into, and which titles are kept |
| **Enabled** | Read this list on runs |
| **Max items** | Cap on titles taken from the source. `0` = everything the source returns. Catalog sources always need a cap |
| **Summary** | Optional description shown on the collection/playlist in Plex |

**List editor: Source section.** Pick a **Source**; its own fields appear below it. [Section 6](#6-list-sources-reference)
describes every source and its fields.

**Collections and playlists, in Plex terms**

- A **collection** groups titles **inside one library**, like a shelf. It shows on the library's *Collections*
  tab and can also appear as a row on Home and Recommended. Everyone who has access to that library sees the same
  collection, including shared users. It isn't played as a sequence. A title can be in many collections, and
  deleting a collection never deletes the titles. This is what most lists should be, and it's the default.
- A **playlist** is an **ordered queue you play through**. It can mix movies and episodes from different
  libraries, and shows in the *Playlists* section in the sidebar. A playlist belongs to **one account**: Kometa
  makes yours and puts a copy in each user it's shared with, and each person's copy is their own. Use one when you
  want "play these in order", for example a franchise in watch order.

Both only ever contain titles you already own. The **Missing titles** option decides what happens to the rest.

**List editor: Outputs section**

| Option | Meaning |
|---|---|
| **Plex collection (owned titles)** | Kometa builds a collection of the titles you already own, in list order, labelled `plex-listsync`. It's kept in sync: titles that drop off the list leave the collection |
| **Show on Home** | Pins the collection as a row on your Plex Home |
| **Show on friends' Home** | Also pins it on shared users' Home screens |
| **Playlist** | Kometa also makes a playlist from the list |
| **Playlist shared with** | **all server users**, or chosen profiles (their **Plex user** must be set). The owner always gets it |
| **Add titles to these people's Plex watchlists** | Adds list titles to the chosen profiles' Plex watchlists: the server owner and Plex Home users only. Only for sources plex-listsync reads itself. Never removes anything |
| **only titles not already in the library** | With watchlist adds: skip titles you already own (recommended). In curated mode, curated mode decides instead |
| **Watchlist mode** | **all titles** (default): every title of the list goes on the watchlist. **curated: keep it short**: on each run the watchlist keeps only the person's **picks** (Full lists → Add to watchlist), the **newest N** titles of the source, and anything they **added themselves** (never touched). Everything else this source put on the watchlist is taken off: backed up first, recorded and undoable, and it stays in Full lists. A newest title you took off by hand isn't added back; the next one moves up. A source's Movies and TV lists count together (N across both, in the service's order), so give both the same settings |
| **Newest titles to keep** | N for curated mode (default 10). "Newest" is first in the service's order (for Netflix My List, the order of your My List row) |
| **only ones available to me now** | Curated mode: count only titles in your Plex library or streaming on My services (Full lists) towards N |
| **Plex List** | Keeps a **Plex List** on your Plex account in step with this list ([5.8](#58-plex-lists)). Off by default. Needs a source plex-listsync reads itself (not a Kometa builder, such as the Kometa watchlist source; to move titles off a watchlist onto a Plex List, use **Watchlists → Move to Plex List...**). Set **Max items** to `0` so the whole list is mirrored: titles past the limit count as gone |
| **Plex List layout** | **one list per source** (default): the source's Movies and TV lists become one Plex List, movies and shows together in the service's order (for Netflix My List, the order of your My List row). Give both halves the same settings; the first one's name and visibility are used. **this list on its own**: one Plex List per plex-listsync list ("… - Movies", "… - TV") |
| **Visibility** | Who can see the Plex List and its Removed companion: **Private** (default), Friends only, Friends of friends, Anyone signed in to Plex, Anyone. Changing it changes both lists on the next run |
| **Plex List name** | Empty: the source's name (for example "Netflix My List"). The companion is always "&lt;name&gt; - Removed". Renaming renames both on the next run |
| **Missing titles** | **ignore** (default for catalog lists); **send to Radarr / Sonarr** (Kometa adds them with your Radarr/Sonarr settings); **request in Overseerr / Jellyseerr** |
| **Seerr requests as** | The profile whose Seerr user ID makes the requests |

**List editor buttons**

| Button | What it does |
|---|---|
| **Preview** | Reads the source now, without saving, and shows every title with its TMDb ID and "in library / missing". The warnings explain each skipped title: other type (movie vs show), or not found, with the reason. For Kometa sources it shows the builder Kometa will get |
| **Delete** | Removes the list. Its existing Plex collection stays: delete it in Plex |
| **OK / Cancel** | Keep or drop your edits. Press **Save** afterwards to store them |

### 5.3 Profiles

A profile is a person **already on your Plex server**; nothing is created on Plex. **Add profile** offers your Plex
Home and shared users who don't have a profile yet (each disappears from the list once added, as on Add session);
pick one, or **Someone else** to type a Plex user name. The Plex user (and, for a Plex Home user, the Home user) are
filled in. A shared (non-Home) user gets playlists, but only Plex Home users have a watchlist plex-listsync can add
to. Each field:

| Field | Meaning |
|---|---|
| **Name** | Any display name |
| **Plex user (playlists)** | Their Plex username or title. Playlists are shared to it. Filled in when you pick the person under Add profile |
| **Plex Home user (watchlist)** | Their Plex Home user name, for watchlist adds. Leave it blank to use the Plex user above |
| **Watched titles: take them off this watchlist on each run** | Off by default. On each full run, any title on this person's watchlist that they've watched is taken off, not only ones a list added: each person's own watch state on your server (Plex Home users are read as themselves; a show once every episode outside Specials is watched). A title that isn't on your server counts once it's marked watched on Plex (Mark as Watched, here or in Plex). If a person's server watch state can't be read, their watchlist is left alone that run. **at most N per run** (25 by default; 0 = no limit). Plan shows what would come off; a backup is made first; it's recorded and can be undone; a list won't add a title back once it's been taken off. **Shows still getting new seasons**: a show taken off for being watched goes **back on** when a new episode airs anywhere (by TMDb), shown as added by "new season" (recorded, undoable); until they watch it again it doesn't count as watched. Shows taken off before 1.21.0 aren't put back |
| **Also count as watched: Trakt history** | On once this person's Trakt is authorized (above). A movie Trakt has as watched; a show once every episode aired so far is watched on Trakt (Specials not counted), so a new episode makes it unwatched again. With Younify, Trakt covers Prime Video, Hulu, Disney+, Apple TV+ and the other services it connects |
| **Also count as watched: Netflix viewing activity (movies)** | Off by default. Movies in the viewing activity of the Netflix profile your Netflix session is signed in to (Sessions), matched by title (editions ignored). Shows don't count: the page doesn't say how many episodes a show has. It lists anything played, even for a minute, so a film you sampled counts too. Read once per run; Plan uses a read younger than 6 hours; if it can't be read, the last good read is used and the run log says so. Plan shows where each title was watched: "Heat (Trakt)", "The Irishman (Netflix)" |
| **Home user PIN** | Their Plex Home PIN, if they have one. Stored encrypted |
| **Seerr user ID** | Requests for this person are made as this Seerr user ([4.4](#44-overseerr--jellyseerr--seerr-api-key)) |
| **Trakt** | **Authorize Trakt** (device code, [4.3](#43-trakt-api-app-client-id-and-secret)) or a **public username**. **Disconnect** removes the stored tokens |
| **Remove profile** | Only possible when no list uses the profile |

### 5.4 Sessions

| Item | What it does |
|---|---|
| **Open browser** | Opens the built-in Chromium in a new tab (noVNC), behind the same login. Sign in to services here yourself |
| **Refresh** | Reloads the table |
| Status line | Whether the browser container is up, and its Chromium version |
| **Add session** | The page shows only the services you've added. Pick one from the list (services with a saved session say so) and press **Add session**; then **Save** (top right), **Open browser**, sign in, **Save session**. Until you first add or remove one, the page shows the services with a saved session or used by a list |
| **Remove** (per row) | Takes the service off this page. Its saved session stays (**Forget** deletes it) and lists that read it keep working; it's offered under Add session again. Press **Save** |
| **Tick box**, **Select all shown**, **Clear selection** | Select sessions for **Test selected** |
| **Test selected** | Tests each ticked session in turn, as **Test** does, and shows each result in its Last read cell (titles read and the first few, or the error). **Stop after this one** stops before the next. Stays on this page: leaving it stops the rest |
| **Service** + **Profile** box | The profile to pick when a service asks "Who's watching?" (Netflix, Peacock). A PIN-locked profile is never unlocked for you. Press **Save** after changing it |
| **Lists** | The list kinds this service's reader supports (`mylist`, `history`, `library`) |
| **Session** | When the session was saved, where it came from (browser or cookies.txt), and when it expires |
| **Last read** | OK with time, or the last error ("sign in again", "no titles found", ...) |
| **Save session** | Copies the service's cookies out of the browser into the app's encrypted store. Press after signing in. The site's local storage is saved (encrypted) too, because Disney+, Shudder and others keep the sign-in there: missing keys are put back before each read, and if the page shows the site signed out (or empty), the whole saved session is put back and the page read once more. After a read that finds titles, the session is saved again by itself when it is more than 12 hours old |
| **Test** | Reads the service's first list kind and shows the number of titles and a sample |
| **Debug** (with a kind picker) | Reads one list kind and shows the page address, the headings seen, which selector worked, the counts per selector, the labels in the section, a sample of the page code, the cleaned and raw titles, and a screenshot. **Copy** copies the text |
| **cookies.txt** | Upload cookies exported from your own browser (Netscape format) instead of signing in in the built-in browser |
| **Forget** | Deletes the saved session. The browser stays signed in until you sign out there |
| **Region** | Two-letter country code (`US`) for catalogs, Top 10s and service IDs |
| **Younify via Trakt** | Use the owner's Trakt (Younify) as the last step for My List and history |
| **Show service IDs** | Shows each service's TMDb provider ID and JustWatch code for your region. **Override TMDb / Override JW** let you fix a wrong one |
| **Advanced: adapter overrides (JSON)** | Change or add how a service page is read, without a new release. **Show built-in adapters** shows the format |
| **Network recorder** | Records the requests a site's web page makes in the built-in browser (every tab, only the **Hosts** you enter, default `plex.tv`), to work out an undocumented API. **Start recording**, use the site, **Stop**, **Download capture** (JSON). Kept: method, URL, the request body, status, and API replies (JSON/XML). Removed before anything is kept: tokens and keys (in URLs, headers and JSON), cookies, sign-in headers, email addresses, and any other copy of those values; page and script bodies aren't kept. Up to 2,000 requests. Nothing leaves plex-listsync until you download it |

**Adapter fields** (for the overrides): `url` is the page to open. `items` lists selectors as `{css, attr}`; the
first that yields real titles wins. Optional fields:
- `scope` and `scope_text` limit reading to one section, such as the row headed "My List".
- `scope_fallback` is used when no section matches.
- `skip` ignores pop-ups.
- `more` is a "next" or "show more" button to keep pressing.
- `split` keeps the show name from "Show: Season 1: Episode".
- `mixed: false` marks a page that holds only movies or only shows.
- `gate_text` names a profile picker page.

### 5.5 Connections

| Field | Meaning |
|---|---|
| **Plex: URL, Token** | Your Plex server and owner token ([4.1](#41-plex-url-and-token)). `https://` and port `32400` are added when left out |
| **Plex: Check Plex Lists access** | Creates a private list named `pls-check-…` on your Plex account, adds and removes one title, then deletes it, once with the Plex token and once through the built-in browser (sign in to watch.plex.tv there first). Shows which way works; needed before Plex List output. Leaves nothing behind |
| **Plex: Plex Lists sign in with** | **the Plex token** (default; your check showed it works) or **the built-in browser** (calls go through watch.plex.tv there, which must stay signed in). Used by the Plex List output ([5.8](#58-plex-lists)) |
| **Plex: Check Plex's certificate** | Off by default: Plex's certificate is for `*.plex.direct`, so it can't match an IP address. Turn on only with a plex.direct URL ([4.1](#41-plex-url-and-token)) |
| **Plex: Movie library, TV library** | Exact Plex library names that collections and playlists go into. The libraries must use the Plex Movie / Plex TV Series agents |
| **TMDb: API key or read token** | [4.2](#42-tmdb-api-read-access-token) |
| **TMDb: Language** | Language for TMDb titles and searches (`en`) |
| **TMDb: Region** | Region for TMDb charts (`US`) |
| **Trakt: Client ID, Client secret** | [4.3](#43-trakt-api-app-client-id-and-secret) |
| **Seerr: Kind, URL, API key** | [4.4](#44-overseerr--jellyseerr--seerr-api-key). Kind is a label only |
| **Radarr: URL, API key, Root folder, Quality profile, Tag** | [4.5](#45-radarr-and-sonarr-api-key-root-folder-quality-profile) |
| **Radarr: Monitor** | Added movies are monitored |
| **Radarr: Search on add** | Radarr searches for the movie right away |
| **Sonarr: URL, API key, Root folder, Quality profile, Tag** | [4.5](#45-radarr-and-sonarr-api-key-root-folder-quality-profile) |
| **Sonarr: Monitor** | Which episodes Sonarr monitors: `all`, `future`, `missing`, `existing`, `pilot`, `first` (season), `latest` (season), `none` |
| **Sonarr: Search on add** | Sonarr searches right away |
| **Sonarr: Season folders** | Use season folders |
| **MDBList: API key** | [4.6](#46-mdblist-api-key) |
| **Test** buttons | Check each connection with the **saved** settings |

Secrets show as `********`. Leave a masked field alone to keep the stored value; type over it to replace it.

### 5.6 Full lists

A source's whole list, for example all of Netflix My List, so that your Plex watchlist only needs to hold what you
actually want to watch.

- **The whole list:** the Movies and TV halves (one per library) are put back together, in the service's own order
  (#1 is first on the service's page), from the last time the lists were read. Nothing leaves this list when it
  leaves the watchlist.

| Item | What it does |
|---|---|
| **List**, **Person**, **Load** | Which full list, and whose watchlist to compare it with |
| **My services** | Tick the services you subscribe to, then **Save my services**. Used for "Streaming on" and "Available" |
| Columns | # (order on the service), title, Movie/TV, **In library**, **Streaming on** (your services that stream it in your region, by subscription, free or with ads, according to TMDb), **On watchlist**, **Picked** |
| Filters | Movies / TV; **available to me now** (in your library or on one of your services); in library; streaming on one service; on the watchlist or not; picked or not; title text |
| **Add to watchlist** | Puts the ticked titles on the person's Plex watchlist and remembers them as **picks**. A pick is added even if a list added it once before and it was later removed |
| **Take off watchlist** | Takes the ticked titles off the watchlist and forgets the picks. They stay in the full list. A backup is made first, more than 25 needs `REMOVE` typed, and it can be undone in Plan & changes |
| **Fix** (on each row) | The title matched the wrong movie or show. Search TMDb (posters, years, Movie/TV, "on the service"), then **Use this**; or **Not a title: leave it out**. See *Manual matching* below |
| **Add to a Plex List...** | Copies the ticked titles onto one of a person's Plex Lists (Watch later, any of their own, a new one, or a pasted link). Nothing else changes: titles stay where they are. A title that only has a TMDb id is found in Plex's catalogue first. Recorded and undoable. Also on **Watchlists** and in **Plex Lists for later** |
| **Add titles...** (a Plex List for later) | Search TMDb and **Add** titles straight onto that Plex List, as its person. Tick several results to add them at once, or send the ticked ones to **a person's watchlist**, another Plex List or a title set. **Add many at once**: paste titles or IDs, one per line; they're looked up and shown ticked, so you can untick a wrong match before adding |
| **Plex Lists for later** | Each one is a full list too, named "… (for later, person)", read from Plex as it is now. **Move back to watchlist** and **Take off the list** (not back on the watchlist) for the ticked titles; both recorded and undoable. If a list uses it as its source, that list's full list has these tools instead |
| **Add titles...** / **Remove from the list** | Only for a list whose source is a title set: opens the title set's editor (search TMDb and add), or takes the ticked titles out of the set. The full list changes at once |
| **Add to a title set...** | Copies the ticked titles into a title set (pick one or name a new one). Also on **Watchlists** and in **Plex Lists for later** |
| **Matching** | The titles you matched by hand (each with **Back to automatic**), and the titles the service lists that matched nothing on TMDb, each with **Fix** |

**Plex Lists page: Plex Lists for later.** Below the synced lists: every person's lists for later, with the number of
titles (as last read), a link to Plex, what was moved there and back (from the change journal), **Full list** and
**Forget** (stops offering it; the list stays on Plex).

<a id="title-sets"></a>**Title sets (hand-picked titles).** A title set is a named list of movies and shows that you pick yourself,
each with its TMDb ID, so nothing is guessed from a name. Make one in a list's source (**Hand-picked titles** →
**New set...**) and fill it in **Edit titles...**: search TMDb (posters, years, Movie/TV, **Add**), or paste many at
once (titles or IDs, the fixed-list format: each is looked up and shown ticked, so you can untick a wrong match first). Each title has ↑ ↓ (its order in the collection)
and × (remove). Tick several search results to add them at once, or send the ticked ones to **a person's watchlist** or a
Plex List. **Make the TV list** / **Make the Movies list** copies the list that uses the set, with the same
outputs, for the other type (then Save). Changes to a set are saved at once, not with the Save button, and Full lists
show them straight away; collections, Plex Lists and watchlists follow on the next run. A typed **Fixed list of
titles or IDs** has **Convert to a title set...**: it looks the titles up once, makes the set, and switches every
list with the same typed text (its Movies and TV pair) to it; check the titles, then Save. Sets are kept in the app's
state (`/data`), and a set a list still uses can't be deleted.

**Stable reads.** A title read by name from a service keeps the match it got the first time (movie or show, and
which one), so a read that misses a tile's "1 Season" label can't swap a series for the film of the same name and
make the series look as if it left the service. The service's own movie/show label still wins, and a manual fix
always wins (fixing a title also forgets its remembered match). A list of 20+ titles that suddenly reads as less than
half is treated as a short read: the last good titles are kept until two reads in a row agree on the smaller size.
Movies Anywhere's page says how many movies you have; a read of far fewer is a short read too.

**Manual matching.** A fix belongs to the title as the service shows it (shown in [brackets] when it differs) and is
shared by every list from that service: its watchlist and purchases, Movies and TV. It wins over automatic matching
on every run. A fix to the other type moves the title to the other list (a "movie" that's really a series goes to the
TV list). Full lists change at once; collections and Plex Lists follow on the next run or **Sync Plex Lists**,
without reading the service again; on a Plex List the wrong title is taken off without going to "- Removed". A fix
only adds a title while the service still lists it. Fixes are kept in the app's state and are never changed by a run.

Checking where each title streams takes about a minute the first time for a 400-title list. The answers are kept
for a day.

**Hover a title** (here and on Watchlists) for a card with the poster, year, type, TMDb rating, genres, runtime or
number of seasons, the summary, and where it streams, with your services first. Details come from TMDb and are kept
for a week. The poster loads straight from TMDb's image server (`image.tmdb.org`) into your browser.

### 5.7 Watchlists

The whole Plex watchlist of one person (you or a Plex Home user), to clean up in bulk.

| Item | What it does |
|---|---|
| **Person**, **Load watchlist** | Reads that person's entire watchlist from Plex: titles you added by hand as well as ones plex-listsync added |
| Columns | Title (year), Movie or TV, date added, **In library** (the title is on your server), **Watched** (this person's own watch state on your server, Plex Home users read as themselves; a title not on your server: Plex's online watch state; a show counts once every episode outside Specials is watched, and shows watched/total episodes; a **Trakt** or **Netflix** chip when it counts as watched there, from the last run's read, hover for why), **Added by**: the plex-listsync list that added it (matched by Plex id, or by TMDb id when Plex lists the title under another id); *not by plex-listsync* (by hand, the Plex apps or another tool); or *not recorded; added during a plex-listsync run* (Plex's "added" time falls inside a run, but plex-listsync has no record of adding it: worth a look; **Diagnostics** lists these with their ids). Hover the date for the time. The **Added by** filter has each of these |
| Filters | Movies / TV; in my library / not; watched / not; added by plex-listsync (any list or one list) or by hand; added more than N days ago; release year from–to; title contains. They combine |
| **Paste a list** | Titles (`Dark`, `Dark (2017)`) or IDs (`tmdb:70523`, `tt5753856`, `tvdb:334824`), one per line, then **Match and select**. It reports what matched, what's ambiguous (add a year) and what isn't on the watchlist. Nothing is removed yet |
| **Select all shown** / **Clear selection** | Ticks every title the filters show, or clears the ticks |
| **Mark watched** | Any profile's watchlist. Does what **Mark as Watched** in Plex's own watchlist menu does, as that person (Plex's online watch state; Plex Home users through their own account, with their PIN if set). Titles in your libraries are also marked watched on your server with that person's own watch state (a show: every episode). Titles already watched are skipped. Recorded in Plan & changes; Undo marks them unwatched again, online and on the server |
| **Move to Plex List...** | Moves the ticked titles to a **Plex List for later**, as that person: pick a list you've moved titles to before, **one of their own Plex Lists** (read from their Plex profile's lists page; lists plex-listsync keeps in step are shown but can't be picked), make a **new** one (private by default), or **paste the watch.plex.tv link** of another Plex List. Each title goes onto the list first and only then comes off the watchlist (if the list refuses it, it stays on the watchlist). A backup of the watchlist is made first; recorded in Plan & changes, and Undo puts them back. Lists won't add a moved title back to the watchlist. Lists plex-listsync keeps in step with a source (Plex List output) can't be used: a sync would take the titles off again |
| **Plex Lists for later** | Below the table: pick one of the lists you've moved titles to, **Show** what's on it (titles added in Plex too), tick, **Move back to watchlist** (back on the watchlist first, then off the list; recorded and undoable). **Open on Plex**; **Forget this list** stops offering it here (the list stays on Plex) |
| **Add titles...** | Search TMDb, or **paste many** titles or IDs (one per line), and add them to this person's watchlist. Pasted lines are looked up and shown ticked, with poster and year: untick any wrong match, then add. The bar can also send the ticked ones to a Plex List or a title set. Recorded and undoable |
| **Add to a title set...** | Copies the ticked titles into a title set ([Title sets](#title-sets)); they stay on the watchlist |
| **Remove selected** | Removes the ticked titles. A backup of the whole watchlist is saved first. More than 25 titles needs `REMOVE` typed. The removal shows in Plan & changes and can be undone there. Lists won't add removed titles back |
| **Back up now** | Saves the whole watchlist (the last 20 backups per person are kept) |
| **Backups**, **View**, **Download** | Pick a backup; View lists its titles and whether each is on the watchlist now; Download saves it as JSON |
| **Restore selected** / **Restore all missing** | In a backup view: puts the ticked titles (or every title not on the watchlist now) back. More than 25 needs `RESTORE` typed. Recorded in Plan & changes |

Removing, restoring, marking watched and moving run in the background, like a run: watch the Dashboard's live log.

A saved list whose source is **Server owner's Plex watchlist (Kometa)** can't have a Plex List output: Kometa reads
that watchlist while it builds, so plex-listsync never sees the titles (and it would copy the whole watchlist, not
move anything). To park titles for later, use **Move to Plex List...** here.

### 5.8 Plex Lists

Plex Lists hold movies and shows together and live on your **Plex account** (Plex's online service), so they show on
watch.plex.tv and in every Plex app, not only on this server. Your server can't make them, so plex-listsync talks to
Plex's Lists service with your Plex token (Connections → Plex). Plex hasn't documented that service; plex-listsync uses
the same calls watch.plex.tv makes.

**What each run does**, for every list with **Plex List** on (Lists → Edit → Outputs):
1. The first time, it creates the Plex List (Private unless you chose otherwise) and matches each title to Plex.
   A 400-title list takes a few minutes on the first run; matches are remembered after that.
2. New titles of the source are added, in the source's order.
3. A title that **left the source** (taken off Netflix My List, or gone from Netflix), or that you **watched in
   Plex** (a movie watched; a show with every episode on your server watched), moves to the companion list
   **"&lt;name&gt; - Removed"**. That list is made the first time it's needed.
4. A title in Removed that is **back on the source** and not watched moves back. A **show that gets a new episode**
   (it airs anywhere, by TMDb, not only once it's on your server) counts as not watched again, so a watched show
   that's still on the source moves back when its next season starts.
5. The main list is put in the source's order. Titles you add to it yourself on watch.plex.tv stay, at the end.
   A title of the source you take off the main list by hand is put back (it's a mirror); take it off the source
   instead.
6. Plex's Lists service limits how fast changes can be made ("Rate limit exceeded!" after about 20 quick changes).
   plex-listsync makes about one change a second; if Plex still refuses, it waits (20 s, 45 s, 90 s, 180 s), slows
   down and tries again, and remembers the slower pace. If Plex keeps refusing, the run stops that list cleanly and
   the next run carries on where it stopped. A first run of a 400-title list takes several minutes.
7. If many titles vanish from the source at once (more than a quarter of the list and more than 10), that's treated
   as a short read of the service page, not real removals: nothing is moved that run, and the run says so.

Only lists plex-listsync created are changed; it remembers their IDs. If you delete one on watch.plex.tv, the next
run makes it again. Titles Plex can't find are listed and left off.

**The Plex Lists tab** shows each list with links to both lists on watch.plex.tv, how many titles each holds, whether
the order was checked, the titles Plex couldn't find, every Removed title with **why** and **since when**, and the
history of moves. Plex Lists can't hold notes, so this is where the "why" lives.

**Plan** shows each list to create, every add, every move to Removed (with the reason) and every move back, before
anything happens. Titles not matched to Plex yet are matched during the run. **Undo** of a run takes its adds off,
puts its removals back, deletes lists that run created, and restores plex-listsync's record of them.

**To remove on the service** (top of the Plex Lists tab): titles still on a streaming service's My List that you
marked (**Full lists → Mark: remove on the service**) or that you watched in Plex. plex-listsync **never changes your
streaming account**: Netflix's Terms of Use (section 1.8) forbid automated access, so removing stays a manual job.
Each row has a link to the title on the service's search (Netflix), and **Copy titles** copies the list. A title
leaves by itself once My List is read without it; **Done: hide ticked** hides it sooner. "Watched in Plex" is known
for titles already matched to Plex, which the Plex List output does.

**If a Plex List isn't created:** the run log's "Plex Lists" step says why, for example "skipped (no list in this run
has Plex List on)" or the error from Plex. Plan never creates anything.

**Sync only the Plex Lists:** **Sync Plex Lists** on the Dashboard, or **Sync Plex Lists now** on the Plex Lists tab,
updates just the Plex Lists (and their "- Removed" lists). It uses the titles saved by the last read, so the
streaming services aren't opened and Kometa, watchlists, Seerr and Radarr/Sonarr are skipped; it's quick and
handy to finish a list that Plex's rate limit cut short. Tick **Read the services again first** to read My List
before syncing. To sync only some, tick them on the Plex Lists tab (**Select all shown** / **Clear selection**) and
press **Sync selected**. It's journaled like any run, so Undo works. Command line: `sudo plex-listsync --sync-plex-lists
[--reread]`, or `docker exec plex-listsync python3 /app/app.py plexlists [--reread]`.

**Signing in** (Connections → Plex → **Plex Lists sign in with**): **the Plex token** (default) needs nothing else.
**the built-in browser** sends the calls through watch.plex.tv in the built-in browser, which must stay signed in
there; use it only if Plex stops accepting the token for Lists. **Check Plex Lists access** tests both.

### 5.9 Plan & changes

**Last plan** shows the latest Plan, list by list. Click a line to see its titles.

| Line | Meaning |
|---|---|
| *N title(s) in the list: X in your library, Y not* | How the list's titles match your library |
| **Create collection** / **Add to collection** / **Remove from collection** | What Kometa would do to the list's collection. Removals are titles in the collection that are no longer on the list |
| *a collection named ... already exists and wasn't made by plex-listsync* | A collection of yours has the same name. Kometa would take it over and sync it to the list: rename the list if you don't want that |
| **Create playlist** / **Update playlist** | The owner's playlist; shared users get their own copy |
| **Add to Radarr / Sonarr** | Missing titles not already in Radarr/Sonarr |
| **Request in Overseerr/Jellyseerr** | Missing titles not requested before, up to the per-run cap |
| **Add to ...'s Plex watchlist** | Titles not added before, up to the per-run cap. Titles already on the watchlist are skipped during the run |
| Notes | Kometa-read sources (IMDb, Letterboxd, ...) and Kometa's built-in collections can't be known in advance; the plan shows what exists today |

**Change journal** lists, for the last 30 runs that changed anything, what each one changed:

- Kometa's part, found by reading Plex before and after Kometa runs:
  - collections created, deleted, or with titles added or removed, in the movie and TV libraries (including
    Kometa's built-in collections)
  - the owner's playlists
  - Radarr/Sonarr titles that appeared with your tag
- plex-listsync's part: each Seerr request and each Plex watchlist add.

**Undo...** shows every step first and needs you to type `UNDO`. What it does:

| Change | Undo |
|---|---|
| Collection created | Deleted. The movies and shows in it stay |
| Titles added to / removed from a collection or playlist | Taken out / put back |
| Playlist created | The owner's playlist is deleted. Copies in shared users' accounts stay (Plex keeps those per user) |
| Radarr/Sonarr add | Removed from Radarr/Sonarr, files kept, no import exclusion. Titles already downloaded are left alone |
| Seerr request | The request is deleted |
| Watchlist add | Removed from that person's watchlist |
| Watchlist remove (Watchlists page, or watched titles taken off) | Put back on that person's watchlist |
| Marked watched | Marked unwatched again: online, and on your server if it was marked there, as that person |
| Collection or playlist deleted | Can't be recreated; the next run with its list on rebuilds it |

- Steps that are no longer needed (already gone, changed by hand) are skipped and shown.
- **Also turn off the lists this run used** (on by default) stops the next run from redoing the changes. Kometa's
  built-in collections stay ticked: untick them in Kometa & schedule if you undid them.
- Undone watchlist adds and Seerr requests are forgotten, so a later run may do them again if their list is on.
- Changes made outside a run (by hand, by Kometa run from elsewhere) aren't recorded.

### 5.10 Kometa & schedule

| Field | Meaning |
|---|---|
| **Scheduled runs** | Turns the schedule on or off |
| **Every N hours** | Run every N hours (default 6). `0` = only the fixed times |
| **And/or at times** | Fixed times, comma separated, for example `06:00, 18:00`. These use the installer's `TIMEZONE`. A fixed time that passes while the app is down runs when it comes back |
| **Watchlist adds per run** | Most watchlist adds in one run, all lists and people together (default 50). The rest follow on the next run. `0` = no limit |
| **Adds to a watchlist Seerr auto-requests** | **Request-loop guard.** Overseerr/Jellyseerr can auto-request everything on a person's Plex watchlist; then each title plex-listsync adds becomes a request and a download. plex-listsync reads it from Seerr for each watchlist person (the user's auto-request permission, or admin, **and** their own "auto-request movies/series" switch) and adds at most this many per type per run to such a watchlist (default 3; 0 = none). The rest are held back and shown in the run. A profile's **Seerr auto-requests: Wanted** lifts the limit for that person. The list editor and Plan say which watchlists Seerr auto-requests |
| **Seerr requests per run** | Most Seerr requests in one run (default 25). `0` = no limit: every missing title is requested at once |
| **Source timeout (s)** | How long to wait for each website (default 30) |
| **Use Kometa** | Write Kometa's files and run it. Off = lists, watchlists and Seerr only |
| **Secrets in config.yml** | `env` (default): config.yml holds Kometa placeholders such as `<<LS_TMDB_APIKEY>>`, and the values are handed to Kometa as `KOMETA_LS_TMDB_APIKEY` only for the run. `inline` writes the values into config.yml |
| **Collection name prefix** | Text put in front of every collection/playlist name, for example `★ ` |
| **Run timeout (min)** | How long to wait for a Kometa run (default 120). Kometa keeps going after that; only the wait stops |
| **Log missing titles** | Kometa lists missing titles in its log |
| **Verify TLS** | Check TLS certificates for Radarr, Sonarr and the sites Kometa reads. Plex has its own setting (Connections → Plex). Turn off only for self-signed certificates |
| **Kometa built-in collections** | Tick Kometa's ready-made collections per library. Movies: `oscars`, `golden`, `bafta`, `cannes`, `berlinale`, `venice`, `sundance`, `spirit`, `choice`, `nfr`, `razzie`, `separator_award`, `basic`, `imdb`, `tmdb`, `streaming`, `studio`, `genre`, `franchise`, `universe`, `decade`, `seasonal`. TV: `emmy`, `golden`, `bafta`, `choice`, `separator_award`, `basic`, `imdb`, `tmdb`, `streaming`, `network`, `genre`, `decade`. Each one can create many collections: try one at a time |
| **Write Kometa files now** | Writes config.yml and the collection/playlist files from the last list results, without running anything |
| **View generated files** | Shows exactly what Kometa will get (secrets masked). Read it before the first real run |
| **Kometa log** + **Copy** | The output of the last Kometa run |
| **Forget pushed watchlist items** | Clears the memory of what was added to watchlists. The next run checks again; titles still on a watchlist aren't added twice |
| **Forget Seerr requests** | Clears the memory of what was requested. The next run checks again; Seerr skips what it already has |

**Alerts (running unattended)**

| Field | Meaning |
|---|---|
| **Apprise URLs** | Optional. Where messages go: one or more [Apprise URLs](https://github.com/caronc/apprise/wiki), separated by commas or new lines, for example `ntfys://ntfy.sh/my-topic`, `discord://id/token`, `tgram://bottoken/chatid`, `mailtos://user:pass@example.com`. Stored encrypted, never shown again (the box shows dots) |
| **Syslog** | Tick **send alerts to a syslog server**, then: **Server** (address or name; "localhost" is the app's own container, so use the host's or server's address), **Protocol / port** (UDP or TCP on 514, TLS on 6514; **check the server's certificate** for TLS), **Format** (RFC 5424, or RFC 3164/BSD for older servers) and **facility** (`user`, `daemon`, `local0`-`local7`). One line per message, tag `plex-listsync`, severity `err` (failed run, sign-in, backup), `warning` (short read, held back) or `info` (summary) |
| **Mail (SMTP)** | Tick **send alerts by mail**, then: **Server**, **Security / port** (STARTTLS on 587, SSL/TLS on 465, None on 25), **Login** (leave empty for a server or relay that takes mail without one; the password is stored encrypted), **From** (empty = the login when the login is a mail address; otherwise required), **To** (one or more, separated by commas) and **check the server's certificate** |
| *Scaleway Transactional Email* | Server `smtp.tem.scaleway.com`; Security STARTTLS on 587, or SSL/TLS on 465 or 2465; Login user = your **Project ID** (shown under Transactional Email → your domain → Overview → SMTP configuration), password = the **secret key** of an API key with Transactional Email permissions (not the access key `SCW...`); **From** = an address on the domain you verified in Transactional Email (required, because the Project ID isn't an address) |
| **Send a test message** | Sends one message to every channel set (Apprise, syslog, mail), as the form is now (no need to save first), and shows each channel's result |
| **Send a message when** | A scheduled run had errors; a list read came back short (the last good titles were kept); titles were held back by the request-loop guard; a streaming sign-in stopped working; a scheduled backup failed; the daily summary. Manual runs never send alerts. The same problem is sent at most once a day |
| **Daily summary at** | Time (the installer's `TIMEZONE`) for the summary: runs and failures in the last day, journal changes, failed sign-ins, the last backup, Plex List titles without a match, titles waiting in "To remove on the service" |
| **Check the sign-ins at** | Each day every added streaming service is read once (queued; shown in Tasks). One that stopped working, or whose sign-in expires within 3 days, sends a message. It changes nothing |
| **Last backup** | The result of the installer's daily backup (`BACKUP_SCHEDULE`) |

---

## 6. List sources reference

"Read by" says who fetches the list. Watchlist adds and Seerr requests by plex-listsync only work for sources it
reads itself. Each source is isolated: if one fails, that list keeps its **last good items** and the run carries
on with the rest.

| Source | Read by | Fields |
|---|---|---|
| **Streaming service** | plex-listsync | **Service**, **List** kind, and the fields for that kind (below) |
| **Plex watchlist RSS feed** | plex-listsync | **RSS URL** `https://rss.plex.tv/...` ([4.7](#47-plex-watchlist-rss-feed-plex-pass)) |
| **Trakt list** | plex-listsync | **List URL** `https://trakt.tv/users/<user>/lists/<list>`; **Private list owner**: the profile whose authorized Trakt can read a private list |
| **Trakt chart** | plex-listsync | **Chart**: `trending`, `popular`, `anticipated`, `boxoffice` (movies), `watched_weekly`, `watched_monthly`, `watched_yearly`, `played_weekly`, `collected_weekly` |
| **Trakt watchlist** | plex-listsync | **Profile** (authorized, or with a public username). Younify fills this |
| **Trakt recommendations** | plex-listsync | **Profile** (must be authorized) |
| **TMDb chart** | plex-listsync | **Chart**. Movies: `popular`, `top_rated`, `now_playing`, `upcoming`, `trending_day`, `trending_week`. TV: `popular`, `top_rated`, `on_the_air`, `airing_today`, `trending_day`, `trending_week` |
| **TMDb list** | plex-listsync | **List ID or URL** (public TMDb list) |
| **Netflix official Top 10** | plex-listsync | **Region**: `global` or a 2-letter country code. **Language**: `all`, `english`, `non-english` (the global data only) |
| **JustWatch** | plex-listsync | **Service** code (`nfx`, `amp`, `dnp`, `mxx`, `atp`, `pmp`, `hlu`, `pct`, ...), **Country**, **Sort** (`popular` / `trending`). Unofficial API |
| **FlixPatrol Top 10** | plex-listsync | **Service**, **Country slug** (`world`, `united-states`, ...). Experimental page scrape |
| **A Plex List for later** | plex-listsync | **Plex List**: one of the lists titles were moved to from a watchlist (Watchlists → Move to Plex List...), anyone's. Read from Plex on each run, in its order; a Movies list takes its movies and a TV list its shows. Titles added to it in Plex count too |
| **Hand-picked titles** | plex-listsync | **Title set**: titles you pick with a TMDb search and keep in a named set ([Title sets](#title-sets)). One set can feed a Movies list and a TV list: each takes its own type, and one edit changes both |
| **Fixed list of titles or IDs** | plex-listsync | **Titles or IDs**, one title per line with an optional `(year)` and `[movie]` / `[tv]` (`Violent Night 2`, `The Matrix (1999)`, `Dune [movie]`), or lines of IDs: `tt0133093`, `603`, `movie:603`, `tv:1399`, `tvdb:81189` (commas or spaces between them). The same text works for a Movies list and a TV list; each keeps its own type, and a name without `[movie]`/`[tv]` goes to the better-known title. A bare number is a TMDb ID of the list's type (write a film called 2012 as `2012 (2009)`); `#` starts a comment |
| **IMDb chart** | Kometa | **Chart**: `top_movies`, `popular_movies`, `top_english`, `top_indian`, `lowest_rated`, `box_office`, `top_shows`, `popular_shows` |
| **IMDb list or search URL** | Kometa | **URL** of an IMDb list (`/list/ls...`) or an IMDb advanced search |
| **IMDb award event** | Kometa | **Event**: `oscars`, `golden_globes`, `emmys`, `bafta`, `cannes`, `sundance`, `sag`, or any `ev#######` ID; **Year**: a year or `latest`; **Winners only** |
| **Letterboxd list** | Kometa | **URL** `https://letterboxd.com/<user>/list/<list>/` |
| **MDBList list** | Kometa | **URL** `https://mdblist.com/lists/<user>/<list>` (needs the MDBList key). Rotten Tomatoes and Metacritic lists are usually found here |
| **Server owner's Plex watchlist** | Kometa | **Sort**: `added.desc`, `added.asc`, `title.asc`, `release.desc`, `critic_rating.desc`, `audience_rating.desc` |
| **Custom Kometa builder YAML** | Kometa | **Builder YAML**: any Kometa builder (`imdb_search`, `tmdb_discover`, ...). Kometa 2.5 and later have no Trakt builders: use the Trakt sources above |

### 6.1 Streaming service lists

Services: Netflix, HBO Max, Paramount+, Tubi, Apple TV+, Peacock, Pluto TV, Hulu, Prime Video, Disney+, The Roku
Channel, Fandango at Home, YouTube, Movies Anywhere, Shudder. Freevee no longer exists: Amazon folded it into
Prime Video. The Roku Channel, Fandango at Home and YouTube have charts and the "is it on the service" check only; their
session readers were removed in 1.10.1.

For each kind, the methods are tried in the order shown, and the first one that returns titles wins:

| List kind | Fields | Tried in order | Notes |
|---|---|---|---|
| **New arrivals** | **Days** (default 30) | public | JustWatch's new-titles data. If JustWatch refuses, TMDb titles **released** in that window that the service carries (the log says so) |
| **Leaving soon** | **Days** | public | JustWatch only; not every service has it |
| **Top rated on the service** | **Minimum votes** (default 500) | public | TMDb, best score first |
| **Filtered slice** | **Genres** (comma separated, TMDb names such as `science fiction`; TV uses `sci-fi & fantasy`), **From year**, **To year**, **Minimum rating** (0-10), **Minimum votes**, **Sort** (`popular`, `rating`, `newest`) | public | TMDb |
| **Top 10** | none | public | Netflix: Netflix's own weekly Top 10. Others: JustWatch popularity (labelled), then FlixPatrol |
| **Trending** | none | public | JustWatch trending |
| **My List / watchlist** | none | session, then Younify | Session reader: Netflix, HBO Max, Paramount+; first versions (1.8.0) for Prime Video (the full watchlist page, `primevideo.com/region/na/mystuff/watchlist`; `eu` or `fe` by Sessions → Region), Disney+, Hulu, Peacock, Apple TV (the "Continue Watching on Apple TV" row: titles you added and ones you've started), Tubi, Pluto TV, Shudder. Otherwise your Trakt watchlist |
| **Continue watching / history** | none | session, then Younify | Netflix viewing activity; otherwise your Trakt history (covers every connected service) |
| **My purchased library** | none | session | Movies Anywhere |

- **Catalog kinds** (new arrivals, leaving soon, top rated, filtered) default to *Missing titles: ignore*, so
  they only build collections of titles you own.
- **One read per page per run:** a service's Movies and TV lists (and any other list from the same page) share one
  read during a run; the run log says "page read once this run; the titles were reused for this list". Test, Plan
  of one list, Debug and Sessions → Test always read the page fresh.
- **Mixed pages** (My List, history): each title goes to the Movies or the TV list of its type. Preview reports the
  rest as "skipped in this Movies/TV list".
  - **Netflix** and **HBO Max** say themselves whether each title is a movie or a show, and that is used when the
    page provides it. HBO Max is read from the My List tab only, never the "Recommended For You" rail under it.
    Sessions → Debug shows "Movie/show labels: N titles labelled".
  - **Otherwise** the title is searched as both. An exact title match beats a partial one, as in *The Croods*
    (film) vs *The Croods: Family Tree* (series). When both match exactly, the one with more than twice the TMDb
    votes wins.
  - **Is it on the service?** A title read from a service's own page (My List, history) is on that service. When
    the match above isn't streaming there (TMDb "where to watch", your region), plex-listsync looks at every TMDb
    title of exactly that name, film or series and any year, and takes the one that is on the service: *The
    Office* (US, not the UK original), a remake rather than the original, the film rather than a series of the same
    name. The run log lists each correction ("matched to the version that is on the service"). Answers are cached
    for a day.
  - Titles read from a service's own list (My List, library, its charts) always count as on that service in Full
    lists and curated mode, even when TMDb's "where to watch" misses them.
  - **Netflix release years** for movies are read from the page data when it has them and help pick the right
    film (Debug: "Movie release years from the page"). Series years aren't used: services often show the latest
    season's year.
  - A Plex List that held the wrong version gets the right one; the wrong one is taken off without going to
    "- Removed" (logged as "wrong match: not moved to Removed"). A wrong match is one whose service title the
    service still lists (now matched to another TMDb title), or that you fixed or left out by hand (Full lists → Fix).
    Wrong matches an earlier run moved to "- Removed" are taken out of it.
  - A title that exists as both a film and a series under the same name can still land on the wrong side when the
    service gives no label and TMDb doesn't know where it streams.

**Title matching.** Every title is matched on TMDb. If there's no exact match, the app tries again:
- without the year
- with "&" written as "and"
- without an edition tag such as "(Director's Cut)"
- without a studio or author prefix such as "Marvel Studios'"
- with each half of a "Title: Subtitle"

It also checks TMDb's alternative titles (US vs UK names), and ignores a leading "The".

---

## 7. How a run works

A run starts from the schedule, from **Run now**, or from `sudo plex-listsync --sync`. Only one runs at a time.

1. **Check Plex.** If Plex isn't configured, the run says so once, reads the lists only, and skips steps 3-5.
2. **Resolve the lists.** Every list plex-listsync reads itself is fetched and matched to TMDb IDs.
3. **Write Kometa's files** and **run Kometa** once. The run log always says why Kometa was skipped, if it was.
4. **Seerr requests** for missing titles: for lists set to request, at most the per-run cap.
5. **Watchlist adds** for lists that have them: at most the per-run cap.
6. **Plex Lists** for lists that have them ([5.8](#58-plex-lists)): adds, moves to and from "- Removed", order.

**What can change in Plex:**
- Collections plex-listsync defines. Each carries the label `plex-listsync`, and `sync` mode adds and removes
  titles in those collections only.
- Playlists you turn on.
- Kometa built-in collections you tick.
- Watchlist adds, Seerr requests and Radarr/Sonarr adds, only for lists where you've switched them on.
- Plex Lists it created on your Plex account (and their "- Removed" companions), never other Lists.

**What it doesn't touch:**
- Your media files, or the metadata, posters and overlays of your titles.
- Library-wide operations, and Plex maintenance (empty trash, clean bundles, optimize): all off in the generated
  config.
- Collections it didn't create.

Deleting a collection never deletes the movies or shows in it. To see exactly what Kometa will do, press **Write
Kometa files now**, then **View generated files**.

---

## 8. Installer reference: menu, CLI, settings

### 8.1 Menu (`sudo plex-listsync`)

```
 1) Full install / reconfigure      2) Settings (login, password, containers, dashboard)
 3) Apply   4) Rebuild (no cache)   5) Start   6) Stop   7) Restart
 8) Status  9) Logs (app, Kometa, installer runs, browser, diagnostics, change journal)
 N) Sync now (foreground)   P) Plan (dry run)   L) Sync Plex Lists   D) docker-dashboard entry
 B) Backup  R) Restore  U) Uninstall  K) Disk use & cleanup
 T) Toggle dry-run  S) Self-test  0) Quit
```

When a disk the app uses (data folder, install folder, Docker's folder) has **10% or less free**, a red
**LOW DISK SPACE** banner shows under the menu header and at the top of the web UI, with what to do.

| Item | What it does |
|---|---|
| **1 Full install / reconfigure** | The wizard: network, login, paths, containers, browser, dashboard. Then installs or updates |
| **2 Settings** | 1) Container/host keys (submenu: network, paths, containers, account/vault, docker-dashboard, edit one key, save + apply). 2) Web UI login on/off. 3) Web UI password |
| **3 Apply** | Re-renders the compose file, builds what's missing, starts. Use it after updating the installer |
| **4 Rebuild** | Rebuilds the images without cache and re-pulls the base and Kometa images, then starts |
| **5 / 6 / 7** | Start / stop / restart all containers |
| **8 Status** | Settings, container health, URL, list count, Kometa runner state, browser, docker-dashboard entry |
| **9 Logs** | 1) app log, 2) follow app log, 3) last Kometa run, 4) Kometa runner log, 5) installer run logs, 6) browser log, 7) diagnostics report to a file, 8) change journal |
| **N Sync now** | One full run in the foreground |
| **P Plan** | Plan (dry run) in the foreground, list by list. Changes nothing |
| **L Sync Plex Lists** | Only the Plex Lists, from the titles saved by the last read (no Kometa, watchlists, Seerr, Radarr/Sonarr; the services aren't read) |
| **D docker-dashboard** | Writes or refreshes the custom-app entry |
| **B Backup** | 1) this host only (tar.gz) or 2) portable (passphrase-encrypted `.plsbak`) |
| **R Restore** | Restores a backup, after the confirmation keyword |
| **U Uninstall** | Removes containers and images, after the confirmation keyword `UNINSTALL`. Data is kept unless you choose to purge it |
| **K Disk use & cleanup** | Free space, the data folder's biggest parts, plex-listsync images (old ones show as `<none>`), Docker's totals. Then cleanup, safest first, each asking first: 1) old plex-listsync images, 2) Docker build cache over 7 days, 3) unused Docker images, 4) stopped containers. 2-4 affect every Docker project on the host |
| **T Toggle dry-run** | Shows what would be done without doing it |
| **S Self-test** | The installer's own checks (no root needed) |

### 8.2 CLI

| Command | What it does |
|---|---|
| `--install [--yes]` | Wizard (or defaults with `--yes`), vault, Docker, account, build, pull Kometa, start |
| `--apply` / `--rebuild` | Re-render and start / rebuild without cache first |
| `--start` `--stop` `--restart` | Lifecycle (all containers) |
| `--status` / `--logs [N]` | Status / last N app log lines |
| `--sync` | One full run in the foreground (exit code 1 if anything failed) |
| `--kometa-log [N]` | Last N lines of the last Kometa run |
| `--plan` | Plan (dry run), list by list. Changes nothing |
| `--disk` | Disk use report (as menu K, without cleanup) |
| `--cleanup` | Disk use, then the cleanup choices (each asks first) |
| `--prune-images` | Removes old plex-listsync images left by earlier updates: every image this app built except the current version's and any a container still uses (other projects' images are never touched). Every build does this by itself |
| `--sync-plex-lists [--reread]` | Only the Plex Lists, from the titles saved by the last read (`--reread`: read the streaming services first). No Kometa, watchlists, Seerr or Radarr/Sonarr. Menu **L** |
| `--journal` | What recent runs changed (Undo is in the web UI) |
| `--diag [FILE]` | Diagnostics report with host and container facts added, keys and tokens removed. Default file: `/var/log/plex-listsync/diagnostics-<time>.txt` (root only) |
| `--dashboard` | Write / refresh the docker-dashboard entry |
| `--show-config` / `--set KEY VALUE` | View / change a setting (then `--apply`) |
| `--password` | Set the web UI password (prompt, or one line on stdin), then `--restart` |
| `--backup [--portable]` / `--restore FILE` | Back up / restore |
| `--rekey` | Re-encrypt the vault with the configured backend |
| `--uninstall` | Remove plex-listsync (keyword `UNINSTALL`) |
| `--self-test` / `--app-self-test` | Installer tests / app tests inside the built image |
| `--build-standalone OUT` | Regenerate the self-contained installer from a checkout |
| `--dry-run`, `--yes`, `--source DIR`, `--confirm KEYWORD` | Options |

### 8.3 Settings (`--show-config`, `--set KEY VALUE`, then `--apply`)

| Key | Default | Meaning |
|---|---|---|
| `INSTALL_DIR` | `/opt/plex-listsync` | Build context and compose file location |
| `DATA_DIR` | `/opt/plex-listsync/data` | `app/` (lists, connections, history, sessions), `kometa/` (Kometa config, cache, logs), `browser/` (disk profile only). Service account only |
| `BACKUP_DIR` | `/var/backups/plex-listsync` | Where `--backup` writes |
| `BACKUP_KEEP` | `10` | Backups to keep (oldest pruned) |
| `BACKUP_SCHEDULE` | `03:17` | Daily automatic backup at HH:MM (host time), or `off`. Written to `/etc/cron.d/plex-listsync-backup` on `--apply`; uses `BACKUP_FORMAT` (portable needs `BACKUP_PASSPHRASE_FILE`) and `BACKUP_KEEP`. Needs cron on the host |
| `BIND_ADDRESS` | `0.0.0.0` | Address the web UI is published on. `127.0.0.1` behind a reverse proxy |
| `HOST_PORT` | `8087` | Web UI port (HTTP) |
| `CONTAINER_NAME` | `plex-listsync` | App container name. Kometa and the browser get `-kometa` / `-browser` added |
| `IMAGE_NAME` | `plex-listsync` | Local image name (tag = app version). The browser image is `<name>-browser` |
| `BASE_IMAGE` | `python:3.13-slim-bookworm` | App base image (pin by tag or `@sha256:` digest) |
| `BUILD_NETWORK` | `default` | `host` helps behind a local proxy |
| `KOMETA_IMAGE` | `kometateam/kometa:v2.5.5` | Kometa image (pin by tag or digest). 2.5.4 on 32-bit ARM |
| `KOMETA_FOLLOW_DEFAULT` | `yes` | An install still on an earlier default pin (2.5.4) moves to this installer's pin. `no` keeps yours; a pin you chose that was never a default is never moved |
| `KOMETA_MEM_LIMIT` | `2g` | Kometa memory limit (empty = none) |
| `BROWSER_ENABLED` | `yes` | Run the browser container for streaming sign-ins |
| `BROWSER_PROFILE` | `memory` | `memory`: nothing on disk, sessions put back from the app's encrypted copy. `disk`: profile kept in `DATA_DIR/browser` (unencrypted, like any browser profile; not backed up) |
| `BROWSER_BASE_IMAGE` | `debian:bookworm-slim` | Browser image base |
| `BROWSER_MEM_LIMIT` | `1536m` | Browser memory limit |
| `TIMEZONE` | host's | Container timezone; the schedule's fixed times use it |
| `AUTH_USER` | `admin` (wizard) | Web UI login user. Empty = no login (not recommended) |
| `SERVICE_USER` / `SERVICE_UID` / `SERVICE_GID` | `plexlistsync` / auto / auto | Service account the containers run as |
| `RESTART_POLICY` | `unless-stopped` | `unless-stopped`, `always`, `on-failure`, `no` |
| `MEM_LIMIT` | `384m` | App memory limit |
| `LOG_MAX_SIZE` / `LOG_MAX_FILE` | `10m` / `3` | Docker log rotation |
| `SECRETS_BACKEND` | `auto` | Vault: `systemd-creds` or `openssl` |
| `BACKUP_FORMAT` | `host` | `portable` makes `--backup` passphrase-encrypted by default |
| `BACKUP_PASSPHRASE_FILE` | empty | Root-only file with the portable passphrase, for unattended backups |
| `DASHBOARD_LINK` | `auto` | `auto`, `yes`, `no`: docker-dashboard entry |
| `DASHBOARD_SUBDOMAIN` | `lists` | Name under your domain in docker-dashboard |

---

## 9. Security

- **Containers:** all three run as the service account, with all capabilities dropped and `no-new-privileges`.
  The app's and the browser's root filesystems are read-only. Kometa can write only its config volume, and its
  runner script is mounted read-only.
- **Encryption at rest:** API keys, tokens, PINs and saved sessions are encrypted with the vault's app key. They
  are never sent back to the browser.
- **Kometa's config:** `config.yml` holds placeholders such as `<<LS_PLEX_TOKEN>>`, not secrets. Kometa gets the
  values as `KOMETA_*` environment variables, from a 0600 file that exists only until Kometa starts.
- **Browser container:** it publishes no ports. Only the app reaches noVNC, VNC and Chromium DevTools, and it
  proxies the noVNC page behind the web UI login. Chromium runs with `--no-sandbox` because the container has no
  capabilities for Chromium's own sandbox; the container is the sandbox. Anyone with the web UI login can use your
  signed-in streaming accounts in that browser, so keep the login on.
- **Network recorder:** off until you press Start. It records only the hosts you enter, removes secrets before
  keeping anything, keeps the capture in memory only (gone when stopped and restarted, or when the app restarts),
  and hands it out only through Download capture, behind the web UI login. Read a capture before you share it.
- **Your streaming passwords** are never typed, stored or asked for. You sign in yourself, and PIN-locked profiles
  are never unlocked.
- Reading your own account pages in an automated way may go against a service's terms of use. It's your account
  and your call. plex-listsync reads one page per list per run.

## 10. Files and backups

| Path | Contents |
|---|---|
| `/etc/plex-listsync/plex-listsync.conf` | Installer settings (0600) |
| `/etc/plex-listsync/secrets.enc` | Encrypted vault (web UI password, app key) |
| `/opt/plex-listsync/src/` | Build context (Dockerfile, app/, kometa/, browser/) |
| `/opt/plex-listsync/docker-compose.yml` | Generated; don't edit |
| `<DATA_DIR>/app/settings.json` | Lists, profiles, connections (secrets encrypted) |
| `<DATA_DIR>/app/sessions.json` | Saved streaming sessions (encrypted) and their last results |
| `<DATA_DIR>/app/state.json`, `cache/` | Run history, watchlist/Seerr memory, last good items per list |
| `<DATA_DIR>/app/journal.json`, `plan.json` | Change journal (last 30 runs with changes) and the last Plan |
| `<DATA_DIR>/app/watchlist-backups/<profile>/` | Watchlist backups (the last 20 per person), included in `--backup` |
| `<DATA_DIR>/kometa/config.yml`, `plex-listsync/` | Kometa's files, rewritten every run |
| `<DATA_DIR>/kometa/.plex-listsync/` | Runner state, heartbeat, last Kometa run log |
| `<DATA_DIR>/browser/` | Browser profile, only with `BROWSER_PROFILE=disk` (never backed up) |
| `/var/log/plex-listsync/installer-*.log` | Installer run logs (20 kept) |
| `/etc/cron.d/plex-listsync-backup`, `/var/log/plex-listsync-backup.log` | Daily backup (`BACKUP_SCHEDULE`) and its log |
| `<DATA_DIR>/app/backup-status.json` | Result of the last daily backup, shown under Alerts |
| `<DATA_DIR>/app/notify-log.json` | When each alert was last sent (repeats are held for a day) |

**Backups:** `sudo plex-listsync --backup --portable` writes a passphrase-encrypted `.plsbak` that restores on any
host with `--restore FILE`. It includes the app key and the saved sessions. Without the app key, the stored API
keys can't be decrypted, so keep the passphrase somewhere other than the backup.

**Daily backups:** on by default at 03:17 (`BACKUP_SCHEDULE`). For portable daily backups, put the passphrase in a
root-only file and point to it: `sudo plex-listsync --set BACKUP_FORMAT portable`, `--set BACKUP_PASSPHRASE_FILE
/root/.pls-pass`, then `--apply`. Turn them off with `--set BACKUP_SCHEDULE off` and `--apply`. A failed backup
shows under Kometa & schedule → Alerts and sends an alert.

## 11. Known limits and risks

- **Trakt** has been restricting third-party API use, and Kometa 2.5 dropped Trakt because of it. plex-listsync
  uses your own Trakt API app. If Trakt blocks it, Trakt lists fail on their own and keep their last items.
- **JustWatch** (unofficial API) and **FlixPatrol** (page scrape) can break without warning.
- **The 1.8.0 readers are first versions.** They were built from each service's help pages and the form of its
  title links, not from your signed-in pages. For each service you use: sign in once in Sessions → Browser, Save
  session, then **Debug** and check the titles against the service. Debug lists what every reading method found,
  so a wrong or missing title is easy to see; send the report to have the reader tuned (or put a fix in Sessions →
  Advanced). Where a list sits behind a tab or menu ("Purchases & Rentals", "Save List", "Watchlist"), the reader
  clicks it; if it can't find it, the read stops with that message instead of reading the wrong page.
- **Streaming-session readers** depend on each service's web pages. When a service changes its site, use
  **Debug** and the adapter overrides.
- **Netflix Top 10 and session titles** are matched by name. Check new lists with **Preview**.
- **Watchlist adds** only reach the owner and Plex Home users (a Plex limitation).
- **Removing a list** doesn't delete its collection. Delete it in Plex: every one carries the label
  `plex-listsync`.
- **Plex watchlist RSS** may return only the latest 25 items. For your own watchlist, use the **Server owner's
  Plex watchlist** source.
- **Streaming accounts are only read, never changed.** Reading My List through your signed-in session is itself
  automated access, which Netflix's Terms of Use (section 1.8) don't allow; Netflix may restrict an account that
  breaks them. Keep session reads infrequent.
- **Plex Lists** use Plex's undocumented Lists service (the calls watch.plex.tv makes). Plex can change it; a
  failing call stops that list's step with the error in the run log, and the rest of the run carries on. Lists
  live on plex.tv, so they need the server to reach the internet. Plex shows a list 15 titles at a time; plex-listsync
  follows the pages to read it whole and put it in order. If Plex stops giving the next page, the Plex Lists tab
  says "not checked: Plex showed N of M titles" and Diagnostics shows a sample of the second page.
- **Seerr for Kometa-only lists** depends on Kometa's report file. When Kometa lists no missing items there, the
  step is skipped quietly.

## 12. Troubleshooting

| Symptom | What to do |
|---|---|
| Saving fails: "The disk is full" (HTTP 507), or a red LOW DISK SPACE banner | `sudo plex-listsync --cleanup` (menu K). Before 1.10.0 every update left the old images behind (about 1 GB each); those go first. A build stops if Docker's disk has less than 3 GB free |
| "Plex is not configured" | Connections → Plex: URL and token, **Save**, **Test** |
| Plex test: "Connection reset by peer" | The URL is `http://` but Plex's Secure connections is **Required**: use `https://` (the default). See [4.1](#41-plex-url-and-token) |
| Plex test: "certificate verify failed" | Turn off **Check Plex's certificate** (Connections → Plex) |
| Plex test: "Connection refused" / "Nothing answered as Plex" | Wrong IP or port, Plex not running, or a firewall between this host and Plex |
| Kometa: "container not running" | `sudo plex-listsync --status`; menu 9 → 4 (Kometa runner log). "kometa.py not found" means the image layout changed: pin another `KOMETA_IMAGE` |
| "Collection Error: collection_order: custom can only be used with a single builder per collection" | Fixed in 1.2.9: update. Each list is now one Kometa `text` builder |
| Kometa run exit code ≠ 0 | `sudo plex-listsync --kometa-log 200`. Library names must match Plex exactly (Connections → Test lists them) |
| "Kometa: not started: TMDb refused the v3 API Key Kometa would use" | Before starting Kometa, plex-listsync checks the key with TMDb. Paste the 32-character **API Key** (not the Read Access Token) in Connections → TMDb and Save |
| "Kometa: stopped by an error: TMDb Error: Invalid API key" | Kometa needs TMDb's v3 API Key. Press Test on TMDb: it says whether Kometa's key works ([4.2](#42-tmdb-api-read-access-token)). Kometa exits with code 0 even then; plex-listsync reads its error summary and marks the run failed |
| A list fails | Open it and press **Preview**: the error and every match show there |
| "Test" says the list has no collection | Test runs Kometa for the list's collection only. Use **Plan** to check a watchlist- or Seerr-only list |
| Titles "not found on TMDb" | Preview shows the reason and the closest TMDb result. Send me that line if a title should have matched |
| Streaming list: "sign in again" | Sessions → **Open browser**, sign in, **Save session** (from 1.8.13 a good Test or run saves the session by itself, local storage included) |
| Streaming list: "Who's watching?" | Sessions → that service's **Profile** box → your profile name → **Save** |
| Streaming list finds no titles | Sessions → **Debug** for that service and kind → **Copy**, and adjust the adapter overrides |
| Watchlist add fails for a person | They must be a Plex Home user. Set their PIN if they have one |
| Browser not reachable | `sudo plex-listsync --status`; menu 9 → 6 (browser log) |
| Forgot the web UI password | `sudo plex-listsync --password`, then `--restart` |
| A 400-title list is too much for the watchlist | **Full lists** tab: load the list, filter "Available to me now", tick what you want next, **Add to watchlist**. Take the rest off in **Watchlists**; they stay in Full lists |
| Too many titles on a watchlist | **Watchlists** tab: filter (for example "Added by: Netflix My List - TV"), **Select all shown**, **Remove selected** |
| A run changed something you didn't want | **Plan & changes → Undo...** on that run |
| A streaming list has fewer titles than the service shows | The run log says why reading stopped, for example "read 450 titles over 78 pages; stopped because the row wrapped around". A line starting "stopped: page limit / time limit" means the list was cut short: send me the Debug output |
| A movie went to a TV list (or the reverse) | See *Mixed pages* in [6.1](#61-streaming-service-lists). Send me the title and the service |
| **Copy** does nothing | Fixed in 1.2.4 for the dialogs. If the copy still fails, the text is selected for you: press Ctrl+C |
| Anything else | Dashboard → **Diagnostics report** (or `sudo plex-listsync --diag`), and send it to me |

## License

MIT. See [LICENSE](LICENSE).# plex-listsync

Builds **Plex collections, playlists and watchlists from list websites and streaming services**, and can send
titles you don't own to **Radarr/Sonarr** or **Overseerr / Jellyseerr / Seerr**.

- **Kometa** does the collections, playlists and Radarr/Sonarr adds.
- The **plex-listsync app** adds what Kometa lacks:
  - more list sources: Trakt, streaming Top 10s, Plex watchlist RSS
  - streaming-service lists: catalog slices, plus your own My List, history and purchased library, read through a
    built-in browser you sign in to yourself
  - Plex watchlist adds and Seerr requests
  - per-person profiles, a schedule and a web UI
- safety tools: **Plan** (a dry run that shows what a run would change), **Test one list**, a **change journal**
  with **Undo**, and a **Diagnostics report**

It runs as three hardened Docker containers (app, Kometa, browser), installed and managed by one self-contained,
menu-driven installer: `plex-listsync-installer.sh`.

Author: netgeek1 & Claude (Anthropic) · License: MIT

```
 list sites ──► plex-listsync app ──► Kometa files (config.yml, collections, playlists) ──► Kometa ──► Plex
 (Trakt, TMDb,   │  resolves lists to TMDb IDs            runner in the kometa container   │  collections
  Netflix Top10, │                                                                           │  playlists
  JustWatch,     ├──► Plex watchlists (owner + Plex Home users)                              └► Radarr / Sonarr
  streaming      └──► Overseerr / Jellyseerr / Seerr requests for titles not in the library
  sessions, ...)
```

## Contents

1. [Requirements](#1-requirements)
2. [Install](#2-install)
3. [First-time setup, step by step](#3-first-time-setup-step-by-step)
4. [Getting each key and token](#4-getting-each-key-and-token)
5. [Web UI reference: every tab and option](#5-web-ui-reference-every-tab-and-option)
6. [List sources reference](#6-list-sources-reference)
7. [How a run works](#7-how-a-run-works)
8. [Installer reference: menu, CLI, settings](#8-installer-reference-menu-cli-settings)
9. [Security](#9-security)
10. [Files and backups](#10-files-and-backups)
11. [Known limits and risks](#11-known-limits-and-risks)
12. [Troubleshooting](#12-troubleshooting)

---

## 1. Requirements

| What | Needed for | Notes |
|---|---|---|
| Ubuntu or Debian host, amd64 or arm64, root/sudo | everything | Docker is installed for you if it's missing |
| About 3 GB RAM free | everything | Caps: app 384 MB, Kometa 2 GB, browser 1.5 GB |
| Plex Media Server + its token | everything except reading lists | The host must reach Plex over the network |
| TMDb account (free) | everything | All titles are matched on TMDb |
| Trakt account + a Trakt API app (free) | Trakt lists, Younify | Trakt VIP for Younify's streaming sync |
| Overseerr / Jellyseerr / Seerr | "request missing titles" | Optional |
| Radarr / Sonarr | "send missing titles to Radarr/Sonarr" | Optional |
| MDBList account (free) | MDBList list sources | Optional |
| Plex Pass | Plex watchlist RSS source | Optional |

## 2. Install

```sh
sudo ./plex-listsync-installer.sh              # interactive menu; choose 1) Full install
# or unattended, with defaults (port 8087, login 'admin' with a generated password):
sudo ./plex-listsync-installer.sh --install --yes
```

The installer does the following, in order:

1. Checks the OS and architecture and installs missing prerequisites. If Docker is missing, it installs Docker CE
   with the compose and buildx plugins from download.docker.com.
2. Creates the **`plexlistsync`** system account: nologin, no home folder, not in the docker group. All three
   containers run as this account.
3. Generates an **app encryption key** and the **web UI password**, and keeps both in an encrypted vault. The vault
   uses `systemd-creds` (bound to the TPM where there is one) or OpenSSL with a root-only key. Both values are
   injected when the containers start and are never written to the compose file. The app encrypts every API key,
   token, PIN and saved session with that key.
4. Copies the embedded source to `/opt/plex-listsync/src`. It builds the app and browser images, pulls the pinned
   Kometa image (`kometateam/kometa:v2.5.5`; 2.5.4 on 32-bit ARM, which 2.5.5 no longer supports), starts the containers and waits for the health checks.
5. If **docker-dashboard** is on the host, writes a custom-app entry for it (see below).
6. Installs itself as **`/usr/local/sbin/plex-listsync`**. From then on, run `sudo plex-listsync`.

The **web UI password** is printed at the end and also saved to `/etc/plex-listsync/initial-web-password`
(readable by root only). Delete that file once you've saved the password somewhere safe. Open
`http://<host>:8087/` and log in as `admin`.

**Updating:** run the new installer file with `sudo ./plex-listsync-installer.sh --apply`. Your data and
settings are kept.

### docker-dashboard

When docker-dashboard is installed (`DASHBOARD_LINK=auto`), the installer writes
`/opt/stacks/custom/plex-listsync/app.conf` with `MANAGED='no'`. Run `sudo docker-dashboard --apply` afterwards.

- docker-dashboard then adds the name (`https://lists.<domain>`), a card, the DNS entry, the wildcard certificate
  and health checks.
- It never starts, stops or rebuilds plex-listsync: this installer keeps doing that.
- If you edit the entry with docker-dashboard's own menu, this installer leaves it alone from then on.
- `DASHBOARD_LINK=no` turns this off, and `DASHBOARD_SUBDOMAIN` changes the name.

To reach the web UI only through the proxy, run `sudo plex-listsync --set BIND_ADDRESS 127.0.0.1`, then
`sudo plex-listsync --apply`. Keep the login on even behind the proxy: the app can act with your Plex token and
your streaming sessions.

---

## 3. First-time setup, step by step

Follow these in order. Every key and token below has its own how-to in [section 4](#4-getting-each-key-and-token).

> **The Save button.** Changes in the web UI are only kept when you press **Save** at the top right. "Unsaved
> changes" shows in orange until you do. The **Test** buttons use the saved settings, so save first.

**Step 1: Connections → Plex**
1. Enter the **URL** of your Plex server as this host reaches it, for example `http://192.168.0.10:32400`.
2. Enter the **Token**. See [4.1](#41-plex-url-and-token).
3. Enter the **Movie library** and **TV library** names exactly as they appear in Plex's sidebar.
4. Press **Save**, then **Test**. The test lists your libraries; check that both names match.

**Step 2: Connections → TMDb.** This is required: every title is matched on TMDb.
1. Paste the **API Read Access Token** (or the v3 API key). See [4.2](#42-tmdb-api-read-access-token).
2. Set **Language** (`en`) and **Region** (`US`).
3. Press **Save**, then **Test**.

**Step 3: optional connections.** Fill in only what you'll use, then press **Save** and **Test** each one.

| Connection | Needed for | How-to |
|---|---|---|
| Trakt | Trakt lists, Younify | [4.3](#43-trakt-api-app-client-id-and-secret) |
| Overseerr / Jellyseerr / Seerr | "request missing titles" | [4.4](#44-overseerr--jellyseerr--seerr-api-key) |
| Radarr / Sonarr | "send missing titles to Radarr/Sonarr" | [4.5](#45-radarr-and-sonarr-api-key-root-folder-quality-profile) |
| MDBList | MDBList list sources | [4.6](#46-mdblist-api-key) |

**Step 4: Profiles.** The server owner profile always exists.
- To use your Trakt data, press **Authorize Trakt** on your profile. See [4.3](#43-trakt-api-app-client-id-and-secret).
- For each Plex Home member, pick them next to **Add profile**, press it, and fill in the rest ([5.3](#53-profiles)).
- Press **Save**.

**Step 5: Sessions (streaming accounts)**
1. Press **Open browser**. A Chromium window opens in a new browser tab.
2. Go to the service (for example netflix.com) and **sign in yourself**, including 2FA.
3. Come back to Sessions and press **Save session** on that service's row.
4. If the service asks "Who's watching?", type your profile name in that service's **Profile** box and press
   **Save** at the top.
5. Press **Test**. It should report a number of titles. If it finds none, press **Debug**
   ([5.4](#54-sessions)).

**Step 6: Lists.** Press **Add list** for each list. Each list is either **Movies** or **TV shows**, because it
becomes a collection in one Plex library. For pages that mix both (My List, history), make two lists: one Movies,
one TV. Press **Preview** before **OK** to check the matched titles. Press **Save** when done.

**Step 7: Kometa & schedule.** Set when runs happen, and tick any built-in Kometa collections you want, such as
Oscars or Emmys.

**Step 8: First run, safely**
1. Read the safety notes in [7](#7-how-a-run-works).
2. Back up Plex's database first. Plex backs it up itself every few days (**Settings → Scheduled Tasks → Back up
   database every three days**); for a fresh copy, stop Plex and copy its `Plug-in Support/Databases` folder.
3. Press **Plan (dry run)** on the Dashboard. When it finishes, open **Plan & changes**: it lists, per list, every
   collection that would be created, every title that would be added or removed, and every Radarr/Sonarr add,
   Seerr request and watchlist add. Nothing is changed.
4. On **Lists**, press **Test** on one list. Kometa builds only that list's collection; its other outputs run too.
5. Check the collection in Plex. Not what you wanted? **Plan & changes → Undo...** on that run puts things back.
6. When happy, turn on the other lists and press **Run now**. Every run's changes are recorded and can be undone.

If anything goes wrong, press **Diagnostics report** on the Dashboard and send me the text.

---

## 4. Getting each key and token

### 4.1 Plex URL and token

**URL.** Use the address of the Plex server as this Docker host reaches it, for example `192.168.0.10`.
`https://` and Plex's default port **32400** are added when you leave them out, so that becomes
`https://192.168.0.10:32400`. Type a port only if you changed Plex's. If Plex runs in Docker on the same host, use
the host's LAN IP, not `localhost` (inside the container, `localhost` is the container itself).

**https and Plex's certificate.** plex-listsync talks to Plex over https by default.
- Plex's certificate is issued for `*.plex.direct`, not for your IP address, so it can't be checked when you
  connect by IP. **Check Plex's certificate** (under the URL) is therefore **off** by default.
- The connection is still encrypted; it just doesn't prove the server is your Plex, which on your own LAN is the
  usual trade-off.
- Turn the check on only with Plex's own `https://<ip-with-dashes>.<id>.plex.direct:32400` address. That address
  needs a DNS server that answers plex.direct names with private IPs: DNS-rebind protection, as on OPNsense, blocks
  it unless plex.direct is exempted.
- Type `http://` only if Plex's **Settings → Network → Secure connections** is **Disabled**. With **Required**,
  Plex drops plain http ("Connection reset by peer"). **Preferred** accepts both.

When the Test can't connect, it tries the host over http and https and on port 32400, and says which of these
applies.

**Token.** You need the **X-Plex-Token** of the server owner's account. Use one of these methods:

- **Method A (Plex's documented way)**
  1. Sign in to Plex Web App (`https://app.plex.tv`) as the server owner.
  2. Open any movie or episode in one of your libraries.
  3. Click the **⋯** (More) button, then **Get Info**.
  4. In the window that opens, click **View XML**. A new browser tab opens with the item's XML.
  5. Look at that tab's address bar. The URL ends in `X-Plex-Token=xxxxxxxxxxxxxxxxxxxx`. Copy the value after
     `X-Plex-Token=`.
- **Method B (if the token isn't in the URL; some Plex Web versions don't show it)**
  1. Signed in to `https://app.plex.tv` as the server owner, press **F12** to open the browser's developer tools.
  2. Go to **Application** (Chrome/Edge) or **Storage** (Firefox), then **Local Storage → https://app.plex.tv**.
  3. Copy the value of **myPlexAccessToken**.

Don't use the `PlexOnlineToken` from the server's `Preferences.xml`: Kometa's documentation warns against it.

Treat the token like a password: it gives full access to your Plex account. Paste it into **Connections → Plex →
Token**, then press **Save** and **Test**.

### 4.2 TMDb API Read Access Token

1. Create a free account at `https://www.themoviedb.org` (**Join TMDB**) and confirm your email address.
2. Log in, click your **avatar** (top right), then **Settings**.
3. In the left sidebar, click **API**. You can also go straight to `https://www.themoviedb.org/settings/api`.
4. If you don't have a key yet, request one. Choose personal / developer use, fill in the short form (a short
   description such as "personal Plex list sync" is enough), and accept the terms. Use a desktop browser: TMDb's
   form isn't made for phones.
5. On the API page, copy the **API Read Access Token**: the long value that starts with `eyJ`.
6. Paste it into **Connections → TMDb → API key or read token**, then press **Save** and **Test**.

The shorter **API Key** (32 characters) on the same page works too.

- plex-listsync accepts either one. Kometa accepts only the v3 API Key, but the Read Access Token contains it, so
  plex-listsync gives Kometa the key inside the token.
- The **Test** button says which kind you pasted and whether Kometa's key works.
- If the Test says there's no key for Kometa, paste the 32-character API Key instead.

### 4.3 Trakt API app (Client ID and Secret)

**Create the app (once):**
1. Log in at `https://trakt.tv`.
2. Go to `https://trakt.tv/oauth/applications` (**avatar → Settings → Your API Apps**), and click **New
   Application**.
3. **Name:** anything, for example `plex-listsync`. **Description:** optional.
4. **Redirect URI:** exactly `urn:ietf:wg:oauth:2.0:oob`. Leave the other fields empty.
5. Click **Save App**. Copy the **Client ID** and **Client Secret**.
6. Paste them into **Connections → Trakt**, then press **Save** and **Test**.

**Authorize a person (per profile):**
1. Go to **Profiles** and press **Authorize Trakt** on the profile.
2. Open the link shown (`https://trakt.tv/activate`) and enter the code shown. Approve.
3. The profile shows "authorized: <your Trakt username>" within a few seconds. Tokens refresh by themselves.

For public watchlists only, you can type a Trakt **public username** on the profile instead of authorizing.

**Younify (streaming history → Trakt):** this needs **Trakt VIP**. In the Trakt app, open **Settings →
Streaming Scrobbler** (Younify) and connect your services there. Trakt then holds your history and watchlist from
those services. plex-listsync reads them through your authorized Trakt profile.

### 4.4 Overseerr / Jellyseerr / Seerr API key

Seerr is the successor that merged Overseerr and Jellyseerr. All three use the same API, so pick any **Kind** in
the Connections tab.

1. Log in to Overseerr/Jellyseerr/Seerr as an administrator.
2. Go to **Settings → General**.
3. Copy the **API Key** (click the copy icon next to it).
4. In **Connections → Overseerr / Jellyseerr**, enter the **URL** (for example `http://192.168.0.10:5055`) and
   paste the **API key**. Press **Save** and **Test**.

**Seerr user ID (optional, per profile).** Requests are made as the API key's owner unless a profile has a Seerr
user ID. To find one, go to **Users** in Seerr and open the user; the number in the address bar
(`/users/5`) is the ID.

### 4.5 Radarr and Sonarr (API key, root folder, quality profile)

These are only used when a list sends missing titles to Radarr/Sonarr. Kometa adds them.

| Field | Where to find it in Radarr / Sonarr |
|---|---|
| **URL** | The address you open Radarr/Sonarr at, for example `http://192.168.0.10:7878` (Radarr) or `:8989` (Sonarr). Include the URL base if you set one, for example `/radarr` |
| **API key** | **Settings → General → Security → API Key** |
| **Root folder** | **Settings → Media Management → Root Folders**. Copy the path exactly as Radarr/Sonarr shows it, for example `/data/media/movies` |
| **Quality profile** | **Settings → Profiles**. Use the profile's exact name, for example `HD-1080p` |
| **Tag** | Any word. Titles added through plex-listsync get this tag (default `plex-listsync`), so you can find or remove them later |

### 4.6 MDBList API key

1. Log in at `https://mdblist.com`. You can sign in with Trakt.
2. Go to `https://mdblist.com/preferences/`, scroll down and expand **API Access**.
3. Copy the key into **Connections → MDBList → API key**, then press **Save**.

### 4.7 Plex watchlist RSS feed (Plex Pass)

1. In Plex Web, open **Settings** (wrench icon), then choose **Watchlist** in the left-hand list.
2. Generate the RSS feed for **your Watchlist**, or for your **friends' Watchlist**.
3. Copy the `https://rss.plex.tv/...` URL into a list with the **Plex watchlist RSS feed** source.

Plex Home members need their own Plex Pass for their own feed. There are reports of the feed returning at most
the latest 25 items. For your own full watchlist, the **Server owner's Plex watchlist** source (read by Kometa)
has no such limit.

---

## 5. Web UI reference: every tab and option

The top bar has the tabs, **Unsaved changes** (when you have edits), **Save**, and the app version.

### 5.1 Dashboard

| Item | What it does |
|---|---|
| **Run now** | One full run of every enabled list with the saved settings ([7](#7-how-a-run-works)) |
| **Run without Kometa** | Reads and resolves every list, writes Kometa's files, and does the Seerr and watchlist steps, but doesn't run Kometa. Use it to check lists without touching Plex collections |
| **Plan (dry run)** | Reads every enabled list and compares it with Plex, Radarr/Sonarr and the run memory. Shows what a run would change in **Plan & changes**. Changes nothing, not even the saved list results |
| **Diagnostics report** | One text report: versions, connection tests, every list with its last result and warnings, sessions, the last 10 runs, the change journal, Kometa's config and log tail, and the last run log. Keys, tokens, PINs, token URL parameters and Plex RSS IDs are removed; cookies are never included. **Copy** or **Download**. Read it before you share it: list names, titles, Plex user names and LAN addresses stay in |
| **Sync** card | Idle, or the step that's running |
| **Next scheduled run** | When the schedule fires next, or "schedule off" |
| **Kometa** card | The state of the Kometa runner: not running, running, last run OK, or the last exit code |
| **Lists** | How many lists are enabled, out of the total |
| **Remembered** | How many watchlist adds and Seerr requests plex-listsync remembers, so it doesn't repeat them |
| **Tasks** | Everything that works in the background (Run now, Run without Kometa, Plan, Test, Sync Plex Lists, Undo, watchlist removes and restores, adding picks, scheduled runs) waits its turn here, one at a time in the order asked, instead of failing with "a run is in progress". Shows the running task and its step, what's waiting (1st, 2nd... in line) and the last 5 finished (done, failed with the reason, cancelled). Asking for something already waiting or running doesn't add it twice. The header shows "Running: ..." while anything runs |
| **Cancel** (on a task) | A waiting task is removed. The running one stops at its next safe point: between lists, between Plex List changes, between steps, between undo changes; during Kometa, Kometa is asked to stop (it checks every 5 seconds). What it already changed stays and is in the change journal (**Plan & changes**), where it can be undone. Recent runs shows it as *cancelled*. Debug and Sessions → Test aren't queued: they run at once and wait for the built-in browser if a run is using it |
| **Recent runs** | The last 15 runs: start time, trigger (manual, schedule, cli, plan, test), result (OK, errors, cancelled), a summary per step, and how many changes were recorded |
| **Live log** + **Copy** | The current or last run's log, updated every 5 seconds. **Copy** puts it on the clipboard |

### 5.2 Lists

| Item | What it does |
|---|---|
| **Add list** | Opens the list editor (below) |
| **Export lists** | Downloads every list definition as JSON, without secrets |
| **Import lists** | Adds lists from an export. Lists whose name and type already exist are skipped |
| **Tick box** (first column), **Select all shown**, **Clear selection** | Select lists for the actions below; the header box selects or clears all |
| **Order** (⋮⋮ ▲ ▼) | Drag a list by its ⋮⋮ handle, or use the arrows. Runs go through the lists in this order. The same handles order Sessions, profiles and Plex Lists (the Plex Lists tab's order is also the order a run syncs them in). Press **Save** afterwards |
| **Turn on / Turn off** | Switches the ticked lists on or off. Press **Save** afterwards |
| **Edit selected** | The list editor for all ticked lists at once (two or more). Everything but name, type and source can be changed. A field where the lists differ shows *(mixed)* (empty box, half-ticked box, "(mixed)" choice). **Only what you change is applied**, to every ticked list; everything else stays as each list has it. For "shared with" and "watchlists" boxes, ticking or unticking one person adds or removes just that person on every list. Press **Save** afterwards |
| **Test selected** | One queued Test per ticked list (Dashboard → Tasks), with the Test options below |
| **Plan selected / Run selected** | Plan (dry run) or a run of just the ticked lists |
| **On** checkbox | Enables or disables the list without deleting it. Press **Save** afterwards |
| **Last result** | Item count and time of the last read, or "failed" (hover to see why) |
| **Edit / Copy** | Edit the list, or duplicate it (for example to make the TV twin of a Movies list) |
| **Test** | Runs this one saved list now, even if it's switched off: reads it, then Kometa builds **only its collection** (and its Radarr/Sonarr adds). Its Seerr and watchlist outputs run too; its playlist doesn't (use Run now). It changes Plex, and the changes are recorded for Undo. Needs a collection or Radarr/Sonarr output, and a name without `\|`. Options: **Use the saved titles** (don't read the source again: seconds instead of minutes for streaming lists) and **Run Kometa even if the collection already matches**. Without the second, Kometa is **skipped** when the collection in Plex already holds exactly the list's titles in its order, nothing Kometa is told has changed since it last built it (name, summary, visibility, sort, order...), and no missing titles would go to Radarr/Sonarr; the run log says why. Tick it after changing the collection by hand in Plex |
| **Plan** | Plan (dry run) for this one list |

**List editor: List section**

| Field | Meaning |
|---|---|
| **Name** | Becomes the collection and playlist name in Plex (plus the optional prefix from Kometa settings). It must be unique per type |
| **Type** | **Movies** or **TV shows**: which Plex library the collection goes into, and which titles are kept |
| **Enabled** | Read this list on runs |
| **Max items** | Cap on titles taken from the source. `0` = everything the source returns. Catalog sources always need a cap |
| **Summary** | Optional description shown on the collection/playlist in Plex |

**List editor: Source section.** Pick a **Source**; its own fields appear below it. [Section 6](#6-list-sources-reference)
describes every source and its fields.

**Collections and playlists, in Plex terms**

- A **collection** groups titles **inside one library**, like a shelf. It shows on the library's *Collections*
  tab and can also appear as a row on Home and Recommended. Everyone who has access to that library sees the same
  collection, including shared users. It isn't played as a sequence. A title can be in many collections, and
  deleting a collection never deletes the titles. This is what most lists should be, and it's the default.
- A **playlist** is an **ordered queue you play through**. It can mix movies and episodes from different
  libraries, and shows in the *Playlists* section in the sidebar. A playlist belongs to **one account**: Kometa
  makes yours and puts a copy in each user it's shared with, and each person's copy is their own. Use one when you
  want "play these in order", for example a franchise in watch order.

Both only ever contain titles you already own. The **Missing titles** option decides what happens to the rest.

**List editor: Outputs section**

| Option | Meaning |
|---|---|
| **Plex collection (owned titles)** | Kometa builds a collection of the titles you already own, in list order, labelled `plex-listsync`. It's kept in sync: titles that drop off the list leave the collection |
| **Show on Home** | Pins the collection as a row on your Plex Home |
| **Show on friends' Home** | Also pins it on shared users' Home screens |
| **Playlist** | Kometa also makes a playlist from the list |
| **Playlist shared with** | **all server users**, or chosen profiles (their **Plex user** must be set). The owner always gets it |
| **Add titles to these people's Plex watchlists** | Adds list titles to the chosen profiles' Plex watchlists: the server owner and Plex Home users only. Only for sources plex-listsync reads itself. Never removes anything |
| **only titles not already in the library** | With watchlist adds: skip titles you already own (recommended). In curated mode, curated mode decides instead |
| **Watchlist mode** | **all titles** (default): every title of the list goes on the watchlist. **curated: keep it short**: on each run the watchlist keeps only the person's **picks** (Full lists → Add to watchlist), the **newest N** titles of the source, and anything they **added themselves** (never touched). Everything else this source put on the watchlist is taken off: backed up first, recorded and undoable, and it stays in Full lists. A newest title you took off by hand isn't added back; the next one moves up. A source's Movies and TV lists count together (N across both, in the service's order), so give both the same settings |
| **Newest titles to keep** | N for curated mode (default 10). "Newest" is first in the service's order (for Netflix My List, the order of your My List row) |
| **only ones available to me now** | Curated mode: count only titles in your Plex library or streaming on My services (Full lists) towards N |
| **Plex List** | Keeps a **Plex List** on your Plex account in step with this list ([5.8](#58-plex-lists)). Off by default. Needs a source plex-listsync reads itself (not a Kometa builder, such as the Kometa watchlist source; to move titles off a watchlist onto a Plex List, use **Watchlists → Move to Plex List...**). Set **Max items** to `0` so the whole list is mirrored: titles past the limit count as gone |
| **Plex List layout** | **one list per source** (default): the source's Movies and TV lists become one Plex List, movies and shows together in the service's order (for Netflix My List, the order of your My List row). Give both halves the same settings; the first one's name and visibility are used. **this list on its own**: one Plex List per plex-listsync list ("… - Movies", "… - TV") |
| **Visibility** | Who can see the Plex List and its Removed companion: **Private** (default), Friends only, Friends of friends, Anyone signed in to Plex, Anyone. Changing it changes both lists on the next run |
| **Plex List name** | Empty: the source's name (for example "Netflix My List"). The companion is always "&lt;name&gt; - Removed". Renaming renames both on the next run |
| **Missing titles** | **ignore** (default for catalog lists); **send to Radarr / Sonarr** (Kometa adds them with your Radarr/Sonarr settings); **request in Overseerr / Jellyseerr** |
| **Seerr requests as** | The profile whose Seerr user ID makes the requests |

**List editor buttons**

| Button | What it does |
|---|---|
| **Preview** | Reads the source now, without saving, and shows every title with its TMDb ID and "in library / missing". The warnings explain each skipped title: other type (movie vs show), or not found, with the reason. For Kometa sources it shows the builder Kometa will get |
| **Delete** | Removes the list. Its existing Plex collection stays: delete it in Plex |
| **OK / Cancel** | Keep or drop your edits. Press **Save** afterwards to store them |

### 5.3 Profiles

A profile is a person **already on your Plex server**; nothing is created on Plex. **Add profile** offers your Plex
Home and shared users who don't have a profile yet (each disappears from the list once added, as on Add session);
pick one, or **Someone else** to type a Plex user name. The Plex user (and, for a Plex Home user, the Home user) are
filled in. A shared (non-Home) user gets playlists, but only Plex Home users have a watchlist plex-listsync can add
to. Each field:

| Field | Meaning |
|---|---|
| **Name** | Any display name |
| **Plex user (playlists)** | Their Plex username or title. Playlists are shared to it. Filled in when you pick the person under Add profile |
| **Plex Home user (watchlist)** | Their Plex Home user name, for watchlist adds. Leave it blank to use the Plex user above |
| **Watched titles: take them off this watchlist on each run** | Off by default. On each full run, any title on this person's watchlist that they've watched is taken off, not only ones a list added: each person's own watch state on your server (Plex Home users are read as themselves; a show once every episode outside Specials is watched). A title that isn't on your server counts once it's marked watched on Plex (Mark as Watched, here or in Plex). If a person's server watch state can't be read, their watchlist is left alone that run. **at most N per run** (25 by default; 0 = no limit). Plan shows what would come off; a backup is made first; it's recorded and can be undone; a list won't add a title back once it's been taken off. **Shows still getting new seasons**: a show taken off for being watched goes **back on** when a new episode airs anywhere (by TMDb), shown as added by "new season" (recorded, undoable); until they watch it again it doesn't count as watched. Shows taken off before 1.21.0 aren't put back |
| **Home user PIN** | Their Plex Home PIN, if they have one. Stored encrypted |
| **Seerr user ID** | Requests for this person are made as this Seerr user ([4.4](#44-overseerr--jellyseerr--seerr-api-key)) |
| **Trakt** | **Authorize Trakt** (device code, [4.3](#43-trakt-api-app-client-id-and-secret)) or a **public username**. **Disconnect** removes the stored tokens |
| **Remove profile** | Only possible when no list uses the profile |

### 5.4 Sessions

| Item | What it does |
|---|---|
| **Open browser** | Opens the built-in Chromium in a new tab (noVNC), behind the same login. Sign in to services here yourself |
| **Refresh** | Reloads the table |
| Status line | Whether the browser container is up, and its Chromium version |
| **Add session** | The page shows only the services you've added. Pick one from the list (services with a saved session say so) and press **Add session**; then **Save** (top right), **Open browser**, sign in, **Save session**. Until you first add or remove one, the page shows the services with a saved session or used by a list |
| **Remove** (per row) | Takes the service off this page. Its saved session stays (**Forget** deletes it) and lists that read it keep working; it's offered under Add session again. Press **Save** |
| **Tick box**, **Select all shown**, **Clear selection** | Select sessions for **Test selected** |
| **Test selected** | Tests each ticked session in turn, as **Test** does, and shows each result in its Last read cell (titles read and the first few, or the error). **Stop after this one** stops before the next. Stays on this page: leaving it stops the rest |
| **Service** + **Profile** box | The profile to pick when a service asks "Who's watching?" (Netflix, Peacock). A PIN-locked profile is never unlocked for you. Press **Save** after changing it |
| **Lists** | The list kinds this service's reader supports (`mylist`, `history`, `library`) |
| **Session** | When the session was saved, where it came from (browser or cookies.txt), and when it expires |
| **Last read** | OK with time, or the last error ("sign in again", "no titles found", ...) |
| **Save session** | Copies the service's cookies out of the browser into the app's encrypted store. Press after signing in. The site's local storage is saved (encrypted) too, because Disney+, Shudder and others keep the sign-in there: missing keys are put back before each read, and if the page shows the site signed out (or empty), the whole saved session is put back and the page read once more. After a read that finds titles, the session is saved again by itself when it is more than 12 hours old |
| **Test** | Reads the service's first list kind and shows the number of titles and a sample |
| **Debug** (with a kind picker) | Reads one list kind and shows the page address, the headings seen, which selector worked, the counts per selector, the labels in the section, a sample of the page code, the cleaned and raw titles, and a screenshot. **Copy** copies the text |
| **cookies.txt** | Upload cookies exported from your own browser (Netscape format) instead of signing in in the built-in browser |
| **Forget** | Deletes the saved session. The browser stays signed in until you sign out there |
| **Region** | Two-letter country code (`US`) for catalogs, Top 10s and service IDs |
| **Younify via Trakt** | Use the owner's Trakt (Younify) as the last step for My List and history |
| **Show service IDs** | Shows each service's TMDb provider ID and JustWatch code for your region. **Override TMDb / Override JW** let you fix a wrong one |
| **Advanced: adapter overrides (JSON)** | Change or add how a service page is read, without a new release. **Show built-in adapters** shows the format |
| **Network recorder** | Records the requests a site's web page makes in the built-in browser (every tab, only the **Hosts** you enter, default `plex.tv`), to work out an undocumented API. **Start recording**, use the site, **Stop**, **Download capture** (JSON). Kept: method, URL, the request body, status, and API replies (JSON/XML). Removed before anything is kept: tokens and keys (in URLs, headers and JSON), cookies, sign-in headers, email addresses, and any other copy of those values; page and script bodies aren't kept. Up to 2,000 requests. Nothing leaves plex-listsync until you download it |

**Adapter fields** (for the overrides): `url` is the page to open. `items` lists selectors as `{css, attr}`; the
first that yields real titles wins. Optional fields:
- `scope` and `scope_text` limit reading to one section, such as the row headed "My List".
- `scope_fallback` is used when no section matches.
- `skip` ignores pop-ups.
- `more` is a "next" or "show more" button to keep pressing.
- `split` keeps the show name from "Show: Season 1: Episode".
- `mixed: false` marks a page that holds only movies or only shows.
- `gate_text` names a profile picker page.

### 5.5 Connections

| Field | Meaning |
|---|---|
| **Plex: URL, Token** | Your Plex server and owner token ([4.1](#41-plex-url-and-token)). `https://` and port `32400` are added when left out |
| **Plex: Check Plex Lists access** | Creates a private list named `pls-check-…` on your Plex account, adds and removes one title, then deletes it, once with the Plex token and once through the built-in browser (sign in to watch.plex.tv there first). Shows which way works; needed before Plex List output. Leaves nothing behind |
| **Plex: Plex Lists sign in with** | **the Plex token** (default; your check showed it works) or **the built-in browser** (calls go through watch.plex.tv there, which must stay signed in). Used by the Plex List output ([5.8](#58-plex-lists)) |
| **Plex: Check Plex's certificate** | Off by default: Plex's certificate is for `*.plex.direct`, so it can't match an IP address. Turn on only with a plex.direct URL ([4.1](#41-plex-url-and-token)) |
| **Plex: Movie library, TV library** | Exact Plex library names that collections and playlists go into. The libraries must use the Plex Movie / Plex TV Series agents |
| **TMDb: API key or read token** | [4.2](#42-tmdb-api-read-access-token) |
| **TMDb: Language** | Language for TMDb titles and searches (`en`) |
| **TMDb: Region** | Region for TMDb charts (`US`) |
| **Trakt: Client ID, Client secret** | [4.3](#43-trakt-api-app-client-id-and-secret) |
| **Seerr: Kind, URL, API key** | [4.4](#44-overseerr--jellyseerr--seerr-api-key). Kind is a label only |
| **Radarr: URL, API key, Root folder, Quality profile, Tag** | [4.5](#45-radarr-and-sonarr-api-key-root-folder-quality-profile) |
| **Radarr: Monitor** | Added movies are monitored |
| **Radarr: Search on add** | Radarr searches for the movie right away |
| **Sonarr: URL, API key, Root folder, Quality profile, Tag** | [4.5](#45-radarr-and-sonarr-api-key-root-folder-quality-profile) |
| **Sonarr: Monitor** | Which episodes Sonarr monitors: `all`, `future`, `missing`, `existing`, `pilot`, `first` (season), `latest` (season), `none` |
| **Sonarr: Search on add** | Sonarr searches right away |
| **Sonarr: Season folders** | Use season folders |
| **MDBList: API key** | [4.6](#46-mdblist-api-key) |
| **Test** buttons | Check each connection with the **saved** settings |

Secrets show as `********`. Leave a masked field alone to keep the stored value; type over it to replace it.

### 5.6 Full lists

A source's whole list, for example all of Netflix My List, so that your Plex watchlist only needs to hold what you
actually want to watch.

- **The whole list:** the Movies and TV halves (one per library) are put back together, in the service's own order
  (#1 is first on the service's page), from the last time the lists were read. Nothing leaves this list when it
  leaves the watchlist.

| Item | What it does |
|---|---|
| **List**, **Person**, **Load** | Which full list, and whose watchlist to compare it with |
| **My services** | Tick the services you subscribe to, then **Save my services**. Used for "Streaming on" and "Available" |
| Columns | # (order on the service), title, Movie/TV, **In library**, **Streaming on** (your services that stream it in your region, by subscription, free or with ads, according to TMDb), **On watchlist**, **Picked** |
| Filters | Movies / TV; **available to me now** (in your library or on one of your services); in library; streaming on one service; on the watchlist or not; picked or not; title text |
| **Add to watchlist** | Puts the ticked titles on the person's Plex watchlist and remembers them as **picks**. A pick is added even if a list added it once before and it was later removed |
| **Take off watchlist** | Takes the ticked titles off the watchlist and forgets the picks. They stay in the full list. A backup is made first, more than 25 needs `REMOVE` typed, and it can be undone in Plan & changes |
| **Fix** (on each row) | The title matched the wrong movie or show. Search TMDb (posters, years, Movie/TV, "on the service"), then **Use this**; or **Not a title: leave it out**. See *Manual matching* below |
| **Add to a Plex List...** | Copies the ticked titles onto one of a person's Plex Lists (Watch later, any of their own, a new one, or a pasted link). Nothing else changes: titles stay where they are. A title that only has a TMDb id is found in Plex's catalogue first. Recorded and undoable. Also on **Watchlists** and in **Plex Lists for later** |
| **Add titles...** (a Plex List for later) | Search TMDb and **Add** titles straight onto that Plex List, as its person. Tick several results to add them at once, or send the ticked ones to **a person's watchlist**, another Plex List or a title set. **Add many at once**: paste titles or IDs, one per line; they're looked up and shown ticked, so you can untick a wrong match before adding |
| **Plex Lists for later** | Each one is a full list too, named "… (for later, person)", read from Plex as it is now. **Move back to watchlist** and **Take off the list** (not back on the watchlist) for the ticked titles; both recorded and undoable. If a list uses it as its source, that list's full list has these tools instead |
| **Add titles...** / **Remove from the list** | Only for a list whose source is a title set: opens the title set's editor (search TMDb and add), or takes the ticked titles out of the set. The full list changes at once |
| **Add to a title set...** | Copies the ticked titles into a title set (pick one or name a new one). Also on **Watchlists** and in **Plex Lists for later** |
| **Matching** | The titles you matched by hand (each with **Back to automatic**), and the titles the service lists that matched nothing on TMDb, each with **Fix** |

**Plex Lists page: Plex Lists for later.** Below the synced lists: every person's lists for later, with the number of
titles (as last read), a link to Plex, what was moved there and back (from the change journal), **Full list** and
**Forget** (stops offering it; the list stays on Plex).

<a id="title-sets"></a>**Title sets (hand-picked titles).** A title set is a named list of movies and shows that you pick yourself,
each with its TMDb ID, so nothing is guessed from a name. Make one in a list's source (**Hand-picked titles** →
**New set...**) and fill it in **Edit titles...**: search TMDb (posters, years, Movie/TV, **Add**), or paste many at
once (titles or IDs, the fixed-list format: each is looked up and shown ticked, so you can untick a wrong match first). Each title has ↑ ↓ (its order in the collection)
and × (remove). Tick several search results to add them at once, or send the ticked ones to **a person's watchlist** or a
Plex List. **Make the TV list** / **Make the Movies list** copies the list that uses the set, with the same
outputs, for the other type (then Save). Changes to a set are saved at once, not with the Save button, and Full lists
show them straight away; collections, Plex Lists and watchlists follow on the next run. A typed **Fixed list of
titles or IDs** has **Convert to a title set...**: it looks the titles up once, makes the set, and switches every
list with the same typed text (its Movies and TV pair) to it; check the titles, then Save. Sets are kept in the app's
state (`/data`), and a set a list still uses can't be deleted.

**Stable reads.** A title read by name from a service keeps the match it got the first time (movie or show, and
which one), so a read that misses a tile's "1 Season" label can't swap a series for the film of the same name and
make the series look as if it left the service. The service's own movie/show label still wins, and a manual fix
always wins (fixing a title also forgets its remembered match). A list of 20+ titles that suddenly reads as less than
half is treated as a short read: the last good titles are kept until two reads in a row agree on the smaller size.
Movies Anywhere's page says how many movies you have; a read of far fewer is a short read too.

**Manual matching.** A fix belongs to the title as the service shows it (shown in [brackets] when it differs) and is
shared by every list from that service: its watchlist and purchases, Movies and TV. It wins over automatic matching
on every run. A fix to the other type moves the title to the other list (a "movie" that's really a series goes to the
TV list). Full lists change at once; collections and Plex Lists follow on the next run or **Sync Plex Lists**,
without reading the service again; on a Plex List the wrong title is taken off without going to "- Removed". A fix
only adds a title while the service still lists it. Fixes are kept in the app's state and are never changed by a run.

Checking where each title streams takes about a minute the first time for a 400-title list. The answers are kept
for a day.

**Hover a title** (here and on Watchlists) for a card with the poster, year, type, TMDb rating, genres, runtime or
number of seasons, the summary, and where it streams, with your services first. Details come from TMDb and are kept
for a week. The poster loads straight from TMDb's image server (`image.tmdb.org`) into your browser.

### 5.7 Watchlists

The whole Plex watchlist of one person (you or a Plex Home user), to clean up in bulk.

| Item | What it does |
|---|---|
| **Person**, **Load watchlist** | Reads that person's entire watchlist from Plex: titles you added by hand as well as ones plex-listsync added |
| Columns | Title (year), Movie or TV, date added, **In library** (the title is on your server), **Watched** (this person's own watch state on your server, Plex Home users read as themselves; a title not on your server: Plex's online watch state; a show counts once every episode outside Specials is watched, and shows watched/total episodes), **Added by**: the plex-listsync list that added it (matched by Plex id, or by TMDb id when Plex lists the title under another id); *not by plex-listsync* (by hand, the Plex apps or another tool); or *not recorded; added during a plex-listsync run* (Plex's "added" time falls inside a run, but plex-listsync has no record of adding it: worth a look; **Diagnostics** lists these with their ids). Hover the date for the time. The **Added by** filter has each of these |
| Filters | Movies / TV; in my library / not; watched / not; added by plex-listsync (any list or one list) or by hand; added more than N days ago; release year from–to; title contains. They combine |
| **Paste a list** | Titles (`Dark`, `Dark (2017)`) or IDs (`tmdb:70523`, `tt5753856`, `tvdb:334824`), one per line, then **Match and select**. It reports what matched, what's ambiguous (add a year) and what isn't on the watchlist. Nothing is removed yet |
| **Select all shown** / **Clear selection** | Ticks every title the filters show, or clears the ticks |
| **Mark watched** | Any profile's watchlist. Does what **Mark as Watched** in Plex's own watchlist menu does, as that person (Plex's online watch state; Plex Home users through their own account, with their PIN if set). Titles in your libraries are also marked watched on your server with that person's own watch state (a show: every episode). Titles already watched are skipped. Recorded in Plan & changes; Undo marks them unwatched again, online and on the server |
| **Move to Plex List...** | Moves the ticked titles to a **Plex List for later**, as that person: pick a list you've moved titles to before, **one of their own Plex Lists** (read from their Plex profile's lists page; lists plex-listsync keeps in step are shown but can't be picked), make a **new** one (private by default), or **paste the watch.plex.tv link** of another Plex List. Each title goes onto the list first and only then comes off the watchlist (if the list refuses it, it stays on the watchlist). A backup of the watchlist is made first; recorded in Plan & changes, and Undo puts them back. Lists won't add a moved title back to the watchlist. Lists plex-listsync keeps in step with a source (Plex List output) can't be used: a sync would take the titles off again |
| **Plex Lists for later** | Below the table: pick one of the lists you've moved titles to, **Show** what's on it (titles added in Plex too), tick, **Move back to watchlist** (back on the watchlist first, then off the list; recorded and undoable). **Open on Plex**; **Forget this list** stops offering it here (the list stays on Plex) |
| **Add titles...** | Search TMDb, or **paste many** titles or IDs (one per line), and add them to this person's watchlist. Pasted lines are looked up and shown ticked, with poster and year: untick any wrong match, then add. The bar can also send the ticked ones to a Plex List or a title set. Recorded and undoable |
| **Add to a title set...** | Copies the ticked titles into a title set ([Title sets](#title-sets)); they stay on the watchlist |
| **Remove selected** | Removes the ticked titles. A backup of the whole watchlist is saved first. More than 25 titles needs `REMOVE` typed. The removal shows in Plan & changes and can be undone there. Lists won't add removed titles back |
| **Back up now** | Saves the whole watchlist (the last 20 backups per person are kept) |
| **Backups**, **View**, **Download** | Pick a backup; View lists its titles and whether each is on the watchlist now; Download saves it as JSON |
| **Restore selected** / **Restore all missing** | In a backup view: puts the ticked titles (or every title not on the watchlist now) back. More than 25 needs `RESTORE` typed. Recorded in Plan & changes |

Removing, restoring, marking watched and moving run in the background, like a run: watch the Dashboard's live log.

A saved list whose source is **Server owner's Plex watchlist (Kometa)** can't have a Plex List output: Kometa reads
that watchlist while it builds, so plex-listsync never sees the titles (and it would copy the whole watchlist, not
move anything). To park titles for later, use **Move to Plex List...** here.

### 5.8 Plex Lists

Plex Lists hold movies and shows together and live on your **Plex account** (Plex's online service), so they show on
watch.plex.tv and in every Plex app, not only on this server. Your server can't make them, so plex-listsync talks to
Plex's Lists service with your Plex token (Connections → Plex). Plex hasn't documented that service; plex-listsync uses
the same calls watch.plex.tv makes.

**What each run does**, for every list with **Plex List** on (Lists → Edit → Outputs):
1. The first time, it creates the Plex List (Private unless you chose otherwise) and matches each title to Plex.
   A 400-title list takes a few minutes on the first run; matches are remembered after that.
2. New titles of the source are added, in the source's order.
3. A title that **left the source** (taken off Netflix My List, or gone from Netflix), or that you **watched in
   Plex** (a movie watched; a show with every episode on your server watched), moves to the companion list
   **"&lt;name&gt; - Removed"**. That list is made the first time it's needed.
4. A title in Removed that is **back on the source** and not watched moves back. A **show that gets a new episode**
   (it airs anywhere, by TMDb, not only once it's on your server) counts as not watched again, so a watched show
   that's still on the source moves back when its next season starts.
5. The main list is put in the source's order. Titles you add to it yourself on watch.plex.tv stay, at the end.
   A title of the source you take off the main list by hand is put back (it's a mirror); take it off the source
   instead.
6. Plex's Lists service limits how fast changes can be made ("Rate limit exceeded!" after about 20 quick changes).
   plex-listsync makes about one change a second; if Plex still refuses, it waits (20 s, 45 s, 90 s, 180 s), slows
   down and tries again, and remembers the slower pace. If Plex keeps refusing, the run stops that list cleanly and
   the next run carries on where it stopped. A first run of a 400-title list takes several minutes.
7. If many titles vanish from the source at once (more than a quarter of the list and more than 10), that's treated
   as a short read of the service page, not real removals: nothing is moved that run, and the run says so.

Only lists plex-listsync created are changed; it remembers their IDs. If you delete one on watch.plex.tv, the next
run makes it again. Titles Plex can't find are listed and left off.

**The Plex Lists tab** shows each list with links to both lists on watch.plex.tv, how many titles each holds, whether
the order was checked, the titles Plex couldn't find, every Removed title with **why** and **since when**, and the
history of moves. Plex Lists can't hold notes, so this is where the "why" lives.

**Plan** shows each list to create, every add, every move to Removed (with the reason) and every move back, before
anything happens. Titles not matched to Plex yet are matched during the run. **Undo** of a run takes its adds off,
puts its removals back, deletes lists that run created, and restores plex-listsync's record of them.

**To remove on the service** (top of the Plex Lists tab): titles still on a streaming service's My List that you
marked (**Full lists → Mark: remove on the service**) or that you watched in Plex. plex-listsync **never changes your
streaming account**: Netflix's Terms of Use (section 1.8) forbid automated access, so removing stays a manual job.
Each row has a link to the title on the service's search (Netflix), and **Copy titles** copies the list. A title
leaves by itself once My List is read without it; **Done: hide ticked** hides it sooner. "Watched in Plex" is known
for titles already matched to Plex, which the Plex List output does.

**If a Plex List isn't created:** the run log's "Plex Lists" step says why, for example "skipped (no list in this run
has Plex List on)" or the error from Plex. Plan never creates anything.

**Sync only the Plex Lists:** **Sync Plex Lists** on the Dashboard, or **Sync Plex Lists now** on the Plex Lists tab,
updates just the Plex Lists (and their "- Removed" lists). It uses the titles saved by the last read, so the
streaming services aren't opened and Kometa, watchlists, Seerr and Radarr/Sonarr are skipped; it's quick and
handy to finish a list that Plex's rate limit cut short. Tick **Read the services again first** to read My List
before syncing. To sync only some, tick them on the Plex Lists tab (**Select all shown** / **Clear selection**) and
press **Sync selected**. It's journaled like any run, so Undo works. Command line: `sudo plex-listsync --sync-plex-lists
[--reread]`, or `docker exec plex-listsync python3 /app/app.py plexlists [--reread]`.

**Signing in** (Connections → Plex → **Plex Lists sign in with**): **the Plex token** (default) needs nothing else.
**the built-in browser** sends the calls through watch.plex.tv in the built-in browser, which must stay signed in
there; use it only if Plex stops accepting the token for Lists. **Check Plex Lists access** tests both.

### 5.9 Plan & changes

**Last plan** shows the latest Plan, list by list. Click a line to see its titles.

| Line | Meaning |
|---|---|
| *N title(s) in the list: X in your library, Y not* | How the list's titles match your library |
| **Create collection** / **Add to collection** / **Remove from collection** | What Kometa would do to the list's collection. Removals are titles in the collection that are no longer on the list |
| *a collection named ... already exists and wasn't made by plex-listsync* | A collection of yours has the same name. Kometa would take it over and sync it to the list: rename the list if you don't want that |
| **Create playlist** / **Update playlist** | The owner's playlist; shared users get their own copy |
| **Add to Radarr / Sonarr** | Missing titles not already in Radarr/Sonarr |
| **Request in Overseerr/Jellyseerr** | Missing titles not requested before, up to the per-run cap |
| **Add to ...'s Plex watchlist** | Titles not added before, up to the per-run cap. Titles already on the watchlist are skipped during the run |
| Notes | Kometa-read sources (IMDb, Letterboxd, ...) and Kometa's built-in collections can't be known in advance; the plan shows what exists today |

**Change journal** lists, for the last 30 runs that changed anything, what each one changed:

- Kometa's part, found by reading Plex before and after Kometa runs:
  - collections created, deleted, or with titles added or removed, in the movie and TV libraries (including
    Kometa's built-in collections)
  - the owner's playlists
  - Radarr/Sonarr titles that appeared with your tag
- plex-listsync's part: each Seerr request and each Plex watchlist add.

**Undo...** shows every step first and needs you to type `UNDO`. What it does:

| Change | Undo |
|---|---|
| Collection created | Deleted. The movies and shows in it stay |
| Titles added to / removed from a collection or playlist | Taken out / put back |
| Playlist created | The owner's playlist is deleted. Copies in shared users' accounts stay (Plex keeps those per user) |
| Radarr/Sonarr add | Removed from Radarr/Sonarr, files kept, no import exclusion. Titles already downloaded are left alone |
| Seerr request | The request is deleted |
| Watchlist add | Removed from that person's watchlist |
| Watchlist remove (Watchlists page, or watched titles taken off) | Put back on that person's watchlist |
| Marked watched | Marked unwatched again: online, and on your server if it was marked there, as that person |
| Collection or playlist deleted | Can't be recreated; the next run with its list on rebuilds it |

- Steps that are no longer needed (already gone, changed by hand) are skipped and shown.
- **Also turn off the lists this run used** (on by default) stops the next run from redoing the changes. Kometa's
  built-in collections stay ticked: untick them in Kometa & schedule if you undid them.
- Undone watchlist adds and Seerr requests are forgotten, so a later run may do them again if their list is on.
- Changes made outside a run (by hand, by Kometa run from elsewhere) aren't recorded.

### 5.10 Kometa & schedule

| Field | Meaning |
|---|---|
| **Scheduled runs** | Turns the schedule on or off |
| **Every N hours** | Run every N hours (default 6). `0` = only the fixed times |
| **And/or at times** | Fixed times, comma separated, for example `06:00, 18:00`. These use the installer's `TIMEZONE`. A fixed time that passes while the app is down runs when it comes back |
| **Watchlist adds per run** | Most watchlist adds in one run, all lists and people together (default 50). The rest follow on the next run. `0` = no limit |
| **Adds to a watchlist Seerr auto-requests** | **Request-loop guard.** Overseerr/Jellyseerr can auto-request everything on a person's Plex watchlist; then each title plex-listsync adds becomes a request and a download. plex-listsync reads it from Seerr for each watchlist person (the user's auto-request permission, or admin, **and** their own "auto-request movies/series" switch) and adds at most this many per type per run to such a watchlist (default 3; 0 = none). The rest are held back and shown in the run. A profile's **Seerr auto-requests: Wanted** lifts the limit for that person. The list editor and Plan say which watchlists Seerr auto-requests |
| **Seerr requests per run** | Most Seerr requests in one run (default 25). `0` = no limit: every missing title is requested at once |
| **Source timeout (s)** | How long to wait for each website (default 30) |
| **Use Kometa** | Write Kometa's files and run it. Off = lists, watchlists and Seerr only |
| **Secrets in config.yml** | `env` (default): config.yml holds Kometa placeholders such as `<<LS_TMDB_APIKEY>>`, and the values are handed to Kometa as `KOMETA_LS_TMDB_APIKEY` only for the run. `inline` writes the values into config.yml |
| **Collection name prefix** | Text put in front of every collection/playlist name, for example `★ ` |
| **Run timeout (min)** | How long to wait for a Kometa run (default 120). Kometa keeps going after that; only the wait stops |
| **Log missing titles** | Kometa lists missing titles in its log |
| **Verify TLS** | Check TLS certificates for Radarr, Sonarr and the sites Kometa reads. Plex has its own setting (Connections → Plex). Turn off only for self-signed certificates |
| **Kometa built-in collections** | Tick Kometa's ready-made collections per library. Movies: `oscars`, `golden`, `bafta`, `cannes`, `berlinale`, `venice`, `sundance`, `spirit`, `choice`, `nfr`, `razzie`, `separator_award`, `basic`, `imdb`, `tmdb`, `streaming`, `studio`, `genre`, `franchise`, `universe`, `decade`, `seasonal`. TV: `emmy`, `golden`, `bafta`, `choice`, `separator_award`, `basic`, `imdb`, `tmdb`, `streaming`, `network`, `genre`, `decade`. Each one can create many collections: try one at a time |
| **Write Kometa files now** | Writes config.yml and the collection/playlist files from the last list results, without running anything |
| **View generated files** | Shows exactly what Kometa will get (secrets masked). Read it before the first real run |
| **Kometa log** + **Copy** | The output of the last Kometa run |
| **Forget pushed watchlist items** | Clears the memory of what was added to watchlists. The next run checks again; titles still on a watchlist aren't added twice |
| **Forget Seerr requests** | Clears the memory of what was requested. The next run checks again; Seerr skips what it already has |

**Alerts (running unattended)**

| Field | Meaning |
|---|---|
| **Apprise URLs** | Optional. Where messages go: one or more [Apprise URLs](https://github.com/caronc/apprise/wiki), separated by commas or new lines, for example `ntfys://ntfy.sh/my-topic`, `discord://id/token`, `tgram://bottoken/chatid`, `mailtos://user:pass@example.com`. Stored encrypted, never shown again (the box shows dots) |
| **Syslog** | Tick **send alerts to a syslog server**, then: **Server** (address or name; "localhost" is the app's own container, so use the host's or server's address), **Protocol / port** (UDP or TCP on 514, TLS on 6514; **check the server's certificate** for TLS), **Format** (RFC 5424, or RFC 3164/BSD for older servers) and **facility** (`user`, `daemon`, `local0`-`local7`). One line per message, tag `plex-listsync`, severity `err` (failed run, sign-in, backup), `warning` (short read, held back) or `info` (summary) |
| **Mail (SMTP)** | Tick **send alerts by mail**, then: **Server**, **Security / port** (STARTTLS on 587, SSL/TLS on 465, None on 25), **Login** (leave empty for a server or relay that takes mail without one; the password is stored encrypted), **From** (empty = the login when the login is a mail address; otherwise required), **To** (one or more, separated by commas) and **check the server's certificate** |
| *Scaleway Transactional Email* | Server `smtp.tem.scaleway.com`; Security STARTTLS on 587, or SSL/TLS on 465 or 2465; Login user = your **Project ID** (shown under Transactional Email → your domain → Overview → SMTP configuration), password = the **secret key** of an API key with Transactional Email permissions (not the access key `SCW...`); **From** = an address on the domain you verified in Transactional Email (required, because the Project ID isn't an address) |
| **Send a test message** | Sends one message to every channel set (Apprise, syslog, mail), as the form is now (no need to save first), and shows each channel's result |
| **Send a message when** | A scheduled run had errors; a list read came back short (the last good titles were kept); titles were held back by the request-loop guard; a streaming sign-in stopped working; a scheduled backup failed; the daily summary. Manual runs never send alerts. The same problem is sent at most once a day |
| **Daily summary at** | Time (the installer's `TIMEZONE`) for the summary: runs and failures in the last day, journal changes, failed sign-ins, the last backup, Plex List titles without a match, titles waiting in "To remove on the service" |
| **Check the sign-ins at** | Each day every added streaming service is read once (queued; shown in Tasks). One that stopped working, or whose sign-in expires within 3 days, sends a message. It changes nothing |
| **Last backup** | The result of the installer's daily backup (`BACKUP_SCHEDULE`) |

---

## 6. List sources reference

"Read by" says who fetches the list. Watchlist adds and Seerr requests by plex-listsync only work for sources it
reads itself. Each source is isolated: if one fails, that list keeps its **last good items** and the run carries
on with the rest.

| Source | Read by | Fields |
|---|---|---|
| **Streaming service** | plex-listsync | **Service**, **List** kind, and the fields for that kind (below) |
| **Plex watchlist RSS feed** | plex-listsync | **RSS URL** `https://rss.plex.tv/...` ([4.7](#47-plex-watchlist-rss-feed-plex-pass)) |
| **Trakt list** | plex-listsync | **List URL** `https://trakt.tv/users/<user>/lists/<list>`; **Private list owner**: the profile whose authorized Trakt can read a private list |
| **Trakt chart** | plex-listsync | **Chart**: `trending`, `popular`, `anticipated`, `boxoffice` (movies), `watched_weekly`, `watched_monthly`, `watched_yearly`, `played_weekly`, `collected_weekly` |
| **Trakt watchlist** | plex-listsync | **Profile** (authorized, or with a public username). Younify fills this |
| **Trakt recommendations** | plex-listsync | **Profile** (must be authorized) |
| **TMDb chart** | plex-listsync | **Chart**. Movies: `popular`, `top_rated`, `now_playing`, `upcoming`, `trending_day`, `trending_week`. TV: `popular`, `top_rated`, `on_the_air`, `airing_today`, `trending_day`, `trending_week` |
| **TMDb list** | plex-listsync | **List ID or URL** (public TMDb list) |
| **Netflix official Top 10** | plex-listsync | **Region**: `global` or a 2-letter country code. **Language**: `all`, `english`, `non-english` (the global data only) |
| **JustWatch** | plex-listsync | **Service** code (`nfx`, `amp`, `dnp`, `mxx`, `atp`, `pmp`, `hlu`, `pct`, ...), **Country**, **Sort** (`popular` / `trending`). Unofficial API |
| **FlixPatrol Top 10** | plex-listsync | **Service**, **Country slug** (`world`, `united-states`, ...). Experimental page scrape |
| **A Plex List for later** | plex-listsync | **Plex List**: one of the lists titles were moved to from a watchlist (Watchlists → Move to Plex List...), anyone's. Read from Plex on each run, in its order; a Movies list takes its movies and a TV list its shows. Titles added to it in Plex count too |
| **Hand-picked titles** | plex-listsync | **Title set**: titles you pick with a TMDb search and keep in a named set ([Title sets](#title-sets)). One set can feed a Movies list and a TV list: each takes its own type, and one edit changes both |
| **Fixed list of titles or IDs** | plex-listsync | **Titles or IDs**, one title per line with an optional `(year)` and `[movie]` / `[tv]` (`Violent Night 2`, `The Matrix (1999)`, `Dune [movie]`), or lines of IDs: `tt0133093`, `603`, `movie:603`, `tv:1399`, `tvdb:81189` (commas or spaces between them). The same text works for a Movies list and a TV list; each keeps its own type, and a name without `[movie]`/`[tv]` goes to the better-known title. A bare number is a TMDb ID of the list's type (write a film called 2012 as `2012 (2009)`); `#` starts a comment |
| **IMDb chart** | Kometa | **Chart**: `top_movies`, `popular_movies`, `top_english`, `top_indian`, `lowest_rated`, `box_office`, `top_shows`, `popular_shows` |
| **IMDb list or search URL** | Kometa | **URL** of an IMDb list (`/list/ls...`) or an IMDb advanced search |
| **IMDb award event** | Kometa | **Event**: `oscars`, `golden_globes`, `emmys`, `bafta`, `cannes`, `sundance`, `sag`, or any `ev#######` ID; **Year**: a year or `latest`; **Winners only** |
| **Letterboxd list** | Kometa | **URL** `https://letterboxd.com/<user>/list/<list>/` |
| **MDBList list** | Kometa | **URL** `https://mdblist.com/lists/<user>/<list>` (needs the MDBList key). Rotten Tomatoes and Metacritic lists are usually found here |
| **Server owner's Plex watchlist** | Kometa | **Sort**: `added.desc`, `added.asc`, `title.asc`, `release.desc`, `critic_rating.desc`, `audience_rating.desc` |
| **Custom Kometa builder YAML** | Kometa | **Builder YAML**: any Kometa builder (`imdb_search`, `tmdb_discover`, ...). Kometa 2.5 and later have no Trakt builders: use the Trakt sources above |

### 6.1 Streaming service lists

Services: Netflix, HBO Max, Paramount+, Tubi, Apple TV+, Peacock, Pluto TV, Hulu, Prime Video, Disney+, The Roku
Channel, Fandango at Home, YouTube, Movies Anywhere, Shudder. Freevee no longer exists: Amazon folded it into
Prime Video. The Roku Channel, Fandango at Home and YouTube have charts and the "is it on the service" check only; their
session readers were removed in 1.10.1.

For each kind, the methods are tried in the order shown, and the first one that returns titles wins:

| List kind | Fields | Tried in order | Notes |
|---|---|---|---|
| **New arrivals** | **Days** (default 30) | public | JustWatch's new-titles data. If JustWatch refuses, TMDb titles **released** in that window that the service carries (the log says so) |
| **Leaving soon** | **Days** | public | JustWatch only; not every service has it |
| **Top rated on the service** | **Minimum votes** (default 500) | public | TMDb, best score first |
| **Filtered slice** | **Genres** (comma separated, TMDb names such as `science fiction`; TV uses `sci-fi & fantasy`), **From year**, **To year**, **Minimum rating** (0-10), **Minimum votes**, **Sort** (`popular`, `rating`, `newest`) | public | TMDb |
| **Top 10** | none | public | Netflix: Netflix's own weekly Top 10. Others: JustWatch popularity (labelled), then FlixPatrol |
| **Trending** | none | public | JustWatch trending |
| **My List / watchlist** | none | session, then Younify | Session reader: Netflix, HBO Max, Paramount+; first versions (1.8.0) for Prime Video (the full watchlist page, `primevideo.com/region/na/mystuff/watchlist`; `eu` or `fe` by Sessions → Region), Disney+, Hulu, Peacock, Apple TV (the "Continue Watching on Apple TV" row: titles you added and ones you've started), Tubi, Pluto TV, Shudder. Otherwise your Trakt watchlist |
| **Continue watching / history** | none | session, then Younify | Netflix viewing activity; otherwise your Trakt history (covers every connected service) |
| **My purchased library** | none | session | Movies Anywhere |

- **Catalog kinds** (new arrivals, leaving soon, top rated, filtered) default to *Missing titles: ignore*, so
  they only build collections of titles you own.
- **One read per page per run:** a service's Movies and TV lists (and any other list from the same page) share one
  read during a run; the run log says "page read once this run; the titles were reused for this list". Test, Plan
  of one list, Debug and Sessions → Test always read the page fresh.
- **Mixed pages** (My List, history): each title goes to the Movies or the TV list of its type. Preview reports the
  rest as "skipped in this Movies/TV list".
  - **Netflix** and **HBO Max** say themselves whether each title is a movie or a show, and that is used when the
    page provides it. HBO Max is read from the My List tab only, never the "Recommended For You" rail under it.
    Sessions → Debug shows "Movie/show labels: N titles labelled".
  - **Otherwise** the title is searched as both. An exact title match beats a partial one, as in *The Croods*
    (film) vs *The Croods: Family Tree* (series). When both match exactly, the one with more than twice the TMDb
    votes wins.
  - **Is it on the service?** A title read from a service's own page (My List, history) is on that service. When
    the match above isn't streaming there (TMDb "where to watch", your region), plex-listsync looks at every TMDb
    title of exactly that name, film or series and any year, and takes the one that is on the service: *The
    Office* (US, not the UK original), a remake rather than the original, the film rather than a series of the same
    name. The run log lists each correction ("matched to the version that is on the service"). Answers are cached
    for a day.
  - Titles read from a service's own list (My List, library, its charts) always count as on that service in Full
    lists and curated mode, even when TMDb's "where to watch" misses them.
  - **Netflix release years** for movies are read from the page data when it has them and help pick the right
    film (Debug: "Movie release years from the page"). Series years aren't used: services often show the latest
    season's year.
  - A Plex List that held the wrong version gets the right one; the wrong one is taken off without going to
    "- Removed" (logged as "wrong match: not moved to Removed"). A wrong match is one whose service title the
    service still lists (now matched to another TMDb title), or that you fixed or left out by hand (Full lists → Fix).
    Wrong matches an earlier run moved to "- Removed" are taken out of it.
  - A title that exists as both a film and a series under the same name can still land on the wrong side when the
    service gives no label and TMDb doesn't know where it streams.

**Title matching.** Every title is matched on TMDb. If there's no exact match, the app tries again:
- without the year
- with "&" written as "and"
- without an edition tag such as "(Director's Cut)"
- without a studio or author prefix such as "Marvel Studios'"
- with each half of a "Title: Subtitle"

It also checks TMDb's alternative titles (US vs UK names), and ignores a leading "The".

---

## 7. How a run works

A run starts from the schedule, from **Run now**, or from `sudo plex-listsync --sync`. Only one runs at a time.

1. **Check Plex.** If Plex isn't configured, the run says so once, reads the lists only, and skips steps 3-5.
2. **Resolve the lists.** Every list plex-listsync reads itself is fetched and matched to TMDb IDs.
3. **Write Kometa's files** and **run Kometa** once. The run log always says why Kometa was skipped, if it was.
4. **Seerr requests** for missing titles: for lists set to request, at most the per-run cap.
5. **Watchlist adds** for lists that have them: at most the per-run cap.
6. **Plex Lists** for lists that have them ([5.8](#58-plex-lists)): adds, moves to and from "- Removed", order.

**What can change in Plex:**
- Collections plex-listsync defines. Each carries the label `plex-listsync`, and `sync` mode adds and removes
  titles in those collections only.
- Playlists you turn on.
- Kometa built-in collections you tick.
- Watchlist adds, Seerr requests and Radarr/Sonarr adds, only for lists where you've switched them on.
- Plex Lists it created on your Plex account (and their "- Removed" companions), never other Lists.

**What it doesn't touch:**
- Your media files, or the metadata, posters and overlays of your titles.
- Library-wide operations, and Plex maintenance (empty trash, clean bundles, optimize): all off in the generated
  config.
- Collections it didn't create.

Deleting a collection never deletes the movies or shows in it. To see exactly what Kometa will do, press **Write
Kometa files now**, then **View generated files**.

---

## 8. Installer reference: menu, CLI, settings

### 8.1 Menu (`sudo plex-listsync`)

```
 1) Full install / reconfigure      2) Settings (login, password, containers, dashboard)
 3) Apply   4) Rebuild (no cache)   5) Start   6) Stop   7) Restart
 8) Status  9) Logs (app, Kometa, installer runs, browser, diagnostics, change journal)
 N) Sync now (foreground)   P) Plan (dry run)   L) Sync Plex Lists   D) docker-dashboard entry
 B) Backup  R) Restore  U) Uninstall  K) Disk use & cleanup
 T) Toggle dry-run  S) Self-test  0) Quit
```

When a disk the app uses (data folder, install folder, Docker's folder) has **10% or less free**, a red
**LOW DISK SPACE** banner shows under the menu header and at the top of the web UI, with what to do.

| Item | What it does |
|---|---|
| **1 Full install / reconfigure** | The wizard: network, login, paths, containers, browser, dashboard. Then installs or updates |
| **2 Settings** | 1) Container/host keys (submenu: network, paths, containers, account/vault, docker-dashboard, edit one key, save + apply). 2) Web UI login on/off. 3) Web UI password |
| **3 Apply** | Re-renders the compose file, builds what's missing, starts. Use it after updating the installer |
| **4 Rebuild** | Rebuilds the images without cache and re-pulls the base and Kometa images, then starts |
| **5 / 6 / 7** | Start / stop / restart all containers |
| **8 Status** | Settings, container health, URL, list count, Kometa runner state, browser, docker-dashboard entry |
| **9 Logs** | 1) app log, 2) follow app log, 3) last Kometa run, 4) Kometa runner log, 5) installer run logs, 6) browser log, 7) diagnostics report to a file, 8) change journal |
| **N Sync now** | One full run in the foreground |
| **P Plan** | Plan (dry run) in the foreground, list by list. Changes nothing |
| **L Sync Plex Lists** | Only the Plex Lists, from the titles saved by the last read (no Kometa, watchlists, Seerr, Radarr/Sonarr; the services aren't read) |
| **D docker-dashboard** | Writes or refreshes the custom-app entry |
| **B Backup** | 1) this host only (tar.gz) or 2) portable (passphrase-encrypted `.plsbak`) |
| **R Restore** | Restores a backup, after the confirmation keyword |
| **U Uninstall** | Removes containers and images, after the confirmation keyword `UNINSTALL`. Data is kept unless you choose to purge it |
| **K Disk use & cleanup** | Free space, the data folder's biggest parts, plex-listsync images (old ones show as `<none>`), Docker's totals. Then cleanup, safest first, each asking first: 1) old plex-listsync images, 2) Docker build cache over 7 days, 3) unused Docker images, 4) stopped containers. 2-4 affect every Docker project on the host |
| **T Toggle dry-run** | Shows what would be done without doing it |
| **S Self-test** | The installer's own checks (no root needed) |

### 8.2 CLI

| Command | What it does |
|---|---|
| `--install [--yes]` | Wizard (or defaults with `--yes`), vault, Docker, account, build, pull Kometa, start |
| `--apply` / `--rebuild` | Re-render and start / rebuild without cache first |
| `--start` `--stop` `--restart` | Lifecycle (all containers) |
| `--status` / `--logs [N]` | Status / last N app log lines |
| `--sync` | One full run in the foreground (exit code 1 if anything failed) |
| `--kometa-log [N]` | Last N lines of the last Kometa run |
| `--plan` | Plan (dry run), list by list. Changes nothing |
| `--disk` | Disk use report (as menu K, without cleanup) |
| `--cleanup` | Disk use, then the cleanup choices (each asks first) |
| `--prune-images` | Removes old plex-listsync images left by earlier updates: every image this app built except the current version's and any a container still uses (other projects' images are never touched). Every build does this by itself |
| `--sync-plex-lists [--reread]` | Only the Plex Lists, from the titles saved by the last read (`--reread`: read the streaming services first). No Kometa, watchlists, Seerr or Radarr/Sonarr. Menu **L** |
| `--journal` | What recent runs changed (Undo is in the web UI) |
| `--diag [FILE]` | Diagnostics report with host and container facts added, keys and tokens removed. Default file: `/var/log/plex-listsync/diagnostics-<time>.txt` (root only) |
| `--dashboard` | Write / refresh the docker-dashboard entry |
| `--show-config` / `--set KEY VALUE` | View / change a setting (then `--apply`) |
| `--password` | Set the web UI password (prompt, or one line on stdin), then `--restart` |
| `--backup [--portable]` / `--restore FILE` | Back up / restore |
| `--rekey` | Re-encrypt the vault with the configured backend |
| `--uninstall` | Remove plex-listsync (keyword `UNINSTALL`) |
| `--self-test` / `--app-self-test` | Installer tests / app tests inside the built image |
| `--build-standalone OUT` | Regenerate the self-contained installer from a checkout |
| `--dry-run`, `--yes`, `--source DIR`, `--confirm KEYWORD` | Options |

### 8.3 Settings (`--show-config`, `--set KEY VALUE`, then `--apply`)

| Key | Default | Meaning |
|---|---|---|
| `INSTALL_DIR` | `/opt/plex-listsync` | Build context and compose file location |
| `DATA_DIR` | `/opt/plex-listsync/data` | `app/` (lists, connections, history, sessions), `kometa/` (Kometa config, cache, logs), `browser/` (disk profile only). Service account only |
| `BACKUP_DIR` | `/var/backups/plex-listsync` | Where `--backup` writes |
| `BACKUP_KEEP` | `10` | Backups to keep (oldest pruned) |
| `BACKUP_SCHEDULE` | `03:17` | Daily automatic backup at HH:MM (host time), or `off`. Written to `/etc/cron.d/plex-listsync-backup` on `--apply`; uses `BACKUP_FORMAT` (portable needs `BACKUP_PASSPHRASE_FILE`) and `BACKUP_KEEP`. Needs cron on the host |
| `BIND_ADDRESS` | `0.0.0.0` | Address the web UI is published on. `127.0.0.1` behind a reverse proxy |
| `HOST_PORT` | `8087` | Web UI port (HTTP) |
| `CONTAINER_NAME` | `plex-listsync` | App container name. Kometa and the browser get `-kometa` / `-browser` added |
| `IMAGE_NAME` | `plex-listsync` | Local image name (tag = app version). The browser image is `<name>-browser` |
| `BASE_IMAGE` | `python:3.13-slim-bookworm` | App base image (pin by tag or `@sha256:` digest) |
| `BUILD_NETWORK` | `default` | `host` helps behind a local proxy |
| `KOMETA_IMAGE` | `kometateam/kometa:v2.5.5` | Kometa image (pin by tag or digest). 2.5.4 on 32-bit ARM |
| `KOMETA_FOLLOW_DEFAULT` | `yes` | An install still on an earlier default pin (2.5.4) moves to this installer's pin. `no` keeps yours; a pin you chose that was never a default is never moved |
| `KOMETA_MEM_LIMIT` | `2g` | Kometa memory limit (empty = none) |
| `BROWSER_ENABLED` | `yes` | Run the browser container for streaming sign-ins |
| `BROWSER_PROFILE` | `memory` | `memory`: nothing on disk, sessions put back from the app's encrypted copy. `disk`: profile kept in `DATA_DIR/browser` (unencrypted, like any browser profile; not backed up) |
| `BROWSER_BASE_IMAGE` | `debian:bookworm-slim` | Browser image base |
| `BROWSER_MEM_LIMIT` | `1536m` | Browser memory limit |
| `TIMEZONE` | host's | Container timezone; the schedule's fixed times use it |
| `AUTH_USER` | `admin` (wizard) | Web UI login user. Empty = no login (not recommended) |
| `SERVICE_USER` / `SERVICE_UID` / `SERVICE_GID` | `plexlistsync` / auto / auto | Service account the containers run as |
| `RESTART_POLICY` | `unless-stopped` | `unless-stopped`, `always`, `on-failure`, `no` |
| `MEM_LIMIT` | `384m` | App memory limit |
| `LOG_MAX_SIZE` / `LOG_MAX_FILE` | `10m` / `3` | Docker log rotation |
| `SECRETS_BACKEND` | `auto` | Vault: `systemd-creds` or `openssl` |
| `BACKUP_FORMAT` | `host` | `portable` makes `--backup` passphrase-encrypted by default |
| `BACKUP_PASSPHRASE_FILE` | empty | Root-only file with the portable passphrase, for unattended backups |
| `DASHBOARD_LINK` | `auto` | `auto`, `yes`, `no`: docker-dashboard entry |
| `DASHBOARD_SUBDOMAIN` | `lists` | Name under your domain in docker-dashboard |

---

## 9. Security

- **Containers:** all three run as the service account, with all capabilities dropped and `no-new-privileges`.
  The app's and the browser's root filesystems are read-only. Kometa can write only its config volume, and its
  runner script is mounted read-only.
- **Encryption at rest:** API keys, tokens, PINs and saved sessions are encrypted with the vault's app key. They
  are never sent back to the browser.
- **Kometa's config:** `config.yml` holds placeholders such as `<<LS_PLEX_TOKEN>>`, not secrets. Kometa gets the
  values as `KOMETA_*` environment variables, from a 0600 file that exists only until Kometa starts.
- **Browser container:** it publishes no ports. Only the app reaches noVNC, VNC and Chromium DevTools, and it
  proxies the noVNC page behind the web UI login. Chromium runs with `--no-sandbox` because the container has no
  capabilities for Chromium's own sandbox; the container is the sandbox. Anyone with the web UI login can use your
  signed-in streaming accounts in that browser, so keep the login on.
- **Network recorder:** off until you press Start. It records only the hosts you enter, removes secrets before
  keeping anything, keeps the capture in memory only (gone when stopped and restarted, or when the app restarts),
  and hands it out only through Download capture, behind the web UI login. Read a capture before you share it.
- **Your streaming passwords** are never typed, stored or asked for. You sign in yourself, and PIN-locked profiles
  are never unlocked.
- Reading your own account pages in an automated way may go against a service's terms of use. It's your account
  and your call. plex-listsync reads one page per list per run.

## 10. Files and backups

| Path | Contents |
|---|---|
| `/etc/plex-listsync/plex-listsync.conf` | Installer settings (0600) |
| `/etc/plex-listsync/secrets.enc` | Encrypted vault (web UI password, app key) |
| `/opt/plex-listsync/src/` | Build context (Dockerfile, app/, kometa/, browser/) |
| `/opt/plex-listsync/docker-compose.yml` | Generated; don't edit |
| `<DATA_DIR>/app/settings.json` | Lists, profiles, connections (secrets encrypted) |
| `<DATA_DIR>/app/sessions.json` | Saved streaming sessions (encrypted) and their last results |
| `<DATA_DIR>/app/state.json`, `cache/` | Run history, watchlist/Seerr memory, last good items per list |
| `<DATA_DIR>/app/journal.json`, `plan.json` | Change journal (last 30 runs with changes) and the last Plan |
| `<DATA_DIR>/app/watchlist-backups/<profile>/` | Watchlist backups (the last 20 per person), included in `--backup` |
| `<DATA_DIR>/kometa/config.yml`, `plex-listsync/` | Kometa's files, rewritten every run |
| `<DATA_DIR>/kometa/.plex-listsync/` | Runner state, heartbeat, last Kometa run log |
| `<DATA_DIR>/browser/` | Browser profile, only with `BROWSER_PROFILE=disk` (never backed up) |
| `/var/log/plex-listsync/installer-*.log` | Installer run logs (20 kept) |
| `/etc/cron.d/plex-listsync-backup`, `/var/log/plex-listsync-backup.log` | Daily backup (`BACKUP_SCHEDULE`) and its log |
| `<DATA_DIR>/app/backup-status.json` | Result of the last daily backup, shown under Alerts |
| `<DATA_DIR>/app/notify-log.json` | When each alert was last sent (repeats are held for a day) |

**Backups:** `sudo plex-listsync --backup --portable` writes a passphrase-encrypted `.plsbak` that restores on any
host with `--restore FILE`. It includes the app key and the saved sessions. Without the app key, the stored API
keys can't be decrypted, so keep the passphrase somewhere other than the backup.

**Daily backups:** on by default at 03:17 (`BACKUP_SCHEDULE`). For portable daily backups, put the passphrase in a
root-only file and point to it: `sudo plex-listsync --set BACKUP_FORMAT portable`, `--set BACKUP_PASSPHRASE_FILE
/root/.pls-pass`, then `--apply`. Turn them off with `--set BACKUP_SCHEDULE off` and `--apply`. A failed backup
shows under Kometa & schedule → Alerts and sends an alert.

## 11. Known limits and risks

- **Trakt** has been restricting third-party API use, and Kometa 2.5 dropped Trakt because of it. plex-listsync
  uses your own Trakt API app. If Trakt blocks it, Trakt lists fail on their own and keep their last items.
- **JustWatch** (unofficial API) and **FlixPatrol** (page scrape) can break without warning.
- **The 1.8.0 readers are first versions.** They were built from each service's help pages and the form of its
  title links, not from your signed-in pages. For each service you use: sign in once in Sessions → Browser, Save
  session, then **Debug** and check the titles against the service. Debug lists what every reading method found,
  so a wrong or missing title is easy to see; send the report to have the reader tuned (or put a fix in Sessions →
  Advanced). Where a list sits behind a tab or menu ("Purchases & Rentals", "Save List", "Watchlist"), the reader
  clicks it; if it can't find it, the read stops with that message instead of reading the wrong page.
- **Streaming-session readers** depend on each service's web pages. When a service changes its site, use
  **Debug** and the adapter overrides.
- **Netflix Top 10 and session titles** are matched by name. Check new lists with **Preview**.
- **Watchlist adds** only reach the owner and Plex Home users (a Plex limitation).
- **Removing a list** doesn't delete its collection. Delete it in Plex: every one carries the label
  `plex-listsync`.
- **Plex watchlist RSS** may return only the latest 25 items. For your own watchlist, use the **Server owner's
  Plex watchlist** source.
- **Streaming accounts are only read, never changed.** Reading My List through your signed-in session is itself
  automated access, which Netflix's Terms of Use (section 1.8) don't allow; Netflix may restrict an account that
  breaks them. Keep session reads infrequent.
- **Plex Lists** use Plex's undocumented Lists service (the calls watch.plex.tv makes). Plex can change it; a
  failing call stops that list's step with the error in the run log, and the rest of the run carries on. Lists
  live on plex.tv, so they need the server to reach the internet. Plex shows a list 15 titles at a time; plex-listsync
  follows the pages to read it whole and put it in order. If Plex stops giving the next page, the Plex Lists tab
  says "not checked: Plex showed N of M titles" and Diagnostics shows a sample of the second page.
- **Seerr for Kometa-only lists** depends on Kometa's report file. When Kometa lists no missing items there, the
  step is skipped quietly.

## 12. Troubleshooting

| Symptom | What to do |
|---|---|
| Saving fails: "The disk is full" (HTTP 507), or a red LOW DISK SPACE banner | `sudo plex-listsync --cleanup` (menu K). Before 1.10.0 every update left the old images behind (about 1 GB each); those go first. A build stops if Docker's disk has less than 3 GB free |
| "Plex is not configured" | Connections → Plex: URL and token, **Save**, **Test** |
| Plex test: "Connection reset by peer" | The URL is `http://` but Plex's Secure connections is **Required**: use `https://` (the default). See [4.1](#41-plex-url-and-token) |
| Plex test: "certificate verify failed" | Turn off **Check Plex's certificate** (Connections → Plex) |
| Plex test: "Connection refused" / "Nothing answered as Plex" | Wrong IP or port, Plex not running, or a firewall between this host and Plex |
| Kometa: "container not running" | `sudo plex-listsync --status`; menu 9 → 4 (Kometa runner log). "kometa.py not found" means the image layout changed: pin another `KOMETA_IMAGE` |
| "Collection Error: collection_order: custom can only be used with a single builder per collection" | Fixed in 1.2.9: update. Each list is now one Kometa `text` builder |
| Kometa run exit code ≠ 0 | `sudo plex-listsync --kometa-log 200`. Library names must match Plex exactly (Connections → Test lists them) |
| "Kometa: not started: TMDb refused the v3 API Key Kometa would use" | Before starting Kometa, plex-listsync checks the key with TMDb. Paste the 32-character **API Key** (not the Read Access Token) in Connections → TMDb and Save |
| "Kometa: stopped by an error: TMDb Error: Invalid API key" | Kometa needs TMDb's v3 API Key. Press Test on TMDb: it says whether Kometa's key works ([4.2](#42-tmdb-api-read-access-token)). Kometa exits with code 0 even then; plex-listsync reads its error summary and marks the run failed |
| A list fails | Open it and press **Preview**: the error and every match show there |
| "Test" says the list has no collection | Test runs Kometa for the list's collection only. Use **Plan** to check a watchlist- or Seerr-only list |
| Titles "not found on TMDb" | Preview shows the reason and the closest TMDb result. Send me that line if a title should have matched |
| Streaming list: "sign in again" | Sessions → **Open browser**, sign in, **Save session** (from 1.8.13 a good Test or run saves the session by itself, local storage included) |
| Streaming list: "Who's watching?" | Sessions → that service's **Profile** box → your profile name → **Save** |
| Streaming list finds no titles | Sessions → **Debug** for that service and kind → **Copy**, and adjust the adapter overrides |
| Watchlist add fails for a person | They must be a Plex Home user. Set their PIN if they have one |
| Browser not reachable | `sudo plex-listsync --status`; menu 9 → 6 (browser log) |
| Forgot the web UI password | `sudo plex-listsync --password`, then `--restart` |
| A 400-title list is too much for the watchlist | **Full lists** tab: load the list, filter "Available to me now", tick what you want next, **Add to watchlist**. Take the rest off in **Watchlists**; they stay in Full lists |
| Too many titles on a watchlist | **Watchlists** tab: filter (for example "Added by: Netflix My List - TV"), **Select all shown**, **Remove selected** |
| A run changed something you didn't want | **Plan & changes → Undo...** on that run |
| A streaming list has fewer titles than the service shows | The run log says why reading stopped, for example "read 450 titles over 78 pages; stopped because the row wrapped around". A line starting "stopped: page limit / time limit" means the list was cut short: send me the Debug output |
| A movie went to a TV list (or the reverse) | See *Mixed pages* in [6.1](#61-streaming-service-lists). Send me the title and the service |
| **Copy** does nothing | Fixed in 1.2.4 for the dialogs. If the copy still fails, the text is selected for you: press Ctrl+C |
| Anything else | Dashboard → **Diagnostics report** (or `sudo plex-listsync --diag`), and send it to me |

## License

MIT. See [LICENSE](LICENSE).
