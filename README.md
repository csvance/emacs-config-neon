# emacs-config-neon

A minimal, modeless, JetBrains-inspired **Emacs 31+** configuration focused on **Julia + JETLS + Bazel** and **direct live control by Neon (Antigravity)** — with full MCP & skills compatibility for **Claude Code** as well.

## Highlights

- **Neon Live Control (`lisp/neon-bridge.el` + `lisp/neon-review.el` + `bin/emacs-mcp-server.py`)**:
  - Starts the Emacs server automatically; a zero-dependency Python 3 MCP server exposes live Emacs tools directly to Neon (Antigravity) and Claude Code.
  - Neon can inspect your active file/cursor/selection, read live JETLS diagnostics, open files to highlighted line ranges with header notes, attach collapsible inline code annotations, launch interactive multi-stop **guided walkthroughs**, display **zero-image clickable Unicode diagrams** (`*neon: ...*`), drive **commit-by-commit code reviews** (`C-c r` / `F2 r`) with global & per-commit change anatomy diagrams and inline reviewer comments, pop open **Magit** diffs/status side-by-side, render Markdown reports with box-drawn tables, evaluate code in your shared Julia REPL, or run arbitrary Elisp.
- **Julia + MLIR + Bazel**:
  - Tree-sitter (`julia-ts-mode`), Eglot + JETLS (auto-instantiate), async Runic.jl formatter (`F3 u`), named multi-REPL `eat` sessions (`--project` + Revise), clickable `Pkg.test()` stacktraces, automatic Catppuccin **MLIR syntax highlighting** inside Julia REPLs & `.mlir` files (`lisp/mlir-highlight.el`), and `bazel` mode.
- **Visual Aesthetic & Layout**:
  - Catppuccin Mocha (zero white flash via `early-init.el`), `doom-modeline`, `diff-hl` git gutter, `breadcrumb` sticky symbol path, `rainbow-delimiters`, and `JuliaMono` symbol scaling.
  - Treemacs sidebar with alphabetical multi-project auto-collapse/expand + compact `*neon*` pane below it (draggable divider, toggled with `F8`).
  - Minimal Transient function-key menus: `F1` Personal, `F2` Neon, `F3` Julia (with async Runic.jl formatting), `F7` Mode toggle (rendered Markdown / JETLS inlay hints), `F8` Sidebar, `F9` Cheat sheet, `F12` Project terminal (`eat`).
- **IntelliJ-Intuitive & Emacs 31 Native**:
  - Modeless CUA editing, auto-save on idle & focus loss, auto-revert for instant agent edits, `which-key-mode`, `repeat-mode`, `editorconfig-mode`, `pixel-scroll-precision-mode`, inline Flymake diagnostics, `corfu` popup completion, `vertico`/`consult`/`embark`, `C-S-f` ripgrep, `C-S-o` file structure, `M-RET` quick fixes, `S-F6` rename, `C-/` comment line.

## Quick Setup

1. **Copy local settings** (optional, gitignored):
   ```bash
   cp ~/.emacs.d/local.el.example ~/.emacs.d/local.el
   ```
   Add your Julia repos to `my/projects`.

2. **Connect Neon (Antigravity) and/or Claude Code to Emacs**:
   ```bash
   ~/.emacs.d/bin/install-neon-integration.sh
   ```
   This auto-detects installed clients (or pass `--neon`, `--claude`, or `--all`):
   - **Neon (Antigravity)**: registers the `emacs` MCP server in `~/.gemini/config/mcp_config.json` and installs bundled skills (`emacs-control`, `codebase-diagram`, `code-review`) into `~/.gemini/config/skills/`.
   - **Claude Code**: registers the user-scope `emacs` MCP server in `~/.claude.json`, installs bundled skills into `~/.claude/skills/`, and pre-approves the non-destructive read/UI Emacs tools in `~/.claude/settings.json` (pass `--allow-all-emacs-tools` to also pre-approve `emacs_eval`, `emacs_julia_eval`, and `emacs_run_compile`). Verify with `claude mcp list`.

3. **Launch Emacs**:
   First launch installs MELPA/NonGNU ELPA packages automatically (with native compilation). After startup, optionally run:
   - `M-x treesit-auto-install-all` (compiles tree-sitter grammars, including Julia)
   - `M-x nerd-icons-install-fonts` (if any sidebar icons are missing)

4. Press `F9` anytime inside Emacs for the full keybinding cheat sheet.
