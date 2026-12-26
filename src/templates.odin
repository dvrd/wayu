#+feature dynamic-literals
// templates.odin - Configuration presets for common setups

//
// Provides ready-to-use configurations for common use cases like
// development environments, minimal setups, etc.

package wayu

import "core:fmt"
import "core:os"
import "core:strings"

// Handle template command
handle_template_command :: proc(action: Action, args: []string) {
	#partial switch action {
	case .LIST:
		list_templates()
	case .ADD:
		if len(args) == 0 {
			print_error("Usage: wayu template apply <name>")
			fmt.println()
			list_templates()
			wayu_exit(EXIT_USAGE)
		}
		apply_template(args[0])
	case .HELP:
		print_template_usage()
	case:
		fmt.eprintln("Unknown template action")
		print_template_usage()
		wayu_exit(EXIT_USAGE)
	}
}

// Template names `template apply` / `init --template` take (completions
// offer them; "ds" is a parser-only synonym of data-science).
TEMPLATE_NAMES := [?]string{"developer", "minimal", "data-science", "full"}

// List available templates
list_templates :: proc() {
	template_list := []struct {
		name:        string,
		description: string,
	} {
		{"developer", "Common dev tools: cargo, npm, go, homebrew paths"},
		{"minimal", "Only essential paths, fastest startup"},
		{"data-science", "Python, conda, jupyter, common ML tools"},
		{"full", "All common paths for power users"},
	}

	table := new_table([]string{"📋 Template", "Description"})
	defer table_destroy(&table)

	for t in template_list {
		table_add_row(&table, []string{t.name, t.description})
	}

	output := table_render(table, get_cli_terminal_width())
	defer delete(output)
	fmt.print(output)
	print_list_footer(
		"new config: wayu init --template NAME",
		"existing config: wayu template apply NAME",
	)
}

// True when `name` names a template apply_template knows.
template_exists :: proc(name: string) -> bool {
	switch name {
	case "developer", "minimal", "data-science", "ds", "full":
		return true
	}
	return false
}

// `wayu init --template NAME` / `--template=NAME`: the template to apply
// after init ("" when none). Exits 64 on a missing value and 65 on an
// unknown template, before init writes anything.
init_template_arg :: proc(args: []string) -> string {
	name := ""
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch {
		case a == "--template":
			if i + 1 >= len(args) || strings.has_prefix(args[i + 1], "-") {
				print_error_simple("--template requires a template name")
				list_templates()
				wayu_exit(EXIT_USAGE)
			}
			name = args[i + 1]
			i += 1
		case strings.has_prefix(a, "--template="):
			name = a[len("--template="):]
		case:
			print_error_simple("Unexpected argument for init: %s", a)
			fmt.eprintln("Usage: wayu init [--template <name>]")
			wayu_exit(EXIT_USAGE)
		}
	}
	if len(name) > 0 && !template_exists(name) {
		print_error_simple("Unknown template: %s", name)
		list_templates()
		wayu_exit(EXIT_DATAERR)
	}
	return name
}

// What one template apply did (or, under --dry-run, would do).
@(private = "file")
template_added, template_skipped: int

// One row per template entry: added, would add, or kept (and why). Printed
// by template_finish.
@(private = "file")
template_table: Table

@(private = "file")
TEMPLATE_TABLE_HEADERS := [?]string{"🧩 Entry", "Kind", "Value", "Status"}

// Apply a template. Entries already present are kept (never overwritten):
// a PATH directory already listed, an alias or constant name wayu already
// has, or a constant already set in the environment wayu runs in.
// --dry-run prints what would be added/skipped and writes nothing.
apply_template :: proc(name: string) {
	config_lock_acquire_or_exit()
	defer config_lock_release()

	template_added, template_skipped = 0, 0
	template_table = new_table(TEMPLATE_TABLE_HEADERS[:])
	defer table_destroy(&template_table)

	if wayu.dry_run {
		print_header("DRY RUN - No changes will be made")
		fmt.println()
	}

	switch name {
	case "developer":
		apply_developer_template()
	case "minimal":
		apply_minimal_template()
	case "data-science", "ds":
		apply_datascience_template()
	case "full":
		apply_full_template()
	case:
		print_error("Unknown template: %s", name)
		fmt.println()
		list_templates()
		wayu_exit(EXIT_DATAERR)
	}
}

// Shared helpers: each template writes through the same add paths as the
// CLI (entry store).

// Alias / constant names the store has now (temp allocator). Exits
// EXIT_CONFIG when entries.json is malformed.
@(private = "file")
template_existing_keys :: proc(kind: EntryKind) -> map[string]bool {
	keys := make(map[string]bool, allocator = context.temp_allocator)
	store := entries_load()
	defer entries_store_destroy(&store)
	switch kind {
	case .ALIAS:
		for a in store.aliases {keys[strings.clone(a.name, context.temp_allocator)] = true}
	case .ENV:
		for e in store.env {keys[strings.clone(e.name, context.temp_allocator)] = true}
	}
	return keys
}

// A row of the template's table: `kind` path/alias/constant, `name` the
// directory or name, `skipped_why` empty when the entry is (or would be)
// added.
@(private = "file")
template_report :: proc(kind, name: string, value := "", skipped_why := "") {
	status: string
	if len(skipped_why) > 0 {
		template_skipped += 1
		status = fmt.tprintf("kept (%s)", skipped_why)
	} else {
		template_added += 1
		status = "would add" if wayu.dry_run else "added"
	}

	table_add_row(&template_table, []string{name, kind, value, status})
}

template_add_paths :: proc(paths: []string) {
	store := entries_load() // malformed entries.json: exit 78 before any write
	entries_store_destroy(&store)
	for p in paths {
		// The same checks as `wayu path add` (OKAMI-332): a directory that
		// exists on this machine.
		expanded, check_err, code := path_add_check(p)
		delete(expanded)
		if code != EXIT_SUCCESS {
			defer delete(check_err)

			why := "not on this machine" if code == EXIT_NOINPUT else check_err
			template_report("path", p, skipped_why = why)
			continue
		}

		if !path_add_would_change(p) {
			template_report("path", p, skipped_why = "already added")
			continue
		}

		if wayu.dry_run {
			template_report("path", p)
			continue
		}

		switch path_add_result(p) {
		case .OK:
			template_report("path", p)
		case .NOOP:
			template_report("path", p, skipped_why = "already added")
		case .INVALID, .NOT_FOUND, .IO_ERROR, .BAD_STORE:
			wayu_exit(EXIT_IOERR)
		}
	}
}

template_add_aliases :: proc(aliases: []struct {
		name, command: string,
	}) {
	existing := template_existing_keys(.ALIAS)
	for a in aliases {
		if a.name in existing {
			template_report("alias", a.name, a.command, "already defined")
			continue
		}

		if wayu.dry_run {
			template_report("alias", a.name, a.command)
			continue
		}

		entry := ConfigEntry {
			type  = .ALIAS,
			name  = a.name,
			value = a.command,
		}
		// Saved here, published once by template_finish.
		if ok, err := alias_add(entry, publish = false); !ok {
			exit_with_entry_error(err)
		}

		template_report("alias", a.name, a.command)
	}
}

template_add_constants :: proc(consts: []struct {
		name, value: string,
	}) {
	existing := template_existing_keys(.ENV)
	for c in consts {
		if c.name in existing {
			template_report("constant", c.name, c.value, "already defined")
			continue
		}

		if v, set := os.lookup_env(c.name, context.temp_allocator); set && len(v) > 0 {
			template_report(
				"constant",
				c.name,
				c.value,
				fmt.tprintf("already set in your environment: %s", v),
			)
			continue
		}

		if wayu.dry_run {
			template_report("constant", c.name, c.value)
			continue
		}

		entry := ConfigEntry {
			type  = .CONSTANT,
			name  = c.name,
			value = c.value,
		}
		if ok, err := constant_add(entry, publish = false); !ok {
			exit_with_entry_error(err)
		}

		template_report("constant", c.name, c.value)
	}
}

// Print the entries table, regenerate the shell init (unless --dry-run) and
// print the outcome.
@(private = "file")
template_finish :: proc(title: string) {
	out := table_render(template_table, get_cli_terminal_width())
	defer delete(out)

	fmt.print(out)
	fmt.println()
	if wayu.dry_run {
		fmt.printfln(
			" %s template: would add %d entr%s, keep %d existing. Nothing was written.",
			title,
			template_added,
			template_added == 1 ? "y" : "ies",
			template_skipped,
		)
		return
	}

	if !regenerate_init_core_silently() {
		print_error_simple("%s", PUBLISH_SAVED_ERROR)
		wayu_exit(EXIT_IOERR)
	}

	print_success(
		"%s template applied: %d added, %d kept. Reload your shell to activate.",
		title,
		template_added,
		template_skipped,
	)
}

// Developer template
apply_developer_template :: proc() {
	print_header("Applying Developer Template")
	fmt.println()

	template_add_paths(
		[]string {
			"/opt/homebrew/bin",
			"/usr/local/bin",
			"$HOME/.cargo/bin",
			"$HOME/.local/bin",
			"$HOME/.npm-global/bin",
			"$HOME/go/bin",
		},
	)

	template_add_aliases(
		[]struct {
			name, command: string,
		} {
			{"g", "git"},
			{"gs", "git status"},
			{"gcm", "git commit -m"},
			{"gp", "git push"},
			// No `code = "code ."`: an alias named like the binary shadows it
			// (`code file.txt` opened the cwd).
		},
	)

	template_add_constants([]struct {
		name, value: string,
	}{{"EDITOR", "code --wait"}, {"GOPATH", "$HOME/go"}})

	template_finish("Developer")
}

// Minimal template
apply_minimal_template :: proc() {
	print_header("Applying Minimal Template")
	fmt.println()

	help_notes(
		"Minimal template",
		{"Only essential system paths", "No aliases or constants added"},
	)

	fmt.println()
	if wayu.dry_run {
		fmt.println(" Minimal template: nothing to add. Nothing was written.")
		return
	}

	print_success("Minimal template applied (nothing to add)")
}

// Data science template
apply_datascience_template :: proc() {
	print_header("Applying Data Science Template")
	fmt.println()

	template_add_paths(
		[]string {
			"/opt/homebrew/anaconda3/bin",
			"$HOME/.conda/bin",
			"$HOME/.local/bin",
			"/usr/local/bin",
		},
	)

	template_add_aliases([]struct {
		name, command: string,
	}{{"jlab", "jupyter lab"}, {"jnb", "jupyter notebook"}, {"py", "python3"}, {"pip", "pip3"}})

	template_finish("Data Science")
}

// Full template
apply_full_template :: proc() {
	print_header("Applying Full Template")
	fmt.println()

	template_add_paths(
		[]string {
			"/opt/homebrew/bin",
			"/usr/local/bin",
			"$HOME/.cargo/bin",
			"$HOME/.local/bin",
			"$HOME/.npm-global/bin",
			"$HOME/go/bin",
			"$HOME/.julia/bin",
			"$HOME/.deno/bin",
			"$HOME/.bun/bin",
		},
	)

	template_finish("Full")
}

// Print template usage
print_template_usage :: proc() {
	help_usage("wayu template list", "wayu template apply <name>", "wayu init --template <name>")
	help_description("Configuration presets.")
	if spec := find_command_spec_by_name("template"); spec != nil {
		help_actions_panel(spec)
	}

	help_notes(
		"Notes",
		{
			"apply adds a template to the current config; init --template <name> initializes, then applies a template.",
			"Existing entries are kept: a template never overwrites an alias or constant you already have. --dry-run shows what would be added.",
		},
	)
	help_panel(
		"Available templates",
		{
			{"developer", "", "Common dev tools (cargo, npm, go)"},
			{"minimal", "", "Fastest startup, essential only"},
			{"data-science", "", "Python, conda, jupyter"},
			{"full", "", "Everything for power users"},
		},
	)
	help_examples(
		"Examples",
		{{"", "wayu init --template developer"}, {"", "wayu template apply data-science"}},
	)
}
