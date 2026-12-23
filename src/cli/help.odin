package cli

// `typo --help` and `typo --version`

import "core:fmt"


// typo's version, the one place it is written (the window, language servers'
// clientInfo and --version read it)
VERSION :: "0.1"

// The commit built, from build.py (`git describe --always --dirty`), in
// parentheses so Odin never reads it as a number; "" when built some other way
COMMIT :: #config(TYPO_COMMIT, "")

@(private = "file")
SETTINGS_FILE :: `%APPDATA%\typo\settings.toml` when ODIN_OS == .Windows else
	"~/Library/Application Support/typo/settings.toml" when ODIN_OS == .Darwin else
	"~/.local/share/typo/settings.toml"

@(private = "file")
HELP :: `Usage: typo [options] [folder | file[:line[:column]]] [file[:line[:column]]...]

Opens a folder as the project, or files in their folder, at a line and column
if given. Without paths: the last project (the restore_session setting), else
the current folder. In one of typo's terminals, files open in that window.

Options:
  -n, --new-window     a new window, also from one of typo's terminals
  -r, --reuse-window   files open in the window showing their project (a
                       folder: that window comes to the front), if one does
  -w, --wait           return once the files are closed, without files once
                       the window is: git config --global core.editor "typo -w"
  -t, --terminal       start with a terminal (with a folder)
      --empty          a window with no project
  -v, --version        print typo's version
  -h, --help           print this help
  --                   what follows are paths, even if they start with "-"

Commands:
  typo ctl <command>   control the window from one of its terminals
                       (typo ctl --help)

Environment:
  TYPO_SETTINGS        the settings file to use, instead of
                       ` + SETTINGS_FILE + `
`


// "typo 0.1 (commit)", or without the commit
version_text :: proc() -> string {
	if COMMIT == "" do return "typo " + VERSION
	return "typo " + VERSION + " " + COMMIT
}


@(private)
print_help :: proc() {
	attach_console()
	fmt.print(HELP)
}


@(private)
print_version :: proc() {
	attach_console()
	fmt.println(version_text())
}
