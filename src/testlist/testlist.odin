package testlist

import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// A test binary's own list of its tests, for build.py, which splits a slow
// package's tests over several processes and must miss none. The list is the
// array the compiler hands to Odin's test runner, so it has exactly the tests
// that were built. The runner can't print it, and it has no name to refer to:
// it is found in the binary's data by one of its entries

// Names the file the list is written to, a test a line; not set in a normal run
FILE_ENV :: "TYPO_TEST_LIST"


// The body of a package's test `self`, named `name`: checks that the list is
// found, and writes it when build.py asks for it
report :: proc(t: ^testing.T, self: testing.Test_Signature, name: string) {
	when ODIN_OS != .Windows do return // not split there

	tests := all_tests(self, name)
	testing.expect(t, len(tests) > 0, "the runner's list of tests wasn't found")

	path := os.get_env(FILE_ENV, context.temp_allocator)
	if path == "" do return

	names := make([]string, len(tests), context.temp_allocator)
	for test, i in tests do names[i] = test.name
	slice.sort(names)

	text := strings.join(names, "\n", context.temp_allocator)
	err := os.write_entire_file(path, transmute([]u8)text)
	testing.expect(t, err == nil, "the list of tests can't be written")
}


// The runner's tests, found by the entry of `self` in the binary's data; nil
// if it isn't there
@(private)
all_tests :: proc(self: testing.Test_Signature, name: string) -> []testing.Internal_Test {
	for section in ([]string{".data", ".bss"}) {
		tests := tests_in(image_section(section), self, name)
		if len(tests) > 0 do return tests
	}
	return nil
}


@(private = "file")
tests_in :: proc(
	data: []u8,
	self: testing.Test_Signature,
	name: string,
) -> []testing.Internal_Test {
	words := slice.reinterpret([]uintptr, data)
	STRIDE :: size_of(testing.Internal_Test) / size_of(uintptr)

	for at in 0 ..< len(words) - STRIDE + 1 {
		mine := (^testing.Internal_Test)(&words[at])
		if mine.p != self || !same_text(mine.name, name) {
			continue
		}

		// Its neighbors, as far as they are tests of its package
		first, end := at, at + STRIDE
		for first >= STRIDE && is_test(&words[first - STRIDE], mine.pkg) {
			first -= STRIDE
		}
		for end + STRIDE <= len(words) && is_test(&words[end], mine.pkg) {
			end += STRIDE
		}
		return slice.reinterpret([]testing.Internal_Test, words[first:end])
	}
	return nil
}


// Whether what is at `at` is a test of the package
@(private = "file")
is_test :: proc(at: rawptr, pkg: string) -> bool {
	test := (^testing.Internal_Test)(at)
	return test.p != nil && len(test.name) > 0 && same_text(test.pkg, pkg)
}


// Whether `s`, which may be anything, is `text`: read only if it is that long
// and in the binary, where the compiler's strings are
@(private = "file")
same_text :: proc(s, text: string) -> bool {
	if len(s) != len(text) || !in_image(raw_data(s), len(s)) {
		return false
	}
	return s == text
}
