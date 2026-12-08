#!/usr/bin/env python3
"""
SlidePad MCP Server — Zero-dependency pure Python 3 stdlib MCP server over stdio.

Implements Model Context Protocol (JSON-RPC 2.0, newline-delimited JSON on stdin/stdout)
with 14 presentation/library/AI-card/PDF-export tools and 2 live/offline resources.

IMPORTANT: Never write diagnostic logs to stdout; stdout is reserved exclusively for
JSON-RPC 2.0 protocol frames.
"""

from __future__ import annotations

import io
import json
import os
import sys
import urllib.parse
from pathlib import Path
from typing import Any, Callable, Iterable, TextIO

_THIS_DIR = str(Path(__file__).resolve().parent)
if _THIS_DIR not in sys.path:
    sys.path.insert(0, _THIS_DIR)


def _load_slidepad_cli() -> Any:
    existing = sys.modules.get("cli")
    if existing is not None:
        return existing
    main_mod = sys.modules.get("__main__")
    main_file = getattr(main_mod, "__file__", None)
    if main_mod is not None and main_file:
        try:
            if Path(main_file).resolve() == (Path(__file__).resolve().parent / "cli.py").resolve():
                sys.modules["cli"] = main_mod
                return main_mod
        except OSError:
            pass
    import cli as _cli  # type: ignore[import-not-found]

    return _cli


slidepad_cli = _load_slidepad_cli()

SERVER_NAME = "slidepad"
SERVER_VERSION = "3.3.0"
SUPPORTED_PROTOCOL_VERSIONS = ("2024-11-05", "2025-03-26")
DEFAULT_PROTOCOL_VERSION = "2025-03-26"

# JSON-RPC 2.0 & MCP error codes
ERR_PARSE = -32700
ERR_INVALID_REQUEST = -32600
ERR_METHOD_NOT_FOUND = -32601
ERR_INVALID_PARAMS = -32602
ERR_INTERNAL = -32603
ERR_RESOURCE_NOT_FOUND = -32002


def _parse_bool(val: Any, default: bool = False) -> bool:
    """Strict boolean parser: 'false'/'0'/'no'/'off' -> False (never bool('false') == True)."""
    if val is None:
        return default
    if isinstance(val, bool):
        return val
    if isinstance(val, (int, float)):
        return val != 0
    if isinstance(val, str):
        s = val.strip().lower()
        if s in ("true", "1", "yes", "y", "on"):
            return True
        if s in ("false", "0", "no", "n", "off", ""):
            return False
    return default


def _parse_strict_int(val: Any, field_name: str) -> int:
    if isinstance(val, bool):
        raise ToolExecutionError(f"Parameter '{field_name}' must be an integer, not boolean")
    try:
        return int(val)
    except (TypeError, ValueError) as exc:
        raise ToolExecutionError(f"Parameter '{field_name}' must be an integer: {exc}") from None


def _forbidden_export_roots() -> tuple[Path, ...]:
    home = slidepad_cli._safe_resolve(Path.home())
    raw_roots = [
        Path("/etc"),
        Path("/private/etc"),
        Path("/System"),
        Path("/usr"),
        Path("/bin"),
        Path("/sbin"),
        Path("/Library"),
        home / "Library",
    ]
    roots: list[Path] = []
    seen: set[str] = set()
    for p in raw_roots:
        r = slidepad_cli._safe_resolve(p)
        key = str(r)
        if key not in seen:
            seen.add(key)
            roots.append(r)
    return tuple(roots)


def _is_safe_cwd_root(cwd: Path) -> bool:
    home = slidepad_cli._safe_resolve(Path.home())
    if cwd == Path("/") or cwd == home:
        return False
    for bad in _forbidden_export_roots():
        if cwd == bad or cwd.is_relative_to(bad):
            return False
    if cwd.is_relative_to(home):
        rel = cwd.relative_to(home)
        if any(part.startswith(".") for part in rel.parts):
            return False
    return True


def _allowed_mcp_export_roots() -> list[Path]:
    home = Path.home()
    candidates = [
        home / "Desktop",
        home / "Documents",
        home / "Downloads",
        Path("/tmp"),
        Path("/private/tmp"),
    ]
    roots: list[Path] = []
    seen: set[str] = set()
    for cand in candidates:
        resolved = slidepad_cli._safe_resolve(cand)
        key = str(resolved)
        if key not in seen:
            seen.add(key)
            roots.append(resolved)
    try:
        cwd = slidepad_cli._safe_resolve(Path.cwd())
        if _is_safe_cwd_root(cwd) and str(cwd) not in seen:
            roots.append(cwd)
    except OSError:
        pass
    return roots


def _match_allowed_export_root(resolved: Path) -> Path | None:
    for bad in _forbidden_export_roots():
        if resolved == bad or resolved.is_relative_to(bad):
            return None
    for root in _allowed_mcp_export_roots():
        if resolved == root or resolved.is_relative_to(root):
            rel = resolved.relative_to(root)
            if any(part.startswith(".") for part in rel.parts):
                return None
            return root
    return None


def _validate_mcp_export_dir(raw_dir: Path) -> Path:
    raw_str = str(raw_dir)
    if "\x00" in raw_str:
        raise ToolExecutionError("Invalid export directory path")
    expanded = raw_dir.expanduser()
    if expanded.name.startswith("."):
        raise ToolExecutionError(f"Refusing to export into hidden directory: {raw_dir}")
    resolved = slidepad_cli._safe_resolve(expanded)
    if resolved.name.startswith(".") or _match_allowed_export_root(resolved) is None:
        raise ToolExecutionError(
            f"Export directory '{resolved}' is outside allowed user-safe directories "
            "(~/Desktop, ~/Documents, ~/Downloads, /tmp, or current working directory) "
            "or contains hidden path segments"
        )
    if resolved.exists() and not resolved.is_dir():
        raise ToolExecutionError(f"Export directory path is not a directory: {resolved}")
    return resolved


def _validate_mcp_export_file(raw_path: Path, *, overwrite: bool = False) -> Path:
    raw_str = str(raw_path)
    if "\x00" in raw_str:
        raise ToolExecutionError("Invalid export file path")
    expanded = raw_path.expanduser()
    if not expanded.name or expanded.name.startswith("."):
        raise ToolExecutionError(f"Refusing to export to hidden dotfile path: {raw_path}")
    if expanded.suffix.lower() != ".pdf":
        raise ToolExecutionError(
            f"Export target path must end with '.pdf' (got '{expanded.name}')"
        )
    resolved = slidepad_cli._safe_resolve(expanded)
    if not resolved.name or resolved.name.startswith("."):
        raise ToolExecutionError(f"Refusing to export to hidden dotfile path: {resolved}")
    if resolved.suffix.lower() != ".pdf":
        raise ToolExecutionError(
            f"Resolved export target must end with '.pdf' (got '{resolved.name}')"
        )
    if _match_allowed_export_root(resolved) is None:
        raise ToolExecutionError(
            f"Export path '{resolved}' is outside allowed user-safe directories "
            "(~/Desktop, ~/Documents, ~/Downloads, /tmp, or current working directory) "
            "or contains hidden path segments"
        )
    if resolved.exists() and resolved.is_dir():
        raise ToolExecutionError(f"Export target is an existing directory: {resolved}")
    if not overwrite and (resolved.exists() or os.path.lexists(str(expanded))):
        raise ToolExecutionError(
            f"Refusing to overwrite existing file '{resolved}'; set overwrite=true to replace it"
        )
    return resolved


class JSONRPCError(Exception):
    """Protocol-level JSON-RPC error."""

    def __init__(self, code: int, message: str, data: Any = None) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.data = data


class ToolExecutionError(RuntimeError):
    """Tool-level error returned inside MCP tool result with isError=true."""


# ==================== Tool & Resource Definitions ====================

TOOL_DEFINITIONS: list[dict[str, Any]] = [
    {
        "name": "slidepad_status",
        "description": (
            "Inspect SlidePad server health, active port/URL, slides directory, connected Stage/iPad "
            "clients, active deck, current slide/slideKey, injected cards count, blank screen mode, "
            "and countdown timer. Falls back cleanly to offline library summary when stopped."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {},
            "additionalProperties": False,
        },
    },
    {
        "name": "slidepad_list",
        "description": (
            "List HTML slide decks and PDFs in the SlidePad virtual library (merges active slides "
            "directory and externally added files). Works both live and offline via library.json."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "category": {
                    "type": "string",
                    "description": "Optional category ID or display name filter (case-insensitive).",
                },
                "kind": {
                    "type": "string",
                    "enum": ["all", "deck", "pdf"],
                    "default": "all",
                    "description": "Filter by item kind: 'all', 'deck', or 'pdf'.",
                },
                "search": {
                    "type": "string",
                    "description": "Optional case-insensitive substring filter across code, topic, filename, and path.",
                },
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "slidepad_add",
        "description": (
            "Add an external .html/.htm/.pdf file (or folder of slides) to SlidePad without moving "
            "originals unless copy_to_dir is true. Auto-creates unknown categories. Works live and offline."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {
                    "type": "string",
                    "description": "Absolute or ~/ path to an .html, .htm, .pdf file, or a folder containing them.",
                },
                "category": {
                    "type": "string",
                    "description": "Optional category ID or display name (auto-created if new; CJK supported).",
                },
                "answer_path": {
                    "type": "string",
                    "description": "Optional paired teacher answer PDF path (single PDF file only).",
                },
                "copy_to_dir": {
                    "type": "boolean",
                    "default": False,
                    "description": "If true, copy file(s) into the active slides directory instead of linking via @ext.",
                },
                "open": {
                    "type": "boolean",
                    "default": False,
                    "description": "If true and server is running, immediately open the added deck/PDF on Stage + iPad.",
                },
                "code": {
                    "type": "string",
                    "description": "Optional short lesson code badge (single file).",
                },
                "topic": {
                    "type": "string",
                    "description": "Optional display title/topic (single file).",
                },
                "query": {
                    "type": "string",
                    "description": "Optional query string when opening (e.g. 'aud=ig' or 'aud=al').",
                },
            },
            "required": ["path"],
            "additionalProperties": False,
        },
    },
    {
        "name": "slidepad_category",
        "description": (
            "Manage custom SlidePad categories (list, add, rename/recolor, remove, reorder). "
            "Removing a category never deletes slide files. Works live and offline."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {
                    "type": "string",
                    "enum": ["list", "add", "rename", "remove", "reorder"],
                    "description": "Category management operation to perform.",
                },
                "name": {
                    "type": "string",
                    "description": "Category display name (required for 'add'; optional new name for 'rename').",
                },
                "target": {
                    "type": "string",
                    "description": "Existing category ID or name (required for 'rename' and 'remove').",
                },
                "color": {
                    "type": "string",
                    "description": "Optional hex color such as '#17B3A3' (for 'add' or 'rename').",
                },
                "ids": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Ordered list of category IDs or names (required for 'reorder').",
                },
                "id": {
                    "type": "string",
                    "description": "Optional explicit category ID when creating via 'add'.",
                },
            },
            "required": ["action"],
            "additionalProperties": False,
        },
    },
    {
        "name": "slidepad_assign",
        "description": (
            "Assign an existing deck or PDF to a category (auto-creating the category if new), "
            "or pass an empty category string to uncategorize it. Works live and offline."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "target": {
                    "type": "string",
                    "description": "Deck/PDF filename, @ext ID, lesson code, topic keyword, or file path.",
                },
                "category": {
                    "type": "string",
                    "default": "",
                    "description": "Target category ID or name (pass '' to uncategorize).",
                },
            },
            "required": ["target"],
            "additionalProperties": False,
        },
    },
    {
        "name": "slidepad_open",
        "description": (
            "Fuzzy-match a deck or PDF by @ext ID, filename, lesson code, or topic keyword and "
            "open it simultaneously on Mac Stage and connected iPad."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "target": {
                    "type": "string",
                    "description": "Filename, lesson code, @ext ID, or topic keyword to open.",
                },
                "query": {
                    "type": "string",
                    "default": "",
                    "description": "Optional query string (e.g. 'aud=ig' or 'aud=al').",
                },
            },
            "required": ["target"],
            "additionalProperties": False,
        },
    },
    {
        "name": "slidepad_nav",
        "description": (
            "Navigate the active HTML slide deck or PDF remotely across Stage and iPad "
            "(next, prev, up, down, or goto a specific slide/page)."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {
                    "type": "string",
                    "enum": ["next", "prev", "up", "down", "goto"],
                    "description": "Navigation command.",
                },
                "h": {
                    "type": "integer",
                    "minimum": 0,
                    "description": "0-based horizontal slide index (for action='goto').",
                },
                "v": {
                    "type": "integer",
                    "minimum": 0,
                    "description": "Optional 0-based vertical slide index (for action='goto').",
                },
                "page": {
                    "type": "integer",
                    "minimum": 0,
                    "description": "Optional 0-based page index alias for 'h' when navigating PDFs with action='goto'.",
                },
                "f": {
                    "type": "integer",
                    "description": "Optional fragment index (for action='goto').",
                },
            },
            "required": ["action"],
            "additionalProperties": False,
        },
    },
    {
        "name": "slidepad_board",
        "description": (
            "Control the synchronized multi-page scratchpad whiteboard (show/hide/toggle, change "
            "background style, add a new page, or jump to a page)."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {
                    "type": "string",
                    "enum": ["on", "off", "toggle", "style", "new_page", "goto_page"],
                    "description": "Scratchpad whiteboard action.",
                },
                "style": {
                    "type": "string",
                    "enum": ["grid", "white", "dark", "light"],
                    "description": "Background style ('grid', 'white'/'light', or 'dark') for action='style' or 'on'.",
                },
                "page": {
                    "type": "integer",
                    "minimum": 0,
                    "description": "0-based board page index (for action='goto_page').",
                },
            },
            "required": ["action"],
            "additionalProperties": False,
        },
    },
    {
        "name": "slidepad_curtain",
        "description": (
            "Control the synchronized answer curtain overlay (turn on/off, toggle, or set reveal "
            "fraction between 0.08 and 0.88)."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {
                    "type": "string",
                    "enum": ["on", "off", "toggle", "set"],
                    "description": "Curtain control action.",
                },
                "fraction": {
                    "type": "number",
                    "minimum": 0.08,
                    "maximum": 0.88,
                    "description": "Vertical curtain position fraction (0.08..0.88; required for action='set').",
                },
            },
            "required": ["action"],
            "additionalProperties": False,
        },
    },
    {
        "name": "slidepad_zoom",
        "description": (
            "Control synchronized viewport zoom and pan across Stage and iPad (scale 1.0..4.0, "
            "pan offsets x/y, or reset back to 1.0)."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "scale": {
                    "type": "number",
                    "minimum": 1.0,
                    "maximum": 4.0,
                    "description": "Zoom scale factor (1.0..4.0).",
                },
                "x": {
                    "type": "number",
                    "description": "Normalized horizontal pan offset (offsetX).",
                },
                "y": {
                    "type": "number",
                    "description": "Normalized vertical pan offset (offsetY).",
                },
                "reset": {
                    "type": "boolean",
                    "default": False,
                    "description": "If true, reset viewport zoom and pan to default (1.0, 0, 0).",
                },
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "slidepad_blank",
        "description": (
            "Synchronously cover Stage and iPad screens with a black or white blank screen to "
            "pause the presentation, or pass 'none' to restore."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "mode": {
                    "type": "string",
                    "enum": ["black", "white", "none"],
                    "description": "Blank screen mode: 'black', 'white', or 'none'.",
                },
            },
            "required": ["mode"],
            "additionalProperties": False,
        },
    },
    {
        "name": "slidepad_timer",
        "description": (
            "Control the synchronized classroom countdown timer visible on Stage (even while blanked) and iPad."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {
                    "type": "string",
                    "enum": ["start", "pause", "resume", "clear"],
                    "description": "Timer action.",
                },
                "seconds": {
                    "type": "number",
                    "exclusiveMinimum": 0,
                    "description": "Countdown duration in seconds (required when action='start').",
                },
                "label": {
                    "type": "string",
                    "description": "Optional short label shown alongside the timer (e.g. '小组讨论').",
                },
            },
            "required": ["action"],
            "additionalProperties": False,
        },
    },
    {
        "name": "slidepad_inject",
        "description": (
            "Inject, update, publish, remove, clear, or list real-time AI floating cards "
            "(KaTeX LaTeX, Markdown+math text, or sanitized SVG) on the active slide/PDF/board. "
            "Set preview=true to stage a card privately in iPad teacher preview before publishing to Stage."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {
                    "type": "string",
                    "enum": ["add", "update", "publish", "remove", "clear", "list"],
                    "default": "add",
                    "description": "Card operation: 'add' (default), 'update', 'publish', 'remove', 'clear', or 'list'.",
                },
                "kind": {
                    "type": "string",
                    "enum": ["latex", "text", "svg"],
                    "description": "Card content type for 'add' or 'update' ('latex', 'text', or 'svg').",
                },
                "content": {
                    "type": "string",
                    "description": "Card body: LaTeX expression, Markdown/math text, or SVG XML string.",
                },
                "title": {
                    "type": "string",
                    "description": "Optional header title for the card.",
                },
                "x": {
                    "type": "number",
                    "minimum": 0.02,
                    "maximum": 0.85,
                    "description": "Optional normalized left position (0.02..0.85).",
                },
                "y": {
                    "type": "number",
                    "minimum": 0.02,
                    "maximum": 0.85,
                    "description": "Optional normalized top position (0.02..0.85).",
                },
                "w": {
                    "type": "number",
                    "minimum": 0.18,
                    "maximum": 0.90,
                    "description": "Optional normalized card width (0.18..0.90).",
                },
                "theme": {
                    "type": "string",
                    "enum": ["light", "dark", "accent"],
                    "description": "Optional visual theme ('light', 'dark', or 'accent').",
                },
                "preview": {
                    "type": "boolean",
                    "default": False,
                    "description": "If true, sets published=false so card only appears on iPad teacher preview until published.",
                },
                "id": {
                    "type": "string",
                    "description": "Card ID (required for 'update', 'publish', and 'remove').",
                },
                "slide_key": {
                    "type": "string",
                    "description": "Optional slideKey override (e.g. '0-0', 'pdf:page-2', 'board:0').",
                },
                "all": {
                    "type": "boolean",
                    "default": False,
                    "description": "When action='clear', if true clear cards across all slides in the active deck; defaults to false (current slide only).",
                },
                "deck": {
                    "type": "string",
                    "description": "Optional specific deck key override.",
                },
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "slidepad_export_pdf",
        "description": (
            "Export annotated slides/PDF (including vector ink strokes, diagrams, whiteboard pages, "
            "and AI cards) to a crisp multi-page PDF saved in a user-safe directory "
            "(~/Desktop, ~/Documents, ~/Downloads, /tmp, or current working directory). "
            "Refuses to overwrite an existing file unless overwrite=true."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "output_path": {
                    "type": "string",
                    "description": (
                        "Optional output .pdf path or safe directory (restricted to ~/Desktop, ~/Documents, "
                        "~/Downloads, /tmp, or current working directory; hidden dotfiles rejected). "
                        "Defaults to ~/Desktop/<deck>-notes-YYYYMMDD-HHMM.pdf."
                    ),
                },
                "overwrite": {
                    "type": "boolean",
                    "default": False,
                    "description": "If true, allow overwriting an existing PDF file at output_path. Defaults to false.",
                },
                "all_pages": {
                    "type": "boolean",
                    "default": False,
                    "description": "If true, export all pages of a PDF deck instead of only annotated pages.",
                },
                "include_unpublished": {
                    "type": "boolean",
                    "default": False,
                    "description": "If true, include unpublished teacher-only preview AI cards in the exported PDF.",
                },
                "deck": {
                    "type": "string",
                    "description": "Optional specific deck key override.",
                },
            },
            "additionalProperties": False,
        },
    },
]

RESOURCE_DEFINITIONS: list[dict[str, Any]] = [
    {
        "uri": "slidepad://current_slide",
        "name": "Current Slide Snapshot",
        "description": (
            "Live JSON snapshot combining /__slidepad__/api/info and /__slidepad__/api/cards "
            "(active deck, currentSlide, currentSlideKey, injected cards, blank/timer state, clients)."
        ),
        "mimeType": "application/json",
    },
    {
        "uri": "slidepad://library",
        "name": "SlidePad Library",
        "description": (
            "JSON catalog of SlidePad categories, HTML decks, and PDFs. Uses the live server when "
            "running and falls back seamlessly to local library.json when stopped."
        ),
        "mimeType": "application/json",
    },
]


# ==================== Resilient SlidePad HTTP Client ====================

class SlidePadClient:
    """HTTP client with localhost auto-port discovery and automatic re-probe on restart."""

    def __init__(
        self,
        *,
        host: str = slidepad_cli.DEFAULT_HOST,
        port: int | None = None,
        library_file: Path | None = None,
        slides_dir: Path | None = None,
        port_range: Iterable[int] | None = None,
    ) -> None:
        self.host = host
        self.explicit_port = port
        self.library_file = slidepad_cli._safe_resolve(
            library_file if library_file is not None else slidepad_cli.DEFAULT_LIBRARY_FILE
        )
        self.slides_dir = slidepad_cli._safe_resolve(
            slides_dir if slides_dir is not None else slidepad_cli.DEFAULT_SLIDES_DIR
        )
        self.port_range = tuple(port_range) if port_range is not None else None
        self._cached_port: int | None = None

    def _can_auto_probe(self) -> bool:
        if self.explicit_port is not None:
            return False
        if slidepad_cli.get_explicit_env_port() is not None:
            return False
        return slidepad_cli.is_local_host(self.host)

    def _probe_port(self) -> int | None:
        return slidepad_cli.discover_slidepad_port(self.host, port_range=self.port_range)

    def _is_slidepad_port(self, port: int) -> bool:
        return slidepad_cli.discover_slidepad_port(self.host, port_range=[port]) is not None

    def _reprobe_on_foreign_response(self, failed_port: int, path: str) -> int | None:
        """Re-probe if cached port is no longer SlidePad (e.g. foreign server took over and returned 404)."""
        if not self._can_auto_probe():
            return None
        # If the failed call wasn't /api/info, check whether failed_port is still SlidePad.
        if path != "/__slidepad__/api/info" and self._is_slidepad_port(failed_port):
            return None
        new_port = self._probe_port()
        if new_port is not None and new_port != failed_port:
            self._cached_port = new_port
            return new_port
        self._cached_port = None
        raise slidepad_cli.ServerUnreachableError(
            f"Cached port {failed_port} is not a SlidePad server and no local SlidePad server was found"
        )

    def current_port(self, *, force_reprobe: bool = False) -> int:
        if self.explicit_port is not None:
            return int(self.explicit_port)
        env_port = slidepad_cli.get_explicit_env_port()
        if env_port is not None:
            return env_port
        if not slidepad_cli.is_local_host(self.host):
            return slidepad_cli.DEFAULT_PORT_FALLBACK
        if force_reprobe or self._cached_port is None:
            found = self._probe_port()
            self._cached_port = found if found is not None else slidepad_cli.DEFAULT_PORT_FALLBACK
        return self._cached_port

    def base_url(self, *, force_reprobe: bool = False) -> str:
        return slidepad_cli.format_base_url(self.host, self.current_port(force_reprobe=force_reprobe))

    def request_json(
        self,
        method: str,
        path: str,
        payload: dict[str, Any] | None = None,
        timeout: float = 5.0,
    ) -> dict[str, Any]:
        port = self.current_port()
        url = slidepad_cli.format_base_url(self.host, port)
        try:
            return slidepad_cli.api_request(url, method, path, payload=payload, timeout=timeout)
        except slidepad_cli.ServerUnreachableError:
            if not self._can_auto_probe():
                raise
            new_port = self._probe_port()
            if new_port is not None and new_port != port:
                self._cached_port = new_port
                retry_url = slidepad_cli.format_base_url(self.host, new_port)
                return slidepad_cli.api_request(retry_url, method, path, payload=payload, timeout=timeout)
            raise
        except slidepad_cli.APIError as exc:
            if exc.status == 404:
                new_port = self._reprobe_on_foreign_response(port, path)
                if new_port is not None:
                    retry_url = slidepad_cli.format_base_url(self.host, new_port)
                    return slidepad_cli.api_request(retry_url, method, path, payload=payload, timeout=timeout)
            raise
        except json.JSONDecodeError:
            new_port = self._reprobe_on_foreign_response(port, path)
            if new_port is not None:
                retry_url = slidepad_cli.format_base_url(self.host, new_port)
                return slidepad_cli.api_request(retry_url, method, path, payload=payload, timeout=timeout)
            raise

    def request_raw(
        self,
        method: str,
        path: str,
        payload: dict[str, Any] | None = None,
        timeout: float = slidepad_cli.EXPORT_PDF_TIMEOUT,
        accept: str = "*/*",
    ) -> tuple[bytes, dict[str, str]]:
        port = self.current_port()
        url = slidepad_cli.format_base_url(self.host, port)
        try:
            return slidepad_cli.api_request_raw(
                url, method, path, payload=payload, timeout=timeout, accept=accept
            )
        except slidepad_cli.ServerUnreachableError:
            if not self._can_auto_probe():
                raise
            new_port = self._probe_port()
            if new_port is not None and new_port != port:
                self._cached_port = new_port
                retry_url = slidepad_cli.format_base_url(self.host, new_port)
                return slidepad_cli.api_request_raw(
                    retry_url, method, path, payload=payload, timeout=timeout, accept=accept
                )
            raise
        except slidepad_cli.APIError as exc:
            if exc.status == 404:
                new_port = self._reprobe_on_foreign_response(port, path)
                if new_port is not None:
                    retry_url = slidepad_cli.format_base_url(self.host, new_port)
                    return slidepad_cli.api_request_raw(
                        retry_url, method, path, payload=payload, timeout=timeout, accept=accept
                    )
            raise


# ==================== Tool Implementations ====================

class SlidePadMCPServer:
    """Pure-stdlib JSON-RPC 2.0 MCP server controller for SlidePad."""

    def __init__(self, client: SlidePadClient) -> None:
        self.client = client
        self._tool_handlers: dict[str, Callable[[dict[str, Any]], dict[str, Any]]] = {
            "slidepad_status": self._tool_status,
            "slidepad_list": self._tool_list,
            "slidepad_add": self._tool_add,
            "slidepad_category": self._tool_category,
            "slidepad_assign": self._tool_assign,
            "slidepad_open": self._tool_open,
            "slidepad_nav": self._tool_nav,
            "slidepad_board": self._tool_board,
            "slidepad_curtain": self._tool_curtain,
            "slidepad_zoom": self._tool_zoom,
            "slidepad_blank": self._tool_blank,
            "slidepad_timer": self._tool_timer,
            "slidepad_inject": self._tool_inject,
            "slidepad_export_pdf": self._tool_export_pdf,
        }

    # ---------- Tool Helpers ----------

    def _tool_status(self, _args: dict[str, Any]) -> dict[str, Any]:
        try:
            info = self.client.request_json("GET", "/__slidepad__/api/info")
            out = dict(info)
            out["ok"] = True
            out["running"] = True
            out["url"] = self.client.base_url()
            return out
        except slidepad_cli.ServerUnreachableError:
            lib = slidepad_cli.load_library(self.client.library_file)
            return {
                "ok": False,
                "running": False,
                "url": self.client.base_url(),
                "libraryFile": str(self.client.library_file),
                "slidesDir": str(self.client.slides_dir),
                "categoriesCount": len(lib["categories"]),
                "addedCount": len(lib["added"]),
                "hiddenCount": len(lib["hidden"]),
            }

    def _tool_list(self, args: dict[str, Any]) -> dict[str, Any]:
        raw_kind = str(args.get("kind") or "all").strip().lower()
        if raw_kind in ("deck", "decks"):
            kind = "deck"
        elif raw_kind in ("pdf", "pdfs"):
            kind = "pdf"
        elif raw_kind == "all":
            kind = "all"
        else:
            raise ToolExecutionError(f"Invalid kind '{raw_kind}'; expected 'all', 'deck', or 'pdf'")

        raw_cat = str(args.get("category") or "").strip()
        search_q = str(args.get("search") or "").strip().lower()

        mode = "live"
        try:
            info = self.client.request_json("GET", "/__slidepad__/api/info")
            decks = list(info.get("decks") or [])
            pdfs = list(info.get("pdfs") or [])
            categories = list(info.get("categories") or [])
            active_dir = str(info.get("slidesDir") or self.client.slides_dir)
        except slidepad_cli.ServerUnreachableError:
            mode = "offline"
            decks, pdfs, _, categories = slidepad_cli.offline_merged_items(
                self.client.slides_dir, self.client.library_file
            )
            active_dir = str(self.client.slides_dir)

        cat_tokens: set[str] = set()
        if raw_cat:
            cat_tokens.add(raw_cat.lower())
            matched = slidepad_cli.find_category(categories, raw_cat)
            if matched is not None:
                cat_tokens.add(matched["id"].lower())
                cat_tokens.add(matched["name"].lower())

        def _matches(item: dict[str, Any]) -> bool:
            if cat_tokens:
                ic = str(item.get("category") or item.get("lane") or "").strip().lower()
                if ic not in cat_tokens:
                    return False
            if search_q:
                hay = " ".join(
                    str(item.get(k, "")) for k in ("id", "code", "topic", "file", "displayName", "path")
                ).lower()
                if search_q not in hay:
                    return False
            return True

        out_decks = [d for d in decks if _matches(d)] if kind in ("all", "deck") else []
        out_pdfs = [p for p in pdfs if _matches(p)] if kind in ("all", "pdf") else []
        return {
            "ok": True,
            "mode": mode,
            "slidesDir": active_dir,
            "categories": categories,
            "decks": out_decks,
            "pdfs": out_pdfs,
            "counts": {"decks": len(out_decks), "pdfs": len(out_pdfs)},
        }

    def _tool_add(self, args: dict[str, Any]) -> dict[str, Any]:
        raw_path = str(args.get("path") or "").strip()
        if not raw_path:
            raise ToolExecutionError("Missing required parameter: path")

        files, err = slidepad_cli._expand_add_paths([raw_path])
        if err is not None:
            raise ToolExecutionError(err)

        raw_ans = str(args.get("answer_path") or "").strip()
        ans_path: Path | None = None
        if raw_ans:
            if len(files) > 1:
                raise ToolExecutionError("answer_path can only be used when adding a single file")
            ans_path = Path(raw_ans).expanduser().resolve()
            if not ans_path.is_file() or ans_path.suffix.lower() != ".pdf":
                raise ToolExecutionError(f"Invalid answer PDF: {ans_path}")

        category = str(args.get("category") or "").strip()
        copy_to_dir = _parse_bool(args.get("copy_to_dir"), default=False)
        should_open = _parse_bool(args.get("open"), default=False)
        code = str(args.get("code") or "").strip()
        topic = str(args.get("topic") or "").strip()
        query = str(args.get("query") or "").strip()

        results: list[dict[str, Any]] = []
        mode = "live"
        final_categories: list[dict[str, str]] = []
        opened_any = False

        for idx, src in enumerate(files):
            payload = {
                "path": str(src),
                "code": code if len(files) == 1 else "",
                "category": category,
                "lane": category,
                "topic": topic if len(files) == 1 else "",
                "answerPath": str(ans_path) if (ans_path and idx == 0) else "",
                "copyToDir": copy_to_dir,
                "open": should_open and idx == 0,
                "query": query,
            }
            try:
                res = self.client.request_json("POST", "/__slidepad__/api/library/add", payload)
                res["mode"] = "live"
                mode = "live"
                final_categories = res.get("categories") or final_categories
                if res.get("opened"):
                    opened_any = True
                results.append(res)
            except slidepad_cli.ServerUnreachableError:
                mode = "offline"
                item, cats = slidepad_cli.offline_add(
                    self.client.library_file,
                    self.client.slides_dir,
                    src,
                    code=code if len(files) == 1 else "",
                    category=category,
                    topic=topic if len(files) == 1 else "",
                    answer_path=ans_path if idx == 0 else None,
                    copy_to_dir=copy_to_dir,
                )
                final_categories = cats
                results.append(
                    {
                        "ok": True,
                        "mode": "offline",
                        "item": item,
                        "categories": cats,
                        "opened": False,
                    }
                )

        if len(results) == 1 and not Path(raw_path).expanduser().resolve().is_dir():
            return results[0]

        items = [r.get("item") for r in results if r.get("item")]
        return {
            "ok": True,
            "mode": mode,
            "count": len(items),
            "items": items,
            "categories": final_categories,
            "opened": opened_any,
        }

    def _tool_category(self, args: dict[str, Any]) -> dict[str, Any]:
        action = str(args.get("action") or "").strip().lower()
        if action not in ("list", "add", "rename", "remove", "reorder"):
            raise ToolExecutionError(f"Invalid category action: {action}")

        if action == "list":
            try:
                res = self.client.request_json("GET", "/__slidepad__/api/categories")
                return {"ok": True, "mode": "live", "categories": list(res.get("categories") or [])}
            except slidepad_cli.ServerUnreachableError:
                cats = slidepad_cli.load_library(self.client.library_file)["categories"]
                return {"ok": True, "mode": "offline", "categories": cats}

        if action == "add":
            name = str(args.get("name") or "").strip()
            if not name:
                raise ToolExecutionError("Missing required parameter 'name' for category action='add'")
            payload: dict[str, Any] = {"name": name}
            if args.get("id"):
                payload["id"] = str(args["id"]).strip()
            if args.get("color"):
                payload["color"] = str(args["color"]).strip()
            try:
                res = self.client.request_json("POST", "/__slidepad__/api/categories/add", payload)
                res["mode"] = "live"
                return res
            except slidepad_cli.ServerUnreachableError:
                cat, cats, created = slidepad_cli.offline_category_add(
                    self.client.library_file,
                    name,
                    cat_id=str(args.get("id") or ""),
                    color=str(args.get("color") or ""),
                )
                return {
                    "ok": True,
                    "mode": "offline",
                    "category": cat,
                    "categories": cats,
                    "created": created,
                }

        if action == "rename":
            target = str(args.get("target") or "").strip()
            new_name = str(args.get("name") or "").strip()
            new_color = str(args.get("color") or "").strip()
            if not target:
                raise ToolExecutionError("Missing required parameter 'target' for category action='rename'")
            if not new_name and not new_color:
                raise ToolExecutionError("Provide 'name' and/or 'color' for category action='rename'")
            payload = {"target": target, "name": new_name, "color": new_color}
            try:
                res = self.client.request_json("POST", "/__slidepad__/api/categories/rename", payload)
                res["mode"] = "live"
                return res
            except slidepad_cli.ServerUnreachableError:
                cat, cats, err = slidepad_cli.offline_category_rename(
                    self.client.library_file, target, name=new_name, color=new_color
                )
                if err is not None or cat is None:
                    raise ToolExecutionError(err or f"Category not found: {target}")
                return {"ok": True, "mode": "offline", "category": cat, "categories": cats}

        if action == "remove":
            target = str(args.get("target") or "").strip()
            if not target:
                raise ToolExecutionError("Missing required parameter 'target' for category action='remove'")
            try:
                res = self.client.request_json("POST", "/__slidepad__/api/categories/remove", {"target": target})
                res["mode"] = "live"
                return res
            except slidepad_cli.ServerUnreachableError:
                removed, cats = slidepad_cli.offline_category_remove(self.client.library_file, target)
                if removed is None:
                    raise ToolExecutionError(f"Category not found: {target}")
                return {"ok": True, "mode": "offline", "removed": removed, "categories": cats}

        # reorder
        raw_ids = args.get("ids")
        if not isinstance(raw_ids, list) or not raw_ids:
            raise ToolExecutionError("Missing required non-empty array 'ids' for category action='reorder'")
        ids = [str(x).strip() for x in raw_ids if str(x).strip()]
        if not ids:
            raise ToolExecutionError("Parameter 'ids' must contain at least one category ID or name")
        try:
            res = self.client.request_json("POST", "/__slidepad__/api/categories/reorder", {"ids": ids})
            res["mode"] = "live"
            return res
        except slidepad_cli.ServerUnreachableError:
            cats = slidepad_cli.offline_category_reorder(self.client.library_file, ids)
            return {"ok": True, "mode": "offline", "categories": cats}

    def _tool_assign(self, args: dict[str, Any]) -> dict[str, Any]:
        target = str(args.get("target") or "").strip()
        if not target:
            raise ToolExecutionError("Missing required parameter: target")
        category = str(args.get("category") or "").strip()
        if "/" in target or target.startswith("~"):
            p = Path(target).expanduser()
            if p.exists():
                target = str(p.resolve())
        try:
            res = self.client.request_json(
                "POST",
                "/__slidepad__/api/library/set_category",
                {"target": target, "category": category},
            )
            res["mode"] = "live"
            return res
        except slidepad_cli.ServerUnreachableError:
            off, cats = slidepad_cli.offline_set_category(
                self.client.library_file, self.client.slides_dir, target, category
            )
            if off is None:
                raise ToolExecutionError(f"Target not found: {target}")
            return {
                "ok": True,
                "mode": "offline",
                "file": off["file"],
                "category": off["category"],
                "categories": cats,
            }

    def _tool_open(self, args: dict[str, Any]) -> dict[str, Any]:
        target = str(args.get("target") or "").strip()
        if not target:
            raise ToolExecutionError("Missing required parameter: target")
        query = str(args.get("query") or "").strip()

        info = self.client.request_json("GET", "/__slidepad__/api/info")
        matched = slidepad_cli.fuzzy_match_item(target, info.get("decks") or [], info.get("pdfs") or [])
        if matched is None:
            raise ToolExecutionError(f"No deck or PDF matching '{target}'")

        res = self.client.request_json(
            "POST",
            "/__slidepad__/api/open",
            {"deck": matched["file"], "query": query},
        )
        out = dict(res)
        out["matched"] = matched
        return out

    def _tool_nav(self, args: dict[str, Any]) -> dict[str, Any]:
        action = str(args.get("action") or "").strip().lower()
        if action not in ("next", "prev", "up", "down", "goto"):
            raise ToolExecutionError(f"Invalid nav action: {action}")
        payload: dict[str, Any] = {"action": action}
        if action == "goto":
            raw_h = args.get("h")
            raw_page = args.get("page")
            if raw_h is None and raw_page is None:
                raise ToolExecutionError("nav action='goto' requires 'h' or 'page'")
            page_idx = _parse_strict_int(raw_page, "page") if raw_page is not None else None
            h_idx = _parse_strict_int(raw_h, "h") if raw_h is not None else page_idx
            assert h_idx is not None
            payload["h"] = h_idx
            payload["indexh"] = h_idx
            payload["page"] = page_idx if page_idx is not None else h_idx
            if args.get("v") is not None:
                v_idx = _parse_strict_int(args["v"], "v")
                payload["v"] = v_idx
                payload["indexv"] = v_idx
            if args.get("f") is not None:
                f_idx = _parse_strict_int(args["f"], "f")
                payload["f"] = f_idx
                payload["indexf"] = f_idx
        return self.client.request_json("POST", "/__slidepad__/api/nav", payload)

    def _tool_board(self, args: dict[str, Any]) -> dict[str, Any]:
        action = str(args.get("action") or "").strip().lower()
        payload: dict[str, Any] = {}
        raw_style = str(args.get("style") or "").strip().lower()
        mapped_bg = "white" if raw_style == "light" else raw_style

        if action == "on":
            payload["active"] = True
            if mapped_bg in ("grid", "white", "dark"):
                payload["bg"] = mapped_bg
        elif action == "off":
            payload["active"] = False
        elif action == "toggle":
            info = self.client.request_json("GET", "/__slidepad__/api/info")
            board_info = info.get("board")
            if isinstance(board_info, dict) and "active" in board_info:
                cur_active = _parse_bool(board_info.get("active"), default=False)
            else:
                cur_active = str(info.get("currentSlideKey") or "").startswith("board:")
            payload["active"] = not cur_active
        elif action == "style":
            if mapped_bg not in ("grid", "white", "dark"):
                raise ToolExecutionError("board action='style' requires style in 'grid', 'white'/'light', or 'dark'")
            payload["active"] = True
            payload["bg"] = mapped_bg
        elif action == "new_page":
            payload["active"] = True
            payload["addPage"] = True
        elif action == "goto_page":
            if args.get("page") is None:
                raise ToolExecutionError("board action='goto_page' requires 'page'")
            payload["active"] = True
            payload["pageIndex"] = _parse_strict_int(args["page"], "page")
        else:
            raise ToolExecutionError(f"Invalid board action: {action}")

        return self.client.request_json("POST", "/__slidepad__/api/board", payload)

    def _tool_curtain(self, args: dict[str, Any]) -> dict[str, Any]:
        action = str(args.get("action") or "").strip().lower()
        payload: dict[str, Any] = {}
        if action == "on":
            payload["enabled"] = True
            if args.get("fraction") is not None:
                payload["fraction"] = float(args["fraction"])
        elif action == "off":
            payload["enabled"] = False
        elif action == "toggle":
            info = self.client.request_json("GET", "/__slidepad__/api/info")
            curtain_info = info.get("curtain")
            if isinstance(curtain_info, dict) and "enabled" in curtain_info:
                cur_enabled = _parse_bool(curtain_info.get("enabled"), default=False)
            else:
                cur_enabled = False
            payload["enabled"] = not cur_enabled
        elif action == "set":
            if args.get("fraction") is None:
                raise ToolExecutionError("curtain action='set' requires 'fraction'")
            payload["enabled"] = True
            payload["fraction"] = float(args["fraction"])
        else:
            raise ToolExecutionError(f"Invalid curtain action: {action}")
        return self.client.request_json("POST", "/__slidepad__/api/curtain", payload)

    def _tool_zoom(self, args: dict[str, Any]) -> dict[str, Any]:
        if _parse_bool(args.get("reset"), default=False):
            payload: dict[str, Any] = {"reset": True, "scale": 1.0, "offsetX": 0.0, "offsetY": 0.0}
        else:
            payload = {}
            if args.get("scale") is not None:
                payload["scale"] = float(args["scale"])
            if args.get("x") is not None:
                payload["offsetX"] = float(args["x"])
            if args.get("y") is not None:
                payload["offsetY"] = float(args["y"])
            if not payload:
                raise ToolExecutionError("Provide 'reset': true or at least one of 'scale', 'x', 'y'")
        return self.client.request_json("POST", "/__slidepad__/api/viewport", payload)

    def _tool_blank(self, args: dict[str, Any]) -> dict[str, Any]:
        mode = str(args.get("mode") or "").strip().lower()
        if mode == "off":
            mode = "none"
        if mode not in ("black", "white", "none"):
            raise ToolExecutionError(f"Invalid blank mode '{mode}'; expected 'black', 'white', or 'none'")
        return self.client.request_json("POST", "/__slidepad__/api/blank", {"mode": mode})

    def _tool_timer(self, args: dict[str, Any]) -> dict[str, Any]:
        action = str(args.get("action") or "").strip().lower()
        if action not in ("start", "pause", "resume", "clear"):
            raise ToolExecutionError(f"Invalid timer action: {action}")
        payload: dict[str, Any] = {"action": action}
        if action == "start":
            if args.get("seconds") is None:
                raise ToolExecutionError("timer action='start' requires 'seconds'")
            secs = float(args["seconds"])
            if secs <= 0:
                raise ToolExecutionError("timer 'seconds' must be > 0")
            payload["seconds"] = secs
            if args.get("label"):
                payload["label"] = str(args["label"]).strip()
        return self.client.request_json("POST", "/__slidepad__/api/timer", payload)

    def _tool_inject(self, args: dict[str, Any]) -> dict[str, Any]:
        action = str(args.get("action") or "add").strip().lower()
        if action not in ("add", "update", "publish", "remove", "clear", "list"):
            raise ToolExecutionError(f"Invalid inject action: {action}")

        slide_key = str(args.get("slide_key") or "").strip()
        deck = str(args.get("deck") or "").strip()

        if action == "list":
            path = "/__slidepad__/api/cards"
            if slide_key:
                path += "?" + urllib.parse.urlencode({"slideKey": slide_key})
            return self.client.request_json("GET", path)

        payload: dict[str, Any] = {"action": action}
        if deck:
            payload["deck"] = deck

        if action == "clear":
            clear_all = _parse_bool(args.get("all"), default=False)
            payload["all"] = clear_all
            if clear_all:
                payload["slideKey"] = ""
            elif slide_key:
                payload["slideKey"] = slide_key
            return self.client.request_json("POST", "/__slidepad__/api/inject", payload)

        if slide_key:
            payload["slideKey"] = slide_key

        if action in ("publish", "remove"):
            cid = str(args.get("id") or "").strip()
            if not cid:
                raise ToolExecutionError(f"inject action='{action}' requires 'id'")
            payload["id"] = cid
            return self.client.request_json("POST", "/__slidepad__/api/inject", payload)

        if action == "update":
            cid = str(args.get("id") or "").strip()
            if not cid:
                raise ToolExecutionError("inject action='update' requires 'id'")
            payload["id"] = cid

        if action == "add":
            content = args.get("content")
            if not isinstance(content, str) or not content.strip():
                raise ToolExecutionError("inject action='add' requires non-empty 'content'")
            kind = str(args.get("kind") or "text").strip().lower()
            if kind not in ("latex", "text", "svg"):
                raise ToolExecutionError(f"Invalid card kind '{kind}'; expected 'latex', 'text', or 'svg'")
            payload["kind"] = kind
            payload["content"] = content
            preview = _parse_bool(args.get("preview"), default=False)
            payload["published"] = not preview
            if preview:
                payload["preview"] = True
        else:
            if args.get("kind"):
                kind = str(args["kind"]).strip().lower()
                if kind not in ("latex", "text", "svg"):
                    raise ToolExecutionError(f"Invalid card kind '{kind}'; expected 'latex', 'text', or 'svg'")
                payload["kind"] = kind
            if args.get("content") is not None:
                payload["content"] = str(args["content"])
            if "preview" in args and args["preview"] is not None:
                preview = _parse_bool(args["preview"], default=False)
                payload["published"] = not preview
                payload["preview"] = preview

        if args.get("title") is not None:
            payload["title"] = str(args["title"])
        if args.get("x") is not None:
            payload["x"] = float(args["x"])
        if args.get("y") is not None:
            payload["y"] = float(args["y"])
        if args.get("w") is not None:
            payload["w"] = float(args["w"])
        if args.get("theme") is not None:
            theme = str(args["theme"]).strip().lower()
            if theme not in ("light", "dark", "accent"):
                raise ToolExecutionError(f"Invalid theme '{theme}'; expected 'light', 'dark', or 'accent'")
            payload["theme"] = theme

        return self.client.request_json("POST", "/__slidepad__/api/inject", payload)

    def _tool_export_pdf(self, args: dict[str, Any]) -> dict[str, Any]:
        raw_out = str(args.get("output_path") or "").strip()
        overwrite = _parse_bool(args.get("overwrite"), default=False)
        all_pages = _parse_bool(args.get("all_pages"), default=False)
        include_unpublished = _parse_bool(args.get("include_unpublished"), default=False)

        if "\x00" in raw_out:
            raise ToolExecutionError("Invalid output_path")

        validated_out = ""
        if raw_out:
            cand = Path(raw_out).expanduser()
            if (cand.exists() and cand.is_dir()) or raw_out.endswith(os.sep) or raw_out.endswith("/"):
                safe_dir = _validate_mcp_export_dir(cand)
                validated_out = str(safe_dir) + os.sep
            else:
                safe_file = _validate_mcp_export_file(cand, overwrite=overwrite)
                validated_out = str(safe_file)

        return slidepad_cli.export_annotated_pdf(
            self.client.base_url(),
            output_path=validated_out,
            all_pages=all_pages,
            include_unpublished=include_unpublished,
            deck=str(args.get("deck") or ""),
            timeout=slidepad_cli.EXPORT_PDF_TIMEOUT,
            overwrite=overwrite,
            path_validator=lambda p: _validate_mcp_export_file(p, overwrite=overwrite),
            raw_requester=self.client.request_raw,
            json_requester=self.client.request_json,
        )

    # ---------- Resource Readers ----------

    def _read_resource(self, uri: str) -> dict[str, Any]:
        if uri == "slidepad://current_slide":
            try:
                info = self.client.request_json("GET", "/__slidepad__/api/info")
            except slidepad_cli.ServerUnreachableError:
                return {
                    "running": False,
                    "url": self.client.base_url(),
                    "error": "SlidePad server is not running",
                }
            cards_payload: dict[str, Any] = {}
            try:
                cards_payload = self.client.request_json("GET", "/__slidepad__/api/cards")
            except (slidepad_cli.APIError, slidepad_cli.ServerUnreachableError):
                cards_payload = {}

            return {
                "running": True,
                "url": self.client.base_url(),
                "currentDeck": info.get("currentDeck", ""),
                "currentQuery": info.get("currentQuery", ""),
                "currentSlide": info.get("currentSlide"),
                "currentSlideKey": info.get("currentSlideKey") or cards_payload.get("slideKey", ""),
                "cardsCount": info.get("cardsCount", len(cards_payload.get("cards") or [])),
                "cards": cards_payload.get("cards", []),
                "allCards": cards_payload.get("allCards", {}),
                "blank": info.get("blank"),
                "timer": info.get("timer"),
                "clients": info.get("clients"),
                "slidesDir": info.get("slidesDir", ""),
            }

        if uri == "slidepad://library":
            try:
                info = self.client.request_json("GET", "/__slidepad__/api/info")
                return {
                    "mode": "live",
                    "url": self.client.base_url(),
                    "slidesDir": info.get("slidesDir", ""),
                    "categories": info.get("categories") or [],
                    "decks": info.get("decks") or [],
                    "pdfs": info.get("pdfs") or [],
                    "hidden": info.get("hidden") or [],
                }
            except slidepad_cli.ServerUnreachableError:
                decks, pdfs, hidden, categories = slidepad_cli.offline_merged_items(
                    self.client.slides_dir, self.client.library_file
                )
                return {
                    "mode": "offline",
                    "slidesDir": str(self.client.slides_dir),
                    "libraryFile": str(self.client.library_file),
                    "categories": categories,
                    "decks": decks,
                    "pdfs": pdfs,
                    "hidden": hidden,
                }

        raise JSONRPCError(ERR_RESOURCE_NOT_FOUND, f"Resource not found: {uri}", {"uri": uri})

    # ---------- JSON-RPC Dispatch ----------

    def handle_message(self, msg: Any) -> dict[str, Any] | list[dict[str, Any]] | None:
        if isinstance(msg, list):
            if not msg:
                return self._error_response(None, ERR_INVALID_REQUEST, "Invalid Request: empty batch")
            responses: list[dict[str, Any]] = []
            for item in msg:
                resp = self._handle_single_message(item)
                if resp is not None:
                    responses.append(resp)
            return responses if responses else None
        return self._handle_single_message(msg)

    def _handle_single_message(self, msg: Any) -> dict[str, Any] | None:
        if not isinstance(msg, dict):
            return self._error_response(None, ERR_INVALID_REQUEST, "Request must be a JSON object")

        has_id = "id" in msg
        req_id = msg.get("id")
        safe_err_id = req_id if (has_id and isinstance(req_id, (str, int, type(None))) and not isinstance(req_id, bool)) else None

        if msg.get("jsonrpc") != "2.0":
            return self._error_response(
                safe_err_id,
                ERR_INVALID_REQUEST,
                "Invalid Request: 'jsonrpc' must be '2.0'",
            )

        method = msg.get("method")
        if not isinstance(method, str) or not method:
            if not has_id:
                return None
            return self._error_response(safe_err_id, ERR_INVALID_REQUEST, "Missing or invalid 'method'")

        params = msg.get("params")
        if params is None:
            params = {}
        elif not isinstance(params, dict):
            if not has_id:
                return None
            return self._error_response(safe_err_id, ERR_INVALID_PARAMS, "'params' must be an object")

        # Notifications (no id) never get a response
        if not has_id:
            if method in ("notifications/initialized", "notifications/cancelled"):
                return None
            return None

        try:
            result = self._dispatch(method, params)
            return {"jsonrpc": "2.0", "id": req_id, "result": result}
        except JSONRPCError as exc:
            return self._error_response(req_id, exc.code, exc.message, exc.data)
        except Exception as exc:  # pragma: no cover - defensive guard
            return self._error_response(req_id, ERR_INTERNAL, f"Internal error: {exc}")

    def _dispatch(self, method: str, params: dict[str, Any]) -> dict[str, Any]:
        if method == "initialize":
            req_ver = params.get("protocolVersion")
            proto = req_ver if req_ver in SUPPORTED_PROTOCOL_VERSIONS else DEFAULT_PROTOCOL_VERSION
            return {
                "protocolVersion": proto,
                "capabilities": {
                    "tools": {},
                    "resources": {},
                },
                "serverInfo": {
                    "name": SERVER_NAME,
                    "version": SERVER_VERSION,
                },
            }

        if method == "ping":
            return {}

        if method == "tools/list":
            return {"tools": TOOL_DEFINITIONS}

        if method == "tools/call":
            name = params.get("name")
            if not isinstance(name, str) or not name.strip():
                raise JSONRPCError(ERR_INVALID_PARAMS, "tools/call requires string 'name'")
            arguments = params.get("arguments")
            if arguments is None:
                arguments = {}
            elif not isinstance(arguments, dict):
                raise JSONRPCError(ERR_INVALID_PARAMS, "tools/call 'arguments' must be an object")

            handler = self._tool_handlers.get(name)
            if handler is None:
                raise JSONRPCError(ERR_INVALID_PARAMS, f"Unknown tool: {name}")

            try:
                data = handler(arguments)
                return {
                    "content": [
                        {
                            "type": "text",
                            "text": json.dumps(data, ensure_ascii=False, indent=2),
                        }
                    ],
                    "isError": False,
                }
            except (
                ToolExecutionError,
                slidepad_cli.APIError,
                slidepad_cli.ServerUnreachableError,
                slidepad_cli.RequestTimeoutError,
                ValueError,
                OSError,
            ) as exc:
                err_payload = {"ok": False, "error": str(exc)}
                return {
                    "content": [
                        {
                            "type": "text",
                            "text": json.dumps(err_payload, ensure_ascii=False, indent=2),
                        }
                    ],
                    "isError": True,
                }
            except Exception as exc:
                err_payload = {"ok": False, "error": f"Unexpected tool error: {exc}"}
                return {
                    "content": [
                        {
                            "type": "text",
                            "text": json.dumps(err_payload, ensure_ascii=False, indent=2),
                        }
                    ],
                    "isError": True,
                }

        if method == "resources/list":
            return {"resources": RESOURCE_DEFINITIONS}

        if method == "resources/read":
            uri = params.get("uri")
            if not isinstance(uri, str) or not uri.strip():
                raise JSONRPCError(ERR_INVALID_PARAMS, "resources/read requires string 'uri'")
            data = self._read_resource(uri.strip())
            return {
                "contents": [
                    {
                        "uri": uri.strip(),
                        "mimeType": "application/json",
                        "text": json.dumps(data, ensure_ascii=False, indent=2),
                    }
                ]
            }

        raise JSONRPCError(ERR_METHOD_NOT_FOUND, f"Method not found: {method}")

    @staticmethod
    def _error_response(
        req_id: Any,
        code: int,
        message: str,
        data: Any = None,
    ) -> dict[str, Any]:
        err: dict[str, Any] = {"code": code, "message": message}
        if data is not None:
            err["data"] = data
        return {"jsonrpc": "2.0", "id": req_id, "error": err}


def run_stdio_server(
    *,
    host: str = slidepad_cli.DEFAULT_HOST,
    port: int | None = None,
    library_file: Path | None = None,
    slides_dir: Path | None = None,
    stdin: TextIO | None = None,
    stdout: TextIO | None = None,
) -> int:
    """Run the newline-delimited JSON-RPC 2.0 MCP server loop over stdio."""
    in_stream = stdin if stdin is not None else sys.stdin
    out_stream = stdout if stdout is not None else sys.stdout

    client = SlidePadClient(
        host=host,
        port=port,
        library_file=library_file,
        slides_dir=slides_dir,
    )
    server = SlidePadMCPServer(client)

    def _emit(resp: dict[str, Any] | list[dict[str, Any]]) -> None:
        line = json.dumps(resp, ensure_ascii=False, separators=(",", ":"))
        out_stream.write(line + "\n")
        out_stream.flush()

    def _read_next_line() -> tuple[str | None, UnicodeDecodeError | None]:
        if isinstance(in_stream, (io.RawIOBase, io.BufferedIOBase)):
            raw_bytes = in_stream.readline()
            if not raw_bytes:
                return None, None
            try:
                return raw_bytes.decode("utf-8"), None
            except UnicodeDecodeError as exc:
                return "", exc
        raw_buf = getattr(in_stream, "buffer", None)
        if raw_buf is not None:
            raw_bytes = raw_buf.readline()
            if not raw_bytes:
                return None, None
            try:
                return raw_bytes.decode("utf-8"), None
            except UnicodeDecodeError as exc:
                return "", exc
        try:
            raw_text = in_stream.readline()
        except UnicodeDecodeError as exc:
            return "", exc
        if not raw_text:
            return None, None
        return raw_text, None

    while True:
        raw_line, decode_err = _read_next_line()
        if decode_err is not None:
            _emit(server._error_response(None, ERR_PARSE, f"Invalid UTF-8 input: {decode_err}"))
            continue
        if raw_line is None:
            break
        line = raw_line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError as exc:
            _emit(server._error_response(None, ERR_PARSE, f"Parse error: {exc}"))
            continue
        resp = server.handle_message(msg)
        if resp is not None:
            _emit(resp)

    return 0


if __name__ == "__main__":
    sys.exit(run_stdio_server())
