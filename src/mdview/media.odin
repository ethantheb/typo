package mdview

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:unicode"
import "core:unicode/utf8"

import "../buffer"
import "../localpath"
import "../markdown"
import sdl "../../vendor/sdl3"
import "../gfx"
import stbi "vendor:stb/image"
import "../textedit"
import "../uitime"

// Links and images in the rendered Markdown view. Ctrl+click opens web links in
// the browser and file links (relative to the document, or wikilinks found in
// the workspace) in the editor, at the heading a "#..." names, and footnote
// references at their definition. Local images (and ![[embeds]] of them) are
// decoded by a few media threads and uploaded as textures; until then, and for
// remote ones, a placeholder shows. Whether a linked file is there is looked up
// on the media threads too, and so is the workspace's index searched. A path
// the document names is looked at only if it is a local file's (local_path):
// never another machine's or a device, nor through a link to one (may_look)


// --- Images ------------------------------------------------------------------------

// Larger images are scaled down to this size when decoded
@(private)
IMAGE_MAX :: 2048

// Unused image textures are dropped after this many frames
@(private)
IMAGE_EVICT_FRAMES :: 600

// Threads decoding images and looking up linked files
@(private)
MEDIA_THREADS :: 4

// The image path of an embed whose file is being looked up: loading, with no
// file read, until the lookup lands
@(private)
LOOKING_UP :: "\x00looking up"


@(private)
Image_State :: enum u8 {
	Loading,
	Ready,
	Failed, // missing, unreadable, remote, or not a local file's path
}

@(private)
Image :: struct {
	state:     Image_State,
	texture:   ^sdl.Texture,
	w, h:      int, // also while loading again, if it was decoded before
	last_used: u64,
	job:       ^Image_Job,
}

// Shared with a decoding thread until `done`. Its memory is from the heap
// allocator, whichever thread frees it
@(private = "file")
Image_Job :: struct {
	path:   string,
	base:   string, // the folder of the document it was asked for (may_look)
	done:   bool, // atomic
	pixels: []u8, // RGBA
	w, h:   int,
}


@(private = "file")
images: map[string]^Image // by full path

// The size of each image decoded so far, so one whose texture was dropped is
// laid out at its size while it loads again
@(private = "file")
image_sizes: map[string][2]int

@(private = "file")
workers: thread.Pool

@(private = "file")
workers_running: bool

// Counts changes to what layouts show that don't come from the document: an
// image loaded, a wikilink's target found. Line layouts are made again when it
// moves (begin_caches)
@(private)
media_generation: u64

// Called on a media thread with each path: before anything looks at it
// (.Asked; false keeps it from doing so), then before the file itself is read
// or looked up, past the links on its way (.Read). Tests record them: nothing
// else is looked at
@(private)
disk_hook: proc(path: string, step: Disk_Step) -> bool

@(private)
Disk_Step :: enum u8 {
	Asked,
	Read,
}

// The UI thread's share of the media's work (perf)
@(thread_local)
media_ui: uitime.Share


// The image at `path` (a full path or a URL; "" for none), loading it if it's
// new, as asked for by a document in the folder `base` ("" checks the links
// on the whole of its way)
@(private)
get_image :: proc(path: string, base := "") -> ^Image {
	if img, ok := images[path]; ok {
		img.last_used = env.input().frame
		return img
	}

	img := new(Image)
	img.last_used = env.input().frame
	images[strings.clone(path)] = img
	switch {
	case path == LOOKING_UP:
		return img
	case path == "" || has_scheme(path):
		img.state = .Failed
		return img
	}
	if size, ok := image_sizes[path]; ok {
		img.w, img.h = size.x, size.y
	}

	// Decode it on a media thread
	workers_start()
	job := new(Image_Job, runtime.heap_allocator())
	job.path = strings.clone(path, runtime.heap_allocator())
	job.base = strings.clone(base, runtime.heap_allocator())
	img.job = job
	thread.pool_add_task(&workers, runtime.heap_allocator(), decode_image, job)

	return img
}


@(private = "file")
workers_start :: proc() {
	if workers_running do return

	thread.pool_init(&workers, runtime.heap_allocator(), MEDIA_THREADS)
	thread.pool_start(&workers)
	workers_running = true
}


@(private = "file")
decode_image :: proc(task: thread.Task) {
	job := (^Image_Job)(task.data)
	defer {
		free_all(context.temp_allocator)
		sync.atomic_store(&job.done, true)
		if env.wake != nil do env.wake(nil)
	}

	// Read and decode the file
	if !may_look(job.base, job.path) do return
	data, err := os.read_entire_file(job.path, runtime.heap_allocator())
	if err != nil do return
	defer delete(data, runtime.heap_allocator())

	w, h, channels: i32
	pixels := stbi.load_from_memory(raw_data(data), i32(len(data)), &w, &h, &channels, 4)
	if pixels == nil do return
	defer stbi.image_free(pixels)

	// Keep its pixels, scaled down if it's too large
	ow, oh := int(w), int(h)
	if ow > IMAGE_MAX || oh > IMAGE_MAX {
		f := f32(IMAGE_MAX) / f32(max(ow, oh))
		ow, oh = max(int(f32(ow) * f), 1), max(int(f32(oh) * f), 1)
		job.pixels = make([]u8, ow * oh * 4, runtime.heap_allocator())
		stbi.resize_uint8(pixels, w, h, 0, raw_data(job.pixels), i32(ow), i32(oh), 0, 4)
	} else {
		job.pixels = make([]u8, ow * oh * 4, runtime.heap_allocator())
		copy(job.pixels, pixels[:ow * oh * 4])
	}
	job.w, job.h = ow, oh
}


// Whether a media thread may read or look at a path a document named: the
// tests' hook lets it, and every link on its way below the document's folder
// leads to this computer (localpath.links_stay_local), as a symbolic link in
// a project may lead to a share. Reads the file system
@(private = "file")
may_look :: proc(base, path: string) -> bool {
	if disk_hook != nil && !disk_hook(path, .Asked) {
		return false
	}
	if !localpath.links_stay_local(base, path) do return false
	return disk_hook == nil || disk_hook(path, .Read)
}


// Takes what the media threads finished, once a frame before the views'
// frames (so every view lays out with the same answers): decoded images
// become textures, looked up files answer wikilinks and clicks. Also follows
// the workspace's index, which wikilinks are found in, and forgets targets no
// layout asks for
media_frame :: proc() {
	uitime.timed(&media_ui)

	if images_poll() do media_generation += 1
	lookups_poll()
	wiki_follow_index()
	wiki_evict(env.input().frame)
}


// Uploads decoded images and drops unused ones. Returns true if any finished
// loading (their layouts change)
@(private = "file")
images_poll :: proc() -> bool {
	changed := false
	if workers_running {
		for _ in thread.pool_pop_done(&workers) {}
	}

	stale := make([dynamic]string, context.temp_allocator)
	for path, img in images {
		// A decoded image becomes a texture
		if job := img.job; job != nil && sync.atomic_load(&job.done) {
			img.state = .Failed
			img.w, img.h = 0, 0
			if job.pixels != nil && gfx.renderer != nil {
				upload_image(path, img, job)
			}
			free_job(job)
			img.job = nil
			changed = true
		}

		unused := img.job == nil && env.input().frame - img.last_used > IMAGE_EVICT_FRAMES
		if unused do append(&stale, path)
	}

	// Drop the unused ones
	for path in stale do drop_image(path)

	return changed
}


// Drops every image's texture: after the renderer's device was reset (their
// contents are gone) or before the renderer is replaced. Each is decoded again
// when next drawn, laid out at its size meanwhile; one still decoding is
// uploaded to the renderer of then
images_release :: proc() {
	stale := make([dynamic]string, context.temp_allocator)
	for path, img in images {
		if img.job == nil do append(&stale, path)
	}
	for path in stale do drop_image(path)
}


@(private = "file")
drop_image :: proc(path: string) {
	img := images[path]
	key, _ := delete_key(&images, path)
	if img.texture != nil do sdl.DestroyTexture(img.texture)
	free(img)
	delete(key)
}


// Makes a decoded image's texture. Without one the image stays Failed
@(private = "file")
upload_image :: proc(path: string, img: ^Image, job: ^Image_Job) {
	img.texture = sdl.CreateTexture(gfx.renderer, .RGBA32, .STATIC, i32(job.w), i32(job.h))
	if img.texture == nil do return

	_ = sdl.UpdateTexture(img.texture, nil, raw_data(job.pixels), i32(job.w * 4))
	_ = sdl.SetTextureBlendMode(img.texture, {.BLEND})
	img.w, img.h = job.w, job.h
	img.state = .Ready

	if path not_in image_sizes {
		image_sizes[strings.clone(path)] = {job.w, job.h}
	}
}


@(private = "file")
free_job :: proc(job: ^Image_Job) {
	delete(job.pixels, runtime.heap_allocator())
	delete(job.path, runtime.heap_allocator())
	delete(job.base, runtime.heap_allocator())
	free(job, runtime.heap_allocator())
}


// Stops the media threads and frees images, lookups and wikilink targets
images_destroy :: proc() {
	if workers_running {
		thread.pool_join(&workers)
		thread.pool_destroy(&workers)
		workers_running = false
	}

	// Images
	for path, img in images {
		if img.job != nil do free_job(img.job)
		if img.texture != nil do sdl.DestroyTexture(img.texture)
		free(img)
		delete(path)
	}
	delete(images)
	images = nil

	for path in image_sizes do delete(path)
	delete(image_sizes)
	image_sizes = nil

	// Lookups, wikilink targets and a click waiting on one
	for job in lookups do lookup_free(job)
	delete(lookups)
	lookups = nil

	for key, entry in wiki_entries {
		delete(key)
		delete(entry.path)
	}
	delete(wiki_entries)
	wiki_entries = nil
	wiki_index = 0

	pending_drop()
}


// An image destination as a full path, the URL itself, or "" when it isn't a
// local file's path (nothing is read for it)
@(private)
image_path :: proc(e: ^View, dest: string) -> string {
	if has_scheme(dest) do return dest

	path := dest
	if q := strings.index_any(path, "#?"); q >= 0 {
		path = path[:q]
	}
	full, local := local_path(e, percent_decode(path))
	return local ? full : ""
}


// A path the document names as a full path, relative to its folder (temp), if
// it is a local file's or on the share the document is on (localpath.resolve).
// Nothing looks at any other: looking at another machine's path signs in there
// with the user's credentials, and may hold up the thread for a long while
@(private)
local_path :: proc(e: ^View, path: string) -> (full: string, ok: bool) {
	return localpath.resolve(doc_folder(e), path)
}


// The folder of the view's document, which paths in it are relative to
@(private)
doc_folder :: proc(e: ^View) -> string {
	return filepath.dir(e.path)
}


// --- Links -------------------------------------------------------------------------

// The link whose text is under a point: its destination
@(private)
link_at :: proc(e: ^View, x, y: f32) -> (target: string, wiki, ok: bool) {
	line, ly := line_at_y(e, y) or_return
	L := line_layout(e, line)
	lx := x - e.view.x - e.mdv.col_x
	start := buffer.line_start(&e.buf, line)

	// The link text run under the point
	hit := -1
	for run in L.runs {
		if run.kind != .Text || run.style & {.Underline, .Super} == {} {
			continue
		}

		r := L.rows[run.row]
		if lx >= run.x && lx <= run.x + run.w && ly >= r.y && ly <= r.y + r.h {
			hit = start + int(run.lo)
			break
		}
	}
	b := hit >= 0 ? block_at(e, line) : nil
	if b == nil do return

	// The link span it is in
	for s in b.spans {
		#partial switch s.kind {
		case .Link, .Image, .Autolink, .Url, .Wikilink, .Footnote_Ref:
		case: continue
		}

		lo := markdown.block_to_doc(&b.bt, int(s.open_hi))
		hi := markdown.block_to_doc(&b.bt, int(s.close_lo))
		if hit < lo || hit > hi {
			continue
		}

		// Its destination
		url := b.bt.text[s.url[0]:s.url[1]]
		#partial switch s.kind {
		case .Link, .Image:
			if s.reference {
				url = markdown.reference_destination(e.md, &e.buf, url) or_return
			}
			if !s.embed do url = markdown.unescape(url)

		case .Url:
			switch {
			case strings.has_prefix(url, "www."):
				url = strings.concatenate({"https://", url}, context.temp_allocator)
			case !has_scheme(url):
				url = strings.concatenate({"mailto:", url}, context.temp_allocator)
			}

		case .Autolink:
			if !has_scheme(url) {
				url = strings.concatenate({"mailto:", url}, context.temp_allocator)
			}

		case .Footnote_Ref:
			label := b.bt.text[s.open_hi:s.close_lo]
			url = strings.concatenate({"#^", label}, context.temp_allocator)
		}

		return url, s.kind == .Wikilink || s.embed, true
	}
	return
}


// Whether the pointer is over something a click acts on: a task box, or a link
// with Ctrl held
@(private)
pointer_target :: proc(e: ^View) -> bool {
	input := env.input()
	p := input.mouse_pos
	if _, _, ok := checkbox_at(e, p.x, p.y); ok {
		return true
	}
	if input.mods & sdl.KMOD_CTRL == {} do return false

	_, _, ok := link_at(e, p.x, p.y)
	return ok
}


// Whether a link destination starts with a URL scheme ("https:", "mailto:").
// One letter before ':' is a Windows drive
@(private = "file")
has_scheme :: proc(s: string) -> bool {
	colon := strings.index_byte(s, ':')
	if colon < 2 do return false

	for c in transmute([]u8)s[:colon] {
		if !is_scheme_char(c) do return false
	}
	return true
}


// http:, https: or mailto:, the links opened without asking
@(private = "file")
is_web_or_mail :: proc(s: string) -> bool {
	for scheme in ([]string{"http:", "https:", "mailto:"}) {
		if len(s) >= len(scheme) && strings.equal_fold(s[:len(scheme)], scheme) {
			return true
		}
	}
	return false
}


// The path a file: URL names ("file:///C:/a%20b.md" -> "C:/a%20b.md", still
// percent-encoded, as relative links are). Only local files: a host other than
// "localhost" isn't one
@(private = "file")
file_url_path :: proc(s: string) -> (path: string, ok: bool) {
	PREFIX :: "file:"
	if len(s) < len(PREFIX) || !strings.equal_fold(s[:len(PREFIX)], PREFIX) {
		return
	}

	rest := s[len(PREFIX):]
	if strings.has_prefix(rest, "//") {
		rest = rest[2:]
		slash := strings.index_byte(rest, '/')
		if slash < 0 do return
		host := rest[:slash]
		if host != "" && !strings.equal_fold(host, "localhost") {
			return
		}
		rest = rest[slash:]
	}

	if localpath.is_network(rest) do return

	// "/C:/..." is a Windows drive
	when ODIN_OS == .Windows {
		if len(rest) >= 3 && rest[0] == '/' && rest[2] == ':' {
			rest = rest[1:]
		}
	}
	return rest, rest != ""
}


@(private = "file")
is_scheme_char :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') ||
	       (c >= 'A' && c <= 'Z') ||
	       (c >= '0' && c <= '9') ||
	       c == '+' ||
	       c == '.' ||
	       c == '-'
}


// What following a link's destination does
Link_Action :: enum u8 {
	Web,  // the system opens it at once
	File, // typo opens the file, at its heading
	Ask,  // the system opens it once the user agrees
}


// How a link's destination is followed: web and mail addresses open at once;
// a file: link or a path (its "#heading" apart, percent-decoded, temp) opens
// in typo; any other scheme (one the system hands to some program) and paths
// to another machine ask first. Whoever opens the path checks it is a local
// file's (localpath.resolve), and opens nothing if it isn't
link_action :: proc(target: string) -> (action: Link_Action, path, heading: string) {
	path = target
	if has_scheme(target) {
		file, is_file := file_url_path(target)
		switch {
		case is_file:
			path = file
		case is_web_or_mail(target):
			return .Web, "", ""
		case:
			return .Ask, "", ""
		}
	}

	// The file and the heading
	if hash := strings.index_byte(path, '#'); hash >= 0 {
		path, heading = path[:hash], path[hash + 1:]
	}
	path, heading = percent_decode(path), percent_decode(heading)

	if localpath.is_network(path) do return .Ask, "", ""
	return .File, path, heading
}


// Opens a link's destination, at the heading its "#..." names. A file is
// opened once it is found there, looked up on a media thread
@(private)
open_link :: proc(e: ^View, target: string, wiki: bool) {
	// A new click replaces one still waiting on its file
	pending_drop()

	action, path, heading := link_action(target)
	switch action {
	case .Web:
		_ = sdl.OpenURL(strings.clone_to_cstring(target, context.temp_allocator))
		return
	case .Ask:
		env.open_url(target)
		return
	case .File:
	}

	// No path is this document
	if path == "" {
		follow_link(e, e.path, heading)
		return
	}

	// A wikilink's target: where it was found, or once it is
	if wiki {
		found, state := wiki_path(e, path)
		switch state {
		case .Found:
			follow_link(e, found, heading)
		case .Pending:
			pending_open.view = e
			pending_open.wiki = strings.clone(wiki_key(e, path))
			pending_open.heading = strings.clone(heading)
		case .Missing:
		}
		return
	}

	// A path: once it is found to be a file. One that names no file (a
	// device, a drive's own folder) does nothing, as a missing file does; a
	// path to another machine asked first (link_action)
	full, local := local_path(e, path)
	switch {
	case !local:
	case full == e.path:
		follow_link(e, full, heading)
	case:
		pending_open.view = e
		pending_open.job = lookup_start(doc_folder(e), "", {full})
		pending_open.heading = strings.clone(heading)
	}
}


// Opens a file found for a link, or goes to the heading in this document
@(private = "file")
follow_link :: proc(e: ^View, full, heading: string) {
	if full != e.path {
		env.open_file(full, heading)
	} else if heading != "" {
		jump_to_heading(e, heading)
	}
}


// Puts the caret on the first heading whose text matches `name`, compared as
// slugs ("My Heading" matches "my-heading"), or for "^label" on the footnote
// definition with that label
jump_to_heading :: proc(e: ^View, name: string) {
	if e.md == nil do return

	textedit.take_changes(e)
	markdown.doc_update(e.md, &e.buf, max(int), 0)

	// A footnote definition
	if strings.has_prefix(name, "^") {
		labels := markdown.doc_labels(e.md, &e.buf)
		if line, ok := labels[markdown.label_hash(name[1:], true)]; ok {
			at := buffer.line_start(&e.buf, line)
			textedit.set_single_selection(e, {at, at, -1})
			e.mdv.caretless = false
			e.reveal = true
		}
		return
	}

	// A heading
	want := heading_slug(name)
	for l, i in e.md.lines {
		line := i
		text: string
		#partial switch l.kind {
		case .Atx_Heading:
			t, _ := textedit.line_text(e, i)
			d := markdown.line_detail(e.md, i, t)
			text_end := d.close != {} ? int(d.close[0]) : len(t)
			text = t[d.open[1]:text_end]
		case .Setext_Underline:
			line = i - 1
			text, _ = textedit.line_text(e, line)
		case:
			continue
		}
		if heading_slug(text) != want do continue

		at := buffer.line_start(&e.buf, line)
		textedit.set_single_selection(e, {at, at, -1})
		e.mdv.caretless = false
		e.reveal = true
		return
	}
}


// Letters and digits lowercased, spaces as '-', other punctuation dropped
@(private = "file")
heading_slug :: proc(s: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for r in strings.trim_space(s) {
		switch {
		case unicode.is_letter(r) || unicode.is_digit(r) || r == '_':
			strings.write_rune(&sb, unicode.to_lower(r))
		case r == ' ' || r == '-':
			strings.write_byte(&sb, '-')
		}
	}
	return strings.to_string(sb)
}


// --- Wikilinks ---------------------------------------------------------------------

// Where wikilink and embed targets lead, by the document's folder and the
// target. Once known, an answer is kept, and shown, while it is looked up
// again after the workspace's index changed
@(private)
Wiki_Entry :: struct {
	path:        string, // the file found, "" for none
	known:       bool,
	stale:       bool,   // the index changed since: looked up again
	looking:     bool,   // a lookup is under way
	asked:       u64,    // media_generation when a layout last asked for it
	asked_frame: u64,
}

@(private)
wiki_entries: map[string]Wiki_Entry

// The index's generation the targets were last looked up for
@(private = "file")
wiki_index: u64

// Targets no layout has asked for in this many frames are forgotten
@(private = "file")
WIKI_EVICT_FRAMES :: 600


// What a wikilink's target is found to be
@(private)
Lookup :: enum u8 {
	Found,
	Missing,
	Pending, // being looked up
}


// A wikilink or embed target ("Note", "folder/Note", "pic.png") as a full
// path: "<target>.md", then the target itself, next to the document, else a
// file whose path ends with it in the workspace's index, looked up on a media
// thread (Pending until then; a target not next to the document is Missing
// until the index is built whole, and looked up again then)
@(private)
wiki_path :: proc(e: ^View, target: string) -> (path: string, state: Lookup) {
	key := wiki_key(e, target)
	entry, found := &wiki_entries[key]
	if !found {
		wiki_entries[strings.clone(key)] = {}
		entry = &wiki_entries[key]
	}

	entry.asked = media_generation
	entry.asked_frame = env.input().frame
	if !entry.looking && (!entry.known || entry.stale) {
		wiki_look_up(key, entry)
	}

	switch {
	case !entry.known:
		return "", .Pending
	case entry.path == "":
		return "", .Missing
	}
	return entry.path, .Found
}


// A target's key in wiki_entries (temp): the document's folder, a null, the
// target
@(private = "file")
wiki_key :: proc(e: ^View, target: string) -> string {
	return strings.concatenate({doc_folder(e), "\x00", target}, context.temp_allocator)
}


// Starts looking a target up on a media thread: next to the document, where
// its paths are local files' (localpath.resolve), then in the index once it is
// built whole. With neither to look in, it is Missing for now
@(private = "file")
wiki_look_up :: proc(key: string, entry: ^Wiki_Entry) {
	entry.stale = false

	split := strings.index_byte(key, 0)
	folder, target := key[:split], key[split + 1:]
	md_name := strings.concatenate({target, ".md"}, context.temp_allocator)
	names := []string{md_name, target}

	near := make([dynamic]string, context.temp_allocator)
	for name in names {
		if full, local := localpath.resolve(folder, name); local {
			append(&near, full)
		}
	}

	if lookup_start(folder, key, near[:], names) != nil {
		entry.looking = true
	} else if !entry.known {
		wiki_set(entry, "", shown = false)
	}
}


// A lookup of a target landed. Without the index searched, a target not next
// to the document keeps the answer it had. One looked up meanwhile for a
// newer index is looked up again
@(private = "file")
wiki_landed :: proc(key: string, job: ^Lookup_Job) {
	entry, ok := &wiki_entries[key]
	if !ok do return

	entry.looking = false
	if job.found != "" || job.indexed || !entry.known {
		wiki_set(entry, job.found, shown = true)
	}
	if entry.stale && entry.asked == media_generation {
		wiki_look_up(key, entry)
	}
}


// Sets what a target leads to. Layouts are made again if one shows another
// answer: one asked for it since they were last made again
@(private = "file")
wiki_set :: proc(entry: ^Wiki_Entry, path: string, shown: bool) {
	changed := !entry.known || entry.path != path
	if shown && changed && entry.asked == media_generation {
		media_generation += 1
	}

	if entry.path != path {
		delete(entry.path)
		entry.path = strings.clone(path)
	}
	entry.known = true
}


// When the workspace's index has been built whole again, every target is
// looked up again in it, its answer shown meanwhile: those in view at once,
// the others when next asked for. While it is dropped or being built (files
// changed on disk), answers stand
@(private = "file")
wiki_follow_index :: proc() {
	generation := env.index_generation()
	if generation == wiki_index do return

	wiki_index = generation
	if len(wiki_entries) == 0 do return

	if _, built := env.index_hold(); !built {
		env.ensure_index()
		return
	}
	env.index_release()

	for key, &entry in wiki_entries {
		entry.stale = true
		if !entry.looking && entry.asked == media_generation {
			wiki_look_up(key, &entry)
		}
	}
}


// Forgets targets no layout asked for since they were last made again, nor
// for a while: typing in "![[...]]" asks for a target per keystroke
@(private)
wiki_evict :: proc(frame: u64) {
	if frame % 64 != 0 || len(wiki_entries) == 0 {
		return
	}

	unused := make([dynamic]string, context.temp_allocator)
	for key, entry in wiki_entries {
		in_use := entry.looking || entry.asked == media_generation || key == pending_open.wiki
		if in_use || frame - entry.asked_frame < WIKI_EVICT_FRAMES {
			continue
		}
		append(&unused, key)
	}

	for key in unused {
		entry := wiki_entries[key]
		owned, _ := delete_key(&wiki_entries, key)
		delete(owned)
		delete(entry.path)
	}
}


// --- Looking up files --------------------------------------------------------------

// Which of a few full paths (localpath.resolve's) is a file, else which file
// of the workspace's index ends with one of a few names, looked up on a media
// thread: never on the UI thread, which a slow or offline drive, or a large
// index, would hold up. Its memory is from the heap allocator, whichever
// thread frees it
@(private = "file")
Lookup_Job :: struct {
	base:    string,   // the document's folder (may_look)
	paths:   []string, // looked at in turn
	names:   []string, // ends of paths searched for in the index
	index:   []string, // the index, held while searched (env.index_hold)
	indexed: bool,     // ... whether it was
	key:     string,   // the wikilink target it is for; "" for a link clicked
	found:   string,   // one of paths or the index's, "" for none
	done:    bool,     // atomic
}

// Those under way, taken by lookups_poll as they finish
@(private = "file")
lookups: [dynamic]^Lookup_Job

// A link Ctrl+clicked while its file is looked up: followed once it is found
@(private = "file")
pending_open: struct {
	view:    ^View,
	wiki:    string,      // the wikilink target's key, or
	job:     ^Lookup_Job, // the link's own lookup
	heading: string,
}


// Starts looking up `paths`, then `names` in the index if it is built whole
// (else asking for it to be built); nil when there's neither
@(private = "file")
lookup_start :: proc(base, key: string, paths: []string, names: []string = nil) -> ^Lookup_Job {
	index: []string
	indexed := false
	if len(names) > 0 {
		index, indexed = env.index_hold()
		if !indexed do env.ensure_index()
	}
	if len(paths) == 0 && !indexed {
		return nil
	}

	// The job and its strings, on the heap
	heap := runtime.heap_allocator()
	job := new(Lookup_Job, heap)
	job.base = strings.clone(base, heap)
	job.paths = make([]string, len(paths), heap)
	for path, i in paths do job.paths[i] = strings.clone(path, heap)
	if indexed {
		job.names = make([]string, len(names), heap)
		for name, i in names do job.names[i] = strings.clone(name, heap)
	}
	job.index = index
	job.indexed = indexed
	job.key = strings.clone(key, heap)

	workers_start()
	append(&lookups, job)
	thread.pool_add_task(&workers, heap, look_up, job)
	return job
}


@(private = "file")
look_up :: proc(task: thread.Task) {
	job := (^Lookup_Job)(task.data)
	defer {
		free_all(context.temp_allocator)
		sync.atomic_store(&job.done, true)
		if env.wake != nil do env.wake(nil)
	}

	for path in job.paths {
		if may_look(job.base, path) && os.is_file(path) {
			job.found = path
			return
		}
	}

	if !job.indexed do return
	found := index_find(job.index, job.names)
	if found != "" && may_look(job.base, found) {
		job.found = found
	}
}


// A file of the index whose path ends with one of the names (as a folder's
// "sub/Note.md" or "sub\note.md"), the first name first; "" for none
@(private = "file")
index_find :: proc(files, names: []string) -> string {
	for name in names {
		for f in files {
			if len(f) <= len(name) do continue

			tail := len(f) - len(name)
			if is_separator(f[tail - 1]) && same_name(f[tail:], name) {
				return f
			}
		}
	}
	return ""
}


// Whether two names are the same, case aside, whichever separators they have
@(private = "file")
same_name :: proc(a, b: string) -> bool {
	i, k := 0, 0
	for i < len(a) && k < len(b) {
		ra, wa := utf8.decode_rune_in_string(a[i:])
		rb, wb := utf8.decode_rune_in_string(b[k:])
		i += wa
		k += wb

		both_separators := (ra == '/' || ra == '\\') && (rb == '/' || rb == '\\')
		if ra == rb || both_separators {
			continue
		}
		if unicode.to_lower(ra) != unicode.to_lower(rb) do return false
	}
	return i == len(a) && k == len(b)
}


// Hands finished lookups to their wikilink targets and a click waiting on them
@(private = "file")
lookups_poll :: proc() {
	for i := len(lookups) - 1; i >= 0; i -= 1 {
		job := lookups[i]
		if !sync.atomic_load(&job.done) do continue

		unordered_remove(&lookups, i)
		if job.key != "" do wiki_landed(job.key, job)
		pending_landed(job)
		lookup_free(job)
	}
}


// Whether a lookup is under way
@(private)
looking_up :: proc() -> bool {
	return len(lookups) > 0
}


// Follows the click waiting on a lookup that landed, if the file is there
@(private = "file")
pending_landed :: proc(job: ^Lookup_Job) {
	p := &pending_open
	path: string
	switch {
	case p.view == nil:
		return
	case p.job == job:
		path = job.found
	case p.wiki != "" && p.wiki == job.key:
		path = wiki_entries[p.wiki].path
	case:
		return
	}

	if path != "" do follow_link(p.view, path, p.heading)
	pending_drop()
}


// Drops the click waiting on a lookup, if any
@(private = "file")
pending_drop :: proc() {
	delete(pending_open.wiki)
	delete(pending_open.heading)
	pending_open = {}
}


// A view going away drops a click on it still waiting
@(private)
pending_forget :: proc(mv: ^State) {
	if pending_open.view != nil && &pending_open.view.mdv == mv {
		pending_drop()
	}
}


// Frees a lookup that finished, letting go of the index it searched
@(private = "file")
lookup_free :: proc(job: ^Lookup_Job) {
	if job.indexed do env.index_release()

	heap := runtime.heap_allocator()
	for path in job.paths do delete(path, heap)
	delete(job.paths, heap)
	for name in job.names do delete(name, heap)
	delete(job.names, heap)
	delete(job.base, heap)
	delete(job.key, heap)
	free(job, heap)
}


// --- Paths -------------------------------------------------------------------------

// Decodes %XX escapes ("my%20notes.md")
@(private = "file")
percent_decode :: proc(s: string) -> string {
	if strings.index_byte(s, '%') < 0 do return s

	sb := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(s); i += 1 {
		if s[i] == '%' && i + 2 < len(s) {
			if v, ok := strconv.parse_uint(s[i + 1:i + 3], 16); ok {
				strings.write_byte(&sb, u8(v))
				i += 2
				continue
			}
		}
		strings.write_byte(&sb, s[i])
	}
	return strings.to_string(sb)
}


@(private = "file")
is_separator :: proc(c: u8) -> bool {
	return c == '/' || c == '\\'
}
