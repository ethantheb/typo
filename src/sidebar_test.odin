package editor

import "core:strings"
import "core:testing"

// The sidebar: the folders marked for unsaved files in them


@(test)
test_unsaved_marks :: proc(t: ^testing.T) {
	root := path_of({"", "w"})
	deep := path_of({root, "src", "gfx", "draw.odin"})
	top := path_of({root, "notes.md"})
	outside := path_of({"", "other", "x.txt"})

	marks := unsaved_marks(root, {deep, top, outside})

	// The files themselves, and every folder between them and the root
	testing.expect(t, marked(marks, deep))
	testing.expect(t, marked(marks, top))
	testing.expect(t, marked(marks, path_of({root, "src"})))
	testing.expect(t, marked(marks, path_of({root, "src", "gfx"})))

	// Not the root, nor folders outside it or beside the marked ones
	testing.expect(t, !marked(marks, root))
	testing.expect(t, !marked(marks, path_of({"", "other"})))
	testing.expect(t, !marked(marks, path_of({root, "src", "lsp"})))

	// Paths ignore case and either separator on Windows; a drive root works
	when ODIN_OS == .Windows {
		upper := unsaved_marks(`C:\`, {`C:/Proj/Src/A.odin`})
		testing.expect(t, marked(upper, `c:\proj\src`))
		testing.expect(t, marked(upper, `C:\PROJ`))
		testing.expect(t, !marked(upper, `C:\`))
	}
}


// A path from its parts, with the platform's separator
@(private = "file")
path_of :: proc(parts: []string) -> string {
	SEP :: "\\" when ODIN_OS == .Windows else "/"
	return strings.join(parts, SEP, context.temp_allocator)
}


@(private = "file")
marked :: proc(marks: map[string]bool, path: string) -> bool {
	buf: [512]u8
	return path_key_ascii(path, buf[:]) in marks
}
