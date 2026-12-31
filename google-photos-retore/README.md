# Google Photos Restore: shared engine 2.0.0

Author: netgeek1 & Claude (Anthropic) | License: MIT

Merges a Google Takeout export with your own photo folders into one clean folder, ready for Immich.
`google_photos_engine.py` works on its own from the command line. The Windows app and the Docker web page will both use this same file.

## What ends up in the output folder
| Photo is in | Result |
|---|---|
| Your folders and Takeout (same file) | Your name and folder, plus Google's date, location, description, people and albums |
| Only your folders | Copied as it is |
| Only Takeout | `Google Photos/<album or year folder>/`, with Google's details written in |

If you have the same photo in two of your folders, both are kept.

## Rules
- Your folders and the Takeout zips are only read, never changed.
- A date, location or description already inside a file is never replaced. Differences are listed in `kept_yours.csv`.
- Every write is read back. If the details did not stick, they go in an `.xmp` file next to the photo, which Immich reads.
- File types that cannot hold the details (BMP, AVI, MKV, camera RAW and others) also get an `.xmp` file.
- Photos in Google's trash are left out unless you use `--include-trashed`.

## Requirements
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
| `sidecars.csv`, `not_copied.csv`, `warnings.csv`, `failed.csv` | As named |

## Disk space
A warning appears when the output drive has 10% or less free, or will have after the run. The run will not start if the photos do not fit.

## Known limits
- "Same file" means identical contents. If you edited, resized or re-tagged your copy, it is not merged. Pictures like that should appear in `look_alikes.csv`; videos are not checked.
- Google favorites and archived photos are only listed in `plan.csv`. There is no field inside a photo that Immich reads for them.
- `.tgz` Takeout exports must be extracted first.
