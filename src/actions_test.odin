package editor

import "core:strings"
import "core:sync"
import "core:testing"

// Deferred actions: one waits at a time; another asked for meanwhile is
// dropped, and what it owns freed (the tracking allocator sees a leak)


@(test)
test_defer_action_keeps_the_first :: proc(t: ^testing.T) {
	sync.guard(&app_state_lock)
	testing.expect(t, g.pending == nil)

	testing.expect(t, defer_action(Open_File(strings.clone("C:/first.txt"))))
	paths := make([]string, 2)
	paths[0] = strings.clone("C:/a.txt")
	paths[1] = strings.clone("C:/b.txt")
	testing.expect(t, !defer_action(Open_Files{paths = paths}))
	testing.expect(t, !defer_action(Open_Folder(strings.clone("C:/folder"))))

	first, is_open := g.pending.(Open_File)
	testing.expect(t, is_open && string(first) == "C:/first.txt")

	action_destroy(g.pending)
	g.pending = nil
}
