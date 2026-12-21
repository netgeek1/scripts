# keep-to-wallabag Quickstart

**Author:** netgeek1 & Claude (Anthropic) | **Version:** 1.0.0

1. **Install** on any Docker host (Ubuntu/Debian):
   ```bash
   chmod +x keep-to-wallabag-installer.sh
   sudo ./keep-to-wallabag-installer.sh --install
   ```
   Note the web UI address (port 8093) and the login it shows.

2. **Create an API client** in wallabag: **Developer > Create a new client**. Copy the client ID and secret.

3. **Open the web UI > Settings:** wallabag URL, client ID, client secret, username, password. **Save**, then **Test connection**.

4. **Dashboard:** drop your Google Takeout zip(s) on **Add links**. It reports how many notes and links it found.

5. **Start import.** wallabag's server tries each page first, then the built-in browser retries the failures. Watch the tiles and the Activity log, or the **Browser** tab.

6. **Needs you:** for each page, press **Work on it**, sign in or finish the check in the Browser view, then press **Save this page**.
   Signed in to a site? On the Dashboard, press **Send "Needs you" back to the browser pass**, then **Browser pass**.

7. **Download your notes without links** (Dashboard: *Notes without links (Markdown zip)*) and the problem list if you want it (*Problem links (CSV)*).

Later: `sudo keep-to-wallabag` opens the installer menu (status, logs, backup, disk cleanup, uninstall).
