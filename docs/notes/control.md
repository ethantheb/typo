# Command line and control

How it works in detail: `typo <file>`, `typo ctl`, permissions. CLAUDE.md has the summary.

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
