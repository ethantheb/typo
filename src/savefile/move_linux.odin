#+build linux
package savefile

import "core:c"
import "core:sys/linux"
import "core:sys/posix"


// Renames, refused with EEXIST when something has the new name
@(private)
rename_exclusive :: proc(from, to: cstring) -> posix.Errno {
	errno := linux.renameat2(linux.AT_FDCWD, from, linux.AT_FDCWD, to, {.NOREPLACE})
	return posix.Errno(c.int(errno))
}
