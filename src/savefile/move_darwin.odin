#+build darwin
package savefile

import "core:c"
import "core:sys/posix"

foreign import libc "system:System"

@(default_calling_convention = "c", private = "file")
foreign libc {
	renamex_np :: proc(from, to: cstring, flags: c.uint) -> c.int ---
}

@(private = "file")
RENAME_EXCL :: 0x4


// Renames, refused with EEXIST when something has the new name
@(private)
rename_exclusive :: proc(from, to: cstring) -> posix.Errno {
	if renamex_np(from, to, RENAME_EXCL) == 0 do return .NONE
	return posix.errno()
}
