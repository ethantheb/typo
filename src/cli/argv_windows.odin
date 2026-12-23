#+build windows
package cli

import "base:runtime"
import "core:sync"
import win "core:sys/windows"


// The command line, the program's name first, as UTF-8. os.args holds the C
// runtime's argv, which is in the ANSI code page: a character outside it
// ("ж" in Windows-1252) arrives as "?", and one inside it ("§") as a byte
// that isn't UTF-8. So the arguments are read again from the wide command
// line, split as the C runtime splits it (CommandLineToArgvW). Made once
command_line :: proc() -> []string {
	sync.once_do(&command_line_once, read_command_line)
	return command_line_args
}


@(private = "file")
command_line_once: sync.Once

@(private = "file")
command_line_args: []string


@(private = "file")
read_command_line :: proc() {
	count: i32
	wide := win.CommandLineToArgvW(win.GetCommandLineW(), &count)
	if wide == nil {
		command_line_args = runtime_args()
		return
	}
	defer win.LocalFree(wide)

	// For the process's lifetime, like os.args
	heap := runtime.heap_allocator()
	args := make([]string, count, heap)
	for i in 0 ..< int(count) {
		arg, err := win.wstring_to_utf8(wide[i], -1, heap)
		if err != nil do arg = ""
		args[i] = arg
	}
	command_line_args = args
}


// os.args, should the wide command line be unreadable
@(private = "file")
runtime_args :: proc() -> []string {
	args := make([]string, len(runtime.args__), runtime.heap_allocator())
	for arg, i in runtime.args__ do args[i] = string(arg)
	return args
}
