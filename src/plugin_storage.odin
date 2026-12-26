package wayu
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

// All plugin writers take this lock first. It protects checkouts and the
// registry during network operations without excluding unrelated changes
// to entries.json. Acquire the config lock only for backup and publication.
// Never acquire the plugin lock while holding the config lock.
plugin_lock :: proc() -> ^os.File {
	if wayu.dry_run {
		return nil
	}

	if !os.is_dir(wayu.data) && make_wayu_dir(wayu.data) != nil {
		print_error_simple("Cannot create the data directory for the plugin lock")
		wayu_exit(EXIT_CANTCREAT)
	}

	path := fmt.tprintf("%s/.wayu.plugins.lock", wayu.data)
	f, err := os.open(path, {.Read, .Write, .Create}, os.perm_number(0o600))
	if err != nil {
		print_error_simple("Cannot open plugin lock %s", path)
		wayu_exit(EXIT_IOERR)
	}

	if !wayu_lock_wait(posix.FD(os.fd(f)), path) {
		os.close(f)
		wayu_exit(EXIT_IOERR)
	}

	return f
}

handle_plugin_check :: proc(args: []string) {
	lock := plugin_lock()
	defer {
		if lock != nil do os.close(lock)
	}


	// Read plugin configuration
	config, ok := read_plugin_config_json()
	if !ok {
		wayu_exit(EXIT_CONFIG)
	}
	defer cleanup_plugin_config_json(&config)

	// Handle empty plugin list (non-error case)
	if len(config.plugins) == 0 {
		print_info("No plugins installed")
		fmt.println()
		fmt.println(" Run 'wayu plugin add <name>' to install a plugin")
		return
	}

	// Display header
	print_header("Checking Plugin Updates")
	fmt.println()

	update_count := 0
	check_count := 0
	failed_count := 0

	// One row per enabled plugin: name, status, details.
	table := new_table([]string{"🧩 Plugin", "Status", "Details"})
	defer table_destroy(&table)

	// Check each enabled plugin
	for &plugin in config.plugins {
		// Skip disabled plugins
		if !plugin.enabled {
			continue
		}

		check_count += 1

		if pinned, ref := plugin_pinned_ref(&plugin); pinned {
			// A commit pin is an integrity claim: verify the checkout still
			// sits on it (someone may have pulled/checked out by hand).
			if problem := plugin_pinned_commit_problem(&plugin); problem != "" {
				table_add_row(&table, []string{plugin.name, "✗ Failed", problem})
				failed_count += 1
				continue
			}

			table_add_row(
				&table,
				[]string{plugin.name, "⚓ Pinned", fmt.tprintf("%s (skipped)", ref)},
			)
			continue
		}

		// Fetch remote commit SHA
		// NOTE: get_remote_commit returns an allocated string — must delete explicitly.
		// defer inside a loop defers to function exit (not iteration end), so we use
		// a plain delete at the bottom of the loop body instead.
		remote_commit := get_remote_commit(plugin.url, plugin.git.branch)
		if remote_commit == "" {
			table_add_row(
				&table,
				[]string {
					plugin.name,
					"✗ Failed",
					"Failed to check remote (network error, invalid URL or missing branch)",
				},
			)
			failed_count += 1
			continue
		}

		// Update metadata with remote commit and timestamp
		delete(plugin.git.remote_commit) // Clean up old value
		plugin.git.remote_commit = strings.clone(remote_commit)

		delete(plugin.git.last_checked) // Clean up old timestamp
		plugin.git.last_checked = get_iso8601_timestamp() // ALLOCATED

		// Compare local vs remote commits (7 chars for display)
		local_short := plugin.git.commit[0:min(7, len(plugin.git.commit))]
		if !git_commits_match(plugin.git.commit, remote_commit) {
			remote_short := remote_commit[0:min(7, len(remote_commit))]
			table_add_row(
				&table,
				[]string {
					plugin.name,
					"↑ Update available",
					fmt.tprintf("%s → %s", local_short, remote_short),
				},
			)
			update_count += 1
		} else {
			table_add_row(&table, []string{plugin.name, "✓ Up to date", local_short})
		}

		delete(remote_commit) // Free per-iteration — not deferred (see note above)
	}

	// No enabled plugins to check
	if check_count == 0 {
		print_info("No enabled plugins to check")
		fmt.println()
		print_info("Enable a plugin with: wayu plugin enable <name>")
		return
	}

	output := table_render(table, get_cli_terminal_width())
	defer delete(output)
	fmt.print(output)
	print_list_footer(
		count_noun(check_count, "plugin checked", "plugins checked"),
		count_noun(update_count, "update available", "updates available") if \
			update_count > 0 else \
			"",
		fmt.tprintf("%d failed", failed_count) if failed_count > 0 else "",
	)
	fmt.println()

	// Save updated metadata (last_checked timestamps)
	if !wayu.dry_run {
		config_lock_acquire_or_exit()
		defer config_lock_release()

		if err := plugin_config_save(&config); err != "" {
			print_error_simple("%s", err)
			wayu_exit(EXIT_IOERR)
		}
	} else {
		print_info("[DRY RUN] Would save updated metadata")
	}

	// Display summary
	if update_count > 0 {
		help_examples(
			"Updates available",
			{
				{"Update specific plugin", "wayu plugin update <name>"},
				{"Update all plugins", "wayu plugin update --all"},
			},
		)
	}

	// Never print the all-clear when some plugins could not be checked:
	// scripts rely on the exit code to tell "up to date" from "offline".
	if failed_count > 0 {
		fmt.println()
		print_error_simple("%d plugin(s) could not be checked", failed_count)
		wayu_exit(EXIT_IOERR)
	}

	if update_count == 0 {
		print_success("All plugins are up to date!")
	}
}

// For a plugin pinned to a commit, report (temp string) when its checkout
// is not on that commit; "" when it is, or when it is not commit-pinned.
plugin_pinned_commit_problem :: proc(plugin: ^PluginMetadata) -> string {
	if plugin.git.ref_type != .Commit {
		return ""
	}
	want := len(plugin.git.pinned_ref) > 0 ? plugin.git.pinned_ref : plugin.git.commit
	if len(want) == 0 || len(plugin.installed_path) == 0 {
		return ""
	}
	head, ok := git_value(plugin.installed_path, "rev-parse", "HEAD")
	defer delete(head)
	if !ok {
		return fmt.tprintf(
			"Cannot read the checkout of pinned plugin at %s",
			plugin.installed_path,
		)
	}
	if !git_commits_match(head, want) {
		return fmt.tprintf(
			"Checkout is at %s but the plugin is pinned to %s",
			head[:min(12, len(head))],
			want,
		)
	}
	return ""
}

// What updating one plugin checkout did.
PluginUpdateStatus :: enum {
	Failed,
	Up_To_Date, // fetched; the checkout was already at the remote's commit
	Updated, // the checkout moved to a new commit
}

// Update one plugin checkout and refresh its metadata, without printing or
// exiting. old_commit (the commit
// before) and err (git's stderr on failure) are owned by the caller.
// reset: upstream rewrote history and the checkout was reset to the remote.
// Not called in dry-run.
plugin_update_core :: proc(
	plugin: ^PluginMetadata,
) -> (
	status: PluginUpdateStatus,
	reset: bool,
	old_commit: string,
	err: string,
) {
	old_commit = strings.clone(plugin.git.commit)
	result, err_text := git_update(plugin.installed_path, plugin.git.branch)
	if result == .Failed {
		return .Failed, false, old_commit, err_text
	}
	delete(err_text)
	if !plugin_refresh_git_metadata(plugin) {
		return .Failed, false, old_commit, strings.clone("cannot read updated Git metadata")
	}


	if git_commits_match(old_commit, plugin.git.commit) {
		return .Up_To_Date, false, old_commit, ""
	}
	return .Updated, result == .Reset, old_commit, ""
}

// Back up plugins.json (pruned to BACKUP_KEEP_COUNT like every other
// file, OKAMI-330), then write `config`. No backup, no write. Never prints
// its own error or exits: returns "" on success, else the reason (static).
plugin_config_save :: proc(config: ^PluginConfigJSON) -> string {
	config_file := get_plugins_json_config_file()
	defer delete(config_file)
	if !create_backup_cli(config_file) {
		return "Could not back up plugins.json; nothing was written"
	}
	if !write_plugin_config_json(config) {
		return "Failed to write plugins.json"
	}
	return ""
}

// A plugin `plugin update` could not update and git's stderr (temp).
PluginUpdateFailure :: struct {
	name: string,
	err:  string,
}

// Whether the plugin's recorded path is an existing directory (a symlink to
// one counts). An empty installed_path means "not installed".
plugin_has_checkout :: proc(plugin: ^PluginMetadata) -> bool {
	return plugin.installed_path != "" && os.is_dir(plugin.installed_path)
}

// Update one plugin checkout and refresh its metadata, adding its row
// (plugin, status, details) to `table`. A failure is also appended to
// `failures`, so git's stderr goes to stderr under the table. Not called in
// dry-run.
plugin_update_one :: proc(
	plugin: ^PluginMetadata,
	table: ^Table,
	failures: ^[dynamic]PluginUpdateFailure,
) -> PluginUpdateStatus {
	status, reset, old_commit, err_text := plugin_update_core(plugin)
	defer delete(old_commit)

	defer delete(err_text)

	if status == .Failed {
		table_add_row(table, []string{plugin.name, "✗ Failed", "git output below"})
		append(
			failures,
			PluginUpdateFailure {
				strings.clone(plugin.name, context.temp_allocator),
				strings.clone(err_text, context.temp_allocator),
			},
		)
		return .Failed
	}

	old_short := old_commit[:min(7, len(old_commit))]
	new_short := plugin.git.commit[:min(7, len(plugin.git.commit))]
	if status == .Up_To_Date {
		table_add_row(table, []string{plugin.name, "✓ Already up to date", new_short})
	} else if reset {
		table_add_row(
			table,
			[]string {
				plugin.name,
				"✓ Updated",
				fmt.tprintf(
					"%s → %s (upstream history was rewritten; reset to remote)",
					old_short,
					new_short,
				),
			},
		)
	} else {
		table_add_row(
			table,
			[]string{plugin.name, "✓ Updated", fmt.tprintf("%s → %s", old_short, new_short)},
		)
	}

	return status
}

// The update table, then each failure's warning and git output on stderr.
@(private = "file")
plugin_update_report :: proc(table: Table, failures: []PluginUpdateFailure) {
	if len(table.rows) > 0 {
		output := table_render(table, get_cli_terminal_width())
		defer delete(output)

		fmt.print(output)
	}

	for f in failures {
		print_warning("Failed to update %s", f.name)
		for line in strings.split_lines(f.err, context.temp_allocator) {
			if len(strings.trim_space(line)) > 0 {
				fmt.eprintfln("   %s", line)
			}
		}
	}
}

// Handle plugin update command - update plugins
// Supports both single plugin and --all flag
// CLI-only command (no interactive mode)
handle_plugin_update :: proc(args: []string) {
	// Require explicit argument (plugin name or --all)
	if len(args) == 0 {
		print_error("Missing required argument: plugin name or --all")
		help_usage("wayu plugin update <name>", "wayu plugin update --all")
		help_examples(
			"Examples",
			{
				{"Update specific plugin", "wayu plugin update zsh-autosuggestions"},
				{"Update all plugins", "wayu plugin update --all"},
			},
		)
		wayu_exit(EXIT_USAGE)
	}

	update_all := args[0] == "--all" || args[0] == "-a"

	lock := plugin_lock()
	defer {
		if lock != nil do os.close(lock)
	}


	// Read plugin configuration
	config, ok := read_plugin_config_json()
	if !ok {
		wayu_exit(EXIT_CONFIG)
	}
	defer cleanup_plugin_config_json(&config)

	// Handle empty plugin list (a named update falls through to the miss report)
	if len(config.plugins) == 0 && update_all {
		print_info("No plugins installed")
		fmt.println()
		fmt.println(" Run 'wayu plugin add <name>' to install a plugin")
		return
	}

	// Exact name only; a miss exits before anything is printed on stdout.
	plugin_ptr: ^PluginMetadata
	if !update_all {
		plugin_ptr = find_plugin_or_exit(&config, args[0])
		// A pinned plugin is never updated, so it is reported as pinned below.
		pinned, _ := plugin_pinned_ref(plugin_ptr)
		if !pinned && !plugin_has_checkout(plugin_ptr) {
			print_error_simple(
				"Plugin '%s' has no checkout; run: wayu plugin restore",
				plugin_ptr.name,
			)
			wayu_exit(EXIT_NOINPUT)
		}
	}

	// Display header
	if update_all {
		print_header("Updating All Plugins")
	} else {
		print_header("Updating Plugin")
	}
	fmt.println()

	// Only checkouts that moved count as updated (OKAMI-342).
	updated_count := 0
	current_count := 0
	failed_count := 0

	// One row per plugin: name, status, details.
	table := new_table([]string{"🧩 Plugin", "Status", "Details"})
	defer table_destroy(&table)

	failures := make([dynamic]PluginUpdateFailure, context.temp_allocator)

	// Update specific plugin
	if !update_all {
		if pinned, ref := plugin_pinned_ref(plugin_ptr); pinned {
			print_info("Plugin '%s' is pinned to %s — not updating", plugin_ptr.name, ref)
			fmt.println(" Unpin it in plugins.json to follow a branch again")
			return
		}

		if wayu.dry_run {
			print_info(
				"[DRY RUN] Would update %s (%s)",
				plugin_ptr.name,
				plugin_ptr.installed_path,
			)
			return
		}

		status := plugin_update_one(plugin_ptr, &table, &failures)
		plugin_update_report(table, failures[:])
		switch status {
		case .Failed:
			print_error_simple("Failed to update plugin '%s'", plugin_ptr.name)
			wayu_exit(EXIT_IOERR)
		case .Up_To_Date:
			current_count = 1
		case .Updated:
			updated_count = 1
		}
	} else {
		would_update := 0

		// Update all plugins
		for &plugin in config.plugins {
			// Skip disabled plugins
			if !plugin.enabled {
				continue
			}

			if pinned, ref := plugin_pinned_ref(&plugin); pinned {
				table_add_row(
					&table,
					[]string{plugin.name, "⚓ Pinned", fmt.tprintf("%s (skipped)", ref)},
				)
				continue
			}

			if !plugin_has_checkout(&plugin) {
				table_add_row(
					&table,
					[]string{plugin.name, "✗ Failed", "no checkout; run: wayu plugin restore"},
				)
				failed_count += 1
				continue
			}

			if wayu.dry_run {
				table_add_row(&table, []string{plugin.name, "Would update", "dry run"})
				would_update += 1
				continue
			}

			switch plugin_update_one(&plugin, &table, &failures) {
			case .Failed:
				failed_count += 1
			case .Up_To_Date:
				current_count += 1
			case .Updated:
				updated_count += 1
			}
		}

		plugin_update_report(table, failures[:])
		if wayu.dry_run {
			fmt.println()
			print_info("[DRY RUN] Would update %d plugin(s); nothing was changed", would_update)
			if failed_count > 0 {
				print_error_simple("%d plugin(s) cannot be updated", failed_count)
				wayu_exit(EXIT_IOERR)
			}

			return
		}
	}

	fmt.println()

	// Serialize registry publication and the loader refresh together.
	config_lock_acquire_or_exit()
	defer config_lock_release()

	if err := plugin_config_save(&config); err != "" {
		print_error_simple("%s", err)
		wayu_exit(EXIT_IOERR)
	}

	// Summary
	if updated_count == 0 {
		print_info("No plugins updated")
	} else if updated_count == 1 {
		print_success("1 plugin updated")
	} else {
		print_success("%d plugins updated", updated_count)
	}
	if current_count > 0 {
		print_info("%d already up to date", current_count)
	}

	// Regenerate plugins loader file for current shell
	if !wayu.dry_run {
		if !generate_plugins_files_all() {
			print_error_simple("Failed to regenerate plugins loader")
			wayu_exit(EXIT_IOERR)
		}
	}

	fmt.println()
	print_info("Restart your shell or run 'source ~/.%src' to reload plugins", wayu.shell_ext)

	if failed_count > 0 {
		print_error_simple("%d plugin(s) failed to update", failed_count)
		wayu_exit(EXIT_IOERR)
	}
}

// Report whether a plugin is pinned to a tag/commit (or sits on a detached
// HEAD). Pinned plugins must not be pulled: pull fails on a detached HEAD
// and would silently move a checkout the user pinned on purpose.
plugin_pinned_ref :: proc(plugin: ^PluginMetadata) -> (pinned: bool, ref: string) {
	if len(plugin.git.pinned_ref) > 0 {
		return true, plugin.git.pinned_ref
	}
	if plugin.git.ref_type == .Tag {
		return true, len(plugin.git.tag) > 0 ? plugin.git.tag : "tag"
	}
	if plugin.git.ref_type == .Commit {
		return true, len(plugin.git.commit) > 0 ? plugin.git.commit : "commit"
	}
	if plugin.git.branch == "HEAD" {
		return true, "detached HEAD"
	}
	return false, ""
}

// Keep following the configured branch even when the checkout is still
// detached after unpinning a commit in plugins.json.
plugin_refresh_git_metadata :: proc(plugin: ^PluginMetadata) -> bool {
	commit, ok := git_value(plugin.installed_path, "rev-parse", "HEAD")
	if !ok || !is_valid_commit_sha(commit) {
		delete(commit)
		return false
	}

	delete(plugin.git.commit)
	delete(plugin.git.last_checked)
	delete(plugin.git.remote_commit)
	plugin.git.commit = commit
	plugin.git.last_checked = get_iso8601_timestamp()
	plugin.git.remote_commit = strings.clone(commit)
	return true
}

// Shared implementation for enable/disable plugin commands
// Sets enabled state in plugins.json and regenerates shell loader
// Idempotent: Setting a plugin to its current state returns EXIT_SUCCESS
// Per-direction verb forms used by the user-facing messaging in
// handle_plugin_set_enabled. Groups the five conjugations of enable/disable
// into a single struct so the proc body doesn't fan out across ten if-else
// ternaries. See thoughts/code_review_2026-04-24.md N7.
PluginVerbForms :: struct {
	word:   string, // "enable" (imperative / flag name)
	Word:   string, // "Enable" (sentence-start)
	ing:    string, // "Enabling"
	past:   string, // "enabled"
	header: string, // "Enabling Plugin" (used as section header)
}

PLUGIN_VERBS := [2]PluginVerbForms {
	{"disable", "Disable", "Disabling", "disabled", "Disabling Plugin"},
	{"enable", "Enable", "Enabling", "enabled", "Enabling Plugin"},
}

handle_plugin_set_enabled :: proc(args: []string, enable: bool) {
	v := PLUGIN_VERBS[enable ? 1 : 0]
	action_word := v.word
	action_past := v.past
	header_text := v.header

	// 1. Validate arguments
	if len(args) == 0 {
		print_error("Missing required argument: plugin name")
		help_usage(fmt.tprintf("wayu plugin %s <name>", action_word))
		help_examples(
			"Example",
			{{"", fmt.tprintf("wayu plugin %s zsh-autosuggestions", action_word)}},
		)
		wayu_exit(EXIT_USAGE)
	}

	plugin_name := args[0]

	// Every branch exits the process, releasing both locks.
	_ = plugin_lock()
	config_lock_acquire_or_exit()

	// 2. Read plugin configuration
	config, ok := read_plugin_config_json()
	if !ok {
		wayu_exit(EXIT_CONFIG)
	}

	// 3. Find plugin by exact name (miss: suggestions on stderr, exit 65)
	plugin_ptr := find_plugin_or_exit(&config, plugin_name)

	// Messages use the canonical name (the arg may have matched display_name).
	// Cloned because config is freed before the final messages (proc always exits).
	plugin_name = strings.clone(plugin_ptr.name)

	// 4. Check if already in target state (idempotent operation)
	if plugin_ptr.enabled == enable {
		cleanup_plugin_config_json(&config)
		print_info("Plugin '%s' is already %s", plugin_name, action_past)
		wayu_exit(EXIT_SUCCESS) // NOT an error - idempotent
	}

	// Display header
	print_header(header_text)
	fmt.println()

	// 5. Set plugin enabled state
	plugin_ptr.enabled = enable

	// 6. Back up (pruned; never in dry-run), then write the configuration
	if !wayu.dry_run {
		if err := plugin_config_save(&config); err != "" {
			cleanup_plugin_config_json(&config)
			print_error_simple("%s", err)
			wayu_exit(EXIT_IOERR)
		}
	} else {
		print_info("[DRY RUN] Would save updated configuration")
	}

	// 7. Regenerate shell loader
	if !wayu.dry_run {
		if !generate_plugins_files_all() {
			cleanup_plugin_config_json(&config)
			print_error_simple("Failed to regenerate plugins loader")
			wayu_exit(EXIT_IOERR)
		}
	} else {
		print_info("[DRY RUN] Would regenerate shell loader")
	}

	// 8. Success
	cleanup_plugin_config_json(&config)
	print_success("Plugin '%s' %s successfully", plugin_name, action_past)
	fmt.println()

	if enable {
		fmt.println(" The plugin will be loaded in new shell sessions.")
	} else {
		fmt.println(" The plugin will not be loaded in new shell sessions.")
	}

	fmt.printfln(" Restart your shell or run 'source ~/.%src' to apply changes.", wayu.shell_ext)

	if !enable {
		fmt.println()
		fmt.printfln(" %sTo re-enable:%s wayu plugin enable %s", get_muted(), RESET, plugin_name)
	} else if !wayu.dry_run {
		warn_plugin_conflicts(plugin_name)
	}

	wayu_exit(EXIT_SUCCESS)
}

// Handle plugin enable command - enable a disabled plugin
// Sets enabled: true in plugins.json and regenerates shell loader
// CLI-only command (no interactive mode)
// Idempotent: Enabling an already-enabled plugin returns EXIT_SUCCESS
handle_plugin_enable :: proc(args: []string) {
	handle_plugin_set_enabled(args, true)
}

// Handle plugin disable command - disable an enabled plugin
// Sets enabled: false in plugins.json and regenerates shell loader
// CLI-only command (no interactive mode)
// Plugin remains installed, only prevents loading on shell startup
// Idempotent: Disabling an already-disabled plugin returns EXIT_SUCCESS
handle_plugin_disable :: proc(args: []string) {
	handle_plugin_set_enabled(args, false)
}

// Handle plugin priority command - set plugin load priority
// Lower priority numbers load first (default: 100)
// CLI-only command (no interactive mode)
handle_plugin_priority :: proc(args: []string) {
	// 1. Validate arguments
	if len(args) < 2 {
		print_error("Missing required arguments: plugin name and priority")
		help_usage("wayu plugin priority <name> <number>")
		help_description("Lower numbers load first (default: 100).")
		help_examples("Example", {{"", "wayu plugin priority zsh-autosuggestions 50"}})
		wayu_exit(EXIT_USAGE)
	}

	plugin_name := args[0]
	priority_str := args[1]

	// 2. Parse priority number
	priority, ok := strconv.parse_int(priority_str)
	if !ok {
		print_error_simple("Invalid priority number '%s'", priority_str)
		fmt.println()
		fmt.println(" Priority must be a valid integer")
		wayu_exit(EXIT_USAGE)
	}

	lock := plugin_lock()
	defer {
		if lock != nil do os.close(lock)
	}

	config_lock_acquire_or_exit()
	defer config_lock_release()


	// 3. Read config
	config, read_ok := read_plugin_config_json()
	if !read_ok {
		wayu_exit(EXIT_CONFIG)
	}
	defer cleanup_plugin_config_json(&config)

	// 4. Find plugin by exact name (miss: suggestions on stderr, exit 65).
	// Messages use the canonical name (the arg may have matched display_name).
	plugin := find_plugin_or_exit(&config, plugin_name)
	plugin_name = plugin.name

	if wayu.dry_run {
		print_info(
			"[DRY RUN] Would set priority of '%s' to %d (current: %d)",
			plugin_name,
			priority,
			plugin.priority,
		)
		return
	}

	// Display header
	print_header("Setting Plugin Priority")
	fmt.println()

	old_priority := plugin.priority
	plugin.priority = priority

	// 5. Back up (pruned), then save config
	if err := plugin_config_save(&config); err != "" {
		print_error_simple("%s", err)
		wayu_exit(EXIT_IOERR)
	}

	// 7. Regenerate loader (load order changed)
	if !generate_plugins_files_all() {
		print_error_simple("Failed to regenerate plugin loader")
		wayu_exit(EXIT_IOERR)
	}

	// 8. Success
	print_success("Updated priority for '%s': %d → %d", plugin_name, old_priority, priority)
	fmt.println()
	fmt.println(" Restart your shell for changes to take effect")
}

// Command handlers

// Handle plugin add command
handle_plugin_add :: proc(args: []string) {
	if len(args) == 0 {
		print_error_simple("Plugin name or URL required")
		print_plugin_add_help()
		wayu_exit(EXIT_USAGE)
	}
	if args[0] == "--help" || args[0] == "-h" || args[0] == "help" {
		print_plugin_add_help()
		return
	}

	// "<name-or-url>@<sha>" pins the plugin to that commit.
	name_or_url, pin_commit := split_plugin_commit_pin(args[0])

	// --use GLOB / --use=GLOB (repeatable): the files to load, matched at
	// the repository root, instead of auto-detection.
	adopt := false
	use_globs := make([dynamic]string, context.temp_allocator)
	for i := 1; i < len(args); i += 1 {
		arg := args[i]
		glob: string
		if arg == "--adopt" {
			adopt = true
			continue
		}

		if strings.has_prefix(arg, "--use=") {
			glob = arg[len("--use="):]
		} else if arg == "--use" {
			if i + 1 >= len(args) {
				print_error_simple("--use requires a file name or glob (e.g. --use '*.zsh')")
				wayu_exit(EXIT_USAGE)
			}
			i += 1
			glob = args[i]
		} else {
			print_error_simple("Unexpected argument '%s'", arg)
			print_plugin_add_help()
			wayu_exit(EXIT_USAGE)
		}
		if !is_valid_use_glob(glob) {
			print_error_simple(
				"Invalid --use value '%s': give a file name or glob at the repository root (no '/')",
				glob,
			)
			wayu_exit(EXIT_USAGE)
		}
		append(&use_globs, glob)
	}
	from_url := is_valid_git_url(name_or_url)

	// Plugin code is sourced into every shell: never fetch it in plaintext.
	if is_insecure_git_url(name_or_url) {
		print_error_simple("Refusing insecure plugin URL '%s'", name_or_url)
		fmt.println(
			" Plaintext http:// and git:// can be tampered with in transit; use https:// or ssh instead.",
		)
		wayu_exit(EXIT_DATAERR)
	}

	// Resolve plugin (all fields of `info` are owned)
	info, resolved := resolve_plugin(name_or_url)
	if !resolved {
		if is_valid_git_url(name_or_url) {
			print_error_simple("Cannot derive a valid plugin name from URL '%s'", name_or_url)
		} else {
			print_error_simple("Unknown plugin '%s'", name_or_url)
			fmt.println("\n Run 'wayu plugin search' to see available plugins")
		}
		wayu_exit(EXIT_DATAERR)
	}
	defer plugin_info_destroy(&info)

	// Already installed (exact match — fuzzy would treat e.g. "git" as
	// installed whenever "forgit" is): nothing to do, no hook.
	plugin_add_exit_if_installed :: proc(config: ^PluginConfigJSON, name, url: string) {
		if plugin, found := find_plugin_json(config, name); found {
			if plugin.url != url {
				print_error_simple("Plugin name '%s' is already registered for another URL", name)
				wayu_exit(EXIT_DATAERR)
			}

			if !os.exists(plugin.installed_path) {
				print_error_simple("Plugin '%s' has no checkout; run: wayu plugin restore", name)
				wayu_exit(EXIT_NOINPUT)
			}
			print_warning("Plugin '%s' is already installed", name)
			wayu_exit(EXIT_SUCCESS)
		}
	}

	// The pre-hook runs before the config lock is taken and the post-hook
	// after it is released, so a hook can run wayu (OKAMI-299).
	{
		preview, preview_ok := read_plugin_config_json()
		if !preview_ok {
			wayu_exit(EXIT_CONFIG)
		}

		plugin_add_exit_if_installed(&preview, info.name, info.url)
		cleanup_plugin_config_json(&preview)
	}
	if !wayu.dry_run {
		hook_pre_plugin_install(info.name)
	}

	lock := plugin_lock()
	defer {
		if lock != nil do os.close(lock)
	}


	// Read current config
	config, ok := read_plugin_config_json()
	if !ok {
		print_error_simple("Failed to read plugin configuration")
		wayu_exit(EXIT_CONFIG)
	}
	defer cleanup_plugin_config_json(&config)
	plugin_add_exit_if_installed(&config, info.name, info.url)

	print_header("Installing Plugin")
	rows := make([dynamic]Help_Row, context.temp_allocator)
	append(&rows, Help_Row{"Name", "", info.name}, Help_Row{"URL", "", term_safe(info.url)})
	if !from_url {
		append(&rows, Help_Row{"Shell", "", shell_compat_to_string(info.shell)})
	}

	if pin_commit != "" {
		append(&rows, Help_Row{"Pinned commit", "", pin_commit})
	}

	if len(use_globs) > 0 {
		append(
			&rows,
			Help_Row{"Load", "", strings.join(use_globs[:], " ", context.temp_allocator)},
		)
	}

	value_panel("Plugin", rows[:])
	fmt.println()

	// Create plugins directory if it doesn't exist
	plugins_dir := get_plugins_dir()
	defer delete(plugins_dir)

	if !wayu.dry_run {
		if created, problem := private_dir_ensure(plugins_dir); !created {
			print_error_simple("%s", problem)
			wayu_exit(EXIT_CANTCREAT)
		}
	}

	// Clone repository
	plugin_path := fmt.aprintf("%s/%s", plugins_dir, info.name)
	defer delete(plugin_path)

	// Only explicit adoption can load an existing checkout. Never replace,
	// remove or switch branches in a checkout supplied by the user.
	_, stat_err := os.lstat(plugin_path, context.temp_allocator)
	existed_before := stat_err == nil
	if stat_err != nil && stat_err != os.General_Error.Not_Exist {
		print_error_simple("Cannot inspect %s", plugin_path)
		wayu_exit(EXIT_IOERR)
	}

	if adopt {
		if !existed_before {
			print_error_simple("No checkout to adopt at %s", plugin_path)
			wayu_exit(EXIT_NOINPUT)
		}

		if problem := plugin_owner_problem(plugin_path); problem != "" {
			print_error_simple("%s", problem)
			wayu_exit(EXIT_CONFIG)
		}

		if is_symlink(plugin_path) || !os.is_dir(fmt.tprintf("%s/.git", plugin_path)) {
			print_error_simple("Adoption needs a real Git checkout at %s", plugin_path)
			wayu_exit(EXIT_CONFIG)
		}

		origin, read_origin := git_value(
			plugin_path,
			"config",
			"--local",
			"--get",
			"remote.origin.url",
		)
		defer delete(origin)

		if !read_origin || origin != info.url {
			print_error_simple("Cannot adopt '%s': origin must match the requested URL", info.name)
			wayu_exit(EXIT_CONFIG)
		}

		print_info("Using existing checkout %s", plugin_path)
	} else {
		if existed_before {
			print_error_simple(
				"Checkout already exists at %s. Review its files and use --adopt to register it.",
				plugin_path,
			)
			wayu_exit(EXIT_DATAERR)
		}

		success: bool
		clone_err: string
		if pin_commit != "" {
			success, clone_err = git_clone_at_commit(info.url, plugin_path, pin_commit)
		} else {
			success, clone_err = git_clone(info.url, plugin_path)
		}
		defer delete(clone_err)

		if !success {
			remove_cloned_plugin_dir(plugin_path, plugins_dir)
			print_error_simple("Failed to clone plugin repository")
			if len(clone_err) > 0 {
				fmt.eprintln(clone_err)
			}

			wayu_exit(EXIT_IOERR)
		}

		if !wayu.dry_run {
			print_success("Cloned plugin repository")
		}
	}

	if wayu.dry_run && !adopt {
		print_info(
			"[DRY RUN] Would add '%s' to plugins.json and regenerate the plugin loader",
			info.name,
		)
		return
	}

	if !wayu.dry_run {
		if private, problem := private_dir_ensure(plugin_path); !private {
			if !existed_before {
				remove_cloned_plugin_dir(plugin_path, plugins_dir)
			}

			print_error_simple("%s", problem)
			wayu_exit(EXIT_IOERR)
		}
	}

	{
		// Refuse a plugin that would load nothing: the loader would only
		// emit a comment while the install claimed success.
		loadable := plugin_loadable_shells(info.name, plugin_path, use_globs[:])
		loads := false
		if from_url {
			// Custom URL: record the shells it actually has files for, so a
			// fish-only repo added from zsh (or vice versa) loads where it can.
			compat, any_shell := shell_compat_from_loadable(loadable)
			if any_shell {
				info.shell = compat
				loads = true
			}
			print_info("Shell: %s (detected)", shell_compat_to_string(info.shell))
		} else {
			loads = plugin_compat_loads_any(info.shell, loadable)
		}
		if !loads {
			if !existed_before {
				remove_cloned_plugin_dir(plugin_path, plugins_dir)
			}
			print_plugin_nothing_to_load(info, use_globs[:])
			wayu_exit(EXIT_DATAERR)
		}
	}

	git_info, read_git := get_git_info(plugin_path)
	if !read_git {
		if !existed_before {
			remove_cloned_plugin_dir(plugin_path, plugins_dir)
		}

		print_error_simple("Cannot read plugin branch and commit")
		wayu_exit(EXIT_IOERR)
	}

	if pin_commit != "" {
		if !strings.has_prefix(
			git_info.commit,
			strings.to_lower(pin_commit, context.temp_allocator),
		) {
			print_error_simple("The checkout is not at the requested commit")
			wayu_exit(EXIT_DATAERR)
		}

		git_info.ref_type = .Commit
		git_info.pinned_ref = strings.clone(git_info.commit)
	}

	new_plugin := PluginMetadata {
		name           = strings.clone(info.name),
		display_name   = strings.clone(info.name),
		url            = strings.clone(info.url),
		source_type    = .GitHub, // Default source
		enabled        = true,
		shell          = info.shell,
		installed_path = strings.clone(plugin_path),
		use            = make([dynamic]string), // Empty = auto-detect (filled below)
		template       = .Source, // Default loading template
		git            = git_info,
		dependencies   = make([dynamic]string), // Phase 4: Initialize empty
		priority       = 100, // Phase 5: Default priority
		conflicts      = ConflictInfo{}, // Phase 6: No conflicts yet
	}

	for glob in use_globs {
		append(&new_plugin.use, strings.clone(glob))
	}

	append(&config.plugins, new_plugin)

	// Phase 4: Validate no circular dependencies before writing config
	if !validate_no_circular_dependencies(&config) {
		if !existed_before {
			remove_cloned_plugin_dir(plugin_path, plugins_dir)
		}
		wayu_exit(EXIT_DATAERR)
	}

	if wayu.dry_run {
		print_info(
			"[DRY RUN] Would add '%s' to plugins.json and regenerate the plugin loader",
			info.name,
		)
		return
	}

	if !config_lock_acquire() {
		if !existed_before {
			remove_cloned_plugin_dir(plugin_path, plugins_dir)
		}

		wayu_exit(EXIT_IOERR)
	}

	// Back up (pruned), then write config
	if err := plugin_config_save(&config); err != "" {
		if !existed_before {
			remove_cloned_plugin_dir(plugin_path, plugins_dir)
		}
		print_error_simple("%s", err)
		wayu_exit(EXIT_IOERR)
	}

	// Generate plugins file for current shell
	if !generate_plugins_files_all() {
		// Roll back: drop the new entry, rewrite config, remove the clone.
		last := pop(&config.plugins)
		cleanup_plugin_metadata(&last)
		rolled_back := write_plugin_config_json(&config)
		if !existed_before {
			remove_cloned_plugin_dir(plugin_path, plugins_dir)
		}

		if !rolled_back {
			print_error_simple("Failed to generate plugins loader")
			print_error_simple(
				"Rollback failed: plugins.json still lists %s; run 'wayu plugin rm %s --yes'",
				info.name,
				info.name,
			)
			wayu_exit(EXIT_IOERR)
		}

		generate_plugins_files_all()
		print_error_simple("Failed to generate plugins loader")
		wayu_exit(EXIT_IOERR)
	}

	print_success("Plugin '%s' installed successfully", info.name)
	fmt.println()
	print_info("Restart your shell or run 'source ~/.%src' to load the plugin", wayu.shell_ext)
	warn_plugin_conflicts(info.name)

	config_lock_release()
	os.close(lock)
	lock = nil
	hook_post_plugin_install(info.name)
}

// Remove a plugin directory, but only if it lies strictly inside the plugins
// root. Guards against wiping the root itself (empty/"." names from legacy
// configs) or anything outside it (hand-edited installed_path).
// Returns false when removal was refused or failed.
remove_cloned_plugin_dir :: proc(plugin_path: string, plugins_dir: string) -> bool {
	if wayu.dry_run {
		return true
	}
	#partial switch remove_plugin_dir_safely(plugin_path, plugins_dir) {
	case .Removed, .Missing:
		return true
	}
	return false
}

// Emit the plugin list as structured JSON. Shape:
//   { "plugins": [ {"name": ..., "enabled": bool, "priority": N,
//                   "shell": "zsh|bash|both|fish|any", "url": ...,
//                   "commit": ..., "installed_path": ...,
//                   "conflicts": [{"kind": "function|alias|env",
//                                  "name": ..., "with": ...}]}, ... ],
//     "count": N, "enabled": M }
// "with" is another plugin or "entries.json" (OKAMI-276).
print_plugins_json :: proc(config: ^PluginConfigJSON) {
	enabled_count := 0
	for plugin in config.plugins {
		if plugin.enabled {
			enabled_count += 1
		}
	}
	conflicts := collect_plugin_conflicts(config)

	fmt.println("{")
	fmt.println(`  "plugins": [`)
	for plugin, i in config.plugins {
		print_plugin_json_row(
			i,
			plugin.name,
			plugin.enabled,
			plugin.priority,
			shell_compat_to_string(plugin.shell),
			plugin.url,
			plugin.git.commit,
			plugin.installed_path,
			conflicts[:],
		)
	}
	print_plugins_json_tail(len(config.plugins), enabled_count)
}

// One element of the "plugins" array. Every string is JSON-escaped so a
// quote/backslash/control char in a URL or path can't break the document
// (OKAMI-239).
@(private = "file")
print_plugin_json_row :: proc(
	index: int,
	name: string,
	enabled: bool,
	priority: int,
	shell, url, commit, installed_path: string,
	conflicts: []PluginConflict = {},
) {
	if index > 0 {
		fmt.println(",")
	}
	name_j := json_escape(name); defer delete(name_j)
	shell_j := json_escape(shell); defer delete(shell_j)
	url_j := json_escape(url); defer delete(url_j)
	commit_j := json_escape(commit); defer delete(commit_j)
	path_j := json_escape(installed_path); defer delete(path_j)
	// `{` is a struct-verb opener in Odin's fmt — emit via %c.
	fmt.printf(
		"    %c\"name\": \"%s\", \"enabled\": %s, \"priority\": %d, \"shell\": \"%s\", \"url\": \"%s\", \"commit\": \"%s\", \"installed_path\": \"%s\", \"conflicts\": [",
		'{',
		name_j,
		enabled ? "true" : "false",
		priority,
		shell_j,
		url_j,
		commit_j,
		path_j,
	)
	n := 0
	for c in conflicts {
		other := ""
		if c.plugin == name {
			other = c.other
		} else if c.other == name {
			other = c.plugin
		} else {
			continue
		}
		cname_j := json_escape(c.name); defer delete(cname_j)
		with_j := json_escape(other); defer delete(with_j)
		fmt.printf(
			"%s%c\"kind\": \"%s\", \"name\": \"%s\", \"with\": \"%s\"%c",
			n > 0 ? ", " : "",
			'{',
			c.kind,
			cname_j,
			with_j,
			'}',
		)
		n += 1
	}
	fmt.printf("]%c", '}')
}

@(private = "file")
print_plugins_json_tail :: proc(count, enabled_count: int) {
	if count > 0 {
		fmt.println()
	}
	fmt.println("  ],")
	fmt.printfln("  \"count\": %d,", count)
	fmt.printfln("  \"enabled\": %d", enabled_count)
	fmt.println("}")
}

// Handle plugin list command
handle_plugin_list :: proc(args: []string) {
	// Read from JSON5 config
	config, ok := read_plugin_config_json()
	if !ok {
		wayu_exit(EXIT_CONFIG)
	}
	defer cleanup_plugin_config_json(&config)

	if wayu.json_output {
		print_plugins_json(&config)
		return
	}

	if len(config.plugins) == 0 {
		if !wayu.plain_output {
			print_info("No plugins installed")
			fmt.println("\n Run 'wayu plugin add <name>' to install a plugin")
		}
		return
	}

	table := new_table([]string{"🧩 Name", "Status", "Priority", "Shell", "URL"})
	defer table_destroy(&table)

	enabled_count := 0
	for plugin in config.plugins {
		if plugin.enabled {
			enabled_count += 1
		}

		// The table fits the terminal by shortening its widest column (the URL).
		status := "enabled" if plugin.enabled else "disabled"
		if !wayu.plain_output {
			status = "✓ enabled" if plugin.enabled else "○ disabled"
		}

		row := []string {
			plugin.name,
			status,
			fmt.tprintf("%d", plugin.priority),
			shell_compat_to_string(plugin.shell),
			plugin.url,
		}
		table_add_row(&table, row)
	}

	output := table_render(table, get_cli_terminal_width())
	defer delete(output)
	fmt.print(output)
	print_list_footer(
		count_noun(len(config.plugins), "plugin", "plugins"),
		fmt.tprintf("%d enabled", enabled_count),
	)

	// Conflicts between enabled plugins / with wayu.toml (OKAMI-276).
	conflicts := collect_plugin_conflicts(&config)
	if len(conflicts) > 0 {
		fmt.println()
		print_warning("%d conflict(s); the definition loaded last wins:", len(conflicts))
		print_plugin_conflicts(conflicts[:])
	}
}

// Handle plugin remove command
handle_plugin_remove :: proc(args: []string) {
	lock := plugin_lock()
	defer {
		if lock != nil do os.close(lock)
	}

	config_lock_acquire_or_exit()
	defer config_lock_release()


	// Read plugin configuration
	config, ok := read_plugin_config_json()
	if !ok {
		print_error_simple("Failed to read plugin configuration")
		wayu_exit(EXIT_CONFIG)
	}
	defer cleanup_plugin_config_json(&config)

	// A named rm on an empty list falls through to the miss report (exit 65).
	if len(config.plugins) == 0 && len(args) == 0 {
		print_info("No plugins installed")
		return
	}

	// Require explicit plugin name (no interactive selection in CLI)
	if len(args) == 0 {
		print_error("Missing required argument: plugin name")
		help_usage("wayu plugin rm <name>")
		help_examples("Example", {{"", "wayu plugin rm syntax-highlighting"}})
		wayu_exit(EXIT_USAGE)
	}

	arg_name := args[0]

	// Exact match only: removal is destructive, so a fuzzy guess must never
	// pick the target (miss: suggestions on stderr, exit 65).
	plugin_ptr := find_plugin_or_exit(&config, arg_name)

	// From here on use the canonical name (arg may have matched display_name).
	// Cloned: the config entry is freed before the final message.
	plugin_name := strings.clone(plugin_ptr.name)
	defer delete(plugin_name)

	// Phase 1: Check for --yes flag (required for all removals)
	if !wayu.yes_flag {
		print_error("This operation requires confirmation.")
		fmt.println()
		value_panel(
			"Plugin to remove",
			{
				{"Name", "", term_safe(plugin_name)},
				{"Path", "", term_safe(plugin_ptr.installed_path)},
			},
		)

		// Phase 2: Check if other plugins depend on this one
		dependents := check_plugin_dependents(plugin_name, &config)
		print_plugin_dependents(plugin_name, dependents)
		for dep in dependents {
			delete(dep)
		}

		delete(dependents)
		help_examples(
			"Confirm",
			{{"Add --yes to proceed", fmt.tprintf("wayu plugin rm %s --yes", plugin_name)}},
		)
		wayu_exit(EXIT_USAGE)
	}

	// Phase 3: Check for dependents (warning only since --yes was provided)
	dependents := check_plugin_dependents(plugin_name, &config)
	defer {
		for dep in dependents {
			delete(dep)
		}
		delete(dependents)
	}

	print_plugin_dependents(plugin_name, dependents)

	print_header("Removing Plugin")
	print_info("Name: %s", plugin_name)
	fmt.println()

	// The plugin directory is removed only when it is strictly inside the
	// plugins root (never the root itself, never outside it).
	plugins_dir := get_plugins_dir()
	defer delete(plugins_dir)

	installed_path := strings.clone(plugin_ptr.installed_path, context.temp_allocator)
	if len(installed_path) == 0 || !wayu.dry_run {
		// Nothing on disk to remove / done by plugin_remove_core below.
	} else if !is_path_inside_dir(installed_path, plugins_dir) {
		print_warning("Not deleting '%s': outside the plugins directory", installed_path)
	} else {
		if is_symlink(installed_path) {
			print_info("[DRY RUN] Would remove symlink (target kept): %s", installed_path)
		} else {
			print_info("[DRY RUN] Would remove directory: %s", installed_path)
		}
	}

	if wayu.dry_run {
		print_info(
			"[DRY RUN] Would remove '%s' from plugins.json and regenerate the plugin loader",
			plugin_name,
		)
		return
	}

	res := plugin_remove_core(&config, plugin_name)
	switch res.dir {
	case .Removed:
		if res.was_symlink {
			print_success("Removed plugin symlink (its target was left untouched)")
		} else {
			print_success("Removed plugin directory")
		}
	case .Missing:
	// Nothing on disk (or no path); just drop the config entry.
	case .Outside:
		print_warning("Not deleting '%s': outside the plugins directory", installed_path)
	case .Failed:
		print_warning(
			"Could not delete the plugin directory %s; remove it by hand",
			installed_path,
		)
	}

	if len(res.err) > 0 {
		print_error_simple("%s", res.err)
		wayu_exit(EXIT_IOERR)
	}
	print_success("Plugin '%s' removed successfully", plugin_name)
}

// The plugins that depend on `plugin_name`: warnings on stderr, the names in
// a panel. Nothing when there are none.
@(private = "file")
print_plugin_dependents :: proc(plugin_name: string, dependents: [dynamic]string) {
	if len(dependents) == 0 {
		return
	}

	print_warning("Warning: The following plugins depend on '%s':", plugin_name)
	names := make([]string, len(dependents), context.temp_allocator)
	for dep, i in dependents {
		names[i] = term_safe(dep)
	}

	help_notes("Dependents", names)
	print_warning("Removing this plugin may break these plugins.")
	fmt.println()
}

// What plugin_remove_core did. `err` (static/temp, "" on success) says why
// it stopped; `dir` what happened to the checkout.
PluginRemoveResult :: struct {
	dir:         PluginDirRemoval,
	was_symlink: bool,
	err:         string,
}

// Remove plugin `name` (exact) without printing or exiting: back up
// plugins.json first (no backup, nothing removed), drop the entry from
// `config`, write it and regenerate the loaders, then delete its checkout when
// it lies inside the plugins dir (a symlink is only unlinked). A failed write
// or regeneration leaves the checkout in place. The caller holds the config
// lock and handles --dry-run and confirmation.
plugin_remove_core :: proc(config: ^PluginConfigJSON, name: string) -> (res: PluginRemoveResult) {
	idx := -1
	for p, i in config.plugins {
		if p.name == name {
			idx = i
			break
		}
	}
	if idx < 0 {
		res.err = fmt.tprintf("Plugin not found: %s", name)
		return
	}

	config_file := get_plugins_json_config_file()
	defer delete(config_file)
	if !create_backup_cli(config_file) {
		res.err = "Could not back up plugins.json; nothing was removed"
		return
	}

	// Cloned: the entry it points into is freed below, and the checkout is
	// deleted only after plugins.json and the loaders no longer reference it.
	installed_path := strings.clone(config.plugins[idx].installed_path, context.temp_allocator)

	// config.plugins keeps ownership of the remaining entries; the removed
	// entry is freed here exactly once.
	cleanup_plugin_metadata(&config.plugins[idx])
	ordered_remove(&config.plugins, idx)

	if !write_plugin_config_json(config) {
		res.err = "Failed to write plugins.json; nothing was removed"
		return
	}

	if !generate_plugins_files_all() {
		// The old loaders may still source the checkout: keep it.
		res.err = "Failed to generate plugins loader"
		return
	}

	plugins_dir := get_plugins_dir()
	defer delete(plugins_dir)

	res.dir = .Missing
	if len(installed_path) > 0 {
		res.was_symlink = is_symlink(installed_path)
		// .Failed is not an error: the plugin is gone from the config and
		// the loaders; the caller warns about the leftover directory.
		res.dir = remove_plugin_dir_safely(installed_path, plugins_dir)
	}

	return
}

// Handle plugin get command - display plugin info and copy URL to clipboard
handle_plugin_get :: proc(args: []string) {
	if len(args) == 0 {
		print_error_simple("Plugin name required")
		help_usage("wayu plugin get <name>")
		wayu_exit(EXIT_USAGE)
	}

	plugin_name := args[0]

	// Read current config (JSON format)
	config, ok := read_plugin_config_json()
	if !ok {
		print_error_simple("Failed to read plugin configuration")
		wayu_exit(EXIT_CONFIG)
	}
	defer cleanup_plugin_config_json(&config)

	// Find plugin by exact name (miss: suggestions on stderr, exit 65)
	plugin_ptr := find_plugin_or_exit(&config, plugin_name)

	value_panel(
		"Plugin",
		{
			{"Name", "", term_safe(plugin_ptr.name)},
			{"URL", "", term_safe(plugin_ptr.url)},
			{"Status", "", plugin_ptr.enabled ? "✓ enabled" : "○ disabled"},
			{"Shell", "", shell_compat_to_string(plugin_ptr.shell)},
			{"Path", "", term_safe(plugin_ptr.installed_path)},
		},
	)
	fmt.println()

	// Copy URL to clipboard — write URL to stdin of clipboard command (no shell)
	if !wayu.dry_run {
		clipboard_ok := false
		when ODIN_OS == .Darwin {
			// macOS: pbcopy reads from stdin
			clipboard_ok = run_command_with_stdin([]string{"pbcopy"}, plugin_ptr.url)
		} else when ODIN_OS == .Linux {
			// Linux: try xclip first, fall back to xsel
			clipboard_ok = run_command_with_stdin(
				[]string{"xclip", "-selection", "clipboard"},
				plugin_ptr.url,
			)
			if !clipboard_ok {
				clipboard_ok = run_command_with_stdin(
					[]string{"xsel", "--clipboard", "--input"},
					plugin_ptr.url,
				)
			}
		} else when ODIN_OS == .Windows {
			// Windows: clip reads from stdin
			clipboard_ok = run_command_with_stdin([]string{"clip"}, plugin_ptr.url)
		}

		if clipboard_ok {
			print_success("URL copied to clipboard: %s", term_safe(plugin_ptr.url))
		} else {
			print_warning("Failed to copy URL to clipboard")
			print_info("URL: %s", term_safe(plugin_ptr.url))
		}
	} else {
		print_info("[DRY RUN] Would copy URL to clipboard: %s", term_safe(plugin_ptr.url))
	}
}

// Search the built-in popular plugins registry.
//
// Usage:
//   wayu plugin search                       – list all 55 entries
//   wayu plugin search <query>               – filter by name/key/description/category
//   wayu plugin search --category <cat>      – show only a specific category
//
// Recognized categories: syntax, completion, navigation, git, history,
//   prompt, productivity, tools, utility
handle_plugin_search :: proc(args: []string) {
	// Parse --category flag and free-text query from args.
	// Supported forms:
	//   search git
	//   search --category git
	//   search --category=git
	query: string
	category: string

	i := 0
	for i < len(args) {
		arg := args[i]
		if strings.has_prefix(arg, "--category=") {
			category = strings.to_lower(arg[len("--category="):])
			i += 1
		} else if arg == "--category" || arg == "-c" {
			if i + 1 < len(args) {
				category = strings.to_lower(args[i + 1])
				i += 2
			} else {
				print_error_simple("--category requires a value")
				wayu_exit(EXIT_USAGE)
			}
		} else {
			query = strings.to_lower(arg)
			i += 1
		}
	}
	defer if len(query) > 0 {
		delete(query)
	}
	defer if len(category) > 0 {
		delete(category)
	}

	table := new_table([]string{"🧩 Key", "Category", "Shell", "Description"})
	defer table_destroy(&table)

	matched := 0
	for entry in POPULAR_PLUGINS {
		info := entry.info

		// Category filter (exact match on category field).
		if len(category) > 0 && entry.category != category {
			continue
		}

		// Free-text filter: key, name, description, or category substring.
		if len(query) > 0 {
			key_lower := strings.to_lower(entry.key)
			name_lower := strings.to_lower(info.name)
			desc_lower := strings.to_lower(info.description)
			cat_lower := strings.to_lower(entry.category)
			defer delete(key_lower)
			defer delete(name_lower)
			defer delete(desc_lower)
			defer delete(cat_lower)

			if !strings.contains(key_lower, query) &&
			   !strings.contains(name_lower, query) &&
			   !strings.contains(desc_lower, query) &&
			   !strings.contains(cat_lower, query) {
				continue
			}
		}

		shell_str := shell_compat_to_string(info.shell)
		table_add_row(&table, []string{entry.key, entry.category, shell_str, info.description})
		matched += 1
	}

	if matched == 0 {
		if len(category) > 0 {
			fmt.printfln(" No plugins found in category %q", category)
			fmt.println()
			fmt.println(
				" Categories: syntax, completion, navigation, git, history, prompt, productivity, tools, utility",
			)
		} else {
			fmt.printfln(" No plugins found matching %q", query)
			fmt.println()
			fmt.println(" Run 'wayu plugin search' to list all popular plugins.")
		}
		return
	}

	output := table_render(table, get_cli_terminal_width())
	defer delete(output)
	fmt.print(output)

	print_list_footer(
		count_noun(matched, "plugin", "plugins"),
		"install: wayu plugin add <key>",
		"filter: --category <cat>",
	)
}
