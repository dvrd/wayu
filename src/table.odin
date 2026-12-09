package wayu

import "core:fmt"
import "core:strings"

// Table component for list views, drawn like the help panels: a rounded frame
// in the frame gray, headers in the accent color, the first column (the
// entry's name) in the primary color, the other cells in the default
// foreground. Under --plain a table is its rows only, cells separated by tabs.
Table :: struct {
	headers:       []string,
	rows:          [dynamic][]string,
	border_style:  BorderStyle,
	column_widths: []int,
}

// Create a new table with headers
new_table :: proc(headers: []string) -> Table {
	column_widths := make([]int, len(headers))

	// Initialize column widths based on header lengths
	for header, i in headers {
		column_widths[i] = visual_width(header)
	}

	return Table {
		headers = headers,
		rows = make([dynamic][]string),
		border_style = .Normal,
		column_widths = column_widths,
	}
}

// Add a row to the table
table_add_row :: proc(table: ^Table, row: []string) {
	if len(row) != len(table.headers) {
		return // Skip rows that don't match header count
	}

	// Clone the row data to avoid memory issues. Cells carry user data
	// (alias commands, constant values, PATH dirs, plugin fields): control
	// characters are made visible (term_safe) so a value can't drive the
	// terminal, and a tab or newline can't split a --plain row. Cells are
	// plain text; styling is applied by table_render.
	cloned_row := make([]string, len(row))
	for cell, i in row {
		cloned_row[i] = strings.clone(term_safe(cell))
	}

	append(&table.rows, cloned_row)

	// Track max column widths incrementally (avoid recomputing headers
	// every row — headers are already measured in new_table).
	for cell, i in cloned_row {
		cell_width := visual_width(cell)
		if cell_width > table.column_widths[i] {
			table.column_widths[i] = cell_width
		}
	}
}

// Set table border style
table_border :: proc(table: ^Table, border: BorderStyle) -> ^Table {
	table.border_style = border
	return table
}

// Clamp column widths so the total table fits within max_width.
// Strategy: shrink the widest columns first, keeping a minimum of 4 chars per column.
clamp_table_widths :: proc(table: ^Table, max_width: int) {
	ncols := len(table.column_widths)
	if ncols == 0 do return

	// Table overhead: the one-column indent, │ + (" X ") per column + │
	// Each column: 1 space + content + 1 space = width + 2
	// Separators: │ between columns = ncols - 1 separators × 1
	// Borders: │ left + │ right = 2
	// Total = 1 + sum(widths) + 2*ncols + (ncols-1) + 2
	overhead := 1 + 2 * ncols + (ncols - 1) + 2
	available := max_width - overhead
	if available < ncols * 4 {
		// Even minimum widths don't fit — set all to minimum
		for i in 0 ..< ncols {
			table.column_widths[i] = 4
		}
		return
	}

	// Check if current widths fit
	total := 0
	for w in table.column_widths {
		total += w
	}
	if total <= available {
		return // Already fits
	}

	// Shrink proportionally, respecting minimum of 4 chars
	min_per_col := 4
	widths_copy := make([]int, ncols)
	for i in 0 ..< ncols {
		widths_copy[i] = table.column_widths[i]
	}

	// Iteratively shrink the widest column until it fits
	for total > available {
		// Find widest column
		max_idx := 0
		for i in 1 ..< ncols {
			if widths_copy[i] > widths_copy[max_idx] {
				max_idx = i
			}
		}
		if widths_copy[max_idx] <= min_per_col {
			break // Can't shrink more
		}
		widths_copy[max_idx] -= 1
		total -= 1
	}

	for i in 0 ..< ncols {
		table.column_widths[i] = widths_copy[i]
	}
	delete(widths_copy)
}

// The rows of a table for --plain: one line per row, no header, frame or
// color. Piped, cells are separated by a tab (for cut -f, awk -F'\t'); on a
// terminal the columns are aligned with two spaces instead, like `gh`.
// Allocated; caller deletes.
table_render_plain :: proc(table: Table, aligned := false) -> string {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)

	// Widths of the shown rows (the header is not printed).
	widths := make([]int, len(table.headers), context.temp_allocator)
	for row in table.rows {
		for cell, i in row {
			widths[i] = max(widths[i], visual_width(cell))
		}
	}

	for row in table.rows {
		line := strings.builder_make(context.temp_allocator)
		for cell, i in row {
			if i > 0 {
				if aligned {
					for _ in 0 ..< widths[i - 1] - visual_width(row[i - 1]) + 2 {
						strings.write_byte(&line, ' ')
					}
				} else {
					strings.write_byte(&line, '\t')
				}
			}

			strings.write_string(&line, cell)
		}

		// An empty last cell leaves no trailing spaces.
		strings.write_string(
			&b,
			strings.trim_right(strings.to_string(line), " ") if \
				aligned else \
				strings.to_string(line),
		)
		strings.write_byte(&b, '\n')
	}

	return strings.clone(strings.to_string(b))
}

// Render the table to string, fitting within max_width columns if specified (> 0).
// When max_width > 0, columns are proportionally truncated to fit. Under
// --plain the rows come out tab-separated (table_render_plain).
table_render :: proc(table: Table, max_width: int = 0) -> string {
	if len(table.headers) == 0 {
		return ""
	}

	if wayu.plain_output {
		return table_render_plain(table, aligned = is_stdout_tty())
	}

	// Column widths are tracked incrementally during table_add_row
	// so no recalculation is needed. Only clamp for max_width.
	mutable_table := table
	if max_width > 0 {
		clamp_table_widths(&mutable_table, max_width)
	}

	result := strings.Builder{}
	defer strings.builder_destroy(&result)

	// All "" under NO_COLOR/--no-color (ASCII profile): the frame stays.
	frame := get_help_frame()
	header_color := get_help_accent()
	name_color := get_primary()

	bar :: proc(b: ^strings.Builder, frame: string) {
		fmt.sbprintf(b, "%s│%s", frame, RESET)
	}

	line :: proc(b: ^strings.Builder, t: Table, frame: string, l, m, r: rune) {
		border := render_border_line(t, '─', l, r, m)
		defer delete(border)
		fmt.sbprintf(b, " %s%s%s\n", frame, border, RESET)
	}

	cells :: proc(b: ^strings.Builder, t: Table, frame: string, row: []string, colors: []string) {
		strings.write_byte(b, ' ')
		bar(b, frame)
		for cell, i in row {
			padded := pad_string(cell, t.column_widths[i])
			defer delete(padded)
			color := colors[i]
			if color != "" {
				fmt.sbprintf(b, " %s%s%s ", color, padded, RESET)
			} else {
				fmt.sbprintf(b, " %s ", padded)
			}

			bar(b, frame)
		}

		strings.write_byte(b, '\n')
	}

	header_colors := make([]string, len(table.headers), context.temp_allocator)
	row_colors := make([]string, len(table.headers), context.temp_allocator)
	for _, i in table.headers {
		header_colors[i] = header_color
	}

	row_colors[0] = name_color

	if table.border_style != .None {
		line(&result, mutable_table, frame, '╭', '┬', '╮')
	}

	cells(&result, mutable_table, frame, table.headers, header_colors)
	if table.border_style != .None {
		line(&result, mutable_table, frame, '├', '┼', '┤')
	}

	for row in table.rows {
		cells(&result, mutable_table, frame, row, row_colors)
	}

	if table.border_style != .None {
		line(&result, mutable_table, frame, '╰', '┴', '╯')
	}

	return strings.clone(strings.to_string(result))
}

// " 21 entries · --full …": the muted line under a list's table. Nothing under
// --plain.
print_list_footer :: proc(parts: ..string) {
	if wayu.plain_output {
		return
	}

	kept := make([dynamic]string, context.temp_allocator)
	for part in parts {
		if part != "" {
			append(&kept, part)
		}
	}

	if len(kept) == 0 {
		return
	}

	fmt.printfln(
		" %s%s%s",
		get_muted(),
		strings.join(kept[:], " · ", context.temp_allocator),
		RESET,
	)
}

// "1 entry", "3 entries" (temp-allocated).
count_noun :: proc(n: int, singular, plural: string) -> string {
	return fmt.tprintf("%d %s", n, singular if n == 1 else plural)
}

// Truncate a string (which may contain ANSI codes) to fit within max_width visual columns.
// Widths come from get_rune_width (CJK/emoji = 2) so this agrees with
// visual_width used for column sizing. Appends "…" when truncated.
// Returns an allocated string (caller must delete).
truncate_visual :: proc(str: string, max_width: int) -> string {
	if max_width <= 0 do return strings.clone("")
	if visual_width(str) <= max_width do return strings.clone(str)

	builder := strings.builder_make()
	defer strings.builder_destroy(&builder)

	budget := max_width - 1 // reserve one column for "…"
	visual := 0
	in_escape := false
	for ch in str {
		if ch == '\x1b' {
			in_escape = true
			strings.write_rune(&builder, ch)
			continue
		}
		if in_escape {
			strings.write_rune(&builder, ch)
			if ch == 'm' {
				in_escape = false
			}
			continue
		}
		w := get_rune_width(ch)
		if visual + w > budget {
			break
		}
		strings.write_rune(&builder, ch)
		visual += w
	}
	strings.write_rune(&builder, '\u2026') // …
	if strings.contains(str, "\x1b[") {
		strings.write_string(&builder, RESET)
	}

	return strings.clone(strings.to_string(builder))
}

// Helper function to pad string to specific width
// NOTE: Always returns an ALLOCATED string — caller must delete()
pad_string :: proc(str: string, width: int) -> string {
	current_width := visual_width(str)

	// Truncate if wider than target width
	if current_width > width {
		truncated := truncate_visual(str, width)
		defer delete(truncated)
		return strings.clone(truncated)
	}

	if current_width >= width {
		return strings.clone(str)
	}

	padding := width - current_width
	padding_str := strings.repeat(" ", padding)
	defer delete(padding_str)

	return fmt.aprintf("%s%s", str, padding_str)
}

// Helper function to render border lines with proper column separators
render_border_line :: proc(
	table: Table,
	fill: rune,
	left: rune,
	right: rune,
	sep: rune,
) -> string {
	result := strings.Builder{}
	defer strings.builder_destroy(&result)

	strings.write_rune(&result, left)

	for i in 0 ..< len(table.column_widths) {
		// Add padding characters for each column
		for _ in 0 ..< table.column_widths[i] + 2 { 	// +2 for padding spaces
			strings.write_rune(&result, fill)
		}

		// Add separator between columns (except for last column)
		if i < len(table.column_widths) - 1 {
			strings.write_rune(&result, sep)
		}
	}

	strings.write_rune(&result, right)

	return strings.clone(strings.to_string(result))
}

// Clean up table memory
table_destroy :: proc(table: ^Table) {
	for row in table.rows {
		for cell in row {
			delete(cell)
		}
		delete(row)
	}
	delete(table.rows)
	delete(table.column_widths)
}
