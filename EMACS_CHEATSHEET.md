# Emacs Cheat Sheet

Key notation: `C-` is Ctrl, `M-` is Alt (Meta), `S-` is Shift. `C-x g` means press Ctrl+x, release, then press `g`. Anywhere in Emacs, `C-g` cancels.

Files auto-save after 5 idle seconds and on focus loss, and files changed on disk (by Neon or Git) auto-reload immediately.

## Function Keys

| Key | Action |
|---|---|
| `F1` (`C-c m`) | Personal menu: project, buffers, terminal, Magit, sidebar, cheat sheet |
| `F2` | **Neon menu**: `*neon:*` buffers, walkthrough next/prev, clear highlights, layouts |
| `F3` | **Julia menu**: REPL, eval line/region, `Pkg.test()`, Runic format, JETLS |
| `F7` | Mode toggle: rendered Markdown view (box-drawn tables) or JETLS inline type hints |
| `F8` | Toggle left sidebar (Treemacs on top + Neon pane below; drag bar to resize) |
| `F9` | Open this cheat sheet, or return to the previous buffer |
| `F10` | Open the menu bar |
| `F12` | Toggle project terminal (`eat`); `C-u F12` opens another terminal |

## Neon Live Control (`F2`)

Emacs runs `(server-start)` automatically so Neon can inspect buffers, read JETLS diagnostics, open files with highlights, bring up Magit for change review, render Markdown reports & clickable diagrams, and run Julia code in your shared REPL.

| Key | Action |
|---|---|
| `F2 r` / `C-c r` | **Code review menu**: overview diagram, commit diff/diagram/walkthrough, comment, approve, submit |
| `F2 t` | **Switch target agent** (choose which Neon / Claude Code terminal receives Emacs actions) |
| `F2 e` / `d` / `E` / `w` / `?` | **Explain at point** (also via **Right-Click → ◆ Explain with Neon ▸**): inline cards, diagram, both, walkthrough, or ask |
| `F2 b` | Switch to a `*neon: ...*` buffer (diagrams, reports) |
| `F2 n` / `M-]` | Next stop in Neon's guided walkthrough |
| `F2 p` / `M-[` | Previous stop in Neon's guided walkthrough |
| `F2 c` | Clear Neon line highlights, header banners, and walkthrough |
| `F2 1` / `2` / `3` | Layout: Single / Code + Magit / Code + Julia REPL |
| `F2 l` | View `*neon-log*` activity log |
| Sidebar `*neon*` pane | Click or press `RET` on any **Agent** (`●` listening / `○` idle), review commit, walkthrough stop, or `*neon:*` buffer |

Inside `*neon-review*`: `RET` inspect commit (per-commit diagram + syntax-highlighted inline diff), `n`/`p` next/prev commit, `d` Magit diff, `m` commit diagram, `w` walkthrough, `c` add comment, `a` approve commit, `x` request changes, `A` approve all, `S` submit feedback.

Inside inline commit diff view (`neon-review-diff-mode`): `n`/`p` next/prev hunk (hops across files), `f`/`b` next/prev file, `c` comment at point/selection, `a` approve & advance, `x` request changes, `d` raw Magit diff, `o` overview, `e` exit to edit.

## Julia & JETLS (`F3`)

| Key | Action |
|---|---|
| `F3 r` / `C-c j r` | Open or focus the project's Julia REPL (`--project` + Revise) |
| `F3 e` / `C-c j e` | Send active region or current line to the Julia REPL |
| `F3 t` / `C-c j t` | Run `Pkg.test()` in a compilation buffer with clickable stacktraces |
| `F3 u` / `C-c j u` | Format buffer (or active selection) asynchronously with Runic.jl |
| `F3 i` / `F7` | Toggle JETLS inline type hints |
| `F3 a` / `M-RET` | JETLS code actions / quick fixes |
| `F3 R` / `S-F6` | JETLS rename symbol |
| `F3 c` | Reconnect JETLS |
| `\alpha<TAB>` | Insert Unicode math symbols (`julia-latexsub`) |

## IntelliJ-Style Editing & Navigation

| Key | Action |
|---|---|
| `C-c` / `C-x` / `C-v` | Copy / cut / paste (when text is selected, CUA mode) |
| `C-z` / `C-S-z` | Undo / Redo |
| `C-/` | Toggle line or selection comment |
| `M-Up` / `M-Down` | Move current line up / down |
| `C-S-f` | Find in Files across project (`consult-ripgrep`) |
| `C-S-o` | File Structure / jump to symbol (`consult-imenu`) |
| `M-s l` | Search lines in current file with live preview (`consult-line`) |
| `M-g e` | List & jump to Flymake / JETLS diagnostics (`consult-flymake`) |
| `M-RET` | Quick Fix / Code Actions (`eglot-code-actions`) |
| `S-F6` | Rename symbol across project (`eglot-rename`) |
| `C-.` | Context actions on thing at point (`embark-act`) |
| `M-.` / `Ctrl+Click` | Go to definition |
| `M-,` / `Mouse Back` | Go back |
| `Mouse Forward` | Go forward |
| `M-?` | Find references |

## Buffers, Projects & Treemacs

| Key | Action |
|---|---|
| `C-x b` | Switch buffer with live preview (`consult-buffer`) |
| `C-x p b` | Switch buffer within current project |
| `C-x C-b` | Buffer list grouped by project (`ibuffer`) |
| `C-x p p` | Switch project (focuses it in Treemacs) |
| `C-x p f` | Find file in project |
| `F8` | Toggle Treemacs + Neon sidebar |

Inside Treemacs: `RET` opens file (or activates project), `TAB` expands/collapses, `cf` creates file, `cd` creates dir, `R` renames, `d` deletes, `P` toggles peek mode.

## Magit (`C-x g`)

| Key | Action |
|---|---|
| `C-x g` | Open Magit status (worktrees shown automatically) |
| `TAB` | Expand / collapse file diff |
| `s` / `u` | Stage / unstage file, hunk, or selected lines |
| `c c` then `C-c C-c` | Commit (`C-c C-k` cancels) |
| `b b` / `b c` | Switch branch / create branch |
| `P p` / `F p` | Push / Pull |
| `l l` / `d d` | Branch log / diff at point |
| `Z c` / `Z g` | Create / visit Git worktree |
| `q` | Close Magit buffer |

## One-Time Setup Commands

| Command | Purpose |
|---|---|
| `M-x nerd-icons-install-fonts` | Install Nerd Font icons if glyphs look missing |
| `M-x treesit-auto-install-all` | Compile & install Julia/TOML/YAML/JSON/Bash/Markdown tree-sitter grammars |
| `M-x package-upgrade-all` | Upgrade installed ELPA/MELPA packages |
