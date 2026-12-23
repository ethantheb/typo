#+build windows
package term

import "core:strings"
import "core:testing"
import "core:time"

import "../process"


// The shell setting with its program's full path, kept once looked up; the
// default shell's for ""
@(test)
test_shell_resolved :: proc(t: ^testing.T) {
	system := process.system_folder()
	cmd := strings.concatenate({system, `\cmd.exe /q`}, context.temp_allocator)
	line := shell_resolved("cmd /q")
	testing.expect(t, strings.equal_fold(line, cmd), line)

	// Looked up on a thread: a terminal starting reads it from what is kept
	shell_prefetch("cmd /d")
	start := time.tick_now()
	for !shell_known("cmd /d") && time.tick_since(start) < 5 * time.Second {
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, shell_known("cmd /d"), "the thread didn't look it up")
	testing.expect(t, strings.has_suffix(shell_resolved("cmd /d"), `\cmd.exe /d`))

	// A shell started here has its line as it is until then: its thread looks
	testing.expect_value(t, shell_for_spawn("cmd /a"), "cmd /a")
	testing.expect(t, !shell_known("cmd /a"), "it was looked up")
	testing.expect(t, strings.has_suffix(shell_for_spawn("cmd /d"), `\cmd.exe /d`))
	testing.expect(t, !shell_pending("cmd /d"))

	program, _ := process.command_program(shell_resolved(""))
	testing.expect(t, strings.contains(program, `\`), program)
}
