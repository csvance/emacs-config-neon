#!/usr/bin/env python3
"""Zero-CPU event watcher for a registered Neon / Claude Code Emacs session.

Intended to be run as a background task by an agent (e.g. Antigravity or Claude
Code) so Emacs actions (right-click Explain, Code Review Submit) wake the exact
targeted terminal session reactively with zero copy-paste and no MCP timeout.

Usage:
  python3 -u bin/emacs-watch-events.py --session <session_id> [--label "..."] [--timeout 0]
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from typing import Any

SESSION_DIR = f"/tmp/neon-emacs-{os.getuid()}"


def find_emacsclient() -> str:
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


def notify_emacs() -> None:
    try:
        subprocess.run(
            [
                find_emacsclient(),
                "--eval",
                "(when (fboundp 'neon--refresh-sessions) (neon--refresh-sessions))",
            ],
            capture_output=True,
            timeout=2,
            check=False,
        )
    except Exception:  # noqa: BLE001
        pass


def update_session_file(session_id: str, listening: bool, label: str | None = None, repo: str | None = None) -> None:
    os.makedirs(SESSION_DIR, mode=0o700, exist_ok=True)
    path = os.path.join(SESSION_DIR, f"{session_id}.json")
    data: dict[str, Any] = {}
    if os.path.exists(path):
        try:
            with open(path, "r", encoding="utf-8") as f:
                data = json.loads(f.read())
        except Exception:  # noqa: BLE001
            data = {}
    if not data:
        cwd = os.path.abspath(repo) if repo else os.getcwd()
        data = {
            "session_id": session_id,
            "client": "Claude" if "claude" in session_id.lower() else "Neon",
            "pid": os.getpid(),
            "ppid": os.getppid(),
            "cwd": cwd,
            "repo": os.path.basename(cwd.rstrip(os.sep)) or "workspace",
            "branch": None,
            "tty": None,
            "label": label,
            "started_at": time.time(),
        }
    if label:
        data["label"] = label
    data["listening"] = listening
    data["watcher_pid"] = os.getpid() if listening else None
    data["updated_at"] = time.time()

    fd, tmp = tempfile.mkstemp(dir=SESSION_DIR, prefix=".watch-", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, separators=(",", ":"))
            f.write("\n")
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)
    notify_emacs()


def pop_inbox_event(session_id: str) -> dict[str, Any] | None:
    path = os.path.join(SESSION_DIR, f"{session_id}.inbox.jsonl")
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


def main() -> int:
    parser = argparse.ArgumentParser(description="Wait for an Emacs event routed to a session.")
    parser.add_argument("--session", required=True, help="Session ID (e.g. neon-12345)")
    parser.add_argument("--label", default=None, help="Optional topic label shown in Emacs")
    parser.add_argument("--repo", default=None, help="Optional repo path if registering standalone")
    parser.add_argument(
        "--timeout",
        type=int,
        default=0,
        help="Timeout in seconds (0 = wait indefinitely until an event arrives)",
    )
    args = parser.parse_args()

    def _handle_signal(_signum: int, _frame: Any) -> None:
        update_session_file(args.session, listening=False)
        sys.exit(130)

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, _handle_signal)

    update_session_file(args.session, listening=True, label=args.label, repo=args.repo)
    deadline = (time.monotonic() + args.timeout) if args.timeout > 0 else None

    try:
        while True:
            ev = pop_inbox_event(args.session)
            if ev is not None:
                sys.stdout.write(json.dumps(ev, indent=2) + "\n")
                sys.stdout.flush()
                return 0
            if deadline is not None and time.monotonic() >= deadline:
                sys.stdout.write(json.dumps({"timed_out": True, "session_id": args.session}) + "\n")
                sys.stdout.flush()
                return 0
            time.sleep(0.2)
    finally:
        update_session_file(args.session, listening=False)


if __name__ == "__main__":
    raise SystemExit(main())
