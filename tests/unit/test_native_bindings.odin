package test_wayu

import wayu "../../src"
import "core:sys/posix"
import "core:testing"

@(test)
test_local_binding_overwrite_and_forget :: proc(t: ^testing.T) {
	s: wayu.Native_Session
	defer delete(s.locals)

	wayu.native_store(&s.locals, "answer", "old")
	wayu.native_store(&s.locals, "answer", "new")
	testing.expect_value(t, wayu.native_value(&s, "answer"), "new")
	wayu.native_forget(&s.locals, "answer")
	testing.expect(t, "answer" not_in s.locals)
}

@(test)
test_capture_accounting :: proc(t: ^testing.T) {
	testing.expect(t, wayu.native_capture_fits(8192, 8191, 1))
	testing.expect(t, !wayu.native_capture_fits(8192, 8191, 2))
	testing.expect(t, !wayu.native_capture_fits(max(int), max(int) - 1, 2))
	testing.expect(t, wayu.native_capture_fits(0, 8192, 8192))
}

// A forked child that already leads its group (the parent's setpgid won the
// race) reports success instead of failing.
@(test)
test_lead_own_group_accepts_existing_group :: proc(t: ^testing.T) {
	pid := posix.fork()
	if pid == 0 {
		posix.setpgid(0, 0)
		posix._exit(0 if wayu.native_lead_own_group() && posix.getpgrp() == posix.getpid() else 1)
	}

	testing.expect(t, pid > 0)
	status: i32
	testing.expect_value(t, posix.waitpid(pid, &status, {}), pid)
	testing.expect(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0)
}
