#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
audiobook-tagger 2.3.0

Scan, identify, tag, verify and report on an audiobook library, writing
Plex- / Audiobookshelf-friendly tags across MP3, M4B/M4A/MP4, FLAC and OGG.

Every write is snapshotted first, so `rollback` can restore the previous
state of the fields this tool manages.

Required:  mutagen
Optional:  PyYAML (yaml config), rapidfuzz (better matching), Pillow (cover resize)

Author: netgeek1 & Claude (Anthropic)
License: MIT (see LICENSE)
Changelog: CHANGELOG.md
"""

from __future__ import annotations

import argparse
import base64
import csv
import dataclasses
import datetime as dt
import hashlib
import html
import json
import logging
import os
import re
import platform
import shutil
import struct
import sys
import threading
import time
import unicodedata
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Dict, Iterable, List, Optional, Sequence, Tuple

__version__ = "2.3.0"
PROGRAM = "audiobook-tagger"

# --------------------------------------------------------------------------
# optional dependencies
# --------------------------------------------------------------------------

try:
    import mutagen
    from mutagen.flac import FLAC, Picture
    from mutagen.id3 import (
        APIC, COMM, ID3, ID3NoHeaderError, MVIN, MVNM, TALB, TCOM, TCON, TDRC, TIT2,
        TIT3, TLAN, TPE1, TPE2, TPOS, TPUB, TRCK, TSO2, TSOA, TSOP, TXXX,
    )
    from mutagen.mp3 import MP3
    from mutagen.mp4 import MP4, MP4Cover
    from mutagen.oggvorbis import OggVorbis
except ImportError:  # pragma: no cover
    sys.stderr.write("FATAL: mutagen is required.  pip install mutagen\n")
    raise SystemExit(2)

try:
    import yaml
    HAVE_YAML = True
except ImportError:
    HAVE_YAML = False

import difflib

try:
    from rapidfuzz import fuzz as _rf_fuzz
    HAVE_RAPIDFUZZ = True
except ImportError:
    HAVE_RAPIDFUZZ = False

try:
    from PIL import Image
    import io as _io
    HAVE_PIL = True
except ImportError:
    HAVE_PIL = False

try:
    import certifi
    HAVE_CERTIFI = True
except ImportError:
    HAVE_CERTIFI = False

import ssl


import subprocess as _subprocess


def app_dir() -> Path:
    """Directory the app lives in, correct for a PyInstaller onefile exe.

    When frozen, __file__ points into a temp extraction dir that is deleted on
    exit, so the config and sidecar lookups must key off the EXE's own folder.
    """
    if getattr(sys, "frozen", False):
        return Path(sys.executable).resolve().parent
    return Path(__file__).resolve().parent



CONFIG_DIR_ENV = "ABT_CONFIG_DIR"


def config_home() -> Optional[Path]:
    """ABT_CONFIG_DIR, when set: the one place for config and run state.

    In a container the script lives inside the image, so app_dir() is not a
    place to keep anything. With ABT_CONFIG_DIR set, the config file, logs,
    backups, reports and the web review queue all live under that directory.
    """
    value = os.environ.get(CONFIG_DIR_ENV, "").strip()
    return Path(value).expanduser() if value else None


def resolve_state_dirs(cfg: Dict[str, Any]) -> Dict[str, Any]:
    """Relative log/backup/report dirs go under ABT_CONFIG_DIR when it is set."""
    home = config_home()
    if home is not None:
        for key in ("log_dir", "backup_dir", "report_dir"):
            value = str(cfg.get(key) or "")
            if value and not Path(value).expanduser().is_absolute():
                cfg[key] = str(home / value)
    return cfg

log = logging.getLogger(PROGRAM)

# Hooks for the web UI (serve). The CLI leaves all of them at their defaults.
EXTRA_LOG_HANDLERS: List[logging.Handler] = []   # re-attached by setup_logging
ONLY_BOOKS: Optional[set] = None    # book_key()s; main() keeps only these books
WEB_CHOOSER: Optional[Callable[..., Optional[str]]] = None   # -> Options.chooser
LAST_RUN: Dict[str, Any] = {}       # rows + summary of the last main() run

_SSL_CTX: Dict[str, Any] = {}
_SSL_LOCK = threading.Lock()


def ssl_context(cfg: Dict[str, Any]):
    """Build (once) the TLS context used for every outbound request.

    Windows Pythons frequently cannot find a CA bundle, producing
    CERTIFICATE_VERIFY_FAILED / 'unable to get local issuer certificate'.
    certifi solves it; a corporate TLS-inspecting proxy needs its own root
    exported to PEM and named in 'ca_bundle'.
    """
    key = f"{cfg.get('ssl_verify')}|{cfg.get('ca_bundle')}"
    with _SSL_LOCK:
        if key in _SSL_CTX:
            return _SSL_CTX[key]
        if not cfg.get("ssl_verify", True):
            ctx = ssl.create_default_context()
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
            log.warning("TLS verification DISABLED (ssl_verify: false) - "
                        "traffic is encrypted but the server is not authenticated")
        else:
            bundle = str(cfg.get("ca_bundle") or "").strip()
            if bundle:
                ctx = ssl.create_default_context(cafile=bundle)
                log.debug("TLS using CA bundle %s", bundle)
            elif HAVE_CERTIFI:
                ctx = ssl.create_default_context(cafile=certifi.where())
                log.debug("TLS using certifi bundle %s", certifi.where())
            else:
                ctx = ssl.create_default_context()
        _SSL_CTX[key] = ctx
        return ctx

# --------------------------------------------------------------------------
# constants
# --------------------------------------------------------------------------

AUDIO_EXTS = {".mp3", ".m4b", ".m4a", ".mp4", ".flac", ".ogg"}
COVER_NAMES = ("cover", "folder", "front", "artwork", "albumart")
COVER_EXTS = (".jpg", ".jpeg", ".png")
USER_AGENT = f"{PROGRAM}/{__version__} (+https://domain.com)"

# fields this tool reads and writes, in report order
FIELDS = [
    "title", "subtitle", "author", "narrator", "series", "series_index",
    "album", "albumartist", "genre", "year", "publisher", "description",
    "language", "asin", "isbn", "audible_url", "author_url", "original_release",
    "track", "disc", "comment",
]

DEFAULT_CONFIG: Dict[str, Any] = {
    "library": "",
    "genre": "Audiobook",
    "comment_source": "summary",   # summary | series | both | none
    "series_frames": "both",       # txxx | movement | both
    "strip_series_from_title": True,
    "preserve_mtime": True,        # keep each file's original timestamps
    "organize_template": "{author}/{series}/Book {index2} - {title}",
    "organize_template_no_series": "{author}/{title}",
    "rename_template": "{track2} - {title}",
    "rename_template_single": "{title}",
    # TITLE tag for multi-file books; Plex shows it as the chapter name.
    # Empty = every file carries the book title. e.g. "Chapter {track}"
    "chapter_title_template": "",
    # Visible ALBUM tag. Default is the book title alone, with the series kept
    # in the sort tag. Use "{series} {index2} - {title}" to show it instead.
    "album_template": "{title}",
    "overwrite": False,
    "cover_size": 1000,
    "cover_quality": 88,
    "workers": min(12, (os.cpu_count() or 4)),
    "provider_order": ["audible", "openaudible", "existing", "openlibrary",
                       "google", "musicbrainz", "folder"],
    "audible_region": "us",
    "audible_genre": False,
    "openaudible_dir": "",
    "openaudible_json": "",   # str or list of paths; all are merged
    "openaudible_art_dir": "",
    "openaudible_genre": False,
    "google_api_key": "",
    "match_threshold": 82,
    "title_only_threshold": 90,
    "ask_below": 100,
    "network": True,
    "request_timeout": 15,
    "ssl_verify": True,
    "ca_bundle": "",
    "debug_data": False,
    "log_dir": "logs",
    "backup_dir": "backups",
    "report_dir": "reports",
    "skip_dirs": [".stversions", "@eaDir", "#recycle", ".git"],
    # menu-settable run options, so the menu can persist them
    "plex": False,
    "renumber": False,
    "only_missing": False,
    "chapter_titles": False,
    "write_cover_file": False,
    "write_opf": False,          # Audiobookshelf: metadata.opf sidecar
    "write_desc_txt": False,     # Audiobookshelf: desc.txt (description)
    "write_reader_txt": False,   # Audiobookshelf: reader.txt (narrator)
    "no_backup": False,
    "ask_asin": False,
    "manual": False,
    "overwrite_fields": "",
    "cover_mode": "auto",
    "report_formats": "html,csv,json",
    # convert (.mp4 -> .m4b)
    "ffmpeg": "",                # path to ffmpeg; empty = find it on PATH
    "convert_bitrate": "",       # AAC bitrate when re-encoding; empty = match the source (48k-128k)
}


# ==========================================================================
# configuration
# ==========================================================================

CONFIG_SOURCE = "built-in defaults (no config file found)"


def coerce_like(current: Any, raw: str) -> Any:
    """Coerce a KEY=VALUE string to the type of the existing config value."""
    if isinstance(current, bool):
        return raw.strip().lower() in ("1", "true", "yes", "on", "y")
    if isinstance(current, int) and not isinstance(current, bool):
        return int(float(raw))
    if isinstance(current, float):
        return float(raw)
    if isinstance(current, list):
        return [x.strip() for x in raw.split(",") if x.strip()]
    return raw


def apply_overrides(cfg: Dict[str, Any], pairs: Optional[Sequence[str]]) -> None:
    for pair in pairs or []:
        if "=" not in pair:
            log.warning("ignoring malformed --option %r (expected KEY=VALUE)", pair)
            continue
        key, _, raw = pair.partition("=")
        key = key.strip()
        if key not in cfg:
            log.warning("ignoring unknown config key in --option: %s", key)
            continue
        try:
            cfg[key] = coerce_like(DEFAULT_CONFIG.get(key), raw)
        except ValueError:
            log.warning("ignoring --option %s: %r is not valid here", key, raw)


def load_config(path: Optional[str]) -> Dict[str, Any]:
    global CONFIG_SOURCE
    cfg = dict(DEFAULT_CONFIG)
    if not path:
        here = app_dir()
        home = config_home()
        for candidate in ("audiobook-tagger.yaml", "audiobook-tagger.yml",
                          "audiobook-tagger.json"):
            if home is not None:                   # ABT_CONFIG_DIR: only there
                if (home / candidate).is_file():
                    path = str(home / candidate)
                    break
                continue
            if Path(candidate).is_file():          # working directory first
                path = candidate
                break
            if (here / candidate).is_file():       # then next to the script
                path = str(here / candidate)
                break
    if not path:
        return resolve_state_dirs(cfg)
    p = Path(path)
    if not p.is_file():
        raise SystemExit(f"config file not found: {p}")
    raw = p.read_text(encoding="utf-8")
    if p.suffix.lower() in (".yaml", ".yml"):
        if not HAVE_YAML:
            raise SystemExit("PyYAML not installed; use a .json config or pip install PyYAML")
        data = yaml.safe_load(raw) or {}
    else:
        data = json.loads(raw)
    unknown = set(data) - set(cfg)
    for k in unknown:
        log.warning("unknown config key ignored: %s", k)
    cfg.update({k: v for k, v in data.items() if k in cfg})
    CONFIG_SOURCE = str(p.resolve())
    return resolve_state_dirs(cfg)


CONFIG_TEMPLATE = """\
# {program} {version} - configuration
#
# Written by the tool. Comments are preserved when the menu saves over it.
# Delete any key to fall back to its built-in default.
# Use a different file with:  -c C:/path/to/config.yaml

# --- what to process ---------------------------------------------------
# Library root. Any folder containing audio is one book; CD1/Disc 2/Part 3
# subfolders are folded into their parent.
library: "{library}"

# --- where metadata comes from -----------------------------------------
# Order IS precedence: the first provider to supply a field wins, later ones
# only fill gaps.
#   audible     - Audible's public catalog (no account needed)
#   openaudible - your local OpenAudible library JSON
#   existing    - tags already in the files      <- keep this
#   openlibrary / google / musicbrainz - fallbacks for non-Audible books
#   folder      - inferred from the directory layout, always last
# Dropping 'existing' means anything the other providers do not supply stays
# empty, and empty fields are never written - the old value survives on disk.
provider_order: [{provider_order}]

# --- Audible -----------------------------------------------------------
audible_region: {audible_region}          # us ca uk au de fr jp it es in br
audible_genre: {audible_genre}        # true = Audible's category, false = the flat genre below

# --- OpenAudible (optional) --------------------------------------------
openaudible_dir: "{openaudible_dir}"
openaudible_art_dir: "{openaudible_art_dir}"
# One path or a list; all are merged, earlier files win.
openaudible_json: "{openaudible_json}"

# --- what gets written -------------------------------------------------
genre: "{genre}"
# Audible has no comment field, so choose what a comment should contain:
#   summary - the book description   (default)
#   series  - "Series, Book N"
#   both    - series line, blank line, description
#   none    - leave comments alone
comment_source: {comment_source}
cover_size: {cover_size}
cover_quality: {cover_quality}
# Where the series name and number are written:
#   movement - MVNM/MVIN, the iTunes fields most audiobook players read
#   txxx     - TXXX:SERIES / TXXX:SERIES-PART
#   both     - both (default)
series_frames: {series_frames}
# Restore each file's original modified (and, on Windows, created) timestamp
# after writing tags, so the library keeps its chronology.
preserve_mtime: {preserve_mtime}
workers: {workers}

# --- default run options (the menu saves its toggles here) -------------
plex: {plex}
overwrite: {overwrite}              # same as --force
renumber: {renumber}
only_missing: {only_missing}
chapter_titles: {chapter_titles}
write_cover_file: {write_cover_file}
# Audiobookshelf sidecar files (written next to each book). ABS reads these
# above embedded tags. metadata.json is intentionally NOT written - ABS owns it.
write_opf: {write_opf}
write_desc_txt: {write_desc_txt}
write_reader_txt: {write_reader_txt}
no_backup: {no_backup}
ask_asin: {ask_asin}
manual: {manual}
cover_mode: {cover_mode}            # auto | replace | keep | remove
report_formats: {report_formats}
# Overwrite only these fields even without --force, comma separated.
overwrite_fields: "{overwrite_fields}"

# --- folder and file naming (organize / rename) ------------------------
# Fields: {{author}} {{title}} {{series}} {{index}} {{index2}} {{narrator}}
#         {{year}} {{asin}} {{track}} {{track2}} {{total}}
# index2 and track2 are zero-padded. Empty fields collapse.
organize_template: "{organize_template}"
organize_template_no_series: "{organize_template_no_series}"
rename_template: "{rename_template}"
# Used when a book is a single file (no track number to insert).
rename_template_single: "{rename_template_single}"
# TITLE tag for books split across several files. Plex shows TITLE as the
# chapter name, so identical titles give you N identically named tracks.
# Empty = every file gets the book title.
# Examples: "Chapter {{track}}"   "{{title}} - Part {{track2}}"   "{{title}} ({{track}}/{{total}})"
chapter_title_template: "{chapter_title_template}"
# Visible ALBUM tag. Default keeps the book title and leaves series grouping
# to the sort tag (set Plex to "Album sorting: By Name").
# Use "{{series}} {{index2}} - {{title}}" to put the series in the album itself.
album_template: "{album_template}"

# --- matching ----------------------------------------------------------
match_threshold: {match_threshold}
title_only_threshold: {title_only_threshold}   # stricter floor for title-only matches
ask_below: {ask_below}                # --ask-asin prompts below this score

# --- network / TLS -----------------------------------------------------
network: {network}
request_timeout: {request_timeout}
ssl_verify: {ssl_verify}
ca_bundle: "{ca_bundle}"

# --- output ------------------------------------------------------------
debug_data: {debug_data}
log_dir: "{log_dir}"
backup_dir: "{backup_dir}"
report_dir: "{report_dir}"
skip_dirs: [{skip_dirs}]
"""


def _yaml_bool(value: Any) -> str:
    return "true" if value else "false"


def _yaml_path(value: Any) -> str:
    return str(value or "").replace("\\", "/")


def render_config(cfg: Dict[str, Any]) -> str:
    """Render the commented template with real values."""
    def get(key):
        return cfg.get(key, DEFAULT_CONFIG.get(key))

    oa_json = get("openaudible_json")
    if isinstance(oa_json, list):
        oa_json = ", ".join(str(x) for x in oa_json)

    values = {
        "program": PROGRAM, "version": __version__,
        "library": _yaml_path(get("library")),
        "provider_order": ", ".join(get("provider_order") or []),
        "audible_region": get("audible_region"),
        "audible_genre": _yaml_bool(get("audible_genre")),
        "openaudible_dir": _yaml_path(get("openaudible_dir")),
        "openaudible_art_dir": _yaml_path(get("openaudible_art_dir")),
        "openaudible_json": _yaml_path(oa_json),
        "genre": get("genre"),
        "comment_source": get("comment_source"),
        "cover_size": int(get("cover_size")),
        "cover_quality": int(get("cover_quality")),
        "workers": int(get("workers")),
        "match_threshold": int(get("match_threshold")),
        "title_only_threshold": int(get("title_only_threshold")),
        "ask_below": int(get("ask_below")),
        "network": _yaml_bool(get("network")),
        "request_timeout": int(get("request_timeout")),
        "ssl_verify": _yaml_bool(get("ssl_verify")),
        "ca_bundle": _yaml_path(get("ca_bundle")),
        "debug_data": _yaml_bool(get("debug_data")),
        "log_dir": _yaml_path(get("log_dir")),
        "backup_dir": _yaml_path(get("backup_dir")),
        "report_dir": _yaml_path(get("report_dir")),
        "skip_dirs": ", ".join(f'"{x}"' for x in (get("skip_dirs") or [])),
        "cover_mode": get("cover_mode"),
        "series_frames": get("series_frames"),
        "preserve_mtime": _yaml_bool(get("preserve_mtime")),
        "organize_template": get("organize_template"),
        "organize_template_no_series": get("organize_template_no_series"),
        "rename_template": get("rename_template"),
        "rename_template_single": get("rename_template_single"),
        "chapter_title_template": get("chapter_title_template"),
        "album_template": get("album_template"),
        "report_formats": get("report_formats"),
        "overwrite_fields": str(get("overwrite_fields") or ""),
    }
    for key in ("plex", "overwrite", "renumber", "only_missing", "chapter_titles",
                "write_cover_file", "no_backup", "ask_asin", "manual",
                "write_opf", "write_desc_txt", "write_reader_txt"):
        values[key] = _yaml_bool(get(key))
    return CONFIG_TEMPLATE.format(**values)


def default_config_path() -> Path:
    """Next to the script (found regardless of working directory), or in
    ABT_CONFIG_DIR when that is set."""
    return (config_home() or app_dir()) / "audiobook-tagger.yaml"


def save_config(cfg: Dict[str, Any], path: Optional[Path] = None) -> Optional[Path]:
    target = Path(path) if path else default_config_path()
    try:
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(render_config(cfg), encoding="utf-8")
        return target
    except OSError as exc:
        log.warning("could not write config to %s: %s", target, exc)
        return None


def write_default_config(library: str = "") -> Optional[Path]:
    """Create a commented config, pre-filled with anything discoverable."""
    path = default_config_path()
    if path.exists():
        return None
    cfg = dict(DEFAULT_CONFIG)
    cfg["library"] = library
    home = Path.home()
    for cand in (home / "OpenAudible", home / "Documents" / "OpenAudible",
                 Path("C:/OpenAudible")):
        if cand.is_dir():
            cfg["openaudible_dir"] = str(cand)
            if (cand / "art").is_dir():
                cfg["openaudible_art_dir"] = str(cand / "art")
            if (cand / "books.json").is_file():
                cfg["openaudible_json"] = str(cand / "books.json")
            break
    return save_config(cfg, path)


def setup_logging(cfg: Dict[str, Any], verbose: bool, quiet: bool) -> None:
    log.setLevel(logging.DEBUG)
    log.handlers.clear()

    stream = logging.StreamHandler(sys.stderr)
    stream.setLevel(logging.DEBUG if verbose else (logging.WARNING if quiet else logging.INFO))
    stream.setFormatter(logging.Formatter("%(levelname)-7s %(message)s"))
    log.addHandler(stream)

    try:
        log_dir = Path(cfg["log_dir"])
        log_dir.mkdir(parents=True, exist_ok=True)
        fh = logging.FileHandler(log_dir / f"{dt.date.today().isoformat()}.log", encoding="utf-8")
        fh.setLevel(logging.DEBUG)
        fh.setFormatter(logging.Formatter("%(asctime)s %(levelname)-7s [%(threadName)s] %(message)s"))
        log.addHandler(fh)
    except OSError as exc:
        log.warning("file logging disabled: %s", exc)
    for extra in EXTRA_LOG_HANDLERS:       # the web UI's job-log capture
        log.addHandler(extra)


# ==========================================================================
# text helpers
# ==========================================================================

_ARTICLE_RE = re.compile(r"^(the|a|an)\s+", re.I)
_TRAILING_ARTICLE_RE = re.compile(r",\s*(the|a|an)$", re.I)
_PAREN_RE = re.compile(r"\s*[\(\[][^)\]]*[\)\]]")
_NOISE_RE = re.compile(
    r"\b(unabridged|abridged|audiobook|audio book|mp3|m4b|cd\s*\d*|disc\s*\d*|"
    r"part\s*\d+|complete|box\s*set|narrated by .*)\b", re.I)
_WS_RE = re.compile(r"\s+")
DASHES = "-\u2013\u2014"          # hyphen, en dash, em dash (ASCII-safe source)
_NUM_PREFIX_RE = re.compile(r"^\s*(?:book|bk|vol|volume|part|#)?\s*0*(\d{1,3})\s*["
                            + DASHES + r"._)]\s*", re.I)
_SERIES_SUFFIX_RE = re.compile(
    r"[\(\[]?\s*(?P<series>[^\(\)\[\]]+?)\s*(?:,|\s)\s*(?:book|bk|vol|volume|#)\s*(?P<num>\d{1,3})\s*[\)\]]?\s*$", re.I)


def strip_accents(text: str) -> str:
    return "".join(c for c in unicodedata.normalize("NFKD", text)
                   if not unicodedata.combining(c))


def norm_key(text: str) -> str:
    """Aggressive normalisation used only for comparison."""
    if not text:
        return ""
    t = strip_accents(text).lower()
    t = _PAREN_RE.sub(" ", t)
    t = _NOISE_RE.sub(" ", t)
    t = _TRAILING_ARTICLE_RE.sub("", t.strip())
    t = _ARTICLE_RE.sub("", t.strip())
    t = re.sub(r"[^a-z0-9 ]+", " ", t)
    return _WS_RE.sub(" ", t).strip()


def ratio(a: str, b: str) -> float:
    a, b = norm_key(a), norm_key(b)
    if not a or not b:
        return 0.0
    if a == b:
        return 100.0
    if HAVE_RAPIDFUZZ:
        return float(_rf_fuzz.token_set_ratio(a, b))
    return difflib.SequenceMatcher(None, a, b).ratio() * 100.0


def ratio_strict(a: str, b: str) -> float:
    """Sequence-similarity, NOT token-set.

    token_set_ratio scores 'foundation series 7 foundation and earth' against
    'foundation series 3 foundation' at 97 because one token set contains the
    other - catastrophic for path matching, where the number IS the identity.
    """
    a, b = norm_key(a), norm_key(b)
    if not a or not b:
        return 0.0
    if a == b:
        return 100.0
    if HAVE_RAPIDFUZZ:
        return float(_rf_fuzz.ratio(a, b))
    return difflib.SequenceMatcher(None, a, b).ratio() * 100.0


def clean_title(name: str) -> Tuple[str, Optional[int]]:
    """Return (title, leading number) for folder/file names like '02 - Foo'."""
    number = None
    m = _NUM_PREFIX_RE.match(name)
    if m:
        number = int(m.group(1))
        name = name[m.end():]
    name = _NOISE_RE.sub(" ", name)
    name = re.sub(r"[\(\[]\s*[\)\]]", " ", name)          # empty leftovers
    name = _WS_RE.sub(" ", name.replace("_", " ")).strip(" " + DASHES + "._")
    name = _TRAILING_ARTICLE_RE.sub("", name)
    return name.strip(), number


def split_series(title: str) -> Tuple[str, Optional[str], Optional[int]]:
    """'The Gunslinger (Dark Tower, Book 1)' -> (title, series, 1)."""
    m = _SERIES_SUFFIX_RE.search(title)
    if m:
        base = title[:m.start()].strip(" " + DASHES + ",")
        series = m.group("series").strip(" " + DASHES + ",")
        if base and series and len(series) < 80:
            return base, series, int(m.group("num"))
    return title, None, None


_TAG_RE = re.compile(r"<[^>]+>")
_LANGUAGES = {
    "english": "eng", "spanish": "spa", "french": "fre", "german": "ger",
    "italian": "ita", "portuguese": "por", "dutch": "dut", "russian": "rus",
    "japanese": "jpn", "chinese": "chi", "korean": "kor", "swedish": "swe",
    "danish": "dan", "norwegian": "nor", "finnish": "fin", "polish": "pol",
}


def strip_html(text: str) -> str:
    """OpenAudible summaries are HTML fragments; tags belong nowhere in a tag."""
    if not text:
        return ""
    t = re.sub(r"<\s*br\s*/?\s*>", "\n", text, flags=re.I)
    t = re.sub(r"</\s*(p|div|li)\s*>", "\n", t, flags=re.I)
    t = _TAG_RE.sub("", t)
    t = html.unescape(t).replace("\xa0", " ")
    t = re.sub(r"[ \t]+", " ", t)
    t = re.sub(r"\n{3,}", "\n\n", t)
    return t.strip()


def norm_language(value: Any) -> Optional[str]:
    """'english' -> 'eng'. ID3 TLAN wants an ISO-639-2 code."""
    if not value:
        return None
    v = str(value).strip().lower()
    if v in _LANGUAGES:
        return _LANGUAGES[v]
    return v if len(v) == 3 else (v[:3] if len(v) > 3 else None)


# Ripper placeholders. Windows Media Player writes things like
# "Unknown Album (4/6/2009 11:31:23 AM)"; treating that as a title propagates
# it into filenames and search queries.
JUNK_VALUE_RE = re.compile(
    r"^\s*(?:unknown|unspecified|untitled|no\s+title|various)"
    r"(?:\s+(?:album|artist|title|author|track|genre|year))?"
    r"(?:\s*[\(\[].*?[\)\]])?\s*$"
    r"|^\s*(?:track|audio\s*track|title)\s*\d*\s*$"
    r"|^\s*<unknown>\s*$", re.I)


def is_junk_value(text: Optional[str]) -> bool:
    if not text:
        return True
    return bool(JUNK_VALUE_RE.match(str(text).strip()))


def drop_junk(m: Meta) -> Meta:
    """Blank out placeholder values so real sources can fill them instead."""
    for field_name in ("title", "album", "author", "albumartist", "narrator",
                       "series", "publisher", "genre", "comment", "subtitle"):
        value = getattr(m, field_name, None)
        if value and is_junk_value(value):
            log.debug("ignoring placeholder %s=%r", field_name, value)
            setattr(m, field_name, None)
    return m


ASIN_RE = re.compile(r"\b(B0[0-9A-Z]{8})\b")
# Audible also issues ISBN-style ten-digit product IDs, e.g.
# audible.com/pd/The-Lives-of-Saints-Audiobook/1250819148
NUMERIC_ID_RE = re.compile(r"(?:/pd/[^/\s]*/|\b)(\d{10}|\d{9}[\dXx])\b")


def find_asin(*texts: Optional[str]) -> Optional[str]:
    """Pull an Audible ASIN out of any text: folder name, filename, tag, path.

    Audible ASINs are 'B0' plus eight uppercase alphanumerics, so people often
    park them in folder names like 'Foundation [B005T6ZETM]'.
    """
    for text in texts:
        if not text:
            continue
        m = ASIN_RE.search(str(text).upper())
        if m:
            return m.group(1)
    # only fall back to numeric IDs if no B0 ASIN was found anywhere
    for text in texts:
        if not text:
            continue
        m = NUMERIC_ID_RE.search(str(text))
        if m:
            return m.group(1).upper()
    return None


GENERIC_SUBTITLES = re.compile(
    r"^(a|an|the)?\s*(lit ?rpg|gamelit|epic|dark|urban|high|cozy|space)?\s*"
    r"(litrpg|fantasy|adventure|novel|saga|series|story|audiobook|"
    r"light novel|progression fantasy|cultivation)"
    r"(\s+(adventure|novel|saga|series|story|epic))?\s*$", re.I)


def clean_book_title(title: str, series: Optional[str],
                     index: Optional[int]) -> str:
    """Reduce a provider's full product title to just the book title.

    Handles, in order:
      'Series #6: The Last Hope'            -> 'The Last Hope'  (# segment)
      'Series: Book 9: A LitRPG Adventure'  -> keeps full title minus series
      'Series 9: A LitRPG Adventure'        -> 'A LitRPG Adventure' only when
                                               the number matches the volume
    A trailing subtitle after a colon is kept unless what precedes it is
    nothing but the series (and number), which is pure shelving noise.
    """
    original = title.strip()

    # 1. explicit '#N: Book Title' - the part after the number is the book
    m = re.search(r"#\s*\d+\s*[:" + DASHES + r"]\s*(.+)$", original)
    if m and len(m.group(1).strip()) >= 3:
        return m.group(1).strip()

    if not series:
        return original

    # 2. remove a leading series name if the title actually starts with it
    stripped = strip_series_prefix(original, series).strip()
    if stripped == original:
        return original            # series not a prefix; leave the title alone

    # If stripping the series leaves only a generic marketing subtitle
    # ('A LitRPG Adventure'), the book has no distinct title of its own -
    # keep the 'Series N' form the folder already uses instead of a subtitle
    # that would collide with every other book in the series.
    if GENERIC_SUBTITLES.match(stripped):
        if index is not None:
            return f"{series} {index}"
        return original

    # 3. 'Series N: Subtitle' - drop the number only when it is THIS volume and
    #    a real subtitle follows. 'Series 9' with nothing after is not a
    #    subtitle, so the number stays part of the title.
    lead = re.match(r"^(\d{1,3})\s*[:" + DASHES + r"]\s+(.+)$", stripped)
    if lead and index is not None and int(lead.group(1)) == int(index) \
            and len(lead.group(2).strip()) >= 3:
        return lead.group(2).strip()

    # 4. what remains still begins with the volume number ('9', '9: ' handled
    #    above): the book has no separate title, so keep the series+number form
    #    the folder already uses rather than inventing one.
    if re.match(r"^\d{1,3}\b", stripped):
        return original

    stripped = stripped.strip(" :-" + DASHES)
    return stripped if len(stripped) >= 3 else original


# Words that mark the start of a trailing series/edition suffix in an album tag:
#   'Jatouche; Pyreans Series, Book 03'  -> 'Jatouche'
#   'The Silver Ships: The Silver Ships, Book 1' -> 'The Silver Ships'
#   'Libre: A Silver Ships Novel' -> 'Libre'
#   'Celus-5 Silver Ships, Book 8' -> 'Celus-5'
_SERIES_WORD = re.compile(
    r"\b(series|saga|trilogy|duology|novella?|novel|book|vol|volume|"
    r"collection|cycle|omnibus|unabridged|abridged)\b", re.I)
# a trailing ', Book N' / ' #N' / ' Book N' with no separator
_TRAILING_BOOKNUM = re.compile(
    r"\s*[,;:]?\s*(?:book|bk|vol|volume|#)\s*\d+\s*$", re.I)


def strip_title_suffix(title: str) -> str:
    """Remove a trailing series/edition/volume phrase from a book title.

    Album tags are often 'Title; Series, Book N', 'Title: A <Series> Novel',
    or 'Title <Series>, Book N'. The real title is the head; everything from the
    point the shelving phrase begins is dropped. The split point is the FIRST
    separator (; : , ( [ dash) whose tail contains a series/edition word, so a
    title that itself contains such a word ('The Silver Ships') is handled.
    """
    if not title:
        return title
    out = title.strip()

    # 1. split on a separator whose remainder names a series/edition.
    #    Build the class safely - DASHES leads with '-', which would form a
    #    character range if dropped inside [...] unescaped.
    #    ';' ':' ',' '(' '[' always separate; a dash only when flanked by
    #    spaces (' - '), so an internal hyphen like 'Celus-5' is preserved.
    sep_re = re.compile(r"[;:,()\[\]]|\s[\u2013\u2014-]\s")
    for sep in sep_re.finditer(out):
        head, tail = out[:sep.start()].strip(), out[sep.end():]
        if len(head) >= 2 and _SERIES_WORD.search(tail):
            out = head
            break

    # 2. a trailing ', Book N' / ' #3' with no separating word
    prev = None
    while prev != out:
        prev = out
        out = _TRAILING_BOOKNUM.sub("", out).strip(" " + DASHES + ",;:")

    # 3. a trailing '(Unabridged)' edition parenthetical
    out = re.sub(r"\s*[\(\[][^)\]]*(unabridged|abridged)[^)\]]*[\)\]]\s*$",
                 "", out, flags=re.I).strip()
    return out or title


def strip_series_prefix(title: str, series: Optional[str]) -> str:
    """'Foundation 01 - Prelude to Foundation' -> 'Prelude to Foundation'.

    Some taggers (OpenAudible among them) prefix the album with the series
    name and number. Left alone it corrupts the title, the sort field, and
    every fuzzy match downstream.
    """
    if not title:
        return title
    original = title
    if series:
        # only strip when a number or an explicit separator follows the series
        # name - otherwise "Foundation and Empire" loses its first word
        pat = re.compile(r"^\s*" + re.escape(series) + r"\s*"
                         r"(?:(?:book|bk|vol|volume|part|#)\s*)?"
                         r"(?:0*(\d{1,3})\s*[" + DASHES + r":,._]*"
                         r"|[" + DASHES + r":,]+)\s*", re.I)
        m = pat.match(title)
        if m and m.end() < len(title):
            title = title[m.end():].strip()
    # bare "01 - Title" with no series name in front
    m2 = _NUM_PREFIX_RE.match(title)
    if m2 and m2.end() < len(title):
        title = title[m2.end():].strip()
    return title or original


def natural_key(path: Path) -> Tuple[Any, ...]:
    """Sort 'Part 2' before 'Part 10'. Plain string sort does not."""
    parts: List[Any] = []
    for chunk in re.split(r"(\d+)", str(path).lower()):
        parts.append(int(chunk) if chunk.isdigit() else chunk)
    return tuple(parts)


def safe_name(text: str, maxlen: int = 120) -> str:
    # separators become ', ' rather than vanishing, so multi-value names stay legible
    text = re.sub(r"\s*[/\\]\s*", ", ", str(text))
    text = re.sub(r'[<>:"|?*\x00-\x1f]', "", text)
    text = text.replace("  ", " ").strip(" .")
    return text[:maxlen].strip() or "Unknown"


_TAG_RE = re.compile(r"<[^>]+>")
_BR_RE = re.compile(r"<\s*(br|/p|/div|/li)\s*/?\s*>", re.I)


def html_to_text(value: Any) -> Optional[str]:
    """OpenAudible summaries are HTML. Plex shows raw markup, so flatten it."""
    if not value:
        return None
    text = str(value)
    text = _BR_RE.sub("\n", text)
    text = _TAG_RE.sub("", text)
    text = html.unescape(text)
    text = text.replace("\u00a0", " ")
    text = re.sub(r"[ \t]+", " ", text)
    text = re.sub(r"\n{3,}", "\n\n", text)
    return text.strip() or None


def first_int(value: Any) -> Optional[int]:
    if value is None:
        return None
    m = re.search(r"\d{1,4}", str(value))
    return int(m.group(0)) if m else None


def first_year(value: Any) -> Optional[int]:
    if value is None:
        return None
    m = re.search(r"(1[5-9]\d{2}|20\d{2})", str(value))
    return int(m.group(1)) if m else None


# ==========================================================================
# data model
# ==========================================================================

@dataclass
class Meta:
    """Canonical metadata for one book. All fields optional."""
    title: Optional[str] = None
    subtitle: Optional[str] = None
    author: Optional[str] = None
    narrator: Optional[str] = None
    series: Optional[str] = None
    series_index: Optional[str] = None
    album: Optional[str] = None
    albumartist: Optional[str] = None
    genre: Optional[str] = None
    year: Optional[str] = None
    publisher: Optional[str] = None
    description: Optional[str] = None
    language: Optional[str] = None
    asin: Optional[str] = None
    isbn: Optional[str] = None
    audible_url: Optional[str] = None
    author_url: Optional[str] = None
    original_release: Optional[str] = None
    track: Optional[str] = None
    disc: Optional[str] = None
    comment: Optional[str] = None
    cover: Optional[bytes] = field(default=None, repr=False)
    cover_mime: Optional[str] = None
    source: str = ""
    rel_path: Optional[str] = None      # matching hint only, never written
    match_score: Optional[float] = None  # provider confidence, never written
    match_ambiguous: bool = False        # several top candidates tied, never written

    def as_dict(self, with_cover: bool = False) -> Dict[str, Any]:
        d = {k: getattr(self, k) for k in FIELDS}
        d["source"] = self.source
        if with_cover:
            d["cover_sha1"] = hashlib.sha1(self.cover).hexdigest() if self.cover else None
        return d

    def merge_from(self, other: "Meta", overwrite: bool = False) -> List[str]:
        """Fill empty fields from `other`. Returns list of changed fields."""
        changed = []
        for k in FIELDS:
            new = getattr(other, k)
            if new in (None, "", []):
                continue
            cur = getattr(self, k)
            if cur in (None, "") or (overwrite and str(cur) != str(new)):
                setattr(self, k, new)
                changed.append(k)
        if other.cover and (not self.cover or overwrite):
            self.cover = other.cover
            self.cover_mime = other.cover_mime
            changed.append("cover")
        return changed


@dataclass
class Book:
    path: Path                       # directory holding the audio files
    files: List[Path]
    root: Path
    rel_parts: List[str] = field(default_factory=list)

    # populated during processing
    existing: Meta = field(default_factory=Meta)
    final: Meta = field(default_factory=Meta)
    issues: List[str] = field(default_factory=list)
    notes: List[str] = field(default_factory=list)
    match_score: Optional[float] = None
    match_ambiguous: bool = False
    from_split: bool = False         # one of several books sharing a folder
    confirm_always: bool = False     # force a prompt even on a certain match
    changes: List[str] = field(default_factory=list)
    status: str = "pending"          # ok | updated | skipped | failed | unknown
    error: str = ""
    providers_used: List[str] = field(default_factory=list)
    hint: Optional[Meta] = None

    @property
    def name(self) -> str:
        return self.path.name

    @property
    def key(self) -> str:
        return f"{norm_key(self.final.author or '')}|{norm_key(self.final.title or self.name)}"


def book_key(book: "Book") -> str:
    """Stable id for one book across runs: its first file's full path. Split
    books sharing a folder each have their own first file."""
    first = sorted(book.files, key=natural_key)[0]
    try:
        return str(first.resolve())
    except OSError:
        return str(first)


# ==========================================================================
# scanner
# ==========================================================================

def scan_library(root: Path, cfg: Dict[str, Any]) -> List[Book]:
    """A 'book' is any directory that directly contains audio files.

    Disc/part sub-folders (CD1, Disc 2, Part 3) are folded into the parent.
    """
    if not root.is_dir():
        lines = [f"library path is not a directory: {root}"]
        lines += ["  " + n for n in diagnose_path(root)]
        raise SystemExit("\n".join(lines))
    root = root.resolve()

    skip = {s.lower() for s in cfg["skip_dirs"]}
    disc_re = re.compile(r"^(cd|disc|disk|part|pt)[\s._-]*\d+$", re.I)
    groups: Dict[Path, List[Path]] = {}

    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d.lower() not in skip and not d.startswith(".")]
        here = Path(dirpath)
        audio = sorted((here / f for f in filenames
                        if Path(f).suffix.lower() in AUDIO_EXTS and not f.startswith(".")),
                       key=natural_key)
        if not audio:
            continue
        owner = here
        # fold disc folders (possibly nested) into their parent
        while owner != root and disc_re.match(owner.name):
            owner = owner.parent
        groups.setdefault(owner, []).extend(audio)

    # Warn when a book folder also has a format-only subfolder that is itself a
    # book (e.g. ".../All Systems Red" with 8 .mp4 parts AND ".../m4b/book.m4b").
    # These are the same book in two formats; surfacing it lets the user pick
    # one instead of tagging both.
    fmt_only = re.compile(r"^(m4b|m4a|mp4|mp3|flac|ogg|opus|audio|hi-?res|"
                          r"unabridged|abridged)$", re.I)
    owners = set(groups)
    for path in sorted(groups):
        parent = path.parent
        if fmt_only.match(path.name) and parent in owners:
            log.warning("format-variant folder: %s holds the same book as its "
                        "parent %s in another format - tag only one, or move one "
                        "out of the library", path.name, parent.name)

    books = []
    for path, files in sorted(groups.items()):
        rel = path.relative_to(root).parts if path != root else ()
        files = sorted(files, key=natural_key)
        groups_here = split_books_in_dir(files)
        split = len(groups_here) > 1
        for sub in groups_here:
            books.append(Book(path=path, files=sub, root=root,
                              rel_parts=list(rel), from_split=split))
    log.info("scanned %s: %d book(s), %d file(s)",
             root, len(books), sum(len(b.files) for b in books))
    return books


_VOL_TOKEN = re.compile(
    r"(?:^|[\s._#-])(?:book|bk|vol|volume|#)\s*0*(\d{1,3})\b"
    r"|(?:^|[\s._-])0*(\d{1,3})(?=[\s._-]|$)", re.I)


def _volume_of(name: str) -> Optional[int]:
    """A single-file book's volume number from its filename, if clear."""
    stem = Path(name).stem
    # a 'Part N'/'CD N' token is a divider within a book, not a volume number
    stem = re.sub(r"[\s._-]*\b(part|pt|cd|disc|disk)\s*\d+\b", " ", stem, flags=re.I)
    m = _VOL_TOKEN.search(stem)
    if not m:
        return None
    num = m.group(1) or m.group(2)
    return int(num) if num else None


def _looks_multipart(names: Sequence[str]) -> bool:
    """True when the files look like chapters/parts of ONE book.

    Chapters share a stable prefix and differ only by a running number, often
    with the word 'Chapter'/'Track'/'Part' or a NN-NN pattern.
    """
    stems = [Path(n).stem for n in names]
    if len(stems) < 2:
        return True
    chaptery = sum(1 for s in stems
                   if re.search(r"\b(chapter|track|part|episode|section|"
                                r"prologue|epilogue|credits)\b", s, re.I))
    if chaptery >= max(2, len(stems) * 0.5):
        return True
    # common leading prefix of at least ~8 chars means one titled work
    prefix = os.path.commonprefix(stems)
    if len(prefix) >= 8 and re.search(r"\d", prefix) is None:
        # they share a title and differ only by trailing number -> chapters
        tails = {s[len(prefix):] for s in stems}
        if all(re.match(r"^[\s._-]*\d", t) for t in tails):
            return True
    return False


def _album_key(path: Path) -> Optional[str]:
    """The embedded ALBUM for one file - the 'which book' identity.

    ALBUM only, never title: chapters and parts of one book share an album but
    carry per-part titles ('Part 1', 'Chapter 3', ...). Falling back to title
    would give every part a different key and split one book into many.
    Also reads the series/movement name as a corroborating grouping key.
    Returns None when there is no album, so the caller falls back to filenames.
    """
    try:
        ext = path.suffix.lower()
        if ext == ".mp3":
            try:
                tags = ID3(path)
            except ID3NoHeaderError:
                return None
            val = tags.get("TALB")
            text = str(val.text[0]).strip() if val and val.text else ""
        elif ext in (".m4b", ".m4a", ".mp4"):
            tags = MP4(path).tags or {}
            val = tags.get("\xa9alb")
            text = str(val[0]).strip() if val else ""
        elif ext in (".flac", ".ogg", ".opus"):
            audio = FLAC(path) if ext == ".flac" else OggVorbis(path)
            val = audio.get("album")
            text = str(val[0]).strip() if val else ""
        else:
            return None
    except Exception:  # noqa: BLE001
        return None
    text = re.sub(r"\s*[\(\[]?unabridged[\)\]]?\s*$", "", text, flags=re.I).strip()
    # strip a trailing 'Part N' / ', Book N' so two parts of one album that
    # someone stamped 'Album, Part 1' / 'Album, Part 2' still group together
    text = re.sub(r"[\s,;:_-]+\b(part|pt|book|vol|volume|disc|disk|cd)\s*\d+\s*$",
                  "", text, flags=re.I).strip()
    return text.lower() or None


def split_books_in_dir(files: Sequence[Path]) -> List[List[Path]]:
    """Divide files in one directory into books.

    The embedded ALBUM tag is the authoritative 'which book' signal: chapters
    of one book share an album, distinct books do not. This is checked first,
    because renaming can strip the volume tokens the filename heuristic relies
    on (three tagged books renamed to bare titles look identical to one book by
    filename alone). Falls back to the filename heuristic when albums are
    missing or all identical.
    """
    files = list(files)
    if len(files) < 2:
        return [files]

    keys = [_album_key(f) for f in files]
    known = [k for k in keys if k]
    # Trust distinct album tags to split: chapters share an album, separate
    # books do not. (Survives a rename that strips filename volume tokens.)
    if len(known) >= max(2, len(files) * 0.6) and len(set(known)) >= 2:
        groups: Dict[str, List[Path]] = {}
        for f, k in zip(files, keys):
            groups.setdefault(k or f.name.lower(), []).append(f)
        return [sorted(g, key=natural_key) for _, g in sorted(groups.items())]

    # A shared album (or missing albums) does NOT prove one book: a series name
    # is often stamped into every file's album ('Murderbot Diaries',
    # 'Murderbot Diaries, Book 6'). Let the filenames decide - if they show
    # distinct volumes with distinct titles, that split wins; otherwise the
    # files are treated as one book's chapters.
    return split_distinct_books(files)


def split_distinct_books(files: Sequence[Path]) -> List[List[Path]]:
    """Divide files in one directory into separate books when they clearly are.

    A folder holding several complete single-file books (an author dumping
    'Series 1.m4b', 'Series 2.m4b', ...) must NOT be treated as one multi-file
    book, or they would be renumbered together and renamed onto each other.

    The tricky part: distinct books in a series share a long title prefix, and
    so do chapters of one book. The distinguishing signals:
      - chapters carry Chapter/Track/Part/Epilogue wording, or a NN-NN pattern
      - distinct books each carry a DIFFERENT whole-book volume number and
        (usually) 'Book N' in the name
    Volume-number distinctness is checked BEFORE the shared-prefix test, so a
    series prefix does not mask that these are separate books.
    """
    files = list(files)
    if len(files) < 2:
        return [files]
    names = [f.name for f in files]
    stems = [Path(n).stem for n in names]

    # Strong chapter signal: explicit chapter/part wording on most files.
    chaptery = sum(1 for st in stems
                   if re.search(r"\b(chapter|track|episode|section|prologue|"
                                r"epilogue|credits|disc|disk)\b", st, re.I))
    if chaptery >= max(2, len(stems) * 0.5):
        return [files]

    # Leading track number with a SHARED remaining title ('01 - Title',
    # '02 - Title', '003 Title') -> one book's chapters. This is what the
    # tool's own rename produces, so re-scanning must regroup them.
    lead_num = re.compile(r"^\s*\d{1,3}\s*[-.:_)\s]\s*(.+)$")
    tails = []
    for st in stems:
        mt = lead_num.match(st)
        tails.append(mt.group(1).strip().lower() if mt else None)
    if all(tails) and len(set(tails)) == 1:
        return [files]
    # 'NN-NN' style (03-17) is a disc-track pattern -> one book
    if sum(1 for st in stems if re.search(r"\b\d{1,3}[-_]\d{1,3}\b", st)) \
            >= max(2, len(stems) * 0.5):
        return [files]

    # 'Part N' / 'Pt N' / 'CD N' is a within-book divider. If removing that
    # token leaves the same base for every file, it is one book in parts.
    part_re = re.compile(r"[\s._-]*\b(part|pt|cd|disc|disk)\s*\d+\b", re.I)
    bases = {part_re.sub("", st).strip() for st in stems}
    if len(bases) == 1 and any(part_re.search(st) for st in stems):
        return [files]

    # A shared title stem with a trailing number differing ('The Book 01',
    # 'The Book 02', ...) is ambiguous from the filename alone: it could be one
    # book's parts or distinct volumes. Use the shape of the numbers to decide:
    # a gapless run starting at 1 (1,2,3) reads as parts; gaps or a high start
    # (8,9,11) read as distinct volumes. Only applies without a 'Book' word.
    trail = re.compile(r"[\s._#-]*(\d{1,3})\s*$")
    trail_nums, stem_bases = [], set()
    for st in stems:
        mt = trail.search(st)
        if mt:
            trail_nums.append(int(mt.group(1)))
            stem_bases.add(trail.sub("", st).strip().lower())
    # Shared stem with only a trailing number differing: a gapless run from 0
    # or 1 reads as one book's parts (1,2,3), while gaps or a high start
    # (8,9,11) read as distinct volumes. This is a filename heuristic only;
    # when the files carry an ALBUM tag, split_books_in_dir has already used it
    # and never reaches here, which is the reliable path.
    # A TRAILING 'Book N' / 'Vol N' (the word right before the number, at the
    # end of the name) is a volume marker -> distinct books. 'The Book 01' has
    # 'Book' inside the title, not before the trailing number, so it does not
    # count. This lets 'Series Book 1' / 'Series Book 2' split while
    # 'The Book 01' / '02' / '03' stays one book.
    trailing_vol = all(re.search(r"\b(book|vol|volume)\s*\d{1,3}\s*$", st, re.I)
                       for st in stems)
    shared_stem = (len(stem_bases) == 1 and len(trail_nums) == len(stems))
    if shared_stem and not trailing_vol:
        run = sorted(trail_nums)
        if run == list(range(1, len(run) + 1)) or run == list(range(0, len(run))):
            return [files]        # 1,2,3(,4...) -> parts of one book

    # Distinct whole-book volume numbers -> separate books, one per volume.
    vols = [_volume_of(n) for n in names]
    distinct = {v for v in vols if v is not None}
    have_book_word = sum(1 for st in stems
                         if re.search(r"\b(book|vol|volume)\b", st, re.I))
    all_single_type = all(f.suffix.lower() in (".m4b", ".m4a", ".mp4") for f in files)
    # Distinct TEXT after each volume number means distinct titles, i.e. these
    # are separate books ('... - 6 Fugitive Telemetry' / '... - 7 System
    # Collapse'), not chapters that merely count up ('Track 1' / 'Track 2').
    after_num = []
    for st in stems:
        m = re.search(r"\b\d{1,3}\b[\s._:-]*(.+)$", st)
        after_num.append(m.group(1).strip().lower() if m and m.group(1).strip() else "")
    distinct_titles = len({a for a in after_num if a}) == len([a for a in after_num if a]) \
        and len({a for a in after_num if a}) >= 2
    if len(distinct) >= 2 and (
            len(distinct) == len([v for v in vols if v is not None])) and (
            have_book_word or all_single_type or distinct_titles):
        by_vol: Dict[Any, List[Path]] = {}
        for f, v in zip(files, vols):
            by_vol.setdefault(v if v is not None else f.name, []).append(f)
        return [sorted(g, key=natural_key)
                for _, g in sorted(by_vol.items(),
                                   key=lambda kv: (kv[0] is None, kv[0]))]

    # Otherwise assume one book (chapters sharing a prefix and a running index).
    if _looks_multipart(names):
        return [files]
    return [files]


def title_from_split_filename(stem: str, author: Optional[str],
                              series: Optional[str]) -> str:
    """Isolate the book title from a split-folder filename.

    These look like 'Author - Series - N Title' or 'Author - N - Title'. The
    distinguishing book title is the text AFTER the volume number; everything
    before (author, series name, the number) is shelving context shared with
    the sibling books.
    """
    text = stem.strip()
    # drop a leading author segment ('Martha Wells - ...')
    if author:
        text = re.sub(r"^\s*" + re.escape(author) + r"\s*[-\u2013\u2014:]\s*",
                      "", text, flags=re.I)
    # take whatever follows the first standalone 1-3 digit number: that is the
    # per-book title ('... - 7 System Collapse' -> 'System Collapse')
    m = re.search(r"(?:^|[\s\-\u2013\u2014:_])(\d{1,3})[\s\-\u2013\u2014:._]+(.+)$",
                  text)
    if m and len(m.group(2).strip()) >= 2:
        return m.group(2).strip()
    # no number: drop a leading series prefix if present
    if series:
        stripped = strip_series_prefix(text, series).strip(" -\u2013\u2014:")
        if len(stripped) >= 2:
            return stripped
    return text.strip()


def meta_from_path(book: Book, cfg: Dict[str, Any]) -> Meta:
    """Infer author / series / title / index from the folder layout.

    For a book split out of a shared folder (several single-file books in one
    directory), the folder name is the same for every sibling, so the file's
    own name is the only thing that distinguishes them - use it for the title.
    """
    m = Meta(source="folder")
    parts = book.rel_parts or [book.path.name]
    # series/author come from the folder layout even for a split book
    folder_author = clean_title(parts[0])[0] if len(parts) >= 2 else None
    folder_series = clean_title(parts[-1])[0]
    _, fseries, _ = split_series(folder_series)
    if book.from_split and len(book.files) == 1:
        # volume number from the filename, title from after it
        _, number = clean_title(book.files[0].stem)
        title = title_from_split_filename(book.files[0].stem, folder_author,
                                          fseries or folder_series)
        series, index = fseries, None
    else:
        title_raw = parts[-1]
        title, number = clean_title(title_raw)
        title, series, index = split_series(title)

    if len(parts) >= 2:
        m.author = clean_title(parts[0])[0]
    if len(parts) >= 3 and not series:
        series = clean_title(parts[-2])[0]
    if series and norm_key(series) == norm_key(m.author or ""):
        series = None

    m.title = title or title_raw
    m.series = series
    if index is not None:
        m.series_index = str(index)
    elif number is not None and series:
        m.series_index = str(number)
    m.genre = cfg["genre"]
    return m


# ==========================================================================
# tag input / output
# ==========================================================================

class TagError(RuntimeError):
    pass


# Only Windows can set a file's creation time (SetFileTime). Elsewhere -
# including Linux writing to an SMB share - the server stamps a new creation
# time when a tag write rewrites the file; modified/access times are still kept.
CREATION_TIME_SUPPORTED = os.name == "nt"
CREATION_TIME_NOTE = (
    "Modified and access times are restored after every tag write. The file "
    "creation time can only be restored on Windows; on Linux (including SMB/CIFS "
    "shares) a rewritten file gets a new creation time.")

# Windows FILETIME: 100-nanosecond intervals since 1601-01-01
_FILETIME_EPOCH_DIFF = 116444736000000000


def _set_windows_creation_time(path: Path, ctime_ns: int) -> bool:
    """Restore the NTFS creation timestamp. Best effort, Windows only."""
    if os.name != "nt":
        return False
    try:
        import ctypes
        from ctypes import wintypes

        value = int(ctime_ns // 100) + _FILETIME_EPOCH_DIFF
        ft = wintypes.FILETIME(value & 0xFFFFFFFF, value >> 32)
        handle = ctypes.windll.kernel32.CreateFileW(
            str(path), 256, 0, None, 3, 0x02000000, None)   # FILE_WRITE_ATTRIBUTES
        if handle in (-1, 0xFFFFFFFFFFFFFFFF, None):
            return False
        try:
            ok = ctypes.windll.kernel32.SetFileTime(handle, ctypes.byref(ft), None, None)
        finally:
            ctypes.windll.kernel32.CloseHandle(handle)
        return bool(ok)
    except Exception as exc:  # noqa: BLE001
        log.debug("could not restore creation time on %s: %s", path, exc)
        return False


class PreservedTimes:
    """Capture a file's timestamps and put them back after a write.

    Writing a tag rewrites the file, so the modified time jumps to now and the
    library loses its original chronology. Access and modified times are
    restored everywhere; the NTFS creation time is restored on Windows too.
    """

    def __init__(self, path: Path, enabled: bool = True):
        self.path = path
        self.enabled = enabled
        self.stat: Optional[os.stat_result] = None

    def __enter__(self) -> "PreservedTimes":
        if self.enabled:
            try:
                self.stat = self.path.stat()
            except OSError:
                self.stat = None
        return self

    def __exit__(self, exc_type, exc, tb) -> bool:
        if not self.enabled or self.stat is None or exc_type is not None:
            return False
        try:
            os.utime(self.path, ns=(self.stat.st_atime_ns, self.stat.st_mtime_ns))
        except OSError as exc2:
            log.debug("could not restore mtime on %s: %s", self.path, exc2)
        ctime_ns = getattr(self.stat, "st_birthtime_ns", None)
        if ctime_ns is None and os.name == "nt":
            ctime_ns = int(self.stat.st_ctime * 1_000_000_000)
        if ctime_ns:
            _set_windows_creation_time(self.path, int(ctime_ns))
        return False


# set once from config; the writers are plain functions and this keeps their
# signatures stable
_SERIES_STYLE = ["both"]


def sort_album_value(m: Meta) -> Optional[str]:
    """Album-sort string: 'Series 06 - Title'.

    Plex groups a series with this when the library uses
    'Album sorting: By Name'. The album tag itself stays the book title.
    Zero-padded so book 10 does not sort before book 2.
    """
    # base on the TITLE, not the album: album_template may already contain the
    # series, and prefixing that again gives 'Series 06 - Series 06 - Title'
    base = m.title or m.album
    if not base:
        return None
    if not m.series:
        return base
    if norm_key(base).startswith(norm_key(m.series)):
        return base
    idx = first_int(m.series_index)
    if idx is None:
        return f"{m.series} - {base}"
    return f"{m.series} {idx:02d} - {base}"


def _txxx_map() -> Dict[str, str]:
    return {
        "series": "SERIES",
        "series_index": "SERIES-PART",
        "narrator": "NARRATOR",
        "asin": "ASIN",
        "isbn": "ISBN",
        "subtitle": "SUBTITLE",
        "original_release": "ORIGINAL_RELEASE",
        "audible_url": "AUDIBLE_URL",
        "author_url": "AUTHOR_URL",
        "author": "AUTHOR",
    }


def read_tags(path: Path) -> Meta:
    ext = path.suffix.lower()
    try:
        if ext == ".mp3":
            return _read_id3(path)
        if ext in (".m4b", ".m4a", ".mp4"):
            return _read_mp4(path)
        if ext == ".flac":
            return _read_flac(path)
        if ext == ".ogg":
            return _read_ogg(path)
    except Exception as exc:  # noqa: BLE001 - any tag lib error
        raise TagError(f"{path.name}: {exc}") from exc
    raise TagError(f"unsupported format: {path.name}")


def _demojibake(text: str) -> str:
    """Repair the two common tag corruptions, and flag the unrecoverable one.

    - 'M\u00c3\u00a9ridien'  : UTF-8 bytes wrongly decoded as latin-1. Reversible.
    - 'M\ufffd\ufffdridien' : the accented byte was replaced with U+FFFD before we
      ever saw it - the original character is GONE. We strip the replacement
      chars so the rest of the word is usable as a search hint.
    """
    if not text:
        return text
    if "\ufffd" in text:
        # unrecoverable; drop the replacement markers, leave the rest
        return re.sub(r"\ufffd+", "", text).strip()
    # reversible mojibake: re-encode as latin-1, decode as utf-8
    if re.search(r"[\u00c3\u00c2][\x80-\xbf\u0080-\u00bf\xa0-\xff]", text):
        try:
            fixed = text.encode("latin-1").decode("utf-8")
            # only accept if it reduced the odd-character run
            if fixed and sum(c in "\u00c3\u00c2" for c in fixed) < sum(c in "\u00c3\u00c2" for c in text):
                return fixed
        except (UnicodeEncodeError, UnicodeDecodeError):
            pass
    return text


def _t(frames, key) -> Optional[str]:
    """Read a text frame, joining multiple values readably.

    ID3v2.3 stores several values in one frame separated by '/', and str()
    hands that back verbatim. Deleting the slash later (it is illegal in a
    filename) produced 'Kristen WelchMeredith Mitchell'.
    """
    v = frames.get(key)
    if v is None:
        return None
    values = [str(x).strip() for x in getattr(v, "text", []) if str(x).strip()]
    if len(values) > 1:
        text = ", ".join(values)
    else:
        text = values[0] if values else str(v)
    text = re.sub(r"\s*/\s*", ", ", text) if "/" in text and key in (
        "TPE1", "TPE2", "TCOM", "TIT2") else text
    text = _demojibake(text)
    return text.strip() or None


def _read_id3(path: Path) -> Meta:
    try:
        tags = ID3(path)
    except ID3NoHeaderError:
        return Meta(source="existing")
    m = Meta(source="existing")
    m.album = _t(tags, "TALB")
    m.albumartist = _t(tags, "TPE2")
    m.author = _t(tags, "TPE1") or m.albumartist
    m.title = _t(tags, "TIT2")
    m.subtitle = _t(tags, "TIT3")
    m.track = _t(tags, "TRCK")
    m.disc = _t(tags, "TPOS")
    m.genre = _t(tags, "TCON")
    m.year = _t(tags, "TDRC")
    m.narrator = _t(tags, "TCOM")
    m.publisher = _t(tags, "TPUB")
    m.language = _t(tags, "TLAN")
    for frame in tags.getall("COMM"):
        text = "".join(frame.text).strip()
        if not text:
            continue
        if frame.desc.lower() in ("description", "book description"):
            m.description = text
        elif not m.comment:
            m.comment = text
    rev = {v.upper(): k for k, v in _txxx_map().items()}
    if not m.series and tags.getall("MVNM"):
        m.series = _t(tags, "MVNM")
    if not m.series_index and tags.getall("MVIN"):
        m.series_index = _t(tags, "MVIN")
    for frame in tags.getall("TXXX"):
        key = rev.get((frame.desc or "").upper())
        text = "".join(frame.text).strip()
        if key and text and not getattr(m, key):
            setattr(m, key, text)
    for frame in tags.getall("APIC"):
        if frame.data:
            m.cover = frame.data
            m.cover_mime = frame.mime or "image/jpeg"
            break
    return m


MP4_FREEFORM = "----:com.apple.iTunes:"


def _read_mp4(path: Path) -> Meta:
    tags = MP4(path).tags
    m = Meta(source="existing")
    if tags is None:
        return m

    def g(key):
        v = tags.get(key)
        if not v:
            return None
        val = v[0]
        if isinstance(val, bytes):
            val = val.decode("utf-8", "replace")
        return str(val).strip() or None

    m.album = g("\xa9alb")
    m.albumartist = g("aART")
    m.author = g("\xa9ART") or m.albumartist
    m.title = g("\xa9nam")
    m.genre = g("\xa9gen")
    m.year = g("\xa9day")
    m.narrator = g("\xa9wrt")
    m.description = g("desc") or g("ldes")
    m.comment = g("\xa9cmt")
    m.publisher = g("\xa9pub")
    if tags.get("trkn"):
        t = tags["trkn"][0]
        m.track = f"{t[0]}/{t[1]}" if len(t) > 1 and t[1] else str(t[0])
    if tags.get("disk"):
        d = tags["disk"][0]
        m.disc = f"{d[0]}/{d[1]}" if len(d) > 1 and d[1] else str(d[0])
    for fkey, akey in _txxx_map().items():
        val = g(MP4_FREEFORM + akey)
        if val and not getattr(m, fkey):
            setattr(m, fkey, val)
    if not m.series:
        m.series = g("\xa9mvn")
    if not m.series_index:
        m.series_index = g("\xa9mvi")
    if tags.get("covr"):
        art = tags["covr"][0]
        m.cover = bytes(art)
        m.cover_mime = "image/png" if getattr(art, "imageformat", None) == MP4Cover.FORMAT_PNG else "image/jpeg"
    return m


def _vorbis_read(tags, m: Meta) -> Meta:
    def g(*keys):
        for k in keys:
            v = tags.get(k) or tags.get(k.lower())
            if v:
                return str(v[0]).strip() or None
        return None

    m.album = g("ALBUM")
    m.albumartist = g("ALBUMARTIST")
    m.author = g("ARTIST") or m.albumartist
    m.title = g("TITLE")
    m.subtitle = g("SUBTITLE")
    m.track = g("TRACKNUMBER")
    m.disc = g("DISCNUMBER")
    m.genre = g("GENRE")
    m.year = g("DATE")
    m.narrator = g("COMPOSER", "NARRATOR")
    m.publisher = g("PUBLISHER", "ORGANIZATION")
    m.description = g("DESCRIPTION")
    m.comment = g("COMMENT")
    m.language = g("LANGUAGE")
    m.series = g("SERIES", "MOVEMENTNAME")
    m.series_index = g("SERIES-PART", "SERIESPART", "MOVEMENT")
    m.asin = g("ASIN")
    m.isbn = g("ISBN")
    m.audible_url = g("AUDIBLE_URL")
    m.author_url = g("AUTHOR_URL")
    m.original_release = g("ORIGINAL_RELEASE")
    return m


def _read_flac(path: Path) -> Meta:
    audio = FLAC(path)
    m = _vorbis_read(audio, Meta(source="existing"))
    for pic in audio.pictures:
        if pic.data:
            m.cover, m.cover_mime = pic.data, pic.mime or "image/jpeg"
            break
    return m


def _read_ogg(path: Path) -> Meta:
    audio = OggVorbis(path)
    m = _vorbis_read(audio, Meta(source="existing"))
    blob = audio.get("metadata_block_picture")
    if blob:
        try:
            pic = Picture(base64.b64decode(blob[0]))
            m.cover, m.cover_mime = pic.data, pic.mime or "image/jpeg"
        except Exception:  # noqa: BLE001
            pass
    return m


def write_tags(path: Path, m: Meta, *, overwrite: bool, cover_mode: str,
               track: Optional[int], total: Optional[int], dry_run: bool,
               force_track: bool = False,
               force_fields: Optional[Sequence[str]] = None,
               preserve_times: bool = True) -> List[str]:
    """Write `m` to one file. Returns the list of fields actually written."""
    ext = path.suffix.lower()
    if dry_run:
        return _planned_fields(m, cover_mode)
    with PreservedTimes(path, enabled=preserve_times):
        return _write_dispatch(path, m, ext, overwrite, cover_mode, track, total,
                               force_track, force_fields)


def _write_dispatch(path: Path, m: Meta, ext: str, overwrite: bool, cover_mode: str,
                    track: Optional[int], total: Optional[int], force_track: bool,
                    force_fields: Optional[Sequence[str]]) -> List[str]:
    try:
        if ext == ".mp3":
            return _write_id3(path, m, overwrite, cover_mode, track, total, force_track,
                         set(force_fields or ()))
        if ext in (".m4b", ".m4a", ".mp4"):
            return _write_mp4(path, m, overwrite, cover_mode, track, total, force_track,
                         set(force_fields or ()))
        if ext == ".flac":
            return _write_flac(path, m, overwrite, cover_mode, track, total, force_track,
                          set(force_fields or ()))
        if ext == ".ogg":
            return _write_ogg(path, m, overwrite, cover_mode, track, total, force_track,
                         set(force_fields or ()))
    except Exception as exc:  # noqa: BLE001
        raise TagError(f"{path.name}: {exc}") from exc
    raise TagError(f"unsupported format: {path.name}")


def _planned_fields(m: Meta, cover_mode: str) -> List[str]:
    """Best-effort preview for --dry-run."""
    out = [k for k in FIELDS if getattr(m, k)]
    if m.cover and cover_mode != "keep":
        out.append("cover")
    if cover_mode == "remove":
        out.append("cover:remove")
    return out


def _write_id3(path: Path, m: Meta, overwrite: bool, cover_mode: str,
               track: Optional[int], total: Optional[int],
               force_track: bool = False,
               force_fields: Optional[set] = None) -> List[str]:
    force_fields = force_fields or set()
    style = str(_SERIES_STYLE[0] or "both").lower()
    try:
        tags = ID3(path)
    except ID3NoHeaderError:
        audio = MP3(path)
        audio.add_tags()
        audio.save()
        tags = ID3(path)

    written: List[str] = []

    def setf(frame_cls, key, value, field_name, **kw):
        if not value:
            return
        if (not overwrite and field_name not in force_fields
                and tags.get(key) is not None and str(tags.get(key)).strip()):
            return
        tags.setall(key, [frame_cls(encoding=3, text=[str(value)], **kw)])
        written.append(field_name)

    setf(TALB, "TALB", m.album or m.title, "album")
    setf(TPE2, "TPE2", m.albumartist or m.author, "albumartist")
    setf(TPE1, "TPE1", m.author, "author")
    setf(TIT2, "TIT2", m.title, "title")
    setf(TIT3, "TIT3", m.subtitle, "subtitle")
    setf(TCON, "TCON", m.genre, "genre")
    # A file can carry TDRC *and* TYER/TDAT at once, which tag editors show as
    # "2014\\2014-06-17". mutagen merges them on load, so the duplication is
    # invisible here - rewriting the frame is what clears it. Normalising a
    # date to its year is not a data change, so that case does not need --force;
    # a genuinely different year still does.
    existing_date = str(tags.get("TDRC") or "").strip()
    target_year = str(first_year(m.year) or m.year or "")
    same_year_different_text = bool(
        existing_date and target_year
        and str(first_year(existing_date) or "") == target_year
        and existing_date != target_year)
    if m.year and (overwrite or "year" in force_fields or not existing_date
                   or same_year_different_text):
        # Purge the v2.3 companions. A file carrying both TDRC and TYER/TDAT
        # displays as '2014\\2014-06-17' in tag editors. Stale companions alone
        # are enough reason to rewrite, even when TDRC already looks fine.
        for frame_id in ("TYER", "TDAT", "TDRL", "TORY", "TRDA"):
            tags.delall(frame_id)
        tags.setall("TDRC", [TDRC(encoding=3, text=[target_year])])
        written.append("year")
    setf(TCOM, "TCOM", m.narrator, "narrator")
    setf(TPUB, "TPUB", m.publisher, "publisher")
    setf(TLAN, "TLAN", m.language, "language")

    # sort fields keep Plex ordering sane
    sort_album = sort_album_value(m)
    if sort_album:
        if overwrite or "album" in force_fields or "series" in force_fields \
                or tags.get("TSOA") is None:
            tags.setall("TSOA", [TSOA(encoding=3, text=[sort_album])])
            written.append("sort_album")
    if m.author and (overwrite or tags.get("TSO2") is None):
        tags.setall("TSO2", [TSO2(encoding=3, text=[m.author])])
        tags.setall("TSOP", [TSOP(encoding=3, text=[m.author])])
        written.append("sort_artist")

    if track and (overwrite or force_track or "track" in force_fields
                  or tags.get("TRCK") is None):
        tags.setall("TRCK", [TRCK(encoding=3, text=[f"{track}/{total or track}"])])
        written.append("track")
    if m.disc and (overwrite or "disc" in force_fields
                   or tags.get("TPOS") is None):
        tags.setall("TPOS", [TPOS(encoding=3, text=[str(m.disc)])])
        written.append("disc")

    if m.description:
        have = any(f.desc.lower() == "description" for f in tags.getall("COMM"))
        if overwrite or "description" in force_fields or not have:
            tags.setall("COMM", [c for c in tags.getall("COMM") if c.desc.lower() != "description"])
            tags.add(COMM(encoding=3, lang="eng", desc="description", text=[m.description]))
            written.append("description")

    if m.comment:
        # COMM with an empty description is what tag editors show as "Comment".
        # This was never being written for MP3 at all.
        plain = [c for c in tags.getall("COMM") if not (c.desc or "").strip()]
        if overwrite or "comment" in force_fields or not any(
                "".join(c.text).strip() for c in plain):
            keep = [c for c in tags.getall("COMM") if (c.desc or "").strip()]
            tags.setall("COMM", keep)
            tags.add(COMM(encoding=3, lang="eng", desc="", text=[m.comment]))
            written.append("comment")

    existing_txxx = {(f.desc or "").upper(): f for f in tags.getall("TXXX")}
    for fname, desc in _txxx_map().items():
        value = getattr(m, fname)
        if not value:
            continue
        if fname in ("series", "series_index") and style == "movement":
            continue
        if (not overwrite and fname not in force_fields
                and desc.upper() in existing_txxx):
            continue
        tags.delall(f"TXXX:{desc}")
        tags.add(TXXX(encoding=3, desc=desc, text=[str(value)]))
        written.append(fname)

    if m.series and style in ("movement", "both"):
        if overwrite or "series" in force_fields or not tags.getall("MVNM"):
            tags.setall("MVNM", [MVNM(encoding=3, text=[m.series])])
            written.append("series_movement")
        if m.series_index and (overwrite or "series_index" in force_fields
                               or not tags.getall("MVIN")):
            tags.setall("MVIN", [MVIN(encoding=3, text=[str(m.series_index)])])
            written.append("series_index_movement")

    if cover_mode == "remove":
        if tags.getall("APIC"):
            tags.delall("APIC")
            written.append("cover:removed")
    elif m.cover and cover_mode in ("replace", "auto"):
        has = bool(tags.getall("APIC"))
        if cover_mode == "replace" or not has:
            tags.delall("APIC")
            tags.add(APIC(encoding=3, mime=m.cover_mime or "image/jpeg",
                          type=3, desc="Cover", data=m.cover))
            written.append("cover")

    tags.save(path, v2_version=3)
    return written


def _write_mp4(path: Path, m: Meta, overwrite: bool, cover_mode: str,
               track: Optional[int], total: Optional[int],
               force_track: bool = False,
               force_fields: Optional[set] = None) -> List[str]:
    force_fields = force_fields or set()
    style = str(_SERIES_STYLE[0] or "both").lower()
    audio = MP4(path)
    if audio.tags is None:
        audio.add_tags()
    tags = audio.tags
    written: List[str] = []

    def setf(key, value, field_name, freeform=False):
        if not value:
            return
        if not overwrite and field_name not in force_fields and tags.get(key):
            return
        tags[key] = [str(value).encode("utf-8")] if freeform else [str(value)]
        written.append(field_name)

    setf("\xa9alb", m.album or m.title, "album")
    setf("aART", m.albumartist or m.author, "albumartist")
    setf("\xa9ART", m.author, "author")
    setf("\xa9nam", m.title, "title")
    setf("\xa9gen", m.genre, "genre")
    setf("\xa9day", m.year, "year")
    setf("\xa9wrt", m.narrator, "narrator")
    setf("\xa9pub", m.publisher, "publisher")
    setf("desc", (m.description or "")[:255], "description")
    setf("ldes", m.description, "description_long")
    setf("\xa9cmt", m.comment, "comment")
    sort_album = sort_album_value(m)
    if sort_album:
        if overwrite or "album" in force_fields or "series" in force_fields \
                or not tags.get("soal"):
            tags["soal"] = [sort_album]
            written.append("sort_album")
    setf("soaa", m.albumartist or m.author, "sort_albumartist")

    if track and (overwrite or force_track or "track" in force_fields
                  or not tags.get("trkn")):
        tags["trkn"] = [(track, total or track)]
        written.append("track")
    if m.disc and (overwrite or "disc" in force_fields or not tags.get("disk")):
        d = first_int(m.disc) or 1
        tags["disk"] = [(d, d)]
        written.append("disc")

    for fname, akey in _txxx_map().items():
        setf(MP4_FREEFORM + akey, getattr(m, fname), fname, freeform=True)

    if m.series and style in ("movement", "both"):
        setf("\xa9mvn", m.series, "series_movement")
        if m.series_index:
            if overwrite or "series_index" in force_fields or not tags.get("\xa9mvi"):
                try:
                    tags["\xa9mvi"] = [int(first_int(m.series_index) or 0)]
                    written.append("series_index_movement")
                except Exception:  # noqa: BLE001
                    pass

    if cover_mode == "remove":
        if tags.get("covr"):
            del tags["covr"]
            written.append("cover:removed")
    elif m.cover and cover_mode in ("replace", "auto"):
        if cover_mode == "replace" or not tags.get("covr"):
            fmt = MP4Cover.FORMAT_PNG if (m.cover_mime or "").endswith("png") else MP4Cover.FORMAT_JPEG
            tags["covr"] = [MP4Cover(m.cover, imageformat=fmt)]
            written.append("cover")

    audio.save()
    return written


def _vorbis_write(tags, m: Meta, overwrite: bool, track, total,
                  force_track: bool = False,
                  force_fields: Optional[set] = None) -> List[str]:
    force_fields = force_fields or set()
    style = str(_SERIES_STYLE[0] or "both").lower()
    written: List[str] = []

    def setf(key, value, field_name):
        if not value:
            return
        if not overwrite and field_name not in force_fields and tags.get(key):
            return
        tags[key] = [str(value)]
        written.append(field_name)

    setf("ALBUM", m.album or m.title, "album")
    sort_album = sort_album_value(m)
    if sort_album:
        if overwrite or "album" in force_fields or "series" in force_fields \
                or not tags.get("ALBUMSORT"):
            tags["ALBUMSORT"] = [sort_album]
            written.append("sort_album")
    setf("ALBUMARTIST", m.albumartist or m.author, "albumartist")
    setf("ARTIST", m.author, "author")
    setf("TITLE", m.title, "title")
    setf("SUBTITLE", m.subtitle, "subtitle")
    setf("GENRE", m.genre, "genre")
    setf("DATE", m.year, "year")
    setf("COMPOSER", m.narrator, "narrator")
    setf("NARRATOR", m.narrator, "narrator_x")
    setf("PUBLISHER", m.publisher, "publisher")
    setf("DESCRIPTION", m.description, "description")
    setf("COMMENT", m.comment, "comment")
    setf("LANGUAGE", m.language, "language")
    if style in ("movement", "both"):
        setf("MOVEMENTNAME", m.series, "series_movement")
        setf("MOVEMENT", m.series_index, "series_index_movement")
    setf("SERIES", m.series, "series")
    setf("SERIES-PART", m.series_index, "series_index")
    setf("ASIN", m.asin, "asin")
    setf("ISBN", m.isbn, "isbn")
    setf("AUDIBLE_URL", m.audible_url, "audible_url")
    setf("AUTHOR_URL", m.author_url, "author_url")
    setf("ORIGINAL_RELEASE", m.original_release, "original_release")
    if track and (overwrite or force_track or "track" in force_fields
                  or not tags.get("TRACKNUMBER")):
        tags["TRACKNUMBER"] = [str(track)]
        tags["TRACKTOTAL"] = [str(total or track)]
        written.append("track")
    if m.disc and (overwrite or "disc" in force_fields
                   or not tags.get("DISCNUMBER")):
        tags["DISCNUMBER"] = [str(first_int(m.disc) or 1)]
        written.append("disc")
    return written


def _make_picture(m: Meta) -> Picture:
    pic = Picture()
    pic.data = m.cover
    pic.type = 3
    pic.mime = m.cover_mime or "image/jpeg"
    pic.desc = "Cover"
    if HAVE_PIL:
        try:
            with Image.open(_io.BytesIO(m.cover)) as im:
                pic.width, pic.height = im.size
                pic.depth = 24
        except Exception:  # noqa: BLE001
            pass
    return pic


def _write_flac(path: Path, m: Meta, overwrite: bool, cover_mode: str, track, total,
                force_track: bool = False,
                force_fields: Optional[set] = None) -> List[str]:
    audio = FLAC(path)
    written = _vorbis_write(audio, m, overwrite, track, total, force_track, force_fields)
    if cover_mode == "remove":
        if audio.pictures:
            audio.clear_pictures()
            written.append("cover:removed")
    elif m.cover and cover_mode in ("replace", "auto"):
        if cover_mode == "replace" or not audio.pictures:
            audio.clear_pictures()
            audio.add_picture(_make_picture(m))
            written.append("cover")
    audio.save()
    return written


def _write_ogg(path: Path, m: Meta, overwrite: bool, cover_mode: str, track, total,
               force_track: bool = False,
               force_fields: Optional[set] = None) -> List[str]:
    audio = OggVorbis(path)
    written = _vorbis_write(audio, m, overwrite, track, total, force_track, force_fields)
    if cover_mode == "remove":
        if audio.get("metadata_block_picture"):
            del audio["metadata_block_picture"]
            written.append("cover:removed")
    elif m.cover and cover_mode in ("replace", "auto"):
        if cover_mode == "replace" or not audio.get("metadata_block_picture"):
            audio["metadata_block_picture"] = [
                base64.b64encode(_make_picture(m).write()).decode("ascii")]
            written.append("cover")
    audio.save()
    return written


def read_book_tags(book: Book) -> Meta:
    """Read the first readable file, then fill gaps from the rest."""
    merged = Meta(source="existing")
    for f in book.files[:8]:
        try:
            m = read_tags(f)
        except TagError as exc:
            log.debug("tag read failed: %s", exc)
            continue
        merged.merge_from(m, overwrite=False)
    drop_junk(merged)
    # per-file track numbers are meaningless at book level, and per-file
    # titles are chapter names - the album is the book
    merged.track = None
    if merged.album:
        merged.title = merged.album
    return merged


# ==========================================================================
# metadata providers
# ==========================================================================

class RateLimiter:
    def __init__(self, min_interval: float):
        self.min_interval = min_interval
        self._lock = threading.Lock()
        self._last = 0.0

    def wait(self) -> None:
        with self._lock:
            delta = time.monotonic() - self._last
            if delta < self.min_interval:
                time.sleep(self.min_interval - delta)
            self._last = time.monotonic()


_DUMP_LOCK = threading.Lock()
_DUMP_SEQ = [0]


def dump_payload(cfg: Dict[str, Any], label: str, url: str, payload: Any) -> None:
    """Write a provider's raw response to disk for inspection."""
    if not cfg.get("debug_data"):
        return
    try:
        with _DUMP_LOCK:
            _DUMP_SEQ[0] += 1
            seq = _DUMP_SEQ[0]
            out_dir = Path(cfg["log_dir"]) / "payloads" / dt.date.today().isoformat()
            out_dir.mkdir(parents=True, exist_ok=True)
            path = out_dir / f"{seq:04d}-{re.sub(r'[^a-z0-9]+', '-', label.lower())}.json"
            path.write_text(json.dumps({"url": url, "response": payload},
                                       indent=2, ensure_ascii=False), encoding="utf-8")
        log.debug("payload dumped: %s", path)
    except Exception as exc:  # noqa: BLE001
        log.debug("payload dump failed: %s", exc)


def http_json(url: str, cfg: Dict[str, Any], limiter: Optional[RateLimiter] = None,
              label: str = "http") -> Optional[Any]:
    if not cfg["network"]:
        return None
    if limiter:
        limiter.wait()
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT,
                                               "Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=cfg["request_timeout"],
                                    context=ssl_context(cfg)) as resp:
            payload = json.loads(resp.read().decode("utf-8", "replace"))
        log.debug("%s %s -> %d byte(s)", label, url, len(json.dumps(payload)))
        dump_payload(cfg, label, url, payload)
        return payload
    except Exception as exc:  # noqa: BLE001
        log.debug("HTTP failed %s: %s", url, exc)
        return None


def http_bytes(url: str, cfg: Dict[str, Any], limiter: Optional[RateLimiter] = None) -> Optional[Tuple[bytes, str]]:
    if not cfg["network"]:
        return None
    if limiter:
        limiter.wait()
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    try:
        with urllib.request.urlopen(req, timeout=cfg["request_timeout"],
                                    context=ssl_context(cfg)) as resp:
            data = resp.read()
            mime = resp.headers.get_content_type() or "image/jpeg"
        if len(data) < 2048:
            return None
        return data, mime
    except Exception as exc:  # noqa: BLE001
        log.debug("cover fetch failed %s: %s", url, exc)
        return None


class Provider:
    name = "base"

    def __init__(self, cfg: Dict[str, Any]):
        self.cfg = cfg

    def lookup(self, hint: Meta) -> Optional[Meta]:  # pragma: no cover - interface
        raise NotImplementedError

    @staticmethod
    def title_variants(title: str) -> List[str]:
        """A title plus the plausible 'just the book' part of it.

        Audible names series entries 'Warriors: Omen of the Stars #6: The Last
        Hope'. Compared whole against a folder's 'The Last Hope' that scores
        58, so the right book gets thrown away. The trailing segment is
        compared too.
        """
        out = [title]
        m = re.search(r"#\s*\d+\s*[:\-\u2013\u2014]\s*(.+)$", title)
        if m and len(m.group(1).strip()) >= 4:
            out.append(m.group(1).strip())
        if ":" in title:
            tail = title.rsplit(":", 1)[-1].strip()
            if len(tail) >= 4:
                out.append(tail)
            head = title.split(":", 1)[0].strip()
            if len(head) >= 4:
                out.append(head)
        return list(dict.fromkeys(out))

    @staticmethod
    def title_score(a: str, b: str) -> float:
        """Blend token-set with sequence similarity.

        token_set alone rates 'Foundation and Earth' against 'Foundation' at
        100, because one token set contains the other - so a series opener
        swallows every later volume. The sequence term restores length
        sensitivity while still tolerating reordering and subtitles.
        """
        return 0.35 * ratio(a, b) + 0.65 * ratio_strict(a, b)

    def score(self, hint: Meta, title: str, author: Optional[str]) -> float:
        """Title decides; the author can corroborate but must not veto.

        Audiobook files routinely carry a series name or the narrator in
        TPE1/TPE2. Weighting that at 30% turned a perfect title match into a
        78 and threw away the right book, so a disagreeing author is now a
        small penalty rather than a third of the score.
        """
        hint_title = strip_title_suffix(hint.title or "")
        s = max(self.title_score(hint_title, variant)
                for variant in self.title_variants(title))
        if hint.author and author:
            a = ratio(hint.author, author)
            if a >= 60:
                s = 0.75 * s + 0.25 * a
            else:
                s = max(0.0, s - 8.0)
        return s

    @staticmethod
    @staticmethod
    def _strip_suffix(title: str) -> str:
        return strip_title_suffix(title)

    @staticmethod
    def clean_hint_title(hint: Meta) -> Optional[str]:
        """Strip a '<Series> 07 - ' prefix before comparing anything.

        The folder may call it 'Foundation Series' while the album prefix says
        'Foundation', so collection words are trimmed and each variant tried.
        """
        if not hint.title:
            return hint.title
        candidates: List[str] = []
        if hint.series:
            candidates.append(hint.series)
        if hint.rel_path:
            parts = [x for x in hint.rel_path.replace("\\", "/").split("/") if x]
            if len(parts) >= 2:
                candidates.append(clean_title(parts[-2])[0])
        extra = []
        for c in candidates:
            trimmed = re.sub(r"\s+(series|saga|trilogy|novels?|books?|collection|cycle)$",
                             "", c, flags=re.I).strip()
            if trimmed and trimmed != c:
                extra.append(trimmed)
        candidates += extra

        title = hint.title
        for c in candidates:
            out = strip_series_prefix(title, c)
            if out != title:
                title = out
                break
        title = strip_series_prefix(title, None)

        # Shelf-keeping noise people put in album tags and folder names:
        #   'Book 9 (Special) - Leigh Bardugo - The Lives of Saints'
        #   'Shadow and Bone (The Grisha #1) by Leigh Bardugo'
        before = None
        while before != title:
            before = title
            title = re.sub(r"^\s*(?:book|bk|vol|volume|part)\s*\d+\s*"
                           r"(?:[\(\[][^)\]]*[\)\]])?\s*[" + DASHES + r":]\s*",
                           "", title, flags=re.I)
            if hint.author:
                for name in [x.strip() for x in str(hint.author).split(",") if x.strip()]:
                    title = re.sub(r"^\s*" + re.escape(name) + r"\s*[" + DASHES + r":]\s*",
                                   "", title, flags=re.I)
                    title = re.sub(r"\s*\bby\s+" + re.escape(name) + r"\s*$",
                                   "", title, flags=re.I)
            title = re.sub(r"\s*[\(\[][^)\]]*#\s*\d+[^)\]]*[\)\]]\s*", " ", title)
            # shelf shorthand: 'SoS1 - The Shadow of Saganami'
            title = re.sub(r"^\s*[A-Za-z]{2,6}\s?\d{1,3}\s*[" + DASHES + r":]\s+",
                           "", title)
            title = title.strip(" " + DASHES + ",:")

        title = strip_title_suffix(title)
        return title or hint.title


class OpenAudibleProvider(Provider):
    """Reads the local OpenAudible library JSON. No Audible login required.

    Real OpenAudible schema (verified against an exported books.json):
        title, title_short, author, narrated_by, publisher, summary (HTML),
        release_date, series_name, series_sequence, asin, language, genre,
        filename / key  -> the book's path relative to the audiobook folder
    """
    name = "openaudible"

    def __init__(self, cfg):
        super().__init__(cfg)
        self._index: List[Dict[str, Any]] = []
        self._by_path: Dict[str, Dict[str, Any]] = {}
        self._by_asin: Dict[str, Dict[str, Any]] = {}
        self._base: Optional[Path] = None
        self.sources: List[Tuple[Path, int]] = []
        self._art: Optional[Dict[str, Path]] = None
        self.art_files = 0
        self._art_lock = threading.Lock()
        self._loaded = False
        self._lock = threading.Lock()

    # -- discovery --------------------------------------------------------
    def _candidates(self) -> List[Path]:
        out: List[Path] = []
        if self.cfg["openaudible_dir"]:
            out.append(Path(self.cfg["openaudible_dir"]).expanduser())
        home = Path.home()
        out += [home / "OpenAudible", home / "Documents" / "OpenAudible",
                Path("C:/OpenAudible")]
        return out

    def _json_paths(self) -> List[Path]:
        paths: List[Path] = []
        configured = self.cfg["openaudible_json"]
        if configured:
            if isinstance(configured, str):
                configured = [configured]
            for c in configured:
                paths.append(Path(str(c)).expanduser())
        for base in self._candidates():
            paths += [base / "books.json", base / "books" / "books.json",
                      base / "library.json"]
        return paths

    def _load(self) -> None:
        """Load and MERGE every library JSON found.

        OpenAudible ships a slim books.json (title/author/filename/dates) and a
        much richer export (narrator, publisher, summary, series, ASIN). Reading
        only the first one found silently loses most of the metadata, so every
        source is merged: earlier sources win, later ones fill the gaps.
        """
        with self._lock:
            if self._loaded:
                return
            self._loaded = True
            tried: List[str] = []
            merged: Dict[str, Dict[str, Any]] = {}
            order: List[str] = []
            self.sources: List[Tuple[Path, int]] = []

            for p in self._json_paths():
                tried.append(str(p))
                if not p.is_file():
                    continue
                try:
                    data = json.loads(p.read_text(encoding="utf-8", errors="replace"))
                except Exception as exc:  # noqa: BLE001
                    log.warning("OpenAudible: could not parse %s: %s", p, exc)
                    continue
                if isinstance(data, dict):
                    data = data.get("books") or data.get("library") or []
                if not isinstance(data, list) or not data:
                    log.warning("OpenAudible: %s contained no book entries", p)
                    continue

                for e in data:
                    if not isinstance(e, dict):
                        continue
                    # identity must be the folder path: the slim books.json
                    # has no ASIN, so keying on ASIN splits one book into two
                    ident = (self._path_key(str(e.get("filename") or e.get("key") or ""))
                             or str(e.get("asin") or "").strip())
                    if not ident:
                        continue
                    if ident in merged:
                        for k, v in e.items():          # fill gaps only
                            if merged[ident].get(k) in (None, "", []) and v not in (None, "", []):
                                merged[ident][k] = v
                    else:
                        merged[ident] = dict(e)
                        order.append(ident)
                self.sources.append((p, len(data)))
                if self._base is None:
                    self._base = p.parent

            if not merged:
                log.warning("OpenAudible: no library JSON found - provider inactive. "
                            "Looked in: %s. Set 'openaudible_json' or 'openaudible_dir' "
                            "in the config to point at it.", "; ".join(tried))
                return

            self._index = [merged[i] for i in order]
            for e in self._index:
                asin = str(e.get("asin") or "").strip()
                if asin:
                    self._by_asin[asin] = e
                for field_name in ("filename", "key"):
                    rel = str(e.get(field_name) or "").strip()
                    if rel:
                        self._by_path[self._path_key(rel)] = e
            log.info("OpenAudible: %d book(s) from %d source(s): %s",
                     len(self._index), len(self.sources),
                     ", ".join(str(p) for p, _ in self.sources))

    # -- what did the library actually give us? ---------------------------
    USEFUL_FIELDS = ("title", "author", "narrated_by", "publisher", "summary",
                     "release_date", "series_name", "series_sequence", "asin",
                     "language")

    def coverage(self) -> Dict[str, int]:
        out: Dict[str, int] = {}
        for f in self.USEFUL_FIELDS:
            out[f] = sum(1 for e in self._index if e.get(f) not in (None, "", []))
        return out

    # -- matching ---------------------------------------------------------
    @staticmethod
    def _path_key(rel: str) -> str:
        rel = rel.replace("\\", "/").strip("/ ")
        return norm_key(rel.replace("/", " "))

    def _find(self, hint: Meta) -> Tuple[Optional[Dict[str, Any]], float, str]:
        if hint.asin and hint.asin in self._by_asin:
            return self._by_asin[hint.asin], 100.0, "asin"

        # OpenAudible records each book's folder path - an exact structural
        # match beats any amount of fuzzy title guessing
        if hint.rel_path:
            key = self._path_key(hint.rel_path)
            if key and key in self._by_path:
                return self._by_path[key], 100.0, "path"
            if key:
                best, score = None, 0.0
                for pkey, entry in self._by_path.items():
                    r = ratio_strict(key, pkey)
                    if r > score:
                        best, score = entry, r
                # near-exact only: a differing volume number must not match
                if best is not None and score >= 97.0:
                    return best, score, "path~"

        probe = dataclasses.replace(hint)
        probe.title = self.clean_hint_title(hint)
        best, best_score = None, 0.0
        for entry in self._index:
            title = str(entry.get("title") or entry.get("title_short") or "")
            s = self.score(probe, title, str(entry.get("author") or ""))
            if s > best_score:
                best, best_score = entry, s
        return best, best_score, "title"

    def lookup(self, hint: Meta) -> Optional[Meta]:
        self._load()
        if not self._index:
            return None
        best, score, how = self._find(hint)
        # a title-only hit is the weakest evidence there is: 'Foundation and
        # Empire' scores 88 against 'Foundation and Earth' once the author
        # agrees, which is a wrong book, not a match. Demand more.
        floor = self.cfg["match_threshold"]
        if how == "title":
            floor = max(floor, self.cfg["title_only_threshold"])
        if not best or score < floor:
            if best:
                log.debug("openaudible: best candidate %r scored %.0f via %s "
                          "(floor %.0f) - rejected", best.get("title"), score, how, floor)
            return None

        def g(*keys) -> Optional[str]:
            for k in keys:
                v = best.get(k)
                if v not in (None, "", []):
                    return str(v).strip() or None
            return None

        m = Meta(source=self.name)
        m.title = g("title", "title_short")
        m.subtitle = g("subtitle")
        m.author = g("author")
        m.narrator = g("narrated_by", "narratedBy", "narrator")
        m.publisher = g("publisher")
        m.description = strip_html(g("summary", "description") or "") or None
        m.asin = g("asin")
        m.language = norm_language(g("language"))
        m.series = g("series_name", "series")
        idx = g("series_sequence", "book_number")
        m.series_index = str(first_int(idx)) if first_int(idx) is not None else None
        release = g("release_date", "pubDate", "purchase_date")
        y = first_year(release)
        m.year = str(y) if y else None
        m.original_release = release
        if self.cfg["openaudible_genre"]:
            genre = g("genre")
            if genre:
                # "Literature & Fiction:Classics" -> most specific leaf
                m.genre = genre.split(":")[-1].strip() or None
        alink = g("author_link")
        if alink and alink.startswith("http"):
            m.author_url = alink
        link = g("info_link")
        if link and link.startswith("http"):
            m.audible_url = link
        elif m.asin:
            m.audible_url = "https://www.audible.com/pd/" + m.asin

        got = self._cover_for(best, m.asin)
        if got:
            m.cover, m.cover_mime = got

        m.match_score = score
        log.debug("openaudible matched %r via %s (%.0f)", m.title, how, score)
        return m

    # -- cover art on disk ------------------------------------------------
    ART_DIRS = ("art", "images", "covers", "thumbs", "Art", "Images")

    def _art_roots(self) -> List[Path]:
        roots: List[Path] = []
        if self.cfg["openaudible_art_dir"]:
            roots.append(Path(self.cfg["openaudible_art_dir"]).expanduser())
        bases: List[Path] = []
        if self._base:
            bases.append(self._base)
        bases += self._candidates()
        for base in bases:
            for sub in self.ART_DIRS:
                d = base / sub
                if d.is_dir():
                    roots.append(d)
        seen, out = set(), []
        for r in roots:
            key = str(r).lower()
            if key not in seen and r.is_dir():
                seen.add(key)
                out.append(r)
        return out

    def _build_art_index(self) -> None:
        """OpenAudible nests cover art in subdirectories under art\\, so walk it."""
        if self._art is not None:
            return
        index: Dict[str, Path] = {}
        count = 0
        for root in self._art_roots():
            for dirpath, dirnames, filenames in os.walk(root):
                dirnames[:] = [d for d in dirnames if not d.startswith(".")]
                for fn in filenames:
                    ext = Path(fn).suffix.lower()
                    if ext not in COVER_EXTS:
                        continue
                    p = Path(dirpath) / fn
                    stem = Path(fn).stem
                    count += 1
                    for k in (stem.lower(), norm_key(stem)):
                        if k and k not in index:
                            index[k] = p
        self._art = index
        self.art_files = count
        if count:
            log.info("OpenAudible: indexed %d cover image(s) under %s", count,
                     ", ".join(str(r) for r in self._art_roots()))

    def _cover_for(self, entry: Dict[str, Any],
                   asin: Optional[str]) -> Optional[Tuple[bytes, str]]:
        with self._art_lock:
            self._build_art_index()
        index = self._art or {}

        rel = str(entry.get("filename") or entry.get("key") or "").strip("/ ")
        folder = rel.replace("\\", "/").rstrip("/").split("/")[-1] if rel else ""
        title = str(entry.get("title") or entry.get("title_short") or "")

        probes: List[str] = []
        if asin:
            probes += [asin.lower(), norm_key(asin)]
        for cand in (title, folder, clean_title(folder)[0] if folder else ""):
            if cand:
                probes += [cand.lower(), norm_key(cand)]

        for key in probes:
            hit = index.get(key)
            if hit:
                try:
                    mime = "image/png" if hit.suffix.lower() == ".png" else "image/jpeg"
                    return hit.read_bytes(), mime
                except OSError:
                    continue

        # finally, a cover sitting inside the book's own folder
        for root in ([self._base] if self._base else []) + self._candidates():
            if not rel:
                break
            book_dir = root / rel
            if book_dir.is_dir():
                for stem in COVER_NAMES:
                    for ext in COVER_EXTS:
                        p = book_dir / (stem + ext)
                        if p.is_file():
                            try:
                                return p.read_bytes(), ("image/png" if ext == ".png"
                                                        else "image/jpeg")
                            except OSError:
                                pass
        return None


AUDIBLE_DOMAINS = {
    "us": "api.audible.com", "ca": "api.audible.ca", "uk": "api.audible.co.uk",
    "au": "api.audible.com.au", "fr": "api.audible.fr", "de": "api.audible.de",
    "jp": "api.audible.co.jp", "it": "api.audible.it", "es": "api.audible.es",
    "in": "api.audible.in", "br": "api.audible.com.br",
}

AUDIBLE_GROUPS = ("contributors,media,product_attrs,product_desc,"
                  "product_extended_attrs,series,category_ladders")
AUDIBLE_IMAGE_SIZES = "500,1000,2400"


class AudibleProvider(Provider):
    """Audible's own catalog endpoint - no account, no API key.

    This is the same unauthenticated /1.0/catalog/products service that
    Audiobookshelf and the audnexus project use. It is not a documented,
    supported public API: fields can move and it can rate-limit, so every
    call fails soft and the chain carries on to the next provider.
    """
    name = "audible"
    limiter = RateLimiter(0.9)

    def _host(self) -> str:
        region = str(self.cfg["audible_region"] or "us").lower()
        return AUDIBLE_DOMAINS.get(region, AUDIBLE_DOMAINS["us"])

    def fetch_by_asin(self, asin: str) -> Optional[Dict[str, Any]]:
        url = (f"https://{self._host()}/1.0/catalog/products/{urllib.parse.quote(asin)}"
               f"?response_groups={AUDIBLE_GROUPS}&image_sizes={AUDIBLE_IMAGE_SIZES}")
        data = http_json(url, self.cfg, self.limiter, "audible-asin")
        if isinstance(data, dict):
            return data.get("product")
        return None

    def _attempts(self, title: str,
                  author: Optional[str]) -> List[Tuple[str, Dict[str, str]]]:
        """Query strategies, best first.

        keywords comes FIRST because Audible's own site search is keyword
        based. The `title` parameter matches the product's full title, and an
        audiobook's real title is often 'Warriors: Omen of the Stars #6: The
        Last Hope' - searching title='The Last Hope' returns nothing at all.
        """
        out: List[Tuple[str, Dict[str, str]]] = []
        seen: set = set()

        def add(label: str, extra: Dict[str, str]) -> None:
            key = tuple(sorted(extra.items()))
            if key not in seen and all(extra.values()):
                seen.add(key)
                out.append((label, extra))

        if author:
            add("keywords+author", {"keywords": f"{title} {author}"})
        add("keywords", {"keywords": title})
        if author:
            add("title+author", {"title": title, "author": author})
        add("title", {"title": title})
        return out

    def search(self, title: str, author: Optional[str]) -> List[Dict[str, Any]]:
        base = {
            "num_results": "20",
            "products_sort_by": "Relevance",
            "response_groups": AUDIBLE_GROUPS,
            "image_sizes": AUDIBLE_IMAGE_SIZES,
        }
        for label, extra in self._attempts(title, author):
            params = dict(base, **extra)
            url = (f"https://{self._host()}/1.0/catalog/products?"
                   + urllib.parse.urlencode(params))
            data = http_json(url, self.cfg, self.limiter, f"audible-{label}")
            products = [p for p in ((data or {}).get("products") or [])
                        if isinstance(p, dict)]
            log.debug("audible search [%s] %s -> %d result(s)", label,
                      {k: v for k, v in extra.items()}, len(products))
            if products:
                if label != self._attempts(title, author)[0][0]:
                    log.debug("audible: strategy %r succeeded after earlier ones failed",
                              label)
                return products
        return []

    @staticmethod
    def names(product: Dict[str, Any], key: str) -> Optional[str]:
        vals = product.get(key) or []
        out = [str(v.get("name")).strip() for v in vals
               if isinstance(v, dict) and v.get("name")]
        return ", ".join(dict.fromkeys(out)) or None

    def to_meta(self, product: Dict[str, Any], want_cover: bool = True) -> Meta:
        m = Meta(source=self.name)
        m.title = (str(product.get("title") or "").strip() or None)
        m.subtitle = (str(product.get("subtitle") or "").strip() or None)
        m.author = self.names(product, "authors")
        m.narrator = self.names(product, "narrators")
        m.publisher = (str(product.get("publisher_name") or "").strip() or None)
        summary = product.get("publisher_summary") or product.get("merchandising_summary")
        m.description = strip_html(str(summary or "")) or None
        m.asin = (str(product.get("asin") or "").strip() or None)
        m.language = norm_language(product.get("language"))
        release = (product.get("release_date") or product.get("issue_date")
                   or product.get("publication_datetime"))
        m.original_release = str(release) if release else None
        y = first_year(release)
        m.year = str(y) if y else None

        series_for_title = None
        series = product.get("series") or []
        if isinstance(series, list) and series:
            first = series[0] if isinstance(series[0], dict) else {}
            m.series = str(first.get("title") or "").strip() or None
            seq = first.get("sequence")
            n = first_int(seq)
            m.series_index = str(n) if n is not None else None
        series_for_title = m.series
        if not m.series:
            rel = product.get("relationships") or []
            for r in rel:
                if isinstance(r, dict) and r.get("relationship_type") == "series":
                    m.series = str(r.get("title") or "").strip() or None
                    n = first_int(r.get("sequence"))
                    m.series_index = str(n) if n is not None else m.series_index
                    break

        if self.cfg["audible_genre"]:
            ladders = product.get("category_ladders") or []
            leaf = None
            for lad in ladders:
                steps = (lad or {}).get("ladder") or []
                if steps:
                    leaf = str(steps[-1].get("name") or "").strip() or leaf
            if leaf:
                m.genre = leaf

        # Audible names series entries 'Warriors: Omen of the Stars #6: The
        # Last Hope'. Keep the book's own title in the album tag; the series
        # already has its own fields.
        if m.title and self.cfg.get("strip_series_from_title", True):
            cleaned = clean_book_title(m.title, series_for_title,
                                       first_int(m.series_index))
            if cleaned and cleaned != m.title:
                log.debug("audible: title %r -> %r", m.title, cleaned)
                m.title = cleaned

        if m.asin:
            m.audible_url = f"https://www.audible.com/pd/{m.asin}"
        authors = product.get("authors") or []
        if authors and isinstance(authors[0], dict):
            a_asin = str(authors[0].get("asin") or "").strip()
            a_name = str(authors[0].get("name") or "").strip()
            if a_asin and a_name:
                slug = urllib.parse.quote(a_name.replace(" ", "+"), safe="+")
                m.author_url = f"https://www.audible.com/author/{slug}/{a_asin}"

        if want_cover:
            m.cover, m.cover_mime = self.fetch_cover(product)
        return m

    def query_titles(self, hint: Meta) -> List[str]:
        """Ordered search terms to try. The tag is not always the best query."""
        out: List[str] = []

        def add(value: Optional[str]) -> None:
            value = (value or "").strip()
            if value and not is_junk_value(value) and value not in out:
                out.append(value)

        # 1. cleaned album/title tag (best signal) - suffix stripped
        add(self.clean_hint_title(hint))
        # 2. the album tag stripped of series/edition cruft, directly
        if hint.album:
            add(strip_title_suffix(hint.album))
        if hint.title:
            add(strip_title_suffix(hint.title))
        # 3. folder-derived title, cleaned then raw
        if hint.rel_path:
            parts = [x for x in str(hint.rel_path).replace("\\", "/").split("/") if x]
            if parts:
                folder_title = clean_title(parts[-1])[0]
                probe = dataclasses.replace(hint)
                probe.title = folder_title
                add(self.clean_hint_title(probe))
                add(strip_title_suffix(folder_title))
                add(folder_title)
        # 4. raw tag as a last resort
        add(hint.title)
        return out

    def candidates(self, hint: Meta, top: int = 8) -> List[Tuple[float, Dict[str, Any]]]:
        """Scored search results, best first - used by the interactive prompt."""
        scored: List[Tuple[float, Dict[str, Any]]] = []
        seen: set = set()
        for title in self.query_titles(hint):
            probe = dataclasses.replace(hint)
            probe.title = title
            for prod in self.search(title, hint.author):
                asin = str(prod.get("asin") or "")
                if asin and asin in seen:
                    continue
                seen.add(asin)
                s = self.score(probe, str(prod.get("title") or ""),
                               self.names(prod, "authors") or "")
                scored.append((s, prod))
            if scored and max(x[0] for x in scored) >= 100:
                break
        scored.sort(key=lambda t: -t[0])
        return scored[:top]

    def probe(self, title: str, author: Optional[str] = None) -> Tuple[bool, str]:
        """Live connectivity check. Surfaces the error rather than swallowing it."""
        params = {"num_results": "3", "products_sort_by": "Relevance",
                  "response_groups": AUDIBLE_GROUPS, "title": title}
        if author:
            params["author"] = author
        url = f"https://{self._host()}/1.0/catalog/products?" + urllib.parse.urlencode(params)
        req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT,
                                                   "Accept": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=self.cfg["request_timeout"],
                                        context=ssl_context(self.cfg)) as resp:
                payload = json.loads(resp.read().decode("utf-8", "replace"))
                code = resp.status
        except Exception as exc:  # noqa: BLE001
            return False, f"{type(exc).__name__}: {exc}"
        products = payload.get("products") or []
        if not products:
            return False, f"HTTP {code} but zero products returned"
        lines = []
        for prod in products[:3]:
            lines.append("      {} | {} | {} | {}".format(
                prod.get("title"), self.names(prod, "authors"),
                self.names(prod, "narrators"), prod.get("release_date")))
        return True, f"HTTP {code}, {len(products)} result(s)\n" + "\n".join(lines)

    def fetch_cover(self, product: Dict[str, Any]) -> Tuple[Optional[bytes], Optional[str]]:
        """Largest available Audible cover.

        Amazon's CDN encodes the edge length in the filename (._SL1000_.), so a
        bigger variant can be requested directly even when the API only
        returned a small one.
        """
        images = product.get("product_images") or {}
        urls: List[str] = []
        for size in sorted(images.keys(), key=lambda k: first_int(k) or 0, reverse=True):
            val = images.get(size)
            if val:
                urls.append(str(val))
        if not urls:
            return None, None

        best = urls[0].replace("http://", "https://")
        wanted = int(self.cfg["cover_size"] or 1000)
        upscaled = re.sub(r"\._SL\d+_\.", f"._SL{max(wanted, 1000)}_.", best)
        for candidate in dict.fromkeys([upscaled, best] + urls[1:]):
            got = http_bytes(str(candidate).replace("http://", "https://"),
                             self.cfg, self.limiter)
            if got:
                return got
        return None, None

    def lookup(self, hint: Meta, want_cover: bool = True) -> Optional[Meta]:
        if hint.asin:
            product = self.fetch_by_asin(hint.asin)
            if product:
                log.debug("audible matched by ASIN %s", hint.asin)
                m = self.to_meta(product, want_cover=want_cover)
                m.match_score = 100.0
                return m

        floor = max(self.cfg["match_threshold"], self.cfg["title_only_threshold"])
        best, best_score, best_query = None, 0.0, None
        scored_top: List[Tuple[float, str]] = []   # (score, asin) for tie check

        for title in self.query_titles(hint):
            probe = dataclasses.replace(hint)
            probe.title = title
            products = self.search(title, hint.author)
            if not products:
                log.debug("audible: no results for %r", title)
                continue
            for prod in products:
                cand_author = self.names(prod, "authors") or ""
                s = self.score(probe, str(prod.get("title") or ""), cand_author)
                if hint.narrator and self.names(prod, "narrators"):
                    if ratio(hint.narrator, self.names(prod, "narrators") or "") > 85:
                        s = min(100.0, s + 5.0)
                scored_top.append((s, str(prod.get("asin") or "")))
                if s > best_score:
                    best, best_score, best_query = prod, s, title
            if best_score >= floor:
                break            # good enough; stop burning requests

        if not best or best_score < floor:
            if best:
                log.debug("audible: best candidate %r scored %.0f (floor %.0f) - rejected",
                          best.get("title"), best_score, floor)
            return None
        if best_query and best_query != self.clean_hint_title(hint):
            log.info("audible matched via fallback query %r", best_query)
        log.debug("audible matched %r (%.0f)", best.get("title"), best_score)

        # Two or more DISTINCT products within 0.5 of the top score is a real
        # tie (e.g. a book and its Dramatized Adaptation both at 100). Picking
        # the first silently is a coin-flip, so flag it to force a prompt.
        near = {asin for sc, asin in scored_top
                if asin and sc >= best_score - 0.5}
        ambiguous = len(near) >= 2

        m = self.to_meta(best, want_cover=want_cover)
        m.match_score = best_score
        m.match_ambiguous = ambiguous
        return m


class OpenLibraryProvider(Provider):
    name = "openlibrary"
    limiter = RateLimiter(0.6)

    def lookup(self, hint: Meta) -> Optional[Meta]:
        if not hint.title:
            return None
        q = {"title": hint.title, "limit": "5"}
        if hint.author:
            q["author"] = hint.author
        url = "https://openlibrary.org/search.json?" + urllib.parse.urlencode(q)
        data = http_json(url, self.cfg, self.limiter, "openlibrary")
        docs = (data or {}).get("docs") or []
        best, best_score = None, 0.0
        for d in docs:
            s = self.score(hint, d.get("title") or "", (d.get("author_name") or [None])[0])
            if s > best_score:
                best, best_score = d, s
        if not best or best_score < self.cfg["match_threshold"]:
            return None
        m = Meta(source=self.name)
        m.title = best.get("title")
        m.subtitle = best.get("subtitle")
        m.author = (best.get("author_name") or [None])[0]
        y = first_year(best.get("first_publish_year"))
        m.year = str(y) if y else None
        m.publisher = (best.get("publisher") or [None])[0]
        isbns = best.get("isbn") or []
        m.isbn = isbns[0] if isbns else None
        langs = best.get("language") or []
        m.language = langs[0] if langs else None
        if best.get("cover_i"):
            got = http_bytes(f"https://covers.openlibrary.org/b/id/{best['cover_i']}-L.jpg",
                             self.cfg, self.limiter)
            if got:
                m.cover, m.cover_mime = got
        log.debug("openlibrary matched %r (%.0f)", m.title, best_score)
        return m


class GoogleBooksProvider(Provider):
    name = "google"
    limiter = RateLimiter(0.4)

    def lookup(self, hint: Meta) -> Optional[Meta]:
        if not hint.title:
            return None
        terms = f'intitle:"{hint.title}"'
        if hint.author:
            terms += f' inauthor:"{hint.author}"'
        params = {"q": terms, "maxResults": "5", "printType": "books"}
        if self.cfg["google_api_key"]:
            params["key"] = self.cfg["google_api_key"]
        url = "https://www.googleapis.com/books/v1/volumes?" + urllib.parse.urlencode(params)
        data = http_json(url, self.cfg, self.limiter, "google-books")
        items = (data or {}).get("items") or []
        best, best_score = None, 0.0
        for it in items:
            vi = it.get("volumeInfo") or {}
            s = self.score(hint, vi.get("title") or "", (vi.get("authors") or [None])[0])
            if s > best_score:
                best, best_score = vi, s
        if not best or best_score < self.cfg["match_threshold"]:
            return None
        m = Meta(source=self.name)
        m.title = best.get("title")
        m.subtitle = best.get("subtitle")
        m.author = ", ".join(best.get("authors") or []) or None
        m.publisher = best.get("publisher")
        m.description = best.get("description")
        m.language = best.get("language")
        y = first_year(best.get("publishedDate"))
        m.year = str(y) if y else None
        m.original_release = best.get("publishedDate")
        for ident in best.get("industryIdentifiers") or []:
            if ident.get("type", "").startswith("ISBN"):
                m.isbn = ident.get("identifier")
                break
        links = best.get("imageLinks") or {}
        cover_url = links.get("extraLarge") or links.get("large") or links.get("thumbnail")
        if cover_url:
            got = http_bytes(cover_url.replace("http://", "https://").replace("&edge=curl", ""),
                             self.cfg, self.limiter)
            if got:
                m.cover, m.cover_mime = got
        log.debug("google matched %r (%.0f)", m.title, best_score)
        return m


class MusicBrainzProvider(Provider):
    name = "musicbrainz"
    limiter = RateLimiter(1.1)          # MB asks for <= 1 req/sec

    def lookup(self, hint: Meta) -> Optional[Meta]:
        if not hint.title:
            return None
        query = f'release:"{hint.title}"'
        if hint.author:
            query += f' AND artist:"{hint.author}"'
        url = ("https://musicbrainz.org/ws/2/release?fmt=json&limit=5&query="
               + urllib.parse.quote(query))
        data = http_json(url, self.cfg, self.limiter, "musicbrainz")
        releases = (data or {}).get("releases") or []
        best, best_score = None, 0.0
        for r in releases:
            artist = ""
            credits = r.get("artist-credit") or []
            if credits:
                artist = credits[0].get("name") or ""
            s = self.score(hint, r.get("title") or "", artist)
            if s > best_score:
                best, best_score = r, s
        if not best or best_score < self.cfg["match_threshold"]:
            return None
        m = Meta(source=self.name)
        m.title = best.get("title")
        credits = best.get("artist-credit") or []
        if credits:
            m.author = credits[0].get("name")
        y = first_year(best.get("date"))
        m.year = str(y) if y else None
        labels = best.get("label-info") or []
        if labels and labels[0].get("label"):
            m.publisher = labels[0]["label"].get("name")
        if best.get("id"):
            got = http_bytes(f"https://coverartarchive.org/release/{best['id']}/front-500",
                             self.cfg, self.limiter)
            if got:
                m.cover, m.cover_mime = got
        log.debug("musicbrainz matched %r (%.0f)", m.title, best_score)
        return m


def build_providers(cfg: Dict[str, Any]) -> Dict[str, Provider]:
    return {
        "openaudible": OpenAudibleProvider(cfg),
        "audible": AudibleProvider(cfg),
        "openlibrary": OpenLibraryProvider(cfg),
        "google": GoogleBooksProvider(cfg),
        "musicbrainz": MusicBrainzProvider(cfg),
    }


# ==========================================================================
# cover art
# ==========================================================================

def local_cover(book: Book) -> Optional[Tuple[bytes, str]]:
    for p in sorted(book.path.iterdir()) if book.path.is_dir() else []:
        if not p.is_file() or p.suffix.lower() not in COVER_EXTS:
            continue
        if p.stem.lower() in COVER_NAMES or len(list(book.path.glob("*.jpg"))) == 1:
            try:
                mime = "image/png" if p.suffix.lower() == ".png" else "image/jpeg"
                return p.read_bytes(), mime
            except OSError:
                return None
    return None


def process_cover(data: bytes, mime: str, cfg: Dict[str, Any]) -> Tuple[bytes, str]:
    """Square-ish resize / recompress. No-op without Pillow."""
    if not HAVE_PIL:
        return data, mime
    size = int(cfg["cover_size"])
    try:
        with Image.open(_io.BytesIO(data)) as im:
            im = im.convert("RGB")
            if max(im.size) > size:
                im.thumbnail((size, size), Image.LANCZOS)
            buf = _io.BytesIO()
            im.save(buf, format="JPEG", quality=int(cfg["cover_quality"]), optimize=True)
            return buf.getvalue(), "image/jpeg"
    except Exception as exc:  # noqa: BLE001
        log.debug("cover processing failed: %s", exc)
        return data, mime


def _xml_escape(text: str) -> str:
    return (str(text).replace("&", "&amp;").replace("<", "&lt;")
            .replace(">", "&gt;").replace('"', "&quot;"))


def write_abs_sidecars(book: Book, m: Meta, cfg: Dict[str, Any],
                       dry_run: bool) -> List[str]:
    """Write Audiobookshelf-friendly sidecar files next to the book.

    ABS reads these at higher priority than embedded tags:
      metadata.opf  - authors, narrators, series+index, ASIN/ISBN, description
      desc.txt      - description
      reader.txt    - narrator
    We deliberately do NOT write metadata.json: ABS owns that file and
    regenerates it, so writing our own would fight the app.
    """
    written: List[str] = []
    if not book.files:
        return written
    folder = book.path

    authors = [a.strip() for a in re.split(r"[,;/]|\band\b",
                                           m.author or "") if a.strip()]
    narrators = [n.strip() for n in re.split(r"[,;/]|\band\b",
                                             m.narrator or "") if n.strip()]

    if cfg.get("write_opf", False):
        lines = ['<?xml version="1.0" encoding="utf-8"?>',
                 '<package xmlns="http://www.idpf.org/2007/opf" version="2.0" '
                 'unique-identifier="bookid">',
                 '  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" '
                 'xmlns:opf="http://www.idpf.org/2007/opf">']
        if m.title:
            lines.append(f'    <dc:title>{_xml_escape(m.title)}</dc:title>')
        for a in authors:
            lines.append(f'    <dc:creator opf:role="aut">{_xml_escape(a)}</dc:creator>')
        for n in narrators:
            lines.append(f'    <dc:creator opf:role="nrt">{_xml_escape(n)}</dc:creator>')
        if m.publisher:
            lines.append(f'    <dc:publisher>{_xml_escape(m.publisher)}</dc:publisher>')
        if m.year:
            lines.append(f'    <dc:date>{_xml_escape(str(m.year))}</dc:date>')
        if m.language:
            lines.append(f'    <dc:language>{_xml_escape(m.language)}</dc:language>')
        if m.description:
            lines.append(f'    <dc:description>{_xml_escape(m.description)}</dc:description>')
        if m.asin:
            lines.append(f'    <dc:identifier opf:scheme="ASIN">{_xml_escape(m.asin)}</dc:identifier>')
        if m.isbn:
            lines.append(f'    <dc:identifier opf:scheme="ISBN">{_xml_escape(m.isbn)}</dc:identifier>')
        if m.genre:
            lines.append(f'    <dc:subject>{_xml_escape(m.genre)}</dc:subject>')
        if m.series:
            lines.append(f'    <meta name="calibre:series" '
                         f'content="{_xml_escape(m.series)}"/>')
            if m.series_index:
                lines.append(f'    <meta name="calibre:series_index" '
                             f'content="{_xml_escape(str(m.series_index))}"/>')
        lines.append("  </metadata>")
        lines.append("</package>")
        opf = folder / "metadata.opf"
        log.info("%swrite %s", "[dry-run] " if dry_run else "", opf.name)
        if not dry_run:
            try:
                opf.write_text("\n".join(lines) + "\n", encoding="utf-8")
            except OSError as exc:
                log.warning("could not write %s: %s", opf, exc)
        written.append("metadata.opf")

    if cfg.get("write_desc_txt", False) and m.description:
        f = folder / "desc.txt"
        log.info("%swrite %s", "[dry-run] " if dry_run else "", f.name)
        if not dry_run:
            try:
                f.write_text(m.description.strip() + "\n", encoding="utf-8")
            except OSError as exc:
                log.warning("could not write %s: %s", f, exc)
        written.append("desc.txt")

    if cfg.get("write_reader_txt", False) and m.narrator:
        f = folder / "reader.txt"
        log.info("%swrite %s", "[dry-run] " if dry_run else "", f.name)
        if not dry_run:
            try:
                f.write_text(m.narrator.strip() + "\n", encoding="utf-8")
            except OSError as exc:
                log.warning("could not write %s: %s", f, exc)
        written.append("reader.txt")
    return written


def save_cover_file(book: Book, m: Meta, dry_run: bool) -> None:
    if not m.cover:
        return
    target = book.path / ("cover.png" if (m.cover_mime or "").endswith("png") else "cover.jpg")
    if target.exists() or dry_run:
        return
    try:
        target.write_bytes(m.cover)
    except OSError as exc:
        log.warning("could not write %s: %s", target, exc)


# ==========================================================================
# backup / rollback
# ==========================================================================

class Backup:
    """Snapshot of the managed fields (and cover) for every file we touch.

    Each entry is appended to snapshot.jsonl and flushed to disk BEFORE the
    corresponding file is written, so a crash, a kill, or Ctrl-C still leaves a
    complete record of everything already changed. snapshot.json is written at
    the end as a convenience; rollback reads either.
    """

    def __init__(self, cfg: Dict[str, Any], enabled: bool = True):
        self.dir = Path(cfg["backup_dir"]) / dt.datetime.now().strftime("%Y%m%d-%H%M%S")
        self.enabled = enabled
        self.entries: List[Dict[str, Any]] = []
        self._lock = threading.Lock()
        self._stream = None
        self._started = False

    def _open(self) -> None:
        if self._started:
            return
        self.dir.mkdir(parents=True, exist_ok=True)
        self._stream = (self.dir / "snapshot.jsonl").open("a", encoding="utf-8")
        header = {"_meta": {"program": PROGRAM, "version": __version__,
                            "started": dt.datetime.now().isoformat(timespec="seconds")}}
        self._stream.write(json.dumps(header, ensure_ascii=False) + "\n")
        self._stream.flush()
        os.fsync(self._stream.fileno())
        self._started = True
        log.info("backup: recording to %s", self.dir / "snapshot.jsonl")

    def add(self, path: Path, m: Meta) -> None:
        """Record a file's current state. Must be called before writing it."""
        if not self.enabled:
            return
        entry: Dict[str, Any] = {"file": str(path),
                                 "tags": {k: getattr(m, k) for k in FIELDS}}
        with self._lock:
            self._open()
            if m.cover:
                digest = hashlib.sha1(m.cover).hexdigest()
                cover_path = self.dir / f"{digest}.img"
                if not cover_path.exists():
                    cover_path.write_bytes(m.cover)
                entry["cover"] = digest
                entry["cover_mime"] = m.cover_mime
            self.entries.append(entry)
            try:
                self._stream.write(json.dumps(entry, ensure_ascii=False) + "\n")
                self._stream.flush()
                os.fsync(self._stream.fileno())      # survive a hard kill
            except OSError as exc:
                log.warning("backup append failed for %s: %s", path, exc)

    def convert_slot(self, src: Path) -> Path:
        """Where a converted file's original .mp4 is kept inside this snapshot."""
        tag = hashlib.sha1(str(src).encode("utf-8")).hexdigest()[:10]
        return self.dir / "originals" / f"{tag}-{src.name}"

    def add_convert(self, src: Path, dst: Path, mode: str, kept: Optional[Path]) -> None:
        """Record a .mp4 -> .m4b conversion. Called before the file changes."""
        if not self.enabled:
            return
        entry: Dict[str, Any] = {"file": str(dst), "convert": {
            "from": str(src), "mode": mode,
            "kept": str(kept.relative_to(self.dir)) if kept is not None else None}}
        with self._lock:
            self._open()
            self.entries.append(entry)
            try:
                self._stream.write(json.dumps(entry, ensure_ascii=False) + "\n")
                self._stream.flush()
                os.fsync(self._stream.fileno())
            except OSError as exc:
                log.warning("backup append failed for %s: %s", src, exc)

    def flush(self) -> Optional[Path]:
        if not self.enabled or not self.entries:
            return None
        with self._lock:
            path = self.dir / "snapshot.json"
            payload = {"program": PROGRAM, "version": __version__,
                       "created": dt.datetime.now().isoformat(timespec="seconds"),
                       "entries": self.entries}
            try:
                path.write_text(json.dumps(payload, indent=2, ensure_ascii=False),
                                encoding="utf-8")
            except OSError as exc:
                log.warning("could not write %s: %s", path, exc)
                return self.dir / "snapshot.jsonl"
            if self._stream is not None:
                try:
                    self._stream.close()
                except OSError:
                    pass
                self._stream = None
        log.info("backup written: %s (%d file(s))", path, len(self.entries))
        return path


def load_snapshot(target: Path) -> Tuple[Path, List[Dict[str, Any]]]:
    """Read a snapshot directory or file, preferring the complete .json."""
    if target.is_dir():
        for name in ("snapshot.json", "snapshot.jsonl"):
            candidate = target / name
            if candidate.is_file():
                target = candidate
                break
        else:
            raise SystemExit(f"no snapshot found in {target}")
    if not target.is_file():
        raise SystemExit(f"snapshot not found: {target}")

    if target.suffix == ".jsonl":
        entries = []
        for line in target.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                log.warning("skipping truncated line in %s", target)   # crash mid-write
                continue
            if isinstance(record, dict) and "file" in record:
                entries.append(record)
        return target, entries

    payload = json.loads(target.read_text(encoding="utf-8"))
    return target, payload.get("entries", [])


def list_snapshots(cfg: Dict[str, Any]) -> int:
    base = Path(cfg["backup_dir"])
    if not base.is_dir():
        print(f"  no backup directory at {base.resolve()}")
        return 1
    found = sorted(d for d in base.iterdir() if d.is_dir())
    if not found:
        print(f"  no snapshots under {base.resolve()}")
        return 1
    print("")
    print(f"  snapshots under {base.resolve()}")
    for d in found:
        try:
            _, entries = load_snapshot(d)
        except SystemExit:
            print(f"    {d.name}  (unreadable)")
            continue
        complete = (d / "snapshot.json").is_file()
        print(f"    {d.name}  {len(entries):>5} file(s)"
              f"  {'complete' if complete else 'INTERRUPTED - partial run'}")
    print("")
    print("  restore with:  rollback <name>      (or no name for the most recent)")
    print("")
    return 0


def do_rollback(cfg: Dict[str, Any], snapshot: Optional[str], dry_run: bool) -> int:
    base = Path(cfg["backup_dir"])
    if snapshot:
        target = Path(snapshot)
        if not target.exists() and (base / snapshot).exists():
            target = base / snapshot           # accept a bare snapshot name
    else:
        dirs = sorted(d for d in base.glob("*") if d.is_dir()
                      and ((d / "snapshot.json").is_file()
                           or (d / "snapshot.jsonl").is_file()))
        if not dirs:
            raise SystemExit(f"no snapshots found under {base.resolve()}")
        target = dirs[-1]

    snap, entries = load_snapshot(target)
    if snap.suffix == ".jsonl":
        log.warning("using the incremental log %s - that run did not finish, "
                    "so this restores only the files it had already changed", snap)
    log.info("rolling back %d file(s) from %s", len(entries), snap)
    failed = 0
    for entry in entries:
        if "convert" in entry:
            continue                    # file conversions are undone below
        path = Path(entry["file"])
        if not path.is_file():
            log.warning("missing, skipped: %s", path)
            failed += 1
            continue
        m = Meta(source="rollback")
        for k, v in (entry.get("tags") or {}).items():
            if k in FIELDS:
                setattr(m, k, v)
        cover_mode = "keep"
        if entry.get("cover"):
            cp = snap.parent / f"{entry['cover']}.img"
            if cp.is_file():
                m.cover = cp.read_bytes()
                m.cover_mime = entry.get("cover_mime") or "image/jpeg"
                cover_mode = "replace"
        if dry_run:
            log.info("[dry-run] would restore %s", path)
            continue
        try:
            write_tags(path, m, overwrite=True, cover_mode=cover_mode,
                       track=first_int(m.track), total=None, dry_run=False,
                       preserve_times=bool(cfg.get("preserve_mtime", True)))
            log.info("restored %s", path)
        except TagError as exc:
            log.error("rollback failed: %s", exc)
            failed += 1
    # .mp4 -> .m4b conversions, newest first (after any tag restores above)
    for entry in reversed([e for e in entries if "convert" in e]):
        try:
            if not undo_convert(entry, snap.parent, dry_run):
                failed += 1
        except OSError as exc:
            log.error("rollback failed: %s", exc)
            failed += 1
    return failed


# ==========================================================================
# convert: .mp4 audiobooks -> .m4b
# ==========================================================================
#
# Plex (and some players) decide by extension: a .mp4 is a video, even when it
# holds nothing but an AAC audiobook. .m4b is the same MP4 container marked as
# an audiobook. Three cases, decided from the file's own track table:
#
#   rename    audio-only, AAC/ALAC  -> rename to .m4b (no bytes change)
#   remux     has a video track     -> ffmpeg copies the audio without the
#                                      video (lossless), tags/cover carried over
#   reencode  audio not AAC/ALAC    -> ffmpeg re-encodes to AAC
#
# The snapshot records every conversion BEFORE it happens; for remux/reencode
# the original .mp4 is moved into the snapshot folder, so rollback can put it
# back. With --no-backup the original is deleted once the .m4b is verified.

CONVERT_SOURCE_EXTS = (".mp4",)
MP4_AUDIO_OK = ("mp4a", "alac")            # codecs an .m4b may carry as-is
_MP4_MAX_MOOV = 256 * 1024 * 1024


def _mp4_atoms(data: bytes, start: int, end: int):
    pos = start
    while pos + 8 <= end:
        size, kind = struct.unpack(">I4s", data[pos:pos + 8])
        hdr = 8
        if size == 1:
            if pos + 16 > end:
                return
            size = struct.unpack(">Q", data[pos + 8:pos + 16])[0]
            hdr = 16
        elif size == 0:
            size = end - pos
        if size < hdr or pos + size > end:
            return
        yield kind, pos + hdr, pos + size
        pos += size


def mp4_tracks(path: Path) -> List[Tuple[str, str]]:
    """(handler, codec) for each track of an MP4 file, read from its 'moov'
    atom with no third-party code. handler is 'soun', 'vide', 'text', ...
    An embedded cover stored as a 'covr' tag is not a track."""
    moov = None
    with open(path, "rb") as fh:
        fsize = os.fstat(fh.fileno()).st_size
        pos = 0
        while pos + 8 <= fsize:
            fh.seek(pos)
            head = fh.read(16)
            if len(head) < 8:
                break
            size, kind = struct.unpack(">I4s", head[:8])
            hdr = 8
            if size == 1 and len(head) >= 16:
                size = struct.unpack(">Q", head[8:16])[0]
                hdr = 16
            elif size == 0:
                size = fsize - pos
            if size < hdr:
                break
            if kind == b"moov":
                if size > _MP4_MAX_MOOV:
                    raise ValueError("moov atom too large")
                fh.seek(pos + hdr)
                moov = fh.read(size - hdr)
                break
            pos += size
    if moov is None:
        raise ValueError("not an MP4 file (no moov atom)")
    tracks: List[Tuple[str, str]] = []
    for kind, s, e in _mp4_atoms(moov, 0, len(moov)):
        if kind != b"trak":
            continue
        handler = codec = ""
        for k2, s2, e2 in _mp4_atoms(moov, s, e):
            if k2 != b"mdia":
                continue
            for k3, s3, e3 in _mp4_atoms(moov, s2, e2):
                if k3 == b"hdlr" and e3 - s3 >= 12:
                    handler = moov[s3 + 8:s3 + 12].decode("latin-1")
                elif k3 == b"minf":
                    for k4, s4, e4 in _mp4_atoms(moov, s3, e3):
                        if k4 != b"stbl":
                            continue
                        for k5, s5, e5 in _mp4_atoms(moov, s4, e4):
                            if k5 == b"stsd" and e5 - s5 >= 16:
                                codec = moov[s5 + 12:s5 + 16].decode("latin-1").strip()
        tracks.append((handler, codec))
    return tracks


def ffmpeg_binary(cfg: Dict[str, Any]) -> Optional[str]:
    """The 'ffmpeg' config key, else ffmpeg on PATH, else one get-ffmpeg saved."""
    configured = str(cfg.get("ffmpeg") or "").strip()
    if configured:
        return configured if Path(configured).is_file() else shutil.which(configured)
    found = shutil.which("ffmpeg")
    if found:
        return found
    own = ffmpeg_tools_dir() / ("ffmpeg.exe" if os.name == "nt" else "ffmpeg")
    return str(own) if own.is_file() else None

# ---- getting ffmpeg ------------------------------------------------------
# Static builds from BtbN/FFmpeg-Builds (GitHub releases, 'latest' keeps stable
# URLs). The archive's SHA-256 is checked against the release's checksums.sha256
# before anything is unpacked; only the ffmpeg binary itself is extracted, into
# the tool's own folder - nothing is installed system-wide.
FFMPEG_RELEASE = "https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/"
FFMPEG_BUILDS = {
    ("windows", "amd64"): "ffmpeg-master-latest-win64-gpl.zip",
    ("linux", "x86_64"): "ffmpeg-master-latest-linux64-gpl.tar.xz",
    ("linux", "aarch64"): "ffmpeg-master-latest-linuxarm64-gpl.tar.xz",
}


def ffmpeg_tools_dir() -> Path:
    return (config_home() or app_dir()) / "tools" / "ffmpeg"


def ffmpeg_build_name() -> Optional[str]:
    """The static build for this OS/CPU, or None where there is none."""
    machine = platform.machine().lower()
    machine = {"x64": "amd64", "amd64": "amd64" if os.name == "nt" else "x86_64",
               "arm64": "aarch64"}.get(machine, machine)
    system = "windows" if os.name == "nt" else platform.system().lower()
    return FFMPEG_BUILDS.get((system, machine))


def ffmpeg_install_hint() -> str:
    if os.name == "nt":
        return "winget install Gyan.FFmpeg"
    if sys.platform == "darwin":
        return "brew install ffmpeg"
    return "sudo apt install ffmpeg   (or your distribution's package)"


def _download(url: str, dest: Path, cfg: Dict[str, Any]) -> None:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    timeout = max(60, int(cfg.get("request_timeout") or 30))
    with urllib.request.urlopen(req, timeout=timeout, context=ssl_context(cfg)) as resp, \
            open(dest, "wb") as out:
        total = int(resp.headers.get("Content-Length") or 0)
        got = last = 0
        while True:
            chunk = resp.read(1 << 20)
            if not chunk:
                break
            out.write(chunk)
            got += len(chunk)
            if total and got - last >= 10 << 20:
                last = got
                log.info("ffmpeg: %d of %d MB", got >> 20, total >> 20)


def get_ffmpeg(cfg: Dict[str, Any]) -> Path:
    """Download, verify and unpack a static ffmpeg into ffmpeg_tools_dir().
    Raises TagError with a reason (and the install command) on any failure."""
    if not cfg.get("network", True):
        raise TagError("network is off (--no-network) - cannot download ffmpeg")
    name = ffmpeg_build_name()
    if name is None:
        raise TagError(f"no static ffmpeg build for {platform.system()} {platform.machine()} - "
                       f"install it instead: {ffmpeg_install_hint()}")
    tools = ffmpeg_tools_dir()
    tools.mkdir(parents=True, exist_ok=True)
    exe = tools / ("ffmpeg.exe" if os.name == "nt" else "ffmpeg")
    archive = tools / (name + ".part")
    try:
        log.info("ffmpeg: reading checksums from %s", FFMPEG_RELEASE)
        sums = tools / "checksums.sha256.part"
        _download(FFMPEG_RELEASE + "checksums.sha256", sums, cfg)
        want = next((ln.split()[0].lower() for ln in sums.read_text(encoding="utf-8").splitlines()
                     if ln.strip().endswith(name)), None)
        sums.unlink(missing_ok=True)
        if not want or not re.fullmatch(r"[0-9a-f]{64}", want):
            raise TagError(f"{name} is not listed in the release checksums")
        log.info("ffmpeg: downloading %s%s (about 100 MB)", FFMPEG_RELEASE, name)
        _download(FFMPEG_RELEASE + name, archive, cfg)
        digest = hashlib.sha256()
        with open(archive, "rb") as fh:
            for block in iter(lambda: fh.read(1 << 20), b""):
                digest.update(block)
        if digest.hexdigest() != want:
            raise TagError("downloaded archive does not match its published SHA-256 - not used")
        log.info("ffmpeg: checksum OK")
        member_tail = "/bin/" + exe.name
        tmp = exe.with_name(exe.name + ".new")
        found = False
        if name.endswith(".zip"):
            import zipfile
            with zipfile.ZipFile(archive) as zf:
                for info in zf.infolist():
                    if info.filename.endswith(member_tail):
                        with zf.open(info) as src, open(tmp, "wb") as out:
                            shutil.copyfileobj(src, out)
                        found = True
                        break
        else:
            import tarfile
            with tarfile.open(archive, "r:xz") as tf:
                for info in tf:
                    if info.isfile() and info.name.endswith(member_tail):
                        src = tf.extractfile(info)
                        with src, open(tmp, "wb") as out:
                            shutil.copyfileobj(src, out)
                        found = True
                        break
        if not found:
            raise TagError(f"{exe.name} not found inside {name}")
        if os.name != "nt":
            os.chmod(tmp, 0o755)
        proc = _subprocess.run([str(tmp), "-hide_banner", "-version"],
                               stdout=_subprocess.PIPE, stderr=_subprocess.PIPE,
                               text=True, errors="replace")
        if proc.returncode != 0:
            tmp.unlink(missing_ok=True)
            raise TagError("the downloaded ffmpeg does not run on this machine")
        os.replace(tmp, exe)
        log.info("ffmpeg: ready - %s (%s)", exe, (proc.stdout.splitlines() or ["?"])[0])
        return exe
    except (OSError, urllib.error.URLError) as exc:
        raise TagError(f"ffmpeg download failed: {exc} - or install it: {ffmpeg_install_hint()}")
    finally:
        archive.unlink(missing_ok=True)


def do_get_ffmpeg(cfg: Dict[str, Any]) -> int:
    found = ffmpeg_binary(cfg)
    if found:
        log.info("ffmpeg already available: %s", found)
        return 0
    try:
        get_ffmpeg(cfg)
    except TagError as exc:
        log.error("%s", exc)
        return 1
    return 0


def offer_ffmpeg(cfg: Dict[str, Any], needed: int, non_interactive: bool) -> Optional[str]:
    """ffmpeg is missing and `needed` files want it: ask before downloading."""
    name = ffmpeg_build_name()
    print("")
    print(f"  ffmpeg is needed for {needed} file(s) (video track or non-AAC audio).")
    if name is None:
        print(f"  There is no static build for this system - install it: {ffmpeg_install_hint()}")
        return None
    print(f"  Download a static build (about 100 MB) from {FFMPEG_RELEASE}{name}")
    print(f"  into {ffmpeg_tools_dir()}? It is checked against the release's SHA-256,")
    print("  and nothing is installed system-wide.")
    if non_interactive or not sys.stdin or not sys.stdin.isatty():
        print(f"  Not asking (non-interactive). Run '{PROGRAM} get-ffmpeg', or install it: "
              f"{ffmpeg_install_hint()}")
        return None
    try:
        answer = input("  Download ffmpeg? [y/N] ").strip().lower()
    except EOFError:
        answer = ""
    if answer not in ("y", "yes"):
        print(f"  Skipped. Those files are left as .mp4. Or install it: {ffmpeg_install_hint()}")
        return None
    try:
        return str(get_ffmpeg(cfg))
    except TagError as exc:
        log.error("%s", exc)
        return None



def plan_convert(path: Path, have_ffmpeg: bool) -> Dict[str, Any]:
    """What converting one .mp4 would do. mode: rename | remux | reencode | skip."""
    dst = path.with_suffix(".m4b")
    item: Dict[str, Any] = {"src": path, "dst": dst, "mode": "skip", "reason": "",
                            "codec": ""}
    if dst.exists():
        item["reason"] = f"{dst.name} already exists - not overwritten"
        return item
    try:
        tracks = mp4_tracks(path)
    except (OSError, ValueError, struct.error) as exc:
        item["reason"] = f"unreadable: {exc}"
        return item
    audio = [c for h, c in tracks if h == "soun"]
    video = [c for h, c in tracks if h == "vide"]
    if not audio:
        item["reason"] = "no audio track - a real video, left alone"
        return item
    item["codec"] = audio[0]
    if any(c not in MP4_AUDIO_OK for c in audio):
        item["mode"] = "reencode"
        item["reason"] = f"audio is {audio[0] or '?'}, not AAC/ALAC"
    elif video:
        item["mode"] = "remux"
        item["reason"] = f"has a video track ({video[0] or '?'}) - dropped, audio copied"
    else:
        item["mode"] = "rename"
        item["reason"] = "audio only - same file, new extension"
    if item["mode"] != "rename" and not have_ffmpeg:
        item["reason"] = f"needs ffmpeg ({item['reason']}) - install it or set 'ffmpeg'"
        item["mode"] = "skip"
    return item


def _mp4_length(path: Path) -> float:
    try:
        return float(MP4(path).info.length or 0.0)
    except Exception:  # noqa: BLE001
        return 0.0


def _convert_bitrate(cfg: Dict[str, Any], src: Path) -> str:
    want = str(cfg.get("convert_bitrate") or "").strip()
    if want:
        return want
    try:
        rate = int(getattr(mutagen.File(src).info, "bitrate", 0) or 0) // 1000
    except Exception:  # noqa: BLE001
        rate = 0
    return f"{max(48, min(128, rate or 64))}k"


def _ffmpeg_to_m4b(ffmpeg: str, item: Dict[str, Any], part: Path, cfg: Dict[str, Any]) -> None:
    src = item["src"]
    audio = ["-c", "copy"] if item["mode"] == "remux" else \
        ["-c:a", "aac", "-b:a", _convert_bitrate(cfg, src)]
    cmd = [ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-i", str(src),
           "-map", "0:a", *audio, "-map_metadata", "0", "-map_chapters", "0",
           "-f", "ipod", str(part)]
    proc = _subprocess.run(cmd, stdout=_subprocess.PIPE, stderr=_subprocess.PIPE,
                           text=True, errors="replace")
    if proc.returncode != 0:
        raise TagError(f"ffmpeg failed: {(proc.stderr or '').strip()[-400:]}")
    # carry every MP4 tag over (ffmpeg drops the cover with the video streams)
    s_mp4, d_mp4 = MP4(src), MP4(part)
    if s_mp4.tags:
        if d_mp4.tags is None:
            d_mp4.add_tags()
        for key, value in s_mp4.tags.items():
            d_mp4.tags[key] = value
    if (d_mp4.tags is None or "covr" not in d_mp4.tags) and \
            any(h == "vide" for h, _ in mp4_tracks(src)):
        # the cover may only exist as a one-frame video track: keep that frame
        frame = part.with_name(part.name + ".jpg")
        try:
            got = _subprocess.run([ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin",
                                   "-y", "-i", str(src), "-map", "0:v:0", "-frames:v", "1",
                                   "-f", "image2", str(frame)],
                                  stdout=_subprocess.PIPE, stderr=_subprocess.PIPE)
            if got.returncode == 0 and frame.is_file() and frame.stat().st_size:
                if d_mp4.tags is None:
                    d_mp4.add_tags()
                d_mp4.tags["covr"] = [MP4Cover(frame.read_bytes(), MP4Cover.FORMAT_JPEG)]
        finally:
            frame.unlink(missing_ok=True)
    d_mp4.save()
    # verify: audio present, no video, same length
    tracks = mp4_tracks(part)
    if not any(h == "soun" for h, _ in tracks) or any(h == "vide" for h, _ in tracks):
        raise TagError("converted file has the wrong tracks")
    a, b = _mp4_length(src), _mp4_length(part)
    if a and abs(a - b) > max(2.0, a * 0.01):
        raise TagError(f"converted length {b:.0f}s differs from the original {a:.0f}s")


def do_convert(files: Sequence[Path], cfg: Dict[str, Any], dry_run: bool,
               backup: "Backup", non_interactive: bool = True,
               get_ffmpeg_now: bool = False) -> Tuple[int, int, int]:
    """Convert .mp4 audiobook files to .m4b. Returns (converted, skipped, failed).
    Without ffmpeg, offers to download it (interactive runs) or does so when
    get_ffmpeg_now (--get-ffmpeg); otherwise those files are skipped."""
    sources = [f for f in sorted(set(files), key=natural_key)
               if f.suffix.lower() in CONVERT_SOURCE_EXTS]
    ffmpeg = ffmpeg_binary(cfg)
    if ffmpeg is None and sources and not dry_run:
        needed = sum(1 for f in sources if plan_convert(f, True)["mode"] in ("remux", "reencode"))
        if needed:
            if get_ffmpeg_now:
                try:
                    ffmpeg = str(get_ffmpeg(cfg))
                except TagError as exc:
                    log.error("%s", exc)
            else:
                ffmpeg = offer_ffmpeg(cfg, needed, non_interactive)
    items = [plan_convert(f, ffmpeg is not None) for f in sources]
    if not items:
        log.info("convert: no .mp4 files here")
        return 0, 0, 0
    verb = {"rename": "rename", "remux": "remux", "reencode": "re-encode"}
    for it in items:
        if it["mode"] == "skip":
            log.warning("convert: skip %s: %s", it["src"], it["reason"])
            if "needs ffmpeg" in it["reason"] and dry_run:
                log.info("convert: ffmpeg is missing - the real run offers to download it "
                         "(or run '%s get-ffmpeg')", PROGRAM)
        else:
            log.info("convert: %s%s %s -> %s  (%s)", "[dry-run] " if dry_run else "",
                     verb[it["mode"]], it["src"], it["dst"].name, it["reason"])
    todo = [it for it in items if it["mode"] != "skip"]
    skipped = len(items) - len(todo)
    if dry_run or not todo:
        log.info("convert: %d to convert, %d skipped%s", len(todo), skipped,
                 " (dry run - nothing changed)" if dry_run else "")
        return 0, skipped, 0
    done = failed = 0
    keep = bool(cfg.get("preserve_mtime", True))
    for it in todo:
        if CANCEL.is_set():
            raise Interrupted([])
        src, dst = it["src"], it["dst"]
        try:
            st = src.stat()
            if dst.exists():
                raise TagError(f"{dst.name} appeared meanwhile")
            if it["mode"] == "rename":
                backup.add_convert(src, dst, "rename", None)
                os.replace(src, dst)
            else:
                kept = None
                if backup.enabled:
                    base = Path(cfg["backup_dir"])
                    base.mkdir(parents=True, exist_ok=True)
                    if shutil.disk_usage(str(base)).free < st.st_size + 50 * 1024 * 1024:
                        raise TagError("not enough space in the backup folder to keep the original")
                    kept = backup.convert_slot(src)
                part = dst.with_name(dst.name + ".part")
                try:
                    _ffmpeg_to_m4b(ffmpeg or "ffmpeg", it, part, cfg)
                    backup.add_convert(src, dst, it["mode"], kept)
                    if kept is not None:
                        kept.parent.mkdir(parents=True, exist_ok=True)
                        shutil.move(str(src), str(kept))
                    else:
                        src.unlink()
                    os.replace(part, dst)
                finally:
                    if part.exists():
                        part.unlink()
            if keep:
                os.utime(dst, (st.st_atime, st.st_mtime))
            done += 1
            log.info("convert: %s -> %s", src.name, dst.name)
        except KeyboardInterrupt:
            raise Interrupted([])
        except Exception as exc:  # noqa: BLE001  (one bad file never stops the rest)
            failed += 1
            log.error("convert: %s: %s", src, exc)
    log.info("convert: %d converted, %d skipped, %d failed", done, skipped, failed)
    return done, skipped, failed


def undo_convert(entry: Dict[str, Any], snap_dir: Path, dry_run: bool) -> bool:
    """Reverse one recorded conversion. True when it is (or already was) undone."""
    conv = entry["convert"]
    src, dst = Path(conv["from"]), Path(entry["file"])
    kept = Path(snap_dir / conv["kept"]) if conv.get("kept") else None
    if src.exists():
        log.info("convert undo: %s is already back", src)
        return True
    if conv.get("mode") == "rename":
        if not dst.exists():
            log.warning("convert undo: neither %s nor %s exists", src, dst)
            return False
        if dry_run:
            log.info("[dry-run] would rename %s back to %s", dst.name, src.name)
            return True
        os.replace(dst, src)
        log.info("restored %s (renamed back)", src)
        return True
    if kept is None or not kept.is_file():
        log.warning("convert undo: the original of %s was not kept (--no-backup?)", dst)
        return False
    if dry_run:
        log.info("[dry-run] would put back %s and remove %s", src, dst.name)
        return True
    shutil.move(str(kept), str(src))
    if dst.exists():
        dst.unlink()
    log.info("restored %s (original .mp4 put back)", src)
    return True


# ==========================================================================
# verification
# ==========================================================================

REQUIRED = [
    ("title", "Missing Album/Title"),
    ("author", "Missing Author"),
    ("narrator", "Missing Narrator"),
    ("genre", "Missing Genre"),
    ("publisher", "Missing Publisher"),
    ("year", "Unknown Year"),
    ("description", "Missing Description"),
]


def _verify_status(book: Book) -> str:
    """ok  = no issues.
    issues = identified, but something is missing (cover, a field, a file).
    unknown = could not identify the book at all (no title/author and no ASIN).
    """
    if not book.issues:
        return "ok"
    m = book.final if any(getattr(book.final, f) for f in FIELDS) else book.existing
    identified = bool((m.title and m.author) or m.asin)
    return "issues" if identified else "unknown"


def verify_book(book: Book) -> List[str]:
    """Return real problems. Track-sequence findings go to book.notes instead:
    no metadata provider supplies track numbers, so an unusual sequence is an
    observation about the files, not a tagging failure."""
    issues: List[str] = []
    book.notes = []
    m = book.final if any(getattr(book.final, f) for f in FIELDS) else book.existing
    for fname, label in REQUIRED:
        if not getattr(m, fname):
            issues.append(label)
    if not m.cover:
        issues.append("Missing Cover")

    # track numbers may legitimately restart inside each disc, so validate
    # per disc rather than demanding 1..N across the whole book
    per_disc: Dict[int, List[Optional[int]]] = {}
    for f in book.files:
        try:
            t = read_tags(f)
        except TagError:
            issues.append("Unreadable file: " + f.name)
            continue
        disc = first_int(t.disc) or 1
        per_disc.setdefault(disc, []).append(first_int(t.track))
    for f in book.files:
        ext = f.suffix.lower()
        try:
            if ext in (".m4b", ".m4a", ".mp4"):
                trkn = (MP4(f).tags or {}).get("trkn")
                if trkn and len(trkn[0]) > 1 and not trkn[0][1]:
                    book.notes.append(f"{f.name}: track total missing (n of 0)")
            elif ext == ".mp3":
                raw = _t(ID3(f), "TRCK") if ID3(f).get("TRCK") is not None else None
                if raw and "/" not in raw:
                    book.notes.append(f"{f.name}: track number has no total")
        except Exception:  # noqa: BLE001
            pass

    if len(book.files) > 1:
        for disc, numbers in sorted(per_disc.items()):
            if len(numbers) < 2:
                continue
            label = f"disc {disc}: " if len(per_disc) > 1 else ""
            if any(n is None for n in numbers):
                book.notes.append(f"{label}some files have no track number")
            elif sorted(n for n in numbers if n) != list(range(1, len(numbers) + 1)):
                book.notes.append(f"{label}track numbers are not 1..{len(numbers)}")

    if len(book.files) == 1 and book.files[0].suffix.lower() in (".m4b", ".m4a", ".mp4"):
        try:
            audio = MP4(book.files[0])
            if not getattr(audio, "chapters", None):
                # A single-file m4b with no embedded chapter markers still plays
                # fine and is fully tagged; it just has no in-player chapter list.
                # That is a soft observation, not a tagging failure.
                book.notes.append("no embedded chapter markers")
        except Exception:  # noqa: BLE001
            pass
    return issues


def find_duplicates(books: Sequence[Book]) -> List[List[Book]]:
    groups: Dict[str, List[Book]] = {}
    for b in books:
        title = (b.final.album or b.final.title
                 or b.existing.album or b.existing.title or b.name)
        author = (b.final.albumartist or b.final.author
                  or b.existing.albumartist or b.existing.author or "")
        groups.setdefault(f"{norm_key(author)}|{norm_key(title)}", []).append(b)
    return [g for g in groups.values() if len(g) > 1]


# ==========================================================================
# processing pipeline
# ==========================================================================

@dataclass
class Options:
    dry_run: bool = False
    force: bool = False
    plex: bool = False
    cover_mode: str = "auto"       # auto | replace | keep | remove
    no_backup: bool = False
    write_cover_file: bool = False
    only_missing: bool = False
    renumber: bool = False
    ask_asin: bool = False
    chapter_titles: bool = False
    force_fields: Tuple[str, ...] = ()
    preserve_mtime: bool = True
    manual: bool = False
    non_interactive: bool = False
    ask_below: float = 100.0
    # Replaces the interactive prompt (the web UI). Same contract as
    # prompt_for_asin - an ASIN, "SKIP" or None (accept best) - plus "DEFER":
    # write nothing, mark the book 'review' and leave it for the operator.
    chooser: Optional[Callable[..., Optional[str]]] = None


def resolve_metadata(book: Book, cfg: Dict[str, Any], providers: Dict[str, Provider],
                     opts: Options) -> Meta:
    """Run the provider chain in configured order and merge the results."""
    book.existing = read_book_tags(book)
    folder = meta_from_path(book, cfg)

    final = Meta(source="merged")
    path_asin = find_asin("/".join(book.rel_parts), book.path.name,
                          *[f.name for f in book.files[:4]],
                          book.existing.comment, book.existing.album)
    if path_asin and not book.existing.asin:
        log.info("%s: using ASIN %s found in the path/filename", book.path.name, path_asin)

    # For a split book the album tag is shared with its siblings and cannot
    # identify it; the filename-derived folder title is the reliable hint.
    if book.from_split and folder.title:
        album = folder.title
    else:
        album = book.existing.album or book.existing.title
    parent = book.rel_parts[-2] if len(book.rel_parts) >= 2 else ""
    hint_series = folder.series
    if album and parent and ratio(album, parent) >= 88 and folder.title:
        log.debug("%s: album %r matches parent folder - using folder title %r",
                  book.path.name, album, folder.title)
        hint_series = hint_series or album
        album = folder.title

    hint = Meta(
        title=album or folder.title,
        series=hint_series,
        author=book.existing.albumartist or book.existing.author or folder.author,
        asin=book.existing.asin or path_asin,
        rel_path="/".join(book.rel_parts),
    )
    hint.title = Provider.clean_hint_title(hint)

    for name in cfg["provider_order"]:
        if name == "existing":
            final.merge_from(book.existing, overwrite=False)
            book.providers_used.append("existing")
            continue
        if name == "folder":
            final.merge_from(folder, overwrite=False)
            book.providers_used.append("folder")
            continue
        provider = providers.get(name)
        if provider is None:
            log.warning("unknown provider in provider_order: %s", name)
            continue
        try:
            got = provider.lookup(hint)
        except Exception as exc:  # noqa: BLE001
            log.debug("%s lookup error: %s", name, exc)
            got = None
        if got:
            if got.match_score is not None:
                book.match_score = max(book.match_score or 0.0, got.match_score)
            if getattr(got, "match_ambiguous", False):
                book.match_ambiguous = True
            log.debug("%s returned for %s: %s", name, book.path.name,
                      json.dumps(got.as_dict(with_cover=True), ensure_ascii=False))
            added = final.merge_from(got, overwrite=False)
            if added:
                book.providers_used.append(name)
            if not hint.author and got.author:
                hint.author = got.author

    # folder inference always acts as the final safety net
    final.merge_from(folder, overwrite=False)

    # local cover file beats nothing
    if not final.cover:
        got = local_cover(book)
        if got:
            final.cover, final.cover_mime = got

    # normalise
    if final.title:
        prefix_series = final.series or folder.series
        stripped = strip_series_prefix(final.title, prefix_series)
        if stripped != final.title:
            if not final.series_index:
                n = first_int(final.title[:len(final.title) - len(stripped)])
                if n is not None:
                    final.series_index = str(n)
            final.title = stripped
        base, series, index = split_series(final.title)
        final.title = base
        if series and not final.series:
            final.series = series
        if index and not final.series_index:
            final.series_index = str(index)
    final.album = final.album or final.title
    final.albumartist = final.albumartist or final.author
    final.genre = final.genre or cfg["genre"]
    if final.year:
        y = first_year(final.year)
        final.year = str(y) if y else None
    if final.series_index:
        n = first_int(final.series_index)
        final.series_index = str(n) if n is not None else None
    if final.description:
        final.description = strip_html(final.description) or None
    final.language = norm_language(final.language)
    if final.description and len(final.description) > 4000:
        final.description = final.description[:3997] + "..."

    apply_output_mapping(final, cfg, opts)

    if final.cover:
        final.cover, final.cover_mime = process_cover(final.cover, final.cover_mime or "image/jpeg", cfg)
    final.rel_path = hint.rel_path
    book.hint = hint
    return final


def apply_output_mapping(final: Meta, cfg: Dict[str, Any], opts: "Options") -> None:
    """Final field mapping. Must run again after any late metadata change
    (a manual ASIN pick), or album/albumartist keep their pre-pick values."""
    final.album = final.album or final.title
    final.albumartist = final.albumartist or final.author
    final.genre = final.genre or cfg["genre"]
    if opts.plex:
        final.album = final.title
        final.albumartist = final.author
        # only impose the flat genre when the user has not asked for the
        # provider's own genre
        if not cfg.get("audible_genre") or not final.genre:
            final.genre = cfg["genre"]

    # album_template last: --plex sets album from title, so rendering earlier
    # would just be overwritten
    template = str(cfg.get("album_template") or "{title}").strip()
    if template and template != "{title}" and final.title:
        idx = first_int(final.series_index)
        fields = {
            "title": final.title or "",
            "series": final.series or "",
            "index": str(idx) if idx is not None else "",
            "index2": f"{idx:02d}" if idx is not None else "",
            "author": final.author or "",
            "year": final.year or "",
            "narrator": final.narrator or "",
        }
        try:
            rendered = template.format(**fields)
            rendered = re.sub(r"\s{2,}", " ", rendered).strip(" -,:")
            if rendered:
                final.album = rendered
        except (KeyError, IndexError, ValueError) as exc:
            log.warning("bad album_template %r: %s", template, exc)

    # Audible has no comment field, so decide what a comment should be
    source = str(cfg.get("comment_source") or "summary").lower()
    series_line = None
    if final.series:
        series_line = (f"{final.series}, Book {final.series_index}"
                       if final.series_index else final.series)
    if source == "series":
        final.comment = series_line or final.comment
    elif source == "summary":
        final.comment = final.description or series_line or final.comment
    elif source == "both":
        parts = [x for x in (series_line, final.description) if x]
        final.comment = "\n\n".join(parts) or final.comment
    elif source == "none":
        final.comment = None


def prompt_header(book: Book) -> Tuple[str, str]:
    """(header, explanation) for a book that needs the operator - shared by the
    text prompt and the web review queue so both say the same thing."""
    score = book.match_score
    reason = ""
    if book.match_ambiguous:
        header = ("MULTIPLE MATCHES" +
                  (f"  (top {score:.0f}%)" if score is not None else ""))
        reason = ("Several candidates scored the same - pick the right edition "
                  "(watch for 'Dramatized Adaptation' vs the regular edition).")
    elif book.confirm_always:
        header = ("CONFIRM BOOK" +
                  (f"  ({score:.0f}%)" if score is not None else ""))
        reason = ("Multiple books share this folder - confirm THIS file's match "
                  "(see the file name below); tags here may be shared or wrong.")
    elif score is None:
        header = "NO MATCH"
    elif score >= 99.5:
        header = f"CONFIRM MATCH  ({score:.0f}%)"
    else:
        header = f"UNCERTAIN MATCH  ({score:.1f}%)"
    return header, reason


def prompt_for_asin(book: Book, final: Meta, audible: Optional["AudibleProvider"],
                    hint: Meta) -> Optional[str]:
    """Ask the operator to confirm or supply an ASIN."""
    header, reason = prompt_header(book)
    print("")
    print("-" * 72)
    print(f"  {header}")
    if reason:
        print(f"  {reason}")
    print(f"  folder : {book.path}")
    # List the files this book will tag, so split books in a shared folder are
    # distinguishable (which of '6 Fugitive' / '7 System Collapse' is this?).
    names = [f.name for f in book.files]
    if len(names) == 1:
        print(f"  file   : {names[0]}")
    else:
        shown = names[:6]
        print(f"  files  : {len(names)} file(s)")
        for nm in shown:
            print(f"           {nm}")
        if len(names) > len(shown):
            print(f"           ... and {len(names) - len(shown)} more")
    print(f"  tags   : album={book.existing.album!r} artist={book.existing.author!r}")
    print(f"  best   : {final.title!r} by {final.author!r}"
          f"{' / ' + final.narrator if final.narrator else ''}"
          f"{' / ASIN ' + final.asin if final.asin else ''}")

    query: Optional[str] = None
    while True:
        options: List[str] = []
        if audible is not None:
            probe = dataclasses.replace(hint)
            if query:
                probe.title = query
                probe.rel_path = None
            try:
                cands = audible.candidates(probe)
            except Exception as exc:  # noqa: BLE001
                cands = []
                print(f"  (candidate lookup failed: {exc})")
            if cands:
                print("")
                print(f"  Audible candidates{' for ' + repr(query) if query else ''}:")
                for i, (score, prod) in enumerate(cands, start=1):
                    asin = str(prod.get("asin") or "")
                    options.append(asin)
                    series = prod.get("series") or [{}]
                    stitle = series[0].get("title") if series and isinstance(series[0], dict) else ""
                    seq = series[0].get("sequence") if series and isinstance(series[0], dict) else ""
                    print(f"   {i:>2}. [{score:5.1f}] {prod.get('title')}"
                          f" | {audible.names(prod, 'authors')}"
                          f" | {audible.names(prod, 'narrators')}"
                          f" | {prod.get('release_date') or ''}"
                          f" | {stitle}{' #' + str(seq) if seq else ''}"
                          f" | {asin}")
            else:
                print("")
                print(f"  No Audible results{' for ' + repr(query) if query else ''}"
                      f" (tried: {', '.join(repr(t) for t in audible.query_titles(probe))})")

        print("")
        print("  Enter a number, paste an ASIN / numeric ID / audible.com URL,")
        print("  type any other text to search Audible for it,")
        print("  's' to skip this book, or Enter to accept the best match.")
        try:
            answer = input("  > ").strip()
        except EOFError:
            return None
        if not answer:
            return None
        if answer.lower() in ("s", "skip"):
            return "SKIP"
        if answer.isdigit() and 1 <= int(answer) <= len(options):
            return options[int(answer) - 1] or None
        found = find_asin(answer)
        if found:
            return found
        if audible is None:
            print("  Audible is not in provider_order - cannot search.")
            return None
        query = answer          # treat it as a new search term and loop
        print(f"  Searching Audible for {query!r}...")


def tag_book(book: Book, cfg: Dict[str, Any], providers: Dict[str, Provider],
             opts: Options, backup: Backup) -> Book:
    try:
        book.final = resolve_metadata(book, cfg, providers, opts)

        # A score that rounds to 100 is a certain match; never call it
        # "uncertain" or prompt on it (unless --manual asks for every book).
        # This avoids a 99.5-99.9 score - from multi-author or series scoring -
        # tripping an "ask_below=100" prompt on what is really an exact hit.
        certain = (book.match_score is not None and book.match_score >= 99.5
                   and not book.match_ambiguous and not book.confirm_always)
        needs_prompt = opts.manual or book.match_ambiguous or book.confirm_always or (
            not certain and (book.match_score is None
                             or book.match_score < opts.ask_below))
        if book.match_ambiguous and opts.chooser is None and (
                opts.non_interactive or not opts.ask_asin):
            # cannot ask: record it so the run summary and report flag it rather
            # than silently committing a coin-flip pick
            book.notes.append("multiple equally-scored matches - review edition "
                              "(auto-picked the first)")
        if needs_prompt and (opts.chooser is not None
                             or (opts.ask_asin and not opts.non_interactive)):
            audible = providers.get("audible")
            ask = opts.chooser or prompt_for_asin
            chosen = ask(book, book.final, audible if isinstance(
                audible, AudibleProvider) else None, book.hint or Meta())
            if chosen == "DEFER":
                book.status = "review"
                book.notes.append("waiting in the review queue")
                log.info("%s: needs review - nothing written", book.path.name)
                return book
            if chosen == "SKIP":
                book.status = "skipped"
                book.notes.append("skipped by operator")
                return book
            if chosen and isinstance(audible, AudibleProvider):
                product = audible.fetch_by_asin(chosen)
                if product:
                    picked = audible.to_meta(product)
                    picked.match_score = 100.0
                    book.final.merge_from(picked, overwrite=True)
                    book.match_score = 100.0
                    book.providers_used.append("audible:manual")
                    apply_output_mapping(book.final, cfg, opts)
                    if book.final.cover:
                        book.final.cover, book.final.cover_mime = process_cover(
                            book.final.cover, book.final.cover_mime or "image/jpeg", cfg)
                    log.info("%s: operator selected ASIN %s", book.path.name, chosen)
                else:
                    log.warning("%s: ASIN %s returned nothing", book.path.name, chosen)

        if not book.final.title or not book.final.author:
            book.status = "unknown"
            book.issues.append("Could not determine title/author")
            log.warning("unidentified: %s", book.path)
            return book

        if opts.only_missing and book.existing.title and book.existing.author and book.existing.cover:
            book.status = "skipped"
            return book

        total = len(book.files)
        changed: List[str] = []
        for idx, f in enumerate(sorted(book.files, key=natural_key), start=1):
            try:
                original = read_tags(f)
            except TagError:
                original = Meta(source="existing")
            backup.add(f, original)
            per_file = dataclasses.replace(book.final)
            per_file.cover = book.final.cover
            per_file.cover_mime = book.final.cover_mime
            # Every file in a book carries the book's title by default, so all
            # files agree. Deriving a title per file from its filename makes
            # them disagree (noise-stripping collapses 'X Part 2' to 'X'), and
            # Plex shows the album title anyway.
            if total > 1 and opts.chapter_titles:
                chap, _ = clean_title(f.stem)
                per_file.title = chap or book.final.title
            elif total > 1 and cfg.get("chapter_title_template"):
                chap = render_chapter_title(cfg["chapter_title_template"],
                                            book, idx, total)
                if chap:
                    per_file.title = chap
            written = write_tags(f, per_file, overwrite=opts.force,
                                 cover_mode=opts.cover_mode, track=idx, total=total,
                                 dry_run=opts.dry_run, force_track=opts.renumber,
                                 force_fields=opts.force_fields,
                                 preserve_times=opts.preserve_mtime)
            changed.extend(written)

        if opts.write_cover_file:
            save_cover_file(book, book.final, opts.dry_run)
        changed.extend(write_abs_sidecars(book, book.final, cfg, opts.dry_run))

        book.changes = sorted(set(changed))
        book.status = "updated" if book.changes else "ok"
        log.info("%s%s -> %s [%s]", "[dry-run] " if opts.dry_run else "",
                 book.path.name, book.final.title, ", ".join(book.providers_used) or "none")
    except Exception as exc:  # noqa: BLE001
        book.status = "failed"
        book.error = str(exc)
        log.error("failed %s: %s", book.path, exc)
    return book


class Interrupted(RuntimeError):
    """Ctrl-C during processing. Carries whatever finished."""

    def __init__(self, done: Sequence[Book]):
        super().__init__("interrupted")
        self.done = list(done)


# Set by the web UI's Cancel button. run_parallel treats it exactly like
# Ctrl-C (Interrupted -> snapshot flushed, rollback-able); the CLI never sets it.
CANCEL = threading.Event()


def run_parallel(books: Sequence[Book], fn, workers: int) -> List[Book]:
    out: List[Book] = []
    if workers <= 1:
        try:
            for b in books:
                if CANCEL.is_set():
                    raise KeyboardInterrupt
                out.append(fn(b))
        except KeyboardInterrupt:
            raise Interrupted(out)
        return out

    pool = ThreadPoolExecutor(max_workers=workers, thread_name_prefix="tag")
    futures = {pool.submit(fn, b): b for b in books}
    try:
        for fut in as_completed(futures):
            book = futures[fut]
            if fut.cancelled():
                continue
            try:
                out.append(fut.result())
            except Exception as exc:  # noqa: BLE001
                book.status = "failed"
                book.error = str(exc)
                out.append(book)
            if CANCEL.is_set():
                # stop queued books; books already running finish (their
                # originals are in the snapshot) and are drained above
                for other in futures:
                    other.cancel()
        if CANCEL.is_set():
            raise KeyboardInterrupt
    except KeyboardInterrupt:
        for fut in futures:
            fut.cancel()
        try:
            pool.shutdown(wait=False, cancel_futures=True)
        except TypeError:                      # Python 3.8
            pool.shutdown(wait=False)
        raise Interrupted(out)
    finally:
        try:
            pool.shutdown(wait=False)
        except Exception:  # noqa: BLE001
            pass
    return sorted(out, key=lambda b: str(b.path))


# ==========================================================================
# organise / rename
# ==========================================================================

def template_fields(book: Book, index: Optional[int] = None,
                    total: Optional[int] = None,
                    sanitize: bool = True) -> Dict[str, str]:
    """Values available to the templates.

    sanitize=True strips characters illegal in filenames. Tag values keep
    their punctuation, so it is False for chapter titles.
    """
    clean = safe_name if sanitize else (lambda x, *a, **k: str(x))
    m = book.final if book.final.title else book.existing
    idx = first_int(m.series_index)
    track = index if index is not None else None
    width = max(2, len(str(total))) if total else 2
    return {
        "author": clean(m.author or ""),
        "title": clean(m.title or ""),
        "series": clean(m.series or ""),
        "index": str(idx) if idx is not None else "",
        "index2": f"{idx:02d}" if idx is not None else "",
        "year": str(m.year or ""),
        "asin": str(m.asin or ""),
        "narrator": clean(m.narrator or ""),
        "track": str(track) if track is not None else "",
        "track2": f"{track:0{width}d}" if track is not None else "",
        "total": str(total or ""),
    }


def render_template(template: str, fields: Dict[str, str]) -> Optional[str]:
    try:
        text = template.format(**fields)
    except (KeyError, IndexError, ValueError) as exc:
        log.warning("bad template %r: %s", template, exc)
        return None
    # collapse the gaps left by empty fields
    text = re.sub(r"\s*[-\u2013\u2014]\s*(?=[/\\]|$)", "", text)
    text = re.sub(r"[/\\]{2,}", "/", text)
    parts = [safe_name(part.strip(" -\u2013\u2014,"))
             for part in re.split(r"[/\\]", text) if part.strip(" -\u2013\u2014,")]
    return "/".join(p for p in parts if p) or None


def render_chapter_title(template: str, book: Book, index: int,
                         total: int) -> Optional[str]:
    """TITLE tag for one file of a multi-file book."""
    fields = template_fields(book, index=index, total=total, sanitize=False)
    try:
        text = str(template).format(**fields).strip()
    except (KeyError, IndexError, ValueError) as exc:
        log.warning("bad chapter_title_template %r: %s", template, exc)
        return None
    return text or None


def plan_layout(book: Book, root: Path, cfg: Dict[str, Any]) -> Optional[Path]:
    m = book.final if book.final.title else book.existing
    if not m.title or not m.author:
        return None
    fields = template_fields(book)
    template = (cfg["organize_template"] if m.series
                else cfg["organize_template_no_series"])
    rendered = render_template(template, fields)
    if not rendered:
        return None
    return root.joinpath(*rendered.split("/"))


def _organize_base(scan_root: Path, books: Sequence[Book],
                   cfg: Dict[str, Any]) -> Path:
    """Where the Author/Series/Book tree is rooted.

    Always the library the user pointed at - never a book's own folder, and
    never a climb above the scan root (that once produced C:\\). The only
    special case is being pointed at a single dedicated book folder, where the
    tree roots at that folder's parent so it does not nest inside itself.
    """
    scan_root = scan_root.resolve()
    book_dirs = [b.path.resolve() for b in books]

    configured = cfg.get("library")
    if configured:
        lib = Path(str(configured)).expanduser().resolve()
        if lib.is_dir() and (lib == scan_root or lib in scan_root.parents):
            base = lib
        else:
            base = scan_root
    else:
        base = scan_root

    # pointed at ONE dedicated book folder: root the tree one level up
    if len(books) == 1 and book_dirs[0] == base:
        parent = base.parent
        if parent and parent != base:
            log.info("organize: target is a single book folder; rooting the "
                     "moved tree at its parent %s", parent)
            return parent
    return base


def _resolve_conflict(kind: str, clean_count: int,
                      conflicts: List[Tuple[str, List[str]]],
                      dry_run: bool, non_interactive: bool,
                      on_conflict: str = "ask") -> str:
    """Show the conflict, then decide how to proceed.

    Returns 'clean' (do the non-conflicting ones) or 'abort' (do nothing).
    Only reached on real runs; dry runs print a full preview and never prompt.
    Non-interactive runs abort for safety unless on_conflict says 'clean'
    (the web UI asks first, then passes its answer here).
    """
    log.warning("%s: %d destination(s) would receive more than one item:", kind,
                len(conflicts))
    for dest, names in conflicts[:20]:
        log.warning("    %s  <-  %s", Path(dest).name, ", ".join(names))
    if len(conflicts) > 20:
        log.warning("    ... and %d more", len(conflicts) - 20)
    log.warning("%d %s have NO conflict and can proceed.", clean_count,
                "book(s)" if kind.startswith("organize") else "file(s)")

    if on_conflict in ("clean", "abort"):
        log.warning("%s: --on-conflict %s", kind, on_conflict)
        return on_conflict
    if non_interactive:
        log.warning("%s: conflicts present and running non-interactively - "
                    "nothing moved. Re-run without -y to choose, or fix the "
                    "conflicts.", kind)
        return "abort"

    print("")
    print(f"  {len(conflicts)} conflict(s); {clean_count} clean.")
    print("  [c] proceed with the clean ones only")
    print("  [a] abort, change nothing")
    while True:
        try:
            choice = input("  Choose c/a: ").strip().lower()
        except (EOFError, KeyboardInterrupt):
            return "abort"
        if choice in ("c", "clean", "proceed"):
            return "clean"
        if choice in ("a", "abort", "", "n"):
            return "abort"


def do_organize(books: Sequence[Book], root: Path, cfg: Dict[str, Any],
                dry_run: bool, non_interactive: bool = False,
                on_conflict: str = "ask") -> int:
    scan_root = root.resolve()
    base = _organize_base(scan_root, books, cfg)

    # how many books live directly in each folder - a folder shared by several
    # books (loose single-file books) cannot be moved as a unit
    from collections import Counter
    path_counts = Counter(b.path.resolve() for b in books)

    # plan first, for a whole-run collision check. Every book lands in exactly
    # one bucket so the totals always reconcile with the scan count.
    plan: List[Tuple[Book, Path, bool]] = []   # (book, dest_folder, move_folder)
    held: List[str] = []           # uncertain metadata
    already: List[str] = []        # already in the right place
    undetermined: List[str] = []   # no destination could be built
    for b in books:
        m = b.final if b.final.title else b.existing
        if b.match_score is not None and b.match_score < 99.5 and not m.asin:
            held.append(b.path.name)
            log.warning("uncertain metadata, not moving: %s (score %.0f)",
                        b.path.name, b.match_score if b.match_score else 0)
            continue
        dest = plan_layout(b, base, cfg)
        if dest is None:
            undetermined.append(b.path.name)
            log.warning("cannot determine a destination for %s - skipping", b.path.name)
            continue
        dest = dest.resolve()
        src_dir = b.path.resolve()

        # a folder is movable as a unit only if this is the sole book in it and
        # it is neither the scan root, the base, nor an ancestor of the base
        dedicated = (path_counts[src_dir] == 1 and src_dir != scan_root
                     and src_dir != base and src_dir not in base.parents)

        if dedicated:
            if dest == src_dir:
                already.append(b.path.name)
                continue
            if src_dir in dest.parents:
                undetermined.append(b.path.name)
                log.warning("skip %s: destination would be inside the source. "
                            "Point organize at the LIBRARY ROOT.", b.path.name)
                continue
            plan.append((b, dest, True))
        else:
            # move this book's FILES into a new folder; never move the shared dir
            if any(f.resolve().parent == dest for f in b.files):
                already.append(b.path.name)
                continue
            plan.append((b, dest, False))

    # find destinations that more than one book targets
    dests: Dict[str, List[str]] = {}
    for b, dest, _ in plan:
        dests.setdefault(str(dest).lower(), []).append(b.path.name)
    clash_keys = {d for d, n in dests.items() if len(n) > 1}

    clean_plan = [(b, dest, mv) for (b, dest, mv) in plan
                  if str(dest).lower() not in clash_keys]
    conflict_count = len(plan) - len(clean_plan)

    def _breakdown() -> None:
        parts = [f"{len(books)} scanned",
                 f"{len(clean_plan)} to move",
                 f"{conflict_count} in conflict"]
        if already:
            parts.append(f"{len(already)} already in place")
        if held:
            parts.append(f"{len(held)} held (uncertain metadata)")
        if undetermined:
            parts.append(f"{len(undetermined)} no destination")
        log.info("organize accounting: " + ", ".join(parts))

    # Show the COMPLETE plan - every book and what would happen to it - before
    # anything is written, on dry runs AND real runs. A real run then asks
    # whether to proceed (only when there are conflicts to resolve).
    prefix = "[dry-run] " if dry_run else ""
    log.info("%sorganize plan:", prefix)
    for b, dest, move_folder in sorted(plan, key=lambda t: str(t[1]).lower()):
        if str(dest).lower() in clash_keys:
            log.warning("  %sCONFLICT  %s -> %s  (shares destination)",
                        prefix, b.path.name, dest)
        elif move_folder:
            log.info("  %smove      %s -> %s", prefix, b.path.name, dest)
        else:
            log.info("  %smove %d file(s)  %r -> %s",
                     prefix, len(b.files), (b.final.title or b.path.name), dest)
    for name in sorted(already):
        log.info("  %sin place  %s", prefix, name)
    for name in sorted(held):
        log.info("  %sheld      %s  (uncertain metadata)", prefix, name)
    for name in sorted(undetermined):
        log.info("  %sno dest   %s", prefix, name)
    _breakdown()

    if dry_run:
        if clash_keys:
            log.warning("[dry-run] %d destination(s) have a conflict; on a real run "
                        "you can proceed with the clean ones or abort.",
                        len(clash_keys))
        return len(clean_plan)

    if clash_keys:
        conflicts = [(d, dests[d]) for d in sorted(clash_keys)]
        decision = _resolve_conflict("organize", len(clean_plan), conflicts,
                                     dry_run, non_interactive, on_conflict)
        if decision == "abort":
            log.warning("organize: nothing moved.")
            return 0
        log.info("organize: proceeding with %d clean book(s); skipping %d "
                 "in conflict.", len(clean_plan), len(plan) - len(clean_plan))
        plan = clean_plan
    elif not non_interactive:
        # no conflicts: still confirm before a real move
        try:
            if input(f"  Move {len(plan)} book(s)? [y/N] ").strip().lower() \
                    not in ("y", "yes"):
                log.warning("organize: nothing moved.")
                return 0
        except (EOFError, KeyboardInterrupt):
            log.warning("organize: nothing moved.")
            return 0

    # plan already shown and confirmed; execute quietly, reporting only trouble
    moved = 0
    for b, dest, move_folder in plan:
        if move_folder:
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.move(str(b.path), str(dest))
            moved += 1
        else:
            file_targets = {}
            collision = False
            for f in b.files:
                tgt = dest / f.name
                if str(tgt).lower() in file_targets or tgt.exists():
                    log.error("  would overwrite %s - skipping %r",
                              tgt.name, (b.final.title or b.path.name))
                    collision = True
                    break
                file_targets[f] = tgt
            if collision:
                continue
            dest.mkdir(parents=True, exist_ok=True)
            for f, tgt in file_targets.items():
                shutil.move(str(f), str(tgt))
            moved += 1

    verb = "planned" if dry_run else "moved"
    log.info("organize: %d book(s) %s", moved, verb)
    if not clash_keys:
        _breakdown()
    if already:
        log.info("organize: %d book(s) already in the right place.", len(already))
    if held:
        log.warning("organize: %d book(s) held back for uncertain metadata - "
                    "tag them first (tag --ask-asin), then organize again:", len(held))
        for name in held[:12]:
            log.warning("    %s", name)
        if len(held) > 12:
            log.warning("    ... and %d more", len(held) - 12)
    if undetermined:
        log.warning("organize: %d book(s) had no usable destination.",
                    len(undetermined))
    return moved


def do_rename(books: Sequence[Book], cfg: Dict[str, Any], dry_run: bool,
              non_interactive: bool = False, on_conflict: str = "ask") -> int:
    renamed = 0
    skipped = 0

    # Plan every rename first, then refuse to execute if two sources would land
    # on the same target - renaming three books onto 'Book 1.m4b' destroys two
    # of them. A collision means the books were mis-grouped; stop and report.
    plan: List[Tuple[Path, Path]] = []
    for b in books:
        total = len(b.files)
        files = sorted(b.files, key=natural_key)
        single = total < 2
        template = cfg["rename_template_single"] if single else cfg["rename_template"]
        for idx, f in enumerate(files, start=1):
            stem = render_template(template, template_fields(b, index=idx, total=total))
            if not stem:
                continue
            new = f.with_name(f"{stem}{f.suffix.lower()}")
            if new == f:
                continue
            plan.append((f, new))

    # collision detection across the WHOLE run
    targets: Dict[str, List[Path]] = {}
    for src, dst in plan:
        targets.setdefault(str(dst).lower(), []).append(src)
    clash_keys = {t for t, srcs in targets.items() if len(srcs) > 1}
    clean_plan = [(src, dst) for (src, dst) in plan
                  if str(dst).lower() not in clash_keys]
    total_files = sum(len(b.files) for b in books)
    already_named = total_files - len(plan)

    def _rename_breakdown() -> None:
        parts = [f"{total_files} file(s) across {len(books)} book(s)",
                 f"{len(clean_plan)} to rename",
                 f"{len(plan) - len(clean_plan)} in conflict",
                 f"{max(0, already_named)} already named correctly"]
        log.info("rename accounting: " + ", ".join(parts))

    # Show the full plan first, on dry runs AND real runs.
    prefix = "[dry-run] " if dry_run else ""
    log.info("%srename plan:", prefix)
    for src, dst in sorted(plan, key=lambda t: str(t[1]).lower()):
        if str(dst).lower() in clash_keys:
            log.warning("  %sCONFLICT %s -> %s  (shares target)",
                        prefix, src.name, dst.name)
        elif dst.exists():
            log.warning("  %sskip     %s: %s already exists",
                        prefix, src.name, dst.name)
        else:
            log.info("  %srename   %s -> %s", prefix, src.name, dst.name)
    _rename_breakdown()

    if dry_run:
        if clash_keys:
            log.warning("[dry-run] %d target(s) have a conflict; on a real run you "
                        "can proceed with the clean ones or abort.", len(clash_keys))
        return len(clean_plan)

    if clash_keys:
        conflicts = [(t, [s.name for s in targets[t]]) for t in sorted(clash_keys)]
        decision = _resolve_conflict("rename", len(clean_plan), conflicts,
                                     dry_run, non_interactive, on_conflict)
        if decision == "abort":
            log.warning("rename: nothing renamed. Run 'inspect' on that folder, "
                        "or move those books into their own subfolders first.")
            return 0
        log.info("rename: proceeding with %d clean file(s); skipping %d in conflict.",
                 len(clean_plan), len(plan) - len(clean_plan))
        plan = clean_plan
    elif not non_interactive:
        try:
            if input(f"  Rename {len(plan)} file(s)? [y/N] ").strip().lower() \
                    not in ("y", "yes"):
                log.warning("rename: nothing renamed.")
                return 0
        except (EOFError, KeyboardInterrupt):
            log.warning("rename: nothing renamed.")
            return 0

    for src, dst in plan:
        if dst.exists():
            skipped += 1
            continue
        src.rename(dst)
        renamed += 1
    if skipped:
        log.info("rename: %d file(s) skipped (target already exists)", skipped)
    if renamed == 0 and not skipped:
        log.info("rename: every file is already named correctly - nothing to do")
    return renamed


# ==========================================================================
# reports
# ==========================================================================

def build_summary(books: Sequence[Book], dupes: Sequence[Sequence[Book]]) -> Dict[str, Any]:
    return {
        "generated": dt.datetime.now().isoformat(timespec="seconds"),
        "version": __version__,
        "books_processed": len(books),
        "books_updated": sum(1 for b in books if b.status == "updated"),
        "books_ok": sum(1 for b in books if b.status == "ok"),
        "books_skipped": sum(1 for b in books if b.status == "skipped"),
        "books_failed": sum(1 for b in books if b.status == "failed"),
        "books_unknown": sum(1 for b in books if b.status == "unknown"),
        "books_issues": sum(1 for b in books if b.status == "issues"),
        "books_review": sum(1 for b in books if b.status == "review"),
        "books_with_issues": sum(1 for b in books if b.issues),
        "books_with_notes": sum(1 for b in books if b.notes),
        "books_below_100_match": sum(1 for b in books
                                     if b.match_score is not None and b.match_score < 100),
        "duplicate_groups": len(dupes),
        "files": sum(len(b.files) for b in books),
    }


def rows_for(books: Sequence[Book]) -> List[Dict[str, Any]]:
    rows = []
    for b in books:
        m = b.final if b.final.title else b.existing
        row = {"path": str(b.path), "status": b.status, "files": len(b.files),
               "providers": ", ".join(b.providers_used),
               "issues": "; ".join(b.issues), "notes": "; ".join(b.notes),
               "score": ("" if b.match_score is None else f"{b.match_score:.0f}"),
               "changes": ", ".join(b.changes),
               "error": b.error, "cover": "yes" if m.cover else "no"}
        for k in FIELDS:
            row[k] = getattr(m, k) or ""
        rows.append(row)
    return rows


def write_reports(books: Sequence[Book], dupes: Sequence[Sequence[Book]],
                  cfg: Dict[str, Any], formats: Iterable[str]) -> List[Path]:
    out_dir = Path(cfg["report_dir"])
    out_dir.mkdir(parents=True, exist_ok=True)
    stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    summary = build_summary(books, dupes)
    rows = rows_for(books)
    written: List[Path] = []

    formats = set(formats)
    if "json" in formats:
        p = out_dir / f"report-{stamp}.json"
        p.write_text(json.dumps(
            {"summary": summary, "books": rows,
             "duplicates": [[str(b.path) for b in g] for g in dupes]},
            indent=2, ensure_ascii=False), encoding="utf-8")
        written.append(p)

    if "csv" in formats:
        p = out_dir / f"report-{stamp}.csv"
        cols = (["path", "status", "files", "providers", "cover", "score"]
                + FIELDS + ["issues", "notes", "changes", "error"])
        with p.open("w", newline="", encoding="utf-8-sig") as fh:
            w = csv.DictWriter(fh, fieldnames=cols, extrasaction="ignore")
            w.writeheader()
            for r in rows:
                w.writerow(r)
        written.append(p)

    if "html" in formats:
        p = out_dir / f"report-{stamp}.html"
        p.write_text(render_html(summary, rows, dupes), encoding="utf-8")
        written.append(p)

    for p in written:
        log.info("report: %s", p)
    return written


def render_html(summary: Dict[str, Any], rows: List[Dict[str, Any]],
                dupes: Sequence[Sequence[Book]]) -> str:
    def esc(v):
        return html.escape(str(v or ""))

    cards = "".join(
        f'<div class="card"><div class="n">{esc(v)}</div><div class="l">{esc(k.replace("_", " "))}</div></div>'
        for k, v in summary.items() if isinstance(v, int))

    head_cols = ["status", "title", "author", "series", "series_index", "narrator",
                 "year", "publisher", "cover", "score", "providers", "issues",
                 "notes", "path"]
    thead = "".join(f"<th>{esc(c.replace('_', ' '))}</th>" for c in head_cols)
    body = []
    for r in rows:
        cls = {"updated": "u", "failed": "f", "unknown": "w", "issues": "w",
               "skipped": "s"}.get(r["status"], "o")
        tds = "".join(f"<td>{esc(r.get(c))}</td>" for c in head_cols)
        body.append(f'<tr class="{cls}">{tds}</tr>')

    dup_html = ""
    if dupes:
        items = "".join("<li>" + "<br>".join(esc(b.path) for b in g) + "</li>" for g in dupes)
        dup_html = f"<h2>Duplicate candidates</h2><ul class='dupes'>{items}</ul>"

    return f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<title>{PROGRAM} report</title>
<style>
 body{{font:14px/1.45 system-ui,Segoe UI,Roboto,sans-serif;margin:24px;color:#1b1b1b;background:#fafafa}}
 h1{{margin:0 0 4px}} .sub{{color:#666;margin-bottom:18px}}
 .cards{{display:flex;flex-wrap:wrap;gap:10px;margin-bottom:22px}}
 .card{{background:#fff;border:1px solid #e2e2e2;border-radius:8px;padding:10px 16px;min-width:110px}}
 .card .n{{font-size:22px;font-weight:600}} .card .l{{color:#666;font-size:12px;text-transform:uppercase}}
 table{{border-collapse:collapse;width:100%;background:#fff;font-size:13px}}
 th,td{{border:1px solid #e6e6e6;padding:5px 8px;text-align:left;vertical-align:top}}
 th{{background:#f0f0f0;position:sticky;top:0}}
 tr.u td:first-child{{border-left:3px solid #2f7d32}}
 tr.f td:first-child{{border-left:3px solid #c62828}}
 tr.w td:first-child{{border-left:3px solid #ef6c00}}
 tr.s td:first-child{{border-left:3px solid #999}}
 td:last-child{{font-family:ui-monospace,Consolas,monospace;font-size:11px;color:#555}}
 .dupes li{{margin-bottom:8px;font-family:ui-monospace,Consolas,monospace;font-size:12px}}
</style></head><body>
<h1>{PROGRAM} report</h1>
<div class="sub">generated {esc(summary['generated'])} &middot; v{esc(summary['version'])}</div>
<div class="cards">{cards}</div>
<table><thead><tr>{thead}</tr></thead><tbody>{''.join(body)}</tbody></table>
{dup_html}
</body></html>"""


# ==========================================================================
# diagnostics
# ==========================================================================

LIBRARY_FIELDS = ("title", "author", "narrated_by", "publisher", "summary",
                  "release_date", "series_name", "series_sequence", "asin",
                  "language", "filename", "key")

SCAN_SKIP = {"node_modules", "windows", "program files", "program files (x86)",
             "$recycle.bin", "system volume information", ".git", "temp", "tmp",
             "cache", "caches", "packages", "winsxs"}


def looks_like_library(data: Any) -> Optional[List[Dict[str, Any]]]:
    """Is this JSON a list of book records?"""
    if isinstance(data, dict):
        data = data.get("books") or data.get("library") or data.get("items")
    if not isinstance(data, list) or not data:
        return None
    head = [e for e in data[:5] if isinstance(e, dict)]
    if not head:
        return None
    if not any(("title" in e or "filename" in e or "asin" in e) for e in head):
        return None
    return [e for e in data if isinstance(e, dict)]


def find_json_libraries(roots: Sequence[Path], max_depth: int = 5,
                        max_mb: int = 64) -> List[Tuple[Path, int, Dict[str, int]]]:
    """Walk for JSON files that look like OpenAudible libraries."""
    found: List[Tuple[Path, int, Dict[str, int]]] = []
    seen: set = set()
    for root in roots:
        try:
            root = root.expanduser().resolve()
        except OSError:
            continue
        if not root.is_dir() or str(root).lower() in seen:
            continue
        seen.add(str(root).lower())
        base_depth = len(root.parts)
        for dirpath, dirnames, filenames in os.walk(root):
            here = Path(dirpath)
            if len(here.parts) - base_depth >= max_depth:
                dirnames[:] = []
                continue
            dirnames[:] = [d for d in dirnames
                           if d.lower() not in SCAN_SKIP and not d.startswith(".")]
            for fn in filenames:
                if not fn.lower().endswith(".json"):
                    continue
                p = here / fn
                key = str(p).lower()
                if key in seen:
                    continue
                seen.add(key)
                try:
                    if p.stat().st_size > max_mb * 1024 * 1024:
                        continue
                    data = json.loads(p.read_text(encoding="utf-8", errors="replace"))
                except Exception:  # noqa: BLE001
                    continue
                entries = looks_like_library(data)
                if not entries:
                    continue
                counts = {f: sum(1 for e in entries if e.get(f) not in (None, "", []))
                          for f in LIBRARY_FIELDS}
                found.append((p, len(entries), counts))
    return sorted(found, key=lambda t: (-sum(1 for v in t[2].values() if v),
                                        -t[1], str(t[0])))


def do_find_json(cfg: Dict[str, Any], library: Optional[Path],
                 extra: Optional[Sequence[str]] = None) -> int:
    roots: List[Path] = [Path.cwd(), app_dir()]
    for e in extra or []:
        roots.append(Path(e).expanduser())
    if cfg["openaudible_dir"]:
        roots.append(Path(cfg["openaudible_dir"]))
    configured = cfg["openaudible_json"]
    if configured:
        for c in ([configured] if isinstance(configured, str) else configured):
            roots.append(Path(str(c)).parent)
    home = Path.home()
    roots += [home / "OpenAudible", home / "Documents", home / "Downloads",
              home / "Desktop", Path("C:/OpenAudible"), home]
    if library:
        roots.append(library.parent)
    # any OpenAudible folder sitting at the root of another fixed drive
    if os.name == "nt":
        for letter in "DEFGHIJKLMNOPQRSTUVWXYZ":
            d = Path(f"{letter}:/OpenAudible")
            try:
                if d.is_dir():
                    roots.append(d)
            except OSError:
                pass

    print("")
    print("=" * 72)
    print(f"{PROGRAM} {__version__} - JSON library scan")
    print("=" * 72)
    print("Searching (max depth 5):")
    for r in roots:
        print(f"  {r}")
    print("")

    hits = find_json_libraries(roots)
    if not hits:
        print("  No book-library JSON found.")
        print("  In OpenAudible use Library > Reveal to open the folder holding the")
        print("  live books.json, or File > Export to JSON to write a full dump.")
        print("  Add more places to search with: doctor --find-json --scan D:\\ E:\\path")
        return 1

    rich = [f for f in LIBRARY_FIELDS if f not in ("title", "author", "filename", "key")]
    for path, count, counts in hits:
        missing = [f for f in rich if not counts.get(f)]
        partialf = [f for f in rich if 0 < counts.get(f, 0) < count]
        verdict = "FULL   " if not missing else "partial"
        print(f"  [{verdict}] {path}   ({count} entries)")
        have = [f"{f} {counts[f]}/{count}" for f in LIBRARY_FIELDS if counts.get(f)]
        print(f"            has    : {', '.join(have)}")
        if missing:
            print(f"            MISSING: {', '.join(missing)}")
        if partialf:
            print(f"            partial: {', '.join(partialf)}")
        print("")

    # suggest at most two: the richest file, plus the largest one that adds
    # entries the richest lacks. Blindly merging every hit risks pulling in a
    # stale library.
    suggest = [hits[0]]
    for h in hits[1:]:
        if h[1] > hits[0][1]:
            suggest.append(h)
            break
    print("  Suggested config:")
    print("")
    print("  openaudible_json:")
    for path, _, _ in suggest:
        print(f'    - "{str(path).replace(chr(92), "/")}"')
    print("")
    counts = {c for _, c, _ in hits}
    if len(counts) > 1:
        print("  NOTE: these files hold different numbers of books "
              f"({', '.join(str(c) for c in sorted(counts, reverse=True))}).")
        print("  A smaller one may be a stale or separate library - check before")
        print("  adding it, since merged sources fill each other's gaps.")
        print("")
    return 0


FIELD_TAGS = [
    ("title",            "TALB (album)",          "\u00a9alb",  "ALBUM"),
    ("album",            "TALB (album)",          "\u00a9alb",  "ALBUM"),
    ("author",           "TPE1 (artist)",         "\u00a9ART",  "ARTIST"),
    ("albumartist",      "TPE2 (album artist)",   "aART",   "ALBUMARTIST"),
    ("narrator",         "TCOM (composer)",       "\u00a9wrt",  "COMPOSER + NARRATOR"),
    ("series",           "MVNM + TXXX:SERIES",    "\u00a9mvn",  "MOVEMENTNAME + SERIES"),
    ("series_index",     "MVIN + TXXX:SERIES-PART", "\u00a9mvi", "MOVEMENT + SERIES-PART"),
    ("genre",            "TCON",                  "\u00a9gen",  "GENRE"),
    ("year",             "TDRC",                  "\u00a9day",  "DATE"),
    ("publisher",        "TPUB",                  "\u00a9pub",  "PUBLISHER"),
    ("description",      "COMM:description",      "desc/ldes", "DESCRIPTION"),
    ("comment",          "COMM (no description)", "\u00a9cmt",  "COMMENT"),
    ("language",         "TLAN",                  "freeform", "LANGUAGE"),
    ("subtitle",         "TIT3",                  "freeform", "SUBTITLE"),
    ("asin",             "TXXX:ASIN",             "freeform", "ASIN"),
    ("isbn",             "TXXX:ISBN",             "freeform", "ISBN"),
    ("audible_url",      "TXXX:AUDIBLE_URL",      "freeform", "AUDIBLE_URL"),
    ("author_url",       "TXXX:AUTHOR_URL",       "freeform", "AUTHOR_URL"),
    ("original_release", "TXXX:ORIGINAL_RELEASE", "freeform", "ORIGINAL_RELEASE"),
    ("track",            "TRCK  (--renumber)",    "trkn",   "TRACKNUMBER"),
    ("disc",             "TPOS",                  "disk",   "DISCNUMBER"),
]


def do_fields() -> int:
    """Print which tag each field name writes. Writes nothing."""
    print("")
    print("=" * 78)
    print(f"{PROGRAM} {__version__} - field names for --overwrite-fields")
    print("=" * 78)
    print(f"  {'field':<18} {'MP3 (ID3)':<26} {'MP4':<10} Vorbis")
    print("  " + "-" * 74)
    for name, id3, mp4, vorbis in FIELD_TAGS:
        print(f"  {name:<18} {id3:<26} {mp4:<10} {vorbis}")
    print("")
    print("  Notes")
    print("   - 'author' writes the Artist tag. The Album Artist tag is a separate")
    print("     field called 'albumartist' - listing only 'author' leaves it alone.")
    print("   - With --plex both are set to the author, but they are still written")
    print("     under their own field names, so both must be listed to replace both.")
    print("   - 'track' is normally driven by --renumber (file order), not by a")
    print("     provider. --renumber rewrites it whatever the overwrite settings say.")
    print("   - 'title' and 'album' are the same tag: the book title.")
    print("   - Sort tags (TSOA/TSO2/TSOP, soal/soaa) follow the title and author")
    print("     automatically and have no field name of their own.")
    print("")
    return 0


def do_search(cfg: Dict[str, Any], title: str, author: Optional[str],
              show_raw: bool = False) -> int:
    """Query Audible directly and show every strategy's result. Writes nothing."""
    prov = AudibleProvider(cfg)
    print("")
    print("=" * 74)
    print(f"{PROGRAM} {__version__} - Audible search")
    print("=" * 74)
    print(f"  region : {cfg['audible_region']} -> {prov._host()}")
    print(f"  title  : {title!r}")
    print(f"  author : {author!r}")
    print("")

    base = {"num_results": "20", "products_sort_by": "Relevance",
            "response_groups": AUDIBLE_GROUPS, "image_sizes": AUDIBLE_IMAGE_SIZES}
    hint = Meta(title=title, author=author)
    any_hit = False
    for label, extra in prov._attempts(title, author):
        params = dict(base, **extra)
        url = f"https://{prov._host()}/1.0/catalog/products?" + urllib.parse.urlencode(params)
        data = http_json(url, cfg, prov.limiter, f"audible-{label}")
        products = [p for p in ((data or {}).get("products") or []) if isinstance(p, dict)]
        print(f"  [{label}] {extra}")
        print(f"      {len(products)} result(s)")
        if products:
            any_hit = True
            for prod in products[:8]:
                score = prov.score(hint, str(prod.get("title") or ""),
                                   prov.names(prod, "authors") or "")
                series = prod.get("series") or [{}]
                stitle = series[0].get("title") if series and isinstance(series[0], dict) else ""
                seq = series[0].get("sequence") if series and isinstance(series[0], dict) else ""
                print(f"      [{score:5.1f}] {prod.get('title')}"
                      f" | {prov.names(prod, 'authors')}"
                      f" | {prov.names(prod, 'narrators')}"
                      f" | {stitle}{' #' + str(seq) if seq else ''}"
                      f" | {prod.get('asin')}")
            if show_raw:
                print("      raw first result:")
                print(json.dumps(products[0], indent=2)[:2000])
            break
        print("")

    floor = max(cfg["match_threshold"], cfg["title_only_threshold"])
    print("")
    print(f"  acceptance floor: {floor} "
          f"(match_threshold={cfg['match_threshold']}, "
          f"title_only_threshold={cfg['title_only_threshold']})")
    if not any_hit:
        print("  Nothing found by any strategy. Try the search command with just a")
        print("  distinctive phrase and no author, or check the region setting.")
    print("")
    return 0 if any_hit else 1


# ----------------------------------------------------------------------------
# Embedded build scripts (base64 of build.sh / build.ps1). Lets the single .py
# recreate them when distributed on its own, so `build` works with no extra
# files. Kept in sync with the standalone build.sh / build.ps1.
# ----------------------------------------------------------------------------
_BUILD_SH_B64 = (
    "IyEvdXNyL2Jpbi9lbnYgYmFzaAojCiMgQnVpbGQgYSBzaW5nbGUgc2VsZi1jb250YWluZWQgYXVk"
    "aW9ib29rLXRhZ2dlciBiaW5hcnkgKG5vIFB5dGhvbiBpbnN0YWxsCiMgbmVlZGVkIHRvIFJVTiB0"
    "aGUgcmVzdWx0KS4KIwojIENyZWF0ZXMgYSB0aHJvd2F3YXkgdmlydHVhbCBlbnZpcm9ubWVudCwg"
    "aW5zdGFsbHMgbXV0YWdlbiBwbHVzIHRoZSBvcHRpb25hbAojIGxpYnJhcmllcywgYW5kIHJ1bnMg"
    "UHlJbnN0YWxsZXIgdG8gcHJvZHVjZSBvbmUgcG9ydGFibGUgZXhlY3V0YWJsZS4gUHl0aG9uIElT"
    "CiMgcmVxdWlyZWQgdG8gQlVJTEQgKHJ1biB0aGlzIG9uY2UpOyBpdCBpcyBOT1QgcmVxdWlyZWQg"
    "dG8gcnVuIHRoZSByZXN1bHQgb24KIyBhbm90aGVyIG1hY2hpbmUgb2YgdGhlIHNhbWUgT1MvYXJj"
    "aC4KIwojIE91dHB1dDogIC4vZGlzdC9hdWRpb2Jvb2stdGFnZ2VyCiMKIyBVc2FnZToKIyAgIC4v"
    "YnVpbGQuc2ggICAgICAgICAgICAgICAgICMgbm9ybWFsIGJ1aWxkCiMgICAuL2J1aWxkLnNoIC0t"
    "Y2xlYW4gICAgICAgICAjIHdpcGUgYnVpbGQvIGRpc3QvICouc3BlYyBmaXJzdAojICAgU0NSSVBU"
    "PWZvby5weSAuL2J1aWxkLnNoICAgIyBidW5kbGUgYSBkaWZmZXJlbnQgc291cmNlIGZpbGUKIwoj"
    "IE5vdGVzOgojICAgLSBCdWlsZCBvbiB0aGUgc2FtZSBPUy9hcmNoIHlvdSB3YW50IHRoZSBiaW5h"
    "cnkgZm9yIChhIExpbnV4IGJ1aWxkIG1ha2VzIGEKIyAgICAgTGludXggYmluYXJ5OyBpdCB3aWxs"
    "IG5vdCBydW4gb24gV2luZG93cyBvciBtYWNPUykuCiMgICAtIG11dGFnZW4gaXMgR1BMLTIuMC1v"
    "ci1sYXRlci4gQSBidW5kbGVkIGJpbmFyeSB0aGF0IGVtYmVkcyBpdCBpcywgYXMgYQojICAgICB3"
    "aG9sZSwgY292ZXJlZCBieSB0aGUgR1BMLiBTaGlwcGluZyB0aGUgLnB5IHdpdGggZGVwcyBpbnN0"
    "YWxsZWQgc2VwYXJhdGVseQojICAgICBrZWVwcyB0aGVtIGluZGVwZW5kZW50IHdvcmtzLiBGaW5l"
    "IGZvciBwZXJzb25hbCB1c2UgZWl0aGVyIHdheS4KCnNldCAtZXVvIHBpcGVmYWlsCmNkICIkKGRp"
    "cm5hbWUgIiQwIikiCgpTQ1JJUFQ9IiR7U0NSSVBUOi1hdWRpb2Jvb2stdGFnZ2VyLnB5fSIKTkFN"
    "RT0iJHtOQU1FOi1hdWRpb2Jvb2stdGFnZ2VyfSIKVkVOVj0iJHtWRU5WOi0uYnVpbGQtdmVudn0i"
    "CgojIC0tLS0gb3B0aW9ucyAtLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0t"
    "LS0tLS0tLS0tLS0tLS0tLS0tLS0tCkNMRUFOPTAKZm9yIGFyZyBpbiAiJEAiOyBkbwogICAgY2Fz"
    "ZSAiJGFyZyIgaW4KICAgICAgICAtLWNsZWFuKSBDTEVBTj0xIDs7CiAgICAgICAgKikgZWNobyAi"
    "dW5rbm93biBvcHRpb246ICRhcmciID4mMjsgZXhpdCAyIDs7CiAgICBlc2FjCmRvbmUKCiMgQmVm"
    "b3JlIDIuMC4wIHRoZSBzY3JpcHQgd2FzIHNhdmVkIGFzIGF1ZGlvYm9va190YWdnZXIucHkgLSBz"
    "dGlsbCBhY2NlcHQgdGhhdC4KaWYgW1sgISAtZiAiJFNDUklQVCIgJiYgIiRTQ1JJUFQiID09ICJh"
    "dWRpb2Jvb2stdGFnZ2VyLnB5IiAmJiAtZiAiYXVkaW9ib29rX3RhZ2dlci5weSIgXV07IHRoZW4K"
    "ICAgIGVjaG8gIm5vdGU6IHVzaW5nIGF1ZGlvYm9va190YWdnZXIucHkgLSByZW5hbWUgaXQgdG8g"
    "YXVkaW9ib29rLXRhZ2dlci5weSAodGhlIG5hbWUgc2luY2UgMi4wLjApLiIgPiYyCiAgICBTQ1JJ"
    "UFQ9ImF1ZGlvYm9va190YWdnZXIucHkiCmZpCmlmIFtbICEgLWYgIiRTQ1JJUFQiIF1dOyB0aGVu"
    "CiAgICBlY2hvICJlcnJvcjogc291cmNlIHNjcmlwdCAnJFNDUklQVCcgbm90IGZvdW5kIG5leHQg"
    "dG8gdGhpcyBidWlsZCBzY3JpcHQuIiA+JjIKICAgIGV4aXQgMQpmaQoKIyAtLS0tIGZpbmQgcHl0"
    "aG9uIC0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0t"
    "LS0tLQpQWT0iIgpmb3IgYyBpbiBweXRob24zIHB5dGhvbjsgZG8KICAgIGlmIGNvbW1hbmQgLXYg"
    "IiRjIiA+L2Rldi9udWxsIDI+JjE7IHRoZW4gUFk9IiRjIjsgYnJlYWs7IGZpCmRvbmUKaWYgW1sg"
    "LXogIiRQWSIgXV07IHRoZW4KICAgIGVjaG8gImVycm9yOiBubyBweXRob24zIGZvdW5kLiBJbnN0"
    "YWxsIFB5dGhvbiAzLjkrIGFuZCByZS1ydW4uIiA+JjIKICAgIGV4aXQgMQpmaQplY2hvICJVc2lu"
    "ZyBQeXRob246ICQoIiRQWSIgLS12ZXJzaW9uIDI+JjEpIgoKaWYgW1sgIiRDTEVBTiIgPT0gIjEi"
    "IF1dOyB0aGVuCiAgICBlY2hvICJDbGVhbmluZyBidWlsZC8gZGlzdC8gKi5zcGVjIC4uLiIKICAg"
    "IHJtIC1yZiBidWlsZCBkaXN0IC4vKi5zcGVjCmZpCgojIC0tLS0gaXNvbGF0ZWQgYnVpbGQgdmVu"
    "diAtLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tCmlmIFtb"
    "ICEgLWQgIiRWRU5WIiBdXTsgdGhlbgogICAgZWNobyAiQ3JlYXRpbmcgYnVpbGQgdmVudiBpbiAk"
    "VkVOViAuLi4iCiAgICAiJFBZIiAtbSB2ZW52ICIkVkVOViIKZmkKVkVOVl9QWT0iJFZFTlYvYmlu"
    "L3B5dGhvbiIKCmVjaG8gIkluc3RhbGxpbmcgYnVpbGQgZGVwZW5kZW5jaWVzIC4uLiIKIiRWRU5W"
    "X1BZIiAtbSBwaXAgaW5zdGFsbCAtLXVwZ3JhZGUgcGlwID4vZGV2L251bGwKIyBtdXRhZ2VuIGlz"
    "IHRoZSBvbmx5IGhhcmQgZGVwZW5kZW5jeTsgdGhlIHJlc3QgbGlnaHQgdXAgb3B0aW9uYWwgZmVh"
    "dHVyZXMuCiIkVkVOVl9QWSIgLW0gcGlwIGluc3RhbGwgbXV0YWdlbiByYXBpZGZ1enogUGlsbG93"
    "IFB5WUFNTCBjZXJ0aWZpIHB5aW5zdGFsbGVyCgojIC0tLS0gYnVpbGQgLS0tLS0tLS0tLS0tLS0t"
    "LS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tCklDT05fQVJH"
    "Uz0oKQojIFB5SW5zdGFsbGVyIG9uIExpbnV4IGlnbm9yZXMgLS1pY29uIGZvciBFTEYgYmluYXJp"
    "ZXM7IGxlZnQgb3V0IGJ5IGRlc2lnbi4KCmVjaG8gIlJ1bm5pbmcgUHlJbnN0YWxsZXIgLi4uIgoi"
    "JFZFTlZfUFkiIC1tIFB5SW5zdGFsbGVyIFwKICAgIC0tb25lZmlsZSBcCiAgICAtLWNvbnNvbGUg"
    "XAogICAgLS1uYW1lICIkTkFNRSIgXAogICAgLS1jb2xsZWN0LXN1Ym1vZHVsZXMgbXV0YWdlbiBc"
    "CiAgICAtLWNvbGxlY3QtZGF0YSBjZXJ0aWZpIFwKICAgIC0tbm9jb25maXJtIFwKICAgICIke0lD"
    "T05fQVJHU1tAXX0iIFwKICAgICIkU0NSSVBUIgoKT1VUPSJkaXN0LyROQU1FIgppZiBbWyAtZiAi"
    "JE9VVCIgXV07IHRoZW4KICAgIFNJWkU9IiQoZHUgLWggIiRPVVQiIHwgY3V0IC1mMSkiCiAgICBl"
    "Y2hvICIiCiAgICBlY2hvICJCdWlsdDogJE9VVCAgKCRTSVpFKSIKICAgIGVjaG8gIlRlc3QgaXQ6"
    "ICAkT1VUIC0tdmVyc2lvbiIKICAgIGVjaG8gIiIKICAgIGVjaG8gIkNvcHkgdGhhdCBzaW5nbGUg"
    "ZmlsZSB0byBhbnkgc2FtZS1PUy9hcmNoIG1hY2hpbmUgLSBubyBQeXRob24gbmVlZGVkLiIKZWxz"
    "ZQogICAgZWNobyAiZXJyb3I6IGJ1aWxkIGZpbmlzaGVkIGJ1dCAnJE9VVCcgd2FzIG5vdCBmb3Vu"
    "ZC4iID4mMgogICAgZXhpdCAxCmZpCg=="
)

_BUILD_PS1_B64 = (
    "PCMKLlNZTk9QU0lTCiAgICBCdWlsZHMgYSBzaW5nbGUgc2VsZi1jb250YWluZWQgYXVkaW9ib29r"
    "LXRhZ2dlci5leGUgKG5vIFB5dGhvbiBpbnN0YWxsCiAgICBuZWVkZWQgdG8gUlVOIHRoZSByZXN1"
    "bHQpLgoKLkRFU0NSSVBUSU9OCiAgICBDcmVhdGVzIGEgdGhyb3dhd2F5IHZpcnR1YWwgZW52aXJv"
    "bm1lbnQsIGluc3RhbGxzIG11dGFnZW4gcGx1cyB0aGUgb3B0aW9uYWwKICAgIGxpYnJhcmllcywg"
    "YW5kIHJ1bnMgUHlJbnN0YWxsZXIgdG8gcHJvZHVjZSBvbmUgcG9ydGFibGUgLmV4ZS4gUHl0aG9u"
    "IElTCiAgICByZXF1aXJlZCB0byBCVUlMRCAocnVuIHRoaXMgb25jZSk7IGl0IGlzIE5PVCByZXF1"
    "aXJlZCB0byBydW4gdGhlIHJlc3VsdGluZwogICAgZXhlIG9uIGFueSBvdGhlciBtYWNoaW5lLgoK"
    "ICAgIE91dHB1dDogIC5cZGlzdFxhdWRpb2Jvb2stdGFnZ2VyLmV4ZQoKLk5PVEVTCiAgICAtIFJ1"
    "biBvbiB0aGUgU0FNRSBPUy9hcmNoIHlvdSB3YW50IHRoZSBleGUgZm9yIChXaW5kb3dzIGV4ZSBu"
    "ZWVkcyBXaW5kb3dzKS4KICAgIC0gbXV0YWdlbiBpcyBHUEwtMi4wLW9yLWxhdGVyLiBBIGJ1bmRs"
    "ZWQgYmluYXJ5IHRoYXQgZW1iZWRzIGl0IGlzLCBhcyBhCiAgICAgIHdob2xlLCBjb3ZlcmVkIGJ5"
    "IHRoZSBHUEwuIERpc3RyaWJ1dGluZyB0aGUgLnB5IHNjcmlwdCB3aXRoIGRlcHMgaW5zdGFsbGVk"
    "CiAgICAgIHNlcGFyYXRlbHkga2VlcHMgdGhlbSBpbmRlcGVuZGVudCB3b3Jrcy4gRmluZSBmb3Ig"
    "cGVyc29uYWwgdXNlIGVpdGhlciB3YXkuCgouRVhBTVBMRQogICAgcG93ZXJzaGVsbCAtRXhlY3V0"
    "aW9uUG9saWN5IEJ5cGFzcyAtRmlsZSAuXGJ1aWxkLnBzMQojPgoKW0NtZGxldEJpbmRpbmcoKV0K"
    "cGFyYW0oCiAgICBbc3RyaW5nXSRTY3JpcHQgID0gImF1ZGlvYm9vay10YWdnZXIucHkiLCAgICMg"
    "c291cmNlIHRvIGJ1bmRsZQogICAgW3N0cmluZ10kTmFtZSAgICA9ICJhdWRpb2Jvb2stdGFnZ2Vy"
    "IiwgICAgICAjIG91dHB1dCBleGUgbmFtZSAobm8gZXh0ZW5zaW9uKQogICAgW3N3aXRjaF0kQ29u"
    "c29sZSA9ICR0cnVlLCAgICAgICAgICAgICAgICAgICAjIGtlZXAgdGhlIGNvbnNvbGUgd2luZG93"
    "IChDTEkgdG9vbCkKICAgIFtzd2l0Y2hdJENsZWFuICAgICAgICAgICAgICAgICAgICAgICAgICAg"
    "ICAgIyByZW1vdmUgYnVpbGQvIGRpc3QvICouc3BlYyBmaXJzdAopCgokRXJyb3JBY3Rpb25QcmVm"
    "ZXJlbmNlID0gIlN0b3AiClNldC1Mb2NhdGlvbiAtUGF0aCAkUFNTY3JpcHRSb290CgpmdW5jdGlv"
    "biBGaW5kLVB5dGhvbiB7CiAgICBmb3JlYWNoICgkYyBpbiBAKAogICAgICAgIEB7IGV4ZSA9ICJw"
    "eSI7ICAgICBhcmdzID0gQCgiLTMiKSB9LAogICAgICAgIEB7IGV4ZSA9ICJweXRob24iOyBhcmdz"
    "ID0gQCgpIH0sCiAgICAgICAgQHsgZXhlID0gInB5dGhvbjMiOyBhcmdzID0gQCgpIH0KICAgICkp"
    "IHsKICAgICAgICAkY21kID0gR2V0LUNvbW1hbmQgJGMuZXhlIC1FcnJvckFjdGlvbiBTaWxlbnRs"
    "eUNvbnRpbnVlCiAgICAgICAgaWYgKCRjbWQpIHsKICAgICAgICAgICAgdHJ5IHsgJiAkYy5leGUg"
    "QCgkYy5hcmdzICsgIi0tdmVyc2lvbiIpICo+ICRudWxsOyByZXR1cm4gJGMgfSBjYXRjaCB7fQog"
    "ICAgICAgIH0KICAgIH0KICAgIHRocm93ICJObyBQeXRob24gZm91bmQuIEluc3RhbGwgUHl0aG9u"
    "IDMuOSsgZnJvbSBodHRwczovL3B5dGhvbi5vcmcgYW5kIHJlLXJ1bi4iCn0KCiMgQmVmb3JlIDIu"
    "MC4wIHRoZSBzY3JpcHQgd2FzIHNhdmVkIGFzIGF1ZGlvYm9va190YWdnZXIucHkgLSBzdGlsbCBh"
    "Y2NlcHQgdGhhdC4KaWYgKC1ub3QgKFRlc3QtUGF0aCAkU2NyaXB0KSAtYW5kICRTY3JpcHQgLWVx"
    "ICJhdWRpb2Jvb2stdGFnZ2VyLnB5IiAtYW5kIChUZXN0LVBhdGggImF1ZGlvYm9va190YWdnZXIu"
    "cHkiKSkgewogICAgV3JpdGUtSG9zdCAiTm90ZTogdXNpbmcgYXVkaW9ib29rX3RhZ2dlci5weSAt"
    "IHJlbmFtZSBpdCB0byBhdWRpb2Jvb2stdGFnZ2VyLnB5ICh0aGUgbmFtZSBzaW5jZSAyLjAuMCku"
    "IiAtRm9yZWdyb3VuZENvbG9yIFllbGxvdwogICAgJFNjcmlwdCA9ICJhdWRpb2Jvb2tfdGFnZ2Vy"
    "LnB5Igp9CmlmICgtbm90IChUZXN0LVBhdGggJFNjcmlwdCkpIHsKICAgIHRocm93ICJTb3VyY2Ug"
    "c2NyaXB0ICckU2NyaXB0JyBub3QgZm91bmQgbmV4dCB0byB0aGlzIGJ1aWxkIHNjcmlwdC4iCn0K"
    "CmlmICgkQ2xlYW4pIHsKICAgIFdyaXRlLUhvc3QgIkNsZWFuaW5nIGJ1aWxkLyBkaXN0LyAqLnNw"
    "ZWMgLi4uIiAtRm9yZWdyb3VuZENvbG9yIFllbGxvdwogICAgUmVtb3ZlLUl0ZW0gLVJlY3Vyc2Ug"
    "LUZvcmNlIGJ1aWxkLCBkaXN0IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBSZW1v"
    "dmUtSXRlbSAtRm9yY2UgKi5zcGVjIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCn0KCiRw"
    "eSA9IEZpbmQtUHl0aG9uCiRweUV4ZSA9ICRweS5leGUKJHB5QXJncyA9ICRweS5hcmdzCldyaXRl"
    "LUhvc3QgIlVzaW5nIFB5dGhvbjogJHB5RXhlICQoJHB5QXJncyAtam9pbiAnICcpIiAtRm9yZWdy"
    "b3VuZENvbG9yIEN5YW4KCiMgLS0tIGlzb2xhdGVkIGJ1aWxkIHZlbnYgKGtlZXBzIHlvdXIgc3lz"
    "dGVtIFB5dGhvbiBjbGVhbikgLS0tLS0tLS0tLS0tLS0tLS0tCiR2ZW52ID0gSm9pbi1QYXRoICRQ"
    "U1NjcmlwdFJvb3QgIi5idWlsZC12ZW52IgppZiAoLW5vdCAoVGVzdC1QYXRoICR2ZW52KSkgewog"
    "ICAgV3JpdGUtSG9zdCAiQ3JlYXRpbmcgYnVpbGQgdmVudiBpbiAkdmVudiAuLi4iIC1Gb3JlZ3Jv"
    "dW5kQ29sb3IgQ3lhbgogICAgJiAkcHlFeGUgQCgkcHlBcmdzICsgQCgiLW0iLCAidmVudiIsICR2"
    "ZW52KSkKfQokdmVudlB5ID0gSm9pbi1QYXRoICR2ZW52ICJTY3JpcHRzXHB5dGhvbi5leGUiCmlm"
    "ICgtbm90IChUZXN0LVBhdGggJHZlbnZQeSkpIHsKICAgICMgbm9uLVdpbmRvd3MgdmVudiBsYXlv"
    "dXQgKGxldHMgdGhpcyBzY3JpcHQgYWxzbyBidWlsZCBvbiBMaW51eC9tYWNPUykKICAgICR2ZW52"
    "UHkgPSBKb2luLVBhdGggJHZlbnYgImJpbi9weXRob24iCn0KCldyaXRlLUhvc3QgIkluc3RhbGxp"
    "bmcgYnVpbGQgZGVwZW5kZW5jaWVzIC4uLiIgLUZvcmVncm91bmRDb2xvciBDeWFuCiYgJHZlbnZQ"
    "eSAtbSBwaXAgaW5zdGFsbCAtLXVwZ3JhZGUgcGlwICo+ICRudWxsCiMgbXV0YWdlbiBpcyB0aGUg"
    "b25seSBoYXJkIGRlcDsgdGhlIHJlc3QgbGlnaHQgdXAgb3B0aW9uYWwgZmVhdHVyZXMKJiAkdmVu"
    "dlB5IC1tIHBpcCBpbnN0YWxsIG11dGFnZW4gcmFwaWRmdXp6IFBpbGxvdyBQeVlBTUwgY2VydGlm"
    "aSBweWluc3RhbGxlcgoKIyAtLS0gYnVpbGQgLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0t"
    "LS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0KJGljb25BcmcgPSBAKCkKaWYgKFRl"
    "c3QtUGF0aCAiaWNvbi5pY28iKSB7ICRpY29uQXJnID0gQCgiLS1pY29uIiwgImljb24uaWNvIikg"
    "fQoKJG1vZGUgPSBpZiAoJENvbnNvbGUpIHsgIi0tY29uc29sZSIgfSBlbHNlIHsgIi0td2luZG93"
    "ZWQiIH0KCldyaXRlLUhvc3QgIlJ1bm5pbmcgUHlJbnN0YWxsZXIgLi4uIiAtRm9yZWdyb3VuZENv"
    "bG9yIEN5YW4KJiAkdmVudlB5IC1tIFB5SW5zdGFsbGVyIGAKICAgIC0tb25lZmlsZSBgCiAgICAk"
    "bW9kZSBgCiAgICAtLW5hbWUgJE5hbWUgYAogICAgLS1jb2xsZWN0LXN1Ym1vZHVsZXMgbXV0YWdl"
    "biBgCiAgICAtLWNvbGxlY3QtZGF0YSBjZXJ0aWZpIGAKICAgIC0tbm9jb25maXJtIGAKICAgIEBp"
    "Y29uQXJnIGAKICAgICRTY3JpcHQKCiRvdXQgPSBKb2luLVBhdGggJFBTU2NyaXB0Um9vdCAiZGlz"
    "dFwkTmFtZS5leGUiCmlmICgtbm90IChUZXN0LVBhdGggJG91dCkpIHsgJG91dCA9IEpvaW4tUGF0"
    "aCAkUFNTY3JpcHRSb290ICJkaXN0LyROYW1lIiB9ICAjIG5vbi1XaW5kb3dzCgppZiAoVGVzdC1Q"
    "YXRoICRvdXQpIHsKICAgICRzaXplID0gInswOk4xfSBNQiIgLWYgKChHZXQtSXRlbSAkb3V0KS5M"
    "ZW5ndGggLyAxTUIpCiAgICBXcml0ZS1Ib3N0ICIiCiAgICBXcml0ZS1Ib3N0ICJCdWlsdDogJG91"
    "dCAgKCRzaXplKSIgLUZvcmVncm91bmRDb2xvciBHcmVlbgogICAgV3JpdGUtSG9zdCAiVGVzdCBp"
    "dDogICYgJyRvdXQnIC0tdmVyc2lvbiIgLUZvcmVncm91bmRDb2xvciBHcmVlbgogICAgV3JpdGUt"
    "SG9zdCAiIgogICAgV3JpdGUtSG9zdCAiQ29weSB0aGF0IHNpbmdsZSBmaWxlIGFueXdoZXJlIC0g"
    "bm8gUHl0aG9uIG5lZWRlZCB0byBydW4gaXQuIiAtRm9yZWdyb3VuZENvbG9yIEdyZWVuCn0gZWxz"
    "ZSB7CiAgICB0aHJvdyAiQnVpbGQgZmluaXNoZWQgYnV0IHRoZSBleHBlY3RlZCBvdXRwdXQgd2Fz"
    "IG5vdCBmb3VuZCB1bmRlciBkaXN0XC4iCn0K"
)


def _write_build_script(path: Path, is_windows: bool) -> bool:
    """Write build.sh / build.ps1 from the embedded copy. Returns success."""
    import base64
    data = base64.b64decode(_BUILD_PS1_B64 if is_windows else _BUILD_SH_B64)
    try:
        path.write_bytes(data)
        if not is_windows:
            try:
                path.chmod(path.stat().st_mode | 0o755)
            except OSError:
                pass
        return True
    except OSError as exc:
        log.warning("could not write %s: %s", path, exc)
        return False


def _build_with_pyinstaller(source: Path, workdir: Path, name: str) -> int:
    """Fallback build when no build.sh/build.ps1 is present: run PyInstaller
    directly with the current interpreter."""
    try:
        import PyInstaller  # noqa: F401
    except ImportError:
        exe = Path(sys.executable).name
        print("  PyInstaller is not installed in this Python. Either:")
        print(f"    {exe} -m pip install pyinstaller")
        print("  then try again, or run the bundled build.ps1 / build.sh")
        print("  (they create an isolated venv and install everything for you).")
        return 1
    cmd = [sys.executable, "-m", "PyInstaller", "--onefile", "--console",
           "--name", name, "--collect-submodules", "mutagen",
           "--collect-data", "certifi", "--noconfirm", str(source)]
    print(f"  $ {' '.join(cmd)}")
    return _subprocess.call(cmd, cwd=str(workdir))


def do_build(name: str = "audiobook-tagger") -> int:
    """Build a single self-contained executable of this tool."""
    if getattr(sys, "frozen", False):
        print("")
        print("  This is already a built, self-contained executable - nothing to build.")
        print(f"    {sys.executable}")
        return 0

    source = Path(__file__).resolve()
    here = app_dir()
    is_windows = os.name == "nt"
    script = here / ("build.ps1" if is_windows else "build.sh")

    print("")
    print("=" * 72)
    print(f"  {PROGRAM} {__version__} - build self-contained executable")
    print("=" * 72)
    print(f"  source : {source}")
    print(f"  output : {here / 'dist' / (name + ('.exe' if is_windows else ''))}")
    print("  Python is needed to BUILD; the result needs no Python to RUN.")
    print("  This can take a minute or two.")
    print("")

    try:
        # Tell the build script which file to bundle: this one, whatever it is
        # called (the scripts only guess a default name).
        if is_windows:
            cmd = ["powershell", "-ExecutionPolicy", "Bypass", "-File", str(script),
                   "-Script", str(source)]
        else:
            cmd = ["bash", str(script)]
        env = dict(os.environ, SCRIPT=str(source))
        if script.is_file():
            print(f"  using build script: {script.name}")
            rc = _subprocess.call(cmd, cwd=str(here), env=env)
        else:
            print(f"  {script.name} not found - creating it from the built-in copy ...")
            if _write_build_script(script, is_windows):
                print(f"  wrote {script}")
                rc = _subprocess.call(cmd, cwd=str(here), env=env)
            else:
                print("  could not create the build script - "
                      "building with PyInstaller directly instead.")
                rc = _build_with_pyinstaller(source, here, name)
    except FileNotFoundError as exc:
        tool = "PowerShell" if is_windows else "bash"
        print(f"  could not start the build ({exc}).")
        print(f"  make sure {tool} and Python are installed, or run the build "
              "script manually.")
        return 1

    out = here / "dist" / (name + (".exe" if is_windows else ""))
    print("")
    if rc == 0 and out.exists():
        size = out.stat().st_size / (1024 * 1024)
        print(f"  Built: {out}  ({size:.1f} MB)")
        print(f"  Test:  {out} --version")
        print("  Copy that one file to any same-OS/arch machine - no Python needed.")
    elif rc == 0:
        print("  Build reported success but the output file was not found under dist/.")
        rc = 1
    else:
        print(f"  Build failed (exit {rc}). See the output above.")
    print("")
    return rc


def do_inspect(target: Path, limit: int = 0, raw: bool = True) -> int:
    """Dump every tag frame of every audio file under a path. Writes nothing."""
    if target.is_file():
        files = [target]
    else:
        files = sorted((p for p in target.rglob("*")
                        if p.suffix.lower() in AUDIO_EXTS and p.is_file()),
                       key=natural_key)
    if limit:
        files = files[:limit]
    if not files:
        print(f"  no audio files under {target}")
        return 1

    print("")
    print("=" * 74)
    print(f"{PROGRAM} {__version__} - raw tag dump ({len(files)} file(s))")
    print("=" * 74)

    for f in files:
        print("")
        print(f"  {f}")
        try:
            audio = mutagen.File(f)
        except Exception as exc:  # noqa: BLE001
            print(f"    UNREADABLE: {exc}")
            continue
        if audio is None or audio.tags is None:
            print("    (no tags)")
            continue
        if raw:
            try:
                items = sorted(audio.tags.items(), key=lambda kv: str(kv[0]))
            except Exception:  # noqa: BLE001
                items = list(audio.tags.items())
            for key, value in items:
                text = str(value)
                if isinstance(value, (bytes, bytearray)) or "APIC" in str(key) or key == "covr":
                    text = f"<{len(bytes(value) if isinstance(value, (bytes, bytearray)) else b'')} bytes>"
                if len(text) > 200:
                    text = text[:197] + "..."
                print(f"    {str(key):<28} {text}")
            for frame in getattr(audio.tags, "getall", lambda _x: [])("APIC"):
                print(f"    {'APIC (cover)':<28} {len(frame.data)} bytes, {frame.mime}")
        print("    " + "-" * 66)
        parsed = read_tags(f)
        for field_name in FIELDS:
            val = getattr(parsed, field_name)
            if val:
                text = str(val)
                print(f"    parsed.{field_name:<20} {text[:120]}")
        if parsed.cover:
            print(f"    parsed.cover{'':<15} {len(parsed.cover)} bytes {parsed.cover_mime}")
    print("")
    return 0


def do_doctor(root: Path, cfg: Dict[str, Any], books: Sequence[Book], limit: int = 10) -> int:
    """Explain exactly what the tool sees. Writes nothing."""
    out = print
    out("")
    out("=" * 72)
    out(f"{PROGRAM} {__version__} - doctor")
    out("=" * 72)

    out("")
    out("CONFIG")
    out(f"  loaded from      : {CONFIG_SOURCE}")
    out(f"  working directory: {Path.cwd()}")
    out(f"  library          : {root}")
    out(f"  provider_order   : {', '.join(cfg['provider_order'])}")
    out(f"  match_threshold  : {cfg['match_threshold']}")
    out(f"  network          : {cfg['network']}")
    if "openaudible" not in cfg["provider_order"]:
        out("  !! 'openaudible' is NOT in provider_order - it will never be consulted")

    out("")
    out("OPTIONAL LIBRARIES")
    out(f"  rapidfuzz (matching) : {'yes' if HAVE_RAPIDFUZZ else 'NO - using difflib'}")
    out(f"  Pillow (cover resize): {'yes' if HAVE_PIL else 'NO - covers embedded as-is'}")
    out(f"  PyYAML (yaml config) : {'yes' if HAVE_YAML else 'NO - json config only'}")
    if HAVE_CERTIFI:
        out(f"  certifi (TLS roots)  : yes -> {certifi.where()}")
    else:
        out("  certifi (TLS roots)  : NO - using the system store; install it if you "
            "see CERTIFICATE_VERIFY_FAILED")
    if cfg["ca_bundle"]:
        out(f"  ca_bundle            : {cfg['ca_bundle']}")
    if not cfg["ssl_verify"]:
        out("  ssl_verify           : FALSE - certificates are not being checked")

    out("")
    out("OPENAUDIBLE")
    prov = OpenAudibleProvider(cfg)
    for candidate in prov._json_paths():
        out(f"  {'FOUND  ' if candidate.is_file() else 'missing'}  {candidate}")
    prov._load()
    if not prov._index:
        out("  -> no library loaded. Set 'openaudible_json' to the exact path of books.json.")
    else:
        for src, count in prov.sources:
            out(f"  -> merged {count} entries from {src}")
        out(f"  -> {len(prov._index)} unique book(s) after merge")
        cov = prov.coverage()
        total = len(prov._index)
        out("")
        out("  FIELD COVERAGE (what this library can actually supply)")
        absent = []
        for fname, count in cov.items():
            flag = "ok " if count == total else ("-- " if count == 0 else "?? ")
            out(f"    {flag} {fname:<18} {count}/{total}")
            if count == 0:
                absent.append(fname)
        if absent:
            out("")
            out("  !! This JSON has no " + ", ".join(absent) + ".")
            out("     Those tags CANNOT come from OpenAudible with this file.")
            out("     Fix: export the full library from OpenAudible")
            out("     (File > Export, or the Books table's export button) and add its")
            out("     path to 'openaudible_json' - multiple paths are merged.")
            out("     Or enable the network providers to fill the gaps instead.")
        covers = sum(1 for e in prov._index[:limit]
                     if prov._cover_for(e, str(e.get('asin') or '')) is not None)
        out("")
        out("  COVER ART")
        roots = prov._art_roots()
        if roots:
            for r in roots:
                out(f"    searching {r}")
        else:
            out("    no art directory found - set 'openaudible_art_dir'")
        out(f"    {prov.art_files} image file(s) indexed")
        out(f"    matched for {covers}/{min(limit, total)} sampled book(s)")

    out("")
    out("AUDIBLE CATALOG (no account or API key required)")
    region = str(cfg["audible_region"] or "us").lower()
    out(f"  region  : {region} -> {AUDIBLE_DOMAINS.get(region, AUDIBLE_DOMAINS['us'])}")
    if "audible" not in cfg["provider_order"]:
        out("  !! 'audible' is NOT in provider_order - it will never be consulted")
    elif not cfg["network"]:
        out("  network disabled (--no-network or config) - skipped")
    else:
        probe_title, probe_author = "Prelude to Foundation", None
        if books:
            ex = read_book_tags(books[0])
            hint = Meta(title=ex.album or ex.title, author=ex.albumartist or ex.author,
                        rel_path="/".join(books[0].rel_parts))
            probe_title = Provider.clean_hint_title(hint) or probe_title
            probe_author = hint.author
        out(f"  probing : title={probe_title!r} author={probe_author!r}")
        ok, message = AudibleProvider(cfg).probe(probe_title, probe_author)
        out(f"  {'OK' if ok else 'FAILED'}: {message}")
        if not ok:
            if "CERTIFICATE_VERIFY_FAILED" in message or "SSLError" in message:
                out("")
                out("  TLS trust problem, not an Audible problem. In order:")
                out("    1) py -m pip install certifi        (then re-run doctor)")
                out("    2) if you are behind a TLS-inspecting proxy/AV, export its root")
                out("       certificate to a .pem and set:  ca_bundle: \"C:/path/root.pem\"")
                out("    3) last resort, unverified:         ssl_verify: false")
            else:
                out("  Check outbound HTTPS/proxy. The catalog endpoint is")
                out("  unauthenticated; a 403 usually means rate limiting - retry later.")

    audible = None
    if "audible" in cfg["provider_order"] and cfg["network"]:
        audible = AudibleProvider(cfg)

    out("")
    out(f"LIBRARY ({len(books)} book folder(s), {sum(len(b.files) for b in books)} file(s))")
    if audible is not None:
        out(f"  (querying Audible for each of the {min(limit, len(books))} sampled books)")
    matched = 0
    for b in books[:limit]:
        existing = read_book_tags(b)
        rel = "/".join(b.rel_parts)
        hint = Meta(title=existing.album or existing.title,
                    author=existing.albumartist or existing.author,
                    asin=existing.asin, rel_path=rel)
        out("")
        out(f"  {rel or b.path.name}")
        out(f"    existing album : {existing.album or '-'}")
        out(f"    existing artist: {existing.author or '-'}")
        if audible is not None:
            try:
                am = audible.lookup(hint, want_cover=False)
            except Exception as exc:  # noqa: BLE001
                am = None
                out(f"    AUDIBLE error: {exc}")
            if am:
                out(f"    AUDIBLE  : {am.title} / {am.narrator} / {am.publisher} / "
                    f"{am.year} / {am.series} #{am.series_index} / {am.asin}")
            else:
                out("    AUDIBLE  : no confident match")
        if prov._index:
            entry, score, how = prov._find(hint)
            floor = cfg["match_threshold"]
            if how == "title":
                floor = max(floor, cfg["title_only_threshold"])
            if entry and score >= floor:
                matched += 1
                out(f"    OPENAUD  : via {how} ({score:.0f}) {entry.get('title')} / "
                    f"{entry.get('narrated_by')} / {entry.get('publisher')} / "
                    f"{entry.get('release_date')}")
            else:
                out(f"    NO MATCH (best {score:.0f} via {how}, floor {floor:.0f}"
                    f"{', candidate: ' + str(entry.get('title')) if entry else ''})")
                out(f"    path key tried: {prov._path_key(rel)!r}")
        else:
            out("    (OpenAudible not loaded - nothing to match against)")

    if prov._index:
        out("")
        out(f"  {matched}/{min(limit, len(books))} sampled book(s) would match OpenAudible")
    out("")
    return 0


# ==========================================================================
# CLI
# ==========================================================================

LOOKALIKES = {"\u2013": "en dash", "\u2014": "em dash", "\u2018": "curly quote",
              "\u2019": "curly apostrophe", "\u201c": "curly quote",
              "\u201d": "curly quote", "\u00a0": "non-breaking space"}


def diagnose_path(path: Path) -> List[str]:
    """Explain why a path is unusable instead of just saying it is."""
    notes: List[str] = []
    raw = str(path)
    if path.is_file():
        notes.append("that is a FILE, not a folder - point at its parent folder")
    for ch, name in LOOKALIKES.items():
        if ch in raw:
            notes.append(f"contains a {name} ({ch!r}) - if you typed it by hand, "
                         f"the real folder may use a plain character instead")
    if raw != raw.strip():
        notes.append("has leading or trailing whitespace")

    parent = path.parent
    if not parent.is_dir():
        notes.append(f"the parent folder does not exist either: {parent}")
        return notes

    try:
        entries = sorted(p.name for p in parent.iterdir() if p.is_dir())
    except OSError as exc:
        notes.append(f"cannot list {parent}: {exc}")
        return notes

    notes.append(f"the parent EXISTS and holds {len(entries)} folder(s)")
    target = path.name
    close = difflib.get_close_matches(target, entries, n=5, cutoff=0.4) if entries else []
    lowered = {e.lower(): e for e in entries}
    if target.lower() in lowered:
        notes.append(f"case differs - the real name is {lowered[target.lower()]!r}")
    if close:
        notes.append("did you mean one of these?")
        notes.extend(f"    {c}" for c in close)
    elif entries:
        notes.append("folders present:")
        notes.extend(f"    {e}" for e in entries[:10])
        if len(entries) > 10:
            notes.append(f"    ... and {len(entries) - 10} more")
    return notes


def resolve_library(args, cfg) -> Path:
    lib = args.library or cfg["library"]
    if not lib:
        raise SystemExit("no library path given (argument or config 'library')")
    path = Path(str(lib).strip().strip('"')).expanduser()
    if not path.is_dir():
        lines = [f"library path is not a directory: {path}"]
        lines += ["  " + n for n in diagnose_path(path)]
        raise SystemExit("\n".join(lines))
    return path


def cover_mode_from_args(args) -> str:
    if getattr(args, "remove_cover", False):
        return "remove"
    if getattr(args, "replace_cover", False):
        return "replace"
    if getattr(args, "keep_cover", False):
        return "keep"
    return "auto"


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog=PROGRAM,
        description="Organise, identify, tag, verify and report on an audiobook library.")
    p.add_argument("--version", action="version", version=f"{PROGRAM} {__version__}")
    p.add_argument("-c", "--config", help="path to YAML/JSON config file")
    p.add_argument("-v", "--verbose", action="store_true")
    p.add_argument("-q", "--quiet", action="store_true")
    p.add_argument("-j", "--workers", type=int, help="parallel workers (default: CPU count)")
    p.add_argument("--no-network", action="store_true", help="local providers only")
    p.add_argument("-o", "--option", action="append", metavar="KEY=VALUE",
                   help="override any config key, e.g. -o ask_below=95 "
                        "-o audible_region=uk (repeatable)")
    p.add_argument("-y", "--yes", action="store_true",
                   help="never prompt; accept the best match (use for scheduled tasks)")
    p.add_argument("--debug-data", action="store_true",
                   help="log every provider response and dump the raw JSON under logs/payloads/")
    p.add_argument("-p", "--providers", metavar="LIST",
                   help="override provider_order, e.g. --providers audible,existing,folder")

    sub = p.add_subparsers(dest="command", required=True)

    def common(sp, library=True):
        if library:
            sp.add_argument("library", nargs="?", help="library root (or set in config)")
        sp.add_argument("-n", "--dry-run", action="store_true", help="change nothing")
        return sp

    sp = common(sub.add_parser("tag", help="identify and write tags"))
    sp.add_argument("--plex", action="store_true", help="Plex-friendly field mapping")
    sp.add_argument("--force", action="store_true", help="overwrite existing values")
    sp.add_argument("--only-missing", action="store_true", help="skip fully tagged books")
    sp.add_argument("--renumber", action="store_true",
                    help="rewrite track numbers 1..N in file order, even without --force")
    sp.add_argument("--ask-asin", action="store_true",
                    help="prompt for an ASIN when a book matches below 'ask_below' "
                         "(default 100%%; forces single-threaded operation)")
    sp.add_argument("--no-preserve-mtime", action="store_true",
                    help="let tag writes update each file's modified time "
                         "(by default the original timestamps are restored)")
    sp.add_argument("--overwrite-fields", metavar="LIST",
                    help="overwrite only these fields even without --force, e.g. "
                         "--overwrite-fields title,comment,album  (see README for names)")
    sp.add_argument("--chapter-titles", action="store_true",
                    help="set each file's title from its filename instead of the "
                         "book title (off by default: it makes files disagree)")
    sp.add_argument("--manual", action="store_true",
                    help="prompt for every book regardless of match score "
                         "(implies --ask-asin)")
    sp.add_argument("--replace-cover", action="store_true")
    sp.add_argument("--keep-cover", action="store_true")
    sp.add_argument("--remove-cover", action="store_true")
    sp.add_argument("--write-cover-file", action="store_true", help="also save cover.jpg in the folder")
    sp.add_argument("--abs", action="store_true",
                    help="Audiobookshelf mode: also write metadata.opf, desc.txt, "
                         "reader.txt and cover.jpg sidecars next to each book")
    sp.add_argument("--no-backup", action="store_true")
    sp.add_argument("--report", default="html,csv,json", help="report formats, or 'none'")

    common(sub.add_parser("verify", help="check the library, change nothing")) \
        .add_argument("--report", default="html,csv", help="report formats, or 'none'")

    common(sub.add_parser("report", help="inventory report without lookups")) \
        .add_argument("--report", default="html,csv,json")

    sp = common(sub.add_parser("cover", help="fetch and embed covers only"))
    sp.add_argument("--replace-cover", action="store_true")
    sp.add_argument("--write-cover-file", action="store_true")
    sp.add_argument("--no-backup", action="store_true")

    sp = common(sub.add_parser("match", help="show what would be matched, no writes"))
    sp.add_argument("--report", default="html,csv")

    sp = common(sub.add_parser("normalize", help="rewrite existing tags consistently, no lookups"))
    sp.add_argument("--force", action="store_true")
    sp.add_argument("--no-backup", action="store_true")

    sub.add_parser("menu", help="interactive menu (also the default when run "
                                "with no arguments)")

    sub.add_parser("fields", help="list field names and the tags they write")

    sub.add_parser("build", help="bundle this tool into one self-contained "
                                 "executable (needs Python + PyInstaller to build)")

    sp = sub.add_parser("search", help="query Audible directly and show what each "
                                       "search strategy returns; writes nothing")
    sp.add_argument("title", help="title or phrase to search for")
    sp.add_argument("--author", help="optional author to narrow the search")
    sp.add_argument("--raw", action="store_true", help="dump the first raw result")

    sp = sub.add_parser("inspect", help="dump every raw tag frame in a file or "
                                        "folder; writes nothing")
    sp.add_argument("target", help="file or folder to dump")
    sp.add_argument("--limit", type=int, default=0, help="stop after N files")
    sp.add_argument("--parsed-only", action="store_true",
                    help="show only how the tool interprets the tags")

    sp = sub.add_parser("doctor",
                        help="diagnose config, providers and matching; writes nothing")
    sp.add_argument("library", nargs="?", help="library root (or set in config)")
    sp.add_argument("--limit", type=int, default=10, help="how many books to sample")
    sp.add_argument("--scan", nargs="*", metavar="PATH",
                    help="extra directories to search with --find-json")
    sp.add_argument("--find-json", action="store_true",
                    help="search the disk for OpenAudible library JSON files and "
                         "report which fields each one actually contains")

    sp = common(sub.add_parser("convert", help="turn .mp4 audiobooks into .m4b so Plex "
                                              "treats them as audio (rename, or ffmpeg)"))
    sp.add_argument("--no-backup", action="store_true",
                    help="delete each original .mp4 once its .m4b is verified (no undo)")
    sp.add_argument("--get-ffmpeg", action="store_true",
                    help="if ffmpeg is missing, download a static build without asking")
    sub.add_parser("get-ffmpeg", help="download a static ffmpeg (checked against its "
                                      "SHA-256) into the tool's own folder, for 'convert'")

    for name, text in (("organize", "move folders into Author/Series/Book layout"),
                       ("rename", "rename track files consistently")):
        sp = common(sub.add_parser(name, help=text))
        if name == "organize":
            sp.add_argument("--convert", action="store_true",
                            help="first convert .mp4 audiobooks to .m4b (see 'convert')")
        sp.add_argument("--on-conflict", choices=("ask", "clean", "abort"), default="ask",
                        help="when two items would land on the same destination: "
                             "ask (default; -y aborts), clean = do only the "
                             "non-conflicting ones, abort = change nothing")

    sp = sub.add_parser("serve", help="run the web UI (review queue, jobs, rollback, "
                                      "settings) - standard library only")
    sp.add_argument("--host", help="listen address (default 0.0.0.0, or ABT_HOST)")
    sp.add_argument("--port", type=int,
                    help=f"listen port (default {WEB_DEFAULT_PORT}, or ABT_PORT)")
    sp.add_argument("--no-auth", action="store_true",
                    help="no login at all, on any address (or ABT_WEB_AUTH=off); for a "
                         "trusted network or behind a proxy that does its own login")
    sp.add_argument("--library", action="append", metavar="PATH",
                    help="a library root to offer (repeatable; default ABT_LIBRARY_ROOTS, "
                         "then 'library' from the config, then /library)")

    sp = sub.add_parser("rollback", help="restore tags from a backup snapshot")
    sp.add_argument("snapshot", nargs="?",
                    help="snapshot directory, name, or file (default: most recent)")
    sp.add_argument("-l", "--list", action="store_true",
                    help="list available snapshots and exit")
    sp.add_argument("-n", "--dry-run", action="store_true")
    return p


# ==========================================================================
# interactive menu
# ==========================================================================

MENU: Dict[str, Any] = {
    "library": "",
    "config": None,
    # tag behaviour
    "plex": True, "force": False, "renumber": False, "only_missing": False,
    "overwrite_fields": "",
    "write_cover_file": False,
    "write_opf": False,          # Audiobookshelf: metadata.opf sidecar
    "write_desc_txt": False,     # Audiobookshelf: desc.txt (description)
    "write_reader_txt": False,   # Audiobookshelf: reader.txt (narrator)
    "no_backup": False, "cover_mode": "auto",
    # matching and prompting
    "ask_asin": True, "manual": False, "yes": False,
    "ask_below": 100, "match_threshold": 82, "title_only_threshold": 90,
    # providers
    "providers": ["audible", "openaudible", "existing", "folder"],
    # network and output
    "no_network": False, "debug_data": False, "workers": 0,
    "verbose": False, "quiet": False, "audible_region": "us",
    "genre": "Audiobook",
    "comment_source": "summary",   # summary | series | both | none
    "series_frames": "both",       # txxx | movement | both
    "strip_series_from_title": True,
    "preserve_mtime": True,        # keep each file's original timestamps
    "organize_template": "{author}/{series}/Book {index2} - {title}",
    "organize_template_no_series": "{author}/{title}",
    "rename_template": "{track2} - {title}",
    "rename_template_single": "{title}",
    # TITLE tag for multi-file books; Plex shows it as the chapter name.
    # Empty = every file carries the book title. e.g. "Chapter {track}"
    "chapter_title_template": "",
    # Visible ALBUM tag. Default is the book title alone, with the series kept
    # in the sort tag. Use "{series} {index2} - {title}" to show it instead.
    "album_template": "{title}", "cover_size": 1000, "audible_genre": False,
    "report": "html,csv,json",
    # session
    "dry_run_done": set(),
}

ALL_PROVIDERS = ["audible", "openaudible", "existing", "openlibrary",
                 "google", "musicbrainz", "folder"]
COVER_MODES = ["auto", "replace", "keep", "remove"]
REPORT_FORMATS = ["html", "csv", "json"]


def _ask(prompt: str, default: str = "") -> str:
    try:
        return input(prompt).strip() or default
    except (EOFError, KeyboardInterrupt):
        return ""


def _ask_choice(prompt: str) -> Optional[str]:
    """Menu prompt. Returns None only on EOF/Ctrl-C - a bare Enter returns ''
    so it can redraw the menu instead of exiting."""
    try:
        return input(prompt).strip()
    except (EOFError, KeyboardInterrupt):
        return None


def _onoff(value: bool) -> str:
    return "ON " if value else "off"


def _toggle(key: str) -> None:
    MENU[key] = not MENU[key]
    MENU["dirty"] = True


def _global_args() -> List[str]:
    """Everything that goes before the subcommand."""
    out: List[str] = []
    if MENU["config"]:
        out += ["-c", str(MENU["config"])]
    if MENU["providers"]:
        out += ["-p", ",".join(MENU["providers"])]
    if MENU["workers"]:
        out += ["-j", str(MENU["workers"])]
    if MENU["verbose"]:
        out.append("-v")
    if MENU["quiet"]:
        out.append("-q")
    if MENU["yes"]:
        out.append("-y")
    if MENU["no_network"]:
        out.append("--no-network")
    if MENU["debug_data"]:
        out.append("--debug-data")
    for key in ("ask_below", "match_threshold", "title_only_threshold",
                "audible_region", "genre", "cover_size", "comment_source",
                "series_frames"):
        out += ["-o", f"{key}={MENU[key]}"]
    if MENU["chapter_title_template"]:
        out += ["-o", f"chapter_title_template={MENU['chapter_title_template']}"]
    if MENU["album_template"] and MENU["album_template"] != "{title}":
        out += ["-o", f"album_template={MENU['album_template']}"]
    out += ["-o", f"audible_genre={'true' if MENU['audible_genre'] else 'false'}"]
    return out


def _tag_args(dry_run: bool = False, manual: bool = False) -> List[str]:
    out: List[str] = []
    if dry_run:
        out.append("--dry-run")
    if MENU["plex"]:
        out.append("--plex")
    if MENU["force"]:
        out.append("--force")
    if MENU["renumber"]:
        out.append("--renumber")
    if MENU["only_missing"]:
        out.append("--only-missing")
    if MENU["overwrite_fields"]:
        out += ["--overwrite-fields", MENU["overwrite_fields"]]
    if not MENU["preserve_mtime"]:
        out.append("--no-preserve-mtime")
    if MENU["write_opf"] or MENU["write_desc_txt"] or MENU["write_reader_txt"]:
        out.append("--abs")
    if MENU["write_cover_file"]:
        out.append("--write-cover-file")
    if MENU["no_backup"]:
        out.append("--no-backup")
    if MENU["cover_mode"] == "replace":
        out.append("--replace-cover")
    elif MENU["cover_mode"] == "keep":
        out.append("--keep-cover")
    elif MENU["cover_mode"] == "remove":
        out.append("--remove-cover")
    if manual:
        out.append("--manual")
    elif MENU["ask_asin"]:
        out.append("--ask-asin")
    out += ["--report", MENU["report"] or "none"]
    return out


def _state_key() -> str:
    return MENU["library"] + "|" + " ".join(_tag_args() + _global_args())


def _quote(arg: str) -> str:
    """Quote for display so the echoed line can be pasted into a shell."""
    text = str(arg)
    if not text:
        return '""'
    if re.search(r"[\s\"&()\[\]{}^=;!'+,`~|<>]", text):
        return '"' + text.replace('"', '\\"') + '"'
    return text


def _run(argv: List[str], remember_dry_run: bool = False) -> None:
    print("")
    print("  $ " + PROGRAM + " " + " ".join(_quote(a) for a in argv))
    print("")
    try:
        main(argv)
    except SystemExit as exc:
        if exc.code:
            print(f"  (exited: {exc.code})")
    except Exception as exc:  # noqa: BLE001
        print(f"  ERROR: {exc}")
    if remember_dry_run:
        MENU["dry_run_done"].add(_state_key())
    _ask("\n  Press Enter to return to the menu. ")


# -------------------------------------------------------------------- menus

def menu_tag_options() -> None:
    while True:
        print("")
        print("  TAG OPTIONS")
        print(f"   1. [{_onoff(MENU['plex'])}] Plex field mapping (--plex)")
        print(f"   2. [{_onoff(MENU['force'])}] Overwrite populated tags (--force)")
        print(f"   3. [{_onoff(MENU['renumber'])}] Rewrite track numbers 1..N (--renumber)")
        print(f"   4. [{_onoff(MENU['only_missing'])}] Skip fully tagged books (--only-missing)")
        print(f"   5. [{_onoff(MENU['write_cover_file'])}] Also save cover.jpg in each folder")
        print(f"   A. [{_onoff(MENU['write_opf'])}] Audiobookshelf sidecars (metadata.opf, desc/reader.txt)")
        print(f"   6. [{_onoff(MENU['no_backup'])}] Disable rollback snapshots (--no-backup)")
        print(f"   7. cover art mode: {MENU['cover_mode']}  (auto/replace/keep/remove)")
        print(f"   8. genre written: {MENU['genre']}")
        print(f"   9. cover size: {MENU['cover_size']} px")
        print(f"  10. [{_onoff(MENU['audible_genre'])}] Use Audible's genre instead of the flat one")
        print(f"  11. overwrite only these fields: {MENU['overwrite_fields'] or '(none)'}")
        print(f"  12. comment contains: {MENU['comment_source']}"
              "  (summary/series/both/none)")
        print(f"  13. [{_onoff(MENU['preserve_mtime'])}] Keep original file dates")
        print(f"  14. series written to: {MENU['series_frames']}"
              "  (movement/txxx/both)")
        print(f"  15. chapter title (multi-file books): "
              f"{MENU['chapter_title_template'] or '(book title on every file)'}")
        print(f"  16. album tag: {MENU['album_template']}"
              "   (sort tag always carries the series)")
        print("   0. Back")
        choice = _ask_choice("  > ")
        if choice is None or choice in ("0", ""):
            return
        if choice == "1":
            _toggle("plex")
        elif choice == "2":
            _toggle("force")
        elif choice == "3":
            _toggle("renumber")
        elif choice == "4":
            _toggle("only_missing")
        elif choice == "5":
            _toggle("write_cover_file")
        elif choice in ("a", "A"):
            new = not MENU["write_opf"]
            MENU["write_opf"] = new
            MENU["write_desc_txt"] = new
            MENU["write_reader_txt"] = new
            if new:
                MENU["write_cover_file"] = True
            MENU["dirty"] = True
        elif choice == "6":
            _toggle("no_backup")
        elif choice == "7":
            i = COVER_MODES.index(MENU["cover_mode"])
            MENU["cover_mode"] = COVER_MODES[(i + 1) % len(COVER_MODES)]
        elif choice == "8":
            MENU["genre"] = _ask("  Genre: ", MENU["genre"])
        elif choice == "9":
            val = _ask("  Cover size in px: ", str(MENU["cover_size"]))
            if val.isdigit():
                MENU["cover_size"] = int(val)
        elif choice == "10":
            _toggle("audible_genre")
        elif choice == "11":
            print("  Field names (see the 'fields' command for the full mapping):")
            print(f"    {', '.join(FIELDS)}")
            print("  Note: 'author' = Artist, 'albumartist' = Album Artist - separate tags.")
            raw = _ask("  Comma separated (blank for none): ", "").strip()
            fields = [x.strip() for x in raw.split(",") if x.strip()]
            unknown = [f for f in fields if f not in FIELDS]
            if unknown:
                print(f"  Not field names, ignored: {', '.join(unknown)}")
            MENU["overwrite_fields"] = ",".join(f for f in fields if f in FIELDS)
            if MENU["overwrite_fields"] and MENU["force"]:
                print("  NOTE: --force is ON, which overwrites everything and makes")
                print("        this list irrelevant. Turn it off with option 2.")
            MENU["dirty"] = True
        elif choice == "12":
            val = _ask("  summary / series / both / none: ", MENU["comment_source"])
            if val in ("summary", "series", "both", "none"):
                MENU["comment_source"] = val
                MENU["dirty"] = True
        elif choice == "13":
            _toggle("preserve_mtime")
        elif choice == "14":
            val = _ask("  movement / txxx / both: ", MENU["series_frames"])
            if val in ("movement", "txxx", "both"):
                MENU["series_frames"] = val
                MENU["dirty"] = True
        elif choice == "15":
            print("  Plex shows the TITLE tag as the chapter name.")
            print("  Fields: {track} {track2} {total} {title} {series} {index} {author}")
            print('  Examples: "Chapter {track}"   "{title} - Part {track2}"'
                  '   "{title} ({track}/{total})"')
            print("  Blank means every file carries the book title.")
            MENU["chapter_title_template"] = _ask("  Template: ", "").strip()
            MENU["dirty"] = True
        elif choice == "16":
            print("  Fields: {title} {series} {index} {index2} {author} {year}")
            print('  "{title}" keeps series grouping in the sort tag (recommended)')
            print('  "{series} {index2} - {title}" shows it in the album itself')
            MENU["album_template"] = _ask("  Template: ", MENU["album_template"]).strip() \
                or "{title}"
            MENU["dirty"] = True


def menu_matching() -> None:
    while True:
        print("")
        print("  MATCHING AND PROMPTS")
        print(f"   1. [{_onoff(MENU['ask_asin'])}] Prompt for an ASIN below the threshold (--ask-asin)")
        print(f"   2. [{_onoff(MENU['manual'])}] Prompt on EVERY book (--manual)")
        print(f"   3. [{_onoff(MENU['yes'])}] Never prompt (-y, for scheduled runs)")
        print(f"   4. ask_below            : {MENU['ask_below']}  (prompt under this score)")
        print(f"   5. match_threshold      : {MENU['match_threshold']}  (minimum to accept a match)")
        print(f"   6. title_only_threshold : {MENU['title_only_threshold']}  (stricter, title-only matches)")
        print("   0. Back")
        choice = _ask_choice("  > ")
        if choice is None or choice in ("0", ""):
            return
        if choice == "1":
            _toggle("ask_asin")
        elif choice == "2":
            _toggle("manual")
        elif choice == "3":
            _toggle("yes")
        elif choice in ("4", "5", "6"):
            key = {"4": "ask_below", "5": "match_threshold",
                   "6": "title_only_threshold"}[choice]
            val = _ask(f"  {key} (0-100): ", str(MENU[key]))
            try:
                MENU[key] = max(0, min(100, int(float(val))))
            except ValueError:
                print("  Not a number.")


def menu_providers() -> None:
    while True:
        print("")
        print("  PROVIDERS  (order is precedence: first to supply a field wins)")
        for i, name in enumerate(MENU["providers"], start=1):
            print(f"   {i}. {name}")
        unused = [x for x in ALL_PROVIDERS if x not in MENU["providers"]]
        if unused:
            print(f"      not in use: {', '.join(unused)}")
        print("")
        print("   a NAME   add a provider        r NAME   remove one")
        print("   u N      move entry N up       d N      move entry N down")
        print("   p        presets               0        Back")
        raw = _ask_choice("  > ")
        if raw is None or raw in ("0", ""):
            return
        parts = raw.split()
        verb = parts[0].lower()
        arg = parts[1] if len(parts) > 1 else ""
        if verb == "a" and arg in ALL_PROVIDERS and arg not in MENU["providers"]:
            MENU["providers"].append(arg)
        elif verb == "r" and arg in MENU["providers"]:
            MENU["providers"].remove(arg)
        elif verb in ("u", "d") and arg.isdigit():
            i = int(arg) - 1
            j = i - 1 if verb == "u" else i + 1
            if 0 <= i < len(MENU["providers"]) and 0 <= j < len(MENU["providers"]):
                MENU["providers"][i], MENU["providers"][j] = (
                    MENU["providers"][j], MENU["providers"][i])
        elif verb == "p":
            print("   1. Audible only          [audible, existing, folder]")
            print("   2. Audible + OpenAudible [audible, openaudible, existing, folder]")
            print("   3. Offline only          [openaudible, existing, folder]")
            print("   4. Everything            all providers")
            pick = _ask("  > ")
            presets = {
                "1": ["audible", "existing", "folder"],
                "2": ["audible", "openaudible", "existing", "folder"],
                "3": ["openaudible", "existing", "folder"],
                "4": list(ALL_PROVIDERS),
            }
            if pick in presets:
                MENU["providers"] = presets[pick]
        else:
            print("  Unrecognised.")


def menu_output() -> None:
    while True:
        active = MENU["report"].split(",") if MENU["report"] != "none" else []
        print("")
        print("  NETWORK AND OUTPUT")
        print(f"   1. [{_onoff(not MENU['no_network'])}] Network lookups enabled")
        print(f"   2. [{_onoff(MENU['debug_data'])}] Debug: log and dump every provider response")
        print(f"   3. [{_onoff(MENU['verbose'])}] Verbose console output (-v)")
        print(f"   4. [{_onoff(MENU['quiet'])}] Quiet console output (-q)")
        print(f"   5. workers            : {MENU['workers'] or 'auto'}")
        print(f"   6. Audible region     : {MENU['audible_region']}")
        print(f"   7. report formats     : {MENU['report']}")
        for i, fmt in enumerate(REPORT_FORMATS, start=8):
            print(f"   {i}. [{_onoff(fmt in active)}] {fmt} report")
        print("   0. Back")
        choice = _ask_choice("  > ")
        if choice is None or choice in ("0", ""):
            return
        if choice == "1":
            _toggle("no_network")
        elif choice == "2":
            _toggle("debug_data")
        elif choice == "3":
            _toggle("verbose")
        elif choice == "4":
            _toggle("quiet")
        elif choice == "5":
            val = _ask("  Workers (0 = auto): ", str(MENU["workers"]))
            if val.isdigit():
                MENU["workers"] = int(val)
        elif choice == "6":
            val = _ask(f"  Region {sorted(AUDIBLE_DOMAINS)}: ", MENU["audible_region"])
            if val in AUDIBLE_DOMAINS:
                MENU["audible_region"] = val
            else:
                print("  Unknown region.")
        elif choice == "7":
            MENU["report"] = _ask("  Formats (comma separated, or none): ", MENU["report"])
        elif choice in ("8", "9", "10"):
            fmt = REPORT_FORMATS[int(choice) - 8]
            active = [f for f in active if f in REPORT_FORMATS]
            if fmt in active:
                active.remove(fmt)
            else:
                active.append(fmt)
            MENU["report"] = ",".join(f for f in REPORT_FORMATS if f in active) or "none"


def menu_config() -> None:
    while True:
        print("")
        print("  CONFIG")
        print(f"   loaded from : {CONFIG_SOURCE}")
        print(f"   override    : {MENU['config'] or '(none)'}")
        print(f"   default path: {default_config_path()}")
        print("")
        print("   1. Save current settings to the config file")
        print("   2. Use a specific config file")
        print("   3. Clear the override (use auto-discovery)")
        print("   4. Write a fresh default config file")
        print("   5. Show current settings")
        print("   0. Back")
        choice = _ask_choice("  > ")
        if choice is None or choice in ("0", ""):
            return
        if choice == "1":
            _save_menu(explicit=True)
        elif choice == "2":
            entered = _ask("  Path to config: ").strip('"')
            if entered and Path(entered).is_file():
                MENU["config"] = entered
                _load_menu_defaults(load_config(entered))
            elif entered:
                print("  Not found.")
        elif choice == "3":
            MENU["config"] = None
        elif choice == "4":
            path = default_config_path()
            if path.exists():
                if _ask(f"  {path} exists. Overwrite? (y/N) ").lower() != "y":
                    continue
                path.unlink()
            created = write_default_config(MENU["library"])
            print(f"  Wrote {created}" if created else "  Could not write config.")
        elif choice == "5":
            print("")
            print(f"  library: \"{MENU['library']}\"")
            print(f"  provider_order: [{', '.join(MENU['providers'])}]")
            for key in ("genre", "cover_size", "audible_region", "audible_genre",
                        "ask_below", "match_threshold", "title_only_threshold"):
                print(f"  {key}: {MENU[key]}")
            print(f"  network: {not MENU['no_network']}")
            print(f"  debug_data: {MENU['debug_data']}")
            _ask("\n  Press Enter. ")


def _menu_to_config() -> Dict[str, Any]:
    """Everything the menu manages, as config keys."""
    cfg = dict(DEFAULT_CONFIG)
    if MENU["config"] and Path(str(MENU["config"])).is_file():
        cfg.update(load_config(str(MENU["config"])))
    elif CONFIG_SOURCE and not CONFIG_SOURCE.startswith("built-in"):
        cfg.update(load_config(CONFIG_SOURCE))
    cfg.update({
        "library": MENU["library"],
        "provider_order": list(MENU["providers"]),
        "plex": MENU["plex"],
        "overwrite": MENU["force"],
        "renumber": MENU["renumber"],
        "only_missing": MENU["only_missing"],
        "write_cover_file": MENU["write_cover_file"],
        "write_opf": MENU["write_opf"],
        "write_desc_txt": MENU["write_desc_txt"],
        "write_reader_txt": MENU["write_reader_txt"],
        "no_backup": MENU["no_backup"],
        "ask_asin": MENU["ask_asin"],
        "manual": MENU["manual"],
        "cover_mode": MENU["cover_mode"],
        "overwrite_fields": MENU["overwrite_fields"],
        "report_formats": MENU["report"],
        "genre": MENU["genre"],
        "comment_source": MENU["comment_source"],
        "series_frames": MENU["series_frames"],
        "chapter_title_template": MENU["chapter_title_template"],
        "album_template": MENU["album_template"],
        "preserve_mtime": MENU["preserve_mtime"],
        "cover_size": MENU["cover_size"],
        "audible_genre": MENU["audible_genre"],
        "audible_region": MENU["audible_region"],
        "ask_below": MENU["ask_below"],
        "match_threshold": MENU["match_threshold"],
        "title_only_threshold": MENU["title_only_threshold"],
        "network": not MENU["no_network"],
        "debug_data": MENU["debug_data"],
    })
    if MENU["workers"]:
        cfg["workers"] = MENU["workers"]
    return cfg


def _save_menu(explicit: bool = False) -> None:
    target = Path(str(MENU["config"])) if MENU["config"] else None
    if target is None and not CONFIG_SOURCE.startswith("built-in"):
        target = Path(CONFIG_SOURCE)
    saved = save_config(_menu_to_config(), target)
    if saved:
        MENU["dirty"] = False
        print(f"  Settings saved to {saved}")
    elif explicit:
        print("  Could not save.")


def _load_menu_defaults(cfg: Dict[str, Any]) -> None:
    MENU["library"] = str(cfg.get("library") or MENU["library"])
    if cfg.get("provider_order"):
        MENU["providers"] = list(cfg["provider_order"])
    for key in ("ask_below", "match_threshold", "title_only_threshold",
                "audible_region", "genre", "cover_size", "audible_genre",
                "debug_data"):
        if key in cfg:
            MENU[key] = cfg[key]
    MENU["no_network"] = not cfg.get("network", True)
    MENU["force"] = bool(cfg.get("overwrite", False))
    for key, cfg_key in (("plex", "plex"), ("renumber", "renumber"),
                         ("only_missing", "only_missing"),
                         ("write_cover_file", "write_cover_file"),
                         ("write_opf", "write_opf"),
                         ("write_desc_txt", "write_desc_txt"),
                         ("write_reader_txt", "write_reader_txt"),
                         ("no_backup", "no_backup"), ("ask_asin", "ask_asin"),
                         ("manual", "manual"), ("cover_mode", "cover_mode"),
                         ("overwrite_fields", "overwrite_fields"),
                         ("comment_source", "comment_source"),
                         ("preserve_mtime", "preserve_mtime"),
                         ("series_frames", "series_frames"),
                         ("chapter_title_template", "chapter_title_template"),
                         ("album_template", "album_template")):
        if cfg_key in cfg:
            MENU[key] = cfg[cfg_key]
    if cfg.get("report_formats"):
        MENU["report"] = cfg["report_formats"]
    if cfg.get("workers"):
        MENU["workers"] = int(cfg["workers"])
    MENU["dirty"] = False


def run_menu() -> int:
    _load_menu_defaults(load_config(None))

    while True:
        lib = MENU["library"]
        ready = bool(lib)
        dry_done = _state_key() in MENU["dry_run_done"]
        print("")
        print("=" * 74)
        print(f"  {PROGRAM} {__version__}")
        print("=" * 74)
        print(f"  library   : {lib or '(not set - press L)'}")
        print(f"  providers : {', '.join(MENU['providers'])}")
        print(f"  tag flags : {' '.join(_tag_args()) or '(none)'}")
        print(f"  dry run   : {'done for these settings' if dry_done else 'NOT yet run'}")
        print(f"  settings  : {'UNSAVED changes' if MENU['dirty'] else 'saved'}"
              f"  ({MENU['config'] or CONFIG_SOURCE})")
        print("")
        print("  ACTIONS")
        print("   1. Doctor        - config, providers, TLS, per-book matching (no writes)")
        print("   2. Tag DRY RUN   - show exactly what would change")
        print("   3. Tag WRITE     - apply tags")
        print("   4. Tag MANUAL    - prompt on every book, then write")
        print("   5. Verify        - report gaps in current tags")
        print("   6. Report        - inventory, no lookups")
        print("   7. Match         - show matches only, never writes")
        print("   8. Cover         - fetch and embed covers only")
        print("   9. Normalize     - rewrite existing tags consistently, no lookups")
        print("  10. Organize      - move folders into Author/Series/Book NN - Title")
        print("  11. Rename        - rename track files consistently")
        print("  12. Rollback      - restore tags from a snapshot")
        print("  13. Find library JSON files on disk")
        print("  14. Inspect  - dump raw tag frames for a file or folder")
        print("  15. Search   - query Audible directly and see what comes back")
        print("  16. Convert  - .mp4 to .m4b (Plex treats .mp4 as video)")
        print("")
        print("  SETTINGS")
        print("   L. Library path        T. Tag options        M. Matching and prompts")
        print("   P. Providers           N. Network and output C. Config file")
        print("   B. Build .exe/binary   Q. Quit")
        print("")
        raw = _ask_choice("  > ")
        if raw is None:                      # EOF or Ctrl-C
            return 0
        choice = raw.lower()
        if choice == "":                     # bare Enter: just redraw
            continue
        if choice in ("q", "quit", "exit"):
            if MENU["dirty"]:
                if _ask("  Save settings to the config file? (Y/n) ", "y").lower() != "n":
                    _save_menu()
            return 0
        if choice == "l":
            entered = _ask("  Library path: ").strip().strip('"')
            if entered:
                candidate = Path(entered).expanduser()
                if candidate.is_dir():
                    MENU["library"] = str(candidate)
                    MENU["dirty"] = True
                else:
                    print(f"  Not a usable folder: {candidate}")
                    for note in diagnose_path(candidate):
                        print(f"    {note}")
                    if _ask("  Use it anyway? (y/N) ", "n").lower() == "y":
                        MENU["library"] = entered
                        MENU["dirty"] = True
            continue
        if choice == "t":
            menu_tag_options(); continue
        if choice == "m":
            menu_matching(); continue
        if choice == "p":
            menu_providers(); continue
        if choice == "n":
            menu_output(); continue
        if choice == "c":
            menu_config(); continue

        if choice in ("1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "16") and not ready:
            print("  Set a library path first (L).")
            continue

        g = _global_args()
        if choice == "1":
            _run(g + ["doctor", lib])
        elif choice == "2":
            _run(g + ["tag", lib] + _tag_args(dry_run=True), remember_dry_run=True)
        elif choice == "3":
            if not dry_done:
                print("")
                print("  No dry run has been done with these exact settings.")
                print("  Run option 2 first, or type WRITE to proceed anyway.")
                if _ask("  > ") != "WRITE":
                    continue
            _run(g + ["tag", lib] + _tag_args())
        elif choice == "4":
            _run(g + ["tag", lib] + _tag_args(manual=True))
        elif choice == "5":
            _run(g + ["verify", lib, "--report", MENU["report"] or "none"])
        elif choice == "6":
            _run(g + ["report", lib, "--report", MENU["report"] or "none"])
        elif choice == "7":
            _run(g + ["match", lib, "--report", MENU["report"] or "none"])
        elif choice == "8":
            cover = ["--replace-cover"] if MENU["cover_mode"] == "replace" else []
            if MENU["write_cover_file"]:
                cover.append("--write-cover-file")
            if MENU["no_backup"]:
                cover.append("--no-backup")
            _run(g + ["cover", lib] + cover)
        elif choice == "9":
            norm = ["--force"] if MENU["force"] else []
            if MENU["no_backup"]:
                norm.append("--no-backup")
            _run(g + ["normalize", lib] + norm)
        elif choice == "10":
            preview = _ask("  Dry run first? (Y/n) ", "y").lower() != "n"
            _run(g + ["organize", lib] + (["--dry-run"] if preview else []))
        elif choice == "11":
            preview = _ask("  Dry run first? (Y/n) ", "y").lower() != "n"
            _run(g + ["rename", lib] + (["--dry-run"] if preview else []))
        elif choice == "12":
            snap = _ask("  Snapshot path (Enter for the most recent): ").strip('"')
            preview = _ask("  Preview only? (y/N) ", "n").lower() == "y"
            args = g + ["rollback"] + ([snap] if snap else []) + (["-n"] if preview else [])
            _run(args)
        elif choice == "16":
            preview = _ask("  Dry run first? (Y/n) ", "y").lower() != "n"
            _run(g + ["convert", lib] + (["--dry-run"] if preview else [])
                 + (["--no-backup"] if MENU["no_backup"] else []))
        elif choice == "15":
            term = _ask("  Title or phrase: ").strip('"')
            if term:
                who = _ask("  Author (Enter to skip): ").strip('"')
                args = g + ["search", term] + (["--author", who] if who else [])
                _run(args)
        elif choice == "14":
            target = _ask("  File or folder (Enter for the library): ").strip('"') or lib
            if target:
                lim = _ask("  Limit to how many files? (Enter for all): ")
                args = g + ["inspect", target]
                if lim.isdigit():
                    args += ["--limit", lim]
                _run(args)
        elif choice == "13":
            extra = _ask("  Extra paths to search (comma separated, Enter to skip): ")
            args = g + ["doctor", "--find-json"]
            if lib:
                args.append(lib)
            if extra:
                args += ["--scan"] + [x.strip() for x in extra.split(",") if x.strip()]
            _run(args)
        elif choice == "b":
            do_build()
            _ask("  Press Enter to return to the menu. ")
        else:
            print("  Unrecognised choice.")


# ==========================================================================
# web UI - 'serve'
# ==========================================================================
#
# A small single-user web front end over the same engine the CLI uses. Standard
# library only (http.server); the page, its CSS and its JavaScript are embedded
# below. One job runs at a time, in-process, by calling main() with an argv, so
# a web run and a CLI run with the same flags do exactly the same thing.
#
#   * Books the CLI would prompt for are DEFERRED (Options.chooser) into a
#     review queue persisted under ABT_CONFIG_DIR/web, which survives restarts.
#   * Write buttons stay locked until a preview (dry run) ran with the same
#     library, options and config (the "dry-run guard").
#   * Cancel sets CANCEL, which run_parallel treats like Ctrl-C: the snapshot
#     is flushed and the run can be rolled back.

WEB_DEFAULT_PORT = 8585
WEB_SESSION_HOURS = 12
WEB_JOB_HISTORY = 30
WEB_LOG_LINES = 5000
WEB_BROWSE_TAGGED = 300        # files per folder whose tags the browser reads
WEB_INSPECT_FILES = 50         # files per 'inspect' from the browser

# Tag options the page may send, mapped to the CLI flag each one adds. Nothing
# else from the browser ever reaches an argv.
WEB_TAG_FLAGS = {
    "plex": "--plex", "force": "--force", "only_missing": "--only-missing",
    "renumber": "--renumber", "abs": "--abs", "manual": "--manual",
    "chapter_titles": "--chapter-titles", "write_cover_file": "--write-cover-file",
    "no_backup": "--no-backup",
}
WEB_COVER_FLAGS = {"auto": None, "replace": "--replace-cover", "keep": "--keep-cover",
                   "remove": "--remove-cover"}
WEB_GUARDED = ("tag", "organize", "rename", "convert", "rollback")


def _web_now() -> str:
    return dt.datetime.now().isoformat(timespec="seconds")


def _atomic_write_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(json.dumps(data, indent=1, default=str), encoding="utf-8")
    os.replace(tmp, path)


def _read_json(path: Path, default: Any) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return default


def _product_card(prod: Dict[str, Any], audible: "AudibleProvider",
                  score: Optional[float] = None) -> Dict[str, Any]:
    series = prod.get("series") or [{}]
    first = series[0] if series and isinstance(series[0], dict) else {}
    return {
        "asin": str(prod.get("asin") or ""), "title": prod.get("title") or "",
        "subtitle": prod.get("subtitle") or "",
        "author": audible.names(prod, "authors") or "",
        "narrator": audible.names(prod, "narrators") or "",
        "release": prod.get("release_date") or "",
        "series": first.get("title") or "", "sequence": first.get("sequence") or "",
        "minutes": prod.get("runtime_length_min") or "",
        "score": None if score is None else round(float(score), 1),
    }


class _JobLogHandler(logging.Handler):
    """Copies every log record of the running job into that job's log."""

    def __init__(self, app: "WebApp"):
        super().__init__(logging.INFO)
        self.app = app
        self.setFormatter(logging.Formatter("%(levelname)-7s %(message)s"))

    def emit(self, record: logging.LogRecord) -> None:
        job = self.app.job
        if job is not None and job.status == "running":
            try:
                job.add(self.format(record))
            except Exception:  # noqa: BLE001
                pass


class _StdoutRouter:
    """sys.stdout replacement: lines printed by the job thread go to its log,
    everything else to the real stdout."""

    def __init__(self, app: "WebApp", real):
        self.app = app
        self.real = real
        self.buf = ""
        self.captures: Dict[int, List[str]] = {}   # thread id -> captured text

    def write(self, text: str) -> int:
        cap = self.captures.get(threading.get_ident())
        if cap is not None:
            cap.append(text)
            return len(text)
        job = self.app.job
        if job is None or threading.current_thread() is not job.thread:
            return self.real.write(text)
        self.buf += text
        while "\n" in self.buf:
            line, self.buf = self.buf.split("\n", 1)
            job.add(line)
        return len(text)

    def flush(self) -> None:
        try:
            self.real.flush()
        except Exception:  # noqa: BLE001
            pass

    def __getattr__(self, name):
        return getattr(self.real, name)


class WebJob:
    def __init__(self, app: "WebApp", kind: str, library: str, dry_run: bool,
                 label: str, steps: List[Dict[str, Any]]):
        self.app = app
        self.id = dt.datetime.now().strftime("%Y%m%d-%H%M%S-") + os.urandom(2).hex()
        self.kind = kind
        self.library = library
        self.dry_run = dry_run
        self.label = label
        self.steps = steps
        self.status = "running"
        self.rc: Optional[int] = None
        self.started = _web_now()
        self.ended = ""
        self.lines: List[str] = []
        self.dropped = 0
        self.review: List[Dict[str, Any]] = []
        self.result: Dict[str, Any] = {}
        self.rows: List[Dict[str, Any]] = []      # rows of every step
        self.conflicts = False
        self.thread: Optional[threading.Thread] = None
        self._log_path = app.web_dir / "jobs" / f"{self.id}.log"
        self._log_path.parent.mkdir(parents=True, exist_ok=True)

    def add(self, line: str) -> None:
        if "would receive more than one item" in line or "have a conflict" in line:
            self.conflicts = True
        with self.app.lock:
            self.lines.append(line)
            if len(self.lines) > WEB_LOG_LINES:
                cut = len(self.lines) - WEB_LOG_LINES
                del self.lines[:cut]
                self.dropped += cut
        try:
            with open(self._log_path, "a", encoding="utf-8") as fh:
                fh.write(line + "\n")
        except OSError:
            pass

    def brief(self) -> Dict[str, Any]:
        return {"id": self.id, "kind": self.kind, "library": self.library,
                "dry_run": self.dry_run, "label": self.label, "status": self.status,
                "rc": self.rc, "started": self.started, "ended": self.ended,
                "review": len(self.review), "conflicts": self.conflicts,
                "summary": (self.result or {}).get("summary") or {}}


class WebBusy(RuntimeError):
    pass


class WebApp:
    def __init__(self, roots: List[Path], password: str, config_path: Path):
        self.roots = roots
        self.password = password
        self.config_path = config_path
        self.home = config_path.parent
        self.web_dir = self.home / "web"
        self.web_dir.mkdir(parents=True, exist_ok=True)
        self.lock = threading.RLock()
        self.job: Optional[WebJob] = None
        self.jobs: List[WebJob] = []
        self.sessions: Dict[str, float] = {}
        self.queue_path = self.web_dir / "review-queue.json"
        self.state_path = self.web_dir / "state.json"
        self.history_path = self.web_dir / "jobs.json"
        self.queue: List[Dict[str, Any]] = _read_json(self.queue_path, [])
        self.state: Dict[str, Any] = _read_json(self.state_path, {})
        self.state.setdefault("guards", {})
        self.history: List[Dict[str, Any]] = _read_json(self.history_path, [])
        for h in self.history:                     # a restart killed these
            if h.get("status") == "running":
                h["status"] = "interrupted"
        self._audible_cache: Tuple[float, Optional["AudibleProvider"]] = (-1.0, None)

    # ---------------------------------------------------------------- config
    def raw_config(self) -> Dict[str, Any]:
        """The config file as written (relative dirs stay relative)."""
        cfg = dict(DEFAULT_CONFIG)
        try:
            raw = self.config_path.read_text(encoding="utf-8")
            if self.config_path.suffix.lower() in (".yaml", ".yml") and HAVE_YAML:
                data = yaml.safe_load(raw) or {}
            else:
                data = json.loads(raw)
            cfg.update({k: v for k, v in data.items() if k in cfg})
        except (OSError, ValueError):
            pass
        except Exception:  # noqa: BLE001  (yaml errors)
            pass
        return cfg

    def effective_config(self) -> Dict[str, Any]:
        return load_config(str(self.config_path))

    def save_settings(self, values: Dict[str, Any]) -> List[str]:
        cfg = self.raw_config()
        errors: List[str] = []
        for key, value in values.items():
            if key not in DEFAULT_CONFIG:
                errors.append(f"unknown key {key}")
                continue
            default = DEFAULT_CONFIG[key]
            try:
                if isinstance(default, bool):
                    cfg[key] = bool(value) if not isinstance(value, str) else \
                        value.strip().lower() in ("1", "true", "yes", "on", "y")
                elif isinstance(default, list) or key == "openaudible_json":
                    if isinstance(value, list):
                        items = [str(x).strip() for x in value if str(x).strip()]
                    else:
                        items = [x.strip() for x in str(value).split(",") if x.strip()]
                    cfg[key] = items if isinstance(default, list) or len(items) > 1 \
                        else (items[0] if items else "")
                elif isinstance(default, int):
                    cfg[key] = int(float(value))
                elif isinstance(default, float):
                    cfg[key] = float(value)
                else:
                    cfg[key] = "" if value is None else str(value)
            except (TypeError, ValueError):
                errors.append(f"{key}: {value!r} is not valid")
        if errors:
            return errors
        if save_config(cfg, self.config_path) is None:
            return [f"could not write {self.config_path}"]
        log.info("web: settings saved to %s", self.config_path)
        return []

    def config_digest(self) -> str:
        data = json.dumps(self.raw_config(), sort_keys=True, default=str)
        return hashlib.sha256(data.encode("utf-8")).hexdigest()

    # ---------------------------------------------------------------- paths
    def root_of(self, path: Path) -> Optional[Path]:
        for root in self.roots:
            try:
                path.relative_to(root.resolve())
                return root
            except (ValueError, OSError):
                continue
        return None

    def check_library(self, value: str, allow_file: bool = False) -> Path:
        """A library must be one of the roots, or a folder inside one."""
        if not value:
            raise ValueError("no library given")
        p = Path(value).expanduser()
        try:
            rp = p.resolve()
        except OSError:
            raise ValueError(f"cannot resolve {value}")
        for root in self.roots:
            try:
                rp.relative_to(root.resolve())
            except ValueError:
                continue
            if not rp.is_dir() and not (allow_file and rp.is_file()):
                raise ValueError(f"{value} is not a folder")
            return rp
        raise ValueError(f"{value} is not inside a library root")

    def library_list(self) -> List[Dict[str, Any]]:
        out = []
        for root in self.roots:
            info = {"path": str(root), "name": root.name or str(root),
                    "exists": root.is_dir(), "writable": False, "folders": []}
            if root.is_dir():
                info["writable"] = os.access(str(root), os.W_OK)
                try:
                    info["folders"] = sorted(d.name for d in root.iterdir()
                                             if d.is_dir() and not d.name.startswith("."))[:500]
                except OSError as exc:
                    info["error"] = str(exc)
            out.append(info)
        return out

    # ---------------------------------------------------------------- browser
    def browse(self, value: str) -> Dict[str, Any]:
        """One folder: breadcrumbs, subfolders, audio files with their tags,
        and the books a tag run would see here."""
        if not value and self.roots:
            value = str(self.roots[0])
        folder = self.check_library(value)
        root = self.root_of(folder) or folder
        root_r = root.resolve()
        crumbs = [{"name": root.name or str(root), "path": str(root_r)}]
        cur = root_r
        for part in folder.relative_to(root_r).parts:
            cur = cur / part
            crumbs.append({"name": part, "path": str(cur)})
        folders: List[Dict[str, Any]] = []
        audio: List[Path] = []
        others = 0
        try:
            entries = sorted(os.scandir(folder), key=lambda e: natural_key(Path(e.name)))
        except OSError as exc:
            raise ValueError(f"cannot read {folder}: {exc}")
        for e in entries:
            if e.name.startswith("."):
                continue
            try:
                if e.is_dir():
                    folders.append({"name": e.name, "path": str(folder / e.name)})
                elif Path(e.name).suffix.lower() in AUDIO_EXTS:
                    audio.append(folder / e.name)
                else:
                    others += 1
            except OSError:
                continue
        files: List[Dict[str, Any]] = []
        for i, f in enumerate(audio):
            row: Dict[str, Any] = {"name": f.name, "path": str(f)}
            try:
                row["size"] = f.stat().st_size
            except OSError:
                pass
            if i < WEB_BROWSE_TAGGED:
                try:
                    m = read_tags(f)
                    row.update(title=m.title or "", album=m.album or "",
                               author=m.author or "", narrator=m.narrator or "",
                               asin=m.asin or "", series=m.series or "",
                               series_index=m.series_index or "")
                except Exception as exc:  # noqa: BLE001
                    row["error"] = str(exc)
                try:
                    info = getattr(mutagen.File(f), "info", None)
                    row["seconds"] = round(float(getattr(info, "length", 0) or 0))
                except Exception:  # noqa: BLE001
                    pass
            files.append(row)
        books: List[Dict[str, Any]] = []
        # scan_library recurses, so only group where that stays cheap: a book
        # folder (perhaps with a few CD1/CD2 subfolders), never a whole library
        if audio and len(folders) <= 10:
            try:
                for b in scan_library(folder, self.effective_config()):
                    if b.path.resolve() != folder:
                        continue        # books in subfolders show up there
                    names = [x.name for x in sorted(b.files, key=natural_key)]
                    # the first file's tags, as listed above (scan_library has
                    # not read them yet at this point)
                    tags = next((r for r in files if r["name"] == names[0]), {})
                    books.append({"key": book_key(b), "first": names[0], "files": len(names),
                                  "title": tags.get("album") or tags.get("title") or b.name,
                                  "author": tags.get("author") or "",
                                  "asin": tags.get("asin") or ""})
            except Exception as exc:  # noqa: BLE001
                log.warning("web: could not group %s into books: %s", folder, exc)
        queued = {q["key"] for q in self.queue}
        for b in books:
            b["queued"] = b["key"] in queued
        mp4 = sum(1 for f in audio if f.suffix.lower() in CONVERT_SOURCE_EXTS)
        return {"path": str(folder), "root": str(root_r), "crumbs": crumbs, "mp4": mp4,
                "folders": folders, "files": files, "other_files": others,
                "books": books, "tagged_limit": WEB_BROWSE_TAGGED}

    def inspect(self, value: str) -> str:
        """The CLI's 'inspect' output for a file or folder."""
        target = self.check_library(value, allow_file=True)
        router = sys.stdout if isinstance(sys.stdout, _StdoutRouter) else None
        lines: List[str] = []
        if router is None:
            import contextlib
            import io
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                do_inspect(target, limit=WEB_INSPECT_FILES)
            return buf.getvalue()
        router.captures[threading.get_ident()] = lines
        try:
            do_inspect(target, limit=WEB_INSPECT_FILES)
        finally:
            router.captures.pop(threading.get_ident(), None)
        return "".join(lines)

    def start_pick(self, folder: Path, key: str, asin: str, opts: Dict[str, Any]) -> WebJob:
        """Write one chosen ASIN to one book found while browsing."""
        asin = find_asin(asin) or asin.strip().upper()
        if not re.fullmatch(r"[A-Z0-9]{10}", asin):
            raise ValueError("not an ASIN")
        if self.root_of(Path(key)) is None:
            raise ValueError("that book is not inside a library root")
        flags = [f for f in self.tag_flags(opts) if f != "--manual"]

        def choose(book, final, audible, hint):
            return asin if book_key(book) == key else "DEFER"

        def after(job: WebJob) -> None:
            row = next((r for r in job.rows if r.get("key") == key), None)
            if row and row.get("status") in ("updated", "ok"):
                with self.lock:
                    before = len(self.queue)
                    self.queue = [q for q in self.queue if q["key"] != key]
                    if len(self.queue) != before:
                        self._save_queue()
                        job.add("INFO    removed from the review queue")

        argv = self.base_argv() + ["-y", "tag", str(folder), "--manual"] + flags
        return self.start("pick", str(folder), False,
                          f"Write {asin} to {Path(key).name}",
                          [{"argv": argv, "only": {key}, "chooser": choose}], after=after)

    # ---------------------------------------------------------------- guard
    def guard_key(self, kind: str, library: str, flags: Sequence[str]) -> str:
        data = json.dumps([kind, library, sorted(flags), self.config_digest()])
        return hashlib.sha256(data.encode("utf-8")).hexdigest()

    def guard_ok(self, kind: str, library: str, flags: Sequence[str]) -> bool:
        want = self.guard_key(kind, library, flags)
        return self.state["guards"].get(f"{kind}|{library}") == want

    def _save_state(self) -> None:
        _atomic_write_json(self.state_path, self.state)

    # ---------------------------------------------------------------- queue
    def _save_queue(self) -> None:
        _atomic_write_json(self.queue_path, self.queue)

    def queue_add(self, entry: Dict[str, Any]) -> None:
        with self.lock:
            self.queue = [q for q in self.queue if q["key"] != entry["key"]]
            self.queue.append(entry)
            self._save_queue()

    def queue_find(self, entry_id: str) -> Optional[Dict[str, Any]]:
        for q in self.queue:
            if q["id"] == entry_id:
                return q
        return None

    def review_entry(self, book: Book, final: Meta, audible: Optional["AudibleProvider"],
                     hint: Meta, flags: Sequence[str], job: WebJob,
                     with_candidates: bool) -> Dict[str, Any]:
        key = book_key(book)
        header, reason = prompt_header(book)
        cands: List[Dict[str, Any]] = []
        lookup_error = ""
        if with_candidates and audible is not None:
            try:
                cands = [_product_card(p, audible, s) for s, p in audible.candidates(hint)]
            except Exception as exc:  # noqa: BLE001
                lookup_error = str(exc)
        names = [f.name for f in sorted(book.files, key=natural_key)]
        return {
            "id": hashlib.sha1(key.encode("utf-8")).hexdigest()[:12],
            "key": key, "library": job.library, "folder": str(book.path),
            "files": names[:40], "file_count": len(names),
            "header": header, "reason": reason,
            "score": None if book.match_score is None else round(book.match_score, 1),
            "tags": {"album": book.existing.album or "", "artist": book.existing.author or ""},
            "best": {"title": final.title or "", "author": final.author or "",
                     "narrator": final.narrator or "", "asin": final.asin or ""},
            "hint": {"title": hint.title or "", "author": hint.author or ""},
            "candidates": cands, "lookup_error": lookup_error,
            "flags": list(flags), "job": job.id, "created": _web_now(),
            "decision": None, "error": "",
        }

    # ---------------------------------------------------------------- jobs
    def base_argv(self) -> List[str]:
        return ["-c", str(self.config_path)]

    def start(self, kind: str, library: str, dry_run: bool, label: str,
              steps: List[Dict[str, Any]], guard: Optional[Tuple[str, List[str]]] = None,
              after=None) -> WebJob:
        with self.lock:
            if self.job is not None and self.job.status == "running":
                raise WebBusy(f"job {self.job.id} is still running")
            job = WebJob(self, kind, library, dry_run, label, steps)
            self.job = job
            self.jobs.insert(0, job)
            del self.jobs[WEB_JOB_HISTORY:]
            self.history.insert(0, job.brief())
            del self.history[WEB_JOB_HISTORY:]
            _atomic_write_json(self.history_path, self.history)
            job.thread = threading.Thread(target=self._run, args=(job, guard, after),
                                          name="abt-job", daemon=True)
            job.thread.start()
            return job

    def _run(self, job: WebJob, guard, after) -> None:
        global ONLY_BOOKS, WEB_CHOOSER
        rc = 0
        CANCEL.clear()
        try:
            for step in job.steps:
                argv = step["argv"]
                job.add(f"$ {PROGRAM} " + " ".join(_quote(a) for a in argv))
                ONLY_BOOKS = step.get("only")
                WEB_CHOOSER = step.get("chooser")
                LAST_RUN.clear()
                try:
                    rc = main(argv)
                except SystemExit as exc:
                    code = exc.code
                    if isinstance(code, int):
                        rc = code
                    else:
                        job.add(f"ERROR   {code}")
                        rc = 1
                except Exception as exc:  # noqa: BLE001
                    log.exception("web job failed")
                    job.add(f"ERROR   {type(exc).__name__}: {exc}")
                    rc = 1
                if LAST_RUN:
                    job.result = dict(LAST_RUN)
                    job.rows.extend(LAST_RUN.get("rows") or [])
                if rc not in (0, None) or CANCEL.is_set():
                    break
        finally:
            ONLY_BOOKS = None
            WEB_CHOOSER = None
        job.rc = rc
        job.status = ("cancelled" if CANCEL.is_set() or rc == 130 else
                      "done" if rc == 0 else "failed")
        job.ended = _web_now()
        CANCEL.clear()
        if job.status == "done" and guard is not None and job.dry_run:
            kind, flags = guard
            with self.lock:
                self.state["guards"][f"{kind}|{job.library}"] = \
                    self.guard_key(kind, job.library, flags)
                self._save_state()
        if after is not None:
            try:
                after(job)
            except Exception as exc:  # noqa: BLE001
                job.add(f"ERROR   post-processing: {exc}")
        job.add(f"--- {job.status} (exit {rc}) ---")
        with self.lock:
            for i, h in enumerate(self.history):
                if h["id"] == job.id:
                    self.history[i] = job.brief()
            _atomic_write_json(self.history_path, self.history)
            try:
                _atomic_write_json(self.web_dir / "jobs" / f"{job.id}.json",
                                   {"brief": job.brief(), "result": job.result,
                                    "review": job.review})
            except OSError:
                pass

    def cancel(self) -> bool:
        if self.job is not None and self.job.status == "running":
            CANCEL.set()
            self.job.add("WARNING cancel requested - stopping after the current book")
            return True
        return False

    def find_job(self, job_id: str) -> Optional[WebJob]:
        for j in self.jobs:
            if j.id == job_id:
                return j
        return None

    # ----------------------------------------------------------- job builders
    def tag_flags(self, opts: Dict[str, Any]) -> List[str]:
        flags = [flag for key, flag in WEB_TAG_FLAGS.items() if opts.get(key)]
        cover = WEB_COVER_FLAGS.get(str(opts.get("cover") or "auto"))
        if cover:
            flags.append(cover)
        fields_raw = str(opts.get("overwrite_fields") or "").strip()
        if fields_raw:
            clean = ",".join(x.strip() for x in fields_raw.split(",")
                             if re.fullmatch(r"[a-z_]+", x.strip()))
            if clean:
                flags.extend(["--overwrite-fields", clean])
        return flags

    def start_tag(self, library: Path, opts: Dict[str, Any], dry_run: bool) -> WebJob:
        flags = self.tag_flags(opts)
        lib = str(library)
        if not dry_run and not self.guard_ok("tag", lib, flags):
            raise PermissionError("run a preview with these settings first")
        job_holder: Dict[str, WebJob] = {}

        def choose(book, final, audible, hint):
            job = job_holder["job"]
            entry = self.review_entry(book, final, audible, hint, flags, job,
                                      with_candidates=not dry_run)
            with self.lock:
                job.review.append(entry)
            if not dry_run:
                self.queue_add(entry)
            return "DEFER"

        argv = self.base_argv() + ["-y", "tag", lib] + flags + (["-n"] if dry_run else [])
        job = self.start("tag", lib, dry_run,
                         ("Preview tag" if dry_run else "Tag") + (" " + " ".join(flags) if flags else ""),
                         [{"argv": argv, "chooser": choose}], guard=("tag", flags))
        job_holder["job"] = job
        return job

    def start_simple(self, kind: str, library: Path, dry_run: bool,
                     on_conflict: str = "abort", convert: bool = False) -> WebJob:
        lib = str(library)
        flags: List[str] = []
        guard: Optional[Tuple[str, List[str]]] = None
        if kind in ("organize", "rename", "convert"):
            if kind == "organize" and convert:
                flags.append("--convert")
            guard = (kind, list(flags))      # the preview must match these
            if not dry_run and not self.guard_ok(kind, lib, flags):
                raise PermissionError("run a preview first")
            if kind != "convert":
                flags += ["--on-conflict", on_conflict if on_conflict in ("clean", "abort")
                          else "abort"]
        argv = self.base_argv() + ["-y", kind, lib] + flags + (["-n"] if dry_run else [])
        if kind in ("verify", "report", "match"):
            argv = self.base_argv() + [kind, lib, "--report", "none"]
            dry_run = True
        label = {"report": "Scan", "verify": "Verify", "match": "Match preview",
                 "convert": ".mp4 -> .m4b"}.get(kind, kind)
        label = ("Preview " if dry_run and kind not in ("verify", "report", "match") else "") + label
        if kind == "organize" and convert:
            label += " + convert .mp4"
        if kind in ("organize", "rename") and not dry_run:
            label += f" (on conflict: {flags[-1]})"
        return self.start(kind, lib, dry_run, label, [{"argv": argv}], guard=guard)

    def start_rollback(self, name: str, dry_run: bool) -> WebJob:
        names = {s["name"] for s in self.snapshots()}
        if name not in names:
            raise ValueError("unknown snapshot")
        if not dry_run and not self.guard_ok("rollback", name, []):
            raise PermissionError("preview this rollback first")
        argv = self.base_argv() + ["rollback", name] + (["-n"] if dry_run else [])
        job = self.start("rollback", name, dry_run,
                         ("Preview rollback " if dry_run else "Rollback ") + name,
                         [{"argv": argv}], guard=("rollback", []))
        return job

    def start_resolve(self) -> WebJob:
        decided = [q for q in self.queue if q.get("decision")]
        writes = [q for q in decided if q["decision"]["action"] in ("asin", "accept")]
        if not writes:
            raise ValueError("nothing decided yet")
        groups: Dict[Tuple[str, Tuple[str, ...]], List[Dict[str, Any]]] = {}
        for q in writes:
            groups.setdefault((q["library"], tuple(q.get("flags") or [])), []).append(q)
        steps = []
        for (lib, flags), entries in groups.items():
            picks = {q["key"]: (q["decision"].get("asin") if q["decision"]["action"] == "asin"
                                else None) for q in entries}

            def choose(book, final, audible, hint, _picks=picks):
                return _picks.get(book_key(book), "DEFER")

            argv = self.base_argv() + ["-y", "tag", lib, "--manual"] + \
                [f for f in flags if f != "--manual"]
            steps.append({"argv": argv, "only": set(picks), "chooser": choose})
        return self.start("resolve", ", ".join(sorted({g[0] for g in groups})), False,
                          f"Write {len(writes)} reviewed book(s)", steps,
                          after=lambda j: self._after_resolve(j, writes))

    def _after_resolve(self, job: WebJob, writes: List[Dict[str, Any]]) -> None:
        rows = {r.get("key"): r for r in job.rows}
        done = set()
        for q in writes:
            row = rows.get(q["key"])
            if row and row.get("status") in ("updated", "ok", "skipped"):
                done.add(q["id"])
                job.add(f"INFO    review: {q['folder']} -> {row.get('title')} "
                        f"[{row.get('status')}]")
            else:
                q["error"] = ("not written: " + (row.get("status") + " " + (row.get("error") or "")
                                                  if row else "book not found - moved or renamed?"))
                q["decision"] = None
        with self.lock:
            self.queue = [q for q in self.queue if q["id"] not in done]
            self._save_queue()

    # ---------------------------------------------------------------- lookups
    def audible(self) -> "AudibleProvider":
        try:
            stamp = self.config_path.stat().st_mtime
        except OSError:
            stamp = 0.0
        with self.lock:
            if self._audible_cache[0] != stamp or self._audible_cache[1] is None:
                self._audible_cache = (stamp, AudibleProvider(self.effective_config()))
            return self._audible_cache[1]

    def search(self, title: str, author: str) -> List[Dict[str, Any]]:
        audible = self.audible()
        hint = Meta(source="web")
        hint.title = title
        hint.author = author or None
        return [_product_card(p, audible, s) for s, p in audible.candidates(hint, top=12)]

    def lookup_asin(self, text: str) -> Optional[Dict[str, Any]]:
        asin = find_asin(text) or (text.strip().upper() if re.fullmatch(
            r"[A-Za-z0-9]{10}", text.strip()) else None)
        if not asin:
            return None
        audible = self.audible()
        prod = audible.fetch_by_asin(asin)
        return _product_card(prod, audible) if prod else None

    def snapshots(self) -> List[Dict[str, Any]]:
        base = Path(self.effective_config()["backup_dir"])
        out = []
        if base.is_dir():
            for d in sorted((d for d in base.iterdir() if d.is_dir()), reverse=True):
                complete = (d / "snapshot.json").is_file()
                partial = (d / "snapshot.jsonl").is_file()
                if not complete and not partial:
                    continue
                try:
                    _, entries = load_snapshot(d)
                    count = len(entries)
                except (SystemExit, Exception):  # noqa: BLE001
                    count = -1
                out.append({"name": d.name, "files": count, "complete": complete})
        return out


# ---------------------------------------------------------------------- HTTP

def _web_handler_class(app: WebApp):
    from http.server import BaseHTTPRequestHandler
    import hmac
    import secrets

    class Handler(BaseHTTPRequestHandler):
        server_version = f"{PROGRAM}/{__version__}"

        def log_message(self, fmt, *args):  # noqa: N802
            log.debug("web %s - " + fmt, self.client_address[0], *args)

        # ------------------------------------------------------------ helpers
        def _send(self, code: int, body: bytes, ctype: str,
                  headers: Optional[Dict[str, str]] = None) -> None:
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("X-Frame-Options", "DENY")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("Content-Security-Policy",
                             "default-src 'self'; script-src 'unsafe-inline'; "
                             "style-src 'unsafe-inline'; img-src 'self' data: "
                             "https://m.media-amazon.com; frame-ancestors 'none'")
            for k, v in (headers or {}).items():
                self.send_header(k, v)
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        def _json(self, data: Any, code: int = 200) -> None:
            self._send(code, json.dumps(data, default=str).encode("utf-8"),
                       "application/json; charset=utf-8")

        def _error(self, code: int, message: str) -> None:
            self._json({"error": message}, code)

        def _body(self) -> Dict[str, Any]:
            length = int(self.headers.get("Content-Length") or 0)
            if length > 1_000_000:
                raise ValueError("request too large")
            raw = self.rfile.read(length) if length else b""
            ctype = self.headers.get("Content-Type") or ""
            if "application/json" in ctype:
                data = json.loads(raw.decode("utf-8") or "{}")
                return data if isinstance(data, dict) else {}
            return {k: v[0] for k, v in urllib.parse.parse_qs(raw.decode("utf-8")).items()}

        def _token(self) -> str:
            for part in (self.headers.get("Cookie") or "").split(";"):
                name, _, value = part.strip().partition("=")
                if name == "abt_session":
                    return value
            return ""

        def _authed(self) -> bool:
            if not app.password:
                return True
            token = self._token()
            expiry = app.sessions.get(token)
            if not token or expiry is None:
                return False
            if expiry < time.time():
                app.sessions.pop(token, None)
                return False
            return True

        def _secure(self) -> bool:
            return (self.headers.get("X-Forwarded-Proto") or "").lower() == "https"

        # ------------------------------------------------------------ routing
        def do_HEAD(self):  # noqa: N802
            self.do_GET()

        def do_GET(self):  # noqa: N802
            url = urllib.parse.urlparse(self.path)
            q = {k: v[0] for k, v in urllib.parse.parse_qs(url.query).items()}
            path = url.path
            if path == "/login":
                if not app.password:          # login turned off: nothing to sign in to
                    return self._send(303, b"", "text/plain", {"Location": "/"})
                return self._send(200, WEB_LOGIN_HTML.encode("utf-8"),
                                  "text/html; charset=utf-8")
            if path == "/healthz":
                return self._send(200, b"ok", "text/plain")
            if not self._authed():
                if path.startswith("/api/"):
                    return self._error(401, "login required")
                return self._send(303, b"", "text/plain", {"Location": "/login"})
            try:
                if path == "/":
                    return self._send(200, WEB_APP_HTML.replace(
                        "%%VERSION%%", __version__).encode("utf-8"),
                        "text/html; charset=utf-8")
                if path == "/api/status":
                    job = app.job
                    return self._json({
                        "version": __version__, "job": job.brief() if job else None,
                        "queue": len(app.queue),
                        "decided": sum(1 for x in app.queue if x.get("decision")),
                        "ctime_supported": CREATION_TIME_SUPPORTED,
                        "ctime_note": CREATION_TIME_NOTE, "auth": bool(app.password),
                        "ffmpeg": ffmpeg_binary(app.effective_config()),
                        "ffmpeg_download": ffmpeg_build_name() is not None,
                        "ffmpeg_hint": ffmpeg_install_hint()})
                if path == "/api/libraries":
                    return self._json({"roots": app.library_list()})
                if path == "/api/guard":
                    lib = str(app.check_library(q.get("library", "")))
                    kind = q.get("kind", "tag")
                    opts = json.loads(q.get("opts") or "{}")
                    flags = app.tag_flags(opts) if kind == "tag" else \
                        (["--convert"] if kind == "organize" and q.get("convert") == "1" else [])
                    return self._json({"ok": app.guard_ok(kind, lib, flags)})
                if path == "/api/jobs":
                    live = {j.id: j.brief() for j in app.jobs}
                    return self._json({"jobs": [live.get(h["id"], h) for h in app.history]})
                if path.startswith("/api/jobs/"):
                    job_id = path.rsplit("/", 1)[-1]
                    job = app.find_job(job_id)
                    since = int(q.get("since") or 0)
                    if job is None:
                        saved = _read_json(app.web_dir / "jobs" / f"{job_id}.json", None)
                        if not re.fullmatch(r"[0-9a-f-]+", job_id) or saved is None:
                            return self._error(404, "no such job")
                        try:
                            lines = (app.web_dir / "jobs" / f"{job_id}.log").read_text(
                                encoding="utf-8").splitlines()
                        except OSError:
                            lines = []
                        return self._json({"job": saved["brief"], "lines": lines[since:],
                                           "next": len(lines), "result": saved.get("result"),
                                           "review": saved.get("review")})
                    with app.lock:
                        base = job.dropped
                        start = max(0, since - base)
                        lines = job.lines[start:]
                        nxt = base + len(job.lines)
                    return self._json({"job": job.brief(), "lines": lines, "next": nxt,
                                       "result": job.result if job.status != "running" else None,
                                       "review": job.review if job.status != "running" else None})
                if path == "/api/queue":
                    return self._json({"queue": app.queue})
                if path == "/api/browse":
                    return self._json(app.browse(q.get("path", "")))
                if path == "/api/inspect":
                    return self._json({"text": app.inspect(q.get("path", ""))})
                if path == "/api/search":
                    return self._json({"results": app.search(q.get("q", ""), q.get("author", ""))})
                if path == "/api/asin":
                    card = app.lookup_asin(q.get("asin", ""))
                    return self._json({"product": card}) if card else \
                        self._error(404, "no Audible product for that ASIN")
                if path == "/api/snapshots":
                    return self._json({"snapshots": app.snapshots()})
                if path == "/api/config":
                    raw = app.raw_config()
                    return self._json({"path": str(app.config_path), "values": raw,
                                       "defaults": DEFAULT_CONFIG,
                                       "ctime_supported": CREATION_TIME_SUPPORTED,
                                       "ctime_note": CREATION_TIME_NOTE})
                return self._error(404, "not found")
            except (ValueError, KeyError) as exc:
                return self._error(400, str(exc))
            except Exception as exc:  # noqa: BLE001
                log.exception("web GET %s", path)
                return self._error(500, f"{type(exc).__name__}: {exc}")

        def do_POST(self):  # noqa: N802
            path = urllib.parse.urlparse(self.path).path
            if path == "/login":
                data = self._body()
                given = str(data.get("password") or "")
                if app.password and hmac.compare_digest(given.encode("utf-8"),
                                                        app.password.encode("utf-8")):
                    token = secrets.token_urlsafe(32)
                    app.sessions[token] = time.time() + WEB_SESSION_HOURS * 3600
                    cookie = (f"abt_session={token}; Path=/; HttpOnly; SameSite=Strict; "
                              f"Max-Age={WEB_SESSION_HOURS * 3600}"
                              + ("; Secure" if self._secure() else ""))
                    return self._send(303, b"", "text/plain",
                                      {"Location": "/", "Set-Cookie": cookie})
                time.sleep(1.0)                      # slow down guessing
                log.warning("web: failed login from %s", self.client_address[0])
                return self._send(303, b"", "text/plain", {"Location": "/login?failed=1"})
            if not self._authed():
                return self._error(401, "login required")
            # every API write carries this header; a cross-site form cannot set it
            if self.headers.get("X-ABT") != "1":
                return self._error(403, "missing X-ABT header")
            try:
                data = self._body()
                if path == "/api/logout":
                    app.sessions.pop(self._token(), None)
                    return self._json({"ok": True}, 200)
                if path == "/api/run":
                    kind = str(data.get("kind") or "")
                    dry = bool(data.get("dry_run"))
                    if kind == "get-ffmpeg":
                        job = app.start("get-ffmpeg", "", False, "Download ffmpeg",
                                        [{"argv": app.base_argv() + ["get-ffmpeg"]}])
                    elif kind == "rollback":
                        job = app.start_rollback(str(data.get("snapshot") or ""), dry)
                    elif kind == "pick":
                        lib = app.check_library(str(data.get("library") or ""))
                        job = app.start_pick(lib, str(data.get("key") or ""),
                                             str(data.get("asin") or ""), data.get("opts") or {})
                    else:
                        lib = app.check_library(str(data.get("library") or ""))
                        if kind == "tag":
                            job = app.start_tag(lib, data.get("opts") or {}, dry)
                        elif kind in ("organize", "rename", "convert", "verify", "report", "match"):
                            job = app.start_simple(kind, lib, dry,
                                                   str(data.get("on_conflict") or "abort"),
                                                   convert=bool(data.get("convert")))
                        else:
                            return self._error(400, f"unknown job kind {kind!r}")
                    return self._json({"job": job.brief()})
                if path == "/api/cancel":
                    return self._json({"cancelled": app.cancel()})
                if path.startswith("/api/queue/"):
                    entry = app.queue_find(path.rsplit("/", 1)[-1])
                    if entry is None:
                        return self._error(404, "no such review item")
                    action = str(data.get("action") or "")
                    with app.lock:
                        if action == "asin":
                            asin = find_asin(str(data.get("asin") or "")) or \
                                str(data.get("asin") or "").strip().upper()
                            if not re.fullmatch(r"[A-Z0-9]{10}", asin):
                                return self._error(400, "not an ASIN")
                            entry["decision"] = {"action": "asin", "asin": asin,
                                                 "title": str(data.get("title") or "")}
                        elif action == "accept":
                            entry["decision"] = {"action": "accept", "asin": entry["best"]["asin"],
                                                 "title": entry["best"]["title"]}
                        elif action == "undo":
                            entry["decision"] = None
                        elif action == "skip":
                            app.queue = [x for x in app.queue if x["id"] != entry["id"]]
                            log.info("web: review skipped %s", entry["folder"])
                        else:
                            return self._error(400, "unknown action")
                        entry["error"] = ""
                        app._save_queue()
                    return self._json({"ok": True})
                if path == "/api/apply":
                    return self._json({"job": app.start_resolve().brief()})
                if path == "/api/config":
                    errors = app.save_settings(data.get("values") or {})
                    return self._json({"ok": not errors, "errors": errors},
                                      400 if errors else 200)
                return self._error(404, "not found")
            except WebBusy as exc:
                return self._error(409, str(exc))
            except PermissionError as exc:
                return self._error(423, str(exc))
            except (ValueError, KeyError, TypeError) as exc:
                return self._error(400, str(exc))
            except Exception as exc:  # noqa: BLE001
                log.exception("web POST %s", path)
                return self._error(500, f"{type(exc).__name__}: {exc}")

    return Handler


def web_library_roots(args_roots: Sequence[str], cfg: Dict[str, Any]) -> List[Path]:
    raw: List[str] = list(args_roots or [])
    env = os.environ.get("ABT_LIBRARY_ROOTS", "").strip()
    if not raw and env:
        sep = ";" if ";" in env else os.pathsep
        raw = [x for x in env.split(sep) if x.strip()]
    if not raw and cfg.get("library"):
        raw = [str(cfg["library"])]
    if not raw and Path("/library").is_dir():
        raw = ["/library"]
    roots: List[Path] = []
    for item in raw:
        p = Path(item.strip()).expanduser()
        if p not in roots:
            roots.append(p)
    return roots


def do_serve(args, cfg: Dict[str, Any]) -> int:
    from http.server import ThreadingHTTPServer

    host = args.host or os.environ.get("ABT_HOST") or "0.0.0.0"
    port = args.port or int(os.environ.get("ABT_PORT") or WEB_DEFAULT_PORT)
    no_auth = bool(getattr(args, "no_auth", False)) or \
        os.environ.get("ABT_WEB_AUTH", "").strip().lower() in ("off", "no", "none", "0", "false")
    password = "" if no_auth else os.environ.get("ABT_WEB_PASSWORD", "")
    loopback = host in ("127.0.0.1", "localhost", "::1")
    if not password and not loopback and not no_auth:
        log.error("serve: set ABT_WEB_PASSWORD, or turn the login off on purpose with --no-auth "
                  "(ABT_WEB_AUTH=off), or listen on 127.0.0.1 only - refusing to start an open "
                  "web UI on %s", host)
        return 2
    if no_auth and not loopback:
        log.warning("serve: NO LOGIN - anyone who can reach %s:%d can tag, convert, organize "
                    "and roll back this library", host, port)

    config_path = Path(args.config).expanduser() if args.config else default_config_path()
    if not config_path.exists():
        save_config(dict(DEFAULT_CONFIG), config_path)
        log.info("serve: wrote default config to %s", config_path)
    roots = web_library_roots(args.library or [], cfg)
    if not roots:
        log.warning("serve: no library roots - pass --library, set ABT_LIBRARY_ROOTS, "
                    "or set 'library' in the config")
    app = WebApp(roots, password, config_path.resolve())
    EXTRA_LOG_HANDLERS.append(_JobLogHandler(app))
    log.addHandler(EXTRA_LOG_HANDLERS[-1])
    sys.stdout = _StdoutRouter(app, sys.stdout)

    httpd = ThreadingHTTPServer((host, port), _web_handler_class(app))
    httpd.daemon_threads = True
    log.info("%s %s web UI on http://%s:%d/  (config %s; libraries: %s)", PROGRAM,
             __version__, host, port, config_path,
             ", ".join(str(r) for r in roots) or "none")
    if not CREATION_TIME_SUPPORTED:
        log.info("note: %s", CREATION_TIME_NOTE)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        log.info("serve: stopping")
        app.cancel()
    finally:
        httpd.server_close()
    return 0


WEB_CSS = r"""
:root{--bg:#f6f5f2;--panel:#fff;--ink:#1d1d1b;--mute:#6b6a66;--line:#e2e0da;
--acc:#2f5d8a;--acc-ink:#fff;--ok:#2e7d4f;--warn:#a5660b;--bad:#b3261e;--chip:#efede8}
@media (prefers-color-scheme:dark){:root{--bg:#161615;--panel:#1f1f1d;--ink:#ecebe7;
--mute:#9d9b95;--line:#34332f;--acc:#7fa8d6;--acc-ink:#0f1a26;--ok:#6cc48f;--warn:#e0a548;
--bad:#ef7b72;--chip:#2a2a27}}
*{box-sizing:border-box}html,body{margin:0;background:var(--bg);color:var(--ink);
font:14px/1.45 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif}
a{color:var(--acc)}code,.mono{font-family:ui-monospace,Menlo,Consolas,monospace;font-size:12.5px}
header{display:flex;align-items:center;gap:16px;padding:10px 20px;border-bottom:1px solid var(--line);
background:var(--panel);position:sticky;top:0;z-index:5;flex-wrap:wrap}
header h1{font-size:15px;margin:0;font-weight:650;letter-spacing:.2px}
header .ver{color:var(--mute);font-size:12px}
nav{display:flex;gap:2px;flex-wrap:wrap}nav a{padding:6px 10px;border-radius:6px;text-decoration:none;
color:var(--ink)}nav a.on{background:var(--chip);font-weight:600}
.badge{display:inline-block;min-width:18px;padding:0 6px;border-radius:9px;background:var(--warn);
color:#fff;font-size:11px;text-align:center;margin-left:4px}
.spacer{flex:1}#jobpill{font-size:12px;color:var(--mute)}
main{max-width:1180px;margin:0 auto;padding:18px 20px 60px}
h2{font-size:18px;margin:6px 0 14px}h3{font-size:14px;margin:0 0 8px}
.card{background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:14px 16px;margin:0 0 14px}
.row{display:flex;gap:10px;align-items:center;flex-wrap:wrap}
.muted{color:var(--mute)}.small{font-size:12px}
button,.btn{font:inherit;padding:6px 12px;border-radius:7px;border:1px solid var(--line);
background:var(--panel);color:var(--ink);cursor:pointer}
button.primary{background:var(--acc);border-color:var(--acc);color:var(--acc-ink)}
button.danger{border-color:var(--bad);color:var(--bad)}
button:disabled{opacity:.45;cursor:not-allowed}
input[type=text],input[type=password],input[type=number],select{font:inherit;padding:5px 8px;
border:1px solid var(--line);border-radius:6px;background:var(--bg);color:var(--ink)}
label.chk{display:inline-flex;gap:5px;align-items:center;margin-right:12px}
table{width:100%;border-collapse:collapse}th,td{text-align:left;padding:6px 8px;
border-bottom:1px solid var(--line);vertical-align:top}th{font-size:12px;color:var(--mute);font-weight:600}
.st{font-size:11px;padding:1px 7px;border-radius:9px;background:var(--chip);white-space:nowrap}
.st.updated,.st.done,.st.ok{color:var(--ok)}.st.review,.st.running,.st.cancelled,.st.interrupted{color:var(--warn)}
.st.failed,.st.unknown{color:var(--bad)}
pre.log{background:var(--bg);border:1px solid var(--line);border-radius:8px;padding:10px;
max-height:60vh;overflow:auto;white-space:pre-wrap;margin:0;font-size:12px}
.note{border-left:3px solid var(--warn);padding:6px 10px;background:var(--chip);border-radius:4px}
.cand{display:flex;gap:8px;padding:6px 8px;border:1px solid var(--line);border-radius:7px;margin:4px 0;
cursor:pointer;align-items:flex-start}.cand:hover{border-color:var(--acc)}
.cand.sel{border-color:var(--acc);box-shadow:0 0 0 1px var(--acc) inset}
.cand .sc{min-width:44px;font-variant-numeric:tabular-nums;color:var(--mute)}
.grid2{display:grid;grid-template-columns:1fr 1fr;gap:14px}
@media (max-width:760px){.grid2{grid-template-columns:1fr}header{padding:10px 16px}main{padding:14px 16px}}
.kv{display:grid;grid-template-columns:110px 1fr;gap:2px 10px;font-size:13px}
.kv div:nth-child(odd){color:var(--mute)}
.set{display:grid;grid-template-columns:240px 1fr;gap:6px 14px;align-items:center}
@media (max-width:760px){.set{grid-template-columns:1fr}}
.set input[type=text]{width:100%}
.toast{position:fixed;bottom:16px;right:16px;background:var(--ink);color:var(--bg);padding:8px 14px;
border-radius:8px;opacity:0;transition:opacity .2s;max-width:80vw}.toast.on{opacity:.95}
.tblwrap{overflow-x:auto}
.flist{display:grid;grid-template-columns:repeat(auto-fill,minmax(220px,1fr));gap:4px}
.flist a{display:block;padding:6px 9px;border:1px solid var(--line);border-radius:6px;text-decoration:none;color:var(--ink);
overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.flist a:hover{border-color:var(--acc)}
.crumbs{font-size:14px;word-break:break-word}.bookrow{padding:8px 0;border-top:1px solid var(--line)}.bookrow:first-of-type{border-top:0}
"""

WEB_LOGIN_HTML = r"""<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Audiobook Tagger</title><style>""" + WEB_CSS + r"""
.box{max-width:340px;margin:12vh auto;padding:0 16px}.box input{width:100%;margin:8px 0 12px}
</style></head><body><div class="box"><div class="card"><h2>Audiobook Tagger</h2>
<form method="post" action="/login"><label for="pw">Password</label>
<input id="pw" type="password" name="password" autofocus autocomplete="current-password">
<button class="primary" type="submit">Sign in</button>
<p class="small muted" id="msg"></p></form></div></div>
<script>if(location.search.indexOf('failed')>=0)document.getElementById('msg').textContent='Wrong password.';</script>
</body></html>"""

WEB_APP_HTML = r"""<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Audiobook Tagger</title><style>""" + WEB_CSS + r"""</style></head><body>
<header><h1>Audiobook Tagger <span class="ver">%%VERSION%%</span></h1>
<nav id="nav"></nav><span class="spacer"></span><span id="jobpill"></span>
<button id="logout" class="small">Sign out</button></header>
<main id="main"></main><div class="toast" id="toast"></div>
<script>
"use strict";
const PAGES=[["libraries","Libraries"],["books","Books"],["review","Review"],["jobs","Jobs"],
["organize","Organize / Rename"],["rollback","Rollback"],["settings","Settings"]];
const S={status:null,libs:[],lib:"",opts:{cover:"auto"},jobId:null,since:0,timer:null,
search:{},sel:{}};
const $=s=>document.querySelector(s);
function esc(v){return String(v==null?"":v).replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",
">":"&gt;",'"':"&quot;","'":"&#39;"}[c]))}
function toast(t){const e=$("#toast");e.textContent=t;e.classList.add("on");
clearTimeout(toast.t);toast.t=setTimeout(()=>e.classList.remove("on"),3500)}
async function api(path,body){const o={headers:{"X-ABT":"1"}};
if(body!==undefined){o.method="POST";o.headers["Content-Type"]="application/json";o.body=JSON.stringify(body)}
const r=await fetch(path,o);if(r.status===401){location.href="/login";throw new Error("login")}
let d={};try{d=await r.json()}catch(e){}
if(!r.ok)throw new Error(d.error||("HTTP "+r.status));return d}
function st(s){return '<span class="st '+esc(s)+'">'+esc(s)+'</span>'}
function page(){return (location.hash||"#libraries").slice(1).split("/")[0]}
function renderNav(){const p=page(),q=S.status?S.status.queue:0;
$("#nav").innerHTML=PAGES.map(([k,t])=>'<a href="#'+k+'" class="'+(k===p?"on":"")+'">'+t+
(k==="review"&&q?'<span class="badge">'+q+'</span>':"")+'</a>').join("")}
async function refreshStatus(){try{S.status=await api("/api/status")}catch(e){return}
const j=S.status.job;$("#jobpill").innerHTML=j&&j.status==="running"?
'Running: <a href="#jobs/'+esc(j.id)+'">'+esc(j.label)+'</a>':"";renderNav()}
setInterval(refreshStatus,3000);
$("#logout").onclick=async()=>{await api("/api/logout",{});location.href="/login"};
refreshStatus().then(()=>{if(S.status&&!S.status.auth)$("#logout").style.display="none"});
async function run(body){try{const d=await api("/api/run",body);toast("Started: "+d.job.label);
location.hash="#jobs/"+d.job.id}catch(e){toast(e.message)}}
function ctimeNote(){return S.status&&!S.status.ctime_supported?
'<p class="note small">'+esc(S.status.ctime_note)+'</p>':""}

/* ---------------- libraries: folder browser */
const OPTS=[["plex","Plex mapping"],["abs","Audiobookshelf sidecars"],["force","Overwrite all fields"],
["only_missing","Only books missing tags"],["renumber","Renumber tracks"],["chapter_titles","Chapter titles from filenames"],
["write_cover_file","Save cover.jpg"],["manual","Send every book to review"],["no_backup","No backup (cannot roll back)"]];
function savePath(){try{localStorage.setItem("abt.path",S.path||"")}catch(e){}}
function loadPath(){try{return localStorage.getItem("abt.path")||""}catch(e){return ""}}
function target(){return S.path||S.lib}
function crumbsHtml(c){return c.map((x,i)=>i===c.length-1?'<b>'+esc(x.name)+'</b>':
'<a href="#" data-go="'+esc(x.path)+'">'+esc(x.name)+'</a>').join(' <span class="muted">/</span> ')}
function fmtDur(s){if(!s)return "";const h=Math.floor(s/3600),m=Math.floor(s%3600/60),x=s%60;
return (h?h+":"+String(m).padStart(2,"0"):m)+":"+String(x).padStart(2,"0")}
function fmtSize(b){return b==null?"":(b>=1073741824?(b/1073741824).toFixed(1)+" GB":(b/1048576).toFixed(1)+" MB")}
function go(p){S.path=p;S.insp=null;S.find={};savePath();pgLibraries()}
async function pgLibraries(){const d=await api("/api/libraries");S.libs=d.roots;
if(!S.libs.length){$("#main").innerHTML='<h2>Libraries</h2><div class="card">No library folders are configured. Mount one at /library, '+
'set ABT_LIBRARY_ROOTS, or set <code>library</code> in Settings.</div>';return}
if(S.path==null||S.path==="")S.path=loadPath();
let b;try{b=await api("/api/browse?path="+encodeURIComponent(S.path||""))}
catch(e){toast("Folder not found - back to the library");S.path="";b=await api("/api/browse?path=")}
S.path=b.path;S.lib=b.root;S.browse=b;S.find=S.find||{};savePath();
let h='<h2>Libraries</h2><div class="card"><div class="row"><select id="lib">'+
S.libs.map(r=>'<option value="'+esc(r.path)+'"'+(b.root.indexOf(r.path)===0||r.path===b.root?" selected":"")+'>'+esc(r.path)+
(r.exists?"":" (missing)")+(r.exists&&!r.writable?" (read-only)":"")+'</option>').join("")+'</select>'+
'<span class="spacer"></span><button id="b-insp">Inspect this folder</button></div>'+
'<div class="crumbs" style="margin-top:10px">'+crumbsHtml(b.crumbs)+'</div>'+
'<p class="small muted">Shares and folders are managed in docker-dashboard; every mounted folder is a library here.</p></div>';
h+='<div class="card" id="inspcard" style="display:none"><div class="row"><h3 id="insph">Inspect</h3><span class="spacer"></span><button id="inspx">Close</button></div><pre class="log" id="insp"></pre></div>';
if(b.folders.length)h+='<div class="card"><div class="row"><h3>Folders ('+b.folders.length+')</h3><span class="spacer"></span>'+
(b.folders.length>12?'<input type="text" id="ff" placeholder="filter folders">':"")+'</div><div class="flist" id="flist">'+
b.folders.map(f=>'<a href="#" data-go="'+esc(f.path)+'" data-n="'+esc(f.name.toLowerCase())+'">&#128193; '+esc(f.name)+'</a>').join("")+'</div></div>';
if(b.books.length){h+='<div class="card"><h3>Book'+(b.books.length>1?'s':'')+' in this folder</h3>';
b.books.forEach((k,i)=>{h+='<div class="bookrow"><div class="row"><div><b>'+esc(k.title)+'</b> <span class="muted">'+esc(k.author)+'</span>'+
(k.asin?' <span class="mono small">'+esc(k.asin)+'</span>':' <span class="st review">no ASIN</span>')+
(k.queued?' <a class="st review" href="#review">in review</a>':'')+'<div class="small muted">'+k.files+' file(s), from '+esc(k.first)+'</div></div><span class="spacer"></span>'+
'<button data-find="'+i+'">Find on Audible</button><button data-inspk="'+i+'">Inspect</button></div><div id="find-'+i+'"></div></div>'});h+='</div>'}
if(b.files.length){h+='<div class="card tblwrap"><h3>Audio files ('+b.files.length+')'+(b.other_files?' <span class="small muted">+ '+b.other_files+' other file(s)</span>':'')+'</h3>'+
(b.files.length>b.tagged_limit?'<p class="small muted">Tags are shown for the first '+b.tagged_limit+'.</p>':'')+
'<table><tr><th>File</th><th>Title</th><th>Album</th><th>Author</th><th>Series</th><th>ASIN</th><th>Length</th><th>Size</th><th></th></tr>'+
b.files.map((f,i)=>'<tr><td class="small mono">'+esc(f.name)+(/\.mp4$/i.test(f.name)?' <span class="st review" title="Plex treats .mp4 as video">.mp4</span>':'')+'</td><td>'+esc(f.title)+'</td><td>'+esc(f.album)+'</td><td>'+esc(f.author)+
'</td><td class="small">'+esc(f.series)+(f.series_index?" #"+esc(f.series_index):"")+'</td><td class="mono small">'+esc(f.asin)+'</td><td class="small">'+fmtDur(f.seconds)+
'</td><td class="small">'+fmtSize(f.size)+'</td><td><button class="small" data-inspf="'+i+'">Inspect</button></td></tr>').join("")+'</table></div>'}
if(!b.folders.length&&!b.files.length)h+='<div class="card muted">This folder is empty.</div>';
h+='<div class="card"><h3>Tag options</h3><div>'+OPTS.map(([k,t])=>'<label class="chk"><input type="checkbox" data-o="'+k+'"'+
(S.opts[k]?" checked":"")+'>'+t+'</label>').join("")+'</div><div class="row" style="margin-top:8px">'+
'<label>Cover <select id="cover">'+["auto","replace","keep","remove"].map(c=>'<option'+(S.opts.cover===c?" selected":"")+'>'+c+'</option>').join("")+
'</select></label><label>Overwrite only fields <input type="text" id="ofields" placeholder="e.g. title,album" value="'+esc(S.opts.overwrite_fields||"")+'"></label></div></div>';
if(b.mp4)h+='<div class="card note">'+b.mp4+' .mp4 file(s) in this folder. Plex treats .mp4 as video, so these won\'t stay in an audiobook library. '+
'Use <b>Convert .mp4 &rarr; .m4b</b> below.</div>';
h+='<div class="card"><h3>Run on this folder</h3><p class="small mono">'+esc(b.path)+'</p><div class="row">'+
'<button id="b-scan">Scan (no lookups)</button><button id="b-verify">Verify</button>'+
'<button id="b-prev" class="primary">Preview tag</button><button id="b-tag" disabled>Write tags</button>'+
'<span id="guard" class="small muted"></span></div>'+
'<div class="row" style="margin-top:8px"><button id="c-prev">Preview convert .mp4 &rarr; .m4b</button><button id="c-run" disabled>Convert</button>'+
'<span id="cguard" class="small muted"></span></div>'+
(S.status&&!S.status.ffmpeg?'<p class="note small">ffmpeg was not found. Audio-only .mp4 files are still renamed, but files with a video track or non-AAC audio need it. '+
(S.status.ffmpeg_download?'<button id="getff" class="small">Download ffmpeg</button>':'Install it: <code>'+esc(S.status.ffmpeg_hint)+'</code>')+'</p>':'')+
'<p class="small muted">Convert (this folder and everything under it): audio-only .mp4 is just renamed; one with a video track is remuxed without it, '+
'and non-AAC audio is re-encoded (both need ffmpeg). The original .mp4 is kept in the snapshot, so Rollback puts it back.</p>'+
'<p class="small muted">Write stays locked until a preview ran on this folder with exactly these options and settings. '+
'Certain matches are written; every book that would need a decision waits in Review. '+
'Organize and Rename for this folder are on <a href="#organize">Organize / Rename</a>.</p>'+ctimeNote()+'</div>';
$("#main").innerHTML=h;
$("#lib").onchange=e=>go(e.target.value);
document.querySelectorAll("[data-go]").forEach(a=>a.onclick=e=>{e.preventDefault();go(a.dataset.go)});
const ff=$("#ff");if(ff)ff.oninput=()=>{const v=ff.value.toLowerCase();document.querySelectorAll("#flist a").forEach(a=>a.style.display=a.dataset.n.includes(v)?"":"none")};
$("#b-insp").onclick=()=>showInspect(b.path,"this folder");$("#inspx").onclick=()=>{$("#inspcard").style.display="none"};
document.querySelectorAll("[data-inspf]").forEach(x=>x.onclick=()=>showInspect(b.files[+x.dataset.inspf].path,b.files[+x.dataset.inspf].name));
document.querySelectorAll("[data-inspk]").forEach(x=>x.onclick=()=>showInspect(b.books[+x.dataset.inspk].key,b.books[+x.dataset.inspk].first));
document.querySelectorAll("[data-find]").forEach(x=>x.onclick=()=>findPanel(+x.dataset.find));
document.querySelectorAll("[data-o]").forEach(c=>c.onchange=()=>{S.opts[c.dataset.o]=c.checked;checkGuard()});
$("#cover").onchange=e=>{S.opts.cover=e.target.value;checkGuard()};
$("#ofields").oninput=e=>{S.opts.overwrite_fields=e.target.value;clearTimeout(S.gt);S.gt=setTimeout(checkGuard,400)};
$("#b-scan").onclick=()=>run({kind:"report",library:target()});
$("#b-verify").onclick=()=>run({kind:"verify",library:target()});
$("#b-prev").onclick=()=>run({kind:"tag",library:target(),dry_run:true,opts:S.opts});
$("#b-tag").onclick=()=>{if(confirm("Write tags to "+target()+"?"))run({kind:"tag",library:target(),dry_run:false,opts:S.opts})};
$("#c-prev").onclick=()=>run({kind:"convert",library:target(),dry_run:true});
const gf=$("#getff");if(gf)gf.onclick=()=>{if(confirm("Download a static ffmpeg (about 100 MB, checked against its SHA-256) into the tool's own folder?"))run({kind:"get-ffmpeg"})};
$("#c-run").onclick=()=>{if(confirm("Convert the .mp4 files under "+target()+" to .m4b?"))run({kind:"convert",library:target(),dry_run:false})};
checkGuard();convGuard()}
async function convGuard(){const b=$("#c-run");if(!b)return;try{const d=await api("/api/guard?kind=convert&library="+encodeURIComponent(target()));
b.disabled=!d.ok;$("#cguard").textContent=d.ok?"Preview done - convert unlocked":"Preview first"}catch(e){b.disabled=true}}
async function showInspect(path,label){const c=$("#inspcard");c.style.display="";$("#insph").textContent="Inspect: "+label;
$("#insp").textContent="Reading tags...";c.scrollIntoView({behavior:"smooth",block:"start"});
try{const r=await api("/api/inspect?path="+encodeURIComponent(path));$("#insp").textContent=r.text}catch(e){$("#insp").textContent=e.message}}
function findPanel(i){const k=S.browse.books[i],box=$("#find-"+i);
box.innerHTML='<div class="card" style="margin:8px 0 0"><div class="row"><input type="text" id="fq-'+i+'" value="'+esc(k.title)+'" placeholder="title">'+
'<input type="text" id="fa-'+i+'" value="'+esc(k.author)+'" placeholder="author"><button id="fs-'+i+'">Search Audible</button>'+
'<span class="muted small">or</span><input type="text" id="fx-'+i+'" size="16" placeholder="ASIN or audible URL"><button id="fl-'+i+'">Look up</button></div><div id="fr-'+i+'"></div></div>';
const show=list=>{$("#fr-"+i).innerHTML=list.length?list.map(c=>'<div class="cand"><span class="sc">'+(c.score==null?"":esc(c.score))+'</span><div style="flex:1"><b>'+esc(c.title)+'</b>'+
(c.subtitle?' <span class="muted">- '+esc(c.subtitle)+'</span>':"")+'<div class="small">'+esc(c.author)+(c.narrator?' &middot; read by '+esc(c.narrator):"")+
(c.series?' &middot; '+esc(c.series)+(c.sequence?' #'+esc(c.sequence):""):"")+(c.release?' &middot; '+esc(c.release):"")+' &middot; <span class="mono">'+esc(c.asin)+'</span></div></div>'+
'<button class="primary" data-w="'+esc(c.asin)+'" data-t="'+esc(c.title)+'">Write this</button></div>').join(""):'<p class="small muted">No results.</p>';
box.querySelectorAll("[data-w]").forEach(w=>w.onclick=()=>{if(confirm("Write \""+w.dataset.t+"\" ("+w.dataset.w+") to "+k.first+(k.files>1?" and the rest of its book":"")+"?"))
run({kind:"pick",library:S.browse.path,key:k.key,asin:w.dataset.w,opts:S.opts})})};
$("#fs-"+i).onclick=async()=>{toast("Searching...");try{const r=await api("/api/search?q="+encodeURIComponent($("#fq-"+i).value)+"&author="+encodeURIComponent($("#fa-"+i).value));show(r.results)}catch(e){toast(e.message)}};
$("#fl-"+i).onclick=async()=>{try{const r=await api("/api/asin?asin="+encodeURIComponent($("#fx-"+i).value));show([r.product])}catch(e){toast(e.message)}}}
async function checkGuard(){const b=$("#b-tag");if(!b||!target())return;
try{const d=await api("/api/guard?kind=tag&library="+encodeURIComponent(target())+"&opts="+encodeURIComponent(JSON.stringify(S.opts)));
b.disabled=!d.ok;$("#guard").textContent=d.ok?"Preview matches - write unlocked":"Run a preview with these options first"}catch(e){b.disabled=true}}

/* ---------------- books */
async function pgBooks(){const d=await api("/api/jobs");
const withRows=d.jobs.filter(j=>["tag","report","verify","match","resolve","pick"].includes(j.kind)&&j.status!=="running");
let h='<h2>Books</h2>';if(!withRows.length){$("#main").innerHTML=h+'<div class="card">No results yet - run a Scan or Preview from Libraries.</div>';return}
const id=S.booksJob&&withRows.find(j=>j.id===S.booksJob)?S.booksJob:withRows[0].id;
h+='<div class="card row"><label>Run <select id="bj">'+withRows.map(j=>'<option value="'+j.id+'"'+(j.id===id?" selected":"")+'>'+
esc(j.started+"  "+j.label+"  "+j.library)+'</option>').join("")+'</select></label>'+
'<input type="text" id="bf" placeholder="filter" value="'+esc(S.bf||"")+'"><select id="bs"><option value="">all statuses</option>'+
["updated","ok","review","skipped","unknown","failed","issues"].map(s=>'<option'+(S.bs===s?" selected":"")+'>'+s+'</option>').join("")+'</select></div><div id="btab" class="card tblwrap">Loading...</div>';
$("#main").innerHTML=h;$("#bj").onchange=e=>{S.booksJob=e.target.value;pgBooks()};
const jd=await api("/api/jobs/"+id+"?since=999999999");const rows=(jd.result&&jd.result.rows)||[];
const draw=()=>{const f=(S.bf||"").toLowerCase();const r=rows.filter(x=>(!S.bs||x.status===S.bs)&&
(!f||(x.path+" "+x.title+" "+x.author+" "+x.series).toLowerCase().includes(f)));
$("#btab").innerHTML='<p class="small muted">'+r.length+' of '+rows.length+' book(s)</p><table><tr><th>Status</th><th>Title</th><th>Author</th><th>Series</th><th>ASIN</th><th>Score</th><th>Folder</th><th>Notes</th></tr>'+
r.slice(0,2000).map(x=>'<tr><td>'+st(x.status)+'</td><td>'+esc(x.title)+'</td><td>'+esc(x.author)+'</td><td>'+esc(x.series)+
(x.series_index?" #"+esc(x.series_index):"")+'</td><td class="mono">'+esc(x.asin)+'</td><td>'+esc(x.score)+'</td><td class="small mono">'+esc(x.path)+
'</td><td class="small">'+esc([x.notes,x.issues,x.error].filter(Boolean).join("; "))+'</td></tr>').join("")+'</table>'};
$("#bf").oninput=e=>{S.bf=e.target.value;draw()};$("#bs").onchange=e=>{S.bs=e.target.value;draw()};draw()}

/* ---------------- review */
function candHtml(qid,c){const sel=S.sel[qid]===c.asin;return '<div class="cand'+(sel?" sel":"")+'" data-q="'+qid+'" data-a="'+esc(c.asin)+'" data-t="'+esc(c.title)+'">'+
'<span class="sc">'+(c.score==null?"":esc(c.score))+'</span><div><b>'+esc(c.title)+'</b>'+(c.subtitle?' <span class="muted">- '+esc(c.subtitle)+'</span>':"")+
'<div class="small">'+esc(c.author)+(c.narrator?' &middot; read by '+esc(c.narrator):"")+(c.series?' &middot; '+esc(c.series)+(c.sequence?' #'+esc(c.sequence):""):"")+
(c.release?' &middot; '+esc(c.release):"")+' &middot; <span class="mono">'+esc(c.asin)+'</span></div></div></div>'}
async function pgReview(){const d=await api("/api/queue");const q=d.queue;
const decided=q.filter(x=>x.decision&&x.decision.action!=="skip").length;
let h='<h2>Review queue</h2><div class="card row"><span>'+q.length+' book(s) waiting, '+decided+' decided.</span><span class="spacer"></span>'+
'<button class="primary" id="apply"'+(decided?"":" disabled")+'>Write '+decided+' decided book(s)</button></div>';
if(!q.length)h+='<div class="card">Nothing to review. Books that need a decision appear here after a Write run.</div>';
for(const e of q){const cands=(e.candidates||[]).concat(S.search[e.id]||[]);
h+='<div class="card" id="q-'+e.id+'"><div class="row"><b>'+esc(e.header)+'</b><span class="spacer"></span>'+
(e.decision?'<span class="st updated">'+esc(e.decision.action==="accept"?"accept best":"ASIN "+e.decision.asin)+'</span><button data-act="undo" data-q="'+e.id+'">Undo</button>':"")+'</div>'+
(e.reason?'<p class="small muted">'+esc(e.reason)+'</p>':"")+(e.error?'<p class="note small">'+esc(e.error)+'</p>':"")+
'<div class="grid2"><div class="kv"><div>Folder</div><div class="mono small">'+esc(e.folder)+'</div><div>Files</div><div class="small">'+
e.files.slice(0,8).map(esc).join("<br>")+(e.file_count>8?"<br>... and "+(e.file_count-8)+" more":"")+'</div><div>Tags now</div><div class="small">'+
esc(e.tags.album)+' / '+esc(e.tags.artist)+'</div><div>Best guess</div><div class="small">'+esc(e.best.title)+' / '+esc(e.best.author)+
(e.best.asin?' <span class="mono">'+esc(e.best.asin)+'</span>':"")+(e.score!=null?' ('+esc(e.score)+'%)':"")+'</div></div><div>'+
(cands.length?cands.map(c=>candHtml(e.id,c)).join(""):'<p class="small muted">No Audible candidates'+(e.lookup_error?': '+esc(e.lookup_error):"")+'.</p>')+
'</div></div><div class="row" style="margin-top:8px"><input type="text" placeholder="search title" data-sq="'+e.id+'" value="'+esc(e.hint.title)+'">'+
'<input type="text" placeholder="author" data-sa="'+e.id+'" value="'+esc(e.hint.author)+'"><button data-act="search" data-q="'+e.id+'">Search Audible</button>'+
'<input type="text" placeholder="ASIN or audible URL" data-asin="'+e.id+'" size="16"><button data-act="asin" data-q="'+e.id+'">Look up</button></div>'+
'<div class="row" style="margin-top:8px"><button class="primary" data-act="use" data-q="'+e.id+'">Use selected</button>'+
(e.best.title?'<button data-act="accept" data-q="'+e.id+'">Accept best guess</button>':"")+
'<button class="danger" data-act="skip" data-q="'+e.id+'">Skip (leave untouched)</button></div></div>'}
$("#main").innerHTML=h;
const ap=$("#apply");if(ap)ap.onclick=async()=>{try{const r=await api("/api/apply",{});location.hash="#jobs/"+r.job.id}catch(e){toast(e.message)}};
document.querySelectorAll(".cand").forEach(c=>c.onclick=()=>{S.sel[c.dataset.q]=c.dataset.a;S.selT=S.selT||{};S.selT[c.dataset.q]=c.dataset.t;
document.querySelectorAll('.cand[data-q="'+c.dataset.q+'"]').forEach(x=>x.classList.toggle("sel",x===c))});
document.querySelectorAll("[data-act]").forEach(b=>b.onclick=()=>reviewAct(b.dataset.act,b.dataset.q))}
async function reviewAct(act,id){try{
if(act==="search"){const qv=document.querySelector('[data-sq="'+id+'"]').value,av=document.querySelector('[data-sa="'+id+'"]').value;
toast("Searching...");const r=await api("/api/search?q="+encodeURIComponent(qv)+"&author="+encodeURIComponent(av));
S.search[id]=r.results;if(!r.results.length)toast("No results");return pgReview()}
if(act==="asin"){const v=document.querySelector('[data-asin="'+id+'"]').value;const r=await api("/api/asin?asin="+encodeURIComponent(v));
S.search[id]=[r.product].concat(S.search[id]||[]);S.sel[id]=r.product.asin;return pgReview()}
if(act==="use"){if(!S.sel[id])return toast("Pick a candidate first");
await api("/api/queue/"+id,{action:"asin",asin:S.sel[id],title:(S.selT||{})[id]||""})}
else await api("/api/queue/"+id,{action:act});
refreshStatus();pgReview()}catch(e){toast(e.message)}}

/* ---------------- jobs */
async function pgJobs(){const id=(location.hash.split("/")[1])||"";
if(id)return jobDetail(id);const d=await api("/api/jobs");
$("#main").innerHTML='<h2>Jobs</h2><div class="card tblwrap"><table><tr><th>Started</th><th>Job</th><th>Target</th><th>Status</th><th>Review</th></tr>'+
d.jobs.map(j=>'<tr><td class="small">'+esc(j.started)+'</td><td><a href="#jobs/'+esc(j.id)+'">'+esc(j.label)+'</a></td><td class="small mono">'+
esc(j.library)+'</td><td>'+st(j.status)+'</td><td>'+(j.review||"")+'</td></tr>').join("")+'</table>'+(d.jobs.length?"":"<p class='muted'>No jobs yet.</p>")+'</div>'}
async function jobDetail(id){if(S.jobId!==id){S.jobId=id;S.since=0}
$("#main").innerHTML='<h2 id="jt">Job</h2><div class="card"><div class="row" id="jh"></div></div><div class="card" id="jsum" style="display:none"></div>'+
'<div class="card"><pre class="log" id="jl"></pre></div>';S.since=0;await poll()}
async function poll(){clearTimeout(S.timer);if(page()!=="jobs"||!S.jobId)return;
let d;try{d=await api("/api/jobs/"+S.jobId+"?since="+S.since)}catch(e){$("#jl").textContent=e.message;return}
const j=d.job,l=$("#jl");if(!l)return;const atEnd=l.scrollTop+l.clientHeight>=l.scrollHeight-20;
l.textContent+=d.lines.join("\n")+(d.lines.length?"\n":"");S.since=d.next;if(atEnd)l.scrollTop=l.scrollHeight;
$("#jt").textContent=j.label;$("#jh").innerHTML=st(j.status)+'<span class="small mono">'+esc(j.library)+'</span><span class="small muted">'+esc(j.started)+
(j.ended?" - "+esc(j.ended):"")+'</span><span class="spacer"></span>'+(j.status==="running"?'<button class="danger" id="cancel">Cancel</button>':"")+
(j.status!=="running"&&j.dry_run&&["tag","organize","rename","convert","rollback"].includes(j.kind)?'<span class="small muted">Preview finished - the matching Write is now unlocked.</span>':"");
const c=$("#cancel");if(c)c.onclick=async()=>{await api("/api/cancel",{});toast("Cancel requested")};
if(j.status!=="running"){const s=j.summary||{},rv=d.review||[];const box=$("#jsum");
const keys=Object.keys(s).filter(k=>k.startsWith("books_")&&s[k]);
if(keys.length||rv.length){box.style.display="";box.innerHTML='<div class="row">'+keys.map(k=>'<span class="st">'+esc(k.slice(6).replace(/_/g," "))+": "+s[k]+'</span>').join("")+'</div>'+
(rv.length?'<h3 style="margin-top:10px">'+(j.dry_run?"Would need review":"Sent to review")+' ('+rv.length+')</h3><ul class="small">'+
rv.map(e=>'<li><b>'+esc(e.header)+'</b> - '+esc(e.files[0])+' <span class="muted">('+esc(e.folder)+')</span></li>').join("")+'</ul>'+
(j.dry_run?"":'<a href="#review">Open the review queue</a>'):"")+(j.conflicts?'<p class="note small">Conflicts were found - see the plan above.</p>':"")}
refreshStatus();return}
S.timer=setTimeout(poll,1000)}

/* ---------------- organize */
async function pgOrganize(){if(!S.path)S.path=loadPath();
let b;try{b=await api("/api/browse?path="+encodeURIComponent(S.path||""))}catch(e){$("#main").innerHTML='<h2>Organize / Rename</h2><div class="card">'+esc(e.message)+'</div>';return}
S.path=b.path;S.lib=b.root;
let h='<h2>Organize / Rename</h2><div class="card"><div class="small muted">Target (pick another folder in <a href="#libraries">Libraries</a>)</div>'+
'<div class="crumbs" style="margin:6px 0">'+crumbsHtml(b.crumbs)+'</div><p class="small muted">The templates live in Settings (organize_template, rename_template). A preview logs the full plan; '+
'if two books would land on the same destination you can write the clean ones only, or abort.</p></div>';
for(const k of ["organize","rename"])h+='<div class="card"><h3>'+(k==="organize"?"Organize folders (Author/Series/Book)":"Rename track files")+'</h3>'+
(k==="organize"?'<label class="chk" style="margin-bottom:8px"><input type="checkbox" id="oconv"'+(S.oconv?" checked":"")+'>Convert .mp4 to .m4b first (Plex treats .mp4 as video)</label>':"")+'<div class="row">'+
'<button data-k="'+k+'" data-m="prev" class="primary">Preview '+k+'</button><button data-k="'+k+'" data-m="abort" disabled>Write (abort on any conflict)</button>'+
'<button data-k="'+k+'" data-m="clean" disabled>Write clean ones only</button><span class="small muted" id="g-'+k+'"></span></div></div>';
$("#main").innerHTML=h;
document.querySelectorAll("[data-go]").forEach(a=>a.onclick=e=>{e.preventDefault();S.path=a.dataset.go;savePath();pgOrganize()});
document.querySelectorAll("[data-k]").forEach(x=>x.onclick=()=>{const k=x.dataset.k,m=x.dataset.m;
const cv=k==="organize"&&!!S.oconv;
if(m==="prev")return run({kind:k,library:target(),dry_run:true,convert:cv});if(confirm(k+" "+target()+" now?"))run({kind:k,library:target(),dry_run:false,on_conflict:m,convert:cv})});
$("#oconv").onchange=e=>{S.oconv=e.target.checked;og()};og()}
async function og(){for(const k of ["organize","rename"]){try{const d=await api("/api/guard?kind="+k+"&library="+encodeURIComponent(target())+(k==="organize"&&S.oconv?"&convert=1":""));
document.querySelectorAll('[data-k="'+k+'"]:not([data-m="prev"])').forEach(b=>b.disabled=!d.ok);
$("#g-"+k).textContent=d.ok?"Preview done - write unlocked":"Preview first"}catch(e){}}}

/* ---------------- rollback */
async function pgRollback(){const d=await api("/api/snapshots");
$("#main").innerHTML='<h2>Rollback</h2><div class="card"><p class="small muted">Every write run takes a snapshot of the tags it changed. Restoring puts those tags back. '+
'Preview a rollback first; that unlocks Restore for that snapshot.</p>'+ctimeNote()+'</div><div class="card tblwrap"><table><tr><th>Snapshot</th><th>Files</th><th>State</th><th></th></tr>'+
d.snapshots.map(s=>'<tr><td class="mono">'+esc(s.name)+'</td><td>'+esc(s.files)+'</td><td>'+(s.complete?"complete":"<span class='st review'>interrupted run</span>")+
'</td><td><button data-s="'+esc(s.name)+'" data-d="1">Preview</button> <button class="danger" data-s="'+esc(s.name)+'" data-d="0">Restore</button></td></tr>').join("")+
'</table>'+(d.snapshots.length?"":"<p class='muted'>No snapshots yet.</p>")+'</div>';
document.querySelectorAll("[data-s]").forEach(b=>b.onclick=()=>{const dry=b.dataset.d==="1";
if(!dry&&!confirm("Restore tags from "+b.dataset.s+"?"))return;run({kind:"rollback",snapshot:b.dataset.s,dry_run:dry})})}

/* ---------------- settings */
async function pgSettings(){const d=await api("/api/config");const v=d.values,df=d.defaults;
let h='<h2>Settings</h2><div class="card"><p class="small muted">Saved to <code>'+esc(d.path)+'</code>. The CLI reads the same file. '+
'Changing a setting re-locks Write until you preview again.</p>'+ctimeNote()+'</div><div class="card"><div class="set">';
for(const k of Object.keys(df)){const dv=df[k],cv=v[k];let inp;
if(typeof dv==="boolean")inp='<input type="checkbox" data-k="'+k+'"'+(cv?" checked":"")+'>';
else if(typeof dv==="number")inp='<input type="number" step="any" data-k="'+k+'" value="'+esc(cv)+'">';
else if(Array.isArray(dv)||Array.isArray(cv))inp='<input type="text" data-k="'+k+'" data-list="1" value="'+esc((cv||[]).join?cv.join(", "):cv)+'">';
else inp='<input type="'+(k.indexOf("api_key")>=0?"password":"text")+'" data-k="'+k+'" value="'+esc(cv)+'">';
h+='<label class="mono" for="s-'+k+'">'+esc(k)+'</label><div>'+inp.replace("data-k=","id=\"s-"+k+"\" data-k=")+'</div>'}
h+='</div><div class="row" style="margin-top:14px"><button class="primary" id="save">Save settings</button></div></div>';
$("#main").innerHTML=h;$("#save").onclick=async()=>{const out={};document.querySelectorAll("[data-k]").forEach(i=>{
out[i.dataset.k]=i.type==="checkbox"?i.checked:(i.type==="number"?Number(i.value):(i.dataset.list?i.value.split(",").map(x=>x.trim()).filter(Boolean):i.value))});
try{await api("/api/config",{values:out});toast("Saved")}catch(e){toast(e.message)}}}

const ROUTES={libraries:pgLibraries,books:pgBooks,review:pgReview,jobs:pgJobs,organize:pgOrganize,rollback:pgRollback,settings:pgSettings};
async function route(){renderNav();clearTimeout(S.timer);if(page()!=="jobs")S.jobId=null;
try{await (ROUTES[page()]||pgLibraries)()}catch(e){if(e.message!=="login")$("#main").innerHTML='<div class="card">'+esc(e.message)+'</div>'}}
window.onhashchange=route;refreshStatus().then(route);
</script></body></html>"""


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    cfg = load_config(args.config)
    if args.workers:
        cfg["workers"] = max(1, args.workers)
    if args.no_network:
        cfg["network"] = False
    apply_overrides(cfg, getattr(args, "option", None))
    if getattr(args, "debug_data", False):
        cfg["debug_data"] = True
        args.verbose = True
    if getattr(args, "providers", None):
        cfg["provider_order"] = [x.strip() for x in args.providers.split(",") if x.strip()]
    _SERIES_STYLE[0] = str(cfg.get("series_frames") or "both")
    setup_logging(cfg, args.verbose, args.quiet)

    # serve writes its own default config (libraries come from ABT_LIBRARY_ROOTS)
    if not args.config and CONFIG_SOURCE.startswith("built-in") and args.command != "serve":
        lib = getattr(args, "library", None) or cfg["library"] or ""
        created = write_default_config(lib)
        if created:
            log.warning("No config file found - wrote defaults to %s", created)
            log.warning("Edit that file (especially 'library') and it will be picked "
                        "up automatically on the next run.")
    log.debug("config: %s", {k: v for k, v in cfg.items() if k != "google_api_key"})
    if not HAVE_RAPIDFUZZ:
        log.debug("rapidfuzz not installed - using difflib for matching")

    if args.command == "menu":
        return run_menu()

    if args.command == "fields":
        return do_fields()

    if args.command == "serve":
        return do_serve(args, cfg)

    if args.command == "get-ffmpeg":
        return do_get_ffmpeg(cfg)

    if args.command == "build":
        return do_build()

    if args.command == "search":
        return do_search(cfg, args.title, args.author, args.raw)

    if args.command == "inspect":
        return do_inspect(Path(args.target).expanduser(), args.limit,
                          raw=not args.parsed_only)

    if args.command == "rollback":
        if args.list:
            return list_snapshots(cfg)
        failed = do_rollback(cfg, args.snapshot, args.dry_run)
        return 1 if failed else 0

    if args.command == "doctor" and args.find_json:
        lib = args.library or cfg["library"]
        return do_find_json(cfg, Path(lib).expanduser() if lib else None,
                            getattr(args, "scan", None))

    root = resolve_library(args, cfg)
    books = scan_library(root, cfg)
    if ONLY_BOOKS is not None:
        books = [b for b in books if book_key(b) in ONLY_BOOKS]
    if not books:
        log.warning("no audio files found under %s", root)
        return 0

    if args.command == "doctor":
        return do_doctor(root, cfg, books, args.limit)

    if getattr(args, "abs", False):
        for k in ("write_opf", "write_desc_txt", "write_reader_txt", "write_cover_file"):
            cfg[k] = True
    cover_mode = cover_mode_from_args(args)
    if cover_mode == "auto" and cfg.get("cover_mode") in COVER_MODES:
        cover_mode = str(cfg["cover_mode"])
    fields_raw = getattr(args, "overwrite_fields", None) or cfg.get("overwrite_fields") or ""
    opts = Options(
        dry_run=getattr(args, "dry_run", False),
        force=getattr(args, "force", False) or bool(cfg["overwrite"]),
        plex=getattr(args, "plex", False) or bool(cfg["plex"]),
        cover_mode=cover_mode,
        no_backup=getattr(args, "no_backup", False) or bool(cfg["no_backup"]),
        write_cover_file=(getattr(args, "write_cover_file", False)
                          or bool(cfg["write_cover_file"])),
        only_missing=getattr(args, "only_missing", False) or bool(cfg["only_missing"]),
        renumber=getattr(args, "renumber", False) or bool(cfg["renumber"]),
        ask_asin=(getattr(args, "ask_asin", False) or getattr(args, "manual", False)
                  or bool(cfg["ask_asin"]) or bool(cfg["manual"])),
        # manual-mode comes from the --manual flag or the config's manual key,
        # BUT an explicit --ask-asin on the command line means "ask only when
        # needed", so it clears a stale config manual=true rather than turning
        # every book into a prompt.
        manual=(getattr(args, "manual", False)
                or (bool(cfg["manual"]) and not getattr(args, "ask_asin", False))),
        chapter_titles=(getattr(args, "chapter_titles", False)
                        or bool(cfg["chapter_titles"])),
        force_fields=tuple(x.strip() for x in str(fields_raw).split(",") if x.strip()),
        preserve_mtime=(bool(cfg["preserve_mtime"])
                        and not getattr(args, "no_preserve_mtime", False)),
        non_interactive=getattr(args, "yes", False),
        ask_below=float(cfg["ask_below"]),
        chooser=WEB_CHOOSER,
    )
    if opts.ask_asin and opts.non_interactive and opts.chooser is None:
        log.info("--yes overrides --ask-asin/--manual: no prompts will be shown")
    if opts.ask_asin and not opts.non_interactive and cfg["workers"] != 1:
        log.info("--ask-asin: running single-threaded so prompts stay readable")
        cfg["workers"] = 1
    if opts.force_fields and "author" in opts.force_fields \
            and "albumartist" not in opts.force_fields:
        log.warning("--overwrite-fields lists 'author' (Artist / TPE1) but not "
                    "'albumartist' (Album Artist / TPE2) - the Album Artist tag "
                    "will keep its current value. Add albumartist to replace it.")
    if opts.force_fields and "title" in opts.force_fields \
            and "album" not in opts.force_fields:
        log.debug("'title' and 'album' write the same tag; listing either is enough")

    if opts.force and opts.force_fields:
        log.warning("--force overwrites EVERY field, so --overwrite-fields "
                    "(%s) has no effect. Drop --force / 'overwrite: false' "
                    "to limit writes to just those fields.",
                    ", ".join(opts.force_fields))

    template = str(cfg.get("chapter_title_template") or "")
    if template and not re.search(r"\{track2?\}", template):
        log.warning("chapter_title_template %r has no {track} or {track2}, so every "
                    "file in a book would get the same title", template)

    order = cfg["provider_order"]
    if "existing" not in order:
        log.warning("provider_order has no 'existing': tags already in your files "
                    "are ignored, so anything the other providers do not supply "
                    "stays empty and is left unchanged on disk")
    if "folder" not in order:
        log.warning("provider_order has no 'folder': books that match no provider "
                    "cannot fall back to the directory layout")

    providers = build_providers(cfg)
    backup = Backup(cfg, enabled=not opts.no_backup and not opts.dry_run)
    started = time.monotonic()

    if args.command in ("tag", "cover", "normalize", "match"):
        if args.command == "cover":
            opts.cover_mode = "replace" if getattr(args, "replace_cover", False) else "auto"
        if args.command == "normalize":
            cfg = dict(cfg, provider_order=["existing", "folder"])
            providers = {}
        if args.command == "match":
            opts.dry_run = True
        # Split siblings (several books in one folder) are ambiguous by nature -
        # shared folder, often shared or wrong tags - so always confirm them
        # when prompting is available, never silently auto-tag.
        from collections import Counter as _Counter
        _folder_counts = _Counter(b.path.resolve() for b in books)
        for _b in books:
            if _b.from_split or _folder_counts[_b.path.resolve()] > 1:
                _b.from_split = True
                _b.confirm_always = True
        try:
            books = run_parallel(books, lambda b: tag_book(b, cfg, providers, opts, backup),
                                 cfg["workers"])
        except Interrupted as stop:
            snap = backup.flush()
            done = len(stop.done)
            log.warning("INTERRUPTED after %d book(s) - stopping cleanly", done)
            print("")
            print(f"  Interrupted after {done} book(s).")
            if snap:
                print(f"  Every change made so far is recorded in {snap.parent}")
                print(f"  Undo them with:  {PROGRAM} rollback {snap.parent.name}")
            elif opts.dry_run:
                print("  Dry run - nothing was written.")
            elif opts.no_backup:
                print("  No backup was taken (--no-backup), so there is nothing to undo.")
            return 130
        backup.flush()
    elif args.command == "verify":
        def _verify(b: Book) -> Book:
            b.existing = read_book_tags(b)
            b.final = b.existing
            b.issues = verify_book(b)
            b.status = _verify_status(b)
            return b
        books = run_parallel(books, _verify, cfg["workers"])
    elif args.command == "report":
        def _inventory(b: Book) -> Book:
            b.existing = read_book_tags(b)
            b.final = b.existing
            b.status = "ok"
            return b
        books = run_parallel(books, _inventory, cfg["workers"])
    elif args.command == "convert":
        try:
            done, skipped, failed = do_convert([f for b in books for f in b.files], cfg,
                                               opts.dry_run, backup,
                                               non_interactive=opts.non_interactive,
                                               get_ffmpeg_now=getattr(args, "get_ffmpeg", False))
        except Interrupted:
            snap = backup.flush()
            log.warning("INTERRUPTED - stopping cleanly")
            if snap:
                print(f"  Undo what was converted with:  {PROGRAM} rollback {snap.parent.name}")
            return 130
        snap = backup.flush()
        if snap:
            print(f"  Undo with:  {PROGRAM} rollback {snap.parent.name}")
        return 1 if failed else 0
    elif args.command == "organize":
        if getattr(args, "convert", False):
            try:
                do_convert([f for b in books for f in b.files], cfg, opts.dry_run, backup,
                           non_interactive=opts.non_interactive)
            except Interrupted:
                backup.flush()
                return 130
            backup.flush()
            if not opts.dry_run:       # file names changed: look again
                books = scan_library(root, cfg)
                if ONLY_BOOKS is not None:
                    books = [b for b in books if book_key(b) in ONLY_BOOKS]
        def _prep(b: Book) -> Book:
            b.existing = read_book_tags(b)
            b.final = resolve_metadata(b, cfg, providers, opts)
            return b
        books = run_parallel(books, _prep, cfg["workers"])
        moved = do_organize(books, root, cfg, opts.dry_run,
                             non_interactive=opts.non_interactive,
                             on_conflict=getattr(args, "on_conflict", "ask"))
        return 0
    elif args.command == "rename":
        def _prep2(b: Book) -> Book:
            b.existing = read_book_tags(b)
            b.final = resolve_metadata(b, cfg, providers, opts)
            return b
        books = run_parallel(books, _prep2, cfg["workers"])
        renamed = do_rename(books, cfg, opts.dry_run,
                            non_interactive=opts.non_interactive,
                            on_conflict=getattr(args, "on_conflict", "ask"))
        log.info("rename: %d file(s) %s", renamed, "planned" if opts.dry_run else "renamed")
        return 0

    if args.command in ("tag", "verify", "match"):
        for b in books:
            if not b.issues:
                b.issues = verify_book(b)

    dupes = find_duplicates(books)
    summary = build_summary(books, dupes)
    LAST_RUN.clear()
    LAST_RUN.update(command=args.command, library=str(root), dry_run=opts.dry_run,
                    summary=summary,
                    rows=[dict(r, key=book_key(b)) for b, r in zip(books, rows_for(books))])
    fmts = getattr(args, "report", "none")
    if fmts and fmts.lower() != "none":
        write_reports(books, dupes, cfg, [f.strip() for f in fmts.split(",") if f.strip()])

    elapsed = time.monotonic() - started
    print(f"\n{PROGRAM} {__version__} - {args.command}"
          f"{' (dry run)' if opts.dry_run else ''}")
    for k in ("books_processed", "books_updated", "books_ok", "books_skipped",
              "books_issues", "books_unknown", "books_failed", "books_with_issues",
              "books_with_notes", "books_below_100_match", "duplicate_groups"):
        print(f"  {k.replace('_', ' '):<20} {summary.get(k, 0)}")
        if k == "books_failed" and summary.get("books_review"):
            print(f"  {'books review':<20} {summary['books_review']}")
    print(f"  {'elapsed':<20} {elapsed:.1f}s")
    return 1 if summary["books_failed"] else 0


if __name__ == "__main__":
    try:
        if len(sys.argv) == 1:          # launched with no arguments -> menu
            sys.exit(run_menu())
        sys.exit(main())
    except KeyboardInterrupt:
        sys.stderr.write("\ninterrupted\n")
        sys.exit(130)
    except Interrupted:
        sys.stderr.write("\ninterrupted\n")
        sys.exit(130)
