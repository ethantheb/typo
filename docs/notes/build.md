# Build and test

What build.py, the tests and the perf suite do, and the patched dependencies.
CLAUDE.md has the commands.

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
