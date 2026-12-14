package test_wayu

import wayu "../../src"
import "core:strings"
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

@(test)
test_capture_overflow_text_explains_streaming :: proc(t: ^testing.T) {
	testing.expect_value(t, wayu.native_size_text(1 << 30), "1 GiB")
	testing.expect_value(t, wayu.native_size_text(8192), "8 KiB")
	testing.expect_value(t, wayu.native_size_text(10000), "10000 bytes")

	text := wayu.native_capture_overflow_text("seq 1 100000", 1 << 30)
	testing.expect(t, strings.has_prefix(text, "wayu: $(seq 1 100000) printed more than 1 GiB"))
	testing.expect(t, strings.contains(text, "seq 1 100000 | grep pattern | head -n 20"))
	testing.expect(t, strings.contains(text, "seq 1 100000 | each"))
	testing.expect(t, strings.contains(text, "capture_bytes = 4294967296"))

	// A pipeline is used as it is.
	text = wayu.native_capture_overflow_text("git log --stat | grep src/", 8192)
	testing.expect(
		t,
		strings.contains(text, "git log --stat | grep src/ | grep pattern | head -n 20"),
	)

	// A compound substitution is shown in full, wrapped in a function so the
	// whole of it feeds the pipe.
	text = wayu.native_capture_overflow_text("cat a; cat b", 8192)
	testing.expect(t, strings.has_prefix(text, "wayu: $(cat a; cat b) printed more than 8 KiB"))
	testing.expect(t, strings.contains(text, "produce() { cat a; cat b; }"))
	testing.expect(t, strings.contains(text, "produce | grep pattern | head -n 20"))
	text = wayu.native_capture_overflow_text("cat a; cat b;", 8192)
	testing.expect(t, strings.contains(text, "produce() { cat a; cat b; }"))

	// Several lines keep their lines in the function, and read as one line
	// in the first sentence.
	text = wayu.native_capture_overflow_text("\n  cat a\n  cat b\n", 8192)
	testing.expect(t, strings.has_prefix(text, "wayu: $(cat a; cat b) printed"))
	testing.expect(t, strings.contains(text, "    produce() {\n      cat a\n      cat b\n    }\n"))
}

@(test)
test_capture_bytes_defaults_to_one_gib :: proc(t: ^testing.T) {
	s: wayu.Native_Session
	wayu.native_resource_limits(&s)
	testing.expect_value(t, s.capture_bytes, 1 << 30)
}
