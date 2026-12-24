# Language servers

How it works in detail: the client, features, completion, rename. CLAUDE.md has the summary.

- **Language servers** (lsp/, langs/, lsp*.odin): `lsp` knows servers, JSON-RPC and
  protocol types, not editors. Each `lsp.Client` has its own thread (lsp/worker.odin)
  that starts the process, does the handshake, encodes and parses all JSON, writes the
  log, and keeps a copy of each open document (a `buffer.Buffer`) to convert byte
  offsets to the server's lines and UTF-8/UTF-16 columns. JSON goes out through lsp's
  own writer (`to_json`, lsp/json_write.odin; core's marshaller writes a byte that
  isn't UTF-8 as `\xNN`, which ends Rust servers' read loops): strings as the UTF-8
  they are, each byte that starts no character (a Latin-1 file's `é`) as U+FFFD, as
  typo's own string loops read it. What a column counts in such text depends on who
  read it (`lsp.Reading`): in a document typo sent, such a byte is that U+FFFD (three
  UTF-8 bytes, one UTF-16 unit); in a file the server read itself (a rename's edits in
  files not open, a jump into one) columns are its bytes in UTF-8 and, in UTF-16, a
  character as long as its first byte says, as clangd counts (gopls counts such a
  byte as one unit: no count suits every server). An edit that joins such bytes into
  a character or splits one goes out widened over them (`server_edit`), so the
  server's copy is always the document as decoded; a server's edit over them changes
  only what it changes, keeping the bytes where it keeps their U+FFFD (`kept_edit`).
  A UTF-8 column of a document known to be valid UTF-8 (`Doc.valid`, kept through
  edits that can't break it) is its bytes from the line's start; other columns are
  counted reading the line a window at a time, each edit of a run counting on from
  points the ones before it counted (`Line_Mark`), and ranges are worked out only for
  a server that takes them. The fake server reads messages as strictly as Rust's
  lsp-server and echoes them (`fake/last`), and counts a closed file's columns as
  clangd does. The UI thread queues commands
  (`client_open` with a snapshot, `client_change` with byte-offset `lsp.Edit`s,
  `request`) and takes decoded events (`lsp.client_poll`), each tagged with the
  document version its offsets are in. PATH searches and project roots are looked up
  on another thread (`lsp.Lookups`). The servers are `lsp.SERVERS` merged with
  settings.toml's `[lsp.<name>]` tables (langs/config.odin): a table's `path` points at
  the program, else the command's first word is looked up on PATH. A file's document
  (`Editor.lsp`, a `langs.Doc`) attaches to every enabled, installed server of its
  language (one `langs.Client` per server and project root); requests go to the first
  that supports them. Edits go out from `editor_on_edit` (`lsp.edits_for_changes`). A
  crashed server restarts (3 times in 3 minutes); a stopped or replaced client
  "retires" (its thread shuts the server down). A settings change replaces only the
  clients whose server changed (`Client.server_key`, `langs.reattach_all`). On Windows
  servers start without a console window and live in a job object that ends them with
  typo. The app answers `langs.env` (open documents, `doc_closing`, `client_gone`,
  `lsp_response`).

- **Language servers in the settings** (settings_servers.odin): every server with its
  state, Install/Locate… when its program isn't found and an On/Off switch; its page
  edits its `[lsp.<name>]` table, with Restart, Log, Reset or Remove: a click on its
  name (a chevron beside it) or Enter opens it, and a right-click on its row has
  Configure and Remove (or Reset for a built-in one). The page shows in place of the
  settings, beside the categories, with Language servers chosen. Changes are
  queued (`Server_Op`) and applied next frame, as this frame's render commands may use
  the strings they replace. Back from a server's page or a picker's list, the settings
  list is laid out where it was scrolled (`Settings_Window.list_scroll`) from its
  first frame, as Clay forgets a scroll container not declared for a frame.

- **Installing servers** (lsp/install.odin): a server has several install commands
  (`Server_Spec.install`, or a table's `install`). Only commands whose program is found
  on PATH are offered, ordered by `lsp.INSTALLERS` weights (uv/pipx, pip, npm, then
  system package managers, rustup, go, cargo last). Install runs the lightest in a
  terminal that stays open (`panes_run_in_terminal`), and the server starts once its
  program is found (`watch_installs`). With none found, a "Needs uv, npm or pip" line
  shows instead.

- **Language features** (langs/requests.odin, langs/problems.odin, lsp.odin,
  lsp_hover.odin): a request goes to the first running client that can do it
  (`langs.client_with`, `lsp.Feature`); a response read against other text than the
  buffer's, or from a client that restarted since, is dropped. Diagnostics are per
  document and client, shifted through the edits since the text they are about
  (dropped when those edits are no longer all kept: the server publishes again), and
  underlined through `View.problems`. Hover needs the kind's `char_at` and `char_rect`.
  Go to definition (F12, Ctrl+click, the editor menu) opens through `g.pending` with
  `g.open_target`; every jump records into `g.jumps` (Go back/forward); jumps and F8
  center a place out of view (`View.center` + `reveal`). The editor's right-click menu
  is context_menu.odin.

- **Completion and signature help** (lsp_completion.odin): `lsp_typed` marks
  completions due once typing rests `COMPLETION_DELAY` (not in a number, comment or
  string), at once on a trigger character, or on Ctrl+Space; requests go out in
  `lsp_completion_frame`, after `panes_frame`, so the frame's edits reached the server
  first. Items (`lsp.Completion`, snippets reduced to plain text) are filtered against
  the word before the caret (`fuzzy.score`, then sort text); an incomplete list is
  asked again whenever the buffer is past its version (`answered`). Inserting
  (`accept_completion`) shifts the item's range by what was typed since, applies it at
  every caret with its other edits as one undo step. Signature help (Ctrl+Shift+Space
  or a trigger character) follows the caret; both close when their editor loses the
  keys.

- **Word completions** (word_completion.odin, words/), as Zed has them: the settings'
  `words` ("fallback", "enabled", "disabled"), `words_min_length`,
  `lsp_fetch_timeout_ms` and `words_in_text_files`. The words thread (`words.Indexer`)
  collects a window of the file's words around the caret (`words.Index`) from a
  snapshot when the editor gets the keys, once typing rests `WORDS_DELAY`, or when the
  caret nears an end of what was read. The list opens with words when no server
  completes, its answer is empty or an error, or it is late (`server_time_limit`); a
  later answer replaces them unless a row was chosen with the keys (`navigated`).
  `words_ui` is the UI thread's share (`words_limit`).

- **Rename and workspace edits** (lsp_rename.odin, lsp_edits.odin, lsp/edits.odin): F2
  renames the symbol at the caret when the server can, else the pane. The answer is
  read on the client's thread as byte ranges per file (`lsp.File_Edit`);
  Files a server names, to edit or to open, are checked there (lsp/named_files.odin): one
  on another machine is refused. An open file is found by where its path leads too
  (`editor_of_file`).
  `lsp_apply_workspace_edit` refuses it if an open file changed since, edits open files
  in their editors (left unsaved), and asks before a writer thread rewrites files that
  aren't open (`lsp.write_file_edit`, only if unchanged). A server's workspace/applyEdit
  goes the same way.
