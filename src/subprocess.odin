package wayu

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:time"

// ── Interrupt guard ─────────────────────────────────────────────────────
// Most children run in their own session / process group (no terminal, so
// git and shells cannot prompt), so a Ctrl-C, SIGTERM or SIGHUP aimed at
// wayu never reaches them: killed mid-clone, wayu used to leave git running
// and a partial clone behind. While a child runs, these signals are caught:
// the handler SIGKILLs the child's group (async-signal-safe: kill/killpg
// and an atomic store only), then either chains to the handler that was
// installed before (the TUI's / watcher's terminal and PID file cleanup,
// which re-raise) or records the signal; when the runner has reaped the
// child it calls subprocess_interrupt_cleanup and exits with 128 + signal.
// A signal the process ignored (nohup) stays ignored and spares the child.

CHILD_GUARD_SIGNALS :: [3]posix.Signal{.SIGINT, .SIGTERM, .SIGHUP}

// Run (outside signal context) before an interrupted run exits: e.g. the
// removal of a partial plugin clone. nil when there is nothing to undo.
subprocess_interrupt_cleanup: proc()

@(private = "file")
_guard_busy: i32 // 1 while one runner owns the guard (others run unguarded)
@(private = "file")
_guard_pid: posix.pid_t // child to kill, 0 before fork / after reap
@(private = "file")
_guard_group: bool // the child leads its own process group
@(private = "file")
_guard_signal: i32 // the signal caught, 0 = none
@(private = "file")
_guard_prev: [len(CHILD_GUARD_SIGNALS)]posix.sigaction_t

@(private = "file")
child_guard_handler :: proc "c" (sig: posix.Signal) {
	// The interrupted code reads errno after this returns.
	saved_errno := posix.errno()
	defer posix.errno(saved_errno)

	idx := -1
	for g, i in CHILD_GUARD_SIGNALS {
		if g == sig do idx = i
	}
	if idx < 0 do return
	prev := _guard_prev[idx]
	prev_ptr := rawptr(prev.sa_handler)
	if prev_ptr == posix.SIG_IGN {
		return
	}
	if pid := intrinsics.atomic_load(&_guard_pid); pid > 0 {
		if _guard_group {
			posix.killpg(pid, .SIGKILL)
		}
		posix.kill(pid, .SIGKILL)
	}
	if prev_ptr != posix.SIG_DFL {
		if .SIGINFO in prev.sa_flags {
			prev.sa_sigaction(sig, nil, nil)
		} else {
			prev.sa_handler(sig)
		}
		return
	}
	intrinsics.atomic_store(&_guard_signal, i32(sig))
}

// Install the guard before fork (a signal between fork and the install
// would otherwise orphan the child). false: another runner owns it.
@(private = "file")
child_guard_begin :: proc(own_group: bool) -> bool {
	if _, ok := intrinsics.atomic_compare_exchange_strong(&_guard_busy, 0, 1); !ok {
		return false
	}
	intrinsics.atomic_store(&_guard_pid, 0)
	_guard_group = own_group
	act: posix.sigaction_t
	act.sa_handler = child_guard_handler
	act.sa_flags = {.RESTART}
	posix.sigemptyset(&act.sa_mask)
	for sig, i in CHILD_GUARD_SIGNALS {
		posix.sigaction(sig, &act, &_guard_prev[i])
	}
	return true
}

@(private = "file")
child_guard_set_pid :: proc(active: bool, pid: posix.pid_t) {
	if active && pid > 0 {
		intrinsics.atomic_store(&_guard_pid, pid)
		// A signal that arrived between fork and here found no pid.
		if intrinsics.atomic_load(&_guard_signal) != 0 {
			if _guard_group do posix.killpg(pid, .SIGKILL)
			posix.kill(pid, .SIGKILL)
		}
	}
}

// After the child is reaped: restore the previous handlers; if a signal was
// caught, undo (subprocess_interrupt_cleanup) and exit 128 + signal.
@(private = "file")
child_guard_end :: proc(active: bool) {
	if !active do return
	intrinsics.atomic_store(&_guard_pid, 0)
	for sig, i in CHILD_GUARD_SIGNALS {
		posix.sigaction(sig, &_guard_prev[i], nil)
	}
	intrinsics.atomic_store(&_guard_busy, 0)
	if sig := intrinsics.atomic_exchange(&_guard_signal, 0); sig != 0 {
		if subprocess_interrupt_cleanup != nil {
			subprocess_interrupt_cleanup()
		}
		wayu_exit(128 + int(sig))
	}
}

// Variables that point git at a repository or at its storage (compare
// `git rev-parse --local-env-vars`). Inside a git hook or a `git rebase
// --exec` they name the user's repository, not the plugin's. The ones that
// carry configuration (GIT_CONFIG*) are left out: users set them on purpose.
@(private = "file", rodata)
GIT_REPO_ENV_VARS := [?]cstring {
	"GIT_DIR",
	"GIT_WORK_TREE",
	"GIT_INDEX_FILE",
	"GIT_OBJECT_DIRECTORY",
	"GIT_ALTERNATE_OBJECT_DIRECTORIES",
	"GIT_COMMON_DIR",
	"GIT_NAMESPACE",
	"GIT_PREFIX",
	"GIT_SHALLOW_FILE",
	"GIT_GRAFT_FILE",
	"GIT_IMPLICIT_WORK_TREE",
}

// True for a command line built by git_argv (plugin git). Any other git
// command, such as the native prompt's, keeps the user's environment.
@(private = "file")
is_plugin_git_command :: proc(args: []string) -> bool {
	if len(args) < 1 + len(GIT_SAFE_OPTS) || args[0] != "git" {
		return false
	}

	for opt, i in GIT_SAFE_OPTS {
		if args[1 + i] != opt {
			return false
		}
	}

	return true
}

// Child side, between fork and exec: only posix calls, no allocation.
@(private = "file")
child_unset_git_repo_env :: proc "contextless" (plugin_git: bool) {
	if !plugin_git {
		return
	}

	for name in GIT_REPO_ENV_VARS {
		posix.unsetenv(name)
	}
}

// run_command runs a subprocess with the given arg array (no shell).
// Returns true if the process exits with code 0, false otherwise.
// Stdout and stderr are redirected to /dev/null.
// IMPORTANT: args[0] is the program name (searched via $PATH by execvp).
run_command :: proc(args: []string, timeout_ms := CAPTURE_COMMAND_TIMEOUT_MS) -> bool {
	r := run_command_timeout(args, timeout_ms, capture_output = false)
	defer command_result_destroy(&r)

	return r.ok
}

// capture_command runs a subprocess and captures its stdout.
// Returns the trimmed stdout as a heap-allocated string (caller must delete()).
// Returns "" on failure (process error, fork failure, missing binary, or no
// exit within CAPTURE_COMMAND_TIMEOUT_MS). Stdin is /dev/null and stderr is
// discarded; the child has no controlling terminal and GIT_TERMINAL_PROMPT=0
// (see run_command_timeout). It used to wait and read without a limit, so a
// hung git or an endless output blocked wayu or exhausted its memory. Output
// past CAPTURE_COMMAND_BYTES_MAX is dropped: callers read a line or test for
// any output at all.
capture_command :: proc(args: []string) -> string {
	if len(args) == 0 {
		return ""
	}
	result := run_command_timeout(
		args,
		CAPTURE_COMMAND_TIMEOUT_MS,
		max_capture = CAPTURE_COMMAND_BYTES_MAX,
	)
	defer command_result_destroy(&result)
	if !result.ok {
		return ""
	}
	return strings.clone(strings.trim_space(result.stdout))
}

CAPTURE_COMMAND_TIMEOUT_MS :: 30_000
CAPTURE_COMMAND_BYTES_MAX :: 1024 * 1024

// Clipboard helpers are best-effort: bound their lifetime and share the
// runner's nonblocking input, partial-write and SIGPIPE handling.
run_command_with_stdin :: proc(args: []string, input: string) -> bool {
	r := run_command_timeout(args, 5_000, stdin_data = input, capture_output = false)
	defer command_result_destroy(&r)
	return r.ok
}

// run_background_shell fires a shell command in the background and returns
// immediately. The child is double-forked so the parent doesn't need to
// waitpid (init inherits the orphan). Stdout/stderr go to /dev/null.
run_background_shell :: proc(cmd: string) {
	pid := posix.fork()
	if pid < 0 {
		return
	}
	if pid > 0 {
		// Parent: reap the intermediate child immediately
		status: c.int = 0
		posix.waitpid(pid, &status, {})
		return
	}
	// Intermediate child: fork again so the grandchild is orphaned
	gpid := posix.fork()
	if gpid < 0 {
		posix._exit(1)
	}
	if gpid > 0 {
		posix._exit(0)
	} // intermediate exits, grandchild reparents to init

	// Grandchild: own session, so closing the terminal (SIGHUP to its
	// session) doesn't kill a background zcompile halfway; then redirect I/O
	// and exec.
	posix.setsid()
	devnull := posix.open("/dev/null", {.WRONLY})
	if devnull >= 0 {
		posix.dup2(devnull, posix.FD(0))
		posix.dup2(devnull, posix.FD(1))
		posix.dup2(devnull, posix.FD(2))
		posix.close(devnull)
	}

	cmd_cstr := strings.clone_to_cstring(cmd)
	argv := [4]cstring{"sh", "-c", cmd_cstr, nil}
	posix.execvp("sh", raw_data(argv[:]))
	posix._exit(1)
}

// Discard stdout and return allocated stderr with the actual exit result.
// Route local Git mutations through the same deadline as the read helpers.
run_command_capture_stderr :: proc(
	args: []string,
	timeout_ms := CAPTURE_COMMAND_TIMEOUT_MS,
) -> (
	ok: bool,
	stderr_text: string,
) {
	r := run_command_timeout(args, timeout_ms)
	delete(r.stdout)
	if r.timed_out {
		delete(r.stderr)
		return false, fmt.aprintf("command timed out after %ds", timeout_ms / 1000)
	}

	return r.ok, r.stderr
}

// An environment variable set in a child process only when the parent's
// environment does not already define it (the user's value always wins).
Env_Default :: struct {
	name:  string,
	value: string,
}

// Outcome of run_command_timeout. stdout/stderr are trimmed and ALLOCATED
// (possibly empty) — release with command_result_destroy.
Command_Result :: struct {
	ok:        bool, // all stdin delivered, exited 0 before the deadline
	timed_out: bool, // killed at the deadline (ok is false)
	exit_code: int, // the child's exit status when it exited normally, else -1
	stdout:    string,
	stderr:    string,
}

command_result_destroy :: proc(r: ^Command_Result) {
	delete(r.stdout)
	delete(r.stderr)
	r.stdout = ""
	r.stderr = ""
}

// run_command_timeout runs a subprocess (no shell) with stdin on /dev/null,
// capturing stdout and stderr (each capped at max_capture bytes, 64 KiB by
// default; the rest is drained and dropped). Like capture_command the child gets GIT_TERMINAL_PROMPT=0
// and a new session (no controlling terminal), so neither git nor ssh can
// prompt on — or read keys from — the user's terminal.
//
// timeout_ms > 0 is an overall deadline: when it passes, the child's whole
// process group (git and the ssh/https helpers it spawned) is killed with
// SIGKILL and the result has timed_out = true. timeout_ms <= 0 waits forever.
// env_defaults are set in the child only when not already set.
//
// stdin_data, when non-empty, is the child's stdin instead of /dev/null
// (streamed without blocking output capture or the deadline, then closed).
//
// cwd, when non-empty, is the child's working directory (it exits 127 when
// it cannot change to it): compilers such as bun, deno or go read config
// files from their cwd, which must not be wherever wayu was started.
// capture_output = false discards stdout/stderr. Clipboard programs may
// fork an owner daemon: its inherited output must not keep capture pipes
// open after the foreground command exits.
run_command_timeout :: proc(
	args: []string,
	timeout_ms: int,
	env_defaults: []Env_Default = nil,
	stdin_data := "",
	cwd := "",
	capture_output := true,
	max_capture := 64 * 1024,
) -> (
	result: Command_Result,
) {
	result.exit_code = -1
	if len(args) == 0 {
		result.stdout = strings.clone("")
		result.stderr = strings.clone("")
		return
	}

	argv := make([dynamic]cstring, len(args) + 1)
	defer {
		for i in 0 ..< len(args) {
			delete(argv[i])
		}
		delete(argv)
	}
	for arg, i in args {
		argv[i] = strings.clone_to_cstring(arg)
	}
	argv[len(args)] = nil

	// Child-side env strings are prepared before fork (no allocation in the child).
	env_c := make([]cstring, 2 * len(env_defaults))
	defer {
		for s in env_c {
			delete(s)
		}
		delete(env_c)
	}
	for e, i in env_defaults {
		env_c[2 * i] = strings.clone_to_cstring(e.name)
		env_c[2 * i + 1] = strings.clone_to_cstring(e.value)
	}

	cwd_c: cstring
	if len(cwd) > 0 {
		cwd_c = strings.clone_to_cstring(cwd, context.temp_allocator)
	}

	out_pipe, err_pipe: [2]posix.FD
	in_pipe := [2]posix.FD{-1, -1}
	if posix.pipe(&out_pipe) != .OK {
		result.stdout = strings.clone("")
		result.stderr = strings.clone("")
		return
	}
	if posix.pipe(&err_pipe) != .OK {
		posix.close(out_pipe[0])
		posix.close(out_pipe[1])
		result.stdout = strings.clone("")
		result.stderr = strings.clone("")
		return
	}
	if len(stdin_data) > 0 && posix.pipe(&in_pipe) != .OK {
		posix.close(out_pipe[0])
		posix.close(out_pipe[1])
		posix.close(err_pipe[0])
		posix.close(err_pipe[1])
		result.stdout = strings.clone("")
		result.stderr = strings.clone("")
		return
	}

	// Set only the parent's write end nonblocking; the child still reads
	// ordinary blocking stdin. Fail before fork if this cannot be arranged.
	if in_pipe[1] >= 0 && posix.fcntl(in_pipe[1], .SETFL, c.int(posix.O_NONBLOCK)) < 0 {
		for fd in ([]posix.FD {
				out_pipe[0],
				out_pipe[1],
				err_pipe[0],
				err_pipe[1],
				in_pipe[0],
				in_pipe[1],
			}) {posix.close(fd)}
		result.stdout = strings.clone("")
		result.stderr = strings.clone("")
		return
	}

	plugin_git := is_plugin_git_command(args)
	guarded := child_guard_begin(true)
	pid := posix.fork()
	if pid < 0 {
		child_guard_end(guarded)
		posix.close(out_pipe[0])
		posix.close(out_pipe[1])
		posix.close(err_pipe[0])
		posix.close(err_pipe[1])
		if in_pipe[0] >= 0 {
			posix.close(in_pipe[0])
			posix.close(in_pipe[1])
		}
		result.stdout = strings.clone("")
		result.stderr = strings.clone("")
		return
	}

	if pid == 0 {
		posix.close(out_pipe[0])
		posix.close(err_pipe[0])
		posix.dup2(out_pipe[1], posix.FD(1))
		posix.dup2(err_pipe[1], posix.FD(2))
		posix.close(out_pipe[1])
		posix.close(err_pipe[1])
		if !capture_output {
			devnull := posix.open("/dev/null", {.WRONLY})
			if devnull < 0 do posix._exit(127)
			posix.dup2(devnull, posix.FD(1))
			posix.dup2(devnull, posix.FD(2))
			posix.close(devnull)
		}
		if in_pipe[0] >= 0 {
			posix.close(in_pipe[1])
			posix.dup2(in_pipe[0], posix.FD(0))
			posix.close(in_pipe[0])
		} else {
			stdin_null := posix.open("/dev/null", {})
			if stdin_null >= 0 {
				posix.dup2(stdin_null, posix.FD(0))
				posix.close(stdin_null)
			}
		}
		posix.setenv("GIT_TERMINAL_PROMPT", "0", true)
		child_unset_git_repo_env(plugin_git)
		for i := 0; i < len(env_c); i += 2 {
			posix.setenv(env_c[i], env_c[i + 1], false)
		}
		if cwd_c != nil && posix.chdir(cwd_c) != .OK {
			posix._exit(127)
		}
		// New session: no controlling terminal, and the child leads its own
		// process group so the deadline can kill git's helpers too.
		posix.setsid()
		posix.execvp(argv[0], raw_data(argv[:]))
		posix._exit(127)
	}
	child_guard_set_pid(guarded, pid)

	posix.close(out_pipe[1])
	posix.close(err_pipe[1])
	has_input := in_pipe[0] >= 0
	if has_input do posix.close(in_pipe[0])
	// Install in the parent after fork, so the child retains its own signal
	// behavior. Keep it active until every possible pipe write is finished.
	prev_sigpipe := posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN) if has_input else nil
	defer if has_input do posix.signal(.SIGPIPE, prev_sigpipe)
	input := transmute([]byte)stdin_data
	input_failed := false

	out_sb := strings.builder_make()
	err_sb := strings.builder_make()
	defer strings.builder_destroy(&out_sb)
	defer strings.builder_destroy(&err_sb)

	fds := [3]posix.pollfd {
		{fd = out_pipe[0], events = {.IN}},
		{fd = err_pipe[0], events = {.IN}},
		{fd = in_pipe[1], events = {.OUT}},
	}
	open_count := 2
	start := time.tick_now()
	buf: [4096]byte
	status: c.int
	reaped := false
	pipe_failed := false

	for open_count > 0 || !reaped {
		// A child can close its pipes and keep running, or exit while
		// a descendant still has them open. Observe the actual exit even
		// without EOF. Finish stdin first for background clipboard readers.
		if !reaped && fds[2].fd < 0 {
			waited := posix.waitpid(pid, &status, {.NOHANG})
			if waited == pid {
				reaped = true
				if guarded {
					intrinsics.atomic_store(&_guard_pid, 0)
				}
			} else if waited < 0 && posix.errno() != .EINTR {
				break
			}
		}

		wait_ms: c.int = 50
		if reaped {
			// Drain only output already available, up to the capture cap.
			// An inherited pipe is no reason to time out a completed Git command.
			if open_count == 0 {
				break
			}

			wait_ms = 0
		} else {
			if open_count == 0 {
				wait_ms = 10
			}

			if timeout_ms > 0 {
				remaining := timeout_ms - int(time.duration_milliseconds(time.tick_since(start)))
				if remaining <= 0 {
					result.timed_out = true
					break
				}

				wait_ms = c.int(min(int(wait_ms), remaining))
			}
		}

		n := posix.poll(raw_data(fds[:]), len(fds), wait_ms)
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}

			pipe_failed = true
			break
		}

		if n == 0 {
			if reaped {
				break
			}

			continue
		}

		for &p, i in fds {
			if p.fd < 0 || p.revents == {} {
				continue
			}
			if i == 2 {
				n := posix.write(p.fd, raw_data(input), c.size_t(len(input)))
				if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) do continue
				if n > 0 {
					input = input[n:]
				} else {
					input_failed = true
				}
				if input_failed || len(input) == 0 {
					posix.close(p.fd); p.fd = -1
				}
				continue
			}

			got := posix.read(p.fd, raw_data(buf[:]), len(buf))
			if got < 0 && posix.errno() == .EINTR {
				continue
			}

			if got <= 0 {
				pipe_failed ||= got < 0
				posix.close(p.fd)
				p.fd = -1 // poll ignores negative fds
				open_count -= 1
				continue
			}
			sb := &out_sb if i == 0 else &err_sb
			if strings.builder_len(sb^) < max_capture {
				strings.write_bytes(
					sb,
					buf[:min(int(got), max_capture - strings.builder_len(sb^))],
				)
			}

			if reaped && strings.builder_len(sb^) >= max_capture {
				posix.close(p.fd)
				p.fd = -1
				open_count -= 1
			}
		}
	}

	if !reaped && (result.timed_out || pipe_failed) {
		// The child is a session (and process group) leader: take down the
		// whole group, then the child itself in case setsid failed.
		posix.killpg(pid, .SIGKILL)
		posix.kill(pid, .SIGKILL)
	}
	for p in fds {
		if p.fd >= 0 {
			posix.close(p.fd)
		}
	}

	if !reaped {
		waited: posix.pid_t
		for {
			waited = posix.waitpid(pid, &status, {})
			if waited >= 0 || posix.errno() != .EINTR do break
		}
		reaped = waited == pid
	}
	child_guard_end(guarded)

	result.exit_code = int(posix.WEXITSTATUS(status)) if reaped && posix.WIFEXITED(status) else -1
	result.ok =
		!pipe_failed &&
		!input_failed &&
		len(input) == 0 &&
		reaped &&
		!result.timed_out &&
		posix.WIFEXITED(status) &&
		posix.WEXITSTATUS(status) == 0
	result.stdout = strings.clone(strings.trim_space(strings.to_string(out_sb)))
	result.stderr = strings.clone(strings.trim_space(strings.to_string(err_sb)))
	return
}

// run_command_passthrough_timeout runs a subprocess (no shell) that shares
// wayu's stdout and stderr (its output is shown), with stdin on /dev/null.
// The child leads its own process group; when timeout_ms > 0 passes, the
// whole group is killed with SIGKILL and timed_out is true. timeout_ms <= 0
// waits forever. ok: exited 0 before the deadline.
// A caller handling its own signals can request a graceful stop by setting
// interrupt. Allow the child to clean up any process groups it owns.
run_command_passthrough_timeout :: proc(
	args: []string,
	timeout_ms: int,
	interrupt: ^i32 = nil,
) -> (
	ok: bool,
	timed_out: bool,
) {
	if len(args) == 0 {
		return false, false
	}
	argv := make([dynamic]cstring, len(args) + 1)
	defer {
		for i in 0 ..< len(args) {
			delete(argv[i])
		}
		delete(argv)
	}
	for arg, i in args {
		argv[i] = strings.clone_to_cstring(arg)
	}
	argv[len(args)] = nil

	guarded := interrupt == nil && child_guard_begin(true)
	pid := posix.fork()
	if pid < 0 {
		child_guard_end(guarded)
		return false, false
	}
	if pid == 0 {
		if interrupt != nil {
			// Do not lose a stop between fork and exec to a copy of the
			// caller's handler. Check the inherited flag after the reset.
			for sig in CHILD_GUARD_SIGNALS {
				posix.signal(sig, auto_cast posix.SIG_DFL)
			}

			if intrinsics.atomic_load(interrupt) != 0 do posix._exit(EXIT_FAILURE)
		}

		stdin_null := posix.open("/dev/null", {})
		if stdin_null >= 0 {
			posix.dup2(stdin_null, posix.FD(0))
			posix.close(stdin_null)
		}
		posix.setpgid(0, 0)
		posix.execvp(argv[0], raw_data(argv[:]))
		posix._exit(127)
	}
	child_guard_set_pid(guarded, pid)
	// Also set from the parent so the group exists before a deadline kill.
	posix.setpgid(pid, pid)

	start := time.tick_now()
	stopping := false
	stop_start: time.Tick
	status: c.int = 0
	for {
		r := posix.waitpid(pid, &status, {.NOHANG})
		if r == pid {
			break
		}
		if r < 0 && posix.errno() != .EINTR {
			child_guard_end(guarded)
			return false, false
		}

		if interrupt != nil && !stopping && intrinsics.atomic_load(interrupt) != 0 {
			posix.kill(pid, .SIGTERM)
			stopping = true
			stop_start = time.tick_now()
		}

		if (timeout_ms > 0 &&
			   int(time.duration_milliseconds(time.tick_since(start))) >= timeout_ms) ||
		   (stopping && time.tick_since(stop_start) >= time.Second) {
			posix.killpg(pid, .SIGKILL)
			posix.kill(pid, .SIGKILL)
			for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
			child_guard_end(guarded)
			return false, true
		}
		time.sleep(10 * time.Millisecond)
	}
	child_guard_end(guarded)
	return posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0, false
}
