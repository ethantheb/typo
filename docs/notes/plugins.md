# Plugins

How it works in detail: the host and plugin panes, as built (docs/plugins.md has the design). CLAUDE.md has the summary.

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
