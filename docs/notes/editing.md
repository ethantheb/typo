# Editing

How it works in detail: views, documents, edits, scrolling, find, text fields, carets. CLAUDE.md has the summary.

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
