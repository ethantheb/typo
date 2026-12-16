package term

// Shell command lines: the program one runs, for titles, and one that runs a
// command and stays open after it

import "core:fmt"
import "core:strings"


// A command line that starts `shell` running `command`, and leaves the shell
// open after it (temp)
shell_running :: proc(shell, command: string) -> string {
	when ODIN_OS == .Windows {
		switch strings.to_lower(shell_program(shell), context.temp_allocator) {
		case "pwsh", "powershell":
			return fmt.tprintf("%s -NoExit -Command %s", shell, command)
		case "cmd":
			// Everything after cmd's /k or /c is its command: add to that
			for word in strings.fields(shell, context.temp_allocator) {
				lower := strings.to_lower(word, context.temp_allocator)
				if lower == "/k" || lower == "/c" {
					return fmt.tprintf("%s & %s", shell, command)
				}
			}
			return fmt.tprintf("%s /K %s", shell, command)
		}

		// A shell typo doesn't know how to hand a command to
		if shell != default_shell() {
			return shell_running(default_shell(), command)
		}
		return shell
	} else {
		// Run by /bin/sh, which then becomes the shell
		return fmt.tprintf("%s; exec %s", command, shell)
	}
}


// The program a shell command line runs, for titles
shell_display_name :: proc(command: string) -> string {
	program := shell_program(command)
	switch strings.to_lower(program, context.temp_allocator) {
	case "pwsh", "powershell": return "PowerShell"
	case "":                   return "Terminal"
	}
	return program
}


// The program of a command line: its first word (or quoted path) without
// directory or extension
@(private = "file")
shell_program :: proc(command: string) -> string {
	cmd := strings.trim_space(command)

	// The first word, or the quoted path
	program := cmd
	if strings.has_prefix(cmd, `"`) {
		end := strings.index_byte(cmd[1:], '"')
		program = end < 0 ? cmd[1:] : cmd[1:][:end]
	} else if space := strings.index_byte(cmd, ' '); space >= 0 {
		program = cmd[:space]
	}

	// Without directory or extension
	if slash := strings.last_index_any(program, `/\`); slash >= 0 {
		program = program[slash + 1:]
	}
	if dot := strings.last_index_byte(program, '.'); dot > 0 {
		program = program[:dot]
	}
	return program
}
