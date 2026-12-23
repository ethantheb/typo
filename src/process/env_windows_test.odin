#+build windows
package process

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"


// A variable read while another thread makes it longer and shorter: one value
// or the other, never a crash. One not set is ""
@(test)
test_env_value_while_it_changes :: proc(t: ^testing.T) {
	NAME :: "TYPO_TEST_CHANGING"
	Change :: struct {
		short, long: string,
		stop:        bool,
	}
	change := Change {
		short = strings.repeat("s", 3000, context.temp_allocator),
		long  = strings.repeat("l", 9000, context.temp_allocator),
	}
	_ = os.set_env(NAME, change.short)

	changer := thread.create_and_start_with_poly_data(&change, proc(c: ^Change) {
		for !sync.atomic_load(&c.stop) {
			_ = os.set_env(NAME, c.long)
			_ = os.set_env(NAME, c.short)
			free_all(context.temp_allocator)
		}
	})

	other, longer := 0, 0
	for _ in 0 ..< 20_000 {
		value := env_value(NAME)
		switch value {
		case change.long:  longer += 1
		case change.short:
		case:              other += 1
		}
		delete(value)
	}
	sync.atomic_store(&change.stop, true)
	thread.destroy(changer)
	_ = os.unset_env(NAME)

	testing.expect_value(t, other, 0)
	testing.expect(t, longer > 0, "it never changed while it was read")
	testing.expect_value(t, env_value(NAME, context.temp_allocator), "")
}
