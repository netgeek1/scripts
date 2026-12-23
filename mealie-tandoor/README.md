# Mealie + Tandoor installer

**Author:** netgeek1 & Claude (Anthropic)
**Version:** 1.8.0
**License:** MIT (this script)

One self-contained menu script that installs and manages two self-hosted recipe managers on any Docker host (Ubuntu or Debian, amd64 or arm64). Install either one or both. It includes a page that imports recipes from websites, Instagram and plain text, keeps Mealie and Tandoor in step, and exchanges recipes with Paprika Recipe Manager.

| App | Good at | Needs | Upstream license |
|---|---|---|---|
| [Mealie](https://github.com/mealie-recipes/mealie) | Simple, quick to learn, households | About 300 MB RAM, SQLite or PostgreSQL | AGPL-3.0 |
| [Tandoor](https://github.com/TandoorRecipes/recipes) | Many options: units, properties, automation, spaces | About 1 GB RAM, PostgreSQL (included) | AGPL-3.0 with Commons Clause |

Both handle recipes, meal plans and shopping lists. You can run both and keep them in step with [Sync](#sync-mealie-and-tandoor).

Neither app is bundled here. The script downloads the published images from their own projects.

See [QUICKSTART.md](QUICKSTART.md) for the short version.

## Requirements

- Ubuntu or Debian, root or sudo. Docker is installed if it is missing.
- At least 4 GB free for Docker, and about 2 GB of RAM for both apps.

## Install

```bash
sudo ./mealie-tandoor-installer.sh                     # menu, then 1
sudo ./mealie-tandoor-installer.sh --install --yes     # unattended, all defaults
```

**Upgrading:** run the new script with `--apply`. It adds or updates the importer and leaves your apps and data as they are.

Default ports are 9925 (Mealie), 9926 (Tandoor) and 9927 (recipe importer). If one is taken, the wizard says by what and suggests the next free one. Afterwards the script is available as `sudo mealie-tandoor`.

## Accounts

Mealie starts with a public default login, and Tandoor makes the first visitor the admin. The script closes both straight after the first start: it creates the account `ADMIN_USER` (default `admin`) in each app with a generated password, shows the password once, and keeps it in `/etc/mealie-tandoor/initial-admin-password` (root only). Delete that file once you have stored the password.

- **New password, or locked out:** menu P, or `--password`. It sets the password of `ADMIN_USER` in both apps.
- **Do it yourself:** `ADMIN_SETUP=no`. The script then warns until each app is claimed.
- **Sign-up** is closed in both apps. Invite people from inside the app, or open it with `MEALIE_SIGNUP` or `TANDOOR_SIGNUP`.
- On first sign-in Tandoor shows its own short setup (space name, theme, units).

## Security

- The containers run as an unprivileged account without any extra privileges. All have a read-only filesystem except Tandoor, which writes its web server configuration at each start.
- The databases are on an internal network that only their own app can reach, and publish no port.
- Secrets are kept in an encrypted vault, not in the compose file or the logs. Like any container environment variable, they are visible to root and to members of the `docker` group through `docker inspect`.

## Addresses and HTTPS

Tandoor answers only at names it knows and shows "Bad Request (400)" at any other. The script registers this host's IP addresses and short name, `TANDOOR_URL`, and any names in `TANDOOR_HOSTS`. Run `--apply` after the host's IP changes. Mealie accepts any name; `MEALIE_URL` is used for links in invitations and mail.

**Menu A (Addresses)** shows every address that works and any name Tandoor refused, and lets you accept it.

| `TLS_MODE` | Use it when |
|---|---|
| `off` | Plain HTTP on the LAN, or your own reverse proxy provides HTTPS. Set the `https://` addresses as `MEALIE_URL` and `TANDOOR_URL` |
| `files` | You have a certificate, for example a wildcard. It is checked, copied, and picked up again every night after renewal |
| `internal` | You want HTTPS without a certificate. Browsers warn until you trust the authority file the script shows |

HTTPS comes from a small Caddy container, which is only started when it is used. If your own reverse proxy is on another host, put its address in `TRUSTED_PROXIES`.

**docker-dashboard:** when it is installed on the same host, the script writes an entry for each app and for the importer. Run `sudo docker-dashboard --apply` to activate them.

**Hosts without IPv6:** Tandoor's web server does not start there by itself. The script detects this and removes the one line that causes it.

## Databases

- **Tandoor** has its own PostgreSQL container, `tandoor-db`.
- **Mealie** uses SQLite, which its authors recommend for up to 20 users. `MEALIE_DB=postgres` gives it its own PostgreSQL. Use that if the data folder is on network storage.
- **Switching Mealie later** starts it with an empty database. Create a backup in Mealie first (Settings > Admin Settings > Backups) and restore it there afterwards. The script asks before it switches.
- **New PostgreSQL major version:** `sudo mealie-tandoor --db-upgrade postgres:18`. It converts the databases and goes back by itself if that fails. The old files are kept until you remove them with menu K.
- `-alpine` PostgreSQL images are refused, because they cannot create a database as an unprivileged account.

## Mail

One mail server serves both apps, for invitations and password resets: menu 2 > 5, or `SMTP_HOST`, `SMTP_PORT`, `SMTP_SECURITY`, `SMTP_FROM`, `SMTP_USER` and `--smtp-password`.

## Extra app options

Anything else the apps support through environment variables, such as single sign-on or LDAP, goes in `/etc/mealie-tandoor/mealie.env` or `tandoor.env` (menu 2 > 7, or `--extra APP`). These files are readable by root only and are included in backups. What the script sets itself wins over them.

- [Mealie options](https://docs.mealie.io/documentation/getting-started/installation/backend-config/)
- [Tandoor options](https://docs.tandoor.dev/system/configuration/)

## Importing recipes

The **recipe importer** is a small page at `http://<host>:9927`. It reads recipes from websites, Instagram and plain text, without AI:

1. Sign in with your Mealie or Tandoor account. If both accept the same login, both are connected; otherwise add the other one at the top of the page.
2. Paste a link, the text of a recipe, or both, and choose **Read recipe**.
3. Check the result. Correct anything beside the original text, and add a photo if there is none.
4. Choose Mealie, Tandoor or both, and save.

Which way for which source:

| Recipe | Do this |
|---|---|
| On a public website | Paste its link |
| On a site that refuses the importer, needs a sign-in, or is on your own network | Open it in your browser and use the **Send to importer** button |
| In an email, PDF, document or message | Copy the text and paste it |
| On Instagram | Paste the link; if that fails, the caption |

### Websites

Most recipe sites carry recipe data for search engines, and the importer reads that. Where it is missing or incomplete, it uses the site rules built into Mealie and Tandoor (you must be signed in there), and after that the text between the page's own "Ingredients" and "Method" headings. It tells you when it read plain text, so compare those with the original.

- The importer opens only public websites, never addresses inside your network.
- When a page holds several recipes, the longest one is read and you are told. For another one, select its text and use the button.

### The Send to importer button

For computers (Chrome, Edge, Firefox, Safari). It sends the page as your browser shows it, so it also works where you are signed in or a site blocks servers.

1. Open the importer, show the bookmarks bar (Ctrl+Shift+B in Chrome and Edge) and drag **Send to importer** onto it.
2. On any recipe page, click that bookmark. The importer opens in a new tab with the recipe, ready to check.

- If text on the page is selected, only that text is read.
- Some sites do not let the button hand the page over. A small box then offers **Copy page**; paste it into the importer.
- The button belongs to the address you dragged it from. After changing the importer's address, drag it again.

### Text

Paste a recipe from anywhere. It works best with a line saying Ingredients and one saying Method, Directions or Steps. Link and text together keep the link as the source.

### Instagram and lists of links

**Several links at once:** paste up to 100 links of any kind, one per line or with spaces between, choose where to save, and press **Start**. They come up one at a time, and nothing is saved until you have checked it:

- Each recipe opens beside its original text. Correct it if needed, then choose **Save recipe** or **Skip this one**, and the next one follows. **Stop** ends the list; **Continue** picks it up again.
- The importer leaves at least 3 seconds between two requests to Instagram.
- Recipes you already have from the same link are skipped, or replaced if you choose **Replace** before starting. If only one app has it, it is saved to the other.
- Links that fail are skipped and listed at the end, where you can try again or paste the caption.
- Keep the page open until it is finished. If it is interrupted, paste the same list again: saved ones are skipped.
- You can also paste a caption below any link in the list.

More about the importer:

- **In a terminal:** menu I, or `sudo mealie-tandoor --import LINK [LINK...]`. One link opens in your text editor before saving. With several, each recipe is printed and you choose save, edit, skip or stop. `--import - < links.txt` reads links or a caption from a file, and `--to mealie` saves to one app only. `--yes` saves complete recipes without review; without a terminal it is required, and recipes that need fixing are then listed as not saved.
- **When the link does not work:** Instagram sometimes answers only signed-in visitors. The importer then tries again through Mealie, if you are signed in there. If that fails too, copy the caption from the post and paste it below the link.
- **Recipes that came over wrong before:** import the same links again and choose **Replace** (in a terminal: `--replace`). It overwrites the name, description, ingredients, steps, servings, times and nutrition, and the photo if there is a new one, including changes you made to them. Your tags, rating and favourites stay. Nothing is overwritten until the new version is complete.
- **Description:** it keeps a short piece of the opening text and the credits. Episode titles, ratings, verdicts and "follow me" lines are left out; the page lists them under "Not used".
- **Messy captions:** what cannot be sorted is shown under "Not used", so you can move the lines yourself. Nothing is saved without ingredients and steps.
- **Same post, other link:** `/p/CODE/`, `/reel/CODE/` and `/someone/p/CODE/` are the same post. The importer compares only the code, so it recognises a recipe you already have from any of them.
- **"Tandoor allows no more imports for now":** Tandoor limits imports per person per hour. This installer sets that limit to 2000 (Tandoor's own default is 60, too few for a long list). Change it with `sudo mealie-tandoor --set TANDOOR_IMPORT_LIMIT 5000`, then `--apply`. The limit also covers web addresses that people import in Tandoor itself, so keep it lower if strangers have an account.
- **No dish name:** some captions only open with facts, such as "330 calories. 50g protein.", and show the name in the video. The name is then left empty for you to fill in.
- **US or original amounts:** the importer writes ingredients in cups, spoons, ounces and pounds, temperatures in °F, and US names (zucchini for courgette). When the caption gives a US amount itself, that one is used. Choose **Amounts: As in the caption** on the page to keep metric; your browser remembers it. The terminal always converts.
- **Servings:** when the caption gives calories but no servings, the number is estimated from the ingredients, and the description says so. Calories that do not fit the servings are pointed out before you save.
- **Series names:** when a caption only names a series, such as "Hype or Hoax, Episode 296", the importer asks for the dish name.
- **Amounts:** "Chicken broth — 960ml / 4 cups" is saved as "960ml Chicken broth (4 cups)", because both apps only recognise an amount in front.
- **Headings:** a line that ends with a colon, such as `Crust:`, becomes a section heading in both apps.
- **From an Android phone:** with HTTPS your browser trusts, install the page as an app and use Share > Importer in Instagram.
- **Limits:** accounts that sign in only through single sign-on, or with two-factor sign-in in Tandoor, cannot be used here. You stay signed in for up to 14 days, until the app ends the session or the importer restarts.

### Sync Mealie and Tandoor

On the importer page, choose **Compare** under **Sync Mealie and Tandoor**. You need to be signed in to both. It lists what differs, and changes nothing until you press **Sync**:

| Found | Suggested | You can also choose |
|---|---|---|
| New in one app | Copy to the other | Leave |
| Changed in one app since the last sync | Copy that version | The other direction, leave |
| Changed in both | Mealie's version | Tandoor's version, leave |
| Photo missing or changed | Copy it | Leave |
| Deleted in one app | Leave as it is | Delete it in the other too, or copy it back |
| Second copy of a recipe | Leave as it is | Copy it too |

- Choose per group, or open **Show and choose one by one**.
- Copied: name, description, ingredients, steps, notes, servings, prep and cook time, nutrition, tags, source and photo. Not copied: ratings, comments, meal plans, shopping lists and cookbooks.
- Recipes are matched by the last sync, then by source link, then by name.
- The page needs a backup from the last 24 hours before it changes anything.
- 300 recipes in each app take about 40 seconds to compare.
- What was synced is remembered in `data/importer` and is part of the backup.

**In a terminal:** menu Y, or `sudo mealie-tandoor --sync`. It shows the list, asks, and makes a backup first when the last one is older than 20 hours (both apps are away for up to a minute). Deleted recipes and second copies are only handled on the page. `--sync --dry-run` only shows the list.

**Every day:** `sudo mealie-tandoor --set SYNC_SCHEDULE 02:09`, then `--apply`. It signs in as `ADMIN_USER` with the password in the vault and never deletes a recipe. If you changed that password inside an app, set it again with `--password`. Results are in `/var/log/mealie-tandoor/`.

**Paprika** takes part through its files, because Paprika 3 has no official way for other programs to reach its recipes: import its file, sync, then make a file for Paprika.

### Paprika Recipe Manager

The importer page reads and writes `.paprikarecipes` files, the export format of Paprika 3. Mealie holds the main copy.

**From Paprika:**
1. In Paprika, export your recipes and choose **Paprika Recipe Format**, not HTML.
2. On the importer page, use **Choose Paprika file**, then **Start**.
3. Recipes you already have are skipped. They are recognised by their web address, or by name when one of the two has no address. Clear recipes are saved with photo, categories (as tags) and rating (Mealie only). The rest are shown at the end for you to check. **Amounts** decides between US units and the original ones.

**To Paprika:**
1. Choose **New and changed since the last export**, or **All recipes**, then **Make the file**.
2. Import the downloaded file in Paprika.

- The export takes recipes, photos, ratings and tags from Mealie. Tandoor is not exported.
- What was exported is remembered in `data/importer` and is part of the backup.
- When an exported recipe changes in Mealie, the next file has it again, and the page lists it. If Paprika then shows it twice, delete the older one.
- Meal plans and grocery lists are not part of the format.

### Clean up recipes you already have

```bash
sudo mealie-tandoor --clean-recipes      # or menu C
```

This makes a backup and then points you to the importer's **Clean up** page (`http://<host>:9927/#cleanup`). Choose **Start** there. It works through all recipes in both apps:

1. **Ingredients in Mealie:** every line that is still plain text is split into amount, unit, food and note, by Mealie's own parser. Clear lines are saved by themselves. A line is doubtful when the parser is unsure or when a word or number of the original would be lost, such as "1 tsp each: paprika, cumin". You correct those, or leave them as text. Mealie keeps the original line with each ingredient.
2. **Wrong units in Tandoor**, such as "celery", and remarks in food names, such as "apple, diced".
3. **Duplicate foods and units** in both apps, such as onion and Onions, or tbsp and tablespoon.
4. **Names** that are not the name of a dish, such as "330 calories".
5. **Recipes saved twice** from the same post. You choose which one to keep.

Points 2 to 5 change nothing until you press the button of that part. The page refuses to change anything without a backup from the last 24 hours. To undo everything, restore that backup with `--restore FILE`; that also undoes whatever else you changed since. You can stop at any time and start again later: lines that are done are skipped.

New recipes from the importer are split in the same way. Lines that are not clear are named above the recipe while you check it.

**Applying a cleaned-up recipe file:** the same page takes a `recipe-cleanup` JSON file with corrected recipes and changes them in place, in Mealie and Tandoor. Photos, tags, ratings and meal plans stay.

1. Make a backup with `--clean-recipes`, open the Clean up page and choose the file. Sign in to both apps first if both should change.
2. The page shows how many recipes will change, which will be deleted, and which were not found. Nothing has changed yet.
3. Choose the button below the list and keep the page open. 300 recipes in both apps take 5 to 10 minutes. You can stop and go on, or choose the file again later.

Recipes you edited in Mealie since the export are left alone, and you can include them at the end. Tandoor recipes are found by their Instagram link; edits to them are replaced. A duplicate is deleted only from an app that has the recipe to keep. Foods and units that nothing uses afterwards are removed.

The importer stores no passwords and no recipes, and contacts only Mealie, Tandoor, Instagram and the websites you give it. To turn it off: `--set IMPORTER_ENABLED no`, then `--apply`.

**With AI instead:** Mealie has Create > Import with AI, after you add a provider in its group settings (not in `mealie.env`). Tandoor has Import > AI, after you add an AI provider in its settings.

## Updates

```bash
sudo mealie-tandoor --check-updates
sudo mealie-tandoor --update                    # both
sudo mealie-tandoor --update tandoor 2.7.11     # one app, one version
```

Versions are pinned, so nothing updates by itself. An update downloads the new image, stops the app, copies its files and database, and starts the new version. If that does not answer, the previous image, files and database are put back. Read the release notes first; Tandoor has no supported way to downgrade.

## Backups

```bash
sudo mealie-tandoor --backup               # restores on this host
sudo mealie-tandoor --backup --portable    # passphrase-encrypted, restores on any host
sudo mealie-tandoor --restore FILE
```

- The apps stop while the copy is made, so files and databases belong to the same moment. Mealie is back within seconds; Tandoor takes about half a minute to start again.
- PostgreSQL databases are saved as dumps, so they also load in a newer PostgreSQL version.
- A portable backup also restores onto a host with nothing installed.
- A restore keeps the data it replaces beside the data folder, as `data.pre-restore-<date>`.
- `BACKUP_SCHEDULE=03:07` runs a backup every day. The menu warns when none has been written for two days.
- An app that is turned off is not in the backup. The script says so.

## Disk space

When a filesystem in use has 10% or less free (`DISK_WARN_PCT` changes that), the menu shows a red banner and Tandoor shows a bar at the top of every page. The importer page shows it as well. An hourly job updates both, and it never replaces a space message you wrote yourself in Tandoor. Mealie has no place for such a notice.

Downloads stop below 4 GB. Menu K, or `--cleanup`, shows what uses the space and offers cleanup choices. Images replaced by an update are removed automatically, only ones this script brought in, and never one that carries a tag of yours.

## Commands

`--install` `--apply` `--refresh` `--start` `--stop` `--restart` `--status` `--addresses` `--logs WHAT [N]` `--import [LINK...|-]` `--sync` `--clean-recipes` `--check-updates` `--update [APP [VER]]` `--db-upgrade IMAGE` `--show-config` `--set KEY VALUE` `--extra APP` `--password` `--smtp-password` `--backup` `--restore FILE` `--cert-refresh` `--disk` `--disk-notice` `--cleanup` `--prune-images` `--dashboard` `--rekey` `--uninstall [--purge]` `--self-test`

Options: `--dry-run` `--yes` `--to APP` `--replace` `--portable` `--passphrase-file` `--confirm KEYWORD`. Full text: `--help`.

## Files

| Path | Content |
|---|---|
| `/opt/mealie-tandoor/docker-compose.yml`, `Caddyfile` | Generated; change settings through the script |
| `/opt/mealie-tandoor/importer/` | The importer page, written by the script |
| `/opt/mealie-tandoor/data/mealie/files`, `/mealie/db` | Mealie's files (with its SQLite database), and its PostgreSQL if used |
| `/opt/mealie-tandoor/data/tandoor/media`, `/tandoor/db` | Tandoor's images and files, and its PostgreSQL |
| `/etc/mealie-tandoor/mealie-tandoor.conf` | Settings |
| `/etc/mealie-tandoor/mealie.env`, `tandoor.env` | Your extra app options, when used |
| `/etc/mealie-tandoor/secrets.enc` | Encrypted vault |
| `/var/backups/mealie-tandoor/` | Backups and pre-update copies |
| `/var/log/mealie-tandoor/` | Script logs (newest 20) |
| `/etc/cron.d/mealie-tandoor` | Daily backup and sync, certificate pickup, hourly disk check |

## Roadmap

1. Automatic updates on a schedule, with the same rollback.
2. Alerts (Apprise) when a backup, update or certificate pickup fails.
3. Menu wizard for single sign-on in both apps (possible now through the extra options files).
4. A disk-space warning people see inside Mealie (the importer page and Tandoor have one).
5. Local build from the GitHub source as an alternative to the published images.
6. Checksum or digest pinning for the downloaded images.
7. Importer: links from TikTok, YouTube and Facebook.
8. Importer: optional AI for captions it cannot sort.
