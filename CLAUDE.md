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

- On Windows `build.py` and what it starts run below normal priority (`lower_priority`),
  so typing in a terminal meanwhile stays responsive; the perf suite and `--run` get
  `NORMAL_PRIORITY`.
- `build.py` builds the dependencies as static libraries, all at once
  (`build_dependencies`), and fetches the ConPTY files `src/term/pty_windows.odin`
  embeds. Fonts and the icon (`assets/`) are embedded: the executable is the only
  runtime file. Its manifest (assets/icon/typo.manifest, through typo.rc) declares
  `longPathAware`: where the machine's LongPathsEnabled policy is set, every call
  takes paths past MAX_PATH, core:os's and the libraries' included.
  - tree-sitter: `zig cc` with an explicit baseline target (the MSVC ABI on Windows),
    using the pinned Zig that also builds libghostty-vt. It is rebuilt when the sources'
    contents, the flags or `TS_SOURCES` change (`build/obj/tree_sitter.txt`).
  - SDL3/SDL3_ttf and libgit2: CMake with Ninja, in the environment of Visual Studio's
    vcvars64.bat (found with vswhere: cmake, ninja and cl needn't be on PATH).
  - LuaJIT (`LUAJIT_COMMIT`): its own `msvcbuild.bat static` in that environment (make
    elsewhere), built in its source tree.
  - Each dependency writes `build/obj/logs/<name>.log`, replaced only when it builds; a
    failure prints the end of its log.
  - Stamps hash patches with LF line endings (`.gitattributes` keeps them LF), and the
    clones in `build/deps` have `core.autocrlf=false`, so a patch's stamp is the same
    in every checkout.
- On Windows Odin links into `LINK_OUT` (`%TEMP%\typo_build\<hash of the repo path>`)
  and build.py copies the finished file to build/ (`copy_linked`): a linker writing
  straight into a synced folder takes seconds longer. The old executable is replaced
  whole or, when it is running or held, stays, and the build fails saying so.
- typo builds with Odin dev-2026-09 and dev-2026-12. What differs is picked where it
  is used (`INFO_POINTERS` in lsp/json_write.odin, `ODIN_VERSION` in
  `mdview.scale_pixels`): drop the older side once nobody builds with it. Not with
  2026-10: it can lose writes made through `for k, &v in map` (#7737).
- libgit2 (`LIBGIT2_VERSION`, patched; bindings for what typo uses and its license in
  vendor/libgit2) is built with nothing that reaches the network (the git command line
  pushes, pulls and fetches) and its bundled zlib, regex and http parser, as a build
  type of its own (`Optimized`): MSVC's Release flags include /GL, which makes every
  link redo link-time code generation.
- `--test` and `--perf` first build `build/fake_lsp`, a language server for tests
  (src/lsp/fake_server; its header lists what it answers and its flags), used by the
  lsp tests, the app's lsp_test and the perf suite's language server phase. The perf
  binary builds meanwhile, beside the unit tests.
- Unit tests run `TEST_WORKERS` packages at a time; executables and each package's log
  go to `TEST_OUT` (`%TEMP%\typo_tests\<hash of the repo path>`; a synced folder can
  lock a freshly linked name), a line each as they finish. A failed package's log is
  printed whole, a passed one's warnings. The builds and their times end the run.
- On Windows `SPLIT_PACKAGES` (src, src/term) run their tests in several processes of
  one executable, one thread each, a batch of tests at a time (`test_split`). The names
  come from the array the compiler gave the runner, which the package's
  `test_every_test_listed` finds in the executable (src/testlist); the run fails if the
  processes' counts don't add up to it, and names the tests a process that crashed,
  hung (`SPLIT_LIMIT`) or ended early left. So a test runs beside others of its package
  in other processes: what it makes outside its process (temp folders, pipes, sessions)
  has the process's id in its name, or is made with `os.make_directory_temp`.
- A test that leaks memory or frees it badly fails (`TEST_FLAGS`'
  `ODIN_TEST_FAIL_ON_BAD_MEMORY`; pass it to a plain `odin test` too). Each test has an
  allocator of its own, so what a test puts in a global it frees or puts back itself.
- App tests share `g`, and a plain `odin test src` runs them on several threads: one
  that uses it, or another global that changes, starts with
  `sync.guard(&app_state_lock)`. The helpers that change `g` (making an editor) fail a
  test that doesn't hold it (`expect_app_state_held`).
- A perf suite passes only if its log ends with its summary's last line
  (`perf_cut_short`), whatever it exited with: one stopped from outside (an
  antivirus) can exit with 0. `build_test.py` tests build.py's own steps, with
  stand-ins for the programs, beside the unit tests of a run of every package.
- `--quick` builds the perf binary with `-o:minimal` (build/typo-perf-quick, seconds
  instead of a minute or more) and runs it with `TYPO_PERF_QUICK=1` beside the unit
  tests: every check, but results aren't held to their limits (the summary counts
  those over), and phases with only timing results (`Phase.timing`) are skipped. Run
  the full `--test` before committing a change to what results measure.
- Patched dependencies (patches made with `git diff` in `build/deps/<name>`; `build.py`
  rebuilds the library when its patch changes; keep `patches/*.patch` LF):
  - `patches/sdl.patch`: `SDL_RENDER_DIRECT3D11_BLIT_MODEL`, a blit-model swap chain
    for Direct3D 11 (set in `create_renderer`). Flip-model presents aren't synchronized
    with the window's size, so on an integrated GPU the content trailed the edges
    during a live resize. A present failing with `DXGI_ERROR_DEVICE_RESET` recovers
    the device as `DXGI_ERROR_DEVICE_REMOVED` does, in Direct3D 11 and 12
    (Microsoft's DeviceResources does both). The renderer property
    `SDL_PROP_RENDERER_D3D11_TEST_DEVICE_REMOVED_NUMBER` (1, or 2 for a failed
    recovery) makes the next present act as though the device was removed, for the
    perf suite; a property, as a hint could come from the environment.
  - `patches/sdl_ttf.patch`: glyphs at quarter-pixel positions with text measured as
    it is drawn (`Glyph_Pixel_X`); `TTF_SetFontHinting` really enabling subpixel
    rendering and `TTF_SetFontSubpixelPositioning` working whatever the hinting
    (`gfx.glyph_fit`: the editor font light-hinted, other fonts unhinted, as FreeType's
    hinter can close a bold i's dot onto its stem); `TTF_SetFontCoverageTable` (per-font
    gamma and contrast); glyph images exactly the box they are stretched over
    (`Glyph_Padding`); `TTF_SetFontCellAdvance` (whole-cell advances for the editor
    font); `TTF_SetFontLCD` (FreeType's LCD rendering, `TTF_IMAGE_LCD`, drawn in two
    passes with custom blend modes, `target * (1 - coverage) + color * coverage` per
    channel, overlapping glyphs in separate layers, `LCDLayerFor`), queued and drawn by
    `TTF_FlushRendererText`, which `gfx.flush_text` calls before anything else is
    drawn, a clip changes or the frame is presented. Renderers without the blend modes
    get grayscale text (`renderer_has_lcd_blend`).
  - `patches/ghostty.patch`: when scrollback isn't pulled on resize (set on Windows),
    reflow also trims trailing spaces, as ConPTY does (see Terminal).
  - `patches/libgit2.patch`: an index entry's time matches a file's at the coarser of
    their resolutions (judged from the nanoseconds' trailing zeros), as JGit compares
    them, so a drive keeping milliseconds (Google Drive) doesn't make entries written
    with 100 ns stat-dirty. An entry is racy at the unit its times were compared at
    (a status, a checkout), and in whole seconds when the index is written (which
    smudges it if changed), as the file's time isn't known there. And
    `GIT_STATUS_OPT_UPDATE_INDEX_IN_MEMORY`: a status refreshes the stat data (only)
    of entries of files it hashed and found unchanged, in the index in memory, never
    writing it (a program in the background shouldn't take the index's lock, as
    git's --no-optional-locks advises), so only the first status after the index is
    read hashes them; typo's next index write keeps it (the index is read before
    every change only if its file changed). Only for files whose time is
    in a second before the index's: a racy entry is hashed anyway, and one written
    unsmudged would hide a change in its second from git, which compares whole
    seconds. On a synced work tree whose times drifted (Google Drive also changes
    creation times and moves modification times by milliseconds) libgit2 otherwise
    hashed those files at every status, as nothing rewrote the index. With
    `index.skipHash` (feature.manyFiles) libgit2 reads the index again at every
    status, so the refresh doesn't last there (`test_status_times_at_coarser_*`,
    `..._racy_at_the_unit_compared`, `test_index_write_smudges_*`,
    `test_status_leaves_racy_entries`, `test_refresh_keeps_the_entry`,
    `test_status_refreshes_the_index_in_memory`). And `git_index_write` refuses
    (`GIT_EMODIFIED`) to write over an index file that changed since the index was
    read or written, checked once it holds the index's lock, as git takes the lock
    before it reads: by the file's checksum, or its stamp when git wrote none
    (`index.skipHash`). Another program's change (git add in a terminal) between
    typo's read and write is otherwise lost (`git.change_index` reads again and
    redoes its change; `test_index_write_refuses_a_changed_file`).
- libghostty-vt is a pinned release (`GHOSTTY_VERSION`, Zig `ZIG_VERSION`) built from
  source with the patch. `GHOSTTY_PATCH = False` uses the release as it is (on Windows
  x64 its prebuilt library, linked with `-linker:lld` as MSVC's link.exe rejects its
  MinGW objects); `-define:GHOSTTY_PATCHED` lets tests that need the patch skip.
  `test_abi_matches_manifest` checks the bindings against the library's manifest: run
  it after changing the version.
- Markdown spec suite (`src/markdown/spec_test.odin`): CommonMark and GFM examples.
  `testdata/spec_failures.txt` lists known failures with reasons; any other failure, or
  a listed example passing, fails it. `-define:SPEC_WRITE=true` rewrites the list,
  `-define:SPEC_DETAILS=n` prints n failures.
- Perf suite (`src/perf.odin`, `PHASES`; bigger phases in perf_*.odin): an optimized
  build that opens a real window (unfocused, behind the others; events other than quit,
  wake-ups and display scale changes are ignored, and minimized from outside it is put
  back, `perf_window_minimized`), runs scripted phases and exits
  non-zero if a check fails or a result exceeds its limit. Phases drive the UI by
  setting `g.mouse_pos`, `g.mouse_pressed`, `g.right_pressed`, other mouse buttons
  through `mouse_button_event` and keys through `handle_key_event` (`perf_press`,
  `perf_type`). Chords match on the scancode: run a shortcut with `run_command`, or
  `perf_press_chord` when the key path is what is tested. `want_frame` reads back
  what a frame showed (into `Perf.read_back` for the next step). Every phase checks
  Clay reported no error and no frame drew `CLIP_LIMIT` clipping elements. A feature
  with a per-frame or per-keystroke cost gets a result; a UI behavior gets a check.
  `TYPO_PERF_PHASES=<text>` runs only the phases whose names contain it, or one
  of its parts between `|`, with "generate test files" and the phases they name in
  `Phase.needs` (what a phase builds on, such as the file an earlier one opened;
  a few still depend on more of the suite's order: give `needs` to one found).
  Output (perf_report.odin): a line per phase (its time and, in full runs, its
  result nearest its limit), a failed phase's lines in full, then the slowest
  phases and every failure; every line goes to the log it names
  (`TYPO_PERF_LOG`, `TEST_OUT/perf.log` from build.py). Colors only on a console
  (`TYPO_PERF_COLOR=0`/`1`, `NO_COLOR`). App log lines during a phase are kept with
  it (`report_app_log`).
- `TYPO_SETTINGS` points typo at another settings.toml (the perf suite uses a temp one);
  state.json (the project to reopen) is kept beside it. Tests and perf phases use temp
  folders as projects.

## Architecture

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

- **Paths from content** (localpath/): a path a document or a plugin names (an
  image, an embed, a wikilink, a link, `files.open`, `panes.open`) goes through
  `localpath.resolve` before anything looks at it, against the document's folder or
  the project's. Only this computer's files, or those on the share the base is on:
  a network path to another share (`\\host\share`, `//host`, mixed, WebDAV's
  `@SSL`), a device path (`\\.\`, `\\?\`, `\??\`), a device's name (`NUL`,
  `com1.txt`), a drive-relative path (`C:x`) and characters no file name has are
  refused, as Windows sends the user's NTLM hash to any host a path names and the
  redirector can wait tens of seconds. A path from the root (`\x`) is on the base's
  drive or share. `resolve` reads the string only; then, before the file is read or
  looked at and off the UI thread, `localpath.links_stay_local` (links_windows.odin)
  walks the path's folders below what it has in common with the base: a symbolic
  link or junction (any name-surrogate reparse point) is opened itself
  (`FILE_FLAG_OPEN_REPARSE_POINT`), its target read (`FSCTL_GET_REPARSE_POINT`) and
  walked in turn, and one leading to another machine or a device, or that can't be
  read, refuses the path (a relative target that stays local is fine; other
  reparse points, such as cloud files, are files). Elsewhere it allows all.

- **Views and kinds.** The editor shows its document through a `textedit.View`
  (buffer, selections, scroll, bounds) whose `kind` (`textedit.Kind`, a table of procs)
  decides drawing, hit testing, scrolling, caret movement, keys, typing, clipboard and
  the mouse: `TEXT_KIND` (text_view.odin), `mdview.KIND`, or `AREA_KIND` (text_area.odin,
  the Git pane's message box). App code calls the kind and never branches on which it
  is; a new view (e.g. CSV) is a new `Kind` with its state in `View.kind_data`. What
  every view shares (`move`, `key`, undo, multi-cursor, `copy_text`/`paste`) is in
  textedit.
- **Documents and views** (document.odin, docs/diff_editing.md): an open file is one
  `Document` (text, highlighter, Markdown parse, language server document, words,
  change marks, disk state, load, save); each `Editor` is a view of it (`using doc:
  ^Document`; `View.buf` points at the document's text): selections, scroll, kind,
  zoom, gaps. An editor pane and a diff's right side on one file share it. Every
  edit drains the buffer's changes as it is made (`textedit.apply` and the rest call
  `take_changes`), and `document_edited` updates the document once, then each view
  (its gaps, rendered Markdown, the other views' selections through
  `textedit.follow_changes`). The open documents are the panes' views'
  (`all_documents`, `document_with_path`, through `pane_editor`); the last view
  frees one. Closing a pane asks about unsaved changes only for a document's last
  view (`pane_loses_changes`); the unsaved-changes flow asks once per document.
  Code looping over open files loops over documents; an editor's view state stays
  per view.
- **Gaps** (text_gaps.odin): rows a text view shows between its lines that aren't
  text: an inline diff's removed lines, a diff side's filler. Each is above a line,
  rows tall (a fraction while easing), sorted with running sums, so `text_line_top`
  and `text_line_at` are binary searches; every place TEXT_KIND turns a line into a
  height or back goes through them (hit testing, carets, selections, marks,
  problems, change marks, line numbers). A gap holds to its line's start through
  edits (`anchor_through`: text inserted there pushes it along). Gaps ease open and
  closed (`gaps_step`), one above the view's top moving the scroll with it.
- **The scroll** is kept within the text every frame (`editor_update`), whether or not
  the pointer reaches the view: a reload under a dialog or a smaller font shortens the
  text. What works out lines from it still clamps them (`text_line_at`).
- **Scrolling sideways.** A kind's `sideways` gives how far its view scrolls and which
  part does; the editor clamps to it and draws a bar there (every scroll bar shares
  gfx/scrollbar.odin). TEXT_KIND scrolls as far as the widest line it has shown
  (`Widest_Line`), so a huge file costs no more than a small one. Drawing a line
  works out columns only in a window around those in view (`textedit.Line_Cols`,
  `COLUMNS_REACH` past each side, far enough that nothing beyond draws inside):
  its text, find's matches, selections, problems and carets are walked from the
  window's start with one cursor, and what lies outside it is skipped (a caret
  there isn't fed to the animated caret: it is out of view). A line of
  `COL_LONG_LINE` bytes or more has marks (a byte and its column) every
  `COL_MARK_STRIDE` bytes, made once for each version of the text and only as far
  along it as asked, kept in the editor's `textedit.Col_Table`; the window is found
  from the mark before it, and a problem starting before the window counted from
  the mark before its start. So a frame costs, for each line in view, up to a
  stride and the columns in view, and the first after an edit the walk to the
  view once. Up, Down, Page Up/Down, Home and Tab use the table too: a long line's
  text is read once while its carets and the line they move to are handled (the
  last `COL_KEY_TEXTS` lines read), and its columns counted on from one caret to
  the next, so many carets on a long line cost a pass over it, not one each.
  What a command needs of the text near a caret (word moves, Enter, brackets,
  strings, comments) is read a piece at a time (`Near_Text`, textedit/near.odin),
  the piece kept from one caret to the next (`Word_Walk`, `Quote_Walk`,
  `Bracket_Walk`); one that takes whole lines at every caret calls
  `textedit.keep_lines` first, so `line_text` reads each once. Never
  `buffer.read_alloc` a line per caret: temp memory is freed only once a frame.
  `text_exact_columns` counts every column from its line's start (the window the
  whole line, no marks, waves counted from their start), for the perf suite to
  check both draw alike. Rendered Markdown fits the pane; its code blocks scroll
  on their own (mdview/code.odin).
- **Wheel and touchpad** (`wheel_event`, scrollbar.odin): `g.wheel` is in notches. A
  touchpad sends fractions of a notch about every 16 ms, the system's momentum
  included, so input with fractions (`g.wheel_precise`, held `WHEEL_PRECISE_HOLD`)
  scrolls exactly as far: editors, diffs and lists move view and target together,
  each frame taking its part of what is left (`glide_take`, `GLIDE_EASE`), so any
  easing under way stays as it was; a notch eases (`SCROLL_EASE`). A terminal's
  history scrolls smoothly too (`terminal_scroll`): whole rows scroll ghostty's
  viewport and the rest shifts the grid up within its first row
  (`Terminal.scroll_frac`), the render state capturing the row below (overscan);
  at the bottom it rests on whole rows. A program reporting the mouse gets a wheel
  button per notch, a touchpad's too (as Windows Terminal), a full-screen one
  without arrow keys, its fractions added up (`program_wheel_steps`,
  `Terminal.wheel_rest`). Settings (the
  `[scrolling]` section): files, diffs and lists have `smooth_scroll`,
  `scroll_lines` and `touchpad_speed`, terminals their own (`terminal_smooth`,
  `terminal_lines`, `terminal_touchpad`);
  `wheel_amount` scales a touchpad's input, `glide_take` takes the smooth one.
  A gesture goes on to the list or view it began over (`wheel_takes`, called every
  frame by whatever the wheel scrolls), until the wheel rests `WHEEL_GESTURE` or the
  pointer goes elsewhere: nothing that comes under the pointer takes it. A card (a
  hover, a tooltip, the completion list) takes one begun on it if it has something to
  scroll, else what is under it does. While what is under the pointer scrolls (keys
  and scroll bars too), and after it until the pointer moves, no hover or tooltip
  opens (`tips_held`); scrolling a hover's text closes it.
- **Selections** are one padded, rounded shape each (`gfx.fill_selection`,
  `gfx.selection_look`). Both kinds draw what goes behind the text, then the
  selections, then the text.
- **Markdown files** also have `Editor.md` (`markdown.Doc`) and `Editor.md_view`
  (`mdview.View`), connected by `mdview.attach`; `mdview.set_mode` switches the kind.
  mdview reaches app state only through `mdview.env` (md_env.odin).
- **Edits** go through `textedit.apply` (every selection, one undo step) or
  `textedit.apply_edits` (separate ranges, one undo step: completions, rename,
  reverts), which end with `textedit.take_changes`: it runs `View.on_edit`
  (`document_edited`) at once, whether or not a view of the document shows. Code
  writing with `buffer.replace` itself takes the changes before it returns. Never call
  `buffer.take_changes` elsewhere: it drains them. `buffer.version` counts changes. A
  place kept in a text past the frame moves with its edits from there
  (`textedit.selection_through`: a mouse selection's start, Go to line's carets).
  `textedit.normalize`, run after every change of the selections, is where places
  from outside (a server's problem, another view's edit) are held to the text.
- **Snapshots** (buffer/snapshot.odin): a buffer's bytes never move (the file as
  loaded, plus add blocks that double in size, no piece spanning two, in a
  reference-counted `Store_Memory`). `buffer.snapshot` copies the piece list and takes
  a reference, so any thread can read the text as it was while the UI thread edits,
  even after the buffer is destroyed; its holder calls `snapshot_release`. Work on a
  document's text off the UI thread takes one: a server's open, the reload diff, the
  word index, a save.
- **Opening and saving** (file_io.odin, file_load.odin): nothing waits on the disk on
  the UI thread. `editor_open` leaves the editor `.Loading` and queues a `Load_Job` for
  `LOAD_THREADS` loader threads, which read (`read_file_shared`), check for binary,
  hash, and build the buffer and highlighter (`syntax.highlighter_open` runs on any
  thread). Only a path that isn't there (`file_stamp`'s `.Missing`: the file, or a
  folder on its way on a drive that is there, not found) opens as a new file; one the
  system won't describe (a network error, access denied, a drive not mounted) is
  `.Error`, so a save never writes over a file that was there. `file_load_frame` takes
  the results (tagged with `Load_State.id`; stale ones
  are freed) and `load_landed` wires them up, then applies the editor's `When_Ready`
  (a jump's target, a heading, the session's caret and scroll): whatever needs a
  file's text goes through `editor_when_ready`. A loading pane is drawn empty, then
  says "Loading…" after `EDITOR_SHOW_WAIT`; keys and commands wait (`status != .Text`),
  Close works. A file over the `ask_above_mb` setting asks first (`Opening_Large`;
  Cancel puts back the file it replaced, `Load_State.replaced`); files over
  `LARGE_FILE_BYTES` aren't sent to language servers. `editor_save` queues a snapshot
  as a `Write_Job` for one writer thread (writes land in order; with the
  `trim_trailing_whitespace` setting a `Trim_Job` first finds the spaces there, which
  `trim_landed` trims as an undo step, searching again if the text changed; deleting the
  file meanwhile writes it untrimmed first, `saves_write_trimming`), written by
  `savefile.save` (a unique temp file, flushed, put in place with ReplaceFileW or
  rename; symlinks followed, permissions and attributes kept, files with hard links
  written in place (without a temp file only in a folder that takes no new files), and
  so is an original still there that can't be replaced, held open by another program,
  denied or on a file system that can't replace
  (`Replace_Outcome.Held`), the temp file kept until the text is in place. ReplaceFileW
  moves the original to a backup name of save's own, deleted after, so a replace that
  fails half way is finished or the problem says where both texts are; a file of
  save's own another program holds then is deleted later (leftovers.odin: only names
  made in this run, tried by the watcher's thread and as typo quits). A save is
  written down before it makes anything (savefile/journal.odin: a record in `saves`
  beside settings.toml, gone once nothing of the save's own is left), and the next start
  ends what a crash left half way (`savefile.recover`, on a thread of its own, files on
  other computers last). It never writes over a file that is there, as nothing tells one
  the save cut short from one changed since: it finishes a replace that had moved the
  file aside, deletes what a save that had ended left (`-done` records), and else keeps
  every text and says where, at each start until the notice is answered
  (`Saves_Cut_Short`). Only files a record names are ever touched, and a newer
  typo's record is left for it. A new file
  never replaces one made meanwhile, an original that can't be looked at is left
  alone, and a read-only one says so), hashing what it wrote and telling
  the watcher (`watch_file_synced`, which skips save's temp files); `save_landed`
  marks that text saved (`buffer.end_save`: edits since keep it modified). The writer
  also patches a file no editor has open (`Patch_Job`, only if unchanged), deletes
  (`Delete_Job`: to the trash, or permanently once confirmed, `remove_tree`) and
  renames (`Rename_Job`, after the saves asked before it, with `savefile.move`, which
  never replaces what has the new name; open files keep their path until
  `rename_landed`, the writer having a save asked meanwhile follow the file,
  `write_to_new_name`, and until then neither name can be renamed again,
  `rename_in_the_way`, and both open the same document, `name_while_renaming`). Every
  file typo writes (settings, a server's edits) goes through `savefile.save`. The unsaved-changes flow
  waits for writes (`unsaved_frame`); `io_destroy` finishes queued writes. Without the
  threads (unit tests), or from a thread other than the one that started them (another
  test's), a job runs at once on the calling thread.
- **Unsaved text after a crash** (unsaved_copies.odin, unsaved_offer.odin, recovery/):
  a document with unsaved edits has a copy in %LOCALAPPDATA%\typo\unsaved (elsewhere
  the system's state folder; beside settings.toml when `TYPO_SETTINGS` names it, so
  tests never reach the user's: `copies_path`; plain text; `keep_unsaved`, on by
  default; a project may only turn it off), made on a thread of its own, not the save
  writer (a slow save mustn't hold copies up): `COPY_REST` after the last edit,
  `COPY_EVERY` into steady typing, further apart for large texts (`copy_pace`; none
  over `recovery.TEXT_MAX`). Each is a new file (its number never given again), those
  before it deleted once it is whole. When one can't be written twice in a row the user
  is told once (`Copies_Failing`), again only after it worked. It goes once nothing is unsaved
  (`copies_frame`), and as the document closes or typo quits if the user chose to lose
  the text (`copy_wanted`, `Document.given_up`: the version of the text they gave up);
  however else that happens it stays. A file's name says whose it is (process id and
  start time, `process.still_runs`), so a running typo's are never touched, and
  `savefile.take` lets one typo only take over those of one that is gone (a plain
  rename can succeed for two at once on Windows). The looker thread looks for those at
  a start (after `savefile.recover`), and when a project or file opens, checks them
  (hash, `localpath`) and compares them with the disk. A document's newest copy that
  can't be read, or is a newer typo's, leaves that document alone, looked at again
  after `COPIES_LOOK_AGAIN` (its file named in a notice once that didn't help); only
  ones cut short are passed over. One question for a
  project's (`Restoring_Unsaved`) says when each text is from; of several copies of a
  file the newest is offered. Only the user's own input answers it, no key while they
  type and nothing for `ANSWER_SETTLE` after it shows, its buttons dimmed
  (`dialog_is_careful`). Restoring is an undo step over the text there is
  (`apply_hunks`), never a write, and waits while the unsaved-changes flow runs; if the
  file isn't the version the text comes from, saving asks first (`Disk_State.base`).
  Unanswered ones are given back and asked about again when the project or file next
  opens; those of other projects, and files on other computers, are named in a notice
  (`Unsaved_Told`). Discarded ones, older ones and those that ended typo `COPY_TRIES`
  times in a row (counted in the name; not while a session's restore mark is out) or are
  damaged are kept aside as `.unsaved.aside`. Any goes `recovery.KEPT_DAYS` after the
  user was first told of it (answered the question or the notice), never before: days
  counted in the file's name at each start, a week at most between two, so neither a
  wrong clock nor a changed file time deletes one early (recovery/expiry.odin). A file
  another program holds is deleted or set aside later (`finish_held`). Quitting waits for the threads only so long
  (`thread_ended`, as for the config thread). `copies_ui` is the UI thread's share
  (`copies_limit`).
- **A byte order mark** (bom/): a UTF-8 file's isn't text. Whatever reads a file or a Git
  version for its text takes it off (`bom.strip`, after hashing: hashes and sizes are of
  all the bytes), so offsets are in the text after it, and whatever writes puts it back:
  a save (`Document.bom`, following the file on a reload), a `Patch_Job`, and
  `splice_index`, by the staged version's own. A server's columns in a file it read
  itself count it (`lsp.after_mark`), and its edits there leave it (`file_edit`).
- **Long paths** (longpath/): Win32 fails on a path of MAX_PATH or more unless it is
  in the long form (`\\?\C:\...`, `\\?\UNC\...`) or the process is long-path aware
  (the manifest and the machine's policy), and core:os leaves paths as they are
  wherever the policy is set. So typo's Win32 calls take their paths from
  `longpath.wide`, and core:os calls on paths that can be long (savefile, the
  writer's jobs, creating and renaming) from `longpath.utf8`: as they are, or from
  `LONG_FROM` characters made absolute by the system (`GetFullPathNameW`) and
  prefixed, as Rust's and Go's file calls do. The shell's calls (the trash, Open in
  Explorer) keep plain paths: `SHCreateItemFromParsingName` takes a long one as it
  is and rejects the long form.
- **Panes** (panes.odin): each open file (`^Editor`), terminal (`^Terminal`), the Git
  pane (`^Git_View`) or a diff (`^Diff_View`) is a `Pane` in `g.panes.open`. Shown panes
  are the leaves of a split tree (`Tile`) filling `work_rect()`; terminals not shown
  wait on the shelf. Every pane floats at its leaf's rect, attached to the root
  (`work_rect` is in the window's coordinates), so changes to the tree only move and
  resize panes, animated, never reparented. Every change of place is a `Drop`
  (`drop_apply`, also run on a copy of the tree for the drag preview); a pane leaving
  fades out as an empty frame (`Leaving`). A pane clips what it holds: its header and
  body are laid out at least their minimum width (`PANE_HEADER_MIN`, `pane_body_min`)
  and at most the pane's. Splits keep each side its least size (`tile_min`: a pane's
  `pane_min_width`, the Git and diff panes' controls more than `PANE_MIN_SIZE`), for
  dividers too, so only a window too narrow for them all cuts a pane off. While
  they are built (`g.in_pane`) `ui_interactive` refuses the pointer outside the
  pane, under the maximized one or under a pane drawn over it: panes easing to
  their places overlap for a moment, and a later pane is drawn over an earlier
  one (`pointer_over_pane`; a press focuses the one on top, `pane_under_pointer`).
  Keys go to
  `g.panes.focused`, always a pane in view (`pane_focus` restores a maximized pane
  covering it); `pane_fill` says whether a pane is beside others, maximized or alone
  (the only pane shown is never maximized). Files from the tree or the finder open in
  place of the editor in use (`place_for`; the one replaced closes unless it has
  unsaved changes), else over the rest, and terminals under it, the rest being what
  the Git pane's column leaves (`Drop`'s `.Beside_Git`), so that stays as tall as the
  work area; files from the command line, `typo <file>` or a server's log open
  beside it (`panes_open_file_beside`). Split right and Split down (`pane_split`, Ctrl+\
  and Ctrl+Shift+\, or the buttons the focused pane's header shows while at least
  `PANE_SPLIT_MIN` wide, as VS Code and Zed show them on the active pane): a terminal
  gets a new terminal at that side; another pane opens the finder with `Finder.split`,
  and the file chosen opens there (a file shows in one pane only), Esc changing
  nothing. Element ids carry `Pane.id`; tree rows are keyed
  by path (`tree_row_id`), so a press matched against last frame's layout finds the
  same file after a re-sort. Whatever holds a `^Pane` is cleared in `pane_close`
  (the focus, the maximized pane and a drag's drop target too).
- **Window frame** (window_frame*.odin, `CUSTOM_FRAME`, on for Windows): SDL's
  borderless window, which on Windows keeps the caption and sizing styles, so snapping,
  animations, rounded corners and the system menu stay native. typo draws a caption
  strip (`TITLE_BAR_HEIGHT`, "TitleBar") above "Main": the File menu's button at the
  top left whichever side the sidebar is on (file_menu.odin), the sidebar's header
  over the sidebar's column (`strip_header`, after the button; on the right it ends at
  the caption buttons, the folder's name cut with "…"), and minimize, maximize and
  close (`Caption_Glyph`, drawn as shapes) at the top right; `work_rect` starts below
  it (`frame_top`). A subclass of SDL's window procedure answers the hit test
  (`window_frame_hit`: edges resize; the strip and the window's background drag,
  `BACKGROUND_IDS` naming the elements whose empty space counts, not pane dividers or
  the sidebar's edge; the folder's name and the File menu's button are typo's,
  `window_frame.controls`, and so is a popup reaching over the strip, `on_popup`
  with `POPUP_PANELS`; the maximize button is
  the system's, for Snap Layouts, so its pointer comes
  as system messages), draws each new size during the system's size loop, sets DWM's
  border to the theme's and keeps an auto-hide taskbar reachable when maximized (the
  gap it leaves is non-client area, painted in the window's color: `paint_gap`). The
  system takes a press that drags, so typo never sees it: while something is open that
  a press outside closes (`closes_on_press_outside`: menus, popups, the finder, a
  rename; not a dialog) the background is typo's and only the strip drags. A press
  the system takes (the strip, the maximize button, an edge: `WM_NC*BUTTONDOWN`)
  still drags, snaps or resizes, and next frame closes what is open as typo's press
  at no element would (`window_frame_system_pressed`), as Windows' menus and Zed
  let the press that closes a menu through. SDL's OpenGL renderers make the native
  window anew (even when they fail): after every
  renderer made or tried, `window_frame_follow` sets the frame up on a new one (the
  subclass removes itself on `WM_NCDESTROY`). Caption buttons act next frame
  (`window_frame_frame`). Elsewhere, or if the platform side can't set up, the
  system's frame stays, and the File menu's button is the status bar's first item.
- **Sidebar** (sidebar.odin): the window's background at its left edge (or right: the
  `sidebar_side` setting), flat on the window's color and always laid out; the panes
  are the only raised elements. Top to bottom: the folder's name (in the caption strip
  with typo's frame; a press shows the recent projects), the tree (no chevrons: a
  folder's icon shows it open or closed; names cut with "…" to the width,
  `tree_name`), RECENT and the shelf. The three lists line up: icons on one center,
  names at one place (`SIDEBAR_ROW_LEFT`, `SIDEBAR_ICON_GAP`), headings where
  the icons start (`sidebar_heading_left`), the folder's name too except in
  typo's caption strip on the left, where it follows the File menu's button
  (`STRIP_NAME_GAP`). On the left the rows start at the column's edge
  (`sidebar_row_insets`), as the File menu's button does, so their icons center
  under its icon (the File menu phase checks it); the tree starts
  `SIDEBAR_TOP_GAP` below the caption strip. They scroll on their own, each with its scroll bar (`list_scrollbar` faded with the
  sidebar, `g.sidebar_lists`; rows leave the bar room only while their list scrolls,
  `sidebar_list_gutter`): RECENT and the shelf are as tall as their rows up to a share
  of the column, the tree takes the rest. When another editor is focused its file's
  row is scrolled into view (`reveal_focused`, keyed on `last_editor`, so a terminal
  taking the keys and giving them back leaves the tree as scrolled; over a few frames
  as the column settles). Files and folders show icons (file_icons.odin: `FILE_ICONS`,
  a table of Lucide's file glyphs by whole name, document stem, name family and
  extension, a code extension winning over a name's start, as Material Icon Theme
  picks them; an icon theme could replace it with `file_icons_set`; `file_icon`,
  `folder_icon`), in `text_dim` or `accent_text` on the selected row
  (`row_icon_color`), in the tree (a renamed file's following the name typed), RECENT
  (pinned files with a pin badge), the finder and panes' headers. Its
  width (sidebar_size.odin, `g.sidebar_size`, `sidebar_width()`: everything in it
  follows) is dragged by its edge, the gap beside the panes reaching a little into
  both (`sidebar_edge_rect`, `sidebar_edge_frame` before the panes' drags; a resize
  arrow, nothing else reacts while held, panes snap as for a divider), between
  `SIDEBAR_MIN_WIDTH` and what leaves the panes `SIDEBAR_PANES_ROOM` or their least
  widths (`panes_min_width`); a double press puts `SIDEBAR_WIDTH` back; state.json
  keeps it (`App_State.sidebar_width`, the user's, not per project). Toggle sidebar
  only moves `work_rect`'s near edge: the panes ease over the sidebar while it fades
  into the window (`sidebar_fade`, an overlay transitioned with the panes; its floating
  parts, the lists' scroll bar thumbs, take it too), and hiding it drops a rename in
  it. "WorkArea" (`work_area`: floating under the panes, easing as they do) marks
  what covers it: the sidebar's own
  pointer checks go through `pointer_on_sidebar`, and `ui_interactive` refuses while
  building it (`g.in_sidebar`) elsewhere. RECENT (sidebar_recent.odin, `recent_rows`):
  the project's pinned files, then its recent ones up to the `recent_files` setting;
  rows act as tree rows, a right-click on one or on a file in the tree pins or unpins
  (`project_pin`), and it isn't laid out while empty. The tree marks open files with
  unsaved changes, and every folder they are in, with a dot (`unsaved_marks`). The
  right-click menus of files, folders, RECENT rows and the space under the tree (the
  project root) have Open in Explorer (fs_reveal*.odin, `reveal_path`: on a thread, a
  file selected in its folder with `SHOpenFolderAndSelectItems`, a folder opened;
  `open -R` or `xdg-open` elsewhere; `reveal_hook` stands in for it in the perf suite).
- **The tree's disk** (workspace.odin): the UI thread never lists a folder or makes a
  file. Folders to read go to the lister thread in file_io.odin (`ask_folders`,
  `List_Job`, parents first), and a folder's row shows it open once its entries land
  (`node_open`; or after `EDITOR_SHOW_WAIT`), so both change in one frame. Folders to
  open that aren't listed yet (the session's, those down to a file revealed) wait by path
  in `Workspace.expand`. `workspace_refresh` lists the loaded folders again and the tree
  takes them in place; a rename or delete changes its rows as it lands
  (`workspace_renamed`, `_removed`), and a listing read before what the tree has is
  dropped (`Node.listed`, `Folder_Listing.at`). Quitting or another folder drops those
  not read yet and cancels a call in a drive gone (`io_lists_only`). A new entry is made by the writer
  (`Create_Job`): its field waits (`Inline_Rename.creating`; Esc lets go of it, a press elsewhere
  gives the keys back, `rename_has_keys`), then
  its row takes the field's place, or the field says why not. Perf phases read the tree
  with `perf_refresh_tree`, or wait with `workspace_wait`.
- **Zoom** (zoom.odin): each pane's text has its own size, a step of
  `textedit.ZOOM_LEVELS` (`textedit.View.zoom`, `Terminal.zoom`); the interface doesn't
  zoom. The metrics take it: `editor_font_size(zoom)`, `editor_char_width(zoom)`,
  `editor_line_height(zoom)` (a text view's row: `text_line_height(v)`); mdview scales
  `mdview.Config`'s sizes by `textedit.zoom`. `textedit.set_zoom` keeps the kind's
  anchor (`Kind.anchor`) in place. A file opened in place of another takes its zoom.
- **Find** (find.odin, find_term.odin): one bar (`g.find`) on one pane at a time. In an
  editor the buffer is searched a slice per frame (`FIND_PLAIN_BYTES`, less with a
  regex) into `View.marks`, the current match being the selection; case folding is
  ASCII only. In a terminal, libghostty's search does the work (ASCII case only, so
  the option buttons are off; "next" goes toward older output). The field has the keys
  (`find_has_keys`) after Find or a press on it, until a press elsewhere or another
  pane is focused; while it has them it takes them first (`find_handle_event`) and
  `PANE_EDIT_COMMANDS` don't reach the pane. Find and F3 from another pane move the bar
  there. It covers what is under it (`find_bar_covers_pointer`, `g.in_find_bar`).
  It sits over the pane's text, as the go to line bar does: below the header and a
  diff's toolbar (`pane_bar_top`); in a narrow pane its field narrows, then the
  options and the count are left out.
- **Go to line** (goto_line.odin, Ctrl+G): a bar (`g.goto_line`) at the top of the
  focused editor taking "line" or "line:column" (`goto_parse`, `goto_offset`). Typing
  previews (`View.center` + `reveal`), Enter jumps through `jump_to` (so Go back
  returns), Esc, a press outside, another shortcut or pane puts caret and scroll back.
  It takes the keys before the find bar and covers what is under it
  (`goto_line_covers_pointer`, `g.in_goto_bar`). Lines are the document's, in rendered
  Markdown too.
- **Text fields** (line_edit.odin): every single-line input is a `Line_Edit` drawn by
  `text_field`. Its owner decides focus (before calling, so the focusing press places
  the caret) and handles Enter, Esc, Tab and Up/Down; `line_edit_event` does editing
  keys and `FIELD_COMMANDS` (select all, clipboard, undo), so they never reach a pane.
  `text_field` takes the mouse and keeps the caret in view; positions come from
  `gfx.text_caret_x`/`text_caret_at`. Multi-line: `Text_Area` (text_area.odin, on
  `AREA_KIND`), growing to `TEXT_AREA_MAX_LINES`, its text as far from the box's sides
  as its capitals are from the top. It scrolls sideways no further than its widest
  line needs (`text_area_scroll`), or with `wrap` (plugin text areas) breaks lines
  onto rows at its width, after a space where one fits (`area_rows`; everything
  works on rows); text set from outside (`text_area_set`) shows from its start.
- **Carets** and the terminal cursor don't blink. A press shows the caret at once; it
  hides only while a selection drag has moved (`Editor.drag_moved`).
- **Animated caret** (gfx/caret_motion.odin, caret_motion.odin; the `animated_caret`
  and `caret_trail` settings, off by default): after Neovide's cursor, each of a
  caret's four corners chases its place on a critically damped spring (exact for any
  frame time, never past its place, settled within `CARET_SETTLED`), the corners
  leading a move on shorter springs than those trailing. No move gets quicker or
  less stretched as the trail rises (`corner_lengths`): a move of a few cells on its
  line slides in `CARET_SLIDE` at any strength, a longer one takes from that to
  `CARET_TRAIL` and stretches more, typing leaves a smear (the corners facing the
  move there at once at any strength, so the caret's front is never behind the
  text typed, the others trailing as a long move's; drawn see-through,
  `CARET_SMEAR`, the caret whole in its place over it, so the text typed shows at
  once), and the keys going to another owner go from not animated to a long
  move's. Every caret drawer goes through it: per frame `carets_frame_begin`/`_end`
  (render.odin), per owner (an editor, a text field, a text area, a terminal)
  `gfx.carets_begin` with a `Caret_Owner` (`editor_carets`, `field_carets`,
  `area_carets`, `terminal_carets`), per caret `gfx.draw_text_caret` or
  `caret_moves` (false: the owner draws it as always, so a caret at rest is drawn
  exactly as without the setting), then `carets_end` draws those on their way as
  antialiased shapes, one batch per clip (`gfx.Hull_Batch`), each in the clip it
  was fed in (a code block's). Only the carets that have the keys move (`keys_holder`,
  its `KEYS_ORDER` held to `handle_key_event`'s by a test; a focused field names what
  it takes them for, `Field_Look.holder`), and they are one cursor: a caret whose
  owner lost the keys to a field isn't drawn meanwhile (`caret_away`), and when the
  keys go to another owner its caret travels there from where the last one was
  drawn (within `CARET_TRAVEL_GAP`), drawn in the new owner's layer, clip and fade.
  A caret keeps its place in the text (`Caret.at`) as the view scrolls, and a move
  under way its place in the owner's box as the box moves or resizes
  (`Caret_Owner.origin`); a reflow (`layout`: zoom, font, a wrap or Markdown width)
  puts a caret at rest in its new place and one on its way goes on there. It jumps
  when its caret count changes, while hidden, when it moved out of view
  (`Caret_Owner.at`; in a text view also scrolled sideways past the columns
  drawn, which aren't fed it) or after `CARET_UNSEEN` out of view. An edit moves
  it as typing when typed, as a move when a command made it (undo, paste:
  `caret_typed`, `caret_commanded`, `gfx.Caret_Input`); any other (a reload, a
  server's edit) puts it there. A terminal's cursor follows typing's echo only
  (`cursor_snaps`: within `TERMINAL_ECHO` of a key it took, at most
  `TERMINAL_ECHO_ROWS` rebuilt), so output never keeps frames coming. While a
  caret moves the frame sets `g.animating` and doesn't sleep; at rest it costs a
  few checks per caret drawn, `gfx.caret_ui` its share.
- **Changes on disk** (fs_watch*.odin, file_sync.odin): a watcher thread waits on the
  workspace folder (ReadDirectoryChangesW; elsewhere a 2 s walk) and polls open files
  outside it. Events outside `FINDER_IGNORED_DIRS` gather into a burst handed over once
  quiet (`WATCH_QUIET`, at most `WATCH_MAX_DELAY`); the thread lists the burst's loaded
  folders and the tree takes them in place (`workspace_apply_listings`), marking the
  finder's index stale. Inside those folders only what is shown counts
  (`Watch_Inside`): open files, and folders shown open in the tree
  (`workspace_loaded_dirs` leaves out collapsed ones; one shown again is listed
  again), which make neither the index nor the Git status stale; the rest, and
  Windows reporting such a folder itself written to (`written_folder`), wakes nothing.
  The watch is opened again when it ends (`keep_watching`: the folder deleted, its
  drive gone, the machine asleep, or the path leading to another folder than the one
  watched, asked every `WATCH_CHECK`), waiting from `WATCH_REOPEN_MIN` to
  `WATCH_REOPEN_MAX` between tries, and then everything is looked at again, as after
  an overflow. `watch_destroy` and a new root cancel a file call the thread is blocked
  in (`platform_interrupt`). Open files are registered with the hash and stamp of the text
  typo last read or wrote (`watch_file_open`, `watch_file_synced`), so typo's own
  writes aren't changes, and `.typo/session.json` saves are ignored (`watch_is_own`).
  A changed file is read once it holds still (`WATCH_STABLE`): without unsaved edits it
  reloads as one undo step from a diff against a snapshot (`reload_apply`), with them a
  dialog asks; saving over a version typo hasn't read asks first: the writer compares
  the file with what typo last read or wrote (`Write_Job.seen`: its stamp, else its
  bytes) as it is about to write, refuses (`Write_Result.doubt`), and `ask_overwrite`
  asks (from `save_or_ask` and the unsaved-changes flow's Save, `Save_Over`); a
  file opened as new (or deleted) that is there by now, or can't be looked at then,
  too. A file opened as new stops being new once its text is on disk as typo has it
  (saved, kept over with Keep my version, made empty). A deleted file stays open,
  unsaved (`Disk_State.missing`); one the watcher can't look at (a network error,
  access denied, its drive gone) isn't deleted: it is looked at again, as one another
  program holds (`look_again`). Three things poll where the
  watcher can't: open files outside the workspace, the config thread's settings files
  (`CONFIG_POLL_MS`) and the Git worker's repository files (`git.POLL`).
- **Terminal** (terminal*.odin, term/): a `term.Session` is libghostty-vt plus a
  `Backend`: `Local` (a pty, its reader thread and a writer thread for input) or
  `Remote` (a herdr-core terminal through a `herdr.Stream`); only session.odin's
  backend procs differ. Output is parsed on the UI thread within a budget per frame
  (`terminal_frame`: the focused terminal's own, the others sharing one, shown before
  shelved; `terminal_ui` is its share). A repaint after an attach is parsed over
  several frames too, the rows of before staying on screen until it is whole
  (`Pump.repainting`, at most `REPAINT_HOLD`). On Windows a
  local shell is started and ended on a thread of its own (term/local.odin): what is
  typed before it runs waits (`Session.awaited`, `early`). The bundled ConPTY is written
  out to %LOCALAPPDATA%\typo\conpty-<hash>, for tests and a typo with `TYPO_SETTINGS`
  to the temp folder, deleting nothing (`term.conpty_apart`). It
  runs in ConPTY, which keeps its own copy of the screen, and the two must
  stay row for row the same or the shell draws on the wrong row: on resize ghostty
  doesn't pull scrollback down and its reflow trims trailing spaces (`pty_semantics`,
  the ghostty patch). A herdr terminal resizes the same way (herdr-core passes on its
  ConPTY's output); only the repaint after an attach comes from herdr-core's own
  terminal, so after resizes while detached it can differ until the shell redraws.
  The grid is resized only once panes stop animating, and not while the window is
  minimized: Windows makes it a stub then, so `update_window_metrics` keeps the
  size it had (a shell made a row or two high loses its prompt's start; the
  "minimizing the window" phase). The history's scroll bar
  (`terminal_scrollbar`, from libghostty's row counts, `term.session_rows`)
  floats over the right edge while the pointer is over the terminal or the view
  is scrolled up; dragging it moves the view at once.
- **Persistent terminals** (terminal_persist*.odin, herdr/, docs/terminal_persistence.md):
  the `terminal.backend` setting ("local" or "herdr") picks where new terminals run; a
  terminal keeps its backend (`Terminal.persistent`). The UI calls them pinned: their
  icon has an accent pin (`pane_badge`, `gfx.Icon_Badge`); a terminal's menu has Pin or
  Unpin, which restarts it in the other mode (`terminal_ask_repin`), and right-click on
  the shelf's + or the status bar's terminal button picks what new terminals are
  (`persist_set_wanted`). Only a project has them (`persist_possible`,
  `g.project.keeps`), as its session is what names them: in a lone file's folder new
  terminals run locally, saying so beside their title (`persist_title_note`,
  `Terminal.why_local`), as without hc. One `herdr.Client` per typo (`persist_init`): its reader
  thread finds hc and, once needed, starts `hc connect` (herdr/hc.odin: detached, no
  window, outside typo's job objects, with the `HC_SESSION` the client was started
  with and never for another, `session_env`), speaks framed JSON-RPC and subscribes to
  terminals labeled `typo=1`, reconnecting with a backoff; a writer thread sends queued
  commands. The UI thread only queues and takes (`herdr.ui_share`). A terminal starts
  with `keep`, `outlive_parent`, labels `typo=1` and `typo.project=<root>`, typo's shell
  identity (`term.shell_identity`) and `TYPO_IPC` with the project's name. An attach is
  a full repaint (`herdr.DEFAULT_HISTORY` lines), done again after a reconnect, a
  `restarted` event or a `size` event. Quitting and leaving the project detach
  (`terminal_detach`: one restored and never shown forgets its address); quitting
  waits for one still starting to have an address and saves the session again
  (`persist_quitting`), else it would end; closing a
  pane kills its herdr terminal (`terminal_destroy`), one never shown too. The session
  keeps each one's address, core and size; a restored one attaches when first shown
  (`persist_restore`). The session file may come with a repository, so a terminal it
  names is attached, typed into or killed only once the core's own facts show it is
  typo's for this project (`herdr.Expect`, `persist_expect`: the core's id, never
  empty, and the labels `typo=1` and `typo.project=<root>`, the folder without case
  on Windows or by where it leads, `herdr.Folder`: the project's `real_root` from the
  config thread, the label's through `resolved_path` on the client's thread, so the
  project opened by an 8.3 name, a subst drive or a junction has its terminals);
  `terminal.get` comes first (`get_answered`, and a kill's `Check`), else the stream
  is `Refused` (or `Gone`, on another core) and says so, keeping its ids in the
  session. A kill of a terminal started or checked on the connection goes out at once
  (`Stream.checked`), and `client_stop` sees kills through within `STOP_FLUSH`
  (`flushing`), so a pane closed as typo quits still ends its terminal. Addresses
  and the core's id survive core restarts (a new state folder is a new id).
  A restored one comes back at the size typo let go of it at (at most
  `term.REMOTE_SIZE_MAX`; herdr-core's own terminal reflows its headless size
  otherwise, and its repaint has rows ConPTY doesn't), and one that ended meanwhile
  shows its last screen with an "exited" line. A repaint is parsed at the size it is
  painted at: a resize while an attach is on its way or its repaint comes in waits
  (`Session.wanted`, `settle_repaint`), then the grid and the core take it together.
  Without hc, new terminals start locally and say so beside their title.
- **Running programs** (terminal_programs.odin, term/processes_*.odin): closing a
  terminal whose shell is alive, quitting or opening another folder (local shells only)
  asks first if a program runs in it, as a step of the unsaved-changes flow
  (`Unsaved_Flow.programs`). `term.programs_under` (a Toolhelp snapshot of the shell's
  descendants, on a thread per check, `Programs_Check`) finds them from
  `term.session_pid`. Not looked up on Unix yet.
- **Dialogs** (dialog.odin): one shows at a time (`g.dialog`) and stays until it is
  answered; `dialog_show` has others wait (`g.dialogs`, a notice saying the same as one
  unread left out) until it is and no unsaved-changes flow runs. Only the flow's own
  question (`asked_by_flow`) goes in front of the one up, which comes back after it. An
  answer is for what the dialog's purpose names: when the pane the flow asks about
  closes, `unsaved_forget` withdraws the question and the flow goes on with the next file.
  The flow looks for unsaved changes anew before each question and before it does what
  was asked, so text that came meanwhile (typed, restored) is asked about too.
  Leaving the project drops the questions about it, not the notices.
- **The session ending** (session_end*.odin): Windows asks before a logoff, a shutdown or
  an installer closing typo (`WM_QUERYENDSESSION`, answered in a subclass of its own, as
  the caption strip's isn't there with the system's frame). With unsaved changes, or
  a git command running, typo refuses, with a reason the system shows
  (`ShutdownBlockReasonCreate`, taken back once the user answered), and starts the quit
  flow next frame; without, the session ends, programs running or not. `WM_ENDSESSION`
  saves the project's state and waits for writes under way (`SESSION_END_WAIT`), then
  typo quits. A forced end still loses unsaved text.
  Tests send the messages to a window of their own (never broadcast them).
- **Starting programs** (process/, term/pty_windows.odin, term/shell_resolve.odin,
  launch_folder.odin): no program is found in a current folder, which can be a cloned
  repository. On Windows CreateProcessW given only a command line looks in the
  starting process's current folder before the system folder and PATH, and cmd.exe
  looks in its own first. So typo leaves the folder it was started in
  (`launch_folder_leave`, in `main` before SDL: the command line's paths and
  `TYPO_SETTINGS`-like variables made absolute, then System32 made current;
  `launch_folder` keeps where it was, which `typo` without paths opens and the perf
  suite finds build/ in). Children start by full path as `lpApplicationName`
  (`process.launch`): `process_spawn`'s program from PATH (`find_executable`), a
  shell's from its command line (`process.command_program`: where CreateProcessW
  looks, minus the current folder, app execution aliases such as the Store's pwsh.exe
  included; a name without an extension only as name.exe, as CreateProcessW looks, so
  an extension-less npm or scoop shim beside it isn't taken); a batch file through
  the system folder's cmd.exe. The shell setting is resolved to its program's full
  path on a thread when it changes (`term.shell_prefetch` from `settings_resolve`,
  read with `term.shell_resolved`), so starting a terminal searches no folders on the
  UI thread; herdr-core gets that line (a batch file as its own path: herdr-core runs
  it through cmd). Lookups skip PATH folders that aren't absolute (on Unix too), and
  a program by a relative path in the settings (`terminal.shell`, `[lsp.<name>]
  path`, a server's `command`) is a settings problem, never looked for. Commands typo
  writes for a terminal (`panes_run_program`: Install, a failed git command run
  again) name their program by full path with each argument quoted for the shell
  (`term.Shell_Command`, `shell_command_text`; cmd can't quote `"`, `%` or `!`, so a
  git command holding one isn't offered there), and their shell gets
  `NoDefaultCurrentDirectoryInExePath`; installs run in the home folder (global, and
  no project's rust-toolchain.toml), a git command in the repository's.
  `process_spawn` children (servers, git, plugins' processes) get
  `NoDefaultCurrentDirectoryInExePath`, so npm's .cmd shims find node on PATH, not in
  the project; `hc connect` doesn't (`search_cwd`: the core runs the user's
  terminals), and shells keep their own lookups, as in any terminal. A terminal of an
  empty window starts in the home folder, a plugin's process without a `cwd` in the
  project's folder (else home). DLLs aren't restricted with
  `SetDefaultDllDirectories`, which breaks COM servers registered by bare name (shell
  extensions in the folder dialog): with System32 current, the current folder step of
  the DLL search finds nothing a project put there.
- **Box drawing and blocks** (gfx/box_glyphs.odin): box drawing, block elements,
  Powerline separators and Symbols for Legacy Computing (`gfx.is_box_glyph`) are drawn
  as shapes filling the exact cell, so they join across cells and rows: Windows
  Terminal's built-in glyphs (MIT; box_glyphs_table.odin), rasterized once per cell
  size into an atlas and drawn a row at a time (`gfx.Box_Batch`). The terminal and the
  text view draw them this way; rendered Markdown doesn't.
- **Language servers** (lsp/, langs/, lsp*.odin): `lsp` knows servers, JSON-RPC and
  protocol types, not editors. Each `lsp.Client` has its own thread (lsp/worker.odin)
  that starts the process, does the handshake, encodes and parses all JSON, writes the
  log, and keeps a copy of each open document (a `buffer.Buffer`) to convert byte
  offsets to the server's lines and UTF-8/UTF-16 columns. JSON goes out through lsp's
  own writer (`to_json`, lsp/json_write.odin; core's marshaller writes a byte that
  isn't UTF-8 as `\xNN`, which ends Rust servers' read loops): strings as the UTF-8
  they are, each byte that starts no character (a Latin-1 file's `é`) as U+FFFD, as
  typo's own string loops read it. What a column counts in such text depends on who
  read it (`lsp.Reading`): in a document typo sent, such a byte is that U+FFFD (three
  UTF-8 bytes, one UTF-16 unit); in a file the server read itself (a rename's edits in
  files not open, a jump into one) columns are its bytes in UTF-8 and, in UTF-16, a
  character as long as its first byte says, as clangd counts (gopls counts such a
  byte as one unit: no count suits every server). An edit that joins such bytes into
  a character or splits one goes out widened over them (`server_edit`), so the
  server's copy is always the document as decoded; a server's edit over them changes
  only what it changes, keeping the bytes where it keeps their U+FFFD (`kept_edit`).
  A UTF-8 column of a document known to be valid UTF-8 (`Doc.valid`, kept through
  edits that can't break it) is its bytes from the line's start; other columns are
  counted reading the line a window at a time, each edit of a run counting on from
  points the ones before it counted (`Line_Mark`), and ranges are worked out only for
  a server that takes them. The fake server reads messages as strictly as Rust's
  lsp-server and echoes them (`fake/last`), and counts a closed file's columns as
  clangd does. The UI thread queues commands
  (`client_open` with a snapshot, `client_change` with byte-offset `lsp.Edit`s,
  `request`) and takes decoded events (`lsp.client_poll`), each tagged with the
  document version its offsets are in. PATH searches and project roots are looked up
  on another thread (`lsp.Lookups`). The servers are `lsp.SERVERS` merged with
  settings.toml's `[lsp.<name>]` tables (langs/config.odin): a table's `path` points at
  the program, else the command's first word is looked up on PATH. A file's document
  (`Editor.lsp`, a `langs.Doc`) attaches to every enabled, installed server of its
  language (one `langs.Client` per server and project root); requests go to the first
  that supports them. Edits go out from `editor_on_edit` (`lsp.edits_for_changes`). A
  crashed server restarts (3 times in 3 minutes); a stopped or replaced client
  "retires" (its thread shuts the server down). A settings change replaces only the
  clients whose server changed (`Client.server_key`, `langs.reattach_all`). On Windows
  servers start without a console window and live in a job object that ends them with
  typo. The app answers `langs.env` (open documents, `doc_closing`, `client_gone`,
  `lsp_response`).
- **Language servers in the settings** (settings_servers.odin): every server with its
  state, Install/Locate… when its program isn't found and an On/Off switch; its page
  edits its `[lsp.<name>]` table, with Restart, Log, Reset or Remove: a click on its
  name (a chevron beside it) or Enter opens it, and a right-click on its row has
  Configure and Remove (or Reset for a built-in one). The page shows in place of the
  settings, beside the categories, with Language servers chosen. Changes are
  queued (`Server_Op`) and applied next frame, as this frame's render commands may use
  the strings they replace. Back from a server's page or a picker's list, the settings
  list is laid out where it was scrolled (`Settings_Window.list_scroll`) from its
  first frame, as Clay forgets a scroll container not declared for a frame.
- **Installing servers** (lsp/install.odin): a server has several install commands
  (`Server_Spec.install`, or a table's `install`). Only commands whose program is found
  on PATH are offered, ordered by `lsp.INSTALLERS` weights (uv/pipx, pip, npm, then
  system package managers, rustup, go, cargo last). Install runs the lightest in a
  terminal that stays open (`panes_run_in_terminal`), and the server starts once its
  program is found (`watch_installs`). With none found, a "Needs uv, npm or pip" line
  shows instead.
- **Language features** (langs/requests.odin, langs/problems.odin, lsp.odin,
  lsp_hover.odin): a request goes to the first running client that can do it
  (`langs.client_with`, `lsp.Feature`); a response read against other text than the
  buffer's, or from a client that restarted since, is dropped. Diagnostics are per
  document and client, shifted through the edits since the text they are about
  (dropped when those edits are no longer all kept: the server publishes again), and
  underlined through `View.problems`. Hover needs the kind's `char_at` and `char_rect`.
  Go to definition (F12, Ctrl+click, the editor menu) opens through `g.pending` with
  `g.open_target`; every jump records into `g.jumps` (Go back/forward); jumps and F8
  center a place out of view (`View.center` + `reveal`). The editor's right-click menu
  is context_menu.odin.
- **Completion and signature help** (lsp_completion.odin): `lsp_typed` marks
  completions due once typing rests `COMPLETION_DELAY` (not in a number, comment or
  string), at once on a trigger character, or on Ctrl+Space; requests go out in
  `lsp_completion_frame`, after `panes_frame`, so the frame's edits reached the server
  first. Items (`lsp.Completion`, snippets reduced to plain text) are filtered against
  the word before the caret (`fuzzy.score`, then sort text); an incomplete list is
  asked again whenever the buffer is past its version (`answered`). Inserting
  (`accept_completion`) shifts the item's range by what was typed since, applies it at
  every caret with its other edits as one undo step. Signature help (Ctrl+Shift+Space
  or a trigger character) follows the caret; both close when their editor loses the
  keys.
- **Word completions** (word_completion.odin, words/), as Zed has them: the settings'
  `words` ("fallback", "enabled", "disabled"), `words_min_length`,
  `lsp_fetch_timeout_ms` and `words_in_text_files`. The words thread (`words.Indexer`)
  collects a window of the file's words around the caret (`words.Index`) from a
  snapshot when the editor gets the keys, once typing rests `WORDS_DELAY`, or when the
  caret nears an end of what was read. The list opens with words when no server
  completes, its answer is empty or an error, or it is late (`server_time_limit`); a
  later answer replaces them unless a row was chosen with the keys (`navigated`).
  `words_ui` is the UI thread's share (`words_limit`).
- **Rename and workspace edits** (lsp_rename.odin, lsp_edits.odin, lsp/edits.odin): F2
  renames the symbol at the caret when the server can, else the pane. The answer is
  read on the client's thread as byte ranges per file (`lsp.File_Edit`);
  Files a server names, to edit or to open, are checked there (lsp/named_files.odin): one
  on another machine is refused. An open file is found by where its path leads too
  (`editor_of_file`).
  `lsp_apply_workspace_edit` refuses it if an open file changed since, edits open files
  in their editors (left unsaved), and asks before a writer thread rewrites files that
  aren't open (`lsp.write_file_edit`, only if unchanged). A server's workspace/applyEdit
  goes the same way.
- **`typo <file>` in typo's terminals** (ipc/, ipc_open.odin, cli/open.odin): each typo
  listens on its own endpoint (`ipc.Server`): a named pipe with a DACL for the current
  user only (the default lets everyone read), else a 0600 Unix socket in a 0700 folder.
  The pipe's server thread goes on until it is stopped: a client gone before it was
  waited for is let go of, and a failed instance is replaced, trying again with a wait
  that grows to `RETRY_LAST_MS`.
  Only its terminals' shells get it, as `TYPO_IPC` (`ipc_shell_env`); a new typo unsets
  an inherited one, as it does Claude Code's session markers (`AGENT_SESSION_ENV`,
  main.odin). There `typo <files>` (`cli.forward_to_window`, before SDL starts) sends
  absolute paths and prints the reply (`cli.attach_console`); a folder, `--new-window`/
  `-n`, `-t` or an endpoint that doesn't answer start a new window. Messages are versioned,
  length-prefixed frames (ipc/message.odin), validated on both sides; each file opens
  in a new pane beside the editor in use (`panes_open_file_beside`), the last focused
  and the window raised.
  Persistent shells outlive their typo, so their `TYPO_IPC` is the project's name
  (`ipc.project_name`): each window lists its endpoint under the project it shows
  (ipc/projects.odin, a file per process in %LOCALAPPDATA%\typo\ipc\<hash> or a private
  runtime folder), tried newest first. A typo about to open a project in a new
  window asks the window listed under it to come to the front instead (a `raise`
  request, `ipc.raise_project_window`, answered by `answer_raise`).
- **The command line** (cli/, `typo --help`): `cli.command_line` reads the arguments
  from the wide command line as UTF-8 (os.args is the C runtime's ANSI argv, where
  "ж" is "?"); everything uses it. `parse_args` takes options until `--`, an unknown
  one being a problem (exit 2), never a file. A path may end in `:line[:column]`
  (`split_place`, columns in characters as Go to line counts them; a drive's colon is
  never one, and `resolve_places` puts back a path that is there as typed). Before
  a window (`cli.before_window`): help, the version (`cli.VERSION`, the one place it
  is written, and `cli.COMMIT`, build.py's `git describe` through
  `-define:TYPO_COMMIT`, in parentheses: Odin reads 6e57d46449 as a number), forwarding, `-r` (`reuse_window`: the window showing the
  nearest project above the first file, by the registry; a folder raises its
  window). A place travels as an `edit` request (version 1, so plain opens stay
  `open` for older windows) and lands through `editor_when_ready` as a
  `Line_Column` target (`open_files_apply`). `--wait`, as VS Code's and Zed's CLIs
  do it: the connection is held (`Reply.wait`, an `ipc.Slot`; not counted against
  `MAX_CLIENTS`, at most `MAX_WAITING`) until the panes the request opened have all
  closed (`waiters`, by `Pane.id`, so a rename doesn't end it) or the window goes;
  outside typo's terminals a waiting typo starts the window as a process of its own
  (`start_window`, `--new-window` and the paths with their places) and finds its
  endpoint in the registry by its pid (`ipc.process_endpoints`) to wait the same
  way. Unix connections are answered one at a time, so waits there are refused
  (`HOLDS_CONNECTIONS`) and a new window's typo is the window. A release typo.exe is
  a GUI program, which cmd and PowerShell don't wait for: build.py also makes
  typo.com (src/console, `cli.console_main`), a console program they run first
  (PATHEXT), which does all of the above and starts typo.exe beside it for a window.
- **Agent control** (control.odin, cli/control.odin, ipc/control.odin,
  docs/agent_control.md): `typo ctl <command>` from a program in one of the window's
  terminals controls that window: `ls`, pane commands (control_panes.odin: `do`,
  `open`, `terminal`, `move`, `focus`, `maximize`, `close`, `rename`, `diff`, `git`),
  testing commands (control_input.odin: `wait idle`, `screenshot`, `click`, `drag`,
  `hover`, `keys`, `type`, `ui`, `log`), `plugin` (plugin_control.odin: a plugin
  pane's own commands, answered by its plugin, waiting outside the queue) and
  `restart`. Requests are `typo-ipc/2`
  frames (a JSON object each way) on the same endpoint as `typo <file>`; the server
  answers each connection on its own thread. A request is refused (`not_mine`)
  unless the client's process (`GetNamedPipeClientProcessId`) runs under one of the
  window's terminal shells (`term.process_ancestors`, against the pids the UI thread
  publishes); that terminal is `self`. It is then decoded on the connection's thread
  and queued with an `ipc.Slot`, applied in `control_frame` (from `ipc_frame`; while
  a dialog or the unsaved-changes flow is up, `user_asked`, queued requests are
  turned away, so none answers it for the user; while a plugin pane shows a
  decision, `decision_shown`, those that move input, the focus or the layout,
  `passes_decision`) and answered through the slot; `slot_wait` notices a
  client that goes away. Input `keys`, `type`, `click`, `drag` and `hover` feed is
  marked (`g.control_input`), and a plugin's `decision` buttons and selects, and
  the menu one opened, take only the user's own (`user_input_reaches`,
  `menu_takes_input`), a decision's button none within `DECISION_SETTLE` of showing
  or of typing. `restart` (pinned terminals
  only) runs the unsaved-changes flow (`Restarting`), saves the session and hands
  its plan over as the slot's data (`Restart_Plan`; which reply launches is decided
  by the request, never a reply's text), and the
  connection's thread starts the new typo (`--after <pid>`: it waits for this one to
  end and restores the session whatever `restore_session` says; `--exe` runs a copy
  from %LOCALAPPDATA%\typo\run so build/typo.exe stays free). The Restart typo
  command (`restart_app`, `Restarting(nil)`) does the same from the UI, its
  launch on a thread of its own; running from a copy, it starts the installed typo
  if that is newer (`newer_program`). `do` refuses it. `typo ctl --skill` is
  the agents' manual (`CONTROL_SKILL`).
- **Permissions** (control_permissions.odin, docs/agent_control.md): what `typo ctl`
  and `typo <file>` may do, by kind (`Permission`: look, open, close, run, restart;
  what isn't classified in `CONTROL_COMMANDS` or `DO_OPEN` is run) and origin
  (`Control_Origin`: the Agent pane's agent, or a program in the user's terminals),
  each allow, ask or deny (`[permissions]`, the user's only; anything else is deny). By
  default an agent looks and arranges, asks to close, and doesn't run or restart;
  terminals may do all. Checked on the connection's thread before anything is done
  (`published_access`), then as it is applied (`control_gate`). "ask" is a dialog
  (`Control_Asking`) only the user's own input answers, showing all of the request
  or refusing it. A terminal an agent opened keeps its origin (`Terminal.origin`,
  the session's `origin`, herdr's label `typo.origin`; not known yet counts as an
  agent's). The walk up from a caller ends at herdr-core and at other typo windows
  (`find_caller`). A new command gets a kind, and its tests list it. No sandbox:
  what the agent runs itself runs as the user.
- **The finder** (finder.odin) lists a `Finder_Source`: the workspace's files (Find
  file, Ctrl+E), or a server's `Finder_Item`s (lsp_symbols.odin): a file's
  outline (Ctrl+Shift+O), the project's symbols (Ctrl+T, asked again once the query
  rests `WORKSPACE_SYMBOLS_DELAY`) or places (Shift+F12 references, several
  definitions), decoded and sorted on the client's thread. Every source is filtered
  locally and incrementally (`Search`, `search_step` within `SEARCH_BUDGET`), and only
  rows in view are laid out. Open files and recent ones come first, as in VS Code and
  Zed (`Search.ranked`; with a query `FINDER_BOOST`); with no query the focused file
  isn't listed, so Enter switches. Either path separator matches the other (`fuzzy`).
- **Command palette** (command_palette.odin, Ctrl+Shift+P): the finder's `.Commands`
  source, every command that applies to the focused pane (`command_applies`) by name
  with its key; the ones run from it last first (state.json, `state_command_run`;
  with a query `FINDER_BOOST`), then the rest by name. The palette never takes the
  focus: Enter closes it and runs the command through `run_command` on the pane it
  opened over. A new command shows up there by itself; one that needs a pane or an
  editor goes in `PANE_COMMANDS` or `EDITOR_COMMANDS`.
- **File menu** (file_menu.odin): a button at the window's top left in the caption
  strip (with the system's frame, the status bar's first item) opens a menu from it
  (`g.menu`, `file_menu`, `Context_Menu.anchor`: `menu_place` drops it below the
  button, or raises it above one in the window's lower half, its list scrolling in
  a short window, never over the strip): New file, New terminal, New window; Find
  file, Open folder…, Recent projects; Save, Close pane; Settings, Restart typo,
  Quit. Each item is a command (`Menu_Command.App_Command`, run through
  `run_command` next frame, its key shown), off where `command_applies` says it
  doesn't apply. Every menu takes Up and Down (`Context_Menu.hot`, the highlight
  the pointer also moves, skipping separators and items off), Enter and Esc; a
  shortcut closes it and goes on as without it (`menu_handle_event`). New file
  (Ctrl+N, `new_file`) names a file in the tree, as the tree's menu does, in the
  focused file's folder (the folders down to it opened) or the project's, showing
  the sidebar: typo has no untitled files. New window (Ctrl+Shift+N) opens an
  empty window, as VS Code and Zed do (`launch_window("")`, `typo --empty`: no
  project opened or restored; empty_window.odin: the work area offers Open
  folder… and Recent projects, the folder's name reads Open project, terminals
  stay local, `persist_possible`, and commands that need a project are off,
  `PROJECT_COMMANDS`). The launching typo hands the front to the new window
  once it shows, if the user is still in it (foreground_windows.odin,
  `front_when_shown` on the launch's thread: the new typo's own leave to come
  forward ends at the user's next input elsewhere); a typo never raises itself
  when first shown. A restart, which ends first, lets the new typo take the
  front (`allow_foreground` in `restart_start`). Opening a project in another window (`launch_window`
  with a folder: the recent projects' window button, the folder dialog's) brings
  the window already showing it to the front instead (`ipc.raise_project_window`),
  as two windows on one project would share its pinned terminals and session.
  Open folder… is the system's folder dialog, which also makes a folder (a new
  project); Quit asks as closing the window does (`request_quit`).
- **Recent projects** (project_picker.odin, `g.project_picker`): state.json keeps the
  projects opened (`state_project_opened`, at most `RECENT_PROJECTS_MAX`). Open project
  (Ctrl+R, the File menu's Recent projects) or a press on the folder's name shows
  them, filtered as typed, under the name
  while it shows, else at the window's top (`project_picker_covers_pointer`,
  `g.in_project_picker`). Enter or a click opens one here (`Open_Folder`); Ctrl+Enter
  or a row's window button in another window (`Open_Window`, `launch_window`; a
  window already showing it is raised instead). Its last row, Open folder…, shows
  the system's folder dialog.
- **Recent files** (recent.odin, `g.recent`): the project's files whose panes were
  focused, most recent first (`recent_touch` from `pane_focus`, at most
  `RECENT_MAX_FILES`), kept in session.json; files the finder's index lost are dropped
  on leaving (`recent_drop_missing`).
- **Projects** (project.odin, `g.project`): the folder open is the project, its data in
  `.typo/` as Zed's `.zed/`: `.typo/settings.toml` (its settings layer and `[project]
  pinned`) and `.typo/session.json` (its last state), made only when there is something
  to write, with a `.gitignore` holding `session.json*` so the settings can be shared.
  `project_open` drops the last project's settings layer (whatever this one's file
  turns out to be, they never apply to it or reach its file) and has the config
  thread read both; until they land the pending Action
  waits and the window stays hidden at startup. Then the layer applies and, with
  `restore_session`, the session is restored. Leaving (`project_leave`, after the
  unsaved-changes flow) saves its state and closes every pane (local shells end,
  persistent ones go on). It is also saved as it goes (`session_save_frame`: at most
  every `SESSION_CHECK`, written if it changed). A folder opened for a lone file isn't
  a project unless it has `.typo/`. Paths in the files go through
  `project_rel`/`project_abs`. state.json (`App_State`) keeps what isn't per project.
  session.json is read as untrusted (a repository can commit one): `session_read`
  reads no more than `SESSION_MAX_BYTES` and a byte, `session_parse` refuses one past
  it, nested past `SESSION_MAX_DEPTH` (the JSON parser recurses) or with more objects
  or values than typo writes (`safejson.scan`, before anything is made of them), and
  `session_sanitize` keeps the rest to what typo could have written (counts and
  lengths bounded, numbers finite, on Windows no path starting with a separator,
  which merely looking at may connect to another machine, nor one
  `localpath.resolve` refuses (a device's name, `C:x`), each herdr terminal named
  once; what it can't keep is `dropped`), before `session_mark_gone` looks. A field or
  a pane of a type typo can't read (a newer typo's) is left out, the rest restored. A
  session.json not read, or not all of it, is kept as `session.json.bad` before the
  window's state is saved over it (`keep_aside`: one copy, logged); if it can't be
  read or kept, this window doesn't save its own (`Project.session_held`). A session
  that isn't there, or is empty, while another typo's save of it is under way (a
  temporary file of a process that runs, `session_being_saved`) is waited for, at most
  `SESSION_SAVE_WAIT`, then counts as unreadable; quitting ends the wait.
- **A session that ends typo** (restore_mark.odin): before a session is read, the config
  thread puts a mark in state.json (`restoring`: the project, this typo's process id and
  start time, how many times in a row), taken out once the restored window has run
  `RESTORE_SETTLE` with its files loaded, or typo leaves the project or quits. A mark
  whose process is gone means typo ended meanwhile; after `RESTORE_TRIES` in a row (one
  can be the task manager's doing) the project opens without its session, moved to
  `session.json.bad`, and says so. Other windows' marks stay while they run.
- **Settings layers** (settings.odin): `Settings` holds the values in effect (`using
  values: Setting_Values`, read as `g.settings.x`), the user's (`user`, settings.toml)
  and the project's (`project: Setting_Layer`); `settings_resolve` works out the first.
  Keybindings, servers' tables and `terminal.commands` are the user's only. A project's
  settings travel with its repository, so `project_policy` says what its file may do
  with each setting: set it, only turn it off, or nothing (what runs, what agents may
  do, what typo asks first); one it may not set gets a problem. Files are parsed anywhere
  (`settings_parse`) and taken in on the UI thread (`settings_take_user`/`_project`).
  `settings_changed` saves settings.toml, `project_settings_changed` the project's
  file. The settings window's User/Project switch picks the layer shown and changed
  (`shown_values`, `edit_values`).
- **Saving settings** (settings_file.odin, toml/edit.odin): a file is edited in place,
  as Zed and VS Code edit theirs, so comments, formatting, keys typo doesn't know (a
  newer typo's: the installed typo and a dev build share settings.toml) and another
  window's changes stay. What a layer writes (`settings_entries`: the user's values
  that aren't their defaults, keybindings and terminal commands that aren't, servers'
  and plugins' tables; a project's set values and pins) is compared with what it
  wrote when its file was last read or written (`Settings_File.written`), and only
  the difference goes to the config thread as key edits (`Config_Edit`), made in the
  file's text as it is then (`toml.edit`, from the parser's `Document.spans`; new
  lines break as the file did before the edits). A value put back to its default
  is taken out. Reset all takes out every setting, keybinding and `terminal.commands`
  typo knows, and every `[lsp.<name>]` and `[plugins.<name>]` table whole, unknown
  keys in them and the tables of plugins not installed too, as a server's or
  plugin's table is its configuration as a whole (one left with only unknown keys
  would still be read as configured); other keys typo doesn't know stay
  (`settings_file_reset_all`). A file deleted while typo runs puts the user's
  settings back to their defaults. A change that isn't saved is said in a notice,
  once for changes close together (`settings_not_saved`), and in the settings
  window. A file that doesn't parse (`Settings_File.unreadable`; a valid value
  typo's reader can't read yet, a date or a multi-line string, says so), or that
  couldn't be read since its layer started, isn't written until it reads: the
  problem shows with `NOT_SAVED`, and pinning says so (`pins_writable`). An edit
  that couldn't read or write the file (held by another program) is kept and tried
  again (`Settings_File.pending`). One that can't be made where the file has
  something else (`general = 5`, then a key under it) is left out, naming the key
  and the line as read, and the others are made; the file is then read again
  (`CONFIG_READ_AGAIN`), so what typo has is what the file says.
- **Settings window** (settings_page.odin the page, settings_ui.odin its state, keys,
  controls and pickers): the categories (`Section`, so settings.toml's tables) on the
  left, each with its icon; the chosen one's rows on the right
  (`Settings_Window.category`, kept while closed); the search sits level with the
  list's header and the first category with its first row. The panel
  (`settings_rect`) is centered in `SETTINGS_SHARE` of the room below the caption
  strip, at most `SETTINGS_WIDTH` (the widest keeping rows' controls beside their
  text), never narrowed onto the icon rail where the room allows names. The close
  button floats in the panel's top right corner, `CLOSE_INSET` from both edges, over
  either page;
  the headers' controls end where the rows' do (`HEADER_RIGHT`). A search above the
  categories lists what matches in every category, under each one's name, counting
  each category's matches and dimming the rest; a setting also matches its group's
  subheading (`setting_group`), shown over the results from that group. The chosen
  category follows the results: a click on one with matches scrolls them to it,
  scrolling them chooses the one at the top (`follow_scroll`), a focused row chooses
  its own, and the keys choose only categories with matches (`step_category`,
  `focus_categories`), Right or Enter focusing the chosen one's first result. The
  chosen category is scrolled into view once it is laid out at the window's size
  (`nav_reveal`, again after a resize). `items` is every row the list shows, laid
  out or not (`refresh_items`, also run by a key that changes them, so later keys
  that frame see the new rows). One set of sizes spaces it all (`ROW_PAD_X`,
  `CONTROL_HEIGHT`, `CONTROL_WIDTH`, ..., the pickers' pages too): a row's control
  sits at its right in a column of one width, so controls line up and descriptions
  wrap alike (plugin settings' too); a setting's `heading` starts a group under a
  subheading. Number settings have a stepper, or with `Setting_Info.slider` a
  slider shown as a percentage (`slider`, drawn by `draw_slider`): a press on its
  track holds it, outside the row too, its value following the pointer in effect
  (`slider_frame`, before the layout; that setting alone, `preview_setting`), then
  applied in full and saved when let go; Left/Right step it, Home/End go to its
  ends. Neither writes a value that didn't change (`step_setting`), so a project
  doesn't come to set it.
  A keybinding's row puts its controls under its name when they don't
  fit beside it (`binding_stacked`, from their measured widths), wrapping them onto
  more lines (`binding_lines`); only the keybindings in view are laid out
  (`binding_rows`, each row's height from that, between spacers), placed from where
  they started last frame. Keys go to a zone (`Settings_Zone`): the search field,
  the categories (Up/Down, Right or Enter to the rows) or the rows; Tab cycles them,
  Ctrl+Up/Down (or Ctrl+PgUp/PgDn) switches categories anywhere, Esc clears a search,
  then closes. A focus ring shows only for focus from the keys (`nav_ring`,
  `row_ring`). The footer's key hints (`key_hints`: "keys words", the keys in a pill
  drawn as a binding chip is, the words beside it) drop whole hints that don't fit,
  measured as Clay lays them out (`clay_text_width`). Narrower than
  `NAV_RAIL_BELOW`, the categories are icons and the search moves over the
  settings; rows narrower than `TEXT_MIN_WIDTH` beside their control put it under
  their text (`stacked`). In Project scope a category with nothing a project sets
  says so, with a button to the user's settings the keys reach (`Show_User_Item`).
  `settings_focus_item` shows a row's category and focuses it (perf phases).
- **Config thread** (config_io.odin): settings files, projects' files and state.json are
  read and written on one thread, in order; results land in `config_frame`. A timer on
  SDL's timer thread polls the watched files and queues a read when one changed, not
  after typo's own writes (unless the file had changed before one: another window's
  change is then read in). A read that a write typo asked for since overtook is
  dropped, and the file read again once the write is done (`read_again`). A
  settings edit waiting is joined by later ones. A file that couldn't be read, and
  an edit that couldn't read or write its file (`config.retrying`, holding the file
  meanwhile; a change joining it is tried at once), are tried again after a wait
  that doubles up to `CONFIG_RETRY_MAX` (`retry_wait`); a kept edit gets a last try
  when typo quits. state.json is shared with other windows and typos: a write keeps
  their restore marks and the fields this typo doesn't know, changing only what this
  window changed (state_file.odin, `State_Field`, `state_file_write`), and
  one that can't be read as a whole is kept as `state.json.bad`, its readable fields
  used (`state_load`). Without the thread (unit tests) a job runs at once;
  `config_init` starts it in tests too (config_io_test.odin).
- **Keybindings in the settings** (settings_ui.odin): a command's bindings (up to
  `MAX_CHORDS`) are chips; Add records one (a key or a side button), taking it from the
  command that had it (`bindings_add`, `bind_note`), and the text that key types is
  dropped (`drop_text`); Reset puts the defaults back.
  Enter on the row adds, ←→ move between the row and its chips, Delete or Backspace
  removes a chip, Delete on the row resets; a right-click on the row or a chip has Add
  binding and Reset to default (`settings_context_menu`, from `context_menu_frame`,
  which handles right-clicks over the settings window before `ui_interactive` would
  refuse them). A terminal toggle at the row's right says
  whether the command works while a terminal has focus (`Settings.terminal_commands`,
  `DEFAULT_TERMINAL_COMMANDS`); other chords go to the shell. `EDITOR_COMMANDS` have no
  toggle.
- **Git** (git/, git_state.odin): libgit2 does reads and the index in-process
  (git/repo.odin: status by `git.Area`, branch, upstream and ahead/behind, file versions
  as checked out, staging, unstaging, discarding, untracked files to the trash,
  `splice_index` for a hunk, its entry without stat as git apply --cached leaves it;
  git/history.odin: the log, a commit's files and a file's
  versions in a commit and its parent, read as `Read_Log`/`Read_Commit` requests that
  change nothing; the log marks the commits the upstream doesn't have, from a revwalk
  with the upstream hidden, `Commit_Info.unpushed`, and where the upstream's commit is,
  `Log.upstream_at`; commits of the same second are put children first,
  `order_ties`); the git command line commits (`--file=-`, so hooks and
  signing work), pushes, pulls and fetches (git/cli.odin: no console window,
  `GIT_TERMINAL_PROMPT=0`). `git.Worker` owns the repository for writes on its thread,
  takes requests in order, follows each change with a fresh status and hands events
  over (`worker_take`); commands run one at a time on a thread of their own. Events
  from before a folder change are dropped (they carry the folder generation), but how a
  command ended (`Remote_Done.left`: only a failure shows). Quitting would end a running
  one, hooks included, so the unsaved-changes flow waits for it last (`Waiting_For_Git`,
  `git_command_running`; quitting, restarting, opening another folder), its dialog
  offering to go on without; one that fails stops the flow. One of the repository left
  holds up the new one's commands: the pane names it, with Cancel (`git_left_running`,
  `git_left_cancel`). The
  status follows the watcher's bursts (`git_workspace_changed`) and the worker's poll of
  the repository's files (`git.POLL`), so a commit in a terminal shows up; refreshes
  are never closer together than the last one took. A status is about one commit: it
  is read again if HEAD moved meanwhile (`STATUS_READS`), and what the poll compares
  with is noted before it is read, so a change made during it is seen by the next
  poll. A status that fails (a file
  rewritten or held open while it was hashed) is tried again until one succeeds
  (`STATUS_RETRY`, the wait doubling up to `STATUS_RETRY_MAX`) and handed over
  (`Status_Failed`) once `STATUS_TRIES` failed in a row, again only for another reason
  (a refresh asked for or polled after that starts the tries over). The Git pane
  shows it on a line of its own until a status is read (`Git_State.status_problem`;
  before the first, in place of "Reading the repository…"), apart from the note of
  how a command went (`worker_fail_statuses` forces failures for tests). A failed
  push, pull or fetch shows git's words in a dialog that can rerun it in a terminal.
  `git_ui` is the UI thread's share (`git_limit`). Every change of the index (stage,
  unstage, a hunk's splice, discard) goes through `git.change_index`: libgit2 writes
  the whole index it has in memory, as old as the last status, so it is read first
  when its file changed (a git add or commit in a terminal is kept), and a write
  another program made after that read is refused under the lock (the libgit2 patch)
  and the change made again on it (`INDEX_TRIES`). Discard checks out from that index
  (`CHECKOUT_DONT_WRITE_INDEX`, change_index writes it), and only files still as the
  dialog asked about them (`Entry.seen`: the staged blob, and the work tree file's
  size and time, compared at the coarser resolution; carried by `Git_Discarding` and
  `git.Discard`). A forced checkout deletes a file gone from the index (git rm
  --cached in a terminal meanwhile), a folder's files where a tracked file was, or a
  file where its folder was, and writes through a link (`is_link`: a junction too)
  on the way, so those, files staged or written again meanwhile, and submodules are
  kept, each reason a line naming its first file ("Some changes were kept" when
  others were discarded). A file added with git add -N goes to the trash before its
  empty staged version is checked out; nothing is checked out while index.lock is
  there. Deleting untracked files keeps one staged meanwhile. Staging or unstaging
  stages what it can and names the rest; a change of the index that fails reads the
  index again, so the status never shows what isn't on disk. The sidebar's
  right-click menus have Git items for what the status lists (git_menu.odin, `git_menu_items`,
  `Git_Menu_Place`): a file's Open changes (its diff: a conflict, else changes, an
  untracked file, else staged), Mark resolved, Stage, Unstage and Discard changes (an
  untracked file in the tree has Delete instead, one under RECENT Discard changes); a
  folder's, and the project's under the files, Stage all, Unstage all and Discard all
  changes, on the files under it (a rename where it came from too). A repository
  inside the work tree (libgit2 lists it as its folder with a '/') is left out, and
  discarding leaves it as git clean does. Only items that apply show; they post what
  the Git pane's buttons post with `notice`, so a failure shows in a dialog
  (`Op_Failed.title`), discarding asking first.
- **Git pane** (git_pane.odin, `Git_View`, one at most): the upstream and an operation
  under way beside its title (`git_title_note`); a commit message box (Ctrl+Enter
  commits), Commit (its key in the tooltip) and push, pull and fetch; the files in
  collapsible sections with stage/unstage/discard buttons on hover (discard asks
  first), a spinner in their place while one is under way, until the status that
  shows it (`Git_State.changing`, `git.worker_settled`); then HISTORY (collapsed when the pane opens): the branch's commits
  (`g.git.log`, read again whenever HEAD or the upstream moves, `git_history_follow`
  keyed on `Status.head` and `upstream_head`), summaries cut with "…" (`fitted_text`),
  an accent arrow on commits not pushed and the upstream's name in a tag on its
  commit's row (none without an upstream; a diverged upstream isn't in the list), the
  full message in the tooltip; a click opens one to its files (`git_commit_toggle`,
  `g.git.detail`, applied next frame: the open commit's rows use its strings), a
  file's click opens its commit diff (a rename against where it was). Rows aren't
  stored: `row_at` finds one (a `Git_Row_Kind`) from the sections' sizes and the open
  commit's place in the log (`detail_at`). Keys: Up/Down, Enter (diff,
  collapse or open), Space (stage or unstage), Delete (discard), Tab/Esc into and out
  of the box; a header the mouse pressed isn't highlighted, and the first of them to act
  on it only highlights it (`Git_View.unmarked`). Ctrl+Shift+G or the status bar's
  branch item (which closes it while it is in view) opens it as a column
  as tall as the work area on the sidebar's side, `GIT_WIDTH` wide (`place_for_git`).
  A diff opens beside it, as wide as it can (`place_for_diff`): in place of the editor
  in use if that is wide enough (`DIFF_ROOM`), else over the rest, or a column where
  both have room. A note that a command went through goes after `GIT_NOTE_SHOW`.
- **Diff view** (diff_view.odin, diff_load.odin, diff/rows.odin): a file's versions side
  by side: changes (index | work tree), staged (HEAD | work tree), untracked, conflict
  (HEAD | work tree), or a commit's (its parent | it; `Diff_View.commit`, nothing to stage or
  revert); the work tree side is the open editor's text when open. For all but
  a commit's the right side is an editor of the file once loaded
  (`Diff_View.editor`: a view of its document, `plain`, `diff_side`; `diff_editing`),
  framed and drawn by the diff pane: it takes the keys (`focused_editor` is
  `pane_editor`), scrolls both sides (`editor_side_frame`, `diff_view_scroll_to`),
  and its filler rows are gaps set from the rows (`editor_fillers`), so each line is
  level with its row. A staged diff's file may differ from what is staged: each hunk
  has its parts (`Diff_View.changes`, change_parts.odin), − unstages what is staged
  of it, + stages the rest, and one with nothing staged is shaded faintly and not
  counted (`hunk_not_staged`). Without the file (deleted, renamed:
  `staged_diffs_let_go`; its deletion staged) its right side is the staged text,
  drawn, as a commit diff's sides are. The strip between
  the sides drags the divider (`Diff_View.split`; a double press puts it back), and
  the vertical scroll bar's track marks each hunk where the thumb is when it's in
  view (`draw_hunk_marks`, `track_place`). The loader
  threads (diff_loader.odin: one for diffs, one for change marks, one for large files'
  marks, so a slow job holds up only its kind) read both, diff by lines (line endings
  don't count), find changed words and build each side's buffer and highlighter; a job
  that would change nothing (`Diff_Signature`) costs nothing. One with a version over
  `DIFF_LARGE_BYTES` (known from `git.blob_size` and the file's stamp, unread) says so
  (or that it is binary, by its start: `git.blob_start`), with Compare anyway
  (`Diff_View.load_large`). A view closed cancels its job, and quitting waits `LOADER_STOP_WAIT` at most, leaving a thread stuck in a step. Rows
  aren't stored (`diff.row_at`). Each hunk's
  buttons between the sides revert it (in the file's document, one undo step, saved
  when only the diff shows it and nothing was unsaved; else a `Patch_Job`), stage it (`git_splice_index`) or, staged, unstage it. A hunk's bytes
  come from `hunk_bytes` only (change marks too): lines reaching a text's end take the
  line break before them, "\r\n" whole. As the diff doesn't count line endings, lines
  carried to a side take its line ending when it has one kind (`diff.endings`, found
  by the loader, `Diff_Side.endings`; `diff.with_endings`) and go as they are into a
  text with both: a revert in the work tree's, staging and unstaging in the staged
  text's (`splice_index`). A view reloads on
  every new status and once an open editor's edits rest `DIFF_EDIT_DELAY`; one opened
  at a line (`Diff_View.reveal`) scrolls there once loaded. Git and diff panes close
  when they leave the layout (no shelf); the session keeps both. An unfinished
  commit message stays when the Git pane closes (`Git_State.draft`) and in the
  session, for the next one opened.
- **Change marks** (git_marks.odin, `Editor.changes`): beside a text view's line
  numbers, its lines against HEAD's version, as Zed compares, so staging a change
  doesn't take it out of view: a bar on lines added (`git_added`) or changed
  (`git_modified`), a triangle where lines were removed (`git_deleted`), hollow once
  all of it is staged, wider under the pointer. Each change (`Change`,
  change_parts.odin) is put together from the diffs HEAD to index and index to text
  (`diff.compose`), so it knows what of it is staged (`Change_Parts`) and which staged
  bytes it covers; a file HEAD doesn't have is compared with the index. A loader thread computes them (`load_marks`,
  `Marks_Job` from a buffer snapshot) when the editor opens, once edits rest
  `MARKS_EDIT_DELAY` and after every new status; a job whose blobs and buffer
  version are those shown (`Marks_Signature`) costs a lookup. Untracked files, files
  with a version over `LARGE_FILE_BYTES` and rendered Markdown have none; only marks in view are
  drawn. A press on a mark (`change_at`, from `text_press`) expands the change in
  place (`inline_toggle_mark`), as in Zed; a right-click opens the context menu's
  change items (`open_change_menu`): Open diff (the changes diff, or the staged one
  once all of it is staged, right of the editor, at the change), Stage or Unstage
  change (`git_splice_index`) and Revert change (to the staged version, so what is
  staged stays; one undo step, left unsaved, in the text's line endings, `Change_Marks.endings`); each checks the
  marks are still those it was opened on (`Change_Ref`) and, for staging and
  reverting, of the text as it is. The marks are the document's; the loader also
  copies HEAD's lines each change replaces with where each starts and their
  changed words (`Removed_Lines`, counting references, so an expanded change's gap
  keeps its lines when newer marks land).
- **Inline diffs** (git_inline.odin): a text view expands changes in place
  (`Inline_Diff`, per view: anchors at the changes' starts, past the text's end for
  lines removed after the last, or all; matched against the marks whenever new ones
  of the text as it is land, `marks_current`: a toggle meanwhile waits for them,
  `toggle_at`): HEAD's lines in a gap above the change, only its rows in view
  drawn,
  tinted with their changed words, its lines tinted, and buttons (open diff, stage, unstage,
  revert, collapse, `inline_buttons`) at its right while the pointer or the caret is on it.
  The removed lines aren't text, as in Zed: carets, selections and copying pass them
  by. A press on the change's mark, Show or hide change (Ctrl+') and Show or hide all changes (Ctrl+Shift+').

- **Plugins** (src/plugins, plugin_*.odin, docs/plugins.md): Lua plugins, each a
  LuaJIT state on a thread of its own (interpreter only, no `ffi` or `jit`). Limits:
  memory capped, every host step in a state a protected call (`protect`); the
  instruction hook ends a callback past `CALLBACK_LIMIT`, then raises on every
  instruction an error the prelude's pcall/xpcall/coroutine wrappers pass on;
  `destroy` waits `STOP_WAIT`, then abandons a thread stuck in C. A thread finds them
  (the user's folders beside settings.toml, then `builtin/`, embedded). Every callback
  runs in a coroutine: a call of typo's API (`typo.call`) yields up to the host, which
  hands it over and resumes with the answer. `plugins_frame` takes each plugin's
  outbox (bounded, `OUTBOX_MAX` and `OUTBOX_BYTES`; a view's newer tree replaces an
  untaken one) within
  `PLUGIN_FRAME_BUDGET`, frames kept coming while some is left (`plugins_busy`):
  calls run from the `API` table (plugin_api.odin, arguments and results as JSON; an
  entry's `cap` is checked in `api_prepare`, before its `prepare` looks at the disk
  on the plugin's thread, and in `api_run`), trees (a view's UI, flattened, capped and their text cleaned on
  the plugin's thread into an arena, `plugins.Tree`) replace their own plugin's
  `Plugin_View`'s, the old one freed back on the plugin's thread. `Plugin_View` (a
  `Pane_Content`) declares the tree with typo's widgets; text areas and scrolls keep
  their state here, keyed by node id, and clicks and submits go back as UI events.
  Widths are worked out top down from the pane's (`room`; in a row buttons and
  selects give way first, `row_rooms`), measured as Clay measures
  (`clay_text_width`), so no tree widens its pane. Text areas take `value`,
  `on_change` and an Up/Down `history` (`areas_frame`), buttons a `key`, scrolls a
  `reveal`, and a scrolled up `follow` scroll shows Jump to latest. The smaller
  widgets are in plugin_widgets.odin: rows pressed as one button (`widgets_frame`
  finds what is under the pointer within what the scrolls leave in view), icons,
  rings with a tooltip of nodes, a pane header's `actions`, a `popup` under it
  (`PLUGIN_POPUP_LAYER`) and a text area's `choices`. `typo.after`
  timers wait on the plugin's thread (`Lua_Host.timers`).
  Markdown's inline styles and links become a text's `spans` (read by package
  markdown's parser), wrapped by the UI thread a piece per style, each piece as wide
  as it is drawn (plugin_rich.odin, `text_pen`); links follow `mdview.link_action`.
  Code (`lang`) is lexed, Markdown expanded into nodes and diffs computed on the
  plugin's thread (code.odin, markdown.odin); a `select` opens typo's menu
  (`open_plugin_menu`). A plugin's log is a ring of lines on its own thread
  (`log_lines`), written to SDL's log from there. Manifest commands are in the
  palette (recents kept by `<plugin>/<id>`). Files (`typo.files`, plugin_files.odin):
  tokens from `files.open` (an open file's snapshot, else its path) read and written
  on the plugin's thread; an open file's edits go through `files.apply` (one undo
  step, then `editor_save`). Settings (settings_plugins.odin): manifest
  `[[settings]]`, the user's `[plugins.<name>]` tables kept as JSON whether or not
  the plugin is installed, `[plugins] disabled`, the settings window's Plugins
  section; `typo.settings` is merged on the plugin's thread. session.json keeps
  plugin panes with their `panes.set_state` state: a restored one waits as a
  placeholder (`Plugin_View.plugin` nil) until its plugin runs, and is closed if
  the plugin is gone, off or broken (`plugin_views_frame`). The Agent pane
  (builtin/agent) speaks the Agent Client Protocol to the `command` setting's agent
  (Claude Code's adapter by default; its files and what it shows in docs/plugins.md),
  with subagents, recent chats and the plan's limits, a queue Stop holds and never
  drops, and starts it with `control` (the capability): it and what it
  runs use `typo ctl` as the pane (`plugins.control_roots`, `publish_roots`). Its
  prompts, forms and mode select are `decision` nodes (`Node_Flag.Decision`,
  `Tree.asks`): the user's to press, never a control command's. A permission prompt
  is a `whole` column: all it allows is shown as it is (nothing dropped, cut or past
  the edge), or its allowing buttons are off (`Tree.short`, `hold_decisions`; what the
  pane cuts, or hasn't scrolled into view yet, by the last layout:
  `question_frame`, plugin_question.odin); a new way to cut or hide a node's text says
  so there (`lose`, `question_cut`). The call it shows is the JSON as the agent sent it
  (exact.lua), never decoded and encoded again. Code
  blocks have a Copy button. A plugin pane's texts, Markdown, code and diffs take one
  selection in reading order (plugin_select*.odin, `Tree.texts`): places are a text and
  a byte, moved to each new tree (`select_follow`); where texts show comes from the
  frame's render commands (`text_mark` as their user data, `plugin_select_gather`), so
  a new way of drawing a node's text gives its elements the mark. A node's `copy` and a
  button's `copies` reach the clipboard on the user's own press only.
  `plugins.ui_share` is the UI thread's share
  (`plugin_limit`).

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
- The GPU device can go (render_device.odin): a driver update or crash, a GPU switched
  off (a laptop's Eco mode), Remote Desktop. A present finds out; SDL makes a new
  device, its textures emptied, and sends `RENDER_DEVICE_RESET`, or `RENDER_DEVICE_LOST`
  when it can't (the renderer unusable). An event watch notes them as they are sent,
  and the next frame starts by rebuilding everything made with the renderer
  (`render_device_frame`: `gfx.renderer_release`/`renderer_restore`, the text engine
  with its text objects and atlases and the box glyph atlases; `mdview.images_release`),
  on a new renderer if it was lost: its own driver, tried at most every `RETRY_EVERY`
  (`retry_step`) for `LOST_DRIVER_TIME` (no frames meanwhile), then SDL's others.
  While another driver than the one typo started with draws, a thread checks every
  `PROBE_EVERY` whether that one works again (`renderer_driver_works`, Direct3D 11
  only) and typo goes back to it, `BACK_TRIES` times at most, each failure doubling
  the wait. Fonts follow the settings while no renderer is attached (`Text_System.ready`)
  and reopen on a new one. Anything new made with the renderer joins that path. The
  log names the renderer and its GPU (`log_renderer`).
- Strings used by a frame's render commands must outlive its drawing: per-frame strings
  use the temp allocator, and actions that change the panes are deferred via
  `g.pending` (`defer_action`). A click found while declaring a list that would free or
  replace what the list shows is only recorded, and applied before the next frame's
  panes (`clicked`, `chosen`).

## Layout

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

## Markdown

Parser (`markdown.Doc`):
- Per-line block info, reparsed incrementally (`doc_edit`, `doc_update`). A line depends
  only on the previous line's end state; setext headings and table headers look one
  line ahead. `Line_Info.first`/`block_first` give a leaf block's start without
  scanning up. Inlines are parsed per block on demand (table rows cell by cell,
  paragraphs over `MAX_BLOCK_LINES` in pieces).
- CommonMark + GFM + extras, with two live-editing deviations: a lone marker plus space
  ("- ", "1. ") starts an item, and a single "-" is not a heading underline.
- Front matter is the only forward dependency: "---" on line 1 opens it only if a
  closing "---"/"..." follows (`doc_update` reparses from the top when that changes).
  Footnote references need a definition (`doc_labels`).

Rendered view (`mdview`):
- Follows Obsidian Live Preview (lists edit like Obsidian), except: the caretless
  reading state stays (clicking the side margin hides the caret), links follow on
  Ctrl+click only, and the selection grows on release to cover hidden syntax. Only
  http, https and mailto links go to the system at once; a file: link opens in typo,
  any other scheme, and a path to another machine, asks first (`env.open_url`,
  `Opening_Link`); a path that names no file (`local_path` refuses it: a device's, a
  drive's own folder) does nothing.
- Images, embeds and wikilinks look only at local paths (`local_path`, `image_path`;
  a refused image is the "" image, Failed), past links that stay local (`may_look`).
  An image is refused (`Image_State.Refused`, its box saying why) by its file's size
  or its header's before it is decoded (`IMAGE_FILE_MAX`, `IMAGE_SIDE_MAX`,
  `IMAGE_PIXELS_MAX`, which those decoded at once share: `decoding_take`, where one
  without room waits its turn in a list, not on its thread), a PNG's
  data isn't inflated past its header's size (`png_inflates_to_size`), and textures
  are held to `IMAGE_TEXTURES_MAX`, those longest out of view dropped first
  (`image_room`; one refused for it loads again once those in view leave room,
  `images_retry`). Quitting decodes no more (`decoding.stopping`). The media threads
  (media.odin, a pool of `MEDIA_THREADS`) decode images and look up linked files
  (`Lookup_Job`): the candidates beside the document, then a wikilink's name in the workspace's index, which they search there while the app
  holds it (`env.index_hold`/`index_release`; the finder keeps a dropped list until
  let go). A wikilink's target is Pending until then (drawn as found, an embed as
  loading, `LOOKING_UP`; its line's layout is `waiting`), and once known keeps its
  answer while it is looked up again when the index is built whole again (the
  finder's `generation`, which changes when a walk ends or the index is dropped,
  never as it grows). Targets no layout asked for in `WIKI_EVICT_FRAMES` are
  forgotten (`wiki_evict`). A view is ready (`media_loading`) once the lines in
  view have answers and their images are decoded. A Ctrl+click on a link whose
  file is being looked up is followed when it lands (`pending_open`), unless
  another click came first. `mdview.media_frame` (from `app_iterate`, once a frame,
  `media_ui` its share) takes their results; an answer or image that changes what
  a layout shows bumps `media_generation`, part of the memo's key
  (`begin_caches`), so every view lays out again.
- Syntax is hidden except where a selection touches it (a line's block markers, a
  span's inline markers, a whole fence), and the caret line's whitespace is shown, so
  the caret is never in hidden text and typed text is always drawn. Exception:
  indentation Markdown treats as syntax; the caret is drawn where the text starts.
- Tables stay rendered; `textedit.normalize` runs the kind's `snap`
  (`mdview.snap_carets`), keeping carets in cells. Tables fill the column and wrap, or
  widen via their header button (`State.wide_tables`). Dragging across cells selects a
  rectangle, one selection per row (`cell_drag`); typing, deleting, cutting or pasting
  over cells empties them and keeps the pipes (`replace_cells`). `<br>` breaks a cell's
  line and moves as one character. Cells are byte ranges of a row (`Table_Cell`): keep
  table code on them so a CSV view can reuse it.
- List numbers hang left of the item text; each digit takes a cell as wide as the
  font's widest digit, so numbers line up on their dot in any font (`add_marker`).
- While the mouse is down, reveal state is frozen (`hold_reveal`) so text doesn't move
  under a drag; on release the selection grows to what copying takes (`snap_selection`).
- Caches (`begin_caches`): per document (inlines, tables, code blocks, code highlights)
  and per document + selections + column width (line layouts). A new pane width only
  refits tables. Lines have their own heights in a `Height_Map`.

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
- Fonts: three configurable families. The interface uses `.Body`/`.SemiBold`/`.Bold`
  (`ui_font`, default Instrument Sans Medium, `apply_ui_font`); editor and terminal
  `.Editor`/`.Editor_Bold` (`apply_editor_font`); rendered Markdown the `Md_*` ids
  (`apply_markdown_font`). Column width `editor_char_width` (whole device pixels: the
  editor font is laid out in cells, `gfx.CELL_FONTS`), row height `editor_line_height`.
  A caret's place in proportional text: `gfx.text_caret_x`/`text_caret_at`
  (`gfx.text_width` is the inked extent); `gfx.font_metrics` has the cap height for
  optical alignment. Text is subpixel (LCD) below 2x scale with ClearType, else
  grayscale; drawing anything but text outside gfx calls `gfx.flush_text` first.
- Fallback fonts (gfx/fallback.odin, for characters a font lacks) are opened by a
  thread, a set for each pixel size and fit that all fonts of that size share
  (`ts.fallback_sets`), asked for by `ensure_fallbacks` and attached by
  `gfx.fallbacks_frame` at a frame's start, which bumps `generation`. Until then the
  open set nearest in size stands in (a new display scale or smoothing keeps the
  sets of before for it, `fallbacks_keep`; the opener's thread closes them), or the
  characters are left blank (`without_missing`); code comparing what is drawn waits for
  `gfx.fallbacks_opening`. Text is measured through `gfx.string_pixels` (or
  `text_width`), which does both. FreeType allows no font closed while another thread
  opens one: open and close them with `open_with` and `close_font` only.
- A thread nobody waits for is started with `detached.start` (`start_detached` in the
  app), never core:thread's `self_cleanup` or `run`: `thread.start` unlocks the
  thread's mutex after a quick one has freed itself, and what has the memory by then
  is damaged (a thread being started at the time never ran).
- Temp allocator for per-frame data; free owned data (tests use the tracking allocator).
- `@(private = "file")` for single-file helpers, `@(private)` for package internals.

## Planned directions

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
