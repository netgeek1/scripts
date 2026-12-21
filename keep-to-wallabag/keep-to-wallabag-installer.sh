#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
keep-to-wallabag.py - Import the links saved in Google Keep (Google Takeout export)
into a wallabag v2 server, flag the pages wallabag could not fetch, and build a
fix-up page so they can be re-saved with the Wallabagger browser extension.

Author:   netgeek1 & Claude (Anthropic)
Version:  1.0.1
License:  MIT
Requires: Python 3.8+ (standard library only)

Commands:
  init-config   write a template keep-to-wallabag.ini
  scan          parse the Takeout export and report what would be imported (no API calls)
  import        push links to wallabag, tag failures, write fixup.html
  check         re-check imported entries, add/remove the failure tag, rewrite fixup.html
  fixup         rewrite fixup.html / failed.csv from the local state file (no API calls)

Run "keep-to-wallabag.py <command> -h" for options.
"""

import argparse
import configparser
import csv
import datetime as dt
import getpass
import html
import json
import logging
import logging.handlers
import os
import re
import shutil
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path

__version__ = "1.0.1"
__author__ = "netgeek1 & Claude (Anthropic)"

DEFAULT_WORKDIR = "keep-to-wallabag-data"
DEFAULT_CONFIG = "keep-to-wallabag.ini"
DEFAULT_BASE_TAG = "keep-import"
DEFAULT_FAIL_TAG = "keep-import-failed"
DEFAULT_MIN_CHARS = 300
DEFAULT_DELAY = 1.5
DISK_WARN_PCT = 10.0
STATE_BACKUPS_KEEP = 5
USER_AGENT = "keep-to-wallabag/%s" % __version__

# Text wallabag puts in an entry when its server-side fetch failed (lower-cased match)
FAIL_MARKERS = (
    "wallabag can't retrieve contents for this article",
    "wallabag can&#039;t retrieve contents for this article",
    "wallabag can&#39;t retrieve contents for this article",
)

TRACKING_PARAMS = re.compile(
    r"^(utm_[a-z]+|fbclid|gclid|dclid|msclkid|mc_cid|mc_eid|igshid|yclid|_hsenc|_hsmi|ref_src)$",
    re.I,
)
URL_RE = re.compile(r"""(?:https?://|(?<![\w/@.])www\.)[^\s<>"'`\]\[{}|\\^]+""", re.I)
TRAIL_PUNCT = ".,;:!?)'\"*>"

log = logging.getLogger("keep-to-wallabag")


# --------------------------------------------------------------------------- utils

def now_iso():
    return dt.datetime.now().replace(microsecond=0).isoformat()


def strip_html(s):
    s = re.sub(r"(?is)<(script|style)\b.*?</\1>", " ", s or "")
    s = re.sub(r"(?s)<[^>]+>", " ", s)
    s = html.unescape(s)
    return re.sub(r"\s+", " ", s).strip()


def safe_filename(name, maxlen=80):
    name = re.sub(r"[^\w .-]+", "", name, flags=re.UNICODE).strip(" .")
    name = re.sub(r"\s+", " ", name)
    return (name[:maxlen].rstrip(" .") or "untitled")


def atomic_write_text(path, text):
    path = Path(path)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(text, encoding="utf-8")
    os.replace(str(tmp), str(path))


def setup_logging(workdir, verbose):
    workdir.mkdir(parents=True, exist_ok=True)
    log.setLevel(logging.DEBUG)
    log.handlers.clear()
    fh = logging.handlers.RotatingFileHandler(
        str(workdir / "keep-to-wallabag.log"), maxBytes=2 * 1024 * 1024,
        backupCount=3, encoding="utf-8")
    fh.setFormatter(logging.Formatter("%(asctime)s %(levelname)-7s %(message)s"))
    fh.setLevel(logging.DEBUG)
    ch = logging.StreamHandler(sys.stdout)
    ch.setFormatter(logging.Formatter("%(message)s"))
    ch.setLevel(logging.DEBUG if verbose else logging.INFO)
    log.addHandler(fh)
    log.addHandler(ch)


# --------------------------------------------------------------------- disk check

def cleanup_candidates(workdir):
    """Files this tool created that are safe to delete."""
    groups = {
        "rotated logs": sorted(workdir.glob("keep-to-wallabag.log.*")),
        "state backups": sorted(workdir.glob("state.json.bak-*")),
        "exported text notes": sorted((workdir / "text-notes").glob("*.md"))
        if (workdir / "text-notes").is_dir() else [],
    }
    return {k: v for k, v in groups.items() if v}


def disk_check(workdir, interactive=True):
    """Warn when free space on the work directory's filesystem is <= 10%."""
    target = workdir if workdir.exists() else workdir.resolve().parent
    while not target.exists():
        target = target.parent
    usage = shutil.disk_usage(str(target))
    pct = usage.free * 100.0 / usage.total if usage.total else 100.0
    if pct > DISK_WARN_PCT:
        return True
    bar = "!" * 72
    print(bar)
    print("!!  LOW DISK SPACE: %.1f%% free (%.2f GB of %.2f GB) on %s"
          % (pct, usage.free / 1e9, usage.total / 1e9, target))
    print("!!  Threshold is %.0f%%. Free some space before a large import." % DISK_WARN_PCT)
    print(bar)
    cands = cleanup_candidates(workdir) if workdir.exists() else {}
    if not (interactive and sys.stdin.isatty()):
        if cands:
            print("Cleanup candidates in %s: %s" % (workdir, ", ".join(
                "%s (%d)" % (k, len(v)) for k, v in cands.items())))
        return True
    while True:
        cands = cleanup_candidates(workdir) if workdir.exists() else {}
        keys = list(cands)
        print("\nCleanup options:")
        for i, k in enumerate(keys, 1):
            size = sum(f.stat().st_size for f in cands[k]) / 1e6
            print("  %d) Delete %s (%d files, %.1f MB)" % (i, k, len(cands[k]), size))
        print("  c) Continue anyway")
        print("  q) Quit")
        choice = input("Choice: ").strip().lower()
        if choice == "c":
            return True
        if choice == "q":
            return False
        if choice.isdigit() and 1 <= int(choice) <= len(keys):
            for f in cands[keys[int(choice) - 1]]:
                try:
                    f.unlink()
                except OSError as e:
                    print("  could not delete %s: %s" % (f, e))
            print("  deleted %s" % keys[int(choice) - 1])


# ------------------------------------------------------------------ Keep parsing

def clean_url(raw):
    u = raw.strip().rstrip(TRAIL_PUNCT)
    # balance a trailing ')' that belongs to the URL (e.g. wikipedia links)
    if raw.strip().endswith(")") and u.count("(") > u.count(")"):
        u += ")"
    if u.lower().startswith("www."):
        u = "https://" + u
    try:
        p = urllib.parse.urlsplit(u)
    except ValueError:
        return None
    if p.scheme.lower() not in ("http", "https") or not p.netloc or "." not in p.netloc:
        return None
    query = [(k, v) for k, v in urllib.parse.parse_qsl(p.query, keep_blank_values=True)
             if not TRACKING_PARAMS.match(k)]
    return urllib.parse.urlunsplit((p.scheme.lower(), p.netloc.lower(), p.path or "/",
                                    urllib.parse.urlencode(query, doseq=True), ""))


def url_key(url):
    """Dedupe key: no scheme, no leading www., no trailing slash."""
    p = urllib.parse.urlsplit(url)
    host = p.netloc[4:] if p.netloc.startswith("www.") else p.netloc
    path = p.path.rstrip("/") or "/"
    return host + path + ("?" + p.query if p.query else "")


def is_keep_note(obj):
    return isinstance(obj, dict) and (
        "userEditedTimestampUsec" in obj or "isTrashed" in obj or "textContent" in obj
        or "listContent" in obj)


def iter_json_blobs(inputs):
    """Yield (source_name, bytes) for every candidate Keep note JSON."""
    for inp in inputs:
        p = Path(inp).expanduser()
        if not p.exists():
            log.warning("Input not found: %s", p)
            continue
        if p.is_file() and p.suffix.lower() == ".zip":
            with zipfile.ZipFile(str(p)) as z:
                for name in z.namelist():
                    parts = [x.lower() for x in name.replace("\\", "/").split("/")]
                    if name.lower().endswith(".json") and "keep" in parts:
                        yield "%s:%s" % (p.name, name), z.read(name)
        elif p.is_file() and p.suffix.lower() == ".json":
            yield str(p), p.read_bytes()
        elif p.is_dir():
            keep_dirs = [d for d in p.rglob("*") if d.is_dir() and d.name.lower() == "keep"]
            roots = keep_dirs or [p]
            for root in roots:
                for f in sorted(root.rglob("*.json")):
                    yield str(f), f.read_bytes()


def note_text(note):
    parts = []
    if note.get("textContent"):
        parts.append(note["textContent"])
    for item in note.get("listContent") or []:
        parts.append(item.get("text", ""))
    return "\n".join(parts)


def parse_takeout(inputs, include_trashed=False):
    """Return (links: dict key->link, text_notes: list, stats: dict)."""
    links, text_notes = {}, []
    stats = {"files": 0, "notes": 0, "trashed_skipped": 0, "bad_json": 0,
             "notes_with_links": 0, "text_only_notes": 0, "raw_links": 0}
    for src, blob in iter_json_blobs(inputs):
        stats["files"] += 1
        try:
            note = json.loads(blob.decode("utf-8-sig"))
        except (ValueError, UnicodeDecodeError):
            stats["bad_json"] += 1
            log.debug("Skipping unreadable JSON: %s", src)
            continue
        if not is_keep_note(note):
            continue
        stats["notes"] += 1
        if note.get("isTrashed") and not include_trashed:
            stats["trashed_skipped"] += 1
            continue
        labels = [l.get("name", "").strip() for l in note.get("labels") or [] if l.get("name")]
        found = []  # (url, title)
        for ann in note.get("annotations") or []:
            if ann.get("url"):
                found.append((ann["url"], ann.get("title") or ""))
        text = note_text(note)
        for m in URL_RE.finditer(text + "\n" + (note.get("title") or "")):
            found.append((m.group(0), ""))
        seen_here = set()
        for raw, title in found:
            url = clean_url(raw)
            if not url:
                continue
            key = url_key(url)
            if key in seen_here:
                continue
            seen_here.add(key)
            stats["raw_links"] += 1
            ent = links.get(key)
            if ent is None:
                ent = links[key] = {"url": url, "title": title or "", "labels": [],
                                    "pinned": False, "all_archived": True, "sources": []}
            if title and not ent["title"]:
                ent["title"] = title
            for l in labels:
                if l not in ent["labels"]:
                    ent["labels"].append(l)
            ent["pinned"] = ent["pinned"] or bool(note.get("isPinned"))
            ent["all_archived"] = ent["all_archived"] and bool(note.get("isArchived"))
            ent["sources"].append(Path(src.split(":")[-1]).name)
        if seen_here:
            stats["notes_with_links"] += 1
        elif text.strip() or (note.get("title") or "").strip():
            stats["text_only_notes"] += 1
            text_notes.append({"title": note.get("title") or "", "note": note,
                               "labels": labels, "source": src})
    stats["unique_links"] = len(links)
    return links, text_notes, stats


def export_text_notes(text_notes, outdir):
    outdir.mkdir(parents=True, exist_ok=True)
    used = set()
    for tn in text_notes:
        note = tn["note"]
        base = safe_filename(tn["title"] or Path(tn["source"].split(":")[-1]).stem)
        name, n = base, 2
        while name.lower() in used:
            name, n = "%s (%d)" % (base, n), n + 1
        used.add(name.lower())
        ts = note.get("userEditedTimestampUsec") or note.get("createdTimestampUsec")
        lines = ["# " + (tn["title"] or base), ""]
        if tn["labels"]:
            lines.append("Labels: " + ", ".join(tn["labels"]))
        if ts:
            lines.append("Edited: " + dt.datetime.fromtimestamp(int(ts) / 1e6).isoformat(" ", "minutes"))
        lines.append("Source: " + tn["source"])
        lines.append("")
        if note.get("textContent"):
            lines.append(note["textContent"])
        for item in note.get("listContent") or []:
            lines.append("- [%s] %s" % ("x" if item.get("isChecked") else " ", item.get("text", "")))
        (outdir / (name + ".md")).write_text("\n".join(lines) + "\n", encoding="utf-8")
    return len(text_notes)


# ---------------------------------------------------------------------- config

def load_settings(args):
    cfg = configparser.ConfigParser()
    cfg_path = Path(args.config).expanduser()
    if cfg_path.exists():
        cfg.read(str(cfg_path), encoding="utf-8")
    sect = cfg["wallabag"] if cfg.has_section("wallabag") else {}

    def pick(name, env, prompt=None, secret=False):
        val = getattr(args, name, None) or os.environ.get(env) or sect.get(name)
        if not val and prompt:
            if not sys.stdin.isatty():
                raise SystemExit("Missing setting '%s' (set %s or add it to %s)" % (name, env, cfg_path))
            val = getpass.getpass(prompt) if secret else input(prompt).strip()
        return val

    s = {
        "url": pick("url", "WALLABAG_URL", "wallabag URL (e.g. https://wallabag.example.net): "),
        "client_id": pick("client_id", "WALLABAG_CLIENT_ID", "API client ID: "),
        "client_secret": pick("client_secret", "WALLABAG_CLIENT_SECRET", "API client secret: ", True),
        "username": pick("username", "WALLABAG_USERNAME", "wallabag username: "),
        "password": pick("password", "WALLABAG_PASSWORD", "wallabag password: ", True),
    }
    s["url"] = s["url"].rstrip("/")
    s["insecure"] = bool(args.insecure) or str(sect.get("insecure", "")).lower() in ("1", "yes", "true")
    return s


def cmd_init_config(args):
    path = Path(args.config).expanduser()
    if path.exists() and not args.force:
        raise SystemExit("%s already exists (use --force to overwrite)" % path)
    path.write_text(
        "; keep-to-wallabag.py configuration\n"
        "; Author: %s\n"
        "; Create the API client in wallabag: Developer > Create a new client.\n"
        "; Leave password empty to be prompted (recommended), or use WALLABAG_PASSWORD.\n"
        "[wallabag]\n"
        "url = https://wallabag.example.net\n"
        "client_id =\n"
        "client_secret =\n"
        "username =\n"
        "password =\n"
        "; set to yes for a self-signed certificate\n"
        "insecure = no\n" % __author__, encoding="utf-8")
    try:
        os.chmod(str(path), 0o600)
    except OSError:
        pass
    print("Wrote %s - edit it, then run: keep-to-wallabag.py scan <takeout>" % path)


# ---------------------------------------------------------------- wallabag API

class ApiError(Exception):
    def __init__(self, status, msg):
        super().__init__("HTTP %s: %s" % (status, msg))
        self.status = status


class Wallabag:
    def __init__(self, settings, timeout=120):
        self.s = settings
        self.base = settings["url"]
        self.timeout = timeout
        self.token = None
        self.ctx = ssl.create_default_context()
        if settings.get("insecure"):
            self.ctx.check_hostname = False
            self.ctx.verify_mode = ssl.CERT_NONE

    def _raw(self, method, path, params=None, data=None, auth=True):
        url = self.base + path
        if params:
            url += "?" + urllib.parse.urlencode(params)
        body = urllib.parse.urlencode(data).encode() if data is not None else None
        req = urllib.request.Request(url, data=body, method=method)
        req.add_header("User-Agent", USER_AGENT)
        req.add_header("Accept", "application/json")
        if body is not None:
            req.add_header("Content-Type", "application/x-www-form-urlencoded")
        if auth:
            req.add_header("Authorization", "Bearer " + self.token)
        try:
            with urllib.request.urlopen(req, timeout=self.timeout, context=self.ctx) as r:
                txt = r.read().decode("utf-8", "replace")
                return json.loads(txt) if txt.strip() else {}
        except urllib.error.HTTPError as e:
            msg = e.read().decode("utf-8", "replace")[:300]
            raise ApiError(e.code, msg)

    def login(self):
        r = self._raw("POST", "/oauth/v2/token", data={
            "grant_type": "password", "client_id": self.s["client_id"],
            "client_secret": self.s["client_secret"], "username": self.s["username"],
            "password": self.s["password"]}, auth=False)
        if "access_token" not in r:
            raise ApiError("auth", "no access_token in response")
        self.token = r["access_token"]
        log.debug("Authenticated to %s", self.base)

    def call(self, method, path, params=None, data=None):
        if not self.token:
            self.login()
        for attempt in range(1, 4):
            try:
                return self._raw(method, path, params, data)
            except ApiError as e:
                if e.status == 401 and attempt == 1:
                    self.login()
                    continue
                if isinstance(e.status, int) and e.status >= 500 and attempt < 3:
                    log.debug("Server error %s, retrying in %ds", e.status, attempt * 5)
                    time.sleep(attempt * 5)
                    continue
                raise
            except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
                if attempt < 3:
                    log.debug("Network error %s, retrying in %ds", e, attempt * 5)
                    time.sleep(attempt * 5)
                    continue
                raise ApiError("network", str(e))

    def version(self):
        try:
            return self.call("GET", "/api/version.json")
        except ApiError:
            return "?"

    def exists(self, url):
        r = self.call("GET", "/api/entries/exists.json", params={"url": url, "return_id": 1})
        v = r.get("exists") if isinstance(r, dict) else None
        if v is True:
            return -1  # exists, server did not return an id
        return int(v) if v else None

    def add(self, url, tags, archive, starred, title=None):
        data = {"url": url, "tags": ",".join(tags), "archive": int(archive), "starred": int(starred)}
        if title:
            data["title"] = title
        return self.call("POST", "/api/entries.json", data=data)

    def get(self, entry_id):
        return self.call("GET", "/api/entries/%d.json" % entry_id)

    def add_tags(self, entry_id, tags):
        return self.call("POST", "/api/entries/%d/tags.json" % entry_id, data={"tags": ",".join(tags)})

    def remove_tag(self, entry_id, tag_id):
        return self.call("DELETE", "/api/entries/%d/tags/%d.json" % (entry_id, tag_id))


def assess(entry, min_chars, strict_status=False):
    """Return a list of reasons the entry looks like a failed fetch (empty = OK).
    The content decides: wallabag's "can't retrieve" text, or too little article text. Some sites answer with
    an error status (often 403) and still send the whole page, which wallabag saves fine, so an error status
    only counts when the content also looks wrong -- unless strict_status (--strict-status) is set."""
    content = entry.get("content") or ""
    reasons = []
    low = content.lower()
    if any(m in low for m in FAIL_MARKERS):
        reasons.append("wallabag could not fetch")
    n = len(strip_html(content))
    if n < min_chars:
        reasons.append("only %d chars of text" % n)
    status = str(entry.get("http_status") or "").strip()
    if status and not status.startswith(("2", "3")):
        if reasons or strict_status:
            reasons.insert(0, "HTTP %s" % status)
        else:
            log.debug("HTTP %s but the content looks complete (%d chars): counted as saved", status, n)
    return reasons


def tag_labels(entry):
    return {t.get("label"): t.get("id") for t in entry.get("tags") or []}


# ----------------------------------------------------------------------- state

class State:
    def __init__(self, workdir):
        self.path = workdir / "state.json"
        self.data = {"version": 1, "entries": {}}
        if self.path.exists():
            self.data = json.loads(self.path.read_text(encoding="utf-8"))

    @property
    def entries(self):
        return self.data["entries"]

    def save(self):
        self.data["updated"] = now_iso()
        atomic_write_text(self.path, json.dumps(self.data, indent=1, ensure_ascii=False))

    def backup(self):
        if not self.path.exists():
            return
        stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
        shutil.copy2(str(self.path), str(self.path.with_name("state.json.bak-" + stamp)))
        backups = sorted(self.path.parent.glob("state.json.bak-*"))
        for old in backups[:-STATE_BACKUPS_KEEP]:
            old.unlink()


# --------------------------------------------------------------------- reports

def write_reports(state, workdir, base_url):
    failed = [(k, e) for k, e in state.entries.items() if e.get("status") in ("failed", "error")]
    failed.sort(key=lambda kv: kv[1].get("url", ""))
    with open(str(workdir / "failed.csv"), "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(["status", "url", "title", "entry_id", "reasons", "labels"])
        for _, e in failed:
            w.writerow([e.get("status"), e.get("url"), e.get("title", ""), e.get("entry_id") or "",
                        "; ".join(e.get("reasons") or []), ", ".join(e.get("labels") or [])])
    rows = []
    for i, (k, e) in enumerate(failed, 1):
        url = e.get("url", "")
        eid = e.get("entry_id")
        wb = "https://web.archive.org/web/2/" + url
        entry_link = ('<a href="%s/view/%d" target="_blank" rel="noopener">#%d</a>'
                      % (html.escape(base_url), eid, eid)) if eid and eid > 0 else "-"
        rows.append(
            '<tr data-k="%s"><td>%d</td><td><input type="checkbox" class="done"></td>'
            '<td><a class="go" href="%s" target="_blank" rel="noopener">%s</a><div class="u">%s</div></td>'
            '<td><a href="%s" target="_blank" rel="noopener">Wayback</a></td><td>%s</td>'
            '<td class="r">%s</td><td>%s</td></tr>' % (
                html.escape(k), i, html.escape(url), html.escape(e.get("title") or url),
                html.escape(url), html.escape(wb), entry_link,
                html.escape(e.get("status", "")) + ": " + html.escape("; ".join(e.get("reasons") or [])),
                html.escape(", ".join(e.get("labels") or []))))
    page = FIXUP_TEMPLATE.replace("{{COUNT}}", str(len(failed))) \
        .replace("{{GENERATED}}", html.escape(now_iso())) \
        .replace("{{ROWS}}", "\n".join(rows) or '<tr><td colspan="7">Nothing to fix.</td></tr>') \
        .replace("{{VERSION}}", __version__)
    atomic_write_text(workdir / "fixup.html", page)
    return len(failed)


FIXUP_TEMPLATE = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<title>keep-to-wallabag fix-up list ({{COUNT}})</title>
<style>
body{font:14px/1.45 system-ui,-apple-system,Segoe UI,sans-serif;margin:24px;color:#222;background:#fafafa}
h1{font-size:20px;margin:0 0 4px} .meta{color:#666;margin-bottom:12px}
ol.steps{background:#fff;border:1px solid #ddd;border-radius:6px;padding:12px 12px 12px 32px;max-width:900px}
table{border-collapse:collapse;width:100%;background:#fff;margin-top:14px}
th,td{border-bottom:1px solid #e3e3e3;padding:6px 8px;text-align:left;vertical-align:top}
th{background:#f0f0f0;position:sticky;top:0} .u{color:#888;font-size:12px;word-break:break-all}
.r{color:#a33;font-size:12px} tr.isdone{opacity:.4} tr.isdone .go{text-decoration:line-through}
a.go:visited{color:#6a3d9a} #bar{margin-top:10px} button{padding:4px 10px}
</style></head><body>
<h1>Pages wallabag could not fetch: {{COUNT}}</h1>
<div class="meta">Generated {{GENERATED}} by keep-to-wallabag.py v{{VERSION}} (netgeek1 &amp; Claude (Anthropic))</div>
<ol class="steps">
<li>In Wallabagger's settings, turn on fetching content from the browser (for all sites, or add these sites to its list).</li>
<li>Open a link, sign in if needed, let the page finish loading, then click the Wallabagger icon. The entry is replaced with what your browser sees.</li>
<li>Dead page? Use the Wayback link and save the archived copy instead.</li>
<li>Tick the box as you go (remembered in this browser). When done, run <code>keep-to-wallabag.py check</code> to clear the failure tags.</li>
</ol>
<div id="bar"><button id="next">Open next unticked</button> <span id="left"></span></div>
<table><thead><tr><th>#</th><th>Done</th><th>Page</th><th>Archive</th><th>Entry</th><th>Problem</th><th>Keep labels</th></tr></thead>
<tbody>
{{ROWS}}
</tbody></table>
<script>
(function(){
  var KEY="k2w-done", done={};
  try{done=JSON.parse(localStorage.getItem(KEY)||"{}");}catch(e){}
  function save(){try{localStorage.setItem(KEY,JSON.stringify(done));}catch(e){}}
  var rows=[].slice.call(document.querySelectorAll("tr[data-k]"));
  function refresh(){
    var left=0;
    rows.forEach(function(r){var d=!!done[r.dataset.k];r.classList.toggle("isdone",d);
      r.querySelector(".done").checked=d;if(!d)left++;});
    document.getElementById("left").textContent=left+" left";
  }
  rows.forEach(function(r){
    r.querySelector(".done").addEventListener("change",function(e){
      if(e.target.checked)done[r.dataset.k]=1;else delete done[r.dataset.k];save();refresh();});
  });
  document.getElementById("next").addEventListener("click",function(){
    for(var i=0;i<rows.length;i++){if(!done[rows[i].dataset.k]){
      window.open(rows[i].querySelector(".go").href,"_blank");
      done[rows[i].dataset.k]=1;save();refresh();return;}}
  });
  refresh();
})();
</script></body></html>
"""


# -------------------------------------------------------------------- commands

def print_stats(stats):
    log.info("Files read:            %d", stats["files"])
    log.info("Keep notes:            %d", stats["notes"])
    log.info("Trashed (skipped):     %d", stats["trashed_skipped"])
    log.info("Notes with links:      %d", stats["notes_with_links"])
    log.info("Text-only notes:       %d", stats["text_only_notes"])
    log.info("Links found:           %d", stats["raw_links"])
    log.info("Unique links:          %d", stats["unique_links"])
    if stats["bad_json"]:
        log.info("Unreadable JSON files: %d", stats["bad_json"])


def build_tags(link, args):
    tags = [args.tag] if args.tag else []
    if not args.no_labels:
        tags += [re.sub(r"\s*,\s*", " ", l).strip() for l in link["labels"]]
    return tags


def cmd_scan(args, workdir):
    links, text_notes, stats = parse_takeout(args.inputs, args.include_trashed)
    print_stats(stats)
    with open(str(workdir / "links.csv"), "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(["url", "title", "labels", "starred", "archived", "notes"])
        for link in links.values():
            w.writerow([link["url"], link["title"], ", ".join(link["labels"]),
                        int(link["pinned"]), int(link["all_archived"] and not args.no_archive),
                        len(link["sources"])])
    log.info("Wrote %s", workdir / "links.csv")
    if args.export_text_notes and text_notes:
        n = export_text_notes(text_notes, workdir / "text-notes")
        log.info("Exported %d text-only notes to %s", n, workdir / "text-notes")
    if links:
        log.info("\nSample:")
        for link in list(links.values())[:10]:
            log.info("  %s  [%s]", link["url"], ", ".join(build_tags(link, args)))


def cmd_import(args, workdir):
    links, text_notes, stats = parse_takeout(args.inputs, args.include_trashed)
    print_stats(stats)
    if args.export_text_notes and text_notes:
        export_text_notes(text_notes, workdir / "text-notes")
        log.info("Exported %d text-only notes to %s", len(text_notes), workdir / "text-notes")
    state = State(workdir)
    todo = []
    for key, link in links.items():
        prev = state.entries.get(key)
        if prev and prev.get("status") in ("ok", "failed", "exists"):
            continue
        if prev and prev.get("status") == "error" and not args.retry_errors:
            continue
        todo.append((key, link))
    if args.limit:
        todo = todo[:args.limit]
    log.info("\nTo import this run:    %d (already done: %d)", len(todo), len(links) - len(todo))
    if not todo:
        return
    if args.dry_run:
        for key, link in todo:
            log.info("DRY-RUN %s  tags=[%s] starred=%d archived=%d", link["url"],
                     ", ".join(build_tags(link, args)), link["pinned"],
                     link["all_archived"] and not args.no_archive)
        return
    settings = load_settings(args)
    wb = Wallabag(settings, timeout=args.timeout)
    wb.login()
    log.info("Connected to %s (wallabag %s)", settings["url"], wb.version())
    state.backup()
    counts = {"ok": 0, "failed": 0, "exists": 0, "error": 0}
    try:
        for i, (key, link) in enumerate(todo, 1):
            tags = build_tags(link, args)
            rec = {"url": link["url"], "title": link["title"], "labels": link["labels"],
                   "sources": link["sources"][:20], "updated": now_iso()}
            try:
                eid = None if args.skip_exists_check else wb.exists(link["url"])
                if eid:
                    rec.update(status="exists", entry_id=eid, reasons=["already in wallabag"])
                else:
                    entry = wb.add(link["url"], tags, link["all_archived"] and not args.no_archive,
                                   link["pinned"])
                    reasons = assess(entry, args.min_chars, args.strict_status)
                    rec.update(entry_id=entry.get("id"), title=entry.get("title") or link["title"],
                               status="failed" if reasons else "ok", reasons=reasons)
                    if reasons and entry.get("id"):
                        wb.add_tags(entry["id"], [args.fail_tag])
            except ApiError as e:
                rec.update(status="error", reasons=[str(e)])
            state.entries[key] = rec
            state.save()
            counts[rec["status"]] += 1
            log.info("[%d/%d] %-6s %s%s", i, len(todo), rec["status"].upper(), link["url"],
                     ("  (" + "; ".join(rec["reasons"]) + ")") if rec["status"] != "ok" else "")
            if i < len(todo):
                time.sleep(args.delay)
    except KeyboardInterrupt:
        log.info("\nInterrupted - progress saved; run import again to resume.")
    n = write_reports(state, workdir, settings["url"])
    log.info("\nThis run: %d ok, %d failed, %d already present, %d errors",
             counts["ok"], counts["failed"], counts["exists"], counts["error"])
    log.info("Fix-up list: %s (%d pages)", workdir / "fixup.html", n)


def cmd_check(args, workdir):
    state = State(workdir)
    items = [(k, e) for k, e in state.entries.items()
             if e.get("entry_id") and e["entry_id"] > 0
             and (args.all or e.get("status") in ("failed", "ok"))]
    if args.failed_only:
        items = [(k, e) for k, e in items if e.get("status") == "failed"]
    if not items:
        log.info("Nothing to check.")
        return
    settings = load_settings(args)
    wb = Wallabag(settings, timeout=args.timeout)
    wb.login()
    state.backup()
    fixed = newly_failed = missing = 0
    try:
        for i, (key, e) in enumerate(items, 1):
            try:
                entry = wb.get(e["entry_id"])
            except ApiError as err:
                if err.status == 404:
                    e.update(status="missing", reasons=["deleted from wallabag"], updated=now_iso())
                    missing += 1
                    state.save()
                    continue
                log.info("[%d/%d] error %s: %s", i, len(items), e["url"], err)
                continue
            reasons = assess(entry, args.min_chars, args.strict_status)
            tags = tag_labels(entry)
            was = e.get("status")
            if reasons:
                if args.fail_tag not in tags:
                    wb.add_tags(e["entry_id"], [args.fail_tag])
                if was != "failed":
                    newly_failed += 1
                e.update(status="failed", reasons=reasons)
            else:
                if args.fail_tag in tags and tags[args.fail_tag]:
                    wb.remove_tag(e["entry_id"], int(tags[args.fail_tag]))
                if was == "failed":
                    fixed += 1
                e.update(status="ok", reasons=[])
            e["title"] = entry.get("title") or e.get("title")
            e["updated"] = now_iso()
            state.save()
            if was != e["status"]:
                log.info("[%d/%d] %s -> %s  %s", i, len(items), was, e["status"], e["url"])
            if i < len(items):
                time.sleep(args.check_delay)
    except KeyboardInterrupt:
        log.info("\nInterrupted - progress saved.")
    n = write_reports(state, workdir, settings["url"])
    log.info("\nChecked %d: %d fixed, %d newly failed, %d deleted in wallabag. Still to fix: %d",
             len(items), fixed, newly_failed, missing, n)
    log.info("Fix-up list: %s", workdir / "fixup.html")


def cmd_fixup(args, workdir):
    state = State(workdir)
    base = args.url or os.environ.get("WALLABAG_URL") or ""
    if not base:
        cfg = configparser.ConfigParser()
        if Path(args.config).expanduser().exists():
            cfg.read(str(Path(args.config).expanduser()), encoding="utf-8")
            base = cfg.get("wallabag", "url", fallback="")
    n = write_reports(state, workdir, base.rstrip("/"))
    counts = {}
    for e in state.entries.values():
        counts[e.get("status")] = counts.get(e.get("status"), 0) + 1
    log.info("State: %s", ", ".join("%s=%d" % kv for kv in sorted(counts.items())) or "empty")
    log.info("Wrote %s and failed.csv (%d pages)", workdir / "fixup.html", n)


# ------------------------------------------------------------------------ main

def build_parser():
    p = argparse.ArgumentParser(
        prog="keep-to-wallabag.py",
        description="Import Google Keep (Takeout) links into wallabag. v%s by %s" % (__version__, __author__))
    p.add_argument("--version", action="version", version="%(prog)s " + __version__)
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--workdir", default=DEFAULT_WORKDIR, help="state/log/report folder (default: %(default)s)")
    common.add_argument("--config", default=DEFAULT_CONFIG, help="config file (default: %(default)s)")
    common.add_argument("-v", "--verbose", action="store_true")
    common.add_argument("--no-disk-check", action="store_true", help="skip the low-disk-space check")

    conn = argparse.ArgumentParser(add_help=False)
    conn.add_argument("--url", help="wallabag base URL (or WALLABAG_URL)")
    conn.add_argument("--client-id", dest="client_id")
    conn.add_argument("--client-secret", dest="client_secret")
    conn.add_argument("--username")
    conn.add_argument("--insecure", action="store_true", help="don't verify the TLS certificate")
    conn.add_argument("--timeout", type=int, default=120, help="per-request timeout in seconds (default: %(default)s)")
    conn.add_argument("--min-chars", type=int, default=DEFAULT_MIN_CHARS,
                      help="less article text than this counts as failed (default: %(default)s)")
    conn.add_argument("--fail-tag", default=DEFAULT_FAIL_TAG, help="tag for failed fetches (default: %(default)s)")
    conn.add_argument("--strict-status", action="store_true",
                      help="count an HTTP error status (e.g. 403) as failed even when the content looks complete")

    parse = argparse.ArgumentParser(add_help=False)
    parse.add_argument("inputs", nargs="+", help="Takeout .zip file(s), Takeout folder, or Keep folder")
    parse.add_argument("--include-trashed", action="store_true", help="also import notes in Keep's trash")
    parse.add_argument("--tag", default=DEFAULT_BASE_TAG, help="tag added to every entry ('' for none; default: %(default)s)")
    parse.add_argument("--no-labels", action="store_true", help="don't turn Keep labels into tags")
    parse.add_argument("--no-archive", action="store_true", help="don't mark entries from archived notes as read")
    parse.add_argument("--no-text-notes", dest="export_text_notes", action="store_false",
                       help="don't export notes without links to text-notes/*.md")

    sub = p.add_subparsers(dest="command", required=True)
    s = sub.add_parser("init-config", parents=[common], help="write a template config file")
    s.add_argument("--force", action="store_true")
    s.set_defaults(func=cmd_init_config, needs_workdir=False)

    s = sub.add_parser("scan", parents=[common, parse], help="parse the export and report (no API calls)")
    s.set_defaults(func=cmd_scan, needs_workdir=True)

    s = sub.add_parser("import", parents=[common, conn, parse], help="import links into wallabag")
    s.add_argument("--delay", type=float, default=DEFAULT_DELAY, help="seconds between entries (default: %(default)s)")
    s.add_argument("--limit", type=int, default=0, help="only import this many new links (test runs)")
    s.add_argument("--dry-run", action="store_true", help="show what would be sent, change nothing")
    s.add_argument("--retry-errors", action="store_true", help="retry links that errored on a previous run")
    s.add_argument("--skip-exists-check", action="store_true", help="don't ask wallabag whether the URL is already saved")
    s.set_defaults(func=cmd_import, needs_workdir=True)

    s = sub.add_parser("check", parents=[common, conn], help="re-check imported entries and update failure tags")
    s.add_argument("--failed-only", action="store_true", help="only re-check entries currently marked failed")
    s.add_argument("--all", action="store_true", help="include entries that already existed before the import")
    s.add_argument("--check-delay", type=float, default=0.2, help="seconds between checks (default: %(default)s)")
    s.set_defaults(func=cmd_check, needs_workdir=True)

    s = sub.add_parser("fixup", parents=[common], help="rewrite fixup.html and failed.csv from local state")
    s.add_argument("--url", help="wallabag base URL for entry links")
    s.set_defaults(func=cmd_fixup, needs_workdir=True)
    return p


def main(argv=None):
    args = build_parser().parse_args(argv)
    if not args.needs_workdir:
        return args.func(args)
    workdir = Path(args.workdir).expanduser()
    if not args.no_disk_check and not disk_check(workdir):
        return 1
    setup_logging(workdir, args.verbose)
    log.debug("keep-to-wallabag %s command=%s", __version__, args.command)
    try:
        args.func(args, workdir)
    except ApiError as e:
        log.error("wallabag API error: %s", e)
        if e.status in (400, 401):
            log.error("Check the URL, client ID/secret, username and password.")
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main() or 0)
