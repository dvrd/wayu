package test_wayu

import wayu "../../src"
import "core:fmt"
import "core:os"
import "core:sys/posix"
import "core:testing"

@(test)
test_terminal_size_from_environment :: proc(t: ^testing.T) {
	// With stdout on a pipe, environment dimensions should win, even
	// for terminals smaller than the 80x24 fallback.
	out := captured_output(t, proc() {
		os.set_env("COLUMNS", "37")
		os.set_env("LINES", "9")
		w, h, ok := wayu.get_terminal_size()
		fmt.printfln("%dx%d %v", w, h, ok)
	})
	testing.expect_value(t, out, "37x9 true\n")
}

@(test)
test_alt_screen_buffer :: proc(t: ^testing.T) {
	out := captured_output(t, proc() {
		wayu.enter_alt_screen()
		wayu.exit_alt_screen()
	})
	testing.expect_value(t, out, "\x1b[?1049h\x1b[?1049l")
}

@(test)
test_signal_handler :: proc(t: ^testing.T) {
	out := captured_output(t, proc() {
		wayu.setup_resize_handler()
		act: posix.sigaction_t
		if posix.sigaction(posix.Signal(wayu.SIGWINCH), nil, &act) == .OK &&
		   rawptr(act.sa_handler) == rawptr(wayu.sigwinch_handler) {
			fmt.print("installed")
		}
	})
	testing.expect_value(t, out, "installed")
}

@(test)
test_tui_lifecycle :: proc(t: ^testing.T) {
	out := captured_output(t, proc() {
		wayu.tui_lifecycle_init()
		wayu.tui_lifecycle_cleanup()
	})
	testing.expect_value(
		t,
		out,
		"\x1b[?1049h\x1b[?25l\x1b[?2004h\x1b[2J\x1b[H\x1b[?2004l\x1b[?25h\x1b[?1049l",
	)
}
