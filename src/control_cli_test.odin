package editor

import "core:testing"

// typo ctl's command-line side: text piped to `typo ctl git message -`


@(test)
test_piped_text_drops_a_byte_order_mark :: proc(t: ^testing.T) {
	Case :: struct {
		data, want: string,
	}
	cases := [?]Case {
		{"\xEF\xBB\xBFFix the build\r\n", "Fix the build"},
		{"\xEF\xBB\xBFSubject\r\n\r\nBody\r\n", "Subject\r\n\r\nBody"},
		{"Fix the build\n", "Fix the build"},
		{"Keeps \xEF\xBB\xBF inside", "Keeps \xEF\xBB\xBF inside"},
		{"\xEF\xBB\xBF", ""},
		{"", ""},
	}

	for c in cases {
		got := piped_text(c.data)
		testing.expectf(t, got == c.want, "%q: got %q, want %q", c.data, got, c.want)
	}
}


// `typo ctl plugin`: every "-" is the text piped in, read once; a --timeout
// without seconds says so
@(test)
test_plugin_command_reads_stdin_once :: proc(t: ^testing.T) {
	stdin_reads = 0
	args := []string{"p2", "send", "-", "and", "-"}
	r, problem := parse_plugin_command({cmd = "plugin"}, args, fake_stdin)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, stdin_reads, 1)
	testing.expect_value(t, r.plugin, "send")
	testing.expect_value(t, len(r.words), 3)
	if len(r.words) == 3 {
		testing.expect_value(t, r.words[0], "piped text")
		testing.expect_value(t, r.words[1], "and")
		testing.expect_value(t, r.words[2], "piped text")
	}

	// Without a "-" nothing is read
	stdin_reads = 0
	_, _ = parse_plugin_command({cmd = "plugin"}, {"p2", "status"}, fake_stdin)
	testing.expect_value(t, stdin_reads, 0)

	_, problem = parse_plugin_command({cmd = "plugin"}, {"--timeout"}, fake_stdin)
	testing.expect_value(t, problem, "--timeout takes seconds")
	_, problem = parse_plugin_command({cmd = "plugin"}, {"--wait", "p2"}, fake_stdin)
	testing.expect_value(t, problem, `plugin doesn't take "--wait" before the pane`)
	free_all(context.temp_allocator)
}


@(private = "file")
stdin_reads: int


@(private = "file")
fake_stdin :: proc() -> string {
	stdin_reads += 1
	return "piped text"
}
