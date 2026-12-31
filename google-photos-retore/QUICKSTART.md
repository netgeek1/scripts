# Quick start

1. Put all your Takeout zips in one folder. Keep every part of the export together.
2. Install ExifTool. Optional: `pip install pillow pillow-heif`
3. Do a dry run. It copies nothing:

       python google_photos_engine.py --takeout /path/to/zips --own /path/to/my-photos --out /path/to/new-folder --dry-run

4. Open `_report/plan.csv` in the output folder and check the names and folders.
5. Run it again without `--dry-run`. If it is interrupted, run the same command again and it continues.
6. Check `_report` for `failed.csv` and `look_alikes.csv`.
7. Upload the output folder to Immich:

       immich-go upload from-folder --server=http://YOUR-IMMICH:2283 --api-key=YOUR_KEY --folder-as-tags --folder-as-album=FOLDER --dry-run /path/to/new-folder

   Remove `--dry-run` when it looks right.

Keep your Takeout zips and original folders until you have checked the result in Immich.
