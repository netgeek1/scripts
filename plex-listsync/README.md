# plex-listsync

Builds **Plex collections, playlists and watchlists from list websites**, and sends titles you don't own to
**Radarr/Sonarr** or **Overseerr/Jellyseerr**. It pairs **Kometa** for collections, playlists and \*arr adds with a
small **gap-filler app**. The app handles the sources Kometa lacks, pushes titles to Plex watchlists, and sends
Seerr requests. It also keeps per-person profiles, runs the schedule and provides the web UI.

It also builds lists from **streaming services**: catalog slices, Top 10s, and your own My List, history and
purchased library. For the account lists, you sign in yourself in a built-in browser.

It runs as three hardened Docker containers (app, Kometa, browser), installed and managed by one self-contained,
menu-driven installer (`plex-listsync-installer.sh`). The installer is built on the same pattern as `docker-base-install.sh`,
switch-dashboard and gmail-filter-editor.

Author: netgeek1 & Claude (Anthropic)

```
 list sites ──► plex-listsync app ──► Kometa files (config.yml, collections, playlists) ──► Kometa ──► Plex
 (Trakt, TMDb,   │  resolves lists to TMDb IDs            runner in the kometa container   │  collections
  Netflix Top10, │                                                                           │  playlists
  JustWatch,     ├──► Plex watchlists (owner + Plex Home users)                              └► Radarr / Sonarr
  Plex RSS, ...) └──► Overseerr / Jellyseerr requests for titles not in the library
```

## Why Kometa plus a gap-filler

Kometa already builds collections and playlists from IMDb, TMDb, Letterboxd, MDBList and Plex. It shares playlists
with users, sends missing titles to Radarr/Sonarr, and ships award and streaming collections. plex-listsync doesn't
redo any of that. It adds what Kometa lacks:

| Gap in Kometa | What plex-listsync adds |
|---|---|
| No streaming Top 10s (its FlixPatrol support was dropped) | Netflix's official Top 10 data, JustWatch popular/trending per service, FlixPatrol (experimental) |
| **No Trakt at all since Kometa 2.5.0** | Trakt lists, charts, watchlists and recommendations, resolved by plex-listsync and handed to Kometa as TMDb IDs |
| Reads the Plex watchlist, never writes it | Adds list titles to the owner's and Plex Home users' watchlists |
| No Overseerr/Jellyseerr requests | Requests missing titles in Seerr (per list, as a chosen user) |
| YAML only, runs on its own timer | Web UI, per-person profiles, one schedule for everything, run history |

**Younify** feeds Trakt, not Plex. Trakt imports your watch history, watchlists and ratings from Netflix, Prime
Video, Hulu, Apple TV+ and more through Younify. Connect Younify inside the Trakt app, authorize the same Trakt
account on a profile here, and add a **Trakt watchlist** list. That list then follows what you add on those
services.

## Sources

| Source | Handled by | Watchlist push / Seerr | Notes |
|---|---|---|---|
| Plex watchlist RSS feed | plex-listsync | yes | Plex Pass: turn the RSS feed on in your Plex account's watchlist settings (it is off by default) and paste its `https://rss.plex.tv/...` URL. Any such feed works, a friend's too |
| Trakt list, chart, watchlist, recommendations | plex-listsync | yes | Needs your own Trakt API app (free). Private lists and recommendations need the profile authorized |
| TMDb chart (popular, trending, top rated, ...) / TMDb list | plex-listsync | yes | |
| Netflix Top 10 | plex-listsync | yes | Netflix's own weekly TSV, global or per country. Titles matched to TMDb by name |
| JustWatch popular / trending per service | plex-listsync | yes | **Unofficial** API; may change without notice |
| FlixPatrol Top 10 | plex-listsync | yes | **Experimental** page scrape; the site blocks automated access at times |
| Fixed IDs (TMDb, IMDb, TVDb) | plex-listsync | yes | |
| IMDb chart / list / search, IMDb awards | Kometa | Seerr via Kometa's report only | Oscars, Golden Globes, Emmys, BAFTA, Cannes, Sundance, SAG, or any `ev…` ID |
| Letterboxd list, MDBList list | Kometa | Seerr via Kometa's report only | MDBList needs its API key; Rotten Tomatoes and Metacritic lists are usually found on MDBList |
| Server owner's Plex watchlist | Kometa | — | |
| Custom Kometa builder YAML | Kometa | Seerr via Kometa's report only | Anything Kometa supports (`imdb_search`, `tmdb_discover`, ...) |
| Kometa built-in collections | Kometa | — | Ticked per library: `oscars`, `golden`, `bafta`, `cannes`, `emmy`, `streaming`, `imdb`, `tmdb`, ... |

Each source is isolated. If one fails (site down, layout changed), that list keeps its **last good items** and the
run carries on with the rest. The failure shows in the Lists tab and in the run history.

## Streaming services

The **Streaming service** source covers Netflix, HBO Max, Paramount+, Tubi, Apple TV+, Peacock, Pluto TV, Hulu,
Prime Video, Disney+, The Roku Channel, Fandango at Home, YouTube, Movies Anywhere and Shudder. Freevee is gone:
Amazon folded it into Prime Video. Each list picks a service and one of these kinds. The methods are tried in the
order shown, and the first one that returns titles wins:

| List kind | Tried in order | Notes |
|---|---|---|
| New arrivals (last N days) | public | JustWatch's new-titles data. If JustWatch refuses, TMDb titles **released** in that window that the service carries (release date, not date added; the run log says so) |
| Leaving soon (next N days) | public | JustWatch only; not every service has this data |
| Top rated on the service | public | TMDb, highest score with a minimum vote count |
| Filtered slice | public | TMDb: genres, year range, minimum rating, minimum votes, sort |
| Top 10 | public | Netflix's own weekly Top 10; for other services, JustWatch popularity (labelled as such), then FlixPatrol |
| Trending | public | JustWatch trending per service |
| My List / watchlist | session, then Younify | Session: the service's own page, read in the built-in browser. Younify: your Trakt watchlist |
| Continue watching / history | session, then Younify | Younify: your Trakt history. It covers every connected service, not only this one |
| My purchased library | session | e.g. Movies Anywhere |

- **No full catalogs.** Every list is capped by its *Max items* setting.
- **My List and history pages mix movies and shows.** Make one Movies list and one TV list for the same page. Each
  title is checked as both on TMDb and goes to the list of its type; Preview shows what was skipped and why.
- **Catalog kinds** (new, leaving, top rated, filtered) only build collections of titles you own by default. You
  can still switch a list to Seerr or Radarr/Sonarr.
- **Service IDs** (TMDb provider ID, JustWatch code) are looked up per region and cached for a day. Sessions →
  *Show service IDs* lists them, with overrides for when one is wrong.
- **Younify** has no API of its own. Its data reaches plex-listsync through the server owner's Trakt account, so
  this step needs Trakt's streaming sync (VIP) and the owner profile authorized. Sessions → *Younify via Trakt*
  turns the step off.

### Sessions and the built-in browser

The **browser** container runs Chromium on a virtual screen. The app shows it to you at `/browser/` (Sessions →
**Open browser**), behind the same login.

1. Open the browser, go to the service and **sign in yourself**, 2FA included. plex-listsync never types,
   stores or asks for a streaming password.
2. In Sessions, press **Save session**. The service's cookies are copied into the app's encrypted store.
3. If the service asks "Who's watching?", type your profile name in that service's **Profile** box in Sessions
   and **Save**. The reader picks that profile; a PIN-locked profile is left for you to open.
4. **Test** reads the service page and shows how many titles it found. **Debug** shows the page's address, the
   raw and cleaned titles, and a screenshot. Use it when a service changes its site.

During a run, the app opens a tab on the service page, scrolls it (and presses "Show more" where needed), reads
the titles, closes the tab and matches the titles on TMDb. Each read also refreshes the saved session. If a
service sends the browser to a sign-in page, the list fails with "sign in again", and its last good items are kept.

- **Profile in memory** (`BROWSER_PROFILE=memory`, the default): nothing is written to disk. After a restart, the
  app puts the saved cookies back before each read. Services that keep sign-in data outside cookies may need you to
  sign in again after a restart. `BROWSER_PROFILE=disk` keeps the profile in `DATA_DIR/browser`. That folder holds
  live sessions unencrypted, like any desktop browser profile; it is 0700 for the service account and left out of
  backups.
- **cookies.txt**: instead of the browser, export cookies (Netscape format) from your own browser with an extension
  and upload them per service. They're stored encrypted and loaded into the built-in browser. Reading pages still
  needs the browser container.
- **Adapters** (page URL, "show more" button, CSS selectors, and optionally a `scope` and `scope_text` that limit
  reading to one section, such as Netflix's "My List" row on the My Netflix page) are built in for Netflix My List and viewing history,
  HBO Max My Stuff, Paramount+ My List and the Movies Anywhere library. **These are experimental:** service sites
  change. Fix one, or add another service, under Sessions → *Advanced: adapter overrides (JSON)* without a new
  release. *Show built-in adapters* shows the format.
- Reading your own account pages in an automated way may go against a service's terms of use. It's your account
  and your call. plex-listsync reads one page per list per run.

## Outputs, per list

- **Plex collection** of the titles you own, in list order, labelled `plex-listsync`. Optionally shown on your
  Home and on friends' Home.
- **Playlist**, shared with chosen profiles or with all server users (Kometa `sync_to_users`).
- **Plex watchlist** adds for chosen profiles: the server owner and **Plex Home** users. Plex only lets an account
  write its own watchlist, and the owner's token can switch only into Home users; shared friends can't be written
  to. By default only titles not already in the library are added. plex-listsync **never removes** watchlist
  items. It remembers what it added, so a title you remove isn't added back. Clear that memory under
  *Kometa & schedule*.
- **Missing titles**: ignore them, send them to **Radarr/Sonarr** (Kometa's `radarr_add_missing` /
  `sonarr_add_missing`), or **request** them in **Overseerr/Jellyseerr**, optionally as a profile's Seerr user.
  Requests skip anything Seerr already has pending or available, and they are capped per run.

## Profiles

A profile is a person. Each one has a Plex user (for shared playlists), a Plex Home user and PIN (for watchlist
adds), a Trakt account (authorized with Trakt's device code, or just a public username), and a Seerr user ID. The
server owner profile always exists.

## Install

```sh
sudo ./plex-listsync-installer.sh              # interactive menu; choose 1) Full install
# or unattended (port 8087, login 'admin' with a generated password):
sudo ./plex-listsync-installer.sh --install --yes
```

The installer:

1. Checks the OS (Ubuntu/Debian, amd64/arm64) and installs missing prerequisites. If Docker is missing, it
   installs Docker CE with the compose and buildx plugins from download.docker.com.
2. Creates the **`plexlistsync`** system account (nologin, no home, not in the docker group). Both containers run
   as this account.
3. Generates an **app encryption key** and the web UI password and keeps both in an **encrypted vault**
   (`systemd-creds`, TPM-bound where available, or OpenSSL with a root-only key). Both are injected at start and
   never written to the compose file. The app encrypts every API key, token and PIN you enter with that key.
4. Copies the embedded source to `/opt/plex-listsync/src`, builds the app image, and pulls the pinned Kometa image
   (`kometateam/kometa:v2.5.4`). It then starts both containers and waits for the health check.
5. If **docker-dashboard** is on the host, writes a custom-app entry (see below).
6. Installs itself as **`/usr/local/sbin/plex-listsync`**, so afterwards you run `sudo plex-listsync`.

Then open `http://<host>:8087/` and follow [QUICKSTART.md](QUICKSTART.md).

### docker-dashboard

When docker-dashboard is installed (`DASHBOARD_LINK=auto`), the installer writes
`/opt/stacks/custom/plex-listsync/app.conf` with `MANAGED='no'`. docker-dashboard then adds the name
(`https://lists.<domain>`), a card, the DNS entry, the wildcard certificate and health checks. It never starts,
stops or rebuilds plex-listsync, because this installer keeps doing that. Run `sudo docker-dashboard --apply`
afterwards. If you edit the entry with docker-dashboard's own menu, this installer leaves it alone from then on.
`DASHBOARD_LINK=no` turns this off, and `DASHBOARD_SUBDOMAIN` changes the name.

To reach it only through the proxy, set `sudo plex-listsync --set BIND_ADDRESS 127.0.0.1` and then
`sudo plex-listsync --apply`. Keep the login on even behind the proxy: the app can act with your Plex token.

## How a run works

A run starts from the schedule (every N hours and/or at fixed times), from **Run now** or from `sudo plex-listsync
--sync`. It does these steps in order:

1. **Resolve** every list plex-listsync handles itself, and give each title a TMDb ID (by IMDb/TVDb ID, or by
   title + year search). Titles TMDb doesn't know are dropped and listed as a warning.
2. **Write Kometa's files** into the shared volume: `config.yml`, `plex-listsync/movie-collections.yml`,
   `show-collections.yml` and `playlists.yml`. Lists plex-listsync resolves become `tmdb_movie` / `tmdb_show`
   builders, and the others pass through as Kometa builders. In `env` mode (the default), secrets appear in
   `config.yml` only as `!env_var` references.
3. **Run Kometa.** The app writes a request file. The runner in the kometa container sources the secrets file
   (deleted as soon as it's read) and runs `kometa.py --run --read-only-config` once. It reports back through
   `runner.state`, a heartbeat and `last-run.log`. Kometa's own scheduler isn't used.
4. **Seerr requests** for missing titles. For lists plex-listsync resolves, it compares the list against the Plex
   library's TMDb/IMDb/TVDb GUIDs. For Kometa lists it reads Kometa's report (best effort).
5. **Watchlist adds** through Plex Discover. Matching uses the TMDb GUID, or failing that title + year.

One run at a time. A run started while another is going is refused.

## Menu

```
 Setup      1) Full install / reconfigure      2) Settings (login, password, containers, dashboard)
 Operate    3) Apply   4) Rebuild (no cache)   5) Start   6) Stop   7) Restart
            8) Status  9) Logs (app, last Kometa run, runner, browser)
            N) Sync now (foreground)           D) docker-dashboard entry
 Maint.     B) Backup  R) Restore  U) Uninstall  T) Toggle dry-run  S) Self-test  0) Quit
```

## CLI

| Command | What it does |
|---|---|
| `--install [--yes]` | Wizard (or defaults), vault, Docker, account, build, pull Kometa, start |
| `--apply` / `--rebuild` | Re-render and start. `--rebuild` also rebuilds without cache and re-pulls the base and Kometa images |
| `--start` `--stop` `--restart` `--status` `--logs [N]` | Lifecycle (all containers) |
| `--sync` | One full run in the foreground (exit code 1 if anything failed) |
| `--kometa-log [N]` | Output of the last Kometa run |
| `--dashboard` | Write / refresh the docker-dashboard entry |
| `--show-config` / `--set KEY VALUE` | View / change a container or host setting (then `--apply`) |
| `--password` | Set the web UI password (prompt, or one line on stdin), then `--restart` |
| `--backup [--portable]` / `--restore FILE` | Host-bound tar.gz, or passphrase-encrypted `.plsbak` that restores on any host |
| `--rekey` | Re-encrypt the vault with the configured backend |
| `--uninstall` | Remove containers and app image (data kept unless you purge it; keyword `UNINSTALL`) |
| `--self-test` / `--app-self-test` | Installer tests (no root) / app tests inside the built image |
| `--build-standalone OUT` | Regenerate the self-contained installer from a checkout |
| `--dry-run`, `--yes`, `--source DIR`, `--confirm KEYWORD` | Options |

## Settings

`sudo plex-listsync --show-config` lists every key with its help text. The main ones:

| Key | Default | Meaning |
|---|---|---|
| `BIND_ADDRESS` / `HOST_PORT` | `0.0.0.0` / `8087` | Where the web UI is published |
| `AUTH_USER` | `admin` (wizard) | Basic-auth user; empty turns the login off |
| `DATA_DIR` | `/opt/plex-listsync/data` | `app/` (settings, history) and `kometa/` (Kometa config, cache, logs) |
| `KOMETA_IMAGE` | `kometateam/kometa:v2.5.4` | Pin by tag or `@sha256:` digest. Change it, then `--apply` |
| `KOMETA_MEM_LIMIT` / `MEM_LIMIT` | `2g` / `384m` | Memory caps for Kometa / the app |
| `TIMEZONE` | host's | The schedule's fixed times use it |
| `BASE_IMAGE` | `python:3.13-slim-bookworm` | App base image |
| `SECRETS_BACKEND` | `auto` | `systemd-creds` (TPM) or `openssl` |
| `BACKUP_FORMAT` | `host` | `portable` makes `--backup` passphrase-encrypted by default |
| `DASHBOARD_LINK` / `DASHBOARD_SUBDOMAIN` | `auto` / `lists` | docker-dashboard entry |
| `BROWSER_ENABLED` | `yes` | The Chromium container for streaming sign-ins |
| `BROWSER_PROFILE` | `memory` | `memory` (tmpfs; sessions restored from the app's encrypted copy) or `disk` |
| `BROWSER_BASE_IMAGE` / `BROWSER_MEM_LIMIT` | `debian:bookworm-slim` / `1536m` | Browser image base and memory cap |

App settings (connections, lists, profiles, schedule, limits) are edited in the web UI. **Export lists** /
**Import lists** move list definitions between installs, without secrets.

## Security

- Both containers run as the service account, with all capabilities dropped and `no-new-privileges`. The app's
  root filesystem is read-only. The Kometa container can write only its config volume, and its runner script is
  mounted read-only.
- API keys, tokens and PINs are encrypted at rest (Fernet, keyed by the vault's app key). They are never sent back
  to the browser; masked fields keep the stored value.
- `config.yml` holds `!env_var` references, not secrets (`secrets_mode: env`). The runner gets the values in a
  0600 file that exists only until Kometa starts. Use `inline` only if Kometa ever stops supporting `!env_var`.
- The installer passes nothing secret on a command line. Generated files are 0600.
- **Browser container:** it publishes no ports. noVNC, VNC and Chromium DevTools are reachable only by the app on
  the compose network. The app proxies the noVNC page and its websocket behind the web UI login. The container runs
  non-root, with a read-only root and all capabilities dropped. Chromium runs with `--no-sandbox` because the
  container has no capabilities for Chromium's own sandbox, so the container is the sandbox. Saved sessions are
  encrypted with the app key. Anyone with the web UI login can use your signed-in streaming accounts in that
  browser: keep the login on.

## Files

| Path | Contents |
|---|---|
| `/etc/plex-listsync/plex-listsync.conf` | Container/host settings (0600) |
| `/etc/plex-listsync/secrets.enc` | Encrypted vault (web UI password, app key) |
| `/opt/plex-listsync/src/` | Build context (Dockerfile, app/, kometa/kometa-runner.sh, browser/) |
| `/opt/plex-listsync/docker-compose.yml` | Generated; don't edit |
| `<DATA_DIR>/app/settings.json` | Lists, profiles, connections (secrets encrypted) |
| `<DATA_DIR>/app/state.json`, `cache/` | Run history, watchlist/Seerr memory, last good items per list |
| `<DATA_DIR>/kometa/config.yml`, `plex-listsync/` | Kometa files, rewritten every run |
| `<DATA_DIR>/kometa/.plex-listsync/` | Runner state, heartbeat, last Kometa run log |
| `<DATA_DIR>/app/sessions.json` | Saved streaming sessions (cookies encrypted) and their last results |
| `<DATA_DIR>/browser/` | Browser profile, only with `BROWSER_PROFILE=disk` (not backed up) |
| `/var/log/plex-listsync/installer-*.log` | Installer run logs (20 kept) |

## Known limits and risks

- **Trakt.** Trakt has been restricting third-party API use, and Kometa 2.5.0 dropped Trakt because of it. This app
  uses your own personal Trakt API app with paginated requests. If Trakt blocks that too, the Trakt lists fail on
  their own and keep their last items, and the other sources carry on. Plex RSS, TMDb and the Top 10 sources don't
  depend on Trakt.
- **JustWatch** (unofficial API) and **FlixPatrol** (page scrape) can break without warning. Netflix's Top 10 TSV
  is published by Netflix and is the most dependable Top 10 source. Netflix titles are matched by name, so a rare
  title can match the wrong film. Use **Preview** to check.
- **Watchlist adds** only reach the owner and Plex Home users (a Plex limitation).
- **Removing a list** doesn't delete its Kometa collection. Delete it in Plex: they all carry the `plex-listsync`
  label.
- **Session adapters** are experimental and were written without access to the real service pages. Expect to
  adjust selectors with **Debug** the first time.
- **Leaving soon** and JustWatch's **new arrivals** depend on JustWatch's unofficial API. New arrivals fall back
  to TMDb release dates; leaving soon has no fallback.
- **Seerr for Kometa-only lists** depends on Kometa's report file. It works when Kometa lists missing items there,
  and is skipped quietly when it doesn't.

## Troubleshooting

- *Kometa: container not running* → `sudo plex-listsync --status`, then `--logs` and menu 9 → 4 (runner log).
  "kometa.py not found" means the image layout changed: pin another `KOMETA_IMAGE`.
- *Kometa run rc ≠ 0* → `sudo plex-listsync --kometa-log 200`. Library names must match Plex exactly
  (Connections → Test lists them), and libraries must use the Plex Movie / Plex TV Series agents.
- *A list fails* → open it, press **Preview**: the error and the matched titles show there.
- *Watchlist add failed for a user* → it must be a Plex Home user. Set the PIN if the user has one.
- *A streaming list fails with "sign in again"* → Sessions → Open browser, sign in, **Save session**.
- *Session read finds no titles* → Sessions → **Debug** for that service and list. Check the screenshot and the raw
  titles, then fix the selectors in the adapter overrides.
- *Browser not reachable* → `sudo plex-listsync --status`, then menu 9 → 6 (browser container log).

## License

MIT. See [LICENSE](LICENSE).
