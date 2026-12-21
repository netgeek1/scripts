# plex-listsync quick start

From nothing to your first synced list in about 15 minutes. README.md has step-by-step instructions for every key and token, and describes every option.

## 1. Install (on any Debian/Ubuntu Docker host)

```sh
sudo ./plex-listsync-installer.sh --install --yes
```

Note the **web UI password** it prints. It is also in `/etc/plex-listsync/initial-web-password`; delete that file
once you've saved the password. Open `http://<host>:8087/` and log in as `admin`.

If docker-dashboard runs on this host, also run `sudo docker-dashboard --apply` to get `https://lists.<domain>`.

## 2. Gather what you need

| What | Where to get it | Needed for |
|---|---|---|
| Plex URL + token | The Plex server's IP, e.g. `192.168.0.10` (`https://` and port 32400 are added; leave *Check Plex's certificate* off). Token: open any item in Plex Web → ⋯ → *Get Info* → *View XML*, and copy `X-Plex-Token` from the address bar (README 4.1 has a second way) | Everything |
| TMDb API key | themoviedb.org → avatar → Settings → API → copy the *API Read Access Token* (the v3 API key works too; README 4.2) | Everything |
| Trakt app | trakt.tv/oauth/applications → *New application*, redirect URI `urn:ietf:wg:oauth:2.0:oob` → client ID + secret | Trakt lists, Younify data |
| Overseerr / Jellyseerr | Settings → General → API key | "request missing titles" |
| Radarr / Sonarr | Settings → General → API key; also note a root folder and a quality profile name | "send missing to Radarr/Sonarr" |
| MDBList key | mdblist.com → Preferences → API | MDBList lists only |

## 3. Connections tab

Fill in what you have and press **Save**. Then press **Test** next to each one. The Plex test lists your
libraries: put the exact movie and TV library names in *Movie library* / *TV library*.

## 4. Profiles tab (people)

- **Server owner** exists already. To use your Trakt data, press **Authorize Trakt**, open the link, and enter the
  code. To feed Trakt from your streaming services, connect **Younify** inside the Trakt app.
- For each family member on **Plex Home**, pick them from your Plex users next to **Add profile** and press it
  (their Plex and Home user are filled in). Add their PIN if their Home user has one, optionally their Trakt
  account and Seerr user ID. **Save**.

## 5. Sessions tab (streaming accounts)

1. Press **Open browser**. A Chromium window opens in a new tab.
2. Go to netflix.com (or HBO Max, Paramount+, moviesanywhere.com) and **sign in yourself**.
3. Back in Sessions, press **Save session**. If Netflix (or another service) shows "Who's watching?", type your
   profile name in that service's **Profile** box and press **Save** at the top. Then press **Test**. Test should report a number of titles.
4. If Test finds nothing, press **Debug** and look at the screenshot and the raw titles. Then adjust that
   service's adapter under *Advanced: adapter overrides* (see README 5.4).

Optional: press **Show service IDs** to check that each service resolves for your region.

## 6. Lists tab: a few good starters

| Name | Source | Outputs |
|---|---|---|
| Netflix Top 10 | Netflix official Top 10, region `US` | Collection, Show on Home; missing → Seerr |
| Trending on Trakt | Trakt chart `trending`, max 30 | Collection |
| My Trakt watchlist | Trakt watchlist, profile *Server owner* | Watchlist push → Server owner; missing → Radarr |
| IMDb Top 250 | IMDb chart `top_movies` | Collection |
| Prime Video popular | JustWatch, service `amp`, country `US` | Collection |
| Max: new this month | Streaming service → HBO Max → New arrivals, 30 days | Collection (catalog: owned only) |
| Paramount+ top rated | Streaming service → Paramount+ → Top rated, min votes 1000, max 50 | Collection |
| Sci-fi on Netflix since 2020 | Streaming service → Netflix → Filtered: `science fiction`, from 2020, rating 7 | Collection |
| My Netflix list | Streaming service → Netflix → My List | Collection; watchlist push → Server owner; missing → Seerr |
| Movies Anywhere library | Streaming service → Movies Anywhere → My purchased library | Collection |

Press **Preview** in the list dialog before saving. It shows the matched titles and which ones you already own.
Then press **OK** and **Save**. In *Kometa & schedule* you can tick built-in collections such as `oscars` or
`emmy`.

## 7. Plan, test, then run

1. **Dashboard → Plan (dry run).** Then open **Plan & changes**: it shows, list by list, every collection,
   playlist, Radarr/Sonarr add, Seerr request and watchlist add a run would make. Nothing is changed.
2. **Lists → Test** on one list. Kometa builds only that list's collection. Check it in Plex.
3. Not right? **Plan & changes → Undo...** on that run puts it back (type `UNDO` to confirm). Media files are
   never deleted.
4. **Dashboard → Run now.** The live log shows each step. The first Kometa run takes longest, because it builds its
   cache. Afterwards the schedule takes over (every 6 hours by default; change it under *Kometa & schedule*).
   Every run's changes are recorded and can be undone.

Want the whole list on your Plex account too? In the list's Outputs tick **Plex List** (on both its Movies and TV lists, Max items `0`), **Plan**, then **Run now**. You get a private Plex List in the service's order, plus "&lt;name&gt; - Removed" for titles that leave the source or that you watch in Plex. The **Plex Lists** tab shows why and when each one moved. Its **To remove on the service** section lists titles you watched in Plex (or marked in Full lists) that are still on Netflix My List, with links; remove them on Netflix yourself (plex-listsync never changes your Netflix account).

Big list (say 400+ titles)? Keep it in **Full lists** and send only what you want next to the watchlist with **Add to watchlist**. To keep it that way automatically, set the list's **Watchlist mode** to **curated** (picks + the newest few available titles), on both its Movies and TV lists, and run **Plan** first. Watchlist too full? **Watchlists** tab: filter, **Select all shown**, **Add titles...** (search or paste many, check, add), **Remove selected** (backed up first, undoable), or **Move to Plex List...** to park titles on a Plex List for later and move them back when you want them. Want your own hand-picked list? Add a list with the source **Hand-picked titles**, **New set...**, then search and **Add** titles in **Edit titles...**; **Make the TV list** gives you the TV half from the same set.

Wrong title matched (a 1958 film for a 2013 series)? **Full lists**, load the list, press **Fix** on the row, search, **Use this**. The **Matching** button lists your fixes and the titles that matched nothing.

Red **LOW DISK SPACE** banner (10% or less free)? Run `sudo plex-listsync --cleanup` (menu **K**) on the Docker host.

Something wrong? **Dashboard → Diagnostics report** (keys and tokens removed), and send it to me.

From the shell:

```sh
sudo plex-listsync --plan            # what a run would change; changes nothing
sudo plex-listsync --sync-plex-lists # only the Plex Lists, from the saved titles (--reread to read the services)
sudo plex-listsync --sync            # one full run in the foreground
sudo plex-listsync --journal         # what recent runs changed
sudo plex-listsync --kometa-log 200  # what Kometa did
sudo plex-listsync --diag            # diagnostics report to /var/log/plex-listsync/
sudo plex-listsync --status
```

## 8. Back it up

```sh
sudo plex-listsync --backup --portable   # passphrase-encrypted .plsbak, restores on any host
```

The backup includes the app key and the saved streaming sessions (encrypted). It never includes the browser
profile. Without the app key, the API keys stored in the app can't be decrypted. Keep the
passphrase somewhere other than the backup.

A host-format backup also runs every day at 03:17 (`BACKUP_SCHEDULE`; the last 10 are kept). To get a message when
something goes wrong while you're not watching (a failed run, a streaming sign-in that stopped working, a failed
backup) and a daily summary, go to **Kometa & schedule → Alerts** and set any of: an Apprise URL (for example
`ntfys://ntfy.sh/your-topic`), your syslog server, or mail (SMTP, with or without a login). Press **Send a test
message**, then Save.# plex-listsync quick start

From nothing to your first synced list in about 15 minutes. README.md has step-by-step instructions for every key and token, and describes every option.

## 1. Install (on any Debian/Ubuntu Docker host)

```sh
sudo ./plex-listsync-installer.sh --install --yes
```

Note the **web UI password** it prints. It is also in `/etc/plex-listsync/initial-web-password`; delete that file
once you've saved the password. Open `http://<host>:8087/` and log in as `admin`.

If docker-dashboard runs on this host, also run `sudo docker-dashboard --apply` to get `https://lists.<domain>`.

## 2. Gather what you need

| What | Where to get it | Needed for |
|---|---|---|
| Plex URL + token | The Plex server's IP, e.g. `192.168.0.10` (`https://` and port 32400 are added; leave *Check Plex's certificate* off). Token: open any item in Plex Web → ⋯ → *Get Info* → *View XML*, and copy `X-Plex-Token` from the address bar (README 4.1 has a second way) | Everything |
| TMDb API key | themoviedb.org → avatar → Settings → API → copy the *API Read Access Token* (the v3 API key works too; README 4.2) | Everything |
| Trakt app | trakt.tv/oauth/applications → *New application*, redirect URI `urn:ietf:wg:oauth:2.0:oob` → client ID + secret | Trakt lists, Younify data |
| Overseerr / Jellyseerr | Settings → General → API key | "request missing titles" |
| Radarr / Sonarr | Settings → General → API key; also note a root folder and a quality profile name | "send missing to Radarr/Sonarr" |
| MDBList key | mdblist.com → Preferences → API | MDBList lists only |

## 3. Connections tab

Fill in what you have and press **Save**. Then press **Test** next to each one. The Plex test lists your
libraries: put the exact movie and TV library names in *Movie library* / *TV library*.

## 4. Profiles tab (people)

- **Server owner** exists already. To use your Trakt data, press **Authorize Trakt**, open the link, and enter the
  code. To feed Trakt from your streaming services, connect **Younify** inside the Trakt app.
- For each family member on **Plex Home**, pick them from your Plex users next to **Add profile** and press it
  (their Plex and Home user are filled in). Add their PIN if their Home user has one, optionally their Trakt
  account and Seerr user ID. **Save**.

## 5. Sessions tab (streaming accounts)

1. Press **Open browser**. A Chromium window opens in a new tab.
2. Go to netflix.com (or HBO Max, Paramount+, moviesanywhere.com) and **sign in yourself**.
3. Back in Sessions, press **Save session**. If Netflix (or another service) shows "Who's watching?", type your
   profile name in that service's **Profile** box and press **Save** at the top. Then press **Test**. Test should report a number of titles.
4. If Test finds nothing, press **Debug** and look at the screenshot and the raw titles. Then adjust that
   service's adapter under *Advanced: adapter overrides* (see README 5.4).

Optional: press **Show service IDs** to check that each service resolves for your region.

## 6. Lists tab: a few good starters

| Name | Source | Outputs |
|---|---|---|
| Netflix Top 10 | Netflix official Top 10, region `US` | Collection, Show on Home; missing → Seerr |
| Trending on Trakt | Trakt chart `trending`, max 30 | Collection |
| My Trakt watchlist | Trakt watchlist, profile *Server owner* | Watchlist push → Server owner; missing → Radarr |
| IMDb Top 250 | IMDb chart `top_movies` | Collection |
| Prime Video popular | JustWatch, service `amp`, country `US` | Collection |
| Max: new this month | Streaming service → HBO Max → New arrivals, 30 days | Collection (catalog: owned only) |
| Paramount+ top rated | Streaming service → Paramount+ → Top rated, min votes 1000, max 50 | Collection |
| Sci-fi on Netflix since 2020 | Streaming service → Netflix → Filtered: `science fiction`, from 2020, rating 7 | Collection |
| My Netflix list | Streaming service → Netflix → My List | Collection; watchlist push → Server owner; missing → Seerr |
| Movies Anywhere library | Streaming service → Movies Anywhere → My purchased library | Collection |

Press **Preview** in the list dialog before saving. It shows the matched titles and which ones you already own.
Then press **OK** and **Save**. In *Kometa & schedule* you can tick built-in collections such as `oscars` or
`emmy`.

## 7. Plan, test, then run

1. **Dashboard → Plan (dry run).** Then open **Plan & changes**: it shows, list by list, every collection,
   playlist, Radarr/Sonarr add, Seerr request and watchlist add a run would make. Nothing is changed.
2. **Lists → Test** on one list. Kometa builds only that list's collection. Check it in Plex.
3. Not right? **Plan & changes → Undo...** on that run puts it back (type `UNDO` to confirm). Media files are
   never deleted.
4. **Dashboard → Run now.** The live log shows each step. The first Kometa run takes longest, because it builds its
   cache. Afterwards the schedule takes over (every 6 hours by default; change it under *Kometa & schedule*).
   Every run's changes are recorded and can be undone.

Want the whole list on your Plex account too? In the list's Outputs tick **Plex List** (on both its Movies and TV lists, Max items `0`), **Plan**, then **Run now**. You get a private Plex List in the service's order, plus "&lt;name&gt; - Removed" for titles that leave the source or that you watch in Plex. The **Plex Lists** tab shows why and when each one moved. Its **To remove on the service** section lists titles you watched in Plex (or marked in Full lists) that are still on Netflix My List, with links; remove them on Netflix yourself (plex-listsync never changes your Netflix account).

Big list (say 400+ titles)? Keep it in **Full lists** and send only what you want next to the watchlist with **Add to watchlist**. To keep it that way automatically, set the list's **Watchlist mode** to **curated** (picks + the newest few available titles), on both its Movies and TV lists, and run **Plan** first. Watchlist too full? **Watchlists** tab: filter, **Select all shown**, **Add titles...** (search or paste many, check, add), **Remove selected** (backed up first, undoable), or **Move to Plex List...** to park titles on a Plex List for later and move them back when you want them. Want your own hand-picked list? Add a list with the source **Hand-picked titles**, **New set...**, then search and **Add** titles in **Edit titles...**; **Make the TV list** gives you the TV half from the same set.

Wrong title matched (a 1958 film for a 2013 series)? **Full lists**, load the list, press **Fix** on the row, search, **Use this**. The **Matching** button lists your fixes and the titles that matched nothing.

Red **LOW DISK SPACE** banner (10% or less free)? Run `sudo plex-listsync --cleanup` (menu **K**) on the Docker host.

Something wrong? **Dashboard → Diagnostics report** (keys and tokens removed), and send it to me.

From the shell:

```sh
sudo plex-listsync --plan            # what a run would change; changes nothing
sudo plex-listsync --sync-plex-lists # only the Plex Lists, from the saved titles (--reread to read the services)
sudo plex-listsync --sync            # one full run in the foreground
sudo plex-listsync --journal         # what recent runs changed
sudo plex-listsync --kometa-log 200  # what Kometa did
sudo plex-listsync --diag            # diagnostics report to /var/log/plex-listsync/
sudo plex-listsync --status
```

## 8. Back it up

```sh
sudo plex-listsync --backup --portable   # passphrase-encrypted .plsbak, restores on any host
```

The backup includes the app key and the saved streaming sessions (encrypted). It never includes the browser
profile. Without the app key, the API keys stored in the app can't be decrypted. Keep the
passphrase somewhere other than the backup.

A host-format backup also runs every day at 03:17 (`BACKUP_SCHEDULE`; the last 10 are kept). To get a message when
something goes wrong while you're not watching (a failed run, a streaming sign-in that stopped working, a failed
backup) and a daily summary, go to **Kometa & schedule → Alerts** and set any of: an Apprise URL (for example
`ntfys://ntfy.sh/your-topic`), your syslog server, or mail (SMTP, with or without a login). Press **Send a test
message**, then Save.
