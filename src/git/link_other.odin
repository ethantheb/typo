#+build !windows
package git

import "core:os"


// Whether a path is a symbolic link
@(private)
is_link :: proc(path: string) -> bool {
	info, err := os.lstat(path, context.temp_allocator)
	return err == nil && info.type == .Symlink
}
