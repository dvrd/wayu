package test_wayu

import wayu "../../src"
import "core:testing"

@(test)
test_continuation_for_unfinished_if :: proc(t: ^testing.T) {
	testing.expect(t, wayu.native_incomplete("if true; then"))
	testing.expect(t, !wayu.native_incomplete("if true; then echo yes; fi"))
}

@(test)
test_native_paste_normalize :: proc(t: ^testing.T) {
	testing.expect_value(t, wayu.native_paste_normalize("a\rb"), "a\nb")
	testing.expect_value(t, wayu.native_paste_normalize("a\r\nb"), "a\nb")
	testing.expect_value(t, wayu.native_paste_normalize("a\n\rb"), "a\n\nb")
	testing.expect_value(t, wayu.native_paste_normalize("plain"), "plain")
	testing.expect_value(t, wayu.native_paste_normalize(""), "")
}
