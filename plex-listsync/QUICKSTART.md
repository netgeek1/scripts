# plex-listsync quick start

From nothing to your first synced list in about 15 minutes. README.md has the details.

## 1. Install (on docker-05 or any Debian/Ubuntu Docker host)

```sh
sudo ./plex-listsync-installer.sh --install --yes
```

Note the **web UI password** it prints. It is also in `/etc/plex-listsync/initial-web-password`; delete that file
once you've saved the password. Open `http://<host>:8087/` and log in as `admin`.

If docker-dashboard runs on this host, also run `sudo docker-dashboard --apply` to get `https://lists.<domain>`.

## 2. Gather what you need

| What | Where to get it | Needed for |
|---|---|---|
| Plex URL + token | Plex URL as Kometa should reach it, e.g. `http://192.168.0.10:32400`. Token: open any item in Plex Web → ⋯ → *Get Info* → *View XML*, and copy `X-Plex-Token` from the address bar | Everything |
| TMDb API key | themoviedb.org → Settings → API (the v3 key or the v4 read token both work) | Everything |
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
- For each family member on **Plex Home**, choose **Add profile**. Set their Plex user (shared playlists), their
  Home user name and PIN (watchlist adds), optionally their Trakt account, and their Seerr user ID. **Save**.

## 5. Sessions tab (streaming accounts)

1. Press **Open browser**. A Chromium window opens in a new tab.
2. Go to netflix.com (or HBO Max, Paramount+, moviesanywhere.com) and **sign in yourself**.
3. Back in Sessions, press **Save session**. If Netflix (or another service) shows "Who's watching?", type your
   profile name in that service's **Profile** box and press **Save** at the top. Then press **Test**. Test should report a number of titles.
4. If Test finds nothing, press **Debug** and look at the screenshot and the raw titles. Then adjust that
   service's adapter under *Advanced: adapter overrides* (see README → Sessions).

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

## 7. Run it

**Dashboard → Run now.** The live log shows each step. The first Kometa run takes longest, because it builds its
cache. Afterwards the schedule takes over (every 6 hours by default; change it under *Kometa & schedule*).

From the shell:

```sh
sudo plex-listsync --sync            # one full run in the foreground
sudo plex-listsync --kometa-log 200  # what Kometa did
sudo plex-listsync --status
```

## 8. Back it up

```sh
sudo plex-listsync --backup --portable   # passphrase-encrypted .plsbak, restores on any host
```

The backup includes the app key and the saved streaming sessions (encrypted). It never includes the browser
profile. Without the app key, the API keys stored in the app can't be decrypted. Keep the
passphrase somewhere other than the backup.# plex-listsync quick start

From nothing to your first synced list in about 15 minutes. README.md has the details.

## 1. Install (on docker-05 or any Debian/Ubuntu Docker host)

```sh
sudo ./plex-listsync-installer.sh --install --yes
```

Note the **web UI password** it prints. It is also in `/etc/plex-listsync/initial-web-password`; delete that file
once you've saved the password. Open `http://<host>:8087/` and log in as `admin`.

If docker-dashboard runs on this host, also run `sudo docker-dashboard --apply` to get `https://lists.<domain>`.

## 2. Gather what you need

| What | Where to get it | Needed for |
|---|---|---|
| Plex URL + token | Plex URL as Kometa should reach it, e.g. `http://192.168.0.10:32400`. Token: open any item in Plex Web → ⋯ → *Get Info* → *View XML*, and copy `X-Plex-Token` from the address bar | Everything |
| TMDb API key | themoviedb.org → Settings → API (the v3 key or the v4 read token both work) | Everything |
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
- For each family member on **Plex Home**, choose **Add profile**. Set their Plex user (shared playlists), their
  Home user name and PIN (watchlist adds), optionally their Trakt account, and their Seerr user ID. **Save**.

## 5. Sessions tab (streaming accounts)

1. Press **Open browser**. A Chromium window opens in a new tab.
2. Go to netflix.com (or HBO Max, Paramount+, moviesanywhere.com) and **sign in yourself**.
3. Back in Sessions, press **Save session**, then **Test**. Test should report a number of titles.
4. If Test finds nothing, press **Debug** and look at the screenshot and the raw titles. Then adjust that
   service's adapter under *Advanced: adapter overrides* (see README → Sessions).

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

## 7. Run it

**Dashboard → Run now.** The live log shows each step. The first Kometa run takes longest, because it builds its
cache. Afterwards the schedule takes over (every 6 hours by default; change it under *Kometa & schedule*).

From the shell:

```sh
sudo plex-listsync --sync            # one full run in the foreground
sudo plex-listsync --kometa-log 200  # what Kometa did
sudo plex-listsync --status
```

## 8. Back it up

```sh
sudo plex-listsync --backup --portable   # passphrase-encrypted .plsbak, restores on any host
```

The backup includes the app key and the saved streaming sessions (encrypted). It never includes the browser
profile. Without the app key, the API keys stored in the app can't be decrypted. Keep the
passphrase somewhere other than the backup.
