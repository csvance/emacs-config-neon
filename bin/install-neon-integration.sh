#!/usr/bin/env bash
# Install the Emacs MCP server and bundled Neon skills for:
#   - Neon (Antigravity): ~/.gemini/config/
#   - Claude Code:        ~/.claude/skills/, ~/.claude.json, ~/.claude/settings.json
#
# By default, auto-detects installed clients (or installs both on a fresh machine).
set -euo pipefail

EMACS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERVER_SCRIPT="${EMACS_DIR}/bin/emacs-mcp-server.py"

INSTALL_NEON=0
INSTALL_CLAUDE=0
EXPLICIT_TARGET=0
CLAUDE_ALLOW_ALL=0

usage() {
  cat <<'EOF'
Usage: install-neon-integration.sh [OPTIONS]

Install the Neon Emacs MCP server and bundled skills (emacs-control, codebase-diagram).

Options:
  --neon, --agy, --gemini   Install for Neon / Antigravity (~/.gemini/config/)
  --claude                  Install for Claude Code (~/.claude/ and ~/.claude.json)
  --all                     Install for both Neon and Claude Code
  --allow-all-emacs-tools   (Claude Code) Pre-approve all mcp__emacs__* tools,
                            including emacs_eval, emacs_run_compile, and emacs_julia_eval
                            (default pre-approves read/UI tools and prompts for code execution)
  -h, --help                Show this help message

With no target flags, installs for whichever of Neon and/or Claude Code are
detected on this machine (or both if neither is detected yet).
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --neon|--agy|--gemini)
      INSTALL_NEON=1
      EXPLICIT_TARGET=1
      ;;
    --claude)
      INSTALL_CLAUDE=1
      EXPLICIT_TARGET=1
      ;;
    --all)
      INSTALL_NEON=1
      INSTALL_CLAUDE=1
      EXPLICIT_TARGET=1
      ;;
    --allow-all-emacs-tools)
      CLAUDE_ALLOW_ALL=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

if [ "${EXPLICIT_TARGET}" -eq 0 ]; then
  if [ -d "${HOME}/.gemini" ] || command -v agy >/dev/null 2>&1; then
    INSTALL_NEON=1
  fi
  if [ -d "${HOME}/.claude" ] || [ -f "${HOME}/.claude.json" ] || command -v claude >/dev/null 2>&1; then
    INSTALL_CLAUDE=1
  fi
  if [ "${INSTALL_NEON}" -eq 0 ] && [ "${INSTALL_CLAUDE}" -eq 0 ]; then
    INSTALL_NEON=1
    INSTALL_CLAUDE=1
  fi
fi

install_skills_into() {
  local skills_root="$1"
  for skill_dir in "${EMACS_DIR}"/neon/skills/*/; do
    [ -f "${skill_dir}SKILL.md" ] || continue
    local skill_name
    skill_name="$(basename "${skill_dir}")"
    local dst_dir="${skills_root}/${skill_name}"
    mkdir -p "${dst_dir}"
    cp -R "${skill_dir}." "${dst_dir}/"
    echo "  Installed skill -> ${dst_dir}/SKILL.md"
  done
}

chmod +x "${SERVER_SCRIPT}" "${EMACS_DIR}/bin/emacs-watch-events.py"

if [ "${INSTALL_NEON}" -eq 1 ]; then
  echo "Configuring Neon (Antigravity)..."
  GEMINI_CFG="${HOME}/.gemini/config"
  MCP_DST="${GEMINI_CFG}/mcp_config.json"

  install_skills_into "${GEMINI_CFG}/skills"

  python3 - "${SERVER_SCRIPT}" "${MCP_DST}" <<'PY'
import json
import os
import tempfile
import sys

server_script, dst = sys.argv[1], sys.argv[2]
os.makedirs(os.path.dirname(dst), exist_ok=True)

data = {}
if os.path.exists(dst):
    with open(dst, "r", encoding="utf-8") as f:
        raw = f.read().strip()
        if raw:
            data = json.loads(raw)

servers = data.setdefault("mcpServers", {})
servers["emacs"] = {
    "command": "python3",
    "args": ["-u", server_script],
}

fd, tmp = tempfile.mkstemp(dir=os.path.dirname(dst), prefix=".mcp_config.", suffix=".tmp")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.replace(tmp, dst)
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)

print(f"  Updated MCP config -> {dst}")
PY
fi

if [ "${INSTALL_CLAUDE}" -eq 1 ]; then
  echo "Configuring Claude Code..."
  CLAUDE_DIR="${HOME}/.claude"
  CLAUDE_JSON="${HOME}/.claude.json"
  CLAUDE_SETTINGS="${CLAUDE_DIR}/settings.json"

  install_skills_into "${CLAUDE_DIR}/skills"

  python3 - "${SERVER_SCRIPT}" "${CLAUDE_JSON}" "${CLAUDE_SETTINGS}" "${CLAUDE_ALLOW_ALL}" <<'PY'
import json
import os
import stat
import sys
import tempfile

server_script, claude_json, settings_json, allow_all_flag = sys.argv[1:5]
allow_all = allow_all_flag == "1"

SAFE_UI_TOOLS = [
    "mcp__emacs__emacs_register_session",
    "mcp__emacs__emacs_wait_event",
    "mcp__emacs__emacs_state",
    "mcp__emacs__emacs_read_buffer",
    "mcp__emacs__emacs_diagnostics",
    "mcp__emacs__emacs_show_file",
    "mcp__emacs__emacs_show_magit",
    "mcp__emacs__emacs_show_buffer",
    "mcp__emacs__emacs_show_diagram",
    "mcp__emacs__emacs_annotate",
    "mcp__emacs__emacs_start_walkthrough",
    "mcp__emacs__emacs_start_review",
    "mcp__emacs__emacs_review_feedback",
    "mcp__emacs__emacs_resolve_review_comments",
    "mcp__emacs__emacs_layout",
]


def load_json(path: str) -> dict:
    if not os.path.exists(path):
        return {}
    with open(path, "r", encoding="utf-8") as f:
        raw = f.read().strip()
        if not raw:
            return {}
        parsed = json.loads(raw)
        if not isinstance(parsed, dict):
            raise SystemExit(f"Expected JSON object in {path}, got {type(parsed).__name__}")
        return parsed


def atomic_write_json(path: str, data: dict) -> None:
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    mode = None
    if os.path.exists(path):
        mode = stat.S_IMODE(os.stat(path).st_mode)
    fd, tmp = tempfile.mkstemp(dir=parent, prefix=f".{os.path.basename(path)}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2)
            f.write("\n")
        if mode is not None:
            os.chmod(tmp, mode)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


# 1. Register user-scope MCP server in ~/.claude.json
claude_data = load_json(claude_json)
servers = claude_data.setdefault("mcpServers", {})
if not isinstance(servers, dict):
    raise SystemExit(f"Expected mcpServers to be an object in {claude_json}")
servers["emacs"] = {
    "type": "stdio",
    "command": "python3",
    "args": ["-u", server_script],
    "env": {
        "PYTHONUNBUFFERED": "1",
    },
}
atomic_write_json(claude_json, claude_data)
print(f"  Updated user MCP config -> {claude_json}")

# 2. Pre-approve Emacs MCP tools in ~/.claude/settings.json
settings_data = load_json(settings_json)
perms = settings_data.setdefault("permissions", {})
if not isinstance(perms, dict):
    raise SystemExit(f"Expected permissions to be an object in {settings_json}")
allow = perms.setdefault("allow", [])
if not isinstance(allow, list):
    raise SystemExit(f"Expected permissions.allow to be a list in {settings_json}")

if allow_all:
    if "mcp__emacs__*" not in allow:
        allow.append("mcp__emacs__*")
    mode_desc = "all mcp__emacs__* tools"
elif "mcp__emacs__*" in allow:
    mode_desc = "all mcp__emacs__* tools (already allowed)"
else:
    for tool in SAFE_UI_TOOLS:
        if tool not in allow:
            allow.append(tool)
    mode_desc = "read/UI Emacs tools (emacs_eval/julia_eval/run_compile will prompt)"

atomic_write_json(settings_json, settings_data)
print(f"  Updated permissions ({mode_desc}) -> {settings_json}")
PY
fi

echo ""
echo "Done!"
if [ "${INSTALL_NEON}" -eq 1 ]; then
  echo "  Neon:        Start or restart Antigravity to activate the 'emacs' MCP server."
fi
if [ "${INSTALL_CLAUDE}" -eq 1 ]; then
  echo "  Claude Code: Start a new Claude Code session (verify with 'claude mcp list')."
fi
