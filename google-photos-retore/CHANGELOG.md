# Changelog

## 2.2.0 - 2027-01-02
### Added
- Opens zips in your own folders, and recognizes Takeout exports there, zipped or unpacked
- Uses Google's JSON files that lie next to your own photos
- The Takeout folder is optional; your own folders are enough
- `borrowed_details.csv`, and reasons in `not_copied.csv` for zips and archives that could not be read
### Fixed
- Combining several exports could give a photo the details of another photo with the same name and folder
- The upload date was used when Google had no date taken; now no date is added
### Changed
- Missing parts stop a real run only for the export in the Takeout folder

## 2.1.1 - 2026-12-31
### Added
- Names every zip that is not a numbered Takeout part, and says how many of its photos are also in another zip
- Notes in the log when none of your own folders were included
### Fixed
- Extra blank lines in the self-test log

## 2.1.0 - 2026-12-31
### Added
- Portable edition for 64-bit Windows: Python, Pillow, HEIC support and ExifTool included, nothing to install
- `Start.cmd` to start it with a double-click

The engine works the same as in 2.0.3.

## 2.0.3 - 2026-12-31
### Added
- A real run stops before copying if Takeout parts are missing (`--allow-missing` overrides it)
- Lists the Takeout parts it found, and says when none of your own folders are chosen
### Fixed
- `build.ps1` logs showed "System.Management.Automation.RemoteException" in place of empty lines

## 2.0.2 - 2026-12-31
Only `build.ps1` changed; the engine is still 2.0.1.
### Fixed
- Setup stopped with "The directory is not empty" when Windows still held a file in a temporary folder. It now retries, and a leftover temporary folder no longer stops setup

## 2.0.1 - 2026-12-31
### Added
- `build.ps1`: Windows test bench (PowerShell 5.1+) that installs the requirements and runs the scripts beside it
- HEIC self-test

### Fixed
- The bundled Windows ExifTool is started directly, so stopping a run does not leave it running
- File names the console cannot show no longer risk stopping a run
- A HEIC add-on that is installed but cannot load no longer stops the look-alike check

### Changed
- The self-tests run on Windows and no longer need ffmpeg

## 2.0.0 - 2026-12-31
New shared engine, replacing the processing code of google_photos_restore_gui.py 1.1.11.

### Added
- Merges your own folders with Takeout by file contents: your name and folder, Google's details
- Look-alike report, dry run, resume after an interruption, missing Takeout part warning
- Reads zips directly, without extracting them or needing 7-Zip
- Disk-space check and low-space banner (10% or less), and `--cleanup`

### Fixed
- Dates, locations and descriptions were never written, although the run ended with "PROCESS COMPLETE"
- Face and album tagging crashed (`media_targets` was not defined)
- Duplicate detection never compared files
- `IMG_3(1).jpg`, cut-off long names, edited copies and live photo videos were not matched to their details
- Details were missed when the photo and its JSON were in different zip parts
- ExifTool errors were hidden as "noise"; every write is now checked

### Changed
- Existing dates, locations and descriptions are never replaced
- Works on copies; the sources are never changed
