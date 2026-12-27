# plex-date-fixer quick start

1. **Install** on any Debian or Ubuntu Docker host that can reach Plex:

   ```sh
   sudo ./plex-date-fixer-installer.sh --install
   ```

   Enter Plex's IP address. Then enter the code it shows at https://plex.tv/link, signed in as the server owner. Paste a
   free TMDB key (themoviedb.org > Settings > API). Note the web password it prints, and check that it says
   **Connected to Plex**. If not, run `sudo plex-date-fixer --plex`.

2. **Open** `http://<docker-host>:8097/` and log in as `admin`.

3. **Libraries**: switch on the libraries you rebuilt. Leave *Rebuild finished* empty while files are still going in. **Save**.

4. **Dates > Preview changes**. Compare *Recently Added now* and *after*, and look through *Show changes*. Tick any
   titles that should keep their date and press **Leave alone**; the **Left alone** tab lists them.

5. **Apply**. To go back: **History > Undo**.

6. **When the rebuild is done**: preview and apply once more, then press **Finished now** for each library and **Save**.
   New titles keep their real added date from then on.

7. **Optional**: switch on *watched* or *replaced* under Libraries, and the schedule under Options so they are applied.

**Only want watched titles moved?** On **Dates**, use **Watched titles only**: choose movies, TV or both, preview, apply.

**Updating?** Run the new script, then choose **3) Apply**. Settings, history and undo are kept.

Red **Low disk space** banner? Run `sudo plex-date-fixer --cleanup`.
