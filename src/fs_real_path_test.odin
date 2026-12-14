package editor

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

// Where a path really leads (fs_real_path_windows_test.odin: found without
// holding the file)


// A file's path leads to itself; a missing file's leads into its folder
@(test)
test_resolved_path :: proc(t: ^testing.T) {
	dir := os.temp_directory(context.temp_allocator) or_else "."
	path := fmt.tprintf("%s%ctypo-resolved-%d.txt", dir, os.Path_Separator, os.get_pid())
	_ = os.write_entire_file(path, "x")
	defer os.remove(path)

	real := resolved_path(path)
	testing.expectf(t, same_path(filepath.base(real), filepath.base(path)), "%q", real)
	testing.expectf(t, !strings.has_prefix(real, `\\?\`), "%q", real)

	missing := fmt.tprintf("%s%ctypo-missing-%d.txt", dir, os.Path_Separator, os.get_pid())
	got := resolved_path(missing)
	folder := filepath.dir(real)
	want, _ := filepath.join({folder, filepath.base(missing)}, context.temp_allocator)
	testing.expectf(t, same_path(got, want), "%q, want %q", got, want)
	free_all(context.temp_allocator)
}
