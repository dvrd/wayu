package wayu

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"
import "core:sys/posix"

NATIVE_METRICS :: #config(WAYU_NATIVE_METRICS, false)

native_value :: proc(s: ^Native_Session, name: string) -> string {
	if s != nil {
		if value, ok := s.locals[name]; ok {
			return value
		}
	}

	return os.get_env(name, context.temp_allocator)
}

native_store :: proc(table: ^map[string]string, key, value: string) {
	copy := strings.clone(value)
	if old, ok := table^[key]; ok {
		ptr := &table^[key]
		ptr^ = copy
		delete(old)
	} else {
		table^[strings.clone(key)] = copy
	}
}

native_forget :: proc(table: ^map[string]string, key: string) {
	owned_key, value := delete_key(table, key)
	if NATIVE_METRICS {
		if len(owned_key) > 0 {
			fmt.eprintfln("wayu-local-release bytes=%d", len(value))
		}
	}

	delete(owned_key)
	delete(value)
}

native_assignment :: proc(w: ShellWord) -> bool {
	name, eq, _ := strings.partition(w.text, "=")
	if eq == "" || !is_shell_var_name(name) {
		return false
	}

	for active in w.active[:len(name) + 1] {
		if !active {
			return false
		}
	}

	return true
}

native_assign :: proc(s: ^Native_Session, key, value: string) {
	if NATIVE_METRICS {
		digest := hash.fnv64a(transmute([]u8)value)
		fmt.eprintfln("wayu-assignment bytes=%d fnv64a=%016x", len(value), digest)
	}

	if _, ok := os.lookup_env(key, context.temp_allocator); ok {
		_ = os.set_env(key, value)
	} else {
		native_store(&s.locals, key, value)
	}
}

Native_Binding :: struct {
	key, env, local:    string,
	had_env, had_local: bool,
}

native_bind :: proc(s: ^Native_Session, key, value: string) -> Native_Binding {
	env, had_env := os.lookup_env(key, context.temp_allocator)
	local, had_local := s.locals[key]
	saved := Native_Binding {
		key,
		env,
		strings.clone(local, context.temp_allocator),
		had_env,
		had_local,
	}

	native_forget(&s.locals, key)
	_ = os.set_env(key, value)
	return saved
}

native_restore :: proc(s: ^Native_Session, saved: []Native_Binding) {
	#reverse for b in saved {
		if b.had_env {
			_ = os.set_env(b.key, b.env)
		} else {
			_ = os.unset_env(b.key)
		}

		native_forget(&s.locals, b.key)
		if b.had_local {
			native_store(&s.locals, b.key, b.local)
		}
	}
}

native_capture_fits :: proc(limit, used, incoming: int) -> bool {
	return limit == 0 || (used <= limit && incoming <= limit - used)
}

// Only the forked evaluator installs this handler, after it owns a process group.
// A descendant may temporarily mask Ctrl+C across fork and keep stdout open.
// Notify the collector before terminating the group, including the evaluator.
Capture_Notice :: enum u8 {
	None,
	Sensitive,
	Overflow,
	Interrupted,
	Suspended,
}

capture_interrupt_fd: posix.FD
capture_interrupt_group: posix.pid_t

native_capture_interrupt :: proc "c" (sig: posix.Signal) {
	// The interrupted code reads errno after this returns.
	saved_errno := posix.errno()
	defer posix.errno(saved_errno)

	token := Capture_Notice.Suspended if sig == .SIGTSTP else Capture_Notice.Interrupted
	_ = posix.write(capture_interrupt_fd, auto_cast &token, 1)
	_ = posix.kill(-capture_interrupt_group, .SIGKILL)
}

// Make the calling (just forked) process lead its own process group. The
// parent calls setpgid(pid, pid) too, and on macOS the two calls racing can
// fail with EPERM in the child (about 1 in 300 substitutions under load):
// what matters is the outcome, so a group already led by this process
// counts, and a failure is retried a bounded number of times.
native_lead_own_group :: proc "contextless" () -> bool {
	for _ in 0 ..< 1000 {
		if posix.setpgid(0, 0) == .OK || posix.getpgrp() == posix.getpid() {
			return true
		}

		posix.sched_yield()
	}

	return posix.getpgrp() == posix.getpid()
}

// A byte count as the largest whole binary unit: "1 GiB", "8 KiB", "10000 bytes".
native_size_text :: proc(n: int) -> string {
	units := [?]struct {
		size: int,
		name: string,
	}{{1 << 40, "TiB"}, {1 << 30, "GiB"}, {1 << 20, "MiB"}, {1 << 10, "KiB"}}
	for u in units {
		if n >= u.size && n % u.size == 0 {
			return fmt.tprintf("%d %s", n / u.size, u.name)
		}
	}

	return fmt.tprintf("%d bytes", n)
}

// What to tell someone whose $(...) went over capture_bytes: what happened,
// why wayu stops it, and how to stream that same command instead of storing
// its output. The examples use the substitution's own text: a simple command
// or pipeline as it is; a compound one (`a; b`, `a && b`, several lines),
// where a following `| grep` would only apply to the last part, wrapped in a
// function so the whole of it feeds the pipe.
// A multi-line command written on one line, its lines joined with "; ".
native_one_line :: proc(cmd: string) -> string {
	lines, _ := strings.split_lines(cmd, context.temp_allocator)
	parts := make([dynamic]string, context.temp_allocator)
	for line in lines {
		if part := strings.trim_space(line); part != "" {
			append(&parts, part)
		}
	}
	return strings.join(parts[:], "; ", context.temp_allocator)
}

native_capture_overflow_text :: proc(source: string, limit: int) -> string {
	cmd := strings.trim_space(source)
	size := native_size_text(limit)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(
		&b,
		"wayu: $(%s) printed more than %s, so this command stopped (status 65).",
		native_one_line(cmd),
		size,
	)
	fmt.sbprintln(
		&b,
		"  A command substitution keeps all of its output in memory until the command ends,",
	)
	fmt.sbprintfln(
		&b,
		"  so wayu stops it at [settings] capture_bytes (%s) instead of running out of memory.",
		size,
	)
	fmt.sbprintln(
		&b,
		"  Stream the output through a pipe instead: it uses a few KiB however much flows.",
	)

	producer := cmd
	if strings.contains_any(cmd, "\n;&") {
		lines, _ := strings.split_lines(cmd, context.temp_allocator)
		if len(lines) == 1 {
			strings.write_string(&b, "    produce() { ")
			strings.write_string(&b, strings.trim_right(cmd, "; \t"))
			strings.write_string(&b, "; }\n")
		} else {
			strings.write_string(&b, "    produce() {\n")
			for line in lines {
				if strings.trim_space(line) != "" {
					strings.write_string(&b, "      ")
					strings.write_string(&b, strings.trim_space(line))
					strings.write_string(&b, "\n")
				}
			}
			strings.write_string(&b, "    }\n")
		}
		producer = "produce"
	}

	examples := [?][2]string {
		{fmt.tprintf("%s | grep pattern | head -n 20", producer), "filter it with other programs"},
		{fmt.tprintf("%s > out.txt", producer), "keep it in a file, read it in parts"},
		{`each() { while read -r line; do echo "$line"; done; }`, ""},
		{fmt.tprintf("%s | each", producer), "handle it one line at a time"},
	}
	width := 0
	for e in examples {
		if e[1] != "" && !strings.contains(e[0], "\n") {
			width = max(width, len(e[0]))
		}
	}
	for e in examples {
		if e[1] == "" {
			fmt.sbprintfln(&b, "    %s", e[0])
		} else {
			fmt.sbprintfln(&b, "    %s%*s# %s", e[0], max(width - len(e[0]), 0) + 3, "", e[1])
		}
	}

	fmt.sbprintln(&b, "  If you need all of it in one variable, raise the limit in wayu.toml:")
	fmt.sbprintln(&b, "    [settings]")
	fmt.sbprintfln(
		&b,
		"    capture_bytes = %d    # bytes; 0 means no limit",
		limit * 4 if limit < (1 << 40) else limit,
	)
	return strings.to_string(b)
}

// A substitution's output while it is read: heap chunks growing from 64 KiB
// to 8 MiB, so the memory held is the output plus at most one chunk.
Native_Capture_Chunks :: struct {
	chunks:          [dynamic][]u8,
	used:            int, // bytes used in the last chunk
	total, capacity: int,
}

NATIVE_CAPTURE_CHUNK_MIN :: 64 * 1024
NATIVE_CAPTURE_CHUNK_MAX :: 8 * 1024 * 1024

native_capture_chunks_append :: proc(c: ^Native_Capture_Chunks, data: []u8) {
	rest := data
	for len(rest) > 0 {
		if len(c.chunks) == 0 || c.used == len(c.chunks[len(c.chunks) - 1]) {
			size := NATIVE_CAPTURE_CHUNK_MIN
			if len(c.chunks) > 0 {
				size = min(2 * len(c.chunks[len(c.chunks) - 1]), NATIVE_CAPTURE_CHUNK_MAX)
			}
			chunk := make([]u8, size, context.allocator)
			append(&c.chunks, chunk)
			c.used = 0
			c.capacity += size
		}
		last := c.chunks[len(c.chunks) - 1]
		n := copy(last[c.used:], rest)
		c.used += n
		c.total += n
		rest = rest[n:]
	}
}

// Append everything to out with one allocation of the exact size, freeing
// each chunk once copied.
native_capture_chunks_move :: proc(c: ^Native_Capture_Chunks, out: ^strings.Builder) {
	reserve(&out.buf, len(out.buf) + c.total)
	for &chunk, i in c.chunks {
		used := c.used if i == len(c.chunks) - 1 else len(chunk)
		append(&out.buf, ..chunk[:used])
		delete(chunk)
		chunk = nil
	}
	clear(&c.chunks)
	c.used, c.total = 0, 0
}

native_capture_chunks_destroy :: proc(c: ^Native_Capture_Chunks) {
	for chunk in c.chunks {
		delete(chunk)
	}
	delete(c.chunks)
	c^ = {}
}

native_capture :: proc(s: ^Native_Session, source: string, out: ^strings.Builder) -> bool {
	// Even an unlimited capture needs a cancellation group. Nested captures
	// share the outer group so a single interruption reaches the whole tree.
	root := s.capture_group == 0
	notice: [2]posix.FD
	if root {
		if posix.pipe(&notice) != .OK {
			return false
		}

		// Shared with nested substitution evaluators, never inherited by external programs.
		if posix.fcntl(notice[1], .SETFD, c.int(posix.FD_CLOEXEC)) < 0 ||
		   posix.fcntl(notice[0], .SETFL, c.int(posix.O_NONBLOCK)) < 0 {
			posix.close(notice[0])
			posix.close(notice[1])
			return false
		}
	}

	// Descriptor lifetimes span fork and collection.
	defer if root {
		_ = posix.close(notice[0])
	}

	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK {
		if root {
			posix.close(notice[1])
		}

		return false
	}

	// Do not take the terminal from a pipeline's other stages. Only the
	// session or a standalone foreground script may hand off the terminal.
	tty := s.tty if s.terminal else posix.STDIN_FILENO
	foreground :=
		root &&
		!s.pipeline_child &&
		(s.terminal || posix.getpid() == posix.getpgrp()) &&
		posix.tcgetpgrp(tty) == posix.getpgrp()
	native_spawned = true
	pid := posix.fork()
	if pid == 0 {
		posix.close(fds[0])
		if root {
			posix.close(notice[0])
			s.capture_notice = notice[1]
			if !native_lead_own_group() {
				posix._exit(EXIT_OSERR)
			}

			s.capture_group = posix.getpgrp()
			capture_interrupt_fd, capture_interrupt_group = notice[1], s.capture_group
			posix.signal(.SIGINT, native_capture_interrupt)
			// A suspended producer would keep the output pipe open forever.
			// The collector cancels this ephemeral job and returns to the caller.
			posix.signal(.SIGTSTP, native_capture_interrupt)
			if !foreground {
				// A read attempted from a background capture must fail instead
				// of suspending it while its parent waits on a pipe.
				posix.signal(.SIGTTIN, auto_cast posix.SIG_IGN)
			}

			if foreground {
				posix.signal(.SIGTTOU, auto_cast posix.SIG_IGN)
				if posix.tcsetpgrp(tty, s.capture_group) != .OK {
					posix._exit(EXIT_OSERR)
				}
			}
		}

		if posix.dup2(fds[1], 1) < 0 {
			posix._exit(EXIT_IOERR)
		}

		posix.close(fds[1])
		s.jobs = nil
		s.completed_jobs = nil
		s.last_background_pid = 0
		s.terminal = false
		s.pipeline_child = true
		native_pipeline_child_process = true
		mark := len(s.deferred)
		native_eval_at(s, source, s.location)
		native_run_deferred(s, mark)
		posix._exit(c.int(s.status))
	}

	if root {
		posix.close(notice[1])
	}

	posix.close(fds[1])
	if pid < 0 {
		posix.close(fds[0])
		return false
	}

	if root {
		_ = posix.setpgid(pid, pid)
	}
	defer if foreground {
		previous := posix.signal(.SIGTTOU, auto_cast posix.SIG_IGN)
		_ = posix.tcsetpgrp(tty, posix.getpgrp())
		if s.terminal {
			_ = posix.tcsetattr(tty, .TCSANOW, &s.modes)
		}

		posix.signal(.SIGTTOU, previous)
	}

	start := len(out.buf)
	// Read into heap chunks and copy them into out once, at its final size.
	// out is usually the expansion buffer in the per-command arena, which
	// cannot release the smaller buffers it grows out of: a 1 GiB capture
	// held 256 + 512 + 1024 MiB at once.
	chunks: Native_Capture_Chunks
	defer native_capture_chunks_destroy(&chunks)
	buf: [8192]u8
	ok := true
	reason := Capture_Notice.None
	// A child can keep stdout open after the evaluator has acknowledged cancellation.
	// Watch both descriptors so cancellation never waits for another output byte.
	watch := [2]posix.pollfd{{fd = fds[0], events = {.IN}}, {fd = notice[0], events = {.IN}}}
	for {
		if root {
			if intrinsics.volatile_load(&native_interrupted) {
				reason = .Interrupted
				_ = posix.killpg(pid, .SIGKILL)
				_ = posix.kill(pid, .SIGKILL)
				break
			}

			ready := posix.poll(raw_data(watch[:]), 2, -1)
			if ready < 0 {
				if posix.errno() != .EINTR {
					ok = false
					break
				}
				continue
			}
			if watch[1].revents != {} {
				token: Capture_Notice
				count := posix.read(notice[0], auto_cast &token, 1)
				if count == 1 {
					if token == .Sensitive {
						s.sensitive = true
						continue
					}

					reason = token
					_ = posix.killpg(pid, .SIGKILL)
					break
				}
				if count == 0 {
					watch[1].fd = -1
				}
			}
			if watch[0].revents == {} {
				continue
			}
		}

		n := posix.read(fds[0], &buf[0], len(buf))
		if n < 0 && posix.errno() == .EINTR {
			if root && intrinsics.volatile_load(&native_interrupted) {
				posix.killpg(pid, .SIGINT)
			}

			continue
		}

		if n <= 0 {
			ok = n == 0
			break
		}

		if !native_capture_fits(s.capture_bytes, chunks.total, int(n)) {
			reason = .Overflow
			group := pid if root else s.capture_group
			if !root {
				token := Capture_Notice.Overflow
				_ = posix.write(s.capture_notice, auto_cast &token, 1)
			}

			_ = posix.killpg(group, .SIGKILL)
			break
		}

		native_capture_chunks_append(&chunks, buf[:n])
	}

	posix.close(fds[0])
	status: c.int
	for posix.waitpid(pid, &status, {}) < 0 {
		if posix.errno() != .EINTR {
			return false
		}
	}

	// Notices can arrive between the last poll and EOF. A history notice
	// does not cancel the substitution or mask a cancellation after it.
	for root && reason == .None {
		token: Capture_Notice
		if posix.read(notice[0], auto_cast &token, 1) != 1 {
			break
		}

		if token == .Sensitive {
			s.sensitive = true
		} else {
			reason = token
		}
	}

	if reason == .Interrupted || reason == .Suspended {
		sig := posix.Signal.SIGTSTP if reason == .Suspended else posix.Signal.SIGINT
		// A substitution in an if or || must interrupt the enclosing list too.
		if intrinsics.volatile_load(&native_interrupted) {
			sig = intrinsics.volatile_load(&native_interrupt_signal)
		} else {
			native_interrupt(sig)
		}

		s.expansion_failure = 128 + int(sig)
		return false
	}

	if reason == .Overflow {
		s.expansion_failure = EXIT_DATAERR
		if native_should_explain(s) {
			fmt.eprint(native_capture_overflow_text(source, s.capture_bytes))
		}

		return false
	}

	s.sub_status =
		int(posix.WEXITSTATUS(status)) if \
			posix.WIFEXITED(status) else \
			128 + int(posix.WTERMSIG(status))
	if s.sub_status != 0 {
		s.expansion_failure = s.sub_status
		return false
	}

	if NATIVE_METRICS {
		fmt.eprintfln(
			"wayu-capture raw=%d capacity=%d resize_overlap=%d",
			chunks.total,
			chunks.capacity,
			0,
		)
	}

	native_capture_chunks_move(&chunks, out)
	for len(out.buf) > start && out.buf[len(out.buf) - 1] == '\n' {_ = pop(&out.buf)}

	return ok
}

native_lookup :: proc(s: ^Native_Session, args: []string) -> int {
	names := args[1:]
	if args[0] == "command" {
		if len(names) == 0 || names[0] != "-v" {
			fmt.eprintln("usage: command -v NAME...")
			return EXIT_USAGE
		}

		names = names[1:]
	}

	if len(names) == 0 {
		return EXIT_USAGE
	}

	rc := 0
	for name in names {
		kind := ""
		if name in s.aliases {
			kind = "an alias"
		} else if name in s.definitions || name in s.functions {
			kind = "a function"
		} else if native_is_builtin(s, name) {
			kind = "a shell builtin"
		} else if native_manager_spec(s, name) != nil {
			kind = fmt.tprintf("a shell builtin (wayu %s)", name)
		}

		if kind != "" {
			if args[0] == "command" {
				fmt.println(name)
			} else {
				fmt.printfln("%s is %s", name, kind)
			}

			if args[0] != "where" {
				continue
			}
		}

		if args[0] == "where" && !strings.contains(name, "/") {
			found := false
			for dir in strings.split(
				os.get_env("PATH", context.temp_allocator),
				":",
				context.temp_allocator,
			) {
				full := fmt.tprintf("%s/%s", dir if dir != "" else ".", name)
				if script_find_on_path(full) != "" {
					fmt.println(full)
					found = true
				}
			}

			if !found && kind == "" {
				rc = 1
			}
		} else if path := script_find_on_path(name); path != "" {
			if args[0] == "type" {
				fmt.printfln("%s is %s", name, path)
			} else {
				fmt.println(path)
			}
		} else if kind == "" {
			rc = 1
		}
	}

	return rc
}
