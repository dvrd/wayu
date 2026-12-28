package wayu

import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

NATIVE_LIMIT_KEYS :: []string{"capture_bytes", "undo_bytes", "history_bytes", "history_entries"}

// Default history window per source (native, and the launching shell's):
// 10,000 commands or 4 MiB, whichever is reached first. Older commands stay
// on disk for Up/Down and Ctrl+R. [settings] history_entries/history_bytes
// override them; 0 means no limit.
NATIVE_HISTORY_ENTRIES_DEFAULT :: 10_000
NATIVE_HISTORY_BYTES_DEFAULT :: 4 * 1024 * 1024

// A command substitution's output is held in memory until it ends: past
// 1 GiB the command stops (status 65) instead of the machine running out
// of memory, as fish does. [settings] capture_bytes overrides it; 0 means
// no limit.
NATIVE_CAPTURE_BYTES_DEFAULT :: 1024 * 1024 * 1024

native_resource_limits :: proc(s: ^Native_Session) {
	s.capture_bytes = NATIVE_CAPTURE_BYTES_DEFAULT
	s.history_entries = NATIVE_HISTORY_ENTRIES_DEFAULT
	s.history_bytes = NATIVE_HISTORY_BYTES_DEFAULT
	content, ok := get_cached_toml_content()
	if !ok {
		return
	}

	doc, _ := toml_doc_parse_alloc(content, context.temp_allocator)
	limits := [?]^int{&s.capture_bytes, &s.undo_bytes, &s.history_bytes, &s.history_entries}

	assert(len(limits) == len(NATIVE_LIMIT_KEYS))
	for key, i in NATIVE_LIMIT_KEYS {
		v := get_toml_value(&doc, fmt.tprintf("settings.%s", key))
		if v != nil && v.type == .INTEGER && v.int_val >= 0 {
			limits[i]^ = v.int_val
		}
	}
}

// Each managed name retains the input it had before wayu first set it.
// This keeps self-references and references to later entries stable across
// reloads without retaining a copy of the entire environment.
Native_Config_Export :: struct {
	initial:  string,
	was_set:  bool,
	value:    string,
	resolved: bool,
}

// What the last reload applied, so the next one can undo exactly that.
Native_Config_State :: struct {
	// Fingerprint of the watched files when they were last read.
	stamp:       u64,
	// Plain constants exported from entries.json.
	env:         map[string]Native_Config_Export,
	// PATH dirs added from config that were not in PATH already.
	owned_paths: [dynamic]string,
	// Directories listed in alias-sources.conf.
	source_dirs: [dynamic]string,
	// Alias maps replaced while a command line was running; its parsed
	// tokens may still point into them.
	retired:     [dynamic]map[string][dynamic]ShellStatement,
	// Open descriptors for the stamp's files and the directories holding
	// them, and their fstat fingerprint: the quick check before each line.
	quick_fds:   [dynamic]posix.FD,
	quick_stamp: u64,
	quick_ready: bool,
}

// Load the config at startup. Unlike the other commands, a malformed
// entries.json is reported and the session starts anyway.
native_configure :: proc(s: ^Native_Session) {
	native_resource_limits(s)
	// It is often the login shell, and the shell is where the file gets fixed.
	if !native_reload(s) {
		fmt.eprintln(
			"wayu: started without its PATH entries, aliases and constants; they load at the next prompt once the file is fixed.",
		)
	}
}

// A login shell on macOS starts with PATH=/usr/bin:/bin:/usr/sbin:/sbin; zsh
// and bash add /usr/local/bin and the rest through path_helper, which their
// /etc/zprofile and /etc/profile run. The native shell reads no host rc files,
// so a login session does the same itself.
native_login_path :: proc() {
	if ODIN_OS == .Darwin {
		path := native_system_path("/etc", os.get_env("PATH", context.temp_allocator))
		_ = os.set_env("PATH", path)
	}
}

// What path_helper builds: the lines of <etc>/paths, then of each file in
// <etc>/paths.d in name order, then the inherited PATH, each directory once.
native_system_path :: proc(etc, inherited: string, allocator := context.temp_allocator) -> string {
	context.temp_allocator = allocator
	dirs := make([dynamic]string, context.temp_allocator)
	add_lines :: proc(dirs: ^[dynamic]string, file: string) {
		data, err := read_entire_file_capped(file, context.temp_allocator)
		if err != nil {
			return
		}

		for line in strings.split_lines(string(data), context.temp_allocator) {
			if dir := strings.trim_space(line); dir != "" {
				append(dirs, dir)
			}
		}
	}

	add_lines(&dirs, fmt.tprintf("%s/paths", etc))
	if dir, err := os.open(fmt.tprintf("%s/paths.d", etc)); err == nil {
		infos, read_err := os.read_dir(dir, -1, context.temp_allocator)
		os.close(dir)
		if read_err == nil {
			names := make([dynamic]string, context.temp_allocator)
			for info in infos {
				if info.type == .Regular {
					append(&names, info.name)
				}
			}

			slice.sort(names[:])
			for name in names {
				add_lines(&dirs, fmt.tprintf("%s/paths.d/%s", etc, name))
			}
		}
	}

	for dir in strings.split(inherited, ":", context.temp_allocator) {
		if dir != "" {
			append(&dirs, dir)
		}
	}

	seen := make(map[string]bool, context.temp_allocator)
	unique := make([dynamic]string, context.temp_allocator)
	for dir in dirs {
		if !seen[dir] {
			seen[dir] = true
			append(&unique, dir)
		}
	}

	return strings.join(unique[:], ":", allocator)
}

// Fingerprint (device, inode, size, mtime) of every file whose change
// alters the session's aliases, PATH, constants or managed functions.
native_config_stamp :: proc(s: ^Native_Session) -> u64 {
	watch :: proc(h: ^u64, path: string) {
		st: posix.stat_t
		values: [5]i64 = -1
		if posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK {
			values = {
				i64(st.st_dev),
				i64(st.st_ino),
				i64(st.st_size),
				i64(st.st_mtim.tv_sec),
				i64(st.st_mtim.tv_nsec),
			}
		}
		h^ = hash.fnv64a(transmute([]u8)path, h^)
		h^ = hash.fnv64a(mem.slice_to_bytes(values[:]), h^)
	}

	h := u64(0xcbf29ce484222325)
	watch(&h, entries_file_path())
	watch(&h, fmt.tprintf("%s/%s", wayu.config, ALIAS_SOURCES_FILE))
	watch(&h, fmt.tprintf("%s/functions", wayu.data))
	watch(&h, scripts_bin_dir())
	for dir in s.config.source_dirs {
		watch(&h, dir)
	}

	return h
}

// Reload at a prompt when a wayu command (from this or another terminal)
// changed the config since the last load.
native_reload_if_changed :: proc(s: ^Native_Session) {
	native_free_retired(s)
	// Quick check first: fstat on descriptors kept open needs no path lookup,
	// which was most of the cost of stat-ing each file by path (35 us of the
	// 200 us from Enter to the next prompt). wayu replaces entries.json, which
	// changes its directory; an edit in place changes the file; a removed
	// directory loses its last link. Anything else would also have to change
	// one of these to change the stamp below.
	if s.config.quick_ready && native_config_quick_stamp(s) == s.config.quick_stamp {
		return
	}
	native_config_quick_open(s)
	s.config.quick_stamp = native_config_quick_stamp(s)
	s.config.quick_ready = true
	if native_config_stamp(s) != s.config.stamp {
		_ = native_reload(s)
		// The reload may change the source directories to watch.
		s.config.quick_ready = false
	}
}

// Open the stamp's paths and the directories holding wayu's files, closing
// the previous set. A path that doesn't exist yet appears in its directory.
native_config_quick_open :: proc(s: ^Native_Session) {
	for fd in s.config.quick_fds {posix.close(fd)}
	clear(&s.config.quick_fds)
	paths := [dynamic]string{}
	defer delete(paths)
	append(
		&paths,
		entries_file_path(),
		fmt.tprintf("%s/%s", wayu.config, ALIAS_SOURCES_FILE),
		fmt.tprintf("%s/functions", wayu.data),
		scripts_bin_dir(),
		wayu.data,
		wayu.config,
	)
	append(&paths, ..s.config.source_dirs[:])
	for path in paths {
		fd := posix.open(
			strings.clone_to_cstring(path, context.temp_allocator),
			{.CLOEXEC, .NONBLOCK},
		)
		if fd >= 0 {
			append(&s.config.quick_fds, fd)
		}
	}
}

native_config_quick_stamp :: proc(s: ^Native_Session) -> u64 {
	h := u64(0xcbf29ce484222325)
	for fd in s.config.quick_fds {
		st: posix.stat_t
		values: [6]i64 = -1
		if posix.fstat(fd, &st) == .OK {
			values = {
				i64(st.st_ino),
				i64(st.st_nlink),
				i64(st.st_size),
				i64(st.st_mtim.tv_sec),
				i64(st.st_mtim.tv_nsec),
				i64(st.st_ctim.tv_nsec),
			}
		}
		h = hash.fnv64a(mem.slice_to_bytes(values[:]), h)
	}
	return h
}

native_free_retired :: proc(s: ^Native_Session) {
	for &aliases in s.config.retired {
		native_aliases_destroy(&aliases)
	}

	clear(&s.config.retired)
}

// Apply entries.json, alias-sources.conf, functions/ and the scripts bin dir
// to the session, replacing what the previous load applied. On a malformed
// entries.json it reports the error and keeps the current config.
native_reload :: proc(s: ^Native_Session) -> bool {
	// Taken before reading anything, so a write that lands mid-load triggers
	// another. When the source directory list changes, the next check sees a
	// different stamp and reloads once more.
	s.config.stamp = native_config_stamp(s)
	sources := read_alias_sources()
	defer cleanup_alias_sources(sources)

	for dir in s.config.source_dirs {
		delete(dir)
	}

	clear(&s.config.source_dirs)
	for source in sources {
		append(&s.config.source_dirs, strings.clone(source.path))
	}

	store, err, ok := entries_read()
	if !ok {
		fmt.eprintfln("wayu: %s", err)
		return false
	}
	defer entries_store_destroy(&store)

	native_reload_env(s, &store)
	native_reload_path(s, &store)

	append(&s.config.retired, s.aliases)
	s.aliases = make(map[string][dynamic]ShellStatement)

	for a in store.aliases {
		if !a.host_only {
			native_load_alias(s, a.name, a.value)
		}
	}

	for source in sources {
		for name in alias_source_names(source) {
			if is_safe_alias_name(name) && name not_in s.aliases {
				native_load_alias(s, name, alias_source_command(source, name))
			}
		}
	}

	native_functions_load(s)
	return true
}

// Do not feed a managed export back into its own definition. A reference
// to a later entry still sees a session override, including an unset.
@(private = "file")
native_constant_input :: proc(
	s: ^Native_Session,
	name: string,
	exports: map[string]Native_Config_Export,
	current := "",
) -> (
	string,
	bool,
) {
	entry, managed := exports[name]
	pending := managed && !entry.resolved
	if pending && name == current {
		return entry.initial, entry.was_set
	}

	if value, local := s.locals[name]; local {
		return value, true
	}

	value, exists := os.lookup_env(name, context.temp_allocator)
	if pending && exists {
		if prev, had := s.config.env[name]; had && prev.value == value {
			return entry.initial, entry.was_set
		}
	}

	return value, exists
}

// Constants are data. Do not pass their text through the command parser,
// even in a default word. Substituted values are copied without rescanning.
native_constant :: proc(
	s: ^Native_Session,
	text, current: string,
	exports: map[string]Native_Config_Export,
	depth := 0,
) -> string {
	if depth >= 64 {
		return text
	}

	sb := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(text); {
		if text[i] != '$' {
			strings.write_byte(&sb, text[i])
			i += 1
			continue
		}

		i += 1
		if n := var_name_prefix_len(text[i:]); n != 0 {
			value, _ := native_constant_input(s, text[i:i + n], exports, current)
			strings.write_string(&sb, value)
			i += n
			continue
		}

		if i >= len(text) || text[i] != '{' {
			strings.write_byte(&sb, '$')
			continue
		}

		close := matching_brace(text[i + 1:])
		if close < 0 {
			strings.write_string(&sb, text[i - 1:])
			break
		}

		body := text[i + 1:i + 1 + close]
		start := i - 1
		i += 2 + close
		length := strings.has_prefix(body, "#")
		if length {
			body = body[1:]
		}

		n := var_name_prefix_len(body)
		op := body[n:]
		if n == 0 ||
		   !env_brace_op_is_safe(op, length) ||
		   (op != "" && !strings.contains("-+:", op[:1])) {
			strings.write_string(&sb, text[start:i])
			continue
		}

		name := body[:n]
		value, exists := native_constant_input(s, name, exports, current)

		if length {
			value = fmt.tprintf("%d", utf8.rune_count_in_string(value))
		} else if op != "" {
			if op[0] == ':' {
				exists = exists && value != ""
				op = op[1:]
			}

			switch op[0] {
			case '+', '-':
				if exists == (op[0] == '+') {
					value = native_constant(s, op[1:], current, exports, depth + 1)
				}
			case:
				value = text[start:i]
			}
		}

		strings.write_string(&sb, value)
	}

	return strings.to_string(sb)
}

native_reload_env :: proc(s: ^Native_Session, store: ^EntryStore) {
	next := make(map[string]Native_Config_Export)
	for entry in store.env {
		if entry.secret ||
		   !is_shell_var_name(entry.name) ||
		   protected_env_name_error(entry.name) != "" {
			continue
		}

		initial: string
		was_set: bool
		if prev, had := s.config.env[entry.name]; had {
			initial, was_set = prev.initial, prev.was_set
		} else {
			initial, was_set = native_constant_input(s, entry.name, nil)
		}

		next[strings.clone(entry.name)] = Native_Config_Export {
			initial = strings.clone(initial),
			was_set = was_set,
		}
	}

	// Remove old exports before resolving references in store order. A
	// session override still belongs to the user and remains visible.
	for name, prev in s.config.env {
		if name not_in next && os.get_env(name, context.temp_allocator) == prev.value {
			_ = os.unset_env(name)
		}
	}

	for entry in store.env {
		if entry.name not_in next do continue
		text := expand_leading_tilde_to_home_var(entry.value, context.temp_allocator)
		value := native_constant(s, text, entry.name, next)
		if prev, had := s.config.env[entry.name]; !had || prev.value != value {
			if err := os.set_env(entry.name, value); err != nil {
				fmt.eprintfln("wayu: export %s: %v", entry.name, err)
			}

			// As `export`: the exported value replaces a session variable.
			native_forget(&s.locals, entry.name)
		}

		exported := &next[entry.name]
		exported.value = strings.clone(value)
		exported.resolved = true
	}

	for name, prev in s.config.env {
		delete(name)
		delete(prev.value)
		delete(prev.initial)
	}

	delete(s.config.env)
	s.config.env = next
}

native_reload_path :: proc(s: ^Native_Session, store: ^EntryStore) {
	front := make([dynamic]string, context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)
	// Only prepend wayu's scripts directory when it exists.
	if bin := script_path_value(); bin != "" && os.is_dir(bin) {
		append(&front, bin)
		seen[bin] = true
	}

	for entry in store.paths {
		dir := expand_env_vars(entry.dir, true)
		defer delete(dir)

		if dir != "" && !seen[dir] {
			copy_dir := strings.clone(dir, context.temp_allocator)
			append(&front, copy_dir)
			seen[copy_dir] = true
		}
	}

	// Dirs a previous load added and the config no longer lists leave PATH.
	owned := make(map[string]bool, context.temp_allocator)
	dropped := false
	for dir in s.config.owned_paths {
		owned[dir] = true
		dropped = dropped || !seen[dir]
	}

	old := os.get_env("PATH", context.temp_allocator)
	present := make(map[string]bool, context.temp_allocator)
	for dir in strings.split(old, ":", context.temp_allocator) {
		present[dir] = true
	}

	next_owned := make([dynamic]string)
	for dir in front {
		if owned[dir] || !present[dir] {
			append(&next_owned, strings.clone(dir))
		}
	}

	if len(front) > 0 || dropped {
		path := make([dynamic]string, context.temp_allocator)
		append(&path, ..front[:])
		for dir in strings.split(old, ":", context.temp_allocator) {
			if old != "" && !seen[dir] && !owned[dir] {
				append(&path, dir)
				seen[dir] = true
			}
		}

		_ = os.set_env("PATH", strings.join(path[:], ":", context.temp_allocator))
	}

	for dir in s.config.owned_paths {
		delete(dir)
	}

	delete(s.config.owned_paths)
	s.config.owned_paths = next_owned
}

native_aliases_destroy :: proc(aliases: ^map[string][dynamic]ShellStatement) {
	for name, &parts in aliases {
		for &st in parts {
			for &token in st.tokens {
				if token.kind == .Op {
					delete(token.op)
				}
			}
		}

		shell_statements_destroy(&parts)
		delete(name)
	}

	delete(aliases^)
}

native_load_alias :: proc(s: ^Native_Session, name, command: string) {
	parts := shell_parse_statements(command, .POSIX, true)
	if len(parts) != 1 || parts[0].error != "" {
		fmt.eprintfln("wayu: unsupported alias definition for %s", name)
		shell_statements_destroy(&parts)
		return
	}

	// Operator tokens borrow the definition text. Alias sources and the
	// entry store are released before the editor evaluates its first line.
	for &token in parts[0].tokens {
		if token.kind == .Op {
			token.op = strings.clone(token.op)
		}
	}

	s.aliases[strings.clone(name)] = parts
}

// Limits on what one line's aliases expand to. An alias whose definition
// runs another alias twice doubles with each level: 18 such entries once made
// one command take 962 MB. Each alias may still expand once per command head.
NATIVE_ALIAS_DEPTH_MAX :: 64
NATIVE_ALIAS_TOKENS_MAX :: 65536

// Expand aliases at command heads into output. False when the expansion would
// nest deeper than NATIVE_ALIAS_DEPTH_MAX or produce more than
// NATIVE_ALIAS_TOKENS_MAX tokens; output is then incomplete and must not run.
native_alias_tokens :: proc(
	s: ^Native_Session,
	tokens: []ShellToken,
	output: ^[dynamic]ShellToken,
	active: ^map[string]bool,
	at_head: ^bool,
	target: ^bool,
) -> bool {
	for t in tokens {
		if t.kind == .Op {
			_, _, redirect := native_redirection(t.op)
			target^ = redirect
			if !target^ {
				at_head^ = true
			}
		} else if target^ {
			target^ = false
		} else if at_head^ {
			name := t.word.text
			alias, found := s.aliases[name]
			literal := true
			for expand in t.word.active {
				if !expand {
					literal = false
					break
				}
			}
			if found && literal && !active^[name] {
				if len(active^) >= NATIVE_ALIAS_DEPTH_MAX {
					return false
				}
				active^[name] = true
				start := len(output^)
				if !native_alias_tokens(s, alias[0].tokens[:], output, active, at_head, target) {
					return false
				}
				for &expanded in output^[start:] {
					expanded.line = t.line
				}

				delete_key(active, name)
				continue
			}
			at_head^ = native_assignment(t.word)
		}
		if len(output^) >= NATIVE_ALIAS_TOKENS_MAX {
			return false
		}
		append(output, t)
	}
	return true
}

Native_Function :: struct {
	shell, path: string,
}

native_functions_load :: proc(s: ^Native_Session) {
	for name, fn in s.functions {
		delete(name)
		delete(fn.shell)
		delete(fn.path)
	}

	delete(s.functions)
	s.functions = nil
	dir := fmt.tprintf("%s/functions", wayu.data)
	handle, err := os.open(dir)
	if err != nil {
		return
	}
	defer os.close(handle)
	entries, read_err := os.read_dir(handle, -1, context.temp_allocator)
	if read_err != nil {
		return
	}
	s.functions = make(map[string]Native_Function)
	// Prefer the configured shell, then use a stable order for other languages.
	for shell in ([]string{wayu.shell_ext, "zsh", "bash", "fish"}) {
		suffix := fmt.tprintf(".%s", shell)
		for entry in entries {
			if entry.type != .Regular || !strings.has_suffix(entry.name, suffix) {
				continue
			}
			name := strings.trim_suffix(entry.name, suffix)
			if _, exists := s.functions[name]; exists || !is_shell_identifier(name) {
				continue
			}
			s.functions[strings.clone(name)] = {
				strings.clone(shell),
				fmt.aprintf("%s/%s", dir, entry.name),
			}
		}
	}
}

native_function_args :: proc(fn: Native_Function, args: []string) -> []string {
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, fn.shell)
	switch fn.shell {
	case "fish":
		append(
			&cmd,
			"--no-config",
			"-c",
			`source "$argv[1]"; or exit $status; "$argv[2]" $argv[3..-1]`,
			fn.path,
		)
	case "bash", "zsh":
		if fn.shell == "bash" {
			append(&cmd, "--noprofile", "--norc")
		} else {
			append(&cmd, "-f")
		}
		append(&cmd, "-c", `source "$1" || exit; shift; "$@"`, "wayu-function", fn.path)
	}
	append(&cmd, ..args)
	return cmd[:]
}

native_login_script_path :: proc() -> string {
	return fmt.tprintf("%s/login.wy", wayu.config)
}

// Only the first use of a legacy file needs the lock. Never overwrite a
// login.wy supplied by the user, including a dangling symlink.
native_prepare_login :: proc(path: string) -> bool {
	if _, err := os.lstat(path, context.temp_allocator); err == nil {
		return true
	}

	old := fmt.tprintf("%s/login.wayu", wayu.config)
	if !os.exists(old) {
		return true
	}

	if !config_lock_acquire() {
		return false
	}
	defer config_lock_release()

	if _, err := os.lstat(path, context.temp_allocator); err == nil || !os.exists(old) {
		return true
	}

	if !os.is_file(old) || !create_backup_cli(old, report_failure = false) {
		fmt.eprintfln("wayu: cannot back up %s", old)
		return false
	}

	// Publish the same file under the new name without replacing an
	// existing target. linkat also preserves relative dotfile symlinks.
	src := strings.clone_to_cstring(old, context.temp_allocator)
	dst := strings.clone_to_cstring(path, context.temp_allocator)
	if posix.linkat(posix.AT_FDCWD, src, posix.AT_FDCWD, dst, {}) != .OK {
		err := posix.errno()
		if err == .EEXIST {
			return true
		}

		fmt.eprintfln("wayu: cannot migrate %s: %s", old, posix.strerror(err))
		return false
	}

	before, after: posix.stat_t
	if posix.lstat(src, &before) != .OK ||
	   posix.lstat(dst, &after) != .OK ||
	   before.st_dev != after.st_dev ||
	   before.st_ino != after.st_ino {
		fmt.eprintfln("wayu: cannot verify %s, keeping %s", path, old)
		return false
	}

	if posix.unlink(src) != .OK {
		fmt.eprintfln("wayu: using %s but could not remove %s", path, old)
	} else {
		fmt.eprintln("wayu: backed up login.wayu and moved it to login.wy")
	}

	return true
}

native_source :: proc(s: ^Native_Session, path: string) -> int {
	if s.source_depth >= 32 {
		fmt.eprintln("source: nesting exceeds 32 files")
		return 1
	}
	data, err := read_entire_file_capped(path, context.temp_allocator)
	if err != nil {
		fmt.eprintfln("source: cannot read %s: %s", path, read_error_text(err))
		return 1
	}
	s.source_depth += 1
	defer s.source_depth -= 1

	mark := len(s.deferred)
	native_eval_at(s, string(data), {path, 1})
	native_run_deferred(s, mark)
	return s.status
}
