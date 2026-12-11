package test_wayu

import wayu "../../src"
import "core:testing"

// ============================================================================
// Basic style tests
// ============================================================================

// ============================================================================
// Width / layout tests
// ============================================================================

@(test)
test_visible_width_plain :: proc(t: ^testing.T) {
	testing.expect_value(t, wayu.visible_width("Hello"), 5)
	testing.expect_value(t, wayu.visible_width("Test"), 4)
	testing.expect_value(t, wayu.visible_width(""), 0)
}

@(test)
test_visible_width_ansi :: proc(t: ^testing.T) {
	colored := "\x1b[31mRed\x1b[0m"
	testing.expect_value(t, wayu.visible_width(colored), 3)
}

@(test)
test_visible_width_emoji :: proc(t: ^testing.T) {
	emoji := "✓"
	width := wayu.visible_width(emoji)
	testing.expect(t, width > 0, "Emoji should have positive width")
}

@(test)
test_visual_width :: proc(t: ^testing.T) {
	testing.expect_value(t, wayu.visual_width("Hello"), 5)
	testing.expect(t, wayu.visual_width("✓") > 0, "Emoji should have positive width")
}


@(test)
test_get_rune_width :: proc(t: ^testing.T) {
	testing.expect_value(t, wayu.get_rune_width('a'), 1)
	testing.expect_value(t, wayu.get_rune_width(' '), 1)
	testing.expect(t, wayu.get_rune_width('\x00') == 0, "Control char should be zero width")
}
