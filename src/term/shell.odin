package term

// Shell command lines: the program one runs, for titles, one that runs a
// command and stays open after it, and a program with its arguments written
// for a shell

import "core:fmt"
import "core:strings"


// A program typo runs in a terminal's shell (an install, a git command): by
// its full path, so the shell never looks for it in its folder, with its
// arguments each quoted for the shell, then the rest of a command line as
// written (an install command's own words)
Shell_Command :: struct {
	program: string,
	args:    []string,
	words:   string,
}


// What a shell takes a command line as
@(private = "file")
Shell_Kind :: enum {
	Other, // a shell typo doesn't know how to hand a command to
	PowerShell,
	Cmd,
	Sh, // /bin/sh's syntax, elsewhere than Windows
}


// A command line that starts `shell` running `command`, and leaves the shell
// open after it (temp). A shell typo doesn't know how to hand a command to
// gives the default shell's
shell_running :: proc(shell, command: string) -> string {
	shell := command_shell(shell)

	switch shell_kind(shell) {
	case .PowerShell:
		// One argument, so its quotes reach PowerShell, which takes a quoted
		// program for a string unless & runs it
		quoted := strings.has_prefix(strings.trim_left_space(command), `"`)
		script := quoted ? fmt.tprintf("& %s", command) : command
		return fmt.tprintf("%s -NoExit -Command %s", shell, argv_quote(script))

	case .Cmd:
		// Everything after cmd's /k or /c is its command: add to that
		for word in strings.fields(shell, context.temp_allocator) {
			lower := strings.to_lower(word, context.temp_allocator)
			if lower == "/k" || lower == "/c" {
				return fmt.tprintf("%s & %s", shell, command)
			}
		}

		// With /S, cmd takes off only the quotes around the whole command
		return fmt.tprintf(`%s /S /K "%s"`, shell, command)

	case .Sh:
		// Run by /bin/sh, which then becomes the shell
		return fmt.tprintf("%s; exec %s", command, shell)

	case .Other:
	}
	return shell
}


// `c` written for `shell` to run, as shell_running's command (temp). False if
// an argument can't be written for it: cmd has no quoting for ", % or !, and
// neither for a line break
shell_command_text :: proc(shell: string, c: Shell_Command) -> (text: string, ok: bool) {
	kind := shell_kind(command_shell(shell))
	if kind == .Other do return "", false

	// The program, run by its path (PowerShell takes a quoted one for a string)
	sb := strings.builder_make(context.temp_allocator)
	if kind == .PowerShell do strings.write_string(&sb, "& ")
	quote_for(&sb, kind, c.program) or_return

	for arg in c.args {
		strings.write_byte(&sb, ' ')
		quote_for(&sb, kind, arg) or_return
	}

	words := strings.trim_left_space(c.words)
	if words != "" {
		strings.write_byte(&sb, ' ')
		strings.write_string(&sb, words)
	}
	return strings.to_string(sb), true
}


// The shell a command is handed to: `shell`, else the default shell (resolved)
@(private = "file")
command_shell :: proc(shell: string) -> string {
	if shell_kind(shell) != .Other do return shell
	return shell_resolved("")
}


@(private = "file")
shell_kind :: proc(shell: string) -> Shell_Kind {
	when ODIN_OS != .Windows {
		return .Sh
	} else {
		switch strings.to_lower(shell_program(shell), context.temp_allocator) {
		case "pwsh", "powershell": return .PowerShell
		case "cmd":                return .Cmd
		}
		return .Other
	}
}


// Writes `text` as one word of a `kind` shell's command line, its characters
// as they are. False if cmd can't take it so
@(private = "file")
quote_for :: proc(sb: ^strings.Builder, kind: Shell_Kind, text: string) -> bool {
	switch kind {
	case .PowerShell:
		// Single quotes take everything as it is but themselves, written twice;
		// PowerShell takes the typographic ones for them too
		strings.write_byte(sb, '\'')
		for r in text {
			strings.write_rune(sb, r)
			if is_single_quote(r) do strings.write_rune(sb, r)
		}
		strings.write_byte(sb, '\'')

	case .Cmd:
		// Between quotes cmd takes & | < > ^ ( ) as they are, but still expands
		// % and (delayed) !, and nothing quotes " or a line break. Backslashes
		// before the closing quote are doubled, so the program reads them
		for r in text {
			unquotable := r == '"' || r == '%' || r == '!' || r < ' '
			if unquotable do return false
		}
		trailing := len(text) - len(strings.trim_right(text, `\`))
		strings.write_byte(sb, '"')
		strings.write_string(sb, text)
		strings.write_string(sb, strings.repeat(`\`, trailing, context.temp_allocator))
		strings.write_byte(sb, '"')

	case .Sh:
		// Single quotes take everything as it is but themselves
		strings.write_byte(sb, '\'')
		escaped, _ := strings.replace_all(text, `'`, `'\''`, context.temp_allocator)
		strings.write_string(sb, escaped)
		strings.write_byte(sb, '\'')

	case .Other:
		return false
	}
	return true
}


@(private = "file")
is_single_quote :: proc(r: rune) -> bool {
	return r == '\'' || r == '\u2018' || r == '\u2019' || r == '\u201A' || r == '\u201B'
}


// One argument of a Windows command line, quoted so the C runtime and
// CommandLineToArgvW read it back as it was: its quotes escaped, the
// backslashes before them and before the closing quote doubled (temp)
@(private = "file")
argv_quote :: proc(arg: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&sb, '"')

	slashes := 0
	for i in 0 ..< len(arg) {
		c := arg[i]
		if c == '\\' {
			slashes += 1
			continue
		}

		n := c == '"' ? 2 * slashes + 1 : slashes
		strings.write_string(&sb, strings.repeat(`\`, n, context.temp_allocator))
		strings.write_byte(&sb, c)
		slashes = 0
	}

	strings.write_string(&sb, strings.repeat(`\`, 2 * slashes, context.temp_allocator))
	strings.write_byte(&sb, '"')
	return strings.to_string(sb)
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
