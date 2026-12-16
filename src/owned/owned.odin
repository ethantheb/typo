package owned

import "core:strings"

// Strings a struct owns: replacing one, copying and freeing lists of them


// Replaces an owned string with a copy of `value`, unless it holds it already
set :: proc(dst: ^string, value: string, allocator := context.allocator) {
	if dst^ == value do return

	delete(dst^, allocator)
	dst^ = strings.clone(value, allocator)
}


// A copy of a list of strings, each string copied
clone_all :: proc(list: []string, allocator := context.allocator) -> []string {
	out := make([]string, len(list), allocator)
	for s, i in list do out[i] = strings.clone(s, allocator)
	return out
}


// Frees a list of strings and each string in it
delete_all :: proc(list: []string, allocator := context.allocator) {
	for s in list do delete(s, allocator)
	delete(list, allocator)
}
