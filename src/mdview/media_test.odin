package mdview

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "../localpath"

// Tests for the paths a document names: images, embeds and wikilinks look only
// at local files, or files on the document's own share, and wikilinks are
// looked up on the media threads. The media threads' disk_hook records what
// they were asked to look at, and keeps them from looking at anything else


// Takes the media threads' work as frames would, until no lookup is under way
// (images may still be decoding)
@(private)
media_settle :: proc() {
	start := time.tick_now()
	for {
		media_frame()
		if !looking_up() do return
		if time.tick_since(start) > 10 * time.Second do return

		time.sleep(time.Millisecond)
	}
}


// A wikilink target's answer once looked up, as a frame would: after the
// workspace's index is followed
@(private)
wiki_wait :: proc(e: ^View, target: string) -> (string, Lookup) {
	media_frame()
	wiki_path(e, target)
	media_settle()
	return wiki_path(e, target)
}


// What the media threads were asked to look at, and on which threads, and
// what they went on to read, while a test watches. Only paths in `folder` are
// looked at, and none in `never` read
@(private = "file")
seen: struct {
	mutex:   sync.Mutex,
	folder:  string, // lowercase, ending with a separator
	never:   string, // lowercase, ending with a separator, or ""
	paths:   [dynamic]string, // on the heap
	threads: [dynamic]int,
	read:    [dynamic]string, // on the heap
}


// Records what the media threads are asked to look at, and lets them look only
// in `folder`. Under media_lock
@(private)
disk_watch_begin :: proc(folder: string) {
	with_separator := strings.concatenate({folder, `\`}, context.temp_allocator)
	seen.folder = strings.to_lower(with_separator)
	disk_hook = record_disk
}


@(private)
disk_watch_end :: proc() {
	disk_hook = nil
	seen_clear()
}


@(private = "file")
record_disk :: proc(path: string, step: Disk_Step) -> bool {
	sync.guard(&seen.mutex)
	heap := runtime.heap_allocator()
	if seen.paths == nil {
		seen.paths = make([dynamic]string, heap)
		seen.threads = make([dynamic]int, heap)
		seen.read = make([dynamic]string, heap)
	}
	lower := strings.to_lower(path, context.temp_allocator)
	if step == .Read {
		append(&seen.read, strings.clone(path, heap))
		return seen.never == "" || !strings.has_prefix(lower, seen.never)
	}
	append(&seen.paths, strings.clone(path, heap))
	append(&seen.threads, sync.current_thread_id())

	inside := strings.has_prefix(lower, seen.folder)
	return inside && !localpath.is_network(path)
}


@(private = "file")
seen_clear :: proc() {
	heap := runtime.heap_allocator()
	for path in seen.paths do delete(path, heap)
	for path in seen.read do delete(path, heap)
	delete(seen.paths)
	delete(seen.threads)
	delete(seen.read)
	delete(seen.folder)
	delete(seen.never)
	seen.paths = nil
	seen.threads = nil
	seen.read = nil
	seen.folder = ""
	seen.never = ""
}


@(private = "file")
in_dir :: proc(dir, name: string) -> string {
	path, _ := filepath.join({dir, name}, context.temp_allocator)
	return path
}


// The path of the first image laid out on a line
@(private = "file")
image_on :: proc(e: ^View, line: int) -> (path: string, ok: bool) {
	L := line_layout(e, line)
	if len(L.images) == 0 do return

	box := L.images[0]
	return string(L.strings[box.path[0]:box.path[1]]), true
}


// Images, embeds and wikilinks naming another machine's share or a device, in
// every way a document can write them, are never looked at; local images,
// relative, absolute or from the drive's root, are read; a wikilink's file is
// looked up on a media thread, and shows as missing once it is found not to be
// there
@(test)
test_md_paths_stay_local :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	sync.guard(&media_lock)
	defer images_destroy()

	// A document with local images and a note beside it
	dir, err := os.make_directory_temp("", "typo-media-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	for name in ([]string{"rel.png", "abs.png", "root.png", "Note.md"}) {
		_ = os.write_entire_file(in_dir(dir, name), "x")
	}

	disk_watch_begin(dir)
	defer disk_watch_end()

	slashed, _ := strings.replace_all(dir, `\`, "/", context.temp_allocator)
	local := []string {
		"![](rel.png)",
		strings.concatenate({"![](<", slashed, "/abs.png>)"}, context.temp_allocator),
		strings.concatenate({"![](<", slashed[2:], "/root.png>)"}, context.temp_allocator),
	}
	refused := []string {
		// Another machine's share
		`![](//host/s/a.png)`,
		`![](\\\\host\\s\\a.png)`,
		`![](/\host/s/a.png)`,
		`![](//host@SSL/s/a.png)`,
		`![](%5C%5Chost%5Cs%5Ca.png)`,
		`![](%2F%2Fhost%2Fs%2Fa.png)`,
		`![](/%2Fhost/s/a.png)`,
		`![](file://host/s/a.png)`,

		// Device paths and devices
		`![](%5C%5C%3F%5CUNC%5Chost%5Cs%5Ca.png)`,
		`![](%5C%3F%3F%5CUNC%5Chost%5Cs%5Ca.png)`,
		`![](//./pipe/x)`,
		`![](CON)`,
		`![](nul.png)`,
		`![](COM1)`,
		`![](C:a.png)`,

		// Embeds
		`![[//host/s/pic.png]]`,
		`![[\\host\s\pic.png]]`,
	}
	wikilinks := []string{`[[//host/s/Note]]`, `[[\\host\s\Note]]`, `[[/\host/s/Note]]`}

	lines := slice.concatenate([][]string{local, refused, wikilinks}, context.temp_allocator)
	e := make_view(strings.join(lines, "\n\n", context.temp_allocator))
	defer destroy_view(e)
	e.path = strings.clone(in_dir(dir, "index.md"))

	// A wikilink's file is looked up on a media thread
	_, state := wiki_path(e, "Note")
	testing.expect_value(t, state, Lookup.Pending)
	media_settle()
	path: string
	path, state = wiki_path(e, "Note")
	testing.expect(t, state == .Found && strings.equal_fold(path, in_dir(dir, "Note.md")), path)

	// Every line laid out, lookups landed, laid out again; then every image read
	for i in 0 ..< len(lines) do line_layout(e, 2 * i)
	media_settle()
	for i in 0 ..< len(lines) do line_layout(e, 2 * i)
	images_destroy()

	// The refused images name no path to read (a URL's is never read)
	for text, i in refused {
		image, ok := image_on(e, 2 * (len(local) + i))
		testing.expectf(t, ok, "%s: no image", text)
		url := strings.has_prefix(image, "file:")
		testing.expectf(t, image == "" || url, "%s: shown from %q", text, image)
	}

	// Wikilinks to other machines show as missing
	for text, i in wikilinks {
		L := line_layout(e, 2 * (len(local) + len(refused) + i))
		testing.expectf(t, run_color_at(L, 2) == .Dim, "%s isn't dimmed", text)
	}

	// Only the local images and the note were looked at, on the media threads
	sync.guard(&seen.mutex)
	want := []string{"Note.md", "abs.png", "rel.png", "root.png"}
	got := make([dynamic]string, context.temp_allocator)
	for path in seen.paths do append(&got, filepath.base(path))
	slice.sort(got[:])
	testing.expectf(t, slice.equal(got[:], want), "looked at %v", seen.paths[:])
	for path in seen.paths {
		lower := strings.to_lower(path, context.temp_allocator)
		testing.expectf(t, strings.has_prefix(lower, seen.folder), "%s", path)
	}
	for id in seen.threads {
		testing.expect(t, id != sync.current_thread_id(), "looked at on the UI thread")
	}
}


// A document on a share reaches files on that share, by any path, and never
// another machine's. Paths only: nothing here is looked at
@(test)
test_md_images_on_the_documents_share :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	e := make_view("x")
	defer destroy_view(e)
	e.path = strings.clone(`\\nas\docs\notes\index.md`)

	cases := [][2]string {
		{"a.png", `\\nas\docs\notes\a.png`},
		{"img/a%20b.png", `\\nas\docs\notes\img\a b.png`},
		{"../c.png", `\\nas\docs\c.png`},
		{"/c.png", `\\nas\docs\c.png`},
		{"//nas/docs/img/b.png", `\\nas\docs\img\b.png`},
		{`\\NAS\Docs\b.png`, `\\NAS\Docs\b.png`},
		{"C:/pics/a.png", `C:\pics\a.png`},
		{"//evil/docs/b.png", ""},
		{"//nas/other/b.png", ""},
		{"%2F%2Fnas%2Fother%2Fb.png", ""},
		{"//nas@SSL/docs/b.png", ""},
	}
	for c in cases {
		testing.expect_value(t, image_path(e, c[0]), c[1])
	}

	full, ok := local_path(e, "Note.md")
	testing.expect(t, ok && full == `\\nas\docs\notes\Note.md`, full)
}


// A link on a path's way to another machine's share (a junction here, which
// needs no privilege to make; a symbolic link is refused the same way) keeps
// an image or a wikilink's file from being read; one to a local folder doesn't
@(test)
test_md_links_to_shares :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	sync.guard(&media_lock)
	defer images_destroy()

	dir, err := os.make_directory_temp("", "typo-media-links-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}

	// A folder with an image and a note, a junction to it and one to a share
	real := in_dir(dir, "real")
	_ = os.make_directory(real)
	_ = os.write_entire_file(in_dir(real, "ok.png"), "x")
	_ = os.write_entire_file(in_dir(real, "Note.md"), "x")
	local := in_dir(dir, "local")
	_ = os.make_directory(local)
	nt := strings.concatenate({`\??\`, real}, context.temp_allocator)
	testing.expect(t, localpath.make_junction(local, nt))
	remote := in_dir(dir, "remote")
	_ = os.make_directory(remote)
	if !localpath.make_junction(remote, `\??\UNC\typo-test.invalid\s\`) {
		testing.fail_now(t, "no junction to a share could be made here")
	}

	// The hook reads nothing through the share's junction itself, so a run
	// with the check switched off reaches no network either
	disk_watch_begin(dir)
	defer disk_watch_end()
	with_separator := strings.concatenate({remote, `\`}, context.temp_allocator)
	inside := strings.to_lower(with_separator, context.temp_allocator)
	seen.never = strings.clone(inside)

	text := "![](local/ok.png)\n\n![](remote/a.png)\n\n[[remote/Note]]\n\n[[local/Note]]"
	e := make_view(text)
	defer destroy_view(e)
	e.path = strings.clone(in_dir(dir, "index.md"))

	// Laid out, looked up and decoded
	for i in 0 ..< 4 do line_layout(e, 2 * i)
	start := time.tick_now()
	for media_loading(e) && time.tick_since(start) < 10 * time.Second {
		media_frame()
		time.sleep(time.Millisecond)
	}

	// Through the share's junction nothing is found; through the local one
	_, state := wiki_path(e, "remote/Note")
	testing.expect_value(t, state, Lookup.Missing)
	path: string
	path, state = wiki_path(e, "local/Note")
	testing.expect(t, state == .Found && strings.equal_fold(path, in_dir(local, "Note.md")), path)

	// The local junction's files were read, nothing past the share's
	sync.guard(&seen.mutex)
	asked_inside := false
	for p in seen.paths {
		if strings.has_prefix(strings.to_lower(p, context.temp_allocator), inside) {
			asked_inside = true
		}
	}
	testing.expect(t, asked_inside, "nothing through the share's junction was asked for")
	read_ok := false
	for p in seen.read {
		lower := strings.to_lower(p, context.temp_allocator)
		testing.expectf(t, !strings.has_prefix(lower, inside), "%s was read", p)
		if strings.has_suffix(lower, `local\ok.png`) do read_ok = true
	}
	testing.expect(t, read_ok, "the image through the local junction wasn't read")
}


// A target's answer is kept, and the view ready, while it is looked up again
// in a newer index, and nothing is looked up again while the index is being
// built; an answer no layout shows makes nothing be laid out again; targets no
// layout asked for in a while are forgotten
@(test)
test_md_wiki_answers :: proc(t: ^testing.T) {
	sync.guard(&media_lock)
	defer images_destroy()
	defer {
		delete(test_files)
		test_files = nil
		test_indexing = false
	}

	dir, err := os.make_directory_temp("", "typo-media-wiki-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	far := in_dir(dir, `sub\Far.md`)
	_ = os.make_directory(in_dir(dir, "sub"))
	_ = os.write_entire_file(far, "x")

	e := make_view("x\n\n[[Far]]")
	defer destroy_view(e)
	e.path = strings.clone(in_dir(dir, "index.md"))

	// Found in the index
	append(&test_files, far)
	path, state := wiki_wait(e, "Far")
	testing.expect(t, state == .Found && path == far, path)

	// A newer index: looked up again, its answer shown meanwhile
	append(&test_files, in_dir(dir, "other.md"))
	media_frame()
	testing.expect(t, looking_up(), "not looked up again in the newer index")
	path, state = wiki_path(e, "Far")
	testing.expect(t, state == .Found && path == far, path)
	media_generation += 1 // laid out again, as when an image loads
	testing.expect(t, !media_loading(e), "not ready while looked up again")
	shown := media_generation
	media_settle()
	testing.expect_value(t, media_generation, shown)

	// The index being built, growing every frame: the answer stands
	test_indexing = true
	for i in 0 ..< 10 {
		append(&test_files, in_dir(dir, fmt.tprintf("more%d.md", i)))
		media_frame()
		testing.expect(t, !looking_up(), "looked up again while the index is built")
		testing.expect(t, !media_loading(e), "not ready while the index is built")
	}
	test_indexing = false

	// An answer no layout shows since they were made again
	_, state = wiki_path(e, "Gone")
	testing.expect_value(t, state, Lookup.Pending)
	media_generation += 1
	shown = media_generation
	media_settle()
	testing.expect_value(t, media_generation, shown)

	// One a layout shows
	_, state = wiki_path(e, "Gone too")
	testing.expect_value(t, state, Lookup.Pending)
	shown = media_generation
	media_settle()
	testing.expect_value(t, media_generation, shown + 1)

	// Forgotten once laid out again without them, after a while
	testing.expect(t, len(wiki_entries) >= 3)
	media_generation += 1
	wiki_evict(1024)
	testing.expect_value(t, len(wiki_entries), 0)
}
