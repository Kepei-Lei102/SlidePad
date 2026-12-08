#!/usr/bin/env python3
"""
SlidePad CLI — Standalone command-line & AI-agent interface for SlidePad.

Pure Python 3 standard library (zero pip dependencies).
Controls a running SlidePad server over HTTP REST, with seamless offline
fallback to `library.json` for `add`, `remove`, `restore`, `list`, `category`,
`assign`, `clear-library`, and `dir`.
"""

from __future__ import annotations

import argparse
import contextlib
try:
    import fcntl
except ImportError:
    fcntl = None  # type: ignore[assignment]
import hashlib
import json
import os
import re
import shutil
import socket
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime
from pathlib import Path
from typing import Any, Callable, Iterable, Iterator

DEFAULT_HOST = os.environ.get("SLIDEPAD_HOST", "127.0.0.1")
DEFAULT_PORT_FALLBACK = 8765


def _parse_env_port(default: int = DEFAULT_PORT_FALLBACK) -> int:
    raw = os.environ.get("SLIDEPAD_PORT", "").strip()
    if not raw:
        return default
    try:
        port = int(raw)
        if 1 <= port <= 65535:
            return port
    except ValueError:
        pass
    return default


DEFAULT_PORT = _parse_env_port(DEFAULT_PORT_FALLBACK)
AUTO_PORT_START = 8765
AUTO_PORT_END = 8784
AUTO_PORT_PROBE_TIMEOUT = 0.4
EXPORT_PDF_TIMEOUT = 120.0
MANAGED_DEFAULT_SLIDES_DIR = Path.home() / "Library" / "Application Support" / "SlidePad" / "Slides"
DEFAULT_SLIDES_DIR = Path(
    os.environ.get("SLIDEPAD_DIR", str(MANAGED_DEFAULT_SLIDES_DIR))
)
DEFAULT_LIBRARY_FILE = Path(
    os.environ.get(
        "SLIDEPAD_LIBRARY_FILE",
        str(Path.home() / "Library" / "Application Support" / "SlidePad" / "library.json"),
    )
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


class ServerUnreachableError(RuntimeError):
    """Raised when the SlidePad HTTP server is not reachable."""


class RequestTimeoutError(RuntimeError):
    """Raised when an HTTP request to the SlidePad server times out."""


class APIError(RuntimeError):
    """Raised when the SlidePad server returns a non-2xx HTTP status."""

    def __init__(self, status: int, message: str, payload: Any = None) -> None:
        super().__init__(message)
        self.status = status
        self.payload = payload


# ==================== Pure-Stdlib HTTP & Auto-Port Discovery ====================

_DISCOVERED_PORT_LOCK = threading.Lock()
_DISCOVERED_PORT_CACHE: dict[str, int] = {}


def is_local_host(host: str) -> bool:
    return host.strip().lower() in ("127.0.0.1", "localhost", "::1")


def format_base_url(host: str, port: int) -> str:
    h = host.strip()
    if ":" in h and not h.startswith("["):
        return f"http://[{h}]:{port}"
    return f"http://{h}:{port}"


def get_explicit_env_port() -> int | None:
    raw = os.environ.get("SLIDEPAD_PORT", "").strip()
    if not raw:
        return None
    try:
        port = int(raw)
        if 1 <= port <= 65535:
            return port
        return None
    except ValueError:
        return None


def clear_discovered_port_cache(host: str | None = None) -> None:
    with _DISCOVERED_PORT_LOCK:
        if host is None:
            _DISCOVERED_PORT_CACHE.clear()
        else:
            _DISCOVERED_PORT_CACHE.pop(host.strip().lower(), None)


def discover_slidepad_port(
    host: str = "127.0.0.1",
    *,
    port_range: Iterable[int] | None = None,
    timeout: float = AUTO_PORT_PROBE_TIMEOUT,
) -> int | None:
    """Probe localhost ports (default 8765..8784) for a live SlidePad server."""
    ports = list(port_range) if port_range is not None else list(range(AUTO_PORT_START, AUTO_PORT_END + 1))
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    for port in ports:
        url = f"{format_base_url(host, port)}/__slidepad__/api/info"
        req = urllib.request.Request(url, headers={"Accept": "application/json"}, method="GET")
        try:
            with opener.open(req, timeout=timeout) as resp:
                if getattr(resp, "status", 200) != 200:
                    continue
                raw = resp.read().decode("utf-8", errors="replace")
                data = json.loads(raw)
                if isinstance(data, dict) and "slidesDir" in data:
                    return int(port)
        except (urllib.error.URLError, urllib.error.HTTPError, OSError, TimeoutError, ValueError, json.JSONDecodeError):
            continue
    return None


def resolve_port(
    host: str = DEFAULT_HOST,
    explicit_port: int | None = None,
    *,
    force_reprobe: bool = False,
    port_range: Iterable[int] | None = None,
    timeout: float = AUTO_PORT_PROBE_TIMEOUT,
) -> int:
    """Resolve SlidePad port: explicit --port > SLIDEPAD_PORT > localhost auto-probe > 8765."""
    if explicit_port is not None:
        return int(explicit_port)
    env_port = get_explicit_env_port()
    if env_port is not None:
        return env_port
    if not is_local_host(host):
        return DEFAULT_PORT_FALLBACK

    key = host.strip().lower()
    if not force_reprobe:
        with _DISCOVERED_PORT_LOCK:
            cached = _DISCOVERED_PORT_CACHE.get(key)
        if cached is not None:
            return cached

    found = discover_slidepad_port(host, port_range=port_range, timeout=timeout)
    resolved = found if found is not None else DEFAULT_PORT_FALLBACK
    with _DISCOVERED_PORT_LOCK:
        _DISCOVERED_PORT_CACHE[key] = resolved
    return resolved


def api_request_raw(
    base_url: str,
    method: str,
    path: str,
    payload: dict[str, Any] | None = None,
    timeout: float = EXPORT_PDF_TIMEOUT,
    accept: str = "*/*",
) -> tuple[bytes, dict[str, str]]:
    url = base_url.rstrip("/") + path
    body: bytes | None = None
    headers = {"Accept": accept}
    if payload is not None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        headers["Content-Type"] = "application/json; charset=utf-8"

    req = urllib.request.Request(url, data=body, headers=headers, method=method.upper())
    # Bypass system HTTP/PAC proxies so local Clash/Surge profiles never hijack localhost
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(req, timeout=timeout) as resp:
            raw = resp.read()
            resp_headers = {k.lower(): v for k, v in resp.headers.items()}
            return raw, resp_headers
    except urllib.error.HTTPError as exc:
        raw_err = ""
        try:
            raw_err = exc.read().decode("utf-8", errors="replace")
        except Exception:
            pass
        parsed: Any = None
        msg = raw_err.strip() or f"HTTP {exc.code} {exc.reason}"
        if raw_err.strip():
            try:
                parsed = json.loads(raw_err)
                if isinstance(parsed, dict) and parsed.get("error"):
                    msg = str(parsed["error"])
            except Exception:
                pass
        raise APIError(exc.code, msg, parsed) from None
    except (TimeoutError, socket.timeout) as exc:
        raise RequestTimeoutError(f"Request timed out after {timeout:g}s: {exc}") from None
    except urllib.error.URLError as exc:
        if isinstance(exc.reason, (TimeoutError, socket.timeout)):
            raise RequestTimeoutError(f"Request timed out after {timeout:g}s: {exc.reason}") from None
        raise ServerUnreachableError(str(exc)) from None
    except OSError as exc:
        if isinstance(exc, (TimeoutError, socket.timeout)):
            raise RequestTimeoutError(f"Request timed out after {timeout:g}s: {exc}") from None
        raise ServerUnreachableError(str(exc)) from None


def api_request(
    base_url: str,
    method: str,
    path: str,
    payload: dict[str, Any] | None = None,
    timeout: float = 5.0,
) -> dict[str, Any]:
    raw_bytes, _ = api_request_raw(
        base_url,
        method,
        path,
        payload=payload,
        timeout=timeout,
        accept="application/json",
    )
    raw = raw_bytes.decode("utf-8", errors="replace")
    if not raw.strip():
        return {"ok": True}
    return json.loads(raw)


# ==================== Offline Library Helpers (mirrors server.py) ====================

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


_LIB_THREAD_LOCK = threading.RLock()
_LIB_LOCK_DEPTHS: dict[str, int] = {}


@contextlib.contextmanager
def library_lock(lib_path: Path) -> Iterator[None]:
    resolved = _safe_resolve(lib_path)
    key = str(resolved)
    with _LIB_THREAD_LOCK:
        depth = _LIB_LOCK_DEPTHS.get(key, 0) + 1
        _LIB_LOCK_DEPTHS[key] = depth
        lf = None
        try:
            if depth == 1 and fcntl is not None:
                resolved.parent.mkdir(parents=True, exist_ok=True)
                lock_path = resolved.with_name(f"{resolved.name}.lock")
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
            next_depth = _LIB_LOCK_DEPTHS.get(key, 1) - 1
            if next_depth <= 0:
                _LIB_LOCK_DEPTHS.pop(key, None)
            else:
                _LIB_LOCK_DEPTHS[key] = next_depth


def _empty_library() -> dict[str, Any]:
    return {
        "version": 2,
        "categories": [],
        "added": [],
        "hidden": [],
        "categoryOverrides": {},
    }


def _safe_resolve(path: Path) -> Path:
    expanded = path.expanduser()
    try:
        return expanded.resolve()
    except OSError:
        return Path(os.path.abspath(str(expanded)))


def load_library(lib_path: Path) -> dict[str, Any]:
    try:
        if not lib_path.is_file():
            return _empty_library()
        raw = json.loads(lib_path.read_text(encoding="utf-8"))
    except Exception:
        return _empty_library()
    if not isinstance(raw, dict):
        return _empty_library()

    categories_raw = raw.get("categories", [])
    categories: list[dict[str, str]] = []
    seen_ids: set[str] = set()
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
            if not cid or not cname or cid.lower() in seen_ids:
                continue
            seen_ids.add(cid.lower())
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


def save_library(lib_path: Path, data: dict[str, Any]) -> None:
    resolved = _safe_resolve(lib_path)
    with library_lock(resolved):
        resolved.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "version": 2,
            "categories": data.get("categories", []),
            "added": data.get("added", []),
            "hidden": data.get("hidden", []),
            "categoryOverrides": data.get("categoryOverrides", {}),
        }
        content = json.dumps(payload, ensure_ascii=False, indent=2) + "\n"
        tmp = resolved.with_name(f"{resolved.name}.{os.getpid()}.{time.time_ns()}.tmp")
        try:
            with open(tmp, "w", encoding="utf-8") as f:
                f.write(content)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, resolved)
        except Exception:
            try:
                tmp.unlink(missing_ok=True)
            except OSError:
                pass
            raise


def ensure_category_in_data(data: dict[str, Any], raw_category: str) -> str:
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


def parse_decks_offline(slides_dir: Path) -> list[dict[str, str]]:
    decks: list[dict[str, str]] = []
    try:
        if not slides_dir.exists():
            return decks
        entries = sorted(slides_dir.iterdir(), key=lambda p: p.name.lower())
    except OSError:
        return decks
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

    root = _safe_resolve(slides_dir)
    for entry in entries:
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


def parse_pdfs_offline(slides_dir: Path) -> list[dict[str, str]]:
    pdfs: list[dict[str, str]] = []
    try:
        if not slides_dir.exists():
            return pdfs
        root = _safe_resolve(slides_dir)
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
    except OSError:
        return pdfs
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


def infer_metadata(
    path: Path,
    *,
    code: str = "",
    category: str = "",
    lane: str = "",
    topic: str = "",
    answer_path: Path | None = None,
) -> dict[str, str]:
    name = path.name
    suffix = path.suffix.lower()
    explicit_cat = str(category or lane or "").strip()
    if suffix == ".pdf":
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
            sibling = path.parent / f"{path.stem}_ANSWERS.pdf"
            if sibling.is_file():
                resolved_ans = sibling.resolve()
        return {
            "kind": "pdf",
            "pdfKind": pdf_kind,
            "code": code.strip() or inferred_code,
            "category": explicit_cat,
            "lane": explicit_cat,
            "topic": topic.strip() or inferred_topic,
            "both": "0",
            "answerPath": str(resolved_ans) if resolved_ans else "",
        }
    inferred_code = ""
    inferred_topic = path.stem.replace("_", " ")
    m = re.match(r"^slides_([UA]\d+[a-z]?)_(.+?)(?:_(Both|AL|IG|A2))?\.html?$", name, re.I)
    if m:
        inferred_code = m.group(1)
        inferred_topic = m.group(2).replace("_", " ")
    has_both = name.lower().endswith("_both.html") or name.lower().endswith("_both.htm")
    return {
        "kind": "deck",
        "pdfKind": "",
        "code": code.strip() or inferred_code,
        "category": explicit_cat,
        "lane": explicit_cat,
        "topic": topic.strip() or inferred_topic,
        "both": "1" if has_both else "0",
        "answerPath": "",
    }


def make_ext_id(resolved_path: Path, existing: list[dict[str, Any]]) -> str:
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


def trash_or_unlink(path: Path) -> bool:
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


def offline_merged_items(
    slides_dir: Path, lib_path: Path
) -> tuple[list[dict[str, Any]], list[dict[str, Any]], list[str], list[dict[str, str]]]:
    data = load_library(lib_path)
    categories: list[dict[str, str]] = data["categories"]
    cat_ids_lower = {c["id"].lower() for c in categories}
    hidden = data["hidden"]
    hidden_set = set(hidden)
    overrides: dict[str, str] = data["categoryOverrides"]

    def resolve_added_cat(entry: dict[str, Any], fkey: str) -> str:
        if fkey in overrides:
            return overrides[fkey]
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
    added_paths: set[str] = set()

    for entry in data["added"]:
        p = Path(entry["path"])
        if not p.is_file():
            continue
        fkey = str(entry.get("file") or f"@ext/{entry['id']}/{p.name}")
        if fkey in hidden_set or entry["id"] in hidden_set:
            continue
        try:
            added_paths.add(str(p.resolve()))
        except Exception:
            pass
        eff_cat = resolve_added_cat(entry, fkey)
        kind = entry.get("kind") or ("pdf" if p.suffix.lower() == ".pdf" else "deck")
        if kind == "pdf":
            ans_path = str(entry.get("answerPath") or "")
            ans_file = str(entry.get("answerFile") or "") if (ans_path and Path(ans_path).is_file()) else ""
            added_pdfs.append(
                {
                    "id": str(entry["id"]),
                    "file": fkey,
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
                    "file": fkey,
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
    for d in parse_decks_offline(slides_dir):
        if d["file"] in hidden_set or str((slides_dir / d["file"]).resolve()) in added_paths:
            continue
        eff_cat = overrides[d["file"]] if d["file"] in overrides else str(d.get("category") or d.get("lane") or "")
        d["category"] = eff_cat
        d["lane"] = eff_cat
        decks.append(d)
    decks.extend(added_decks)

    pdfs: list[dict[str, Any]] = []
    for item in parse_pdfs_offline(slides_dir):
        if item["file"] in hidden_set or str((slides_dir / item["file"]).resolve()) in added_paths:
            continue
        eff_cat = overrides[item["file"]] if item["file"] in overrides else str(item.get("category") or item.get("lane") or "")
        item["category"] = eff_cat
        item["lane"] = eff_cat
        pdfs.append(item)
    pdfs.extend(added_pdfs)
    return decks, pdfs, hidden, categories


def offline_add(
    lib_path: Path,
    slides_dir: Path,
    src_path: Path,
    *,
    code: str = "",
    category: str = "",
    lane: str = "",
    topic: str = "",
    answer_path: Path | None = None,
    copy_to_dir: bool = False,
) -> tuple[dict[str, Any], list[dict[str, str]]]:
    src = src_path.expanduser().resolve()
    ans = answer_path.expanduser().resolve() if answer_path else None
    suffix = src.suffix.lower()
    raw_cat = str(category or lane or "").strip()

    with library_lock(lib_path):
        data = load_library(lib_path)

        if copy_to_dir:
            slides_dir.mkdir(parents=True, exist_ok=True)
            dest = pick_unique_dest(slides_dir, src.name, src)
            if src != dest:
                shutil.copy2(src, dest)
            ans_file = ""
            if ans is not None and suffix == ".pdf":
                ans_dest = pick_unique_dest(slides_dir, f"{dest.stem}_ANSWERS.pdf", ans)
                if ans != ans_dest:
                    shutil.copy2(ans, ans_dest)
                ans_file = ans_dest.name
            data["hidden"] = [h for h in data["hidden"] if h != dest.name]
            resolved_cat = ensure_category_in_data(data, raw_cat)
            if resolved_cat:
                data["categoryOverrides"][dest.name] = resolved_cat
            save_library(lib_path, data)
            meta = infer_metadata(dest, code=code, category=resolved_cat, topic=topic, answer_path=ans)
            return (
                {
                    "kind": meta["kind"],
                    "file": dest.name,
                    "displayName": dest.name,
                    "path": str(dest),
                    "code": meta["code"],
                    "category": meta["category"],
                    "lane": meta["lane"],
                    "topic": meta["topic"],
                    "both": meta["both"],
                    "answerFile": ans_file,
                    "source": "dir",
                },
                data["categories"],
            )

        in_slides_dir = False
        try:
            in_slides_dir = slides_dir.exists() and src.parent == _safe_resolve(slides_dir)
        except OSError:
            in_slides_dir = False
        if in_slides_dir and not (code or topic or ans):
            data["hidden"] = [h for h in data["hidden"] if h != src.name]
            if raw_cat:
                eff_cat = ensure_category_in_data(data, raw_cat)
                data["categoryOverrides"][src.name] = eff_cat
            elif src.name in data["categoryOverrides"]:
                eff_cat = data["categoryOverrides"][src.name]
            else:
                eff_cat = ""
                for di in parse_decks_offline(slides_dir) + parse_pdfs_offline(slides_dir):
                    if di["file"] == src.name:
                        eff_cat = str(di.get("category") or di.get("lane") or "")
                        break
            save_library(lib_path, data)
            meta = infer_metadata(src, category=eff_cat)
            return (
                {
                    "kind": meta["kind"],
                    "file": src.name,
                    "displayName": src.name,
                    "path": str(src),
                    "code": meta["code"],
                    "category": eff_cat,
                    "lane": eff_cat,
                    "topic": meta["topic"],
                    "both": meta["both"],
                    "answerFile": f"{src.stem}_ANSWERS.pdf" if (suffix == ".pdf" and (slides_dir / f"{src.stem}_ANSWERS.pdf").is_file()) else "",
                    "source": "dir",
                },
                data["categories"],
            )

        ext_id = make_ext_id(src, data["added"])
        resolved_cat = ensure_category_in_data(data, raw_cat)
        meta = infer_metadata(src, code=code, category=resolved_cat, topic=topic, answer_path=ans)
        ans_path_str = meta["answerPath"]
        ans_file = f"@ext/{ext_id}/{Path(ans_path_str).name}" if ans_path_str else ""
        entry: dict[str, Any] = {
            "id": ext_id,
            "kind": meta["kind"],
            "path": str(src),
            "file": f"@ext/{ext_id}/{src.name}",
            "displayName": src.name,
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
        for i, old in enumerate(data["added"]):
            if old.get("id") == ext_id or old.get("path") == str(src):
                data["added"][i] = entry
                replaced = True
                break
        if not replaced:
            data["added"].append(entry)
        data["hidden"] = [h for h in data["hidden"] if h not in (src.name, entry["file"], ext_id)]
        data["categoryOverrides"].pop(entry["file"], None)
        data["categoryOverrides"].pop(ext_id, None)
        save_library(lib_path, data)
        out = dict(entry)
        out["source"] = "added"
        return out, data["categories"]


def offline_remove(
    lib_path: Path,
    slides_dir: Path,
    target: str,
    *,
    delete_file: bool = False,
) -> dict[str, Any] | None:
    raw = target.strip()
    if not raw:
        return None
    raw_lower = raw.lower()
    resolved_target: str | None = None
    if "/" in raw or raw.startswith("~"):
        try:
            resolved_target = str(Path(raw).expanduser().resolve())
        except Exception:
            resolved_target = None

    with library_lock(lib_path):
        data = load_library(lib_path)
        added: list[dict[str, Any]] = data["added"]
        dir_items = parse_decks_offline(slides_dir) + parse_pdfs_offline(slides_dir)
        added_resolved_paths: set[str] = set()
        for e in added:
            try:
                added_resolved_paths.add(str(Path(e["path"]).resolve()))
            except Exception:
                pass

        def _remove_dir_item(item: dict[str, str]) -> dict[str, Any]:
            fname = item["file"]
            if fname not in data["hidden"]:
                data["hidden"].append(fname)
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
                    deleted = trash_or_unlink(raw_path.resolve())
            save_library(lib_path, data)
            return {"action": "hidden_dir", "removed": item, "deletedFile": deleted}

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
                removed = added.pop(idx)
                data["categoryOverrides"].pop(str(removed.get("file") or ""), None)
                data["categoryOverrides"].pop(str(removed.get("id") or ""), None)
                save_library(lib_path, data)
                out: dict[str, Any] = {"action": "removed_added", "removed": removed, "deletedFile": False}
                if delete_file:
                    out["warning"] = "External original files are never deleted; removed from library only"
                return out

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


def offline_restore(
    lib_path: Path,
    slides_dir: Path,
    target: str = "",
    *,
    restore_all: bool = False,
) -> tuple[list[str], list[str]]:
    with library_lock(lib_path):
        data = load_library(lib_path)
        hidden = data["hidden"]
        if restore_all:
            restored = list(hidden)
            if restored:
                data["hidden"] = []
                save_library(lib_path, data)
            return restored, []

        raw = target.strip()
        raw_lower = raw.lower()
        resolved_name: str | None = None
        if "/" in raw or raw.startswith("~"):
            try:
                resolved_name = Path(raw).expanduser().resolve().name
            except Exception:
                resolved_name = None

        matched = [
            h
            for h in hidden
            if h == raw or h.lower() == raw_lower or (resolved_name and h == resolved_name)
        ]
        if not matched:
            dir_items = parse_decks_offline(slides_dir) + parse_pdfs_offline(slides_dir)
            code_files = {
                it["file"]
                for it in dir_items
                if it.get("code") and it["code"].lower() == raw_lower
            }
            matched = [h for h in hidden if h in code_files]
        if not matched:
            matched = [h for h in hidden if raw_lower in h.lower()]

        if matched:
            mset = set(matched)
            data["hidden"] = [h for h in hidden if h not in mset]
            save_library(lib_path, data)
        return matched, data["hidden"]


def offline_category_add(
    lib_path: Path,
    name: str,
    *,
    cat_id: str = "",
    color: str = "",
) -> tuple[dict[str, str], list[dict[str, str]], bool]:
    clean_name = name.strip()
    clean_id = cat_id.strip()
    with library_lock(lib_path):
        data = load_library(lib_path)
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
        save_library(lib_path, data)
        return cat, categories, True


def offline_category_rename(
    lib_path: Path,
    target: str,
    *,
    name: str = "",
    color: str = "",
) -> tuple[dict[str, str] | None, list[dict[str, str]], str | None]:
    with library_lock(lib_path):
        data = load_library(lib_path)
        categories: list[dict[str, str]] = data["categories"]
        matched = find_category(categories, target)
        if matched is None:
            return None, categories, f"Category not found: {target}"
        new_name = name.strip()
        new_color = color.strip()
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
        save_library(lib_path, data)
        return matched, categories, None


def offline_category_remove(
    lib_path: Path, target: str
) -> tuple[dict[str, str] | None, list[dict[str, str]]]:
    with library_lock(lib_path):
        data = load_library(lib_path)
        categories: list[dict[str, str]] = data["categories"]
        matched = find_category(categories, target)
        if matched is None:
            return None, categories
        rem_id = matched["id"]
        rem_id_lower = rem_id.lower()
        data["categories"] = [c for c in categories if c["id"] != rem_id]
        for entry in data["added"]:
            ecat = str(entry.get("category") or entry.get("lane") or "").strip()
            if ecat.lower() == rem_id_lower:
                entry["category"] = ""
                entry["lane"] = ""
        data["categoryOverrides"] = {
            k: v for k, v in data["categoryOverrides"].items() if str(v or "").strip().lower() != rem_id_lower
        }
        save_library(lib_path, data)
        return matched, data["categories"]


def offline_category_reorder(lib_path: Path, ids: list[str]) -> list[dict[str, str]]:
    with library_lock(lib_path):
        data = load_library(lib_path)
        categories: list[dict[str, str]] = data["categories"]
        reordered: list[dict[str, str]] = []
        seen: set[str] = set()
        for raw_id in ids:
            matched = find_category(categories, raw_id)
            if matched is not None and matched["id"] not in seen:
                reordered.append(matched)
                seen.add(matched["id"])
        for cat in categories:
            if cat["id"] not in seen:
                reordered.append(cat)
                seen.add(cat["id"])
        data["categories"] = reordered
        save_library(lib_path, data)
        return reordered


def offline_set_category(
    lib_path: Path,
    slides_dir: Path,
    target: str,
    raw_category: str,
) -> tuple[dict[str, Any] | None, list[dict[str, str]]]:
    raw = target.strip()
    if not raw:
        return None, load_library(lib_path)["categories"]
    raw_lower = raw.lower()
    resolved_target: str | None = None
    if "/" in raw or raw.startswith("~"):
        try:
            resolved_target = str(Path(raw).expanduser().resolve())
        except Exception:
            resolved_target = None

    with library_lock(lib_path):
        data = load_library(lib_path)
        dir_items = parse_decks_offline(slides_dir) + parse_pdfs_offline(slides_dir)
        added_resolved_paths: set[str] = set()
        for e in data["added"]:
            try:
                added_resolved_paths.add(str(Path(e["path"]).resolve()))
            except Exception:
                pass

        matched_added: dict[str, Any] | None = None
        matched_dir: dict[str, str] | None = None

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

        if matched_dir is None:
            for entry in data["added"]:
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

        if matched_added is None and matched_dir is None:
            for entry in data["added"]:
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

        cat_id = ensure_category_in_data(data, raw_category)
        if matched_added is not None:
            matched_added["category"] = cat_id
            matched_added["lane"] = cat_id
            fkey = str(matched_added.get("file") or "")
            data["categoryOverrides"].pop(fkey, None)
            data["categoryOverrides"].pop(str(matched_added.get("id") or ""), None)
            save_library(lib_path, data)
            return {"file": fkey, "category": cat_id}, data["categories"]

        assert matched_dir is not None
        fkey = matched_dir["file"]
        inferred_lane = str(matched_dir.get("lane") or "")
        if cat_id:
            data["categoryOverrides"][fkey] = cat_id
        elif inferred_lane:
            data["categoryOverrides"][fkey] = ""
        else:
            data["categoryOverrides"].pop(fkey, None)
        save_library(lib_path, data)
        return {"file": fkey, "category": cat_id}, data["categories"]


def offline_clear_library(lib_path: Path, *, clear_categories: bool = False) -> tuple[Path, list[dict[str, str]]]:
    with library_lock(lib_path):
        data = load_library(lib_path)
        data["added"] = []
        data["hidden"] = []
        data["categoryOverrides"] = {}
        if clear_categories:
            data["categories"] = []
        save_library(lib_path, data)
        default_dir = _safe_resolve(MANAGED_DEFAULT_SLIDES_DIR)
        try:
            default_dir.mkdir(parents=True, exist_ok=True)
        except OSError:
            pass
        return default_dir, data["categories"]


# ==================== Output & Matching Helpers ====================

def emit_json(obj: Any) -> None:
    print(json.dumps(obj, ensure_ascii=False, indent=2))


def fail(msg: str, as_json: bool, code: int = 1, extra: dict[str, Any] | None = None) -> int:
    if as_json:
        payload: dict[str, Any] = {"ok": False, "error": msg}
        if extra:
            payload.update(extra)
        emit_json(payload)
    else:
        print(f"Error: {msg}", file=sys.stderr)
    return code


def fuzzy_match_item(
    target: str,
    decks: list[dict[str, Any]],
    pdfs: list[dict[str, Any]],
) -> dict[str, Any] | None:
    q = target.strip()
    if not q:
        return None
    ql = q.lower()
    wants_pdf = ql.endswith(".pdf")
    tokens = [t for t in re.split(r"\s+", ql) if t]

    candidates: list[tuple[tuple[int, int, int, str], dict[str, Any]]] = []
    all_items: list[tuple[bool, dict[str, Any]]] = [(False, d) for d in decks] + [(True, p) for p in pdfs]

    for is_pdf, item in all_items:
        iid = str(item.get("id", ""))
        fname = str(item.get("file", ""))
        dname = str(item.get("displayName") or Path(fname).name)
        fpath = str(item.get("path", ""))
        code = str(item.get("code", ""))
        topic = str(item.get("topic", ""))

        fl = fname.lower()
        dl = dname.lower()
        cl = code.lower()
        tl = topic.lower()
        combined = f"{cl} {tl} {dl} {fl}"

        score: int | None = None
        if q in (iid, fname, dname, fpath) or ql in (fl, dl):
            score = 0
        elif cl and ql == cl:
            score = 1
        elif cl and cl.startswith(ql):
            score = 2
        elif dl.startswith(ql) or fl.startswith(ql):
            score = 3
        elif ql in cl or ql in tl or ql in dl or ql in fl:
            score = 4
        elif tokens and all(tok in combined for tok in tokens):
            score = 5

        if score is not None:
            type_bias = (0 if is_pdf else 1) if wants_pdf else (1 if is_pdf else 0)
            candidates.append(((score, type_bias, len(dname), fl), item))

    if not candidates:
        return None
    candidates.sort(key=lambda pair: pair[0])
    return candidates[0][1]


def print_table(headers: list[str], rows: list[list[str]]) -> None:
    widths = [len(h) for h in headers]
    for row in rows:
        for i, cell in enumerate(row):
            widths[i] = max(widths[i], len(cell))
    fmt = "  ".join(f"{{:<{w}}}" for w in widths)
    print(fmt.format(*headers))
    print("  ".join("-" * w for w in widths))
    for row in rows:
        print(fmt.format(*row))


# ==================== Command Handlers ====================

def cmd_status(args: argparse.Namespace, base_url: str, lib_path: Path) -> int:
    try:
        info = api_request(base_url, "GET", "/__slidepad__/api/info")
    except ServerUnreachableError:
        lib = load_library(lib_path)
        if args.json:
            emit_json(
                {
                    "ok": False,
                    "running": False,
                    "url": base_url,
                    "libraryFile": str(lib_path),
                    "categoriesCount": len(lib["categories"]),
                    "addedCount": len(lib["added"]),
                    "hiddenCount": len(lib["hidden"]),
                }
            )
        else:
            print(f"SlidePad Server : STOPPED ({base_url})")
            print(
                f"Library Manifest: {lib_path} "
                f"(categories={len(lib['categories'])}, added={len(lib['added'])}, hidden={len(lib['hidden'])})"
            )
        return 1
    except APIError as exc:
        return fail(str(exc), args.json)

    if args.json:
        out = dict(info)
        out["ok"] = True
        out["running"] = True
        out["url"] = base_url
        emit_json(out)
        return 0

    clients = info.get("clients") or {}
    cur_deck = info.get("currentDeck") or "(none)"
    cur_query = info.get("currentQuery") or ""
    cur_slide = info.get("currentSlide")
    slide_str = ""
    if isinstance(cur_slide, dict):
        h = cur_slide.get("indexh", 0)
        v = cur_slide.get("indexv", 0)
        f = cur_slide.get("indexf", -1)
        slide_str = f"slide {h}-{v}" + (f" (frag {f})" if isinstance(f, int) and f >= 0 else "")

    print(f"SlidePad Server : RUNNING ({base_url})")
    print(f"Slides Dir      : {info.get('slidesDir', '')}")
    print(f"Library File    : {info.get('libraryFile', str(lib_path))}")
    print(f"LAN Pad URL     : {info.get('padUrl', '')}")
    print(f"Stage URL       : {info.get('stageUrl', '')}")
    print(
        f"Clients         : stage={clients.get('stage', 0)}, "
        f"pad={clients.get('pad', 0)}, launcher={clients.get('launcher', 0)}"
    )
    deck_line = f"{cur_deck}?{cur_query}" if (cur_deck != "(none)" and cur_query) else cur_deck
    if slide_str and cur_deck != "(none)":
        deck_line += f"  [{slide_str}]"
    print(f"Active Deck     : {deck_line}")
    print(
        f"Library         : {len(info.get('decks') or [])} decks, "
        f"{len(info.get('pdfs') or [])} pdfs, "
        f"{len(info.get('categories') or [])} categories, "
        f"{len(info.get('hidden') or [])} hidden"
    )
    return 0


def cmd_list(args: argparse.Namespace, base_url: str, slides_dir: Path, lib_path: Path) -> int:
    mode = "live"
    try:
        info = api_request(base_url, "GET", "/__slidepad__/api/info")
        decks = list(info.get("decks") or [])
        pdfs = list(info.get("pdfs") or [])
        categories = list(info.get("categories") or [])
        active_dir = str(info.get("slidesDir") or slides_dir)
    except ServerUnreachableError:
        mode = "offline"
        decks, pdfs, _, categories = offline_merged_items(slides_dir, lib_path)
        active_dir = str(slides_dir)
    except APIError as exc:
        return fail(str(exc), args.json)

    cat_by_id = {str(c.get("id", "")).lower(): c for c in categories if isinstance(c, dict)}
    raw_cat_filter = (args.category or args.lane or "").strip()
    matched_filter_cat = find_category(categories, raw_cat_filter) if raw_cat_filter else None
    cat_filter_tokens: set[str] = set()
    if raw_cat_filter:
        cat_filter_tokens.add(raw_cat_filter.lower())
        if matched_filter_cat is not None:
            cat_filter_tokens.add(matched_filter_cat["id"].lower())
            cat_filter_tokens.add(matched_filter_cat["name"].lower())

    search_filter = (args.search or "").strip().lower()

    def item_cat(item: dict[str, Any]) -> str:
        c = str(item.get("category") or "").strip()
        return c if c else str(item.get("lane") or "").strip()

    def item_cat_label(item: dict[str, Any]) -> str:
        cid = item_cat(item)
        if not cid:
            return "-"
        cobj = cat_by_id.get(cid.lower())
        return cobj["name"] if cobj else cid

    def matches(item: dict[str, Any]) -> bool:
        if args.added_only and item.get("source") != "added":
            return False
        if cat_filter_tokens:
            ic = item_cat(item).lower()
            if ic not in cat_filter_tokens:
                return False
        if search_filter:
            hay = " ".join(
                str(item.get(k, "")) for k in ("id", "code", "topic", "file", "displayName", "path")
            ).lower()
            if search_filter not in hay:
                return False
        return True

    filtered_decks = [d for d in decks if matches(d)] if args.type in ("all", "decks") else []
    filtered_pdfs = [p for p in pdfs if matches(p)] if args.type in ("all", "pdfs") else []

    if args.json:
        emit_json(
            {
                "ok": True,
                "mode": mode,
                "slidesDir": active_dir,
                "categories": categories,
                "decks": filtered_decks,
                "pdfs": filtered_pdfs,
            }
        )
        return 0

    rows: list[list[str]] = []
    for d in filtered_decks:
        src = "added" if d.get("source") == "added" else "dir"
        rows.append(
            [
                "deck",
                src,
                item_cat_label(d),
                str(d.get("code", "") or "-"),
                str(d.get("topic", ""))[:44],
                str(d.get("file", "")),
            ]
        )
    for p in filtered_pdfs:
        src = "added" if p.get("source") == "added" else "dir"
        ans = " [+ANS]" if p.get("answerFile") else ""
        rows.append(
            [
                "pdf",
                src,
                item_cat_label(p),
                str(p.get("code", "") or "-"),
                (str(p.get("topic", ""))[:37] + ans),
                str(p.get("file", "")),
            ]
        )

    if not rows:
        print(f"No matching items ({mode}, dir={active_dir}).")
        return 0

    print(f"SlidePad Library ({mode}) — {active_dir}")
    print_table(["TYPE", "SRC", "CATEGORY", "CODE", "TOPIC", "FILE"], rows)
    print(f"\nTotal: {len(filtered_decks)} decks, {len(filtered_pdfs)} pdfs")
    return 0


def _expand_add_paths(raw_paths: list[str]) -> tuple[list[Path], str | None]:
    files: list[Path] = []
    seen: set[str] = set()
    for raw in raw_paths:
        p = Path(raw).expanduser().resolve()
        if p.is_dir():
            for child in sorted(p.iterdir(), key=lambda c: c.name.lower()):
                if not child.is_file():
                    continue
                suf = child.suffix.lower()
                if suf not in (".html", ".htm", ".pdf"):
                    continue
                if child.name.lower() == "index.html":
                    continue
                if suf == ".pdf" and "_ANSWERS" in child.name:
                    continue
                key = str(child.resolve())
                if key not in seen:
                    seen.add(key)
                    files.append(child.resolve())
        elif p.is_file():
            if p.suffix.lower() not in (".html", ".htm", ".pdf"):
                return [], f"Unsupported file type '{p.suffix}'; expected .html, .htm, or .pdf"
            key = str(p)
            if key not in seen:
                seen.add(key)
                files.append(p)
        else:
            return [], f"File or directory not found: {p}"
    if not files:
        return [], "No supported .html, .htm, or .pdf files found"
    return files, None


def cmd_add(args: argparse.Namespace, base_url: str, slides_dir: Path, lib_path: Path) -> int:
    raw_paths: list[str] = list(args.paths)
    files, err = _expand_add_paths(raw_paths)
    if err is not None:
        return fail(err, args.json)

    ans_path: Path | None = None
    if args.answer:
        if len(files) > 1:
            return fail("--answer can only be used when adding a single file", args.json)
        ans_path = Path(args.answer).expanduser().resolve()
        if not ans_path.is_file() or ans_path.suffix.lower() != ".pdf":
            return fail(f"Invalid answer PDF: {ans_path}", args.json)

    chosen_cat = (args.category or args.lane or "").strip()
    query = f"aud={args.aud}" if args.aud else ""
    multi_mode = len(files) > 1 or Path(raw_paths[0]).expanduser().resolve().is_dir()

    added_results: list[dict[str, Any]] = []
    final_categories: list[dict[str, str]] = []
    mode = "live"
    opened_any = False
    first_stage_url = ""
    first_pad_url = ""

    for idx, src in enumerate(files):
        should_open_this = bool(args.open) and idx == 0
        payload = {
            "path": str(src),
            "code": (args.code or "") if len(files) == 1 else "",
            "category": chosen_cat,
            "lane": chosen_cat,
            "topic": (args.topic or "") if len(files) == 1 else "",
            "answerPath": str(ans_path) if (ans_path and idx == 0) else "",
            "copyToDir": bool(args.copy),
            "open": should_open_this,
            "query": query,
        }
        try:
            res = api_request(base_url, "POST", "/__slidepad__/api/library/add", payload)
            res["mode"] = "live"
            mode = "live"
            final_categories = res.get("categories") or final_categories
            if res.get("opened"):
                opened_any = True
                first_stage_url = str(res.get("stageUrl") or "")
                first_pad_url = str(res.get("padUrl") or "")
            added_results.append(res)
        except ServerUnreachableError:
            mode = "offline"
            item, cats = offline_add(
                lib_path,
                slides_dir,
                src,
                code=(args.code or "") if len(files) == 1 else "",
                category=chosen_cat,
                topic=(args.topic or "") if len(files) == 1 else "",
                answer_path=ans_path if idx == 0 else None,
                copy_to_dir=bool(args.copy),
            )
            final_categories = cats
            res = {
                "ok": True,
                "mode": "offline",
                "item": item,
                "categories": cats,
                "opened": False,
            }
            added_results.append(res)
            if should_open_this and not args.json:
                print(
                    "Note: Server is stopped; added to library.json offline (skipped --open).",
                    file=sys.stderr,
                )
        except APIError as exc:
            return fail(str(exc), args.json)

    if not multi_mode:
        res = added_results[0]
        if args.json:
            emit_json(res)
            return 0
        item = res.get("item") or {}
        cat_label = item.get("category") or item.get("lane") or "(uncategorized)"
        print(f"Added ({res['mode']}): {item.get('file')}  [{item.get('kind', 'deck')}, category={cat_label}]")
        if item.get("answerFile"):
            print(f"  Answer PDF : {item['answerFile']}")
        if res.get("opened"):
            print(f"  Opened     : {base_url}{res.get('stageUrl', '')}")
        return 0

    items = [r.get("item") for r in added_results if r.get("item")]
    summary_payload: dict[str, Any] = {
        "ok": True,
        "mode": mode,
        "count": len(items),
        "items": items,
        "item": items[0] if items else None,
        "categories": final_categories,
        "opened": opened_any,
    }
    if opened_any:
        summary_payload["stageUrl"] = first_stage_url
        summary_payload["padUrl"] = first_pad_url
    if args.json:
        emit_json(summary_payload)
        return 0
    print(f"Added {len(items)} item(s) ({mode}):")
    for item in items:
        cat_label = item.get("category") or item.get("lane") or "(uncategorized)"
        print(f"  - {item.get('file')}  [{item.get('kind', 'deck')}, category={cat_label}]")
    if opened_any:
        print(f"  Opened     : {base_url}{first_stage_url}")
    return 0


def cmd_clear_library(
    args: argparse.Namespace,
    base_url: str,
    lib_path: Path,
    *,
    clear_categories: bool = False,
) -> int:
    payload = {"clearCategories": bool(clear_categories)}
    try:
        res = api_request(base_url, "POST", "/__slidepad__/api/library/clear", payload)
        res["mode"] = "live"
    except ServerUnreachableError:
        default_dir, cats = offline_clear_library(lib_path, clear_categories=clear_categories)
        res = {
            "ok": True,
            "mode": "offline",
            "slidesDir": str(default_dir),
            "categories": cats,
        }
    except APIError as exc:
        return fail(str(exc), args.json)

    if args.json:
        emit_json(res)
        return 0

    extra = " and categories" if clear_categories else ""
    print(f"Cleared library{extra} ({res['mode']}); reset slides dir to {res.get('slidesDir', '')}")
    print("Original files on disk were NOT touched.")
    return 0


def cmd_remove(args: argparse.Namespace, base_url: str, slides_dir: Path, lib_path: Path) -> int:
    if args.all:
        if args.delete:
            return fail("--delete cannot be combined with --all (clear-library never deletes disk files)", args.json)
        return cmd_clear_library(
            args,
            base_url,
            lib_path,
            clear_categories=bool(args.with_categories),
        )

    if not args.target:
        return fail("Specify a <target> or pass --all", args.json)

    target = args.target
    if os.path.sep in target or target.startswith("~"):
        p = Path(target).expanduser()
        if p.exists():
            target = str(p.resolve())

    payload = {"target": target, "deleteFile": bool(args.delete)}
    try:
        res = api_request(base_url, "POST", "/__slidepad__/api/library/remove", payload)
        res["mode"] = "live"
    except ServerUnreachableError:
        off = offline_remove(lib_path, slides_dir, target, delete_file=bool(args.delete))
        if off is None:
            return fail(f"Target not found: {args.target}", args.json)
        res = {"ok": True, "mode": "offline", **off}
    except APIError as exc:
        return fail(str(exc), args.json)

    if args.json:
        emit_json(res)
        return 0

    action = res.get("action")
    removed = res.get("removed") or {}
    label = removed.get("file") or removed.get("displayName") or args.target
    verb = "Removed external" if action == "removed_added" else "Hidden dir item"
    extra = " (file deleted)" if res.get("deletedFile") else ""
    print(f"{verb} ({res['mode']}): {label}{extra}")
    if res.get("warning"):
        print(f"Warning: {res['warning']}", file=sys.stderr)
    return 0


def cmd_category(args: argparse.Namespace, base_url: str, lib_path: Path) -> int:
    action = args.cat_action
    if action == "list":
        mode = "live"
        try:
            res = api_request(base_url, "GET", "/__slidepad__/api/categories")
            categories = list(res.get("categories") or [])
        except ServerUnreachableError:
            mode = "offline"
            categories = load_library(lib_path)["categories"]
        except APIError as exc:
            return fail(str(exc), args.json)

        if args.json:
            emit_json({"ok": True, "mode": mode, "categories": categories})
            return 0
        if not categories:
            print(f"No categories defined ({mode}).")
            return 0
        rows = [[c.get("id", ""), c.get("name", ""), c.get("color", "")] for c in categories]
        print(f"SlidePad Categories ({mode}):")
        print_table(["ID", "NAME", "COLOR"], rows)
        return 0

    if action == "add":
        name = args.name.strip()
        if not name:
            return fail("Category name cannot be empty", args.json)
        payload: dict[str, Any] = {"name": name}
        if args.id:
            payload["id"] = args.id.strip()
        if args.color:
            payload["color"] = args.color.strip()
        try:
            res = api_request(base_url, "POST", "/__slidepad__/api/categories/add", payload)
            res["mode"] = "live"
        except ServerUnreachableError:
            cat, categories, created = offline_category_add(
                lib_path, name, cat_id=args.id or "", color=args.color or ""
            )
            res = {
                "ok": True,
                "mode": "offline",
                "category": cat,
                "categories": categories,
                "created": created,
            }
        except APIError as exc:
            return fail(str(exc), args.json)

        if args.json:
            emit_json(res)
            return 0
        cat = res.get("category") or {}
        verb = "Added" if res.get("created", True) else "Existing"
        print(f"{verb} category ({res['mode']}): {cat.get('name')}  [id={cat.get('id')}, color={cat.get('color')}]")
        return 0

    if action == "rename":
        new_name = (args.new_name or "").strip()
        new_color = (args.color or "").strip()
        if not new_name and not new_color:
            return fail("Provide <new_name> and/or --color", args.json)
        payload = {"target": args.target, "name": new_name, "color": new_color}
        try:
            res = api_request(base_url, "POST", "/__slidepad__/api/categories/rename", payload)
            res["mode"] = "live"
        except ServerUnreachableError:
            cat, categories, err = offline_category_rename(
                lib_path, args.target, name=new_name, color=new_color
            )
            if err is not None or cat is None:
                return fail(err or f"Category not found: {args.target}", args.json)
            res = {"ok": True, "mode": "offline", "category": cat, "categories": categories}
        except APIError as exc:
            return fail(str(exc), args.json)

        if args.json:
            emit_json(res)
            return 0
        cat = res.get("category") or {}
        print(f"Updated category ({res['mode']}): {cat.get('name')}  [id={cat.get('id')}, color={cat.get('color')}]")
        return 0

    if action == "remove":
        try:
            res = api_request(base_url, "POST", "/__slidepad__/api/categories/remove", {"target": args.target})
            res["mode"] = "live"
        except ServerUnreachableError:
            removed, categories = offline_category_remove(lib_path, args.target)
            if removed is None:
                return fail(f"Category not found: {args.target}", args.json)
            res = {"ok": True, "mode": "offline", "removed": removed, "categories": categories}
        except APIError as exc:
            return fail(str(exc), args.json)

        if args.json:
            emit_json(res)
            return 0
        rem = res.get("removed") or {}
        print(f"Removed category ({res['mode']}): {rem.get('name')} [id={rem.get('id')}] (slides preserved)")
        return 0

    if action == "reorder":
        ids = list(args.ids or [])
        if not ids:
            return fail("Provide one or more category IDs/names to reorder", args.json)
        try:
            res = api_request(base_url, "POST", "/__slidepad__/api/categories/reorder", {"ids": ids})
            res["mode"] = "live"
        except ServerUnreachableError:
            categories = offline_category_reorder(lib_path, ids)
            res = {"ok": True, "mode": "offline", "categories": categories}
        except APIError as exc:
            return fail(str(exc), args.json)

        if args.json:
            emit_json(res)
            return 0
        order_str = " -> ".join(f"{c.get('name')}({c.get('id')})" for c in (res.get("categories") or []))
        print(f"Reordered categories ({res['mode']}): {order_str or '(none)'}")
        return 0

    return fail(f"Unknown category action: {action}", args.json)


def cmd_assign(args: argparse.Namespace, base_url: str, slides_dir: Path, lib_path: Path) -> int:
    if args.clear:
        target_category = ""
    else:
        target_category = (args.category or "").strip()
        if not target_category:
            return fail("Provide a <category> or pass --clear to uncategorize", args.json)

    target = args.target
    if os.path.sep in target or target.startswith("~"):
        p = Path(target).expanduser()
        if p.exists():
            target = str(p.resolve())

    payload = {"target": target, "category": target_category}
    try:
        res = api_request(base_url, "POST", "/__slidepad__/api/library/set_category", payload)
        res["mode"] = "live"
    except ServerUnreachableError:
        off, categories = offline_set_category(lib_path, slides_dir, target, target_category)
        if off is None:
            return fail(f"Target not found: {args.target}", args.json)
        res = {
            "ok": True,
            "mode": "offline",
            "file": off["file"],
            "category": off["category"],
            "categories": categories,
        }
    except APIError as exc:
        return fail(str(exc), args.json)

    if args.json:
        emit_json(res)
        return 0

    cat_val = res.get("category") or ""
    if cat_val:
        print(f"Assigned ({res['mode']}): {res.get('file')} -> category={cat_val}")
    else:
        print(f"Cleared category ({res['mode']}): {res.get('file')} (uncategorized)")
    return 0


def cmd_restore(args: argparse.Namespace, base_url: str, slides_dir: Path, lib_path: Path) -> int:
    if not args.all and not args.target:
        return fail("Specify a <target> or pass --all", args.json)

    payload = {"target": args.target or "", "all": bool(args.all)}
    try:
        res = api_request(base_url, "POST", "/__slidepad__/api/library/restore", payload)
        res["mode"] = "live"
    except ServerUnreachableError:
        restored, remaining = offline_restore(
            lib_path, slides_dir, args.target or "", restore_all=bool(args.all)
        )
        if not args.all and not restored:
            return fail(f"Hidden target not found: {args.target}", args.json)
        res = {"ok": True, "mode": "offline", "restored": restored, "hidden": remaining}
    except APIError as exc:
        return fail(str(exc), args.json)

    if args.json:
        emit_json(res)
        return 0

    restored = res.get("restored") or []
    if restored:
        print(f"Restored ({res['mode']}): {', '.join(restored)}")
    else:
        print(f"No hidden items to restore ({res['mode']}).")
    return 0


def cmd_open(args: argparse.Namespace, base_url: str) -> int:
    try:
        info = api_request(base_url, "GET", "/__slidepad__/api/info")
    except ServerUnreachableError:
        return fail(f"SlidePad server is not running at {base_url}", args.json)
    except APIError as exc:
        return fail(str(exc), args.json)

    matched = fuzzy_match_item(args.target, info.get("decks") or [], info.get("pdfs") or [])
    if matched is None:
        return fail(f"No deck or PDF matching '{args.target}'", args.json)

    query = f"aud={args.aud}" if args.aud else ""
    try:
        res = api_request(
            base_url,
            "POST",
            "/__slidepad__/api/open",
            {"deck": matched["file"], "query": query},
        )
    except (ServerUnreachableError, APIError) as exc:
        return fail(str(exc), args.json)

    out = dict(res)
    out["matched"] = matched
    if args.json:
        emit_json(out)
        return 0

    print(f"Opened   : {matched.get('code') or matched.get('topic')} ({matched['file']})")
    print(f"Stage URL: {base_url}{res.get('stageUrl', '')}")
    print(f"Pad URL  : {base_url}{res.get('padUrl', '')}")
    return 0


def cmd_nav(args: argparse.Namespace, base_url: str) -> int:
    action = args.action.lower()
    payload: dict[str, Any] = {"action": action}
    if action == "goto":
        raw_page = getattr(args, "page", None)
        target_h = args.h if args.h is not None else raw_page
        if target_h is None:
            return fail(
                "'nav goto' requires at least slide/page index <h> or --page (e.g. slidepad nav goto 2 0)",
                args.json,
            )
        idx = int(target_h)
        payload["h"] = idx
        payload["indexh"] = idx
        payload["page"] = int(raw_page) if raw_page is not None else idx
        if args.v is not None:
            payload["v"] = args.v
            payload["indexv"] = args.v
        if args.f is not None:
            payload["f"] = args.f
            payload["indexf"] = args.f

    try:
        res = api_request(base_url, "POST", "/__slidepad__/api/nav", payload)
    except RequestTimeoutError as exc:
        return fail(str(exc), args.json)
    except ServerUnreachableError:
        return fail(f"SlidePad server is not running at {base_url}", args.json)
    except APIError as exc:
        return fail(str(exc), args.json)

    if args.json:
        emit_json(res)
        return 0

    if action == "goto":
        if res.get("page") is not None:
            page_idx = int(res["page"])
            print(f"Navigated to PDF page {page_idx + 1} (index {page_idx})")
        else:
            st = res.get("state") or {}
            print(f"Navigated to slide {st.get('indexh', 0)}-{st.get('indexv', 0)} (frag {st.get('indexf', -1)})")
    else:
        print(f"Sent nav command: {action}")
    return 0


def cmd_clear(args: argparse.Namespace, base_url: str) -> int:
    payload: dict[str, Any] = {}
    if args.deck:
        payload["deck"] = args.deck
    try:
        res = api_request(base_url, "POST", "/__slidepad__/api/clear_deck", payload)
    except ServerUnreachableError:
        return fail(f"SlidePad server is not running at {base_url}", args.json)
    except APIError as exc:
        return fail(str(exc), args.json)

    if args.json:
        emit_json(res)
        return 0

    cleared = res.get("cleared") or []
    print(f"Cleared ink: {', '.join(cleared) if cleared else '(no active deck)'}")
    return 0


def cmd_board(args: argparse.Namespace, base_url: str) -> int:
    act = args.action.lower()
    payload: dict[str, Any] = {}
    if act == "show":
        payload["active"] = True
    elif act == "hide":
        payload["active"] = False
    elif act in ("grid", "white", "dark"):
        payload["active"] = True
        payload["bg"] = act
    elif act == "add-page":
        payload["active"] = True
        payload["addPage"] = True
    else:
        return fail(f"Unknown board action: {act}", args.json)

    if args.page is not None:
        payload["pageIndex"] = args.page

    try:
        res = api_request(base_url, "POST", "/__slidepad__/api/board", payload)
    except ServerUnreachableError:
        return fail(f"SlidePad server is not running at {base_url}", args.json)
    except APIError as exc:
        return fail(str(exc), args.json)

    if args.json:
        emit_json(res)
        return 0

    b = res.get("board") or {}
    pages = b.get("pages") or [[]]
    print(
        f"Board: active={b.get('active')} bg={b.get('bg')} "
        f"page={int(b.get('pageIndex', 0)) + 1}/{len(pages)}"
    )
    return 0


def cmd_curtain(args: argparse.Namespace, base_url: str) -> int:
    val = args.value.strip().lower()
    payload: dict[str, Any] = {}
    if val == "show":
        payload["enabled"] = True
    elif val == "hide":
        payload["enabled"] = False
    else:
        try:
            if val.endswith("%"):
                frac = float(val[:-1]) / 100.0
            else:
                frac = float(val)
        except ValueError:
            return fail(f"Expected show, hide, or a fraction (e.g. 0.55), got '{args.value}'", args.json)
        payload["enabled"] = True
        payload["fraction"] = frac

    try:
        res = api_request(base_url, "POST", "/__slidepad__/api/curtain", payload)
    except ServerUnreachableError:
        return fail(f"SlidePad server is not running at {base_url}", args.json)
    except APIError as exc:
        return fail(str(exc), args.json)

    if args.json:
        emit_json(res)
        return 0

    c = res.get("curtain") or {}
    print(f"Curtain: enabled={c.get('enabled')} fraction={c.get('fraction')}")
    return 0


def cmd_zoom(args: argparse.Namespace, base_url: str) -> int:
    vals = args.values
    if not vals:
        return fail("Expected 'reset' or SCALE [OX OY]", args.json)

    payload: dict[str, Any] = {}
    if vals[0].lower() == "reset":
        payload = {"reset": True, "scale": 1.0, "offsetX": 0.0, "offsetY": 0.0}
    else:
        try:
            payload["scale"] = float(vals[0])
            if len(vals) >= 2:
                payload["offsetX"] = float(vals[1])
            if len(vals) >= 3:
                payload["offsetY"] = float(vals[2])
        except ValueError:
            return fail("Zoom arguments must be 'reset' or numeric SCALE [OX OY]", args.json)

    try:
        res = api_request(base_url, "POST", "/__slidepad__/api/viewport", payload)
    except ServerUnreachableError:
        return fail(f"SlidePad server is not running at {base_url}", args.json)
    except APIError as exc:
        return fail(str(exc), args.json)

    if args.json:
        emit_json(res)
        return 0

    vp = res.get("viewport") or {}
    print(
        f"Viewport: scale={vp.get('scale', 1.0)} "
        f"offsetX={vp.get('offsetX', 0.0)} offsetY={vp.get('offsetY', 0.0)}"
    )
    return 0


def parse_duration_seconds(raw: str) -> float | None:
    """Parse classroom countdown durations: 5m, 90s, 1m30s, 1:30, 1:02:30, or plain seconds."""
    s = str(raw or "").strip().lower()
    if not s:
        return None
    if ":" in s:
        parts = s.split(":")
        if len(parts) not in (2, 3):
            return None
        try:
            nums = [float(p) for p in parts]
        except ValueError:
            return None
        if any(n < 0 for n in nums):
            return None
        if len(nums) == 2:
            total = nums[0] * 60.0 + nums[1]
        else:
            total = nums[0] * 3600.0 + nums[1] * 60.0 + nums[2]
        return total if total > 0 else None

    m = re.fullmatch(r"(?:(\d+(?:\.\d+)?)h)?(?:(\d+(?:\.\d+)?)m)?(?:(\d+(?:\.\d+)?)s)?", s)
    if m and any(g is not None for g in m.groups()):
        h = float(m.group(1) or 0.0)
        mins = float(m.group(2) or 0.0)
        secs = float(m.group(3) or 0.0)
        total = h * 3600.0 + mins * 60.0 + secs
        return total if total > 0 else None

    try:
        total = float(s)
        return total if total > 0 else None
    except ValueError:
        return None


def format_timer_clock(seconds: float) -> str:
    whole = max(0, int(round(seconds)))
    h, rem = divmod(whole, 3600)
    m, s = divmod(rem, 60)
    if h > 0:
        return f"{h}:{m:02d}:{s:02d}"
    return f"{m:02d}:{s:02d}"


def cmd_blank(args: argparse.Namespace, base_url: str) -> int:
    raw = args.mode.strip().lower()
    mode = "none" if raw == "off" else raw
    payload: dict[str, Any] = {"mode": mode}
    if args.deck:
        payload["deck"] = args.deck

    try:
        res = api_request(base_url, "POST", "/__slidepad__/api/blank", payload)
    except ServerUnreachableError:
        return fail(f"SlidePad server is not running at {base_url}", args.json)
    except APIError as exc:
        return fail(str(exc), args.json)

    if args.json:
        emit_json(res)
        return 0

    final_mode = (res.get("blank") or {}).get("mode", res.get("mode", "none"))
    print(f"Blank screen: {final_mode}")
    return 0


def cmd_timer(args: argparse.Namespace, base_url: str) -> int:
    val = args.value.strip()
    val_lower = val.lower()
    payload: dict[str, Any] = {}
    if args.deck:
        payload["deck"] = args.deck

    if val_lower == "pause":
        payload["action"] = "pause"
    elif val_lower == "resume":
        payload["action"] = "resume"
    elif val_lower in ("clear", "stop", "off"):
        payload["action"] = "clear"
    else:
        secs = parse_duration_seconds(val)
        if secs is None:
            return fail(
                f"Invalid timer duration or action '{val}'; expected e.g. 5m, 90s, 1:30, pause, resume, or clear",
                args.json,
            )
        payload["action"] = "start"
        payload["seconds"] = secs
        if args.label:
            payload["label"] = args.label.strip()

    try:
        res = api_request(base_url, "POST", "/__slidepad__/api/timer", payload)
    except ServerUnreachableError:
        return fail(f"SlidePad server is not running at {base_url}", args.json)
    except APIError as exc:
        return fail(str(exc), args.json)

    if args.json:
        emit_json(res)
        return 0

    t = res.get("timer") or {}
    if not t.get("active"):
        print("Timer: cleared")
    else:
        clock = format_timer_clock(float(t.get("remainingSec", 0.0)))
        status_word = "running" if t.get("running") else "paused"
        lbl = f" ({t['label']})" if t.get("label") else ""
        print(f"Timer ({status_word}): {clock}{lbl}")
    return 0


def cmd_dir(args: argparse.Namespace, base_url: str, slides_dir: Path) -> int:
    if not args.new_dir:
        try:
            info = api_request(base_url, "GET", "/__slidepad__/api/info")
            cur = str(info.get("slidesDir") or "")
            mode = "live"
        except ServerUnreachableError:
            cur = str(slides_dir)
            mode = "offline"
        except APIError as exc:
            return fail(str(exc), args.json)

        if args.json:
            emit_json({"ok": True, "mode": mode, "slidesDir": cur})
        else:
            print(cur)
        return 0

    target_dir = Path(args.new_dir).expanduser().resolve()
    if not target_dir.is_dir():
        return fail(f"Directory not found: {target_dir}", args.json)

    try:
        res = api_request(base_url, "POST", "/__slidepad__/api/dir", {"dir": str(target_dir)})
    except ServerUnreachableError:
        return fail(f"SlidePad server is not running at {base_url}", args.json)
    except APIError as exc:
        return fail(str(exc), args.json)

    if args.json:
        emit_json(res)
        return 0

    print(
        f"Switched slides dir: {res.get('slidesDir')} "
        f"({res.get('decksCount', 0)} decks, {res.get('pdfsCount', 0)} pdfs)"
    )
    return 0


def _safe_deck_stem(raw_name: str) -> str:
    s = str(raw_name or "").strip()
    if not s:
        return "slidepad"
    # Take basename if deck is "@ext/ext_abc/My_Deck.html" or a path
    s = s.replace("\\", "/").split("/")[-1]
    stem = Path(s).stem if Path(s).suffix.lower() in (".html", ".htm", ".pdf") else s
    cleaned = re.sub(r'[<>:"/\\|?*\x00-\x1f]+', "-", stem).strip(" .-")
    cleaned = re.sub(r"\s+", "_", cleaned)
    cleaned = re.sub(r"-{2,}", "-", cleaned)
    return cleaned[:80] if cleaned else "slidepad"


def _parse_content_disposition_filename(header_val: str) -> str:
    if not header_val:
        return ""
    m_star = re.search(r"filename\*\s*=\s*(?:UTF-8''|utf-8'')([^;\r\n]+)", header_val)
    if m_star:
        return urllib.parse.unquote(m_star.group(1).strip().strip('"'))
    m = re.search(r'filename\s*=\s*"([^"]+)"|filename\s*=\s*([^;\r\n]+)', header_val)
    if m:
        return (m.group(1) or m.group(2) or "").strip()
    return ""


def default_export_pdf_path(deck_name: str, *, desktop_dir: Path | None = None) -> Path:
    base_dir = desktop_dir if desktop_dir is not None else (Path.home() / "Desktop")
    stem = _safe_deck_stem(deck_name)
    stamp = datetime.now().strftime("%Y%m%d-%H%M")
    return base_dir / f"{stem}-notes-{stamp}.pdf"


def write_bytes_atomic(path: Path, data: bytes, *, overwrite: bool = True) -> None:
    resolved = _safe_resolve(path)
    if not overwrite and (resolved.exists() or resolved.is_symlink()):
        raise FileExistsError(f"Refusing to overwrite existing file: {resolved}")
    resolved.parent.mkdir(parents=True, exist_ok=True)
    tmp = resolved.with_name(f".{resolved.name}.{os.getpid()}.{time.time_ns()}.tmp")
    try:
        with open(tmp, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        if overwrite:
            os.replace(tmp, resolved)
        else:
            try:
                os.link(tmp, resolved)
            except FileExistsError:
                raise FileExistsError(f"Refusing to overwrite existing file: {resolved}") from None
            except OSError:
                if resolved.exists() or resolved.is_symlink():
                    raise FileExistsError(f"Refusing to overwrite existing file: {resolved}") from None
                os.replace(tmp, resolved)
            else:
                try:
                    tmp.unlink(missing_ok=True)
                except OSError:
                    pass
    except Exception:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def format_byte_size(num_bytes: int) -> str:
    val = float(max(0, num_bytes))
    for unit in ("B", "KB", "MB", "GB"):
        if val < 1024.0 or unit == "GB":
            return f"{int(val)} B" if unit == "B" else f"{val:.1f} {unit}"
        val /= 1024.0
    return f"{num_bytes} B"


def export_annotated_pdf(
    base_url: str,
    *,
    output_path: str = "",
    all_pages: bool = False,
    include_unpublished: bool = False,
    deck: str = "",
    timeout: float = EXPORT_PDF_TIMEOUT,
    overwrite: bool = True,
    path_validator: Callable[[Path], Path] | None = None,
    raw_requester: Callable[..., tuple[bytes, dict[str, str]]] | None = None,
    json_requester: Callable[..., dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Export annotated slides/PDF from the running SlidePad server and write to disk."""
    req_raw = raw_requester or (
        lambda method, path, payload=None, timeout=timeout, accept="*/*": api_request_raw(
            base_url, method, path, payload=payload, timeout=timeout, accept=accept
        )
    )
    req_json = json_requester or (
        lambda method, path, payload=None, timeout=5.0: api_request(
            base_url, method, path, payload=payload, timeout=timeout
        )
    )

    payload: dict[str, Any] = {
        "scope": "all" if all_pages else "annotated",
        "includeUnpublishedCards": bool(include_unpublished),
    }
    if deck.strip():
        payload["deck"] = deck.strip()

    pdf_bytes, headers = req_raw(
        "POST",
        "/__slidepad__/api/export_pdf",
        payload=payload,
        timeout=timeout,
        accept="application/pdf, application/json",
    )
    if not pdf_bytes or not pdf_bytes.startswith(b"%PDF"):
        # Attempt to extract a JSON error if server returned non-PDF content
        err_msg = "Server did not return valid PDF data"
        try:
            parsed = json.loads(pdf_bytes.decode("utf-8", errors="replace"))
            if isinstance(parsed, dict) and parsed.get("error"):
                err_msg = str(parsed["error"])
        except Exception:
            pass
        raise APIError(500, err_msg)

    raw_pages = headers.get("x-slidepad-page-count", "").strip()
    try:
        page_count = int(raw_pages) if raw_pages else 0
    except ValueError:
        page_count = 0

    def _resolve_deck_name() -> str:
        if deck.strip():
            return deck.strip()
        try:
            info = req_json("GET", "/__slidepad__/api/info", None, 3.0)
            cur_deck = str(info.get("currentDeck") or "").strip()
            if cur_deck:
                return cur_deck
        except Exception:
            pass
        cd_name = _parse_content_disposition_filename(headers.get("content-disposition", ""))
        if cd_name:
            return cd_name
        return "slidepad"

    raw_out = str(output_path or "").strip()
    if raw_out:
        cand = Path(raw_out).expanduser()
        if (cand.exists() and cand.is_dir()) or raw_out.endswith(os.sep) or raw_out.endswith("/"):
            out_path = _safe_resolve(default_export_pdf_path(_resolve_deck_name(), desktop_dir=cand))
        else:
            out_path = _safe_resolve(cand)
    else:
        out_path = _safe_resolve(default_export_pdf_path(_resolve_deck_name()))

    if path_validator is not None:
        out_path = path_validator(out_path)

    write_bytes_atomic(out_path, pdf_bytes, overwrite=overwrite)
    return {
        "ok": True,
        "path": str(out_path),
        "pages": page_count,
        "bytes": len(pdf_bytes),
    }


def cmd_inject(args: argparse.Namespace, base_url: str) -> int:
    pos: list[str] = list(args.target or [])
    content_flags = [
        ("latex", args.latex),
        ("text", args.text),
        ("svg", args.svg),
        ("svg-file", args.svg_file),
        ("stdin", True if args.stdin else None),
    ]
    provided_flags = [(k, v) for k, v in content_flags if v is not None]
    if len(provided_flags) > 1:
        return fail("Specify only one of --latex, --text, --svg, --svg-file, or --stdin", args.json)

    # Determine management subaction vs default add
    first = pos[0].strip().lower() if pos else ""
    is_mgmt = (
        not provided_flags
        and first in ("list", "publish", "remove", "clear")
    ) or (first == "update")

    if is_mgmt and first == "list":
        path = "/__slidepad__/api/cards"
        if args.slide_key:
            path += "?" + urllib.parse.urlencode({"slideKey": args.slide_key.strip()})
        try:
            res = api_request(base_url, "GET", path)
        except ServerUnreachableError:
            return fail(f"SlidePad server is not running at {base_url}", args.json)
        except APIError as exc:
            return fail(str(exc), args.json)

        if args.json:
            emit_json(res)
            return 0

        cards = list(res.get("cards") or [])
        all_cards = res.get("allCards") or {}
        if not cards and isinstance(all_cards, dict) and not args.slide_key:
            rows: list[list[str]] = []
            for skey, clist in all_cards.items():
                if not isinstance(clist, list):
                    continue
                for c in clist:
                    if not isinstance(c, dict):
                        continue
                    pub = "live" if c.get("published", True) else "preview"
                    rows.append([
                        str(c.get("id", "")),
                        str(skey),
                        str(c.get("kind", "")),
                        pub,
                        str(c.get("title") or "")[:28] or "-",
                        str(c.get("content") or "").replace("\n", " ")[:40],
                    ])
            if not rows:
                print("No injected cards on active deck.")
                return 0
            print(f"Injected Cards (deck={res.get('deck') or '(none)'}):")
            print_table(["ID", "SLIDE", "KIND", "STATE", "TITLE", "CONTENT"], rows)
            return 0

        if not cards:
            print(f"No injected cards on slide {res.get('slideKey') or '(current)'}.")
            return 0
        rows = [
            [
                str(c.get("id", "")),
                str(c.get("kind", "")),
                "live" if c.get("published", True) else "preview",
                str(c.get("title") or "")[:28] or "-",
                str(c.get("content") or "").replace("\n", " ")[:44],
            ]
            for c in cards
            if isinstance(c, dict)
        ]
        print(f"Injected Cards (slide={res.get('slideKey') or ''}):")
        print_table(["ID", "KIND", "STATE", "TITLE", "CONTENT"], rows)
        return 0

    if is_mgmt and first == "publish":
        card_id = (pos[1] if len(pos) > 1 else args.card_id or "").strip()
        if not card_id:
            return fail("Usage: slidepad inject publish <card_id>", args.json)
        payload: dict[str, Any] = {"action": "publish", "id": card_id}
        if args.slide_key:
            payload["slideKey"] = args.slide_key.strip()
        if args.deck:
            payload["deck"] = args.deck.strip()
        try:
            res = api_request(base_url, "POST", "/__slidepad__/api/inject", payload)
        except ServerUnreachableError:
            return fail(f"SlidePad server is not running at {base_url}", args.json)
        except APIError as exc:
            return fail(str(exc), args.json)
        if args.json:
            emit_json(res)
            return 0
        print(f"Published card: {card_id}")
        return 0

    if is_mgmt and first == "remove":
        card_id = (pos[1] if len(pos) > 1 else args.card_id or "").strip()
        if not card_id:
            return fail("Usage: slidepad inject remove <card_id>", args.json)
        payload = {"action": "remove", "id": card_id}
        if args.slide_key:
            payload["slideKey"] = args.slide_key.strip()
        if args.deck:
            payload["deck"] = args.deck.strip()
        try:
            res = api_request(base_url, "POST", "/__slidepad__/api/inject", payload)
        except ServerUnreachableError:
            return fail(f"SlidePad server is not running at {base_url}", args.json)
        except APIError as exc:
            return fail(str(exc), args.json)
        if args.json:
            emit_json(res)
            return 0
        print(f"Removed card: {card_id}")
        return 0

    if is_mgmt and first == "clear":
        clear_all = bool(args.all)
        payload = {"action": "clear", "all": clear_all}
        if clear_all:
            payload["slideKey"] = ""
        elif args.slide_key:
            payload["slideKey"] = args.slide_key.strip()
        if args.deck:
            payload["deck"] = args.deck.strip()
        try:
            res = api_request(base_url, "POST", "/__slidepad__/api/inject", payload)
        except RequestTimeoutError as exc:
            return fail(str(exc), args.json)
        except ServerUnreachableError:
            return fail(f"SlidePad server is not running at {base_url}", args.json)
        except APIError as exc:
            return fail(str(exc), args.json)
        if args.json:
            emit_json(res)
            return 0
        scope = "all slides" if clear_all else (f"slide {args.slide_key}" if args.slide_key else "current slide")
        print(f"Cleared injected cards ({scope}).")
        return 0

    # Add or update card
    action = "update" if (is_mgmt and first == "update") else "add"
    card_id = ""
    if action == "update":
        card_id = (pos[1] if len(pos) > 1 else args.card_id or "").strip()
        if not card_id:
            return fail("Usage: slidepad inject update <card_id> [--latex|--text|--svg] ...", args.json)

    kind = ""
    content: str | None = None
    if args.latex is not None:
        kind = "latex"
        content = args.latex
    elif args.text is not None:
        kind = "text"
        content = args.text
    elif args.svg is not None:
        kind = "svg"
        content = args.svg
    elif args.svg_file is not None:
        svg_path = Path(args.svg_file).expanduser().resolve()
        if not svg_path.is_file():
            return fail(f"SVG file not found: {svg_path}", args.json)
        kind = "svg"
        content = svg_path.read_text(encoding="utf-8")
    elif args.stdin:
        kind = args.kind or "text"
        content = sys.stdin.read()
    elif action == "add" and pos:
        kind = args.kind or "text"
        content = " ".join(pos)

    if action == "add" and (content is None or not str(content).strip()):
        return fail(
            "Provide card content via --latex, --text, --svg, --svg-file, --stdin, or positional text "
            "(or use: inject list | publish <id> | remove <id> | clear [--all])",
            args.json,
        )

    payload = {"action": action}
    if card_id:
        payload["id"] = card_id
    if kind:
        payload["kind"] = kind
    if content is not None:
        payload["content"] = content
    if args.title:
        payload["title"] = args.title
    if args.x is not None:
        payload["x"] = args.x
    if args.y is not None:
        payload["y"] = args.y
    if args.w is not None:
        payload["w"] = args.w
    if args.theme:
        payload["theme"] = args.theme
    if action == "add":
        if args.preview:
            payload["published"] = False
            payload["preview"] = True
        else:
            payload["published"] = True
    elif args.preview:
        payload["published"] = False
        payload["preview"] = True
    if args.slide_key:
        payload["slideKey"] = args.slide_key.strip()
    if args.deck:
        payload["deck"] = args.deck.strip()

    try:
        res = api_request(base_url, "POST", "/__slidepad__/api/inject", payload)
    except ServerUnreachableError:
        return fail(f"SlidePad server is not running at {base_url}", args.json)
    except APIError as exc:
        return fail(str(exc), args.json)

    if args.json:
        emit_json(res)
        return 0

    card = res.get("card") or {}
    cid = card.get("id") or res.get("id") or card_id or "(ok)"
    ckind = card.get("kind") or kind or "card"
    skey = res.get("slideKey") or args.slide_key or ""
    pub = card.get("published", not args.preview)
    state_label = "live" if pub else "preview (teacher-only)"
    verb = "Updated" if action == "update" else "Injected"
    slide_part = f" on {skey}" if skey else ""
    print(f"{verb} {ckind} card {cid}{slide_part} [{state_label}]")
    return 0


def cmd_export(args: argparse.Namespace, base_url: str) -> int:
    # Accept: --pdf [out.pdf], -o out.pdf, or positional out.pdf
    output_path = ""
    if args.output_flag:
        output_path = args.output_flag
    elif args.pdf:
        output_path = args.pdf
    elif args.output_pos:
        output_path = args.output_pos

    try:
        res = export_annotated_pdf(
            base_url,
            output_path=output_path,
            all_pages=bool(args.all_pages),
            include_unpublished=bool(args.include_unpublished),
            deck=args.deck or "",
            timeout=EXPORT_PDF_TIMEOUT,
        )
    except RequestTimeoutError as exc:
        return fail(str(exc), args.json)
    except ServerUnreachableError:
        return fail(f"SlidePad server is not running at {base_url}", args.json)
    except APIError as exc:
        return fail(str(exc), args.json)
    except OSError as exc:
        return fail(f"Failed to write PDF: {exc}", args.json)

    if args.json:
        emit_json(res)
        return 0

    pages = res.get("pages", 0)
    size_str = format_byte_size(int(res.get("bytes", 0)))
    page_label = f"{pages} page" if pages == 1 else f"{pages} pages"
    print(f"Exported PDF: {res['path']} ({page_label}, {size_str})")
    return 0


def cmd_mcp(
    args: argparse.Namespace,
    explicit_port: int | None,
    lib_path: Path,
    slides_dir: Path,
) -> int:
    # Ensure sibling slidepad/ directory is importable even through /usr/local/bin/slidepad symlinks
    cli_dir = str(Path(__file__).resolve().parent)
    if cli_dir not in sys.path:
        sys.path.insert(0, cli_dir)
    # Prevent mcp_server.py from re-importing cli.py as a second module when launched as __main__
    if __name__ == "__main__" and "cli" not in sys.modules:
        sys.modules["cli"] = sys.modules["__main__"]
    import mcp_server  # type: ignore[import-not-found]

    return mcp_server.run_stdio_server(
        host=args.host,
        port=explicit_port,
        library_file=lib_path,
        slides_dir=slides_dir,
    )


# ==================== Argument Parser ====================

def build_parser() -> argparse.ArgumentParser:
    # Shared flags accepted either before OR after the subcommand
    shared = argparse.ArgumentParser(add_help=False)
    shared.add_argument("--host", default=argparse.SUPPRESS, help=f"Server host (default: {DEFAULT_HOST})")
    shared.add_argument(
        "--port",
        type=int,
        default=argparse.SUPPRESS,
        help="Server port (default: auto-discover 8765-8784 on localhost, or SLIDEPAD_PORT)",
    )
    shared.add_argument("--json", action="store_true", default=argparse.SUPPRESS, help="Emit clean JSON output")
    shared.add_argument("--library-file", type=Path, default=argparse.SUPPRESS, help="Override library.json path")
    shared.add_argument("--dir", dest="slides_dir", type=Path, default=argparse.SUPPRESS, help="Override slides dir (offline fallback)")

    parser = argparse.ArgumentParser(
        prog="slidepad",
        description="SlidePad CLI — manage HTML decks/PDFs and control live presentations",
    )
    parser.add_argument("--host", default=DEFAULT_HOST, help=f"Server host (default: {DEFAULT_HOST})")
    parser.add_argument(
        "--port",
        type=int,
        default=None,
        help="Server port (default: auto-discover 8765-8784 on localhost, or SLIDEPAD_PORT)",
    )
    parser.add_argument("--json", action="store_true", default=False, help="Emit clean JSON output")
    parser.add_argument(
        "--library-file",
        type=Path,
        default=DEFAULT_LIBRARY_FILE,
        help=f"Path to library.json (default: {DEFAULT_LIBRARY_FILE})",
    )
    parser.add_argument(
        "--dir",
        dest="slides_dir",
        type=Path,
        default=DEFAULT_SLIDES_DIR,
        help=f"Slides directory for offline fallback (default: {DEFAULT_SLIDES_DIR})",
    )

    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("status", parents=[shared], help="Show SlidePad server & active presentation status")

    p_list = sub.add_parser("list", parents=[shared], help="List decks and PDFs (live or offline)")
    p_list.add_argument("--type", choices=["all", "decks", "pdfs"], default="all", help="Filter item type")
    p_list.add_argument("-c", "--category", default="", help="Filter by category ID or name")
    p_list.add_argument("--lane", default="", help="Alias for --category")
    p_list.add_argument("--search", default="", help="Filter by substring match")
    p_list.add_argument("--added-only", action="store_true", help="Only show externally added files")

    p_add = sub.add_parser("add", parents=[shared], help="Add HTML slide deck(s), PDF(s), or a folder (live or offline)")
    p_add.add_argument("paths", nargs="+", help="Path(s) to .html, .htm, .pdf file(s) or a folder")
    p_add.add_argument("--code", default="", help="Lesson code badge (single file)")
    p_add.add_argument("-c", "--category", default="", help="Category ID or name (auto-creates if new)")
    p_add.add_argument("--lane", default="", help="Alias for --category")
    p_add.add_argument("--topic", default="", help="Display title / topic (single file)")
    p_add.add_argument("--answer", default="", help="Paired teacher answer PDF path (single file)")
    p_add.add_argument("--copy", action="store_true", help="Copy file into active slides directory")
    p_add.add_argument("--open", action="store_true", help="Immediately open on Stage + iPad")
    p_add.add_argument("--aud", choices=["ig", "al"], default="", help="Audience track query when opening")

    p_rm = sub.add_parser("remove", parents=[shared], help="Remove an added item, hide a dir item, or clear all (--all)")
    p_rm.add_argument("target", nargs="?", default="", help="Target id, filename, code, or file path")
    p_rm.add_argument("--delete", action="store_true", help="Also delete/Trash the underlying file on disk")
    p_rm.add_argument("--all", action="store_true", help="Clear the entire SlidePad library (never deletes files on disk)")
    p_rm.add_argument(
        "--with-categories",
        "--clear-categories",
        dest="with_categories",
        action="store_true",
        help="With --all, also remove all custom categories",
    )

    p_clear_lib = sub.add_parser(
        "clear-library",
        parents=[shared],
        help="Reset SlidePad library to empty default folder (never deletes files on disk)",
    )
    p_clear_lib.add_argument(
        "--with-categories",
        "--clear-categories",
        dest="with_categories",
        action="store_true",
        help="Also clear all custom categories",
    )

    p_cat = sub.add_parser("category", aliases=["cat"], parents=[shared], help="Manage custom categories (live or offline)")
    cat_sub = p_cat.add_subparsers(dest="cat_action", required=True)
    cat_sub.add_parser("list", parents=[shared], help="List all categories")

    p_cat_add = cat_sub.add_parser("add", parents=[shared], help="Create a new category")
    p_cat_add.add_argument("name", help="Category display name (supports CJK and English)")
    p_cat_add.add_argument("--id", default="", help="Optional explicit category ID")
    p_cat_add.add_argument("--color", default="", help="Optional hex color (e.g. #17B3A3)")

    p_cat_ren = cat_sub.add_parser("rename", parents=[shared], help="Rename and/or recolor a category")
    p_cat_ren.add_argument("target", help="Existing category ID or name")
    p_cat_ren.add_argument("new_name", nargs="?", default="", help="New category display name")
    p_cat_ren.add_argument("--color", default="", help="Optional new hex color (e.g. #6366F1)")

    p_cat_rm = cat_sub.add_parser("remove", parents=[shared], help="Remove a category (never deletes slides)")
    p_cat_rm.add_argument("target", help="Category ID or name to remove")

    p_cat_ord = cat_sub.add_parser("reorder", parents=[shared], help="Reorder categories by ID or name")
    p_cat_ord.add_argument("ids", nargs="+", help="Ordered list of category IDs or names")

    p_assign = sub.add_parser(
        "assign",
        aliases=["categorize", "move"],
        parents=[shared],
        help="Assign a deck/PDF to a category (or --clear to uncategorize)",
    )
    p_assign.add_argument("target", help="Deck/PDF file, @ext id, code, or topic")
    p_assign.add_argument("category", nargs="?", default="", help="Target category ID or name (auto-creates if new)")
    p_assign.add_argument("--clear", action="store_true", help="Remove category assignment (uncategorize)")

    p_rest = sub.add_parser("restore", parents=[shared], help="Restore previously hidden slides-dir items")
    p_rest.add_argument("target", nargs="?", default="", help="Filename, code, or substring to restore")
    p_rest.add_argument("--all", action="store_true", help="Restore all hidden items")

    p_open = sub.add_parser("open", parents=[shared], help="Fuzzy-match and open a deck/PDF on Stage + iPad")
    p_open.add_argument("target", help="Filename, code (e.g. U14c), @ext id, or topic keyword")
    p_open.add_argument("--aud", choices=["ig", "al"], default="", help="Audience track (ig or al)")

    p_nav = sub.add_parser("nav", parents=[shared], help="Navigate slides or PDF pages remotely")
    p_nav.add_argument("action", choices=["next", "prev", "up", "down", "goto"], help="Navigation action")
    p_nav.add_argument("h", nargs="?", type=int, default=None, help="Horizontal slide or 0-based PDF page index (for goto)")
    p_nav.add_argument("v", nargs="?", type=int, default=None, help="Vertical slide index (for goto)")
    p_nav.add_argument("f", nargs="?", type=int, default=None, help="Fragment index (for goto)")
    p_nav.add_argument("--page", type=int, default=None, help="0-based PDF page index (for goto)")

    p_clr = sub.add_parser("clear", parents=[shared], help="Clear ink & scratchpad on current deck")
    p_clr.add_argument("--deck", default="", help="Optional specific deck key to clear")

    p_brd = sub.add_parser("board", parents=[shared], help="Control scratchpad whiteboard")
    p_brd.add_argument(
        "action",
        choices=["show", "hide", "grid", "white", "dark", "add-page"],
        help="Scratchpad action",
    )
    p_brd.add_argument("--page", type=int, default=None, help="Optional 0-based page index")

    p_curt = sub.add_parser("curtain", parents=[shared], help="Control synchronized answer curtain")
    p_curt.add_argument("value", help="show | hide | fraction (0.08..0.88, e.g. 0.55 or 55%%)")

    p_zoom = sub.add_parser("zoom", parents=[shared], help="Control synchronized viewport zoom")
    p_zoom.add_argument("values", nargs="+", help="reset | SCALE [OX OY]")

    p_blank = sub.add_parser("blank", parents=[shared], help="Toggle synchronized black/white blank screen")
    p_blank.add_argument(
        "mode",
        choices=["black", "white", "off", "none", "toggle"],
        help="Blank screen mode (black | white | off | none | toggle)",
    )
    p_blank.add_argument("--deck", default="", help="Optional specific deck key")

    p_timer = sub.add_parser("timer", parents=[shared], help="Control synchronized classroom countdown timer")
    p_timer.add_argument("value", help="Duration (e.g. 5m, 90s, 1:30) or pause | resume | clear")
    p_timer.add_argument("--label", default="", help="Optional short timer label (e.g. '讨论')")
    p_timer.add_argument("--deck", default="", help="Optional specific deck key")

    p_inj = sub.add_parser(
        "inject",
        parents=[shared],
        help="Inject or manage real-time AI cards (LaTeX, Markdown text, SVG)",
    )
    p_inj.add_argument(
        "target",
        nargs="*",
        help="Optional management action (list | publish <id> | remove <id> | clear | update <id>) or plain text content",
    )
    p_inj.add_argument("--latex", default=None, help="LaTeX formula expression to inject")
    p_inj.add_argument("--text", default=None, help="Markdown/text content (supports $...$ / $$...$$) to inject")
    p_inj.add_argument("--svg", default=None, help="Inline SVG XML string to inject")
    p_inj.add_argument("--svg-file", dest="svg_file", default=None, help="Path to an .svg file to inject")
    p_inj.add_argument("--stdin", action="store_true", help="Read card content from stdin")
    p_inj.add_argument("--kind", choices=["latex", "text", "svg"], default="", help="Card kind when using --stdin or positional text")
    p_inj.add_argument("--title", default="", help="Optional card header title")
    p_inj.add_argument("--x", type=float, default=None, help="Normalized left position (0.02..0.85)")
    p_inj.add_argument("--y", type=float, default=None, help="Normalized top position (0.02..0.85)")
    p_inj.add_argument("--w", type=float, default=None, help="Normalized width (0.18..0.90)")
    p_inj.add_argument("--theme", choices=["light", "dark", "accent"], default=None, help="Card visual theme")
    p_inj.add_argument(
        "--preview",
        "--teacher-only",
        dest="preview",
        action="store_true",
        help="Keep card unpublished (visible only on iPad teacher preview until published)",
    )
    p_inj.add_argument("--slide", "--slide-key", dest="slide_key", default="", help="Optional slideKey override (e.g. 0-0, pdf:page-2, board:0)")
    p_inj.add_argument("--id", dest="card_id", default="", help="Card ID (for publish/remove/update)")
    p_inj.add_argument("--all", action="store_true", help="With 'inject clear', clear cards across all slides in deck")
    p_inj.add_argument("--deck", default="", help="Optional specific deck key")

    p_exp = sub.add_parser("export", parents=[shared], help="Export annotated slides/PDF with vector ink & cards")
    p_exp.add_argument("output_pos", nargs="?", default="", help="Optional output PDF path")
    p_exp.add_argument("--pdf", nargs="?", const="", default=None, help="Export as annotated PDF (optionally followed by output path)")
    p_exp.add_argument("-o", "--output", dest="output_flag", default="", help="Output PDF path")
    p_exp.add_argument("--all-pages", dest="all_pages", action="store_true", help="Export all PDF pages (not just annotated pages)")
    p_exp.add_argument(
        "--include-unpublished",
        dest="include_unpublished",
        action="store_true",
        help="Include unpublished teacher-only preview cards in the exported PDF",
    )
    p_exp.add_argument("--deck", default="", help="Optional specific deck key")

    sub.add_parser("mcp", parents=[shared], help="Run zero-dependency MCP server over stdio (JSON-RPC 2.0)")

    p_dir = sub.add_parser("dir", parents=[shared], help="Show or hot-switch active slides directory")
    p_dir.add_argument("new_dir", nargs="?", default="", help="Optional new directory path")

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    lib_path = _safe_resolve(Path(args.library_file))
    slides_dir = _safe_resolve(Path(args.slides_dir))
    explicit_port = args.port if args.port is not None else get_explicit_env_port()

    cmd = args.command
    if cmd == "mcp":
        return cmd_mcp(args, explicit_port, lib_path, slides_dir)

    resolved_port = resolve_port(args.host, explicit_port)
    base_url = format_base_url(args.host, resolved_port)

    try:
        if cmd == "status":
            return cmd_status(args, base_url, lib_path)
        if cmd == "list":
            return cmd_list(args, base_url, slides_dir, lib_path)
        if cmd == "add":
            return cmd_add(args, base_url, slides_dir, lib_path)
        if cmd == "remove":
            return cmd_remove(args, base_url, slides_dir, lib_path)
        if cmd == "clear-library":
            return cmd_clear_library(
                args,
                base_url,
                lib_path,
                clear_categories=bool(args.with_categories),
            )
        if cmd in ("category", "cat"):
            return cmd_category(args, base_url, lib_path)
        if cmd in ("assign", "categorize", "move"):
            return cmd_assign(args, base_url, slides_dir, lib_path)
        if cmd == "restore":
            return cmd_restore(args, base_url, slides_dir, lib_path)
        if cmd == "open":
            return cmd_open(args, base_url)
        if cmd == "nav":
            return cmd_nav(args, base_url)
        if cmd == "clear":
            return cmd_clear(args, base_url)
        if cmd == "board":
            return cmd_board(args, base_url)
        if cmd == "curtain":
            return cmd_curtain(args, base_url)
        if cmd == "zoom":
            return cmd_zoom(args, base_url)
        if cmd == "blank":
            return cmd_blank(args, base_url)
        if cmd == "timer":
            return cmd_timer(args, base_url)
        if cmd == "inject":
            return cmd_inject(args, base_url)
        if cmd == "export":
            return cmd_export(args, base_url)
        if cmd == "dir":
            return cmd_dir(args, base_url, slides_dir)
    except RequestTimeoutError as exc:
        return fail(str(exc), args.json)

    return fail(f"Unknown command: {cmd}", args.json)


if __name__ == "__main__":
    sys.exit(main())
