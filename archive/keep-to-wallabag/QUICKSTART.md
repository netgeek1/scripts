# keep-to-wallabag Quickstart

**Author:** netgeek1 & Claude (Anthropic) | **Version:** 1.0.1

On Windows use `py keep-to-wallabag.py`; on Linux `python3 keep-to-wallabag.py`.

1. **Create an API client** in wallabag: Developer > Create a new client. Copy the client ID and secret.

2. **Write the config** and fill in URL, client ID, secret and username (leave the password blank to be prompted):
   ```
   py keep-to-wallabag.py init-config
   ```

3. **Scan the export** (no changes made). Point it at the Takeout zip file(s) or the extracted folder:
   ```
   py keep-to-wallabag.py scan takeout-20261220T000000Z-001.zip
   ```
   Check the counts and `keep-to-wallabag-data\links.csv`.

4. **Test with 20 links**, then look at them in wallabag:
   ```
   py keep-to-wallabag.py import takeout-*.zip --limit 20
   ```

5. **Import the rest** (resumes; already-imported links are skipped):
   ```
   py keep-to-wallabag.py import takeout-*.zip
   ```

6. **Fix the failures.** Turn on "Retrieve content from the browser" in Wallabagger's settings, open `keep-to-wallabag-data\fixup.html`, and re-save each page with the extension (Wayback link for dead pages).

7. **Clear the failure tags:**
   ```
   py keep-to-wallabag.py check --failed-only
   ```
   Repeat steps 6 and 7 until nothing useful is left.

   Upgraded from 1.0.0? Run step 7 once first: pages flagged only for a 403 that actually saved fine are cleared.

Notes without links are in `keep-to-wallabag-data\text-notes\` as Markdown.
