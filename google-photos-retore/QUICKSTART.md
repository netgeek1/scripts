# Quick start

Takeout mixed in with years of other folders and zips? Type `-` when asked for the Takeout folder, and choose the top folder of the pile as your own folder. Run Krokiet on the output folder afterward, not on the pile.

## Windows, portable edition
1. Extract the whole zip and double-click `Start.cmd`.
2. Wait for "All self-tests passed", then continue from step 3 of the next section.


## Windows
1. Put all the files in one folder, for example `C:\GooglePhotosRestore`.
   Keep all parts of the Takeout export together in their own folder.
2. Open PowerShell in that folder and run:

       powershell -ExecutionPolicy Bypass -File .\build.ps1

3. Wait for "All self-tests passed", then choose **2** to pick your folders and **3** for a dry run.
4. Choose **5** to open the reports and check `plan.csv`. If it looks right, choose **4** for the real run.
5. If something goes wrong, choose **6** and send the zip it makes.

## Linux or macOS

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
