# Markdown

The parser and the rendered view.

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
