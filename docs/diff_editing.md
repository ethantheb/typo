# Editable diffs and inline diffs

## One document, several views

A file open in an editor pane and on a diff's right side is one `Document`
(document.odin): its text (`buffer.Buffer`), highlighter, Markdown parse,
language server document, word index, change marks, disk state, load and save.
Each `Editor` is a view of it: selections, scroll, kind, zoom, its rendered
Markdown view, its gaps. `Editor` has `using doc: ^Document`, so `e.hl`,
`e.status`, `e.changes` read through to the document, and `textedit.View.buf`
points at the document's text.

An edit through any view goes to the document at once: `textedit.apply`,
`apply_edits`, undo and redo (and mdview's own edits) drain the buffer's
changes as they make them (`take_changes`), and `document_edited` updates the
document once, then every view: the widest line, the gaps, the rendered
Markdown, and the other views' selections (`textedit.follow_changes`). Undo is
the document's (one history, as in VS Code and Zed).

The open documents are those the panes' views show (`all_documents`,
`document_with_path`, through `pane_editor`); a document is freed with its last
view. Closing a pane asks about unsaved changes only if it is the document's
last view (`pane_loses_changes`), and the unsaved-changes flow asks once per
document.

Rejected:

- A diff side with its own copy of the text, kept in step with an editor's by
  hand: two buffers, two undo histories, and every edit path has to remember.
- The diff borrowing the editor pane's `Editor`: an `Editor` is one scroll,
  one set of selections and one kind, so the two panes couldn't differ.
- A hidden editor pane behind every diff: two kinds of views, one of them a
  pane nobody sees, and its frame, focus and session to special-case.

## The diff's right side

For every diff but a commit's, once it has loaded and the file is there, the
right side is an `Editor` of the file
(`Diff_View.editor`, `plain`: always the text view, `diff_side`: the diff it
belongs to), drawn and framed by the diff pane. It gets the keys when the diff
pane is focused (`focused_editor` is `pane_editor`), so typing, selections,
undo, the clipboard, multi-cursor, Save and the commands an editor has work
there. The diff loads again from its text once edits rest
(`DIFF_EDIT_DELAY`). The editor scrolls both sides (`editor_side_frame`); the
left side, the hunk buttons and the hunk marks follow its scroll. A hunk's
revert edits the document (one undo step) and, when nothing else shows it and
it had nothing unsaved, saves it exactly as it is (no trimming, no final line
break added; the overwrite question passes that on), as the file is what was
reverted.

The diff follows its file: a rename moves its path (a folder's too,
`diff_views_moved`), deleting the file closes it. Every place that worked on
the work tree file takes the diff's own editor first (`work_tree_editor`), and
a hunk action the diff doesn't offer (no revert for a file the index doesn't
have) does nothing. A diff with unsaved edits only it shows is never closed
unasked: dropped onto from the tree or the shelf, the file's edits stay in an
editor pane of the file taken from the shelf (`keep_edits`). A file over the
`ask_above_mb` setting isn't opened for a diff (which would ask): the diff stays
read-only until an editor pane has the file open. `typo ctl ls` says whether a
diff has unsaved edits, and Go to line, Find, the text's right-click menu,
hover and completion work in the diff's editor as in an editor pane (answers
are matched to the view that asked, `request_of`).

A commit's stays as drawn: neither side is a file to edit.

### Staged changes

A staged diff has HEAD's version beside the file, not beside the staged text, so
it can be edited like the others (the index isn't something to type in). The
file may differ from what is staged, so each hunk carries what of it is staged
(below): − takes that out of the index, + stages the rest, both writing the
staged text's bytes the hunk covers (`Change.base_lo`, `base_hi`), which neither
side shows. A hunk with nothing staged, such as what is typed there, is shaded
faintly and left out of the header's counts, as the commit won't have it. A
partly staged hunk shows the file's lines; the diff of changes shows what is
left to stage of it.

Without the file (deleted or renamed since, or its deletion staged) the right
side is the staged text, drawn (`staged_beside_file`). A rename or deletion in
typo closes the diff's editor (`staged_diffs_let_go`), unsaved edits going on in
an editor of the file.

## What of a change is staged

Marks, inline diffs and staged diffs compare the file with HEAD and say what is
staged, so staging doesn't take a change out of view. A change isn't looked for
in a diff of HEAD and the file, whose lines may be paired otherwise than the
other two diffs': `diff.compose` puts the diffs HEAD to index and index to file
together, hunks that touch in the index's lines being one. So each change has
its lines in all three texts, and what made it (`Change_Parts`): staged,
unstaged or both. Lines at its ends that HEAD and the file share (staged, then
put back) aren't shown, unless the change is only those: it stays marked, as the
staged version would be committed.

Reverting a change goes to the staged version, never past it: putting HEAD's
lines back while the index keeps the staged ones would commit what the file no
longer has. A change staged whole is unstaged first.

Filler rows (where the left side has more lines) are gaps in the editor (see
below), set from the diff's rows at once, so each line is level with its row.

## Gaps

A text view can show rows between its lines that aren't text (text_gaps.odin):
a change's removed lines (inline diffs) and a diff side's filler. A gap is
above a line, some rows tall (a fraction while it eases), kept sorted with
running sums, so a line's top (`text_line_top`) and the line at a height
(`text_line_at`) are binary searches: a frame costs what is in view. Every
place TEXT_KIND turned a line into a height or back goes through them, so
hit testing, carets, selections (split at a gap), find's marks, problems,
change marks and line numbers keep to the lines. A gap holds to the start of
its line through edits (an anchor text inserted there pushes along), so a line
joined to the one above takes its gap there and undo brings both back.

Gaps open and close easing (the scroll's ease); one above the view's top moves
the scroll with it, so the text in view stays still, and the caret, whose
place in the text doesn't change, isn't animated by it.

Like Zed's diff hunks (blocks), the removed lines are no part of the buffer:
carets, selections, Up and Down and copying pass them by.

## Inline diffs

Each text view keeps which changes it shows expanded (`Inline_Diff`: anchors
at their starts, or all), matched against the change marks whenever new ones
land. Marks are matched only when they are of the text as it is
(`marks_current`): ones the loader made while the text changed are of other
lines, so the gaps follow the edits meanwhile and a toggle waits
(`toggle_at`). Lines removed after the last line are anchored past the text's
end. An expanded change shows HEAD's lines above it, tinted as the diff
view tints removed lines, their changed words too (the marks' loader copies
them with where each line starts, `Removed_Lines`, which a gap holds a
reference to), only the rows in view drawn, and tints its lines. A press on its mark
expands or collapses it. Its buttons (open diff, stage, unstage, revert, collapse) show at its right while the pointer or the caret is on it. Commands:
Show or hide change (Ctrl+') and Show or hide all changes (Ctrl+Shift+').
