#+build !windows
package savefile

import "core:strings"
import "core:sys/posix"


// Moves `from` to `to` unless something has that name. `problem` says why it
// failed (temp)
move :: proc(from, to: string) -> (err: Move_Error, problem: string) {
	cfrom := strings.clone_to_cstring(from, context.temp_allocator)
	cto := strings.clone_to_cstring(to, context.temp_allocator)

	#partial switch errno := rename_exclusive(cfrom, cto); errno {
	case .NONE:
		return .None, ""

	case .EEXIST:
		// A file system that ignores case has the file itself under that name
		if !same_file(cfrom, cto) do return .Exists, "something has that name"

	case .EINVAL, .ENOSYS, .ENOTSUP:
		// The file system can't refuse: the name is looked at first
		st: posix.stat_t
		if posix.lstat(cto, &st) == .OK {
			if !same_file(cfrom, cto) do return .Exists, "something has that name"
		} else if posix.errno() != .ENOENT {
			return .Failed, string(posix.strerror())
		}

	case:
		return .Failed, string(posix.strerror(errno))
	}

	if posix.rename(cfrom, cto) != 0 {
		return .Failed, string(posix.strerror())
	}
	return .None, ""
}


when ODIN_OS != .Linux && ODIN_OS != .Darwin {
	// No exclusive rename here: move looks at the new name first
	@(private = "file")
	rename_exclusive :: proc(from, to: cstring) -> posix.Errno {
		return .ENOSYS
	}
}


// Whether two names lead to one file
@(private = "file")
same_file :: proc(a, b: cstring) -> bool {
	sa, sb: posix.stat_t
	if posix.lstat(a, &sa) != .OK do return false
	if posix.lstat(b, &sb) != .OK do return false
	return sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino
}
