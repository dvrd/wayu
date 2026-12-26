// script.odin - `wayu script {new,edit,list,remove,import,build}`
//
// Scripts are standalone executables in any language of the table in
// script_langs.odin. Sources live in <data>/scripts/NAME.<ext> (the
// directory is the source of truth: there is no list of names elsewhere);
// <data>/bin/NAME is what runs, and core.<ext> puts <data>/bin first among
// wayu's PATH entries (see script_path_value):
//   interpreted: bin/NAME is a relative symlink to ../scripts/NAME.<ext>
//                and the source is 0755 (its shebang runs it);
//   compiled:    bin/NAME is the compiler's output, and bin/.NAME.hash holds
//                the FNV-1a hash of the source it was built from. The build
//                is stale when the hash differs or the binary is missing.
// Strings are temp-allocated throughout (short-lived CLI work; the watcher
// frees its temp allocator per poll).

package wayu

import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"

// Seconds a compiler may run before it is killed (swiftc cold starts are slow).
SCRIPT_COMPILE_TIMEOUT_MS :: 10 * 60 * 1000

ScriptInfo :: struct {
	name:   string, // command name (bin/NAME)
	source: string, // <data>/scripts/<file>
	bin:    string, // <data>/bin/NAME
	lang:   ^ScriptLang, // nil: unknown (no shebang, unknown extension)
	// Build command template: the source's `wayu: build =` header, else
	// the language's preset; "" = interpreted (see script_langs.odin).
	build:  string,
}

// The build command of a source: its header, else its language's preset.
script_build_cmd :: proc(lang: ^ScriptLang, head: string) -> string {
	if h := script_build_header(head); len(h) > 0 {
		return h
	}
	return lang.build if lang != nil else ""
}

// Name of a source file: script_split_file_name, but a source that declares
// its own build command (any language, OKAMI-369) drops any extension:
// `tool.c` → "tool".
@(private = "file")
script_name_of :: proc(file: string, head: string) -> string {
	name, ext := script_split_file_name(file)
	if len(ext) == 0 && len(script_build_header(head)) > 0 {
		if dot := strings.last_index_byte(file, '.'); dot > 0 {
			return file[:dot]
		}
	}
	return name
}

scripts_dir :: proc() -> string {return fmt.tprintf("%s/scripts", wayu.data)}
scripts_bin_dir :: proc() -> string {return fmt.tprintf("%s/bin", wayu.data)}

@(private = "file")
script_hash_file :: proc(name: string) -> string {
	return fmt.tprintf("%s/.%s.hash", scripts_bin_dir(), name)
}

// The value core.<ext> / path_sync put first among wayu's PATH entries, ""
// while <data>/bin holds no script: PATH is unchanged until the first
// script exists, and the PATH signature changes then, so open shells pick
// the dir up at their next prompt (script_sync_path). Temp-allocated.
script_path_value :: proc() -> string {
	dir := scripts_bin_dir()
	if !is_path_entry_safe(dir) {
		return ""
	}
	handle, err := os.open(dir)
	if err != nil {
		return ""
	}
	defer os.close(handle)
	infos, rerr := os.read_dir(handle, -1, context.temp_allocator)
	if rerr != nil {
		return ""
	}
	for info in infos {
		if !strings.has_prefix(info.name, ".") {
			return dir
		}
	}
	return ""
}

// Serialize source/bin changes independently. A compiler can take minutes,
// so acquire the config lock only for publication and always second.
@(private = "file")
_script_lock_file: ^os.File

@(private = "file")
script_lock :: proc() -> bool {
	if !os.is_dir(wayu.data) && make_wayu_dir(wayu.data) != nil && !os.is_dir(wayu.data) do return false
	path := fmt.tprintf("%s/.wayu.scripts.lock", wayu.data)
	f, err := os.open(path, {.Read, .Write, .Create}, os.perm_number(0o600))
	if err != nil {
		print_error("Cannot open %s: %v", path, err)
		return false
	}

	if !wayu_lock_wait(posix.FD(os.fd(f)), path) {
		os.close(f)
		return false
	}

	_script_lock_file = f
	return true
}

@(private = "file")
script_lock_or_exit :: proc() {
	if !script_lock() do wayu_exit(EXIT_IOERR)
}

@(private = "file")
script_unlock :: proc() {
	os.close(_script_lock_file)
	_script_lock_file = nil
}

// Regenerate the init files when <data>/bin went on or off PATH since
// `had_bin` (script_path_value before the change).
script_sync_path :: proc(had_bin: bool) -> bool {
	if had_bin != (len(script_path_value()) > 0) {
		if !config_lock_acquire() do return false
		defer config_lock_release()

		return regenerate_init_core_silently()
	}

	return true
}

script_sync_path_or_exit :: proc(had_bin: bool) {
	if !script_sync_path(had_bin) {
		print_error_simple("%s", PUBLISH_SAVED_ERROR); wayu_exit(EXIT_IOERR)
	}
}

// Name and extension of a source file name: `foo.py` → ("foo", "py");
// an extension no language uses stays part of the name (`foo.bar`, "").
script_split_file_name :: proc(file: string) -> (name: string, ext: string) {
	dot := strings.last_index_byte(file, '.')
	if dot > 0 && script_lang_by_ext(file[dot + 1:]) != nil {
		return file[:dot], file[dot + 1:]
	}
	return file, ""
}

// First line of `content` (no newline).
@(private = "file")
first_line :: proc(content: string) -> string {
	if i := strings.index_byte(content, '\n'); i >= 0 {
		return content[:i]
	}
	return content
}

// Language of a source: its shebang's interpreter, else its extension.
script_lang_of :: proc(file_name: string, content: string) -> ^ScriptLang {
	if interp := script_shebang_interpreter(first_line(content)); len(interp) > 0 {
		if l := script_lang_by_interpreter(script_basename(interp)); l != nil {
			return l
		}
	}
	_, ext := script_split_file_name(file_name)
	if len(ext) > 0 {
		return script_lang_by_ext(ext)
	}
	return nil
}

// The first SCRIPT_HEAD_BYTES bytes of `path` (enough for a shebang, the
// binary check and the build header). Temp-allocated; "" when unreadable.
@(private = "file")
read_head :: proc(path: string, limit := SCRIPT_HEAD_BYTES) -> string {
	f, err := os.open(path)
	if err != nil {
		return ""
	}
	defer os.close(f)
	buf := make([]byte, limit, context.temp_allocator)
	n, _ := os.read(f, buf)
	if n < 0 {
		n = 0
	}
	return string(buf[:n])
}

// Every script in <data>/scripts, sorted by name. Temp-allocated.
script_list_all :: proc() -> [dynamic]ScriptInfo {
	out := make([dynamic]ScriptInfo, context.temp_allocator)
	dir := scripts_dir()
	handle, err := os.open(dir)
	if err != nil {
		return out
	}
	defer os.close(handle)
	infos, read_err := os.read_dir(handle, -1, context.temp_allocator)
	if read_err != nil {
		return out
	}
	for info in infos {
		if info.type != .Regular || strings.has_prefix(info.name, ".") {
			continue
		}
		src := fmt.tprintf("%s/%s", dir, info.name)
		head := read_head(src)
		name := script_name_of(info.name, head)
		lang := script_lang_of(info.name, head)
		append(
			&out,
			ScriptInfo {
				name = strings.clone(name, context.temp_allocator),
				source = src,
				bin = fmt.tprintf("%s/%s", scripts_bin_dir(), name),
				lang = lang,
				build = strings.clone(script_build_cmd(lang, head), context.temp_allocator),
			},
		)
	}
	slice.sort_by(out[:], proc(a, b: ScriptInfo) -> bool {
		if a.name != b.name {
			return a.name < b.name
		}
		return a.source < b.source
	})
	return out
}

script_find :: proc(name: string) -> (ScriptInfo, bool) {
	for s in script_list_all() {
		if s.name == name {
			return s, true
		}
	}
	return {}, false
}

// Sources of every script named `name` (more than one: `foo.sh` and
// `foo.rb` both claim bin/foo, OKAMI-339). Temp-allocated.
script_sources_named :: proc(scripts: []ScriptInfo, name: string) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	for s in scripts {
		if s.name == name {
			append(&out, s.source)
		}
	}
	return out
}

// "Two sources claim 'foo' (a, b): ..." for a duplicated name (temp).
@(private = "file")
script_duplicate_message :: proc(name: string, sources: []string) -> string {
	return fmt.tprintf(
		"%d sources claim '%s' (%s): delete or rename all but one",
		len(sources),
		name,
		strings.join(sources, ", ", context.temp_allocator),
	)
}

script_is_compiled :: proc(s: ScriptInfo) -> bool {
	return len(s.build) > 0
}

// FNV-1a of the source and the build command as hex, "" when unreadable.
// The command counts so a changed preset (or header) rebuilds.
// Temp-allocated.
@(private = "file")
script_source_hash :: proc(path: string, build: string) -> string {
	data, err := read_entire_file_capped(path, context.temp_allocator, SCRIPT_FILE_BYTES_MAX)
	if err != nil {
		return ""
	}
	h := hash.fnv64a(data)
	if len(build) > 0 {
		h = hash.fnv64a(transmute([]byte)fmt.tprintf("\x00%s", build), h)
	}
	return fmt.tprintf("%x", h)
}

// Relative symlink target of an interpreted script's bin entry.
@(private = "file")
script_link_target :: proc(s: ScriptInfo) -> string {
	return fmt.tprintf("../scripts/%s", script_basename(s.source))
}

// Does bin/NAME need (re)building?
script_is_stale :: proc(s: ScriptInfo) -> bool {
	info, err := os.lstat(s.bin, context.temp_allocator)
	if err != nil {
		return true
	}
	if script_is_compiled(s) {
		if info.type != .Regular {
			return true
		}
		stored, rerr := read_entire_file_capped(script_hash_file(s.name), context.temp_allocator)
		if rerr != nil {
			return true
		}
		return strings.trim_space(string(stored)) != script_source_hash(s.source, s.build)
	}
	if info.type != .Symlink {
		return true
	}
	target, lerr := os.read_link(s.bin, context.temp_allocator)
	if lerr != nil || target != script_link_target(s) {
		return true
	}
	// The symlink is fine, but the source must stay executable.
	return !script_is_executable(s.source)
}

@(private = "file")
script_is_executable :: proc(path: string) -> bool {
	return posix.access(strings.clone_to_cstring(path, context.temp_allocator), {.X_OK}) == .OK
}

// Absolute path of `cmd` on $PATH (an executable regular file), else "".
// Temp-allocated.
script_find_on_path :: proc(cmd: string) -> string {
	if len(cmd) == 0 {
		return ""
	}
	if strings.contains_rune(cmd, '/') {
		return cmd if os.is_file(cmd) && script_is_executable(cmd) else ""
	}
	path_env := os.get_env("PATH", context.temp_allocator)
	for dir in strings.split(path_env, ":", context.temp_allocator) {
		if len(dir) == 0 {
			continue
		}
		full := fmt.tprintf("%s/%s", dir, cmd)
		if os.is_file(full) && script_is_executable(full) {
			return full
		}
	}
	return ""
}

// Create <data>/scripts and <data>/bin. Returns false after printing why.
script_ensure_dirs :: proc() -> bool {
	for dir in ([]string{scripts_dir(), scripts_bin_dir()}) {
		if os.is_dir(dir) {
			continue
		}
		if err := make_directory_all(dir); err != nil {
			print_error_simple("Failed to create directory: %s", dir)
			return false
		}
	}
	return true
}

// Remove bin/NAME (and its hash) whatever it is. Missing is fine.
@(private = "file")
script_remove_bin :: proc(name: string) {
	bin := fmt.tprintf("%s/%s", scripts_bin_dir(), name)
	if _, err := os.lstat(bin, context.temp_allocator); err == nil {
		_ = os.remove(bin)
	}
	if os.exists(script_hash_file(name)) {
		_ = os.remove(script_hash_file(name))
	}
}

// (Re)build one script. Prints the reason and returns false on failure; a
// failed compile keeps the previous binary.
script_build :: proc(s: ScriptInfo, quiet := false) -> bool {
	if s.lang == nil && !script_is_compiled(s) {
		print_error_simple(
			"%s: unknown language (no shebang, no known extension and no `wayu: build =` header)",
			s.source,
		)
		return false
	}
	if !script_ensure_dirs() {
		return false
	}

	if script_is_compiled(s) {
		tmp := fmt.tprintf("%s/.%s.build", scripts_bin_dir(), s.name)
		args, problem := script_build_argv(s.build, s.source, tmp)
		if len(problem) > 0 {
			print_error_simple(
				"Cannot build '%s': build command `%s`: %s",
				s.name,
				s.build,
				problem,
			)
			return false
		}
		program := args[0]
		if strings.contains(program, "/") && !strings.has_prefix(program, "/") {
			program = fmt.tprintf("%s/%s", scripts_dir(), program)
		}

		compiler := script_find_on_path(program)
		if len(compiler) == 0 {
			print_error_simple("Cannot build '%s': %s not found on PATH", s.name, args[0])
			return false
		}
		tool := script_basename(args[0])
		args[0] = compiler
		// Hash the source as it is before the compiler reads it (OKAMI-311):
		// an edit saved during the compile then leaves the binary stale
		// instead of recording the new source as built.
		src_hash := script_source_hash(s.source, s.build)
		if os.exists(tmp) {
			_ = os.remove(tmp)
		}
		if !quiet {
			print_info("Compiling %s (%s)...", s.name, tool)
		}
		// In <data>/scripts, not the caller's cwd: bun, deno, go, cargo ...
		// read config (bunfig.toml, go.mod, ...) from their working directory.
		res := run_command_timeout(args, SCRIPT_COMPILE_TIMEOUT_MS, cwd = scripts_dir())
		defer command_result_destroy(&res)
		if !res.ok || !os.is_file(tmp) {
			if os.exists(tmp) {
				_ = os.remove(tmp)
			}
			print_error_simple(
				"Build of '%s' failed%s",
				s.name,
				" (timed out)" if res.timed_out else "",
			)
			if len(res.stderr) > 0 {
				fmt.eprintln(res.stderr)
			}
			if len(res.stdout) > 0 {
				fmt.eprintln(res.stdout)
			}
			return false
		}
		if bin_info, err := os.lstat(s.bin, context.temp_allocator);
		   err == nil && bin_info.type != .Regular {
			_ = os.remove(s.bin)
		}
		if err := os.rename(tmp, s.bin); err != nil {
			_ = os.remove(tmp)
			print_error_simple("Failed to install %s", s.bin)
			return false
		}
		_ = os.chmod(s.bin, os.perm_number(0o755))
		if write_file_atomic(script_hash_file(s.name), transmute([]byte)src_hash) != nil {
			print_warning("Failed to write %s", script_hash_file(s.name))
		}
		if !quiet {
			print_success("Built %s", s.bin)
		}
		return true
	}

	if script_shebang_has_cr(read_head(s.source)) {
		print_error_simple(
			"Cannot link '%s': %s has CRLF (Windows) line endings, so its shebang would run '<interpreter>\\r' (bad interpreter). Convert it to LF, e.g.: perl -pi -e 's/\\r$//' %s",
			s.name,
			s.source,
			shell_single_quote(s.source, context.temp_allocator),
		)
		return false
	}
	if err := os.chmod(s.source, os.perm_number(0o755)); err != nil {
		print_error_simple("Failed to make %s executable", s.source)
		return false
	}
	script_remove_bin(s.name)
	if err := os.symlink(script_link_target(s), s.bin); err != nil {
		print_error_simple("Failed to link %s", s.bin)
		return false
	}
	if !quiet {
		print_success("Linked %s -> %s", s.bin, script_link_target(s))
	}
	return true
}

// Rebuild every stale script (wayu build, the watcher, script build).
// Returns how many were built and how many failed.
scripts_build_stale :: proc(quiet := false, locked := false) -> (built: int, failed: int) {
	if wayu.dry_run {
		return
	}
	if !locked {
		if !script_lock() do return 0, 1
	}

	defer if !locked do script_unlock()

	scripts := script_list_all()
	for s in scripts {
		if !script_is_stale(s) {
			continue
		}
		// Two sources for one name would relink bin/NAME on every build.
		if dups := script_sources_named(scripts[:], s.name); len(dups) > 1 {
			if s.source == dups[0] {
				print_error_simple("Not building: %s", script_duplicate_message(s.name, dups[:]))
				failed += 1
			}
			continue
		}
		if script_build(s, quiet) {
			built += 1
		} else {
			failed += 1
		}
	}
	return
}

// When any script is stale, start `wayu script build` detached (output
// discarded) and return at once: the prompt hook's `wayu build` must not
// wait for a compiler (OKAMI-308).
scripts_build_stale_in_background :: proc() {
	if wayu.dry_run {
		return
	}
	for s in script_list_all() {
		if !script_is_stale(s) {
			continue
		}
		if self := wayu_self_path(); len(self) > 0 {
			run_background_shell(
				fmt.tprintf(
					"exec %s script build",
					shell_single_quote(self, context.temp_allocator),
				),
			)
		}
		return
	}
}

// [scripts] default_lang, else SCRIPT_DEFAULT_LANG.
script_default_lang :: proc() -> string {
	content, ok := get_cached_toml_content()
	if !ok {
		return SCRIPT_DEFAULT_LANG
	}
	doc, _ := toml_doc_parse_alloc(content, context.temp_allocator)
	scripts, has := doc.values["scripts"]
	if !has || scripts == nil || scripts.type != .TABLE {
		return SCRIPT_DEFAULT_LANG
	}
	if v, found := scripts.table_val["default_lang"]; found {
		if v != nil && v.type == .STRING {
			return v.str_val
		}
	}
	return SCRIPT_DEFAULT_LANG
}

// toml_schema_issues hook: the error for a bad `[scripts] default_lang`,
// "" when `p` is another key or the value is fine. Temp-allocated.
script_default_lang_issue :: proc(p: []string, v: ^TomlValue) -> string {
	if len(p) != 2 || p[0] != "scripts" || p[1] != "default_lang" {
		return ""
	}
	if v == nil || v.type != .STRING {
		return "scripts.default_lang must be a string"
	}
	if script_lang_by_name(v.str_val) == nil {
		return fmt.tprintf(
			"scripts.default_lang: unknown language '%s' (expected one of: %s)",
			v.str_val,
			script_lang_names(),
		)
	}
	return ""
}

// Validate a script name (it becomes a file name and a command). Exits.
@(private = "file")
script_require_valid_name :: proc(name: string) {
	result := validate_identifier(name, "Script", allow_hyphen = true)
	if !result.valid {
		print_error("%s", result.error_message)
		delete(result.error_message)
		wayu_exit(EXIT_DATAERR)
	}
}

@(private = "file")
script_require_existing :: proc(name: string) -> ScriptInfo {
	script_require_valid_name(name)
	scripts := script_list_all()
	dups := script_sources_named(scripts[:], name)
	if len(dups) == 0 {
		print_error_simple("Script not found: %s", name)
		wayu_exit(EXIT_DATAERR)
	}
	if len(dups) > 1 {
		print_error_simple("%s", script_duplicate_message(name, dups[:]))
		wayu_exit(EXIT_DATAERR)
	}
	s, _ := script_find(name)
	return s
}

// ---------------------------------------------------------------------------
// Command handlers
// ---------------------------------------------------------------------------

// Command-line options of `wayu script` (parsed from the handler's args).
@(private = "file")
ScriptOpts :: struct {
	lang:        string,
	copy:        bool,
	allow_build: bool,
	words:       [dynamic]string, // positional arguments
}

@(private = "file")
script_parse_opts :: proc(args: []string) -> ScriptOpts {
	o := ScriptOpts {
		words = make([dynamic]string, context.temp_allocator),
	}
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch {
		case a == "--copy":
			o.copy = true
		case a == "--allow-build":
			o.allow_build = true
		case a == "--lang":
			if i + 1 >= len(args) {
				print_error_simple("--lang needs a value (one of: %s)", script_lang_names())
				wayu_exit(EXIT_USAGE)
			}
			o.lang = args[i + 1]
			i += 1
		case strings.has_prefix(a, "--lang="):
			o.lang = strings.trim_prefix(a, "--lang=")
		case:
			append(&o.words, a)
		}
	}
	if len(o.lang) > 0 && script_lang_by_name(o.lang) == nil {
		print_error_simple(
			"Unknown --lang '%s' (expected one of: %s)",
			o.lang,
			script_lang_names(),
		)
		wayu_exit(EXIT_USAGE)
	}
	return o
}

handle_script_command :: proc(action: Action, args: []string) {
	opts := script_parse_opts(args)
	words := opts.words[:]
	if (action == .ADD && len(words) > 1) ||
	   (action != .ADD && opts.lang != "") ||
	   (action != .IMPORT && (opts.copy || opts.allow_build)) {
		print_error_simple("Unexpected script argument or option")
		wayu_exit(EXIT_USAGE)
	}

	need_name :: proc(words: []string, usage: string) -> string {
		if len(words) < 1 {
			print_error_simple("Script name required. Usage: wayu script %s", usage)
			wayu_exit(EXIT_USAGE)
		}
		return words[0]
	}
	#partial switch action {
	case .ADD:
		script_new(need_name(words, "new <name> [--lang <lang>]"), opts.lang)
	case .UPDATE:
		script_edit(need_name(words, "edit <name>"))
	case .LIST:
		script_list()
	case .REMOVE:
		script_remove(need_name(words, "remove <name> --yes"))
	case .IMPORT:
		if len(words) == 0 {
			print_error_simple(
				"Nothing to import. Usage: wayu script import <file>... [--copy] [--allow-build]",
			)
			wayu_exit(EXIT_USAGE)
		}
		script_import(words, opts.copy, opts.allow_build)
	case .BUILD:
		script_build_command(words)
	case .HELP:
		print_script_usage()
	case:
		fmt.eprintln("Unknown script action")
		print_script_usage()
		wayu_exit(EXIT_USAGE)
	}
}

script_new :: proc(name: string, lang_flag: string) {
	script_require_valid_name(name)
	lang_name := lang_flag
	if len(lang_name) == 0 {
		lang_name = script_default_lang()
		if script_lang_by_name(lang_name) == nil {
			print_error_simple(
				"wayu.toml [scripts] default_lang: unknown language '%s' (expected one of: %s)",
				lang_name,
				script_lang_names(),
			)
			wayu_exit(EXIT_CONFIG)
		}
	}
	lang := script_lang_by_name(lang_name)

	if existing, ok := script_find(name); ok {
		print_error_simple(
			"Script '%s' already exists: %s (open it with: wayu script edit %s)",
			name,
			existing.source,
			name,
		)
		wayu_exit(EXIT_DATAERR)
	}

	// Shebang: the interpreter found on PATH now. A compiled language needs
	// its compiler; the interpreter there only documents direct runs.
	interp := ""
	for cand in lang.interpreters {
		if p := script_find_on_path(cand); len(p) > 0 {
			interp = p; break
		}
	}
	if len(lang.build) > 0 {
		words, _ := script_split_command(lang.build)
		if len(script_find_on_path(words[0])) == 0 {
			print_error_simple("%s scripts need %s, which is not on PATH", lang.name, words[0])
			wayu_exit(EXIT_UNAVAILABLE)
		}
		if len(interp) == 0 {
			interp = fmt.tprintf("/usr/bin/env %s", lang.interpreters[0])
		}
	} else if len(interp) == 0 {
		print_error_simple(
			"No %s interpreter on PATH (looked for: %s)",
			lang.name,
			strings.join(lang.interpreters, ", ", context.temp_allocator),
		)
		wayu_exit(EXIT_UNAVAILABLE)
	}

	source := fmt.tprintf("%s/%s.%s", scripts_dir(), name, lang.ext)
	if wayu.dry_run {
		print_dry_run_lines(
			fmt.tprintf(
				"Would create %s (#!%s), open it in $EDITOR and build %s/%s",
				source,
				interp,
				scripts_bin_dir(),
				name,
			),
		)
		return
	}

	// The lock covers the skeleton write and the build, never the editor
	// (OKAMI-307): an editor session that runs wayu (`wayu alias add` from
	// :!) or simply stays open would otherwise block every other write.
	script_lock_or_exit()
	if existing, ok := script_find(name); ok {
		script_unlock()
		print_error_simple(
			"Script '%s' already exists: %s (open it with: wayu script edit %s)",
			name,
			existing.source,
			name,
		)
		wayu_exit(EXIT_DATAERR)
	}
	if !script_ensure_dirs() {
		script_unlock()
		wayu_exit(EXIT_CANTCREAT)
	}
	// script_find only sees regular files: anything else already at the
	// path (a symlink, maybe dangling) is refused, never written through.
	if _, lerr := os.lstat(source, context.temp_allocator); lerr == nil {
		script_unlock()
		print_error_simple("Cannot create %s: something already exists at that path", source)
		wayu_exit(EXIT_DATAERR)
	}
	skeleton := script_skeleton(lang, name, context.temp_allocator)
	content := fmt.tprintf("#!%s\n%s", interp, skeleton)
	if errno := create_file_exclusive(source, content, 0o755); errno != .NONE {
		script_unlock()
		print_error_simple("Failed to create %s (%s)", source, create_file_error_text(errno))
		wayu_exit(EXIT_CANTCREAT)
	}
	script_unlock()
	print_success("Created script: %s", source)

	_, edit_ok := editor_maybe_open(source)
	if !edit_ok {
		wayu_exit(EXIT_FAILURE)
	}

	script_lock_or_exit()
	defer script_unlock()

	s, found := script_find(name)
	if !found {
		print_error_simple("Script '%s' was removed while it was being edited", name)
		wayu_exit(EXIT_NOINPUT)
	}
	// had_bin: was <data>/bin on PATH before this script's bin entry?
	had_bin := len(script_path_value()) > 0
	ok := script_build(s)
	script_sync_path_or_exit(had_bin)
	if !ok {
		wayu_exit(EXIT_FAILURE)
	}
}

script_edit :: proc(name: string) {
	s := script_require_existing(name)
	if wayu.dry_run {
		print_dry_run_lines(
			fmt.tprintf("Would open %s in $EDITOR and rebuild %s", s.source, s.bin),
		)
		return
	}
	_, edit_ok := editor_maybe_open(s.source, backup = true)
	if !edit_ok {
		wayu_exit(EXIT_FAILURE)
	}
	script_lock_or_exit()
	defer script_unlock()

	// The language may have changed with the shebang.
	current, found := script_find(name)
	if !found {
		print_error_simple("Script '%s' was removed while it was being edited", name)
		wayu_exit(EXIT_NOINPUT)
	}

	s = current
	if !script_is_stale(s) {
		print_info("%s is up to date", s.bin)
		return
	}
	if !script_build(s) {
		wayu_exit(EXIT_FAILURE)
	}
}

script_list :: proc() {
	scripts := script_list_all()
	if wayu.json_output {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"scripts": [`)
		for s, i in scripts {
			if i > 0 {
				strings.write_string(&b, ", ")
			}
			q :: proc(b: ^strings.Builder, s: string) {
				e := json_escape(s)
				defer delete(e)
				fmt.sbprintf(b, `"%s"`, e)
			}
			strings.write_string(&b, `{"name": `); q(&b, s.name)
			strings.write_string(&b, `, "lang": `); q(&b, s.lang.name if s.lang != nil else "")
			strings.write_string(&b, `, "source": `); q(&b, s.source)
			strings.write_string(&b, `, "bin": `); q(&b, s.bin)
			fmt.sbprintf(
				&b,
				`, "compiled": %v, "stale": %v}`,
				script_is_compiled(s),
				script_is_stale(s),
			)
		}
		fmt.sbprintf(&b, `], "count": %d}`, len(scripts))
		fmt.println(strings.to_string(b))
		return
	}
	if len(scripts) == 0 {
		if !wayu.plain_output {
			print_info(
				"No scripts yet. Create one with: wayu script new <name> (or import: wayu script import <file>)",
			)
		}
		return
	}

	// Names and paths come from the scripts dir listing: a file name may hold
	// control characters; table_add_row makes them visible.
	table := new_table([]string{"📜 Script", "Language", "Status", "Source"})
	defer table_destroy(&table)

	stale := 0
	for s in scripts {
		is_stale := script_is_stale(s)
		if is_stale {
			stale += 1
		}

		table_add_row(
			&table,
			[]string {
				s.name,
				s.lang.name if s.lang != nil else "?",
				"stale" if is_stale else "ok",
				s.source,
			},
		)
	}

	output := table_render(table, get_cli_terminal_width())
	defer delete(output)
	fmt.print(output)
	print_list_footer(
		count_noun(len(scripts), "script", "scripts"),
		fmt.tprintf("%d stale: wayu script build", stale) if stale > 0 else "",
	)
}

script_remove :: proc(name: string) {
	script_require_valid_name(name)
	if _, found := script_find(name); !found && script_bin_entry_exists(name) {
		script_remove_dangling_bin(name)
		return
	}
	s := script_require_existing(name)
	if wayu.dry_run {
		print_dry_run_lines(fmt.tprintf("Would delete %s and %s", s.source, s.bin))
		return
	}

	if !wayu.yes_flag {
		fmt.printfln(" This will delete %s and %s. Pass --yes to confirm.", s.source, s.bin)
		wayu_exit(EXIT_USAGE)
	}
	script_lock_or_exit()
	defer script_unlock()

	// The source is the only copy of the user's code: no backup, no delete.
	if !create_backup_cli(s.source) {
		wayu_exit(EXIT_IOERR)
	}
	had_bin := len(script_path_value()) > 0
	script_remove_bin(s.name)
	if err := os.remove(s.source); err != nil {
		print_error_simple("Failed to remove %s", s.source)
		wayu_exit(EXIT_IOERR)
	}
	script_sync_path_or_exit(had_bin)
	print_success("Removed script: %s", name)
}

// Is there a bin/NAME entry (file, link — broken too — or anything else)?
@(private = "file")
script_bin_entry_exists :: proc(name: string) -> bool {
	_, err := os.lstat(fmt.tprintf("%s/%s", scripts_bin_dir(), name), context.temp_allocator)
	return err == nil
}

// `script rm NAME` when bin/NAME has no source (dangling, OKAMI-339):
// remove the entry (and its hash). Same --dry-run / --yes rules.
@(private = "file")
script_remove_dangling_bin :: proc(name: string) {
	bin := fmt.tprintf("%s/%s", scripts_bin_dir(), name)
	if wayu.dry_run {
		print_dry_run_lines(fmt.tprintf("Would delete %s (no script source)", bin))
		return
	}

	if !wayu.yes_flag {
		fmt.printfln(" This will delete %s (it has no script source). Pass --yes to confirm.", bin)
		wayu_exit(EXIT_USAGE)
	}
	script_lock_or_exit()
	defer script_unlock()

	had_bin := len(script_path_value()) > 0
	script_remove_bin(name)
	if script_bin_entry_exists(name) {
		print_error_simple("Failed to remove %s", bin)
		wayu_exit(EXIT_IOERR)
	}
	script_sync_path_or_exit(had_bin)
	print_success("Removed %s (no script source)", bin)
}

// bin/ entries no script source claims (names, temp). Hidden files (the
// .NAME.hash / .NAME.build files) are not entries.
script_dangling_bins :: proc() -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	handle, err := os.open(scripts_bin_dir())
	if err != nil {
		return out
	}
	defer os.close(handle)
	infos, rerr := os.read_dir(handle, -1, context.temp_allocator)
	if rerr != nil {
		return out
	}
	scripts := script_list_all()
	for info in infos {
		if strings.has_prefix(info.name, ".") {
			continue
		}
		if len(script_sources_named(scripts[:], info.name)) == 0 {
			append(&out, strings.clone(info.name, context.temp_allocator))
		}
	}
	return out
}

// `doctor --fix`: remove every dangling bin/ entry. ok=false when one could
// not be removed. message is temp-allocated.
doctor_fix_script_bins :: proc() -> (ok: bool, message: string) {
	if wayu.dry_run {
		return true, fmt.tprintf(
			"[dry-run] would remove %d dangling bin/ entries",
			len(script_dangling_bins()),
		)
	}
	if !script_lock() {
		return false, "Could not lock the script directory"
	}
	defer script_unlock()

	had_bin := len(script_path_value()) > 0
	removed, failed := 0, 0
	for name in script_dangling_bins() {
		script_remove_bin(name)
		if script_bin_entry_exists(name) {
			failed += 1
		} else {
			removed += 1
		}
	}
	if !script_sync_path(had_bin) {
		return false, PUBLISH_SAVED_ERROR
	}

	if failed > 0 {
		return false, fmt.tprintf(
			"Removed %d bin/ entries; %d could not be removed",
			removed,
			failed,
		)
	}
	return true, fmt.tprintf("Removed %d dangling bin/ entries", removed)
}

script_build_command :: proc(names: []string) {
	if len(names) > 0 {
		for name in names {
			s := script_require_existing(name)
			if wayu.dry_run {
				fmt.printfln(" Would build %s", s.bin)
				continue
			}
			script_lock_or_exit()
			had_bin := len(script_path_value()) > 0
			ok := script_build(s)
			script_sync_path_or_exit(had_bin)
			script_unlock()
			if !ok {
				wayu_exit(EXIT_FAILURE)
			}
		}
		return
	}
	if wayu.dry_run {
		lines := make([dynamic]string, context.temp_allocator)
		for s in script_list_all() {
			if script_is_stale(s) {
				append(&lines, fmt.tprintf("Would build %s", s.bin))
			}
		}

		if len(lines) == 0 {
			print_header("DRY RUN - No changes will be made")
			print_info("All scripts are up to date")
		} else {
			print_dry_run_lines(..lines[:])
		}

		return
	}
	script_lock_or_exit()
	defer script_unlock()

	had_bin := len(script_path_value()) > 0
	built, failed := scripts_build_stale(locked = true)
	script_sync_path_or_exit(had_bin)
	if built == 0 && failed == 0 {
		print_info("All scripts are up to date")
	}
	if failed > 0 {
		wayu_exit(EXIT_FAILURE)
	}
}

// ---------------------------------------------------------------------------
// Import
// ---------------------------------------------------------------------------

// What `script import` does with one file: import it as NAME.<ext> in
// `lang`, or skip it for `reason`.
ScriptImportPlan :: struct {
	path:         string,
	name:         string,
	ext:          string,
	lang:         ^ScriptLang,
	reason:       string, // non-empty: skipped
	// Prepend this shebang when importing (file had none). "" = keep as is.
	add_shebang:  string,
	// The shebang line ends in CR (CRLF file): the imported copy is
	// converted to LF line endings (OKAMI-338).
	crlf:         bool,
	// The file's own `wayu: build =` command ("" = none) and whether it
	// needs --allow-build (it is not a language preset: importing it means
	// running an arbitrary command now and on every later build).
	build_header: string,
	needs_allow:  bool,
	original:     string, // Exact bytes before conversion. Check again before unlinking.
	// The exact bytes `import` writes (converted, shebang added); every
	// field above is decided from them. "" when skipped.
	content:      string,
}

// Shebang paths that point inside a package manager's environment: the
// file is a generated launcher, not the user's script.
@(private = "file")
SCRIPT_MANAGED_SHEBANG_MARKERS :: []string {
	"/pipx/",
	"/uv/",
	"/.venv/",
	"/venv/",
	"/venvs/",
	"/virtualenvs/",
	"site-packages",
	"/.pyenv/versions/",
}

// Classify a file by name and content (the head is enough). Pure: the
// filesystem checks (symlink, regular file, existing names) are done by
// script_plan_import. Temp-allocated.
script_classify_content :: proc(
	file_name: string,
	content: string,
) -> (
	name: string,
	ext: string,
	lang: ^ScriptLang,
	reason: string,
) {
	if strings.index_byte(content, 0) >= 0 {
		return "", "", nil, "binary file"
	}
	if len(content) >= 4 {
		magic := content[:4]
		switch magic {
		case "\x7fELF",
		     "\xfe\xed\xfa\xce",
		     "\xfe\xed\xfa\xcf",
		     "\xce\xfa\xed\xfe",
		     "\xcf\xfa\xed\xfe",
		     "\xca\xfe\xba\xbe":
			return "", "", nil, "binary file"
		}
	}

	name, ext = script_split_file_name(file_name)
	line := first_line(content)
	// A source that declares its own build command (OKAMI-369) is
	// imported whatever its language: `tool.c` → tool (ext "c").
	if len(script_build_header(content)) > 0 {
		lang = script_lang_of(file_name, content)
		if len(ext) == 0 {
			if dot := strings.last_index_byte(file_name, '.'); dot > 0 {
				name, ext = file_name[:dot], file_name[dot + 1:]
			} else if lang != nil {
				ext = lang.ext
			}
		}
		return name, ext, lang, ""
	}
	if strings.has_prefix(line, "#!") {
		for m in SCRIPT_MANAGED_SHEBANG_MARKERS {
			if strings.contains(line, m) {
				return name, ext, nil, fmt.tprintf(
					"launcher generated by a package manager (%s)",
					strings.trim_space(line[2:]),
				)
			}
		}
		interp := script_shebang_interpreter(line)
		lang = script_lang_by_interpreter(script_basename(interp))
		if lang == nil {
			return name, ext, nil, fmt.tprintf("unknown interpreter '%s'", interp)
		}
	} else {
		if len(ext) == 0 {
			return name, ext, nil, "no shebang and no known extension"
		}
		lang = script_lang_by_ext(ext)
	}

	if target, ok := script_exec_launcher_target(content); ok {
		return name, ext, nil, fmt.tprintf("launcher for %s", target)
	}
	if lang.name == "python" && script_is_console_scripts_stub(content) {
		return name,
			ext,
			nil,
			"launcher generated by a package manager (console_scripts entry point)"
	}
	// Keep a known extension (bun runs .js as JS, not TS); else the language's.
	if len(ext) == 0 {
		ext = lang.ext
	}
	return name, ext, lang, ""
}

// Non-blank lines of `content` that are not `#` comments (the shebang
// included). Temp-allocated.
@(private = "file")
code_lines :: proc(content: string) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	for raw in strings.split_lines(content, context.temp_allocator) {
		l := strings.trim_space(raw)
		if len(l) == 0 || l[0] == '#' {
			continue
		}
		append(&out, l)
	}
	return out
}

// A shell wrapper whose only command is `exec "/abs/path" "$@"` (path
// quoted or not): returns the path.
script_exec_launcher_target :: proc(content: string) -> (string, bool) {
	lines := code_lines(content)
	if len(lines) != 1 {
		return "", false
	}
	l := lines[0]
	if !strings.has_prefix(l, "exec ") {
		return "", false
	}
	rest := strings.trim_space(l[len("exec "):])
	target: string
	if len(rest) > 0 && (rest[0] == '"' || rest[0] == '\'') {
		end := strings.index_byte(rest[1:], rest[0])
		if end < 0 {
			return "", false
		}
		target = rest[1:end + 1]
		rest = strings.trim_space(rest[end + 2:])
	} else {
		sp := strings.index_byte(rest, ' ')
		if sp < 0 {
			return "", false
		}
		target = rest[:sp]
		rest = strings.trim_space(rest[sp:])
	}
	if !strings.has_prefix(target, "/") {
		return "", false
	}
	if rest != `"$@"` && rest != `$@` && rest != `"${@}"` {
		return "", false
	}
	return target, true
}

// pip/uv/pipx console_scripts stub: `from PKG import FN` ... `sys.exit(FN())`
// in a handful of lines.
script_is_console_scripts_stub :: proc(content: string) -> bool {
	lines := code_lines(content)
	if len(lines) > 12 {
		return false
	}
	for l in lines {
		if !strings.has_prefix(l, "from ") {
			continue
		}
		i := strings.index(l, " import ")
		if i < 0 {
			continue
		}
		fn := strings.trim_space(l[i + len(" import "):])
		if len(fn) == 0 || strings.contains_any(fn, " ,()") {
			continue
		}
		call := fmt.tprintf("sys.exit(%s())", fn)
		for m in lines {
			if strings.contains(m, call) {
				return true
			}
		}
	}
	return false
}

// Plan the import of `path` (filesystem checks + script_classify_content).
// The head is read first only to skip what is not a script (a large binary is
// never read whole). Everything about a file that is imported comes from the
// one full read, as it will be stored: a new conversion belongs here, before
// the build header is read.
// `taken` holds names already used (existing scripts, earlier files).
script_plan_import :: proc(path: string, taken: []string) -> ScriptImportPlan {
	plan := ScriptImportPlan {
		path = path,
	}
	base := script_basename(path)
	info, err := os.lstat(path, context.temp_allocator)
	switch {
	case err != nil:
		plan.reason = "not found"
		return plan
	case info.type == .Symlink:
		plan.reason = "symlink"
		return plan
	case info.type != .Regular:
		plan.reason = "not a regular file"
		return plan
	}

	_, _, _, plan.reason = script_classify_content(base, read_head(path))
	if len(plan.reason) > 0 {
		return plan
	}

	data, read_err := read_entire_file_capped(path, context.temp_allocator, SCRIPT_FILE_BYTES_MAX)
	if read_err != nil {
		plan.reason = "unreadable"
		return plan
	}

	stored := string(data)
	plan.original = stored
	plan.crlf = script_shebang_has_cr(stored)
	if plan.crlf {
		stored, _ = strings.replace_all(stored, "\r\n", "\n", context.temp_allocator)
	}

	head := stored[:min(len(stored), SCRIPT_HEAD_BYTES)]
	plan.name, plan.ext, plan.lang, plan.reason = script_classify_content(base, head)
	if len(plan.reason) > 0 {
		return plan
	}

	result := validate_identifier(plan.name, "Script", allow_hyphen = true)
	if !result.valid {
		plan.reason = fmt.tprintf("invalid name: %s", result.error_message)
		delete(result.error_message)
		return plan
	}

	if slice.contains(taken, plan.name) || script_bin_entry_exists(plan.name) {
		plan.reason = fmt.tprintf("a script named '%s' already exists", plan.name)
		return plan
	}

	plan.build_header = script_build_header(stored)
	plan.needs_allow = len(plan.build_header) > 0 && !script_build_is_preset(plan.build_header)

	// No shebang (known extension only): an interpreted script needs one to
	// run from bin/; use the interpreter on PATH.
	if !strings.has_prefix(stored, "#!") {
		if len(script_build_cmd(plan.lang, stored)) == 0 {
			for cand in plan.lang.interpreters {
				if p := script_find_on_path(cand); len(p) > 0 {
					plan.add_shebang = p; break
				}
			}
			if len(plan.add_shebang) == 0 {
				plan.reason = fmt.tprintf(
					"no shebang and no %s interpreter on PATH",
					plan.lang.name,
				)
				return plan
			}

			stored = fmt.tprintf("#!%s\n%s", plan.add_shebang, stored)
		}
	}

	plan.content = stored
	return plan
}

// A build command that is some language's preset (swift's `swiftc -O -o
// {out} {src}`): importing a file that declares it runs nothing unexpected.
script_build_is_preset :: proc(cmd: string) -> bool {
	for l in SCRIPT_LANGS {
		if len(l.build) > 0 && l.build == cmd {
			return true
		}
	}
	return false
}

script_import :: proc(paths: []string, keep_original: bool, allow_build := false) {
	taken := make([dynamic]string, context.temp_allocator)
	for s in script_list_all() {append(&taken, s.name)}

	plans := make([dynamic]ScriptImportPlan, context.temp_allocator)
	for p in paths {
		plan := script_plan_import(p, taken[:])
		if len(plan.reason) == 0 {
			append(&taken, plan.name)
		}
		append(&plans, plan)
	}

	refused := 0
	for plan in plans {
		if len(plan.reason) == 0 && plan.needs_allow && !allow_build {
			refused += 1
		}
	}

	if wayu.dry_run {
		print_header("DRY RUN - No changes will be made")
		fmt.println()
		t := new_table([]string{"📥 File", "Action", "Detail"})
		defer table_destroy(&t)

		for plan in plans {
			if len(plan.reason) > 0 {
				table_add_row(&t, []string{plan.path, "skip", plan.reason})
			} else {
				detail := fmt.tprintf(
					"-> %s (%s%s%s)%s",
					script_import_dest(plan),
					plan.lang.name if plan.lang != nil else "build header",
					", copy" if keep_original else ", move",
					", CRLF -> LF" if plan.crlf else "",
					script_import_build_note(plan, allow_build),
				)
				table_add_row(&t, []string{plan.path, "import", detail})
			}
		}

		out := table_render(t, get_cli_terminal_width())
		defer delete(out)

		fmt.print(out)
		print_list_footer("To apply changes, remove --dry-run flag")
		return
	}

	// A declared build command runs now and on every later build (also the
	// prompt hook's background build): never on the strength of a file's
	// content alone.
	if refused > 0 {
		print_error_simple(
			"Not importing: %d file(s) declare a build command that wayu would run (now and on every rebuild):",
			refused,
		)
		for plan in plans {
			if len(plan.reason) == 0 && plan.needs_allow {
				fmt.eprintfln("  %s: %s", plan.path, plan.build_header)
			}
		}
		fmt.eprintln("Review the commands, then re-run with --allow-build to import and run them.")
		wayu_exit(EXIT_USAGE)
	}

	script_lock_or_exit()
	defer script_unlock()

	if !script_ensure_dirs() {
		wayu_exit(EXIT_CANTCREAT)
	}
	had_bin := len(script_path_value()) > 0

	// A different source extension can claim the same bin name while
	// import plans are being prepared. Check once more under the lock.
	claimed := make(map[string]bool, context.temp_allocator)
	for s in script_list_all() {
		claimed[s.name] = true
	}

	imported, skipped := 0, 0
	for &plan in plans {
		// lstat also catches case variants on case-insensitive volumes,
		// existing bin entries and earlier imports from this batch.
		if len(plan.reason) == 0 && (claimed[plan.name] || script_bin_entry_exists(plan.name)) {
			plan.reason = fmt.tprintf("a script named '%s' already exists", plan.name)
		}

		if len(plan.reason) == 0 {
			script_import_one(&plan, keep_original)
		}
		if len(plan.reason) > 0 {
			skipped += 1
		} else {
			imported += 1
		}
	}

	script_sync_path_or_exit(had_bin)
	fmt.println()
	t := new_table([]string{"📥 File", "Result", "Detail"})
	defer table_destroy(&t)

	for plan in plans {
		if len(plan.reason) > 0 {
			table_add_row(&t, []string{plan.path, "skipped", plan.reason})
		} else {
			detail := fmt.tprintf(
				"-> %s%s%s",
				plan.name,
				" (CRLF line endings converted to LF)" if plan.crlf else "",
				script_import_build_note(plan, true),
			)
			table_add_row(&t, []string{plan.path, "imported", detail})
		}
	}

	out := table_render(t, get_cli_terminal_width())
	defer delete(out)

	fmt.print(out)
	print_list_footer(fmt.tprintf("Imported %d, skipped %d", imported, skipped))
	if imported == 0 && skipped > 0 {
		wayu_exit(EXIT_DATAERR)
	}
}

// " [build: CMD]" for a file with a build header ("" otherwise); one that
// needs --allow-build says so when it is missing. Temp.
@(private = "file")
script_import_build_note :: proc(plan: ScriptImportPlan, allow_build: bool) -> string {
	if len(plan.build_header) == 0 {
		return ""
	}
	if plan.needs_allow && !allow_build {
		return fmt.tprintf(" [build: %s] (refused without --allow-build)", plan.build_header)
	}
	return fmt.tprintf(" [build: %s]", plan.build_header)
}

// <data>/scripts/NAME.<ext> (NAME alone without an extension). Temp.
@(private = "file")
script_import_dest :: proc(plan: ScriptImportPlan) -> string {
	if len(plan.ext) == 0 {
		return fmt.tprintf("%s/%s", scripts_dir(), plan.name)
	}
	return fmt.tprintf("%s/%s.%s", scripts_dir(), plan.name, plan.ext)
}

// Write plan.content, build, then (unless keep_original) delete the
// original. Sets plan.reason when anything fails; the original is then left
// untouched.
@(private = "file")
script_import_one :: proc(plan: ^ScriptImportPlan, keep_original: bool) {
	// --allow-build was judged on plan.build_header: never store (and run)
	// a file whose build command is another one.
	if script_build_header(plan.content) != plan.build_header {
		plan.reason = "internal error: build command changed after it was checked"
		return
	}

	dest := script_import_dest(plan^)
	// lstat + O_EXCL|O_NOFOLLOW: a (dangling) symlink there is never
	// written through.
	if _, lerr := os.lstat(dest, context.temp_allocator); lerr == nil {
		plan.reason = fmt.tprintf("%s already exists", dest)
		return
	}
	if errno := create_file_exclusive(dest, plan.content, 0o755); errno != .NONE {
		plan.reason = fmt.tprintf("cannot write %s (%s)", dest, create_file_error_text(errno))
		return
	}
	s := ScriptInfo {
		name   = plan.name,
		source = dest,
		bin    = fmt.tprintf("%s/%s", scripts_bin_dir(), plan.name),
		lang   = plan.lang,
		build  = script_build_cmd(plan.lang, plan.content),
	}
	if !script_build(s, quiet = true) {
		_ = os.remove(dest)
		script_remove_bin(plan.name)
		plan.reason = "build failed (see above)"
		return
	}
	if !keep_original {
		current, err := read_entire_file_capped(
			plan.path,
			context.temp_allocator,
			SCRIPT_FILE_BYTES_MAX,
		)
		info, stat_err := os.lstat(plan.path, context.temp_allocator)
		if err != nil ||
		   stat_err != nil ||
		   info.type != .Regular ||
		   string(current) != plan.original {
			print_warning(
				"Imported %s but the original changed during import. Kept both files.",
				plan.path,
			)
			return
		}

		if rerr := os.remove(plan.path); rerr != nil {
			print_warning("Imported %s but could not remove the original", plan.path)
		}
	}
}

// ---------------------------------------------------------------------------
// Doctor + watcher
// ---------------------------------------------------------------------------

// Doctor: scripts that cannot run (error: two sources for one name, CRLF
// shebang), stale or broken ones (warning), and — as a separate fixable
// "script bin entries" check — bin/ entries without a script.
check_scripts :: proc(results: ^[dynamic]CheckResult) {
	scripts := script_list_all()
	errors := make([dynamic]string, context.temp_allocator)
	problems := make([dynamic]string, context.temp_allocator)
	for s, i in scripts {
		if i > 0 && scripts[i - 1].name == s.name {
			continue // reported with the first source
		}
		if dups := script_sources_named(scripts[:], s.name); len(dups) > 1 {
			append(&errors, script_duplicate_message(s.name, dups[:]))
			continue
		}
		head := read_head(s.source)
		if !script_is_compiled(s) && script_shebang_has_cr(head) {
			append(
				&errors,
				fmt.tprintf(
					"%s: CRLF (Windows) line endings: the shebang cannot run (convert %s to LF)",
					s.name,
					s.source,
				),
			)
			continue
		}
		if s.lang == nil && !script_is_compiled(s) {
			append(&problems, fmt.tprintf("%s: unknown language", s.name))
			continue
		}
		if interp := script_shebang_interpreter(first_line(head));
		   len(interp) > 0 && strings.has_prefix(interp, "/") && !script_is_compiled(s) {
			if !(os.is_file(interp) && script_is_executable(interp)) {
				append(&problems, fmt.tprintf("%s: interpreter %s not found", s.name, interp))
			}
		}
		if script_is_stale(s) {
			append(
				&problems,
				fmt.tprintf("%s: not built or stale (run: wayu script build)", s.name),
			)
		} else if info, err := os.lstat(s.bin, context.temp_allocator);
		   err == nil && info.type == .Symlink && !os.exists(s.bin) {
			append(&problems, fmt.tprintf("%s: broken link", s.name))
		}
	}
	dangling := script_dangling_bins()
	if len(dangling) > 0 {
		append(
			results,
			CheckResult {
				name = clone_arena("script bin entries"),
				status = .WARNING,
				message = clone_arena(
					fmt.tprintf(
						"%s/: %s: no script with that name (dangling; remove: wayu script rm <name> --yes, or doctor --fix)",
						scripts_bin_dir(),
						strings.join(dangling[:], ", ", context.temp_allocator),
					),
				),
				fixable = true,
			},
		)
	}
	if len(errors) > 0 {
		append(&errors, ..problems[:])
		append(
			results,
			CheckResult {
				name = clone_arena("scripts"),
				status = .ERROR,
				message = clone_arena(strings.join(errors[:], "; ", context.temp_allocator)),
			},
		)
		return
	}
	if len(scripts) == 0 {
		return
	}
	if len(problems) == 0 {
		append(
			results,
			CheckResult {
				name = clone_arena("scripts"),
				status = .OK,
				message = clone_arena(fmt.tprintf("%d script(s) built", len(scripts))),
			},
		)
		return
	}
	append(
		results,
		CheckResult {
			name = clone_arena("scripts"),
			status = .WARNING,
			message = clone_arena(strings.join(problems[:], "; ", context.temp_allocator)),
		},
	)
}

// Files the watcher polls besides wayu.toml: the scripts dir (adds and
// removes) and every source. Heap-allocated like get_default_watch_paths.
script_watch_paths :: proc(out: ^[dynamic]string) {
	if os.is_dir(scripts_dir()) {
		append(out, strings.clone(scripts_dir()))
	}
	for s in script_list_all() {append(out, strings.clone(s.source))}
}

print_script_usage :: proc() {
	help_usage(
		"wayu script new <name> [--lang <lang>]",
		"wayu script edit <name>",
		"wayu script list [--json]",
		"wayu script remove <name> --yes",
		"wayu script import <file>... [--copy]",
		"wayu script build [<name>...]",
	)
	help_description("Manage standalone scripts on PATH (any language).")
	if spec := find_command_spec_by_name("script"); spec != nil {
		help_actions_panel(spec)
		help_options_panel(spec)
	}

	help_panel(
		"Files",
		{
			{optimize_tilde(fmt.tprintf("%s/scripts/", wayu.data)), "", "Script sources"},
			{
				optimize_tilde(fmt.tprintf("%s/bin/", wayu.data)),
				"",
				"Executables (first on wayu's PATH entries)",
			},
		},
	)
	help_notes(
		"Notes",
		{
			"new creates a script, opens it in $EDITOR and builds it; edit opens it in $EDITOR and rebuilds it.",
			"remove deletes the source and its bin entry.",
			"import moves existing scripts in (unless --copy).",
			"build builds the stale scripts, or the ones named.",
			"Interpreted scripts are linked; swift is compiled with swiftc, and any source with a header comment line like  // wayu: build = cc -O2 -o {out} {src}  is built with that command.",
			"Default language: [scripts] default_lang in wayu.toml, else swift.",
			fmt.tprintf("Languages: %s", script_lang_names()),
		},
	)
	help_examples(
		"Examples",
		{
			{"Create a Python script", "wayu script new hello --lang python"},
			{"Preview importing every file in ~/bin", "wayu script import ~/bin/* --dry-run"},
			{"Delete a script", "wayu script remove hello --yes"},
		},
	)
}

// Put <data>/bin (script_path_value) first in a PATH value list owned by
// the caller (values are heap strings), dropping a duplicate of it.
script_path_prepend :: proc(values: ^[dynamic]string) {
	bin := script_path_value()
	if len(bin) == 0 {
		return
	}
	for v, i in values {
		if v == bin {
			delete(v)
			ordered_remove(values, i)
			break
		}
	}
	inject_at(values, 0, strings.clone(bin))
}

// A --dry-run preview: the title rule, each " Would …" line, then the muted
// hint to drop the flag.
print_dry_run_lines :: proc(lines: ..string) {
	print_header("DRY RUN - No changes will be made")
	fmt.println()
	for line in lines {
		fmt.printfln(" %s", line)
	}

	print_list_footer("To apply changes, remove --dry-run flag")
}
