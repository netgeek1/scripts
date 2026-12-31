# immich-migrate.sh: Quickstart

Author: netgeek1 & Claude (Anthropic) · v1.1.0

```bash
sudo bash immich-migrate.sh          # opens the menu; the numbers below are menu items
```

## Once

1. **1**: install prerequisites.
2. **25**: selftest (optional, about 5 minutes). It runs a throwaway Immich and
   should end with `0 failed`.
3. **2**: storage mode `local+backup`.
4. **3**: cloud backend: OneDrive (crypt optional; save both passwords).
5. **4**: deploy Immich **v3.4.3**.
   - If it reports a *database version mismatch* and your Immich has no photos
     yet, type `EMPTY`. The old database folder is renamed, not deleted.
6. In the Immich web UI, create the admin account, then **Account settings →
   API Keys → New** with all permissions.
7. **6**: paste the API key.

## Migration (order matters)

8. **8**: add your folders:
   - `2` adds a Windows share, e.g. `//PC-NAME/Pictures`, plus Windows user and
     password. It mounts read-only.
   - Choose folder names as tags (`4`) and/or albums (`5`).
9. **9**: upload your own folders:
   - Read the dry-run summary, especially "Skipped because the same bytes appear
     under another name".
   - Confirm. Album repair and tag check run on their own.
10. Start the Google Takeout at takeout.google.com:
    - Google Photos only
    - "Add to OneDrive"
    - .zip, 50 GB
11. **10**: Takeout source (defaults to the OneDrive remote).
12. **11**: fetch, then **12**: verify.
13. **13**: import:
    - Read the dry run. The "LARGER" list shows files that Google's bigger copy
      will replace; your tags and albums are re-applied afterwards.
    - Confirm.
14. **14**: report (read-only) and open the CSV:
    - `FILL` rows are empty fields that can be filled
    - `KEEP` rows are never touched
15. **15**: fill. Check the preview, then confirm. **16** undoes it.

## Afterwards

16. **20**: run a backup now, then install the nightly timer.
17. Check the counts in Immich (Administration → Server Stats) against the
    immich-go summaries (menu **22**).
18. **24**: disk cleanup. Delete the Takeout zips only after checking. Also
    delete them from OneDrive (`Apps/Google Download Your Data`).
19. Keep Google Photos until the counts match and a cloud backup has finished.

Stay on v3.4.3 until immich-go releases Immich v4 support. Test a new release
with `sudo bash immich-migrate.sh selftest v4.x.y` before changing the pin (menu **7**).
