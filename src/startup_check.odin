package wayu

import "core:fmt"
import "core:os"
import "core:strings"

// Check each file separately. A missing quote or block closer in one file
// must not be balanced by a later file, and shell diagnostics can quote
// secret-bearing lines. Never source the files or relay the shell's output.
check_generated_startup :: proc(results: ^[dynamic]CheckResult) {
	if wayu.shell == .UNKNOWN {
		return
	}

	ensure_arena_initialized()
	ext := get_shell_extension(wayu.shell)
	result := CheckResult {
		name   = clone_arena("startup syntax"),
		status = .OK,
	}
	if !check_command_exists(ext) {
		result.status = .WARNING
		result.message = clone_arena(
			fmt.tprintf("Cannot check startup code without %s on PATH", ext),
		)
		append(results, result)
		return
	}

	initialized := os.exists(fmt.tprintf("%s/init.%s", wayu.data, ext))
	issues := make([dynamic]string, context.temp_allocator)
	checked := 0
	for base in ([]string{"init", "core", "path_sync", "plugins", "turbo", "tools", "extra"}) {
		user_file := base == "tools" || base == "extra"
		dir := wayu.config if user_file else wayu.data
		name := fmt.tprintf("%s.%s", base, ext)
		path := fmt.tprintf("%s/%s", dir, name)
		if !os.exists(path) {
			if initialized && (base == "core" || base == "path_sync") {
				append(&issues, fmt.tprintf("%s missing", name))
			}

			continue
		}

		data, err := read_entire_file_capped(path, context.allocator)
		if err != nil {
			append(&issues, fmt.tprintf("%s unreadable", name))
			continue
		}
		defer delete(data)

		if !shell_syntax_valid(wayu.shell, string(data)) {
			append(&issues, fmt.tprintf("%s failed %s -n", name, ext))
		}

		checked += 1
	}

	if len(issues) > 0 {
		result.status = .ERROR
		result.message = clone_arena(
			fmt.tprintf(
				"%s. Check your startup files and run 'wayu build' to regenerate managed files.",
				strings.join(issues[:], ", ", context.temp_allocator),
			),
		)
	} else if checked == 0 {
		return
	} else {
		result.message = clone_arena(
			fmt.tprintf("%d startup files parsed with %s -n", checked, ext),
		)
	}

	append(results, result)
}
