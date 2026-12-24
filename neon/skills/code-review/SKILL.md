---
name: code-review
description: "Run an interactive, commit-by-commit code review workflow in Emacs (`emacs_start_review`, `emacs_review_feedback`, `emacs_resolve_review_comments`). Breaks uncommitted or monolithic changes into clean logical commits, generates a global clickable architecture diagram and dedicated glossary for the changeset, provides brief jargon-free per-commit summaries alongside syntax-highlighted inline diffs, and processes sign-offs or inline revision feedback. Use when the user asks to review changes, prepare a PR/changeset, split commits for review, or address Emacs review feedback."
---

# Interactive Code Review Workflow in Emacs

Use this skill to turn any working-tree diff or branch changeset into a
structured, commit-by-commit interactive review inside Emacs — complete with
atomic commits, global + per-commit clickable architecture diagrams, Magit
diffs, inline annotation cards, and a tight sign-off / revision loop.

## Phase 1 — Decompose into Clean, Logical Commits

1. **Inspect current git state**:
   - Run `git status`, `git diff --stat`, and `git log --oneline -n 10` (or
     `git log <base>..HEAD` when on a feature branch).
   - Never rewrite commits that have already been pushed to a shared remote
     unless the user explicitly asks.
2. **Split uncommitted or monolithic changes when needed**:
   - If the working tree has uncommitted changes spanning multiple logical
     concerns (or a single messy WIP commit), decompose them into an ordered
     stack of **atomic, self-contained, narratively ordered commits**:
     1. Foundations / core data structures / pure modules
     2. Integration / wiring / IPC / MCP / API surface
     3. Skills, UI glue, docs, and tests (or co-locate tests with each commit
        where that keeps every commit independently green)
   - Use hunk-level staging (`git apply --cached`) whenever a single file spans
     multiple logical commits so each commit stays focused and clean.
   - Verify syntax/tests remain green on the resulting stack.
   - If the branch already has a clean commit stack (`<base>..HEAD`) and a
     clean working tree, keep the commits as-is and move directly to Phase 2.

## Phase 2 — Build Global Change Anatomy, Glossary & Per-Commit Briefings

1. **Ground every link and location in exact `file:line` targets**:
   - Locate exact 1-based line numbers for every symbol referenced in the
     global overview diagram and walkthrough stops. Never fabricate line numbers.
2. **Global Overview Diagram + Dedicated Glossary**:
   - Draw one crisp, ~75–85 column Unicode architecture diagram showing how the
     **entire changeset** fits together across layers/subsystems, with clickable
     `overview_links` (`{match, file, line, color}`).
   - Provide a dedicated **`glossary`** (`[{term, definition}]`) defining any
     new types, passes, helper concepts, or commit-local terminology upfront in
     plain, precise language so the reviewer never hits undefined jargon.
3. **Per-Commit Briefings (concise text, no per-commit diagrams)**:
   - For every commit in `<base>..HEAD` (oldest to newest), provide:
     - `sha`, `subject`, and `files`.
     - `summary`: a **brief, precise, easy-to-read** explanation of what the
       commit changes and why. Get straight to the point and avoid relying on
       terminology local to the commit (define any new terms in `glossary`).
     - Optional commit-specific `glossary` entries (`[{term, definition}]`) for
       terms introduced in that commit.
     - Optional `stops` (2–4 key locations with brief notes/annotations) for
       non-trivial commits. Do **not** generate per-commit architecture diagrams
       unless the user explicitly asks for one.
4. **Launch in Emacs & Arm Zero-Copy-Paste Listener**:
   - Call `emacs_register_session(label="<short review title>", repo="<repo>")`
     if not already named, then call `emacs_start_review` with `title`, `repo`,
     `base`, `overview_diagram`, `overview_links`, `commits`, and `raise: true`.
     (`emacs_start_review` automatically records this session as the review's
     owner so pressing `S` routes back here even with multiple terminals open.)
   - If the user is actively reviewing now, you can call **`emacs_wait_event`**
     (pure MCP, with `notifications/progress` keepalives) so pressing `S` in
     Emacs wakes this session directly with zero copy-paste; otherwise leave
     the session idle (pressing `S` copies the handoff prompt cleanly).
   - Tell the user the commit stack is ready in `*neon-review*` (and mirrored in
     the `*neon*` sidebar pane) and remind them of the review keys:
     - `RET` — inspect commit side-by-side (per-commit diagram + syntax-highlighted inline commit diff)
     - Inside the inline diff buffer: `n`/`p` next/prev hunk (auto-hops across files), `f`/`b` next/prev file, `c` add inline comment at point/selection, `a`/`x` approve / request changes, `d` raw Magit diff, `e` edit
     - `w` — annotated walkthrough (`M-]` / `M-[`), `o` — overview, `A` — approve all, `S` — submit review & copy handoff prompt

## Phase 3 — Refinement Loop (Addressing User Feedback)

When the user says they submitted feedback, left comments, or wants you to
check their review:

1. **Pull feedback**:
   - Call `emacs_review_feedback` to inspect `overall_verdict`, per-commit
     `status` + `verdict_note`, and every open inline comment (`id`, `commit`,
     `file`, `line..end_line`, `snippet`, `text`).
2. **If `overall_verdict == "approved"`**:
   - Confirm all commits are signed off and ask if they'd like to push, open a
     PR, or run final checks.
3. **If changes were requested or open comments exist**:
   - Address every open comment and `changes_requested` commit thoroughly.
   - Re-run verification/tests to ensure everything passes.
   - Keep the commit stack clean:
     - On unpushed local commits, amend `HEAD` or apply `git commit --fixup <sha>`
       followed by `GIT_SEQUENCE_EDITOR=: git rebase -i --autosquash <base>` so
       fixes land directly inside the logical commit they belong to.
     - If commits are already pushed, create clean follow-up fix commits instead
       of rewriting shared history.
   - Call `emacs_resolve_review_comments` with the addressed comment IDs and a
     brief `resolution_note`.
   - Call `emacs_start_review` again (`preserve_approvals: true`) with updated
     SHAs, diagrams, and stops so already-approved commits stay green (`✓`) and
     the revised commits are ready for quick re-review and sign-off.
