#!/usr/bin/env bash
# Install the Emacs MCP server and emacs-control skill into ~/.gemini/config/
# so Antigravity / Neon automatically has live control over Emacs in every repo.
set -euo pipefail

EMACS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GEMINI_CFG="${HOME}/.gemini/config"
MCP_DST="${GEMINI_CFG}/mcp_config.json"
SKILL_DST="${GEMINI_CFG}/skills/emacs-control/SKILL.md"

mkdir -p "${GEMINI_CFG}/skills/emacs-control"

# Install/update skill
cp "${EMACS_DIR}/neon/skills/emacs-control/SKILL.md" "${SKILL_DST}"
echo "Installed skill -> ${SKILL_DST}"

# Merge mcpServers.emacs into ~/.gemini/config/mcp_config.json without clobbering existing servers
python3 - "${EMACS_DIR}" "${MCP_DST}" <<'PY'
import json
import os
import sys

emacs_dir, dst = sys.argv[1], sys.argv[2]
data = {}
if os.path.exists(dst):
    with open(dst, "r", encoding="utf-8") as f:
        raw = f.read().strip()
        if raw:
            data = json.loads(raw)

servers = data.setdefault("mcpServers", {})
servers["emacs"] = {
    "command": "python3",
    "args": [os.path.join(emacs_dir, "bin", "emacs-mcp-server.py")],
}

with open(dst, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.write("\n")

print(f"Updated MCP config -> {dst}")
PY

chmod +x "${EMACS_DIR}/bin/emacs-mcp-server.py"
echo "Done! Restart or start a new Antigravity session to activate the 'emacs' MCP server."
