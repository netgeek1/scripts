#!/usr/bin/env python3
"""
google_photos_engine.py - shared engine for Google Photos Restore

Author:  netgeek1 & Claude (Anthropic)
License: MIT

Reads Google Takeout (zips or an extracted folder) plus, optionally, your own
photo folders, and builds one clean output folder:

  * a photo that is in both places is saved once per copy of yours, under YOUR
    name and folder, with Google's date, location, description, people, albums
  * photos that are only in Takeout go under "Google Photos/<album or year>/"
  * photos that are only in your folders are copied as they are
  * zips in your folders are opened, and Takeout material in them is recognized
  * existing dates, locations and descriptions inside a file are never replaced

Sources are only ever read. Python standard library plus ExifTool; Pillow
(and pillow-heif) are optional and enable the look-alike report.
See CHANGELOG.md for version history.
"""

import argparse
import csv
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import zipfile
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path, PurePosixPath

__version__ = "2.2.0"

# How each type gets its metadata. Anything else that is media gets an .xmp
# sidecar, because ExifTool cannot (or should not) write inside it.
EXIF_EXTS = {".jpg", ".jpeg", ".png", ".webp", ".heic", ".heif", ".avif", ".tif", ".tiff"}
XMP_EXTS = {".gif"}
QT_EXTS = {".mp4", ".mov", ".m4v", ".3gp"}
SIDECAR_EXTS = {".bmp", ".avi", ".mkv", ".webm", ".mpg", ".mpeg", ".wmv", ".mts", ".m2ts",
                ".dng", ".cr2", ".cr3", ".nef", ".arw", ".orf", ".rw2", ".raf", ".srw", ".mp"}
VIDEO_EXTS = QT_EXTS | {".avi", ".mkv", ".webm", ".mpg", ".mpeg", ".wmv", ".mts", ".m2ts", ".mp"}
MEDIA_EXTS = EXIF_EXTS | XMP_EXTS | QT_EXTS | SIDECAR_EXTS
SIMILAR_EXTS = EXIF_EXTS | XMP_EXTS | {".bmp"}

SUPPLEMENTAL = "supplemental-metadata"
EDITED_SUFFIXES = ("-edited", "-bearbeitet", "-modifié", "-editado", "-modificato", "-bewerkt",
                   "-redigerad", "-edytowane", "-編集済み")
YEAR_FOLDER = re.compile(r"^(Photos from|Fotos von|Photos de|Fotos de|Foto del|Foto's uit) \d{4}$", re.I)
PHOTOS_ROOT = re.compile(r"google.*(photo|foto)", re.I)
PHOTOS_EXACT = re.compile(r"^google[ _]?(photos|fotos|foto|foto's|photo)$", re.I)
NUMBERED = re.compile(r"^(takeout-.+)-(\d{3})(?: ?\(\d+\))?\.zip$", re.I)
OTHER_ARCHIVES = (".rar", ".7z", ".tar", ".tgz", ".gz", ".bz2", ".xz", ".iso")
COUNTER = re.compile(r"^(.*)\((\d+)\)$", re.S)
REPORT_DIR = "_report"
LOW_SPACE = 0.10
SIMILAR_BITS = 7
EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)


class RestoreError(Exception):
    """A problem the person has to fix; the message is shown as is."""


class Cancelled(Exception):
    pass


# --------------------------------------------------------------------------
# Disk space
# --------------------------------------------------------------------------
def disk_status(path):
    """Free space for the drive that holds path (which may not exist yet)."""
    p = Path(path).resolve()
    while not p.exists() and p != p.parent:
        p = p.parent
    u = shutil.disk_usage(p)
    return {"free": u.free, "total": u.total, "ratio": u.free / u.total if u.total else 1.0,
            "low": bool(u.total) and u.free / u.total <= LOW_SPACE}


def human(n):
    n = float(n)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1024


def cleanup(out):
    """Remove only what this tool left behind: unfinished copies."""
    freed = count = 0
    out = Path(out)
    if not (out / REPORT_DIR / "run.json").is_file():
        raise RestoreError(f"{out} is not an output folder made by this tool.")
    for p in out.rglob("*"):
        if p.is_file() and (p.name.endswith(".gpr-part") or p.name.endswith("_exiftool_tmp")):
            freed += p.stat().st_size
            p.unlink()
            count += 1
    return count, freed


# --------------------------------------------------------------------------
# ExifTool
# --------------------------------------------------------------------------
def find_exiftool(override=None):
    """Return the command that starts ExifTool, as a list."""
    base = Path(getattr(sys, "_MEIPASS", Path(__file__).resolve().parent))

    def windows(folder):
        # Start the bundled Perl directly: exiftool.exe only launches it, and would
        # leave it running if a run is stopped.
        files = Path(folder) / "exiftool_files"
        if (files / "perl.exe").is_file() and (files / "exiftool.pl").is_file():
            return [str(files / "perl.exe"), "-I", str(files / "lib"), str(files / "exiftool.pl")]
        return None
    if override:
        p = Path(override)
        bundled = windows(p) or (windows(p.parent) if p.suffix.lower() == ".exe" else None)
        if bundled:
            return bundled
        if p.is_file() or shutil.which(override):
            return [str(override)]
        raise RestoreError(f"ExifTool not found at: {override}")
    if windows(base):
        return windows(base)
    for c in (base / "exiftool.exe", base / "exiftool"):
        if c.is_file():
            return [str(c)]
    found = shutil.which("exiftool")
    if found:
        return [found]
    raise RestoreError("ExifTool was not found. Install it, or point --exiftool at it.")


class ExifTool:
    """One long-running ExifTool process. Use one per thread."""

    def __init__(self, command):
        flags = getattr(subprocess, "CREATE_NO_WINDOW", 0) if os.name == "nt" else 0
        self.n = 0
        self.p = subprocess.Popen(
            command + ["-stay_open", "True", "-@", "-"], stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, creationflags=flags)

    @staticmethod
    def value(v):
        """Text for a tag, for use with -E: one line per argument, so breaks become entities."""
        return str(v).replace("&", "&amp;").replace("\r\n", "\n").replace("\r", "\n").replace("\n", "&#10;")

    def run(self, args):
        self.n += 1
        lines = ["-charset", "filename=utf8", "-charset", "iptc=utf8"] + list(args)
        data = "\n".join(lines) + f"\n-execute{self.n}\n"
        self.p.stdin.write(data.encode("utf-8"))
        self.p.stdin.flush()
        mark, out = f"{{ready{self.n}}}".encode(), []
        while True:
            line = self.p.stdout.readline()
            if not line:
                raise RestoreError("ExifTool stopped unexpectedly: " +
                                   b"".join(out).decode("utf-8", "replace")[-400:])
            if line.strip().endswith(mark):
                rest = line.strip()[:-len(mark)]
                if rest:
                    out.append(rest)
                return b"".join(out).decode("utf-8", "replace")
            out.append(line)

    READ = ["-DateTimeOriginal", "-CreateDate", "-CreationDate", "-GPSLatitude", "-GPSLongitude",
            "-ImageDescription", "-Description", "-Caption-Abstract", "-TagsList",
            "-HierarchicalSubject", "-Subject", "-Keywords", "-PersonInImage"]

    def read(self, path):
        text = self.run(["-j", "-n", "-q", "-q", "-api", "QuickTimeUTC=1"] + self.READ + [str(path)])
        start, end = text.find("[{"), text.rfind("}]")
        if start < 0 or end < 0:
            return {}
        try:
            return json.loads(text[start:end + 2])[0]
        except ValueError:
            return {}

    def close(self):
        try:
            self.p.stdin.write(b"-stay_open\nFalse\n")
            self.p.stdin.flush()
            self.p.stdin.close()
            self.p.wait(10)
        except Exception:
            self.p.kill()
            self.p.wait()
            try:
                self.p.stdin.close()
            except OSError:
                pass            # it had already stopped, e.g. after Ctrl+C
        finally:
            self.p.stdout.close()


# --------------------------------------------------------------------------
# Sources
# --------------------------------------------------------------------------
@dataclass
class Entry:
    """One file, either on disk or inside a zip."""
    container: str          # zip path, or root folder
    path: str               # path inside the container, with /
    size: int
    zipped: bool
    crc: int = 0
    mtime: float = 0.0
    sha: str = ""
    owner: int = 0          # which of the person's folders it came from
    rel: str = ""           # where it belongs under that folder (differs from path inside a zip)
    export: str = ""        # which Takeout export it belongs to

    @property
    def name(self):
        return PurePosixPath(self.path).name

    @property
    def folder(self):
        return PurePosixPath(self.path).parent.name

    @property
    def ext(self):
        return PurePosixPath(self.path).suffix.lower()

    @property
    def where(self):
        return f"{self.container}!{self.path}" if self.zipped else str(Path(self.container) / self.path)


class Reader:
    """Opens entries; keeps one handle per zip per thread."""

    def __init__(self):
        self.local = threading.local()
        self.all, self.lock = [], threading.Lock()

    def open(self, e):
        if not e.zipped:
            return open(Path(e.container) / e.path, "rb")
        zips = self.local.__dict__.setdefault("zips", {})
        if e.container not in zips:
            zips[e.container] = zipfile.ZipFile(e.container)
            with self.lock:
                self.all.append(zips[e.container])
        return zips[e.container].open(e.path)

    def close(self):
        for z in self.all:
            z.close()


@dataclass
class Meta:
    """What Google knows about a photo."""
    ts: float = None
    lat: float = None
    lon: float = None
    alt: float = None
    description: str = ""
    people: list = field(default_factory=list)
    albums: list = field(default_factory=list)
    trashed: bool = False
    favorite: bool = False
    archived: bool = False

    def merge(self, o):
        if self.ts is None:
            self.ts = o.ts
        if self.lat is None:
            self.lat, self.lon, self.alt = o.lat, o.lon, o.alt
        self.description = self.description or o.description
        for a, b in ((self.people, o.people), (self.albums, o.albums)):
            a.extend(x for x in b if x not in a)
        self.trashed = self.trashed and o.trashed
        self.favorite = self.favorite or o.favorite
        self.archived = self.archived or o.archived


def google_root(parts):
    """Position of the Google Photos folder in a path, and whether a Takeout folder holds it."""
    for n, x in enumerate(parts):
        if n and parts[n - 1].lower().startswith("takeout") and PHOTOS_ROOT.search(x):
            return n, True
        if PHOTOS_EXACT.match(x):
            return n, False
    return None, False


def is_details(d):
    return isinstance(d, dict) and "photoTakenTime" in d


def parse_json(d):
    m = Meta()
    try:        # creationTime is only the upload date, so it is not used
        m.ts = float(d["photoTakenTime"]["timestamp"])
    except (KeyError, TypeError, ValueError):
        pass
    for key in ("geoData", "geoDataExif"):
        g = d.get(key) or {}
        try:
            lat, lon = float(g["latitude"]), float(g["longitude"])
        except (KeyError, TypeError, ValueError):
            continue
        if (lat or lon) and abs(lat) <= 90 and abs(lon) <= 180:    # 0,0 means "unknown"
            m.lat, m.lon, m.alt = lat, lon, float(g.get("altitude") or 0) or None
            break
    m.description = str(d.get("description") or "").strip()
    for p in d.get("people") or []:
        n = str((p or {}).get("name") or "").strip()
        if n and n not in m.people:
            m.people.append(n)
    m.trashed, m.favorite, m.archived = (bool(d.get(k)) for k in ("trashed", "favorited", "archived"))
    return m


# --------------------------------------------------------------------------
# Matching a Takeout photo to its JSON
# --------------------------------------------------------------------------
def split_counter(text):
    m = COUNTER.match(text)
    return (m.group(1), m.group(2)) if m else (text, "")


class FolderIndex:
    """Finds the JSON for a media file among the JSON files of one folder.

    Google's names are irregular:
      IMG_1.jpg              IMG_1.jpg.json / IMG_1.jpg.supplemental-metadata.json
      IMG_3(1).jpg           IMG_3.jpg(1).json / IMG_3.jpg.supplemental-metadata(1).json
      long names             the JSON name is cut off at 46 characters
      IMG_1-edited.jpg       uses the JSON of IMG_1.jpg
      IMG_1.MP4 (live photo) uses the JSON of IMG_1.HEIC
    """

    def __init__(self):
        self.keys = {}
        self.titles = defaultdict(list)
        self.stems = defaultdict(list)

    def add(self, json_name, data):
        raw = json_name[:-5]
        base, n = split_counter(raw)
        self.keys.setdefault((raw, ""), data)
        self.keys.setdefault((base, n), data)
        head, dot, tail = base.rpartition(".")
        if dot and SUPPLEMENTAL.startswith(tail):
            self.keys.setdefault((head, n), data)
            base = head
        p = PurePosixPath(base)
        if p.suffix.lower() in MEDIA_EXTS:
            self.stems[(p.stem, n)].append(data)
        if data.get("title"):
            self.titles[str(data["title"])].append(data)

    def find(self, name):
        p = PurePosixPath(name)
        stem, n = split_counter(p.stem)
        tries = [(name, ""), (stem + p.suffix, n)]
        plain = stem
        for s in EDITED_SUFFIXES:
            if stem.lower().endswith(s):
                plain = stem[:-len(s)]
                tries += [(plain + p.suffix, n)]
        for key in tries:
            if key in self.keys:
                return self.keys[key]
        same = self.stems.get((plain, n), [])
        if len(same) == 1:
            return same[0]
        # Names cut short by Google. Only accept an unambiguous answer.
        full = plain + p.suffix
        cut = {id(d): d for (base, k), d in self.keys.items()
               if k == n and len(base) >= 40 and full.startswith(base)}
        if len(cut) == 1:
            return next(iter(cut.values()))
        if not n and len(self.titles.get(name, [])) == 1:
            return self.titles[name][0]
        return None


# --------------------------------------------------------------------------
# Names
# --------------------------------------------------------------------------
def safe_part(s):
    """A folder or file name that is valid on Windows, Linux and macOS."""
    s = re.sub(r'[<>:"/\\|?*\x00-\x1f]', "_", s).rstrip(". ")
    if len(s) > 150:
        p = PurePosixPath(s)
        s = p.stem[:150 - len(p.suffix)] + p.suffix
    if re.match(r"^(con|prn|aux|nul|com\d|lpt\d)(\.|$)", s, re.I):
        s = "_" + s
    return s or "_"


class Names:
    """Hands out unique output paths, ignoring case as Windows does."""

    def __init__(self):
        self.used = {REPORT_DIR}

    def take(self, parts):
        parts = [safe_part(p) for p in parts]
        p = PurePosixPath(parts[-1])
        i, name = 1, parts[-1]
        while "/".join(parts[:-1] + [name]).casefold() in self.used:
            i += 1
            name = f"{p.stem} ({i}){p.suffix}"
        dest = "/".join(parts[:-1] + [name])
        self.used.add(dest.casefold())
        return dest


@dataclass
class Item:
    dest: str
    entry: Entry
    origin: str             # both | own | takeout
    meta: Meta = None
    sidecar: Entry = None   # an existing .xmp next to the person's own file
    twin: str = ""          # where the same photo is in Takeout


# --------------------------------------------------------------------------
# Engine
# --------------------------------------------------------------------------
class Engine:
    """plan() works out what to do; run() does it. progress(stage, done, total)."""

    def __init__(self, takeout, out, own=(), exiftool=None, tz=None, people=True, albums=True,
                 similar=True, include_trashed=False, workers=None, allow_missing=False, log=print, progress=None, cancel=None):
        self.takeout = [Path(t).resolve() for t in takeout]
        self.own = [Path(o).resolve() for o in own]
        self.out = Path(out).resolve()
        self.report = self.out / REPORT_DIR
        self.command = find_exiftool(exiftool)
        self.people, self.albums = people, albums
        self.similar, self.include_trashed = similar, include_trashed
        self.allow_missing, self.gaps, self.unnumbered = allow_missing, [], []
        self.workers = workers or min(8, os.cpu_count() or 2)
        self.log, self.progress = log, progress or (lambda *a: None)
        self.cancel = cancel or threading.Event()
        self.reader = Reader()
        self.items, self.rows = [], defaultdict(list)
        self.stats = Counter()
        self.lock = threading.Lock()
        self.tz = None
        if tz:
            try:
                from zoneinfo import ZoneInfo
                self.tz = ZoneInfo(tz)
            except Exception:
                raise RestoreError(f"Unknown time zone: {tz} (example: America/New_York)")

    def check(self):
        if self.cancel.is_set():
            raise Cancelled()

    def pool(self, stage, func, work):
        """Run func over work in threads, with progress and cancel."""
        done, total = 0, len(work)
        self.progress(stage, 0, total)
        with ThreadPoolExecutor(self.workers) as ex:
            def one(x):
                self.check()
                return func(x)
            try:
                for r in ex.map(one, work):
                    done += 1
                    self.progress(stage, done, total)
                    yield r
            except BaseException:
                ex.shutdown(wait=True, cancel_futures=True)
                raise

    # ---- scanning ----
    def check_paths(self):
        if not self.takeout and not self.own:
            raise RestoreError("Choose the folder that holds your Takeout zips, or your own photo folders.")
        for p in self.takeout + self.own:
            if not p.exists():
                raise RestoreError(f"Not found: {p}")
        for p in self.own:
            if not p.is_dir():
                raise RestoreError(f"Not a folder: {p}")
        for p in self.takeout + self.own:
            if p == self.out or p in self.out.parents or self.out in p.parents:
                raise RestoreError(f"The output folder and {p} must not be inside each other.")
        for i, a in enumerate(self.own):
            for b in self.own[i + 1:]:
                if a == b or a in b.parents or b in a.parents:
                    raise RestoreError(f"These folders overlap: {a} and {b}")
        for a in self.own:
            for b in self.takeout:
                if a == b or (b in a.parents and b.is_dir()):
                    raise RestoreError(f"{a} is also your Takeout folder. Give it only as one of your own folders; "
                                       "Takeout zips in there are found automatically.")

    def walk(self, root, owner=0, skip=()):
        def fail(e):
            raise RestoreError(f"Cannot read a folder: {e}")
        for d, dirs, files in os.walk(root, onerror=fail):
            self.check()
            dirs[:] = sorted(x for x in dirs if x not in ("@eaDir", ".Trash", "$RECYCLE.BIN", ".git", "__MACOSX")
                             and not (skip and (Path(d) / x) in skip))
            for f in sorted(files):
                p = Path(d) / f
                if f.startswith("._") or p in skip or not p.is_file():
                    continue
                st = p.stat()
                yield Entry(str(root), p.relative_to(root).as_posix(), st.st_size, False,
                            mtime=st.st_mtime, owner=owner)

    def scan_takeout(self):
        zips, entries = [], []
        for t in self.takeout:
            if t.is_file():
                zips.append(t)
                continue
            for e in self.walk(t):
                low = e.name.lower()
                if low.endswith(".zip"):
                    zips.append(t / e.path)
                elif low.endswith((".tgz", ".tar.gz")):
                    raise RestoreError(f"{e.name}: .tgz exports are not supported. Extract it first, "
                                       "or export again as .zip.")
                else:
                    e.export = str(t)
                    entries.append(e)
        for z in zips:
            self.check()
            try:
                entries += self.list_zip(z, self.export_of(z))
            except (zipfile.BadZipFile, OSError) as err:
                raise RestoreError(f"{z.name} is damaged or incomplete ({err}). Download it again.")
        inside = [e for e in entries if any(PHOTOS_ROOT.search(x) for x in PurePosixPath(e.path).parts[:-1])]
        entries = inside or entries
        self.log(f"Takeout: {len(zips)} zip(s), {len(entries)} files")
        return zips, entries

    @staticmethod
    def export_of(z):
        """Numbered parts belong together; any other zip stands on its own."""
        m = NUMBERED.match(z.name)
        return m.group(1).lower() if m else str(z)

    def list_zip(self, z, export="", owner=0):
        found = []
        with zipfile.ZipFile(z) as f:
            for i in f.infolist():
                parts = PurePosixPath(i.filename).parts
                if i.is_dir() or not parts or "__MACOSX" in parts or parts[-1].startswith("._"):
                    continue
                e = Entry(str(z), i.filename, i.file_size, True, crc=i.CRC, owner=owner, export=export)
                try:
                    e.mtime = time.mktime(i.date_time + (0, 0, -1))
                except (ValueError, OverflowError):
                    pass
                if i.flag_bits & 1:
                    self.left_out(e, "password-protected zip", media_only=True)
                elif i.compress_type not in (0, 8, 12, 14):
                    self.left_out(e, "zip uses a compression this tool cannot read; extract it by hand", media_only=True)
                else:
                    found.append(e)
        return found

    def left_out(self, e, reason, media_only=False):
        if media_only and e.ext not in MEDIA_EXTS:
            return
        self.stats["photos_not_read" if e.ext in MEDIA_EXTS else "own_not_photos"] += 1
        self.rows["not_copied"].append({"file": e.where, "reason": reason})

    def scan_own(self):
        """Read the person's folders, open the zips in them, and pick out any Takeout material."""
        own, details, xmps, found, zips = [], [], {}, [], []
        opened = archives = 0
        for i, root in enumerate(self.own):
            loose = []
            for e in self.walk(root, i, set(self.takeout)):
                e.rel = e.path
                low = e.name.lower()
                if low.endswith(".zip"):
                    z = root / e.path
                    try:
                        inside = self.list_zip(z, self.export_of(z), i)
                    except (zipfile.BadZipFile, OSError) as err:
                        self.warn(f"{e.where} is damaged or not really a zip, so it was not read: {err}")
                        self.left_out(e, "damaged zip")
                        continue
                    opened += 1
                    if any(google_root(PurePosixPath(x.path).parts[:-1])[0] is not None for x in inside) or \
                            NUMBERED.match(z.name):
                        # A Takeout zip can also hold other Google products; those count as the person's own files.
                        zips.append(z)
                    base = PurePosixPath(e.path).with_suffix("")
                    for x in inside:
                        p = PurePosixPath(x.path)
                        if google_root(p.parts[:-1])[0] is not None:
                            found.append(x)
                            continue
                        parts = p.parts[1:] if len(p.parts) > 1 and p.parts[0].casefold() == base.name.casefold() else p.parts
                        x.rel = str(base.joinpath(*[y for y in parts if y not in ("/", "..")]))
                        loose.append(x)
                else:
                    loose.append(e)
            # An unpacked Takeout: "Takeout/Google Photos", or "Google Photos" that holds Google's JSON files.
            def root_of(x):
                parts = PurePosixPath(x.path).parts
                n, sure = google_root(parts[:-1])
                return (None, False) if n is None or x.zipped else ("/".join(parts[:n + 1]), sure)
            sure = set()
            for x in loose:
                g, known = root_of(x)
                if g is not None and g not in sure and (known or (x.ext == ".json" and self.peek(x))):
                    sure.add(g)
            for x in loose:
                g, _ = root_of(x)
                if g in sure:
                    x.export = f"{x.container}/{g}"
                    found.append(x)
                elif x.ext in MEDIA_EXTS:
                    own.append(x)
                elif x.ext == ".json":
                    details.append(x)
                elif x.ext == ".xmp":
                    xmps[(i, x.rel.casefold())] = x
                elif x.ext == ".zip":
                    self.warn(f"A zip inside a zip was not read: {x.where}")
                    self.left_out(x, "zip inside a zip")
                elif x.name.lower().endswith(OTHER_ARCHIVES):
                    archives += 1
                    self.left_out(x, "archive was not opened (only .zip is supported)")
                else:
                    self.left_out(x, "not a photo or video")
        if archives:
            self.warn(f"{archives} archive(s) that are not .zip were not opened. They are listed in not_copied.csv.")
        if self.stats["photos_not_read"]:
            self.warn(f"{self.stats['photos_not_read']} photos or videos inside zips could not be read. "
                      "They are listed in not_copied.csv.")
        if self.own:
            self.log(f"Your folders: {opened} zip(s) opened, {len(own)} photos and videos")
        if found:
            self.log(f"Takeout material found in your folders: {len(zips)} zip(s), {len(found)} files")
        return own, details, xmps, zips, found

    def peek(self, e):
        try:
            with self.reader.open(e) as f:
                return is_details(json.loads(f.read().decode("utf-8-sig")))
        except Exception:
            return False

    def missing_parts(self, zips, must):
        """Gaps stop a real run only for exports in the Takeout folder, not for old strays in a pile."""
        groups = defaultdict(set)
        for z in zips:
            m = NUMBERED.match(z.name)
            if m:
                groups[m.group(1)].add(int(m.group(2)))
            else:
                self.unnumbered.append(str(z))
        required = {m.group(1) for m in (NUMBERED.match(z.name) for z in must) if m}
        for g, nums in groups.items():
            gap = sorted(set(range(1, max(nums) + 1)) - nums)
            self.log(f"{g}: found part(s) {', '.join(f'{x:03d}' for x in sorted(nums))}. "
                     "Check that the last one is also the last in Google's download list.")
            if gap:
                if g in required:
                    self.gaps += [f"{x:03d}" for x in gap]
                self.warn(f"{g}: part(s) {', '.join(f'{x:03d}' for x in gap)} missing. "
                          "Photos or their details in those parts will be left out.")

    def warn(self, msg):
        self.stats["warnings"] += 1
        self.rows["warnings"].append({"warning": msg})
        self.log("WARNING: " + msg)

    def load_details(self, jsons, stage, key):
        """Index JSON files by folder. Returns photo details and album titles."""
        folders, album = defaultdict(FolderIndex), {}

        def load(e):
            try:
                with self.reader.open(e) as f:
                    return e, json.loads(f.read().decode("utf-8-sig"))
            except Exception as err:
                return e, err
        for e, d in self.pool(stage, load, jsons):
            if isinstance(d, Exception):
                if e.export:
                    self.warn(f"Cannot read {e.where}: {d}")
                else:
                    self.left_out(e, "not a photo or video")
            elif isinstance(d, dict) and ("photoTakenTime" in d or (e.export and "creationTime" in d)):
                folders[key(e)].add(e.name, d)
            elif e.export:
                if isinstance(d, dict) and d.get("title"):
                    album[key(e)] = str(d["title"]).strip()
            else:
                self.left_out(e, "not a photo or video")
        return folders, album

    def read_takeout(self, entries):
        """Pair every Takeout photo with its details. JSON may sit in another part of the same export."""
        def key(e):
            return e.export, e.folder
        folders, album = self.load_details([e for e in entries if e.ext == ".json"], "Reading Takeout details", key)
        others = defaultdict(list)
        for (export, folder), index in folders.items():
            others[folder].append((export, index))
        photos = []
        for e in entries:
            if e.ext not in MEDIA_EXTS:
                continue
            d = folders[key(e)].find(e.name) if key(e) in folders else None
            if d is None:
                # Another export may have them, but only trust a single clear answer.
                hits = [(x, h) for x, h in ((x, n.find(e.name)) for x, n in others.get(e.folder, ()) if x != e.export) if h]
                if hits and len({str((h.get("photoTakenTime") or {}).get("timestamp")) for _, h in hits}) == 1:
                    d = hits[0][1]
                    self.stats["borrowed_details"] += 1
                    self.rows["borrowed_details"].append({"file": e.where, "details_from": hits[0][0]})
            m = parse_json(d) if d else Meta()
            if d is None:
                self.stats["takeout_without_details"] += 1
                self.rows["no_takeout_details"].append({"file": e.where})
            if m.trashed and not self.include_trashed:
                self.stats["skipped_trashed"] += 1
                continue
            title = album.get(key(e))
            if title and not YEAR_FOLDER.match(e.folder) and not YEAR_FOLDER.match(title):
                m.albums.append(title)
            photos.append((e, m))
        self.stats["takeout_files"] = len(photos)
        return photos

    def hash_shared(self, entries):
        """Only files that share a size with another file need to be read and hashed."""
        sizes = Counter(e.size for e in entries)
        work = [e for e in entries if sizes[e.size] > 1]

        def digest(e):
            h = hashlib.sha256()
            try:
                with self.reader.open(e) as f:
                    for block in iter(lambda: f.read(1 << 20), b""):
                        self.check()
                        h.update(block)
            except Cancelled:
                raise
            except Exception as err:
                return e, None, err
            return e, h.hexdigest(), None
        for e, sha, err in self.pool("Comparing files", digest, work):
            if err:
                self.warn(f"Cannot read {e.where}: {err}")
            else:
                e.sha = sha

    # ---- planning ----
    def plan(self):
        self.check_paths()
        self.prepare_output()
        zips, entries = self.scan_takeout()
        own, details, xmps, more_zips, found = self.scan_own()
        self.missing_parts(zips + more_zips, zips)
        takeout = self.read_takeout(entries + found)

        def beside(e):
            return e.owner, PurePosixPath(e.rel).parent.as_posix().casefold()
        local, _ = self.load_details(details, "Reading details in your folders", beside)
        self.stats["own_files"] = len(own)
        if not takeout and not own:
            raise RestoreError("No photos or videos were found.")
        self.hash_shared([e for e, _ in takeout] + own)

        def key(e):
            return e.sha or (e.container, e.path)
        groups = {}
        for e, m in takeout:
            if key(e) in groups:
                groups[key(e)][1].merge(m)
                self.stats["takeout_duplicates"] += 1
            else:
                groups[key(e)] = (e, m)

        if self.unnumbered:
            where = defaultdict(set)
            for e, _ in takeout:
                where[key(e)].add(e.container)
            for z in self.unnumbered:
                inside = [e for e, _ in takeout if e.container == z]
                again = sum(len(where[key(e)]) > 1 for e in inside)
                self.log(f"Not a numbered part: {Path(z).name}: {len(inside)} photos and videos, "
                         f"{again} of them also in another zip")
        if not self.own:
            self.log("NOTE: none of your own folders were included, so only Google's file names are used.")

        names, mine = Names(), defaultdict(list)
        for e in own:
            parts = list(PurePosixPath(e.rel).parts)
            if len(self.own) > 1:
                parts.insert(0, self.root_label(e.owner))
            hit = groups.get(e.sha) if e.sha else None
            dest = names.take(parts)
            side = xmps.get((e.owner, (e.rel + ".xmp").casefold())) or \
                xmps.get((e.owner, str(PurePosixPath(e.rel).with_suffix(".xmp")).casefold()))
            meta = None
            if hit:
                meta = Meta()
                meta.merge(hit[1])
            d = local[beside(e)].find(e.name) if beside(e) in local else None
            if d:               # Google's JSON was lying next to the person's own file
                near = parse_json(d)
                self.stats["own_with_details"] += not hit
                if meta:
                    meta.merge(near)
                else:
                    meta = near
            self.items.append(Item(dest, e, "both" if hit else "own", meta, side, hit[0].where if hit else ""))
            self.stats["matched" if hit else "own_only"] += 1
            if e.sha:
                mine[e.sha].append(dest)
        for k, (e, m) in groups.items():
            if k in mine:
                continue
            folder = sorted(m.albums)[0] if m.albums else e.folder or "Unsorted"
            self.items.append(Item(names.take(["Google Photos", folder, e.name]), e, "takeout", m))
            self.stats["takeout_only"] += 1
        for sha, dests in mine.items():
            if len(dests) > 1:
                self.stats["own_duplicate_sets"] += 1
                self.rows["own_duplicates"] += [{"set": sha[:12], "file": d} for d in dests]
        for i in self.items:
            if i.meta:
                self.stats["favorites"] += i.meta.favorite
                self.stats["archived"] += i.meta.archived
        if self.similar and own:
            self.find_similar()
        self.stats["output_files"] = len(self.items)
        self.need = sum(i.entry.size for i in self.items)
        self.write_plan()
        return self.items

    def root_label(self, i):
        name = self.own[i].name or "Photos"
        same = [j for j, r in enumerate(self.own) if (r.name or "Photos").casefold() == name.casefold()]
        return name if len(same) == 1 else f"{name} ({same.index(i) + 1})"

    def find_similar(self):
        """Report (never act on) pictures that look alike but are different files."""
        try:
            from PIL import Image
        except ImportError:
            self.warn("Pillow is not installed, so resized or recompressed copies were not looked for.")
            return
        try:
            import pillow_heif
            pillow_heif.register_heif_opener()
            heif = True
        except Exception:           # missing, or installed but unable to load
            heif = False
        import warnings
        warnings.simplefilter("ignore")
        mine = [i for i in self.items if i.origin == "own" and i.entry.ext in SIMILAR_EXTS]
        theirs = [i for i in self.items if i.origin == "takeout" and i.entry.ext in SIMILAR_EXTS]
        if not mine or not theirs:
            return
        from PIL import ImageOps
        failed = Counter()

        def dhash(i):
            if i.entry.ext in (".heic", ".heif") and not heif:
                failed["heic"] += 1
                return i, None, 0
            try:
                with self.reader.open(i.entry) as f, Image.open(f) as im:
                    size = im.size
                    im.draft("L", (64, 64))
                    im = ImageOps.exif_transpose(im).convert("L")
                    im = im.resize((9, 8), Image.Resampling.BOX)
                    px = list(im.tobytes())
            except Exception:
                failed["other"] += 1
                return i, None, 0
            bits = 0
            for r in range(8):
                for c in range(8):
                    bits = bits << 1 | (px[r * 9 + c] > px[r * 9 + c + 1])
            # Flat pictures (blank scans, screenshots) all look the same; leave them out.
            return i, (bits if 8 <= bin(bits).count("1") <= 56 else None), size

        buckets, sizes, hashes = defaultdict(list), {}, {}
        for i, h, size in self.pool("Looking for look-alikes", dhash, theirs + mine):
            sizes[i.dest], hashes[i.dest] = size, h
            if h is None or i.origin != "takeout":
                continue
            for b in range(8):
                buckets[(b, h >> (b * 8) & 255)].append(i)
        for i in mine:
            h, seen = hashes.get(i.dest), {}
            if h is None:
                continue
            for b in range(8):
                for t in buckets.get((b, h >> (b * 8) & 255), ()):
                    d = bin(h ^ hashes[t.dest]).count("1")
                    if d <= SIMILAR_BITS:
                        seen[t.dest] = (d, t)
            for d, t in sorted(seen.values(), key=lambda x: (x[0], x[1].dest))[:5]:
                a, b = sizes[i.dest], sizes[t.dest]
                self.rows["look_alikes"].append({
                    "your_file": i.dest, "your_pixels": f"{a[0]}x{a[1]}", "your_bytes": i.entry.size,
                    "takeout_file": t.dest, "takeout_pixels": f"{b[0]}x{b[1]}", "takeout_bytes": t.entry.size,
                    "google_date_utc": self.utc(t.meta.ts), "google_lat": t.meta.lat, "google_lon": t.meta.lon,
                    "difference": d})
            self.stats["look_alikes"] += bool(seen)
        if failed["heic"]:
            self.warn(f"{failed['heic']} HEIC photos were not checked for look-alikes (pillow-heif is not installed).")
        if failed["other"]:
            self.warn(f"{failed['other']} pictures could not be opened for the look-alike check.")

    @staticmethod
    def utc(ts):
        return (EPOCH + timedelta(seconds=ts)).strftime("%Y-%m-%d %H:%M:%S") if ts is not None else ""

    # ---- output folder, reports, resume ----
    def prepare_output(self):
        if self.out.exists() and any(self.out.iterdir()) and not (self.report / "run.json").is_file():
            raise RestoreError(f"The output folder is not empty: {self.out}")
        self.report.mkdir(parents=True, exist_ok=True)
        if not (self.report / "run.json").is_file():
            self.save_run({"version": __version__, "fingerprint": None})

    def save_run(self, d):
        tmp = self.report / "run.json.tmp"
        tmp.write_text(json.dumps(d, indent=2), encoding="utf-8")
        tmp.replace(self.report / "run.json")

    def fingerprint(self):
        h = hashlib.sha256(repr((__version__, self.people, self.albums, str(self.tz))).encode())
        for i in sorted(self.items, key=lambda x: x.dest):
            m = i.meta
            h.update(repr((i.dest, i.entry.where, i.entry.size, i.entry.crc, i.entry.mtime, i.sidecar and i.sidecar.where,
                           m and (m.ts, m.lat, m.lon, m.description, m.people, m.albums))).encode())
        return h.hexdigest()

    def write_csv(self, name, rows):
        path = self.report / f"{name}.csv"
        if not rows:
            path.unlink(missing_ok=True)
            return
        with open(path, "w", newline="", encoding="utf-8-sig") as f:
            w = csv.DictWriter(f, fieldnames=list(rows[0]))
            w.writeheader()
            w.writerows(rows)

    def write_plan(self):
        self.write_csv("plan", [{
            "output": i.dest, "from": {"both": "your folder + Google details", "own": "your folder" + (" + Google details beside it" if i.meta else ""),
                                       "takeout": "Takeout"}[i.origin],
            "source": i.entry.where, "same_photo_in_takeout": i.twin,
            "google_date_utc": self.utc(i.meta.ts) if i.meta else "",
            "google_albums": "; ".join(i.meta.albums) if i.meta else "",
            "favorite": "yes" if i.meta and i.meta.favorite else "",
            "archived": "yes" if i.meta and i.meta.archived else ""} for i in self.items])
        self.write_reports()

    def write_reports(self):
        for n in ("warnings", "no_takeout_details", "not_copied", "own_duplicates", "look_alikes",
                  "kept_yours", "sidecars", "borrowed_details", "failed"):
            self.write_csv(n, self.rows[n])

    # ---- doing it ----
    def run(self):
        if self.gaps and not self.allow_missing:
            raise RestoreError(f"Takeout part(s) {', '.join(self.gaps)} are missing, so nothing was copied. Add them "
                               "to the Takeout folder first. To go ahead without them, use --allow-missing "
                               "(build.ps1: -AllowMissing).")
        fp = self.fingerprint()
        saved = json.loads((self.report / "run.json").read_text(encoding="utf-8"))
        manifest, done = self.report / "done.jsonl", {}
        if saved.get("fingerprint") not in (None, fp):
            raise RestoreError("This output folder belongs to an earlier run with different photos or settings. "
                               "Choose an empty folder.")
        if manifest.is_file():
            for line in manifest.read_text(encoding="utf-8").splitlines():
                try:
                    r = json.loads(line)
                    done[r["dest"]] = r
                except ValueError:
                    pass            # a line cut short by a crash; that file is simply redone
        todo = []
        for i in self.items:
            r, p = done.get(i.dest), self.out / i.dest
            if r and p.is_file() and p.stat().st_size == r["size"]:
                self.stats["already_done"] += 1
            else:
                todo.append(i)
        need, disk = sum(i.entry.size for i in todo), disk_status(self.out)
        if need * 1.02 > disk["free"]:
            raise RestoreError(f"Not enough space: {human(need)} needed, {human(disk['free'])} free on the "
                               "output drive. Nothing was copied.")
        if (disk["free"] - need) / disk["total"] <= LOW_SPACE:
            self.warn(f"The output drive will be left with {human(disk['free'] - need)} free (10% or less).")
        self.save_run({"version": __version__, "fingerprint": fp})

        local, tools = threading.local(), []

        def work(i):
            try:
                if not hasattr(local, "et"):
                    local.et = ExifTool(self.command)
                    with self.lock:
                        tools.append(local.et)
                return i, self.one(i, local.et), None
            except Cancelled:
                raise
            except Exception as err:
                et = getattr(local, "et", None)
                if et and et.p.poll() is not None:
                    del local.et        # restart ExifTool for the next photo
                return i, None, err
        try:
            with open(manifest, "a", encoding="utf-8") as mf:
                for i, how, err in self.pool("Saving photos", work, todo):
                    if err is not None:
                        self.stats["failed"] += 1
                        self.rows["failed"].append({"output": i.dest, "source": i.entry.where, "error": str(err)})
                        self.log(f"FAILED: {i.entry.where}: {err}")
                        continue
                    self.stats[how] += 1
                    mf.write(json.dumps({"dest": i.dest, "size": (self.out / i.dest).stat().st_size,
                                         "how": how}, ensure_ascii=False) + "\n")
                    mf.flush()
        finally:
            for t in tools:
                t.close()
            self.write_reports()
        self.write_summary()
        return self.stats

    def one(self, i, et):
        dest = self.out / i.dest
        dest.parent.mkdir(parents=True, exist_ok=True)
        # Keep the real extension last, so ExifTool never sees a half-finished file.
        part = dest.with_name(dest.name + ".gpr-part")
        side = dest.with_name(dest.name + ".xmp")
        size = 0
        try:
            with self.reader.open(i.entry) as src, open(part, "wb") as dst:
                for block in iter(lambda: src.read(1 << 20), b""):
                    self.check()
                    dst.write(block)
                    size += len(block)
            if size != i.entry.size:
                raise OSError(f"copied {size} bytes, expected {i.entry.size}")
            part.replace(dest)
        finally:
            part.unlink(missing_ok=True)
        side.unlink(missing_ok=True)
        if i.sidecar:
            with self.reader.open(i.sidecar) as src, open(side, "wb") as dst:
                shutil.copyfileobj(src, dst)
        how = "copied"
        if i.meta:
            how = self.apply(i, dest, side, et)
        when = i.meta.ts if i.meta and i.meta.ts is not None else i.entry.mtime
        if when:
            try:
                os.utime(dest, (when, when))
            except (OSError, OverflowError, ValueError):
                pass
        return how

    def missing(self, i, dest, side, et):
        """Compare what is in the file with what Google knows; return only the gaps."""
        have = et.read(dest)
        if side.exists():
            have.update(et.read(side))
        m, gaps = i.meta, {}

        def text(*tags):
            for t in tags:
                v = str(have.get(t) or "").strip()
                if v:
                    return v
            return ""
        date = next((d for d in (text("DateTimeOriginal"), text("CreationDate"), text("CreateDate"))
                     if d and not d.startswith("0000")
                     # An empty date in a video counts from 1904; older ExifTool shows it as real.
                     and not (dest.suffix.lower() in VIDEO_EXTS and d[:4] <= "1904")), "")
        if m.ts is not None:
            if not date:
                gaps["ts"] = m.ts
            else:
                self.compare_date(i, date)
        try:
            located = bool(float(have.get("GPSLatitude") or 0) or float(have.get("GPSLongitude") or 0))
        except (TypeError, ValueError):
            located = False
        if m.lat is not None:
            if not located:
                gaps["gps"] = (m.lat, m.lon, m.alt)
            elif abs(float(have["GPSLatitude"]) - m.lat) > 0.01 or \
                    abs((float(have["GPSLongitude"]) - m.lon + 180) % 360 - 180) > 0.01:
                self.kept(i, "location", f"{have['GPSLatitude']}, {have['GPSLongitude']}", f"{m.lat}, {m.lon}")
        desc = text("ImageDescription", "Description", "Caption-Abstract")
        if m.description:
            if not desc:
                gaps["description"] = m.description
            elif desc != m.description.replace("\r\n", "\n").replace("\r", "\n"):
                self.kept(i, "description", desc, m.description)

        def many(tag):
            v = have.get(tag) or []
            return [str(x) for x in (v if isinstance(v, list) else [v])]
        new = [f"People/{p.replace('/', '-')}" for p in m.people] if self.people else []
        new += [f"Albums/{a.replace('/', '-')}" for a in m.albums] if self.albums else []
        current = many("TagsList")
        # Immich ignores Keywords once TagsList exists, so carry existing keywords over.
        base = current or [t.replace("|", "/") for t in many("HierarchicalSubject")] or \
            many("Keywords") or many("Subject")
        if [t for t in new if t not in base]:
            gaps["tags"] = [t for t in dict.fromkeys(base + new) if t not in current]
        if self.people:
            who = [p for p in m.people if p not in many("PersonInImage")]
            if who:
                gaps["people"] = who
        return gaps

    def compare_date(self, i, date):
        m = re.match(r"(\d{4}):(\d\d):(\d\d)[ T](\d\d):(\d\d)", date)
        if not m:
            return
        try:
            mine = datetime(*map(int, m.groups()), tzinfo=timezone.utc)
        except ValueError:
            return
        # Cameras rarely store a time zone, so anything within a day may be the same moment.
        if abs((mine - (EPOCH + timedelta(seconds=i.meta.ts))).total_seconds()) > 26 * 3600:
            self.kept(i, "date", date, self.utc(i.meta.ts) + " UTC")

    def kept(self, i, what, mine, google):
        with self.lock:
            self.stats["kept_yours"] += 1
            self.rows["kept_yours"].append({"file": i.dest, "what": what, "in_file": mine, "google": google})

    def local_time(self, ts):
        t = EPOCH + timedelta(seconds=int(ts))
        try:
            t = t.astimezone(self.tz)
        except (OSError, OverflowError, ValueError):
            pass
        off = t.strftime("%z")
        return t.strftime("%Y:%m:%d %H:%M:%S"), f"{off[:3]}:{off[3:5]}"

    def args(self, gaps, kind):
        a = []
        if "ts" in gaps:
            when, off = self.local_time(gaps["ts"])
            if kind == "exif":
                a += [f"-ExifIFD:DateTimeOriginal={when}", f"-ExifIFD:CreateDate={when}",
                      f"-ExifIFD:OffsetTimeOriginal={off}", f"-ExifIFD:OffsetTimeDigitized={off}"]
            elif kind == "qt":
                a += [f"-{t}={when}{off}" for t in ("QuickTime:CreateDate", "QuickTime:ModifyDate",
                                                    "Track1:TrackCreateDate", "Track1:MediaCreateDate",
                                                    "Keys:CreationDate")]
            else:
                a += [f"-XMP-exif:DateTimeOriginal={when}{off}", f"-XMP-photoshop:DateCreated={when}{off}"]
        if "gps" in gaps:
            lat, lon, alt = gaps["gps"]
            if kind == "exif":
                a += [f"-GPS:GPSLatitude={abs(lat)}", f"-GPS:GPSLatitudeRef={'N' if lat >= 0 else 'S'}",
                      f"-GPS:GPSLongitude={abs(lon)}", f"-GPS:GPSLongitudeRef={'E' if lon >= 0 else 'W'}"]
                if alt is not None:
                    a += [f"-GPS:GPSAltitude={abs(alt)}", f"-GPS:GPSAltitudeRef#={0 if alt >= 0 else 1}"]
            elif kind == "qt":
                a += [f"-Keys:GPSCoordinates={lat}, {lon}, {alt or 0}"]
            else:
                a += [f"-XMP-exif:GPSLatitude={lat}", f"-XMP-exif:GPSLongitude={lon}"]
        if "description" in gaps:
            text = ExifTool.value(gaps["description"])
            a += [f"-XMP-dc:Description={text}"]
            if kind == "exif":
                a += [f"-IFD0:ImageDescription={text}"]
            elif kind == "qt":
                a += [f"-Keys:Description={text}"]
        for t in map(ExifTool.value, gaps.get("tags", ())):
            a += [f"-XMP-digiKam:TagsList+={t}", f"-XMP-dc:Subject-={t.split('/')[-1]}",
                  f"-XMP-dc:Subject+={t.split('/')[-1]}"]
        for p in map(ExifTool.value, gaps.get("people", ())):
            a += [f"-XMP-iptcExt:PersonInImage+={p}"]
        return a

    def apply(self, i, dest, side, et):
        gaps = self.missing(i, dest, side, et)
        if not gaps:
            return "nothing_to_add"
        ext = dest.suffix.lower()
        kind = "exif" if ext in EXIF_EXTS else "qt" if ext in QT_EXTS else "xmp" if ext in XMP_EXTS else ""
        why = "this file type cannot hold the details"
        # Where a sidecar already exists it wins over the file in Immich, so add to it.
        if kind and not side.exists():
            before = dest.stat().st_size
            out = et.run(["-E", "-overwrite_original", "-api", "QuickTimeUTC=1", "-api", "LargeFileSupport=1"] +
                         self.args(gaps, kind) + [str(dest)])
            if "1 image files updated" in out and dest.stat().st_size > before * 0.9 and \
                    not self.still_missing(i, dest, side, et):
                return "written_inside"
            why = " ".join(x.strip() for x in out.splitlines() if "rror" in x or "arning" in x)[:300] or \
                "the details did not read back correctly"
        elif side.exists():
            why = "you already had a sidecar"
        out = et.run(["-E"] + (["-overwrite_original"] if side.exists() else []) + self.args(gaps, "xmp") + [str(side)])
        if not re.search(r"1 image files (created|updated)", out) or self.still_missing(i, dest, side, et):
            raise RestoreError("copied, but Google's details could not be saved: " + out.strip()[:300])
        with self.lock:
            self.rows["sidecars"].append({"file": i.dest, "reason": why})
        return "written_sidecar"

    def still_missing(self, i, dest, side, et):
        """Read the result back. The old tool reported success without checking."""
        probe = Engine.__new__(Engine)
        probe.people, probe.albums = self.people, self.albums
        probe.compare_date = probe.kept = lambda *a: None
        return Engine.missing(probe, i, dest, side, et)

    def write_summary(self):
        (self.report / "summary.json").write_text(json.dumps(
            {"version": __version__, "finished": time.strftime("%Y-%m-%d %H:%M:%S"),
             **dict(sorted(self.stats.items()))}, indent=2), encoding="utf-8")

    def close(self):
        self.reader.close()


SUMMARY = [
    ("takeout_files", "Photos and videos in Takeout"), ("takeout_duplicates", "  extra copies in Takeout, merged"),
    ("skipped_trashed", "  in Google's trash, left out"), ("own_files", "Photos and videos in your folders"),
    ("matched", "Yours that are also in Takeout (your name + Google's details)"),
    ("own_only", "Only in your folders"), ("own_with_details", "  with Google's details lying next to them"), ("takeout_only", "Only in Takeout"),
    ("look_alikes", "Yours that look like a different Takeout file (look_alikes.csv)"),
    ("own_duplicate_sets", "Photos you have more than once (own_duplicates.csv)"),
    ("takeout_without_details", "Takeout files with no details (no_takeout_details.csv)"),
    ("borrowed_details", "Takeout files whose details came from another export (borrowed_details.csv)"),
    ("photos_not_read", "PHOTOS IN ZIPS THAT COULD NOT BE READ (not_copied.csv)"),
    ("favorites", "Google favorites (listed in plan.csv only)"), ("archived", "Google archived (listed in plan.csv only)"),
    ("output_files", "Files to save"), ("already_done", "Already saved by an earlier run"),
    ("written_inside", "Details written inside the file"), ("written_sidecar", "Details written to an .xmp next to it"),
    ("nothing_to_add", "Already had everything"), ("copied", "Copied unchanged"),
    ("kept_yours", "Differences where your version was kept (kept_yours.csv)"),
    ("warnings", "Warnings (warnings.csv)"), ("failed", "FAILED (failed.csv)"),
]


def print_summary(stats):
    print("\nSummary")
    for k, label in SUMMARY:
        if stats.get(k):
            print(f"  {label + ' ':.<66} {stats[k]}")


def disk_banner(path):
    d = disk_status(path)
    if d["low"]:
        print("!" * 70)
        print(f"!!  LOW DISK SPACE: {human(d['free'])} free of {human(d['total'])} ({d['ratio']:.0%})")
        print("!!  Remove unfinished copies with: --cleanup OUTPUT_FOLDER")
        print("!" * 70)
    return d


def main(argv=None):
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(errors="replace")    # odd file names must not stop a run
    ap = argparse.ArgumentParser(description="Merge Google Takeout with your own photo folders.")
    ap.add_argument("--takeout", action="append", default=[], help="folder of Takeout zips, one zip, or an extracted Takeout (repeatable)")
    ap.add_argument("--own", action="append", default=[], help="one of your own photo folders (repeatable)")
    ap.add_argument("--out", help="output folder; must be empty or from an interrupted run")
    ap.add_argument("--dry-run", action="store_true", help="write the plan and reports only; copy no photos")
    ap.add_argument("--timezone", help="time zone for dates that are added, e.g. America/New_York (default: this computer's)")
    ap.add_argument("--no-people", action="store_true", help="do not add people")
    ap.add_argument("--no-albums", action="store_true", help="do not add album tags")
    ap.add_argument("--no-similar", action="store_true", help="skip the look-alike report (faster)")
    ap.add_argument("--include-trashed", action="store_true", help="include photos from Google's trash")
    ap.add_argument("--allow-missing", action="store_true", help="run even if Takeout parts are missing")
    ap.add_argument("--exiftool", help="path to ExifTool")
    ap.add_argument("--workers", type=int, help="parallel jobs (default: up to 8)")
    ap.add_argument("--cleanup", metavar="OUTPUT_FOLDER", help="remove unfinished copies from an output folder")
    ap.add_argument("--version", action="version", version=f"%(prog)s {__version__}")
    a = ap.parse_args(argv)
    engine = None
    try:
        if a.cleanup:
            n, freed = cleanup(a.cleanup)
            print(f"Removed {n} unfinished file(s), {human(freed)} freed.")
            return 0
        if not (a.takeout or a.own) or not a.out:
            ap.error("--out is required, and at least one --takeout or --own")
        disk_banner(a.out)
        last = [0.0]

        def progress(stage, done, total):
            now = time.monotonic()
            if done == total or now - last[0] > 5:
                last[0] = now
                print(f"  {stage}: {done}/{total}", flush=True)
        engine = Engine(a.takeout, a.out, a.own, a.exiftool, a.timezone, not a.no_people, not a.no_albums,
                        not a.no_similar, a.include_trashed, a.workers, a.allow_missing, progress=progress)
        engine.plan()
        if not a.dry_run:
            engine.run()
        print_summary(engine.stats)
        if a.dry_run:
            print(f"\nDry run: no photos were copied. {human(engine.need)} would be needed.")
        disk_banner(a.out)
        print(f"Reports: {engine.report}")
        return 1 if engine.stats["failed"] else 0
    except RestoreError as e:
        print(f"ERROR: {e}", file=sys.stderr)
        return 2
    except (Cancelled, KeyboardInterrupt):
        if engine:
            engine.cancel.set()
        print("\nStopped. Run the same command again to continue.", file=sys.stderr)
        return 130
    finally:
        if engine:
            engine.close()


if __name__ == "__main__":
    sys.exit(main())
