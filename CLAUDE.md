# typo

A code editor in Odin: SDL3 + SDL_ttf (window, text), Clay (layout), tree-sitter plus a
fallback lexer (highlighting), libghostty-vt (terminal), a Language Server Protocol
client (src/lsp), Git through libgit2 and the git command line (src/git), and Lua
plugins on LuaJIT (src/plugins).
Developed on Windows.

## How to work

- **The UI thread does only UI.** Anything that waits, parses, spawns, searches, walks
  files, writes logs or does file IO runs on another thread and hands over finished
  results, even if each is "only a few ms". Give such features a perf limit on their
  UI-thread share per frame (a thread-local `uitime.Share` its procs start with
  `uitime.timed`, read by perf.odin like `langs.ui_share` and `lsp_limit`), not just
  frame time.
- **Edit source with the Edit/Write tools**, not shell or Python scripts, so the style
  hook (`.claude/hooks/check_style.py`) runs. If it doesn't report back, run it on the
  files after a batch of edits.
- **Ask before reinventing.** Before writing something general (parsers, lexers,
  grammars, format handling), look for an established option (what Zed, Helix, Neovim
  use) and present options with a recommendation.
- **Test editing through keys.** Replay real keystrokes through the key handlers, cover
  the basics (letters, spaces, tabs, Enter, Backspace on every kind of line), keep
  invariants strict, and confirm a new test fails with the fix switched off.
  Width-dependent behavior also needs a real-font check (perf suite).
- **Don't commit unless asked.** If a file changes unexpectedly, ask rather than revert.
- **Perf noise:** the user runs heavy apps in the background. A result just over its
  limit in unchanged code: rerun once before investigating.

### Testing the running app

- **Never open typo in the foreground.** A test instance always runs with
  `TYPO_BACKGROUND=1` set (`g.background`: shown without activating, sent behind other
  windows, never raised, as the perf suite's window is), so it never takes the
  focus from the user. No plain `build.py --run` or launch without it. A debug build is
  a console program, so launch it into your own console, never a new one:
  `Start-Process <exe> -NoNewWindow -PassThru -RedirectStandardOutput <log>
  -RedirectStandardError <log>` (a new console window would come to the front).
- The user usually has their own typo open. Launch test instances with
  `Start-Process -PassThru` and target only that PID (screenshots, Stop-Process).
- Synthetic keys (SendKeys) and posted mouse messages don't reach SDL. Show states
  through launch arguments (`typo -t <folder>`, `typo <file>`), a project's
  `.typo/session.json` (it can restore a Git pane) or perf phases. From a shell inside
  typo (`TYPO_IPC` set), `typo <file>` opens in that window: add `--new`.
- Screenshots: user32 `PrintWindow(hwnd, dc, 2)` on the test window's handle (it works
  on a window behind others), bitmap sized from `GetWindowRect` in a DPI-aware process
  (`SetProcessDpiAwarenessContext(-4)` first), not `CopyFromScreen` (it grabs whatever
  is on top).
  Check new UI with a copy of the user's settings.toml too.
- Never modify the user's real settings.toml (%APPDATA%\typo\settings.toml); point
  `TYPO_SETTINGS` at a scratch file (with `[lsp.<name>] path = ...` entries for servers).
- herdr-core (`hc`, %LOCALAPPDATA%\Programs\herdr-core) runs the user's own agents:
  never stop, restart or update their core, touch terminals you didn't start, or run
  hc from your own shell without a private `HC_SESSION` (it starts their core with
  your environment if it is down). Experiments and tests use a private session
  (`herdr.sandbox_begin`: `HC_SESSION` and scratch `XDG_STATE_HOME`/`XDG_CONFIG_HOME`),
  stopped at the end; a `herdr.Client` keeps to the session it was started in, so it is
  started after `sandbox_begin`. From a pinned terminal (`HC_TERMINAL_ID` set, the core already
  up) Claude may start its own children in the user's core (`hc run --bg`, always
  named, ended with `hc kill` + `hc rm` once done) for slow work or helpers the user
  can watch; it never reads or sends to terminals it didn't start unless asked, and
  tests still use a private session. The user's settings use `[terminal] backend =
  "herdr"`: a test instance on a copy of them sets `backend = "local"`, or it opens
  terminals in their core.
- Real language servers on the dev machine: clangd and gopls on PATH; ols, rust-analyzer,
  ty, ruff, pyright, basedpyright in Zed's folders (%LOCALAPPDATA%\Zed\languages\<name>\...,
  ols in Zed\extensions\work\odin\ols-dev-*\). ols takes about 4 s to initialize on
  typo's source.

## Build and test

```
python build.py            debug build -> build/typo.exe
python build.py --run      build and launch (the user's; agents launch with TYPO_BACKGROUND=1)
python build.py --release  optimized build (on Windows also build/typo.com, the console front)
python build.py --install  release build, copied to %LOCALAPPDATA%\Programs\typo
python build.py --test     the style check (whole files), unit tests for every package
                           (TEST_PACKAGES), then the perf suite
python build.py --test git lsp   the style check and those packages' unit tests only
                           (src/git or git; src or typo is the app's)
python build.py --perf     perf suite only
python build.py --quick    unit tests and a quick perf run beside them (a few minutes;
                           also --test --quick, --perf --quick)
odin check src -vet-unused -vet-unused-imports    quick type check (after one build.py run)
```

- docs/notes/build.md has the rest: how dependencies are built, how tests are split
  into processes, and what each file in `patches/` changes. Read it before changing
  build.py, a dependency or a patch.
- Builds with Odin dev-2026-12 (the default) and dev-2026-09, not 2026-10 (it can lose
  writes made through `for k, &v in map`, #7737).
- Patches are made with `git diff` in `build/deps/<name>` and kept LF; `build.py`
  rebuilds the library when its patch changes. After changing `GHOSTTY_VERSION` run
  `test_abi_matches_manifest`.
- **Unit tests** on Windows run beside others of their package in other processes: what
  a test makes outside its process (temp folders, pipes, sessions) has the process's id
  in its name or is made with `os.make_directory_temp`. A test that leaks or frees
  badly fails; what it puts in a global it frees or puts back.
- App tests share `g`: one that uses it, or another global that changes, starts with
  `sync.guard(&app_state_lock)`.
- `--quick` runs every check without holding timings to their limits. Run the full
  `--test` before committing a change to what results measure.
- **Perf suite** (`src/perf.odin`, `PHASES`; perf_*.odin): scripted phases in a real
  window, failing on a check or a result over its limit. Phases drive the UI by setting
  `g.mouse_pos`, `g.mouse_pressed`, `g.right_pressed`, and keys through
  `handle_key_event` (`perf_press`, `perf_type`); a shortcut through `run_command`, or
  `perf_press_chord` when the key path is what is tested. `want_frame` reads back what a
  frame showed. A feature with a per-frame or per-keystroke cost gets a result; a UI
  behavior gets a check. `TYPO_PERF_PHASES=<a|b>` runs only phases whose names contain
  a part, with those they name in `Phase.needs`.
- Markdown specs: `src/markdown/testdata/spec_failures.txt` lists known failures; any
  other failure, or a listed example passing, fails (`-define:SPEC_WRITE=true` rewrites).
- `TYPO_SETTINGS` points typo at another settings.toml, with state.json beside it. Tests
  and perf phases use temp folders as projects.

## Architecture

This is the summary: what each part is and the rules that hold everywhere. **Before
changing a subsystem, read its file in docs/notes/**; when a change makes one wrong,
update it there, and keep this file short. docs/architecture.md has diagrams.

| File in docs/notes/ | What it covers |
| --- | --- |
| editing.md | views and kinds, documents, gaps, scrolling, edits, snapshots, zoom, find, fields, carets |
| files.md | opening and saving, crash recovery, paths, byte order marks, the tree's disk, the watcher |
| window.md | panes, the window frame, sidebar, dialogs, session end, finder, palette, menus, recents |
| settings.md | projects, session.json, settings layers, saving in place, settings window, config thread |
| terminal.md | terminals and ConPTY, herdr terminals, starting programs, box glyphs |
| lsp.md | language servers, their settings and installs, completion, hover, rename |
| control.md | `typo <file>`, the command line, `typo ctl`, permissions |
| git.md | libgit2 and git commands, the Git pane, diffs, change marks, inline diffs |
| plugins.md | the plugin host, plugin panes, the Agent pane (design: docs/plugins.md) |
| markdown.md | the Markdown parser and the rendered view |
| drawing.md | the GPU device lost or reset, fonts, fallback fonts |
| build.md | build.py, tests, the perf suite, patches |
| layout.md | which package may import which, and what each file is for |
| planned.md | planned directions, the user's LSP decisions, known LSP gaps |

Packages import downward only: `editor` (src/, the app) -> `mdview` -> `textedit` ->
`gfx`, with `markdown`, `buffer` and `syntax` below; `editor` -> `langs` -> `lsp`. `git`,
`term`, `herdr`, `plugins`, `cli` and the small packages don't know the app: `langs`,
`mdview` and `plugins` reach it only through their `env`. Check layout.md before adding
an import.

### Editing

- A file open is one `Document` (text, highlighter, server document, disk state); each
  `Editor` is a view of it. Code looping over open files loops over documents
  (`all_documents`); view state stays per view. An Editor must not move in memory.
- A `textedit.View`'s `kind` (`TEXT_KIND`, `mdview.KIND`, `AREA_KIND`) decides drawing,
  hit testing, movement, keys and the mouse. App code calls the kind and never branches
  on which it is.
- Edits go through `textedit.apply` or `textedit.apply_edits` (one undo step each). Code
  writing with `buffer.replace` takes the changes before it returns. Never call
  `buffer.take_changes` elsewhere: it drains them.
- A place kept in a text past the frame moves with its edits
  (`textedit.selection_through`). Every place that turns a line into a height or back
  goes through the gaps (`text_line_top`, `text_line_at`).
- Work on a document's text off the UI thread takes a `buffer.snapshot` and releases it.
- Never `buffer.read_alloc` a line per caret: use `Near_Text` and its walks, or
  `textedit.keep_lines` first. Columns along a line come from the `Col_Table`.
- Every single-line input is a `Line_Edit` drawn by `text_field`; multi-line, `Text_Area`.
- Carets don't blink. Every caret drawer goes through `gfx.carets_begin`,
  `gfx.draw_text_caret` and `carets_end`, so it animates.

### Files and paths

- Nothing waits on the disk on the UI thread: loader threads read, one writer thread
  saves, deletes and renames in order, a lister thread lists the tree's folders, and a
  watcher thread sees changes. What needs a file's text goes through
  `editor_when_ready`.
- Every file typo writes goes through `savefile.save`, which never loses the original.
  Only a path that isn't there (`.Missing`) opens as a new file; one the system won't
  describe is `.Error`, so a save never writes over a file that was there.
- Unsaved text is copied to %LOCALAPPDATA%\typo\unsaved (src/recovery) and offered back
  after a crash. Another running typo's copies and save records are never touched.
- Hashes and sizes are of a file's bytes; its text has the byte order mark taken off
  (`bom.strip`), and whatever writes puts it back.

### The window

- A `Pane` (editor, terminal, Git, diff or plugin) is a leaf of a split tree in
  `g.panes`; every change of place is a `Drop`. Panes float at their leaf's rect and are
  never reparented. Whatever holds a `^Pane` is cleared in `pane_close`.
- One dialog shows at a time (`dialog_show`). Closing, quitting and leaving a project go
  through the unsaved-changes flow (`resolve_unsaved`), which also asks about running
  programs and waits for git commands.
- On Windows typo draws its own caption strip (window_frame*.odin); `work_rect` starts
  below it. A new element whose empty space should drag the window goes in
  `BACKGROUND_IDS`, a popup reaching over the strip in `POPUP_PANELS`.
- The sidebar, finder, palette and menus list commands and files by the same helpers; a
  new command shows in the palette by itself.

### Projects and settings

- The folder open is the project, its data in `.typo/` (settings.toml, session.json).
  Both can come with a repository, so they are untrusted: `project_policy` says what a
  project's file may set, `session_sanitize` keeps a session to what typo could have
  written.
- `g.settings.x` holds the values in effect, worked out from the user's layer and the
  project's. Settings files are edited in place, so comments, unknown keys and other
  windows' changes stay. All of it is read and written on the config thread.

### Terminals and programs

- A `term.Session` is libghostty-vt plus a `Local` (pty) or `Remote` (herdr-core)
  backend; only session.odin's backend procs differ. Output is parsed on the UI thread
  within a budget per frame.
- ConPTY keeps its own copy of the screen, and ghostty's must stay row for row the same:
  be careful with anything touching resize, reflow or scrollback.
- A herdr terminal named by a session file is attached, typed into or killed only once
  the core shows it is typo's for this project (`herdr.Expect`).
- No program is found in a current folder, which can be a cloned repository: typo leaves
  the folder it started in, and children start by full path.

### Language servers

- `lsp` knows servers and the protocol, not editors. Each `lsp.Client` has a thread that
  does all JSON and converts offsets; the UI thread queues commands and takes events
  tagged with the document version. An answer about other text than the buffer's is
  dropped.
- Features are driven by capabilities, nothing coded per language. Servers come from
  `lsp.SERVERS` plus `[lsp.<name>]` tables in settings.toml.

### Command line, control and permissions

- `cli` handles the arguments before SDL starts; `typo <file>` and `typo ctl` reach a
  window through its endpoint (`TYPO_IPC`), only from its own terminals. A new control
  command gets a permission kind in `CONTROL_COMMANDS`, and its tests list it.
- Permission dialogs and a plugin's `decision` nodes take only the user's own input,
  never a control command's.

### Git

- libgit2 reads and changes the index in-process; the git command line commits, pushes,
  pulls and fetches. `git.Worker` owns the repository on its thread.
- Every change of the index goes through `git.change_index`, which keeps what other
  programs wrote meanwhile. Discarding checks files are still as the user was asked
  about them.
- A hunk's bytes come from `hunk_bytes` only. Diff and change mark work runs on loader
  threads, and is keyed so nothing changed costs nothing.

### Plugins

- Each Lua plugin has a LuaJIT state on its own thread, with memory and time limits.
  Its calls run from the `API` table with a capability check (`api_prepare`,
  `api_run`); its UI is a tree the app draws with typo's widgets.
- A permission prompt's allowing buttons are off unless all it allows is shown: a new way
  to cut or hide a node's text says so (`lose`, `question_cut`).

### Rendered Markdown

- `markdown.Doc` parses incrementally; `mdview` follows Obsidian's Live Preview. Syntax
  is hidden except where a selection touches it, so the caret is never in hidden text.
- Images, embeds and links look only at local paths (`local_path`, `may_look`), and
  images are refused by size before they are decoded.

### A frame (`app_iterate`, main.odin)

1. Apply what other threads handed over (`config_frame`, `file_load_frame`,
   `file_sync_frame`, `git_frame`, `diff_views_frame`, ...) and the pending `Action`,
   update focus, run `finder_frame` and `panes_frame` (drags, then each pane's frame),
   which read last frame's layout (`element_rect`, `pointer_in`) and handle the mouse.
2. `build_ui` (layout.odin) declares the Clay tree; editors and terminals are custom
   elements drawn by `draw_editor`/`draw_terminal`.
3. `render_clay_commands`, present, `free_all(context.temp_allocator)`.

- Nothing shows half ready: a new file isn't drawn (`Editor.shown`) until it has loaded
  and has real bounds (or `EDITOR_SHOW_WAIT` passed), and the window starts hidden until
  the first ready frame (`window_ready`: `panes_ready`, and the fallback fonts its
  text needs open, waited for as long at most).
- The loop sleeps when idle: `needs_continuous_frames` lists what keeps it awake; other
  threads call `wake_main_loop`.
- The GPU device can go (docs/notes/drawing.md): anything new made with the renderer
  joins `render_device_frame`'s rebuild.
- Strings used by a frame's render commands must outlive its drawing: per-frame strings
  use the temp allocator, and actions that change the panes are deferred via
  `g.pending` (`defer_action`). A click found while declaring a list that would free or
  replace what the list shows is only recorded, and applied before the next frame's
  panes (`clicked`, `chosen`).

## Clay

Use Clay before writing UI machinery; read `ref/clay_docs.md` and
`vendor/clay-odin/clay.odin`.

- **Animation**: `transition()` (ui.odin). Elements ease to new layout and colors;
  `Enter` fades or slides in. Needs a fixed id. Sets `g.animating` to keep frames coming.
- **No exit transitions**: an exiting subtree would be drawn from freed temp memory. To
  animate closing, keep declaring the element at its closed size until `element_at`
  reports it there, then drop it.
- **Fades**: `overlayColor` applies to everything inside, editor and terminal included,
  but not to floating children (Clay emits them as their own roots): give those the
  same overlay and transition.
- **Clipping changes layout**: Clay doesn't compress a clipping element's children
  along the clipped axis and grows its Grow children to their content, so a Grow list
  directly in a clipping panel never scrolls. Size what a clipping panel holds to the
  panel (`modal_at`'s pages are fixed; their lists are Grow inside them).
- **Nested clips and the pointer**: Clay's hit test checks an element's nearest clip
  only, so the text of a row that clips itself is found where the list or the pane
  cut the row off. A pane lets the pointer through outside its rect
  (`pane_captures`), so `clay.Hovered` and the system's hit test
  (`point_on_background`) see what shows there.
- **Clipping elements are few**: Clay's store of clip and scroll containers holds about
  100 (a changed list's old ones linger a frame); past that it fails with "out of
  bounds array access". Lists lay out only the rows in view, and a row clips its text
  through `row_clip()`, which stops clipping past `ROW_CLIP_BUDGET` a frame
  (`g.frame_clips` counts them).
- **Scrolling**: use `update_scroll_containers`, not `clay.UpdateScrollContainers`. The
  wheel goes to the topmost list registered with `wheel_scroll_list` (`list_scrollbar`
  does that) that has something to scroll, not to any clipping element.
- **Stacking** (floating zIndex): the sidebar and caption strip in the base layout,
  "WorkArea", leaving panes 1, panes 2 (maximized 4: `pane_layer`), find bar 5, go to
  line 6, popups (`modal`, finder, settings, recent projects) 100 (`POPUP_LAYER`; the
  settings' close button 101), hover 115, completion, signature and rename field 116, context menu
  and status bar popups 120, dialog 150, tooltips 300. A list's scroll bar thumb floats
  one above the layer of what holds the list, clipped with it (`clipTo`).

## Code style

Code should read like the author's own: airy, one idea per line, grouped into steps.
New and changed code follows this; existing code is brought in line when touched. The
style hook checks the width and `do` rules after every Edit/Write of a file in src/.

- **Width**: at most 100 columns, tabs counted as 4. Break a long signature or call
  with its arguments on their own lines and the closing paren on its own line; break a
  long condition at `&&`/`||`. A named intermediate value beats one long expression.
- **Steps**: a procedure that does several things puts a blank line between them
  (setup, the work, the result). A block of more than a few lines that is one step
  starts with a short label comment.
- **One-liners**: `if x do y` only when x is a single simple condition and y one simple
  statement or call (`if !ok do return`). Anything more gets a braced block, guard
  clauses included.
- **One thing per line**: one statement per line. Multiple assignment only for values
  that come together (`value, ok := ...`). Ternaries for simple picks, never nested.
- **Top level**: two blank lines between procedures; constants and fields that belong
  together are grouped and aligned. No procedures nested in procedures: a helper is a
  top-level `@(private = "file")` proc beside its user.
- **Comments**: short and plain, no trailing period on one-liners. A procedure gets a
  one-line description of what it does when the name doesn't say it all ("Returns the
  pane under the pointer, if any"). Inside, steps get labels ("// Close the files that
  were inside it"). A comment says why when the code can't ("// ConPTY keeps its own
  screen"). Trailing comments on struct fields are fine; `// --- Section ---` banners
  split long files. About the current code only (no history, benchmarks, rejected
  options, conversations).

Example (before, then after):

```odin
path_deleted :: proc(path: string) {
	for i := len(g.panes.open) - 1; i >= 0; i -= 1 {
		if i >= len(g.panes.open) do continue
		if e, ok := g.panes.open[i].content.(^Editor); ok && path_within(e.path, path) {
			pane_close(g.panes.open[i], ask = false)
		}
	}
	workspace_refresh(&g.workspace)
	finder_invalidate()
}
```

```odin
// After deleting a file or folder: its open files close, and the tree and the
// finder forget it
path_deleted :: proc(path: string) {
	// Close the files that were inside it
	for i := len(g.panes.open) - 1; i >= 0; i -= 1 {
		if i >= len(g.panes.open) do continue

		pane := g.panes.open[i]
		e, is_editor := pane.content.(^Editor)
		if is_editor && path_within(e.path, path) {
			pane_close(pane, ask = false)
		}
	}

	workspace_refresh(&g.workspace)
	finder_invalidate()
}
```

## Conventions

- Reuse helpers: `clicked`, `pointer_in`, `element_rect`, `gfx.rect_contains`,
  `gfx.draw_text`, `gfx.fill_rect`, `gfx.push_clip_box`, `Line_Edit` + `text_field` +
  `line_edit_event` (any text input), `modal` + `clicked_outside`, `dialog_show` (never
  a blocking native box), `resolve_unsaved` before closing files, `textedit.line_span`,
  `textedit.next_col`, `set_string`, `list_scrollbar` (with `SCROLLBAR_GUTTER` right
  padding and the layer of what holds the list), `list_reveal_row`, `list_row` (sidebar
  rows), `file_icon` and `folder_icon` (wherever a file is listed),
  `gfx.draw_text_caret` between `gfx.carets_begin` and `carets_end` (any caret, so
  it animates), `scroll_ease_step`, `WHEEL_LINES` and `WHEEL_COLUMNS`.
- New setting: a `Setting` value (with its section's others: `Setting`'s order is
  the window's and the file's), a `Setting_Values` field, a `SETTINGS` entry, a
  `setting_value` case, its place in `project_policy`; `heading` on the first
  of a group shown under a subheading. A setting moved to
  another section or key keeps its old path in `MOVED_SETTINGS`, still read. Long-list string
  settings set `picker = true` and fill `picker_options`; related number settings go
  in `picker_extras`. Code reads the values in effect (`g.settings.x`); a change goes
  to a layer (`g.settings.user`, or the settings window's `edit_values`), then
  `settings_changed` or `project_settings_changed`.
- New command: a `Command` value, a `COMMANDS` entry, a case in `run_command` or
  `editor_run_command`. A chord may name a mouse side button (`MOUSE_BUTTONS`); its
  press runs the command next frame on the pane under the pointer (`button_chord_frame`).
  The palette lists it by its name; if it needs a pane or an editor, put it in
  `PANE_COMMANDS` (command_palette.odin) or `EDITOR_COMMANDS` so the palette hides it
  where it can't run. One for Markdown files only goes in `MARKDOWN_COMMANDS`
  (mdview/commands.odin does the work): the palette lists it there only, and its chord
  may be another command's too, which keeps it outside Markdown files (Ctrl+B is bold
  there, Toggle sidebar elsewhere; `bindings_command`, `bindings_add`).
- Tooltips (`tooltip`, right after their element, with the command's key as its
  shortcut) appear where the pointer rested. Keys are shown in tooltips, not in the
  controls themselves.
- Pointer input goes through `ui_interactive` (via `clicked`, pane frame procs,
  tooltips); a new popup that blocks all or part of the window belongs there, and in
  `closes_on_press_outside` if a press outside closes it. While the dialog or context
  menu is open only their own UI (built with `g.in_popup`) reacts.
- A file or folder name typed by the user goes through `rename_path`/`create_path`,
  which refuse names the OS can't use; deleting goes through `ask_delete_file`.
- A file's path handed to a Win32 file call goes through `longpath.wide`, not
  `utf8_to_wstring` (the shell's calls excepted), one handed to core:os that can be
  long through `longpath.utf8`. Whether a file exists is told by an error that says
  it isn't there (`file_stamp`'s `.Missing`), never by any failure (`os.exists` is
  false for a network error too): creating a file that mustn't be there uses `.Excl`,
  renaming goes through `savefile.move` (never `os.rename`, which replaces), deleting
  a folder for good through `remove_tree` (not `os.remove_all`).
- A path content names (a document, a plugin, what a plugin shows, a plugin
  process's folder) goes through `localpath.resolve` before anything looks at it,
  then `localpath.links_stay_local` off the UI thread before the file is read
  (`local_path` and `may_look` in mdview, `plugin_full_path` for plugins).
- JSON from outside the process (a server's, herdr-core's, a control request, a file)
  is parsed through `safejson.parse` or `unmarshal`, never core's `json` directly: it
  recurses a level per array or object, so deep text overflows the thread's stack. A
  message refused must still be answered or fail its request (`receive_unreadable`).
  Core's parser refuses text with a byte that isn't UTF-8 (since Odin 2026-12), so
  what parses with it directly passes `safejson.decoded`, as `parse` does.
  The TOML reader holds files to the same depth (`toml.MAX_DEPTH`).
- Reading a file the user works on goes through `read_file_shared` (never blocks other
  programs), off the UI thread; opening one in an editor through `editor_open`, then
  `editor_when_ready`; writing one an editor shows through `editor_save`. Perf phases
  and tests that use a file's text at once open it with
  `open_loaded`/`editor_wait_loaded`, and wait for saves with `wait_for_saves`.
- A program is started through `process.process_spawn` (or a shell through
  `term.session_spawn`), by its full path; never `CreateProcessW` (or
  `os.process_start`) with a program named without a path. A relative path from the
  command line or the environment is made absolute in `launch_folder_leave`, as the
  current folder is System32 after it. A command typo runs in a terminal goes
  through `panes_run_program` with a `term.Shell_Command` (its program's full path,
  its arguments unjoined), never a command line joined from words: a shell would read
  a branch's or file's name. Tests of finding programs take
  `NoDefaultCurrentDirectoryInExePath` out of their own environment first (the shell
  running them may set it, and CreateProcessW honors it).
- Fonts (docs/notes/drawing.md): the interface uses `.Body`/`.SemiBold`/`.Bold`, editor
  and terminal `.Editor`/`.Editor_Bold`, rendered Markdown the `Md_*` ids. Measure with
  `gfx.string_pixels` or `text_width`; drawing anything but text outside gfx calls
  `gfx.flush_text` first; open and close fonts with `open_with` and `close_font` only.
- UI colors come only from `gfx.theme`, held to contrast floors by gfx/theme_test.odin:
  a new pairing of colors gets a check there.
- A thread nobody waits for is started with `detached.start` (`start_detached` in the
  app), never core:thread's `self_cleanup` or `run`: `thread.start` unlocks the
  thread's mutex after a quick one has freed itself, and what has the memory by then
  is damaged (a thread being started at the time never ran).
- Temp allocator for per-frame data; free owned data (tests use the tracking allocator).
- `@(private = "file")` for single-file helpers, `@(private)` for package internals.
