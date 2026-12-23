# Changelog

All notable changes to mealie-tandoor-installer are documented here.
Author: netgeek1 & Claude (Anthropic). Format follows Keep a Changelog; versions follow Semantic Versioning.

## [1.8.0] - 2026-12-23

### Added
- Importer: links to any public recipe website, alone or in a list. It reads the page's recipe data, then uses the site rules of Mealie and Tandoor, then the page's text.
- Importer: **Send to importer** button for the bookmarks bar, for sites that refuse the importer or need a sign-in. Reads only the selected text when there is any.
- Sync between Mealie and Tandoor: on the importer page, in the menu (Y), with `--sync`, or every day with `SYNC_SCHEDULE`. Shows the list first, needs a recent backup, and never deletes by itself.

### Changed
- Importer: pasted text from websites, PDFs, books and emails is sorted better: wrapped lines are joined, and greetings and page buttons are left out.
- The importer opens only public addresses, never ones inside your network.

### Fixed
- Importer: Tandoor showed the word "None" beside the servings when a recipe had no yield.

## [1.7.0] - 2026-12-23

### Added
- Importer: Paprika Recipe Manager 3. Imports `.paprikarecipes` files with photos, categories and ratings, skips recipes you have, and shows doubtful ones. Exports all recipes from Mealie, or only new and changed ones, to a file for Paprika.
- The importer has a data folder of its own, which is part of the backup.

### Changed
- Importer: more kinds of ingredient lines are understood, such as "1 (14.5 ounce) can diced tomatoes", "1/4 cup plus 2 tablespoons ketchup" and "1-inch piece fresh ginger".

### Fixed
- Importer: some food names were narrowed: "chicken" became "chicken breast", "chocolate" became "dark chocolate", and any cream cheese became light.
- Importer: Replace did not update the prep and cook times in Mealie.

## [1.6.1] - 2026-12-23

### Fixed
- Importer: a measured amount behind a loose one was left in the note or lost. "Spinach, a generous handful (approx. 30g / 1 cup)" is now 1 cup.
- Importer: "a pinch", "a splash", "a squeeze" and "a handful" count as an amount (1 pinch) instead of a note.
- Importer: when the cups in a caption contradict its grams, the grams are used.

### Changed
- Clean up page: a second cleaned-up file for the same recipes works whether or not the first one was applied.

## [1.6.0] - 2026-12-23

### Added
- Clean up page: apply a file with cleaned-up recipes. It changes them in place in Mealie and Tandoor, shows a plan first, leaves recipes alone that were edited in Mealie since the export, and removes foods and units nothing uses afterwards.
- Importer: ingredients in cups, spoons, ounces and pounds, temperatures in °F, and US names for foods. "As in the caption" keeps the original amounts.
- Importer: servings are estimated from the calories when the caption does not give them, and calories that do not fit the servings are pointed out.

### Changed
- Importer: ingredients are split by its own rules, the same for both apps, instead of by Mealie's and Tandoor's parsers. One name per food: "0% Greek yoghurt" and "fat-free Greek yogurt" are both "nonfat Greek yogurt".
- Lists such as "Salt, pepper & garlic powder, to taste" and "1 tsp each: cumin, paprika" become one ingredient each.

### Fixed
- Importer: amounts written behind the food could be cut or doubled ("1 onion Onion", "3 to Lean ham slices", "2 low Tortilla wraps (-carb wraps").
- Importer: calories, macros, verdicts, joined hashtags and lines such as "Full Recipe" ended up between the ingredients and steps.
- Clean up page: "shot" was listed as a wrong unit in Tandoor.

## [1.5.0] - 2026-12-23

### Added
- Clean up page in the importer, and `--clean-recipes` (menu C), which makes a backup first. It splits ingredients of existing Mealie recipes into amount, unit, food and note; fixes wrong units and remarks in food names in Tandoor; merges duplicate foods and units; and lists names that are not a dish and recipes saved twice.

### Fixed
- Importer: ingredients were saved in Mealie as plain text. They are now split into amount, unit, food and note. Lines that are not clear are kept as text and named in the result.
- Importer: "Juice of 1 lime" became the unit "lime" in Tandoor.
- The help text of `--import` still said that complete recipes are saved without review.

## [1.4.3] - 2026-12-22

### Fixed
- Importer: "Tandoor: Request was throttled" after a number of recipes. Tandoor allows 60 imports an hour by default, and the importer's duplicate check counted towards that. The limit is now 2000 an hour (new setting `TANDOOR_IMPORT_LIMIT`), and the check makes fewer calls.
- Importer: while Tandoor refused requests, the duplicate check reported that you did not have the recipe. The importer now stops the list, says how long to wait, and can go on from there.

## [1.4.2] - 2026-12-22

### Fixed
- Importer: the same Instagram post is recognised as already saved whichever form its link has (`/p/CODE/`, `/reel/CODE/`, `/someone/p/CODE/`). Before, it could be saved twice.

## [1.4.1] - 2026-12-22

### Fixed
- Importer: a bullet now always starts a new line, also when it is stuck to the text in front of it ("diced• 2 eggs"). Such ingredients were cut at the commas instead. The same goes for step numbers ("soggy.2. Dice") and headings.
- Importer: an opening such as "330 calories. 50g protein." is no longer used as the recipe name; the name is left empty for you to fill in.
- Importer: servings in the ingredients heading, such as "Ingredients (1 bowl)", are read.
- Importer: Tandoor used the first word of an ingredient as its unit ("2 celery stick" became the unit "celery" and the food "stick") and kept remarks in the food name ("apple, diced").

### Added
- Importer: "Done in 5 minutes" fills in the preparation time when no other time is given.

## [1.4.0] - 2026-12-22

### Changed
- Importer: with several links, every recipe is shown for review before it is saved. Complete recipes are no longer saved by themselves. On the page each one opens in the form (save, skip or stop); in a terminal it is printed (save, edit, skip or stop).
- `--import` without a terminal now needs `--yes`, which saves complete recipes without review.
- `--import - < links.txt` in a terminal asks for each recipe instead of saving them all.
- Importer: the time you spend on a review counts towards the pause between two links.
- Importer: in a list, tags can be filled in, also from the hashtags.
- In a terminal, recipes you skipped are counted separately and no longer offered again at the end.

## [1.3.0] - 2026-12-22

### Added
- Importer: Replace. Recipes you already have from the same link can be overwritten with what is read now, one at a time or for a whole list, on the page and with `--import --replace`. Tags, ratings and favourites stay.
- Importer: fiber as a nutrition value.

### Changed
- Importer: the description keeps a short opening text and the credits. Episode titles, ratings, verdicts and "follow me" lines are left out and listed under "Not used".
- Importer: for a recipe you already have, the page asks for "Replace it" or "Save another copy" instead of saving a copy.

### Fixed
- Importer: macros under a heading such as "Macros & Fibre (Per Serving - 1 of 5)", and values written as "~30g", were saved as steps.
- Importer: verdict and credit paragraphs after the method were saved as steps.
- Importer: the heading "Full Recipe (Makes 5 Servings)" ended up in the description.
- Importer: a line break inside a numbered step no longer makes a new step.
- Importer: Tandoor copied a long description into the first step.

## [1.2.1] - 2026-12-22

### Fixed
- Importer: a rating such as "Worth the Hype (9.31/10)" was saved as an ingredient. It now goes in the description.
- Importer: a long ingredient, such as "Seasonings — salt and black pepper, to taste (plus optional ...)", was saved as the first step.
- Importer: a series title was used as the recipe name. The dish name is now looked for on the lines after it; if there is none, the importer asks you instead of saving.

### Changed
- Importer: ingredients with the amount at the end are turned around, so Mealie and Tandoor recognise the amount.

## [1.2.0] - 2026-12-22

### Added
- Importer: up to 100 Instagram links at once, handled one at a time with a short pause. Complete recipes are saved by themselves; it stops only for one that needs fixing. Works on the page, in menu I and with `--import LINK LINK ...` or `--import - < links.txt`.
- Recipes already saved from the same link are skipped before Instagram is contacted, for each app separately.
- Failed links are listed at the end, with "Try again" and "Paste caption". The page also has Stop and Continue.

### Changed
- `--import` signs in once per run, because Tandoor allows only five sign-ins a minute.
- Shorter message when Instagram gives no caption.

## [1.1.0] - 2026-12-22

### Added
- Recipe importer: a page (port 9927) that turns an Instagram link or a pasted caption into a recipe in Mealie, Tandoor or both, without AI. It shows the result beside the original caption for correction before saving, and keeps section headings, nutrition, photo, hashtags (if wanted) and the source link.
- `--import [LINK|-]`, `--to APP` and menu I do the same in a terminal, with your text editor.
- People sign in to the importer with their own Mealie or Tandoor account; no passwords are stored.
- The low disk space warning is also shown on the importer page.
- HTTPS, docker-dashboard entry, port conflict check, logs and status for the importer.
- Settings `IMPORTER_ENABLED`, `IMPORTER_PORT`, `IMPORTER_URL`, `IMPORTER_IMAGE`, `IMPORTER_CONTAINER`, `IMPORTER_MEM_LIMIT`, `IMPORTER_SUBDOMAIN`.

### Fixed
- The documentation and menu said AI options for Mealie go in `mealie.env`; they are set in Mealie's group settings.

## [1.0.0] - 2026-12-22

First release.

### Added
- Menu and command-line installer for Mealie 3.33.0 and Tandoor 2.7.11, one or both, on any Ubuntu or Debian Docker host.
- First admin account created in each app right after the first start, replacing Mealie's public default login and Tandoor's open first-visitor setup. `--password` sets a new one in both apps.
- A separate PostgreSQL per app on an internal network; SQLite or PostgreSQL for Mealie.
- `--db-upgrade` converts the databases to a new PostgreSQL major version and goes back by itself on failure.
- Updates with a safety copy and automatic rollback of image, files and database.
- Host and portable (passphrase-encrypted) backups with database dumps, daily schedule, stale-backup warning, restore onto an empty host.
- HTTPS with your own certificate (nightly pickup after renewal) or a local certificate authority, or plain HTTP behind your own proxy.
- Tandoor accepts this host's addresses automatically; names it refused are shown and can be accepted from the menu.
- One mail server setting for both apps, and a file per app for any other upstream option.
- Low disk space banner at 10% free in the menu and inside Tandoor, disk report and cleanup, automatic removal of superseded images.
- Tandoor starts on hosts without IPv6.
- Encrypted vault, unprivileged service account, containers without extra privileges.
- Port conflict detection, docker-dashboard entries, dry-run mode and 47 self-tests.
