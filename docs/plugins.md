# Plugins

Design for extending typo with plugins: new panes and panels with their own UI,
commands, keymaps, editing features, language features and integrations (an AI agent
panel speaking MCP, linters, formatters). "Built" says what exists; the rest is the
design, "Phases" in what order it comes.

## Built

- **The host** (`src/plugins/`): plugins found on a thread (the user's folders beside
  settings.toml, then those shipped in `src/plugins/builtin/`, embedded with
  `#load_directory`; a user's plugin of a shipped one's name replaces it), a Lua state
  and thread each, inbox and outbox, the sandbox, `plugin.toml` manifests
  (`manifest.odin`; one written for a newer `api` than typo's is refused), processes
  with the `process` capability (`child.odin`: a reader thread per stream posting
  lines, then the exit; started as `process_spawn` starts any child, by full path,
  never finding programs in the project; a `cwd` goes through the app's
  `plugin_full_path` first, `env.folder_path`, so a process never starts in another
  machine's folder; without one in the project's folder, as servers start, else the
  home folder: `Env.project_root`). With
  `control` too (granted only beside `process`), spawn's
  `control = <view>` starts a process with `TYPO_IPC` that, with what it runs,
  controls the window through `typo ctl` as that view's pane (agent_control.md, Who
  is calling), held to the user's settings for agents (its Permissions), as are the
  terminals such a plugin opens.
- **Limits** (host.odin, plugins.odin), so a plugin can't stall or crash typo:
  - Memory: `MEMORY_LIMIT` per state (its allocator). Everything the host does in a
    state runs in a protected call (`protect`), so running out of memory there is an
    error the plugin's log shows, not a crash.
  - Time: an instruction hook ends a callback past `CALLBACK_LIMIT`. Once past it (or
    once the plugin is stopping) the hook runs every instruction and raises an error
    marked `[typo]`, which the prelude's `pcall`, `xpcall`, `coroutine.resume` and
    `coroutine.wrap` pass on rather than catch. `destroy` waits `STOP_WAIT` (500 ms)
    for the thread; one stuck in Lua's C code, where the hook can't reach (a pattern
    search), is left to end on its own and frees its plugin then. The UI thread
    stops a plugin with `destroy_later`: told to stop at once, waited for and freed
    on the reaper's thread, so a stuck plugin never holds a frame.
  - Native stack: plugin threads reserve `PLUGIN_STACK` (512 MB, only reserved), and
    a callback using more than `NATIVE_STACK_LIMIT` (64 MB) of it ends as one past its
    time does, so recursion through C functions (`s:gsub(".", f)`) can't overflow
    the thread's stack and end typo (stack.odin).
  - Handing over: the outbox holds `OUTBOX_MAX` outputs and `OUTBOX_BYTES` (32 MB;
    one output always fits an empty outbox), and the plugin's thread waits for room;
    a view's newer tree replaces one the UI thread hasn't taken. A process's lines
    wait in the inbox up to `CHILD_QUEUE_LINES` and `CHILD_QUEUE_BYTES` (its reader
    waits for room). A line past the process's `line_max` (spawn's option,
    `CHILD_LINE_MAX` (4 MB) unless it asks for more, up to `CHILD_LINE_LIMIT`) comes
    as its start with `on_stdout(line, stream, cut)`'s `cut` true, the rest dropped,
    so the plugin can answer for it. Writes to a process go through its own writer
    thread, `CHILD_INPUT_MAX` (16 MB) at most waiting (`p:write` returns false past
    it), so a process that doesn't read never blocks the plugin's thread. A process
    ends with its tree when it ends, and when `destroy` gives up on a stuck thread
    it ends the plugin's processes and lets the thread's handle go.
  - JSON: decoding refuses text nested past `JSON_DECODE_DEPTH` (200), and text
    whose decoding would take more than the plugin's state has left once its garbage
    is collected (`nil, "not enough memory to decode the JSON"`); encoding refuses
    tables nested
    past `JSON_MAX_DEPTH` (64, so a table holding itself), and measures strings
    before writing them, so output past `JSON_ENCODE_MAX` and a call's arguments past
    `CALL_ARGS_MAX` are refused however they are made up. An event too large is
    dropped with a log line; a call's answer too large fails the call. `json.decode`,
    `json.encode` and `files.read` free their temporary memory before returning.
  - The sandbox also takes `newproxy` away, limits `collectgarbage` to `"count"` and
    `os.date` to C89's formats (others end the process in the C library); the prelude
    keeps its own `string.gsub`/`string.find`, `error` and `coroutine.status`, so a
    plugin replacing them can't get past those checks. A reader function given to
    `load` is read by the prelude, in Lua, and the text handed to LuaJIT's `load`:
    LuaJIT runs a reader inside its parser's own protected call, which would catch the
    hook's error and leave the hook switched off for good.
  - A plugin whose entry fails runs nothing more: its thread ends (its state and
    processes with it), and nothing more reaches it.
- **Its log** (`log_lines`): each plugin keeps its latest `LOG_KEEP` lines (print,
  `typo.log`, errors with their traceback), written to SDL's log from the plugin's
  thread, never the UI thread's.
- **Calls** (`src/plugin_api.odin`): `notify`, `project.root`, `editor.current`,
  `panes.open` (`{path, line?, column?, focus?}`), `panes.open_plugin`,
  `panes.focus_view`, `panes.close_view`, `panes.set_state`, `commands.run`,
  `terminal.run`, `files.open`, `files.apply`. Arguments and results cross as JSON:
  encoded from Lua tables on the plugin's thread, where every call's `prepare`
  decodes them into the fields the call takes, each within its size (a path
  `PATH_ARG_MAX`, a name or command key `NAME_ARG_MAX`, a command line
  `COMMAND_LINE_MAX`), runs the checks that need the disk, and encodes them again;
  the UI thread reads only those few bytes, however much the plugin sent (documents
  cross as snapshots, not JSON). A call typo doesn't have is refused there. An entry
  names the capability a call needs, checked by `api_prepare` before anything looks
  at the disk for it, and again by `api_run`:
  - `editor.current` needs `fs`, and gives the selection only of a file the plugin may
    read (anywhere with `fs = "any"`, in the project with `fs = "project"`).
  - `panes.open` needs nothing in the project, as the user sees the file and the
    plugin doesn't; outside it, `fs = "any"`. A path outside the project as written
    is refused before the disk is asked about it, so the answer doesn't say what is
    there; the rest are resolved where they really lead (`..`, links, junctions), on
    the plugin's thread (`plugin_real_path`). Before anything
    looks at it, a path to another machine than the project's share or to a device
    is refused, whatever the plugin's `fs` (`plugin_full_path`, `localpath.resolve`),
    and so is one through a symbolic link or junction below the project's folder that
    leads to another machine (`localpath.links_stay_local`, which reads the links on
    the plugin's thread): paths often come from what the plugin shows, and looking at
    one on another machine signs in there with the user's credentials. A path from
    the root of a drive (`\x`), as a relative one, needs a project open.
  - `panes.set_state {view, state}` keeps a table with one of the plugin's panes
    (`PLUGIN_STATE_MAX`, 4 KB as JSON); session.json saves it, and a restored pane's
    `open` gets it.
  - `terminal.run {command, cwd?}` needs `process`: a typo terminal running the
    command (`panes_run_in_terminal`), in the project's folder or `cwd` (relative to
    the project, a folder that is there, through `plugin_full_path` as any path).
  - `commands.run` refuses what typo ctl's `do` refuses (`DO_REFUSED`: commands that
    wait for a person at the keys, opening a window, restarting or quitting typo).
    Commands that only move the view, the carets, the find bar's options or the
    panes need nothing
    (`VIEW_COMMANDS`); Close pane closes one of the plugin's own panes freely, any
    other pane (a file, a terminal, the Git pane, another plugin's) only with
    `control`, whose processes drive the window anyway; ones that can start a shell
    (a new terminal, a split) need `process`; every other command (edits, Save, Undo,
    the Markdown edits, Copy, Cut and Paste, which also need `clipboard`) needs
    `fs`, and a focused file the plugin may reach (its real path, inside the project
    with `fs = "project"`). It is refused while the user is being asked something.
  - `control.reply`'s answer must be one strict JSON value, nested at most 128 deep
    (checked on the plugin's thread without recursion before it is validated); one
    longer than typo ctl's frame becomes a failure saying so, and an error message
    is cut to 4 KB so the reply fits.
  - `notify` while the user is being asked something (a dialog, the unsaved-changes
    flow) waits, at most `NOTICES_MAX` (4) notices, the oldest dropped, and shows
    once they answer.
  - A plugin has at most `PLUGIN_VIEWS_MAX` (8) panes of its own, and its calls add
    no pane once the window has `PLUGIN_PANES_MAX` (32).
  - Text a call shows is cut (a notice's title and text). So is a tree's text the
    tree's words don't count: a tooltip (`PLUGIN_TIP_MAX`), a pane's title and a
    select's options in its menu (`PLUGIN_LABEL_MAX`).
- **Files** (`typo.files`, with `fs`; `src/plugin_files.odin`): `typo.files.read(path,
  {line?, limit?})` (lines from `line`, at most `limit`, sliced in Odin) and
  `typo.files.write(path, text)`, each returning the text (or true) or `nil, why`.
  A relative path is the project's; the real path decides, inside the project unless
  `fs = "any"`; another machine's or a device's isn't looked at, as for `panes.open`.
  `files.open` (prepared on the plugin's thread) hands the plugin a
  token: for a file open in an editor (found by its path or where that leads,
  `pane_with_real_file`, as `panes.open` finds it), a snapshot of its text
  (`buffer.snapshot`, taken on the UI thread, which copies only the piece list); else
  its path. The plugin's
  thread reads through it (the snapshot, or `read_file_shared`) or writes: a file no
  editor shows with `savefile.save` (links, permissions and attributes kept; the
  watcher sees a change), an open one as a line diff of the snapshot
  (`diff.lines`, on the plugin's thread) that `files.apply` applies on the UI thread as
  one undo step if the buffer is still the snapshot's (the same stores, at the same
  version: an editor opened again has another buffer), then saves as it is
  (`editor_save(exact = true)`: no spaces trimmed, no final line break added, so what
  the plugin wrote lands as written). The edits staged for it are copies outside the
  plugin's memory limit, so a plugin's staged edits hold at most `FILE_STAGED_MAX`
  (64 MB) in all, and a write's text at most `FILE_READ_MAX`. The prelude tries again
  once if the text changed meanwhile. An open
  file isn't written while it has unsaved edits (saving would take the user's edits
  with it) or a change on disk waits for the user (`Disk_State.pending`, `reload`).
  Only UTF-8 text is read (it crosses as JSON), up to `FILE_READ_MAX` (64 MB, a file's
  size checked before reading). Tokens are per plugin (`FILE_TOKENS_MAX`), taken once
  (used the wrong way, they go too), none for a stopping plugin, and go when the plugin
  stops. The C functions behind `typo.files` are the prelude's alone, so edits staged
  for an open file are always applied (or refused) at once.
- **Plugin panes** (`src/plugin_view.odin`, `Plugin_View`), nodes:
  - `column`, `row` (`wrap`: children that don't fit go onto the next line, as
    words do), `scroll` (`follow` keeps it at its end until the user scrolls it up,
    and then shows a Jump to latest button at its foot; `reveal = <id>` scrolls that
    node into view whenever the value changes, unless it is in view; `max_height`:
    as tall as what it holds, up to that, keeping `SCROLL_KEEPS` of the pane's height
    when the pane is short), `spacer`, `divider`. A column or row with `on_click` is
    one button: it is lit under the pointer and a press let go on it, on none of the
    widgets in it, clicks it (`widgets_frame`, plugin_widgets.odin, which also finds
    the widget under the pointer within what the scrolls around it leave in view). A
    `follow` scroll holds still when a row in it is clicked, so what it opens stays
    under the pointer (`scroll_hold`). A column's `outlines = <text area>` lights its
    border while that has the keys.
  - `icon(name, {color?, width?, tooltip?})`, names from `Icon_Name`.
  - `ring({id, value, color?, on_show?}, children)`: a circle filled by `value` (0 to
    1); its children are laid out in its tooltip, `on_show(view)` runs as that comes up.
  - `actions({...})`, a child of the root: buttons in the pane's header, before the
    split buttons. `popup({id, on_close}, {...})`, another: a panel under the header
    at its right; a press outside or Esc runs `on_close`, and it covers the pane's
    widgets under it.
  - `text` (styles `body`, `small`, `heading`, `bold`, `mono`: the editor's font,
    wrapped; wraps; `max_lines` shows
    at most that many lines, the last cut with "…", `clamp_lines`; in a row a text
    is laid out at the width the row gave it). Nothing a tree holds
    widens its pane, however narrow: each node's room (its width) is worked out top
    down from the pane's (`node_ui`'s `room`, at least `PLUGIN_MIN_WIDTH`). In a row,
    buttons and selects want their label's width and give way first, selects before
    buttons, down to a few letters with "…" (`row_rooms`, `give_way`, `fit_label`);
    the rest is shared among the flexible children (`share_room`). Widths are Clay's
    own measure (`clay_text_width`: whole device pixels a word), so what fits by it
    fits when laid out. Clay breaks text only at spaces and line breaks and measures
    a text's least width by its longest word, so a word wider than its room is broken
    onto lines (`break_long_words`); with too little room to wrap into, a text shows
    its first line cut. Code and diff lines are cut to their block's room
    (`code_room`, `fit_line`), since only blocks within `ROW_CLIP_BUDGET` clip.
  - `code(text, {lang?})`: the editor's font; with a `lang` ("python", "rs", a fence's
    name: `syntax.language_for_name`) each line's runs of one highlight, lexed on the
    plugin's thread by `syntax.lex_line` (code.odin) and drawn in the theme's syntax
    colors. A code block under the pointer shows a Copy button at its top right.
  - `markdown(text, {color?})`: expanded into nodes on the plugin's thread
    (markdown.odin): paragraphs, headings, list items with their bullet, number or
    task box, quotes with a bar, tables as written, rules, and fenced code highlighted
    by its fence's language. Inline Markdown is read by typo's own parser
    (`markdown.inline_parse`, the spec-tested one rendered Markdown uses): its markers
    go and what they mark becomes the text's `spans` (`Text_Span`: strong, emphasis,
    strikethrough, code, links with their destination; escapes and entities resolved;
    raw HTML, math and wikilinks kept as written). A text with spans is wrapped by
    the UI thread itself (plugin_rich.odin), each line a row of pieces of one style,
    each piece in a box as wide as its text is drawn (`text_pen`: Clay measures words
    by their ink and a space alone, which would run a piece into the next); lines
    are filled by an estimate and held to the room by the exact widths. Strong text
    takes the interface's semibold, emphasis its italics (`Font_Id.Italic`,
    `Bold_Italic`), code the editor's font on the code background; a link is in
    `accent_text`, underlined while hovered, its destination in the tooltip, and a
    click follows it as rendered Markdown does (`mdview.link_action`: web and mail
    addresses open, files open in typo from the project's folder, anything else
    and a path to another machine asks, a path that names no file does nothing).
    Such a text takes at most `rich_rows` lines (one per `RICH_LINE_BYTES` and line
    break, what its elements are counted by); past them, in a very narrow
    pane, the rest is plain. Over the tree's element budget texts lose their spans
    first, oldest first. The nodes count against the tree's limits as any do.
  - `typo.diff_counts(old, new)`: the lines a diff adds and removes.
  - `diff({old, new, path?})`: a Myers line diff (`diff.line_hunks`) of the two texts,
    the lines removed and added on the theme's `diff_removed`/`diff_added`
    backgrounds with a sign, `DIFF_CONTEXT` (3) lines of context around each change and
    a gap line between changes further apart, each side highlighted for `path`'s
    language. A diff whose texts don't fit the tree's text says so instead.
  - `select({id, value, options = {{value, label, tooltip?}}, tooltip?, on_change})`:
    a button with the chosen option's label; a click opens typo's menu of the options
    (`open_plugin_menu`, all of a select's `SELECT_MAX_OPTIONS`, scrolling past the
    window's height to the chosen one, which is checked, each with
    its tooltip; pointer input through `ui_interactive`), and a choice posts a
    `change` UI event with its value to `on_change(value, view)`. The menu keeps its
    own copies of the labels, as the plugin's tree may be replaced while it is open.
  - `button` (`icon`, alone or before its label; `quiet`: no fill until it is under the
    pointer, as a select's; `shown_on = <node id>`: floats over that node's bottom
    right corner while the pointer is on it, taking no room; `primary`, `disabled`,
    `submits` = a text area's id, `key` = "enter" or "escape": pressed by that key while the pane has the keys, unless a text area
    holding text has them; the tooltip names it), `textarea` (Enter submits,
    Shift+Enter breaks the line, `focus`, `keep_text`; long lines wrap, and past
    `TEXT_AREA_MAX_LINES` rows it scrolls). `value` sets its text whenever it differs
    from the value given last; `on_change(value, view)` hears its text once a frame
    it changed (`areas_frame`); `history` (oldest first, the last
    `TEXTAREA_HISTORY_MAX` kept) is walked by Up on its first row and Down on its
    last, the draft coming back past the newest. `bare` leaves out its frame, `rows`
    is its least height. `choices` ({value, label, tooltip?, checked?}, at most
    `CHOICES_MAX`) are listed with it, filtered by what is typed (`fuzzy`), Up, Down
    and Enter or a click choosing one: over the box while its text starts with
    `trigger` and is one word, the choice put in the box; without a `trigger` always,
    under it, the choice's value submitted, `empty` shown when none matches.
  - `decision = true` on a button or select marks a choice only the user makes
    (`Node_Flag.Decision`; the Agent pane's prompts, forms and mode). It takes
    the user's own presses only: input `typo ctl` feeds (`keys`, `type`, `click`,
    `drag`, `hover`, `g.control_input`) doesn't press it or its key, nor move or
    choose in the menu it opened. A tree with a decision button that isn't
    disabled asks the user (`Tree.asks`, worked out on the plugin's thread):
    meanwhile, and while a decision select's menu is open, typo ctl's requests
    that move input, the focus or the layout are turned away (`decision_shown`;
    those that look go on). This stops the direct approval of a prompt only, not
    an agent that runs other programs (docs/agent_control.md, Not a sandbox). A
    decision's button takes nothing until it has shown `DECISION_SETTLE`, nor a key
    that soon after typing, so a message sent with a double Enter approves nothing;
    a held key presses no button. Nor does one press without a label, or in a pane
    that isn't drawn (too much beside the other plugin panes).
  - `whole = true` on a column marks a question (`Node_Flag.Whole`): what a decision
    in it allows is shown whole and as it is, or can't be pressed. In it text loses
    nothing (`visible_text`, visible.odin: a character without a look of its own, by
    its Unicode category, shows as `<U+202E>`, a right-to-left letter too, as a line
    starting with one is laid out from the right, its Latin text included; a run of
    over 40 spaces shows as `<4000 spaces>`), `max_lines` counts for nothing, code is text
    that wraps, Markdown keeps its inline marks, links and entities as written, a
    diff has every line, long lines and labels wrap. If a limit cuts any of it all
    the same (`Tree.short`), its decisions are off but those with `declines = true`,
    and a column's last text with `when_cut = true` shows, only then. What the pane
    cuts is judged by the host from the last layout (plugin_question.odin,
    `question_frame`), never by the plugin: those decisions also stay off, their keys
    too, until every scroll in the question was at its end once, in view (a line under
    it says there is more below; the question asked anew starts over, `Tree.question`),
    and while the question reaches out of the pane, a text in it has no room or a
    scroll in it couldn't clip. What declines always works. Page Down, Page Up and End
    scroll the first question (`question_key`), the user's own keys only and not while
    the text area that has the keys has text.
  - `first = true` on a child fills it before the others, so it is what is there when
    a tree is past its limits (the Agent pane's docked part, before its
    conversation).

  Colors are theme names (`tree.odin`'s `color_of`). Text areas and scrolls keep their
  state on the UI thread, keyed by node id, and lose it when a tree no longer has the
  id. Old trees go back to the plugin's thread to be freed (freeing an arena takes
  milliseconds). A plugin's trees reach only its own views.
- **Trees** (tree.odin), built on the plugin's thread:
  - A node without an `id` gets one by its place: `"1"`, `"1.2"`, `"1.2.3"`. Widgets
    that keep state (text areas, scrolls, selects) without one are numbered by their
    order among those of their kind instead (`"textarea:1"`), so nodes added around
    them don't move their state to another box, and the log says once per view that
    they want ids. An id used twice in a tree becomes `id#2` and so on, and the log
    says so. A plugin's ids are at most `ID_MAX` (128) bytes, and a "/" in one
    becomes "|", as "/" starts the names the UI thread gives a node's parts
    (`<id>/copy`, `<id>/latest`); a button's `submits` and a scroll's `reveal` are
    read the same way, so they still name the node. A select's values are kept
    exactly and count against `TREE_MAX_TEXT`; other name fields are read up to 1 KB.
    A view's title is its first line, at most `TITLE_MAX` (256) bytes once cleaned.
  - Limits: `TREE_MAX_NODES` (2 000) nodes, `TREE_MAX_DEPTH` (64) levels,
    `TREE_MAX_TEXT` (1 MB) of text and `TREE_MAX_RUNS` (4 000) highlighted lines and
    runs (past it code is drawn plain and diffs are cut). A code or diff node draws at
    most `NODE_MAX_LINES` (500) lines, then "… N more lines". What the pane lays out is
    budgeted too: `TREE_MAX_ELEMENTS` of Clay's elements and `TREE_MAX_WORDS` words
    (lines past them go), and all plugin panes in a frame `PLUGIN_FRAME_ELEMENTS` and
    `PLUGIN_FRAME_WORDS`, which main.odin adds to Clay's capacities. Past one the tree
    is cut, the log says why once each time the problem changes, and the plugin gets
    a `tree_cut` event (`{view, problem}`) for every tree cut (not for code drawn
    plain), so one that shows less each time gets to one that fits. `typo.words(text)`
    counts a text's words as a tree does.
  - Text is cleaned for the fonts: CRLF and CR become a line break, tabs spaces to the
    next 4 columns, escape sequences and other control characters go, invalid UTF-8
    becomes U+FFFD. Copying code or a diff gives its tabs back (`Node.tabs`).
  - A `scroll` clips only while the frame's `ROW_CLIP_BUDGET` lasts; past it, it shows
    what fits.
- **JSON**: `typo.json.encode`/`decode`; `typo.json.array(t?)` marks a table to encode
  as an array even when empty (`[]`, as `mcpServers` needs), and decoded empty arrays
  stay arrays when encoded again. Numbers encode as JSON has them (no `+` sign).
  `typo.json.members(text, key...)` lists what an object or array in `text` holds,
  each value as it is written there (`json`, and `text` for a string that says all
  its characters), and gives nil for what can be read in two ways: decoding loses
  nulls, a large number's digits and a name given twice.
- **Marked text**: `typo.marked(text)` gives how many characters a question shows as
  codes, and the longest run of spaces it writes as a count (0 for none).
- **Settings** (manifest `[[settings]]`; settings_plugins.odin): each has a `key`, a
  `type` (`string`, `bool`, `number`, `list` of strings, `choice` with `options`), a
  `default` of its type and a `description`; a manifest with a bad one is invalid. The
  user sets them in settings.toml's `[plugins.<name>]` (user-only: a project's file
  setting `[plugins]` is a problem). typo keeps each table as JSON without knowing it,
  and edits settings.toml in place (only the keys it changes), so tables of plugins
  that aren't installed (or broke) survive as written. The settings window's Reset
  all is the exception: it takes out every `[plugins.<name>]` table whole, of
  plugins installed or not, unknown keys too, with `[plugins] disabled`.
  Before the plugin's entry runs, `typo.settings` holds the defaults under the user's
  values; a value of the wrong type or a key the manifest doesn't declare is a problem
  (the plugin's log, and its row in the settings window) and the default is used. A
  change to the table posts the `settings` event with the merged values (and
  `typo.settings` is replaced first).
- **Turning plugins off**: `[plugins] disabled = ["name", ...]`, built-in ones
  included. A plugin turned off stops (its panes close); one turned on is found again
  (`plugins.find`, skipping those running). Every plugin found is in a catalog
  (`plugins.catalog`, with its manifest or the problem with it).
- **The settings window's Plugins section**: each plugin found with its version,
  description, what it may reach (or why it can't run: its manifest, its failure, its
  settings' problems), an On/Off switch (applied next frame: stopping closes panes
  whose strings this frame may still draw) and its settings with their values, shown
  read-only: they are edited in settings.toml.
- **Restarts**: session.json keeps each plugin pane (its plugin, kind, title and
  state). A restored pane is a placeholder (`Plugin_View.plugin` nil) drawn empty under
  its saved title: it doesn't hold back the first frame. `plugins_frame` hands it to
  its plugin once that runs (`view_open` with `saved`), and closes it (the tree closes
  up, the focus moves) once the plugins are all found and its plugin isn't among them
  (removed, turned off, or its manifest became invalid), if the plugin failed, or if
  it doesn't draw the pane within `PLUGIN_RESTORE_WAIT`. A kind registered late gets
  its waiting panes (the prelude keeps them until `register_pane`, then opens them in
  a task of their own, `typo._later`).
- **Control** (`src/plugin_control.odin`): `typo ctl plugin [--timeout S] <pane>
  [<command> [<arg>...]]` reaches a plugin pane's own commands, which its kind
  declares in `register_pane`'s `control` table (`name = function(view, args,
  request)` or `{ run = fn, doc = "..." }`). Without a command it lists them with
  their docs. The pane's plugin gets a `control` event with an id; a command
  returns its answer (or `nil, why`), or keeps `request` and calls
  `request:reply(value)` or `request:fail(why)` later (the Agent pane's `wait`
  answers once its turn ends). The request waits on the UI thread, outside typo
  ctl's queue, so other requests go on; it is dropped when its client goes away,
  and fails when the plugin stops or `PLUGIN_CONTROL_TIMEOUT` (30 s, `--timeout`
  up to an hour) passes. An answer is cut to what one typo ctl frame holds. An
  answer is only ever a reply: whatever its text, it doesn't act as another typo
  ctl command's (a restart's plan comes from the restart request itself). A
  decision the user makes isn't a control command: a request may come from the
  pane's own agent (`self`), or from any program through a terminal it starts.
- **Selecting and copying** (`src/plugin_select.odin`, `src/plugin_select_draw.odin`,
  `src/plugins/select.odin`): a pane has one selection (`Pane_Selection`) over its
  texts, Markdown, code and diffs, as a web page has; plugins do nothing for it.
  - The plugin's thread lists the tree's texts in reading order (`Tree.texts`), with
    what sets each apart from the one before it (a paragraph, a line, a space) and a
    list item's marker. A place is a text and a byte in it; when a new tree lands
    it moves to the node with the same id, through what changed in its text
    (`select_follow`), else to the same text under another id, else into the rest of
    the selection. Text whose node has an `id` is followed best.
  - What a ring's tooltip, a popup or `actions` hold isn't selected. A row with
    `on_click` is clicked by a press let go in place; a drag from it selects.
  - A drag selects from anywhere to anywhere (words after a double press, paragraphs
    or lines of code after a triple), Shift+press extends, a drag past a scroll's edge
    scrolls it. A selection begun in a scroll stays in it. Presses on controls and the
    scroll bar are theirs and keep it; a text area's press drops it; a link is followed
    when let go of, unless it was dragged from.
  - Copy takes the text area's own selection, else the pane's. Select all is the text
    area's while that has the keys and some text, else it takes the whole scroll. Esc
    drops it. Text typed while no text area has the keys goes to the one that had them
    last. A right-click has Copy, Select all and, over a node with `copy`, Copy message.
  - Copied text: paragraphs apart, wrapped lines whole, list items with their markers,
    code as shown (tabs are spaces already), a diff within more text with its signs.
  - `copy` on any node but a select or text area is the text that copies it: a string,
    or `true` for the node's own source (`markdown(text, {id = "m1", copy = true})`); at
    most `TREE_MAX_COPY` a tree. `button({id, label, copies = "m1"})` puts that node's
    `copy` text (else what it shows) on the clipboard, `button({id, label, copy = "..."})`
    its own. The host does it, on the user's own press only (not typo ctl's, as for a
    `decision`), so a plugin needs no capability and can't write the clipboard by itself;
    `on_click` is optional beside it.
  - Each text's element carries a mark (`text_mark`) as its Clay user data;
    `plugin_select_gather` finds the lines drawn from the render commands, so only text
    in view is looked at, and only a selection's ends and the pointer's line measured.
    A selected text's lines are one shape under it (`gfx.fill_selection`). The work is
    in `plugins.ui_share`.
- **Timers**: `typo.after(ms, fn)` runs `fn` as a task of its own once `ms` have
  passed and returns a timer whose `:cancel()` stops it. The plugin's thread keeps
  them soonest first (`Lua_Host.timers`, at most `TIMERS_MAX`, 64, each within
  `TIMER_MAX_WAIT`) and waits on its inbox no longer than the next one's time;
  a due timer joins the `later` queue, so it runs after the message under way.
- **The UI thread's budget**: `plugins_frame` applies at most
  `PLUGIN_OUTPUTS_PER_FRAME` outputs of each plugin and spends at most
  `PLUGIN_FRAME_BUDGET` on all of them, checked after each output (the plugin going
  first always gets one in), the plugins taking turns at going first; what is left
  keeps frames coming (`plugins_busy`). Long words (base64, minified JSON) are broken
  a piece at a time, each measured on its own (`text_fit_prefix`), so one costs what
  its pieces do.
- **Closing**: what plugins' threads call back into (wake, log, the control
  variable) goes through a lock and does nothing once `plugins_destroy` has closed
  it (`plugin_gate`), as a thread stuck in Lua's C code outlives it.
- **Commands**: a manifest's `[[commands]]` are in the palette, after typo's, with the
  plugin's name; running one posts the `command` event. A plugin turned off or whose
  code failed (its thread has ended) has none listed. The palette's recent plugin
  commands are kept in state.json by `<plugin>/<id>`, as they were, so they survive a
  plugin's removal; recent ones come first among the plugins' commands and keep
  `FINDER_BOOST` with a query. Plugin commands can't be bound to keys yet.
- **The Agent pane** (`src/plugins/builtin/agent`): a coding agent in a pane over the
  [Agent Client Protocol](https://agentclientprotocol.com), as Zed's agent panel. It
  runs the `command` setting (default `["claude-agent-acp"]`, Claude Code's adapter)
  in the project's folder and speaks JSON-RPC a line at a time: `initialize`
  (`fs.readTextFile`/`writeTextFile` offered, `terminal = false`: commands run on the
  agent's side, their output streamed as display terminals, `_meta.terminal_output`
  and `terminal_output_delta`, Claude Code's adapter's extension that Zed shows), a
  system prompt line saying where it runs and that `typo ctl` controls the window
  (to an agent whose `sessionCapabilities` take `systemPrompt`), `session/new` or,
  for a restored pane, `session/load` (the agent replays the conversation),
  `session/prompt`, `session/cancel`, `session/set_mode`, `session/set_config_option`.
  Its files: init.lua (the connection, the session, messages), transcript.lua (what
  the agent sent), view.lua (the drawing), prompt.lua (permission prompts), usage.lua,
  history.lua, forms.lua and control.lua.
  - *The conversation*: streamed Markdown; a line for each tool call (its kind's icon,
    its title, an edit's line counts, a failed exit code, a button opening the file at
    its line), which a click opens to its command, output or diff, the end of a running
    command's output under it; finished reads and searches in a row as one line;
    thinking, notices and compaction as lines too.
    A message copies as its Markdown, by the button beside it under the pointer or a
    right-click's Copy message.
  - *Subagents* (`subagent_update`, offered with `clientCapabilities.subagents`): a card
    where each was started with its name, role, state, time and what it is doing,
    opening to its own transcript, Stop where its capabilities have `cancel`
    (`session/cancel` with its id). They go on after the turn; the line over the box
    counts and lists them. At most `SUBS_MAX` are kept, `SUB_ENTRIES_MAX` entries each,
    and an open card takes at most `SUB_NODES` of the tree. More at once have no card,
    but what they ask is asked, of "a subagent".
  - *What waits for the user* is docked over the box, the first asked shown and how
    many wait: a permission prompt, or the agent's questions (`elicitation/create`,
    forms of plain properties; anything else is refused). `$/cancel_request` takes one
    back. A prompt is a question (`whole`): the call as it was when asked about (a
    copy, `prompt.call_of`; each ask has a `uid` of its own, so its buttons settle
    anew), under a heading in typo's words (by the call's kind, but one with a
    `command` always asks to run it) with a subagent's title on a line of its own. What
    it shows is the call as sent (exact.lua: the JSON text of its title, `rawInput`,
    content and locations from the line they came in, kept while the call runs): the
    command, files and changes stand first to read it by, then its input as its JSON,
    but for one whose fields are all plain strings under known names or numbers,
    booleans and nulls: these show by name, word for word, the latter as written, over
    the command (`timeout: 600000`); its content's JSON too unless all of it stands
    above, and its locations' unless each is listed by its path and line. Over a long
    or odd text is what to look out for in it (its length, runs of spaces, codes, and
    text of its own that looks like typo's marks for those). What the agent says of the
    call (its description, then its title and texts) is labeled as the agent's, and an
    option whose name doesn't say its kind has that added. A call that says nothing,
    can't be read for sure, isn't all there any more or is too long to show whole can't
    be allowed, and says so; one without a way to decline has Dismiss.
  - *Queued messages* are listed over the box while the agent is busy, starting or
    loading. Each can be sent now (into the turn under way with the adapter's
    `_session/steering`, where offered, else as the next), put back in the box or
    removed (each by its own `uid`). A message goes once, to the conversation it was
    written for, or stays in sight, held (`item.held`) until the user sends it: after
    Stop, an error answer, an agent that ends or fails, a write that failed, a
    conversation left or one that couldn't be loaded. One on its way into a turn
    (`item.steering`) can't be edited or removed, and nothing is sent until its answer
    says whether it went. Without an answer (the conversation left, the agent gone, an
    answer typo can't read, a restart) it is held as one that may have been sent
    (`"maybe"`), which only its own Send sends again. They are
    kept with the pane's state and come back held, as a session file may be a
    repository's; the row of one that doesn't fit (`KEPT_QUEUE`) says so, and the
    restored pane how many there were.
  - *The ring* in the box's row fills with the context used; its tooltip has the tokens,
    the cost (the agent's estimate) and the plan's limits with when they start again.
    The limits come from `usage_update`'s `_meta["_claude/rateLimit"]` and, when the
    tooltip shows and `REFRESH_SECS` passed, from the adapter's `/usage`, asked in a
    session of its own that isn't saved; it makes no model call, and isn't asked again
    if it ever says it took tokens. The session is closed after, or used again with an
    agent that closes none. Only what an agent said shows, with its age; times out of
    range aren't taken (`time_of`).
  - *Recent chats* (the header's history button): the project's sessions from
    `session/list`, filtered as typed, loaded with `session/load`. The `history_count`
    and `history_days` settings bound the list only: the transcripts are Claude Code's
    and typo deletes none. Leaving while a turn or a subagent runs asks first.
  - The plan is a line that opens to its steps, gone once a turn ends with all of them
    done; the agent's commands are the box's
    choices after a "/"; the mode, model and effort are selects under the box.

  Stop also marks the turn's unfinished tool calls cancelled, as ACP asks; New is a new
  session on the same process, and the session's title is the pane's. Without the
  adapter it shows an install card ("Install in a terminal" runs `npm install -g
  @agentclientprotocol/claude-agent-acp`, then Try again, which starts no second agent
  while one runs); an agent that ends, or fails to start, shows its exit code and last
  stderr lines, holds the messages queued and drops its prompts. One whose `initialize`
  or `session/new` fails (not logged in), or an empty `command`, is said the same way
  and the agent ended, so nothing waits for it; so is one that can't be written to
  (`p:write` refused: it doesn't read its input). The next message starts the agent
  again on the same session (`session/load`), its replay of what the pane already shows
  hidden. A restored pane starts no agent by itself, as its session may come from a
  repository's `.typo/session.json`: it offers Continue conversation, and the agent
  starts (and loads the conversation) on that or the next message. Answers are checked
  against the agent and conversation they were for (a conversation counter, and a turn's
  for prompts), and the agent's requests against its process and the session they name,
  so a replaced agent's or a left conversation's late answers change nothing and its
  requests are answered with nothing done; every request gets an answer, an error if
  handling it failed or its message couldn't be read (past `LINE_MAX`, 96 MB, not JSON,
  nested too deep; its id and what it is come from its top level keys). A message that
  can't be read or answered is said in the pane, one entry for each agent. Past
  `BULK_KEEP` (64 MB) the conversation and its subagents' let go of their oldest texts,
  diffs and output, their cards staying. An answer without an error went, whatever its
  result (`null` too). What the agent sends is checked before it is drawn (lists that
  aren't lists, texts that aren't strings), and an entry or a part of the pane (the ring,
  the chats, the plan) that can't be drawn all the same shows a note in its place. The
  conversation shows the entries that fit its budget of nodes and words (`LOG_NODES`,
  `LOG_WORDS`), less after a tree cut, until the next turn. typo ctl's `read` cuts an entry larger than one answer holds
  (`cut`). The box's history holds the newest messages that fit `HISTORY_BYTES` (64 KB),
  as it goes into every tree. A replayed conversation goes
  before messages typed while it loads, never merged into them. Modes and models
  show once the agent takes them. Without a project it doesn't start (sessions need
  a folder). `plan_update` and `plan_removed` aren't taken: typo doesn't ask for
  them (`clientCapabilities.plan`). File reads and writes go through
  `typo.files`; terminal requests are refused. A command's line opens to its output's
  last `TERMINAL_LINES` lines as they stream (the end kept, `TERMINAL_KEEP`), the
  result replacing them, and a failed exit code. The agent is started with
  `control`, so it and its commands use `typo ctl` as the pane. Its control commands
  (`send`, `ask`, `read`, `status`, `wait`, `cancel`, `queue`, `new`) don't answer
  prompts: the prompt's buttons and the mode select are decisions, so the agent
  can't approve its own requests or switch to a mode that skips them through the
  pane; `wait` answers once a prompt waits for the user. That is all a prompt
  holds: an agent the user lets run `typo ctl` (or Bash) without asking runs any
  program, through a terminal (`typo ctl terminal -- <command>`, or `keys` and
  `type` into one) or a restart. Settings: `command`, `model`, `mode`,
  `history_count`, `history_days`.
  Commands: Agent: Open pane, Agent: New session, Agent: Recent chats, Agent: Ask about
  the selection (which waits for the pane to know its project and the session to be
  ready).
- **Tests**: `src/plugins/plugins_test.odin` (calls and where they can yield, the
  sandbox, `typo.files`' C functions out of reach, `os.date`, `load`'s reader under
  the limits, JSON limits, numbers and arrays, the memory cap, trees and their
  limits, the problems kept per view, the outbox, errors, a failed entry running
  nothing more, the log, runaway callbacks, processes and their lines' bound, the
  manifest); `nodes_test.odin` (code, Markdown, diffs and selects, their limits, ids
  kept short, a pane waiting for its kind, decision buttons and selects, questions
  shown whole or held); `agent_rules_test.odin` (what must hold in the Agent pane:
  prompts whole, a message sent once or held in sight, nothing an agent sends stopping
  the pane); `agent_exact_test.odin` (a prompt has all of its call as sent, whatever
  its shape and size, or can't be allowed; messages that may have been sent);
  `settings_test.odin` (settings merged with problems, bad `[[settings]]`, writing
  an open file); `agent_test.odin` (the
  Agent pane against a fake ACP agent: a turn with streaming, thought, tool call,
  permission and diff, usage and title; queue, Stop (tool calls cancelled), New and
  the agent ending; the install card; restoring with Continue conversation and
  `session/load`; file requests; Ask about the selection and paths outside the
  project; a replaced agent's answers, a left session's requests, ending mid-turn,
  typing while loading, every request answered (a cut one by its first key), a
  refused mode, a null result, no project; start failures, a write refused, updates
  that aren't what they should be, a large entry read, the history's bound; display
  terminals, the system prompt and `control`; spawn's `control` refused without the
  capability; permission prompts and the mode as decisions, answered by the user's
  press only, not by any control command); `agent_chat_test.odin` (subagents, their
  bounds and wrong updates, the queue held, restored and steered, recent chats, the
  limits, forms, runs and notices); `src/plugin_test.odin` (the API's
  capability gates, where `panes.open` reaches, trees reaching only their own views,
  the frame's budget, a select's long menu); `src/plugin_control_test.odin` (control
  round trips, failures, a plugin's reply never acting as a restart);
  `src/plugin_restore_test.odin` (panes restored with their plugin present, failed,
  turned off and removed; plugins found between runs and an invalid manifest; the
  settings round trip with an unknown plugin's table; palette recents; files, their
  refusals, an editor reached through a junction, limits and tokens; `terminal.run`
  and `panes.open` at a column); `src/toml/json_test.odin`; perf phases `a plugin's
  pane rendering every frame, another stuck` (perf_plugins.odin, `plugin_limit`; it
  also scrolls the pane's `follow` scroll with the wheel and its scroll bar), `a
  plugin's pane with big diffs` (more than Clay's default elements and words, a button
  under them, a select longer than the window), `selecting and copying a plugin
  pane's code` (a drag, a double press and a drag by words, Copy, the Copy button),
  `selecting across a plugin pane's texts` and `a selection over a plugin pane's long
  conversation` (perf_plugin_select.odin; `src/plugin_select_test.odin` and
  `src/plugins/select_test.odin` have what needs no window)
  `a question seen whole before it is allowed` (perf_question.odin: in a wide, a
  narrow and a too narrow pane, what allows it is off until its end was in view;
  Page Down, Page Up and End scroll it)
  and `decisions only the user makes` (perf_decisions.odin: typo ctl's clicks,
  keys and pointer pressing or highlighting no decision, its requests that move
  input, the focus or the layout turned away while one is shown).

Not built yet: everything else below (documents, keys, decorations, providers,
sidebar panels, http, secrets, activation, hot reload, the install prompt). Manifest
`key`s aren't bound. Plugin settings are edited in settings.toml only. There is no
per-plugin UI-thread share or "slow plugin" notice (`plugins.ui_share` is all
plugins'), and a plugin isn't disabled after repeated errors. A plugin's log isn't
shown in typo yet (`log_lines` is there for it).

## Decisions

- **Lua, one state and one thread per plugin.** A plugin never runs on the UI thread.
  A slow, looping or crashing plugin can't stall a frame; a good one has the whole
  thread to itself.
- **LuaJIT as an interpreter, without `ffi` or `jit`.** Neither library is opened, so
  a plugin reaches nothing typo doesn't hand it, and no trace is compiled: compiled
  code doesn't run the instruction hook, which the time limit and stopping a plugin
  rely on. LuaJIT's interpreter is still a few times faster than PUC Lua (an
  800-node tree rebuilt 70 times a second in the perf phase). A trusted plugin could
  ask for the JIT later. Luau stays the fallback if a stronger sandbox or types are
  wanted.
- **One API.** The calls a plugin makes are the calls `typo ctl` makes (agent
  control, docs/agent_control.md), defined once in a table; Lua bindings, the IPC
  surface, the docs and the LuaLS type stubs come from it.
- **typo's vocabulary, not Clay's.** Plugins describe UI with typo's widgets and a
  few layout primitives. Clay stays an implementation detail: its limits (clip
  containers, string lifetimes, element ids, layers) are the host's to handle.
- **Trusted, with declared capabilities enforced at the API.** See Trust.
- **Providers, not overrides.** A plugin adds to what the host draws and decides
  (inlay hints, code lenses, diagnostics, finder items, status items); it doesn't
  replace host code.
- **Vim mode is built in** in the long run. A Vim plugin is still the best stress test
  of the key path, and its tests compare against a headless Neovim (as Zed's vim
  tests do), so nobody needs to know Vim to check it.

## Shape

```
  plugin thread (one per plugin)                UI thread
  ------------------------------                ---------
  Lua state                                     plugins_frame (plugins_ui share)
   callbacks, coroutines                         takes outboxes:
   render(state) -> Ui_Tree (arena)    ---->       calls  -> the API table -> app procs
   calls (panes.open, docs.edit, ...)  ---->       trees  -> swapped in, drawn each frame
                                                 posts to inboxes:
  inbox <---- events, call results,    <----       events (open, save, edit, focus, ...)
              timers, IO completions               UI events (click, submit, range)
```

- `src/plugins/` (package `plugins`, no UI, like `langs`): manifests, the Lua states
  and their threads, the inbox and outbox, capability checks, the instruction and
  memory limits, the IO workers (processes, HTTP, files). It reaches the app only
  through `plugins.env`. Imports `process`, `toml`, `uitime` and vendor/luajit
  (`buffer` and `savefile` once documents and files are in).
- `src/plugin*.odin` (package `editor`): the API table's app side, plugin panes and
  panels (`Plugin_View`, a `Pane_Content` variant), drawing UI trees, routing UI and
  key events.
- `vendor/luajit`: built by build.py as a static library with the others (its
  `msvcbuild.bat static` on Windows), bindings in `vendor/luajit/luajit.odin`.

typo stays one executable: LuaJIT links in statically (no lua51.dll), typo's own Lua
(the `ui` helpers, a `utf8` module, plugins shipped with typo) is embedded as the
fonts are, `typo plugin stubs` prints the type stubs instead of shipping them, and
HTTP, TLS and secrets use what Windows has (WinHTTP, Schannel, the Credential
Manager). Plugins are the user's files, beside settings.toml, not typo's.

### A plugin's thread

Waits on its inbox; for each message runs the Lua it's for (a callback, or resumes the
coroutine waiting on that result) inside `pcall`; then hands what it produced to the
UI thread and wakes the loop (`wake_main_loop`). Blocking work never happens on it
either: processes, HTTP and files are done by the IO workers, and their results come
back as inbox messages.

Calls that wait for an answer are coroutines, so plugin code reads straight:

```lua
local res = typo.http.post(url, { body = body })        -- yields until it lands
local doc = typo.docs.current()
doc:edit({ { range = doc:selection(), text = res.text } })
```

### The UI thread's part

`plugins_frame` (with the other `*_frame` procs, step 1 of a frame) takes each
plugin's outbox within its `uitime.Share` (`plugins.ui_share`, read by perf.odin as
`plugin_limit`): calls go through the API table and their results are posted back;
a new UI tree replaces the old one, last drawn the frame before, which goes back to
the plugin's thread to be freed. The UI thread runs no Lua and builds no trees: they
arrive as flat node arrays in an arena, built on the plugin's thread. It does decode
a call's JSON arguments, which are small; anything that needs the disk is checked on
the plugin's thread before the call is handed over (`prepare`), once the capability
it needs is known to be granted.

## The API

One table (`API`, src/plugin_api.odin), an entry per call. As built, an entry is a
name, a line of docs, the capability it needs, a proc taking the arguments as JSON
(each decodes them into its own struct) and, for checks that need the disk, a
`prepare` proc run on the plugin's thread; the plan is to grow it to:

```odin
Api_Call :: struct {
	name:  string,            // "panes.open"
	args:  typeid,            // a struct; decoded from Lua tables and from JSON
	cap:   Capability,        // what the manifest must grant (.None for most)
	run:   proc(ctx: ^Api_Context, args: rawptr) -> Api_Result,
	doc:   string,            // one line, for docs and stubs
}
```

- `typo ctl <command>` decodes into the same args structs and calls the same `run`;
  `control_panes.odin` becomes a list of API entries. `Api_Context` says who calls
  (an agent's terminal, a plugin) and what it may do.
- Lua bindings are one generic C function dispatching on the entry, decoding the Lua
  table by the args struct's type info: no binding is written by hand.
- `typo plugin stubs` prints LuaLS annotations from the table; `typo ctl --skill` and
  this file's reference list come from it too.

Namespaces (calls that need a capability marked with it):

| Namespace | What |
|---|---|
| `commands` | register (name, key, palette entry, `when`), run any `Command` |
| `keys` | bind chords to commands; modes (a keymap layered over the defaults); the key hook (Keys below) |
| `events` | file opened, saved, closed; edits; focus; project opened; settings changed; Git status |
| `docs` | the open documents: read through snapshots, edit (one undo step), selections, language, path |
| `panes` | what `typo ctl` does: open, terminal, move, focus, maximize, close, diff, ls |
| `ui` | plugin panes, sidebar panels, status items, notices, dialogs, context menu items |
| `finder` | a finder source: items the host filters and ranks |
| `decorations` | highlights, underlines, inline text (inlay hints), gutter marks, per view |
| `providers` | inlay hints, code lenses, diagnostics, hover text, completions, formatting |
| `lsp` | a request to a document's server, a server's notifications |
| `git` | status, stage, unstage; commit and push (`git_write`, the user confirms) |
| `terminal` | start one, send input, read its screen and scrollback |
| `process` | start a program with pipes (`process`) |
| `http` | requests, streamed responses (SSE), WebSockets (`network`, per host) |
| `fs` | read, write, list, watch (`fs`: the project, or any) |
| `secrets` | the plugin's own, in the Windows Credential Manager (`secrets`) |
| `clipboard` | read (`clipboard`); writing needs nothing |
| `storage`, `settings`, `timer`, `log` | the plugin's data folder, its `[plugins.<name>]` settings, timers, its log |

### Documents

The UI thread owns buffers; a plugin reads a snapshot (buffer/snapshot.odin), which
any thread may read while the UI thread edits. Events about a document carry one
(released when the callback returns, unless kept); `doc:snapshot()` asks for a fresh
one. Edits name the `buffer.version` they were made against: one made against older
text than the buffer's is refused and the plugin reads again, as language server
answers read against other text are dropped. Edits go through `textedit.apply_edits`
(one undo step) and reach language servers and the highlighter as typed ones do.

### Keys

Most plugins bind chords to commands, which the host runs as its own. A plugin that
needs every key in a view (Vim, other modal editing) registers a key hook for it:

1. The key goes to the plugin's inbox with the view's version and selections.
2. The UI thread waits up to `PLUGIN_KEY_WAIT` (1.5 ms) for the answer, as the
   highlighter waits up to 1 ms for tree-sitter.
3. The answer: not handled (the key goes on as usual), or handled with edits,
   selections, a mode name and a caret shape.
4. A late answer is applied when it lands; keys for that view queue behind it and are
   applied in order. Order is never lost; only the moment can move to a frame later.

A view's caret shape (bar, block, underline) and the status bar's mode label are host
features the hook sets.

### Plugin UI

Where it shows: a pane (`Plugin_View`: a header like any pane's, the body the tree),
a sidebar panel (a section under RECENT, collapsible), a status bar item, a dialog
(`dialog_show`'s buttons, the answer an event), a notice, context menu items.

A tree is built by `render(state)` on the plugin's thread, run again when the plugin
calls `ui.update()`:

```lua
function render(s)
  return ui.column({ gap = 8, padding = 12 }, {
    ui.text(s.title, { style = "heading" }),
    ui.list({ id = "messages", count = #s.messages, row = message_row }),
    ui.textarea({ id = "prompt", placeholder = "Ask…", on_submit = send }),
    ui.row({ gap = 4 }, {
      ui.button({ id = "send", label = "Send", primary = true, on_click = send }),
      ui.button({ id = "stop", label = "Stop", disabled = not s.busy }),
    }),
  })
end
```

- **Nodes.** Layout: `row`, `column`, `box` (padding, gap, alignment, grow or fixed
  size, a theme color by name), `spacer`, `scroll`. Content: `text` (styles, not
  sizes and colors), `icon` (typo's Lucide set), `markdown` (rendered by mdview,
  read-only), `code` (highlighted, read-only), `divider`. Widgets: `button`,
  `toggle`, `field` (a `Line_Edit`), `textarea` (a `Text_Area`), `select`, `list`,
  `tree`, `progress`, `tooltip`. Embeds: a document's text view or diff, a terminal.
  `canvas` (rects, lines, text, gfx primitives) is the escape hatch.
- **Colors are theme names** (`text`, `text_dim`, `accent`, `panel`, ...), so themes
  apply to plugins.
- **Ids** are the plugin's, scoped by the host to the view (element ids are
  `Plugin<view>:<id>`); transitions and hit tests use them. A node without one gets
  its place (`"1.2.3"`), so inserting a sibling renumbers those after it (widgets
  keeping state go by their order among their kind, `"textarea:1"`); an id used
  twice in a tree is renamed (`id#2`) and logged.
- **Widget state stays in the host.** A field's text and caret, a list's scroll, a
  tree's open rows live on the UI thread, keyed by id, so typing and scrolling never
  wait for the plugin. The plugin hears `change`, `submit`, `click`, `toggle`,
  `select`; it sets a field with `value` (taken when it differs from what it last set).
- **Lists are windowed.** `list` declares the row count; the host lays out only the
  rows in view (its clip budget), tells the plugin the range in view, and the plugin
  renders those rows (plus a margin). A list of a million rows costs what fits on
  screen.
- **Limits.** A tree has at most `TREE_MAX_NODES` (2 000) nodes, `TREE_MAX_DEPTH`
  (64) levels and `TREE_MAX_TEXT` (1 MB) of text; over that the tree is cut, logged,
  and the plugin gets `tree_cut`. A plugin's clipping elements count against
  `ROW_CLIP_BUDGET` like everyone's: past it a `scroll` doesn't clip.

### Finder, decorations, providers

These follow what the host already does for language servers: a finder source is a
`Finder_Source` whose items arrive from the plugin and are filtered by `Search`; a
decoration set is ranges per document, shifted through edits as diagnostics are
(`View.marks`, `View.problems`); a provider answers requests with the document
version they are about, and late or stale answers are dropped. Inlay hints, code
lenses and semantic highlights are host features first (they are LSP gaps too), so
plugins and servers feed the same drawing.

## Manifest

`plugin.toml` in the plugin's folder:

```toml
name = "agent-panel"
version = "0.3.0"
api = 1                       # the API version it was written for
entry = "init.lua"
description = "Chat with an agent; it edits through typo"

[capabilities]
process = true                # MCP servers over stdio
network = ["api.anthropic.com"]
fs = "project"
secrets = true

[activation]                  # when it loads; nothing listed loads it at startup
commands = ["agent-panel.open"]
panes = ["agent-panel"]       # a restored session's pane of this kind

[[commands]]                  # in the palette and settings before it loads
id = "agent-panel.open"
name = "Open agent panel"
key = "ctrl+alt+a"

[settings]                    # [plugins.agent-panel] in settings.toml, shown in the window
model = { type = "string", default = "claude-opus-5-5" }
```

- User plugins live in `%APPDATA%\typo\plugins\<name>\` (beside settings.toml, as
  `TYPO_SETTINGS` moves it). A project's in `.typo/plugins/` only with workspace trust.
- `[plugins] disabled = [...]` and each plugin's `[plugins.<name>]` table will be in
  settings.toml (neither is read yet). Enabling, disabling and a plugin's settings
  are user only.
- Loading is lazy (`activation`): startup reads manifests only (on the config thread),
  so plugins cost startup nothing until used.

## Trust

Plugins are code the user chose to run, as in VS Code and Neovim. An in-process Lua
sandbox isn't a security boundary the way a separate process or WASM is, and the
plugins that matter most (an agent panel starting MCP servers) need to start programs,
which is full access. So the point of capabilities is honesty and catching the common
attack, a plugin that turns bad in an update, not containing a determined one.

- **Declared.** `process`, `network` (hosts, or `true` for any), `fs` (`"project"` or
  `"any"`), `secrets`, `clipboard`, `git_write`, `control` (its processes drive the
  window through `typo ctl`; only with `process`). Most plugins need none. They don't
  imply each other (`process` is full access in practice, but grants no `fs`).
- **Enforced at the API.** `typo.process` isn't in the Lua state of a plugin without
  `process`. Every other call is checked by `api_prepare` and `api_run` against the
  capability its entry names; `fs = "project"` checks paths against the project, where they really
  lead; `network` will check hosts. Lua's own `io`, `os.execute`, `os.remove`,
  `package.loadlib`, `debug`, `string.dump` and `newproxy` are removed, `load` takes
  text only (bytecode can break out of the VM), and `require` loads only from the
  plugin's folder.
- **Shown.** Installing lists what a plugin may do, `process` and `fs = "any"` worded as
  full access to the computer. An update that adds capabilities waits for the user's
  approval; one that doesn't installs quietly.
- **Workspace trust.** `.typo/plugins` never runs on its own: a cloned repository
  shouldn't run code. The project's settings can't enable a plugin (user only).
- **The user decides**, as with agents: committing and pushing through the API, and
  closing what has unsaved changes, go through the user's own confirmation. A
  plugin's own prompts for the user are `decision` nodes, pressed by the user only
  (Built, Plugin panes).
- **No native plugins.** DLLs would sidestep all of the above; Lua and out-of-process
  plugins over IPC cover the ceiling.
- **Resources, for every plugin** (the "no stutters" part, whatever its intent): a
  memory cap per state (its allocator, `lua_setallocf`), an instruction-count hook
  that ends a callback past its time (`lua_sethook`), bounded queues both ways and a
  budget for the UI thread's part (Built, Limits). Planned: a UI-thread share per
  plugin with a "plugin X is slow" notice, and a plugin disabled after repeated
  errors.

## Out of process

The API over `typo-ipc/2` (the agent control endpoint), with a long-lived connection
for events: plugins in any language, run as a child of typo, as Neovim's remote
plugins are. Same table, same capabilities (the manifest names the program to run,
which is `process` by nature). This is also how agents get the full API, and typo
could offer it as an MCP server for agents that speak MCP.

## Phases

0. **Without Lua.** Things worth doing anyway, that the rest stands on:
   - The API table, and `typo ctl`'s pane commands moved onto it.
   - A `Plugin_View` pane variant behind an interface, so pane code stops switching on
     every kind (`pane_title`, `pane_min_width`, session, `ls`).
   - Status bar items, decorations and finder sources as registrations, the built-in
     ones registered like any other.
   - Caret shapes and a mode label (needed by the key hook, useful to Vim later).
1. **Lua.** LuaJIT in build.py, `src/plugins/` with threads, inboxes, manifests,
   activation, limits; commands, keys (chords), events, documents, finder sources,
   status items, notices, timers, log, storage, settings. A sample plugin or two
   (a TODO finder, word count in the status bar). Hot reload.
2. **UI trees.** Plugin panes and sidebar panels, the widgets, windowed lists,
   embeds, dialogs. Perf phases: a 10 000-row plugin list, a plugin that loops forever
   while the frame time stays put.
3. **IO.** Processes, HTTP with streaming, files, secrets, the capability checks and
   install prompt. The agent panel as the test of it all (MCP client; possibly the
   Agent Client Protocol for hosting existing agents).
4. **Keys.** The key hook, caret shapes and modes through it; a Vim plugin as the
   stress test, with Neovim-compared tests.
5. **Distribution.** Installing from a git URL (pinned commit and hash), updates with
   the capability diff, `typo plugin` commands, docs and stubs; a registry later.

## Open questions

- LuaJIT builds with MSVC: build.py finds `vcvars64.bat` through vswhere and runs
  `msvcbuild.bat static` from a batch file (`build_luajit`).
- Lua 5.1 has no `utf8` library: ship a small one (or the host's text calls cover it).
- Several windows (Planned directions): plugin UI state is per window, plugin threads
  per process.
- Whether `render` diffs trees (sending only what changed) is worth it; a full tree
  of a few thousand nodes is cheap to build and to hand over.
