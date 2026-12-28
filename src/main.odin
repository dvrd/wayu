package wayu
import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
// Semantic versioning - update with each release.
// VERSION here is the single source of truth; docs (AGENTS.md, README)
// should not hardcode a version number that can drift.
VERSION :: "18.0.0"

// AppContext bundles all mutable program state.
// Created once in main() and referenced as `wayu.*` throughout the codebase.
// XDG layout: config (~/.config/wayu; WAYU_CONFIG_DIR) for files the user edits,
//             data (${XDG_DATA_HOME:-~/.local/share}/wayu; WAYU_DATA_DIR) for
//             everything wayu manages: entries.json, generated/runtime files.
AppContext :: struct {
	home:           string,
	config:         string, // ~/.config/wayu (user-edited files)
	data:           string, // managed + generated files (${XDG_DATA_HOME:-~/.local/share}/wayu; WAYU_DATA_DIR)
	shell:          ShellType,
	shell_ext:      string,
	dry_run:        bool,
	yes_flag:       bool,
	json_output:    bool,
	plain_output:   bool, // --plain: list views print their rows tab-separated, nothing else
	reveal_secrets: bool, // --reveal: list views print secret-looking values unmasked
	secret_flag:    bool, // --secret: `const add` stores the value encrypted (secrets_store.odin)
	run_only_flag:  bool, // --run-only: that secret is only injected by `wayu secrets run`
	host_only_flag: bool, // --host-only: `alias add` keeps the alias out of the native shell
	source_filter:  string,
	temp_arena:     ^virtual.Arena,
}

// Global context — populated once by init_app_context().
wayu: AppContext

Command :: enum {
	PATH,
	ALIAS,
	CONSTANTS,
	COMPLETIONS,
	BACKUP,
	PLUGIN,
	INIT,
	CONFIG,
	LOGIN,
	BUILD, // Compile wayu.toml + entries.json into shell init files
	EXPORT, // High-performance turbo export
	TOML, // TOML configuration management
	DOCTOR, // Health check and diagnostics
	TEMPLATE, // Configuration presets
	HOOKS, // Pre/post action hooks
	FUNCTION, // Manage custom shell functions (functions/ dir)
	SCRIPT, // Manage standalone scripts (scripts/ + bin/ in the data dir)
	RELOAD, // File watcher for hot reload
	VERSION,
	HELP,
	SEARCH, // Global fuzzy search across all configs
	SECRETS, // Encrypted secret constants (secrets_store.odin)
	OPTIMIZE, // Move startup-file lines into wayu (optimize.odin)
	WARP,
	UNKNOWN,
}

Action :: enum {
	ADD,
	REMOVE,
	LIST,
	GET,
	CHECK,
	UPDATE,
	ENABLE, // NEW - Phase 3
	DISABLE, // NEW - Phase 3
	PRIORITY, // NEW - Phase 5
	SEARCH,
	RESTORE,
	CLEAN,
	TURBO, // Export turbo mode
	EVAL, // Export eval mode
	DEDUP,
	IMPORT, // script import
	BUILD, // script build
	RUN, // secrets run
	IDENTITY, // secrets identity
	RECIPIENT, // secrets recipient list|add|rm|rename
	ADOPT, // secrets adopt
	RECOVERY, // secrets recovery add|rm|unlock
	FPATH, // completions fpath
	EXAMPLES, // help examples
	CODES, // help codes
	HELP,
	UNKNOWN,
}

init_app_context :: proc(ctx: ^AppContext) {
	heap := runtime.heap_allocator()

	ctx.home = os.get_env("HOME", heap)

	// config: WAYU_CONFIG_DIR, else ~/.config/wayu.
	// data:   WAYU_DATA_DIR, else ${XDG_DATA_HOME:-~/.local/share}/wayu. The
	// generated init derives its data dir from its own location and
	// core.<ext> exports both overrides, so a shell sourcing it runs `wayu`
	// against the same dirs.
	config_dir_override := os.get_env("WAYU_CONFIG_DIR", heap)
	if config_dir_override != "" {
		ctx.config = config_dir_override
	} else {
		ctx.config = fmt.aprintf("%s/.config/wayu", ctx.home, allocator = heap)
	}
	data_dir_override := os.get_env("WAYU_DATA_DIR", heap)
	if data_dir_override != "" {
		ctx.data = data_dir_override
	} else {
		ctx.data = default_data_dir(ctx.home, heap)
	}

	ctx.shell = detect_shell()
	ctx.shell_ext = get_shell_extension(ctx.shell)
}

// The data dir without WAYU_DATA_DIR: $XDG_DATA_HOME/wayu when that is an
// absolute path (the XDG spec ignores relative ones), else
// ~/.local/share/wayu.
default_data_dir :: proc(home: string, allocator := context.allocator) -> string {
	xdg := os.get_env("XDG_DATA_HOME", context.temp_allocator)
	if strings.has_prefix(xdg, "/") {
		return fmt.aprintf("%s/wayu", strings.trim_right(xdg, "/"), allocator = allocator)
	}
	return fmt.aprintf("%s/.local/share/wayu", home, allocator = allocator)
}

// The line rc files use to load wayu (README, `wayu init`): finds init.<ext>
// in the data dir however it was chosen. fish has no ${X:-y}.
bootstrap_source_line :: proc(ext: string, allocator := context.temp_allocator) -> string {
	if ext == "fish" {
		return strings.clone(
			`if test -n "$WAYU_DATA_DIR"; source $WAYU_DATA_DIR/init.fish; else if test -n "$XDG_DATA_HOME"; source $XDG_DATA_HOME/wayu/init.fish; else; source ~/.local/share/wayu/init.fish; end`,
			allocator,
		)
	}
	return fmt.aprintf(
		`source "${{WAYU_DATA_DIR:-${{XDG_DATA_HOME:-$HOME/.local/share}}/wayu}}/init.%s"`,
		ext,
		allocator = allocator,
	)
}

// Why WAYU_CONFIG_DIR / WAYU_DATA_DIR cannot be used, "" when both are fine
// (or unset). A relative one is refused (OKAMI-328): wayu, the generated
// init and every shell would resolve it against their own working
// directory. (A relative XDG_DATA_HOME is ignored, as the XDG spec says; see
// default_data_dir.) Temp-allocated.
dir_override_error :: proc() -> string {
	for name in ([]string{"WAYU_CONFIG_DIR", "WAYU_DATA_DIR"}) {
		v := os.get_env(name, context.temp_allocator)
		if len(v) > 0 && !strings.has_prefix(v, "/") {
			return fmt.tprintf("%s must be an absolute path (got %q)", name, v)
		}
	}
	return ""
}

// Populate `wayu` once (tests call it too).
// Idempotent: skips if config or data are already set (avoids overwriting test overrides).
init_shell_globals :: proc() {
	if len(wayu.config) > 0 || len(wayu.data) > 0 do return
	init_app_context(&wayu)
}

// Create a wayu directory and all parent directories (like mkdir -p), 0700
// whatever the umask; an existing dir loses group/other write. Every caller
// creates a wayu config/data dir: see make_wayu_dir (atomic_io.odin).
make_directory_all :: proc(path: string) -> (err: os.Error) {
	return make_wayu_dir(path)
}

// Process-wide temp arena (context.temp_allocator). A package global, not a
// local of main, so wayu.temp_arena never points into a stack frame.
@(private = "file")
main_temp_arena: virtual.Arena

main :: proc() {
	// Temp arena for transient allocations (string building, quoting, etc.).
	// Growing (virtual memory, new blocks on demand): the old fixed 256 KB
	// buffer ran out on large configs and tprintf/join then returned empty
	// strings, silently skipping writes such as path_sync. Long-running loops
	// release temporary allocations between iterations; the CLI frees it at exit.
	// context.allocator stays the heap (existing delete() calls).
	if err := virtual.arena_init_growing(&main_temp_arena); err != nil {
		fmt.eprintln("wayu: cannot reserve memory for the temp arena")
		wayu_exit(EXIT_FAILURE)
	}
	defer virtual.arena_destroy(&main_temp_arena)

	wayu.temp_arena = &main_temp_arena

	context.temp_allocator = virtual.arena_allocator(&main_temp_arena)

	// Every allocation goes through a fail-stop wrapper (alloc_fault.odin):
	// a failed one exits 71 instead of handing back nil or "" to code that
	// would carry on with it. Assigned at this scope: a context change inside
	// a block would end with the block.
	alloc_fault_configure()
	fail_stop_heap.backing = context.allocator
	fail_stop_temp.backing = context.temp_allocator
	context.allocator = fail_stop_allocator(&fail_stop_heap)
	context.temp_allocator = fail_stop_allocator(&fail_stop_temp)
	defer alloc_fault_report()

	// Clean up temp arena at the very end (before the arena is destroyed)
	// This defer executes after all other defers in this scope
	defer if wayu.temp_arena != nil do free_all(context.temp_allocator)

	// Fast-exit for --version / -v: skip all initialization.
	if len(os.args) == 2 {
		a := os.args[1]
		if a == "--version" || a == "-v" || a == "version" {
			print_version()
			return
		}
	}

	shell_args := os.args[1:]
	login := strings.has_prefix(os.args[0], "-")
	legacy_interactive, from_stdin, command := false, false, false
	// Consume only complete shell flag clusters. Stop before the command
	// string or stdin parameters, even if they look like more flags.
	for len(shell_args) > 0 && !command && !from_stdin {
		arg := shell_args[0]
		if arg == "--login" {
			login = true
		} else {
			if len(arg) < 2 || arg[0] != '-' || strings.trim(arg[1:], "ilsc") != "" {
				break
			}

			login = login || strings.contains(arg, "l")
			legacy_interactive = legacy_interactive || strings.contains(arg, "i")
			from_stdin = strings.contains(arg, "s")
			command = strings.contains(arg, "c")
		}

		shell_args = shell_args[1:]
	}

	// Keep accepting -i and clusters such as -ic while scripts migrate.
	// Interactive settings come from wayu.toml, with no extra startup script.
	if legacy_interactive {
		fmt.eprintln(
			"wayu: -i is deprecated and has no effect. Use 'source FILE' to run a script explicitly.",
		)
	}

	script_file :=
		!command &&
		!from_stdin &&
		len(shell_args) > 0 &&
		!strings.has_prefix(shell_args[0], "-") &&
		strings.has_suffix(shell_args[0], ".wy")

	// Check for --no-color flag BEFORE initializing color system
	// This ensures the flag takes precedence over environment variables
	no_color_flag :=
		!script_file &&
		(global_flag_present(os.args[1:], "--no-color") ||
				global_flag_present(os.args[1:], "--no-colour"))

	// Initialize color system (PRP-09 Phase 1)
	init_colors()

	// Override with --no-color if present (takes precedence over NO_COLOR env)
	if no_color_flag {
		set_plain_output()
	}

	init_shell_globals()
	if msg := dir_override_error(); len(msg) > 0 {
		print_error_simple("%s", msg)
		wayu_exit(EXIT_CONFIG)
	}

	// Internal callback from the generated interactive shell hooks.
	if len(os.args) == 2 && os.args[1] == "__zcompile" {
		wayu.shell = .ZSH
		for name in ([]string{"core", "plugins", "turbo"}) {
			zcompile_file(fmt.tprintf("%s/%s.zsh", wayu.data, name))
		}

		flush_zcompile_batch()
		return
	}

	if len(os.args) == 3 && os.args[1] == "__warp_visit" {
		if !native_jump_record(os.args[2]) {
			wayu_exit(EXIT_IOERR)
		}
		return
	}

	if command {
		if len(shell_args) == 0 || from_stdin {
			fmt.eprintln("Usage: wayu [-il] -c <command> [args...]")
			wayu_exit(EXIT_USAGE)
		}

		run_native_shell(shell_args[0], login, shell_args[1:])
		return
	}

	if from_stdin || len(shell_args) == 0 {
		run_native_shell(login = login, stdin_parameters = shell_args)
		return
	}

	if script_file {
		path := shell_args[0]
		if !os.is_file(path) {
			fmt.eprintfln("wayu: expected a regular script file: %s", path)
			wayu_exit(EXIT_NOINPUT)
		}

		source, err := read_entire_file_capped(path, context.allocator, SCRIPT_FILE_BYTES_MAX)
		if err != nil {
			fmt.eprintfln("wayu: cannot read %s: %s", path, read_error_text(err))
			wayu_exit(EXIT_NOINPUT)
		}
		defer delete(source)

		run_native_shell(string(source), login, shell_args, path)
		return
	}

	if len(shell_args) != len(os.args) - 1 {
		fmt.eprintln("wayu: expected -c, -s or a .wy script after shell flags")
		wayu_exit(EXIT_USAGE)
	}

	if wayu.shell == .UNKNOWN {
		set_active_shell(manager_shell())
	}

	parsed := parse_args(os.args[1:])
	defer if len(parsed.args) > 0 do delete(parsed.args)

	if len(parsed.unknown_flag) > 0 {
		print_error_simple("Unknown option: %s", parsed.unknown_flag)
		fmt.eprintln("Run 'wayu help' (or 'wayu <command> --help') for the accepted options.")
		fmt.eprintln("To pass a value that starts with '-', put it after '--'.")
		wayu_exit(EXIT_USAGE)
	}
	if len(parsed.bad_flag_value) > 0 {
		print_error_simple("%s", parsed.bad_flag_value)
		wayu_exit(EXIT_USAGE)
	}
	if len(parsed.extra_arg) > 0 {
		print_error_simple("Unexpected argument: %s", parsed.extra_arg)
		fmt.eprintln("Run 'wayu <command> --help' for the accepted arguments.")
		wayu_exit(EXIT_USAGE)
	}
	if parsed.plain_with_json {
		print_error_simple("--plain and --json cannot be used together")
		wayu_exit(EXIT_USAGE)
	}
	if parsed.plain_unsupported {
		print_error_simple(
			"--plain is not supported here; it works with: %s",
			json_commands_summary(plain = true),
		)
		wayu_exit(EXIT_USAGE)
	}
	if parsed.json_unsupported {
		print_error_simple(
			"--json is not supported here; it works with: %s",
			json_commands_summary(),
		)
		wayu_exit(EXIT_USAGE)
	}
	if f := parsed.ambiguous_tail_flag; len(f) > 0 {
		long := "--dry-run" if f == "-n" else "--yes"
		fmt.eprintfln(
			"%s⚠ '%s' after the value is not a flag there; use '%s', or put '%s' before the name%s",
			get_warning(),
			f,
			long,
			f,
			RESET,
		)
	}

	switch parsed.command {
	case .PATH:
		handle_path_command(parsed.action, parsed.args, parsed.path_portable)
	case .ALIAS:
		handle_alias_command(parsed.action, parsed.args)
	case .CONSTANTS:
		handle_constants_command(parsed.action, parsed.args)
	case .COMPLETIONS:
		if parsed.action == .UPDATE {
			handle_completions_generate()
		} else if parsed.action == .FPATH {
			handle_completions_fpath(parsed.args)
		} else {
			handle_completions_command_extended(parsed.action, parsed.args)
		}
	case .BACKUP:
		handle_backup_command(parsed.action, parsed.args)
	case .PLUGIN:
		handle_plugin_command(parsed.action, parsed.args)
	case .INIT:
		if parsed.action == .HELP {
			print_init_help()
		} else {
			template := init_template_arg(parsed.args) // validated before any write
			handle_init_command()
			if len(template) > 0 {
				fmt.println()
				apply_template(template)
			}
		}
	case .CONFIG:
		handle_config_extra_command(parsed.action, parsed.args)
	case .LOGIN:
		handle_login_command(parsed.action, parsed.shell)
	case .BUILD:
		if parsed.action == .UNKNOWN || len(parsed.args) > 0 {
			print_error_simple(
				"Unknown build target (expected: turbo, eval, profile, clean, help)",
			)
			print_build_help()
			wayu_exit(EXIT_USAGE)
		}
		handle_build_command(parsed.action)
	case .EXPORT:
		// pre/post_export hooks wrap the actions that generate the turbo
		// file (default/turbo); help/eval/check produce no export artifact.
		// post_export only runs if generation didn't exit with an error.
		generates := parsed.action == .TURBO
		if generates do hook_pre_export()
		handle_export_command(parsed.action, parsed.args)
		if generates do hook_post_export()
	case .TOML:
		handle_toml_command(parsed.action)
	case .DOCTOR:
		handle_doctor_command(
			parsed.doctor_fix,
			parsed.doctor_json || wayu.json_output,
			parsed.doctor_profile,
			parsed.doctor_optimize,
		)
	case .TEMPLATE:
		handle_template_command(parsed.action, parsed.args)
	case .HOOKS:
		handle_hooks_command(parsed.action, parsed.args)
	case .FUNCTION:
		handle_function_command(parsed.action, parsed.args)
	case .SCRIPT:
		handle_script_command(parsed.action, parsed.args)
	case .WARP:
		wayu_exit(handle_warp(parsed.action, parsed.args))
	case .RELOAD:
		// Parse reload action from args
		action := "start"
		if len(parsed.args) > 0 {
			action = parsed.args[0]
		}
		handle_watch_command(action, parsed.args[1:] if len(parsed.args) > 1 else nil)
	case .VERSION:
		print_version()
	case .HELP:
		#partial switch parsed.action {
		case .EXAMPLES:
			print_help_examples()
		case .CODES:
			print_help_codes()
		case .UNKNOWN:
			print_error_simple("Unknown help topic (expected: examples, codes)")
			print_help()
			wayu_exit(EXIT_USAGE)
		case:
			print_help()
		}
	case .SEARCH:
		handle_search_command(parsed.args)
	case .SECRETS:
		handle_secrets_command(parsed.action, parsed.args)
	case .OPTIMIZE:
		handle_optimize_command(parsed.action, parsed.args)
	case .UNKNOWN:
		fmt.eprintfln("Unknown command: %s", os.args[1])
		print_help()
		wayu_exit(EXIT_USAGE)
	}

	help_finish()
}

// Subdirectories of the data dir `wayu init` creates.
DATA_SUBDIRS :: []string{"functions", "scripts", "bin", "completions", "plugins"}

handle_init_command :: proc() {
	print_header("Initializing Wayu Configuration")
	fmt.println()

	// Use shell from wayu (set by detect_shell or --shell flag)
	shell := wayu.shell

	// Validate shell compatibility
	shell_valid, shell_msg := validate_shell_compatibility(shell)
	if !shell_valid {
		print_error_simple("%s", shell_msg)
		wayu_exit(EXIT_CONFIG)
	}

	ext := get_shell_extension(shell)

	print_info("Using shell: %s (config files will use .%s extension)", get_shell_name(shell), ext)
	fmt.println()

	if wayu.dry_run {
		print_init_dry_run(shell, ext)
		return
	}

	report := Init_Report {
		table = new_table([]string{"📁 Path", "Kind", "Status"}),
	}
	defer init_report_destroy(&report)

	// The config directory (~/.config/wayu; ~/.config may not exist yet),
	// the data directory (defaults to ~/.local/share/wayu) and the data
	// subdirectories: wayu manages functions/ (`wayu function`), scripts/ +
	// bin/ (`wayu script`), completions/ and plugins/.
	dirs := make([dynamic]string, context.temp_allocator)
	append(&dirs, wayu.config, wayu.data)
	for subdir in DATA_SUBDIRS {
		append(&dirs, fmt.tprintf("%s/%s", wayu.data, subdir))
	}

	for dir in dirs {
		if os.exists(dir) {
			_, _ = wayu_dir_tighten(dir)
			init_report_add(&report, dir, .Directory, .Exists)
			continue
		}

		if err := make_directory_all(dir); err != nil {
			init_report_add(&report, dir, .Directory, .Failed)
			init_report_print(&report)
			print_error_simple("Error creating directory %s: %v", dir, err)
			wayu_exit(EXIT_CANTCREAT)
		}

		init_report_add(&report, dir, .Directory, .Created)
	}

	// Initialize shell-specific config files
	files_ok := init_shell_configs(shell, ext, &report)
	init_report_print(&report)
	if !files_ok {
		wayu_exit(EXIT_IOERR)
	}

	fmt.println()

	// Generate optimized init files with dynamic [env] exports
	print_info("Generating optimized shell init files...")
	publish_host_runtime()

	// Update shell RC file
	update_shell_rc(shell, ext)
}

Init_Item_Kind :: enum {
	Directory,
	File,
}

Init_Item_Status :: enum {
	Created,
	Exists,
	Failed,
}

// What `wayu init` created or found: one table row per directory and file.
Init_Report :: struct {
	table:   Table,
	created: [Init_Item_Kind]int,
	printed: bool,
}

init_report_destroy :: proc(r: ^Init_Report) {
	table_destroy(&r.table)
}

init_report_add :: proc(
	r: ^Init_Report,
	path: string,
	kind: Init_Item_Kind,
	status: Init_Item_Status,
) {
	kind_word := "directory" if kind == .Directory else "file"
	status_word: string
	switch status {
	case .Created:
		status_word = "created"
		r.created[kind] += 1
	case .Exists:
		status_word = "exists"
	case .Failed:
		status_word = "failed"
	}

	table_add_row(&r.table, []string{optimize_tilde(path), kind_word, status_word})
}

// The table, then " 7 directories created · 5 config files created" (or that
// everything already existed) under it. Printed once.
init_report_print :: proc(r: ^Init_Report) {
	if r.printed || len(r.table.rows) == 0 {
		return
	}

	r.printed = true
	out := table_render(r.table, get_cli_terminal_width())
	defer delete(out)

	fmt.print(out)
	dirs, files := r.created[.Directory], r.created[.File]
	if dirs == 0 && files == 0 {
		print_list_footer("All directories and config files already exist")
		return
	}

	print_list_footer(
		fmt.tprintf("%s created", count_noun(dirs, "directory", "directories")),
		fmt.tprintf("%s created", count_noun(files, "config file", "config files")),
	)
}

// `wayu init --dry-run`: list what init would create/modify, touch nothing.
print_init_dry_run :: proc(shell: ShellType, ext: string) {
	print_header("DRY RUN - No changes will be made")
	fmt.println()

	t := new_table([]string{"📁 Would create", "Kind"})
	defer table_destroy(&t)

	would :: proc(t: ^Table, path: string, what: string) {
		if !os.exists(path) {
			table_add_row(t, []string{optimize_tilde(path), what})
		}
	}

	would(&t, wayu.config, "directory")
	would(&t, wayu.data, "directory")
	for sub in DATA_SUBDIRS {
		would(&t, fmt.tprintf("%s/%s", wayu.data, sub), "directory")
	}

	would(&t, fmt.tprintf("%s/init.%s", wayu.data, ext), "file")
	for name in ([]string{"tools", "extra"}) {
		would(&t, fmt.tprintf("%s/%s.%s", wayu.config, name, ext), "file")
	}

	would(&t, fmt.tprintf("%s/%s", wayu.config, ALIAS_SOURCES_FILE), "file")
	would(&t, fmt.tprintf("%s/wayu.toml", wayu.config), "file")
	if len(t.rows) > 0 {
		out := table_render(t, get_cli_terminal_width())
		defer delete(out)

		fmt.print(out)
	}

	notes := make([dynamic]string, context.temp_allocator)
	append(&notes, fmt.tprintf("Would regenerate init files in %s", optimize_tilde(wayu.data)))

	for path in startup_targets(shell) {
		if startup_has_loader(path) || (shell != .BASH && wayu_loading_startup_file(shell) != "") do continue
		append(
			&notes,
			fmt.tprintf(
				"Would offer to append '%s' to %s (backup first)",
				startup_source_line(path, ext),
				optimize_tilde(path),
			),
		)
	}

	help_notes("Also", notes[:])
	print_list_footer("To apply changes, remove --dry-run flag")
}

init_shell_configs :: proc(shell: ShellType, ext: string, report: ^Init_Report) -> bool {
	ok := true

	Init_File :: struct {
		path:     string,
		template: proc(_: ShellType) -> string, // nil: content
		content:  string,
	}

	files := []Init_File {
		{fmt.tprintf("%s/init.%s", wayu.data, ext), get_init_template, ""},
		{fmt.tprintf("%s/tools.%s", wayu.config, ext), get_tools_template, ""},
		{fmt.tprintf("%s/extra.%s", wayu.config, ext), get_extra_template, ""},
		// alias-sources.conf is shell-agnostic: created once regardless of shell.
		{fmt.tprintf("%s/%s", wayu.config, ALIAS_SOURCES_FILE), nil, ALIAS_SOURCES_TEMPLATE},
		// The wayu.toml scaffold (built below when there is none yet).
		{fmt.tprintf("%s/wayu.toml", wayu.config), nil, ""},
	}

	for f in files {
		if !os.exists(f.path) {
			content := f.content
			toml_scaffold: string
			if f.template != nil {
				content = f.template(shell)
			} else if strings.has_suffix(f.path, "/wayu.toml") {
				toml_scaffold = wayu_toml_scaffold(shell)
				content = toml_scaffold
			}

			created := init_config_file(f.path, content)
			if len(toml_scaffold) > 0 {
				delete(toml_scaffold)
			}

			if created {
				init_report_add(report, f.path, .File, .Created)
			} else {
				ok = false
				init_report_add(report, f.path, .File, .Failed)
				print_error_simple("Failed to create config file: %s", f.path)
			}
		} else if !os.is_file(f.path) {
			init_report_add(report, f.path, .File, .Failed)
			print_error_simple("Expected a regular file at %s", f.path)
			ok = false
		} else {
			init_report_add(report, f.path, .File, .Exists)
		}
	}

	return ok
}

// The "add this line to your rc file" step, as a Next steps panel.
print_init_next_step :: proc(comment: string, command: string) {
	help_examples("Next steps", []Help_Example{{comment, command}})
}

// The first startup file of `shell` that already loads wayu, "" when none.
// A file that cannot be read is skipped. Temp-allocated.
wayu_loading_startup_file :: proc(shell: ShellType) -> string {
	for path in shell_startup_files(shell, context.temp_allocator) {
		data, err := read_entire_file_capped(path, context.temp_allocator)
		if err == nil && rc_loads_wayu(string(data)) {
			return path
		}
	}

	return ""
}

// Bash reads only the first applicable login file. A shared .profile
// must remain usable by other shells. Non-login Bash reads .bashrc alone.
startup_targets :: proc(shell: ShellType) -> []string {
	if shell != .BASH {
		path := get_rc_file_path(shell)
		defer delete(path)

		out := make([]string, 1, context.temp_allocator)
		out[0] = strings.clone(path, context.temp_allocator)
		return out
	}

	home := os.get_env("HOME", context.temp_allocator)
	out := make([]string, 2, context.temp_allocator)
	out[0] = fmt.tprintf("%s/.bashrc", home)
	for name in ([]string{".bash_profile", ".bash_login", ".profile"}) {
		path := fmt.tprintf("%s/%s", home, name)
		if out[1] == "" do out[1] = path
		if os.exists(path) {
			out[1] = path
			break
		}
	}

	return out
}

startup_has_loader :: proc(path: string) -> bool {
	data, err := read_entire_file_capped(path, context.temp_allocator)
	return err == nil && rc_loads_wayu(string(data))
}

startup_source_line :: proc(path, ext: string) -> string {
	line := bootstrap_source_line(ext)
	if ext == "bash" && !strings.has_suffix(path, "/.bashrc") {
		return strings.concatenate(
			{
				`if [ -n "${BASH_VERSION-}" ] && [ -z "${_WAYU_BASH_LOADED-}" ]; then `,
				line,
				"; fi",
			},
			context.temp_allocator,
		)
	}

	return line
}

update_shell_rc :: proc(shell: ShellType, ext: string) {
	if shell != .BASH {
		if loader := wayu_loading_startup_file(shell); loader != "" {
			print_success("wayu is already loaded by %s", optimize_tilde(loader))
			return
		}
	}

	for path in startup_targets(shell) {
		if startup_has_loader(path) {
			print_success("wayu is already loaded by %s", optimize_tilde(path))
			continue
		}

		update_startup_file(path, startup_source_line(path, ext), shell == .BASH)
	}
}

update_startup_file :: proc(rc_file_path, source_line: string, offer_create: bool) {
	rc_shown := optimize_tilde(rc_file_path)
	manual := fmt.tprintf("To initialize wayu manually, add this line to your %s:", rc_shown)

	// Check if RC file exists
	missing := !os.exists(rc_file_path)
	if missing && (!offer_create || !os.is_tty(os.stdin)) {
		print_init_next_step(
			fmt.tprintf("No %s found. Create one and add the following line:", rc_shown),
			source_line,
		)
		return
	}

	// Read RC file
	data, read_err := read_entire_file_capped(rc_file_path, context.allocator)
	if read_err != nil && !missing {
		print_error_simple("Failed to read %s", rc_file_path)
		wayu_exit(EXIT_NOINPUT)
	}
	defer delete(data)

	content := string(data)

	// Ask user if they want to update (only if stdin is a TTY)
	print_success("Wayu setup is complete!")

	// Only prompt if stdin is a TTY (interactive mode)
	if !os.is_tty(os.stdin) {
		print_init_next_step(manual, source_line)
		return
	}

	fmt.printfln(" Would you like to add wayu to your %s? [Y/n]: ", rc_file_path)

	input_buf: [256]byte
	n, err := os.read(os.stdin, input_buf[:])
	if err != nil {
		print_init_next_step(manual, source_line)
		return
	}

	response := strings.trim_space(string(input_buf[:n]))

	if response == "" || strings.equal_fold(response, "y") || strings.equal_fold(response, "yes") {
		// Append to RC file
		new_content := fmt.aprintf("%s\n# Wayu shell configuration\n%s\n", content, source_line)
		defer delete(new_content)

		if missing {
			if create_file_exclusive(rc_file_path, new_content, 0o600) != .NONE {
				print_error_simple("Failed to create %s", rc_file_path)
				wayu_exit(EXIT_IOERR)
			}

			print_success("Added wayu to %s", rc_file_path)
			return
		}

		current, read_error := read_entire_file_capped(rc_file_path, context.temp_allocator)
		if read_error != nil || string(current) != content {
			print_error_simple("%s changed while waiting. Run wayu init again.", rc_file_path)
			wayu_exit(EXIT_IOERR)
		}

		// The RC file is the user's, not ours: never modify it without a
		// restorable copy.
		if !create_backup_cli(rc_file_path) {
			print_init_next_step(manual, source_line)
			wayu_exit(EXIT_IOERR)
		}

		write_err := write_file_atomic(rc_file_path, transmute([]byte)new_content)
		if write_err != nil {
			print_error_simple("Failed to write to %s", rc_file_path)
			print_init_next_step(manual, source_line)
			wayu_exit(EXIT_IOERR)
		}

		print_success("Successfully added wayu to %s", rc_file_path)
		print_init_next_step(
			"Apply the changes now, or restart your shell",
			fmt.tprintf("source %s", rc_file_path),
		)
	} else {
		print_init_next_step(manual, source_line)
	}
}

print_version :: proc() {
	fmt.printfln("wayu v%s", VERSION)
}

print_init_help :: proc() {
	help_usage("wayu init [--template <name>]")
	help_description(
		"Initialize wayu configuration directory. Sets wayu up for the detected shell (or --shell zsh|bash|fish). Safe to re-run — existing files are preserved.",
	)
	// --template takes a value: one row with its argument instead of the
	// spec's bare flag.
	help_panel(
		"Options",
		{
			{
				"--template <name>",
				"",
				"Then apply a template (see 'wayu template list'); entries you already have are kept",
			},
			{"--help", "-h", "Show this help"},
		},
	)
	help_panel(
		"Files",
		{
			{
				"Config dir",
				"~/.config/wayu",
				"Files you edit: wayu.toml, extra.<ext>, tools.<ext>, alias-sources.conf",
			},
			{
				"Data dir",
				"~/.local/share/wayu",
				"Managed by wayu: init.<ext> (source it from your rc file), the PATH/alias/constant entries, functions/, scripts/, bin/, completions/, plugins/, and the generated core.<ext>",
			},
		},
	)
}

print_help :: proc() {
	help_usage(
		"wayu [OPTIONS] COMMAND [ACTION] [ARGS]...",
		"wayu [-il] [-c COMMAND | -s | FILE.wy] [ARGS]...",
	)
	help_description(
		fmt.tprintf("Native shell and shell configuration manager. Version %s.", VERSION),
	)

	help_panel(
		"Shell",
		{
			{"wayu", "", "Start the native shell"},
			{"wayu -c COMMAND", "", "Evaluate a shell command"},
			{"wayu -i", "", "Deprecated. Interactive settings come from wayu.toml."},
			{"wayu -s", "", "Read commands from standard input"},
			{"wayu FILE.wy", "", "Run a native shell script"},
			{"wayu -l", "", "Start a login shell and read login.wy if present"},
		},
	)

	// Generated from WAYU_COMMAND_SPECS so help, dispatch and completions
	// list the same commands (OKAMI-282).
	commands := make([dynamic]Help_Row, context.temp_allocator)
	for spec in WAYU_COMMAND_SPECS {
		append(
			&commands,
			Help_Row {
				spec.names[0],
				strings.join(spec.names[1:], ", ", context.temp_allocator),
				spec.desc,
			},
		)
	}

	help_panel("Commands", commands[:])
	help_panel(
		"Actions",
		{
			{"add", "", "Add a new entry"},
			{"remove", "rm", "Remove an entry"},
			{"list", "ls", "List all entries"},
			{"help", "", "Show command-specific help ('wayu <command> help')"},
		},
	)
	help_panel(
		"Options",
		{
			{"--dry-run", "-n", "Preview changes without modifying files"},
			{
				"--yes",
				"-y",
				"Confirm destructive operations (path clean/dedup, backup restore/rm, plugin rm, ...)",
			},
			{"--full", "-f", "Show all entries including external (same as --source all)"},
			{"--source SRC", "", "List filter: wayu (default), external, inactive, all"},
			{"--shell SH", "", "Use zsh, bash or fish instead of the detected shell"},
			{"--json", "", fmt.tprintf("Machine-readable output (%s)", json_commands_summary())},
			{
				"--plain",
				"",
				fmt.tprintf(
					"Rows only, tab-separated, no frame or colors (%s)",
					json_commands_summary(plain = true),
				),
			},
			{"--no-color", "", "No colors (also NO_COLOR=1; off when output is not a terminal)"},
			{"--", "", "End of flags: everything after is a literal argument"},
			{"--version", "-v", "Print the version"},
			{"--help", "-h", "Show help (global or per command)"},
		},
	)

	help_panel(
		"More help",
		{
			{"wayu help examples", "", "Example commands for common tasks"},
			{"wayu help codes", "", "Exit codes and what they mean"},
			{"wayu <command> help", "", "One command's actions and options"},
			{"wayu <command> help examples", "", "One command's examples"},
		},
	)
	help_description(
		"Put flags after the command and action, as in 'wayu login edit --shell zsh'. Use '--' to end flag parsing. For 'alias add' and 'const add', put short flags before the value. Unknown options exit 64.",
	)
}

// `wayu help examples`: example commands, kept out of the global help so it
// fits on a screen.
print_help_examples :: proc() {
	help_usage("wayu help examples")
	help_examples(
		"Examples",
		{
			{"Add entries", "wayu path add /usr/local/bin"},
			{"", "wayu alias add ll 'ls -la'"},
			{"", "wayu constants add MY_VAR value"},
			{"Search across all configs", "wayu search api"},
			{"Find FIREWORKS_AI_API_KEY by acronym", "wayu find faak"},
			{"Short alias for search", "wayu f git"},
			{"Completions, backups and plugins", "wayu completions add jj /path/to/_jj"},
			{"", "wayu backup list"},
			{"", "wayu backup restore entries --yes"},
			{"", "wayu plugin add syntax-highlighting"},
			{"", "wayu plugin check"},
			{"", "wayu plugin update plugin-name"},
			{"", "wayu plugin update --all"},
			{"Configuration files", "wayu toml validate"},
			{"", "wayu config edit"},
			{"", "wayu config extend"},
			{"", "wayu config scan"},
			{"Diagnostics", "wayu doctor"},
			{"", "wayu doctor --fix --yes"},
			{"Templates", "wayu template list"},
			{"", "wayu template apply developer"},
			{"Scripts (any language, on PATH)", "wayu script new hello --lang python"},
			{"", "wayu script import ~/bin/tool"},
			{"Hooks", "wayu hooks"},
			{"", "wayu hooks edit"},
			{"Hot reload: regenerate init files when config changes", "wayu reload"},
			{"", "wayu reload status"},
			{"", "wayu reload regenerate"},
			{"Preview with --dry-run", "wayu --dry-run path add /new/path"},
			{"", "wayu -n alias add gc 'git commit'"},
			{
				"The value is ONE argument: quote it. After it only long flags count",
				"wayu alias add gpf 'git push -f'",
			},
			{"", "wayu alias add gpf 'git push -f' --dry-run"},
			{"", "wayu alias add g -- -n"},
			{"", "wayu alias add hd 'helm install --dry-run'"},
			{"Destructive operations need --yes", "wayu path clean --yes"},
			{"", "wayu path dedup --yes"},
		},
	)
}

// `wayu help codes`: the exit code table (docs/cli.md "Exit codes").
print_help_codes :: proc() {
	help_usage("wayu help codes")
	help_panel(
		"Exit codes",
		{
			{"0", "", "Success"},
			{"1", "", "General error"},
			{"64", "", "Usage error (invalid arguments)"},
			{"65", "", "Data format error (invalid input)"},
			{"66", "", "Input file not found"},
			{"69", "", "Required tool not installed (script interpreter/compiler)"},
			{"71", "", "Could not set up the terminal"},
			{"73", "", "Cannot create output file"},
			{"74", "", "I/O error (read/write failure)"},
			{"77", "", "Reserved for permission denied"},
			{"78", "", "Configuration error"},
			{"126", "", "secrets run: command not executable"},
			{"127", "", "secrets run: command not found"},
		},
	)
}

// handle_build_command - Compile wayu.toml + entries.json into shell init files
handle_build_command :: proc(action: Action) {
	// Explicit help (unknown targets are rejected by main with exit 64)
	if action == .HELP || action == .UNKNOWN {
		print_build_help()
		return
	}

	turbo_mode := action == .TURBO
	profile_mode := action == .CHECK

	if wayu.dry_run && !turbo_mode {
		print_dry_run_lines("Would run the requested build action")
		return
	}

	if profile_mode {
		profile_startup_performance()
		return
	}

	if action == .CLEAN {
		clear_evalcache()
		return
	}

	if turbo_mode {
		handle_export_command(.TURBO, {})
		return
	}


	// Standard build - use the optimized code generator
	print_header("Building Shell Configuration")
	fmt.println()

	// Check for wayu.toml
	toml_path := fmt.aprintf("%s/wayu.toml", wayu.config)
	defer delete(toml_path)

	if !os.exists(toml_path) {
		print_error_simple("No wayu.toml found at %s. Run 'wayu init' first.", toml_path)
		wayu_exit(EXIT_CONFIG)
	}

	if !validate_tools_args() {
		wayu_exit(EXIT_CONFIG)
	}

	from_prompt := os.get_env("WAYU_PROMPT_HOOK", context.temp_allocator) == "1"
	// [paths]/[aliases]/[env] left in wayu.toml are not read: say so on
	// every build, or a hand edit there vanishes silently (OKAMI-333).
	if content, rerr := read_entire_file_capped(toml_path, context.temp_allocator); rerr == nil {
		moved := toml_moved_table_warnings(string(content))
		for msg in moved {
			print_warning("%s", msg)
		}

		// Manual builds warn and continue. The prompt keeps the last good
		// runtime and must not repeat the first warning during validation.
		if from_prompt && len(moved) > 0 do wayu_exit(EXIT_CONFIG)
	}

	// Regenerate the files init.<ext> sources (core/path_sync/lazy/...) for
	// every initialized shell, so hand edits of wayu.toml take effect (open
	// shells pick up [paths] at their next prompt via path_sync).
	// An existing turbo.<ext> is rewritten with core's content along the way.
	// Scripts whose source changed since their last build (`wayu script`),
	// first: a first built script puts <data>/bin on PATH.
	// The live PATH sync prompt hook (WAYU_PROMPT_HOOK=1) runs this build in
	// the foreground: compiling there froze the prompt (a Swift script took
	// ~10 s, OKAMI-308). It hands stale scripts to a background
	// `wayu script build` instead.
	if from_prompt {
		scripts_build_stale_in_background()
	} else {
		_, failed := scripts_build_stale(quiet = true)
		if failed > 0 {
			print_warning("%d script(s) failed to build (run: wayu script build)", failed)
		}
	}

	publish_host_runtime(from_prompt)
}

publish_host_runtime :: proc(from_prompt := false) {
	// plugins.json is checked once: an invalid file (error printed) keeps
	// every plugins.<ext> as it is, the rest is still regenerated (PATH
	// sync keeps working), and build exits 78 (OKAMI-309).
	// Read → generate → write under the config lock (reentrant, blocking like
	// every other writer): without it a concurrent `alias add` could save
	// entries.json and regenerate between our read and our write, and our
	// stale core.<ext> would overwrite its fresh one. The background script
	// build and zcompile take the lock in their own processes after we
	// release it.
	config_lock_acquire_or_exit()
	if from_prompt {
		path := toml_get_config_path()
		defer delete(path)

		if code := load_checked_config(path, EXIT_CONFIG); code != EXIT_SUCCESS {
			wayu_exit(code)
		}
	}

	plugins_cfg, plugins_ok := read_plugin_config_json()
	cleanup_plugin_config_json(&plugins_cfg)

	published := generate_optimized_init_all(plugins = plugins_ok)
	config_lock_release()
	fmt.println()
	if !plugins_ok {
		print_error_simple(
			"%s/plugins.json is invalid: plugins.<ext> not regenerated (fix the file, then run: wayu build)",
			wayu.data,
		)
		wayu_exit(EXIT_CONFIG)
	}

	if !published {
		print_error_simple("Correct the runtime path above and run wayu build.")
		wayu_exit(EXIT_IOERR)
	}
}
