package editor

import "core:encoding/json"
import "core:fmt"
import "core:io"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

import sdl "../vendor/sdl3"
import "git"
import "herdr"
import "localpath"
import "longpath"
import "mdview"
import "safejson"
import "textedit"

// A project's last state: the window, the panes and where they are, the
// tree's open folders and the recent files, saved to .typo/session.json in the
// project (project.odin) when it is left, by quitting or opening another
// folder, and restored when it opens again (the restore_session setting).
// Files come back as saved on disk, with their caret and scroll; terminals come
// back as new shells under their names, and persistent ones
// (terminal_persist.odin) as they are in herdr-core. A file that is gone leaves
// its place to the others. Paths inside the project are kept relative to it.
//
// What belongs to no project is kept in state.json beside settings.toml
// (App_State): the project typo reopens when started with no arguments, the
// recent projects, the commands run from the palette and the sidebar's width. An
// older typo kept one session.json there, with every folder's recent files;
// the first start without state.json takes them over, and each project gets
// its part when it is next opened


Session :: struct {
	sidebar:      bool,
	expanded:     []string, // open folders in the tree
	window:       struct {
		w, h:      i32, // size when not maximized
		maximized: bool,
	},
	panes:        []Session_Pane,
	layout:       []Session_Tile, // the tree's root, or none
	focused:      int,            // index into panes, or -1
	maximized:    int,
	recent_files: []string,       // most recent first
	message:      string,         // the commit message, while the Git pane is closed
	unread:       []string `json:"-"`, // fields the file had that couldn't be read
}

Session_Pane :: struct {
	file:       string, // a file, or a diff's file; "" for a terminal or the Git pane
	git:        bool,   // the Git pane
	message:    string, // the Git pane's commit message, not yet committed
	diff:       string, // a diff's area, as DIFF_AREA_NAMES calls it; "" for a file
	commit:     string, // a commit diff's commit (40 hex digits); "" for an area's
	from:       string, // a commit diff's renamed file: where it was (work tree)
	name:       string, // a terminal's given name, a plugin pane's title
	plugin:     string, // a plugin pane's plugin
	kind:       string, // a plugin pane's kind
	state:      string, // what a plugin pane's plugin keeps with it (JSON)
	origin:     string, // "agent" for a terminal an agent opened, "" for the user's
	herdr:      string, // a persistent terminal's herdr-core address
	herdr_core: string, // the core that address is on
	herdr_size: [2]u16, // that terminal's columns and rows when typo let go of it
	caret:      int,
	scroll_y:   f64,
	scroll_x:   f32,
	rendered:   bool, // a Markdown file shown rendered
	zoom:       int,  // percent; 0 (left out) for 100
	gone:       bool `json:"-"`, // its file wasn't there when the session was read
	dropped:    bool `json:"-"`, // not restored: the file named it as typo never would
}

Session_Tile :: struct {
	pane:     int, // index into panes, or -1 for a split
	row:      bool,
	ratio:    f32,
	children: []Session_Tile,
}

// state.json
App_State :: struct {
	project:         string,             // reopened when typo starts with no arguments
	imported:        []Imported_Project, // from an older typo's session.json, until opened
	recent:          []string,           // projects opened, most recent first
	commands:        []string,           // run from the palette, most recent first, by key
	plugin_commands: []string,           // plugins' commands run from it, as "<plugin>/<id>"
	sidebar_width:   f32,                // as last dragged (Sidebar_Size); 0 for the default
	restoring:       []Restoring,        // the config thread's alone (restore_mark.odin)
}

// Projects state.json keeps, at most
RECENT_PROJECTS_MAX :: 16

// Commands run from the palette that state.json keeps, at most
RECENT_COMMANDS_MAX :: 12

Imported_Project :: struct {
	root:    string,
	session: Session,
}

// What an older typo's session.json held besides a Session's fields
@(private = "file")
Legacy_Session :: struct {
	root:   string,
	recent: []struct {
		root:  string,
		files: []string,
	},
}

@(private = "file")
state: struct {
	project:         string, // owned
	imported:        [dynamic]Imported_Project, // in arena
	recent:          [dynamic]string, // owned; projects opened, most recent first
	commands:        [dynamic]Command, // run from the palette, most recent first
	plugin_commands: [dynamic]string, // owned; plugins' run from it, "<plugin>/<id>"
	unread:          bool, // the file is there but couldn't be read: it isn't written over
	changes:         [dynamic]State_Change, // owned; not in the file yet: state_save asks
	arena:           virtual.Arena,
}


// The window's size while it isn't maximized, kept for the session
track_window_size :: proc() {
	if sdl.GetWindowFlags(g.window) & {.MAXIMIZED, .FULLSCREEN, .MINIMIZED} == {} {
		g.window_size = {g.window_w, g.window_h}
	}
}


// --- Saving ------------------------------------------------------------------------

// Saves the project's state (on the config thread), and state.json. Not
// before the project's files landed, so a state not restored yet isn't
// overwritten; not for a folder that isn't a project; and no .typo folder is
// made for a state with nothing in it. `leaving` (quitting, or opening another
// folder) drops the recent files the index no longer has first, which walks
// the index; saving as it goes (session_save_frame) doesn't, and writes only
// what changed since the last write
session_save :: proc(leaving := true) {
	p := &g.project
	if g.perf != nil || p.root == "" || project_loading() {
		return
	}

	// state.json: the project to reopen
	if leaving {
		recent_drop_missing()
		if p.keeps do state_set_project(p.root)
	} else if p.keeps && state.project != p.root {
		state_set_project(p.root)
	}
	if !p.keeps || p.session_held {
		return
	}

	s := session_build()
	if !p.has_dir && session_empty(s) {
		return
	}

	data, err := json.marshal(s, {pretty = true}, context.temp_allocator)
	if err != nil do return

	// Unless it is what was last written there
	path := project_file(p.root, PROJECT_SESSION)
	text := string(data)
	unchanged := path == saving.path && text == saving.text
	if unchanged && !leaving {
		return
	}

	set_string(&saving.path, path)
	set_string(&saving.text, text)
	config_post(Config_Write{
		path     = strings.clone(path),
		text     = strings.clone(text),
		typo_dir = true,
	})
}


// --- Saving as it goes -------------------------------------------------------------

// The state is saved as the user works, not only on quitting or leaving the
// project, so a crash loses little: persistent terminals above all, which
// herdr-core keeps running and the session is how typo finds again. A frame
// checks at most every SESSION_CHECK: the state is built (a few small
// structs) and written on the config thread only if it changed. After frames
// that weren't checked, a timer wakes an idle loop for one more check, so the
// last change is saved too and the loop sleeps again

SESSION_CHECK :: 3 * time.Second

@(private = "file")
saving: struct {
	path:    string,    // owned; the session file last written
	text:    string,    // owned; what was written there
	checked: time.Tick, // the last check
	wake:    time.Tick, // when the timer waking the loop goes off; {} for none
}


// At the end of a frame: checks the state if SESSION_CHECK passed since the
// last check, else sees that a check follows once it has
session_save_frame :: proc() {
	if g.perf != nil || g.project.root == "" {
		return
	}

	since := time.tick_since(saving.checked)
	if saving.checked == {} || since >= SESSION_CHECK {
		saving.checked = time.tick_now()
		session_save(leaving = false)
		return
	}

	// A check once the interval is up, even if the loop is idle by then
	now := time.tick_now()
	waiting := saving.wake != {} && time.tick_diff(now, saving.wake) > 0
	if waiting do return

	left := SESSION_CHECK - since
	saving.wake = time.tick_add(now, left)
	wake_after(u32(time.duration_milliseconds(left)) + 1)
}


session_saving_destroy :: proc() {
	delete(saving.path)
	delete(saving.text)
	saving = {}
}


// Marks the panes whose file isn't there (paths relative to `root`, or full),
// so restoring doesn't look on the UI thread. Called where the session is read
session_mark_gone :: proc(s: ^Session, root: string) {
	for &sp in s.panes {
		if sp.file == "" || sp.dropped {
			continue
		}

		full := sp.file
		if !filepath.is_abs(full) {
			full = filepath.join({root, full}, context.temp_allocator) or_else full
		}
		sp.gone = !os.is_file(full)
	}
}


// The project's state as saved, in the temp allocator, with paths as the
// project keeps them
session_build :: proc() -> Session {
	context.allocator = context.temp_allocator
	ps := &g.panes

	s := Session {
		sidebar   = g.sidebar_visible,
		message   = g.git.draft,
		focused   = -1,
		maximized = -1,
	}
	s.window.w, s.window.h = g.window_size.x, g.window_size.y
	s.window.maximized = sdl.GetWindowFlags(g.window) & {.MAXIMIZED} != {}

	// Open folders in the tree
	expanded := make([dynamic]string)
	for n, i in g.workspace.nodes {
		if i > 0 && n.expanded {
			append(&expanded, project_rel(n.path))
		}
	}
	for path in g.workspace.expand do append(&expanded, project_rel(path))
	s.expanded = expanded[:]

	// Shown panes, and terminals on the shelf; a file not shown is dropped
	panes := make([dynamic]Session_Pane)
	index := make(map[^Pane]int)
	for p in ps.open {
		sp, kept := session_pane(p)
		if !kept do continue

		sp.file = project_rel(sp.file)
		index[p] = len(panes)
		append(&panes, sp)
	}
	s.panes = panes[:]

	if ps.focused != nil {
		s.focused = index[ps.focused] or_else -1
	}
	if ps.maximized != nil {
		s.maximized = index[ps.maximized] or_else -1
	}

	// Where they are
	if ps.root != nil {
		layout := make([]Session_Tile, 1)
		layout[0] = save_tile(ps.root, index)
		s.layout = layout
	}

	// The recent files
	recent := make([]string, len(g.recent.files))
	for path, i in g.recent.files do recent[i] = project_rel(path)
	s.recent_files = recent
	return s
}


// Whether a state has nothing worth making a .typo folder for: no panes,
// recent files or open folders
@(private = "file")
session_empty :: proc(s: Session) -> bool {
	if s.message != "" do return false
	return len(s.panes) == 0 && len(s.recent_files) == 0 && len(s.expanded) == 0
}


// A pane as saved, with its file's full path. A file not shown, or not
// created yet, isn't kept
session_pane :: proc(p: ^Pane) -> (sp: Session_Pane, kept: bool) {
	switch c in p.content {
	case ^Editor:
		if !pane_shown(p) || c.new_file || c.disk.missing {
			return
		}

		sp = {
			file     = c.path,
			scroll_y = c.target_y,
			scroll_x = c.target_x,
			rendered = md_rendered(c),
		}
		if len(c.sels) > 0 {
			sp.caret = c.sels[c.primary].head
		}

		// Still loading: as restored, and in the Markdown view it opens in
		if c.status == .Loading {
			if view, ok := c.ready.restore.?; ok {
				sp.caret, sp.scroll_y, sp.scroll_x = view.caret, view.scroll_y, view.scroll_x
			}

			mode, chosen := g.md_modes[c.path]
			if !chosen do mode = mdview.default_mode(int(c.load.size))
			sp.rendered = is_markdown_path(c.path) && mode == .Rendered
		}

	case ^Terminal:
		sp = {name = p.name}
		if c.origin == .Agent do sp.origin = ORIGIN_NAMES[.Agent]
		sp.herdr, sp.herdr_core = persist_ids(c)
		if sp.herdr != "" do sp.herdr_size = persist_size(c)

	case ^Git_View:
		sp = {git = true, message = text_area_string(&c.message)}

	case ^Diff_View:
		sp = {file = c.path, diff = DIFF_AREA_NAMES[c.area]}
		if id, is_commit := c.commit.?; is_commit {
			sp.commit = git.oid_hex(id, context.temp_allocator)
			sp.from = c.from
		}

	case ^Plugin_View:
		// Its plugin opens it again with what it kept (one still waiting for
		// its plugin as it was restored)
		sp = {plugin = c.name, kind = c.kind, state = c.state, name = c.title}
	}

	if step, ok := pane_zoom(p); ok {
		sp.zoom = textedit.zoom_percent(step)
	}
	return sp, true
}


// A tile of the split tree as saved, with panes as indices into the session's
@(private = "file")
save_tile :: proc(t: ^Tile, index: map[^Pane]int) -> Session_Tile {
	if t.pane != nil {
		return {pane = index[t.pane] or_else -1}
	}

	children := make([]Session_Tile, 2)
	children[0] = save_tile(t.children[0], index)
	children[1] = save_tile(t.children[1], index)
	return {pane = -1, row = t.axis == .Row, ratio = t.ratio, children = children}
}


// --- Restoring ---------------------------------------------------------------------

// Parses a session.json (on any thread), in `allocator`. The file is the
// project's and may have come with its repository, so it is read as
// untrusted: past what typo writes it is refused, and what it holds is kept
// to what typo could have written (session_sanitize). What can't be read of
// it (a newer typo's field of another type) is left out, named in `unread`
session_parse :: proc(data: []u8, allocator: mem.Allocator) -> (s: Session, ok: bool) {
	// The parser goes down a level per array or object, and makes a pane or a
	// tile of each object
	if len(data) > SESSION_MAX_BYTES do return {}, false
	shape, too_deep := safejson.scan(string(data), SESSION_MAX_DEPTH)
	if too_deep || shape.objects > SESSION_MAX_OBJECTS {
		return {}, false
	}
	if shape.keys + shape.values > SESSION_MAX_VALUES do return {}, false

	EMPTY :: Session{focused = -1, maximized = -1} // if the file leaves them out
	s = EMPTY
	if safejson.unmarshal(string(data), &s, allocator) != .None {
		s = EMPTY
		session_read_fields(&s, string(data), allocator) or_return
	}
	session_sanitize(&s)
	return s, true
}


// Reads what can be read of a session that can't be as a whole: a field, or a
// pane, at a time. A pane that can't be is dropped, its place in the list kept
// for the layout's indices; the layout and the panes go together
@(private = "file")
session_read_fields :: proc(s: ^Session, text: string, allocator: mem.Allocator) -> (ok: bool) {
	unread := safejson.unmarshal_fields(text, s, allocator) or_return

	if slice.contains(unread, "panes") {
		value, _ := safejson.member(text, "panes")
		panes := make([dynamic]Session_Pane, allocator)
		it := safejson.items(value)
		for _, pane in safejson.next(&it) {
			sp: Session_Pane
			if safejson.unmarshal(pane, &sp, allocator) != .None {
				sp = {dropped = true}
			}
			append(&panes, sp)
		}
		s.panes = panes[:]
	}
	if slice.contains(unread, "layout") {
		s.panes = nil
		s.layout = nil
	}

	s.unread = make([]string, len(unread), allocator)
	for name, i in unread do s.unread[i] = strings.clone(name, allocator)
	return true
}


// Restores a state into the project just opened: the sidebar and the tree's
// folders, the window's size if `window`, and the panes where they were
session_restore :: proc(s: Session, window: bool) {
	g.sidebar_visible = s.sidebar
	set_string(&g.git.draft, s.message)
	workspace_expand(&g.workspace, session_paths(s.expanded))
	if window {
		restore_window(s.window.w, s.window.h, s.window.maximized)
	}

	// The panes, and where they were
	saved := slice.clone(s.panes, context.temp_allocator)
	for &sp in saved do sp.file = project_abs(sp.file)
	panes := restore_panes(saved)

	placed := make(map[^Pane]bool, context.temp_allocator)
	if len(s.layout) == 1 {
		g.panes.root = restore_tile(s.layout[0], panes, &placed, nil)
	}

	maximized := pane_at(panes, s.maximized)
	if maximized != nil && pane_shown(maximized) {
		g.panes.maximized = maximized
	}

	focused := pane_at(panes, s.focused)
	if focused != nil && pane_shown(focused) {
		pane_focus(focused)
	} else {
		panes_focus_any()
	}
}


// Sizes the window (in the layout's units), no larger than the display it
// opens on
@(private = "file")
restore_window :: proc(w, h: i32, maximized: bool) {
	window_set_size({w, h})
	if maximized {
		_ = sdl.MaximizeWindow(g.window)
	}
}


// Opens the saved panes: files with their caret, scroll and zoom, terminals
// under their names with their zoom (a persistent one shows its herdr-core
// terminal), the Git pane with its message. A file that is gone, or listed
// twice, and a pane dropped as the file was read, leave a nil
restore_panes :: proc(saved: []Session_Pane) -> []^Pane {
	panes := make([]^Pane, len(saved), context.temp_allocator)

	for sp, i in saved {
		if sp.dropped do continue

		zoom := sp.zoom > 0 ? textedit.zoom_step(sp.zoom) : 0

		// A plugin's pane waits for its plugin (plugin_views_frame)
		if sp.plugin != "" {
			if sp.kind == "" do continue

			v := plugin_view_new(sp.plugin, sp.kind)
			v.state = strings.clone(sp.state)
			v.title = strings.clone(sp.name)
			v.restored = true
			panes[i] = panes_add_plugin(v)
			continue
		}

		if sp.git {
			if git_pane() == nil {
				gv := new(Git_View)
				git_view_init(gv)
				if sp.message != "" do text_area_set(&gv.message, sp.message)
				panes[i] = panes_add_git(gv)
			}
			continue
		}

		// A diff loads once the repository is known
		if area, is_diff := diff_area_named(sp.diff); is_diff {
			dv := new(Diff_View)
			diff_view_open(dv, sp.file, area)
			if id, is_commit := git.oid_from_hex(sp.commit); is_commit {
				diff_view_open_commit(dv, sp.file, id, sp.from)
			}
			dv.zoom = zoom
			panes[i] = panes_add_diff(dv)
			continue
		}

		if sp.file == "" {
			p := panes_add_terminal()
			pane_init_zoom(p, zoom)
			if sp.name != "" {
				p.name = strings.clone(sp.name)
			}

			t := p.content.(^Terminal)
			t.origin = session_origin(sp.origin)
			if sp.herdr != "" {
				persist_restore(t, sp.herdr, sp.herdr_core, sp.herdr_size)
			}
			panes[i] = p
			continue
		}
		if sp.gone do continue

		if is_markdown_path(sp.file) {
			mode := sp.rendered ? mdview.Mode.Rendered : mdview.Mode.Text
			if sp.file in g.md_modes {
				g.md_modes[sp.file] = mode
			} else {
				g.md_modes[strings.clone(sp.file)] = mode
			}
		}

		p := pane_for_file(sp.file)
		if slice.contains(panes, p) do continue

		// The zoom first (the scroll position is in its line heights), then the
		// caret and scroll once the text is there
		if e, is_editor := p.content.(^Editor); is_editor {
			pane_init_zoom(p, zoom)

			view := Restored_View{sp.caret, sp.scroll_y, sp.scroll_x}
			editor_when_ready(e, {restore = view})
		}
		panes[i] = p
	}

	return panes
}


// Rebuilds a saved tile of the split tree, without the leaves whose pane
// couldn't open. A pane is placed once; a second leaf for it is dropped too
@(private = "file")
restore_tile :: proc(
	st: Session_Tile,
	panes: []^Pane,
	placed: ^map[^Pane]bool,
	parent: ^Tile,
) -> ^Tile {
	// A leaf
	if st.pane >= 0 {
		p := pane_at(panes, st.pane)
		if p == nil || p in placed {
			return nil
		}

		placed[p] = true
		t := new(Tile)
		t^ = {pane = p, parent = parent}
		return t
	}

	// A split, unless it lost a side
	if len(st.children) != 2 do return nil

	t := new(Tile)
	t^ = {
		axis   = st.row ? .Row : .Column,
		ratio  = clamp(st.ratio, 0.05, 0.95),
		parent = parent,
	}
	a := restore_tile(st.children[0], panes, placed, t)
	b := restore_tile(st.children[1], panes, placed, t)
	if a != nil && b != nil {
		t.children = {a, b}
		return t
	}

	free(t)
	only := a != nil ? a : b
	if only != nil {
		only.parent = parent
	}
	return only
}


@(private = "file")
pane_at :: proc(panes: []^Pane, i: int) -> ^Pane {
	if i < 0 || i >= len(panes) {
		return nil
	}
	return panes[i]
}


// --- Reading a session as untrusted ------------------------------------------------

// A session file past these is refused
SESSION_MAX_BYTES   :: 1024 * 1024
SESSION_MAX_DEPTH   :: 128 // arrays and objects within each other (the split tree's)
SESSION_MAX_OBJECTS :: 1024 // panes, the split tree's tiles, the window
SESSION_MAX_VALUES  :: 32 * 1024 // keys and values, arrays and objects

// What a session keeps, at most: further panes and open folders are dropped,
// longer names and the Git pane's message cut, a longer plugin state dropped
SESSION_PANES_MAX   :: 128
SESSION_FOLDERS_MAX :: 4096
SESSION_NAME_MAX    :: 256
SESSION_MESSAGE_MAX :: 64 * 1024
SESSION_ID_MAX      :: 128 // a herdr-core core's id
SESSION_WINDOW_MAX  :: 32767


// How reading a file that may be too large went
Bounded_Read :: enum {
	None,
	Missing,
	Too_Large,
	Failed, // held by another program, or the system won't say
}


// Reads a project's session.json (temp). One another program holds is tried
// again a few times
session_read :: proc(path: string) -> (data: []u8, err: Bounded_Read) {
	for _ in 0 ..< FILE_READ_TRIES {
		data, err = read_bounded(path, SESSION_MAX_BYTES)
		if err != .Failed do return
		time.sleep(FILE_READ_WAIT)
	}
	return
}


// Reads a file of at most `most` bytes, and no further than a byte more (temp)
read_bounded :: proc(path: string, most: int) -> (data: []u8, err: Bounded_Read) {
	f, open_err := os.open(longpath.utf8(path))
	if open_err != nil {
		_, stamp_err := file_stamp(path)
		return nil, stamp_err == .Missing ? .Missing : .Failed
	}
	defer os.close(f)

	buf := make([]u8, most + 1, context.temp_allocator)
	n := 0
	for n < len(buf) {
		got, read_err := os.read(f, buf[n:])
		n += got
		if read_err == io.Error.EOF || (read_err == nil && got == 0) {
			break
		}
		if read_err != nil do return nil, .Failed
	}
	if n > most do return nil, .Too_Large
	return buf[:n], .None
}


// Keeps a session read from a file to what typo could have written: counts
// and lengths within bounds, numbers finite, no path typo doesn't write
// (looking at it may connect to another machine), each herdr-core terminal
// named once. Before anything looks at its paths (session_mark_gone)
@(private = "file")
session_sanitize :: proc(s: ^Session) {
	s.window.w = clamp(s.window.w, 0, SESSION_WINDOW_MAX)
	s.window.h = clamp(s.window.h, 0, SESSION_WINDOW_MAX)
	s.expanded = local_paths(s.expanded[:min(len(s.expanded), SESSION_FOLDERS_MAX)])
	s.recent_files = local_paths(s.recent_files[:min(len(s.recent_files), RECENT_MAX_FILES)])
	for &tile in s.layout do tile_sanitize(&tile)

	s.message = cut_text(s.message, SESSION_MESSAGE_MAX)
	s.panes = s.panes[:min(len(s.panes), SESSION_PANES_MAX)]
	for &sp, i in s.panes {
		pane_sanitize(&sp)

		// A terminal named twice would show in two panes, and closing one ends it
		if sp.herdr == "" do continue
		for earlier in s.panes[:i] {
			if earlier.herdr == sp.herdr && !earlier.dropped {
				sp.dropped = true
			}
		}
	}
}


// Whose a terminal from a session is: any origin named is an agent's, as typo
// writes no other
@(private)
session_origin :: proc(name: string) -> Control_Origin {
	return name == "" ? .Terminal : .Agent
}


@(private = "file")
pane_sanitize :: proc(sp: ^Session_Pane) {
	sp.name = cut_text(sp.name, SESSION_NAME_MAX)
	sp.plugin = cut_text(sp.plugin, SESSION_NAME_MAX)
	sp.kind = cut_text(sp.kind, SESSION_NAME_MAX)
	sp.message = cut_text(sp.message, SESSION_MESSAGE_MAX)
	if len(sp.state) > PLUGIN_STATE_MAX do sp.state = ""

	sp.caret = max(sp.caret, 0)
	sp.scroll_y = finite_scroll(sp.scroll_y)
	sp.scroll_x = f32(finite_scroll(f64(sp.scroll_x)))

	// A file named as typo never names one (it may be on another machine), or
	// a terminal on another machine or named past what herdr-core gives: not
	// restored
	if foreign_path(sp.file) || foreign_path(sp.from) {
		sp.dropped = true
	}
	if sp.herdr != "" {
		named := herdr.local_address(sp.herdr) && len(sp.herdr_core) <= SESSION_ID_MAX
		if !named do sp.dropped = true
	}
}


// A split's ratio, finite; restore_tile clamps it
@(private = "file")
tile_sanitize :: proc(t: ^Session_Tile) {
	if math.is_nan(t.ratio) || math.is_inf(t.ratio) {
		t.ratio = 0.5
	}
	for &child in t.children do tile_sanitize(&child)
}


// The paths typo could have written, in place (foreign_path)
@(private = "file")
local_paths :: proc(paths: []string) -> []string {
	n := 0
	for path in paths {
		if foreign_path(path) do continue

		paths[n] = path
		n += 1
	}
	return paths[:n]
}


// Whether a path from a project's file is one typo never writes there: on Windows,
// any starting with a separator (\\server\share, \\?\UNC, \??\UNC, \\.\pipe,
// \x), as typo writes them relative to the project or with a drive (X:\).
// Opening such a path, or only asking whether it is there, may connect to
// another machine. A project on a share keeps its files' paths relative to it.
// Nor what content may not name (localpath.resolve): a device's name (CON,
// com1.txt), a drive's own current folder (C:x), characters no file has
@(private)
foreign_path :: proc(path: string) -> bool {
	when ODIN_OS == .Windows {
		if path == "" do return false
		if is_separator(path[0]) do return true

		// Any drive does as the base: only a relative path is joined to it
		_, local := localpath.resolve(`C:\`, path)
		return !local
	} else {
		return false
	}
}


// `text` cut to at most `limit` bytes, not inside a character
@(private)
cut_text :: proc(text: string, limit: int) -> string {
	if len(text) <= limit do return text

	end := limit
	for end > 0 && !utf8.rune_start(text[end]) {
		end -= 1
	}
	return text[:end]
}


// A scroll position: finite and not negative, else the top
@(private = "file")
finite_scroll :: proc(x: f64) -> f64 {
	if math.is_nan(x) || math.is_inf(x) || x < 0 {
		return 0
	}
	return x
}


// --- state.json --------------------------------------------------------------------

// Reads state.json at startup, before the first project opens; without one,
// takes over an older typo's session.json
state_init :: proc() {
	if virtual.arena_init_growing(&state.arena) != nil do return
	arena := virtual.arena_allocator(&state.arena)
	state.imported = make([dynamic]Imported_Project, arena)
	if g.settings.path == "" do return

	// state.json
	path := state_file("state.json")
	data, err := read_file_waiting(path, context.temp_allocator)
	switch err {
	case .None:
		state_load(path, string(data), arena)
		return
	case .Busy, .Failed:
		state.unread = true
		log_text(fmt.tprintf("%s couldn't be read; this window doesn't write it", path))
		return
	case .Missing:
	}

	// An older typo's session.json
	old, old_err := os.read_entire_file(state_file("session.json"), context.temp_allocator)
	if old_err != nil do return

	legacy: Legacy_Session
	session, ok := session_parse(old, arena)
	if !ok || safejson.unmarshal(string(old), &legacy, arena) != .None {
		return
	}
	state_import(legacy, session)
}


// Takes in what state.json says. What can't be read of it (it isn't JSON, or
// has a newer typo's field of another type) is left out, the file as it was
// kept beside it, as this typo's next write leaves that out too
@(private = "file")
state_load :: proc(path, text: string, arena: mem.Allocator) {
	saved: App_State
	unread, ok := safejson.unmarshal_fields(text, &saved, arena)
	if (!ok || len(unread) > 0) && strings.trim_space(text) != "" {
		fields := strings.join(unread, ", ", context.temp_allocator)
		what := ok ? fields : "all of it"
		aside := strings.concatenate({path, KEPT_ASIDE})
		log_text(fmt.tprintf("%s: can't read %s; kept as %s", path, what, aside))
		config_post(Config_Write{path = aside, text = strings.clone(text)})
	}
	if ok do config_post(Config_State_Read{strings.clone(path), strings.clone(text)})

	state.project = strings.clone(saved.project)
	append(&state.imported, ..saved.imported)
	g.sidebar_size.width = saved.sidebar_width

	// Folders still there (read once, at startup, as settings.toml); the others
	// go with the next write
	for root in saved.recent {
		if os.is_dir(root) {
			append(&state.recent, strings.clone(root))
		} else {
			state_change(.recent, .Gone, root)
		}
	}

	// Commands this typo still has; plugins' as they were, as a plugin may be
	// gone for a while
	for key in saved.commands {
		cmd, known := command_from_key(key)
		if known do append(&state.commands, cmd)
	}
	for key in saved.plugin_commands {
		append(&state.plugin_commands, strings.clone(key))
	}
}


// state.json's path (temp), for the config thread's marks (restore_mark.odin):
// "" when this window doesn't write it
state_marks_file :: proc() -> string {
	if g.settings.path == "" || g.perf != nil || state.unread {
		return ""
	}
	return state_file("state.json")
}


// A file beside settings.toml (temp)
@(private = "file")
state_file :: proc(name: string) -> string {
	dir := filepath.dir(g.settings.path)
	return filepath.join({dir, name}, context.temp_allocator) or_else ""
}


// Takes over an older typo's session: its folder is the project to reopen,
// with its panes, and each folder keeps its recent files
@(private = "file")
state_import :: proc(legacy: Legacy_Session, session: Session) {
	session := session
	session_mark_gone(&session, legacy.root)
	if legacy.root != "" {
		state.project = strings.clone(legacy.root)
		append(&state.imported, Imported_Project{legacy.root, session})
	}

	for folder in legacy.recent {
		found := false
		for &imported in state.imported {
			if !same_path(imported.root, folder.root) do continue

			imported.session.recent_files = folder.files
			found = true
		}
		if !found {
			s := Session {
				sidebar      = true,
				focused      = -1,
				maximized    = -1,
				recent_files = folder.files,
			}
			append(&state.imported, Imported_Project{folder.root, s})
		}
	}
	state_change_value(.project, state.project)
	state_change_value(.imported, state.imported[:])
}


// The project to reopen when typo starts with no arguments, or ""
state_last_project :: proc() -> string {
	return state.project
}


// The projects opened, most recent first
state_recent_projects :: proc() -> []string {
	return state.recent[:]
}


// A project opened: first among the recent ones, which state.json keeps
state_project_opened :: proc(root: string) {
	for r, i in state.recent {
		if same_path(r, root) {
			delete(r)
			ordered_remove(&state.recent, i)
			break
		}
	}
	inject_at(&state.recent, 0, strings.clone(root))
	for len(state.recent) > RECENT_PROJECTS_MAX {
		delete(pop(&state.recent))
	}
	state_change(.recent, .First, root)
	state_save()
}


// The commands run from the palette, most recent first
state_recent_commands :: proc() -> []Command {
	return state.commands[:]
}


// A command run from the palette: first among the recent ones, which
// state.json keeps
state_command_run :: proc(cmd: Command) {
	for c, i in state.commands {
		if c == cmd {
			ordered_remove(&state.commands, i)
			break
		}
	}
	inject_at(&state.commands, 0, cmd)
	if len(state.commands) > RECENT_COMMANDS_MAX {
		resize(&state.commands, RECENT_COMMANDS_MAX)
	}
	state_change(.commands, .First, COMMANDS[cmd].key)
	state_save()
}


// The plugins' commands run from the palette, most recent first, as
// "<plugin>/<id>"
state_recent_plugin_commands :: proc() -> []string {
	return state.plugin_commands[:]
}


// A plugin's command run from the palette: first among the recent ones
state_plugin_command_run :: proc(key: string) {
	for k, i in state.plugin_commands {
		if k == key {
			delete(k)
			ordered_remove(&state.plugin_commands, i)
			break
		}
	}
	inject_at(&state.plugin_commands, 0, strings.clone(key))
	for len(state.plugin_commands) > RECENT_COMMANDS_MAX {
		delete(pop(&state.plugin_commands))
	}
	state_change(.plugin_commands, .First, key)
	state_save()
}


// What an older typo kept for a project, taken (once)
state_take_imported :: proc(root: string) -> (s: Session, ok: bool) {
	for imported, i in state.imported {
		if same_path(imported.root, root) {
			ordered_remove(&state.imported, i)
			state_change(.imported, .Gone, root) // written once its own session is
			return imported.session, true
		}
	}
	return
}


// The project to reopen: the last one a window showed
@(private = "file")
state_set_project :: proc(root: string) {
	set_string(&state.project, root)
	state_change_value(.project, root)
	state_save()
}


// The sidebar's width changed: state.json keeps it
state_save_sidebar :: proc() {
	state_change_value(.sidebar_width, g.sidebar_size.width)
	state_save()
}


// Notes a change for state.json, written by the next state_save
@(private = "file")
state_change :: proc(field: State_Field, what: State_Change_Kind, text: string) {
	if g.settings.path == "" || state.unread {
		return
	}
	append(&state.changes, State_Change{field, what, strings.clone(text)})
}


// Notes a field of state.json set whole
@(private = "file")
state_change_value :: proc(field: State_Field, value: any) {
	data, err := json.marshal(value, {}, context.temp_allocator)
	if err == nil do state_change(field, .Set, string(data))
}


// Makes the changes noted in state.json (on the config thread, in the file as
// it is then: state_file.odin)
@(private = "file")
state_save :: proc() {
	if len(state.changes) == 0 do return

	path := strings.clone(state_file("state.json"))
	config_post(Config_State{path, state.changes})
	state.changes = {}
}


state_destroy :: proc() {
	delete(state.project)
	delete(state.imported)
	for root in state.recent do delete(root)
	delete(state.recent)
	delete(state.commands)
	for key in state.plugin_commands do delete(key)
	delete(state.plugin_commands)
	state_changes_delete(state.changes)
	virtual.arena_destroy(&state.arena)
	state = {}
}
