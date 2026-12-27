// config_command.odin - `wayu config {extend,edit,scan}` and `wayu login edit`
//
// Extracted from main.odin (2026-04-24) per code review L1. Owns the full
// `wayu config` command family:
//   - `config extend`     → edit extra.<shell> for custom init scripts
//   - `config edit`       → edit wayu.toml (declarative config)
//   - `config scan`       → detect inline scripts in the shell's rc file
//   - `config scan --fix` → copy those inline scripts into extra.<shell>
//
// Includes the underlying editor-launcher helpers (edit_extra_config,
// edit_toml_config), the scan/migrate block-detection helper, and the
// family's usage text.

package wayu

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// The native shell is always the default, even when the calling shell is Zsh.
login_edit_path :: proc(shell: ShellType) -> string {
	if shell == .UNKNOWN {
		return native_login_script_path()
	}

	home := os.get_env("HOME", context.temp_allocator)
	if home == "" {
		print_error_simple("Set HOME to edit another shell's login file.")
		wayu_exit(EXIT_CONFIG)
	}

	#partial switch shell {
	case .ZSH:
		dir := zsh_dotdir(home)
		login := fmt.tprintf("%s/.zlogin", dir)
		profile := fmt.tprintf("%s/.zprofile", dir)
		// Reuse an existing profile when it is the only login file.
		return profile if !os.exists(login) && os.exists(profile) else login
	case .BASH:
		return startup_targets(.BASH)[1]
	case .FISH:
		return fmt.tprintf("%s/config.fish", fish_config_dir(home))
	}

	return ""
}

handle_login_command :: proc(action: Action, shell: ShellType) {
	if action != .UPDATE {
		help_usage("wayu login edit", "wayu login edit --shell zsh")
		help_description(
			"Edit login.wy in $EDITOR or $VISUAL. Changes apply to the next login shell.",
		)
		spec := find_command_spec(.LOGIN)
		help_actions_panel(spec)
		help_options_panel(
			spec,
			{
				{
					"--shell",
					"",
					"Select zsh, bash or fish. In config.fish, use 'if status is-login' and 'end'.",
				},
				{"--dry-run", "-n", "Show the path without opening the file"},
			},
		)
		if action != .HELP {
			wayu_exit(EXIT_USAGE)
		}

		return
	}

	path := login_edit_path(shell)
	if wayu.dry_run {
		print_dry_run_lines(fmt.tprintf("Would edit %s", path))
		return
	}

	initial := "# Commands for Wayu login shells\n"
	if shell == .UNKNOWN {
		if err := make_wayu_dir(wayu.config); err != nil {
			print_error_simple("Cannot create %s: %v", wayu.config, err)
			wayu_exit(EXIT_CANTCREAT)
		}

		// Finish migration and release the lock before starting the editor.
		if !native_prepare_login(path) {
			wayu_exit(EXIT_IOERR)
		}
	} else {
		// The parent may be HOME or ZDOTDIR. Leave its permissions alone.
		dir, _ := os.split_path(path)
		if !os.is_dir(dir) {
			if err := os.make_directory_all(dir); err != nil && !os.is_dir(dir) {
				print_error_simple("Cannot create %s: %v", dir, err)
				wayu_exit(EXIT_CANTCREAT)
			}
		}

		initial = "# Login shell commands\n"
		if shell == .FISH {
			initial = "if status is-login\n    # Login shell commands\nend\n"
		}
	}

	existing := os.is_file(path)
	if !existing {
		if err := create_file_exclusive(path, initial, 0o600); err != .NONE {
			print_error_simple("Cannot create %s: %s", path, create_file_error_text(err))
			wayu_exit(EXIT_CANTCREAT)
		}
	}

	if _, ok := editor_maybe_open(path, backup = existing); !ok {
		wayu_exit(EXIT_FAILURE)
	}
}

handle_config_extra_command :: proc(action: Action, args: []string) {
	if wayu.dry_run && (action == .ADD || action == .UPDATE) {
		target := fmt.tprintf("extra.%s", wayu.shell_ext) if action == .ADD else "wayu.toml"
		print_dry_run_lines(fmt.tprintf("Would edit %s/%s", wayu.config, target))
		return
	}

	#partial switch action {
	case .ADD:
		// extend (extra.zsh)
		extra_file := fmt.aprintf("%s/extra.%s", wayu.config, wayu.shell_ext)
		defer delete(extra_file)
		edit_extra_config(extra_file)
	case .UPDATE:
		// edit (wayu.toml)
		toml_file := fmt.aprintf("%s/wayu.toml", wayu.config)
		defer delete(toml_file)
		if !edit_toml_config(toml_file) do return
		config_lock_acquire_or_exit()
		defer config_lock_release()

		code := regenerate_checked_config(toml_file, EXIT_DATAERR)
		if code == EXIT_IOERR {
			print_error_simple("%s", PUBLISH_SAVED_ERROR)
		}

		if code != EXIT_SUCCESS do wayu_exit(code)
	case .CHECK:
		// scan/detect
		has_fix, has_dry_run, has_yes := extract_scan_flags(args)
		if has_fix {
			scan_and_migrate_scripts(has_dry_run, has_yes)
		} else {
			scan_zshrc_for_scripts()
		}
	case .HELP:
		print_config_usage()
	case:
		fmt.eprintln("Unknown config action")
		print_config_usage()
		wayu_exit(EXIT_USAGE)
	}
}

// Parse command line args to find --fix flag. `--dry-run` and `--yes` are
// consumed by the global arg parser (DRY_RUN / YES_FLAG globals), so we
// honour those too to preserve `wayu config scan --fix --dry-run` behaviour.
extract_scan_flags :: proc(args: []string) -> (bool, bool, bool) {
	has_fix := false
	has_dry_run := wayu.dry_run // mirror the global flag
	has_yes := wayu.yes_flag // mirror the global flag

	for arg in args {
		if arg == "--fix" {
			has_fix = true
		}
		if arg == "--dry-run" || arg == "-n" {
			has_dry_run = true
		}
		if arg == "--yes" || arg == "-y" {
			has_yes = true
		}
	}

	return has_fix, has_dry_run, has_yes
}

edit_extra_config :: proc(extra_file: string) {
	// Create file if doesn't exist
	existing := os.exists(extra_file)
	if !existing {
		content := "# Extra configuration - runs at end of shell initialization\n# Add custom scripts, conda initialization, etc. here\n"
		// 0600 like the extra.<ext> `wayu init` creates: it may hold secrets.
		if write_ok := create_file_exclusive(extra_file, content, 0o600); write_ok != .NONE {
			print_error_simple("Failed to create extra config: %s", extra_file)
			wayu_exit(EXIT_CANTCREAT)
		}
		print_success("Created extra config: %s", extra_file)
	}

	_, ok := editor_maybe_open(extra_file, backup = existing)
	if !ok {
		wayu_exit(EXIT_FAILURE)
	}
}

edit_toml_config :: proc(toml_file: string) -> bool {
	// Create file with default content if doesn't exist
	existing := os.exists(toml_file)
	if !existing {
		default_content := wayu_toml_scaffold(wayu.shell)
		defer delete(default_content)
		if create_file_exclusive(toml_file, default_content, 0o600) != .NONE {
			print_error_simple("Failed to create wayu.toml: %s", toml_file)
			wayu_exit(EXIT_CANTCREAT)
		}
		print_success("Created wayu.toml: %s", toml_file)
	}

	opened, ok := editor_maybe_open(toml_file, backup = existing)
	if !ok {
		wayu_exit(EXIT_FAILURE)
	}

	return opened || !existing
}

// Patterns used by both scan procs. Lines that contain any of these substrings
// are treated as the start of an inline-script block that should live in
// extra.<shell> rather than the user's RC file. See `detect_rc_script_blocks`.
ZSHRC_SCRIPT_PATTERNS := []string {
	"eval \"$(",
	"export PATH=",
	"alias ",
	"conda initialize",
	"nvm ",
	"pyenv ",
	"rbenv ",
	"fzf ",
	"starship ",
	"zoxide ",
	"eval $(",
}

// The rc file `config scan` reads: the current shell's (zsh: $ZDOTDIR/.zshrc
// when ZDOTDIR is set), so the blocks it finds go to the extra.<ext> of the
// same shell. Temp-allocated.
config_scan_rc_file :: proc() -> string {
	p := get_rc_file_path(wayu.shell)
	defer delete(p)
	return strings.clone(p, context.temp_allocator)
}

// Work in shell statements, not lines. A match inside a conditional,
// function, continuation or quoted string belongs to the entire construct.
// Markers count only between those constructs. Nothing past an ambiguous
// statement, open block or unterminated installer marker can be copied.
detect_rc_script_blocks_in :: proc(
	content: string,
	shell := wayu.shell,
) -> (
	blocks: [dynamic][dynamic]string,
) {
	lines := strings.split(content, "\n", context.temp_allocator)
	stmts := shell_parse_statements(content, .FISH if shell == .FISH else .POSIX)
	defer shell_statements_destroy(&stmts)

	blocks = make([dynamic][dynamic]string)
	depth: RcDepth
	index := 0
	for i := 0; i < len(lines); {
		first := i
		marked := strings.has_prefix(strings.trim_space(lines[i]), "# >>>")
		found := marked
		for {
			if i >= len(lines) {
				return
			}

			if index < len(stmts) && stmts[index].first_line == i + 1 {
				st := stmts[index]
				if len(st.error) > 0 {
					return
				}

				rc_depth_delta(st.tokens[:], shell, &depth)
				index += 1
				i = st.last_line
				if depth != {} || rc_leaves_open(st.tokens[:], shell) {
					// Include intervening comments and blank lines untouched.
					if index == len(stmts) {
						return
					}

					i = stmts[index].first_line - 1
					continue
				}

				if !marked {
					for line in lines[first:i] {
						trimmed := strings.trim_space(line)
						if strings.has_prefix(trimmed, "#") {
							continue
						}

						for pattern in ZSHRC_SCRIPT_PATTERNS {
							found ||= strings.contains(trimmed, pattern)
						}
					}

					break
				}
			} else {
				line := strings.trim_space(lines[i])
				i += 1
				if !marked || strings.has_prefix(line, "# <<<") {
					break
				}
			}
		}

		if found {
			block := make([dynamic]string)
			append(&block, ..lines[first:i])
			append(&blocks, block)
		}
	}

	return
}

// Load `rc_path` and detect its script blocks (detect_rc_script_blocks_in).
// Errors are reported via print_error_simple + os.exit. The caller OWNS the
// returned blocks and must free them via cleanup_zshrc_blocks.
detect_zshrc_script_blocks :: proc(
	rc_path: string,
) -> (
	blocks: [dynamic][dynamic]string,
	content_data: []byte,
) {
	if !os.exists(rc_path) {
		print_error_simple("%s not found", rc_path)
		wayu_exit(EXIT_NOINPUT)
	}

	content, read_ok := safe_read_file(rc_path)
	if !read_ok {
		// safe_read_file already printed why (one error per failure).
		wayu_exit(EXIT_IOERR)
	}
	return detect_rc_script_blocks_in(string(content)), content
}

// Free the result of detect_zshrc_script_blocks. Safe to call regardless of
// whether the block slice ended up empty.
cleanup_zshrc_blocks :: proc(blocks: [dynamic][dynamic]string, content: []byte) {
	for block in blocks {
		delete(block)
	}
	delete(blocks)
	delete(content)
}

// " Found N potential script blocks in ~/.zshrc:" and one panel per block.
// The lines quote the rc file: control characters are made visible.
print_detected_script_blocks :: proc(blocks: [dynamic][dynamic]string, shown: string) {
	fmt.printfln(
		" Found %s in %s:",
		count_noun(len(blocks), "potential script block", "potential script blocks"),
		shown,
	)
	for block, i in blocks {
		lines := make([]string, len(block), context.temp_allocator)
		for line, j in block {
			lines[j] = term_safe(line)
		}

		help_box(fmt.tprintf("Block %d", i + 1), lines)
	}

	fmt.println()
}

// Scan the shell's rc file for inline scripts that should move to extra.<ext>
scan_zshrc_for_scripts :: proc() {
	rc_file := config_scan_rc_file()
	shown := optimize_tilde(rc_file)

	detected_blocks, content := detect_zshrc_script_blocks(rc_file)
	defer cleanup_zshrc_blocks(detected_blocks, content)

	if len(detected_blocks) == 0 {
		print_success("No inline scripts detected in %s", shown)
		print_info("Your %s is clean - all scripts properly sourced", shown)
		return
	}

	print_header("Detected Inline Scripts")
	print_detected_script_blocks(detected_blocks, shown)
	print_info("These scripts should be moved to extra.%s for better management", wayu.shell_ext)
	fmt.println()
	help_panel(
		"Next steps",
		{
			{"wayu optimize", "", "Move installer lines into wayu (removes them, with a backup)"},
			{"wayu config extend", "", fmt.tprintf("Edit extra.%s", wayu.shell_ext)},
			{"wayu config scan --fix", "", "Or copy them there"},
		},
	)
}

// Scan and optionally copy the shell's rc-file scripts into extra.<ext>
scan_and_migrate_scripts :: proc(dry_run: bool, force_yes: bool) {
	rc_file := config_scan_rc_file()
	shown := optimize_tilde(rc_file)

	detected_blocks, content := detect_zshrc_script_blocks(rc_file)
	defer cleanup_zshrc_blocks(detected_blocks, content)

	if len(detected_blocks) == 0 {
		print_success("No inline scripts detected in %s", shown)
		return
	}

	// Show what would be imported
	print_header("Detected Inline Scripts for Import")
	print_detected_script_blocks(detected_blocks, shown)

	extra_file := fmt.aprintf("%s/extra.%s", wayu.config, wayu.shell_ext)
	defer delete(extra_file)

	if dry_run {
		print_info(
			"Dry-run mode: would append %d blocks to extra.%s",
			len(detected_blocks),
			wayu.shell_ext,
		)
		fmt.println()
		fmt.printfln(
			" Run %swayu config scan --fix --yes%s to actually migrate",
			get_primary(),
			RESET,
		)
		return
	}

	if !force_yes {
		fmt.printfln(" This will append %d blocks to %s", len(detected_blocks), extra_file)
		fmt.println(" Pass --yes to confirm")
		wayu_exit(EXIT_USAGE)
	}

	builder: strings.Builder
	strings.builder_init(&builder)
	defer strings.builder_destroy(&builder)

	// Read existing content if file exists (a read failure must not turn
	// into an overwrite with only the new blocks).
	existing: []byte
	existed := os.exists(extra_file)
	if existed {
		read_ok: bool
		existing, read_ok = safe_read_file(extra_file)
		if !read_ok {
			wayu_exit(EXIT_IOERR)
		}
	}
	defer delete(existing)

	strings.write_string(&builder, string(existing))
	if len(existing) > 0 && !strings.has_suffix(string(existing), "\n") {
		strings.write_string(&builder, "\n")
	}

	// Idempotent: a block already in extra.<ext> (an earlier --fix) is not
	// appended again.
	new_blocks := 0
	block_text := strings.builder_make(context.temp_allocator)
	for block in detected_blocks {
		strings.builder_reset(&block_text)
		for line in block {
			strings.write_string(&block_text, line)
			strings.write_string(&block_text, "\n")
		}
		if strings.contains(string(existing), strings.to_string(block_text)) {
			continue
		}
		if new_blocks == 0 {
			strings.write_string(
				&builder,
				"\n# === Scripts imported by 'wayu config scan --fix' ===\n",
			)
			strings.write_string(&builder, fmt.tprintf("# Imported on: %v\n", time.now()))
			strings.write_string(&builder, "\n")
		}
		strings.write_string(&builder, strings.to_string(block_text))
		strings.write_string(&builder, "\n")
		new_blocks += 1
	}

	if new_blocks == 0 {
		print_info(
			"All %d blocks are already in %s - nothing to do",
			len(detected_blocks),
			extra_file,
		)
		print_info("Remove the originals from %s once verified", shown)
		return
	}

	migration_content := strings.to_string(builder)
	if !shell_syntax_valid(wayu.shell, migration_content) {
		print_error_simple(
			"Cannot verify the new extra.%s with %s -n. File unchanged.",
			wayu.shell_ext,
			wayu.shell_ext,
		)
		wayu_exit(EXIT_DATAERR)
	}

	// The shell check runs without the lock. Never publish the proposed
	// replacement over an edit that landed while the shell was running.
	config_lock_acquire_or_exit()
	defer config_lock_release()

	rc, err := read_entire_file_capped(rc_file, context.temp_allocator)
	if err != nil || string(rc) != string(content) {
		print_error_simple("%s changed during validation. Run config scan again.", rc_file)
		wayu_exit(EXIT_IOERR)
	}

	current, read_err := read_file_capped(
		extra_file,
		CONFIG_FILE_BYTES_MAX,
		context.temp_allocator,
	)
	if (existed && (read_err != .None || string(current) != string(existing))) ||
	   (!existed && read_err != .Not_Found) {
		print_error_simple("%s changed during validation. Run config scan again.", extra_file)
		wayu_exit(EXIT_IOERR)
	}

	write_ok := false
	if existed {
		if !create_backup_cli(extra_file) {
			wayu_exit(EXIT_IOERR)
		}

		write_ok = safe_write_file(extra_file, transmute([]byte)migration_content)
	} else {
		write_ok = create_file_exclusive(extra_file, migration_content, 0o600) == .NONE
	}

	if write_ok {
		print_success("Migrated %d blocks to %s", new_blocks, extra_file)
		print_info(
			"Original scripts remain in %s - review extra.%s and remove them manually",
			shown,
			wayu.shell_ext,
		)
	} else {
		print_error_simple("Failed to write %s", extra_file)
		wayu_exit(EXIT_IOERR)
	}
}

print_config_usage :: proc() {
	help_usage(
		"wayu config",
		"wayu config edit",
		"wayu config extend",
		"wayu config scan",
		"wayu config scan --fix --yes",
	)
	help_description(
		"Manage configuration files. Without an action, shows this help. 'edit' edits wayu.toml in $EDITOR, then rebuilds; 'extend' edits extra.<ext> (custom shell scripts); 'scan' scans the shell's rc file for inline scripts, and with --fix --yes copies them into extra.<ext> (--dry-run previews).",
	)
	if spec := find_command_spec_by_name("config"); spec != nil {
		help_actions_panel(spec)
		help_options_panel(
			spec,
			{
				{"--yes", "-y", "Confirm 'config scan --fix'"},
				{"--dry-run", "-n", "Preview 'config scan --fix'"},
			},
		)
	}

	help_panel(
		"Files",
		{
			{
				"wayu.toml",
				"",
				"Settings ([shell], [settings], [tools], [prompt]); PATH entries, aliases and constants are managed with 'wayu path', 'wayu alias' and 'wayu const'",
			},
			{
				"extra.<ext>",
				"",
				"Shell scripts that run at end of initialization. Use for conda init, tool evals, custom functions, etc.",
			},
		},
	)
	help_examples(
		"Examples",
		{
			{"Edit declarative config", "wayu config edit"},
			{
				"Add conda initialization script, then paste the conda init block in the editor",
				"wayu config extend",
			},
			{"Detect scripts that should move to extra.<ext>", "wayu config scan"},
		},
	)
}
