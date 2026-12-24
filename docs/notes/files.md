# Files

How it works in detail: opening, saving, crash recovery, paths, the watcher, the tree's disk. CLAUDE.md has the summary.

- **Paths from content** (localpath/): a path a document or a plugin names (an
  image, an embed, a wikilink, a link, `files.open`, `panes.open`) goes through
  `localpath.resolve` before anything looks at it, against the document's folder or
  the project's. Only this computer's files, or those on the share the base is on:
  a network path to another share (`\\host\share`, `//host`, mixed, WebDAV's
  `@SSL`), a device path (`\\.\`, `\\?\`, `\??\`), a device's name (`NUL`,
  `com1.txt`), a drive-relative path (`C:x`) and characters no file name has are
  refused, as Windows sends the user's NTLM hash to any host a path names and the
  redirector can wait tens of seconds. A path from the root (`\x`) is on the base's
  drive or share. `resolve` reads the string only; then, before the file is read or
  looked at and off the UI thread, `localpath.links_stay_local` (links_windows.odin)
  walks the path's folders below what it has in common with the base: a symbolic
  link or junction (any name-surrogate reparse point) is opened itself
  (`FILE_FLAG_OPEN_REPARSE_POINT`), its target read (`FSCTL_GET_REPARSE_POINT`) and
  walked in turn, and one leading to another machine or a device, or that can't be
  read, refuses the path (a relative target that stays local is fine; other
  reparse points, such as cloud files, are files). Elsewhere it allows all.

- **Opening and saving** (file_io.odin, file_load.odin): nothing waits on the disk on
  the UI thread. `editor_open` leaves the editor `.Loading` and queues a `Load_Job` for
  `LOAD_THREADS` loader threads, which read (`read_file_shared`), check for binary,
  hash, and build the buffer and highlighter (`syntax.highlighter_open` runs on any
  thread). Only a path that isn't there (`file_stamp`'s `.Missing`: the file, or a
  folder on its way on a drive that is there, not found) opens as a new file; one the
  system won't describe (a network error, access denied, a drive not mounted) is
  `.Error`, so a save never writes over a file that was there. `file_load_frame` takes
  the results (tagged with `Load_State.id`; stale ones
  are freed) and `load_landed` wires them up, then applies the editor's `When_Ready`
  (a jump's target, a heading, the session's caret and scroll): whatever needs a
  file's text goes through `editor_when_ready`. A loading pane is drawn empty, then
  says "Loading…" after `EDITOR_SHOW_WAIT`; keys and commands wait (`status != .Text`),
  Close works. A file over the `ask_above_mb` setting asks first (`Opening_Large`;
  Cancel puts back the file it replaced, `Load_State.replaced`); files over
  `LARGE_FILE_BYTES` aren't sent to language servers. `editor_save` queues a snapshot
  as a `Write_Job` for one writer thread (writes land in order; with the
  `trim_trailing_whitespace` setting a `Trim_Job` first finds the spaces there, which
  `trim_landed` trims as an undo step, searching again if the text changed; deleting the
  file meanwhile writes it untrimmed first, `saves_write_trimming`), written by
  `savefile.save` (a unique temp file, flushed, put in place with ReplaceFileW or
  rename; symlinks followed, permissions and attributes kept, files with hard links
  written in place (without a temp file only in a folder that takes no new files), and
  so is an original still there that can't be replaced, held open by another program,
  denied or on a file system that can't replace
  (`Replace_Outcome.Held`), the temp file kept until the text is in place. ReplaceFileW
  moves the original to a backup name of save's own, deleted after, so a replace that
  fails half way is finished or the problem says where both texts are; a file of
  save's own another program holds then is deleted later (leftovers.odin: only names
  made in this run, tried by the watcher's thread and as typo quits). A save is
  written down before it makes anything (savefile/journal.odin: a record in `saves`
  beside settings.toml, gone once nothing of the save's own is left), and the next start
  ends what a crash left half way (`savefile.recover`, on a thread of its own, files on
  other computers last). It never writes over a file that is there, as nothing tells one
  the save cut short from one changed since: it finishes a replace that had moved the
  file aside, deletes what a save that had ended left (`-done` records), and else keeps
  every text and says where, at each start until the notice is answered
  (`Saves_Cut_Short`). Only files a record names are ever touched, and a newer
  typo's record is left for it. A new file
  never replaces one made meanwhile, an original that can't be looked at is left
  alone, and a read-only one says so), hashing what it wrote and telling
  the watcher (`watch_file_synced`, which skips save's temp files); `save_landed`
  marks that text saved (`buffer.end_save`: edits since keep it modified). The writer
  also patches a file no editor has open (`Patch_Job`, only if unchanged), deletes
  (`Delete_Job`: to the trash, or permanently once confirmed, `remove_tree`) and
  renames (`Rename_Job`, after the saves asked before it, with `savefile.move`, which
  never replaces what has the new name; open files keep their path until
  `rename_landed`, the writer having a save asked meanwhile follow the file,
  `write_to_new_name`, and until then neither name can be renamed again,
  `rename_in_the_way`, and both open the same document, `name_while_renaming`). Every
  file typo writes (settings, a server's edits) goes through `savefile.save`. The unsaved-changes flow
  waits for writes (`unsaved_frame`); `io_destroy` finishes queued writes. Without the
  threads (unit tests), or from a thread other than the one that started them (another
  test's), a job runs at once on the calling thread.

- **Unsaved text after a crash** (unsaved_copies.odin, unsaved_offer.odin, recovery/):
  a document with unsaved edits has a copy in %LOCALAPPDATA%\typo\unsaved (elsewhere
  the system's state folder; beside settings.toml when `TYPO_SETTINGS` names it, so
  tests never reach the user's: `copies_path`; plain text; `keep_unsaved`, on by
  default; a project may only turn it off), made on a thread of its own, not the save
  writer (a slow save mustn't hold copies up): `COPY_REST` after the last edit,
  `COPY_EVERY` into steady typing, further apart for large texts (`copy_pace`; none
  over `recovery.TEXT_MAX`). Each is a new file (its number never given again), those
  before it deleted once it is whole. When one can't be written twice in a row the user
  is told once (`Copies_Failing`), again only after it worked. It goes once nothing is unsaved
  (`copies_frame`), and as the document closes or typo quits if the user chose to lose
  the text (`copy_wanted`, `Document.given_up`: the version of the text they gave up);
  however else that happens it stays. A file's name says whose it is (process id and
  start time, `process.still_runs`), so a running typo's are never touched, and
  `savefile.take` lets one typo only take over those of one that is gone (a plain
  rename can succeed for two at once on Windows). The looker thread looks for those at
  a start (after `savefile.recover`), and when a project or file opens, checks them
  (hash, `localpath`) and compares them with the disk. A document's newest copy that
  can't be read, or is a newer typo's, leaves that document alone, looked at again
  after `COPIES_LOOK_AGAIN` (its file named in a notice once that didn't help); only
  ones cut short are passed over. One question for a
  project's (`Restoring_Unsaved`) says when each text is from; of several copies of a
  file the newest is offered. Only the user's own input answers it, no key while they
  type and nothing for `ANSWER_SETTLE` after it shows, its buttons dimmed
  (`dialog_is_careful`). Restoring is an undo step over the text there is
  (`apply_hunks`), never a write, and waits while the unsaved-changes flow runs; if the
  file isn't the version the text comes from, saving asks first (`Disk_State.base`).
  Unanswered ones are given back and asked about again when the project or file next
  opens; those of other projects, and files on other computers, are named in a notice
  (`Unsaved_Told`). Discarded ones, older ones and those that ended typo `COPY_TRIES`
  times in a row (counted in the name; not while a session's restore mark is out) or are
  damaged are kept aside as `.unsaved.aside`. Any goes `recovery.KEPT_DAYS` after the
  user was first told of it (answered the question or the notice), never before: days
  counted in the file's name at each start, a week at most between two, so neither a
  wrong clock nor a changed file time deletes one early (recovery/expiry.odin). A file
  another program holds is deleted or set aside later (`finish_held`). Quitting waits for the threads only so long
  (`thread_ended`, as for the config thread). `copies_ui` is the UI thread's share
  (`copies_limit`).

- **A byte order mark** (bom/): a UTF-8 file's isn't text. Whatever reads a file or a Git
  version for its text takes it off (`bom.strip`, after hashing: hashes and sizes are of
  all the bytes), so offsets are in the text after it, and whatever writes puts it back:
  a save (`Document.bom`, following the file on a reload), a `Patch_Job`, and
  `splice_index`, by the staged version's own. A server's columns in a file it read
  itself count it (`lsp.after_mark`), and its edits there leave it (`file_edit`).

- **Long paths** (longpath/): Win32 fails on a path of MAX_PATH or more unless it is
  in the long form (`\\?\C:\...`, `\\?\UNC\...`) or the process is long-path aware
  (the manifest and the machine's policy), and core:os leaves paths as they are
  wherever the policy is set. So typo's Win32 calls take their paths from
  `longpath.wide`, and core:os calls on paths that can be long (savefile, the
  writer's jobs, creating and renaming) from `longpath.utf8`: as they are, or from
  `LONG_FROM` characters made absolute by the system (`GetFullPathNameW`) and
  prefixed, as Rust's and Go's file calls do. The shell's calls (the trash, Open in
  Explorer) keep plain paths: `SHCreateItemFromParsingName` takes a long one as it
  is and rejects the long form.

- **The tree's disk** (workspace.odin): the UI thread never lists a folder or makes a
  file. Folders to read go to the lister thread in file_io.odin (`ask_folders`,
  `List_Job`, parents first), and a folder's row shows it open once its entries land
  (`node_open`; or after `EDITOR_SHOW_WAIT`), so both change in one frame. Folders to
  open that aren't listed yet (the session's, those down to a file revealed) wait by path
  in `Workspace.expand`. `workspace_refresh` lists the loaded folders again and the tree
  takes them in place; a rename or delete changes its rows as it lands
  (`workspace_renamed`, `_removed`), and a listing read before what the tree has is
  dropped (`Node.listed`, `Folder_Listing.at`). Quitting or another folder drops those
  not read yet and cancels a call in a drive gone (`io_lists_only`). A new entry is made by the writer
  (`Create_Job`): its field waits (`Inline_Rename.creating`; Esc lets go of it, a press elsewhere
  gives the keys back, `rename_has_keys`), then
  its row takes the field's place, or the field says why not. Perf phases read the tree
  with `perf_refresh_tree`, or wait with `workspace_wait`.

- **Changes on disk** (fs_watch*.odin, file_sync.odin): a watcher thread waits on the
  workspace folder (ReadDirectoryChangesW; elsewhere a 2 s walk) and polls open files
  outside it. Events outside `FINDER_IGNORED_DIRS` gather into a burst handed over once
  quiet (`WATCH_QUIET`, at most `WATCH_MAX_DELAY`); the thread lists the burst's loaded
  folders and the tree takes them in place (`workspace_apply_listings`), marking the
  finder's index stale. Inside those folders only what is shown counts
  (`Watch_Inside`): open files, and folders shown open in the tree
  (`workspace_loaded_dirs` leaves out collapsed ones; one shown again is listed
  again), which make neither the index nor the Git status stale; the rest, and
  Windows reporting such a folder itself written to (`written_folder`), wakes nothing.
  The watch is opened again when it ends (`keep_watching`: the folder deleted, its
  drive gone, the machine asleep, or the path leading to another folder than the one
  watched, asked every `WATCH_CHECK`), waiting from `WATCH_REOPEN_MIN` to
  `WATCH_REOPEN_MAX` between tries, and then everything is looked at again, as after
  an overflow. `watch_destroy` and a new root cancel a file call the thread is blocked
  in (`platform_interrupt`). Open files are registered with the hash and stamp of the text
  typo last read or wrote (`watch_file_open`, `watch_file_synced`), so typo's own
  writes aren't changes, and `.typo/session.json` saves are ignored (`watch_is_own`).
  A changed file is read once it holds still (`WATCH_STABLE`): without unsaved edits it
  reloads as one undo step from a diff against a snapshot (`reload_apply`), with them a
  dialog asks; saving over a version typo hasn't read asks first: the writer compares
  the file with what typo last read or wrote (`Write_Job.seen`: its stamp, else its
  bytes) as it is about to write, refuses (`Write_Result.doubt`), and `ask_overwrite`
  asks (from `save_or_ask` and the unsaved-changes flow's Save, `Save_Over`); a
  file opened as new (or deleted) that is there by now, or can't be looked at then,
  too. A file opened as new stops being new once its text is on disk as typo has it
  (saved, kept over with Keep my version, made empty). A deleted file stays open,
  unsaved (`Disk_State.missing`); one the watcher can't look at (a network error,
  access denied, its drive gone) isn't deleted: it is looked at again, as one another
  program holds (`look_again`). Three things poll where the
  watcher can't: open files outside the workspace, the config thread's settings files
  (`CONFIG_POLL_MS`) and the Git worker's repository files (`git.POLL`).
