# Planned directions

The architecture should allow these without rewrites:

- **Theming**: user themes from TOML would add `gfx.Theme_Spec` entries to `gfx.THEMES`.
  UI colors come only from `gfx.theme`. gfx/theme_test.odin holds every theme to WCAG
  contrast floors (`gfx.Floor`, in theme.odin) for what is drawn over what (body text
  7:1, secondary text and syntax 4.5:1, faint text, comments, status letters and
  terminal colors 3:1, a step lower on highlights) and keeps body text near black or
  white. A new pairing (a color drawn over another surface) gets a check there. The
  accent as text or an icon on a row is `accent_text`; a label on an accent or error
  fill is `on_accent`/`on_error`, the fill under the pointer `accent_hover`/
  `error_hover`. Derived colors meet the floors as they are made (`theme_from_spec`:
  the Git letters, the diff's word tint, the search match tint on the caret's line
  too). Each built-in theme names its upstream
  source; colors moved for contrast keep their hue, and their chroma unless the gamut
  or body text's chroma cap took some.
- **LSP features**: each is an `lsp.Feature` (`lsp.has_feature`), asked with
  `langs.send_request`, its result decoded on the client's thread (`answer_ui` in
  lsp/worker.odin, offsets converted there) and handled from `lsp_response`.
  `syntax.Highlight` is per byte, so semantic tokens can overlay it. Features stay
  generic: driven by capabilities, nothing coded per language.
- **LSP decisions (the user's)**: servers come from `lsp.SERVERS` plus `[lsp.<name>]`
  tables in settings.toml (no separate languages.toml); pointing typo at a program
  (`path`) is preferred over searching other editors' folders; a missing server gets
  Install, which runs an install command in a terminal (no managed downloads), lightest
  installer on PATH first; install commands in the table are only ones verified to
  install a working server; popular servers on by default (pyright + ruff for Python,
  tombi for TOML), alternatives off (ty, basedpyright, taplo, marksman). The user uses
  ty, ols and rust-analyzer.
- **LSP gaps** (candidates for next):
  - Rendered Markdown doesn't draw `View.problems` or provide `char_at`/`char_rect`,
    so hover, completion, signature help and the rename field don't show there.
  - Rename has no preview; a WorkspaceEdit that creates, renames or deletes files is
    refused (no resourceOperations); change annotations are ignored.
  - Snippets select only the first tabstop (Tab doesn't move on); commit characters
    aren't used.
  - Completion closes when any caret leaves the word (multi-caret); a crash isn't
    noticed while a child of the server still holds its stdout.
  - A program installed where PATH only reaches in new processes isn't found until
    typo restarts (Locate… covers it). Workspace settings and initialization options
    are only edited in settings.toml.
  - Wire request ids count from 1 and stay in i32: servers on Rust's lsp-server (ty)
    read them as 32-bit (the fake server ignores larger ids to catch this).
- **Settings mini LSP**: hover help and diagnostics for settings.toml, built on the
  SETTINGS/COMMANDS tables, are planned (positions from `toml.Document.spans`);
  that's why typo writes no comments of its own (the user's stay).
- **One file in several panes**: done for an editor pane and a diff's right side
  (`Document`). Nothing opens a second editor pane on a file yet; the documents
  allow it. TEXT_KIND finds its Editor with `container_of`
  and `md_view` points into it, so an Editor must not move.
- **CSV view**: a new `textedit.Kind` in an editor pane. The table cell code
  (`Table_Cell`, cell lookup, rectangle drag, `replace_cells`) is private to mdview and
  reads the Markdown doc; move it to a shared place, over a source of rows, first.
- **Several windows** (dragging panes between them): typo has one window, with one
  `g`, renderer, text system and Clay context. Several would need per-window state
  (renderer, gfx caches and atlas, Clay context, panes and layout, focus) split from
  what the process shares (settings, language servers, documents). Keep new
  window-wide state in `g` grouped so it can move into a per-window struct.
- **Window frame elsewhere**: `window_frame_hit` is platform-free; Linux and macOS
  could use it through SDL's `SetWindowHitTest` (macOS likely keeping its own buttons).
