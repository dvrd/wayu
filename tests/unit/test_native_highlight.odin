package test_wayu

import wayu "../../src"
import "core:testing"

@(test)
test_native_region_rgb_and_attributes :: proc(t: ^testing.T) {
	testing.expect_value(t, wayu.native_region_style("bold,fg=#0102ff"), "\x1b[1;38;2;1;2;255m")
	testing.expect_value(t, wayu.native_region_style("fg=#zzzzzz"), "")
}

@(test)
test_native_highlight_negation :: proc(t: ^testing.T) {
	styles: wayu.Native_Highlight_Styles
	s := wayu.Native_Session {
		highlight = &styles,
	}

	h := wayu.native_highlight_init(&s)
	wayu.native_highlight_line(&h, &s, "! false")
	testing.expect_value(t, int(h.colors[0]), wayu.highlight_style_index("reserved-word") + 1)
	testing.expect_value(t, int(h.colors[2]), wayu.highlight_style_index("builtin") + 1)
}
