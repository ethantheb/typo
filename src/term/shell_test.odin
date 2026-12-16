package term

import "core:strings"
import "core:testing"


@(test)
test_shell_display_name :: proc(t: ^testing.T) {
	git_bash := `"C:\Program Files\Git\bin\bash.exe" --login`

	testing.expect_value(t, shell_display_name("pwsh -NoLogo"), "PowerShell")
	testing.expect_value(t, shell_display_name(git_bash), "bash")
	testing.expect_value(t, shell_display_name("/bin/zsh"), "zsh")
	testing.expect_value(t, shell_display_name(""), "Terminal")
}


// Install runs its command in the shell, which stays open after it
@(test)
test_shell_running :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		testing.expect_value(
			t,
			shell_running("pwsh -NoLogo", "npm install -g x"),
			"pwsh -NoLogo -NoExit -Command npm install -g x",
		)
		cmd := shell_running(`C:\Windows\cmd.exe`, "a b")
		testing.expect_value(t, cmd, `C:\Windows\cmd.exe /K a b`)
		cmd = shell_running("cmd /q /K prompt $G", "a b")
		testing.expect_value(t, cmd, "cmd /q /K prompt $G & a b")

		// A shell it can't hand a command to: the default shell runs it
		line := shell_running("nu", "a b")
		handed := strings.has_suffix(line, "-Command a b") || strings.has_suffix(line, "/K a b")
		testing.expect(t, handed)
	} else {
		testing.expect_value(t, shell_running("zsh -l", "a b"), "a b; exec zsh -l")
	}
}
