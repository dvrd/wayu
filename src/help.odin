package wayu

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// Help screens: a "Usage:" line, an optional description, then titled panels
// (rounded boxes). Colors: primary for names, accent for short forms and the
// "Usage:" label, the default foreground for text, a gray for the frame.
// Without colors (NO_COLOR, --no-color, piped) the boxes stay and the colors go.

Help_Row :: struct {
	name:  string, // command, action or long flag
	short: string, // alias names or short flag, may be empty
	desc:  string,
}

Help_Example :: struct {
	comment: string, // may be empty
	command: string,
}

HELP_MAX_WIDTH :: 120

// What a command's help screen shows. `wayu <command> help` prints the
// screen without its examples (a hint line takes their place); `wayu
// <command> help examples` prints only the examples. Set by the parser.
Help_View :: enum {
	FULL, // usage errors and other screens printed outside `help`
	MAIN,
	EXAMPLES,
}

help_view: Help_View
// The command word as typed, for the "Examples:" hint (`wayu const help examples`).
help_command_name: string
// An examples panel was printed (EXAMPLES) or hinted at (MAIN) on this run.
help_examples_seen: bool
// A help screen began (help_usage ran): only then are examples a help
// screen's, not a command's own output ("Next steps" after init).
help_screen_started: bool

get_help_accent :: proc() -> string {
	return adaptive_color("\x1b[38;2;250;204;21m", "\x1b[38;5;220m", BRIGHT_YELLOW)
}

get_help_frame :: proc() -> string {
	return adaptive_color("\x1b[38;2;110;110;118m", "\x1b[38;5;243m", BRIGHT_BLACK)
}

// Panels need this many columns; on a narrower terminal they are drawn
// without frames.
HELP_MIN_WIDTH :: 20

// Width of a help screen: the terminal's, 80 when output is not a terminal,
// never wider than HELP_MAX_WIDTH.
help_width :: proc() -> int {
	w := get_cli_terminal_width()
	if w <= 0 {
		w = 80
	}

	return min(w, HELP_MAX_WIDTH)
}

// " Usage: wayu alias ACTION [ARGS]..." and more usage forms below it.
help_usage :: proc(forms: ..string) {
	help_screen_started = true
	if help_view == .EXAMPLES {
		return
	}

	fmt.println()
	for form, i in forms {
		label := "Usage:" if i == 0 else "      "
		fmt.printfln(" %s%s%s %s", get_help_accent(), label, RESET, form)
	}

	fmt.println()
}

help_description :: proc(text: string) {
	if help_view == .EXAMPLES {
		return
	}

	for line in help_wrap(text, help_width() - 2, context.temp_allocator) {
		fmt.printfln(" %s", line)
	}

	fmt.println()
}

// A panel of rows in three columns: name, short form, wrapped description.
help_panel :: proc(title: string, rows: []Help_Row) {
	name_w, short_w := 0, 0
	for row in rows {
		name_w = max(name_w, visual_width(row.name))
		short_w = max(short_w, visual_width(row.short))
	}

	inner := help_width() - 5
	desc_x := name_w + 2 + (short_w + 2 if short_w > 0 else 0)
	desc_w := inner - desc_x
	lines := make([dynamic]string, context.temp_allocator)
	for row in rows {
		// A description column too narrow to read goes on the lines below.
		below := desc_w < 24
		parts := help_wrap(row.desc, inner - 2 if below else desc_w, context.temp_allocator)
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, "%s%s%s", get_primary(), row.name, RESET)
		help_pad(&b, name_w - visual_width(row.name) + 2)
		if short_w > 0 && row.short != "" {
			fmt.sbprintf(&b, "%s%s%s", get_help_accent(), row.short, RESET)
			help_pad(&b, short_w - visual_width(row.short) + 2)
		} else if short_w > 0 {
			help_pad(&b, short_w + 2)
		}

		if below {
			append(&lines, strings.trim_right_space(strings.to_string(b)))
			for part in parts {
				append(&lines, fmt.tprintf("  %s", part))
			}

			continue
		}

		if len(parts) > 0 {
			strings.write_string(&b, parts[0])
		}

		append(&lines, strings.to_string(b))
		if len(parts) > 1 {
			for part in parts[1:] {
				append(
					&lines,
					fmt.tprintf("%s%s", strings.repeat(" ", desc_x, context.temp_allocator), part),
				)
			}
		}
	}

	help_box(title, lines[:])
}

// A panel of examples: each a muted comment over its command.
help_examples :: proc(title: string, examples: []Help_Example) {
	if help_screen_started && help_view == .MAIN {
		// help_finish names `wayu <command> help examples` at the end.
		help_examples_seen = true
		return
	}

	help_examples_seen = true
	lines := make([dynamic]string, context.temp_allocator)
	for ex, i in examples {
		if ex.comment != "" {
			if i > 0 && len(lines) > 0 {
				append(&lines, "")
			}

			for part in help_wrap(ex.comment, help_width() - 7, context.temp_allocator) {
				append(&lines, fmt.tprintf("%s# %s%s", get_help_frame(), part, RESET))
			}
		}

		append(&lines, ex.command)
	}

	help_box(title, lines[:], examples = true)
}

// End of a help screen: under `wayu <command> help`, the line naming the
// examples left out; under `help examples`, a note when there were none.
// Printed once.
help_finish :: proc() {
	@(static) done: bool
	if done {
		return
	}

	done = true
	switch help_view {
	case .FULL:
	case .MAIN:
		if help_examples_seen {
			fmt.printfln(
				" %sExamples:%s wayu %s help examples\n",
				get_help_accent(),
				RESET,
				help_command_name,
			)
		}
	case .EXAMPLES:
		if !help_examples_seen {
			fmt.printfln("wayu %s help has no examples", help_command_name)
		}
	}
}

// A panel of wrapped paragraphs or bullet points.
help_notes :: proc(title: string, notes: []string) {
	lines := make([dynamic]string, context.temp_allocator)
	for note in notes {
		for part, i in help_wrap(note, help_width() - 7, context.temp_allocator) {
			append(&lines, fmt.tprintf("%s %s", "•" if i == 0 else " ", part))
		}
	}

	help_box(title, lines[:])
}

// ╭─ Title ───╮ / │ line │ / ╰───╯ in the frame color, sized to the screen.
help_box :: proc(title: string, lines: []string, examples := false) {
	if help_view == .EXAMPLES && help_screen_started && !examples {
		return
	}

	width := help_width()
	if width < HELP_MIN_WIDTH {
		fmt.printfln("%s%s%s", get_help_frame(), title, RESET)
		for line in lines {
			fmt.printfln(" %s", line)
		}

		return
	}

	inner := width - 5
	frame := get_help_frame()
	top := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&top, " %s╭─ %s ", frame, title)
	for _ in 0 ..< max(width - 6 - visual_width(title), 0) {
		strings.write_string(&top, "─")
	}

	fmt.sbprintf(&top, "╮%s", RESET)
	fmt.println(strings.to_string(top))
	for line in lines {
		// A line that cannot be broken (a long example command) keeps its
		// text whole and goes without the right edge.
		if visual_width(line) > inner {
			fmt.printfln(" %s│%s %s", frame, RESET, line)
			continue
		}

		pad := inner - visual_width(line)
		fmt.printfln(
			" %s│%s %s%s %s│%s",
			frame,
			RESET,
			line,
			strings.repeat(" ", pad, context.temp_allocator),
			frame,
			RESET,
		)
	}

	bottom := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&bottom, " %s╰", frame)
	for _ in 0 ..< width - 3 {
		strings.write_string(&bottom, "─")
	}

	fmt.sbprintf(&bottom, "╯%s", RESET)
	fmt.println(strings.to_string(bottom))
}

@(private = "file")
help_pad :: proc(b: ^strings.Builder, n: int) {
	for _ in 0 ..< max(n, 0) {
		strings.write_byte(b, ' ')
	}
}

// Greedy word wrap by display width.
help_wrap :: proc(text: string, width: int, allocator := context.allocator) -> []string {
	lines := make([dynamic]string, allocator)
	for paragraph in strings.split_lines(text, context.temp_allocator) {
		line := strings.builder_make(context.temp_allocator)
		line_w := 0
		for whole in strings.fields(paragraph, context.temp_allocator) {
			word := whole
			// A word wider than a line (a long path) is cut into line-sized pieces.
			for visual_width(word) > width && width > 0 {
				if line_w > 0 {
					append(&lines, strings.clone(strings.to_string(line), allocator))
					strings.builder_reset(&line)
					line_w = 0
				}

				cut, cut_w := 0, 0
				for cut < len(word) {
					// The decoder's size, not the encoded rune's: an invalid
					// byte decodes to U+FFFD but takes one byte.
					r, size := utf8.decode_rune_in_string(word[cut:])
					rw := get_rune_width(r)
					if cut_w + rw > width {
						break
					}

					cut += size
					cut_w += rw
				}

				// A rune wider than the line still goes on a line of its own.
				if cut == 0 {
					_, cut = utf8.decode_rune_in_string(word)
				}

				append(&lines, strings.clone(word[:cut], allocator))
				word = word[cut:]
			}

			word_w := visual_width(word)
			if line_w > 0 && line_w + 1 + word_w > width {
				append(&lines, strings.clone(strings.to_string(line), allocator))
				strings.builder_reset(&line)
				line_w = 0
			}

			if line_w > 0 {
				strings.write_byte(&line, ' ')
				line_w += 1
			}

			strings.write_string(&line, word)
			line_w += word_w
		}

		append(&lines, strings.clone(strings.to_string(line), allocator))
	}

	return lines[:]
}

// The Actions panel of a command: one row per action, its other words as the
// short form, in WAYU_COMMAND_SPECS order.
help_actions_panel :: proc(spec: ^WayuCommandSpec) {
	if len(spec.actions) == 0 {
		return
	}

	rows := make([dynamic]Help_Row, context.temp_allocator)
	index := make(map[Action]int, context.temp_allocator)
	for a in spec.actions {
		// An empty desc marks a parser-only synonym help does not offer.
		if a.desc == "" {
			continue
		}

		if i, seen := index[a.action]; seen {
			row := &rows[i]
			row.short = fmt.tprintf("%s, %s", row.short, a.word) if row.short != "" else a.word
			continue
		}

		index[a.action] = len(rows)
		append(&rows, Help_Row{a.word, "", a.desc})
	}

	help_panel("Actions", rows[:])
}

// The Options panel of a command: its own flags, then --json when it has a
// JSON form. Global flags are in `wayu --help`.
help_options_panel :: proc(spec: ^WayuCommandSpec, extra: []Help_Row = nil) {
	rows := make([dynamic]Help_Row, context.temp_allocator)
	for f in spec.flags {
		if f.desc != "" {
			append(&rows, Help_Row{strings.trim_suffix(f.flag, "="), "", f.desc})
		}
	}

	append(&rows, ..extra)
	if spec.json != {} {
		append(&rows, Help_Row{"--json", "", "Machine-readable output"})
	}

	if spec.plain != {} {
		append(&rows, Help_Row{"--plain", "", "Rows only, tab-separated, for pipes"})
	}

	append(&rows, Help_Row{"--help", "-h", "Show this help"})
	help_panel("Options", rows[:])
}
