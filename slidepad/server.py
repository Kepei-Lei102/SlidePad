#!/usr/bin/env python3
"""
SlidePad — Zero-invasive local presentation & iPad Apple Pencil sync server
for Reveal.js / HTML slide decks and PDFs.

Serves HTML decks and PDFs over LAN HTTP + WebSocket, dynamically injecting the
HiDPI annotation & sync overlay in memory without touching any original files.
"""

from __future__ import annotations

import argparse
import asyncio
from collections import OrderedDict
import contextlib
try:
    import fcntl
except ImportError:
    fcntl = None  # type: ignore[assignment]
import hashlib
import hmac
import json
import math
import mimetypes
import os
import re
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import uuid
import weakref
import webbrowser
from pathlib import Path
from typing import Any, Iterator

from aiohttp import WSMsgType, web

APP_DIR = Path(__file__).resolve().parent
CLIENT_DIR = APP_DIR / "client"
VENDOR_DIR = CLIENT_DIR / "vendor"
DATA_DIR = APP_DIR / "data"
PDF_RENDER_BIN = APP_DIR / "bin" / "slidepad-pdf-render"
PDF_EXPORT_BIN = APP_DIR / "bin" / "slidepad-pdf-export"
_PDF_META_CACHE_MAX = 40
_PDF_PAGE_CACHE_MAX_COUNT = 20
_PDF_PAGE_CACHE_MAX_BYTES = 48 * 1024 * 1024
_PDF_SUBPROCESS_TIMEOUT = 15.0
_PDF_EXPORT_TIMEOUT = 30.0
_pdf_meta_cache: OrderedDict[tuple[str, int], dict[str, Any]] = OrderedDict()
_pdf_page_cache: OrderedDict[tuple[str, int, int, int], bytes] = OrderedDict()
_pdf_page_cache_bytes = 0
_pdf_render_sems: weakref.WeakKeyDictionary[asyncio.AbstractEventLoop, asyncio.Semaphore] = (
    weakref.WeakKeyDictionary()
)
_pdf_export_sems: weakref.WeakKeyDictionary[asyncio.AbstractEventLoop, asyncio.Semaphore] = (
    weakref.WeakKeyDictionary()
)
CARD_ALLOWED_KINDS = ("latex", "text", "svg")
CARD_ALLOWED_THEMES = ("light", "dark", "accent")
DIAGRAM_STROKE_TOOLS = frozenset(
    {
        "arrow",
        "rect",
        "circle",
        "ellipse",
        "triangle",
        "line",
        "dashed_line",
        "doublearrow",
        "axes",
        "number_line",
        "polar",
        "bits8",
        "array",
        "truthtable",
        "table",
        "tree",
        "stack",
        "queue",
        "node",
        "node_circle",
        "node_linked",
    }
)
DEFAULT_SLIDES_DIR = Path.home() / "Library" / "Application Support" / "SlidePad" / "Slides"
DEFAULT_LIBRARY_FILE = Path.home() / "Library" / "Application Support" / "SlidePad" / "library.json"
MAX_BOARD_PAGES = 50
CURTAIN_MIN_FRACTION = 0.08
CURTAIN_MAX_FRACTION = 0.88
ALLOWED_EXT_HTML_EXTENSIONS = frozenset(
    {
        ".html",
        ".htm",
        ".css",
        ".js",
        ".mjs",
        ".svg",
        ".png",
        ".jpg",
        ".jpeg",
        ".gif",
        ".webp",
        ".ico",
        ".woff",
        ".woff2",
        ".ttf",
        ".otf",
        ".mp3",
        ".mp4",
        ".webm",
        ".wav",
        ".ogg",
        ".wasm",
    }
)
CATEGORY_COLOR_PALETTE = [
    "#17B3A3",
    "#F2B53C",
    "#6366F1",
    "#F0655B",
    "#10B981",
    "#EC4899",
    "#0EA5E9",
    "#8B5CF6",
]


def normalize_category_color(raw_color: str, fallback: str = "#17B3A3") -> str:
    val = str(raw_color or "").strip()
    if not val:
        return fallback
    if not val.startswith("#"):
        val = "#" + val
    if re.fullmatch(r"#[0-9a-fA-F]{6}", val):
        return val.upper()
    if re.fullmatch(r"#[0-9a-fA-F]{3}", val):
        return ("#" + "".join(ch * 2 for ch in val[1:])).upper()
    return fallback


def pick_auto_category_color(existing_categories: list[dict[str, str]]) -> str:
    used = {str(c.get("color", "")).upper() for c in existing_categories}
    for color in CATEGORY_COLOR_PALETTE:
        if color.upper() not in used:
            return color
    return CATEGORY_COLOR_PALETTE[len(existing_categories) % len(CATEGORY_COLOR_PALETTE)]


def find_category(categories: list[dict[str, str]], target: str) -> dict[str, str] | None:
    q = str(target or "").strip()
    if not q:
        return None
    ql = q.lower()
    for cat in categories:
        if cat.get("id") == q:
            return cat
    for cat in categories:
        if str(cat.get("id", "")).lower() == ql:
            return cat
    for cat in categories:
        if cat.get("name") == q:
            return cat
    for cat in categories:
        if str(cat.get("name", "")).lower() == ql:
            return cat
    return None


def make_category_id(
    name: str,
    existing_categories: list[dict[str, str]],
    explicit_id: str = "",
) -> str:
    used = {str(c.get("id", "")).lower() for c in existing_categories}
    raw_id = str(explicit_id or "").strip()
    if raw_id:
        cleaned = re.sub(r"[^a-zA-Z0-9_-]+", "-", raw_id).strip("-_")
        base = cleaned if cleaned else f"cat_{hashlib.sha1(raw_id.encode('utf-8')).hexdigest()[:6]}"
    else:
        slug = re.sub(r"[^a-z0-9]+", "-", name.strip().lower()).strip("-")
        base = slug if slug else f"cat_{hashlib.sha1(name.strip().encode('utf-8')).hexdigest()[:6]}"

    cand = base
    suffix = 2
    while cand.lower() in used:
        cand = f"{base}_{suffix}"
        suffix += 1
    return cand


def _has_forbidden_segment(rel_path: str) -> bool:
    for part in rel_path.split("/"):
        if not part:
            continue
        if part.startswith("."):
            return True
    return False


def pick_unique_dest(dest_dir: Path, filename: str, src: Path) -> Path:
    cand = (dest_dir / filename).resolve()
    if cand == src or not cand.exists():
        return cand
    stem = Path(filename).stem
    suf = Path(filename).suffix
    idx = 2
    while True:
        alt = (dest_dir / f"{stem}_{idx}{suf}").resolve()
        if alt == src or not alt.exists():
            return alt
        idx += 1


def default_library_file() -> Path:
    env_val = os.environ.get("SLIDEPAD_LIBRARY_FILE", "").strip()
    if env_val:
        return Path(env_val).expanduser().resolve()
    return DEFAULT_LIBRARY_FILE

NO_CACHE_HEADERS = {
    "Cache-Control": "no-store, no-cache, must-revalidate",
    "Pragma": "no-cache",
    "Expires": "0",
}


def _compute_asset_version() -> str:
    mtimes: list[int] = []
    for fname in ("sync-overlay.js", "sync-overlay.css", "pdf-stage.html"):
        p = CLIENT_DIR / fname
        try:
            if p.is_file():
                mtimes.append(int(p.stat().st_mtime))
        except OSError:
            pass
    return str(max(mtimes) if mtimes else int(time.time()))


ASSET_VERSION = _compute_asset_version()

INJECT_MARKER = "<!-- slidepad-injected -->"
INJECT_SNIPPET = (
    f"\n{INJECT_MARKER}\n"
    f'<link rel="stylesheet" href="/__slidepad__/sync-overlay.css?v={ASSET_VERSION}"/>\n'
    f'<script src="/__slidepad__/sync-overlay.js?v={ASSET_VERSION}"></script>\n'
)


def detect_lan_ips() -> list[dict[str, str]]:
    """Detect active LAN IPv4 addresses on macOS/Linux, prioritizing Wi-Fi / hotspot."""
    ips: list[dict[str, str]] = []
    seen: set[str] = set()

    # 1. Preferred outbound route IP
    primary_ip = None
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.settimeout(0.2)
        s.connect(("192.0.2.1", 80))
        primary_ip = s.getsockname()[0]
        s.close()
    except OSError:
        pass

    # 2. Query macOS network interfaces via ifconfig
    iface_map: list[tuple[str, str]] = []
    try:
        out = subprocess.check_output(["ifconfig"], text=True, stderr=subprocess.DEVNULL)
        cur_iface = ""
        for line in out.splitlines():
            if not line.startswith(("\t", " ")) and ":" in line:
                cur_iface = line.split(":", 1)[0].strip()
            else:
                m = re.search(r"\binet\s+(\d+\.\d+\.\d+\.\d+)\b", line)
                if m and cur_iface:
                    ip = m.group(1)
                    if not ip.startswith("127.") and not ip.startswith("169.254."):
                        iface_map.append((cur_iface, ip))
    except Exception:
        pass

    def is_fake_or_vpn(iface: str, ip: str) -> bool:
        return (
            iface.startswith(("utun", "tun", "tap", "ppp", "awdl", "llw", "anpi"))
            or ip.startswith("198.18.")
            or ip.startswith("198.19.")
            or ip.startswith("100.64.")
        )

    def is_private_lan(ip: str) -> bool:
        if ip.startswith("192.168.") or ip.startswith("10."):
            return True
        if ip.startswith("172."):
            try:
                second = int(ip.split(".")[1])
                return 16 <= second <= 31
            except Exception:
                return False
        return False

    def label_for(iface: str, ip: str) -> str:
        if is_fake_or_vpn(iface, ip):
            return f"代理/VPN 虚拟网卡 ({iface})"
        if iface == "en0":
            return "Wi-Fi (en0)"
        if iface.startswith("bridge"):
            return f"热点/桥接 ({iface})"
        if iface.startswith("en"):
            return f"局域网 ({iface})"
        return iface or "LAN"

    # Sort: real Wi-Fi / LAN private IPs first; never let Clash/Surge 198.18.x.x utun hijack default!
    def rank(item: tuple[str, str]) -> tuple[int, int, str]:
        iface, ip = item
        if is_fake_or_vpn(iface, ip):
            return (9, 9, iface)
        if iface == "en0" and is_private_lan(ip):
            return (0, 0, iface)
        if iface.startswith("en") and is_private_lan(ip):
            return (1, 0, iface)
        if iface.startswith("bridge") and is_private_lan(ip):
            return (2, 0, iface)
        if ip == primary_ip:
            return (3, 0, iface)
        return (5, 0, iface)

    for iface, ip in sorted(iface_map, key=rank):
        if ip not in seen:
            seen.add(ip)
            ips.append({"iface": iface, "label": label_for(iface, ip), "ip": ip})

    if primary_ip and primary_ip not in seen and not primary_ip.startswith("127.") and not is_fake_or_vpn("", primary_ip):
        seen.add(primary_ip)
        ips.insert(0, {"iface": "primary", "label": "本机局域网", "ip": primary_ip})

    if not ips:
        ips.append({"iface": "lo0", "label": "仅本机", "ip": "127.0.0.1"})

    return ips


def parse_decks(slides_dir: Path) -> list[dict[str, str]]:
    """Scan slides_dir for HTML slide decks, extracting nice titles and lanes."""
    decks: list[dict[str, str]] = []
    if not slides_dir.exists():
        return decks

    # Try extracting titles/lesson labels from index.html if present
    title_map: dict[str, tuple[str, str, str]] = {}
    index_path = slides_dir / "index.html"
    if index_path.is_file():
        try:
            idx_html = index_path.read_text(encoding="utf-8", errors="ignore")
            for tr in re.findall(r"<tr\b[^>]*data-lane=\"([^\"]+)\"[^>]*>(.*?)</tr>", idx_html, re.S):
                lane, body = tr
                th_m = re.search(r"<th[^>]*>([^<]+)(?:<small>([^<]*)</small>)?</th>", body)
                code = th_m.group(1).strip() if th_m else ""
                topic = th_m.group(2).strip() if (th_m and th_m.group(2)) else ""
                for href in re.findall(r'href="(slides_[^"]+\.html)"', body):
                    title_map[href] = (lane, code, topic)
        except Exception:
            pass

    root = slides_dir.resolve()
    for entry in sorted(slides_dir.iterdir(), key=lambda p: p.name.lower()):
        name = entry.name
        if name.startswith("."):
            continue
        try:
            resolved = entry.resolve()
            if not resolved.is_relative_to(root):
                continue
        except OSError:
            continue
        if not entry.is_file() or entry.suffix.lower() not in (".html", ".htm"):
            continue
        if name.lower() == "index.html":
            continue

        lane = ""
        code = ""
        topic = ""
        if name in title_map:
            lane, code, topic = title_map[name]
        else:
            m = re.match(r"^slides_([UA]\d+[a-z]?)_(.+?)(?:_(Both|AL|IG|A2))?\.html?$", name, re.I)
            if m:
                code = m.group(1)
                lane = "U" if code.upper().startswith("U") else "A"
                topic = m.group(2).replace("_", " ")
            else:
                topic = entry.stem.replace("_", " ")

        if lane == "Other":
            lane = ""

        # Detect if it's a Both (IG/AL) deck
        has_both = name.lower().endswith("_both.html") or name.lower().endswith("_both.htm")
        decks.append(
            {
                "file": name,
                "category": lane,
                "lane": lane,
                "code": code,
                "topic": topic or name,
                "both": "1" if has_both else "0",
                "mtime": str(int(entry.stat().st_mtime)),
                "source": "dir",
            }
        )

    return decks


def parse_pdfs(slides_dir: Path) -> list[dict[str, str]]:
    """Scan slides_dir for practice/handout PDFs and pair them with teacher answer PDFs."""
    pdfs: list[dict[str, str]] = []
    if not slides_dir.exists():
        return pdfs

    root = slides_dir.resolve()
    all_names: set[str] = set()
    for p in slides_dir.iterdir():
        if p.name.startswith("."):
            continue
        try:
            resolved = p.resolve()
            if not resolved.is_relative_to(root):
                continue
        except OSError:
            continue
        if p.is_file() and p.suffix.lower() == ".pdf":
            all_names.add(p.name)
    for name in sorted(all_names, key=str.lower):
        if "_ANSWERS" in name:
            continue
        stem = name[:-4]
        ans_candidate = f"{stem}_ANSWERS.pdf"
        answer_file = ans_candidate if ans_candidate in all_names else ""
        m = re.match(r"^(practice|handout)_([UA]\d+[a-z]?)_(.+)\.pdf$", name, re.I)
        if m:
            kind = m.group(1).lower()
            code = m.group(2)
            lane = "U" if code.upper().startswith("U") else "A"
            topic = m.group(3).replace("_", " ")
        else:
            kind = "pdf"
            code = ""
            lane = ""
            topic = stem.replace("_", " ")
        pdfs.append(
            {
                "file": name,
                "kind": kind,
                "category": lane,
                "lane": lane,
                "code": code,
                "topic": topic,
                "answerFile": answer_file,
                "source": "dir",
            }
        )
    return pdfs


def infer_item_metadata(
    path: Path,
    *,
    code: str = "",
    category: str = "",
    lane: str = "",
    topic: str = "",
    answer_path: Path | None = None,
) -> dict[str, str]:
    """Infer kind/code/category/lane/topic/both/pdfKind/answerPath for an external HTML deck or PDF."""
    name = path.name
    suffix = path.suffix.lower()
    explicit_cat = str(category or lane or "").strip()
    if suffix == ".pdf":
        kind = "pdf"
        pdf_kind = "pdf"
        inferred_code = ""
        inferred_topic = path.stem.replace("_", " ")
        m = re.match(r"^(practice|handout)_([UA]\d+[a-z]?)_(.+)\.pdf$", name, re.I)
        if m:
            pdf_kind = m.group(1).lower()
            inferred_code = m.group(2)
            inferred_topic = m.group(3).replace("_", " ")
        resolved_ans = answer_path
        if resolved_ans is None:
            sibling_ans = path.parent / f"{path.stem}_ANSWERS.pdf"
            if sibling_ans.is_file():
                resolved_ans = sibling_ans.resolve()
        return {
            "kind": kind,
            "pdfKind": pdf_kind,
            "code": code.strip() if code.strip() else inferred_code,
            "category": explicit_cat,
            "lane": explicit_cat,
            "topic": topic.strip() if topic.strip() else inferred_topic,
            "both": "0",
            "answerPath": str(resolved_ans) if resolved_ans else "",
        }

    kind = "deck"
    inferred_code = ""
    inferred_topic = path.stem.replace("_", " ")
    m = re.match(r"^slides_([UA]\d+[a-z]?)_(.+?)(?:_(Both|AL|IG|A2))?\.html?$", name, re.I)
    if m:
        inferred_code = m.group(1)
        inferred_topic = m.group(2).replace("_", " ")
    has_both = name.lower().endswith("_both.html") or name.lower().endswith("_both.htm")
    return {
        "kind": kind,
        "pdfKind": "",
        "code": code.strip() if code.strip() else inferred_code,
        "category": explicit_cat,
        "lane": explicit_cat,
        "topic": topic.strip() if topic.strip() else inferred_topic,
        "both": "1" if has_both else "0",
        "answerPath": "",
    }


def trash_or_unlink_file(path: Path) -> bool:
    """Move a file to macOS Trash (~/.Trash) if possible, else unlink it."""
    if not path.is_file():
        return False
    trash_dir = Path.home() / ".Trash"
    try:
        if trash_dir.is_dir():
            dest = trash_dir / path.name
            if dest.exists():
                dest = trash_dir / f"{path.stem}_{int(time.time())}{path.suffix}"
            shutil.move(str(path), str(dest))
            return True
    except Exception:
        pass
    try:
        path.unlink(missing_ok=True)
        return True
    except Exception:
        return False


class LibraryStore:
    """Persistent virtual library manifest (`library.json` v2) for categories, added files, hidden entries & overrides."""

    def __init__(self, path: Path | None = None) -> None:
        self.path = (path or default_library_file()).expanduser().resolve()
        self._thread_lock = threading.RLock()
        self._lock_depth = 0

    @contextlib.contextmanager
    def _file_lock(self) -> Iterator[None]:
        with self._thread_lock:
            self._lock_depth += 1
            lf = None
            try:
                if self._lock_depth == 1 and fcntl is not None:
                    self.path.parent.mkdir(parents=True, exist_ok=True)
                    lock_path = self.path.with_name(f"{self.path.name}.lock")
                    lf = open(lock_path, "a+", encoding="utf-8")
                    fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
                yield
            finally:
                if lf is not None:
                    try:
                        fcntl.flock(lf.fileno(), fcntl.LOCK_UN)
                    except OSError:
                        pass
                    try:
                        lf.close()
                    except OSError:
                        pass
                self._lock_depth -= 1

    def _empty_payload(self) -> dict[str, Any]:
        return {
            "version": 2,
            "categories": [],
            "added": [],
            "hidden": [],
            "categoryOverrides": {},
        }

    def load(self) -> dict[str, Any]:
        if not self.path.is_file():
            return self._empty_payload()
        try:
            raw = json.loads(self.path.read_text(encoding="utf-8"))
        except Exception:
            return self._empty_payload()
        if not isinstance(raw, dict):
            return self._empty_payload()

        categories_raw = raw.get("categories", [])
        categories: list[dict[str, str]] = []
        seen_cat_ids: set[str] = set()
        if isinstance(categories_raw, list):
            for item in categories_raw:
                if not isinstance(item, dict):
                    continue
                raw_cid = item.get("id")
                raw_cname = item.get("name")
                if not isinstance(raw_cid, str) or not isinstance(raw_cname, str):
                    continue
                cid = raw_cid.strip()
                cname = raw_cname.strip()
                if not cid or not cname or cid.lower() in seen_cat_ids:
                    continue
                seen_cat_ids.add(cid.lower())
                raw_col = item.get("color")
                color = normalize_category_color(
                    raw_col if isinstance(raw_col, str) else "",
                    fallback=pick_auto_category_color(categories),
                )
                categories.append({"id": cid, "name": cname, "color": color})

        added_raw = raw.get("added", [])
        hidden_raw = raw.get("hidden", [])
        overrides_raw = raw.get("categoryOverrides", {})

        added: list[dict[str, Any]] = []
        if isinstance(added_raw, list):
            for item in added_raw:
                if not isinstance(item, dict):
                    continue
                raw_id = item.get("id")
                raw_path = item.get("path")
                if not isinstance(raw_id, str) or not isinstance(raw_path, str):
                    continue
                if not raw_id.strip() or not raw_path.strip():
                    continue
                clean_item = dict(item)
                clean_item["id"] = raw_id.strip()
                clean_item["path"] = raw_path.strip()
                for str_field in (
                    "kind",
                    "file",
                    "displayName",
                    "code",
                    "category",
                    "lane",
                    "topic",
                    "both",
                    "answerPath",
                    "answerFile",
                    "pdfKind",
                ):
                    if str_field in clean_item and clean_item[str_field] is not None and not isinstance(clean_item[str_field], str):
                        clean_item[str_field] = str(clean_item[str_field])
                added.append(clean_item)

        hidden = (
            [x.strip() for x in hidden_raw if isinstance(x, str) and x.strip()]
            if isinstance(hidden_raw, list)
            else []
        )
        overrides: dict[str, str] = {}
        if isinstance(overrides_raw, dict):
            for k, v in overrides_raw.items():
                if isinstance(k, str) and k.strip() and isinstance(v, str):
                    overrides[k.strip()] = v.strip()

        return {
            "version": 2,
            "categories": categories,
            "added": added,
            "hidden": hidden,
            "categoryOverrides": overrides,
        }

    def save(self, data: dict[str, Any]) -> None:
        with self._file_lock():
            self.path.parent.mkdir(parents=True, exist_ok=True)
            payload = {
                "version": 2,
                "categories": data.get("categories", []),
                "added": data.get("added", []),
                "hidden": data.get("hidden", []),
                "categoryOverrides": data.get("categoryOverrides", {}),
            }
            content = json.dumps(payload, ensure_ascii=False, indent=2) + "\n"
            tmp = self.path.with_name(f"{self.path.name}.{os.getpid()}.{time.time_ns()}.tmp")
            try:
                with open(tmp, "w", encoding="utf-8") as f:
                    f.write(content)
                    f.flush()
                    os.fsync(f.fileno())
                os.replace(tmp, self.path)
            except Exception:
                try:
                    tmp.unlink(missing_ok=True)
                except OSError:
                    pass
                raise

    def _ensure_category_in_data(self, data: dict[str, Any], raw_category: str) -> str:
        val = str(raw_category or "").strip()
        if not val:
            return ""
        categories: list[dict[str, str]] = data["categories"]
        existing = find_category(categories, val)
        if existing is not None:
            return existing["id"]
        new_id = make_category_id(val, categories)
        new_color = pick_auto_category_color(categories)
        categories.append({"id": new_id, "name": val, "color": new_color})
        return new_id

    def list_categories(self) -> list[dict[str, str]]:
        return self.load()["categories"]

    def add_category(
        self,
        name: str,
        *,
        cat_id: str = "",
        color: str = "",
    ) -> tuple[dict[str, str], list[dict[str, str]], bool]:
        clean_name = str(name or "").strip()
        clean_id = str(cat_id or "").strip()
        with self._file_lock():
            data = self.load()
            categories: list[dict[str, str]] = data["categories"]

            if clean_id:
                for existing in categories:
                    if existing["id"].lower() == clean_id.lower():
                        return existing, categories, False
            for existing in categories:
                if existing["name"].lower() == clean_name.lower():
                    return existing, categories, False

            final_id = make_category_id(clean_name, categories, explicit_id=clean_id)
            final_color = normalize_category_color(color, fallback=pick_auto_category_color(categories))
            cat = {"id": final_id, "name": clean_name, "color": final_color}
            categories.append(cat)
            data["categories"] = categories
            self.save(data)
            return cat, categories, True

    def rename_category(
        self,
        target: str,
        *,
        name: str = "",
        color: str = "",
    ) -> tuple[dict[str, str] | None, list[dict[str, str]], str | None]:
        with self._file_lock():
            data = self.load()
            categories: list[dict[str, str]] = data["categories"]
            matched = find_category(categories, target)
            if matched is None:
                return None, categories, f"Category not found: {target}"

            new_name = str(name or "").strip()
            new_color = str(color or "").strip()
            if new_name:
                new_lower = new_name.lower()
                for other in categories:
                    if other["id"] != matched["id"] and (
                        other["name"].lower() == new_lower or other["id"].lower() == new_lower
                    ):
                        return None, categories, f"Category name conflicts with existing category: {new_name}"
                matched["name"] = new_name
            if new_color:
                matched["color"] = normalize_category_color(new_color, fallback=matched["color"])
            data["categories"] = categories
            self.save(data)
            return matched, categories, None

    def remove_category(self, target: str) -> tuple[dict[str, str] | None, list[dict[str, str]]]:
        with self._file_lock():
            data = self.load()
            categories: list[dict[str, str]] = data["categories"]
            matched = find_category(categories, target)
            if matched is None:
                return None, categories

            rem_id = matched["id"]
            rem_id_lower = rem_id.lower()
            data["categories"] = [c for c in categories if c["id"] != rem_id]

            # Clear matching category/lane on added entries strictly by removed category id (NEVER delete files)
            for entry in data["added"]:
                ecat = str(entry.get("category") or entry.get("lane") or "").strip()
                if ecat.lower() == rem_id_lower:
                    entry["category"] = ""
                    entry["lane"] = ""

            # Remove matching categoryOverrides strictly by removed category id
            overrides: dict[str, str] = data["categoryOverrides"]
            data["categoryOverrides"] = {
                k: v for k, v in overrides.items() if str(v or "").strip().lower() != rem_id_lower
            }
            self.save(data)
            return matched, data["categories"]

    def reorder_categories(self, ids: list[str]) -> list[dict[str, str]]:
        with self._file_lock():
            data = self.load()
            categories: list[dict[str, str]] = data["categories"]
            reordered: list[dict[str, str]] = []
            seen_ids: set[str] = set()
            for raw_id in ids:
                matched = find_category(categories, str(raw_id or ""))
                if matched is not None and matched["id"] not in seen_ids:
                    reordered.append(matched)
                    seen_ids.add(matched["id"])
            for cat in categories:
                if cat["id"] not in seen_ids:
                    reordered.append(cat)
                    seen_ids.add(cat["id"])
            data["categories"] = reordered
            self.save(data)
            return reordered

    def set_dir_item_category(self, file_key: str, raw_category: str) -> tuple[str, list[dict[str, str]]]:
        with self._file_lock():
            data = self.load()
            cat_id = self._ensure_category_in_data(data, raw_category)
            if cat_id:
                data["categoryOverrides"][file_key] = cat_id
            else:
                data["categoryOverrides"].pop(file_key, None)
            self.save(data)
            return cat_id, data["categories"]

    def set_item_category(
        self,
        target: str,
        raw_category: str,
        slides_dir: Path,
    ) -> tuple[dict[str, Any] | None, list[dict[str, str]]]:
        raw = str(target or "").strip()
        if not raw:
            return None, self.list_categories()
        raw_lower = raw.lower()
        resolved_target: str | None = None
        if "/" in raw or raw.startswith("~"):
            try:
                resolved_target = str(Path(raw).expanduser().resolve())
            except Exception:
                resolved_target = None

        with self._file_lock():
            data = self.load()
            added: list[dict[str, Any]] = data["added"]
            dir_items = parse_decks(slides_dir) + parse_pdfs(slides_dir)
            added_resolved_paths: set[str] = set()
            for e in added:
                try:
                    added_resolved_paths.add(str(Path(e["path"]).resolve()))
                except Exception:
                    pass

            matched_added: dict[str, Any] | None = None
            matched_dir: dict[str, str] | None = None

            # 0. Disambiguation: if raw does NOT start with @ext/ or ext_ and exactly matches a slides_dir file
            #    (not shadowed by an @ext/ entry pointing to the exact same path), prefer the slides_dir item!
            if not raw.startswith("@ext/") and not raw.startswith("ext_"):
                for item in dir_items:
                    fname = item["file"]
                    fpath = str((slides_dir / fname).resolve())
                    if fpath in added_resolved_paths:
                        continue
                    if (
                        raw == fname
                        or raw_lower == fname.lower()
                        or (resolved_target and fpath == resolved_target)
                        or raw == fpath
                    ):
                        matched_dir = item
                        break

            # 1. Exact/strong match in added entries
            if matched_dir is None:
                for entry in added:
                    eid = str(entry.get("id", ""))
                    efile = str(entry.get("file", ""))
                    dname = str(entry.get("displayName", ""))
                    epath = str(entry.get("path", ""))
                    ecode = str(entry.get("code", ""))
                    etopic = str(entry.get("topic", ""))
                    if (
                        raw == eid
                        or raw == efile
                        or raw == dname
                        or (resolved_target and epath == resolved_target)
                        or raw == epath
                        or raw_lower == efile.lower()
                        or raw_lower == dname.lower()
                        or (ecode and raw_lower == ecode.lower())
                        or (etopic and raw_lower == etopic.lower())
                    ):
                        matched_added = entry
                        break

            # 2. Exact/strong match in slides_dir items
            if matched_added is None and matched_dir is None:
                for item in dir_items:
                    fname = item["file"]
                    fpath = str((slides_dir / fname).resolve())
                    fcode = item.get("code", "")
                    ftopic = item.get("topic", "")
                    if (
                        raw == fname
                        or raw_lower == fname.lower()
                        or (resolved_target and fpath == resolved_target)
                        or raw == fpath
                        or (fcode and raw_lower == fcode.lower())
                        or (ftopic and raw_lower == ftopic.lower())
                    ):
                        matched_dir = item
                        break

            # 3. Substring topic/filename fallback across added then dir items
            if matched_added is None and matched_dir is None:
                for entry in added:
                    hay = " ".join(
                        str(entry.get(k, "")) for k in ("id", "code", "topic", "displayName", "file")
                    ).lower()
                    if raw_lower in hay:
                        matched_added = entry
                        break
            if matched_added is None and matched_dir is None:
                for item in dir_items:
                    hay = " ".join(str(item.get(k, "")) for k in ("code", "topic", "file")).lower()
                    if raw_lower in hay:
                        matched_dir = item
                        break

            if matched_added is None and matched_dir is None:
                return None, data["categories"]

            cat_id = self._ensure_category_in_data(data, raw_category)
            if matched_added is not None:
                matched_added["category"] = cat_id
                matched_added["lane"] = cat_id
                file_key = str(matched_added.get("file") or "")
                data["categoryOverrides"].pop(file_key, None)
                data["categoryOverrides"].pop(str(matched_added.get("id") or ""), None)
                self.save(data)
                return {"file": file_key, "category": cat_id}, data["categories"]

            assert matched_dir is not None
            file_key = matched_dir["file"]
            inferred_lane = str(matched_dir.get("lane") or "")
            if cat_id:
                data["categoryOverrides"][file_key] = cat_id
            elif inferred_lane:
                # Explicitly override inferred lane to uncategorized ("")
                data["categoryOverrides"][file_key] = ""
            else:
                data["categoryOverrides"].pop(file_key, None)
            self.save(data)
            return {"file": file_key, "category": cat_id}, data["categories"]

    def clear_library(self, *, clear_categories: bool = False) -> list[dict[str, str]]:
        with self._file_lock():
            data = self.load()
            data["added"] = []
            data["hidden"] = []
            data["categoryOverrides"] = {}
            if clear_categories:
                data["categories"] = []
            self.save(data)
            return data["categories"]

    def find_by_id(self, ext_id: str) -> dict[str, Any] | None:
        data = self.load()
        for entry in data["added"]:
            if entry.get("id") == ext_id:
                return entry
        return None

    def _make_ext_id(self, resolved_path: Path, existing: list[dict[str, Any]]) -> str:
        str_path = str(resolved_path)
        for entry in existing:
            if entry.get("path") == str_path and entry.get("id"):
                return str(entry["id"])
        used = {str(e.get("id", "")) for e in existing}
        salt = 0
        while True:
            seed = str_path if salt == 0 else f"{str_path}#{salt}"
            cand = f"ext_{hashlib.sha1(seed.encode('utf-8')).hexdigest()[:8]}"
            if cand not in used:
                return cand
            salt += 1

    def add_external(
        self,
        src_path: Path,
        *,
        code: str = "",
        category: str = "",
        lane: str = "",
        topic: str = "",
        answer_path: Path | None = None,
    ) -> dict[str, Any]:
        resolved = src_path.expanduser().resolve()
        resolved_ans = answer_path.expanduser().resolve() if answer_path else None
        with self._file_lock():
            data = self.load()
            added: list[dict[str, Any]] = data["added"]
            hidden: list[str] = data["hidden"]

            ext_id = self._make_ext_id(resolved, added)
            raw_cat = str(category or lane or "").strip()
            resolved_cat = self._ensure_category_in_data(data, raw_cat)
            meta = infer_item_metadata(
                resolved,
                code=code,
                category=resolved_cat,
                topic=topic,
                answer_path=resolved_ans,
            )
            ans_path_str = meta["answerPath"]
            ans_file = f"@ext/{ext_id}/{Path(ans_path_str).name}" if ans_path_str else ""
            entry: dict[str, Any] = {
                "id": ext_id,
                "kind": meta["kind"],
                "path": str(resolved),
                "file": f"@ext/{ext_id}/{resolved.name}",
                "displayName": resolved.name,
                "code": meta["code"],
                "category": resolved_cat,
                "lane": resolved_cat,
                "topic": meta["topic"],
                "both": meta["both"],
                "answerPath": ans_path_str,
                "answerFile": ans_file,
                "addedAt": int(time.time()),
            }
            if meta["pdfKind"]:
                entry["pdfKind"] = meta["pdfKind"]

            replaced = False
            for i, old in enumerate(added):
                if old.get("id") == ext_id or old.get("path") == str(resolved):
                    added[i] = entry
                    replaced = True
                    break
            if not replaced:
                added.append(entry)

            # Unhide if previously hidden and clear any stale override
            hidden = [h for h in hidden if h not in (resolved.name, entry["file"], ext_id)]
            data["categoryOverrides"].pop(entry["file"], None)
            data["categoryOverrides"].pop(ext_id, None)
            data["added"] = added
            data["hidden"] = hidden
            self.save(data)
            return entry

    def unhide(self, names: list[str]) -> list[str]:
        if not names:
            return []
        with self._file_lock():
            data = self.load()
            to_remove = set(names)
            restored = [h for h in data["hidden"] if h in to_remove]
            if restored:
                data["hidden"] = [h for h in data["hidden"] if h not in to_remove]
                self.save(data)
            return restored

    def merged_items(
        self, slides_dir: Path
    ) -> tuple[list[dict[str, Any]], list[dict[str, Any]], list[str], list[dict[str, str]]]:
        """Merge slides_dir decks/PDFs with library.json['added'], applying overrides and excluding hidden."""
        data = self.load()
        categories: list[dict[str, str]] = data["categories"]
        cat_ids_lower = {c["id"].lower() for c in categories}
        hidden_list: list[str] = data["hidden"]
        hidden_set = set(hidden_list)
        overrides: dict[str, str] = data["categoryOverrides"]

        def resolve_added_category(entry: dict[str, Any], file_key: str) -> str:
            if file_key in overrides:
                return overrides[file_key]
            if entry["id"] in overrides:
                return overrides[entry["id"]]
            if "category" in entry:
                return str(entry.get("category") or "")
            raw_lane = str(entry.get("lane") or "")
            if raw_lane == "Other" and "other" not in cat_ids_lower:
                return ""
            return raw_lane

        added_decks: list[dict[str, Any]] = []
        added_pdfs: list[dict[str, Any]] = []
        added_resolved_paths: set[str] = set()

        for entry in data["added"]:
            p = Path(entry["path"])
            if not p.is_file():
                continue
            file_key = str(entry.get("file") or f"@ext/{entry['id']}/{p.name}")
            if file_key in hidden_set or entry["id"] in hidden_set:
                continue
            try:
                added_resolved_paths.add(str(p.resolve()))
            except Exception:
                pass
            eff_cat = resolve_added_category(entry, file_key)
            kind = entry.get("kind") or ("pdf" if p.suffix.lower() == ".pdf" else "deck")
            if kind == "pdf":
                ans_path_str = str(entry.get("answerPath") or "")
                ans_file = str(entry.get("answerFile") or "")
                if not ans_path_str or not Path(ans_path_str).is_file():
                    ans_file = ""
                added_pdfs.append(
                    {
                        "id": str(entry["id"]),
                        "file": file_key,
                        "displayName": str(entry.get("displayName") or p.name),
                        "path": str(p),
                        "kind": str(entry.get("pdfKind") or "pdf"),
                        "category": eff_cat,
                        "lane": eff_cat,
                        "code": str(entry.get("code") or ""),
                        "topic": str(entry.get("topic") or p.stem.replace("_", " ")),
                        "answerFile": ans_file,
                        "source": "added",
                    }
                )
            else:
                added_decks.append(
                    {
                        "id": str(entry["id"]),
                        "file": file_key,
                        "displayName": str(entry.get("displayName") or p.name),
                        "path": str(p),
                        "category": eff_cat,
                        "lane": eff_cat,
                        "code": str(entry.get("code") or ""),
                        "topic": str(entry.get("topic") or p.stem.replace("_", " ")),
                        "both": str(entry.get("both") or "0"),
                        "mtime": str(int(p.stat().st_mtime)),
                        "source": "added",
                    }
                )

        decks: list[dict[str, Any]] = []
        for d in parse_decks(slides_dir):
            if d["file"] in hidden_set:
                continue
            try:
                if str((slides_dir / d["file"]).resolve()) in added_resolved_paths:
                    continue
            except Exception:
                pass
            if d["file"] in overrides:
                eff_cat = overrides[d["file"]]
            else:
                eff_cat = str(d.get("category") or d.get("lane") or "")
            d["category"] = eff_cat
            d["lane"] = eff_cat
            decks.append(d)
        decks.extend(added_decks)

        pdfs: list[dict[str, Any]] = []
        for item in parse_pdfs(slides_dir):
            if item["file"] in hidden_set:
                continue
            try:
                if str((slides_dir / item["file"]).resolve()) in added_resolved_paths:
                    continue
            except Exception:
                pass
            if item["file"] in overrides:
                eff_cat = overrides[item["file"]]
            else:
                eff_cat = str(item.get("category") or item.get("lane") or "")
            item["category"] = eff_cat
            item["lane"] = eff_cat
            pdfs.append(item)
        pdfs.extend(added_pdfs)

        return decks, pdfs, hidden_list, categories

    def remove_target(
        self,
        target: str,
        slides_dir: Path,
        *,
        delete_file: bool = False,
    ) -> dict[str, Any] | None:
        raw = str(target or "").strip()
        if not raw:
            return None
        raw_lower = raw.lower()
        resolved_target: str | None = None
        if "/" in raw or raw.startswith("~"):
            try:
                resolved_target = str(Path(raw).expanduser().resolve())
            except Exception:
                resolved_target = None

        with self._file_lock():
            data = self.load()
            added: list[dict[str, Any]] = data["added"]
            hidden: list[str] = data["hidden"]
            dir_items = parse_decks(slides_dir) + parse_pdfs(slides_dir)

            added_resolved_paths: set[str] = set()
            for e in added:
                try:
                    added_resolved_paths.add(str(Path(e["path"]).resolve()))
                except Exception:
                    pass

            def _remove_dir_item(matched_dir_item: dict[str, str]) -> dict[str, Any]:
                fname = matched_dir_item["file"]
                if fname not in hidden:
                    hidden.append(fname)
                deleted = False
                if delete_file:
                    raw_path = slides_dir / fname
                    if raw_path.is_symlink():
                        try:
                            raw_path.unlink(missing_ok=True)
                            deleted = True
                        except OSError:
                            deleted = False
                    else:
                        deleted = trash_or_unlink_file(raw_path.resolve())
                data["hidden"] = hidden
                self.save(data)
                return {
                    "action": "hidden_dir",
                    "removed": matched_dir_item,
                    "deletedFile": deleted,
                }

            # 0. Disambiguation: if raw does NOT start with @ext/ or ext_ and matches an existing file in slides_dir
            #    (not shadowed by an @ext/ entry pointing to the exact same path), operate on the slides_dir item!
            if not raw.startswith("@ext/") and not raw.startswith("ext_"):
                for item in dir_items:
                    fname = item["file"]
                    fpath = str((slides_dir / fname).resolve())
                    if fpath in added_resolved_paths:
                        continue
                    if (
                        raw == fname
                        or raw_lower == fname.lower()
                        or (resolved_target and fpath == resolved_target)
                        or raw == fpath
                    ):
                        return _remove_dir_item(item)

            # 1. Check added entries
            match_idx: int | None = None
            for idx, entry in enumerate(added):
                eid = str(entry.get("id", ""))
                efile = str(entry.get("file", ""))
                dname = str(entry.get("displayName", ""))
                epath = str(entry.get("path", ""))
                ecode = str(entry.get("code", ""))
                if (
                    raw == eid
                    or raw == efile
                    or raw == dname
                    or (resolved_target and epath == resolved_target)
                    or raw == epath
                    or (ecode and raw_lower == ecode.lower())
                ):
                    match_idx = idx
                    break

            if match_idx is not None:
                removed_entry = added.pop(match_idx)
                data["added"] = added
                data["categoryOverrides"].pop(str(removed_entry.get("file") or ""), None)
                data["categoryOverrides"].pop(str(removed_entry.get("id") or ""), None)
                self.save(data)
                out: dict[str, Any] = {
                    "action": "removed_added",
                    "removed": removed_entry,
                    "deletedFile": False,
                }
                if delete_file:
                    out["warning"] = "External original files are never deleted; removed from library only"
                return out

            # 2. Check slides_dir decks & PDFs (including code fallback)
            for item in dir_items:
                fname = item["file"]
                fpath = str((slides_dir / fname).resolve())
                fcode = item.get("code", "")
                if (
                    raw == fname
                    or raw_lower == fname.lower()
                    or (resolved_target and fpath == resolved_target)
                    or raw == fpath
                    or (fcode and raw_lower == fcode.lower())
                ):
                    return _remove_dir_item(item)

            return None

    def restore_target(self, target: str = "", *, restore_all: bool = False, slides_dir: Path | None = None) -> list[str]:
        with self._file_lock():
            data = self.load()
            hidden: list[str] = data["hidden"]
            if restore_all:
                restored = list(hidden)
                if restored:
                    data["hidden"] = []
                    self.save(data)
                return restored

            raw = str(target or "").strip()
            if not raw:
                return []
            raw_lower = raw.lower()
            resolved_name: str | None = None
            if "/" in raw or raw.startswith("~"):
                try:
                    resolved_name = Path(raw).expanduser().resolve().name
                except Exception:
                    resolved_name = None

            # Exact or case-insensitive filename match
            matched = [
                h
                for h in hidden
                if h == raw or h.lower() == raw_lower or (resolved_name and h == resolved_name)
            ]

            # Fallback: match by code or stem substring
            if not matched and slides_dir is not None:
                dir_items = parse_decks(slides_dir) + parse_pdfs(slides_dir)
                code_files = {
                    item["file"]
                    for item in dir_items
                    if item.get("code") and item["code"].lower() == raw_lower
                }
                matched = [h for h in hidden if h in code_files]
            if not matched:
                matched = [h for h in hidden if raw_lower in h.lower()]

            if matched:
                matched_set = set(matched)
                data["hidden"] = [h for h in hidden if h not in matched_set]
                self.save(data)
            return matched


def safe_int(value: Any, default: int = 0) -> int:
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def _validate_slide_rect(raw: Any) -> dict[str, float] | None:
    if not isinstance(raw, dict):
        return None
    try:
        left = float(raw["left"])
        top = float(raw["top"])
        width = float(raw["width"])
        height = float(raw["height"])
    except (KeyError, TypeError, ValueError):
        return None
    if not (
        math.isfinite(left)
        and math.isfinite(top)
        and math.isfinite(width)
        and math.isfinite(height)
    ):
        return None
    if width <= 0.1 or height <= 0.1:
        return None
    return {
        "left": round(left, 6),
        "top": round(top, 6),
        "width": round(width, 6),
        "height": round(height, 6),
    }


def clamp_viewport(
    src: dict[str, Any] | None,
    current: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Validate and clamp synchronized pinch-to-zoom viewport state."""
    base = current or {"scale": 1.0, "offsetX": 0.0, "offsetY": 0.0}
    scale = float(base.get("scale", 1.0))
    offset_x = float(base.get("offsetX", 0.0))
    offset_y = float(base.get("offsetY", 0.0))
    slide_rect = _validate_slide_rect(base.get("slideRect")) if isinstance(base, dict) else None

    if isinstance(src, dict):
        if "scale" in src:
            try:
                s = float(src["scale"])
                if math.isfinite(s):
                    scale = max(1.0, min(4.0, s))
            except (TypeError, ValueError):
                pass
        if "offsetX" in src:
            try:
                ox = float(src["offsetX"])
                if math.isfinite(ox):
                    offset_x = ox
            except (TypeError, ValueError):
                pass
        if "offsetY" in src:
            try:
                oy = float(src["offsetY"])
                if math.isfinite(oy):
                    offset_y = oy
            except (TypeError, ValueError):
                pass
        if "slideRect" in src:
            if src["slideRect"] is None:
                slide_rect = None
            else:
                validated_sr = _validate_slide_rect(src["slideRect"])
                if validated_sr is not None:
                    slide_rect = validated_sr

    scale = max(1.0, min(4.0, scale))
    max_off = 0.5 * (scale - 1.0)
    offset_x = max(-max_off, min(max_off, offset_x))
    offset_y = max(-max_off, min(max_off, offset_y))
    if abs(offset_x) < 1e-9:
        offset_x = 0.0
    if abs(offset_y) < 1e-9:
        offset_y = 0.0
    if abs(scale - 1.0) < 1e-9:
        scale = 1.0
        offset_x = 0.0
        offset_y = 0.0
    out: dict[str, Any] = {
        "scale": round(scale, 6),
        "offsetX": round(offset_x, 6),
        "offsetY": round(offset_y, 6),
    }
    if slide_rect is not None:
        out["slideRect"] = slide_rect
    return out


ALLOWED_BLANK_MODES = ("none", "black", "white")
MAX_TIMER_SECONDS = 86400.0


def default_blank_state() -> dict[str, str]:
    return {"mode": "none"}


def normalize_blank_mode(raw: Any, current: str = "none") -> str | None:
    if raw is None:
        return None
    val = str(raw).strip().lower()
    if val in ("none", "off", "clear"):
        return "none"
    if val in ("black", "white"):
        return val
    if val == "toggle":
        cur = str(current or "none").strip().lower()
        return "none" if cur in ("black", "white") else "black"
    return None


def safe_float(value: Any, default: float = 0.0) -> float:
    try:
        f = float(value)
        return f if math.isfinite(f) else default
    except (TypeError, ValueError):
        return default


def default_timer_state() -> dict[str, Any]:
    return {
        "active": False,
        "running": False,
        "endsAt": 0.0,
        "remainingSec": 0.0,
        "totalSec": 0.0,
        "label": "",
    }


def normalize_timer_state(
    raw: Any,
    prev: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Validate and normalize synchronized classroom countdown timer state."""
    base = prev if isinstance(prev, dict) else default_timer_state()
    if not isinstance(raw, dict):
        return snapshot_timer_state(base)

    active = bool(raw["active"]) if "active" in raw else bool(base.get("active", False))
    running = bool(raw["running"]) if "running" in raw else bool(base.get("running", False))
    ends_at = max(0.0, safe_float(raw.get("endsAt"), safe_float(base.get("endsAt"), 0.0)))
    remaining_sec = max(
        0.0,
        min(
            MAX_TIMER_SECONDS,
            safe_float(raw.get("remainingSec"), safe_float(base.get("remainingSec"), 0.0)),
        ),
    )
    total_sec = max(
        0.0,
        min(
            MAX_TIMER_SECONDS,
            safe_float(raw.get("totalSec"), safe_float(base.get("totalSec"), 0.0)),
        ),
    )
    if "label" in raw and raw["label"] is not None:
        label = str(raw["label"]).strip()[:48]
    else:
        label = str(base.get("label", "")).strip()[:48]

    if not active:
        return default_timer_state()

    now = time.time()
    if running:
        if ends_at <= 0.0 and remaining_sec > 0.0:
            ends_at = now + remaining_sec
        if ends_at > 0.0:
            remaining_sec = max(0.0, min(MAX_TIMER_SECONDS, ends_at - now))
        if total_sec <= 0.0:
            total_sec = remaining_sec
    else:
        if "remainingSec" not in raw and ends_at > 0.0:
            remaining_sec = max(0.0, min(MAX_TIMER_SECONDS, ends_at - now))
        ends_at = 0.0
        if total_sec < remaining_sec:
            total_sec = remaining_sec

    return {
        "active": True,
        "running": bool(running),
        "endsAt": round(ends_at, 3),
        "remainingSec": round(remaining_sec, 3),
        "totalSec": round(total_sec, 3),
        "label": label,
    }


def snapshot_timer_state(timer: dict[str, Any] | None) -> dict[str, Any]:
    """Return a clean timer snapshot with up-to-date remainingSec when running."""
    if not isinstance(timer, dict) or not timer.get("active"):
        return default_timer_state()
    running = bool(timer.get("running", False))
    ends_at = max(0.0, safe_float(timer.get("endsAt"), 0.0))
    total_sec = max(0.0, min(MAX_TIMER_SECONDS, safe_float(timer.get("totalSec"), 0.0)))
    if running and ends_at > 0.0:
        remaining_sec = max(0.0, min(MAX_TIMER_SECONDS, ends_at - time.time()))
    else:
        remaining_sec = max(0.0, min(MAX_TIMER_SECONDS, safe_float(timer.get("remainingSec"), 0.0)))
    return {
        "active": True,
        "running": running,
        "endsAt": round(ends_at, 3) if running else 0.0,
        "remainingSec": round(remaining_sec, 3),
        "totalSec": round(total_sec, 3),
        "label": str(timer.get("label") or "").strip()[:48],
    }


def canonicalize_query(query: str) -> str:
    """Sort and normalize non-role/non-host query parameters so identical routes share one key."""
    cleaned = str(query or "").lstrip("?").strip()
    if not cleaned:
        return ""
    pairs = urllib.parse.parse_qsl(cleaned, keep_blank_values=False)
    pairs = [(k, v) for k, v in pairs if k not in ("role", "host", "token")]
    pairs.sort(key=lambda kv: (kv[0], kv[1]))
    return urllib.parse.urlencode(pairs)


def normalize_deck_path(raw_deck: str) -> str:
    """Normalize a deck path to decoded, slash-stripped canonical form (handles %40ext/... vs @ext/...)."""
    s = str(raw_deck or "").strip()
    if not s or s == "*":
        return s
    if "%" in s:
        decoded = urllib.parse.unquote(s)
        if decoded.startswith(("%40ext/", "%40ext%2F", "%40ext%2f")):
            decoded = urllib.parse.unquote(decoded)
        s = decoded
    if s.startswith("/slides/"):
        s = s[len("/slides/") :]
    return s.lstrip("/")


def canonicalize_state_key(raw_key: str) -> str:
    key = str(raw_key or "").strip()
    if not key or key == "*":
        return key
    if "?" in key:
        deck_part, query_part = key.split("?", 1)
        deck_part = normalize_deck_path(deck_part)
        cq = canonicalize_query(query_part)
        return f"{deck_part}?{cq}" if cq else deck_part
    return normalize_deck_path(key)


def normalize_slide_key(raw_key: Any, reveal_state: dict[str, Any] | None = None) -> str:
    """Normalize a slide key to canonical 'h-v' form, never producing 'None' or ''."""
    if raw_key is not None:
        s = str(raw_key).strip()
        if "slide::" in s:
            s = s.rsplit("slide::", 1)[-1].strip()
        if s:
            if s.isdigit():
                return f"{s}-0"
            return s
    if isinstance(reveal_state, dict):
        h = safe_int(reveal_state.get("indexh", 0), 0)
        v = safe_int(reveal_state.get("indexv", 0), 0)
        return f"{h}-{v}"
    return "0-0"


def effective_slide_key(state_key: str, state: dict[str, Any] | None) -> str:
    """Return canonical active slide key: board:<page>, pdf:page-<n>, or <h>-<v>."""
    if isinstance(state, dict):
        board = state.get("board")
        if isinstance(board, dict) and board.get("active"):
            pidx = max(0, safe_int(board.get("pageIndex", 0), 0))
            return f"board:{pidx}"
        base_deck = state_key.split("?", 1)[0].strip().lower()
        if base_deck.endswith(".pdf"):
            pdf_page = max(0, safe_int(state.get("pdfPage", 0), 0))
            return f"pdf:page-{pdf_page}"
        rev = state.get("reveal")
        if isinstance(rev, dict):
            h = max(0, safe_int(rev.get("indexh", 0), 0))
            v = max(0, safe_int(rev.get("indexv", 0), 0))
            return f"{h}-{v}"
    base_deck = state_key.split("?", 1)[0].strip().lower()
    if base_deck.endswith(".pdf"):
        return "pdf:page-0"
    return "0-0"


def normalize_card_slide_key(
    raw_key: Any,
    state_key: str = "",
    state: dict[str, Any] | None = None,
) -> str:
    """Normalize an injected-card slideKey to canonical 'board:<n>', 'pdf:page-<n>', or '<h>-<v>'."""
    if raw_key is None:
        return effective_slide_key(state_key, state)
    s = str(raw_key).strip()
    if not s:
        return effective_slide_key(state_key, state)
    if "::board::" in s:
        tail = s.rsplit("::board::", 1)[-1].strip()
        return f"board:{max(0, safe_int(tail, 0))}"
    if "::pdf::" in s:
        tail = s.rsplit("::pdf::", 1)[-1].strip()
        return f"pdf:page-{max(0, safe_int(tail, 0))}"
    if "slide::" in s:
        s = s.rsplit("slide::", 1)[-1].strip()
        if not s:
            return effective_slide_key(state_key, state)
    m_board = re.fullmatch(r"board[:\-](\d+)", s, flags=re.I)
    if m_board:
        return f"board:{max(0, int(m_board.group(1)))}"
    m_pdf = re.fullmatch(r"pdf(?::page-|[:\-])(\d+)", s, flags=re.I)
    if m_pdf:
        return f"pdf:page-{max(0, int(m_pdf.group(1)))}"
    if s.isdigit():
        return f"{int(s)}-0"
    return s


def _default_card_position(existing_cards: list[dict[str, Any]]) -> tuple[float, float]:
    """Pick an uncluttered default (x, y) position, staggering when multiple cards share a slide."""
    n = len(existing_cards)
    base_x = 0.58 - (n % 3) * 0.06
    base_y = 0.08 + (n % 5) * 0.12
    x = max(0.02, min(0.85, round(base_x, 4)))
    y = max(0.02, min(0.85, round(base_y, 4)))
    # Nudge further if an existing card is nearly at the exact same spot
    for _ in range(6):
        collision = False
        for c in existing_cards:
            cx = safe_float(c.get("x"), -1.0)
            cy = safe_float(c.get("y"), -1.0)
            if abs(cx - x) < 0.025 and abs(cy - y) < 0.025:
                collision = True
                break
        if not collision:
            break
        x = max(0.02, min(0.85, round(x - 0.04 if x > 0.12 else x + 0.05, 4)))
        y = max(0.02, min(0.85, round(y + 0.06 if y < 0.75 else 0.06, 4)))
    return (x, y)


def normalize_card(
    raw: dict[str, Any],
    *,
    existing: dict[str, Any] | None = None,
    existing_slide_cards: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Validate and normalize an injected AI card dict."""
    base = existing if isinstance(existing, dict) else {}
    raw_id = raw.get("id")
    card_id = str(raw_id).strip() if isinstance(raw_id, str) and raw_id.strip() else str(base.get("id") or "")
    if not card_id:
        card_id = f"card_{uuid.uuid4().hex[:8]}"

    raw_kind = raw.get("kind")
    if raw_kind is not None and str(raw_kind).strip():
        kind = str(raw_kind).strip().lower()
    else:
        kind = str(base.get("kind") or "text").strip().lower()
    if kind not in CARD_ALLOWED_KINDS:
        kind = "text"

    if "title" in raw and raw["title"] is not None:
        title = str(raw["title"]).strip()[:120]
    else:
        title = str(base.get("title") or "").strip()[:120]

    if "content" in raw and raw["content"] is not None:
        content = str(raw["content"])[:65536]
    else:
        content = str(base.get("content") or "")[:65536]

    def_x, def_y = (
        (safe_float(base.get("x"), 0.58), safe_float(base.get("y"), 0.08))
        if base
        else _default_card_position(existing_slide_cards or [])
    )
    raw_x = raw.get("x")
    raw_y = raw.get("y")
    raw_w = raw.get("w")
    default_w = safe_float(base.get("w"), 0.42 if kind == "svg" else 0.38)
    w = max(0.18, min(0.90, safe_float(raw_w, default_w) if raw_w is not None else default_w))
    max_x = max(0.015, 0.985 - w)
    x = max(0.015, min(max_x, safe_float(raw_x, def_x) if raw_x is not None else def_x))
    y = max(0.015, min(0.85, safe_float(raw_y, def_y) if raw_y is not None else def_y))

    raw_theme = raw.get("theme")
    if raw_theme is not None and str(raw_theme).strip():
        theme = str(raw_theme).strip().lower()
    else:
        theme = str(base.get("theme") or "light").strip().lower()
    if theme not in CARD_ALLOWED_THEMES:
        theme = "light"

    is_preview = (
        _parse_bool_flag(raw.get("preview"), default=False)
        or _parse_bool_flag(raw.get("teacherOnly"), default=False)
        or _parse_bool_flag(raw.get("teacher_only"), default=False)
    )
    if is_preview:
        published = False
    elif "published" in raw and raw["published"] is not None:
        published = _parse_bool_flag(raw["published"], default=True)
    elif base:
        published = _parse_bool_flag(base.get("published"), default=True)
    else:
        published = True

    created_at = safe_float(base.get("createdAt"), 0.0)
    if created_at <= 0.0:
        created_at = safe_float(raw.get("createdAt"), time.time())
        if created_at <= 0.0:
            created_at = time.time()

    return {
        "id": card_id,
        "kind": kind,
        "title": title,
        "content": content,
        "x": round(x, 4),
        "y": round(y, 4),
        "w": round(w, 4),
        "theme": theme,
        "published": published,
        "createdAt": round(created_at, 3),
    }


def filter_cards_for_stage(cards_by_slide: dict[str, list[dict[str, Any]]]) -> dict[str, list[dict[str, Any]]]:
    """Return a copy of cards_by_slide containing ONLY published cards (never leak teacher previews!)."""
    out: dict[str, list[dict[str, Any]]] = {}
    if not isinstance(cards_by_slide, dict):
        return out
    for skey, clist in cards_by_slide.items():
        if not isinstance(clist, list):
            continue
        pub = [c for c in clist if isinstance(c, dict) and c.get("published", True) is not False]
        if pub:
            out[skey] = pub
    return out


def count_cards(cards_by_slide: dict[str, list[dict[str, Any]]], *, published_only: bool = False) -> int:
    if not isinstance(cards_by_slide, dict):
        return 0
    total = 0
    for clist in cards_by_slide.values():
        if not isinstance(clist, list):
            continue
        if published_only:
            total += sum(1 for c in clist if isinstance(c, dict) and c.get("published", True) is not False)
        else:
            total += sum(1 for c in clist if isinstance(c, dict))
    return total


def _find_card_in_state(
    state: dict[str, Any],
    card_id: str,
    preferred_slide_key: str | None = None,
) -> tuple[str | None, int, dict[str, Any] | None]:
    cards_map = state.setdefault("cards", {})
    if preferred_slide_key and preferred_slide_key in cards_map:
        clist = cards_map[preferred_slide_key]
        for idx, c in enumerate(clist):
            if isinstance(c, dict) and c.get("id") == card_id:
                return (preferred_slide_key, idx, c)
    for skey, clist in cards_map.items():
        if not isinstance(clist, list):
            continue
        for idx, c in enumerate(clist):
            if isinstance(c, dict) and c.get("id") == card_id:
                return (skey, idx, c)
    return (None, -1, None)


def _parse_bool_flag(val: Any, default: bool = False) -> bool:
    if val is None:
        return default
    if isinstance(val, bool):
        return val
    s = str(val).strip().lower()
    if s in ("1", "true", "yes", "on"):
        return True
    if s in ("0", "false", "no", "off"):
        return False
    return default


def _sanitize_points(raw_pts: Any) -> list[list[float]]:
    if not isinstance(raw_pts, list):
        return []
    clean: list[list[float]] = []
    for pt in raw_pts:
        if not isinstance(pt, (list, tuple)) or len(pt) < 2:
            continue
        try:
            x = float(pt[0])
            y = float(pt[1])
        except (TypeError, ValueError):
            continue
        if not (math.isfinite(x) and math.isfinite(y)):
            continue
        if len(pt) >= 3:
            try:
                p = float(pt[2])
                if not math.isfinite(p):
                    p = 0.5
            except (TypeError, ValueError):
                p = 0.5
            clean.append([x, y, p])
        else:
            clean.append([x, y])
    return clean


def _sanitize_stroke(raw: Any) -> dict[str, Any] | None:
    """Validate and sanitize a single stroke or diagram object; drops invalid/non-finite entries."""
    if not isinstance(raw, dict):
        return None

    out: dict[str, Any] = {}
    raw_id = raw.get("id")
    out["id"] = str(raw_id).strip() if raw_id is not None and str(raw_id).strip() else f"s_{uuid.uuid4().hex[:8]}"

    raw_tool = raw.get("tool")
    tool = str(raw_tool).strip() if raw_tool is not None and str(raw_tool).strip() else "pen"
    out["tool"] = tool

    if raw.get("kind") is not None:
        out["kind"] = str(raw["kind"]).strip()
    if raw.get("type") is not None:
        out["type"] = str(raw["type"]).strip()

    raw_color = raw.get("color")
    out["color"] = str(raw_color).strip() if raw_color is not None and str(raw_color).strip() else "#151B3C"

    size_val = safe_float(raw.get("size"), 3.4)
    out["size"] = max(0.5, min(200.0, size_val if size_val > 0 else 3.4))

    if "lineWidth" in raw and raw["lineWidth"] is not None:
        lw_val = safe_float(raw.get("lineWidth"), out["size"])
        out["lineWidth"] = max(0.5, min(200.0, lw_val if lw_val > 0 else out["size"]))

    has_valid_geom = False
    if "points" in raw:
        pts = _sanitize_points(raw.get("points"))
        if pts:
            out["points"] = pts
            has_valid_geom = True

    # Optional explicit diagram box / line endpoints
    for coord_group in (("x1", "y1", "x2", "y2"), ("x", "y", "w", "h")):
        if all(k in raw and raw[k] is not None for k in coord_group):
            try:
                vals = [float(raw[k]) for k in coord_group]
            except (TypeError, ValueError):
                vals = []
            if len(vals) == 4 and all(math.isfinite(v) for v in vals):
                for k, v in zip(coord_group, vals):
                    out[k] = v
                has_valid_geom = True

    if not has_valid_geom:
        return None

    if "rows" in raw and raw["rows"] is not None:
        out["rows"] = max(1, min(64, safe_int(raw["rows"], 1)))
    if "cols" in raw and raw["cols"] is not None:
        out["cols"] = max(1, min(64, safe_int(raw["cols"], 1)))
    if "label" in raw and raw["label"] is not None:
        out["label"] = str(raw["label"])[:200]
    if "items" in raw and isinstance(raw["items"], list):
        out["items"] = [str(it)[:120] for it in raw["items"][:64] if it is not None]

    return out


def _sanitize_strokes(raw_list: Any) -> list[dict[str, Any]]:
    if not isinstance(raw_list, list):
        return []
    out: list[dict[str, Any]] = []
    for item in raw_list:
        cleaned = _sanitize_stroke(item)
        if cleaned is not None:
            out.append(cleaned)
    return out


def _split_strokes_and_diagrams(items: list[dict[str, Any]] | None) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    ink: list[dict[str, Any]] = []
    diagrams: list[dict[str, Any]] = []
    for item in _sanitize_strokes(items):
        tool = str(item.get("tool") or item.get("kind") or item.get("type") or "pen").strip().lower()
        if tool in DIAGRAM_STROKE_TOOLS:
            diagrams.append(item)
        else:
            ink.append(item)
    return (ink, diagrams)


def _sort_slide_keys(keys: set[str]) -> list[str]:
    def key_fn(s: str) -> tuple[int, int, int, str]:
        m = re.fullmatch(r"(\d+)-(\d+)", s)
        if m:
            return (0, int(m.group(1)), int(m.group(2)), s)
        return (1, 0, 0, s)

    return sorted(keys, key=key_fn)


def _build_pdf_content_disposition(filename: str) -> str:
    ascii_fallback = re.sub(r"[^A-Za-z0-9._-]+", "_", filename).strip("._") or "slidepad-notes.pdf"
    if not ascii_fallback.lower().endswith(".pdf"):
        ascii_fallback += ".pdf"
    utf8_quoted = urllib.parse.quote(filename, safe="")
    return f"attachment; filename=\"{ascii_fallback}\"; filename*=UTF-8''{utf8_quoted}"


def encode_deck_path(deck: str) -> str:
    return "/".join(urllib.parse.quote(seg, safe="@") for seg in deck.lstrip("/").split("/"))


_REVEAL_CDN_RE = re.compile(
    r"https?://(?:"
    r"cdnjs\.cloudflare\.com/ajax/libs/reveal\.js/[^/\"'\s]+"
    r"|(?:cdn\.jsdelivr\.net/npm|unpkg\.com)/reveal\.js@[^/\"'\s]+(?:/dist)?"
    r")/([^\"'\s>]+)",
    flags=re.IGNORECASE,
)
_KATEX_CDN_RE = re.compile(
    r"https?://(?:"
    r"cdn\.jsdelivr\.net/npm/katex@[^/\"'\s]+/dist"
    r"|unpkg\.com/katex@[^/\"'\s]+/dist"
    r"|cdnjs\.cloudflare\.com/ajax/libs/KaTeX/[^/\"'\s]+"
    r")/([^\"'\s>]+)",
    flags=re.IGNORECASE,
)
_HTML_ATTR_RE = re.compile(
    r"""(\s+)([a-zA-Z_:][\w:.-]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`/]+)))?"""
)
_EXTERNAL_HTTP_URL_RE = re.compile(
    r"^https?://(?!localhost(?::|/|$)|127\.0\.0\.1(?::|/|$))",
    flags=re.IGNORECASE,
)
_EXTERNAL_SCRIPT_RE = re.compile(
    r"<script\b([^>]*\bsrc\s*=\s*([\"'])(https?://(?!localhost(?::|/|$)|127\.0\.0\.1(?::|/|$))[^\"']+)\2[^>]*)>(\s*</script>)?",
    flags=re.IGNORECASE,
)
_EXTERNAL_LINK_RE = re.compile(
    r"<link\b([^>]*?)(/?)>",
    flags=re.IGNORECASE,
)
_PYODIDE_URL_RE = re.compile(r"/pyodide(?:\.min)?\.js(?:[?#]|$)", flags=re.IGNORECASE)
_PYODIDE_ASYNC_SHIM = (
    '<script data-slidepad-pyodide-shim="1">'
    "(function(){"
    'if(typeof window.loadPyodide==="function")return;'
    "var el=document.currentScript&&document.currentScript.previousElementSibling;"
    "var q=[],done=false,err=null;"
    "function finish(e){"
    "if(done)return;done=true;err=e||null;"
    "var real=window.loadPyodide,list=q;q=[];"
    "for(var i=0;i<list.length;i++){"
    "var it=list[i];"
    'if(!err&&typeof real==="function"&&real!==shim){'
    "try{Promise.resolve(real.apply(window,it.a)).then(it.r,it.j);}"
    "catch(ex){it.j(ex);}"
    "}else{"
    'it.j(err||new Error("Python runtime download unavailable"));'
    "}"
    "}"
    "}"
    "function shim(){"
    "var a=Array.prototype.slice.call(arguments);"
    "if(done){"
    "var real=window.loadPyodide;"
    'if(!err&&typeof real==="function"&&real!==shim)return real.apply(window,a);'
    'return Promise.reject(err||new Error("Python runtime download unavailable"));'
    "}"
    "return new Promise(function(r,j){q.push({a:a,r:r,j:j});});"
    "}"
    "window.loadPyodide=shim;"
    "if(el){"
    'el.addEventListener("load",function(){finish(null);},{once:true});'
    'el.addEventListener("error",function(){finish(new Error("Python runtime download unavailable"));},{once:true});'
    "}else{"
    'finish(new Error("Python runtime download unavailable"));'
    "}"
    "})();"
    "</script>"
)


def _resolve_vendor_rel(vendor_root: Path, rel: str, prefix: str = "") -> str | None:
    cleaned = rel.lstrip("/").split("?", 1)[0]
    if not cleaned:
        return None
    candidates = [cleaned]
    if cleaned.endswith(".js") and not cleaned.endswith(".min.js"):
        candidates.append(cleaned[:-3] + ".min.js")
    elif cleaned.endswith(".css") and not cleaned.endswith(".min.css"):
        candidates.append(cleaned[:-4] + ".min.css")
    for cand in candidates:
        full_rel = f"{prefix}/{cand}" if prefix else cand
        try:
            path = (vendor_root / full_rel).resolve()
        except Exception:
            continue
        if path.is_file() and path.is_relative_to(vendor_root):
            return f"/__slidepad__/vendor/{full_rel}"
    return None


def _rewrite_external_stylesheet(match: re.Match[str]) -> str:
    attrs = match.group(1)
    self_close = match.group(2)

    rel_val = ""
    href_val = ""
    media_match: re.Match[str] | None = None
    media_val = ""
    has_onload = False

    for am in _HTML_ATTR_RE.finditer(attrs):
        name_lower = am.group(2).lower()
        val = (
            am.group(3)
            if am.group(3) is not None
            else (am.group(4) if am.group(4) is not None else (am.group(5) or ""))
        )
        if name_lower == "rel":
            rel_val = val.strip().lower()
        elif name_lower == "href":
            href_val = val.strip()
        elif name_lower == "media":
            media_match = am
            media_val = val.strip().lower()
        elif name_lower == "onload":
            has_onload = True

    if rel_val != "stylesheet" or has_onload:
        return match.group(0)
    if not _EXTERNAL_HTTP_URL_RE.match(href_val):
        return match.group(0)

    if media_match is None:
        new_attrs = f'{attrs.rstrip()} media="print" onload="this.media=\'all\'"'
    elif media_val in ("all", "screen"):
        ws = media_match.group(1)
        replaced = (attrs[: media_match.start()] + f'{ws}media="print"' + attrs[media_match.end() :]).rstrip()
        new_attrs = f"{replaced} onload=\"this.media='{media_val}'\""
    else:
        return match.group(0)

    return f"<link{new_attrs}{self_close}>"


def rewrite_blocking_cdns(raw: str) -> str:
    """In-memory only:
    1) Rewrite Reveal.js & KaTeX CDN URLs to local `/__slidepad__/vendor/...` when bundled
       locally, eliminating school Wi-Fi CDN timeouts completely.
    2) Rewrite any remaining external `<script src="https?://...">` tags (e.g. Pyodide on
       cdn.jsdelivr.net) to `async` (removing `defer` if present) so `DOMContentLoaded`,
       Reveal.js initialization, `sync-overlay.js`, and iPad `WKUserScript(.atDocumentEnd)`
       fire immediately without waiting for blocked CDNs. For `pyodide.js`, attach a tiny
       `window.loadPyodide` promise-queue shim so online Python cells still boot seamlessly
       and decks calling `loadPyodide()` directly never throw `ReferenceError`.
    3) Make any remaining un-vendored external `<link rel="stylesheet" href="https?://...">`
       non-blocking via `media="print" onload="this.media='all'"`.
    """
    if VENDOR_DIR.is_dir():
        vendor_root = VENDOR_DIR.resolve()

        def _replace_reveal(match: re.Match[str]) -> str:
            return _resolve_vendor_rel(vendor_root, match.group(1)) or match.group(0)

        def _replace_katex(match: re.Match[str]) -> str:
            return _resolve_vendor_rel(vendor_root, match.group(1), prefix="katex") or match.group(0)

        raw = _REVEAL_CDN_RE.sub(_replace_reveal, raw)
        raw = _KATEX_CDN_RE.sub(_replace_katex, raw)

    def _replace_external_script(match: re.Match[str]) -> str:
        attrs = match.group(1)
        url = match.group(3)
        closing = match.group(4) or ""

        has_async = False
        rebuilt: list[str] = []
        last_end = 0
        for am in _HTML_ATTR_RE.finditer(attrs):
            rebuilt.append(attrs[last_end : am.start()])
            name_lower = am.group(2).lower()
            if name_lower == "defer":
                last_end = am.end()
                continue
            if name_lower == "async":
                has_async = True
            rebuilt.append(am.group(0))
            last_end = am.end()
        rebuilt.append(attrs[last_end:])
        new_attrs = "".join(rebuilt)
        if not has_async:
            new_attrs = " async" + new_attrs

        tag = f"<script{new_attrs}>{closing}"
        if (
            closing
            and _PYODIDE_URL_RE.search(url)
            and not raw[match.end() :].lstrip().startswith("<script data-slidepad-pyodide-shim=")
        ):
            tag += _PYODIDE_ASYNC_SHIM
        return tag

    raw = _EXTERNAL_SCRIPT_RE.sub(_replace_external_script, raw)
    raw = _EXTERNAL_LINK_RE.sub(_rewrite_external_stylesheet, raw)
    return raw


def inject_overlay_html(raw: str) -> str:
    """Rewrite blocking CDN assets & inject SlidePad overlay right before the LAST </body> tag."""
    raw = rewrite_blocking_cdns(raw)
    if INJECT_MARKER in raw:
        return raw
    matches = list(re.finditer(r"</body>", raw, flags=re.IGNORECASE))
    if matches:
        last = matches[-1]
        return raw[: last.start()] + INJECT_SNIPPET + raw[last.start() :]
    return raw + INJECT_SNIPPET


def safe_deck_storage_name(deck_key: str) -> str:
    raw = deck_key.strip("/")
    digest = hashlib.sha1(raw.encode("utf-8")).hexdigest()[:8]
    cleaned = re.sub(r"[^\w.\-]+", "_", raw, flags=re.UNICODE).strip("._")
    if len(cleaned) > 80:
        cleaned = cleaned[:80].rstrip("._")
    base = cleaned or "deck"
    return f"{base}_{digest}"


class DeckStateStore:
    """Session-only (in-memory) board ink, scratchpad & curtain state per deck.

    Disk persistence is disabled by default so every class starts clean; pass
    persist=True (--persist) to opt into JSON persistence.
    """

    def __init__(self, data_dir: Path | None = None, persist: bool = False) -> None:
        self.persist = bool(persist)
        self.data_dir = data_dir
        if self.persist and self.data_dir is not None:
            self.data_dir.mkdir(parents=True, exist_ok=True)
        self._cache: dict[str, dict[str, Any]] = {}
        self._save_tasks: dict[str, asyncio.Task[None]] = {}
        self._dirty: set[str] = set()

    def _default_state(self) -> dict[str, Any]:
        return {
            "reveal": {"indexh": 0, "indexv": 0, "indexf": -1, "overview": False},
            "pdfPage": 0,
            "strokes": {},  # slideKey ("h-v" or "pdf-N") -> list of stroke dicts
            "cards": {},  # RAM-only session cards: slideKey ("0-0", "pdf:page-0", "board:0") -> list of card dicts
            "board": {
                "active": False,
                "bg": "grid",  # "grid" | "white" | "dark"
                "pageIndex": 0,
                "pages": [[]],  # list of stroke lists
            },
            "curtain": {
                "enabled": False,
                "fraction": 0.55,
            },
            "viewport": {
                "scale": 1.0,
                "offsetX": 0.0,
                "offsetY": 0.0,
            },
        }

    def get(self, deck_key: str) -> dict[str, Any]:
        if deck_key in self._cache:
            st = self._cache[deck_key]
            if "cards" not in st or not isinstance(st["cards"], dict):
                st["cards"] = {}
            return st
        if self.persist and self.data_dir is not None:
            path = self.data_dir / f"{safe_deck_storage_name(deck_key)}.json"
            if not path.is_file():
                legacy_name = re.sub(r"[^a-zA-Z0-9._-]+", "_", deck_key.strip("/")) or "default_deck"
                legacy_path = self.data_dir / f"{legacy_name}.json"
                if legacy_path.is_file():
                    try:
                        legacy_data = json.loads(legacy_path.read_text(encoding="utf-8"))
                        if isinstance(legacy_data, dict) and legacy_data.get("deck") == deck_key:
                            path = legacy_path
                    except Exception:
                        pass
            if path.is_file():
                try:
                    loaded = json.loads(path.read_text(encoding="utf-8"))
                    state = self._default_state()
                    if isinstance(loaded, dict):
                        if "pdfPage" in loaded:
                            state["pdfPage"] = max(0, safe_int(loaded.get("pdfPage", 0), 0))
                        if isinstance(loaded.get("strokes"), dict):
                            state["strokes"] = loaded["strokes"]
                        if isinstance(loaded.get("board"), dict):
                            b = loaded["board"]
                            bg = b.get("bg", "grid")
                            state["board"]["bg"] = bg if bg in ("grid", "white", "dark") else "grid"
                            pages = b.get("pages")
                            if isinstance(pages, list) and len(pages) > 0:
                                state["board"]["pages"] = pages[:MAX_BOARD_PAGES]
                            pidx = safe_int(b.get("pageIndex", 0), 0)
                            state["board"]["pageIndex"] = min(
                                max(0, pidx),
                                len(state["board"]["pages"]) - 1,
                            )
                        if isinstance(loaded.get("curtain"), dict):
                            c = loaded["curtain"]
                            state["curtain"]["enabled"] = bool(c.get("enabled", False))
                            try:
                                frac = float(c.get("fraction", 0.55))
                                if math.isfinite(frac):
                                    state["curtain"]["fraction"] = max(
                                        CURTAIN_MIN_FRACTION, min(CURTAIN_MAX_FRACTION, frac)
                                    )
                            except (TypeError, ValueError):
                                pass
                    self._cache[deck_key] = state
                    return state
                except Exception:
                    pass
        state = self._default_state()
        self._cache[deck_key] = state
        return state

    def _write_state_sync(self, deck_key: str) -> None:
        if not self.persist or self.data_dir is None:
            self._dirty.discard(deck_key)
            return
        state = self._cache.get(deck_key)
        if not state:
            self._dirty.discard(deck_key)
            return
        self.data_dir.mkdir(parents=True, exist_ok=True)
        path = self.data_dir / f"{safe_deck_storage_name(deck_key)}.json"
        payload = {
            "deck": deck_key,
            "savedAt": int(time.time()),
            "pdfPage": state.get("pdfPage", 0),
            "strokes": state["strokes"],
            "board": {
                "bg": state["board"]["bg"],
                "pageIndex": state["board"]["pageIndex"],
                "pages": state["board"]["pages"],
            },
            "curtain": {
                "enabled": state["curtain"]["enabled"],
                "fraction": state["curtain"]["fraction"],
            },
        }
        tmp = path.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
        tmp.replace(path)
        self._dirty.discard(deck_key)

    def schedule_save(self, deck_key: str) -> None:
        if not self.persist or self.data_dir is None:
            return
        self._dirty.add(deck_key)
        old = self._save_tasks.get(deck_key)
        if old and not old.done():
            old.cancel()
        self._save_tasks[deck_key] = asyncio.create_task(self._debounced_save(deck_key))

    async def _debounced_save(self, deck_key: str) -> None:
        try:
            await asyncio.sleep(0.4)
            self._write_state_sync(deck_key)
        except asyncio.CancelledError:
            pass
        except Exception as exc:
            print(f"[SlidePad] Failed to save deck state for {deck_key}: {exc}", file=sys.stderr, flush=True)
        finally:
            cur = self._save_tasks.get(deck_key)
            if cur is asyncio.current_task():
                self._save_tasks.pop(deck_key, None)

    def flush_all_sync(self) -> None:
        """Synchronously flush all dirty/pending deck saves during shutdown (no-op unless persist=True)."""
        if not self.persist or self.data_dir is None:
            self._save_tasks.clear()
            self._dirty.clear()
            return
        keys_to_flush = set(self._dirty)
        for deck_key, task in list(self._save_tasks.items()):
            if not task.done():
                task.cancel()
                keys_to_flush.add(deck_key)
        self._save_tasks.clear()
        for deck_key in keys_to_flush:
            try:
                self._write_state_sync(deck_key)
            except Exception as exc:
                print(
                    f"[SlidePad] Failed to flush deck state for {deck_key}: {exc}",
                    file=sys.stderr,
                    flush=True,
                )
        self._dirty.clear()


class SlidePadHub:
    """Manages active deck, virtual library, connected WebSocket clients, and real-time sync."""

    def __init__(
        self,
        slides_dir: Path,
        port: int,
        data_dir: Path | None = None,
        persist: bool = False,
        library_file: Path | None = None,
    ) -> None:
        self.slides_dir = slides_dir.resolve()
        self.port = port
        self.p2p_relay_port: int = 0
        self.pad_token: str = secrets.token_urlsafe(18)
        self.store = DeckStateStore(data_dir=data_dir or DATA_DIR, persist=persist)
        self.library = LibraryStore(path=library_file)
        self.current_deck: str = ""  # e.g. "slides_U14c_Internet_IP_DNS_Both.html" or "@ext/ext_.../demo.html"
        self.current_query: str = ""  # e.g. "aud=al"
        self.blank: dict[str, str] = default_blank_state()
        self.timer: dict[str, Any] = default_timer_state()
        self.clients: dict[web.WebSocketResponse, dict[str, Any]] = {}

    def current_state_key(self) -> str:
        if not self.current_deck:
            return ""
        return f"{self.current_deck}?{self.current_query}" if self.current_query else self.current_deck

    def resolve_state_key(self, data: dict[str, Any] | None = None) -> str:
        if isinstance(data, dict):
            raw_deck = str(data.get("deck", "")).strip()
            raw_query = str(data.get("query", "")).strip()
            if raw_deck:
                if "?" in raw_deck:
                    d_part, emb_q = raw_deck.split("?", 1)
                    base_deck = normalize_deck_path(d_part)
                    merged_q = canonicalize_query(f"{emb_q}&{raw_query}" if raw_query else emb_q)
                else:
                    base_deck = normalize_deck_path(raw_deck)
                    merged_q = canonicalize_query(raw_query)
                if base_deck:
                    return f"{base_deck}?{merged_q}" if merged_q else base_deck
        return self.current_state_key()

    def resolve_slide_path(self, rel: str) -> tuple[Path | None, int]:
        """Safely resolve a slide/asset path from either @ext/<id>/<relpath> or slides_dir.

        Returns (resolved_file_path, http_status) where status is 200, 403, or 404.
        """
        cleaned = normalize_deck_path(str(rel or ""))
        if not cleaned or "\x00" in cleaned or "\\" in cleaned:
            return (None, 403 if ("\x00" in cleaned or "\\" in cleaned) else 404)

        if cleaned.startswith("@ext/"):
            rest = cleaned[len("@ext/") :]
            if "/" not in rest:
                return (None, 404)
            ext_id, subpath = rest.split("/", 1)
            if not ext_id or not subpath:
                return (None, 404)
            if (
                ext_id.startswith(".")
                or subpath.startswith("/")
                or _has_forbidden_segment(subpath)
            ):
                return (None, 403)
            entry = self.library.find_by_id(ext_id)
            if not entry:
                return (None, 404)

            try:
                entry_path = Path(entry["path"]).resolve()
                entry_root = entry_path.parent.resolve()
            except Exception:
                return (None, 403)

            ans_raw = str(entry.get("answerPath") or "")
            ans_file_key = str(entry.get("answerFile") or "")
            ans_resolved: Path | None = None
            if ans_raw:
                try:
                    ans_resolved = Path(ans_raw).resolve()
                except Exception:
                    ans_resolved = None

            is_pdf_entry = (
                str(entry.get("kind") or "").lower() == "pdf"
                or entry_path.suffix.lower() == ".pdf"
            )
            if is_pdf_entry:
                # For @ext/ PDF entries: ONLY serve the exact registered PDF or its exact registered answer PDF!
                if subpath == entry_path.name or f"@ext/{ext_id}/{subpath}" == str(entry.get("file") or ""):
                    if entry_path.is_file():
                        return (entry_path, 200)
                    return (None, 404)
                if ans_resolved is not None and (
                    subpath == ans_resolved.name
                    or (ans_file_key and f"@ext/{ext_id}/{subpath}" == ans_file_key)
                ):
                    if ans_resolved.is_file():
                        return (ans_resolved, 200)
                    return (None, 404)
                return (None, 403)

            # @ext/ HTML entry: allow registered file and safe web/slide assets under its folder (no dotfiles)
            if ans_resolved is not None and ans_file_key and ans_file_key == f"@ext/{ext_id}/{subpath}":
                if ans_resolved.is_file():
                    return (ans_resolved, 200)

            try:
                candidate = (entry_root / subpath).resolve()
            except Exception:
                return (None, 403)
            if not candidate.is_relative_to(entry_root):
                return (None, 403)
            try:
                rel_parts = candidate.relative_to(entry_root).parts
            except Exception:
                return (None, 403)
            if any(part.startswith(".") for part in rel_parts):
                return (None, 403)
            if candidate.suffix.lower() not in ALLOWED_EXT_HTML_EXTENSIONS:
                return (None, 403)
            if candidate.is_file():
                return (candidate, 200)

            return (None, 404)

        if _has_forbidden_segment(cleaned):
            return (None, 403)

        slides_root = self.slides_dir.resolve()
        try:
            candidate = (slides_root / cleaned).resolve()
        except Exception:
            return (None, 403)
        if not candidate.is_relative_to(slides_root):
            return (None, 403)
        try:
            rel_parts = candidate.relative_to(slides_root).parts
        except Exception:
            return (None, 403)
        if any(part.startswith(".") for part in rel_parts):
            return (None, 403)
        if not candidate.is_file():
            return (None, 404)
        return (candidate, 200)

    def is_answer_pdf(self, rel: str, candidate: Path) -> bool:
        """Return True if target PDF is a teacher answer key (*_ANSWERS.pdf or registered answerPath)."""
        if candidate.suffix.lower() != ".pdf":
            return False
        if "_answers" in candidate.name.lower():
            return True
        try:
            cand_resolved = candidate.resolve()
        except OSError:
            cand_resolved = candidate
        cleaned = normalize_deck_path(str(rel or ""))
        if cleaned.startswith("@ext/"):
            rest = cleaned[len("@ext/") :]
            if "/" in rest:
                ext_id, _ = rest.split("/", 1)
                entry = self.library.find_by_id(ext_id)
                if entry:
                    if str(entry.get("answerFile") or "") == cleaned:
                        return True
                    ans_raw = str(entry.get("answerPath") or "")
                    if ans_raw:
                        try:
                            if Path(ans_raw).resolve() == cand_resolved:
                                return True
                        except OSError:
                            pass
        for entry in self.library.load().get("added", []):
            ans_raw = str(entry.get("answerPath") or "")
            if ans_raw:
                try:
                    if Path(ans_raw).resolve() == cand_resolved:
                        return True
                except OSError:
                    pass
        return False

    def client_counts(self) -> dict[str, int]:
        counts = {"stage": 0, "pad": 0, "launcher": 0}
        for info in self.clients.values():
            role = info.get("role", "launcher")
            if role in counts:
                counts[role] += 1
        return counts

    async def broadcast(
        self,
        message: dict[str, Any],
        exclude: web.WebSocketResponse | None = None,
        roles: set[str] | None = None,
        deck_filter: str | None = None,
        privileged_launchers_only: bool = False,
        privileged_only: bool = False,
        unprivileged_or_stage_only: bool = False,
    ) -> None:
        raw = json.dumps(message, ensure_ascii=False, allow_nan=False)
        msg_type = message.get("type")
        targets: list[web.WebSocketResponse] = []
        require_priv = privileged_only or privileged_launchers_only

        for ws, info in list(self.clients.items()):
            if ws is exclude:
                continue
            if ws.closed:
                self.clients.pop(ws, None)
                continue
            role = str(info.get("role", "stage"))
            is_priv = bool(info.get("privileged", False))
            client_deck = str(info.get("deck", "*"))
            if roles and role not in roles:
                continue
            if require_priv and (not is_priv or role == "stage"):
                continue
            if unprivileged_or_stage_only and (is_priv and role != "stage"):
                continue
            # Launchers receive presence, navigate_deck, library_updated, global blank/timer, and card/clear updates.
            # Other wildcard ("*") clients receive presence, navigate_deck, library_updated, and global blank/timer updates.
            if role == "launcher":
                if msg_type in (
                    "presence",
                    "navigate_deck",
                    "library_updated",
                    "blank_state",
                    "timer_state",
                    "card_upsert",
                    "card_remove",
                    "card_clear",
                    "clear_deck",
                ):
                    pass
                else:
                    continue
            elif client_deck == "*":
                if deck_filter is not None or msg_type not in (
                    "presence",
                    "navigate_deck",
                    "library_updated",
                    "blank_state",
                    "timer_state",
                ):
                    continue
            elif deck_filter is not None and client_deck != deck_filter:
                continue
            targets.append(ws)

        if not targets:
            return

        async def _send_one(ws: web.WebSocketResponse) -> web.WebSocketResponse | None:
            try:
                await asyncio.wait_for(ws.send_str(raw), timeout=2.0)
                return None
            except Exception:
                return ws

        results = await asyncio.gather(*(_send_one(ws) for ws in targets), return_exceptions=True)
        for ws, res in zip(targets, results):
            if res is ws or isinstance(res, Exception):
                self.clients.pop(ws, None)
                if not ws.closed:
                    asyncio.create_task(ws.close())

    async def broadcast_presence(self) -> None:
        await self.broadcast(
            {
                "type": "presence",
                "clients": self.client_counts(),
                "currentDeck": self.current_deck,
                "currentQuery": self.current_query,
            }
        )

    async def broadcast_library_updated(self) -> None:
        await self.broadcast({"type": "library_updated"})


def build_deck_url(
    deck: str,
    role: str,
    extra_query: str = "",
    host: str = "",
    token: str = "",
) -> str:
    cq = canonicalize_query(extra_query)
    pairs = urllib.parse.parse_qsl(cq) if cq else []
    clean_host = str(host or "").strip()
    clean_token = str(token or "").strip()
    if role == "stage" and deck.lower().endswith(".pdf"):
        pdf_pairs: list[tuple[str, str]] = [("file", deck), ("role", "stage")]
        if clean_host:
            pdf_pairs.append(("host", clean_host))
        for k, v in pairs:
            if k not in ("file", "role", "host", "token"):
                pdf_pairs.append((k, v))
        return f"/__slidepad__/pdf-stage?{urllib.parse.urlencode(pdf_pairs)}"
    pairs.append(("role", role))
    if clean_host:
        pairs.append(("host", clean_host))
    if role == "pad" and clean_token:
        pairs.append(("token", clean_token))
    qs = urllib.parse.urlencode(pairs)
    quoted = encode_deck_path(deck)
    return f"/slides/{quoted}?{qs}"


def _is_loopback_ip(addr: str | None) -> bool:
    if not addr:
        return False
    s = str(addr).strip().lower()
    if s in ("127.0.0.1", "::1", "localhost", "::ffff:127.0.0.1"):
        return True
    if s.startswith("127.") or s.startswith("::ffff:127."):
        return True
    return False


def _is_loopback(request: web.Request) -> bool:
    remote = request.remote
    if remote:
        return _is_loopback_ip(remote)
    transport = getattr(request, "transport", None)
    if transport is not None:
        try:
            peer = transport.get_extra_info("peername")
            if isinstance(peer, (tuple, list)) and peer:
                return _is_loopback_ip(peer[0])
        except Exception:
            pass
    return False


def _request_local_port(request: web.Request) -> int:
    transport = getattr(request, "transport", None)
    if transport is not None:
        try:
            sockname = transport.get_extra_info("sockname")
            if isinstance(sockname, (tuple, list)) and len(sockname) >= 2:
                return int(sockname[1])
        except Exception:
            pass
    return 0


def _is_p2p_relayed(request: web.Request, hub: SlidePadHub | None = None) -> bool:
    h = hub or request.app.get("hub")
    relay_port = int(getattr(h, "p2p_relay_port", 0) or 0) if h is not None else 0
    if relay_port <= 0:
        return False
    return _request_local_port(request) == relay_port


def _is_true_loopback(request: web.Request, hub: SlidePadHub | None = None) -> bool:
    return _is_loopback(request) and not _is_p2p_relayed(request, hub)


def _extract_host_hostname(host_header: str) -> str:
    raw = str(host_header or "").strip()
    if not raw or "@" in raw or any(ch.isspace() for ch in raw):
        return ""
    try:
        parsed = urllib.parse.urlsplit(f"http://{raw}")
        return (parsed.hostname or "").rstrip(".").lower()
    except Exception:
        return ""


_ALLOWED_HOSTS_LOCK = threading.Lock()
_ALLOWED_HOSTS_CACHE: set[str] = set()
_ALLOWED_HOSTS_TS: float = 0.0
_ALLOWED_HOSTS_TTL = 10.0


def allowed_hosts(*, force_refresh: bool = False) -> set[str]:
    """Return trusted local/LAN hostnames & IPs (never blindly trusting incoming Host header)."""
    global _ALLOWED_HOSTS_CACHE, _ALLOWED_HOSTS_TS
    now = time.monotonic()
    with _ALLOWED_HOSTS_LOCK:
        if not force_refresh and _ALLOWED_HOSTS_CACHE and (now - _ALLOWED_HOSTS_TS) < _ALLOWED_HOSTS_TTL:
            return set(_ALLOWED_HOSTS_CACHE)

    hosts: set[str] = {"localhost", "127.0.0.1", "::1"}
    try:
        for item in detect_lan_ips():
            ip = str(item.get("ip") or "").strip().lower()
            if ip:
                hosts.add(ip)
    except Exception:
        pass
    try:
        hn = socket.gethostname().strip().rstrip(".").lower()
        if hn:
            hosts.add(hn)
            if hn.endswith(".local"):
                short = hn[: -len(".local")].rstrip(".")
                if short:
                    hosts.add(short)
            else:
                hosts.add(f"{hn}.local")
    except Exception:
        pass

    with _ALLOWED_HOSTS_LOCK:
        _ALLOWED_HOSTS_CACHE = hosts
        _ALLOWED_HOSTS_TS = time.monotonic()
        return set(hosts)


async def _get_allowed_hosts_for(candidate: str) -> set[str]:
    hosts = await asyncio.to_thread(allowed_hosts, force_refresh=False)
    if candidate and candidate not in hosts:
        # Refresh once if stale by >= 1s (handles newly joined Wi-Fi / hotspot IP)
        with _ALLOWED_HOSTS_LOCK:
            age = time.monotonic() - _ALLOWED_HOSTS_TS
        if age >= 1.0:
            hosts = await asyncio.to_thread(allowed_hosts, force_refresh=True)
    return hosts


@web.middleware
async def api_security_middleware(request: web.Request, handler: Any) -> web.StreamResponse:
    is_api_post = request.method == "POST" and request.path.startswith("/__slidepad__/api/")
    is_api_get = request.method == "GET" and request.path.startswith("/__slidepad__/api/")
    is_ws = request.method == "GET" and request.path == "/__slidepad__/ws"
    is_slides = request.path.startswith("/slides/")

    if is_api_post or is_api_get or is_ws or is_slides:
        raw_host = request.headers.get("Host", "").strip()
        if raw_host:
            host_name = _extract_host_hostname(raw_host)
            hosts = await _get_allowed_hosts_for(host_name)
            if not host_name or host_name not in hosts:
                return web.json_response({"ok": False, "error": f"Forbidden Host: {raw_host}"}, status=403)

    if is_api_post or is_api_get or is_ws:
        origin = request.headers.get("Origin", "").strip()
        if origin:
            if origin.lower() == "null":
                return web.json_response({"ok": False, "error": "Forbidden Origin"}, status=403)
            try:
                origin_host = (urllib.parse.urlsplit(origin).hostname or "").rstrip(".").lower()
            except Exception:
                origin_host = ""
            hosts = await _get_allowed_hosts_for(origin_host)
            if not origin_host or origin_host not in hosts:
                return web.json_response({"ok": False, "error": f"Forbidden Origin: {origin}"}, status=403)

    if is_api_post:
        body_bytes = await request.read()
        if body_bytes and body_bytes.strip():
            ctype = (request.headers.get("Content-Type") or "").lower()
            if "application/json" not in ctype:
                return web.json_response(
                    {"ok": False, "error": "Unsupported Media Type; expected application/json"},
                    status=415,
                )
    return await handler(request)


def _get_pdf_sem() -> asyncio.Semaphore:
    loop = asyncio.get_running_loop()
    sem = _pdf_render_sems.get(loop)
    if sem is None:
        sem = asyncio.Semaphore(2)
        _pdf_render_sems[loop] = sem
    return sem


def _get_pdf_export_sem() -> asyncio.Semaphore:
    loop = asyncio.get_running_loop()
    sem = _pdf_export_sems.get(loop)
    if sem is None:
        sem = asyncio.Semaphore(2)
        _pdf_export_sems[loop] = sem
    return sem


def _find_pdf_export_bin() -> Path | None:
    if PDF_EXPORT_BIN.is_file() and os.access(PDF_EXPORT_BIN, os.X_OK):
        return PDF_EXPORT_BIN
    return None


async def _communicate_with_timeout(
    proc: asyncio.subprocess.Process,
    timeout: float = _PDF_SUBPROCESS_TIMEOUT,
) -> tuple[bytes, bytes]:
    try:
        return await asyncio.wait_for(proc.communicate(), timeout=timeout)
    except (TimeoutError, asyncio.TimeoutError, asyncio.CancelledError):
        with contextlib.suppress(ProcessLookupError, OSError):
            proc.kill()
        with contextlib.suppress(Exception):
            await proc.wait()
        raise


def _pdf_lru_get(cache: OrderedDict[Any, Any], key: Any) -> Any | None:
    val = cache.get(key)
    if val is not None:
        cache.move_to_end(key)
    return val


def _pdf_lru_put(cache: OrderedDict[Any, Any], key: Any, val: Any, max_size: int = _PDF_META_CACHE_MAX) -> None:
    cache[key] = val
    cache.move_to_end(key)
    while len(cache) > max_size:
        cache.popitem(last=False)


def _pdf_page_cache_put(key: tuple[str, int, int, int], data: bytes) -> None:
    global _pdf_page_cache_bytes
    size = len(data)
    if size > _PDF_PAGE_CACHE_MAX_BYTES:
        return
    old = _pdf_page_cache.get(key)
    if old is not None:
        _pdf_page_cache_bytes -= len(old)
    _pdf_page_cache[key] = data
    _pdf_page_cache.move_to_end(key)
    _pdf_page_cache_bytes += size
    while (
        len(_pdf_page_cache) > _PDF_PAGE_CACHE_MAX_COUNT
        or _pdf_page_cache_bytes > _PDF_PAGE_CACHE_MAX_BYTES
    ) and _pdf_page_cache:
        _, evicted = _pdf_page_cache.popitem(last=False)
        _pdf_page_cache_bytes = max(0, _pdf_page_cache_bytes - len(evicted))


def _find_pdf_render_bin() -> Path | None:
    if PDF_RENDER_BIN.is_file() and os.access(PDF_RENDER_BIN, os.X_OK):
        return PDF_RENDER_BIN
    return None


def _find_pdftoppm_bin() -> str | None:
    for cand in ("/opt/homebrew/bin/pdftoppm", "/usr/local/bin/pdftoppm"):
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return shutil.which("pdftoppm")


def _find_pdfinfo_bin() -> str | None:
    for cand in ("/opt/homebrew/bin/pdfinfo", "/usr/local/bin/pdfinfo"):
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return shutil.which("pdfinfo")


def _parse_pdfinfo_pages(text: str, page_count: int, default_w: float, default_h: float, default_rot: int) -> list[dict[str, float]]:
    size_by_page: dict[int, tuple[float, float]] = {}
    rot_by_page: dict[int, int] = {}
    for m in re.finditer(r"^Page\s+(\d+)\s+size:\s+([\d.]+)\s*x\s*([\d.]+)", text, re.M):
        pnum = int(m.group(1))
        size_by_page[pnum] = (float(m.group(2)), float(m.group(3)))
    for m in re.finditer(r"^Page\s+(\d+)\s+rot:\s+(-?\d+)", text, re.M):
        pnum = int(m.group(1))
        rot_by_page[pnum] = int(m.group(2))

    pages: list[dict[str, float]] = []
    for pnum in range(1, page_count + 1):
        w, h = size_by_page.get(pnum, (default_w, default_h))
        rot = rot_by_page.get(pnum, default_rot) % 360
        if rot in (90, 270):
            w, h = h, w
        pages.append({"width": round(w, 2), "height": round(h, 2)})
    return pages


async def _run_pdf_meta(pdf_path: Path) -> dict[str, Any]:
    try:
        mtime_ns = pdf_path.stat().st_mtime_ns
    except OSError as exc:
        raise RuntimeError(f"Unable to stat PDF: {exc}") from exc

    cache_key = (str(pdf_path), mtime_ns)
    cached = _pdf_lru_get(_pdf_meta_cache, cache_key)
    if cached is not None:
        return cached

    async with _get_pdf_sem():
        # Re-check cache after acquiring semaphore
        cached = _pdf_lru_get(_pdf_meta_cache, cache_key)
        if cached is not None:
            return cached

        render_bin = _find_pdf_render_bin()
        if render_bin is not None:
            try:
                proc = await asyncio.create_subprocess_exec(
                    str(render_bin),
                    "info",
                    str(pdf_path),
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.PIPE,
                )
                stdout, stderr = await _communicate_with_timeout(proc)
                if proc.returncode != 0:
                    err_msg = stderr.decode("utf-8", errors="replace").strip() or f"exit {proc.returncode}"
                    raise RuntimeError(f"slidepad-pdf-render info failed: {err_msg}")
                parsed = json.loads(stdout.decode("utf-8"))
                page_count = int(parsed.get("pageCount", 0))
                pages = parsed.get("pages")
                if not isinstance(pages, list):
                    pages = []
                meta = {"pageCount": page_count, "pages": pages}
                _pdf_lru_put(_pdf_meta_cache, cache_key, meta, max_size=_PDF_META_CACHE_MAX)
                return meta
            except OSError as exc:
                print(
                    f"[SlidePad] slidepad-pdf-render exec failed ({exc}); falling back to pdfinfo",
                    file=sys.stderr,
                    flush=True,
                )

        pdfinfo_bin = _find_pdfinfo_bin()
        if pdfinfo_bin is not None:
            proc = await asyncio.create_subprocess_exec(
                pdfinfo_bin,
                str(pdf_path),
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
            stdout, stderr = await _communicate_with_timeout(proc)
            if proc.returncode != 0:
                err_msg = stderr.decode("utf-8", errors="replace").strip() or f"exit {proc.returncode}"
                raise RuntimeError(f"pdfinfo failed: {err_msg}")
            text = stdout.decode("utf-8", errors="replace")
            m_pages = re.search(r"^Pages:\s+(\d+)", text, re.M)
            page_count = int(m_pages.group(1)) if m_pages else 0
            m_size = re.search(r"^Page size:\s+([\d.]+)\s*x\s*([\d.]+)", text, re.M)
            m_rot = re.search(r"^Page rot:\s+(-?\d+)", text, re.M)
            default_w = float(m_size.group(1)) if m_size else 595.0
            default_h = float(m_size.group(2)) if m_size else 842.0
            default_rot = int(m_rot.group(1)) if m_rot else 0

            if page_count > 1:
                proc_all = await asyncio.create_subprocess_exec(
                    pdfinfo_bin,
                    "-f",
                    "1",
                    "-l",
                    str(page_count),
                    str(pdf_path),
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.PIPE,
                )
                stdout_all, _ = await _communicate_with_timeout(proc_all)
                if proc_all.returncode == 0:
                    text_all = stdout_all.decode("utf-8", errors="replace")
                    pages = _parse_pdfinfo_pages(text_all, page_count, default_w, default_h, default_rot)
                else:
                    w, h = (default_h, default_w) if (default_rot % 360 in (90, 270)) else (default_w, default_h)
                    pages = [{"width": round(w, 2), "height": round(h, 2)} for _ in range(page_count)]
            else:
                w, h = (default_h, default_w) if (default_rot % 360 in (90, 270)) else (default_w, default_h)
                pages = [{"width": round(w, 2), "height": round(h, 2)} for _ in range(page_count)]

            meta = {"pageCount": page_count, "pages": pages}
            _pdf_lru_put(_pdf_meta_cache, cache_key, meta, max_size=_PDF_META_CACHE_MAX)
            return meta

    raise RuntimeError("No PDF renderer available (missing bin/slidepad-pdf-render and pdfinfo)")


async def _run_pdf_render_page(pdf_path: Path, page_index: int, max_dim: int) -> bytes:
    try:
        mtime_ns = pdf_path.stat().st_mtime_ns
    except OSError as exc:
        raise RuntimeError(f"Unable to stat PDF: {exc}") from exc

    cache_key = (str(pdf_path), mtime_ns, page_index, max_dim)
    cached = _pdf_lru_get(_pdf_page_cache, cache_key)
    if cached is not None:
        return cached

    async with _get_pdf_sem():
        cached = _pdf_lru_get(_pdf_page_cache, cache_key)
        if cached is not None:
            return cached

        render_bin = _find_pdf_render_bin()
        if render_bin is not None:
            fd, tmp_name = tempfile.mkstemp(prefix="slidepad_pdf_", suffix=".png")
            os.close(fd)
            tmp_path = Path(tmp_name)
            try:
                proc = await asyncio.create_subprocess_exec(
                    str(render_bin),
                    "render",
                    str(pdf_path),
                    str(page_index),
                    str(max_dim),
                    str(tmp_path),
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.PIPE,
                )
                _, stderr = await _communicate_with_timeout(proc)
                if proc.returncode != 0:
                    err_msg = stderr.decode("utf-8", errors="replace").strip() or f"exit {proc.returncode}"
                    if "out of range" in err_msg.lower():
                        raise IndexError(err_msg)
                    raise RuntimeError(f"slidepad-pdf-render failed: {err_msg}")
                png_bytes = tmp_path.read_bytes()
                _pdf_page_cache_put(cache_key, png_bytes)
                return png_bytes
            except OSError as exc:
                print(
                    f"[SlidePad] slidepad-pdf-render exec failed ({exc}); falling back to pdftoppm",
                    file=sys.stderr,
                    flush=True,
                )
            finally:
                try:
                    tmp_path.unlink(missing_ok=True)
                except OSError:
                    pass

        pdftoppm_bin = _find_pdftoppm_bin()
        if pdftoppm_bin is not None:
            with tempfile.TemporaryDirectory(prefix="slidepad_pdftoppm_") as tmp_dir:
                prefix = Path(tmp_dir) / "page"
                proc = await asyncio.create_subprocess_exec(
                    pdftoppm_bin,
                    "-png",
                    "-singlefile",
                    "-f",
                    str(page_index + 1),
                    "-l",
                    str(page_index + 1),
                    "-scale-to",
                    str(max_dim),
                    str(pdf_path),
                    str(prefix),
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.PIPE,
                )
                _, stderr = await _communicate_with_timeout(proc)
                out_png = Path(f"{prefix}.png")
                if proc.returncode != 0 or not out_png.is_file():
                    err_msg = stderr.decode("utf-8", errors="replace").strip() or f"exit {proc.returncode}"
                    raise RuntimeError(f"pdftoppm failed: {err_msg}")
                png_bytes = out_png.read_bytes()
            _pdf_page_cache_put(cache_key, png_bytes)
            return png_bytes

    raise RuntimeError("No PDF renderer available (missing bin/slidepad-pdf-render and pdftoppm)")


def create_app(hub: SlidePadHub) -> web.Application:
    app = web.Application(client_max_size=16 * 1024 * 1024, middlewares=[api_security_middleware])
    app["hub"] = hub

    async def handle_root(_request: web.Request) -> web.StreamResponse:
        raise web.HTTPFound("/__slidepad__/")

    async def handle_launcher(_request: web.Request) -> web.StreamResponse:
        return web.FileResponse(CLIENT_DIR / "launcher.html", headers=NO_CACHE_HEADERS)

    async def handle_asset(request: web.Request) -> web.StreamResponse:
        name = request.match_info["name"]
        if "/" in name or "\\" in name or name.startswith("."):
            raise web.HTTPForbidden()
        path = CLIENT_DIR / name
        if not path.is_file():
            raise web.HTTPNotFound()
        return web.FileResponse(path, headers=NO_CACHE_HEADERS)

    async def handle_vendor_asset(request: web.Request) -> web.StreamResponse:
        rel = request.match_info.get("path", "").lstrip("/")
        if not rel or not VENDOR_DIR.is_dir():
            raise web.HTTPNotFound()
        vendor_root = VENDOR_DIR.resolve()
        try:
            candidate = (vendor_root / rel).resolve()
        except Exception:
            raise web.HTTPForbidden()
        if not candidate.is_relative_to(vendor_root):
            raise web.HTTPForbidden()
        if not candidate.is_file():
            raise web.HTTPNotFound()
        resp = web.FileResponse(candidate, headers={"Cache-Control": "public, max-age=86400"})
        ext_mimes = {
            ".woff2": "font/woff2",
            ".woff": "font/woff",
            ".ttf": "font/ttf",
            ".js": "application/javascript",
            ".css": "text/css",
        }
        ctype = ext_mimes.get(candidate.suffix.lower()) or mimetypes.guess_type(str(candidate))[0]
        if ctype:
            resp.content_type = ctype
        return resp

    async def handle_pdf_stage(_request: web.Request) -> web.StreamResponse:
        html = (CLIENT_DIR / "pdf-stage.html").read_text(encoding="utf-8", errors="replace")
        html_with_v = html.replace(
            '/__slidepad__/sync-overlay.css"',
            f'/__slidepad__/sync-overlay.css?v={ASSET_VERSION}"',
        ).replace(
            '/__slidepad__/sync-overlay.js"',
            f'/__slidepad__/sync-overlay.js?v={ASSET_VERSION}"',
        )
        return web.Response(
            text=html_with_v,
            content_type="text/html",
            charset="utf-8",
            headers=NO_CACHE_HEADERS,
        )

    async def handle_role_entry(request: web.Request) -> web.StreamResponse:
        role = request.match_info["role"]
        if role not in ("stage", "pad"):
            raise web.HTTPNotFound()
        host_param = request.query.get("host", "").strip()
        token_param = request.query.get("token", "").strip() if role == "pad" else ""
        if hub.current_deck:
            raise web.HTTPFound(
                build_deck_url(hub.current_deck, role, hub.current_query, host=host_param, token=token_param),
                headers=NO_CACHE_HEADERS,
            )
        if role == "stage":
            return web.FileResponse(CLIENT_DIR / "stage-wait.html", headers=NO_CACHE_HEADERS)
        return web.FileResponse(CLIENT_DIR / "pad-picker.html", headers=NO_CACHE_HEADERS)

    async def _read_json_dict(request: web.Request, *, allow_empty: bool = False) -> dict[str, Any]:
        try:
            body_text = (await request.text()).strip()
            if not body_text:
                if allow_empty:
                    return {}
                raise web.HTTPBadRequest(
                    text=json.dumps({"ok": False, "error": "Empty JSON body"}, ensure_ascii=False),
                    content_type="application/json",
                )
            parsed = json.loads(body_text)
        except web.HTTPException:
            raise
        except Exception:
            raise web.HTTPBadRequest(
                text=json.dumps({"ok": False, "error": "Invalid JSON"}, ensure_ascii=False),
                content_type="application/json",
            )
        if not isinstance(parsed, dict):
            raise web.HTTPBadRequest(
                text=json.dumps({"ok": False, "error": "JSON payload must be an object"}, ensure_ascii=False),
                content_type="application/json",
            )
        return parsed

    async def handle_api_info(request: web.Request) -> web.Response:
        lan_ips = await asyncio.to_thread(detect_lan_ips)
        primary_ip = lan_ips[0]["ip"]
        is_true_lb = _is_true_loopback(request, hub)
        is_p2p = _is_p2p_relayed(request, hub)
        can_see_answers = is_true_lb or is_p2p
        pad_url = (
            f"http://{primary_ip}:{hub.port}/__slidepad__/pad?token={hub.pad_token}"
            if can_see_answers
            else f"http://{primary_ip}:{hub.port}/__slidepad__/pad"
        )
        stage_url = f"http://localhost:{hub.port}/__slidepad__/stage"
        raw_decks, raw_pdfs, hidden, categories = hub.library.merged_items(hub.slides_dir)
        cur_key = hub.current_state_key()
        cur_state = hub.store.get(cur_key) if cur_key else None
        cur_slide = cur_state["reveal"] if cur_state else None

        if is_true_lb:
            decks = raw_decks
            pdfs = raw_pdfs
        else:
            decks = [{k: v for k, v in d.items() if k != "path"} for d in raw_decks]
            pdfs = []
            for p in raw_pdfs:
                clean_p = {k: v for k, v in p.items() if k != "path"}
                if not can_see_answers:
                    clean_p["answerFile"] = ""
                pdfs.append(clean_p)

        cur_board = cur_state.get("board") if isinstance(cur_state, dict) else None
        cur_curtain = cur_state.get("curtain") if isinstance(cur_state, dict) else None
        board_summary = (
            {
                "active": bool(cur_board.get("active", False)),
                "bg": str(cur_board.get("bg", "grid")),
                "pageIndex": safe_int(cur_board.get("pageIndex", 0), 0),
                "pagesCount": len(cur_board.get("pages", [])) if isinstance(cur_board.get("pages"), list) else 1,
            }
            if isinstance(cur_board, dict)
            else {"active": False, "bg": "grid", "pageIndex": 0, "pagesCount": 1}
        )
        curtain_summary = (
            {
                "enabled": bool(cur_curtain.get("enabled", False)),
                "fraction": safe_float(cur_curtain.get("fraction", 0.55), 0.55),
            }
            if isinstance(cur_curtain, dict)
            else {"enabled": False, "fraction": 0.55}
        )

        payload: dict[str, Any] = {
            "slidesDir": str(hub.slides_dir) if is_true_lb else hub.slides_dir.name,
            "port": hub.port,
            "serverPid": os.getpid(),
            "lanIps": lan_ips,
            "padUrl": pad_url,
            "stageUrl": stage_url,
            "currentDeck": hub.current_deck,
            "currentQuery": hub.current_query,
            "currentSlide": cur_slide,
            "currentSlideKey": effective_slide_key(cur_key, cur_state) if (cur_key and cur_state) else "",
            "cardsCount": (
                count_cards(cur_state.get("cards", {}), published_only=(not can_see_answers))
                if cur_state
                else 0
            ),
            "board": board_summary,
            "curtain": curtain_summary,
            "blank": hub.blank,
            "timer": snapshot_timer_state(hub.timer),
            "clients": hub.client_counts(),
            "categories": categories,
            "decks": decks,
            "pdfs": pdfs,
            "hidden": hidden,
        }
        if is_true_lb:
            payload["libraryFile"] = str(hub.library.path)
            if hub.p2p_relay_port > 0:
                payload["p2pRelayPort"] = hub.p2p_relay_port
        return web.json_response(payload)

    async def handle_api_open_deck(request: web.Request) -> web.Response:
        data = await _read_json_dict(request)
        deck = normalize_deck_path(str(data.get("deck", "")))
        query = canonicalize_query(str(data.get("query", "")))
        if not deck:
            raise web.HTTPBadRequest(text="Missing deck")
        # Allow opening by @ext id directly as well
        if deck.startswith("ext_") and "/" not in deck:
            ext_entry = hub.library.find_by_id(deck)
            if ext_entry and ext_entry.get("file"):
                deck = str(ext_entry["file"])
        target, status = hub.resolve_slide_path(deck)
        if status == 403:
            raise web.HTTPForbidden(text="Forbidden deck path")
        if status != 200 or target is None:
            raise web.HTTPNotFound(text="Deck not found")
        if hub.is_answer_pdf(deck, target) and not (_is_true_loopback(request, hub) or _is_p2p_relayed(request, hub)):
            raise web.HTTPForbidden(text="Forbidden answer PDF")
        hub.current_deck = deck
        hub.current_query = query
        await hub.broadcast(
            {
                "type": "navigate_deck",
                "deck": deck,
                "query": query,
            }
        )
        await hub.broadcast_presence()
        return web.json_response(
            {
                "ok": True,
                "deck": deck,
                "query": query,
                "stageUrl": build_deck_url(deck, "stage", query),
                "padUrl": build_deck_url(deck, "pad", query),
            }
        )

    async def handle_api_library_add(request: web.Request) -> web.Response:
        if not _is_true_loopback(request, hub):
            return web.json_response(
                {"ok": False, "error": "Adding files to the library is restricted to localhost"},
                status=403,
            )
        data = await _read_json_dict(request)
        raw_path = str(data.get("path", "")).strip()
        if not raw_path:
            return web.json_response({"ok": False, "error": "Missing path"}, status=400)
        src = Path(raw_path).expanduser().resolve()
        if not src.is_file():
            return web.json_response({"ok": False, "error": f"File not found: {src}"}, status=400)
        suffix = src.suffix.lower()
        if suffix not in (".html", ".htm", ".pdf"):
            return web.json_response(
                {"ok": False, "error": f"Unsupported file type '{suffix}'; expected .html, .htm, or .pdf"},
                status=400,
            )

        raw_ans = str(data.get("answerPath", "")).strip()
        ans_src: Path | None = None
        if raw_ans:
            ans_src = Path(raw_ans).expanduser().resolve()
            if not ans_src.is_file() or ans_src.suffix.lower() != ".pdf":
                return web.json_response(
                    {"ok": False, "error": f"Invalid answerPath PDF: {ans_src}"},
                    status=400,
                )

        code = str(data.get("code", "")).strip()
        raw_category = str(data.get("category") if data.get("category") is not None else data.get("lane", "")).strip()
        topic = str(data.get("topic", "")).strip()
        copy_to_dir = bool(data.get("copyToDir", False))
        should_open = bool(data.get("open", False))
        query = canonicalize_query(str(data.get("query", "")))

        item: dict[str, Any]
        if copy_to_dir:
            hub.slides_dir.mkdir(parents=True, exist_ok=True)
            dest = pick_unique_dest(hub.slides_dir, src.name, src)
            if src != dest:
                shutil.copy2(src, dest)
            ans_file_rel = ""
            if ans_src is not None and suffix == ".pdf":
                ans_dest = pick_unique_dest(hub.slides_dir, f"{dest.stem}_ANSWERS.pdf", ans_src)
                if ans_src != ans_dest:
                    shutil.copy2(ans_src, ans_dest)
                ans_file_rel = ans_dest.name
            hub.library.unhide([dest.name])
            resolved_cat = ""
            if raw_category:
                resolved_cat, _ = hub.library.set_dir_item_category(dest.name, raw_category)
            meta = infer_item_metadata(dest, code=code, category=resolved_cat, topic=topic, answer_path=ans_src)
            item = {
                "kind": meta["kind"],
                "file": dest.name,
                "displayName": dest.name,
                "path": str(dest),
                "code": meta["code"],
                "category": meta["category"],
                "lane": meta["lane"],
                "topic": meta["topic"],
                "both": meta["both"],
                "answerFile": ans_file_rel or (f"{dest.stem}_ANSWERS.pdf" if (hub.slides_dir / f"{dest.stem}_ANSWERS.pdf").is_file() else ""),
                "source": "dir",
            }
        elif src.parent == hub.slides_dir and not (code or topic or ans_src):
            hub.library.unhide([src.name])
            if raw_category:
                eff_cat, _ = hub.library.set_dir_item_category(src.name, raw_category)
            else:
                overrides = hub.library.load().get("categoryOverrides", {})
                if src.name in overrides:
                    eff_cat = overrides[src.name]
                else:
                    eff_cat = ""
                    for di in parse_decks(hub.slides_dir) + parse_pdfs(hub.slides_dir):
                        if di["file"] == src.name:
                            eff_cat = str(di.get("category") or di.get("lane") or "")
                            break
            meta = infer_item_metadata(src, category=eff_cat)
            item = {
                "kind": meta["kind"],
                "file": src.name,
                "displayName": src.name,
                "path": str(src),
                "code": meta["code"],
                "category": eff_cat,
                "lane": eff_cat,
                "topic": meta["topic"],
                "both": meta["both"],
                "answerFile": f"{src.stem}_ANSWERS.pdf" if (suffix == ".pdf" and (hub.slides_dir / f"{src.stem}_ANSWERS.pdf").is_file()) else "",
                "source": "dir",
            }
        else:
            entry = hub.library.add_external(
                src,
                code=code,
                category=raw_category,
                topic=topic,
                answer_path=ans_src,
            )
            item = dict(entry)
            item["source"] = "added"

        await hub.broadcast_library_updated()

        resp_payload: dict[str, Any] = {
            "ok": True,
            "item": item,
            "categories": hub.library.list_categories(),
            "opened": False,
        }
        if should_open:
            item_file = str(item["file"])
            hub.current_deck = item_file
            hub.current_query = query
            await hub.broadcast(
                {
                    "type": "navigate_deck",
                    "deck": item_file,
                    "query": query,
                }
            )
            await hub.broadcast_presence()
            resp_payload["opened"] = True
            resp_payload["stageUrl"] = build_deck_url(item_file, "stage", query)
            resp_payload["padUrl"] = build_deck_url(item_file, "pad", query)

        return web.json_response(resp_payload)

    async def handle_api_library_remove(request: web.Request) -> web.Response:
        data = await _read_json_dict(request)
        target = str(data.get("target", "")).strip()
        delete_file = bool(data.get("deleteFile", False))
        if delete_file and not _is_true_loopback(request, hub):
            return web.json_response(
                {"ok": False, "error": "Deleting files is restricted to localhost"},
                status=403,
            )
        if not target:
            return web.json_response({"ok": False, "error": "Missing target"}, status=400)
        res = hub.library.remove_target(target, hub.slides_dir, delete_file=delete_file)
        if res is None:
            return web.json_response({"ok": False, "error": f"Target not found: {target}"}, status=404)

        removed_obj = res.get("removed") or {}
        removed_file = normalize_deck_path(str(removed_obj.get("file") or ""))
        removed_id = str(removed_obj.get("id") or "")
        active_deck_norm = normalize_deck_path(hub.current_deck)
        reset_active = False
        if active_deck_norm:
            if removed_file and active_deck_norm == removed_file:
                reset_active = True
            elif removed_id and active_deck_norm.startswith(f"@ext/{removed_id}/"):
                reset_active = True
        if reset_active:
            hub.current_deck = ""
            hub.current_query = ""
            await hub.broadcast_presence()

        await hub.broadcast_library_updated()
        return web.json_response({"ok": True, **res})

    async def handle_api_library_restore(request: web.Request) -> web.Response:
        data = await _read_json_dict(request, allow_empty=True)
        target = str(data.get("target", "")).strip()
        restore_all = bool(data.get("all", False))
        if not restore_all and not target:
            return web.json_response({"ok": False, "error": "Provide target or all=true"}, status=400)
        restored = hub.library.restore_target(target, restore_all=restore_all, slides_dir=hub.slides_dir)
        if not restore_all and not restored:
            return web.json_response({"ok": False, "error": f"Hidden target not found: {target}"}, status=404)
        await hub.broadcast_library_updated()
        return web.json_response(
            {
                "ok": True,
                "restored": restored,
                "hidden": hub.library.load()["hidden"],
            }
        )

    async def handle_api_categories_list(_request: web.Request) -> web.Response:
        return web.json_response({"ok": True, "categories": hub.library.list_categories()})

    async def handle_api_categories_add(request: web.Request) -> web.Response:
        data = await _read_json_dict(request)
        name = str(data.get("name", "")).strip()
        if not name:
            return web.json_response({"ok": False, "error": "Missing category name"}, status=400)
        cat_id = str(data.get("id", "")).strip()
        color = str(data.get("color", "")).strip()
        cat, categories, created = hub.library.add_category(name, cat_id=cat_id, color=color)
        await hub.broadcast_library_updated()
        return web.json_response(
            {
                "ok": True,
                "category": cat,
                "categories": categories,
                "created": created,
            }
        )

    async def handle_api_categories_rename(request: web.Request) -> web.Response:
        data = await _read_json_dict(request)
        target = str(data.get("target", "")).strip()
        if not target:
            return web.json_response({"ok": False, "error": "Missing target category"}, status=400)
        name = str(data.get("name", "")).strip()
        color = str(data.get("color", "")).strip()
        if not name and not color:
            return web.json_response({"ok": False, "error": "Provide name and/or color to update"}, status=400)
        cat, categories, err = hub.library.rename_category(target, name=name, color=color)
        if err is not None or cat is None:
            status = 404 if (err and "not found" in err.lower()) else 400
            return web.json_response({"ok": False, "error": err or f"Category not found: {target}"}, status=status)
        await hub.broadcast_library_updated()
        return web.json_response({"ok": True, "category": cat, "categories": categories})

    async def handle_api_categories_remove(request: web.Request) -> web.Response:
        data = await _read_json_dict(request)
        target = str(data.get("target", "")).strip()
        if not target:
            return web.json_response({"ok": False, "error": "Missing target category"}, status=400)
        removed, categories = hub.library.remove_category(target)
        if removed is None:
            return web.json_response({"ok": False, "error": f"Category not found: {target}"}, status=404)
        await hub.broadcast_library_updated()
        return web.json_response({"ok": True, "removed": removed, "categories": categories})

    async def handle_api_categories_reorder(request: web.Request) -> web.Response:
        data = await _read_json_dict(request)
        ids = data.get("ids")
        if not isinstance(ids, list):
            return web.json_response({"ok": False, "error": "Missing or invalid ids list"}, status=400)
        categories = hub.library.reorder_categories([str(x) for x in ids])
        await hub.broadcast_library_updated()
        return web.json_response({"ok": True, "categories": categories})

    async def handle_api_library_set_category(request: web.Request) -> web.Response:
        data = await _read_json_dict(request)
        target = str(data.get("target", "")).strip()
        if not target:
            return web.json_response({"ok": False, "error": "Missing target"}, status=400)
        raw_category = str(data.get("category") if data.get("category") is not None else "").strip()
        res, categories = hub.library.set_item_category(target, raw_category, hub.slides_dir)
        if res is None:
            return web.json_response({"ok": False, "error": f"Target not found: {target}"}, status=404)
        await hub.broadcast_library_updated()
        return web.json_response(
            {
                "ok": True,
                "file": res["file"],
                "category": res["category"],
                "categories": categories,
            }
        )

    async def handle_api_library_clear(request: web.Request) -> web.Response:
        if not _is_true_loopback(request, hub):
            return web.json_response(
                {"ok": False, "error": "Clearing the library is restricted to localhost"},
                status=403,
            )
        data = await _read_json_dict(request, allow_empty=True)
        clear_categories = bool(data.get("clearCategories", False))
        categories = hub.library.clear_library(clear_categories=clear_categories)
        default_dir = DEFAULT_SLIDES_DIR.expanduser().resolve()
        default_dir.mkdir(parents=True, exist_ok=True)
        hub.slides_dir = default_dir
        hub.current_deck = ""
        hub.current_query = ""
        await hub.broadcast_library_updated()
        await hub.broadcast_presence()
        return web.json_response(
            {
                "ok": True,
                "slidesDir": str(hub.slides_dir),
                "categories": categories,
            }
        )

    async def handle_api_nav(request: web.Request) -> web.Response:
        data = await _read_json_dict(request)
        action = str(data.get("action", "")).strip().lower()
        if action not in ("next", "prev", "up", "down", "goto"):
            return web.json_response(
                {"ok": False, "error": "Invalid action; expected next, prev, up, down, or goto"},
                status=400,
            )
        state_key = hub.resolve_state_key(data)
        if not state_key:
            return web.json_response({"ok": False, "error": "No active deck"}, status=400)

        if action == "goto":
            st = hub.store.get(state_key)
            base_deck = state_key.split("?", 1)[0].strip().lower()
            if base_deck.endswith(".pdf"):
                raw_page = None
                for key_name in ("page", "pageIndex", "h", "indexh"):
                    if key_name in data and data[key_name] is not None:
                        raw_page = data[key_name]
                        break
                cur_pdf_page = safe_int(st.get("pdfPage", 0), 0)
                idx = max(0, safe_int(raw_page, cur_pdf_page) if raw_page is not None else cur_pdf_page)
                st["pdfPage"] = idx
                hub.store.schedule_save(state_key)
                await hub.broadcast(
                    {"type": "pdf_state", "deck": state_key, "page": idx, "pageIndex": idx},
                    deck_filter=state_key,
                )
                return web.json_response(
                    {"ok": True, "deck": state_key, "action": "goto", "page": idx, "pageIndex": idx}
                )
            cur = st["reveal"]
            new_rev = {
                "indexh": max(0, safe_int(data.get("indexh"), cur.get("indexh", 0))),
                "indexv": max(0, safe_int(data.get("indexv"), cur.get("indexv", 0))),
                "indexf": safe_int(data.get("indexf"), -1) if ("indexf" in data and data["indexf"] is not None) else -1,
                "overview": bool(data.get("overview", False)) if "overview" in data else bool(cur.get("overview", False)),
            }
            st["reveal"] = new_rev
            await hub.broadcast(
                {"type": "reveal_state", "deck": state_key, "state": new_rev},
                deck_filter=state_key,
            )
            return web.json_response({"ok": True, "deck": state_key, "action": "goto", "state": new_rev})

        await hub.broadcast(
            {"type": "nav_command", "deck": state_key, "action": action},
            deck_filter=state_key,
        )
        return web.json_response({"ok": True, "deck": state_key, "action": action})

    async def handle_api_board(request: web.Request) -> web.Response:
        data = await _read_json_dict(request)
        state_key = hub.resolve_state_key(data)
        if not state_key:
            return web.json_response({"ok": False, "error": "No active deck"}, status=400)
        st = hub.store.get(state_key)
        b = st["board"]
        if "active" in data:
            b["active"] = bool(data["active"])
        if "bg" in data and data["bg"] in ("grid", "white", "dark"):
            b["bg"] = data["bg"]
        if data.get("addPage"):
            if len(b["pages"]) < MAX_BOARD_PAGES:
                b["pages"].append([])
            b["pageIndex"] = len(b["pages"]) - 1
        elif "pageIndex" in data:
            pidx = safe_int(data["pageIndex"], b["pageIndex"])
            pidx = max(0, min(MAX_BOARD_PAGES - 1, pidx))
            b["pageIndex"] = min(pidx, len(b["pages"]) - 1)
        hub.store.schedule_save(state_key)
        await hub.broadcast(
            {"type": "board_state", "deck": state_key, "board": b},
            deck_filter=state_key,
        )
        return web.json_response({"ok": True, "deck": state_key, "board": b})

    async def handle_api_curtain(request: web.Request) -> web.Response:
        data = await _read_json_dict(request)
        state_key = hub.resolve_state_key(data)
        if not state_key:
            return web.json_response({"ok": False, "error": "No active deck"}, status=400)
        st = hub.store.get(state_key)
        c = st["curtain"]
        if "enabled" in data:
            c["enabled"] = bool(data["enabled"])
        if "fraction" in data:
            try:
                frac = float(data["fraction"])
                if math.isfinite(frac):
                    c["fraction"] = max(CURTAIN_MIN_FRACTION, min(CURTAIN_MAX_FRACTION, frac))
            except (TypeError, ValueError):
                return web.json_response({"ok": False, "error": "Invalid fraction"}, status=400)
        hub.store.schedule_save(state_key)
        await hub.broadcast(
            {
                "type": "curtain_state",
                "deck": state_key,
                "enabled": c["enabled"],
                "fraction": c["fraction"],
                "curtain": {"enabled": c["enabled"], "fraction": c["fraction"]},
            },
            deck_filter=state_key,
        )
        return web.json_response({"ok": True, "deck": state_key, "curtain": c})

    async def handle_api_viewport(request: web.Request) -> web.Response:
        data = await _read_json_dict(request)
        state_key = hub.resolve_state_key(data)
        if not state_key:
            return web.json_response({"ok": False, "error": "No active deck"}, status=400)
        st = hub.store.get(state_key)
        if data.get("reset"):
            vp: dict[str, Any] = {"scale": 1.0, "offsetX": 0.0, "offsetY": 0.0}
        else:
            src = dict(data["viewport"]) if isinstance(data.get("viewport"), dict) else dict(data)
            if "slideRect" in data and "slideRect" not in src:
                src["slideRect"] = data["slideRect"]
            vp = clamp_viewport(src, st.get("viewport"))
        st["viewport"] = vp
        vp_msg: dict[str, Any] = {
            "type": "viewport_state",
            "deck": state_key,
            "viewport": vp,
            "scale": vp["scale"],
            "offsetX": vp["offsetX"],
            "offsetY": vp["offsetY"],
        }
        if "slideRect" in vp:
            vp_msg["slideRect"] = vp["slideRect"]
        await hub.broadcast(vp_msg, deck_filter=state_key)
        return web.json_response({"ok": True, "deck": state_key, "viewport": vp})

    async def handle_api_blank(request: web.Request) -> web.Response:
        data = await _read_json_dict(request)
        cur_mode = str(hub.blank.get("mode", "none"))
        src = data.get("blank") if isinstance(data.get("blank"), dict) else data
        raw_mode = src.get("mode") if "mode" in src else data.get("mode")
        mode = normalize_blank_mode(raw_mode, cur_mode)
        if mode is None:
            return web.json_response(
                {"ok": False, "error": "Invalid blank mode; expected none, black, white, or toggle"},
                status=400,
            )
        blank_obj = {"mode": mode}
        hub.blank = blank_obj
        await hub.broadcast(
            {
                "type": "blank_state",
                "deck": hub.current_state_key(),
                "mode": mode,
                "blank": blank_obj,
            }
        )
        return web.json_response({"ok": True, "deck": hub.current_state_key(), "mode": mode, "blank": blank_obj})

    async def handle_api_timer(request: web.Request) -> web.Response:
        data = await _read_json_dict(request)
        cur = snapshot_timer_state(hub.timer)
        action = str(data.get("action", "")).strip().lower()

        if action == "start":
            secs = safe_float(data.get("seconds"), 0.0)
            if secs <= 0.0:
                return web.json_response(
                    {"ok": False, "error": "Invalid seconds; expected a positive number"},
                    status=400,
                )
            secs = min(MAX_TIMER_SECONDS, secs)
            label = str(data.get("label") or "").strip()[:48]
            now = time.time()
            timer_obj: dict[str, Any] = {
                "active": True,
                "running": True,
                "endsAt": round(now + secs, 3),
                "remainingSec": round(secs, 3),
                "totalSec": round(secs, 3),
                "label": label,
            }
        elif action == "pause":
            if cur["active"]:
                rem = max(0.0, cur["remainingSec"])
                timer_obj = {
                    "active": True,
                    "running": False,
                    "endsAt": 0.0,
                    "remainingSec": round(rem, 3),
                    "totalSec": round(max(cur["totalSec"], rem), 3),
                    "label": cur["label"],
                }
            else:
                timer_obj = default_timer_state()
        elif action == "resume":
            if not cur["active"]:
                return web.json_response({"ok": False, "error": "No active timer to resume"}, status=400)
            rem = max(0.0, cur["remainingSec"])
            ends_at = cur["endsAt"] if (cur["running"] and cur["endsAt"] > 0.0) else (time.time() + rem)
            timer_obj = {
                "active": True,
                "running": True,
                "endsAt": round(ends_at, 3),
                "remainingSec": round(rem, 3),
                "totalSec": round(max(cur["totalSec"], rem), 3),
                "label": cur["label"],
            }
        elif action in ("clear", "stop"):
            timer_obj = default_timer_state()
        else:
            return web.json_response(
                {"ok": False, "error": "Invalid action; expected start, pause, resume, clear, or stop"},
                status=400,
            )

        hub.timer = timer_obj
        await hub.broadcast(
            {
                "type": "timer_state",
                "deck": hub.current_state_key(),
                "timer": timer_obj,
            }
        )
        return web.json_response({"ok": True, "deck": hub.current_state_key(), "timer": timer_obj})

    async def handle_api_dir(request: web.Request) -> web.Response:
        if not _is_true_loopback(request, hub):
            return web.json_response(
                {"ok": False, "error": "Switching slides directory is restricted to localhost"},
                status=403,
            )
        data = await _read_json_dict(request)
        raw_dir = str(data.get("dir") or data.get("path") or "").strip()
        if not raw_dir:
            return web.json_response({"ok": False, "error": "Missing dir"}, status=400)
        new_dir = Path(raw_dir).expanduser().resolve()
        if not new_dir.is_dir():
            return web.json_response({"ok": False, "error": f"Directory not found: {new_dir}"}, status=400)
        hub.slides_dir = new_dir
        hub.current_deck = ""
        hub.current_query = ""
        await hub.broadcast_library_updated()
        await hub.broadcast_presence()
        decks, pdfs, _, _ = hub.library.merged_items(hub.slides_dir)
        return web.json_response(
            {
                "ok": True,
                "slidesDir": str(hub.slides_dir),
                "decksCount": len(decks),
                "pdfsCount": len(pdfs),
            }
        )

    async def clear_deck_and_broadcast(target_keys: list[str]) -> list[str]:
        cleared: list[str] = []
        seen: set[str] = set()
        for raw_key in target_keys:
            key = canonicalize_state_key(raw_key)
            if not key or key == "*" or key in seen:
                continue
            seen.add(key)
            st = hub.store.get(key)
            st["strokes"] = {}
            st["cards"] = {}
            st["board"]["pages"] = [[]]
            st["board"]["pageIndex"] = 0
            st["viewport"] = {"scale": 1.0, "offsetX": 0.0, "offsetY": 0.0}
            hub.store.schedule_save(key)
            await hub.broadcast(
                {
                    "type": "sync_full",
                    "deck": key,
                    "reveal": st["reveal"],
                    "pdfPage": st.get("pdfPage", 0),
                    "strokes": st["strokes"],
                    "cards": {},
                    "board": st["board"],
                    "curtain": st["curtain"],
                    "viewport": st["viewport"],
                    "blank": hub.blank,
                    "timer": snapshot_timer_state(hub.timer),
                    "clients": hub.client_counts(),
                },
                deck_filter=key,
            )
            await hub.broadcast(
                {"type": "card_clear", "deck": key, "slideKey": ""},
                roles={"launcher"},
            )
            await hub.broadcast(
                {"type": "clear_deck", "deck": key},
                roles={"launcher"},
            )
            cleared.append(key)
        return cleared

    async def handle_api_clear_deck(request: web.Request) -> web.Response:
        data: dict[str, Any] = {}
        try:
            body_text = (await request.text()).strip()
            if body_text:
                parsed = json.loads(body_text)
                if isinstance(parsed, dict):
                    data = parsed
        except Exception:
            raise web.HTTPBadRequest(text="Invalid JSON")

        raw_deck = str(data.get("deck", "")).strip()
        raw_query = str(data.get("query", "")).strip()
        target_keys: list[str] = []

        if raw_deck:
            if "?" in raw_deck:
                d_part, emb_q = raw_deck.split("?", 1)
                base_deck = normalize_deck_path(d_part)
                merged_q = canonicalize_query(f"{emb_q}&{raw_query}" if raw_query else emb_q)
            else:
                base_deck = normalize_deck_path(raw_deck)
                merged_q = canonicalize_query(raw_query)
            if base_deck:
                explicit_key = f"{base_deck}?{merged_q}" if merged_q else base_deck
                target_keys.append(explicit_key)
                # If caller passed only the filename (without query), also clear matching active/connected routes
                if not merged_q:
                    if hub.current_deck == base_deck and hub.current_query:
                        target_keys.append(hub.current_state_key())
                    for info in list(hub.clients.values()):
                        cdeck = info.get("deck", "")
                        if cdeck and cdeck != "*" and cdeck.split("?", 1)[0] == base_deck:
                            target_keys.append(cdeck)
        else:
            cur_key = hub.current_state_key()
            if cur_key:
                target_keys.append(cur_key)
            for info in list(hub.clients.values()):
                cdeck = info.get("deck", "")
                if not cdeck or cdeck == "*":
                    continue
                if not hub.current_deck or cdeck.split("?", 1)[0] == hub.current_deck:
                    target_keys.append(cdeck)

        cleared = await clear_deck_and_broadcast(target_keys)
        return web.json_response({"ok": True, "cleared": cleared})

    async def handle_ws(request: web.Request) -> web.WebSocketResponse:
        raw_role = request.query.get("role", "").strip().lower()
        role = raw_role if raw_role in ("pad", "launcher") else "stage"
        raw_deck = request.query.get("deck", "*").strip()
        raw_query = request.query.get("query", "").strip()
        if not raw_deck or raw_deck == "*":
            deck = "*"
            query = ""
            state_key = "*"
        else:
            if "?" in raw_deck:
                deck_part, embedded_q = raw_deck.split("?", 1)
                deck = normalize_deck_path(deck_part) or "*"
                combined_q = f"{embedded_q}&{raw_query}" if raw_query else embedded_q
            else:
                deck = normalize_deck_path(raw_deck) or "*"
                combined_q = raw_query
            query = canonicalize_query(combined_q) if deck != "*" else ""
            state_key = f"{deck}?{query}" if (deck != "*" and query) else deck

        ws = web.WebSocketResponse(heartbeat=20.0, max_msg_size=16 * 1024 * 1024)
        await ws.prepare(request)

        req_token = request.query.get("token", "")
        is_privileged_ws = (
            _is_true_loopback(request, hub)
            or _is_p2p_relayed(request, hub)
            or (role == "pad" and bool(req_token) and hmac.compare_digest(req_token, hub.pad_token))
        )
        hub.clients[ws] = {"role": role, "deck": state_key, "privileged": is_privileged_ws}

        try:
            # Only initialize hub.current_deck if no deck is currently active.
            # Prevents stale reconnecting tabs/devices from hijacking an active presentation!
            if hub.current_deck == "" and deck and deck != "*" and role in ("pad", "stage"):
                target, status = hub.resolve_slide_path(deck)
                if (
                    status == 200
                    and target is not None
                    and (
                        not hub.is_answer_pdf(deck, target)
                        or _is_true_loopback(request, hub)
                        or _is_p2p_relayed(request, hub)
                    )
                ):
                    hub.current_deck = deck
                    hub.current_query = query
                    await hub.broadcast(
                        {"type": "navigate_deck", "deck": deck, "query": query},
                        exclude=ws,
                        roles={"stage", "pad", "launcher"},
                    )

            # Send full initial state to this client
            if state_key and state_key != "*":
                state = hub.store.get(state_key)
                can_see_unpublished_ws = is_privileged_ws and role != "stage"
                cards_payload = (
                    state.get("cards", {})
                    if can_see_unpublished_ws
                    else filter_cards_for_stage(state.get("cards", {}))
                )
                await ws.send_str(
                    json.dumps(
                        {
                            "type": "sync_full",
                            "deck": state_key,
                            "reveal": state["reveal"],
                            "pdfPage": state.get("pdfPage", 0),
                            "strokes": state["strokes"],
                            "cards": cards_payload,
                            "board": state["board"],
                            "curtain": state["curtain"],
                            "viewport": state["viewport"],
                            "blank": hub.blank,
                            "timer": snapshot_timer_state(hub.timer),
                            "clients": hub.client_counts(),
                        },
                        ensure_ascii=False,
                        allow_nan=False,
                    )
                )
            else:
                init_presence: dict[str, Any] = {
                    "type": "presence",
                    "clients": hub.client_counts(),
                    "currentDeck": hub.current_deck,
                    "currentQuery": hub.current_query,
                    "blank": hub.blank,
                    "timer": snapshot_timer_state(hub.timer),
                }
                await ws.send_str(json.dumps(init_presence, ensure_ascii=False, allow_nan=False))

            await hub.broadcast_presence()

            async for msg in ws:
                if msg.type != WSMsgType.TEXT:
                    continue
                try:
                    data = json.loads(msg.data)
                except json.JSONDecodeError:
                    continue
                if not isinstance(data, dict):
                    continue

                mtype = data.get("type")
                client_deck = hub.clients.get(ws, {}).get("deck", "*")
                raw_msg_deck = data.get("deck")
                msg_deck = canonicalize_state_key(raw_msg_deck) if raw_msg_deck else ""
                if client_deck and client_deck != "*":
                    # Keep the socket's full state_key (including ?aud=ig/al) if msg omits deck or omits query on the same base deck
                    if not msg_deck or msg_deck == "*" or msg_deck == client_deck.split("?", 1)[0]:
                        active_deck = client_deck
                    else:
                        active_deck = msg_deck
                else:
                    active_deck = msg_deck or hub.current_state_key()
                state = hub.store.get(active_deck) if active_deck and active_deck != "*" else None

                if mtype == "open_deck":
                    new_deck = normalize_deck_path(str(data.get("deck", "")))
                    new_query = canonicalize_query(str(data.get("query", "")))
                    if new_deck:
                        target, status = hub.resolve_slide_path(new_deck)
                        if (
                            status == 200
                            and target is not None
                            and (
                                not hub.is_answer_pdf(new_deck, target)
                                or _is_true_loopback(request, hub)
                                or _is_p2p_relayed(request, hub)
                            )
                        ):
                            hub.current_deck = new_deck
                            hub.current_query = new_query
                            await hub.broadcast(
                                {"type": "navigate_deck", "deck": new_deck, "query": new_query},
                                exclude=ws,
                            )
                            await hub.broadcast_presence()

                elif mtype == "reveal_state" and state is not None:
                    rev = data.get("state")
                    if isinstance(rev, dict):
                        state["reveal"] = rev
                        await hub.broadcast(
                            {"type": "reveal_state", "deck": active_deck, "state": rev},
                            exclude=ws,
                            deck_filter=active_deck,
                        )

                elif mtype == "pdf_state" and state is not None:
                    raw_p = data.get("pageIndex") if data.get("pageIndex") is not None else data.get("page")
                    page_idx = max(0, safe_int(raw_p, 0))
                    state["pdfPage"] = page_idx
                    hub.store.schedule_save(active_deck)
                    await hub.broadcast(
                        {"type": "pdf_state", "deck": active_deck, "page": page_idx, "pageIndex": page_idx},
                        exclude=ws,
                        deck_filter=active_deck,
                    )

                elif mtype == "stroke_start" and state is not None:
                    cleaned_stroke = _sanitize_stroke(data.get("stroke"))
                    if cleaned_stroke is not None:
                        out_start: dict[str, Any] = {
                            "type": "stroke_start",
                            "deck": active_deck,
                            "stroke": cleaned_stroke,
                        }
                        raw_target = data.get("target")
                        if raw_target in ("slide", "board"):
                            out_start["target"] = raw_target
                        raw_skey = data.get("slideKey")
                        if raw_skey is not None:
                            skey_str = str(raw_skey).strip()
                            if skey_str:
                                out_start["slideKey"] = normalize_slide_key(skey_str, state.get("reveal"))
                        raw_pidx = data.get("pageIndex")
                        if raw_pidx is not None and not isinstance(raw_pidx, bool):
                            out_start["pageIndex"] = max(
                                0,
                                min(MAX_BOARD_PAGES - 1, safe_int(raw_pidx, state["board"]["pageIndex"])),
                            )
                        await hub.broadcast(out_start, exclude=ws, deck_filter=active_deck)

                elif mtype == "stroke_points" and state is not None:
                    clean_pts = _sanitize_points(data.get("points"))
                    sid = str(data.get("strokeId") or "").strip()
                    if sid and clean_pts:
                        await hub.broadcast(
                            {"type": "stroke_points", "deck": active_deck, "strokeId": sid, "points": clean_pts},
                            exclude=ws,
                            deck_filter=active_deck,
                        )

                elif mtype == "stroke_cancel" and state is not None:
                    await hub.broadcast(
                        {
                            "type": "stroke_cancel",
                            "deck": active_deck,
                            "strokeId": str(data.get("strokeId") or "").strip(),
                        },
                        exclude=ws,
                        deck_filter=active_deck,
                    )

                elif mtype == "stroke_end" and state is not None:
                    target = data.get("target", "slide")  # "slide" | "board"
                    stroke = _sanitize_stroke(data.get("stroke"))
                    if stroke is not None:
                        out_msg: dict[str, Any] = {
                            "type": "stroke_end",
                            "deck": active_deck,
                            "target": target,
                            "stroke": stroke,
                        }
                        if target == "board":
                            pidx = safe_int(data.get("pageIndex"), state["board"]["pageIndex"])
                            pidx = max(0, min(MAX_BOARD_PAGES - 1, pidx))
                            while len(state["board"]["pages"]) <= pidx:
                                state["board"]["pages"].append([])
                            state["board"]["pages"][pidx].append(stroke)
                            out_msg["pageIndex"] = pidx
                        else:
                            skey = normalize_slide_key(data.get("slideKey"), state.get("reveal"))
                            state["strokes"].setdefault(skey, []).append(stroke)
                            out_msg["slideKey"] = skey
                        hub.store.schedule_save(active_deck)
                        await hub.broadcast(out_msg, exclude=ws, deck_filter=active_deck)

                elif mtype == "set_strokes" and state is not None:
                    target = data.get("target", "slide")
                    raw_strokes_list = data.get("strokes", [])
                    if isinstance(raw_strokes_list, list):
                        strokes_list = _sanitize_strokes(raw_strokes_list)
                        out_msg = {
                            "type": "set_strokes",
                            "deck": active_deck,
                            "target": target,
                            "strokes": strokes_list,
                        }
                        if target == "board":
                            pidx = safe_int(data.get("pageIndex"), state["board"]["pageIndex"])
                            pidx = max(0, min(MAX_BOARD_PAGES - 1, pidx))
                            while len(state["board"]["pages"]) <= pidx:
                                state["board"]["pages"].append([])
                            state["board"]["pages"][pidx] = strokes_list
                            out_msg["pageIndex"] = pidx
                        else:
                            skey = normalize_slide_key(data.get("slideKey"), state.get("reveal"))
                            if strokes_list:
                                state["strokes"][skey] = strokes_list
                            else:
                                state["strokes"].pop(skey, None)
                            out_msg["slideKey"] = skey
                        hub.store.schedule_save(active_deck)
                        await hub.broadcast(out_msg, exclude=ws, deck_filter=active_deck)

                elif mtype == "clear_deck":
                    target_key = active_deck if (active_deck and active_deck != "*") else hub.current_state_key()
                    if target_key:
                        await clear_deck_and_broadcast([target_key])

                elif mtype == "clear_slide" and state is not None:
                    target = data.get("target", "slide")
                    if target == "board":
                        pidx = max(0, min(MAX_BOARD_PAGES - 1, safe_int(data.get("pageIndex"), state["board"]["pageIndex"])))
                        while len(state["board"]["pages"]) <= pidx:
                            state["board"]["pages"].append([])
                        state["board"]["pages"][pidx] = []
                        hub.store.schedule_save(active_deck)
                        await hub.broadcast(
                            {"type": "set_strokes", "deck": active_deck, "target": "board", "pageIndex": pidx, "strokes": []},
                            exclude=ws,
                            deck_filter=active_deck,
                        )
                    else:
                        skey = normalize_slide_key(data.get("slideKey"), state.get("reveal"))
                        state["strokes"].pop(skey, None)
                        hub.store.schedule_save(active_deck)
                        await hub.broadcast(
                            {"type": "set_strokes", "deck": active_deck, "target": "slide", "slideKey": skey, "strokes": []},
                            exclude=ws,
                            deck_filter=active_deck,
                        )

                elif mtype == "card_upsert" and state is not None:
                    if not (is_privileged_ws and role != "stage"):
                        continue
                    raw_card = data.get("card")
                    if isinstance(raw_card, dict):
                        skey = normalize_card_slide_key(data.get("slideKey"), active_deck, state)
                        cards_map = state.setdefault("cards", {})
                        slide_cards = cards_map.setdefault(skey, [])
                        existing_idx = -1
                        existing_card = None
                        cand_id = str(raw_card.get("id") or "").strip()
                        if cand_id:
                            for i, c in enumerate(slide_cards):
                                if isinstance(c, dict) and c.get("id") == cand_id:
                                    existing_idx = i
                                    existing_card = c
                                    break
                        was_published = bool(existing_card.get("published", True)) if existing_card else False
                        card = normalize_card(
                            raw_card,
                            existing=existing_card,
                            existing_slide_cards=slide_cards,
                        )
                        # Deduplicate card id across other slides
                        for other_sk in list(cards_map.keys()):
                            if other_sk == skey:
                                continue
                            other_list = cards_map.get(other_sk)
                            if isinstance(other_list, list):
                                new_other = [
                                    c for c in other_list if not (isinstance(c, dict) and c.get("id") == card["id"])
                                ]
                                if len(new_other) != len(other_list):
                                    if new_other:
                                        cards_map[other_sk] = new_other
                                    else:
                                        cards_map.pop(other_sk, None)
                                    await hub.broadcast(
                                        {
                                            "type": "card_remove",
                                            "deck": active_deck,
                                            "slideKey": other_sk,
                                            "cardId": card["id"],
                                        },
                                        exclude=ws,
                                        roles={"stage", "pad", "launcher"},
                                        deck_filter=active_deck,
                                    )
                        if existing_idx >= 0:
                            slide_cards[existing_idx] = card
                        else:
                            slide_cards.append(card)
                        msg_out = {
                            "type": "card_upsert",
                            "deck": active_deck,
                            "slideKey": skey,
                            "card": card,
                        }
                        if card["published"]:
                            await hub.broadcast(
                                msg_out,
                                exclude=ws,
                                roles={"stage", "pad", "launcher"},
                                deck_filter=active_deck,
                            )
                        else:
                            await hub.broadcast(
                                msg_out,
                                exclude=ws,
                                roles={"pad", "launcher"},
                                deck_filter=active_deck,
                                privileged_only=True,
                            )
                            if was_published:
                                await hub.broadcast(
                                    {
                                        "type": "card_remove",
                                        "deck": active_deck,
                                        "slideKey": skey,
                                        "cardId": card["id"],
                                    },
                                    roles={"stage", "pad", "launcher"},
                                    deck_filter=active_deck,
                                    unprivileged_or_stage_only=True,
                                )

                elif mtype == "card_remove" and state is not None:
                    if not (is_privileged_ws and role != "stage"):
                        continue
                    card_id = str(data.get("cardId") or data.get("id") or "").strip()
                    if card_id:
                        raw_sk = data.get("slideKey")
                        pref_sk = normalize_card_slide_key(raw_sk, active_deck, state) if raw_sk else None
                        found_sk, found_idx, _ = _find_card_in_state(state, card_id, preferred_slide_key=pref_sk)
                        if found_sk is not None and found_idx >= 0:
                            cards_map = state.setdefault("cards", {})
                            cards_map[found_sk].pop(found_idx)
                            if not cards_map[found_sk]:
                                cards_map.pop(found_sk, None)
                            await hub.broadcast(
                                {
                                    "type": "card_remove",
                                    "deck": active_deck,
                                    "slideKey": found_sk,
                                    "cardId": card_id,
                                },
                                exclude=ws,
                                roles={"stage", "pad", "launcher"},
                                deck_filter=active_deck,
                            )

                elif mtype == "card_clear" and state is not None:
                    if not (is_privileged_ws and role != "stage"):
                        continue
                    clear_all = _parse_bool_flag(data.get("all"), default=False)
                    raw_sk = str(data.get("slideKey") or "").strip()
                    cards_map = state.setdefault("cards", {})
                    if clear_all:
                        state["cards"] = {}
                        skey = ""
                    elif raw_sk:
                        skey = normalize_card_slide_key(raw_sk, active_deck, state)
                        cards_map.pop(skey, None)
                    else:
                        skey = effective_slide_key(active_deck, state)
                        cards_map.pop(skey, None)
                    await hub.broadcast(
                        {
                            "type": "card_clear",
                            "deck": active_deck,
                            "slideKey": skey,
                        },
                        exclude=ws,
                        roles={"stage", "pad", "launcher"},
                        deck_filter=active_deck,
                    )

                elif mtype == "board_state" and state is not None:
                    b = state["board"]
                    if "active" in data:
                        b["active"] = bool(data["active"])
                    if "bg" in data and data["bg"] in ("grid", "white", "dark"):
                        b["bg"] = data["bg"]
                    if data.get("addPage"):
                        if len(b["pages"]) < MAX_BOARD_PAGES:
                            b["pages"].append([])
                        b["pageIndex"] = len(b["pages"]) - 1
                    elif "pageIndex" in data:
                        pidx = safe_int(data["pageIndex"], b["pageIndex"])
                        pidx = max(0, min(MAX_BOARD_PAGES - 1, pidx))
                        b["pageIndex"] = min(pidx, len(b["pages"]) - 1)
                    hub.store.schedule_save(active_deck)
                    await hub.broadcast(
                        {"type": "board_state", "deck": active_deck, "board": b},
                        exclude=ws,
                        deck_filter=active_deck,
                    )

                elif mtype == "curtain_state" and state is not None:
                    c = state["curtain"]
                    src = data.get("curtain") if isinstance(data.get("curtain"), dict) else data
                    if "enabled" in src:
                        c["enabled"] = bool(src["enabled"])
                    if "fraction" in src:
                        try:
                            frac = float(src["fraction"])
                            if math.isfinite(frac):
                                c["fraction"] = max(CURTAIN_MIN_FRACTION, min(CURTAIN_MAX_FRACTION, frac))
                        except (TypeError, ValueError):
                            pass
                    hub.store.schedule_save(active_deck)
                    await hub.broadcast(
                        {
                            "type": "curtain_state",
                            "deck": active_deck,
                            "enabled": c["enabled"],
                            "fraction": c["fraction"],
                            "curtain": {"enabled": c["enabled"], "fraction": c["fraction"]},
                        },
                        exclude=ws,
                        deck_filter=active_deck,
                    )

                elif mtype == "viewport_state" and state is not None:
                    src = dict(data["viewport"]) if isinstance(data.get("viewport"), dict) else dict(data)
                    if "slideRect" in data and "slideRect" not in src:
                        src["slideRect"] = data["slideRect"]
                    vp = clamp_viewport(src, state.get("viewport"))
                    state["viewport"] = vp
                    vp_msg: dict[str, Any] = {
                        "type": "viewport_state",
                        "deck": active_deck,
                        "viewport": vp,
                        "scale": vp["scale"],
                        "offsetX": vp["offsetX"],
                        "offsetY": vp["offsetY"],
                    }
                    if "slideRect" in vp:
                        vp_msg["slideRect"] = vp["slideRect"]
                    await hub.broadcast(
                        vp_msg,
                        exclude=ws,
                        deck_filter=active_deck,
                    )

                elif mtype == "blank_state":
                    src = data.get("blank") if isinstance(data.get("blank"), dict) else data
                    raw_mode = src.get("mode") if "mode" in src else data.get("mode")
                    cur_mode = str(hub.blank.get("mode", "none"))
                    mode = normalize_blank_mode(raw_mode, cur_mode)
                    if mode is not None:
                        blank_obj = {"mode": mode}
                        hub.blank = blank_obj
                        await hub.broadcast(
                            {
                                "type": "blank_state",
                                "deck": hub.current_state_key(),
                                "mode": mode,
                                "blank": blank_obj,
                            },
                            exclude=ws,
                        )

                elif mtype == "timer_state":
                    src = data.get("timer") if isinstance(data.get("timer"), dict) else data
                    timer_obj = normalize_timer_state(src, hub.timer)
                    hub.timer = timer_obj
                    await hub.broadcast(
                        {
                            "type": "timer_state",
                            "deck": hub.current_state_key(),
                            "timer": timer_obj,
                        },
                        exclude=ws,
                    )

                elif mtype == "laser" and state is not None:
                    active_flag = bool(data.get("active"))
                    laser_out: dict[str, Any] = {"type": "laser", "deck": active_deck, "active": active_flag}
                    if active_flag and data.get("x") is not None and data.get("y") is not None:
                        try:
                            lx = float(data["x"])
                            ly = float(data["y"])
                            if math.isfinite(lx) and math.isfinite(ly):
                                laser_out["x"] = lx
                                laser_out["y"] = ly
                            else:
                                continue
                        except (TypeError, ValueError):
                            continue
                    await hub.broadcast(laser_out, exclude=ws, deck_filter=active_deck)

                elif mtype == "dom_event" and state is not None:
                    await hub.broadcast(data, exclude=ws, deck_filter=active_deck)

        finally:
            hub.clients.pop(ws, None)
            await hub.broadcast_presence()

        return ws

    async def handle_slides(request: web.Request) -> web.StreamResponse:
        rel = request.match_info.get("path", "")
        if not rel or rel.endswith("/"):
            rel = rel + "index.html"

        candidate, status = hub.resolve_slide_path(rel)
        if status == 403:
            raise web.HTTPForbidden()
        if status != 200 or candidate is None:
            raise web.HTTPNotFound()
        if hub.is_answer_pdf(rel, candidate) and not (_is_true_loopback(request, hub) or _is_p2p_relayed(request, hub)):
            raise web.HTTPForbidden()

        # Inject SlidePad overlay dynamically into HTML files (in memory only!)
        if candidate.suffix.lower() in (".html", ".htm"):
            raw = candidate.read_text(encoding="utf-8", errors="replace")
            raw = inject_overlay_html(raw)
            return web.Response(
                text=raw,
                content_type="text/html",
                charset="utf-8",
                headers=NO_CACHE_HEADERS,
            )

        # Videos, images, PDFs, SVGs: serve with native Range support
        resp = web.FileResponse(candidate)
        ctype, _ = mimetypes.guess_type(str(candidate))
        if ctype:
            resp.content_type = ctype
        return resp

    async def handle_api_pdf_meta(request: web.Request) -> web.Response:
        rel = request.query.get("file", "").strip()
        if not rel:
            return web.json_response({"ok": False, "error": "Missing file parameter"}, status=400)
        candidate, status = hub.resolve_slide_path(rel)
        if status == 403:
            return web.json_response({"ok": False, "error": "Forbidden"}, status=403)
        if status != 200 or candidate is None:
            return web.json_response({"ok": False, "error": "PDF not found"}, status=404)
        if candidate.suffix.lower() != ".pdf":
            return web.json_response({"ok": False, "error": "Target file is not a PDF"}, status=400)
        if hub.is_answer_pdf(rel, candidate) and not (_is_true_loopback(request, hub) or _is_p2p_relayed(request, hub)):
            return web.json_response({"ok": False, "error": "Forbidden"}, status=403)
        try:
            meta = await _run_pdf_meta(candidate)
        except Exception as exc:
            return web.json_response({"ok": False, "error": str(exc)}, status=500)
        return web.json_response(
            {
                "ok": True,
                "pageCount": meta["pageCount"],
                "pages": meta["pages"],
            },
            headers={"Cache-Control": "no-store"},
        )

    async def handle_api_pdf_page(request: web.Request) -> web.Response:
        rel = request.query.get("file", "").strip()
        if not rel:
            return web.json_response({"ok": False, "error": "Missing file parameter"}, status=400)
        candidate, status = hub.resolve_slide_path(rel)
        if status == 403:
            return web.json_response({"ok": False, "error": "Forbidden"}, status=403)
        if status != 200 or candidate is None:
            return web.json_response({"ok": False, "error": "PDF not found"}, status=404)
        if candidate.suffix.lower() != ".pdf":
            return web.json_response({"ok": False, "error": "Target file is not a PDF"}, status=400)
        if hub.is_answer_pdf(rel, candidate) and not (_is_true_loopback(request, hub) or _is_p2p_relayed(request, hub)):
            return web.json_response({"ok": False, "error": "Forbidden"}, status=403)

        raw_page = request.query.get("page", "0").strip()
        try:
            page_idx = int(raw_page)
        except ValueError:
            return web.json_response({"ok": False, "error": "Invalid page parameter"}, status=400)
        if page_idx < 0:
            return web.json_response({"ok": False, "error": "Page index must be >= 0"}, status=400)

        raw_size = request.query.get("size", "2200").strip()
        try:
            req_size = int(raw_size)
        except ValueError:
            req_size = 2200
        clamped_size = max(600, min(2800, req_size))

        try:
            png_bytes = await _run_pdf_render_page(candidate, page_idx, clamped_size)
        except IndexError as exc:
            return web.json_response({"ok": False, "error": str(exc)}, status=400)
        except Exception as exc:
            return web.json_response({"ok": False, "error": str(exc)}, status=500)

        return web.Response(
            body=png_bytes,
            content_type="image/png",
            headers={"Cache-Control": "no-store"},
        )

    async def handle_api_cards(request: web.Request) -> web.Response:
        state_key = hub.resolve_state_key(
            {
                "deck": request.query.get("deck", "").strip(),
                "query": request.query.get("query", "").strip(),
            }
        )
        if not state_key:
            return web.json_response(
                {"ok": True, "deck": "", "slideKey": "", "cards": [], "allCards": {}},
                headers={"Cache-Control": "no-store"},
            )
        st = hub.store.get(state_key)
        req_token = request.query.get("token", "")
        can_see_unpublished = (
            _is_true_loopback(request, hub)
            or _is_p2p_relayed(request, hub)
            or (bool(req_token) and hmac.compare_digest(req_token, hub.pad_token))
        )
        raw_all = st.get("cards", {})
        all_cards = (
            {k: list(v) for k, v in raw_all.items() if isinstance(v, list) and v}
            if can_see_unpublished
            else filter_cards_for_stage(raw_all)
        )
        raw_sk = request.query.get("slideKey", "").strip()
        eff_sk = normalize_card_slide_key(raw_sk, state_key, st) if raw_sk else effective_slide_key(state_key, st)
        return web.json_response(
            {
                "ok": True,
                "deck": state_key,
                "slideKey": eff_sk,
                "cards": list(all_cards.get(eff_sk, [])),
                "allCards": all_cards,
            },
            headers={"Cache-Control": "no-store"},
        )

    async def handle_api_inject(request: web.Request) -> web.Response:
        if not (_is_true_loopback(request, hub) or _is_p2p_relayed(request, hub)):
            return web.json_response(
                {"ok": False, "error": "Injecting cards is restricted to localhost or P2P relay"},
                status=403,
            )
        data = await _read_json_dict(request)
        state_key = hub.resolve_state_key(data)
        if not state_key:
            return web.json_response({"ok": False, "error": "No active deck"}, status=400)
        st = hub.store.get(state_key)
        cards_map = st.setdefault("cards", {})
        action = str(data.get("action") or "add").strip().lower()
        raw_sk = data.get("slideKey") if data.get("slideKey") is not None else data.get("slide_key")

        if action == "list":
            eff_sk = normalize_card_slide_key(raw_sk, state_key, st) if raw_sk else effective_slide_key(state_key, st)
            all_cards = {k: list(v) for k, v in cards_map.items() if isinstance(v, list) and v}
            return web.json_response(
                {
                    "ok": True,
                    "deck": state_key,
                    "slideKey": eff_sk,
                    "cards": list(all_cards.get(eff_sk, [])),
                    "allCards": all_cards,
                    "cardsCount": count_cards(all_cards),
                }
            )

        if action == "add":
            src = dict(data["card"]) if isinstance(data.get("card"), dict) else dict(data)
            for flag_key in ("preview", "teacherOnly", "teacher_only", "published"):
                if flag_key in data and flag_key not in src:
                    src[flag_key] = data[flag_key]
            raw_kind = str(src.get("kind") or "text").strip().lower()
            if raw_kind not in CARD_ALLOWED_KINDS:
                return web.json_response(
                    {"ok": False, "error": f"Invalid card kind '{raw_kind}'; expected latex, text, or svg"},
                    status=400,
                )
            content = str(src.get("content") or "")
            if not content.strip():
                return web.json_response({"ok": False, "error": "Missing card content"}, status=400)

            skey = normalize_card_slide_key(raw_sk, state_key, st)
            slide_cards = cards_map.setdefault(skey, [])
            card = normalize_card(src, existing_slide_cards=slide_cards)
            # Deduplicate card id across other slides
            for other_sk in list(cards_map.keys()):
                if other_sk == skey:
                    continue
                other_list = cards_map.get(other_sk)
                if isinstance(other_list, list):
                    new_other = [
                        c for c in other_list if not (isinstance(c, dict) and c.get("id") == card["id"])
                    ]
                    if len(new_other) != len(other_list):
                        if new_other:
                            cards_map[other_sk] = new_other
                        else:
                            cards_map.pop(other_sk, None)
                        await hub.broadcast(
                            {
                                "type": "card_remove",
                                "deck": state_key,
                                "slideKey": other_sk,
                                "cardId": card["id"],
                            },
                            roles={"stage", "pad", "launcher"},
                            deck_filter=state_key,
                        )
            # Replace if caller passed an explicit id that already exists on this slide
            replaced = False
            was_published = False
            for idx, old in enumerate(slide_cards):
                if isinstance(old, dict) and old.get("id") == card["id"]:
                    was_published = bool(old.get("published", True))
                    slide_cards[idx] = card
                    replaced = True
                    break
            if not replaced:
                slide_cards.append(card)

            msg_out = {
                "type": "card_upsert",
                "deck": state_key,
                "slideKey": skey,
                "card": card,
            }
            if card["published"]:
                await hub.broadcast(
                    msg_out,
                    roles={"stage", "pad", "launcher"},
                    deck_filter=state_key,
                )
            else:
                await hub.broadcast(
                    msg_out,
                    roles={"pad", "launcher"},
                    deck_filter=state_key,
                    privileged_only=True,
                )
                if was_published:
                    await hub.broadcast(
                        {
                            "type": "card_remove",
                            "deck": state_key,
                            "slideKey": skey,
                            "cardId": card["id"],
                        },
                        roles={"stage", "pad", "launcher"},
                        deck_filter=state_key,
                        unprivileged_or_stage_only=True,
                    )
            return web.json_response(
                {
                    "ok": True,
                    "deck": state_key,
                    "slideKey": skey,
                    "card": card,
                    "cardsCount": count_cards(cards_map),
                }
            )

        if action == "update":
            src = dict(data["card"]) if isinstance(data.get("card"), dict) else dict(data)
            for flag_key in ("preview", "teacherOnly", "teacher_only", "published"):
                if flag_key in data and flag_key not in src:
                    src[flag_key] = data[flag_key]
            card_id = str(data.get("id") or data.get("cardId") or src.get("id") or "").strip()
            if not card_id:
                return web.json_response({"ok": False, "error": "Missing card id"}, status=400)
            pref_sk = normalize_card_slide_key(raw_sk, state_key, st) if raw_sk else None
            found_sk, found_idx, existing = _find_card_in_state(st, card_id, preferred_slide_key=pref_sk)
            if found_sk is None or found_idx < 0 or existing is None:
                return web.json_response({"ok": False, "error": f"Card not found: {card_id}"}, status=404)
            if "kind" in src and src["kind"] is not None:
                rk = str(src["kind"]).strip().lower()
                if rk and rk not in CARD_ALLOWED_KINDS:
                    return web.json_response(
                        {"ok": False, "error": f"Invalid card kind '{rk}'; expected latex, text, or svg"},
                        status=400,
                    )
            was_published = bool(existing.get("published", True))
            card = normalize_card(src, existing=existing, existing_slide_cards=cards_map[found_sk])
            cards_map[found_sk][found_idx] = card
            msg_out = {
                "type": "card_upsert",
                "deck": state_key,
                "slideKey": found_sk,
                "card": card,
            }
            if card["published"]:
                await hub.broadcast(
                    msg_out,
                    roles={"stage", "pad", "launcher"},
                    deck_filter=state_key,
                )
            else:
                await hub.broadcast(
                    msg_out,
                    roles={"pad", "launcher"},
                    deck_filter=state_key,
                    privileged_only=True,
                )
                if was_published:
                    await hub.broadcast(
                        {
                            "type": "card_remove",
                            "deck": state_key,
                            "slideKey": found_sk,
                            "cardId": card["id"],
                        },
                        roles={"stage", "pad", "launcher"},
                        deck_filter=state_key,
                        unprivileged_or_stage_only=True,
                    )
            return web.json_response(
                {
                    "ok": True,
                    "deck": state_key,
                    "slideKey": found_sk,
                    "card": card,
                    "cardsCount": count_cards(cards_map),
                }
            )

        if action == "publish":
            card_id = str(data.get("id") or data.get("cardId") or "").strip()
            if not card_id:
                return web.json_response({"ok": False, "error": "Missing card id"}, status=400)
            pref_sk = normalize_card_slide_key(raw_sk, state_key, st) if raw_sk else None
            found_sk, found_idx, existing = _find_card_in_state(st, card_id, preferred_slide_key=pref_sk)
            if found_sk is None or found_idx < 0 or existing is None:
                return web.json_response({"ok": False, "error": f"Card not found: {card_id}"}, status=404)
            existing["published"] = True
            await hub.broadcast(
                {
                    "type": "card_upsert",
                    "deck": state_key,
                    "slideKey": found_sk,
                    "card": existing,
                },
                roles={"stage", "pad", "launcher"},
                deck_filter=state_key,
            )
            return web.json_response(
                {
                    "ok": True,
                    "deck": state_key,
                    "slideKey": found_sk,
                    "card": existing,
                    "cardsCount": count_cards(cards_map),
                }
            )

        if action == "remove":
            card_id = str(data.get("id") or data.get("cardId") or "").strip()
            if not card_id:
                return web.json_response({"ok": False, "error": "Missing card id"}, status=400)
            pref_sk = normalize_card_slide_key(raw_sk, state_key, st) if raw_sk else None
            found_sk, found_idx, _ = _find_card_in_state(st, card_id, preferred_slide_key=pref_sk)
            if found_sk is None or found_idx < 0:
                return web.json_response({"ok": False, "error": f"Card not found: {card_id}"}, status=404)
            cards_map[found_sk].pop(found_idx)
            if not cards_map[found_sk]:
                cards_map.pop(found_sk, None)
            await hub.broadcast(
                {
                    "type": "card_remove",
                    "deck": state_key,
                    "slideKey": found_sk,
                    "cardId": card_id,
                },
                roles={"stage", "pad", "launcher"},
                deck_filter=state_key,
            )
            return web.json_response(
                {
                    "ok": True,
                    "deck": state_key,
                    "slideKey": found_sk,
                    "removedId": card_id,
                    "cardsCount": count_cards(cards_map),
                }
            )

        if action == "clear":
            clear_all = _parse_bool_flag(data.get("all"), default=False)
            raw_sk_str = str(raw_sk or "").strip()
            if clear_all:
                st["cards"] = {}
                cleared_sk = ""
            elif raw_sk_str:
                cleared_sk = normalize_card_slide_key(raw_sk_str, state_key, st)
                cards_map.pop(cleared_sk, None)
            else:
                cleared_sk = effective_slide_key(state_key, st)
                cards_map.pop(cleared_sk, None)
            await hub.broadcast(
                {
                    "type": "card_clear",
                    "deck": state_key,
                    "slideKey": cleared_sk,
                },
                roles={"stage", "pad", "launcher"},
                deck_filter=state_key,
            )
            return web.json_response(
                {
                    "ok": True,
                    "deck": state_key,
                    "slideKey": cleared_sk,
                    "cardsCount": count_cards(st.get("cards", {})),
                }
            )

        return web.json_response(
            {"ok": False, "error": "Invalid action; expected add, update, publish, remove, clear, or list"},
            status=400,
        )

    async def handle_api_export_pdf(request: web.Request) -> web.StreamResponse:
        if not (_is_true_loopback(request, hub) or _is_p2p_relayed(request, hub)):
            return web.json_response(
                {"ok": False, "error": "Exporting PDF is restricted to localhost or P2P relay"},
                status=403,
            )
        data = await _read_json_dict(request, allow_empty=True)

        scope = str(data.get("scope") or "annotated").strip().lower()
        if scope not in ("annotated", "all"):
            return web.json_response(
                {"ok": False, "error": "Invalid scope; expected annotated or all"},
                status=400,
            )
        include_unpublished = _parse_bool_flag(data.get("includeUnpublishedCards"), default=False)

        state_key = hub.resolve_state_key(data)
        if not state_key:
            return web.json_response({"ok": False, "error": "当前课件暂无可导出的板书页面"}, status=400)

        export_bin = _find_pdf_export_bin()
        if export_bin is None:
            return web.json_response(
                {"ok": False, "error": "Missing native PDF exporter binary (bin/slidepad-pdf-export)"},
                status=500,
            )

        base_deck = state_key.split("?", 1)[0]
        deck_path, deck_status = hub.resolve_slide_path(base_deck)
        wants_pdf = base_deck.lower().endswith(".pdf")
        if wants_pdf and (deck_status != 200 or deck_path is None):
            return web.json_response(
                {"ok": False, "error": "源 PDF 文件不存在或无法访问"},
                status=404 if deck_status == 404 else 403,
            )
        is_pdf = wants_pdf and deck_status == 200 and deck_path is not None
        deck_stem = Path(base_deck).stem or "SlidePad"
        deck_title = deck_stem.replace("_", " ").strip() or "SlidePad"

        st = hub.store.get(state_key)
        strokes_map: dict[str, Any] = st.get("strokes") or {}
        cards_map: dict[str, Any] = st.get("cards") or {}
        board_obj: dict[str, Any] = st.get("board") or {}

        def _collect_cards(keys: list[str]) -> list[dict[str, Any]]:
            out: list[dict[str, Any]] = []
            seen_ids: set[str] = set()
            for k in keys:
                clist = cards_map.get(k)
                if not isinstance(clist, list):
                    continue
                for c in clist:
                    if not isinstance(c, dict):
                        continue
                    if not include_unpublished and c.get("published", True) is False:
                        continue
                    cid = str(c.get("id") or "")
                    if cid and cid in seen_ids:
                        continue
                    if cid:
                        seen_ids.add(cid)
                    out.append(c)
            return out

        def _collect_strokes(keys: list[str]) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
            merged: list[dict[str, Any]] = []
            for k in keys:
                items = strokes_map.get(k)
                if isinstance(items, list):
                    merged.extend(items)
            return _split_strokes_and_diagrams(merged)

        pages_manifest: list[dict[str, Any]] = []
        if is_pdf and deck_path is not None:
            try:
                meta = await _run_pdf_meta(deck_path)
                page_count = max(0, int(meta.get("pageCount", 0)))
            except Exception as exc:
                return web.json_response({"ok": False, "error": f"Failed to read PDF metadata: {exc}"}, status=500)
            for idx in range(page_count):
                ink, diags = _collect_strokes([f"pdf-{idx}", f"pdf:page-{idx}"])
                cards = _collect_cards([f"pdf:page-{idx}", f"pdf-{idx}"])
                if scope == "all" or ink or diags or cards:
                    pages_manifest.append(
                        {
                            "kind": "pdf",
                            "pdfPageIndex": idx,
                            "label": f"第 {idx + 1} 页",
                            "boardStyle": "light",
                            "strokes": ink,
                            "diagrams": diags,
                            "cards": cards,
                        }
                    )
        else:
            slide_keys: set[str] = set()
            for k, v in strokes_map.items():
                if isinstance(v, list) and v and not k.startswith(("board:", "pdf:", "pdf-")):
                    slide_keys.add(k)
            for k, v in cards_map.items():
                if isinstance(v, list) and v and not k.startswith(("board:", "pdf:", "pdf-")):
                    slide_keys.add(k)
            for skey in _sort_slide_keys(slide_keys):
                ink, diags = _collect_strokes([skey])
                cards = _collect_cards([skey])
                if ink or diags or cards:
                    pages_manifest.append(
                        {
                            "kind": "slide",
                            "pdfPageIndex": 0,
                            "label": f"Slide {skey}",
                            "boardStyle": "light",
                            "strokes": ink,
                            "diagrams": diags,
                            "cards": cards,
                        }
                    )

        # Always append non-empty scratchpad board pages
        raw_bg = str(board_obj.get("bg") or "grid").strip().lower()
        board_style = "light" if raw_bg == "white" else (raw_bg if raw_bg in ("grid", "dots", "light", "dark") else "grid")
        board_pages = board_obj.get("pages") if isinstance(board_obj.get("pages"), list) else []
        board_card_indices: list[int] = []
        for k in cards_map.keys():
            m_b = re.fullmatch(r"board:(\d+)", str(k))
            if m_b:
                board_card_indices.append(int(m_b.group(1)))
        max_board_idx = max([len(board_pages) - 1] + board_card_indices) if (board_pages or board_card_indices) else -1
        for bidx in range(max_board_idx + 1):
            raw_b_strokes = board_pages[bidx] if bidx < len(board_pages) and isinstance(board_pages[bidx], list) else []
            ink, diags = _split_strokes_and_diagrams(raw_b_strokes)
            cards = _collect_cards([f"board:{bidx}"])
            if ink or diags or cards:
                pages_manifest.append(
                    {
                        "kind": "board",
                        "pdfPageIndex": 0,
                        "label": f"白板 P{bidx + 1}",
                        "boardStyle": board_style,
                        "strokes": ink,
                        "diagrams": diags,
                        "cards": cards,
                    }
                )

        if not pages_manifest:
            return web.json_response({"ok": False, "error": "当前课件暂无可导出的板书页面"}, status=400)

        manifest_obj = {
            "title": deck_title,
            "sourcePdfPath": str(deck_path) if (is_pdf and deck_path is not None) else None,
            "pages": pages_manifest,
        }

        manifest_fd, manifest_name = tempfile.mkstemp(prefix="slidepad_export_manifest_", suffix=".json")
        os.close(manifest_fd)
        manifest_path = Path(manifest_name)
        out_fd, out_name = tempfile.mkstemp(prefix="slidepad_export_out_", suffix=".pdf")
        os.close(out_fd)
        out_path = Path(out_name)

        def _write_manifest_file(path: Path, obj: dict[str, Any]) -> None:
            text = json.dumps(obj, ensure_ascii=False, allow_nan=False)
            path.write_text(text, encoding="utf-8")

        export_timeout = min(180.0, 30.0 + 0.3 * len(pages_manifest))
        try:
            await asyncio.to_thread(_write_manifest_file, manifest_path, manifest_obj)
            async with _get_pdf_export_sem():
                proc = await asyncio.create_subprocess_exec(
                    str(export_bin),
                    str(manifest_path),
                    str(out_path),
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.PIPE,
                )
                _, stderr = await _communicate_with_timeout(proc, timeout=export_timeout)
                if proc.returncode != 0:
                    err_msg = stderr.decode("utf-8", errors="replace").strip() or f"exit {proc.returncode}"
                    return web.json_response(
                        {"ok": False, "error": f"PDF 导出失败: {err_msg}"},
                        status=500,
                    )
            pdf_bytes = await asyncio.to_thread(out_path.read_bytes)
            if not pdf_bytes.startswith(b"%PDF-"):
                return web.json_response({"ok": False, "error": "PDF 导出产物无效"}, status=500)
        except (TimeoutError, asyncio.TimeoutError):
            return web.json_response({"ok": False, "error": "PDF 导出超时，请稍后重试"}, status=504)
        except Exception as exc:
            return web.json_response({"ok": False, "error": f"PDF 导出失败: {exc}"}, status=500)
        finally:
            with contextlib.suppress(OSError):
                manifest_path.unlink(missing_ok=True)
            with contextlib.suppress(OSError):
                out_path.unlink(missing_ok=True)

        dl_name = f"{deck_stem}-notes.pdf"
        return web.Response(
            body=pdf_bytes,
            content_type="application/pdf",
            headers={
                "Content-Disposition": _build_pdf_content_disposition(dl_name),
                "X-SlidePad-Page-Count": str(len(pages_manifest)),
                "Cache-Control": "no-store",
            },
        )

    async def _flush_store(_app: web.Application) -> None:
        hub.store.flush_all_sync()

    app.on_cleanup.append(_flush_store)

    app.router.add_get("/", handle_root)
    app.router.add_get("/__slidepad__/", handle_launcher)
    app.router.add_get("/__slidepad__/api/info", handle_api_info)
    app.router.add_get("/__slidepad__/api/cards", handle_api_cards)
    app.router.add_post("/__slidepad__/api/inject", handle_api_inject)
    app.router.add_post("/__slidepad__/api/export_pdf", handle_api_export_pdf)
    app.router.add_get("/__slidepad__/api/pdf_meta", handle_api_pdf_meta)
    app.router.add_get("/__slidepad__/api/pdf_page", handle_api_pdf_page)
    app.router.add_get("/__slidepad__/api/categories", handle_api_categories_list)
    app.router.add_post("/__slidepad__/api/categories/add", handle_api_categories_add)
    app.router.add_post("/__slidepad__/api/categories/rename", handle_api_categories_rename)
    app.router.add_post("/__slidepad__/api/categories/remove", handle_api_categories_remove)
    app.router.add_post("/__slidepad__/api/categories/reorder", handle_api_categories_reorder)
    app.router.add_post("/__slidepad__/api/open", handle_api_open_deck)
    app.router.add_post("/__slidepad__/api/clear_deck", handle_api_clear_deck)
    app.router.add_post("/__slidepad__/api/library/add", handle_api_library_add)
    app.router.add_post("/__slidepad__/api/library/remove", handle_api_library_remove)
    app.router.add_post("/__slidepad__/api/library/restore", handle_api_library_restore)
    app.router.add_post("/__slidepad__/api/library/set_category", handle_api_library_set_category)
    app.router.add_post("/__slidepad__/api/library/clear", handle_api_library_clear)
    app.router.add_post("/__slidepad__/api/nav", handle_api_nav)
    app.router.add_post("/__slidepad__/api/board", handle_api_board)
    app.router.add_post("/__slidepad__/api/curtain", handle_api_curtain)
    app.router.add_post("/__slidepad__/api/viewport", handle_api_viewport)
    app.router.add_post("/__slidepad__/api/blank", handle_api_blank)
    app.router.add_post("/__slidepad__/api/timer", handle_api_timer)
    app.router.add_post("/__slidepad__/api/dir", handle_api_dir)
    app.router.add_get("/__slidepad__/ws", handle_ws)
    app.router.add_get("/__slidepad__/pdf-stage", handle_pdf_stage)
    app.router.add_get("/__slidepad__/{role:stage|pad}", handle_role_entry)
    app.router.add_get("/__slidepad__/vendor/{path:.*}", handle_vendor_asset)
    app.router.add_get("/__slidepad__/{name}", handle_asset)
    app.router.add_get("/slides/{path:.*}", handle_slides)
    return app


def _port_is_available(port: int) -> bool:
    # On macOS (BSD sockets), SO_REUSEADDR allows binding 0.0.0.0:port even when
    # another process is actively listening on 127.0.0.1:port (routing localhost
    # requests to the foreign server). Verify both 127.0.0.1 and 0.0.0.0 can be
    # bound and nothing is actively listening on IPv4/IPv6 loopback.
    for addr in ("127.0.0.1", "0.0.0.0"):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                s.bind((addr, port))
            except OSError:
                return False
    for family, target in (
        (socket.AF_INET, ("127.0.0.1", port)),
        (socket.AF_INET6, ("::1", port)),
    ):
        if family == socket.AF_INET6 and not socket.has_ipv6:
            continue
        try:
            with socket.socket(family, socket.SOCK_STREAM) as probe:
                probe.settimeout(0.05)
                if probe.connect_ex(target) == 0:
                    return False
        except OSError:
            pass
    return True


def pick_available_port(preferred: int) -> int:
    for port in range(preferred, preferred + 40):
        if _port_is_available(port):
            return port
    return preferred


async def start_hub_sites(
    app: web.Application,
    hub: SlidePadHub,
    host: str,
    port: int,
) -> tuple[web.AppRunner, web.TCPSite, web.SockSite]:
    """Start both the main HTTP/WS listener and the non-privileged loopback P2P relay listener."""
    runner = web.AppRunner(app)
    await runner.setup()

    relay_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    relay_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        relay_sock.bind(("127.0.0.1", 0))
        relay_sock.listen(128)
        hub.p2p_relay_port = int(relay_sock.getsockname()[1])

        main_site = web.TCPSite(runner, host, port)
        await main_site.start()

        relay_site = web.SockSite(runner, relay_sock)
        await relay_site.start()
        return runner, main_site, relay_site
    except Exception:
        with contextlib.suppress(OSError):
            relay_sock.close()
        await runner.cleanup()
        raise


def main() -> None:
    parser = argparse.ArgumentParser(description="SlidePad — Mac + iPad HTML Slides Sync Server")
    parser.add_argument(
        "--dir",
        type=Path,
        default=DEFAULT_SLIDES_DIR,
        help=f"Directory containing HTML slides (default: {DEFAULT_SLIDES_DIR})",
    )
    parser.add_argument("--port", type=int, default=8765, help="Server port (default: 8765)")
    parser.add_argument("--host", default="0.0.0.0", help="Bind host (default: 0.0.0.0)")
    parser.add_argument(
        "--data-dir",
        type=Path,
        default=None,
        help="Directory for board ink persistence (only used when --persist is enabled)",
    )
    parser.add_argument(
        "--persist",
        action="store_true",
        default=False,
        help="Persist board ink JSON files to disk across restarts (default: session-only in RAM)",
    )
    parser.add_argument(
        "--library-file",
        type=Path,
        default=None,
        help=f"Path to library.json manifest (default: $SLIDEPAD_LIBRARY_FILE or {DEFAULT_LIBRARY_FILE})",
    )
    parser.add_argument("--no-open", action="store_true", help="Do not auto-open browser")
    args = parser.parse_args()

    slides_dir = args.dir.expanduser().resolve()
    default_slides_dir = DEFAULT_SLIDES_DIR.expanduser().resolve()
    if slides_dir == default_slides_dir:
        slides_dir.mkdir(parents=True, exist_ok=True)
    if not slides_dir.is_dir():
        print(f"[SlidePad] 错误: 找不到课件目录: {slides_dir}", file=sys.stderr, flush=True)
        sys.exit(1)

    port = pick_available_port(args.port)
    data_dir = args.data_dir.expanduser().resolve() if args.data_dir else DATA_DIR
    library_file = args.library_file.expanduser().resolve() if args.library_file else default_library_file()
    hub = SlidePadHub(
        slides_dir=slides_dir,
        port=port,
        data_dir=data_dir,
        persist=args.persist,
        library_file=library_file,
    )
    app = create_app(hub)

    lan_ips = detect_lan_ips()
    primary_ip = lan_ips[0]["ip"]
    launcher_url = f"http://localhost:{port}/__slidepad__/"
    pad_url = f"http://{primary_ip}:{port}/__slidepad__/pad"
    stage_url = f"http://localhost:{port}/__slidepad__/stage"

    print("=" * 62, flush=True)
    print("  SlidePad 已启动 · HTML 课件同步 & iPad Apple Pencil 板书", flush=True)
    print("=" * 62, flush=True)
    print(f"  课件目录 : {slides_dir}", flush=True)
    print(f"  Mac 控制台: {launcher_url}", flush=True)
    print(f"  Mac 投屏端: {stage_url}", flush=True)
    print(f"  iPad 地址 : {pad_url}", flush=True)
    if len(lan_ips) > 1:
        print("  备选地址  :", flush=True)
        for item in lan_ips[1:]:
            print(f"    - [{item['label']}] http://{item['ip']}:{port}/__slidepad__/pad", flush=True)
    print("=" * 62, flush=True)
    if args.persist:
        print(f"  按 Ctrl+C 停止服务（已启用持久化，板书保存至 {data_dir}）", flush=True)
    else:
        print("  按 Ctrl+C 停止服务（板书仅本次上课内存保留，重启自动清零）", flush=True)

    # Advertise Bonjour (_slidepad._tcp) via macOS dns-sd so iPad Swift app auto-discovers this Mac
    bonjour_proc: list[subprocess.Popen[Any]] = []

    async def _start_bonjour(_app: web.Application) -> None:
        try:
            host_label = socket.gethostname().split(".")[0]
            svc_name = f"SlidePad ({host_label})"
            proc = subprocess.Popen(
                ["dns-sd", "-R", svc_name, "_slidepad._tcp", "local", str(port)],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            bonjour_proc.append(proc)
        except Exception:
            pass

    async def _stop_bonjour(_app: web.Application) -> None:
        for proc in bonjour_proc:
            try:
                proc.terminate()
                proc.wait(timeout=1.0)
            except Exception:
                pass

    app.on_startup.append(_start_bonjour)
    app.on_cleanup.append(_stop_bonjour)

    if not args.no_open:
        async def _open_browser(_app: web.Application) -> None:
            await asyncio.sleep(0.35)
            webbrowser.open(launcher_url)

        app.on_startup.append(_open_browser)

    async def _serve_forever() -> None:
        runner, _, _ = await start_hub_sites(app, hub, args.host, port)
        print(f"P2P_RELAY_PORT={hub.p2p_relay_port}", flush=True)
        stop_event = asyncio.Event()
        loop = asyncio.get_running_loop()
        for sig in (signal.SIGINT, signal.SIGTERM):
            with contextlib.suppress(NotImplementedError, ValueError):
                loop.add_signal_handler(sig, stop_event.set)
        try:
            await stop_event.wait()
        finally:
            await runner.cleanup()

    try:
        asyncio.run(_serve_forever())
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
