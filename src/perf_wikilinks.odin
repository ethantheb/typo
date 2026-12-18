package editor

import "core:fmt"
import "core:os"
import "core:strings"

import "textedit"

// Wikilinks in rendered Markdown while the workspace's index is built: their
// targets are looked up on the media threads, and the UI thread only takes
// the answers (mdview.media_ui, the phase's result)


// Notes the phase's document links to
@(private = "file")
WIKI_NOTES :: 400

// Frames scrolled, a page each, down then up
@(private = "file")
WIKI_SCROLL_FRAMES :: 80

// Frames the view may take to be ready once it stops
@(private = "file")
WIKI_READY_FRAMES :: 120


// A document of wikilinks to notes found only in the workspace's index (in a
// folder below it), scrolled a page a frame while the index is dropped and
// built again twice; then still, the view is ready once the targets in view
// have answers. The notes go at the end, and notes.md is open again
phase_wikilinks :: proc(p: ^Perf, frame: int) -> bool {
	@(static) stopped: int

	switch {
	case frame == 0:
		write_wiki(p)
		close_files()
		open_loaded(path_in_dir(p, "wiki.md"))
		check(p, "opens rendered", md_rendered(focused_editor()))
		finder_ensure_index()
		return false

	// Files changed: the index is dropped, then built again
	case frame == 20 || frame == 50:
		finder_files_changed()
	}

	// Scrolled down, then up
	e := focused_editor()
	if frame <= WIKI_SCROLL_FRAMES {
		move := frame <= WIKI_SCROLL_FRAMES / 2 ? textedit.Move.Page_Down : .Page_Up
		textedit.move(e, move, false)
		stopped = frame
		return false
	}

	// Then still until ready
	ready := e.kind.ready(e)
	if !ready && frame < stopped + WIKI_READY_FRAMES {
		return false
	}

	check(p, "ready once its links are looked up", ready)
	close_files()
	_ = os.remove_all(path_in_dir(p, "wiki"))
	_ = os.remove(path_in_dir(p, "wiki.md"))
	open_loaded(path_in_dir(p, "notes.md"))
	return true
}


// The notes, in wiki/notes, and wiki.md linking each twice: by its name and
// to a heading in it
@(private = "file")
write_wiki :: proc(p: ^Perf) {
	notes := path_in_dir(p, fmt.tprintf("wiki%cnotes", os.Path_Separator))
	_ = os.make_directory_all(notes)

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "# Links\n\n")
	for i in 0 ..< WIKI_NOTES {
		note := fmt.tprintf("%s%cNote %d.md", notes, os.Path_Separator, i)
		_ = os.write_entire_file(note, transmute([]u8)fmt.tprintf("# Part %d\n", i))

		other := (i * 7 + 3) % WIKI_NOTES
		fmt.sbprintf(&sb, "See [[Note %d]] and [[Note %d#Part %d]] here.\n\n", i, other, other)
	}

	text := strings.to_string(sb)
	_ = os.write_entire_file(path_in_dir(p, "wiki.md"), transmute([]u8)text)
}
