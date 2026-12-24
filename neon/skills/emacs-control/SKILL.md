---
name: emacs-control
description: "Control the user's live Emacs IDE (via the `emacs` MCP server) to inspect editor state, read Flymake/JETLS diagnostics, open files with highlights, bring up Magit to review changes, launch interactive guided walkthroughs, attach inline annotations, display rendered Markdown reports or clickable diagrams, evaluate code in the shared Julia REPL, and run Elisp. Use proactively when editing code, referencing what the user is looking at, reviewing diffs, or explaining code while Emacs is open."
---

# Emacs Live Control Workflow

When the `emacs` MCP server is connected, treat Emacs as your shared visual
workspace with the user — not just a text editor on disk.

## Session Identification & Zero-Copy-Paste Listening

When running alongside multiple Neon or Claude Code terminals (even in the same repo):

1. **Identify this session early**:
   - Call `emacs_register_session(label="<2-5 word topic>", repo="<workspace>")`
     as soon as the user's task is clear (and update it if the topic shifts) so
     Emacs's `*neon*` sidebar and right-click menu show a clear name (e.g.
     `● Neon: MPI comm lowering` vs `● Claude: Shardy padding`).
2. **Zero-copy-paste Emacs events**:
   - `emacs_register_session` returns a `watch_cmd` (`python3 -u .../bin/emacs-watch-events.py --session <id>`).
   - When the user asks you to listen for Emacs actions (or right after starting
     a code review), arm a listener so right-click **Explain** actions and
     Review **`S` Submit** wake this exact session automatically:
     - In **Antigravity (`agy`)**: run `watch_cmd` in the background (`run_command` with `WaitMsBeforeAsync: 500`) for zero-timeout reactive wakeup; after handling an event, re-arm it if the user is still exploring/reviewing.
     - In **Claude Code**: run `watch_cmd` as a background task or call `emacs_wait_event`.
3. **Match the requested visual style**:
   - For `"annotate"` or focused `"ask"` questions (e.g. "what is this flag?"),
     default to **inline annotation cards (`emacs_annotate`)** right on the code
     without adding an unsolicited diagram unless the question is about
     multi-component architecture or the user chose `"diagram"` / `"diagram+annotate"`.

## When to use Emacs tools proactively

1. **Orient from what the user is looking at**:
   - Call `emacs_state` when the user says "this file", "this function",
     "the error here", "what I selected", or "handle my Emacs request" to see
     their active buffer, cursor line, highlighted region, and any queued
     right-click `:pending_request` (`style`: `annotate`, `diagram`,
     `diagram+annotate`, `walkthrough`, or `ask`).
   - When `:pending_request` is present (or the user pastes a right-click
     Explain prompt), honor the requested visual output directly in Emacs
     (`emacs_annotate`, `emacs_show_diagram`, or `emacs_start_walkthrough`).
   - Call `emacs_diagnostics` to inspect live JETLS/Flymake type errors and
     warnings without waiting for a separate run.

2. **Show, don't just tell**:
   - After editing code across 1–2 locations, call `emacs_show_file` on the key
     change (with `line`, `end_line`, and a concise `note`), or `emacs_show_magit`
     (`mode: "status"` or `"diff"`, `side_by_side: true`) so the user can
     immediately review hunks and stage/commit in Magit.
   - After a multi-file refactor or non-trivial change, call
     `emacs_start_walkthrough` with an ordered list of stops (optionally with
     per-stop inline `annotations`: collapsible `card`, collapsed `pill`, or
     end-of-line `inline` notes + tooltips) so the user can step through your
     changes interactively (`F2 n` / `F2 p` or `M-]` / `M-[`).
   - To explain parts of a single function interactively without modifying the
     file, call `emacs_annotate` to attach collapsible callout cards, pills, and
     hover tooltips directly over code lines (`F2 c` clears them).
   - For structured reports, benchmark tables, or architecture comparisons,
     call `emacs_show_buffer` with `mode: "markdown"` and `rendered: true` so
     Emacs displays box-drawn tables and scaled headings in `*neon: <title>*`.
   - For architecture flows, pipelines, call graphs, or state machines, call
     `emacs_show_diagram` to display a zero-image, Catppuccin-colored Unicode
     diagram where nodes are clickable buttons (`mouse-1` or `TAB`/`RET`) that
     jump straight to `file:line` in an adjacent window.
   - For full commit-by-commit code reviews (splitting commits, global +
     per-commit change anatomy diagrams, inline reviewer comments, and
     approve/request-changes sign-off), use the `code-review` skill with
     `emacs_start_review`, `emacs_review_feedback`, and
     `emacs_resolve_review_comments`.

3. **Share the live Julia session**:
   - Use `emacs_julia_eval` to run interactive snippets in the user's warm
     per-project Julia REPL (with Revise loaded), or `emacs_run_compile` for
     `Pkg.test()` runs with clickable Julia stacktrace links.

4. **Full Elisp control**:
   - Use `emacs_eval` when none of the higher-level tools cover a specific
     Emacs action (e.g., opening Ediff, toggling a minor mode, querying a buffer).

## Etiquette

- Keep `note` strings short (one line) so they fit cleanly in the header-line banner.
- Avoid setting `raise: true` on every small call unless the user asked you to
  bring something up immediately.
- If `emacsclient` reports the server is not running, proceed normally without
  failing the task — just mention Emacs isn't running if they asked you to show
  something in it.
