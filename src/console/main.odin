package console

// typo.com: the console front of a release build, installed beside typo.exe
// (a GUI program, which cmd and PowerShell don't wait for). They run typo.com
// first (PATHEXT), so `typo --help`, `typo ctl`, `typo <file>` sent to a
// window and `typo --wait` print before the prompt comes back and return
// their exit codes; anything else starts typo.exe (cli.console_main)

import "core:os"

import "../cli"


main :: proc() {
	os.exit(cli.console_main())
}
