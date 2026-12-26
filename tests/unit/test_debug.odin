package test_wayu

import wayu "../../src"
import "core:os"
import "core:testing"

@(test)
test_debug_function :: proc(t: ^testing.T) {
	output := captured_output(t, proc() {
		os.unset_env("WAYU_DEBUG")
		wayu.debug("unrequested")
		os.set_env("WAYU_DEBUG", "1")
		wayu.debug("requested %d", 42)
	})
	testing.expect_value(t, output, "[DEBUG] --- requested 42\n" if ODIN_DEBUG else "")
}
