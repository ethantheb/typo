# Git

How it works in detail: the repository, the Git pane, diffs, change marks. CLAUDE.md has the summary.

- **Git** (git/, git_state.odin): libgit2 does reads and the index in-process
  (git/repo.odin: status by `git.Area`, branch, upstream and ahead/behind, file versions
  as checked out, staging, unstaging, discarding, untracked files to the trash,
  `splice_index` for a hunk, its entry without stat as git apply --cached leaves it;
  git/history.odin: the log, a commit's files and a file's
  versions in a commit and its parent, read as `Read_Log`/`Read_Commit` requests that
  change nothing; the log marks the commits the upstream doesn't have, from a revwalk
  with the upstream hidden, `Commit_Info.unpushed`, and where the upstream's commit is,
  `Log.upstream_at`; commits of the same second are put children first,
  `order_ties`); the git command line commits (`--file=-`, so hooks and
  signing work), pushes, pulls and fetches (git/cli.odin: no console window,
  `GIT_TERMINAL_PROMPT=0`). `git.Worker` owns the repository for writes on its thread,
  takes requests in order, follows each change with a fresh status and hands events
  over (`worker_take`); commands run one at a time on a thread of their own. Events
  from before a folder change are dropped (they carry the folder generation), but how a
  command ended (`Remote_Done.left`: only a failure shows). Quitting would end a running
  one, hooks included, so the unsaved-changes flow waits for it last (`Waiting_For_Git`,
  `git_command_running`; quitting, restarting, opening another folder), its dialog
  offering to go on without; one that fails stops the flow. One of the repository left
  holds up the new one's commands: the pane names it, with Cancel (`git_left_running`,
  `git_left_cancel`). The
  status follows the watcher's bursts (`git_workspace_changed`) and the worker's poll of
  the repository's files (`git.POLL`), so a commit in a terminal shows up; refreshes
  are never closer together than the last one took. A status is about one commit: it
  is read again if HEAD moved meanwhile (`STATUS_READS`), and what the poll compares
  with is noted before it is read, so a change made during it is seen by the next
  poll. A status that fails (a file
  rewritten or held open while it was hashed) is tried again until one succeeds
  (`STATUS_RETRY`, the wait doubling up to `STATUS_RETRY_MAX`) and handed over
  (`Status_Failed`) once `STATUS_TRIES` failed in a row, again only for another reason
  (a refresh asked for or polled after that starts the tries over). The Git pane
  shows it on a line of its own until a status is read (`Git_State.status_problem`;
  before the first, in place of "Reading the repository…"), apart from the note of
  how a command went (`worker_fail_statuses` forces failures for tests). A failed
  push, pull or fetch shows git's words in a dialog that can rerun it in a terminal.
  `git_ui` is the UI thread's share (`git_limit`). Every change of the index (stage,
  unstage, a hunk's splice, discard) goes through `git.change_index`: libgit2 writes
  the whole index it has in memory, as old as the last status, so it is read first
  when its file changed (a git add or commit in a terminal is kept), and a write
  another program made after that read is refused under the lock (the libgit2 patch)
  and the change made again on it (`INDEX_TRIES`). Discard checks out from that index
  (`CHECKOUT_DONT_WRITE_INDEX`, change_index writes it), and only files still as the
  dialog asked about them (`Entry.seen`: the staged blob, and the work tree file's
  size and time, compared at the coarser resolution; carried by `Git_Discarding` and
  `git.Discard`). A forced checkout deletes a file gone from the index (git rm
  --cached in a terminal meanwhile), a folder's files where a tracked file was, or a
  file where its folder was, and writes through a link (`is_link`: a junction too)
  on the way, so those, files staged or written again meanwhile, and submodules are
  kept, each reason a line naming its first file ("Some changes were kept" when
  others were discarded). A file added with git add -N goes to the trash before its
  empty staged version is checked out; nothing is checked out while index.lock is
  there. Deleting untracked files keeps one staged meanwhile. Staging or unstaging
  stages what it can and names the rest; a change of the index that fails reads the
  index again, so the status never shows what isn't on disk. The sidebar's
  right-click menus have Git items for what the status lists (git_menu.odin, `git_menu_items`,
  `Git_Menu_Place`): a file's Open changes (its diff: a conflict, else changes, an
  untracked file, else staged), Mark resolved, Stage, Unstage and Discard changes (an
  untracked file in the tree has Delete instead, one under RECENT Discard changes); a
  folder's, and the project's under the files, Stage all, Unstage all and Discard all
  changes, on the files under it (a rename where it came from too). A repository
  inside the work tree (libgit2 lists it as its folder with a '/') is left out, and
  discarding leaves it as git clean does. Only items that apply show; they post what
  the Git pane's buttons post with `notice`, so a failure shows in a dialog
  (`Op_Failed.title`), discarding asking first.

- **Git pane** (git_pane.odin, `Git_View`, one at most): the upstream and an operation
  under way beside its title (`git_title_note`); a commit message box (Ctrl+Enter
  commits), Commit (its key in the tooltip) and push, pull and fetch; the files in
  collapsible sections with stage/unstage/discard buttons on hover (discard asks
  first), a spinner in their place while one is under way, until the status that
  shows it (`Git_State.changing`, `git.worker_settled`); then HISTORY (collapsed when the pane opens): the branch's commits
  (`g.git.log`, read again whenever HEAD or the upstream moves, `git_history_follow`
  keyed on `Status.head` and `upstream_head`), summaries cut with "…" (`fitted_text`),
  an accent arrow on commits not pushed and the upstream's name in a tag on its
  commit's row (none without an upstream; a diverged upstream isn't in the list), the
  full message in the tooltip; a click opens one to its files (`git_commit_toggle`,
  `g.git.detail`, applied next frame: the open commit's rows use its strings), a
  file's click opens its commit diff (a rename against where it was). Rows aren't
  stored: `row_at` finds one (a `Git_Row_Kind`) from the sections' sizes and the open
  commit's place in the log (`detail_at`). Keys: Up/Down, Enter (diff,
  collapse or open), Space (stage or unstage), Delete (discard), Tab/Esc into and out
  of the box; a header the mouse pressed isn't highlighted, and the first of them to act
  on it only highlights it (`Git_View.unmarked`). Ctrl+Shift+G or the status bar's
  branch item (which closes it while it is in view) opens it as a column
  as tall as the work area on the sidebar's side, `GIT_WIDTH` wide (`place_for_git`).
  A diff opens beside it, as wide as it can (`place_for_diff`): in place of the editor
  in use if that is wide enough (`DIFF_ROOM`), else over the rest, or a column where
  both have room. A note that a command went through goes after `GIT_NOTE_SHOW`.

- **Diff view** (diff_view.odin, diff_load.odin, diff/rows.odin): a file's versions side
  by side: changes (index | work tree), staged (HEAD | work tree), untracked, conflict
  (HEAD | work tree), or a commit's (its parent | it; `Diff_View.commit`, nothing to stage or
  revert); the work tree side is the open editor's text when open. For all but
  a commit's the right side is an editor of the file once loaded
  (`Diff_View.editor`: a view of its document, `plain`, `diff_side`; `diff_editing`),
  framed and drawn by the diff pane: it takes the keys (`focused_editor` is
  `pane_editor`), scrolls both sides (`editor_side_frame`, `diff_view_scroll_to`),
  and its filler rows are gaps set from the rows (`editor_fillers`), so each line is
  level with its row. A staged diff's file may differ from what is staged: each hunk
  has its parts (`Diff_View.changes`, change_parts.odin), − unstages what is staged
  of it, + stages the rest, and one with nothing staged is shaded faintly and not
  counted (`hunk_not_staged`). Without the file (deleted, renamed:
  `staged_diffs_let_go`; its deletion staged) its right side is the staged text,
  drawn, as a commit diff's sides are. The strip between
  the sides drags the divider (`Diff_View.split`; a double press puts it back), and
  the vertical scroll bar's track marks each hunk where the thumb is when it's in
  view (`draw_hunk_marks`, `track_place`). The loader
  threads (diff_loader.odin: one for diffs, one for change marks, one for large files'
  marks, so a slow job holds up only its kind) read both, diff by lines (line endings
  don't count), find changed words and build each side's buffer and highlighter; a job
  that would change nothing (`Diff_Signature`) costs nothing. One with a version over
  `DIFF_LARGE_BYTES` (known from `git.blob_size` and the file's stamp, unread) says so
  (or that it is binary, by its start: `git.blob_start`), with Compare anyway
  (`Diff_View.load_large`). A view closed cancels its job, and quitting waits `LOADER_STOP_WAIT` at most, leaving a thread stuck in a step. Rows
  aren't stored (`diff.row_at`). Each hunk's
  buttons between the sides revert it (in the file's document, one undo step, saved
  when only the diff shows it and nothing was unsaved; else a `Patch_Job`), stage it (`git_splice_index`) or, staged, unstage it. A hunk's bytes
  come from `hunk_bytes` only (change marks too): lines reaching a text's end take the
  line break before them, "\r\n" whole. As the diff doesn't count line endings, lines
  carried to a side take its line ending when it has one kind (`diff.endings`, found
  by the loader, `Diff_Side.endings`; `diff.with_endings`) and go as they are into a
  text with both: a revert in the work tree's, staging and unstaging in the staged
  text's (`splice_index`). A view reloads on
  every new status and once an open editor's edits rest `DIFF_EDIT_DELAY`; one opened
  at a line (`Diff_View.reveal`) scrolls there once loaded. Git and diff panes close
  when they leave the layout (no shelf); the session keeps both. An unfinished
  commit message stays when the Git pane closes (`Git_State.draft`) and in the
  session, for the next one opened.

- **Change marks** (git_marks.odin, `Editor.changes`): beside a text view's line
  numbers, its lines against HEAD's version, as Zed compares, so staging a change
  doesn't take it out of view: a bar on lines added (`git_added`) or changed
  (`git_modified`), a triangle where lines were removed (`git_deleted`), hollow once
  all of it is staged, wider under the pointer. Each change (`Change`,
  change_parts.odin) is put together from the diffs HEAD to index and index to text
  (`diff.compose`), so it knows what of it is staged (`Change_Parts`) and which staged
  bytes it covers; a file HEAD doesn't have is compared with the index. A loader thread computes them (`load_marks`,
  `Marks_Job` from a buffer snapshot) when the editor opens, once edits rest
  `MARKS_EDIT_DELAY` and after every new status; a job whose blobs and buffer
  version are those shown (`Marks_Signature`) costs a lookup. Untracked files, files
  with a version over `LARGE_FILE_BYTES` and rendered Markdown have none; only marks in view are
  drawn. A press on a mark (`change_at`, from `text_press`) expands the change in
  place (`inline_toggle_mark`), as in Zed; a right-click opens the context menu's
  change items (`open_change_menu`): Open diff (the changes diff, or the staged one
  once all of it is staged, right of the editor, at the change), Stage or Unstage
  change (`git_splice_index`) and Revert change (to the staged version, so what is
  staged stays; one undo step, left unsaved, in the text's line endings, `Change_Marks.endings`); each checks the
  marks are still those it was opened on (`Change_Ref`) and, for staging and
  reverting, of the text as it is. The marks are the document's; the loader also
  copies HEAD's lines each change replaces with where each starts and their
  changed words (`Removed_Lines`, counting references, so an expanded change's gap
  keeps its lines when newer marks land).

- **Inline diffs** (git_inline.odin): a text view expands changes in place
  (`Inline_Diff`, per view: anchors at the changes' starts, past the text's end for
  lines removed after the last, or all; matched against the marks whenever new ones
  of the text as it is land, `marks_current`: a toggle meanwhile waits for them,
  `toggle_at`): HEAD's lines in a gap above the change, only its rows in view
  drawn,
  tinted with their changed words, its lines tinted, and buttons (open diff, stage, unstage,
  revert, collapse, `inline_buttons`) at its right while the pointer or the caret is on it.
  The removed lines aren't text, as in Zed: carets, selections and copying pass them
  by. A press on the change's mark, Show or hide change (Ctrl+') and Show or hide all changes (Ctrl+Shift+').
