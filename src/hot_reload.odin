// hot_reload.odin - File watcher with debounced auto-regeneration
//
// This module provides hot reload functionality for wayu configuration,
// automatically regenerating static files when source files change.

package wayu

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

// ============================================================================
// Types and State
// ============================================================================

WatcherState :: struct {
	watching:      bool,
	watched_paths: []string,
	callback:      FileWatcherCallback,
	debounce_ms:   int,
	last_modified: map[string]time.Time,
	thread:        ^thread.Thread,
	mutex:         sync.Mutex,
	stop_signal:   bool,
	pid_file:      string,
	// The first poll only records mtimes; after it, a watched file that
	// appears or disappears is a change too (secrets.json is created by the
	// first secret and may arrive by sync).
	primed:        bool,
}

// Global watcher state
g_watcher: WatcherState

// PID file for coordinating multiple watch instances
WATCHER_PID_FILE :: "watcher.pid"

// The running watcher holds a lockf lock on <data>/watcher.lock for its whole
// life (OKAMI-316). The kernel drops it when the watcher dies, so the lock,
// not the PID file, says whether a watcher runs: a PID file left by a dead
// watcher may name a reused PID that `stop` must never signal.
WATCHER_LOCK_FILE :: "watcher.lock"

// The lock file, open for the life of the watcher process (closing any
// descriptor of it would drop the lock).
@(private = "file")
_watcher_lock: ^os.File

// ============================================================================
// Core Watcher Functions
// ============================================================================

// Initialize file watcher with paths to watch
hot_reload_init :: proc(watch_paths: []string, callback: FileWatcherCallback) {
	sync.mutex_lock(&g_watcher.mutex)
	defer sync.mutex_unlock(&g_watcher.mutex)

	// Clean up any existing paths (the map's keys are those strings)
	clear(&g_watcher.last_modified)
	g_watcher.primed = false
	if g_watcher.watched_paths != nil {
		for path in g_watcher.watched_paths {
			delete(path)
		}
		delete(g_watcher.watched_paths)
	}

	// Store paths (clone them)
	g_watcher.watched_paths = make([]string, len(watch_paths))
	for i := 0; i < len(watch_paths); i += 1 {
		g_watcher.watched_paths[i] = strings.clone(watch_paths[i])
	}

	g_watcher.callback = callback
	g_watcher.debounce_ms = 500 // Default 500ms debounce
	g_watcher.stop_signal = false

	// Initialize last_modified map
	if g_watcher.last_modified == nil {
		g_watcher.last_modified = make(map[string]time.Time)
	}

	// Set up PID file path
	if g_watcher.pid_file == "" {
		g_watcher.pid_file = fmt.aprintf("%s/%s", wayu.data, WATCHER_PID_FILE)
	}
}

// Free the watched paths and mtimes (tests; the watcher process exits).
@(require) // used only by the unit tests
hot_reload_reset :: proc() {
	sync.mutex_lock(&g_watcher.mutex)
	defer sync.mutex_unlock(&g_watcher.mutex)
	delete(g_watcher.last_modified)
	g_watcher.last_modified = nil
	for path in g_watcher.watched_paths {delete(path)}
	delete(g_watcher.watched_paths)
	g_watcher.watched_paths = nil
	g_watcher.primed = false
	delete(g_watcher.pid_file)
	g_watcher.pid_file = ""
}

// Start the file watcher
hot_reload_start :: proc() {
	sync.mutex_lock(&g_watcher.mutex)
	defer sync.mutex_unlock(&g_watcher.mutex)

	if g_watcher.watching {
		print_warning("Watcher is already running")
		return
	}

	if len(g_watcher.watched_paths) == 0 {
		print_error("No paths configured for watching. Run hot_reload_init first.")
		return
	}

	// Write PID file; a SIGINT/SIGTERM/SIGHUP kill removes it again.
	write_watcher_pid()
	watcher_install_signal_handlers()

	// Reset stop signal
	g_watcher.stop_signal = false
	g_watcher.watching = true

	// Start watcher thread
	g_watcher.thread = thread.create_and_start(watcher_thread_proc)

	print_success("Hot reload watcher started")
	fmt.println("Watching paths:")
	for path in g_watcher.watched_paths {
		fmt.printfln("  • %s", path)
	}
	fmt.println()
	fmt.printfln("Debounce: %dms", g_watcher.debounce_ms)
	fmt.println("Press Ctrl+C to stop")
}

// Stop the file watcher
hot_reload_stop :: proc() {
	sync.mutex_lock(&g_watcher.mutex)
	defer sync.mutex_unlock(&g_watcher.mutex)

	if !g_watcher.watching {
		return
	}

	// Signal stop
	g_watcher.stop_signal = true
	g_watcher.watching = false

	// Wait for thread to finish (briefly)
	if g_watcher.thread != nil {
		tthread := g_watcher.thread
		g_watcher.thread = nil
		sync.mutex_unlock(&g_watcher.mutex)
		thread.join(tthread)
		thread.destroy(tthread)
		sync.mutex_lock(&g_watcher.mutex)
	}

	// Remove PID file
	remove_watcher_pid()
	watcher_uninstall_signal_handlers()

	if sig := intrinsics.atomic_load(&_watcher_interrupt); sig != 0 {
		posix.raise(posix.Signal(sig))
		return
	}

	print_success("Hot reload watcher stopped")
}

// Trigger manual regeneration
hot_reload_regenerate :: proc() {
	if code := regenerate_static(); code != EXIT_SUCCESS {
		wayu_exit(code)
	}
}

// ============================================================================
// CLI Commands
// ============================================================================

// Handle watch command
handle_watch_command :: proc(action: string, args: []string) {
	// Check for help flag early
	if action == "--help" || action == "-h" || action == "help" {
		print_watch_help()
		return
	}

	// Check if wayu is initialized
	if !check_wayu_initialized() {
		wayu_exit(EXIT_CONFIG)
	}

	if wayu.dry_run {
		switch action {
		case "", "start":
			print_info("Dry run: would start the file watcher")
			return
		case "regenerate", "regen":
			print_info("Dry run: would rebuild stale scripts and regenerate shell init files")
			return
		case "stop":
			print_info("Dry run: would stop the watcher if running")
			return
		}
	}

	switch action {
	case "", "start":
		// Take the watcher lock first: it is the one "already running" check.
		if !watcher_lock_take() {
			print_warning("Watcher is already running")
			pid := read_watcher_pid()
			if pid > 0 {
				fmt.printfln("PID: %d", pid)
			}
			fmt.println("Use 'wayu watch stop' to stop it first")
			return
		}

		// Initialize and start
		paths := get_default_watch_paths()
		defer {
			for path in paths {
				delete(path)
			}
			delete(paths)
		}

		hot_reload_init(paths, default_file_change_callback)
		hot_reload_start()

		// Run indefinitely until interrupted
		keep_running := true
		for keep_running && intrinsics.atomic_load(&_watcher_interrupt) == 0 {
			time.sleep(100 * time.Millisecond)

			sync.mutex_lock(&g_watcher.mutex)
			keep_running = g_watcher.watching && !g_watcher.stop_signal
			sync.mutex_unlock(&g_watcher.mutex)
		}

		// Clean up on exit
		hot_reload_stop()

	case "stop":
		if !is_watcher_running() {
			remove_watcher_pid_if_free()
			print_warning("Watcher is not running")
			return
		}

		// Signal only the process that holds the watcher lock, and only
		// when the PID file agrees (a stale PID file may name any process).
		pid := read_watcher_pid()
		holder := watcher_lock_holder()
		for _ in 0 ..< 20 {
			if holder == 0 || holder == pid {
				break
			}
			time.sleep(50 * time.Millisecond)
			pid = read_watcher_pid()
			holder = watcher_lock_holder()
		}
		if holder == 0 {
			print_warning("Watcher is not running")
			return
		}
		if pid <= 0 || pid != holder {
			print_warning(
				"%s/%s is held by pid %d but the PID file says %d; not signalling either",
				wayu.data,
				WATCHER_LOCK_FILE,
				holder,
				pid,
			)
			wayu_exit(EXIT_FAILURE)
		}
		stop_existing_watcher(pid)
		if watcher_lock_holder() == pid {
			print_error_simple("Could not stop watcher (pid %d still holds the lock)", pid)
			wayu_exit(EXIT_FAILURE)
		}

		print_success("Watcher stopped")

	case "status":
		if is_watcher_running() {
			pid := read_watcher_pid()
			print_success("Watcher is running")
			if pid > 0 {
				fmt.printfln("PID: %d", pid)
			}
		} else {
			print_info("Watcher is not running")
		}

	case "regenerate", "regen":
		hot_reload_regenerate()

	case "help", "-h", "--help":
		print_watch_help()

	case:
		print_error("Unknown watch action: %s", action)
		print_watch_help()
		wayu_exit(EXIT_USAGE)
	}
}

// Print watch command help
print_watch_help :: proc() {
	help_usage(
		"wayu watch [start|stop|status|regenerate]",
		"wayu reload [start|stop|status|regenerate]",
	)
	help_description(
		"Watch config files and regenerate init files. 'reload' is an alias of 'watch'. Changes are debounced (500ms) before triggering regeneration.",
	)
	help_panel(
		"Actions",
		{
			{"start", "", "Start watching for changes (default)"},
			{"stop", "", "Stop the watcher"},
			{"status", "", "Check if watcher is running"},
			{"regenerate", "", "Manually trigger regeneration"},
		},
	)
	if spec := find_command_spec_by_name("watch"); spec != nil {
		help_options_panel(spec)
	}

	help_examples(
		"Examples",
		{
			{"Start watching", "wayu watch"},
			{"", "wayu watch start"},
			{"Stop a watcher running elsewhere", "wayu watch stop"},
			{"Check status", "wayu watch status"},
		},
	)
	help_notes(
		"Watched files",
		{
			"wayu.toml",
			"entries.json (PATH entries, aliases, constants)",
			"secrets.json (encrypted constants)",
		},
	)
}

// ============================================================================
// Watcher Thread
// ============================================================================

Watch_Debounce :: struct {
	last:             time.Tick,
	pending, secrets: bool,
}

watch_debounce_note :: proc(d: ^Watch_Debounce, tick: time.Tick, secrets: bool) {
	d.last = tick
	d.pending = true
	d.secrets = d.secrets || secrets
}

watch_debounce_take :: proc(
	d: ^Watch_Debounce,
	tick: time.Tick,
	delay_ms: int,
) -> (
	regenerate, invalidate_secrets: bool,
) {
	if !d.pending || time.tick_diff(d.last, tick) < time.Duration(delay_ms) * time.Millisecond {
		return
	}

	invalidate_secrets = d.secrets
	d^ = {}
	return true, invalidate_secrets
}

// Thread procedure for file watching
watcher_thread_proc :: proc() {
	debounce: Watch_Debounce

	for {
		// Check stop signal
		sync.mutex_lock(&g_watcher.mutex)
		should_stop := g_watcher.stop_signal
		sync.mutex_unlock(&g_watcher.mutex)

		if should_stop || intrinsics.atomic_load(&_watcher_interrupt) != 0 {
			break
		}

		// Check for file changes
		changed_files := check_file_changes()
		defer {
			for file in changed_files {
				delete(file)
			}
			delete(changed_files)
		}

		now := time.tick_now()
		for file in changed_files {
			if file == scripts_dir() {
				watch_refresh_sources()
			}

			print_info("Change detected: %s", file)
			watch_debounce_note(&debounce, now, watch_path_is_secrets(file))
		}

		if ready, secrets := watch_debounce_take(&debounce, now, g_watcher.debounce_ms); ready {
			if secrets {
				secrets_cache_invalidate()
			}

			// Strict store readers exit on bad data. Run the ordinary one-shot
			// command in its own process: an interrupted save cannot take down
			// the watcher, and the next event starts from a clean config cache.
			self := wayu_self_path()
			if len(self) == 0 || !os.is_file(self) {
				self = "wayu"
			}

			ok, _ := run_command_passthrough_timeout(
				{self, "reload", "regenerate", "--shell", shell_config_name(wayu.shell)},
				0,
				interrupt = &_watcher_interrupt,
			)

			if intrinsics.atomic_load(&_watcher_interrupt) != 0 do break
			if !ok {
				fmt.eprintln("wayu: refresh failed, waiting for the next change")
			}
		}

		// This thread polls forever: os.stat and regeneration allocate from
		// the (thread-local) temp allocator, which nothing else frees here.
		free_all(context.temp_allocator)

		// Sleep to avoid busy-waiting
		time.sleep(100 * time.Millisecond)
	}
}

// ============================================================================
// Signal handling
// ============================================================================

// Keep the lock and PID file until the refresh subprocess has stopped its
// compiler and the watcher thread has reaped the refresh. The main thread
// restores the default disposition and re-raises the signal after joining.
@(private = "file")
_watcher_interrupt: i32

@(private = "file")
WATCHER_SIGNALS :: [?]posix.Signal{.SIGINT, .SIGTERM, .SIGHUP}

@(private = "file")
watcher_signal_handler :: proc "c" (sig: posix.Signal) {
	intrinsics.atomic_store(&_watcher_interrupt, i32(sig))
}

watcher_install_signal_handlers :: proc() {
	intrinsics.atomic_store(&_watcher_interrupt, 0)
	for sig in WATCHER_SIGNALS {
		posix.signal(sig, watcher_signal_handler)
	}
}

watcher_uninstall_signal_handlers :: proc() {
	for sig in WATCHER_SIGNALS {
		posix.signal(sig, auto_cast posix.SIG_DFL)
	}
}

// Check all watched files for modifications
check_file_changes :: proc() -> []string {
	changed := make([dynamic]string)

	sync.mutex_lock(&g_watcher.mutex)
	defer sync.mutex_unlock(&g_watcher.mutex)

	for path in g_watcher.watched_paths {
		last_mod, seen := g_watcher.last_modified[path]
		file_info, err := os.stat(path, context.temp_allocator)
		if err != nil {
			// Gone (or unreadable): a change when it was there before.
			if seen {
				delete_key(&g_watcher.last_modified, path)
				append(&changed, strings.clone(path))
			}
			continue
		}
		// Any other time is a change, also an earlier one: the wall clock was
		// corrected backward, or the file was restored with its old time.
		if !seen || file_info.modification_time != last_mod {
			g_watcher.last_modified[path] = file_info.modification_time
			// New since the first poll, or modified.
			if seen || g_watcher.primed {
				append(&changed, strings.clone(path))
			}
		}
	}
	g_watcher.primed = true

	defer delete(changed)
	result := make([]string, len(changed))
	for i := 0; i < len(changed); i += 1 {
		result[i] = changed[i]
	}
	return result
}

// ============================================================================
// Regeneration
// ============================================================================

// Regenerate the shell init files (core + path_sync + plugin runtime)
// from wayu.toml and entries.json. These are the files init.<ext> actually
// sources, so a hot reload is picked up by the next shell (or by sourcing
// <data>/init.<ext> again).
// The old implementation wrote an orphaned wayu_static.<ext> that nothing
// sourced and crashed on missing/malformed TOML.
regenerate_static :: proc() -> int {
	print_info("Regenerating shell init files...")

	toml_path := fmt.aprintf("%s/wayu.toml", wayu.config)
	defer delete(toml_path)

	if !os.exists(toml_path) {
		print_warning("No wayu.toml found at %s - nothing to regenerate", toml_path)
		return EXIT_SUCCESS
	}

	// Build with the scripts lock before taking the config lock. A first
	// built script puts <data>/bin on PATH.
	if built, failed := scripts_build_stale(quiet = true); built > 0 || failed > 0 {
		print_info("Scripts rebuilt: %d, failed: %d", built, failed)
	}

	if !config_lock_acquire() {
		print_warning("Could not take the config lock; nothing regenerated")
		return EXIT_IOERR
	}

	defer config_lock_release()

	code := regenerate_checked_config(toml_path, EXIT_CONFIG)
	if code == EXIT_IOERR {
		print_error_simple("Correct the runtime path above and run wayu build.")
	}

	if code != EXIT_SUCCESS do return code

	core_path := fmt.aprintf("%s/core.%s", wayu.data, get_shell_extension(wayu.shell))
	defer delete(core_path)

	print_success("Shell init files regenerated")
	fmt.printfln("  File: %s", core_path)
	return EXIT_SUCCESS
}

// Default callback for file changes
default_file_change_callback :: proc(event: FileWatcherEvent, path: string) {
	// This is called from the debounced handler
	// The actual regeneration happens in watcher_thread_proc
	#partial switch event {
	case .Created:
		print_info("File created: %s", path)
	case .Modified:
		print_info("File modified: %s", path)
	case .Deleted:
		print_info("File deleted: %s", path)
	}
}

// ============================================================================
// PID File Management
// ============================================================================

// Write the watcher PID file: a private temp file (0600, O_EXCL|O_NOFOLLOW)
// renamed over it, so a symlink planted at the path is replaced, never
// followed.
write_watcher_pid :: proc() {
	pid := os.get_pid()
	pid_str := fmt.tprintf("%d", pid)

	if g_watcher.pid_file == "" {
		g_watcher.pid_file = fmt.aprintf("%s/%s", wayu.data, WATCHER_PID_FILE)
	}

	tmp := fmt.tprintf("%s.tmp.%d", g_watcher.pid_file, pid)
	if _, lerr := os.lstat(tmp, context.temp_allocator); lerr == nil {
		_ = os.remove(tmp)
	}
	ok := create_file_exclusive(tmp, pid_str, 0o600) == .NONE
	if ok && os.rename(tmp, g_watcher.pid_file) != nil {
		_ = os.remove(tmp)
		ok = false
	}
	if !ok {
		print_warning("Could not write PID file: %s", g_watcher.pid_file)
	}
}

// Remove watcher PID file.
//
// Falls back to the canonical path when g_watcher.pid_file is empty, which
// happens when `stop` / `status` run in a different process than `start`
// (globals aren't shared across processes).
remove_watcher_pid :: proc() {
	path := g_watcher.pid_file
	ownership := false
	if path == "" {
		path = fmt.aprintf("%s/%s", wayu.data, WATCHER_PID_FILE)
		ownership = true
	}
	defer if ownership do delete(path)

	if os.exists(path) {
		os.remove(path)
	}
}

// Read watcher PID from file
read_watcher_pid :: proc() -> int {
	pid_file := fmt.aprintf("%s/%s", wayu.data, WATCHER_PID_FILE)
	defer delete(pid_file)

	if !os.exists(pid_file) {
		return 0
	}

	content, read_err := read_entire_file_capped(pid_file, context.temp_allocator)
	if read_err != nil {
		return 0
	}

	pid_str := strings.trim_space(string(content))
	pid, _ := strconv.parse_int(pid_str)
	return pid
}

// Take the watcher lock for the life of this process. False when another
// process holds it (a watcher runs); exits EXIT_IOERR when the lock file
// cannot be opened.
watcher_lock_take :: proc() -> bool {
	if _watcher_lock != nil {
		return true
	}
	if !os.is_dir(wayu.data) {
		_ = make_directory_all(wayu.data)
	}
	path := fmt.tprintf("%s/%s", wayu.data, WATCHER_LOCK_FILE)
	f, err := os.open(path, {.Read, .Write, .Create}, os.perm_number(0o600))
	if err != nil {
		print_error("Cannot open %s: %v", path, err)
		wayu_exit(EXIT_IOERR)
	}
	if posix.lockf(posix.FD(os.fd(f)), .TLOCK, 0) != .OK {
		os.close(f)
		return false
	}
	_watcher_lock = f
	return true
}

// PID of the process holding <data>/watcher.lock, 0 when nobody does.
// Asked with fcntl(F_GETLK), which never takes the lock itself: probing with
// lockf(TLOCK) made `watch status` hold it for a moment, and a concurrent
// `watch stop` then saw "running" and signalled the stale PID file's pid.
watcher_lock_holder :: proc() -> int {
	path := fmt.tprintf("%s/%s", wayu.data, WATCHER_LOCK_FILE)
	f, err := os.open(path, {.Read, .Write})
	if err != nil {
		return 0
	}
	defer os.close(f)
	lk := posix.flock {
		l_type   = .WRLCK,
		l_whence = 0, // SEEK_SET
		l_start  = 0,
		l_len    = 0, // to EOF and beyond: the whole range lockf locks
	}
	if posix.fcntl(posix.FD(os.fd(f)), .GETLK, &lk) == -1 {
		return 0
	}
	if lk.l_type == .UNLCK {
		return 0
	}
	return int(lk.l_pid)
}

// Is a watcher running: does another process hold <data>/watcher.lock?
// The PID file alone is no proof. Only a stop command cleans stale PID files.
is_watcher_running :: proc() -> bool {
	if _watcher_lock != nil {
		return true // this process is the watcher
	}
	return watcher_lock_holder() > 0
}

// Stop the watcher `pid` (the PID file's pid, verified to be the process
// holding the watcher lock): SIGTERM, then SIGKILL if it still holds the
// lock after 2 s. Never signals a pid that does not hold the lock.
stop_existing_watcher :: proc(pid: int) {
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		posix.kill(posix.pid_t(pid), posix.Signal.SIGTERM)
		for _ in 0 ..< 40 {
			time.sleep(50 * time.Millisecond)
			if watcher_lock_holder() != pid {
				remove_watcher_pid_if_free()
				return
			}
		}
		if watcher_lock_holder() == pid {
			posix.kill(posix.pid_t(pid), posix.Signal.SIGKILL)
			time.sleep(100 * time.Millisecond)
		}
	}
	remove_watcher_pid_if_free()
}

// Remove the PID file unless a watcher (re)took the lock meanwhile.
@(private = "file")
remove_watcher_pid_if_free :: proc() {
	if watcher_lock_holder() == 0 {
		remove_watcher_pid()
	}
}

// ============================================================================
// Helper Functions
// ============================================================================

// Is `path` the encrypted store (<data>/secrets.json)?
watch_path_is_secrets :: proc(path: string) -> bool {
	return path == secrets_store_path()
}

// Get default paths to watch
get_default_watch_paths :: proc() -> []string {
	paths := make([dynamic]string)

	// Watch missing inputs too, so creating the first entry is an event.
	append(&paths, fmt.aprintf("%s/wayu.toml", wayu.config), entries_file_path(context.allocator))
	for ext in ([]string{"zsh", "bash", "fish"}) {
		append(&paths, fmt.aprintf("%s/config.%s", wayu.config, ext))
	}

	// secrets.json, also before the first secret creates it: new values
	// invalidate the session cache, and an empty/non-empty store changes
	// core's Secrets section (OKAMI-361).
	append(&paths, strings.clone(secrets_store_path()))

	// Script sources: an edit rebuilds the script (regenerate_static).
	if os.is_dir(scripts_dir()) {
		script_watch_paths(&paths)
	} else {
		append(&paths, strings.clone(scripts_dir()))
	}

	defer delete(paths)
	result := make([]string, len(paths))
	for i := 0; i < len(paths); i += 1 {
		result[i] = paths[i]
	}
	return result
}

// A new script must stay watched after its first build. Carry the recorded
// mtimes over to the new keys without retaining freed path strings.
@(private = "file")
watch_refresh_sources :: proc() {
	paths := get_default_watch_paths()
	sync.mutex_lock(&g_watcher.mutex)
	defer sync.mutex_unlock(&g_watcher.mutex)

	mtimes := make(map[string]time.Time)
	for path in paths {
		if mtime, ok := g_watcher.last_modified[path]; ok {
			mtimes[path] = mtime
		}
	}

	delete(g_watcher.last_modified)
	for path in g_watcher.watched_paths {delete(path)}

	delete(g_watcher.watched_paths)
	g_watcher.watched_paths = paths
	g_watcher.last_modified = mtimes
}
