package wayu

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"

Native_Completion :: struct {
	start:   int,
	end:     int,
	index:   int,
	choices: []string,
}

native_complete :: proc(s: ^Native_Session, e: ^Native_Editor, c: ^Native_Completion) {
	if len(c.choices) == 0 {
		line := e.line[:e.cursor]
		start, head := 0, 0
		quote: u8
		for i := 0; i < len(line); i += 1 {
			ch := line[i]
			if ch == '\\' && quote != '\'' {
				i += 1
				continue
			}
			if quote != 0 {
				if ch == quote {
					quote = 0
				}
				continue
			}
			switch ch {
			case '\'', '"':
				quote = ch
			case ' ', '\t':
				start = i + 1
			case '|', '&', ';', '\n':
				start = i + 1
				head = start
			}
		}
		raw := line[start:]
		word := ""
		if raw != "" {
			closed := raw if quote == 0 else fmt.tprintf("%s%c", raw, quote)
			parts := shell_parse_statements(closed, .POSIX, true)
			defer shell_statements_destroy(&parts)
			if len(parts) != 1 ||
			   parts[0].error != "" ||
			   len(parts[0].tokens) != 1 ||
			   parts[0].tokens[0].kind != .Word {
				return
			}
			expanded, ok := native_expand(parts[0].tokens[0].word, s.status, s = s, preview = true)
			if !ok {
				return
			}
			word = expanded
		}
		choices := make(map[string]bool, context.temp_allocator)
		prefix := strings.fields(line[head:start], context.temp_allocator)
		if len(prefix) == 0 && !strings.contains(word, "/") {
			native_command_names(s, &choices, word)
		} else if len(prefix) == 1 && prefix[0] == "wayu" {
			for spec in WAYU_COMMAND_SPECS {
				for name in spec.names {
					if strings.has_prefix(name, word) {
						choices[name] = true
					}
				}
			}
		} else if len(prefix) > 0 {
			native_complete_manager(s, &choices, prefix, word)
		}

		if len(prefix) > 0 && len(choices) == 0 && !native_is_builtin(s, prefix[0]) {
			native_complete_arguments(s, &choices, line[head:start], word)
		}

		if len(choices) == 0 {
			cut := strings.last_index_byte(word, '/') + 1
			display := word[:cut]
			tail := word[cut:]
			dir := "." if display == "" else display
			native_complete_dir(
				&choices,
				dir,
				display,
				tail,
				false,
				len(prefix) > 0 && prefix[0] == "cd",
			)
		}
		names := make([dynamic]string, context.temp_allocator)
		for name in choices {append(&names, name)}
		if len(names) == 0 {
			return
		}
		slice.sort(names[:])
		c^ = {
			start   = start,
			end     = native_completion_end(e.line, e.cursor, quote),
			choices = names[:],
		}
	}
	name := c.choices[c.index]
	c.index = (c.index + 1) % len(c.choices)
	value := name
	for ch in transmute([]u8)name {
		if !is_env_var_char(ch) && strings.index_byte("./-+:", ch) < 0 {
			value = shell_quote(name, .ZSH)
			break
		}
	}
	native_edit_replace(e, c.start, c.end, value)
	c.end = e.cursor
}

// The same action and flag names work after "const" and "wayu const".
native_complete_manager :: proc(
	s: ^Native_Session,
	choices: ^map[string]bool,
	prefix: []string,
	word: string,
) {
	spec: ^WayuCommandSpec
	args := prefix[1:]
	if prefix[0] == "wayu" && len(args) > 0 {
		spec = find_command_spec_by_name(args[0])
		args = args[1:]
	} else if prefix[0] not_in s.aliases {
		spec = native_manager_spec(s, prefix[0])
		if len(args) > 0 && !native_manager_command(s, prefix) {
			return
		}
	}

	if spec == nil || slice.contains(args, "--") {
		return
	}

	candidates := make([dynamic]string, context.temp_allocator)
	if len(args) == 0 {
		for action in spec.actions {
			append(&candidates, action.word)
		}

		if spec.command == .RELOAD {
			append(&candidates, ..NATIVE_WATCH_ACTIONS)
		}
	}

	if len(args) > 0 && args[len(args) - 1] == "--shell" {
		append(&candidates, ..wayu_value_words(.SHELLS))
	} else if spec.command == .LOGIN && len(args) == 0 {
		append(&candidates, "-h", "--help")
	} else if strings.has_prefix(word, "-") {
		append(&candidates, ..manager_flag_words(spec))
	}

	for candidate in candidates {
		if !strings.has_prefix(candidate, word) {
			continue
		}

		// A direct command can share its first argument with a system utility.
		if len(args) == 0 &&
		   prefix[0] != "wayu" &&
		   !native_manager_command(s, []string{prefix[0], candidate}) {
			continue
		}

		choices^[candidate] = true
	}
}

// When Tab is pressed inside a word, replace the remaining characters of
// that word too, leaving subsequent arguments and operators intact.
native_completion_end :: proc(line: string, cursor: int, open_quote: u8) -> int {
	quote := open_quote
	i := cursor
	for i < len(line) {
		ch := line[i]
		if ch == '\\' && quote != '\'' {
			i = min(i + 2, len(line))
			continue
		}

		if quote != 0 {
			if ch == quote {
				quote = 0
			}
		} else if ch == '\'' || ch == '"' {
			quote = ch
		} else if shell_is_blank(ch) || ch == '\n' || shell_is_op_byte(ch) {
			break
		}

		i += 1
	}

	return i
}

// Fish autoloads completion definitions on demand, including Wayu-managed
// ones. Pass decoded words as argv and let Fish escape them for complete -C.
native_complete_arguments :: proc(
	s: ^Native_Session,
	choices: ^map[string]bool,
	before, word: string,
) {
	fish := script_find_on_path("fish")
	if fish == "" {
		return
	}

	parts := shell_parse_statements(before, .POSIX, true)
	defer shell_statements_destroy(&parts)

	if len(parts) != 1 || parts[0].error != "" || len(parts[0].tokens) == 0 {
		return
	}

	query :: `set -p fish_complete_path $argv[1]
set -e argv[1]
set -l input
for w in $argv
    set -a input (string escape -- "$w")
end
if test -z "$argv[-1]"
    set input[-1] ""
end
complete -C (string join " " -- $input)`
	args := make([dynamic]string, context.temp_allocator)
	append(&args, fish, "--no-config", "-c", query, "--", fmt.tprintf("%s/completions", wayu.data))
	command_start := len(args)
	tokens := make([dynamic]ShellToken, context.temp_allocator)
	active := make(map[string]bool, context.temp_allocator)
	head, target := true, false
	if !native_alias_tokens(s, parts[0].tokens[:], &tokens, &active, &head, &target) {
		return
	}
	for token in tokens {
		if token.kind != .Word {
			return
		}

		value, ok := native_expand(token.word, s.status, s = s, preview = true)
		if !ok || strings.contains_any(value, "\r\n") {
			return
		}

		append(&args, value)
	}

	if strings.contains_any(word, "\r\n") {
		return
	}

	if native_manager_command(s, args[command_start:]) {
		inject_at(&args, command_start, "wayu")
	}

	append(&args, word)
	result := run_command_timeout(args[:], 3000)
	defer command_result_destroy(&result)

	if !result.ok {
		return
	}

	output := result.stdout
	for line in strings.split_lines_iterator(&output) {
		name, _, _ := strings.partition(line, "\t")
		if name != "" && strings.has_prefix(name, word) {
			choices^[strings.clone(name, context.temp_allocator)] = true
		}
	}
}

native_command_names :: proc(s: ^Native_Session, choices: ^map[string]bool, prefix: string) {
	if s.jump_cmd != "" && strings.has_prefix(s.jump_cmd, prefix) {
		choices^[s.jump_cmd] = true
	}

	for name in NATIVE_BUILTINS {
		if strings.has_prefix(name, prefix) {
			choices^[name] = true
		}
	}
	for name in NATIVE_UTILITY_BUILTINS {
		if strings.has_prefix(name, prefix) {
			choices^[name] = true
		}
	}

	for spec in WAYU_COMMAND_SPECS {
		for name in spec.names {
			if strings.has_prefix(name, prefix) && native_manager_spec(s, name) != nil {
				choices^[name] = true
			}
		}
	}

	for name in s.definitions {
		if strings.has_prefix(name, prefix) {
			choices^[name] = true
		}
	}

	for name in s.functions {
		if strings.has_prefix(name, prefix) {
			choices^[name] = true
		}
	}
	for name in s.aliases {
		if strings.has_prefix(name, prefix) {
			choices^[name] = true
		}
	}
	for dir in strings.split(
		os.get_env("PATH", context.temp_allocator),
		":",
		context.temp_allocator,
	) {
		native_complete_path_dir(choices, "." if dir == "" else dir, prefix)
	}
}

// The names in a PATH directory, kept for the session and listed again only
// when the directory itself changes (a file added, removed or renamed).
// Suggestions look up command names on every keystroke that history can't
// complete; listing every PATH directory each time cost about 8 ms with
// 1,300 executables. Whether a name is executable is still checked on each
// lookup, for the few names that match, so a chmod applies at once.
// Whether a directory changed is checked once per prompt, right after it is
// drawn (native_path_cache_refresh), not on each keystroke: stat-ing every
// PATH directory per lookup cost 80 us of the time to type a command.
Native_Path_Dir :: struct {
	dev, ino, mtime_sec, mtime_nsec: i64,
	names:                           [dynamic]string,
	checked:                         u64, // native_path_epoch it was checked in
}

@(private = "file")
native_path_dirs: map[string]Native_Path_Dir

// Advanced at each prompt; 0 (no prompt yet) checks on every lookup.
@(private = "file")
native_path_epoch: u64

// Check every PATH directory for changes now, so lookups until the next
// prompt use the listing as it is.
native_path_cache_refresh :: proc() {
	native_path_epoch += 1
	for dir in strings.split(
		os.get_env("PATH", context.temp_allocator),
		":",
		context.temp_allocator,
	) {
		_ = native_path_dir_names("." if dir == "" else dir)
	}
}

native_path_dir_names :: proc(dir: string) -> []string {
	if cached, found := &native_path_dirs[dir];
	   found && native_path_epoch != 0 && cached.checked == native_path_epoch {
		return cached.names[:]
	}
	cdir := strings.clone_to_cstring(dir, context.temp_allocator)
	st: posix.stat_t
	if posix.stat(cdir, &st) != .OK {
		return nil
	}
	key := [4]i64{i64(st.st_dev), i64(st.st_ino), i64(st.st_mtim.tv_sec), i64(st.st_mtim.tv_nsec)}
	cached, found := native_path_dirs[dir]
	if found && ([4]i64{cached.dev, cached.ino, cached.mtime_sec, cached.mtime_nsec} == key) {
		(&native_path_dirs[dir]).checked = native_path_epoch
		return cached.names[:]
	}

	heap := runtime.heap_allocator()
	if native_path_dirs == nil {
		native_path_dirs = make(map[string]Native_Path_Dir, allocator = heap)
	}
	entry := Native_Path_Dir {
		key[0],
		key[1],
		key[2],
		key[3],
		make([dynamic]string, heap),
		native_path_epoch,
	}
	if handle := posix.opendir(cdir); handle != nil {
		for d := posix.readdir(handle); d != nil; d = posix.readdir(handle) {
			name := string(cstring(&d.d_name[0]))
			// Only entries that can be commands: a directory never is.
			if name == "" || name[0] == '.' || d.d_type == .DIR {
				continue
			}
			append(&entry.names, strings.clone(name, heap))
		}
		posix.closedir(handle)
	}
	if found {
		for name in cached.names {delete(name, heap)}
		delete(cached.names)
		native_path_dirs[dir] = entry
	} else {
		native_path_dirs[strings.clone(dir, heap)] = entry
	}
	return entry.names[:]
}

native_complete_path_dir :: proc(choices: ^map[string]bool, dir, prefix: string) {
	for name in native_path_dir_names(dir) {
		if !strings.has_prefix(name, prefix) || name in choices^ {
			continue
		}
		path := strings.clone_to_cstring(fmt.tprintf("%s/%s", dir, name), context.temp_allocator)
		st: posix.stat_t
		if posix.stat(path, &st) != .OK ||
		   posix.S_ISDIR(st.st_mode) ||
		   posix.access(path, {.X_OK}) != .OK {
			continue
		}
		choices^[strings.clone(name, context.temp_allocator)] = true
	}
}

native_complete_dir :: proc(
	choices: ^map[string]bool,
	dir, display, prefix: string,
	commands, dirs_only: bool,
) {
	handle, err := os.open(dir)
	if err != nil {
		return
	}
	defer os.close(handle)
	entries, rerr := os.read_dir(handle, -1, context.temp_allocator)
	if rerr != nil {
		return
	}
	for entry in entries {
		if !strings.has_prefix(entry.name, prefix) ||
		   (strings.has_prefix(entry.name, ".") && !strings.has_prefix(prefix, ".")) {
			continue
		}
		path := fmt.tprintf("%s/%s", dir, entry.name)
		directory := entry.type == .Directory || (entry.type == .Symlink && os.is_dir(path))
		if commands &&
		   (directory ||
				   posix.access(strings.clone_to_cstring(path, context.temp_allocator), {.X_OK}) !=
					   .OK) {
			continue
		}
		if dirs_only && !directory {
			continue
		}
		choices^[fmt.tprintf("%s%s%s", display, entry.name, "/" if directory else "")] = true
	}
}
