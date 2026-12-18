#+build !windows
package process

import "core:fmt"
import "core:os"
import "core:testing"


// A folder on PATH that isn't absolute, or an empty entry, would be read from
// the current folder: the lookup leaves them out
@(test)
test_relative_path_folders_are_skipped :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir := fmt.tprintf("%s/typo-planted-relative-%d", tmp, os.get_pid())
	_ = os.remove_all(dir)
	defer os.remove_all(dir)
	_ = os.make_directory_all(fmt.tprintf("%s/tools", dir))
	planted := fmt.tprintf("%s/tools/typo_planted", dir)
	_ = os.write_entire_file(planted, transmute([]u8)string("#!/bin/sh\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/typo_planted", dir), transmute([]u8)string(""))

	old_cwd := os.get_working_directory(context.temp_allocator) or_else ""
	old_path := os.get_env("PATH", context.temp_allocator)
	_ = os.set_working_directory(dir)
	_ = os.set_env("PATH", fmt.tprintf("tools::%s", old_path))
	found := find_executable("typo_planted", context.temp_allocator)
	_ = os.set_env("PATH", old_path)
	_ = os.set_working_directory(old_cwd)

	testing.expect_value(t, found, "")
}
