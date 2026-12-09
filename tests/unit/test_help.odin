package test_wayu

import wayu "../../src"
import "core:slice"
import "core:testing"

@(test)
test_help_wrap_breaks_at_words_by_display_width :: proc(t: ^testing.T) {
	lines := wayu.help_wrap("one two three four", 9, context.temp_allocator)
	testing.expect(t, slice.equal(lines, []string{"one two", "three", "four"}))

	// A word longer than the width is cut; empty text is one empty line.
	long := wayu.help_wrap("a /usr/local/share b", 6, context.temp_allocator)
	testing.expect(t, slice.equal(long, []string{"a", "/usr/l", "ocal/s", "hare b"}))
	empty := wayu.help_wrap("", 10, context.temp_allocator)
	testing.expect(t, slice.equal(empty, []string{""}))

	// Wide characters count two columns.
	wide := wayu.help_wrap("日本 語", 4, context.temp_allocator)
	testing.expect(t, slice.equal(wide, []string{"日本", "語"}))
}
