# The window

How it works in detail: panes, the frame, the sidebar, dialogs, menus, the finder. CLAUDE.md has the summary.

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
