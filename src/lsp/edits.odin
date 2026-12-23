package lsp

// Workspace edits (a rename's answer, or a server's workspace/applyEdit), read on
// the client's thread as byte ranges of each file's text: an open document's,
// or the file's on disk. The UI thread edits open files itself; a file that
// isn't open is rewritten by write_file_edit, which first checks the file is
// still as it was read

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strings"

import "../bom"
import "../buffer"
import "../savefile"


// Edits to files, sorted by path
Workspace_Edit :: struct {
	files: []File_Edit, // owned
}

// One file's edits, as byte ranges of its text before any of them: sorted, not
// overlapping (insertions at the same place in the server's order)
File_Edit :: struct {
	path:    string, // owned
	edits:   []Edit, // owned, with their text
	open:    bool,   // an open document: the offsets are in its text at `version`
	version: u64,
	stale:   bool,   // the server meant an older version of the open document
	size:    int,    // a file that isn't open: its size and hash when read, which
	hash:    u64,    // it must still have to be rewritten
	real:    string, // owned; where the file really is (Client_Config.real_path), or ""
}

// The server asks for edits (workspace/applyEdit); answered by reply_apply_edit
Apply_Edit :: struct {
	id:    string, // owned; the request's id, as JSON
	label: string, // owned; what the edit is, may be ""
	edit:  Workspace_Edit,
}


// Rewrites a file that isn't open with its edits, if it is still as it was read
// for them. Returns why it couldn't, or "". Reads and writes the file: not for
// the UI thread
write_file_edit :: proc(fe: File_Edit) -> string {
	data, read_err := os.read_entire_file(fe.path, context.temp_allocator)
	if read_err != nil do return "it couldn't be read"
	if len(data) != fe.size || hash.fnv64a(data) != fe.hash {
		return "it changed since the edit was worked out"
	}

	// The text between the edits, and their texts
	sb := strings.builder_make(context.temp_allocator)
	at := 0
	for edit in fe.edits {
		lo := clamp(edit.offset, at, len(data))
		hi := clamp(edit.offset + edit.old_len, lo, len(data))
		strings.write_bytes(&sb, data[at:lo])
		strings.write_string(&sb, edit.text)
		at = hi
	}
	strings.write_bytes(&sb, data[at:])

	// Written as a save is, so it is never half written
	parts := [1][]u8{sb.buf[:]}
	return savefile.save(fe.path, parts[:])
}


workspace_edit_destroy :: proc(edit: ^Workspace_Edit) {
	for fe in edit.files do file_edit_destroy(fe)
	delete(edit.files)
	edit^ = {}
}


@(private = "file")
file_edit_destroy :: proc(fe: File_Edit) {
	delete(fe.path)
	delete(fe.real)
	for e in fe.edits do delete(e.text)
	delete(fe.edits)
}


// --- Reading (the client's thread) -------------------------------------------------

// A WorkspaceEdit as byte ranges, in the open documents' texts or in the files
// read from disk. Fails, with the reason, if it does more than edit text, a file
// can't be read or is on another machine, or edits overlap
@(private)
read_workspace_edit :: proc(w: ^Worker, v: json.Value) -> (edit: Workspace_Edit, error: string) {
	docs, ok := parse_workspace_edit(v)
	if !ok do return {}, "it creates, renames or deletes files"

	files := make([dynamic]File_Edit)
	for info in docs {
		if len(info.edits) == 0 do continue

		path, is_file := path_from_uri(info.uri, context.temp_allocator)
		if !is_file {
			error = fmt.tprintf("%s isn't a file", info.uri)
			break
		}

		// One that isn't open is read here, so its path is checked first
		if find_doc(w, info.uri) == nil {
			local: bool
			path, local = local_file(client_of(w), path)
			if !local {
				error = fmt.tprintf("%s is on another computer, or is no file", info.uri)
				break
			}
		}

		// A file named twice gets the edits together
		fe: ^File_Edit
		for &other in files {
			if same_file(other.path, path) do fe = &other
		}
		if fe == nil {
			append(&files, File_Edit{path = strings.clone(path)})
			fe = &files[len(files) - 1]
			real_path := client_of(w).real_path
			if real_path != nil do fe.real = strings.clone(real_path(path))
		}

		error = read_file_edits(w, fe, info)
		if error != "" do break
	}

	if error == "" do error = sort_edits(files[:])
	if error == "" do error = join_same_files(&files)
	slice.sort_by(files[:], file_less)
	edit = {files[:]}
	if error != "" do workspace_edit_destroy(&edit)
	return
}


// Converts a document's edits to byte ranges, adding them to its file's: in the
// open document's text as typo sent it, else in the file's text read from disk
// as the server read it itself
@(private = "file")
read_file_edits :: proc(w: ^Worker, fe: ^File_Edit, info: Document_Edit_Info) -> string {
	// Added to what an earlier mention of the file gave
	edits := make([dynamic]Edit, 0, len(fe.edits) + len(info.edits))
	append(&edits, ..fe.edits)
	delete(fe.edits)
	defer fe.edits = edits[:]

	if doc := find_doc(w, info.uri); doc != nil {
		fe.open = true
		fe.version = doc.version
		version, has_version := info.version.?
		if has_version && u64(version) != doc.version {
			fe.stale = true
		}

		for e in info.edits {
			append(&edits, doc_edit(w, doc, e.range, e.text))
		}
		return ""
	}

	data, err := os.read_entire_file(fe.path, context.allocator)
	if err != nil do return fmt.tprintf("%s couldn't be read", fe.path)

	fe.size = len(data)
	fe.hash = hash.fnv64a(data)

	file_text: buffer.Buffer
	buffer.buffer_init(&file_text, data)
	defer buffer.buffer_destroy(&file_text)

	mark := bom.length(data)
	for e in info.edits do append(&edits, file_edit(&file_text, mark, e, w.encoding))
	return ""
}


// A server's edit of a file's text as it is on disk, its text owned. The byte
// order mark the file starts with (`mark` bytes, 0 for none) stays, once,
// whatever the server makes of it
@(private)
file_edit :: proc(file_text: ^buffer.Buffer, mark: int, e: Text_Edit, enc: Encoding) -> Edit {
	lo := max(offset_at(file_text, e.range.start, enc, .Raw), mark)
	hi := max(offset_at(file_text, e.range.end, enc, .Raw), lo)

	text := e.text
	if mark > 0 && lo == mark {
		text = text[bom.length(transmute([]u8)text):]
	}
	return {lo, hi - lo, strings.clone(text)}
}


// Puts each file's edits in order; fails if any overlap
@(private = "file")
sort_edits :: proc(files: []File_Edit) -> string {
	for fe in files {
		slice.stable_sort_by(fe.edits, edit_less)
		for i in 1 ..< len(fe.edits) {
			prev := fe.edits[i - 1]
			if fe.edits[i].offset < prev.offset + prev.old_len {
				return fmt.tprintf("its edits of %s overlap", fe.path)
			}
		}
	}
	return ""
}


// A file named by two paths that lead to it (by a link and past it) is changed
// once: its edits, sorted, are the same by both, and the open document's are
// kept. Fails if they differ, as each is of the text before any edit. Two open
// documents are two texts, and stay
@(private = "file")
join_same_files :: proc(files: ^[dynamic]File_Edit) -> string {
	seen := make(map[string]int, context.temp_allocator)
	for i := 0; i < len(files); {
		fe := &files[i]
		key := fe.real
		when ODIN_OS == .Windows {
			key = strings.to_lower(key, context.temp_allocator)
		}

		at, named := seen[key]
		if key == "" || !named {
			seen[strings.clone(key, context.temp_allocator)] = i
			i += 1
			continue
		}

		other := &files[at]
		if fe.open && other.open {
			i += 1
			continue
		}
		if !slice.equal(fe.edits, other.edits) {
			return fmt.tprintf("it changes %s by two paths, not alike", fe.path)
		}

		if fe.open do fe^, other^ = other^, fe^
		file_edit_destroy(fe^)
		ordered_remove(files, i)
	}
	return ""
}


// By offset; at the same offset, insertions (in their order) before a
// replacement
@(private = "file")
edit_less :: proc(a, b: Edit) -> bool {
	if a.offset != b.offset do return a.offset < b.offset
	return a.old_len == 0 && b.old_len > 0
}


@(private = "file")
file_less :: proc(a, b: File_Edit) -> bool {
	return a.path < b.path
}
