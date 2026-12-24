#!/usr/bin/env python3
"""Zero-dependency MCP (Model Context Protocol) server for controlling live Emacs.

Bridges Neon (Antigravity) and Claude Code to a running Emacs instance via
`emacsclient --eval` and the `lisp/neon-bridge.el` API.  Speaks JSON-RPC 2.0
over stdio.
"""

from __future__ import annotations

import atexit
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from typing import Any

SERVER_INFO = {
    "name": "emacs-neon",
    "version": "0.4.1",
}

PROTOCOL_VERSION = "2025-03-26"

SERVER_INSTRUCTIONS = (
    "Live control bridge to the user's running Emacs session (Neon config). "
    "Call emacs_register_session early with a concise 2-5 word topic label so "
    "the user can identify and target this terminal session in Emacs's *neon* "
    "sidebar when multiple Neon/Claude sessions are open. Use emacs_wait_event "
    "on-demand (e.g. after emacs_start_review or when asked to listen) to "
    "receive right-click Ask Neon requests and Code Review submissions without "
    "copy/paste; it emits MCP notifications/progress keepalives while waiting. "
    "Use emacs_state and emacs_diagnostics to inspect the editor; "
    "emacs_show_file, emacs_annotate, emacs_start_walkthrough, "
    "emacs_show_diagram, emacs_show_buffer, and emacs_show_magit to guide the "
    "user visually; emacs_start_review, emacs_review_feedback, and "
    "emacs_resolve_review_comments for commit-by-commit code reviews; "
    "emacs_julia_eval and emacs_run_compile for REPL/tests; and emacs_eval for "
    "arbitrary Elisp."
)

SESSION_DIR = f"/tmp/neon-emacs-{os.getuid()}"
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
WATCH_SCRIPT = os.path.join(SCRIPT_DIR, "emacs-watch-events.py")

SESSION_STATE: dict[str, Any] = {
    "session_id": f"agent-{os.getpid()}",
    "client": "Agent",
    "pid": os.getpid(),
    "ppid": os.getppid(),
    "cwd": os.getcwd(),
    "repo": os.path.basename(os.getcwd()) or "workspace",
    "branch": None,
    "tty": None,
    "label": None,
    "listening": False,
    "started_at": time.time(),
    "updated_at": time.time(),
}
_SESSION_REGISTERED = False


def _detect_git_info(cwd: str) -> tuple[str, str | None]:
    repo = os.path.basename(cwd.rstrip(os.sep)) or "workspace"
    branch: str | None = None
    try:
        top = subprocess.run(
            ["git", "-C", cwd, "rev-parse", "--show-toplevel"],
            capture_output=True,
            text=True,
            timeout=2,
            check=False,
        )
        if top.returncode == 0 and top.stdout.strip():
            repo = os.path.basename(top.stdout.strip())
        br = subprocess.run(
            ["git", "-C", cwd, "rev-parse", "--abbrev-ref", "HEAD"],
            capture_output=True,
            text=True,
            timeout=2,
            check=False,
        )
        if br.returncode == 0 and br.stdout.strip():
            branch = br.stdout.strip()
    except Exception:  # noqa: BLE001
        pass
    return repo, branch


def _detect_ancestor_tty() -> str | None:
    """Walk ancestor PIDs to find the controlling terminal name (e.g. pts/4)."""
    pid = os.getppid()
    for _ in range(8):
        if pid <= 1:
            break
        try:
            proc = subprocess.run(
                ["ps", "-o", "ppid=,tty=", "-p", str(pid)],
                capture_output=True,
                text=True,
                timeout=1,
                check=False,
            )
            parts = proc.stdout.strip().split()
            if len(parts) >= 2:
                ppid = int(parts[0])
                tty = parts[1]
                if tty not in ("?", "??", "-"):
                    return tty
                pid = ppid
                continue
        except Exception:  # noqa: BLE001
            break
        break
    return None


def _session_file(session_id: str | None = None) -> str:
    sid = session_id or SESSION_STATE["session_id"]
    return os.path.join(SESSION_DIR, f"{sid}.json")


def _inbox_file(session_id: str | None = None) -> str:
    sid = session_id or SESSION_STATE["session_id"]
    return os.path.join(SESSION_DIR, f"{sid}.inbox.jsonl")


def _ensure_session_dir() -> None:
    os.makedirs(SESSION_DIR, mode=0o700, exist_ok=True)


def _write_session_state(notify_emacs: bool = True) -> None:
    try:
        _ensure_session_dir()
        SESSION_STATE["updated_at"] = time.time()
        dst = _session_file()
        fd, tmp = tempfile.mkstemp(dir=SESSION_DIR, prefix=".sess-", suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(SESSION_STATE, f, separators=(",", ":"))
                f.write("\n")
            os.replace(tmp, dst)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)
        if notify_emacs:
            run_emacsclient("(when (fboundp 'neon--refresh-sessions) (neon--refresh-sessions))", timeout=2)
    except Exception:  # noqa: BLE001
        pass


def _cleanup_session() -> None:
    if not _SESSION_REGISTERED:
        return
    for path in (_session_file(), _inbox_file()):
        try:
            if os.path.exists(path):
                os.unlink(path)
        except OSError:
            pass
    try:
        run_emacsclient("(when (fboundp 'neon--refresh-sessions) (neon--refresh-sessions))", timeout=1)
    except Exception:  # noqa: BLE001
        pass


def _init_session(client_info: dict[str, Any] | None) -> None:
    global _SESSION_REGISTERED
    raw_name = str((client_info or {}).get("name") or "").strip()
    lower = raw_name.lower()
    if "claude" in lower:
        client, slug = "Claude", "claude"
    elif any(tok in lower for tok in ("antigravity", "gemini", "neon", "agy")):
        client, slug = "Neon", "neon"
    elif raw_name:
        client = raw_name
        slug = "".join(ch if ch.isalnum() else "-" for ch in lower).strip("-") or "agent"
    else:
        client, slug = "Agent", "agent"

    cwd = os.getcwd()
    repo, branch = _detect_git_info(cwd)
    SESSION_STATE.update(
        {
            "session_id": f"{slug}-{os.getpid()}",
            "client": client,
            "cwd": cwd,
            "repo": repo,
            "branch": branch,
            "tty": _detect_ancestor_tty(),
            "listening": False,
        }
    )
    _SESSION_REGISTERED = True
    _write_session_state(notify_emacs=True)


def _pop_inbox_event(session_id: str | None = None) -> dict[str, Any] | None:
    """Atomically pop the oldest JSON event from this session's inbox, or None."""
    path = _inbox_file(session_id)
    if not os.path.exists(path):
        return None
    try:
        with open(path, "r+", encoding="utf-8") as f:
            lines = [ln.strip() for ln in f if ln.strip()]
            if not lines:
                return None
            first = lines[0]
            rest = lines[1:]
            f.seek(0)
            f.truncate()
            if rest:
                f.write("\n".join(rest) + "\n")
            f.flush()
        return json.loads(first)
    except Exception:  # noqa: BLE001
        return None


atexit.register(_cleanup_session)
for _sig in (signal.SIGTERM, signal.SIGHUP):
    try:
        signal.signal(_sig, lambda *_: sys.exit(0))
    except Exception:  # noqa: BLE001
        pass


def elisp_str(value: str | None) -> str:
    """Encode a Python string (or None) as an Emacs Lisp literal."""
    if value is None:
        return "nil"
    escaped = (
        value.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
        .replace("\r", "\\r")
        .replace("\t", "\\t")
    )
    return f'"{escaped}"'


def elisp_bool(value: bool | None) -> str:
    return "t" if value else "nil"


def elisp_int(value: int | None) -> str:
    return "nil" if value is None else str(int(value))


def decode_elisp_string(raw: str) -> str:
    """Decode a `prin1`-formatted Emacs Lisp string from emacsclient stdout."""
    text = raw.strip()
    if len(text) >= 2 and text[0] == '"' and text[-1] == '"':
        try:
            decoded = json.loads(text)
            if isinstance(decoded, str):
                return decoded
        except json.JSONDecodeError:
            pass
        # Fallback Elisp escape decoder
        out: list[str] = []
        i = 1
        end = len(text) - 1
        escapes = {"n": "\n", "r": "\r", "t": "\t", '"': '"', "\\": "\\"}
        while i < end:
            ch = text[i]
            if ch == "\\" and i + 1 < end:
                nxt = text[i + 1]
                out.append(escapes.get(nxt, nxt))
                i += 2
            else:
                out.append(ch)
                i += 1
        return "".join(out)
    return text


def find_emacsclient() -> str:
    """Locate emacsclient on PATH or common macOS/Linux installation paths."""
    found = shutil.which("emacsclient")
    if found:
        return found
    for candidate in (
        "/opt/homebrew/bin/emacsclient",
        "/usr/local/bin/emacsclient",
        "/Applications/Emacs.app/Contents/MacOS/bin/emacsclient",
        "/usr/bin/emacsclient",
    ):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return "emacsclient"


def run_emacsclient(elisp_expr: str, timeout: int = 20) -> tuple[bool, str]:
    """Execute ELISP_EXPR in the live Emacs server via emacsclient."""
    cmd = [find_emacsclient(), "--eval", elisp_expr]
    socket_name = os.environ.get("EMACS_SOCKET_NAME")
    server_file = os.environ.get("EMACS_SERVER_FILE")
    if socket_name:
        cmd[1:1] = ["-s", socket_name]
    elif server_file:
        cmd[1:1] = ["-f", server_file]

    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except FileNotFoundError:
        return False, "emacsclient executable not found on PATH."
    except subprocess.TimeoutExpired:
        return False, f"emacsclient timed out after {timeout}s."

    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout).strip()
        if "can't find socket" in err or "No such file" in err:
            return (
                False,
                f"Emacs server is not running ({err}). Start Emacs or run M-x neon-ensure-server.",
            )
        return False, f"emacsclient error (exit {proc.returncode}): {err}"

    return True, decode_elisp_string(proc.stdout)


TOOLS: list[dict[str, Any]] = [
    {
        "name": "emacs_register_session",
        "description": (
            "Set a short human-readable topic label (2-5 words) and optional repo path "
            "for this MCP client session in Emacs's *neon* sidebar so the user can tell "
            "multiple Neon/Claude terminals apart and route right-click Explain or Code "
            "Review actions directly to this session. Also returns `watch_cmd` for "
            "background reactive listening."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "label": {
                    "type": "string",
                    "description": "Concise 2-5 word topic describing this conversation (e.g. 'MPI comm lowering').",
                },
                "repo": {
                    "type": "string",
                    "description": "Optional workspace/repo path if different from server cwd.",
                },
            },
            "required": ["label"],
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_wait_event",
        "description": (
            "Mark this session as actively listening (green dot in Emacs *neon* sidebar) "
            "and wait for the next event routed to this session from Emacs (right-click "
            "Ask Neon or Code Review Submit). Emits MCP notifications/progress keepalives "
            "while waiting to prevent idle timeouts. Use on-demand during active review "
            "or Q&A so idle sessions do not look busy."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "timeout": {
                    "type": "integer",
                    "description": "Max seconds to wait before returning timed_out=true (default 120, max 1800).",
                },
                "keepalive_interval": {
                    "type": "integer",
                    "description": "Seconds between MCP progress keepalive notifications (default 15).",
                },
                "label": {
                    "type": "string",
                    "description": "Optional 2-5 word topic label to update while listening.",
                },
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_state",
        "description": (
            "Inspect the live Emacs session: active file/buffer, cursor line/col, "
            "selected region text, visible windows, project root, modified files, "
            "open Neon buffers, and active walkthrough status."
        ),
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "emacs_read_buffer",
        "description": (
            "Read text from any open Emacs buffer or file (including unsaved edits, "
            "*julia: ...* REPL output, *compilation* buffers, or *Messages*)."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "target": {
                    "type": "string",
                    "description": "Buffer name or file path. Omit to read the active editing buffer.",
                },
                "start_line": {
                    "type": "integer",
                    "description": "1-based inclusive start line (default 1).",
                },
                "end_line": {
                    "type": "integer",
                    "description": "1-based inclusive end line (default start_line + 400).",
                },
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_diagnostics",
        "description": (
            "Get live Flymake / Eglot (JETLS) diagnostics (errors, warnings, notes) "
            "for a specific buffer/file or across all open buffers."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "target": {
                    "type": "string",
                    "description": "Optional buffer name or file path. Omit for all open buffers.",
                }
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_show_file",
        "description": (
            "Open a file in Emacs's main editing window (never clobbering Treemacs), "
            "jump to a line, highlight a line range, and show an optional Neon note banner."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "file": {"type": "string", "description": "Path to the file to open."},
                "line": {"type": "integer", "description": "1-based line number to jump to."},
                "end_line": {
                    "type": "integer",
                    "description": "Optional inclusive end line to highlight.",
                },
                "note": {
                    "type": "string",
                    "description": "Short explanation shown in the buffer's header line.",
                },
                "raise": {
                    "type": "boolean",
                    "description": "Raise the Emacs window to the front.",
                },
                "clear_others": {
                    "type": "boolean",
                    "description": "Clear previous Neon highlights before adding this one.",
                },
            },
            "required": ["file"],
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_show_magit",
        "description": (
            "Open Magit in Emacs so the user can review, stage, or commit changes."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "directory": {
                    "type": "string",
                    "description": "Repository path. Omit to use the active project.",
                },
                "mode": {
                    "type": "string",
                    "enum": ["status", "diff", "log"],
                    "description": "Magit view to open (default: status).",
                },
                "side_by_side": {
                    "type": "boolean",
                    "description": "Open Magit beside the current code window.",
                },
                "raise": {"type": "boolean", "description": "Raise the Emacs window."},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_show_buffer",
        "description": (
            "Create or update a *neon: <title>* buffer in Emacs (e.g., rendered Markdown "
            "summary with box-drawn tables, code snippet, benchmark results, or review notes)."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "title": {"type": "string", "description": "Short title for *neon: TITLE*."},
                "content": {"type": "string", "description": "Buffer contents."},
                "mode": {
                    "type": "string",
                    "enum": ["markdown", "julia", "org", "text"],
                    "description": "Major mode (default: markdown).",
                },
                "rendered": {
                    "type": "boolean",
                    "description": "For markdown, render headings and box-drawn tables (default: true).",
                },
                "raise": {"type": "boolean", "description": "Raise the Emacs window."},
            },
            "required": ["title", "content"],
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_show_diagram",
        "description": (
            "Display a zero-image, Catppuccin-colored, interactive Unicode diagram in "
            "*neon: <title>*. Optional `links` turn labels in the diagram into clickable "
            "buttons (mouse-1 or RET) that jump directly to file:line in another window."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "title": {"type": "string", "description": "Diagram title for *neon: TITLE*."},
                "content": {
                    "type": "string",
                    "description": "Unicode box-drawing diagram text (first line styled as heading).",
                },
                "links": {
                    "type": "array",
                    "description": "Optional clickable nodes or colored highlights.",
                    "items": {
                        "type": "object",
                        "properties": {
                            "match": {"type": "string", "description": "Exact text in diagram."},
                            "file": {"type": "string", "description": "Target file path to open."},
                            "line": {"type": "integer", "description": "1-based line number."},
                            "color": {
                                "type": "string",
                                "enum": [
                                    "mauve",
                                    "blue",
                                    "teal",
                                    "green",
                                    "peach",
                                    "yellow",
                                    "red",
                                    "lavender",
                                    "sapphire",
                                ],
                            },
                        },
                        "required": ["match"],
                    },
                },
                "raise": {"type": "boolean", "description": "Raise the Emacs window."},
            },
            "required": ["title", "content"],
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_annotate",
        "description": (
            "Attach non-destructive interactive inline code annotations to a file in Emacs: "
            "collapsible Catppuccin callout cards above lines ('card' or collapsed 'pill'), "
            "end-of-line inline tags ('inline'), highlighted spans, and hover tooltips. "
            "File on disk is never modified; user clears with F2 c."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "file": {"type": "string", "description": "Path to the source file."},
                "annotations": {
                    "type": "array",
                    "description": "List of inline code annotations to place.",
                    "items": {
                        "type": "object",
                        "properties": {
                            "line": {"type": "integer", "description": "1-based line number."},
                            "end_line": {
                                "type": "integer",
                                "description": "Optional inclusive end line to highlight with hover tooltip.",
                            },
                            "title": {"type": "string", "description": "Short callout title."},
                            "body": {
                                "type": "string",
                                "description": "Detailed explanation shown in the card and hover tooltip.",
                            },
                            "style": {
                                "type": "string",
                                "enum": ["card", "pill", "inline"],
                                "description": "card=expanded box, pill=collapsed clickable tag, inline=end-of-line tag.",
                            },
                            "color": {
                                "type": "string",
                                "enum": [
                                    "mauve",
                                    "blue",
                                    "teal",
                                    "green",
                                    "peach",
                                    "yellow",
                                    "red",
                                    "lavender",
                                    "sapphire",
                                ],
                            },
                        },
                        "required": ["line", "title"],
                    },
                },
                "clear_others": {
                    "type": "boolean",
                    "description": "Clear previous Neon highlights/annotations first (default: true).",
                },
                "raise": {"type": "boolean", "description": "Raise the Emacs window."},
            },
            "required": ["file", "annotations"],
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_start_walkthrough",
        "description": (
            "Start an interactive multi-stop guided code walkthrough in Emacs. "
            "The user steps through stops with F2 n / F2 p (or M-] / M-[) or clicks "
            "stops in the Neon sidebar pane."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "title": {"type": "string", "description": "Walkthrough title."},
                "stops": {
                    "type": "array",
                    "description": "Ordered list of code locations to visit.",
                    "items": {
                        "type": "object",
                        "properties": {
                            "file": {"type": "string"},
                            "line": {"type": "integer"},
                            "end_line": {"type": "integer"},
                            "title": {"type": "string"},
                            "note": {"type": "string"},
                            "annotations": {
                                "type": "array",
                                "description": "Optional inline cards/pills/tags shown on this stop.",
                                "items": {
                                    "type": "object",
                                    "properties": {
                                        "line": {"type": "integer"},
                                        "end_line": {"type": "integer"},
                                        "title": {"type": "string"},
                                        "body": {"type": "string"},
                                        "style": {
                                            "type": "string",
                                            "enum": ["card", "pill", "inline"],
                                        },
                                        "color": {"type": "string"},
                                    },
                                    "required": ["line", "title"],
                                },
                            },
                        },
                        "required": ["file", "line", "note"],
                    },
                },
                "raise": {"type": "boolean", "description": "Raise the Emacs window."},
            },
            "required": ["title", "stops"],
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_start_review",
        "description": (
            "Launch or update an interactive commit-by-commit code review session in Emacs "
            "(*neon-review* + sidebar checklist). Displays a global clickable architecture "
            "diagram and dedicated glossary for the entire changeset, plus an interactive "
            "commit stack with concise per-commit summaries, syntax-highlighted inline diffs, "
            "and walkthrough stops, letting the user leave inline comments and approve or "
            "request changes per commit."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "title": {"type": "string", "description": "Title of the changeset under review."},
                "repo": {
                    "type": "string",
                    "description": "Repository root directory (defaults to active Emacs project).",
                },
                "base": {
                    "type": "string",
                    "description": "Base git ref or commit SHA (e.g. 'main' or '7e78e76').",
                },
                "overview_diagram": {
                    "type": "string",
                    "description": "Global Catppuccin Unicode architecture diagram of the full changeset.",
                },
                "overview_links": {
                    "type": "array",
                    "description": "Clickable links for overview_diagram ({match, file, line, color}).",
                    "items": {
                        "type": "object",
                        "properties": {
                            "match": {"type": "string"},
                            "file": {"type": "string"},
                            "line": {"type": "integer"},
                            "color": {"type": "string"},
                        },
                        "required": ["match"],
                    },
                },
                "glossary": {
                    "type": "array",
                    "description": (
                        "Dedicated glossary defining any new, domain-specific, or commit-local "
                        "terms upfront in plain, precise language."
                    ),
                    "items": {
                        "type": "object",
                        "properties": {
                            "term": {"type": "string"},
                            "definition": {"type": "string"},
                        },
                        "required": ["term", "definition"],
                    },
                },
                "commits": {
                    "type": "array",
                    "description": "Ordered list of logical commits in the review stack.",
                    "items": {
                        "type": "object",
                        "properties": {
                            "sha": {"type": "string", "description": "Commit SHA (full or short)."},
                            "subject": {"type": "string", "description": "Commit subject line."},
                            "summary": {
                                "type": "string",
                                "description": (
                                    "Brief, precise plain-English summary of what this commit "
                                    "changes and why (avoid undefined commit-local jargon)."
                                ),
                            },
                            "glossary": {
                                "type": "array",
                                "description": "Optional commit-specific glossary entries ({term, definition}).",
                                "items": {
                                    "type": "object",
                                    "properties": {
                                        "term": {"type": "string"},
                                        "definition": {"type": "string"},
                                    },
                                    "required": ["term", "definition"],
                                },
                            },
                            "files": {
                                "type": "array",
                                "items": {"type": "string"},
                                "description": "Files modified by this commit.",
                            },
                            "diagram": {
                                "type": "string",
                                "description": "Optional per-commit Unicode architecture diagram.",
                            },
                            "links": {
                                "type": "array",
                                "description": "Clickable links for the per-commit diagram.",
                                "items": {
                                    "type": "object",
                                    "properties": {
                                        "match": {"type": "string"},
                                        "file": {"type": "string"},
                                        "line": {"type": "integer"},
                                        "color": {"type": "string"},
                                    },
                                    "required": ["match"],
                                },
                            },
                            "stops": {
                                "type": "array",
                                "description": "Optional walkthrough stops (with optional inline annotations) for this commit.",
                                "items": {
                                    "type": "object",
                                    "properties": {
                                        "file": {"type": "string"},
                                        "line": {"type": "integer"},
                                        "end_line": {"type": "integer"},
                                        "title": {"type": "string"},
                                        "note": {"type": "string"},
                                        "annotations": {
                                            "type": "array",
                                            "items": {
                                                "type": "object",
                                                "properties": {
                                                    "line": {"type": "integer"},
                                                    "end_line": {"type": "integer"},
                                                    "title": {"type": "string"},
                                                    "body": {"type": "string"},
                                                    "style": {
                                                        "type": "string",
                                                        "enum": ["card", "pill", "inline"],
                                                    },
                                                    "color": {"type": "string"},
                                                },
                                                "required": ["line", "title"],
                                            },
                                        },
                                    },
                                    "required": ["file", "line", "note"],
                                },
                            },
                        },
                        "required": ["sha", "subject"],
                    },
                },
                "preserve_approvals": {
                    "type": "boolean",
                    "description": "Preserve prior commit approvals and comments when refreshing (default: true).",
                },
                "raise": {"type": "boolean", "description": "Raise the Emacs window."},
            },
            "required": ["title", "commits"],
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_review_feedback",
        "description": (
            "Read the user's current code review state from Emacs: overall verdict, "
            "per-commit statuses (approved / changes_requested / pending), verdict notes, "
            "and all inline file:line review comments with code snippets."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "include_resolved": {
                    "type": "boolean",
                    "description": "Include already-resolved comments in addition to open ones (default: false).",
                }
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_resolve_review_comments",
        "description": (
            "Mark specific reviewer inline comments in Emacs as resolved after addressing "
            "them, turning their inline cards into green resolved pills."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "comment_ids": {
                    "oneOf": [
                        {"type": "string", "enum": ["all"]},
                        {"type": "array", "items": {"type": "integer"}},
                    ],
                    "description": "Array of integer comment IDs to resolve, or 'all'.",
                },
                "resolution_note": {
                    "type": "string",
                    "description": "Optional short note shown on the resolved pill.",
                },
            },
            "required": ["comment_ids"],
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_layout",
        "description": "Switch the Emacs editing window layout.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "layout": {
                    "type": "string",
                    "enum": ["single", "review", "repl", "split"],
                    "description": "single=1 window, review=code+Magit, repl=code+Julia REPL, split=2 side-by-side.",
                },
                "directory": {
                    "type": "string",
                    "description": "Optional project root for review/repl layouts.",
                },
            },
            "required": ["layout"],
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_julia_eval",
        "description": (
            "Send Julia code to the user's shared per-project Julia REPL inside Emacs "
            "(starts the REPL with --project and Revise if not already running)."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "code": {"type": "string", "description": "Julia expression or block to evaluate."},
                "directory": {
                    "type": "string",
                    "description": "Optional Julia project directory.",
                },
                "show": {
                    "type": "boolean",
                    "description": "Display the REPL window (default: true).",
                },
                "session": {
                    "type": "string",
                    "description": "Optional session label (e.g. 'process-1', 'process-2') for multiple REPLs.",
                },
            },
            "required": ["code"],
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_run_compile",
        "description": (
            "Run a command (such as Julia Pkg.test()) in an Emacs compilation-mode buffer "
            "with clickable error and Julia stacktrace links."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "command": {"type": "string", "description": "Shell command to execute."},
                "directory": {"type": "string", "description": "Working directory."},
                "name": {"type": "string", "description": "Short label for *neon-cmd: NAME*."},
            },
            "required": ["command"],
            "additionalProperties": False,
        },
    },
    {
        "name": "emacs_eval",
        "description": (
            "Evaluate arbitrary Emacs Lisp in the running Emacs instance for full control "
            "over buffers, windows, modes, packages, and commands."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "elisp": {"type": "string", "description": "Emacs Lisp form to evaluate."}
            },
            "required": ["elisp"],
            "additionalProperties": False,
        },
    },
]


def send_progress(
    progress_token: str | int | None,
    progress: float,
    total: float | None = None,
    message: str | None = None,
) -> None:
    """Emit an MCP notifications/progress keepalive if the client gave a token."""
    if progress_token is None:
        return
    params: dict[str, Any] = {"progressToken": progress_token, "progress": progress}
    if total is not None:
        params["total"] = total
    if message:
        params["message"] = message
    send({"jsonrpc": "2.0", "method": "notifications/progress", "params": params})


def call_tool(
    name: str,
    args: dict[str, Any],
    progress_token: str | int | None = None,
) -> tuple[bool, str]:
    if name == "emacs_register_session":
        label = str(args["label"]).strip()
        SESSION_STATE["label"] = label
        if args.get("repo"):
            cwd = os.path.abspath(os.path.expanduser(str(args["repo"])))
            SESSION_STATE["cwd"] = cwd
            repo, branch = _detect_git_info(cwd)
            SESSION_STATE["repo"] = repo
            SESSION_STATE["branch"] = branch
        _write_session_state(notify_emacs=True)
        return True, json.dumps(
            {
                "ok": True,
                "session_id": SESSION_STATE["session_id"],
                "client": SESSION_STATE["client"],
                "repo": SESSION_STATE["repo"],
                "branch": SESSION_STATE["branch"],
                "tty": SESSION_STATE["tty"],
                "label": SESSION_STATE["label"],
                "watch_cmd": f"python3 -u {WATCH_SCRIPT} --session {SESSION_STATE['session_id']}",
            }
        )
    if name == "emacs_wait_event":
        if args.get("label"):
            SESSION_STATE["label"] = str(args["label"]).strip()
        timeout = max(1, min(1800, int(args.get("timeout", 120))))
        keepalive = max(1, min(60, int(args.get("keepalive_interval", 15))))
        SESSION_STATE["listening"] = True
        _write_session_state(notify_emacs=True)
        start = time.monotonic()
        deadline = start + timeout
        next_keepalive = start + keepalive
        send_progress(progress_token, 0, timeout, "Listening for Emacs event...")
        try:
            while True:
                ev = _pop_inbox_event()
                if ev is not None:
                    send_progress(progress_token, timeout, timeout, "Emacs event received")
                    return True, json.dumps({"ok": True, "timed_out": False, "event": ev})
                now = time.monotonic()
                if now >= deadline:
                    return True, json.dumps(
                        {
                            "ok": True,
                            "timed_out": True,
                            "session_id": SESSION_STATE["session_id"],
                        }
                    )
                if now >= next_keepalive:
                    elapsed = int(now - start)
                    send_progress(
                        progress_token,
                        elapsed,
                        timeout,
                        f"Waiting for Emacs event ({elapsed}s / {timeout}s)...",
                    )
                    next_keepalive = now + keepalive
                time.sleep(0.2)
        finally:
            SESSION_STATE["listening"] = False
            _write_session_state(notify_emacs=True)

    # Auto-populate session label from visual titles if none was explicitly set yet
    if not SESSION_STATE.get("label") and name in (
        "emacs_start_review",
        "emacs_show_diagram",
        "emacs_start_walkthrough",
    ):
        title = str(args.get("title") or "").strip()
        if title:
            SESSION_STATE["label"] = title[:40]
            _write_session_state(notify_emacs=True)

    if name == "emacs_state":
        expr = "(neon-bridge-state)"
    elif name == "emacs_read_buffer":
        expr = (
            f"(neon-bridge-read-buffer {elisp_str(args.get('target'))} "
            f"{elisp_int(args.get('start_line'))} {elisp_int(args.get('end_line'))})"
        )
    elif name == "emacs_diagnostics":
        expr = f"(neon-bridge-diagnostics {elisp_str(args.get('target'))})"
    elif name == "emacs_show_file":
        expr = (
            f"(neon-bridge-show-file {elisp_str(args['file'])} "
            f"{elisp_int(args.get('line'))} {elisp_int(args.get('end_line'))} "
            f"{elisp_str(args.get('note'))} {elisp_bool(args.get('raise', False))} "
            f"{elisp_bool(args.get('clear_others', False))})"
        )
    elif name == "emacs_show_magit":
        expr = (
            f"(neon-bridge-show-magit {elisp_str(args.get('directory'))} "
            f"{elisp_str(args.get('mode', 'status'))} "
            f"{elisp_bool(args.get('side_by_side', False))} "
            f"{elisp_bool(args.get('raise', False))})"
        )
    elif name == "emacs_show_buffer":
        rendered = args.get("rendered", True)
        expr = (
            f"(neon-bridge-show-buffer {elisp_str(args['title'])} "
            f"{elisp_str(args['content'])} {elisp_str(args.get('mode', 'markdown'))} "
            f"{elisp_bool(rendered)} {elisp_bool(args.get('raise', False))})"
        )
    elif name == "emacs_show_diagram":
        links_json = json.dumps(args["links"]) if args.get("links") else None
        expr = (
            f"(neon-bridge-show-diagram {elisp_str(args['title'])} "
            f"{elisp_str(args['content'])} {elisp_str(links_json)} "
            f"{elisp_bool(args.get('raise', False))})"
        )
    elif name == "emacs_annotate":
        ann_json = json.dumps(args["annotations"])
        expr = (
            f"(neon-bridge-annotate {elisp_str(args['file'])} {elisp_str(ann_json)} "
            f"{elisp_bool(args.get('clear_others', True))} {elisp_bool(args.get('raise', False))})"
        )
    elif name == "emacs_start_walkthrough":
        stops_json = json.dumps(args["stops"])
        expr = (
            f"(neon-bridge-start-walkthrough {elisp_str(args['title'])} "
            f"{elisp_str(stops_json)} {elisp_bool(args.get('raise', False))})"
        )
    elif name == "emacs_start_review":
        payload = {k: v for k, v in args.items() if k != "raise"}
        payload["owner_session_id"] = SESSION_STATE["session_id"]
        payload_json = json.dumps(payload)
        expr = (
            f"(progn (require 'neon-review) "
            f"(neon-bridge-start-review {elisp_str(payload_json)} "
            f"{elisp_bool(args.get('raise', False))}))"
        )
    elif name == "emacs_review_feedback":
        expr = (
            f"(progn (require 'neon-review) "
            f"(neon-bridge-review-feedback {elisp_bool(args.get('include_resolved', False))}))"
        )
    elif name == "emacs_resolve_review_comments":
        cids = args["comment_ids"]
        ids_arg = "all" if cids == "all" else json.dumps(cids)
        expr = (
            f"(progn (require 'neon-review) "
            f"(neon-bridge-resolve-review-comments {elisp_str(ids_arg)} "
            f"{elisp_str(args.get('resolution_note'))}))"
        )
    elif name == "emacs_layout":
        expr = (
            f"(neon-bridge-layout {elisp_str(args['layout'])} "
            f"{elisp_str(args.get('directory'))})"
        )
    elif name == "emacs_julia_eval":
        expr = (
            f"(neon-bridge-julia-eval {elisp_str(args['code'])} "
            f"{elisp_str(args.get('directory'))} {elisp_bool(args.get('show', True))} "
            f"{elisp_str(args.get('session'))})"
        )
    elif name == "emacs_run_compile":
        expr = (
            f"(neon-bridge-run-compile {elisp_str(args['command'])} "
            f"{elisp_str(args.get('directory'))} {elisp_str(args.get('name'))})"
        )
    elif name == "emacs_eval":
        expr = f"(neon-bridge-eval {elisp_str(args['elisp'])})"
    else:
        return False, f"Unknown tool: {name}"

    return run_emacsclient(expr)


def send(msg: dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(msg, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def handle_message(msg: dict[str, Any]) -> None:
    method = msg.get("method")
    msg_id = msg.get("id")
    params = msg.get("params") or {}

    if method == "initialize":
        client_version = params.get("protocolVersion") or PROTOCOL_VERSION
        _init_session(params.get("clientInfo"))
        send(
            {
                "jsonrpc": "2.0",
                "id": msg_id,
                "result": {
                    "protocolVersion": client_version,
                    "capabilities": {"tools": {}},
                    "serverInfo": SERVER_INFO,
                    "instructions": SERVER_INSTRUCTIONS,
                },
            }
        )
    elif method in ("notifications/initialized", "initialized"):
        return
    elif method == "ping":
        send({"jsonrpc": "2.0", "id": msg_id, "result": {}})
    elif method == "tools/list":
        send({"jsonrpc": "2.0", "id": msg_id, "result": {"tools": TOOLS}})
    elif method == "resources/list":
        send({"jsonrpc": "2.0", "id": msg_id, "result": {"resources": []}})
    elif method == "resources/templates/list":
        send({"jsonrpc": "2.0", "id": msg_id, "result": {"resourceTemplates": []}})
    elif method == "prompts/list":
        send({"jsonrpc": "2.0", "id": msg_id, "result": {"prompts": []}})
    elif method == "tools/call":
        tool_name = params.get("name", "")
        tool_args = params.get("arguments") or {}
        meta = params.get("_meta") or {}
        progress_token = meta.get("progressToken") if isinstance(meta, dict) else None
        try:
            ok, output = call_tool(tool_name, tool_args, progress_token=progress_token)
        except KeyError as exc:
            ok, output = False, f"Missing required argument: {exc}"
        except Exception as exc:  # noqa: BLE001
            ok, output = False, f"Tool execution error: {exc}"
        send(
            {
                "jsonrpc": "2.0",
                "id": msg_id,
                "result": {
                    "content": [{"type": "text", "text": output}],
                    "isError": not ok,
                },
            }
        )
    elif msg_id is not None:
        send(
            {
                "jsonrpc": "2.0",
                "id": msg_id,
                "error": {"code": -32601, "message": f"Method not found: {method}"},
            }
        )


def main() -> int:
    while True:
        line = sys.stdin.readline()
        if not line:
            break
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError as exc:
            sys.stderr.write(f"emacs-mcp-server: invalid JSON: {exc}\n")
            sys.stderr.flush()
            continue
        handle_message(msg)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
