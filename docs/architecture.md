# Architecture

How typo is put together: its parts, its threads, a frame, the window's UI, documents
and edits, the main flows between them, and the programs it runs. Each diagram is
followed by what its parts do and how they meet. Names in `code` are the code's own
(procs, types, files), to jump to; docs/notes/ has each subsystem in detail.

typo is one process with one window. Its UI thread owns the window, the renderer,
Clay's layout and all app state (`g: App`, main.odin). Whatever waits (on a disk, a
pipe, a process) or takes long runs on another thread and hands its finished result
back; the UI thread takes it at the start of the next frame.

1. [The parts](#1-the-parts)
2. [Threads](#2-threads)
3. [A frame](#3-a-frame)
4. [The UI](#4-the-ui)
5. [Documents and editing](#5-documents-and-editing)
6. [Flows](#6-flows)
7. [Other processes](#7-other-processes)


## 1. The parts

### Packages

```mermaid
flowchart TB
    app["editor (src/*.odin)<br>the app: g, the frame, panes, all the UI"]

    subgraph viewsg["Views and drawing"]
        mdview["mdview<br>rendered Markdown, a Kind"]
        textedit["textedit<br>View, Kind, selections, edits, undo"]
        gfx["gfx<br>shapes, text and fonts, themes, icons"]
    end

    subgraph docsg["Documents"]
        markdown["markdown<br>incremental block parser, inlines"]
        syntax["syntax<br>highlighter: tree-sitter or line lexer"]
        buffer["buffer<br>piece table, undo, snapshots"]
    end

    subgraph servicesg["Services: threads of their own, no UI"]
        langs["langs<br>the app's servers, documents, problems"]
        lsp["lsp<br>LSP client, a thread per server"]
        words["words<br>document words, an indexer thread"]
        git["git<br>libgit2, worker thread, git command line"]
        term["term<br>a terminal: libghostty-vt and a backend"]
        herdr["herdr<br>herdr-core client"]
        plugins["plugins<br>Lua plugins, a thread each"]
    end

    subgraph outsideg["Before and beside the window"]
        cli["cli<br>the command line, before SDL starts"]
        ipc["ipc<br>the window's endpoint, messages"]
    end

    subgraph helpersg["Stand-alone helpers"]
        helpers["process, diff, fuzzy, listing, savefile,<br>toml, trash, owned, uitime"]
    end

    app --> mdview
    app --> textedit
    app --> gfx
    app --> langs
    app --> words
    app --> git
    app --> term
    app --> plugins
    app --> cli
    app --> ipc
    mdview --> textedit
    mdview --> markdown
    textedit --> gfx
    textedit --> markdown
    textedit --> syntax
    textedit --> buffer
    gfx --> syntax
    markdown --> syntax
    markdown --> buffer
    syntax --> buffer
    langs --> lsp
    langs --> textedit
    lsp --> buffer
    words --> textedit
    term --> herdr
    plugins --> syntax
    plugins --> markdown
    cli --> ipc
```

Each box is an Odin package under src/ and an arrow is an import. Packages import
downward only, so no arrow loops back. The app is package `editor` (src/*.odin): it
holds `g`, runs the frame and builds all the UI, and imports nearly every package, not
only those drawn (buffer, syntax, markdown, lsp, herdr and the helpers too).

- **Views and drawing.** `gfx` draws for everyone: shapes, clips, overlays,
  selections, scroll bars, text and fonts (SDL_ttf), themes, icons, box glyphs.
  `textedit` is what every text view shares: `View` (a buffer, its selections, scroll
  and bounds) and `Kind`, a table of procs that decides how a view draws and behaves.
  `mdview` is the rendered Markdown view, one `Kind`.
- **Documents.** `buffer` holds text: a piece table with undo and snapshots. `syntax`
  colors it, with tree-sitter for Odin and TOML and a line lexer for the rest.
  `markdown` parses Markdown's blocks incrementally, for the rendered view and for the
  text view's colors of Markdown files.
- **Services.** Packages that own threads and know nothing of the UI: `lsp` (one
  client per server, the protocol), `langs` (which servers an open document is on,
  requests, problems), `git`, `term` (libghostty-vt plus where the program runs),
  `herdr` (terminals that outlive typo), `plugins` and `words`.
- **Before and beside the window.** `cli` runs before SDL starts: typo's arguments
  (help, the version, places), and `typo <file>`, `--wait` and `typo ctl` sent to a
  window. `console` is typo.com, a release build's console front for cmd and
  PowerShell. `ipc` is a window's endpoint and the messages on it.
- **Helpers** import no typo package: `process` (child processes without a console
  window, in a job object), `diff` (line diffs, side-by-side rows, changed words),
  `fuzzy`, `listing` (folders in the tree's order), `savefile` (writing a file without
  losing it), `toml`, `trash`, `owned` (owned strings), `uitime` (a feature's share of
  the UI thread).

| Package | Imports (typo's) |
|---|---|
| mdview | textedit, markdown, buffer, gfx, syntax |
| textedit | buffer, syntax, gfx, markdown |
| gfx | syntax (theme colors), listing (font files) |
| markdown | buffer, syntax |
| syntax | buffer, uitime |
| langs | lsp, textedit, buffer, toml, owned, uitime |
| lsp | buffer, process, savefile, owned |
| words | buffer, textedit |
| git | process, trash, owned, diff |
| term | herdr, process |
| herdr | process, owned, uitime |
| plugins | process, toml, uitime, syntax, diff, markdown, owned |
| cli | ipc |
| buffer, ipc, the helpers | none |

### Libraries

```mermaid
flowchart LR
    app["editor"]
    gfx["gfx"]
    mdview["mdview"]
    syntax["syntax"]
    term["term"]
    git["git"]
    plugins["plugins"]

    sdl["SDL3 (patched)<br>window, events, renderer, main callbacks"]
    ttf["SDL_ttf (patched)<br>glyphs, LCD text"]
    clay["Clay<br>layout, transitions"]
    stb["stb_image<br>images in Markdown"]
    ts["tree-sitter<br>Odin and TOML grammars"]
    vt["libghostty-vt (patched)<br>terminal emulation"]
    conpty["ConPTY<br>bundled conpty.dll, OpenConsole.exe"]
    lg2["libgit2 (patched)<br>status, index, history"]
    lj["LuaJIT<br>interpreter only"]

    app --> sdl
    app --> clay
    gfx --> sdl
    gfx --> ttf
    gfx --> clay
    mdview --> stb
    syntax --> ts
    term --> vt
    term --> conpty
    git --> lg2
    plugins --> lj
```

`build.py` builds them all as static libraries (vendor/ holds the bindings); the
executable is the only runtime file, with ConPTY's two files embedded and written to
%LOCALAPPDATA%\typo the first time a shell starts (`extract_conpty`,
term/pty_windows.odin). mdview also uses SDL, SDL_ttf and Clay, and textedit SDL's
key codes. render_device_windows.odin uses Direct3D 11 and DXGI to probe the GPU.
The patches are in patches/ and described in docs/notes/build.md.

### How a lower package reaches the app

A package below `editor` can't import it. Where it needs the app, the app hands it
procs:

| Package | Hook (set in) | What the app gives |
|---|---|---|
| langs | `langs.env` (lsp.odin) | config, open documents, `doc_closing`, `client_gone`, `lsp_response`, a server's workspace edits, wake |
| mdview | `mdview.env` (md_env.odin) | config, input, the text view's row height, the workspace's files, opening a file or URL, table menus, wake |
| plugins | `plugins.env` (plugin_host.odin) | wake, log, `api_prepare` (checks on the plugin's thread), file tokens, `control`'s environment |
| gfx, syntax | `gfx.wake`, `syntax.wake` (`app_init`) | `wake_main_loop` |
| lsp, git, term, herdr | a `Notify_Proc` passed at start | `wake_main_loop` |


## 2. Threads

### Handing work over

```mermaid
sequenceDiagram
    participant UI as UI thread
    participant Q as Queue (mutex, cond)
    participant T as Worker thread
    participant E as SDL event queue

    UI->>Q: post a job: owned data, a buffer snapshot
    Q-->>T: cond_signal wakes it
    T->>T: the work: read, parse, diff, spawn, wait on a pipe
    T->>Q: append the result
    T->>E: wake_main_loop pushes one USER event
    E-->>UI: app_event, then app_iterate runs a frame
    UI->>Q: the subsystem's frame proc takes the results
    UI->>UI: drops stale ones (by id, version or generation)
```

Every thread talks to the UI thread this way: a queue guarded by a mutex, a condition
variable to wake the worker, a results list, and `wake_main_loop` (main.odin), which
any thread may call and which keeps at most one wake event waiting (`wake_queued`).
The UI thread takes results in its `*_frame` procs (`file_load_frame`, `git_frame`,
`langs.frame`, ...) and checks each against what it asked for: a load's id, the
buffer's version, the watcher's generation, the folder generation. Text crosses as a
`buffer.Snapshot` (section 5), never as the live buffer.

The rule is that the UI thread does only UI. Features that still do some work there
(parsing terminal output, taking LSP events, plugin calls) keep a thread-local
`uitime.Share` (`terminal_ui`, `langs.ui_share`, `git_ui`, `plugins.ui_share`, ...),
which the perf suite limits per frame. Without their threads (unit tests) the file,
config and diff loaders run a job at once on the calling thread (`io_here` in
file_io.odin).

### Threads for files and text

```mermaid
flowchart LR
    ui["UI thread<br>app_event, app_iterate"]

    subgraph filesg["Files"]
        loaders["Loader threads (2)<br>file_io.odin loader_proc"]
        writer["Writer thread<br>file_io.odin writer_proc"]
        watcher["Watcher thread<br>fs_watch.odin"]
        config["Config thread<br>config_io.odin"]
        timer["SDL timer thread<br>config poll, wake_after, Git clock"]
    end

    subgraph textg["Text"]
        parse["Re-parse threads<br>syntax/treesitter.odin, one per parse"]
        wordsix["Words indexer<br>words/words.odin"]
        diffload["Diff loader<br>diff_load.odin"]
        findix["Finder indexer<br>finder.odin index_files"]
        images["Media threads (4)<br>mdview/media.odin"]
    end

    short["Short-lived threads<br>font scan, Open in Explorer, running-programs check,<br>window launch, restart launch, GPU driver probe,<br>workspace edit writer, shell prefetch, freeing"]

    ui <-->|"Load_Job, then Load_Result"| loaders
    ui <-->|"writes in order, then results"| writer
    ui <-->|"files to watch, Reload_Job, then bursts and versions"| watcher
    ui <-->|"Config_Read, Config_Write, Config_Edit, then results"| config
    timer -->|"a changed settings file"| config
    timer -->|"wake_main_loop"| ui
    ui <-->|"snapshot and tree copy, then the new tree"| parse
    ui <-->|"snapshot near the caret, then an Index"| wordsix
    ui <-->|"Diff_Job, Marks_Job, then sides and marks"| diffload
    ui <-->|"the root, then its files"| findix
    ui <-->|"image files, then pixels"| images
    ui --> short
```

### Threads that talk to other processes

```mermaid
flowchart LR
    ui["UI thread"]

    subgraph lspg["Each language server (lsp/)"]
        client["Client thread<br>lsp/worker.odin"]
        pipes["Reader, writer, stderr logger<br>lsp/connection.odin"]
    end
    lookups["Lookups thread<br>lsp/lookup.odin"]

    subgraph gitg["Git (git/)"]
        gworker["Worker thread<br>git/worker.odin"]
        gcli["Command thread per git command<br>git/cli.odin, with pipe readers"]
    end

    subgraph termg["Terminals"]
        pty["Reader and writer per local shell<br>term/session.odin"]
        hcl["herdr client: reader and writer<br>herdr/client.odin"]
    end

    subgraph plugg["Plugins (plugins/)"]
        pth["Thread per plugin<br>plugins/host.odin"]
        pchild["Pipe threads per plugin process<br>plugins/child.odin"]
        pfind["Finding thread, reaper"]
    end

    subgraph ipcg["IPC"]
        server["Server thread<br>ipc/server.odin"]
        conn["Thread per connection<br>ipc/ipc_windows.odin"]
        registry["Registry thread<br>ipc_open.odin"]
    end

    ui <-->|"commands, then decoded events"| client
    client <--> pipes
    ui <-->|"programs and roots to look up"| lookups
    ui <-->|"requests, then events"| gworker
    gworker --> gcli
    ui <-->|"input, then output bytes"| pty
    ui <-->|"commands, then stream bytes"| hcl
    ui <-->|"inbox, then outbox"| pth
    pth <--> pchild
    pfind -->|"plugins found"| ui
    server --> conn
    conn <-->|"paths or a control job, then the reply"| ui
    ui -->|"the project shown"| registry
```

| Thread | Code | Lives | Takes | Hands back (taken in) |
|---|---|---|---|---|
| Loaders (2) | file_io.odin `loader_proc` | always | `Load_Job` (a path) | `Load_Sized`, `Load_Result`: buffer, highlighter (first parse done), hash, stamp, indent (`file_load_frame`) |
| Writer | file_io.odin `writer_proc` | always | `Write_Job` (a snapshot), `Trim_Job`, `Patch_Job`, `Delete_Job`, `Rename_Job`, in order | their results (`file_load_frame`) |
| Watcher | fs_watch.odin `watch_thread_proc` | always | the root, the tree's loaded folders, open files, `Reload_Job` | `Watch_Batch`, `File_Changed`, `File_Missing`, `Reload_Ready` (`file_sync_frame`) |
| Config | config_io.odin `config_proc` | always | reads and writes of settings, state.json, `.typo/` | results (`config_frame`) |
| SDL timer | SDL | always | `watch_callback` every `CONFIG_POLL_MS`, `wake_after`, `remote_tick` | a read for the config thread, kept settings edits tried again, wake-ups |
| Re-parse | syntax/treesitter.odin `parse_job_proc` | one per re-parse | a snapshot and a copy of the tree | the tree, taken in `ts_update` (the frame waits up to `SYNC_PARSE_BUDGET`, 1 ms) |
| Words | words/words.odin `indexer_proc` | always | a snapshot and the caret | an `Index` (`words_frame`) |
| Diff loader | diff_load.odin `loader_proc` | always | `Diff_Job`, `Marks_Job` | both sides' buffers and highlighters, rows, changed words; marks (`diff_views_frame`, `git_marks_frame`) |
| Finder indexer | finder.odin `index_files` | per index | the workspace root | its files (the finder) |
| Media threads | mdview/media.odin `workers` (a pool of `MEDIA_THREADS`) | from the first image or lookup | image files; linked files to look up (`Lookup_Job`), with the finder's index held for a wikilink's name | pixels, whether each is a file and past links that stay local, the file an index search found (`media_frame`); textures are made on the UI thread |
| LSP client | lsp/worker.odin `worker_proc` | per server | open (a snapshot), change (byte-offset edits), requests | events decoded, offsets converted (`langs.frame`) |
| LSP pipes (3) | lsp/connection.odin `reader_proc`, `writer_proc`, `logger_proc` | per server process | framed messages to write | message bodies, stderr (the client thread) |
| LSP lookups | lsp/lookup.odin `lookups_proc` | from the first lookup | programs on PATH, project roots | answers (`langs.frame`) |
| Git worker | git/worker.odin `worker_proc` | always | `Request`s, the folder, refreshes; polls the repository's files | `Event`s (`git_frame`) |
| Git command | git/cli.odin `cli_proc`, two `read_pipe` | per command | commit, push, pull, fetch | `Remote_Done` through the worker |
| Local terminal (2) | term/session.odin `reader_proc`, `writer_proc` | per local shell | input bytes | output bytes (`terminal_frame`, `session_pump`) |
| herdr client (2) | herdr/client.odin `reader_proc`, `writer_proc` | from `persist_init` | commands | streams' bytes and states (terminals) |
| Plugin | plugins/host.odin `plugin_thread` | per plugin | its inbox: events, UI events, answers | its outbox: calls, UI trees (`plugins_frame`) |
| Plugin finding, reaper | plugins/load.odin `find_thread`, plugins/plugins.odin `reap` | per finding; once needed | the plugins to skip | plugins found (`plugins_frame`); frees stopped plugins |
| Plugin process pipes | plugins/child.odin `write_input`, `read_stream` | per plugin process | what the plugin writes | lines, to the plugin's inbox |
| IPC server, connections | ipc/server.odin `run_server`, ipc/ipc_windows.odin `run_connection` | always; per connection, at most `MAX_CLIENTS` (on Unix the server thread answers them one at a time) | a request | paths (`ipc_frame`), control jobs (`control_frame`) |
| IPC registry | ipc_open.odin `registry_proc` | always | the project shown | this window listed under its project |

The short-lived ones: `scan_fonts` (gfx/fonts.odin, taken by `fonts_poll`), `reveal_proc`
(fs_reveal.odin), `programs_check_proc` (terminal_programs.odin), `launch_proc`
(project_picker.odin, which waits for the window it started), `restart_app_proc`
(control.odin), `probe_run` (render_device.odin), `write_files` (lsp_edits.odin),
`prefetch_proc` (term/shell_resolve.odin: the shell setting's program, from
`settings_resolve`, read with `term.shell_resolved`), and threads that free large things
(`delete_trees` in syntax, `free_paths` in finder.odin).

**Starting and stopping.** `app_init` starts the config thread and its timer, then the
renderer and text, switches language servers on (`lsp_init`; a server's threads start
once a document of its language opens), then starts the IPC server and registry
(`ipc_init`), the herdr client (`persist_init`), the watcher (`watch_init`), the
loaders and writer (`io_init`), the words indexer, the Git worker (`git_init`), the
diff loader and plugins. `app_quit` hides the window and stops the writer first
(`io_destroy` finishes queued writes, which tell the watcher what they wrote), then the
config thread (its writes done too), the diff loader, Git, IPC, the watcher, and the
rest.


## 3. A frame

typo runs on SDL's main callbacks (`sdl.EnterAppMainCallbacks` in `main`): SDL calls
`app_event` for each event and `app_iterate` for each frame, on the UI thread.

```mermaid
flowchart TD
    start(["app_iterate (main.odin)"])
    dev["render_device_frame<br>rebuild what the renderer made after a GPU reset or loss"]
    skip(["no frame this time"])
    checks["perf_frame (perf suite), g.quit, window_frame_skips_frame"]
    input["Window and input<br>update_window_metrics, Clay's size and pointer,<br>update_scroll_containers"]
    take["Take and apply<br>config_frame, fonts_poll, ipc_frame (control_frame),<br>window_frame_frame"]
    pending["apply_pending_action<br>the Action deferred last frame"]
    results["Results and flows<br>dialog_frame, file_load_frame, session_end_frame, unsaved_frame,<br>file_sync_frame, git_frame, diff_views_frame,<br>plugins_frame, git_marks_frame"]
    popups["Popups and settings<br>context_menu_frame, zoom_popup_frame,<br>settings_window_frame, its servers and plugins pages"]
    lspf["Language servers<br>lsp_frame (langs.frame), lsp_edits_frame,<br>lsp_rename_frame, rename_frame"]
    pointer["Pointer, popups and panes<br>update_focus, button_chord_frame, finder_frame,<br>project_picker_frame, sidebar_frame, find_frame,<br>goto_line_frame, panes_frame"]
    after["After the panes' edits<br>words_frame, lsp_completion_frame, lsp_hover_frame"]
    sleep["Sleep after this frame?<br>wake_frames, needs_continuous_frames"]
    layout["build_ui (layout.odin)<br>the Clay tree, tooltips, the mouse cursor"]
    draw["Draw<br>render_clay_commands, gfx.flush_text, control_capture,<br>RenderPresent, the window shown once ready"]
    endf["End of the frame<br>session_save_frame, input reset, gfx.text_end_frame,<br>control_frame_end, schedule_next_frame,<br>free_all of the temp allocator"]

    start --> dev
    dev -->|"still rebuilding"| skip
    dev -->|"ready"| checks
    checks --> input --> take --> pending --> results --> popups --> lspf
    lspf --> pointer --> after --> sleep --> layout --> draw --> endf
```

- **Before the layout**, frame procs work from last frame's layout (`element_rect`,
  `pointer_in`): that is how a press finds what it is on. `panes_frame` handles
  dividers, pane drags and the sidebar's edge, then runs each pane's frame:
  `editor_frame` (takes the buffer's edits, see section 5), `terminal_frame` (parses
  output within its budget), `git_view_frame`, `diff_view_frame`,
  `plugin_view_frame`. Completion requests go out after it
  (`lsp_completion_frame`), so the frame's edits reach the server first.
- **The layout** is declared anew every frame (`build_ui`). Editors, terminals, diff
  sides, text fields and icons are Clay custom elements, drawn by `draw_editor`,
  `draw_terminal`, `draw_diff_side`, `draw_text_field`, `draw_text_area` and
  `gfx.draw_icon` from `render_clay_commands` (render.odin), which turns the rest of
  Clay's commands into `gfx` calls.
- **Deferred actions.** This frame's render commands point at strings that live until
  the frame ends. Whatever would free or replace them (opening a file in place of
  another, closing a pane, opening a folder) is an `Action` set with `defer_action`
  (one at a time) and applied by `apply_pending_action` next frame. A click found
  while declaring a list is recorded (`clicked`, `chosen`) and applied before the next
  frame's panes. Per-frame strings use the temp allocator, freed at the end.
- **Nothing shows half ready.** The window starts hidden and is shown after the first
  frame with the project loaded and the panes ready (`panes_ready`); a new editor is
  drawn empty until it has loaded and has real bounds (`Editor.shown`).

### Between frames: input and sleeping

```mermaid
flowchart TD
    ev(["SDL event: app_event"])
    hk["handle_key_event, at once"]
    st["Recorded for the next frame<br>g.mouse_pos, g.mouse_pressed, g.wheel, g.button_chord"]
    wk["USER from wake_main_loop<br>one more frame"]
    qt["QUIT<br>quits, or resolve_unsaved asks first"]
    pop["Popups<br>a pane drag's Esc, dialog, rename, LSP rename,<br>context menu, LSP popup, zoom popup, hover"]
    bars["settings window, finder, project picker,<br>go to line, find bar, completion list"]
    pane["The focused pane<br>terminal_handle_event, git_view_handle_event,<br>diff_view_handle_key, plugin_view_handle_event"]
    txt["Typed text: editor_text_input<br>kind.text_input, lsp_typed"]
    cmd["A key: command_for_key, run_command<br>editor commands in editor_run_command"]
    ek["No command: editor_handle_key<br>textedit.key"]

    ev -->|"KEY_DOWN, TEXT_INPUT"| hk
    ev -->|"mouse, wheel"| st
    ev --> wk
    ev --> qt
    hk --> pop
    pop -->|"not taken"| bars
    bars -->|"not taken"| pane
    pane -->|"text"| txt
    pane -->|"a key"| cmd
    cmd -->|"not bound"| ek
```

Keys are handled as SDL delivers them, between frames; the pointer is only recorded
and handled in the next frame, where `ui_interactive` decides which part of the UI may
react (anything under a popup, a dialog or the maximized pane refuses it). The wheel
goes on to what its gesture began over, past hovers and lists by the caret that come
under the pointer (`wheel_takes`, scrollbar.odin).

The loop sleeps when nothing changes. An input event asks for `WAKE_FRAMES` (3)
frames, a wake event for one. Each frame sets `g.sleeping` when no frames are owed and
`needs_continuous_frames` is false (it lists what keeps frames coming: a pending
action, loads, IPC jobs, the finder, find, panes busy, diff views, marks, LSP
restarts and popups, words, plugins, smooth scrolling, tooltips, Clay transitions
still running, the FPS counter). `schedule_next_frame` then sets
`SDL_HINT_MAIN_CALLBACK_RATE` to "waitevent", so SDL waits for the next event. Threads
wake it with `wake_main_loop`, timers with `wake_after` (SDL's timer thread). During
Windows' modal size loop, the window procedure calls `app_iterate` itself
(window_frame_windows.odin), so the layout follows the edge being dragged.


## 4. The UI

### The window

```mermaid
flowchart TB
    root["Root (build_ui)"]
    title["TitleBar: the caption strip (window_frame_ui)<br>folder name, minimize, maximize, close"]
    main["Main"]
    side["Sidebar (sidebar.odin)<br>folder name, tree, RECENT, shelf"]
    panesui["panes_ui (panes.odin)<br>floating, attached to Root"]
    status["StatusBar (layout.odin)<br>buttons, branch, focused file, servers, zoom"]
    popups["Popups, declared last<br>recent projects, finder and palette, settings,<br>hover, completion, rename field, LSP popup,<br>zoom popup, context menu, dialog"]
    work["WorkArea, leaving panes"]
    pane["A Pane element per shown pane<br>header, body, find bar, go to line"]
    drag["Drop preview, drag chip"]
    ed["Editor: custom element, draw_editor"]
    tm["Terminal: custom element, draw_terminal"]
    gv["Git_View: git_view_ui, a Text_Area"]
    dv["Diff_View: two custom sides, draw_diff_side"]
    pv["Plugin_View: plugin_view_ui, from a plugins.Tree"]

    root --> title
    root --> main
    root --> status
    root --> popups
    main --> side
    main --> panesui
    panesui --> work
    panesui --> pane
    panesui --> drag
    pane --> ed
    pane --> tm
    pane --> gv
    pane --> dv
    pane --> pv
```

`build_ui` (layout.odin) declares, top to bottom: the caption strip (typo's own window
frame, `CUSTOM_FRAME`, on Windows), "Main" with the sidebar and the panes, the status
bar, then every popup. The sidebar is flat on the window's color; the panes are the
only raised elements. Each pane floats at its leaf's rect in `work_rect()`, attached to
Root, so a change to the split tree moves and resizes panes (eased with
`transition()`) and never re-parents them. A pane's body depends on its content
(`pane_body`); the find bar and go to line float over the pane they belong to.

### Layers

```mermaid
flowchart BT
    l0["0: base layout<br>caption strip, sidebar, status bar"]
    l1["1: WorkArea, leaving panes"]
    l2["2: panes (pane_layer)<br>their plugin parts and scroll thumbs one above"]
    l4["4: the maximized pane"]
    l5["5: find bar"]
    l6["6: go to line"]
    l40["40: drop preview<br>50: drag chip"]
    l100["100: popups (POPUP_LAYER)<br>finder, settings, recent projects, modal<br>101: the settings' close button"]
    l115["115: hover"]
    l116["116: completion, signature help, rename field"]
    l120["120: context menu, status bar popups (MENU_LAYER)"]
    l130["130: a rename's error bubble"]
    l150["150: dialog"]
    l300["300: tooltips"]

    l0 --> l1 --> l2 --> l4 --> l5 --> l6 --> l40 --> l100
    l100 --> l115 --> l116 --> l120 --> l130 --> l150 --> l300
```

Floating elements stack by their `zIndex`. A list's scroll bar thumb floats one above
the layer of what holds it (`list_scrollbar`). Which layer takes the pointer is decided
in code, not by Clay: `ui_interactive` refuses the pointer to UI under an open popup,
and the `g.in_*` flags (`in_pane`, `in_sidebar`, `in_popup`, `in_modal`,
`in_find_bar`, ...) say what is being built.

### Panes and what they show

```mermaid
classDiagram
    class Panes {
        open
        root
        focused
        last_editor
        maximized
        leaving
    }
    class Tile {
        pane
        axis
        ratio
        children
    }
    class Pane {
        id
        content
        rect
        visible
    }
    class Pane_Content {
        <<union>>
    }
    class Editor {
        tv
        hl
        md
        md_view
        lsp
        disk
        changes
        words
    }
    class Terminal {
        session
        rows
        persistent
        zoom
    }
    class Git_View {
        message
        selected
        collapsed
    }
    class Diff_View {
        left
        right
        rows
        area
    }
    class Plugin_View {
        plugin
        tree
        areas
        scrolls
    }

    Panes --> Pane : open
    Panes --> Tile : root
    Tile --> Pane : a leaf
    Pane *-- Pane_Content : content
    Pane_Content <|-- Editor
    Pane_Content <|-- Terminal
    Pane_Content <|-- Git_View
    Pane_Content <|-- Diff_View
    Pane_Content <|-- Plugin_View
```

`g.panes` (panes.odin) holds every open pane in `open`; the ones shown are the leaves
of a split tree of `Tile`s (a split has two children), and terminals not shown wait on
the shelf. `focused` gets the keys, `last_editor` is where files open. A pane's
content is one of:

- `Editor` (editor.odin): an open file. Its document, highlighter, Markdown doc and
  view, its document on the language servers (`langs.Doc`), its file on disk
  (`Disk_State`), its words and change marks.
- `Terminal` (terminal.odin): a `term.Session` with a `Local` (pty) or `Remote`
  (herdr-core) backend, and the rows drawn last.
- `Git_View` (git_pane.odin, one at most): the commit message box and the lists drawn
  from `g.git`.
- `Diff_View` (diff_view.odin): a file's two versions side by side, each a
  `Diff_Side` (a buffer and highlighter built by the diff loader).
- `Plugin_View` (plugin_view.odin): the tree a plugin last rendered, laid out with
  typo's widgets.

What every pane does switches on `Pane_Content` over all five (`panes_frame`,
`pane_body`, `panes_busy`), so a new kind of pane is a new variant and a case in each.

### Views and kinds

```mermaid
classDiagram
    class textedit_View {
        buf
        sels
        scroll_y
        marks
        problems
        zoom
        kind
        kind_data
        on_edit()
        highlight()
    }
    class textedit_Kind {
        frame_begin()
        draw()
        offset_at()
        char_at()
        move()
        reveal()
        sideways()
        edit_key()
        text_input()
        snap()
    }
    class TEXT_KIND {
        <<instance>>
    }
    class mdview_KIND {
        <<instance>>
    }
    class AREA_KIND {
        <<instance>>
    }
    class Editor
    class Text_Area
    class mdview_View
    class markdown_Doc
    class syntax_Highlighter
    class buffer_Buffer

    textedit_View --> textedit_Kind : kind
    textedit_View *-- buffer_Buffer : buf
    TEXT_KIND ..|> textedit_Kind
    mdview_KIND ..|> textedit_Kind
    AREA_KIND ..|> textedit_Kind
    Editor *-- textedit_View : using tv
    Editor *-- syntax_Highlighter : hl
    Editor *-- markdown_Doc : md
    Editor *-- mdview_View : md_view
    mdview_View --> textedit_View : tv
    mdview_View --> markdown_Doc : md
    Text_Area *-- textedit_View : using tv
```

(`a_B` stands for `a.B`.) A `textedit.View` is a document with its view state; its
`kind` decides drawing, hit testing, scrolling, caret movement, keys, typing, the
clipboard and the mouse. App code calls the kind (`e.kind.draw`,
`e.kind.frame_begin`, ...) and never branches on which it is. What every view shares
is in textedit: `move`, `key`, undo, multiple carets, `copy_text`, `paste`.

- `TEXT_KIND` (text_view.odin): code with line numbers, highlights, change marks and
  problems; an `Editor` finds itself from its view with `container_of`, so an Editor
  must not move.
- `mdview.KIND` (mdview/kind.odin): rendered Markdown. A Markdown file's editor has
  both `md` and `md_view`, joined by `mdview.attach`; `mdview.set_mode` switches the
  view's kind between it and `TEXT_KIND`.
- `AREA_KIND` (text_area.odin): the multi-line box (`Text_Area`): the Git pane's
  message, plugins' text areas.

Single-line fields are not views: each is a `Line_Edit` (line_edit.odin) drawn by
`text_field`.


## 5. Documents and editing

### An edit and who hears of it

```mermaid
flowchart LR
    src["Typing, keys, commands, paste,<br>completions, rename, a reload"]
    apply["textedit.apply or apply_edits<br>every selection, one undo step"]
    buf["buffer.replace<br>piece tree, history, changes, version"]
    take["textedit.take_changes<br>as each edit ends"]
    onedit["View.on_edit: editor_on_edit"]
    hl["syntax.highlighter_update<br>tree-sitter edits, a re-parse on a thread"]
    wide["widest_line_edited"]
    md["markdown.doc_edit, mdview.edit"]
    lspc["langs.doc_changed<br>lsp.client_change per client"]
    wordsc["words_edited"]

    src --> apply --> buf --> take --> onedit
    onedit --> hl
    onedit --> wide
    onedit --> md
    onedit --> lspc
    onedit --> wordsc
```

Every edit goes through `textedit.apply` (one range per selection) or
`textedit.apply_edits` (separate ranges); each is one undo step. The buffer records
each change (`buffer.Change`: offsets and line/column points, as tree-sitter wants
them) and counts its `version`. Consumers learn of them only through
`textedit.take_changes`, which drains the buffer's list and runs the view's
`on_edit`. Every edit calls it as it ends, mdview's own too, so what follows a text
has its edits whether or not a view of it shows. For an editor, `editor_on_edit`
(editor.odin, through `document_edited`) passes
the changes to the highlighter, the widest line, the Markdown doc and view, the
language servers and the words index. Others follow on their own timers, from the
buffer's version: change marks (`MARKS_EDIT_DELAY`), diff views of the open file
(`DIFF_EDIT_DELAY`), completion (`COMPLETION_DELAY`) and words (`WORDS_DELAY`).

### Text that other threads can read

```mermaid
flowchart LR
    subgraph bufg["buffer.Buffer, UI thread only"]
        tree["Piece treap<br>nodes in one pool"]
        orig["Store Original<br>the file as loaded, one block"]
        added["Store Added<br>blocks that double, append only"]
        hist["History<br>undo groups with selections"]
        chg["changes, version"]
    end
    mem["Store_Memory<br>the blocks, reference counted"]
    snap["buffer.Snapshot<br>spans over the blocks, references to the memory"]
    users["Other threads<br>writer, trim, re-parse, LSP open, reload diff,<br>words, change marks, diff loader, plugin files"]

    tree --> orig
    tree --> added
    orig --> mem
    added --> mem
    tree -->|"buffer.snapshot copies the piece list"| snap
    snap --> mem
    snap --> users
    users -->|"snapshot_release"| mem
```

A buffer's bytes never move: the original store is the file as loaded, and inserted
text is appended to blocks that are never reallocated. `buffer.snapshot` copies only
the piece list and takes a reference on the blocks, so any thread can read the text as
it was while the UI thread edits, even after the buffer is destroyed; the holder calls
`snapshot_release`. Every job that reads a document off the UI thread takes one
(`buffer.snapshot` in file_load.odin, file_sync.odin, git_marks.odin, diff_view.odin,
word_completion.odin, plugin_files.odin, langs/docs.odin, syntax/treesitter.odin).

**Highlighting** (`syntax.Highlighter`): tree-sitter for Odin and TOML, re-parsing
incrementally on a thread from a snapshot, the frame waiting at most 1 ms; a line
lexer for other languages. What typing needs to know (strings, comments) comes from
`highlight_exact`, which lexes what a running re-parse hasn't reached yet.
**Markdown** (`markdown.Doc`): block info per line, reparsed incrementally from the
changes (`doc_edit`, `doc_update`); inlines parsed per block on demand. `mdview`
lays out and draws from it with caches per document and per width.


## 6. Flows

### Opening a file

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant UI as UI thread
    participant L as Loader thread
    participant W as Watcher thread
    participant C as LSP client thread

    User->>UI: Enter in the finder (Ctrl+E)
    UI->>UI: defer_action(Open_File), applied next frame
    UI->>UI: apply_pending_action, panes_open_file, pane_for_file
    UI->>UI: editor_open: status Loading, load_post
    UI->>L: io_post_load(Load_Job)
    L->>L: load_file: read_file_shared, binary check, hash
    L->>L: buffer_init, syntax.highlighter_open (first parse)
    L-->>UI: Load_Result, wake_main_loop
    UI->>UI: file_load_frame, load_landed, editor_wire
    UI->>W: disk_opened: watch_file_open(hash, stamp)
    UI->>C: lsp_doc_open, langs.doc_open, client_open with a snapshot
    UI->>UI: when_ready_apply: a target, a heading, the session's caret
    UI->>UI: editor_frame: shown once laid out (editor_ready)
    Note over UI: then git_marks_frame posts a Marks_Job to the diff loader
```

A file over the `ask_above_mb` setting stops at its size (`Too_Large`) and a dialog
asks before it is read. While loading, the pane is drawn empty and keys and commands
wait (`status != .Text`). Anything that needs the file's text waits in
`editor_when_ready`. A file clicked or dragged in the tree opens on release from
`panes_frame` (`drag_mouse`, `panes_open_file`), without the deferred action.

### A keystroke, a language server and back

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant UI as UI thread
    participant P as Re-parse thread
    participant C as LSP client thread
    participant IO as Pipe threads
    participant S as Language server

    User->>UI: a letter (TEXT_INPUT)
    UI->>UI: handle_key_event, editor_text_input
    UI->>UI: kind.text_input, textedit.apply, the buffer's changes
    UI->>UI: lsp_typed: completion due after COMPLETION_DELAY
    Note over UI: the next app_iterate
    UI->>UI: panes_frame, editor_frame, textedit.take_changes
    UI->>P: highlighter_update re-parses a snapshot (waits up to 1 ms)
    UI->>C: langs.doc_changed, lsp.client_change (byte-offset edits)
    C->>C: change_doc: its copy of the text, UTF-16 positions
    C->>IO: didChange (conn_send)
    IO->>S: stdin
    UI->>C: lsp_completion_frame, ask_completions, request_completion
    C->>IO: textDocument/completion
    IO->>S: stdin
    S-->>IO: stdout: publishDiagnostics, the completion result
    IO-->>C: message bodies, signal
    C->>C: receive, answer_ui: decoded, offsets in the version asked about
    C-->>UI: events, wake_main_loop
    UI->>UI: lsp_frame, langs.frame, client_poll, dispatch
    UI->>UI: diagnostics_published: View.problems, underlined
    UI->>UI: lsp_response, lsp_completion_response: the list (layer 116)
```

The client thread does all JSON work and keeps its own copy of each open document to
turn byte offsets into the server's lines and UTF-8 or UTF-16 columns. Its JSON writer
(lsp/json_write.odin) sends each byte that isn't UTF-8 as U+FFFD, and positions in a
document typo sent count it so (in a file the server read itself, its bytes, as clangd
counts them); an edit that joins such bytes into a character or splits one is widened
over them, so the server's copy is the document as decoded, and a server's edit keeps
them where it keeps their U+FFFD. Columns are counted reading a line a window at a
time, the edits of one change counting on from points the ones before counted, and a
UTF-8 column of a document known to be valid UTF-8 is its bytes. Every event is
tagged with the document version its offsets are in; a response read against other
text than the buffer's, or from a client that restarted since, is dropped.
Diagnostics are shifted through the edits made since the text they are about.

### Saving

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant UI as UI thread
    participant Wr as Writer thread
    participant W as Watcher thread
    participant C as LSP client thread

    User->>UI: Ctrl+S
    UI->>UI: run_command, editor_run_command, save_or_ask, editor_save
    opt trim_trailing_whitespace
        UI->>Wr: Trim_Job with a snapshot
        Wr-->>UI: Trim_Result: the ranges
        UI->>UI: trim_landed: trimmed as one undo step
    end
    UI->>UI: save_write: final newline, buffer.begin_save
    UI->>Wr: Write_Job with a snapshot
    Wr->>Wr: write_file, savefile.save: a temp file, then ReplaceFileW or rename
    Wr->>W: watch_file_synced(hash, stamp): not a change
    Wr-->>UI: Write_Result, wake_main_loop
    UI->>UI: file_load_frame, save_landed, buffer.end_save
    UI->>C: langs.doc_saved, didSave
```

`save_or_ask` asks first when the file changed on disk since typo read it. Writes land
in the order asked; a save asked while one is under way is written once it lands
(`Save_State.again`). Edits made while writing keep the file modified: `end_save`
marks saved only the text that was written.

### A change on disk

```mermaid
sequenceDiagram
    autonumber
    participant X as Another program
    participant W as Watcher thread
    participant UI as UI thread
    participant G as Git worker

    X->>W: writes a file (ReadDirectoryChangesW)
    W->>W: gathers the burst until WATCH_QUIET (at most WATCH_MAX_DELAY)
    W-->>UI: Watch_Batch: the changed folders listed again
    UI->>UI: file_sync_frame, workspace_apply_listings, finder_files_changed
    UI->>G: git_workspace_changed, worker_refresh
    W->>W: an open file: waits WATCH_STABLE, reads and hashes it
    W-->>UI: File_Changed with the new version
    alt no unsaved edits
        UI->>W: start_reload: Reload_Job with a snapshot
        W->>W: line diff of the snapshot and the new text
        W-->>UI: Reload_Ready with the hunks
        UI->>UI: reload_apply: one undo step, disk_synced
    else unsaved edits
        UI->>UI: disk.pending, ask_about_change shows a dialog
    end
```

Open files are registered with the hash and stamp of the text typo last read or wrote
(`watch_file_open`, `watch_file_synced`), so typo's own saves are never reported. A
file whose hash didn't change only updates its stamp. A deleted file stays open,
unsaved (`File_Missing`, `Disk_State.missing`). Elsewhere than Windows the watcher
walks the folder every 2 s; open files outside the workspace are polled. A watch that
ends (the folder deleted or replaced, its drive gone, the machine asleep) is opened
again, waiting longer between tries, and everything is then looked at again
(`keep_watching`). In the folders the finder ignores only open files and folders
shown open in the tree are followed (`Watch_Inside`).

### Git after a commit in a terminal

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant Sh as Shell under ConPTY
    participant G as Git worker
    participant UI as UI thread
    participant D as Diff loader

    User->>Sh: git commit
    Sh->>Sh: git writes .git/index, HEAD, the branch's ref
    Note over UI: the watcher skips .git (FINDER_IGNORED_DIRS)
    loop every git.POLL (500 ms) between requests
        G->>G: watched_signature of watched_files
    end
    G->>G: changed: refresh_status with libgit2
    G-->>UI: Status_Ready, wake_main_loop
    UI->>UI: git_frame: g.git.status replaced
    UI->>UI: diff_views_follow_status, git_marks_follow_status
    UI->>D: Diff_Job and Marks_Job for stale views and editors
    UI->>G: git_history_follow: HEAD moved, Read_Log
    G-->>UI: Log_Ready
    UI->>UI: the Git pane's lists and HISTORY drawn again
```

The worker owns the repository: it does reads and index changes in libgit2 in the
order asked and follows each change with a fresh status, never closer together than
the last one took. Each index change reads the index first if its file changed (a
`git add` in a terminal), and libgit2's patch refuses a write over a file changed
after that read, so the change is made again (`change_index`); a discard carries the
files as the dialog asked about them (staged blob, size and time) and keeps any that
changed. Changes
in the work tree come through the watcher's bursts
(`git_workspace_changed`); a commit, checkout or fetch made elsewhere shows up through
the poll of `watched_files` (git/repo.odin). Commit, push, pull and fetch from the
Git pane run the git command line on a command thread (git/cli.odin).

### `typo ctl` from a terminal

```mermaid
sequenceDiagram
    autonumber
    participant A as Agent in a typo terminal
    participant Cl as typo ctl process
    participant Co as Connection thread
    participant UI as UI thread

    A->>Cl: typo ctl ls
    Cl->>Cl: cli.control_main, control_parse, the TYPO_IPC endpoint
    Cl->>Co: a typo-ipc/2 frame on the named pipe
    Co->>Co: GetNamedPipeClientProcessId, control_answer
    Co->>Co: find_caller: term.process_ancestors against publish_roots
    alt not under one of the window's terminals
        Co-->>Cl: not_mine
    else the settings deny it (control_permissions.odin)
        Co-->>Cl: an error naming the setting
    else one of its terminals
        Co->>Co: job_prepare, ipc.slot_new
        Co->>UI: the job queued, wake_main_loop
        Co->>Co: slot_wait
        UI->>UI: ipc_frame, control_frame: one job a frame
        UI->>UI: control_gate (may ask the user), ls_reply, panes_apply, keys_apply, run_command
        UI-->>Co: the reply through the slot
        Co-->>Cl: the JSON reply (a screenshot or ls encoded here)
    end
    Cl-->>A: JSON on stdout
```

`publish_roots` (control.odin) gives the connection threads the pids of the window's
live shells and plugin processes each frame. While a dialog or the unsaved-changes
flow is up, queued requests are turned away (`turn_away_queued`), so none answers for
the user. `typo <file>` from a terminal (`cli.forward_to_window`) uses the same pipe
with a version 1 message, held to the "open" permission (`files_access`): `answer_request` (ipc_open.odin) queues
the paths on the connection's thread and `ipc_frame` opens them beside the editor in
use (`Open_Files`), raising the window.

### A plugin calling typo

```mermaid
sequenceDiagram
    autonumber
    participant Lua as Plugin's Lua task
    participant PT as Plugin thread
    participant UI as UI thread

    Lua->>PT: typo.call(name, args): the coroutine yields
    PT->>PT: hand_yielded_call, env.prepare (api_prepare): checks, disk checks
    PT->>UI: Out_Call in the outbox, env.wake
    UI->>UI: plugins_frame within PLUGIN_FRAME_BUDGET, plugins.take
    UI->>UI: plugin_apply, api_run: the API entry, its capability, run
    UI->>PT: plugins.answer: the result in the inbox
    PT->>Lua: dispatch, result_step: the task resumes with it
    opt the view's UI changed
        PT->>PT: render_step: the tree flattened, capped, text cleaned
        PT->>UI: Out_Tree in the outbox
        UI->>UI: plugin_view_set_tree, the old tree released back
    end
```

Each plugin is a LuaJIT state (interpreter only) on its own thread, sandboxed and
memory capped; an instruction hook ends a callback past `CALLBACK_LIMIT`. Every
callback runs in a coroutine, so a call to typo yields instead of blocking the
thread. The API table (plugin_api.odin, `API`) names each call's capability; calls
run on the UI thread, their arguments and results as JSON. Trees are built on the
plugin's thread into an arena and freed back there.


## 7. Other processes

### What `typo` does before a window

```mermaid
flowchart TD
    main(["main (main.odin)"])
    argv["cli.command_line<br>the arguments as UTF-8"]
    ctl["cli.control_main<br>sends the request, prints the reply"]
    args["cli.parse_args<br>options, paths and their places"]
    after["A restart: waits for the typo it replaces to end"]
    front["cli.before_window<br>help, version, bad arguments"]
    fwd["cli.forward_to_window, cli.reuse_window<br>sends the files to a window, prints its answer"]
    wait["cli.start_window<br>--wait: a window of its own, waited for"]
    win["sdl.EnterAppMainCallbacks<br>app_init, app_event, app_iterate, app_quit"]
    exitn(["exits"])

    main --> argv
    argv -->|"typo ctl"| ctl --> exitn
    argv --> args --> after --> front
    front -->|"--help, --version, a problem"| exitn
    front --> fwd
    fwd -->|"forwarded"| exitn
    fwd -->|"--wait"| wait --> exitn
    fwd -->|"no TYPO_IPC, a folder, a new window asked for,<br>or nothing answered"| win
```

One executable has three roles. `typo ctl <command>` controls the window whose
terminal it runs in and never opens a window. `typo <file>` in one of typo's
terminals (`TYPO_IPC` set), or with `--reuse-window` anywhere, sends the files to a
window. Anything else starts a window, after unsetting `TYPO_IPC` and an agent's
session variables so its children don't inherit them. With `--wait` the window is
another process, started with the same files, and this one waits for them as a
forwarded open does: the window holds the connection (`Reply.wait`, an
`ipc.Slot`) until the panes the request opened have all closed. A release build's
typo.com (src/console) runs the same steps and starts typo.exe for the window.

### The programs typo runs and talks to

```mermaid
flowchart LR
    subgraph typoproc["typo"]
        lspt["LSP client and pipe threads"]
        gitt["Git worker and command threads"]
        ptyt["pty reader and writer"]
        hct["herdr client threads"]
        plt["Plugin threads"]
        ipct["IPC server and connections"]
        misc["UI thread and short-lived threads"]
    end

    servers["Language servers<br>JSON-RPC on stdio"]
    gitcli["git command line<br>commit, push, pull, fetch"]
    console["OpenConsole.exe (ConPTY)<br>and the shell under it"]
    hc["hc connect, then herdr-core<br>terminals that outlive typo"]
    pproc["Plugin processes<br>the process capability"]
    others["Other typo processes<br>typo file, typo ctl, new windows, restarts"]
    system["The system<br>Explorer, the browser, the Recycle Bin"]

    lspt <-->|"stdin, stdout, stderr"| servers
    gitt -->|"GIT_TERMINAL_PROMPT=0, message on stdin"| gitcli
    ptyt <-->|"pseudo console pipes"| console
    hct <-->|"framed JSON-RPC on stdio"| hc
    plt <-->|"pipes, a thread per stream"| pproc
    ipct <-->|"named pipe, typo-ipc frames"| others
    misc -->|"launch_window, restart"| others
    misc -->|"SHOpenFolderAndSelectItems, SDL_OpenURL"| system
```

- **Language servers** (lsp/): started by the client thread through `process` (no
  console window, in a job object that ends them with typo): the program a
  `[lsp.<name>]` table's `path` names, else the command's first word, found on PATH by
  the lookups thread. A crashed server restarts, at most 3 times in 3 minutes. Install
  runs an install command in a terminal pane.
- **git** (git/cli.odin): commits (the message on stdin, so hooks and signing work),
  pushes, pulls and fetches; reads and the index go through libgit2 in-process.
- **Shells**: a local terminal's shell runs under the bundled ConPTY, which keeps its
  own copy of the screen; ghostty is kept row for row the same (`pty_semantics`, the
  ghostty patch). The shell is started from the UI thread (`terminal_start_shell`,
  `term.session_spawn`); its output is read on the session's reader thread and parsed
  on the UI thread within a budget.
- **herdr-core** (herdr/, docs/terminal_persistence.md): pinned terminals run there and
  outlive typo. The client's reader thread finds `hc` and starts `hc connect`
  detached, outside typo's job objects; all streams share that one connection.
- **Plugin processes** (plugins/child.odin): with the `process` capability; with
  `control` too, they and what they run reach the window through `typo ctl` as their
  view's pane.
- **Other typo processes** (ipc/, docs/agent_control.md): `typo <file>` and
  `typo ctl` connect to the window's endpoint, a named pipe only the current user can
  open (a 0600 socket elsewhere). Persistent shells get the project's name as
  `TYPO_IPC`, and the registry thread lists each window's endpoint under its project.
  Open in new window (`launch_window`) and Restart typo (`restart_app_proc`) start
  new typo processes.
- **The system**: Open in Explorer (`reveal_path`, on a thread), links
  (`SDL_OpenURL`, from the UI thread), the Recycle Bin (trash/, `IFileOperation` on
  the calling thread: the writer or the Git worker).
