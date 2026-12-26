package test_wayu

import wayu "../../src"
import "core:testing"

@(test)
test_completion_preserves_following_pipeline :: proc(t: ^testing.T) {
	line := `cat "two words"|sort`
	testing.expect_value(t, wayu.native_completion_end(line, 7, '"'), 15)
	testing.expect_value(t, wayu.native_completion_end(`cat two\ words next`, 5, 0), 14)
}

@(test)
test_completion_refuses_nested_command_substitution :: proc(t: ^testing.T) {
	s: wayu.Native_Session
	for text in ([]string{`$(echo unsafe)`, `${WAYU_NO_SUCH_VAR:-$(echo unsafe)}`, `$((1+1))`}) {
		parts := wayu.shell_parse_statements(text, .POSIX, true)
		defer wayu.shell_statements_destroy(&parts)

		_, ok := wayu.native_expand(parts[0].tokens[0].word, 0, s = &s, preview = true)
		testing.expect(t, !ok, text)
	}
}
