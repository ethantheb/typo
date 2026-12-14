package editor

import "core:path/filepath"

// Where a path really leads, as the system names it: links, junctions and subst
// drives followed (temp). A path that doesn't exist (a new file) leads where its
// folder does. Looking never keeps another program from renaming or deleting
// the file (system_path). Off the UI thread: it asks the disk


resolved_path :: proc(path: string) -> string {
	if real, exists := system_path(path); exists {
		return real
	}

	folder, found := system_path(filepath.dir(path))
	if !found {
		cleaned, _ := filepath.clean(path, context.temp_allocator)
		return cleaned
	}
	joined, _ := filepath.join({folder, filepath.base(path)}, context.temp_allocator)
	return joined
}
