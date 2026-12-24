# Files and packages

Packages import downward only: `editor` (src/) -> `mdview` -> `textedit` -> `gfx`, with
`markdown`, `buffer` and `syntax` below them (gfx uses syntax for theme colors and
`listing` to find fonts; syntax imports `buffer` and `uitime`). For language
servers, `editor` -> `langs` -> `lsp`: `lsp` imports only core, `buffer`, `process`,
`savefile`, `safejson`, `localpath` and `owned`; `langs` (the app's servers, documents,
problems and requests, no UI) imports `lsp`, `textedit`, `buffer`, `toml`, `owned` and `uitime`, and reaches
the app only through `langs.env` (lsp.odin). `git` imports `process`, `trash`,
`owned`, `diff` (line endings) and vendor/libgit2; `herdr` imports `process`, `safejson`,
`owned` and `uitime`; `term` imports `herdr` and `process` (a shell's startup info and
environment); `toml` imports `safejson`; `words` imports `buffer` and `textedit`; `plugins` imports `process`,
`toml`, `uitime`, `syntax`, `diff`, `markdown`, `safejson`, `owned` and vendor/luajit,
reaching the app only through `plugins.env` (plugin_host.odin); `cli` (the command line,
before SDL starts) imports `ipc`, and `console` (typo.com) imports `cli`; `savefile` and
`listing` import `longpath`, `savefile` also `process`; `recovery` imports `savefile`,
`longpath` and `process`. `process`, `fuzzy`, `ipc`, `diff`, `trash`,
`longpath`, `localpath`, `safejson`, `owned`, `uitime`, `detached` and `bom` (used by the app, `git`
and `lsp`) stand alone.

```
src/                 package editor: the app
  main.odin          App state (global `g`), SDL callbacks, frame loop, deferred actions
  launch_folder.odin Leaving the folder typo was started in, its paths made absolute
  render_device*.odin  The renderer's GPU device reset or lost: rebuilding the GPU side
  keymap.odin        Commands, default bindings, chords (keys or mouse side buttons)
  settings*.odin     Settings model and files (settings_file.odin: saving, in place);
                     the settings window (its page, state and controls, servers,
                     plugins)
  config_io.odin     The config thread; state_file.odin what a window changes in state.json
  detached.odin      Threads nobody waits for (`start_detached`) or only so long
  project.odin       The project and its .typo folder; session.odin its saved state
  layout.odin        Window layout: caption strip, "Main" (sidebar, panes), status bar
  window_frame*.odin typo's caption strip, the system's hit test and size loop
  ui.odin            Widgets, hit tests (clicked, pointer_in), transition, tooltips
  render.odin        Clay render commands -> gfx calls; text measurement
  scrollbar.odin     Scroll bars, list_scrollbar, wheel routing
  sidebar*.odin      The sidebar, RECENT, its width and side
  file_icons.odin    Files' icons by name and extension (the table)
  panes.odin         Panes: split tree, shelf, drops, dragging, pane UI, focus
  editor*.odin       Editor state, keys and commands; its per-frame update and drawing
  document.odin      An open file's document, shared by its views
  text_gaps.odin     Rows between a text view's lines that aren't text
  text_view.odin     TEXT_KIND
  md_env.odin        mdview.env
  terminal*.odin     Terminals: session, rows, drawing, input, persistence, programs
  dialog.odin        In-app dialogs, the unsaved-changes flow
  session_end*.odin  The system logging off, shutting down or having typo closed
  context_menu.odin  Right-click menus; file_menu.odin the File menu and its button
  rename.odin        Renaming in place, naming new files
  line_edit.odin     Single-line text fields; text_area.odin multi-line
  caret_motion.odin  The animated caret in the app: what has the keys, each owner's
                     carets (the motion itself is gfx/caret_motion.odin)
  fs_*.odin          File operations (to the trash), the watcher thread, showing a
                     file in the system's file manager, where a path really leads
                     (`resolved_path`, holding nothing open), deleting a folder for
                     good (`remove_tree`)
  file_*.odin        Loader and writer threads; opening and saving; changes on disk
  unsaved_*.odin     Copies of unsaved text, and offering them after a crash
  finder.odin        The finder; find*.odin find in a pane; goto_line.odin go to line
  command_palette.odin  The command palette (a finder source)
  workspace.odin     Lazy file tree (listed on a thread), folder dialog
  recent.odin        Recent files; project_picker.odin recent projects
  foreground_*.odin  Handing the front to a window this typo started
  ipc_open.odin      `typo <file>` from typo's terminals, the window's side
  control*.odin      `typo ctl`, the window's side
  lsp*.odin          Language servers in the app: responses, symbols, completion,
                     rename, workspace edits, hover, the status bar item
  word_completion.odin  Each editor's words for completion
  zoom.odin          Zoom per pane
  git_*.odin         Git in the app, the Git pane, change marks, inline diffs, the
                     sidebar menus' Git items; diff_*.odin the diff pane, its loader
  plugin_*.odin      Plugins in the app: the host frame, the API table, plugin panes,
                     their widgets, selecting in them
  perf*.odin         Perf suite (phases in PHASES)
  *_test.odin        App tests, named after what they cover
src/gfx/             Drawing: primitives, clips, overlays, selections, scroll bars, text
                     and fonts (bundled IBM Plex, Instrument Sans, Lucide icons), themes,
                     icons, box glyphs, the animated caret's motion
src/textedit/        Editing core: View, Kind, selections, apply, undo, multi-cursor,
                     columns along a line (line_cols.odin)
src/mdview/          Rendered Markdown: kind, layout, tables, code blocks, drawing,
                     editing keys, links and images, per-line heights
src/markdown/        Incremental parser, inlines, HTML (spec suite), text view colors
src/buffer/          Piece table (treap), stores that never move, undo, snapshots
src/syntax/          Highlighter: tree-sitter (Odin, TOML; re-parses on a thread, the
                     frame waiting at most 1 ms for it, as in Zed; old trees freed on
                     a thread), line lexer (others). What typing decides by (strings,
                     comments) comes from `highlight_exact`: while a re-parse is under
                     way, what the tree is behind on is lexed, never waited for, from
                     lexer states kept for the text (`Exact_Lex`), so a keystroke's
                     carets lex the text between them once
src/term/            libghostty-vt bindings, Session and backends, programs under a shell,
                     shell command lines (a shell's name, one running a command, a
                     program and its arguments quoted for a shell), the shell setting
                     resolved to its program's path on a thread
src/herdr/           herdr-core client: framing, protocol, client threads, hc, sandboxes
                     (private sessions for tests; they set HC_SESSION process-wide)
src/langs/           The app's language servers, no UI
src/lsp/             LSP client: registry (LANGUAGES, SERVERS), installs, the client's
                     thread, connections, lookups, edits, positions; fake_server/
src/git/             Repository (libgit2), worker thread, git command line
src/plugins/         Lua plugins, no UI: discovery, a state and thread each, sandbox and
                     limits, manifests and settings, UI trees (highlighted code,
                     Markdown, diffs), processes; builtin/ (the Agent pane, ACP)
src/process/         Child processes without a console window, job objects, PATH lookups,
                     programs by full path (never from the current folder)
src/ipc/             A typo's endpoint: messages, server, named pipe/socket, projects
src/cli/             The command line before SDL starts: typo's arguments read as UTF-8,
                     help and version, places (file:line:col), `typo <file>`, --wait
                     and `typo ctl` sent to a window, the console they print to
src/console/         typo.com, the console front of a release build on Windows
src/diff/            Line diffs (Myers), side-by-side rows, changed words, line endings
src/savefile/        Writing a file without losing it (links, permissions, attributes);
                     moving one without replacing another (`move`); ending saves a crash
                     left half way (`recover`); taking a file another process may
                     want too (`take`); a text's hash in pieces (hash.odin: never
                     core's streaming XXH3 directly, wrong for some lengths before
                     Odin 2026-12)
src/recovery/        The copies of unsaved text on disk: names, format, whose they are,
                     expiry
src/longpath/        Paths past MAX_PATH for Win32 and core:os calls (the long form)
src/listing/         Listing folders without opening each file (FindFirstFileW on
                     Windows), in the tree's order, and walking a folder's files
src/fuzzy/ words/ toml/ trash/ uitime/   Scorer; document words; TOML reader (with
                     each key's and header's place) and editing in place; the
                     system's trash from any thread; a feature's UI-thread share
src/owned/           Owned strings: replacing one (`set_string` in the app), copying
                     and freeing lists of them
src/testlist/        A test binary's list of its tests, for build.py to split them
src/bom/             A file's UTF-8 byte order mark, kept out of its text
src/localpath/       Paths written in content checked before anything looks at them:
                     local files, or the base's own share, and no link on the way to
                     another machine
src/detached/        Threads that free themselves, once their starter let go of them
src/safejson/        JSON from outside: how deep and big it is before core's parser
                     (which recurses) sees it, reading it a field at a time
vendor/              clay-odin, tree-sitter* (do not edit); sdl3 bindings pointed at the
                     static libraries; libgit2 bindings and license; luajit bindings
ref/clay_docs.md     Clay API reference
docs/                Design notes (terminal_persistence.md: herdr-core's protocol;
                     plugins.md: the plugin design and what is built)
```
