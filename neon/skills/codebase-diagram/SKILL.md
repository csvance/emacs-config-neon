---
name: codebase-diagram
description: "Visualize and navigate a codebase inside Emacs using zero-image, Catppuccin-colored clickable Unicode diagrams (`emacs_show_diagram` on the `emacs` MCP server). Use when the user asks to understand how a subsystem, compiler pipeline, call graph, data flow, or multi-file change works, or wants an interactive map of the code."
---

# Interactive Codebase Diagrams in Emacs

When explaining architecture, execution pipelines, type relationships, or how a
multi-file feature fits together, build a **live clickable map** in Emacs via
`emacs_show_diagram` instead of a static text wall.

## Procedure

1. **Ground every node in real code**:
   - Locate the actual files and exact 1-based line numbers for every function,
     struct, macro, or test you plan to show. Never fabricate line numbers.
   - Keep scope focused: 6–14 nodes per diagram is the sweet spot. If a system is
     larger, map the high-level flow first and offer to drill into a sub-diagram.

2. **Draw a clean, readable Unicode diagram**:
   - Line 1 is the diagram title (styled automatically as a bold heading).
   - Use rounded boxes (`╭───╮`, `│`, `╰───╯`) for clickable code nodes, square
     headers (`┌───┐`, `└───┘`) for major phases/layers, and `│` / `▼` / `──▶`
     for control or data flow.
   - Keep total width around **75–90 columns** so the diagram stays crisp even
     when split side-by-side with source code (the buffer disables line wrapping
     and line numbers automatically).
   - Keep node labels exact so `links[].match` binds cleanly to each symbol name.

3. **Wire every symbol as a clickable button**:
   - Pass `links` with `{match, file, line, color}` using consistent Catppuccin
     color roles:
     - `peach` / `green` — stage or phase banners (no `file` needed)
     - `blue` — primary entrypoints & pipeline functions
     - `yellow` — key structs, IR/data artifacts, or state containers
     - `teal` / `lavender` — supporting helpers & pass/config builders
     - `mauve` — test suites or entry scripts
   - Remind the user they can **click** any highlighted node (or press `TAB` /
     `S-TAB` + `RET`) to jump directly to `file:line` in the adjacent window
     while keeping the diagram open as a live navigation map.

4. **Compose with other Emacs tools when helpful**:
   - If the user wants a linear deep dive after inspecting the map, follow up
     with `emacs_start_walkthrough` across the same key locations.
   - If Emacs is not running, fall back cleanly to a concise Markdown/ASCII
     diagram in chat.
