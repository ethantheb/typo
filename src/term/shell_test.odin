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
			`pwsh -NoLogo -NoExit -Command "npm install -g x"`,
		)
		cmd := shell_running(`C:\Windows\cmd.exe`, "a b")
		testing.expect_value(t, cmd, `C:\Windows\cmd.exe /S /K "a b"`)
		cmd = shell_running("cmd /q /K prompt $G", "a b")
		testing.expect_value(t, cmd, "cmd /q /K prompt $G & a b")

		// A quoted program with spaces in its path, and quoted arguments
		quoted := `"C:\Program Files\x\x.exe" --to "C:\a b\" y\\`
		testing.expect_value(
			t,
			shell_running("pwsh", quoted),
			`pwsh -NoExit -Command "& \"C:\Program Files\x\x.exe\" --to \"C:\a b\\\" y\\\\"`,
		)
		testing.expect_value(
			t,
			shell_running("cmd", quoted),
			`cmd /S /K ""C:\Program Files\x\x.exe" --to "C:\a b\" y\\"`,
		)

		// A shell it can't hand a command to: the default shell runs it
		line := shell_running("nu", "a b")
		handed := strings.has_suffix(line, `-Command "a b"`) || strings.has_suffix(line, `/K "a b"`)
		testing.expect(t, handed)
	} else {
		testing.expect_value(t, shell_running("zsh -l", "a b"), "a b; exec zsh -l")
	}
}


// A command typo writes: its program by its path, then each argument one word
// for the shell whatever it holds (branches named a&calc, x;calc, $(calc)),
// then its words as written. cmd can't quote ", % or !: refused
@(test)
test_shell_command_text :: proc(t: ^testing.T) {
	args := []string{"push", "a&calc", "x;calc", "$(calc)", "it's", "‘q’", `C:\a b\`}

	when ODIN_OS == .Windows {
		git := Shell_Command{program = `C:\Program Files\Git\cmd\git.exe`, args = args}
		text, ok := shell_command_text("pwsh -NoLogo", git)
		testing.expect(t, ok)
		want := `& 'C:\Program Files\Git\cmd\git.exe' 'push' 'a&calc' 'x;calc' '$(calc)' ` +
			`'it''s' '‘‘q’’' 'C:\a b\'`
		testing.expect_value(t, text, want)

		text, ok = shell_command_text("cmd /q", git)
		testing.expect(t, ok)
		want = `"C:\Program Files\Git\cmd\git.exe" "push" "a&calc" "x;calc" "$(calc)" ` +
			`"it's" "‘q’" "C:\a b\\"`
		testing.expect_value(t, text, want)

		for arg in ([]string{"a%PATH%", "a!b", `a"b`, "a\nb"}) {
			c := Shell_Command{program = `C:\git.exe`, args = {arg}}
			_, ok = shell_command_text("cmd", c)
			testing.expectf(t, !ok, "cmd took %q", arg)
		}

		npm := Shell_Command{program = `C:\node\npm.cmd`, words = " install -g x"}
		text, _ = shell_command_text("cmd", npm)
		testing.expect_value(t, text, `"C:\node\npm.cmd" install -g x`)
	} else {
		git := Shell_Command{program = "/usr/bin/git", args = args}
		text, ok := shell_command_text("zsh", git)
		testing.expect(t, ok)
		want := `'/usr/bin/git' 'push' 'a&calc' 'x;calc' '$(calc)' 'it'\''s' '‘q’' 'C:\a b\'`
		testing.expect_value(t, text, want)
	}
}

