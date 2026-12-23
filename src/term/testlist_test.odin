package term

import "core:testing"

import "../testlist"


// The package's tests, for build.py, which runs them in several processes
@(test)
test_every_test_listed :: proc(t: ^testing.T) {
	testlist.report(t, test_every_test_listed, #procedure)
}
