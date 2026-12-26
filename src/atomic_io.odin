// atomic_io.odin - Crash-safe file replacement and the inter-process config lock.
//
// Every persistent wayu write (wayu.toml, plugins.json, generated runtime
// files) goes through write_file_atomic so readers — other wayu processes,
// shells sourcing core.zsh, the reload watcher — only ever see the old or the
// new file, never a truncated one. Read-modify-write sequences additionally
// hold config_lock so concurrent `wayu ... add` runs serialise instead of
// dropping each other's entries.
package wayu

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:math/rand"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

// An instrumented test child signals its parent on fd 3 and waits on fd 4.
// The production compiler discards the entire handshake, including environment reads.
@(private = "file")
atomic_test_phase :: proc(target, phase: string) {
	when #config(WAYU_TEST_PUBLICATION_PHASES, false) {
		if target != os.get_env("WAYU_TEST_TARGET", context.temp_allocator) ||
		   phase != os.get_env("WAYU_TEST_PHASE", context.temp_allocator) {
			return
		}

		token: u8 = 1
		for posix.write(3, &token, 1) != 1 {
			if posix.errno() != .EINTR {
				posix._exit(EXIT_IOERR)
			}
		}

		// Ruby can supply a nonblocking pipe on Linux. A readiness handshake must
		// never cross the rename boundary on EAGAIN, EOF or a malformed reply.
		gate := posix.pollfd {
			fd     = 4,
			events = {.IN},
		}
		for {
			if posix.poll(&gate, 1, -1) < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				posix._exit(EXIT_IOERR)
			}

			n := posix.read(4, &token, 1)
			if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) {
				continue
			}
			if n != 1 || token != 0xa5 {
				posix._exit(EXIT_IOERR)
			}
			break
		}
	}
}

// Mode for files that do not exist yet (existing files keep their own mode).
// 0600: wayu.toml and the generated files can carry secrets (OKAMI-206).
ATOMIC_DEFAULT_MODE :: os.Permissions{.Read_User, .Write_User}

// Upper bound on symlink hops when resolving the real write target.
@(private = "file")
ATOMIC_MAX_SYMLINK_HOPS :: 16

// Upper bound on temp-name collisions before giving up.
@(private = "file")
ATOMIC_MAX_TMP_ATTEMPTS :: 8

// Replace `path` with `data` atomically: write a uniquely named temp file in
// the same directory (pid + random suffix, O_EXCL), fsync it, then rename it
// over the target. Symlinks are followed so a stow-style symlinked config
// keeps its link and the real file is replaced. An existing file keeps its
// permission bits; new files get ATOMIC_DEFAULT_MODE.
write_file_atomic :: proc(path: string, data: []byte) -> os.Error {
	// Private scratch arena: callers (e.g. the generators) may have exhausted
	// the CLI's fixed 256KB temp arena, which would turn every tprintf here
	// into "" and silently fail the write.
	scratch_arena: virtual.Arena
	if err := virtual.arena_init_growing(&scratch_arena); err != nil {
		return err
	}
	defer virtual.arena_destroy(&scratch_arena)
	scratch := virtual.arena_allocator(&scratch_arena)

	target, resolve_err := atomic_resolve_target(path, scratch)
	if resolve_err != nil {
		return resolve_err
	}

	mode := ATOMIC_DEFAULT_MODE
	if fi, err := os.stat(target, scratch); err == nil {
		mode = fi.mode
	}

	dir, base := os.split_path(target)
	if len(dir) == 0 {
		dir = "."
	}

	tmp_file: ^os.File
	tmp_path: string
	open_err: os.Error
	for attempt in 0 ..< ATOMIC_MAX_TMP_ATTEMPTS {
		suffix := rand.uint64() ~ u64(time.now()._nsec) ~ u64(attempt)
		tmp_path = fmt.aprintf(
			"%s/.%s.tmp.%d.%x",
			dir,
			base,
			os.get_pid(),
			suffix,
			allocator = scratch,
		)
		tmp_file, open_err = os.open(tmp_path, {.Write, .Create, .Excl}, mode)
		if open_err != os.General_Error.Exist {
			break
		}
	}
	if open_err != nil {
		return open_err
	}

	ok := false
	defer if !ok {
		os.remove(tmp_path)
	}

	{
		defer os.close(tmp_file)
		written := 0
		for written < len(data) {
			n, werr := os.write(tmp_file, data[written:])
			if werr != nil {
				return werr
			}
			if n <= 0 {
				return io.Error.Short_Write
			}
			written += n
		}
		// The umask may have stripped bits from `mode` at create time.
		if err := os.fchmod(tmp_file, mode); err != nil {
			return err
		}
		if err := os.sync(tmp_file); err != nil {
			return err
		}
	}

	atomic_test_phase(target, "before")
	if err := os.rename(tmp_path, target); err != nil {
		return err
	}
	ok = true
	atomic_test_phase(target, "after")

	// Best effort: persist the rename itself. Not all filesystems allow
	// fsync on a directory handle, so a failure here is not an error.
	if d, err := os.open(dir); err == nil {
		_ = os.sync(d)
		os.close(d)
	}
	return nil
}

// Follow symlinks from `path` to the file that should actually be replaced.
// A path that does not exist yet resolves to itself.
@(private = "file")
atomic_resolve_target :: proc(path: string, allocator: runtime.Allocator) -> (string, os.Error) {
	current := path
	for _ in 0 ..< ATOMIC_MAX_SYMLINK_HOPS {
		fi, err := os.lstat(current, allocator)
		if err != nil || fi.type != .Symlink {
			return current, nil
		}
		link, lerr := os.read_link(current, allocator)
		if lerr != nil {
			return "", lerr
		}
		if strings.has_prefix(link, "/") {
			current = link
		} else {
			dir, _ := os.split_path(current)
			current = link if dir == "" else fmt.aprintf("%s/%s", dir, link, allocator = allocator)
		}
	}
	return "", os.General_Error.Invalid_Path
}

// ---------------------------------------------------------------------------
// Private directories
// ---------------------------------------------------------------------------
//
// wayu's dirs hold code the shell runs at startup (core.<ext>, functions/,
// plugins/, completions/) and bin/ sits on PATH, so a group/other-writable
// dir lets another local user run code as the owner. os.make_directory's
// mode is filtered by the umask (umask 000 → 0777), so every wayu dir is
// created through make_wayu_dir and chmod'ed explicitly.

// Mode for the directories wayu creates.
WAYU_DIR_MODE :: os.Permissions{.Read_User, .Write_User, .Execute_User}

// Group/other write bits: never wanted on a wayu dir.
WAYU_DIR_UNSAFE_BITS :: os.Permissions{.Write_Group, .Write_Other}

// Create `path` and any missing parents (mkdir -p) as private dirs: each dir
// created here gets WAYU_DIR_MODE (0700) by an explicit chmod. An existing
// `path` is kept but tightened (wayu_dir_tighten). Returns nil when `path`
// ends up an existing directory.
make_wayu_dir :: proc(path: string) -> os.Error {
	if len(path) == 0 {
		return os.General_Error.Invalid_Path
	}
	if os.is_dir(path) {
		_, _ = wayu_dir_tighten(path)
		return nil
	}
	last_slash := strings.last_index(path, "/")
	if last_slash > 0 {
		parent := path[:last_slash]
		if !os.exists(parent) {
			make_wayu_dir(parent) or_return
		}
	}
	if err := os.make_directory(path, WAYU_DIR_MODE); err != nil {
		// A concurrent wayu may have created it first.
		if os.is_dir(path) {
			_, _ = wayu_dir_tighten(path)
			return nil
		}
		return err
	}
	return os.chmod(path, WAYU_DIR_MODE)
}

// Clear group/other write on an existing dir (keeps every other bit, so a
// user's deliberate 0755 stays readable). Returns whether the mode changed.
wayu_dir_tighten :: proc(path: string) -> (changed: bool, err: os.Error) {
	fi := os.stat(path, context.temp_allocator) or_return
	if fi.mode & WAYU_DIR_UNSAFE_BITS == {} {
		return false, nil
	}
	os.chmod(path, fi.mode - WAYU_DIR_UNSAFE_BITS) or_return
	return true, nil
}

// ---------------------------------------------------------------------------
// Inter-process config lock
// ---------------------------------------------------------------------------
//
// One advisory lock file (`<data>/.wayu.lock`) guards every
// read-modify-write of entries.json and plugins.json (and wayu.toml restores),
// plus the regeneration that follows, so a single lock order exists and
// deadlock is impossible.
//
// POSIX record locks (lockf) are per process and are dropped when ANY
// descriptor of the file is closed, so the lock is reference counted and the
// file is opened exactly once per process. Nested acquire/release pairs
// (e.g. `path clean` → regenerate) are therefore free.

CONFIG_LOCK_FILE :: ".wayu.lock"

@(private = "file")
_config_lock: struct {
	file:  ^os.File,
	depth: int,
}

// Notify a user when a second writer is taking longer than usual.
CONFIG_LOCK_NOTICE_MS :: 1000
// Bound an unattended writer's wait by default.
CONFIG_LOCK_WAIT_SECONDS :: 60
// Limit explicit waits to a day (zero requests an unlimited wait).
CONFIG_LOCK_WAIT_MAX_SECONDS :: 86400

config_lock_wait_limit :: proc(value: string) -> (seconds: int, ok: bool) {
	if value == "" do return CONFIG_LOCK_WAIT_SECONDS, true
	for c in value {
		if c < '0' || c > '9' do return CONFIG_LOCK_WAIT_SECONDS, false
		seconds = seconds * 10 + int(c - '0')
		if seconds > CONFIG_LOCK_WAIT_MAX_SECONDS do return CONFIG_LOCK_WAIT_SECONDS, false
	}

	return seconds, true
}

@(private = "file")
config_lock_holder :: proc(fd: posix.FD) -> int {
	lock := posix.flock {
		l_type = .WRLCK,
	}

	if posix.fcntl(fd, .GETLK, &lock) == -1 || lock.l_type == .UNLCK do return 0
	return int(lock.l_pid)
}

wayu_lock_wait :: proc(fd: posix.FD, path: string) -> bool {
	start := time.tick_now()
	limit := -1
	notified := false
	for {
		if posix.lockf(fd, .TLOCK, 0) == .OK do return true
		err := posix.errno()
		if err == .EINTR do continue
		if err != .EACCES && err != .EAGAIN {
			print_error("Cannot lock %s: %s", path, posix.strerror(err))
			return false
		}

		if limit < 0 {
			raw, _ := os.lookup_env("WAYU_LOCK_WAIT", context.temp_allocator)
			seconds, ok := config_lock_wait_limit(raw)
			if !ok {
				print_warning(
					"WAYU_LOCK_WAIT must be a whole number of seconds from 0 to %d (got %q); using %d",
					CONFIG_LOCK_WAIT_MAX_SECONDS,
					raw,
					seconds,
				)
			}

			limit = seconds
		}

		elapsed := time.tick_since(start)
		if !notified && elapsed >= CONFIG_LOCK_NOTICE_MS * time.Millisecond {
			pid := config_lock_holder(fd)
			holder :=
				fmt.tprintf("pid %d holds %s", pid, path) if \
					pid > 0 else \
					fmt.tprintf("%s is locked", path)
			print_warning("Waiting for another wayu command to finish (%s)", holder)
			notified = true
		}

		if limit > 0 && elapsed >= time.Duration(limit) * time.Second {
			pid := config_lock_holder(fd)
			who := fmt.tprintf(" (pid %d)", pid) if pid > 0 else ""
			print_error(
				"Another wayu command%s still holds %s after %d s; giving up",
				who,
				path,
				limit,
			)
			return false
		}

		time.sleep(20 * time.Millisecond)
	}
}

// Wait up to WAYU_LOCK_WAIT for the config lock. Returns false (after
// printing why) when the lock file cannot be opened or locked. Under
// --dry-run nothing is written, so no lock is taken. Pair every successful
// call with config_lock_release.
config_lock_acquire :: proc() -> bool {
	if _config_lock.depth > 0 || wayu.dry_run {
		_config_lock.depth += 1
		return true
	}

	// Always <data>/.wayu.lock: on a first run the data dir is created here,
	// so concurrent first writes take the same lock (OKAMI-327; falling back
	// to the config dir, or to no lock, let them drop each other's changes).
	dir := wayu.data
	if !os.is_dir(dir) {
		_ = make_wayu_dir(dir) // a concurrent wayu may create it first
		if !os.is_dir(dir) {
			print_error("Cannot create the data dir %s for the lock file", dir)
			return false
		}
	}

	lock_path := fmt.tprintf("%s/%s", dir, CONFIG_LOCK_FILE)
	f, err := os.open(lock_path, {.Read, .Write, .Create}, os.perm_number(0o600))
	if err != nil {
		print_error("Cannot open lock file %s: %v", lock_path, err)
		return false
	}

	if !wayu_lock_wait(posix.FD(os.fd(f)), lock_path) {
		os.close(f)
		return false
	}

	_config_lock.file = f
	_config_lock.depth = 1
	return true
}

// Release one level of the config lock; the OS lock is dropped when the
// outermost holder releases.
config_lock_release :: proc() {
	assert(_config_lock.depth > 0, "config_lock_release without acquire")
	_config_lock.depth -= 1
	if _config_lock.depth > 0 || _config_lock.file == nil {
		return
	}

	_ = posix.lockf(posix.FD(os.fd(_config_lock.file)), .ULOCK, 0)
	os.close(_config_lock.file)
	_config_lock.file = nil
}

// CLI convenience: take the lock or exit with EXIT_IOERR. Callers still
// `defer config_lock_release()`.
config_lock_acquire_or_exit :: proc() {
	if !config_lock_acquire() {
		wayu_exit(EXIT_IOERR)
	}
}
