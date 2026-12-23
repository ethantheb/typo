package lsp

// The files a server names, to edit or to open (a definition, a reference, a
// symbol): checked on the client's thread before anything looks at them, as a
// path to another machine signs in there with the user's credentials

import "../localpath"


// What is said when a server names places and typo opens none of them
NOT_OPENED :: "on another computer, or in no file"

// The paths of an answer's files, by URI, each looked up once (temp): "" for
// one typo doesn't open
@(private)
Named_Files :: struct {
	paths: map[string]string,
}


// The path of a file a server names, cleaned (temp); "" when the URI isn't a
// file's, or local_file refuses it. An open document's is taken: the user
// opened it
@(private)
named_path :: proc(w: ^Worker, files: ^Named_Files, uri: string) -> string {
	if known, found := files.paths[uri]; found {
		return known
	}

	path, is_file := path_from_uri(uri, context.temp_allocator)
	if is_file && find_doc(w, uri) == nil {
		full, local := local_file(client_of(w), path)
		path = local ? full : ""
	}

	if files.paths == nil {
		files.paths = make(map[string]string, context.temp_allocator)
	}
	files.paths[uri] = path
	return path
}


// A path a server names, cleaned (temp): false for one leading to another
// machine than the project's, on its own or through a link, or to a device
@(private)
local_file :: proc(c: ^Client, path: string) -> (full: string, ok: bool) {
	full = localpath.resolve(c.root, path) or_return
	return full, localpath.links_stay_local(c.root, full)
}


@(private)
client_of :: proc(w: ^Worker) -> ^Client {
	return container_of(w, Client, "worker")
}
