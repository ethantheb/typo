# Terminals and programs

How it works in detail: terminals, herdr, starting programs. CLAUDE.md has the summary.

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
