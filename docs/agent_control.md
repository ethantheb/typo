# Agent control

Programs running in typo's terminals (agents, scripts, the user) control the window
they run in with `typo ctl <command>`: list and arrange panes, start terminals, open
files and diffs, run commands, write commit messages, restart typo, and drive and
look at the UI for testing. The user's decisions (unsaved changes, running programs,
a plugin pane's prompts) stay the user's. Committing and pushing aren't offered: an
agent runs git itself.

## Rules

- **Only from inside.** A request is answered only if it comes from a process
  running under one of the window's own terminals (local or pinned). This keeps
  agents to their own window and stops accidents; it is not a security boundary
  against the user's own programs (any of them could start a child under a typo
  shell, or run git itself), so it isn't hardened past that.
- **Never starts typo.** With no window to answer, a command fails with a message and
  a non-zero exit. `typo ctl` is handled before the command line's paths and before
  `forward_to_window`, so it never falls back to opening a window. `typo ctl restart`
  relaunches the window it came from.
- **The user decides.** Closing a file with unsaved changes or a terminal running a
  program, and restarting, go through the user's own flow. `restart` waits for it
  (cancelling replies `declined`); `close` replies that it is asking. A plugin
  pane's decision (the Agent pane's permission prompts and its permission mode:
  buttons and selects marked `decision`, docs/plugins.md) is pressed by the user
  only: no control command answers one, and input that `keys`, `type`, `click`,
  `drag` or `hover` feeds never reaches it. While one is shown (or a decision
  select's menu is open), requests that move input, the focus or the layout are
  turned away; `ls`, `ui`, `screenshot`, `wait`, `log` and `plugin` go on.
- **The user's settings say what a caller may do** (Permissions, below): out of the
  box the Agent pane's agent looks, opens and arranges, is asked about closing, and
  doesn't run, type or restart.
- **Not a sandbox.** Permissions close the way around an agent's own permission
  prompts through typo, and nothing more. What the agent runs or edits with its own
  tools runs as the user: a shell command it was allowed could edit settings.toml.
  Allowing "Run and type" gives it any program (`typo ctl terminal -- <command>`,
  `keys` or `type` into a terminal) and with that every other kind.
- **Hands off the user's focus.** Agent actions never focus a pane or raise the
  window unless asked (`focus`, `--focus`), so the user's typing stays where it was.
- **One action layer.** A request runs the code the UI runs (`run_command`,
  `pane_move` with a `Drop`, `panes_open_file_beside`, `git_commit`, ...), on the UI
  thread at the start of a frame.

## Command line

`typo ctl` marks a control command (a file named `ctl` opens as `./ctl`): a word, as
PowerShell reads a lone `@` as splatting. Output is JSON on stdout; errors are one
line on stderr.

```
typo ctl --skill                     the manual for agents (CONTROL_SKILL)
typo ctl --help                      the commands in short, for people (CONTROL_HELP)
typo ctl ls                          panes, layout, focus, the caller's pane
typo ctl do <command> [--pane P]     a Command by its settings.toml key (allowed ones)
typo ctl open <path>[:line[:col]] [--at P --side S] [--focus]
typo ctl terminal [--pinned | --local] [--name N] [--at P --side S]
                  [--hidden] [--focus] [-- <command line>]
typo ctl move P (--side S --of Q | --edge S | --shelf)
typo ctl focus P | close P | maximize P | maximize --off
typo ctl rename P <name>             a terminal's name
typo ctl diff <path> [--staged] [--focus]
typo ctl git open | git message (<text> | -)
typo ctl plugin [--timeout S] P [<command> [<arg>...]]
                                     a plugin pane's own commands (docs/plugins.md,
                                     Control); "-" is stdin's text
typo ctl restart [--exe <path>]      saves, relaunches in this project
typo ctl permissions                 what the caller may do, always answered
```

Testing (see Testing below):

```
typo ctl wait idle [--timeout S]     until nothing animates, loads or waits
typo ctl screenshot [P] --out <file.png>
typo ctl click (<element id> | <x>,<y>) [--right | --double]
typo ctl drag <from> <to>            press, move over frames, release
typo ctl hover <element id | x,y>    the pointer rests there (tooltips)
typo ctl keys <chord>...             key chords, as settings.toml writes them
typo ctl type <text>                 text input
typo ctl ui <element id>...          where the last layout put them
typo ctl log [--lines N]             SDL's log and the dialogs shown
```

Panes (`P`, `Q`): `self` (the terminal the command runs in), `focused`, `p<id>` (from
`ls`, `Pane.id`: a window's own, so after a restart `ls` again) or the path of an
open file. Sides: `left`, `right`, `top`, `bottom` (right when none is given).

Exit codes: 0 done, 1 refused or failed (the message says why), 2 bad arguments,
3 no window to answer (none runs, or none has the caller's terminal), 4 the user
declined, 5 the user's settings don't allow it.

`ls`: the caller's origin and permissions; each pane's id, kind (`editor`, `terminal`,
`git`, `diff`), title, rect, and whether it is shown, focused or maximized; an editor's
path and unsaved state; a terminal's pinned state, herdr address and `origin` (an
agent's); a diff's path; the Git pane's message.
Also the split tree (axis, ratio, children), the shelf and the project's folder.

Pane commands run the UI's own procs: `open` is `pane_for_file` placed by
`place_beside` (or `--at`), at a line through `editor_when_ready`; `terminal` is
`panes_add_terminal` placed by `place_for` (a hidden one's shell starts once shown);
`diff` is `git_open_diff`, which opens in place of the editor in use as the Git
pane does; `close` is `pane_close`, which may start the unsaved-changes flow (the
reply says it's asking, without waiting).

`do` takes only commands that make sense without a person at the keys
(`DO_REFUSED`): not Copy, Paste or Cut (Paste into `self` would type the clipboard
into the agent), not those that open something waiting for typing (Find,
Rename, Go_To_Line, Find_File, Open_Project, New_File, the symbol finders,
Find_References) or the system's folder dialog (Open_Folder), not New_Window (a
window in front of the user's) and not Restart_App or Quit.
`keys` isn't held to that list: it is for testing, and `run` as every way to press or
type is, so an agent denied `run` has no way past the list. With `--pane` the pane is
focused for it (with `pane_focus`'s side effects; one out of view only has the keys
while the command runs), and the focus put back unless the command moved it or a pane
is maximized. `focus` and `maximize` move the focus.

`screenshot` writes a `.png` file only, and replaces only a PNG (or an empty file):
a request that looks must not destroy anything.

Requests and replies are at most `ipc.MAX_MESSAGE` (64 KB): a longer `type` is
refused by the command line, a longer reply (a big `log`) is an error.

## Permissions

control_permissions.odin. Every request has a kind, every caller an origin, and the
settings (`[permissions]`, the settings window's Permissions; the user's only, never a
project's) say `"allow"`, `"ask"` or `"deny"` for each pair, in effect at once.

| Kind | Commands | Agent | Terminal |
|---|---|---|---|
| `look` | `ls`, `ui`, `screenshot`, `wait`, `log` | allow | allow |
| `open` | `open`, `diff`, `git`, `move`, `focus`, `maximize`, `rename`; `do` with `DO_OPEN` (toggle_sidebar, maximize_pane, focus_next_pane, toggle_markdown_view, toggle_inline_diff, toggle_all_inline_diffs, go_to_definition, go_back, go_forward, show_hover, show_signature_help, next_problem, previous_problem, zoom_in, zoom_out, reset_zoom, open_git); `typo <file>` | allow | allow |
| `close` | `close`, `do close_pane` | ask | allow |
| `run` | `terminal`, `type`, `keys`, `click`, `drag`, `hover`, `plugin`, every other `do` | deny | allow |
| `restart` | `restart` | deny | allow |

- What isn't classified is `run`, the strictest, and tests list every command and
  every `do` command, so a new one has to be decided on. `do`'s saves and edits run
  code or change files, its lists and fields take the user's next keys, and a
  selection would be typed over: all `run`. So is `plugin`: a plugin's commands do
  what the plugin likes (the Agent pane's `send` prompts another agent, its `queue`
  sends what waits).
- **Origins.** `agent`: a process a plugin started with `control`, what it runs, and
  terminals it opened. `terminal`: programs in the user's terminals, a coding agent the
  user starts there too. A terminal made while an agent's `run` request feeds typo
  (`control_feed`, `new_terminal_origin`), or by a plugin with `control`, is the
  agent's (`Terminal.origin`); the session keeps it, and a pinned one also has the
  label `typo.origin=agent` in herdr-core, which counts whatever the session says.
  Until herdr-core said what a pinned terminal is, it counts as an agent's.
- **Checked twice.** On the connection's thread, before anything is done for the
  request (`restart --exe` isn't copied), against what the UI thread published
  (`permissions_publish`); then on the UI thread as it is applied (`control_gate`),
  which decides.
- **ask** shows a dialog naming the caller and all it would do: nothing cut (a request
  too long to show is refused), hidden characters written out. Only the user's own
  input answers it, not within `ANSWER_SETTLE` of it showing; Enter and Esc deny.
  "Allow once" lets that request through if the focused and named panes are still the
  same. The dialog goes when the client does. `click`, `drag` and `hover` can't be
  asked about, as typo can't tell what they would press: they need "allow".
- **A refusal** is an error whose JSON also has `denied`, the setting's path (exit 5).
- **`typo <file>`** (version 1, `--wait` too) needs `open`: a caller under none of the
  window's terminals gets the stricter of the two origins' settings, as it may have
  left an agent's. Another typo asking the window to come forward is let through.
- An agent's paths (`open`, `diff`, `--out`, `--exe`, `typo <file>`) must be on this
  computer (`localpath`): only looking at a share sends it the user's credentials.
- A value that isn't one of the three counts as `"deny"`.

What it doesn't hold back, besides the agent's own tools: a screenshot or the log shows
other panes; opening a file starts its language server, which may run a project's build
scripts; `run` allowed reaches everything, as keys open the palette.

The terms are those of Zed's `agent.tool_permissions` and Claude Code's (allow, ask or
confirm, deny); VS Code keeps such settings out of a workspace's reach too.

## Console

A release typo.exe is a GUI program, and cmd and PowerShell don't wait for one: its
output would come after the prompt and its exit code would be lost. So a release
build also makes `typo.com` (src/console, `cli.console_main`), a console program
installed beside typo.exe, which cmd and PowerShell pick first (PATHEXT): it handles
`typo ctl`, `--help`, `--version`, forwarding `typo <file>` and `--wait` itself, and
starts typo.exe for a window. bash waits for either, and a debug build is a console
program.

## Protocol

Frames as in ipc/message.odin (a u32 length, then NUL-ended fields). Version 2's
fields are `"typo-ipc/2"` and one JSON object (`Control_Args`); the reply's are
`"typo-ipc/2"`, `"ok" | "error" | "declined" | "not_mine"` and a JSON object
(`message` for errors, with `denied` when a setting refused it; the result
otherwise). `typo <file>` keeps version 1. A client that gets a version 1 reply (`Too_Old`) says that window's typo is older and
needs a restart. JSON strings are built with `json.marshal` or concatenated: Odin's
`fmt` reads `{` as a placeholder.

Version 2 clients wait for their reply without a limit (a restart waits for the
user's answer to the unsaved-changes flow); the send and the connect keep their
timeouts.

## Who is calling

The connection's thread takes the client's process id (`GetNamedPipeClientProcessId`)
and walks up its parents (a Toolhelp snapshot) until it reaches the shell of one of
the window's terminals. Each step needs the parent to have started before its child
(`GetProcessTimes`), since process ids are reused; a broken chain or a walk past
`CONTROL_MAX_ANCESTORS` refuses the request. The nearest one found is `self`
(`caller_in_chain`). The walk ends below herdr-core (`CORE_NAMES`), which any terminal
may have started, and at another typo's window (`ipc.window_processes`, from the pipes
that listen): what runs in those isn't this terminal's. Unix
has no walk yet (`conn_client_pid` and `process_ancestors` return nothing), so every
request there is `not_mine` (exit 3); it needs `SO_PEERCRED` or `LOCAL_PEERPID` and
parents from `/proc` or `sysctl`.

- Shell process ids come from `term.session_pid`: a local shell's from its pty, a
  pinned one's from herdr-core, known once attached and changing on a `restarted`
  event. A pinned terminal not attached yet (a restored one still on the shelf)
  can't control the window until it is.
- The list (pane id, shell pid) of terminals whose shell is alive is published
  under a mutex by the UI thread when it changes; the connection's thread does all
  the process lookups.
- A plugin with the `control` capability (the Agent pane) may start a process with
  `control = <view>` (`typo.process.spawn`): it gets `TYPO_IPC`, and it and what it
  runs control the window as that view's pane (`self`), as a terminal's shell does.
  The plugins package lists them (`plugins.control_roots`), each process's handle
  open until it is taken off, so its id isn't reused meanwhile; `publish_roots`
  adds those whose view's pane is open. `restart` still needs a pinned terminal.
- A program that fully detaches from its shell has no chain back and is refused.
- A pinned shell's `TYPO_IPC` names the project; each window showing it is tried
  newest first, and one without the caller's terminal answers `not_mine`, so the
  client tries the next. All `not_mine` is exit 3.

## Server

- A thread per connection (at most `MAX_CLIENTS`; over that, turned away).
- The connection's thread checks the caller, decodes the request (`job_prepare`:
  checks, and work off the UI thread such as restart's copy), queues it with an
  `ipc.Slot` and waits on the slot together with a pending 1-byte read on the
  connection, so a client that goes away is noticed (`slot_abandoned`) and the UI
  thread drops its request.
- `control_frame` (from `ipc_frame`, before `apply_pending_action`) applies one
  queued request a frame and fills its slot. Requests wait while the project loads
  or an action is pending; while the user is asked something (`user_asked`: a
  dialog or the unsaved-changes flow) queued ones are turned away at once
  (`turn_away_queued`), so none answers it for them and no client holds a
  connection waiting (`MAX_CLIENTS` is shared with `typo <file>`). While a plugin
  pane shows a decision (`decision_shown`: a decision's button, `Tree.asks`, or a
  decision select's menu open) only those that would move input, the focus or the
  layout are (`passes_decision` lets `ls`, `ui`, `screenshot`, `wait`, `log` and
  `plugin` through), as they could put the decision under the user's pointer or
  Enter; a prompt left waiting for hours doesn't stop the user's other agents
  looking. `keys` stops pressing once either shows (`user_decides`). `click`,
  `wait` and `screenshot` take frames (`jobs.active`) and hold up the rest; `wait
  --timeout` counts from when the request arrived.
- Input fed by `keys`, `type`, `click`, `drag` and `hover` is marked
  (`g.control_input`: the key being handled, or the frame's pointer and press),
  and a plugin's decision button, its key, a decision select and the menu one
  opened (its highlight, by key or pointer, and its choice) don't take marked
  input (`user_input_reaches`, `menu_takes_input`). A click begun before a prompt
  showed presses nothing there either. Nor does the user's own stray input: a
  decision's button takes no press or key until it has shown `DECISION_SETTLE`, no
  key that soon after typing, and no held key. A question that isn't shown whole,
  or wasn't scrolled to its end yet, takes only an answer that declines
  (docs/plugins.md, `whole`), and marked keys don't scroll it.
- `restart` carries its job in the unsaved-changes flow (`Restarting`); the flow's
  end hands the plan (executable, project) to the connection's thread as the slot's
  data (`Restart_Plan`, as the Restart typo command hands it to its own thread),
  and `unsaved_reset` declines it when dropped. Which reply launches is decided by
  the request (`cmd == "restart"`), never by the reply's text, so a plugin's reply
  can't start a program.
- `server_stop` ends waiting connections (their slots are abandoned) before joining.
- The UI thread only gathers what a reply needs (`control_ui` times its share,
  `control_limit` in the perf suite); a slot hands it over (`slot_data`: `ls`'s
  values, a screenshot's pixels) and the connection's thread encodes it (JSON, PNG).
  `log` reaches the UI thread only to be asked about, `permissions` not at all.

## Restart

`typo ctl restart` (from a pinned terminal only: a local shell, and the agent in it,
would end with the window; refused in a folder that isn't a project, which has no
session):

1. The window runs the unsaved-changes flow, with its own wording; cancelling replies
   `declined`.
2. It saves the session, detaches its pinned terminals and starts the new typo with
   `--after <pid> <project>` (it waits up to `AFTER_WAIT_MS` for this one), replies,
   and quits once the reply was sent (`Control_Call.after`: quitting would cut off
   an unsent reply). The executable is `--exe`, else the
   typo the client ran (the one installed, not the one the window runs from, which
   an install moves aside); it is first copied to `%LOCALAPPDATA%\typo\run\` and the
   copy runs, so neither the build folder's nor the installed typo.exe is held. The
   copy is made on the connection's thread before the window has checked the
   request, so a refused restart still makes it (the next one removes it). The
   Restart typo command starts the program the window runs from, or, when that is
   such a copy, the typo installed if it is newer (`newer_program`).
3. The new typo waits for the old process to exit, opens the project and restores its
   session whatever `restore_session` says; pinned terminals reattach, the caller's
   among them.
4. The client waits (up to `RESTART_WAIT`) until a new window under the project
   answers for its terminal (it lists itself before it has reattached), so the
   agent's next command finds it.

## Testing

What a test needs from a running typo without a person: to act as the user does and
to see the result.

- `screenshot` reads the frame being drawn just before it is presented
  (`control_capture`, `sdl.RenderReadPixels`), all of it or a pane's rect (layout
  units times `gfx.scale`), whatever covers the window.
- `keys`, `type` and `click` feed input the way the perf suite does
  (`handle_key_event`, `g.mouse_pos` and the press flags), so they reach typo as a
  person's would and don't depend on the window having focus. A click takes frames:
  the pointer moves there first (Clay's pointer state is set before requests apply),
  then the button goes down, then up. Element ids are Clay's: "Name" or "Name:index".
- `wait idle` is answered at the end of a frame after it (`control_frame_end`) that
  would let the loop sleep (`g.sleeping`) with nothing animating and no shell still
  being started; until then it
  wakes the loop for another frame, up to its timeout.
- `ui` gives where the last layout put the elements named (`element_rect`).
- `log` returns the last `LOG_LINES` of SDL's log (Clay errors and renderer problems
  go there; `control_log_init` keeps SDL's own output too) and the dialogs shown.

None of them change settings: a test that needs other settings starts a test
instance on a scratch `TYPO_SETTINGS`. The perf phase "typo ctl in the terminal"
(perf_control.odin) checks a terminal's request is answered as `self` and one from
outside is refused; "decisions only the user makes" (perf_decisions.odin) that
control input never presses or highlights a plugin's decision, even let past the
queue, and that while one shows the requests that move input, the focus or the
layout are turned away and those that look go on; `TYPO_PERF_PHASES=<text>` runs
only the phases whose names contain it.
plugin_control_test.odin holds a plugin's reply to never restart
(`test_plugin_answer_is_not_a_restart`).

## Agents finding it

Every shell typo starts has `TYPO_IPC`. `typo ctl --skill` prints a short manual for
agents (`CONTROL_SKILL`, cli/control.odin): the commands, pane references, exit
codes, the rules as they affect an agent, and the test loop (rebuild,
`restart --exe`, act, `wait idle`, `screenshot`). Keep it in step with the commands.
Not built yet: telling agents about it without being asked (a skill file installed
for them, asking first).
