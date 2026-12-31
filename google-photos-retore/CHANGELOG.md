# Changelog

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
