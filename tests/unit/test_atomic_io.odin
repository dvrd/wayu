package test_wayu

import wayu "../../src"
import "core:testing"

@(test)
test_atomic_write_missing_parent :: proc(t: ^testing.T) {
	path := test_tmp("absent-parent/entry")
	testing.expect(t, wayu.write_file_atomic(path, {1, 2}) != nil)
}

@(test)
test_config_lock_wait_limit :: proc(t: ^testing.T) {
	for c in ([]struct {
			value:   string,
			seconds: int,
			ok:      bool,
		} {
			{"", 60, true},
			{"0", 0, true},
			{"15", 15, true},
			{"86400", 86400, true},
			{"86401", 60, false},
			{"-1", 60, false},
			{"1.5", 60, false},
			{" 5", 60, false},
			{"soon", 60, false},
			{"99999999999999999999", 60, false},
		}) {
		n, ok := wayu.config_lock_wait_limit(c.value)
		testing.expect_value(t, n, c.seconds)
		testing.expect_value(t, ok, c.ok)
	}
}
