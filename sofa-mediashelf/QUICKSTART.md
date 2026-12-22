# Sofa + MediaShelf quick start

**Author:** netgeek1 & Claude (Anthropic)

1. Get a free TMDB token: <https://www.themoviedb.org/settings/api>, **API Read Access Token** (the long one, starts with `ey`).
2. Run the installer and choose **1**:

   ```bash
   chmod +x sofa-mediashelf-installer.sh
   sudo ./sofa-mediashelf-installer.sh
   ```

3. Answer the questions. Enter accepts the suggestion. Paste the TMDB token when asked.
4. Note the MediaShelf password shown on screen.
5. Open **Sofa** and create your account at once: the first account is the admin.
6. Open **MediaShelf**, sign in, then pick your country and streaming services.

Later:

| To | Run |
|---|---|
| Open the menu | `sudo sofa-mediashelf` |
| See addresses and state | `sudo sofa-mediashelf --status` |
| See or change addresses | `sudo sofa-mediashelf`, then **A** |
| Update both, with automatic rollback | `sudo sofa-mediashelf --update` |
| Back up | `sudo sofa-mediashelf --backup` |
| Back up every night | `sudo sofa-mediashelf --set BACKUP_SCHEDULE 03:07`, then `--apply` |
| Use your wildcard certificate | Menu 2 > 3, mode `files` |
| Remove one app, keep its data | `sudo sofa-mediashelf --set SOFA_ENABLED no`, then `--apply` |

"Registration failed" or "Login failed" in Sofa? Open menu **A** (Addresses): it shows which addresses work and which one Sofa refused, and lets you accept it.
