# SlidePad CLI & REST Reference

`cli.py` is a zero-dependency (pure Python 3 stdlib) command-line tool for managing the SlidePad virtual library, custom categories, and live presentations across Mac Stage, Mac Dashboard, and iPad — built for both humans and AI agents.

## Quick Setup

Run directly:

```bash
/path/to/SlidePad/slidepad/cli.py status
```

Or add an alias / symlink to your `PATH`:

```bash
ln -sf /path/to/SlidePad/slidepad/cli.py /usr/local/bin/slidepad
```

## Global Flags

Global flags can be placed either **before** or **after** any subcommand:

| Flag | Default / Env | Description |
| --- | --- | --- |
| `--host HOST` | `127.0.0.1` (`SLIDEPAD_HOST`) | SlidePad server host |
| `--port PORT` | Auto-discover `8765`–`8784` on localhost (`SLIDEPAD_PORT` overrides) | SlidePad server port |
| `--json` | `false` | Output clean machine-readable JSON to stdout |
| `--library-file PATH` | `~/Library/Application Support/SlidePad/library.json` (`SLIDEPAD_LIBRARY_FILE`) | Virtual library manifest path (offline fallback) |
| `--dir PATH` | `~/Library/Application Support/SlidePad/Slides` (`SLIDEPAD_DIR`) | Managed slides directory (created automatically when used as default) |

### Auto-Port Discovery

When neither `--port` nor `SLIDEPAD_PORT` is explicitly set and `--host` is `127.0.0.1`, `localhost`, or `::1`, `slidepad` automatically probes ports `8765` through `8784` via `GET /__slidepad__/api/info` (bypassing system HTTP/PAC proxies with a fast `0.4s` per-port timeout) and selects the first port returning a valid SlidePad server payload (`"slidesDir"` present).

- If port `8765` is occupied by an unrelated server and `SlidePad Mac` started on `8766+`, the CLI and MCP server attach automatically without manual port flags.
- If no local SlidePad server is running, it falls back cleanly to `8765` so offline `library.json` commands continue working seamlessly.
- In long-lived `slidepad mcp` sessions, if a call loses connection or encounters an unexpected non-SlidePad HTTP `404` on the cached port after `SlidePad Mac` restarts on a new port, the server automatically re-probes `8765`–`8784` and retries.

---

## Subcommands

### `status`
Inspect server health, active slides directory, LAN Pad URL, connected Stage/iPad counts, category count, and currently active deck & slide.

```bash
slidepad status
slidepad status --json
```

### `list`
List all HTML slide decks and PDFs (merges the active slides directory + externally added files, applying `categoryOverrides` and excluding hidden items). Falls back cleanly to offline mode if the server is stopped.

```bash
slidepad list
slidepad list --type decks --category 数学
slidepad list -c math --search Calculus --json
slidepad list --type pdfs --added-only --json
```

Options:
- `--type all|decks|pdfs`: Filter item type
- `-c, --category ID_OR_NAME` (alias `--lane`): Filter by category ID or display name
- `--search TEXT`: Case-insensitive substring filter
- `--added-only`: Only show externally added files

### `add <path1> [path2...]`
Add one or more external `.html`, `.htm`, or `.pdf` files — or a folder of them — without modifying or copying the originals (unless `--copy` is passed). Works **live** (broadcasting `library_updated` to Mac & iPad in <0.2s) and **offline** (writing `library.json` directly).

When `--category` / `-c` is set to a name that does not exist yet (including CJK names like `"数学"` or `"物理"`), SlidePad **automatically creates the category** with a clean ID and palette color in one step. When omitted, externally added files default to uncategorized (`""`, visible under `"全部"`).

```bash
slidepad add /path/to/calculus_01.html --category "数学" --code M01 --topic "Limits & Continuity" --open
slidepad add /path/to/quiz.pdf --answer /path/to/quiz_answers.pdf -c "物理" --topic "Mock Paper 1"
slidepad add /path/to/deck1.html /path/to/deck2.html -c "英语演讲"
slidepad add /path/to/folder_of_slides/ -c "生物" --json
```

Options:
- `-c, --category ID_OR_NAME` (alias `--lane`): Target category ID or name (auto-creates if new; defaults to uncategorized `""`)
- `--code CODE`: Lesson badge (single file)
- `--topic TOPIC`: Display title (single file)
- `--answer PDF_PATH`: Paired teacher answer PDF (single file; auto-detects `<stem>_ANSWERS.pdf` in same folder if omitted)
- `--copy`: Copy file(s) into the active slides directory instead of linking via `@ext/...`
- `--open`: Immediately open on Mac Stage + iPad
- `--aud ig|al`: Audience track query (`aud=ig` or `aud=al`) when opening `_Both` decks

### `category` (alias `cat`)
Manage custom categories shown across Mac, iPad, and web consoles. Works **live** and **offline**.

```bash
# List categories
slidepad category list --json

# Create a category (ASCII slug or deterministic cat_<6hex> ID for CJK names)
slidepad category add "数学" --color "#17B3A3"
slidepad category add "Physics" --id phys --color "#6366F1"

# Rename and/or recolor (match by ID or name)
slidepad category rename phys "物理 · Mechanics" --color "#F2B53C"
slidepad category rename "数学" --color "#10B981"

# Reorder categories (unlisted categories stay at the end)
slidepad category reorder phys "数学"

# Remove a category (NEVER deletes any slides or files — items become uncategorized)
slidepad category remove phys
```

Default auto-assigned palette when `--color` is omitted:
`#17B3A3`, `#F2B53C`, `#6366F1`, `#F0655B`, `#10B981`, `#EC4899`, `#0EA5E9`, `#8B5CF6`.

### `assign` (aliases `categorize`, `move`)
Move an existing deck or PDF into a category (auto-creating the category if new), or remove its category assignment with `--clear`. Works **live** and **offline**.

```bash
slidepad assign M01 "物理"
slidepad assign ext_a1b2c3d4 "数学" --json
slidepad assign ext_a1b2c3d4 --clear
```

### `clear-library`
Reset the SlidePad virtual library to a clean slate: clears `added`, `hidden`, and `categoryOverrides`, resets the active directory to the empty managed folder `~/Library/Application Support/SlidePad/Slides`, and clears the active deck. **NEVER deletes any user files on disk.**

```bash
# Clear items while keeping custom categories
slidepad clear-library

# Clear items AND custom categories
slidepad clear-library --with-categories --json
```

### `remove [<target> | --all]`
Remove an externally added entry from `library.json["added"]`, hide a `slides_dir` file via `library.json["hidden"]`, or pass `--all` to clear the entire library (equivalent to `clear-library`). Original files on disk are **never** touched unless `--delete` is explicitly passed for a single target (`--delete` is blocked with `--all`). Works live and offline.

```bash
slidepad remove ext_a1b2c3d4
slidepad remove M01
slidepad remove --all
slidepad remove --all --with-categories --json
```

### `restore [<target> | --all]`
Unhide previously hidden `slides_dir` files (live or offline).

```bash
slidepad restore lesson_01.html
slidepad restore --all
```

### `open <target>`
Fuzzy-match by `@ext` ID, filename, lesson code, or topic keyword and open simultaneously on Mac Stage + iPad.

```bash
slidepad open M01
slidepad open Calculus
slidepad open ext_a1b2c3d4 --json
```

### `nav <next|prev|up|down|goto> [h] [v] [f] [--page N]`
Navigate HTML slides or PDF pages remotely across Stage and iPad.

```bash
slidepad nav next
slidepad nav prev
slidepad nav down
slidepad nav up
slidepad nav goto 3          # HTML slide h=3, v=0 (or 0-based PDF page 3)
slidepad nav goto 3 1 2      # HTML slide h=3, v=1, fragment=2
slidepad nav goto --page 4   # Jump directly to 0-based PDF page 4 (page 5)
```

### `clear`
Clear all slide annotations, scratchpad pages, and viewport zoom on the active deck.

```bash
slidepad clear
```

### `board <show|hide|grid|white|dark|add-page>`
Control the synchronized multi-page scratchpad whiteboard.

```bash
slidepad board show
slidepad board dark
slidepad board add-page
slidepad board hide
```

### `curtain <show|hide|0.55>`
Toggle or position the synchronized answer curtain (`0.08`–`0.88` or percentage like `60%`).

```bash
slidepad curtain show
slidepad curtain 0.55
slidepad curtain 40%
slidepad curtain hide
```

### `zoom <reset | SCALE [OX OY]>`
Control synchronized viewport zoom (`1.0`–`4.0`) and pan offset (`offsetX`, `offsetY`).

```bash
slidepad zoom 2.0
slidepad zoom 2.5 -0.15 0.1
slidepad zoom reset
```

### `blank <black|white|off|none|toggle>`
Synchronously cover the Stage and iPad screens with a clean black (`#070A16`) or white (`#FBFCFE`) screen to pause the presentation, or restore normal display.

```bash
slidepad blank black
slidepad blank white
slidepad blank toggle
slidepad blank off --json
```

### `timer <duration|pause|resume|clear>`
Control the synchronized classroom countdown timer visible across Stage (even while blanked) and iPad. Accepts durations like `5m`, `90s`, `1m30s`, `1:30`, `1:02:30`, or plain seconds.

```bash
slidepad timer 5m --label "小组讨论"
slidepad timer 90s --label "随堂测" --json
slidepad timer 1:30
slidepad timer pause
slidepad timer resume
slidepad timer clear
```

### `inject`
Inject and manage real-time AI floating cards (KaTeX LaTeX, Markdown+math text, or sanitized SVG) directly on the active slide, PDF page, or whiteboard. Cards are session-only and pixel-locked to the stage canvas.

Use `--preview` (or `--teacher-only`) to send `published: false`, keeping the card privately in the iPad teacher preview until the teacher taps **Publish** (or you run `slidepad inject publish <card_id>`).

```bash
# Inject a live KaTeX formula card
slidepad inject --latex "\int_0^\infty e^{-x^2}\,dx = \frac{\sqrt{\pi}}{2}" \
  --title "Gaussian Integral" --x 0.56 --y 0.14 --w 0.38 --theme accent

# Stage a Markdown+math card in iPad teacher preview only (not shown on Stage yet)
slidepad inject --text "**Hint:** Apply integration by parts with $u = \ln x$." \
  --title "Teacher Hint" --theme dark --preview --json

# Inject an SVG diagram from file
slidepad inject --svg-file ./force_diagram.svg --title "Free-Body Diagram" --w 0.42

# Pipe Markdown or LaTeX from stdin
echo '$$\nabla \times \mathbf{E} = -\frac{\partial \mathbf{B}}{\partial t}$$' | slidepad inject --stdin --kind text

# Inspect, publish, update, remove, or clear cards
slidepad inject list --json
slidepad inject publish card_a1b2c3d4
slidepad inject remove card_a1b2c3d4
slidepad inject clear           # clear current slide only (sends all=false)
slidepad inject clear --all     # clear all cards across every slide in active deck
```

Options:
- Content input (choose one): `--latex EXPR`, `--text MARKDOWN`, `--svg XML`, `--svg-file PATH`, `--stdin` (with optional `--kind latex|text|svg`), or positional plain text
- `--title TEXT`: Optional card header title
- `--x FLOAT`, `--y FLOAT`: Normalized card placement (`0.02`–`0.85`)
- `--w FLOAT`: Normalized card width (`0.18`–`0.90`)
- `--theme light|dark|accent`: Card visual style
- `--preview` / `--teacher-only`: Stage card privately on iPad teacher preview (`published: false`)
- `--slide SLIDE_KEY` (alias `--slide-key`): Override target slide key (e.g. `0-0`, `pdf:page-2`, `board:0`)
- `--all`: With `inject clear`, clear cards across every slide in the active deck (when omitted, `inject clear` passes `all: false` and clears only the current slide)

### `export`
Export the active deck's annotated pages (vector ink strokes, diagrams, whiteboard pages, and AI cards) to a crisp multi-page vector PDF via the running SlidePad server (HTTP timeout: `120s`).

```bash
# Export annotated pages to ~/Desktop/<deck>-notes-YYYYMMDD-HHMM.pdf
slidepad export --pdf

# Export to a specific path (either --pdf PATH or -o PATH)
slidepad export --pdf ~/Desktop/lecture03_notes.pdf
slidepad export -o ./out.pdf --all-pages --include-unpublished --json
```

Options:
- `--pdf [OUTPUT_PATH]`: Export annotated PDF (optional path directly after `--pdf`)
- `-o, --output PATH`: Explicit output file path or destination directory
- `--all-pages`: For PDF decks, include all pages (not just pages with annotations)
- `--include-unpublished`: Include unpublished `--preview` AI cards in the exported PDF
- `--json`: Emit `{"ok": true, "path": "...", "pages": N, "bytes": M}`

### `mcp`
Run the zero-dependency (pure Python 3 stdlib) **Model Context Protocol (MCP)** server over stdio (newline-delimited JSON-RPC 2.0). Works cleanly through `/usr/local/bin/slidepad` or `~/.local/bin/slidepad` symlinks and automatically discovers (and re-probes on restart) the running local SlidePad port (`8765`–`8784`).

```bash
slidepad mcp
```

#### Ready-to-Copy MCP Client Configuration

Add this to your MCP client config (Claude Desktop `claude_desktop_config.json`, Cursor `.cursor/mcp.json`, Antigravity, or Codex):

```json
{
  "mcpServers": {
    "slidepad": {
      "command": "slidepad",
      "args": ["mcp"]
    }
  }
}
```

Or invoke via absolute path without relying on `PATH`:

```json
{
  "mcpServers": {
    "slidepad": {
      "command": "python3",
      "args": ["/path/to/SlidePad/slidepad/cli.py", "mcp"]
    }
  }
}
```

#### Exposed MCP Tools (14)

| Tool | Purpose |
| --- | --- |
| `slidepad_status` | Live server status, active deck/slideKey, clients, cards count, blank & timer (offline fallback) |
| `slidepad_list` | List decks/PDFs with `category`, `kind` (`all\|deck\|pdf`), and `search` filters (live/offline) |
| `slidepad_add` | Add `.html`/`.htm`/`.pdf` or folder (`path`, `category`, `answer_path`, `copy_to_dir`, `open`) |
| `slidepad_category` | Manage categories (`action`: `list\|add\|rename\|remove\|reorder`, `name`, `target`, `color`, `ids`) |
| `slidepad_assign` | Assign deck/PDF to a category or uncategorize (`target`, `category`) |
| `slidepad_open` | Fuzzy-match and open a deck/PDF on Stage + iPad (`target`, `query`) |
| `slidepad_nav` | Remote navigation (`action`: `next\|prev\|up\|down\|goto`, `h`, `v`, `page`) |
| `slidepad_board` | Whiteboard control (`action`: `on\|off\|toggle\|style\|new_page\|goto_page`, `style`, `page`) |
| `slidepad_curtain` | Answer curtain (`action`: `on\|off\|toggle\|set`, `fraction`) |
| `slidepad_zoom` | Viewport zoom/pan (`scale`, `x`, `y`, `reset`) |
| `slidepad_blank` | Blank screen (`mode`: `black\|white\|none`) |
| `slidepad_timer` | Classroom countdown timer (`action`: `start\|pause\|resume\|clear`, `seconds`, `label`) |
| `slidepad_inject` | Real-time AI cards (`action`: `add\|update\|publish\|remove\|clear\|list`, `kind`, `content`, `title`, `x` `0.02..0.85`, `y` `0.02..0.85`, `w` `0.18..0.90`, `theme`, `preview`, `id`, `slide_key`, `all` — `clear` defaults to `all: false`, current slide only) |
| `slidepad_export_pdf` | Export annotated vector PDF to disk (`output_path`, `overwrite` default `false`, `all_pages`, `include_unpublished`, `deck`). Requires `.pdf` target inside safe directories (`~/Desktop`, `~/Documents`, `~/Downloads`, `/tmp`, or current working directory); rejects hidden dotfiles/config paths and refuses to overwrite existing files unless `overwrite: true` |

#### Exposed MCP Resources (2)

| URI | MIME Type | Description |
| --- | --- | --- |
| `slidepad://current_slide` | `application/json` | Live snapshot combining `/__slidepad__/api/info` and `/__slidepad__/api/cards` |
| `slidepad://library` | `application/json` | Categories, decks, and PDFs (with offline `library.json` fallback when stopped) |

### `dir [NEW_DIR]`
Print the active slides directory, or hot-switch the running server to another directory.

```bash
slidepad dir
slidepad dir ~/Documents/MyLessons
```

---

## AI Agent Workflow Examples

### Start clean, build a custom-categorized curriculum, and present immediately
```bash
# 1. Start from a clean slate (never touches original files on disk)
slidepad clear-library --with-categories --json

# 2. Add a newly generated deck into a brand-new CJK category in 1 command
slidepad add /tmp/derivatives_intro.html \
  --category "微积分" --code CALC01 --topic "Derivatives & Tangent Lines" \
  --open --json

# 3. Create another category with a chosen color & move/add a practice PDF
slidepad category add "线性代数" --color "#6366F1" --json
slidepad add /tmp/matrix_quiz.pdf --answer /tmp/matrix_quiz_ANSWERS.pdf \
  --category "线性代数" --code LA01 --topic "Matrix Eigenvalues" --json

# 4. Reorganize an existing item between categories or uncategorize it
slidepad assign CALC01 "线性代数" --json
slidepad assign CALC01 --clear --json

# 5. List only decks in a specific category (matches by name or ID)
slidepad list --category "线性代数" --json
```

### Step through slides live during a demo
```bash
slidepad nav goto 0 0 --json
slidepad nav next --json
slidepad zoom 1.8 --json
slidepad zoom reset --json
```

---

## HTTP REST API Summary

All library and category mutations broadcast `{"type": "library_updated"}` over WebSocket to all connected Mac, iPad, and web clients.

| Method | Endpoint | Body / Purpose |
| --- | --- | --- |
| `GET` | `/__slidepad__/api/info` | Server info, `categories`, merged `decks` & `pdfs` (each with `category` & `lane`), `hidden`, `currentSlide` |
| `GET` | `/__slidepad__/api/categories` | Returns `{"ok": true, "categories": [...]}` |
| `POST` | `/__slidepad__/api/categories/add` | `{"name", "id"?, "color"?}` — adds or returns existing category |
| `POST` | `/__slidepad__/api/categories/rename` | `{"target", "name"?, "color"?}` — renames/recolors matched category |
| `POST` | `/__slidepad__/api/categories/remove` | `{"target"}` — removes category & clears item assignments (never deletes slides) |
| `POST` | `/__slidepad__/api/categories/reorder` | `{"ids": [...]}` — reorders categories (preserves unlisted at end) |
| `POST` | `/__slidepad__/api/library/add` | `{"path", "category"?, "lane"?, "code"?, "topic"?, "answerPath"?, "copyToDir"?, "open"?, "query"?}` |
| `POST` | `/__slidepad__/api/library/set_category` | `{"target", "category"}` — assigns category (`""` to uncategorize; auto-creates unknown category) |
| `POST` | `/__slidepad__/api/library/remove` | `{"target", "deleteFile": false}` |
| `POST` | `/__slidepad__/api/library/restore` | `{"target", "all": false}` |
| `POST` | `/__slidepad__/api/library/clear` | `{"clearCategories"?: false}` — clears virtual library & resets to empty default dir (never deletes disk files) |
| `POST` | `/__slidepad__/api/open` | `{"deck": "...", "query": ""}` |
| `POST` | `/__slidepad__/api/clear_deck` | `{"deck": ""}` |
| `POST` | `/__slidepad__/api/nav` | `{"action": "next\|prev\|up\|down\|goto", "h", "indexh", "page", "indexv", "indexf"}` |
| `POST` | `/__slidepad__/api/board` | `{"active", "bg", "pageIndex", "addPage"}` |
| `POST` | `/__slidepad__/api/curtain` | `{"enabled", "fraction"}` |
| `POST` | `/__slidepad__/api/viewport` | `{"scale", "offsetX", "offsetY", "reset"}` |
| `POST` | `/__slidepad__/api/blank` | `{"mode": "none\|black\|white\|toggle", "deck"?}` — toggles synchronized black/white screen |
| `POST` | `/__slidepad__/api/timer` | `{"action": "start\|pause\|resume\|clear\|stop", "seconds"?, "label"?, "deck"?}` — controls classroom countdown timer |
| `GET` | `/__slidepad__/api/cards` | Optional `?slideKey=...` — returns active slide & deck AI cards (`published` only on plain LAN) |
| `POST` | `/__slidepad__/api/inject` | `{"action": "add\|update\|publish\|remove\|clear\|list", ...}` — injects/manages AI cards (loopback/P2P only) |
| `POST` | `/__slidepad__/api/export_pdf` | `{"scope": "annotated\|all", "includeUnpublishedCards"?: false}` — returns vector `application/pdf` with `X-SlidePad-Page-Count` header |
| `POST` | `/__slidepad__/api/dir` | `{"dir": "/abs/path"}` |
