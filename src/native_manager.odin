package wayu

import "core:os"
import "core:slice"
import "core:strings"

// The native shell shares the CLI's command registry. Keep filesystem find
// available: Wayu's search takes an arbitrary query, just as find takes a path.
native_manager_spec :: proc(s: ^Native_Session, name: string) -> ^WayuCommandSpec {
	if name == "find" || name == s.jump_cmd || name in s.functions || name in s.definitions {
		return nil
	}

	return find_command_spec_by_name(name)
}

// The CLI passes these words to handle_watch_command as positional arguments.
NATIVE_WATCH_ACTIONS :: []string{"start", "stop", "status", "regenerate", "regen", "help"}

// Some management names also have a shell or system meaning. Decide from
// the expanded arguments before choosing between a builtin and a child.
native_manager_command :: proc(s: ^Native_Session, args: []string) -> bool {
	if len(args) == 0 {
		return false
	}

	name := args[0]
	spec := native_manager_spec(s, name)
	if spec == nil {
		return false
	}

	if len(args) == 1 {
		return name != "reload" && name != "export"
	}

	word := args[1]
	switch name {
	case "login":
		// System login accepts a username, -f USER and -h HOST USER.
		if word == "--" || word == "-f" || word == "-h" && len(args) > 2 {
			return false
		}

		return(
			find_spec_action(spec, word) != .UNKNOWN ||
			is_simple_global_flag(word) ||
			strings.has_prefix(word, "--") \
		)
	case "export":
		// Even "list" and "check" are legal variable names.
		return strings.has_prefix(word, "--") || word == "-h"
	case "watch":
		// watch -n is the system utility's interval, not --dry-run.
		if slice.contains(NATIVE_WATCH_ACTIONS, word) || word == "-h" || word == "--help" {
			return true
		}

		return word == "--shell" || strings.has_prefix(word, "--") && is_simple_global_flag(word)
	case "env", "script":
		// Keep env KEY=value CMD, env -i, env -- CMD and script -q.
		// The short aliases ls and rm are also common programs.
		if name == "env" && (word == "ls" || word == "rm") {
			return false
		}

		if name == "script" && strings.has_prefix(word, "-") && !strings.has_prefix(word, "--") {
			return word == "-h"
		}

		return(
			find_spec_action(spec, word) != .UNKNOWN ||
			is_simple_global_flag(word) ||
			word == "--source" ||
			word == "--shell" ||
			command_accepts_flag(spec.command, word) \
		)
	}

	return true
}

// Run the same executable, even when Wayu isn't on PATH. The child uses
// normal pipes, redirections, signals, CLI validation and exit statuses.
native_manager_args :: proc(args: []string) -> []string {
	exe, err := os.get_executable_path(context.temp_allocator)
	if err != nil || exe == "" {
		exe = "wayu"
	}

	launch := make([]string, len(args) + 1, context.temp_allocator)
	launch[0] = exe
	copy(launch[1:], args)
	return launch
}

// A directory jump has to change this process's working directory.
// Editing and searching directory history still run through the CLI.
native_warp_query :: proc(argv: []string, direct: bool) -> []string {
	args := argv
	if len(args) > 0 && args[0] == "wayu" {
		args = args[1:]
	} else if !direct {
		return nil
	}

	if len(args) < 2 ||
	   args[0] != "warp" ||
	   args[1] == "help" ||
	   find_spec_action(find_command_spec(.WARP), args[1]) != .UNKNOWN {
		return nil
	}

	for word in args[1:] {
		if strings.has_prefix(word, "-") {
			return nil
		}
	}

	return args[1:]
}
