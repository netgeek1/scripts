# Google Photos Restore: shared engine 2.2.0

Author: netgeek1 & Claude (Anthropic) | License: MIT

Merges a Google Takeout export with your own photo folders into one clean folder, ready for Immich.
`google_photos_engine.py` works on its own from the command line. The Windows app and the Docker web page will both use this same file.

## What ends up in the output folder
| Photo is in | Result |
|---|---|
| Your folders and Takeout (same file) | Your name and folder, plus Google's date, location, description, people and albums |
| Only your folders | Copied as it is |
| Only Takeout | `Google Photos/<album or year folder>/`, with Google's details written in |

If you have the same photo in two of your folders, both are kept. Identical copies stay identical in the output, so a duplicate finder such as Krokiet can clean them up there afterward.

## Messy folders are fine
Point `--own` at the top folder of a pile. `--takeout` is optional if your Takeout is in there too.
- **Zips are opened.** `Trips/rome.zip` becomes the folder `Trips/rome/`.
- **Takeout material is recognized**, zipped or unpacked, and treated as Takeout.
- **Google's JSON files next to your own photos are used**, even outside a Takeout folder.
- **Different exports are kept apart**, so two photos that are both called `IMG_0001.jpg` do not get each other's details. Details are taken from another export only if there is one clear answer; those are listed in `borrowed_details.csv`.
- **Not opened:** other archives (RAR, 7z, tar), zips inside zips, and password-protected or damaged zips. They are listed in `not_copied.csv`.

## Rules
- Your folders and the Takeout zips are only read, never changed.
- A date, location or description already inside a file is never replaced. Differences are listed in `kept_yours.csv`.
- Every write is read back. If the details did not stick, they go in an `.xmp` file next to the photo, which Immich reads.
- File types that cannot hold the details (BMP, AVI, MKV, camera RAW and others) also get an `.xmp` file.
- A real run will not start if numbered parts are missing from the export in your Takeout folder. For old exports found in your own folders it only warns. Google can put a photo and its details in different parts. A missing LAST part cannot be detected, so compare with Google's download list.
- Photos in Google's trash are left out unless you use `--include-trashed`.

## Portable edition (Windows)
For a 64-bit Windows 10, 11 or Server 2016+ PC where nothing should be installed. Python, Pillow, HEIC support and ExifTool are in the `runtime` folder.

1. Right-click the downloaded zip, choose Properties, tick **Unblock** if it is there, then extract the whole zip. A USB drive or network folder is fine.
2. Double-click `Start.cmd`.

It writes only to its own `_test` folder (logs and saved folder choices) and to the output folder you choose. To remove it, delete the folder. To test a new version, replace the `.py` files and `build.ps1`.

## Windows test bench: `build.ps1`
Keep `build.ps1`, `google_photos_engine.py` and `test_engine.py` in the same folder, then run:

    powershell -ExecutionPolicy Bypass -File .\build.ps1

- Works with Windows PowerShell 5.1 and later, on 64-bit Windows. No administrator rights needed.
- Uses Python 3.10 to 3.14 if you have it. Otherwise it installs Python 3.13 for your user, after checking the installer's signature.
- Installs Pillow, pillow-heif, tzdata and the current ExifTool (checksum verified) in a `_test` folder beside it.
- Runs the self-tests the first time, then shows a menu: choose folders, dry run, real run, reports, collect logs, clean up.
- It runs the `.py` files directly. To test a new version, replace them and run it again. It does not make an EXE yet.
- Without the menu: `-Action Setup|Test|DryRun|Run|Results|Clean`, with `-Takeout`, `-Own`, `-Out`, `-TimeZone`, `-AllowMissing`, and `-Yes` to skip the question before a real run. Separate several `-Own` folders with commas.

## Requirements (without build.ps1)
- Python 3.9 or newer
- ExifTool (tested with 12.76 and 13.42)
- Optional: `pip install pillow pillow-heif` for the look-alike report
- Windows only, for `--timezone`: `pip install tzdata`
- Free space for a full copy of the photos. Zips are read directly and do not need extracting.

## Options
| Option | Meaning |
|---|---|
| `--takeout PATH` | Folder of Takeout zips, one zip, or an extracted Takeout. Repeatable |
| `--own PATH` | One of your photo folders. Repeatable |
| `--out PATH` | Output folder. Must be empty, or from an interrupted run |
| `--dry-run` | Write the plan and reports, copy no photos |
| `--timezone NAME` | Time zone for dates that are added, e.g. `America/New_York`. Default: this computer's |
| `--no-people`, `--no-albums` | Leave out people or album tags |
| `--no-similar` | Skip the look-alike report (faster) |
| `--include-trashed` | Include photos from Google's trash |
| `--allow-missing` | Run even if Takeout parts are missing |
| `--exiftool PATH`, `--workers N` | ExifTool location, number of parallel jobs |
| `--cleanup OUTPUT` | Remove unfinished copies |

Exit codes: 0 fine, 1 some photos failed, 2 could not start or continue, 130 stopped.

## Reports (`_report` in the output folder)
A report only appears if it has something in it.

| File | Lists |
|---|---|
| `plan.csv` | Every output file and where it came from |
| `look_alikes.csv` | Your photos that look like a different Takeout file. Nothing is merged; both are kept |
| `kept_yours.csv` | Where your file and Google disagreed |
| `own_duplicates.csv` | Photos that are in your folders more than once |
| `no_takeout_details.csv` | Takeout photos that came without details |
| `borrowed_details.csv` | Takeout files whose details came from a different export |
| `not_copied.csv` | Everything in your folders that was left out, and why |
| `sidecars.csv`, `warnings.csv`, `failed.csv` | As named |

## Disk space
A warning appears when the output drive has 10% or less free, or will have after the run. The run will not start if the photos do not fit.

## Known limits
- "Same file" means identical contents. If you edited, resized or re-tagged your copy, it is not merged. Pictures like that should appear in `look_alikes.csv`; videos are not checked.
- Google favorites and archived photos are only listed in `plan.csv`. There is no field inside a photo that Immich reads for them.
- `.tgz` Takeout exports must be extracted first.
