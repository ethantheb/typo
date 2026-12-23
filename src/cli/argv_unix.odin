#+build linux, darwin, freebsd, openbsd, netbsd
package cli

import "core:os"


// The command line, the program's name first: as the system gave it
command_line :: proc() -> []string {
	return os.args
}
