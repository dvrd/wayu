package test_wayu

import wayu "../../src"
import "core:log"
import "core:sys/posix"
import "core:testing"

// The restore registry keeps the outermost saved modes when raw modes nest,
// restores them once, and writes the registered leave sequence.
@(test)
test_terminal_registry_restores_outermost :: proc(t: ^testing.T) {
	master := posix.posix_openpt({.RDWR, .NOCTTY})
	if master < 0 {
		log.info("skipped: no pseudo-terminal available")
		return
	}
	defer posix.close(master)

	if posix.grantpt(master) != .OK || posix.unlockpt(master) != .OK {
		log.info("skipped: grantpt/unlockpt failed")
		return
	}

	slave := posix.open(posix.ptsname(master), {.RDWR, .NOCTTY})
	if slave < 0 {
		log.info("skipped: cannot open the pty slave")
		return
	}
	defer posix.close(slave)

	cooked: posix.termios
	if !testing.expect(t, posix.tcgetattr(slave, &cooked) == .OK) do return
	testing.expect(t, .ICANON in cooked.c_lflag, "a new pty starts canonical")

	// Outer raw mode (the editor), then a nested one (a picker).
	outer := cooked
	outer.c_lflag -= {.ECHO, .ICANON}
	testing.expect(t, posix.tcsetattr(slave, .TCSANOW, &outer) == .OK)
	wayu.terminal_raw_enter(slave, cooked, slave, "\x1b[?2004l")
	inner := outer
	inner.c_lflag -= {.ISIG}
	testing.expect(t, posix.tcsetattr(slave, .TCSANOW, &inner) == .OK)
	wayu.terminal_raw_enter(slave, outer)
	wayu.terminal_raw_leave()
	wayu.terminal_raw_restore()

	got: posix.termios
	testing.expect(t, posix.tcgetattr(slave, &got) == .OK)
	testing.expect(t, .ICANON in got.c_lflag, "restore puts back the outermost modes")
	testing.expect(t, .ECHO in got.c_lflag, "restore puts back the outermost modes")
	testing.expect(t, .ISIG in got.c_lflag, "restore puts back the outermost modes")

	// The outermost registration's leave sequence reached the terminal.
	fds := [1]posix.pollfd{{fd = master, events = {.IN}}}
	buf: [64]u8
	n := 0
	for n < len("\x1b[?2004l") && posix.poll(raw_data(fds[:]), 1, 1000) > 0 {
		r := posix.read(master, raw_data(buf[n:]), uint(len(buf) - n))
		if r <= 0 do break
		n += int(r)
	}
	testing.expect_value(t, string(buf[:n]), "\x1b[?2004l")

	// Restore runs once: after it, restore and leave do nothing.
	testing.expect(t, posix.tcsetattr(slave, .TCSANOW, &outer) == .OK)
	wayu.terminal_raw_restore()
	wayu.terminal_raw_leave()
	testing.expect(t, posix.tcgetattr(slave, &got) == .OK)
	testing.expect(t, .ICANON not_in got.c_lflag, "a second restore is a no-op")
}

@(test)
test_terminal_size_needs_a_terminal :: proc(t: ^testing.T) {
	fds: [2]posix.FD
	if !testing.expect(t, posix.pipe(&fds) == .OK) do return
	defer posix.close(fds[0])

	defer posix.close(fds[1])

	_, _, ok := wayu.terminal_size(fds[0])
	testing.expect(t, !ok, "a pipe has no window size")

	master := posix.posix_openpt({.RDWR, .NOCTTY})
	if master < 0 {
		log.info("skipped: no pseudo-terminal available")
		return
	}
	defer posix.close(master)

	if posix.grantpt(master) != .OK || posix.unlockpt(master) != .OK {
		log.info("skipped: grantpt/unlockpt failed")
		return
	}

	slave := posix.open(posix.ptsname(master), {.RDWR, .NOCTTY})
	if slave < 0 {
		log.info("skipped: cannot open the pty slave")
		return
	}
	defer posix.close(slave)

	_, _, ok = wayu.terminal_size(slave)
	testing.expect(t, ok, "a pseudo-terminal has a window size")
}
