package wayu

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// Convert a readable Ctrl+letter chord to both terminal encodings.
autosuggest_ctrl_letter :: proc(name: string) -> (u8, bool) {
	if len(name) != 6 || !strings.equal_fold(name[:5], "ctrl+") {
		return 0, false
	}

	letter := name[5] | 0x20
	return letter, letter >= 'a' && letter <= 'z'
}

autosuggest_ctrl_keys :: proc(letter: u8) -> []string {
	keys := make([]string, 2)
	keys[0] = fmt.aprintf("^%c", letter - 32)
	keys[1] = fmt.aprintf("^[[%d;5u", letter)
	return keys
}

plugin_accept_keys_from_toml :: proc() -> []string {
	// Use cached TOML content when available; fall back to direct read.
	content_str, cached := get_cached_toml_content()
	uncached_raw: []byte
	if !cached {
		config_path := toml_get_config_path()
		defer delete(config_path)
		if !os.exists(config_path) {
			return autosuggest_ctrl_keys('y')
		}
		ok: bool
		uncached_raw, ok = safe_read_file(config_path)
		if !ok {
			return autosuggest_ctrl_keys('y')
		}
		content_str = string(uncached_raw)
	}
	defer if len(uncached_raw) > 0 {
		delete(uncached_raw)
	}

	// Shared TOML parser: the array may span lines and hold comments.
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return autosuggest_ctrl_keys('y')
	}
	defer virtual.arena_destroy(&arena)
	doc, _ := toml_doc_parse_alloc(content_str, virtual.arena_allocator(&arena))

	return autosuggest_accept_keys(&doc)
}

autosuggest_accept_keys :: proc(doc: ^TomlDoc) -> []string {
	if val := get_toml_value(doc, "autosuggest.accept_keybind"); val != nil {
		if val.type == .STRING {
			if letter, ok := autosuggest_ctrl_letter(val.str_val); ok {
				return autosuggest_ctrl_keys(letter)
			}
		}

		return autosuggest_ctrl_keys('y')
	}

	keys := make([dynamic]string)
	defer delete(keys)
	if val := get_toml_value(doc, "settings.autosuggestions_accept_keys");
	   val != nil && val.type == .ARRAY {
		for el in val.arr_val {
			if el.type != .STRING || len(el.str_val) == 0 {
				continue
			}
			duplicate := false
			for existing in keys {
				if existing == el.str_val {
					duplicate = true; break
				}
			}
			if !duplicate {
				append(&keys, strings.clone(el.str_val))
			}
		}
	}

	if len(keys) == 0 {
		return autosuggest_ctrl_keys('y')
	}
	return slice.clone(keys[:])
}

generate_plugins_runtime_config :: proc(shell: ShellType) -> bool {
	if shell != .ZSH {
		return true
	}

	plugins_dir := get_plugins_dir()
	defer delete(plugins_dir)
	if !wayu.dry_run {
		if ok, problem := private_dir_ensure(plugins_dir); !ok {
			print_error_simple("%s", problem)
			return false
		}
	}

	// Plugin checkouts are the subdirs (config.zsh here is rewritten in place).
	if !wayu.dry_run {
		if fd, err := os.open(plugins_dir); err == nil {
			if entries, rerr := os.read_dir(fd, -1, context.temp_allocator); rerr == nil {
				for e in entries {
					path := fmt.tprintf("%s/%s", plugins_dir, e.name)
					if e.type == .Directory && plugin_owner_problem(path) == "" {
						zcompile_plugin_sources(path)
					}
				}
			}
			os.close(fd)
		}
	}

	config_path := fmt.aprintf("%s/config.zsh", plugins_dir)
	defer delete(config_path)

	accept_keys := plugin_accept_keys_from_toml()
	defer {
		for key in accept_keys {
			delete(key)
		}
		delete(accept_keys)
	}

	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "#!/usr/bin/env zsh\n\n")
	strings.write_string(&sb, "# Plugin keybindings and configuration\n")
	strings.write_string(&sb, "# Auto-generated from wayu.toml\n\n")
	strings.write_string(&sb, "# === zsh-autosuggestions ===\n")
	strings.write_string(&sb, "if (( ${+widgets[autosuggest-accept]} )); then\n")
	for key in accept_keys {
		if len(key) == 0 {
			continue
		}
		if !strings.has_prefix(key, "^") && !strings.contains(key, "[") {
			continue
		}
		qkey := shell_quote(key, .ZSH)
		fmt.sbprintf(&sb, "  bindkey %s autosuggest-accept\n", qkey)
		fmt.sbprintf(&sb, "  bindkey -M emacs %s autosuggest-accept\n", qkey)
		fmt.sbprintf(&sb, "  bindkey -M main %s autosuggest-accept\n", qkey)
		fmt.sbprintf(&sb, "  bindkey -M viins %s autosuggest-accept\n", qkey)
	}
	strings.write_string(&sb, "fi\n")

	content := strings.to_string(sb)
	if wayu.dry_run {
		print_info("[DRY RUN] Would write plugin runtime config: %s", config_path)
		return true
	}
	return write_file_atomic(config_path, transmute([]byte)content) == nil
}

// Regenerate plugins.<ext> for every set-up shell (shells_to_generate).
// Returns false if any loader could not be written; the others are still written.
generate_plugins_files_all :: proc() -> bool {
	shells, n := shells_to_generate()
	ok := true
	for shell in shells[:n] {
		if !generate_plugins_file(shell) {
			ok = false
		}
	}

	return ok
}

// Generate plugins.{zsh,bash} loader file
generate_plugins_file :: proc(shell: ShellType, report: ^Shell_Publication = nil) -> bool {
	if report != nil {
		report[.Plugins] = .Failed
	}

	ext := get_shell_extension(shell)
	plugins_file := fmt.aprintf("%s/plugins.%s", wayu.data, ext)
	defer delete(plugins_file)

	// Read current configuration (JSON format with dependencies support).
	// An unreadable/invalid plugins.json (error already printed) leaves the
	// current loader alone: writing an empty one would drop every plugin.
	config, ok := read_plugin_config_json()
	defer cleanup_plugin_config_json(&config)
	if !ok {
		return false
	}

	// Build plugin loader script
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)

	shebang := get_shebang(shell)
	strings.write_string(&sb, shebang)
	strings.write_string(&sb, "\n# Auto-generated by wayu - DO NOT EDIT\n")

	// No timestamp: the content depends only on plugins.json, so an
	// unchanged file is not rewritten (and keeps its .zwc) on every build.
	strings.write_string(&sb, "\n# Load enabled plugins\n\n")

	// Phase 5: Resolve load order with priority
	load_order, order_ok := resolve_dependencies_with_priority(&config)
	if !order_ok {
		fmt.eprintln("Error: Failed to resolve plugin load order (circular dependency)")
		return false
	}
	defer {
		for name in load_order {
			delete(name)
		}
		delete(load_order)
	}

	// Phase 6: Detect conflicts between enabled plugins
	detect_conflicts(&config)

	// Check if any conflicts were detected
	conflicts_detected := false
	for plugin in config.plugins {
		if plugin.enabled && plugin.conflicts.detected {
			conflicts_detected = true
			break
		}
	}

	// Add global conflict warning header if conflicts exist
	if conflicts_detected {
		strings.write_string(&sb, "# ⚠️  CONFLICT WARNINGS\n")
		strings.write_string(&sb, "# The following plugins have potential conflicts:\n")

		// List all conflicting plugins
		for plugin in config.plugins {
			if plugin.enabled && plugin.conflicts.detected {
				conflicts_str := strings.join(plugin.conflicts.conflicting_plugins[:], ", ")
				warning := fmt.aprintf("#   - %s conflicts with: %s\n", plugin.name, conflicts_str)
				strings.write_string(&sb, warning)
				delete(warning)
				delete(conflicts_str)
			}
		}

		strings.write_string(
			&sb,
			"# This may cause unexpected behavior. Review your plugin configuration.\n\n",
		)
	}

	// Generate source statements for enabled plugins in priority/dependency order
	for plugin_name in load_order {
		// Find plugin metadata
		plugin_ptr, found_plugin := find_plugin_json(&config, plugin_name)
		if !found_plugin || !plugin_ptr.enabled {
			continue
		}
		plugin := plugin_ptr^

		// Skip if shell incompatible (zsh-only in bash, bash-only in zsh,
		// any non-fish plugin in fish, any non-zsh-or-bash plugin elsewhere).
		if !plugin_compat_matches(plugin.shell, shell) {
			continue
		}

		// Detect plugin entry file
		entry_file, found := detect_plugin_file(plugin.installed_path, plugin.name, shell)

		// Phase 4: Check for missing or disabled dependencies
		if len(plugin.dependencies) > 0 {
			missing := make([dynamic]string)
			disabled := make([dynamic]string)
			defer delete(missing)
			defer delete(disabled)

			for dep_name in plugin.dependencies {
				dep_plugin, dep_found := find_plugin_json(&config, dep_name)
				if !dep_found {
					append(&missing, dep_name)
				} else if !dep_plugin.enabled {
					append(&disabled, dep_name)
				}
			}

			// Add warning comments for missing dependencies
			if len(missing) > 0 {
				warning_line := fmt.aprintf(
					"# ⚠️  WARNING: Plugin '%s' has missing dependencies:\n",
					plugin.name,
				)
				strings.write_string(&sb, warning_line)
				delete(warning_line)

				for dep in missing {
					dep_line := fmt.aprintf("#   - %s (not installed)\n", dep)
					strings.write_string(&sb, dep_line)
					delete(dep_line)
				}

				missing_str := strings.join(missing[:], " ")
				install_line := fmt.aprintf("# Install with: wayu plugin add %s\n\n", missing_str)
				strings.write_string(&sb, install_line)
				delete(install_line)
				delete(missing_str)
			}

			// Add warning comments for disabled dependencies
			if len(disabled) > 0 {
				warning_line := fmt.aprintf(
					"# ⚠️  WARNING: Plugin '%s' has disabled dependencies:\n",
					plugin.name,
				)
				strings.write_string(&sb, warning_line)
				delete(warning_line)

				for dep in disabled {
					dep_line := fmt.aprintf("#   - %s (disabled)\n", dep)
					strings.write_string(&sb, dep_line)
					delete(dep_line)
				}

				disabled_str := strings.join(disabled[:], " ")
				enable_line := fmt.aprintf(
					"# Enable with: wayu plugin enable %s\n\n",
					disabled_str,
				)
				strings.write_string(&sb, enable_line)
				delete(enable_line)
				delete(disabled_str)
			}
		}

		// Phase 6: Add per-plugin conflict warning if detected
		if plugin.conflicts.detected {
			conflict_warning := fmt.aprintf("# ⚠️  WARNING: %s has conflicts\n", plugin.name)
			strings.write_string(&sb, conflict_warning)
			delete(conflict_warning)
		}

		// Generate plugin loading code using new template system
		comment := fmt.aprintf(
			"# %s (priority: %d, template: %s)\n",
			plugin.name,
			plugin.priority,
			plugin_load_template_to_string(plugin.template),
		)
		strings.write_string(&sb, comment)
		delete(comment)

		// Get files to source based on 'use' globs or auto-detect
		files_to_source := get_plugin_files_to_source(plugin, shell)
		defer {
			for f in files_to_source {
				delete(f)
			}
			delete(files_to_source)
		}

		// zsh/bash: a plugin already loaded in this shell is skipped when
		// plugins.<ext> is sourced again (re-sourcing init / .zshrc): no
		// second source, no PATH/FPATH prepend reordering (OKAMI-372). The
		// list is a plain (not exported) shell variable, so new shells load
		// everything.
		guarded := shell != .FISH && len(files_to_source) > 0
		if guarded {
			qname := shell_quote(plugin.name, shell)
			fmt.sbprintf(&sb, "if [[ \":${{_WAYU_PLUGINS_LOADED-}}:\" != *:%s:* ]]; then\n", qname)
			fmt.sbprintf(&sb, "_WAYU_PLUGINS_LOADED=\"${{_WAYU_PLUGINS_LOADED-}}:\"%s\n", qname)
		}

		// Apply template to generate loading code.
		// Fish uses `test -f X; and <cmd>; end`; zsh/bash use POSIX `if [ -f X ]; then <cmd>; fi`.
		for file in files_to_source {
			templated := apply_load_template(
				plugin.template,
				file,
				plugin.name,
				plugin.installed_path,
				shell,
			)
			defer delete(templated)

			source_line: string
			qfile := shell_quote(file, shell)
			if shell == .FISH {
				source_line = fmt.aprintf("if test -f %s\n    %s\nend\n", qfile, templated)
			} else {
				source_line = fmt.aprintf("if [ -f %s ]; then\n    %s\nfi\n", qfile, templated)
			}
			strings.write_string(&sb, source_line)
			delete(source_line)
		}
		if guarded {
			strings.write_string(&sb, "fi\n")
		}
		strings.write_string(&sb, "\n")

		if found {
			delete(entry_file)
		}
	}

	strings.write_string(&sb, "# End of plugin loading\n")

	// Write to file
	content := strings.to_string(sb)

	if wayu.dry_run {
		print_info("[DRY RUN] Would write plugins file: %s", plugins_file)
		return generate_plugins_runtime_config(shell)
	}

	unchanged := false
	if old, err := read_entire_file_capped(plugins_file, context.temp_allocator); err == nil {
		unchanged = string(old) == content
	}
	if !unchanged && !replace_zsh_source(plugins_file, content) {
		return false
	}
	// Compile to bytecode for faster loading (zsh only)
	if shell == .ZSH && (!unchanged || !os.exists(fmt.tprintf("%s.zwc", plugins_file))) {
		zcompile_file(plugins_file)
	}
	if report != nil {
		report[.Plugins] = .Current if unchanged else .Written
	}

	runtime_ok := generate_plugins_runtime_config(shell)
	if report != nil && shell == .ZSH {
		report[.Plugin_Config] = .Written if runtime_ok else .Failed
	}

	// Plugin commands regenerate only this file: start the queued compiles
	// (plugins.zsh + plugin sources) here; inside a full regeneration the
	// batch is just flushed earlier.
	flush_zcompile_batch()
	return runtime_ok
}

// Get files to source for a plugin based on 'use' globs or auto-detect.
// Fish plugins follow a different convention: `conf.d/*.fish` (autoloaded
// on shell start) and `functions/*.fish` (autoloaded by name). These are
// collected in addition to any top-level `*.fish` entry file.
get_plugin_files_to_source :: proc(plugin: PluginMetadata, shell: ShellType) -> []string {
	if plugin.installed_path == "" {
		return nil
	}

	// If 'use' is specified, match globs
	if len(plugin.use) > 0 {
		return match_files_with_globs(plugin.installed_path, plugin.use[:])
	}

	ext := get_shell_extension(shell)
	auto_files := make([dynamic]string)

	// Fish path: probe conf.d and functions subdirectories first,
	// then fall back to top-level entry files.
	if shell == .FISH {
		conf_d := fmt.aprintf("%s/conf.d", plugin.installed_path)
		defer delete(conf_d)
		if os.is_dir(conf_d) && !is_symlink(conf_d) {
			glob := []string{"*.fish"}
			found := match_files_with_globs(conf_d, glob)
			defer delete(found) // strings move into auto_files
			append(&auto_files, ..found)
		}

		funcs := fmt.aprintf("%s/functions", plugin.installed_path)
		defer delete(funcs)
		if os.is_dir(funcs) && !is_symlink(funcs) {
			glob := []string{"*.fish"}
			found := match_files_with_globs(funcs, glob)
			defer delete(found) // strings move into auto_files
			append(&auto_files, ..found)
		}
	}

	// The repo-root entry file: the FIRST existing candidate. A plugin's
	// `<name>.plugin.zsh` usually sources its `<name>.zsh` itself, so
	// sourcing every candidate would load the plugin twice.
	candidates := make([dynamic]string, context.temp_allocator)
	append(
		&candidates,
		fmt.tprintf("%s.plugin.%s", plugin.name, ext),
		fmt.tprintf("%s.%s", plugin.name, ext),
		fmt.tprintf("%s-init.%s", plugin.name, ext),
		fmt.tprintf("init.%s", ext),
		fmt.tprintf("plugin.%s", ext),
	)
	if shell == .ZSH {
		// Prompt themes (powerlevel10k) ship only <name>.zsh-theme.
		append(&candidates, fmt.tprintf("%s.zsh-theme", plugin.name))
	}
	if shell != .FISH {
		// POSIX-sh plugins usable from zsh and bash (rupa/z: z.sh).
		append(
			&candidates,
			fmt.tprintf("%s.plugin.sh", plugin.name),
			fmt.tprintf("%s.sh", plugin.name),
		)
	}

	for candidate in candidates {
		full_path := fmt.aprintf("%s/%s", plugin.installed_path, candidate)
		if regular_file_within(full_path, plugin.installed_path) {
			append(&auto_files, full_path)
			break
		}
		delete(full_path)
	}

	if len(auto_files) > 0 {
		return auto_files[:]
	}
	delete(auto_files)

	// No named entry file: every top-level file of the shell's extension
	// (zsh: then every top-level *.zsh-theme).
	files := match_files_with_globs(plugin.installed_path, []string{fmt.tprintf("*.%s", ext)})
	if len(files) == 0 && shell == .ZSH {
		delete(files)
		files = match_files_with_globs(plugin.installed_path, []string{"*.zsh-theme"})
	}
	return files
}

// True when the loader would source at least one file of `plugin` in
// `shell` (ignores enabled/compat; see get_plugin_files_to_source).
plugin_has_files_to_source :: proc(plugin: PluginMetadata, shell: ShellType) -> bool {
	files := get_plugin_files_to_source(plugin, shell)
	defer {
		for f in files {
			delete(f)
		}
		delete(files)
	}
	return len(files) > 0
}

// Queue every *.zsh / *.zsh-theme under a plugin's checkout whose digest is
// missing or older than the file, for the background zcompile: a plugin
// sources its entry file and that sources the rest (zsh-syntax-highlighting
// loads ~10 more), and zsh parses each one at every startup unless a
// not-older <file>.zwc sits next to it (~4.5 ms for autosuggestions +
// syntax-highlighting). A `wayu plugin update` makes the sources newer, so
// zsh ignores the old digests until the next regeneration recompiles them.
// Skips .git and test/doc dirs (never sourced at startup).
zcompile_plugin_sources :: proc(dir: string, depth := 0) {
	if depth > 4 {
		return
	}
	fd, err := os.open(dir)
	if err != nil {
		return
	}
	defer os.close(fd)
	entries, read_err := os.read_dir(fd, -1, context.temp_allocator)
	if read_err != nil {
		return
	}
	for e in entries {
		path := fmt.tprintf("%s/%s", dir, e.name)
		#partial switch e.type {
		case .Directory:
			switch e.name {
			case ".git",
			     "test",
			     "tests",
			     "test-data",
			     "spec",
			     "docs",
			     "doc",
			     "images",
			     "node_modules":
				continue
			}
			zcompile_plugin_sources(path, depth + 1)
		case .Regular:
			if !strings.has_suffix(e.name, ".zsh") && !strings.has_suffix(e.name, ".zsh-theme") {
				continue
			}
			zwc, zerr := os.stat(fmt.tprintf("%s.zwc", path), context.temp_allocator)
			if zerr == nil && time.diff(e.modification_time, zwc.modification_time) >= 0 {
				continue
			}
			zcompile_file(path)
		}
	}
}

// Match files using glob patterns
match_files_with_globs :: proc(dir: string, globs: []string) -> []string {
	matches := make([dynamic]string)

	fd, err := os.open(dir)
	if err != nil {
		return matches[:]
	}
	defer os.close(fd)

	entries, read_err := os.read_dir(fd, -1, context.allocator)
	if read_err != nil {
		return matches[:]
	}
	defer os.file_info_slice_delete(entries, context.allocator)

	for entry in entries {
		if entry.type == os.File_Type.Regular || entry.type == os.File_Type.Symlink {
			for glob in globs {
				if match_simple_glob(entry.name, glob) {
					full_path := fmt.aprintf("%s/%s", dir, entry.name)
					// A symlink must lead to a regular file inside the plugin.
					if entry.type == .Symlink && !regular_file_within(full_path, dir) {
						delete(full_path)
						break
					}
					append(&matches, full_path)
					break
				}
			}
		}
	}

	slice.sort(matches[:])
	return matches[:]
}

// Glob matching: `*` matches any run of bytes (including none), `?` matches
// exactly one byte, everything else is literal. Byte-wise: plugin file names
// are ASCII in practice.
match_simple_glob :: proc(name, pattern: string) -> bool {
	n := 0
	p := 0
	star := -1
	mark := 0

	for n < len(name) {
		if p < len(pattern) && pattern[p] == '*' {
			star = p
			mark = n
			p += 1
		} else if p < len(pattern) && (pattern[p] == '?' || pattern[p] == name[n]) {
			p += 1
			n += 1
		} else if star >= 0 {
			p = star + 1
			mark += 1
			n = mark
		} else {
			return false
		}
	}

	for p < len(pattern) && pattern[p] == '*' {
		p += 1
	}

	return p == len(pattern)
}

// Quote `s` as a single shell word. POSIX (zsh/bash): wrap in '...' and
// encode embedded quotes as '\''. Fish: inside single quotes only \\ and \'
// are special, so escape those. Uses the temp allocator.
shell_quote :: proc(s: string, shell: ShellType) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&sb, '\'')
	for i in 0 ..< len(s) {
		c := s[i]
		if shell == .FISH {
			if c == '\\' || c == '\'' {
				strings.write_byte(&sb, '\\')
			}
			strings.write_byte(&sb, c)
		} else if c == '\'' {
			strings.write_string(&sb, `'\''`)
		} else {
			strings.write_byte(&sb, c)
		}
	}
	strings.write_byte(&sb, '\'')
	return strings.to_string(sb)
}

// Apply load template to generate shell code. Paths/names are emitted as
// single-quoted words (see shell_quote) so `$`, backticks and quotes in a
// plugin path can never be interpreted by the shell.
// For fish, falls back to shell-appropriate builtins:
//   Path     → fish_add_path
//   FPath    → prepend to fish_function_path
//   Autoload → N/A (fish autoloads functions from $fish_function_path)
//   Eval     → eval (cmd)  — fish uses parens, not $()
apply_load_template :: proc(
	template: PluginLoadTemplate,
	file, plugin_name, plugin_dir: string,
	shell: ShellType = .UNKNOWN,
) -> string {
	qfile := shell_quote(file, shell)
	qdir := shell_quote(plugin_dir, shell)
	if shell == .FISH {
		switch template {
		case .Source:
			return fmt.aprintf("source %s", qfile)
		case .Path:
			return fmt.aprintf("fish_add_path %s", qdir)
		case .FPath:
			return fmt.aprintf("set -gx fish_function_path %s $fish_function_path", qdir)
		case .Autoload:
			return fmt.aprintf(
				"# autoload is a no-op in fish (auto-loaded from $fish_function_path): %s",
				plugin_name,
			)
		case .Eval:
			return fmt.aprintf("eval (%s)", qfile)
		}
		return fmt.aprintf("source %s", qfile)
	}
	switch template {
	case .Source:
		return fmt.aprintf("source %s", qfile)
	case .Path:
		return fmt.aprintf("export PATH=%s:\"$PATH\"", qdir)
	case .FPath:
		return fmt.aprintf("export FPATH=%s:\"$FPATH\"", qdir)
	case .Autoload:
		return fmt.aprintf("autoload -Uz %s", shell_quote(plugin_name, shell))
	case .Eval:
		return fmt.aprintf("eval \"$(%s)\"", qfile)
	}
	return fmt.aprintf("source %s", qfile) // Default
}

// Convert template enum to string
plugin_load_template_to_string :: proc(template: PluginLoadTemplate) -> string {
	switch template {
	case .Source:
		return "source"
	case .Path:
		return "path"
	case .FPath:
		return "fpath"
	case .Autoload:
		return "autoload"
	case .Eval:
		return "eval"
	}
	return "source"
}
