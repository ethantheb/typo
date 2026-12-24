# Projects and settings

How it works in detail: .typo, sessions, settings files and window, the config thread. CLAUDE.md has the summary.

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
