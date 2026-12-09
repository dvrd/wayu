package integration

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Every help screen draws its panels to the screen width: each frame line
// (╭ │ ╰) is exactly COLUMNS wide, at a wide and a narrow width, except a row
// that cannot be broken.
@(test)
help_panels_fit_the_width :: proc(t: ^testing.T) {
	cli := new_cli(t)
	defer os.remove_all(cli.home)

	screens := [][]string {
		{"--help"},
		{"path", "--help"},
		{"alias", "--help"},
		{"const", "--help"},
		{"secrets", "--help"},
		{"search", "--help"},
		{"completions", "--help"},
		{"backup", "--help"},
		{"plugin", "--help"},
		{"plugin", "add", "--help"},
		{"init", "--help"},
		{"config", "--help"},
		{"build", "--help"},
		{"export", "--help"},
		{"toml", "--help"},
		{"doctor", "--help"},
		{"template", "--help"},
		{"hooks", "--help"},
		{"function", "--help"},
		{"script", "--help"},
		{"optimize", "--help"},
		{"reload", "--help"},
	}
	for width in ([2]int{100, 50}) {
		sized := cli
		env := make([dynamic]string, context.temp_allocator)
		append(&env, ..cli.env)
		append(&env, fmt.tprintf("COLUMNS=%d", width))
		sized.env = env[:]
		for args in screens {
			out, _, status := cli_streams(t, sized, ..args)
			name := strings.join(args, " ", context.temp_allocator)
			testing.expectf(t, status == 0, "%s exited %d", name, status)
			testing.expectf(t, strings.contains(out, "Usage:"), "%s: no Usage line", name)
			for line in strings.split_lines(out, context.temp_allocator) {
				trimmed := strings.trim_left_space(line)
				if !strings.has_prefix(trimmed, "╭") &&
				   !strings.has_prefix(trimmed, "│") &&
				   !strings.has_prefix(trimmed, "╰") {
					continue
				}

				// A row too long to break (an example command) is printed whole,
				// without the right edge.
				overflow :=
					strings.has_prefix(trimmed, "│") &&
					!strings.has_suffix(line, "│") &&
					display_width(line) > width
				testing.expectf(
					t,
					display_width(line) == width || overflow,
					"%s at %d columns: %d wide: %q",
					name,
					width,
					display_width(line),
					line,
				)
			}
		}
	}
}

// Columns a plain (uncolored) line takes; East Asian wide runes count two.
@(private = "file")
display_width :: proc(s: string) -> int {
	w := 0
	for r in s {
		w +=
			2 if \
				r >= 0x1100 &&
				(r <= 0x115f ||
						(r >= 0x2e80 && r <= 0xa4cf) ||
						(r >= 0xac00 && r <= 0xd7a3) ||
						(r >= 0xf900 && r <= 0xfaff) ||
						(r >= 0xff00 && r <= 0xff60) ||
						(r >= 0x1f300 && r <= 0x1faff)) else \
				1
	}

	return w
}
