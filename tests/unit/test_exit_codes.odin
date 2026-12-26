package test_wayu

import wayu "../../src"
import "core:testing"

// ============================================================================
// Exit Code Constants Tests
// ============================================================================

@(test)
test_exit_code_constants_values :: proc(t: ^testing.T) {
	testing.expect_value(t, wayu.EXIT_SUCCESS, 0)
	testing.expect_value(t, wayu.EXIT_GENERAL, 1)
	testing.expect_value(t, wayu.EXIT_FAILURE, 1)
	testing.expect_value(t, wayu.EXIT_USAGE, 64)
	testing.expect_value(t, wayu.EXIT_DATAERR, 65)
	testing.expect_value(t, wayu.EXIT_NOINPUT, 66)
	testing.expect_value(t, wayu.EXIT_UNAVAILABLE, 69)
	testing.expect_value(t, wayu.EXIT_OSERR, 71)
	testing.expect_value(t, wayu.EXIT_CANTCREAT, 73)
	testing.expect_value(t, wayu.EXIT_IOERR, 74)
	testing.expect_value(t, wayu.EXIT_NOPERM, 77)
	testing.expect_value(t, wayu.EXIT_CONFIG, 78)
	testing.expect_value(t, wayu.EXIT_EXEC_NOT_RUNNABLE, 126)
	testing.expect_value(t, wayu.EXIT_EXEC_NOT_FOUND, 127)
}
