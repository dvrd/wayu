package test_wayu

import wayu "../../src"
import "core:testing"

// The fail-stop wrapper passes successful allocations through unchanged; a
// failed one exits the process (tests/fault/sweep.py covers that path).
@(test)
test_fail_stop_passes_allocations_through :: proc(t: ^testing.T) {
	stop := wayu.Fail_Stop {
		backing = context.allocator,
	}
	allocator := wayu.fail_stop_allocator(&stop)
	values := make([dynamic]int, allocator)
	defer delete(values)
	for i in 0 ..< 1000 {
		append(&values, i)
	}
	testing.expect_value(t, len(values), 1000)
	testing.expect_value(t, values[999], 999)
}
