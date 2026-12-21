# keepnotes Quickstart

**Author:** netgeek1 & Claude (Anthropic) | **Version:** 1.0.0

1. **Install** on any Docker host (Ubuntu/Debian):
   ```bash
   chmod +x keepnotes-installer.sh
   sudo ./keepnotes-installer.sh --install
   ```
   Note the address (port 8095) and the admin password it shows.

2. **Sign in** as `admin`. Change the password in Settings > Password (or `sudo keepnotes --password`).

3. **Bring your Keep notes:** export Keep from takeout.google.com (select only Keep). Then in keepnotes go to Settings > **Import from Google Keep** and upload the zip.

4. **Add people** (optional): Admin > Users > Add user. Share a note with the person icon on the note.

5. **Reminders:** Settings > Reminder notifications. Tick the channels you want (push, ntfy, Gotify, email), fill them in, and press *Send test*.
   Push needs HTTPS: put keepnotes behind docker-dashboard or another reverse proxy, then run `sudo keepnotes --set COOKIE_SECURE yes && sudo keepnotes --apply`.
   Email needs the SMTP server, set under Admin.

6. **Saved pages:** links in notes get a preview card and a saved readable copy automatically.
   Pages that need a sign-in or show a CAPTCHA appear under **Saved pages** (admins). Press *Work on it*, deal with the page in the Browser view, then press *Save this page*.

7. **Install the app** on your phone or desktop: open keepnotes in the browser and choose *Install app* (or *Add to Home Screen*).

Later: `sudo keepnotes` opens the installer menu (status, logs, backup, disk cleanup, uninstall).
