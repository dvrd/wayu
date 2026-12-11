package wayu

import "base:intrinsics"
import "core:c"
import "core:sys/posix"

// ============================================================================
// Terminal restore registry
// ============================================================================
//
// One saved terminal state for whichever raw mode is active: the CLI picker
// and hidden input (fuzzy.odin), the TUI (tui_io.odin) and the native line
// editor (native_editor.odin) each register here after switching the terminal
// out of its cooked modes, and unregister when they put it back. wayu_exit,
// the atexit handler and the fatal-signal handlers call terminal_raw_restore,
// so an exit or a signal while any of them owns the terminal leaves the
// user's shell in its cooked modes.
//
// Async-signal-safe: enter/leave are plain stores published by an atomic
// depth counter; restore uses only tcsetattr and write. Nesting (a picker
// opened while the editor is raw) keeps the outermost saved state, the
// cooked modes: only depth 0 -> 1 stores state.

@(private = "file")
terminal_depth: int

@(private = "file")
terminal_fd: posix.FD = -1

@(private = "file")
terminal_saved: posix.termios

// Where terminal_raw_restore writes terminal_leave_seq (-1: nowhere).
@(private = "file")
terminal_out: posix.FD = -1

// A string constant (e.g. "\x1b[?2004l") undoing what the raw-mode user
// switched on besides termios; "" for none.
@(private = "file")
terminal_leave_seq: string

// Register `saved` (the modes on `fd` before raw mode) as the state to
// restore. Call it after the tcsetattr into raw mode succeeded.
terminal_raw_enter :: proc "contextless" (
	fd: posix.FD,
	saved: posix.termios,
	out: posix.FD = -1,
	leave_seq := "",
) {
	depth := intrinsics.atomic_load(&terminal_depth)
	if depth == 0 {
		terminal_fd = fd
		terminal_saved = saved
		terminal_out = out
		terminal_leave_seq = leave_seq
	}
	intrinsics.atomic_store(&terminal_depth, depth + 1)
}

// Drop one registration (no tcsetattr: the caller restored its own modes).
// A no-op once terminal_raw_restore ran.
terminal_raw_leave :: proc "contextless" () {
	depth := intrinsics.atomic_load(&terminal_depth)
	if depth > 0 {
		intrinsics.atomic_store(&terminal_depth, depth - 1)
	}
}

// Put back the outermost registered modes and write its leave sequence, at
// most once per registration; a no-op when nothing is registered.
terminal_raw_restore :: proc "contextless" () {
	if intrinsics.atomic_exchange(&terminal_depth, 0) <= 0 {
		return
	}
	posix.tcsetattr(terminal_fd, .TCSANOW, &terminal_saved)
	if terminal_out >= 0 && len(terminal_leave_seq) > 0 {
		write_all_fd(terminal_out, terminal_leave_seq)
	}
}

// The window size of the terminal on `fd` (ioctl TIOCGWINSZ); ok is false when
// the ioctl fails (fd is not a terminal). Callers keep their own fallbacks and
// minimum sizes.
terminal_size :: proc(fd: posix.FD) -> (cols, rows: int, ok: bool) {
	ws: winsize
	if ioctl(c.int(fd), TIOCGWINSZ, &ws) != 0 {
		return 0, 0, false
	}
	return int(ws.ws_col), int(ws.ws_row), true
}
